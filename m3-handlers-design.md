# M3 蓝图助手 → 子蓝图落地 · 4 Handler + 链分解器 + 顶层编排 + 副产品 sink · 实现级设计文档

> 作者角色：LLM 工具集成专家（裴适然）
> 阶段：Phase 1（设计，不写代码）。本文件供 Phase 2 直接照写。
> 所有签名均以**读源码**为准（见各节 `源码:` 标注）。未读实据处标 `[需确认]`。
> 配套依据：`m3-design.md`（§1 五段流水线 A–H、§2 代码盘点、§3 拆分、§4 九条验收、§5 开放问题）、`mcp-contract.md`（§1.3 错误码、§1.7 job、§1.8 大 payload、§1.9.6 SA 闸门、§3.9–§3.14 工具规格、§3.16 derive 输出）。

---

## 0. 总览：4 个 handler 的调用链与接口闭合

```
derive_supply_chain(M2)            ──chains[]──▶  solve_layout
  (已落地, 只读)                                    │  decompose_chain + engine.solve ×N + composer
                                                    ▼
                                            layout (内存句柄 lay-N)
                              ┌──────────────┼──────────────────┬───────────────┐
                              ▼              ▼                  ▼               ▼
                       validate_layout  build_ghosts      give_blueprint_item   (clear_ghosts 回滚)
                       (含 Q6 面积闸门)  (ghost 落盘)       (encode + 交付/落盘)
```

**接口闭合结论（先给结论，细节见 §1–§4）：**
- 4 个 handler 的入参全部可溯源、出参全部可被下游消费，**接口在以下 4 个前置件到位后闭合**：
  1. **`live_pack` 必须 vendored 进 mod**（当前未 vendored，见 §5 风险 R0）——`engine.solve`/`engine.validate` 都吃 `pack`，mod 内无构建器。
  2. 新增**内存句柄仓库**（layout 句柄，必要时 job 句柄、ghost 句柄）——契约多处用 `payloadRef{kind:"handle",id}`。
  3. 新增 **`strip_port_markers`** 实现（`build_ghosts`/`give_blueprint_item` 依赖：把 `interpose-*-port` 改成真 `belt`/`pipe`）。
  4. `decompose_chain` 的**皮带/地下带/机械臂 tier** 需由 `req.tiers` 或 pack 默认给出（M2 只给 `machineType`，不给 belt tier）。

---

## 1. 四个 Handler 的函数签名、入参/出参、错误码、与 `util.env` 信封对接

### 1.0 公共约定（必须全文一致）

**Handler 返回约定（以 `llm/session_hello.lua:12` 与 `llm/derive_supply_chain.lua:641` 为权威先例）：**

```lua
-- 每个 handler 模块导出:
function handle(req, ctx)  -- req = 已 json.decode 的请求体; ctx = req.ctx
  -- ... 业务逻辑 ...
  return data, warnings, err   -- err = nil 或 { code = "E_..." }
end
```
- `data`：成功业务载荷（任意表，会被 `util.env` 包进 `data` 字段）。
- `warnings`：`{code,message,...}[]` 或 nil。
- `err`：`nil` 或 `{ code = "E_VALIDATION" }` 等（**只回 code**，retryable/hint/detail 由 MCP 层补，见 `mcp-contract.md:65`）。

**与信封的对接方式**：handler **不要**自己调用 `util.env`。`llm/dispatch.lua:62-71` 已统一包裹：
```lua
local ok2, data, warnings, err = pcall(route, req, ctx)
if not ok2 then return util.env(tool, requestId, ctx, nil, nil, { code = "E_INTERNAL" }) end
return util.env(tool, requestId, ctx, data, warnings, err)
```
`util.env`（`llm/util.lua:38`）在成功时自动注入 `ctx`/`modContext`/`data`，失败时只注入 `error.code`；`modContext` 来自 `script.active_mods`（`util.lua:21-33`）。
> ⚠️ **与任务描述的偏差说明**：任务建议“handler 调用 `util.env(...)`”。但本 mod 既有 7 个 handler 一律采用「返回 `(data,warnings,err)` 元组、由 dispatch 包裹」的模式。若 handler 自调 `util.env` 会与 dispatch 双重包裹、且丢失 `pcall` 兜底。Phase 2 **必须沿用元组约定**，否则接口不闭合。

**公共子依赖（每个 handler 顶部 require）：**
```lua
local json     = require("llm.json")
local util     = require("llm.util")
local engine   = require("engine")            -- engine/init.lua: 暴露 solve/validate/job_*
local codec    = require("llm.blueprint_string")  -- 与 engine.codec.blueprint_string 逐字节相同副本
local live_pack= require("engine.live_pack")  -- ⚠️ 需 vendored（见 §5 R0）；提供 live_pack.get()
local store    = require("llm.layout_store")  -- 新增：lay-N 句柄仓库
```
> `codec` 选用 `llm.blueprint_string` 还是 `engine.codec.blueprint_string` 均可——二者源码逐字节一致（对比 `llm/blueprint_string.lua` 与 `engine/codec/blueprint_string.lua`）。优先 `llm.blueprint_string` 以减少 handler 对 engine 命名空间的依赖。

---

### 1.1 `solve_layout`

