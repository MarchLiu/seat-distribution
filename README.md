# seat-distribution：SQLite 并发故障演示与排障练习

这是一套课堂练习材料：用一个**真实有并发 bug** 的座位锁定服务，让学生亲历
「服务看起来能跑 → 压测下数据错乱 → 看日志用 AI 分析 → 自己修复并验证」的完整过程。

## 教学流程（对应导师的 4 个步骤）

| 步骤 | 教师/学生动作 | 对应目录 |
| ---- | ------------- | -------- |
| 1 | 教师发放最初有 bug 的版本（bug 被包裹得不是那么一眼可见），含 300 学生模拟脚本 | `stage1-buggy/` + `simulate_students.py` |
| 2 | 学生各自运行服务 + 模拟脚本，亲眼看到「崩溃/数据错乱」 | `stage1-buggy/` |
| 3 | 学生用自己的 AI 工具分析日志，定位问题 | `stage2-analysis/`（示例日志 + 练习说明） |
| 4 | 学生自己修复并重新测试验证 | 学生自己的改动；`teacher/` 是教师参考答案，**不要在步骤 1-3 发放** |

## 目录结构

```
seat-distribution/
├── README.md                    ← 本文件（总指南）
├── simulate_students.py         ← 300 学生并发浏览/抢座压测脚本（各阶段通用）
├── requirements.txt             ← Python 依赖
├── stage1-buggy/
│   ├── server.py                ← 有 bug 的版本（stdlib http.server + sqlite3）
│   └── seat.db / server.log     ← 运行后生成（已在 .gitignore 忽略）
├── stage2-analysis/
│   ├── README.md                ← 面向学生的排障练习说明（不给答案）
│   ├── stage1-server-sample.log ← 一次真实压测的服务端日志（20000+ 行）
│   └── stage1-client-sample.log ← 同一次压测的客户端记录
└── teacher/                     ← ⚠ 教师参考答案：学生练习期间不要看！
    ├── server_fixed.py          ← 修复参考版（FastAPI + WAL + 原子 UPDATE）
    └── README.md                ← 教师参考答案：每个修复点为什么必要
```

## 如何运行

环境：Python 3.11+。压测脚本依赖 `requests`；参考答案（`teacher/`）另外需要 `fastapi` + `uvicorn`：

```bash
pip install -r requirements.txt
```

### stage1：重现故障

```bash
# 终端 1：启动有 bug 的服务（端口 19001）
cd stage1-buggy
python3 server.py --port 19001

# 终端 2：跑 300 学生压测（仓库根目录）
python3 simulate_students.py --base-url http://127.0.0.1:19001 \
    --users 300 --workers 60 --attempts 20000 --log my-client-run.log
```

**预期现象**（教师实测数据，2026-11-28 真实运行）：

- 压测报告 `[CRITICAL] 检测到 22 个 status<0 的座位 —— 超卖/并发错误`
- 最离谱的座位 `9e031` status=`-4`：1 个座位被 5 个人同时「抢成功」
- `success 响应 188` vs 实际只有 160 个座位 —— 多出的 28 个「成功」是幻觉
- 一致性核对 `不一致 ⚠`，脚本退出码 1
- 神奇的是：**没有一个请求报错**，HTTP 层看起来一片祥和

### stage2：分析

打开 `stage2-analysis/README.md`，按练习要求用 AI 工具分析示例日志。
学生也可以把自己跑出来的 `server.log` 喂给 AI 对比。

### stage3：修复验证（教师参考答案）

> ⚠ 以下内容在 `teacher/` 目录，仅供教师使用；学生练习期间请勿查看。

```bash
cd teacher
python3 server_fixed.py --port 19003      # 或 uvicorn server_fixed:app --port 19003

# 同一个压测脚本，一字不改（仓库根目录）：
python3 simulate_students.py --base-url http://127.0.0.1:19003 \
    --users 300 --workers 60 --attempts 20000
```

**预期现象**（教师实测）：`success=160` 不多不少，`status=0: 0 → 160` 完全一致，
`结果: 全部符合预期，退出码 0`。平均单个 lock 请求耗时从 0.55s 降到 0.05s。

## 座位模型与 API 约定

- 160 个座位：`9w001..9w040 / 9e001..9e040 / 5w001..5w040 / 5e001..5e040`
- `status` 整型：`>= 1` 可抢；`< 1` 已占用；**`< 0` 就是并发错误的指纹**（正常系统永远不该出现）
- `GET  /api/v1/list` → 全部座位列表
- `POST /api/v1/lock` body `{"number": "9w001"}` → 200 success / 409 conflict / 404 not_found

## 给教师的小抄

- stage1 的 bug 是**真实**的，不是表演：check-then-act 竞态在 60 线程压测下必现超卖。
- 每次重测前删掉 `seat.db` 重新播种：`rm stage1-buggy/seat.db`。
- 压测脚本对两个版本用同一套判定逻辑，exit code 可直接当评分依据。
- `teacher/README.md` 里逐条解释了 WAL / busy_timeout / autocommit / 原子 UPDATE 为什么必要，
  建议学生提交自己的修复后再发给他们对照。

## License

MIT © MarchLiu
