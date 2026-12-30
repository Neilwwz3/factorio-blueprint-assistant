#!/usr/bin/env lua
-- Offline mock harness for the M1 mod: verifies dispatch routing, session_hello, and the dual-channel
-- read logic WITHOUT Factorio. Mocks game/script/remote/helpers/defines and a fake player whose
-- library + inventory contain real (codec-encoded) blueprint strings so the decode/entityCount paths
-- run for real. Run: tools/lua524/lua52.exe poc0-interop/m1-test/mock_run.lua
local moddir = "mods/factorio-llm-mcp_0.1.0"
package.path = moddir .. "/?.lua;" .. package.path

_G.log = function() end
_G.defines = { inventory = { character_main = 1, character_trash = 2, item_main = 3 } }

local json = require("llm.json")
local codec = require("llm.blueprint_string")

local files_written = {}
_G.helpers = { write_file = function(name, data) files_written[name] = data; return true end, game_version = "2.1.24" }

local function bp_string(entities, label)
  label = label or "x"
  local bp = { blueprint = { entities = entities, label = label, version = "2.0.60-0", icons = {} } }
  return codec.encode(json.encode(bp))
end
local function book_string(children)
  local bps = {}
  for i, c in ipairs(children) do
    bps[i] = { index = i - 1, blueprint = c }
  end
  return codec.encode(json.encode({ blueprint_book = { label = "InvBook", blueprints = bps, version = "2.0.60-0" } }))
end

-- big blueprint to force the file payload path (>4KB)
local big_entities = {}
for i = 1, 400 do big_entities[i] = { entity_number = i, name = "transport-belt", position = { x = i, y = 0 } } end
local s_big = bp_string(big_entities, "Big")

local s1 = bp_string({ { entity_number = 1 }, { entity_number = 2 } }, "A")   -- 2 entities
local s2 = bp_string({ { entity_number = 1 } }, "B1")                          -- 1 entity
local s3 = bp_string({ { entity_number = 1 }, { entity_number = 2 } }, "IB1")  -- 2 entities (inv)
local s4 = bp_string({ { entity_number = 1 } }, "IB2")                          -- 1 entity (inv)

local raw_recs = {
  { type = "blueprint", label = "A", index = 1, ec = 2, string = s1 },
  { type = "blueprint-book", label = "BookB", index = 2, ec = 0,
    string = book_string({
      { entities = { { entity_number = 1 } }, label = "B1", version = "2.0.60-0", icons = {} },
      { entities = { { entity_number = 1 } }, label = "B1", version = "2.0.60-0", icons = {} }, -- duplicate label+count
    }),
    children = {
      { type = "blueprint", label = "B1", index = 1, ec = 1, string = s2 },
      { type = "blueprint", label = "B1", index = 2, ec = 1, string = s2 },
    } },
  { type = "upgrade-planner", label = "C", index = 3, ec = 0, string = "" },
  { type = "blueprint", label = "BigBp", index = 4, ec = 400, string = s_big },
}
local function wrap(r)
  local rec = {
    type = r.type, label = r.label, valid = true, index = r.index,
    contents = {}, contents_size = 0,
    get_blueprint_entity_count = function() return r.ec or 0 end,
    export_record = function() return r.string end,
  }
  if r.children then
    for i, c in ipairs(r.children) do rec.contents[i] = wrap(c) end
    rec.contents_size = #r.children
  end
  return rec
end
local lib = {}
for i, r in ipairs(raw_recs) do lib[i] = wrap(r) end

local inv = {
  [1] = { valid_for_read = true, is_blueprint = true, is_blueprint_book = false, export_stack = function() return s1 end },
  [2] = { valid_for_read = true, is_blueprint = false, is_blueprint_book = true,
          export_stack = function() return book_string({
            { entities = { { entity_number = 1 }, { entity_number = 2 } }, label = "IB1", version = "2.0.60-0", icons = {} },
            { entities = { { entity_number = 1 } }, label = "IB2", version = "2.0.60-0", icons = {} },
          }) end },
}

local mockPlayer = {
  name = "mock", valid = true, force = { name = "player" },
  blueprints = lib,
  get_inventory = function(kind) return kind == 1 and inv or nil end,
  cursor_stack = { valid_for_read = false },
}

_G.game = { version = "2.1.24", tick = 100, players = { mockPlayer } }
_G.script = { active_mods = { base = "2.1.24" }, on_init = function() end, test_arg = nil }
_G.remote = { interfaces = {}, add_interface = function(name, t) _G.remote.interfaces[name] = t end }

require("control") -- registers factorio_llm_mcp.dispatch at parse time

local disp = _G.remote.interfaces["factorio_llm_mcp"].dispatch
if not disp then error("interface not registered") end