```lua
-- llm/solve_layout.lua
-- 入参 (req):
--   req.chain        : table  | M2 的单个 chain 对象 {target,tree,netRaw,routes,machineMix,byproducts}
--                       （首选来源；derive_supply_chain 的 data.chains[i]）
--   req.target       : string | 备选：物品名，缺失 req.chain 时内部调 derive_supply_chain 推导
--   req.chainId      : number | 备选：在 req.chains 数组中的下标（若客户端一次传多链）
--   req.chains       : table  | 备选：客户端直接传 M2 的 data.chains（含 chainId 解析）
--   req.areaBudget   : table  | 可选，整链总占地 [[x1,y1],[x2,y2]]；缺省 [[0,0],[100,100]]（Q6 单蓝图≤100×100）
--   req.tiers        : table  | 可选 {machine,belt,underground,inserter[,splitter,poles,pole,...]}
--                       （见 mcp-contract.md:602 禁止硬编码层级；缺失时由 choose_tiers(pack) 取最快档）
--   req.ctx          : {surface="nauvis",force="player",qualityProfile="none"}  （由 dispatch 透传）
-- 出参 (data):
--   layout      : {kind="handle", id="lay-N"}        -- 句柄，下游 validate/build/give 消费
--   entityCount : number
--   subfactoryCount : number
--   sinkCount   : number
--   tiers       : table   -- 实际采用的 tier（回显，便于调试）
--   area        : table   -- 实际占用的总 area
--   warnings    : [...]   -- 如降级/多产物旁路等
-- 错误码: E_VALIDATION (缺 chain/target、areaBudget 非法、tiers 非法、子工厂 problem 非法)
--        E_JOB_FAILED (engine.solve 失败，detail 带 errors), E_INTERNAL (pack 构建失败等)
```

**调用引擎（源码签名，逐字）：**
- `engine.solve(problem, pack)` —— `engine/init.lua:23`，对 `kind=="craft"` 转 `solve.run`（`init.lua:33`）。
- `solve.run(raw_problem, pack)` —— `engine/solve.lua:968`，内部 `job_new`→循环 `job_step(job,pack,math.huge)`→`job.result`；返回 `(result, errors)`。
- `result` 结构（`solve.lua:1003-1075` `solve.finish`）：`{blueprint={blueprint={item="blueprint",label,entities}}, report, plan, layout, warnings, rate, rate_max}`。`entities` 已含 `interpose-*-port` marker（见 §3 备注）。
- 可选 job 模式：`engine.job_new(problem)`（`init.lua:45`）→ `engine.job_step(job, pack, budget)`（`init.lua:49`，返回 steps used），用于跨 tick（契约 §1.7）。**M3 v1 建议**：每个子工厂规模小（≤预算），直接 `engine.solve.run` 同步求解即可；job 模式留作超界兜底，见 §5 `[需确认]JOB`。

**处理流程（伪代码）：**
```
function handle(req, ctx)
  local chain = resolve_chain(req)                 -- chain 优先；否则 target→derive_supply_chain.handle
  if not chain then return nil,nil,{code="E_VALIDATION"} end
  local okp, pack = pcall(live_pack.get)           -- ⚠️ live_pack 需 vendored
  if not okp then return nil,nil,{code="E_INTERNAL"} end
  local tiers = req.tiers or choose_tiers(pack)    -- 取最快 belt 等；machine 来自节点
  if not tiers_valid(tiers, pack) then return nil,nil,{code="E_VALIDATION"} end
  local budget = req.areaBudget or {{0,0},{100,100}}
  local subs, sinks = decompose_chain(chain, budget, tiers, pack)  -- §2
  local all_entities, meta = {}, { subfactories={}, sinks={} }
  for i, sub in ipairs(subs) do
    local prob = sub.problem
    local okl, prob_errs = problem.load(prob, pack) -- engine/problem.lua:71 预校验→E_VALIDATION
    if not okl then return nil,nil,{code="E_VALIDATION", detail=issue_codes(prob_errs)} end
    local result, serr = engine.solve.run(prob, pack)  -- 同步求解
    if not result then return nil,nil,{code="E_JOB_FAILED", detail=issue_codes(serr)} end
    local off = composer.place(sub, i, meta, pack)    -- §3 平铺 + 偏移
    composer.collect(result.blueprint.blueprint.entities, off, all_entities, meta) -- 平移+重排 entity_number
  end
  composer.connect(meta, tiers, pack)   -- §3 跨子工厂连线 + 缓冲 + 供电
  composer.place_sinks(meta, sinks, tiers, pack)  -- §3.4 副产品 sink
  local layout = {
    blueprint = { blueprint = { item="blueprint",
                                label = "M3:"..chain.target,
                                entities = renumber(all_entities) } },
    subfactories = meta.subfactories,
    sinks = meta.sinks,
    meta = { area=budget, tiers=tiers, entityCount=#all_entities,
             chainTarget=chain.target },
  }
  local id = store.put(layout)
  return json.object({
    layout = json.object({kind="handle", id=id}),
    entityCount = #all_entities,
    subfactoryCount = #subs,
    sinkCount = #sinks,
    tiers = tiers, area = budget,
  }), warnings, nil
end
```

---

### 1.2 `validate_layout`

```lua
-- llm/validate_layout.lua
-- 入参:
--   req.layout : {kind="handle", id="lay-N"}   -- solve_layout 产出
--   req.ctx    : 同上
-- 出参 (data):
--   valid    : boolean
--   problems : [{code,message,entity,position}]   -- 来自 engine.validate
--   checks   : {overlap,ports,power,connectivity,ratios}  -- 见 mcp-contract.md:622
--   overArea : [{subfactory, area, limit}] | nil     -- Q6 超界明细
-- 错误码: E_VALIDATION (Q6 任一子工厂面积>100×100；或 layout 句柄丢失/非法)
--        E_INTERNAL
```
**Q6 硬闸门（任务强制）**：`validate_layout` 先查 `layout.subfactories[].area` 尺寸，**任一 `>100×100` 直接返回 `E_VALIDATION`**（携带 `overArea` 明细）；普通校验失败**不是错误**——按契约 §3.10 走 `ok:true + valid:false + problems[]`，由调用方决定重试。

**调用引擎（源码）：**
- `engine.validate.run(bp, pack, opts)` —— `engine/init.lua:56` → `validate/init.lua:24`，返回 `{ok, errors, warnings}`。`bp` 接受 `{blueprint={entities=...}}` 或 `{entities=...}`；`opts.area={{x1,y1},{x2,y2}}`、`opts.resources={["x,y"]=name}`。
- 关键点：`layout.blueprint` 此刻**仍含 `interpose-*-port` marker**（契约顺序：先 validate 后 strip，见 `mcp-contract.md:628`、§3.11）；validator 依赖 port 存在（`validate/init.lua:43-56` 检查 `no-output-port`/`no-input-port`）。**整张合成蓝图（含 composer 加的跨子工厂 belt）一起送 validate**，从而跨子工厂连通性也能被 `flow.check` 覆盖（`validate/flow.lua:157`）。

