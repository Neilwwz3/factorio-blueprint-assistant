-- llm/derive_supply_chain.lua : M2 blueprint assistant -- supply-chain recursion.
-- Contract tool name: derive_supply_chain.
--
-- Given a target item (e.g. "processing-unit"), recurse through prototypes.recipe to raw
-- resources and return:
--   * tree        -- sub-factory tree (each node = item + the recipe that makes it + its inputs)
--   * netRaw      -- net raw-material demand to produce 1 unit of the target (scaled by makes + byproduct credit)
--   * routes      -- alternative production recipes for any intermediate with >1 recipe
--   * machineMix  -- M2.2: total machines of each type to sustain 1 target/sec across the whole chain (配比)
--   * byproducts  -- M2.5: per-item joint-product accounting: total side-product rate, how much is
--                   consumed inside the chain, and how much MUST be voided (销毁 / poured into a sink).
--
-- 2.1.24 runtime truths (do not re-derive):
--   * Reads runtime prototypes.* (NOT data.raw, NOT game.*_prototypes). source = "runtime:prototypes".
--   * LuaRecipePrototype.products / .ingredients are arrays of {name, type, amount / amount_min+max,
--     probability | independent_probability | shared_probability}. .categories is a PLURAL array.
--   * Field reads are pcall-wrapped: 2.1 throws on removed keys.
--   * This is READ-ONLY analysis (like list_prototypes): under Space Age it is allowed with
--     W_SPACE_AGE_ACTIVE, because it only queries prototypes and never writes/constructs.
--
-- Byproduct model (M2.5, precise):
--   * A recipe produces a SET of products at a fixed ratio (joint products / byproducts). The
--     chosen "main" product (the node.item we are expanding) sets the craft rate; every other
--     product is a SIDE product emitted at (crafts * amount). Those side products are tracked.
--   * Credit pass: if an item X is emitted as a side product somewhere AND is also planned as a
--     standalone main line (because some other recipe consumes X), the standalone line is shrunk
--     to max(0, demand(X) - sideProductRate(X)). This removes double-production, so machines and
--     netRaw reflect the free byproduct. The leftover side product that nothing consumes is
--     `voided` (销毁) -- it must be sunk; it does NOT reduce machine count of its producer.
--   * The credit pass is iterated (<=16 times) so coupled byproducts (A's side product feeds B,
--     whose side product feeds A) converge. Clamped to [0,1] so it is bounded.
--
-- Algorithm mirrors m2-poc/supply_chain.py (verified offline):
--   * exclude barreling / de-barreling / recycling / parameter recipes (they form cycles)
--   * a recipe's output amount is its matching product's expected amount
--   * pick the recipe with the largest output and fewest ingredients (deterministic tie-break by name)
--   * resources (prototypes.resource) and pump-only fluids (e.g. water) are zero-cost leaves
--   * path + depth guards prevent runaway; MAX_NODES caps payload size
local json = require("llm.json")

local SOURCE = "runtime:prototypes"
local MAX_DEPTH = 64
local MAX_NODES = 5000
local CREDIT_ITERS = 16
local EPS = 1e-9

--- pcall-wrapped prototype field read. 2.1.24 throws on removed keys; never let it escape.
local function safe_get(obj, key)
  if obj == nil then
    return nil
  end
  local ok, v = pcall(function()
    return obj[key]
  end)
  return ok and v or nil
end

--- probability of an ingredient/product, mirroring live_pack.chance / list_prototypes.expected_amount.
local function prob_of(p)
  local c = safe_get(p, "independent_probability") or safe_get(p, "probability")
  local sp = safe_get(p, "shared_probability")
  if sp then
    local lo = safe_get(sp, "min") or 0
    local hi = safe_get(sp, "max") or 0
    c = (c or 1) * (hi - lo)
  end
  return type(c) == "number" and c or 1
end

