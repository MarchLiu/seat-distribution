-- TTL 宽限期的位图核心逻辑（被 conf/nginx.conf 的各 endpoint 复用）。
--
-- 关键不变量：
--   1. bitmap bit 单调：1(空闲) -> 0(已占)，绝不反向；
--   2. seats dict 里的 kv 只是「仲裁凭证」，带 TTL，不是长期事实；
--   3. 读 bit -> seats:add -> 翻 bit -> 写回 shard 全部在同一个分片锁临界区内，
--      add 成功之后不调用任何会 yield 的 API；
--   4. 同一座位不会有两个 worker 同时翻 bit（seats:add 先仲裁），
--      分片锁保护的是「不同座位、同一 bitmap shard」的并发读-改-写。
local bit = require "bit"
local resty_lock = require "resty.lock"

local band, lshift = bit.band, bit.lshift
local floor = math.floor

local M = {}

-- 每个 bitmap shard 4096 字节 = 32768 个座位。
-- 为什么分片而不是一整只 blob：
--   * 每次翻 bit 都是读-改-写；2700 万座的一整只 blob 是 3.4MB，
--     每次 lock 复制 3.4MB 会把内存带宽打爆；
--   * 4096B 复制的成本是微秒级，27 万/2700 万/3 亿座都一样；
--   * shard 数随座位数增长，但锁竞争被随机选座摊薄。
M.SHARD_BYTES = 4096

local function seats_dict() return ngx.shared.seats end
local function bmp_dict() return ngx.shared.bmp end
local function queue_dict() return ngx.shared.queue end

function M.ttl()
    -- 宽限期 T。正确性只要求 T ≫ 「读位图到发起 seats:add」的 CPU 间隔
    -- （微秒级）；默认 1 秒给出约 6 个数量级的安全边际。
    return tonumber(os.getenv("SEAT_TTL") or "1") or 1
end

function M.seat_number(idx)
    -- %04d 只是最小宽度：2700 万座会自然输出 8 位，不截断。
    return string.format("%04d", idx)
end

-- idx(1-based) -> shard(0-based), shard 内字节 offset(1-based), bitpos(0..7)
function M.pos(idx)
    local z = idx - 1
    local bytepos = floor(z / 8)              -- 全局 0-based 字节位置
    local shard = floor(bytepos / M.SHARD_BYTES)
    local off = bytepos % M.SHARD_BYTES + 1   -- Lua string 1-based
    return shard, off, z % 8
end

function M.shard_key(shard)
    return "s" .. shard
end

local function bit_is_free(blob, off, bitpos)
    return band(blob:byte(off) or 0, lshift(1, bitpos)) ~= 0
end
M.bit_is_free = bit_is_free

local function flip_to_occupied(blob, off, bitpos)
    return blob:sub(1, off - 1) ..
           string.char(band(blob:byte(off), 255 - lshift(1, bitpos))) ..
           blob:sub(off + 1)
end
M.flip_to_occupied = flip_to_occupied

-- 原子占座核心：分片锁 + TTL kv 仲裁 + 单调翻 bit。
-- 返回值：
--   true, num, "locked"      首次锁定成功
--   true, num, "duplicate"   宽限期内同用户重复 lock（保持原端点的幂等行为）
--   false, nil, reason       reason = occupied / kv_exists / lock_timeout / starting / bitmap_set_failed
function M.occupy(idx, who)
    local seats, bmp, queue = seats_dict(), bmp_dict(), queue_dict()
    local n = seats:get("__n") or 0
    if idx < 1 or idx > n then return false, nil, "not_found" end

    local shard, off, bitpos = M.pos(idx)
    local skey = M.shard_key(shard)

    -- resty.lock 只在「进入临界区之前」可能 ngx.sleep 等锁；
    -- seats:add 成功之后的路径没有任何 yield API。
    -- exptime=1s 是崩溃保护：持锁 worker 异常退出时锁最终自动失效。
    local lock, lerr = resty_lock:new("locks", {
        exptime = 1,
        timeout = 1,
        step = 0.001,
        max_step = 0.01,
    })
    if not lock then
        ngx.log(ngx.ERR, "resty.lock 初始化失败: ", lerr)
        return false, nil, "lock_unavailable"
    end

    local elapsed, err = lock:lock("bmp:" .. shard)
    if not elapsed then
        bmp:incr("lock_timeouts", 1, 0)
        return false, nil, "lock_timeout"
    end
    if elapsed > 0 then
        bmp:incr("lock_wait_events", 1, 0)
        bmp:incr("lock_wait_ms", floor(elapsed * 1000 + 0.5), 0)
    end

    local blob = bmp:get(skey)
    if not blob then
        lock:unlock()
        return false, nil, "starting"
    end

    -- 位图优先：bit 已占就直接 409，根本不碰 seats kv。
    if not bit_is_free(blob, off, bitpos) then
        lock:unlock()
        return false, nil, "occupied"
    end

    local num = M.seat_number(idx)
    local added = seats:add(num, who, M.ttl())
    local repaired = false
    if not added then
        -- 在正常无崩溃路径里，进入分片锁后 bit 空闲而 kv 存在几乎不可能：
        -- 同座位的成功者会在同一分片锁内立刻翻 bit。能看到这个状态，主要意味着
        -- 「成功者曾在 add 与翻 bit 之间的极窄崩溃窗口倒下」。若此刻回来的还是同一
        -- owner，可以安全的补做发布（bit 仍空闲，说明第一次确实没翻成）；否则等 kv
        -- TTL 消失后可由别人重试。
        local owner = seats:get(num)
        if owner ~= who then
            lock:unlock()
            return false, nil, "kv_exists"
        end
        repaired = true
    end

    -- ===== 无 yield 原子序列（add 成功/同 owner 修复后）=====
    -- 只含 shdict get/set/incr 与纯 CPU 字符串位操作；没有网络、磁盘、sleep、cosocket。
    blob = flip_to_occupied(blob, off, bitpos)
    local setok, seterr = bmp:set(skey, blob)
    if not setok then
        -- bmp zone 按 3 亿座上限预留，正常运行不应发生。若发生，效果等价于
        -- 「add 后、翻 bit 前崩溃」：kv TTL 过期后座位可被重售。必须 loud log。
        ngx.log(ngx.ERR, "bitmap shard 写回失败 ", skey, ": ", seterr)
        lock:unlock()
        return false, nil, "bitmap_set_failed"
    end
    bmp:incr("taken", 1, 0)
    if not repaired then bmp:incr("kv_added", 1, 0) end
    -- ===== 原子序列结束；此后 kv 只剩宽限期凭证作用，到期自动失效 =====

    lock:unlock()

    -- 落盘队列只复制 owner 信息，不依赖 seats kv 的存活；--keep 恢复也不需要 kv。
    -- repaired 情形第一次崩溃发生在翻 bit 前，因此当时不可能已经入队，这里必须补入。
    local qok, qerr = queue:rpush("q", num .. "|" .. who)
    if not qok then
        ngx.log(ngx.ERR, "落盘队列 rpush 失败: ", qerr)
    end
    return true, num, repaired and "repaired" or "locked"
