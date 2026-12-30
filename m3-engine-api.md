# M3 引擎集成 API 规格（Interpose 几何/求解引擎 → mod handler）

> 文档定位：实现级规格，供后续 4 个 handler 作者照着调用 `engine/`（已 vendored 进 `m1-mods/factorio-llm-mcp_0.1.0/engine/`）。
> 所有 Lua 签名 / 字段均从 `engine/` 实际源码读出（非凭记忆）。拿不准处标注 **`[需确认]`**。
> 配套背景：M2 `derive_supply_chain` 产出 `chains[]`，每链含 `tree`（需求树，节点带 `item/kind/recipe/makes/time/rate/machineType/craftingSpeed/machines/children[]/products[]`）。M3 把这些树落成可放置 blueprint 串。

---

## 0. 结论速览（先读这段）

- 引擎**逻辑层自包含**：纯 Lua 5.2，无 `scripts.*`、无 `live_pack`、不调用任何 `game.`/`script.`/`data.`/`prototypes.` 运行时全局（grep 全引擎仅 1 处注释提到 "prototypes"，非调用）。可在 control 阶段被 mod require 并调用。
- 但引擎**不是黑盒"配方→蓝图"**：`problem` 需要**显式几何**（area 矩形 + 各 port 的瓦片坐标 + tiers），它才做布局/路由/校验。M3 handler 必须自行决定**面积与端口排布**，或改用 `auto_inputs`/`auto_tiers` 让引擎自动选。
- 引擎**不构建 `pack`**：`pack`（recipes/resources/machines/belts/... 数据表）是调用方的入参。原 Interpose 的 `live_pack` 构建器已被移除，vendored 引擎里**没有 pack builder** → M3 必须新增一个从 `prototypes` 构建 `pack` 的模块（M2 的 `derive_supply_chain` 已经示范了读 `prototypes.*` 的写法，可复用）。
- 引擎输出引用 **4 个 Interpose 专属实体名**（`interpose-input-port`、`interpose-output-port`、`interpose-fluid-input-port`、`interpose-fluid-output-port`）。vendored mod **当前没有 `data.lua` 定义这些原型** → 这是 M3 ghost 放置的**最大缺口**（见 §6）。
- `fraction` 自定义 metatable **引擎不会自动注册**：跨 tick 用 `job_step` 且把 job 存 `storage` 时，mod 须 `script.register_metatable(...)`（见 §5）。同步 `engine.solve` 一次性跑完则不需要。
- codec：`engine.codec.blueprint_string` 与 `llm/blueprint_string.lua` **字节相同**，两者 `encode(json_text)` 都产出标准 `0+base64(zlib(JSON))`，但入参是 **JSON 文本字符串而非 table**。

---

## 1. `engine.solve` 调用契约

入口模块：`require("engine")`（即 `engine/init.lua`）。它暴露：

```lua
engine.solve(problem, pack)        -- 同步一次性求解
engine.job_new(problem)            -- 建 job（纯数据，可存 storage）
engine.job_step(job, pack, budget) -- 推进 job 一步（用于跨 tick 分摊）
engine.validate(bp, pack, opts)    -- 校验蓝图表（= validate.run）
engine.fraction                    -- 暴露 fraction 模块（含 fraction.metatable）
engine.blueprint_string            -- 暴露 codec（= engine.codec.blueprint_string）
engine.auto / engine.auto_tiers    -- 自动选输入/选 tier（详见 §2）
engine.problem / engine.rows / ... -- 其余子模块（一般不直接调）
```

### 1.1 `engine.solve(problem, pack)` （`engine/init.lua:23`）

```lua
-- 签名（从源码读出）：
function engine.solve(problem, pack)
  -- problem: table（raw problem，见 §2）
  -- pack:    table（游戏数据快照，见 §5/§6）
  -- 内部按 problem.kind 分派：
  --   "fluid"      -> engine.fluids.solve(problem, pack)
  --   "oil"        -> engine.placement.oil.solve(problem, pack)
  --   auto_inputs   -> solve.run_auto(problem, pack)
  --   其他(含缺省)  -> solve.run(problem, pack)
  -- 返回： (result, errors)
  --   result 非 nil 时：见下「result 结构」
  --   result 为 nil 时：errors 是 issues 列表（{code,message,hint}）
end
```

