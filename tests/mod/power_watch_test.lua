-- Offline tests for the power early warning (scripts/power_watch.lua) and its
-- ride on the ambient ALERTS digest (scripts/alerts.lua): boiler fuel running
-- low, a negative balance of a mined fuel, the coal death spiral (electric
-- drills on coal short of power), fueled generators at their capacity and
-- accumulators draining. Signals latch with hysteresis so a flapping
-- condition never floods the line.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

local S = { normal = 1, working = 2, no_power = 3, no_fuel = 4, low_power = 5, no_input_fluid = 7,
  waiting_for_source_items = 6, waiting_for_space_in_destination = 11 }
_G.defines = { entity_status = S,
  flow_precision_index = { five_seconds = 0, one_minute = 1, ten_minutes = 2, one_hour = 3, ten_hours = 4 } }
_G.storage = {}
_G.game = { tick = 1000 }
_G.prototypes = {
  entity = { { type = "boiler" }, { type = "reactor" }, { type = "generator" }, { type = "electric-pole" },
    { type = "accumulator" }, { type = "mining-drill" }, { type = "assembling-machine" } },
  get_entity_filtered = function()
    return {
      coal = { name = "coal", mineable_properties = { products = { { type = "item", name = "coal" } } } },
      ["iron-ore"] = { name = "iron-ore", mineable_properties = { products = { { type = "item", name = "iron-ore" } } } },
    }
  end,
  item = { coal = { fuel_value = 4000000, fuel_categories = { "chemical" } }, ["iron-ore"] = { fuel_value = 0 } },
}

-- world -------------------------------------------------------------------
local world = { gens = {}, engines = {}, poles = {}, accs = {}, drills = {}, other = {} }
local item_flow = { coal = { input = 0, output = 0 } } -- ten-minute counts
local net_out = {} -- network id -> { [generator name] = J/tick over the last minute }

