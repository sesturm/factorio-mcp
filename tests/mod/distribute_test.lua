-- Offline tests for distribute (#58): one job spreads an item over matching
-- buildings of the character's force in an area. External behaviour only:
-- given a stubbed world (targets, their inventories, the character's
-- inventory and position) the job's result and what each target holds.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

_G.defines = {
  inventory = { fuel = 1, burnt_result = 2, furnace_source = 3, furnace_result = 4, turret_ammo = 5,
    assembling_machine_input = 6, chest = 7, lab_input = 8, artillery_turret_ammo = 9, car_ammo = 10,
    car_trunk = 11, cargo_wagon = 12 },
}
_G.prototypes = {
  item = {
    coal = { name = "coal", type = "item", fuel_value = 4e6, fuel_category = "chemical" },
    wood = { name = "wood", type = "item", fuel_value = 2e6, fuel_category = "chemical" },
    ["uranium-fuel-cell"] = { name = "uranium-fuel-cell", type = "item", fuel_value = 8e9, fuel_category = "nuclear" },
    ["iron-ore"] = { name = "iron-ore", type = "item", fuel_value = 0 },
    ["firearm-magazine"] = { name = "firearm-magazine", type = "ammo", fuel_value = 0 },
  },
  entity = { boiler = {}, ["stone-furnace"] = {}, ["electric-furnace"] = {}, ["gun-turret"] = {},
    ["nuclear-oven"] = {} },
  quality = { normal = {} },
}
_G.game = { tick = 0 }

-- An inventory that accepts some items up to a total capacity. take_max
-- models the game accepting less than offered per insert.
local function make_inv(accepts, cap, contents, take_max)
  local inv = { items = contents or {}, cap = cap or 100, inserts = 0 }
  local function total()
    local n = 0
    for _, c in pairs(inv.items) do n = n + c end
    return n
  end
  local function nm(x) return type(x) == "table" and x.name or x end
  function inv.get_item_count(x) return inv.items[nm(x)] or 0 end
  function inv.can_insert(spec) return accepts[nm(spec)] == true and total() < inv.cap end
  function inv.insert(spec)
    if not inv.can_insert(spec) then return 0 end
    local n = math.min(spec.count or 1, inv.cap - total(), take_max or math.huge)
    inv.items[spec.name] = (inv.items[spec.name] or 0) + n
    inv.inserts = inv.inserts + 1
    return n
  end
  function inv.count_empty_stacks() return total() < inv.cap and 1 or 0 end
  function inv.is_empty() return total() == 0 end
  function inv.get_contents()
    local out = {}
    for n, c in pairs(inv.items) do if c > 0 then out[#out + 1] = { name = n, count = c } end end
    return out
  end
  return inv
end

local PLAYER, ENEMY, NEUTRAL = { name = "player" }, { name = "enemy" }, { name = "neutral" }
local SURFACE = { index = 1, name = "nauvis" } -- the character's surface (search added below)
local OTHER_SURFACE = { index = 2, name = "elsewhere" }
local slow_walk = false   -- the walker never arrives (it keeps walking)
local char_gone = false   -- companion.get() finds no character

local function entity(o)
  local e = { valid = true, name = o.name, type = o.type, force = o.force or PLAYER,
    position = { x = o.x, y = o.y }, _invs = {}, surface = SURFACE }
  e.bounding_box = { left_top = { x = o.x - 1, y = o.y - 1 }, right_bottom = { x = o.x + 1, y = o.y + 1 } }
  if o.fuel_categories then
    e._invs[defines.inventory.fuel] = make_inv(o.fuel_accepts or {}, o.fuel_cap or 50, o.fuel, o.take_max)
    e.burner = { fuel_categories = o.fuel_categories, inventory = e._invs[defines.inventory.fuel] }
  end
  if o.input then e._invs[o.input] = make_inv(o.input_accepts or {}, o.input_cap or 50, o.input_contents) end
  function e.get_fuel_inventory() return e._invs[defines.inventory.fuel] end
  function e.get_inventory(i) return e._invs[i] end
  return e
end

local function boiler(x, y, coal, extra)
  local o = { name = "boiler", type = "boiler", x = x, y = y, fuel_categories = { chemical = true },
    fuel_accepts = { coal = true, wood = true }, fuel = coal and { coal = coal } or {} }
  for k, v in pairs(extra or {}) do o[k] = v end
  return entity(o)
end

local function holds(e, item) return e._invs[defines.inventory.fuel] and e._invs[defines.inventory.fuel].items[item] or 0 end

-- the world -----------------------------------------------------------------
local world = {}
local unknown_x = 1000 -- chunks at x >= this are unexplored
local unreachable = {} -- "x,y" -> true: the walker never gets there
local unreachable_why -- the walker's failure text there (default "no path")
local walk_log = {}    -- every walk.begin goal, in order

local function in_filter(e, f)
  if f.force and e.force.name ~= f.force.name then return false end
  if f.name and e.name ~= f.name then return false end
  if f.type and e.type ~= f.type then return false end
  if f.area then
    local a = f.area
    local x1, y1 = a[1][1] or a[1].x, a[1][2] or a[1].y
    local x2, y2 = a[2][1] or a[2].x, a[2][2] or a[2].y
    if e.position.x < x1 or e.position.x > x2 or e.position.y < y1 or e.position.y > y2 then return false end
  end
  if f.position and f.radius then
    local dx, dy = e.position.x - f.position.x, e.position.y - f.position.y
    if dx * dx + dy * dy > f.radius * f.radius then return false end
  end
  return true
end

local char_items = {} -- the character's MAIN inventory
local char_ammo = {}  -- its gun ammo slots (never handed out)
local find_error = nil -- when set, find_entities_filtered raises it

-- The main inventory as one stack per item (items.move walks stacks).
local function main_inventory()
  local names = {}
  for n, k in pairs(char_items) do if k > 0 then names[#names + 1] = n end end
  table.sort(names)
  local function stack(n)
    return setmetatable({}, {
      __index = function(_, k)
        if k == "valid_for_read" then return (char_items[n] or 0) > 0 end
        if k == "name" then return n end
        if k == "count" then return char_items[n] or 0 end
        if k == "clear" then return function() char_items[n] = 0 end end
        return nil
      end,
      __newindex = function(_, k, v) if k == "count" then char_items[n] = v end end,
    })
  end
  return setmetatable({
    get_item_count = function(x) return char_items[type(x) == "table" and x.name or x] or 0 end,
  }, {
    __len = function() return #names end,
    __index = function(_, i) if type(i) == "number" and names[i] then return stack(names[i]) end end,
  })
end

SURFACE.find_entities_filtered = function(f)
  if find_error then error(find_error) end
  local out = {}
  for _, e in ipairs(world) do
    if e.valid and e.surface == SURFACE and in_filter(e, f) then out[#out + 1] = e end
  end
  return out
end

local character
character = {
  valid = true, name = "character", type = "character", force = PLAYER,
  position = { x = 0, y = 0 }, reach_distance = 3,
  surface = SURFACE,
  get_main_inventory = function() return main_inventory() end,
  -- like LuaControl: counts every inventory, gun ammo included
  get_item_count = function(x)
    local n = type(x) == "table" and x.name or x
    return (char_items[n] or 0) + (char_ammo[n] or 0)
  end,
  remove_item = function(spec)
    local n = math.min(spec.count, char_items[spec.name] or 0)
    char_items[spec.name] = (char_items[spec.name] or 0) - n
    local rest = math.min(spec.count - n, char_ammo[spec.name] or 0)
    char_ammo[spec.name] = (char_ammo[spec.name] or 0) - rest
    return n + rest
  end,
}
character.walking_state = {}

package.loaded["scripts.companion"] = {
  require_companion = function() return character end,
  get = function() if char_gone then return nil end return character end,
  context = function() return "Tester" end,
}
_G.storage = { tasks = { by_companion = {} } }
package.loaded["scripts.placement"] = {}
package.loaded["scripts.vision"] = {
  check_walk_goal = function() end,
  -- models the rule: entities on unexplored chunks are not known
  filter_known = function(list)
    local out = {}
    for _, e in ipairs(list) do if e.valid and e.position.x < unknown_x then out[#out + 1] = e end end
    return out
  end,
}
package.loaded["scripts.actions.walk"] = {
  begin = function(state, c, goal)
    state.goal = { x = goal.x, y = goal.y }
    walk_log[#walk_log + 1] = string.format("%g,%g", goal.x, goal.y)
  end,
  step = function(state, c)
    if slow_walk then return nil end
    if unreachable[string.format("%g,%g", state.goal.x, state.goal.y)] then
      return { failed = unreachable_why or "no path" }
    end
    c.position = { x = state.goal.x, y = state.goal.y }
    return "arrived"
  end,
}

local distribute = require("scripts.actions.distribute")

local function reset(entities, items)
  world = entities
  char_items = items or {}
  char_ammo = {}
  find_error = nil
  storage.tasks.by_companion = {}
  character.position = { x = 0, y = 0 }
  unreachable = {}
  unreachable_why = nil
  slow_walk, char_gone = false, false
  walk_log = {}
end

local function run(task, between)
  task.type = "distribute"
  local ok, err = pcall(distribute.start, task)
  if not ok then return { status = "refused", detail = tostring(err) } end
  if between then between(task) end
  for _ = 1, 2000 do
    local r = distribute.tick(task)
    if r then return r end
  end
  return { status = "hung", detail = "no result after 2000 ticks" }
end

local function area(r) return { center = { x = 0, y = 0 }, radius = r or 60 } end
local function has(s, sub) return s and s:find(sub, 1, true) ~= nil end

-- 1. even split, the remainder to the least-filled -------------------------
do
  local a, b, c = boiler(20, 0, 0), boiler(40, 0, 2), boiler(60, 0, 1)
  reset({ a, b, c }, { coal = 100 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(70), count = 10 })
  check(r.status == "done", "count: job done (" .. tostring(r.detail) .. ")")
  check(holds(a, "coal") == 4 and holds(b, "coal") == 5 and holds(c, "coal") == 4,
    "count: 10 split 3/3/3, the remainder to the one holding least")
  check(char_items.coal == 90, "count: exactly 10 left the character")
  check(has(r.detail, "inserted 10 of 10 coal") and not has(r.detail, "PARTIAL"), "count: report is complete")
  check(has(r.detail, "boiler (20.0, 0.0) 4"), "count: report lists per target what went in")
end

-- 2. fill_to counts what each target holds ---------------------------------
do
  local a, b, c = boiler(10, 0, 0), boiler(20, 0, 3), boiler(30, 0, 10)
  reset({ a, b, c }, { coal = 50 })
  local r = run({ item = "coal", entity_type = "boiler", area = area(), fill_to = 5 })
  check(r.status == "done", "fill_to: done")
  check(holds(a, "coal") == 5 and holds(b, "coal") == 5 and holds(c, "coal") == 10, "fill_to: tops up to 5, never takes")
  check(char_items.coal == 43, "fill_to: 7 used")
  check(has(r.detail, "already at fill_to (1): boiler (30.0, 0.0)"), "fill_to: target at level named")
end

-- 2b. fill_to counts at the moment of action: an inserter fed one target
-- meanwhile, another burned some; both end at fill_to and nothing is "short"
do
  local a, b = boiler(10, 0, 5), boiler(20, 0, 5)
  reset({ a, b }, { coal = 50 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(), fill_to = 20 }, function()
    a._invs[defines.inventory.fuel].items.coal = 6 -- an inserter added one
    b._invs[defines.inventory.fuel].items.coal = 4 -- one burned
  end)
  check(holds(a, "coal") == 20 and holds(b, "coal") == 20, "fill_to live: both end at exactly 20")
  check(char_items.coal == 20, "fill_to live: 30 used (14 + 16)")
  check(r.status == "done" and not has(r.detail, "PARTIAL") and not has(r.detail, "Short"),
    "fill_to live: not reported as short (" .. tostring(r.detail) .. ")")
  check(has(r.detail, "inserted 30 of 30 coal"), "fill_to live: the need counted at each visit")
end

-- 3. short inventory scaled evenly and reported as partial ------------------
do
  local a, b, c = boiler(10, 0, 0), boiler(20, 0, 0), boiler(30, 0, 0)
  reset({ a, b, c }, { coal = 10 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(), count = 30 })
  check(r.status == "done", "short count: done")
  check(holds(a, "coal") + holds(b, "coal") + holds(c, "coal") == 10, "short count: all 10 handed out")
  local mn = math.min(holds(a, "coal"), holds(b, "coal"), holds(c, "coal"))
  local mx = math.max(holds(a, "coal"), holds(b, "coal"), holds(c, "coal"))
  check(mn == 3 and mx == 4, "short count: spread evenly (3/3/4)")
  check(has(r.detail, "PARTIAL") and has(r.detail, "Short by 20"), "short count: partial with the missing total")
  check(has(r.detail, "you held only 10") and not has(r.detail, " got "),
    "short count: says the items ran out; nobody got less than its planned share")
end
do
  -- fill_to with too little: needs 10, 10, 2 from 9 held -> 4/3/2 (equal, capped by need)
  local a, b, c = boiler(10, 0, 0), boiler(20, 0, 0), boiler(30, 0, 8)
  reset({ a, b, c }, { coal = 9 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(), fill_to = 10 })
  check(holds(a, "coal") == 4 and holds(b, "coal") == 3 and holds(c, "coal") == 10,
    "short fill_to: equal shares capped by need (4/3/+2)")
  check(char_items.coal == 0 and has(r.detail, "PARTIAL") and has(r.detail, "Short by 13"),
    "short fill_to: partial, 13 missing")
end

-- 4. targets that do not accept the item are skipped with the reason --------
do
  local good = boiler(10, 0, 0)
  local oven = entity({ name = "nuclear-oven", type = "furnace", x = 20, y = 0, fuel_categories = { nuclear = true },
    fuel_accepts = { ["uranium-fuel-cell"] = true }, input = defines.inventory.furnace_source,
    input_accepts = { ["iron-ore"] = true } })
  local electric = entity({ name = "electric-furnace", type = "furnace", x = 30, y = 0,
    input = defines.inventory.furnace_source, input_accepts = { ["iron-ore"] = true } })
  local stone = entity({ name = "stone-furnace", type = "furnace", x = 40, y = 0, fuel_categories = { chemical = true },
    fuel_accepts = { coal = true }, input = defines.inventory.furnace_source, input_accepts = { ["iron-ore"] = true } })
  reset({ good, oven, electric, stone }, { coal = 20 })
  local r = run({ item = "coal", entity_type = "furnace", area = area(), count = 20 })
  check(r.status == "done" and holds(stone, "coal") == 20, "accept: the only accepting furnace gets all 20")
  check(holds(oven, "coal") == 0 and electric._invs[defines.inventory.furnace_source].items.coal == nil,
    "accept: nothing into the nuclear or electric furnace")
  check(has(r.detail, "wrong fuel category (1): nuclear-oven (20.0, 0.0)"), "accept: wrong fuel category named")
  check(has(r.detail, "does not accept (1): electric-furnace (30.0, 0.0)"), "accept: no matching slot named")
  check(holds(good, "coal") == 0, "accept: the boiler is not a furnace, untouched")
  -- ore into the input of every furnace
  reset({ electric, stone }, { ["iron-ore"] = 4 })
  r = run({ item = "iron-ore", entity_type = "furnace", area = area(), count = 4 })
  check(electric._invs[defines.inventory.furnace_source].items["iron-ore"] == 2
    and stone._invs[defines.inventory.furnace_source].items["iron-ore"] == 2, "accept: ore goes into the input")
  -- none accepts: the up-front query refuses ...
  reset({ boiler(10, 0, 0) }, { ["uranium-fuel-cell"] = 5 })
  local ok, err = pcall(distribute.plan, { item = "uranium-fuel-cell", entity_name = "boiler", area = area(), count = 5 })
  check(not ok and has(tostring(err), "none of the 1 matching") and has(tostring(err), "wrong fuel category"),
    "accept: the plan query refuses when no target accepts (" .. tostring(err) .. ")")
  -- ... the job (queued behind others) ends with its normal report
  r = run({ item = "uranium-fuel-cell", entity_name = "boiler", area = area(), count = 5 })
  check(r.status == "failed" and has(r.detail, "Skipped: wrong fuel category (1): boiler (10.0, 0.0)")
    and has(r.detail, "inserted 0 of 5") and has(r.detail, "5 not delivered"),
    "accept: at job start none accepting ends with the report and its cause ("
    .. tostring(r.detail) .. ")")
end

-- 5. ammunition into turrets ------------------------------------------------
do
  local t1 = entity({ name = "gun-turret", type = "ammo-turret", x = 10, y = 0, input = defines.inventory.turret_ammo,
    input_accepts = { ["firearm-magazine"] = true }, input_contents = { ["firearm-magazine"] = 5 } })
  local t2 = entity({ name = "gun-turret", type = "ammo-turret", x = 20, y = 0, input = defines.inventory.turret_ammo,
    input_accepts = { ["firearm-magazine"] = true } })
  reset({ t1, t2 }, { ["firearm-magazine"] = 40 })
  local r = run({ item = "firearm-magazine", entity_type = "ammo-turret", area = area(), fill_to = 10 })
  check(r.status == "done" and t1._invs[defines.inventory.turret_ammo].items["firearm-magazine"] == 10
    and t2._invs[defines.inventory.turret_ammo].items["firearm-magazine"] == 10, "ammo: turrets filled to 10")
end

-- 5b. inventory indices are per entity kind: the turret ammo index of an
-- assembler is one of its own inventories, never an ammo slot
do
  local asm = entity({ name = "gun-turret", type = "assembling-machine", x = 10, y = 0 })
  asm._invs[defines.inventory.turret_ammo] = make_inv({ ["firearm-magazine"] = true }, 50) -- e.g. its output
  reset({ asm }, { ["firearm-magazine"] = 10 })
  local r = run({ item = "firearm-magazine", entity_type = "assembling-machine", area = area(), count = 4 })
  check(r.status == "failed" and has(r.detail, "does not accept (1)")
    and asm._invs[defines.inventory.turret_ammo].items["firearm-magazine"] == nil,
    "ammo: an assembler's same-numbered inventory is not an ammo slot (" .. tostring(r.detail) .. ")")
end

-- 5c. Factorio 2.1 names the crafter input crafter_input (furnace_source and
-- assembling_machine_input are gone)
do
  local inv = defines.inventory
  local saved = { inv.furnace_source, inv.assembling_machine_input }
  inv.crafter_input, inv.furnace_source, inv.assembling_machine_input = 20, nil, nil
  local f = entity({ name = "electric-furnace", type = "furnace", x = 10, y = 0, input = 20,
    input_accepts = { ["iron-ore"] = true } })
  local m = entity({ name = "electric-furnace", type = "assembling-machine", x = 20, y = 0, input = 20,
    input_accepts = { ["iron-ore"] = true } })
  reset({ f, m }, { ["iron-ore"] = 6 })
  local r = run({ item = "iron-ore", entity_name = "electric-furnace", area = area(), count = 6 })
  check(r.status == "done" and f._invs[20].items["iron-ore"] == 3 and m._invs[20].items["iron-ore"] == 3,
    "2.1: ore goes into crafter_input (" .. tostring(r.detail) .. ")")
  inv.crafter_input, inv.furnace_source, inv.assembling_machine_input = nil, saved[1], saved[2]
end

-- 6. recheck at the moment of action ----------------------------------------
do
  local a, b, c = boiler(10, 0, 0), boiler(20, 0, 0), boiler(30, 0, 0)
  reset({ a, b, c }, { coal = 30 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(), count = 30 }, function()
    b.valid = false -- removed after the plan, before the visit
  end)
  check(r.status == "done" and holds(a, "coal") == 10 and holds(c, "coal") == 20,
    "recheck: the removed one's share goes to the target not yet visited")
  check(has(r.detail, "gone (1): boiler (20.0, 0.0)"), "recheck: removed target skipped as gone")
  check(char_items.coal == 0 and not has(r.detail, "PARTIAL"), "recheck: everything delivered, not partial")
  check(walk_log[2] ~= "20,0", "recheck: no walk to a removed target")
end
do
  local a, b = boiler(10, 0, 0), boiler(20, 0, 0)
  reset({ a, b }, { coal = 20 })
  local task = { type = "distribute", item = "coal", entity_name = "boiler", area = area(), count = 20 }
  distribute.start(task)
  local r
  for _ = 1, 50 do
    -- change the second boiler while the character stands at the first
    if character.position.x == 10 then b.force = ENEMY end
    r = distribute.tick(task)
    if r then break end
  end
  check(r and r.status == "done" and holds(b, "coal") == 0 and has(r.detail, "not ours (1): boiler (20.0, 0.0)"),
    "recheck: a target that changed force mid-job is skipped as not ours")
end
do
  local a, b = boiler(10, 0, 0), boiler(20, 0, 0, { fuel_cap = 50 })
  reset({ a, b }, { coal = 20, wood = 0 })
  local task = { type = "distribute", item = "coal", entity_name = "boiler", area = area(), count = 20 }
  distribute.start(task)
  local r
  for _ = 1, 50 do
    if character.position.x == 10 then b._invs[defines.inventory.fuel].items.wood = 50 end -- filled meanwhile
    r = distribute.tick(task)
    if r then break end
  end
  check(r and holds(b, "coal") == 0 and has(r.detail, "occupied (wood) (1): boiler (20.0, 0.0)"),
    "recheck: a slot taken by another item meanwhile is occupied, not full (" .. tostring(r and r.detail) .. ")")
end

-- 7. unreachable target: bounded attempts, the job still ends --------------
do
  local a, b, c = boiler(10, 0, 0), boiler(20, 0, 0), boiler(30, 0, 0)
  reset({ a, b, c }, { coal = 30 })
  unreachable["20,0"] = true
  local r = run({ item = "coal", entity_name = "boiler", area = area(), count = 30 })
  local tries = 0
  for _, g in ipairs(walk_log) do if g == "20,0" then tries = tries + 1 end end
  check(r.status == "done", "unreachable: the job ends (" .. r.status .. ")")
  check(tries == distribute.APPROACH_ATTEMPTS and tries >= 1, "unreachable: tried a bounded number of times")
  check(has(r.detail, "unreachable (1): boiler (20.0, 0.0)"), "unreachable: skipped with the reason")
  check(holds(a, "coal") == 10 and holds(c, "coal") == 20, "unreachable: the others served, its share moved on")
end
do
  -- every target unreachable: the job still ends, failed, with the reasons
  local a = boiler(10, 0, 0)
  reset({ a }, { coal = 5 })
  unreachable["10,0"] = true
  local r = run({ item = "coal", entity_name = "boiler", area = area(), count = 5 })
  check(r.status == "failed" and has(r.detail, "unreachable (1)") and has(r.detail, "inserted 0 of 5 coal"),
    "all skipped: the job fails with one result naming the reasons")
end

do -- the walk's bound after holds by the step-out guard (#108): skipped as unreachable, the job goes on
  local a, b, c = boiler(10, 0, 0), boiler(20, 0, 0), boiler(30, 0, 0)
  reset({ a, b, c }, { coal = 30 })
  unreachable["20,0"] = true
  unreachable_why = "kept stepping out of fire or acid: the walk started over 9 times since it last got closer, and none of these starts was at least 0.5 tiles closer to its goal than its closest earlier start"
  local r = run({ item = "coal", entity_name = "boiler", area = area(), count = 30 })
  check(r.status == "done" and has(r.detail, "unreachable (1): boiler (20.0, 0.0)"),
    "step-out bound: the target is skipped as unreachable (" .. tostring(r.detail) .. ")")
  check(holds(a, "coal") == 10 and holds(c, "coal") == 20, "step-out bound: the others are served")
end

-- 8. only our own force ------------------------------------------------------
do
  local mine_b = boiler(10, 0, 0)
  local enemy_b = boiler(20, 0, 0) enemy_b.force = ENEMY
  local neutral_b = boiler(30, 0, 0) neutral_b.force = NEUTRAL
  reset({ mine_b, enemy_b, neutral_b }, { coal = 9 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(), count = 9 })
  check(holds(mine_b, "coal") == 9 and holds(enemy_b, "coal") == 0 and holds(neutral_b, "coal") == 0,
    "force: only our boiler gets coal")
  check(not has(r.detail, "20.0, 0.0") and not has(r.detail, "30.0, 0.0"), "force: others never even named")
  reset({ enemy_b }, { coal = 9 })
  r = run({ item = "coal", entity_name = "boiler", area = area(), count = 9 })
  check(r.status == "refused" and has(r.detail, "no boiler of your force"), "force: only foreign ones = refused")
end

-- 9. vision: unexplored ground is not searched --------------------------------
do
  -- both inside the same search circle, on either side of the explored edge
  local known, unknown = boiler(unknown_x - 10, 0, 0), boiler(unknown_x + 10, 0, 0)
  reset({ known, unknown }, { coal = 10 })
  local r = run({ item = "coal", entity_name = "boiler", area = { center = { x = unknown_x, y = 0 }, radius = 50 },
    count = 10 })
  check(holds(known, "coal") == 10 and holds(unknown, "coal") == 0, "vision: unexplored targets are not targets")
  check(not has(r.detail, "1010.0"), "vision: the unexplored one is never named")
end

-- 10. the cap of 100 targets ---------------------------------------------------
do
  local many = {}
  for i = 1, 101 do many[i] = boiler(i, 0, 0) end
  reset(many, { coal = 500 })
  local r = run({ item = "coal", entity_name = "boiler", area = { x1 = 0, y1 = -1, x2 = 200, y2 = 1 }, count = 101 })
  check(r.status == "refused" and has(r.detail, "101 matching") and has(r.detail, "at most 100"),
    "cap: 101 targets refused (" .. tostring(r.detail) .. ")")
  check(char_items.coal == 500 and #walk_log == 0, "cap: nothing moved, no walk")
  many[101] = nil
  reset(many, { coal = 500 })
  r = run({ item = "coal", entity_name = "boiler", area = { x1 = 0, y1 = -1, x2 = 200, y2 = 1 }, count = 100 })
  check(r.status == "done" and char_items.coal == 400, "cap: exactly 100 are served")
end

-- 11. the game accepting less than offered is reported truthfully -------------
do
  local a = boiler(10, 0, 0, { take_max = 2 })
  reset({ a }, { coal = 5 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(), count = 5 })
  check(holds(a, "coal") == 2 and char_items.coal == 3, "accepts less: only what went in left the character")
  check(has(r.detail, "inserted 2 of 5 coal") and has(r.detail, "PARTIAL") and has(r.detail, "got 2 of 5"),
    "accepts less: the report says 2, not 5")
end

-- 12. up-front refusals --------------------------------------------------------
do
  reset({ boiler(10, 0, 0) }, { coal = 0 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(), count = 5 })
  check(r.status == "refused" and has(r.detail, "you hold no coal"), "refuse: nothing held")
  reset({ boiler(10, 0, 0) }, { coal = 5 })
  r = run({ item = "coal", entity_name = "boiler", area = area(), count = 5, fill_to = 5 })
  check(r.status == "refused" and has(r.detail, "exactly one of count or fill_to"), "refuse: both modes")
  r = run({ item = "coal", entity_name = "boiler", area = area() })
  check(r.status == "refused" and has(r.detail, "exactly one of count or fill_to"), "refuse: no mode")
  r = run({ item = "coal", area = area(), count = 5 })
  check(r.status == "refused" and has(r.detail, "entity_name or entity_type"), "refuse: no building filter")
  r = run({ item = "coal", entity_name = "boiler", entity_type = "boiler", area = area(), count = 5 })
  check(r.status == "refused" and has(r.detail, "entity_name or entity_type"), "refuse: both filters")
  r = run({ item = "coal", entity_name = "boiler", count = 5 })
  check(r.status == "refused" and has(r.detail, "area"), "refuse: no area")
  r = run({ item = "coal", entity_name = "boiler", area = { radius = distribute.MAX_RADIUS + 1 }, count = 5 })
  check(r.status == "refused" and has(r.detail, "radius"), "refuse: radius above the limit")
  r = run({ item = "coal", entity_name = "boiler", area = { x1 = 0, y1 = 0, x2 = distribute.MAX_SIDE + 1, y2 = 1 }, count = 5 })
  check(r.status == "refused" and has(r.detail, "side"), "refuse: rectangle above the limit")
  r = run({ item = "nope", entity_name = "boiler", area = area(), count = 5 })
  check(r.status == "refused" and has(r.detail, "no item called 'nope'"), "refuse: unknown item")
  r = run({ item = "coal", entity_name = "nope", area = area(), count = 5 })
  check(r.status == "refused" and has(r.detail, "no entity called 'nope'"), "refuse: unknown entity name")
  reset({}, { coal = 5 })
  r = run({ item = "coal", entity_name = "boiler", area = area(), count = 5 })
  check(r.status == "refused" and has(r.detail, "no boiler of your force"), "refuse: no target in the area")
end

-- 13. nearest-next order ---------------------------------------------------------
do
  local a, b, c, d = boiler(30, 0, 0), boiler(10, 0, 0), boiler(-20, 0, 0), boiler(20, 0, 0)
  reset({ a, b, c, d }, { coal = 4 })
  run({ item = "coal", entity_name = "boiler", area = area(), count = 4 })
  check(table.concat(walk_log, " ") == "10,0 20,0 30,0 -20,0", "order: nearest-next from the character ("
    .. table.concat(walk_log, " ") .. ")")
end

-- 14. running out mid-job ----------------------------------------------------------
do
  local a, b, c = boiler(10, 0, 0), boiler(20, 0, 0), boiler(30, 0, 0)
  reset({ a, b, c }, { coal = 30 })
  local task = { type = "distribute", item = "coal", entity_name = "boiler", area = area(), count = 30 }
  distribute.start(task)
  local r
  for _ = 1, 50 do
    if character.position.x == 10 and holds(a, "coal") == 10 then char_items.coal = 0 end -- used elsewhere
    r = distribute.tick(task)
    if r then break end
  end
  check(r and r.status == "done" and has(r.detail, "out of items (2)") and has(r.detail, "PARTIAL"),
    "out of items: the rest is reported, the job ends")
  check(has(r.detail, "20 not delivered") and not has(r.detail, "stayed with you"),
    "out of items: says not delivered, claims nothing about what I still hold")
  check(#walk_log == 1, "out of items: no walk with empty hands")
end

-- 14b. holding fewer than there are targets: no walk to the ones with no share
do
  local a, b, c = boiler(10, 0, 0), boiler(20, 0, 0), boiler(30, 0, 0)
  reset({ a, b, c }, { coal = 2 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(), count = 3 })
  check(r.status == "done" and char_items.coal == 0 and #walk_log == 2, "few items: two served, no walk to the third")
  check(has(r.detail, "out of items (1)") and has(r.detail, "Short by 1"), "few items: the third reported")
end
do
  -- fill_to where nothing accepts the item: refused up front like count
  reset({ boiler(10, 0, 0) }, { ["uranium-fuel-cell"] = 5 })
  local r = run({ item = "uranium-fuel-cell", entity_name = "boiler", area = area(), fill_to = 5 })
  check(r.status == "failed" and has(r.detail, "wrong fuel category (1)"), "fill_to: nothing accepting fails with the report")
  -- every target already at fill_to: nothing to do, done without a walk
  reset({ boiler(10, 0, 9) }, { coal = 5 })
  r = run({ item = "coal", entity_name = "boiler", area = area(), fill_to = 5 })
  check(r.status == "done" and #walk_log == 0 and has(r.detail, "inserted 0 of 0 coal")
    and has(r.detail, "already at fill_to (1)"), "fill_to: all at level is done at once")
end

-- 15. the plan query: same plan, nothing moved, serializable ----------------------
do
  local a, b = boiler(10, 0, 1), boiler(20, 0, 0)
  reset({ a, b }, { coal = 3 })
  local p = distribute.plan({ item = "coal", entity_name = "boiler", area = area(), count = 5 })
  check(p.held == 3 and p.requested == 5 and p.planned == 3 and p.shortfall == 2, "plan: totals")
  check(#p.targets == 2 and p.targets[1].x == 10 and p.targets[1].share == 1 and p.targets[2].share == 2,
    "plan: shares in visiting order, the remainder to the least-filled")
  check(p.targets[1].entity == nil and type(p.targets[1].name) == "string", "plan: plain data only")
  check(char_items.coal == 3 and holds(b, "coal") == 0 and #walk_log == 0, "plan: nothing moved")
  local ok, err = pcall(distribute.plan, { item = "coal", entity_name = "boiler", area = area() })
  check(not ok and has(tostring(err), "exactly one of count or fill_to"), "plan: same refusals as the job")
end

-- 16. review round (#58) ------------------------------------------------------
-- only the main inventory is handed out; gun ammo stays where it is
do
  local t = entity({ name = "gun-turret", type = "ammo-turret", x = 10, y = 0, input = defines.inventory.turret_ammo,
    input_accepts = { ["firearm-magazine"] = true } })
  reset({ t }, { ["firearm-magazine"] = 3 })
  char_ammo = { ["firearm-magazine"] = 10 }
  local r = run({ item = "firearm-magazine", entity_type = "ammo-turret", area = area(), count = 5 })
  check(t._invs[defines.inventory.turret_ammo].items["firearm-magazine"] == 3 and char_ammo["firearm-magazine"] == 10,
    "main only: 3 from the main inventory, the gun's 10 untouched")
  check(has(r.detail, "you held 3 at the start"), "main only: held counts the main inventory")
  reset({ t }, {})
  char_ammo = { ["firearm-magazine"] = 10 }
  r = run({ item = "firearm-magazine", entity_type = "ammo-turret", area = area(), count = 5 })
  check(r.status == "refused" and has(r.detail, "you hold no firearm-magazine"), "main only: gun ammo is not held")
end

-- the plan query with earlier jobs pending: inventory-bound problems are a preview
do
  reset({ boiler(10, 0, 0) }, {})
  storage.tasks.by_companion.Tester = { queue = { { id = 1 } }, active = nil }
  local ok, p = pcall(distribute.plan, { item = "coal", entity_name = "boiler", area = area(), count = 5 })
  check(ok and p.preview == true and has(table.concat(p.issues or {}, " "), "you hold no coal"),
    "preview: nothing held now is not a refusal while jobs are pending")
  ok, p = pcall(distribute.plan, { item = "coal", entity_name = "boiler", area = area(), count = 5, replace = true })
  check(not ok and has(tostring(p), "you hold no coal"), "preview: replace drops the queue, so it refuses")
  reset({ boiler(10, 0, 0) }, { ["uranium-fuel-cell"] = 5 })
  storage.tasks.by_companion.Tester = { queue = {}, active = { id = 2 } }
  ok, p = pcall(distribute.plan, { item = "uranium-fuel-cell", entity_name = "boiler", area = area(), count = 5 })
  check(ok and p.preview and has(table.concat(p.issues or {}, " "), "none of the 1 matching"),
    "preview: none accepting is a preview issue")
  reset({}, {})
  storage.tasks.by_companion.Tester = { queue = { { id = 1 } } }
  ok, p = pcall(distribute.plan, { item = "coal", entity_name = "boiler", area = area(), count = 5 })
  check(not ok and has(tostring(p), "no boiler of your force"), "preview: no target is still refused")
end

-- count re-split: what one target didn't take goes to those not yet visited
do
  local a, b, c = boiler(10, 0, 0, { take_max = 2 }), boiler(20, 0, 0), boiler(30, 0, 0)
  reset({ a, b, c }, { coal = 30 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(), count = 30 })
  check(holds(a, "coal") == 2 and holds(b, "coal") == 14 and holds(c, "coal") == 14 and char_items.coal == 0,
    "re-split: 8 not taken by the first go evenly to the other two")
  check(not has(r.detail, "PARTIAL") and has(r.detail, "boiler (10.0, 0.0) got 2 of 10"),
    "re-split: complete, the first named as below its planned share")
  -- the last target takes less: what is left stays with me, and the report says why
  local x, y = boiler(10, 0, 0), boiler(20, 0, 0, { take_max = 1 })
  reset({ x, y }, { coal = 10 })
  r = run({ item = "coal", entity_name = "boiler", area = area(), count = 10 })
  check(has(r.detail, "PARTIAL") and has(r.detail, "4 not delivered")
    and not has(r.detail, "you held only"), "re-split: leftovers reported as not taken (" .. tostring(r.detail) .. ")")
end

-- fill_to short: each visit capped at its re-split share
do
  local a, b, c = boiler(10, 0, 0), boiler(20, 0, 0), boiler(30, 0, 0)
  reset({ a, b, c }, { coal = 9 })
  local task = { type = "distribute", item = "coal", entity_name = "boiler", area = area(), fill_to = 10 }
  distribute.start(task)
  local r
  for _ = 1, 50 do
    -- an inserter tops the second up to 9 while I stand at the first
    if character.position.x == 10 and holds(a, "coal") == 3 then b._invs[defines.inventory.fuel].items.coal = 9 end
    r = distribute.tick(task)
    if r then break end
  end
  check(holds(a, "coal") == 3 and holds(b, "coal") == 10 and holds(c, "coal") == 5 and char_items.coal == 0,
    "fill_to short: 3, then 1 (all it misses), the rest re-split to the last (5)")
end

-- count < targets: the ones without a share are no skip
do
  local a, b, c = boiler(10, 0, 0), boiler(20, 0, 0), boiler(30, 0, 0)
  reset({ a, b, c }, { coal = 10 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(), count = 2 })
  check(r.status == "done" and not has(r.detail, "Skipped") and not has(r.detail, "PARTIAL")
    and has(r.detail, "1 target(s) got no share (count < targets)") and #walk_log == 2,
    "no share: noted, not skipped, not walked to (" .. tostring(r.detail) .. ")")
end

-- the walk goes to where the target stands now
do
  local a = boiler(10, 0, 0)
  reset({ a }, { coal = 5 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(), count = 5 }, function()
    a.position = { x = 15, y = 2 } -- a wagon or car moved
  end)
  check(walk_log[1] == "15,2" and holds(a, "coal") == 5, "live position: walked to the moved target")
end

-- a full slot of the same item is "full"
do
  local a = boiler(10, 0, 50)
  local b = boiler(20, 0, 0)
  reset({ a, b }, { coal = 4 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(), count = 4 })
  check(has(r.detail, "full (1): boiler (10.0, 0.0)") and holds(b, "coal") == 4, "full: same item, no room")
end

-- search errors: only an unknown type is called that
do
  reset({ boiler(10, 0, 0) }, { coal = 5 })
  find_error = "Unknown entity type: nope"
  local r = run({ item = "coal", entity_type = "nope", area = area(), count = 5 })
  check(r.status == "refused" and has(r.detail, "no entity type called 'nope'"), "find error: unknown type named")
  reset({ boiler(10, 0, 0) }, { coal = 5 })
  find_error = "surface is being deleted"
  r = run({ item = "coal", entity_name = "boiler", area = area(), count = 5 })
  check(r.status == "refused" and has(r.detail, "surface is being deleted") and not has(r.detail, "entity type"),
    "find error: other causes are passed on (" .. r.detail .. ")")
end

-- limits shared with the MCP server
do
  reset({ boiler(10, 0, 0) }, { coal = 5 })
  local r = run({ item = "coal", entity_name = "boiler", area = { radius = 0 }, count = 5 })
  check(r.status == "refused" and has(r.detail, "radius"), "limits: radius 0 refused")
  r = run({ item = "coal", entity_name = "boiler", area = { radius = 0.1 }, count = 5 })
  check(r.status ~= "refused" or not has(r.detail, "radius"), "limits: any radius above 0 is fine")
  r = run({ item = "coal", entity_name = "boiler", area = area(), count = distribute.MAX_AMOUNT + 1 })
  check(distribute.MAX_AMOUNT == 10000 and r.status == "refused" and has(r.detail, "10000"), "limits: count above 10000")
  r = run({ item = "coal", entity_name = "boiler", area = area(), fill_to = distribute.MAX_AMOUNT + 1 })
  check(r.status == "refused" and has(r.detail, "10000"), "limits: fill_to above 10000")
end

-- 17. CodeRabbit round 1 (#63) -------------------------------------------------
-- a circle and a rectangle at once is ambiguous
do
  reset({ boiler(10, 0, 0) }, { coal = 5 })
  local r = run({ item = "coal", entity_name = "boiler", area = { radius = 10, x1 = 0, y1 = 0, x2 = 5, y2 = 5 }, count = 5 })
  check(r.status == "refused" and has(r.detail, "not both"), "area: circle and rectangle together refused")
end

-- nearest-next over accepting targets only
do
  local skip_me = entity({ name = "electric-furnace", type = "furnace", x = 4, y = 0,
    input = defines.inventory.furnace_source, input_accepts = { ["iron-ore"] = true } })
  local right = entity({ name = "stone-furnace", type = "furnace", x = 6, y = 0, fuel_categories = { chemical = true },
    fuel_accepts = { coal = true } })
  local left = entity({ name = "stone-furnace", type = "furnace", x = -5, y = 0, fuel_categories = { chemical = true },
    fuel_accepts = { coal = true } })
  reset({ skip_me, right, left }, { coal = 2 })
  local r = run({ item = "coal", entity_type = "furnace", area = area(), count = 2 })
  check(walk_log[1] == "-5,0", "order: the first stop is the nearest accepting target (" .. tostring(walk_log[1]) .. ")")
  check(has(r.detail, "does not accept (1): electric-furnace (4.0, 0.0)"), "order: the skipped one is still reported")
end

-- a full slot that already meets fill_to is at level, not a refusal
do
  local full = boiler(10, 0, 50, { fuel_cap = 50 })
  reset({ full }, { coal = 5 })
  local ok, p = pcall(distribute.plan, { item = "coal", entity_name = "boiler", area = area(), fill_to = 5 })
  check(ok and p.planned == 0 and p.skipped[1] and p.skipped[1].reason == "already at fill_to",
    "full at level: the plan is a no-op, not a refusal (" .. tostring(ok and "" or p) .. ")")
  local r = run({ item = "coal", entity_name = "boiler", area = area(), fill_to = 5 })
  check(r.status == "done" and has(r.detail, "already at fill_to (1)"), "full at level: the job is done, not failed")
end

-- short fill_to re-split reads the live deficit of the targets not yet visited
do
  local a, b = boiler(10, 0, 0), boiler(20, 0, 9)
  reset({ a, b }, { coal = 5 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(), fill_to = 10 }, function()
    a._invs[defines.inventory.fuel].items.coal = 10 -- an inserter filled A
    b._invs[defines.inventory.fuel].items.coal = 0  -- B burned down
  end)
  check(holds(b, "coal") == 5 and char_items.coal == 0,
    "live deficit: B gets all 5 after A is found full (" .. tostring(r.detail) .. ")")
end

-- an entity moved to another surface is not ours to reach
do
  local a = boiler(10, 0, 0)
  reset({ a }, { coal = 5 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(), count = 5 }, function()
    a.surface = OTHER_SURFACE
  end)
  check(holds(a, "coal") == 0 and has(r.detail, "gone (1)"), "surface: a target on another surface is skipped")
end

-- a target that keeps moving can't hold the job: bounded per target
do
  local a, b = boiler(10, 0, 0), boiler(-10, 0, 0)
  reset({ a, b }, { coal = 2 })
  slow_walk = true
  local task = { type = "distribute", item = "coal", entity_name = "boiler", area = area(), count = 2 }
  distribute.start(task)
  local r, ticks = nil, 0
  for i = 1, 100000 do
    a.position = { x = 10 + (i % 7), y = 0 } -- a wagon on its loop
    b.position = { x = -10 - (i % 5), y = 0 }
    r = distribute.tick(task)
    ticks = i
    if r then break end
  end
  check(r ~= nil and has(r.detail, "unreachable (2)"), "moving target: skipped as unreachable, the job ends ("
    .. tostring(r and r.detail) .. ")")
  check(ticks < 2 * (distribute.APPROACH_BASE_TICKS + 2000), "moving target: within the per-target bound (" .. ticks .. ")")
end

-- the companion lost after a deposit: the failure still says what moved
do
  local a, b = boiler(10, 0, 0), boiler(20, 0, 0)
  reset({ a, b }, { coal = 10 })
  local task = { type = "distribute", item = "coal", entity_name = "boiler", area = area(), count = 10 }
  distribute.start(task)
  local r
  for _ = 1, 50 do
    if holds(a, "coal") == 5 then char_gone = true end
    r = distribute.tick(task)
    if r then break end
  end
  char_gone = false
  check(r and r.status == "failed" and has(r.detail, "companion character is gone")
    and has(r.detail, "inserted 5 of 10 coal"), "companion gone: the report of what moved comes along")
end

-- the shared limits, as fixed numbers, in a world where accepted areas find a target
do
  local a = boiler(10, 0, 0)
  local function try(area_)
    reset({ a }, { coal = 1 })
    a._invs[defines.inventory.fuel].items.coal = 0
    return run({ item = "coal", entity_name = "boiler", area = area_, count = 1 })
  end
  check(try({ center = { x = 0, y = 0 }, radius = 100 }).status == "done", "limits: radius 100 accepted")
  check(try({ center = { x = 0, y = 0 }, radius = 100.5 }).status == "refused", "limits: radius 100.5 refused")
  check(try({ x1 = 0, y1 = -5, x2 = 200, y2 = 5 }).status == "done", "limits: side 200 accepted")
  check(try({ x1 = 0, y1 = -5, x2 = 200.5, y2 = 5 }).status == "refused", "limits: side 200.5 refused")
  reset({ a }, { coal = 10001 })
  check(run({ item = "coal", entity_name = "boiler", area = area(), count = 10000 }).status ~= "refused",
    "limits: count 10000 accepted")
  check(run({ item = "coal", entity_name = "boiler", area = area(), count = 10001 }).status == "refused",
    "limits: count 10001 refused")
end

-- 18. CodeRabbit round 2 (#63): short fill_to re-split, both cases together
do
  -- a target refused at re-split keeps its unmet need in the report
  local a, b = boiler(10, 0, 9), boiler(20, 0, 0)
  reset({ a, b }, { coal = 5 })
  local r = run({ item = "coal", entity_name = "boiler", area = area(), fill_to = 10 }, function()
    b._invs[defines.inventory.fuel].items.wood = 50 -- wood took B's slot after the plan
  end)
  check(holds(a, "coal") == 10 and holds(b, "coal") == 0 and char_items.coal == 4, "re-split need: A topped up, B refused")
  check(has(r.detail, "PARTIAL") and has(r.detail, "Short by 10") and has(r.detail, "occupied (wood) (1)"),
    "re-split need: B's unmet 10 stays in the totals (" .. tostring(r.detail) .. ")")

  -- a share re-split to 0 is refreshed at the visit when a live deficit shows
  local c2, d2 = boiler(10, 0, 0), boiler(20, 0, 9)
  reset({ c2, d2 }, { coal = 5 })
  local task = { type = "distribute", item = "coal", entity_name = "boiler", area = area(), fill_to = 10 }
  distribute.start(task)
  d2._invs[defines.inventory.fuel].items.coal = 10 -- an inserter fills B before A gets its 4
  local r2, burned = nil, false
  for _ = 1, 50 do
    if not burned and holds(c2, "coal") == 4 then
      d2._invs[defines.inventory.fuel].items.coal = 9 -- B burns one
      burned = true
    end
    r2 = distribute.tick(task)
    if r2 then break end
  end
  check(holds(c2, "coal") == 4 and holds(d2, "coal") == 10 and char_items.coal == 0,
    "zero share refreshed: B gets the last coal instead of 'out of items' (" .. tostring(r2 and r2.detail) .. ")")
end

-- progress: what went in so far, read-only (the step-out guard ends a job without its tick)
do
  local a, b = boiler(20, 0, 0), boiler(40, 0, 0)
  reset({ a, b }, { coal = 100 })
  local task = { type = "distribute", item = "coal", entity_name = "boiler", area = area(70), count = 10 }
  distribute.start(task)
  check(distribute.progress(task) == nil, "progress: nothing yet before the first insert")
  for _ = 1, 200 do
    distribute.tick(task)
    if holds(a, "coal") > 0 then break end
  end
  local p1 = distribute.progress(task)
  check(has(p1, "inserted 5 of 10 coal") and has(p1, "boiler (20.0, 0.0) 5"), "progress: names the first share ("
    .. tostring(p1) .. ")")
  check(distribute.progress(task) == p1 and holds(b, "coal") == 0 and char_items.coal == 95,
    "progress: reading it changes nothing")
end

-- (CR13) progress with fill_to: the need of a target not visited yet is the plan's estimate, and says so
do
  local a, b = boiler(20, 0, 0), boiler(40, 0, 0)
  reset({ a, b }, { coal = 100 })
  local task = { type = "distribute", item = "coal", entity_name = "boiler", area = area(70), fill_to = 10 }
  distribute.start(task)
  for _ = 1, 200 do
    distribute.tick(task)
    if holds(a, "coal") > 0 then break end
  end
  local p1 = distribute.progress(task)
  check(has(p1, "1 target(s) not visited yet") and has(p1, "estimate"),
    "progress fill_to: the unvisited need is labelled an estimate (" .. tostring(p1) .. ")")
  local r
  for _ = 1, 400 do
    r = distribute.tick(task)
    if r then break end
  end
  check(r and not has(r.detail, "not visited") and not has(r.detail, "estimate"),
    "fill_to report: every target visited, no estimate named (" .. tostring(r and r.detail) .. ")")
end

-- (#69) a distribute job stopped from outside after one deposit names that
-- deposit in its stored result, totals first: the real runner inside the
-- task framework (other runners, the guard and events stubbed)
do
  local stub = { start = function() end, tick = function() return nil end }
  for _, m in ipairs({ "follow", "mine", "craft", "refuel", "drive", "build_plan", "deconstruct", "fight",
    "defend", "build_blueprint", "wait_until", "say", "pickup", "repair", "vehicle_service" }) do
    package.loaded["scripts.actions." .. m] = stub
  end
  package.loaded["scripts.actions.build"] = { place = stub, rotate = stub, set_recipe = stub, set_splitter = stub }
  package.loaded["scripts.actions.transfer"] = { insert = stub, extract = stub }
  package.loaded["scripts.actions.configure"] = { set_chest_limit = stub, set_logistic_request = stub,
    set_inserter_filter = stub, set_train_stop = stub }
  package.loaded["scripts.belts"] = { measure = stub }
  package.loaded["scripts.events"] = { push = function() end }
  package.loaded["scripts.actions.step_out"] = { guard = function() return nil end, stop = function() end }
  local comp = package.loaded["scripts.companion"]
  comp.DEFAULT, comp.set_context = "Tester", function() end
  _G.defines.shooting = { not_shooting = 0 }
  local tasks = require("scripts.tasks")

  for _, how in ipairs({ "id", "all", "replace" }) do
    local a, b = boiler(20, 0, 0), boiler(40, 0, 0)
    reset({ a, b }, { coal = 100 })
    storage.tasks.next_id = storage.tasks.next_id or 1
    storage.tasks.records = storage.tasks.records or {}
    local id = tasks.enqueue({ task = { type = "distribute", item = "coal", entity_name = "boiler", area = area(70),
      count = 10 } }).task_id
    -- tick until the first boiler got its share, then stop before the second
    for _ = 1, 200 do
      game.tick = game.tick + 1
      tasks.on_tick()
      if holds(a, "coal") > 0 then break end
    end
    if how == "id" then tasks.cancel({ task_id = id })
    elseif how == "all" then tasks.cancel({ all = true })
    else tasks.enqueue({ task = { type = "say" }, replace = true }) tasks.cancel({ all = true }) end
    local rec = storage.tasks.records[id] or {}
    local d = rec.detail
    check(rec.status == "cancelled" and holds(b, "coal") == 0, "cancel " .. how .. ": cancelled after one deposit")
    check(type(d) == "string" and d:find("^cancelled while running; before that: PARTIAL: inserted 5 of 10 coal") ~= nil
      and has(d, "boiler (20.0, 0.0) 5"), "cancel " .. how .. ": the stored result names that deposit, totals "
      .. "first (" .. tostring(d) .. ")")
  end
end

print(failures == 0 and "\nALL TESTS PASSED" or ("\n" .. failures .. " FAILURES"))
os.exit(failures == 0 and 0 or 1)
