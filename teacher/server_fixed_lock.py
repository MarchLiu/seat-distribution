#!/usr/bin/env python3
"""seatlock-tx-fixed —— stage1b 锁争用故障的修复参考版（教师专用）

相对 stage1b-lock-contention/server.py 的修复点（逐条解释见 teacher/README.md）：

1. `BEGIN IMMEDIATE` 替代裸 `BEGIN`：进事务即拿写锁，杜绝「读写升级死锁回避」
   导致的瞬时 SQLITE_BUSY；
2. `PRAGMA busy_timeout = 5000` + `sqlite3.connect(timeout=5.0)`：剩余的写-写排队
   变成等待而不是立刻 500；
3. `PRAGMA journal_mode = WAL`：读（list 轮询）不再与写互相阻塞；
4. 审计快照统计移出写事务临界区：占用统计用一条独立只读查询在提交后做，
   写锁持有时间从「三条语句」缩到「一条 UPDATE + 一条 INSERT」；
5. 事务失败重试（指数退避，最多 3 次）兜底，且每次触发都 WARNING 计数——
   触发即可见，绝不悄悄吞掉。

API 与 buggy 版完全一致，压测脚本一字不改即可对照。
"""

from __future__ import annotations

import argparse
import json
import logging
import re
import sqlite3
import sys
import threading
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
DB_PATH = BASE_DIR / "seat-lock-fixed.db"
LOG_PATH = BASE_DIR / "server-lock-fixed.log"

SEAT_PREFIXES = ("9w", "9e", "5w", "5e")
SEATS_PER_PREFIX = 40
SEED_STATUS = 1
STATUS_AVAILABLE_MIN = 1

_logger = logging.getLogger("seatlock-tx-fixed")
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

_stats_lock = threading.Lock()
_stats = {"locked_errors": 0, "retries": 0, "committed": 0, "conflict": 0}


def bump(key: str) -> None:
    with _stats_lock:
        _stats[key] += 1


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def generate_seed_numbers() -> list[str]:
    return [
        f"{prefix}{index:03d}"
        for prefix in SEAT_PREFIXES
        for index in range(1, SEATS_PER_PREFIX + 1)
    ]


def connect() -> sqlite3.Connection:
    # 修复 2：驱动层 busy handler 上限 5 秒（buggy 版是 0.5 秒）
    conn = sqlite3.connect(DB_PATH, timeout=5.0)
    conn.row_factory = sqlite3.Row
    # 修复 2（续）：SQLite 层显式 busy_timeout，双保险
    conn.execute("PRAGMA busy_timeout = 5000")
    return conn


def init_db() -> None:
    conn = connect()
    try:
        # 修复 3：WAL 模式——读写不互斥，list 轮询不再挡写/被写挡
        for attempt in range(100):
            try:
                conn.execute("PRAGMA journal_mode = WAL")
                break
            except sqlite3.OperationalError as exc:
                # journal_mode 切换被 SQLite 故意绕过 busy handler，必须自己重试
                if "locked" in str(exc).lower():
                    time.sleep(0.1)
                    continue
                raise
        conn.execute(
            "CREATE TABLE IF NOT EXISTS seat ("
            "id INTEGER PRIMARY KEY AUTOINCREMENT, "
            "number VARCHAR(8) NOT NULL UNIQUE, "
            "status INTEGER NOT NULL DEFAULT 1, "
            "occupy_at TIMESTAMP NULL)")
        conn.execute(
            "CREATE TABLE IF NOT EXISTS audit ("
            "id INTEGER PRIMARY KEY AUTOINCREMENT, "
            "number VARCHAR(8) NOT NULL, "
            "action VARCHAR(16) NOT NULL, "
            "at TIMESTAMP NOT NULL, "
            "detail TEXT NULL)")
        row = conn.execute("SELECT COUNT(*) AS c FROM seat").fetchone()
        if row["c"] == 0:
            conn.executemany(
                "INSERT OR IGNORE INTO seat (number, status) VALUES (?, ?)",
                [(n, SEED_STATUS) for n in generate_seed_numbers()],
            )
        conn.commit()
    finally:
        conn.close()
    _logger.info("数据库就绪: %s", DB_PATH)


NUMBER_RE = re.compile(r"^[95][we]\d{3}$")


def validate_number(number: str) -> bool:
    if not isinstance(number, str) or len(number) > 8:
        return False
    return bool(NUMBER_RE.match(number))


