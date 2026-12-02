#!/usr/bin/env luajit
-- bench_decode_full.lua — LuaJIT micro benchmark:
-- cost of FULL-ELEMENT ticket decode (mixed-radix peel + multi-level table
-- lookup chain: train -> stops -> seg inversion -> station names -> date)
-- with / without final string materialization.
--
-- Run:  luajit bench_decode_full.lua
--
-- Target description shape:  "G123/2024-01-15/5车12A/北京南-南京南"
--
-- Encoding layout (0-based integer i, mixed radix, innermost layer first):
--   seg_idx(105) -> date_idx(365) -> seat_letter(5) -> seat_row(20)
--   -> car(16) -> train_idx(7000)
--   total space = 7000*16*20*5*365*105 = 4.2924e11 (far below 2^53)
--
-- Methodology matches bench_decode.lua:
--   LuaJIT, 5 rounds x 1e6 iters, best-of-rounds, os.clock, monotonically
--   increasing i (anti-dead-code), warmup, sink accumulation.

local format = string.format
local clock  = os.clock
local floor  = math.floor

-- ---------------------------------------------------------------------------
-- encoding space
-- ---------------------------------------------------------------------------
local NTRAIN, NCAR, NROW, NLETTER, NDATE, NSEG = 7000, 16, 20, 5, 365, 105
local SPACE = NTRAIN * NCAR * NROW * NLETTER * NDATE * NSEG

-- radix products
local R_SEG    = NSEG                       -- 105
local R_DATE   = R_SEG  * NDATE             -- 38325
local R_LETTER = R_DATE * NLETTER           -- 191625
local R_ROW    = R_LETTER * NROW            -- 3832500
local R_CAR    = R_ROW  * NCAR              -- 61320000
-- train = floor(i / R_CAR)

-- ---------------------------------------------------------------------------
-- codebook 1: station_names — 5000 utf8 Chinese station names.
-- Synthesized pool of realistic 2-4 char city/landmark names + suffix
-- 站/东/南/西/北/虹桥 style terminals, so byte lengths (utf8: 3 bytes/char)
-- sit in the realistic 6-15 byte band.
-- ---------------------------------------------------------------------------
local NSTAT = 5000
local city_pool = {
  "北京", "上海", "广州", "深圳", "南京", "杭州", "武汉", "成都", "西安", "重庆",
  "天津", "苏州", "长沙", "郑州", "青岛", "济南", "福州", "合肥", "昆明", "沈阳",
  "大连", "厦门", "宁波", "无锡", "佛山", "东莞", "太原", "长春", "哈尔滨", "贵阳",
  "南宁", "兰州", "乌鲁木齐", "石家庄", "南昌", "温州", "珠海", "常州", "徐州", "扬州",
}
local mid_pool = {
  "", "", "", "金", "虎", "龙", "云", "清", "石", "江",
}
local term_pool = {
  "", "站", "东", "南", "西", "北", "虹桥", "南站", "北站", "东站",
}