- 同步路径 `solve.run`（`solve.lua:968`）就是 `while not job.done do job_step(job, pack, math.huge) end`，**一个 tick 内跑完**。大区域可能很慢（路由上限 `routing.MAX_TOTAL_EXPANSIONS = 100000` 次扩展），远程接口调用里可接受，但对超大区域应改用 §7 的逐步 API。
- `result` 结构（来自 `solve.finish`，`solve.lua:1003-1075`）：

```lua
result = {
  blueprint = {                      -- 这就是 Factorio 蓝图表的 Lua 形态
    blueprint = {
      item   = "blueprint",
      label  = "Interpose: <item> <rate>/s" | "Interpose: transport N items" | "Interpose: N products" | "Interpose: <fluid> from N pumpjacks",
      entities = { ... }             -- 见下「实体坐标/朝向/名」
    }
  },
  report    = validate.run 的结果 {ok, errors, warnings},  -- solve 内部已校验过
  plan      = { steps={}, inputs={}, warnings={} },        -- 机器/配方/速率计划
  layout    = { rows={}, entities={} },                    -- 行模板布局
  warnings  = plan.warnings,
  rate      = p.output and p.output.rate,   -- fraction 或 nil（"max" 时被算出）
  rate_max  = p.output and p.output.rate_max or nil,
  -- 以下为可选/条件字段：
  scale     = job.scale>1 and job.scale or nil,   -- 实际产能 = 目标/scale
  capped    = job.turn_capped or job.capped or nil, -- {asked, why}
  area      = <candidate.area>,  -- 仅 run_auto 时
  auto_inputs = <input items>,   -- 仅 run_auto 时
  power     = { unpowered = n, ... }, -- 仅 problem.tiers.poles 非空时
}
```

**放置后的实体坐标/朝向/名**（来自 `solve.finish` 的 `port_entity` `solve.lua:23-30` 与 `rows.entity` `rows.lua:83-91`，machine 的 `recipe` 由 `rows.lua:1041/1141` 设置）：

```lua
entities[i] = {
  entity_number = i,                       -- 整数，finish 依次编号
  name    = "<tier 实体名>" | "interpose-input-port" | "interpose-output-port"
          | "interpose-fluid-input-port" | "interpose-fluid-output-port",
  position = { x = number, y = number },   -- 瓦片中心点（.5 结尾）
  direction = <0|4|8|12|...>,              -- 仅当非 NORTH(0) 时存在
  recipe  = "<recipe 名>",                -- 非熔炉类制造机（组装机/化工厂等）才有；真熔炉没有
  tags    = { interpose_item = "<item>" },-- 仅 port 实体；key 常量为 blueprint.PORT_ITEM_TAG="interpose_item"
}
```

> 注意：handler 读 `result.blueprint.blueprint.entities` 即可拿到全部实体（名/坐标/朝向/配方/端口物品）。但 port 实体的 `name` 是 Interpose 专属名（见 §6 缺口）。

### 1.2 `engine.job_new(problem)` （`engine/init.lua:45` → `solve.lua:248`）

```lua
function solve.job_new(raw_problem)
  return { phase = "start", raw = raw_problem }   -- 纯数据，无函数，可存 storage
end
-- 说明：只接收 problem，不接收 pack。pack 在每次 job_step 传入。
```

### 1.3 `engine.job_step(job, pack, budget)` （`engine/init.lua:49` → `solve.lua:812`）

```lua
-- 推进 job 一步，最多消耗 budget 次路由搜索步。返回：已用步数(number)；job.done 时返回 0。
function solve.job_step(job, pack, budget)
  -- job:    engine.job_new 产出的 job 表（会被原地修改，累积大量内部字段）
  -- pack:   table（同 engine.solve 的 pack）
  -- budget: number（搜索步预算；建议传 routing.MAX_TOTAL_EXPANSIONS 或按其面积缩放）
  -- 副作用：job.done / job.result / job.errors 在结束时被设置
  -- 完成判定：while not job.done do engine.job_step(job, pack, budget) end
end
-- job 内部字段（部分）：phase, raw, p, k, route, base, plan, layout, counter,
--   turns, turn, round, retry, errors_of, copies, sides, options, option, scale,
--   rates0, capped, ...  —— 其中 rates0/scale/options 含 fraction 值（见 §5）。
```

