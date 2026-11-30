// 高性能抢座压测客户端（Go），与 simulate_student.py 同协议、同输出格式。
// 每个用户一个 goroutine：GET /status -> GET /api/v1/list?free=1 -> 有空座则 sleep 100ms -> 随机选座 POST lock；
// 抢到即退出，409/失败重试；无空座则整体退出。每完成 10% 输出进度，结束输出总统计并核对超卖。
// 构建: go build -o simulate_student_go .    运行: ./simulate_student_go --users 30000
package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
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
	timeout     = flag.Duration("timeout", 10*time.Second, "单请求超时")
)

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

func main() {
	flag.Parse()
	tr := &http.Transport{
		Proxy: nil, MaxIdleConns: 0, MaxIdleConnsPerHost: *concurrency + 100, MaxConnsPerHost: 0,
		IdleConnTimeout: 60 * time.Second,
		DialContext:     (&net.Dialer{Timeout: *timeout, KeepAlive: 30 * time.Second}).DialContext,
		DisableCompression: true,
	}
	client := &http.Client{Transport: tr, Timeout: *timeout}
	root := strings.TrimRight(*base, "/")

	get := func(path string, buf *bytes.Buffer) (int, error) {
		resp, err := client.Get(root + path)
		if err != nil {
			return 0, err
		}
		defer resp.Body.Close()
		buf.Reset()
		_, err = io.Copy(buf, resp.Body)
		return resp.StatusCode, err
	}

	// 开头快照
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
	free0 := 0
	for _, s := range seats {
		if s.Status >= 1 {
			free0++
		}
	}
	bufPool.Put(b0)
	logf("[开始] users=%d 座位=%d 空闲=%d delay_ms=%d 并发上限=%d (Go)", *users, len(seats), free0, *delayMs, *concurrency)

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
	sem := make(chan struct{}, *concurrency)
	var wg sync.WaitGroup
	for i := 0; i < *users; i++ {
		sem <- struct{}{}
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			defer func() { <-sem }()
			defer done.Add(1)
			name := fmt.Sprintf("user%d", i)
			buf := bufPool.Get().(*bytes.Buffer)
			defer bufPool.Put(buf)
			consecutive := 0
			for !noSeats.Load() {
				if consecutive >= 200 { // 服务长期不可用，放弃
					return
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
				resp, err := client.Post(root+"/api/v1/lock", "application/json", bytes.NewReader(body))
				cLock.Add(1)
				if err != nil {
					consecutive++
					addErr(errKind("POST lock", err))
					time.Sleep(50 * time.Millisecond)
					continue
				}
				io.Copy(io.Discard, resp.Body)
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
		}(i)
	}
	wg.Wait()
	close(finished)
	wall := time.Since(t0).Seconds()

	// 结束后复核（取全量 list）
	bf := bufPool.Get().(*bytes.Buffer)
	var final []struct {
		Number string `json:"number"`
		Status int    `json:"status"`
	}
	if st, err := get("/api/v1/list", bf); err == nil && st == 200 {
		_ = json.Unmarshal(bf.Bytes(), &final)
	}
	occupied, neg := 0, 0
	for _, s := range final {
		if s.Status < 1 {
			occupied++
		}
		if s.Status < 0 {
			neg++
		}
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
	logf("总用时 %.2fs；座位占用 %d/%d（服务端 list，最迟 1s 延迟的 cache），成功响应 %d 个", wall, occupied, len(final), nSuccess)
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
