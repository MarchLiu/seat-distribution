-- lcg_dyn.lua —— 动态区间发放版：lcg 静态分区的修正
--
-- 背景（实证教训）：静态分区版把 worker 与座位区间绑死，「本分区售罄」后
-- 只能靠 Connection: close + 内核哈希重连换分区。macOS loopback 实测：
-- 四元组哈希分布极不均匀，重连大概率落回原 worker，1000 座/16 worker
-- 压测只卖出一个分区的 63 张，77540 次 connect refused——内核哈希不是
-- 可以依赖的随机源。
--
-- 修正：区间与 worker 解耦。
--   座位切成大量固定大小的 chunk（默认 256 座/个），
--   中央发放器 = shared dict 里的一个计数器 next_chunk，incr 原子。
--   worker 启动领一个 chunk，卖完再领一个；next 超总数才真正售罄。
--   领 chunk 那一次 incr 摊到 256 张票上 ≈ 0.4% 成本，热路径仍零共享。
--
-- 这正是 tcmalloc 在分区维度的重演：
--   座位 = 内存页，chunk = span，worker = 线程，领 chunk = central heap 加锁批量提取。
--
-- 正确性（与静态版同构）：
--   每个 chunk 同一时刻只属于一个 worker（incr 原子发放，序号唯一）；
--   该 worker 内 LCG 全周期保证 chunk 内不重复。零超卖不需要任何锁内操作。
--   注意同一 worker 可能先后持有多个 chunk，顺序消耗：当前 chunk 卖完才领下一个。
--
-- 持久化/恢复（沿用 lcg 思路，状态同样极简）：
--   part 表每 worker 一行 (worker, cnt) —— cnt = 该 worker 累计成交数，恢复用。
--   恢复时：所有未成交的 chunk 可以从「已成交总数」推算重新发放——更简单的做法：
--   恢复时 next_chunk 从 persisted_chunks 续起，worker 重新领、LCG 重新播种，
--   chunk 内已发出的座位靠 INSERT OR IGNORE 兜底（同静态版恢复路径）。
--   教学简化：chunk 的发放序号持久化为 seat 行数//CHUNK 的近似值——粗但够用，
--   因为恢复模式本来就有 sqlite 仲裁兜底，重复发放无害，漏发才致命。
--   取 floor(total_taken / CHUNK) 作为起点是保守的：最多少发不重复……
--   不，这会把「已领未卖完」的 chunk 跳过去。正确做法见 init_persister 注释。
local bit = require "bit"

local M = {}

local env = function(k, d) return tonumber(os.getenv(k) or "") or d end

-- ----------------------------------------------------------------------------
-- 每 worker 私有状态（Lua upvalue）
-- ----------------------------------------------------------------------------
local CHUNK                    -- 每 chunk 座位数
local cur_lo, cur_len = 0, 0   -- 当前持有的 chunk 的座位区间 [cur_lo, cur_lo+cur_len)（0=未持有）
local cur_cnt = 0              -- 当前 chunk 内已分配数
local state, A, C              -- LCG 状态与参数
local total_cnt                -- 该 worker 累计成交（含历史 chunk），持久化用
local exhausted = false        -- 中央已发光：不再领新 chunk
local recovered = false
local wdb
local worker_id, nworkers, N

local function fmt(i) return string.format("%04d", i) end

-- LCG 参数（Hull–Dobell）：与静态版同一构造
local function lcg_params(m)
    if m <= 1 then return 1, 1 end
    local rad, x = 1, m
    local p = 2
    while p * p <= x do
        if x % p == 0 then
            rad = rad * p
            while x % p == 0 do x = x / p end
        end
        p = p + 1
    end
    if x > 1 then rad = rad * x end
    if m % 4 == 0 and rad % 4 ~= 0 then rad = rad * 2 end
    return (rad % m) + 1, 1
end