> `solve.finish` 是 `job_step` **内部**调用的（不在 handler 应直接调的清单里）。handler 只需 `job_new`→循环 `job_step`→读 `job.result`/`job.errors`。

### 1.4 错误处理约定

- 失败：`engine.solve` 返回 `(nil, errors)`；`errors` 为 `issues.new` 列表，每项 `{code, message, hint}`（`issues.lua:6`）。`code` 稳定（如 `"area-too-small"`、`"no-route"`、`"belt-too-slow"`、`"unsupported-balancer"`、`"unknown-tier"` 等），可用于条件分支/翻译。
- 引擎自身 bug 风险：finish 内部若 validator 拒绝自己产出的布局，会以 `code="internal"` 返回（提示上报）。

---

## 2. `problem` 构造（从 `derive_supply_chain` 的 tree 节点）

`problem.load`（`problem.lua:71`）把 raw problem 归一化成内部 `p`（含 `p.kind/p.output/p.outputs/p.inputs/p.fluid_inputs/p.area/p.resources/p.obstacles/p.tiers/p.surface`）。**关键：引擎要的是显式几何**，不是"给我配方我帮你排"。

### 2.1 raw problem 最小形状（craft，单输出）

```lua
local raw_problem = {
  kind = "craft",                 -- 缺省即 "craft"；可选 "transport"/"mine"
  output = {
    item     = node.item,         -- 来自 tree 节点：node.item
    rate     = node.rate,         -- items/s；number 或 "n/d" 字符串，或 "max"
                                  -- node.rate 是 M2 算出的 items/sec（number），可直接给
    position = { x = 9.5, y = 0.5 },  -- 瓦片中心(.5)；handler 决定放哪
    direction = 4,                -- 0=N 4=E 8=S 12=W（仅四向）；输出口朝东
  },
  inputs = {
    { item = child.item, position = { x = 0.5, y = 0.5 }, direction = 4 },  -- 每个 ingredient 一个输入口
    -- child 来自 node.children[]，child.item / child.type
  },
  area = { {0, 0}, {20, 12} },    -- [[x1,y1],[x2,y2]]，x1<x2 且 y1<y2；handler 决定大小
  tiers = {
    machine    = node.machineType,   -- 来自 tree 节点：node.machineType（如 "assembling-machine-2"）
    belt       = "transport-belt",
    underground= "underground-belt", -- 可留空让引擎按 belt 同速补（catalogue.belt_family）
    inserter   = "inserter",
    -- 以下可选：splitter/furnace/poles/pole/drill/long_inserter
  },
  -- 可选：obstacles={{x,y},...}  resources={{name,x,y},...}(mine)  surface={...}  max_lanes/max_chains
}
```

> **端口位置与面积是 handler 的布局决策**，引擎不代劳。最小可行做法：输出口放东边中点、输入口沿西边一字排开朝东、面积给一个保守矩形（如 20×12）。若给的面积太小，引擎会回 `area-too-small` 并（在 `code` 中）给出所需尺寸 `e.size={w,h}`（`auto.lua:224`）→ handler 可据此重试放大。
>
> `node.rate` 作为 `output.rate` 传给引擎：引擎会反算机器数量并据此排 `rows`。这与 M2 `node.machines` 是同源计算，但引擎会按真实 tiers 重算，以引擎结果为准。

### 2.2 让引擎自己排版（更简单，推荐给单节点快速落地）

引擎提供两条"少给几何"的捷径，handler 可二选一或组合：

