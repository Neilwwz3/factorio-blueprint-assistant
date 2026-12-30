-- m3-test/run.lua
-- Offline (no Factorio) unit-test harness for the M3 write-tool layer.
-- Runs: TC-DEC-01..04, TC-GEOM, TC-STORE, TC-HDL-01..04, TC-SA-01, TC-CODEC-01,
-- plus TC-HL-01..07 (headless degradation / clear_ghosts rollback / Q5 file channel).
-- Usage:  lua52 m3-test/run.lua
-- Exit: 0 if all cases PASS, non-zero otherwise.

-------------------------------------------------------------------------------
-- 0. Locate project root (relative to this script) and configure package.path
-------------------------------------------------------------------------------
local function norm(p) return (p:gsub("\\", "/")) end

local info = debug.getinfo(1, "S")
local src = norm((info.source:match("@(.*)$")) or (arg and arg[0]) or "m3-test/run.lua")

local cwd = "."
do
  local ok, h = pcall(io.popen, "cd")
  if ok and h then cwd = norm(h:read("*l") or "."); h:close() end
end

local root
local m = src:match("^(.*)/m3%-test/")
if m and (m:match("^%a:") or m:match("^/")) then
  root = m .. "/"
else
  root = cwd .. "/"
end

-- The handlers require "llm.<name>" and "engine.<name>" (and "engine.<name>.init"), so the
-- base template must be the mod root:  <mod>/?.lua  ->  <mod>/llm/x.lua, <mod>/engine/codec/y.lua,
-- and  <mod>/?/init.lua  ->  <mod>/engine/routing/init.lua, etc.  (vendor resolves via llm.vendor.dkjson.)
local MOD  = root .. "m1-mods/factorio-llm-mcp_0.1.0/?.lua"
local MODI = root .. "m1-mods/factorio-llm-mcp_0.1.0/?/init.lua"
package.path = table.concat({ MOD, MODI, package.path }, ";")

