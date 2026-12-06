-- Offline tests for train stops, schedules and signals (#9): set_train_stop
-- (name, train limit, priority; schedules naming the old name), the wait
-- conditions of set_train_schedule (full/empty, time, inactivity, cargo
-- counts, AND/OR) and rail signal placement beside straight rails
-- (scripts/rail_geometry.lua signal_for, scripts/rail_signal.lua).
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end
local function err_of(fn)
  local ok, e = pcall(fn)
  if ok then return nil end
  return tostring(e)
end
local function has(s, sub) return type(s) == "string" and string.find(s, sub, 1, true) ~= nil end

_G.storage = {}
_G.defines = {
  inventory = { chest = 2, cargo_wagon = 3, character_main = 5 },
  train_state = { on_the_path = 0, wait_station = 7, manual_control = 9 },
  build_check_type = { manual = 1 },
}
local pf = { name = "player" }
local other_force = { name = "other" }
_G.game = { tick = 0, forces = { player = pf }, connected_players = {} }
_G.prototypes = {
  item = { stone = { name = "stone" }, ["iron-ore"] = { name = "iron-ore" }, ["rail-signal"] = { name = "rail-signal" },
    ["rail-chain-signal"] = { name = "rail-chain-signal" } },
  fluid = { water = { name = "water" } },
  entity = {
    ["rail-signal"] = { name = "rail-signal", type = "rail-signal", tile_width = 1, tile_height = 1,
      items_to_place_this = { { name = "rail-signal", count = 1 } } },
    ["rail-chain-signal"] = { name = "rail-chain-signal", type = "rail-chain-signal", tile_width = 1, tile_height = 1,
      items_to_place_this = { { name = "rail-chain-signal", count = 1 } } },
  },
}

-- world ----------------------------------------------------------------------
local world = {}
local function add(t) t.valid = true; t.force = t.force or pf; world[#world + 1] = t; return t end
local function matches(e, o)
  if not e.valid then return false end
  local p = o.position
  if p then
    local r = o.radius or 0.5
    if (e.position.x - (p.x or p[1])) ^ 2 + (e.position.y - (p.y or p[2])) ^ 2 > r * r then return false end
  end
  if o.area then
    local a = o.area
    local x1, y1, x2, y2 = a[1][1] or a[1].x, a[1][2] or a[1].y, a[2][1] or a[2].x, a[2][2] or a[2].y
    if e.position.x < x1 or e.position.x > x2 or e.position.y < y1 or e.position.y > y2 then return false end
  end
  if o.force and e.force ~= o.force then return false end
  if o.name then
    local ns = type(o.name) == "table" and o.name or { o.name }
    local hit = false
    for _, n in ipairs(ns) do if n == e.name then hit = true end end
    if not hit then return false end
  end
  if o.type then
    local ts = type(o.type) == "table" and o.type or { o.type }
    local hit = false
    for _, t in ipairs(ts) do if t == e.type then hit = true end end
    if not hit then return false end
  end
  return true
end
local placeable = {} -- "x,y,dir,name" -> true: what the engine would accept
local surface = {
  name = "nauvis", index = 1,
  find_entities_filtered = function(o)
    local out = {}
    for _, e in ipairs(world) do
      if matches(e, o) then out[#out + 1] = e end
      if o.limit and #out >= o.limit then break end
    end
    return out
  end,
  can_place_entity = function(o)
    local p = o.position
    return placeable[string.format("%g,%g,%d,%s", p.x or p[1], p.y or p[2], o.direction or 0, o.name)] == true
  end,
}

local main_count = { ["rail-signal"] = 3 }
local c = {
  valid = true, name = "character", type = "character", force = pf, surface = surface,
  position = { x = 0, y = 0 }, reach_distance = 10,
  get_item_count = function(n) return main_count[n] or 0 end,
}
local known = true
local natural = {} -- what placement.natural_in reports (trees, rocks)
package.preload["scripts.companion"] = function()
  return {
    require_companion = function() return c end, get = function() return c end,
    context = function() return "tester" end, name_of = function() return "Anna" end,
  }
end
package.preload["scripts.vision"] = function()
  local function all(list) local o = {} for _, e in ipairs(list) do if e.valid then o[#o + 1] = e end end return o end
  return { filter_known = all, filter_visible = all, filter_perceivable = all, check_walk_goal = function() end,
    is_known = function(_, _, pos) if type(known) == "function" then return known(pos) end return known end }
end
package.preload["scripts.provenance"] = function() return { record = function() end } end
package.preload["scripts.actions.walk"] = function()
  return { begin = function() end, step = function() return nil end }
end
package.preload["scripts.actions.approach"] = function()
  return { ensure = function() return "ok" end, find_entity_near = function() return nil end }
end
package.preload["scripts.placement"] = function()
  return {
    RAIL_TYPES = { ["straight-rail"] = true, ["curved-rail-a"] = true, ["curved-rail-b"] = true,
      ["half-diagonal-rail"] = true },
    natural_in = function() return natural end,
    footprint = function(_, pos) return { { pos.x - 0.5, pos.y - 0.5 }, { pos.x + 0.5, pos.y + 0.5 } } end,
    explain = function() return "the ground there doesn't take it" end,
  }
end

local configure = require("scripts.actions.configure")
local trains = require("scripts.trains")
local G = require("scripts.rail_geometry")
local signal = require("scripts.rail_signal")

-- trains ----------------------------------------------------------------------
local function make_train(id, stations)
  local recs = {}
  for _, s in ipairs(stations) do recs[#recs + 1] = { station = s, wait_conditions = { { type = "full", compare_type = "or" } } } end
  local t = { id = id, state = 7, manual_mode = true, carriages = {},
    schedule = (#recs > 0) and { current = 1, records = recs } or nil, get_contents = function() return {} end }
  return t
end
local t15 = make_train(15, {})
local t8 = make_train(8, { "cube", "Phantomix" })
local t9 = make_train(9, { "Phantomix" })
-- names "cube" only in an interrupt's destination (LuaTrain.schedule leaves interrupts out)
local t10 = make_train(10, { "Phantomix" })
local t10_interrupts = { { name = "Refuel", conditions = { { type = "fuel_item_count_any", compare_type = "or" } },
  targets = { { station = "cube", wait_conditions = { { type = "inactivity", ticks = 300 } } } } } }
t10.get_schedule = function()
  return { get_interrupts = function() return t10_interrupts end,
    set_interrupts = function(list) t10_interrupts = list end }
end
-- another force's train heading for a stop of the same name: never touched
local t_foreign = make_train(20, { "cube" })
t_foreign.force = other_force
-- a train whose schedule the game won't take back
local t11_sched = make_train(11, { "Phantomix", "cube" }).schedule
local t11 = setmetatable({ id = 11 }, {
  __index = function(_, k) if k == "schedule" then return t11_sched end end,
  __newindex = function(_, k) if k == "schedule" then error("locked") end end })
-- names "cube" in a record and has an unrelated interrupt; as in the game,
-- writing LuaTrain.schedule drops the train's interrupts
local t12_state = { schedule = make_train(12, { "cube" }).schedule,
  interrupts = { { name = "Depot run", conditions = {}, targets = { { station = "Depot" } } } } }
local t12 = setmetatable({ id = 12, get_schedule = function()
  return { get_interrupts = function() return t12_state.interrupts end,
    set_interrupts = function(list) t12_state.interrupts = list end }
end }, {
  __index = function(_, k) if k == "schedule" then return t12_state.schedule end end,
  __newindex = function(_, k, v)
    if k == "schedule" then t12_state.schedule = v; t12_state.interrupts = {} else error("read-only " .. k) end
  end })
-- set_train_schedule targets: as in 2.1, writing LuaTrain.schedule drops the
-- interrupts, and get_schedule() hands out a fresh LuaSchedule each time
local function interrupt_train(id, interrupts, refuse_restore, unreadable, stations)
  local st = { schedule = stations and make_train(id, stations).schedule or nil, interrupts = interrupts }
  local t = setmetatable({ id = id, state = 7, carriages = {}, get_contents = function() return {} end,
    get_schedule = function()
      return { get_interrupts = function() if unreadable then error("unreadable") end return st.interrupts end,
        set_interrupts = function(list)
          if refuse_restore then error("refused") end
          st.interrupts = list
        end }
    end }, {
    __index = function(_, k) if k == "schedule" then return st.schedule end end,
    __newindex = function(tt, k, v)
      if k == "schedule" then st.schedule = v; st.interrupts = {} else rawset(tt, k, v) end
    end })
  t.manual_mode = true
  return t, st
end
local t16, t16_state = interrupt_train(16, { { name = "Refuel", inside_interrupt = false,
  conditions = { { type = "fuel_item_count_any", compare_type = "or" } },
  targets = { { station = "Depot", wait_conditions = { { type = "inactivity", ticks = 300 } } } } } })
local t17, t17_state = interrupt_train(17, { { name = "Refuel", conditions = {}, targets = {} } }, true)
-- a train whose interrupts can't be read: writing the records would drop them unseen
local t19, t19_state = interrupt_train(19, { { name = "Refuel", conditions = {}, targets = {} } }, false, true)
-- names "cube" in a record; the game won't take its interrupts back after the rename
local t18, t18_state = interrupt_train(18, { { name = "Refuel", conditions = {}, targets = {} } }, true, false, { "cube" })
-- names "cube" in a record, interrupts unreadable: the rename must not drop them unseen
local t21, t21_state = interrupt_train(21, { { name = "Refuel", conditions = {}, targets = {} } }, false, true, { "cube" })
local all_trains = { t15, t8, t9, t10, t_foreign, t11, t12, t16, t17, t18, t19, t21 }
game.train_manager = { get_trains = function(o)
  local out = {}
  for _, t in ipairs(all_trains) do
    if not o.force or (rawget(t, "force") or pf) == o.force then out[#out + 1] = t end
  end
  return out
end }

local stop_cube = add { name = "train-stop", type = "train-stop", position = { x = -119, y = -339 }, backer_name = "cube",
  trains_limit = 4294967295, train_stop_priority = 50 }
local stop_w = add { name = "train-stop", type = "train-stop", position = { x = -37, y = -159 }, backer_name = "Brentwood",
  trains_limit = 4294967295, train_stop_priority = 50 }
add { name = "train-stop", type = "train-stop", position = { x = 607, y = -289 }, backer_name = "Stein Ost",
  trains_limit = 4294967295, train_stop_priority = 50 }
add { name = "train-stop", type = "train-stop", position = { x = -13, y = -121 }, backer_name = "Phantomix",
  trains_limit = 4294967295, train_stop_priority = 50 }
add { name = "train-stop", type = "train-stop", position = { x = 69, y = -121 }, backer_name = "Phantomix",
  trains_limit = 4294967295, train_stop_priority = 50 }
local foreign = add { name = "train-stop", type = "train-stop", position = { x = 300, y = 300 }, backer_name = "Theirs",
  force = other_force }

local function run(task)
  configure.set_train_stop.start(task)
  return configure.set_train_stop.tick(task)
end

-- ============================================================ set_train_stop
do
  local r = run({ target = { x = -37, y = -159 }, name = "  Stein West ", trains_limit = 1 })
  check(r.status == "done" and stop_w.backer_name == "Stein West", "set_train_stop: renames the stop (name trimmed)")
  check(stop_w.trains_limit == 1 and r.trains_limit == 1, "set_train_stop: sets the train limit")
  check(has(r.detail, 'renamed "Brentwood" -> "Stein West"') and has(r.detail, "train limit 1"), "set_train_stop: detail says what changed")

  r = run({ stop = "Stein West", trains_limit = "off", priority = 80 })
  check(r.status == "done" and stop_w.trains_limit == nil and stop_w.train_stop_priority == 80,
    "set_train_stop: found by current name; limit off, priority set")
  check(has(r.detail, "no train limit") and has(r.detail, "priority 80"), "set_train_stop: detail reports no limit and priority")

  -- a schedule names the old name: reported, not changed
  r = run({ target = { x = -119, y = -339 }, name = "Kubus" })
  check(t8.schedule.records[1].station == "cube", "set_train_stop: schedules keep the old name by default")
  check(has(r.detail, '6 train(s) still head for "cube" (#8, #10, #11, #12, #18, #21)') and has(r.detail, "no stop of that name is left"),
    "set_train_stop: warns about own trains still heading for the old name, interrupts included")
  check(r.trains_on_old_name and r.trains_on_old_name[1] == 8 and #r.trains_on_old_name == 6,
    "set_train_stop: returns those train ids")
  -- update_schedules rewrites them
  r = run({ target = { x = -119, y = -339 }, name = "cube", update_schedules = true })
  stop_cube.backer_name = "cube"
  r = run({ target = { x = -119, y = -339 }, name = "Kubus", update_schedules = true })
  check(t8.schedule.records[1].station == "Kubus" and t8.schedule.records[2].station == "Phantomix",
    "set_train_stop: update_schedules renames the station in schedules")
  check(has(r.detail, 'schedules of 4 train(s) now name "Kubus" (#8, #10, #12, #18)'), "set_train_stop: reports updated schedules")
  -- records renamed, interrupts refused back: reported as renamed and as lost interrupts
  check(t18_state.schedule.records[1].station == "Kubus" and has(r.detail, "1 train(s) lost their interrupts (#18)")
    and r.schedules_interrupts_lost and r.schedules_interrupts_lost[1] == 18 and #r.schedules_interrupts_lost == 1,
    "set_train_stop: interrupts the game refused back after a rename are reported lost")
  -- interrupts unreadable: the records stay as they were, so nothing is dropped unseen
  check(t21_state.schedule.records[1].station == "cube" and #t21_state.interrupts == 1,
    "set_train_stop: a train with unreadable interrupts keeps its schedule untouched")
  check(t12_state.schedule.records[1].station == "Kubus" and #t12_state.interrupts == 1
    and t12_state.interrupts[1].targets[1].station == "Depot", "set_train_stop: a rewritten schedule keeps its interrupts")
  check(t10_interrupts[1].targets[1].station == "Kubus" and t10_interrupts[1].targets[1].wait_conditions[1].ticks == 300
    and t10_interrupts[1].name == "Refuel" and t10.schedule.records[1].station == "Phantomix",
    "set_train_stop: update_schedules renames interrupt destinations, keeps the rest")
  check(t_foreign.schedule.records[1].station == "cube", "set_train_stop: another force's schedules stay untouched")
  check(has(r.detail, '2 train(s) could not be updated (#11, #21)') and has(r.detail, 'still name "cube"')
    and r.schedules_failed and r.schedules_failed[1] == 11 and #r.schedules_failed == 2, "set_train_stop: a schedule the game refused is reported")

  -- shared names
  local e = err_of(function() configure.set_train_stop.start({ stop = "Phantomix", name = "X" }) end)
  check(has(e, '2 train stops are called "Phantomix"') and has(e, "(-13, -121)"), "set_train_stop: ambiguous name asks for x, y")
  r = run({ target = { x = 69, y = -121 }, name = "Stein Ost" })
  check(has(r.detail, '1 other stop(s) already carry the name "Stein Ost"'), "set_train_stop: notes a shared new name")
  check(has(r.detail, '4 train(s) still head for "Phantomix"') and has(r.detail, "1 other stop(s) keep that name"),
    "set_train_stop: old name still used by another stop")

  -- validation
  check(has(err_of(function() configure.set_train_stop.start({ target = { x = 1, y = 1 } }) end), "needs a name"),
    "set_train_stop: nothing to set refused")
  check(has(err_of(function() configure.set_train_stop.start({ target = { x = 1, y = 1 }, name = "   " }) end), "empty"),
    "set_train_stop: blank name refused")
  check(has(err_of(function() configure.set_train_stop.start({ target = { x = 1, y = 1 }, trains_limit = -3 }) end), "whole number"),
    "set_train_stop: negative limit refused")
  check(has(err_of(function() configure.set_train_stop.start({ target = { x = 1, y = 1 }, priority = 300 }) end), "0–255"),
    "set_train_stop: priority out of range refused")
  check(has(err_of(function() configure.set_train_stop.start({ stop = "Nirgendwo", name = "X" }) end), "no train stop called"),
    "set_train_stop: unknown stop name refused")
  check(has(err_of(function() configure.set_train_stop.start({ name = "X" }) end), "position (x, y) or its current name"),
    "set_train_stop: needs a position or a name")
  r = run({ target = { x = 5, y = 5 }, name = "X" })
  check(r.status == "failed" and has(r.detail, "no train stop at"), "set_train_stop: nothing there fails")
  local stubborn = add { name = "train-stop", type = "train-stop", position = { x = 90, y = 90 }, backer_name = "Alt",
    trains_limit = 4294967295, train_stop_priority = 50 }
  local prio_store = { train_stop_priority = 50 }
  setmetatable(stubborn, { __index = prio_store })
  stubborn.train_stop_priority = nil
  getmetatable(stubborn).__newindex = function(t, k, v)
    if k == "train_stop_priority" then error("refused") end
    rawset(t, k, v)
  end
  r = run({ target = { x = 90, y = 90 }, name = "Neu", priority = 7 })
  check(r.status == "failed" and has(r.detail, "refused the priority") and has(r.detail, 'already renamed "Alt" -> "Neu"'),
    "set_train_stop: a later refusal says the rename already happened")
  r = run({ target = { x = 300, y = 300 }, name = "Mine" })
  check(r.status == "failed" and has(r.detail, "isn't ours") and foreign.backer_name == "Theirs", "set_train_stop: foreign stop refused")
end

-- ======================================================= set_train_schedule
do
  -- the plan's example: Stein Ost (cargo full) -> Stein West (empty OR 10 s inactivity)
  local r = trains.set_train_schedule({ train_id = 15, stops = {
    { station = "Stein Ost", conditions = { { type = "full" } } },
    { station = "Stein West", conditions = { { type = "empty" }, { type = "inactivity", seconds = 10, join = "or" } } },
  } })
  local recs = t15.schedule.records
  check(r.stops == 2 and t15.manual_mode == false, "schedule: set and switched to automatic")
  check(recs[1].station == "Stein Ost" and #recs[1].wait_conditions == 1 and recs[1].wait_conditions[1].type == "full",
    "schedule: full cargo")
  local w = recs[2].wait_conditions
  check(#w == 2 and w[1].type == "empty" and w[2].type == "inactivity" and w[2].ticks == 600 and w[2].compare_type == "or",
    "schedule: empty OR 10 s inactivity")
  check(r.schedule and r.schedule[1] == "Stein Ost: cargo full"
    and r.schedule[2] == "Stein West: cargo empty OR 10 s inactivity", "schedule: readable summary per stop")

  -- AND binds tighter than OR, item/fluid counts, time
  r = trains.set_train_schedule({ train_id = 15, stops = {
    { station = "Stein Ost", conditions = {
      { type = "item_count", item = "stone", compare = ">=", count = 2000 },
      { type = "time", seconds = 30, join = "and" },
      { type = "time", seconds = 120, join = "or" } } },
    { station = "Stein West", conditions = { { type = "fluid_count", item = "water", compare = "<", count = 1 },
      { type = "passenger_not_present", join = "and" } } },
  } })
  w = t15.schedule.records[1].wait_conditions
  check(w[1].type == "item_count" and w[1].condition.first_signal.name == "stone"
    and w[1].condition.first_signal.type == "item" and w[1].condition.comparator == "≥" and w[1].condition.constant == 2000,
    "schedule: item count condition with comparator")
  check(w[2].type == "time" and w[2].ticks == 1800 and w[2].compare_type == "and", "schedule: AND joins to the previous")
  check(r.schedule[1] == "Stein Ost: stone >= 2000 in cargo AND 30 s passed OR 120 s passed", "schedule: summary of a mixed condition")
  local f = t15.schedule.records[2].wait_conditions[1]
  check(f.type == "fluid_count" and f.condition.first_signal.type == "fluid" and f.condition.comparator == "<",
    "schedule: fluid count condition")
  check(r.schedule[2] == "Stein West: water < 1 (fluid) in cargo AND no passenger", "schedule: fluid summary")

  -- the old wait shorthand still works
  r = trains.set_train_schedule({ train_id = 15, stops = { { station = "Stein Ost", wait = "full" },
    { station = "Stein West", wait = 20 }, { station = "Stein Ost" } } })
  recs = t15.schedule.records
  check(recs[1].wait_conditions[1].type == "full" and recs[2].wait_conditions[1].ticks == 1200
    and recs[3].wait_conditions[1].ticks == 300, "schedule: wait shorthand (full, seconds, default 5 s)")
  check(r.schedule[2] == "Stein West: 20 s passed", "schedule: shorthand summary")

  -- writing the records keeps the train's interrupts (2.1 drops them otherwise)
  r = trains.set_train_schedule({ train_id = 16, stops = { { station = "Stein Ost", wait = "full" } } })
  check(t16_state.schedule.records[1].station == "Stein Ost" and t16.manual_mode == false,
    "schedule: records written on a train with interrupts")
  check(#t16_state.interrupts == 1 and t16_state.interrupts[1].name == "Refuel"
    and t16_state.interrupts[1].targets[1].station == "Depot"
    and t16_state.interrupts[1].conditions[1].type == "fuel_item_count_any",
    "schedule: the train keeps its interrupts")
  check(r.interrupts == 1 and r.interrupts_lost == nil, "schedule: result counts the kept interrupts")
  check(r.interrupts ~= nil and trains.set_train_schedule({ train_id = 15, stops = { { station = "Stein Ost" } } }).interrupts == nil,
    "schedule: no interrupt count for a train without interrupts")
  -- the game refuses them back: say so instead of claiming they were kept
  r = trains.set_train_schedule({ train_id = 17, stops = { { station = "Stein Ost", wait = "full" } } })
  check(t17_state.schedule.records[1].station == "Stein Ost" and r.interrupts_lost == 1 and r.interrupts == nil,
    "schedule: interrupts the game won't take back are reported lost")
  -- interrupts that can't be read: unknown, not "none"
  r = trains.set_train_schedule({ train_id = 19, stops = { { station = "Stein Ost", wait = "full" } } })
  check(r.interrupts_unknown == true and r.interrupts == nil and r.interrupts_lost == nil,
    "schedule: unreadable interrupts are reported as unknown")
  check(trains.set_train_schedule({ train_id = 15, stops = { { station = "Stein Ost" } } }).interrupts_unknown == nil,
    "schedule: a train without a LuaSchedule is not unknown")

  -- validation
  local function bad(conds, sub, what)
    local e = err_of(function() trains.set_train_schedule({ train_id = 15, stops = { { station = "Stein Ost", conditions = conds } } }) end)
    check(has(e, sub), what .. " (" .. tostring(e) .. ")")
  end
  bad({ { type = "bogus" } }, 'unknown wait condition "bogus"', "schedule: unknown condition type refused")
  bad({ { type = "inactivity" } }, "needs seconds", "schedule: inactivity without seconds refused")
  bad({ { type = "time", seconds = -1 } }, "needs seconds", "schedule: negative time refused")
  bad({ { type = "item_count", count = 5 } }, "needs an item", "schedule: item count without item refused")
  bad({ { type = "item_count", item = "unobtainium", count = 5 } }, "unknown item", "schedule: unknown item refused")
  bad({ { type = "fluid_count", item = "stone", count = 5 } }, "unknown fluid", "schedule: fluid count with an item refused")
  bad({ { type = "item_count", item = "stone" } }, "needs a count", "schedule: item count without count refused")
  bad({ { type = "item_count", item = "stone", count = 5, compare = "~" } }, "compare must be", "schedule: bad comparator refused")
  bad({ { type = "full", join = "xor" } }, 'join must be "and" or "or"', "schedule: bad join refused")
  bad({}, "no wait conditions", "schedule: empty condition list refused")
  local e = err_of(function() trains.set_train_schedule({ train_id = 15, stops = {
    { station = "Stein Ost", wait = "full", conditions = { { type = "empty" } } } } }) end)
  check(has(e, "either wait or conditions"), "schedule: wait and conditions together refused")
  e = err_of(function() trains.set_train_schedule({ train_id = 15, stops = { { station = "Nirgendwo", wait = "full" } } }) end)
  check(has(e, 'no train stop called "Nirgendwo"'), "schedule: unknown station refused")
end

-- ============================================================ rail signals
do
  -- the base game: an east-west rail centred at (3, -157); a rail signal on
  -- its north side faces east (4) and holds westbound trains, one on the
  -- south side faces west (12) and holds eastbound trains (measured in game).
  local s = G.signal_for({ x = 3, y = -157, direction = 4 }, 12, 3.2)
  check(s.x == 3.5 and s.y == -158.5 and s.direction == 4, "signal_for: westbound -> north side, facing east")
  s = G.signal_for({ x = 7, y = -157, direction = 4 }, 4, 7.9)
  check(s.x == 7.5 and s.y == -155.5 and s.direction == 12, "signal_for: eastbound -> south side, facing west")
  s = G.signal_for({ x = 1, y = 5, direction = 0 }, 0, 4)
  check(s.x == 2.5 and s.y == 4.5 and s.direction == 8, "signal_for: northbound -> east side, facing south")
  s = G.signal_for({ x = 1, y = 5, direction = 0 }, 8, 4)
  check(s.x == -0.5 and s.y == 4.5 and s.direction == 0, "signal_for: southbound -> west side, facing north")
  check(G.signal_for({ x = 1, y = 5, direction = 0 }, 4, 4) == nil, "signal_for: travel across the rail -> nil")

  local rail = add { name = "straight-rail", type = "straight-rail", position = { x = 3, y = -157 }, direction = 4 }
  for rx = 5, 17, 2 do add { name = "straight-rail", type = "straight-rail", position = { x = rx, y = -157 }, direction = 4 } end
  add { name = "half-diagonal-rail", type = "half-diagonal-rail", position = { x = 41, y = -157 }, direction = 2 }
  placeable["3.5,-158.5,4,rail-signal"] = true
  placeable["3.5,-158.5,4,rail-chain-signal"] = true

  local r = signal.plan_rail_signal({ x = 3.2, y = -157.4, travel = 12 })
  check(r.status == "free" and r.entity == "rail-signal" and r.x == 3.5 and r.y == -158.5 and r.direction == 4,
    "plan_rail_signal: free spot beside the rail")
  check(r.side == "north" and r.travel == "west" and r.rail.x == 3, "plan_rail_signal: side, travel and rail reported")
  check(r.have == 3 and r.item == "rail-signal", "plan_rail_signal: item and how many we carry")
  r = signal.plan_rail_signal({ x = 3, y = -157, travel = "west", chain = true })
  check(r.entity == "rail-chain-signal" and r.status == "free", "plan_rail_signal: chain signal, travel by name")
  check(r.have == 0, "plan_rail_signal: none carried")
  r = signal.plan_rail_signal({ x = 3, y = -157, travel = 4 })
  check(r.status == "blocked" and r.x == 3.5 and r.y == -155.5, "plan_rail_signal: engine refusal is blocked")

  -- already there / something else there
  add { name = "rail-signal", type = "rail-signal", position = { x = 3.5, y = -158.5 }, direction = 4 }
  r = signal.plan_rail_signal({ x = 3, y = -157, travel = 12 })
  check(r.status == "built", "plan_rail_signal: the same signal already there")
  r = signal.plan_rail_signal({ x = 3, y = -157, travel = 12, chain = true })
  check(r.status == "blocked" and has(r.reason, "rail-signal"), "plan_rail_signal: another signal in the spot is blocked")

  -- two-way track: the game takes a signal for the other direction only
  -- opposite an existing one (measured in game: the script check allows it,
  -- the manual check refuses everywhere but opposite)
  surface.can_place_entity = (function(orig)
    return function(o)
      if o.build_check_type == nil then return true end
      return orig(o)
    end
  end)(surface.can_place_entity)
  r = signal.plan_rail_signal({ x = 15, y = -157, travel = 4 })
  check(r.status == "blocked" and has(r.reason, "two-way track") and has(r.reason, "trains travelling west"),
    "plan_rail_signal: unpaired signal on two-way track explained")
  check(r.suggest and r.suggest.x == 3.5 and r.suggest.y == -155.5, "plan_rail_signal: suggests the spot opposite")
  -- a tree in a spot the signal rules refuse: blocked, nothing to fell
  natural = { { name = "tree-01", position = { x = 15.5, y = -155.5 } } }
  r = signal.plan_rail_signal({ x = 15, y = -157, travel = 4 })
  check(r.status == "blocked" and has(r.reason, "two-way track") and r.suggest and r.suggest.x == 3.5,
    "plan_rail_signal: a tree on a spot the rules refuse is blocked, not fell")
  -- a tree in the paired spot: felled first
  natural = { { name = "tree-01", position = { x = 3.5, y = -155.5 } } }
  r = signal.plan_rail_signal({ x = 3, y = -157, travel = 4 })
  check(r.status == "fell", "plan_rail_signal: a tree on a spot the rules allow is felled")
  natural = {}
  add { name = "rail-signal", type = "rail-signal", position = { x = 5.5, y = -155.5 }, direction = 12 }
  r = signal.plan_rail_signal({ x = 4.6, y = -158, travel = 12 })
  check(r.status == "blocked" and has(r.reason, "too close") and not has(r.reason, "two-way"),
    "plan_rail_signal: other refusals by signal rules explained generically")

  -- refusals
  local e = err_of(function() signal.plan_rail_signal({ x = 3, y = -157, travel = 0 }) end)
  check(has(e, "runs east-west") and has(e, "east or west"), "plan_rail_signal: travel across the rail refused")
  e = err_of(function() signal.plan_rail_signal({ x = 41, y = -157, travel = 4 }) end)
  check(has(e, "straight north-south or east-west"), "plan_rail_signal: diagonal rail refused")
  e = err_of(function() signal.plan_rail_signal({ x = 100, y = 100, travel = 4 }) end)
  check(has(e, "no rail"), "plan_rail_signal: no rail near the point")
  e = err_of(function() signal.plan_rail_signal({ x = 3, y = -157, travel = 5 }) end)
  check(has(e, "travel must be"), "plan_rail_signal: bad travel refused")
  known = false
  e = err_of(function() signal.plan_rail_signal({ x = 3, y = -157, travel = 12 }) end)
  check(has(e, "unexplored"), "plan_rail_signal: unexplored ground refused")
  -- the input is known ground, the signal's spot (another chunk) is not
  known = function(pos) return pos.y > -158 end
  e = err_of(function() signal.plan_rail_signal({ x = 3, y = -157, travel = 12 }) end)
  check(has(e, "unexplored") and has(e, "(3.5, -158.5)"), "plan_rail_signal: signal spot on unexplored ground refused")
  known = true
  check(rail.valid, "plan_rail_signal: changes nothing")
end

if failures > 0 then
  print(failures .. " check(s) failed")
  os.exit(1)
end
print("all train stop checks passed")
os.exit(0)