- **`auto_inputs = true`**：raw problem 只给 `output`（含 `position/direction/rate` 与 `area`），`inputs` 留空。引擎 `auto.candidates`（`auto.lua:63`）会反推所需输入物品，并在 `area` 内枚举若干候选面积/输入排布，逐个 `solve.run` 直到有一个能放下并路由（`engine.solve` 内部走 `solve.run_auto`）。返回结果带 `result.area` 与 `result.auto_inputs`。
- **`engine.auto_tiers.pick(raw, pack, options, goal)`**（`auto_tiers.lua:27`）：给定候选 `options={belt={...},machine={...},inserter={...}}`，按目标 `"adequate"|"best"|"cheap"|"dopest"` 自动逐级提升 tier 直到 `solve.fits` 通过。适合"玩家没指定具体机器/ belt"的场景。

> 组合用法：`auto_tiers.pick` 先定 tiers → 得到带 tiers 的 `raw` → 设 `auto_inputs=true` → `engine.solve(raw, pack)`。这样 handler 只需给"目标物品 + 速率 + 一块玩家选区"，其余交给引擎。这是 M3 单节点落地最省事的路径。

---

## 3. `engine.validate.init` 契约

`engine.validate(bp, pack, opts)`（`engine/init.lua:56`）即 `validate.run(bp, pack, opts)`（`validate/init.lua:24`）。

```lua
-- 签名（源码）：
function validate.run(bp, pack, opts)
  -- bp:   蓝图表，接受 {blueprint={entities=...}} 或 {entities=...}
  -- pack: 同 engine.solve 的 pack
  -- opts: { area = {{x1,y1},{x2,y2}}, resources = {["x,y"]=资源名} }  （均可选）
  -- 返回：
  --   { ok = bool, errors = {...}, warnings = {...} }
  --   每项 error/warning = { code, entity=entity_number|nil, position={x,y}|nil, message, hint? }
end
```

- `solve.finish` **内部已调用 `validate.run`**（`solve.lua:1032`），所以 `engine.solve` 的成功结果已自带校验通过。M3 正常流程里**不必再显式调一次**。
- 显式调用 `engine.validate` 的适用场景：校验外部传入的蓝图串（先 `codec.decode`→`json`→`table`）、或在放置前用玩家实际选区 `opts.area`/地表资源 `opts.resources` 复校。
- 内部 `validate.fluids(entities, pack)`（`validate/init.lua:75`）负责管道校验，一般不直接调。

---

## 4. codec 兼容性（蓝图串编解码）

模块：`engine.codec.blueprint_string`（`engine/codec/blueprint_string.lua`），`require("engine")` 后暴露为 `engine.blueprint_string`。

```lua
-- 签名（源码）：
function codec.encode(json_text)  -- json_text: string（JSON 文本！不是 table）
  -- 返回： "0" .. base64( zlib_stored(json_text) )
  -- 即标准 Factorio blueprint string（版本字节 '0' + base64(zlib(JSON))）
  -- 注意：zlib 头 0x78 0x01 = 不压缩的 stored 块，Factorio 照常读取
end
function codec.decode(text)       -- text: blueprint string
  -- 返回： json_text(string) 或 nil, message
end
codec.looks_like(text) -> bool    -- 判断是否像蓝图串（^%s*0[%w+/=%s]+$）
codec._inflate / codec._base64_decode  -- 仅供测试/调试
```

### 4.1 是否为标准 blueprint string？

**是**。`encode` 产出 `0+base64(zlib(JSON))`，与游戏原生蓝图串格式完全一致，可被 `game#import_blueprint_string` / `player.build_from_cursor` / `surface.create_entity{name="entity-ghost",...}` 等直接消费。

### 4.2 与 `llm/blueprint_string.lua` 的关系（建议复用哪个）

- 两份文件**逐字节相同**（头部注释、inflate/huffman/base64/adler32 实现完全一致）。`llm/blueprint_string.lua` 是 M2 时期放进 `llm/` 的同一份副本。
- `engine.codec.blueprint_string` 是 vendored 引擎的**权威副本**。建议：
  1. mod 的 codec 入口统一指向 `require("engine.codec.blueprint_string")`，删除/不维护 `llm/blueprint_string.lua` 那份副本，避免日后两处分叉漂移；
  2. 若暂不便删 `llm/` 副本，至少让 handler 全部走 `engine.blueprint_string`，不要两套混用。
