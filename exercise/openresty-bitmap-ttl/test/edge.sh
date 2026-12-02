#!/bin/bash
# bitmap-ttl 边界测试：TTL 过期后座位仍不可重锁、409 正确、同 shard 并发翻转不丢 bit、--keep 恢复。
# 用法: test/edge.sh ；可用 PORT=19141 SEAT_TTL=1 覆盖。依赖 curl、sqlite3、python3。
cd "$(dirname "$0")/.." || exit 1
PORT="${PORT:-19131}"
U="http://127.0.0.1:${PORT}"
DB="$PWD/seat-bitmap-ttl.db"
fail=0
ok(){ if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got '$2' want '$3'"; fail=1; fi; }
lock(){ curl -s -o /dev/null -w '%{http_code}' -XPOST "$U/api/v1/lock" -d "{\"number\":\"$1\",\"user\":\"$2\"}"; }
stats_field(){ curl -s "$U/api/v1/stats" | sed -n "s/.*\"$1\":\\([0-9][0-9]*\\).*/\\1/p"; }
cleanup(){ ./start.sh stop >/dev/null 2>&1; }
trap cleanup EXIT

SEATS=1000 SEAT_TTL=1 PORT="$PORT" ./start.sh >/dev/null
for _ in $(seq 1 30); do curl -s "$U/api/v1/stats" | grep -q '"total":1000' && break; sleep 0.2; done

# 指定座位：200 / 409 / 404。
ok "lock 0005 first -> 200" "$(lock 0005 a)" 200
ok "lock 0005 other -> 409" "$(lock 0005 b)" 409
ok "lock 9999 -> 404" "$(lock 9999 a)" 404

# 宽限期过期后 bit 仍是最终事实：kv 消失也不能重锁。
sleep 1.35
ok "after TTL expiry lock 0005 -> still 409" "$(lock 0005 c)" 409

# lock_random 正常。
code=$(curl -s -o /tmp/ttl_edge_random.out -w '%{http_code}' -XPOST "$U/api/v1/lock_random" -d '{"user":"r"}')
ok "lock_random -> 200" "$code" 200
grep -q '"result":"success"' /tmp/ttl_edge_random.out && echo "PASS lock_random success body" || { echo "FAIL lock_random body: $(cat /tmp/ttl_edge_random.out)"; fail=1; }

# 同一 shard 内 96 个不同座位并发翻转：seats:add 仲裁不同座位都能成功，
# resty-lock 保护同 shard 的读-改-写；若丢 bit，taken/list/sqlite 会不一致。
for i in $(seq 100 195); do
  curl -s -o /dev/null -w '%{http_code}\n' -XPOST "$U/api/v1/lock" \
    -d "{\"number\":\"$(printf %04d "$i")\",\"user\":\"u$i\"}" &
done > /tmp/ttl_edge_codes.txt
wait
ok "96 same-shard concurrent locks all 200" "$(sort /tmp/ttl_edge_codes.txt | uniq -c | tr -s ' ' | tr '\n' ' ')" " 96 200 "
sleep 0.7
ok "taken count = 98" "$(stats_field taken)" 98
free_count=$(curl -s "$U/api/v1/list?from=1&to=1000" | grep -o '"status":1' | wc -l | tr -d ' ')
ok "list free count = 902" "$free_count" 902
sleep 0.6
db_count=$(sqlite3 "$DB" 'select count(*) from seat')
ok "sqlite rows = 98" "$db_count" 98

# kv 管理接口可用：新成交在宽限期内应能看到在途 kv；TTL+flush 后应回到 0。
ok "lock 0007 kv probe -> 200" "$(lock 0007 kvprobe)" 200
kv_live=$(curl -s "$U/internal/kv" | sed -n 's/.*"live_kv":\([0-9][0-9]*\).*/\1/p')
if [ -n "$kv_live" ] && [ "$kv_live" -ge 1 ]; then echo "PASS /internal/kv sees transient kv live_kv=$kv_live"; else echo "FAIL /internal/kv transient live_kv='$kv_live' want >=1"; fail=1; fi
sleep 1.2
kv_live2=$(curl -s "$U/internal/kv" | sed -n 's/.*"live_kv":\([0-9][0-9]*\).*/\1/p')
ok "live kv returns to 0 after TTL+flush" "$kv_live2" 0

# --keep：恢复只重建 bitmap/计数，不把历史成交灌回 seats kv；已占座位仍 409。
SEATS=1000 SEAT_TTL=1 PORT="$PORT" ./start.sh --keep >/dev/null
for _ in $(seq 1 30); do curl -s "$U/api/v1/stats" | grep -q '"total":1000' && break; sleep 0.2; done
ok "--keep taken still 99" "$(stats_field taken)" 99
ok "--keep lock 0005 -> 409" "$(lock 0005 z)" 409
ok "--keep lock 0006 -> 200" "$(lock 0006 z)" 200
sleep 0.5
ok "--keep sqlite rows now 100" "$(sqlite3 "$DB" 'select count(*) from seat')" 100
sleep 1.2
kv_live3=$(curl -s "$U/internal/kv" | sed -n 's/.*"live_kv":\([0-9][0-9]*\).*/\1/p')
ok "--keep did not resurrect historical kv (only new transient gone)" "$kv_live3" 0

errs=$(grep -c '\[error\]' logs/error.log || true)
ok "no lua [error] in error.log" "$errs" 0
exit $fail
