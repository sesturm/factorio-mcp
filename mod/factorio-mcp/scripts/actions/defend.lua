-- defend_area: persistent garrison duty around an anchor. Priorities:
-- 1) shoot enemies that enter the area, 2) refill ammo turrets, 3) repair
-- damaged structures (repair packs, scripts/repair.lua). Runs until
-- cancelled/replaced.
local companion = require("scripts.companion")
local vision = require("scripts.vision")
local equipment = require("scripts.equipment")
local approach = require("scripts.actions.approach")
local walk = require("scripts.actions.walk")
local chat = require("scripts.chat")
local events = require("scripts.events")
local vehicle_fight = require("scripts.actions.vehicle_fight")
local repair = require("scripts.repair")

local M = {}

local DEFAULT_RADIUS = 16
local MAX_RADIUS = 32
local SCAN_INTERVAL_TICKS = 120
local ENEMY_TYPES = { "unit", "unit-spawner", "turret" }
local TURRET_LOW_AMMO = 5
local TURRET_TOP_UP = 10
-- A service target the character couldn't reach (or fill/repair) is left
-- alone this long, so it doesn't starve the work behind it (#84).
local SERVICE_RETRY_TICKS = 1800

local function dist_sq(a, b)
  local dx, dy = a.x - b.x, a.y - b.y
  return dx * dx + dy * dy
end

local function gun_range(c)
  local range = 15
  local name = equipment.current_gun(c)
  if name then
    pcall(function()
      local ap = prototypes.item[name].attack_parameters
      if ap and type(ap.range) == "number" then range = ap.range end
    end)
  end
  return range
end

local function total_ammo(c)
  local n = 0
  pcall(function()
    local inv = c.get_inventory(defines.inventory.character_ammo)
    if inv then
      for i = 1, #inv do
        if inv[i].valid_for_read then n = n + inv[i].count end
      end
    end
  end)
  return n
end

local function stop_shooting(c)
  pcall(function()
    c.shooting_state = { state = defines.shooting.not_shooting }
  end)
end

