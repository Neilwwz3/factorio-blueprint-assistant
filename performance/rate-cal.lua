-- Quick rate calibration
local script_dir = arg[0]:match("^(.*)[/\\][^/\\]+$") or "."
package.path = script_dir .. "/?.lua;" .. script_dir .. "/?/init.lua;"
  .. ";./interpose-src/?.lua;"
  .. "./interpose-src/?/init.lua;"
  .. package.path

local engine = require("engine.init")
local dkjson = dofile("./interpose-src/cli/vendor/dkjson.lua")

local function load_json(path)
  local f = io.open(path, "r")
  local c = f:read("*a"); f:close()
  return dkjson.decode(c)
end

local pack = load_json("./interpose-src/fixtures/packs/base-2.1.json")

print(string.format("%-8s %8s %10s", "rate", "entities", "time_ms"))

for _, rate in ipairs({"1", "2", "3", "4", "5", "6", "max"}) do
  local p = load_json("./qa/poc1-perf/test-rate-" .. rate .. ".json")
  local t0 = os.clock()
  local ok, result = pcall(engine.solve, p, pack)
  local t1 = os.clock()
  local ents = 0
  if ok and result and result.blueprint and result.blueprint.blueprint then
    ents = #result.blueprint.blueprint.entities
  end
  print(string.format("%-8s %8d %10.1f", rate, ents, (t1-t0)*1000))
end
