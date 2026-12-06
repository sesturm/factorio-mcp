-- Entity settings a player makes in a GUI (0.3.5), each a job that walks
-- within reach first:
--   set_chest_limit        the inventory bar of a chest or cargo wagon
--   set_logistic_request   requests of a requester/buffer chest (or of the
--                          character itself: no walking, needs the force's
--                          character logistic requests)
--   set_inserter_filter    an inserter's item filters and their mode
local companion = require("scripts.companion")
local items = require("scripts.items")
local approach = require("scripts.actions.approach")
local provenance = require("scripts.provenance")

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

return M
