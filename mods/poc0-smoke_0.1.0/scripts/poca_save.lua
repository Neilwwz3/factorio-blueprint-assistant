-- Real-save probe (save-verify package). Dispatched from control.lua when
-- script.test_arg == "pocasave" (used with CLI --test-save).
--   task 1: PRD-B -- game.players / player.blueprints / LuaRecord.export_record() on a REAL
--           save's offline players + inventory blueprint items via export_stack(); when
--           export_record is unavailable, pcall-enumerate what actually exists on LuaRecord.
--   collection: export every blueprint/book string to script-output/pocasave/strings/ so the
--           offline requirement pipeline and the size distribution can consume them.
-- Read-only towards player.blueprints / game.blueprints (never writes them: R-27 + red line).
-- Every field probe is pcall-wrapped: 2.1.24 throws on missing keys instead of returning nil.
local json = require("cli.json")
local codec = require("engine.codec.blueprint_string")

local poca_save = {}

local MAX_RECORDS = 500 -- per library source (count is always reported in full)
local MAX_STACKS = 4000 -- per inventory scanned

local function out(filename, data)
  helpers.write_file("pocasave/" .. filename, data)
end

local function try(fn)
  local ok, a, b = pcall(fn)
  if ok then
    return true, a, b
  end
  return false, nil, tostring(a)
end

--- pcall-read a list of attribute names from an object; values stringified (tables marked).
local function read_fields(obj, names)
  local r = {}
  for _, n in ipairs(names) do
    local ok, v = pcall(function()
      return obj[n]
    end)
    if not ok then
      r[n] = "ERROR: " .. tostring(v)
    elseif type(v) == "table" then
      r[n] = "(table)"
    elseif type(v) == "function" then
      r[n] = "(method)"
    else
      r[n] = tostring(v)
    end
  end
  return r
end

--- Decode a blueprint/book string with the in-game pure-Lua codec (same chain the offline
--- pipeline uses: "0" + base64(zlib(JSON))). Returns (obj, err).
local function decode_bp(str)
  local raw, err = codec.decode(str)
  if not raw then
    return nil, "codec.decode: " .. tostring(err)
  end
  local ok, obj = pcall(json.decode, raw)
  if not ok then
    return nil, "json.decode: " .. tostring(obj)
  end
  return obj
end