-- First ammo item carried in the MAIN inventory (turret refills come from
-- there, not from the character's own ammo slots) that turret t takes right
-- now. Returns the name, or nil and true when t couldn't be asked about some
-- carried ammo, or nil, true, "inventory" when the inventory itself can't be
-- read (unknown: never filled blindly, never reported as "none carried").
local function ammo_for(c, t)
  local unknown = false
  local ok, contents = pcall(function() return c.get_main_inventory().get_contents() end)
  if not ok or type(contents) ~= "table" then return nil, true, "inventory" end
  for _, item in ipairs(contents) do
    local is_ammo = false
    pcall(function() is_ammo = prototypes.item[item.name].type == "ammo" end)
    if is_ammo then
      local ok, fits = pcall(function() return t.can_insert({ name = item.name, count = 1 }) end)
      if not ok then
        unknown = true
      elseif fits then
        return item.name
      end
    end
  end
  return nil, unknown
end

-- Repairs held because the packs couldn't be read: until the pack count
-- changes or the retry time is up.
local function repairs_held(def, c)
  local hold = def.repair_hold
  if not hold then return false end
  if game.tick < hold.until_tick and repair.pack_count(c) == hold.packs then return true end
  def.repair_hold = nil
  return false
end

local function where_of(e)
  local name, where = "structure", ""
  pcall(function() name = e.name end)
  pcall(function() where = string.format(" at (%.1f, %.1f)", e.position.x, e.position.y) end)
  return name .. where
end

-- Why a walk failed, as a short fixed public reason. The walker's own text
-- (walk.step's {failed = ...}, or approach.ensure's detail around it) can
-- name positions taken from an enemy the character no longer sees, so it is
-- never passed on; a text not matched here is "walk failed", not "no path".
local WALK_REASONS = {
  { "the pathfinder stayed busy", "pathfinder busy" },
  { "the pathfinder didn't answer", "timed out" },
  { "gave up after walking", "timed out" },
  { "got stuck at", "blocked" },
  { "the pathfinder found no path", "no path" },
  { "the pathfinder's path didn't lead to the goal", "no path" },
  { "kept stepping out of fire or acid", "kept stepping out of fire or acid" },
}
local function walk_reason(text)
  if type(text) ~= "string" then return "walk failed" end
  text = text:gsub("^couldn't get in range: ", "")
  for _, m in ipairs(WALK_REASONS) do
    if text:sub(1, #m[1]) == m[1] then return m[2] end
  end
  -- approach.ensure's exploration rule (vision.check_walk_goal)
  if text:find(" is unexplored", 1, true) then return "unexplored ground" end
  return "walk failed"
end

-- Unreachable targets as supply_warning events. The event ring is shared by
-- every companion, so a duty pushes at most one such event per retry window
-- (SERVICE_RETRY_TICKS). Each target that couldn't be reached waits in
-- def.unreachable_pending; flush_unreachable runs right after a failure and
-- every tick, and while the window is open pushes one event naming the first
-- UNREACHABLE_EVENT_NAMES waiting targets (one target: its own text; more
-- waiting: "(+N more)"), which stay waiting for the next window. Entries
-- whose target is no longer valid (destroyed, mined), was reached in the
-- meantime or, for an enemy, left the area are dropped. When the duty ends
-- (M.stop: cancel, replace, failure) everything still waiting goes out at
-- once in one event.
local UNREACHABLE_EVENT_NAMES = 5
-- Upkeep targets (turrets, repairs) always wait for their event, as before
-- #87; they are bounded by the structures in the radius. Enemies are capped:
-- at most this many wait, more are only counted ("+N more enemies not
-- listed"), so a swarm that can't be reached keeps the list bounded (#87).
-- The count goes out with the next event, or on its own when every listed
-- entry was dropped.
local MAX_UNREACHABLE_ENEMIES = 50

local function unreachable_text(pending, names)
  local parts = {}
  for i = 1, math.min(#pending, names) do parts[#parts + 1] = pending[i].text end
  local text = table.concat(parts, "; ")
  if #pending > names then text = text .. string.format(" (+%d more)", #pending - names) end
  return text
end

local function enemies_word(n) return n == 1 and "enemy" or "enemies" end

-- The counted enemies as text (consumed): appended to an event that lists
-- targets, or on its own when none is listed.
local function overflow_text(def, alone)
  local n = def.unreachable_overflow or 0
  def.unreachable_overflow = nil
  if n == 0 then return "" end
  if alone then return string.format("I couldn't reach %d more %s (not listed)", n, enemies_word(n)) end
  return string.format(" (+%d more %s not listed)", n, enemies_word(n))
end

local function has_overflow(def) return (def.unreachable_overflow or 0) > 0 end

-- Drop every waiting entry for target `key`.
local function unqueue_unreachable(def, key)
  local pending = def.unreachable_pending
  if not pending then return end
  for i = #pending, 1, -1 do
    if pending[i].key == key then table.remove(pending, i) end
  end
end

-- Queue target e, which couldn't be reached for reason `why`, for the event.
-- An enemy's position is named only while the character sees it (it may
-- have walked out of sight while we tried to reach it).
local function queue_unreachable(def, c, key, e, why, is_enemy)
  def.unreachable_pending = def.unreachable_pending or {}
  local pending = def.unreachable_pending
  local enemies = 0
  for _, p in ipairs(pending) do
    if p.key == key then return end -- already waiting: no second entry
    if p.enemy then enemies = enemies + 1 end
  end
  local what = where_of(e)
  if is_enemy then
    if enemies >= MAX_UNREACHABLE_ENEMIES then
      def.unreachable_overflow = (def.unreachable_overflow or 0) + 1
      return
    end
    local seen = false
    pcall(function() seen = #vision.filter_visible({ e }, c.surface, c.force) > 0 end)
    if not seen then
      what = "structure"
      pcall(function() what = e.name end)
    end
  end
  pending[#pending + 1] = { key = key, entity = e, enemy = is_enemy or nil,
    text = string.format("I couldn't reach the %s (%s)", what, why) }
end

-- The defended area for enemies: anchor + radius + the scan's margin (the
-- same one the scan and prune use).
local ENEMY_MARGIN = 8
local function enemy_in_area(def, task, e)
  local inside = false
  pcall(function()
    inside = dist_sq(e.position, def.anchor) <= (task.radius + ENEMY_MARGIN) ^ 2
  end)
  return inside
end

-- Drop waiting entries that are stale right now: the target is no longer
-- valid (destroyed, mined) or, for an enemy, has left the defended area
-- (its warning marker goes with it, so it is named again if it comes back
-- unreachable). Runs right before every emit; upkeep targets stay while valid.
local function drop_stale_unreachable(def, task)
  local pending = def.unreachable_pending
  if not pending then return end
  for i = #pending, 1, -1 do
    local p = pending[i]
    local ok = false
    pcall(function() ok = p.entity.valid == true end)
    if ok and p.enemy and not enemy_in_area(def, task, p.entity) then
      ok = false
      if def.warned_unreachable then def.warned_unreachable[p.key] = nil end
    end
    if not ok then table.remove(pending, i) end
  end
end

local function flush_unreachable(def, task)
  local pending = def.unreachable_pending
  if (not pending or #pending == 0) and not has_overflow(def) then return end
  if game.tick < (def.unreachable_event_until or 0) then return end
  drop_stale_unreachable(def, task)
  pending = def.unreachable_pending or {}
  if #pending == 0 then
    -- every listed entry was dropped: the counted enemies still go out
    if not has_overflow(def) then return end
    def.unreachable_event_until = game.tick + SERVICE_RETRY_TICKS
    pcall(events.push, "supply_warning", overflow_text(def, true))
    return
  end
  def.unreachable_event_until = game.tick + SERVICE_RETRY_TICKS
  local text = unreachable_text(pending, UNREACHABLE_EVENT_NAMES)
  local rest = {}
  for i = UNREACHABLE_EVENT_NAMES + 1, #pending do rest[#rest + 1] = pending[i] end
  def.unreachable_pending = rest
  pcall(events.push, "supply_warning", text .. overflow_text(def))
end

local function skip_key(e)
  local key = nil
  pcall(function() key = e.unit_number end)
  if key then return key end
  pcall(function() key = string.format("%s@%.1f,%.1f", e.name, e.position.x, e.position.y) end)
  return key or "?"
end

-- Leave e out of the service scan for SERVICE_RETRY_TICKS, for one kind
-- of service ("turret" refill or "repair") only: a turret whose refill took
-- nothing is still repaired, one whose repair was refused still refilled.
local function skip_for_now(def, kind, e)
  def.skip = def.skip or {}
  def.skip[kind .. ":" .. tostring(skip_key(e))] = game.tick + SERVICE_RETRY_TICKS
end

-- Keep the duty's memory bounded (#87): expired skips go, and so do
-- unreachable warnings for targets that are gone or, for enemies, have left
-- the area, together with their waiting event entry (one that comes back
-- unreachable is named again).
local function prune(def, task)
  for key, until_tick in pairs(def.skip or {}) do
    if game.tick >= until_tick then def.skip[key] = nil end
  end
  local area = (task.radius + ENEMY_MARGIN) ^ 2
  for key, w in pairs(def.warned_unreachable or {}) do
    if type(w) ~= "table" then
      -- a marker saved by an older mod (`true`): rebuilt from its waiting
      -- entry, so a warning still owed is not lost; without one it goes
      w = nil
      for _, p in ipairs(def.unreachable_pending or {}) do
        if p.key == key then w = { entity = p.entity, enemy = p.enemy } end
      end
      def.warned_unreachable[key] = w
    end
    if w then
      local keep = false
      pcall(function()
        keep = w.entity.valid == true and (not w.enemy or dist_sq(w.entity.position, def.anchor) <= area)
      end)
      if not keep then
        def.warned_unreachable[key] = nil
        -- an enemy's entry goes with it; an upkeep target's entry stays
        -- while the target is valid (drop_stale_unreachable drops the rest)
        if w.enemy then unqueue_unreachable(def, key) end
      end
    end
  end
end

-- Target e was reached after all: nothing left to report about it.
local function reached_again(def, e)
  local key = skip_key(e)
  if def.warned_unreachable then def.warned_unreachable[key] = nil end
  unqueue_unreachable(def, key)
end

local function skipped(def, kind, e)
  if not def.skip then return false end
  local key = kind .. ":" .. tostring(skip_key(e))
  local until_tick = def.skip[key]
  if not until_tick then return false end
  if game.tick >= until_tick then
    def.skip[key] = nil
    return false
  end
  return true
end

local function say_once(def, key, text)
  if not def[key] then
    def[key] = true
    pcall(chat.say, { text = text })
    pcall(events.push, "supply_warning", text)
  end
end

-- A structure the repair helper can't judge (unknown data): named once per duty.
local function say_unjudgeable(def, e, why)
  say_once(def, "warned_repair_unknown", string.format("I can't repair the %s: %s", where_of(e), why))
end

function M.start(task)
  local c = companion.require_companion()
  if not equipment.current_gun(c) and not vehicle_fight.in_vehicle(c) then
    error("defending needs a gun — equip one (and ammo) first")
  end
  local anchor = (task.center and type(task.center.x) == "number") and task.center or c.position
  task.radius = math.max(8, math.min(tonumber(task.radius) or DEFAULT_RADIUS, MAX_RADIUS))
  task._def = {
    anchor = { x = anchor.x, y = anchor.y },
    range = gun_range(c),
    kills = 0,
    next_scan = 0,
  }
end

local function engage(task, c, def)
  local enemy = def.enemy
  if total_ammo(c) == 0 then
    stop_shooting(c)
    def.enemy = nil
    say_once(def, "warned_ammo",
      "I'm out of personal ammo — I'll keep servicing turrets, but bring me magazines!")
    return
  end
  def.warned_ammo = nil

  local dx, dy = enemy.position.x - c.position.x, enemy.position.y - c.position.y
  local dist = math.sqrt(dx * dx + dy * dy)
  if dist > def.range - 1 then
    stop_shooting(c)
    if skipped(def, "enemy", enemy) then
      -- one we couldn't reach, shot while in range, has stepped out of it:
      -- let go until its skip is over, never walked at (#87)
      c.walking_state = { walking = false }
      def.enemy = nil
      def.engaged = false -- let go, not killed
      def.walk = nil
      return
    end
    if not def.walk or not def.walk_goal
      or math.abs(def.walk_goal.x - enemy.position.x) + math.abs(def.walk_goal.y - enemy.position.y) > 3 then
      def.walk = {}
      def.walk_goal = { x = enemy.position.x, y = enemy.position.y }
      walk.begin(def.walk, c, def.walk_goal, math.max(def.range - 2, 2), def.range - 1)
    end
    local r = walk.step(def.walk, c, task.id)
    if type(r) == "table" then
      -- unreachable (water, cliffs): left out of the scan for a while, so
      -- turret service and repairs go on (#87); named once in an event
      local key = skip_key(enemy)
      def.warned_unreachable = def.warned_unreachable or {}
      if not def.warned_unreachable[key] then
        def.warned_unreachable[key] = { entity = enemy, enemy = true }
        queue_unreachable(def, c, key, enemy, walk_reason(r.failed), true)
        flush_unreachable(def, task)
      end
      skip_for_now(def, "enemy", enemy)
      def.enemy = nil
      def.engaged = false -- let go, not killed
      def.walk = nil
    elseif r == "arrived" then
      def.walk = nil
    end
    return
  end
  c.walking_state = { walking = false }
  reached_again(def, enemy)
  def.engaged = true
  c.shooting_state = {
    state = defines.shooting.shooting_enemies,
    position = { x = enemy.position.x, y = enemy.position.y },
  }
end

local function service(task, c, def)
  local target = def.service
  if not (target and target.valid) then
    def.service = nil
    return false
  end
  local reached = approach.ensure(task, c, target.position, c.reach_distance)
  if type(reached) == "table" then
    -- can't get there: leave it for a while, the scan moves on (#84)
    local key = skip_key(target)
    def.warned_unreachable = def.warned_unreachable or {}
    if not def.warned_unreachable[key] then
      def.warned_unreachable[key] = { entity = target }
      local why = walk_reason(reached.detail)
      pcall(chat.say, { text = string.format("I can't reach the %s (%s) — I'll try again in %d s",
        where_of(target), why, math.floor(SERVICE_RETRY_TICKS / 60)) })
      -- the event goes out with flush_unreachable (rate-limited, combined),
      -- maybe later or after the duty ended: only what happened, no retry
      -- promise
      queue_unreachable(def, c, key, target, why, false)
      flush_unreachable(def, task)
    end
    -- unreachable is the target's state, not the service's: both kinds wait
    skip_for_now(def, "turret", target)
    skip_for_now(def, "repair", target)
    def.service = nil
    task._approach = nil
    return false
  end
  if reached ~= "ok" then return true end
  reached_again(def, target)

  if def.service_kind == "turret" then
    -- checked again right now: the ammo may be gone or not fit any more
    local ammo_name = ammo_for(c, target)
    local inserted = 0
    if ammo_name then
      -- counted and taken from the main inventory only: the gun's own
      -- magazines stay in its ammo slot (#64)
      local main = c.get_main_inventory()
      local n = math.min(main.get_item_count(ammo_name), TURRET_TOP_UP)
      if n > 0 then
        pcall(function() inserted = target.insert({ name = ammo_name, count = n }) end)
      end
      if inserted > 0 then
        main.remove({ name = ammo_name, count = inserted })
        def.refills = (def.refills or 0) + 1
        def.warned_turret_ammo = nil
        def.warned_turret_unknown = nil
      end
    end
    -- nothing went in: the next scan decides again (no ammo -> not picked)
    if inserted == 0 then skip_for_now(def, "turret", target) end
    def.service = nil
    return false
  end

  -- repair (shared mechanics, scripts/repair.lua: one tick, pack drained
  -- from the inventory, target rechecked right now)
  local heal, res, why, unknown = repair.heal_tick(c, target, c.force)
  if res == "no_packs" then
    say_once(def, "warned_repair", "structures are damaged but I have no repair packs left")
    def.service = nil
    return false
  end
  if not heal then
    if res == "unreadable" then
      -- the packs' fault, not the target's: hold all repairs until the
      -- packs change or the retry time is up (no wandering from target to
      -- target healing nothing)
      def.repair_hold = { until_tick = game.tick + SERVICE_RETRY_TICKS, packs = repair.pack_count(c) }
      say_once(def, "warned_repair_unreadable", "I can't read my repair packs' durability, so I can't repair")
    elseif res == "cant" then
      skip_for_now(def, "repair", target) -- this target only
    end
    if res == "cant" and unknown then
      say_unjudgeable(def, target, why)
    end
    def.service = nil
    return false
  end
  def.warned_repair = nil
  def.warned_repair_unreadable = nil
  local hp, max = repair.health_of(target)
  if not hp or repair.is_full(hp, max) then
    def.repairs = (def.repairs or 0) + 1
    def.service = nil
  end
  return true
end

function M.tick(task)
  local c = companion.get()
  if not c then
    return { status = "failed", detail = "the companion character is gone" }
  end
  local def = task._def
  flush_unreachable(def, task) -- unreachable targets held back by the event rate limit

  -- From a vehicle: guard from where it stands with its guns (no turret
  -- service or repairs from the driver's seat).
  local car = vehicle_fight.in_vehicle(c)
  if car then
    local r, why = vehicle_fight.guard_tick(task, c, car, def)
    if r == "no_ammo" then
      say_once(def, "warned_vehicle_ammo", "the " .. car.name .. " is out of ammo — load more (service_vehicle)")
    else
      def.warned_vehicle_ammo = nil
    end
    if r == "held" then
      -- enemies in range, but every shot would hit own entities: say so once
      say_once(def, "warned_vehicle_held", why)
    else
      def.warned_vehicle_held = nil
    end
    if vehicle_fight.health_frac(car) < 0.3 then
      say_once(def, "warned_vehicle_hp", "the " .. car.name .. " is below 30% health — repair it (service_vehicle)")
    end
    return nil
  end

  -- Priority 1: an enemy we're on.
  if def.enemy and def.enemy.valid then
    engage(task, c, def)
    return nil
  end
  if def.engaged then
    def.kills = def.kills + 1
    def.engaged = false
  end
  def.enemy = nil
  stop_shooting(c)

  -- Priority 2: current service job (turret refill / repair).
  if def.service then
    service(task, c, def)
    return nil
  end

  -- Periodic scan for new work.
  if game.tick < def.next_scan then
    c.walking_state = { walking = false }
    return nil
  end
  def.next_scan = game.tick + SCAN_INTERVAL_TICKS
  prune(def, task)

  -- Enemies first. One we couldn't reach is left out for a while unless it
  -- is in gun range now (no walk needed); without personal ammo none is
  -- picked. Either way the scan goes on to turrets and repairs (#87).
  local best, best_d
  local unreachable_n, any_enemy = 0, false
  local in_range = (def.range - 1) ^ 2
  for _, e in ipairs(vision.filter_visible(c.surface.find_entities_filtered({
    type = ENEMY_TYPES,
    force = game.forces.enemy,
    position = def.anchor,
    radius = task.radius + ENEMY_MARGIN,
  }), c.surface, c.force)) do
    if e.valid then
      any_enemy = true
      local d = dist_sq(e.position, c.position)
      if d > in_range and skipped(def, "enemy", e) then
        unreachable_n = unreachable_n + 1
      elseif not best or d < best_d then
        best, best_d = e, d
      end
    end
  end
  if best and total_ammo(c) == 0 then
    say_once(def, "warned_ammo", "I'm out of personal ammo — I'll keep servicing turrets, but bring me magazines!")
    best = nil
  elseif any_enemy and total_ammo(c) > 0 then
    def.warned_ammo = nil
  end
  if best then
    def.enemy = best
    def.walk = nil
    return nil
  end
  -- only enemies we can't reach: never "clear". Said when the number
  -- changes, at most once per SERVICE_RETRY_TICKS (the event ring is shared);
  -- a change held back by that is said once the window is over.
  if unreachable_n ~= (def.unreachable_enemies_said or 0)
    and (unreachable_n == 0 or game.tick >= (def.unreachable_enemies_until or 0)) then
    def.unreachable_enemies_said = unreachable_n
    if unreachable_n > 0 then
      def.unreachable_enemies_until = game.tick + SERVICE_RETRY_TICKS
      local text = string.format("%d %s in the area can't be reached — I keep servicing and repairing meanwhile",
        unreachable_n, unreachable_n == 1 and "enemy" or "enemies")
      pcall(chat.say, { text = text })
      pcall(events.push, "supply_warning", text)
    end
  end

  -- Turrets low on ammo.
  for _, t in ipairs(vision.filter_known(c.surface.find_entities_filtered({
    type = "ammo-turret",
    force = c.force,
    position = def.anchor,
    radius = task.radius,
  }), c.surface, c.force)) do
    if t.valid and not skipped(def, "turret", t) then
      local count = 0
      pcall(function()
        local inv = t.get_inventory(defines.inventory.turret_ammo)
        if inv then count = inv.get_item_count() end
      end)
      if count < TURRET_LOW_AMMO then
        -- only picked when we carry ammo it takes; otherwise said once and
        -- passed over, so repairs aren't starved (#84); checked every scan
        local ammo_name, unknown, what = ammo_for(c, t)
        if ammo_name then
          def.service = t
          def.service_kind = "turret"
          task._approach = nil
          return nil
        elseif what == "inventory" then
          say_once(def, "warned_inventory_unknown", string.format(
            "I can't read my inventory, so I don't fill the %s", where_of(t)))
        elseif unknown then
          say_once(def, "warned_turret_unknown", string.format(
            "I can't tell whether the %s takes the ammo I carry, so I don't fill it", where_of(t)))
        else
          say_once(def, "warned_turret_ammo", string.format(
            "the %s needs ammo but I carry none it takes — bring me magazines to hand out", where_of(t)))
        end
      end
    end
  end

  -- Damaged structures.
  for _, e in ipairs(vision.filter_known(c.surface.find_entities_filtered({
    force = c.force,
    position = def.anchor,
    radius = task.radius,
  }), c.surface, c.force)) do
    if e.valid and not skipped(def, "repair", e) then
      local damaged, why = repair.is_damaged(e, c.force)
      if damaged and repair.pack_count(c) == 0 then
        -- nothing to repair with: said once, no walking to it
        say_once(def, "warned_repair", "structures are damaged but I have no repair packs left")
        break
      end
      if damaged and repairs_held(def, c) then break end -- packs unreadable, said once
      if damaged then
        def.service = e
        def.service_kind = "repair"
        task._approach = nil
        return nil
      end
      -- damage or repairability can't be judged: not healed, said once
      if why then say_unjudgeable(def, e, why) end
    end
  end

  return nil -- persistent: only cancel/replace ends this duty
end

-- The duty ends (cancel, replace or failure; tasks.finish calls this):
-- unreachable targets still waiting for their event are reported now, all
-- in one event, without the rate limit.
function M.stop(task)
  local def = task and task._def
  if not def then return end
  drop_stale_unreachable(def, task)
  local pending = def.unreachable_pending or {}
  if #pending == 0 then
    if has_overflow(def) then pcall(events.push, "supply_warning", overflow_text(def, true)) end
    return
  end
  def.unreachable_pending = {}
  pcall(events.push, "supply_warning", unreachable_text(pending, #pending) .. overflow_text(def))
end

return M
