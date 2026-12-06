-- Combat from a vehicle (0.3.5): fight and defend_area while the character
-- drives a car or tank. The driver's shooting_state fires the vehicle's
-- selected gun (measured live on 2.1: a tank cannon at 27 tiles killed a
-- small worm). Normal player mechanics: the vehicle's own guns and ammo
-- inventory, real driving.
--
-- fight keeps its distance: a building target (spawner, worm) is shot from a
-- stand-off point just inside the weapon's range, chosen outside the range
-- of every known worm (+ margin) and reached on a straight line that stays
-- outside them too; a worm that outranges the weapon is left alone and
-- reported. Units are shot where they are. Below flee_below vehicle health
-- the vehicle drives back to where the fight started. Every move goes
-- through drive.steer, which never rams the force's own buildings: it brakes
-- and backs off, and a retreat blocked by one fails naming it.
local companion = require("scripts.companion")
local vision = require("scripts.vision")
local drive = require("scripts.actions.drive")

local M = {}

local atan2 = math.atan2 or math.atan -- Factorio's Lua 5.2 has atan2; 5.4 (offline tests) math.atan(y, x)

local ENEMY_TYPES = { "unit", "unit-spawner", "turret" }
local WORM_MARGIN = 3     -- tiles kept outside a worm's range
local TARGET_MARGIN = 1.5 -- ... and outside the range of the worm being shot
local RANGE_MARGIN = 2    -- stand-off distance = weapon range - this
local ARRIVE = 1.5        -- stand-off point reached (must stay < RANGE_MARGIN)
local KITE_ARRIVE = 3
local SCAN_TICKS = 30
local DEFAULT_FLEE_BELOW = 0.5
local KITE_RADIUS = 14    -- units closer than this: back off while shooting
local KITE_STEP = 20
local LEASH = 30          -- backing off never leaves radius + LEASH around the anchor

local KIND = {
  cannon = { ["tank-cannon"] = true },
  ["machine-gun"] = { ["tank-machine-gun"] = true, ["vehicle-machine-gun"] = true },
  flamethrower = { ["tank-flamethrower"] = true },
}

local function dist(a, b)
  local dx, dy = a.x - b.x, a.y - b.y
  return math.sqrt(dx * dx + dy * dy)
end

-- storage-safe key (task state lives in storage: no LuaObject keys)
local function key_of(e)
  return e.unit_number or string.format("%s@%.1f,%.1f", e.name, e.position.x, e.position.y)
end

local function kills_phrase(n)
  return string.format("%d kill%s", n, n == 1 and "" or "s")
end