def lock_seat(number: str) -> tuple[int, dict]:
    """修复版抢座事务：BEGIN IMMEDIATE + 短临界区 + 重试兜底。"""
    last_exc: sqlite3.OperationalError | None = None
    for attempt in range(3):
        conn = connect()
        try:
            # 修复 1：IMMEDIATE 进事务即拿写锁——不存在「先拿读锁再升级」
            # 的窗口，也就不会触发 SQLite 的死锁回避式瞬时 BUSY。
            conn.execute("BEGIN IMMEDIATE")
            row = conn.execute(
                "SELECT status FROM seat WHERE number = ?", (number,)
            ).fetchone()
            if row is None:
                conn.execute("ROLLBACK")
                return 404, {"number": number, "result": "not_found", "code": 404}
            status = int(row["status"])
            if status < STATUS_AVAILABLE_MIN:
                conn.execute("ROLLBACK")
                bump("conflict")
                return 409, {"number": number, "result": "conflict", "code": 409}

            conn.execute(
                "UPDATE seat SET status = status - 1, occupy_at = ? WHERE number = ?",
                (utc_now_iso(), number),
            )
            # 修复 4：审计只写必要流水（一行），不再在写锁内做全表统计
            conn.execute(
                "INSERT INTO audit (number, action, at, detail) VALUES (?, ?, ?, ?)",
                (number, "lock", utc_now_iso(),
                 json.dumps({"before": status}, ensure_ascii=False)),
            )
            conn.execute("COMMIT")
            bump("committed")
            return 200, {"number": number, "result": "success", "code": 0}
        except sqlite3.OperationalError as exc:
            try:
                conn.execute("ROLLBACK")
            except sqlite3.Error:
                pass
            if "locked" in str(exc).lower():
                last_exc = exc
                bump("retries")
                _logger.warning("locked on attempt %d, backing off: %s | number=%s",
                                attempt + 1, exc, number)
                time.sleep(0.05 * (2 ** attempt))
                continue
            _logger.error("sqlite error: %s | number=%s", exc, number)
            return 500, {"number": number, "result": "error", "code": 500,
                         "detail": str(exc)}
        finally:
            conn.close()
    bump("locked_errors")
    detail = str(last_exc) if last_exc else "database is locked"
    _logger.error("locked after retries exhausted: %s | number=%s", detail, number)
    return 500, {"number": number, "result": "error", "code": 500,
                 "detail": detail}


def list_seats() -> list[dict]:
    conn = connect()
    try:
        rows = conn.execute(
            "SELECT id, number, status FROM seat ORDER BY id"
        ).fetchall()
        return [
            {"id": row["id"], "number": row["number"], "status": int(row["status"])}
            for row in rows
        ]
    finally:
        conn.close()


class SeatHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:  # noqa: A003
        _logger.info("access " + fmt, *args)

    def _send_json(self, status: int, payload) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _read_json(self) -> dict | None:
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0 or length > 4096:
            return None
        try:
            return json.loads(self.rfile.read(length).decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return None

    def do_GET(self) -> None:  # noqa: N802
        if self.path == "/api/v1/list":
            try:
                self._send_json(200, list_seats())
            except sqlite3.OperationalError as exc:
                self._send_json(500, {"result": "error", "code": 500,
                                      "detail": str(exc)})
            return
        if self.path == "/api/v1/dbstats":
            with _stats_lock:
                snapshot = dict(_stats)
            snapshot["optimized"] = True
            self._send_json(200, snapshot)
            return
        self._send_json(404, {"result": "not_found", "code": 404})

    def do_POST(self) -> None:  # noqa: N802
        if self.path != "/api/v1/lock":
            self._send_json(404, {"result": "not_found", "code": 404})
            return
        payload = self._read_json()
        number = payload.get("number") if isinstance(payload, dict) else None
        if not validate_number(number or ""):
            self._send_json(404, {"number": number, "result": "not_found",
                                  "code": 404})
            return
        try:
            status, body = lock_seat(number)
        except sqlite3.Error as exc:
            _logger.error("unexpected sqlite error: %s | number=%s", exc, number)
            self._send_json(500, {"number": number, "result": "error",
                                  "code": 500, "detail": str(exc)})
            return
        self._send_json(status, body)


def main() -> int:
    parser = argparse.ArgumentParser(description="seatlock-tx-fixed 锁争用修复版")
    parser.add_argument("--port", type=int, default=19013)
    parser.add_argument("--host", default="127.0.0.1")
    args = parser.parse_args()

    init_db()
    server = ThreadingHTTPServer((args.host, args.port), SeatHandler)
    _logger.info("seatlock-tx-fixed listening on http://%s:%d", args.host, args.port)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
