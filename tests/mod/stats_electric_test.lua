-- Offline tests for production_stats kind="electric" (scripts/stats.lua):
-- electricity produced and consumed per entity over a window, summed over the
-- surface's electric networks, plus a timeline (oldest first) that shows when
-- an outage started.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

_G.storage = {}
local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

_G.defines = { flow_precision_index = { five_seconds = 0, one_minute = 1, ten_minutes = 2, one_hour = 3,
  ten_hours = 4, fifty_hours = 5, two_hundred_fifty_hours = 6, one_thousand_hours = 7 } }
_G.prototypes = { item = {}, fluid = {}, entity = { ["steam-engine"] = {}, ["assembling-machine-2"] = {}, lab = {}, radar = {} } }

-- J/tick per sample (index 1 = newest): the steam engine made 1500 J/tick
-- (90 kW) until 100 samples ago, nothing since — an outage.
local function engine_sample(i) if i > 100 then return 1500 else return 0 end end
local calls = {}
local function net_stats(scale, consumers)
  local st = { output_counts = { ["steam-engine"] = 1 }, input_counts = {} }
  for name in pairs(consumers) do st.input_counts[name] = 1 end
  st.get_flow_count = function(p)
    calls[#calls + 1] = p
    assert(p.count == false, "electric flows are read as energy")
    local per
    if p.category == "output" and p.name == "steam-engine" then
      per = engine_sample
    elseif p.category == "input" and consumers[p.name] then
      per = function(i) return engine_sample(i) * consumers[p.name] end
    else
      return 0
    end
    if p.sample_index then return per(p.sample_index) * scale end
    local sum = 0
    for i = 1, 300 do sum = sum + per(i) end
    return sum / 300 * scale
  end
  return st
end
local poles = {
  { name = "small-electric-pole", valid = true, position = { x = 1, y = 1 }, electric_network_id = 1,
    electric_network_statistics = net_stats(1, { ["assembling-machine-2"] = 0.75, lab = 0.25, radar = 0 }) },
  { name = "small-electric-pole", valid = true, position = { x = 1, y = 1 }, electric_network_id = 1,
    electric_network_statistics = net_stats(1, {}) }, -- same network: counted once
  { name = "medium-electric-pole", valid = true, position = { x = 1, y = 1 }, electric_network_id = 2,
    electric_network_statistics = net_stats(1, { lab = 1 }) },
}
local surface = { name = "nauvis", index = 1 }
function surface.count_entities_filtered() return 1 end
surface.get_chunks = function() local n = 0
  return function() n = n + 1 if n == 1 then return { x = 0, y = 0 } elseif n == 2 then return { x = -4, y = 0 }
    elseif n == 3 then return { x = -4, y = -4 } elseif n == 4 then return { x = 0, y = -4 } end end
end
function surface.find_entities_filtered(f)
  assert(f.type == "electric-pole")
  return poles
end
local character = { surface = surface, position = { x = 0, y = 0 }, force = { name = "player" } }
package.loaded["scripts.companion"] = { require_companion = function() return character end }

local stats = require("scripts.stats")

local r = stats.production_stats({ kind = "electric", window = "10h", buckets = 10 })
check(r.kind == "electric" and r.window == "10h", "kind and window echoed")
check(r.networks == 2, "two networks (two poles of network 1 count once): " .. tostring(r.networks))
local by = {}
for _, row in ipairs(r.rows) do by[row.name] = row end
-- engine: 1500 J/tick for 200 of 300 samples = 1000 avg per network = 60 kW, two networks
check(by["steam-engine"] and by["steam-engine"].produced_kw == 120, "engine produced 120 kW on average (both networks)")
check(by["steam-engine"] and by["steam-engine"].consumed_kw == 0, "engine consumed nothing")
check(by.lab and by.lab.consumed_kw == 75, "lab 15 + 60 kW consumed: " .. tostring(by.lab and by.lab.consumed_kw))
check(by["assembling-machine-2"] and by["assembling-machine-2"].consumed_kw == 45, "assembler 45 kW")
check(r.rows[1].name == "steam-engine", "largest flow first")
check(by.radar == nil and r.total_rows == 3, "an entity without flow in the window is left out")
check(r.totals.produced_kw == 120 and r.totals.consumed_kw == 120, "totals")
check(#r.timeline == 10, "ten buckets")
local first, last = r.timeline[1], r.timeline[10]
check(first.from_min == 600 and first.to_min == 540, "oldest bucket first: 600..540 min ago")
check(last.from_min == 60 and last.to_min == 0, "newest bucket last: 60..0 min ago")
check(first.produced_kw == 180 and first.consumed_kw == 180, "full power at the start: " .. first.produced_kw)
check(last.produced_kw == 0, "the outage shows in the newest buckets")
-- samples 101..300 are the old 2/3: buckets 1..6 full, bucket 7 (samples 91..120) partial
check(r.timeline[6].produced_kw == 180 and r.timeline[8].produced_kw == 0, "the drop lands in the right bucket")
check(r.timeline[7].produced_kw == 120, "the bucket of the drop is a mix: " .. r.timeline[7].produced_kw)

-- names filter: entity names; unknown names are an error
r = stats.production_stats({ kind = "electric", window = "1h", names = { "lab" }, buckets = 3 })
check(#r.rows == 1 and r.rows[1].name == "lab", "names keeps only the named entities")
check(#r.timeline == 3 and r.timeline[1].produced_kw == 0, "the timeline follows the filter (no engine)")
r = stats.production_stats({ kind = "electric", window = "1h", names = { "radar" } })
check(#r.rows == 1 and r.rows[1].consumed_kw == 0, "a named entity is shown even without flow")
local ok, err = pcall(stats.production_stats, { kind = "electric", names = { "no-such-thing" } })
check(not ok and tostring(err):find("no-such-thing", 1, true), "unknown entity name is an error")

-- default buckets and no networks
r = stats.production_stats({ kind = "electric", window = "1m" })
check(#r.timeline == 10, "ten buckets by default")
poles = {}
r = stats.production_stats({ kind = "electric", window = "1m" })
check(r.networks == 0 and #r.rows == 0, "no networks: no rows")

if failures > 0 then
  print(failures .. " failure(s)")
  os.exit(1)
end
print("all stats_electric tests passed")
os.exit(0)
