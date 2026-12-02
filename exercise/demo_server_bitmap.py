#!/usr/bin/env python3
"""工位分配演示服务：Python bigint 位图 + 服务端选座版。

协议继承 demo_server.py（/api/v1/list、/api/v1/lock、/status），并新增大数据集端点：
  POST /api/v1/lock_random  body {"user":"u1"}；服务端随机选座并原子锁定，一步返回座位号
  GET  /api/v1/stats        {"total":N,"taken":T,"free":F,"bitmap_bytes":B}
  GET  /api/v1/bitmap       原始二进制位图（bit=1 空闲；座位 i 是 bit i-1，小端字节序）

设计要点：
  * sqlite 文件（WAL，BEGIN IMMEDIATE 写事务）仍是唯一权威，零超卖不依赖位图；
  * 每 worker 进程内用 Python 任意精度 int 存空闲位图。Python bigint 位操作是 C 实现，
    270000 座只占 33750 字节；不需要手写位图库；
  * 进程内另维护 array('I') 空闲列表 + seat->slot 位置表，随机选座/删除都是 O(1)。
    位图是教学上的紧凑表示与二进制导出格式，空闲列表是选座加速器；
  * 位图只作加速索引：候选挑选时在本进程原子预留；其他 worker 锁走的座位由后台线程按
    (occupy_at,id) 游标增量同步清 bit；冲突候选也会被惰性清除。同步重复清除是幂等的；
  * async 入口只读请求体，sqlite 同步事务显式进 anyio 线程池，避免 demo_server.py 中
    async def 路由里执行同步 sqlite 调用时阻塞事件循环的问题；
  * lock_random 默认微批提交（BITMAP_BATCH=1）：每 worker 把最多 40 个独立条件 UPDATE
    合进一个 BEGIN IMMEDIATE，响应仍等待 commit；可用 BITMAP_BATCH=0 对照单事务直写。

运行: python exercise/demo_server_bitmap.py --port 19100 --seats 270000 --workers 16 [--db path]
环境变量: DEMO_DB / DEMO_SEATS / BITMAP_SYNC_SEC / BITMAP_PICK(list|scan) / BITMAP_LOCK_RETRY
         BITMAP_BATCH / BITMAP_BATCH_SIZE / BITMAP_BATCH_WAIT_MS / BITMAP_THREAD_TOKENS
         BITMAP_PROC_WLOCK / UVICORN_LOOP / UVICORN_HTTP
"""
import argparse
import json
import os
import queue
import random
import re
import sqlite3
import threading
import time
from array import array
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from pathlib import Path

import anyio
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, JSONResponse, Response

try:  # orjson 是本项目既有依赖；没有它也能运行
    import orjson

    def dumps_bytes(obj) -> bytes:
        return orjson.dumps(obj)
except Exception:  # pragma: no cover - 教学环境 fallback
    orjson = None

    def dumps_bytes(obj) -> bytes:
        return json.dumps(obj, separators=(",", ":")).encode()


DB_PATH = os.environ.get("DEMO_DB") or str(Path(__file__).resolve().parent / "seat-demo-bitmap.db")
SEATS = int(os.environ.get("DEMO_SEATS", "300"))
SYNC_SEC = float(os.environ.get("BITMAP_SYNC_SEC", "0.2"))
PICK_MODE = os.environ.get("BITMAP_PICK", "list")  # list=O(1) 空闲表；scan=纯 bigint 随机偏移扫描
LOCK_RETRY = int(os.environ.get("BITMAP_LOCK_RETRY", "16"))
BATCH_MODE = os.environ.get("BITMAP_BATCH", "1") == "1"  # lock_random 微批提交；语义仍是 sqlite 权威
BATCH_SIZE = int(os.environ.get("BITMAP_BATCH_SIZE", "40"))  # 40 是实测甜点；更大批反而拖慢全局写锁周转
BATCH_WAIT_MS = float(os.environ.get("BITMAP_BATCH_WAIT_MS", "1"))
THREAD_TOKENS = int(os.environ.get("BITMAP_THREAD_TOKENS", "40"))  # 40=anyio 默认；可调大做对照实验
NUMBER_RE = re.compile(r"^\d{4,8}$")
MISSING = 0xFFFFFFFF

