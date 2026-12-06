-- Robot demolition orders (0.3.3): mark buildings for construction robots
-- the way a player drags a deconstruction planner in map view, and take the
-- marks back. Instant, no reach limit and no planner item — a player can mark
-- anything on the map they see — but only on explored ground and only the
-- own force's buildings (trees and rocks on request). The hand demolition's
-- power guard holds: a pole whose removal would cut something that stays is
-- kept and named unless allow_power_cut.
--
-- params: targets = { {x,y}, ... } (one building covering each point) and/or
--         area = { center = {x,y}, radius }, allow_power_cut, include_natural
local companion = require("scripts.companion")
local approach = require("scripts.actions.approach")
local vision = require("scripts.vision")
local deconstruct = require("scripts.actions.deconstruct")

local M = {}

M.AREA_MAX_RADIUS = 32
M.MAX_TARGETS = 1000
local NATURAL = { tree = true, ["simple-entity"] = true }
local NATURAL_TYPES = { "tree", "simple-entity" }
local LIST_MAX = 20

local function dist_sq(a, b)
  local dx, dy = a.x - b.x, a.y - b.y
  return dx * dx + dy * dy
end

local function where(e)
  return string.format("%s at (%.1f, %.1f)", e.name, e.position.x, e.position.y)
end

local function is_point(p)
  return type(p) == "table" and type(p.x) == "number" and type(p.y) == "number"
end

local function marked(e)
  local yes = false
  pcall(function() yes = e.to_be_deconstructed() end)
  return yes
end

local function natural_minable(e)
  if not NATURAL[e.type] then return false end
  local minable = false
  pcall(function() minable = e.prototype.mineable_properties.minable end)
  return minable
end

-- Can this entity be a target? Own minable buildings (never characters or
-- ghosts), or trees/rocks when asked for.
local function eligible(e, c, natural)
  if not (e and e.valid) then return false end
  if e.type == "entity-ghost" or e.type == "tile-ghost" then return false end
  if e.force == c.force then return deconstruct.is_demolishable(e, c) end
  return natural and natural_minable(e) or false
end