- 两者 `encode/decode` 语义无差异，不存在"功能二选一"，只有"代码单一来源"的工程建议。

### 4.3 从 `result.blueprint` 到可放置蓝图串的最小序列

`codec.encode` 吃 **JSON 文本字符串**，所以必须先把 `result.blueprint`（Lua table）序列化成 JSON：

```lua
local json_text = helpers.table_to_json(result.blueprint)  -- Factorio 2.x control 原生 API
local bps = engine.blueprint_string.encode(json_text)       -- 标准蓝图串
```

> `helpers.table_to_json` 是 control 阶段原生函数，输出即 Factorio 蓝图 JSON（`result.blueprint` 本就是 `{blueprint={item,label,entities}}` 形态）。**`[需确认]`**：`helpers.table_to_json` 对 `tags`/`recipe`/`direction` 等子字段的序列化是否与游戏导入器期望逐字段一致（理论上一致；建议 handler 落地后用真实选区实测一次 import）。
> 备选：若偏好纯 Lua 序列化，可用 `llm/json.lua`（dkjson）的 `encode`；但 codec 本身不提供 JSON 序列化，这一环必须由 mod 提供。

---

## 5. 类型 / metatable 注册（调用 engine 前的 require 与初始化清单）

### 5.1 确切 require 顺序与副作用

只需一行顶层 require（control 解析期执行，符合 `control.lua` 的"require 只能在解析期"硬规则）：

```lua
-- 在 handler 模块顶部（解析期）：
local engine = require("engine")   -- engine/init.lua
```

`engine/init.lua` 内部已按依赖顺序链式 require（源码 7-40 行），依次加载：
`model.fraction → issues → ratios → blueprint → problem → placement.rows → routing.init → score → codec.blueprint_string → power → fluids → placement.oil → solve → auto_tiers → auto → validate.init`。
这些 require **无副作用**：不写 `_G`、不调用任何 Factorio API、不注册 metatable、不创建实体。加载结果只是构造模块表。

### 5.2 必须做的一次性注册（仅限跨 tick 场景）

```lua
-- 仅当使用 engine.job_new + engine.job_step 跨多个 tick，并把 job 存入 storage 时才需要：
script.register_metatable("engine.fraction", require("engine.model.fraction").metatable)
```

- 原因：`fraction` 值是带自定义 metatable 的 userdata/table（`fraction.lua:5-8` 暴露 `fraction.metatable`，注释明确写"the mod registers it (script.register_metatable)"）。job 内部含 `rates0/scale/options` 等 fraction 字段，存 `storage` 跨存档/跨 tick 反序列化时必须注册该 metatable，否则 fraction 失去运算能力。
- 若只用 `engine.solve` 同步一次性跑完（job 是局部变量、永不被序列化），**不必注册**——但注册亦无副作用，建议统一加上以兼容未来改为逐步求解。

### 5.3 是否污染全局？

**不污染。** 引擎内所有自定义类型都用 `local` 表 + `setmetatable`，不写 `_G`：

| 模块 | metatable / 类型 | 是否写 _G |
|------|------------------|-----------|
| `model/fraction.lua` | `fraction.metatable`（局部 `mt`，暴露为 `engine.fraction.metatable`） | 否（仅作为模块字段返回） |
| `model/heap.lua` | `heap.__index = heap`（局部） | 否 |
| `model/transform.lua` | 纯函数 + `transform.ALL`/`INVERSE` 常量表（局部） | 否 |
| `model/direction.lua` | 纯常量表 `direction.NORTH/EAST/...` + `VECTORS`（局部） | 否 |
| `model/category.lua` / `model/furnace.lua` | 纯函数表（局部） | 否 |

唯一"暴露给外部"的对象是 `engine.fraction.metatable`（需如上手动 `register_metatable`）。不会自动注册，也不会污染全局命名空间。

### 5.4 引擎各子模块在 solve 流程中的角色（简述）

