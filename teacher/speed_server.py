#!/usr/bin/env python3
"""speed_server —— server_fixed_watchdog.py 的 FastAPI + uvicorn 版（SQLite 存储）

API（路径/方法/JSON/状态码）、命令行参数（--host/--port，默认 127.0.0.1:19014）
与看门狗语义均与 server_fixed_watchdog.py 保持一致；simulate_students.py 无需改动。

性能要点：
- 线程本地长连接复用（不再每请求 connect/close），WAL + synchronous=NORMAL；
- 写操作进程内串行（threading.Lock），避免 SQLite busy 退避抖动；读不加锁（WAL 并发读）；
- 数据库操作放线程池，不阻塞事件循环；关闭 uvicorn access log。

运行： python speed_server.py --port 19014
"""

from __future__ import annotations

import argparse
import hashlib
import json
import logging
import os
import re
import sqlite3
import sys
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

from fastapi import FastAPI, Request
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import Response

BASE_DIR = Path(__file__).resolve().parent
DB_PATH = BASE_DIR / "seat-speed.db"
LOG_PATH = BASE_DIR / "server-speed.log"

DEFAULT_SEATS = 300
SEED_STATUS = 1
SEATS_HELP = ("座位总数（默认 300，环境变量 SEAT_SEATS）。座位号为不分区的纯数字 "
              "0001、0002…（超过 9999 自动变 5 位）。仅在 seat 表为空时播种；"
              "已有数据库改座位数须先重置/清空数据库，否则只会告警不会生效")


def env_seats() -> int:
    return int(os.environ.get("SEAT_SEATS", DEFAULT_SEATS))


def check_seats(seats: int) -> int:
    if not 1 <= seats <= 9_999_999:  # 7 位以内，满足 VARCHAR(8)
        raise ValueError(f"--seats 必须在 1..9999999 之间，收到 {seats}")
    return seats


def warn_if_seat_mismatch(existing: int, seats: int, logger) -> None:
    if existing != seats:
        logger.warning("现有数据库座位数=%d 与 --seats=%d 不一致：不会自动改动数据；"
                       "要改座位数请先重置/清空数据库（SQLite 删库文件；PG 清空 seat 表或换库）",
                       existing, seats)


def make_logger(name: str, path: Path) -> logging.Logger:
    lg = logging.getLogger(name)
    lg.setLevel(logging.INFO)
    if not lg.handlers:
        fmt = logging.Formatter(
            "%(asctime)s %(levelname)s pid=%(process)d thread=%(threadName)s %(message)s")
        sh = logging.StreamHandler()
        sh.setFormatter(fmt)
        lg.addHandler(sh)
        fh = logging.FileHandler(path, encoding="utf-8")
        fh.setFormatter(fmt)
        lg.addHandler(fh)
    lg.propagate = False
    return lg


_logger = make_logger("speed-server", LOG_PATH)

_stats_lock = threading.Lock()
_stats = {"snapshot_recycled": 0, "snapshot_rebuilt": 0, "unavailable_503": 0,
          "lock_success": 0, "watchdog_skipped_busy": 0}


def bump(key: str) -> None:
    with _stats_lock:
        _stats[key] += 1


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def generate_seed_numbers(seats: int) -> list[str]:
    """不分区座位号：0001..{seats}，超过 9999 后自然变宽（最多 7 位）。"""
    return [f"{i:04d}" for i in range(1, check_seats(seats) + 1)]


# ---------------------------------------------------------------------------
# 身份快照 + 看门狗（逻辑同原版）
# ---------------------------------------------------------------------------

class Snapshot:
    __slots__ = ("generation", "digest", "built_at", "entries")

    def __init__(self, generation: int, digest: str, entries: dict):
        self.generation = generation
        self.digest = digest
        self.built_at = utc_now_iso()
        self.entries = entries


_snapshot_lock = threading.Lock()
_snapshot: Snapshot | None = None
_snapshot_generation = 0


def build_directory_snapshot(generation: int) -> Snapshot:
    entries: dict[str, str] = {}
    chain = hashlib.sha256()
    for i in range(8000):
        raw = f"uid:{i:05d}|name:user{i:05d}|dept:dept{i % 37:02d}|role:student"
        normalized = raw.strip().lower().replace("|", ";")
        chain.update(normalized.encode("utf-8"))
        entries[f"u{i:05d}"] = hashlib.sha256(normalized.encode("utf-8")).hexdigest()[:16]
    return Snapshot(generation, chain.hexdigest()[:32], entries)


