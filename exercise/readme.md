# 作业要求：可扩展的订座系统

背景： [https://github.com/MarchLiu/seat-distribution](https://github.com/MarchLiu/seat-distribution)

## 环境准备和运行

- 为了基本的演示，需要在开发电脑中安装 Python 3.12+ ，有些操作系统会内置 Python，但是不建议直接使用系统自带的 Python，最好单独安装工作用的 Python，可以使用 conda 系统或者 uv，它们都是基于 Python 的venv工具栈再次打包的，更便于使用。
- 为了使用进阶的高性能示例，需要安装 go 和 openresty，分别选择最新的发布版即可
- 文中的讨论围绕 MacOS 和 Linux 环境，但是实践上并不依赖具体的操作系统，如果想要在windows上运行，可以要求 AI 读取文档，运行对应的windows版本。大部分需要的软件，windows上都有对应的install程序可以下载，还有一些可以从 choco 之类的在线安装服务中得到，专业的用户可以使用这类工具。

在一切开始之前，如果你的mac机中还没有homebrew，请安装它

```
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
```

为了简便，我们这里只介绍如何安装和使用uv，以此运行这里的python程序。如果你熟悉 python 的环境管理

### 安装 Python

在 mac 上，如果已经安装了 homebrew ，可以从 home brew 安装 uv。

```bash
brew install uv
```

也可以通过 uv 官网的在线命令安装

```bash
curl -LsSf https://astral.sh/uv/install.sh | sh
```

### 进入 Python 工作环境

对于 uv，它使用局部的项目管理策略，进入 seat-distribution 项目目录，执行 `uv sync`，它会根据项目定义下载必须的环境。

后面的演示我们会默认使用 uv 运行项目。


### 安装 go

go 同样也有多种安装渠道，对于 Mac 我们也推荐使用 homebrew

```bash
brew install go
```

### openresty

同样，优先从 homebrew 安装 openresty

```bash
brew install openresty/brew/openresty
```

## 订座系统：GUI界面和争取最高可扩展性能

### 一、核心任务

我们在课上已经讨论了事故的底层原理和修改方式，现在我们从 [Bootstrap 版本](https://github.com/MarchLiu/seat-distribution/tree/main/exercise/bootstrap) 的项目开始，在开发电脑上运行这个 300 人抢 300 座位的场景，分析问题，尝试修复错误，评估这个体系能达到什么容量。

这个过程，要充分的使用 AI ，让它提供具体的运行方案和分析过程。学会在讨论中让AI完成复杂的任务。

继续优化订座位系统，在**单台学生笔记本电脑**上运行，测试 **5 分钟内**能处理多少次典型的"用户看票 → 下单 → 成功获得票"的完整场景。 每个学生的笔记本电脑都不一样， 我们并不比拼谁的笔记本高级，而是要看学生是否能根据自己笔记本和技术栈的情况，做出理性的可扩展设计， 把这个系统推到它的工程极限，并分析效能瓶颈。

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

* 作业（一个你的代码仓库的 md 文件， 里面有各种步骤的描述）发给助教 @孙崇景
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
与 `simulate_student.py` 同协议、同参数、同输出格式（status → list?free=1 → 100ms 延迟 → 随机选座 lock，抢到退出、409 重试；每 10% 输出进度，结束输出总统计与超卖核对）。单进程即可，不需要多进程。

```bash
cd exercise/client-go
go build -o simulate_student_go .            # 只需构建一次
./simulate_student_go --base-url http://127.0.0.1:19100 --users 30000
```
参数：`--users`、`--delay-ms`（默认 100）、`--concurrency`（同时在跑的用户数上限，默认 2000）、`--timeout`。选座时在 list 响应上单趟扫描随机选一个空闲座位（水塘抽样），避免完整解析 JSON。

#### 并发模型：bounded worker pool（教学重点）

**「模拟 N 个用户」不等于「需要 N 个 goroutine」。** 客户端当前实现是固定数量的 worker goroutine（= `--concurrency`，默认 2000）+ jobs channel 分发用户任务：goroutine 总数恒为并发数级，与用户规模（可以大到 3 亿）完全解耦。

早期版本曾采用「每用户一个 goroutine + semaphore 限流」的写法。即便 semaphore 把同时在跑的请求压到 2000，3 亿用户依然意味着 **3 亿次 goroutine 创建与销毁**：每个 goroutine 至少一份初始栈（2~8KB）加调度元数据，海量短命 goroutine 持续制造 GC 扫描对象与调度器管理开销——它们绝大部分时间什么都不做，却每一轮 GC 都要被扫描、每一次调度循环都要被管理。这是 Go 初学者的经典陷阱：把「实体数量」和「并发度」混为一谈。并发度由 semaphore / worker pool 控制，与实体数量解耦——这本身就是服务端设计的镜像：nginx 用固定 worker 池服务任意数量的连接，而不是每连接一个进程。

改造要点（行为语义逐行不变：重试逻辑、delay_ms、exhausted 整体退出、进度与统计口径、超卖核对全部保持）：

1. 只 spawn `concurrency` 个 worker，每个 worker 持有复用 buffer，循环从 jobs channel 取用户编号执行完整用户流程；
2. feeder 顺序下发编号，座位抢光（noSeats）或 Ctrl+C 时停止下发——未下发的用户在旧模型中也只是检查一次标志便退出、除 done+1 外无可观察行为，wg.Wait() 后一次性补入 done，终态一致；
3. 共享统计（atomic 计数器、successes map）的写者从「用户数级」降到「并发数级」，锁竞争只会减少，无需改锁结构；
4. 附带优化：gzip.Reader 用 sync.Pool + Reset 复用（省每轮一次解压器分配），响应 buffer 按压缩态尺寸预估 Grow（文本清单 gzip 压缩比常 10x+）。

实测（bitmap 模式 / 10 万座位 / 10 万用户 / 并发 2000，同一台 Mac / Apple Silicon，bitmap-ttl 服务端，`/usr/bin/time -l`）：

| 客户端 | 峰值 RSS | 总用时 | qps | tps |
|---|---|---|---|---|
| 旧（每用户一 goroutine + sem） | 849.6 MB | 9.62s | 13657 | 10398 |
| 新（worker pool，2000 worker） | 707.0 MB | 8.81s | 14935 | 11349 |

内存 −17%、吞吐 +9%。10 万用户规模下差距已经可见；用户规模越大差距越明显——旧模型的 goroutine 创建/销毁 churn 随用户数线性增长，新模型恒为 2000 个 worker。注意表中内存大头其实是 HTTP 响应与 JSON 的分配垃圾（两种模型相同），worker pool 消除的是**随用户数线性增长的 goroutine churn**；用户规模到千万/亿级时，这才是决定性的。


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

---

## 大数据集变体：OpenResty 位图版（`exercise/openresty-bitmap/`）

上面的 OpenResty 版在座位数上到几十万时会撞上**三个结构性瓶颈**，它们与语言/框架无关，是「表示方式」选错了：

1. **JSON 快照装不下共享内存**：每座位 JSON 约 43 字节（`{"id":i,"number":"NNNNNN","status":s}`），27 万座位的 `all`+`free` 两份快照合计 >22MB，超出 `lua_shared_dict snap 16m` 容量，`set` 失败或被 LRU 逐出，list 端点返回空/脏数据；
2. **每秒 O(n) 全量重建快照**：worker 0 每秒 27 万次循环（string.format + 共享内存查 + 拼接 11.6MB 字符串 ×2），压测高峰期 5~15% 的 CPU 无法处理请求；
3. **客户端每轮重试全量下载 list**：27 万座时空闲清单也有 ~11MB/次，几万用户并发重试 = 带宽和 CPU 双重放大，客户端和服务端一起被拖垮。

位图版是针对这个场景的架构重写（**不是**对原版的修补），三个对应的设计决策：

| 瓶颈 | 原版做法 | 位图版做法 | 为什么 |
|---|---|---|---|
| 状态表示 | JSON 文本快照（43B/座） | 二进制位图（1bit/座） | 27 万座：11.1MB/份 → **33.0KiB 一份**，差 ~344 倍（三个数量级） |
| 快照维护 | 每秒 O(n) 全量重建两份 JSON | 位图即快照，占座只翻一个 bit | 没有「重建」这个动作，增量维护成本 O(1)/次 |
| 客户端选座 | 下载全量清单本地随机挑 | `POST /api/v1/lock_random` 服务端选座一步返回 | 清单大到下发本身成为瓶颈时，「挑选」必须下沉到数据所在一侧 |

### 新增 API（其余端点保持原版契约）

| 方法 | 路径 | 说明 |
|---|---|---|
| POST | `/api/v1/lock_random` | body `{"user":"u1"}`；服务端在空闲位图随机选座+原子锁定一步完成。200 `{"number":"235669","result":"success","code":0}`；抢光返回 409 `{"result":"exhausted"}` |
| GET | `/api/v1/stats` | `{"total":270000,"taken":30000,"free":240000,"bitmap_bytes":33750}` —— 大数据集下「还有没有座」只需要计数，不需要枚举 |
| GET | `/api/v1/bitmap` | 原始二进制位图（`ceil(n/8)` 字节，27 万座 33750 字节），bit=1 空闲；`/status` 页面演示用它 canvas 渲染，一座位一像素 |
| GET | `/api/v1/list` | 兼容契约但**大 n 拒绝全量**（400 + 指引）；`?from=&to=` 分页（跨度≤4096）供调试 |

### 原子性设计（这部分是教学重点）

`lua_shared_dict` 没有 CAS，位图整体的 get→改 bit→set 不是跨 worker 原子的。所以：

- **占座仲裁**仍然由 `seats` dict 的 `add()` 完成（nginx 层面原子，绝不超卖）——位图只是「哪里可能还有空位」的**最终一致**派生索引；
- 位图因并发丢更新残留假空位 → 仲裁失败时顺手清掉该 bit（**惰性修复**），宁可假空不可假占，座位绝不泄漏；
- 已占数用 `shdict:incr` 原子累计，`free = n - taken` 永远精确，与位图漂移无关；
- 实测验证：30 万用户并发抢光 27 万座位后，位图里空闲 bit 数 = 0，与 sqlite 落盘数完全一致（无泄漏、无超卖）。

### 运行与压测

```bash
SEATS=270000 exercise/openresty-bitmap/start.sh         # 启动（与原版完全对齐的用法）
cd exercise/client-go && go build -o simulate_student_go .
./simulate_student_go --users 300000 --mode bitmap      # bitmap 模式：走 lock_random，不下载清单
./simulate_student_go --users 30000                     # 缺省 list 模式：原版流程，行为不变（可压小座位数的 bitmap 服务端验证兼容性）
```

`--mode bitmap` 时每轮 = 100ms 延迟 + 一次 `POST /api/v1/lock_random`，不再 GET status/list；结束复核用 `/api/v1/stats` 计数。

### 实测对比（同一台 Mac / Apple Silicon，openresty/1.31.9.1，go1.25，均含 sqlite 批量异步落盘）

| 场景 | 总用时 | qps(全部请求) | tps(成功 lock) | lock 请求数 | 错误 |
|---|---|---|---|---|---|
| 27,000 座 / 30,000 用户：原版 + list 模式 | 7.32s | 24,030 | **3,686** | 58,666 | 0 |
| 27,000 座 / 30,000 用户：位图版 + bitmap 模式 | 1.57s | 18,504 | **17,228** | 29,000 | 0 |
| 270,000 座 / 300,000 用户：位图版 + bitmap 模式 | 13.93s | 19,523 | **19,379** | 272,000 | 0 |

解读：

- 同样 27,000 座位，tps 从 3,686 → 17,228（**~4.7 倍**）。注意 bitmap 模式的 qps 数字反而更低——因为每个用户全程只有 1~2 个请求（原版是 status+list+lock 三个起步，重试还要翻倍），**总请求量从 176,002 降到 29,000**。这正是教学要点：高 qps 不代表高效，qps × 每请求成本才是真实负载；
- 原版在 270,000 座位上**根本无法运行**（快照超出 snap 容量、每秒重建拖垮 worker 0、客户端每轮下载 11MB），所以对比表里大座位数一行只有位图版：13.93 秒抢光 27 万座，无超卖、sqlite 全量落盘；
- 位图版在 27 万座下的 qps/tps 与 2.7 万座基本持平——扫描 33KB 位图的成本不随座位数线性恶化（随机起点附近几乎总有空位），服务端选座的端到端成本是近似 O(1) 的。

### 内存算术（27 万座位）

| 表示方式 | 大小 | 量级 |
|---|---|---|
| JSON 快照单份（~43B/座） | ~11.1 MB | — |
| 原版 `all`+`free` 两份快照 | >22 MB | 超出 16MB snap 上限 |
| 位图（1bit/座） | **33,750 字节 ≈ 33 KiB** | 比 JSON 小 **~344 倍** |

注意一个诚实的边界：位图省掉的是「快照/下发」的开销，不是仲裁本身的开销——`seats` dict 仍是每座位一条永久 kv（27 万条 ~几十 MB；2700 万条理论上是 2.7~4GB）。这正是下一节 `openresty-bitmap-ttl` 要拆掉的内存墙。

### 什么时候该选哪个变体？

- **座位数 ≤ 几万、需要让客户端自己挑座**（如选座界面）：原版 openresty 足够，JSON 快照直观易调试；
- **座位数 ≥ 十万，或客户端不关心具体座位号只关心「给我一张票」**：必须位图版思路——紧凑表示 + 服务端选座 + 增量维护。这个架构选择先于任何语言/框架优化；
- 更一般的教训：**先观察数据量和访问模式的量级，再选表示方式**。当 n 大到「全量任何表示」都不可行时，API 设计本身必须改变（枚举 → 计数/采样/服务端代选），这不是性能调优，是架构决策。

---

## Python 位图变体：FastAPI + bigint 位图 + 服务端选座（`exercise/demo_server_bitmap.py`）

这一节回答的是一个单独的问题：**把 bitmap/服务端选座思想移植回 Python 技术栈，性能上限能到哪里**。
它不是要取代 OpenResty 变体，而是同一架构思想在 Python 上的对照实验。`demo_server.py` 保持不变。

### 实现要点

- 状态权威仍是 file-backed sqlite(WAL)：每个成交都在 `BEGIN IMMEDIATE` 写事务内执行条件
  `UPDATE ... WHERE id=? AND status>=1`，`rowcount=1` 才返回 200；位图不参与正确性仲裁，因此**零超卖不依赖位图新鲜度**。
- 每 worker 进程内用 Python 任意精度 int 做空闲位图：270000 座只占 **33750 B**。另维护 `array('I')` 空闲列表和 seat→slot 位置表；位图用于紧凑表示/导出，空闲列表用于 O(1) 随机选座。
- 新增 `POST /api/v1/lock_random`：服务端「随机选座 + 原子锁定」一步返回座位号，客户端不再下载全量 list。`/api/v1/stats` 给计数，`/api/v1/bitmap` 给原始二进制位图，`/status` 用 canvas 按 bit 渲染；`/api/v1/list` 与指定座位 `/api/v1/lock` 保持原契约，但 list 在大 n 下只是教学对照/调试口。
- 跨 worker 同步：本地候选在挑选时原子预留；其他 worker 成交的座位由后台线程沿 `(occupy_at,id)` 部分索引游标增量清除。同步重复清除幂等；同步慢只会产生假空位，随后被 sqlite 条件 UPDATE 纠正，不会产生超卖。
- 热路径默认启用**微批提交**（`BITMAP_BATCH=1`，批量 40/等待 1ms）：每 worker 一个写线程把最多 40 个独立条件 UPDATE 放进同一个 `BEGIN IMMEDIATE` 事务。响应仍等待本批 commit 后才返回，所以这不是 openresty 原版那种「内存先成交、异步落盘」；它只是把 sqlite 全局写锁的 begin/commit 固定成本摊薄，语义仍是同步持久化后确认。
- `BITMAP_BATCH=0` 可回到每请求一个事务的直写对照；`BITMAP_PROC_WLOCK=1` 可恢复 demo_server 式进程内串行写锁做课堂对照；`BITMAP_PICK=scan` 可强制使用纯 bigint 随机偏移扫描。

运行与压测：

```bash
python exercise/demo_server_bitmap.py --port 19100 --seats 270000 --workers 16 --db /tmp/pybit.db
cd exercise/client-go
./simulate_student_go --base-url http://127.0.0.1:19100 \
  --users 30000 --mode bitmap --concurrency 4000 --max-conns 4000
# 对照：直写单事务 / 纯 Python HTTP 栈
BITMAP_BATCH=0 python exercise/demo_server_bitmap.py --port 19100 --seats 270000 --workers 16
UVICORN_LOOP=asyncio UVICORN_HTTP=h11 python exercise/demo_server_bitmap.py --port 19100 --seats 270000 --workers 16
```

`--max-conns 4000` 是客户端侧保护：8000 裸并发在 macOS 回环上会出现 ephemeral port/建连抖动；把连接数封顶、让 goroutine 排队共享连接后错误消失。它不是服务端语义的一部分。

### 本机实测（2026-12-02，同一台 Mac / Apple Silicon 16 核，Python 3.12.11，FastAPI 0.165，uvicorn 0.55，go1.25 客户端）

#### 与原 Python list 版对比（270000 座）

| 服务端/模式 | 用户/并发 | 结果 | 流量与错误 |
|---|---|---|---|
| `demo_server.py` 原版 list | 300 / 300 | 1.17s 完成；qps 767.6，tps **255.9** | 客户端接收 **3.44GB**；错误 0；sqlite 复核 taken=300、status<0=0 |
| `demo_server.py` 原版 list | 3000 / 2000 | **180s 超时未完成**；66.6s 时只完成 900/3000 | 当时错误 61620；库中 taken=1000、status<0=0，服务端日志无异常 |
| `demo_server_bitmap.py` 直写（`BITMAP_BATCH=0`） | 30000 / 4000 | 6.26s 完成；qps=tps **4791.4** | lock 200=30000；错误 0；无超卖 |
| `demo_server_bitmap.py` 微批（默认） | 3000 / 2000 | 0.39s 完成；qps=tps **7653.4** | lock 200=3000；错误 0；无超卖 |
| `demo_server_bitmap.py` 微批（默认） | 30000 / 4000 | 2.64s 完成；qps=tps **11349.1** | lock 200=30000；错误 0；无超卖 |

原版 300 用户一行最能说明问题：**只锁 300 个座位，却传输了 3.44GB**。瓶颈不是 sqlite 写，而是每用户下载 11MB 级空闲清单、再客户端解析/拷贝。3000 用户时这个 O(n×users) 流量墙直接使实验无法在 180s 内完成；bitmap 模式每请求只有几十字节，架构差异远大于语言差异。

#### 并发、worker 与 Python 栈拐点（微批默认，270000 座 / 30000 用户）

| 变量 | 实测吞吐 |
|---|---|
| 并发 2000 / 16 workers | tps 10829.8 |
| 并发 4000 / 16 workers | tps **11560.7**（最终复跑 11349.1） |
| 并发 8000 / 16 workers | tps 10571.6 |
| 并发 16000 / 16 workers | tps 9557.4 |
| 并发 4000 / 8 workers | tps 9523.2 |
| 并发 4000 / 4 workers | tps 8748.3 |
| 并发 4000 / 1 worker | tps 3987.6 |
| 并发 4000 / 16 workers，强制 `asyncio+h11` | tps 7545.6 |
| 同上，`uvicorn[standard]` 自动 uvloop+httptools | tps **11349.1** |

读法：

- 这轮单机实验的甜点位在**并发约 4000、16 workers**；继续抬到 16000 并发反而下降，拐点已经出现。
- worker 数从 1→16 吞吐约 ×2.9，说明 Python 端必须靠多进程绕开单进程 GIL/事件循环/线程调度上限；单进程加线程不能线性扩展。
- `uvicorn[standard]`（uvloop+httptools）比纯 `asyncio+h11` 快约 **1.5×**。仓库依赖已改为 `uvicorn[standard]`；这不是业务优化，是 Python HTTP 栈本身的解析/事件循环成本。
- 批量不是越大越好：anyio 默认 40 线程时令 `batch_max_len` 精确卡在 40；把线程上限放宽到 256 后批长能到 64，但一轮实测反而降到 8523.5 tps。批量 128、等待 0.2ms 的变体也都在 9.3k~10.7k tps 区间。默认 40/1ms 是本机实测甜点；这些调参行均为单次运行，适合看量级，不是严格统计基准。

#### 满员压力与 OpenResty bitmap 对照（270000 座 / 300000 用户）

| 实现 | 总用时 | qps | tps | lock 结果 | 错误/一致性 |
|---|---|---|---|---|---|
| Python bitmap 微批 | **23.29s** | 11762.5 | **11590.8** | 200=270000，409=4001 | 错误 0；无超卖 |
| OpenResty bitmap（前文同场景） | **13.93s** | 19523 | **19379** | 抢光 270000 | 错误 0；无超卖 |
| OpenResty bitmap-ttl（前文回归） | **15.18s** | 19708 | **17789** | 抢光 270000 | 错误 0；无超卖 |

Python bitmap 微批达到 OpenResty bitmap 系的 **约 60% 吞吐**（或者说 OpenResty 仍快约 **1.6~1.7×**）。要强调口径差异：OpenResty bitmap 的热路径主要靠 nginx 共享内存原子仲裁，sqlite 批量异步落盘；Python 版每个响应仍等待 sqlite 权威事务 commit。Python 版语义更保守，性能更低是合理的。

满员后的三方一致性实测：`/api/v1/stats taken=270000, free=0`；`/api/v1/bitmap` 33750 字节中空闲 bit 数=0；sqlite `status<1` 行数=270000、`status<0`=0、number 无重复；压测服务端日志 Traceback/error 计数为 0。

### Python 栈的特殊发现

1. **bigint 位图很合适，但不是热路径瓶颈**：270000 位的随机偏移扫描微基准约 9.0μs/次，最低位提取约 12.3μs/次，清/置一个 bit（bigint 不可变、整只复制）约 1.9μs/次；`array('I')` 空闲表随机挑选约 0.13μs/次。11k tps 分摊到 16 个进程后，位操作远不是瓶颈；空闲表更快，但 bigint 作为导出/教学表示足够便宜。
2. **FastAPI/uvicorn 本身不是 2k 级瓶颈**：同一服务静态 `/status` 在 16 workers、并发 500 下实测约 **36.3k/s**。直写 lock 只有约 4.8k/s，主要卡在 sqlite 全局写事务周转与 Python 线程调度/交接，而不是 HTTP 解析。
3. **async 路由不能假装 sqlite 是 async**：bitmap 版只在 async 入口读几十字节 body，随后显式 `anyio.to_thread.run_sync` 执行同步 sqlite 事务；这修正了 `demo_server.py` 中 async 路由内直接阻塞事件循环的结构性矛盾。FastAPI 的 `def` 路由本质也是进线程池，差别不大，关键是别在事件循环里阻塞。
4. **进程内写串行锁可能反而是瓶颈**：`BEGIN IMMEDIATE` 已经是跨进程权威仲裁；demo_server 式 `_wlock` 会把每 worker 限成一次只有一个写候选。最终直写路径去掉了默认 `_wlock`、把候选挑选移到 BEGIN 之前、并用 rowid 更新，直写模式在本机达到 4791.4 tps（早期未优化轨迹约 2.1k~2.8k tps，多轮单跑有噪声）。
5. **最大杠杆仍是事务批量，不是位操作**：直写 4791.4 → 微批 11349.1 tps，约 **2.4×**。sqlite 裸多进程单行事务微基准在 270000 行表上约 12.7k tps；微批后的服务端已接近这个量级，但因为批量提交，理论上不再受单行 begin/commit 的同口径限制。
6. **Python 与 OpenResty 的差距主要不是「解释器慢」这么简单**：OpenResty 的多 worker 共享内存 dict 是天然跨进程原子仲裁器；Python 多 worker 没有等价物，sqlite 是现成但昂贵的共享仲裁器。若想像 openresty 原版一样跳过 sqlite 热路径，需要另写共享内存/IPC 仲裁并处理崩溃一致性，本变体没有这么做。

### 诚实边界与遗留问题

- 每 worker 都有一份索引：270000 座约位图 33KB + 空闲表/位置表约 2.2MB；16 workers 约 35MB。比 JSON 快照便宜两个数量级，但仍是 O(workers×seats)。
- `/api/v1/list` 保留契约但仍是 O(n) Python 循环生成，270000 座下单次约 11MB；它只是对照/调试口，不是热路径。
- 每 worker 的增量同步会各自读取同一批成交行，同步读总量是 O(workers×taken)；靠部分索引避免扫空表。高压下这不是主要瓶颈，但超大成交量仍值得做共享快照或更粗粒度批量读取。
- 微批 commit 阶段若发生罕见错误，本地候选按「宁可泄漏、不可重卖」保守处理；sqlite 仍是权威，零超卖不依赖这个索引。该路径本轮压测未触发（`batch_errors=0`）。
- 所有数字来自同一台 macOS 开发机的少量单轮运行，适合判断量级与结构瓶颈；不要当作跨平台严格 benchmark。

---

## 内存墙破解变体：OpenResty 位图 + TTL 宽限期版（`exercise/openresty-bitmap-ttl/`）

上一节最后那个「诚实的边界」不是理论问题：`openresty-bitmap` 的位图把快照压缩到了 1bit/座，但占座仲裁仍是**每座位一条永久 kv**。按 shared dict 每条 kv 约 100~150B 估算，2700 万座全满是 **2.7~4GB** 量级，远超 `seats 64m`；`SEATS=27000000` 实测启动后路由 404（18:17 的 error.log 实证）。也就是说，原 bitmap 变体打破的是「快照/下发」墙，没有打破「仲裁凭证」墙。

`openresty-bitmap-ttl` 的破解方法是把 kv 从「永久事实」降级为「宽限期仲裁凭证」：

1. lock 先查 bitmap：bit 已占 → 直接 409，不碰 kv；
2. bit 空闲 → `seats:add(num, owner, exptime=T)` 原子仲裁（默认 `T=1s`，`SEAT_TTL` 可配）；
3. add 成功后在**同一个 Lua 请求内**翻转 bitmap bit；add→flip 之间不调用网络、磁盘、`ngx.sleep`、cosocket 等会 yield 的 API；
4. kv 不主动删，T 到期后由 shared dict 自动失效；worker 0 若平台支持还会定期 `flush_expired()` 回收已过期内存。

kv 的责任期只有「仲裁成功 → 位图发布」这一段。位图一旦发布，之后所有 worker 都靠 bit 拒绝重复占座，kv 是否还活着无关紧要。因此 kv 存活量约等于 `T 秒内的成交量`：20k lock/s × 1s ≈ 20k 条 × 100~150B ≈ 2~3MB。内存复杂度从 **O(座位数)** 变成 **O(吞吐 × T)**。

### 正确性时序与翻转互斥

座位在 `t0` 被 `seats:add` 仲裁，`t1` 翻 bit（同请求内紧随），kv 最晚 `t1+T` 过期。另一 worker 在 `r` 读位图、`a` 发起 add，`r→a` 只是几条 CPU 指令：若 `r>t1`，它看见 bit 已占直接 409；若 `r<t1`，则 `a<t1+微秒 ≪ t1+T`，原 kv 必然还活着，`add` 正确失败。错误重卖要求「kv 已过期」和「位图仍是旧值」同时成立；`T=1s` 相对微秒级竞态约有 **6 个数量级**安全边际。T 的安全下界因此不是吞吐，而是必须远大于单请求内读位图→add 的最大 CPU 间隔。

多 worker 翻转同一 bitmap 区域时，`get→改 bit→set` 不是原子的：两个 worker 翻**不同座位、同一 shard**可能互相覆盖丢更新。ttl 变体把 bitmap 切成 4096B shard（每 shard 32768 座；2700 万座 = 824 shards），并用 OpenResty 自带 `lua-resty-lock` 包住「读 shard → seats:add → 翻 bit → 写回 shard」。锁等待只发生在进入临界区前，不在 add→flip 之间。选择锁而不是「写后读回、被冲掉则重翻」，是因为锁把正确性变成局部可推理的临界区；实测也没有造成吞吐瓶颈（见下）。分片还避免每次 lock 复制 2700 万座的一整只 3.4MB blob——翻 bit 只复制 4KB。

### 崩溃语义（本变体唯一需要诚实面对的重售窗口）

若 worker 恰好在 `seats:add` 成功与翻 bit 之间崩溃：kv 残留最多 T 秒后消失，bit 没翻，座位重新看起来空闲，可能被另一个用户锁走。严格说原用户通常还没收到响应（本实现先翻 bit 再返回 200），但从「系统内部已成交、客户端结果不确定」的最坏口径看，这就是本方案唯一的超卖/重售风险窗口。窗口只有几条 Lua 指令（纳秒~微秒级），还要求 worker 恰好此时崩溃。原 kv 永存方案在同样位置的崩溃不会让座位重售，但会让座位**永久浪费**；新方案把它换成「极小概率重售」。把响应放在翻 bit 之后，能把窗口压缩到「翻转后、响应前」——那时崩溃只是结果不确定/座位浪费，不会再重售。哪个代价更可接受没有标准答案，是教学讨论点。

### 与 sqlite 持久化 / `--keep` 的关系

lock 成功后仍把 `座位号|owner` 放入内存队列，worker 0 每 200ms 批量写 sqlite。队列条目自带 owner，**不读取 seats kv**，所以 kv 过期不影响落盘。`--keep` 恢复只从 sqlite 重建 bitmap 与计数，绝不把历史成交重新灌回 seats kv——否则恢复 2700 万座时会把内存墙原样搬回来。2700 万座、10 万已占行的 `--keep` 实测重启约 **1.07s**，恢复后 `taken=100000`，已占座位重锁 409，`/internal/kv live_kv=0`。

### 实测（2026-12-01，同一台 Mac / Apple Silicon，openresty/1.31.9.1，go1.25，16 workers，T=1s）

| 场景 | 结果 |
|---|---|
| **2700 万座打墙** | 启动成功，`/api/v1/stats` 返回 `total=27000000, bitmap_bytes=3375000, shards=824`；`lock_random` 与指定 `lock` 均 200 |
| 2700 万座 / 10 万用户 / 并发 2000 | **5.10s** 完成，qps=tps **19,594**，lock 200=100,000、409=0、错误=0，客户端复核**无超卖** |
| 三方一致性 | 压测结束 `stats.taken == sqlite count == bitmap 已置位数 == 100000`，`pending=0` |
| kv 存活数证据 | 压测中 t+1.5s `live_kv=19963`、t+3s `live_kv=19787`，正好稳定在 `吞吐×T≈19.6k×1s`；`seats used_space≈2.64MB`（折算约 **132B/条**，落在 100~150B 估算内） |
| 内存证据 | 2700 万座启动后 master+16 workers 的 footprint 累加约 **184MB**（压测后约 **193MB**；共享页在每 worker 中可能被重复计入，因此这是保守上界），对照原方案 2700 万条永久 kv 的 **2.7~4GB** 理论需求 |
| 270000 座 / 300000 用户回归 | ttl 版 **15.18s**、qps 19,708、tps 17,789、零超卖；原 bitmap 变体同场景 13.93s、qps 19,523、tps 19,379。总时间慢约 9%，代价来自 shard 锁与 4KB shard 写回，尤其接近抢光时 409 重试增多 |
| 同 shard 翻转压力 | `test/edge.sh` 对同一 shard 96 个不同座位并发 lock，全部 200，`taken/list/sqlite` 一致，无丢失翻转 |
| `--keep` / 日志 | edge 与 2700 万恢复均正确；各轮 `error.log` Lua `[error]` 计数为 0 |

运行与测试：

```bash
SEATS=27000000 exercise/openresty-bitmap-ttl/start.sh        # 默认 19100；PORT=19133 可并行实验
SEATS=27000000 exercise/openresty-bitmap-ttl/start.sh --keep # 从 sqlite 重建 bitmap，不重建历史 kv
exercise/openresty-bitmap-ttl/test/edge.sh                   # TTL/409/同 shard 翻转/--keep
SEATS=270000 USERS=300000 exercise/openresty-bitmap-ttl/test/stress.sh
```

观测接口：除原有 `/internal/stats` 外新增 `/internal/kv`（flush 已过期 kv 后枚举数字键，给出 `live_kv` 精确数；O(在途 kv)，只用于验收/教学观测）。`SEAT_TTL` 默认 1s，调小前必须理解上面的时序下界。

### 三个位图相关变体怎么选

| 变体 | 权威/仲裁 | 内存复杂度 | 优点 | 代价/风险 |
|---|---|---|---|---|
| `openresty-bitmap` | seats 永久 kv + 整只位图派生索引 | kv **O(座位数)** | 结构最简单，270k 回归最快 | 2700 万座撞 kv 内存墙 |
| `openresty-bitmap-ttl` | TTL kv 负责宽限期仲裁，bitmap bit 是长期事实 | kv **O(吞吐×T)** + bitmap O(座位数/8) | 2700 万座实测可跑，外推到 3 亿座只需 bitmap ~37.5MB + 热 kv MB 级 | 极窄崩溃窗口有重售语义；分区锁/写回带来约 9% 回归成本 |
| `openresty-sqlite-bitmap` | sqlite 是唯一权威，worker 位图是同步副本 | 位图 O(座位数/8)/worker + sqlite 索引 | 原生持久化与客户端 list 兼容，崩溃语义最保守 | sqlite 写路径与同步副本更复杂，吞吐/延迟受 sqlite 与同步周期影响 |

---

## 变体：OpenResty sqlite 仲裁 + 每 worker 位图副本（`exercise/openresty-sqlite-bitmap/`）

**架构**：多 worker；lock 直接对 file-backed sqlite(WAL) 做单条原子
`UPDATE seat SET owner=?,locked_at=<SQL 内取毫秒时间> WHERE number=? AND locked_at IS NULL`（changes()==1 → 200，0 行 → 409，越界 → 404），sqlite 是唯一权威。
座位表预填全部座位行，`locked_at` 默认 NULL，带部分索引 `WHERE locked_at IS NOT NULL`（索引只随成交量增长）。
每个 worker 在自己的 Lua 内存里有一份位图副本和游标，自己的 timer（默认 100ms）执行
`SELECT number,locked_at FROM seat WHERE locked_at >= :cursor ORDER BY locked_at,number LIMIT 20000`（闭区间、按页、页间让出事件循环）；
每秒一次"深扫"带 2s 回看窗口兜底时钟回拨；游标只前进，失败（BUSY）不推进。list 响应按每 4096 座分块预序列化，只重建被修改的块，限流 200ms。
API（status/list?free=1 全量/lock）与原版兼容，client-go 默认模式零修改。

运行：`SEATS=900000 exercise/openresty-sqlite-bitmap/start.sh [--keep|stop]`；边界测试：`exercise/openresty-sqlite-bitmap/test/edge.sh`。
`--keep` 时 SEATS 变大会补行，变小会删除超出范围的空闲行（已锁行保留但被忽略）。

### gzip 预压缩与优化轨迹（第 2 轮，实测，Mac 16 核 128GB，openresty 1.31.9.1，go1.25）

**设计**：list 缓存重建时在后台（块间 `ngx.sleep(0)` 让出）用 LuaJIT FFI 调 zlib，把每个 4096 座块压成 *raw deflate 片段*（`Z_SYNC_FLUSH`，字节对齐、独立字典），并记录明文 crc32/长度；
整体输出 = 10 字节 gzip 头 + 各片段 + 终止块 + `crc32_combine` 得到的 trailer，即**单个 gzip member**，重建只重压被修改的块。明文数组与 gzip 数组作为同一个"快照"对象整体换引用，请求拿到的永远是同一快照的两种编码，不会出现不一致。
请求带 `Accept-Encoding: gzip` → 直接输出缓存的 gzip 字节（`Content-Encoding: gzip`、`Vary`、`Content-Length`）；否则输出明文（行为同前）。压缩级别 `GZ_LEVEL`（默认 3；0 关闭）。
*为何不用"多 member 串联"*：RFC1952 允许，`gzip -d` 可解，但实测 `curl --compressed` 只解出第一个 member（响应只剩 1 字节），所以改用上面的单 member 方案（解压后与明文逐字节一致，`curl --compressed` 与 `gzip -dc` 均已 `cmp` 验证）。
*为何不用 nginx `gzip on`*：它是每请求现压，不符合"压一次"；本变体没有采用，也**未做 gzip on 的对照压测（未测）**，只有下面的 gzip 命令行单次耗时作为"现压一次"的代价量级。
client-go 默认 `DisableCompression: true`（不发 Accept-Encoding），所以默认压测其实从未走压缩；本轮加了**向后兼容的 `-gzip` 开关**（默认关，默认行为不变；开启时 Go 自动带 gzip 并透明解压），对其他变体零影响。

**压缩级别对照**（270000 座 list 明文 11,388,898 B；gzip 命令行单次压缩耗时，实测一次，非 FFI 内测）：

| level | 压缩后字节 | 压缩率 | 单次耗时 |
|---|---|---|---|
| 1 | 1,292,753 | 11.3% | 0.02s |
| 3 | 1,292,187 | 11.3% | 0.03s |
| 6 | 1,343,158 | 11.8% | 0.05s |
| 9 | 1,318,303 | 11.6% | 0.17s |

座位 JSON 极度规则，level 1~3 已到压缩率平台，更高级别只增 CPU；选 level 3。单个 4096 座块压缩是亚毫秒级，不会长时间阻塞事件循环。
线上 FFI 路径（单 member 拼接）270000 座：全量 1,296,496 B（11.4%），因分块独立压缩略大于整体压缩 1,292,187 B（差 0.3%）；900000 座：38,478,898 → 4,381,880 B（11.4%，压缩率 8.8×）。

**优化轨迹**（固定 client-go 默认流程；同一台机器，服务端 16 worker；每步一行）：

| 步骤 | 270000座/30000用户/并发2000 | 900000座/10000用户/并发500 |
|---|---|---|
| R1 基线：明文，无压缩（上一轮） | qps 695，tps 228，552 个 list 超时 | qps 265，tps 88 |
| R2 明文复测（本轮同代码、无 -gzip） | qps 746.7，tps 244.6，507 个 list 超时，0 超卖，122.6s | qps 265.7，tps 88.4，0 错误，113.1s |
| + 预压缩缓存，客户端 `-gzip` | qps 708.9，tps 228.3，1279 错误(944 EOF + 333 超时)，131.4s，0 超卖 | qps 222.3，tps 74.1，0 错误，135.0s |
| 270000 座 / **100000 用户** / 并发2000 / `-gzip`（上轮明文 15 分钟只完成 10%） | qps 798.9，tps 261.5，382s **全部完成**，1510 个 list 错误(832 EOF + 678 超时)，0 超卖 | - |

**诚实结论**：
- 回环网络上 gzip **没有提速**：客户端要解压 11MB~38MB，CPU 吃掉了省下的拷贝（900000 座下 tps 88→74 反而下降；270000 座在噪声范围内且错误更多）。瓶颈在**客户端**（Go 解压 + 逐字节扫描 JSON 选座）与 list 的全量传输，不在服务端。
- 单次 list（270000 座，curl，本机回环）：明文 11,388,898 B 约 3.7~5.5ms；`--compressed` 1,385,924 B（该数为未经本轮单 member 重构前的响应，当时与现在差异在 5% 内）约 5.0~5.4ms；回环下没有带宽成本，所以端到端时间持平。
- gzip 的价值在**跨网络/受带宽限制**的场景：字节数缩小到 11.4%（8.8×）。本机无法测，**跨真实网络收益：未测**。CPU 换带宽：服务端不再每请求现压（只在重建时压一次），代价由客户端解压承担。
- 旧结论"回环压缩收益有限"对本变体依然成立（数据如上）；但原因是客户端解压而非服务端压缩，预压缩让服务端侧压缩开销≈0。
- 100000 用户在 270000 座下 382s 完成（上轮 15 分钟仅 10%）——但注意这是 270000 座的 list（11.4MB），不是 900000 座；而 gzip 与否的对照需另跑（上轮明文的 10 万用户跑的是 900000 座，规模不同，不可直接比较）。**1000000 用户：未尝试**（10 万用户已有 ~1500 个 list 错误且 list 总流量约 1.1TB 量级；在预算表中 100 万用户的 list 总流量为 17.7TB，推算不可行）。

**内存账**（`/usr/bin/footprint -p <pid>`，macOS 的 ps 被沙箱禁用，改用它）：

| 规模 | 每 worker footprint | 16 worker 合计 |
|---|---|---|
| 270000 座（压测后，gzip 开） | 81~112 MB，典型 ~98 MB | ≈1.6 GB（累加：112+99+92+93+102+98+96+102+98+98+99+99+100+102+81+95 MB） |
| 900000 座（压测后，gzip 开） | 191~223 MB（worker0 501 MB，含启动期峰值） | ≈3.7 GB（501+214+220+191+223+217+217+216+213+198+194+192+209+215+191+204 MB） |

每 worker 持有：明文 all+free（900000 座约 38.5MB+≈19MB）+ gzip all+free（约 4.4MB+≈2.2MB）+ 块缓存（块级明文/gzip 的副本，同量级）+ 位图 112KB。gzip 缓存增量约占明文缓存的 11%。16GB 服务器：900000 座 ≈4GB 量级（16 worker），**可行**；128GB 开发机宽裕。以上为实测 footprint，不含内核 socket 缓冲。

**同步通信量**（900000 行，实测）：

- 空转周期：`WHERE locked_at >= :cursor` 走部分索引，返回 0 行，约 0.004~0.06ms（Python 直连计时）；服务端 16 worker 空转 562 次共 24ms（≈0.04ms/次）。
- 同口径"每周期全表扫描"：`SELECT number FROM seat WHERE locked_at IS NULL` 返回 900000 行约 218ms；全表 `SELECT number,locked_at` 约 249ms。增量比全扫描便宜 3~4 个数量级，且数据量由成交量而非座位数决定。
- 有成交时：270000 座/10 万用户压测累计每 worker 拉取行数见 `/internal/stats`：worker0 `sync_rows=7,442,518`（65,496 次轮询，含每秒一次 2 秒回看窗口造成的重复读：约 74 倍于 10 万行成交，重复读是 OVERLAP 的代价，单轮最大 157ms）；30000 用户时 1,518,138 行/15,555 次，单轮最大 72ms。`busy_sync=0`、`busy_lock=0`。
- 单周期数万行大批量增量：20000 行/页，页间 `ngx.sleep(0)` 让出事件循环；压测中最大单轮同步耗时 72~157ms（含让出，非连续阻塞）。预填 90 万行约 0.5s（上轮）。

**SQLITE_BUSY 真实竞争测试**（`test/busy.sh`，python 在后台 `BEGIN IMMEDIATE` 持有写锁 1.5s / 4s）：
并发 31 个 lock 在持锁期间发出，释放后全部 200（`busy_lock` 增长约 6500 次非阻塞退避，`busy_giveup=0`）；持锁期间同步游标冻结不前进；`busy_sync=0`（WAL 读不被写锁阻塞）；
持锁 4s（> 约 2s 重试预算）时 lock 返回 200 或 503，释放后恢复；库中已锁行数与 200 响应数一致（无超卖），list 与库一致，error.log 无 `[error]`。
**该测试发现并修复了第 1 轮的真实 bug**：`take()` 在 BUSY 退避的 `ngx.sleep` 让出期间，同 worker 的其他请求复用同一个 prepared statement 并覆盖绑定，导致用户 A 实际锁到用户 B 的座位（表现：200 响应数 2、409 29，库里只有 4 行锁定）。修复：每次 `step` 前重新绑定（bind→step 间无让出点）。第 1 轮的 test 6 为误报，已被 busy.sh 取代。
正常压测下 `busy_lock=0`（`SQLITE_BUSY_MS=0` + WAL + 单语句事务，写争用极低）。

**409 率随占座率变化**：`/internal/stats` 新增 `occ` 分档（<25/<50/<75/<90/<99/<100/=100%；占座率取自接收请求的 worker 副本，是近似）。
270000 座/30000 用户占座率始终 <25%：200=30000 / 409=183~194（0.6%）。270000 座/10 万用户：占座率 <25%：200=67,531/409=495（0.7%）；25~50%：200=32,469/409=326（1.0%）。更高占座率（≥50%）的分档**未测**（用户数 ≤ 座位数×0.4）；预算模型（见下）的推算是占座越高 409 越多。

**全量 list 的流量诊断：38MB × N 用户 = 3.8TB**
- 90 万座 `list?free=1` 单次响应 38,478,898 B（实测，≈38.5MB）。
- 默认客户端每个用户每次尝试都是 status→list→lock，每次完整拉一次 list。10 万用户（场景举例，不在预算章节的典型档位里）：38,478,898 × 100,000 = 3,847,889,800,000 B ≈ **3.85 TB**（python 重算：3.8478898 TB）；重试 k 次则乘 k，409 重试会放大。
- 实测佐证：R1 在 900000 座/10 万用户 15 分钟只完成 10%、qps≈78，`busy_sync=0`、同步单轮 20~52ms —— 瓶颈是响应体传输/拷贝，不是 sqlite 或同步。
- 回环也不免费：数据仍要经内核 socket 缓冲区与 memcpy（服务端写出 + 客户端读入 + 客户端解析 JSON）。
- 对比 bitmap 变体：`lock_random` 不下载清单，每请求约几十字节（预算脚本取头 150B+体 50B=200B），10 万用户 ≈ 100000 × (200+245)B ≈ 44.5MB（预算脚本 bitmap 模式对 U=100 万为 445MB，同公式）；3.85TB / 44.5MB ≈ 8.6×10⁴，约 **5 个数量级**。
- 缓解路径：

| 方案 | 效果 | 状态 |
|---|---|---|
| gzip 预压缩 | 体积 ×0.114（900000 座 38.5MB→4.38MB，实测）；回环无提速，跨网络收益未测 | 本轮已实现 |
| ETag/304 | 整体校验；抢座期列表几乎每次都变，命中率低，预期收益有限 | 未做、未测 |
| `?since=` 增量 | 只下发变化部分，理论上把 list 流量从 ∝U² 降到 ∝U | 待实测（后续轮次） |
| 服务端选座（bitmap 变体） | 每请求几十字节 | 已有（API 变了） |

### 典型场景预算：用户数 : 座位数 = 10 : 9

工具：`python3 exercise/budget.py --all --seed 42`（纯标准库；单个档位 `python3 exercise/budget.py <U> [--mode list|bitmap|incremental] [--minutes 5] [--json]`；自检 `--selftest`，含"公式字节数与逐座位拼出的真实 JSON 长度一致"、"900000 座=38,478,898 B 与实测一致"）。
**以下全部为公式模型/模拟，不是实测**（唯一的实测点见"实测对照"列，仅作参照，未用于校准模型）。
模型：S=int(0.9U)；每个用户尝试 status→list?free=1→(100ms)→lock，200 结束、409 整轮重试，座位抢光后 list 为 `[]` 即退出（≈U−S 个用户抢不到）；
并发批模型（上限 2000）：同批用户看到同一份空闲清单随机选座，碰撞→409→下一批，空闲越少碰撞越多（尾部效应）。U≤1e5 为 Monte Carlo，更大档位用期望递推，波动由 1e5 的相对σ外推（近似）。
座号位宽按 `%04d`（i≥10000 即位数）；头开销假设请求 200B/响应 150B；status 响应体 1119B（status.html 实测）。注：脚本算得的 900000 座 list=38,478,898 B 与第 1 轮实测**一致**（诊断小节与此同源，无需修正）。

```
来源：公式模型/模拟（seed=42，并发2000，delay 100ms，头开销 请求200B/响应150B），非实测。

| U | S | 位宽 | 单座JSON(最大)B | list all | free起点 | free均值≈ | attempt总数(均值,P5~P95) | 409数(均值) | 总请求(均值) | list总流量(均值) | k=1/2/5 下界 | bitmap总流量 | db估 | 共享位图 | 实测对照 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 300 | 270 | 4 | 37 | 10.15 KB | 10.15 KB | 5.08 KB | 501 (463~523) | 231 | 1.56e+03 | 4.43 MB | 1.52 MB/3.05 MB/7.61 MB | 133.50 KB | 5.32 KB | 34 B | 推算 |
| 3000 | 2700 | 4 | 38 | 104.19 KB | 104.19 KB | 52.10 KB | 4637 (4574~4944) | 1937 | 1.45e+04 | 312.33 MB | 156.29 MB/312.58 MB/781.46 MB | 1.33 MB | 53.21 KB | 338 B | 推算 |
| 30000 | 27000 | 5 | 40 | 1.09 MB | 1.09 MB | 542.95 KB | 33900 (32000~34000) | 6900 | 1.08e+05 | 17.04 GB | 16.29 GB/32.58 GB/81.44 GB | 13.35 MB | 532.07 KB | 3.38 KB | 推算 |
| 300000 | 270000 | 6 | 42 | 11.39 MB | 11.39 MB | 5.69 MB | 280000 (280000~280000) | 10000 | 9e+05 | 1.58 TB | 1.71 TB/3.42 TB/8.54 TB | 133.50 MB | 5.32 MB | 33.75 KB | 实测 U=30000,并发2000: qps≈695~747,tps≈228~245(gzip关/开) |
| 1000000 | 900000 | 6 | 42 | 38.48 MB | 38.48 MB | 19.24 MB | 910000 (910000~910000) | 10000 | 2.93e+06 | 17.71 TB | 19.24 TB/38.48 TB/96.20 TB | 445.00 MB | 17.74 MB | 112.50 KB | 实测 U=10000,并发500: qps≈265,tps≈88 |
| 3000000 | 2700000 | 7 | 44 | 119.28 MB | 119.28 MB | 59.64 MB | 2712000 (2712000~2712000) | 12000 | 8.74e+06 | 162.93 TB | 178.92 TB/357.84 TB/894.59 TB | 1.33 GB | 53.21 MB | 337.50 KB | 推算 |
| 30000000 | 27000000 | 8 | 46 | 1.25 GB | 1.25 GB | 623.39 MB | 27014000 (27014000~27014000) | 14000 | 8.7e+07 | 17.00 PB | 18.70 PB/37.40 PB/93.51 PB | 13.35 GB | 532.07 MB | 3.38 MB | 推算 |
| 300000000 | 270000000 | 9 | 48 | 13.01 GB | 13.01 GB | 6.50 GB | 270016000 (270016000~270016000) | 16000 | 8.7e+08 | 1.77 EB | 1.95 EB/3.90 EB/9.76 EB | 133.50 GB | 5.32 GB | 33.75 MB | 推算 |

| U | 5分钟最小QPS(均值/P95) | 最小TPS | 最小带宽 MB/s (均值/P95) | Gbit/s(均值/P95) | 首轮突发峰值QPS(10%窗) | 客户端时长下界(s) | 可行性 |
|---|---|---|---|---|---|---|---|
| 300 | 5.2/5.4 | 0.9 | 0.0/0.0 | 0.000/0.000 | 30 | 0 | 可行(原版 openresty 即可) |
| 3000 | 48.4/51.4 | 9.0 | 1.1/1.1 | 0.008/0.009 | 300 | 0 | 可行(原版 openresty 即可) |
| 30000 | 359.0/360.0 | 90.0 | 56.9/57.0 | 0.455/0.456 | 3000 | 1 | 可行(原版 openresty 即可) |
| 300000 | 3000.0/3000.0 | 900.0 | 5259.3/5260.9 | 42.075/42.087 | 30000 | 9 | 可行(openresty-sqlite-bitmap；原版 snap 16m 在 ~27 万座附近到顶) |
| 1000000 | 9766.7/9766.7 | 3000.0 | 59038.0/59047.7 | 472.304/472.381 | 100000 | 29 | 可行但吃力(用 openresty-sqlite-bitmap+gzip；原版 16m shared dict 装不下) |
| 3000000 | 29120.0/29120.0 | 9000.0 | 543102.5/543154.2 | 4344.820/4345.233 | 300000 | 87 | 可行但吃力(用 openresty-sqlite-bitmap+gzip；原版 16m shared dict 装不下) |
| 30000000 | 290140.0/290140.0 | 90000.0 | 56665419.8/56667125.4 | 453323.359/453337.004 | 3000000 | 871 | 勉强/不推荐(16 worker 各缓存 all+free 超 16GB 的一半；单响应过大)→ bitmap-ttl 或增量 |
| 300000000 | 2900160.0/2900160.0 | 900000.0 | 5908760835.9/5908817077.9 | 47270086.688/47270536.623 | 30000000 | 8701 | 不可行(单次 list ≥ LuaJIT 2^31 字符串上限，且超单进程/单响应合理范围)→ bitmap-ttl 服务端选座/增量 |

| U | 倍数 | 总请求(均值) | list总流量(均值) | 流量倍数 | 单次list(all) |
|---|---|---|---|---|---|
| 300 | - | 1.56e+03 | 4.43 MB | - | 10.15 KB |
| 3000 | ×10 | 1.45e+04 | 312.33 MB | ×71 | 104.19 KB |
| 30000 | ×10 | 1.08e+05 | 17.04 GB | ×55 | 1.09 MB |
| 300000 | ×10 | 9e+05 | 1.58 TB | ×93 | 11.39 MB |
| 1000000 | ×3 | 2.93e+06 | 17.71 TB | ×11 | 38.48 MB |
| 3000000 | ×3 | 8.74e+06 | 162.93 TB | ×9 | 119.28 MB |
| 30000000 | ×10 | 8.7e+07 | 17.00 PB | ×104 | 1.25 GB |
| 300000000 | ×10 | 8.7e+08 | 1.77 EB | ×104 | 13.01 GB |

注: 3亿档 list all = 13.01 GB，LuaJIT 字符串上限 2^31-1=2.15 GB。流量倍数在 ×10 档间约 ×100 即 ∝U²(S 增大使 list 变大，且每用户拉一次)。
```

核心结论（来源：上表，公式模型）：
1. **请求数 ∝ U**（总请求 ≈ 2.9×U），但**全量 list 总流量 ∝ U²**（list 大小 ∝ S ∝ U，且每个用户至少拉一次）：表中 U 每 ×10，流量约 ×55~×104（碰撞项使小档偏离，大档趋近 ×100）。
2. 5 分钟内完成所需的**最小带宽**随档位飞涨：30 万用户 ≈42 Gbit/s，100 万用户 ≈472 Gbit/s，3 亿用户 ≈47 Pbit/s 量级——远超单机网卡，全量 list 模式的天花板是带宽而非 qps。
3. **3 亿档不可行**：单次 list≈13.0GB，超过 LuaJIT 字符串 2^31−1≈2.15GB 上限（LuaJIT 限制，来源：LuaJIT 字符串长度为 32 位）、远超单 worker 内存与单个 HTTP 响应的合理范围；16 worker 各缓存 all+free 更是超过 16GB 服务器，128GB 开发机也不够（6 的 ×16×1.5）。必须改用 bitmap-ttl 的服务端选座，或增量协议。3000 万档（单次 1.25GB）同样不推荐。
4. 推荐：U≤3 万→原版 openresty（≈27 万座以内）；30 万→openresty-sqlite-bitmap（+gzip，若有网络带宽限制）；100 万、300 万→openresty-sqlite-bitmap+gzip，但流量 18~160TB 量级，实际应转增量或服务端选座；≥3000 万→openresty-bitmap-ttl（lock_random）或增量协议。
5. 实测对照：U=3 万/27 万座（预算表 U=30 万档里的"实测"标注仅指座位数 270000 相同；实测用户为 3 万，qps 695~747）；90 万座实测用户 1 万，qps 265。预算表给的是"5 分钟内完成"的**最小**要求，不是预测吞吐：例如 U=100 万需要 9,767 qps，实测系统在 900000 座仅 ~265 qps → 全量 list 模式在 5 分钟内无法完成（同理 U=30 万需 3000 qps，实测约 750 qps，亦不满足）。
6. 与诊断小节一致：诊断小节用 10 万用户只是场景举例（不在典型档位里），其 3.85TB 是"每用户恰好拉一次 38.5MB"的下界，预算表同样使用该下界口径（`k=1/2/5` 列）。

### 边界条件测试
`test/edge.sh`（1/2/3/4/4b/7 与 404/409，全部 PASS）；`test/busy.sh`（真实 BUSY 竞争，全部 PASS）。
手工验证（本轮）：带/不带 `Accept-Encoding`，全量与 `?free=1`，`gzip -dc` 与 `curl --compressed` 解压后与明文 `cmp` 逐字节一致（270000 座）。
**未单独补写测试脚本（未测/待补）**：占满后压缩版 `free=1` 解压为 `[]`、`--keep` 重启后压缩缓存与库一致的专项断言（edge.sh 的 `free=[]` 断言走明文）；重建期间半成品快照（靠整体换引用的结构保证，无压力测试）。

### 参考资料

这份探索过程的完整叙事已整理为 Astro Starlight 文档站点小书，在线阅读：<https://marchliu.github.io/performance-book/>（书稿源文件随博客仓库维护，见 `marchliu.github.com/_book-src/`）。常见 web framework 的裸性能参数（各梯队 QPS、不同硬件规格对比、选型与压测注意事项）见[附录 A Web 框架裸性能](https://marchliu.github.io/performance-book/appendix/web-framework-bare-performance/)。
