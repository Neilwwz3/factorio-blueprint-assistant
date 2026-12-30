--- M13: an oil field (the fluid analog of M9f ore fields). A fluid output port for crude oil, and the oil
--- wells under the area: a pumpjack on each well that has room, turned so its outlet points towards
--- the port, and pipes from every outlet to the port (engine/fluids.lua; the port is the root the pipes
--- grow from). A pumpjack whose outlet no pipe can reach is left out. Poles power the pumpjacks.
---
--- Problem (kind "oil"): output {fluid, position}, area, resources [{name, x, y, amount?}] (the wells,
--- by tile; amount: the well's yield as the game counts it, 100% = the resource's `normal`), obstacles,
--- tiers {pumpjack (default: the first drill for that resource with a fluid output), pipe, underground,
--- poles}.
local direction = require("engine.model.direction")
local fraction = require("engine.model.fraction")
local issues = require("engine.issues")
local fluids = require("engine.fluids")
local power = require("engine.power")
local catalogue = require("engine.catalogue")

local oil = {}

local function key(x, y)
  return x .. "," .. y
end

local VEC = {
  [direction.NORTH] = { 0, -1 },
  [direction.EAST] = { 1, 0 },
  [direction.SOUTH] = { 0, 1 },
  [direction.WEST] = { -1, 0 },
}
local FACINGS = { direction.NORTH, direction.EAST, direction.SOUTH, direction.WEST }

--- The drill's outlet when it faces `facing` and stands with its centre tile on (x, y): the tile where a
--- pipe joins it. nil when the drill has no fluid output.
function oil.outlet(drill, facing, x, y)
  for _, box in ipairs(drill.fluid_boxes or {}) do
    if box.production == "output" then
      local c = box.connections[1]
      local k = math.floor(facing / 4)
      local at = c.positions[k + 1]
      local v = VEC[(c.direction + facing) % 16]
      return { x = x + at.x + v[1], y = y + at.y + v[2] }
    end
  end
  return nil
end

local function err(code, message, hint)
  return nil, { issues.new(code, message, hint) }
end

