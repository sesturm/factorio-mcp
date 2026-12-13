-- Building actions: place, rotate, set_recipe, set_splitter. Each approaches its target
-- first (build_distance for place, reach_distance otherwise).
local companion = require("scripts.companion")
local placement = require("scripts.placement")
local items = require("scripts.items")
local approach = require("scripts.actions.approach")
local build_plan = require("scripts.actions.build_plan")
local belts = require("scripts.belts")
local provenance = require("scripts.provenance")

local M = {}

local direction_names = {}
for name, value in pairs(defines.direction) do
  direction_names[value] = name
end

local function dir_name(d)
  return direction_names[d] or tostring(d)
end

local function validate_position(pos, action)
  if type(pos) ~= "table" or type(pos.x) ~= "number" or type(pos.y) ~= "number" then
    error(action .. " requires target = {x, y}")
  end
end

local function gone()
  return { status = "failed", detail = "the companion character is gone" }
end

-- ------------------------------------------------------------------ place


M.place = {}

function M.place.start(task)
  local c = companion.require_companion()
  if type(task.item) ~= "string" then
    error("place requires item = <item name>")
  end
  if type(task.position) ~= "table" or type(task.position.x) ~= "number" or type(task.position.y) ~= "number" then
    error("place requires position = {x, y}")
  end
  local item_name, item_quality = items.parse(task.item)
  local proto = prototypes.item[item_name]
  if not proto then
    error("no item called '" .. task.item .. "'")
  end
  local result = proto.place_result
  if not result then
    error(task.item .. " is not a placeable item")
  end
  task._quality = item_quality
  if items.count(c, task.item) == 0 then
    error("I don't have any " .. task.item .. " in my inventory — craft or collect one first")
  end
  task.direction = math.floor(tonumber(task.direction) or 0) % 16
  task._entity_name = result.name
  local bad_dir = placement.check_direction(result.name, task.direction)
  if bad_dir then error(bad_dir) end
  task.position = placement.snap(result, task.position, task.direction)
  if task.recipe ~= nil then
    -- checked before walking, like set_recipe
    local r = c.force.recipes[tostring(task.recipe)]
    if not r then error("unknown recipe: '" .. tostring(task.recipe) .. "'") end
    if not r.enabled then error("recipe " .. tostring(task.recipe) .. " isn't unlocked yet — research it first") end
  end
end

