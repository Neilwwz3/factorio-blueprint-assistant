--- Validator: placement (collisions, area) + item flow. Same code for the CLI and in-game.
local blueprint = require("engine.blueprint")
local placement = require("engine.validate.placement")
local flow = require("engine.validate.flow")
local fluids = require("engine.fluids")
local craft_fluids = require("engine.placement.craft_fluids")

local validate = {}

local function by_entity(a, b)
  if (a.entity or 0) ~= (b.entity or 0) then
    return (a.entity or 0) < (b.entity or 0)
  end
  if a.code ~= b.code then
    return a.code < b.code
  end
  return a.message < b.message
end

--- Validate a blueprint table against a game pack.
--- opts.area: optional allowed area {{x1, y1}, {x2, y2}} in tiles.
--- opts.resources: optional ore under the blueprint, {["x,y"] = resource name} per tile, for mining drills.
--- Returns {ok = bool, errors = {...}, warnings = {...}}, each problem {code, entity, position, message}.
function validate.run(bp, pack, opts)
  local entities = type(bp) == "table" and ((type(bp.blueprint) == "table" and bp.blueprint.entities) or bp.entities)
  if type(entities) ~= "table" then
    local e = {
      code = "not-a-blueprint",
      message = "this is not a blueprint: no blueprint.entities list",
      hint = 'a blueprint looks like {"blueprint": {"entities": [...]}}; problem files go to `plan` or `solve`',
    }
    return { ok = false, errors = { e }, warnings = {} }
  end
  local model, errors = blueprint.load(bp, pack)
  -- a layout needs ports to be checked against: where items come in, and what must come out
  local has = {}
  for _, ent in ipairs(model.entities) do
    has[ent.kind] = true
    if ent.name == blueprint.FLUID_OUTPUT_PORT then
      has.output_port = true -- M13: a fluid product's port
    end
  end
  if not has.output_port then
    errors[#errors + 1] = {
      code = "no-output-port",
      message = "the blueprint has no output port",
      hint = "mark the product with an output port",
    }
  end
  if not has.input_port and not has.drill and not has.fluid_port then
    errors[#errors + 1] = {
      code = "no-input-port",
      message = "the blueprint has no input ports (nor mining drills)",
      hint = "mark every ingredient with an input port",
    }
  end
  -- M13: the pipes: every machine's fluid connection its recipe uses gets that fluid (from a fluid
  -- input port, or a pumpjack), unused ones none, and no two fluids meet
  for _, p in ipairs(validate.fluids(entities, pack)) do
    errors[#errors + 1] = p
  end
  local grid, placement_errors = placement.check(model, opts)
  local flow_errors, warnings = flow.check(model, pack, grid, opts and opts.resources)
  for _, list in ipairs({ placement_errors, flow_errors }) do
    for _, p in ipairs(list) do
      errors[#errors + 1] = p
    end
  end
  table.sort(errors, by_entity)
  table.sort(warnings, by_entity)
  return { ok = #errors == 0, errors = errors, warnings = warnings }
end

--- M13: check a blueprint's pipes. Returns problems ({code, message, hint}).
function validate.fluids(entities, pack)
  local used, unused = craft_fluids.connections(entities, pack)
  local inputs, outputs, pipes = {}, {}, {}
  for _, e in ipairs(entities) do
    local fluid = e.tags and e.tags[blueprint.PORT_ITEM_TAG]
    if e.name == blueprint.FLUID_INPUT_PORT and fluid then
      inputs[#inputs + 1] = { fluid = fluid, position = e.position }
    elseif e.name == blueprint.FLUID_OUTPUT_PORT and fluid then
      outputs[#outputs + 1] = { fluid = fluid, position = e.position }
    end
    if e.name == blueprint.FLUID_INPUT_PORT or e.name == blueprint.FLUID_OUTPUT_PORT or pack.pipes[e.name] then
      pipes[#pipes + 1] = e
    end
    -- a pumpjack's outlet: a source of the fluid its wells give
    local d = pack.drills and pack.drills[e.name]
    for _, box in ipairs(d and d.fluid_boxes or {}) do
      if box.production == "output" then
        local given
        for _, res in pairs(pack.resources or {}) do
          for _, c in ipairs(d.categories) do
            if c == res.category and res.results[1] and res.results[1].type == "fluid" then
              given = res.results[1].name
            end
          end
        end
        local c = box.connections[1]
        local facing = e.direction or 0
        local at = c.positions[math.floor(facing / 4) + 1]
        if given then
          inputs[#inputs + 1] = {
            fluid = given,
            position = { x = math.floor(e.position.x + at.x) + 0.5, y = math.floor(e.position.y + at.y) + 0.5 },
            direction = (c.direction + facing) % 16,
            conn = true,
          }
        end
      end
    end
  end
  -- (a machine's outlet is a source of the fluid it makes; its inlets take theirs)
  for _, u in ipairs(used) do
    local list = u.made and inputs or outputs
    list[#list + 1] = u
  end
  if #outputs == 0 then
    return {}
  end
  local fp, errors = fluids.load({
    kind = "fluid",
    inputs = inputs,
    outputs = outputs,
    keep = unused,
    area = { { -1e9, -1e9 }, { 1e9, 1e9 } },
  }, pack)
  if not fp then
    return errors
  end
  return fluids.validate(pipes, fp, pack).errors
end

return validate
