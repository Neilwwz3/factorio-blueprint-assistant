--- The furnace tier: a furnace of the game pack, or (#31) a crafting machine that smelts. Krastorio 2
--- turns every smelting furnace into an assembling machine, which takes its recipe like any assembler
--- (and a burner one still burns fuel).
local category = require("engine.model.category")

local furnace = {}

--- The prototype for this furnace name and whether it needs its recipe set (an assembler that
--- smelts), or nil when the pack has no such furnace.
---@return any proto, boolean needs_recipe
function furnace.find(pack, name)
  local f = name and (pack.furnaces or {})[name]
  if f then
    return f, false
  end
  local m = name and (pack.machines or {})[name]
  if m and not m.fixed_recipe and category.has(m.categories, "smelting") then
    return m, true
  end
  return nil, false
end

return furnace
