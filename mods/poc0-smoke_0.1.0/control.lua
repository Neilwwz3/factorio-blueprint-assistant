-- PoC-0 smoke runner (task 2: in-game equivalence, task 3: belt truth).
-- Runs in the mod context so `require` reaches engine/ and scripts/live_pack.lua, on the first tick
-- (game.active_mods is not available in on_init per QA finding). Writes every artifact to
-- script-output/poc0/ via helpers.write_file (script-output/ must exist beforehand).
-- Exit: script.finish_test(true) when both problems solve and validate BEFORE stripping.
local engine = require("engine.init")
local json = require("cli.json")
local live_pack = require("scripts.live_pack")
local poca_run = require("scripts.poca_run") -- require() only works at control.lua parse time
local poca_save = require("scripts.poca_save") -- real-save probe (--test-save --test-arg pocasave)

local PROBLEMS = {
  { name = "circuits", text = require("fixtures.problems_circuits") },
  { name = "fluid-plastic", text = require("fixtures.problems_fluid_plastic") },
}

local function out(filename, data)
  helpers.write_file("poc0/" .. filename, data)
end

--- Same selection rule as mod/interpose/prototypes/ports.lua buildable(): buildable entities of a
--- type sorted by key then name. Runtime equivalents: e.belt_speed == data-stage e.speed,
--- items_to_place_this ~= {} == placing_item(name) ~= nil. Returns { {name, speed}, ... }.
local function buildable_runtime(type_name, key)
  local list = {}
  for name, e in pairs(prototypes.entity) do
    if e.type == type_name and not e.hidden and #(e.items_to_place_this or {}) > 0 and not name:find("^interpose%-") then
      list[#list + 1] = { name = name, speed = e.belt_speed or 0, item = e.items_to_place_this[1] }
    end
  end
  table.sort(list, function(a, b)
    local ka, kb = key(a), key(b)
    if ka ~= kb then
      return ka < kb
    end
    return a.name < b.name
  end)
  return list
end

--- Port-marker stripping (PoC-0): rename Interpose's 4 marker entities to the real entities they
--- were deep-copied from (ports.lua: fastest belt / first pipe) and drop the marker tags. MUST run
--- after engine.validate, which needs the marker names to see the ports (else no-input-port).
local function strip_ports(blueprint_table, belt_name, pipe_name)
  local map = {
    [engine.blueprint.INPUT_PORT] = belt_name,
    [engine.blueprint.OUTPUT_PORT] = belt_name,
    [engine.blueprint.FLUID_INPUT_PORT] = pipe_name,
    [engine.blueprint.FLUID_OUTPUT_PORT] = pipe_name,
  }
  local changed = {}
  for _, e in ipairs(blueprint_table.blueprint.entities) do
    local to = map[e.name]
    if to then
      changed[#changed + 1] = { entity_number = e.entity_number, from = e.name, to = to, dropped_tags = e.tags }
      e.name = to
      e.tags = nil
    end
  end
  return changed
end

local function codes(report)
  local list = {}
  for _, e in ipairs(report.errors or {}) do
    list[#list + 1] = e.code
  end
  return table.concat(list, ",")
end

-- Probe dispatch. For --test-scenario runs the first tick is 1; for --test-save runs the map
-- resumes at the save's tick (and may even be paused), so pocasave also runs from on_init
-- (called because this mod is newly added to the loaded save). Guarded so it runs once.
local probe_done = false
local function dispatch(tick_label)
  if probe_done then
    return
  end
  probe_done = true
  if script.test_arg == "poca" then
    -- PoC-A probes (blueprint strings / ghost .recipe / LuaRecord.export_record)
    poca_run.run()
    return
  end
  if script.test_arg == "pocasave" then
    -- save-verify: real-save probe (PRD-B export_record + string collection)
    poca_save.run()
    return
  end
  local ok = true
  local summary = { "[poc0-smoke] " .. tostring(tick_label) }

  -- task 2 environment record: what actually loaded (QA: Space Age DLC auto-loads unless disabled in
  -- mod-list.json; 2.1.24: active_mods lives on script, game.active_mods no longer exists)
  local mods = {}
  for name, version in pairs(script.active_mods) do
    mods[#mods + 1] = name .. " " .. version
  end
  table.sort(mods)
  out("active-mods.json", helpers.table_to_json({ active_mods = script.active_mods, listed = mods }))
  summary[#summary + 1] = "active_mods: " .. table.concat(mods, ", ")

  -- task 3: belts[#belts] truth at runtime (cross-check of data-final-fixes.lua log line)
  local belts = buildable_runtime("transport-belt", function(e)
    return e.speed
  end)
  local pipes = buildable_runtime("pipe", function()
    return 0
  end)
  local fastest, slowest = belts[#belts], belts[1]
  local pipe_first = pipes[1]
  out("belt-truth-runtime.json", helpers.table_to_json({
    ordered = belts,
    belts_hash_belts = fastest and fastest.name,
    belts_1 = slowest and slowest.name,
    pipes_1 = pipe_first and pipe_first.name,
  }))
  out("belt-truth-runtime.txt", serpent.block({
    belts_hash_belts = fastest,
    belts_1 = slowest,
    pipes_1 = pipe_first,
  }))
  summary[#summary + 1] =
    string.format("belts[#belts]=%s belts[1]=%s pipes[1]=%s", fastest.name, slowest.name, pipe_first.name)

  -- the engine's in-game pack, rebuilt from this save's prototypes
  local pack = live_pack.get()
  out("live-pack.json", json.encode(pack, { indent = "  " }) .. "\n")
  summary[#summary + 1] = string.format(
    "live pack: %d recipes, %d machines, %d belts, %d inserters, %d fuels",
    (function()
      local n = 0
      for _ in pairs(pack.recipes) do
        n = n + 1
      end
      return n
    end)(),
    (function()
      local n = 0
      for _ in pairs(pack.machines) do
        n = n + 1
      end
      return n
    end)(),
    (function()
      local n = 0
      for _ in pairs(pack.belts) do
        n = n + 1
      end
      return n
    end)(),
    (function()
      local n = 0
      for _ in pairs(pack.inserters) do
        n = n + 1
      end
      return n
    end)(),
    (function()
      local n = 0
      for _ in pairs(pack.fuels) do
        n = n + 1
      end
      return n
    end)()
  )

  for _, p in ipairs(PROBLEMS) do
    local problem = json.decode(p.text)
    local result, errors = engine.solve(problem, pack)
    if not result then
      ok = false
      summary[#summary + 1] = p.name .. ": SOLVE FAILED " .. serpent.line(errors)
      out(p.name .. "-error.txt", serpent.block(errors))
    else
      -- raw solve output, encoded exactly like fixtures/golden/<name>.json (cli/json encode, indent 2)
      out(p.name .. "-ingame.json", json.encode(result.blueprint, { indent = "  " }) .. "\n")
      -- validate BEFORE stripping: the validator needs the port marker names (no-input-port otherwise)
      local report_before = engine.validate(result.blueprint, pack)
      out(p.name .. "-validate-before.json", json.encode(report_before, { indent = "  " }) .. "\n")
      if not report_before.ok then
        ok = false
      end
      -- strip port markers -> the real entities ports.lua deep-copied (fastest belt / first pipe)
      local changed = strip_ports(result.blueprint, fastest.name, pipe_first.name)
      out(p.name .. "-stripped.json", json.encode(result.blueprint, { indent = "  " }) .. "\n")
      out(p.name .. "-strip-map.json", json.encode({ stripped = changed }, { indent = "  " }) .. "\n")
      -- after stripping the validator must NOT see ports anymore: evidence for "strip after validate"
      local report_after = engine.validate(result.blueprint, pack)
      out(p.name .. "-validate-after.json", json.encode(report_after, { indent = "  " }) .. "\n")
      summary[#summary + 1] = string.format(
        "%s: %d entities, validate-before ok=%s codes=[%s], stripped %d port markers, validate-after ok=%s codes=[%s]",
        p.name,
        #result.blueprint.blueprint.entities,
        tostring(report_before.ok),
        codes(report_before),
        #changed,
        tostring(report_after.ok),
        codes(report_after)
      )
    end
  end

  out("summary.txt", table.concat(summary, "\n") .. "\n")
  for _, line in ipairs(summary) do
    print("[poc0-smoke] " .. line)
  end
  print("[poc0-smoke] finish_test(" .. tostring(ok) .. ")")
  script.finish_test(ok)
end

-- pocasave: the save resumes at its own tick (and may be paused), and on_init is called for
-- newly-added mods during save load -- run there so a paused map still produces artifacts.
script.on_init(function()
  if script.test_arg == "pocasave" then
    dispatch("on_init")
  end
end)
script.on_event(defines.events.on_tick, function(ev)
  dispatch("tick " .. tostring(ev.tick))
end)
