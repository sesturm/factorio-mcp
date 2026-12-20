-- Event log: things that happen while nobody asked (job finished/failed, a
-- character attacked or killed, our buildings damaged or destroyed, research
-- finished, duty supply warnings). A ring buffer (plus one ring per
-- companion for "attacked", merged by id) read with cursors
-- (since_id) — reads never consume, so any number of MCP instances can
-- follow it. Each instance only sees events for its own character plus
-- force-wide ones (no companion field).
local companion = require("scripts.companion")
local vision = require("scripts.vision")
local hazards = require("scripts.hazards")

local M = {}

local MAX_EVENTS = 100
local MAX_ATTACKED = 30 -- "attacked" events kept per companion, in its own ring
local ATTACK_THROTTLE_TICKS = 300 -- at most one "attacked" event per character and cause per 5s
local COMBAT_WINDOW_TICKS = 300 -- 5s aggregation window for force-entity damage
local COMBAT_LISTED = 5 -- entities named per "under attack" event
local COMBAT_KINDS = { attacked = true, died = true, under_attack = true, destroyed = true }

-- Lazy init guard: handlers can fire before a version-bump migration runs.
local function buffer()
  storage.events = storage.events or { list = {}, next_id = 1 }
  return storage.events
end

-- "attacked" events live in one ring per companion (attacked_by[name],
-- MAX_ATTACKED each), apart from the main ring: a flood of attacks never
-- pushes out a job result or another character's events, and a pile of job
-- results never blocks an attack. M.push_own puts other frequent events of
-- one companion there too (the idle step-out's, #106). A full companion ring
-- drops its oldest attacker event, else its oldest routine event (marked
-- `routine`: a plain idle step-out; refusals and summaries are said once and
-- are not), else its oldest ground attack, else its oldest event; a push
-- always succeeds. Both stores
-- share the id counter; readers merge them by id (M.all). An older mod sees
-- only the main ring.
local function attacked_ring(ev, name)
  if type(ev.attacked_by) ~= "table" then ev.attacked_by = {} end
  local ring = ev.attacked_by[name]
  if type(ring) ~= "table" then
    ring = {}
    ev.attacked_by[name] = ring
  end
  return ring
end

local function push(kind, text, extra, own)
  local ev = buffer()
  local e = { id = ev.next_id, tick = game.tick, kind = kind, text = text }
  if extra then
    for k, v in pairs(extra) do e[k] = v end
  end
  ev.next_id = ev.next_id + 1
  if (kind == "attacked" or own) and e.companion ~= nil then
    local ring = attacked_ring(ev, e.companion)
    while #ring >= MAX_ATTACKED do
      local victim
      for i, x in ipairs(ring) do
        if x.kind == "attacked" and not x.ground then victim = i break end
      end
      if not victim then
        for i, x in ipairs(ring) do
          if x.routine then victim = i break end
        end
      end
      if not victim then
        for i, x in ipairs(ring) do
          if x.kind == "attacked" then victim = i break end
        end
      end
      table.remove(ring, victim or 1)
    end
    ring[#ring + 1] = e
    return
  end
  ev.list[#ev.list + 1] = e
  while #ev.list > MAX_EVENTS do
    table.remove(ev.list, 1)
  end
end

function M.push(kind, text, extra) return push(kind, text, extra, false) end

-- Into the companion's own ring (extra.companion names it), like "attacked":
-- frequent events of one companion never evict the main ring's job results.
function M.push_own(kind, text, extra) return push(kind, text, extra, true) end

-- Every event in both stores, by id (oldest first).
function M.all()
  local ev = buffer()
  local out = {}
  for _, e in ipairs(ev.list) do out[#out + 1] = e end
  if type(ev.attacked_by) == "table" then
    for _, ring in pairs(ev.attacked_by) do
      if type(ring) == "table" then
        for _, e in ipairs(ring) do out[#out + 1] = e end
      end
    end
  end
  table.sort(out, function(a, b) return a.id < b.id end)
  return out
end

function M.get(params)
  local me = companion.context()
  storage.cursors = storage.cursors or {}
  local cur = storage.cursors[me]
  local since = tonumber(params.since_id) or (cur and cur.events) or 0
  local ev = buffer()
  local out = {}
  for _, e in ipairs(M.all()) do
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

-- "attacked" events: throttled per character and per cause (damage type
-- plus cause label): at most one event per cause per ATTACK_THROTTLE_TICKS,
-- so a melee event never hides the acid the character stands in. A new
-- cause gets its own event at once, read or not. Fan-out is bounded: at
-- most MAX_ATTACK_CAUSES attacker causes per character per throttle window;
-- a further new attacker in it is dropped and remembered (distinct causes,
-- not hits), and the character's next attacked event says "+N more causes
-- not reported". Ground causes
-- (acid on the ground, fire) are never capped. Felt fire hits are recorded
-- for the step-out guard either way. The ticks live under their own key
-- (attack_by_cause, keys "g|..." for ground, "a|..." for attackers), the
-- dropped causes as a set of keys under attack_dropped; 0.4.x keeps one tick per character
-- in last_attack_tick_by and is left alone.
local MAX_ATTACK_CAUSES = 4

local function attack_text(name, k, health)
  if k.ground then
    return string.format("%s is taking %s damage from %s: %s", name, k.kind, k.from, health)
  end
  return string.format("%s is being attacked: %s damage from %s: %s", name, k.kind, k.from, health)
end

-- this character's cause ticks, pruned to the current window
local function cause_ticks(name, now)
  local ev = buffer()
  if type(ev.attack_by_cause) ~= "table" then ev.attack_by_cause = {} end
  local t = ev.attack_by_cause[name]
  if type(t) ~= "table" then
    t = {}
    ev.attack_by_cause[name] = t
  end
  for key, tick in pairs(t) do
    if type(tick) ~= "number" or now - tick >= ATTACK_THROTTLE_TICKS then t[key] = nil end
  end
  return t
end

local function dropped_counts()
  local ev = buffer()
  if type(ev.attack_dropped) ~= "table" then ev.attack_dropped = {} end
  return ev.attack_dropped
end

local function note_attack(name, cause, health, now)
  local t = cause_ticks(name, now)
  local key = (cause.ground and "g|" or "a|") .. cause.key
  if t[key] then return end
  if not cause.ground then
    local n = 0
    for k in pairs(t) do
      if type(k) == "string" and k:sub(1, 2) == "a|" then n = n + 1 end
    end
    if n >= MAX_ATTACK_CAUSES then
      local d = dropped_counts()
      if type(d[name]) ~= "table" then d[name] = {} end
      d[name][key] = true
      return
    end
  end
  t[key] = now
  local text = attack_text(name, cause, health)
  local d = dropped_counts()
  local more = 0
  if type(d[name]) == "table" then d[name][key] = nil end -- this event names it
  for _ in pairs(type(d[name]) == "table" and d[name] or {}) do more = more + 1 end
  d[name] = nil
  if more > 0 then
    text = string.format("%s (+%d more cause%s not reported)", text, more, more == 1 and "" or "s")
  end
  M.push("attacked", text, { companion = name, damage_type = cause.kind, cause = cause.from,
    causes = { { damage_type = cause.kind, cause = cause.from } }, more_causes = more > 0 and more or nil,
    ground = cause.ground and true or nil })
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
  for _, e in ipairs(M.all()) do
    if e.tick >= cutoff and COMBAT_KINDS[e.kind] then
      out[#out + 1] = { tick = e.tick, kind = e.kind, text = e.text }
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
