--- F10: the game pack built from the running game's prototypes, so the engine sees exactly the recipes
--- and entities of this save (including other mods'). Same shape as tools/make_pack.lua builds from
--- a data dump; an in-game test compares the two for the base game.
local live_pack = {}

local RECIPE_DEFAULT_TIME = 0.5
local BELT_ITEMS_PER_SPEED = 480

local function size_of(box)
  local lt, rb = box.left_top or box[1], box.right_bottom or box[2]
  local x1, y1 = lt.x or lt[1], lt.y or lt[2]
  local x2, y2 = rb.x or rb[1], rb.y or rb[2]
  return { math.ceil(x2 - x1), math.ceil(y2 - y1) }
end

local function vec(v)
  return { v.x or v[1], v.y or v[2] }
end

local function by_type_name(a, b)
  if a.type ~= b.type then
    return a.type < b.type
  end
  return a.name < b.name
end

-- sorted by type and name, like tools/make_pack.lua: the engine must not depend on the order
-- the chance a product is given: `probability` up to 2.0; since 2.1 `independent_probability`, or a
-- share [min, max] of one roll (`shared_probability`, e.g. uranium processing); nil when always given
local function chance(p)
  local c = p.independent_probability or p.probability
  if p.shared_probability then
    c = (c or 1) * (p.shared_probability.max - p.shared_probability.min)
  end
  return c ~= 1 and c or nil
end

local function products(list)
  local out = {}
  for _, p in ipairs(list or {}) do
    out[#out + 1] = {
      type = p.type,
      name = p.name,
      amount = p.amount,
      amount_min = p.amount_min,
      amount_max = p.amount_max,
      probability = chance(p),
    }
  end
  table.sort(out, by_type_name)
  return out
end

-- the game adds a "parameters" category to every machine for parameter recipes, which the engine
-- leaves out anyway
local function sorted_keys(set)
  local out = {}
  for k in pairs(set or {}) do
    if k ~= "parameters" then
      out[#out + 1] = k
    end
  end
  table.sort(out)
  return out
end

-- a sorted copy of an array of names (recipe and fuel categories since Factorio 2.1)
local function sorted_list(list)
  local out = {}
  for i, v in ipairs(list or {}) do
    out[i] = v
  end
  table.sort(out)
  return out
end

local function entities_of(type_name)
  return prototypes.get_entity_filtered({ { filter = "type", type = type_name } })
end

--- Build the pack. Cached in a module local: prototypes cannot change while a save runs.
local cache
--- M13: which of a machine's fluid boxes each fluid of a recipe uses: its index among the boxes of
--- that kind (inputs for ingredients, outputs for results). A recipe may name it (fluidbox_index);
--- otherwise the fluids take the free boxes in the recipe's order (as the game assigns them).
local function recipe_fluid_boxes(ingredients, results)
  local out, any = { inputs = {}, outputs = {} }, false
  for _, side in ipairs({ { ingredients, out.inputs }, { results, out.outputs } }) do
    local used = {}
    for _, f in ipairs(side[1] or {}) do
      if f.type == "fluid" and f.fluidbox_index and f.fluidbox_index > 0 then
        side[2][f.name] = f.fluidbox_index
        used[f.fluidbox_index] = true
      end
    end
    local next_free = 1
    for _, f in ipairs(side[1] or {}) do
      if f.type == "fluid" and not side[2][f.name] then
        while used[next_free] do
          next_free = next_free + 1
        end
        side[2][f.name] = next_free
        used[next_free] = true
      end
      any = any or f.type == "fluid"
    end
  end
  return any and out or nil
end

-- M13: fluid boxes, the same as tools/make_pack.lua builds them from the data dump
local function turn(p, k)
  local x, y = p.x, p.y
  for _ = 1, k do
    x, y = -y, x
  end
  return { x = x + 0, y = y + 0 }
end
local function xy(p)
  return { x = p.x or p[1], y = p.y or p[2] }
end
local function fluid_boxes(entity)
  local out = {}
  for _, b in ipairs(entity.fluidbox_prototypes or {}) do
    local connections = {}
    for _, c in ipairs(b.pipe_connections or {}) do
      if (c.connection_type or "normal") == "normal" then
        local positions = {}
        for k = 0, 3 do
          positions[k + 1] = c.positions and xy(c.positions[k + 1]) or turn(xy(c.position), k)
        end
        connections[#connections + 1] = {
          direction = c.direction or 0,
          flow = c.flow_direction or "input-output",
          positions = positions,
        }
      end
    end
    if #connections > 0 then
      out[#out + 1] = { production = b.production_type or "none", connections = connections }
    end
  end
  return #out > 0 and out or nil
end

-- a recipe's surface conditions, as {property, min, max} (nil: anywhere)
local function conditions(list)
  if not list or #list == 0 then
    return nil
  end
  local out = {}
  for i, c in ipairs(list) do
    out[i] = { property = c.property, min = c.min, max = c.max }
  end
  return out
end

function live_pack.get()
  if cache then
    return cache
  end
  local pack = {
    pack = { name = "live", factorio_version = script.active_mods.base },
    recipes = {},
    machines = {},
    belts = {},
    undergrounds = {},
    splitters = {},
    inserters = {},
    drills = {},
    resources = {},
    furnaces = {},
    fuels = {},
    poles = {},
    pipes = {},
  }
  for name, r in pairs(prototypes.recipe) do
    if not r.parameter then
      pack.recipes[name] = {
        categories = sorted_list(r.categories),
        time = r.energy or RECIPE_DEFAULT_TIME,
        ingredients = products(r.ingredients),
        results = products(r.products),
        fluid_boxes = recipe_fluid_boxes(r.ingredients, r.products),
        surface_conditions = conditions(r.surface_conditions), -- Space Age: e.g. pressure 4000 only
      }
    end
  end
  -- surface properties and their defaults (a surface without a value has the default)
  pack.surface_properties = {}
  for name, sp in pairs(prototypes.surface_property) do
    pack.surface_properties[name] = sp.default_value
  end
  for name, m in pairs(entities_of("assembling-machine")) do
    local burner = m.burner_prototype
    pack.machines[name] = {
      crafting_speed = m.get_crafting_speed(),
      categories = sorted_keys(m.crafting_categories),
      size = size_of(m.collision_box),
      fixed_recipe = m.fixed_recipe and m.fixed_recipe.name or nil,
      fluid_boxes = fluid_boxes(m),
      -- #31: a burner crafting machine (Krastorio 2 turns furnaces into assemblers) burns fuel
      burner = burner and true or nil,
      energy_usage = burner and m.energy_usage * 60 or nil, -- joules per tick -> watts
      fuel_categories = burner and sorted_keys(burner.fuel_categories) or nil,
    }
  end
  for name, b in pairs(entities_of("transport-belt")) do
    pack.belts[name] =
      { speed = b.belt_speed, items_per_second = b.belt_speed * BELT_ITEMS_PER_SPEED, size = size_of(b.collision_box) }
  end
  for name, u in pairs(entities_of("underground-belt")) do
    pack.undergrounds[name] =
      { max_distance = u.max_underground_distance, speed = u.belt_speed, size = size_of(u.collision_box) }
  end
  for name, sp in pairs(entities_of("splitter")) do
    pack.splitters[name] = { speed = sp.belt_speed, size = size_of(sp.collision_box) }
  end
  for name, i in pairs(entities_of("inserter")) do
    pack.inserters[name] = {
      pickup_position = vec(i.inserter_pickup_position),
      insert_position = vec(i.inserter_drop_position),
      rotation_speed = i.get_inserter_rotation_speed(),
      extension_speed = i.get_inserter_extension_speed(),
      size = size_of(i.collision_box),
      burner = i.burner_prototype ~= nil or nil,
    }
  end
  for _, group in ipairs({ "pipe", "pipe-to-ground" }) do
    for name, p in pairs(entities_of(group)) do
      local reach
      for _, c in ipairs(p.fluidbox_prototypes[1] and p.fluidbox_prototypes[1].pipe_connections or {}) do
        if c.connection_type == "underground" then
          reach = c.max_underground_distance
        end
      end
      pack.pipes[name] = { underground = reach }
    end
  end
  for name, p in pairs(entities_of("electric-pole")) do
    pack.poles[name] =
      { size = size_of(p.collision_box), supply = p.get_supply_area_distance(), reach = p.get_max_wire_distance() }
  end
  for name, d in pairs(entities_of("mining-drill")) do
    pack.drills[name] = {
      size = size_of(d.collision_box),
      mining_speed = d.mining_speed,
      radius = d.mining_drill_radius,
      drop = vec(d.vector_to_place_result),
      categories = sorted_keys(d.resource_categories),
      burner = d.burner_prototype ~= nil or nil,
      fluid_boxes = fluid_boxes(d),
    }
  end
  for name, f in pairs(entities_of("furnace")) do
    local burner = f.burner_prototype
    pack.furnaces[name] = {
      crafting_speed = f.get_crafting_speed(),
      categories = sorted_keys(f.crafting_categories),
      size = size_of(f.collision_box),
      energy_usage = f.energy_usage * 60, -- joules per tick -> watts
      fuel_categories = burner and sorted_keys(burner.fuel_categories) or nil,
    }
  end
  for name, i in pairs(prototypes.item) do
    if i.fuel_value and i.fuel_value > 0 then
      pack.fuels[name] = { value = i.fuel_value, categories = sorted_list(i.fuel_categories) }
    end
  end
  for name, r in pairs(entities_of("resource")) do
    local m = r.mineable_properties
    pack.resources[name] = {
      category = r.resource_category,
      mining_time = m.mining_time,
      results = products(m.products),
      fluid = m.required_fluid,
      infinite = r.infinite_resource or nil,
      normal = r.infinite_resource and r.normal_resource_amount or nil,
      minimum = r.infinite_resource and r.minimum_resource_amount or nil,
    }
  end
  -- M15: the entities a player can build: an item places them, and they are not hidden
  pack.buildable = {}
  for _, group in ipairs({
    "machines",
    "belts",
    "undergrounds",
    "splitters",
    "inserters",
    "drills",
    "furnaces",
    "poles",
    "pipes",
  }) do
    for name in pairs(pack[group]) do
      local e = prototypes.entity[name]
      if e and not e.hidden and #(e.items_to_place_this or {}) > 0 then
        pack.buildable[name] = true
      end
    end
  end
  cache = pack
  return pack
end

return live_pack
