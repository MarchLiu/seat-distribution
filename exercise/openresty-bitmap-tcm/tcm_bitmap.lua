-- tcmalloc 式线程本地座位缓存（"票沓"）的核心逻辑（被 conf/nginx.conf 的各 endpoint 复用）。
--
-- -----------------------------------------------------------------------------
-- 架构：每个窗口（worker）提前领一沓票，卖完再领
-- -----------------------------------------------------------------------------
-- bitmap-ttl 的每个 lock_random 都要走完整条 shared dict 操作链：
-- 随机看 shard（bmp:get 4KB）-> resty-lock -> seats:add -> 翻 bit（bmp:set 4KB）
-- -> 计数器 -> 落盘队列，约 6 次 zone 锁 + 两次 4KB blob 拷贝。
-- 本变体借鉴 tcmalloc 的 thread-cache 思想：每个 worker 在自己的 Lua 内存里
-- （非共享、无锁、零拷贝）维护一个小 freelist 缓存——"票沓"。热路径只剩：
--   1. 本地 pop 一个座位号（纯 Lua，零成本）；
--   2. seats:add(num, owner, TTL) 仲裁（唯一不可省略的 shared 操作）；
--   3. 计数器 incr + 落盘队列 rpush。
-- 每 CACHE_SIZE（默认 100）次售票才 refill 一次：refill 在分片锁内扫 bitmap，
-- 批量提取空闲座位并【预清 bit】（方案 A），摊薄后锁与拷贝成本降到约 1%。
--
-- -----------------------------------------------------------------------------
-- 设计决策：方案 A「refill 时预清 bit」 vs 方案 B「refill 只读不改」
-- -----------------------------------------------------------------------------
-- 选 A，理由：
--   1. 预分配语义显式化：bit=0 的含义变成「已卖出 或 已被某个窗口领走」，
--      其他 worker 的 refill 绝不会重复提取同一批座位，seats:add 失败率最低
--      （正常运作下趋近于 0；代码仍保留陈旧丢弃逻辑作为防御）；
--   2. 热路径零 bitmap 操作：成交时不用再翻 bit（refill 时已清），
--      方案 B 成交时必须 lock + 4KB 读-改-写，那就退回 bitmap-ttl 的成本结构；
--   3. 崩溃语义反而自愈合：worker 崩溃时票沓里没卖出去的座位随进程消失，
--      bit 已清但 sqlite 无记录——非 --keep 重启这批座位永久损失（票作废）；
--      --keep 恢复时位图从 sqlite 重建，这些座位变回空闲（票回库）。
-- 代价（诚实记录）：
--   * 运行中 bitmap 是「卖出+已领走」的超集，不再精确等于已卖——
--     精确对账前先调 POST /internal/drain 让各窗口把没卖完的票交回总库；
--   * 指定座位 /lock 只能锁「既没卖出也没被任何窗口预领」的座位，
--     被预领的座位对该接口返回 409（窗口领票期间票务图上显示不可选）。
--
-- -----------------------------------------------------------------------------
-- 正确性论证（零超卖不变）
-- -----------------------------------------------------------------------------
-- seats:add 仍是唯一仲裁者，与 bitmap-ttl 完全相同的时序论证：
--   * 票沓提取：refill 在分片锁内完成「扫 bit -> 预清 -> 写回」，原子；
--     同一座位不可能同时出现在两个 worker 的票沓里（bit 已清即不可再提取）；
--   * 成交：pop -> seats:add 之间没有 yield；add 成功后 kv 在 T 秒内活着，
--     bit 早已是 0，任何路径（lock_random / 指定 lock）都不可能重售；
--   * drain 交回：只交回【从未成交】的座位（没有 kv 存在），bit 翻回空闲后
--     重新可被提取/指定锁定；成交过的座位永不回库（bit 单调不清零）。
--   * 崩溃窗口与 bitmap-ttl 相同且更窄：pop/add 之后没有任何会 yield 的 API。
--
-- 关键不变量：
--   1. 成交座位的 bit 单调：1 -> 0，绝不反向；未成交的预领座位可经 drain 回库；
--   2. seats kv 只是「仲裁凭证」，带 TTL，不是长期事实；
--   3. 票沓是 per-worker Lua 内存，绝不进 shared dict，无锁无拷贝；
--   4. 跨平台零依赖：纯 Lua 数据结构 + lua_shared_dict 官方 API +
--      LuaJIT 内置 bit 库（openresty 各平台一致）；不使用 ffi。
local bit = require "bit"
local resty_lock = require "resty.lock"