-- The occupant `occ` when this placement is a same-item REFRESH (see below):
-- fast_replace, same name and quality, and the very same footprint. A
-- same-item request at a shifted position is no refresh: it takes the
-- normal path (character check, the engine's can_place).
local function refresh_of(c, task, occ)
  if not (occ and task.fast_replace == true) then return nil end
  local q = (occ.quality and occ.quality.name) or "normal"
  if occ.name ~= task._entity_name or q ~= (task._quality or "normal") then return nil end
  local proto = prototypes.entity[task._entity_name]
  local a = placement.footprint(proto, task.position, task.direction)
  local ok, b = pcall(placement.footprint, proto, occ.position, occ.direction)
  if not ok or not b then return nil end
  local eps = 0.01
  for i = 1, 2 do
    for j = 1, 2 do
      if math.abs(a[i][j] - b[i][j]) > eps then return nil end
    end
  end
  return occ
end

function M.place.tick(task)
  local c = companion.get()
  if not c then return gone() end

  local reached = approach.ensure(task, c, task.position, c.build_distance)
  if type(reached) == "table" then return reached end
  if reached ~= "ok" then return nil end

  if items.count(c, task.item) == 0 then
    return { status = "failed", detail = "I no longer have any " .. task.item .. " in my inventory" }
  end

  local aside = approach.step_aside(task, c,
    placement.footprint(prototypes.entity[task._entity_name], task.position, task.direction))
  if type(aside) == "table" then return aside end
  if aside ~= "ok" then return nil end

  -- Another character in the footprint: checked before each clearing step
  -- (every tick, ahead of clear_natural) and again right before placing.
  -- One already there stops the job before anything is felled; one that
  -- walks in while trees are felled stops it at the next check, and what
  -- was felled stays felled. Not for a refresh (same building, same
  -- footprint).
  if not refresh_of(c, task, placement.occupant(c, task._entity_name, task.position, task.direction)) then
    local in_way = placement.character_in_way(c, task._entity_name, task.position, task.direction)
    if in_way then
      return { status = "failed", detail = string.format("can't place %s at (%.1f, %.1f) — %s",
        task.item, task.position.x, task.position.y, in_way) }
    end
  end

  local clear = placement.clear_natural(task, c, task._entity_name, task.position, task.direction)
  if type(clear) == "table" then return clear end
  if clear ~= "ok" then return nil end

  local occ, occ_items = placement.occupant(c, task._entity_name, task.position, task.direction)
  if occ and not task.fast_replace then
    return {
      status = "failed",
      detail = string.format("the %s at (%.1f, %.1f)%s is in the way — deconstruct it first, or pass fast_replace=true "
        .. "to swap it like a player does (its contents move over)", occ.name, occ.position.x, occ.position.y,
        occ_items > 0 and string.format(" holding %d items", occ_items) or ""),
    }
  end

  -- The engine has no same-name fast replace: its manual build check refuses
  -- a tile held by an identical entity (the real game does nothing when you
  -- place a wall over a wall), so a same-item fast_replace always died at
  -- "blocked by stone-wall" at the target's own position, never reaching
  -- create_entity. Same item + fast_replace is a REFRESH: hand the old one
  -- back (like deconstruct) and place the new one fresh — damaged-wall
  -- maintenance is the standing use.
  local refresh, refresh_note = refresh_of(c, task, occ), ""
  local swap = false
  if refresh then
    local inv = c.get_main_inventory()
    local removed = false
    if inv then pcall(function() removed = refresh.mine({ inventory = inv, raise_destroyed = true }) end) end
    if not removed then
      return {
        status = "failed",
        detail = string.format("couldn't take down the old %s at (%.1f, %.1f) to replace it — my inventory is probably full",
          refresh.name, refresh.position.x, refresh.position.y),
      }
    end
    refresh_note = " — replaced the old one (returned to my inventory)"
  else
    -- Another character in the footprint: the game won't build on it; name
    -- who it is (#82). Same tick as create_entity below. Not for a refresh:
    -- the same building in the same footprint traps nobody new.
    local in_way = placement.character_in_way(c, task._entity_name, task.position, task.direction)
    if in_way then
      return { status = "failed", detail = string.format("can't place %s at (%.1f, %.1f) — %s",
        task.item, task.position.x, task.position.y, in_way) }
    end
    local can_place = c.surface.can_place_entity({
      name = task._entity_name,
      position = task.position,
      direction = task.direction,
      force = c.force,
      build_check_type = defines.build_check_type.manual,
    })
    if not can_place then
      return {
        status = "failed",
        detail = string.format("can't place %s at (%.1f, %.1f) — %s",
          task.item, task.position.x, task.position.y, placement.explain(c, task._entity_name, task.position, task.direction)),
      }
    end
    swap = occ ~= nil
  end

  local built = c.surface.create_entity({
    name = task._entity_name,
    position = task.position,
    direction = task.direction,
    force = c.force,
    quality = task._quality,
    type = task.underground_type, -- underground belts: "input" or "output"
    raise_built = true,
    -- a player-style fast replace: the old building goes to this character
    -- and its contents into the new one (what fits)
    fast_replace = swap and task.fast_replace == true or nil,
    character = (swap and task.fast_replace == true) and c or nil,
  })
  if not built then
    return {
      status = "failed",
      detail = string.format("placing %s at (%.1f, %.1f) failed unexpectedly — try a slightly different spot",
        task.item, task.position.x, task.position.y),
    }
  end
  c.remove_item(items.spec(task.item, 1))
  provenance.record(built, string.format("placed%s", task.direction ~= 0
    and (" facing " .. dir_name(task.direction)) or ""), task)
  local recipe_note = ""
  if task.recipe ~= nil and built.valid then
    local why = build_plan.apply_recipe(c, built, tostring(task.recipe), task)
    if why then
      return { status = "failed", detail = string.format("placed %s at (%.1f, %.1f), but %s",
        task.item, built.position.x, built.position.y, why) }
    end
    recipe_note = ", recipe " .. tostring(task.recipe)
  end
  -- an assembling machine only takes its direction once it has a fluid recipe (#24)
  local dir_note, dir_hard = build_plan.ensure_direction(built, task.direction)
  if dir_note and dir_hard then
    return { status = "failed", detail = string.format("placed %s at (%.1f, %.1f)%s, but %s",
      task.item, built.position.x, built.position.y, recipe_note, dir_note) }
  elseif dir_note then
    recipe_note = recipe_note .. " — note: " .. dir_note
  end
  if built.valid and built.type == "underground-belt" then
    -- say whether it paired: an unpaired entrance swallows nothing and passes nothing
    local note, paired = belts.underground_note(built)
    recipe_note = recipe_note .. " — underground " .. note
      .. ((not paired and built.belt_to_ground_type == "input") and " (normal until you place its exit)" or "")
  end
  return {
    status = "done",
    detail = string.format("placed %s at (%.1f, %.1f)%s%s%s",
      task.item, built.position.x, built.position.y,
      (built.valid and built.direction ~= 0) and (" facing " .. dir_name(built.direction)) or "", refresh_note,
      recipe_note),
  }
end

-- ----------------------------------------------------------------- rotate

M.rotate = {}

function M.rotate.start(task)
  companion.require_companion()
  validate_position(task.target, "rotate")
  if task.direction ~= nil then
    task.direction = math.floor(tonumber(task.direction) or 0) % 16
  end
end

function M.rotate.tick(task)
  local c = companion.get()
  if not c then return gone() end

  local reached = approach.ensure(task, c, task.target, c.reach_distance)
  if type(reached) == "table" then return reached end
  if reached ~= "ok" then return nil end

  local e, pick_note = approach.find_entity_near(c, task.target)
  task._pick_note = pick_note
  if not e then
    return {
      status = "failed",
      detail = string.format("nothing to rotate at (%.1f, %.1f)", task.target.x, task.target.y),
    }
  end

  if task.direction then
    local ok = pcall(function() e.direction = task.direction end)
    if not ok or e.direction ~= task.direction then
      return { status = "failed", detail = "the " .. e.name .. " can't face that way" }
    end
    provenance.record(e, string.format("rotated to face %s", dir_name(task.direction)), task)
    return {
      status = "done",
      detail = string.format("turned the %s at (%.1f, %.1f) to face %s",
        e.name, e.position.x, e.position.y, dir_name(task.direction)),
    }
  end

  if not e.rotate() then
    return { status = "failed", detail = "the " .. e.name .. " can't be rotated" }
  end
  provenance.record(e, string.format("rotated to face %s", dir_name(e.direction)), task)
  return {
    status = "done",
    detail = string.format("rotated the %s at (%.1f, %.1f) — it now faces %s",
      e.name, e.position.x, e.position.y, dir_name(e.direction)),
  }
end

-- ------------------------------------------------------------- set_recipe

M.set_recipe = {}

-- Items a recipe change hands back (ingredients, finished products) go to
-- the character like a player's GUI change does; overflow spills at its feet.
local function take_back(c, removed)
  local taken, dropped = 0, 0
  if type(removed) == "table" then
    for _, stack in ipairs(removed) do
      if stack.name and (stack.count or 0) > 0 then
        local d = items.give(c, { name = stack.name, count = stack.count, quality = stack.quality })
        taken = taken + stack.count - d
        dropped = dropped + d
      end
    end
  end
  return taken, dropped
end

local function take_back_note(taken, dropped)
  return (taken > 0 and string.format(" (took %d leftover items into my inventory)", taken) or "")
    .. (dropped > 0 and string.format("; %d didn't fit and are on the ground at my feet", dropped) or "")
end

-- Removing the recipe, as the GUI's clear button does (e.g. to idle a
-- cracking plant). A machine without a recipe is already where we want it.
local function clear_recipe(c, e, task)
  local fixed = e.prototype and e.prototype.fixed_recipe
  if fixed then
    return { status = "failed", detail = string.format("the %s's recipe (%s) is fixed and can't be removed",
      e.name, type(fixed) == "string" and fixed or fixed.name or "?") }
  end
  local current = e.get_recipe()
  if not current then
    return { status = "done", detail = string.format("the %s at (%.1f, %.1f) has no recipe — nothing to clear",
      e.name, e.position.x, e.position.y) }
  end
  local ok, removed = pcall(e.set_recipe, nil)
  if not ok then
    return { status = "failed", detail = "couldn't remove the recipe from the " .. e.name }
  end
  local taken, dropped = take_back(c, removed)
  provenance.record(e, string.format("cleared recipe %s", current.name), task)
  return {
    status = "done",
    detail = string.format("cleared %s's recipe (was %s)%s", e.name, current.name, take_back_note(taken, dropped)),
  }
end

function M.set_recipe.start(task)
  local c = companion.require_companion()
  validate_position(task.target, "set_recipe")
  if task.clear == true then
    if task.recipe ~= nil then
      error("set_recipe: give either recipe or clear = true, not both")
    end
    return
  end
  if type(task.recipe) ~= "string" then
    error("set_recipe requires recipe = <recipe name> (or clear = true to remove the machine's recipe)")
  end
  local r = c.force.recipes[task.recipe]
  if not r then
    error("unknown recipe: '" .. task.recipe .. "'")
  end
  if not r.enabled then
    error("recipe " .. task.recipe .. " isn't unlocked yet — research it first")
  end
  if task.direction ~= nil then
    if type(task.direction) ~= "number" then error("direction must be a number (16-way: 0=N, 4=E, 8=S, 12=W)") end
    task.direction = math.floor(task.direction) % 16
  end
end

function M.set_recipe.tick(task)
  local c = companion.get()
  if not c then return gone() end

  local reached = approach.ensure(task, c, task.target, c.reach_distance)
  if type(reached) == "table" then return reached end
  if reached ~= "ok" then return nil end

  local e, pick_note = approach.find_entity_near(c, task.target)
  task._pick_note = pick_note
  if not e then
    return {
      status = "failed",
      detail = string.format("nothing at (%.1f, %.1f) to set a recipe on", task.target.x, task.target.y),
    }
  end
  if e.type ~= "assembling-machine" then
    if e.type == "furnace" then
      return {
        status = "failed",
        detail = "the " .. e.name .. " is a furnace — it picks its recipe automatically from what you insert",
      }
    end
    return { status = "failed", detail = "the " .. e.name .. " can't have a recipe set — only crafting machines can" }
  end

  if task.clear == true then
    return clear_recipe(c, e, task)
  end

  local ok, removed = pcall(e.set_recipe, task.recipe)
  if not ok then
    return {
      status = "failed",
      detail = string.format("couldn't set %s on the %s — that machine probably can't craft it",
        task.recipe, e.name),
    }
  end

  -- Ingredients of the previous recipe come back to us; overflow spills.
  local taken, dropped = take_back(c, removed)
  provenance.record(e, string.format("set recipe to %s", task.recipe), task)
  -- a wanted direction applies once the recipe is set: an assembling machine
  -- only turns with a fluid recipe (#24)
  local leftovers = take_back_note(taken, dropped)
  local dir_part = ""
  if task.direction ~= nil then
    local before = e.direction
    local note, hard = build_plan.ensure_direction(e, task.direction)
    if note and hard then
      return { status = "failed", detail = string.format("set %s's recipe to %s%s, but %s", e.name, task.recipe,
        leftovers, note) }
    elseif note then
      dir_part = " — note: " .. note
    else
      dir_part = ", facing " .. dir_name(e.direction)
      if e.direction ~= before then
        provenance.record(e, string.format("rotated to face %s", dir_name(e.direction)), task)
      end
    end
  end
  return {
    status = "done",
    detail = string.format("set %s's recipe to %s%s%s", e.name, task.recipe, dir_part, leftovers),
  }
end

-- ----------------------------------------------------------- set_splitter
-- Input/output priority ("left" / "right" / "none") and the item filter of a
-- splitter, as a player sets them in its GUI. Left/right are seen looking
-- along the splitter's direction of travel (facing north: left = west).
-- Anlass: a power plant sharing a coal line with the bus had no priority at
-- the splitter and starved (21.11.2026); the agent couldn't fix it.

M.set_splitter = {}

local PRIORITIES = { left = true, right = true, none = true }

-- compass side of the left/right half of a splitter facing d
local SIDES = { [0] = { "west", "east" }, [4] = { "north", "south" }, [8] = { "east", "west" }, [12] = { "south", "north" } }

local function side_text(prio, d)
  if prio == "none" or prio == nil then return "none" end
  local s = SIDES[d]
  if not s then return prio end
  return string.format("%s (%s)", prio, prio == "left" and s[1] or s[2])
end

M.side_text = side_text

function M.set_splitter.start(task)
  companion.require_companion()
  validate_position(task.target, "set_splitter")
  for _, k in ipairs({ "input_priority", "output_priority" }) do
    local v = task[k]
    if v ~= nil and not PRIORITIES[v] then
      error(k .. " must be \"left\", \"right\" or \"none\", got " .. tostring(v))
    end
  end
  if task.filter ~= nil and task.filter ~= "" then
    if type(task.filter) ~= "string" then error("filter must be an item name") end
    local name = items.parse(task.filter)
    if not (prototypes.item and prototypes.item[name]) then
      error("unknown item for the splitter filter: '" .. task.filter .. "'")
    end
  end
  if task.input_priority == nil and task.output_priority == nil and task.filter == nil then
    error("set_splitter needs at least one of input_priority, output_priority or filter")
  end
end

function M.set_splitter.tick(task)
  local c = companion.get()
  if not c then return gone() end

  local reached = approach.ensure(task, c, task.target, c.reach_distance)
  if type(reached) == "table" then return reached end
  if reached ~= "ok" then return nil end

  local e, pick_note = approach.find_entity_near(c, task.target)
  task._pick_note = pick_note
  if not e then
    return { status = "failed",
      detail = string.format("nothing at (%.1f, %.1f) to configure", task.target.x, task.target.y) }
  end
  if e.type ~= "splitter" then
    return { status = "failed", detail = "the " .. e.name .. " is not a splitter" }
  end

  if task.input_priority ~= nil then
    local ok = pcall(function() e.splitter_input_priority = task.input_priority end)
    if not ok then return { status = "failed", detail = "couldn't set the input priority" } end
  end
  if task.output_priority ~= nil then
    local ok = pcall(function() e.splitter_output_priority = task.output_priority end)
    if not ok then return { status = "failed", detail = "couldn't set the output priority" } end
  end
  if task.filter ~= nil then
    local ok
    if task.filter == "" then
      ok = pcall(function() e.splitter_filter = nil end)
    else
      local name, quality = items.parse(task.filter)
      ok = pcall(function() e.splitter_filter = { name = name, quality = quality } end)
      if not ok then ok = pcall(function() e.splitter_filter = name end) end
    end
    if not ok then return { status = "failed", detail = "couldn't set the splitter filter" } end
    -- a filter without an output side does nothing; the GUI defaults to left
    if task.filter ~= "" and e.splitter_output_priority == "none" then
      pcall(function() e.splitter_output_priority = "left" end)
    end
  end

  local filter_name
  pcall(function()
    local f = e.splitter_filter
    filter_name = f and (type(f) == "table" and (f.name and (f.name.name or f.name)) or tostring(f)) or nil
  end)
  local d = e.direction
  local summary = string.format("input priority %s, output priority %s, filter %s",
    side_text(e.splitter_input_priority, d), side_text(e.splitter_output_priority, d), filter_name or "none")
  provenance.record(e, "configured: " .. summary, task)
  return {
    status = "done",
    detail = string.format("set the splitter at (%.1f, %.1f): %s", e.position.x, e.position.y, summary),
  }
end

return M
