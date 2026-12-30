-- llm/dispatch.lua : request router for the factorio_llm_mcp remote interface.
-- Parses the request JSON, routes to the right handler, wraps the result in the unified envelope.
-- Every handler is wrapped in pcall so a Lua error becomes E_INTERNAL instead of crashing the RCON
-- command (contract §1.3: no silent failures).
local json = require("llm.json")
local util = require("llm.util")
local session_hello = require("llm.session_hello")
local read_library = require("llm.read_library")
local read_item = require("llm.read_item")
local list_prototypes = require("llm.list_prototypes") -- contract §3.8 (R-18 name validation)
local derive_supply_chain = require("llm.derive_supply_chain") -- M2 blueprint assistant (read-only analysis)
local solve_layout = require("llm.solve_layout")           -- M3 Phase 2
local validate_layout = require("llm.validate_layout")     -- M3 Phase 2
local build_ghosts = require("llm.build_ghosts")           -- M3 Phase 2
local give_blueprint_item = require("llm.give_blueprint_item") -- M3 Phase 2
local clear_ghosts = require("llm.clear_ghosts")           -- M3 Phase 2: rollback (TC-RT-ROLL-01)

local ROUTES = {
  session_hello = session_hello.handle,
  read_blueprint_library = read_library.handle_library,
  read_blueprint_item = read_item.handle_item,
  list_prototypes = list_prototypes.handle,
  derive_supply_chain = derive_supply_chain.handle, -- M2 blueprint assistant (read-only analysis)
  solve_layout = solve_layout.handle,               -- M3: chain -> composed layout handle
  validate_layout = validate_layout.handle,         -- M3: Q6 + engine.validate on a layout
  build_ghosts = build_ghosts.handle,              -- M3: layout -> entity ghosts (v1: ghost only)
  give_blueprint_item = give_blueprint_item.handle, -- M3: layout -> blueprint string (Q5)
  clear_ghosts = clear_ghosts.handle,              -- M3: WRITE rollback tool (NOT in SA_READ_OK)
}

local function run(req_json)
  local requestId = "req-unknown"
  local ok, req = pcall(json.decode, req_json)
  if not ok or type(req) ~= "table" then
    return util.env("<unknown>", requestId, nil, nil, nil, { code = "E_VALIDATION" })
  end
  requestId = req.requestId or ("req-" .. tostring(math.random(100000, 999999)))
  local tool = req.tool
  local ctx = req.ctx
  local route = ROUTES[tool]
  if not route then
    return util.env(tool or "<unknown>", requestId, ctx, nil, nil, { code = "E_VALIDATION" })
  end

  -- V1 surface gate (contract §1.9.6):
  --   * session_hello + read_* tools are ALLOWED on a Space-Age save. Reads are
  --     read-only and must stay fully faithful (§1.5), so they are not bounded by
  --     the V1 construction scope. Read tools emit W_SPACE_AGE_ACTIVE so the
  --     client knows derived/write semantics are not guaranteed on SA.
  --   * Any OTHER tool (derived / write) is refused with E_SURFACE_DISABLED
  --     because V1 only supports base-game *construction* behavior.
  local SA_READ_OK = {
    session_hello = true,
    read_blueprint_library = true,
    read_blueprint_item = true,
    list_prototypes = true, -- §3.8 read-only analysis: SA prototypes must stay queryable
    derive_supply_chain = true, -- M2 read-only analysis: queries prototypes, never writes/constructs
  }
  -- NOTE: clear_ghosts is a WRITE (destroy) tool and is intentionally ABSENT from
  -- SA_READ_OK -> on a Space-Age save it is refused with E_SURFACE_DISABLED.
  if script.active_mods["space-age"] and not SA_READ_OK[tool] then
    return util.env(tool, requestId, ctx, nil, nil, { code = "E_SURFACE_DISABLED" })
  end
  -- warning only for the read tools (session_hello already surfaces spaceAge via modContext).
  -- list_prototypes is included: under SA it returns the SA prototype set, which must not be
  -- fed into V1 base-only construction. Same code/message as the other read tools.
  local sa_warn = nil
  if script.active_mods["space-age"]
     and (tool == "read_blueprint_library" or tool == "read_blueprint_item" or tool == "list_prototypes" or tool == "derive_supply_chain") then
    sa_warn = { code = "W_SPACE_AGE_ACTIVE",
                message = "Space Age is active; read tools are allowed in V1 but derived/write tools are disabled (E_SURFACE_DISABLED)." }
  end

  local ok2, data, warnings, err = pcall(route, req, ctx)
  if not ok2 then
    log("[factorio_llm_mcp] handler error for " .. tostring(tool) .. ": " .. tostring(data))
    return util.env(tool, requestId, ctx, nil, nil, { code = "E_INTERNAL" })
  end
  if sa_warn then
    warnings = warnings or {}
    warnings[#warnings + 1] = sa_warn
  end
  return util.env(tool, requestId, ctx, data, warnings, err)
end

return { run = run }
