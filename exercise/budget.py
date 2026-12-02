#!/usr/bin/env python3
"""座位分配"用户数:座位数=10:9"预算计算器。纯标准库；输出来源均为【公式模型/模拟】，不是实测。
用法: python3 budget.py <U> [--minutes 5] [--mode list|bitmap|incremental] [--trials N] [--seed S] [--json]
      python3 budget.py --all [--seed 42]      八档对比表
      python3 budget.py --bitmap               bitmap 尺寸参考表（通用度量）
      python3 budget.py --selftest
模型（依据 client-go/main.go 与 openresty/conf/nginx.conf）:
  每个尝试 = GET /status -> GET /api/v1/list?free=1 -> (delay_ms) -> POST /api/v1/lock；200 结束；409 则整轮重试；
  list 为空(座位抢光) -> 用户退出(只花 status+list 两次请求)。S=int(0.9U)；约 U-S 个用户抢不到。
  并发批模型: 同一时刻 m=min(并发上限, 在跑用户数) 个用户看到同一份空闲清单，各自随机选一个空闲座；
  m 个人落在 f 个空闲座上，不同座位数 D=成功数，m-D 个得 409 并进入下一批。f 变小 -> 碰撞升高 -> 重试变多(尾部效应)。
  U<=1e5 做 Monte Carlo(逐批真随机抽样)；更大档位用期望递推(D=f(1-(1-1/f)^m))给均值，
  波动范围按 U=1e5 蒙特卡洛得到的相对标准差 ×sqrt(1e5/U) 外推(近似，已在输出标注)。
"""
import argparse, json, math, random, sys

HDR_REQ, HDR_RESP = 200, 150      # 假设的 HTTP 头常量(字节)
STATUS_BODY = 1119                # exercise/openresty/status.html 实测大小
LOCK_REQ_BODY = 45                # {"number":"0001","user":"user12345"} 量级
LOCK_RESP_BODY = 50               # {"number":"0001","result":"success","code":0}
LUAJIT_STR_MAX = 2**31 - 1        # LuaJIT 字符串长度上限(~2GB，LuaJIT 源码 LJ_MAX_STR / 内存分配限制)
# 实测点(仅作对照，不参与校准)
MEASURED = {270000: "实测 U=30000,并发2000: qps≈695~747,tps≈228~245(gzip关/开)", 900000: "实测 U=10000,并发500: qps≈265,tps≈88"}
DB_BYTES_PER_ROW = 5320704 / 270000   # 实测: 270000 座空库+4万锁定时 db 文件 5.32MB(openresty-sqlite-bitmap)

def seats(U): return int(0.9 * U)
def width(i): return max(4, len(str(i)))          # string.format("%04d", i): 号宽随 i 变化(i<10000 补零到4位，之后即 i 的位数)
def item_bytes(i, S=None): return 6 + len(str(i)) + 11 + width(i) + 11 + 1 + 1   # {"id":i,"number":"NNNN","status":s}
def list_bytes(S, free_only_n=None):
    """list 字节: free_only_n=None -> 全量(all)；否则 free=1 且空闲 free_only_n 个(取座号 1..n 近似位宽累加)。"""
    n = S if free_only_n is None else free_only_n
    if n <= 0: return 2
    tot, d = 0, 1
    while 10**(d-1) <= n:
        lo, hi = 10**(d-1), min(n, 10**d - 1)
        cnt = hi - lo + 1
        tot += cnt * (6 + d + 11 + max(4, d) + 11 + 1 + 1)
        d += 1
    return tot + (n - 1) + 2          # 逗号 + 方括号