--- Solve an oil field: result {blueprint, report, plan, layout, warnings, rate, power} or nil, issues.
function oil.solve(raw, pack)
  local o = raw.output
  if type(o) ~= "table" or type(o.fluid) ~= "string" or type(o.position) ~= "table" then
    return err("missing-output", "an oil field needs an output port with a fluid", "add an output with a fluid")
  end
  if type(raw.area) ~= "table" then
    return err("bad-area", "an oil field needs an area", "add area: [[x1, y1], [x2, y2]]")
  end
  local a = raw.area
  local tiers = raw.tiers or {}
  -- the wells that give the output's fluid, and a pumpjack that can pump them
  local wanted = {}
  for name, res in pairs(pack.resources or {}) do
    for _, r in ipairs(res.results or {}) do
      if r.type == "fluid" and r.name == o.fluid then
        wanted[name] = res
      end
    end
  end
  local wells = {}
  for _, t in ipairs(raw.resources or {}) do
    if wanted[t.name] and t.x >= a[1][1] and t.y >= a[1][2] and t.x < a[2][1] and t.y < a[2][2] then
      wells[#wells + 1] = t
    end
  end
  if #wells == 0 then
    return err(
      "no-oil-wells",
      "no " .. o.fluid .. " wells in the area",
      "drag over an oil field (the wells), with the output port on its edge"
    )
  end
  local drill_name = tiers.pumpjack
  if not drill_name then
    local names = {}
    for name, d in pairs(pack.drills or {}) do
      local category = wanted[wells[1].name].category
      for _, c in ipairs(d.categories or {}) do
        if c == category and oil.outlet(d, 0, 0, 0) then
          names[#names + 1] = name
        end
      end
    end
    table.sort(names)
    drill_name = names[1]
  end
  local drill = drill_name and pack.drills[drill_name]
  if not (drill and oil.outlet(drill, 0, 0, 0)) then
    return err("unknown-tier", "no pumpjack is known for " .. o.fluid, "add tiers.pumpjack to the problem")
  end
  local half = math.floor(drill.size[1] / 2)
  local ox, oy = math.floor(o.position.x), math.floor(o.position.y)
  -- the nearest wells first; a pumpjack where its whole body fits
  table.sort(wells, function(u, v)
    local du, dv = math.abs(u.x - ox) + math.abs(u.y - oy), math.abs(v.x - ox) + math.abs(v.y - oy)
    if du ~= dv then
      return du < dv
    end
    if u.y ~= v.y then
      return u.y < v.y
    end
    return u.x < v.x
  end)
  local blocked = {}
  for _, t in ipairs(raw.obstacles or {}) do
    blocked[key(t.x, t.y)] = true
  end
  local taken = { [key(ox, oy)] = true }
  local function inside(x, y)
    return x >= a[1][1] and y >= a[1][2] and x < a[2][1] and y < a[2][2]
  end
  local jacks = {}
  for _, w in ipairs(wells) do
    local fits = true
    for dx = -half, half do
      for dy = -half, half do
        local x, y = w.x + dx, w.y + dy
        fits = fits and inside(x, y) and not blocked[key(x, y)] and not taken[key(x, y)]
      end
    end
    if fits then
      for dx = -half, half do
        for dy = -half, half do
          taken[key(w.x + dx, w.y + dy)] = true
        end
      end
      jacks[#jacks + 1] = { well = w }
    end
  end
  -- turn each towards the port: the free outlet nearest to it
  local outlets, outlet_list = {}, {}
  local kept = {}
  for _, j in ipairs(jacks) do
    local best, best_d
    for _, f in ipairs(FACINGS) do
      local t = oil.outlet(drill, f, j.well.x, j.well.y)
      ---@cast t -nil
      if
        inside(t.x, t.y)
        and not blocked[key(t.x, t.y)]
        and (not taken[key(t.x, t.y)] or (t.x == ox and t.y == oy))
      then
        local d = math.abs(t.x - ox) + math.abs(t.y - oy)
        if not best_d or d < best_d then
          best, best_d = { facing = f, tile = t }, d
        end
      end
    end
    if best then
      j.facing, j.outlet = best.facing, best.tile
      kept[#kept + 1] = j
      local k = key(best.tile.x, best.tile.y)
      if not outlets[k] and not (best.tile.x == ox and best.tile.y == oy) then
        outlets[k] = true
        outlet_list[#outlet_list + 1] = best.tile
      end
    else
      for dx = -half, half do
        for dy = -half, half do
          taken[key(j.well.x + dx, j.well.y + dy)] = nil
        end
      end
    end
  end
  -- pipes: from the port (the root) to every outlet; the pumpjacks' bodies are in the way
  local obstacles = {}
  for _, t in ipairs(raw.obstacles or {}) do
    obstacles[#obstacles + 1] = t
  end
  for k in pairs(taken) do
    if k ~= key(ox, oy) then
      local x, y = k:match("^(-?%d+),(-?%d+)$")
      obstacles[#obstacles + 1] = { x = tonumber(x), y = tonumber(y) }
    end
  end
  table.sort(obstacles, function(u, v)
    if u.y ~= v.y then
      return u.y < v.y
    end
    return u.x < v.x
  end)
  local function router_problem(list)
    local outs = {}
    for _, t in ipairs(list) do
      outs[#outs + 1] = { fluid = o.fluid, position = { x = t.x + 0.5, y = t.y + 0.5 } }
    end
    return {
      kind = "fluid",
      inputs = { { fluid = o.fluid, position = { x = ox + 0.5, y = oy + 0.5 } } },
      outputs = outs,
      area = a,
      obstacles = obstacles,
      tiers = { pipe = tiers.pipe, underground = tiers.underground },
    }
  end
  local entities, unrouted
  if #outlet_list > 0 then
    local p, errors = fluids.load(router_problem(outlet_list), pack)
    if not p then
      return nil, errors
    end
    p.optional = true
    local pipes, route_errors, left = fluids.route(p)
    if not pipes then
      return nil, route_errors
    end
    entities, unrouted = pipes, left or {}
  else
    -- every pumpjack pumps straight into the port
    entities, unrouted =
      { { name = tiers.pipe or (catalogue.pipes(pack)), position = { x = ox + 0.5, y = oy + 0.5 } } }, {}
  end
  local lost = {}
  for _, u in ipairs(unrouted or {}) do
    lost[key(u.x, u.y)] = true
  end
  local pumping, routed = {}, {}
  for _, j in ipairs(kept) do
    if not lost[key(j.outlet.x, j.outlet.y)] then
      pumping[#pumping + 1] = j
    end
  end
  for _, t in ipairs(outlet_list) do
    if not lost[key(t.x, t.y)] then
      routed[#routed + 1] = t
    end
  end
  if #pumping == 0 then
    return err(
      "oil-no-room",
      "no pumpjack fits on a well with a pipe to the port",
      "select a larger area around the wells, or move the output port nearer to them"
    )
  end
  -- the pipes must validate: every routed outlet joined to the port, one network
  local report = { ok = true, errors = {} }
  if #routed > 0 then
    report = fluids.validate(entities, assert(fluids.load(router_problem(routed), pack)), pack)
  end
  if not report.ok then
    return err(
      "internal",
      "the pipes do not validate: " .. report.errors[1].message,
      "please report this, with the problem file"
    )
  end
  -- the port is the pipe on its tile
  local pipe_tiles = {}
  for _, e in ipairs(entities) do
    local x, y = math.floor(e.position.x), math.floor(e.position.y)
    pipe_tiles[key(x, y)] = true
    if x == ox and y == oy then
      e.name, e.tags = fluids.OUTPUT_PORT, { [fluids.PORT_TAG] = o.fluid }
    end
  end
  local rate = fraction.from(0)
  local res = wanted[wells[1].name]
  local per_jack = fraction.from(drill.mining_speed) / fraction.from(res.mining_time) * res.results[1].amount
  for _, j in ipairs(pumping) do
    local e = { name = drill_name, position = { x = j.well.x + 0.5, y = j.well.y + 0.5 } }
    if j.facing ~= direction.NORTH then
      e.direction = j.facing
    end
    entities[#entities + 1] = e
    -- the yield: amount / normal (100% without an amount)
    local yield = (j.well.amount and res.normal) and fraction.new(j.well.amount, res.normal) or fraction.from(1)
    rate = rate + per_jack * yield
  end
  for i, e in ipairs(entities) do
    e.entity_number = i
  end
  local result = {
    blueprint = {
      blueprint = {
        item = "blueprint",
        label = "Interpose: " .. o.fluid .. " from " .. #pumping .. " pumpjacks",
        entities = entities,
      },
    },
    report = report,
    plan = { steps = {}, inputs = {}, warnings = {}, drills = #pumping },
    layout = { rows = {}, entities = entities },
    warnings = {},
    rate = rate,
    area = a,
  }
  if #pumping < #wells then
    result.warnings[#result.warnings + 1] = issues.new(
      "oil-wells-left",
      string.format("%d of %d wells get a pumpjack; the others have no room", #pumping, #wells),
      "select a larger area around the wells to use more of them"
    )
  end
  if tiers.poles and #tiers.poles > 0 then
    local no_poles = {}
    for k in pairs(blocked) do
      no_poles[k] = true
    end
    for k in pairs(pipe_tiles) do
      no_poles[k] = true
    end
    result.power = power.cover(entities, pack, { area = a, blocked = no_poles, poles = tiers.poles })
  end
  return result, {}
end

return oil