local function mkreq(tool, params)
  local req = { tool = tool, requestId = "req-1", ctx = { surface = "nauvis", force = "player", qualityProfile = "none" } }
  if params then for k, v in pairs(params) do req[k] = v end end
  return json.encode(req)
end
local function call(tool, params)
  local res_json = disp(mkreq(tool, params))
  return json.decode(res_json)
end

local failures = {}
local function check(name, cond, detail)
  if cond then print("  PASS  " .. name) else
    failures[#failures + 1] = name; print("  FAIL  " .. name .. (detail and (" -- " .. detail) or "")) end
end

print("== session_hello ==")
local h = call("session_hello")
check("ok", h.ok == true)
check("factorioVersion", h.data and h.data.factorioVersion == "2.1.24")
check("build int", h.data and type(h.data.build) == "number" and h.data.build == 87808)
check("readLibrary cap", h.data and h.data.capabilities and h.data.capabilities.readLibrary == true)
check("modes has ghost", h.data and h.data.capabilities.modes[1] == "ghost")
check("contract checksum", h.data and h.data.checksum and h.data.checksum.contract == "2026-07-28")
check("snapshot OK", h.data and h.data.snapshot and h.data.snapshot.status == "OK")
check("modContext present", h.modContext and h.modContext.base == "2.1.24")

print("== read_blueprint_library (no content) ==")
local lib0 = call("read_blueprint_library", { include = { library = true, inventory = true, cursor = true } })
check("ok", lib0.ok == true)
check("library count = 6", lib0.data and lib0.data.counts.library == 6, tostring(lib0.data and lib0.data.counts.library))
check("inventoryLeaves = 3", lib0.data and lib0.data.counts.inventoryLeaves == 3, tostring(lib0.data and lib0.data.counts.inventoryLeaves))
check("byType blueprint = 4", lib0.data and lib0.data.counts.byType.blueprint == 4, tostring(lib0.data and lib0.data.counts.byType.blueprint))
check("byType planner = 1", lib0.data and lib0.data.counts.byType["upgrade-planner"] == 1)
check("records array non-empty", lib0.data and #lib0.data.records > 0)

print("== duplicate detection ==")
local dup = false
for _, e in ipairs(lib0.data.records) do if e.duplicateOf then dup = true end end
check("some duplicateOf set", dup)

print("== read_blueprint_library (includeContent, inline + file) ==")
files_written = {}
local lib1 = call("read_blueprint_library", { include = { library = true, inventory = true, cursor = false }, includeContent = true })
local saw_inline, saw_file = false, false
for _, e in ipairs(lib1.data.records) do
  if e.payloadRef then
    if e.payloadRef.kind == "inline" then saw_inline = true end
    if e.payloadRef.kind == "file" then saw_file = true end
  end
end
check("saw inline payload", saw_inline)
check("saw file payload (>4KB BigBp)", saw_file)
check("file written to script-output", next(files_written) ~= nil)

print("== read_blueprint_item (library-id) ==")
local itA = call("read_blueprint_item", { ref = { kind = "library-id", id = "lib:1" } })
check("ok", itA.ok == true)
check("item label A", itA.data and itA.data.item.label == "A")
check("item entityCount 2", itA.data and itA.data.item.entityCount == 2)
local itBook = call("read_blueprint_item", { ref = { kind = "library-id", id = "lib:2" } })
check("book type", itBook.data and itBook.data.item.type == "blueprint-book")
check("book leaves = 2", itBook.data and #itBook.data.leaves == 2, tostring(itBook.data and #itBook.data.leaves))

print("== read_blueprint_item (inventory-slot) ==")
local itInv = call("read_blueprint_item", { ref = { kind = "inventory-slot", inventory = "character_main", slot = 1 } })
check("inv slot ok", itInv.ok == true)
check("inv item entityCount 2", itInv.data and itInv.data.item.entityCount == 2)
local itInvBook = call("read_blueprint_item", { ref = { kind = "inventory-slot", inventory = "character_main", slot = 2 } })
check("inv book leaves = 2", itInvBook.data and #itInvBook.data.leaves == 2, tostring(itInvBook.data and #itInvBook.data.leaves))

print("== error paths ==")
local nf = call("read_blueprint_item", { ref = { kind = "library-id", id = "lib:99" } })
check("E_NOT_FOUND bad id", nf.ok == false and nf.error.code == "E_NOT_FOUND")
local bad = call("read_blueprint_item", { ref = { kind = "nonsense" } })
check("E_VALIDATION bad ref kind", bad.ok == false and bad.error.code == "E_VALIDATION")
local unknown = call("frobnicate")
check("E_VALIDATION unknown tool", unknown.ok == false and unknown.error.code == "E_VALIDATION")

print("\n== SUMMARY ==")
if #failures == 0 then print("ALL CHECKS PASSED") else
  print(#failures .. " FAILURES: " .. table.concat(failures, ", ")) end
os.exit(#failures == 0 and 0 or 1)