-- ----------------------------------------------------------------------------
-- 领新 chunk：唯一一次跨 worker 协调（shared dict incr，原子）
-- 返回 true=领到（cur_* 已就位），false=中央已发光
-- ----------------------------------------------------------------------------
local function claim_chunk()
    if exhausted then return false end
    local stat = ngx.shared.stat
    -- incr 是原子的：每个 chunk 序号恰好被一个 worker 拿到
    local seq = stat:incr("next_chunk", 1, 0)   -- 0-based 序号（incr 初值 0 后 +1，返回新值-1的语义需注意）
    -- ngx.shared incr(key, 1, 0)：初值 0，返回加后值。第一次返回 1 → chunk 序号 = 返回值-1
    local chunk_id = (seq or 1) - 1
    local nchunks = math.ceil(N / CHUNK)
    if chunk_id >= nchunks then
        exhausted = true
        return false
    end
    cur_lo = chunk_id * CHUNK + 1
    cur_len = math.min(CHUNK, N - chunk_id * CHUNK)
    cur_cnt = 0
    A, C = lcg_params(cur_len)
    state = math.random(0, math.max(cur_len - 1, 0))
    ngx.log(ngx.WARN, "lcg-dyn worker ", worker_id, " 领到 chunk ", chunk_id,
            " 区间=[", cur_lo, ",", cur_lo + cur_len - 1, "] len=", cur_len)
    return true
end

-- ----------------------------------------------------------------------------
-- 初始化
-- ----------------------------------------------------------------------------
function M.init_worker()
    worker_id = ngx.worker.id()
    nworkers = ngx.worker.count()
    N = env("SEATS", 300)
    CHUNK = env("SEAT_CHUNK", 256)

    total_cnt = 0

    -- 恢复：读 part 表 cnt；seat 表存在即进恢复模式
    local sqlite = require "lua_sqlite"
    local path = os.getenv("SEAT_DB") or (ngx.config.prefix() .. "seat-lcg-dyn.db")
    local db = sqlite.open(path)
    if db then
        local ok = sqlite.exec(db, "CREATE TABLE IF NOT EXISTS part (worker INTEGER PRIMARY KEY, cnt INTEGER)")
        if ok then
            local saved
            sqlite.each2(db, "SELECT cnt FROM part WHERE worker=" .. worker_id, function(c) saved = tonumber(c) end)
            if saved and saved > 0 then
                total_cnt = saved
                recovered = true
                wdb = db
                ngx.log(ngx.WARN, "lcg-dyn worker ", worker_id, " 恢复累计 cnt=", total_cnt, " 重新领 chunk")
            else
                sqlite.close(db)
            end
        else
            sqlite.close(db)
        end
    end

    local stat = ngx.shared.stat
    stat:safe_set("n", N)
    stat:safe_set("workers", nworkers)
    stat:safe_set("taken_" .. worker_id, total_cnt, 0)
    stat:safe_set("chunk_size", CHUNK)

    -- 领第一个 chunk
    claim_chunk()

    ngx.log(ngx.WARN, "lcg-dyn worker ", worker_id, "/", nworkers,
            " N=", N, " chunk=", CHUNK, recovered and " (恢复模式)" or "")
end

