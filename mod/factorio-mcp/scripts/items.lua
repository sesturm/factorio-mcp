-- Item names with quality. Normal-quality items keep their plain name; any
-- other quality is written "name@quality" (e.g. "iron-plate@rare"). The same
-- syntax is accepted wherever a tool takes item names.
local M = {}

function M.key(name, quality)
  local q = quality
  if q ~= nil and type(q) ~= "string" then q = q.name end -- LuaQualityPrototype is userdata
  if q == nil or q == "normal" then return name end
  return name .. "@" .. q
end

-- "iron-plate@rare" -> "iron-plate", "rare"; "iron-plate" -> "iron-plate", "normal"
function M.parse(key)
  local name, quality = string.match(key, "^(.-)@([%w%-_]+)$")
  if name and name ~= "" then return name, quality end
  return key, "normal"
end

-- LuaInventory.get_contents() in 2.x: array of {name, count, quality}.
function M.inventory_map(inv)
  local out = {}
  if not inv then return out end
  for _, it in ipairs(inv.get_contents()) do
    local k = M.key(it.name, it.quality)
    out[k] = (out[k] or 0) + it.count
  end
  return out
end

-- Item stack spec for insert/remove_item/get_item_count from a key.
function M.spec(key, count)
  local name, quality = M.parse(key)
  return { name = name, quality = quality, count = count }
end

function M.count(owner, key)
  local name, quality = M.parse(key)
  if quality == "normal" then return owner.get_item_count(name) end
  return owner.get_item_count({ name = name, quality = quality })
end

-- ------------------------------------------------- moves that keep item data
--
-- An item's data lives on its LuaItemStack, not in a {name, count} spec: a
-- modular armor's equipment grid, a blueprint, a magazine's remaining rounds,
-- a damaged item's health. insert(spec) makes a fresh item and remove(spec)
-- destroys the original, so moving by spec loses the data (WERKZEUG-TODO 33:
-- an armor taken out of a corpse came back with an empty grid). Moves go
-- stack by stack instead: a whole stack is inserted as the LuaItemStack
-- itself (insert copies its data and quality), then cleared at the source.

-- LuaItemStack.quality is a LuaQualityPrototype — userdata, not a table
-- (a type(q) == "table" check missed it, and no stack ever matched).
local function quality_name(st)
  local q = st.quality
  if q ~= nil and type(q) ~= "string" then q = q.name end
  return q or "normal"
end

-- Does this (readable) stack hold `name` at `quality`?
function M.stack_matches(st, name, quality)
  return st ~= nil and st.valid_for_read and st.name == name and quality_name(st) == (quality or "normal")
end

-- Take `n` off a stack after `n` of it went elsewhere.
local function shrink(st, n)
  if n >= st.count then st.clear() else st.count = st.count - n end
end

-- Move up to `count` of `key` out of the inventory `src` into `dst` (an
-- inventory or an entity — anything with insert). Returns how many moved.
-- Only what `dst` accepted leaves `src`: nothing is removed and given back.
function M.move(src, dst, key, count)
  if not src or count <= 0 then return 0 end
  local name, quality = M.parse(key)
  local moved = 0
  for i = 1, #src do
    if moved >= count then break end
    local st = src[i]
    if M.stack_matches(st, name, quality) then
      local want = math.min(st.count, count - moved)
      local put = 0
      if want >= st.count then
        put = dst.insert(st) -- the stack itself: grid, blueprint, rounds, health come along
      else
        -- part of a stack (plain items, or ammo past the first magazine)
        put = dst.insert({ name = name, quality = quality, count = want })
      end
      if put > 0 then shrink(st, put) end
      moved = moved + put
      if put < want then break end -- dst is full
    end
  end
  return moved
end

-- Move up to `count` of `key` from a character into `dst`: its main
-- inventory stack by stack (data kept), then whatever else it holds the
-- character's own way (remove_item over its other inventories). Returns how
-- many moved.
function M.move_from_character(c, dst, key, count)
  local main = c.get_main_inventory and c.get_main_inventory() or nil
  local moved = main and M.move(main, dst, key, count) or 0
  if moved < count then
    local rest = math.min(count - moved, M.count(c, key))
    if rest > 0 then
      local put = dst.insert(M.spec(key, rest))
      if put > 0 then c.remove_item(M.spec(key, put)) end
      moved = moved + put
    end
  end
  return moved
end

-- Give a stack to a character; what doesn't fit is dropped on the ground
-- next to it — never onto a belt (spill_item_stack's allow_belts defaults to
-- true, which put stray items on nearby belts), and left for pickup. Returns
-- how many were dropped.
function M.give(c, stack)
  local kept = c.insert(stack)
  local left = (stack.count or 0) - kept
  if left > 0 then
    local ok = pcall(c.surface.spill_item_stack, {
      position = c.position,
      stack = { name = stack.name, count = left, quality = stack.quality },
      force = c.force,
      enable_looted = true,
      allow_belts = false,
    })
    if not ok then return 0 end
  end
  return math.max(left, 0)
end

return M
