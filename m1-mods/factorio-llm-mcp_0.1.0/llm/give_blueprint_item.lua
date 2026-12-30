--- M3 (Phase 2) handler: give_blueprint_item
---
--- Delivers a solved layout as a Factorio blueprint string. Ordering invariant:
---   take layout.blueprint (ports present) -> strip_port_markers -> to_game_direction_all
---     -> json.encode -> codec.encode (the codec eats a JSON TEXT string, not a table) -> blueprint string.
--- All transforms run on a COPY so the stored layout stays intact for later calls.
---
--- Q5 (task强制): if the encoded string is > 4096 bytes, write it to a script-output file and return
--- {file=path}; otherwise attempt player.cursor_stack.import_stack(str) (pcall-wrapped, degrades to just
--- returning the string on failure) and return {blueprint=str}.
---
--- HEADLESS: with no player-force player, skip import_stack entirely and return {blueprint=str}
--- (or the Q5 file). Must NOT refuse with E_NO_PLAYER: the M3 4-step chain has to run on a
--- max_players=0 server. With a player, the original import_stack behaviour is unchanged.
---
--- Q5 DIR FIX: verified LuaHelpers.write_file signature (Factorio 2.1/2.0 API docs):
---   helpers.write_file(filename, data, append?, for_player?)
---   - a directory path in filename auto-creates the folder structure in script-output;
---   - but the OLD code passed player.index as the 3rd arg => `append` = truthy => APPEND,
---     not for_player (and not overwrite). Fixed: append=false explicitly, for_player OMITTED
---     (passing for_player != 0 on the server runtime SKIPS the server-side write entirely).
---   - write a FLAT file in the already-existing script-output root first, so no subdir
---     needs to exist. If that fails, try the legacy subdir path. If both fail, return an
---     EXPLICIT E_FILE_WRITE_FAILED + W_Q5_FILE_WRITE_FAILED (never a silent E_PAYLOAD_TOO_LARGE).
---
--- Returns (data, warnings, err). Does NOT call util.env itself (v1 决策 #1).

local json = require("llm.json")
local util = require("llm.util")
local m3_geom = require("llm.m3_geom")
local store = require("llm.m3_store")
local codec = require("engine.codec.blueprint_string")  -- authoritative copy; byte-identical to llm.blueprint_string

local PAYLOAD_LIMIT = 4096   -- bytes; contract §1.8
local Q5_FLAT_NAME = "fllm_m3_"                     -- flat file in script-output root (no subdir needed)
local Q5_LEGACY_DIR = "factorio-llm-mcp/m3/"        -- second attempt; write_file auto-creates dirs

--- Shallow-of-tables deep copy (blueprint entities are plain tables with no metatables).
local function deepcopy(o)
  if type(o) ~= "table" then return o end
  local t = {}
  for k, v in pairs(o) do t[k] = deepcopy(v) end
  return t
end

--- djb2 hash -> 8-hex for a stable, collision-resistant output filename.
local function hash8(s)
  local h = 5381
  for i = 1, #s do
    h = (h * 33 + s:byte(i)) % 4294967296
  end
  return string.format("%08x", h)
end

--- Write the >4KB blueprint string into script-output. Flat path first (script-output/
--- already exists in factorio-data), legacy subdir second. Returns (path, nil) or
--- (nil, human-readable reason). No silent fallbacks.
local function write_q5_file(str)
  local h = hash8(str)
  local attempts = {
    Q5_FLAT_NAME .. h .. ".txt",
    Q5_LEGACY_DIR .. h .. ".txt",
  }
  local reasons = {}
  for _, fname in ipairs(attempts) do
    -- append=false explicitly; for_player deliberately omitted (server-side write).
    local okw, res = pcall(helpers.write_file, fname, str, false)
    if okw and res ~= false then
      return fname, nil
    end
    reasons[#reasons + 1] = fname .. " (" .. (okw and "write_file returned false" or tostring(res)) .. ")"
  end
  return nil, table.concat(reasons, "; ")
end

local function handle(req, ctx)
  req = req or {}
  local handle_id = req.handle
  if type(handle_id) ~= "number" then
    return nil, nil, { code = "E_VALIDATION" }
  end
  local layout = store.get_layout(handle_id)
  if not layout then
    return nil, nil, { code = "E_VALIDATION" }
  end

  -- Original resolution preserved: find_player(ctx) first; an explicit, resolvable
  -- req.player_index overrides it; an unresolvable index falls back to find_player.
  -- The difference vs v1: "no player" is now a HEADLESS MODE, not an error.
  local player, has_player = util.find_player(ctx)
  if type(req.player_index) == "number" then
    local okp, p = pcall(function() return game.get_player(req.player_index) end)
    if okp and p then player, has_player = p, true end
  end
  local headless = (has_player ~= true)

  -- strip + direction conversion on a copy (never mutate the stored layout).
  local bp = deepcopy(layout.blueprint)
  m3_geom.strip_port_markers(bp, {
    tiers = layout.meta and layout.meta.tiers,
    fluid_entity = layout.meta and layout.meta.fluid_entity,
  })
  m3_geom.to_game_direction_all(bp)

  local okj, str = pcall(function() return codec.encode(json.encode(bp)) end)
  if not okj or type(str) ~= "string" then
    return nil, nil, { code = "E_INTERNAL" }
  end

  local entityCount = #(m3_geom.entities_of(bp) or {})

  if #str > PAYLOAD_LIMIT then
    local fname, reason = write_q5_file(str)
    if not fname then
      -- Explicit failure, NOT a silent E_PAYLOAD_TOO_LARGE. util.env keeps warnings
      -- even on the error envelope, so the reason reaches the client/QA log.
      local warnings = {
        { code = "W_Q5_FILE_WRITE_FAILED",
          message = "blueprint string (" .. tostring(#str) .. " bytes) could not be written to script-output: "
                    .. tostring(reason) .. "; ensure script-output/ exists and is writable" },
      }
      return nil, warnings, { code = "E_FILE_WRITE_FAILED" }
    end
    return json.object({
      file = fname,
      bytes = #str,
      entityCount = entityCount,
      achievementWarning = true,
      headless = headless,
    }), nil, nil
  end

  -- <= 4KB.
  local warnings = nil
  if headless then
    -- HEADLESS: no cursor stack exists. Skip import_stack, return the string directly.
    warnings = {
      { code = "W_NO_PLAYER_HEADLESS",
        message = "no player-force player (headless); cursor_stack.import_stack skipped, blueprint string returned inline" },
    }
  else
    -- With a player: ORIGINAL import_stack behaviour, unchanged.
    local okimp = pcall(function()
      local stack = player.cursor_stack
      if stack and stack.valid then
        return stack.import_stack(str)
      end
      return false
    end)
    if not okimp then
      warnings = {
        { code = "W_IMPORT_FAILED", message = "blueprint string not imported into cursor; returning string for manual use" },
      }
    end
  end

  return json.object({
    blueprint = str,
    bytes = #str,
    entityCount = entityCount,
    achievementWarning = true,
    headless = headless,
  }), warnings, nil
end

return { handle = handle }