| 模块 | 角色 |
|------|------|
| `solve.lua` | 总流水线：problem→ratios→rows 布局→routing→validate→finish；含 `job_new/job_step/finish`、`run/run_auto`、`fits`、`copies_for`、`turn_order` |
| `problem.lua` | `problem.load` 归一化/校验 raw problem（area/ports/tiers/resources/obstacles），产出内部 `p` |
| `ratios.lua` | 阶段1：按配方数据算每台机器数量（`machines_exact = r·t / (a·s)`），展开配方树成 `plan` |
| `placement/rows.lua` | 阶段3：行模板布局（机器+插入器+输入输出带），`rows.place/max_rate/split/halve` |
| `routing/init.lua` | 阶段4：A* 瓦片网格带/地下带布线；`route_new/route_step/into_port/new_counter`，受 `MAX_TOTAL_EXPANSIONS=100000` 限制 |
| `validate/*` | 终校验：placement（碰撞/越界）+ flow（物品流向）+ fluids（管道）；`validate.run` |
| `blueprint.lua` | 蓝图表↔内部模型（`blueprint.load`），定义 port 实体名常量与 `PORT_ITEM_TAG` |
| `codec/blueprint_string.lua` | 蓝图串编解码（见 §4） |
| `catalogue.lua` | 按功能把 pack 实体分族（belt/machine/inserter/drill/pipe/furnace），`default/pipes/belt_family` |
| `model/*` | 底层类型：fraction（有理数）、heap（路由优先队列）、direction/transform/category/furnace |
| `power.lua` | （M11）按 tiers.poles 给布局补电力杆并求覆盖 |
| `fluids.lua` / `placement/craft_fluids.lua` / `placement/oil.lua` | （M13）流体/油管/泵油井路由 |
| `score.lua` | （M15）`cheap` 目标下的原材料成本评分 |
| `auto.lua` / `auto_tiers.lua` | （M9e/M15）自动选输入端口/面积、自动选 tier |
| `issues.lua` | 统一错误结构 `issues.new(code,message,hint)` |

---

## 6. 运行时依赖确认（逐条）

| # | 检查项 | 结果 | 证据 |
|---|--------|------|------|
| 1 | 无 `scripts.*` 依赖 | ✅ 满足 | 全引擎 grep `scripts|live_pack` **零命中** |
| 2 | 无 `live_pack` 依赖 | ✅ 满足 | 同上；pack 改为调用方入参 |
| 3 | 不调用 `game.`/`script.`/`data.`/`prototypes.` 等运行时全局 | ✅ 满足 | 全引擎 grep 仅 `fluids.lua:589` 一处**注释**含 "prototypes"，非调用 |
| 4 | 可在 control 阶段（非 data 阶段）运行 | ✅ 满足 | 纯 Lua 5.2、无游戏 API 调用；`require("engine")` 在 control 解析期安全（无副作用） |
| 5 | 不依赖任何 Factorio 游戏内实体（纯几何求解） | ⚠️ **部分满足 / 有缺口** | 引擎**逻辑**确实不 require 实体原型；但**输出蓝图引用 4 个 Interpose 专属 port 实体名**（`interpose-input-port` 等，见 `blueprint.lua:7-11`），且 `fluids.lua:589` 注释明确"the mod's prototypes"——即假定 mod 的 data 阶段已定义这些原型。**vendored mod 当前没有 `data.lua`**（`Glob` 根目录 `*.lua` 无结果），故这些原型**不存在** → 见下"缺口 A" |
| 6 | 引擎自带 `pack` 构建器 | ❌ **不满足 / 缺口** | 引擎只**消费** `pack`，不构建。原 `live_pack` 构建器已不在 vendored 代码内（grep 无 `make_pack/build_pack/load_pack`）。mod 必须新增从 `prototypes` 构建 `pack` 的模块 → 见"缺口 B" |

### 缺口 A（最大风险）：port 实体原型未 vendored

引擎产出的蓝图含 `interpose-input-port` / `interpose-output-port` / `interpose-fluid-input-port` / `interpose-fluid-output-port` 四个实体。要能 ghost 放置或 import，mod 的 **data 阶段必须定义这四个原型**（原 Interpose 的 `data.lua` 内容，vendored 时未带入）。

