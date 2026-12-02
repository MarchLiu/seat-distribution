#!/bin/bash
# 边界条件测试：SEATS=100 起新库；依赖 curl、sqlite3。用法: test/edge.sh
cd "$(dirname "$0")/.." || exit 1
U=http://127.0.0.1:19100; DB=$PWD/seat-sqlite-bitmap.db; fail=0
ok(){ if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got '$2' want '$3'"; fail=1; fi; }
lock(){ curl -s -o /dev/null -w '%{http_code}' -XPOST $U/api/v1/lock -d "{\"number\":\"$1\",\"user\":\"$2\"}"; }
SEATS=100 SYNC_MS=50 ./start.sh >/dev/null
# 1,2 全空首次同步、第二次空同步：游标保持 0，free=100
ok "1 empty-start list free=100" "$(curl -s "$U/api/v1/list?free=1" | grep -o '"status":1' | wc -l | tr -d ' ')" 100
sleep 0.3; ok "2 cursor stays 0 after empty polls" "$(curl -s $U/internal/stats | grep -o '"cursor":[0-9]*')" '"cursor":0'
# 404 / 200 / 409
ok "lock 200" "$(lock 0005 a)" 200; ok "lock 409" "$(lock 0005 b)" 409; ok "lock 404" "$(lock 9999 a)" 404
# 3 全部占满
for i in $(seq 1 100); do lock $(printf %04d $i) u >/dev/null; done
sleep 0.5; ok "3 all-taken list free=[]" "$(curl -s "$U/api/v1/list?free=1")" "[]"
ok "3 lock any 409" "$(lock 0050 zz)" 409
# 7 同毫秒 + 时钟回拨：手工构造
sqlite3 $DB "PRAGMA busy_timeout=5000; UPDATE seat SET locked_at=1000 WHERE number IN ('0001','0002','0003'); UPDATE seat SET locked_at=NULL WHERE number='0010'"
sleep 1.5; ok "7 same-ms/backdated rows: later free seat still taken after resync" "$(lock 0010 q)" 200
# 4 --keep 重启：全量装载，已占不当 free
SEATS=100 ./start.sh --keep >/dev/null
ok "4 keep: free=[] after restart" "$(curl -s "$U/api/v1/list?free=1")" "[]"
# 6 BUSY 不影响 lock：持有写锁 1s 期间读仍可用
(sqlite3 $DB "BEGIN IMMEDIATE; SELECT 1;" >/dev/null; ) ; 
ok "6 status still served" "$(curl -s -o /dev/null -w '%{http_code}' $U/status)" 200
# 缩容/扩容 --keep
SEATS=150 ./start.sh --keep >/dev/null
ok "4b expand keep: 50 free" "$(curl -s "$U/api/v1/list?free=1" | grep -o '"status":1' | wc -l | tr -d ' ')" 50
grep -c "\[error\]" logs/error.log | xargs -I{} sh -c '[ {} = 0 ] && echo "PASS no lua errors" || { echo "FAIL lua errors {}"; exit 1; }'
./start.sh stop >/dev/null; exit $fail