def install_snapshot(snap: Snapshot) -> None:
    global _snapshot
    with _snapshot_lock:
        _snapshot = snap
    bump("snapshot_rebuilt")
    _logger.info("auth snapshot installed: generation=%d digest=%s",
                 snap.generation, snap.digest)


def refresh_snapshot_async() -> None:
    global _snapshot_generation
    started = time.perf_counter()
    _snapshot_generation += 1
    install_snapshot(build_directory_snapshot(_snapshot_generation))
    _logger.info("snapshot refresh finished in %.2fs", time.perf_counter() - started)


def require_identity() -> bool:
    with _snapshot_lock:
        return _snapshot is not None


_conn_counter_lock = threading.Lock()
_connections_recent = 0
_in_flight = 0


def note_connection_opened() -> None:
    global _connections_recent
    with _conn_counter_lock:
        _connections_recent += 1


def note_request_start() -> None:
    global _in_flight
    with _conn_counter_lock:
        _in_flight += 1


def note_request_end() -> None:
    global _in_flight
    with _conn_counter_lock:
        _in_flight -= 1


def watchdog_loop() -> None:
    global _connections_recent
    cooldown_until = 0.0
    while True:
        time.sleep(1.0)
        with _conn_counter_lock:
            recent = _connections_recent
            _connections_recent = 0
            in_flight = _in_flight
        if recent <= 64:
            continue
        now = time.monotonic()
        if in_flight > 0:
            bump("watchdog_skipped_busy")
            _logger.info("watchdog: rate=%d/s but %d requests in flight — healthy load, skip",
                         recent, in_flight)
            continue
        if now < cooldown_until:
            continue
        cooldown_until = now + 15.0
        bump("snapshot_recycled")
        _logger.warning("watchdog refreshing snapshot in background (rate=%d/s, idle)", recent)
        threading.Thread(target=refresh_snapshot_async, daemon=True).start()


NUMBER_RE = re.compile(r"^\d{4,8}$")


def validate_number(number) -> bool:
    if not isinstance(number, str) or len(number) > 8:
        return False
    return bool(NUMBER_RE.match(number))


# ---------------------------------------------------------------------------
# 存储接口：lock_seat(number)->(status, body)；list_seats()->list[dict]；
# 抛出 StorageError 表示 500。
# ---------------------------------------------------------------------------

class StorageError(Exception):
    pass


class SqliteStore:
    def __init__(self, path: Path = DB_PATH, seats: int | None = None):
        self.path = path
        self.seats = seats
        self._local = threading.local()
        self._write_lock = threading.Lock()

    def _conn(self) -> sqlite3.Connection:
        conn = getattr(self._local, "conn", None)
        if conn is None:
            conn = sqlite3.connect(self.path, timeout=5.0, autocommit=True,
                                   check_same_thread=False)
            conn.row_factory = sqlite3.Row
            conn.execute("PRAGMA busy_timeout = 5000")
            conn.execute("PRAGMA synchronous = NORMAL")
            self._local.conn = conn
        return conn

    def init(self) -> None:
        conn = sqlite3.connect(self.path, timeout=5.0, autocommit=True)
        try:
            conn.execute("PRAGMA journal_mode = WAL")
            conn.execute(
                "CREATE TABLE IF NOT EXISTS seat ("
                "id INTEGER PRIMARY KEY AUTOINCREMENT, "
                "number VARCHAR(8) NOT NULL UNIQUE, "
                "status INTEGER NOT NULL DEFAULT 1, "
                "occupy_at TIMESTAMP NULL)")
            seats = check_seats(self.seats if self.seats is not None else env_seats())
            existing = conn.execute("SELECT COUNT(*) FROM seat").fetchone()[0]
            if existing == 0:
                conn.execute("BEGIN IMMEDIATE")
                conn.executemany(
                    "INSERT OR IGNORE INTO seat (number, status) VALUES (?, ?)",
                    [(n, SEED_STATUS) for n in generate_seed_numbers(seats)])
                conn.execute("COMMIT")
                _logger.info("已播种 %d 个座位", seats)
            else:
                warn_if_seat_mismatch(existing, seats, _logger)
        finally:
            conn.close()
        _logger.info("数据库就绪: %s", self.path)

    def lock_seat(self, number: str) -> tuple[int, dict]:
        note_connection_opened()
        try:
            conn = self._conn()
            with self._write_lock:
                cur = conn.execute(
                    "UPDATE seat SET status = status - 1, occupy_at = ?"
                    " WHERE number = ? AND status >= 1", (utc_now_iso(), number))
                ok = cur.rowcount == 1
            if ok:
                bump("lock_success")
                return 200, {"number": number, "result": "success", "code": 0}
            row = conn.execute("SELECT status FROM seat WHERE number = ?",
                               (number,)).fetchone()
            if row is None:
                return 404, {"number": number, "result": "not_found", "code": 404}
            return 409, {"number": number, "result": "conflict", "code": 409}
        except sqlite3.Error as exc:
            _logger.error("sqlite error: %s | number=%s", exc, number)
            raise StorageError(str(exc)) from exc

    def list_seats(self) -> list[dict]:
        note_connection_opened()
        try:
            rows = self._conn().execute(
                "SELECT id, number, status FROM seat ORDER BY id").fetchall()
        except sqlite3.Error as exc:
            raise StorageError(str(exc)) from exc
        return [{"id": r["id"], "number": r["number"], "status": int(r["status"])}
                for r in rows]

    def close(self) -> None:
        pass


