#!/bin/bash
# 用法（与 exercise/openresty-bitmap-ttl/start.sh 对齐，便于对照压测）:
#   SEATS=270000 exercise/openresty-bitmap-tcm/start.sh          启动（先停旧实例并清空 sqlite 状态）
#   SEATS=270000 exercise/openresty-bitmap-tcm/start.sh --keep   启动但保留旧数据库
#   exercise/openresty-bitmap-tcm/start.sh stop                  停止
# 环境变量:
#   SEATS      座位数，默认 300
#   SEAT_DB    数据库文件，默认 <本目录>/seat-bitmap-tcm.db
#   SEAT_TTL   占座仲裁 kv 的宽限期秒数，默认 1
#   SEAT_CACHE 每 worker 票沓容量（预领票数），默认 100
#   PORT       监听端口，默认 19100；并行对照实验时改成 19101+，避免与别的变体抢端口
cd "$(dirname "$0")" || exit 1
mkdir -p logs
PREFIX="$PWD"
DB="${SEAT_DB:-$PREFIX/seat-bitmap-tcm.db}"
PORT="${PORT:-19100}"

# nginx 的 listen 是静态配置；需要非默认端口时只替换 listen 行生成 runtime conf，
# conf/nginx.conf 本身仍是可读的教学版本与默认 19100 契约。
CONF="conf/nginx.conf"
if [ "$PORT" != "19100" ]; then
    sed -E "s/listen 19100([ ;])/listen ${PORT}\1/" conf/nginx.conf > logs/nginx-runtime.conf
    CONF="logs/nginx-runtime.conf"
fi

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
    rm -f "$DB" "$DB-wal" "$DB-shm"
    echo "已清理旧的 sqlite 状态: $DB"
fi
SEATS="${SEATS:-300}" SEAT_DB="$DB" SEAT_TTL="${SEAT_TTL:-1}" SEAT_CACHE="${SEAT_CACHE:-100}" openresty -p "$PREFIX" -c "$CONF" 2>&1 | grep -v "var/log/nginx/error.log"
sleep 1
if pgrep -f "nginx: master process openresty -p $PREFIX" >/dev/null; then
    echo "已启动: http://127.0.0.1:${PORT}  座位数=${SEATS:-300}  ttl=${SEAT_TTL:-1}s  cache=${SEAT_CACHE:-100}  db=$DB  (bitmap-tcm 变体)"
else
    echo "启动失败，见 $PREFIX/logs/error.log"; exit 1
fi