def simulate(U, conc, rng=None):
    """返回 dict: attempts(三请求完整尝试数), ok, c409, exit_users, list_bytes_sum"""
    S = seats(U); f = S; a = U
    attempts = c409 = 0; lsum = 0.0
    avg_free_item = lambda f: (list_bytes(S, f) - 2) / max(f, 1) if f > 0 else 0
    # 为避免大 U 每批重算 list_bytes，按 f 的近似线性：item≈每座平均字节(取 f 处)
    while f > 0 and a > 0:
        m = min(conc, a)
        if rng is not None:
            D = len({rng.randrange(f) for _ in range(m)})
        else:
            D = f * (1 - (1 - 1 / f) ** m) if f > 1 else 1
            D = min(D, f, m)
        attempts += m; c409 += m - D
        lsum += m * (2 + f * avg_free_item(f) + max(f - 1, 0))
        f -= D; a -= D
    # f==0: 剩余 a 个用户各 status+list(空) 后退出
    return dict(S=S, attempts=attempts, ok=S - f, c409=c409, exit_users=a, list_bytes_sum=lsum)

def run(U, conc=2000, trials=20, seed=42, minutes=5.0, mode="list", latency_ms=20.0, delay_ms=100, delta_frac=None):
    S = seats(U)
    rng = random.Random(seed)
    if U <= 100000:
        rs = [simulate(U, conc, rng) for _ in range(trials)]; method = f"Monte Carlo {trials} 次(seed={seed})"
    else:
        base = simulate(U, conc); m = {k: float(v) for k, v in base.items()}
        k = 10 if U >= 10**7 else trials
        ref = [simulate(100000, conc, rng) for _ in range(min(k, 10))]
        rel = lambda key: (statistics_std([r[key] for r in ref]) / (statistics_mean([r[key] for r in ref]) or 1)) * math.sqrt(1e5 / U)
        rs = [m]; method = "期望递推(均值)；波动=U=1e5 MC 相对σ×sqrt(1e5/U) 外推(近似)"
        spread = {key: rel(key) for key in ("attempts", "c409", "list_bytes_sum")}
    def stats(key):
        vals = sorted(r[key] for r in rs)
        if len(rs) == 1:
            mu = vals[0]; sd = mu * spread[key]; return mu, sd, mu - 1.645 * sd, mu + 1.645 * sd
        mu = statistics_mean(vals); sd = statistics_std(vals)
        return mu, sd, vals[int(0.05 * (len(vals) - 1))], vals[int(math.ceil(0.95 * (len(vals) - 1)))]
    att = stats("attempts"); c409 = stats("c409"); lb = stats("list_bytes_sum")
    ex = statistics_mean([r["exit_users"] for r in rs])
    out = dict(U=U, S=S, success_users=S, fail_users=U - S, number_width=width(S), method=method, mode=mode,
               list_item_bytes_max=item_bytes(S, S), status_resp_body=STATUS_BODY, list_all_bytes=list_bytes(S),
               list_free_start=list_bytes(S, S), list_free_end=2, list_free_avg_approx=(list_bytes(S, S) + 2) / 2)
    req_status = att[0] + ex; req_lock = att[0]
    send_status = req_status * (HDR_REQ + 0); resp_status = req_status * (HDR_RESP + STATUS_BODY)
    send_lock = req_lock * (HDR_REQ + LOCK_REQ_BODY); resp_lock = req_lock * (HDR_RESP + LOCK_RESP_BODY)
    def mode_calc(j):   # j: 0 mean, 1 p5(低), 2 p95(高)  -> 返回 dict
        at = att[0] if j == 0 else att[2 + (j == 2)] if False else (att[2] if j == 1 else att[3])
        lbs = lb[0] if j == 0 else (lb[2] if j == 1 else lb[3])
        c4 = c409[0] if j == 0 else (c409[2] if j == 1 else c409[3])
        if mode == "list":
            reqs = 3 * at + 2 * ex
            lb_ = lbs + ex * (HDR_RESP + 2)
            recv = lb_ + at * (HDR_RESP) + at * (HDR_RESP + STATUS_BODY) + ex * (HDR_RESP + STATUS_BODY) + at * (HDR_RESP + LOCK_RESP_BODY)
            sent = (2 * at + 2 * ex) * HDR_REQ + at * (HDR_REQ + LOCK_REQ_BODY)
            lst, st_, lk = at + ex, at + ex, at
        elif mode == "bitmap":
            # lock_random: 无 status/list；每用户 1 次(约 S 成功，其余 1 次 exhausted 409)；服务端选座无碰撞重试
            reqs = U; recv = U * (HDR_RESP + LOCK_RESP_BODY); sent = U * (HDR_REQ + LOCK_REQ_BODY)
            lst = st_ = 0; lk = U; at = S; c4 = U - S
        else:   # incremental: 首次 list 全量(free=1)，重试时只拉增量 delta=上一批新增占座 ≈ min(conc,..)*item；
                # 近似: 全部 U 个首次 list 与 list 模式同量(U 个用户各拉一次全量)，重试 list 换成 delta
            first = U * (list_bytes(S, S) + list_bytes(S, 0)) / 2  # 首次全量按线性递减均值
            retries = max(at + ex - U, 0)
            dsz = (delta_frac * S if delta_frac else min(conc, S)) * (item_bytes(S, S) + 1)
            reqs = 3 * at + 2 * ex; recv = first + retries * dsz + at * (HDR_RESP * 3 + STATUS_BODY + LOCK_RESP_BODY)
            sent = reqs * HDR_REQ + at * LOCK_REQ_BODY; lst, st_, lk = at + ex, at + ex, at
        return dict(requests=reqs, status_calls=st_, list_calls=lst, lock_calls=lk, lock_409=c4, lock_200=S if mode != "bitmap" else S,
                    recv_bytes=recv, sent_bytes=sent)
    res = {k: mode_calc(j) for k, j in (("mean", 0), ("p5", 1), ("p95", 2))}
    T = minutes * 60
    perf = {}
    for k, v in res.items():
        tot = v["recv_bytes"] + v["sent_bytes"]
        perf[k] = dict(min_qps=v["requests"] / T, min_tps=S / T, min_MBps=tot / T / 1e6, min_Gbit=tot * 8 / T / 1e9)
    peak = res["mean"]["requests"] / U * U / (0.1 * T) if False else (3 * U) / (0.1 * T)
    out.update(res=res, perf=perf, peak_qps_first_round_in_10pct_window=peak,
               client_min_duration_s=res["mean"]["requests"] * latency_ms / 1000 / conc + (delay_ms / 1000) * (res["mean"]["lock_calls"] / U) ,
               client_bound_assumption=f"平均请求耗时 {latency_ms}ms, 并发上限 {conc}, delay_ms={delay_ms}",
               list_total_lower_bound=U * list_bytes(S, S) / 2, ex_users=ex,
               retry_factor_traffic={k: U * list_bytes(S, S) / 2 * k for k in (1, 2, 5)},
               bitmap_bytes=math.ceil(S / 8), sqlite_rows=S, db_bytes_est=S * DB_BYTES_PER_ROW,
               shared_dict_bitmap_bytes=math.ceil(S / 8),
               list_per_worker_cache_bytes=2 * list_bytes(S) if False else list_bytes(S) + list_bytes(S, S),
               gz_cache_bytes_est=(list_bytes(S) + list_bytes(S, S)) * (4381880 / 38478898),
               measured_ref=MEASURED.get(S), feasibility=feas(S, list_bytes(S, S)))
    return out

