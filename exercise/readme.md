# 作业要求：可扩展的订座系统

背景： [https://github.com/MarchLiu/seat-distribution](https://github.com/MarchLiu/seat-distribution)

## 新要求：订座系统：GUI界面和争取最高可扩展性能

### 一、核心任务

开发一个订座位系统，在**单台学生笔记本电脑**上运行，测试 **5 分钟内**能处理多少次典型的"用户看票 → 下单 → 成功获得票"的完整场景。 每个学生的笔记本电脑都不一样， 我们并不比拼谁的笔记本高级，而是要看学生是否能根据自己笔记本和技术栈的情况，做出理性的可扩展设计， 把这个系统推到它的工程极限，并分析效能瓶颈。

在大家的笔记本电脑运行下面的程序：

* 一个服务器端，Python + SQLite 数据库实现
* 一个脚本端，模拟 N 个用户的浏览，订座， 再浏览，订座，... 用户一旦获得座位，就不再访问服务器端
* 一个 GUI 端，显示所有座位的情况（两种颜色表示是否被订座了），这个 GUI 可以和数据库的状态不同步（延迟 1 秒钟之内）。 当我们要支持海量座位的时候， 可以用一个 pixel 来显示座位的状态（大家的电脑应该是高于 1024 \* 1024 = 一百万个座位）

### 二、强制技术要求

1. **看座位必须随机**：选座环节必须随机选取座位。
2. **固定延迟**：在发起下单 POST 请求前，必须加入 **100 毫秒延迟**。
3. **座位可能被抢**：下单时座位可能已被他人抢占，程序需处理这种失败/冲突情况。

### 三、负载与数据规模

* **并发用户数**：从 **300 → 3,000 → 10,000 → 30,000 ...** 递增测试。 看看大家最后碰到的性能瓶颈是什么导致的（内存？ 数据库锁？ 硬盘？ CPU？ 程序的逻辑bug？ ）
* **可选座位数**：固定为**用户数量的 90%**（一直保持这个比例）。
  * 例：300 用户 → 270 个座位；3,000 用户 → 2,700 个座位；30,000 用户 → 27,000 个座位。

### 四、技术选型自由度

* **起点**：可从现有的 **Python + SQLite** 版本出发。
* **可自由替换**：语言、数据库等均可更换，以追求更高效率。 鼓励用 AI 工具， 但是自己要对结果负责，要能解释清楚变更的理由。

### 五、交付物要求

1. **带 UI 的界面**：程序需提供用户界面。这个 GUI 只显示所有座位的情况
2. **作业说明文档**：说明"我是怎么做到的"，包括实现思路与结果。
3. **心得总结**：总结如何达到高并发/高性能状态的经验。
   * 鼓励使用 AI 辅助，也允许自己编写，但需提炼心得。
4. **代码托管**：放到学生自己的 **Gitee 或 GitHub** 上。

### 六、提交与评审

* 作业提交给**助教** @孙崇景 @刘鑫 @吴衍标 @燕宇飞
* 助教收到后，可查看作业的实现方式与运行结果。

### 七、关键约束速览

| 项目 | 要求 |
| --- | --- |
| 时限 | 5分钟内完成尽可能多的完整订票场景 |
| 运行环境 | 学生自己的笔记本电脑（单机） |
| 选座 | 随机 |
| 下单延迟 | 100 ms（POST 前） |
| 座位冲突 | 需处理被抢情况 |
| 用户规模 | 300 / 3,000 / 10,000 / 30,000 / 100,000 |
| 座位数 | 用户数的 90%（固定） |
| 起点技术栈 | Python + SQLite（可替换） |
| 交付 | 带 UI + 说明文档 + 心得 + Gitee/GitHub 仓库 |

---

## 演示说明

## 背景
实现 HTTP 服务（语言不限，演示用 FastAPI + SQLite）。300 个工位（编号 `0001`…`0300`），学生并发抢座：
- 每个工位只能被成功占用一次，**绝不能超卖**（`status` 不得 < 0）；
- 已被占的座位再抢返回 409；不存在/非法编号返回 404。

### API
| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/api/v1/list` | 200，`[{"id":1,"number":"0001","status":1},...]`，status=1 可抢，0 已占；`?free=1` 只返回空闲座位（响应随座位被抢而变小） |
| POST | `/api/v1/lock` | body `{"number":"0001"}`（可带可选 `"user"`）；200 `{"result":"success","code":0}`；409 `conflict`；404 `not_found` |
| GET | `/status` | 静态 HTML 座位页 |

数据表 `seat(id, number UNIQUE, status 默认1, occupy_at, owner)`。提示：用 `UPDATE ... WHERE number=? AND status>=1` 的原子更新，不要先查后改。

## 运行服务端
```bash
# 方式一：脚本直接启动（日志带时间戳）
uv run exercise/demo_server.py --port 19100 --seats 27000 --workers 4 --host 0.0.0.0

# 方式二：uvicorn 命令行（uvicorn 不认识 --seats，参数走环境变量 DEMO_SEATS / DEMO_DB / DEMO_REFRESH_SEC）
cd exercise
DEMO_SEATS=27000 uv run uvicorn demo_server:app --host 0.0.0.0 --port 19100 --workers 4
```
- 座位只在数据库为空时灌入；**重跑前删除旧库**：`rm -f exercise/seat-demo.db*`；
- 持久化 SQLite 文件（WAL、busy_timeout、lock 用 `BEGIN IMMEDIATE` 写事务）为唯一真相，`/api/v1/lock` 实时写入；
- 每个 worker 进程有自己的 `:memory:` cache，后台线程每秒从文件刷新，同时**预先序列化好 list 的 JSON**，`/api/v1/list` 直接返回字节（最多滞后约 1 秒）；
- lock 在写事务内先校验：座位已被占 → 409；**同一 user 重复锁同一座位幂等返回 200 success（不再扣减）**，不同 user 返回 409；不带 user 的重复请求为 409；
- 多 worker 不超卖由写事务内校验 + 条件 UPDATE 保证，与 cache 新旧无关；
- 启动时多个 worker 同时初始化库：切 WAL 模式失败会重试，建表/灌数据在 `BEGIN IMMEDIATE` 内串行且幂等；
- PostgreSQL 对照版：`demo_server_pg.py`（需先 `createdb seat_demo`，DSN 用 `DEMO_PG_DSN`，lock 为单条条件 UPDATE），用法同上，把 `demo_server` 换成 `demo_server_pg`。

## 验证（客户端）
另开终端，使用项目 venv（依赖 `aiohttp`、`orjson`）：
```bash
uv run exercise/simulate_student.py --base-url http://127.0.0.1:19100 --users 30000
```
- **多进程 × asyncio**：用户被均分到 `--procs` 个进程（默认 `min(8, CPU 核数)`），避免单进程 Python/HTTP 客户端成为瓶颈（旧版单进程 httpx 在 27000 座位下只能压出约 250 qps，瓶颈在客户端而不是服务端）；
- `--concurrency`：**每个进程**同时在跑的用户数上限（默认 300，总并发 ≈ procs × concurrency）。过大可能因 macOS 监听队列（`somaxconn`=128）偶发 `ClientConnectorError`，可调小；
- 每个用户一个协程，流程：GET `/status` → GET `/api/v1/list?free=1` → 有空座则 `sleep(0.1)`（100ms）后**随机选座** POST `/api/v1/lock`；抢到即退出，409/失败则重试整个流程，无空座则整体退出；
- status/list/lock 都计入 qps，tps 只统计成功的 lock；每 10% 用户输出进度（用时/完成/未完成）；
- 结束输出：总用时、座位占用、用户是否都抢到、qps/tps、**错误数及明细**（409 按约定不计入错误）、超卖核对。无超卖且无错误退出码 0；
- 所有输出行最左边带 datetime。

## 作业要求
实现自己的服务并通过上述脚本；思考并发下为何必须原子更新，可用 `--delay-ms -20` 放大竞态来检验。

## 一些提示

这次作业允许牺牲一部分一致性达到更好的性能，demo中就使用了一个低频更新的纯内存 sqlite 作为缓存。

遇到瓶颈时，可以和AI讨论，看看是否存在一些更复杂的方案达到更好的性能。

Mac/Linux等系统会限制操作系统能打开的文件描述符，如果遇到系统提示文件描述符耗尽，可以通过

```bash
ulimit -Sn 65536
```

临时增加当前终端环境的 ulimit 数。不建议修改永久的配置。

execrise 目录下的 simulate_student.py 是为这个作业定制的客户端模拟程序，它会先访问 status或取页面，再访问 list（模拟status页加载list数据的逻辑），然后延迟100毫秒再lock，如果lock失败会再尝试。最后会输出统计结果。

因为 demo server 使用了内存数据作为缓存，牺牲了一致性，所以出现 409 （资源改写失败）是可以预期的，类比我们购买火车票的时候，可能支付的时候会提示刚刚选好的票已经售罄。这次作业我们可以在这个基础上尝试是否可以真正探索到我们自己的工作机的性能。

性能调优时，多和 AI 讨论。在我的这份代码中 AI 给出了很多重要的改进思路。

我最终使用的server启动命令
```bash
DEMO_SEATS=27000 uv run uvicorn demo_server:app --host 0.0.0.0 --port 19100 --workers 4
```

客户端命令
```bash
uv run simulate_student.py --users 30000
```

在我的电脑上，这个演示程序达到了7166左右的qps和1524的lock，对于python fastapi的生态，算是个满意的结果，但是我们也完全可以期待在静态、编译型的技术栈上获得更好的性能，甚至在当前技术栈上可能也仍然有调优的空间，期待你们的工作成果!

```plain
[mars:.../seat-distribution/exercise]$ uv run simulate_student.py --users 30000                                               (main✱)
2026-11-30 22:36:40.077 [开始] users=30000 座位=27000 空闲=27000 delay_ms=100 进程数=8 每进程并发上限=300
2026-11-30 22:36:43.350 [进度  10%] 用时 3.26s 完成 3140 未完成 26860
2026-11-30 22:36:45.798 [进度  20%] 用时 5.71s 完成 6114 未完成 23886
2026-11-30 22:36:47.821 [进度  30%] 用时 7.74s 完成 9075 未完成 20925
2026-11-30 22:36:49.853 [进度  40%] 用时 9.77s 完成 12148 未完成 17852
2026-11-30 22:36:51.481 [进度  50%] 用时 11.40s 完成 15080 未完成 14920
2026-11-30 22:36:52.903 [进度  60%] 用时 12.82s 完成 18121 未完成 11879
2026-11-30 22:36:54.316 [进度  70%] 用时 14.23s 完成 22029 未完成 7971
2026-11-30 22:36:55.335 [进度  80%] 用时 15.25s 完成 24006 未完成 5994
2026-11-30 22:36:57.361 [进度  90%] 用时 17.27s 完成 27000 未完成 3000
2026-11-30 22:36:58.169 [进度 100%] 用时 18.08s 完成 30000 未完成 0

2026-11-30 22:36:58.198 ================ 总统计 ================
2026-11-30 22:36:58.198 总用时 18.10s；座位占用 27000/27000（服务端 list，最迟 1s 延迟的 cache），成功响应 27000 个
2026-11-30 22:36:58.198 用户抢到座位 27000/30000；部分用户未抢到（座位不足）；座位已被抢光后退出
2026-11-30 22:36:58.198 系统 qps(全部请求) 7242.6（131092 次）；tps(成功 lock 写事务) 1491.7；lock 请求 42810（200=27000 409=15810）
2026-11-30 22:36:58.199 错误数 0（409 冲突按约定不计入）
2026-11-30 22:36:58.199 超卖核对：同一座位被多个用户成功锁定 0 个；服务端 status<0 座位 0 个 → 无超卖
```

---

## 进阶方案：OpenResty 服务端 + Go 客户端

demo_server 的 Python 版本在压测时有两个瓶颈：服务端（Python 进程处理 HTTP）和客户端（Python 压测脚本本身）。我们在这两端各换了一个更高效的实现，用来观察"换栈"的实际收益。

### OpenResty 服务端（`exercise/openresty/`）
status、list、lock 三个接口都在 nginx 进程内用 Lua 完成，不经过 Python：
- `lock`：用 `lua_shared_dict:add()` 原子占座（跨 nginx worker 共享，天然不会超卖）；已被占返回 409，同一 user 重复锁同一座位幂等返回 200，非法编号 404；
- `list`：worker 0 每秒重建一次预序列化的 JSON 快照（全量 / 仅空闲），其余 worker 直接读共享内存，响应最多滞后约 1 秒，支持 `?free=1`；
- `status`：静态 HTML（`status.html`），JS 加载后访问 list。

**持久化**：`lock` 先在共享内存里原子占座（响应不等磁盘），成功后入内存队列，worker 0 的定时器每 200ms 把队列批量（单事务多值 INSERT）写入 sqlite（WAL）。启动时从 sqlite 恢复已占座位，所以重启不丢数据；进程崩溃时最多丢失"尚在队列里未落盘"的那一小批（这是用一致性换性能，作业允许）。`GET /internal/stats` 可看落盘进度（`pending` 待落盘数、`persisted` 已落盘数）。sqlite 通过 LuaJIT FFI 直接调用系统的 `libsqlite3`（`lua_sqlite.lua`），无需额外 Lua 模块。

```bash
# 需要先安装 OpenResty 与 libsqlite3
#   macOS:  brew install openresty        （系统自带 libsqlite3）
#   Debian/Ubuntu: sudo apt install libsqlite3-0     RHEL/Fedora: sudo dnf install sqlite-libs
SEATS=27000 exercise/openresty/start.sh          # 启动：先停旧实例并清空旧 sqlite 状态，监听 19100；SEATS 缺省 300
SEATS=27000 exercise/openresty/start.sh --keep   # 启动但保留旧库（从 sqlite 恢复已占座位）
exercise/openresty/start.sh stop                 # 停止
```
- 数据库文件默认 `exercise/openresty/seat-openresty.db`，可用 `SEAT_DB` 指定；
- `conf/nginx.memory.conf` 是不落盘的纯内存对照版（重启即重置，对比持久化的开销用；启动命令把 `start.sh` 里的 `conf/nginx.conf` 换成它）；
- 端口 19100 被占用时先停掉 uvicorn；日志在 `exercise/openresty/logs/error.log`；
- 启动脚本已过滤 nginx 尝试默认日志路径产生的 `could not open error log file` 提示；
- Linux 上未实测：`lua_sqlite.lua` 依次尝试 `sqlite3`、`/usr/lib/libsqlite3.dylib`、`libsqlite3.so.0`，装了运行库一般能命中最后一个；
- 批量写入是同步 FFI 调用，会短暂占用 worker 0 的事件循环（27000 条规模下未观察到影响）。

### Go 客户端（`exercise/client-go/`）
与 `simulate_student.py` 同协议、同参数、同输出格式（status → list?free=1 → 100ms 延迟 → 随机选座 lock，抢到退出、409 重试；每 10% 输出进度，结束输出总统计与超卖核对）。每个用户一个 goroutine，单进程即可，不需要多进程。

```bash
cd exercise/client-go
go build -o simulate_student_go .            # 只需构建一次
./simulate_student_go --base-url http://127.0.0.1:19100 --users 30000
```
参数：`--users`、`--delay-ms`（默认 100）、`--concurrency`（同时在跑的用户数上限，默认 2000）、`--timeout`。选座时在 list 响应上单趟扫描随机选一个空闲座位（水塘抽样），避免完整解析 JSON。

### 实测对比（27000 座位 / 30000 用户，同一台 Mac）
| 客户端 → 服务端 | 总用时 | qps | tps | 错误 |
|---|---|---|---|---|
| Python → uvicorn（sqlite，4 worker） | 18.9s | 6423 | 1429 | 82 |
| Go → uvicorn（sqlite，4 worker） | 11.9s | 约 11200 | 约 2270 | 0~5 |
| Python → OpenResty | 13.9s | 10134 | 1935 | 116 |
| Go → OpenResty（纯内存） | 8.6s | 25933 | 3135 | 0 |
| Go → OpenResty + sqlite 批量异步落盘 | 8.1s | 约 19000~21000 | 约 3300 | 0 |

要点：
- 单独换客户端（Python→Go）qps 约 ×1.75，单独换服务端（uvicorn→OpenResty）约 ×2.3，两者叠加约 ×4，且不出现超卖；
- **压测客户端本身可能成为瓶颈**：Python 版必须用多进程才能压出上万 qps，并且在高并发建连时偶发 `ClientConnectorError`（与服务端无关，Go 版基本没有）；
- 以上每组只跑了 1~2 次，存在波动（尤其 Python 客户端），用于看量级，不是严格基准。

### 后续方向
- OpenResty 版可改为用 pgmoon 直连 PG 做条件 `UPDATE`，对比批量异步写 sqlite；
- 响应压缩在本机回环上收益有限（压缩与解压都吃 CPU），跨网络压测时才值得预压缩；
- PG 版（`demo_server_pg.py`）可用 `DEMO_PG_CACHE=0` 让 list 直接查 PG，对比内存 cache 的作用。
