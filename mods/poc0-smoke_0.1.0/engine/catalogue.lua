--- M15: the entities of the game sorted into families by what they do, never by their names, so a
--- mod's belts, machines, inserters, drills, pipes and poles take part like the game's own. Built from
--- a game pack (the live pack in the game; a pack from a data dump in the CLI); deterministic.
--- Only entities a player can build (pack.buildable: an item places them, not hidden) count, and never
--- Interpose's own ports.
local category = require("engine.model.category")

local catalogue = {}

local function usable(pack, name)
  return not name:find("^interpose%-") and (pack.buildable == nil or pack.buildable[name] == true)
end

--- Names of a pack group that pass `fits`, sorted by `speed` (slowest first), then by name.
local function sorted(pack, group, fits, speed)
  local list = {}
  for name, proto in pairs(pack[group] or {}) do
    if usable(pack, name) and fits(proto) then
      list[#list + 1] = name
    end
  end
  table.sort(list, function(a, b)
    local sa, sb = speed(pack[group][a]), speed(pack[group][b])
    if sa ~= sb then
      return sa < sb
    end
    return a < b
  end)
  return list
end

local function any()
  return true
end

--- How far an inserter reaches: 1 (a normal inserter) or 2 (long-handed), from its pickup vector.
function catalogue.reach(inserter)
  local p = inserter.pickup_position or { 0, 0 }
  local x, y = p[1] or p.x or 0, p[2] or p.y or 0
  return math.floor(math.max(math.abs(x), math.abs(y)) + 0.5)
end

--- The underground and splitter that go with a belt: the same speed (the longest underground first),
--- whatever their names. Either may be nil.
function catalogue.belt_family(pack, belt)
  local b = (pack.belts or {})[belt]
  if not b then
    return nil, nil
  end
  local function same(p)
    return p.speed == b.speed
  end
  local ugs = sorted(pack, "undergrounds", same, function(u)
    return -(u.max_distance or 0)
  end)
  local sps = sorted(pack, "splitters", same, function()
    return 0
  end)
  return ugs[1], sps[1]
end

--- Every belt family, slowest first: { {belt, underground, splitter, items_per_second}, ... }.
function catalogue.belts(pack)
  local out = {}
  for _, name in
    ipairs(sorted(pack, "belts", any, function(b)
      return b.speed
    end))
  do
    local ug, sp = catalogue.belt_family(pack, name)
    out[#out + 1] =
      { belt = name, underground = ug, splitter = sp, items_per_second = pack.belts[name].items_per_second }
  end
  return out
end

--- Inserters of a reach (1 or 2), electric before burner, slowest first.
function catalogue.inserters(pack, reach)
  return sorted(pack, "inserters", function(i)
    return catalogue.reach(i) == reach
  end, function(i)
    return (i.burner and 1000 or 0) + (i.rotation_speed or 0)
  end)
end

--- Crafting machines (no fixed recipe) of a category, slowest first.
function catalogue.machines(pack, cat)
  return sorted(pack, "machines", function(m)
    return not m.fixed_recipe and category.has(m.categories, cat)
  end, function(m)
    return m.crafting_speed
  end)
end

--- Furnaces of a category (furnace-type, or #31 crafting machines that smelt), slowest first.
function catalogue.furnaces(pack, cat)
  local list = sorted(pack, "furnaces", function(f)
    return category.has(f.categories, cat)
  end, function(f)
    return f.crafting_speed
  end)
  if #list == 0 then
    list = catalogue.machines(pack, cat)
  end
  return list
end

--- Mining drills for solid resources (electric before burner, slowest first): those whose resource
--- categories include one of a resource with an item result.
function catalogue.drills(pack)
  local solid = {}
  for _, r in pairs(pack.resources or {}) do
    if r.results and r.results[1] and r.results[1].type == "item" then
      solid[r.category] = true
    end
  end
  return sorted(pack, "drills", function(d)
    for _, c in ipairs(d.categories or {}) do
      if solid[c] then
        return true
      end
    end
    return false
  end, function(d)
    return (d.burner and 1000 or 0) + (d.mining_speed or 0)
  end)
end

--- A pipe and its pipe-to-ground (the first buildable of each by name), or nil.
function catalogue.pipes(pack)
  local pipe = sorted(pack, "pipes", function(p)
    return not p.underground
  end, function()
    return 0
  end)[1]
  local ptg = sorted(pack, "pipes", function(p)
    return p.underground ~= nil
  end, function(p)
    return -p.underground
  end)[1]
  return pipe, ptg
end

--- The default of a tier when none is given (as a new game has: the slowest of its kind).
--- kind: "machine", "furnace", "belt", "inserter", "long_inserter", "drill".
function catalogue.default(pack, kind)
  if kind == "machine" then
    return catalogue.machines(pack, "crafting")[1]
  elseif kind == "furnace" then
    return catalogue.furnaces(pack, "smelting")[1]
  elseif kind == "belt" then
    local b = catalogue.belts(pack)[1]
    return b and b.belt
  elseif kind == "inserter" then
    return catalogue.inserters(pack, 1)[1]
  elseif kind == "long_inserter" then
    return catalogue.inserters(pack, 2)[1]
  elseif kind == "drill" then
    return catalogue.drills(pack)[1]
  end
  return nil
end

return catalogue
