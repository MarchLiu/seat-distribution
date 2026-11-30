# stage1b：SQLite 锁争用故障（database is locked）

这个目录是**第二类故障模式**的演示：服务经过了「事务化加固」，不再有 stage1 的超卖问题——
但在压力下它会成片地返回 **HTTP 500 `database is locked`**，用户看到的全是「系统繁忙请稍后再试」。

## 运行

```bash
# 终端 1（本目录下）
rm -f seat.db* server.log
python3 server.py --port 19011

# 终端 2（仓库根目录）
python3 simulate_students.py --base-url http://127.0.0.1:19011 \
    --users 300 --workers 60 --attempts 20000 --log my-lock-run.log
```

## 预期现象（本项目自测数据，2026-11-30 真实运行）

> 说明：本故障是「教学设计的同构故障」——机制参照真实事故中常见的 SQLite 锁争用，
> 但该机制未在 locklite 上实测；下面的 48% 失败率等数字是**本项目自己的压测结果**，不是外部实测。

- 468 次 lock 请求里 **226 次 HTTP 500**，响应体清一色 `detail: "database is locked"`
- 服务端 `server.log` 里 233 行 `sqlite busy, client may retry: database is locked` WARNING
- `/api/v1/dbstats` 的 `locked_errors` 计数 230+
- 与 stage1 不同：这次**有明确的报错**，而且数据是对的（无负数、success 与实际占用一致）——
  但接近一半的请求直接失败，服务在业务上等于半瘫

## 和 stage1 的区别

| | stage1（超卖） | stage1b（锁争用） |
| --- | --- | --- |
| 数据正确性 | ✗ 超卖、负数 | ✓ 事务保护，无错误数据 |
| 错误可见性 | 无任何报错 | 大量 500 + WARNING 日志 |
| 用户体感 | 安静地藏错误 | 刷不出来、频繁失败 |

排障练习见 `stage2-analysis/README.md` 第二部分。教师参考修复版在 `teacher/server_fixed_lock.py`。
