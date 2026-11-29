# stage3：修复参考版 —— 教师参考答案

> ⚠ **教师专用**。在学生完成 stage2 排障报告并提交自己的修复之前，不要发放本目录。

`server_fixed.py` 在 FastAPI + uvicorn 环境下实现同一个座位服务，
300 学生 / 60 线程压测实测：**success=160 不多不少、0 超卖、0 database is locked、退出码 0**，
单请求平均耗时从 buggy 版的 0.55s 降到 0.05s。

## 每个修复点为什么必要

### 1. 原子条件 UPDATE —— 消灭竞态的唯一根本手段

```sql
UPDATE seat SET status = status - 1, occupy_at = ?
WHERE number = ? AND status >= 1
```

- buggy 版把「检查」和「扣减」拆成 SELECT + UPDATE 两条语句，
  两条语句之间任意多个并发请求都能插进来读到同一个 `status=1` —— 超卖就这么发生。
- 修复版把 guard（`status >= 1`）塞进 UPDATE 的 WHERE。**SQLite 写者是严格串行的**：
  这条语句执行的那一刻，数据库里没有别的写事务。于是结果只有两种：
  - `rowcount = 1` → 本请求是唯一赢家；
  - `rowcount = 0` → 座位已被抢走（或不存在），返回 409/404。
- 不存在「先读到 1 再被别人抢先」的窗口，`status` 数学上不可能变负。
- **教学点**：这是唯一一条「没有它其他全都白搭」的修复。WAL/busy_timeout 只解决
  锁等待和性能，不解决逻辑竞态。

### 2. WAL 日志模式 —— 读写不再互相阻塞

```python
conn.execute("PRAGMA journal_mode = WAL")
```

- 默认 rollback journal 模式下：**写事务会阻塞所有读**，读也会阻塞写。
  300 学生每秒几百次 `GET /list` + 几十次写，读写互相排队 —— buggy 版平均 0.55s/请求
  很大程度是这里贡献的。
- WAL 下读不阻塞写、写不阻塞读，并发流量里只剩「写-写」需要串行（而写事务只有微秒级）。
- WAL 是数据库文件级的**持久**设置，只需初始化时设一次。
- **教学点**：让学生对比两个阶段压测报告里的「lock 用时」一行，0.55s → 0.05s 的
  大头来自 WAL + busy_timeout。

### 3. busy_timeout —— 把「立刻报错」变成「等一下再试」

```python
sqlite3.connect(DB_PATH, timeout=5.0)          # 驱动层 busy handler 上限
conn.execute("PRAGMA busy_timeout = 5000")     # SQLite 层等待写锁的毫秒数
```

- 即使有了 WAL，写-写仍然要串行。两个写事务撞车时，SQLite 的默认行为是**立刻**抛
  `database is locked` —— 明明等几微秒就能轮到，却把错误丢给了用户。
- `busy_timeout` 让 SQLite 遇到写锁时**睡眠重试**直到超时。300 人规模下写事务是微秒级，
  5 秒额度绰绰有余——实测修复版整个压测过程中 locked 错误计数为 0。
- **教学点**：busy_timeout 不是掩盖错误，而是把「瞬时竞争」和「真正死锁」分开。
  注意它必须在**每条连接**上设置（每请求新建连接的模型下尤其不能忘）。

### 4. autocommit=True —— 让事务边界显式可控

```python
sqlite3.connect(DB_PATH, autocommit=True)
```

- Python sqlite3 的旧默认行为是**隐式开启事务**：执行 INSERT/UPDATE 时驱动偷偷 BEGIN，
  如果你忘记 commit，写锁就一直被这条连接捏着 —— 其他所有写者全部被堵死，
  这是「database is locked」最常见的真正来源。
- `autocommit=True` 后每条语句立即生效，事务边界完全由代码里显式的
  `BEGIN IMMEDIATE / COMMIT / ROLLBACK` 控制（见 `init_db` 播种段），语义一目了然。
- **教学点**：buggy 版虽然也写了 `autocommit=True` 且注释得煞有介事，
  但它救不了 check-then-act —— 让学生体会「配置正确」和「逻辑正确」是两个维度。

### 5. BEGIN IMMEDIATE —— 初始化播种的事务正确姿势

- 普通 `BEGIN`（deferred）先拿读锁，写的时候才升级 —— 两个连接同时升级就会死锁。
- `BEGIN IMMEDIATE` 一开始就拿写锁，多连接初始化/播种场景避免升级死锁。
- 本题只有单进程初始化，作用不大，但属于SQLite 并发正确性素养的一部分，保留作教学演示。

### 6. 重试退避 —— 兜底而不是主防线

```python
# execute_logged()：锁冲突时 50ms/100ms/200ms 指数退避，最多 3 次
```

- 主防线是原子 UPDATE + WAL + busy_timeout；压测实测重试**一次都没触发**。
- 保留它是为了：a) 极端长尾下不直接把 500 丢给用户；b) 每次触发都记 error 日志 +
  `/api/v1/dbstats` 计数——**触发即说明配置仍有缺口，必须可见**，而不是像 buggy 版那样
  用 try/except 把问题悄悄吞掉。

## 对照表：buggy 版每一处「看似合理」的注释错在哪

| buggy 版的说法 | 真相 |
| --- | --- |
| 「SQLite 单写者，UPDATE 本身不会交错，SELECT+UPDATE 之间并发最坏只是多查一次」 | 「多查一次」的后果是多人都以为自己赢了 —— 超卖。写串行保护的是单条语句，不是两条语句之间的窗口 |
| 「autocommit 省去事务管理的麻烦」 | autocommit 本身没错，但它完全不解决逻辑竞态 |
| 「try/except 记录瞬时错误，重试就能恢复」 | 整轮压测没有触发任何异常 —— 因为每条 SQL 都「成功」了。**无报错 ≠ 正确** |
| 「sqlite3 模块 threadsafety=3，不额外加锁让数据库自己调度」 | 线程安全只保证不崩溃，不保证业务语义正确 |

## 验证方法

```bash
cd teacher && rm -f seat.db
python3 server_fixed.py --port 19003 &
cd ..
python3 simulate_students.py --base-url http://127.0.0.1:19003 --users 300 --workers 60 --attempts 20000
# 期望：success=160，status<0 为 0，「全部符合预期，退出码 0」
```
