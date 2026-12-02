-- 每个 nginx worker 一份：仲裁连接 + 位图副本 + 增量同步游标 + list 预序列化缓存。
--
-- 数据流：
--   lock  ──► file-backed sqlite(WAL) 单条原子 UPDATE（唯一权威）
--   sync  ◄── 每个 worker 自己的 timer 按 locked_at 游标增量 SELECT，翻转自己的位图副本
--   list  ◄── 位图副本 → 按 4096 座分块预序列化 JSON，只重建被修改的块
local ffi = require "ffi"
local sq  = require "lua_sqlite"
local bit = require "bit"
local band, bor, lshift = bit.band, bit.bor, bit.lshift

local M = {}
local env = function(k, d) return tonumber(os.getenv(k) or "") or d end

M.N          = env("SEATS", 300)
M.SYNC_MS    = env("SYNC_MS", 100)        -- 同步周期
M.REBUILD_MS = env("REBUILD_MS", 200)     -- list 缓存重建的最小间隔（限流）
M.OVERLAP_MS = env("OVERLAP_MS", 2000)    -- 回看窗口（兜底时钟回拨）
M.DEEP_MS    = env("DEEP_MS", 1000)       -- 每隔多久做一次带回看窗口的"深扫"；其余周期游标精确前进
M.PAGE       = env("SYNC_PAGE", 20000)    -- 单页最大行数，页间 ngx.sleep(0) 让出事件循环
M.BUSY_MS    = env("SQLITE_BUSY_MS", 0)   -- >0: sqlite 在 C 里阻塞等锁；0: 立刻 BUSY，Lua 层非阻塞退避
M.LIST_MODE  = os.getenv("LIST_MODE") or "chunk"   -- naive | full | chunk （见 readme 优化轨迹）
M.GZ_LEVEL   = env("GZ_LEVEL", 3)         -- 0=不预压缩；1..9=预压缩级别（见 readme 压缩级别对照）
M.INC_OVERLAP_MS = env("INC_OVERLAP_MS", 250)  -- ?since= 增量响应的服务端回看窗口（兜底时钟回拨；闭区间+幂等，重复行无害）
M.INC_PAGE   = env("INC_PAGE", 50000)     -- 单次增量响应的最大行数（超出靠下轮 since 继续收敛；不会丢）
local CHUNK  = 4096
local MAX_TRY = 400

-- 时间戳在 SQL 内部取（写锁持有期间求值）：毫秒级整数。
-- 单条 UPDATE 自动提交 == BEGIN IMMEDIATE + 单语句 + COMMIT：写锁在 UPDATE 开始时取得、提交时释放，
-- 所以提交顺序 == 时间戳顺序（同毫秒内的多行是并列的，靠 >= 游标兜住）。
local NOW_SQL = "CAST((julianday('now')-2440587.5)*86400000 AS INTEGER)"

function M.path() return os.getenv("SEAT_DB") or (ngx.config.prefix() .. "seat-sqlite-bitmap.db") end
function M.fmt(i) return string.format("%04d", i) end

