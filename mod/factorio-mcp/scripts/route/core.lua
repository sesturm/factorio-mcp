-- Pure routing core (no game API): weighted A* for belts and pipes on a tile
-- grid built by route/scan.lua. Unit-tested offline (tests/mod/route_test.lua).
--
-- Directions are 0..3 = north, east, south, west (Factorio's 16-way value is d*4).
--
-- Belts: state = (tile, d) where d is the direction the belt on the tile
-- outputs to. From (i, d) the next tile is i+d; the belt placed there may keep
-- d or turn left/right (a belt fed from one side with nothing behind it is a
-- curve). Underground: entrance on n = i+d facing d, exit on n + k*d, also
-- facing d, for k = 2 .. max_underground_distance (yellow: 5, i.e. 4 tiles between).
--
-- Pipes: state = (tile, d) where d is the direction we arrived from (only
-- matters for pipe-to-ground). Pipes connect on all four sides; a pipe-to-ground
-- has one normal connection and one underground connection.
local slices = require("scripts.slices")

local M = {}

M.DX = { [0] = 0, 1, 0, -1 }
M.DY = { [0] = -1, 0, 1, 0 }

function M.opposite(d) return (d + 2) % 4 end

-- ------------------------------------------------------------ binary heap
local function heap_new() return { keys = {}, vals = {}, n = 0 } end

local function heap_push(h, key, val)
  local n = h.n + 1
  h.n = n
  local keys, vals = h.keys, h.vals
  while n > 1 do
    local p = math.floor(n / 2)
    if keys[p] <= key then break end
    keys[n], vals[n] = keys[p], vals[p]
    n = p
  end
  keys[n], vals[n] = key, val
end

local function heap_pop(h)
  if h.n == 0 then return nil end
  local keys, vals = h.keys, h.vals
  local top = vals[1]
  local lk, lv = keys[h.n], vals[h.n]
  keys[h.n], vals[h.n] = nil, nil
  h.n = h.n - 1
  local n, i = h.n, 1
  if n > 0 then
    while true do
      local c = i * 2
      if c > n then break end
      if c < n and keys[c + 1] < keys[c] then c = c + 1 end
      if keys[c] >= lk then break end
      keys[i], vals[i] = keys[c], vals[c]
      i = c
    end
    keys[i], vals[i] = lk, lv
  end
  return top
end

-- ------------------------------------------------------------------ grid
-- grid = { W, H, x0, y0,
--   blocked[i]   nothing may be placed (unknown chunk, occupied, water, cliff)
--   soft[i]      tree/rock: placeable only after mining (extra cost)
--   feed[i]      a foreign belt outputs into this tile
--   touch[i]     a foreign inserter picks/drops here, or a drill drops here
--   belt[i]      a foreign belt-like entity occupies the tile
--   fluid_src[i] list of tile indices whose foreign fluid connection targets i
--   fluid_src_fluid[i] parallel list: the fluid each of those connections holds
--                (or is filtered to), false when empty/unknown; optional
--   ug[i]        name of a foreign underground (belt or pipe-to-ground) on i
--   ug_dir[i]    direction 0..3 of that underground belt, if known (optional)
--   belt_who[i]  what the foreign belt on i is (for reports; optional)
-- } with i = y*W + x (0-based local coordinates).

function M.index(g, x, y) return y * g.W + x end
function M.xy(g, i) return i % g.W, math.floor(i / g.W) end

local function neighbour(g, i, d)
  local x, y = i % g.W, math.floor(i / g.W)
  x, y = x + M.DX[d], y + M.DY[d]
  if x < 0 or y < 0 or x >= g.W or y >= g.H then return nil end
  return y * g.W + x
end
M.neighbour = neighbour

local function step_to(g, i, d, k)
  local x, y = i % g.W, math.floor(i / g.W)
  x, y = x + M.DX[d] * k, y + M.DY[d] * k
  if x < 0 or y < 0 or x >= g.W or y >= g.H then return nil end
  return y * g.W + x
end

-- Could the foreign underground on tile j pair with an underground of ours
-- running along d? Only one of the same name on the same axis can; one whose
-- direction is unknown counts as able to (conservative).
local function same_axis_ug(g, j, d, name)
  if not (g.ug and g.ug[j] == name) then return false end
  local od = g.ug_dir and g.ug_dir[j]
  return od == nil or od % 2 == d % 2
end
M.same_axis_ug = same_axis_ug

-- A same-named foreign underground anywhere on the line near the span would
-- pair with (or steal) one of our ends: reject conservatively. Undergrounds on
-- the crossing axis never pair with ours (a crossing bus is fine).
local function ug_conflict(g, a, b, d, name, maxd, job)
  if not g.ug then return false end
  job:spend(3 + maxd * 0.4)
  local lo = -maxd
  local x, y = a % g.W, math.floor(a / g.W)
  local dist = 0
  do
    local bx, by = b % g.W, math.floor(b / g.W)
    dist = math.abs(bx - x) + math.abs(by - y)
  end
  for k = lo, dist + maxd do
    local j = step_to(g, a, d, k)
    if j and same_axis_ug(g, j, d, name) then return true end
  end
  return false
end

-- --------------------------------------------------------------- search
-- opts = {
--   kind = "belt" | "pipe",
--   starts = { {tile=i, dirs={d...}|nil} },   -- belt: first belt's direction(s); pipe: dirs ignored
--   goal_tiles = {[i]=true}, goal_dirs = {[i]={[d]=true}}|nil,   -- belt: required final direction per goal tile
--   endpoint = {[i]=true},                   -- start/goal tiles exempt from touch/fluid rules
--   feed_ok = {[i]=true},                    -- belts: tiles a foreign belt may feed (the start of a
--                                            -- route continuing that belt); everywhere else a belt
--                                            -- fed by a foreign one would take its items
--   endpoint_src = {[i]=true},               -- fluid sources that belong to endpoint entities
--   allow_ug, ug_name, ug_max,               -- underground item name and max distance (entrance..exit)
--   fluid = name|nil,                        -- pipes: the route's fluid; foreign connections holding
--                                            -- exactly this fluid may be joined (same network), all
--                                            -- others (other fluid, empty/unknown) are never touched
--   cost = {step, turn, ug, soft, near_belt},
--   max_expansions, weight,
--   banned = {[state]=true},                 -- states excluded (validator feedback)
-- }
-- job, key: a sliced job and the name this search's state is kept under; the
-- search then goes on over as many ticks as it needs. Without: in one go.
function M.search(g, opts, job, key)
  job = slices.job(job)
  local st = job:state(key or "search", function()
    return { belt_refused = {}, feed_refused = {}, into_refused = {}, fluid_refused = {}, ug_refused = 0,
      gscore = {}, parent = {}, move = {}, closed = {}, open = heap_new(), expansions = 0 }
  end)
  local cost = opts.cost or {}
  local c_step, c_turn = cost.step or 1, cost.turn or 0.5
  -- an underground pair costs its span plus a surcharge, so plain belts/pipes
  -- win on open ground; trees/rocks are cheap (a player just fells them),
  -- undergrounds pass buildings and belts
  local c_ug, c_soft = cost.ug or 4, cost.soft or 0.5
  local c_near = cost.near_belt or 0.2
  local weight = opts.weight or 1.2
  local max_exp = opts.max_expansions or 60000
  local banned = opts.banned or {}
  local endpoint = opts.endpoint or {}
  local ep_src = opts.endpoint_src or {}
  local allow_touch = opts.allow_touch == true -- belts may pass inserter pickup/drop and drill drop tiles
  local feed_ok = opts.feed_ok or {}
  -- why tiles were refused (for the "no route" explanation)
  local belt_refused, feed_refused, into_refused = st.belt_refused, st.feed_refused, st.into_refused
  local is_belt = opts.kind ~= "pipe"

  -- heuristic target: centroid-free — take the nearest goal tile by Manhattan
  local goals = {}
  for i in pairs(opts.goal_tiles) do goals[#goals + 1] = { i % g.W, math.floor(i / g.W) } end
  local function h(i)
    local x, y = i % g.W, math.floor(i / g.W)
    local best = math.huge
    for _, t in ipairs(goals) do
      local dd = math.abs(t[1] - x) + math.abs(t[2] - y)
      if dd < best then best = dd end
    end
    return best * c_step
  end

  local function free(i)
    return not g.blocked[i] and not (g.belt and g.belt[i])
  end

  -- belt at tile i facing d: never on a foreign belt, never on a tile a
  -- foreign belt outputs into (it would pour its items into the route)
  local function belt_ok(i, d)
    if g.belt and g.belt[i] then
      -- only explored tiles go into the refusal report (fog of war)
      if not g.known_xy or g.known_xy(i % g.W + g.x0, math.floor(i / g.W) + g.y0) then belt_refused[i] = true end
      return false
    end
    if g.blocked[i] then return false end
    if g.feed[i] and not feed_ok[i] then feed_refused[i] = true return false end
    if not endpoint[i] and g.touch[i] and not allow_touch then return false end
    return true
  end

  -- May our pipe on tile i connect to the k-th foreign connection pointing at
  -- it? Only an endpoint's own connection, or one holding the route's fluid.
  local route_fluid = opts.fluid
  local fluid_refused = st.fluid_refused
  local function joinable(i, k, s)
    if ep_src[s] then return true end
    local fl = g.fluid_src_fluid and g.fluid_src_fluid[i]
    if route_fluid and fl and fl[k] == route_fluid then return true end
    fluid_refused[i] = true
    return false
  end

  -- pipe at tile i (all four sides connect)
  local function pipe_ok(i)
    if not free(i) then return false end
    local src = g.fluid_src and g.fluid_src[i]
    if src then
      for k, s in ipairs(src) do
        if not joinable(i, k, s) then return false end
      end
    end
    return true
  end

  -- pipe-to-ground at i whose normal connection faces c
  local function ptg_ok(i, c)
    if not free(i) then return false end
    local src = g.fluid_src and g.fluid_src[i]
    if src then
      local facing = neighbour(g, i, c)
      for k, s in ipairs(src) do
        if s == facing and not joinable(i, k, s) then return false end
      end
    end
    return true
  end

  local function extra(i)
    local e = 0
    if g.soft[i] then e = e + c_soft end
    if is_belt and c_near > 0 and g.belt then
      for d = 0, 3 do
        local n = neighbour(g, i, d)
        if n and g.belt[n] then e = e + c_near break end
      end
    end
    return e
  end

  -- States are tile*4 + d. Pipe-to-ground exits get their own states
  -- (N4 + tile*4 + d): from an exit only its opening connects, so an exit
  -- arrival must not block a plain-pipe arrival at the same tile.
  local N4 = g.W * g.H * 4
  local function tile_of(st) return math.floor((st % N4) / 4) end
  local gscore, parent, move, open, closed = st.gscore, st.parent, st.move, st.open, st.closed
  for _, s in ipairs(st.started and {} or opts.starts) do
    local dirs = s.dirs or { 0, 1, 2, 3 }
    for _, d in ipairs(dirs) do
      local ok = is_belt and belt_ok(s.tile, d) or (not is_belt and pipe_ok(s.tile))
      local st = s.tile * 4 + d
      if ok and not banned[st] then
        local c0 = extra(s.tile)
        if gscore[st] == nil or c0 < gscore[st] then
          gscore[st] = c0
          parent[st] = -1
          move[st] = 0
          heap_push(open, c0 + weight * h(s.tile), st)
        end
      end
    end
  end

  st.started = true
  local function relax(from, to, c, mv)
    if banned[to] or closed[to] then return end
    local ng = gscore[from] + c
    if gscore[to] == nil or ng < gscore[to] - 1e-9 then
      gscore[to] = ng
      parent[to] = from
      move[to] = mv
      heap_push(open, ng + weight * h(tile_of(to)), to)
    end
  end

  local found = st.found
  while not st.done do
    if st.expansions % 4 == 0 then job:check() end
    local at = heap_pop(open)
    if not at then break end
    if not closed[at] then
      closed[at] = true
      local i, d = tile_of(at), at % 4
      local from_ptg = at >= N4
      local goal_ok = opts.goal_tiles[i] and not from_ptg -- a pipe route never ends on an exit
      if goal_ok and opts.goal_dirs and opts.goal_dirs[i] then
        goal_ok = opts.goal_dirs[i][d]
      elseif goal_ok and is_belt and g.belt then
        -- free final direction: don't point the last belt into a foreign belt (it would side-load it)
        local o = neighbour(g, i, d)
        if o and g.belt[o] then goal_ok = false; into_refused[o] = true end
      end
      if goal_ok then found = at break end
      st.expansions = st.expansions + 1
      job:spend(20)
      if st.expansions > max_exp then break end

      if is_belt then
        local n = neighbour(g, i, d)
        if n then
          for _, d2 in ipairs({ d, (d + 1) % 4, (d + 3) % 4 }) do
            if belt_ok(n, d2) then
              relax(at, n * 4 + d2, c_step + (d2 ~= d and c_turn or 0) + extra(n), 0)
            end
          end
          if opts.allow_ug and belt_ok(n, d) then
            for k = 2, opts.ug_max or 5 do
              local m = step_to(g, n, d, k)
              if not m then break end
              if belt_ok(m, d) then
                if ug_conflict(g, n, m, d, opts.ug_name, opts.ug_max or 5, job) then
                  st.ug_refused = st.ug_refused + 1
                else
                  relax(at, m * 4 + d, k * c_step + c_ug + extra(n) + extra(m), k)
                end
              end
            end
          end
        end
      else
        -- after a pipe-to-ground exit only its opening connects: go straight on
        for d2 = 0, 3 do
          local n = (not from_ptg or d2 == d) and neighbour(g, i, d2) or nil
          if n then
            if pipe_ok(n) then relax(at, n * 4 + d2, c_step + extra(n), 0) end
            if opts.allow_ug and ptg_ok(n, M.opposite(d2)) then
              for k = 2, opts.ug_max or 10 do
                local m = step_to(g, n, d2, k)
                if not m then break end
                if ptg_ok(m, d2) and not ug_conflict(g, n, m, d2, opts.ug_name, opts.ug_max or 10, job) then
                  relax(at, N4 + m * 4 + d2, k * c_step + c_ug + extra(n) + extra(m), k)
                end
              end
            end
          end
        end
      end
    end
  end

  st.found, st.done = found, true
  local expansions, ug_refused = st.expansions, st.ug_refused
  if not found then
    return nil, { expansions = expansions, exhausted = expansions > max_exp, fluid_refused = fluid_refused,
      belt_refused = belt_refused, feed_refused = feed_refused, into_refused = into_refused, ug_refused = ug_refused }
  end

  -- reconstruct: list of {tile, d, move}
  local rev = {}
  local at = found
  while at ~= -1 do
    rev[#rev + 1] = at
    at = parent[at]
  end
  local path = {}
  for k = #rev, 1, -1 do
    local s = rev[k]
    path[#path + 1] = { tile = tile_of(s), d = s % 4, move = move[s], state = s }
  end
  return path, { expansions = expansions, cost = gscore[found], fluid_refused = fluid_refused,
    belt_refused = belt_refused, feed_refused = feed_refused, into_refused = into_refused, ug_refused = ug_refused }
end

-- Path -> placements (local tile coordinates). Belts: {kind, tile, d,
-- ug_type}. Pipes: {kind="pipe"|"ptg", tile, d (ptg: normal connection side)}.
function M.placements(g, path, kind)
  local out = {}
  for idx, p in ipairs(path) do
    if kind ~= "pipe" then
      if p.move == 0 then
        out[#out + 1] = { kind = "belt", tile = p.tile, d = p.d, state = p.state }
      else
        local entrance = step_to(g, p.tile, p.d, -p.move)
        out[#out + 1] = { kind = "ug", tile = entrance, d = p.d, ug_type = "input", state = p.state }
        out[#out + 1] = { kind = "ug", tile = p.tile, d = p.d, ug_type = "output", state = p.state }
      end
    else
      if p.move == 0 then
        out[#out + 1] = { kind = "pipe", tile = p.tile, d = 0, state = p.state }
      else
        local entrance = step_to(g, p.tile, p.d, -p.move)
        out[#out + 1] = { kind = "ptg", tile = entrance, d = M.opposite(p.d), state = p.state }
        out[#out + 1] = { kind = "ptg", tile = p.tile, d = p.d, state = p.state }
      end
    end
  end
  return out
end

-- ------------------------------------------------------------- validate
-- Replays belt placements: every belt tile may only be fed by its
-- predecessor (no side-loading into ourselves, nothing foreign feeding us),
-- and each underground entrance must pair with our own exit. Returns nil or
-- the state to ban.
function M.validate_belts(g, pl, ug_max, ug_name)
  local at = {}
  for idx, p in ipairs(pl) do at[p.tile] = { idx = idx, p = p } end
  for idx, p in ipairs(pl) do
    -- where does this placement output to?
    if p.kind == "belt" or (p.kind == "ug" and p.ug_type == "output") then
      local n = neighbour(g, p.tile, p.d)
      local nxt = pl[idx + 1]
      local target = n and at[n]
      if target and (not nxt or target.idx ~= idx + 1) then
        return target.p.state or p.state, "belt at step " .. idx .. " feeds into step " .. target.idx
      end
    end
    if p.kind == "ug" and p.ug_type == "input" then
      -- nearest underground of the same name ahead must be our exit
      local partner = pl[idx + 1]
      for k = 1, ug_max do
        local j = step_to(g, p.tile, p.d, k)
        if not j then break end
        local here = at[j]
        if (here and here.p.kind == "ug") or same_axis_ug(g, j, p.d, ug_name) then
          if not (here and here.idx == idx + 1 and partner and partner.ug_type == "output") then
            return p.state, "underground at step " .. idx .. " would pair with the wrong exit"
          end
          break
        end
      end
    end
  end
  return nil
end

-- Replays pipe placements (#15): A* states don't remember the path, so a
-- route may come back to a tile it already used (e.g. a pipe-to-ground exit
-- and later an entrance on the same tile), and an own pipe-to-ground inside
-- one of our underground spans would pair with the wrong end. Returns nil or
-- the state to ban, and why.
function M.validate_pipes(g, pl, ug_max)
  local seen = {}
  for idx, p in ipairs(pl) do
    if seen[p.tile] then
      return p.state, "step " .. idx .. " reuses the tile of step " .. seen[p.tile]
    end
    seen[p.tile] = idx
  end
  for idx, p in ipairs(pl) do
    local exit = pl[idx + 1]
    if p.kind == "ptg" and exit and exit.kind == "ptg" and exit.state == p.state then
      for k = 1, ug_max or 10 do
        local j = step_to(g, p.tile, exit.d, k)
        if not j or j == exit.tile then break end
        local o = seen[j] and pl[seen[j]]
        if o and o.kind == "ptg" then
          return p.state, "the pipe-to-ground at step " .. seen[j] .. " lies inside the underground span of step " .. idx
        end
      end
    end
  end
  return nil
end

return M
