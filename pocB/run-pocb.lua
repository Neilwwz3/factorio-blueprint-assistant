#!/usr/bin/env lua
-- PoC-B pipeline runner: solve → validate → strip markers
-- Usage: lua52 run-pocb.lua <case-name>
-- Assumes cwd is interpose-src/ or package.path is set

local script_dir = "."
local interpose_dir = script_dir .. "/interpose-src"
local out_dir = script_dir .. "/pocB"

package.path = interpose_dir .. "/?.lua;" .. interpose_dir .. "/?/init.lua;" .. package.path

local engine = require("engine.init")
local json = require("cli.json")

-- Load pack
local pack_file = interpose_dir .. "/fixtures/packs/base-2.1.json"
local pf = io.open(pack_file, "r")
local pack = json.decode(pf:read("*a"))
pf:close()

-- Case definitions
local cases = {
  ["case1-circuits"] = {
    problem = interpose_dir .. "/fixtures/problems/circuits.json",
    desc = "circuits 4/s (baseline)"
  },
  ["case2-fluid-plastic"] = {
    problem = interpose_dir .. "/fixtures/problems/fluid-plastic.json",
    desc = "fluid-plastic (belt + fluid)"
  },
  ["case3-processing-unit"] = {
    problem = out_dir .. "/case3-processing-unit.json",
    desc = "processing-unit subchain (3 inputs)"
  },
}

-- Marker stripping (belt ports replaced with tiers.belt to match request)
local REPLACEMENTS = {
  ["interpose-input-port"] = nil,   -- filled dynamically from tiers.belt
  ["interpose-output-port"] = nil,
  ["interpose-fluid-input-port"] = "pipe",
  ["interpose-fluid-output-port"] = "pipe",
}

local function strip_markers(blueprint, belt_replacement)
  belt_replacement = belt_replacement or "transport-belt"
  local count = 0
  for _, ent in ipairs(blueprint.entities or {}) do
    local replacement = REPLACEMENTS[ent.name]
    if ent.name == "interpose-input-port" or ent.name == "interpose-output-port" then
      replacement = belt_replacement
    end
    if replacement then
      ent.name = replacement
      if ent.tags then
        ent.tags.interpose_item = nil
        local has_tags = false
        for _ in pairs(ent.tags) do has_tags = true; break end
        if not has_tags then ent.tags = nil end
      end
      if replacement == "pipe" then ent.direction = nil end
      count = count + 1
    end
  end
  return count
end

-- Static validation
local function static_validate(blueprint)
  local issues = {}
  local entity_count = #blueprint.entities

  -- 1. Check for overlapping entities
  local occupied = {}
  for _, ent in ipairs(blueprint.entities) do
    local key = string.format("%.1f,%.1f", ent.position.x, ent.position.y)
    if occupied[key] then
      issues[#issues + 1] = "overlap at " .. key .. ": " .. occupied[key] .. " vs " .. ent.name
    end
    occupied[key] = ent.name
  end

  -- 2. Check for required fields
  for i, ent in ipairs(blueprint.entities) do
    if not ent.name then
      issues[#issues + 1] = "entity " .. i .. " missing name"
    end
    if not ent.position then
      issues[#issues + 1] = "entity " .. i .. " missing position"
    end
  end

  -- 3. Check for remaining markers
  for _, ent in ipairs(blueprint.entities) do
    if ent.name and ent.name:find("interpose") then
      issues[#issues + 1] = "unstripped marker: " .. ent.name
    end
  end

  return issues, entity_count
end

-- Main
local case_name = arg and arg[1]
if not case_name or not cases[case_name] then
  print("Usage: lua52 run-pocb.lua <case-name>")
  print("Cases:")
  for k, v in pairs(cases) do
    print("  " .. k .. " - " .. v.desc)
  end
  os.exit(1)
end

local case = cases[case_name]
print("=== PoC-B: " .. case_name .. " ===")
print("Description: " .. case.desc)

-- Step 1: Solve
print("\n[1] SOLVE")
local f = io.open(case.problem, "r")
if not f then
  print("ERROR: Cannot open " .. case.problem)
  os.exit(1)
end
local problem = json.decode(f:read("*a"))
f:close()

local solve_ok, result = pcall(engine.solve, problem, pack)
if not solve_ok then
  print("SOLVE FAILED: " .. tostring(result))
  os.exit(1)
end

if not result or not result.blueprint or not result.blueprint.blueprint then
  print("SOLVE FAILED: no blueprint in result")
  os.exit(1)
end

local bp = result.blueprint.blueprint
local entity_count = #bp.entities
print("  Solved: " .. entity_count .. " entities")

-- Step 2: Validate (engine's own validate)
print("\n[2] VALIDATE")
local validate_ok, validate_result = pcall(engine.validate, bp, pack, problem)
if validate_ok then
  local issues = validate_result and validate_result.issues or {}
  print("  Validate result: " .. (validate_result and validate_result.ok and "PASS" or "FAIL"))
  if #issues > 0 then
    print("  Issues: " .. #issues)
    for i = 1, math.min(5, #issues) do
      print("    " .. tostring(issues[i]))
    end
  end
else
  print("  Validate error: " .. tostring(validate_result))
end

-- Step 3: Strip markers (use tiers.belt from problem for belt port replacement)
print("\n[3] STRIP MARKERS")
local belt_tier = problem.tiers and problem.tiers.belt or "transport-belt"
print("  Belt tier for port replacement: " .. belt_tier)
local stripped = strip_markers(bp, belt_tier)
print("  Stripped " .. stripped .. " marker entities")

-- Count entity types
local type_counts = {}
for _, ent in ipairs(bp.entities) do
  type_counts[ent.name] = (type_counts[ent.name] or 0) + 1
end
print("  Entity types after stripping:")
for name, count in pairs(type_counts) do
    print("    " .. name .. ": " .. count)
end

-- Step 4: Static validation
print("\n[4] STATIC VALIDATION")
local issues, ent_count = static_validate(bp)
print("  Entity count: " .. ent_count)
if #issues == 0 then
  print("  Static validation: PASS (no issues)")
else
  print("  Static validation: FAIL (" .. #issues .. " issues)")
  for i = 1, math.min(10, #issues) do
    print("    " .. issues[i])
  end
end

-- Step 5: Save outputs
print("\n[5] SAVE OUTPUTS")

-- Save full solve result
local solve_path = out_dir .. "/" .. case_name .. "-solve.json"
local sf = io.open(solve_path, "w")
sf:write(json.encode(result, { indent = "  " }))
sf:close()
print("  Solve result: " .. solve_path)

-- Save stripped result
local stripped_path = out_dir .. "/" .. case_name .. "-stripped.json"
local stripped_data = { blueprint = bp }
local stf = io.open(stripped_path, "w")
stf:write(json.encode(stripped_data, { indent = "  " }))
stf:close()
print("  Stripped result: " .. stripped_path)

-- Summary
print("\n=== SUMMARY ===")
print("Case: " .. case_name)
print("Entities: " .. entity_count .. " (before strip) / " .. ent_count .. " (after strip)")
print("Markers stripped: " .. stripped)
print("Static validation: " .. (#issues == 0 and "PASS" or "FAIL (" .. #issues .. " issues)"))
print("First-try pass: " .. (#issues == 0 and "YES" or "NO"))