```lua
function handle(req, ctx)
  local layout = store.get(req.layout and req.layout.id)
  if not layout then return nil,nil,{code="E_VALIDATION"} end
  -- Q6 预检（面积硬约束，与 engine 无关）
  local over = {}
  for _, sf in ipairs(layout.subfactories) do
    local a = sf.area  -- [[x1,y1],[x2,y2]]
    if (a[2][1]-a[1][1]) > 100 or (a[2][2]-a[1][2]) > 100 then
      over[#over+1] = {subfactory=sf.id, area=a, limit=100}
    end
  end
  if #over>0 then
    return nil,nil,{code="E_VALIDATION", detail=json.object({overArea=over})}
  end
  local okp, pack = pcall(live_pack.get)
  if not okp then return nil,nil,{code="E_INTERNAL"} end
  local total = layout.meta.area
  local v = engine.validate.run(layout.blueprint, pack, { area = total })
  -- 把 validator 的 ok/errors 映射为契约 checks（overlap/ports/power/connectivity/ratios）
  local checks = summarize(v)
  return json.object({
    valid = v.ok, problems = v.errors, checks = checks,
  }), v.warnings, nil
end
```

---

### 1.3 `build_ghosts`

```lua
-- llm/build_ghosts.lua
-- 入参:
--   req.blueprint : {kind="handle", id="lay-N"}   -- 即 layout 句柄
--   req.placement : {position={x,y}, direction=0, forceBuild=true}
--   req.mode      : "ghost"  （契约 §3.12：一期仅 "ghost"；"build" → E_MODE_DISABLED）
--   req.dryRun    : boolean (可选)
--   req.ctx       : 同上
-- 出参 (data):
--   requested : number
--   placed    : number
--   failed    : [{position,entity,occupant}]   -- 占用者归因（find_entities_filtered，见下）
--   ghostRefs : {kind="handle", id="g-N"}       -- 可回滚句柄 → clear_ghosts
--   undo      : {supported=false, rollback="clear_ghosts"}
--   achievementWarning : true
-- 错误码: E_MODE_DISABLED (mode="build"), E_VALIDATION (mode 非法/placement 缺位),
--        E_INTERNAL, E_NO_PLAYER (无玩家)
```
**关键步骤（源码依据）：**
- 取 `layout` → **先 `strip_port_markers`**（见 §3.5）把 `interpose-*-port` 改为真 `belt`/`pipe`（移除 `tags.interpose_item`）。否则 `interpose-*-port` 不是游戏原型，`create_entity` 会失败。
- 取玩家与 surface：`util.find_player(ctx)`（`util.lua:10`，force="player"）；`surface = player.surface`（或 `game.surfaces[ctx.surface or "nauvis"]`）。
- 逐实体创建 ghost（`mcp-contract.md:661`、§3.12）：
  ```lua
  surface.create_entity{ name="entity-ghost", inner_name = e.name,
                         position = {x=e.position.x+offx, y=e.position.y+offy},
                         direction = e.direction or 0, force = player.force,
                         raise_built = false }
  ```
  - 机器带配方：`create_entity{..., recipe = e.recipe}`（契约 §3.12：「ghost 创建时传 recipe 字段即可读回 get_recipe()」；PRD-A 已验证）。**[需确认]RECIPE**：`create_entity` 的 `recipe=` 实参是否支持，或需创建后 `g.recipe = e.recipe` 设置（注意 R-34：`.recipe` 属性读取会崩，但 ghost 上 setter 形式可用）。Phase 2 以 `pcall` 双路径兜底。
  - 放置失败 `create_entity` 返回 nil：**不抛错**，用 `surface.find_entities_filtered{position=..., radius=1}` 找占用者写入 `failed[]`（契约 §3.12：PoC-B 教训，`can_place_entity` 不可作 ghost 预检）。
- 每个 `voided>0` 的 sink：在对应生产子工厂输出口旁放 `infinity-chest` ghost，创建后设 `chest.infinity_settings`（dump/remove 该物品）。**[需确认]SINK**：infinity-chest 的 `infinity_settings` 精确字段形状（契约 §5 Q3）。
- 全部创建后，把 ghost 的 `unit_number` 列表存入 `ghost_store`，返回 `g-N` 句柄（`clear_ghosts` 用 `area` 或该句柄精确清除）。

```lua
function handle(req, ctx)
  if req.mode == "build" then return nil,nil,{code="E_MODE_DISABLED"} end
  if req.mode ~= "ghost" or not req.placement then return nil,nil,{code="E_VALIDATION"} end
  local layout = store.get(req.blueprint and req.blueprint.id)
  if not layout then return nil,nil,{code="E_VALIDATION"} end
  local player = util.find_player(ctx)
  if not player then return nil,nil,{code="E_NO_PLAYER"} end
  local surface = player.surface
  local stripped = strip_port_markers(layout.blueprint, layout.meta.tiers)  -- §3.5
  local off = req.placement.position
  local requested, placed, failed, ghosts = #stripped.entities, 0, {}, {}
  for _, e in ipairs(stripped.entities) do
    local pos = {x=e.position.x+off.x, y=e.position.y+off.y}
    local g = surface.create_entity{ name="entity-ghost", inner_name=e.name,
                position=pos, direction=e.direction or 0, force=player.force, raise_built=false }
    if g then placed=placed+1; ghosts[#ghosts+1]=g.unit_number
    else
      local occ = surface.find_entities_filtered{position=pos, radius=1}
      failed[#failed+1] = {position=pos, entity=e.name,
                           occupant = occ[1] and occ[1].name or nil}
    end
  end
  -- sinks: infinity-chest dump
  for _, s in ipairs(layout.sinks) do
    local g = place_sink_ghost(surface, player, s, off)  -- 见 §3.4
    if g then ghosts[#ghosts+1]=g.unit_number end
  end
  local gid = ghost_store.put(ghosts)
  return json.object({
    requested=requested, placed=placed, failed=failed,
    ghostRefs=json.object({kind="handle", id=gid}),
    undo=json.object({supported=false, rollback="clear_ghosts"}),
    achievementWarning=true,
  }), nil, nil
end
```