local band, lshift = bit.band, bit.lshift
local floor = math.floor

local M = {}

-- 每个 bitmap shard 4096 字节 = 32768 个座位（与 bitmap-ttl 相同，理由见该变体）。
M.SHARD_BYTES = 4096

-- 票沓容量：每个 worker 最多预领多少张票。
-- tcmalloc 对照：thread-cache 越小越省内存、越少"闲置内存困在缓存里"，
-- 越大越省 refill（central heap 加锁）频率。100 张 = 每 worker 每卖 100 票
-- 才回总库领一次；16 workers 全满最多 1600 座困在票沓里（占座尾期可见）。
local function cache_size()
    return tonumber(os.getenv("SEAT_CACHE") or "100") or 100
end
M.cache_size = cache_size

local function seats_dict() return ngx.shared.seats end
local function bmp_dict() return ngx.shared.bmp end
local function queue_dict() return ngx.shared.queue end

function M.ttl()
    -- 宽限期 T，语义与 bitmap-ttl 相同：必须远大于单请求内 pop->add 的 CPU 间隔。
    return tonumber(os.getenv("SEAT_TTL") or "1") or 1
end

function M.seat_number(idx)
    -- %04d 只是最小宽度：2700 万座会自然输出 8 位，不截断。
    return string.format("%04d", idx)
end

-- idx(1-based) -> shard(0-based), shard 内字节 offset(1-based), bitpos(0..7)
function M.pos(idx)
    local z = idx - 1
    local bytepos = floor(z / 8)
    local shard = floor(bytepos / M.SHARD_BYTES)
    local off = bytepos % M.SHARD_BYTES + 1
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

-- 用字节值表重建 blob（纯 Lua，无 ffi）。
-- 4096 次 byte()/表写是微秒级×几十微秒；string.char 分块 unpack 避免 Lua 栈上限。
local function bytes_to_blob(t, len)
    local parts, nchunk = {}, floor((len + 255) / 256)
    for c = 1, nchunk do
        local s = (c - 1) * 256 + 1
        local e = math.min(s + 255, len)
        parts[c] = string.char(unpack(t, s, e))
    end
    return table.concat(parts)
end
M.bytes_to_blob = bytes_to_blob

local function blob_to_bytes(blob)
    local len = #blob
    local t = {}
    for i = 1, len do t[i] = blob:byte(i) end
    return t, len
end
M.blob_to_bytes = blob_to_bytes

local function new_shard_lock()
    local lock, lerr = resty_lock:new("locks", {
        exptime = 1,
        timeout = 1,
        step = 0.001,
        max_step = 0.01,
    })
    if not lock then
        ngx.log(ngx.ERR, "resty.lock 初始化失败: ", lerr)
        return nil
    end
    return lock
end

-- -----------------------------------------------------------------------------
-- 票沓（thread-local freelist）：模块级 Lua 状态。
-- 每个 worker 进程有独立 Lua VM，模块只加载一次，因此这就是 per-worker 缓存：
-- 不进 shared dict，无锁、无拷贝、无跨 worker 竞争。
-- -----------------------------------------------------------------------------
local cache = {}     -- 座位号栈（1-based idx）
local cache_n = 0

function M.cache_count() return cache_n end