--- expected amount: amount, else (min+max)/2, times probability. default 1.
local function expected_amount(x)
  local a = safe_get(x, "amount")
  if type(a) ~= "number" then
    local lo = safe_get(x, "amount_min")
    local hi = safe_get(x, "amount_max")
    if type(lo) == "number" then
      a = (lo + (type(hi) == "number" and hi or lo)) / 2
    end
  end
  a = a or 1
  a = a * prob_of(x)
  return a
end

--- Barreling / de-barreling / recycling / parameter recipes are not "forward production":
--- including them makes the supply chain cycle. Exclude them.
local function is_aux_recipe(name, r)
  local n = name:lower()
  if n:find("barrel") or n:find("^empty%-") or n:find("^fill%-") or n:find("recycling") then
    return true
  end
  local cats = safe_get(r, "categories")
  if cats then
    for _, c in ipairs(cats) do
      if type(c) == "string" and c:find("recycling") then
        return true
      end
    end
  end
  return false
end

--- Build the product->recipes index from runtime prototypes.
--- out.prod[name] = array of { recipe, amount, type } (non-aux forward recipes only)
--- out.produced[name] = true if name is produced by ANY non-aux recipe (used for fluid-source detection)
local function build_index(out)
  out.produced = {}
  out.prod = {}
  for rname, r in pairs(prototypes.recipe) do
    if not safe_get(r, "parameter") and not is_aux_recipe(rname, r) then
      local results = safe_get(r, "products") or safe_get(r, "results")
      if results then
        for _, p in ipairs(results) do
          local pname = safe_get(p, "name")
          if type(pname) == "string" then
            local amt = expected_amount(p)
            if amt and amt > 0 then
              out.produced[pname] = true
              local arr = out.prod[pname] or {}
              out.prod[pname] = arr
              arr[#arr + 1] = { recipe = rname, amount = amt, type = safe_get(p, "type") or "item" }
            end
          end
        end
      end
    end
  end
end

--- Collect raw resources and fluids.
--- NOTE (2.1.24): there is NO prototypes.resource container. Resources are
--- entity prototypes of type "resource", obtained via get_entity_filtered (the
--- same call live_pack.lua uses). Their names match the mined item/fluid names.
local function collect_resources(out)
  out.resources = {}
  out.fluids = {}
  local ok, ents = pcall(function()
    return prototypes.get_entity_filtered({ { filter = "type", type = "resource" } })
  end)
  if ok and ents then
    for name in pairs(ents) do
      out.resources[name] = true
    end
  end
  for name in pairs(prototypes.fluid) do
    out.fluids[name] = true
  end
end

--- item type: fluids are "fluid", everything else "item".
local function type_of(name)
  if prototypes.fluid[name] then
    return "fluid"
  end
  return "item"
end

--- Extract crafting categories from a recipe (`.categories`, array) or an entity
--- (`.crafting_categories`, array or dictionary) — 2.1.24 plural form (R-31).
--- Returns an array of category strings (handles both array and dictionary shapes).
local function cats_of(obj)
  local c = safe_get(obj, "categories") or safe_get(obj, "crafting_categories")
  local res = {}
  if type(c) ~= "table" then
    return res
  end
  for k, v in pairs(c) do
    if type(v) == "string" then
      res[#res + 1] = v
    elseif type(k) == "string" and type(v) ~= "string" then
      res[#res + 1] = k
    end
  end
  return res
end

--- Convert a crafting_speed value (number OR Fraction userdata OR string) to a Lua number.
local function to_num(v)
  if type(v) == "number" then
    return v
  end
  if type(v) == "string" then
    return tonumber(v)
  end
  if type(v) == "userdata" then
    -- Fraction: try tostring -> number first.
    local ok, s = pcall(tostring, v)
    if ok then
      local n = tonumber(s)
      if n then
        return n
      end
    end
    -- Fall back to numerator/denominator if present.
    local ok1, num = pcall(function() return v.numerator end)
    local ok2, den = pcall(function() return v.denominator end)
    if ok1 and ok2 and type(num) == "number" and type(den) == "number" and den ~= 0 then
      return num / den
    end
  end
  return nil
end

--- Build the production-machine index: which machine (highest crafting_speed) can make
--- each crafting category. Covers assembling-machine (assemblers / chemical-plants / refineries)
--- and furnace (smelters). NOTE (2.1.24 API truth): `crafting_speed` is a **method**
--- (`e.get_crafting_speed()` — dot form, matching live_pack.lua), NOT a property; the colon
--- form `e:get_crafting_speed()` is WRONG (passes self as the quality arg → "Invalid QualityID").
--- The returned value is a plain Lua number. `crafting_categories` IS a property (dictionary
--- form). oil-refinery / chemical-plant are `type = "assembling-machine"` (with fluid flags),
--- covered by the assembling-machine query.
--- Resource extraction (mining-drill / offshore-pump / pumpjack) is deliberately excluded —
--- its machine count depends on map patch richness (ore hardness + abundance), which cannot
--- be estimated from prototypes alone. Documented as a known M2.2 limitation.
local PROD_TYPES = { "assembling-machine", "furnace" }
local function build_machines(out)
  out.machine_by_cat = {}
  for _, t in ipairs(PROD_TYPES) do
    local ok, ents = pcall(function()
      return prototypes.get_entity_filtered({ { filter = "type", type = t } })
    end)
    if ok and ents then
      for name, e in pairs(ents) do
        local sok, speed = pcall(function() return e.get_crafting_speed() end)
        local num = sok and to_num(speed)
        if num ~= nil then
          local cats = cats_of(e)
          for _, cat in ipairs(cats) do
            local cur = out.machine_by_cat[cat]
            if not cur or num > cur.speed then
              out.machine_by_cat[cat] = { name = name, speed = num }
            end
          end
        end
      end
    end
  end
end

--- Choose the forward recipe: largest output amount, fewest ingredients; deterministic by name.
local function pick_recipe(out, item)
  local cands = out.prod[item]
  if not cands or #cands == 0 then
    return nil
  end
  local best_score, best_recipe, best_amt
  for _, c in ipairs(cands) do
    local r = prototypes.recipe[c.recipe]
    local ning = 0
    local ings = safe_get(r, "ingredients")
    if ings then
      for _ in ipairs(ings) do
        ning = ning + 1
      end
    end
    -- score: (amount desc, -ingredientCount desc, recipeName asc)
    local score = { c.amount, -ning, c.recipe }
    local better = false
    if best_score == nil then
      better = true
    elseif score[1] ~= best_score[1] then
      better = score[1] > best_score[1]
    elseif score[2] ~= best_score[2] then
      better = score[2] > best_score[2]
    else
      better = score[3] < best_score[3]
    end
    if better then
      best_score = score
      best_recipe = c.recipe
      best_amt = c.amount
    end
  end
  return best_recipe, best_amt
end

local function copy_path(path)
  local t = {}
  for i = 1, #path do
    t[i] = path[i]
  end
  return t
end

--- Recursively expand one item into a sub-factory node.
--- `rate` = desired output rate of THIS item, in items/sec (root = 1.0 => "1 target/sec").
--- The node's `rate` field is its own production rate (used later by the credit pass + flatten).
local function expand(out, item, depth, path, state, rate)
  rate = rate or 1.0
  if state.nodes > out.max_nodes then
    return json.object({ item = item, kind = "truncated", rate = rate, depth = depth })
  end
  if depth > out.max_depth then
    return json.object({ item = item, kind = "cycle", rate = rate, depth = depth })
  end
  for i = 1, #path do
    if path[i] == item then
      return json.object({ item = item, kind = "cycle", rate = rate, depth = depth })
    end
  end
  state.nodes = state.nodes + 1
  local node = json.object({ item = item, depth = depth, rate = rate })
  if out.resources[item] then
    node.kind = "resource"
    node["type"] = "item"
    node.children = json.array({})
    return node
  end
  if out.fluids[item] and not out.produced[item] then
    node.kind = "fluid-source"
    node["type"] = "fluid"
    node.children = json.array({})
    return node
  end
  local rname, out_amt = pick_recipe(out, item)
  if rname == nil then
    node.kind = "unknown"
    node["type"] = type_of(item)
    node.children = json.array({})
    return node
  end
  local r = prototypes.recipe[rname]
  node.kind = "recipe"
  node["type"] = type_of(item)
  node.recipe = rname
  node.makes = out_amt
  local e = safe_get(r, "energy")
  if type(e) == "number" then
    node.time = e
  end
  -- machine assignment + count for sustained rate (M2.2):
  -- machines = rate * energy / (makes * crafting_speed).
  -- Pick the fastest machine whose crafting_categories covers any of the recipe's categories.
  local rcats = cats_of(r)
  local chosen = nil
  for _, cat in ipairs(rcats) do
    local m = out.machine_by_cat[cat]
    if m and (not chosen or m.speed > chosen.speed) then
      chosen = m
    end
  end
  if chosen then
    node.machineType = chosen.name
    node.craftingSpeed = chosen.speed
    node.machines = rate * (node.time or 0) / ((node.makes or 1) * chosen.speed)
  end
  local children = json.array({})
  local ings = safe_get(r, "ingredients") or {}
  for _, ing in ipairs(ings) do
    local iname = safe_get(ing, "name")
    if type(iname) == "string" then
      local amt = expected_amount(ing)
      if amt and amt > 0 then
        -- child production rate = parent rate * (ingredient per craft) / (parent output per craft)
        local child_rate = rate * amt / out_amt
        local sub = expand(out, iname, depth + 1, copy_path(path), state, child_rate)
        sub.need = amt
        sub["type"] = safe_get(ing, "type") or type_of(iname)
        children[#children + 1] = sub
      end
    end
  end
  node.children = children
  return node
end

--- Walk the tree and (re)compute item-level flows from CURRENT node.rate values:
---   out.mainProd[item]  -- total production rate of item as a MAIN product
---   out.byproduct[item] -- total production rate of item as a SIDE product (joint product)
---   out.demand[item]    -- total consumption rate of item as an ingredient
---   out.main_nodes[item]-- list of recipe nodes that produce item as their main product
--- Also rebuild node.products (full product set with live rates + isMain flag) for output.
local function recompute_flows(out, node)
  if node.kind == "recipe" then
    local crafts = (node.rate or 0) / (node.makes or 1)
    local r = prototypes.recipe[node.recipe]
    local results = safe_get(r, "products") or safe_get(r, "results") or {}
    node.products = json.array({})
    for _, p in ipairs(results) do
      local pn = safe_get(p, "name")
      if type(pn) == "string" then
        local pa = expected_amount(p)
        if pa and pa > 0 then
          local prate = crafts * pa
          local isMain = (pn == node.item)
          node.products[#node.products + 1] = json.object({
            name = pn,
            type = safe_get(p, "type") or type_of(pn),
            amount = pa,
            rate = prate,
            isMain = isMain,
          })
          if isMain then
            out.mainProd[pn] = (out.mainProd[pn] or 0) + prate
          else
            out.byproduct[pn] = (out.byproduct[pn] or 0) + prate
          end
        end
      end
    end
    local arr = out.main_nodes[node.item] or {}
    out.main_nodes[node.item] = arr
    arr[#arr + 1] = node
    local ch = node.children or json.array({})
    for i = 1, #ch do
      local c = ch[i]
      out.demand[c.item] = (out.demand[c.item] or 0) + crafts * (c.need or 0)
      recompute_flows(out, c)
    end
  end
end

--- Credit pass (M2.5): shrink standalone main-production lines when the same item is also
--- emitted as a side product elsewhere. Iterated so coupled byproducts converge. Bounded:
--- every scaling factor is in [0,1], so total production is monotone-bounded.
local function apply_credit(out, tree, root_rate)
  out.mainProd = {}
  out.byproduct = {}
  out.demand = {}
  out.main_nodes = {}
  local function recompute()
    out.mainProd = {}
    out.byproduct = {}
    out.demand = {}
    out.main_nodes = {}
    recompute_flows(out, tree)
    -- The root target is an EXTERNAL demand (root_rate target/sec), not an
    -- ingredient consumed inside the chain.  recompute_flows() only counts
    -- consumption from child nodes, so without this line demand[root] == 0,
    -- f == 0, and the credit pass zeroes the ENTIRE tree (observed live
    -- 2026-11-14: netRaw/machineMix/byproducts all 0, solve_layout E_VALIDATION).
    out.demand[tree.item] = (out.demand[tree.item] or 0) + root_rate
  end
  recompute()
  for _ = 1, CREDIT_ITERS do
    local changed = false
    for item, nodes in pairs(out.main_nodes) do
      local mp = out.mainProd[item] or 0
      local byp = out.byproduct[item] or 0
      local dem = out.demand[item] or 0
      if mp > EPS then
        local newMain = math.max(0, dem - byp)
        -- Credit may only SHRINK a line, never grow it.
        local f = math.min(1, newMain / mp)
        if f < 1 - EPS then
          for _, n in ipairs(nodes) do
            -- Never shrink the root: it represents the external target rate.
            if n ~= tree then
              local nr = (n.rate or 0) * f
              if math.abs(nr - (n.rate or 0)) > EPS then
                changed = true
              end
              n.rate = nr
              n.credited = true
              if n.machineType and n.makes and n.craftingSpeed then
                n.machines = nr * (n.time or 0) / ((n.makes or 1) * (n.craftingSpeed or 1))
              end
            end
          end
        end
      end
    end
    if not changed then
      break
    end
    recompute()
  end
end

--- Flatten the tree into net raw demand for producing the root.
--- Uses each recipe node's CREDITED production rate (node.rate) to drive crafts, and propagates
--- the consumption rate down to leaves -- so byproduct credit (which shrinks a main line) correctly
--- removes the corresponding raw pull. Leaves accumulate the rate at which they are consumed.
local function flatten(node, incoming_rate, acc)
  if node.kind == "resource" or node.kind == "fluid-source" then
    acc[node.item] = (acc[node.item] or 0) + (incoming_rate or 0)
    return
  end
  if node.kind == "recipe" then
    local crafts = (node.rate or 0) / (node.makes or 1)
    local ch = node.children or json.array({})
    for i = 1, #ch do
      local c = ch[i]
      flatten(c, crafts * (c.need or 0), acc)
    end
  end
  -- unknown / cycle / truncated: not counted (unresolved)
end

--- Fix leaf + display rates so node.rate is consistent with the credited production after the
--- credit pass (leaves under a credited ancestor should show the reduced consumption rate).
local function propagate_rates(node, incoming)
  if node.kind == "recipe" then
    local crafts = (node.rate or 0) / (node.makes or 1)
    local ch = node.children or json.array({})
    for i = 1, #ch do
      propagate_rates(ch[i], crafts * (ch[i].need or 0))
    end
  else
    node.rate = incoming
  end
end

--- Build the per-chain byproduct (joint-product) report from the final flows.
local function collect_byproducts(out)
  local by = json.array({})
  local names = {}
  for k in pairs(out.byproduct) do
    names[#names + 1] = k
  end
  table.sort(names)
  for _, k in ipairs(names) do
    local rate = out.byproduct[k] or 0
    local consumed = out.demand[k] or 0
    local voided = math.max(0, rate - consumed)
    local used = math.min(rate, consumed)
    by[#by + 1] = json.object({
      name = k,
      type = type_of(k),
      rate = rate,
      consumed = consumed,
      used = used,
      voided = voided,
    })
  end
  return by
end

--- Collect alternative production recipes for any intermediate with >1 forward recipe.
local function collect_routes(out, node, seen, routes)
  if node.kind == "recipe" then
    local cands = out.prod[node.item] or {}
    if #cands > 1 and not seen[node.item] then
      seen[node.item] = true
      local alts = json.array({})
      for _, c in ipairs(cands) do
        local r = prototypes.recipe[c.recipe]
        local ings = json.array({})
        local ri = safe_get(r, "ingredients") or {}
        for _, ing in ipairs(ri) do
          local iname = safe_get(ing, "name")
          if type(iname) == "string" then
            ings[#ings + 1] = json.object({ name = iname, amount = expected_amount(ing) })
          end
        end
        alts[#alts + 1] = json.object({ recipe = c.recipe, out = c.amount, ingredients = ings })
      end
      routes[#routes + 1] = json.object({ item = node.item, alternatives = alts })
    end
  end
  local ch = node.children or json.array({})
  for i = 1, #ch do
    collect_routes(out, ch[i], seen, routes)
  end
end

--- Aggregate machine counts by machine type across the whole tree (M2.2 "配比").
local function collect_mix(node, mix)
  if node.kind == "recipe" and type(node.machineType) == "string" and type(node.machines) == "number" then
    mix[node.machineType] = (mix[node.machineType] or 0) + node.machines
  end
  local ch = node.children or json.array({})
  for i = 1, #ch do
    collect_mix(ch[i], mix)
  end
end

--- Derive one target and assemble its result object.
local function derive_one(out, target)
  local ROOT_RATE = 1.0
  local tree = expand(out, target, 0, {}, { nodes = 0 }, ROOT_RATE)
  -- M2.5 credit pass (byproduct -> main-line dedup) before flatten/mix.
  -- The root target is an external demand, so pass its rate in explicitly.
  apply_credit(out, tree, ROOT_RATE)
  propagate_rates(tree, ROOT_RATE)

  local acc = {}
  flatten(tree, ROOT_RATE, acc)
  local netRaw = json.array({})
  local names = {}
  for k in pairs(acc) do
    names[#names + 1] = k
  end
  table.sort(names, function(a, b)
    if acc[a] ~= acc[b] then
      return acc[a] > acc[b]
    end
    return a < b
  end)
  for _, k in ipairs(names) do
    local kind = "unresolved"
    if out.resources[k] then
      kind = "resource"
    elseif out.fluids[k] and not out.produced[k] then
      kind = "fluid-source"
    end
    netRaw[#netRaw + 1] = json.object({ name = k, amount = acc[k], kind = kind })
  end

  local routes = json.array({})
  local seen = {}
  collect_routes(out, tree, seen, routes)
  local mix = {}
  collect_mix(tree, mix)
  local machineMix = json.object(mix)
  local byproducts = collect_byproducts(out)
  return json.object({
    target = target,
    tree = tree,
    netRaw = netRaw,
    routes = routes,
    machineMix = machineMix,
    byproducts = byproducts,
  })
end

--- Implementation. Returns (data, warnings, err).
local function impl(req)
  local targets = req.targets
  if type(targets) ~= "table" then
    local t = req.target
    if type(t) ~= "string" or #t == 0 then
      return nil, nil, { code = "E_VALIDATION" }
    end
    targets = { t }
  end
  -- R-18: an invented name is E_NOT_FOUND, not a silent "unknown" leaf.
  -- Resource entities are also items/fluids, so item|fluid|recipe existence is enough.
  for _, t in ipairs(targets) do
    if type(t) ~= "string" or #t == 0 then
      return nil, nil, { code = "E_VALIDATION" }
    end
    if not (prototypes.item[t] or prototypes.fluid[t] or prototypes.recipe[t]) then
      return nil, nil, { code = "E_NOT_FOUND" }
    end
  end

  local out = {}
  out.max_depth = tonumber(req.maxDepth) or MAX_DEPTH
  out.max_nodes = MAX_NODES
  build_index(out)
  collect_resources(out)
  build_machines(out)

  local chains = json.array({})
  for _, t in ipairs(targets) do
    chains[#chains + 1] = derive_one(out, t)
  end
  return json.object({ source = SOURCE, chains = chains }), nil, nil
end

local function handle(req, ctx)
  local ok, data, warnings, err = pcall(impl, req)
  if not ok then
    -- structured E_INTERNAL: no Lua error ever escapes into an RCON command.
    return nil, nil, { code = "E_INTERNAL" }
  end
  return data, warnings, err
end

return { handle = handle, SOURCE = SOURCE }
