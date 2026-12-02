-- lcg_alloc.lua —— LCG 区间分配版核心模块
--
-- 状态极小化：每个 worker 的 Lua 内存里只有 5 个数字
--   lo, hi      区间边界（启动时静态切分，之后不变）
--   len         hi - lo + 1
--   cnt         已分配个数（也是 LCG 已步进次数）
--   state       LCG 当前状态 ∈ [0, len)
--
-- 共享内存使用：仅观测计数器（stat:taken_<id>）与落盘队列（queue），
-- 都不在仲裁路径上——仲裁根本不存在，因为区间不相交。
--
-- LCG 全周期（Hull–Dobell 定理）：state' = (state*A + C) mod len 是 [0,len)
-- 的全排列当且仅当
--   1. gcd(C, len) = 1
--   2. A ≡ 1 (mod p) 对 len 的每个素因子 p
--   3. 若 4 | len 则 A ≡ 1 (mod 4)
-- 实现：A 取 len 以内满足条件的大奇数，C 固定奇数且与 len 互质；
-- 简化做法：C=1（恒互质），A = 4k+1 且与 len 的奇素因子同余 1。
-- 对任意 len，A=1 恒满足 Hull–Dobell，但退化为顺序分配（state+=1）。
-- 为保留伪随机性，选 A 为 len 的最大奇数因子相关的值——教学上更简单的做法：
-- 直接构造 A = len 内满足条件的最大值，用 gcd 校验。
--
-- 持久化（用户设计决策）：
--   sqlite 只存两类东西：
--     seat 表：成交记录（number, owner, occupy_at）——审计/核对用
--     part 表：每 worker 一行 (worker_id, cnt)——恢复用
--   恢复时：重新计算分区（同一 workers 数同一公式，区间天然一致），
--   LCG 重新播种（序列与上次不同，合法——只要 cnt 计数正确，
--   我们只需保证「座位不重复分配」，不需要序列一致）。
--
--   恢复的正确性论证：
--   上次的 LCG 排列 π1 与本次重启的 π2 是 [0,len) 上两个不同的排列。
--   已分配集合 S1 = π1[0..cnt1)，本次将从 π2[0..) 顺序发放。
--   π2 可能包含 S1 中的座位！——这是个真问题。
--
--   解法（教学上最干净）：恢复时把 LCG 的「发放偏移」持久化为已发放的
--   *座位集合*太大，违背小状态初衷。替代方案：
--     用 sqlite 的 seat 表做最终仲裁兜底——INSERT OR IGNORE，
--     重复则该次分配作废、LCG 再步进一次。成本：恢复后的每个 lock
--     多一次 sqlite 读。但注意这只在「恢复之后的运行期」需要；
--     全新开局时 seat 表为空，可跳过该检查（fast path）。
--   教学叙事：这就是「极致性能 vs 恢复语义」的代价光谱——
--   要么接受恢复后退化到 sqlite 仲裁，要么接受重启即失忆。
--   本实现选择前者：fast path（全新）零检查，recovery path 带检查。
local bit = require "bit"

local M = {}

local env = function(k, d) return tonumber(os.getenv(k) or "") or d end

-- ----------------------------------------------------------------------------
-- 每 worker 私有状态（Lua upvalue，不进任何共享内存）
-- ----------------------------------------------------------------------------
local lo, hi, len, cnt, state
local A, C                     -- LCG 参数
local recovered = false        -- true = 恢复模式，lock 需 sqlite 仲裁兜底
local wdb                      -- 恢复模式的 worker 本地 sqlite 连接（仅恢复用）
local worker_id, nworkers, N

local function fmt(i) return string.format("%04d", i) end

-- gcd 用于校验 Hull–Dobell 条件 1（此处 C 固定取 1，恒互质，仅需选对 A）
local function gcd(a, b)
    while b ~= 0 do a, b = b, a % b end
    return a
end