def statistics_mean(x): return sum(x) / len(x)
def statistics_std(x):
    m = statistics_mean(x); return math.sqrt(sum((v - m) ** 2 for v in x) / max(len(x) - 1, 1))

def human(n):
    n = float(n)
    for u in ("B", "KB", "MB", "GB", "TB", "PB", "EB", "ZB"):
        if abs(n) < 1000 or u == "ZB": return f"{n:.0f} B" if u == "B" else f"{n:.2f} {u}"
        n /= 1000

def feas(S, lfree):
    lall = list_bytes(S)
    if lall >= LUAJIT_STR_MAX: return "不可行(单次 list ≥ LuaJIT 2^31 字符串上限，且超单进程/单响应合理范围)→ bitmap 服务端选座/增量"
    if lall * 2 * 16 > 16e9 * 0.5: return "勉强/不推荐(16 worker 各缓存 all+free 超 16GB 的一半；单响应过大)→ bitmap 或增量"
    if lall > 30e6: return "可行但吃力(用 openresty-sqlite-bitmap+gzip；原版 16m shared dict 装不下)"
    if lall > 3e6: return "可行(openresty-sqlite-bitmap；原版 snap 16m 在 ~27 万座附近到顶)"
    return "可行(原版 openresty 即可)"

def table(seed):
    rows = []
    for U in (300, 3000, 30000, 300000, 1000000, 3000000, 30000000, 300000000):
        rows.append(run(U, seed=seed, trials=20 if U <= 30000 else 10))
    return rows