---

### 1.4 `give_blueprint_item`

```lua
-- llm/give_blueprint_item.lua
-- 入参:
--   req.blueprint : {kind="handle", id="lay-N"}
--   req.target    : "inventory" | "cursor"
--   req.label     : string (可选, 蓝图标签)
-- 出参 (data):
--   itemRef : {kind="inventory-slot", slot=N}   -- ≤4KB 时
--   label, entityCount, achievementWarning : true
--   payloadRef : {kind="file", path, bytes, sha256}  -- >4KB 时（Q5）
-- 错误码: E_VALIDATION (target 槽满/无空位), E_NO_PLAYER, E_INTERNAL,
--        E_PAYLOAD_TOO_LARGE (无文件通道且超 4KB)
```
**流程（源码依据）：**
- `stripped = strip_port_markers(layout.blueprint, tiers)`（§3.5）→ `bp_str = codec.encode(json.encode(stripped))`（`codec.encode` 吃 JSON **文本串**，见 `engine/codec/blueprint_string.lua:329`；故先 `json.encode`）。
- **Q5 阈值**：`#bp_str > 4096`（4KB，契约 §1.8）走 `helpers.write_file`：
  ```lua
  local fname = "factorio_llm_mcp/bp-"..id..".txt"   -- ⚠️ 子目录需预建（R-33）
  helpers.write_file(fname, bp_str, player.index)     -- 必须传 for_player（契约 §1.6.3）
  ```
  返回 `payloadRef{kind="file",path,bytes,sha256}`，`sha256` 由 `util`/handler 计算（可复用 `codec` 内置 adler32 不可作 sha256，**sha256 需另算或省略** → `[需确认]HASH`）。
  > ⚠️ **与契约 §3.14 的偏差**：契约 `give_blueprint_item` 的本质是“把蓝图物品交到背包/光标”。但任务 Q5 规定 >4KB 落盘返路径。二者冲突。**本设计采用任务口径**：≤4KB 直接 `player.insert` 蓝图物品；>4KB 落盘返路径（并建议 Phase 2 同时仍 `insert` 物品，使工具语义与契约一致）。见 `[需确认]GIVE`。
- ≤4KB：
  ```lua
  local stack = player.insert{name="blueprint", count=1}  -- 取得空蓝图物品栈
  -- 或 game.create_inventory(1) + inv.insert{name="blueprint"} + stack.set_blueprint_entities(entities)
  stack.set_blueprint_entities(stripped.entities)   -- demo.build_blueprint 同款（interpose-src .../demo.lua:221-224）
  if req.label then stack.label = req.label end
  -- player.insert(stack) 或给光标
  ```
  返回 `itemRef{slot}`。

```lua
function handle(req, ctx)
  local layout = store.get(req.blueprint and req.blueprint.id)
  if not layout then return nil,nil,{code="E_VALIDATION"} end
  local player = util.find_player(ctx)
  if not player then return nil,nil,{code="E_NO_PLAYER"} end
  local stripped = strip_port_markers(layout.blueprint, layout.meta.tiers)
  local bp_str = codec.encode(json.encode(stripped))  -- 先 json.encode 成文本
  if #bp_str <= 4096 then
    local stack = make_blueprint_stack(player, stripped, req.label)  -- set_blueprint_entities
    local inv = (req.target=="cursor") and player.cursor_stack or player.get_inventory(defines.inventory.character_main)
    if not inv or inv.can_insert(stack)==false then return nil,nil,{code="E_VALIDATION", detail={message="target slot full"}} end
    inv.insert(stack)
    return json.object({ itemRef=json.object({kind="inventory-slot", slot=...}),
                         label=req.label or "", entityCount=#stripped.entities,
                         achievementWarning=true }), nil, nil
  else
    local okw = pcall(helpers.write_file, "factorio_llm_mcp/bp-"..layout.meta.chainTarget..".txt", bp_str, player.index)
    if not okw then return nil,nil,{code="E_PAYLOAD_TOO_LARGE"} end  -- 或落盘失败
    return json.object({ payloadRef=json.object({kind="file",
                    path="script-output/factorio_llm_mcp/bp-...txt", bytes=#bp_str}),
                         entityCount=#stripped.entities, achievementWarning=true }), nil, nil
  end
end
```

---

## 2. `decompose_chain`：数据结构与伪代码

**输入**：`chain`（M2 单链，字段见 `derive_supply_chain.lua:596-603` 与契约 §3.16）、`areaBudget`、`tiers`、`pack`。
**输出**：`subs[]`（每个 = 一个 `problem.load` 兼容表 + 元信息）、`sinks[]`（voided 副产品）。

### 2.1 节点字段（源自 `derive_supply_chain.lua`，已逐字核对）
- 树节点 `tree`：`kind`(`recipe`/`resource`/`fluid-source`/`unknown`/`cycle`/`truncated`)、`item`、`rate`(实际产出速率，根=1.0，`:289/:561`)、`recipe`(配方名)、`makes`(每批产)、`time`(energy)、`machineType`、`craftingSpeed`、`machines`(`:343-345`)、`credited`、`products[]`(`:378-392`，每 `{name,type,amount,rate,isMain}`)、`children[]`(`:357-359`，每 `{item, type, need}`)。
- `byproducts[]`（`:496-518`）：`{name,type,rate,consumed,used,voided}`。
- `routes[]`（`:521-546`）：`{item, alternatives:[{recipe,out,ingredients}]}`。

