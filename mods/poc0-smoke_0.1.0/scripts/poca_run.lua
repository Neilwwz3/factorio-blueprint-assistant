-- PoC-A in-game probes. Dispatched from control.lua when script.test_arg == "poca".
--   task 2: entity tables -> real game blueprint strings (record:set_blueprint_entities +
--           export_record, fallback: stack import/export re-encode)
--   task 3: place those strings as ghosts and pcall-probe .recipe / get_recipe() on the ghosts
--   task 4: LuaPlayer.blueprints -> LuaRecord.export_record() reality check
-- Every field probe is pcall-wrapped: 2.1.24 throws on missing keys instead of returning nil.
local json = require("cli.json")
local codec = require("engine.codec.blueprint_string")

local poca = {}

local LAYOUTS = {
  { name = "circuits", text = require("fixtures.layout_circuits") },
  { name = "fluid-plastic", text = require("fixtures.layout_fluid_plastic") },
  { name = "product-also-intermediate", text = require("fixtures.layout_product_also_intermediate") },
  { name = "three-ingredients", text = require("fixtures.layout_three_ingredients") },
  { name = "smelt-circuits", text = require("fixtures.layout_smelt_circuits") },
}

local function out(filename, data)
  helpers.write_file("poca/" .. filename, data)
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

--- pcall-call a list of method names (no args); first return value stringified, error recorded.
local function call_methods(obj, names)
  local r = {}
  for _, n in ipairs(names) do
    local ok, v = pcall(function()
      return obj[n]()
    end)
    if not ok then
      r[n] = "ERROR: " .. tostring(v)
    elseif type(v) == "table" then
      r[n] = "(table)"
    else
      r[n] = tostring(v)
    end
  end
  return r
end

