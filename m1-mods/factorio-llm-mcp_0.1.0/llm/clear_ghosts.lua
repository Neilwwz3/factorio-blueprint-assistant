--- M3 (Phase 2) handler: clear_ghosts  -- the ONLY rollback channel (contract §3.13,
--- TC-RT-ROLL-01).  Registered in dispatch.ROUTES but deliberately NOT in SA_READ_OK:
--- it is a WRITE tool, so a Space-Age save must still get E_SURFACE_DISABLED.
---
--- Consumes the handle returned by build_ghosts:
---   ghostRefs = { kind = "handle", id = <ghost handle> }
--- m3_store keeps TWO parallel lists under that handle:
---   * unit_numbers (persistable, mirrored into `storage`)
---   * live LuaEntity refs (session-local, from build_ghosts' create_entity calls)
--- Only `entity-ghost` / `tile-ghost` are ever destroyed; real buildings are skipped.
---
--- IDEMPOTENCY (QA TC-RT-ROLL-01): already-destroyed ghosts (ref.valid == false),
--- unknown/absent handles and repeated calls are all SAFE (ok=true, no E_INTERNAL).
--- `cleared` is the TRUE number destroyed this call; `missing` counts refs that were
--- already gone.  `remaining > 0` (a genuine destroy failure) is a REAL rollback
--- break and is surfaced as E_INTERNAL per contract §3.13, never faked as success.
---
--- SAFETY: the area fallback of contract §3.13 (no ghostRefs -> clear the whole box)
--- is gated behind an explicit `allowAreaClear = true`. Without a handle and without
--- that opt-in, clear_ghosts is a safe no-op. QA's live script never passes `area`.
---
--- Returns (data, warnings, err) per the M3 tuple convention. Does NOT call util.env.

local json = require("llm.json")
local util = require("llm.util")
local store = require("llm.m3_store")

local GHOST_NAMES = { ["entity-ghost"] = true, ["tile-ghost"] = true }

--- Accept the shapes callers actually use: {kind="handle",id=N}, a bare number,
--- req.handle / req.ghostHandle, or req.undo.id. Returns nil when no handle was given.
local function resolve_handle(req)
  local gr = req.ghostRefs
  if type(gr) == "number" then return gr end
  if type(gr) == "table" then
    if type(gr.id) == "number" then return gr.id end
    if type(gr.handle) == "number" then return gr.handle end
  end
  if type(req.handle) == "number" then return req.handle end
  if type(req.ghostHandle) == "number" then return req.ghostHandle end
  if type(req.undo) == "table" and type(req.undo.id) == "number" then return req.undo.id end
  return nil
end

--- Resolve a unit_number back to a live entity. Tries, in order:
---   1. game.get_entity_by_unit_number (real Factorio 2.x / offline harness)
---   2. a ghost-only surface scan matching unit_number (fallback for older APIs)
--- Every engine call is pcall-wrapped: this is a rollback path, it must not throw.
local function lookup_by_unit_number(un, surface)
  if un == nil then return nil end
  if type(game.get_entity_by_unit_number) == "function" then
    local ok, e = pcall(function() return game.get_entity_by_unit_number(un) end)
    if ok and e then return e end
  end
  if surface then
    local ok, ents = util.call_object(surface, "find_entities_filtered",
      { name = { "entity-ghost", "tile-ghost" } })
    if ok and type(ents) == "table" then
      for _, e in ipairs(ents) do
        local oku, u = pcall(function() return e.unit_number end)
        if oku and u == un then return e end
      end
    end
  end
  return nil
end

--- Area fallback (contract §3.13: "ghostRefs 优先；无则按 area 清该区域全部 ghost").
--- DESTRUCTIVE ENTRY POINT: it removes EVERY entity-ghost in the box, including
--- ghosts placed by other sessions/calls. Requires an EXPLICIT opt-in
--- `allowAreaClear = true` (QA incident: the old diag_m3.py passed
--- {"ghostRefs":{}, "area":AREA_CLEAR} while the tool was still unregistered --
--- once registered that would have wiped the shared test save).
--- Only used when NO handle was supplied at all -- never when a handle is unknown,
--- so a stale handle can never wipe unrelated ghosts even with the opt-in set.
local function collect_area_entities(req)
  if req.allowAreaClear ~= true then return nil end
  local area = req.area
  if type(area) ~= "table" or type(area[1]) ~= "table" or type(area[2]) ~= "table" then
    return nil
  end
  local lt, rb = area[1], area[2]
  local bb = {
    left_top = { x = lt[1] or lt.x, y = lt[2] or lt.y },
    right_bottom = { x = rb[1] or rb.x, y = rb[2] or rb.y },
  }
  local sreq = { surface = req.surface or (type(req.ctx) == "table" and req.ctx.surface) or nil }
  local surface = util.resolve_surface(sreq, nil)
  if not surface then return nil end
  local ok, ents = util.call_object(surface, "find_entities_filtered", {
    area = bb,
    name = { "entity-ghost", "tile-ghost" },
    force = (type(req.force) == "string" and req.force) or "player",
  })
  if ok and type(ents) == "table" then return ents end
  return nil
end

--- Destroy ONE entity. Returns "cleared" | "missing" | "skipped" | "survivor".
local function try_destroy(ent)
  if ent == nil then return "missing" end
  local okv, valid = pcall(function() return ent.valid end)
  if okv and valid == false then return "missing" end  -- already gone -> idempotent
  local name = nil
  pcall(function() name = ent.name end)
  if name ~= nil and not GHOST_NAMES[name] then
    return "skipped"   -- real building: NEVER touched
  end
  local okd, res = util.call_object(ent, "destroy", nil)
  if not okd or res == false then return "survivor" end
  local okv2, still = pcall(function() return ent.valid end)
  if okv2 and still == true then return "survivor" end
  return "cleared"
end

local function handle(req, ctx)
  req = req or {}
  local hid = resolve_handle(req)
  local list = (hid ~= nil) and store.get_ghosts(hid) or nil
  local refs = (hid ~= nil) and store.get_ghost_refs(hid) or nil

  local cleared, missing, skipped = 0, 0, 0
  local survivors = json.array({})
  local warnings = nil

  local function account(ent, un)
    local r = try_destroy(ent)
    if r == "cleared" then
      cleared = cleared + 1
    elseif r == "skipped" then
      skipped = skipped + 1
    elseif r == "survivor" then
      survivors[#survivors + 1] = un
    else
      missing = missing + 1
    end
  end

  if list ~= nil then
    -- Handle-based rollback: exact set of ghosts created by ONE build_ghosts call.
    local surface = util.resolve_surface({
      surface = req.surface or (type(req.ctx) == "table" and req.ctx.surface) or nil,
    }, nil)
    for i = 1, #list do
      local un = list[i]
      local ent = (refs and refs[i]) or nil
      if ent == nil then ent = lookup_by_unit_number(un, surface) end
      account(ent, un)
    end
  elseif hid ~= nil then
    -- Unknown / expired handle: safe no-op, NEVER fall through to the area fallback.
    warnings = {
      { code = "W_CLEAR_GHOSTS_HANDLE_NOT_FOUND",
        message = "ghost handle " .. tostring(hid) .. " not found in m3_store; nothing to clear" },
    }
  else
    -- No handle supplied. The area fallback is DESTRUCTIVE (clears ALL ghosts in
    -- the box), so it is gated behind an explicit `allowAreaClear = true` opt-in.
    -- Without the opt-in this is a SAFE NO-OP + warning, not a mass deletion.
    if req.allowAreaClear ~= true then
      warnings = {
        { code = "W_AREA_CLEAR_REQUIRES_OPT_IN",
          message = "no ghostRefs handle supplied; area-wide ghost deletion requires allowAreaClear=true (nothing was destroyed)" },
      }
    else
      local ents = collect_area_entities(req)
      if ents then
        for _, e in ipairs(ents) do
          local un = nil
          pcall(function() un = e.unit_number end)
          account(e, un)
        end
      end
    end
  end

  local remaining = #survivors
  local data = json.object({
    cleared = cleared,       -- TRUE count destroyed by THIS call (team-lead / QA marker)
    missing = missing,       -- refs already gone / unresolvable (idempotency)
    skipped = skipped,       -- real buildings left untouched
    destroyed = cleared,     -- contract §3.13 / diag_m3.py TC-RT-ROLL-01
    remaining = remaining,   -- still-valid ghosts we could NOT destroy
    verified = (remaining == 0),
    survivors = survivors,
    handle = hid,
  })

  if remaining > 0 then
    -- Contract §3.13: a broken rollback must be explicit, never a fake success.
    -- util.env drops `data` on the error envelope, so the counts also go into warnings.
    local msg = "clear_ghosts: " .. tostring(remaining)
      .. " ghost(s) survived destroy (cleared=" .. tostring(cleared)
      .. ", missing=" .. tostring(missing) .. ", skipped=" .. tostring(skipped) .. ")"
    warnings = warnings or {}
    warnings[#warnings + 1] = { code = "W_CLEAR_GHOSTS_SURVIVORS", message = msg }
    return data, warnings, { code = "E_INTERNAL" }
  end

  return data, warnings, nil
end

return { handle = handle }
