-- Lane prediction: which lane of a belt an inserter, a mining drill or a
-- side-loading belt fills — for buildings that stand and for planned ones.
--
--   rpc predict_lane {position?, planned?}
--       position: the inserter, drill or belt there (planned first, then the
--         ground). For a belt it also lists what feeds that tile, per lane.
--       planned: build_plan-like steps {item, position, direction,
--         underground_type} laid over the ground; without a position every
--         planned inserter, drill and belt hand-over is answered (the dry run).
--
-- The rules (checked in a 2.1 game, in all four directions):
--   * an inserter or drill drops onto the lane on the side of the belt's
--     centre line where its drop point lies. An inserter's drop point is past
--     the centre, so it fills the FAR lane; a drill's is short of the centre,
--     so it fills the NEAR lane. A drop point on the centre line (dropping
--     along the belt, from behind or from in front) fills the RIGHT lane.
--   * on a curve, inserters can only reach it from the outer sides and fill
--     the INNER lane.
--   * a belt running into the side of a straight belt puts both its lanes onto
--     the NEAR lane (side-load). If it is that belt's only input (nothing
--     behind), the belt turns into a curve instead and both lanes keep their
--     side.
--   * a belt running into the side of an underground belt: only the lane
--     facing the open half gets in (an entrance is open at the back, an exit
--     at the front), onto the near lane; the other is blocked by the hood.
--   * from behind, into a belt, an underground entrance or a splitter, both
--     lanes keep their side. Splitters take nothing from the side.
local companion = require("scripts.companion")
local vision = require("scripts.vision")

local M = {}

local UNIT = { [0] = { 0, -1 }, [4] = { 1, 0 }, [8] = { 0, 1 }, [12] = { -1, 0 } }
local DIR = { [0] = "north", [4] = "east", [8] = "south", [12] = "west" }
-- left/right of travel -> compass side, per direction of travel
local SIDES = { [0] = { "west", "east" }, [4] = { "north", "south" }, [8] = { "east", "west" }, [12] = { "south", "north" } }
local BELT = { ["transport-belt"] = true, ["underground-belt"] = true, splitter = true }
local MAX_PLANNED = 200
local MAX_RESULTS = 60

M.UNIT, M.DIR = UNIT, DIR

local function f1(v) return string.format("%g", math.floor(v * 10 + 0.5) / 10) end
local function at(p) return "(" .. f1(p.x) .. ", " .. f1(p.y) .. ")" end

-- the unit vector pointing to the LEFT of travel in direction d
local function left_of(d)
  local u = UNIT[d]
  if not u then return nil end
  return { u[2], -u[1] }
end

-- "left lane (north side)"
function M.lane_name(lane, d)
  local s = SIDES[d] or { "?", "?" }
  return string.format("%s lane (%s side)", lane, lane == "left" and s[1] or s[2])
end

local function other(lane) return lane == "left" and "right" or "left" end

-- vector given as {x, y} or {x = , y = }
local function vec(v)
  if type(v) ~= "table" then return nil end
  local x, y = v.x or v[1], v.y or v[2]
  if type(x) ~= "number" or type(y) ~= "number" then return nil end
  return { x = x, y = y }
end

-- rotate a north-facing offset to a 16-way direction (quarter turns only)
function M.rotate(off, d)
  local x, y = off.x, off.y
  for _ = 1, math.floor(((d or 0) % 16) / 4) do x, y = -y, x end
  return { x = x, y = y }
end

-- same alignment as placement: odd sizes on tile centres, even on corners
local function snap(v, size)
  if size % 2 == 1 then return math.floor(v) + 0.5 end
  return math.floor(v + 0.5)
end

local function tile_of(p) return math.floor(p.x), math.floor(p.y) end
local function key(tx, ty) return tx .. "," .. ty end

-- ------------------------------------------------------------ the rules