### 2.2 伪代码
```lua
function decompose_chain(chain, budget, tiers, pack)
  local subs, sinks = {}, {}
  local W = budget[2][1]-budget[1][1]
  local H = budget[2][2]-budget[1][2]

  -- 先做一个多产物旁路预处理（Q2/R1）：
  --   用 chain.routes 把“下游无人消费、且存在单产物替代配方”的中间品换成替代配方节点。
  --   （v1 仅做“标记”，真正换配方在 assign_problem 时查 routes；见 §5 [需确认]MULTI）

  walk(chain.tree, function(node)
    if node.kind ~= "recipe" then return end
    if type(node.machineType)~="string" or type(node.machines)~="number" or node.machines<=0 then return end
    -- 聚合 children 为原料输入（按 item 求和 need 速率）
    local inputs, fluid_inputs = {}, {}
    for _, c in ipairs(node.children or {}) do
      local r = (node.rate or 0) * (c.need or 0) / (node.makes or 1)
      if c.type == "fluid" then fluid_inputs[c.item] = (fluid_inputs[c.item] or 0) + r
      else inputs[c.item] = (inputs[c.item] or 0) + r end
    end
    -- 子工厂 problem（craft 类）；area 由 assign_area 在 composer 阶段定（此处先占位）
    local sub = {
      id = "sf-"..node.item,
      node = node,                      -- 回指，供 composer 取位置/配方
      problem = {
        output = { item = node.item, rate = node.rate,           -- number；fraction.from 接受（solve.lua:285）
                   position = {x=0.5,y=0.5}, direction = 0 },     -- 具体位置由 assign_ports 定
        inputs = mapkv(inputs,  function(it,r) return {item=it, position={x=0.5,y=0.5}, direction=4} end),
        fluid_inputs = mapkv(fluid_inputs, function(it,r) return {fluid=it, position={x=0.5,y=0.5}} end),
        area = nil,                      -- ← assign_area 填充，必须 ≤100×100（Q6）
        tiers = tiers,
        kind = "craft",
      },
      area = nil,
    }
    subs[#subs+1] = sub
  end)

  -- 副产品 sink（F 段）
  for _, b in ipairs(chain.byproducts or {}) do
    if (b.voided or 0) > 0 then
      sinks[#sinks+1] = { item=b.name, type=b.type, voided=b.voided,
                          -- 生产该副产品的子工厂：在 tree 中找 makes 出 b.name 且 isMain=false 的节点
                          producer = find_producer(chain.tree, b.name) }
    end
  end
  return subs, sinks
end
```
**闭合性结论**：`decompose_chain` **完全由 `derive_supply_chain` 输出驱动**——所用字段（`tree` 的 `kind/item/rate/recipe/makes/machineType/machines/children[].need/type`、`byproducts[].voided/name/type`、`routes[]`）M2 全部提供。唯一外部依赖是 `tiers`（皮带/地下带/机械臂档位，M2 未产出）→ 由 `req.tiers` 或 `choose_tiers(pack)` 给（见 §5 `[需确认]TIERS`）。机器类型本身（`tiers.machine`）可取 `node.machineType`，无需外部。

---

## 3. 顶层编排 `composer`：平铺、连线、缓冲、供电、sink

### 3.1 平铺（tiling，含坐标偏移）
v1 最小可行：**按子工厂在 tree 中的“层级深度”排序，逐行平铺**，行间留 `GAP=4` _tile 通道供 belt/供电。
```
function composer.place(sub, i, meta, pack)
  local w,h = sub.problem.area[2][1]-sub.problem.area[1][1],
              sub.problem.area[2][2]-sub.problem.area[1][2]
  local cols = math.max(1, math.floor((meta.totalW+GAP) / (w+GAP)))
  local cx = (i-1) % cols ; local cy = math.floor((i-1)/cols)
  local off = { x = cx*(w+GAP), y = cy*(h+GAP) }
  sub.area = {{off.x, off.y}, {off.x+w, off.y+h}}   -- 全局坐标，供 Q6 与 validate
  meta.subfactories[#meta.subfactories+1] = { id=sub.id, node=sub.node, area=sub.area, offset=off,
                                              inputs=sub.problem.inputs, outputs={sub.problem.output} }
  return off
end
function composer.collect(entities, off, out, meta)
  for _, e in ipairs(entities) do
    local c = table.deepcopy(e)
    c.position = { x = (c.position.x or 0)+off.x, y = (c.position.y or 0)+off.y }
    out[#out+1] = c
  end
end
```
> 每个子工厂的 `area` 在 `assign_area` 阶段按 `node.machines`/配方复杂度预算（≤100×100；超界则拆多子蓝图，见 `[需确认]SPLIT`）。`entity_number` 在最后 `renumber()` 全局连续重排（契约 §4 验收 8 要求重排一致）。

