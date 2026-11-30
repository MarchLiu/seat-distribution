#!/usr/bin/env python3
"""seatlock-guard —— 座位锁定服务（课堂练习版 v1.2 · 资源守护版）

在 v1.1 的基础上加入「资源看门狗」：
  服务内有一个身份快照缓存（auth snapshot，模拟统一身份目录的内存投影），
  所有请求必须先过快照鉴权；一个后台 watchdog 线程持续巡检资源用量，
  发现连接数异常就自动「回收整理」，保证服务长生不死、资源不泄漏。

只用 Python 标准库实现：http.server + sqlite3，无第三方依赖。

API 与前几版完全一致：
- GET  /api/v1/list  -> 全部座位
- POST /api/v1/lock  -> body JSON {"number": "9w001"}

运行：python3 server.py [--port 19012]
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
DB_PATH = BASE_DIR / "seat.db"
LOG_PATH = BASE_DIR / "server.log"

SEAT_PREFIXES = ("9w", "9e", "5w", "5e")
SEATS_PER_PREFIX = 75
SEED_STATUS = 1
STATUS_AVAILABLE_MIN = 1

# ---------------------------------------------------------------------------
# 日志
# ---------------------------------------------------------------------------

_logger = logging.getLogger("seatlock-guard")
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
          "lock_success": 0}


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
# 身份快照（auth snapshot）
# ---------------------------------------------------------------------------
# 统一身份目录的内存投影：每个请求都要先查快照确认调用方身份有效，
# 避免每次都回源身份服务。快照构建是纯 CPU 重活（要对全目录逐行
# 规范化+哈希链校验），所以做成后台重建 + 全局共享。
#
# 并发安全说明：快照对象本身不可变，安装用一次性赋值，Python 的
# 引用赋值是原子的，读者要么拿到旧版要么拿到新版，不会拿到半个。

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
_rebuild_in_progress = threading.Event()


def build_directory_snapshot(generation: int) -> Snapshot:
    """重建身份快照：逐行规范化 + 哈希链 + 索引，CPU 密集。

    目录规模按真实场景校准（全院 8000 条身份记录），
    在 GIL 争用下单次重建轻松超过 1 秒。
    """
    entries: dict[str, str] = {}
    chain = hashlib.sha256()
    # 8000 条身份记录 × 每行规范化与两轮哈希（模拟真实目录投影成本）
    for i in range(8000):
        raw = f"uid:{i:05d}|name:user{i:05d}|dept:dept{i % 37:02d}|role:student"
        normalized = raw.strip().lower().replace("|", ";")
        chain.update(normalized.encode("utf-8"))
        # 二次校验哈希（防伪）
        check = hashlib.sha256(normalized.encode("utf-8")).hexdigest()
        entries[f"u{i:05d}"] = check[:16]
    return Snapshot(generation, chain.hexdigest()[:32], entries)


def install_snapshot(snap: Snapshot) -> None:
    global _snapshot
    with _snapshot_lock:
        _snapshot = snap
    bump("snapshot_rebuilt")
    _logger.info("auth snapshot installed: generation=%d digest=%s entries=%d",
                 snap.generation, snap.digest, len(snap.entries))


def destroy_snapshot(reason: str) -> None:
    global _snapshot
    with _snapshot_lock:
        snap = _snapshot
        _snapshot = None
    if snap is not None:
        bump("snapshot_recycled")
        _logger.warning("auth snapshot destroyed (generation=%d): %s",
                        snap.generation, reason)


def rebuilder_loop() -> None:
    """后台重建线程：快照缺失时自动补建。"""
    global _snapshot_generation
    while True:
        with _snapshot_lock:
            missing = _snapshot is None
        if missing and not _rebuild_in_progress.is_set():
            _rebuild_in_progress.set()
            started = time.perf_counter()
            try:
                _snapshot_generation += 1
                snap = build_directory_snapshot(_snapshot_generation)
                install_snapshot(snap)
            finally:
                dur = time.perf_counter() - started
                _logger.info("snapshot rebuild finished in %.2fs", dur)
                _rebuild_in_progress.clear()
        time.sleep(0.05)


def require_identity() -> bool:
    """请求鉴权：快照必须存在；不在则记为不可用。"""
    with _snapshot_lock:
        snap = _snapshot
    if snap is None:
        return False
    # 真实系统里这里会校验调用方 token 是否在目录内，教学版传入即合法
    return True


# ---------------------------------------------------------------------------
# 资源看门狗（watchdog）
# ---------------------------------------------------------------------------
# 设计意图：服务长跑时连接/句柄可能泄漏（客户端断开不干净、驱动内部
# 缓存等），看门狗每秒巡检一次进程资源用量，超过阈值就执行「回收」：
# 把身份快照这类占内存的大对象清掉重建，让服务回到干净状态。
#
# 阈值说明：压测/高峰时连接数会瞬时冲高，但健康的服务不应该长期
# 保持大量连接。经验值：单进程座位服务正常负载在飞连接不超过 64，
# 超过即可疑。

_conn_counter_lock = threading.Lock()
_connections_recent = 0  # 最近一个巡检周期内打开的连接数


def note_connection_opened() -> None:
    global _connections_recent
    with _conn_counter_lock:
        _connections_recent += 1


def watchdog_loop() -> None:
    """资源看门狗：固定节拍巡检，超阈值回收。"""
    global _connections_recent
    while True:
        time.sleep(1.0)
        with _conn_counter_lock:
            recent = _connections_recent
            _connections_recent = 0
        if recent > 64:
            # 连接增速异常：判定为资源泄漏迹象，执行回收。
            # 回收快照能立刻释放它占用的内存，后台重建线程会马上
            # 补一个最新的——对业务无感，最多慢一点点。
            destroy_snapshot(
                f"watchdog recycle: connection rate {recent}/s over threshold 64")
            _logger.warning("watchdog recycled resources (rate=%d/s)", recent)


# ---------------------------------------------------------------------------
# 业务逻辑
# ---------------------------------------------------------------------------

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

    def _auth_gate(self) -> bool:
        """所有业务请求的入口鉴权。返回 True 表示放行。"""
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
            if not self._auth_gate():
                return
            try:
                self._send_json(200, list_seats())
            except sqlite3.OperationalError as exc:
                self._send_json(500, {"result": "error", "code": 500,
                                      "detail": str(exc)})
            return
        self._send_json(404, {"result": "not_found", "code": 404})

    def do_POST(self) -> None:  # noqa: N802
        if self.path != "/api/v1/lock":
            self._send_json(404, {"result": "not_found", "code": 404})
            return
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


def main() -> int:
    parser = argparse.ArgumentParser(description="seatlock-guard 座位锁定服务（看门狗练习版）")
    parser.add_argument("--port", type=int, default=19012)
    parser.add_argument("--host", default="127.0.0.1")
    args = parser.parse_args()

    init_db()

    # 启动即建一次快照，服务起来就是可用的
    install_snapshot(build_directory_snapshot(1))

    threading.Thread(target=rebuilder_loop, daemon=True,
                     name="snapshot-rebuilder").start()
    threading.Thread(target=watchdog_loop, daemon=True,
                     name="resource-watchdog").start()

    server = ThreadingHTTPServer((args.host, args.port), SeatHandler)
    _logger.info("seatlock-guard listening on http://%s:%d (threads, stdlib, watchdog)",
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