def print_all(seed, as_json=False):
    rows = table(seed)
    if as_json: print(json.dumps(rows, ensure_ascii=False, default=float, indent=1)); return
    print(f"来源：公式模型/模拟（seed={seed}，并发2000，delay 100ms，头开销 请求{HDR_REQ}B/响应{HDR_RESP}B），非实测。\n")
    h = ["U", "S", "位宽", "单座JSON(最大)B", "list all", "free起点", "free均值≈", "attempt总数(均值,P5~P95)", "409数(均值)", "总请求(均值)", "list总流量(均值)", "k=1/2/5 下界", "bitmap总流量", "db估", "共享位图", "实测对照"]
    print("| " + " | ".join(h) + " |"); print("|" + "---|" * len(h))
    for r in rows:
        m = r["res"]["mean"]; mb = run(r["U"], mode="bitmap", seed=seed, trials=2)["res"]["mean"]
        at = f'{r["res"]["mean"]["list_calls"]-r["ex_users"]:.0f} ({r["res"]["p5"]["list_calls"]-r["ex_users"]:.0f}~{r["res"]["p95"]["list_calls"]-r["ex_users"]:.0f})'
        k = "/".join(human(v) for v in r["retry_factor_traffic"].values())
        print("| " + " | ".join(map(str, [r["U"], r["S"], r["number_width"], r["list_item_bytes_max"], human(r["list_all_bytes"]), human(r["list_free_start"]), human(r["list_free_avg_approx"]),
              at, f'{m["lock_409"]:.0f}', f'{m["requests"]:.3g}', human(m["recv_bytes"]), k, human(mb["recv_bytes"] + mb["sent_bytes"]), human(r["db_bytes_est"]), human(r["shared_dict_bitmap_bytes"]), r["measured_ref"] or "推算"])) + " |")
    print("\n| U | 5分钟最小QPS(均值/P95) | 最小TPS | 最小带宽 MB/s (均值/P95) | Gbit/s(均值/P95) | 首轮突发峰值QPS(10%窗) | 客户端时长下界(s) | 可行性 |\n|---|---|---|---|---|---|---|---|")
    for r in rows:
        a, b = r["perf"]["mean"], r["perf"]["p95"]
        print(f'| {r["U"]} | {a["min_qps"]:.1f}/{b["min_qps"]:.1f} | {a["min_tps"]:.1f} | {a["min_MBps"]:.1f}/{b["min_MBps"]:.1f} | {a["min_Gbit"]:.3f}/{b["min_Gbit"]:.3f} | {r["peak_qps_first_round_in_10pct_window"]:.0f} | {r["client_min_duration_s"]:.0f} | {r["feasibility"]} |')
    print("\n| U | 倍数 | 总请求(均值) | list总流量(均值) | 流量倍数 | 单次list(all) |\n|---|---|---|---|---|---|")
    prev = None
    for r in rows:
        m = r["res"]["mean"]
        if prev: print(f'| {r["U"]} | ×{r["U"]/prev[0]:.0f} | {m["requests"]:.3g} | {human(m["recv_bytes"])} | ×{m["recv_bytes"]/prev[1]:.0f} | {human(r["list_all_bytes"])} |')
        else: print(f'| {r["U"]} | - | {m["requests"]:.3g} | {human(m["recv_bytes"])} | - | {human(r["list_all_bytes"])} |')
        prev = (r["U"], m["recv_bytes"])
    print(f"\n注: 3亿档 list all = {human(rows[-1]['list_all_bytes'])}，LuaJIT 字符串上限 2^31-1={human(LUAJIT_STR_MAX)}。流量倍数在 ×10 档间约 ×100 即 ∝U²(S 增大使 list 变大，且每用户拉一次)。")

