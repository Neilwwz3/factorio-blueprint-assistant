#!/usr/bin/env lua
-- PoC-B marker stripping: replace Interpose port markers with real entities
-- Usage: lua52 strip-markers.lua <solve-output.json> <stripped-output.json>
-- Must be run AFTER validate, as per spec.

local json = require("cli.json")

local INPUT_PORT = "interpose-input-port"
local OUTPUT_PORT = "interpose-output-port"
local FLUID_INPUT_PORT = "interpose-fluid-input-port"
local FLUID_OUTPUT_PORT = "interpose-fluid-output-port"

-- Replacement mapping
-- Belt ports are replaced with the requested belt tier (pass as 3rd arg)
-- Fluid ports are replaced with pipe
local BELT_REPLACEMENT_DEFAULT = "transport-belt"

local FLUID_REPLACEMENTS = {
  [FLUID_INPUT_PORT] = "pipe",
  [FLUID_OUTPUT_PORT] = "pipe",
}

local BELT_MARKERS = {
  [INPUT_PORT] = true,
  [OUTPUT_PORT] = true,
}

local function strip_markers(blueprint, belt_replacement)
  belt_replacement = belt_replacement or BELT_REPLACEMENT_DEFAULT
  local stripped_count = 0
  for _, ent in ipairs(blueprint.entities or {}) do
    local replacement
    if BELT_MARKERS[ent.name] then
      replacement = belt_replacement
    else
      replacement = FLUID_REPLACEMENTS[ent.name]
    end
    if replacement then
      ent.name = replacement
      -- Remove tags.interpose_item
      if ent.tags then
        ent.tags.interpose_item = nil
        -- If tags is now empty, remove it entirely
        local has_tags = false
        for _ in pairs(ent.tags) do
          has_tags = true
          break
        end
        if not has_tags then
          ent.tags = nil
        end
      end
      -- Remove direction for pipes (pipes don't have direction)
      if replacement == "pipe" then
        ent.direction = nil
      end
      stripped_count = stripped_count + 1
    end
  end
  return stripped_count
end

-- Main
local input_path = arg[1]
local output_path = arg[2]
local belt_replacement = arg[3]  -- optional, defaults to transport-belt

if not input_path or not output_path then
  io.stderr:write("Usage: lua52 strip-markers.lua <solve-output.json> <stripped-output.json> [belt-tier]\n")
  os.exit(1)
end

-- Read input
local f = io.open(input_path, "r")
if not f then
  io.stderr:write("Cannot open " .. input_path .. "\n")
  os.exit(1)
end
local content = f:read("*a")
f:close()

local data = json.decode(content)
if not data or not data.blueprint then
  io.stderr:write("Invalid solve output: no blueprint field\n")
  os.exit(1)
end

-- Strip markers
local count = strip_markers(data.blueprint, belt_replacement)
io.stderr:write(string.format("Stripped %d marker entities (belt replacement: %s)\n", count, belt_replacement or BELT_REPLACEMENT_DEFAULT))

-- Count entity types after stripping
local type_counts = {}
for _, ent in ipairs(data.blueprint.entities or {}) do
  type_counts[ent.name] = (type_counts[ent.name] or 0) + 1
end

io.stderr:write("Entity types after stripping:\n")
for name, count in pairs(type_counts) do
  io.stderr:write(string.format("  %s: %d\n", name, count))
end

-- Write output
local out = json.encode(data, { indent = "  " })
local of = io.open(output_path, "w")
if not of then
  io.stderr:write("Cannot write " .. output_path .. "\n")
  os.exit(1)
end
of:write(out)
of:close()

io.stderr:write("Wrote " .. output_path .. "\n")
os.exit(0)