--- Classify a decoded blueprint/book object into a summary row (JSON-safe).
local function describe(obj, str)
  local row = { length = #str, head = str:sub(1, 16) }
  if type(obj) ~= "table" then
    row.kind = "not-a-table"
    return row
  end
  if obj.blueprint then
    local bp = obj.blueprint
    row.kind = "blueprint"
    row.entity_count = #(bp.entities or {})
    row.tile_count = #(bp.tiles or {})
    row.label = bp.label
    row.item = bp.item
    row.icons = bp.icons and #bp.icons or 0
    row.has_parameters = bp.parameters ~= nil
  elseif obj.blueprint_book then
    local book = obj.blueprint_book
    row.kind = "blueprint_book"
    row.label = book.label
    row.icons = book.icons and #book.icons or 0
    row.item = book.item
    local subs = book.blueprints or {}
    row.sub_count = #subs
    row.subs = {}
    for i, sub in ipairs(subs) do
      local s = { index = i }
      if type(sub) == "table" and sub.blueprint then
        s.kind = "blueprint"
        s.entity_count = #(sub.blueprint.entities or {})
        s.label = sub.blueprint.label
      elseif type(sub) == "table" and sub.blueprint_book then
        s.kind = "blueprint_book"
        s.sub_count = #(sub.blueprint_book.blueprints or {})
      else
        s.kind = "unknown"
      end
      row.subs[i] = s
    end
  elseif obj.deconstruction_planner then
    row.kind = "deconstruction_planner"
  elseif obj.upgrade_planner then
    row.kind = "upgrade_planner"
  else
    row.kind = "unknown"
    row.keys = {}
    for k in pairs(obj) do
      row.keys[#row.keys + 1] = tostring(k)
    end
    table.sort(row.keys)
  end
  return row
end

--- Export one record -> string file + index row. `id` is a short stable name.
local strings_index = {}
local function collect(str, id, source, player_name, extra)
  local row = {
    id = id,
    source = source,
    player = player_name,
    file = "strings/" .. id .. ".txt",
  }
  for k, v in pairs(extra or {}) do
    row[k] = v
  end
  local obj, err = decode_bp(str)
  if obj then
    row.decode = "ok"
    local d = describe(obj, str)
    for k, v in pairs(d) do
      row[k] = v
    end
  else
    row.decode = "ERROR: " .. tostring(err)
    row.length = #str
    row.head = str:sub(1, 16)
  end
  -- team-lead question: can helpers.decode_string turn the string into JSON, and is
  -- entities[] / label / icons complete? Probe per string (cheap) and record the truth.
  local ok_h, hres = try(function()
    return helpers.decode_string(str)
  end)
  if not ok_h then
    row.helpers_decode = "ERROR: " .. tostring(hres)
  else
    row.helpers_decode = type(hres)
    if type(hres) == "string" then
      row.helpers_decode_len = #hres
      row.helpers_decode_head = hres:sub(1, 40)
      row.helpers_decode_has_entities = hres:find('"entities"', 1, true) ~= nil
      row.helpers_decode_has_label = hres:find('"label"', 1, true) ~= nil
      row.helpers_decode_has_icons = hres:find('"icons"', 1, true) ~= nil
    elseif type(hres) == "table" then
      local keys = {}
      for k in pairs(hres) do
        keys[#keys + 1] = tostring(k)
      end
      table.sort(keys)
      row.helpers_decode_keys = table.concat(keys, ",")
    end
  end
  out(row.file, str)
  strings_index[#strings_index + 1] = row
  return row
end

--- Library shelf probe: `getter()` returns an array-like of LuaRecord (or throws).
local function probe_library(label, getter, player_name, report)
  local lib = { label = label }
  local ok_n, n = try(function()
    return #getter()
  end)
  if not ok_n then
    lib.count_error = n
    report[#report + 1] = lib
    return nil
  end
  lib.count = n
  lib.records = {}
  local first_record = nil
  local shown = math.min(n, MAX_RECORDS)
  lib.exported = shown
  lib.truncated = n > MAX_RECORDS
  for i = 1, shown do
    local ok_r, rec = try(function()
      return getter()[i]
    end)
    local entry = { index = i }
    if not ok_r then
      entry.error = rec
    else
      if not first_record and rec ~= nil then
        first_record = rec
      end
      entry.fields = read_fields(rec, {
        "label", "name", "type", "valid", "valid_for_read", "valid_for_write", "object_name",
      })
      local ok_e, str = try(function()
        return rec.export_record()
      end)
      if ok_e and type(str) == "string" and #str > 0 then
        entry.export_record = "ok len=" .. #str
        local row = collect(str, string.format("%s-%03d", label, i), label, player_name, { record_index = i })
        entry.id = row.id
        entry.kind = row.kind
        entry.entity_count = row.entity_count
        entry.label_json = row.label
      else
        entry.export_record = "ERROR: " .. tostring(str)
      end
    end
    lib.records[i] = entry
  end
  report[#report + 1] = lib
  return first_record
end

--- Inventory scan for blueprint / blueprint-book items (export_stack channel).
local function probe_inventory(tag, getter, player_name, report)
  local inv_report = { tag = tag }
  local ok_inv, inv = try(getter)
  if not ok_inv or inv == nil then
    inv_report.error = tostring(inv)
    report[#report + 1] = inv_report
    return nil
  end
  local ok_len, len = try(function()
    return #inv
  end)
  inv_report.slots = ok_len and len or ("ERROR: " .. tostring(len))
  inv_report.items = {}
  local first_stack = nil
  local shown = ok_len and math.min(len, MAX_STACKS) or 0
  for i = 1, shown do
    local ok_s, stack = try(function()
      return inv[i]
    end)
    if ok_s and stack ~= nil then
      local ok_v, valid = try(function()
        return stack.valid_for_read
      end)
      if ok_v and valid then
        local f = read_fields(stack, { "name", "label", "type", "is_blueprint", "is_blueprint_book", "set_stack", "object_name" })
        local name = f.name
        local is_bp = (name == "blueprint" or name == "blueprint-book")
          or f.is_blueprint == "true" or f.is_blueprint_book == "true"
          or f.type == "blueprint" or f.type == "blueprint-book"
        if is_bp then
          local entry = { slot = i, fields = f }
          if not first_stack then
            first_stack = stack
          end
          local ok_e, str = try(function()
            return stack.export_stack()
          end)
          if ok_e and type(str) == "string" and #str > 0 then
            entry.export_stack = "ok len=" .. #str
            local row = collect(
              str,
              string.format("%s-inv-%04d", tag, i),
              tag .. ":inventory",
              player_name,
              { slot = i, item_name = name }
            )
            entry.id = row.id
            entry.kind = row.kind
            entry.entity_count = row.entity_count
            entry.label_json = row.label
            entry.sub_count = row.sub_count
          else
            entry.export_stack = "ERROR: " .. tostring(str)
          end
          inv_report.items[#inv_report.items + 1] = entry
        end
      end
    end
  end
  inv_report.blueprint_items = #inv_report.items
  report[#report + 1] = inv_report
  return first_stack
end

--- R-31 style enumeration of what actually exists on a LuaRecord (attribute reads only:
--- calling create_blueprint/build_blueprint could mutate the world; existence of a method
--- is proven by the read returning a function).
local RECORD_CANDIDATES = {
  "label", "description", "name", "type", "valid", "valid_for_read", "valid_for_write",
  "object_name", "prototype", "export_record", "import_record", "create_blueprint",
  "build_blueprint", "set_blueprint_entities", "get_blueprint_entities", "set_blueprint_tiles",
  "get_blueprint_tiles", "clear", "to_plain_text", "blueprint_to_setup", "setup_blueprint",
  "is_blueprint_setup", "help", "count", "blueprints",
}

function poca_save.run()
  local summary = { "[pocasave] real-save probe, tick " .. tostring(game.tick) }
  local report = {
    tick = game.tick,
    test_arg = script.test_arg,
    active_mods = script.active_mods,
    players = {},
    libraries = {},
    inventories = {},
    record_enumeration = {},
    helpers_probe = {},
  }

  -- helpers.decode_string truth (team-lead asked explicitly)
  for _, h in ipairs({ "decode_string", "encode_string", "json_to_table", "table_to_json", "write_file", "read_file" }) do
    local ok, v = try(function()
      return helpers[h]
    end)
    report.helpers_probe[h] = ok and type(v) or ("ERROR: " .. tostring(v))
  end

  -- game.players: who is in this save, offline or not
  local ok_gp, players_err = try(function()
    for _, p in pairs(game.players) do
      local prow = read_fields(p, {
        "name", "connected", "online_time", "admin", "index", "controller_type",
        "character", "force", "object_name",
      })
      local ok_c, c = try(function()
        return #p.blueprints
      end)
      prow.blueprints_count = ok_c and c or ("ERROR: " .. tostring(c))
      local ok_cur, cur = try(function()
        return tostring(p.cursor_record)
      end)
      prow.cursor_record = ok_cur and cur or ("ERROR: " .. tostring(cur))
      local ok_lib2, lib2 = try(function()
        return tostring(p.blueprint_library)
      end)
      prow.blueprint_library_attr = ok_lib2 and lib2 or ("ERROR: " .. tostring(lib2))
      report.players[#report.players + 1] = prow
      summary[#summary + 1] = string.format(
        "player[%s] connected=%s blueprints=%s cursor_record=%s",
        tostring(prow.name), tostring(prow.connected), tostring(prow.blueprints_count), tostring(prow.cursor_record)
      )
    end
  end)
  if not ok_gp then
    report.players_error = players_err
    summary[#summary + 1] = "game.players ERROR: " .. tostring(players_err)
  end

  -- per-player: my-blueprints shelf + inventory items + index-boundary probes
  local first_record, first_stack = nil, nil
  for pi, p in pairs(game.players) do
    local pname = try(function()
      return p.name
    end)
    pname = pname or ("player" .. tostring(pi))
    local rec = probe_library("p" .. tostring(pi) .. "-mylib", function()
      return p.blueprints
    end, pname, report.libraries)
    if rec ~= nil and first_record == nil then
      first_record = rec
    end
    -- boundary truth: what does indexing past the shelf return (R-27 family)?
    report.record_boundaries = report.record_boundaries or {}
    for _, idx in ipairs({ 0, 2, 99 }) do
      local ok_b, v = try(function()
        return tostring(p.blueprints[idx])
      end)
      report.record_boundaries[string.format("p%d.blueprints[%d]", pi, idx)] = ok_b and v or ("ERROR: " .. tostring(v))
    end
    local stack = probe_inventory("p" .. tostring(pi), function()
      return p.get_main_inventory()
    end, pname, report.inventories)
    if stack ~= nil and first_stack == nil then
      first_stack = stack
    end
  end

  -- game blueprints shelf (game blueprints tab)
  local grec = probe_library("game-shelf", function()
    return game.blueprints
  end, "(game)", report.libraries)
  if grec ~= nil and first_record == nil then
    first_record = grec
  end

  -- LuaRecord enumeration on the first record we could reach
  if first_record ~= nil then
    report.record_enumeration.fields = read_fields(first_record, RECORD_CANDIDATES)
    summary[#summary + 1] = "LuaRecord enumerated on a real record (see report)"
  else
    report.record_enumeration.note = "no record reachable from any shelf -- cannot enumerate"
    summary[#summary + 1] = "no LuaRecord reachable (all shelves empty) -- enumeration skipped"
  end

  -- note on the decode path used for the collected strings (see helpers_probe for
  -- helpers.decode_string's existence): JSON decode is done via engine.codec (pure Lua
  -- RFC1950/1951 inflate, the same chain the offline pipeline and crosscheck.py use).
  report.helpers_decode_note = "strings decoded via engine.codec.blueprint_string + cli.json (helpers.decode_string existence in helpers_probe)"

  report.strings_index = strings_index
  report.string_count = #strings_index
  summary[#summary + 1] = "collected strings: " .. tostring(#strings_index)

  out("report.json", json.encode(report, { indent = "  " }) .. "\n")
  out("report.txt", serpent.block(report))
  out("strings-index.json", json.encode(strings_index, { indent = "  " }) .. "\n")
  out("summary.txt", table.concat(summary, "\n") .. "\n")
  for _, line in ipairs(summary) do
    print("[pocasave] " .. line)
  end
  print("[pocasave] finish_test(true)")
  script.finish_test(true)
end

return poca_save
