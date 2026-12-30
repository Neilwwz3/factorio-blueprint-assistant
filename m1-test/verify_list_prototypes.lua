#!/usr/bin/env lua
-- Independent verification harness for llm/list_prototypes.lua (contract §3.8).
--
-- SELF-CONTAINED on purpose: mock_run.lua is shared with another teammate, so this file defines
-- its own minimal Factorio globals (same conventions) and adds the missing `prototypes` mock.
-- It calls llm.list_prototypes.handle DIRECTLY (handler contract) and also goes through the
-- dispatch.remote interface (envelope + JSON serialization + SA gate).
--
-- Usage (from poc0-interop root):
--   tools/lua524/lua52.exe m1-test/verify_list_prototypes.lua [moddir]
-- Default moddir = mods/factorio-llm-mcp_0.1.0; pass m1-mods/... or m1-mods-sa/... to verify
-- the other two synced copies.
local moddir = arg[1] or "mods/factorio-llm-mcp_0.1.0"
package.path = moddir .. "/?.lua;" .. package.path

_G.log = function() end
_G.defines = { inventory = { character_main = 1, character_trash = 2, item_main = 3 } }
_G.helpers = {
  write_file = function() return true end,
  game_version = "2.1.24",
}
_G.game = { version = "2.1.24", tick = 100, players = {} }
_G.script = { active_mods = { base = "2.1.24" }, on_init = function() end, test_arg = nil }
_G.remote = { interfaces = {}, add_interface = function(name, t) _G.remote.interfaces[name] = t end }

local json = require("llm.json")

-- ---- prototypes mock (2.1.24 shape, R-31 trap included) -----------------------------------
-- Accessing a key that is not a raw field THROWS (2.1 removed-key behaviour). We also record
-- every such access so the test can PROVE `.category` was never touched by the handler.
local accessed = {}
local function mock_proto(fields)
  return setmetatable(fields, {
    __index = function(_, k)
      accessed[k] = (accessed[k] or 0) + 1
      error("LuaPrototype doesn't contain key " .. tostring(k) .. ".", 2)
    end,
  })
end
local function ing(t, name, amount)
  return mock_proto({ type = t, name = name, amount = amount })
end
local function prod(name, amount, extra)
  local p = { name = name }
  if extra then for k, v in pairs(extra) do p[k] = v end end
  if amount ~= nil then p.amount = amount end
  return mock_proto(p)
end

_G.prototypes = {
  recipe = {
    ["plastic-bar"] = mock_proto({
      name = "plastic-bar",
      categories = { "chemistry", "cryogenics" }, -- PLURAL ARRAY (R-31)
      ingredients = { ing("item", "coal", 1), ing("fluid", "petroleum-gas", 20) },
      products = { prod("plastic-bar", 2) },
      energy = 1,
    }),
    ["electronic-circuit"] = mock_proto({
      name = "electronic-circuit", categories = { "crafting" },
      ingredients = { ing("item", "iron-plate", 1), ing("item", "copper-cable", 3) },
      products = { prod("electronic-circuit", 1) }, energy = 0.5,
    }),
    ["advanced-circuit"] = mock_proto({
      name = "advanced-circuit", categories = { "crafting" },
      ingredients = { ing("item", "electronic-circuit", 2), ing("item", "plastic-bar", 2), ing("item", "copper-cable", 4) },
      products = { prod("advanced-circuit", 1) }, energy = 6,
    }),
    ["test-probabilistic"] = mock_proto({
      name = "test-probabilistic", categories = { "crafting" }, ingredients = {},
      products = { prod("rare", nil, { amount_min = 2, amount_max = 4, probability = 0.5 }) },
      energy = 2,
    }),
  },
  item = {
    ["iron-plate"] = mock_proto({ name = "iron-plate", type = "item" }),
    ["plastic-bar"] = mock_proto({ name = "plastic-bar", type = "item" }),
    ["copper-cable"] = mock_proto({ name = "copper-cable", type = "item" }),
  },
  entity = {
    ["assembling-machine-2"] = mock_proto({ name = "assembling-machine-2", type = "assembling-machine" }),
    ["transport-belt"] = mock_proto({ name = "transport-belt", type = "transport-belt" }),
  },
  fluid = {
    ["petroleum-gas"] = mock_proto({ name = "petroleum-gas", type = "fluid" }),
    ["water"] = mock_proto({ name = "water", type = "fluid" }),
  },
  technology = { ["automation"] = mock_proto({ name = "automation", type = "technology" }) },
}

