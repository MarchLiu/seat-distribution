// 高性能抢座压测客户端（Go），与 simulate_student.py 同协议、同输出格式。
// 每个用户一个 goroutine：GET /status -> GET /api/v1/list?free=1 -> 有空座则 sleep 100ms -> 随机选座 POST lock；
// 抢到即退出，409/失败重试；无空座则整体退出。每完成 10% 输出进度，结束输出总统计并核对超卖。
// 构建: go build -o simulate_student_go .    运行: ./simulate_student_go --users 30000
package main

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"math/bits"
	"math/rand/v2"
	"net"
	"net/http"
	"os"
	"os/signal"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var (
	base        = flag.String("base-url", "http://127.0.0.1:19100", "服务地址")
	users       = flag.Int("users", 300, "用户数")
	delayMs     = flag.Int("delay-ms", 100, "list→lock 之间固定延迟毫秒")
	concurrency = flag.Int("concurrency", 2000, "同时在跑的用户数上限")
	maxConns    = flag.Int("max-conns", 0, "到服务端的 TCP 连接总数上限，0=不限（默认行为不变）。设为并发数的一部分（如 concurrency 8000 max-conns 4000）可让多 goroutine 排队共享连接，避免 ephemeral port 耗尽")
	timeout     = flag.Duration("timeout", 10*time.Second, "单请求超时")
	useGzip     = flag.Bool("gzip", false, "发送 Accept-Encoding: gzip 并透明解压（默认关闭，行为与之前一致）")
	mode        = flag.String("mode", "list", "list=原版流程(status→list→lock)；bitmap=服务端选座流程(POST /api/v1/lock_random)；incremental=增量协议(status→list?since=&free=1 首次全量建本地空闲位图，之后 since 游标增量，配合 openresty-sqlite-bitmap)")
)

// 全客户端接收字节计数（压缩态，即线上真实流量）：增量 vs 全量对照的核心指标。
var rxBytes atomic.Int64

type countingReader struct{ r io.Reader }

func (c countingReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	if n > 0 {
		rxBytes.Add(int64(n))
	}
	return n, err
}

func logf(format string, a ...any) {
	fmt.Printf("%s %s\n", time.Now().Format("2006-01-02 15:04:05.000"), fmt.Sprintf(format, a...))
}

var (
	cStatus, cList, cLock, c200, c409, cErr atomic.Int64
	done, got                               atomic.Int64
	noSeats                                 atomic.Bool

	errMu sync.Mutex
	errs  = map[string]int{}

	okMu      sync.Mutex
	successes = map[string]int{} // 座位号 -> 成功次数
	nSuccess  int
)

func addErr(kind string) {
	cErr.Add(1)
	errMu.Lock()
	errs[kind]++
	errMu.Unlock()
}

var bufPool = sync.Pool{New: func() any { return bytes.NewBuffer(make([]byte, 0, 1<<20)) }}

// gzip.Reader 复用池：每轮新建解压器有固定分配开销（inflate 字典+内部缓冲），
// Reset 复用后每用户每轮省一次解压器分配。Reset 接受 io.Reader（内部自行包装 bufio）。
var gzPool = sync.Pool{New: func() any { return new(gzip.Reader) }}

// pickFree 在 list 的 JSON 中单趟扫描，水塘抽样随机选一个 status>=1 的座位号；返回 (号, 空闲数)。
func pickFree(b []byte) (string, int) {
	const key = `"number":"`
	chosen, count := "", 0
	for i := 0; ; {
		j := bytes.Index(b[i:], []byte(key))
		if j < 0 {
			break
		}
		s := i + j + len(key)
		e := bytes.IndexByte(b[s:], '"')
		if e < 0 {
			break
		}
		num := b[s : s+e]
		k := bytes.Index(b[s+e:], []byte(`"status":`))
		if k < 0 {
			break
		}
		p := s + e + k + len(`"status":`)
		i = p
		if p < len(b) && b[p] >= '1' && b[p] <= '9' { // status>=1
			count++
			if rand.IntN(count) == 0 {
				chosen = string(num)
			}
		}
	}
	return chosen, count
}

