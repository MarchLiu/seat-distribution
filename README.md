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

## 如何运行

环境：Python 3.11+。压测脚本依赖 `requests`；参考答案（`teacher/server_fixed.py`）另外需要 `fastapi` + `uvicorn`：

```bash
pip install -r requirements.txt
```

### stage1：超卖（数据错误）

```bash
cd stage1-buggy && python3 server.py --port 19001
# 另一个终端（仓库根目录）：
python3 simulate_students.py --base-url http://127.0.0.1:19001 \
    --users 300 --workers 60 --attempts 20000 --log my-client-run.log
```

**预期现象**（教师实测，2026-11-28）：`[CRITICAL] 检测到 22 个 status<0`、
`9e031` 被卖到 `-4`、`success 188 > 座位 160`、**没有一个请求报错**。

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

## 座位模型与 API 约定

- 160 个座位：`9w001..9w040 / 9e001..9e040 / 5w001..5w040 / 5e001..5e040`
- `status` 整型：`>= 1` 可抢；`< 1` 已占用；**`< 0` 就是并发错误的指纹**（正常系统永远不该出现）
- `GET  /api/v1/list` → 全部座位列表
- `POST /api/v1/lock` body `{"number": "9w001"}` → 200 success / 409 conflict / 404 not_found
- `GET  /api/v1/dbstats` → 服务端内部计数（各版本字段略不同）

## 给教师的小抄

- 三个 stage 的 bug 都是**真实**的，不是表演：超卖在 60 线程下必现；锁争用失败率约 48%；
  看门狗在压力下以固定节拍误杀。每次重测前删掉对应目录的 `seat.db*` 重新播种。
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

## License

MIT © MarchLiu
