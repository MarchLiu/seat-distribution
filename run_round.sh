#!/bin/bash
# 单轮压测：重启服务端 → 等 TIME_WAIT 平息 → 采样 TIME_WAIT 同时跑客户端 → 输出摘要
# 用法: run_round.sh <tag> [client extra args...]
set -u
tag=$1; shift
cd "$(dirname "$0")"
mkdir -p .tmp-maxconns
twfile=.tmp-maxconns/tw-$tag.log
outfile=.tmp-maxconns/out-$tag.log

echo "== [$tag] 重启服务端 =="
SEATS=2700000 PORT=19101 exercise/openresty-bitmap-tcm/start.sh >/dev/null 2>&1
for i in $(seq 1 30); do
  curl -s -o /dev/null http://127.0.0.1:19101/api/v1/stats && break
  sleep 0.5
done
curl -s http://127.0.0.1:19101/api/v1/stats | head -c 120; echo

echo "== [$tag] 等待 TIME_WAIT < 500（最多 90s）=="
start=$(date +%s)
while :; do
  tw=$(netstat -an | grep -c TIME_WAIT | tr -d ' ')
  now=$(date +%s)
  if [ "$tw" -lt 500 ]; then echo "TIME_WAIT=$tw 达标（等待 $((now-start))s）"; break; fi
  if [ $((now-start)) -ge 90 ]; then echo "TIME_WAIT=$tw 超时 90s 未达标，仍继续（如实记录）"; break; fi
  sleep 2
done

echo "== [$tag] 开跑: ./simulate_student_go --base-url http://127.0.0.1:19101 --users 30000 --mode=bitmap --delay-ms 0 $* =="
( while :; do echo "$(date +%s) $(netstat -an | grep -c TIME_WAIT | tr -d ' ')"; sleep 0.25; done > "$twfile" ) 2>/dev/null &
samp=$!
tstart=$(date +%s)
( cd exercise/client-go && ./simulate_student_go --base-url http://127.0.0.1:19101 --users 30000 --mode=bitmap --delay-ms 0 "$@" ) > "$outfile" 2>&1
rc=$?
tend=$(date +%s)
# 压测结束后再采样 5 秒观察 TIME_WAIT 尾峰
sleep 5
kill $samp 2>/dev/null
wait $samp 2>/dev/null

peak=$(awk '{print $2}' "$twfile" | sort -n | tail -1)
twend=$(tail -1 "$twfile" | awk '{print $2}')
echo "== [$tag] 完成 rc=$rc 用时 $((tend-tstart))s TIME_WAIT峰值=$peak 结束时=$twend =="
echo "--- 客户端输出尾部 ---"
tail -25 "$outfile"
echo "==DONE $tag=="
