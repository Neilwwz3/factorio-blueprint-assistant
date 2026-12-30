--- Category lists: a recipe's categories, a machine's crafting categories, a fuel's categories.
--- Since Factorio 2.1 a recipe (and a fuel) has a list of categories instead of one; a machine can
--- make a recipe (burn a fuel) when the two lists share a name. Lists are arrays of names.
local category = {}

--- True when `list` holds `name`.
function category.has(list, name)
  for _, c in ipairs(list or {}) do
    if c == name then
      return true
    end
  end
  return false
end

--- True when the two lists share a name.
function category.shared(a, b)
  for _, c in ipairs(a or {}) do
    if category.has(b, c) then
      return true
    end
  end
  return false
end

return category
