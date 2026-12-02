#!/bin/bash
# 用法（与 exercise/openresty/start.sh 完全对齐，便于对照压测）:
#   SEATS=270000 exercise/openresty-bitmap/start.sh          启动（先停旧实例并清空 sqlite 状态）
#   SEATS=270000 exercise/openresty-bitmap/start.sh --keep   启动但保留旧数据库
#   exercise/openresty-bitmap/start.sh stop                  停止
# 环境变量: SEATS(座位数，默认 300)  SEAT_DB(数据库文件，默认 <本目录>/seat-bitmap.db)
cd "$(dirname "$0")" || exit 1
mkdir -p logs
PREFIX="$PWD"
DB="${SEAT_DB:-$PREFIX/seat-bitmap.db}"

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
SEATS="${SEATS:-300}" SEAT_DB="$DB" openresty -p "$PREFIX" -c conf/nginx.conf 2>&1 | grep -v "var/log/nginx/error.log"
sleep 1
if pgrep -f "nginx: master process openresty -p $PREFIX" >/dev/null; then
    echo "已启动: http://127.0.0.1:19100  座位数=${SEATS:-300}  db=$DB  (bitmap 变体)"
else
    echo "启动失败，见 $PREFIX/logs/error.log"; exit 1
fi