local station_names = {}
do
  local n = 0
  for c = 1, #city_pool do
    for m = 1, #mid_pool do
      for t = 1, #term_pool do
        n = n + 1
        if n > NSTAT then break end
        -- numbered variants spread byte length and keep names unique
        local base = city_pool[c] .. mid_pool[m] .. term_pool[t]
        if (n % 3) == 0 then
          station_names[n] = base .. (n % 97)
        else
          station_names[n] = base
        end
      end
      if n > NSTAT then break end
    end
    if n > NSTAT then break end
  end
  -- pad the remainder with numbered variants if the combinatorial pool ran short
  while n < NSTAT do
    n = n + 1
    station_names[n] = city_pool[(n % #city_pool) + 1] .. term_pool[(n % #term_pool) + 1] .. n
  end
end
-- station_names is 1-based here; copy into a 0-based array for lookup style
-- consistent with the trains codebook.
local stations = {}
for k = 1, NSTAT do stations[k - 1] = station_names[k] end
station_names = nil

-- ---------------------------------------------------------------------------
-- codebook 2: trains — 7000 train numbers, G/D/K prefix mix.
-- ---------------------------------------------------------------------------
local trains = {}
for t = 1, NTRAIN do
  local p = (t % 3 == 0) and "G" or (t % 3 == 1) and "D" or "K"
  trains[t - 1] = p .. (t % 997)
end

-- ---------------------------------------------------------------------------
-- codebook 3: train_stops — per train, 8..15 station indices (random length).
-- Lists shorter than 15 are padded by repeating their terminal station so a
-- position lookup never misses; the padding does not affect the benchmark
-- cost model (same table-read count) and mirrors real padding-free lookup.
-- Deterministic LCG so the build is reproducible.
-- ---------------------------------------------------------------------------
local MAXSTOPS = 15
local train_stops = {}
do
  local seed = 12345
  local function rnd(n)
    seed = (seed * 1103515245 + 12345) % 2147483648
    return seed % n
  end
  for t = 0, NTRAIN - 1 do
    local len = 8 + rnd(8) -- 8..15 stops
    local stops = {}
    for p = 1, len do
      stops[p] = rnd(NSTAT)
    end
    for p = len + 1, MAXSTOPS do
      stops[p] = stops[len] -- pad with terminal station
    end
    train_stops[t] = stops
  end
end

-- ---------------------------------------------------------------------------
-- codebook 4: seg inversion — uniform upper-bound scheme.
-- max 15 stops => C(15,2) = 105 segments. Precomputed 105-entry lookup:
-- seg_idx (0-based) -> {from_pos, to_pos}, both 1-based positions with
-- from_pos < to_pos, enumerated in lexicographic order.
-- ---------------------------------------------------------------------------
local seg_table = {}
do
  local idx = 0
  for f = 1, MAXSTOPS - 1 do
    for t = f + 1, MAXSTOPS do
      seg_table[idx] = f * 256 + t -- packed pair, cheap to store/read
      idx = idx + 1
    end
  end
  assert(idx == NSEG, "seg table must have exactly 105 entries")
end

-- real-time combinatorial inversion (for path G comparison):
-- given seg_idx (0-based, lexicographic enumeration over pairs (f,t),
-- 1<=f<t<=15), recover (f,t) without a table.
-- number of pairs starting at f is (15 - f); cumulative counts:
--   f=1 -> 14, f=2 -> 13, ... f=14 -> 1
local function seg_invert_rt(seg)
  -- find from_pos: largest f with cum(f-1) <= seg, cum(f) = sum_{k=1..f}(15-k)
  local f = 1
  local acc = 0
  while true do
    local width = MAXSTOPS - f
    if seg < acc + width then
      local t = f + 1 + (seg - acc)
      return f, t
    end
    acc = acc + width
    f = f + 1
  end
end

-- ---------------------------------------------------------------------------
-- dates codebook (same construction as bench_decode.lua)
-- ---------------------------------------------------------------------------
local dates = {}
do
  local mdays = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
  local idx = 0
  for m = 1, 12 do
    for d = 1, mdays[m] do
      dates[idx] = format("2024-%02d-%02d", m, d)
      idx = idx + 1
      if idx >= NDATE then break end
    end
    if idx >= NDATE then break end
  end
end

local letters = { "A", "B", "C", "E", "F" }

-- ---------------------------------------------------------------------------
-- benchmark harness (identical to bench_decode.lua)
-- ---------------------------------------------------------------------------
local ROUNDS = 5
local ITERS  = 1000000

local sink = 0

local function bench(fn)
  local best = math.huge
  for _ = 1, ROUNDS do
    collectgarbage("collect")
    local i = 0
    local t0 = clock()
    for n = 1, ITERS do
      fn(i)
      i = i + 1
      if i >= SPACE then i = 0 end
    end
    local dt = clock() - t0
    if dt < best then best = dt end
  end
  return best / ITERS * 1e9
end

-- ---------------------------------------------------------------------------
-- shared mixed-radix peel
-- ---------------------------------------------------------------------------
local function peel(i)
  local train  = floor(i / R_CAR)
  local r      = i - train * R_CAR
  local car    = floor(r / R_ROW)
  r            = r - car * R_ROW
  local row    = floor(r / R_LETTER)
  r            = r - row * R_LETTER
  local letter = floor(r / R_DATE)
  r            = r - letter * R_DATE
  local date   = floor(r / R_SEG)
  local seg    = r - date * R_SEG
  return train, car, row, letter, date, seg
end

-- ---------------------------------------------------------------------------
-- path A (anchor, re-measured): pure string.format number generation
-- ---------------------------------------------------------------------------
local function pathA(i)
  local s = format("%08d", i)
  sink = sink + #s
end

-- ---------------------------------------------------------------------------
-- path E: FULL decode + string materialization with `..`
--   peel -> trains[train] -> train_stops[train] -> seg table -> positions
--   -> station indices -> Chinese station names -> date string -> concat
-- ---------------------------------------------------------------------------
local function pathE(i)
  local train, car, row, letter, date, seg = peel(i)
  local pair    = seg_table[seg]
  local frompos = floor(pair / 256)
  local topos   = pair - frompos * 256
  local stops   = train_stops[train]
  local fromst  = stations[stops[frompos]]
  local tost    = stations[stops[topos]]
  local s = trains[train] .. "/" .. dates[date] .. "/" .. car .. "车"
            .. (row + 1) .. letters[letter + 1] .. "/" .. fromst .. "-" .. tost
  sink = sink + #s
end

-- ---------------------------------------------------------------------------
-- path F: same full decode, NO string assembly — arithmetic + lookups only,
-- byte-length accumulation as the anti-optimization sink.
-- ---------------------------------------------------------------------------
local function pathF(i)
  local train, car, row, letter, date, seg = peel(i)
  local pair    = seg_table[seg]
  local frompos = floor(pair / 256)
  local topos   = pair - frompos * 256
  local stops   = train_stops[train]
  local fromst  = stations[stops[frompos]]
  local tost    = stations[stops[topos]]
  sink = sink + #trains[train] + #dates[date] + car + row + letter
         + #fromst + #tost
end

-- ---------------------------------------------------------------------------
-- path G1: seg inversion REAL-TIME (combinatorial scan, no table) + full
-- decode, no string assembly. Everything else identical to F.
-- ---------------------------------------------------------------------------
local function pathG1(i)
  local train, car, row, letter, date, seg = peel(i)
  local frompos, topos = seg_invert_rt(seg)
  local stops   = train_stops[train]
  local fromst  = stations[stops[frompos]]
  local tost    = stations[stops[topos]]
  sink = sink + #trains[train] + #dates[date] + car + row + letter
         + #fromst + #tost
end

-- ---------------------------------------------------------------------------
-- path G2: seg inversion via precomputed 105-entry table + full decode,
-- no string assembly. (This is exactly F; measured again inside the G pair
-- so the G comparison stands alone numerically.)
-- ---------------------------------------------------------------------------
local function pathG2(i)
  local train, car, row, letter, date, seg = peel(i)
  local pair    = seg_table[seg]
  local frompos = floor(pair / 256)
  local topos   = pair - frompos * 256
  local stops   = train_stops[train]
  local fromst  = stations[stops[frompos]]
  local tost    = stations[stops[topos]]
  sink = sink + #trains[train] + #dates[date] + car + row + letter
         + #fromst + #tost
end

-- ---------------------------------------------------------------------------
-- warmup: compile all paths
-- ---------------------------------------------------------------------------
for n = 1, 200000 do
  local i = n * 7
  pathA(i); pathE(i); pathF(i); pathG1(i); pathG2(i)
end

-- ---------------------------------------------------------------------------
-- sanity sample
-- ---------------------------------------------------------------------------
do
  local i = 123456789
  local train, car, row, letter, date, seg = peel(i)
  local pair    = seg_table[seg]
  local frompos = floor(pair / 256)
  local topos   = pair - frompos * 256
  local stops   = train_stops[train]
  print("sample decode i=123456789:",
        trains[train] .. "/" .. dates[date] .. "/" .. car .. "车"
        .. (row + 1) .. letters[letter + 1] .. "/"
        .. stations[stops[frompos]] .. "-" .. stations[stops[topos]])
  -- verify real-time inversion matches the table for every seg
  for s = 0, NSEG - 1 do
    local pk = seg_table[s]
    local tf = floor(pk / 256)
    local tt = pk - tf * 256
    local rf, rt = seg_invert_rt(s)
    assert(rf == tf and rt == tt, "seg inversion mismatch at " .. s)
  end
  print("seg inversion self-check: 105/105 entries match real-time computation")
  -- station name byte-length profile
  local mn, mx, tot = 999, 0, 0
  for k = 0, NSTAT - 1 do
    local l = #stations[k]
    if l < mn then mn = l end
    if l > mx then mx = l end
    tot = tot + l
  end
  print(format("station_names: %d entries, utf8 bytes min=%d max=%d mean=%.1f",
               NSTAT, mn, mx, tot / NSTAT))
end

print(format("space size: %.3e  (%.2f 亿)", SPACE, SPACE / 1e8))
print(format("rounds: %d x %d iters, best-of-rounds, timer=os.clock (CPU time)", ROUNDS, ITERS))
print("")

-- ---------------------------------------------------------------------------
-- run
-- ---------------------------------------------------------------------------
local a  = bench(pathA)
local e  = bench(pathE)
local f  = bench(pathF)
local g1 = bench(pathG1)
local g2 = bench(pathG2)

print(format("A   format%%08d anchor            : %8.1f ns/op", a))
print(format("E   full decode + concat(..)      : %8.1f ns/op   x%.2f vs A", e, e / a))
print(format("F   full decode, no materialize   : %8.1f ns/op   x%.2f vs A", f, f / a))
print(format("G1  seg invert real-time + decode : %8.1f ns/op", g1))
print(format("G2  seg invert table     + decode : %8.1f ns/op", g2))
print("")
print(format("materialization cost E-F         : %8.1f ns/op  (%.0f%% of E is string assembly)",
             e - f, (e - f) / e * 100))
print(format("seg inversion: real-time - table : %8.1f ns/op  (table lookup saves x%.2f)",
             g1 - g2, g1 / g2))
print(format("arith+lookup share of E          : %.0f%%   string share: %.0f%%",
             f / e * 100, (e - f) / e * 100))
print("")
local per_req_ns = 1.2e6
print(format("in a 1.2ms request budget: E costs %.2f%% of budget per full decode", e / per_req_ns * 100))
print(format("full enumeration 900k full decodes: E %.1f ms, F %.1f ms, A %.1f ms",
             e * 9e5 / 1e6, f * 9e5 / 1e6, a * 9e5 / 1e6))
print("")
if e / per_req_ns < 0.02 then
  print("conclusion: full-element decode is a negligible share of any ms-scale request budget — decode is NOT the hot path.")
elseif e / per_req_ns < 0.1 then
  print("conclusion: full-element decode is a minor share of the request budget — hot path lies elsewhere but decode is measurable.")
else
  print("conclusion: full-element decode dominates the request budget — decode IS the hot path.")
end
print("")
print("sink (anti-dead-code):", sink)
print("jit:", jit and jit.version or "?", jit and jit.arch or "?")
