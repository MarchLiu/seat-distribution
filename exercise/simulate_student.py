#!/usr/bin/env python3
"""模拟学生抢座（多进程 × asyncio + aiohttp + orjson；不限定总并发，尽快跑完）。

每个用户一个协程。list 模式（默认）：GET status -> GET list?free=1 -> 有空座则 sleep --delay-ms
-> 随机选一个空闲座位 -> POST lock(带 user)；成功即退出，409 重新取 list 重试（选座随机，只剩一个座位时选它）。
bitmap 模式：不下载清单，每轮 sleep --delay-ms -> POST /api/v1/lock_random；服务端在空闲位图里
随机选座并原子标记，一步返回座位号。409 exhausted 时查 /api/v1/stats：free=0 才整体退出，free>0 继续重试。
无空闲座位则该用户放弃并触发整体退出（各进程通过共享标志同步）。
用户被均分到 --procs 个进程（默认=CPU 核数），避免单进程 Python 成为瓶颈。
每完成 10% 用户输出一次进度；结束输出总统计并核对超卖。

用法: uv run exercise/simulate_student.py --base-url http://127.0.0.1:19100 --users 200 [--procs 8] [--mode bitmap]
退出码: 0 无超卖且无错误；1 存在超卖/不一致/错误。
"""
import argparse
import asyncio
import builtins
import multiprocessing as mp
import os
import random
import sys
import time
from collections import Counter
from datetime import datetime

try:
    import aiohttp
    import orjson
except ImportError:  # pragma: no cover
    print("[错误] 缺少依赖 aiohttp/orjson：uv add aiohttp orjson 或使用项目 uv 环境")
    sys.exit(2)

LIST_PATH = "/api/v1/list?free=1"
LOCK_PATH = "/api/v1/lock"
LOCK_RANDOM_PATH = "/api/v1/lock_random"
STATS_PATH = "/api/v1/stats"
STATUS_PATH = "/status"
TIMEOUT = 10.0
LOCK_NO_SEATS = None  # 占位，共享标志在 worker 内通过 mp.Value 传入


def print(*args, **kw):  # 所有输出行最左边加 datetime
    text = " ".join(str(x) for x in args)
    lead = "\n" if text.startswith("\n") else ""
    builtins.print(f"{lead}{datetime.now():%Y-%m-%d %H:%M:%S.%f}"[:len(lead) + 23] + " " + text.lstrip("\n"), **kw)


