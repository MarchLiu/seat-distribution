#!/usr/bin/env python3
"""工位分配演示服务（FastAPI + PostgreSQL，多 worker 安全；demo_server.py 的 PG 对照版），协议兼容 teacher/speed_server.py。

API:
  GET  /api/v1/list  -> 200 [{"id":1,"number":"0001","status":1}, ...]   (读本进程内存 cache，每秒刷新)
  POST /api/v1/lock  body {"number":"0001","user":"u1"(可选)}
       200 success | 409 conflict | 404 not_found
  GET  /status       -> 静态 HTML 页，加载后 JS 调 /api/v1/list 显示座位（空闲绿/已占红）
运行: DEMO_PG_DSN=postgresql:///seat_demo uv run demo_server_pg.py --port 19100 --seats 300 --workers 4
  或: DEMO_SEATS=27000 DEMO_PG_DSN=... uvicorn demo_server_pg:app --port 19100 --workers 4
设计:
  * 持久化 sqlite 文件(WAL, busy_timeout)是唯一真相；lock 在 BEGIN IMMEDIATE 事务内实时写入；
  * 每个 worker 进程有自己的 :memory: cache，后台线程每秒从文件刷新；lock 成功后也立即更新本进程 cache；
  * 不超卖由写事务内的校验 + 条件 UPDATE 保证，与 cache 新旧无关。
"""
import argparse
import os
import re
import sqlite3
import psycopg
from psycopg_pool import ConnectionPool
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

from fastapi import FastAPI, Request
import json
from fastapi.responses import HTMLResponse, JSONResponse, Response

PG_DSN = os.environ.get("DEMO_PG_DSN", "postgresql:///seat_demo")
USE_CACHE = os.environ.get("DEMO_PG_CACHE", "1") != "0"  # 0=list 直接查 PG
POOL_MAX = int(os.environ.get("DEMO_PG_POOL", "20"))
SEATS = int(os.environ.get("DEMO_SEATS", "300"))
REFRESH_SEC = float(os.environ.get("DEMO_REFRESH_SEC", "1"))
NUMBER_RE = re.compile(r"^\d{4,8}$")

_cache = sqlite3.connect(":memory:", check_same_thread=False, isolation_level=None)
_cache.execute("CREATE TABLE seat (id INTEGER PRIMARY KEY, number TEXT NOT NULL, status INTEGER NOT NULL)")
_cache_lock = threading.Lock()
_blobs = {"all": b"[]", "free": b"[]"}  # 刷新时预先序列化好的 list 响应


_pool = None


def pool() -> ConnectionPool:
    global _pool
    if _pool is None:
        _pool = ConnectionPool(PG_DSN, min_size=2, max_size=POOL_MAX, kwargs={"autocommit": True}, open=True)
    return _pool


def init_db(seats: int) -> None:
    with psycopg.connect(PG_DSN, autocommit=True) as c:
        c.execute("SELECT pg_advisory_lock(727001)")   # 多 worker 同时启动：串行初始化
        try:
            c.execute("CREATE TABLE IF NOT EXISTS seat (id SERIAL PRIMARY KEY,"
                      " number VARCHAR(8) NOT NULL UNIQUE, status INTEGER NOT NULL DEFAULT 1,"
                      " occupy_at TIMESTAMPTZ NULL, owner TEXT NULL)")
            if c.execute("SELECT COUNT(*) FROM seat").fetchone()[0] == 0:
                c.execute("INSERT INTO seat (number, status) SELECT lpad(i::text, greatest(4, length(i::text)), '0'), 1"
                          " FROM generate_series(1, %s) i", (seats,))
        finally:
            c.execute("SELECT pg_advisory_unlock(727001)")


def refresh_cache() -> None:
    with pool().connection() as pc:
        rows = pc.execute("SELECT id, number, status FROM seat ORDER BY id").fetchall()
    with _cache_lock:
        _cache.execute("BEGIN")
        _cache.execute("DELETE FROM seat")
        _cache.executemany("INSERT INTO seat VALUES (?,?,?)", rows)
        _cache.execute("COMMIT")
        items = [{"id": r[0], "number": r[1], "status": r[2]} for r in rows]
    # 预序列化：list 接口直接返回字节，不再每次查询/拼装/序列化
    _blobs["all"] = json.dumps(items, separators=(",", ":")).encode()
    _blobs["free"] = json.dumps([x for x in items if x["status"] >= 1], separators=(",", ":")).encode()


def refresher() -> None:
    while True:
        try:
            refresh_cache()
        except Exception as e:  # 刷新失败保留旧 cache
            print(f"{datetime.now():%Y-%m-%d %H:%M:%S.%f}"[:23], "cache refresh error:", e, flush=True)
        time.sleep(REFRESH_SEC)


app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)


