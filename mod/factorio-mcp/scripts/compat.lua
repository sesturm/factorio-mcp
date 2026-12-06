-- Small shims over Lua API differences between Factorio 2.0 and 2.1, so the
-- rest of the mod reads the same on both. Each helper tries the 2.1 name first
-- and falls back to the 2.0 one.
local M = {}

local function try(f)
  local ok, v = pcall(f)
  if ok then return v end
  return nil
end

-- The partner of an underground belt (2.1: underground_belt_neighbour; 2.0: neighbours).
function M.ug_partner(e)
  local ok, v = pcall(function() return e.underground_belt_neighbour end)
  if ok and v ~= nil then return v end
  -- 2.0: for an underground belt, neighbours is the partner entity (or nil)
  return try(function() return e.neighbours end)
end

-- Number of fluid boxes (2.1: fluids_count; 2.0: #fluidbox).
function M.fluid_count(e)
  local v = try(function() return e.fluids_count end)
  if type(v) == "number" then return v end
  return try(function() return #e.fluidbox end) or 0
end

-- The fluid in box i, or nil (2.1: get_fluid(i); 2.0: fluidbox[i]).
function M.fluid(e, i)
  local ok, v = pcall(function() return e.get_fluid(i) end)
  if ok then return v end
  return try(function() return e.fluidbox[i] end)
end

-- Name of the fluid box i holds, or else is filtered/locked to (a machine's
-- recipe fixes it while empty); nil for an empty, unfiltered box.
-- 2.1: get_fluid(i) / get_fluid_filter(i); 2.0: fluidbox[i] / fluidbox.get_filter(i) / get_locked_fluid(i).
function M.fluid_name(e, i)
  local f = M.fluid(e, i)
  if f and f.name then return f.name end
  local function name_of(v)
    if type(v) == "string" then return v end
    if v ~= nil then return try(function() return v.name end) end
    return nil
  end
  return name_of(try(function() return e.get_fluid_filter(i) end))
    or name_of(try(function() return e.fluidbox.get_filter(i) end))
    or name_of(try(function() return e.fluidbox.get_locked_fluid(i) end))
end

-- Pipe connections of box i (2.1: get_fluid_box_pipe_connections(i); 2.0: fluidbox.get_pipe_connections(i)).
function M.pipe_connections(e, i)
  local ok, v = pcall(function() return e.get_fluid_box_pipe_connections(i) end)
  if ok and v then return v end
  return try(function() return e.fluidbox.get_pipe_connections(i) end) or {}
end

-- The entity a pipe connection leads to (2.1: the entity itself; 2.0: a LuaFluidBox with .owner).
function M.connection_entity(pc)
  local t = pc and pc.target
  if not t then return nil end
  if try(function() return t.object_name end) == "LuaFluidBox" then return try(function() return t.owner end) end
  return t
end

-- Fuel categories of an item prototype as a set (2.1: fuel_categories list; 2.0: fuel_category).
function M.fuel_categories(proto)
  local set = {}
  local list = try(function() return proto.fuel_categories end)
  if type(list) == "table" then
    for k, v in pairs(list) do
      if type(k) == "string" then set[k] = true else set[v] = true end
    end
    return set
  end
  local one = try(function() return proto.fuel_category end)
  if one then set[one] = true end
  return set
end

-- True when the burner accepts this item as fuel.
function M.burner_accepts(burner_categories, proto)
  if not burner_categories then return false end
  for cat in pairs(M.fuel_categories(proto)) do
    if burner_categories[cat] then return true end
  end
  return false
end

-- Recipe categories as a list (2.1: categories; 2.0: category + additional_categories).
function M.recipe_categories(r)
  local list = try(function() return r.categories end)
  if type(list) == "table" then
    local out = {}
    for k, v in pairs(list) do out[#out + 1] = type(k) == "string" and k or v end
    return out
  end
  local out = {}
  local one = try(function() return r.category end)
  if one then out[1] = one end
  for _, extra in ipairs(try(function() return r.additional_categories end) or {}) do out[#out + 1] = extra end
  return out
end

-- True when a crafter with these crafting_categories (a set) can make the recipe.
function M.can_craft_category(crafting_categories, r)
  if not crafting_categories then return false end
  for _, cat in ipairs(M.recipe_categories(r)) do
    if crafting_categories[cat] then return true end
  end
  return false
end

-- The input inventory of an assembler or furnace.
function M.crafter_input(e)
  local d = defines.inventory
  local ids = { d.crafter_input, d.assembling_machine_input, d.furnace_source }
  for _, id in pairs(ids) do
    if id then
      local inv = try(function() return e.get_inventory(id) end)
      if inv then return inv end
    end
  end
  return nil
end

-- A train's interrupts (they live in the LuaSchedule; LuaTrain.schedule leaves
-- them out), or nil where the API has none. Returns the LuaSchedule too.
function M.train_interrupts(t)
  local ls = try(function() return t.get_schedule and t.get_schedule() end)
  if not ls then return nil, nil end
  local ok, list = pcall(function() return ls.get_interrupts() end)
  if not ok then return nil, nil end
  return list, ls
end

-- Write LuaTrain.schedule (records) without losing the train's interrupts:
-- in 2.1 that write clears them, so they are read first (or taken from
-- `interrupts` when the caller already changed them) and put back.
-- Returns the number of interrupts kept, the number the game refused back,
-- and true when the train has a LuaSchedule whose interrupts could not be
-- read (then nothing could be put back: unknown, not "none").
function M.write_train_schedule(t, schedule, interrupts)
  local ints, ls = interrupts, nil
  if ints == nil then ints, ls = M.train_interrupts(t) end
  local unknown = ints == nil and try(function() return t.get_schedule ~= nil end) == true
  t.schedule = schedule
  if not ints or #ints == 0 then return 0, 0, unknown end
  local ok = pcall(function()
    local fresh = try(function() return t.get_schedule() end) or ls or select(2, M.train_interrupts(t))
    fresh.set_interrupts(ints)
  end)
  if ok then return #ints, 0, false end
  return 0, #ints, false
end

return M