async def run_users(a, user_ids, no_seats, done_cnt, got_cnt):
    """跑一批用户，返回 (统计Counter, 错误明细Counter, [(user, number)])。"""
    st, errs, successes = Counter(), Counter(), []
    delay = a.delay_ms / 1000.0
    sem = asyncio.Semaphore(a.concurrency)
    conn = aiohttp.TCPConnector(limit=0, ttl_dns_cache=300, keepalive_timeout=30)
    timeout = aiohttp.ClientTimeout(total=TIMEOUT)
    base = a.base_url.rstrip("/")

    async with aiohttp.ClientSession(connector=conn, timeout=timeout) as s:
        async def user(i):
            name = f"user{i}"
            got = False
            part_miss = 0  # bitmap/lcg 分区售罄连续落空计数
            try:
                while not no_seats.value:
                    try:
                        if a.mode == "bitmap":
                            # 服务端选座：客户端不下载清单；每轮只有 delay + lock_random。
                            if delay > 0:
                                await asyncio.sleep(delay)
                            async with s.post(base + LOCK_RANDOM_PATH, data=orjson.dumps({"user": name}),
                                              headers={"Content-Type": "application/json"}) as r:
                                body = await r.read()
                                st["lock"] += 1
                                st[f"lock_{r.status}"] += 1
                                payload = orjson.loads(body)
                                if r.status == 200 and payload.get("result") == "success":
                                    successes.append((name, payload.get("number", "")))
                                    got = True
                                    break
                                if r.status == 409:
                                    if b"exhausted" in body:
                                        # lcg 分区变体里 exhausted 可能只是本分区售罄；查全局计数判定终止态。
                                        async with s.get(base + STATS_PATH) as sr:
                                            stats_body = await sr.read()
                                            if sr.status == 200 and orjson.loads(stats_body).get("free", 0) <= 0:
                                                no_seats.value = 1
                                                break
                                        part_miss += 1
                                        if part_miss > 64:
                                            st["error"] += 1
                                            errs["分区抽签连续落空超上限，放弃（全局余票已接近零）"] += 1
                                            break
                                    continue
                                st["error"] += 1
                                errs[f"POST lock_random HTTP {r.status}"] += 1
                                continue
                        async with s.get(base + STATUS_PATH) as r:
                            await r.read()
                            st["status"] += 1
                            if r.status != 200:
                                st["error"] += 1; errs[f"GET status HTTP {r.status}"] += 1
                                continue
                        async with s.get(base + LIST_PATH) as r:
                            body = await r.read()
                            st["list"] += 1
                            if r.status != 200:
                                st["error"] += 1; errs[f"GET list HTTP {r.status}"] += 1
                                continue
                        free = [x["number"] for x in orjson.loads(body) if x["status"] >= 1]
                        if not free:
                            no_seats.value = 1
                            break
                        if delay > 0:
                            await asyncio.sleep(delay)
                        num = free[0] if len(free) == 1 else random.choice(free)
                        async with s.post(base + LOCK_PATH, data=orjson.dumps({"number": num, "user": name}),
                                          headers={"Content-Type": "application/json"}) as r:
                            body = await r.read()
                            st["lock"] += 1
                            st[f"lock_{r.status}"] += 1
                            if r.status == 200 and orjson.loads(body).get("result") == "success":
                                successes.append((name, num))
                                got = True
                                break
                            if r.status != 409:
                                st["error"] += 1; errs[f"POST lock HTTP {r.status}"] += 1
                    except (aiohttp.ClientError, asyncio.TimeoutError, ValueError) as e:
                        st["error"] += 1
                        errs[f"{type(e).__name__}: {str(e)[:60] or '(无消息；Timeout=超时，ServerDisconnected 等=连接被断开)'}"] += 1
                        await asyncio.sleep(0.05)
            finally:
                with done_cnt.get_lock():
                    done_cnt.value += 1
                if got:
                    with got_cnt.get_lock():
                        got_cnt.value += 1

        async def guarded(i):
            async with sem:
                await user(i)
        try:
            await asyncio.gather(*(guarded(i) for i in user_ids))
        except asyncio.CancelledError:
            pass
    return st, errs, successes


def worker(a, user_ids, no_seats, done_cnt, got_cnt, q):
    try:
        res = asyncio.run(run_users(a, user_ids, no_seats, done_cnt, got_cnt))
    except KeyboardInterrupt:
        res = (Counter(), Counter(), [])
    q.put(res)