-- refill：回总库领票。在分片锁内扫 shard，批量提取空闲座位并预清 bit。
-- 返回本次领到的票数。
function M.refill()
    local seats, bmp = seats_dict(), bmp_dict()
    local n = seats:get("__n") or 0
    local shards = bmp:get("shards") or 0
    if n == 0 or shards == 0 then return 0 end

    -- 全部座位要么已卖、要么已困在各窗口票沓里时，扫也白扫：直接放弃。
    -- taken 是实际成交数，cached_total 是所有 worker 票沓里的未售座位总数。
    local taken = bmp:get("taken") or 0
    local cached = bmp:get("cached_total") or 0
    if taken + cached >= n then return 0 end

    local want = cache_size() - cache_n
    if want <= 0 then return 0 end

    local got = 0
    local ROUNDS = 4
    for _ = 1, ROUNDS do
        if got >= want then break end
        local shard = math.random(shards) - 1
        local skey = M.shard_key(shard)
        local lock = new_shard_lock()
        if not lock then break end
        local elapsed, lerr = lock:lock("bmp:" .. shard)
        if elapsed then
            if elapsed > 0 then
                bmp:incr("lock_wait_events", 1, 0)
                bmp:incr("lock_wait_ms", floor(elapsed * 1000 + 0.5), 0)
            end
            local blob = bmp:get(skey)
            if blob then
                -- 把 shard 读进字节表，扫空闲 bit，就地标记为已领走，最后一次性写回。
                -- 批量提取 cost = 一次锁 + 一次 4KB 读 + 一次 4KB 写，摊到 100 张票上约 1%。
                local t, len = blob_to_bytes(blob)
                local extracted = {}
                for bi = 1, len do
                    local byte = t[bi]
                    if byte ~= 0 then
                        for b = 0, 7 do
                            if band(byte, lshift(1, b)) ~= 0 then
                                local idx = (shard * M.SHARD_BYTES + bi - 1) * 8 + b + 1
                                if idx >= 1 and idx <= n then
                                    extracted[#extracted + 1] = idx
                                    byte = band(byte, 255 - lshift(1, b))  -- 预清
                                    got = got + 1
                                    if got >= want then break end
                                end
                            end
                        end
                        t[bi] = byte
                        if got >= want then break end
                    end
                end
                if #extracted > 0 then
                    local setok, seterr = bmp:set(skey, bytes_to_blob(t, len))
                    if setok then
                        for _, idx in ipairs(extracted) do
                            cache_n = cache_n + 1
                            cache[cache_n] = idx
                        end
                        bmp:incr("cached_total", #extracted, 0)
                        bmp:incr("refill_seats", #extracted, 0)
                    else
                        -- 写回失败 = 提取没有生效（bit 仍空闲），绝不能把票装进票沓，
                        -- 否则会出现两位窗口持有同一张票。丢弃本批，记错误日志。
                        ngx.log(ngx.ERR, "refill shard 写回失败 ", skey, ": ", seterr)
                        got = got - #extracted
                    end
                end
            end
            lock:unlock()
        else
            bmp:incr("lock_timeouts", 1, 0)
        end
    end
    if got > 0 then bmp:incr("refills", 1, 0) end
    return got
end

-- lock_random 热路径：票沓 pop -> seats:add 仲裁 -> 计数 + 落盘队列。
-- 不碰 bitmap、不碰 resty-lock、没有 4KB 拷贝；add 之后没有任何 yield API。
function M.lock_random(who)
    local seats, bmp, queue = seats_dict(), bmp_dict(), queue_dict()
    local n = seats:get("__n") or 0
    if n == 0 then return false, nil, "starting" end
    if (bmp:get("taken") or 0) >= n then
        return false, nil, "exhausted"
    end

    -- 陈旧票防御上限：方案 A 下 seats:add 失败几乎不可能（预清保证票沓互斥），
    -- 这里只兜底；连续失败太多说明状态异常，退出来让客户端重试。
    local MAX_STALE = 8
    local stale = 0
    while stale < MAX_STALE do
        if cache_n == 0 then
            if M.refill() == 0 then break end
        end
        local idx = cache[cache_n]
        cache[cache_n] = nil
        cache_n = cache_n - 1
        local num = M.seat_number(idx)
        local added = seats:add(num, who, M.ttl())
        -- 无论成败，这张票都已离开票沓（成功的成交了，失败的丢弃）。
        bmp:incr("cached_total", -1, 0)
        if added then
            -- ===== 无 yield 原子序列 =====
            bmp:incr("taken", 1, 0)
            bmp:incr("kv_added", 1, 0)
            -- ===== 结束 =====
            local qok, qerr = queue:rpush("q", num .. "|" .. who)
            if not qok then
                ngx.log(ngx.ERR, "落盘队列 rpush 失败: ", qerr)
            end
            return true, num, "locked"
        end
        -- 陈旧票：别的通道已先成交（防御路径，方案 A 正常运作下不应出现）。
        -- 丢弃该号取下一个；kv 里已有别人，绝不能重售也不能再领。
        stale = stale + 1
        bmp:incr("stale_pops", 1, 0)
    end

    if (bmp:get("taken") or 0) >= n then
        return false, nil, "exhausted"
    end
    return false, nil, "conflict"
end

-- drain：窗口把没卖完的票交回总库。
-- 只交回从未成交的座位（这些座位没有 kv、没有 sqlite 记录），
-- bit 翻回空闲后重新可被提取或指定锁定。在分片锁内批量翻转。
-- 教学对照：这是「窗口下班前结清交回票根」；worker 崩溃则是「票作废」，
-- 两条路径的语义差异写进 readme。
function M.drain()
    if cache_n == 0 then return 0 end
    local bmp = bmp_dict()
    local n = seats_dict():get("__n") or 0

    -- 按 shard 分组，每 shard 一次锁批量翻回。
    local by_shard = {}
    for i = 1, cache_n do
        local idx = cache[i]
        local shard, off, bitpos = M.pos(idx)
        local g = by_shard[shard]
        if not g then g = {} by_shard[shard] = g end
        g[#g + 1] = idx
    end

    local returned = 0
    for shard, indices in pairs(by_shard) do
        local skey = M.shard_key(shard)
        local lock = new_shard_lock()
        if lock then
            local elapsed = lock:lock("bmp:" .. shard)
            if elapsed then
                local blob = bmp:get(skey)
                if blob then
                    local t, len = blob_to_bytes(blob)
                    for _, idx in ipairs(indices) do
                        if idx >= 1 and idx <= n then
                            local z = idx - 1
                            local bi = floor((z % (M.SHARD_BYTES * 8)) / 8) + 1
                            local bpos = z % 8
                            t[bi] = bit.bor(t[bi], lshift(1, bpos))  -- 翻回空闲
                            returned = returned + 1
                        end
                    end
                    local setok, seterr = bmp:set(skey, bytes_to_blob(t, len))
                    if not setok then
                        ngx.log(ngx.ERR, "drain shard 写回失败 ", skey, ": ", seterr)
                        returned = returned - #indices
                    end
                end
                lock:unlock()
            end
        end
    end

    if returned > 0 then
        bmp:incr("cached_total", -returned, 0)
        bmp:incr("drained_total", returned, 0)
    end
    cache = {}
    cache_n = 0
    return returned
end

-- 指定座位原子占座（/lock 端点）：与 bitmap-ttl 相同的分片锁临界区。
-- 语义差异（方案 A 的代价）：被窗口预领的座位 bit 已是 0，本接口返回 409——
-- 对挑座用户来说，这些座位在票务图上就是「不可选」。
function M.occupy(idx, who)
    local seats, bmp, queue = seats_dict(), bmp_dict(), queue_dict()
    local n = seats:get("__n") or 0
    if idx < 1 or idx > n then return false, nil, "not_found" end

    local shard, off, bitpos = M.pos(idx)
    local skey = M.shard_key(shard)

    local lock = new_shard_lock()
    if not lock then return false, nil, "lock_unavailable" end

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

    if not bit_is_free(blob, off, bitpos) then
        lock:unlock()
        return false, nil, "occupied"
    end

    local num = M.seat_number(idx)
    local added = seats:add(num, who, M.ttl())
    local repaired = false
    if not added then
        local owner = seats:get(num)
        if owner ~= who then
            lock:unlock()
            return false, nil, "kv_exists"
        end
        repaired = true
    end

    -- ===== 无 yield 原子序列 =====
    blob = flip_to_occupied(blob, off, bitpos)
    local setok, seterr = bmp:set(skey, blob)
    if not setok then
        ngx.log(ngx.ERR, "bitmap shard 写回失败 ", skey, ": ", seterr)
        lock:unlock()
        return false, nil, "bitmap_set_failed"
    end
    bmp:incr("taken", 1, 0)
    if not repaired then bmp:incr("kv_added", 1, 0) end
    -- ===== 原子序列结束 =====

    lock:unlock()

    local qok, qerr = queue:rpush("q", num .. "|" .. who)
    if not qok then
        ngx.log(ngx.ERR, "落盘队列 rpush 失败: ", qerr)
    end
    return true, num, repaired and "repaired" or "locked"
end

-- drain 广播检查：每个 worker 的 timer 定期调用。
-- POST /internal/drain 只是把 bmp:drain_epoch 加一；各 worker 发现纪元变了
-- 就在自己的 timer 里交回票沓——HTTP 请求只落在一个 worker 上，
-- 而票沓是 per-worker 内存，必须这样广播。
function M.check_drain()
    local bmp = bmp_dict()
    local epoch = bmp:get("drain_epoch") or 0
    if epoch ~= (M._drained_epoch or 0) then
        M._drained_epoch = epoch
        return M.drain()
    end
    return 0
end

-- 调试/验收用：尽量精确地数 seats dict 里的在途仲裁 kv（与 bitmap-ttl 相同）。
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