# ---------------------------------------------------------------------------
# FastAPI 应用
# ---------------------------------------------------------------------------

def json_response(status: int, payload) -> Response:
    return Response(json.dumps(payload, ensure_ascii=False).encode("utf-8"),
                    status_code=status,
                    media_type="application/json; charset=utf-8")


def build_app(store, on_start=None) -> FastAPI:
    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)

    @app.on_event("startup")
    async def _startup() -> None:
        await run_in_threadpool(store.init)
        install_snapshot(build_directory_snapshot(1))
        threading.Thread(target=watchdog_loop, daemon=True,
                         name="resource-watchdog").start()

    def unavailable() -> Response:
        bump("unavailable_503")
        return json_response(503, {"result": "error", "code": 503,
                                   "detail": "identity_snapshot_unavailable"})

    @app.get("/api/v1/dbstats")
    async def dbstats() -> Response:
        with _stats_lock:
            snap = dict(_stats)
        snap["optimized"] = True
        return json_response(200, snap)

    @app.get("/api/v1/list")
    async def list_route() -> Response:
        note_request_start()
        try:
            if not require_identity():
                return unavailable()
            try:
                return json_response(200, await run_in_threadpool(store.list_seats))
            except StorageError as exc:
                return json_response(500, {"result": "error", "code": 500,
                                           "detail": str(exc)})
        finally:
            note_request_end()

    @app.post("/api/v1/lock")
    async def lock_route(request: Request) -> Response:
        note_request_start()
        try:
            if not require_identity():
                return unavailable()
            payload = None
            raw = await request.body()
            if 0 < len(raw) <= 4096:
                try:
                    payload = json.loads(raw.decode("utf-8"))
                except (ValueError, UnicodeDecodeError):
                    payload = None
            number = payload.get("number") if isinstance(payload, dict) else None
            if not validate_number(number or ""):
                return json_response(404, {"number": number, "result": "not_found",
                                           "code": 404})
            try:
                status, body = await run_in_threadpool(store.lock_seat, number)
            except StorageError as exc:
                return json_response(500, {"number": number, "result": "error",
                                           "code": 500, "detail": str(exc)})
            return json_response(status, body)
        finally:
            note_request_end()

    @app.api_route("/{path:path}", methods=["GET", "POST", "PUT", "DELETE", "PATCH",
                                            "HEAD", "OPTIONS"])
    async def fallback(path: str) -> Response:
        return json_response(404, {"result": "not_found", "code": 404})

    return app


app = build_app(SqliteStore())


def main() -> int:
    import uvicorn
    parser = argparse.ArgumentParser(description="speed_server (FastAPI + SQLite)")
    parser.add_argument("--port", type=int, default=19014)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--seats", type=int, default=env_seats(), help=SEATS_HELP)
    args = parser.parse_args()
    try:
        check_seats(args.seats)
    except ValueError as exc:
        parser.error(str(exc))
    os.environ["SEAT_SEATS"] = str(args.seats)  # 与 PG 版一致，供 SqliteStore.init 读取
    _logger.info("speed_server listening on http://%s:%d", args.host, args.port)
    uvicorn.run(app, host=args.host, port=args.port, access_log=False,
                log_level="warning", backlog=2048)
    return 0


if __name__ == "__main__":
    sys.exit(main())
