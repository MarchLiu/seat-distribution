-- lcg_stream.lua —— 全局单一 LCG 异步流式生成版（mmap 极致压缩形态）
--
-- 这是系列演化的理论终点：把「数据库」从系统中彻底剥离。
--
-- 状态压缩的极限：
--   整个销售系统的全部持久状态 = LCG 的 4 个整数（state, A, C, cnt），32 字节。
--   库存无需物化：LCG 序列数学保证不重不漏；座位号只在被消费前一刻才生成。
--   崩溃恢复 O(1)：读出 state 直接继续步进，与历史无关（马尔可夫性）。
--
-- mmap 而非 sqlite：
--   sqlite 的核心价值（多并发事务/复杂查询/关系完整性）在本场景全部失效：
--     · 单写者（生产者 timer），无并发控制需求
--     · 写入是 4 个整数的原子更新，无事务边界问题
--     · 无查询，只读一个数字
--   mmap + msync 提供等价的崩溃持久性，成本是一次系统调用而非一个数据库。
--
-- 可靠性频率权衡（教学关键）：
--   每次销售都持久化 = IO 成为瓶颈，违背压缩初衷。
--   每 CHECKPOINT_EVERY 次销售 checkpoint 一次：崩溃丢失最多这个窗口的状态，
--   序列回退，窗口内座位重新生成 —— 业务上接受为「弃票」或「可重售」（看语义）。
--   这个窗口大小本身是一个可交易的旋钮：可靠性 vs 性能，不是非黑即白。
--
-- owner 信息的取舍：
--   LCG 状态压缩了「哪些座位已售」，但压缩不掉「谁占了」——owner 在每次消费时才产生。
--   本教学版本明确放弃 owner 持久化（作业的统计需求由 stat 计数器满足）。
--   生产系统会用 snapshot（本方案的 LCG 状态）+ 增量日志（owner 流水）的混合，
--   即 event sourcing 架构 —— 本设计独立重新发现了它的核心思想。
local bit = require "bit"
local ffi = require "ffi"

ffi.cdef[[
typedef unsigned long size_t;
typedef long long off_t;
typedef long ssize_t;
void *mmap(void *addr, size_t length, int prot, int flags, int fd, off_t offset);
int msync(void *addr, size_t length, int flags);
int munmap(void *addr, size_t length);
int open(const char *pathname, int flags, int mode);
int close(int fd);
int chmod(const char *path, int mode);
int ftruncate(int fd, off_t length);
ssize_t write(int fd, const void *buf, size_t count);
ssize_t pread(int fd, void *buf, size_t count, off_t offset);
]]

local M = {}

local env = function(k, d) return tonumber(os.getenv(k) or "") or d end

local N
local BATCH
local WATER_LO
local WATER_HI
local TIMER_MS
local CHECKPOINT_EVERY

local function fmt(i) return string.format("%04d", i) end

-- ----------------------------------------------------------------------------
-- mmap 状态存储：40 字节 = magic(8) + N(8) + state(8) + A(8) + cnt(8)
-- magic 用于识别有效文件；N 必须匹配当前 SEATS，否则属跨规模污染——
-- 旧 N 的 LCG 参数 (A) 对新 N 不满足 Hull–Dobell，序列性质全错，必须重置。
-- （2026-12-03 实证：27 万残留 cnt=8005 被 2700 万规模恢复，用错误的 A 继续，
--   序列无效且提前触发 lcg_done，生产者停工，消费端全部卡 temporary_empty）
-- ----------------------------------------------------------------------------
local PROT_READ_WRITE = 3   -- PROT_READ|PROT_WRITE
local MAP_SHARED = 1
local MS_SYNC = 4
local O_RDWR = 2
local O_CREAT = 512   -- macOS 0x200（Linux 是 0x40，平台相关！）

local C = ffi.C
local state_ptr = nil   -- uint64_t[4] 映射：[0]=state [1]=A [2]=C [3]=cnt
local map_addr = nil
local ckpt_file

local MAGIC = 0x4C43475354520001  -- "LCGSTR" 标记 + 版本

local function mmap_open(path, n, init_seed, init_A)
    local fd = C.open(path, bit.bor(O_RDWR, O_CREAT), ffi.new("int", 420))
    assert(fd >= 0, "mmap open failed: " .. path)
    C.chmod(path, ffi.new("int", 420))
    C.ftruncate(fd, 40)
    local addr = C.mmap(nil, 40, PROT_READ_WRITE, MAP_SHARED, fd, 0)
    assert(ffi.cast("intptr_t", addr) ~= -1, "mmap failed")
    C.close(fd)
    map_addr = addr
    state_ptr = ffi.cast("uint64_t*", addr)
    -- 布局：[0]=magic [1]=N [2]=state [3]=A [4]=cnt

    local valid = state_ptr[0] == MAGIC and state_ptr[1] == ffi.new("uint64_t", n)
    if valid then
        return true   -- 同规模恢复：沿用 mmap 里的 state/A/cnt
    end
    -- 新建或跨规模污染：完全重置
    state_ptr[0] = MAGIC
    state_ptr[1] = n
    state_ptr[2] = init_seed
    state_ptr[3] = init_A
    state_ptr[4] = 0
    C.msync(addr, 40, MS_SYNC)
    return false
end