KV_BYTES_PER_ROW = 132   # shared dict 每条 kv 实测 ~132B（openresty-bitmap-ttl 2700 万座压测：used_space 2.64MB/19963 条）
SEATS_DICT_CAP = 64 * 1024 * 1024   # openresty-bitmap 的 lua_shared_dict seats 64m 硬墙

def print_bitmap_table():
    """bitmap 尺寸参考表（任务B）：bitmap_bytes = ceil(S/8)，通用度量，不限于本仓库。
    同时列出同档位全量 JSON list 的对比，以及 bitmap 变体 seats dict 仲裁内存（任务C）。
    数字全部由本脚本计算，不手算。"""
    print("bitmap 尺寸参考表：bitmap_bytes = ceil(seats/8)，bit=1 空闲。通用度量——任何用 bitmap 表示布尔集合的方案都可直接查表。\n")
    print("| 用户数 U | 座位数 S=0.9U | bitmap 字节 ceil(S/8) | 换算(KiB/MiB) | 换算(KB/MB 十进制) | 同档全量 list JSON | bitmap/list |")
    print("|---|---|---|---|---|---|---|")
    rows = []
    for U in (300, 3000, 30000, 300000, 1000000, 3000000, 30000000, 300000000):
        S = seats(U); B = math.ceil(S / 8); lb = list_bytes(S)
        rows.append((U, S, B, lb))
        def kib(n):
            if n < 1024: return f"{n} B"
            if n < 1024 * 1024: return f"{n/1024:.1f} KiB"
            return f"{n/1024/1024:.2f} MiB"
        def kb(n):
            if n < 1000: return f"{n} B"
            if n < 1e6: return f"{n/1000:.1f} KB"
            return f"{n/1e6:.2f} MB"
        print(f"| {U:,} | {S:,} | {B:,} | {kib(B)} | {kb(B)} | {lb/1e9:.2f} GB" + (f"（{human(lb)}）" if lb < 1e9 else "") + f" | 1/{lb/B:.0f} |")
    print()
    u3, s3, b3, lb3 = rows[-1]
    print(f"注: 3 亿用户档（{s3:,} 座）bitmap 仅需 {b3:,} B = {b3/1e6:.2f} MB（十进制，约 33.8MB）/{b3/1024/1024:.2f} MiB，"
          f"同档全量 list JSON 为 {lb3/1e9:.2f} GB——相差约 {lb3/b3:.0f} 倍（约 400 倍）。")
    print("来源: budget.py print_bitmap_table() 公式计算（bitmap=ceil(S/8)，list 公式经 selftest 与实测 900000 座字节数验证一致）。")

    # 任务C：openresty-bitmap 的 seats dict 仲裁内存硬墙（全占满口径：每座位一条永久 kv）
    print("\nopenresty-bitmap seats dict 仲裁内存墙（kv_bytes = S × 132B/条，132B 为 2700 万座实测单条开销；全占满口径）：\n")
    print("| 用户数 U | 座位数 S | 仲裁 kv 内存(全满) | seats 64m 硬墙 | 可行性边界 |")
    print("|---|---|---|---|---|")
    for U in (300, 3000, 30000, 300000, 1000000, 3000000, 30000000, 300000000):
        S = seats(U); kv = S * KV_BYTES_PER_ROW
        ratio = kv / SEATS_DICT_CAP
        if ratio <= 1:
            bound = f"可行（用满 64m 的 {ratio*100:.0f}%）"
        else:
            bound = f"撞墙（需要 64m 的 {ratio:.1f} 倍）"
        print(f"| {U:,} | {S:,} | {human(kv)}（{kv:,} B） | 64 MiB | {bound} |")
    print(f"\n注: 64 MiB / 132B ≈ {SEATS_DICT_CAP//KV_BYTES_PER_ROW:,} 条 kv —— 即约 {SEATS_DICT_CAP//KV_BYTES_PER_ROW:,} 座全满是 seats 64m 的硬顶"
          f"（约 U={int(SEATS_DICT_CAP/KV_BYTES_PER_ROW/0.9/10000)*10000:,} 用户档，30 万用户/27 万座档已用 ~{270000*KV_BYTES_PER_ROW/SEATS_DICT_CAP*100:.0f}%，100 万用户档必撞）。"
          "这是架构约束不是配置问题：简单调大 seats 只是把墙挪高，内存仍 ∝ 座位数；出路见 readme bitmap 变体章节讨论。")

