#!/usr/bin/env python3
"""seatlock-guard-fixed —— stage1c 看门狗故障的修复参考版（教师专用）

相对 stage1c-watchdog/server.py 的修复点（逐条解释见 teacher/README.md）：

1. 看门狗**只观察、不破坏在役对象**：需要更新快照时，后台线程先完整构建
   新版本，构建完成后一次性原子替换引用——读者要么拿旧版要么拿新版，
   不存在「快照缺失」窗口；
2. 回收判据区分「健康繁忙」与「真泄漏」：只有在**没有在飞请求**且连接
   速率持续偏高时才判定泄漏，外加 15 秒冷却，避免高峰被误判；
3. 请求路径与重建路径解耦：鉴权读取的是不可变快照引用，永不返回 503
   （身份目录本身是只读投影，用稍旧的版本鉴权在业务上完全可接受）。

API 与 buggy 版一致，压测脚本一字不改即可对照。
"""

from __future__ import annotations

import argparse
import hashlib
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
DB_PATH = BASE_DIR / "seat-watchdog-fixed.db"
LOG_PATH = BASE_DIR / "server-watchdog-fixed.log"

SEAT_PREFIXES = ("9w", "9e", "5w", "5e")
SEATS_PER_PREFIX = 400
SEED_STATUS = 1

_logger = logging.getLogger("seatlock-guard-fixed")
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
_stats = {"snapshot_recycled": 0, "snapshot_rebuilt": 0, "unavailable_503": 0,
          "lock_success": 0, "watchdog_skipped_busy": 0}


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
    conn = sqlite3.connect(DB_PATH, timeout=5.0, autocommit=True)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA busy_timeout = 5000")
    return conn


def init_db() -> None:
    conn = connect()
    try:
        conn.execute("PRAGMA journal_mode = WAL")
        conn.execute(
            "CREATE TABLE IF NOT EXISTS seat ("
            "id INTEGER PRIMARY KEY AUTOINCREMENT, "
            "number VARCHAR(8) NOT NULL UNIQUE, "
            "status INTEGER NOT NULL DEFAULT 1, "
            "occupy_at TIMESTAMP NULL)")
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
# 身份快照：原子替换，永不缺失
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
        check = hashlib.sha256(normalized.encode("utf-8")).hexdigest()
        entries[f"u{i:05d}"] = check[:16]
    return Snapshot(generation, chain.hexdigest()[:32], entries)


def install_snapshot(snap: Snapshot) -> None:
    global _snapshot
    with _snapshot_lock:
        _snapshot = snap  # 原子替换：旧版读者的引用依然有效
    bump("snapshot_rebuilt")
    _logger.info("auth snapshot installed: generation=%d digest=%s",
                 snap.generation, snap.digest)


def refresh_snapshot_async() -> None:
    """后台刷新：先完整构建再替换，全程不存在缺失窗口。"""
    global _snapshot_generation
    started = time.perf_counter()
    _snapshot_generation += 1
    snap = build_directory_snapshot(_snapshot_generation)
    install_snapshot(snap)
    _logger.info("snapshot refresh finished in %.2fs", time.perf_counter() - started)


def require_identity() -> bool:
    with _snapshot_lock:
        snap = _snapshot
    return snap is not None


# ---------------------------------------------------------------------------
# 看门狗（修复版）：区分健康繁忙与泄漏 + 冷却 + 不破坏在役对象
# ---------------------------------------------------------------------------

_conn_counter_lock = threading.Lock()
_connections_recent = 0
_in_flight = 0  # 在飞请求数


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
            # 修复 2：在飞请求存在说明连接是「健康繁忙」而不是泄漏，
            # 高峰期连接速率冲高是正常的，不误判、不回收。
            bump("watchdog_skipped_busy")
            _logger.info("watchdog: rate=%d/s but %d requests in flight — healthy load, skip",
                         recent, in_flight)
            continue
        if now < cooldown_until:
            continue
        cooldown_until = now + 15.0
        # 修复 1：回收 = 后台重建 + 原子替换，而不是先把在役快照炸掉
        bump("snapshot_recycled")
        _logger.warning("watchdog refreshing snapshot in background (rate=%d/s, idle)", recent)
        threading.Thread(target=refresh_snapshot_async, daemon=True).start()


NUMBER_RE = re.compile(r"^[95][we]\d{3}$")


def validate_number(number: str) -> bool:
    if not isinstance(number, str) or len(number) > 8:
        return False
    return bool(NUMBER_RE.match(number))


def lock_seat(number: str) -> tuple[int, dict]:
    conn = connect()
    note_connection_opened()
    try:
        cursor = conn.execute(
            "UPDATE seat SET status = status - 1, occupy_at = ?"
            " WHERE number = ? AND status >= 1",
            (utc_now_iso(), number),
        )
        if cursor.rowcount == 1:
            bump("lock_success")
            return 200, {"number": number, "result": "success", "code": 0}
        row = conn.execute(
            "SELECT status FROM seat WHERE number = ?", (number,)
        ).fetchone()
        if row is None:
            return 404, {"number": number, "result": "not_found", "code": 404}
        return 409, {"number": number, "result": "conflict", "code": 409}
    except sqlite3.OperationalError as exc:
        _logger.error("sqlite error: %s | number=%s", exc, number)
        return 500, {"number": number, "result": "error", "code": 500,
                     "detail": str(exc)}
    finally:
        conn.close()


def list_seats() -> list[dict]:
    conn = connect()
    note_connection_opened()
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

    def _auth_gate(self) -> bool:
        if require_identity():
            return True
        bump("unavailable_503")
        self._send_json(503, {"result": "error", "code": 503,
                              "detail": "identity_snapshot_unavailable"})
        return False

    def do_GET(self) -> None:  # noqa: N802
        if self.path == "/api/v1/dbstats":
            with _stats_lock:
                snapshot = dict(_stats)
            snapshot["optimized"] = True
            self._send_json(200, snapshot)
            return
        if self.path == "/api/v1/list":
            note_request_start()
            try:
                if not self._auth_gate():
                    return
                try:
                    self._send_json(200, list_seats())
                except sqlite3.OperationalError as exc:
                    self._send_json(500, {"result": "error", "code": 500,
                                          "detail": str(exc)})
            finally:
                note_request_end()
            return
        self._send_json(404, {"result": "not_found", "code": 404})

    def do_POST(self) -> None:  # noqa: N802
        if self.path != "/api/v1/lock":
            self._send_json(404, {"result": "not_found", "code": 404})
            return
        note_request_start()
        try:
            if not self._auth_gate():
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
        finally:
            note_request_end()


def main() -> int:
    parser = argparse.ArgumentParser(description="seatlock-guard-fixed 看门狗修复版")
    parser.add_argument("--port", type=int, default=19014)
    parser.add_argument("--host", default="127.0.0.1")
    args = parser.parse_args()

    init_db()
    install_snapshot(build_directory_snapshot(1))
    threading.Thread(target=watchdog_loop, daemon=True,
                     name="resource-watchdog").start()

    server = ThreadingHTTPServer((args.host, args.port), SeatHandler)
    _logger.info("seatlock-guard-fixed listening on http://%s:%d", args.host, args.port)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
