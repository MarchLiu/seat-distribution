# seat-distribution：SQLite 并发故障演示与排障练习

这是一套课堂练习材料：用一组**真实有故障**的座位锁定服务，让学生亲历
「服务看起来能跑 → 压测下出错 → 看日志用 AI 分析 → 自己修复并验证」的完整过程。

仓库覆盖**三类真实生产事故中常见的故障模式**，每类都有独立可运行的演示、真实日志样本和教师参考答案：

| 故障模式 | 演示目录 | 故障指纹 | 根因层次 |
| -------- | -------- | -------- | -------- |
| ① 并发超卖（数据错误） | `stage1-buggy/` | 无报错 + status 变负数 | 业务逻辑竞态（check-then-act） |
| ② SQLite 锁争用（服务报错） | `stage1b-lock-contention/` | 大量 HTTP 500 `database is locked` | 数据库锁机制（事务升级陷阱） |
| ③ 看门狗误杀（服务不可用） | `stage1c-watchdog/` | 固定节拍的 503 风暴 | 服务治理/共享对象生命周期 |

三类故障刻意设计成一个递进：**修好了数据正确性（①→②），服务开始报错；修好了报错（②→③），
服务在更高的层次上不可用**。学生的最终体悟应该是：正确性是分层的，每一层都有自己的故障模式。

## 教学流程（对应导师的 4 个步骤）

| 步骤 | 教师/学生动作 | 对应目录 |
| ---- | ------------- | -------- |
| 1 | 教师发放有故障的版本（bug 被包裹得不是那么一眼可见），含 300 学生模拟脚本 | `stage1-buggy/` / `stage1b-lock-contention/` / `stage1c-watchdog/` + `simulate_students.py` |
| 2 | 学生各自运行服务 + 模拟脚本，亲眼看到「崩溃/数据错乱/服务不可用」 | 各 stage 目录 |
| 3 | 学生用自己的 AI 工具分析日志，定位问题 | `stage2-analysis/`（示例日志 + 练习说明，三部分对应三类故障） |
| 4 | 学生自己修复并重新测试验证 | 学生自己的改动；`teacher/` 是教师参考答案，**不要在步骤 1-3 发放** |

建议的组织方式（可按课时裁剪）：

1. **第一课：超卖**（stage1）——并发入门的经典一课，重点是「无报错 ≠ 正确」；
2. **第二课：锁争用**（stage1b）——学生往往会用「加事务」修复 stage1，这本该是对的——
   但如果事务写得天真，就会滑进 stage1b 的坑。重点是 SQLite 锁机制（升级死锁回避、busy_timeout、WAL）；
3. **第三课：看门狗**（stage1c）——故障不在数据库也不在业务逻辑，而在服务治理层。
   重点是「分不清健康与泄漏的自动回收」和「先破坏后重建」这两个真实事故的高频根因。

## 目录结构

```
seat-distribution/
├── README.md                         ← 本文件（总指南）
├── simulate_students.py              ← 300 学生并发浏览/抢座压测脚本（所有阶段通用）
├── requirements.txt                  ← Python 依赖
├── stage1-buggy/                     ← 故障①：超卖（check-then-act 竞态）
│   └── server.py                     ← stdlib http.server + sqlite3，端口 19001
├── stage1b-lock-contention/          ← 故障②：锁争用（事务升级陷阱）
│   └── server.py                     ← 「事务加固版」，端口 19011
├── stage1c-watchdog/                 ← 故障③：看门狗误杀在役资源
│   └── server.py                     ← 并发正确 + 资源看门狗，端口 19012
├── stage2-analysis/
│   ├── README.md                     ← 面向学生的排障练习说明（三部分，不给答案）
│   ├── stage1-server-sample.log      ← 故障① 真实压测服务端日志
│   ├── stage1-client-sample.log      ← 故障① 客户端记录
│   ├── stage1b-server-sample.log     ← 故障② 真实压测服务端日志
│   ├── stage1b-client-sample.log     ← 故障② 客户端记录
│   ├── stage1c-server-sample.log     ← 故障③ 真实压测服务端日志
│   └── stage1c-client-sample.log     ← 故障③ 客户端记录
└── teacher/                          ← ⚠ 教师参考答案：学生练习期间不要看！
    ├── server_fixed.py               ← 故障①修复版（FastAPI + WAL + 原子 UPDATE）
    ├── server_fixed_lock.py          ← 故障②修复版（BEGIN IMMEDIATE + busy_timeout + WAL + 短临界区）
    ├── server_fixed_watchdog.py      ← 故障③修复版（原子替换 + 判据区分 + 冷却）
    └── README.md                     ← 每个修复点为什么必要（含 buggy 注释逐条勘误）
```

