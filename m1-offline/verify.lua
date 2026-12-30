--- M1 适配层验证脚本（从 poc0-interop 根运行；本脚本允许 io/os）。
---   tools/lua524/lua52.exe m1-offline/verify.lua 2>&1 | tee out/m1-offline-verify-stdout.txt
--- 对 poca/*.txt 5 张真实蓝图各跑一次，打印契约 §3.6 形状的输出并断言：
---   (a) 所有 camelCase 字段存在、snake_case 已消除
---   (b) 公式 gross/net/netVsStock/netVsCapacity 正确（含 stock 变体）
---   (c) ★ 闭环 net=0 不进 requirements
---   (d) closedLoopItems / unresolved 结构化正确（含合成用例）
---   (e) declared_ports 不在对外输出、但源表仍保留
---   (f) PoC-A 87 断言仍全绿（io.popen 调 pocA/check.lua）
package.path = "pocA/?.lua;m1-offline/?.lua;mods/poc0-smoke_0.1.0/?.lua;" .. package.path

local req = require("requirement")
local adapter = require("requirement_contract")
local json = require("cli.json")

local ROOT = "factorio-data/script-output/poca/"
local PACK_PATH = "factorio-data/script-output/poc0/live-pack.json"
-- io.popen 在 Windows 走 cmd.exe：exe 路径必须用反斜杠，正斜杠会被当成命令名
local CHECK_CMD = [[tools\lua524\lua52.exe pocA/check.lua 2>&1]]

local CASES = {
  "circuits", "fluid-plastic", "product-also-intermediate",
  "three-ingredients", "smelt-circuits",
}

-- 5 张 PoC-A 蓝图由纯 base 测试场景生成（pocA-evidence：DLC 全禁），
-- 故存档原生 mod 集 = 纯 base；modContext 由调用方显式注入，不由适配层臆造。
local MOD_CONTEXT = {
  base = "2.1.24", quality = false, spaceAge = false,
  source = "save-native",
  note = "pocA test scenario: pure base; Space Age/quality/elevated-rails/recycler disabled",
}

local function read_all(path)
  local f, err = io.open(path, "rb")
  if not f then
    error("cannot open " .. path .. ": " .. tostring(err))
  end
  local data = f:read("*a")
  f:close()
  return data
end

local pack = json.decode(read_all(PACK_PATH))

local pass, fail = 0, 0
local function check(case, name, ok, detail)
  if ok then
    pass = pass + 1
  else
    fail = fail + 1
    print(string.format("FAIL  %-26s %s  [%s]", case, name, detail or ""))
  end
end

local EPS = 1e-9
local function num_eq(a, b)
  return a ~= nil and b ~= nil and math.abs(a - b) < EPS
end
local function has_name(list, name)
  for _, row in ipairs(list) do
    if row.item == name then
      return row
    end
  end
end
local function find_kind(list, kind)
  for _, row in ipairs(list) do
    if row.kind == kind then
      return row
    end
  end
end

--- 对单个 case 的契约输出做全量断言（src = 未经适配的 PoC-A 表，用作真值对照）
local function assert_contract(case, out, src, stock)
  -- 顶层
  check(case, "unit == per_craft", out.unit == "per_craft")
  check(case, "no per_sec leak", out.unit ~= "per_sec")
  for _, k in ipairs({ "meta", "items", "requirements", "outputs", "closedLoopItems", "unresolved", "modContext" }) do
    check(case, "top." .. k .. " present", out[k] ~= nil)
  end
  check(case, "declared_ports NOT exposed", out.declared_ports == nil)
  check(case, "declared_ports kept in source", src.declared_ports ~= nil)
  check(case, "modContext.base", out.modContext.base == "2.1.24")
  check(case, "modContext.source", out.modContext.source == "save-native")

  -- meta：camelCase 存在且值相等，snake_case 消除
  check(case, "meta.entityCount", num_eq(out.meta.entityCount, src.meta.entity_count))
  check(case, "meta.machineCount", num_eq(out.meta.machineCount, src.meta.machine_count))
  check(case, "meta.machinesByRecipe", type(out.meta.machinesByRecipe) == "table")
  check(case, "meta.unattributedMachines", type(out.meta.unattributedMachines) == "table")
  check(case, "meta.warnings", type(out.meta.warnings) == "table")
  for _, k in ipairs({ "entity_count", "machine_count", "machines_by_recipe", "unattributed_machines" }) do
    check(case, "meta no snake." .. k, out.meta[k] == nil)
  end

  -- items：camelCase + 新增字段 + 公式
  for name, row in pairs(out.items) do
    local s = src.items[name]
    check(case, "item " .. name .. ".netVsStock", num_eq(row.netVsStock, s.net_vs_stock))
    check(case, "item " .. name .. ".netVsCapacity", num_eq(row.netVsCapacity, s.net_vs_capacity))
    check(case, "item " .. name .. ".closedLoop", row.closedLoop == s.closed_loop)
    check(case, "item " .. name .. ".balanced", row.balanced == s.balanced)
    check(case, "item " .. name .. ".role", row.role == s.role)
    check(case, "item " .. name .. ".phase", row.phase == "item")
    check(case, "item " .. name .. ".source", row.source == "computed")
    check(case, "item " .. name .. " no snake",
      row.net_vs_stock == nil and row.net_vs_capacity == nil and row.closed_loop == nil)
    check(case, "formula " .. name .. ".gross", num_eq(row.gross, row.consumed))
    check(case, "formula " .. name .. ".net", num_eq(row.net, math.max(0, row.consumed - row.produced)))
    check(case, "formula " .. name .. ".netVsStock",
      num_eq(row.netVsStock, math.max(0, row.net - ((stock and stock[name]) or 0))))
    check(case, "formula " .. name .. ".netVsCapacity", num_eq(row.netVsCapacity, row.net))
  end

  -- requirements：camelCase、net>0
  for _, row in ipairs(out.requirements) do
    check(case, "req " .. row.item .. " camel",
      row.netVsStock ~= nil and row.netVsCapacity ~= nil
      and row.net_vs_stock == nil and row.net_vs_capacity == nil)
    check(case, "req " .. row.item .. " net>0", row.net > 0)
  end
  -- ★ 闭环 net=0 自动排除出 requirements
  for name, row in pairs(out.items) do
    if row.net == 0 then
      check(case, "★ no req for net=0 " .. name, has_name(out.requirements, name) == nil)
    end
  end

  -- outputs：phase + surplus>0
  for _, row in ipairs(out.outputs) do
    check(case, "out " .. row.item .. ".phase", row.phase == "item")
    check(case, "out " .. row.item .. ".surplus>0", row.surplus > 0)
  end

  -- closedLoopItems：由所有 closedLoop==true 的 items 行生成，逐字段一致
  local n_cl = 0
  for name, row in pairs(out.items) do
    if row.closedLoop then
      n_cl = n_cl + 1
      local cl = has_name(out.closedLoopItems, name)
      check(case, "closedLoopItems[" .. name .. "]",
        cl ~= nil and num_eq(cl.consumed, row.consumed)
        and num_eq(cl.produced, row.produced) and cl.balanced == row.balanced)
    end
  end
  check(case, "closedLoopItems count", #out.closedLoopItems == n_cl)

  -- unresolved：结构合法
  for _, u in ipairs(out.unresolved) do
    check(case, "unresolved.kind", u.kind == "unknown-recipe" or u.kind == "parameterised")
    if u.kind == "unknown-recipe" then
      check(case, "unresolved.name/machines",
        u.name ~= nil and num_eq(u.machines, out.meta.machinesByRecipe[u.name] or 0))
    else
      check(case, "unresolved.placeholder", u.ref ~= nil and u.placeholder == true)
    end
  end
end

local function shape_line(case, out)
  local n_items = 0
  for _ in pairs(out.items) do
    n_items = n_items + 1
  end
  return string.format(
    "SHAPE %-26s unit=%s items=%d requirements=%d outputs=%d closedLoopItems=%d unresolved=%d meta={entityCount=%s,machineCount=%s,warnings=%d}",
    case, tostring(out.unit), n_items, #out.requirements, #out.outputs,
    #out.closedLoopItems, #out.unresolved, tostring(out.meta.entityCount),
    tostring(out.meta.machineCount), #out.meta.warnings)
end

print("== M1 适配层验证：PoC-A 需求表 -> 契约 §3.6 ==")
print("pack: " .. PACK_PATH)
print("NOTE (R-33): cli.json 把空数组编码成 {}；契约 §1.2 规定由 MCP 层规范化为 []，")
print("      本离线适配层输出 Lua 表，空表在 Lua 层无对象/数组歧义，序列化差异不在此层消除。")

-- 5 张真实蓝图
for _, case in ipairs(CASES) do
  local bp = read_all(ROOT .. case .. ".txt"):gsub("%s+$", "")
  local src, err = req.analyze_string(bp, pack, {})
  if not src then
    check(case, "analyze_string", false, tostring(err))
  else
    local out = adapter.to_contract(src, { modContext = MOD_CONTEXT })
    print("\n---- " .. case .. " : 契约 §3.6 形状输出 ----")
    print(json.encode(out, { indent = "  " }))
    print(shape_line(case, out))
    assert_contract(case, out, src, nil)
  end
end

-- 口径2 stock 变体（对齐 check.lua 的 circuits+stock）
do
  local bp = read_all(ROOT .. "circuits.txt"):gsub("%s+$", "")
  local stock = { ["copper-plate"] = 1, ["iron-plate"] = 5 }
  local src = req.analyze_string(bp, pack, { stock = stock })
  local out = adapter.to_contract(src, { modContext = MOD_CONTEXT })
  print("\n---- circuits+stock : 契约 §3.6 形状输出 ----")
  print(json.encode(out, { indent = "  " }))
  print(shape_line("circuits+stock", out))
  check("circuits+stock", "copper-plate.netVsStock==2", num_eq(out.items["copper-plate"].netVsStock, 2))
  check("circuits+stock", "iron-plate.netVsStock==0", num_eq(out.items["iron-plate"].netVsStock, 0))
  check("circuits+stock", "copper-cable.netVsStock==3", num_eq(out.items["copper-cable"].netVsStock, 3))
  assert_contract("circuits+stock", out, src, stock)
end

-- 合成用例：5 张真实蓝图全 clean（unresolved 全空），无法证明 unresolved 结构化逻辑，
-- 故构造一张 PoC-A 形状的表精确驱动映射（重复 warning 折叠 / parameter 覆盖 /
-- machines 恢复 / unattributed 文本透传）。不经过 pack，避免依赖未知配方是否存在。
do
  local synth = {
    meta = {
      entity_count = 7, machine_count = 3,
      machines_by_recipe = { ["casting-iron"] = 2, ["parameter-0"] = 1 },
      unattributed_machines = { ["stone-furnace"] = 4 },
      warnings = {
        "unknown-recipe: casting-iron",
        "unknown-recipe: casting-iron",   -- PoC-A 每实体一条，重复
        "unknown-recipe: parameter-0",   -- parameter 优先，不应进 unknown-recipe
        "machines without a recipe field in the blueprint (flows unattributed): blueprints never carry furnace recipes",
      },
    },
    items = {}, requirements = {}, outputs = {},
    declared_ports = { inputs = {}, outputs = {} },
  }
  local out = adapter.to_contract(synth, { modContext = MOD_CONTEXT })
  print("\n---- synthetic-unresolved : 契约 §3.6 形状输出 ----")
  print(json.encode(out, { indent = "  " }))
  print(shape_line("synthetic-unresolved", out))
  local uk = find_kind(out.unresolved, "unknown-recipe")
  local up = find_kind(out.unresolved, "parameterised")
  check("synthetic", "unresolved count==2", #out.unresolved == 2)
  check("synthetic", "unknown-recipe present",
    uk ~= nil and uk.name == "casting-iron" and num_eq(uk.machines, 2))
  check("synthetic", "parameterised present",
    up ~= nil and up.ref == "parameter-0" and up.placeholder == true)
  check("synthetic", "unattributed passthrough",
    #out.meta.warnings == 1 and out.meta.warnings[1]:find("unattributed", 1, true) ~= nil)
  check("synthetic", "no unknown text left in warnings",
    out.meta.warnings[1] ~= nil and out.meta.warnings[1]:find("unknown%-recipe", 1, false) == nil)
  assert_contract("synthetic", out, synth, nil)
end

-- PoC-A 87 断言仍全绿
do
  local h = io.popen(CHECK_CMD)
  local txt = h and h:read("*a") or ""
  local ok, why, code
  if h then
    ok, why, code = h:close()
  end
  local summary = txt:match("== check summary: ([^\r\n]+) ==")
  local p, f
  if summary then
    p, f = summary:match("(%d+) pass, (%d+) fail")
  end
  print("\n== PoC-A 87 断言基线复验（popen " .. CHECK_CMD .. "）==")
  print("check.lua summary: " .. (summary and ("== check summary: " .. summary .. " ==") or "(未解析到 summary)"))
  print(string.format("check.lua close(): ok=%s why=%s code=%s", tostring(ok), tostring(why), tostring(code)))
  check("pocA-baseline", "87 pass", p == "87", "got " .. tostring(p))
  check("pocA-baseline", "0 fail", f == "0", "got " .. tostring(f))
  check("pocA-baseline", "exit 0", ok == true and code == 0,
    "ok=" .. tostring(ok) .. " code=" .. tostring(code))
end

print(string.format("\n== verify summary: %d pass, %d fail ==", pass, fail))
os.exit(fail == 0 and 0 or 1)