-- Which lane of `belt` (a piece: direction, shape, the centre of its tile)
-- a drop at point p fills. Returns lane, relation ("far", "near", "in line",
-- "inner lane of a curve") given the dropper's position src.
function M.drop_lane(belt, p, src)
  local d = belt.direction
  local l = left_of(d)
  if not l then return nil, "the belt faces a diagonal" end
  if belt.shape == "left" or belt.shape == "right" then
    return belt.shape, "the inner lane of a curve"
  end
  local tx, ty = tile_of(p)
  local cx, cy = tx + 0.5, ty + 0.5
  local s = (p.x - cx) * l[1] + (p.y - cy) * l[2]
  local lane = s > 0.01 and "left" or "right"
  local rel
  if src then
    local ss = (src.x - cx) * l[1] + (src.y - cy) * l[2]
    if math.abs(ss) < 0.3 then
      rel = "in line with the belt, so the right lane"
    elseif (ss > 0) == (lane == "left") then
      rel = "the near lane"
    else
      rel = "the far lane"
    end
  end
  return lane, rel
end

-- How belt piece `src` (moving src.direction, in the tile next to dst)
-- hands its lanes to piece `dst`. Returns {how, left, right, note}: left /
-- right are the dst lane each src lane goes to (false = blocked).
function M.feed(src, dst)
  local sd, dd = src.direction, dst.direction
  if not (UNIT[sd] and UNIT[dd]) then return { how = "unknown", note = "a diagonal belt" } end
  if sd == dd then
    if dst.type == "underground-belt" and dst.ug_type == "output" then
      return { how = "blocked", left = false, right = false,
        note = "runs into the back of an underground exit, which takes nothing in" }
    end
    return { how = "straight", left = "left", right = "right" }
  end
  if sd == (dd + 8) % 16 then
    return { how = "blocked", left = false, right = false, note = "the two belts face each other" }
  end
  if dst.type == "splitter" then
    return { how = "blocked", left = false, right = false, note = "a splitter takes items only from behind" }
  end
  local l = left_of(dd)
  local w = { src.x - dst.x, src.y - dst.y } -- from dst toward src
  local near = (w[1] * l[1] + w[2] * l[2]) > 0 and "left" or "right"
  if dst.type == "underground-belt" then
    local u = UNIT[dd]
    local open = dst.ug_type == "output" and { u[1], u[2] } or { -u[1], -u[2] }
    local sl = left_of(sd)
    local in_lane = (sl[1] * open[1] + sl[2] * open[2]) > 0 and "left" or "right"
    local r = { how = "underground", note = "the other lane is blocked by the underground's hood" }
    r[in_lane] = near
    r[other(in_lane)] = false
    return r
  end
  if dst.shape == "left" or dst.shape == "right" then
    return { how = "curve", left = "left", right = "right" }
  end
  return { how = "side-load", left = near, right = near }
end

-- ------------------------------------------------------------ the world

local function entity_proto(name)
  name = (name or ""):match("^([^@]+)") or name
  local item = prototypes.item and prototypes.item[name]
  local ent = (item and item.place_result) or (prototypes.entity and prototypes.entity[name])
  return ent, name
end

