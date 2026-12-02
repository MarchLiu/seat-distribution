-- 最小 sqlite3 FFI 封装（只用到 open/exec/prepare/step/column）。同步调用，仅在 worker 0 的定时器里使用。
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
int sqlite3_prepare_v2(sqlite3 *db, const char *sql, int n, sqlite3_stmt **stmt, const char **tail);
int sqlite3_step(sqlite3_stmt *stmt);
const unsigned char *sqlite3_column_text(sqlite3_stmt *stmt, int col);
int sqlite3_finalize(sqlite3_stmt *stmt);
]]

local lib
for _, name in ipairs({ "sqlite3", "/usr/lib/libsqlite3.dylib", "libsqlite3.so.0" }) do
    local ok, l = pcall(ffi.load, name)
    if ok then lib = l break end
end
assert(lib, "无法加载 libsqlite3")

local M = {}
local SQLITE_ROW = 100

function M.open(path)
    local pp = ffi.new("sqlite3*[1]")
    if lib.sqlite3_open(path, pp) ~= 0 then
        return nil, ffi.string(lib.sqlite3_errmsg(pp[0]))
    end
    local db = pp[0]
    lib.sqlite3_busy_timeout(db, 5000)
    return db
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

-- 逐行查询两列文本，调用 fn(col0, col1)
function M.each2(db, sql, fn)
    local pp = ffi.new("sqlite3_stmt*[1]")
    if lib.sqlite3_prepare_v2(db, sql, -1, pp, nil) ~= 0 then
        return nil, ffi.string(lib.sqlite3_errmsg(db))
    end
    local st = pp[0]
    while lib.sqlite3_step(st) == SQLITE_ROW do
        local a = lib.sqlite3_column_text(st, 0)
        local b = lib.sqlite3_column_text(st, 1)
        fn(a ~= nil and ffi.string(a) or "", b ~= nil and ffi.string(b) or "")
    end
    lib.sqlite3_finalize(st)
    return true
end

function M.close(db) lib.sqlite3_close(db) end

-- 字符串转 SQL 字面量
function M.quote(s) return "'" .. tostring(s):gsub("'", "''") .. "'" end

return M
