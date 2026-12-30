-- Train management: list_trains (fleet overview) and set_train_schedule.
-- Building rails/stops/locomotives goes through the normal build tools;
-- these methods handle what placement can't — schedules and dispatch.
local companion = require("scripts.companion")
local vision = require("scripts.vision")
local compat = require("scripts.compat")

local M = {}

local MAX_TRAINS = 20

local function train_state_name(state)
  for name, value in pairs(defines.train_state) do
    if value == state then return name end
  end
  return tostring(state)
end

local function find_train(surface, id)
  for _, t in ipairs(game.train_manager.get_trains({ surface = surface })) do
    if t.id == id then return t end
  end
  return nil
end

local function surface_of()
  return companion.require_companion().surface
end

-- The force's train stops on a surface. The train manager keeps that list; a
-- search by type reads every entity of the surface (15 ms on a large base).
function M.stops(surface, force)
  local ok, list = pcall(function() return game.train_manager.get_train_stops({ surface = surface, force = force }) end)
  if ok and type(list) == "table" then return list end
  return surface.find_entities_filtered({ type = "train-stop", force = force })
end

-- Stations the force knows about (explored/charted chunks only).
local function station_names(surface)
  local names, seen = {}, {}
  local c = companion.require_companion()
  for _, stop in ipairs(vision.filter_known(M.stops(surface, c.force),
    surface, c.force)) do
    if stop.valid and not seen[stop.backer_name] then
      seen[stop.backer_name] = true
      names[#names + 1] = stop.backer_name
    end
  end
  table.sort(names)
  return names, seen
end

function M.list_trains(_)
  local surface = surface_of()
  local out = {}
  for _, t in ipairs(game.train_manager.get_trains({ surface = surface })) do
    if #out >= MAX_TRAINS then break end
    local entry = {
      id = t.id,
      state = train_state_name(t.state),
      manual = t.manual_mode,
    }
    pcall(function()
      local locos, wagons = 0, 0
      for _, carriage in ipairs(t.carriages) do
        if carriage.type == "locomotive" then locos = locos + 1 else wagons = wagons + 1 end
      end
      entry.locomotives, entry.wagons = locos, wagons
      local front = t.carriages[1]
      if front then
        entry.position = {
          x = math.floor(front.position.x * 2 + 0.5) / 2,
          y = math.floor(front.position.y * 2 + 0.5) / 2,
        }
      end
    end)
    pcall(function()
      if t.station then entry.at_station = t.station.backer_name end
    end)
    pcall(function()
      local sched = t.schedule
      if sched and sched.records and #sched.records > 0 then
        local stops = {}
        for _, rec in ipairs(sched.records) do
          stops[#stops + 1] = rec.station or "(coordinates)"
        end
        entry.schedule = stops
        entry.next_stop = sched.records[sched.current] and sched.records[sched.current].station or nil
      end
    end)
    pcall(function()
      local cargo = {}
      for _, item in ipairs(t.get_contents()) do
        cargo[item.name] = (cargo[item.name] or 0) + item.count
      end
      if next(cargo) ~= nil then entry.cargo = cargo end
    end)
    out[#out + 1] = entry
  end
  local names = station_names(surface)
  return { trains = out, stations = names }
end

-- ---------------------------------------------------------- wait conditions
-- A stop's wait conditions: either the shorthand `wait` ("full", "empty",
-- seconds; default 5 s) or `conditions`, a list of
--   {type, seconds?, item?, compare?, count?, join?}
-- where join ("or" default, or "and") ties a condition to the one before it.
-- As in the game, AND binds tighter than OR: A or B and C = A or (B and C).
local CONDITIONS = {
  full = "cargo full", not_full = "cargo not full", empty = "cargo empty", not_empty = "cargo not empty",
  time = true, inactivity = true, item_count = true, fluid_count = true,
  passenger_present = "passenger present", passenger_not_present = "no passenger",
  fuel_full = "fuel full",
}
local CONDITION_NAMES = "full, not_full, empty, not_empty, time, inactivity, item_count, fluid_count, "
  .. "passenger_present, passenger_not_present, fuel_full"
local COMPARATORS = { [">"] = ">", ["<"] = "<", ["="] = "=", [">="] = "≥", ["<="] = "≤", ["!="] = "≠",
  ["≥"] = "≥", ["≤"] = "≤", ["≠"] = "≠" }
local COMPARE_TEXT = { [">"] = ">", ["<"] = "<", ["="] = "=", ["≥"] = ">=", ["≤"] = "<=", ["≠"] = "!=" }
M.MAX_CONDITIONS = 10

local function fmt_seconds(v)
  if v == math.floor(v) then return string.format("%d", v) end
  return string.format("%g", v)
end

-- one condition {type, ...} -> game wait condition, text
local function one_condition(cond, where)
  if type(cond) ~= "table" then error(where .. " is not a condition table") end
  local kind = cond.type
  if type(kind) ~= "string" or not CONDITIONS[kind] then
    error(string.format('%s: unknown wait condition "%s" — use one of %s', where, tostring(kind), CONDITION_NAMES))
  end
  local join = cond.join or "or"
  if join ~= "or" and join ~= "and" then error(where .. ': join must be "and" or "or"') end
  local out = { type = kind, compare_type = join }
  local text = CONDITIONS[kind]
  if kind == "time" or kind == "inactivity" then
    local sec = tonumber(cond.seconds)
    if not sec or sec <= 0 then error(where .. ": " .. kind .. " needs seconds > 0") end
    out.ticks = math.floor(sec * 60 + 0.5)
    text = fmt_seconds(sec) .. (kind == "time" and " s passed" or " s inactivity")
  elseif kind == "item_count" or kind == "fluid_count" then
    local is_fluid = kind == "fluid_count"
    if type(cond.item) ~= "string" or cond.item == "" then
      error(where .. ": " .. kind .. " needs an item" .. (is_fluid and " (the fluid's name)" or ""))
    end
    if is_fluid and not (prototypes.fluid and prototypes.fluid[cond.item]) then
      error(where .. ': unknown fluid "' .. cond.item .. '"')
    elseif not is_fluid and not prototypes.item[cond.item] then
      error(where .. ': unknown item "' .. cond.item .. '"')
    end
    local n = tonumber(cond.count)
    if not n or n ~= math.floor(n) then error(where .. ": " .. kind .. " needs a count (whole number)") end
    local cmp = COMPARATORS[cond.compare or ">="]
    if not cmp then error(where .. ': compare must be one of >, <, =, >=, <=, !=') end
    out.condition = { first_signal = { type = is_fluid and "fluid" or "item", name = cond.item }, comparator = cmp,
      constant = n }
    text = string.format("%s %s %d%s in cargo", cond.item, COMPARE_TEXT[cmp], n, is_fluid and " (fluid)" or "")
  end
  return out, text
end

function M.wait_conditions(s, i)
  local where = "stop " .. i .. " (" .. tostring(s.station) .. ")"
  if s.conditions ~= nil then
    if s.wait ~= nil then error(where .. ": give either wait or conditions, not both") end
    if type(s.conditions) ~= "table" or #s.conditions == 0 then
      error(where .. ': no wait conditions — e.g. [{"type":"full"}]')
    end
    if #s.conditions > M.MAX_CONDITIONS then error(where .. ": at most " .. M.MAX_CONDITIONS .. " wait conditions") end
    local out, text = {}, ""
    for k, cond in ipairs(s.conditions) do
      local c, t = one_condition(cond, where .. " condition " .. k)
      if k == 1 then
        c.compare_type = "or"
        text = t
      else
        text = text .. (c.compare_type == "and" and " AND " or " OR ") .. t
      end
      out[#out + 1] = c
    end
    return out, text
  end
  local wait = s.wait
  if wait == "full" then
    return { { type = "full", compare_type = "or" } }, "cargo full"
  elseif wait == "empty" then
    return { { type = "empty", compare_type = "or" } }, "cargo empty"
  elseif type(wait) == "number" and wait > 0 then
    return { { type = "time", compare_type = "or", ticks = math.floor(wait * 60 + 0.5) } }, fmt_seconds(wait) .. " s passed"
  elseif wait == nil then
    return { { type = "time", compare_type = "or", ticks = 5 * 60 } }, "5 s passed"
  end
  error(where .. ': wait must be "full", "empty" or a number of seconds')
end

function M.set_train_schedule(params)
  local id = tonumber(params.train_id)
  if not id then
    error("set_train_schedule needs train_id — call list_trains first")
  end
  local stops = params.stops
  if type(stops) ~= "table" or #stops == 0 then
    error('set_train_schedule needs stops = [{"station":"Name","wait":"full"|"empty"|<seconds>}] '
      .. 'or [{"station":"Name","conditions":[{"type":"empty"},{"type":"inactivity","seconds":10,"join":"or"}]}]')
  end

  local surface = surface_of()
  local train = find_train(surface, id)
  if not train then
    error("no train with id " .. id .. " here — check list_trains")
  end
  local _, known = station_names(surface)

  local records, summary = {}, {}
  for i, s in ipairs(stops) do
    if type(s) ~= "table" or type(s.station) ~= "string" then
      error("stop " .. i .. " is malformed — each stop needs a station name")
    end
    if not known[s.station] then
      error('no train stop called "' .. s.station
        .. '" on this surface — build one first or check the exact name (case matters)')
    end
    local conditions, text = M.wait_conditions(s, i)
    records[#records + 1] = { station = s.station, wait_conditions = conditions }
    summary[#summary + 1] = s.station .. ": " .. text
  end

  -- keeps the train's interrupts (writing the records alone drops them in 2.1)
  local kept, lost, unknown = compat.write_train_schedule(train, { current = 1, records = records })
  train.manual_mode = false

  -- Warn about the classic gotcha: a schedule without fuel goes nowhere.
  local fueled = false
  pcall(function()
    for _, carriage in ipairs(train.carriages) do
      if carriage.type == "locomotive" then
        local burner = carriage.burner
        if burner and (burner.currently_burning ~= nil or burner.inventory.get_item_count() > 0) then
          fueled = true
        end
      end
    end
  end)

  return {
    train_id = id,
    stops = #records,
    schedule = summary,
    running = not train.manual_mode,
    fueled = fueled,
    interrupts = kept > 0 and kept or nil,
    interrupts_lost = lost > 0 and lost or nil,
    interrupts_unknown = unknown or nil,
  }
end

return M
