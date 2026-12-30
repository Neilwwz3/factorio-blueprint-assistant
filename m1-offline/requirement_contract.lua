--- M1 适配层：pocA/requirement.lua（snake_case）-> mcp-contract.md §3.6（camelCase）。
--- 纯 Lua 5.2，无 io/os；离线与游戏内均可运行。不修改 requirement.lua 本体，
--- 仅 require 后做字段映射 + 补齐契约新增的四组字段（unit / closedLoopItems /
--- unresolved / modContext）。
--- package.path 沿用 PoC-A 写法（由调用方设置）：
---   "pocA/?.lua;m1-offline/?.lua;mods/poc0-smoke_0.1.0/?.lua;" .. package.path
local req = require("requirement")

local M = {}

local function is_parameter(name)
  return type(name) == "string" and name:match("^parameter%-") ~= nil
end

--- PoC-A 的 meta.warnings 是自由文本，结构化成契约 §3.6 的 unresolved[]：
---   "unknown-recipe: XXX" -> {kind="unknown-recipe", name=XXX, machines=N}
---     machines 从 meta.machines_by_recipe[XXX] 精确恢复（PoC-A 对每个实体各追加
---     一条 warning，此处按 name 折叠成一条聚合行）。
---   parameter-* 配方 -> {kind="parameterised", ref=name, placeholder=true}
---   unattributed 文本 warning -> 契约未定义对应 kind，原样保留在 meta.warnings。
--- 返回 unresolved, passthroughWarnings
local function build_unresolved(warnings, machines_by_recipe)
  local unresolved = {}
  local seen_unknown, seen_param = {}, {}
  local passthrough = {}
  for _, w in ipairs(warnings or {}) do
    local rname = w:match("^unknown%-recipe: (.+)$")
    if rname then
      if is_parameter(rname) then
        if not seen_param[rname] then
          seen_param[rname] = true
          unresolved[#unresolved + 1] = { kind = "parameterised", ref = rname, placeholder = true }
        end
      elseif not seen_unknown[rname] then
        seen_unknown[rname] = true
        unresolved[#unresolved + 1] = {
          kind = "unknown-recipe",
          name = rname,
          machines = (machines_by_recipe and machines_by_recipe[rname]) or 0,
        }
      end
    else
      passthrough[#passthrough + 1] = w
    end
  end
  -- pack 里恰好存在 parameter-* 配方时 PoC-A 不发 warning，仍须补占位行
  for rname in pairs(machines_by_recipe or {}) do
    if is_parameter(rname) and not seen_param[rname] then
      seen_param[rname] = true
      unresolved[#unresolved + 1] = { kind = "parameterised", ref = rname, placeholder = true }
    end
  end
  table.sort(unresolved, function(a, b)
    local ka = a.name or a.ref or ""
    local kb = b.name or b.ref or ""
    if ka ~= kb then
      return ka < kb
    end
    return a.kind < b.kind
  end)
  return unresolved, passthrough
end

--- 核心：PoC-A 表 -> 契约 §3.6 形状。
--- opts.modContext 由调用方注入（PoC-A 完全没有 mod 上下文概念）。
--- t 原表只读不改；declared_ports 保留在源表内部，不进入对外输出（契约 §3.6 未定义）。
function M.to_contract(t, opts)
  opts = opts or {}
  assert(type(t) == "table" and type(t.meta) == "table",
    "to_contract: 需要 PoC-A M.analyze() 的返回表")

  local sm = t.meta
  local unresolved, passthrough = build_unresolved(sm.warnings, sm.machines_by_recipe)

  local items, closedLoopItems = {}, {}
  for name, row in pairs(t.items or {}) do
    items[name] = {
      consumed      = row.consumed,
      produced      = row.produced,
      gross         = row.gross,
      net           = row.net,
      netVsStock    = row.net_vs_stock,
      netVsCapacity = row.net_vs_capacity,
      role          = row.role,
      phase         = "item",       -- PoC-A 无 fluid/item 真值，一律 item（见 MAPPING.md 局限）
      closedLoop    = row.closed_loop,
      balanced      = row.balanced,
      source        = "computed",
    }
    if row.closed_loop then
      closedLoopItems[#closedLoopItems + 1] = {
        item = name, consumed = row.consumed, produced = row.produced, balanced = row.balanced,
      }
    end
  end
  table.sort(closedLoopItems, function(a, b)
    return a.item < b.item
  end)

  local requirements = {}
  for _, row in ipairs(t.requirements or {}) do
    requirements[#requirements + 1] = {
      item = row.item, gross = row.gross, net = row.net,
      netVsStock = row.net_vs_stock, netVsCapacity = row.net_vs_capacity,
    }
  end

  local outputs = {}
  for _, row in ipairs(t.outputs or {}) do
    outputs[#outputs + 1] = { item = row.item, surplus = row.surplus, phase = "item" }
  end

  return {
    unit = "per_craft",
    meta = {
      entityCount          = sm.entity_count,
      machineCount         = sm.machine_count,
      machinesByRecipe     = sm.machines_by_recipe or {},
      unattributedMachines = sm.unattributed_machines or {},
      warnings             = passthrough,
    },
    items           = items,
    requirements    = requirements,
    outputs         = outputs,
    closedLoopItems = closedLoopItems,
    unresolved      = unresolved,
    modContext      = opts.modContext or {
      base = "2.1.24", quality = false, spaceAge = false, source = "save-native",
    },
  }
end

--- 便捷封装：蓝图串 + pack -> 契约表（或 nil, err）。
--- pocA_opts 原样透传给 M.analyze_string 的 {stock, capacity}；
--- mod_context 为契约新增字段，由调用方注入（适配层不臆造 mod 集）。
function M.analyze_string(bp_string, pack, pocA_opts, mod_context)
  local t, err = req.analyze_string(bp_string, pack, pocA_opts)
  if not t then
    return nil, err
  end
  return M.to_contract(t, { modContext = mod_context })
end

return M
