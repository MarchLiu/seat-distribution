#!/bin/bash
# bitmap-ttl 压测与三方一致性核对：client-go bitmap 模式 -> stats taken == sqlite rows == bitmap 已置位数。
# 用法: SEATS=270000 USERS=30000 PORT=19132 test/stress.sh
# 依赖已构建的 ../client-go/simulate_student_go（本脚本不修改 client-go）。
cd "$(dirname "$0")/.." || exit 1
PORT="${PORT:-19132}"
SEATS="${SEATS:-20000}"
USERS="${USERS:-20000}"
CONCURRENCY="${CONCURRENCY:-2000}"
TTL="${SEAT_TTL:-1}"
U="http://127.0.0.1:${PORT}"
DB="$PWD/seat-bitmap-ttl.db"
CLIENT="../client-go/simulate_student_go"
fail=0
ok(){ if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got '$2' want '$3'"; fail=1; fi; }
cleanup(){ ./start.sh stop >/dev/null 2>&1; }
trap cleanup EXIT

[ -x "$CLIENT" ] || { echo "FAIL missing $CLIENT（请先由仓库既有流程构建 client-go；本测试不写 client-go）"; exit 1; }

SEATS="$SEATS" SEAT_TTL="$TTL" PORT="$PORT" ./start.sh >/dev/null
for _ in $(seq 1 80); do curl -s "$U/api/v1/stats" | grep -q "\"total\":$SEATS" && break; sleep 0.25; done
curl -s "$U/api/v1/stats" | grep -q "\"total\":$SEATS" || { echo "FAIL server not ready"; exit 1; }

echo "== client-go bitmap pressure: seats=$SEATS users=$USERS concurrency=$CONCURRENCY ttl=${TTL}s port=$PORT =="
"$CLIENT" --base-url "$U" --mode bitmap --users "$USERS" --concurrency "$CONCURRENCY" | tee /tmp/bitmap-ttl-stress-client.log
client_rc=${PIPESTATUS[0]}
ok "client-go exits cleanly (no client-visible oversell/errors)" "$client_rc" 0

# 等落盘队列排空。
for _ in $(seq 1 80); do
  pending=$(curl -s "$U/internal/stats" | sed -n 's/.*"pending":\([0-9][0-9]*\).*/\1/p')
  [ "$pending" = 0 ] && break
  sleep 0.25
done
ok "persistence queue drained" "$pending" 0

taken=$(curl -s "$U/api/v1/stats" | sed -n 's/.*"taken":\([0-9][0-9]*\).*/\1/p')
db_count=$(sqlite3 "$DB" 'select count(*) from seat')
curl -s "$U/api/v1/bitmap" -o /tmp/bitmap-ttl-final.bin
bit_count=$(python3 - /tmp/bitmap-ttl-final.bin "$SEATS" <<'PY'
import sys
path, n = sys.argv[1], int(sys.argv[2])
data = open(path, 'rb').read()
occupied = 0
for i in range(1, n + 1):
    if not (data[(i - 1) >> 3] & (1 << ((i - 1) & 7))):
        occupied += 1
print(occupied)
PY
)

echo "taken=$taken sqlite=$db_count bitmap_occupied=$bit_count"
ok "stats taken == sqlite rows" "$taken" "$db_count"
ok "stats taken == bitmap occupied bits" "$taken" "$bit_count"

internal_json=$(curl -s "$U/internal/stats")
echo "internal evidence: $internal_json"
kv_json=$(curl -s "$U/internal/kv")
echo "kv evidence: $kv_json"
live=$(printf '%s' "$kv_json" | sed -n 's/.*"live_kv":\([0-9][0-9]*\).*/\1/p')
[ -n "$live" ] && echo "PASS /internal/kv live count exposed" || { echo "FAIL /internal/kv live count missing"; fail=1; }

errs=$(grep -c '\[error\]' logs/error.log || true)
ok "no lua [error] in error.log" "$errs" 0
exit $fail
