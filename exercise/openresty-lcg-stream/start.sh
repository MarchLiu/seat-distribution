#!/bin/bash
#   SEATS=270000 exercise/openresty-lcg-stream/start.sh          启动（清空 mmap 状态，全新开局）
#   SEATS=270000 exercise/openresty-lcg-stream/start.sh --keep   启动并保留状态（恢复 cnt 继续销售）
#   exercise/openresty-lcg-stream/start.sh stop                  停止
# 环境变量: SEATS(座位数) 之外，另有 LCG_BATCH/LCG_WATER_LO/LCG_WATER_HI/LCG_TIMER_MS/LCG_CHECKPOINT
cd "$(dirname "$0")" || exit 1
mkdir -p logs
PREFIX="$PWD"
STATE="$PREFIX/lcg-state.bin"

stop_instance() {
    openresty -p "$PREFIX" -c conf/nginx.conf -s stop 2>/dev/null
    for _ in 1 2 3 4 5; do
        pgrep -f "nginx: master process openresty -p $PREFIX" >/dev/null || return 0
        pkill -f "nginx: master process openresty -p $PREFIX"
        sleep 0.5
    done
}

if [ "$1" = "stop" ]; then stop_instance; echo "已停止"; exit 0; fi

stop_instance
if [ "$1" != "--keep" ]; then
    rm -f "$STATE"
    echo "已清理旧的 mmap 状态: $STATE"
fi
SEATS="${SEATS:-300}" openresty -p "$PREFIX" -c conf/nginx.conf 2>&1 | grep -v "var/log/nginx/error.log"
sleep 1
if pgrep -f "nginx: master process openresty -p $PREFIX" >/dev/null; then
    echo "已启动: http://127.0.0.1:19100  座位数=${SEATS:-300}  state=$STATE  (lcg-stream mmap 变体)"
else
    echo "启动失败，见 $PREFIX/logs/error.log"; exit 1
fi