- 选项 A（推荐）：把 Interpose 的四个 port 实体原型补进本 mod 的 `data.lua`（或 `data-updates.lua`）。之后 `result.blueprint` 即为合法 Factorio 蓝图，可直接 `encode`→放置。
- 选项 B：handler 在后处理时把 `interpose-*-port` 实体替换成别的标记实体（如常数 Combinator），改变语义，不推荐。
- **`[需确认]`**：这四个原型的确切字段（是否仅作 ghost 标记、是否需要对应 item、碰撞框尺寸）需对照原 Interpose `data.lua` 补齐；本文档假设 mod 会补，具体字段不在引擎源码范围内。

### 缺口 B：`pack` 必须由 mod 从 `prototypes` 构建

`pack` 字段（从 `problem.lua`/`catalogue.lua`/`ratios.lua`/`blueprint.lua`/`routing` 的使用反推，**[需确认]** 各子字段名建议 handler 对照运行时 `prototypes` 实测）：

```lua
pack = {
  recipes = { [name] = {                      -- 必须有
      ingredients = { {type="item"|"fluid", name, amount|amount_min,amount_max, probability? }, ... },
      results     = { {type="item"|"fluid", name, amount|... }, ... },
      categories  = { "crafting", ... },      -- 数组（2.1 复数形式）
      -- surface_conditions? energy? 由 ratios.on_surface 读 r.surface_conditions（[需确认]）
  } },
  resources = { [name] = {                    -- 采矿业(mine/oil)需要
      category = "basic-solid"|..., results = { {type="item"|"fluid", name, amount?} }, ...
  } },
  machines = { [name] = {                     -- tiers.machine
      categories = {"crafting",...}, crafting_speed = number, fixed_recipe = <或 nil>
  } },
  belts = { [name] = { speed = number, items_per_second = number } },      -- 仅 items_per_second 被 catalogue 读
  undergrounds = { [name] = { speed = number, max_distance = number } },
  inserters = { [name] = {                    -- 含 long_inserter（reach=2 者）
      pickup_position = {x,y}|{0,0}, rotation_speed = number, burner = <bool?> } },
  splitters = { [name] = { speed = number } },
  poles = { [name] = { size = {w,h}, supply_area? } },                     -- tiers.poles
  drills = { [name] = { categories = {...}, mining_speed = number, burner=?, fluid_boxes = {...} } },
  pipes = { [name] = { underground = number|nil } },                       -- validate.fluids / catalogue.pipes
  furnaces = { [name] = { categories={...}, crafting_speed=number } },     -- 可选；缺省回落到 machines
  buildable = { [name] = true },            -- 可选；catalogue.usable 仅在非 nil 时检查（缺省全部可用）
  surface_properties = { [prop] = number }, -- 可选；ratios.on_surface 缺省取值
  -- fluids? : 未见到 pack.fluids 被读取（[需确认]）
}
```

- 构建启发：M2 `derive_supply_chain.lua` 已示范 control 阶段读 `prototypes.recipe` / `prototypes.fluid` / `prototypes.get_entity_filtered({filter="type",...})` 的写法（注意 2.1.24 用 `pcall` 包裹字段读取、`crafting_speed` 是**方法** `e.get_crafting_speed()`）。`build_pack()` 可复用同一套读取原语，按上表组装。
- **`[需确认]`**：上表子字段名依据引擎对各 `pack.*` 的**读取**反推，未逐文件穷尽验证每个键；建议 handler 作者在实现 `build_pack` 时对照 `catalogue.lua`/`ratios.lua`/`blueprint.kind_of`/`validate.fluids` 的字段访问做实测校准。

---

## 7. 从 mod handler 调用的极简序列（最小正确顺序）

以下示意放在 `llm/` 命名空间、被 remote interface 调用时（同步一次性求解；要跨 tick 分摊见注释）：