### 3.2 跨子工厂连线 + 缓冲（**最大风险 R3**）
引擎只解**单个**子工厂内部物流（`solve.transport` 思路在 `solve.lua:41-222`，但仅限单 problem）。跨子工厂端口连线由 composer 手动加 belt/pipe：
```
function composer.connect(meta, tiers, pack)
  -- 建 item -> {producerSub, consumerSubs[]} 映射（来自 meta.subfactories 的 outputs/inputs）
  for _, sf in ipairs(meta.subfactories) do
    for _, out in ipairs(sf.outputs) do
      local item = out.item
      for _, csf in ipairs(meta.subfactories) do
        for _, inp in ipairs(csf.inputs) do
          if inp.item == item then
            route_belt(sf, csf, out, inp, tiers, meta)  -- 见下
          end
        end
      end
    end
  end
end
function route_belt(prod, cons, out, inp, tiers, meta)
  -- out/inp 的 position 已是全局坐标（经 offset）。在两子工厂间隙画 L 形 belt：
  --   从 prod 输出口朝 cons 方向走，到 cons 输入口。v1 仅做“相邻可直连”判定：
  local p = global_pos(prod, out); local q = global_pos(cons, inp)
  if manhattan(p,q) <= MAX_BELT_SPAN then        -- [需确认]SPAN：单段 belt 可承载速率上限
    add_belt_path(meta.entities, p, q, tiers.belt)   -- 曼哈顿折线 + 朝向；必要时插 buffer chest
  else
    meta.warnings[#meta.warnings+1] = {code="W_UNROUTED", message=item.." 跨子工厂未连通"}
  end
end
```
- **缓冲**：当 `item` 速率 > 单 belt 带宽（`pack.belts[tiers.belt].items_per_second`，`live_pack.lua:210`）时，在 cons 输入口前插 `buffer-chest` 或并排多 belt（参考 `engine/placement/balancer.lua`）。
- **朝向**：belt 朝向 = 行进方向（`direction` 0/4/8/12，同 `engine/model/direction.lua` 约定）。
- **校验闭环**：加完 belt 后整图送 `engine.validate.run`（§1.2），`flow.check`（`validate/flow.lua:157`）会验证 output_port 经 belt 抵达 input_port；连不通 → `valid:false` + `output-not-reached`/`missing-ingredient`。
> ⚠️ **这是 v1 最大风险**：手动 belt 排布能否被引擎 validator 接受（朝向/无碰撞/物品确实到口）尚未实测。建议 Phase 2 先做“相邻点对点直连”的最小集，连通性以 validate 为准；复杂折线/绕障留待迭代。

### 3.3 供电（Q4：不建模 beacon/模块，裸机；最简电线杆链）
- v1：在整图**上沿**按 `pack.poles[默认].supply`（≤ `medium-electric-pole` 供给半径，`live_pack.lua:241`）间距铺一排电线杆，连成单一电网。
- 或复用引擎 `engine.power.connect(existing, pack, opts)`（`engine/power.lua:286`）/ `power.cover(entities, pack, {area,blocked,poles})`（`:112`）。v1 选“上沿杆链”以保确定性。

### 3.4 副产品 sink（F 段）
- 对每个 `sinks[]`（`voided>0`）：在 `producer` 子工厂的**输出口旁格**放 `infinity-chest` ghost，设 `infinity_settings` 为 **dump/remove** 该物品（`used>0` 的物品不进 sink，照常进下游子工厂输入口，已在 decompose 的 inputs 中体现）。
- **保真（R7）**：sink 不影响生产方机台数（M2 已声明 `voided` 不影响 `machines`，契约 §3.16 / `:817`）；ghost 落点避开主线物流（放在输出口外侧）。

### 3.5 `strip_port_markers`（M3 新增，被 build/give 调用）
```lua
-- 把 4 个 interpose-*-port 改名 tiers.belt / pipe，删 tags.interpose_item
-- 常量: engine/blueprint.lua:7-11
--   INPUT_PORT="interpose-input-port", FLUID_INPUT_PORT, FLUID_OUTPUT_PORT, OUTPUT_PORT="interpose-output-port"
--   PORT_ITEM_TAG="interpose_item"
function strip_port_markers(bp, tiers)
  for _, e in ipairs(bp.blueprint.entities) do
    if e.name=="interpose-input-port" or e.name=="interpose-output-port" then
      e.name = tiers.belt
    elseif e.name=="interpose-fluid-input-port" or e.name=="interpose-fluid-output-port" then
      e.name = "pipe"   -- 或 tiers.pipe 若提供
    end
    if e.tags then e.tags[tags_KEY] = nil end  -- 删 interpose_item
  end
  return bp
end
```
> 替换名取 `tiers.belt`（契约 §3.11：禁止硬编码 `express-transport-belt`，PoC-B 教训）。未装 Interpose 的存档导入时这 4 格会被丢弃（`m3-design.md:657` 推断），但 M3 已 strip，故无此问题。

---

## 4. `dispatch.lua` 注册新路由 + SA 闸门（行级改动指引）

**文件**：`m1-mods/factorio-llm-mcp_0.1.0/llm/dispatch.lua`

### 4.1 改动点（对照当前源码行号）
1. **顶部 require（当前 `:6-11`）** 增加 4 行：
   ```lua
   local solve_layout      = require("llm.solve_layout")        -- 新增
   local validate_layout   = require("llm.validate_layout")     -- 新增
   local build_ghosts      = require("llm.build_ghosts")        -- 新增
   local give_blueprint_item= require("llm.give_blueprint_item")-- 新增
   ```
2. **ROUTES 表（当前 `:13-19`）** 增加 4 项：
   ```lua
   ROUTES = {
     session_hello = session_hello.handle,
     read_blueprint_library = read_library.handle_library,
     read_blueprint_item = read_item.handle_item,
     list_prototypes = list_prototypes.handle,
     derive_supply_chain = derive_supply_chain.handle,
     solve_layout = solve_layout.handle,            -- 新增
     validate_layout = validate_layout.handle,      -- 新增
     build_ghosts = build_ghosts.handle,            -- 新增
     give_blueprint_item = give_blueprint_item.handle,-- 新增
   }
   ```
3. **SA 闸门（`:42-51`）**：**无需改动**。4 个新工具是 derived/write，**不在** `SA_READ_OK`（`:42-48`）白名单，故 `script.active_mods["space-age"] and not SA_READ_OK[tool]`（`:49`）自动返回 `E_SURFACE_DISABLED`（`:50`），与 m3-design §2.4 一致。
4. **SA 警告（`:55-60`）**：新写工具**不进** `sa_warn` 判断（仅 read 工具发 `W_SPACE_AGE_ACTIVE`），无需改动。

> ⚠️ Phase 2 注意：每个新 handler 文件须 `return { handle = handle }`，且被 `control.lua:6` 的 `require("llm.dispatch")` 在解析期加载（Factorio 要求 `require` 仅加载期调用，`dispatch.lua:3` 注释）。新增 4 个文件即被一并加载。

---

## 5. 引擎 API 调用示例（以源码为准）

