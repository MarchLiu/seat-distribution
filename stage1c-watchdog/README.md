# stage1c：看门狗误杀故障（watchdog 清理在役资源）

这个目录是**第三类故障模式**的演示：服务本身的并发代码是**正确**的（WAL + busy_timeout +
原子 UPDATE，超卖和锁争用都不存在），但服务里有一个「资源看门狗」后台线程，
本意是防资源泄漏——压力下它会**每秒钟把正在使用的身份快照销毁一次**，
所有请求鉴权失败，成片返回 **503 identity_snapshot_unavailable**。

这类故障取材于真实事故复盘：watchdog/自动回收机制分不清「健康繁忙」和「资源泄漏」，
把还在支撑在飞请求的共享对象当成垃圾清理掉，流量越大杀得越勤，越杀流量越失败。

## 运行

```bash
# 终端 1（本目录下）
rm -f seat.db* server.log
python3 server.py --port 19012

# 终端 2（仓库根目录）
python3 simulate_students.py --base-url http://127.0.0.1:19012 \
    --users 300 --workers 60 --attempts 12000 --log my-watchdog-run.log
```

## 预期现象（教师实测数据，2026-11-30 真实运行）

- 压测约 2 分钟内 watchdog **回收 113 次**（约每秒 1 次），`server.log` 里全是
  `watchdog recycled resources (rate=xxx/s)` 与 `auth snapshot destroyed` WARNING
- 快照重建是 CPU 重活（1 秒上下），重建完成前所有请求 **503**：
  服务端计数 `unavailable_503 = 396`，客户端 `list 轮询失败 392 次`
- 回收间隔 ≈ watchdog 巡检节拍（1.0s）——**故障的时间指纹**
- 诡异的是：数据完全正确！success=160、无负数、一致性核对全绿。
  并发代码一个 bug 都没有，服务却不可用

## 和前两类故障的区别

| | stage1（超卖） | stage1b（锁争用） | stage1c（看门狗误杀） |
| --- | --- | --- | --- |
| 数据正确性 | ✗ | ✓ | ✓ |
| 根因层次 | 业务逻辑竞态 | 数据库锁机制 | 服务治理/生命周期设计 |
| 故障指纹 | 无报错+负数 | 500 database is locked | 503 + 固定节拍的回收日志 |

排障练习见 `stage2-analysis/README.md` 第三部分。教师参考修复版在 `teacher/server_fixed_watchdog.py`。
