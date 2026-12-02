#!/bin/bash
# 用法:
#   SEATS=900000 exercise/openresty-sqlite-bitmap/start.sh          启动（先停旧实例，清空旧 sqlite 状态）
#   SEATS=900000 exercise/openresty-sqlite-bitmap/start.sh --keep   启动并保留旧数据库（从 sqlite 全量装载位图）
#   exercise/openresty-sqlite-bitmap/start.sh stop                  停止
# 环境变量: SEATS(默认 300) SEAT_DB(默认 <本目录>/seat-sqlite-bitmap.db)
#           SQLITE_BUSY_MS REBUILD_MS SYNC_MS OVERLAP_MS LIST_MODE(naive|full|chunk)
cd "$(dirname "$0")" || exit 1
mkdir -p logs
PREFIX="$PWD"
DB="${SEAT_DB:-$PREFIX/seat-sqlite-bitmap.db}"

stop_instance() {
    openresty -p "$PREFIX" -c "${CONF:-conf/nginx.conf}" -s stop 2>/dev/null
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
SEATS="${SEATS:-300}" SEAT_DB="$DB" openresty -p "$PREFIX" -c "${CONF:-conf/nginx.conf}" 2>&1 | grep -v "var/log/nginx/error.log"
# 大座位数时 worker 0 需要几秒装载位图并预序列化 JSON，等到 /internal/stats 报 ready
for _ in $(seq 1 240); do
    curl -s --max-time 1 http://127.0.0.1:19100/internal/stats 2>/dev/null | grep -q '"ready":true' && break
    pgrep -f "nginx: master process openresty -p $PREFIX" >/dev/null || break
    sleep 0.5
done
if curl -s --max-time 1 http://127.0.0.1:19100/internal/stats 2>/dev/null | grep -q '"ready":true'; then
    echo "已启动: http://127.0.0.1:19100  座位数=${SEATS:-300}  db=$DB"
else
    echo "启动失败，见 $PREFIX/logs/error.log"; exit 1
fi
