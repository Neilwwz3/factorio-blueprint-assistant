--- PoC-A offline acceptance checks (Lua 5.2, run from the poc0-interop root):
---   tools/lua524/lua52.exe pocA/check.lua
--- Asserts requirement.lua against hand-computed expectations for the 5 in-game test
--- blueprints (factorio-data/script-output/poca/*.txt, produced by poc0-smoke poca_run).
--- Exit 0 = all pass; exit 1 = any fail (details on stdout).
package.path = "pocA/?.lua;mods/poc0-smoke_0.1.0/?.lua;" .. package.path

local req = require("requirement")
local json = require("cli.json")

local ROOT = "factorio-data/script-output/poca/"
local PACK = "factorio-data/script-output/poc0/live-pack.json"

local function read_all(path)
  local f, err = io.open(path, "rb")
  if not f then
    io.stderr:write("cannot open " .. path .. ": " .. tostring(err) .. "\n")
    os.exit(1)
  end
  local data = f:read("*a")
  f:close()
  return data
end

local pack = json.decode(read_all(PACK))

local pass, fail = 0, 0
local function check(case, name, ok, detail)
  if ok then
    pass = pass + 1
    print(string.format("PASS  %-28s %s", case, name))
  else
    fail = fail + 1
    print(string.format("FAIL  %-28s %s  [%s]", case, name, detail or ""))
  end
end

local EPS = 1e-9
local function num_eq(a, b)
  return a ~= nil and b ~= nil and math.abs(a - b) < EPS
end

-- expect items[name].field == value
local function expect_item(case, t, name, field, value)
  local row = t.items[name]
  local got = row and row[field]
  check(case, name .. "." .. field, num_eq(got, value), string.format("got %s want %s", tostring(got), tostring(value)))
end

local function expect_meta(case, t, field, value)
  local got = t.meta[field]
  if type(value) == "table" then
    local ok = true
    local parts = {}
    for k, v in pairs(value) do
      parts[#parts + 1] = k .. "=" .. tostring(v)
      if type(got) ~= "table" or not num_eq(got[k], v) then
        ok = false
      end
    end
    if type(got) == "table" then
      for k in pairs(got) do
        if value[k] == nil then
          ok = false
          parts[#parts + 1] = "extra:" .. k
        end
      end
    end
    check(case, "meta." .. field, ok, table.concat(parts, " "))
  else
    check(case, "meta." .. field, num_eq(got, value), string.format("got %s want %s", tostring(got), tostring(value)))
  end
end

local function has_name(list, name)
  for _, row in ipairs(list) do
    if row.item == name then
      return row
    end
  end
end

local function expect_req(case, t, name, gross, net)
  local row = has_name(t.requirements, name)
  local ok = row and num_eq(row.gross, gross) and num_eq(row.net, net)
  check(case, "requirements[" .. name .. "]", ok,
    row and string.format("gross=%s net=%s want gross=%s net=%s", tostring(row.gross), tostring(row.net), tostring(gross), tostring(net))
      or "missing")
end

local function expect_out(case, t, name, surplus)
  local row = has_name(t.outputs, name)
  local ok = row and num_eq(row.surplus, surplus)
  check(case, "outputs[" .. name .. "]", ok,
    row and string.format("surplus=%s want %s", tostring(row.surplus), tostring(surplus)) or "missing")
end

local function expect_absent_req(case, t, name)
  check(case, "requirements has no " .. name, has_name(t.requirements, name) == nil, "unexpectedly present (★ gap must be 0)")
end

local function expect_ports(case, t, kind, want)
  local got = t.declared_ports and t.declared_ports[kind] or {}
  local ok = #got == #want
  for _, w in ipairs(want) do
    local found = false
    for _, g in ipairs(got) do
      if g == w then
        found = true
      end
    end
    if not found then
      ok = false
    end
  end
  check(case, "declared_ports." .. kind, ok,
    string.format("got [%s] want [%s]", table.concat(got, ","), table.concat(want, ",")))
end

local function analyze_file(case, opts)
  local s = read_all(ROOT .. case .. ".txt"):gsub("%s+$", "")
  local t, err = req.analyze_string(s, pack, opts)
  if not t then
    check(case, "analyze_string", false, tostring(err))
    return nil
  end
  check(case, "analyze_string", true)
  return t
end

-- analyze an existing case file under a different check label (for stock/capacity variants)
local function analyze_variant(label, file, opts)
  local s = read_all(ROOT .. file .. ".txt"):gsub("%s+$", "")
  local t, err = req.analyze_string(s, pack, opts)
  if not t then
    check(label, "analyze_string", false, tostring(err))
    return nil
  end
  check(label, "analyze_string", true)
  return t
end

-- ---------------------------------------------------------------- circuits
-- 3x copper-cable (1 copper-plate -> 2 cable) + 3x electronic-circuit (3 cable + 1 iron -> 1 circuit)
do
  local case = "circuits"
  local t = analyze_file(case)
  if t then
    expect_meta(case, t, "entity_count", 114)
    expect_meta(case, t, "machine_count", 6)
    expect_meta(case, t, "machines_by_recipe", { ["copper-cable"] = 3, ["electronic-circuit"] = 3 })
    expect_item(case, t, "copper-plate", "consumed", 3)
    expect_item(case, t, "copper-plate", "net", 3)
    expect_item(case, t, "copper-cable", "consumed", 9)
    expect_item(case, t, "copper-cable", "produced", 6)
    expect_item(case, t, "copper-cable", "net", 3) -- overbuild artifact of 3x cable feeding only 3x circuits
    expect_item(case, t, "copper-cable", "gross", 9)
    expect_item(case, t, "iron-plate", "consumed", 3)
    expect_item(case, t, "iron-plate", "net", 3)
    expect_item(case, t, "electronic-circuit", "produced", 3)
    expect_item(case, t, "electronic-circuit", "net", 0)
    expect_req(case, t, "copper-plate", 3, 3)
    expect_req(case, t, "copper-cable", 9, 3)
    expect_req(case, t, "iron-plate", 3, 3)
    expect_out(case, t, "electronic-circuit", 3)
    expect_ports(case, t, "inputs", { "copper-plate", "iron-plate" })
    expect_ports(case, t, "outputs", { "electronic-circuit" })
  end

  -- 口径2 net_vs_stock: stock copper-plate 1, iron-plate 5
  local ts = analyze_variant("circuits+stock", "circuits", { stock = { ["copper-plate"] = 1, ["iron-plate"] = 5 } })
  if ts then
    expect_item(case, ts, "copper-plate", "net_vs_stock", 2) -- 3-1
    expect_item(case, ts, "iron-plate", "net_vs_stock", 0) -- max(0, 3-5)
    expect_item(case, ts, "copper-cable", "net_vs_stock", 3) -- no stock
    -- 口径3 net_vs_capacity with capacity interface returning 0 == net
    expect_item(case, ts, "copper-plate", "net_vs_capacity", 3)
  end
end

-- ---------------------------------------------------------------- fluid-plastic
-- 1x plastic-bar (20 petroleum-gas + 1 coal -> 2 plastic-bar)
do
  local case = "fluid-plastic"
  local t = analyze_file(case)
  if t then
    expect_meta(case, t, "machine_count", 1)
    expect_meta(case, t, "machines_by_recipe", { ["plastic-bar"] = 1 })
    expect_item(case, t, "coal", "consumed", 1)
    expect_item(case, t, "coal", "net", 1)
    expect_item(case, t, "petroleum-gas", "consumed", 20)
    expect_item(case, t, "petroleum-gas", "net", 20)
    expect_item(case, t, "plastic-bar", "produced", 2)
    expect_item(case, t, "plastic-bar", "net", 0)
    expect_req(case, t, "coal", 1, 1)
    expect_req(case, t, "petroleum-gas", 20, 20)
    expect_out(case, t, "plastic-bar", 2)
    expect_ports(case, t, "inputs", { "coal", "petroleum-gas" })
    expect_ports(case, t, "outputs", { "plastic-bar" })
  end
end

-- ------------------------------------------------- product-also-intermediate (★)
-- 3x copper-cable + 2x electronic-circuit: cable 6 in == 6 out -> gap 0, must NOT build a subfactory
do
  local case = "product-also-intermediate"
  local t = analyze_file(case)
  if t then
    expect_meta(case, t, "machine_count", 5)
    expect_item(case, t, "copper-cable", "consumed", 6)
    expect_item(case, t, "copper-cable", "produced", 6)
    expect_item(case, t, "copper-cable", "net", 0)
    check(case, "copper-cable.balanced", t.items["copper-cable"].balanced == true, "want balanced=true")
    check(case, "copper-cable.closed_loop", t.items["copper-cable"].closed_loop == true, "want closed_loop=true")
    expect_absent_req(case, t, "copper-cable") -- ★ rule
    expect_item(case, t, "copper-plate", "net", 3)
    expect_item(case, t, "iron-plate", "net", 2)
    expect_item(case, t, "electronic-circuit", "produced", 2)
    expect_req(case, t, "copper-plate", 3, 3)
    expect_req(case, t, "iron-plate", 2, 2)
    expect_out(case, t, "electronic-circuit", 2)
  end
end

-- ------------------------------------------------------------ three-ingredients
-- 1x each: cable, gear (2 iron -> 1), circuit (3 cable + 1 iron -> 1), inserter (1 circuit + 1 gear + 1 iron -> 1)
do
  local case = "three-ingredients"
  local t = analyze_file(case)
  if t then
    expect_meta(case, t, "machine_count", 4)
    expect_item(case, t, "copper-plate", "consumed", 1)
    expect_item(case, t, "copper-plate", "net", 1)
    expect_item(case, t, "copper-cable", "consumed", 3)
    expect_item(case, t, "copper-cable", "produced", 2)
    expect_item(case, t, "copper-cable", "net", 1)
    expect_item(case, t, "iron-plate", "consumed", 4) -- gear 2 + circuit 1 + inserter 1
    expect_item(case, t, "iron-plate", "net", 4)
    expect_item(case, t, "iron-gear-wheel", "consumed", 1)
    expect_item(case, t, "iron-gear-wheel", "produced", 1)
    expect_item(case, t, "iron-gear-wheel", "net", 0) -- ★
    expect_absent_req(case, t, "iron-gear-wheel")
    expect_item(case, t, "electronic-circuit", "consumed", 1)
    expect_item(case, t, "electronic-circuit", "produced", 1)
    expect_item(case, t, "electronic-circuit", "net", 0) -- ★
    expect_absent_req(case, t, "electronic-circuit")
    expect_req(case, t, "copper-plate", 1, 1)
    expect_req(case, t, "copper-cable", 3, 1)
    expect_req(case, t, "iron-plate", 4, 4)
    expect_out(case, t, "inserter", 1)
    expect_ports(case, t, "inputs", { "copper-plate", "iron-plate" })
    expect_ports(case, t, "outputs", { "inserter" })
  end
end

-- ------------------------------------------------------------- smelt-circuits
-- 2x cable + 2x circuit + 10x stone-furnace WITHOUT recipe (blueprints never carry furnace recipes)
do
  local case = "smelt-circuits"
  local t = analyze_file(case)
  if t then
    expect_meta(case, t, "machine_count", 4) -- only attributed machines
    expect_meta(case, t, "unattributed_machines", { ["stone-furnace"] = 10 })
    check(case, "warning unattributed", #(t.meta.warnings or {}) > 0, "want warning")
    expect_item(case, t, "copper-plate", "net", 2)
    expect_item(case, t, "copper-cable", "consumed", 6)
    expect_item(case, t, "copper-cable", "produced", 4)
    expect_item(case, t, "copper-cable", "net", 2)
    expect_item(case, t, "iron-plate", "net", 2)
    expect_out(case, t, "electronic-circuit", 2)
    -- known limitation: recipe-only model demands plates, not ore (furnace flows unattributed)
    check(case, "limitation: no copper-ore demand from furnaces", t.items["copper-ore"] == nil, "unexpected copper-ore item")
  end
end

print(string.format("== check summary: %d pass, %d fail ==", pass, fail))
os.exit(fail == 0 and 0 or 1)