local function mmap_checkpoint()
    C.msync(map_addr, 40, MS_SYNC)
end

-- LCG 参数（Hull–Dobell 全周期）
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
-- 生产者（worker 0 的 timer）：状态在 mmap 里，本身就是持久化的
-- ----------------------------------------------------------------------------
local prod_done = false   -- 本地缓存，避免每次读 mmap

local function produce()
    if prod_done then return end
    local stat = ngx.shared.stat
    local q = ngx.shared.queue
    local len = q:llen("pool") or 0
    if len >= WATER_HI then return end

    -- 从 mmap 读当前状态（worker 0 是唯一写者，读到的一定是最新）
    local st = tonumber(state_ptr[2])
    local AA = tonumber(state_ptr[3])
    local CC = 1  -- C 恒为 1
    local cnt = tonumber(state_ptr[4])

    local target = math.min(BATCH, WATER_HI - len, N - cnt)
    for _ = 1, target do
        st = (st * AA + CC) % N
        q:rpush("pool", fmt(st + 1))
        cnt = cnt + 1
    end

    -- 写回 mmap（内存写，几乎零成本）
    state_ptr[2] = st
    state_ptr[4] = cnt
    stat:set("produced", cnt)

    -- checkpoint：每 CHECKPOINT_EVERY 次销售刷一次盘
    if cnt % CHECKPOINT_EVERY < target or cnt >= N then
        mmap_checkpoint()
    end

    if cnt >= N then
        prod_done = true
        stat:set("lcg_done", 1)
        mmap_checkpoint()  -- 终态必刷盘
        ngx.log(ngx.WARN, "lcg-stream 生产者：序列用尽 cnt=", cnt)
    end
end

-- ----------------------------------------------------------------------------
-- 初始化
-- ----------------------------------------------------------------------------
function M.init_worker()
    N = env("SEATS", 300)
    BATCH = env("LCG_BATCH", 2000)
    WATER_LO = env("LCG_WATER_LO", 1000)
    WATER_HI = env("LCG_WATER_HI", 4000)
    TIMER_MS = env("LCG_TIMER_MS", 20)
    CHECKPOINT_EVERY = env("LCG_CHECKPOINT", 1000)

    local stat = ngx.shared.stat
    stat:safe_set("n", N)
    stat:safe_set("workers", ngx.worker.count())
    stat:safe_set("taken_total", 0, 0)
    stat:safe_set("lcg_done", 0)

    if ngx.worker.id() == 0 then
        ckpt_file = os.getenv("SEAT_STATE") or (ngx.config.prefix() .. "lcg-state.bin")
        local AA, CC = lcg_params(N)
        local seed = math.random(0, N - 1)
        local recovered = mmap_open(ckpt_file, N, seed, AA)
        if recovered then
            ngx.log(ngx.WARN, "lcg-stream 恢复状态 state=", tonumber(state_ptr[2]),
                    " cnt=", tonumber(state_ptr[4]), "/", N)
        else
            ngx.log(ngx.WARN, "lcg-stream 全新状态 seed=", seed, " A=", AA, " N=", N)
        end

        -- 链式 .at（macOS .every 在 init_worker 里静默失效）
        local function tick(p)
            if p then return end
            produce()
            ngx.timer.at(TIMER_MS / 1000, tick)
        end
        ngx.timer.at(0, tick)
        ngx.log(ngx.WARN, "lcg-stream 生产者启动 mmap=", ckpt_file,
                " checkpoint_every=", CHECKPOINT_EVERY)
    end
end

-- ----------------------------------------------------------------------------
-- 持久化：owner 流水（可选，极简）。本版接受 owner 丢失换极致简洁。
-- 真正落盘的责任由 mmap checkpoint 承担，这里只留一个空 hook 保持接口一致。
-- ----------------------------------------------------------------------------
function M.init_persister()
    -- mmap 方案里持久化就是 mmap 本身，无需独立 persister。
    -- 保留空函数以维持与系列其它变体的接口一致性。
    _G.__seat_final_flush = function()
        if map_addr then mmap_checkpoint() end
    end
end

-- ----------------------------------------------------------------------------
-- 消费（所有 worker）：lpop 原子即凭证
-- ----------------------------------------------------------------------------
function M.serve_lock(who)
    local q = ngx.shared.queue
    local stat = ngx.shared.stat
    local num = q:lpop("pool")
    if num then
        stat:incr("taken_total", 1, 0)
        -- 注意：不再 rpush owner 流水到 "q"。mmap 方案放弃 owner 持久化，
        -- 且 init_persister 是空 hook——若继续写入，流水无人消费会撑爆
        -- lua_shared_dict queue 32m，反过来堵塞 pool 的生产 rpush，
        -- 造成 produced 暴涨而 pool 恒空、消费端 temporary_empty 死循环的连环故障。
        -- （2026-12-03 实证：pending 52 万 persisted 0 的死锁现场）
        return ngx.say('{"number":"' .. num .. '","result":"success","code":0}')
    end

    if (stat:get("lcg_done") or 0) == 1 then
        ngx.status = 409
        return ngx.say('{"result":"exhausted","code":409,"terminal":true}')
    end
    ngx.status = 409
    return ngx.say('{"result":"temporary_empty","code":409,"terminal":false}')
end

return M