-- 为给定 len 选 LCG 参数 (A, C)：
--   C = 1（与任何 len 互质，Hull–Dobell 条件 1 恒成立）
--   A：需要 A ≡ 1 (mod p) 对 len 每个素因子 p，且若 4|len 则 A ≡ 1 (mod 4)
--   简化构造：取 len 的「素因子幂核」rad' = len 的所有不同素因子之积，
--   若 4|len 再乘 2；则 A = rad' + 1 恒满足条件 2、3（标准构造，见 Knuth TAOCP v2）。
--   len = 1 时退化为恒 0（区间内只有一个座位，正确）。
local function lcg_params(m)
    if m <= 1 then return 1, 1 end
    -- 求 m 的素因子核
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
    -- 若 4 | m 但 rad 只含一个 2，需要再补一个 2（使 A ≡ 1 mod 4）
    if m % 4 == 0 and rad % 4 ~= 0 then rad = rad * 2 end
    return (rad % m) + 1, 1   -- A = rad+1（mod m 防溢出），C = 1
end

-- ----------------------------------------------------------------------------
-- 初始化：分区 + 播种
-- ----------------------------------------------------------------------------
function M.init_worker()
    worker_id = ngx.worker.id()
    nworkers = ngx.worker.count()
    N = env("SEATS", 300)

    -- 静态切分：前 r 个 worker 多分一个（余数均摊）
    local base = math.floor(N / nworkers)
    local rem = N % nworkers
    lo = worker_id * base + math.min(worker_id, rem) + 1   -- 1-based
    len = base + (worker_id < rem and 1 or 0)
    hi = lo + len - 1

    A, C = lcg_params(len)
    -- 播种：初始 state 随机 ∈ [0,len)。不同 worker 序列无关；分区不相交所以无所谓。
    state = math.random(0, math.max(len - 1, 0))
    cnt = 0

    -- 恢复：读 sqlite part 表（存在则进恢复模式）
    local sqlite = require "lua_sqlite"
    local path = os.getenv("SEAT_DB") or (ngx.config.prefix() .. "seat-lcg.db")
    local db = sqlite.open(path)
    if db then
        local ok = sqlite.exec(db, "CREATE TABLE IF NOT EXISTS part (worker INTEGER PRIMARY KEY, cnt INTEGER)")
        if ok then
            local saved
            sqlite.each2(db, "SELECT cnt FROM part WHERE worker=" .. worker_id, function(c) saved = tonumber(c) end)
            if saved and saved > 0 then
                cnt = saved
                recovered = true
                -- 恢复模式需要 worker 本地 sqlite 连接做 INSERT OR IGNORE 仲裁
                wdb = db   -- 保留这个连接
                -- LCG 重新播种：新序列。已分配的 cnt 个座位不需要知道是哪些——
                -- 仲裁由 INSERT OR IGNORE 兜底（见 serve_lock recovery path）。
                ngx.log(ngx.WARN, "lcg worker ", worker_id, " 恢复 cnt=", cnt, " 区间=[", lo, ",", hi, "] 重新播种")
            else
                sqlite.close(db)
            end
        else
            sqlite.close(db)
        end
    end

    -- 观测通道：发布元信息（一次性）
    local stat = ngx.shared.stat
    stat:safe_set("n", N)
    stat:safe_set("workers", nworkers)
    stat:safe_set("taken_" .. worker_id, cnt, 0)
    stat:safe_set("len_" .. worker_id, len)

    ngx.log(ngx.WARN, "lcg worker ", worker_id, "/", nworkers,
            " 区间=[", lo, ",", hi, "] len=", len, " A=", A, " C=", C,
            " 种子=", state, recovered and " (恢复模式)" or "")
end

