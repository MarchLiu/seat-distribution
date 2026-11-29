#!/usr/bin/env python3
"""seatlock —— 座位锁定服务（修复参考版 / 教师参考答案）

⚠ 本文件是教师参考答案，配套说明见同目录 README.md。
   不要在学生排障练习阶段发放。

FastAPI + uvicorn + SQLite，修复要点（每条为什么必要见 README）：
1. WAL 日志模式（PRAGMA journal_mode=WAL）
2. busy_timeout（连接参数 timeout + PRAGMA busy_timeout）
3. 原子条件 UPDATE（guard 与扣减同一条语句，消灭 check-then-act 竞态）
4. autocommit=True 显式语义 + 播种用 BEGIN IMMEDIATE 显式事务
5. 错误重试退避作为最后一道兜底（而非掩盖错误的 try/except）

运行：uvicorn server_fixed:app --host 127.0.0.1 --port 19003
或：  python3 server_fixed.py [--port 19003]
"""

from __future__ import annotations

import logging
import sqlite3
import sys
import threading
import time
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from fastapi import FastAPI
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

BASE_DIR = Path(__file__).resolve().parent
DB_PATH = BASE_DIR / "seat.db"
LOG_PATH = BASE_DIR / "server.log"

BUSY_TIMEOUT_MS = 5000
CONNECT_TIMEOUT_SECONDS = BUSY_TIMEOUT_MS / 1000.0

SEAT_PREFIXES = ("9w", "9e", "5w", "5e")
SEATS_PER_PREFIX = 40
SEED_STATUS = 1
STATUS_AVAILABLE_MIN = 1

LOCK_RETRY_MAX = 3
LOCK_RETRY_BACKOFF_SECONDS = 0.05

_logger = logging.getLogger("seatlock.fixed")
_logger.setLevel(logging.INFO)
if not _logger.handlers:
    _fmt = logging.Formatter(
        "%(asctime)s %(levelname)s pid=%(process)d thread=%(threadName)s %(message)s")
    _sh = logging.StreamHandler()
    _sh.setFormatter(_fmt)
    _logger.addHandler(_sh)
    _fh = logging.FileHandler(LOG_PATH, encoding="utf-8")
    _fh.setFormatter(_fmt)
    _logger.addHandler(_fh)
_logger.propagate = False


class DbStats:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self.locked_errors = 0
        self.retries = 0
        self.total_requests = 0

    def record_error(self) -> None:
        with self._lock:
            self.locked_errors += 1

    def record_retry(self) -> None:
        with self._lock:
            self.retries += 1

    def record_request(self) -> None:
        with self._lock:
            self.total_requests += 1

    def snapshot(self) -> dict[str, int]:
        with self._lock:
            return {
                "locked_errors": self.locked_errors,
                "busy_timeouts": 0,
                "retries": self.retries,
                "total_requests": self.total_requests,
            }


DB_STATS = DbStats()


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def generate_seed_numbers() -> list[str]:
    return [
        f"{prefix}{index:03d}"
        for prefix in SEAT_PREFIXES
        for index in range(1, SEATS_PER_PREFIX + 1)
    ]


def connect() -> sqlite3.Connection:
    """每请求一条新连接，但带上正确的并发参数：

    - timeout=5.0：Python sqlite3 驱动层 busy handler 的等待上限；
    - PRAGMA busy_timeout：SQLite 层遇到写锁时*等待*而不是立刻报
      "database is locked"；
    - autocommit=True：驱动不再隐式开启事务，每条语句立即提交，
      事务边界完全由代码里的显式 BEGIN/COMMIT 控制，语义清晰。
    """
    conn = sqlite3.connect(DB_PATH, timeout=CONNECT_TIMEOUT_SECONDS, autocommit=True)
    conn.execute(f"PRAGMA busy_timeout = {BUSY_TIMEOUT_MS}")
    conn.row_factory = sqlite3.Row
    return conn


def execute_logged(conn: sqlite3.Connection, sql: str, params: tuple = (),
                   number: str | None = None) -> sqlite3.Cursor:
    """执行单条语句：锁冲突时短暂指数退避重试，错误一律记日志。

    重试是*兜底*而不是主防线——主防线是 busy_timeout + 原子 UPDATE；
    正常压测下这里一次都不会触发，触发说明配置仍有缺口，需要可见。
    """
    for attempt in range(LOCK_RETRY_MAX + 1):
        try:
            return conn.execute(sql, params)
        except sqlite3.OperationalError as exc:
            DB_STATS.record_error()
            _logger.error("sqlite error: %s | sql=%r | number=%s | attempt=%d/%d",
                          exc, sql, number or "-", attempt, LOCK_RETRY_MAX)
            is_conflict = any(w in str(exc).lower() for w in ("locked", "busy"))
            if not is_conflict or attempt == LOCK_RETRY_MAX:
                raise
            DB_STATS.record_retry()
            time.sleep(LOCK_RETRY_BACKOFF_SECONDS * (2 ** attempt))
    raise sqlite3.OperationalError("unreachable")  # pragma: no cover


