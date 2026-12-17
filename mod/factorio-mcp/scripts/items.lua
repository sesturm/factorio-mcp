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

-- ------------------------------------------- handing items out (#64)
--
-- Items a character hands out (insert_items, service_vehicle, turret and
-- fuel service, items put into a placed building) come from its main
-- inventory only. LuaControl.get_item_count/remove_item on a character cover
-- every inventory, so a whole-character count let a hand-out take the
-- magazines out of its own gun, its worn armor or its trash.

-- The character's main inventory, or nil when it can't be read.
function M.main_inventory(c)
  local ok, inv = pcall(function() return c.get_main_inventory() end)
  if ok then return inv end
  return nil
end

-- Why a hand-out count is missing: an unread inventory is not an empty one.
M.MAIN_UNREADABLE = "I can't read my main inventory"

-- How many of `key` are in the inventory `inv`, or nil and the reason when
-- it can't be read or counted (callers refuse or hold, never assume 0).
function M.count_in(inv, key)
  if not inv then return nil, M.MAIN_UNREADABLE end
  local ok, n = pcall(M.count, inv, key)
  if not ok or type(n) ~= "number" then return nil, M.MAIN_UNREADABLE end
  return n
end

-- How many of `key` the character can hand out (main inventory only), or
-- nil and the reason when its main inventory can't be read. 0 means it is
-- really not there.
function M.count_main(c, key)
  return M.count_in(M.main_inventory(c), key)
end

-- Remove up to `n` of `key` from the main inventory (after they went
-- elsewhere by spec). Returns how many were removed.
function M.remove_from_main(c, key, n)
  local main = M.main_inventory(c)
  if not main or n <= 0 then return 0 end
  return main.remove(M.spec(key, n))
end

-- Inventories that are never handed out, in the order they are named.
local KEPT = {
  { "character_guns", "gun slots" },
  { "character_ammo", "ammo slots" },
  { "character_armor", "armor slot" },
  { "character_trash", "trash slots" },
}

-- "10 more are in my ammo slots and are not handed out" when the character
-- holds `key` outside its main inventory, else nil.
function M.kept_note(c, key)
  local total, where = 0, {}
  for _, k in ipairs(KEPT) do
    local n = 0
    pcall(function()
      local idx = defines.inventory[k[1]]
      local inv = idx and c.get_inventory(idx)
      if inv then n = M.count(inv, key) end
    end)
    if n > 0 then
      total = total + n
      where[#where + 1] = k[2]
    end
  end
  if total == 0 then return nil end
  return string.format("%d more %s in my %s and %s not handed out", total, total == 1 and "is" or "are",
    table.concat(where, " and "), total == 1 and "is" or "are")
end

-- "I only had 20; 10 more are in my ammo slots and are not handed out" when
-- the main inventory held fewer of `key` than `wanted` (`have` of them), else
-- nil. Reported alongside any other limit (a full destination), never instead.
function M.shortfall_note(c, key, have, wanted)
  if have >= wanted then return nil end
  local kept = M.kept_note(c, key)
  return string.format("I only had %d", have) .. (kept and ("; " .. kept) or "")
end

-- An entity's name for a message; "target" when it has none to read.
function M.entity_label(e)
  local ok, name = pcall(function() return e.name end)
  if ok and type(name) == "string" and name ~= "" then return name end
  return "target"
end

-- Move up to `count` of `key` from a character's main inventory into `dst`,
-- stack by stack (data kept). Equipped guns, ammo, armor and trash are never
-- taken (#64). Returns how many moved.
function M.move_from_character(c, dst, key, count)
  local main = M.main_inventory(c)
  if not main then return 0 end
  return M.move(main, dst, key, count)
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