_local = threading.local()
_wlock = threading.Lock()  # 进程内写串行；跨进程仍由 BEGIN IMMEDIATE/文件锁串行
_state_lock = threading.RLock()

_total_seats = 0
_free_bitmap = 0       # bit i-1 = 1 表示座位 i 空闲；Python bigint 不可变，更新产生新 bigint
_free_list = array("I")  # 空闲座位号（1-based）；随机选座 O(1)
_pos = array("I")        # seat -> _free_list 下标；MISSING 表示已占/不在空闲表
_ready = False

# 教学观测计数（单进程内；跨 worker 不汇总）
_metrics = {
    "lock_random_ok": 0,
    "lock_random_conflict": 0,
    "lock_random_exhausted": 0,
    "lock_ok": 0,
    "lock_conflict": 0,
    "tx_errors": 0,
    "sync_rows": 0,
    "sync_rounds": 0,
    "batches": 0,
    "batch_rows": 0,
    "batch_errors": 0,
    "batch_max_len": 0,
}
_batch_q = queue.Queue()
_cursor_ts = ""
_cursor_id = 0
_blob_cache = {"at": 0.0, "free": None, "all": None}


def open_db() -> sqlite3.Connection:
    c = sqlite3.connect(DB_PATH, timeout=10.0, isolation_level=None, check_same_thread=False)
    c.execute("PRAGMA busy_timeout = 10000")
    c.execute("PRAGMA synchronous = NORMAL")
    return c


def conn() -> sqlite3.Connection:
    c = getattr(_local, "c", None)
    if c is None:
        c = _local.c = open_db()
    return c


def init_db(seats: int) -> int:
    """幂等建表/灌座位，返回数据库中的实际座位数。"""
    c = open_db()
    try:
        # 多 worker 同时启动：先重试切 WAL，再用 BEGIN IMMEDIATE 串行初始化
        for _ in range(100):
            try:
                if c.execute("PRAGMA journal_mode").fetchone()[0].lower() != "wal":
                    c.execute("PRAGMA journal_mode = WAL")
                break
            except sqlite3.OperationalError:
                time.sleep(0.1)
        c.execute("BEGIN IMMEDIATE")
        c.execute(
            "CREATE TABLE IF NOT EXISTS seat (id INTEGER PRIMARY KEY AUTOINCREMENT,"
            " number VARCHAR(8) NOT NULL UNIQUE, status INTEGER NOT NULL DEFAULT 1,"
            " occupy_at TIMESTAMP NULL, owner TEXT NULL)"
        )
        count = c.execute("SELECT COUNT(*) FROM seat").fetchone()[0]
        if count == 0:
            c.executemany(
                "INSERT INTO seat (number, status) VALUES (?, 1)",
                [(f"{i:04d}",) for i in range(1, seats + 1)],
            )
            count = seats
        # 增量同步游标索引。部分索引只随成交量增长，空转查询基本为零成本。
        c.execute(
            "CREATE INDEX IF NOT EXISTS idx_seat_occupy_cursor"
            " ON seat(occupy_at, id) WHERE occupy_at IS NOT NULL"
        )
        c.execute("COMMIT")
        return count
    finally:
        c.close()


def utc_now() -> str:
    # timespec 固定 6 位小数，保证 ISO 字符串可按字典序排序，作为增量同步游标
    return datetime.now(timezone.utc).isoformat(timespec="microseconds")


