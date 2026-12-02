#!/bin/bash
# bitmap-tcm 边界测试：票沓预领语义、drain 交回、TTL 过期、同 shard 并发、exhausted、--keep 恢复与自愈合。
# 用法: test/edge.sh ；可用 PORT=19141 SEAT_TTL=1 覆盖。依赖 curl、sqlite3、python3。
cd "$(dirname "$0")/.." || exit 1
PORT="${PORT:-19142}"
U="http://127.0.0.1:${PORT}"
DB="$PWD/seat-bitmap-tcm.db"
fail=0
ok(){ if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got '$2' want '$3'"; fail=1; fi; }
lock(){ curl -s -o /dev/null -w '%{http_code}' -XPOST "$U/api/v1/lock" -d "{\"number\":\"$1\",\"user\":\"$2\"}"; }
stats_field(){ curl -s "$U/api/v1/stats" | sed -n "s/.*\"$1\":\\([0-9][0-9]*\\).*/\\1/p"; }
internal_field(){ curl -s "$U/internal/stats" | sed -n "s/.*\"$1\":\\([0-9][0-9]*\\).*/\\1/p"; }
cleanup(){ ./start.sh stop >/dev/null 2>&1; }
trap cleanup EXIT

SEATS=1000 SEAT_TTL=1 PORT="$PORT" ./start.sh >/dev/null
: > logs/error.log  # 只看本轮的新错误；nginx 按 fd 写入，truncate 安全
for _ in $(seq 1 30); do curl -s "$U/api/v1/stats" | grep -q '"total":1000' && break; sleep 0.2; done

# ---- 1. 指定座位基本契约：200 / 409 / 404。
ok "lock 0005 first -> 200" "$(lock 0005 a)" 200
ok "lock 0005 other -> 409" "$(lock 0005 b)" 409
ok "lock 9999 -> 404" "$(lock 9999 a)" 404

# ---- 2. 宽限期过期后 bit 仍是最终事实：kv 消失也不能重锁。
sleep 1.35
ok "after TTL expiry lock 0005 -> still 409" "$(lock 0005 c)" 409

# ---- 3. lock_random 热路径 + 票沓预领语义。
code=$(curl -s -o /tmp/tcm_edge_random.out -w '%{http_code}' -XPOST "$U/api/v1/lock_random" -d '{"user":"r"}')
ok "lock_random -> 200" "$code" 200
grep -q '"result":"success"' /tmp/tcm_edge_random.out && echo "PASS lock_random success body" || { echo "FAIL lock_random body: $(cat /tmp/tcm_edge_random.out)"; fail=1; }
refills=$(internal_field refills)
if [ -n "$refills" ] && [ "$refills" -ge 1 ]; then echo "PASS refill happened refills=$refills"; else echo "FAIL refills='$refills' want >=1"; fail=1; fi

# ---- 4. 预领座位对指定 lock 不可选（方案 A 语义）：
# 先 drain 清空所有票沓确保确定性，再触发一次 refill（1 次 lock_random 领 100 张），
# 然后换一个 worker 视角无法预知哪些号被领走——用统计断言代替：
# refill_seats=100，票沓余量 cached_total=99，bitmap 置位 = taken + cached。
curl -s -XPOST "$U/internal/drain" >/dev/null; sleep 1
curl -s -XPOST "$U/api/v1/lock_random" -d '{"user":"r2"}' >/dev/null
sleep 0.2
cached=$(internal_field cached_total)
if [ -n "$cached" ] && [ "$cached" -ge 90 ]; then echo "PASS cache refilled cached_total=$cached"; else echo "FAIL cached_total='$cached' want >=90"; fail=1; fi
curl -s "$U/api/v1/bitmap" -o /tmp/tcm-edge-bmp.bin
occ=$(python3 - /tmp/tcm-edge-bmp.bin 1000 <<'PY'
import sys
data = open(sys.argv[1],'rb').read(); n = int(sys.argv[2])
print(sum(1 for i in range(1,n+1) if not (data[(i-1)>>3] & (1<<((i-1)&7)))))
PY
)
taken=$(stats_field taken)
sum=$((taken + cached))
ok "bitmap occupied == taken + cached (pre-clear semantics)" "$occ" "$sum"

# ---- 5. drain 交回：bitmap 收敛到精确成交；被交回的座位重新可锁。
curl -s -XPOST "$U/internal/drain" >/dev/null; sleep 1
cached2=$(internal_field cached_total)
ok "after drain cached_total = 0" "$cached2" 0
curl -s "$U/api/v1/bitmap" -o /tmp/tcm-edge-bmp2.bin
occ2=$(python3 - /tmp/tcm-edge-bmp2.bin 1000 <<'PY'
import sys
data = open(sys.argv[1],'rb').read(); n = int(sys.argv[2])
print(sum(1 for i in range(1,n+1) if not (data[(i-1)>>3] & (1<<((i-1)&7)))))
PY
)
taken2=$(stats_field taken)
ok "after drain bitmap occupied == taken" "$occ2" "$taken2"
drained=$(internal_field drained_total)
if [ -n "$drained" ] && [ "$drained" -ge 90 ]; then echo "PASS drained_total=$drained"; else echo "FAIL drained_total='$drained'"; fail=1; fi

# ---- 6. 同一 shard 内 96 个不同座位并发指定 lock（resty-lock 保护读-改-写）。
# 注意票沓语义：refill 提取的是最低位空闲座位（票沓=一叠连号的票），
# lock_random 按出票顺序先卖出去的也在这个低位区。这里故意选 800-895 高位区，
# 既不与票沓提取区重叠，又能纯粹检验「同 shard 并发翻转不丢 bit」。
for i in $(seq 800 895); do
  curl -s -o /dev/null -w '%{http_code}\n' -XPOST "$U/api/v1/lock" \
    -d "{\"number\":\"$(printf %04d "$i")\",\"user\":\"u$i\"}" &
done > /tmp/tcm_edge_codes.txt
wait
ok "96 same-shard concurrent locks all 200" "$(sort /tmp/tcm_edge_codes.txt | uniq -c | tr -s ' ' | tr '\n' ' ')" " 96 200 "
sleep 0.7
db_count=$(sqlite3 "$DB" 'select count(*) from seat')
taken3=$(stats_field taken)
ok "taken == sqlite rows after concurrent locks" "$taken3" "$db_count"

# ---- 7. exhausted 语义：把剩余座位全卖光后 lock_random 返回 exhausted。
# 1000 座，已售约 100 张；通过锁票脚本打满剩余。
python3 - "$U" <<'PY'
import json, urllib.request, concurrent.futures, sys
U = sys.argv[1]
def lockr(_):
    req = urllib.request.Request(U + "/api/v1/lock_random", data=b'{"user":"fill"}', headers={'Content-Type':'application/json'})
    try:
        with urllib.request.urlopen(req) as r:
            return json.load(r).get("result")
    except urllib.error.HTTPError as e:
        try: return json.load(e).get("result")
        except Exception: return "http" + str(e.code)
    except Exception: return "err"
res = {"success":0}
with concurrent.futures.ThreadPoolExecutor(32) as ex:
    while True:
        batch = list(ex.map(lockr, range(32)))
        res["success"] += batch.count("success")
        if "exhausted" in batch or all(r != "success" for r in batch):
            break
        if res["success"] > 1200: break
print("filldone", res["success"])
PY
sleep 0.5
final=$(curl -s -XPOST "$U/api/v1/lock_random" -d '{"user":"z"}')
case "$final" in *exhausted*) echo "PASS exhausted when sold out";; *) echo "FAIL exhausted: got $final"; fail=1;; esac
taken4=$(stats_field taken)
ok "taken == 1000 when sold out" "$taken4" 1000
sleep 0.6
ok "sqlite rows == 1000 when sold out" "$(sqlite3 "$DB" 'select count(*) from seat')" 1000

