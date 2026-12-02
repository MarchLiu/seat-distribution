-- 最小 sqlite3 FFI 封装：open/exec/prepare/bind/step/reset/column/changes。
-- 每个 nginx worker 自己 open 一个连接；调用是同步阻塞的（微秒级，写锁竞争时可能 BUSY）。
local ffi = require "ffi"
ffi.cdef[[
typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
int sqlite3_open(const char *filename, sqlite3 **ppDb);
int sqlite3_close(sqlite3 *db);
int sqlite3_busy_timeout(sqlite3 *db, int ms);
int sqlite3_exec(sqlite3 *db, const char *sql, void *cb, void *arg, char **errmsg);
void sqlite3_free(void *p);
const char *sqlite3_errmsg(sqlite3 *db);
int sqlite3_changes(sqlite3 *db);
int sqlite3_prepare_v2(sqlite3 *db, const char *sql, int n, sqlite3_stmt **stmt, const char **tail);
int sqlite3_step(sqlite3_stmt *stmt);
int sqlite3_reset(sqlite3_stmt *stmt);
int sqlite3_finalize(sqlite3_stmt *stmt);
int sqlite3_bind_text(sqlite3_stmt *stmt, int i, const char *v, int n, void *destructor);
int sqlite3_bind_int64(sqlite3_stmt *stmt, int i, int64_t v);
const unsigned char *sqlite3_column_text(sqlite3_stmt *stmt, int col);
int64_t sqlite3_column_int64(sqlite3_stmt *stmt, int col);
int sqlite3_column_type(sqlite3_stmt *stmt, int col);
]]

local lib
for _, name in ipairs({ "sqlite3", "/usr/lib/libsqlite3.dylib", "libsqlite3.so.0" }) do
    local ok, l = pcall(ffi.load, name)
    if ok then lib = l break end
end
assert(lib, "无法加载 libsqlite3")

local M = { ROW = 100, DONE = 101, BUSY = 5, LOCKED = 6, CONSTRAINT = 19 }
local TRANSIENT = ffi.cast("void*", -1)

-- busy_ms>0：让 sqlite 在 C 里阻塞等锁（会卡住整个事件循环）；0：立刻返回 BUSY，由调用方 Lua 层 ngx.sleep 退避
function M.open(path, busy_ms)
    local pp = ffi.new("sqlite3*[1]")
    if lib.sqlite3_open(path, pp) ~= 0 then return nil, ffi.string(lib.sqlite3_errmsg(pp[0])) end
    lib.sqlite3_busy_timeout(pp[0], busy_ms or 0)
    return pp[0]
end

function M.exec(db, sql)
    local err = ffi.new("char*[1]")
    if lib.sqlite3_exec(db, sql, nil, nil, err) ~= 0 then
        local msg = err[0] ~= nil and ffi.string(err[0]) or "unknown"
        if err[0] ~= nil then lib.sqlite3_free(err[0]) end
        return nil, msg
    end
    return true
end

function M.prepare(db, sql)
    local pp = ffi.new("sqlite3_stmt*[1]")
    if lib.sqlite3_prepare_v2(db, sql, -1, pp, nil) ~= 0 then return nil, ffi.string(lib.sqlite3_errmsg(db)) end
    return pp[0]
end

function M.bind_text(st, i, s) return lib.sqlite3_bind_text(st, i, s, #s, TRANSIENT) end
function M.bind_int(st, i, v) return lib.sqlite3_bind_int64(st, i, v) end
function M.step(st) return lib.sqlite3_step(st) end
function M.reset(st) return lib.sqlite3_reset(st) end
function M.finalize(st) return lib.sqlite3_finalize(st) end
function M.column_text(st, c) local p = lib.sqlite3_column_text(st, c); return p ~= nil and ffi.string(p) or nil end
function M.column_int(st, c) return tonumber(lib.sqlite3_column_int64(st, c)) end
function M.changes(db) return lib.sqlite3_changes(db) end
function M.errmsg(db) return ffi.string(lib.sqlite3_errmsg(db)) end
function M.busy_timeout(db, ms) lib.sqlite3_busy_timeout(db, ms) end
function M.close(db) lib.sqlite3_close(db) end

-- 单值查询（整数），用于计数
function M.scalar(db, sql)
    local st = assert(M.prepare(db, sql))
    local v
    if M.step(st) == M.ROW then v = M.column_int(st, 0) end
    M.finalize(st)
    return v
end
return M
