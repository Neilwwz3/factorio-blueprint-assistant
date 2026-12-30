-- llm/util.lua : shared helpers for the factorio_llm_mcp dispatch handlers.
-- All functions here run at runtime (inside the RCON/event context), so game.* / script.*
-- are available. No require() of engine modules happens here -- only the vendored json + codec.
local json = require("llm.json")
local codec = require("llm.blueprint_string")

local M = {}

-- ---- player selection (V1: force "player") ----
-- Headless servers (config/server-settings.json: max_players=0) legitimately have
-- NO player-force player in game.players.  find_player must NOT make that an error:
-- it keeps returning (player_or_nil, has_player) so callers can *deterministically*
-- choose their headless path instead of emitting E_NO_PLAYER.
--   return #1: the player (unchanged semantics; nil when there is none)
--   return #2: explicit marker -- false means "no player / headless", true means found.
-- Existing callers that only consume return #1 are unaffected (extra value discarded).
function M.find_player(ctx)
  local force = (ctx and ctx.force) or "player"
  for _, p in pairs(game.players) do
    if p and p.valid and p.force and p.force.name == force then
      return p, true
    end
  end
  return nil, false
end

--- Boolean predicate for the headless branch. Never raises, never logs.
function M.has_player(ctx)
  local _, found = M.find_player(ctx)
  return found == true
end

--- Call a Factorio LuaObject method whose only argument is a table (or nil).
--- Factorio 2.x binds LuaObject methods as DOT-callable closures: the official
--- API examples use `surface.create_entity{...}`, `surface.find_entities_filtered{...}`,
--- `entity.destroy()` -- never `:`. PoC-B in-game evidence confirms
--- `pcall(surface.create_entity, params)` (dot, no self) placed 251/251 ghosts.
--- Generic Lua mocks in the offline harness use the COLON (self) convention.
--- Try dot first, fall back to colon; both pcall-wrapped so neither can crash a
--- handler. Returns (ok, result). `ok=false` means both conventions failed.
function M.call_object(obj, method, arg)
  if obj == nil or method == nil then return false, nil end
  local okf, f = pcall(function() return obj[method] end)
  if not okf or type(f) ~= "function" then return false, nil end
  local ok1, r1 = pcall(f, arg)
  if ok1 then return true, r1 end
  local ok2, r2 = pcall(f, obj, arg)
  if ok2 then return true, r2 end
  return false, r1
end

--- Resolve the surface a write tool should act on.
--- With a player: EXACTLY the old behaviour (req.surface name -> player.surface).
--- Without a player (headless): req.surface (name or index) -> game.get_surface(1)
---   -> game.surfaces[1] -> first surface in game.surfaces. Never throws; nil means
---   "no usable surface" and the caller should emit E_VALIDATION.
function M.resolve_surface(req, player)
  req = req or {}
  if player then
    local ok, s = pcall(function()
      return game.get_surface(req.surface or player.surface.name)
    end)
    if ok and s then return s end
    return player.surface
  end
  local candidates = {}
  if req.surface ~= nil then candidates[#candidates + 1] = req.surface end
  candidates[#candidates + 1] = 1
  for _, v in ipairs(candidates) do
    local ok, s = pcall(function() return game.get_surface(v) end)
    if ok and s then return s end
  end
  local oks, surfaces = pcall(function() return game.surfaces end)
  if oks and type(surfaces) == "table" then
    if surfaces[1] then return surfaces[1] end
    for _, s in pairs(surfaces) do
      if s then return s end
    end
  end
  return nil
end

-- ---- mod context (R-35: declare the save-native mod set on every read/analysis response) ----
function M.mod_context()
  local mods = json.object({})
  for name, ver in pairs(script.active_mods) do
    mods[name] = ver
  end
  return json.object({
    base = script.active_mods["base"] or helpers.game_version,
    mods = mods,
    quality = (script.active_mods["quality"] ~= nil),
    spaceAge = (script.active_mods["space-age"] ~= nil),
    source = "script.active_mods",
  })
end

-- ---- unified response envelope (contract §1.2) ----
-- err: nil for success, or { code = "E_..." } on failure. mod-side only emits error.code;
-- the bridge layer augments retryable/hint/detail.
function M.env(tool, requestId, ctx, data, warnings, err)
  local r = json.object({ ok = (err == nil), tool = tool, requestId = requestId })
  if err then
    r.error = json.object({ code = err.code })
  else
    if ctx then r.ctx = ctx end
    r.modContext = M.mod_context()
    r.data = data
  end
  if warnings and #warnings > 0 then
    r.warnings = warnings
  end
  return json.encode(r)
end

-- ---- blueprint string analysis: decode to count entities / detect parameters ----
-- Returns { entityCount, tileCount, hasParameters, json_text } or nil, err.
function M.analyze_blueprint(bp_string)
  if type(bp_string) ~= "string" or #bp_string == 0 then
    return nil, "empty blueprint string"
  end
  local json_text, err = codec.decode(bp_string)
  if not json_text then
    return nil, "decode failed: " .. tostring(err)
  end
  local ok, tbl = pcall(json.decode, json_text)
  if not ok then return nil, "json decode failed" end
  local bp = tbl.blueprint or tbl["blueprint_book"] or tbl["blueprint-book"]
  local entities, tiles = {}, {}
  if bp then
    entities = bp.entities or {}
    tiles = bp.tiles or {}
  end
  local hasParams = (json_text:find("parameter") ~= nil)
  return { entityCount = #entities, tileCount = #tiles, hasParameters = hasParams, json_text = json_text }, nil
end

-- ---- payload reference (contract §1.8): inline <=4KB, else file in script-output ----
function M.make_payload(bp_string, id)
  local bytes = #bp_string
  if bytes <= 4096 then
    return json.object({ kind = "inline", value = bp_string, bytes = bytes })
  end
  -- write a flat file into the instance script-output (no subdir => no dir-creation risk)
  local fname = "fllm_" .. tostring(id):gsub("[^%w]", "_") .. ".bp"
  local okw, _ = pcall(helpers.write_file, fname, bp_string)
  if not okw then
    -- fall back to inline (bridge will flag the oversized inline)
    return json.object({ kind = "inline", value = bp_string, bytes = bytes, note = "file-write-failed" })
  end
  return json.object({ kind = "file", path = fname, bytes = bytes })
end

-- ---- duplicate detection (heuristic; precise cross-channel reconciliation is open question Q6) ----
function M.mark_duplicate(out, entry)
  local sig = (entry.label or "") .. "|" .. tostring(entry.entityCount) .. "|" .. entry.type
  local prev = out.sigs[sig]
  if prev then
    entry.duplicateOf = prev
  else
    out.sigs[sig] = entry.id
  end
end

-- ---- library id resolution: id = "lib:<pos1>:<pos2>..." (1-based positions) ----
function M.walk_library(player, positions)
  local cur = player.blueprints
  local record = nil
  for k, pos in ipairs(positions) do
    if not cur then return nil end
    record = cur[pos]
    if not record or not record.valid then return nil end
    if k < #positions then
      if record.type ~= "blueprint-book" then return nil end
      cur = record.contents
    end
  end
  return record
end

return M