def _rebuild_state(total: int) -> None:
    """从 sqlite 构建本进程位图/空闲列表，并把同步游标放到当前末尾。"""
    global _total_seats, _free_bitmap, _free_list, _pos, _cursor_ts, _cursor_id, _ready
    free_bitmap = (1 << total) - 1
    free_list = array("I", range(1, total + 1))
    pos = array("I", [MISSING]) + array("I", range(total))

    c = open_db()
    try:
        occupied = c.execute("SELECT number FROM seat WHERE status < 1 ORDER BY id").fetchall()
        maxcur = c.execute(
            "SELECT occupy_at, id FROM seat WHERE occupy_at IS NOT NULL"
            " ORDER BY occupy_at DESC, id DESC LIMIT 1"
        ).fetchone()
    finally:
        c.close()

    bitmap = free_bitmap
    for (num,) in occupied:
        try:
            idx = int(num)
        except (TypeError, ValueError):
            continue
        if 1 <= idx <= total:
            bit = 1 << (idx - 1)
            if bitmap & bit:
                bitmap &= ~bit
                p = pos[idx]
                if p != MISSING:
                    last = free_list.pop()
                    if p < len(free_list):
                        free_list[p] = last
                        pos[last] = p
                    pos[idx] = MISSING

    with _state_lock:
        _total_seats = total
        _free_bitmap = bitmap
        _free_list = free_list
        _pos = pos
        if maxcur:
            _cursor_ts, _cursor_id = str(maxcur[0]), int(maxcur[1])
        else:
            _cursor_ts, _cursor_id = "", 0
        _ready = True


def _remove_free(idx: int) -> bool:
    """把 idx 从本进程空闲索引移除；返回是否真的是第一次移除（幂等）。"""
    global _free_bitmap
    if not (1 <= idx <= _total_seats):
        return False
    with _state_lock:
        if _pos[idx] == MISSING:
            return False
        p = _pos[idx]
        last = _free_list.pop()
        if p < len(_free_list):
            _free_list[p] = last
            _pos[last] = p
        _pos[idx] = MISSING
        _free_bitmap &= ~(1 << (idx - 1))
        return True


def _pick_free_list() -> int:
    """O(1) 均匀随机：空闲表随机下标。返回 0 表示本进程认为已抢光。"""
    with _state_lock:
        n = len(_free_list)
        if n == 0:
            return 0
        return _free_list[random.randrange(n)]


def _pick_free_scan() -> int:
    """纯 bigint 随机偏移扫描（对照组）：移位/低位提取都是 C 实现但 O(位图长度)。"""
    with _state_lock:
        x = _free_bitmap
        total = _total_seats
    if not x:
        return 0
    start = random.randrange(total)
    y = x >> start
    if y:
        idx = start + ((y & -y).bit_length() - 1) + 1
        if idx <= total:
            return idx
    idx = (x & -x).bit_length()  # 回绕到最低空闲位；bit_length 正好是 1-based 座位号
    return idx if 1 <= idx <= total else 0


def pick_free() -> int:
    return _pick_free_scan() if PICK_MODE == "scan" else _pick_free_list()


def _drop_locked(idx: int, pos_hint=None) -> None:
    """在已持有 _state_lock 时删除空闲索引（调用者保证 idx 当前空闲）。"""
    global _free_bitmap
    p = _pos[idx] if pos_hint is None else pos_hint
    last = _free_list.pop()
    if p < len(_free_list):
        _free_list[p] = last
        _pos[last] = p
    _pos[idx] = MISSING
    _free_bitmap &= ~(1 << (idx - 1))


