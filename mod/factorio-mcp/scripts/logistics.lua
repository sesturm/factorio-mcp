-- logistic_network (0.3.5): the force's logistic networks on the character's
-- surface — cells and roboports, construction and logistic robots (all and
-- idle), what the logistic chests hold by chest type, and the open requests.
-- The force's own buildings are known by definition (no fog check).
local companion = require("scripts.companion")
local items = require("scripts.items")

local M = {}

local MAX_ITEMS_PER_TYPE = 40
local MAX_REQUESTS = 40
local MAX_NETWORKS = 20

local function r1(v) return math.floor(v * 10 + 0.5) / 10 end

local function contents(e)
  local out = {}
  local ok = pcall(function()
    local inv = e.get_inventory(defines.inventory.chest)
    if inv then out = items.inventory_map(inv) end
  end)
  if not ok then out = {} end
  return out
end

-- {name, quality?, count} entries from a requester point: the compiled
-- filters, else the active sections (2.x logistic sections).
local function request_filters(point)
  local out = {}
  local compiled = nil
  pcall(function() compiled = point.filters end)
  if type(compiled) == "table" and #compiled > 0 then
    for _, f in ipairs(compiled) do
      if f.name and (f.count or 0) > 0 then out[#out + 1] = { key = items.key(f.name, f.quality), count = f.count } end
    end
    return out
  end
  pcall(function()
    for i = 1, point.sections_count or 0 do
      local sec = point.get_section(i)
      if sec and sec.active ~= false then
        for _, f in ipairs(sec.filters or {}) do
          local v = f.value
          local name = v and (type(v) == "table" and v.name or v)
          local q = v and type(v) == "table" and v.quality or nil
          if name and (f.min or 0) > 0 then out[#out + 1] = { key = items.key(name, q), count = f.min } end
        end
      end
    end
  end)
  return out
end

-- items on their way to a requester: {name -> count} or an array of {name, count}
local function incoming_map(point)
  local m = {}
  pcall(function()
    local t = point.targeted_items_deliver
    if type(t) ~= "table" then return end
    for k, v in pairs(t) do
      if type(v) == "table" then
        local key = items.key(v.name, v.quality)
        m[key] = (m[key] or 0) + (v.count or 0)
      elseif type(k) == "string" then
        m[k] = (m[k] or 0) + v
      end
    end
  end)
  return m
end

local function owner_label(e)
  if not (e and e.valid ~= false) then return "?" end
  if e.type == "character" or e.name == "character" then
    local n = nil
    pcall(function() n = companion.name_of(e) end)
    if not n then pcall(function() n = e.player and e.player.name end) end
    return "character " .. (n or "?")
  end
  return e.name
end

local function describe(net)
  local n = {
    id = net.network_id,
    construction = { all = net.all_construction_robots or 0, available = net.available_construction_robots or 0 },
    logistic = { all = net.all_logistic_robots or 0, available = net.available_logistic_robots or 0 },
  }
  -- cells: roboports (fixed) and personal roboports (mobile)
  local roboports, mobile = 0, 0
  local x1, y1, x2, y2 = math.huge, math.huge, -math.huge, -math.huge
  for _, cell in ipairs(net.cells or {}) do
    local o = cell.owner
    if cell.mobile then
      mobile = mobile + 1
    elseif o then
      roboports = roboports + 1
      x1, y1 = math.min(x1, o.position.x), math.min(y1, o.position.y)
      x2, y2 = math.max(x2, o.position.x), math.max(y2, o.position.y)
    end
  end
  n.cells = #(net.cells or {})
  n.roboports = roboports
  n.mobile_cells = mobile
  if roboports > 0 then n.area = { x1 = r1(x1), y1 = r1(y1), x2 = r1(x2), y2 = r1(y2) } end

  -- logistic chests by mode (storage, passive-provider, ...)
  local seen, storage = {}, {}
  local function add_chest(e)
    if not (e and e.valid ~= false) or e.type ~= "logistic-container" then return end
    local id = e.unit_number or (e.position.x .. "," .. e.position.y)
    if seen[id] then return end
    seen[id] = true
    local mode = nil
    pcall(function() mode = e.prototype.logistic_mode end)
    mode = mode or e.name
    local s = storage[mode]
    if not s then s = { chests = 0, items = {}, total = 0 }; storage[mode] = s end
    s.chests = s.chests + 1
    for k, v in pairs(contents(e)) do
      s.items[k] = (s.items[k] or 0) + v
      s.total = s.total + v
    end
  end
  for _, list in ipairs({ net.storages or {}, net.providers or {}, net.requesters or {} }) do
    for _, e in ipairs(list) do add_chest(e) end
  end
  for _, s in pairs(storage) do
    local arr = {}
    for k, v in pairs(s.items) do arr[#arr + 1] = { k, v } end
    if #arr > MAX_ITEMS_PER_TYPE then
      table.sort(arr, function(p, q) return p[2] > q[2] end)
      local keep = {}
      for i = 1, MAX_ITEMS_PER_TYPE do keep[arr[i][1]] = arr[i][2] end
      s.more_items = #arr - MAX_ITEMS_PER_TYPE
      s.items = keep
    end
  end
  n.storage = storage

  -- open requests, summed per item
  local req, order = {}, {}
  local requesters = 0
  for _, point in ipairs(net.requester_points or {}) do
    local owner = point.owner
    local filters = request_filters(point)
    if #filters > 0 then
      requesters = requesters + 1
      local incoming = incoming_map(point)
      for _, f in ipairs(filters) do
        local have = 0
        pcall(function() have = items.count(owner, f.key) end)
        local inc = incoming[f.key] or 0
        local missing = f.count - have - inc
        if missing > 0 then
          local r = req[f.key]
          if not r then
            r = { item = f.key, requested = 0, have = 0, incoming = 0, missing = 0, requesters = 0, owners = {} }
            req[f.key] = r
            order[#order + 1] = f.key
          end
          r.requested = r.requested + f.count
          r.have = r.have + have
          r.incoming = r.incoming + inc
          r.missing = r.missing + missing
          r.requesters = r.requesters + 1
          if #r.owners < 3 then
            r.owners[#r.owners + 1] = { name = owner_label(owner), x = r1(owner.position.x), y = r1(owner.position.y) }
          end
        end
      end
    end
  end
  local requests = {}
  for _, k in ipairs(order) do
    local r = req[k]
    r.in_network = 0
    pcall(function()
      local name, q = items.parse(k)
      r.in_network = (q == "normal") and net.get_item_count(name) or net.get_item_count({ name = name, quality = q })
    end)
    requests[#requests + 1] = r
  end
  table.sort(requests, function(p, q) return p.missing > q.missing end)
  local more = math.max(0, #requests - MAX_REQUESTS)
  while #requests > MAX_REQUESTS do table.remove(requests) end
  n.requests = requests
  n.more_requests = more
  n.requesters = requesters
  return n
end

function M.logistic_network(params)
  local c = companion.require_companion()
  local surface, force = c.surface, c.force
  local nets = {}
  local x, y = tonumber(params.x), tonumber(params.y)
  if (x == nil) ~= (y == nil) then error("logistic_network: give both x and y, or neither") end
  if x then
    local net = surface.find_logistic_network_by_position({ x = x, y = y }, force)
    if not net then
      error(string.format("no logistic network of your force covers (%g, %g)", x, y))
    end
    nets[1] = net
  else
    local by_surface = force.logistic_networks or {}
    for _, net in ipairs(by_surface[surface.name] or {}) do
      if net.valid ~= false then nets[#nets + 1] = net end
    end
  end
  local out = {}
  for _, net in ipairs(nets) do out[#out + 1] = describe(net) end
  -- fixed networks first, biggest first; personal-roboport-only ones last
  table.sort(out, function(p, q)
    if (p.roboports > 0) ~= (q.roboports > 0) then return p.roboports > 0 end
    return p.cells > q.cells
  end)
  local more = math.max(0, #out - MAX_NETWORKS)
  while #out > MAX_NETWORKS do table.remove(out) end
  return { surface = surface.name, networks = out, more = more, at = x and { x = x, y = y } or nil }
end

return M
