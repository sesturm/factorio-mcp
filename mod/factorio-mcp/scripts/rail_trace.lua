-- trace_rail (0.3.5): follow a rail line from a point through every
-- connected piece (the engine's own rail connections, so switches branch the
-- trace) and report its pieces, open ends (with a nearby unconnected rail as
-- a gap), branch points, train stops, signals and trains on it. Read-only.
local companion = require("scripts.companion")
local vision = require("scripts.vision")

local M = {}

local MAX_PIECES = 20000
local GAP_RADIUS = 6
local RAIL_TYPES = {
  ["straight-rail"] = true, ["half-diagonal-rail"] = true, ["curved-rail-a"] = true, ["curved-rail-b"] = true,
  ["legacy-straight-rail"] = true, ["legacy-curved-rail"] = true,
  ["elevated-straight-rail"] = true, ["elevated-half-diagonal-rail"] = true,
  ["elevated-curved-rail-a"] = true, ["elevated-curved-rail-b"] = true,
  ["rail-ramp"] = true,
}

local function r1(v) return math.floor(v * 10 + 0.5) / 10 end

local function rails_near(surface, pos, radius)
  local out = {}
  for _, e in ipairs(surface.find_entities_filtered({ position = { x = pos.x, y = pos.y }, radius = radius })) do
    if e.valid and RAIL_TYPES[e.type] then out[#out + 1] = e end
  end
  return out
end

local function id_of(e) return e.unit_number or (e.name .. "@" .. e.position.x .. "," .. e.position.y .. "/" .. tostring(e.direction)) end

local function state_name(s)
  for k, v in pairs(defines.train_state or {}) do if v == s then return k end end
  return tostring(s)
end

function M.trace_rail(params)
  local c = companion.require_companion()
  local surface, force = c.surface, c.force
  local x, y = tonumber(params.x), tonumber(params.y)
  if not (x and y) then error("trace_rail needs x and y on or next to a rail") end
  vision.require_known(surface, force, { x = x, y = y }, "the rail")

  local start, sd = nil, nil
  for _, e in ipairs(rails_near(surface, { x = x, y = y }, 4)) do
    local d = (e.position.x - x) ^ 2 + (e.position.y - y) ^ 2
    if not sd or d < sd then start, sd = e, d end
  end
  if not start then error(string.format("no rail within 4 tiles of (%g, %g)", x, y)) end

  local RD, RC = defines.rail_direction, defines.rail_connection_direction
  local dirs = { RD.front, RD.back }
  local conns = { RC.left, RC.straight, RC.right }
  local set, order, queue = {}, {}, { start }
  set[id_of(start)] = start
  local ends, branches = {}, {}
  local truncated = false
  local head = 1
  while head <= #queue do
    local r = queue[head]
    head = head + 1
    order[#order + 1] = r
    for _, d in ipairs(dirs) do
      local n = 0
      for _, cd in ipairs(conns) do
        local nb = nil
        pcall(function() nb = r.get_connected_rail({ rail_direction = d, rail_connection_direction = cd }) end)
        if nb and nb.valid ~= false then
          n = n + 1
          local k = id_of(nb)
          if not set[k] then
            if #queue >= MAX_PIECES then
              truncated = true
            else
              set[k] = nb
              queue[#queue + 1] = nb
            end
          end
        end
      end
      if n == 0 then
        local pos, dir = nil, nil
        pcall(function()
          local loc = r.get_rail_end(d).location
          pos, dir = loc.position, loc.direction
        end)
        pos = pos or r.position
        ends[#ends + 1] = { x = r1(pos.x), y = r1(pos.y), direction = dir, rail = r.name,
          rail_x = r1(r.position.x), rail_y = r1(r.position.y) }
      elseif n > 1 then
        branches[#branches + 1] = { x = r1(r.position.x), y = r1(r.position.y), ways = n }
      end
    end
  end

  -- an open end with another rail close by that isn't part of this line: a gap
  for _, e in ipairs(ends) do
    local best, bd = nil, nil
    for _, o in ipairs(rails_near(surface, e, GAP_RADIUS)) do
      if not set[id_of(o)] then
        local d = math.sqrt((o.position.x - e.x) ^ 2 + (o.position.y - e.y) ^ 2)
        if not bd or d < bd then best, bd = o, d end
      end
    end
    if best then
      e.gap = { rail = best.name, x = r1(best.position.x), y = r1(best.position.y), distance = r1(bd) }
    end
  end

  local counts = {}
  local x1, y1, x2, y2 = math.huge, math.huge, -math.huge, -math.huge
  for _, r in ipairs(order) do
    counts[r.name] = (counts[r.name] or 0) + 1
    x1, y1 = math.min(x1, r.position.x), math.min(y1, r.position.y)
    x2, y2 = math.max(x2, r.position.x), math.max(y2, r.position.y)
  end
  local box = { { x1 - 4, y1 - 4 }, { x2 + 4, y2 + 4 } }

  local stops = {}
  for _, s in ipairs(surface.find_entities_filtered({ area = box, type = "train-stop" })) do
    local cr = nil
    pcall(function() cr = s.connected_rail end)
    if cr and set[id_of(cr)] then
      stops[#stops + 1] = { name = s.backer_name, x = r1(s.position.x), y = r1(s.position.y) }
    end
  end
  table.sort(stops, function(p, q) return p.name < q.name end)

  local signals, chain = 0, 0
  for _, s in ipairs(surface.find_entities_filtered({ area = box, type = { "rail-signal", "rail-chain-signal" } })) do
    local on = false
    pcall(function()
      for _, r in ipairs(s.get_connected_rails()) do if set[id_of(r)] then on = true break end end
    end)
    if on then
      if s.type == "rail-chain-signal" then chain = chain + 1 else signals = signals + 1 end
    end
  end

  local trains = {}
  local list = {}
  pcall(function() list = game.train_manager.get_trains({ surface = surface, force = force }) end)
  for _, t in ipairs(list) do
    local on = false
    pcall(function()
      for _, e in ipairs({ t.front_end and t.front_end.rail, t.back_end and t.back_end.rail }) do
        if e and set[id_of(e)] then on = true end
      end
    end)
    if on then
      local first = t.carriages and t.carriages[1]
      local tr = { id = t.id, state = state_name(t.state), cars = t.carriages and #t.carriages or 0 }
      if first and first.position then tr.x, tr.y = r1(first.position.x), r1(first.position.y) end
      pcall(function() if t.station then tr.station = t.station.backer_name end end)
      trains[#trains + 1] = tr
    end
  end

  return {
    start = { name = start.name, x = r1(start.position.x), y = r1(start.position.y) },
    pieces = #order, counts = counts, truncated = truncated or nil,
    bbox = { x1 = r1(x1), y1 = r1(y1), x2 = r1(x2), y2 = r1(y2) },
    ends = ends, branches = branches, stops = stops, signals = signals, chain_signals = chain, trains = trains,
  }
end

return M
