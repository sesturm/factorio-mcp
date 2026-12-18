-- build_plan: place many entities in one task (docs/PROTOCOL.md "Building at
-- scale"). Walks within build reach of each step, places the item, then
-- optionally sets a recipe and inserts starter items — mirroring the exact
-- validation rules of the single-step place/set_recipe/insert actions
-- (scripts/actions/build.lua, scripts/actions/transfer.lua). A failed step is
-- recorded and skipped unless stop_on_error. Each step completes within a
-- single tick once in reach, so cancelling mid-plan never leaves a step
-- half-done.
local companion = require("scripts.companion")
local compat = require("scripts.compat")
local placement = require("scripts.placement")
local items = require("scripts.items")
local approach = require("scripts.actions.approach")
local craft = require("scripts.actions.craft")
local belts = require("scripts.belts")
local provenance = require("scripts.provenance")

local M = {}

local MAX_STEPS = 100
local MAX_FAILURES_LISTED = 5

-- 16-way direction numbers → names, for the provenance note (self-contained so
-- the offline tests need no `defines` stub for it).
local DIR_NAMES = {
  [0] = "north", [2] = "northeast", [4] = "east", [6] = "southeast",
  [8] = "south", [10] = "southwest", [12] = "west", [14] = "northwest",
}

-- ------------------------------------------------------------- validation

-- Returns nil when the step is well-formed, else a human-readable reason.
local function malformed(step)
  if type(step) ~= "table" then
    return 'each step must be an object like {"item":"transport-belt","position":{"x":1,"y":2}}'
  end
  if type(step.item) ~= "string" then
    return "item must be an item name string"
  end
  local p = step.position
  if type(p) ~= "table" or type(p.x) ~= "number" or type(p.y) ~= "number" then
    return "position must be {x, y} with numeric coordinates"
  end
  if step.direction ~= nil and type(step.direction) ~= "number" then
    return "direction must be a number (16-way: 0=N, 4=E, 8=S, 12=W)"
  end
  if step.entity ~= nil and type(step.entity) ~= "string" then
    return "entity must be an entity name string"
  end
  if step.recipe ~= nil and type(step.recipe) ~= "string" then
    return "recipe must be a recipe name string"
  end
  if step.underground_type ~= nil and step.underground_type ~= "input" and step.underground_type ~= "output" then
    return 'underground_type must be "input" (entrance) or "output" (exit)'
  end
  if step.insert ~= nil then
    if type(step.insert) ~= "table" then
      return 'insert must map item names to counts, e.g. {"coal":5}'
    end
    for name, count in pairs(step.insert) do
      if type(name) ~= "string" or type(count) ~= "number" or count < 1 then
        return "insert must map item names to positive counts"
      end
    end
  end
  return nil
end

-- Items one step consumes: 1, or what its entity takes to place when the
-- step names one (a curved rail takes 3 rail items, a half-diagonal 2).
local function step_cost(step)
  if not step.entity then return 1 end
  local ep = prototypes.entity[step.entity]
  local list
  pcall(function() list = ep and ep.items_to_place_this end)
  local base = items.parse(step.item)
  for _, it in ipairs(list or {}) do
    if it.name == base then return math.max(1, math.floor(it.count or 1)) end
  end
  return 1
end
M.step_cost = step_cost

function M.start(task)
  local c = companion.require_companion()
  if type(task.steps) ~= "table" or #task.steps == 0 then
    error('build_plan requires steps = a non-empty array like [{"item":"transport-belt","position":{"x":1,"y":2}}]')
  end
  if #task.steps > MAX_STEPS then
    error(string.format("build_plan takes at most %d steps (you sent %d) — split the plan into smaller batches",
      MAX_STEPS, #task.steps))
  end
  for i, step in ipairs(task.steps) do
    local why = malformed(step)
    if why then
      error(string.format("step %d is malformed: %s", i, why))
    end
    local ip = prototypes.item[(items.parse(step.item))]
    local ep = step.entity or (ip and ip.place_result and ip.place_result.name)
    if ep then
      local bad_dir = placement.check_direction(ep, step.direction)
      if bad_dir then error(string.format("step %d: %s", i, bad_dir)) end
    end
  end

  for _, step in ipairs(task.steps) do
    step.direction = math.floor(tonumber(step.direction) or 0) % 16
    step._cost = step_cost(step)
    -- Snap to the tile grid (not for blueprint steps, whose positions are exact).
    if not step.entity then
      local ip = prototypes.item[(items.parse(step.item))]
      local ep = ip and ip.place_result
      if ep then step.position = placement.snap(ep, step.position, step.direction) end
    end
    if step.insert ~= nil then
      -- {"coal":10} → sorted {name, count} list for deterministic messages.
      local list = {}
      for name, count in pairs(step.insert) do
        list[#list + 1] = { name = name, count = math.floor(count) }
      end
      table.sort(list, function(a, b) return a.name < b.name end)
      if #list > 0 then step._insert = list end
    end
  end

  -- Construction intent implies permission to prepare the placeable items.
  -- Queue missing, enabled hand-craft recipes once up front so the brain does
  -- not need a craft call for every drill, inserter or belt. Factorio's normal
  -- crafting queue handles craftable intermediates; anything unavailable is
  -- still reported precisely by the placement phase.
  task.auto_craft = task.auto_craft ~= false
  task._auto_crafted = 0
  if task.auto_craft then
    local needed = {}
    for _, step in ipairs(task.steps) do
      needed[step.item] = (needed[step.item] or 0) + (step._cost or 1)
    end
    local names = {}
    for name in pairs(needed) do names[#names + 1] = name end
    table.sort(names)
    for _, name in ipairs(names) do
      local base, quality = items.parse(name)
      local missing = needed[name] - items.count(c, name)
      local recipe = c.force.recipes[base]
      if quality == "normal" and missing > 0 and recipe and recipe.enabled then
        -- One craft can make several (transport-belt: 2), so craft only as
        -- many times as needed.
        local per = 1
        for _, prod in ipairs(recipe.products or {}) do
          if prod.name == base and (prod.amount or 0) > 0 then per = prod.amount end
        end
        local started = c.begin_crafting({ count = math.ceil(missing / per), recipe = recipe.name or name })
        task._auto_crafted = task._auto_crafted + started * per
      end
    end
  end
  task._waiting_for_crafts = task._auto_crafted > 0

  task.stop_on_error = task.stop_on_error == true
  task._index = 1
  task._placed = 0
  task._failures = {}
end

-- ------------------------------------------------------------ step pieces


-- Same rules as build.lua's set_recipe, applied to the freshly placed entity.
-- Returns nil on success, else a reason string. `task` (optional) gets the
-- change recorded in the entity's provenance.
local function apply_recipe(c, e, recipe_name, task)
  local r = c.force.recipes[recipe_name]
  if not r then
    return "unknown recipe: '" .. recipe_name .. "'"
  end
  if not r.enabled then
    return "recipe " .. recipe_name .. " isn't unlocked yet — research it first"
  end
  if e.type ~= "assembling-machine" then
    if e.type == "furnace" then
      return "the " .. e.name .. " is a furnace — it picks its recipe automatically from what you insert"
    end
    return "the " .. e.name .. " can't have a recipe set — only crafting machines can"
  end
  local ok, removed = pcall(e.set_recipe, recipe_name)
  if not ok then
    return string.format("couldn't set recipe %s on the %s — that machine probably can't craft it",
      recipe_name, e.name)
  end
  -- Anything the recipe change hands back goes to us; overflow spills.
  if type(removed) == "table" then
    for _, stack in ipairs(removed) do
      if stack.name and (stack.count or 0) > 0 then
        items.give(c, { name = stack.name, count = stack.count, quality = stack.quality }) -- overflow: ground, not belts
      end
    end
  end
  if task then provenance.record(e, "set recipe to " .. recipe_name, task) end
  return nil
end

M.apply_recipe = apply_recipe -- also used by the single place action

local function recipe_has_fluid(r)
  if not r then return false end
  for _, key in ipairs({ "ingredients", "products" }) do
    local list
    pcall(function() list = r[key] end)
    for _, x in ipairs(list or {}) do
      if x.type == "fluid" then return true end
    end
  end
  return false
end

local function dir_name(d) return DIR_NAMES[d] or tostring(d) end
M.dir_name = dir_name

-- The engine ignores the direction of an assembling machine without a fluid
-- recipe: create_entity leaves it facing north, and setting the recipe later
-- doesn't turn it (#24). Call this after the recipe is set: it applies `want`
-- again. Returns nil when the machine faces `want`; else (note, hard): hard
-- when it has a fluid recipe and still faces the wrong way, soft when it has
-- no fluid recipe (then its direction doesn't matter yet). Only assembling
-- machines (chemical plants included): other entities normalise their
-- direction on purpose (pipes, steam engines, rails).
local function ensure_direction(e, want)
  if want == nil or not e.valid or e.type ~= "assembling-machine" or e.direction == want then return nil end
  pcall(function() e.direction = want end)
  if e.direction == want then return nil end
  local r
  pcall(function() r = e.get_recipe() end)
  if not recipe_has_fluid(r) then
    return string.format("the %s at (%.1f, %.1f) faces %s, not %s — an assembling machine without a fluid "
      .. "recipe can't be turned (set_recipe with direction turns it once it gets one)",
      e.name, e.position.x, e.position.y, dir_name(e.direction), dir_name(want)), false
  end
  return string.format("it faces %s, not %s — turn it with rotate_entity", dir_name(e.direction), dir_name(want)), true
end
M.ensure_direction = ensure_direction

-- Same rules as transfer.insert: move each requested item from the companion
-- into the placed entity, removing exactly what was accepted. Returns a list
-- of problem strings (empty = everything went in).
local function insert_items(c, e, list)
  local problems = {}
  for _, it in ipairs(list) do
    if not prototypes.item[it.name] then
      problems[#problems + 1] = "no item called '" .. it.name .. "'"
    else
      -- handed out from the main inventory only: equipped guns, ammo,
      -- armor and trash stay with the character (#64)
      local have, unread = items.count_main(c, it.name)
      if not have then
        problems[#problems + 1] = string.format("its %s was not inserted (%s)", it.name, unread)
      else
        local label = items.entity_label(e)
        local n = math.min(it.count, have)
        local inserted = 0
        if n > 0 then
          inserted = e.insert({ name = it.name, count = n })
          if inserted > 0 then
            items.remove_from_main(c, it.name, inserted)
          end
        end
        if inserted < it.count then
          -- every limit that applied: a full building and a main-inventory
          -- shortfall (with what stays equipped) are both named
          local short = items.shortfall_note(c, it.name, have, it.count)
          local also = short and (" (" .. short .. ")") or ""
          if have == 0 then
            local kept = items.kept_note(c, it.name)
            problems[#problems + 1] = "I have no " .. it.name
              .. (kept and (" in my main inventory to insert (" .. kept .. ")") or " to insert")
          elseif inserted == 0 then
            problems[#problems + 1] = "the " .. label .. " wouldn't accept " .. it.name .. also
          elseif inserted < n then
            problems[#problems + 1] = string.format("the %s only took %d of %d %s%s",
              label, inserted, it.count, it.name, also)
          else
            local kept = items.kept_note(c, it.name)
            problems[#problems + 1] = string.format("only inserted %d of %d %s (that's all I had%s)",
              inserted, it.count, it.name, kept and ("; " .. kept) or "")
          end
        end
      end
    end
  end
  return problems
end
M.insert_items = insert_items

-- --------------------------------------------------------------- progress

-- `queued`: the job hasn't seen its crafts finish (they may have finished
-- meanwhile; an ending job tries to cancel the rest, which needs inventory
-- room), so their state is unknown
local function summary(task, queued)
  local s = string.format("placed %d/%d", task._placed, #task.steps)
  if task._auto_crafted > 0 then
    local n, plural = task._auto_crafted, task._auto_crafted ~= 1
    if queued then
      s = s .. string.format(" (%d building item%s %s queued for crafting to cover missing ones (state unknown when "
        .. "the job ended))", n, plural and "s" or "", plural and "were" or "was")
    else
      s = s .. string.format(" (prepared %d building item%s for missing ones)", n, plural and "s" or "")
    end
  end
  local f = task._failures
  if #f > 0 then
    local parts = {}
    for i = 1, math.min(#f, MAX_FAILURES_LISTED) do
      parts[#parts + 1] = string.format("step %d failed: %s", f[i].index, f[i].why)
    end
    s = s .. " — " .. table.concat(parts, "; ")
    if #f > MAX_FAILURES_LISTED then
      s = s .. string.format("; … and %d more failures", #f - MAX_FAILURES_LISTED)
    end
  end
  return s
end

-- What was done so far, for a job ended from outside its tick (the
-- step-out guard): placed, prepared, trees and rocks cleared; reads only.
-- nil while none of that happened.
function M.progress(task)
  if type(task._placed) ~= "number" or type(task._failures) ~= "table" then return nil end
  local cleared = type(task._cleared) == "number" and task._cleared or 0
  local prepared = type(task._auto_crafted) == "number" and task._auto_crafted or 0
  if task._placed == 0 and #task._failures == 0 and cleared == 0 and prepared == 0 then return nil end
  -- still waiting for its crafts: they are queued (M.stop tries to cancel
  -- them when the guard ends the job, which needs inventory room)
  local s = summary(task, task._waiting_for_crafts == true)
  if cleared > 0 then s = s .. string.format("; cleared %d trees/rocks in the way", cleared) end
  return s
end

-- Undergrounds this plan placed that ended up without a partner.
local function unpaired_note(task)
  local notes = {}
  for _, e in ipairs(task._undergrounds or {}) do
    if e.valid and not compat.ug_partner(e) and #notes < 3 then
      notes[#notes + 1] = string.format("the underground at (%.1f, %.1f) is an %s", e.position.x, e.position.y,
        belts.underground_note(e))
    end
  end
  return #notes > 0 and (" — warning: " .. table.concat(notes, "; ")) or ""
end

-- Machines that couldn't take their planned direction (no fluid recipe).
local function direction_note(task)
  local list = task._direction_notes or {}
  if #list == 0 then return "" end
  local s = " — note: " .. list[1]
  if #list > 1 then s = s .. string.format(" (and %d more like it)", #list - 1) end
  return s
end

local function finished(task)
  if task._placed == 0 then
    return { status = "failed", detail = summary(task) }
  end
  return { status = "done", detail = summary(task) .. unpaired_note(task) .. direction_note(task) }
end

-- Record the current step's outcome and move to the next. Returns the task
-- result when the plan is over (or stop_on_error tripped), else nil.
local function advance(task, ok, why)
  local i = task._index
  task._clear = nil -- a step's pending felling never carries over to the next step
  if not ok then
    task._failures[#task._failures + 1] = { index = i, why = why }
  end
  task._index = i + 1
  if not ok and task.stop_on_error then
    return { status = "failed", detail = summary(task) .. " — stopped at the first failure (stop_on_error)" }
  end
  if task._index > #task.steps then
    return finished(task)
  end
  return nil
end

-- ------------------------------------------------------------------- tick

function M.tick(task)
  local c = companion.get()
  if not c then
    return { status = "failed", detail = summary(task) .. " — the companion character is gone" }
  end

  if task._waiting_for_crafts then
    if c.crafting_queue_size > 0 then return nil end
    task._waiting_for_crafts = false
  end

  local step = task.steps[task._index]
  if not step then return finished(task) end

  -- Checks that walking can never fix (mirrors place.start, which also runs
  -- before any walking): unknown item, unplaceable item, none in inventory.
  local item_name, item_quality = items.parse(step.item)
  local proto = prototypes.item[item_name]
  if not proto then
    return advance(task, false, "no item called '" .. step.item .. "'")
  end
  local place_result = proto.place_result
  if not place_result then
    return advance(task, false, step.item .. " is not a placeable item")
  end
  local cost = step._cost or 1
  local have = items.count(c, step.item)
  if have == 0 then
    return advance(task, false, "I don't have any " .. step.item .. " left in my inventory")
  end
  if have < cost then
    return advance(task, false, string.format("a %s takes %d %s and I have only %d left",
      step.entity or step.item, cost, step.item, have))
  end

  local reached = approach.ensure(task, c, step.position, c.build_distance)
  if type(reached) == "table" then
    return advance(task, false, reached.detail)
  end
  if reached ~= "ok" then return nil end

  -- step.entity overrides the item's place_result: one item can place several
  -- entities (the rail item also places curved segments — blueprint builds
  -- must create the exact entity the print recorded).
  local entity_name = step.entity or place_result.name
  if step.entity and not prototypes.entity[step.entity] then
    return advance(task, false, "no entity called '" .. step.entity .. "'")
  end

  local aside = approach.step_aside(task, c,
    placement.footprint(prototypes.entity[entity_name], step.position, step.direction))
  if type(aside) == "table" then
    return advance(task, false, aside.detail)
  end
  if aside ~= "ok" then return nil end

  -- fell trees/rocks in the footprint first (vanilla hand-mining time each)
  -- Another character in the footprint: checked before each clearing step
  -- (every tick, ahead of clear_natural) and again right before placing.
  -- One already there fails the step before anything is felled; one that
  -- walks in while trees are felled fails it at the next check, and what
  -- was felled stays felled.
  local early = placement.character_in_way(c, entity_name, step.position, step.direction)
  if early then
    return advance(task, false, string.format("can't place %s at (%.1f, %.1f) — %s",
      step.item, step.position.x, step.position.y, early))
  end

  local clear = placement.clear_natural(task, c, entity_name, step.position, step.direction)
  if type(clear) == "table" then return advance(task, false, clear.detail) end
  if clear ~= "ok" then return nil end

  -- never place over one of our buildings unless asked (it would be destroyed with its contents)
  local occ, occ_items = placement.occupant(c, entity_name, step.position, step.direction)
  if occ and not step.fast_replace then
    return advance(task, false, string.format("the %s at (%.1f, %.1f)%s is in the way — deconstruct it first, or "
      .. "set fast_replace on the step", occ.name, occ.position.x, occ.position.y,
      occ_items > 0 and string.format(" holding %d items", occ_items) or ""))
  end

  -- Another character in the footprint: the game won't build on it; name
  -- who it is (#82). Same tick as create_entity below.
  local in_way = placement.character_in_way(c, entity_name, step.position, step.direction)
  if in_way then
    return advance(task, false, string.format("can't place %s at (%.1f, %.1f) — %s",
      step.item, step.position.x, step.position.y, in_way))
  end

  local can_place = c.surface.can_place_entity({
    name = entity_name,
    position = step.position,
    direction = step.direction,
    force = c.force,
    build_check_type = defines.build_check_type.manual,
  })
  if not can_place then
    return advance(task, false, string.format("can't place %s at (%.1f, %.1f) — %s",
      step.item, step.position.x, step.position.y, placement.explain(c, entity_name, step.position, step.direction)))
  end

  local built = c.surface.create_entity({
    name = entity_name,
    position = step.position,
    direction = step.direction,
    force = c.force,
    quality = item_quality,
    type = step.underground_type, -- underground belts: "input" (entrance) or "output" (exit)
    raise_built = true,
    fast_replace = occ ~= nil and step.fast_replace == true or nil,
    character = (occ ~= nil and step.fast_replace == true) and c or nil,
  })
  if not built then
    return advance(task, false, string.format(
      "placing %s at (%.1f, %.1f) failed unexpectedly — try a slightly different spot",
      step.item, step.position.x, step.position.y))
  end
  c.remove_item(items.spec(step.item, cost))
  task._placed = task._placed + 1
  provenance.record(built, "placed" .. (DIR_NAMES[step.direction] and (" facing " .. DIR_NAMES[step.direction]) or ""), task)
  if built.valid and built.type == "underground-belt" then
    task._undergrounds = task._undergrounds or {}
    table.insert(task._undergrounds, built)
  end

  -- Optional follow-ups on the entity we just placed.
  local issues = {}
  if not built.valid then
    issues[#issues + 1] = "the placed entity vanished immediately (another mod removed it?)"
  else
    if step.recipe then
      local why = apply_recipe(c, built, step.recipe, task)
      if why then issues[#issues + 1] = why end
    end
    -- after the recipe: only then does an assembling machine take its direction
    local note, hard = ensure_direction(built, step.direction)
    if note and hard then
      issues[#issues + 1] = note
      -- don't load a machine that faces the wrong way: the items stay with me
      if step._insert then issues[#issues + 1] = "its items were not inserted" end
    elseif note then
      task._direction_notes = task._direction_notes or {}
      table.insert(task._direction_notes, note)
    end
    if step._insert and not (note and hard) then
      local problems = insert_items(c, built, step._insert)
      for _, p in ipairs(problems) do issues[#issues + 1] = p end
    end
  end
  if #issues > 0 then
    return advance(task, false, string.format("placed the %s, but %s",
      step.item, table.concat(issues, "; ")))
  end
  return advance(task, true)
end

-- Cancelled while its missing items were still being crafted: cancel those
-- crafts too (their ingredients are refunded).
function M.stop(task)
  if task._waiting_for_crafts then
    craft.cancel_queue(companion.get())
  end
end

return M
