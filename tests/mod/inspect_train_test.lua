-- Offline tests for picking rolling stock over the rails under it (#18).
-- find_entity_near learned in 0.2.23 that rails are floor; inspect_entity,
-- deconstruct and the scan/layout "what stands here" lookups still took the
-- first entity at the point, which was often the straight rail under the
-- locomotive ("on the edge between the straight-rail ... and the locomotive
-- ...; took the first"). Rolling stock also reports its train (id, cars,
-- place in the train) so coupling can be checked.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

_G.storage = {}
_G.defines = { entity_status = {}, inventory = {}, train_state = { wait_station = 7, manual_control = 9 } }
_G.game = { tick = 0, get_entity_by_unit_number = function() return nil end }
_G.prototypes = { entity = {} }

local my_force = { name = "player" }
local AT = {}
local surface = {
  name = "nauvis",
  find_entities_filtered = function() return AT end,
}
local character = { position = { x = 40, y = -123 }, force = my_force, surface = surface, valid = true }

package.loaded["scripts.companion"] = {
  require_companion = function() return character end,
  get = function() return character end,
}
package.loaded["scripts.vision"] = {
  require_known = function() end,
  is_known = function() return true end,
  filter_perceivable = function(entities) return entities end,
  filter_known = function(entities) return entities end,
}
package.loaded["scripts.actions.walk"] = {}
package.loaded["scripts.provenance"] = { note = function() return nil end }
package.loaded["scripts.belts"] = { underground_note = function() return nil end }
package.loaded["scripts.compat"] = { fluid_count = function() return 0 end }

local approach = require("scripts.actions.approach")
local inspect = require("scripts.inspect")
local spatial = require("scripts.spatial")

local function boxed(type, name, x, y, hw, hh, extra)
  local e = {
    valid = true, type = type, name = name, force = my_force, position = { x = x, y = y }, direction = 4,
    bounding_box = { left_top = { x = x - hw, y = y - hh }, right_bottom = { x = x + hw, y = y + hh } },
    prototype = { mineable_properties = { minable = true } },
  }
  for k, v in pairs(extra or {}) do e[k] = v end
  return e
end

-- a two-car train standing east-west on straight rails: locomotive in
-- front (east), cargo wagon behind it
local rail_a = boxed("straight-rail", "straight-rail", 45, -123, 1, 1)
local rail_b = boxed("straight-rail", "straight-rail", 39, -123, 1, 1)
-- (rolling stock reports direction 0 whatever way it points; its
-- orientation is the truth: 0.25 = east)
local loco = boxed("locomotive", "locomotive", 45.4, -123, 2.6, 0.6, { unit_number = 101, direction = 0, orientation = 0.25 })
local wagon = boxed("cargo-wagon", "cargo-wagon", 38.4, -123, 2.4, 0.6, { unit_number = 102, direction = 0, orientation = 0.75 })
local train = { id = 7, carriages = { loco, wagon }, state = 7, manual_mode = false }
loco.train, wagon.train = train, train

-- ------------------------------------------------------------ pick helper
local picked, note, inside = approach.pick_on_rails({ rail_a, loco }, { x = 45, y = -123 })
check(picked == loco and inside and note == nil, "pick_on_rails: a point on a locomotive picks the locomotive")
picked = approach.pick_on_rails({ rail_a }, { x = 45, y = -123 })
check(picked == rail_a, "pick_on_rails: a bare rail is still picked")
picked = approach.pick_on_rails({ rail_a, loco }, { x = 45, y = -123 }, function(e) return e.type ~= "locomotive" end)
check(picked == rail_a, "pick_on_rails: accept still applies (a rejected locomotive leaves the rail)")

-- ------------------------------------------------------------ inspect_entity
-- the rail's centre sits exactly on the point and is listed first — the
-- live case: "took the first" and the answer was the straight-rail
AT = { rail_a, loco }
local out = inspect.inspect({ position = { x = 45, y = -123 } })
check(out.name == "locomotive", "inspect on a locomotive over a rail reports the locomotive (got " .. tostring(out.name) .. ")")
check(out.note == nil, "no 'took the first' note for a train on its rails")
check(type(out.train) == "table" and out.train.id == 7, "the locomotive names its train id")
check(out.train and out.train.carriages == 2, "the locomotive counts the cars in its train")
check(out.train and out.train.position == 1, "the locomotive is car 1 of its train")
check(out.train and out.train.state == "wait_station", "the train state is named")
check(out.direction == 4, "an east-pointing locomotive faces east (from its orientation), not north")

AT = { rail_b, wagon }
out = inspect.inspect({ position = { x = 39, y = -123 } })
check(out.name == "cargo-wagon", "inspect on a wagon over a rail reports the wagon (got " .. tostring(out.name) .. ")")
check(out.train and out.train.id == 7 and out.train.carriages == 2 and out.train.position == 2,
  "the wagon is car 2 of the same train — coupled to the locomotive")
check(out.direction == 12, "a wagon pointing west faces west")

-- an uncoupled wagon is a train of its own
local lone = boxed("cargo-wagon", "cargo-wagon", 30.4, -123, 2.4, 0.6, { unit_number = 103 })
lone.train = { id = 8, carriages = { lone }, state = 9, manual_mode = true }
AT = { boxed("straight-rail", "straight-rail", 31, -123, 1, 1), lone }
out = inspect.inspect({ position = { x = 31, y = -123 } })
check(out.name == "cargo-wagon" and out.train and out.train.id == 8 and out.train.carriages == 1
  and out.train.position == 1, "an uncoupled wagon is car 1 of 1 in its own train")

-- a bare rail is still inspected, without train data
AT = { rail_a }
out = inspect.inspect({ position = { x = 45, y = -123 } })
check(out.name == "straight-rail" and out.train == nil, "a bare rail is still inspected, without train data")

-- batched targets use the same pick
AT = { rail_a, loco }
out = inspect.inspect({ targets = { { x = 45, y = -123 } } })
check(out.entities and out.entities[1] and out.entities[1].name == "locomotive", "batched inspect picks the locomotive too")

-- ------------------------------------------------------------ layout_context / scan "what stands here"
AT = { rail_b, wagon }
local lc = spatial.layout_context({ points = { { x = 39, y = -123 } } })
check(lc.at[1] == "cargo-wagon", "layout_context names the wagon at a point on a train, not the rail (got "
  .. tostring(lc.at[1]) .. ")")
AT = { rail_b }
lc = spatial.layout_context({ points = { { x = 39, y = -123 } } })
check(lc.at[1] == "straight-rail", "layout_context still names a bare rail")

-- only what the force may perceive: a foreign wagon out of sight on charted
-- track is not named (the vision filter drops it, the rail remains)
local vision = package.loaded["scripts.vision"]
local foreign = boxed("cargo-wagon", "cargo-wagon", 38.4, -123, 2.4, 0.6, { force = { name = "enemy" }, hidden = true })
vision.filter_perceivable = function(entities)
  local out = {}
  for _, e in ipairs(entities) do if not e.hidden then out[#out + 1] = e end end
  return out
end
AT = { rail_b, foreign }
lc = spatial.layout_context({ points = { { x = 39, y = -123 } } })
check(lc.at[1] == "straight-rail", "layout_context does not name a wagon the force cannot see (got "
  .. tostring(lc.at[1]) .. ")")
vision.filter_perceivable = function(entities) return entities end

-- ------------------------------------------------------------ deconstruct a wagon at a point
-- the job is bound to the point: a car that leaves it before the
-- character gets there is not chased
local deconstruct = require("scripts.actions.deconstruct")
local moving = boxed("cargo-wagon", "cargo-wagon", 38.4, -123, 2.4, 0.6, { unit_number = 104 })
AT = { rail_b, moving }
local task = { target = { x = 39, y = -123 } }
deconstruct.start(task)
check(task._d.queue[1] == moving, "deconstruct at a point on a wagon targets the wagon, not the rail")
moving.position = { x = 80.4, y = -123 }
moving.bounding_box = { left_top = { x = 78, y = -123.6 }, right_bottom = { x = 82.8, y = -122.4 } }
local res = deconstruct.tick(task)
check(type(res) == "table" and res.status == "failed" and tostring(res.detail):find("moved"),
  "deconstruct stops when the picked car has left the point (got " .. tostring(res and res.detail) .. ")")

if failures > 0 then
  print(failures .. " failure(s)")
  os.exit(1)
end
print("all passed")
