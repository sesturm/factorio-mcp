-- Shared repair mechanics (repair job, defend_area, service_vehicle): heal
-- one target per tick with a repair pack from the character's main
-- inventory, as a player holding a pack on it does.
--
-- Numbers come from the repair pack's prototype: a pack's durability is used
-- up at DURABILITY_PER_TICK, and each point of durability restores the
-- pack's `speed` HP times the target's repair_speed_modifier (base game 2.x:
-- durability 300, speed 2 -> 600 HP per pack at 2 HP per tick = 120 HP/s;
-- walls have modifier 2: 1200 HP per pack at 4 HP per tick). The durability
-- is drained from the pack stack itself, so a started pack stays in the
-- inventory with what it has left, as for a player.
--
-- When the pack's speed can't be read, the old fixed numbers apply
-- (FALLBACK_HEAL_PER_TICK, FALLBACK_HP_PER_PACK), which restore less per
-- pack: never more HP than the pack is known to give. A target whose
-- repair_speed_modifier is 0 or can't be read is not repaired at all.
local M = {}

M.PACK = "repair-pack"
M.DURABILITY_PER_TICK = 1
M.FALLBACK_HEAL_PER_TICK = 3
M.FALLBACK_HP_PER_PACK = 150

-- Entities a repair never applies to (no health of their own, or not
-- repairable by a player).
M.SKIP_TYPES = {
  character = true, ["character-corpse"] = true, corpse = true, ["entity-ghost"] = true, ["tile-ghost"] = true,
  ["item-entity"] = true, resource = true, tree = true, ["item-request-proxy"] = true, ["deconstructible-tile-proxy"] = true,
}
local SKIP_TYPES = M.SKIP_TYPES

local function positive(v)
  return type(v) == "number" and v > 0 and v or nil
end

-- The pack prototype's durability and speed (nil when unreadable).
local function pack_proto_numbers()
  local proto = nil
  pcall(function() proto = prototypes.item[M.PACK] end)
  if not proto then return nil, nil end
  local durability = nil
  -- 2.x: get_durability(quality?); older API: the durability field
  local ok = pcall(function() durability = positive(proto.get_durability()) end)
  if not ok or not durability then
    pcall(function() durability = positive(proto.durability) end)
  end
  local speed = nil
  pcall(function() speed = positive(proto.speed) end)
  return durability, speed
end

-- health, max_health of e, or nil when unreadable.
function M.health_of(e)
  local hp, max = nil, nil
  local ok = pcall(function() hp, max = e.health, e.max_health end)
  if not ok or type(hp) ~= "number" or type(max) ~= "number" or max <= 0 then return nil, nil end
  return hp, max
end

-- Full health? The game stores health as a float32, so a value a hair
-- below max (399.99997 of 400) counts as full.
M.FULL_EPSILON = 0.01
function M.is_full(hp, max)
  return hp >= max - M.FULL_EPSILON
end

-- The target prototype's repair_speed_modifier: a positive number, or nil,
-- the reason and true when the reason is unknown data. 0 (or less) repairs
-- nothing; unreadable is unknown. Every entity with health in base and
-- Space Age 2.1 has a positive one (1; walls 2).
local function speed_modifier(e)
  local m = nil
  local ok = pcall(function() m = e.prototype.repair_speed_modifier end)
  if not ok or type(m) ~= "number" then return nil, "its repair speed can't be read", true end
  if m <= 0 then return nil, "its repair speed is 0" end
  return m
end

-- Can a player of `force` repair e at all (ignoring its health)? Returns
-- true, or false, the reason and whether the reason is unknown data (an
-- unreadable prototype, health or repair speed: the caller must report it,
-- never treat it as "not damaged"). Known exclusions (skipped types, another
-- force, not-repairable, no health at all, repair speed 0) have no third value.
function M.can_repair(e, force)
  if not (e and e.valid) then return false, "it is gone" end
  if SKIP_TYPES[e.type] then return false, "a " .. tostring(e.type) .. " can't be repaired" end
  if force and e.force ~= force then return false, "it isn't ours" end
  local flagged = nil
  local ok = pcall(function() flagged = e.prototype.has_flag("not-repairable") end)
  if not ok or flagged == nil then return false, "its prototype can't be read", true end
  if flagged then return false, "it is not repairable" end
  local okh, max = pcall(function() return e.max_health end)
  -- max_health is 0 for entities without health (projectiles, beams...)
  if okh and max == 0 then return false, "it has no health" end
  if not M.health_of(e) then return false, "its health can't be read", true end
  local m, why, unknown = speed_modifier(e)
  if not m then return false, why, unknown end
  return true