```lua
-- llm/place_subfactory.lua  (control 阶段)
local engine = require("engine")                 -- 1) 解析期 require 整引擎（无副作用）
script.register_metatable("engine.fraction",      -- 2) 仅当跨 tick 用 job_step+storage 时需要；同步求解可省
  require("engine.model.fraction").metatable)

-- 假设 pack 已构建好（见 §6 缺口 B；可缓存到全局，避免每请求重建）
local pack = build_pack()   -- 由 handler/共享模块实现：读 prototypes -> pack

local function place_from_tree_node(node, area, surface)  -- node = derive_supply_chain 的 tree 节点
  -- 3) 构造 raw problem（这里用 auto_inputs 让引擎自排版，最简）
  local raw = {
    kind = "craft",
    output = { item = node.item, rate = node.rate,
               position = { x = area[2][1] - 1.5, y = (area[1][2] + area[2][2]) / 2 },
               direction = 4 },
    area = area,                       -- {{x1,y1},{x2,y2}}，玩家选区
    tiers = { machine = node.machineType,    -- 来自 M2 tree 节点
              belt = "transport-belt", underground = "underground-belt",
              inserter = "inserter" },
    auto_inputs = true,                -- 让引擎自己决定输入口与面积候选
    -- best_effort = true,             -- 可选：目标超带速时按最大产能落地并说明
  }
  -- 4) 同步求解（control 调用内一次跑完；大区域改用 engine.job_new/job_step 跨 tick）
  local result, errors = engine.solve(raw, pack)
  if not result then
    return nil, errors   -- errors: {code,message,hint}[]
  end
  -- 5) 结果已被引擎内部 validate 过；如需用玩家真实选区复校：
  -- local rep = engine.validate(result.blueprint, pack, { area = area })
  -- 6) 序列化为可放置蓝图串（codec.encode 吃 JSON 文本，不是 table！）
  local json_text = helpers.table_to_json(result.blueprint)   -- [需确认] 字段序列化一致
  local bps = engine.blueprint_string.encode(json_text)       -- 标准 "0"+base64(zlib(JSON))
  return {
    blueprint_string = bps,
    entities = result.blueprint.blueprint.entities,  -- 名/坐标/朝向/配方/端口物品
    rate = result.rate, report = result.report,
  }
end

-- 调用方（remote 接口 / dispatch）拿到 place_from_tree_node 的返回后，
-- 用 bps 做 ghost 放置：player/character 持有蓝图物品并 build_from_cursor，
-- 或 surface.create_entity{name="entity-ghost", ...} 逐实体放置（需先解决 §6 缺口 A 的 port 原型）。
```

> 跨 tick 版本（大区域防卡 tick）：把 `engine.solve` 换成
> `local job = engine.job_new(raw); while not job.done do engine.job_step(job, pack, budget) end; result, errors = job.result, job.errors`，
> 并把 `job` 存 `storage` 跨 tick 推进（此时 §5.2 的 `register_metatable` 必做）。

---

## 8. 标注 `[需确认]` 汇总（给后续作者的清单）

1. **fluid 求解器返回结构**：`engine.fluids.solve` 的精确返回（oil 已确认是标准 finish 形状 `oil.lua:282`；fluids 求解器尾部未读，假定同形但需确认）。
2. **`pack` 子字段名**：§6 表中所有 `pack.*` 的内部字段名（belts.items_per_second、undergrounds.max_distance、inserters.pickup_position/rotation_speed/burner、drills.categories/mining_speed/fluid_boxes、pipes.underground、poles.size、machines.categories/crafting_speed/fixed_recipe、resources.category/results、surface_properties、是否用 pack.fluids）——按引擎读取反推，建议实测校准。
3. **`helpers.table_to_json` 序列化**：`result.blueprint` 经 `helpers.table_to_json` 后字段是否与游戏导入器逐字段一致（tags/recipe/direction）。
4. **port 实体原型**：§6 缺口 A 的四个 Interpose port 原型的确切定义应由 mod 的 `data.lua` 补齐，字段不在引擎范围内。
5. **`surface_conditions` / `surface`**：`problem.surface` 与 `pack.surface_properties` 的交互（`ratios.on_surface`）未深读，使用地表条件特性时需注意。
6. **`rate="max"` 行为**：`problem.load` 设 `o.rate_max=true`，引擎反算最大带速产能；`result.rate` 为算出值、`result.rate_max` 标记——多产品/流体/矿业的 `max` 限制见 `solve.copies_for`（`solve.lua:332`）。
