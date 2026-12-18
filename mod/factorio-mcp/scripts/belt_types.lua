-- The entity types that are belts (they carry items, and a character on
-- them): one list for every module that needs it.
local M = {}

M.LIST = { "transport-belt", "underground-belt", "splitter", "loader", "loader-1x1", "linked-belt", "lane-splitter" }
M.SET = {}
for _, t in ipairs(M.LIST) do M.SET[t] = true end

return M