local function candidates_at(c, pos, radius, natural)
  local found = c.surface.find_entities_filtered({ position = pos, radius = radius, force = c.force })
  if natural then
    for _, e in ipairs(c.surface.find_entities_filtered({ position = pos, radius = radius, type = NATURAL_TYPES })) do
      if e.force ~= c.force then found[#found + 1] = e end
    end
  end
  return found
end

-- Collects the selection: { list = {entities}, missed = {..}, unexplored = n,
-- truncated = n }. want(e) narrows it further (cancel: marked ones only).
local function select(c, params, want, verb)
  local natural = params.include_natural == true
  local targets = {}
  for _, t in ipairs(params.targets or {}) do
    if not is_point(t) then error("targets must be {x, y} points") end
    targets[#targets + 1] = t
  end
  local area = params.area
  if area ~= nil and not (type(area) == "table" and is_point(area.center)) then
    error("area must be {center = {x, y}, radius}")
  end
  if #targets == 0 and not area then
    error("give target point(s) or an area")
  end

  local seen, list, missed, unexplored = {}, {}, {}, 0
  local function add(e)
    local k = deconstruct.key(e)
    if seen[k] then return end
    seen[k] = true
    list[#list + 1] = e
  end
  local function accept(e) return eligible(e, c, natural) and want(e) end

  for _, t in ipairs(targets) do
    if #targets == 1 then
      vision.require_known(c.surface, c.force, t, "buildings there")
    end
    if not vision.is_known(c.surface, c.force, t) then
      missed[#missed + 1] = string.format("(%.1f, %.1f): unexplored", t.x, t.y)
    else
      local best, _, inside = approach.pick_on_rails(candidates_at(c, t, 2, natural), t, accept)
      if best and inside then
        add(best)
      else
        missed[#missed + 1] = string.format("(%.1f, %.1f): nothing of ours to %s there%s", t.x, t.y, verb,
          best and string.format(" (nearest: %s)", where(best)) or "")
      end
    end
  end

  if area then
    vision.require_known(c.surface, c.force, area.center, "buildings there")
    local radius = math.min(tonumber(area.radius) or 5, M.AREA_MAX_RADIUS)
    local found = {}
    for _, e in ipairs(candidates_at(c, area.center, radius, natural)) do
      if accept(e) then
        if vision.is_known(c.surface, c.force, e.position) then
          found[#found + 1] = { e = e, d = dist_sq(e.position, area.center) }
        else
          unexplored = unexplored + 1
        end
      end
    end
    table.sort(found, function(a, b) return a.d < b.d end)
    for _, f in ipairs(found) do add(f.e) end
  end

  local truncated = 0
  if #list > M.MAX_TARGETS then
    truncated = #list - M.MAX_TARGETS
    for i = #list, M.MAX_TARGETS + 1, -1 do list[i] = nil end
  end
  return { list = list, missed = missed, unexplored = unexplored, truncated = truncated, single = #targets == 1 and not area }
end

-- Which networks' construction areas cover a position. 2.x has
-- find_logistic_networks_by_construction_area; the logistic-area lookup is
-- the fallback (it covers less).
local function construction_networks(surface, force, pos)
  local nets
  local ok = pcall(function() nets = surface.find_logistic_networks_by_construction_area(pos, force) end)
  if ok and nets then return nets end
  local net
  pcall(function() net = surface.find_logistic_network_by_position(pos, force) end)
  return net and { net } or {}
end

local function robot_report(c, entities, r)
  local nets, outside = {}, {}
  for _, e in ipairs(entities) do
    local found = construction_networks(c.surface, c.force, e.position)
    if #found == 0 then
      outside[#outside + 1] = where(e)
    else
      for _, n in ipairs(found) do
        local id = n.network_id
        pcall(function() id = n.network_id end)
        nets[id or n] = n
      end
    end
  end
  local bots, avail = 0, 0
  for _, n in pairs(nets) do
    pcall(function()
      bots = bots + n.all_construction_robots
      avail = avail + n.available_construction_robots
    end)
  end
  r.outside_count = #outside
  r.outside = {}
  for i = 1, math.min(#outside, LIST_MAX) do r.outside[i] = outside[i] end
  r.construction_robots = bots
  r.available_robots = avail
  return r
end

local function count_by_name(by_name, e)
  by_name[e.name] = (by_name[e.name] or 0) + 1
end

function M.order(params)
  params = params or {}
  local c = companion.require_companion()
  local sel = select(c, params, function() return true end, "mark")

  local fresh, already, gone = {}, 0, {}
  for _, e in ipairs(sel.list) do
    if marked(e) then
      already = already + 1
      gone[deconstruct.key(e)] = true
    else
      fresh[#fresh + 1] = e
    end
  end

  -- Power guard over the whole selection: everything that is not a pole goes;
  -- poles go once they cut nothing that stays. Repeated passes let leaf poles
  -- peel off one after another (a pole between two selected poles is a
  -- bridge until one side is gone).
  local go, kept = {}, {}
  local poles = {}
  for _, e in ipairs(fresh) do
    if e.type == "electric-pole" and params.allow_power_cut ~= true then
      poles[#poles + 1] = e
    else
      go[#go + 1] = e
      gone[deconstruct.key(e)] = true
    end
  end
  local pending, reasons = poles, {}
  for _ = 1, 50 do
    local still, progress = {}, false
    for _, p in ipairs(pending) do
      local why = deconstruct.power_cut_reason(p, gone)
      if why then
        reasons[deconstruct.key(p)] = why
        still[#still + 1] = p
      else
        go[#go + 1] = p
        gone[deconstruct.key(p)] = true
        progress = true
      end
    end
    pending = still
    if not progress or #pending == 0 then break end
  end
  for _, p in ipairs(pending) do
    kept[#kept + 1] = string.format("%s: %s", where(p), reasons[deconstruct.key(p)])
  end

  if sel.single and #kept == 1 and #go == 0 then
    error(string.format("won't mark the %s: %s — pass allow_power_cut=true if that is intended",
      where(pending[1]), reasons[deconstruct.key(pending[1])]))
  end

  local done, by_name, refused = {}, {}, {}
  for _, e in ipairs(go) do
    local ok = false
    pcall(function() ok = e.order_deconstruction(c.force) end)
    if ok then
      done[#done + 1] = e
      count_by_name(by_name, e)
    else
      refused[#refused + 1] = where(e)
    end
  end

  if #done == 0 and already == 0 then
    local why = {}
    for _, s in ipairs(sel.missed) do why[#why + 1] = s end
    for _, s in ipairs(kept) do why[#why + 1] = "kept " .. s end
    for _, s in ipairs(refused) do why[#why + 1] = "refused by the game: " .. s end
    if sel.unexplored > 0 then why[#why + 1] = sel.unexplored .. " on unexplored ground" end
    error("nothing marked for deconstruction" .. (#why > 0 and (": " .. table.concat(why, "; ")) or
      " — nothing of ours there"))
  end

  return robot_report(c, done, {
    marked = #done,
    already = already,
    by_name = by_name,
    kept = kept,
    missed = sel.missed,
    refused = refused,
    unexplored = sel.unexplored,
    truncated = sel.truncated,
  })
end

function M.cancel(params)
  params = params or {}
  local c = companion.require_companion()
  local sel = select(c, params, marked, "unmark")
  local by_name, n = {}, 0
  for _, e in ipairs(sel.list) do
    local ok = false
    pcall(function() ok = e.cancel_deconstruction(c.force) end)
    if ok or not marked(e) then
      n = n + 1
      count_by_name(by_name, e)
    end
  end
  if n == 0 then
    error("nothing marked for deconstruction there" ..
      (#sel.missed > 0 and (": " .. table.concat(sel.missed, "; ")) or ""))
  end
  return { cancelled = n, by_name = by_name, missed = sel.missed, unexplored = sel.unexplored, truncated = sel.truncated }
end

return M