end

-- 在一个随机 shard 内扫描空闲 bit。扫描范围有界（最多 4096 字节），
-- 不像原版那样在大 n 下扫整只 blob。空闲位在命中字节内随机挑，避免低位热点。
function M.pick_candidate()
    local seats, bmp = seats_dict(), bmp_dict()
    local n = seats:get("__n") or 0
    local shards = bmp:get("shards") or 0
    if n == 0 or shards == 0 then return nil end

    local shard = math.random(shards) - 1
    local blob = bmp:get(M.shard_key(shard))
    if not blob then return nil end
    local len = #blob
    if len == 0 then return nil end

    local start = math.random(len)
    for scan = 0, len - 1 do
        local bi = (start + scan - 1) % len + 1
        local byte = blob:byte(bi)
        if byte ~= 0 then
            local avail = {}
            for b = 0, 7 do
                if band(byte, lshift(1, b)) ~= 0 then avail[#avail + 1] = b end
            end
            if #avail > 0 then
                local b = avail[math.random(#avail)]
                local bytepos = shard * M.SHARD_BYTES + bi - 1
                local idx = bytepos * 8 + b + 1
                if idx >= 1 and idx <= n then return idx end
            end
        end
    end
    return nil
end

function M.lock_random(who)
    local seats, bmp = seats_dict(), bmp_dict()
    local n = seats:get("__n") or 0
    if (bmp:get("taken") or 0) >= n then
        return false, nil, "exhausted"
    end

    -- 每轮随机看一个 shard。低位/前部 shard 全满也不影响其他 shard；
    -- 接近全满时 conflict 由客户端重试，exact exhausted 由 taken 计数保证。
    local ROUNDS = 12
    for _ = 1, ROUNDS do
        local idx = M.pick_candidate()
        if not idx then break end
        local ok, num, reason = M.occupy(idx, who)
        if ok then return true, num, "locked" end
        -- kv_exists/occupied/lock_timeout 都换候选重试；starting 直接退出。
        if reason == "starting" or reason == "lock_unavailable" then break end
    end

    if (bmp:get("taken") or 0) >= n then
        return false, nil, "exhausted"
    end
    return false, nil, "conflict"
end

-- 调试/验收用：尽量精确地数 seats dict 里的在途仲裁 kv。
-- flush_expired 若平台可用先触发一次惰性回收，再枚举数字键。
-- 注意这是 O(在途 kv 数) 的管理接口，不能放在热路径。
function M.count_live_kv()
    local seats = seats_dict()
    local flushed, flush_api = 0, 0
    if type(seats.flush_expired) == "function" then
        flush_api = 1
        local ok, n = pcall(function() return seats:flush_expired() end)
        if ok and type(n) == "number" then
            flushed = n
            if flushed > 0 then ngx.shared.bmp:incr("kv_flushed", flushed, 0) end
        end
    end
    local keys = seats:get_keys(0) or {}
    local live = 0
    for _, k in ipairs(keys) do
        if type(k) == "string" and k:match("^%d+$") then live = live + 1 end
    end
    return live, flushed, flush_api, #keys
end

return M