> 以下签名全部来自已读源码；与 `m3-engine-api.md`（谢桥整理，本任务未单独读到）若不一致，**以本表源码为准**。

| 调用 | 源码位置 | 签名 / 返回 | 用法 |
|---|---|---|---|
| `engine.solve` | `engine/init.lua:23` | `solve(problem, pack)` → 转 `solve.run`/`solve.run_auto`（按 `kind`/`auto_inputs`） | `local r,err = engine.solve(sub.problem, pack)` |
| `solve.run` | `engine/solve.lua:968` | `run(raw_problem, pack)` → `(result, errors)`；同步全解 | 见 §1.1 |
| `solve.job_new` | `engine/solve.lua:248`（经 `init.lua:45`） | `job_new(raw_problem)` → job（**无 pack**） | 跨 tick 模式用 |
| `solve.job_step` | `engine/solve.lua:812`（经 `init.lua:49`） | `job_step(job, pack, budget)` → steps used | 跨 tick 模式用 |
| `solve.finish` | `engine/solve.lua:1003` | `(p,pack,base,routed,plan,layout)` → `{blueprint,report,plan,layout,warnings,rate,rate_max}` | 内部；`result.blueprint.blueprint.entities` 含 port marker |
| `engine.validate` | `engine/init.lua:56` | `validate(bp, pack, opts)` → `{ok,errors,warnings}` | 见 §1.2 |
| `validate.run` | `engine/validate/init.lua:24` | 同上；`opts.area`/`opts.resources` 可选 | `engine.validate.run(layout.blueprint, pack, {area=total})` |
| `problem.load` | `engine/problem.lua:71` | `load(p, pack)` → `(normalised, errors)` | 预校验子工厂 problem |
| `blueprint.load` | `engine/blueprint.lua:60` | `load(bp, pack)` → `{entities, by_id}`；`ent.kind`∈`input_port/output_port/fluid_port/machine/belt/...`；`ent.item`（port 携带物品） | composer 读端口位置/种类用 |
| `codec.encode` | `engine/codec/blueprint_string.lua:329` | `encode(json_text)` → `"0"+base64(zlib stored)`；**入参是 JSON 文本串** | `codec.encode(json.encode(bp))` |
| `codec.decode` | `engine/codec/blueprint_string.lua:311` | `decode(text)` → json_text 或 nil,err | 解码入站串（本 M3 暂不需要） |
| `live_pack.get` | `interpose-src/mod/interpose/scripts/live_pack.lua:158` | `get()` → pack（缓存）；`pack.{recipes,machines,belts,undergrounds,splitters,inserters,drills,resources,furnaces,fuels,poles,pipes,buildable,surface_properties}` | **⚠️ 未 vendored，M3 必须迁入** |
| `engine.power.cover` | `engine/power.lua:112` | `cover(entities, pack, {area,blocked,poles})` → `{unpowered,...}` | 供电覆盖检查 |
| `engine.power.connect` | `engine/power.lua:286` | `connect(existing, pack, opts)` | 接入统一电网 |
| 端口常量 | `engine/blueprint.lua:7-11` | `INPUT_PORT/FLUID_INPUT_PORT/FLUID_OUTPUT_PORT/OUTPUT_PORT`、`PORT_ITEM_TAG` | strip / 读端口用 |
| `util.env` | `llm/util.lua:38` | `env(tool,requestId,ctx,data,warnings,err)`；err={code} | **由 dispatch 调，handler 勿调** |
| `util.find_player` | `llm/util.lua:10` | `(ctx)` → player 或 nil | build/give 取玩家 |

**示例（solve_layout 内求解单个子工厂）：**
```lua
local engine = require("engine")
local live_pack = require("engine.live_pack")   -- 需 vendored
local pack = live_pack.get()                     -- 缓存的 game pack
local okp, perr = problem.load(sub.problem, pack)
if not okp then return nil,nil,{code="E_VALIDATION", detail=perr} end
local result, serr = engine.solve.run(sub.problem, pack)
if not result then return nil,nil,{code="E_JOB_FAILED", detail=serr} end
-- result.blueprint.blueprint.entities 已是含 interpose-*-port 的实体表
```

**与预期不同的点（以源码修正）：**
- `engine.solve` 的 `pack` 参数**必须**在调用时提供；mod 内无默认 pack。**这是接口闭合的前置硬依赖**（见 R0）。
- `solve.job_new` 不收 pack，pack 在 `job_step` 才收——job 模式跨 tick 需持久化 job 对象（句柄仓库）。
- `codec.encode` 吃**字符串**不是表；务必先 `json.encode`。
- `problem.load` **不**强制 100×100 上限（仅查 `area` 形状），故 Q6 闸门必须在 `validate_layout` 自行实现（不能指望引擎拒绝）。

---

## 6. 实现风险与待确认项 `[需确认]`

### 6.1 接口闭合前置依赖（不解决则 4 handler 无法跑通）
- **R0（阻断）`live_pack` 未 vendored**：`engine.solve`/`engine.validate` 都需要 `pack`，而 mod 内仅有 `control.lua`+`llm/`+`engine/`，**没有 pack 构建器**。`interpose-src/mod/interpose/scripts/live_pack.lua:158` 是上游 Interpose 的运行时 pack 构建器（M6 F10），`poc0-smoke_0.1.0/scripts/live_pack.lua` 也有一份。**Phase 2 必须将其迁入** `factorio-llm-mcp`（建议 `engine/live_pack.lua`，并 `require("engine.live_pack")`）。否则 `solve_layout`/`validate_layout` 无法获得 `pack` → 全链路断裂。
- **R0b 句柄仓库**：需新增 `llm/layout_store.lua`（lay-N）、可选 `llm/ghost_store.lua`（g-N）、可选 job 仓库。否则 `payloadRef{handle}` 无存储后端。
- **R0c `strip_port_markers`**：必须实现（§3.5），否则 `build_ghosts`/`give_blueprint_item` 会把非游戏原型 `interpose-*-port` 当 ghost 创建而失败。

