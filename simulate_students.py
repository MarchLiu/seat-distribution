#!/usr/bin/env python3
"""模拟 300 名学生并发浏览座位 + 抢座的压测脚本（课堂练习版）。

模型：持续竞争循环
- 每个虚拟学生反复执行：GET /api/v1/list 浏览座位 → 若有可抢座位则 POST /api/v1/lock 抢一个；
- 抢座成功（200 result=success）的学生「离场」退出用户池；冲突（409）的学生留在池中继续抢；
- 用户池清空或总次数预算耗尽时结束。

运行（项目环境里有 requests；也可用 uv run）：
    python3 simulate_students.py --base-url http://127.0.0.1:19001 \
        --users 300 --workers 30 --attempts 20000 --log run-client.log

输出：
- 终端打印统计报告；
- --log 指定的文件里写入逐条意外错误明细 + 汇总（供课后与服务器日志对照分析）。

退出码：0 = 全部符合预期；1 = 出现 status<0 超卖 / 预期外错误 / success 计数不一致。
"""

from __future__ import annotations

import argparse
import random
import statistics
import sys
import threading
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor

try:
    import requests
except ImportError:
    print("[错误] 缺少依赖 requests：pip install requests 或使用项目 uv 环境")
    sys.exit(2)

LIST_PATH = "/api/v1/list"
LOCK_PATH = "/api/v1/lock"
EXPECTED_STATUSES = frozenset({200, 409})
SQLITE_MARKERS = ("locked", "busy")

_thread_local = threading.local()
_print_lock = threading.Lock()


def log_line(logfile_lock: threading.Lock, path: str | None, text: str) -> None:
    if not path:
        return
    with logfile_lock:
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(text + "\n")


USE_PROXY = False


def thread_session() -> requests.Session:
    session = getattr(_thread_local, "session", None)
    if session is None:
        session = requests.Session()
        session.trust_env = USE_PROXY   # 默认绕过系统代理（等价 NO_PROXY）
        _thread_local.session = session
    return session


class Outage:
    """网络层连续失败追踪：任何 HTTP 响应（含 4xx/5xx）都算「服务可达」并清零。"""

    def __init__(self, limit: int) -> None:
        self._lock = threading.Lock()
        self.limit = limit
        self.consecutive = 0
        self.total = 0
        self.first_at = None      # 首次网络异常距压测开始的秒数
        self.first_error = None
        self.tripped_at = None    # 触发提前终止的时点（秒）
        self.stop = threading.Event()

    def record(self, neterr: bool, t0: float, error: str | None = None) -> None:
        with self._lock:
            if not neterr:
                self.consecutive = 0
                return
            self.total += 1
            self.consecutive += 1
            if self.first_at is None:
                self.first_at = time.perf_counter() - t0
                self.first_error = error
            if self.limit > 0 and self.consecutive >= self.limit and not self.stop.is_set():
                self.tripped_at = time.perf_counter() - t0
                self.stop.set()


UNREACHABLE_HINT = ("请确认：1) 服务是否已启动（端口是否正确）；"
                    "2) 若设置了 HTTP 代理，请 export NO_PROXY=127.0.0.1,localhost 后重试。")


class Budget:
    """用户池 + 次数预算，所有变更在单锁内完成。"""

    def __init__(self, users: int, attempts: int) -> None:
        self._lock = threading.Lock()
        self.users_initial = users
        self.users_left = users
        self.in_flight = 0
        self.attempts_initial = attempts
        self.attempts_left = attempts
        self.attempts_used = 0

    def start_iteration(self) -> bool:
        with self._lock:
            if self.users_left - self.in_flight <= 0 or self.attempts_left <= 0:
                return False
            self.attempts_left -= 1
            self.attempts_used += 1
            self.in_flight += 1
            return True

    def reserve_lock_attempt(self) -> bool:
        with self._lock:
            if self.attempts_left <= 0:
                return False
            self.attempts_left -= 1
            self.attempts_used += 1
            return True

    def finish_iteration(self, succeeded: bool) -> int:
        with self._lock:
            self.in_flight -= 1
            if succeeded:
                self.users_left -= 1
            return self.users_left

    def target_index(self, counter: list[int]) -> int:
        with self._lock:
            index = counter[0]
            counter[0] += 1
            return index


