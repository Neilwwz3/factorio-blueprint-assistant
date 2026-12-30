-- P1 Performance Benchmark for Interpose engine.solve
-- Run: lua52.exe bench.lua
-- Measures wall time for engine.solve and cross-tick job_step distribution

local script_dir = arg[0]:match("^(.*)[/\\][^/\\]+$") or "."
package.path = script_dir .. "/?.lua;" .. script_dir .. "/?/init.lua;"
  .. ";./interpose-src/?.lua;"
  .. "./interpose-src/?/init.lua;"
  .. package.path

local engine = require("engine.init")

-- Load pack (JSON -> Lua table via a simple parser)
local function load_json_file(path)
  local f = io.open(path, "r")
  if not f then error("Cannot open " .. path) end
  local content = f:read("*a")
  f:close()
  -- Use a simple JSON decode (dkjson-like)
  local dkjson = dofile("./interpose-src/cli/vendor/dkjson.lua")
  return dkjson.decode(content)
end

local function load_lua_file(path)
  return dofile(path)
end

-- High-resolution timer
local function now()
  return os.clock()
end

-- Load pack
print("Loading pack...")
local pack = load_json_file("./interpose-src/fixtures/packs/base-2.1.json")
print("Pack loaded. Recipes: " .. tostring(pack.recipes and #pack.recipes or "N/A"))

-- Load problems
local problems = {}
local problem_files = {
  { name = "tier-300", path = "./qa/poc1-perf/test-rate-4.json" },
  { name = "tier-500", path = "./interpose-src/fixtures/problems/circuits-two-chains.json" },
  { name = "tier-800", path = "./interpose-src/fixtures/problems/showcase.json" },
  { name = "circuits-max", path = "./interpose-src/fixtures/problems/circuits-max.json" },
  { name = "smelt-circuits", path = "./interpose-src/fixtures/problems/smelt-circuits.json" },
}

for _, pf in ipairs(problem_files) do
  local ok, p = pcall(load_json_file, pf.path)
  if ok then
    problems[#problems + 1] = { name = pf.name, data = p }
  else
    print("SKIP " .. pf.name .. ": " .. tostring(p))
  end
end

print("Loaded " .. #problems .. " problems")
print("")

-- ============================================================
-- PART 1: engine.solve wall time (3 runs each)
-- ============================================================
print("=== PART 1: engine.solve wall time ===")
print(string.format("%-15s %8s %10s %10s %10s %10s", "problem", "entities", "run1_ms", "run2_ms", "run3_ms", "p50_ms"))

local results = {}
for _, prob in ipairs(problems) do
  local times = {}
  local entity_count = 0
  for run = 1, 3 do
    local t0 = now()
    local ok, result = pcall(engine.solve, prob.data, pack)
    local t1 = now()
    if ok and result and result.blueprint and result.blueprint.blueprint then
      entity_count = #result.blueprint.blueprint.entities
    end
    times[run] = (t1 - t0) * 1000 -- ms
  end
  table.sort(times)
  local p50 = times[2]
  local max_t = times[3]
  local min_t = times[1]
  results[#results + 1] = {
    name = prob.name,
    entities = entity_count,
    times = times,
    p50 = p50,
    max = max_t,
    min = min_t,
  }
  print(string.format("%-15s %8d %10.1f %10.1f %10.1f %10.1f",
    prob.name, entity_count, times[1], times[2], times[3], p50))
end

print("")

-- ============================================================
-- PART 2: Cross-tick job_step distribution
-- ============================================================
print("=== PART 2: Cross-tick job_step distribution ===")
print("Testing job_new/job_step with different budgets")
print("")

local budgets = { 50, 200, 1000 }

for _, prob in ipairs(problems) do
  if prob.name == "tier-300" or prob.name == "tier-500" or prob.name == "tier-800" then
    print("--- " .. prob.name .. " ---")
    for _, budget in ipairs(budgets) do
      local job = engine.job_new(prob.data)
      local total_steps = 0
      local total_time = 0
      local tick_count = 0
      local tick_times = {}
      local max_tick_time = 0

      while not job.done do
        local t0 = now()
        local steps = engine.job_step(job, pack, budget)
        local t1 = now()
        local tick_ms = (t1 - t0) * 1000
        tick_count = tick_count + 1
        total_steps = total_steps + (steps or 0)
        total_time = total_time + tick_ms
        tick_times[tick_count] = tick_ms
        if tick_ms > max_tick_time then max_tick_time = tick_ms end
        if tick_count > 10000 then
          print("  WARN: exceeded 10000 ticks, aborting")
          break
        end
      end

      -- Calculate per-tick stats
      table.sort(tick_times)
      local p50_tick = tick_times[math.ceil(#tick_times / 2)] or 0
      local p90_tick = tick_times[math.ceil(#tick_times * 0.9)] or 0

      print(string.format("  budget=%4d: ticks=%4d, total_steps=%6d, total_ms=%8.1f, p50_tick=%6.2fms, p90_tick=%6.2fms, max_tick=%6.2fms",
        budget, tick_count, total_steps, total_time, p50_tick, p90_tick, max_tick_time))
    end
    print("")
  end
end

-- ============================================================
-- PART 3: Summary
-- ============================================================
print("=== SUMMARY ===")
print(string.format("%-15s %8s %10s %10s %10s", "problem", "entities", "p50_ms", "max_ms", "min_ms"))
for _, r in ipairs(results) do
  print(string.format("%-15s %8d %10.1f %10.1f %10.1f", r.name, r.entities, r.p50, r.max, r.min))
end

print("")
print("=== ANSWERS ===")
print("See analysis in report.")
