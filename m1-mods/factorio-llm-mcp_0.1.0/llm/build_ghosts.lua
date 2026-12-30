--- M3 (Phase 2) handler: build_ghosts
---
--- Materialises a solved layout as entity ghosts on a surface. Per the ordering invariant:
---   take layout.blueprint (ports STILL present) -> strip_port_markers (ports -> real belt/pipe)
---     -> to_game_direction_all (engine 0/4/8/12 -> Factorio 0/2/4/6) -> create ghosts.
--- All three mutate a COPY of the stored blueprint so a repeated call / a later give_blueprint_item on the
--- same handle does not double-strip or double-divide directions.
---
--- v1 only supports mode "ghost"; "build" is refused with E_MODE_DISABLED. Voided byproducts become
--- infinity-chest ghosts (dump mode) placed just below the composed footprint. Ghost unit_numbers AND
--- live LuaEntity refs are stored under one handle for later clear_ghosts rollback.
---
--- HEADLESS: when game.players has no player-force player (max_players=0), do NOT return
--- E_NO_PLAYER -- place on req.surface / surface #1 under force "player" and flag headless=true.
--- With a player, the original surface/force selection is unchanged.
---
--- Returns (data, warnings, err). Does NOT call util.env itself (v1 决策 #1).

local json = require("llm.json")
local util = require("llm.util")
local m3_geom = require("llm.m3_geom")
local store = require("llm.m3_store")

local GAP_BELOW = 4   -- tiles below the composed footprint where voided-byproduct infinity chests go

--- Shallow-of-tables deep copy (blueprint entities are plain tables with no metatables).
local function deepcopy(o)
  if type(o) ~= "table" then return o end
  local t = {}
  for k, v in pairs(o) do t[k] = deepcopy(v) end
  return t
end

--- Place a single entity ghost. create_entity is wrapped in pcall so a bad prototype/recipe never crashes
--- the whole batch; returns the created entity (for unit_number) or nil.
local function place_ghost(surface, e, force, base)
  local pos = { x = (e.position.x or 0) + base.x, y = (e.position.y or 0) + base.y }
  local spec = {
    name = "entity-ghost",
    inner_name = e.name,
    position = pos,
    direction = e.direction or 0,
    force = force,
    raise_built = false,
  }
  -- DOT-first (Factorio 2.x LuaObject convention); colon fallback for offline mocks.
  local ok, g = util.call_object(surface, "create_entity", spec)
  if ok and g then
    -- [需确认]RECIPE: passing recipe= to create_entity is the clean path; set after creation if needed.
    if type(e.recipe) == "string" then
      pcall(function() g.recipe = e.recipe end)
    end
    return g
  end
  return nil, pos
end

--- Place infinity-chest ghosts for voided byproducts, below the composed footprint.
--- Returns (unit_number_list, entity_ref_list); both are needed by clear_ghosts.
local function place_sinks(surface, force, base, sinks, bbox)
  local placed, refs = {}, {}
  local y = bbox[4] + GAP_BELOW
  for i = 1, #sinks do
    local pos = { x = base.x + 2 + i * 3, y = base.y + y }
    local spec = {
      name = "entity-ghost",
      inner_name = "infinity-chest",
      position = pos,
      force = force,
      raise_built = false,
    }
    local ok, g = util.call_object(surface, "create_entity", spec)
    if ok and g then
      pcall(function()
        g.infinity_settings = { remove_unfiltered = true, filters = {} }
      end)
      -- 0 is an explicit "no unit_number" sentinel: keeps placed[] and refs[]
      -- index-aligned so clear_ghosts can always use the live ref directly.
      placed[#placed + 1] = g.unit_number or 0
      refs[#refs + 1] = g
    end
  end
  return placed, refs
end

local function handle(req, ctx)
  req = req or {}
  local handle_id = req.handle
  if type(handle_id) ~= "number" then
    return nil, nil, { code = "E_VALIDATION" }
  end
  -- v1: only "ghost" mode is supported.
  if req.mode == "build" then
    return nil, nil, { code = "E_MODE_DISABLED" }
  end

  local layout = store.get_layout(handle_id)
  if not layout then
    return nil, nil, { code = "E_VALIDATION" }
  end

  -- HEADLESS DEGRADATION (M3 QA precondition): a max_players=0 headless server
  -- has no player-force player.  Reads/writes must NOT be refused with E_NO_PLAYER;
  -- instead place on req.surface (or surface #1) under force "player".
  -- With a player present, util.resolve_surface/force reproduce the ORIGINAL
  -- behaviour exactly (no changed fields, no changed ordering).
  local player, has_player = util.find_player(ctx)
  local headless = (has_player ~= true)
  local surface = util.resolve_surface(req, has_player and player or nil)
  if not surface then
    return nil, nil, { code = "E_VALIDATION" }
  end
  local force
  if has_player then
    force = (type(req.force) == "string" and req.force) or player.force
  else
    force = (type(req.force) == "string" and req.force) or "player"
  end
  local base = req.position or { x = 0, y = 0 }

  -- strip + direction conversion on a copy (never mutate the stored layout).
  local bp = deepcopy(layout.blueprint)
  m3_geom.strip_port_markers(bp, {
    tiers = layout.meta and layout.meta.tiers,
    fluid_entity = layout.meta and layout.meta.fluid_entity,
  })
  m3_geom.to_game_direction_all(bp)

  local entities = m3_geom.entities_of(bp)
  if type(entities) ~= "table" then
    return nil, nil, { code = "E_INTERNAL" }
  end

  -- `ghost_entities` holds the REAL LuaEntity refs (not just unit_numbers) so
  -- clear_ghosts can destroy exactly the ghosts this call created.
  local placed, failed, ghosts, ghost_entities = 0, {}, {}, {}
  local minx, miny, maxx, maxy = math.huge, math.huge, -math.huge, -math.huge
  for i = 1, #entities do
    local e = entities[i]
    local g, pos = place_ghost(surface, e, force, base)
    if g then
      placed = placed + 1
      ghost_entities[#ghost_entities + 1] = g
      ghosts[#ghosts + 1] = g.unit_number or 0   -- keeps ghosts[]/ghost_entities[] aligned
    else
      failed[#failed + 1] = {
        position = pos,
        entity = e.name,
        occupant = nil,
      }
    end
    local p = e.position
    local x = (p and type(p.x) == "number") and p.x or 0
    local y = (p and type(p.y) == "number") and p.y or 0
    if x < minx then minx = x end
    if y < miny then miny = y end
    if x > maxx then maxx = x end
    if y > maxy then maxy = y end
  end

  -- sinks below the footprint
  local sink_ghosts, sink_entities = {}, {}
  if type(layout.sinks) == "table" and #layout.sinks > 0 then
    if minx ~= math.huge then
      sink_ghosts, sink_entities = place_sinks(surface, force, base, layout.sinks, { minx, miny, maxx, maxy })
      for i = 1, #sink_ghosts do
        placed = placed + 1
        ghosts[#ghosts + 1] = sink_ghosts[i]
      end
      for i = 1, #sink_entities do
        ghost_entities[#ghost_entities + 1] = sink_entities[i]
      end
    end
  end

  -- unit_numbers (persistable) + live entity refs (session-local) under one handle.
  local gid = store.save_ghosts(ghosts, ghost_entities)

  return json.object({
    ghosts = placed,
    handle = handle_id,
    ghostRefs = json.object({ kind = "handle", id = gid }),
    failed = failed,
    -- LEGACY FIELD, INTENTIONALLY PRESERVED (team-lead ruling + QA correction):
    -- `supported=false` stays false ON PURPOSE so diag_m3.py's existing `undo`
    -- structure assertion (TC-CHAIN4) is not broken. It does NOT mean "rollback
    -- is unimplemented" and is NOT a dangling promise: the real rollback
    -- capability is provided by the registered `clear_ghosts` tool named below.
    -- (Background: Factorio's native script-triggerable undo is unavailable --
    --  LuaPlayer.undo_redo_stack is read-only, contract §1.9.2 / §3.12.)
    -- DO NOT flip `supported` to true: that FAILS TC-CHAIN4.
    undo = json.object({ supported = false, rollback = "clear_ghosts" }),
    achievementWarning = true,
    headless = headless,   -- true on a max_players=0 server; acceptance scripts key off this
  }), nil, nil
end

return { handle = handle }
