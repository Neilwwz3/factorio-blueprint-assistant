--- M3 (Phase 2): in-memory handle repository for layouts and placed-ghost lists.
---
--- Layouts (the composed blueprint + metadata) live here keyed by an auto-increment integer handle.
--- The same handle is surfaced to the MCP client as {kind="handle", id=N} and later consumed by
--- validate_layout / build_ghosts / give_blueprint_item.
---
--- Optional cross-tick persistence: if Factorio's global `storage` is present (control.lua on_init),
--- we mirror each handle so a layout created in one tick survives to the next. The module-local table
--- is always authoritative for the current session; storage is a best-effort mirror. (Synchronous
--- engine.solve does not need this, but it keeps the door open for a future job-stepped solve.)
---
--- Every function returns a plain Lua value (the handle number, or the stored table). The actual
--- (data, warnings, err) tuple wrapping is done by the calling handler, per the M3 tuple convention.

local M = {}

M.layouts = {}   -- [handle] = layout
M.ghosts = {}    -- [handle] = { unit_number, ... }   (persistable, mirrored into storage)
M.ghost_refs = {} -- [handle] = { LuaEntity, ... }  (SESSION-LOCAL ONLY: live entity refs)
                  -- LuaEntity objects are never mirrored into `storage`: after a
                  -- save/load they must be re-resolved via unit_number anyway.
M._next_layout = 1
M._next_ghost = 1

--- Persist a layout; returns its auto-increment handle.
function M.save_layout(layout)
  local handle = M._next_layout
  M._next_layout = M._next_layout + 1
  M.layouts[handle] = layout
  if storage and type(storage) == "table" then
    storage.m3_layouts = storage.m3_layouts or {}
    storage.m3_layouts[tostring(handle)] = layout
  end
  return handle
end

--- Fetch a layout by handle (mirrors storage first, then module table).
function M.get_layout(handle)
  if storage and type(storage) == "table" and storage.m3_layouts then
    local s = storage.m3_layouts[tostring(handle)]
    if s ~= nil then return s end
  end
  return M.layouts[handle]
end

--- Persist a list of ghost unit_numbers for later clear_ghosts rollback.
--- `refs` (optional) is the parallel list of LIVE LuaEntity refs created by
--- build_ghosts; kept in the module-local (non-persisted) table only.
--- Returns its auto-increment handle.
function M.save_ghosts(list, refs)
  local handle = M._next_ghost
  M._next_ghost = M._next_ghost + 1
  M.ghosts[handle] = list
  M.ghost_refs[handle] = refs or {}
  if storage and type(storage) == "table" then
    storage.m3_ghosts = storage.m3_ghosts or {}
    storage.m3_ghosts[tostring(handle)] = list
  end
  return handle
end

--- Fetch a ghost unit_number list by handle.
function M.get_ghosts(handle)
  if storage and type(storage) == "table" and storage.m3_ghosts then
    local s = storage.m3_ghosts[tostring(handle)]
    if s ~= nil then return s end
  end
  return M.ghosts[handle]
end

--- Fetch the live LuaEntity refs by handle (nil when none were saved, e.g. after
--- a save/load where only the unit_numbers survived).
function M.get_ghost_refs(handle)
  return M.ghost_refs[handle]
end

return M