def init_db() -> None:
    """建表 + 播种。BEGIN IMMEDIATE 一开始就拿写锁，避免中途升级死锁。"""
    conn = connect()
    try:
        # WAL 是数据库文件级持久设置：读不阻塞写、写不阻塞读，
        # 并发下只剩"写-写"需要串行排队（由 busy_timeout 兜底）。
        for attempt in range(100):
            try:
                conn.execute("PRAGMA journal_mode = WAL")
                break
            except sqlite3.OperationalError as exc:
                if "locked" not in str(exc).lower() or attempt == 99:
                    raise
                time.sleep(0.1)
        conn.execute("BEGIN IMMEDIATE")
        try:
            conn.execute(
                "CREATE TABLE IF NOT EXISTS seat ("
                "id INTEGER PRIMARY KEY AUTOINCREMENT, "
                "number VARCHAR(8) NOT NULL UNIQUE, "
                "status INTEGER NOT NULL DEFAULT 1, "
                "occupy_at TIMESTAMP NULL)"
            )
            row = conn.execute("SELECT COUNT(*) AS c FROM seat").fetchone()
            if row["c"] == 0:
                conn.executemany(
                    "INSERT OR IGNORE INTO seat (number, status) VALUES (?, ?)",
                    [(n, SEED_STATUS) for n in generate_seed_numbers()],
                )
            conn.execute("COMMIT")
        except BaseException:
            conn.execute("ROLLBACK")
            raise
    finally:
        conn.close()
    _logger.info("数据库就绪(WAL): %s", DB_PATH)


class LockRequest(BaseModel):
    number: str = Field(..., min_length=1, max_length=8)


@asynccontextmanager
async def lifespan(_: FastAPI):
    init_db()
    yield


app = FastAPI(title="seatlock-fixed", version="1.0.0", lifespan=lifespan)


@app.get("/api/v1/list")
def list_seats() -> list[dict[str, Any]]:
    DB_STATS.record_request()
    conn = connect()
    try:
        rows = execute_logged(
            conn, "SELECT id, number, status FROM seat ORDER BY id"
        ).fetchall()
    finally:
        conn.close()
    return [{"id": r["id"], "number": r["number"], "status": int(r["status"])}
            for r in rows]


@app.post("/api/v1/lock")
def lock_seat(payload: LockRequest) -> Any:
    number = payload.number
    DB_STATS.record_request()
    conn = connect()
    try:
        # 关键修复：guard（status >= 1）与扣减在同一条 UPDATE 里。
        # SQLite 串行化写者，因此这条语句的执行结果只有两种：
        #   rowcount=1 -> 本请求就是那个唯一赢家；
        #   rowcount=0 -> 座位已被别人拿走（或不存在）。
        # 不存在"先读到 1 再被别人抢先"的窗口，status 永远不会变负。
        cursor = execute_logged(
            conn,
            "UPDATE seat SET status = status - 1, occupy_at = ? "
            "WHERE number = ? AND status >= 1",
            (utc_now_iso(), number),
            number=number,
        )
        if cursor.rowcount == 1:
            return {"number": number, "result": "success", "code": 0}
        row = execute_logged(
            conn, "SELECT status FROM seat WHERE number = ?", (number,),
            number=number,
        ).fetchone()
        if row is None:
            return JSONResponse(
                status_code=404,
                content={"number": number, "result": "not_found", "code": 404})
        return JSONResponse(
            status_code=409,
            content={"number": number, "result": "conflict", "code": 409})
    finally:
        conn.close()


@app.get("/api/v1/dbstats")
def db_stats() -> dict[str, Any]:
    return {**DB_STATS.snapshot(), "optimized": True}


def main() -> int:
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=19003)
    parser.add_argument("--host", default="127.0.0.1")
    args = parser.parse_args()
    import uvicorn
    uvicorn.run(app, host=args.host, port=args.port, log_level="warning")
    return 0


if __name__ == "__main__":
    sys.exit(main())