def pick_and_reserve() -> int:
    """随机挑一个空闲位并在同一临界区内本地预留，返回 0 表示本进程认为已抢光。

    没有这一步时，同进程多个线程会在「pick 后、commit 后 remove 前」重复挑中同一座位；
    预留只是本进程索引优化，跨进程冲突仍由 sqlite 条件 UPDATE 最终仲裁。
    """
    global _free_bitmap
    with _state_lock:
        total = _total_seats
        if not _free_list:
            return 0
        if PICK_MODE == "scan":
            x = _free_bitmap
            start = random.randrange(total)
            y = x >> start
            if y:
                idx = start + ((y & -y).bit_length() - 1) + 1
                if not (1 <= idx <= total) or _pos[idx] == MISSING:
                    idx = (x & -x).bit_length()
            else:
                idx = (x & -x).bit_length()
            if not (1 <= idx <= total) or _pos[idx] == MISSING:
                return 0
            _drop_locked(idx)
            return idx
        n = len(_free_list)
        slot = random.randrange(n)
        idx = _free_list[slot]
        _drop_locked(idx, slot)
        return idx


def restore_free(idx: int) -> None:
    """事务未成交时归还本地预留（只在确认 sqlite 未占有该座位时调用）。"""
    global _free_bitmap
    if not (1 <= idx <= _total_seats):
        return
    with _state_lock:
        if _pos[idx] != MISSING:
            return
        _pos[idx] = len(_free_list)
        _free_list.append(idx)
        _free_bitmap |= 1 << (idx - 1)


def free_count() -> int:
    with _state_lock:
        return len(_free_list)


def sync_once(limit: int = 20000) -> int:
    """按 (occupy_at,id) 游标把其他 worker 的锁定增量并入本进程索引。返回读取行数。"""
    global _cursor_ts, _cursor_id
    if not _ready:
        return 0
    # 游标是单调的；先复制，避免与后台线程自身下一轮交叉
    with _state_lock:
        ts, cid = _cursor_ts, _cursor_id
    rows = conn().execute(
        "SELECT number, occupy_at, id FROM seat"
        " WHERE occupy_at IS NOT NULL AND (occupy_at, id) > (?, ?)"
        " ORDER BY occupy_at, id LIMIT ?",
        (ts, cid, limit),
    ).fetchall()
    if not rows:
        return 0
    removed = 0
    for num, ots, oid in rows:
        try:
            idx = int(num)
        except (TypeError, ValueError):
            continue
        if _remove_free(idx):
            removed += 1
    with _state_lock:
        # 同步线程只有一个；请求路径不推进游标，因此直接推进到最后读到的一行
        _cursor_ts, _cursor_id = str(rows[-1][1]), int(rows[-1][2])
    _metrics["sync_rows"] += len(rows)
    _metrics["sync_rounds"] += 1
    return len(rows)


def sync_loop() -> None:
    while True:
        try:
            # LIMIT 只保护单轮长度；如果一轮读满，立刻续读，避免高压下游标落后
            while sync_once() >= 20000:
                pass
        except Exception as e:  # 同步失败只影响索引新鲜度，不影响正确性；保留旧索引
            print(f"{datetime.now():%Y-%m-%d %H:%M:%S.%f}"[:23], "bitmap sync error:", e, flush=True)
        time.sleep(SYNC_SEC)


def force_sync() -> None:
    """给 stats/bitmap/list 等低频观测端点用：把已落盘的增量尽量追到当前。"""
    try:
        for _ in range(20):
            if sync_once() < 20000:
                break
    except Exception:
        pass


@asynccontextmanager
async def lifespan(_app):
    # anyio 默认线程池容量是 40；压测中 batch_max_len 精确卡在 40 说明它不是
    # sqlite/批量参数的上限，而是 Python 框架线程池上限。默认保持 40（实测甜点），
    # 但显式写成配置，便于课堂用 BITMAP_THREAD_TOKENS 做对照实验。
    anyio.to_thread.current_default_thread_limiter().total_tokens = THREAD_TOKENS
    total = init_db(SEATS)
    _rebuild_state(total)
    threading.Thread(target=sync_loop, daemon=True, name="bitmap-sync").start()
    if BATCH_MODE:
        threading.Thread(target=_batch_loop, daemon=True, name="bitmap-batch-writer").start()
    yield


app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)