-- ----------------------------------------------------------------------------
-- 持久化（worker 0 专用）：建表 + 批量落盘 timer
-- ----------------------------------------------------------------------------
function M.init_persister()
    local sqlite = require "lua_sqlite"
    local path = os.getenv("SEAT_DB") or (ngx.config.prefix() .. "seat-lcg.db")
    local db = assert(sqlite.open(path))
    assert(sqlite.exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;"))
    assert(sqlite.exec(db, "CREATE TABLE IF NOT EXISTS seat (number TEXT PRIMARY KEY, owner TEXT, occupy_at TEXT)"))
    assert(sqlite.exec(db, "CREATE TABLE IF NOT EXISTS part (worker INTEGER PRIMARY KEY, cnt INTEGER)"))

    local queue, stat = ngx.shared.queue, ngx.shared.stat
    local FLUSH_INTERVAL, BATCH = 0.2, 5000
    local retry
    local function flush(premature)
        -- 落成交记录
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
                -- 元素格式 "worker|number|user"
                local w, num, user = it:match("^(%d+)|([^|]*)|(.*)$")
                values[i] = "(" .. sqlite.quote(num) .. "," .. sqlite.quote(user) .. ",'" .. now .. "')"
                cnt_upd[tonumber(w)] = (cnt_upd[tonumber(w)] or 0) + 1
            end
            local ok, e = sqlite.exec(db, "BEGIN IMMEDIATE; INSERT OR REPLACE INTO seat VALUES " ..
                                            table.concat(values, ",") .. "; COMMIT;")
            if not ok then
                sqlite.exec(db, "ROLLBACK")
                ngx.log(ngx.ERR, "lcg sqlite 批量写入失败，稍后重试: ", e)
                retry = rows
                return
            end
            stat:incr("persisted", #rows, 0)
            -- 推进每 worker 的落盘水位（part 表是恢复的唯一依据）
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
-- 热路径：LCG 分配
-- ----------------------------------------------------------------------------
function M.in_partition(idx)
    return idx >= lo and idx <= hi
end

-- 服务一次 lock。热路径成本：
--   fast path（全新开局）：乘加取模 + incr + rpush ≈ 纳秒级 + 两次小 kv 写
--   recovery path：额外一次 INSERT OR IGNORE（仲裁兜底），重复则步进重试
function M.serve_lock(who)
    if len == 0 then
        ngx.status = 409
        ngx.header["Connection"] = "close"
        return ngx.say('{"result":"empty_partition","code":409}')
    end
    if cnt >= len then
        -- 本分区售罄：Connection: close 逼客户端重连（新连接 = 内核重新哈希抽签分区），
        -- 客户端应查 /api/v1/stats 确认全局是否还有票，有则重试。
        ngx.status = 409
        ngx.header["Connection"] = "close"
        return ngx.say('{"result":"exhausted","code":409,"partition":' .. worker_id .. '}')
    end

    local tries = 0
    while tries < len do
        -- LCG 步进：state ∈ [0, len) 全周期，len 次内不重复
        state = (state * A + C) % len
        local idx = lo + state
        local num = fmt(idx)

        if recovered then
            -- 恢复模式：sqlite INSERT OR IGNORE 做最终仲裁（座位可能在上一世已发出）
            local sqlite = require "lua_sqlite"
            local ok = sqlite.exec(wdb, "INSERT OR IGNORE INTO seat VALUES(" ..
                sqlite.quote(num) .. "," .. sqlite.quote(who) .. ",datetime('now'))")
            -- INSERT OR IGNORE 不报错；判断是否真插入用 changes
            if ok and sqlite.changes(wdb) == 1 then
                cnt = cnt + 1
                ngx.shared.stat:incr("taken_" .. worker_id, 1, 0)
                -- 已直接落 sqlite（同步），但仍入队记账保持一致语义——不，直接跳过队列，
                -- 恢复模式牺牲一点落盘批量化，换取仲裁正确性
                return ngx.say('{"number":"' .. num .. '","result":"success","code":0,"partition":' .. worker_id .. '}')
            end
            -- 该座上一世已发出：LCG 步进继续（tries 上限 len，最差退化为全扫）
            tries = tries + 1
        else
            -- fast path：零检查。LCG 全周期保证不重复，分区保证不跨 worker 冲突。
            cnt = cnt + 1
            ngx.shared.stat:incr("taken_" .. worker_id, 1, 0)
            ngx.shared.queue:rpush("q", worker_id .. "|" .. num .. "|" .. who)
            return ngx.say('{"number":"' .. num .. '","result":"success","code":0,"partition":' .. worker_id .. '}')
        end
    end

    -- 扫完整个区间都被上一世占满（极端：cnt 记录丢失）：按 exhausted 处理
    cnt = len
    ngx.status = 409
    ngx.header["Connection"] = "close"
    ngx.say('{"result":"exhausted","code":409,"partition":' .. worker_id .. ',"note":"all seats taken in previous incarnation"}')
end

return M
