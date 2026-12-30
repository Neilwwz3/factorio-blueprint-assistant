--- M3 (Phase 2): port-marker stripping.
---
--- The Interpose engine (engine/solve.lua) emits four markers that are NOT real Factorio
--- prototypes:
---   interpose-input-port / interpose-output-port
---   interpose-fluid-input-port / interpose-fluid-output-port
--- They are abstract "ports": the engine's own catalogue.lua (usable -> not name:find("^interpose%-"))
--- and score.lua (PORTS set) already treat them as non-buildable, and blueprint.load (engine/blueprint.lua)
--- gives them abstract kinds (input_port / output_port / fluid_port) used only by validate/flow.
---
--- Ghost placement (surface.create_entity{name="entity-ghost", inner_name=...}) and the blueprint
--- string (codec.encode(json.encode(bp))) only ever touch REAL prototypes. If a marker name reached
--- either, the game would look up a prototype named "interpose-*" that does not exist -> failure.
---
--- strip_port_markers rewrites every port marker in the solve result into a real Factorio entity
--- (a belt for item ports, a pipe / pipe-to-ground for fluid ports) and drops the interpose_item tag,
--- so that AFTER this call the result contains no "interpose-*" string anywhere.
---
--- Pure transform: it never touches `surface`, never imports game globals, never reads the live pack
--- (the real entity names are supplied by the caller via `opts.tiers`, see [需确认]TIER). Safe to run
--- on a copy; it mutates the passed table in place and also returns it for chaining.
---
--- See end-of-file for the minimal handler call order (solve -> [validate] -> strip -> encode/create).

local M = {}

--- Port marker names. KEPT IN SYNC WITH engine/blueprint.lua:7-11. Do not rename without updating
--- that source of truth; the engine emits exactly these four strings.
local INPUT_PORT          = "interpose-input-port"
local OUTPUT_PORT         = "interpose-output-port"
local FLUID_INPUT_PORT    = "interpose-fluid-input-port"
local FLUID_OUTPUT_PORT   = "interpose-fluid-output-port"

--- Fallback real-prototype names used only when the caller does not supply opts.tiers.
--- [需确认]TIER: a real handler MUST pass opts.tiers.belt (and optionally .pipe / .pipe_to_ground)
--- taken from the live pack (e.g. pack.belts[tier]) so the placed belt matches the player's tier.
--- Hardcoding "express-transport-belt" is explicitly forbidden by the contract (PoC-B lesson), so the
--- base "transport-belt"/"pipe" below are a last-resort default, not the intended value.
local DEFAULT = {
  belt           = "transport-belt",
  pipe           = "pipe",
  pipe_to_ground = "pipe-to-ground",
}

--- Locate the entity list inside a solve result, a bare blueprint table, or a plain wrapper.
--- Handles every shape the engine/handlers produce:
---   full result  : { blueprint = { blueprint = { entities = [...] } } }   (engine/solve.lua:1015)
---   layout.blueprint (composer): { blueprint = { entities = [...] } }
---   plain wrapper : { entities = [...] }
--- Returns the entity array, or nil if none is found.
local function entities_of(bp)
  if type(bp) ~= "table" then
    return nil
  end
  if bp.blueprint and type(bp.blueprint) == "table" then
    -- full result: result.blueprint = { blueprint = { entities = ... } }
    local inner = bp.blueprint.blueprint
    if inner and type(inner) == "table" and type(inner.entities) == "table" then
      return inner.entities
    end
    -- bare blueprint table: { blueprint = { entities = ... } }
    if type(bp.blueprint.entities) == "table" then
      return bp.blueprint.entities
    end
  end
  if type(bp.entities) == "table" then
    return bp.entities
  end
  return nil
end
M.entities_of = entities_of

--- Decide the real prototype name for a port marker.
--- `opts`:
---   tiers          : { belt=, pipe=, pipe_to_ground= } from the live pack (preferred)
---   fluid_entity   : "pipe" (default) or "pipe-to-ground" for fluid ports
--- Returns (real_name, needs_direction) or (nil, false) when the name is not a port marker.
local function real_name_for(name, opts)
  local tiers = opts and opts.tiers or {}
  local fluid = (opts and opts.fluid_entity) or tiers.pipe or DEFAULT.pipe
  local fluid_is_ptg = fluid == "pipe-to-ground" or fluid == (tiers.pipe_to_ground)
  if name == INPUT_PORT or name == OUTPUT_PORT then
    return (tiers.belt or DEFAULT.belt), true
  elseif name == FLUID_INPUT_PORT or name == FLUID_OUTPUT_PORT then
    if fluid_is_ptg then
      return (tiers.pipe_to_ground or DEFAULT.pipe_to_ground), true
    end
    return (tiers.pipe or DEFAULT.pipe), false -- a plain pipe connects on all four sides; 'direction' is ignored
  end
  return nil, false
end

