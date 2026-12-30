--- PoC-A: blueprint entities -> structured requirement table.
--- Flow accounting per the PoC-A spec: for each entity carrying a `recipe`,
---   internal production[product]   += expected amount per craft  (each placed machine = 1 craft)
---   internal consumption[ingredient] += amount per craft
--- gap (net) = max(0, consumed - produced)  -- ★ closed-loop intermediates land near 0; do not
--- spawn subfactories for them. gross ignores internal production (the naive number).
--- Runs offline on Lua 5.2 (and, unchanged, in-game later: no io/os).
local codec = require("engine.codec.blueprint_string")
local json = require("cli.json")

local M = {}

local function expected_amount(product)
  local amount = product.amount
  if not amount and product.amount_min then
    amount = (product.amount_min + (product.amount_max or product.amount_min)) / 2
  end
  amount = amount or 1
  if product.probability then
    amount = amount * product.probability
  end
  return amount
end

--- Blueprint string ("0" + base64(zlib(JSON))) -> entities array.
function M.decode_blueprint_string(text)
  local json_text, err = codec.decode(text)
  if not json_text then
    return nil, "blueprint string decode: " .. tostring(err)
  end
  local obj = json.decode(json_text)
  local entities = (obj.blueprint and obj.blueprint.entities) or obj.entities
  if type(entities) ~= "table" then
    return nil, "blueprint JSON has no entities"
  end
  return entities
end

--- entities + pack (live_pack / fixture pack shape: recipes[name] = {ingredients, results}) -> table.
--- opts.stock: {item: n} available stock for net_vs_stock; opts.capacity: {item: n} existing capacity
--- for net_vs_capacity (phase 1: leave empty -> capacity counts as 0).
function M.analyze(entities, pack, opts)
  opts = opts or {}
  local stock, capacity = opts.stock or {}, opts.capacity or {}
  local consumed, produced = {}, {}
  local machines_by_recipe, unattributed = {}, {}
  local warnings = {}
  local declared = { inputs = {}, outputs = {} }

  -- which entity names are crafters (from the pack; blueprint JSON alone cannot tell)
  local is_machine = {}
  for name in pairs(pack.machines or {}) do
    is_machine[name] = "machine"
  end
  for name in pairs(pack.furnaces or {}) do
    is_machine[name] = "furnace"
  end

  for _, e in ipairs(entities) do
    local tags = e.tags or {}
    local port_kind = tags.interpose_port
    if port_kind then
      local where = (port_kind == "input" or port_kind == "fluid-input") and declared.inputs or declared.outputs
      where[#where + 1] = tags.interpose_item or "?"
    end
    if e.recipe then
      machines_by_recipe[e.recipe] = (machines_by_recipe[e.recipe] or 0) + 1
      local r = pack.recipes[e.recipe]
      if not r then
        warnings[#warnings + 1] = "unknown-recipe: " .. tostring(e.recipe)
      else
        for _, ing in ipairs(r.ingredients or {}) do
          consumed[ing.name] = (consumed[ing.name] or 0) + expected_amount(ing)
        end
        for _, prod in ipairs(r.results or {}) do
          produced[prod.name] = (produced[prod.name] or 0) + expected_amount(prod)
        end
      end
    elseif is_machine[e.name] then
      unattributed[e.name] = (unattributed[e.name] or 0) + 1
    end
  end
  for _ in pairs(unattributed) do
    warnings[#warnings + 1] =
      "machines without a recipe field in the blueprint (flows unattributed): blueprints never carry furnace recipes"
    break
  end

  local items = {}
  local names = {}
  for n in pairs(consumed) do
    names[n] = true
  end
  for n in pairs(produced) do
    names[n] = true
  end
  for name in pairs(names) do
    local c, p = consumed[name] or 0, produced[name] or 0
    local net = math.max(0, c - p)
    items[name] = {
      consumed = c,
      produced = p,
      gross = c,
      net = net,
      net_vs_stock = math.max(0, net - (stock[name] or 0)),
      net_vs_capacity = math.max(0, net - (capacity[name] or 0)),
      role = (c > 0 and p > 0) and "intermediate" or (c > 0 and "input" or "output"),
      closed_loop = c > 0 and p > 0,
      balanced = c > 0 and p > 0 and c == p,
    }
  end

  local requirements, outputs = {}, {}
  for name, row in pairs(items) do
    if row.net > 0 then
      requirements[#requirements + 1] = {
        item = name,
        gross = row.gross,
        net = row.net,
        net_vs_stock = row.net_vs_stock,
        net_vs_capacity = row.net_vs_capacity,
      }
    end
    local surplus = row.produced - row.consumed
    if surplus > 0 then
      outputs[#outputs + 1] = { item = name, surplus = surplus }
    end
  end
  table.sort(requirements, function(a, b)
    return a.item < b.item
  end)
  table.sort(outputs, function(a, b)
    return a.item < b.item
  end)

  local machine_count = 0
  for _, n in pairs(machines_by_recipe) do
    machine_count = machine_count + n
  end
  return {
    meta = {
      entity_count = #entities,
      machine_count = machine_count,
      machines_by_recipe = machines_by_recipe,
      unattributed_machines = unattributed,
      warnings = warnings,
    },
    items = items,
    requirements = requirements,
    outputs = outputs,
    declared_ports = declared,
  }
end

--- blueprint string + pack -> requirement table (or nil, error)
function M.analyze_string(bp_string, pack, opts)
  local entities, err = M.decode_blueprint_string(bp_string)
  if not entities then
    return nil, err
  end
  return M.analyze(entities, pack, opts)
end

return M
