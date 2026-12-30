-- llm/list_prototypes.lua : contract §3.8 -- prototype name validation / lookup.
-- R-18 anti-hallucination entry: every name the model emits must be checked against prototypes.*.
--
-- 2.1.24 runtime truths (do not re-derive):
--   * prototypes.recipe / prototypes.item / prototypes.entity (and, by the same LuaPrototypes
--     shape, fluid / technology) -- NOT game.*_prototypes, NOT data.raw (data stage only).
--   * LuaRecipePrototype.categories is a PLURAL ARRAY (R-31). Reading `.category` throws a Lua
--     error, it does not return nil. This module NEVER touches `.category`.
--   * Prototype field reads are pcall-wrapped: 2.1 throws on removed keys (R-31/R-34 family).
--   * `source` is selected by execution site (R-18 enum): THIS mod-side handler reads runtime
--     `prototypes.*`, so it emits "runtime:prototypes"; the OFFLINE pack execution site still
--     uses "pack:live_pack" (contract §3.8). The save-native mod set is declared in the envelope
--     modContext; under Space Age it is the SA prototype set (§1.9.6), not an offline base pack.
--
-- Handler signature: (req, ctx) -> (data, warnings, err), err = { code = "E_..." }.
-- The whole handler is wrapped in pcall so a Lua error becomes structured E_INTERNAL.
local json = require("llm.json")

local VALID_KINDS = { item = true, recipe = true, entity = true, fluid = true, technology = true }
local FIELD_NAMES = { categories = true, ingredients = true, products = true, energy = true }
local SOURCE = "runtime:prototypes"
local DEFAULT_LIMIT = 50
local MAX_LIMIT = 500

--- pcall-wrapped read of a prototype field. 2.1.24 throws on removed keys; never let that
--- escape as a crash. Returns nil on error/absent.
local function safe_get(obj, key)
  if obj == nil then
    return nil
  end
  local ok, v = pcall(function()
    return obj[key]
  end)
  if ok then
    return v
  end
  return nil
end