// ---------------- incremental 模式：每用户本地空闲位图 ----------------
// 每用户一份位图副本（bit=1 空闲）：300 座 38B、27 万座 34KB、90 万座 113KB、2.7 亿座 34MB；
// 内存成本 ∝ 用户数×座位数/8，增量协议本身的服务端收益不依赖客户端实现方式（见 readme）。

type incView struct {
	bits   []uint64 // bit i (0-based) = 座位 i+1 空闲
	nseat  int
	nfree  int
	cursor int64
}

func (v *incView) setFree(idx int) {
	w, m := uint(idx-1)/64, uint64(1)<<(uint(idx-1)%64)
	if v.bits[w]&m == 0 {
		v.bits[w] |= m
		v.nfree++
	}
}
func (v *incView) setTaken(idx int) {
	w, m := uint(idx-1)/64, uint64(1)<<(uint(idx-1)%64)
	if v.bits[w]&m != 0 {
		v.bits[w] &^= m
		v.nfree--
	}
}

// 单趟扫描增量/全量 JSON：提取 cursor，并对所有条目按 id 调 fn(idx, free)。
// 条目格式 {"id":i,"number":"NNNN","status":s(,"locked_at":t)}；delta 里 status 恒 0，full 里混合。
// 只扫描字节，不做完整 JSON 解析（同 pickFree 的理由）。
func scanInc(b []byte, fn func(idx int, free bool)) int64 {
	const idk = `"id":`
	const stk = `"status":`
	var cursor int64
	if i := bytes.Index(b, []byte(`"cursor":`)); i >= 0 {
		j := i + len(`"cursor":`)
		e := j
		for e < len(b) && b[e] >= '0' && b[e] <= '9' {
			e++
		}
		fmt.Sscanf(string(b[j:e]), "%d", &cursor)
	}
	for i := 0; ; {
		j := bytes.Index(b[i:], []byte(idk))
		if j < 0 {
			break
		}
		s := i + j + len(idk)
		e := s
		for e < len(b) && b[e] >= '0' && b[e] <= '9' {
			e++
		}
		var idx int
		fmt.Sscanf(string(b[s:e]), "%d", &idx)
		k := bytes.Index(b[e:], []byte(stk))
		if k < 0 || k > 64 { // status 必在条目内（几十字节内），跨条目说明格式异常，放弃本条目
			i = e
			continue
		}
		p := e + k + len(stk)
		free := p < len(b) && b[p] >= '1' && b[p] <= '9'
		if idx > 0 {
			fn(idx, free)
		}
		i = p
	}
	return cursor
}

// pickFromView 在本地空闲位图里随机选座：随机起点线性扫描，返座位号(1-based)。无空闲返回 0。
func pickFromView(v *incView) int {
	if v.nfree <= 0 {
		return 0
	}
	nw := len(v.bits)
	start := rand.IntN(nw)
	for off := 0; off < nw; off++ {
		w := (start + off) % nw
		x := v.bits[w]
		if x == 0 {
			continue
		}
		// 从该字随机挑一个置位 bit（避免固定偏好）
		var cands [64]int
		n := 0
		for x != 0 {
			tz := bits.TrailingZeros64(x)
			cands[n] = tz
			n++
			x &= x - 1
		}
		tz := cands[rand.IntN(n)]
		idx := w*64 + tz + 1
		if idx >= 1 && idx <= v.nseat {
			return idx
		}
	}
	return 0
}

func fmt04(idx int) string {
	if idx < 10000 {
		return fmt.Sprintf("%04d", idx)
	}
	return fmt.Sprintf("%d", idx)
}

