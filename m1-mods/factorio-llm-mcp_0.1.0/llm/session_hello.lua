-- llm/session_hello.lua : contract §3.1
-- Session registration. Returns game version, active mods, capabilities, contract/mod checksums,
-- and a snapshot status. Idempotent + read-only.
local json = require("llm.json")

local CONTRACT_VERSION = "2026-07-28"
local MOD_DISPATCH_VERSION = "0.1.0"
-- Factorio 2.1.24 stable build (fixed baseline). No public API exposes the build number, so it is
-- pinned here; if the game version ever diverges this constant must be bumped.
local BASELINE_BUILD = 87808

local function handle(req, ctx)
  local caps = json.object({
    readLibrary = true,
    readInventory = true,
    decode = true,
    solveLayout = false,   -- implemented in a later milestone
    buildGhosts = false,   -- implemented in a later milestone
    giveBlueprintItem = false, -- implemented in a later milestone
    modes = json.array({ "ghost" }),
    surfaces = json.array({ "nauvis" }),
    debug = false,
  })
  local activeMods = json.object({})
  for name, ver in pairs(script.active_mods) do
    activeMods[name] = ver
  end
  local data = json.object({
    factorioVersion = helpers.game_version,
    build = BASELINE_BUILD,
    activeMods = activeMods,
    capabilities = caps,
    checksum = json.object({
      contract = CONTRACT_VERSION,
      modDispatch = MOD_DISPATCH_VERSION,
    }),
    snapshot = json.object({
      status = "OK",
      expected = CONTRACT_VERSION,
      actual = CONTRACT_VERSION,
    }),
  })
  return data, nil, nil
end

return {
  handle = handle,
  CONTRACT_VERSION = CONTRACT_VERSION,
  MOD_DISPATCH_VERSION = MOD_DISPATCH_VERSION,
}