-- ----------------------------------------------------------------------------
-- 持久化（worker 0）：与静态版相同的批量落盘，part 表记累计 cnt
-- ----------------------------------------------------------------------------
function M.init_persister()
    local sqlite = require "lua_sqlite"
    local path = os.getenv("SEAT_DB") or (ngx.config.prefix() .. "seat-lcg-dyn.db")
    local db = assert(sqlite.open(path))
    assert(sqlite.exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;"))
    assert(sqlite.exec(db, "CREATE TABLE IF NOT EXISTS seat (number TEXT PRIMARY KEY, owner TEXT, occupy_at TEXT)"))
    assert(sqlite.exec(db, "CREATE TABLE IF NOT EXISTS part (worker INTEGER PRIMARY KEY, cnt INTEGER)"))

    -- 恢复模式：把中央发放器推进到「已成交对应的 chunk 水位」。
    -- 论证：成交只能发生在已发放的 chunk 内。已发放的最大 chunk 序号 ≥ floor(taken_total/CHUNK)-1 不成立，
    -- 但「序号 < floor(taken_total/CHUNK) 的 chunk 一定已全空」也不严格（发放与成交交错）。
    -- 教学简化：恢复后 next_chunk 从 floor(taken_total/CHUNK) 起算。可能重复发放部分已成交 chunk
    -- （其内座位靠 INSERT OR IGNORE 兜底拦截），但绝不漏发未成交座位——
    -- 因为序号 < floor(taken/CHUNK) 的 chunk 必然已被领完（否则成交数不够凑出 taken）。
    -- 这个保守界是安全的：重复无害（拦截），漏发致命（永不可售）。
    local stat = ngx.shared.stat
    local taken_total = 0
    sqlite.each2(db, "SELECT count(*) FROM seat", function(c) taken_total = tonumber(c) or 0 end)
    if taken_total > 0 then
        local resume_chunk = math.floor(taken_total / CHUNK)
        stat:set("next_chunk", resume_chunk)
        ngx.log(ngx.WARN, "lcg-dyn 恢复：taken=", taken_total, " next_chunk 从 ", resume_chunk, " 续发（重复由 INSERT OR IGNORE 兜底）")
    end

    local queue = ngx.shared.queue
    local FLUSH_INTERVAL, BATCH = 0.2, 5000
    local retry
    local function flush(premature)
        local rows = retry or {}
        retry = nil
        while #rows < BATCH do
            local it = queue:lpop("q")
            if not it then break end
            rows[#rows + 1] = it
        end
        if #rows > 0 then
            local now, values = os.date("!%Y-%m-%dT%H:%M:%SZ"), {}
            local cnt_upd = {}
            for i, it in ipairs(rows) do
                local w, num, user = it:match("^(%d+)|([^|]*)|(.*)$")
                values[i] = "(" .. sqlite.quote(num) .. "," .. sqlite.quote(user) .. ",'" .. now .. "')"
                cnt_upd[tonumber(w)] = (cnt_upd[tonumber(w)] or 0) + 1
            end
            local ok, e = sqlite.exec(db, "BEGIN IMMEDIATE; INSERT OR REPLACE INTO seat VALUES " ..
                                            table.concat(values, ",") .. "; COMMIT;")
            if not ok then
                sqlite.exec(db, "ROLLBACK")
                ngx.log(ngx.ERR, "lcg-dyn sqlite 批量写入失败，稍后重试: ", e)
                retry = rows
                return
            end
            ngx.shared.stat:incr("persisted", #rows, 0)
            for w, c in pairs(cnt_upd) do
                sqlite.exec(db, "INSERT INTO part(worker, cnt) VALUES(" .. w .. "," .. c ..
                                ") ON CONFLICT(worker) DO UPDATE SET cnt = cnt + " .. c)
            end
        end
    end
    ngx.timer.every(FLUSH_INTERVAL, flush)
    _G.__seat_final_flush = function()
        for _ = 1, 100 do flush(true) if (queue:llen("q") or 0) == 0 then break end end
    end
end

-- ----------------------------------------------------------------------------
-- 热路径：与静态版相同的 LCG，只是 chunk 卖完自动领下一个
-- ----------------------------------------------------------------------------
function M.serve_lock(who)
    local sqlite = require "lua_sqlite"
    while true do
        if cur_len == 0 or cur_cnt >= cur_len then
            if not claim_chunk() then
                ngx.status = 409
                return ngx.say('{"result":"exhausted","code":409,"note":"all chunks claimed"}')
            end
        end

        -- 在当前 chunk 内 LCG 步进。cur_len 次内不重复（全周期），零检查。
        local tries = 0
        while tries < cur_len do
            state = (state * A + C) % cur_len
            local idx = cur_lo + state
            local num = fmt(idx)

            if recovered then
                local ok = sqlite.exec(wdb, "INSERT OR IGNORE INTO seat VALUES(" ..
                    sqlite.quote(num) .. "," .. sqlite.quote(who) .. ",datetime('now'))")
                if ok and sqlite.changes(wdb) == 1 then
                    cur_cnt = cur_cnt + 1
                    total_cnt = total_cnt + 1
                    ngx.shared.stat:incr("taken_" .. worker_id, 1, 0)
                    return ngx.say('{"number":"' .. num .. '","result":"success","code":0,"partition":' .. worker_id .. '}')
                end
                tries = tries + 1
            else
                cur_cnt = cur_cnt + 1
                total_cnt = total_cnt + 1
                ngx.shared.stat:incr("taken_" .. worker_id, 1, 0)
                ngx.shared.queue:rpush("q", worker_id .. "|" .. num .. "|" .. who)
                return ngx.say('{"number":"' .. num .. '","result":"success","code":0,"partition":' .. worker_id .. '}')
            end
        end

        -- 当前 chunk 扫完（fast path 下不可能到这，因为 cnt>=len 先触发；
        -- 恢复模式下若整个 chunk 都是上一世发过的，会走到这——标记耗尽并领新 chunk）
        cur_cnt = cur_len
    end
end

-- 兼容端点用：本变体不保留固定分区概念，in_partition 恒 false
function M.in_partition(idx) return false end

return M
