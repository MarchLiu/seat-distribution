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


def thread_session() -> requests.Session:
    session = getattr(_thread_local, "session", None)
    if session is None:
        session = requests.Session()
        _thread_local.session = session
    return session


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
    parser.add_argument("--log", default=None, help="客户端错误/汇总日志文件路径")
    args = parser.parse_args(argv)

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
        print(f"[错误] 开头 list 快照失败: {err or f'HTTP {status}'}")
        return 1
    _a, _o, zero_before, neg_before, _nn = split_seats(seats)
    print(f"[快照] 座位总数 {len(seats)}，status=0 有 {zero_before} 个，"
          f"status<0 有 {neg_before} 个")

    budget = Budget(users=args.users, attempts=args.attempts)
    target_counter = [0]
    print(f"[压测] base={base} users={args.users} workers={args.workers} "
          f"attempts={args.attempts}")

    outcomes = []          # lock 结果: dict
    list_failures = []     # list 轮询失败
    counters = Counter()

    def worker(worker_id: int) -> None:
        while budget.start_iteration():
            st, seats, err, el = get_json(list_url, args.timeout)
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
            st, result, snippet, err, el = post_lock(lock_url, number, args.timeout)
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
    print(f"list 轮询失败 : {counters['list_fail']} 次")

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
        print(f"[复核] list 失败: {err or f'HTTP {st}'}")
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

    if critical or unexpected or consistent is False:
        print("结果: 存在异常（详见上方与日志文件），退出码 1")
        return 1
    print("结果: 全部符合预期，退出码 0")
    return 0


if __name__ == "__main__":
    sys.exit(main())
