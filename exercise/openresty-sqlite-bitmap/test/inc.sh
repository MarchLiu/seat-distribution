#!/bin/bash
# ?since= 增量协议边界测试：SEATS=100 起新库。用法: test/inc.sh
# 覆盖：游标 0/空(全量)、非数字、游标超前(空增量)、过旧游标、全部占满、同毫秒多行、
#       时钟回拨(OVERLAP)、无 since 契约逐字节不变、gzip 全量对象可解压、增量不压缩。
cd "$(dirname "$0")/.." || exit 1
U=http://127.0.0.1:19100; DB=$PWD/seat-sqlite-bitmap.db; fail=0
ok(){ if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got '$2' want '$3'"; fail=1; fi; }
lock(){ curl -s -o /dev/null -w '%{http_code}' -XPOST $U/api/v1/lock -d "{\"number\":\"$1\",\"user\":\"$2\"}"; }
# jget <json> <python-expr-on-d>：表达式用单引号传，python 从 argv 读 json，无 shell 引号地狱
jget(){ python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(eval(sys.argv[2]))' "$1" "$2" 2>/dev/null; }
SEATS=100 SYNC_MS=50 ./start.sh >/dev/null

# i1 since 缺省 = 原版数组契约（逐字节：首字符 '['，非对象）
L=$(curl -s "$U/api/v1/list")
ok "i1 no-since starts with [ (legacy array)" "${L:0:1}" "["
ok "i1 no-since byte md5 stable" "$(printf %s "$L" | md5)" "$(curl -s "$U/api/v1/list" | md5)"

# i2 since=空/0/非数字 = 首次全量对象
F1=$(curl -s "$U/api/v1/list?since=")
ok "i2 since-empty full:true" "$(jget "$F1" 'd["full"]')" "True"
ok "i2 since-empty 100 items" "$(jget "$F1" 'len(d["delta"])')" 100
F0=$(curl -s "$U/api/v1/list?since=0")
ok "i2 since=0 full:true" "$(jget "$F0" 'd["full"]')" "True"
FN=$(curl -s "$U/api/v1/list?since=abc")
ok "i2 since=abc full:true" "$(jget "$FN" 'd["full"]')" "True"
ok "i2 empty-state cursor sentinel=1" "$(jget "$F1" 'd["cursor"]')" 1

# i3 free=1 过滤作用于全量对象
lock 0001 a >/dev/null; lock 0002 b >/dev/null
sleep 0.6
FF=$(curl -s "$U/api/v1/list?since=&free=1")
ok "i3 free=1 full has 98 items" "$(jget "$FF" 'len(d["delta"])')" 98

# i4 增量：游标推进、只含新行（+overlap 重复）
C=$(jget "$FF" 'd["cursor"]')
sleep 0.2
lock 0003 c >/dev/null
D=$(curl -s "$U/api/v1/list?since=$C")
ok "i4 delta full:false" "$(jget "$D" 'd["full"]')" "False"
ok "i4 delta contains 0003" "$(jget "$D" 'any(x["number"]=="0003" for x in d["delta"])')" "True"
ok "i4 delta cursor advanced" "$([ $(jget "$D" 'd["cursor"]') -gt $C ] && echo y)" y
C2=$(jget "$D" 'd["cursor"]')
sleep 0.2
D2=$(curl -s "$U/api/v1/list?since=$C2")
# 无新成交时：游标不前进，且不含比游标更新的行（overlap 重复行可能存在但幂等无害）
ok "i4 idle cursor unchanged" "$(jget "$D2" 'd["cursor"]')" "$C2"
ok "i4 idle delta no row newer than cursor" "$(jget "$D2" 'all(x["locked_at"]<=d["cursor"] for x in d["delta"])')" "True"

# i5 游标超前于最新 locked_at：空增量，游标回显
DF=$(curl -s "$U/api/v1/list?since=99999999999999")
ok "i5 future cursor empty delta" "$(jget "$DF" 'len(d["delta"])')" 0
ok "i5 future cursor echo" "$(jget "$DF" 'd["cursor"]')" 99999999999999

# i6 过旧游标：仍然正确返回（闭区间语义，无"过期"概念）
DO=$(curl -s "$U/api/v1/list?since=1")
N6=$(jget "$DO" 'len(d["delta"])')
ok "i6 ancient cursor returns all locked rows" "$([ ${N6:-0} -ge 3 ] && echo y)" y

# i7 同毫秒多行：手工构造 3 行同 locked_at，闭区间必须全部返回（幂等重复无害）
TS=$(sqlite3 $DB "SELECT locked_at FROM seat WHERE number='0003'")
sqlite3 $DB "UPDATE seat SET owner='x', locked_at=$TS WHERE number IN ('0010','0011','0012')"
sleep 0.3
DM=$(curl -s "$U/api/v1/list?since=$TS")
CNT=$(jget "$DM" 'sum(1 for x in d["delta"] if x["locked_at"]=='"$TS"')')
ok "i7 same-ms rows all present (>=4 with overlap)" "$([ ${CNT:-0} -ge 4 ] && echo y)" y

# i8 时钟回拨：OVERLAP(250ms) 内的回拨必须看得到；远超 OVERLAP 的看不到（协议代价，409 自愈兜底）
C3=$(jget "$D2" 'd["cursor"]')
BACK=$((C3 - 100))
sqlite3 $DB "UPDATE seat SET owner='rb', locked_at=$BACK WHERE number='0020'"
DR=$(curl -s "$U/api/v1/list?since=$C3")
ok "i8 backdated-in-overlap row visible" "$(jget "$DR" 'any(x["number"]=="0020" for x in d["delta"])')" "True"
BACK2=$((C3 - 60000))
sqlite3 $DB "UPDATE seat SET owner='rb2', locked_at=$BACK2 WHERE number='0021'"
DR2=$(curl -s "$U/api/v1/list?since=$C3")
ok "i8 backdated-beyond-overlap invisible (documented)" "$(jget "$DR2" 'any(x["number"]=="0021" for x in d["delta"])')" "False"

# i9 全部占满后：增量仍正常，全量对象 free=1 delta=[]，游标逻辑不崩。
#     注意：0021 被手工回拨 60s（超出 worker 副本的 OVERLAP 深扫窗口），副本永远看不到它——
#     这是副本陈旧的设计内代价（客户端 409 自愈）；占满断言先允许这 1 行泄漏，
#     再用 --keep 重启验证自愈（重启全量装载不受游标限制，回拨行也会被装载）。
for i in $(seq 1 100); do lock $(printf %04d $i) u >/dev/null; done
sleep 0.6
FE=$(curl -s "$U/api/v1/list?since=&free=1")
N9=$(jget "$FE" 'len(d["delta"])')
ok "i9 exhausted full free=1 <=1 phantom (backdated leak)" "$([ ${N9:-99} -le 1 ] && echo y)" y
SEATS=100 SYNC_MS=50 ./start.sh --keep >/dev/null
FE=$(curl -s "$U/api/v1/list?since=&free=1")
ok "i9 after --keep restart free=1 empty delta" "$(jget "$FE" 'len(d["delta"])')" 0
CLAST=$(jget "$FE" 'd["cursor"]')
DE=$(curl -s "$U/api/v1/list?since=$CLAST")
ok "i9 exhausted delta still answers" "$(jget "$DE" 'd["full"]')" "False"
ok "i9 lock any 409" "$(lock 0050 zz)" 409

# i10 gzip：全量对象 gzip 解压 == 明文；增量带 gzip 头时不压缩（响应小、动态生成，不值得）
G=$(curl -s --compressed "$U/api/v1/list?since=0")
ok "i10 gzip full object decompresses valid" "$(jget "$G" 'd["full"]')" "True"
H=$(curl -s -H 'Accept-Encoding: gzip' -o /dev/null -D - "$U/api/v1/list?since=$CLAST" 2>/dev/null | grep -i '^content-encoding' | tr -d '\r' || echo none)
ok "i10 delta not gzip encoded" "${H:-none}" "none"

ok "no lua errors" "$(grep -c '\[error\]' logs/error.log)" 0
./start.sh stop >/dev/null; exit $fail