def get_json(url: str, timeout: float):
    """GET 一次，返回 (status|None, json|None, error_text|None, elapsed)。"""
    started = time.perf_counter()
    try:
        resp = thread_session().get(url, timeout=timeout)
    except requests.exceptions.RequestException as exc:
        return None, None, f"{type(exc).__name__}: {exc}", time.perf_counter() - started
    elapsed = time.perf_counter() - started
    if resp.status_code == 502:
        return None, None, "HTTP 502（视为服务端不可达）", elapsed
    try:
        body = resp.json()
    except ValueError:
        body = None
    return resp.status_code, body, None, elapsed


def post_lock(url: str, number: str, timeout: float):
    """POST 抢座，返回 (status|None, result|None, body_snippet, error_text, elapsed)。"""
    started = time.perf_counter()
    try:
        resp = thread_session().post(url, json={"number": number}, timeout=timeout)
    except requests.exceptions.RequestException as exc:
        return None, None, None, f"{type(exc).__name__}: {exc}", time.perf_counter() - started
    elapsed = time.perf_counter() - started
    if resp.status_code == 502:
        return None, None, None, "HTTP 502（视为服务端不可达）", elapsed
    result = None
    snippet = None
    try:
        body = resp.json()
    except ValueError:
        body = None
    if isinstance(body, dict) and isinstance(body.get("result"), str):
        result = body["result"]
        if resp.status_code not in EXPECTED_STATUSES:
            snippet = str(body)[:200]
    elif resp.status_code not in EXPECTED_STATUSES:
        snippet = resp.text[:200]
    return resp.status_code, result, snippet, None, elapsed


