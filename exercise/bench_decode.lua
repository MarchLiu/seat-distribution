#!/usr/bin/env luajit
-- bench_decode.lua — LuaJIT micro benchmark:
-- cost of "arithmetic-code decode (mixed-radix + table lookup + string assembly)"
-- vs plain string.format number generation.
--
-- Run:  luajit bench_decode.lua
--
-- Encoding layout (0-based integer i, mixed radix, innermost layer first):
--   seg(10) -> date_idx(365) -> seat_letter(5) -> seat_row(20) -> car(16) -> train_idx(7000)
--   total space = 7000*16*20*5*365*10 = 40,880,000,000 (~4.1e10, far below 2^53)

local format = string.format
local concat = table.concat
local clock  = os.clock
local floor  = math.floor

-- ---------------------------------------------------------------------------
-- codebooks
-- ---------------------------------------------------------------------------
local NTRAIN, NCAR, NROW, NLETTER, NDATE, NSEG = 7000, 16, 20, 5, 365, 10
local SPACE = NTRAIN * NCAR * NROW * NLETTER * NDATE * NSEG

local trains = {}
for t = 1, NTRAIN do
  -- pseudo train numbers spread over G/D/K/C prefixes
  local p = (t % 4 == 0) and "G" or (t % 4 == 1) and "D" or (t % 4 == 2) and "K" or "C"
  trains[t - 1] = p .. (t % 997)  -- 0-based index lookup, like real codebook
end

local letters = { "A", "B", "C", "E", "F" } -- skip D per railway convention

-- 365 date strings precomputed (start 2024-01-01, non-leaf progression,
-- precomputing is legitimate: in production this is a static lookup table,
-- exactly like the trains codebook)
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

-- ---------------------------------------------------------------------------
-- decode helper: mixed-radix peeling.
-- innermost = seg, then date, letter, row, car, train
-- ---------------------------------------------------------------------------
-- radix products
local R_SEG    = NSEG                       -- 10
local R_DATE   = R_SEG  * NDATE             -- 3650
local R_LETTER = R_DATE * NLETTER           -- 18250
local R_ROW    = R_LETTER * NROW            -- 365000
local R_CAR    = R_ROW  * NCAR              -- 5840000
-- train = floor(i / R_CAR)

-- ---------------------------------------------------------------------------
-- benchmark harness
-- ---------------------------------------------------------------------------
local ROUNDS = 5
local ITERS  = 1000000

local sink = 0 -- anti-dead-code sink (accumulated string length / numbers)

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
  return best / ITERS * 1e9 -- ns per iteration
end

-- ---------------------------------------------------------------------------
-- path A: baseline — pure string.format number generation (current system)
-- ---------------------------------------------------------------------------
local function pathA(i)
  local s = format("%08d", i)
  sink = sink + #s
end

-- ---------------------------------------------------------------------------
-- path B: arithmetic decode + lookup + string concatenation with ..
-- ---------------------------------------------------------------------------
local function pathB(i)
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
  local s = trains[train] .. "/" .. dates[date] .. "/" .. car .. "车"
            .. (row + 1) .. letters[letter + 1] .. "/区间" .. (seg + 1)
  sink = sink + #s
end

-- ---------------------------------------------------------------------------
-- path C: same decode, but assembled with table.concat (reused scratch buffer)
-- ---------------------------------------------------------------------------
local buf = {}
local function pathC(i)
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
  buf[1] = trains[train]
  buf[2] = "/"
  buf[3] = dates[date]
  buf[4] = "/"
  buf[5] = car
  buf[6] = "车"
  buf[7] = row + 1
  buf[8] = letters[letter + 1]
  buf[9] = "/区间"
  buf[10] = seg + 1
  local s = concat(buf)
  sink = sink + #s
end

-- ---------------------------------------------------------------------------
-- path D: decode + lookup only, NO string assembly (structured result cost)
-- ---------------------------------------------------------------------------
local function pathD(i)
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
  -- touch the lookups so they are not dead code, but assemble nothing
  sink = sink + #trains[train] + #dates[date] + car + row + letter + seg
end

-- ---------------------------------------------------------------------------
-- path E: decode + lookup, assembled with one multi-arg string.format
-- ---------------------------------------------------------------------------
local function pathE(i)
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
  local s = format("%s/%s/%d车%d%s/区间%d",
                   trains[train], dates[date], car, row + 1,
                   letters[letter + 1], seg + 1)
  sink = sink + #s
end

-- ---------------------------------------------------------------------------
-- warmup (JIT compile all paths)
-- ---------------------------------------------------------------------------
for n = 1, 200000 do
  local i = n * 7
  pathA(i); pathB(i); pathC(i); pathD(i); pathE(i)
end

-- ---------------------------------------------------------------------------
-- sample outputs (sanity check that decode produces real descriptions)
-- ---------------------------------------------------------------------------
do
  local i = 123456789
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
  print("sample decode i=123456789:",
        trains[train] .. "/" .. dates[date] .. "/" .. car .. "车"
        .. (row + 1) .. letters[letter + 1] .. "/区间" .. (seg + 1))
end

print(format("space size: %.3e  (%.2f 亿)", SPACE, SPACE / 1e8))
print(format("rounds: %d x %d iters, best-of-rounds, timer=os.clock (CPU time)", ROUNDS, ITERS))
print("")

-- ---------------------------------------------------------------------------
-- run
-- ---------------------------------------------------------------------------
local a = bench(pathA)
local b = bench(pathB)
local c = bench(pathC)
local d = bench(pathD)
local e = bench(pathE)

print(format("A  format%%08d baseline      : %8.1f ns/op", a))
print(format("B  decode+concat(..)         : %8.1f ns/op   x%.2f vs A   (+%.1f ns)", b, b / a, b - a))
print(format("C  decode+table.concat       : %8.1f ns/op   x%.2f vs A   (+%.1f ns)", c, c / a, c - a))
print(format("D  decode only (no string)   : %8.1f ns/op   x%.2f vs A   (+%.1f ns)", d, d / a, d - a))
print(format("E  decode+format multi-arg   : %8.1f ns/op   x%.2f vs A   (+%.1f ns)", e, e / a, e - a))
print("")
print(format("string assembly cost: B-D = %.1f ns, C-D = %.1f ns", b - d, c - d))
print(format("arith+lookup share of B: %.0f%%, string share: %.0f%%",
             (d) / b * 100, (b - d) / b * 100))
print("")
-- derived estimates
local per_req_ns = 1.2e6 -- 1.2 ms per request budget
print(format("in a 1.2ms request budget: B costs %.2f%% of budget per decode", b / per_req_ns * 100))
print(format("full enumeration 900k decodes: B %.1f ms, C %.1f ms, D %.1f ms, A %.1f ms",
             b * 9e5 / 1e6, c * 9e5 / 1e6, d * 9e5 / 1e6, a * 9e5 / 1e6))
print("")
print("sink (anti-dead-code):", sink)
print("jit:", jit and jit.version or "?", jit and jit.arch or "?")
