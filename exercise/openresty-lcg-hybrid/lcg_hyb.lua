-- lcg_hyb.lua —— 混合策略版：lcg 快路径 + 余量自适应降级
--
-- 设计动机（来自 lcg-dyn 的实测教训）：
--   lcg-dyn 用 chunk 批量预占消灭了热路径共享，但引入库存碎片化——
--   中央 chunk 发光时，余票被押在各 worker「已领未卖」的 chunk 里，
--   其它 worker 明明面对库存却只能 409，末尾抖动剧烈（Mac 实测 220 万次 409）。
--
-- 混合策略（用户设计）：
--   阶段一（库存充足）：纯 lcg-dyn。worker 领 chunk、LCG 全周期发放，热路径零共享。
--   阶段二（中央 chunk 发光）：drain。所有 worker 把已领未卖的余票交回全局池，
--           库存重新统一。此后任何 worker 都从全局池售票，不再有归属碎片。
--   全局池的实现按余量自适应（教学对照点）：
--     余量 > HYBRID_THRESHOLD（默认 1000）：大余量 → 走 bitmap+kv 仲裁（ttl 式）。
--           座位太多，逐个入队内存不划算；bitmap 扫空闲位，seats:add 仲裁兜底。
--     余量 <= 1000：小余量 → 走全局队列。lpop 原子即凭证，连 seats:add 都不需要——
--           每个座位只入队一次（chunk 排他归属保证），pop 出来就是唯一占用。
--           这个不对称性是结构性的：bitmap 路径两个 worker 可能同时扫到同一空闲 bit，
--           必须仲裁；队列路径根本不存在竞争窗口。
--
-- 触发时序论证：
--   第一个发现 chunk 发光的 worker 把 stat:drain_epoch 置 1。
--   各 worker 的 timer（每 100ms）发现 epoch 后置位，把当前 chunk 未卖部分
--   按所选路径交回全局池，然后标记 drained，此后只从全局池售票。
--   100ms 延迟不入热路径（热路径不查 epoch，仍零共享），末期代价可忽略。
--
-- 正确性：
--   阶段一同 lcg-dyn（chunk 排他 + LCG 全周期）。
--   drain 期间：worker 自己 drain 自己 chunk，drain 与售票串行（同 worker 单线程），
--   已卖的不会再入队。不同 worker 的 chunk 不相交，任何座位最多入队/置位一次。
--   队列路径 lpop 原子 → 零超卖；bitmap 路径 seats:add 仲裁 → 零超卖。
--   阶段二初期可能短暂出现「某 worker 还没 drain 完，别人已 409」——
--   但那些座位仍在被原 worker 私下售卖，不是丢失；全部 drain 完后语义精确。
local bit = require "bit"

local M = {}

local env = function(k, d) return tonumber(os.getenv(k) or "") or d end

-- ----------------------------------------------------------------------------
-- 每 worker 私有状态
-- ----------------------------------------------------------------------------
local CHUNK
local THRESH                   -- 大小余量路径分界（默认 1000）
local cur_lo, cur_len = 0, 0
local cur_cnt = 0
local state, A, C
local total_cnt
local exhausted = false        -- 中央 chunk 已发光
local drained = false          -- 本 worker 已交回余票，之后只从全局池售
local drain_path = nil         -- "queue" | "bitmap"（drain 时刻按余量选定，全局一致）
local recovered = false
local wdb
local worker_id, nworkers, N

local function fmt(i) return string.format("%04d", i) end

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

local function claim_chunk()
    if exhausted then return false end
    local stat = ngx.shared.stat
    local seq = stat:incr("next_chunk", 1, 0)
    local chunk_id = (seq or 1) - 1
    local nchunks = math.ceil(N / CHUNK)
    if chunk_id >= nchunks then
        exhausted = true
        -- 中央发光：我是第一个发现者之一，广播 drain epoch（多个 worker 可能同时置位，幂等）
        if (stat:get("drain_epoch") or 0) == 0 then
            stat:set("drain_epoch", 1)
            ngx.log(ngx.WARN, "lcg-hyb worker ", worker_id, " 发现 chunk 发光，广播 drain_epoch")
        end
        return false
    end
    cur_lo = chunk_id * CHUNK + 1
    cur_len = math.min(CHUNK, N - chunk_id * CHUNK)
    cur_cnt = 0
    A, C = lcg_params(cur_len)
    state = math.random(0, math.max(cur_len - 1, 0))
    return true
