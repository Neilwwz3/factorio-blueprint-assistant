--- Stage 1 of the layout engine: machine counts from recipe data. No modules, base crafting speed only.
local fraction = require("engine.model.fraction")
local issues = require("engine.issues")
local category = require("engine.model.category")
local furnace_mod = require("engine.model.furnace")

local ratios = {}

--- Exact number of machines needed to produce `rate` items per second:
---   n = (r * t) / (a * s)
--- r: items/s wanted, t: recipe time (s), a: result amount per craft, s: machine crafting speed.
--- Arguments may be numbers, decimal strings or fractions. Returns a fraction; use fraction.ceil
--- for whole machines.
function ratios.machines_exact(rate, recipe_time, result_amount, crafting_speed)
  local r, t = fraction.from(rate), fraction.from(recipe_time)
  local a, s = fraction.from(result_amount), fraction.from(crafting_speed)
  return (r * t) / (a * s)
end

--- Whole machines needed: ceil of machines_exact.
function ratios.machines_needed(rate, recipe_time, result_amount, crafting_speed)
  return fraction.ceil(ratios.machines_exact(rate, recipe_time, result_amount, crafting_speed))
end

-- 0.5.4 (Space Age): the surface being built on, {property -> value} (nil: the properties' defaults),
-- and the recipes its conditions rule out, per item (for the refusal). Set by ratios.solve.
local surface_now
local off_surface = {}

--- Can this recipe be made on the surface being built on (its surface conditions, e.g. pressure 4000)?
--- Returns true, or false and the first condition that fails with the surface's value.
function ratios.on_surface(r, pack, surface)
  for _, c in ipairs(r.surface_conditions or {}) do
    local v = (surface or {})[c.property]
    if v == nil then
      v = (pack.surface_properties or {})[c.property] or 0
    end
    if (c.min and v < c.min) or (c.max and v > c.max) then
      return false, c, v
    end
  end
  return true
end

-- M13: the fluids the layout makes (fluid output ports): their recipes have a fluid result
local fluid_products = {}

--- Pick the recipe that makes `item` in `machine`: the recipe named like the item if it qualifies,
--- else the only qualifying one. Returns name, recipe or nil, error.
local function recipe_for(item, machine, pack)
  local candidates = {}
  for name, r in pairs(pack.recipes) do
    local makes = false
    for _, res in ipairs(r.results) do
      makes = makes or (res.name == item and res.type == (fluid_products[item] and "fluid" or "item"))
    end
    -- (a fluid from a recipe with byproducts, such as emptying a barrel, is not made yet)
    if fluid_products[item] and #r.results > 1 then
      makes = false
    end
    if makes and category.shared(machine.categories, r.categories) then
      local ok, c, v = ratios.on_surface(r, pack, surface_now)
      if ok then
        candidates[#candidates + 1] = name
      elseif not off_surface[item] then
        off_surface[item] = { recipe = name, condition = c, value = v }
      end
    end
  end
  table.sort(candidates)
  for _, name in ipairs(candidates) do
    if name == item then
      return name, pack.recipes[name]
    end
  end
  if #candidates == 1 then
    return candidates[1], pack.recipes[candidates[1]]
  elseif #candidates == 0 then
    return nil, nil
  end
  return nil,
    issues.new(
      "alternative-recipes",
      "several recipes make " .. item .. " (" .. table.concat(candidates, ", ") .. ")",
      "add an input port for " .. item .. "; choosing between recipes is not supported yet"
    )
end

--- Solve the recipe tree for a loaded problem (engine/problem.lua).
--- Returns plan or nil, errors. plan = {
---   steps  = { {recipe, item, rate, machines_exact, machines, depth}, ... } (sorted: inputs side first),
---   inputs = { {item, rate}, ... } (sorted by item),
---   machine = name, crafting_speed }
--- Rates and machines_exact are fractions; machines is the whole count.
function ratios.solve(problem, pack)
  surface_now, off_surface = problem.surface, {}
  fluid_products = {}
  for _, o in ipairs(problem.outputs or { problem.output }) do
    fluid_products[o.item] = o.fluid or nil
  end
  local machine = pack.machines[problem.tiers.machine]
  local speed = fraction.from(machine.crafting_speed)
  -- furnaces (M10): smelt what an assembler cannot make, when its ingredients can be had
  local furnace_name = problem.tiers.furnace
  local furnace, furnace_recipe = furnace_mod.find(pack, furnace_name) -- #31: or an assembler that smelts
  local supplied = {}
  for _, inp in ipairs(problem.inputs) do
    supplied[inp.item] = true
  end
  -- M13: fluids from fluid input ports
  local fluid_supplied = {}
  for _, f in ipairs(problem.fluid_inputs or {}) do
    fluid_supplied[f.fluid] = true
  end
  -- Buildings for recipes neither the machine tier nor the furnace tier can make (M13: the chemical
  -- plant; 0.4.2: any building the game has, e.g. the centrifuge, or a mod's own building): every
  -- crafting machine but fixed-recipe ones, and every furnace-type building. Recycling recipes are
  -- left out (they make a product's ingredients back from it), and so are recipes the tiers' own
  -- categories cover (smelting stays with the furnace tier, even when its ore is not at hand).
  -- A recipe's fluids must come in through fluid input ports. Preferred: a recipe that uses a fluid
  -- input port's fluid; then one named like the item (Space Age: sulfur, not biosulfur); then the
  -- first building by name.
  -- Returns building name, recipe name, recipe, is_furnace.
  local other_cache = {}
  local needs_fluid = {} -- item -> {building, recipe, fluids}: a building could, with fluids no port brings
  local function other_machine(item)
    if other_cache[item] then
      return table.unpack(other_cache[item])
    end
    local buildings = {}
    for name, m in pairs(pack.machines) do
      if name ~= problem.tiers.machine and not m.fixed_recipe then
        buildings[#buildings + 1] = { name = name, proto = m, furnace = false }
      end
    end
    for name, f in pairs(pack.furnaces or {}) do
      if name ~= furnace_name then
        buildings[#buildings + 1] = { name = name, proto = f, furnace = true }
      end
    end
    table.sort(buildings, function(a, b)
      return a.name < b.name
    end)
    local best, best_rank
    for _, b in ipairs(buildings) do
      local rn, r = recipe_for(item, b.proto, pack)
      -- (a recipe of the tiers' own categories is theirs: smelting stays with the furnace tier)
      local tiers_own = category.shared(r and r.categories, machine.categories)
        or (furnace and category.shared(r and r.categories, furnace.categories))
      if rn and r and not tiers_own and not category.has(r.categories, "recycling") then
        local uses, all = false, true
        for _, ing in ipairs(r.ingredients) do
          if ing.type == "fluid" then
            uses = uses or fluid_supplied[ing.name] == true
            all = all and fluid_supplied[ing.name] == true
          end
        end
        if all then
          local rank = (uses and 0 or 2) + (rn == item and 0 or 1)
          if not best_rank or rank < best_rank then
            best, best_rank = { b.name, rn, r, b.furnace }, rank
          end
        elseif not needs_fluid[item] then
          local missing = {}
          for _, ing in ipairs(r.ingredients) do
            if ing.type == "fluid" and not fluid_supplied[ing.name] then
              missing[#missing + 1] = ing.name
            end
          end
          needs_fluid[item] = { building = b.name, recipe = rn, fluids = missing }
        end
      end
    end
    other_cache[item] = best or {}
    if best then
      return best[1], best[2], best[3], best[4]
    end
  end
  local function ingredient_ok(ing, seen, obtainable_fn)
    if ing.type == "fluid" then
      return fluid_supplied[ing.name] == true
    end
    return obtainable_fn(ing.name, seen)
  end
  -- can this item be had: supplied, or made (by an assembler or a furnace) from things that can?
  local function obtainable(item, seen)
    if supplied[item] then
      return true
    end
    if seen[item] then
      return false
    end
    seen[item] = true
    local _, other_name, other_r = other_machine(item)
    for _, m in ipairs({ machine, furnace or false, other_name and "other" or false }) do
      if m then
        local name, r
        if m == "other" then
          name, r = other_name, other_r
        else
          name, r = recipe_for(item, m, pack)
        end
        if name then
          ---@cast r -nil
          local all = true
          for _, ing in ipairs(r.ingredients) do
            all = all and ingredient_ok(ing, seen, obtainable)
          end
          if all then
            seen[item] = nil
            return true
          end
        end
      end
    end
    seen[item] = nil
    return false
  end

  local errors = {}
  local leaves = {} -- auto inputs: items nobody supplies that the machine cannot make
  local recipes, depth = {}, {} -- item -> {name, recipe}; item -> longest distance from the target
  local visiting = {}

  -- discover the tree; depth = longest path from target, so every item is solved after all its users
  local function visit(item, d)
    if supplied[item] then
      return
    end
    if visiting[item] then
      errors[#errors + 1] =
        issues.new("recipe-loop", "the recipes loop through " .. item, "add an input port for " .. item)
      return
    end
    if depth[item] and depth[item] >= d then
      return
    end
    depth[item] = d
    if not recipes[item] then
      local name, r = recipe_for(item, machine, pack)
      local smelt = false
      local machine_name, other_furnace -- another building than the tiers' (a chemical plant, a centrifuge)
      if not name and not r and furnace and not problem.auto_inputs then
        local fname, fr = recipe_for(item, furnace, pack)
        if fname then
          ---@cast fr -nil
          local all = true
          for _, ing in ipairs(fr.ingredients) do
            all = all and ing.type == "item" and obtainable(ing.name, {})
          end
          if all then
            name, r, smelt = fname, fr, true
          end
        end
      end
      if not name and not r then
        local mname, oname, orecipe, is_furnace = other_machine(item)
        if mname then
          name, r, machine_name, other_furnace = oname, orecipe, mname, is_furnace
        end
      end
      -- auto inputs: an ingredient whose recipe needs a fluid no port brings comes in through an
      -- input port too (rocket fuel for nuclear fuel), as one the buildings cannot make
      if name and r and problem.auto_inputs and d > 0 then
        for _, ing in ipairs(r.ingredients) do
          if ing.type == "fluid" and not fluid_supplied[ing.name] then
            name, r = nil, nil
            break
          end
        end
      end
      if not name then
        if r then
          errors[#errors + 1] = r
        elseif problem.auto_inputs and d > 0 and not r then
          -- auto inputs (M9e): what the machine cannot make comes in through an input port
          supplied[item] = true
          leaves[#leaves + 1] = item
          depth[item] = nil
        elseif off_surface[item] and not (problem.auto_inputs and d > 0) then
          -- 0.5.4: only on another kind of surface (turbo belts: where pressure is 4000, Vulcanus)
          local o = off_surface[item]
          local c = o.condition
          local want = c.min == c.max and tostring(c.min)
            or c.max == nil and ("at least " .. tostring(c.min))
            or c.min == nil and ("at most " .. tostring(c.max))
            or (tostring(c.min) .. " to " .. tostring(c.max))
          errors[#errors + 1] = issues.new(
            "wrong-surface",
            string.format("%s can only be made where %s is %s (here %s)", item, c.property, want, tostring(o.value)),
            "build it on a surface where that holds, or bring " .. item .. " in through an input port"
          )
        elseif needs_fluid[item] and not (problem.auto_inputs and d > 0) then
          -- a building of the game makes it, with a fluid: say which (turbo belts: a foundry, lubricant)
          local nf = needs_fluid[item]
          errors[#errors + 1] = issues.new(
            "fluid-ingredient",
            string.format("%s is made in a %s with %s", item, nf.building, table.concat(nf.fluids, ", ")),
            "add a fluid input port for " .. table.concat(nf.fluids, " and ") .. ", or an input port for " .. item
          )
        elseif d == 0 then
          errors[#errors + 1] = issues.new(
            "output-not-craftable",
            problem.tiers.machine .. " cannot make " .. item,
            "pick an output an assembling machine can craft, or another machine tier"
          )
        else
          -- an ingredient nobody supplies and the machine cannot make: the inputs are not sufficient
          errors[#errors + 1] = issues.new(
            "missing-input",
            "nothing supplies " .. item .. ", and " .. problem.tiers.machine .. " cannot make it",
            "add an input port for " .. item
          )
        end
        return
      end
      ---@cast r -nil
      if #r.results ~= 1 then
        errors[#errors + 1] = issues.new(
          "byproducts",
          "recipe " .. name .. " makes more than one product",
          "add an input port for " .. item .. "; byproducts are not supported yet"
        )
        return
      end
      recipes[item] =
        { name = name, recipe = r, smelt = smelt or nil, machine = machine_name, other_furnace = other_furnace }
    end
    visiting[item] = true
    for _, ing in ipairs(recipes[item].recipe.ingredients) do
      if ing.type == "fluid" then
        if not fluid_supplied[ing.name] then
          errors[#errors + 1] = issues.new(
            "fluid-ingredient",
            "recipe " .. recipes[item].name .. " needs the fluid " .. ing.name,
            "add a fluid input port for " .. ing.name .. ", or an input port for " .. item
          )
        end
      else
        visit(ing.name, d + 1)
      end
    end
    visiting[item] = nil
  end
  local outputs = problem.outputs or { problem.output }
  for _, o in ipairs(outputs) do
    visit(o.item, 0)
  end
  for _, o in ipairs(outputs) do
    if supplied[o.item] then
      errors = { issues.new("output-is-input", "the output item is also an input", "remove that input port") }
    end
  end
  if #errors > 0 then
    -- one issue per code and message, in a stable order
    local seen, unique = {}, {}
    for _, e in ipairs(errors) do
      local k = e.code .. "\0" .. e.message
      if not seen[k] then
        seen[k] = true
        unique[#unique + 1] = e
      end
    end
    table.sort(unique, function(a, b)
      if a.code ~= b.code then
        return a.code < b.code
      end
      return a.message < b.message
    end)
    return nil, unique
  end

  -- propagate demand from the target down, in order of depth
  local order = {}
  for item in pairs(recipes) do
    order[#order + 1] = item
  end
  table.sort(order, function(a, b)
    if depth[a] ~= depth[b] then
      return depth[a] < depth[b]
    end
    return a < b
  end)
  -- the fuel a burner building burns: an input port's item that is a fuel it takes (first by name)
  local function fuel_for(proto)
    local names = {}
    for item in pairs(supplied) do
      local f = (pack.fuels or {})[item]
      if f and category.shared(proto.fuel_categories, f.categories) then
        names[#names + 1] = item
      end
    end
    table.sort(names)
    return names[1]
  end
  local demand = {}
  for _, o in ipairs(outputs) do
    demand[o.item] = (demand[o.item] or fraction.new(0)) + o.rate
  end
  local steps = {}
  local needs_fuel -- the name of a burner building no input port has fuel for
  for _, item in ipairs(order) do
    local rate = demand[item] or fraction.new(0)
    local r = recipes[item].recipe
    local smelt = recipes[item].smelt
    local other = recipes[item].machine
    local other_furnace = recipes[item].other_furnace
    local building = smelt and furnace_name or other or problem.tiers.machine
    local proto = smelt and furnace
      or other and (other_furnace and pack.furnaces[other] or pack.machines[other])
      or machine
    local s = fraction.from(proto.crafting_speed)
    local exact = ratios.machines_exact(rate, r.time, r.results[1].amount, s)
    local crafts = rate / r.results[1].amount -- crafts per second
    for _, ing in ipairs(r.ingredients) do
      demand[ing.name] = (demand[ing.name] or fraction.new(0)) + crafts * ing.amount
    end
    local step_fuel
    if proto.fuel_categories then
      local fuel = fuel_for(proto)
      if fuel then
        -- burnt while working: the buildings' power times the share of time they work
        local per_second = fraction.from(proto.energy_usage) * exact / fraction.from(pack.fuels[fuel].value)
        step_fuel = { item = fuel, rate = per_second }
        demand[fuel] = (demand[fuel] or fraction.new(0)) + per_second
      else
        needs_fuel = needs_fuel or building
      end
    end
    steps[#steps + 1] = {
      item = item,
      recipe = recipes[item].name,
      rate = rate,
      machines_exact = exact,
      machines = fraction.ceil(exact),
      depth = depth[item],
      -- smelted, or another furnace-type building: it picks its own recipe
      furnace = (smelt and furnace_name) or (other_furnace and other) or nil,
      furnace_recipe = smelt and furnace_recipe or nil, -- #31: an assembler that smelts: set its recipe
      machine = not other_furnace and other or nil, -- another crafting machine (a chemical plant, a centrifuge)
      fuel = step_fuel, -- {item, rate}: a burner building's fuel
    }
  end
  if needs_fuel then
    return nil,
      {
        issues.new(
          "missing-fuel",
          needs_fuel .. "s burn fuel, and no input port supplies any",
          "add an input port for coal (or wood, solid fuel), or pick electric furnaces in the mod settings"
        ),
      }
  end
  -- inputs side first: deepest steps first
  local plan_steps = {}
  for i = #steps, 1, -1 do
    plan_steps[#plan_steps + 1] = steps[i]
  end

  local inputs, port_count = {}, {}
  for _, inp in ipairs(problem.inputs) do
    -- #27: one entry per item, with how many ports (belts) bring it in
    if port_count[inp.item] then
      port_count[inp.item] = port_count[inp.item] + 1
    else
      port_count[inp.item] = 1
      inputs[#inputs + 1] = { item = inp.item, rate = demand[inp.item] or fraction.new(0) }
    end
  end
  for _, inp in ipairs(inputs) do
    inp.ports = port_count[inp.item]
  end
  table.sort(leaves)
  for _, item in ipairs(leaves) do
    inputs[#inputs + 1] = { item = item, rate = demand[item] or fraction.new(0) }
  end
  table.sort(inputs, function(a, b)
    return a.item < b.item
  end)
  -- M13: what the fluid input ports must supply (units per second)
  local fluid_inputs = {}
  for _, f in ipairs(problem.fluid_inputs or {}) do
    fluid_inputs[#fluid_inputs + 1] = { fluid = f.fluid, rate = demand[f.fluid] or fraction.new(0) }
  end
  table.sort(fluid_inputs, function(a, b)
    return a.fluid < b.fluid
  end)
  local warnings = {}
  for _, inp in ipairs(inputs) do
    if inp.rate == fraction.new(0) then
      warnings[#warnings + 1] = issues.new(
        "unused-input",
        "the input port for " .. inp.item .. " is not needed",
        "remove it, or check the output item"
      )
    end
  end
  return {
    steps = plan_steps,
    inputs = inputs,
    machine = problem.tiers.machine,
    crafting_speed = speed,
    warnings = warnings,
    leaves = leaves, -- auto inputs: the items input ports must supply
    fluid_inputs = fluid_inputs, -- M13
  }, {}
end

return ratios