# ---- 8. --keep 恢复：sold-out 状态完整恢复，历史 kv 不复活。
SEATS=1000 SEAT_TTL=1 PORT="$PORT" ./start.sh --keep >/dev/null
for _ in $(seq 1 30); do curl -s "$U/api/v1/stats" | grep -q '"total":1000' && break; sleep 0.2; done
ok "--keep taken still 1000" "$(stats_field taken)" 1000
ok "--keep lock 0005 -> 409" "$(lock 0005 z)" 409
final2=$(curl -s -XPOST "$U/api/v1/lock_random" -d '{"user":"z2"}')
case "$final2" in *exhausted*) echo "PASS --keep still exhausted";; *) echo "FAIL --keep exhausted: got $final2"; fail=1;; esac
sleep 1.2
kv_live=$(curl -s "$U/internal/kv" | sed -n 's/.*"live_kv":\([0-9][0-9]*\).*/\1/p')
ok "--keep did not resurrect historical kv" "$kv_live" 0

# ---- 9. 废票自愈合：非 --keep 重启丢弃全部状态（票作废语义的对照）。
# 先造一批预领未售座位，--keep 重启时它们不在 sqlite，位图从 sqlite 重建即恢复空闲。
./start.sh stop >/dev/null 2>&1
SEATS=1000 SEAT_TTL=1 PORT="$PORT" ./start.sh >/dev/null
for _ in $(seq 1 30); do curl -s "$U/api/v1/stats" | grep -q '"total":1000' && break; sleep 0.2; done
lock 0007 w >/dev/null  # 成交 1 张
curl -s -XPOST "$U/api/v1/lock_random" -d '{"user":"pre"}' >/dev/null  # 触发 refill 预领 100
sleep 0.3
curl -s -XPOST "$U/api/v1/lock_random" -d '{"user":"pre2"}' >/dev/null
sleep 0.7  # 等落盘：成交 3 张（1 指定 + 2 随机），票沓余 ~98 未售
pre_taken=$(stats_field taken)
SEATS=1000 SEAT_TTL=1 PORT="$PORT" ./start.sh --keep >/dev/null
for _ in $(seq 1 30); do curl -s "$U/api/v1/stats" | grep -q '"total":1000' && break; sleep 0.2; done
healed_taken=$(stats_field taken)
ok "--keep restores exactly the sold seats (pre-allocated unsold healed)" "$healed_taken" "$pre_taken"
free_after=$(stats_field free)
if [ "$free_after" -gt 900 ]; then echo "PASS unsold pre-allocated seats healed back to free (free=$free_after)"; else echo "FAIL heal free=$free_after"; fail=1; fi

errs=$(grep -c '\[error\]' logs/error.log || true)
ok "no lua [error] in error.log" "$errs" 0
exit $fail