def split_seats(seats: list):
    available, occupied, zero_count, negative = [], [], 0, 0
    negative_numbers = []
    for seat in seats:
        status = seat.get("status")
        number = seat.get("number")
        if not isinstance(status, int) or not isinstance(number, str):
            continue
        if status >= 1:
            available.append(number)
        else:
            occupied.append(number)
            if status == 0:
                zero_count += 1
            else:
                negative += 1
                negative_numbers.append((number, status))
    return available, occupied, zero_count, negative, negative_numbers


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="模拟学生并发浏览/抢座压测")
    parser.add_argument("--base-url", default="http://127.0.0.1:19001")
    parser.add_argument("--users", type=int, default=300, help="虚拟学生数（默认 %(default)s）")
    parser.add_argument("--workers", type=int, default=30, help="并发线程数（默认 %(default)s）")
    parser.add_argument("--attempts", type=int, default=20000,
                        help="总次数预算：list 与 lock 各扣 1（默认 %(default)s）")
    parser.add_argument("--timeout", type=float, default=10.0)
    parser.add_argument("--max-consecutive-neterr", type=int, default=50,
                        help="连续多少次请求全部网络失败即判定服务不可达并提前收尾（默认 %(default)s，0=不限）")
    parser.add_argument("--use-proxy", action="store_true",
                        help="使用系统代理环境变量（默认绕过代理直连目标）")
    parser.add_argument("--delay-ms", type=int, default=0,
                        help="list 之后、lock 之前的延迟，放大 check-then-act 窗口以复现超卖："
                             "n>0 固定 n 毫秒；n<0 每次随机 [0,|n|] 毫秒；0 不延迟（默认）")
    parser.add_argument("--log", default=None, help="客户端错误/汇总日志文件路径")
    args = parser.parse_args(argv)
    delay_ms = args.delay_ms
    if delay_ms > 0:
        delay_desc = f" delay_ms={delay_ms}"
    elif delay_ms < 0:
        delay_desc = f" delay_ms=随机0~{-delay_ms}ms"
    else:
        delay_desc = ""

    global USE_PROXY
    USE_PROXY = args.use_proxy
    base = args.base_url.rstrip("/")
    list_url = base + LIST_PATH
    lock_url = base + LOCK_PATH

    logfile_lock = threading.Lock()
    if args.log:
        with open(args.log, "w", encoding="utf-8") as fh:
            fh.write(f"# client stress log | target={base} users={args.users} "
                     f"workers={args.workers} attempts={args.attempts}\n")

    # ---- 开头快照 ----------------------------------------------------------
    status, seats, err, elapsed = get_json(list_url, args.timeout)
    if status != 200 or not isinstance(seats, list):
        reason = err or f"HTTP {status}"
        print(f"[错误] 开头 list 快照失败: {reason}")
        if status is None:
            print("[服务端不可达] 无法连接服务端（压测未开始，发生时点 t=0s）。" + UNREACHABLE_HINT)
        else:
            print(f"[错误] 服务端返回异常响应（HTTP {status}），无法取得座位快照，请检查服务状态。")
        print("\n================ 压测报告 ================")
        print("lock 请求     : 0 次（未开始）")
        print(f"网络异常      : {1 if status is None else 0}（服务端不可达/崩溃，发生于开头快照阶段 t=0s）")
        log_line(logfile_lock, args.log, f"SERVER_UNREACHABLE phase=snapshot error={reason!r}")
        log_line(logfile_lock, args.log, "SUMMARY aborted=snapshot_failed success=0 unexpected=0")
        print("结果: 开头快照失败，退出码 1")
        return 1
    _a, _o, zero_before, neg_before, _nn = split_seats(seats)
    print(f"[快照] 座位总数 {len(seats)}，status=0 有 {zero_before} 个，"
          f"status<0 有 {neg_before} 个")

    budget = Budget(users=args.users, attempts=args.attempts)
    target_counter = [0]
    print(f"[压测] base={base} users={args.users} workers={args.workers} "
          f"attempts={args.attempts}" + delay_desc)

    outage = Outage(args.max_consecutive_neterr)
    t0 = time.perf_counter()
    outcomes = []          # lock 结果: dict
    list_failures = []     # list 轮询失败
    counters = Counter()

    def worker(worker_id: int) -> None:
        while not outage.stop.is_set() and budget.start_iteration():
          try:
            st, seats, err, el = get_json(list_url, args.timeout)
            outage.record(st is None, t0, err)
            if st is None:
                with _print_lock:
                    counters["list_neterr"] += 1
            if st != 200 or not isinstance(seats, list):
                with _print_lock:
                    list_failures.append({"status": st, "error": err})
                    counters["list_fail"] += 1
                budget.finish_iteration(succeeded=False)
                continue
            available, occupied, _z, _n, _nn = split_seats(seats)
            if not available:
                budget.finish_iteration(succeeded=False)
                continue
            index = budget.target_index(target_counter)
            number = available[index % len(available)]
            if not budget.reserve_lock_attempt():
                budget.finish_iteration(succeeded=False)
                break
            if delay_ms > 0:
                time.sleep(delay_ms / 1000.0)   # list→lock 之间人为拉长 check-then-act 窗口
            elif delay_ms < 0:
                time.sleep(random.uniform(0, -delay_ms) / 1000.0)  # 每次独立随机
            st, result, snippet, err, el = post_lock(lock_url, number, args.timeout)
            outage.record(st is None, t0, err)
            succeeded = st == 200 and result == "success"
            rec = {"number": number, "status": st, "result": result,
                   "snippet": snippet, "error": err, "elapsed": el}
            with _print_lock:
                outcomes.append(rec)
                if succeeded:
                    counters["success"] += 1
                elif st == 200 and result == "conflict":
                    counters["conflict200"] += 1
                elif st == 409:
                    counters["409"] += 1
                elif st == 404:
                    counters["404"] += 1
                elif st is not None and st >= 500:
                    counters["5xx"] += 1
                elif st is None:
                    counters["neterr"] += 1
                else:
                    counters["other"] += 1
            budget.finish_iteration(succeeded=succeeded)
          except Exception as exc:  # 兜底：线程内任何意外都不应让压测崩掉
            with _print_lock:
                counters["worker_exc"] += 1
                list_failures.append({"status": None, "error": f"worker异常 {type(exc).__name__}: {exc}"})
            budget.finish_iteration(succeeded=False)

    wall_started = time.perf_counter()
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        futures = [pool.submit(worker, i) for i in range(args.workers)]
        for f in futures:
            f.result()
    wall = time.perf_counter() - wall_started

    # ---- 汇总报告 ----------------------------------------------------------
    total = len(outcomes)
    durations = sorted(o["elapsed"] for o in outcomes)
    print("\n================ 压测报告 ================")
    print(f"用户池        : 初值 {budget.users_initial}，剩余 {budget.users_left}"
          f"（抢座成功退出 {counters['success']} 人）")
    print(f"次数预算      : 消耗 {budget.attempts_used} / {budget.attempts_initial}")
    print(f"lock 请求     : {total} 次，总耗时 {wall:.2f}s")
    if durations:
        print(f"lock 用时(秒) : 平均 {statistics.mean(durations):.4f} / "
              f"最大 {durations[-1]:.4f}")
    print(f"结果分布      : success={counters['success']} conflict(200)={counters['conflict200']} "
          f"409={counters['409']} 404={counters['404']} 5xx={counters['5xx']} "
          f"网络异常={counters['neterr']} 其他={counters['other']}")
    print(f"list 轮询失败 : {counters['list_fail']} 次"
          f"（其中网络异常 {counters['list_neterr']} 次）")
    total_neterr = counters["neterr"] + counters["list_neterr"]
    print(f"网络异常合计  : {total_neterr} 次（lock {counters['neterr']} + list {counters['list_neterr']}）")
    if counters["worker_exc"]:
        print(f"线程内意外异常: {counters['worker_exc']} 次")
    if outage.total:
        print(f"[服务端不可达/崩溃] 首次网络异常发生于压测开始后 {outage.first_at:.2f}s "
              f"（{outage.first_error}）")
        if outage.tripped_at is not None:
            print(f"[服务端不可达/崩溃] 连续 {outage.limit} 次请求网络失败，"
                  f"于 {outage.tripped_at:.2f}s 提前终止压测。" + UNREACHABLE_HINT)
        log_line(logfile_lock, args.log,
                 f"SERVER_UNREACHABLE first_at={outage.first_at:.2f}s total={outage.total} "
                 f"aborted_at={outage.tripped_at} error={outage.first_error!r}")

    unexpected = [o for o in outcomes
                  if o["status"] not in EXPECTED_STATUSES or o["status"] is None]
    sqlite_like = [o for o in unexpected
                   if (o["status"] == 500)
                   or (o["snippet"] and any(m in o["snippet"].lower() for m in SQLITE_MARKERS))
                   or (o["error"] and any(m in o["error"].lower() for m in SQLITE_MARKERS))]
    print(f"预期外错误    : {len(unexpected)} 条（其中疑似 sqlite 锁冲突 {len(sqlite_like)} 条）")

    # 逐条写入日志文件
    if args.log:
        for o in unexpected:
            line = (f"UNEXPECTED lock number={o['number']} http={o['status']} "
                    f"result={o['result']} body={o['snippet']!r} error={o['error']!r}")
            log_line(logfile_lock, args.log, line)
        for lf in list_failures[:200]:
            log_line(logfile_lock, args.log,
                     f"LIST_FAIL http={lf['status']} error={lf['error']!r}")
        for o in outcomes:
            if o["status"] == 200 and o["result"] == "success":
                log_line(logfile_lock, args.log, f"SUCCESS lock number={o['number']}")

    if sqlite_like[:5]:
        print("  示例:")
        for o in sqlite_like[:5]:
            print(f"  HTTP {o['status']} number={o['number']} body={o['snippet']!r} err={o['error']}")

    # ---- 运行后核对 --------------------------------------------------------
    st, seats_after, err, _el = get_json(list_url, args.timeout)
    print("---------------- 运行后核对（重新 GET list） ----------------")
    if not isinstance(seats_after, list):
        print(f"[复核] list 失败: {err or f'HTTP {st}'}（服务端不可达/崩溃？无法做一致性核对）")
        log_line(logfile_lock, args.log,
                 f"SUMMARY success={counters['success']} verify_failed=1 unexpected={len(unexpected)} "
                 f"neterr={total_neterr}")
        print("结果: 复核失败，退出码 1")
        return 1
    available_after, _occ, zero_after, neg_after, neg_numbers = split_seats(seats_after)
    critical = False
    if neg_after:
        critical = True
        print(f"[CRITICAL] 检测到 {neg_after} 个 status<0 的座位 —— 超卖/并发错误！示例:")
        for number, status in neg_numbers[:20]:
            print(f"  number={number} status={status}")
        if args.log:
            for number, status in neg_numbers:
                log_line(logfile_lock, args.log,
                         f"CRITICAL oversell number={number} status={status}")
    became_zero = zero_after - zero_before
    print(f"[复核] status=0: {zero_before} → {zero_after}（本次新占 {became_zero}）；"
          f"剩余可抢 {len(available_after)} 个")
    consistent = became_zero == counters["success"]
    print(f"[复核] 一致性: success 响应 {counters['success']} vs 本次变 0 座位 {became_zero} "
          f"→ {'一致' if consistent else '不一致 ⚠'}")

    summary = (f"SUMMARY success={counters['success']} became_zero={became_zero} "
               f"negative={neg_after} unexpected={len(unexpected)} "
               f"sqlite_like={len(sqlite_like)} list_fail={counters['list_fail']}")
    log_line(logfile_lock, args.log, summary)

    if critical or unexpected or consistent is False or outage.total or counters["worker_exc"]:
        print("结果: 存在异常（详见上方与日志文件），退出码 1")
        return 1
    print("结果: 全部符合预期，退出码 0")
    return 0


if __name__ == "__main__":
    sys.exit(main())