--- strip_port_markers(solved, opts)
---   solved : the engine solve result (engine/solve.lua), a bare blueprint table, or {entities=...}.
---           Port markers live ONLY in solved.blueprint.blueprint.entities (the engine writes them
---           via port_entity -> base -> solve.finish), nowhere else in the result.
---   opts   : optional { tiers={belt,pipe,pipe_to_ground}, fluid_entity="pipe"|"pipe-to-ground" }.
--- Returns the (mutated) `solved` table.
---
--- For each port marker:
---   * name  -> a real prototype (belt for item ports; pipe / pipe-to-ground for fluid ports)
---   * tags  -> deleted entirely (the only tag present is interpose_item; belts/pipes carry no tags)
---   * position, entity_number, direction are preserved as-is.
---
--- Direction note ([需确认]DIR): the engine stores direction in its OWN encoding
--- (engine/model/direction.lua: NORTH=0, EAST=4, SOUTH=8, WEST=12 = 0/4/8/12), NOT Factorio's
--- 0/2/4/6. The port's `direction` is the FLOW direction (problem.lua: an input port's direction is
--- "where its items go", an output port's is "where it faces"), so a real belt keeps the same value:
--- the belt now points in the flow direction, exactly like every other belt in this blueprint. We do
--- NOT divide by two here -- every other entity in the result is also 0/4/8/12, so any engine->game
--- direction conversion must happen ONCE at the export boundary (codec.encode / create_entity), applied
--- uniformly to all entities, not inside this pure transform.
function M.strip_port_markers(solved, opts)
  local entities = entities_of(solved)
  if not entities then
    -- Nothing to strip (unexpected shape). Return unchanged rather than crashing the handler.
    return solved
  end
  for _, e in ipairs(entities) do
    if type(e) == "table" and type(e.name) == "string" then
      local real, needs_dir = real_name_for(e.name, opts)
      if real then
        e.name = real
        e.tags = nil -- drop interpose_item (and any other tag); real belts/pipes need none
        if not needs_dir then
          e.direction = nil -- plain pipe: direction is meaningless and the game ignores/rejects it ambiguously
        end
        -- when needs_dir is true we leave e.direction untouched (flow direction, engine encoding)
      end
    end
  end
  return solved
end

--- -----------------------------------------------------------------------------------------------
--- Minimal handler call order (the contract: validate BEFORE strip, strip BEFORE encode/create).
---
---   local engine  = require("engine")                 -- vendored Interpose engine
---   local geom    = require("llm.m3_geom")            -- this file
---   local codec   = require("engine.codec.blueprint_string")  -- or llm.blueprint_string (byte-identical)
---   local json    = require("llm.json")               -- dkjson
---   local pack    = live_pack.get()                  -- current game pack (defines belt tier, pipes, ...)
---
---   -- 1) solve (internally validates WITH the port markers present; engine/solve.lua:1032)
---   local solved = engine.solve.run(problem, pack)    -- solved.blueprint.blueprint.entities has interpose-* ports
---   if not solved then error(report) end
---
---   -- 2) OPTIONAL: re-validate the composed layout (composer-added cross-subfactory belts) WITH ports,
---   --    so flow.check can still see input_port/output_port/fluid_port. Must happen before strip.
---   -- local report = engine.validate.run(solved.blueprint, pack, {area=..., resources=...})
---
---   -- 3) STRIP: now, once, before anything reaches the game. No interpose-* name remains.
---   solved = geom.strip_port_markers(solved, {
---     tiers = { belt = pack.belts[chosen_tier], pipe = pack.pipes[...], pipe_to_ground = pack.pipes[...] },
---     fluid_entity = "pipe",   -- or "pipe-to-ground" if you prefer a directional fluid port
---   })
---
---   -- 4a) deliver as a blueprint string (codec eats a JSON TEXT string, not a table)
---   local bp_str = codec.encode(json.encode(solved.blueprint))
---
---   -- 4b) OR place ghosts one entity at a time (no interpose-* name ever reaches create_entity)
---   -- local ents = geom.entities_of(solved)   -- the entity array, whatever the wrapping shape
---   -- for _, e in ipairs(ents) do
---   --   surface.create_entity{ name="entity-ghost", inner_name=e.name,
---   --                          position=e.position, direction=e.direction or 0,
---   --                          force=player.force, raise_built=false }
---   -- end
---
--- Because step 3 runs before 4a/4b, neither the ghost placement nor the blueprint string can contain
--- an "interpose-*" name -> the mod needs NO data.lua defining the four port prototypes.
--- -----------------------------------------------------------------------------------------------

--- Convert engine direction encoding (0/4/8/12) to Factorio's (0/2/4/6) for every entity that carries
--- a `direction` field. engine/model/direction.lua uses NORTH=0, EAST=4, SOUTH=8, WEST=12 (cardinal
--- quarter-turns); Factorio uses 0/2/4/6 (half-turns between cardinal AND inter-cardinal, i.e. the same
--- 4 cardinals mapped down). The mapping is exactly `d / 2` with integer (floor) division.
---
--- CRITICAL (v1 决策 #2 / 顺序铁律): this must run ONCE at the export boundary — AFTER
--- strip_port_markers, and BEFORE codec.encode / create_entity — applied UNIFORMLY to ALL entities
--- (machines, belts, pipes, the stripped port->belt entities). It must NOT run inside the pure
--- strip transform, because every entity in the solve result is in the same 0/4/8/12 encoding and a
--- partial conversion would desync the layout. [需确认]DIR resolved: divide by two here, not in strip.
---
--- Mutates `solved` in place and returns it (for chaining). Uses math.floor (Lua 5.2 has no `//`).
function M.to_game_direction_all(solved)
  local entities = entities_of(solved)
  if not entities then
    return solved
  end
  for _, e in ipairs(entities) do
    if type(e) == "table" and type(e.direction) == "number" then
      e.direction = math.floor(e.direction / 2)
    end
  end
  return solved
end

return M