-------------------------------------------------------------------------------
-- 1. Global mocks (Factorio runtime globals that the handlers touch at call time)
-------------------------------------------------------------------------------
-- dispatch logs via the global `log`; util.env -> mod_context reads helpers.game_version.
_G.log = function() end
-- write_file is now observable + switchable, so the Q5 (>4KB) channel can be asserted.
local files_written = {}
local write_file_fail = false
_G.helpers = {
  game_version = "2.1.24",
  write_file = function(name, data, append)
    if write_file_fail then return false end
    files_written[#files_written + 1] = { name = name, data = data, append = append }
    return true
  end,
}
-- Default (non-SA) script surface; TC-SA-01 overrides this.
_G.script = { active_mods = {} }

-- Fake surface that records every create_entity call AND keeps live-ish entity
-- objects (valid / name / destroy) so clear_ghosts can be exercised offline.
local function fresh_surface()
  local s = { _calls = {}, _ents = {} }
  s.create_entity = function(self, spec)
    s._calls[#s._calls + 1] = spec
    local ent = {
      unit_number = #s._calls,
      name = spec.name or "entity-ghost",
      valid = true,
    }
    ent.destroy = function(e)
      if not e.valid then return false end
      e.valid = false
      return true
    end
    s._ents[#s._ents + 1] = ent
    return ent
  end
  s.find_entities_filtered = function(self, spec)
    local out = {}
    for _, e in ipairs(s._ents) do
      if e.valid then out[#out + 1] = e end
    end
    return out
  end
  return s
end

local import_calls = 0
local game_player = {
  valid = true, index = 1, force = { name = "player" },
  surface = { name = "nauvis" },
  cursor_stack = {
    valid = true,
    import_stack = function() import_calls = import_calls + 1; return true end,
  },
}

-- Set _G.game. with_player=false => empty players table (the headless / max_players=0 case).
local function set_game(with_player)
  local surf = fresh_surface()
  _G.game = {
    players = with_player and { [1] = game_player } or {},
    get_surface = function() return surf end,
    get_player = function(idx) return (_G.game.players)[idx] end,
    get_entity_by_unit_number = function(un) return surf._ents[un] end,
  }
  return surf
end

-------------------------------------------------------------------------------
-- 2. Inject mocks into package.loaded BEFORE requiring the real handlers
-------------------------------------------------------------------------------
-- engine top-level: solve_layout/validate_layout call engine.solve / engine.problem.load /
-- engine.validate. The real engine needs a live pack (prototypes.*), so we mock it.
-- (engine.codec.blueprint_string is NOT mocked: it is pure Lua and works offline, so
--  give_blueprint_item and TC-CODEC-01 exercise the REAL codec.)
local FAKE_ENTS = {
  { name = "assembling-machine-3", position = { x = 2, y = 2 }, direction = 4, entity_number = 1 },
  { name = "transport-belt",       position = { x = 4, y = 2 }, direction = 4, entity_number = 2 },
  { name = "pipe",                 position = { x = 6, y = 2 }, direction = 0, entity_number = 3 },
}
local mock_engine = {
  solve = function() return { blueprint = { blueprint = { entities = FAKE_ENTS } } } end,
  problem = { load = function() return {}, {} end },          -- (normalised, errors) both empty
  validate = { run = function() return { ok = true, errors = {}, warnings = {} } end },
}
package.loaded["engine"] = mock_engine
-- live_pack.build() reads prototypes.* at call time; mock it so solve/validate don't crash offline.
package.loaded["llm.live_pack"] = { build = function() return {} end }

-------------------------------------------------------------------------------
-- 3. Require the real modules under test
-------------------------------------------------------------------------------
local ok_req, err_req = pcall(function()
  M3_DECOMPOSE       = require("llm.m3_decompose")
  M3_GEOM            = require("llm.m3_geom")
  M3_STORE           = require("llm.m3_store")
  SOLVE_LAYOUT       = require("llm.solve_layout")
  VALIDATE_LAYOUT    = require("llm.validate_layout")
  BUILD_GHOSTS       = require("llm.build_ghosts")
  GIVE_BLUEPRINT     = require("llm.give_blueprint_item")
  CLEAR_GHOSTS       = require("llm.clear_ghosts")
  READ_LIBRARY       = require("llm.read_library")
  DISPATCH           = require("llm.dispatch")
  JSON               = require("llm.json")
  CODEC              = require("engine.codec.blueprint_string")
end)
if not ok_req then
  print("FATAL: failed to require modules: " .. tostring(err_req))
  os.exit(2)
end

-------------------------------------------------------------------------------
-- 4. Synthetic fixtures (no Factorio). Mirrors derive_supply_chain's documented schema.
-------------------------------------------------------------------------------
local function mk_node(o)
  return {
    kind = "recipe",
    recipe = o.recipe, item = o.item, rate = o.rate,
    machineType = o.machineType, machines = o.machines,
    craftingSpeed = o.craftingSpeed, children = o.children or {},
  }
end

-- spec: list of VALID machine nodes (machineType string, machines>0).
-- Also appends two intentionally-excluded nodes (machines<=0, and machineType=nil)
-- so DEC-01 can prove the filter works.
local function make_chain(name, spec)
  local tree = { kind = "item", item = name, rate = 1, children = {} }
  local machineMix = {}
  for _, s in ipairs(spec) do
    tree.children[#tree.children + 1] = mk_node(s)
    machineMix[s.machineType] = (machineMix[s.machineType] or 0) + s.machines
  end
  -- excluded: machines == 0
  tree.children[#tree.children + 1] =
    mk_node({ recipe = "iron-gear-wheel", item = "iron-gear-wheel", rate = 1,
              machineType = "assembling-machine-1", machines = 0 })
  -- excluded: machineType == nil
  tree.children[#tree.children + 1] =
    { kind = "recipe", recipe = "copper-plate", item = "copper-plate",
      rate = 1, machineType = nil, machines = 3, craftingSpeed = 1, children = {} }

  local byproducts = {
    { name = "uranium-238", type = "item",   rate = 141.857, consumed = 0,   used = 0,   voided = 141.857 },
    { name = "water",       type = "fluid",  rate = 50,      consumed = 50,  used = 50,  voided = 0 },
  }
  return {
    target = name, tree = tree, machineMix = machineMix,
    byproducts = byproducts, netRaw = {}, routes = {},
  }
end

-------------------------------------------------------------------------------
-- 5. Tiny test framework
-------------------------------------------------------------------------------
local results = {}
local function runcase(id, fn)
  local ok, err = pcall(function()
    local fails = {}
    local function chk(cond, msg) if not cond then fails[#fails + 1] = msg or "assertion failed" end end
    fn(chk)
    if #fails > 0 then error(table.concat(fails, "; ")) end
  end)
  local pass = (ok == true)
  results[#results + 1] = { id = id, ok = pass, msg = pass and "" or tostring(err) }
  if pass then print("PASS  " .. id) else print("FAIL  " .. id .. "  -- " .. tostring(err)) end
end

-------------------------------------------------------------------------------
-- 6. TC-DEC-01..04 : decompose_chain
-------------------------------------------------------------------------------
local function check_dec(id, chain, expected_subs)
  runcase(id, function(chk)
    local out = M3_DECOMPOSE.decompose_chain(chain, { area = { { 0, 0 }, { 60, 60 } } })
    local subs = out.subfactories
    local sinks = out.sinks

    -- DEC-01: count + field completeness
    chk(#subs == expected_subs, "subfactory count " .. #subs .. " ~= expected " .. expected_subs)
    local seen_types = {}
    for _, s in ipairs(subs) do
      chk(s.recipe ~= nil, "sub missing recipe")
      chk(s.machine ~= nil, "sub missing machine")
      chk(type(s.count) == "number", "sub missing count")
      chk(type(s.crafting_speed) == "number", "sub missing crafting_speed")
      chk(s.node ~= nil, "sub missing node back-ref")
      seen_types[s.machine] = true
    end

    -- DEC-02: machineMix consistency (sum of count per machineType == machineMix[X])
    local sum = {}
    for _, s in ipairs(subs) do sum[s.machine] = (sum[s.machine] or 0) + s.count end
    for k, v in pairs(chain.machineMix) do
      local got = sum[k] or 0
      chk(math.abs(got - v) <= 1e-6, "machineMix[" .. tostring(k) .. "] " .. got .. " ~= " .. v)
    end
    -- machineType sets equal
    for k in pairs(sum) do chk(chain.machineMix[k] ~= nil, "unexpected machineType " .. tostring(k)) end
    for k in pairs(seen_types) do chk(chain.machineMix[k] ~= nil, "seen type not in machineMix " .. tostring(k)) end

    -- DEC-03: voided>0 byproducts -> exactly one sink each; voided<=0 -> none
    local expect_sinks = 0
    for _, b in ipairs(chain.byproducts) do
      if (b.voided or 0) > 0 then
        expect_sinks = expect_sinks + 1
        local found = false
        for _, sk in ipairs(sinks) do
          if sk.item == b.name and math.abs((sk.rate or 0) - b.voided) <= 1e-6 then found = true end
        end
        chk(found, "sink for voided byproduct " .. tostring(b.name) .. " missing")
      end
    end
    chk(#sinks == expect_sinks, "sink count " .. #sinks .. " ~= expected " .. expect_sinks)
  end)
end

-- DEC-01..03 on a canonical processing-unit-style chain
check_dec("TC-DEC-01..03 (processing-unit)", make_chain("processing-unit", {
  { recipe = "electronic-circuit", item = "electronic-circuit", rate = 1, machineType = "assembling-machine-3", machines = 10, craftingSpeed = 1.25 },
  { recipe = "advanced-circuit",   item = "advanced-circuit",   rate = 1, machineType = "assembling-machine-2", machines = 5,  craftingSpeed = 0.75 },
  { recipe = "sulfuric-acid",      item = "sulfuric-acid",      rate = 1, machineType = "chemical-plant",      machines = 3,  craftingSpeed = 1.0  },
}), 3)

-- DEC-04: regression across three targets
check_dec("TC-DEC-04 (advanced-circuit)", make_chain("advanced-circuit", {
  { recipe = "advanced-circuit", item = "advanced-circuit", rate = 1, machineType = "assembling-machine-2", machines = 8, craftingSpeed = 0.75 },
  { recipe = "electronic-circuit", item = "electronic-circuit", rate = 1, machineType = "assembling-machine-3", machines = 4, craftingSpeed = 1.25 },
  { recipe = "plastic-bar", item = "plastic-bar", rate = 1, machineType = "chemical-plant", machines = 2, craftingSpeed = 1.0 },
}), 3)

check_dec("TC-DEC-04 (low-density-structure)", make_chain("low-density-structure", {
  { recipe = "low-density-structure", item = "low-density-structure", rate = 1, machineType = "assembling-machine-3", machines = 12, craftingSpeed = 1.25 },
  { recipe = "engine-unit", item = "engine-unit", rate = 1, machineType = "assembling-machine-2", machines = 6, craftingSpeed = 0.75 },
}), 2)

check_dec("TC-DEC-04 (no-voided variant)", make_chain("copper-cable", {
  { recipe = "copper-cable", item = "copper-cable", rate = 1, machineType = "assembling-machine-1", machines = 7, craftingSpeed = 0.5 },
}), 1)

-------------------------------------------------------------------------------
-- 7. TC-GEOM : m3_geom (to_game_direction_all / entities_of / strip_port_markers)
-------------------------------------------------------------------------------
runcase("TC-GEOM.to_game_direction_all", function(chk)
  local bp = { blueprint = { blueprint = { entities = {
    { name = "assembling-machine-3", direction = 0 },
    { name = "transport-belt",       direction = 4 },
    { name = "assembling-machine-3", direction = 8 },
    { name = "transport-belt",       direction = 12 },
    { name = "pipe", direction = 0 },   -- no conversion needed, stays 0
  } } } }
  M3_GEOM.to_game_direction_all(bp)
  local e = bp.blueprint.blueprint.entities
  chk(e[1].direction == 0, "dir 0 -> " .. tostring(e[1].direction))
  chk(e[2].direction == 2, "dir 4 -> " .. tostring(e[2].direction))
  chk(e[3].direction == 4, "dir 8 -> " .. tostring(e[3].direction))
  chk(e[4].direction == 6, "dir 12 -> " .. tostring(e[4].direction))
  chk(e[5].direction == 0, "pipe dir 0 unchanged -> " .. tostring(e[5].direction))
end)

runcase("TC-GEOM.entities_of (three shapes)", function(chk)
  local full   = { blueprint = { blueprint = { entities = { { name = "a" } } } } }
  local layout = { blueprint = { entities = { { name = "b" } } } }
  local plain  = { entities = { { name = "c" } } }
  chk(M3_GEOM.entities_of(full)[1].name == "a", "full result shape failed")
  chk(M3_GEOM.entities_of(layout)[1].name == "b", "layout.blueprint shape failed")
  chk(M3_GEOM.entities_of(plain)[1].name == "c", "plain {entities} shape failed")
  chk(M3_GEOM.entities_of({ foo = 1 }) == nil, "non-entity shape should return nil")
end)

runcase("TC-GEOM.strip_port_markers (deep scan)", function(chk)
  local bp = { blueprint = { blueprint = { entities = {
    { name = "interpose-input-port",        tags = { interpose_item = "iron-plate" }, direction = 4 },
    { name = "interpose-output-port",       tags = { interpose_item = "copper-plate" }, direction = 4 },
    { name = "interpose-fluid-input-port",  tags = { interpose_item = "water" }, direction = 0 },
    { name = "interpose-fluid-output-port", tags = { interpose_item = "steam" }, direction = 0 },
    { name = "assembling-machine-3", direction = 4 },
  } } } }
  M3_GEOM.strip_port_markers(bp)  -- default tiers (no opts): belt=transport-belt, pipe=pipe
  local e = bp.blueprint.blueprint.entities

  -- recursive deep scan: no "interpose-" string anywhere
  local function deep_scan(t)
    if type(t) == "string" then return t:find("interpose%-") ~= nil end
    if type(t) == "table" then
      for k, v in pairs(t) do
        if deep_scan(k) or deep_scan(v) then return true end
      end
    end
    return false
  end
  chk(not deep_scan(e), "interpose- marker leaked after strip")

  -- names rewritten to real prototypes
  chk(e[1].name == "transport-belt", "input-port -> belt, got " .. tostring(e[1].name))
  chk(e[2].name == "transport-belt", "output-port -> belt, got " .. tostring(e[2].name))
  chk(e[3].name == "pipe", "fluid-input-port -> pipe, got " .. tostring(e[3].name))
  chk(e[4].name == "pipe", "fluid-output-port -> pipe, got " .. tostring(e[4].name))
  -- tags cleared
  chk(e[1].tags == nil, "tags not cleared on item port")
  chk(e[3].tags == nil, "tags not cleared on fluid port")
  -- item ports keep direction (needs_dir), fluid ports drop direction (plain pipe)
  chk(e[1].direction == 4, "item port direction preserved")
  chk(e[3].direction == nil, "fluid port direction dropped")
  chk(e[5].name == "assembling-machine-3", "non-port entity untouched")
end)

-------------------------------------------------------------------------------
-- 8. TC-STORE : m3_store round-trips
-------------------------------------------------------------------------------
runcase("TC-STORE.save/get_layout", function(chk)
  local layout = { blueprint = { blueprint = { entities = { { name = "x" } } } }, meta = {} }
  local h = M3_STORE.save_layout(layout)
  chk(type(h) == "number", "save_layout returned non-number handle")
  local got = M3_STORE.get_layout(h)
  chk(got == layout, "get_layout did not return the stored layout")
end)

runcase("TC-STORE.save/get_ghosts", function(chk)
  local list = { 11, 22, 33 }
  local h = M3_STORE.save_ghosts(list)
  chk(type(h) == "number", "save_ghosts returned non-number handle")
  local got = M3_STORE.get_ghosts(h)
  chk(got == list, "get_ghosts did not return the stored list")
  -- unknown handle -> nil
  chk(M3_STORE.get_layout(999999) == nil, "unknown layout handle should be nil")
  chk(M3_STORE.get_ghosts(999999) == nil, "unknown ghost handle should be nil")
end)

-------------------------------------------------------------------------------
-- 9. TC-HDL-01..04 : handler control flow + error codes (mocked engine)
-------------------------------------------------------------------------------
local ctx = { force = "player" }
local HDL_CHAIN = make_chain("processing-unit", {
  { recipe = "electronic-circuit", item = "electronic-circuit", rate = 1, machineType = "assembling-machine-3", machines = 10, craftingSpeed = 1.25 },
  { recipe = "sulfuric-acid",      item = "sulfuric-acid",      rate = 1, machineType = "chemical-plant",      machines = 3,  craftingSpeed = 1.0 },
})

-- Helper: call a handler and unpack the (ok, data, warn, err) pcall shape.
-- pcall(f, ...) returns (ok, data, warn, err); the handler itself returns (data, warnings, err).
local function call_handler(mod, req, c)
  local ok, data, warn, err = pcall(mod.handle, req, c)
  if not ok then
    -- handler raised a Lua error (should not happen for well-formed input) -> surface as E_INTERNAL
    return nil, nil, { code = "E_INTERNAL", _err = tostring(data) }
  end
  return data, warn, err
end

-- HDL-01: happy-path pipeline solve -> validate -> build_ghosts -> give_blueprint_item
runcase("TC-HDL-01.pipeline", function(chk)
  local surf = set_game(true)
  local d, w, e = call_handler(SOLVE_LAYOUT, { chain = HDL_CHAIN }, ctx)
  chk(e == nil and type(d) == "table", "solve_layout failed: " .. tostring(e and e.code))
  chk(type(d.handle) == "number", "solve_layout handle shape")
  local hid = d.handle

  local d2, w2, e2 = call_handler(VALIDATE_LAYOUT, { handle = hid }, ctx)
  chk(e2 == nil and type(d2) == "table", "validate_layout failed: " .. tostring(e2 and e2.code))
  chk(d2.valid == true, "validate_layout valid ~= true")

  local d3, w3, e3 = call_handler(BUILD_GHOSTS, { handle = hid }, ctx)
  chk(e3 == nil and type(d3) == "table", "build_ghosts failed: " .. tostring(e3 and e3.code))
  chk(type(d3.ghosts) == "number" and d3.ghosts > 0, "build_ghosts placed count <= 0")
  chk(#surf._calls == d3.ghosts, "create_entity calls " .. #surf._calls .. " ~= reported " .. tostring(d3.ghosts))
  -- a sink ghost for the voided byproduct must also have been created
  chk(#surf._calls >= 3 * 2 + 1, "expected main + sink ghost create_entity calls")

  local d4, w4, e4 = call_handler(GIVE_BLUEPRINT, { handle = hid }, ctx)
  chk(e4 == nil and type(d4) == "table", "give_blueprint_item failed: " .. tostring(e4 and e4.code))
  chk(type(d4.blueprint) == "string", "give_blueprint_item blueprint not a string")
  chk(d4.blueprint:sub(1, 1) == "0", "blueprint string missing version byte '0'")
end)

-- HDL-01: error propagation (engine.solve returns nil -> E_JOB_FAILED; downstream not created)
runcase("TC-HDL-01.error_propagation", function(chk)
  local saved = mock_engine.solve
  mock_engine.solve = function() return nil end
  local d, w, e = call_handler(SOLVE_LAYOUT, { chain = HDL_CHAIN }, ctx)
  mock_engine.solve = saved  -- restore for later cases
  chk(e ~= nil and e.code == "E_JOB_FAILED", "expected E_JOB_FAILED, got " .. tostring(e and e.code))
end)

-- Regression for the solve_layout fix: engine.problem.load returning (nil, errors) must yield
-- E_VALIDATION. (Old code captured the normalised problem, not the errors table, so it never fired.)
runcase("TC-HDL.problem_load_errors->E_VALIDATION", function(chk)
  local saved = mock_engine.problem.load
  mock_engine.problem.load = function() return nil, { "some-validation-issue" } end
  local d, w, e = call_handler(SOLVE_LAYOUT, { chain = HDL_CHAIN }, ctx)
  mock_engine.problem.load = saved  -- restore for later cases
  chk(e ~= nil and e.code == "E_VALIDATION",
    "expected E_VALIDATION when problem.load reports errors, got " .. tostring(e and e.code))
end)

-- HDL-02/03 (a)/(b): E_VALIDATION via Q6 overArea (area > 100x100)
runcase("TC-HDL-02/03.overArea->E_VALIDATION", function(chk)
  local big = {
    blueprint = { blueprint = { item = "blueprint", label = "big",
      entities = { { name = "assembling-machine-3", position = { x = 0, y = 0 } } } } },
    subfactories = { { id = "sf-1", recipe = "x", machine = "y", area = { { 0, 0 }, { 150, 150 } } } },
    sinks = {},
    meta = { area = { { 0, 0 }, { 150, 150 } }, tiers = { belt = "transport-belt", pipe = "pipe" }, fluid_entity = "pipe" },
  }
  local bid = M3_STORE.save_layout(big)
  local d, w, e = call_handler(VALIDATE_LAYOUT, { handle = bid }, ctx)
  chk(e ~= nil and e.code == "E_VALIDATION", "expected E_VALIDATION (overArea), got " .. tostring(e and e.code))
end)

-- HDL-02: bad handle / missing layout -> E_VALIDATION
runcase("TC-HDL-02.bad_handle->E_VALIDATION", function(chk)
  local d, w, e = call_handler(VALIDATE_LAYOUT, { handle = "not-a-number" }, ctx)
  chk(e ~= nil and e.code == "E_VALIDATION", "expected E_VALIDATION (bad handle), got " .. tostring(e and e.code))
  local d2, w2, e2 = call_handler(BUILD_GHOSTS, { handle = 123456 }, ctx)
  chk(e2 ~= nil and e2.code == "E_VALIDATION", "expected E_VALIDATION (missing layout), got " .. tostring(e2 and e2.code))
end)

-- HDL-04: build_ghosts mode "build" -> E_MODE_DISABLED
runcase("TC-HDL-04.mode_build->E_MODE_DISABLED", function(chk)
  local d, w, e = call_handler(BUILD_GHOSTS, { handle = 1, mode = "build" }, ctx)
  chk(e ~= nil and e.code == "E_MODE_DISABLED", "expected E_MODE_DISABLED, got " .. tostring(e and e.code))
end)

-- HDL-03 (c): "no player" is now the HEADLESS MODE, not an error.
-- This is the SAME 20th slot as the original suite; only its assertion follows
-- the intentional behaviour change (M3 QA precondition). All other 19 cases
-- are byte-for-byte unchanged. See TC-HL-02 for the dedicated new coverage.
runcase("TC-HDL-03/04.no_player->headless_degrade", function(chk)
  set_game(false)  -- empty players (max_players=0 headless)
  local d, w, e = call_handler(GIVE_BLUEPRINT, { handle = 1 }, ctx)
  chk(e == nil, "headless give_blueprint_item must NOT error, got " .. tostring(e and e.code))
  chk(type(d) == "table" and type(d.blueprint) == "string", "headless: data.blueprint missing")
  chk(d.headless == true, "headless marker missing")
  set_game(true)   -- restore for safety
end)

-------------------------------------------------------------------------------
-- 10. TC-SA-01 : SA surface gate (dispatch, mocked _G.script)
-------------------------------------------------------------------------------
runcase("TC-SA-01.write_tools->E_SURFACE_DISABLED", function(chk)
  _G.script = { active_mods = { ["space-age"] = true } }
  local write_tools = { "solve_layout", "validate_layout", "build_ghosts", "give_blueprint_item" }
  for _, tool in ipairs(write_tools) do
    local env = JSON.decode(DISPATCH.run(JSON.encode({ tool = tool, requestId = "t", ctx = {} })))
    chk(env.ok == false, tool .. ": expected rejection (ok=false)")
    chk(env.error and env.error.code == "E_SURFACE_DISABLED",
      tool .. ": expected E_SURFACE_DISABLED, got " .. tostring(env.error and env.error.code))
  end
end)

runcase("TC-SA-01.read_tools NOT rejected", function(chk)
  _G.script = { active_mods = { ["space-age"] = true } }
  -- list_prototypes is a read tool; under SA it must NOT return E_SURFACE_DISABLED
  -- (it will fall through to its own error since prototypes are absent offline, but that is fine).
  local env = JSON.decode(DISPATCH.run(JSON.encode({ tool = "list_prototypes", requestId = "t", ctx = {} })))
  chk(not (env.error and env.error.code == "E_SURFACE_DISABLED"),
    "read tool must NOT be rejected with E_SURFACE_DISABLED (got " .. tostring(env.error and env.error.code) .. ")")
end)

runcase("TC-SA-01.no_SA_passes_gate", function(chk)
  _G.script = { active_mods = {} }  -- not space-age
  local env = JSON.decode(DISPATCH.run(JSON.encode({ tool = "solve_layout", requestId = "t", ctx = {} })))
  -- without SA, the gate is open; the call proceeds to solve (which will fail for other reasons,
  -- but crucially it is NOT E_SURFACE_DISABLED).
  chk(not (env.error and env.error.code == "E_SURFACE_DISABLED"),
    "without SA, must NOT be E_SURFACE_DISABLED (got " .. tostring(env.error and env.error.code) .. ")")
end)

-------------------------------------------------------------------------------
-- 11. TC-CODEC-01 : blueprint_string codec reversible (REAL offline-capable module)
-------------------------------------------------------------------------------
runcase("TC-CODEC-01.encode_decode_roundtrip", function(chk)
  local bp = JSON.object({
    blueprint = JSON.object({
      item = "blueprint", label = "m3-test",
      entities = JSON.array({
        JSON.object({ name = "assembling-machine-3", position = JSON.object({ x = 1, y = 2 }), direction = 2, entity_number = 1 }),
        JSON.object({ name = "transport-belt",       position = JSON.object({ x = 3, y = 4 }), direction = 2, entity_number = 2 }),
        JSON.object({ name = "pipe",                 position = JSON.object({ x = 5, y = 6 }), direction = 0, entity_number = 3 }),
      }),
    }),
  })
  local str = CODEC.encode(JSON.encode(bp))
  chk(type(str) == "string" and str:sub(1, 1) == "0", "codec.encode: expected '0'-prefixed string")

  local txt = CODEC.decode(str)
  chk(type(txt) == "string", "codec.decode: expected json text")
  local okd, tbl = pcall(JSON.decode, txt)
  chk(okd and type(tbl) == "table", "decode produced invalid json")

  local function norm(ents)
    local t = {}
    for _, e in ipairs(ents or {}) do
      t[#t + 1] = string.format("%s@%s,%s|dir=%s",
        e.name or "?", tostring(e.position and e.position.x), tostring(e.position and e.position.y),
        tostring(e.direction))
    end
    table.sort(t)
    return t
  end
  local a = norm(bp.blueprint.entities)
  local b = norm(tbl.blueprint and tbl.blueprint.entities)
  chk(#a == #b, "entity count mismatch after roundtrip (" .. #a .. " vs " .. #b .. ")")
  for i = 1, #a do
    chk(a[i] == b[i], "entity mismatch @" .. i .. ": " .. a[i] .. " vs " .. b[i])
  end
end)

-------------------------------------------------------------------------------
-- 11b. TC-HL-01..07 : headless (no player) degradation, clear_ghosts rollback,
--                     Q5 file channel.  All offline, no Factorio process.
-------------------------------------------------------------------------------
local function dispatch_call(tool, params)
  local req = { tool = tool, requestId = "hl", ctx = {} }
  for k, v in pairs(params or {}) do req[k] = v end
  return JSON.decode(DISPATCH.run(JSON.encode(req)))
end

local function headless_solve(chk)
  local d, _, e = call_handler(SOLVE_LAYOUT, { chain = HDL_CHAIN }, ctx)
  chk(e == nil and type(d) == "table" and type(d.handle) == "number",
      "headless solve_layout failed: " .. tostring(e and e.code))
  return d.handle
end

-- (a) no player -> build_ghosts still creates entity-ghosts, headless=true
runcase("TC-HL-01.build_ghosts_headless", function(chk)
  _G.script = { active_mods = {} }
  local hid = headless_solve(chk)
  -- The composer re-tiles entity positions, so verify the offset by building the
  -- SAME stored handle twice with two different req.position values (deepcopy
  -- guarantees the stored layout is not mutated between calls).
  local surf0 = set_game(false)                      -- game.players = {}
  local bd0, _, be0 = call_handler(BUILD_GHOSTS,
    { handle = hid, position = { x = 0, y = 0 } }, ctx)
  chk(be0 == nil and bd0 ~= nil and #surf0._calls > 0, "baseline build failed")
  local surf = set_game(false)                       -- fresh surface, still headless
  local d, _, e = call_handler(BUILD_GHOSTS,
    { handle = hid, position = { x = 10, y = 20 } }, ctx)
  chk(e == nil, "headless build_ghosts must not error (was E_NO_PLAYER): " .. tostring(e and e.code))
  chk(type(d) == "table", "headless build_ghosts returned no data")
  chk(d.headless == true, "headless=true marker missing")
  chk(type(d.ghosts) == "number" and d.ghosts > 0, "no ghosts placed")
  chk(#surf._calls == d.ghosts, "create_entity calls ~= reported ghosts")
  chk(type(d.ghostRefs) == "table" and d.ghostRefs.kind == "handle"
      and type(d.ghostRefs.id) == "number", "ghostRefs handle shape")
  chk(type(d.undo) == "table" and d.undo.rollback == "clear_ghosts", "undo channel missing")
  -- ordering invariant: no port markers leaked, directions converted 4 -> 2, force "player"
  local saw_belt_dir2 = false
  for _, spec in ipairs(surf._calls) do
    chk(spec.name == "entity-ghost", "created something that is not an entity-ghost")
    chk(spec.force == "player", "headless force must be the string 'player'")
    chk(type(spec.inner_name) == "string" and spec.inner_name:find("interpose%-") == nil,
        "port marker leaked into create_entity")
    if spec.inner_name == "transport-belt" and spec.direction == 2 then saw_belt_dir2 = true end
  end
  chk(saw_belt_dir2, "to_game_direction_all not applied (no belt with direction 2)")
  chk(#surf._calls == #surf0._calls, "two builds of one handle produced different ghost counts")
  local dx = surf._calls[1].position.x - surf0._calls[1].position.x
  local dy = surf._calls[1].position.y - surf0._calls[1].position.y
  chk(dx == 10 and dy == 20,
      "req.position offset not applied (dx=" .. tostring(dx) .. ",dy=" .. tostring(dy) .. ")")
  -- real entity refs must be stored for clear_ghosts
  chk(#(M3_STORE.get_ghost_refs(d.ghostRefs.id) or {}) == d.ghosts,
      "live ghost refs not stored under ghostRefs handle")
end)

-- (b) no player -> give_blueprint_item returns data.blueprint, import_stack skipped
runcase("TC-HL-02.give_blueprint_item_headless", function(chk)
  set_game(false)
  local hid = headless_solve(chk)
  local before = import_calls
  local d, w, e = call_handler(GIVE_BLUEPRINT, { handle = hid }, ctx)
  chk(e == nil, "headless give_blueprint_item must not error: " .. tostring(e and e.code))
  chk(type(d) == "table" and type(d.blueprint) == "string", "data.blueprint missing")
  chk(d.blueprint:sub(1, 1) == "0", "blueprint string missing version byte")
  chk(d.headless == true, "headless=true marker missing")
  chk(import_calls == before, "cursor_stack.import_stack must be SKIPPED in headless")
  chk(type(w) == "table" and w[1] and w[1].code == "W_NO_PLAYER_HEADLESS",
      "W_NO_PLAYER_HEADLESS warning missing")
end)

-- (c) clear_ghosts rollback + idempotency (TC-RT-ROLL-01 offline twin)
runcase("TC-HL-03.clear_ghosts_rollback_idempotent", function(chk)
  local surf = set_game(false)
  _G.script = { active_mods = {} }
  local hid = headless_solve(chk)
  local bd, _, be = call_handler(BUILD_GHOSTS, { handle = hid }, ctx)
  chk(be == nil and type(bd) == "table", "headless build_ghosts failed")
  local placed, gref = bd.ghosts, bd.ghostRefs
  local valid_before = 0
  for _, ent in ipairs(surf._ents) do if ent.valid then valid_before = valid_before + 1 end end
  chk(valid_before == placed, "not all ghosts were materialised")

  local env = dispatch_call("clear_ghosts", { ghostRefs = gref })
  chk(env.ok == true, "clear_ghosts ok=false: " .. tostring(env.error and env.error.code))
  local cd = env.data or {}
  chk(cd.cleared == placed, "cleared " .. tostring(cd.cleared) .. " ~= placed " .. tostring(placed))
  chk(cd.destroyed == placed, "destroyed ~= placed (QA TC-RT-ROLL-01)")
  chk(cd.remaining == 0 and cd.verified == true, "remaining/verified wrong")
  chk(type(cd.survivors) == "table" and #cd.survivors == 0, "survivors not empty")
  chk(cd.missing == 0, "first clear reported missing refs")
  chk(cd.skipped == 0, "real buildings were skipped unexpectedly")
  local valid_after = 0
  for _, ent in ipairs(surf._ents) do if ent.valid then valid_after = valid_after + 1 end end
  chk(valid_after == 0, "ghosts still alive after clear_ghosts")

  -- 2nd call: idempotent, honest counts, no E_INTERNAL
  local env2 = dispatch_call("clear_ghosts", { ghostRefs = gref })
  chk(env2.ok == true, "2nd clear must be ok=true (idempotent): " .. tostring(env2.error and env2.error.code))
  chk(env2.data.cleared == 0 and env2.data.destroyed == 0, "2nd clear must destroy nothing")
  chk(env2.data.missing == placed, "2nd clear must report already-gone refs as missing")
  chk(env2.data.remaining == 0 and env2.data.verified == true, "2nd clear not verified")

  -- unknown handle: safe no-op, must NOT wipe the area
  local env3 = dispatch_call("clear_ghosts",
    { ghostRefs = { kind = "handle", id = 999999 }, area = { { -300, -300 }, { 400, 400 } } })
  chk(env3.ok == true, "unknown handle must be safe: " .. tostring(env3.error and env3.error.code))
  chk(env3.data.cleared == 0 and env3.data.missing == 0, "unknown handle must clear nothing")
  chk(type(env3.warnings) == "table" and env3.warnings[1].code == "W_CLEAR_GHOSTS_HANDLE_NOT_FOUND",
      "W_CLEAR_GHOSTS_HANDLE_NOT_FOUND missing")
end)

-- (d) clear_ghosts is a WRITE tool: SA mock must return E_SURFACE_DISABLED
runcase("TC-HL-04.clear_ghosts_SA_gate", function(chk)
  set_game(false)
  _G.script = { active_mods = { ["space-age"] = true } }
  local env = dispatch_call("clear_ghosts", { ghostRefs = { kind = "handle", id = 1 } })
  chk(env.ok == false, "SA must refuse clear_ghosts (ok=false)")
  chk(env.error and env.error.code == "E_SURFACE_DISABLED",
      "expected E_SURFACE_DISABLED, got " .. tostring(env.error and env.error.code))
  -- on a base save the route IS registered (the old defect was a missing ROUTES entry)
  _G.script = { active_mods = {} }
  local env2 = dispatch_call("clear_ghosts", { ghostRefs = { kind = "handle", id = 999999 } })
  chk(env2.ok == true, "base-save route not registered: " .. tostring(env2.error and env2.error.code))
  chk(env2.data.cleared == 0, "base-save unknown handle must be a safe no-op")
end)

-- (e) read-only tool must not refuse on a headless server
runcase("TC-HL-05.read_library_headless", function(chk)
  set_game(false)
  local d, w, e = READ_LIBRARY.handle_library(
    { include = { library = true, inventory = true, cursor = true } }, ctx)
  chk(e == nil, "read_blueprint_library refused on headless: " .. tostring(e and e.code))
  chk(d.headless == true, "headless marker missing")
  chk(#d.records == 0 and d.counts.library == 0, "headless library must be a faithful empty set")
  chk(type(w) == "table" and w[1].code == "W_NO_PLAYER_HEADLESS", "warning missing")
  -- under SA the read tool stays allowed AND still carries W_SPACE_AGE_ACTIVE
  _G.script = { active_mods = { ["space-age"] = true } }
  local env = dispatch_call("read_blueprint_library", { include = {} })
  chk(env.ok == true and not (env.error and env.error.code == "E_SURFACE_DISABLED"),
      "read tool wrongly refused by SA gate")
  chk(env.data.headless == true, "SA read lost the headless marker")
  local has_sa = false
  for _, x in ipairs(env.warnings or {}) do
    if x.code == "W_SPACE_AGE_ACTIVE" then has_sa = true end
  end
  chk(has_sa, "W_SPACE_AGE_ACTIVE missing on SA read")
  _G.script = { active_mods = {} }
  set_game(true)
end)

-- (f) Q5 >4KB: flat script-output path, explicit failure (no silent E_PAYLOAD_TOO_LARGE)
runcase("TC-HL-06.q5_file_channel", function(chk)
  set_game(false)
  local function noisy(n)
    local t = {}
    for i = 1, n do t[#t + 1] = string.char(math.random(33, 126)) end
    return table.concat(t)
  end
  math.randomseed(20261114)
  local ents = {}
  for i = 1, 80 do
    ents[#ents + 1] = {
      name = "assembling-machine-3", entity_number = i, direction = 4,
      position = { x = (i % 20) * 3, y = math.floor(i / 20) * 3 },
      tags = { note = noisy(160) },
    }
  end
  local big = {
    blueprint = { blueprint = { item = "blueprint", label = "M3-Q5-" .. noisy(200), entities = ents } },
    sinks = {}, meta = { tiers = { belt = "transport-belt", pipe = "pipe" }, fluid_entity = "pipe" },
  }
  local hid = M3_STORE.save_layout(big)

  files_written = {}
  write_file_fail = false
  local d, _, e = call_handler(GIVE_BLUEPRINT, { handle = hid }, ctx)
  chk(e == nil, "Q5 >4KB failed: " .. tostring(e and e.code))
  chk(type(d) == "table" and type(d.file) == "string", "Q5 file channel missing")
  chk(d.bytes > 4096, "fixture did not exceed 4KB (bytes=" .. tostring(d.bytes) .. ")")
  chk(d.headless == true, "headless marker missing on file channel")
  chk(#files_written == 1, "expected exactly one write_file call, got " .. #files_written)
  local fw = files_written[1] or {}
  chk(type(fw.name) == "string" and fw.name:find("/", 1, true) == nil,
      "Q5 path must be FLAT in script-output root, got " .. tostring(fw.name))
  chk(fw.append == false, "append must be false (old bug: player.index passed as append)")
  chk(type(fw.data) == "string" and fw.data:sub(1, 1) == "0", "file content is not the blueprint string")

  files_written = {}
  write_file_fail = true
  local d2, w2, e2 = call_handler(GIVE_BLUEPRINT, { handle = hid }, ctx)
  write_file_fail = false
  chk(e2 ~= nil and e2.code == "E_FILE_WRITE_FAILED",
      "explicit write failure expected, got " .. tostring(e2 and e2.code))
  chk(e2.code ~= "E_PAYLOAD_TOO_LARGE", "must NOT silently degrade to E_PAYLOAD_TOO_LARGE")
  chk(type(w2) == "table" and w2[1].code == "W_Q5_FILE_WRITE_FAILED",
      "W_Q5_FILE_WRITE_FAILED message missing")
end)

-- (g) regression guard: WITH a player, the original behaviour is untouched
runcase("TC-HL-07.player_path_unchanged", function(chk)
  local surf = set_game(true)
  local hid = headless_solve(chk)
  local before = import_calls
  local d, _, e = call_handler(GIVE_BLUEPRINT, { handle = hid }, ctx)
  chk(e == nil and type(d.blueprint) == "string", "with-player give_blueprint_item regressed")
  chk(d.headless == false, "headless must be false when a player exists")
  chk(import_calls == before + 1, "import_stack must STILL be called with a player")
  local bd, _, be = call_handler(BUILD_GHOSTS, { handle = hid }, ctx)
  chk(be == nil and bd.headless == false, "with-player build_ghosts regressed")
  chk(surf._calls[1].force == game_player.force, "with-player force selection changed")
end)

-- (h) Factorio 2.x LuaObject convention: methods bound WITHOUT self (dot-call).
--     The harness mocks above use the plain-Lua colon convention; this case uses
--     dot-only bound closures so both real-game and mock conventions are covered.
runcase("TC-HL-08.factorio_dot_call_convention", function(chk)
  _G.script = { active_mods = {} }
  local calls, ents = {}, {}
  local surf = {
    create_entity = function(spec)                   -- NO self parameter
      calls[#calls + 1] = spec
      local e = { unit_number = #calls, name = spec.name, valid = true }
      e.destroy = function()                         -- bound closure, NO self
        if not e.valid then return false end
        e.valid = false
        return true
      end
      ents[#ents + 1] = e
      return e
    end,
    find_entities_filtered = function(filter) return ents end,
  }
  _G.game = {
    players = {},
    get_surface = function() return surf end,
    get_player = function() return nil end,
    get_entity_by_unit_number = function(un) return ents[un] end,
  }
  local hid = M3_STORE.save_layout({
    blueprint = { blueprint = { item = "blueprint", label = "dot", entities = {
      { name = "assembling-machine-3", position = { x = 1, y = 1 }, direction = 4, entity_number = 1 },
      { name = "transport-belt",       position = { x = 3, y = 1 }, direction = 4, entity_number = 2 },
    } } },
    sinks = {}, meta = { tiers = { belt = "transport-belt", pipe = "pipe" }, fluid_entity = "pipe" },
  })
  local bd, _, be = call_handler(BUILD_GHOSTS, { handle = hid }, ctx)
  chk(be == nil and type(bd) == "table" and bd.ghosts == 2,
      "dot-only create_entity failed: " .. tostring(be and be.code))
  chk(bd.headless == true, "headless marker missing on dot-only path")
  local env = dispatch_call("clear_ghosts", { ghostRefs = bd.ghostRefs })
  chk(env.ok == true and env.data.cleared == 2 and env.data.remaining == 0,
      "dot-only destroy failed: " .. tostring(env.error and env.error.code))
  local alive = 0
  for _, e in ipairs(ents) do if e.valid then alive = alive + 1 end end
  chk(alive == 0, "ghosts survived dot-only destroy")
end)

-- (i) area fallback is DESTRUCTIVE and must require an explicit opt-in.
--     QA incident: the old live script passed {"ghostRefs":{}, "area":AREA_CLEAR}
--     while clear_ghosts was unregistered; once implemented that would have wiped
--     every ghost in the shared test save.
runcase("TC-HL-09.area_fallback_requires_opt_in", function(chk)
  _G.script = { active_mods = {} }
  local surf = set_game(false)
  local hid = headless_solve(chk)
  local bd, _, be = call_handler(BUILD_GHOSTS, { handle = hid }, ctx)
  chk(be == nil and type(bd) == "table" and bd.ghosts > 0, "setup build failed")
  local placed = bd.ghosts
  local AREA = { { -300, -300 }, { 400, 400 } }

  local function alive_count()
    local n = 0
    for _, e in ipairs(surf._ents) do if e.valid then n = n + 1 end end
    return n
  end

  -- 1) no handle + area, NO opt-in -> safe no-op, nothing destroyed
  local env = dispatch_call("clear_ghosts", { area = AREA })
  chk(env.ok == true, "no-opt-in area call must be ok=true: " .. tostring(env.error and env.error.code))
  chk(env.data.cleared == 0 and env.data.destroyed == 0, "area fallback destroyed ghosts WITHOUT opt-in")
  chk(alive_count() == placed, "ghosts were wiped without opt-in")
  chk(type(env.warnings) == "table" and env.warnings[1].code == "W_AREA_CLEAR_REQUIRES_OPT_IN",
      "W_AREA_CLEAR_REQUIRES_OPT_IN missing")

  -- 2) stale/unknown handle + area + opt-in -> still MUST NOT fall through to area
  local env3 = dispatch_call("clear_ghosts", {
    ghostRefs = { kind = "handle", id = 999999 }, area = AREA, allowAreaClear = true,
  })
  chk(env3.ok == true and env3.data.cleared == 0 and env3.data.missing == 0,
      "unknown handle must never fall through to area")
  chk(alive_count() == placed, "unknown handle wiped ghosts despite opt-in")

  -- 3) explicit opt-in with no handle -> the area clear really happens
  local env2 = dispatch_call("clear_ghosts", { area = AREA, allowAreaClear = true })
  chk(env2.ok == true, "opt-in area clear failed: " .. tostring(env2.error and env2.error.code))
  chk(env2.data.cleared == placed and env2.data.remaining == 0,
      "opt-in area clear destroyed " .. tostring(env2.data.cleared) .. " ~= " .. tostring(placed))
  chk(alive_count() == 0, "opt-in area clear left ghosts alive")
end)

-------------------------------------------------------------------------------
-- 12. Summary + exit code
-------------------------------------------------------------------------------
local pass_n, fail_n = 0, 0
for _, r in ipairs(results) do
  if r.ok then pass_n = pass_n + 1 else fail_n = fail_n + 1 end
end
print("")
print(string.format("RESULT: PASS=%d FAIL=%d TOTAL=%d", pass_n, fail_n, #results))
if fail_n > 0 then
  print("FAILED CASES:")
  for _, r in ipairs(results) do
    if not r.ok then print("  - " .. r.id .. "  ::  " .. r.msg) end
  end
  os.exit(1)
else
  os.exit(0)
end