-- planned steps -> records indexed by the tiles they cover
local function index_planned(steps)
  local list, by_tile = {}, {}
  for i, s in ipairs(steps or {}) do
    if i > MAX_PLANNED then break end
    local ent, name = entity_proto(s.item or s.name)
    local p = vec(s.position) or (type(s.x) == "number" and { x = s.x, y = s.y })
    if ent and p then
      local d = math.floor(tonumber(s.direction) or 0) % 16
      local w, h = ent.tile_width or 1, ent.tile_height or 1
      if d == 4 or d == 12 then w, h = h, w end
      local r = { name = ent.name, type = ent.type, direction = d, proto = ent, planned = true, step = i,
        position = { x = snap(p.x, w), y = snap(p.y, h) }, w = w, h = h,
        ug_type = ent.type == "underground-belt" and (s.underground_type or "input") or nil }
      list[#list + 1] = r
      local x1, y1 = math.floor(r.position.x - w / 2 + 0.01), math.floor(r.position.y - h / 2 + 0.01)
      for tx = x1, x1 + w - 1 do
        for ty = y1, y1 + h - 1 do
          local prev = by_tile[key(tx, ty)]
          if prev and prev ~= r then prev.replaced_by = prev.replaced_by or r end
          by_tile[key(tx, ty)] = r
        end
      end
    end
  end
  -- a later step on any of a record's tiles replaces it (as it replaces the
  -- ground): only the records still standing are answered
  local active, replaced = {}, {}
  for _, r in ipairs(list) do
    if r.replaced_by then replaced[#replaced + 1] = r else active[#active + 1] = r end
  end
  for k, r in pairs(by_tile) do
    if r.replaced_by then by_tile[k] = nil end -- its other tiles: the ground again
  end
  return active, by_tile, replaced, #list
end

local World = {}
World.__index = World

function M.world(surface, force, steps)
  local list, by_tile, replaced, count = index_planned(steps)
  return setmetatable({ surface = surface, force = force, planned = list, by_tile = by_tile, replaced = replaced,
    count = count, cache = {} }, World)
end

-- the record standing on tile (tx, ty): a planned one, else a real entity
-- (known ground only). Returns rec (or nil), what ("unexplored" / name).
function World:at_tile(tx, ty)
  local k = key(tx, ty)
  if self.by_tile[k] then return self.by_tile[k] end
  if self.cache[k] ~= nil then return self.cache[k] or nil end
  local c = { x = tx + 0.5, y = ty + 0.5 }
  if not vision.is_known(self.surface, self.force, c) then return nil, "unexplored" end
  -- own and neutral entities on known ground, foreign ones only in sight
  local found = vision.filter_perceivable(self.surface.find_entities_filtered({
    area = { { tx + 0.05, ty + 0.05 }, { tx + 0.95, ty + 0.95 } } }) or {}, self.surface, self.force)
  local best
  for _, e in ipairs(found or {}) do
    if e.valid and e.type ~= "resource" and e.type ~= "item-entity" and e.type ~= "character"
      and e.type ~= "entity-ghost" and e.type ~= "tile-ghost" then
      if BELT[e.type] then best = e break end
      best = best or e
    end
  end
  local rec = false
  if best then
    rec = { name = best.name, type = best.type, direction = best.direction or 0, position = best.position,
      entity = best }
    if best.type == "underground-belt" then rec.ug_type = best.belt_to_ground_type end
  end
  self.cache[k] = rec
  return rec or nil
end

function World:at(p)
  local tx, ty = tile_of(p)
  return self:at_tile(tx, ty)
end

-- the belt piece of record r on tile (tx, ty): direction, tile centre and
-- (for a transport belt) its shape, worked out from its neighbours
function World:piece(r, tx, ty)
  if not (r and BELT[r.type]) then return nil end
  local pc = { name = r.name, type = r.type, direction = r.direction, ug_type = r.ug_type,
    x = tx + 0.5, y = ty + 0.5, rec = r }
  if r.type == "transport-belt" then pc.shape = self:shape(pc) end
  return pc
end

function World:piece_at(p)
  local tx, ty = tile_of(p)
  return self:piece(self:at_tile(tx, ty), tx, ty)
end

-- does piece-record n on tile (nx, ny) put its items into the tile in its front?
local function outputs_forward(n)
  if not (n and BELT[n.type]) then return false end
  if n.type == "underground-belt" and n.ug_type == "input" then return false end -- goes under
  return UNIT[n.direction] ~= nil
end

-- belt pieces that output into piece pc, as {side = direction toward it, piece}
function World:inputs(pc)
  local tx, ty = math.floor(pc.x), math.floor(pc.y)
  local out = {}
  for _, sd in ipairs({ 0, 4, 8, 12 }) do
    if sd ~= pc.direction then
      local u = UNIT[sd]
      local nx, ny = tx + u[1], ty + u[2]
      local n = self:at_tile(nx, ny)
      if outputs_forward(n) and n.direction == (sd + 8) % 16 then
        out[#out + 1] = { side = sd, rec = n, x = nx + 0.5, y = ny + 0.5 }
      end
    end
  end
  return out
end

-- "straight", "left" or "right": a belt with nothing behind it and exactly
-- one input from a side is a curve
function World:shape(pc)
  if pc.type ~= "transport-belt" or not UNIT[pc.direction] then return "straight" end
  local ins = self:inputs(pc)
  local behind = (pc.direction + 8) % 16
  for _, i in ipairs(ins) do
    if i.side == behind then return "straight" end
  end
  if #ins ~= 1 then return "straight" end
  return pc.direction == (ins[1].side + 4) % 16 and "left" or "right"
end

-- where an inserter or drill record drops (a map point), or nil
local function drop_point(r)
  if r.entity then
    local ok, p = pcall(function() return r.entity.drop_position end)
    return ok and vec(p) or nil
  end
  local off
  if r.type == "inserter" then off = vec(r.proto.inserter_drop_position)
  elseif r.type == "mining-drill" then off = vec(r.proto.vector_to_place_result) end
  if not off then return nil end
  local o = M.rotate(off, r.direction)
  return { x = r.position.x + o.x, y = r.position.y + o.y }
end

local function label(r)
  return string.format("%s%s at %s", r.planned and "planned " or "", r.name, at(r.position))
end

local function belt_label(pc)
  local kind = pc.name
  if pc.type == "underground-belt" then kind = kind .. (pc.ug_type == "output" and " exit" or " entrance") end
  if pc.shape == "left" or pc.shape == "right" then kind = kind .. " (curve)" end
  return string.format("%s%s at %s moving %s", pc.rec and pc.rec.planned and "planned " or "", kind,
    at({ x = pc.x, y = pc.y }), DIR[pc.direction] or tostring(pc.direction))
end

-- inserter / drill: which lane it fills. Returns a result table or nil
-- (with a reason) when it drops onto no belt.
function World:predict_dropper(r)
  local p = drop_point(r)
  if not p then return nil, "its drop point is unknown" end
  local pc = self:piece_at(p)
  if not pc then
    local what, why = self:at(p)
    return nil, string.format("drops at %s onto %s, not a belt", at(p),
      what and ("the " .. what.name) or (why == "unexplored" and "unexplored ground" or "nothing"))
  end
  local lane, rel = M.drop_lane(pc, p, r.position)
  if not lane then return nil, rel end
  return {
    source = label(r), kind = r.type, target = belt_label(pc), lane = lane, side = M.lane_name(lane, pc.direction),
    text = string.format("%s drops onto the %s: %s — %s", label(r), belt_label(pc), M.lane_name(lane, pc.direction),
      rel or ""),
  }
end

-- the words for a feed result
local function feed_text(src, dst, f)
  local s = "the " .. belt_label(src)
  local into = belt_label(dst)
  if f.how == "straight" then
    return string.format("%s runs straight into the %s: both lanes keep their side", s, into)
  elseif f.how == "blocked" then
    return string.format("%s runs into the %s: nothing passes (%s)", s, into, f.note or "blocked")
  elseif f.how == "curve" then
    return string.format("%s turns into the %s (its only input, so it bends into a curve): left lane -> %s, "
      .. "right lane -> %s", s, into, M.lane_name("left", dst.direction), M.lane_name("right", dst.direction))
  elseif f.how == "side-load" then
    return string.format("%s side-loads onto the %s: both its lanes go onto the %s (the near lane)", s, into,
      M.lane_name(f.left, dst.direction))
  elseif f.how == "underground" then
    local in_lane = f.left and "left" or "right"
    return string.format("%s side-loads into the %s: only its %s gets in, onto the %s; its %s is blocked by the "
      .. "hood", s, into, M.lane_name(in_lane, src.direction), M.lane_name(f[in_lane], dst.direction),
      M.lane_name(other(in_lane), src.direction))
  end
  return string.format("%s meets the %s: %s", s, into, f.note or "unknown")
end

-- belt record r: what each of its output tiles does with its lanes
function World:predict_belt(r)
  local out = {}
  local tiles = {}
  local tx, ty = tile_of(r.position)
  if r.type == "splitter" then
    local l = left_of(r.direction) or { 0, 0 }
    for _, sgn in ipairs({ 1, -1 }) do
      tiles[#tiles + 1] = { tile_of({ x = r.position.x + sgn * l[1] * 0.5, y = r.position.y + sgn * l[2] * 0.5 }) }
    end
  else
    tiles[1] = { tx, ty }
  end
  for _, t in ipairs(tiles) do
    local src = self:piece(r, t[1], t[2])
    if src and r.type == "underground-belt" and r.ug_type == "input" then
      out[#out + 1] = { source = label(r), kind = r.type, how = "underground",
        text = string.format("%s is an underground entrance: both lanes keep their side through the tunnel", label(r)) }
    elseif src and UNIT[src.direction] then
      local u = UNIT[src.direction]
      local nx, ny = t[1] + u[1], t[2] + u[2]
      local dst = self:piece(self:at_tile(nx, ny), nx, ny)
      if dst then
        local f = M.feed(src, dst)
        out[#out + 1] = { source = label(r), kind = r.type, target = belt_label(dst), how = f.how,
          left = f.left, right = f.right, text = feed_text(src, dst, f) }
      end
    end
  end
  return out
end

-- everything that fills belt piece pc: droppers whose drop lands on its
-- tile and side-loading belts
function World:feeders(pc)
  local out = {}
  local tx, ty = math.floor(pc.x), math.floor(pc.y)
  local seen = {}
  local function try_dropper(r)
    if seen[r] then return end
    seen[r] = true
    local p = drop_point(r)
    if p and math.floor(p.x) == tx and math.floor(p.y) == ty then
      local res = self:predict_dropper(r)
      if res then out[#out + 1] = res end
    end
  end
  for _, r in ipairs(self.planned) do
    if r.type == "inserter" or r.type == "mining-drill" then try_dropper(r) end
  end
  local found = vision.filter_perceivable(self.surface.find_entities_filtered({
    area = { { tx - 5, ty - 5 }, { tx + 6, ty + 6 } }, type = { "inserter", "mining-drill" } }) or {},
    self.surface, self.force)
  for _, e in ipairs(found) do
    if e.valid then
      local tile = self:at(e.position)
      if not (tile and tile.planned) then -- a planned step replaces what stands there
        try_dropper({ name = e.name, type = e.type, direction = e.direction or 0, position = e.position, entity = e })
      end
    end
  end
  local behind = (pc.direction + 8) % 16
  for _, i in ipairs(self:inputs(pc)) do
    local src = self:piece(i.rec, math.floor(i.x), math.floor(i.y))
    if src and i.side ~= behind then
      local f = M.feed(src, pc)
      out[#out + 1] = { source = label(i.rec), kind = i.rec.type, how = f.how, left = f.left, right = f.right,
        text = feed_text(src, pc, f) }
    end
  end
  return out
end

-- ------------------------------------------------------------ the rpc

function M.predict(params)
  local c = companion.require_companion()
  params = params or {}
  if params.planned ~= nil and type(params.planned) ~= "table" then error("planned must be a list of steps") end
  local w = M.world(c.surface, c.force, params.planned)
  local results, notes, omitted = {}, {}, 0
  local function add(list)
    for _, r in ipairs(list) do
      if #results < MAX_RESULTS then results[#results + 1] = r else omitted = omitted + 1 end
    end
  end
  for _, r in ipairs(w.replaced) do
    notes[#notes + 1] = string.format("step %d (%s) is left out: step %d (%s) is planned on its tile", r.step,
      label(r), r.replaced_by.step, r.replaced_by.name)
  end

  local p = vec(params.position)
  if p then
    vision.require_known(c.surface, c.force, p, "the building there")
    local r, why = w:at(p)
    if not r then
      error(string.format("nothing to predict at %s: %s", at(p), why == "unexplored" and "unexplored ground"
        or "no inserter, drill or belt stands (or is planned) there"))
    end
    if r.type == "inserter" or r.type == "mining-drill" then
      local res, reason = w:predict_dropper(r)
      if res then add({ res }) else notes[#notes + 1] = label(r) .. " " .. reason end
    elseif BELT[r.type] then
      add(w:predict_belt(r))
      local tx, ty = tile_of(p)
      local pc = w:piece(r, tx, ty)
      local fed = w:feeders(pc)
      if #fed == 0 and #results == 0 then
        notes[#notes + 1] = "nothing drops or side-loads onto the " .. belt_label(pc) .. ", and it hands items to no belt"
      end
      for _, f in ipairs(fed) do f.feeds_here = true end
      add(fed)
    else
      error(string.format("the %s at %s is not an inserter, drill or belt", r.name, at(p)))
    end
    return { position = { x = p.x, y = p.y }, results = results, notes = notes, omitted = omitted }
  end

  -- no position: every planned dropper and every planned belt hand-over
  -- that changes lanes (straight runs are left out)
  for _, r in ipairs(w.planned) do
    if r.type == "inserter" or r.type == "mining-drill" then
      local res = w:predict_dropper(r)
      if res then add({ res }) end
    elseif BELT[r.type] then
      for _, res in ipairs(w:predict_belt(r)) do
        if res.target and res.how ~= "straight" then add({ res }) end
      end
    end
  end
  return { results = results, notes = notes, planned = w.count, omitted = omitted }
end

return M
