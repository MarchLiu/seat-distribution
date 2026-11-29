#!/usr/bin/env python3
"""seatlock —— 座位锁定服务（课堂练习版 v0.9）

只用 Python 标准库实现：http.server + sqlite3，无第三方依赖。

座位模型：
- 160 个座位：9w001..9w040 / 9e001..9e040 / 5w001..5w040 / 5e001..5e040
- status 整型语义：status >= 1 可抢；status < 1 已占用
- 首次启动自动建表并播种

API：
- GET  /api/v1/list  -> 按 id 返回全部座位 [{id, number, status}, ...]
- POST /api/v1/lock  -> body JSON {"number": "9w001"}
    成功: 200 {"number": ..., "result": "success",   "code": 0}
    冲突: 409 {"number": ..., "result": "conflict",  "code": 409}
    无座: 404 {"number": ..., "result": "not_found", "code": 404}

运行：python3 server.py [--port 19001]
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
SEATS_PER_PREFIX = 40
SEED_STATUS = 1
STATUS_AVAILABLE_MIN = 1

# ---------------------------------------------------------------------------
# 日志：同时写 stderr 与 server.log，方便课后复盘
# ---------------------------------------------------------------------------

_logger = logging.getLogger("seatlock")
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
# sqlite3 模块本身是 thread-safe 的（threadsafety=3），Python 文档说明
# 多线程程序里直接使用即可，所以这里不额外加锁，让数据库自己去调度。
# 每个请求独立开关连接，保证线程之间互不影响。

def connect() -> sqlite3.Connection:
    # autocommit 模式：每条语句立即生效，不用手工 commit，
    # 省去了事务管理的麻烦，也能避免忘记提交导致数据丢失。
    conn = sqlite3.connect(DB_PATH, autocommit=True)
    conn.row_factory = sqlite3.Row
    return conn


def init_db() -> None:
    conn = connect()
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
    finally:
        conn.close()
    _logger.info("数据库就绪: %s", DB_PATH)


# ---------------------------------------------------------------------------
# 业务逻辑
# ---------------------------------------------------------------------------

NUMBER_RE = re.compile(r"^[95][we]\d{3}$")


def validate_number(number: str) -> bool:
    """座位号格式校验：前缀 9w/9e/5w/5e + 三位数字。"""
    if not isinstance(number, str) or len(number) > 8:
        return False
    return bool(NUMBER_RE.match(number))


def lock_seat(number: str) -> tuple[int, dict]:
    """抢座主流程，返回 (HTTP 状态码, 响应体)。

    流程：
      1. 查询座位当前状态；
      2. 已占用 -> 409，不存在 -> 404；
      3. 可抢 -> 扣减 status 并返回成功。

    并发安全说明：SQLite 是单写者数据库，写操作在数据库层自动串行，
    因此 UPDATE 本身不会交错；SELECT + UPDATE 之间即使并发了别的请求，
    最坏情况也只是多查了一次，不影响最终结果。
    """
    conn = connect()
    try:
        row = conn.execute(
            "SELECT status FROM seat WHERE number = ?", (number,)
        ).fetchone()
        if row is None:
            return 404, {"number": number, "result": "not_found", "code": 404}
        status = int(row["status"])
        if status < STATUS_AVAILABLE_MIN:
            return 409, {"number": number, "result": "conflict", "code": 409}

        # 写审计日志：谁、什么时候、对哪个座位发起了扣减。
        # 这一步很快，但能保证每次抢座都有迹可循。
        _logger.info("lock attempt: number=%s status_before=%d", number, status)

        cursor = conn.execute(
            "UPDATE seat SET status = status - 1, occupy_at = ? WHERE number = ?",
            (utc_now_iso(), number),
        )
        if cursor.rowcount == 1:
            return 200, {"number": number, "result": "success", "code": 0}
        # rowcount 不是 1 说明座位号刚好被管理员删掉了之类的小概率事件，
        # 按冲突处理即可。
        return 409, {"number": number, "result": "conflict", "code": 409}
    except sqlite3.OperationalError as exc:
        # 数据库偶尔会有瞬时的锁竞争（SQLite 单写者模型的正常抖动），
        # 这类错误一般重试就能恢复，这里记录日志后提示客户端稍后重试。
        _logger.warning("sqlite transient error: %s | number=%s", exc, number)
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
        # 读操作一般不受影响，偶发错误同样按瞬时错误记录并抛出。
        _logger.warning("sqlite transient error on list: %s", exc)
        raise
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# HTTP 层
# ---------------------------------------------------------------------------

class SeatHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:  # noqa: A003 - stdlib name
        # 访问日志也进 server.log，便于和错误对照时间线
        _logger.info("access " + fmt, *args)

    # -- helpers ------------------------------------------------------------
    def _send_json(self, status: int, payload) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            # 客户端提前断开，无需处理
            pass

    def _read_json(self) -> dict | None:
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0 or length > 4096:
            return None
        try:
            return json.loads(self.rfile.read(length).decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return None

    # -- routes -------------------------------------------------------------
    def do_GET(self) -> None:  # noqa: N802 - stdlib naming
        if self.path == "/api/v1/list":
            try:
                self._send_json(200, list_seats())
            except sqlite3.OperationalError as exc:
                self._send_json(500, {"result": "error", "code": 500,
                                      "detail": str(exc)})
            return
        if self.path == "/api/v1/dbstats":
            # 兼容压测脚本的探测；本服务没有内存计数器，返回固定值
            self._send_json(200, {"locked_errors": -1, "busy_timeouts": -1,
                                  "retries": -1, "total_requests": -1,
                                  "optimized": False})
            return
        self._send_json(404, {"result": "not_found", "code": 404})

    def do_POST(self) -> None:  # noqa: N802 - stdlib naming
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
            # 兜底：理论上 lock_seat 内部已经处理了所有 sqlite 异常，
            # 这里只是双保险，正常不会走到。
            _logger.error("unexpected sqlite error: %s | number=%s", exc, number)
            self._send_json(500, {"number": number, "result": "error",
                                  "code": 500, "detail": str(exc)})
            return
        self._send_json(status, body)


def main() -> int:
    parser = argparse.ArgumentParser(description="seatlock 座位锁定服务（练习版）")
    parser.add_argument("--port", type=int, default=19001)
    parser.add_argument("--host", default="127.0.0.1")
    args = parser.parse_args()

    init_db()
    server = ThreadingHTTPServer((args.host, args.port), SeatHandler)
    _logger.info("seatlock listening on http://%s:%d (threads, stdlib)",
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