def selftest():
    S = seats(300); assert S == 270 and seats(1000) == 900
    assert width(270) == 4 and width(900000) == 6
    # 小样本: 用逐座位拼 JSON 的真实长度对照公式
    for S in (270, 9000, 270000):
        real = "[" + ",".join('{"id":%d,"number":"%04d","status":1}' % (i, i) for i in range(1, S + 1)) + "]"
        assert len(real) == list_bytes(S, S) == list_bytes(S), (S, len(real), list_bytes(S, S))
    assert list_bytes(900000) == 38478898, list_bytes(900000)  # 与实测响应字节数一致
    a = run(300, seed=1, trials=5); b = run(300, seed=1, trials=5)
    assert a["res"]["mean"]["requests"] == b["res"]["mean"]["requests"]   # 确定性
    assert a["res"]["mean"]["lock_200"] == 270 and a["S"] == 270
    assert a["res"]["mean"]["requests"] >= 3 * 270 + 2 * 30                # 最少 3次/成功用户 + 2次/失败用户
    print("selftest OK")

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("U", nargs="?", type=int); ap.add_argument("--minutes", type=float, default=5)
    ap.add_argument("--mode", default="list", choices=["list", "bitmap", "incremental"])
    ap.add_argument("--trials", type=int, default=20); ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--json", action="store_true"); ap.add_argument("--all", action="store_true")
    ap.add_argument("--bitmap", action="store_true", help="bitmap 尺寸参考表（通用度量）")
    ap.add_argument("--selftest", action="store_true"); ap.add_argument("--delta-frac", type=float)
    ap.add_argument("--latency-ms", type=float, default=20.0); ap.add_argument("--concurrency", type=int, default=2000)
    A = ap.parse_args()
    if A.selftest: selftest()
    elif A.all: print_all(A.seed, A.json)
    elif A.bitmap: print_bitmap_table()
    elif A.U:
        r = run(A.U, A.concurrency, A.trials, A.seed, A.minutes, A.mode, A.latency_ms, delta_frac=A.delta_frac)
        if A.json: print(json.dumps(r, ensure_ascii=False, default=float, indent=1))
        else:
            for k, v in r.items():
                if k in ("res", "perf"):
                    for kk, vv in v.items(): print(f"{k}.{kk}: " + ", ".join(f"{a}={human(b) if 'bytes' in a else f'{b:.4g}'}" + (f"({b:.0f}B)" if 'bytes' in a else '') for a, b in vv.items()))
                else: print(f"{k}: {v if not isinstance(v, float) else round(v, 3)}")
            print("来源：公式模型/模拟，非实测。")
    else: ap.print_help()