def main(a):
    import urllib.request
    base = a.base_url.rstrip("/")
    if a.mode == "bitmap":
        try:
            with urllib.request.urlopen(base + STATS_PATH, timeout=TIMEOUT) as r:
                stats = orjson.loads(r.read())
        except Exception as e:
            print(f"[错误] 无法连接服务: {e}")
            return 1
        seats_total = stats.get("total", 0)
        free0 = stats.get("free", 0)
        if seats_total == 0:
            print("[错误] /api/v1/stats 返回 total=0，服务端可能不是 bitmap 变体")
            return 1
        mode_note = " mode=bitmap（服务端选座）"
    else:
        try:
            with urllib.request.urlopen(base + "/api/v1/list", timeout=TIMEOUT) as r:
                seats = orjson.loads(r.read())
        except Exception as e:
            print(f"[错误] 无法连接服务: {e}")
            return 1
        seats_total = len(seats)
        free0 = sum(x["status"] >= 1 for x in seats)
        mode_note = ""
    print(f"[开始] users={a.users} 座位={seats_total} 空闲={free0} "
          f"delay_ms={a.delay_ms} 进程数={a.procs} 每进程并发上限={a.concurrency}{mode_note}", flush=True)

    ctx = mp.get_context("fork")
    no_seats, done_cnt, got_cnt = ctx.Value("i", 0), ctx.Value("i", 0), ctx.Value("i", 0)
    q = ctx.Queue()
    chunks = [list(range(i, a.users, a.procs)) for i in range(a.procs)]
    t0 = time.perf_counter()
    ps = [ctx.Process(target=worker, args=(a, c, no_seats, done_cnt, got_cnt, q)) for c in chunks if c]
    for p in ps:
        p.start()

    step, next_mark, results = max(1, a.users // 10), max(1, a.users // 10), []
    try:
        while len(results) < len(ps):
            time.sleep(0.2)
            while done_cnt.value >= next_mark and next_mark <= a.users:
                el = time.perf_counter() - t0
                print(f"[进度 {next_mark * 100 // a.users:3d}%] 用时 {el:.2f}s 完成 {done_cnt.value} "
                      f"未完成 {a.users - done_cnt.value}", flush=True)
                next_mark += step
            while not q.empty():
                results.append(q.get())
    except KeyboardInterrupt:
        print("\n[中断] Ctrl+C，汇总已收集的数据……")
        no_seats.value = 1
        while len(results) < len(ps):
            results.append(q.get())
    for p in ps:
        p.join()
    wall = time.perf_counter() - t0

    st, errs, successes = Counter(), Counter(), []
    for s_, e_, ok in results:
        st.update(s_); errs.update(e_); successes += ok
    if a.mode == "bitmap":
        try:
            with urllib.request.urlopen(base + STATS_PATH, timeout=TIMEOUT) as r:
                stats = orjson.loads(r.read())
        except Exception:
            stats = {}
        final_total = stats.get("total", seats_total)
        occupied = stats.get("taken", 0)
        neg = []
        final_source = "服务端 stats"
    else:
        try:
            with urllib.request.urlopen(base + "/api/v1/list", timeout=TIMEOUT) as r:
                final = orjson.loads(r.read())
        except Exception:
            final = []
        final_total = len(final)
        neg = [x["number"] for x in final if x["status"] < 0]
        occupied = sum(x["status"] < 1 for x in final)
        final_source = "服务端 list，最迟 1s 延迟的 cache"

    by_seat = Counter(n for _, n in successes)
    oversold = {n: c for n, c in by_seat.items() if c > 1}
    reqs = st["status"] + st["list"] + st["lock"]
    print("\n================ 总统计 ================")
    print(f"总用时 {wall:.2f}s；座位占用 {occupied}/{final_total}（{final_source}），"
          f"成功响应 {len(successes)} 个")
    print(f"用户抢到座位 {got_cnt.value}/{a.users}；{'所有用户都抢到' if got_cnt.value == a.users else '部分用户未抢到（座位不足）'}"
          f"{'；座位已被抢光后退出' if no_seats.value else ''}")
    print(f"系统 qps(全部请求) {reqs / wall:.1f}（{reqs} 次）；tps(成功 lock 写事务) {len(successes) / wall:.1f}；"
          f"lock 请求 {st['lock']}（200={st['lock_200']} 409={st['lock_409']}）")
    print(f"错误数 {st['error']}（409 冲突按约定不计入）")
    for k, v in errs.most_common():
        print(f"    {v:6d} × {k}")
    bad = bool(oversold or neg)
    print(f"超卖核对：同一座位被多个用户成功锁定 {len(oversold)} 个{(' ' + str(oversold)) if oversold else ''}；"
          f"服务端 status<0 座位 {len(neg)} 个 → {'⚠ 超卖' if bad else '无超卖'}")
    return 1 if bad or st["error"] else 0


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--base-url", default="http://127.0.0.1:19100")
    p.add_argument("--users", type=int, default=300)
    p.add_argument("--delay-ms", type=int, default=100,
                   help="list→lock 之间的固定延迟毫秒（默认 %(default)s，作业要求 100ms）")
    p.add_argument("--procs", type=int, default=min(8, os.cpu_count() or 1),
                   help="客户端进程数（默认 %(default)s）；用户被均分到各进程")
    p.add_argument("--concurrency", type=int, default=300,
                   help="每个进程同时在跑的用户数上限（默认 %(default)s）")
    p.add_argument("--mode", choices=["list", "bitmap"], default="list",
                   help="list=原版流程(status→list→lock)；bitmap=服务端选座流程(POST /api/v1/lock_random)")
    sys.exit(main(p.parse_args()))