end

-- Damaged and repairable by `force`? Second value: why not, when that is
-- unknown data (see can_repair); nil for known exclusions and full health.
-- Health is read first: an entity at full health is not damaged whatever
-- else can't be read; only one below max (or whose health can't be read)
-- is judged for repairability.
function M.is_damaged(e, force)
  local hp, max = M.health_of(e)
  if hp and M.is_full(hp, max) then return false end
  local ok, why, unknown = M.can_repair(e, force)
  if not ok then return false, unknown and why or nil end
  return true
end

-- Is e on the character's surface? Unreadable counts as no.
function M.same_surface(c, e)
  local same = nil
  pcall(function() same = e.surface.index == c.surface.index end)
  return same == true
end

-- The repair pack's durability (for "packs used" reports).
function M.pack_durability()
  local durability = pack_proto_numbers()
  return durability or M.FALLBACK_HP_PER_PACK
end

-- Repair numbers for target e: hp_per_durability, heal_per_tick,
-- pack_durability (for "packs used" reports) and source ("prototype" or
-- "fallback"); nil and the reason when e's repair speed modifier is 0 or
-- can't be read (fail safe: no guessed speed), plus true when unreadable.
function M.numbers(e)
  local modifier, why, unknown = speed_modifier(e)
  if not modifier then return nil, why, unknown end
  local durability, speed = pack_proto_numbers()
  local pack_durability = durability or M.FALLBACK_HP_PER_PACK
  if speed then
    local hpd = speed * modifier
    return { hp_per_durability = hpd, heal_per_tick = hpd * M.DURABILITY_PER_TICK,
      pack_durability = pack_durability, source = "prototype" }
  end
  return { hp_per_durability = M.FALLBACK_HP_PER_PACK / pack_durability, heal_per_tick = M.FALLBACK_HEAL_PER_TICK,
    pack_durability = pack_durability, source = "fallback" }
end

-- The first repair-pack stack in the character's main inventory (any
-- quality), or nil.
function M.pack_stack(c)
  local inv = nil
  pcall(function() inv = c.get_main_inventory() end)
  if not inv then return nil end
  for i = 1, #inv do
    local st = inv[i]
    if st and st.valid_for_read and st.name == M.PACK then return st end
  end
  return nil
end

-- Repair packs carried in the main inventory (all qualities).
function M.pack_count(c)
  local inv = nil
  pcall(function() inv = c.get_main_inventory() end)
  if not inv then return 0 end
  local n = 0
  for i = 1, #inv do
    local st = inv[i]
    if st and st.valid_for_read and st.name == M.PACK then n = n + st.count end
  end
  return n
end

-- One tick of repair on e (the caller has already brought the character
-- within reach). Checks e right now (rule: check at the moment of action).
-- Returns healed HP and durability used, or nil and a reason:
--   "full"       e is at full health
--   "no_packs"   no repair pack in the main inventory
--   "cant"       e can't be repaired (third value: why; fourth: true when
--                the reason is unknown data, see can_repair)
--   "unreadable" the pack's durability can't be read or drained
function M.heal_tick(c, e, force, numbers)
  local ok, why, unknown = M.can_repair(e, force)
  if not ok then return nil, "cant", why, unknown end
  if not M.same_surface(c, e) then return nil, "cant", "it is on another surface" end
  local hp, max = M.health_of(e)
  if M.is_full(hp, max) then return nil, "full" end
  local st = M.pack_stack(c)
  if not st then return nil, "no_packs" end
  local left = nil
  pcall(function() left = st.durability end)
  if type(left) ~= "number" or left <= 0 then return nil, "unreadable" end
  local n, nwhy, nunknown = numbers, nil, nil
  if not n then n, nwhy, nunknown = M.numbers(e) end
  if not n then return nil, "cant", nwhy, nunknown end
  local heal = math.min(n.heal_per_tick, max - hp, left * n.hp_per_durability)
  local used = heal / n.hp_per_durability
  -- drain first: a pack that can't be drained heals nothing
  if not pcall(function() st.drain_durability(used) end) then return nil, "unreadable" end
  e.health = math.min(max, hp + heal)
  return heal, used
end

-- "1.5 repair packs" from durability used.
function M.packs_text(used, pack_durability)
  local packs = used / (pack_durability or M.FALLBACK_HP_PER_PACK)
  -- a little durability used is not "0 packs"
  if packs > 0 and packs < 0.05 then return "less than 0.1 repair packs" end
  local s = string.format("%.1f", packs):gsub("%.0$", "")
  return s .. " repair pack" .. (s == "1" and "" or "s")
end

return M
