#!/usr/bin/env lua
-- Run requirement.lua analysis on representative blueprints
-- Usage: lua52 run-real-bp-analysis.lua

local script_dir = "."
local interpose_dir = script_dir .. "/interpose-src"
local reps_dir = script_dir .. "/pocB/save-test/script-output/reps"

package.path = interpose_dir .. "/?.lua;" .. interpose_dir .. "/?/init.lua;" .. package.path

local json = require("cli.json")

-- Load pack
local pack_file = interpose_dir .. "/fixtures/packs/base-2.1.json"
local pf = io.open(pack_file, "r")
local pack = json.decode(pf:read("*a"))
pf:close()
print("Loaded pack: " .. pack_file)

-- Inline the requirement analysis (simplified, without blueprint string decode)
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

local function analyze(entities, pack)
  local consumed, produced = {}, {}
  local machines_by_recipe, unattributed = {}, {}
  local warnings = {}

  local is_machine = {}
  for name in pairs(pack.machines or {}) do is_machine[name] = "machine" end
  for name in pairs(pack.furnaces or {}) do is_machine[name] = "furnace" end

  for _, e in ipairs(entities) do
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

  -- Compute gaps
  local gap = {}
  local all_items = {}
  for name in pairs(consumed) do all_items[name] = true end
  for name in pairs(produced) do all_items[name] = true end

  for name in pairs(all_items) do
    local c = consumed[name] or 0
    local p = produced[name] or 0
    gap[name] = {
      gross = c,
      net = math.max(0, c - p),
      produced = p,
      consumed = c,
    }
  end

  return {
    machines_by_recipe = machines_by_recipe,
    unattributed = unattributed,
    warnings = warnings,
    gap = gap,
  }
end

-- Process each representative
local rep_files = {
  {file = "rep-1to10-0.json", label = "1-10: 开启装卸机配方 (3 entities)"},
  {file = "rep-1to10-1.json", label = "1-10: 万能随身小作坊 (5 entities)"},
  {file = "rep-1to10-2.json", label = "1-10: 造一点电磁工厂 (7 entities)"},
  {file = "rep-10to100-0.json", label = "10-100: 起手红瓶 (21 entities)"},
  {file = "rep-10to100-1.json", label = "10-100: 机器人飞装甲 (30 entities)"},
  {file = "rep-10to100-2.json", label = "10-100: 悬崖炸药 (63 entities)"},
  {file = "rep-100to500-0.json", label = "100-500: 初始小船 (261 entities)"},
  {file = "rep-100to500-1.json", label = "100-500: 后期冰 (428 entities)"},
  {file = "rep-100to500-2.json", label = "100-500: 前期或单人使用 (493 entities)"},
  {file = "rep-500plus-0.json", label = "500+: 中期改造 (641 entities)"},
  {file = "rep-500plus-1.json", label = "500+: 后期改造货运 (556 entities)"},
  {file = "rep-500plus-2.json", label = "500+: 奇观启动包 (866 entities)"},
}

local results = {}

for _, rep in ipairs(rep_files) do
  local path = reps_dir .. "/" .. rep.file
  local f = io.open(path, "r")
  if not f then
    print("\nSKIP " .. rep.label .. " (file not found)")
    goto continue
  end

  local content = f:read("*a")
  f:close()

  local ok, data = pcall(json.decode, content)
  if not ok then
    print("\nSKIP " .. rep.label .. " (JSON decode error)")
    goto continue
  end

  local entities = (data.blueprint and data.blueprint.entities) or data.entities
  if not entities then
    print("\nSKIP " .. rep.label .. " (no entities)")
    goto continue
  end

  print("\n=== " .. rep.label .. " ===")
  print("  Entities: " .. #entities)

  local result = analyze(entities, pack)

  -- Machines by recipe
  print("  Machines by recipe:")
  for recipe, count in pairs(result.machines_by_recipe) do
    print(string.format("    %s: %d", recipe, count))
  end

  -- Unattributed machines
  local unattr_count = 0
  for _, count in pairs(result.unattributed) do unattr_count = unattr_count + count end
  if unattr_count > 0 then
    print("  Unattributed machines: " .. unattr_count)
  end

  -- Warnings
  if #result.warnings > 0 then
    print("  Warnings (" .. #result.warnings .. "):")
    for i = 1, math.min(5, #result.warnings) do
      print("    " .. result.warnings[i])
    end
  end

  -- Gap table (top entries)
  print("  Requirement gap table (top 10 by gross):")
  local sorted = {}
  for name, g in pairs(result.gap) do
    sorted[#sorted + 1] = {name = name, g = g}
  end
  table.sort(sorted, function(a, b) return a.g.gross > b.g.gross end)
  for i = 1, math.min(10, #sorted) do
    local s = sorted[i]
    print(string.format("    %s: gross=%.1f, net=%.1f, produced=%.1f, consumed=%.1f",
      s.name, s.g.gross, s.g.net, s.g.produced, s.g.consumed))
  end

  -- Closed-loop check: net=0 items
  local closed_loop = {}
  for name, g in pairs(result.gap) do
    if g.net == 0 and g.produced > 0 then
      closed_loop[#closed_loop + 1] = name
    end
  end
  if #closed_loop > 0 then
    print("  Closed-loop intermediates (net=0): " .. table.concat(closed_loop, ", "))
  end

  results[rep.label] = {
    entity_count = #entities,
    machines = result.machines_by_recipe,
    warnings = result.warnings,
    gap = result.gap,
    closed_loop = closed_loop,
  }

  ::continue::
end

-- Summary
print("\n" .. string.rep("=", 60))
print("REQUIREMENT ANALYSIS SUMMARY")
print(string.rep("=", 60))
local total_with_warnings = 0
for label, r in pairs(results) do
  local status = #r.warnings == 0 and "CLEAN" or (#r.warnings .. " warnings")
  print(string.format("  %s: %d entities, %s", label:sub(1, 50), r.entity_count, status))
  if #r.warnings > 0 then total_with_warnings = total_with_warnings + 1 end
end
print(string.format("\nBlueprints with unknown-recipe warnings: %d/%d", total_with_warnings, #rep_files))
