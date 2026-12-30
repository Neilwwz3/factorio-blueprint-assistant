--- M3 (Phase 2): chain -> subfactories + sinks decomposition.
---
--- Input : a single M2 derive_supply_chain `chain` (fields per derive_supply_chain.lua:596-603 /
---         contract §3.16): chain.tree (node tree), chain.byproducts[], chain.routes[], chain.machineMix,
---         chain.netRaw.
--- Output: { subfactories = {...}, sinks = {...} }.
---
--- Subfactory (one per recipe node the engine can build standalone):
---   { recipe, machine, count, crafting_speed, area_budget, node }
---   * recipe         = node.recipe  (e.g. "electronic-circuit")
---   * machine        = node.machineType  (the engine problem's machine name, e.g.
---                      "assembling-machine-3" / "steel-furnace" / "oil-refinery" / "chemical-plant")
---   * count          = node.machines  (M2-theoretical machine count; INFORMATIONAL only — the engine
---                      recomputes the exact count from output.rate when it solves)
---   * crafting_speed = node.craftingSpeed
---   * area_budget    = opts.area  (per-subfactory bounding-box budget, e.g. {{0,0},{60,60}})
---   * node           = back-reference to the tree node (carries item/rate/children for the solver)
--- Sink (one per voided byproduct):
---   { item, type, rate }   -- rate == byproducts[].voided (>0)
---
--- [需确认]MULTI (Q2 single-product priority): a multi-product node whose side product is not consumed
--- anywhere could be swapped to a single-product alternative recipe from chain.routes. v1 does NOT
--- perform the swap — it just marks the voided byproduct as a sink, which is the contract-compliant
--- fallback. Swapping is a future enhancement (decompose_chain already has the routes[] input available
--- should it be needed).

local M = {}

--- Recursively walk the tree; collect buildable recipe nodes into `out`.
local function collect_subfactories(node, area_budget, out)
  if type(node) ~= "table" then return end
  if node.kind == "recipe" then
    if type(node.machineType) == "string"
       and type(node.machines) == "number"
       and node.machines > 0 then
      out[#out + 1] = {
        recipe = node.recipe,
        machine = node.machineType,
        count = node.machines,
        crafting_speed = node.craftingSpeed,
        area_budget = area_budget,
        node = node,
      }
    end
  end
  local children = node.children or {}
  for i = 1, #children do
    collect_subfactories(children[i], area_budget, out)
  end
end

function M.decompose_chain(chain, opts)
  opts = opts or {}
  local area_budget = opts.area
  local subfactories = {}
  local sinks = {}

  if type(chain) == "table" and type(chain.tree) == "table" then
    collect_subfactories(chain.tree, area_budget, subfactories)
  end

  local byproducts = (type(chain) == "table" and type(chain.byproducts) == "table") and chain.byproducts or {}
  for i = 1, #byproducts do
    local b = byproducts[i]
    if type(b) == "table" and (b.voided or 0) > 0 then
      sinks[#sinks + 1] = { item = b.name, type = b.type, rate = b.voided }
    end
  end

  return { subfactories = subfactories, sinks = sinks }
end

return M