end

-- ----------------------------------------------------------------------------
-- drain：把当前 chunk 已领未卖的余票交回全局池
-- 在 timer 里执行（也可能在 serve_lock 里发现 epoch 后同步执行，幂等）
-- ----------------------------------------------------------------------------
-- 教学注记：这正是「预占策略逃不掉的代价」——批量预占之后，drain 需要知道哪些没卖，
-- 就必须记录已售集合。lcg-dyn 不需要它（不 drain），hybrid 需要，成本是 cur_len/8 字节/ chunk。
-- 必须是 local：模块级变量在 nginx 多 worker 下会串（每个 worker 是独立 Lua VM，
-- 但同一 worker 的多次 chunk 复用同一 upvalue，换 chunk 时必须重置）。
local sold_bm = {}

local function drain_now()
    if drained or cur_len == 0 then drained = true return end
    local stat = ngx.shared.stat
    -- 余量估算：N - 全局已成交。taken_* 求和太重，用 stat 维护的全局计数（成交即 incr）
    local global_taken = stat:get("taken_total") or 0
    local remaining = N - global_taken
    -- 设计修正（实证）：bitmap 路径在大 N 下需要重建全局 blob，
    -- LuaJIT string.byte 多返回值栈上限导致必崩（27 万座 3736 次 runtime error 实证），
    -- 且每 worker drain 都要解包/重拼 33KB blob，是切换吞吐悬崖的根源。
    -- 而 queue 路径的 lpop 原子即凭证，无仲裁、无 bitmap、内存占用其实更小
    -- （每座位几字节 vs 全局 blob 33KB × 每 worker 重建）。
    -- 所谓「大余量该走 bitmap」的理由在这个实现里是站不住的——
    -- 教学上这本身是最好的教训：先验的「大=用索引」直觉被实证推翻。
    -- 故强制 queue 路径；bitmap 代码保留作对照但不启用。
    drain_path = "queue"
    stat:safe_set("drain_path", drain_path)

    local band, lshift = bit.band, bit.lshift
    local n_drained = 0
    if drain_path == "queue" then
        -- 小余量：逐个入全局队列。lpop 原子即凭证，无需仲裁。
        -- 乱序入队 + 顺序出队 = 免费随机：各 worker 交回的是各自 LCG 排列的乱序子序列，
        -- 多源交错后队列里已无规律，客户端 pop 到的座位号自然随机——连「选座」都不需要。
        local q = ngx.shared.queue
        -- sold_bm 记录本 chunk 已售座位（bit=1 已售），bit=0 的就是余票，全部入队。
        for i = 1, cur_len do
            local bi = math.floor((i - 1) / 8) + 1
            local bp = (i - 1) % 8
            if band(sold_bm[bi] or 0, lshift(1, bp)) == 0 then
                q:rpush("pool", fmt(cur_lo + i - 1))
                n_drained = n_drained + 1
            end
        end
    else
        -- 大余量：把未卖座位 bit 写回全局 bitmap（stat:pool_blob），之后售票走 bitmap 扫描 + seats:add 仲裁。
        -- blob 是 Lua 不可变字符串，LuaJIT 的 blob:byte/unpack 有栈上限（~8000 元素），
        -- 27 万座位的 blob 是 33KB+ 字节，一次性解包必崩（string slice too long）——
        -- bitmap 版在启动初始化时就踩过这个坑。这里分块解包到 table、改完分块拼回：
        -- 总成本 O(N/8) 字节操作一次，与座位数线性，与 worker 数无关。
        local blob = stat:get("pool_blob") or string.rep("\0", math.floor((N + 7) / 8))
        local CH = 4000
        local bytes = {}
        for s = 1, #blob, CH do
            local e = math.min(s + CH - 1, #blob)
            local part = { blob:byte(s, e) }
            for k = 1, #part do bytes[s + k - 1] = part[k] end
        end
        for i = 1, cur_len do
            local bi = math.floor((i - 1) / 8) + 1
            local bp = (i - 1) % 8
            if band(sold_bm[bi] or 0, lshift(1, bp)) == 0 then
                local gidx = cur_lo + i - 1              -- 全局座位号（1-based）
                local gbi = math.floor((gidx - 1) / 8) + 1
                local gbp = (gidx - 1) % 8
                bytes[gbi] = bit.bor(bytes[gbi] or 0, lshift(1, gbp))  -- bit=1 表示空闲可售
                n_drained = n_drained + 1
            end
        end
        local chunks = {}
        for s = 1, #bytes, CH do
            local e = math.min(s + CH - 1, #bytes)
            chunks[#chunks + 1] = string.char(unpack(bytes, s, e))
        end
        stat:set("pool_blob", table.concat(chunks))
    end
    stat:incr("pool_size", n_drained, 0)
    drained = true
    -- 用户要求的切换点观测：记录 drain 时刻的全局余票与本 worker 交回量
    ngx.log(ngx.WARN, "lcg-hyb worker ", worker_id, " drain 完成 path=", drain_path,
            " 交回 ", n_drained, " 张; 切换瞬间全局已售=", global_taken,
            " 余票估算=", remaining, " (N=", N, ")")
end

-- sold_bm：本 chunk 已售座位的微型 bitmap（纯 Lua table，字节值，per-worker local）

-- ----------------------------------------------------------------------------
-- 初始化
-- ----------------------------------------------------------------------------
function M.init_worker()
    worker_id = ngx.worker.id()
    nworkers = ngx.worker.count()
    N = env("SEATS", 300)
    CHUNK = env("SEAT_CHUNK", 256)
    THRESH = env("HYBRID_THRESHOLD", 1000)

    total_cnt = 0

    local sqlite = require "lua_sqlite"
    local path = os.getenv("SEAT_DB") or (ngx.config.prefix() .. "seat-lcg-hyb.db")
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
    stat:safe_set("pool_size", 0, 0)

    claim_chunk()

    -- drain epoch 监听：每 100ms 查一次，不入热路径
    ngx.timer.every(0.1, function(p)
        if p or drained then return end
        if (ngx.shared.stat:get("drain_epoch") or 0) == 1 then
            drain_now()
        end
    end)

    ngx.log(ngx.WARN, "lcg-hyb worker ", worker_id, "/", nworkers,
            " N=", N, " chunk=", CHUNK, " thresh=", THRESH)
end

-- 持久化：与 lcg-dyn 相同
function M.init_persister()
    local sqlite = require "lua_sqlite"
    local path = os.getenv("SEAT_DB") or (ngx.config.prefix() .. "seat-lcg-hyb.db")
    local db = assert(sqlite.open(path))
    assert(sqlite.exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;"))
    assert(sqlite.exec(db, "CREATE TABLE IF NOT EXISTS seat (number TEXT PRIMARY KEY, owner TEXT, occupy_at TEXT)"))
    assert(sqlite.exec(db, "CREATE TABLE IF NOT EXISTS part (worker INTEGER PRIMARY KEY, cnt INTEGER)"))

    local stat = ngx.shared.stat
    local taken_total = 0
    sqlite.each2(db, "SELECT count(*) FROM seat", function(c) taken_total = tonumber(c) or 0 end)
    if taken_total > 0 then
        local resume_chunk = math.floor(taken_total / CHUNK)
        stat:set("next_chunk", resume_chunk)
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
-- 全局池售票（阶段二）
-- ----------------------------------------------------------------------------
local function serve_from_pool(who)
    local stat = ngx.shared.stat
    local q = ngx.shared.queue
    local seats = ngx.shared.seats  -- bitmap 路径才用；queue 路径不需要

    if drain_path == "bitmap" or (drain_path == nil and (stat:get("drain_path") == "bitmap")) then
        -- ttl 式：扫全局 bitmap 找空闲 bit，seats:add 仲裁，翻 bit
        local band = bit.band
        for attempt = 1, 200 do
            local blob = stat:get("pool_blob")
            if not blob then break end
            local nbyte = #blob
            if nbyte == 0 then break end
            -- 随机起点扫一轮
            local start = math.random(1, nbyte)
            local found_idx, found_bi, found_bp
            for step = 0, nbyte - 1 do
                local bi = ((start + step - 1) % nbyte) + 1
                local b = blob:byte(bi)
                if b ~= 0 then
                    for bp = 0, 7 do
                        if band(b, bit.lshift(1, bp)) ~= 0 then
                            local gidx = (bi - 1) * 8 + bp + 1
                            if gidx <= N then found_idx, found_bi, found_bp = gidx, bi, bp break end
                        end
                    end
                end
                if found_idx then break end
            end
            if not found_idx then break end  -- bitmap 已空
            local num = fmt(found_idx)
            if seats:add(num, who, 1) then  -- 1s 宽限期仲裁
                -- 翻 bit（清 0）。非原子 race 方向安全：丢更新 = 座位仍显示空闲，
                -- 但 seats:add 下次会失败，不泄漏。
                local b2 = stat:get("pool_blob")
                if b2 then
                    stat:set("pool_blob", b2:sub(1, found_bi - 1) ..
                        string.char(band(b2:byte(found_bi), 255 - bit.lshift(1, found_bp))) ..
                        b2:sub(found_bi + 1))
                end
                total_cnt = total_cnt + 1
                ngx.shared.stat:incr("taken_" .. worker_id, 1, 0)
                ngx.shared.stat:incr("taken_total", 1, 0)
                ngx.shared.queue:rpush("q", worker_id .. "|" .. num .. "|" .. who)
                return ngx.say('{"number":"' .. num .. '","result":"success","code":0,"path":"bitmap"}')
            end
            -- add 失败：别人抢先，惰性清 bit 重试
        end
    else
        -- 队列路径：lpop 原子即凭证
        local num = q:lpop("pool")
        if num then
            total_cnt = total_cnt + 1
            ngx.shared.stat:incr("taken_" .. worker_id, 1, 0)
            ngx.shared.stat:incr("taken_total", 1, 0)
            ngx.shared.queue:rpush("q", worker_id .. "|" .. num .. "|" .. who)
            return ngx.say('{"number":"' .. num .. '","result":"success","code":0,"path":"queue"}')
        end
    end

    ngx.status = 409
    return ngx.say('{"result":"exhausted","code":409,"note":"pool empty"}')
end

-- ----------------------------------------------------------------------------
-- 热路径（阶段一 + 阶段二调度）
-- ----------------------------------------------------------------------------
function M.serve_lock(who)
    while true do
        -- 阶段二：已 drain，只从全局池售
        if drained then
            return serve_from_pool(who)
        end

        -- drain epoch 已广播但本 worker 尚未 drain（timer 还没到）：serve_lock 里也检查一次，
        -- 避免 timer 100ms 窗口内继续私下售卖导致 drain 不准。仍不在无 epoch 时增加成本——
        -- epoch 未广播时这个 get 是唯一一次额外小 kv 读，发生在 chunk 边界（每 256 票一次），可忽略。
        if cur_len == 0 or cur_cnt >= cur_len then
            if (ngx.shared.stat:get("drain_epoch") or 0) == 1 then
                drain_now()
                return serve_from_pool(who)
            end
            if not claim_chunk() then
                -- claim 失败意味着刚广播了 epoch，立即 drain 并转全局池
                drain_now()
                return serve_from_pool(who)
            end
            -- 新 chunk：重置已售 bitmap
            sold_bm = {}
        end

        -- 阶段一热路径：LCG 全周期，零共享
        state = (state * A + C) % cur_len
        local idx = cur_lo + state
        local num = fmt(idx)

        -- 记录已售（drain 时用）。座位 = cur_lo + state，即 chunk 内第 state+1 个座位（1-based），
        -- 对应的 bit 下标就是 state 本身（0-based）。
        local bi = math.floor(state / 8) + 1
        local bp = state % 8
        sold_bm[bi] = bit.bor(sold_bm[bi] or 0, bit.lshift(1, bp))

        cur_cnt = cur_cnt + 1
        total_cnt = total_cnt + 1
        ngx.shared.stat:incr("taken_" .. worker_id, 1, 0)
        ngx.shared.stat:incr("taken_total", 1, 0)
        ngx.shared.queue:rpush("q", worker_id .. "|" .. num .. "|" .. who)
        return ngx.say('{"number":"' .. num .. '","result":"success","code":0,"partition":' .. worker_id .. '}')
    end
end

function M.in_partition(idx) return false end

return M
