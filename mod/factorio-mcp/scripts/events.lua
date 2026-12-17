-- Event log: things that happen while nobody asked (job finished/failed, a
-- character attacked or killed, our buildings damaged or destroyed, research
-- finished, duty supply warnings). A ring buffer read with cursors
-- (since_id) — reads never consume, so any number of MCP instances can
-- follow it. Each instance only sees events for its own character plus
-- force-wide ones (no companion field).
local companion = require("scripts.companion")
local vision = require("scripts.vision")
local hazards = require("scripts.hazards")

local M = {}

local MAX_EVENTS = 100
local ATTACK_THROTTLE_TICKS = 300 -- at most one "attacked" event per character per 5s, naming every cause
local COMBAT_WINDOW_TICKS = 300 -- 5s aggregation window for force-entity damage
local COMBAT_LISTED = 5 -- entities named per "under attack" event
local COMBAT_KINDS = { attacked = true, died = true, under_attack = true, destroyed = true }

-- Lazy init guard: handlers can fire before a version-bump migration runs.
local function buffer()
  storage.events = storage.events or { list = {}, next_id = 1 }
  return storage.events
end

function M.push(kind, text, extra)
  local ev = buffer()
  local e = { id = ev.next_id, tick = game.tick, kind = kind, text = text }
  if extra then
    for k, v in pairs(extra) do e[k] = v end
  end
  ev.next_id = ev.next_id + 1
  ev.list[#ev.list + 1] = e
  if #ev.list > MAX_EVENTS then
    table.remove(ev.list, 1)
  end
end

function M.get(params)
  local me = companion.context()
  storage.cursors = storage.cursors or {}
  local cur = storage.cursors[me]
  local since = tonumber(params.since_id) or (cur and cur.events) or 0
  local ev = buffer()
  local out = {}
  for _, e in ipairs(ev.list) do
    if e.id > since and (e.companion == nil or e.companion == me) then
      out[#out + 1] = e
    end
  end
  local last = ev.next_id - 1
  if cur then cur.events = math.max(cur.events or 0, last) end
  return { events = out, last_id = last }
end

local function companion_name_of(entity)
  return companion.name_of(entity)
end

-- Force-entity combat events, aggregated so an attack wave can't flood the
-- ring: damage lands in a 5s window buffer, flushed as ONE force-wide
-- "under_attack" event (worst entity first); deaths push immediately.
-- Wired with a force filter ("player") in control.lua; characters are
-- handled first inside each handler.
local function on_our_force(entity)
  local ok, f = pcall(function() return entity.force end)
  return ok and f ~= nil and f == game.forces.player
end

function M.flush_combat()
  M.flush_attacks()
  local ev = buffer()
  local cb = ev.combat
  if not cb or not cb.window_tick then return end
  if game.tick - cb.window_tick < COMBAT_WINDOW_TICKS then return end
  local list = {}
  for _, en in pairs(cb.entries) do list[#list + 1] = en end
  ev.combat = { entries = {} }
  if #list == 0 then return end
  table.sort(list, function(a, b) return a.pct < b.pct end)
  local parts = {}
  for i = 1, math.min(#list, COMBAT_LISTED) do
    local en = list[i]
    parts[#parts + 1] = string.format("%s at (%.1f, %.1f) %d/%d", en.name, en.x, en.y, en.hp, en.max_hp)
  end
  if #list > COMBAT_LISTED then
    parts[#parts + 1] = string.format("+%d more", #list - COMBAT_LISTED)
  end
  M.push("under_attack", string.format(
    "UNDER ATTACK: %d of our entities damaged in the last %ds, worst first: %s",
    #list, COMBAT_WINDOW_TICKS / 60, table.concat(parts, ", ")))
end

local function record_combat_damage(entity)
  local ev = buffer()
  ev.combat = ev.combat or { entries = {} }
  if not ev.combat.window_tick then ev.combat.window_tick = game.tick end
  local hp = math.floor((entity.health or 0) + 0.5)
  local max_hp = math.floor((entity.max_health or 1) + 0.5)
  ev.combat.entries[entity.unit_number or (#ev.combat.entries + 1)] = {
    name = entity.name,
    x = entity.position.x,
    y = entity.position.y,
    hp = hp,
    max_hp = max_hp,
    pct = math.floor((entity.health or 0) / math.max(entity.max_health or 1, 1) * 100 + 0.5),
  }
end

-- What hurt a character, for the "attacked" event (#96): the damage type
-- and where it came from. Ground fire (spitter acid, flames) is named as the
-- ground; an attacker is named only while the force can see it (fog of war);
-- anything unreadable is "unknown", never "no danger" (rule A.2). Returns the
-- damage type text, the cause text, the throttle key and whether it was the
-- ground.
local function readable(e)
  local ok, v = pcall(function() return e ~= nil and e.valid end)
  return ok and v == true
end

local function fire_label(e)
  local ok, t, n = pcall(function() return e.type, e.name end)
  if ok and t == "fire" then return hazards.label(n) end
  return nil
end

local function record_fire_hit(entity, event)
  for _, k in ipairs({ "source", "cause" }) do
    local e = event[k]
    if readable(e) and fire_label(e) then
      local ok, name = pcall(function() return e.name end)
      pcall(hazards.record_hit, entity, ok and name or "fire")
      return
    end
  end
end

local function describe_damage(entity, event)
  local kind
  pcall(function() kind = event.damage_type and event.damage_type.name end)
  if type(kind) ~= "string" then kind = nil end
  local source, cause = event.source, event.cause
  -- both looked at in turn (a list literal would stop at a nil source)
  local function ground(e)
    if not readable(e) then return nil end
    return fire_label(e)
  end
  local label = ground(source) or ground(cause)
  if label then return kind, "the ground (" .. label .. ")", "ground:" .. label, true end
  local function attacker(e)
    if not readable(e) then return nil end
    local ok, seen = pcall(vision.filter_perceivable, { e }, entity.surface, entity.force)
    if not ok or type(seen) ~= "table" then return "unknown" end -- the check itself failed
    if seen[1] ~= nil then return tostring(e.name) end
    return "unseen"
  end
  local who = attacker(cause) or attacker(source)
  if who == "unseen" then return kind, "something out of sight", "unseen", false end
  if who == "unknown" then return kind, nil, "unknown", false end
  if who then return kind, who, "by:" .. who, false end
  -- nothing named at all: acid or fire damage while standing in a fire is
  -- that fire
  if kind == "acid" or kind == "fire" then
    local f = hazards.standing_in(entity)
    if f then
      local label = hazards.label(f.name)
      return kind, "the ground (" .. label .. ")", "ground:" .. label, true
    end
  end
  return kind, nil, "unknown", false
end

-- "attacked" events: at most one per character per ATTACK_THROTTLE_TICKS,
-- naming every cause seen in that window (a melee hit must not hide the acid
-- the character stands in, and many causes must not flood the buffer).
-- The window state lives under its own key (attack_window): 0.4.x keeps one
-- tick per character in last_attack_tick_by and is left alone.
local function attack_text(name, causes, health)
  if #causes == 1 then
    local k = causes[1]
    if k.ground then
      return string.format("%s is taking %s damage from %s: %s", name, k.kind, k.from, health)
    end
    return string.format("%s is being attacked: %s damage from %s: %s", name, k.kind, k.from, health)
  end
  local parts = {}
  for _, k in ipairs(causes) do parts[#parts + 1] = k.kind .. " damage from " .. k.from end
  return string.format("%s is being attacked: %s: %s", name, table.concat(parts, "; "), health)
end

-- causes reported late (their window's notice had been read): the tick and
-- health are those of the first of them, and the text says so
local function late_text(name, causes)
  local parts = {}
  for _, k in ipairs(causes) do parts[#parts + 1] = k.kind .. " damage from " .. k.from end
  return string.format("%s was attacked at tick %d (reported late, the notice of that window was already read): "
    .. "%s; at that hit: %s", name, causes[1].tick or game.tick, table.concat(parts, "; "), causes[1].health or "")
end

local function windows()
  local ev = buffer()
  if type(ev.attack_window) ~= "table" then ev.attack_window = {} end
  return ev.attack_window
end

local function push_attack(name, causes, health, now, late)
  local extra = { companion = name, damage_type = causes[1].kind, cause = causes[1].from, causes = {} }
  for _, k in ipairs(causes) do extra.causes[#extra.causes + 1] = { damage_type = k.kind, cause = k.from } end
  if late then extra.hit_tick = causes[1].tick end
  M.push("attacked", late and late_text(name, causes) or attack_text(name, causes, health), extra)
  local keys = {}
  for _, k in ipairs(causes) do keys[k.key] = true end
  windows()[name] = { id = buffer().next_id - 1, tick = now, keys = keys, causes = causes, pending = {},
    health = health }
end

-- the open event, while nobody has read it yet (then a new cause joins it)
local function unread_event(name, w)
  local cur = storage.cursors and storage.cursors[name]
  if cur and (cur.events or 0) >= w.id then return nil end
  for i = #buffer().list, 1, -1 do
    local e = buffer().list[i]
    if e.id == w.id then return e end
    if e.id < w.id then break end
  end
  return nil
end

local function note_attack(name, cause, health, now)
  local w = windows()[name]
  if type(w) ~= "table" or now - (w.tick or 0) >= ATTACK_THROTTLE_TICKS then
    local causes = {}
    for _, k in ipairs(type(w) == "table" and w.pending or {}) do causes[#causes + 1] = k end
    local seen = {}
    for _, k in ipairs(causes) do seen[k.key] = true end
    if not seen[cause.key] then causes[#causes + 1] = cause end
    push_attack(name, causes, health, now)
    return
  end
  local e = unread_event(name, w)
  if e and e.hit_tick then
    -- an unread late notice tells of an earlier hit: it stays as it is, and
    -- this hit gets its own current notice
    push_attack(name, { cause }, health, now)
    return
  end
  if w.keys[cause.key] then return end
  w.keys[cause.key] = true
  w.health = health
  if e then
    w.causes[#w.causes + 1] = cause
    e.text = attack_text(name, w.causes, health)
    e.causes = e.causes or {}
    e.causes[#e.causes + 1] = { damage_type = cause.kind, cause = cause.from }
  else
    -- already read: the next window's event names it, with this hit's tick
    -- and health
    cause.tick, cause.health = now, health
    w.pending[#w.pending + 1] = cause
  end
end

-- causes seen after their window's event was read: one event when the window ends
function M.flush_attacks()
  local now = game.tick
  for name, w in pairs(windows()) do
    if type(w) ~= "table" then
      windows()[name] = nil
    elseif now - (w.tick or 0) >= ATTACK_THROTTLE_TICKS then
      if w.pending and #w.pending > 0 then
        push_attack(name, w.pending, w.health or "", now, true)
      else
        windows()[name] = nil
      end
    end
  end
end

function M.on_entity_damaged(event)
  local entity = event.entity
  if not (entity and entity.valid) then return end
  local name = companion_name_of(entity)
  if name then
    local now = game.tick
    local ev = buffer()
    -- where fire burns, whatever the event says and whether it is throttled
    -- (the step-out guard reads it): a fire as the source or the cause
    record_fire_hit(entity, event)
    local kind, from, key, ground = describe_damage(entity, event)
    local health = string.format("health %d/%s at (%.1f, %.1f).", math.floor(entity.health or 0),
      tostring(math.floor(entity.max_health or 250)), entity.position.x, entity.position.y)
    note_attack(name, { kind = kind or "unknown", from = from or "an unknown cause", ground = ground,
      key = (kind or "?") .. "|" .. key }, health, now)
    return
  end
  if not on_our_force(entity) then return end
  record_combat_damage(entity)
end

function M.on_entity_died(event)
  local entity = event.entity
  if not (entity and entity.valid) then return end
  local name = companion_name_of(entity)
  if name then
    M.push("died", string.format(
      "%s died at (%.1f, %.1f); the inventory stays in the corpse there. respawn creates a new body at the spawn point.",
      name, entity.position.x, entity.position.y), { companion = name })
    return
  end
  if not on_our_force(entity) then return end
  local cause = ""
  if event.cause and event.cause.valid then
    pcall(function() cause = " by " .. event.cause.name end)
  end
  M.push("destroyed", string.format("our %s at (%.1f, %.1f) was destroyed%s",
    entity.name, entity.position.x, entity.position.y, cause))
end

-- Combat-relevant events from the last `ticks` game ticks, oldest first
-- (for battle_report; reading never consumes — get_events stays the feed).
function M.recent(ticks)
  local cutoff = game.tick - (tonumber(ticks) or 0)
  local out = {}
  for _, e in ipairs(buffer().list) do
    if e.tick >= cutoff and COMBAT_KINDS[e.kind] then
      -- a late attack notice shows when the hit was, not when it was sent
      out[#out + 1] = { tick = e.hit_tick or e.tick, kind = e.kind, text = e.text }
    end
  end
  return out
end

function M.on_research_finished(event)
  local tech = event.research
  if not tech then return end
  local queue_len = 0
  pcall(function() queue_len = #tech.force.research_queue end)
  M.push("research_finished", string.format(
    "Research completed: %s. %s", tech.name,
    queue_len > 0 and "The research queue continues." or "The research queue is now empty."))
end

return M