@app.on_event("startup")
def _startup() -> None:
    init_db(SEATS)  # 多 worker 同时启动：BEGIN IMMEDIATE 串行，幂等
    if USE_CACHE:
        refresh_cache()
        threading.Thread(target=refresher, daemon=True, name="cache-refresh").start()


@app.get("/api/v1/list")
def list_seats(free: int = 0):
    """free=1 只返回空闲座位（响应随座位被抢而变小）。数据最迟 1 秒延迟。"""
    if not USE_CACHE:  # DEMO_PG_CACHE=0：每次直接查 PG（对照实验）
        sql = "SELECT id, number, status FROM seat" + (" WHERE status >= 1" if free else "") + " ORDER BY id"
        with pool().connection() as c:
            rows = c.execute(sql).fetchall()
        return Response(json.dumps([{"id": r[0], "number": r[1], "status": r[2]} for r in rows],
                                   separators=(",", ":")), media_type="application/json")
    return Response(_blobs["free" if free else "all"], media_type="application/json")


STATUS_HTML = """<!doctype html><html lang="zh"><head><meta charset="utf-8"><title>座位状态</title>
<style>body{font-family:sans-serif;margin:16px}#grid{display:flex;flex-wrap:wrap;gap:6px}
.seat{width:56px;padding:6px 0;text-align:center;border-radius:4px;font-size:13px;border:1px solid}
.free{background:#d4f8d4;border-color:#2a9d2a;color:#145214}
.taken{background:#f8d4d4;border-color:#b33;color:#6b1111;text-decoration:line-through}
</style></head><body><h2>座位状态</h2>
<p id="summary">加载中…</p><div id="grid"></div>
<script>
async function load(){
  const r = await fetch('/api/v1/list'); const seats = await r.json();
  const free = seats.filter(s => s.status >= 1).length;
  document.getElementById('summary').textContent =
    '总数 ' + seats.length + '，空闲 ' + free + '，已占用 ' + (seats.length - free) +
    '（' + new Date().toLocaleTimeString() + '，每 2 秒刷新）';
  document.getElementById('grid').innerHTML = seats.map(s =>
    '<div class="seat ' + (s.status >= 1 ? 'free' : 'taken') + '">' + s.number + '</div>').join('');
}
load(); setInterval(load, 2000);
</script></body></html>"""


@app.get("/status", response_class=HTMLResponse)
def status_page():
    return STATUS_HTML


@app.post("/api/v1/lock")
async def lock(request: Request):
    try:
        data = await request.json()
    except ValueError:
        data = None
    number = data.get("number") if isinstance(data, dict) else None
    user = data.get("user") if isinstance(data, dict) else None
    if not isinstance(number, str) or not NUMBER_RE.match(number):
        return JSONResponse({"number": number, "result": "not_found", "code": 404}, 404)
    if user is not None and not isinstance(user, str):
        user = str(user)
    return do_lock(number, user)


def do_lock(number: str, user) -> JSONResponse:
    # 单条条件 UPDATE：行锁保证原子，等价于 sqlite 版 BEGIN IMMEDIATE + 校验 + 更新，且不串行化整库
    with pool().connection() as c:
        row = c.execute("UPDATE seat SET status = status - 1, occupy_at = now(), owner = %s"
                        " WHERE number = %s AND status >= 1 RETURNING id", (user, number)).fetchone()
        if row:
            return JSONResponse({"number": number, "result": "success", "code": 0})
        cur = c.execute("SELECT status, owner FROM seat WHERE number = %s", (number,)).fetchone()
    if cur is None:
        return JSONResponse({"number": number, "result": "not_found", "code": 404}, 404)
    if user is not None and cur[1] == user:  # 同一用户重复锁定：幂等成功
        return JSONResponse({"number": number, "result": "success", "code": 0})
    return JSONResponse({"number": number, "result": "conflict", "code": 409}, 409)


if __name__ == "__main__":
    import uvicorn
    p = argparse.ArgumentParser()
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=19100)
    p.add_argument("--seats", type=int, default=300)
    p.add_argument("--workers", type=int, default=1)
    p.add_argument("--dsn", default=PG_DSN)
    a = p.parse_args()
    os.environ["DEMO_PG_DSN"], os.environ["DEMO_SEATS"] = a.dsn, str(a.seats)
    init_db(a.seats)
    # 用 import 字符串才能多 worker；也可直接: DEMO_PG_DSN=.. uvicorn demo_server_pg:app --workers 4
    import sys
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    uvicorn.run("demo_server_pg:app", host=a.host, port=a.port, workers=a.workers,
                access_log=False, log_level="warning",
                log_config={"version": 1, "disable_existing_loggers": False,
                            "formatters": {"d": {"format": "%(asctime)s %(levelname)s %(message)s"}},
                            "handlers": {"h": {"class": "logging.StreamHandler", "formatter": "d"}},
                            "loggers": {"uvicorn": {"handlers": ["h"], "level": "WARNING", "propagate": False}}})
