--- M3 (Phase 2) handler: solve_layout
---
--- Turns a target item (or an already-computed derive_supply_chain chain) into a composed, in-memory
--- blueprint layout (a handle). Drives the pipeline:
---   derive (if needed) -> decompose_chain -> engine.solve (per subfactory)
---     -> composer (grid tiling, no cross-subfactory belts in v1) -> store.save_layout.
---
--- Engine call sequence (per m3-engine-api.md §1 / §2.2): for each subfactory we build a raw problem
--- with auto_inputs=true (the engine lays out the subfactory internally and reports the used area), then
--- call engine.solve(raw, pack) — the top-level entry routes auto_inputs to solve.run_auto. pack comes
--- from live_pack.build() (cached). No storage / register_metatable needed: v1 is synchronous.
---
--- Returns (data, warnings, err) per the M3 tuple convention. dispatch.lua wraps the tuple.
--- Does NOT call util.env itself (v1 决策 #1).

local json = require("llm.json")
local engine = require("engine")
local live_pack = require("llm.live_pack")
local derive_supply_chain = require("llm.derive_supply_chain")
local m3_decompose = require("llm.m3_decompose")
local store = require("llm.m3_store")

local TIER_DEFAULTS = {
  belt = "transport-belt",
  underground = "underground-belt",
  inserter = "inserter",
  fluid = "pipe",                       -- pipe | pipe-to-ground (Q: fluid entity for fluid ports)
}

local GAP = 4            -- tile gap between tiled subfactories
local GRID_CAP = 200    -- soft cap on composed width before wrapping to a new row

--- Shallow-of-tables deep copy (blueprint entities are plain tables with no metatables).
local function deepcopy(o)
  if type(o) ~= "table" then return o end
  local t = {}
  for k, v in pairs(o) do t[k] = deepcopy(v) end
  return t
end

--- Build one engine problem from a subfactory. auto_inputs=true lets the engine pick the input ports
--- and the area internally (m3-engine-api.md §2.2, the recommended single-node path). The reported area
--- is read from result.area by the caller; we do not rely on it for Q6 (we recompute the real bbox).
local function build_problem(sub, tiers, area_budget)
  local node = sub.node
  local a = area_budget or {{0, 0}, {60, 60}}
  return {
    kind = "craft",
    output = {
      item = node.item,
      rate = node.rate,
      position = { x = a[2][1] - 1.5, y = (a[1][2] + a[2][2]) / 2 },
      direction = 4,
    },
    area = a,
    tiers = {
      machine = sub.machine,
      belt = tiers.belt,
      underground = tiers.underground,
      inserter = tiers.inserter,
    },
    auto_inputs = true,
  }
end

--- Real bounding box of an entity array (min/max of .position). Engine directions/coords are independent
--- of the area envelope, so this is the trustworthy footprint for tiling and Q6.
local function bbox(ents)
  local minx, miny, maxx, maxy = math.huge, math.huge, -math.huge, -math.huge
  for i = 1, #ents do
    local p = ents[i] and ents[i].position
    local x = (p and type(p.x) == "number") and p.x or 0
    local y = (p and type(p.y) == "number") and p.y or 0
    if x < minx then minx = x end
    if y < miny then miny = y end
    if x > maxx then maxx = x end
    if y > maxy then maxy = y end
  end
  if minx == math.huge then return {0, 0, 0, 0} end
  return {minx, miny, maxx, maxy}
end

--- Tiling composer (v1): place every subfactory on a uniform grid, offset so each starts at its own
--- origin, renumber entities globally. `solved_list[i]` = { entities, recipe, machine }.
--- Returns (all_entities, subfactory_meta[], total_area).
local function compose(solved_list)
  local boxes = {}
  local maxW, maxH = 0, 0
  for i = 1, #solved_list do
    local bb = bbox(solved_list[i].entities)
    local w, h = bb[3] - bb[1], bb[4] - bb[2]
    boxes[i] = { bb = bb, w = w, h = h }
    if w > maxW then maxW = w end
    if h > maxH then maxH = h end
  end
  local cellW, cellH = maxW + GAP, maxH + GAP
  local cols = math.max(1, math.floor((GRID_CAP - GAP) / cellW))
  local all = {}
  local sub_meta = {}
  local totalMaxX, totalMaxY = 0, 0
  for i = 1, #solved_list do
    local b = boxes[i]
    local col = (i - 1) % cols
    local row = math.floor((i - 1) / cols)
    local offx = col * cellW
    local offy = row * cellH
    local ents = solved_list[i].entities
    for j = 1, #ents do
      local e = ents[j]
      local c = deepcopy(e)
      c.position = {
        x = (e.position.x or 0) - b.bb[1] + offx,
        y = (e.position.y or 0) - b.bb[2] + offy,
      }
      all[#all + 1] = c
    end
    local g = { {offx, offy}, {offx + b.w, offy + b.h} }
    sub_meta[i] = {
      id = "sf-" .. i,
      recipe = solved_list[i].recipe,
      machine = solved_list[i].machine,
      area = g,
    }
    if g[2][1] > totalMaxX then totalMaxX = g[2][1] end
    if g[2][2] > totalMaxY then totalMaxY = g[2][2] end
  end
  for i = 1, #all do all[i].entity_number = i end
  local total = { {0, 0}, {totalMaxX, totalMaxY} }
  return all, sub_meta, total
end

local function handle(req, ctx)
  req = req or {}
  local chain = req.chain
  if type(chain) ~= "table" then
    local target = req.target or req.chainId   -- chainId reserved for future multi-chain requests
    if type(target) ~= "string" or #target == 0 then
      return nil, nil, { code = "E_VALIDATION" }
    end
    local ddata, dwarn, derr = derive_supply_chain.handle({ targets = { target } })
    if derr then
      -- propagate derive errors (E_VALIDATION / E_NOT_FOUND) as our own
      return nil, dwarn, derr
    end
    if type(ddata) ~= "table" or type(ddata.chains) ~= "table" or not ddata.chains[1] then
      return nil, dwarn, { code = "E_VALIDATION" }
    end
    chain = ddata.chains[1]
  end

  local pack = live_pack.build()
  if type(pack) ~= "table" then
    return nil, nil, { code = "E_INTERNAL" }
  end

  local tiers = req.tiers or {
    belt = TIER_DEFAULTS.belt,
    underground = TIER_DEFAULTS.underground,
    inserter = TIER_DEFAULTS.inserter,
    fluid = TIER_DEFAULTS.fluid,
  }
  local area_budget = req.areaBudget or {{0, 0}, {60, 60}}

  local decomp = m3_decompose.decompose_chain(chain, { area = area_budget })
  local subs = decomp.subfactories
  if #subs == 0 then
    return nil, nil, { code = "E_VALIDATION" }
  end

  local solved_list = {}
  local warnings = {}
  for i = 1, #subs do
    local sub = subs[i]
    local raw = build_problem(sub, tiers, area_budget)

    -- Optional pre-check (design §1.1): normalise + validate the problem. problem.load is safe with
    -- auto_inputs + empty inputs (the engine calls it the same way via auto.candidates). It returns
    -- (normalised, errors) where errors is ALWAYS a table ({} on success), so we must test #errors > 0
    -- to decide failure — a bare truthy check would wrongly reject valid problems. If it itself errors
    -- we fall through to engine.solve for the real error. pcall-wrapped so a missing/renamed API never
    -- crashes the handler.
    local okl, normalised, perr = pcall(engine.problem.load, raw, pack)
    if okl and type(perr) == "table" and #perr > 0 then
      return nil, nil, { code = "E_VALIDATION" }
    end

    local result, serr = engine.solve(raw, pack)
    if not result then
      return nil, nil, { code = "E_JOB_FAILED" }
    end
    local ents = result.blueprint
      and result.blueprint.blueprint
      and result.blueprint.blueprint.entities
    if type(ents) ~= "table" then
      return nil, nil, { code = "E_JOB_FAILED" }
    end
    solved_list[#solved_list + 1] = {
      entities = ents,
      recipe = sub.recipe,
      machine = sub.machine,
    }
  end

  local all_entities, sub_meta, total = compose(solved_list)

  local layout = {
    blueprint = {
      blueprint = {
        item = "blueprint",
        label = "M3:" .. tostring(chain.target or "chain"),
        entities = all_entities,
      },
    },
    subfactories = sub_meta,
    sinks = decomp.sinks,
    meta = {
      area = total,
      tiers = tiers,
      fluid_entity = tiers.fluid or TIER_DEFAULTS.fluid,
    },
  }

  local handle_id = store.save_layout(layout)

  return json.object({
    handle = handle_id,
    entityCount = #all_entities,
    subfactoryCount = #subs,
    sinkCount = #decomp.sinks,
    tiers = tiers,
    area = total,
  }), warnings, nil
end

return { handle = handle }
