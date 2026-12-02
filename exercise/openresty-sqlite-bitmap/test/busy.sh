#!/bin/bash
# 真实 SQLITE_BUSY 竞争测试：python 持有写锁(BEGIN IMMEDIATE)数秒，期间并发 lock。用法: test/busy.sh
cd "$(dirname "$0")/.." || exit 1
U=http://127.0.0.1:19100; DB=$PWD/seat-sqlite-bitmap.db; fail=0
ok(){ if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got '$2' want '$3'"; fail=1; fi; }
st(){ curl -s $U/internal/stats | grep -o "\"$1\":[0-9]*" | cut -d: -f2; }
SEATS=1000 SYNC_MS=50 ./start.sh >/dev/null
for i in 1 2 3; do curl -s -o /dev/null -XPOST $U/api/v1/lock -d "{\"number\":\"000$i\",\"user\":\"pre\"}"; done
sleep 0.5; C0=$(curl -s $U/internal/stats | grep -o '"cursor":[0-9]*'); B0=$(st busy_lock)
python3 - "$DB" 1.5 <<'P' &
import sqlite3,sys,time
c=sqlite3.connect(sys.argv[1],isolation_level=None); c.execute("BEGIN IMMEDIATE"); print("held",flush=True); time.sleep(float(sys.argv[2])); c.execute("COMMIT")
P
sleep 0.3
# 持锁期间并发 lock（短于 ~2s 重试预算 → 释放后应成功）
for i in $(seq 10 40); do curl -s -o /tmp/busy_$i.out -w '%{http_code}\n' -XPOST $U/api/v1/lock -d "{\"number\":\"$(printf %04d $i)\",\"user\":\"u$i\"}" & done > /tmp/busy_codes.txt; 
sleep 0.5; ok "sync cursor frozen? (cursor unchanged while held)" "$(curl -s $U/internal/stats | grep -o '"cursor":[0-9]*')" "$C0"
wait
ok "all 31 locks 200 after retry" "$(sort /tmp/busy_codes.txt | uniq -c | tr -s ' ' | tr '\n' ' ')" " 31 200 "
ok "busy_lock grew" "$([ $(st busy_lock) -gt $B0 ] && echo y)" y
# 重复占座核对：每座恰好一个
ok "no double sale (31+3 rows locked)" "$(sqlite3 $DB 'select count(*) from seat where locked_at is not null')" 34
sleep 0.5; ok "list consistent after heal (34 taken => 966 free)" "$(curl -s "$U/api/v1/list?free=1" | grep -o '"status":1' | wc -l | tr -d ' ')" 966
echo "busy_sync=$(st busy_sync) busy_lock=$(st busy_lock) giveup=$(st busy_giveup)"
# 持锁 4s > 重试预算：应返回 503(busy) 而非崩溃/超卖
python3 - "$DB" 4 <<'P' &
import sqlite3,sys,time
c=sqlite3.connect(sys.argv[1],isolation_level=None); c.execute("BEGIN IMMEDIATE"); time.sleep(float(sys.argv[2])); c.execute("COMMIT")
P
sleep 0.3; ok "lock during long hold -> 200 or 503" "$(curl -s -o /dev/null -w '%{http_code}' -XPOST $U/api/v1/lock -d '{"number":"0900","user":"x"}' | grep -E '^(200|503)$' | wc -l | tr -d ' ')" 1
wait; sleep 0.5; ok "recovers: lock 0901 200" "$(curl -s -o /dev/null -w '%{http_code}' -XPOST $U/api/v1/lock -d '{"number":"0901","user":"x"}')" 200
echo "busy_sync=$(st busy_sync) (同步读走 WAL，不被写锁阻塞，预期 0)"
ok "no lua errors" "$(grep -c '\[error\]' logs/error.log)" 0
./start.sh stop >/dev/null; exit $fail