local function list_of(t)
  local out = {}
  for _, e in ipairs(t) do out[#out + 1] = e end
  return out
end

local function by_type(types)
  local want = {}
  if type(types) == "string" then want[types] = true else for _, t in ipairs(types or {}) do want[t] = true end end
  local out = {}
  for _, group in ipairs({ world.gens, world.engines, world.poles, world.accs, world.drills, world.other }) do
    for _, e in ipairs(group) do
      if not types or want[e.type] then out[#out + 1] = e end
    end
  end
  return out
end

local nauvis = { name = "nauvis", index = 1, valid = true }
function nauvis.count_entities_filtered() return 1 end
function nauvis.get_chunks()
  local n = 0
  return function() n = n + 1 if n == 1 then return { x = 0, y = 0 } end end
end
function nauvis.find_entities_filtered(f) return by_type(f.type) end

local force = { name = "player", valid = true }
function force.get_item_production_statistics()
  return {
    get_flow_count = function(p)
      local row = item_flow[p.name] or { input = 0, output = 0 }
      return row[p.category] or 0
    end,
  }
end

local character = { name = "agent", position = { x = 0, y = 0 }, surface = nauvis, force = force }
package.loaded["scripts.companion"] = {
  require_companion = function() return character end,
  get = function() return character end,
  touch = function() end,
  set_context = function() end,
  context = function() return "agent" end,
}
-- fog of war: entities flagged hidden stand on ground the force never saw
local fog = false
package.loaded["scripts.vision"] = { known_fn = function() return function() return not fog end end }
package.loaded["scripts.perceive"] = {}

local power_watch = require("scripts.power_watch")
local alerts = require("scripts.alerts")
local watch = require("scripts.watch")

-- builders ----------------------------------------------------------------
local function boiler(coal, burning)
  local inv = {
    get_contents = function()
      if coal > 0 then return { { name = "coal", count = coal, quality = "normal" } } end
      return {}
    end,
  }
  return { valid = true, name = "boiler", type = "boiler", status = S.working,
    position = { x = 0, y = 0 },
    burner = { inventory = inv, remaining_burning_fuel = burning or 0, fuel_categories = { chemical = true },
      currently_burning = (burning or 0) > 0 and { name = { name = "coal" } } or nil } }
end
local function set_boilers(n, coal, burning)
  world.gens = {}
  for _ = 1, n do world.gens[#world.gens + 1] = boiler(coal, burning) end
end
local function engine(net)
  return { valid = true, name = "steam-engine", type = "generator", status = S.working, electric_network_id = net,
    position = { x = 0, y = 0 }, quality = "normal",
    prototype = { get_max_energy_production = function() return 15000 end } } -- 900 kW
end
local function pole(net)
  return { valid = true, name = "small-electric-pole", type = "electric-pole", electric_network_id = net,
    position = { x = 0, y = 0 },
    electric_network_statistics = {
      output_counts = { ["steam-engine"] = 1 },
      get_flow_count = function(p)
        if p.category ~= "output" then return 0 end
        -- the generators' load is read over the last five seconds
        if p.precision_index ~= defines.flow_precision_index.five_seconds then return 0 end
        return (net_out[net] or {})[p.name] or 0
      end,
    } }
end
local function acc(energy)
  return { valid = true, name = "accumulator", type = "accumulator", energy = energy,
    electric_buffer_size = 5000000, position = { x = 0, y = 0 } }
end
local function drill(status, electric, ore)
  return { valid = true, name = "electric-mining-drill", type = "mining-drill", status = status,
    position = { x = 0, y = 0 }, mining_target = { name = ore or "coal" },
    burner = (not electric) and { inventory = { get_contents = function() return {} end } } or nil }
end

local function advance(t) game.tick = game.tick + (t or 61) end
-- the background watch reads the world (at most one reading per 60 ticks, so
-- that a test's calls in a row see one state, as in the game)
local read_tick
local function pass()
  if read_tick and game.tick - read_tick < 60 then return end
  read_tick = game.tick
  watch.refresh(nauvis, force)
end
local function active()
  pass()
  local out = {}
  for _, w in ipairs(power_watch.active(nauvis, force)) do out[w.signal] = w.detail end
  return out
end
local function line() pass() return alerts.line("agent") end

-- 1: healthy boilers: nothing ------------------------------------------------
set_boilers(4, 5, 2000000)
check(next(active()) == nil, "full boilers: no power warning")
check(line() == nil, "first ALERTS call takes the baseline silently")
advance()
check(line() == nil, "steady state stays silent")

-- 2: boilers running low latch after the enter delay ------------------------
set_boilers(4, 1, 2000000)
advance()
check(active()["fuel-low"] == nil, "a single low sample does not raise yet")
advance(130)
local w = active()["fuel-low"]
check(w ~= nil, "low fuel persisting past the enter delay raises fuel-low")
check(w and w:find("4 of 4 boiler", 1, true) ~= nil, "detail counts the low boilers: " .. tostring(w))
local l = line()
check(l and l:match("^ALERTS: POWER fuel%-low: ") ~= nil, "ALERTS line leads with the power warning: " .. tostring(l))
check(l and not l:find(", ", #"ALERTS: POWER", true), "a power part carries no ', ' (the digest separator)")
advance()
check(line() == nil, "an active warning is reported once, not on every call")

-- 3: refilled boilers clear only after the exit delay -------------------------
set_boilers(4, 5, 2000000)
advance()
check(active()["fuel-low"] ~= nil, "a refill does not clear at once (hysteresis)")
check(line() == nil, "still silent inside the exit delay")
-- a short relapse inside the exit window restarts it, without a new line
set_boilers(4, 1, 2000000)
advance()
check(line() == nil, "relapse while active: silent")
set_boilers(4, 5, 2000000)
advance()
active() -- first sample (one pass)
advance(power_watch.EXIT_TICKS + 1)
check(active()["fuel-low"] == nil, "clear for the whole exit delay drops fuel-low")
l = line()
check(l == "ALERTS: POWER fuel-low cleared", "the clearing is reported once: " .. tostring(l))
advance()
check(line() == nil, "and not again")

-- 4: empty boilers are no-fuel (map_warnings' class), not fuel-low -----------
set_boilers(4, 0, 0)
advance()
active() -- first sample (one pass)
advance(130)
check(active()["fuel-low"] == nil, "boilers without any fuel are not fuel-low")

-- 5: flapping below the enter delay never raises ------------------------------
set_boilers(4, 1, 2000000)
advance()
active()
set_boilers(4, 5, 2000000)
advance(130)
check(active()["fuel-low"] == nil, "low for one sample only: never raised")
check(line() == nil, "nothing on the line for a flap")

-- 6: negative coal balance --------------------------------------------------
item_flow.coal = { input = 100, output = 200 }
advance()
active() -- first sample (one pass)
advance(130)
local b = active()["fuel-balance"]
check(b ~= nil, "coal used faster than mined raises fuel-balance")
check(b and b:find("coal", 1, true) and b:find("-10/min", 1, true), "detail names the fuel and the net rate: " .. tostring(b))
item_flow.coal = { input = 195, output = 200 }
active()
advance(power_watch.EXIT_TICKS + 61)
check(active()["fuel-balance"] ~= nil, "a small deficit keeps it (inside the hysteresis band)")
item_flow.coal = { input = 205, output = 200 }
advance()
active() -- first sample (one pass)
advance(power_watch.EXIT_TICKS + 1)
check(active()["fuel-balance"] == nil, "a surplus clears it")
item_flow.coal = { input = 199, output = 200 }
advance()
active() -- first sample (one pass)
advance(130)
check(active()["fuel-balance"] == nil, "a deficit inside the noise margin never raises")
line() -- baseline

-- 7: death spiral -----------------------------------------------------------
set_boilers(4, 1, 2000000)
world.drills = { drill(S.low_power, true), drill(S.no_power, true), drill(S.working, true), drill(S.low_power, false) }
advance()
active() -- first sample (one pass)
advance(130)
local d = active()["death-spiral"]
check(d ~= nil, "electric coal drills short of power while boilers run low: death-spiral")
check(d and d:find("2 electric drills of 3 on coal", 1, true), "counts only electric drills short of power: " .. tostring(d))
check(d and d:find("boilers run low", 1, true), "names the cause: " .. tostring(d))
l = line()
check(l and l:match("^ALERTS: POWER death%-spiral: ") ~= nil, "death-spiral leads the line: " .. tostring(l))
check(l and l:find("POWER fuel-low: ", 1, true), "fuel-low rides along")
world.drills = { drill(S.low_power, true) }
set_boilers(4, 5, 2000000)
advance()
active() -- first sample (one pass)
advance(power_watch.EXIT_TICKS + 1)
check(active()["death-spiral"] == nil, "drills short of power alone (boilers fine) is no spiral")
-- the end of the spiral: the boilers are already out of fuel
set_boilers(4, 0, 0)
-- an empty reactor burns no coal: it is not named
world.gens[#world.gens + 1] = { valid = true, name = "nuclear-reactor", type = "reactor", status = S.no_fuel,
  position = { x = 0, y = 0 }, burner = { inventory = { get_contents = function() return {} end },
    remaining_burning_fuel = 0, fuel_categories = { nuclear = true } } }
world.drills = { drill(S.no_power, true), drill(S.no_power, true, "iron-ore") }
advance()
active()
advance(130)
d = active()["death-spiral"]
check(d ~= nil, "electric coal drills without power and boilers out of fuel: still the spiral")
check(d and d:find("4 boilers are out of fuel", 1, true), "names the empty boilers: " .. tostring(d))
check(d and d:find("1 electric drill of 1 on coal", 1, true), "only drills on a fuel count (not iron ore): " .. tostring(d))
check(d and not d:find("reactor", 1, true), "the empty reactor is not a cause for coal: " .. tostring(d))
set_boilers(4, 5, 2000000)
world.drills = {}
advance()
active()
advance(power_watch.EXIT_TICKS + 1)
active()
line()

-- 8: generators at capacity -------------------------------------------------
world.engines = { engine(1), engine(1) }
world.poles = { pole(1) }
net_out[1] = { ["steam-engine"] = 28000 } -- of 30000
advance()
active() -- first sample (one pass)
advance(130)
local n = active()["near-capacity"]
check(n ~= nil, "fueled generators at >= 90% of capacity raise near-capacity")
check(n and n:find("93%", 1, true) and n:find("the next load tips the grid", 1, true), "detail gives the load: " .. tostring(n))
net_out[1] = { ["steam-engine"] = 25000 }
active()
advance(power_watch.EXIT_TICKS + 61)
check(active()["near-capacity"] ~= nil, "83% keeps it (hysteresis band)")
net_out[1] = { ["steam-engine"] = 20000 }
advance()
active() -- first sample (one pass)
advance(power_watch.EXIT_TICKS + 1)
check(active()["near-capacity"] == nil, "under 80% clears it")
-- generators starved of steam don't count as capacity: the rest is at its limit
world.engines = { engine(1), engine(1), engine(1), engine(1) }
world.engines[3].status = S.no_input_fluid
world.engines[4].status = S.no_input_fluid
net_out[1] = { ["steam-engine"] = 30000 }
advance()
active()
advance(130)
n = active()["near-capacity"]
check(n ~= nil, "two of four engines without steam: the other two at 100% raise near-capacity")
check(n and n:find("100%", 1, true) and n:find("2 without steam or fuel", 1, true), "detail notes the idle ones: " .. tostring(n))
check(n and n:find("no headroom left", 1, true), "at the limit it says so: " .. tostring(n))
world.engines = { engine(1), engine(1) }
net_out[1] = {}
advance()
active()
advance(power_watch.EXIT_TICKS + 1)
active()
line()

-- 9: accumulators draining --------------------------------------------------
world.accs = { acc(1000000), acc(1000000) } -- 20%
advance()
active()
world.accs = { acc(700000), acc(700000) } -- 14%, falling
advance()
active()
world.accs = { acc(600000), acc(600000) }
advance(130)
local a = active()["accumulators-low"]
check(a ~= nil, "accumulators under 20% and falling raise accumulators-low")
check(a and a:find("12%", 1, true), "detail gives the charge: " .. tostring(a))
world.accs = { acc(1250000), acc(1250000) } -- 25%
active()
advance(power_watch.EXIT_TICKS + 61)
check(active()["accumulators-low"] ~= nil, "charging to 25% keeps it (band)")
world.accs = { acc(2000000), acc(2000000) } -- 40%
advance()
active() -- first sample (one pass)
advance(power_watch.EXIT_TICKS + 1)
check(active()["accumulators-low"] == nil, "40% clears it")
world.accs = { acc(500000), acc(500000) }
advance()
active()
advance(130)
check(active()["accumulators-low"] == nil, "a low but steady charge (not falling) does not raise")
world.accs = {}
line()

-- 10: alongside the status counts --------------------------------------------
set_boilers(4, 1, 2000000)
world.other = { { valid = true, name = "assembling-machine-1", type = "assembling-machine", status = S.no_power,
  position = { x = 0, y = 0 } } }
advance()
active()
advance(130)
l = line()
check(l and l:match("^ALERTS: POWER fuel%-low: .-, no%-power 1 %(%+1 since your last call%)$") ~= nil,
  "power part first, then the status counts: " .. tostring(l))

-- 11: a broken power scan never breaks the digest ------------------------------
local booms = 0
local broken = boiler(1, 2000000)
broken.burner.inventory.get_contents = function() booms = booms + 1 error("boom") end
world.gens[#world.gens + 1] = broken
advance()
world.other[2] = { valid = true, name = "assembling-machine-1", type = "assembling-machine", status = S.no_power,
  position = { x = 0, y = 0 } }
l = line()
check(booms > 0, "the power reading really raised")
check(l and l:find("no-power 2", 1, true) ~= nil, "status counts still reported when the power scan raises: " .. tostring(l))
check(type(power_watch.active(nauvis, force)) == "table", "active() returns a list even when the scan raises")

-- 12: failed readings are no all-clear ----------------------------------------
check(active()["fuel-low"] ~= nil, "fuel-low is still active while the scan fails")
for _ = 1, 3 do
  advance(power_watch.EXIT_TICKS / 2 + 1)
  active()
end
check(active()["fuel-low"] ~= nil, "failed scans for longer than the exit delay do not clear fuel-low")
l = line()
check(not (l and l:find("cleared", 1, true)), "no 'cleared' without a healthy reading: " .. tostring(l))
set_boilers(4, 5, 2000000)
advance()
active()
check(active()["fuel-low"] ~= nil, "the first healthy reading starts the exit delay, it does not end it")
advance(power_watch.EXIT_TICKS + 1)
check(active()["fuel-low"] == nil, "healthy for the whole exit delay clears it")
line()

local function settle()
  set_boilers(4, 5, 2000000)
  world.drills, world.engines, world.poles, world.accs, world.other = {}, {}, {}, {}, {}
  advance()
  active()
  advance(power_watch.EXIT_TICKS + 1)
  active()
  line()
end

-- 13: a transition survives a digest that failed ----------------------------------
set_boilers(4, 1, 2000000)
advance()
active()
advance(130)
check(active()["fuel-low"] ~= nil, "fuel-low raised")
local seen = storage.alert_seen
storage.alert_seen = 5 -- not a table: the digest fails half-way
check(line() == nil, "a digest that raises is dropped")
storage.alert_seen = seen
advance()
l = line()
check(l and l:find("POWER fuel-low: ", 1, true) ~= nil, "the next digest still reports the raise: " .. tostring(l))
settle()

-- 14: an idle boiler holding one fuel item is not running low ----------------------
set_boilers(4, 1, 0)
advance()
active()
advance(130)
check(active()["fuel-low"] == nil, "boilers with one coal that are not burning are not fuel-low")
settle()

-- 15: fog of war: generators on unseen ground are not read ---------------------
set_boilers(4, 1, 2000000)
fog = true
advance()
active()
advance(130)
check(active()["fuel-low"] == nil, "low boilers on ground the force never saw raise nothing")
fog = false
settle()

-- 16: the death spiral needs a shortage of the drills' own fuel ----------------
local function reactor(cells, burning)
  return { valid = true, name = "nuclear-reactor", type = "reactor", status = S.working,
    position = { x = 0, y = 0 }, burner = { inventory = { get_contents = function()
      if cells > 0 then return { { name = "uranium-fuel-cell", count = cells, quality = "normal" } } end
      return {}
    end }, remaining_burning_fuel = burning, fuel_categories = { nuclear = true },
      currently_burning = burning > 0 and { name = { name = "uranium-fuel-cell" } } or nil } }
end
set_boilers(4, 5, 2000000)
world.gens[#world.gens + 1] = reactor(0, 0)
world.drills = { drill(S.no_power, true) }
advance()
active()
advance(130)
check(active()["death-spiral"] == nil, "full coal boilers and an empty reactor: no spiral on coal")
settle()
set_boilers(4, 5, 2000000)
world.gens[#world.gens + 1] = reactor(1, 1000000)
world.drills = { drill(S.no_power, true) }
advance()
active()
advance(130)
check(active()["fuel-low"] ~= nil, "the reactor low on its own fuel is fuel-low")
check(active()["death-spiral"] == nil, "a reactor low on fuel cells is no spiral on coal")
settle()
set_boilers(4, 1, 2000000)
world.gens[#world.gens + 1] = reactor(1, 1000000)
world.drills = { drill(S.no_power, true) }
advance()
active()
advance(130)
d = active()["death-spiral"]
check(d and d:find("the boilers run low on it", 1, true) ~= nil, "low coal boilers name only the boilers: " .. tostring(d))
settle()

if failures > 0 then
  print(failures .. " failure(s)")
  os.exit(1)
end
print("all power_watch tests passed")
os.exit(0)
