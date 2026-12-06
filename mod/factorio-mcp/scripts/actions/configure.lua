-- Entity settings a player makes in a GUI (0.3.5), each a job that walks
-- within reach first:
--   set_chest_limit        the inventory bar of a chest or cargo wagon
--   set_logistic_request   requests of a requester/buffer chest (or of the
--                          character itself: no walking, needs the force's
--                          character logistic requests)
--   set_inserter_filter    an inserter's item filters and their mode
--   set_train_stop         a train stop's name, train limit and priority
--                          (0.3.7; found by position or by its current name)
local companion = require("scripts.companion")
local items = require("scripts.items")
local approach = require("scripts.actions.approach")
local provenance = require("scripts.provenance")
local vision = require("scripts.vision")
local compat = require("scripts.compat")

local M = {}

local function gone() return { status = "failed", detail = "the companion character is gone" } end

local function validate_target(task, what)
  local t = task.target
  if type(t) ~= "table" or type(t.x) ~= "number" or type(t.y) ~= "number" then
    error(what .. " requires target = {x, y}")
  end
end

local function check_item(key, what)
  if type(key) ~= "string" or key == "" then error(what .. ": item names must be strings") end
  local name = items.parse(key)
  if not prototypes.item[name] then error(what .. ": unknown item '" .. key .. "'") end
end

-- walk within reach and find our entity at the target; returns e or a result table / nil (walking)
local function reach_entity(task, c, what)
  local reached = approach.ensure(task, c, task.target, c.reach_distance)
  if type(reached) == "table" then return nil, reached end
  if reached ~= "ok" then return nil, nil end
  local e = approach.find_entity_near(c, task.target)
  if not e then
    return nil, { status = "failed", detail = string.format("nothing at (%.1f, %.1f) to %s", task.target.x, task.target.y, what) }
  end
  if e.force ~= c.force then
    return nil, { status = "failed", detail = "the " .. e.name .. " isn't ours" }
  end
  return e, nil
end

-- ------------------------------------------------------- set_chest_limit

M.set_chest_limit = {}

function M.set_chest_limit.start(task)
  companion.require_companion()
  validate_target(task, "set_chest_limit")
  if task.slots ~= nil then
    local n = tonumber(task.slots)
    if not n or n < 0 or n ~= math.floor(n) then error("slots must be a whole number >= 0 (or omitted to remove the limit)") end
    task.slots = n
  end
end

local function chest_inventory(e)
  local inv = nil
  if e.type == "cargo-wagon" then
    pcall(function() inv = e.get_inventory(defines.inventory.cargo_wagon) end)
  else
    pcall(function() inv = e.get_inventory(defines.inventory.chest) end)
  end
  return inv
end

function M.set_chest_limit.tick(task)
  local c = companion.get()
  if not c then return gone() end
  local e, res = reach_entity(task, c, "limit")
  if not e then return res end
  local inv = chest_inventory(e)
  local supports = false
  pcall(function() supports = inv and inv.supports_bar() end)
  if not supports then
    return { status = "failed", detail = "the " .. e.name .. " has no inventory limit (not a chest or cargo wagon)" }
  end
  local size = #inv
  local ok
  if task.slots == nil or task.slots >= size then
    ok = pcall(function() inv.set_bar() end)
  else
    ok = pcall(function() inv.set_bar(task.slots + 1) end)
  end
  if not ok then return { status = "failed", detail = "the game refused the limit" } end
  local bar = size + 1
  pcall(function() bar = inv.get_bar() end)
  local text = (bar > size) and "no limit" or string.format("limited to %d of %d slots", bar - 1, size)
  provenance.record(e, "chest limit: " .. text, task)
  return { status = "done", detail = string.format("%s at (%.1f, %.1f): %s", e.name, e.position.x, e.position.y, text),
    slots = (bar > size) and nil or bar - 1, size = size }
end

-- -------------------------------------------------- set_logistic_request

M.set_logistic_request = {}