### 6.2 设计风险
- **R3（最大风险）跨子工厂连线**：引擎不解跨子工厂端口；composer 手动加 belt/pipe，能否被 `engine.validate` 的 `flow.check` 接受（朝向/无碰撞/物品到口）未实测。v1 先保证“相邻点对点直连”最小集。
- **R1 多产物**：Interpose 对多产物配方降级（单链，`solve.lua:332-335`、`mcp-contract.md:603`）。v1 策略：主产物建子工厂；非主产物若下游有消费→自然成下游输入口，若无人消费（voided>0）→infinity-chest sink；advanced oil 等完全多产物且无承接→拒绝并建议 `routes[]` 选单产替代（`[需确认]MULTI`）。
- **R2 面积/分块**：单子工厂 ≤100×100（Q6）；整链超界需分多子蓝图（`[需确认]SPLIT`）。
- **R5 电力/水**：`netRaw` 水/蒸汽需求反推发电与泵（`mcp-contract.md:816`）v1 暂按裸机+上沿杆链，不建模矿脉丰度。
- **R6 机台数误差**：不建模 beacon/模块（裸机），ghost 机台数=M2 理论值，验收 #4 允许偏差并标注（`[需确认]BEACON`）。
- **R8 编码互逆**：`codec.decode`↔`encode` 同 0 版 stored-block zlib；`entity_number` 重排一致、icon/tile 保留（`solve.finish:1011` 已连续编号）。
- **R9 性能**：纯 Lua zlib 对 MB 级串极慢（`mcp-contract.md:770`）；单子蓝图应 ≤4KB 走 RCON，超大 `helpers.write_file`（`for_player`+预建目录）。

### 6.3 `[需确认]` 清单（Phase 2 开工前须收敛）
- **`[需确认]PACK`**：`live_pack.lua` 迁入路径与命名（`engine.live_pack` vs `llm.live_pack`）；是否需 `require` 在 `control.lua` 解析期。
- **`[需确认]TIERS`**：belt/underground/inserter 档位来源——`req.tiers` 必填，还是 `choose_tiers(pack)` 取最快档？契约 §3.9 `tiers` 必填但禁止硬编码层级（PoC-B 教训），需在 MCP 层面对 base/SA 选档（但 M3 写工具 SA 下被拒，故仅 base 档）。
- **`[需确认]JOB`**：`solve_layout` 是否实现契约 §1.7 的 job 模式（create/step 跨 tick + 句柄 + 进度回报），还是 v1 直接 `engine.solve.run` 同步（子工厂规模小、在预算内）？影响是否需要 job 仓库。
- **`[确认]RECIPE`**：`create_entity{name="entity-ghost", recipe=...}` 是否支持 `recipe` 实参；否则创建后 `g.recipe=...` setter（R-34 注意）。
- **`[需确认]SINK`**：`infinity-chest` 的 `infinity_settings` 精确字段（dump vs remove、filters 形状），契约 §5 Q3。
- **`[需确认]GIVE`**：>4KB 时按任务 Q5 落盘返路径，还是仍 `player.insert` 物品（与契约 §3.14 一致）？建议两者皆做。
- **`[需确认]HASH`**：落盘文件的 `sha256` 如何计算（codec 仅 adler32）；是否需要 sha256 或省略。
- **`[需确认]MULTI`**：多产物节点的“换单产替代配方”在 `decompose_chain` 哪一步发生、如何查 `chain.routes`。
- **`[需确认]SPLIT`**：整链 >100×100 时多子蓝图的拼接/编号策略（验收 #2/#3 的“单蓝图”定义）。
- **`[需确认]BEACON`**：beacons/modules 是否进 M3 v1（否→验收 #4 以裸机理论值为准）。
- **`[需确认]DIR`**：`helpers.write_file` 子目录预建方式（R-33：`script-output/factorio_llm_mcp/` 需在 mod 初始化时建一次）。
- **`[需确认]SPAN`**：跨子工厂直连的最大曼哈顿跨度 / 单 belt 速率上限（决定哪些对可直连、哪些需 buffer/绕行）。

---

## 7. 对 M3 九条验收门槛的落地映射（§4 of m3-design）

| 验收 | 落地方式 |
|---|---|
| 1 无重叠 | `validate/placement.lua` `collision` 检查 + composer 平铺留 GAP |
| 2 端口连通 | composer 加 belt 后整图 `engine.validate.run` 的 `flow.check`（`connectivity`） |
| 3 供电达标 | 上沿杆链 / `engine.power.cover` |
| 4 配比达标 | `tiers.machine=node.machineType`；裸机偏差按 `[需确认]BEACON` 标注 |
| 5 副产品 sink | §3.4 infinity-chest；`voided>0` 必落 sink |
| 6 蓝图串可逆 | `codec.encode`→`codec.decode`→重建 tree 与 M2 等价（{节点集,machineMix,netRaw,byproducts.voided}） |
| 7 范围门控 | §4.1 SA 闸门自动 `E_SURFACE_DISABLED`；base 正常 |
| 8 可回滚 | `ghost_store` 的 g-N 句柄 / `clear_ghosts` 按 area；不碰真建筑 |
| 9 性能预算 | 子工厂 ≤ 契约分档；`validate`≤1s；`build_ghosts`≤2s（≤300 实体）；>4KB 落盘 |

---

## 8. 交付物清单（本文件即交付）
- 本文件：`m3-handlers-design.md`（实现级设计）
- Phase 2 待建文件（仅列清单，本阶段不写）：
  - `llm/solve_layout.lua`、`llm/validate_layout.lua`、`llm/build_ghosts.lua`、`llm/give_blueprint_item.lua`
  - `engine/live_pack.lua`（迁入）、`llm/layout_store.lua`、`llm/ghost_store.lua`、`llm/strip_port_markers.lua`（或并入 build/give）
  - `llm/dispatch.lua` 4 处改动（§4.1）
