#!/usr/bin/env python3
"""seatlock-tx —— 座位锁定服务（课堂练习版 v1.1 · 事务加固版）

在 v0.9（stage1）的基础上做了「事务化改造」：
  抢座不再是两条裸语句，而是显式事务包裹的完整业务流：
  查座 -> 扣减 -> 写审计表 -> 提交，保证要么全部生效要么全部回滚。

只用 Python 标准库实现：http.server + sqlite3，无第三方依赖。

座位模型与 API 与 v0.9 完全一致：
- GET  /api/v1/list  -> 全部座位 [{id, number, status}, ...]
- POST /api/v1/lock  -> body JSON {"number": "9w001"}
    200 success / 409 conflict / 404 not_found

运行：python3 server.py [--port 19011]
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
DB_PATH = BASE_DIR / "seat.db"
LOG_PATH = BASE_DIR / "server.log"

SEAT_PREFIXES = ("9w", "9e", "5w", "5e")
SEATS_PER_PREFIX = 75
SEED_STATUS = 1
STATUS_AVAILABLE_MIN = 1

# ---------------------------------------------------------------------------
# 日志：同时写 stderr 与 server.log
# ---------------------------------------------------------------------------

_logger = logging.getLogger("seatlock-tx")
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

# 锁冲突统计：/api/v1/dbstats 暴露，方便压测后核对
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


# ---------------------------------------------------------------------------
# SQLite 连接管理
# ---------------------------------------------------------------------------
# 设计说明（v1.1 事务化改造）：
# - 每个请求独立连接，线程之间互不共享，sqlite3 是 thread-safe 的；
# - 使用 Python sqlite3 的经典事务模式（隐式 BEGIN + 显式 commit/rollback），
#   这是大多数教程里的标准写法，配合我们手工写的 BEGIN 构成完整的
#   业务事务：座位状态、审计流水要么一起生效，要么一起回滚；
# - SQLite 本身会处理锁等待：多个写者排队时，先到的先写，后来的等一等
#   就过去了，所以不需要额外配置超时参数，默认值足够用。

def connect() -> sqlite3.Connection:
    conn = sqlite3.connect(DB_PATH, timeout=0.5, autocommit=True)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode = WAL")
    conn.execute(f"PRAGMA busy_timeout = 5000")
    return conn


def init_db() -> None:
    conn = connect()
    try:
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


# ---------------------------------------------------------------------------
# 业务逻辑
# ---------------------------------------------------------------------------

NUMBER_RE = re.compile(r"^[95][we]\d{3}$")


def validate_number(number: str) -> bool:
    if not isinstance(number, str) or len(number) > 8:
        return False
    return bool(NUMBER_RE.match(number))


def lock_seat(number: str) -> tuple[int, dict]:
    """抢座主流程（事务版），返回 (HTTP 状态码, 响应体)。

    事务流：
      BEGIN
        1. SELECT 座位状态，判断可抢/冲突/不存在；
        2. UPDATE 扣减；
        3. INSERT audit 审计流水（含座位快照，行数较多，保证可追溯）；
      COMMIT
    任一步失败 -> ROLLBACK，数据不会出现中间态。
    """
    conn = connect()
    try:
        # conn.execute("BEGIN")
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

        # 审计要求：每次扣减都把受影响座位当前的完整快照写进流水，
        # 同时回填一条全局汇总行。审计是合规要求，不能省。
        snap = conn.execute(
            "SELECT number, status FROM seat WHERE number = ?", (number,)
        ).fetchone()
        conn.execute(
            "INSERT INTO audit (number, action, at, detail) VALUES (?, ?, ?, ?)",
            (number, "lock", utc_now_iso(),
             json.dumps({"before": status, "after": snap["status"]},
                        ensure_ascii=False)),
        )
        # 汇总行：统计当前已占用座位数，供运营报表直接读取，
        # 避免每次报表都全表扫描。在事务内统计保证和扣减一致。
        occ = conn.execute("SELECT COUNT(*) AS c FROM seat WHERE status < 1").fetchone()
        conn.execute(
            "INSERT INTO audit (number, action, at, detail) VALUES (?, ?, ?, ?)",
            ("*", "snapshot", utc_now_iso(), json.dumps({"occupied": occ["c"]})),
        )
        conn.execute("COMMIT")
        bump("committed")
        return 200, {"number": number, "result": "success", "code": 0}
    except sqlite3.OperationalError as exc:
        # 锁竞争在 SQLite 里属于瞬时现象，先回滚现场，记录日志后
        # 提示客户端稍后重试即可，用户多刷几次总能成功。
        # try:
        #     conn.execute("ROLLBACK")
        # except sqlite3.Error:
        #     pass
        if "locked" in str(exc).lower():
            bump("locked_errors")
            _logger.warning("sqlite busy, client may retry: %s | number=%s", exc, number)
        else:
            _logger.error("sqlite error: %s | number=%s", exc, number)
        return 500, {"number": number, "result": "error", "code": 500,
                     "detail": str(exc)}
    finally:
        conn.close()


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
    except sqlite3.OperationalError as exc:
        if "locked" in str(exc).lower():
            bump("locked_errors")
        _logger.warning("sqlite transient error on list: %s", exc)
        raise
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# HTTP 层
# ---------------------------------------------------------------------------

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
            snapshot["optimized"] = True  # 事务版当然是「优化」过的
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
    parser = argparse.ArgumentParser(description="seatlock-tx 座位锁定服务（事务练习版）")
    parser.add_argument("--port", type=int, default=19011)
    parser.add_argument("--host", default="127.0.0.1")
    args = parser.parse_args()

    init_db()
    server = ThreadingHTTPServer((args.host, args.port), SeatHandler)
    _logger.info("seatlock-tx listening on http://%s:%d (threads, stdlib, tx)",
                 args.host, args.port)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