function M.set_logistic_request.start(task)
  local c = companion.require_companion()
  if task.target ~= nil then validate_target(task, "set_logistic_request") end
  if type(task.requests) ~= "table" then task.requests = {} end
  if #task.requests == 0 and not task.clear then
    error("set_logistic_request needs requests (or clear=true to remove them all)")
  end
  for _, r in ipairs(task.requests) do
    if type(r) ~= "table" then error("each request is {item, min, max?}") end
    check_item(r.item, "set_logistic_request")
    local mn = tonumber(r.min)
    if not mn or mn < 0 then error("request for " .. r.item .. ": min must be >= 0") end
    if r.max ~= nil and (tonumber(r.max) == nil or tonumber(r.max) < mn) then
      error("request for " .. r.item .. ": max must be >= min")
    end
  end
  if task.target == nil then
    local allowed = true
    pcall(function() allowed = c.force.character_logistic_requests end)
    if allowed == false then
      error("your force can't make personal logistic requests yet — research logistic robotics")
    end
  end
end

local function signal(key)
  local name, quality = items.parse(key)
  return { type = "item", name = name, quality = quality, comparator = "=" }
end

local function describe_section(sec)
  local out = {}
  pcall(function()
    for _, f in ipairs(sec.filters or {}) do
      local v = f.value
      if v and v.name then
        out[#out + 1] = { item = items.key(v.name, v.quality), min = f.min, max = f.max }
      end
    end
  end)
  return out
end

local function apply_requests(task, owner)
  local point = nil
  pcall(function() point = owner.get_requester_point() end)
  if not point then
    return nil, "the " .. owner.name .. " takes no logistic requests (requester or buffer chest, or a character)"
  end
  local sec = nil
  pcall(function()
    if (point.sections_count or 0) == 0 then point.add_section() end
    sec = point.get_section(1)
  end)
  if not sec then return nil, "couldn't open the request section" end
  if task.clear then
    pcall(function() sec.filters = {} end)
    pcall(function()
      for i = 1, (sec.filters_count or 0) do sec.clear_slot(i) end
    end)
  end
  local slot_of, used = {}, 0
  pcall(function()
    for i, f in ipairs(sec.filters or {}) do
      if f.value and f.value.name then
        slot_of[items.key(f.value.name, f.value.quality)] = i
        if i > used then used = i end
      end
    end
  end)
  for _, r in ipairs(task.requests) do
    local key = r.item
    local i = slot_of[key]
    if not i then used = used + 1; i = used; slot_of[key] = i end
    local f = { value = signal(key), min = math.floor(tonumber(r.min)) }
    if r.max ~= nil then f.max = math.floor(tonumber(r.max)) end
    local ok, err = pcall(function() sec.set_slot(i, f) end)
    if not ok then return nil, "the game refused the request for " .. key .. ": " .. tostring(err) end
  end
  if task.request_from_buffers ~= nil then
    pcall(function() owner.request_from_buffers = task.request_from_buffers and true or false end)
  end
  return describe_section(sec), nil
end

function M.set_logistic_request.tick(task)
  local c = companion.get()
  if not c then return gone() end
  local owner, res = c, nil
  if task.target ~= nil then
    owner, res = reach_entity(task, c, "set requests on")
    if not owner then return res end
  end
  local list, err = apply_requests(task, owner)
  if not list then return { status = "failed", detail = err } end
  local parts = {}
  for _, f in ipairs(list) do
    parts[#parts + 1] = string.format("%s %d%s", f.item, f.min or 0, f.max and ("–" .. f.max) or "")
  end
  local who = (owner == c) and "my own requests" or string.format("%s at (%.1f, %.1f)", owner.name, owner.position.x, owner.position.y)
  if owner ~= c then provenance.record(owner, "requests: " .. table.concat(parts, ", "), task) end
  return { status = "done", detail = who .. ": " .. (#parts > 0 and table.concat(parts, ", ") or "no requests"), requests = list }
end

-- --------------------------------------------------- set_inserter_filter

M.set_inserter_filter = {}

function M.set_inserter_filter.start(task)
  companion.require_companion()
  validate_target(task, "set_inserter_filter")
  if type(task.items) ~= "table" then task.items = {} end
  for _, k in ipairs(task.items) do check_item(k, "set_inserter_filter") end
  if task.mode ~= nil and task.mode ~= "whitelist" and task.mode ~= "blacklist" then
    error('mode must be "whitelist" or "blacklist"')
  end
end

function M.set_inserter_filter.tick(task)
  local c = companion.get()
  if not c then return gone() end
  local e, res = reach_entity(task, c, "filter")
  if not e then return res end
  if e.type ~= "inserter" then return { status = "failed", detail = "the " .. e.name .. " is not an inserter" } end
  local slots = 0
  pcall(function() slots = e.filter_slot_count end)
  if slots == 0 then
    return { status = "failed", detail = "the " .. e.name .. " has no filter slots" }
  end
  if #task.items > slots then
    return { status = "failed", detail = string.format("the %s has %d filter slot(s), not %d", e.name, slots, #task.items) }
  end
  local ok, err = pcall(function()
    for i = 1, slots do
      local key = task.items[i]
      if key then
        local name, quality = items.parse(key)
        e.set_filter(i, { name = name, quality = quality, comparator = "=" })
      else
        e.set_filter(i, nil)
      end
    end
    e.use_filters = #task.items > 0
    if task.mode then e.inserter_filter_mode = task.mode end
  end)
  if not ok then return { status = "failed", detail = "the game refused the filter: " .. tostring(err) } end
  local mode = "whitelist"
  pcall(function() mode = e.inserter_filter_mode end)
  local text = (#task.items == 0) and "filters cleared (moves everything)"
    or string.format("%s %s", mode, table.concat(task.items, ", "))
  provenance.record(e, "filter: " .. text, task)
  return { status = "done", detail = string.format("%s at (%.1f, %.1f): %s", e.name, e.position.x, e.position.y, text) }
end

-- -------------------------------------------------------- set_train_stop

M.set_train_stop = {}

local MAX_STOP_NAME = 199
local NO_LIMIT = 4294967295 -- what the game reports for "no train limit"

local function known_stops(c)
  return vision.filter_known(c.surface.find_entities_filtered({ type = "train-stop", force = c.force }), c.surface, c.force)
end

function M.set_train_stop.start(task)
  local c = companion.require_companion()
  if task.target ~= nil then validate_target(task, "set_train_stop") end
  if task.name ~= nil then
    if type(task.name) ~= "string" then error("name must be a string") end
    task.name = task.name:match("^%s*(.-)%s*$")
    if task.name == "" then error("name must not be empty") end
    if #task.name > MAX_STOP_NAME then error("name is longer than " .. MAX_STOP_NAME .. " characters") end
  end
  if task.trains_limit ~= nil and task.trains_limit ~= "off" then
    local n = tonumber(task.trains_limit)
    if not n or n < 0 or n ~= math.floor(n) then
      error('trains_limit must be a whole number >= 0, or "off" to remove the limit')
    end
    task.trains_limit = n
  end
  if task.priority ~= nil then
    local n = tonumber(task.priority)
    if not n or n < 0 or n > 255 or n ~= math.floor(n) then error("priority must be a whole number 0–255 (default 50)") end
    task.priority = n
  end
  if task.name == nil and task.trains_limit == nil and task.priority == nil then
    error("set_train_stop needs a name, trains_limit and/or priority to set")
  end
  if task.target == nil then
    if type(task.stop) ~= "string" or task.stop == "" then
      error("set_train_stop needs the stop's position (x, y) or its current name (stop)")
    end
    local found = {}
    for _, s in ipairs(known_stops(c)) do
      if s.valid and s.backer_name == task.stop then found[#found + 1] = s end
    end
    if #found == 0 then
      error('no train stop called "' .. task.stop .. '" on explored ground — check list_trains (case matters)')
    end
    if #found > 1 then
      local at = {}
      for i, s in ipairs(found) do
        if i > 5 then break end
        at[#at + 1] = string.format("(%g, %g)", s.position.x, s.position.y)
      end
      error(string.format('%d train stops are called "%s" (%s) — give x, y of the one to change', #found, task.stop,
        table.concat(at, ", ")))
    end
    task.target = { x = found[1].position.x, y = found[1].position.y }
  end
end

-- Our trains (this surface, our force) whose schedule names `station`: in a
-- record, or in an interrupt's destinations or conditions (LuaTrain.schedule
-- leaves interrupts out; they live in the LuaSchedule). With rename_to the
-- matching names are rewritten, everything else (interrupts included) is
-- kept. Trains of a group share one schedule, so all hits are collected
-- before anything is renamed.
-- Returns the hit ids and, when renaming, the ids the game refused and the
-- ids whose records were renamed but whose interrupts the game refused back.
local function renames_in(list, station, rename_to)
  local hit = false
  for _, rec in ipairs(list or {}) do
    if rec.station == station then
      hit = true
      if rename_to then rec.station = rename_to end
    end
  end
  return hit
end

-- Returns whether `station` is named and, after a rename, how many interrupts
-- were lost (the records are renamed then: a lost interrupt is no failure).
local function schedule_names(t, station, rename_to)
  local ints, ls = compat.train_interrupts(t)
  -- unreadable interrupts would be dropped unseen by a records write: leave the train as it is
  if rename_to and ints == nil and t.get_schedule then error("the train's interrupts can't be read") end
  local hit = false
  local sched = t.schedule
  if renames_in(sched and sched.records, station, rename_to) then hit = true end
  local ihit = false
  for _, int in ipairs(ints or {}) do
    if renames_in(int.targets, station, rename_to) then ihit = true end
    if renames_in(int.conditions, station, rename_to) then ihit = true end
  end
  local lost = 0
  if rename_to then
    if hit then
      lost = select(2, compat.write_train_schedule(t, sched, ints or {}))
    elseif ihit then
      ls.set_interrupts(ints)
    end
  end
  return hit or ihit, lost
end

local function trains_heading_for(surface, force, station, rename_to)
  local hits = {}
  for _, t in ipairs(game.train_manager.get_trains({ surface = surface, force = force })) do
    local ok, hit = pcall(schedule_names, t, station, nil)
    if ok and hit then hits[#hits + 1] = t end
  end
  local ids, failed, lost_ints = {}, {}, {}
  for _, t in ipairs(hits) do
    ids[#ids + 1] = t.id
    if rename_to then
      local ok, _, lost = pcall(schedule_names, t, station, rename_to)
      if not ok then failed[#failed + 1] = t.id
      elseif lost > 0 then lost_ints[#lost_ints + 1] = t.id end
    end
  end
  table.sort(ids)
  table.sort(failed)
  table.sort(lost_ints)
  return ids, failed, lost_ints
end

local function id_list(ids)
  local out = {}
  for i, id in ipairs(ids) do
    if i > 8 then out[#out + 1] = "…" break end
    out[#out + 1] = "#" .. id
  end
  return table.concat(out, ", ")
end

function M.set_train_stop.tick(task)
  local c = companion.get()
  if not c then return gone() end
  local reached = approach.ensure(task, c, task.target, c.reach_distance)
  if type(reached) == "table" then return reached end
  if reached ~= "ok" then return nil end
  local stop = c.surface.find_entities_filtered({ position = task.target, radius = 1.5, type = "train-stop", limit = 1 })[1]
  if not stop then
    return { status = "failed", detail = string.format("no train stop at (%.1f, %.1f)", task.target.x, task.target.y) }
  end
  if stop.force ~= c.force then return { status = "failed", detail = "that train stop isn't ours" } end
  local parts, notes = {}, {}
  local old = stop.backer_name
  local result = { x = stop.position.x, y = stop.position.y, old_name = old }
  if task.name ~= nil and task.name ~= old then
    local ok = pcall(function() stop.backer_name = task.name end)
    if not ok or stop.backer_name ~= task.name then
      return { status = "failed", detail = "the game refused the name" }
    end
    parts[#parts + 1] = string.format('renamed "%s" -> "%s"', old, task.name)
    local others = 0
    for _, s in ipairs(known_stops(c)) do
      if s.valid and s ~= stop and s.backer_name == old then others = others + 1 end
    end
    local ids, failed, lost_ints = trains_heading_for(c.surface, c.force, old, task.update_schedules and task.name or nil)
    if #ids > 0 and task.update_schedules then
      local done = {}
      local bad = {}
      for _, id in ipairs(failed) do bad[id] = true end
      for _, id in ipairs(ids) do if not bad[id] then done[#done + 1] = id end end
      if #done > 0 then
        notes[#notes + 1] = string.format('schedules of %d train(s) now name "%s" (%s)', #done, task.name, id_list(done))
      end
      if #failed > 0 then
        notes[#notes + 1] = string.format('%d train(s) could not be updated (%s): their schedules still name "%s" — '
          .. "set them with set_train_schedule", #failed, id_list(failed), old)
        result.schedules_failed = failed
      end
      if #lost_ints > 0 then
        notes[#notes + 1] = string.format("%d train(s) lost their interrupts (%s): the game refused them back after "
          .. "the rename — set them again in the train's schedule", #lost_ints, id_list(lost_ints))
        result.schedules_interrupts_lost = lost_ints
      end
      result.schedules_updated = done
    elseif #ids > 0 then
      notes[#notes + 1] = string.format('%d train(s) still head for "%s" (%s)%s — renaming a stop does not change '
        .. "schedules; set them again, or rename with update_schedules=true", #ids, old, id_list(ids),
        others == 0 and ", and no stop of that name is left" or string.format(" (%d other stop(s) keep that name)", others))
      result.trains_on_old_name = ids
    end
    local same = 0
    for _, s in ipairs(known_stops(c)) do
      if s.valid and s ~= stop and s.backer_name == task.name then same = same + 1 end
    end
    if same > 0 then
      notes[#notes + 1] = string.format('%d other stop(s) already carry the name "%s": trains pick any of them '
        .. "(the train limit spreads them)", same, task.name)
    end
  elseif task.name ~= nil then
    parts[#parts + 1] = string.format('name already "%s"', old)
  end
  -- a later refusal must not hide what already changed
  local function committed()
    if #parts == 0 or stop.backer_name == old then return "" end
    return "; " .. ("already " .. table.concat(parts, "; ")) .. (#notes > 0 and (". " .. table.concat(notes, ". ")) or "")
  end
  if task.trains_limit ~= nil then
    local ok = pcall(function()
      if task.trains_limit == "off" then stop.trains_limit = nil else stop.trains_limit = task.trains_limit end
    end)
    if not ok then return { status = "failed", detail = "the game refused the train limit" .. committed() } end
  end
  if task.priority ~= nil then
    local ok = pcall(function() stop.train_stop_priority = task.priority end)
    if not ok then return { status = "failed", detail = "the game refused the priority" .. committed() } end
  end
  local limit, prio = nil, nil
  pcall(function() limit = stop.trains_limit end)
  pcall(function() prio = stop.train_stop_priority end)
  if limit ~= nil and limit >= NO_LIMIT then limit = nil end
  parts[#parts + 1] = limit and ("train limit " .. limit) or "no train limit"
  if prio ~= nil then parts[#parts + 1] = "priority " .. prio end
  result.name, result.trains_limit, result.priority = stop.backer_name, limit, prio
  provenance.record(stop, "train stop: " .. table.concat(parts, ", "), task)
  result.status = "done"
  result.detail = string.format('train stop "%s" at (%g, %g): %s', stop.backer_name, stop.position.x, stop.position.y,
    table.concat(parts, "; ")) .. (#notes > 0 and (". " .. table.concat(notes, ". ")) or "")
  return result
end

return M
