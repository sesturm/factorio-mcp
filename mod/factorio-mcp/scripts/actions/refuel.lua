-- keep_fueled: persistent area caretaker. Scans burner machines around an
-- anchor, walks to any running low and tops them up from the companion's own
-- inventory. Never finishes on its own — cancel/replace ends it.
local companion = require("scripts.companion")
local compat = require("scripts.compat")
local vision = require("scripts.vision")
local approach = require("scripts.actions.approach")
local chat = require("scripts.chat")
local events = require("scripts.events")
local items = require("scripts.items")

local M = {}

local DEFAULT_RADIUS = 24
local MAX_RADIUS = 40
local SCAN_INTERVAL_TICKS = 180
local LOW_FUEL_THRESHOLD = 3 -- items left in the fuel slot
local TOP_UP_COUNT = 10

local function dist_sq(a, b)
  local dx, dy = a.x - b.x, a.y - b.y
  return dx * dx + dy * dy
end

-- Best fuel item the companion carries (main inventory) that this burner
-- accepts; nil when there is none, or nil and the reason when the main
-- inventory can't be listed (not the same as empty).
local function pick_fuel(c, burner, preferred)
  local categories = {}
  pcall(function()
    for cat in pairs(burner.fuel_categories) do categories[cat] = true end
  end)
  local best, best_value = nil, 0
  local main = items.main_inventory(c)
  local listed, contents = false, nil
  if main then listed, contents = pcall(function() return main.get_contents() end) end
  if not listed or type(contents) ~= "table" then return nil, items.MAIN_UNREADABLE end
  for _, item in ipairs(contents) do
    if not preferred or item.name == preferred then
      local ok = pcall(function()
        local proto = prototypes.item[item.name]
        local value = proto.fuel_value or 0
        if value > 0 and compat.burner_accepts(categories, proto) and value > best_value then
          best, best_value = item.name, value
        end
      end)
      if not ok then end
    end
  end
  return best
end

local function burner_fuel_count(e)
  local n = nil
  pcall(function()
    local burner = e.burner
    if not burner then return end
    local inv = burner.inventory
    if not inv then return end
    n = inv.get_item_count()
  end)
  return n -- nil = not a (fueled) burner
end

function M.start(task)
  local c = companion.require_companion()
  local anchor = (task.center and type(task.center.x) == "number") and task.center or c.position
  task.radius = math.max(5, math.min(tonumber(task.radius) or DEFAULT_RADIUS, MAX_RADIUS))
  if task.fuel and not prototypes.item[task.fuel] then
    error("no item called '" .. task.fuel .. "'")
  end
  task._rf = {
    anchor = { x = anchor.x, y = anchor.y },
    next_scan = 0,
    warned_empty = false,
    topped_up = 0,
  }
end

-- The main inventory can't be listed or counted: not an empty one. Pass
-- this machine over for now, say why once, keep the duty going.
local function hold_unreadable(task, rf, what, unread)
  if not rf.warned_unreadable then
    rf.warned_unreadable = true
    local text = string.format("I can't hand out %s: %s. I'll keep trying.", what, unread)
    pcall(chat.say, { text = text })
    pcall(events.push, "supply_warning", text)
  end
  rf.target = nil
  task._approach = nil
  return nil
end

function M.tick(task)
  local c = companion.get()
  if not c then
    return { status = "failed", detail = "the companion character is gone" }
  end
  local rf = task._rf

  -- Serve the current customer.
  local target = rf.target
  if target and target.valid then
    local fuel_left = burner_fuel_count(target)
    if fuel_left == nil or fuel_left >= LOW_FUEL_THRESHOLD then
      rf.target = nil
      task._approach = nil
      return nil
    end
    local reached = approach.ensure(task, c, target.position, c.reach_distance)
    if type(reached) == "table" then
      -- Can't get there; skip it this round rather than killing the caretaker.
      rf.target = nil
      task._approach = nil
      return nil
    end
    if reached ~= "ok" then return nil end

    local fuel, unread = pick_fuel(c, target.burner, task.fuel)
    if not fuel and unread then
      return hold_unreadable(task, rf, task.fuel or "fuel", unread)
    end
    if not fuel then
      if not rf.warned_empty then
        rf.warned_empty = true
        local text = "I'm out of fuel to hand out — bring me coal (or tell me to mine some) and I'll keep going."
        pcall(chat.say, { text = text })
        pcall(events.push, "supply_warning", text)
      end
      rf.target = nil
      return nil
    end
    rf.warned_empty = false
    -- handed out from the main inventory only, never the trash slots (#64);
    -- an unreadable count is not an empty one: hold and say why, once
    local have
    have, unread = items.count_main(c, fuel)
    if not have then return hold_unreadable(task, rf, fuel, unread) end
    rf.warned_unreadable = nil
    local n = math.min(have, TOP_UP_COUNT)
    local inserted = 0
    if n > 0 then
      pcall(function() inserted = target.burner.inventory.insert({ name = fuel, count = n }) end)
    end
    if inserted > 0 then
      items.remove_from_main(c, fuel, inserted)
      rf.topped_up = rf.topped_up + 1
    end
    rf.target = nil
    task._approach = nil
    return nil
  end
  rf.target = nil

  -- Look for the next machine running low.
  if game.tick < rf.next_scan then
    c.walking_state = { walking = false }
    return nil
  end
  rf.next_scan = game.tick + SCAN_INTERVAL_TICKS

  local best, best_d
  for _, e in ipairs(vision.filter_known(c.surface.find_entities_filtered({
    position = rf.anchor,
    radius = task.radius,
    force = c.force,
  }), c.surface, c.force)) do
    if e.valid and e.type ~= "character" then
      local fuel_left = burner_fuel_count(e)
      if fuel_left ~= nil and fuel_left < LOW_FUEL_THRESHOLD then
        local d = dist_sq(e.position, c.position)
        if not best or d < best_d then
          best, best_d = e, d
        end
      end
    end
  end
  rf.target = best
  return nil -- persistent: only cancel/replace ends this task
end

return M
