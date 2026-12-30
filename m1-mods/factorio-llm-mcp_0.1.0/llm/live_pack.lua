--- M3 (factorio-llm-mcp): runtime pack builder for the vendored Interpose engine (engine/).
---
--- This is the drop-in migration of the original Interpose `scripts/live_pack.lua` (the one that was
--- NOT vendored with the engine). The engine (engine/solve.lua, engine/problem.lua, engine/ratios.lua,
--- engine/catalogue.lua, engine/blueprint.lua, engine/validate/*, engine/power.lua, engine/placement/*,
--- engine/fluids.lua) is a *pure* consumer of `pack`: it never builds one and never touches runtime
--- globals. This module is the missing half: it reads the running game's prototypes and builds the exact
--- `pack` table the engine expects.
---
--- Hardening vs. the original: every prototype field read is pcall-wrapped (helper G/C/call0). The
--- original threw on removed keys under some Factorio builds; llm/derive_supply_chain.lua already proved
--- pcall-wrapping is required for the 2.1.x runtime. Reads reuse the M2-confirmed API surface:
---   prototypes.recipe / prototypes.item / prototypes.fluid / prototypes.surface_property /
---   prototypes.get_entity_filtered({ {filter="type", type=...} }) / prototypes.entity (all control-stage)
--- and crafting_speed via the DOT method `e.get_crafting_speed()` (NOT `e:get_crafting_speed()`, which
--- Factorio misinterprets as a quality arg -> "Invalid QualityID").
---
--- Constraints honoured:
---   * No data-phase / scripts.* / live_pack-old dependency. Only control-stage `prototypes`/`script`.
---   * Does NOT call engine.solve (that is the handler's job); it only produces `pack`.
---   * Deterministic output (sorted) so engine results are reproducible.
---
--- Pack schema produced (every group the engine reads; verified by grepping engine/ for `pack.`/`pack[`):
---   pack.pack            { name="live", factorio_version=<base> }  -- METADATA, NOT read by engine
---   pack.recipes[name]   { categories[], time, ingredients[], results[], fluid_boxes|nil, surface_conditions|nil }
---   pack.machines[name]  { crafting_speed, categories[], size{w,h}, fixed_recipe|nil, fluid_boxes|nil,
---                          burner|nil, energy_usage|nil, fuel_categories[]|nil }
---   pack.belts[name]     { speed, items_per_second, size{w,h} }
---   pack.undergrounds[name] { max_distance, speed, size{w,h} }
---   pack.splitters[name] { speed, size{w,h} }
---   pack.inserters[name] { pickup_position{x,y}, insert_position{x,y}, rotation_speed, extension_speed,
---                          size{w,h}, burner|nil }
---   pack.drills[name]    { size{w,h}, mining_speed, radius, drop{x,y}, categories[], burner|nil,
---                          fluid_boxes|nil }
---   pack.resources[name] { category, mining_time, results[], fluid|nil, infinite|nil, normal|nil,
---                          minimum|nil }
---   pack.furnaces[name]  { crafting_speed, categories[], size{w,h}, energy_usage|nil, fuel_categories[]|nil }
---   pack.fuels[item]     { value, categories[] }
---   pack.poles[name]     { size{w,h}, supply, reach }
---   pack.pipes[name]     { underground|nil }
---   pack.surface_properties[prop] = default_value (number)
---   pack.buildable[name] = true
--- (No pack.items / pack.fluids / pack.categories / pack.technologies: the engine identifies fluids and
---  items from recipe ingredient/result `.type`, not from separate tables.)
---
--- Usage:
---   local live_pack = require("llm.live_pack")
---   local pack = live_pack.build()
---   local result, errors = engine.solve(problem, pack)   -- problem built by the handler (see m3-engine-api.md)

local live_pack = {}

local RECIPE_DEFAULT_TIME = 0.5
local BELT_ITEMS_PER_SPEED = 480

--- ---- safe runtime reads -----------------------------------------------------
--- 2.1.x throws on removed keys; never let a prototype read escape.
local function G(obj, k)
  local ok, v = pcall(function() return obj[k] end)
  return ok and v or nil
end
--- safe container for pairs()/ipairs() (nil -> empty table, never crash)
local function C(t)
  return type(t) == "table" and t or {}
end
--- pcall a 0-arg method (e.g. m.get_crafting_speed); returns value or nil
local function call0(f)
  local ok, v = pcall(f)
  return ok and v or nil
end

--- ---- geometry helpers ------------------------------------------------------
local function size_of(box)
  box = C(box)
  local lt, rb = box.left_top or box[1], box.right_bottom or box[2]
  if not (lt and rb) then
    --- [GAP] collision_box unavailable: assume 1x1 so blueprint.load never indexes size[1]/size[2] and crashes.
    return { 1, 1 }
  end
  local x1, y1 = lt.x or lt[1], lt.y or lt[2]
  local x2, y2 = rb.x or rb[1], rb.y or rb[2]
  return { math.ceil(x2 - x1), math.ceil(y2 - y1) }
end

local function vec(v)
  v = C(v)
  return { v.x or v[1] or 0, v.y or v[2] or 0 }
end

local function by_type_name(a, b)
  if G(a, "type") ~= G(b, "type") then
    return G(a, "type") < G(b, "type")
  end
  return G(a, "name") < G(b, "name")
end

-- sorted by type and name, like tools/make_pack.lua: the engine must not depend on the order
-- the chance a product is given: `probability` up to 2.0; since 2.1 `independent_probability`, or a
-- share [min, max] of one roll (`shared_probability`, e.g. uranium processing); nil when always given
local function chance(p)
  p = C(p)
  local c = G(p, "independent_probability") or G(p, "probability")
  local sp = G(p, "shared_probability")
  if sp then
    local lo = G(sp, "min") or 0
    local hi = G(sp, "max") or 0
    c = (c or 1) * (hi - lo)
  end
  return c ~= 1 and c or nil
end

-- Resolve a product/ingredient amount. The engine reads ONLY `.amount` (ratios.lua:413, rows.lua,
-- score.lua) and never amount_min/amount_max. A ranged (probability) product has `amount = nil` but a
-- [min, max] range; use the mean so the engine's single-amount math does not divide by nil and crash.
-- For the normal fixed-amount case this returns p.amount unchanged.
local function product_amount(p)
  local a = G(p, "amount")
  if a ~= nil then
    return a
  end
  local lo, hi = G(p, "amount_min"), G(p, "amount_max")
  if lo ~= nil and hi ~= nil then
    --- [GAP] engine reads only .amount; ranged product -> representative mean ((min+max)/2).
    return (lo + hi) / 2
  end
  return a -- still nil: data is malformed; engine will report rather than us crashing here
end

-- build one ingredient/result entry (the shape the engine reads from recipes.resources[].ingredients/results)
local function products(list)
  list = C(list)
  local out = {}
  for _, p in ipairs(list) do
    out[#out + 1] = {
      type = G(p, "type"),
      name = G(p, "name"),
      amount = product_amount(p),
      amount_min = G(p, "amount_min"),
      amount_max = G(p, "amount_max"),
      probability = chance(p),
    }
  end
  table.sort(out, by_type_name)
  return out
end

-- category list from either a dict {name=true} (machine crafting_categories) or an array {"crafting", ...}
-- (recipe categories). Strips the dummy "parameters" category machines gain for parameter recipes.
local function cat_list(obj)
  obj = C(obj)
  local res = {}
  for k, v in pairs(obj) do
    local name
    if type(v) == "string" then
      name = v -- array form
    elseif type(k) == "string" and type(v) ~= "string" then
      name = k -- dict form
    end
    if name and name ~= "parameters" then
      res[#res + 1] = name
    end
  end
  table.sort(res)
  return res
end

-- a sorted copy of an array of names (recipe and fuel categories since Factorio 2.1)
local function sorted_list(list)
  list = C(list)
  local out = {}
  for i, v in ipairs(list) do
    out[i] = v
  end
  table.sort(out)
  return out
end

local function entities_of(type_name)
  local ok, ents = pcall(function()
    return prototypes.get_entity_filtered({ { filter = "type", type = type_name } })
  end)
  return ok and C(ents) or {}
end

-- M13: which of a machine's fluid boxes each fluid of a recipe uses: its index among the boxes of
-- that kind (inputs for ingredients, outputs for results). A recipe may name it (fluidbox_index);
-- otherwise the fluids take the free boxes in the recipe's order (as the game assigns them).
local function recipe_fluid_boxes(ingredients, results)
  ingredients, results = C(ingredients), C(results)
  local out, any = { inputs = {}, outputs = {} }, false
  for _, side in ipairs({ { ingredients, out.inputs }, { results, out.outputs } }) do
    local used = {}
    for _, f in ipairs(side[1]) do
      f = C(f)
      local fi = G(f, "fluidbox_index")
      if G(f, "type") == "fluid" and fi and fi > 0 then
        side[2][G(f, "name")] = fi
        used[fi] = true
      end
    end
    local next_free = 1
    for _, f in ipairs(side[1]) do
      f = C(f)
      if G(f, "type") == "fluid" and not side[2][G(f, "name")] then
        while used[next_free] do
          next_free = next_free + 1
        end
        side[2][G(f, "name")] = next_free
        used[next_free] = true
      end
      any = any or G(f, "type") == "fluid"
    end
  end
  return any and out or nil
end

-- M13: fluid boxes, the same as tools/make_pack.lua builds them from the data dump
local function xy(p)
  p = C(p)
  return { x = G(p, "x") or p[1] or 0, y = G(p, "y") or p[2] or 0 }
end
local function turn(p, k)
  p = C(p)
  local x, y = G(p, "x"), G(p, "y")
  for _ = 1, k do
    x, y = -y, x
  end
  return { x = x + 0, y = y + 0 }
end
local function fluid_boxes(entity)
  entity = C(entity)
  local out = {}
  for _, b in ipairs(C(G(entity, "fluidbox_prototypes"))) do
    b = C(b)
    local connections = {}
    for _, c in ipairs(C(G(b, "pipe_connections"))) do
      c = C(c)
      if (G(c, "connection_type") or "normal") == "normal" then
        local positions = {}
        local cps = C(G(c, "positions"))
        for k = 0, 3 do
          positions[k + 1] = cps[k + 1] and xy(cps[k + 1]) or turn(xy(G(c, "position")), k)
        end
        connections[#connections + 1] = {
          direction = G(c, "direction") or 0,
          flow = G(c, "flow_direction") or "input-output",
          positions = positions,
        }
      end
    end
    if #connections > 0 then
      out[#out + 1] = { production = G(b, "production_type") or "none", connections = connections }
    end
  end
  return #out > 0 and out or nil
end

-- a recipe's surface conditions, as {property, min, max} (nil: anywhere)
local function conditions(list)
  list = C(list)
  if #list == 0 then
    return nil
  end
  local out = {}
  for i, c in ipairs(list) do
    c = C(c)
    out[i] = { property = G(c, "property"), min = G(c, "min"), max = G(c, "max") }
  end
  return out
end

--- Build the pack from the running game's prototypes. Cached in a module local: prototypes cannot
--- change while a save runs, so building once per save is correct and cheap.
local cache

function live_pack.build()
  if cache then
    return cache
  end
  local pack = {
    pack = { name = "live", factorio_version = G(G(script, "active_mods") or {}, "base") }, -- metadata; engine never reads it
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

  -- recipes -----------------------------------------------------------------
  for name, r in pairs(C(G(prototypes, "recipe"))) do
    if not G(r, "parameter") then
      pack.recipes[name] = {
        categories = cat_list(G(r, "categories")),
        time = G(r, "energy") or RECIPE_DEFAULT_TIME,
        -- some mods expose outputs as r.results; base game uses r.products
        ingredients = products(G(r, "ingredients")),
        results = products(G(r, "products") or G(r, "results")),
        fluid_boxes = recipe_fluid_boxes(G(r, "ingredients"), G(r, "products") or G(r, "results")),
        surface_conditions = conditions(G(r, "surface_conditions")), -- Space Age: e.g. pressure 4000 only
      }
    end
  end

  -- surface properties and their defaults (a surface without a value has the default)
  pack.surface_properties = {}
  for name, sp in pairs(C(G(prototypes, "surface_property"))) do
    pack.surface_properties[name] = G(sp, "default_value") or 0
  end

  -- machines (assembling-machine; includes chemical plant, refinery, etc.) ---------------------
  for name, m in pairs(entities_of("assembling-machine")) do
    m = C(m)
    local burner = G(m, "burner_prototype")
    pack.machines[name] = {
      crafting_speed = call0(m.get_crafting_speed) or 0, -- [GAP] if the method is unavailable: 0 (engine divides by it)
      categories = cat_list(G(m, "crafting_categories")),
      size = size_of(G(m, "collision_box")),
      fixed_recipe = (function()
        local fr = G(m, "fixed_recipe")
        return fr and G(fr, "name") or nil
      end)(),
      fluid_boxes = fluid_boxes(m),
      -- #31: a burner crafting machine (Krastorio 2 turns furnaces into assemblers) burns fuel
      burner = burner and true or nil,
      energy_usage = burner and (function()
        local eu = G(m, "energy_usage")
        return eu and eu * 60 or nil -- joules per tick -> watts
      end)() or nil,
      fuel_categories = burner and cat_list(G(burner, "fuel_categories")) or nil,
    }
  end

  -- belts --------------------------------------------------------------------
  for name, b in pairs(entities_of("transport-belt")) do
    b = C(b)
    local speed = G(b, "belt_speed") or 0
    pack.belts[name] = {
      speed = speed,
      items_per_second = speed * BELT_ITEMS_PER_SPEED,
      size = size_of(G(b, "collision_box")),
    }
  end

  -- underground belts --------------------------------------------------------
  for name, u in pairs(entities_of("underground-belt")) do
    u = C(u)
    pack.undergrounds[name] = {
      max_distance = G(u, "max_underground_distance") or 0,
      speed = G(u, "belt_speed") or 0,
      size = size_of(G(u, "collision_box")),
    }
  end

  -- splitters ----------------------------------------------------------------
  for name, sp in pairs(entities_of("splitter")) do
    sp = C(sp)
    pack.splitters[name] = {
      speed = G(sp, "belt_speed") or 0,
      size = size_of(G(sp, "collision_box")),
    }
  end

  -- inserters ----------------------------------------------------------------
  for name, i in pairs(entities_of("inserter")) do
    i = C(i)
    pack.inserters[name] = {
      pickup_position = vec(G(i, "inserter_pickup_position")),
      insert_position = vec(G(i, "inserter_drop_position")),
      rotation_speed = call0(i.get_inserter_rotation_speed) or 0,
      extension_speed = call0(i.get_inserter_extension_speed) or 0,
      size = size_of(G(i, "collision_box")),
      burner = G(i, "burner_prototype") ~= nil or nil,
    }
  end

  -- pipes and pipe-to-ground ------------------------------------------------
  for _, group in ipairs({ "pipe", "pipe-to-ground" }) do
    for name, p in pairs(entities_of(group)) do
      p = C(p)
      local reach
      local fb0 = C(C(G(p, "fluidbox_prototypes"))[1])
      for _, c in ipairs(C(G(fb0, "pipe_connections"))) do
        c = C(c)
        if G(c, "connection_type") == "underground" then
          reach = G(c, "max_underground_distance")
        end
      end
      pack.pipes[name] = { underground = reach }
    end
  end

  -- electric poles -----------------------------------------------------------
  for name, p in pairs(entities_of("electric-pole")) do
    p = C(p)
    pack.poles[name] = {
      size = size_of(G(p, "collision_box")),
      supply = call0(p.get_supply_area_distance) or 0,
      reach = call0(p.get_max_wire_distance) or 0,
    }
  end

  -- mining drills ------------------------------------------------------------
  for name, d in pairs(entities_of("mining-drill")) do
    d = C(d)
    pack.drills[name] = {
      size = size_of(G(d, "collision_box")),
      mining_speed = G(d, "mining_speed") or 0,
      radius = G(d, "mining_drill_radius") or 0,
      drop = vec(G(d, "vector_to_place_result")),
      categories = cat_list(G(d, "resource_categories")),
      burner = G(d, "burner_prototype") ~= nil or nil,
      fluid_boxes = fluid_boxes(d),
    }
  end

  -- furnaces -----------------------------------------------------------------
  for name, f in pairs(entities_of("furnace")) do
    f = C(f)
    local burner = G(f, "burner_prototype")
    pack.furnaces[name] = {
      crafting_speed = call0(f.get_crafting_speed) or 0, -- [GAP] if the method is unavailable: 0
      categories = cat_list(G(f, "crafting_categories")),
      size = size_of(G(f, "collision_box")),
      energy_usage = (function()
        local eu = G(f, "energy_usage")
        return eu and eu * 60 or nil -- joules per tick -> watts
      end)(),
      fuel_categories = burner and cat_list(G(burner, "fuel_categories")) or nil,
    }
  end

  -- fuels (items with a fuel value) ------------------------------------------
  for name, it in pairs(C(G(prototypes, "item"))) do
    it = C(it)
    local fv = G(it, "fuel_value")
    if fv and fv > 0 then
      pack.fuels[name] = { value = fv, categories = cat_list(G(it, "fuel_categories")) }
    end
  end

  -- resources (type "resource" entities; prototypes.resource does NOT exist in 2.1.x) ------------
  for name, r in pairs(entities_of("resource")) do
    r = C(r)
    local m = G(r, "mineable_properties")
    if m then
      m = C(m)
      pack.resources[name] = {
        category = G(r, "resource_category"),
        mining_time = G(m, "mining_time"),
        results = products(G(m, "products")),
        fluid = G(m, "required_fluid"),
        infinite = G(r, "infinite_resource") or nil,
        normal = G(r, "infinite_resource") and G(r, "normal_resource_amount") or nil,
        minimum = G(r, "infinite_resource") and G(r, "minimum_resource_amount") or nil,
      }
    else
      -- [GAP] resource.mineable_properties not readable in this runtime: omit the resource so the
      -- engine never indexes a nil results[1] (catalogue.drills / mine.lua / oil.lua would crash).
      -- Mining/oil problems for this resource will then report it unknown.
    end
  end

  -- buildable: the entities a player can build (an item places them, and they are not hidden)
  pack.buildable = {}
  local entity_protos = C(G(prototypes, "entity"))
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
      local e = C(entity_protos[name])
      if e and not G(e, "hidden") and #C(G(e, "items_to_place_this")) > 0 then
        pack.buildable[name] = true
      end
    end
  end

  cache = pack
  return pack
end

--- Alias kept for any caller that expects the original Interpose entry-point name.
live_pack.get = live_pack.build

return live_pack

--------------------------------------------------------------------------------
-- SELF-CHECK: how a control-stage handler drives this + the engine (see m3-engine-api.md §7).
--
--   -- llm/<handler>.lua  (control stage)
--   local engine    = require("engine")        -- engine/init.lua (no side effects)
--   local live_pack = require("llm.live_pack")
--   -- optional, only if you spread a solve across ticks and store the job in `storage`:
--   -- script.register_metatable("engine.fraction", require("engine.model.fraction").metatable)
--
--   local pack = live_pack.build()             -- build ONCE; cache is held in the module
--
--   -- build a `problem` from a derive_supply_chain tree node / player selection / auto_tiers.pick:
--   local raw = {
--     kind = "craft",
--     output = { item = "electronic-circuit", rate = "1/2",
--                position = { x = 9.5, y = 0.5 }, direction = 4 },
--     inputs = { { item = "iron-plate", position = { x = 0.5, y = 0.5 }, direction = 4 } },
--     area   = { {0, 0}, {20, 12} },
--     tiers  = { machine = "assembling-machine-2", belt = "transport-belt",
--                underground = "underground-belt", inserter = "inserter" },
--     -- auto_inputs = true,   -- let the engine pick the input ports itself
--   }
--
--   local result, errors = engine.solve(raw, pack)   -- synchronous (small area) OR:
--   -- local job = engine.job_new(raw)
--   -- while not job.done do engine.job_step(job, pack, budget) end
--   -- result, errors = job.result, job.errors
--
--   if result then
--     -- result.blueprint.blueprint.entities are Factorio blueprint entities (incl. the four
--     -- interpose-* ports). Encode for placement:
--     local json_text = helpers.table_to_json(result.blueprint)
--     local bps = engine.blueprint_string.encode(json_text)
--     -- NOTE: the four interpose-* port entities must be defined in the mod's data.lua
--     -- (see m3-engine-api.md §6 缺口 A) for the blueprint to be placeable/ghostable.
--   end
--------------------------------------------------------------------------------