-- The vehicle's guns: array {index, name, range, ammo} (gun slot i shoots
-- from ammo slot i).
function M.guns(car)
  local list = {}
  pcall(function()
    local g = car.prototype.indexed_guns
    if g then for i, p in ipairs(g) do list[i] = p end end
  end)
  if #list == 0 then
    pcall(function()
      for _, p in pairs(car.prototype.guns or {}) do list[#list + 1] = p end
    end)
  end
  local ammo_inv = nil
  pcall(function() ammo_inv = car.get_inventory(defines.inventory.car_ammo) end)
  local out = {}
  for i, p in ipairs(list) do
    local range, ammo, ammo_name = 0, 0, nil
    pcall(function() range = p.attack_parameters.range or 0 end)
    pcall(function()
      local s = ammo_inv and ammo_inv[i]
      if s and s.valid_for_read then ammo, ammo_name = s.count, s.name end
    end)
    out[#out + 1] = { index = i, name = p.name, range = range, ammo = ammo, ammo_name = ammo_name }
  end
  return out
end

local function gun_of_kind(guns, kind)
  for _, g in ipairs(guns) do
    if KIND[kind] and KIND[kind][g.name] and g.ammo > 0 then return g end
  end
  return nil
end

-- The gun to use on `target`: the requested kind, else (auto) the cannon for
-- buildings and the machine gun for units, falling back to whatever has ammo.
function M.choose_gun(guns, want, target_type)
  if want and want ~= "auto" then return gun_of_kind(guns, want) end
  local first = (target_type == "unit") and "machine-gun" or "cannon"
  local second = (first == "cannon") and "machine-gun" or "cannon"
  local g = gun_of_kind(guns, first) or gun_of_kind(guns, second)
  if g then return g end
  for _, x in ipairs(guns) do if x.ammo > 0 then return x end end
  return nil
end

local function stop_shooting(c)
  pcall(function() c.shooting_state = { state = defines.shooting.not_shooting } end)
end

-- kills: every enemy we fired at is remembered (LuaEntity values are fine
-- in storage); one that has become invalid since counts as a kill
local MAX_FIRED = 80
local function count_kills(f)
  local fired = f.fired or {}
  local keep = {}
  for _, e in ipairs(fired) do
    if e.valid then keep[#keep + 1] = e else f.kills = f.kills + 1 end
  end
  f.fired = keep
end

local function shoot(c, car, gun, target, f)
  if f then
    f.fired = f.fired or {}
    local known = false
    for _, e in ipairs(f.fired) do if e == target then known = true break end end
    if not known and #f.fired < MAX_FIRED then f.fired[#f.fired + 1] = target end
  end
  pcall(function() car.selected_gun_index = gun.index end)
  c.shooting_state = {
    state = defines.shooting.shooting_enemies,
    position = { x = target.position.x, y = target.position.y },
  }
end

local function health_frac(car)
  local hp, max = 1, 1
  pcall(function()
    hp = car.health
    max = car.max_health or car.prototype.get_max_health()
  end)
  if not max or max <= 0 then return 1 end
  return hp / max
end

-- Worms on known ground near the anchor, with their prototype range.
local function known_worms(c, center, radius)
  local out = {}
  for _, w in ipairs(vision.filter_known(c.surface.find_entities_filtered({
    type = "turret", force = game.forces.enemy, position = center, radius = radius,
  }), c.surface, c.force)) do
    if w.valid then
      local r = 0
      pcall(function() r = w.prototype.attack_parameters.range or 0 end)
      out[#out + 1] = { e = w, range = r }
    end
  end
  return out
end

-- distance from point p to the segment a-b
local function seg_dist(p, a, b)
  local vx, vy = b.x - a.x, b.y - a.y
  local l2 = vx * vx + vy * vy
  local t = 0
  if l2 > 0 then t = math.max(0, math.min(1, ((p.x - a.x) * vx + (p.y - a.y) * vy) / l2)) end
  return dist(p, { x = a.x + t * vx, y = a.y + t * vy })
end

-- A stand-off point `standoff` tiles from the target, outside every worm's
-- range, reachable on a straight line outside them; nil when none.
function M.standoff(from, target_pos, standoff, worms, target_entity)
  local base = atan2(from.y - target_pos.y, from.x - target_pos.x)
  for _, deg in ipairs({ 0, 25, -25, 50, -50, 75, -75, 100, -100, 130, -130, 180 }) do
    local a = base + math.rad(deg)
    local p = { x = target_pos.x + math.cos(a) * standoff, y = target_pos.y + math.sin(a) * standoff }
    local ok = true
    for _, w in ipairs(worms) do
      if w.e.valid then
        local need = w.range + ((w.e == target_entity) and TARGET_MARGIN or WORM_MARGIN)
        if dist(p, w.e.position) < need then ok = false break end
        if w.e ~= target_entity and seg_dist(w.e.position, from, p) < need then ok = false break end
      end
    end
    if ok then return p end
  end
  return nil
end

local function max_range(guns)
  local r = 0
  for _, g in ipairs(guns) do if g.ammo > 0 and g.range > r then r = g.range end end
  return r
end

local function total_ammo(guns)
  local n = 0
  for _, g in ipairs(guns) do n = n + g.ammo end
  return n
end

local function visible_enemies(c, center, radius)
  local out = {}
  for _, e in ipairs(vision.filter_visible(c.surface.find_entities_filtered({
    type = ENEMY_TYPES, force = game.forces.enemy, position = center, radius = radius,
  }), c.surface, c.force)) do
    if e.valid then out[#out + 1] = e end
  end
  return out
end

function M.in_vehicle(c)
  local v = nil
  pcall(function() v = c.vehicle end)
  return v and v.valid and v.type == "car" and v or nil
end

-- Units near the vehicle: nearest one and their centroid within KITE_RADIUS.
local function close_units(c, car)
  local near, sx, sy, n = nil, 0, 0, 0
  local nd = nil
  for _, e in ipairs(visible_enemies(c, car.position, KITE_RADIUS)) do
    if e.type == "unit" then
      n = n + 1
      sx, sy = sx + e.position.x, sy + e.position.y
      local d = dist(e.position, car.position)
      if not nd or d < nd then near, nd = e, d end
    end
  end
  if n == 0 then return nil end
  return near, { x = sx / n, y = sy / n }
end

-- A point KITE_STEP tiles away from `from_pos` (the units), outside the
-- worms' range and inside the leash around the anchor; nil when there is
-- none (then the vehicle stands and fights).
function M.kite_goal(pos, from_pos, worms, anchor, leash)
  local dx, dy = pos.x - from_pos.x, pos.y - from_pos.y
  if math.sqrt(dx * dx + dy * dy) < 0.1 then dx, dy = anchor.x - pos.x, anchor.y - pos.y end
  local base = atan2(dy, dx)
  for _, deg in ipairs({ 0, 30, -30, 60, -60, 90, -90 }) do
    local a = base + math.rad(deg)
    local p = { x = pos.x + math.cos(a) * KITE_STEP, y = pos.y + math.sin(a) * KITE_STEP }
    local ok = dist(p, anchor) <= leash
    if ok then
      for _, w in ipairs(worms or {}) do
        if w.e.valid and dist(p, w.e.position) < w.range + WORM_MARGIN then ok = false break end
      end
    end
    if ok then return p end
  end
  return nil
end

-- shoot the nearest unit in range of a loaded gun; true when firing
local function fire_at_units(c, car, f, guns)
  local best, bd = nil, nil
  for _, e in ipairs(visible_enemies(c, car.position, 32)) do
    if e.type == "unit" then
      local d = dist(e.position, car.position)
      if not bd or d < bd then best, bd = e, d end
    end
  end
  if best then
    local g = M.choose_gun(guns, f.want, "unit")
    if g and bd <= g.range - 0.5 then shoot(c, car, g, best, f) return true end
  end
  return false
end

-- --------------------------------------------------------------- fight

function M.start(task, c, car)
  local guns = M.guns(car)
  if #guns == 0 then error("the " .. car.name .. " has no guns") end
  if total_ammo(guns) == 0 then
    error("the " .. car.name .. " has no ammo loaded — service_vehicle with ammo first")
  end
  local want = task.vehicle_weapon or "auto"
  if want ~= "auto" and not KIND[want] then
    error("vehicle_weapon must be auto, cannon, machine-gun or flamethrower")
  end
  if want ~= "auto" and not gun_of_kind(guns, want) then
    error(string.format("the %s has no %s with ammo loaded", car.name, want))
  end
  task.flee_below = tonumber(task.flee_below) or DEFAULT_FLEE_BELOW
  local anchor = (task.target and type(task.target.x) == "number") and task.target or car.position
  task._vfight = {
    car = car,
    anchor = { x = anchor.x, y = anchor.y },
    home = { x = car.position.x, y = car.position.y },
    want = want, kills = 0, skipped = {}, next_scan = 0,
  }
end

local function pick(task, c, car, f, guns)
  local enemies = visible_enemies(c, f.anchor, task.radius)
  local worms = known_worms(c, f.anchor, task.radius + 60)
  f.worms = worms
  local pos = car.position
  -- 1) units already in range of a loaded gun: shoot where they are
  local best, bd = nil, nil
  for _, e in ipairs(enemies) do
    if e.type == "unit" then
      local g = M.choose_gun(guns, f.want, "unit")
      local d = dist(e.position, pos)
      if g and d <= g.range - 1 and (not bd or d < bd) then best, bd = e, d end
    end
  end
  if best then return best, nil end
  -- 2) buildings, nearest first, from a safe stand-off point
  local statics = {}
  for _, e in ipairs(enemies) do
    if e.type ~= "unit" and not f.skipped[key_of(e)] then statics[#statics + 1] = e end
  end
  table.sort(statics, function(a, b) return dist(a.position, pos) < dist(b.position, pos) end)
  for _, e in ipairs(statics) do
    local g = M.choose_gun(guns, f.want, e.type)
    if g then
      local standoff = g.range - RANGE_MARGIN - ((f.shrink or {})[key_of(e)] or 0)
      local p = M.standoff(pos, e.position, standoff, worms, e)
      if p then return e, p end
      f.skipped[key_of(e)] = { name = e.name, x = e.position.x, y = e.position.y }
    end
  end
  -- 3) units out of range: wait for them where we are
  for _, e in ipairs(enemies) do
    if e.type == "unit" then return e, nil end
  end
  return nil, nil
end

local function skipped_text(f)
  local parts, n = {}, 0
  for _, s in pairs(f.skipped) do
    n = n + 1
    if #parts < 6 then parts[#parts + 1] = string.format("%s (%.0f, %.0f)", s.name, s.x, s.y) end
  end
  if n == 0 then return nil end
  return string.format("%d target(s) left: no stand-off point outside the worms' range — %s", n, table.concat(parts, ", "))
end

function M.tick(task, c)
  local f = task._vfight
  local car = M.in_vehicle(c)
  if not car then
    stop_shooting(c)
    if f.car and not f.car.valid then
      return { status = "failed", detail = "the vehicle was destroyed — " .. kills_phrase(f.kills) .. "; I'm on foot" }
    end
    return { status = "failed", detail = "I'm not in the vehicle anymore — " .. kills_phrase(f.kills) }
  end

  count_kills(f)
  -- retreat below the health threshold, firing at units in range
  if f.retreating or health_frac(car) < task.flee_below then
    if not fire_at_units(c, car, f, M.guns(car)) then stop_shooting(c) end
    f.retreating = true
    f.drv = f.drv or {}
    local r = drive.steer(c, car, f.home, 4, f.drv)
    if r == "arrived" then
      return { status = "done", detail = string.format(
        "retreated to (%.0f, %.0f) at %d%% vehicle health after %s — repair it (service_vehicle) before the next fight",
        f.home.x, f.home.y, math.floor(health_frac(car) * 100 + 0.5), kills_phrase(f.kills)) }
    end
    if type(r) == "table" then return r end
    return nil
  end

  local guns = M.guns(car)
  if total_ammo(guns) == 0 then
    stop_shooting(c)
    drive.brake(c)
    return { status = "failed", detail = string.format(
      "the %s is out of ammo after %s — enemies remain, load more (service_vehicle)", car.name, kills_phrase(f.kills)) }
  end

  count_kills(f)
  local target = f.target
  if not (target and target.valid) then
    f.target, f.goal, f.drv = nil, nil, nil
    target = nil
  end
  if not target or game.tick >= f.next_scan then
    f.next_scan = game.tick + SCAN_TICKS
    local t, goal = pick(task, c, car, f, guns)
    if t ~= target then f.drv = nil end
    target, f.target, f.goal = t, t, goal
    if not target then
      stop_shooting(c)
      drive.brake(c)
      local left = skipped_text(f)
      return { status = "done", detail = string.format("area cleared from the %s — %s%s", car.name,
        kills_phrase(f.kills), left and ("; " .. left) or "") }
    end
  end

  -- units closing in: back off away from them, firing at the nearest
  local near, centroid = close_units(c, car)
  if near then
    if not fire_at_units(c, car, f, guns) then stop_shooting(c) end
    if not f.kite_until or game.tick >= f.kite_until then
      f.kite_goal = M.kite_goal(car.position, centroid, f.worms, f.anchor, task.radius + LEASH)
      f.kite_until = game.tick + 60
      f.kite_drv = {}
    end
    if f.kite_goal then
      local r = drive.steer(c, car, f.kite_goal, KITE_ARRIVE, f.kite_drv)
      if r == "arrived" then
        f.kite_goal = nil
      elseif type(r) == "table" then
        -- an own building behind us (drive.steer won't ram it): stand and fight
        drive.brake(c)
        f.kite_goal = nil
      end
    else
      drive.brake(c) -- at the end of the leash: stand and fight
    end
    f.drv = nil
    return nil
  end
  f.kite_goal = nil

  local gun = M.choose_gun(guns, f.want, target.type)
  local d = dist(target.position, car.position)
  if gun and d <= gun.range then
    shoot(c, car, gun, target, f)
  else
    stop_shooting(c)
  end
  if f.goal then
    f.drv = f.drv or {}
    local r = drive.steer(c, car, f.goal, ARRIVE, f.drv)
    if r == "arrived" and not (gun and d <= gun.range) then
      -- parked just outside the weapon's range: move the stand-off 1 tile in
      -- (the worm check in standoff() still applies) and pick again
      f.shrink = f.shrink or {}
      local k = key_of(target)
      f.shrink[k] = (f.shrink[k] or 0) + 1
      f.goal, f.drv, f.next_scan = nil, nil, 0
      if f.shrink[k] > 6 then
        f.skipped[k] = { name = target.name, x = target.position.x, y = target.position.y }
        f.target = nil
      end
    elseif type(r) == "table" then
      -- can't get there: leave this target
      f.skipped[key_of(target)] = { name = target.name, x = target.position.x, y = target.position.y }
      f.target, f.goal, f.drv = nil, nil, nil
    end
  else
    drive.brake(c)
  end
  return nil
end

-- ------------------------------------------------------- defend_area

-- One tick of guarding from a parked vehicle: shoot the nearest visible
-- enemy within the guns' range, never drive. Returns kills to count.
function M.guard_tick(task, c, car, def)
  drive.brake(c)
  local guns = M.guns(car)
  if total_ammo(guns) == 0 then
    stop_shooting(c)
    return "no_ammo"
  end
  local t = def.vtarget
  if not (t and t.valid) then
    if def.vengaged then def.kills = def.kills + 1 end
    def.vengaged = false
    t = nil
    if game.tick >= (def.next_vscan or 0) then
      def.next_vscan = game.tick + SCAN_TICKS
      local reach = max_range(guns)
      local best, bd = nil, nil
      for _, e in ipairs(visible_enemies(c, def.anchor, task.radius + 8)) do
        local d = dist(e.position, car.position)
        if d <= reach - 0.5 and (not bd or d < bd) then best, bd = e, d end
      end
      t = best
    end
    def.vtarget = t
  end
  if not t then
    stop_shooting(c)
    return nil
  end
  local gun = M.choose_gun(guns, task.vehicle_weapon or "auto", t.type)
  if gun and dist(t.position, car.position) <= gun.range - 0.5 then
    shoot(c, car, gun, t)
    def.vengaged = true
  else
    stop_shooting(c)
    def.vtarget = nil
  end
  return nil
end

M.health_frac = health_frac
return M