def json_bytes(obj, status: int = 200) -> Response:
    return Response(dumps_bytes(obj), status_code=status, media_type="application/json")


@app.get("/api/v1/stats")
def stats():
    force_sync()
    with _state_lock:
        total = _total_seats
        free = len(_free_list)
    body = (
        b'{"total":%d,"taken":%d,"free":%d,"bitmap_bytes":%d,"pid":%d}'
        % (total, total - free, free, (total + 7) // 8, os.getpid())
    )
    return Response(body, media_type="application/json")


@app.get("/internal/stats")
def internal_stats():
    with _state_lock:
        total = _total_seats
        free = len(_free_list)
        cur = (_cursor_ts, _cursor_id)
    m = dict(_metrics)
    m.update({"total": total, "free": free, "cursor": cur, "pick": PICK_MODE, "sync_sec": SYNC_SEC,
              "batch": BATCH_MODE, "batch_size": BATCH_SIZE, "batch_wait_ms": BATCH_WAIT_MS,
              "thread_tokens": THREAD_TOKENS})
    return json_bytes(m)


@app.get("/api/v1/bitmap")
def bitmap_bytes():
    force_sync()
    with _state_lock:
        x = _free_bitmap
        total = _total_seats
        free = len(_free_list)
    data = x.to_bytes((total + 7) // 8, "little")
    return Response(
        data,
        media_type="application/octet-stream",
        headers={"X-Seats": str(total), "X-Free": str(free)},
    )


def build_list_blob(free_only: bool) -> bytes:
    """从位图生成兼容 list。它是教学对照/调试口，不是大数据集的热路径。"""
    with _state_lock:
        x = _free_bitmap
        total = _total_seats
    # 先一次性转成 bytes，再在字节里按位看；逐座位移位会产生 O(n²) 的 bigint 拷贝。
    data = x.to_bytes((total + 7) // 8, "little")
    items = []
    for idx in range(1, total + 1):
        free = bool(data[(idx - 1) >> 3] & (1 << ((idx - 1) & 7)))
        if free_only and not free:
            continue
        items.append({"id": idx, "number": f"{idx:04d}", "status": 1 if free else 0})
    return dumps_bytes(items)


@app.get("/api/v1/list")
def list_seats(free: int = 0):
    """兼容契约。按 1 秒 TTL 懒生成；bitmap 模式压测不会调用它。"""
    force_sync()
    key = "free" if free else "all"
    now = time.monotonic()
    cached = _blob_cache[key]
    if cached is not None and now - _blob_cache["at"] < 1.0:
        return Response(cached, media_type="application/json")
    blob = build_list_blob(bool(free))
    other = build_list_blob(not bool(free))
    _blob_cache[key] = blob
    _blob_cache["free" if key == "all" else "all"] = other
    _blob_cache["at"] = now
    return Response(blob, media_type="application/json")


STATUS_HTML = """<!doctype html><html lang="zh"><head><meta charset="utf-8"><title>座位状态（Python bitmap 版）</title>
<style>body{font-family:sans-serif;margin:16px}
canvas{image-rendering:pixelated;border:1px solid #ccc}
code{background:#eee;padding:1px 4px;border-radius:3px}
</style></head><body><h2>座位状态（Python bitmap 变体）</h2>
<p>座位状态从 <code>/api/v1/bitmap</code> 一次下载二进制位图（每座位 1 bit），浏览器按位解码后用 canvas 渲染：每像素一个座位。</p>
<p id="summary">加载中…</p><canvas id="cv"></canvas>
<script>
async function load(){
  const r = await fetch('/api/v1/bitmap');
  const buf = new Uint8Array(await r.arrayBuffer());
  const n = parseInt(r.headers.get('X-Seats') || '0', 10);
  const free = parseInt(r.headers.get('X-Free') || '0', 10);
  document.getElementById('summary').textContent =
    '总数 ' + n + '，空闲 ' + free + '，已占用 ' + (n - free) +
    '，位图 ' + buf.length + ' 字节（' + new Date().toLocaleTimeString() + '，每 2 秒刷新）';
  const cols = Math.ceil(Math.sqrt(n));
  const rows = Math.ceil(n / cols);
  const cv = document.getElementById('cv');
  cv.width = cols; cv.height = rows;
  cv.style.width = Math.min(cols, 1100) + 'px';
  const ctx = cv.getContext('2d');
  const img = ctx.createImageData(cols, rows);
  for (let i = 1; i <= n; i++){
    const isFree = (buf[(i - 1) >> 3] & (1 << ((i - 1) & 7))) !== 0;
    const o = (i - 1) * 4;
    img.data[o]   = isFree ? 76  : 229;
    img.data[o+1] = isFree ? 175 : 115;
    img.data[o+2] = isFree ? 80  : 115;
    img.data[o+3] = 255;
  }
  ctx.putImageData(img, 0, 0);
}
load(); setInterval(load, 2000);
</script></body></html>"""


@app.get("/status", response_class=HTMLResponse)
def status_page():
    return STATUS_HTML


def fmt_num(idx: int) -> str:
    return f"{idx:04d}" if idx < 10000 else str(idx)


def _begin_write(c: sqlite3.Connection) -> None:
    c.execute("BEGIN IMMEDIATE")


def _batch_loop() -> None:
    """每 worker 一个微批写线程：把多个独立座位的条件 UPDATE 合进一个 BEGIN IMMEDIATE。

    这不是绕过 sqlite：每一行仍是 `WHERE id=? AND status>=1` 的权威条件更新，
    零超卖由 sqlite 保证；批处理只是把全局写锁的 begin/commit 固定成本摊薄。
    """
    c = open_db()
    while True:
        first = _batch_q.get()
        batch = [first]
        deadline = time.monotonic() + BATCH_WAIT_MS / 1000.0
        while len(batch) < BATCH_SIZE:
            timeout = deadline - time.monotonic()
            if timeout <= 0:
                break
            try:
                batch.append(_batch_q.get(timeout=timeout))
            except queue.Empty:
                break
        n = len(batch)
        if n > _metrics["batch_max_len"]:
            _metrics["batch_max_len"] = n
        try:
            c.execute("BEGIN IMMEDIATE")
            try:
                for item in batch:
                    idx, user, _ev, out = item
                    cur = c.execute(
                        "UPDATE seat SET status = status - 1, occupy_at = ?, owner = ?"
                        " WHERE id = ? AND status >= 1",
                        (utc_now(), user, idx),
                    )
                    out["rowcount"] = cur.rowcount
                c.execute("COMMIT")
                _metrics["batches"] += 1
                _metrics["batch_rows"] += n
            except BaseException:
                if c.in_transaction:
                    c.execute("ROLLBACK")
                raise
        except Exception as e:
            _metrics["batch_errors"] += 1
            for item in batch:
                item[3]["error"] = str(e)[:120]
        for _idx, _user, ev, out in batch:
            ev.set()


def lock_random_batched(user) -> tuple[int, bytes]:
    for _ in range(max(1, LOCK_RETRY)):
        idx = pick_and_reserve()
        if idx == 0:
            _metrics["lock_random_exhausted"] += 1
            return 409, b'{"result":"exhausted","code":409}'
        ev = threading.Event()
        out = {}
        _batch_q.put((idx, user, ev, out))
        if not ev.wait(12.0):
            # 结果不确定（理论上只在批线程卡死时发生）：座位可能已成交，不能归还；
            # 客户端超时重试与直写路径的语义相同。
            return 503, b'{"result":"batch_timeout","code":503}'
        if "error" in out:
            # commit 阶段的错误结果不确定：宁可让本地索引保守地漏掉这个座位，也不能
            # 把它放回空闲表制造潜在重卖；sqlite 仍是权威，后台状态不影响正确性。
            body = dumps_bytes({"result": "busy", "code": 503, "error": out["error"]})
            return 503, body
        if out.get("rowcount") == 1:
            num = fmt_num(idx)
            _metrics["lock_random_ok"] += 1
            return 200, b'{"number":"' + num.encode() + b'","result":"success","code":0}'
        # rowcount=0：权威 sqlite 说该座已占；本地预留无需恢复，换个候选继续。
        _metrics["lock_random_conflict"] += 1
    return 409, b'{"result":"conflict","code":409}'


def _lock_random_tx_inner(user) -> tuple[int, bytes]:
    c = conn()
    try:
        for _ in range(max(1, LOCK_RETRY)):
            # 关键性能细节：候选挑选发生在 BEGIN IMMEDIATE 之前。
            # SQLite 写锁是跨全部 worker 的全局串行点；把 Python 侧的随机挑选、
            # 数组/位图操作放在写锁外，能缩短每个进程持有全局写锁的时间。
            idx = pick_and_reserve()
            if idx == 0:
                _metrics["lock_random_exhausted"] += 1
                return 409, b'{"result":"exhausted","code":409}'
            num = fmt_num(idx)
            _begin_write(c)
            try:
                # id 与 number 由 init_db 同序生成；lock_random 已经拿到整数座位号，
                # 直接走 rowid 主键，避开 text UNIQUE 索引查找（教学对照：热路径少一层索引）。
                cur = c.execute(
                    "UPDATE seat SET status = status - 1, occupy_at = ?, owner = ?"
                    " WHERE id = ? AND status >= 1",
                    (utc_now(), user, idx),
                )
                if cur.rowcount == 1:
                    c.execute("COMMIT")
                    _metrics["lock_random_ok"] += 1
                    return 200, b'{"number":"' + num.encode() + b'","result":"success","code":0}'
                c.execute("ROLLBACK")
            except BaseException:
                if c.in_transaction:
                    c.execute("ROLLBACK")
                raise
            # 位图说空闲但权威 sqlite 说已占：这是跨 worker 同步延迟造成的假空位。
            # 候选在 pick_and_reserve 时已从本进程索引移除，无需恢复；换个候选继续。
            _metrics["lock_random_conflict"] += 1
        # 多次撞假空位：让客户端重试；后台同步很快会追上
        return 409, b'{"result":"conflict","code":409}'
    except sqlite3.OperationalError as e:
        _metrics["tx_errors"] += 1
        body = dumps_bytes({"result": "busy", "code": 503, "error": str(e)[:120]})
        return 503, body


# 进程内写串行锁默认关闭：demo_server 用它减少 sqlite 竞争，但在 bitmap 热路径上它会把
# 每个 worker 限制成「一次只有一个 BEGIN IMMEDIATE 候选者」，实测是吞吐瓶颈。
# BEGIN IMMEDIATE 本身已经是跨进程仲裁；保留开关只是为了课堂对照实验。
USE_PROC_WLOCK = os.environ.get("BITMAP_PROC_WLOCK", "0") == "1"


def lock_random_tx(user) -> tuple[int, bytes]:
    """sqlite 权威事务内完成服务端选座。返回 (http_status, json_body)。"""
    if not _ready:
        return 503, b'{"result":"starting","code":503}'
    if BATCH_MODE:
        return lock_random_batched(user)
    if not USE_PROC_WLOCK:
        return _lock_random_tx_inner(user)
    with _wlock:
        return _lock_random_tx_inner(user)


def parse_body_user(raw: bytes) -> tuple[dict, object]:
    """按原版契约解析 JSON 请求体：不要求 Content-Type（Go 压测客户端不设置它）。"""
    try:
        data = json.loads(raw.decode("utf-8")) if raw else None
    except (UnicodeDecodeError, json.JSONDecodeError):
        data = None
    if not isinstance(data, dict):
        return {}, None
    user = data.get("user")
    if user is not None and not isinstance(user, str):
        user = str(user)
    return data, user


@app.post("/api/v1/lock_random")
async def lock_random(request: Request):
    # async 入口只读取/解析几十字节的请求体；sqlite 同步事务显式放进线程池，
    # 避免 demo_server.py 那种 async 路由里直接阻塞事件循环的结构性矛盾。
    raw = await request.body()
    _data, user = parse_body_user(raw)
    status, body = await anyio.to_thread.run_sync(lock_random_tx, user)
    return Response(body, status_code=status, media_type="application/json")


def do_lock(number: str, user) -> tuple[int, bytes]:
    c = conn()
    try:
        with _wlock:
            c.execute("BEGIN IMMEDIATE")  # 校验与更新在同一写事务内原子完成
            try:
                row = c.execute("SELECT status, owner FROM seat WHERE number = ?", (number,)).fetchone()
                if row is None:
                    c.execute("ROLLBACK")
                    return 404, dumps_bytes({"number": number, "result": "not_found", "code": 404})
                status, owner = row
                if status < 1:
                    c.execute("ROLLBACK")
                    if user is not None and owner == user:  # 同一用户重复锁定：幂等成功
                        return 200, dumps_bytes({"number": number, "result": "success", "code": 0})
                    _metrics["lock_conflict"] += 1
                    return 409, dumps_bytes({"number": number, "result": "conflict", "code": 409})
                c.execute(
                    "UPDATE seat SET status = status - 1, occupy_at = ?, owner = ?"
                    " WHERE number = ? AND status >= 1",
                    (utc_now(), user, number),
                )
                c.execute("COMMIT")
            except BaseException:
                if c.in_transaction:
                    c.execute("ROLLBACK")
                raise
        try:
            _remove_free(int(number))
        except ValueError:
            pass
        _metrics["lock_ok"] += 1
        return 200, dumps_bytes({"number": number, "result": "success", "code": 0})
    except sqlite3.OperationalError as e:
        _metrics["tx_errors"] += 1
        return 503, dumps_bytes({"number": number, "result": "busy", "code": 503, "error": str(e)[:120]})


@app.post("/api/v1/lock")
async def lock(request: Request):
    raw = await request.body()
    data, user = parse_body_user(raw)
    number = data.get("number")
    if not isinstance(number, str) or not NUMBER_RE.match(number):
        return JSONResponse({"number": number, "result": "not_found", "code": 404}, 404)
    status, body = await anyio.to_thread.run_sync(do_lock, number, user)
    return Response(body, status_code=status, media_type="application/json")


if __name__ == "__main__":
    import sys

    import uvicorn

    p = argparse.ArgumentParser()
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=19100)
    p.add_argument("--seats", type=int, default=300)
    p.add_argument("--workers", type=int, default=1)
    p.add_argument("--db", default=DB_PATH)
    a = p.parse_args()
    os.environ["DEMO_DB"], os.environ["DEMO_SEATS"] = a.db, str(a.seats)
    init_db(a.seats)
    # 用 import 字符串才能多 worker；也可: DEMO_DB=.. uvicorn demo_server_bitmap:app --workers 16
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    uvicorn.run(
        "demo_server_bitmap:app",
        host=a.host,
        port=a.port,
        workers=a.workers,
        loop=os.environ.get("UVICORN_LOOP", "auto"),
        http=os.environ.get("UVICORN_HTTP", "auto"),
        access_log=False,
        log_level="warning",
        log_config={
            "version": 1,
            "disable_existing_loggers": False,
            "formatters": {"d": {"format": "%(asctime)s %(levelname)s %(message)s"}},
            "handlers": {"h": {"class": "logging.StreamHandler", "formatter": "d"}},
            "loggers": {"uvicorn": {"handlers": ["h"], "level": "WARNING", "propagate": False}},
        },
    )