--- Copy a prototype collection (LuaCustomTable / plain array) into a json.array of values.
--- R-33: json.array({}) encodes as [] not {}, so empty results stay a real JSON array.
local function collect_array(v)
  local out = json.array({})
  if v == nil then
    return out
  end
  local ok = pcall(function()
    for i, x in ipairs(v) do
      out[i] = x
    end
  end)
  if not ok or #out == 0 then
    -- LuaCustomTable may not support ipairs; pairs is the documented iteration method.
    pcall(function()
      for _, x in pairs(v) do
        out[#out + 1] = x
      end
    end)
  end
  return out
end

--- expected amount for an ingredient/product: amount, else (min+max)/2, times probability.
--- Mirrors pocA/requirement.lua's expected_amount so names+amounts agree across tools.
local function expected_amount(x)
  local a = safe_get(x, "amount")
  if type(a) ~= "number" then
    local lo, hi = safe_get(x, "amount_min"), safe_get(x, "amount_max")
    if type(lo) == "number" then
      a = (lo + (type(hi) == "number" and hi or lo)) / 2
    end
  end
  a = a or 1
  local p = safe_get(x, "probability")
  if type(p) == "number" then
    a = a * p
  end
  return a
end

local function ingredient_rows(v)
  local rows = json.array({})
  for _, x in ipairs(collect_array(v)) do
    local name = safe_get(x, "name")
    if type(name) == "string" then
      local row = json.object({ name = name, amount = expected_amount(x) })
      -- contract §3.8 example: phase is present for fluid inputs, omitted for items.
      if safe_get(x, "type") == "fluid" then
        row.phase = "fluid"
      end
      rows[#rows + 1] = row
    end
  end
  return rows
end

local function product_rows(v)
  local rows = json.array({})
  for _, x in ipairs(collect_array(v)) do
    local name = safe_get(x, "name")
    if type(name) == "string" then
      rows[#rows + 1] = json.object({ name = name, amount = expected_amount(x) })
    end
  end
  return rows
end

local function category_rows(v)
  local rows = json.array({})
  for _, c in ipairs(collect_array(v)) do
    if type(c) == "string" then
      rows[#rows + 1] = c
    end
  end
  return rows
end

--- Build one result row for a recipe prototype. Non-recipe kinds only carry name/kind/source
--- (categories/ingredients/products/energy are recipe-specific; omitting avoids fake numbers).
local function build_row(name, kind, proto)
  local row = json.object({ name = name, kind = kind, source = SOURCE })
  if kind == "recipe" then
    row.categories = category_rows(safe_get(proto, "categories")) -- PLURAL; never .category
    row.ingredients = ingredient_rows(safe_get(proto, "ingredients"))
    row.products = product_rows(safe_get(proto, "products"))
    local e = safe_get(proto, "energy")
    if type(e) == "number" then
      row.energy = e
    end
  end
  return row
end

--- fields projection: name/kind/source always survive; requested known fields are copied when
--- present. Unknown field names are ignored (a typo in `fields` must not crash the RCON call).
local function project(row, fields)
  if type(fields) ~= "table" or #fields == 0 then
    return row
  end
  local keep = {}
  for _, f in ipairs(fields) do
    if type(f) == "string" and FIELD_NAMES[f] then
      keep[f] = true
    end
  end
  local out = json.object({ name = row.name, kind = row.kind, source = row.source })
  for f in pairs(FIELD_NAMES) do
    if keep[f] and row[f] ~= nil then
      out[f] = row[f]
    end
  end
  return out
end

local function get_container(kind)
  local ok, c = pcall(function()
    return prototypes[kind]
  end)
  if ok and c ~= nil then
    return c
  end
  return nil
end

local function get_exact(container, name)
  local ok, proto = pcall(function()
    return container[name]
  end)
  if ok and proto ~= nil then
    return proto
  end
  return nil
end

--- Implementation. Returns (data, warnings, err).
local function impl(req)
  local q = req.query
  if type(q) ~= "table" then
    return nil, nil, { code = "E_VALIDATION" }
  end
  local kind = q.kind
  if type(kind) ~= "string" or not VALID_KINDS[kind] then
    return nil, nil, { code = "E_VALIDATION" }
  end

  local exact, fuzzy
  if q.name ~= nil then
    if type(q.name) ~= "string" or #q.name == 0 then
      return nil, nil, { code = "E_VALIDATION" }
    end
    exact = q.name
  elseif q.nameContains ~= nil then
    if type(q.nameContains) ~= "string" or #q.nameContains == 0 then
      return nil, nil, { code = "E_VALIDATION" }
    end
    fuzzy = q.nameContains
  else
    return nil, nil, { code = "E_VALIDATION" }
  end

  local limit = tonumber(req.limit) or DEFAULT_LIMIT
  limit = math.max(1, math.min(MAX_LIMIT, math.floor(limit)))

  local container = get_container(kind)
  local results = json.array({})

  if exact then
    -- A missing prototype is the "you invented a name" signal (R-18): E_NOT_FOUND.
    local proto = container and get_exact(container, exact)
    if not proto then
      return nil, nil, { code = "E_NOT_FOUND" }
    end
    results[1] = project(build_row(exact, kind, proto), req.fields)
  else
    -- Fuzzy: empty result is a NORMAL successful response (results: []), never an error.
    if container then
      local needle = fuzzy:lower()
      local matches = {}
      local ok = pcall(function()
        for name in pairs(container) do
          if type(name) == "string" and name:lower():find(needle, 1, true) then
            matches[#matches + 1] = name
          end
        end
      end)
      if ok then
        table.sort(matches) -- deterministic output regardless of LuaCustomTable iteration order
        for i = 1, math.min(limit, #matches) do
          local name = matches[i]
          local proto = get_exact(container, name)
          if proto then
            results[#results + 1] = project(build_row(name, kind, proto), req.fields)
          end
        end
      end
    end
  end

  return json.object({ results = results }), nil, nil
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