各目录运行后生成的 `seat.db*` / `server.log` 已在 .gitignore 忽略。

## 环境准备（第一次使用必读）

**不要跳过这一步**——不装依赖直接跑压测脚本，第一行就会撞上
`ModuleNotFoundError: No module named 'requests'`。

仓库用 [uv](https://docs.astral.sh/uv/) 管理环境（Python 3.12+），一条命令就能装好压测所需的全部依赖：

```bash
uv sync   # 自动创建 .venv 并按 uv.lock 安装 requests
```

之后每次运行用 `uv run` 代替 `python3`（它会自动使用 `.venv` 里的解释器）：

```bash
uv run simulate_students.py --help
```

如果你不用 uv，也可以用 pip 等价安装：

```bash
pip install requests          # 压测脚本只需要这一个包
# 或：uv pip install requests
```

> 说明：`requirements.txt` 里还列了 `fastapi` 和 `uvicorn`——它们**只有教师的参考答案**
> （`teacher/server_fixed.py`，FastAPI 版）才需要，学生跑压测和三个 stage 的故障服务
> 完全用不到，不必提前安装。

## 如何运行

环境：Python 3.11+（推荐 3.12，与 `.python-version` 一致）。压测脚本依赖 `requests`；
参考答案（`teacher/server_fixed.py`）另外需要 `fastapi` + `uvicorn`（见上一节说明）。

### stage1：超卖（数据错误）

```bash
cd stage1-buggy && python3 server.py --port 19001
# 另一个终端（仓库根目录）：
python3 simulate_students.py --base-url http://127.0.0.1:19001 \
    --users 300 --workers 60 --attempts 20000 --log my-client-run.log
```

**预期现象**（教师实测，2026-11-28）：`[CRITICAL] 检测到 22 个 status<0`、
`9e031` 被卖到 `-4`、`success 188 > 座位 160`、**没有一个请求报错**。

**可选 `--delay-ms`（放大 check-then-act 窗口）**：学生每次 list 之后、lock 之前 sleep——

- `--delay-ms 0`（默认）：不延迟，行为与旧版完全一致；
- `--delay-ms 50`：固定延迟 50 毫秒；
- `--delay-ms -100`：每次抢座独立随机延迟 0~100 毫秒（负数表示随机上限）。

实测（stage1-buggy，300 用户/60 线程，同一台机器）：默认 status<0 共 24 个；`50` → 19；`-100` → 14；`20` → 11。
差异在随机波动范围内：stage1 服务端自身 lock 处理耗时很长（单轮约 90~100s），窗口本来就很大，
所以**stage1 演示无需加延迟，直接用默认即可复现超卖**；`--delay-ms` 更适合服务端窗口很小的版本
（如 stage1b/1c 或自行改写的服务）。需要“延迟更稳定”时建议 `--delay-ms 50`。

### stage1b：锁争用（服务报错）

```bash
cd stage1b-lock-contention && rm -f seat.db* && python3 server.py --port 19011
# 另一个终端（仓库根目录）：
python3 simulate_students.py --base-url http://127.0.0.1:19011 \
    --users 300 --workers 60 --attempts 20000 --log my-lock-run.log
```

**预期现象**（教师实测，2026-11-30）：468 次 lock 中 **226 次 HTTP 500 `database is locked`**
（失败率 48%），服务端日志 233 行 `sqlite busy` WARNING，dbstats `locked_errors=233`；
但数据完全正确（无负数、无超卖）——这次错误是**可见的**。

> ⚠ 如果压测结果显示 lock 请求为 **0 次**却「退出码 0」，那不是跑通了，是座位
> 早被抢空了——见下方「现场演示注意事项」。

### stage1c：看门狗误杀（服务不可用）

```bash
cd stage1c-watchdog && rm -f seat.db* && python3 server.py --port 19012
# 另一个终端（仓库根目录）：
python3 simulate_students.py --base-url http://127.0.0.1:19012 \
    --users 300 --workers 60 --attempts 12000 --log my-watchdog-run.log
```

**预期现象**（教师实测，2026-11-30）：约 2 分钟内 watchdog **回收 113 次**（≈每秒 1 次，
正好是巡检节拍），**396 个 503 `identity_snapshot_unavailable`**，客户端 392 次 list 失败；
同时数据零错误（success=160、一致性全绿）——并发代码没有 bug，服务却不可用。

### stage2：分析

打开 `stage2-analysis/README.md`，按练习要求用 AI 工具分析示例日志。
三个部分分别对应三类故障，各自带引导问题（不直接给答案）。

### stage3：修复验证（教师参考答案）

> ⚠ 以下内容在 `teacher/` 目录，仅供教师使用；学生练习期间请勿查看。

```bash
# 故障①修复版（FastAPI）
cd teacher && python3 server_fixed.py --port 19003

# 故障②修复版
cd teacher && rm -f seat-lock-fixed.db* && python3 server_fixed_lock.py --port 19013

# 故障③修复版
cd teacher && rm -f seat-watchdog-fixed.db* && python3 server_fixed_watchdog.py --port 19014

# 同一个压测脚本，一字不改（仓库根目录）：
python3 simulate_students.py --base-url http://127.0.0.1:190XX \
    --users 300 --workers 60 --attempts 20000
```

**教师实测**（2026-11-30）：三个修复版全部 `success=160`、0 预期外错误、退出码 0；
锁修复版 `locked_errors=0 / retries=0`；看门狗修复版 `unavailable_503=0`
（watchdog 高峰全部正确跳过，偶发回收因原子替换而对业务零影响）。

## 现场演示注意事项（常见陷阱）

> 这一节写给**现场演示的人**（教师或上台的学生）。以下陷阱全部来自 2026-11-30
> 的真实演示事故，当时台下观众看到的正是「跑通了」的假象。

### 陷阱：lock 请求 0 次，却「全部符合预期，退出码 0」

**症状**：压测跑完，汇总显示 lock 请求 **0 次**，最后一行却是
`结果: 全部符合预期，退出码 0` —— 看起来像完美收官，实际上**一个座位都没抢，
什么都没测到**。

**根因**（两个事实叠加）：

1. 压测脚本每轮**先 GET list，只有看到 `status >= 1` 的座位才会发 lock**。
   如果座位早已被抢空，客户端会永远空转浏览，直到耗尽 attempts 预算——
   判定逻辑里没有「至少要有 lock 请求」这一条，于是 0 次 lock 也算「符合预期」。
2. 座位池**只减不增**：除非删掉 `seat.db*` 重新播种，否则上一轮的 160 个座位
   不会自己长回来。

**真实事故回放**：上一次压测的进程没杀干净，一直挂在后台。教师 `rm seat.db`
重启服务的**那一瞬间**，残留客户端立刻发现座位刷新、疯狂重抢——**2.5 秒内抢光
160 座**（12:43:42–44 的风暴，454 次 POST /lock）。等教师正式开跑时，台下看到的
是一个空剧场：189 秒、0 次 lock、退出码 0。

### 演示前检查清单（照抄执行）

```bash
# 1. 杀净残留的压测进程（重中之重！）
pgrep -f simulate_students && pkill -f simulate_students

# 2. 清库重启服务（以 stage1b 为例）
cd stage1b-lock-contention && rm -f seat.db* && python3 server.py --port 19011

# 3. 开跑后第一眼就看快照行：
#    [快照] 座位总数 160，status=0 有 N 个 ...
#    正常应该是 status=0 有 0 个；如果一上来就大量 status=0（甚至 status<0），
#    说明库不干净 / 座位已经被抢过 —— 立刻停手，回到第 1 步。
```

### 参数建议：争用窗口本来就只有几秒

- 160 个座位在 60 workers 下**秒级抢光**，这是设计使然，不是 bug。
  `--attempts 20000` 的绝大部分预算必然耗在「空转浏览」上——抢到票的学生退场后，
  剩下的请求本来就是在模拟真实系统里「不停刷新看有没有票」的用户。
- 想在课堂上演示**更长**的锁争用窗口（比如让学生来得及观察 `database is locked`
  的发生过程），把 workers 降到 10–20：

```bash
python3 simulate_students.py --base-url http://127.0.0.1:19011 \
    --users 300 --workers 15 --attempts 20000 --log my-lock-run.log
```

- 反过来，要复现 stage1b 的 500 风暴，**不要**降 workers——锁争用恰恰需要
  足够的并发写压力。

## 重置演示环境：reset-demo.sh

```bash
./reset-demo.sh            # 杀残留进程 + 删各 stage/teacher 的 seat.db*(含 -wal/-shm)、server.log
./reset-demo.sh --dry-run  # 只预演，不动手
./reset-demo.sh --logs     # 同时清理根目录压测日志 *.log
```

只会终止「命令行是 python/uv、跑 simulate_students.py 或 server*.py、且路径/工作目录在本仓库内」
的进程（含 19001/19011/19012/19021 端口的服务），不会误杀别的项目；结束时打印各端口占用状态。

### 演示常见坑补充

- 残留压测客户端会在服务重启瞬间抢空座位池 → lock 请求 = 0（见上文）。正确顺序：
  `pgrep -f simulate_students` 杀净 → `rm -f seat.db*` 重启服务 → 开跑后确认快照行
  `status=0` 有 160 个。以上一步 `./reset-demo.sh` 即可完成。
- 锁争用窗口只有几秒：把 `--workers` 降到 10–20 可拉长。
- 系统有代理时设置 `NO_PROXY=127.0.0.1,localhost`，否则请求会被代理转成 502。
- **stage1c 压测「看起来卡死」是预期故障，不是脚本 bug**（2026-11-30 实测复现：
  `--users 300 --workers 60 --attempts 20000`，耗时 46 秒，才 333 次 lock）。看门狗按固定
  节拍（约每秒）销毁身份快照，重建前所有请求得 503；list 轮询大量失败（实测 11054 次，
  服务端日志 957 条 503、45 次 "auth snapshot destroyed"），客户端失败后立刻重试，
  把 attempts 预算空耗在失败的 list 上，进度极慢、终端无输出；最后复核 list 还可能
  HTTP 500。脚本其实有 `--timeout`（默认 10s），并非无超时，只是请求本身很快失败，
  所以是「慢速空转」而非挂住。想快速演示可降低 `--attempts`（如 3000）或 `--workers`；
  低并发（20 workers）时连接速率仍超阈值，但座位 1 秒内被抢完，结果看起来正常。
  日常判断：看 `server.log` 里 `auth snapshot destroyed` 与大量 503，即为预期现象。

## 压测脚本的服务崩溃/不可达容错

`simulate_students.py` 在服务不可达或中途崩溃时**不会抛栈退出**，而是照常输出压测报告：

- 网络异常（连接被拒/断开/超时）单独统计，报告中标明「服务端不可达/崩溃」及首次发生时点；
- 连续 50 次请求全部网络失败（`--max-consecutive-neterr N` 可调，0=不限）则提前终止并收尾；
- 开头 list 快照失败时给出中文提示（服务是否已启动、代理需 `NO_PROXY=127.0.0.1,localhost`），退出码 1；
- 运行后复核（重新 GET list）失败同样容错；请求均带超时（`--timeout`，默认 10s）；
- 所有 HTTP 502（代理/网关转发失败）一律视为服务端不可达，计入网络异常与连续失败判定；
- 默认绕过系统代理直连目标（等价 NO_PROXY），需要走代理时加 `--use-proxy`；
- 退出码：全部正常 0；出现任何异常/网络故障/复核失败为 1。

## 座位模型与 API 约定

- 160 个座位：`9w001..9w040 / 9e001..9e040 / 5w001..5w040 / 5e001..5e040`
- `status` 整型：`>= 1` 可抢；`< 1` 已占用；**`< 0` 就是并发错误的指纹**（正常系统永远不该出现）
- `GET  /api/v1/list` → 全部座位列表
- `POST /api/v1/lock` body `{"number": "9w001"}` → 200 success / 409 conflict / 404 not_found
- `GET  /api/v1/dbstats` → 服务端内部计数（各版本字段略不同）

## 给教师的小抄

- 三个 stage 的 bug 都是**真实**的，不是表演：超卖在 60 线程下必现；锁争用失败率约 48%；
  看门狗在压力下以固定节拍误杀。每次重测前删掉对应目录的 `seat.db*` 重新播种。
- ⚠ **现场演示前必读「现场演示注意事项」一节**：残留压测进程 + 座位池只减不增
  会造成「lock 0 次但退出码 0」的假象，查清单里第一条就是 `pkill -f simulate_students`。
- 压测脚本对所有版本用同一套判定逻辑，exit code 可直接当评分依据：
  非 200/409 响应、status<0、success 计数不一致都会以退出码 1 收场。
- stage1b 的教学关键是：学生常以为「加事务」就万事大吉——让他们先撞上升级死锁回避
  （busy handler 故意不生效）再讲 `BEGIN IMMEDIATE`，印象完全不同。
- stage1c 的教学关键是：故障可以**完全不在数据层**。引导学生先排除数据库
  （数据全对！）再往上层找，时间线对照（recycle 日志 vs 503 爆发）是破题的钥匙。
- `teacher/README.md` 里逐条解释每个修复点为什么必要，并把 buggy 版里「看似合理」的
  注释逐条勘误，建议学生提交自己的修复后再发给他们对照。

## 故障素材来源

三类故障模式均提炼自真实项目（locklite / aragonite 复盘）的实测记录：
超卖来自 SQLite 读-改-写竞态的实测复现；锁争用来自多进程写冲突与事务升级陷阱的实测；
看门狗误杀来自一次真实雪崩事故复盘（watchdog 按固定节拍销毁身份快照 → 503 风暴），
教学版做了同构简化（fd 计数→连接速率，2s 节拍→1s），机制保持一致。

# 课后练习

访问 [exercise](exercise/README.md)，完成课后作业。

练习的性能优化探索过程已整理为 Astro Starlight 文档站点小书《Speed is Not Free》，在线阅读：<https://marchliu.github.io/performance-book/>。书稿源文件随博客仓库维护：[marchliu.github.com/_book-src](https://github.com/MarchLiu/marchliu.github.com/tree/master/_book-src)；其中常见 web framework 裸性能参数参见[附录 A Web 框架裸性能](https://marchliu.github.io/performance-book/appendix/web-framework-bare-performance/)。

## License

MIT © MarchLiu
