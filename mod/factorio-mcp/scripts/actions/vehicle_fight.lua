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
-- reported. Units are shot where they are; idle ones out of range are
-- approached to a stand-off point like buildings. Below flee_below vehicle health
-- the vehicle drives back to where the fight started. Every move goes
-- through drive.steer, which never rams the force's own buildings: it brakes
-- and backs off, and a retreat blocked by one fails naming it.
--
-- No friendly fire (#45): a gun is only fired when no own entity is in harm's
-- way, read from the ammo's prototype (measured live on 2.1): an area blast
-- (explosive cannon shell: radius 4, force "all") must not reach an own
-- entity around the target, and a projectile (every cannon shell) collides
-- with whatever stands in its path, own walls and turrets included, so the
-- line of fire must be clear; an explosive shell stopped on the way (a tree,
-- a biter) blows up there, so its whole path keeps the blast radius clear.
-- In auto mode a target next to own entities falls back to the machine gun
-- (bullets hit the target directly). Stand-off points are chosen so the line
-- of fire is clear.
--
-- Out of sight: enemy buildings on the map (known chunks) but out of view
-- are approached at their stand-off point and only shot once seen; one still
-- unseen from there is reported, and an area that lies beyond view is not
-- called cleared.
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
local UNIT_WAIT_TICKS = 600 -- a unit we can neither reach nor shoot is waited for this long, then left
local DEFAULT_FLEE_BELOW = 0.5
local KITE_RADIUS = 14    -- units closer than this: back off while shooting
local KITE_STEP = 20
local LEASH = 30          -- backing off never leaves radius + LEASH around the anchor
local SPLASH_MARGIN = 1.5 -- tiles kept between a blast's edge and own entities
local PATH_HALF = 1.0     -- a shell's half-width (0.3) + margin, kept clear along its path
local FLAME_SPLASH = 5    -- fire streams: burning ground spreads, keep well clear
local UNKNOWN_SPLASH = 4  -- blast assumed for a projectile whose effects can't be read (explosive shell)
local HAZARD_TICKS = 30   -- a "hold fire" verdict is re-checked this often (or when anything moves)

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

-- ------------------------------------------------------- friendly fire

-- What an ammo does on its way and at the target, from its prototype:
-- {splash = largest area radius (0 = none), projectile = travels and hits
-- what is in its way, unclassified = nothing known: hold fire}. What can't
-- be read is never taken as "no blast": a projectile with unreadable
-- effects blasts at least UNKNOWN_SPLASH tiles (more if a name rule says
-- so); ammo with no readable type falls back to the name rules. Prototypes are the
-- same in every game, so the cache is plain module state (not storage).
local profiles = {}

local SKIP_KEYS = { collision_mask = true, entity_flags = true, trigger_target_mask = true,
  offset_deviation = true, offsets = true, tile_collision_mask = true, damage = true }

local function scan_trigger(t, out, depth, seen)
  if type(t) ~= "table" or depth > 16 then return end
  if t.type == "area" and type(t.radius) == "number" and t.radius > out.splash then out.splash = t.radius end
  if t.type == "projectile" and type(t.projectile) == "string" and not seen[t.projectile] then
    out.projectile = true
    seen[t.projectile] = true
    local read = pcall(function()
      local p = prototypes.entity[t.projectile]
      if not p then error("no projectile prototype") end
      scan_trigger(p.attack_result, out, depth + 1, seen)
      scan_trigger(p.final_attack_result, out, depth + 1, seen)
    end)
    if not read then out.incomplete = true end
  end
  if t.type == "stream" then out.stream = true end
  for k, v in pairs(t) do
    if type(v) == "table" and not SKIP_KEYS[k] then scan_trigger(v, out, depth + 1, seen) end
  end
end

function M.ammo_profile(name)
  if not name then return { splash = 0, projectile = false } end
  local cached = profiles[name]
  if cached then return cached end
  local out = { splash = 0, projectile = false }
  local found = false
  local read = pcall(function()
    local item = prototypes.item[name]
    local at = item and (item.get_ammo_type("vehicle") or item.get_ammo_type())
    if at then
      if type(at.action) ~= "table" then error("no ammo action") end
      scan_trigger(at.action, out, 0, {})
      found = true -- only once the ammo type was read
    end
  end)
  if not found or out.incomplete then
    -- prototype data missing or partly unreadable: go by the name (all
    -- cannon shells fly, explosive ones blast)
    local known = false
    if name:find("cannon%-shell") or name:find("rocket") then out.projectile, known = true, true end
    if name:find("explosive") or name:find("rocket") or name:find("atomic") then
      out.splash, known = math.max(out.splash, 4), true
    end
    if name:find("flamethrower") then out.stream, known = true, true end
    if name:find("magazine") or name:find("bullet") then known = true end
    if out.incomplete then
      -- a projectile whose effects can't be read: assume a blast, whatever
      -- the name says (a name can tell us a blast, never rule one out)
      out.splash = math.max(out.splash, UNKNOWN_SPLASH)
    end
    -- no readable ammo type (missing, unreadable action, scan error) and no rule: hold fire
    if not found and not known then out.unclassified = true end
  end
  out.incomplete = nil
  if out.stream then out.splash = math.max(out.splash, FLAME_SPLASH) end
  profiles[name] = out
  return out
end

local function box_of(e)
  local x1, y1, x2, y2
  pcall(function()
    local bb = e.bounding_box
    local lt, rb = bb.left_top or bb[1], bb.right_bottom or bb[2]
    x1, y1, x2, y2 = lt.x or lt[1], lt.y or lt[2], rb.x or rb[1], rb.y or rb[2]
  end)
  if not x1 then
    local p = e.position
    x1, y1, x2, y2 = p.x - 0.5, p.y - 0.5, p.x + 0.5, p.y + 0.5
  end
  return x1, y1, x2, y2
end

local function point_box_dist(p, x1, y1, x2, y2)
  local dx = math.max(x1 - p.x, 0, p.x - x2)
  local dy = math.max(y1 - p.y, 0, p.y - y2)
  return math.sqrt(dx * dx + dy * dy)
end

-- does the segment a-b cross the box? (Liang-Barsky clipping)
local function seg_hits_box(a, b, x1, y1, x2, y2)
  local t0, t1 = 0, 1
  local dx, dy = b.x - a.x, b.y - a.y
  local function clip(p, q)
    if p == 0 then return q >= 0 end
    local r = q / p
    if p < 0 then
      if r > t1 then return false end
      if r > t0 then t0 = r end
    else
      if r < t0 then return false end
      if r < t1 then t1 = r end
    end
    return true
  end
  return clip(-dx, a.x - x1) and clip(dx, x2 - a.x) and clip(-dy, a.y - y1) and clip(dy, y2 - a.y)
end

local seg_dist -- defined below (shared with the stand-off math)

local function seg_box_dist(a, b, x1, y1, x2, y2)
  if seg_hits_box(a, b, x1, y1, x2, y2) then return 0 end
  local d = math.min(point_box_dist(a, x1, y1, x2, y2), point_box_dist(b, x1, y1, x2, y2))
  for _, q in ipairs({ { x = x1, y = y1 }, { x = x2, y = y1 }, { x = x1, y = y2 }, { x = x2, y = y2 } }) do
    local s = seg_dist(q, a, b)
    if s < d then d = s end
  end
  return d
end

-- does a shell flying past collide with it? (projectile hit mask: player, train, trigger_target)
local function shell_collides(e)
  local hit = true
  pcall(function()
    local m = e.prototype.collision_mask
    local l = m and (m.layers or m)
    if l then hit = (l.player or l.train or l.trigger_target) and true or false end
  end)
  return hit
end

-- own entities with health in the rectangle (not the vehicle, not its driver)
local function own_in(c, car, x1, y1, x2, y2)
  local out = {}
  for _, e in ipairs(c.surface.find_entities_filtered({
    area = { { x1, y1 }, { x2, y2 } }, force = c.force,
  })) do
    if e.valid and e ~= car and e ~= c then
      local hp = false
      pcall(function() hp = e.is_entity_with_health end)
      if hp then out[#out + 1] = e end
    end
  end
  return out
end

local function named(e)
  return string.format("%s at (%.0f, %.0f)", e.name, e.position.x, e.position.y)
end

-- Why firing `gun` from `from` (default: where the vehicle is) at the point
-- `target` would hit an own entity, or nil when it is safe.
function M.fire_hazard(c, car, gun, target, from)
  from = from or car.position
  local prof = M.ammo_profile(gun.ammo_name)
  if prof.unclassified then
    return string.format("%s can't be classified (no ammo data) — holding fire", gun.ammo_name or "the ammo")
  end
  local blast = prof.splash > 0 and (prof.splash + SPLASH_MARGIN) or 0
  if blast > 0 then
    for _, e in ipairs(own_in(c, car, target.x - blast - 2, target.y - blast - 2, target.x + blast + 2, target.y + blast + 2)) do
      if point_box_dist(target, box_of(e)) < blast then
        return named(e) .. " in the blast radius"
      end
    end
  end
  if prof.projectile then
    local half = math.max(PATH_HALF, blast)
    local m = half + 2
    for _, e in ipairs(own_in(c, car, math.min(from.x, target.x) - m, math.min(from.y, target.y) - m,
      math.max(from.x, target.x) + m, math.max(from.y, target.y) + m)) do
      if (blast > 0 or shell_collides(e)) and seg_box_dist(from, target, box_of(e)) < half then
        return named(e) .. " in the line of fire"
      end
    end
  end
  return nil
end

-- the blast at the target alone (independent of where we shoot from)
local function blast_hazard(c, car, gun, target)
  local prof = M.ammo_profile(gun.ammo_name)
  if prof.splash <= 0 and not prof.unclassified then return nil end
  return M.fire_hazard(c, car, { ammo_name = gun.ammo_name, name = gun.name }, target, target)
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

-- Guns worth trying on `target_type`, best first: the requested kind only,
-- else (auto) choose_gun's pick followed by the other loaded guns.
function M.candidate_guns(guns, want, target_type)
  if want and want ~= "auto" then
    local g = gun_of_kind(guns, want)
    return g and { g } or {}
  end
  local list = {}
  local first = M.choose_gun(guns, "auto", target_type)
  if first then list[1] = first end
  local order = (target_type == "unit") and { "machine-gun", "cannon", "flamethrower" }
    or { "cannon", "machine-gun", "flamethrower" }
  for _, kind in ipairs(order) do
    local g = gun_of_kind(guns, kind)
    if g and not (first and g.index == first.index) then list[#list + 1] = g end
  end
  return list
end

-- The gun to fire at `target` from where the vehicle is now: in range and
-- no own entity in harm's way; `preferred` (a gun name) first. A clear
-- verdict is never reused: every shot is checked against the entities
-- standing now (one placed next to the target stops the very next shot).
-- Only "hold fire" verdicts are cached in `cache` (task state) for
-- HAZARD_TICKS or until anything moves — erring on the safe side.
-- Returns gun, hazard text (why the preferred gun holds fire).
local function safe_gun(c, car, guns, want, target, preferred, cache, margin)
  local list = M.candidate_guns(guns, want, target.type)
  if preferred then
    for i, g in ipairs(list) do
      if g.name == preferred and i > 1 then table.remove(list, i) table.insert(list, 1, g) break end
    end
  end
  local tp, cp = target.position, car.position
  local d = dist(tp, cp)
  local first_hz = nil
  cache.hz = cache.hz or {}
  for _, g in ipairs(list) do
    if d <= g.range - (margin or 0) then
      local key = string.format("%s|%s|%.1f,%.1f|%.0f,%.0f", g.name, g.ammo_name or "", tp.x, tp.y, cp.x, cp.y)
      local v = cache.hz[g.name]
      local hz
      if v and v.key == key and game.tick < v.until_tick then
        hz = v.hz
      else
        hz = M.fire_hazard(c, car, g, tp)
        cache.hz[g.name] = hz and { key = key, until_tick = game.tick + HAZARD_TICKS, hz = hz } or nil
      end
      if not hz then return g, first_hz end
      first_hz = first_hz or hz
    end
  end
  return nil, first_hz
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
function seg_dist(p, a, b)
  local vx, vy = b.x - a.x, b.y - a.y
  local l2 = vx * vx + vy * vy
  local t = 0
  if l2 > 0 then t = math.max(0, math.min(1, ((p.x - a.x) * vx + (p.y - a.y) * vy) / l2)) end
  return dist(p, { x = a.x + t * vx, y = a.y + t * vy })
end

-- A stand-off point `standoff` tiles from the target, outside every worm's
-- range, reachable on a straight line outside them; nil when none.
-- `ok_fn(p)`, when given, must also accept the point (a clear line of fire).
function M.standoff(from, target_pos, standoff, worms, target_entity, ok_fn)
  local base = atan2(from.y - target_pos.y, from.x - target_pos.x)
  for _, deg in ipairs({ 0, 25, -25, 50, -50, 75, -75, 100, -100, 130, -130, 155, -155, 180 }) do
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
    if ok and ok_fn and not ok_fn(p) then ok = false end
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

local function by_distance(list, pos)
  table.sort(list, function(a, b) return dist(a.position, pos) < dist(b.position, pos) end)
  return list
end

-- shoot the nearest unit a loaded gun can safely hit from here; true when firing
local function fire_at_units(c, car, f, guns)
  local units = {}
  for _, e in ipairs(visible_enemies(c, car.position, 32)) do
    if e.type == "unit" then units[#units + 1] = e end
  end
  for _, e in ipairs(by_distance(units, car.position)) do
    local g = safe_gun(c, car, guns, f.want, e, nil, f, 0.5)
    if g then shoot(c, car, g, e, f) return true end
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

local function skip(f, e, why, note)
  f.skipped[key_of(e)] = { name = e.name, x = e.position.x, y = e.position.y, why = why, note = note }
end

-- the stand-off distance for gun `g`; a target out of sight (`hidden`) is
-- approached no farther than the view radius, so it comes into view there
local function standoff_range(g, f, e, hidden)
  local r = (hidden and math.min(g.range, vision.view_radius()) or g.range) - RANGE_MARGIN
  return r - ((f.shrink or {})[key_of(e)] or 0)
end

-- may the vehicle drive to `p`? Known ground, or unexplored ground within
-- one exploration step (the rule walk and drive goals follow)
local function goal_allowed(c, car, p)
  if vision.is_known(c.surface, c.force, p) then return true end
  return dist(p, car.position) <= vision.explore_radius()
end

-- A gun and a stand-off point for the building `e`: no own entity in the
-- blast around it, outside the worms, a clear line of fire, a point the
-- vehicle may drive to (a building can be seen from afar: radar, other
-- characters). Returns gun, point — or nil, why, note.
local function plan_static(c, car, f, guns, e, worms, hidden)
  local pos = car.position
  local why, note = nil, nil
  for _, g in ipairs(M.candidate_guns(guns, f.want, e.type)) do
    local hz = blast_hazard(c, car, g, e.position)
    if hz then
      why, note = why or "own", note or hz
    else
      local standoff = standoff_range(g, f, e, hidden)
      local fire_blocked = false
      local p = M.standoff(pos, e.position, standoff, worms, e, function(q)
        if not goal_allowed(c, car, q) then return false end
        local h = M.fire_hazard(c, car, g, e.position, q)
        if h then
          fire_blocked = true
          if not note then note = h end
        end
        return h == nil
      end)
      if p then return g, p end
      if not M.standoff(pos, e.position, standoff, worms, e) then
        why = why or "worms"
      elseif fire_blocked then
        why = why or "own" -- worm-safe points exist, but own entities stand in every line of fire
      else
        why = why or "unexplored" -- the worm-safe points lie on unexplored ground out of reach
      end
    end
  end
  return nil, why or "worms", note
end

-- A stand-off point for the unit `e` and gun `g`: outside the worms, the
-- line of fire clear of own entities, a point the vehicle may drive to (a
-- unit can be seen from afar: radar, other characters). Returns point — or
-- nil, why ("worms", "own", "unexplored"), hazard text.
local function plan_unit(c, car, f, g, e, worms)
  local note, fire_blocked = nil, false
  local standoff = standoff_range(g, f, e)
  local p = M.standoff(car.position, e.position, standoff, worms, nil, function(q)
    if not goal_allowed(c, car, q) then return false end
    local h = M.fire_hazard(c, car, g, e.position, q)
    if h then
      fire_blocked = true
      if not note then note = h end
    end
    return h == nil
  end)
  if p then return p end
  if not M.standoff(car.position, e.position, standoff, worms, nil) then return nil, "worms", note end
  return nil, fire_blocked and "own" or "unexplored", note
end

local function pick(task, c, car, f, guns)
  local enemies = visible_enemies(c, f.anchor, task.radius)
  local worms = known_worms(c, f.anchor, task.radius + 60)
  f.worms = worms
  -- plan on fresh verdicts: a "hold fire" cached between scans must not turn
  -- into a lasting skip once the own entity in the way is gone
  f.hz = nil
  local pos = car.position
  -- 1) units a loaded gun can safely hit from here: shoot where they are
  -- (the same range limit as the shot itself, so no unit falls between
  -- "in range" here and "out of range" there)
  local units = {}
  for _, e in ipairs(enemies) do
    if e.type == "unit" and not f.skipped[key_of(e)] then units[#units + 1] = e end
  end
  by_distance(units, pos)
  local ug = M.choose_gun(guns, f.want, "unit") -- the gun meant for units
  local unsafe = {} -- in range, but the shot from here is not safe: why
  for _, e in ipairs(units) do
    local g, hz = nil, nil
    if ug then g, hz = safe_gun(c, car, guns, f.want, e, ug.name, f, 0) end
    if g and g.index == ug.index then
      if f.waits then f.waits[key_of(e)] = nil end -- came into range: a later wait starts afresh
      return e, nil, g
    end
    if hz then unsafe[key_of(e)] = hz end
  end
  -- 2) buildings, nearest first, from a safe stand-off point
  local statics, seen = {}, {}
  for _, e in ipairs(enemies) do
    seen[key_of(e)] = true
    if e.type ~= "unit" and not f.skipped[key_of(e)] then statics[#statics + 1] = e end
  end
  by_distance(statics, pos)
  for _, e in ipairs(statics) do
    local g, p, note = plan_static(c, car, f, guns, e, worms)
    if g then return e, p, g end
    skip(f, e, p, note)
  end
  -- 3) buildings on the map but out of sight: approach their stand-off point
  local hidden = {}
  for _, e in ipairs(vision.filter_known(c.surface.find_entities_filtered({
    type = { "unit-spawner", "turret" }, force = game.forces.enemy, position = f.anchor, radius = task.radius,
  }), c.surface, c.force)) do
    if e.valid and not seen[key_of(e)] and not f.skipped[key_of(e)] then hidden[#hidden + 1] = e end
  end
  by_distance(hidden, pos)
  for _, e in ipairs(hidden) do
    local g, p, note = plan_static(c, car, f, guns, e, worms, true)
    if g and dist(p, pos) <= ARRIVE + 0.5 then
      skip(f, e, "sight") -- at its stand-off point and still not in view
    elseif g then
      return e, p, g
    else
      skip(f, e, p, note)
    end
  end
  -- 4) units out of range or out of a safe shot: close in to a stand-off
  -- point for the gun meant for them (outside the worms, a clear line of
  -- fire, a permitted goal; idle units never come by themselves). Left and
  -- named: own entities in every line of fire, the points on unexplored
  -- ground out of reach, or an unsafe shot from here with no worm-safe
  -- point elsewhere (holding fire for good would block the job queue).
  -- Else (out of range with worms all around, or no loaded gun for them)
  -- wait for them where we are, at most UNIT_WAIT_TICKS each, then leave
  -- them named: never a target without a goal and without an end.
  local waiting = nil
  f.waits = f.waits or {}
  local function wait_for(e)
    local k = key_of(e)
    f.waits[k] = f.waits[k] or game.tick
    if game.tick - f.waits[k] >= UNIT_WAIT_TICKS then
      skip(f, e, "waited")
    else
      waiting = waiting or e
    end
  end
  for _, e in ipairs(units) do
    if ug then
      local p, why, note = plan_unit(c, car, f, ug, e, worms)
      if p then return e, p, ug end
      local hz = unsafe[key_of(e)]
      if why == "own" or why == "unexplored" then
        skip(f, e, why, note)
      elseif hz then
        skip(f, e, "own", hz)
      else
        wait_for(e)
      end
    else
      wait_for(e)
    end
  end
  return waiting, nil
end

local SKIP_TEXT = {
  worms = "no stand-off point outside the worms' range",
  own = "own entities in harm's way (blast radius or line of fire)",
  sight = "still out of sight from the stand-off point",
  unreachable = "no way to their stand-off point",
  unexplored = "stand-off point on unexplored ground out of reach — explore toward it first",
  range = "not in range from the stand-off point",
  waited = "out of range, no worm-safe way closer or no loaded gun for them — waited 10 s",
}

local function skipped_text(f)
  local groups, order = {}, { "own", "worms", "sight", "unexplored", "unreachable", "range", "waited" }
  for _, s in pairs(f.skipped) do
    local w = SKIP_TEXT[s.why] and s.why or "worms"
    groups[w] = groups[w] or { n = 0, parts = {} }
    local gr = groups[w]
    gr.n = gr.n + 1
    if #gr.parts < 6 then
      gr.parts[#gr.parts + 1] = string.format("%s (%.0f, %.0f)%s", s.name, s.x, s.y, s.note and (": " .. s.note) or "")
    end
  end
  local out = {}
  for _, w in ipairs(order) do
    local gr = groups[w]
    if gr then
      out[#out + 1] = string.format("%d target(s) left: %s — %s", gr.n, SKIP_TEXT[w], table.concat(gr.parts, ", "))
    end
  end
  if #out == 0 then return nil end
  return table.concat(out, "; ")
end

-- the area around the anchor lies beyond view: say so instead of "cleared"
local function sight_text(c, car, f)
  local view = vision.view_radius()
  local d = dist(car.position, f.anchor)
  if d <= view then return nil end
  return string.format("(%.0f, %.0f) is out of sight (%.0f tiles away, I see %d) — drive closer (outside worm range) and fight again",
    f.anchor.x, f.anchor.y, d, view)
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
    local t, goal, g = pick(task, c, car, f, guns)
    if t ~= target then f.drv = nil end
    target, f.target, f.goal, f.tgun = t, t, goal, g and g.name or nil
    if not target then
      stop_shooting(c)
      drive.brake(c)
      local left = skipped_text(f)
      local unseen = sight_text(c, car, f)
      if f.kills == 0 and not left and unseen then
        return { status = "done", detail = string.format("no enemies in sight from the %s — %s", car.name, unseen) }
      end
      return { status = "done", detail = string.format("%s from the %s — %s%s%s",
        (left or unseen) and "fight over" or "area cleared", car.name,
        kills_phrase(f.kills), left and ("; " .. left) or "", unseen and ("; " .. unseen) or "") }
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

  local in_view = vision.is_visible(c.surface, c.force, target.position)
  local gun = nil
  if in_view then gun = safe_gun(c, car, guns, f.want, target, f.tgun, f, 0) end
  if gun then
    shoot(c, car, gun, target, f)
  else
    stop_shooting(c)
  end
  if f.goal then
    f.drv = f.drv or {}
    local r = drive.steer(c, car, f.goal, ARRIVE, f.drv)
    if r == "arrived" and not in_view then
      -- at the stand-off point and the target is still out of sight
      skip(f, target, "sight")
      f.target, f.goal, f.drv, f.next_scan = nil, nil, nil, 0
    elseif r == "arrived" and not gun then
      -- parked just outside the weapon's range: move the stand-off 1 tile in
      -- (the worm check in standoff() still applies) and pick again
      f.shrink = f.shrink or {}
      local k = key_of(target)
      f.shrink[k] = (f.shrink[k] or 0) + 1
      f.goal, f.drv, f.next_scan = nil, nil, 0
      if f.shrink[k] > 6 then
        f.hz = nil -- a lasting skip is decided on a fresh verdict
        local g2, hz = safe_gun(c, car, guns, f.want, target, f.tgun, f, 0)
        if g2 then
          -- the cached hold was stale: the shot is safe, keep the target
          shoot(c, car, g2, target, f)
          f.tgun = g2.name
        else
          if hz then skip(f, target, "own", hz) else skip(f, target, "range") end
          f.target = nil
        end
      end
    elseif type(r) == "table" then
      -- can't get there: leave this target
      skip(f, target, "unreachable", r.detail)
      f.target, f.goal, f.drv = nil, nil, nil
    end
  else
    drive.brake(c)
  end
  return nil
end

-- ------------------------------------------------------- defend_area

-- One tick of guarding from a parked vehicle: shoot the nearest visible
-- enemy a gun can safely hit from here, never drive. Returns "no_ammo";
-- "held", why — enemies in range, but own entities in harm's way of every
-- shot (kept until the next scan); else nil.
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
      def.vheld = nil
      def.hz = nil -- scan on fresh verdicts (a stale hold would be reported)
      local reach = max_range(guns)
      local near = {}
      for _, e in ipairs(visible_enemies(c, def.anchor, task.radius + 8)) do
        if dist(e.position, car.position) <= reach - 0.5 then near[#near + 1] = e end
      end
      for _, e in ipairs(by_distance(near, car.position)) do
        local g, hz = safe_gun(c, car, guns, task.vehicle_weapon or "auto", e, nil, def, 0.5)
        if g then t = e break end
        if hz and not def.vheld then def.vheld = string.format("holding fire on %s: %s", named(e), hz) end
      end
      if t then def.vheld = nil end
    end
    def.vtarget = t
  end
  if not t then
    stop_shooting(c)
    if def.vheld then return "held", def.vheld end
    return nil
  end
  local gun = safe_gun(c, car, guns, task.vehicle_weapon or "auto", t, nil, def, 0.5)
  if gun then
    shoot(c, car, gun, t)
    def.vengaged = true
  else
    -- dropped, not killed: pick again at once
    stop_shooting(c)
    def.vtarget, def.vengaged, def.next_vscan = nil, false, 0
  end
  return nil
end

M.health_frac = health_frac
return M