func main() {
	flag.Parse()
	// max-conns>0 时多余的并发请求在 Transport 内排队共享连接（wrk2/vegeta 同款语义），
	// 连接总数封顶 → ephemeral port/TIME_WAIT 受控。MaxIdleConnsPerHost 显式钳制到
	// maxConns 以内（Go 1.11+ 即便不钳制也以 MaxConnsPerHost 为准，显式 min 让意图可读）。
	maxIdle := *concurrency + 100
	if *maxConns > 0 && maxIdle > *maxConns {
		maxIdle = *maxConns
	}
	tr := &http.Transport{
		Proxy: nil, MaxIdleConns: 0, MaxIdleConnsPerHost: maxIdle, MaxConnsPerHost: *maxConns,
		IdleConnTimeout: 60 * time.Second,
		DialContext:     (&net.Dialer{Timeout: *timeout, KeepAlive: 30 * time.Second}).DialContext,
		DisableCompression: true, // 手动 gzip：才能精确统计线上(压缩态)字节数；对外行为与 -gzip 开关一致
	}
	client := &http.Client{Transport: tr, Timeout: *timeout}
	root := strings.TrimRight(*base, "/")

	// readBody 把响应体读进 buf：计数压缩态字节（rxBytes，线上真实流量），必要时手动解压。
	// 返回值为错误（解压失败按读取失败处理）。
	readBody := func(resp *http.Response, buf *bytes.Buffer) error {
		buf.Reset()
		raw := countingReader{r: resp.Body}
		if resp.Header.Get("Content-Encoding") == "gzip" {
			// 解压后尺寸按压缩态 ×10 预估 Grow，避免 buffer 逐级倍增拷贝（gzip 文本清单压缩比常 10x+）。
			if resp.ContentLength > 0 {
				buf.Grow(int(resp.ContentLength) * 10)
			}
			gz := gzPool.Get().(*gzip.Reader)
			if err := gz.Reset(raw); err != nil {
				gzPool.Put(gz)
				return err
			}
			_, err := io.Copy(buf, gz)
			gz.Close()
			gzPool.Put(gz)
			return err
		}
		if resp.ContentLength > 0 {
			buf.Grow(int(resp.ContentLength))
		}
		_, err := io.Copy(buf, raw)
		return err
	}
	newReq := func(method, path string, body io.Reader) *http.Request {
		req, _ := http.NewRequest(method, root+path, body)
		if *useGzip {
			req.Header.Set("Accept-Encoding", "gzip")
		}
		return req
	}

	get := func(path string, buf *bytes.Buffer) (int, error) {
		resp, err := client.Do(newReq("GET", path, nil))
		if err != nil {
			return 0, err
		}
		defer resp.Body.Close()
		err = readBody(resp, buf)
		return resp.StatusCode, err
	}

	bitmapMode := *mode == "bitmap"
	incrMode := *mode == "incremental"

	// 开头快照：bitmap 模式用 /api/v1/stats（大数据集下清单根本不该下发）；
	// list 模式保持原版行为：全量下载 JSON 清单。
	maxConnsInfo := ""
	if *maxConns > 0 {
		maxConnsInfo = fmt.Sprintf(" max-conns=%d", *maxConns)
	}
	nSeats, free0 := 0, 0
	if bitmapMode {
		b0 := bufPool.Get().(*bytes.Buffer)
		st, err := get("/api/v1/stats", b0)
		if err != nil || st != 200 {
			logf("[错误] 无法连接服务: %v (HTTP %d)", err, st)
			os.Exit(1)
		}
		var stats struct {
			Total int `json:"total"`
			Free  int `json:"free"`
		}
		_ = json.Unmarshal(b0.Bytes(), &stats)
		bufPool.Put(b0)
		nSeats, free0 = stats.Total, stats.Free
		if nSeats == 0 {
			logf("[错误] /api/v1/stats 返回 total=0，服务端可能不是 bitmap 变体")
			os.Exit(1)
		}
		logf("[开始] users=%d 座位=%d 空闲=%d delay_ms=%d 并发上限=%d mode=bitmap（服务端选座）%s(Go)", *users, nSeats, free0, *delayMs, *concurrency, maxConnsInfo)
	} else if incrMode {
		// 增量模式：首次全量同步只是探活/取规模；真正的每用户视图在各自 goroutine 里建立。
		b0 := bufPool.Get().(*bytes.Buffer)
		st, err := get("/api/v1/list?since=&free=1", b0)
		if err != nil || st != 200 {
			logf("[错误] 无法连接服务: %v (HTTP %d)", err, st)
			os.Exit(1)
		}
		var probe struct {
			Full  bool `json:"full"`
			Delta []struct {
				ID     int `json:"id"`
				Status int `json:"status"`
			} `json:"delta"`
		}
		_ = json.Unmarshal(b0.Bytes(), &probe)
		for _, s := range probe.Delta {
			if s.ID > nSeats {
				nSeats = s.ID
			}
			if s.Status >= 1 {
				free0++
			}
		}
		bufPool.Put(b0)
		if !probe.Full {
			logf("[错误] 首次 since= 未返回 full:true，服务端可能不支持增量协议")
			os.Exit(1)
		}
		logf("[开始] users=%d 座位=%d 空闲=%d delay_ms=%d 并发上限=%d mode=incremental（?since= 增量）%s(Go)", *users, nSeats, free0, *delayMs, *concurrency, maxConnsInfo)
	} else {
		b0 := bufPool.Get().(*bytes.Buffer)
		st, err := get("/api/v1/list", b0)
		if err != nil || st != 200 {
			logf("[错误] 无法连接服务: %v (HTTP %d)", err, st)
			os.Exit(1)
		}
		var seats []struct {
			Number string `json:"number"`
			Status int    `json:"status"`
		}
		_ = json.Unmarshal(b0.Bytes(), &seats)
		for _, s := range seats {
			if s.Status >= 1 {
				free0++
			}
		}
		nSeats = len(seats)
		bufPool.Put(b0)
		logf("[开始] users=%d 座位=%d 空闲=%d delay_ms=%d 并发上限=%d%s (Go)", *users, len(seats), free0, *delayMs, *concurrency, maxConnsInfo)
	}

	intr := make(chan os.Signal, 1)
	signal.Notify(intr, os.Interrupt)
	go func() { <-intr; logf("\n[中断] Ctrl+C，汇总已收集的数据……"); noSeats.Store(true) }()

	t0 := time.Now()
	finished := make(chan struct{})
	go func() { // 每 10% 输出进度
		step := max(1, *users/10)
		next := step
		tk := time.NewTicker(50 * time.Millisecond)
		defer tk.Stop()
		for {
			select {
			case <-finished:
				return
			case <-tk.C:
				for int(done.Load()) >= next && next <= *users {
					el := time.Since(t0).Seconds()
					reqs := cStatus.Load() + cList.Load() + cLock.Load()
					logf("[进度 %3d%%] 用时 %.2fs qps %.1f 完成 %d 未完成 %d 错误 %d",
						next*100 / *users, el, float64(reqs)/el, done.Load(), int64(*users)-done.Load(), cErr.Load())
					next += step
				}
			}
		}
	}()

	delay := time.Duration(*delayMs) * time.Millisecond

	// bounded worker pool：只创建 concurrency 个 worker goroutine，用户任务经 jobs channel 分发。
	// 「模拟 N 个用户」不等于「需要 N 个 goroutine」——并发度由 worker 数控制，与实体数量解耦。
	// 对照旧模型（每用户一个 goroutine + semaphore 限流）：3 亿用户意味着 3 亿次 goroutine
	// 创建/销毁，海量短命 goroutine 的栈对象与调度元数据持续给 GC 扫描和调度器制造噪声；
	// worker pool 下 goroutine 总数恒为并发数级（默认 2000），与用户规模无关。
	// 行为语义逐行保持：每用户的 status→list→lock 重试逻辑、bitmap 的 lock_random 循环、
	// incremental 的每用户本地空闲位图、delay_ms、noSeats/exhausted 整体退出、统计口径均不变。
	runUser := func(i int, buf *bytes.Buffer) {
		defer done.Add(1)
		name := fmt.Sprintf("user%d", i)
		consecutive := 0
		partMiss := 0 // lcg 分区售罄落空计数（仅 bitmap 模式用）
		// incremental 模式：每用户本地空闲位图视图（懒初始化：座位规模来自首次全量同步）
		var view *incView
		for !noSeats.Load() {
			if consecutive >= 200 { // 服务长期不可用，放弃
				return
			}
			if incrMode {
				// 增量协议：GET /status -> GET /api/v1/list?since=<cursor>&free=1（首次为空=全量对象）
				// -> 更新本地空闲位图 -> 100ms -> 本地随机选座 POST /api/v1/lock。
				// 409 = 副本陈旧（座位已被别人锁定），是协议设计内语义：顺手把该座本地置占（自愈），重试。
				code, err := get("/status", buf)
				cStatus.Add(1)
				if err != nil || code != 200 {
					consecutive++
					if err != nil {
						addErr(errKind("GET status", err))
					} else {
						addErr(fmt.Sprintf("GET status HTTP %d", code))
					}
					time.Sleep(50 * time.Millisecond)
					continue
				}
				path := "/api/v1/list?since=&free=1"
				if view != nil && view.cursor > 0 {
					path = fmt.Sprintf("/api/v1/list?since=%d&free=1", view.cursor)
				}
				code, err = get(path, buf)
				cList.Add(1)
				if err != nil || code != 200 {
					consecutive++
					if err != nil {
						addErr(errKind("GET list", err))
					} else {
						addErr(fmt.Sprintf("GET list HTTP %d", code))
					}
					time.Sleep(50 * time.Millisecond)
					continue
				}
				consecutive = 0
				if view == nil {
					// 首次全量：按开头探测到的座位规模建立本地空闲位图（座位号连续 1..N）
					if nSeats <= 0 {
						addErr("incremental 首次同步座位规模为 0")
						return
					}
					view = &incView{bits: make([]uint64, (nSeats+63)/64), nseat: nSeats}
				}
				cur := scanInc(buf.Bytes(), func(idx int, free bool) {
					if idx >= 1 && idx <= view.nseat {
						if free {
							view.setFree(idx)
						} else {
							view.setTaken(idx)
						}
					}
				})
				if cur > 0 {
					view.cursor = cur
				}
				if view.nfree <= 0 {
					noSeats.Store(true)
					return
				}
				if delay > 0 {
					time.Sleep(delay)
				}
				idx := pickFromView(view)
				if idx == 0 {
					noSeats.Store(true)
					return
				}
				num := fmt04(idx)
				body, _ := json.Marshal(map[string]string{"number": num, "user": name})
				resp, err := client.Do(newReq("POST", "/api/v1/lock", bytes.NewReader(body)))
				cLock.Add(1)
				if err != nil {
					consecutive++
					addErr(errKind("POST lock", err))
					time.Sleep(50 * time.Millisecond)
					continue
				}
				io.Copy(io.Discard, countingReader{r: resp.Body})
				resp.Body.Close()
				switch resp.StatusCode {
				case 200:
					c200.Add(1)
					okMu.Lock()
					successes[num]++
					nSuccess++
					okMu.Unlock()
					got.Add(1)
					return
				case 409:
					c409.Add(1)
					view.setTaken(idx) // 自愈：本地副本立刻反映该座已占，下轮不再选它
				default:
					addErr(fmt.Sprintf("POST lock HTTP %d", resp.StatusCode))
				}
				continue
			}
			if bitmapMode {
				// bitmap 模式（服务端选座）：客户端不下载任何清单。
				// 每轮 = 100ms 延迟 + 一次 POST /api/v1/lock_random，
				// 服务端在空闲位图里随机选座并原子锁定，一步返回座位号。
				// lcg 分区变体的 409 exhausted 语义细化：那只是「本分区售罄」，
				// 服务端同时发了 Connection: close（连接随即作废，下次请求重连=重新抽签分区）。
				// 客户端须查 /api/v1/stats 判全局：free>0 值得重试，free==0 是严格终止态。
				if delay > 0 {
					time.Sleep(delay)
				}
				body, _ := json.Marshal(map[string]string{"user": name})
				resp, err := client.Do(newReq("POST", "/api/v1/lock_random", bytes.NewReader(body)))
				cLock.Add(1)
				if err != nil {
					consecutive++
					addErr(errKind("POST lock_random", err))
					time.Sleep(50 * time.Millisecond)
					continue
				}
				readBody(resp, buf)
				resp.Body.Close()
				consecutive = 0
				switch resp.StatusCode {
				case 200:
					num := scanField(buf.Bytes(), `"number":"`)
					c200.Add(1)
					okMu.Lock()
					successes[num]++
					nSuccess++
					okMu.Unlock()
					got.Add(1)
					return
				case 409:
					c409.Add(1)
					if bytes.Contains(buf.Bytes(), []byte("exhausted")) {
						// 本分区售罄。查全局：还有票则继续循环（下轮请求自然走新连接，
						// 因为服务端 close 了这条），真没票才整体退出。
						// 空转保护：连续分区售罄超过分区数×2 仍未成交，说明在末尾抖动期
						// 反复抽签落空，按上限放弃（票已所剩无几，预期内行为）。
						sc, serr := get("/api/v1/stats", buf)
						if serr != nil || sc != 200 {
							consecutive++
							time.Sleep(50 * time.Millisecond)
							continue
						}
						var gst struct {
							Free int `json:"free"`
						}
						_ = json.Unmarshal(buf.Bytes(), &gst)
						if gst.Free <= 0 {
							noSeats.Store(true)
							return
						}
						partMiss++
						if partMiss > 64 {
							addErr("分区抽签连续落空超上限，放弃（全局余票已接近零）")
							return
						}
						// 继续 for 循环：下一轮 lock_random 会用新连接（服务端 close 逼的），
						// 内核重新哈希 → 大概率换到有余票的分区。
					}
				default:
					addErr(fmt.Sprintf("POST lock_random HTTP %d", resp.StatusCode))
				}
				continue
			}
			code, err := get("/status", buf)
			cStatus.Add(1)
			if err != nil || code != 200 {
				consecutive++
				if err != nil {
					addErr(errKind("GET status", err))
				} else {
					addErr(fmt.Sprintf("GET status HTTP %d", code))
				}
				time.Sleep(50 * time.Millisecond)
				continue
			}
			code, err = get("/api/v1/list?free=1", buf)
			cList.Add(1)
			if err != nil || code != 200 {
				consecutive++
				if err != nil {
					addErr(errKind("GET list", err))
				} else {
					addErr(fmt.Sprintf("GET list HTTP %d", code))
				}
				time.Sleep(50 * time.Millisecond)
				continue
			}
			num, cnt := pickFree(buf.Bytes())
			if cnt == 0 {
				noSeats.Store(true)
				return
			}
			if delay > 0 {
				time.Sleep(delay)
			}
			body, _ := json.Marshal(map[string]string{"number": num, "user": name})
			resp, err := client.Do(newReq("POST", "/api/v1/lock", bytes.NewReader(body)))
			cLock.Add(1)
			if err != nil {
				consecutive++
				addErr(errKind("POST lock", err))
				time.Sleep(50 * time.Millisecond)
				continue
			}
			io.Copy(io.Discard, countingReader{r: resp.Body})
			resp.Body.Close()
			consecutive = 0
			switch resp.StatusCode {
			case 200:
				c200.Add(1)
				okMu.Lock()
				successes[num]++
				nSuccess++
				okMu.Unlock()
				got.Add(1)
				return
			case 409:
				c409.Add(1)
			default:
				addErr(fmt.Sprintf("POST lock HTTP %d", resp.StatusCode))
			}
		}
	}

	// 启动固定数量 worker：每个 worker 持有一个复用 buffer，循环从 jobs 取用户任务执行。
	// buffer 池化到 worker 粒度（而非旧模型的每用户粒度），复用率随用户数线性提升。
	jobs := make(chan int, *concurrency)
	var wg sync.WaitGroup
	for w := 0; w < *concurrency; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			buf := bufPool.Get().(*bytes.Buffer)
			defer bufPool.Put(buf)
			for i := range jobs {
				runUser(i, buf)
			}
		}()
	}
	// feeder：顺序下发用户编号。座位抢光（noSeats）或 Ctrl+C 时停止下发——
	// 未下发的用户在旧模型中也只是检查一次 noSeats 标志便立即退出、除 done+1 外无任何可观察行为，
	// 因此在 wg.Wait() 后把未下发计数一次性补入 done，终态与旧模型完全一致。
	fed := 0
	for i := 0; i < *users; i++ {
		if noSeats.Load() {
			break
		}
		jobs <- i
		fed++
	}
	close(jobs)
	wg.Wait()
	done.Add(int64(*users - fed))
	close(finished)
	wall := time.Since(t0).Seconds()

	// 结束后复核：bitmap 模式取 /api/v1/stats（计数），list 模式取全量清单
	occupied, neg := 0, 0
	if bitmapMode {
		bf := bufPool.Get().(*bytes.Buffer)
		var stats struct {
			Total int `json:"total"`
			Taken int `json:"taken"`
		}
		if st, err := get("/api/v1/stats", bf); err == nil && st == 200 {
			_ = json.Unmarshal(bf.Bytes(), &stats)
		}
		occupied = stats.Taken
		nSeats = stats.Total
		bufPool.Put(bf)
	} else if incrMode {
		// 增量模式复核：since=0 拉全量对象（delta=全部座位）计数；同时验证全量同步契约
		bf := bufPool.Get().(*bytes.Buffer)
		var probe struct {
			Delta []struct {
				ID     int `json:"id"`
				Status int `json:"status"`
			} `json:"delta"`
		}
		if st, err := get("/api/v1/list?since=0", bf); err == nil && st == 200 {
			_ = json.Unmarshal(bf.Bytes(), &probe)
		}
		for _, s := range probe.Delta {
			if s.Status < 1 {
				occupied++
			}
			if s.Status < 0 {
				neg++
			}
			if s.ID > nSeats {
				nSeats = s.ID
			}
		}
		bufPool.Put(bf)
	} else {
		bf := bufPool.Get().(*bytes.Buffer)
		var final []struct {
			Number string `json:"number"`
			Status int    `json:"status"`
		}
		if st, err := get("/api/v1/list", bf); err == nil && st == 200 {
			_ = json.Unmarshal(bf.Bytes(), &final)
		}
		for _, s := range final {
			if s.Status < 1 {
				occupied++
			}
			if s.Status < 0 {
				neg++
			}
		}
		nSeats = len(final)
		bufPool.Put(bf)
	}
	oversold := map[string]int{}
	for n, c := range successes {
		if c > 1 {
			oversold[n] = c
		}
	}
	reqs := cStatus.Load() + cList.Load() + cLock.Load()
	fmt.Println()
	logf("================ 总统计 ================")
	logf("总用时 %.2fs；座位占用 %d/%d，成功响应 %d 个", wall, occupied, nSeats, nSuccess)
	verdict := "部分用户未抢到（座位不足）"
	if int(got.Load()) == *users {
		verdict = "所有用户都抢到"
	}
	if noSeats.Load() {
		verdict += "；座位已被抢光后退出"
	}
	logf("用户抢到座位 %d/%d；%s", got.Load(), *users, verdict)
	logf("系统 qps(全部请求) %.1f（%d 次）；tps(成功 lock 写事务) %.1f；lock 请求 %d（200=%d 409=%d）",
		float64(reqs)/wall, reqs, float64(nSuccess)/wall, cLock.Load(), c200.Load(), c409.Load())
	logf("客户端总接收字节 %d（%.3f GB，压缩态=线上真实流量；含 status/list/lock/复核全部响应）",
		rxBytes.Load(), float64(rxBytes.Load())/1e9)
	logf("错误数 %d（409 冲突按约定不计入）", cErr.Load())
	type kv struct {
		k string
		v int
	}
	var kvs []kv
	for k, v := range errs {
		kvs = append(kvs, kv{k, v})
	}
	sort.Slice(kvs, func(i, j int) bool { return kvs[i].v > kvs[j].v })
	for _, e := range kvs {
		logf("    %6d × %s", e.v, e.k)
	}
	bad := len(oversold) > 0 || neg > 0
	tag := "无超卖"
	if bad {
		tag = "⚠ 超卖"
	}
	logf("超卖核对：同一座位被多个用户成功锁定 %d 个；服务端 status<0 座位 %d 个 → %s", len(oversold), neg, tag)
	if bad || cErr.Load() > 0 {
		os.Exit(1)
	}
}

// scanField 在 JSON 字节里找 key 之后的字符串值（不解析整个 JSON）。
func scanField(b []byte, key string) string {
	i := bytes.Index(b, []byte(key))
	if i < 0 {
		return ""
	}
	s := i + len(key)
	e := bytes.IndexByte(b[s:], '"')
	if e < 0 {
		return ""
	}
	return string(b[s : s+e])
}

func errKind(op string, err error) string {
	s := err.Error()
	switch {
	case strings.Contains(s, "Client.Timeout") || strings.Contains(s, "timeout"):
		return op + " 超时"
	case strings.Contains(s, "connection refused"):
		return op + " 连接被拒绝"
	case strings.Contains(s, "reset"):
		return op + " 连接被重置"
	case strings.Contains(s, "EOF"):
		return op + " 连接被断开(EOF)"
	}
	if len(s) > 80 {
		s = s[:80]
	}
	return op + " " + s
}
