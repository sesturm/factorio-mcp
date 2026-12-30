-- Combat visibility: the game's alert panel (read through any connected
-- player of our force — in 2.0 alerts live on players, and the panel is
-- force-wide information the human player already watches) and a battlefield
-- snapshot (damaged force entities, turrets without ammo, enemy clusters on
-- charted ground with the distance to our nearest entity, recent combat
-- events from the event log).
local companion = require("scripts.companion")
local events = require("scripts.events")
local vision = require("scripts.vision")
local enemy_info = require("scripts.enemies")
local slices = require("scripts.slices")

local M = {}

local MAX_DAMAGED = 30
local MAX_CLUSTERS = 10
local CLUSTER_CELL = 8 -- grid cell size in tiles; 8-neighbour cells merge
local NEAREST_RADIUS = 120
local NOT_COMBATANTS = { fire = true, stream = true, projectile = true, ["smoke-with-trigger"] = true, sticker = true,
  ["artillery-projectile"] = true, beam = true }

local function round1(v)
  return math.floor(v * 2 + 0.5) / 2
end

local function distance(ax, ay, bx, by)
  local dx, dy = ax - bx, ay - by
  return math.sqrt(dx * dx + dy * dy)
end

-- The alert panel: get_alerts returns { [surface index] -> { [alert type] ->
-- array of {tick, target?, prototype?, position?} } }.
function M.alerts(params)
  local c = companion.require_companion()
  local force, surface = c.force, c.surface
  local out = { surface = surface.name, tick = game.tick, groups = {} }

  local panel, pname = nil, nil
  for _, p in ipairs(game.connected_players) do
    if p.force == force then
      pname = p.name
      local ok, by_surface = pcall(function() return p.get_alerts({}) end)
      if ok and type(by_surface) == "table" then panel = by_surface end
      break
    end
  end
  if not panel then
    out.note = pname and ("player " .. pname .. " exposes no alert read")
      or "no connected player on this force — in 2.0 the alert panel lives on players; battle_report covers the same ground headless"
    return out
  end

  local by_type = panel[surface.index]
  if not by_type then return out end
  local names = {}
  for name, value in pairs(defines.alert_type) do names[value] = name end
  local groups = {}
  for type_id, alerts in pairs(by_type) do
    local entries = {}
    for _, a in ipairs(alerts) do
      local name, pos = "?", a.position
      if a.target and a.target.valid then
        name = a.target.name
        pos = a.target.position or pos
      elseif a.prototype then
        name = a.prototype.name
      end
      entries[#entries + 1] = {
        name = name,
        x = pos and round1(pos.x) or nil,
        y = pos and round1(pos.y) or nil,
        tick = a.tick,
      }
    end
    table.sort(entries, function(x, y) return x.tick < y.tick end)
    groups[#groups + 1] = { type = names[type_id] or tostring(type_id), count = #entries, alerts = entries }
  end
  table.sort(groups, function(a, b) return a.count > b.count end)
  out.groups = groups
  return out
end

-- Group enemy entities into position clusters: bucket into CLUSTER_CELL
-- grid cells, then flood-fill 8-neighbour cells into one cluster.
-- bucket_enemy fills the cells, cluster_cells joins them.
local function bucket_enemy(cells, list, e, p)
      local cx = math.floor(p.x / CLUSTER_CELL)
      local cy = math.floor(p.y / CLUSTER_CELL)
      local key = cx .. "," .. cy
      local cell = cells[key]
      if not cell then
        cell = { cx = cx, cy = cy, count = 0, sx = 0, sy = 0, by_name = {}, types = {}, type_of = {} }
        cells[key] = cell
        list[#list + 1] = cell
      end
      cell.count = cell.count + 1
      cell.sx = cell.sx + p.x
      cell.sy = cell.sy + p.y
      cell.by_name[e.name] = (cell.by_name[e.name] or 0) + 1
      cell.types[e.type] = (cell.types[e.type] or 0) + 1
      cell.type_of[e.name] = e.type
end

-- Resumable: st is the saved state, st.clusters the result.
local function cluster_cells(job, st, cells, list)
  st.clusters, st.i = st.clusters or {}, st.i or 1
  while st.i <= #list do
    local g = st.group
    if not g then
      local first = list[st.i]
      if not first.seen then
        first.seen = true
        g = { count = 0, sx = 0, sy = 0, by_name = {}, types = {}, type_of = {}, stack = { first } }
        st.group = g
      end
    end
    local pops = 0
    while g and #g.stack > 0 do
      if pops % 8 == 0 then job:check() end
      pops = pops + 1
      job:spend(25)
      local cl = table.remove(g.stack)
      g.count = g.count + cl.count
      g.sx = g.sx + cl.sx
      g.sy = g.sy + cl.sy
      for n, k in pairs(cl.by_name) do g.by_name[n] = (g.by_name[n] or 0) + k end
      for n, k in pairs(cl.types) do g.types[n] = (g.types[n] or 0) + k end
      for n, t in pairs(cl.type_of) do g.type_of[n] = t end
      for dx = -1, 1 do
        for dy = -1, 1 do
          if dx ~= 0 or dy ~= 0 then
            local nc = cells[(cl.cx + dx) .. "," .. (cl.cy + dy)]
            if nc and not nc.seen then
              nc.seen = true
              g.stack[#g.stack + 1] = nc
            end
          end
        end
      end
    end
    if g then
      st.clusters[#st.clusters + 1] = {
        count = g.count,
        center = { x = round1(g.sx / g.count), y = round1(g.sy / g.count) },
        by_name = g.by_name,
        types = g.types,
        type_of = g.type_of,
      }
      st.group = nil
    end
    st.i = st.i + 1
  end
  return st.clusters
end

function M.report(params, job)
  job = slices.job(job)
  local c = job:view(companion.require_companion())
  local surface, force = c.surface, c.force
  local out = { surface = surface.name, tick = game.tick }

  -- damage layer: our entities below max health (combat/collision damage —
  -- healthy machines never lose health)
  -- the ammo check only ever looked at the "turret" type; kept as it was
  local acc = job:state("acc", function() return { damaged = {}, dry = {}, cells = {}, cell_list = {} } end)
  local damaged, dry = acc.damaged, acc.dry
  job:sweep("own", { surface = surface, filter = { force = force }, cost = 4, visit = function(e, p)
    local ok, hp, max_hp = pcall(function() return e.health, e.max_health end)
    if ok and hp and max_hp and max_hp > 0 and hp < max_hp then
      damaged[#damaged + 1] = {
        name = e.name,
        x = round1(p.x),
        y = round1(p.y),
        hp = math.floor(hp + 0.5),
        max_hp = math.floor(max_hp + 0.5),
        pct = math.floor(hp / max_hp * 100 + 0.5),
      }
    end
    -- turrets with an empty ammo inventory (the turret-out-of-ammo alert)
    if e.type == "turret" then
      local ok1, inv = pcall(e.get_inventory, defines.inventory.turret_ammo)
      if ok1 and inv then
        local ok2, empty = pcall(function() return inv.is_empty() end)
        if ok2 and empty then
          dry[#dry + 1] = { name = e.name, x = round1(p.x), y = round1(p.y) }
        end
      end
    end
  end })
  job:once("damaged", 2 * #damaged, function()
    table.sort(damaged, function(a, b) return a.pct < b.pct end)
    while #damaged > MAX_DAMAGED do table.remove(damaged) end
  end)
  if #damaged > 0 then out.damaged = damaged end
  if #dry > 0 then out.turrets_no_ammo = dry end

  -- enemy clusters on charted ground (the map rule: own-force vision)
  -- combat entities only: acid puddles, streams and projectiles are noise
  job:sweep("enemies", { surface = surface, filter = { force = game.forces.enemy }, cost = 6,
    chunk_ok = vision.known_fn(surface, force), visit = function(e, p)
      if not NOT_COMBATANTS[e.type] then bucket_enemy(acc.cells, acc.cell_list, e, p) end
    end })
  local clusters = cluster_cells(job, job:state("clusters"), acc.cells, acc.cell_list)
  job:each("nearest", 60, function() return clusters end, function(cl)
    local best, best_d = slices.nearest(job, surface, cl.center, NEAREST_RADIUS, { force = force })
    cl.nearest = best and { name = best.name, distance = math.floor(best_d + 0.5) } or nil
  end)
  -- closest to our things first; clusters with nothing of ours nearby after
  -- them, closest to the character first (they used to come in table order
  -- and fell off the MAX_CLUSTERS cut at random)
  for _, cl in ipairs(clusters) do
    cl.distance_character = math.floor(distance(cl.center.x, cl.center.y, c.position.x, c.position.y) + 0.5)
  end
  table.sort(clusters, function(a, b)
    local da = a.nearest and a.nearest.distance or math.huge
    local db = b.nearest and b.nearest.distance or math.huge
    if da ~= db then return da < db end
    return a.distance_character < b.distance_character
  end)
  -- nothing below pauses any more
  local more = math.max(0, #clusters - MAX_CLUSTERS)
  while #clusters > MAX_CLUSTERS do table.remove(clusters) end
  if #clusters > 0 then
    -- every name, spawners, worms, units, strongest (prototype max health)
    -- first: the old top-4-by-count list let a crowd of leftover small
    -- biters and small worms hide the big biters of the same nest (point 29)
    for _, cl in ipairs(clusters) do
      cl.names = enemy_info.ranked(cl.by_name, cl.type_of)
      cl.top_names = {}
      for i, x in ipairs(cl.names) do cl.top_names[i] = string.format("%dx %s", x.count, x.name) end
      cl.type_of = nil
    end
    out.enemy_clusters = clusters
    if more > 0 then out.more_clusters = more end
  end

  -- recent combat evidence from the event log (reading never consumes)
  local recent = events.recent(math.min(tonumber(params and params.recent_s) or 60, 600) * 60)
  while #recent > 0 and #recent > 15 do table.remove(recent, 1) end
  if #recent > 0 then out.recent = recent end

  return out
end

return M
