--- M13: pipes for the fluid ingredients of craft rows. After the rows and their belts are placed, each
--- machine whose recipe uses a fluid gets a pipe to that fluid's connection, from the fluid input port
--- (engine/fluids.lua routes them, never letting two fluids touch, with pipe-to-ground under the belts).
--- A machine's connections its recipe does not use are kept free of every fluid.
---
--- Which connection takes which fluid: the recipe's `fluid_boxes` (the game pack) gives each fluid's
--- index among the machine's input (or output) boxes; each box's connection is the machine's tile at
--- `positions[facing]` and its side `direction` turned with the machine.
local blueprint = require("engine.blueprint")
local fluids = require("engine.fluids")
local issues = require("engine.issues")

local craft_fluids = {}

craft_fluids.MAX_EXPANSIONS = 20000 -- per connection

local function by_position(a, b)
  if a.position.y ~= b.position.y then
    return a.position.y < b.position.y
  end
  return a.position.x < b.position.x
end

--- The fluid connections of the placed machines. Returns used ({fluid, position, direction, conn},
--- sorted), unused ({position, direction}) and the fluids made by machines (set).
function craft_fluids.connections(entities, pack)
  local used, unused, made = {}, {}, {}
  for _, e in ipairs(entities) do
    local m = pack.machines and pack.machines[e.name]
    local r = e.recipe and pack.recipes[e.recipe]
    if m and m.fluid_boxes and r then
      local facing = e.direction or 0
      local k = math.floor(facing / 4)
      local fb = r.fluid_boxes or { inputs = {}, outputs = {} }
      local by_index = { input = {}, output = {} }
      for f, i in pairs(fb.inputs or {}) do
        by_index.input[i] = f
      end
      for f, i in pairs(fb.outputs or {}) do
        by_index.output[i] = f
        made[f] = true
      end
      local count = { input = 0, output = 0 }
      for _, box in ipairs(m.fluid_boxes) do
        local kind = box.production == "output" and "output" or "input"
        count[kind] = count[kind] + 1
        local fluid = by_index[kind][count[kind]]
        for _, c in ipairs(box.connections) do
          local at = c.positions[k + 1]
          local piece = {
            position = {
              x = math.floor(e.position.x + at.x) + 0.5,
              y = math.floor(e.position.y + at.y) + 0.5,
            },
            direction = (c.direction + facing) % 16,
          }
          if fluid then
            piece.fluid, piece.conn = fluid, true
            piece.made = kind == "output" or nil -- the machine makes this fluid (an outlet)
            used[#used + 1] = piece
          else
            unused[#unused + 1] = piece
          end
        end
      end
    end
  end
  table.sort(used, by_position)
  table.sort(unused, by_position)
  return used, unused, made
end

--- The tiles the belts need (routing nets): each net's source, its goals and the tile before each goal
--- in every direction a belt may arrive from, and its reserved tiles. Pipes keep off them.
function craft_fluids.belt_tiles(nets)
  local out = {}
  local function vec(d)
    return ({ [0] = { 0, -1 }, [4] = { 1, 0 }, [8] = { 0, 1 }, [12] = { -1, 0 } })[d]
  end
  for _, net in ipairs(nets) do
    if net.from then
      out[#out + 1] = { x = net.from.x, y = net.from.y }
    end
    for _, g in ipairs(net.goals or {}) do
      out[#out + 1] = { x = g.x, y = g.y }
      for d in pairs(g.dirs or {}) do
        local v = vec(d)
        if v then
          out[#out + 1] = { x = g.x - v[1], y = g.y - v[2] }
        end
      end
    end
    for _, t in ipairs(net.reserve or {}) do
      out[#out + 1] = { x = t.x, y = t.y }
    end
  end
  return out
end

--- Pipes from the fluid input ports to every machine connection that takes a fluid. entities: the
--- layout so far (rows, belts, ports); p: the problem (fluid_inputs, area, obstacles). Returns the new
--- entities (pipes, pipe-to-ground, the fluid input ports) or nil, issues; {} when no machine uses a
--- fluid.
function craft_fluids.route(entities, p, pack, keep_free)
  local used, unused = craft_fluids.connections(entities, pack)
  if #used == 0 then
    return {}
  end
  -- everything placed is in the way (pipe-to-ground passes under it)
  local numbered = {}
  for i, e in ipairs(entities) do
    local copy = {}
    for k, v in pairs(e) do
      copy[k] = v
    end
    copy.entity_number = i
    numbered[i] = copy
  end
  local model = blueprint.load({ entities = numbered }, pack)
  local obstacles, seen = {}, {}
  local function block(x, y)
    local k = x .. "," .. y
    if not seen[k] then
      seen[k] = true
      obstacles[#obstacles + 1] = { x = x, y = y }
    end
  end
  for _, t in ipairs(p.obstacles or {}) do
    block(t.x, t.y)
  end
  for _, t in ipairs(keep_free or {}) do
    block(t.x, t.y)
  end
  for _, e in ipairs(model.entities) do
    for _, t in ipairs(e.tiles) do
      block(t[1], t[2])
    end
  end
  table.sort(obstacles, function(a, b)
    if a.y ~= b.y then
      return a.y < b.y
    end
    return a.x < b.x
  end)
  local inputs = {}
  for _, f in ipairs(p.fluid_inputs or {}) do
    inputs[#inputs + 1] = { fluid = f.fluid, position = f.position }
  end
  -- a fluid the rows make: its pipes grow from the fluid output port to the machines' outlets (pipes
  -- carry both ways: the port is the network's root, as an input port is)
  local out_at = {}
  for _, o in ipairs(p.outputs or { p.output }) do
    if o.fluid then
      inputs[#inputs + 1] = { fluid = o.item, position = o.position }
      out_at[math.floor(o.position.x) .. "," .. math.floor(o.position.y)] = o.item
    end
  end
  local raw = {
    kind = "fluid",
    inputs = inputs,
    outputs = used,
    keep = unused,
    area = p.area,
    obstacles = obstacles,
    tiers = { pipe = p.tiers.pipe, underground = p.tiers.pipe_underground },
  }
  local fp, errors = fluids.load(raw, pack)
  if not fp then
    return nil, errors
  end
  -- the game runs this in one tick: a turn whose pipes do not route gives up soon (the next is tried)
  local a = p.area
  local tiles = (a[2][1] - a[1][1]) * (a[2][2] - a[1][2])
  fp.max_expansions = math.min(craft_fluids.MAX_EXPANSIONS, 3 * tiles)
  fp.budget = { left = math.max(3000, 4 * tiles) }
  -- the fluids in order of name; if that does not route, the other way round
  local names, seen_fluid = {}, {}
  for _, u in ipairs(used) do
    if not seen_fluid[u.fluid] then
      seen_fluid[u.fluid] = true
      names[#names + 1] = u.fluid
    end
  end
  table.sort(names)
  local pipes
  pipes, errors = fluids.route(fp)
  if not pipes and #names > 1 then
    local reversed = {}
    for i = #names, 1, -1 do
      reversed[#reversed + 1] = names[i]
    end
    fp.fluid_order = reversed
    pipes = fluids.route(fp)
  end
  if not pipes then
    return nil, errors
  end
  local report = fluids.validate(pipes, fp, pack)
  if not report.ok then
    return nil,
      {
        issues.new(
          "internal",
          "the pipes do not validate: " .. report.errors[1].message,
          "please report this, with the problem file"
        ),
      }
  end
  -- the pipes on the fluid input ports' tiles are the ports
  local port_at = {}
  for _, f in ipairs(fp.inputs) do
    port_at[f.x .. "," .. f.y] = f.fluid
  end
  for _, e in ipairs(pipes) do
    local at = math.floor(e.position.x) .. "," .. math.floor(e.position.y)
    if out_at[at] then
      e.name, e.tags = blueprint.FLUID_OUTPUT_PORT, { [fluids.PORT_TAG] = out_at[at] }
    elseif port_at[at] then
      e.name, e.tags = fluids.INPUT_PORT, { [fluids.PORT_TAG] = port_at[at] }
    end
  end
  return pipes, {}
end

return craft_fluids