-- ---------------------------------------------------------------------------
-- 建表 + 预填（在 master 的 init_by_lua 里调用一次，worker fork 之前，无并发）
-- ---------------------------------------------------------------------------
-- macOS 关键约束：master 进程【不能】用 FFI 打开 sqlite——libsqlite3 的 openDatabase 内部使用
-- os_signpost/os_log，该子系统不是 fork 安全的：master 初始化后 fork 出的 worker 继承的是失效状态，
-- worker 首次 sqlite3_open 会在 os_signpost_id_make_with_pointer 里 SIGSEGV（实测崩溃循环，
-- crash report 堆栈 openDatabase→os_signpost_enabled→_os_log_preferences_refresh）。
-- 因此预填优先走 sqlite3 CLI 子进程（独立进程，与 os_log 无关）；CLI 缺失时回退 FFI（Linux 无此问题）。
function M.prepare_db()
    local n = M.N
    local t0 = os.clock()
    local prefill = "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;" ..
        "CREATE TABLE IF NOT EXISTS seat (number TEXT PRIMARY KEY, owner TEXT, locked_at INTEGER DEFAULT NULL) WITHOUT ROWID;" ..
        "CREATE INDEX IF NOT EXISTS seat_locked_at ON seat(locked_at) WHERE locked_at IS NOT NULL;" ..
        "BEGIN IMMEDIATE;" ..
        "WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM c WHERE i<" .. n ..
        ") INSERT OR IGNORE INTO seat(number) SELECT printf('%04d', i) FROM c;" ..
        "DELETE FROM seat WHERE locked_at IS NULL AND CAST(number AS INTEGER) > " .. n .. ";" ..
        "COMMIT;"
    local function shq(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
    if os.execute("command -v sqlite3 >/dev/null 2>&1") then
        -- have 用 CLI 查（库可能刚建为空）
        local ph = io.popen("sqlite3 " .. shq(M.path()) .. " 'SELECT count(*) FROM seat' 2>/dev/null")
        local have = tonumber(ph and ph:read("*l") or "") or -1
        if ph then ph:close() end
        if have ~= n then
            ngx.update_time()
            local w0 = ngx.now()
            local cmd = "sqlite3 " .. shq(M.path()) .. " " .. shq(prefill)
            local ok = os.execute(cmd)
            assert(ok, "prepare_db: sqlite3 CLI 预填失败")
            ngx.update_time()
            ngx.log(ngx.WARN, "prepare_db(CLI): 座位=", n, " 原有行=", have, " 预填/校正耗时(wall)=",
                    string.format("%.3f", ngx.now() - w0), "s db=", M.path())
        else
            -- 行数一致也要确保 WAL/索引存在（幂等，廉价）
            os.execute("sqlite3 " .. shq(M.path()) .. " " .. shq("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;"))
            ngx.log(ngx.WARN, "prepare_db(CLI): 座位=", n, " 原有行=", have, " 行数一致跳过预填 db=", M.path())
        end
        return
    end
    -- FFI 回退（无 sqlite3 CLI 的环境；macOS 上有 fork 崩溃风险，见上方注释）
    ngx.log(ngx.WARN, "prepare_db: 未找到 sqlite3 CLI，回退 FFI（macOS 有 worker fork 后 SIGSEGV 风险）")
    local db = assert(sq.open(M.path(), 5000))
    assert(sq.exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;"))
    assert(sq.exec(db, "CREATE TABLE IF NOT EXISTS seat (number TEXT PRIMARY KEY, owner TEXT, locked_at INTEGER DEFAULT NULL) WITHOUT ROWID"))
    assert(sq.exec(db, "CREATE INDEX IF NOT EXISTS seat_locked_at ON seat(locked_at) WHERE locked_at IS NOT NULL"))
    local have = sq.scalar(db, "SELECT count(*) FROM seat")
    if have ~= n then
        assert(sq.exec(db, "BEGIN IMMEDIATE"))
        assert(sq.exec(db, "WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM c WHERE i<" .. n ..
            ") INSERT OR IGNORE INTO seat(number) SELECT printf('%04d', i) FROM c"))
        assert(sq.exec(db, "DELETE FROM seat WHERE locked_at IS NULL AND CAST(number AS INTEGER) > " .. n))
        assert(sq.exec(db, "COMMIT"))
    end
    ngx.log(ngx.WARN, "prepare_db: 座位=", n, " 原有行=", have, " 预填/校正耗时(cpu)=",
            string.format("%.3f", os.clock() - t0), "s db=", M.path())
    sq.close(db)
end

-- ---------------------------------------------------------------------------
-- worker 内部状态
-- ---------------------------------------------------------------------------
local wdb, upd, sel, rd_first, rd_next, rd_inc, rd_maxts
local bm            -- uint8_t[nbyte]，bit=1 空闲
local nbyte
local taken = 0
local cursor = 0    -- last_locked_at（毫秒），只前进不后退
local dirty = {}    -- chunk 编号 -> true
local ndirty = 0
local chunk_all, chunk_free = {}, {}
M.ready = false
local nchunk

function M.connect()
    if wdb then return end
    wdb = assert(sq.open(M.path(), 5000))          -- 启动期 16 个 worker 同时 PRAGMA，允许阻塞等锁
    assert(sq.exec(wdb, "PRAGMA synchronous=NORMAL;"))
    sq.busy_timeout(wdb, M.BUSY_MS)
    upd = assert(sq.prepare(wdb, "UPDATE seat SET owner=?1, locked_at=" .. NOW_SQL .. " WHERE number=?2 AND locked_at IS NULL"))
    sel = assert(sq.prepare(wdb, "SELECT owner FROM seat WHERE number=?1"))
    -- 同步用独立连接（独立事务视图；WAL 下读不阻塞写）
    M.rdb = assert(sq.open(M.path(), M.BUSY_MS))
    rd_first = assert(sq.prepare(M.rdb, "SELECT number, locked_at FROM seat WHERE locked_at >= ?1 ORDER BY locked_at, number LIMIT " .. M.PAGE))
    rd_next  = assert(sq.prepare(M.rdb, "SELECT number, locked_at FROM seat WHERE locked_at >= ?1 AND (locked_at, number) > (?1, ?2) ORDER BY locked_at, number LIMIT " .. M.PAGE))
    -- ?since= 增量：同一条查询同时服务"首次全量(since<=0)"与"增量(>0)"，都走 locked_at 部分索引
    rd_inc = assert(sq.prepare(M.rdb, "SELECT number, locked_at FROM seat WHERE locked_at >= ?1 ORDER BY locked_at, number LIMIT " .. (M.INC_PAGE + 1)))
    rd_maxts = assert(sq.prepare(M.rdb, "SELECT max(locked_at) FROM seat"))
end

local stat = function() return ngx.shared.stat end

-- 返回 "ok" | "dup"(已被占) | "same"(同一用户重复锁，幂等成功) | "busy"(重试耗尽)
function M.take(number, who)
    local st = stat()
    local tries = 0
    while true do
        -- 必须在每次 step 前重新绑定：BUSY 退避时 ngx.sleep 会让出，同 worker 的其他请求会复用同一个
        -- prepared statement 并改写绑定（第一版的 bug：持锁竞争下用户 A 会误锁到用户 B 的座位）。
        -- bind→step 之间无让出点，因此是安全的。
        sq.bind_text(upd, 1, who); sq.bind_text(upd, 2, number)
        local rc = sq.step(upd)
        sq.reset(upd)
        if rc == sq.DONE then
            if sq.changes(wdb) == 1 then return "ok" end
            -- 0 行：已被占。顺带判断是否同一用户重复锁（沿用原版幂等语义）
            sq.bind_text(sel, 1, number)
            local same = sq.step(sel) == sq.ROW and sq.column_text(sel, 0) == who
            sq.reset(sel)
            return same and "same" or "dup"
        end
        if rc == sq.BUSY or rc == sq.LOCKED then
            st:incr("busy_lock", 1, 0)
            tries = tries + 1
            if tries > MAX_TRY then st:incr("busy_giveup", 1, 0); return "busy" end
            ngx.sleep(math.min(0.0002 * tries, 0.005))
        else
            ngx.log(ngx.ERR, "sqlite step rc=", rc, " ", sq.errmsg(wdb))
            return "busy"
        end
    end
end

-- ---------------------------------------------------------------------------
-- 位图副本
-- ---------------------------------------------------------------------------
local function init_bitmap()
    nbyte = math.floor((M.N + 7) / 8)
    bm = ffi.new("uint8_t[?]", nbyte)
    ffi.fill(bm, nbyte, 255)
    local rem = M.N % 8
    if rem ~= 0 then bm[nbyte - 1] = lshift(1, rem) - 1 end   -- 尾部不存在的座位不算空闲
    taken = 0
    nchunk = math.ceil(M.N / CHUNK)
    for c = 1, nchunk do dirty[c] = true end
    ndirty = nchunk
end

local function mark(idx)
    local b = math.floor((idx - 1) / 8)
    local m = lshift(1, (idx - 1) % 8)
    if band(bm[b], m) ~= 0 then
        bm[b] = band(bm[b], 255 - m)
        taken = taken + 1
        local c = math.floor((idx - 1) / CHUNK) + 1
        if not dirty[c] then dirty[c] = true; ndirty = ndirty + 1 end
    end
end

local function is_free(idx)
    return band(bm[math.floor((idx - 1) / 8)], lshift(1, (idx - 1) % 8)) ~= 0
end

-- ---------------------------------------------------------------------------
-- 增量同步。返回 拉取行数, 是否成功
-- ---------------------------------------------------------------------------
local syncing = false
local last_deep = 0
function M.sync()
    if syncing then return 0 end
    syncing = true
    local s = stat()
    ngx.update_time()
    local t0 = ngx.now()
    local deep = (t0 * 1000 - last_deep) >= M.DEEP_MS
    local start = cursor
    if deep and start > 0 then start = math.max(0, start - M.OVERLAP_MS) end
    local maxts, rows, pages = cursor, 0, 0
    local ok = true
    local stmt, last_ts, last_num = rd_first, nil, nil
    while true do
        sq.bind_int(stmt, 1, start)
        if last_ts then
            sq.bind_text(stmt, 2, last_num)
            sq.bind_int(stmt, 1, last_ts)
        end
        local got = 0
        while true do
            local rc = sq.step(stmt)
            if rc == sq.ROW then
                local num = sq.column_text(stmt, 0)
                local ts = sq.column_int(stmt, 1)
                local idx = tonumber(num)
                if idx and idx >= 1 and idx <= M.N then mark(idx) end
                if ts > maxts then maxts = ts end
                last_ts, last_num = ts, num
                got = got + 1
            elseif rc == sq.DONE then
                break
            else
                -- BUSY 等：本周期作废，游标不推进，下周期重试（位图置位幂等，无副作用）
                s:incr("busy_sync", 1, 0)
                ok = false
                break
            end
        end
        sq.reset(stmt)
        rows = rows + got
        pages = pages + 1
        if not ok or got < M.PAGE then break end
        stmt = rd_next
        ngx.sleep(0)           -- 大批量增量/首次全量装载：分页，页间让出事件循环
    end
    if ok then
        if maxts > cursor then cursor = maxts end    -- 只前进不后退；空结果时游标保持不变
        if deep then last_deep = t0 * 1000 end
    end
    ngx.update_time()
    local dt = ngx.now() - t0
    s:incr("sync_polls", 1, 0)
    s:incr("sync_rows", rows, 0)
    if rows == 0 then s:incr("sync_empty", 1, 0) end
    s:incr("sync_us", math.floor(dt * 1e6), 0)
    if dt * 1000 > (tonumber(s:get("sync_max_ms")) or 0) then s:set("sync_max_ms", dt * 1000) end
    syncing = false
    return rows, ok
end

-- ---------------------------------------------------------------------------
-- list 预序列化缓存
-- ---------------------------------------------------------------------------
local function item(i, st) return '{"id":' .. i .. ',"number":"' .. string.format("%04d", i) .. '","status":' .. st .. '}' end

local function build_chunk(c)
    local lo, hi = (c - 1) * CHUNK + 1, math.min(c * CHUNK, M.N)
    local all, free, nf = {}, {}, 0
    for i = lo, hi do
        local st = is_free(i) and 1 or 0
        local it = item(i, st)
        all[#all + 1] = it
        if st == 1 then nf = nf + 1; free[nf] = it end
    end
    chunk_all[c] = table.concat(all, ",")
    chunk_free[c] = nf > 0 and table.concat(free, ",") or ""
end

-- ---------------------------------------------------------------------------
-- gzip 预压缩（FFI 调 zlib）：每块独立压成一个 gzip member，member 之间可直接拼接
-- （RFC1952 允许多 member，解压结果 == 各块明文串联）。重建时只重压被修改的块。
-- ---------------------------------------------------------------------------
ffi.cdef[[
typedef struct { const unsigned char *next_in; unsigned int avail_in; unsigned long total_in;
  unsigned char *next_out; unsigned int avail_out; unsigned long total_out;
  const char *msg; void *state; void *zalloc; void *zfree; void *opaque;
  int data_type; unsigned long adler; unsigned long reserved; } dsh_zstream;
int deflateInit2_(dsh_zstream *s, int level, int method, int wbits, int mem, int strategy, const char *ver, int sz);
int deflate(dsh_zstream *s, int flush);
int deflateEnd(dsh_zstream *s);
unsigned long deflateBound(dsh_zstream *s, unsigned long n);
unsigned long crc32(unsigned long crc, const unsigned char *buf, unsigned int len);
unsigned long crc32_combine(unsigned long c1, unsigned long c2, long len2);
]]
local zlib = ffi.load("z")
local zs = ffi.new("dsh_zstream[1]")
local zbuf, zbuf_n = nil, 0
-- 单个 gzip member 由若干"片段"拼成：每片是 raw deflate(Z_SYNC_FLUSH 结尾，字节对齐、独立字典)，
-- 附带明文 crc32/长度；整体 = 10 字节头 + 各片 raw + 空终止块 + crc32_combine 得到的 trailer。
-- 这样重建只重压被修改的块，输出又是【单 member】（curl --compressed 不支持多 member 串联，实测只解出第一个 member）。
local function gz_piece(str, level)
    local n = #str
    ffi.fill(zs, ffi.sizeof(zs), 0)
    assert(zlib.deflateInit2_(zs, level, 8, -15, 8, 0, "1.2.12", ffi.sizeof(zs)) == 0)
    local bound = tonumber(zlib.deflateBound(zs, n)) + 64
    if bound > zbuf_n then zbuf = ffi.new("unsigned char[?]", bound); zbuf_n = bound end
    zs[0].next_in = str; zs[0].avail_in = n
    zs[0].next_out = zbuf; zs[0].avail_out = zbuf_n
    local rc = zlib.deflate(zs, 2)   -- Z_SYNC_FLUSH
    assert(rc == 0, "deflate rc=" .. rc)
    local raw = ffi.string(zbuf, zs[0].total_out)
    zlib.deflateEnd(zs)
    return { raw, tonumber(zlib.crc32(0, str, n)), n }
end
local GZ_HEAD = "\031\139\008\000\000\000\000\000\000\003"
local GZ_FINAL = "\003\000"      -- 最终空 fixed-huffman 块 (BFINAL=1)
local function gz_join(pieces)     -- pieces: {{raw,crc,len},...} → 字符串数组 + 总长
    local out, crc, len, tot = { GZ_HEAD }, 0, 0, 10
    for i = 1, #pieces do
        local p = pieces[i]
        out[#out + 1] = p[1]; tot = tot + #p[1]
        crc = (i == 1) and p[2] or tonumber(zlib.crc32_combine(crc, p[2], p[3]))
        len = len + p[3]
    end
    out[#out + 1] = GZ_FINAL
    local function le32(v) return string.char(v % 256, math.floor(v / 256) % 256, math.floor(v / 65536) % 256, math.floor(v / 16777216) % 256) end
    out[#out + 1] = le32(crc) .. le32(len % 4294967296)
    return out, tot + 2 + 8
end
M.gz_piece, M.gz_join = gz_piece, gz_join
local gz_chunk_all, gz_chunk_free = {}, {}
local gz_open, gz_comma, gz_close
-- 一个"快照"= 明文数组 + gzip 数组 + 各自总长，作为整体原子换引用，保证 gzip 与明文来自同一状态
local snap_all, snap_free = { plain = { "[]" }, plen = 2 }, { plain = { "[]" }, plen = 2 }

local function sumlen(t) local n = 0 for i = 1, #t do n = n + #t[i] end return n end

-- 重建被修改的块（块间 ngx.sleep(0) 让出事件循环），再把块拼成数组整体换引用
local rebuilding = false
function M.rebuild()
    if ndirty == 0 or rebuilding then return false end
    rebuilding = true
    if M.LIST_MODE == "full" then
        for c = 1, nchunk do dirty[c] = true end   -- 对照：每次全量重建
    end
    local d = dirty
    dirty = {}; ndirty = 0
    local lvl = M.GZ_LEVEL
    if lvl > 0 and not gz_open then gz_open, gz_comma, gz_close = gz_piece("[", lvl), gz_piece(",", lvl), gz_piece("]", lvl) end
    local t0, n = nil, 0
    for c in pairs(d) do
        build_chunk(c)
        if lvl > 0 then
            gz_chunk_all[c] = gz_piece(chunk_all[c], lvl)
            gz_chunk_free[c] = chunk_free[c] ~= "" and gz_piece(chunk_free[c], lvl) or false
        end
        n = n + 1
        if n % 8 == 0 then ngx.sleep(0) end
    end
    local function assemble(src, gsrc)
        local pl, gz = { "[" }, lvl > 0 and { gz_open } or nil
        local first = true
        for c = 1, nchunk do
            if src[c] ~= "" then
                if not first then pl[#pl + 1] = ","; if gz then gz[#gz + 1] = gz_comma end end
                pl[#pl + 1] = src[c]; if gz then gz[#gz + 1] = gsrc[c] end
                first = false
            end
        end
        pl[#pl + 1] = "]"; if gz then gz[#gz + 1] = gz_close end
        local g, gl
        if gz then g, gl = gz_join(gz) end
        return { plain = pl, plen = sumlen(pl), gz = g, glen = gl or 0 }, gz
    end
    -- wrap：把数组快照包成 ?since= 首次全量同步的对象形式 {"full":true,"cursor":C,"delta":<原数组>}
    -- gzip 同样在重建期一次预包装：pre/post 两块新压（几十字节），中间 chunk 的 deflate 片段原样复用，
    -- crc32_combine 链式合并——不重压任何座位数据。
    -- 游标下限 1（哨兵）：快照里一个锁定行都没有时 cur=0，而 since=0 是"首次全量"的触发值——
    -- 若原样发 0，客户端下一轮 since=0 又会触发全量，永远进不了增量通道。
    -- 发 1 是安全的：locked_at 是毫秒 epoch（恒 >> 1），快照在 cur=0 时必然全空闲、什么都不可能漏。
    local function wrap(sn, pieces, cur)
        if cur < 1 then cur = 1 end
        local pre = '{"full":true,"cursor":' .. cur .. ',"delta":'
        local post = '}'
        local pl = { pre }
        for i = 1, #sn.plain do pl[#pl + 1] = sn.plain[i] end
        pl[#pl + 1] = post
        local out = { plain = pl, plen = #pre + sn.plen + #post, snap_cursor = cur }
        if pieces and lvl > 0 then
            local wp = { gz_piece(pre, lvl) }
            for i = 1, #pieces do wp[#wp + 1] = pieces[i] end
            wp[#wp + 1] = gz_piece(post, lvl)
            out.gz, out.glen = gz_join(wp)
        end
        return out
    end
    local a, pa = assemble(chunk_all, gz_chunk_all)
    local f, pf = assemble(chunk_free, gz_chunk_free)
    -- 快照游标：本快照位图状态对应的 locked_at 上界（单调语义，见 M.delta_list 注释）
    a.snap_cursor = cursor
    f.snap_cursor = cursor
    a.wrapped = wrap(a, pa, cursor)
    f.wrapped = wrap(f, pf, cursor)
    snap_all, snap_free = a, f       -- 同步换引用：进行中的请求仍持有旧快照
    stat():incr("rebuilds", 1, 0)
    rebuilding = false
    return true
end

-- naive 对照：每个请求现场从位图生成（无缓存）
local function naive(free_only)
    local parts = {}
    for i = 1, M.N do
        local st = is_free(i) and 1 or 0
        if (not free_only) or st == 1 then parts[#parts + 1] = item(i, st) end
    end
    return "[" .. table.concat(parts, ",") .. "]"
end

function M.list(free_only)
    if M.LIST_MODE == "naive" then local t = naive(free_only); return { plain = { t }, plen = #t } end
    local sn = free_only and snap_free or snap_all
    return sn
end

-- ---------------------------------------------------------------------------
-- ?since= 增量协议（可选扩展，无 since 参数时走上面 M.list 的原版字节契约）
-- ---------------------------------------------------------------------------
-- 响应对象：{"full":bool,"cursor":C,"delta":[...]}
--   since 参数缺省      → 根本不是这个路径：原版全量数组契约，逐字节不变。
--   since 存在但空/0/非数字 → 首次全量同步：full=true，delta = 当前全部座位（受 free=1 过滤），
--                             直接复用预序列化缓存（含 gzip 缓存，不重压），cursor = 该快照的 snap_cursor。
--   since = C0 > 0      → 增量：直查 sqlite（走 locked_at 部分索引），
--                             SELECT number,locked_at WHERE locked_at >= C0-INC_OVERLAP_MS ORDER BY locked_at,number
--                             返回 full=false，cursor = 本批最大 locked_at（空结果/全为重复行时 = C0，不前进也不后退）。
-- 正确性与 worker 内部同步同源：sqlite 写事务串行 ⇒ 提交顺序 = 时间戳顺序；闭区间 >= 兜住同毫秒多行；
-- 客户端按 number 幂等置位 ⇒ OVERLAP 重读、分页截断后下轮重读、时钟回拨重复行都无害。
-- "过旧"游标不是问题：查询无上限（只受 INC_PAGE 分页），过旧只是响应大一点，语义天然正确——
-- 这正是增量协议相对"过期快照"的优势：没有失效窗口。
-- 直查 sqlite 而非副本位图：增量行数小（正常每轮 = 成交量+overlap 重复），索引读微秒级，且永远权威无滞后；
-- WAL 下读不阻塞写。BUSY 时有限重试，失败返回 nil（调用方 503），绝不返回缺行数据。
function M.item_of(idx, ts)
    return '{"id":' .. idx .. ',"number":"' .. M.fmt(idx) .. '","status":0' ..
           (ts and (',"locked_at":' .. ts) or '') .. '}'
end

function M.delta_list(since, free_only)
    -- 首次全量：重建期已预包装成对象形式（明文/gzip 都现成，零额外序列化/压缩成本）
    if since <= 0 then
        if M.LIST_MODE == "naive" then
            -- naive 对照模式没有预建缓存：现场包一次（仅压测对照用，不进生产路径）
            local sn = M.list(free_only)
            local cur = math.max(cursor, 1)
            local body = { '{"full":true,"cursor":', tostring(cur), ',"delta":', sn.plain[1], '}' }
            local s = table.concat(body)
            return { plain = { s }, plen = #s, snap_cursor = cur }, "full"
        end
        local sn = free_only and snap_free or snap_all
        return sn.wrapped, "full"
    end
    -- 增量：直查 sqlite
    local t0 = ngx.now()
    local maxts, rows = since, {}
    local n = 0
    local ok = false
    for try = 1, 20 do
        sq.bind_int(rd_inc, 1, since - M.INC_OVERLAP_MS)
        rows = {}; n = 0
        local fail = false
        while true do
            local rc = sq.step(rd_inc)
            if rc == sq.ROW then
                local num = sq.column_text(rd_inc, 0)
                local ts = sq.column_int(rd_inc, 1)
                local idx = tonumber(num)
                if idx and idx >= 1 and idx <= M.N then
                    n = n + 1
                    if n > M.INC_PAGE then fail = "paged"; break end   -- 截断：游标取已读最大 ts，下轮 since 继续（闭区间不丢）
                    rows[n] = M.item_of(idx, ts)
                end
                if ts > maxts then maxts = ts end
            elseif rc == sq.DONE then
                ok = true
                break
            else
                fail = "busy"
                break
            end
        end
        sq.reset(rd_inc)
        if ok then break end
        if fail == "paged" then ok = true break end
        ngx.sleep(0.001 * try)
    end
    if not ok then return nil, "busy" end
    stat():incr("inc_rows", n, 0)
    stat():incr("inc_reqs", 1, 0)
    local us = math.floor((ngx.now() - t0) * 1e6)
    stat():incr("inc_us", us, 0)
    local cur = maxts  -- maxts >= since 恒成立（初始值即 since）
    local body = '{"full":false,"cursor":' .. cur .. ',"delta":[' .. table.concat(rows, ",") .. ']}'
    return { plain = { body }, plen = #body }, "delta"
end

function M.info()
    return { pid = ngx.worker.pid(), id = ngx.worker.id(), cursor = cursor, taken = taken, free = M.N - taken, ready = M.ready }
end

function M.counts() return taken, M.N - taken end

-- worker 启动：连接 → 全量装载（游标 0 的第一次同步）→ 首次构建缓存 → 启动 timer
function M.start_worker()
    math.randomseed(ngx.worker.pid() + os.time())
    M.connect()
    init_bitmap()
    ngx.timer.at(0, function(premature)
        if premature then return end
        ngx.update_time()
        local t0 = ngx.now()
        local rows, ok
        repeat rows, ok = M.sync(); if not ok then ngx.sleep(0.05) end until ok
        ngx.update_time()
        local t1 = ngx.now()
        if M.LIST_MODE ~= "naive" then M.rebuild() end
        ngx.update_time()
        ngx.log(ngx.WARN, "worker ", ngx.worker.id(), " 全量装载 ", rows, " 行 ", string.format("%.3f", t1 - t0),
                "s，首次构建 list 缓存 ", string.format("%.3f", ngx.now() - t1), "s，cursor=", cursor)
        M.ready = true
        stat():incr("ready_workers", 1, 0)
        ngx.timer.every(M.SYNC_MS / 1000, function(p) if not p then M.sync() end end)
        if M.LIST_MODE ~= "naive" then
            ngx.timer.every(M.REBUILD_MS / 1000, function(p) if not p then M.rebuild() end end)
        end
    end)
end

return M