local lp = require("llm.list_prototypes")
require("control") -- registers factorio_llm_mcp.dispatch at parse time
local disp = _G.remote.interfaces["factorio_llm_mcp"].dispatch
if not disp then error("dispatch interface not registered") end

local function mkreq(tool, params)
  local req = { tool = tool, requestId = "req-verify", ctx = { surface = "nauvis", force = "player", qualityProfile = "none" } }
  if params then for k, v in pairs(params) do req[k] = v end end
  return json.encode(req)
end
local function via_dispatch(tool, params)
  local raw = disp(mkreq(tool, params))
  return json.decode(raw), raw
end

local failures, passes = {}, 0
local function check(name, cond, detail)
  if cond then
    passes = passes + 1
    print("  PASS  " .. name)
  else
    failures[#failures + 1] = name
    print("  FAIL  " .. name .. (detail and (" -- " .. tostring(detail)) or ""))
  end
end

-- ==========================================================================================
print("== A. direct handler: llm.list_prototypes.handle ==")

-- A1 exact hit: full result shape
local d1, w1, e1 = lp.handle({ query = { kind = "recipe", name = "plastic-bar" },
                               fields = { "categories", "ingredients", "products", "energy" }, limit = 50 }, nil)
local r1 = d1 and d1.results and d1.results[1]
check("A1 ok, no err/warnings", d1 ~= nil and e1 == nil and w1 == nil, e1 and e1.code)
check("A1 results has exactly 1 row", d1 and d1.results and #d1.results == 1)
check("A1 name/kind/source", r1 and r1.name == "plastic-bar" and r1.kind == "recipe" and r1.source == "runtime:prototypes")
check("A1 categories PLURAL array", r1 and r1.categories and #r1.categories == 2
  and r1.categories[1] == "chemistry" and r1.categories[2] == "cryogenics", r1 and json.encode(r1.categories))
check("A1 ingredients", r1 and r1.ingredients and #r1.ingredients == 2
  and r1.ingredients[1].name == "coal" and r1.ingredients[1].amount == 1)
check("A1 products", r1 and r1.products and #r1.products == 1
  and r1.products[1].name == "plastic-bar" and r1.products[1].amount == 2)
check("A1 energy", r1 and r1.energy == 1)

-- A2 fluid ingredient phase:"fluid", item ingredient has NO phase
check("A2 fluid ingredient phase", r1 and r1.ingredients[2].phase == "fluid"
  and r1.ingredients[2].name == "petroleum-gas" and r1.ingredients[2].amount == 20)
check("A2 item ingredient no phase", r1 and r1.ingredients[1].phase == nil)

-- A3 exact miss = E_NOT_FOUND (R-18 anti-hallucination signal)
local _, _, e3 = lp.handle({ query = { kind = "recipe", name = "definitely-made-up-recipe" } }, nil)
check("A3 exact miss -> E_NOT_FOUND", e3 and e3.code == "E_NOT_FOUND", e3 and e3.code)
local _, _, e3b = lp.handle({ query = { kind = "item", name = "no-such-item" } }, nil)
check("A3 exact miss (item) -> E_NOT_FOUND", e3b and e3b.code == "E_NOT_FOUND")

-- A4 fields projection: only requested fields + name/kind/source always present
local d4 = lp.handle({ query = { kind = "recipe", name = "plastic-bar" }, fields = { "categories" } }, nil)
local r4 = d4 and d4.results[1]
check("A4 projection keeps categories", r4 and r4.categories ~= nil)
check("A4 projection drops ingredients/products/energy", r4 and r4.ingredients == nil
  and r4.products == nil and r4.energy == nil)
check("A4 name/kind/source always present", r4 and r4.name == "plastic-bar" and r4.kind == "recipe"
  and r4.source == "runtime:prototypes")
local d4b = lp.handle({ query = { kind = "recipe", name = "plastic-bar" }, fields = { "energy" } }, nil)
check("A4 projection single field energy", d4b and d4b.results[1].energy == 1
  and d4b.results[1].categories == nil and d4b.results[1].ingredients == nil)

-- A5 fuzzy empty result: handler returns an EMPTY ARRAY (json.array, not plain {})
local d5, _, e5 = lp.handle({ query = { kind = "recipe", nameContains = "zzzz-no-match" } }, nil)
check("A5 fuzzy empty ok, no err", d5 ~= nil and e5 == nil)
check("A5 fuzzy empty results is a table with 0 rows", d5 and d5.results and #d5.results == 0)
local mt5 = d5 and d5.results and getmetatable(d5.results)
check("A5 fuzzy empty marked as JSON array", mt5 and mt5.__jsontype == "array")

-- A6 fuzzy hit (case-insensitive substring), deterministic sorted order
local d6 = lp.handle({ query = { kind = "recipe", nameContains = "CIRCUIT" }, limit = 50 }, nil)
check("A6 fuzzy hit returns 2 recipes", d6 and #d6.results == 2, d6 and #d6.results)
check("A6 fuzzy results sorted", d6 and d6.results[1].name == "advanced-circuit"
  and d6.results[2].name == "electronic-circuit")

-- A7 limit boundary: 0 -> clamped to >=1; 2 -> exactly 2; 9999 -> clamped, returns all matches
local d7a = lp.handle({ query = { kind = "item", nameContains = "a" }, limit = 0 }, nil)
check("A7 limit=0 clamped to >=1 result", d7a and #d7a.results >= 1)
local d7b = lp.handle({ query = { kind = "item", nameContains = "a" }, limit = 2 }, nil)
check("A7 limit=2 caps at 2", d7b and #d7b.results == 2, d7b and #d7b.results)
local d7c = lp.handle({ query = { kind = "item", nameContains = "a" }, limit = 9999 }, nil)
check("A7 limit=9999 clamped, no error", d7c and #d7c.results <= 500)

-- A8 invalid kind / missing query / empty name -> E_VALIDATION
local _, _, e8a = lp.handle({ query = { kind = "frobnicate", name = "x" } }, nil)
check("A8 invalid kind -> E_VALIDATION", e8a and e8a.code == "E_VALIDATION", e8a and e8a.code)
local _, _, e8b = lp.handle({}, nil)
check("A8 missing query -> E_VALIDATION", e8b and e8b.code == "E_VALIDATION")
local _, _, e8c = lp.handle({ query = { kind = "recipe" } }, nil)
check("A8 no name/nameContains -> E_VALIDATION", e8c and e8c.code == "E_VALIDATION")
local _, _, e8d = lp.handle({ query = { kind = "recipe", name = "" } }, nil)
check("A8 empty name -> E_VALIDATION", e8d and e8d.code == "E_VALIDATION")
local _, _, e8e = lp.handle({ query = { kind = "recipe", nameContains = "" } }, nil)
check("A8 empty nameContains -> E_VALIDATION", e8e and e8e.code == "E_VALIDATION")

-- A9 all 5 kinds accepted; non-recipe kinds carry no fake recipe numbers
for _, k in ipairs({ "item", "recipe", "entity", "fluid", "technology" }) do
  local dk, _, ek = lp.handle({ query = { kind = k, nameContains = "a" } }, nil)
  check("A9 kind " .. k .. " accepted", dk ~= nil and ek == nil)
end
local d9 = lp.handle({ query = { kind = "item", name = "iron-plate" },
                       fields = { "categories", "ingredients", "products", "energy" } }, nil)
check("A9 item kind has no fake recipe fields", d9 and d9.results[1].ingredients == nil
  and d9.results[1].products == nil and d9.results[1].energy == nil and d9.results[1].categories == nil)

-- A10 expected_amount: (amount_min + amount_max)/2 * probability = 1.5
local d10 = lp.handle({ query = { kind = "recipe", name = "test-probabilistic" } }, nil)
check("A10 expected_amount min/max*probability", d10 and d10.results[1].products[1].amount == 1.5,
  d10 and d10.results[1].products[1].amount)

-- A11 PROVE `.category` was never touched during ALL handler calls above
check("A11 no `.category` access by handler", accessed["category"] == nil,
  accessed["category"] and ("touched " .. accessed["category"] .. " times"))
-- ...and prove the mock really models the 2.1.24 trap (AFTER the no-touch assertion).
local trap_ok = pcall(function() return _G.prototypes.recipe["plastic-bar"].category end)
check("A11 R-31 mock: `.category` THROWS", trap_ok == false)

-- A12 handler-level pcall: unexpected Lua error -> structured E_INTERNAL (never a dead RCON call)
local real_sort = table.sort
table.sort = function() error("injected Lua error", 2) end
local ok_call, _, _, e12 = pcall(lp.handle, { query = { kind = "recipe", nameContains = "circuit" } }, nil)
table.sort = real_sort
check("A12 E_INTERNAL on injected Lua error", ok_call == true and e12 and e12.code == "E_INTERNAL",
  e12 and e12.code or "handler crashed")

-- ==========================================================================================
print("== B. dispatch envelope + R-33 JSON serialization ==")

local env1, raw1 = via_dispatch("list_prototypes", {
  query = { kind = "recipe", name = "plastic-bar" },
  fields = { "categories", "ingredients", "products", "energy" }, limit = 50,
})
print("  RAW exact hit: " .. raw1)
check("B1 envelope ok/tool/requestId", env1.ok == true and env1.tool == "list_prototypes"
  and env1.requestId == "req-verify")
check("B1 envelope modContext", env1.modContext and env1.modContext.base == "2.1.24")
check("B1 data.results[1] full shape", env1.data and env1.data.results and env1.data.results[1]
  and env1.data.results[1].categories[1] == "chemistry" and env1.data.results[1].source == "runtime:prototypes"
  and raw1:find('"source":"runtime:prototypes"', 1) ~= nil
  and raw1:find('"source":"pack:live_pack"', 1) == nil)

local env2, raw2 = via_dispatch("list_prototypes", { query = { kind = "recipe", nameContains = "zzzz-no-match" } })
print("  RAW fuzzy empty: " .. raw2)
check("B2 fuzzy empty ok (not an error)", env2.ok == true and env2.error == nil)
check("B2 fuzzy empty results [] in JSON (R-33)", raw2:find('"results":%[%]', 1) ~= nil,
  raw2:match('"results":[^,}]*'))
check("B2 fuzzy empty no {} placeholder", raw2:find('"results":%{%}', 1) == nil)

local env3 = via_dispatch("list_prototypes", { query = { kind = "recipe", name = "made-up" } })
check("B3 E_NOT_FOUND through dispatch", env3.ok == false and env3.error.code == "E_NOT_FOUND")
local env4 = via_dispatch("list_prototypes", { query = { kind = "bogus", name = "x" } })
check("B4 E_VALIDATION through dispatch", env4.ok == false and env4.error.code == "E_VALIDATION")

-- ==========================================================================================
print("== C. SA gate + W_SPACE_AGE_ACTIVE consistency ==")
local WARN_MSG = "Space Age is active; read tools are allowed in V1 but derived/write tools are disabled (E_SURFACE_DISABLED)."

-- no SA: no warning
local c0 = via_dispatch("list_prototypes", { query = { kind = "recipe", name = "plastic-bar" } })
check("C1 non-SA: no warning", c0.warnings == nil)

-- SA active: list_prototypes whitelisted AND now carries the SAME warning as other read tools
_G.script.active_mods["space-age"] = "2.1.24"
local c1 = via_dispatch("list_prototypes", { query = { kind = "recipe", name = "plastic-bar" } })
check("C2 SA: not E_SURFACE_DISABLED", c1.ok == true and c1.error == nil, c1.error and c1.error.code)
check("C2 SA: W_SPACE_AGE_ACTIVE present", c1.warnings and c1.warnings[1]
  and c1.warnings[1].code == "W_SPACE_AGE_ACTIVE")
check("C2 SA: message EXACT match (no new wording)", c1.warnings and c1.warnings[1]
  and c1.warnings[1].message == WARN_MSG, c1.warnings and c1.warnings[1] and c1.warnings[1].message)
local c2 = via_dispatch("read_blueprint_library", { include = { library = false, inventory = false, cursor = false } })
check("C3 existing read tool still warns", c2.warnings and c2.warnings[1]
  and c2.warnings[1].code == "W_SPACE_AGE_ACTIVE")
check("C3 identical code+message across tools", c2.warnings and c2.warnings[1]
  and c2.warnings[1].code == c1.warnings[1].code and c2.warnings[1].message == c1.warnings[1].message)
_G.script.active_mods["space-age"] = nil

-- ==========================================================================================
print("\n== SUMMARY ==")
print("moddir: " .. moddir)
print("PASS: " .. passes .. "  FAIL: " .. #failures)
if #failures == 0 then
  print("ALL CHECKS PASSED")
else
  print("FAILURES: " .. table.concat(failures, ", "))
end
os.exit(#failures == 0 and 0 or 1)