-- ---------- task 4: the blueprint library / LuaRecord ----------
local function probe_records(player)
  local report = { attempts = {} }
  local ok_n, n = pcall(function()
    return #player.blueprints
  end)
  report.library_count = ok_n and n or ("ERROR: " .. tostring(n))
  if ok_n then
    for i = 1, math.min(n, 5) do
      local ok_r, rec = pcall(function()
        return player.blueprints[i]
      end)
      if ok_r and rec then
        report.attempts[#report.attempts + 1] = {
          index = i,
          fields = read_fields(rec, { "valid", "valid_for_write", "type", "label", "contents_size", "is_blueprint_setup" }),
        }
      else
        report.attempts[#report.attempts + 1] = { index = i, fields = { access = "ERROR: " .. tostring(rec) } }
      end
    end
  end
  return report
end

--- Try to make a blueprint string from entities via a LuaRecord. Returns string or nil, path, error.
local function string_via_record(player, entities, label)
  local steps = {}
  local function try_record(rec, how)
    local ok_c, err_c = pcall(function()
      rec.clear_blueprint()
    end)
    steps[#steps + 1] = string.format("clear_blueprint(%s) ok=%s %s", how, tostring(ok_c), ok_c and "" or tostring(err_c))
    local ok_s, err_s = pcall(function()
      rec.set_blueprint_entities(entities, true)
    end)
    steps[#steps + 1] = string.format("set_blueprint_entities(%s) ok=%s %s", how, tostring(ok_s), ok_s and "" or tostring(err_s))
    if not ok_s then
      return nil
    end
    local ok_e, str = pcall(function()
      return rec.export_record()
    end)
    steps[#steps + 1] = string.format("export_record(%s) ok=%s len=%s", how, tostring(ok_e), ok_e and #str or tostring(str))
    if ok_e and type(str) == "string" and #str > 1 then
      return str
    end
    return nil
  end

  local ok_n, n = pcall(function()
    return #player.blueprints
  end)
  if ok_n then
    for i = 1, n do
      local ok_r, rec = pcall(function()
        return player.blueprints[i]
      end)
      if ok_r and rec then
        local str = try_record(rec, "player.blueprints[" .. i .. "]")
        if str then
          return str, "record:player.blueprints[" .. i .. "]#export_record", steps
        end
      end
    end
  end
  return nil, nil, steps
end

--- Fallback: our own stored-block encode -> game import_stack -> export_stack (game re-encodes).
local function string_via_stack(player, entities)
  local text = json.encode({ blueprint = { item = "blueprint", label = "pocA", entities = entities } })
  local s = codec.encode(text)
  local ok_set = pcall(function()
    player.cursor_stack.set_stack({ name = "blueprint" })
  end)
  if not ok_set then
    return nil, nil, "cursor_stack.set_stack(blueprint) failed"
  end
  local ok_i, err_i = pcall(function()
    player.cursor_stack.import_stack(s)
  end)
  if not ok_i then
    return nil, nil, "import_stack failed: " .. tostring(err_i)
  end
  local ok_e, str = pcall(function()
    return player.cursor_stack.export_stack()
  end)
  if ok_e and type(str) == "string" then
    return str, "stack:import->export (game re-encode)", nil
  end
  return nil, nil, "export_stack failed: " .. tostring(str)
end

-- ---------- task 3: ghosts from a blueprint string ----------
local GHOST_FIELDS = {
  "type",
  "name",
  "ghost_name",
  "ghost_type",
  "recipe", -- the question: likely "doesn't contain key"
  "tags",
  "direction",
  "valid",
}
local GHOST_METHODS = {
  "get_recipe", -- CraftingMachine subclass; may throw on entity-ghost
}

local function probe_ghost(ghost)
  local rec = {
    fields = read_fields(ghost, GHOST_FIELDS),
    methods = call_methods(ghost, GHOST_METHODS),
  }
  local ok, v = pcall(function()
    return ghost.ghost_prototype.name
  end)
  rec.fields.ghost_prototype_name = ok and tostring(v) or ("ERROR: " .. tostring(v))
  return rec
end

local function make_ghosts(player, surface, bp_string, at)
  local steps = {}
  -- 1) the documented product path: cursor blueprint + build_from_cursor
  local ok_set, err_set = pcall(function()
    player.cursor_stack.set_stack({ name = "blueprint" })
  end)
  steps[#steps + 1] = "set_stack: " .. tostring(ok_set) .. (ok_set and "" or (" " .. tostring(err_set)))
  if ok_set then
    local ok_i, err_i = pcall(function()
      player.cursor_stack.import_stack(bp_string)
    end)
    steps[#steps + 1] = "import_stack: " .. tostring(ok_i) .. (ok_i and "" or (" " .. tostring(err_i)))
    local ok_b, err_b = pcall(function()
      player.build_from_cursor({ position = at, direction = defines.direction.north, build_mode = defines.build_mode.forced })
    end)
    steps[#steps + 1] = "build_from_cursor: " .. tostring(ok_b) .. (ok_b and "" or (" " .. tostring(err_b)))
  end
  return steps
end

-- ---------- the run ----------
function poca.run()
  local player = game.players[1]
  local surface = player.surface
  local summary = { "[poca] tick " .. game.tick }
  local report = {}

  summary[#summary + 1] = "player: index=" .. player.index .. " controller_type=" .. tostring(player.controller_type) .. " cheat_mode=" .. tostring(player.cheat_mode)
  report.player = { index = player.index, controller_type = tostring(player.controller_type), cheat_mode = player.cheat_mode }

  -- make sure the area exists (test worlds are small/ungenerated)
  surface.request_to_generate_chunks({ x = 120, y = 120 }, 4)
  surface.force_generate_chunk_requests()

  -- ---- task 4: library probe first (records are also the string-making path for task 2)
  report.records = probe_records(player)
  summary[#summary + 1] = "player.blueprints count: " .. tostring(report.records.library_count)

  -- control probe: a REAL machine with recipe (ground truth for get_recipe)
  local ok_real, real = pcall(function()
    return surface.create_entity({ name = "assembling-machine-2", position = { x = 90.5, y = 90.5 }, force = "player", recipe = "electronic-circuit" })
  end)
  if ok_real and real then
    report.real_machine = {
      fields = read_fields(real, { "type", "name", "recipe" }),
      methods = call_methods(real, { "get_recipe" }),
    }
    local ok_q, q = pcall(function()
      return (real.get_recipe())
    end)
    report.real_machine.get_recipe_name = ok_q and tostring(q and q.name) or ("ERROR: " .. tostring(q))
  else
    report.real_machine = { error = tostring(real) }
  end
  summary[#summary + 1] = "real machine get_recipe: " .. tostring(report.real_machine.get_recipe_name or report.real_machine.error)

  -- ---- task 2: entity tables -> blueprint strings
  report.strings = {}
  local strings = {}
  for _, layout in ipairs(LAYOUTS) do
    local entities = json.decode(layout.text)
    local str, path, steps = string_via_record(player, entities, layout.name)
    if not str then
      local s2, p2, err2 = string_via_stack(player, entities)
      str, path = s2, p2
      steps = steps or {}
      steps[#steps + 1] = "fallback: " .. tostring(p2 or err2)
    end
    if str then
      strings[layout.name] = str
      out(layout.name .. ".txt", str)
      report.strings[layout.name] = { path = path, length = #str, head = str:sub(1, 12), steps = steps }
      summary[#summary + 1] = string.format("string %s: %d bytes via %s", layout.name, #str, tostring(path))
    else
      report.strings[layout.name] = { error = "no string produced", steps = steps }
      summary[#summary + 1] = "string " .. layout.name .. ": FAILED"
    end
  end

  -- ---- task 4b: hunt for a LuaRecord object (library was empty) ----
  report.record_hunt = { probes = {} }
  local function hunt(name, getter)
    local ok, v = pcall(getter)
    if not ok then
      report.record_hunt.probes[#report.record_hunt.probes + 1] = { source = name, result = "ERROR: " .. tostring(v) }
      return nil
    end
    if v == nil then
      report.record_hunt.probes[#report.record_hunt.probes + 1] = { source = name, result = "nil" }
      return nil
    end
    local entry = { source = name, result = type(v) }
    if type(v) == "table" or type(v) == "userdata" then
      entry.fields = read_fields(v, { "valid", "valid_for_write", "type", "label", "contents_size", "object_name" })
      entry.methods = call_methods(v, { "is_blueprint_setup", "export_record" })
      local ok_x, str = pcall(function()
        return v.export_record()
      end)
      if ok_x and type(str) == "string" then
        entry.export_length = #str
        entry.export_head = str:sub(1, 12)
        out("record-hunt-export.txt", str)
      else
        entry.export_error = tostring(str)
      end
    end
    report.record_hunt.probes[#report.record_hunt.probes + 1] = entry
    return v
  end
  -- cursor_record: the record under the cursor (cursor still holds the last imported blueprint)
  local rec = hunt("player.cursor_record", function()
    return player.cursor_record
  end)
  report.record_hunt.library_beyond_count = {}
  for i = 1, 3 do
    local ok, v = pcall(function()
      return player.blueprints[i]
    end)
    report.record_hunt.library_beyond_count[i] = ok and (v and "(record)" or "nil") or ("ERROR: " .. tostring(v))
  end
  hunt("force.blueprints", function()
    return game.forces.player.blueprints
  end)
  -- a blueprint book in hand: its record may expose contents (sub-records)
  if strings["circuits"] then
    local ok_b = pcall(function()
      player.cursor_stack.set_stack({ name = "blueprint-book" })
    end)
    if ok_b then
      local ok_dec, decoded = pcall(codec.decode, strings["circuits"])
      if ok_dec then
        local bp_obj = json.decode(decoded) -- { blueprint = {...} }
        local book_obj = {
          blueprint_book = {
            item = "blueprint-book",
            label = "pocA book",
            active_index = 0,
            blueprints = { { index = 1, blueprint = bp_obj.blueprint } },
          },
        }
        local ok_i, err_i = pcall(function()
          player.cursor_stack.import_stack(codec.encode(json.encode(book_obj)))
        end)
        report.record_hunt.book_import = ok_i and "OK" or ("ERROR: " .. tostring(err_i))
      else
        report.record_hunt.book_import = "decode failed: " .. tostring(decoded)
      end
  hunt("player.cursor_record (book)", function()
    return player.cursor_record
  end)
  -- last-ditch record factories (all pcall'd; expect failures, recording the exact errors)
  -- restore the cursor to the circuits blueprint first (book import above replaced it)
  pcall(function()
    player.cursor_stack.set_stack({ name = "blueprint" })
    player.cursor_stack.import_stack(strings["circuits"])
  end)
  report.record_hunt.factories = {}
  local function attempt(name, fn)
    local ok, v = pcall(fn)
    report.record_hunt.factories[#report.record_hunt.factories + 1] =
      { attempt = name, ok = ok, result = ok and tostring(v) or ("ERROR: " .. tostring(v)) }
  end
  attempt("player.blueprints[1] = cursor_stack", function()
    player.blueprints[1] = player.cursor_stack
    return "assigned; count now " .. tostring(#player.blueprints)
  end)
  attempt("player.blueprints[1] export after assign", function()
    return tostring(player.blueprints[1])
  end)
  attempt("player.blueprint_to_setup read", function()
    local s = player.blueprint_to_setup
    return s and s.name or "nil"
  end)
  attempt("player.get_quick_bar_slot(0,0)", function()
    local slot = player.get_quick_bar_slot(0, 0)
    return slot and serpent.line(slot) or "nil"
  end)
  attempt("game.blueprints", function()
    return tostring(game.blueprints)
  end)
  -- the "game blueprints" tab (docs: read/write) — try to grow it and call export_record
  attempt("game.blueprints count + [1]", function()
    return "#=" .. tostring(#game.blueprints) .. " [1]=" .. tostring(game.blueprints[1])
  end)
  attempt("game.blueprints[1] = cursor_stack", function()
    game.blueprints[1] = player.cursor_stack
    return "assigned; # now " .. tostring(#game.blueprints) .. " [1]=" .. tostring(game.blueprints[1])
  end)
  attempt("game.blueprints[1].export_record", function()
    local r = game.blueprints[1]
    if not r then
      return "no record at [1]"
    end
    local fields = read_fields(r, { "valid", "valid_for_write", "type", "label" })
    local ok_e, str = pcall(function()
      return r.export_record()
    end)
    if ok_e and type(str) == "string" then
      out("game-blueprints-1-export.txt", str)
      return serpent.line(fields) .. " export_len=" .. #str
    end
    return serpent.line(fields) .. " export ERROR: " .. tostring(str)
  end)
  attempt("game.blueprints[1].set_blueprint_entities+export", function()
    local r = game.blueprints[1]
    if not r then
      return "no record at [1]"
    end
    local ents = json.decode(strings["circuits"] or "[]")
    local ok_s, err_s = pcall(function()
      r.set_blueprint_entities(ents, true)
    end)
    local ok_e, str = pcall(function()
      return r.export_record()
    end)
    return "set=" .. tostring(ok_s) .. (ok_s and "" or (" " .. tostring(err_s)))
      .. " export=" .. tostring(ok_e and type(str) == "string" and #str or str)
  end)
  attempt("player.get_quick_bar_slot(1,1)", function()
    local slot = player.get_quick_bar_slot(1, 1)
    return slot and serpent.line(slot) or "nil"
  end)
    end
  end

  -- ---- task 3: ghosts (use the circuits string), then probe
  report.ghost = { steps = {}, probes = {} }
  local bp = strings["circuits"]
  if bp then
    report.ghost.steps = make_ghosts(player, surface, bp, { x = 120, y = 120 })
    local ghosts = surface.find_entities_filtered({ type = "entity-ghost", area = { { 100, 100 }, { 200, 200 } } })
    report.ghost.count = #ghosts
    local probed = 0
    for _, g in ipairs(ghosts) do
      if probed < 4 then
        local p = probe_ghost(g)
        p.ghost_name_expected = g.ghost_name
        report.ghost.probes[#report.ghost.probes + 1] = p
        probed = probed + 1
      end
    end
    -- one dedicated assembler-ghost probe: the PRD question is about machines with recipes
    for _, g in ipairs(ghosts) do
      local okn, gn = pcall(function()
        return g.ghost_name
      end)
      if okn and gn == "assembling-machine-2" then
        report.ghost.assembler_ghost = probe_ghost(g)
        -- after reading, try writing (also pcall'd) to see if the API treats ghosts as crafting machines
        local okw, errw = pcall(function()
          g.set_recipe("iron-gear-wheel")
        end)
        report.ghost.assembler_ghost.set_recipe_attempt = okw and "OK" or ("ERROR: " .. tostring(errw))
        if okw then
          local ok2, v2 = pcall(function()
            return (g.get_recipe())
          end)
          report.ghost.assembler_ghost.get_recipe_after_set = ok2 and tostring(v2 and v2.name) or ("ERROR: " .. tostring(v2))
        end
        break
      end
    end
    summary[#summary + 1] = string.format(
      "ghosts: %d total; assembler ghost get_recipe -> %s; .recipe attr -> %s",
      report.ghost.count,
      tostring(report.ghost.assembler_ghost and report.ghost.assembler_ghost.methods.get_recipe),
      tostring(report.ghost.assembler_ghost and report.ghost.assembler_ghost.fields.recipe)
    )
  else
    report.ghost.error = "no circuits string"
    summary[#summary + 1] = "ghosts: SKIPPED (no string)"
  end

  out("report.json", json.encode(report, { indent = "  " }) .. "\n")
  out("report.txt", serpent.block(report))
  out("summary.txt", table.concat(summary, "\n") .. "\n")
  for _, line in ipairs(summary) do
    print("[poca] " .. line)
  end
  -- pass = we produced strings and probed records/ghosts without crashing
  local ok = strings["circuits"] ~= nil and report.records ~= nil
  print("[poca] finish_test(" .. tostring(ok) .. ")")
  script.finish_test(ok)
end

return poca
