# M3 技术设计：需求树 → 可放置蓝图串（端到端方案）

> 文档性质：静态研究 + 技术方案设计（M3 设计者视角）。
> 约束：未启动 Factorio（环境拦截游戏进程），仅做静态分析与设计。所有结论均附文件:行号。
> 复用的既有资产：M2 `derive_supply_chain`（需求树）、Interpose 引擎（`engine/` 已含 solve/validate/codec）。
> 关键结论先行：
> - **写出侧 encode 已存在**（Interpose `codec.encode` + M1 vendored `blueprint_string.lua:329`），decode 侧也已在 `read_library.lua` 用 `codec.decode` 验证。
> - **`solve_layout` / `validate_layout` / `build_ghosts` / `give_blueprint_item` 在 `dispatch.lua` 中尚未注册路由**——它们只在 `mcp-contract.md` 里被定义，M3 需要新建这 4 个 handler 并接入 `ROUTES`。
> - 这 4 个工具属于 **derived/write**，在 SA 存档下会被 `dispatch.lua:49-51` 的 `E_SURFACE_DISABLED` 硬拒；M3 的构造行为限定 base/Nauvis（与契约 §1.9.6 一致）。

---

## 1. 端到端技术方案

### 1.1 输入：`derive_supply_chain` 的 `chains` 结构（真实字段，已读 `derive_supply_chain.lua`）

M2 产出 `data = { source, chains: [ chain, ... ] }`，每个 `chain`（`derive_supply_chain.lua:596-603`）含：

- `target`：目标物品名。
- `tree`：子工厂树。每个 `recipe` 节点（`expand()`，`derive_supply_chain.lua:302-364`）字段：
  - `item, depth, kind`（`recipe`/`resource`/`fluid-source`/`unknown`/`cycle`/`truncated`）
  - `recipe`（所选配方名）、`makes`（每批产出）、`time`（配方 energy，`:327-330`）
  - `machineType`（生产机原型名）、`craftingSpeed`、`machines`（维持根目标 1 个/秒所需机台数，`:343-345`）
  - `rate`（该节点实际产出速率，根=1.0，`:289`）、`credited`（M2.5 信用缩放置 true，`apply_credit` `:445`）
  - `products[]`：该配方**全部产物**含主副（`recompute_flows` `:386-392`，各 `{name,type,amount,rate,isMain}`）
  - `children[]`：配料子节点，各带 `need`（配料量）、`type`（`:357-359`）
- `netRaw[]`：摊平后的净原料需求（`flatten` `:465-479`，按 amount 降序，`derive_one` `:567-587`）。
- `routes[]`：>1 条前向配方的 intermediates 的替代路线（`collect_routes` `:521-546`）。
- `machineMix`：按 `machineType` 汇总的全局机台数（`collect_mix` `:549-557`）。
- `byproducts[]`：链级副产/销毁核算（`collect_byproducts` `:496-518`），每元素 `{name,type,rate,consumed,used,voided}`。

契约层字段口径见 `mcp-contract.md:788-827`。

### 1.2 处理：五段流水线

```
chains[]  ──[A] 链分解──▶  problem[]  ──[B] solve+validate──▶  layout[] (含 interpose-*-port marker)
                                                                   │
                                              [C] 几何排布+连线+缓冲  │
                                                   [D] 配比供电/水/流体网 │
                                                   [E] beacons/modules(可选) │
                                                   [F] 副产品 sink(据 voided) │
                                                                   ▼
                                              [G1] strip_port_markers → [G2] validate(再校验)
                                                   [G3] codec.encode ─▶ "0"+base64(zlib(json))
                                                                   │
                                              [H] build_ghosts(落成 ghost) / give_blueprint_item(交付)
```

- **[A] 链分解（复用 M2 输出，新建映射）**：遍历 `tree`，对每个 `kind=="recipe"` 且 `machineType != nil` 的节点产出一个 `problem`（`mcp-contract.md:557-571`）：
  - `output = { item = node.item, rate = node.rate, position, direction }`
  - `inputs` = 聚合 `children`（同 item 求和 `need`），`fluid_inputs` = 类型为 fluid 的 children
  - `area` = 子工厂矩形（≤100×100，`mcp-contract.md:592` 硬约束），`tiers` = 调用方指定（`mcp-contract.md:602` 禁止硬编码层级）
  - `machineType` → `tiers.machine` 提示（仅参考，引擎按配方 category 选机）
  - **多产物**节点：Interpose 当前**不支持多产物配方**（`mcp-contract.md:603`），M3 需把每个非主产物按独立需求线处理或走替代路线（见 §3 风险 R1）。
- **[B] solve + validate（复用 Interpose 引擎 `engine/solve.lua` + `engine/validate/init.lua`）**：每个 `problem` → `solve.job_new/job_step`（job 模式跨 tick，`mcp-contract.md:134,594`）→ `layout`（含 4 个 `interpose-*-port` marker，`blueprint.lua:7-10`）。再 `validate_layout`（`mcp-contract.md:605-628`，**顺序硬约束：先 validate 后 strip**，`mcp-contract.md:628`）。
- **[C] 几何排布 + 连线 + 缓冲（M3 新建，最难点）**：Interpose 只解**单个**子工厂内部物流。跨子工厂的端口连线（上游 `interpose-output-port` → 下游 `interpose-input-port`）、子工厂平铺进总 area、缓冲（belt/chest）需要 M3 顶层编排层。
- **[D] 配比供电 / 水 / 流体网（部分复用）**：电力由 Interpose `power.cover` 已覆盖单机布局（`solve.lua:870-890`），但**跨子工厂统一电网**、`offshore-pump` 供水、`pipe` 流体网需在 M3 编排层接好（`engine/fluids.lua`、`engine/placement/craft_fluids.lua` 已有单机流体能力）。
- **[E] beacons/modules 建模（可选/M3 后期）**：M2/M3 当前 `moduleMultiplier` 恒 1.0（`mcp-contract.md:110,477`），引擎"permanently excluded"。若要逼近真实机台数，需新增建模，成本高。
- **[F] 副产品 sink（M3 新建）**：据 `byproducts[].voided > 0`（`collect_byproducts` `:506`），在对应副产输出口接 **void/sink 实体**（infinity chest / burner / 销毁器）。引擎无原生 sink 原语，需新增。
- **[G] encode（写出侧，已存在）**：`codec.encode(json_text)`（`interpose-src/engine/codec/blueprint_string.lua:329-357`；M1 vendored 同款 `m1-mods/.../llm/blueprint_string.lua:329`）→ `"0"+base64(zlib stored-block)`。先 `strip_port_markers`（`:630-657`，把 4 个 port 改名 `tiers.belt`/`pipe`）→ 再 `validate` → `encode`。
- **[H] 落成 ghost / 交付（M3 新建 handler）**：`build_ghosts`（`mcp-contract.md:659-692`）参考 Interpose `demo.build_blueprint`（`interpose-src/mod/interpose/scripts/demo.lua:206-255`）：`stack.set_blueprint_entities` + `stack.build_blueprint({build_mode=forced})` 生成 ghost（**永不 revive**）；`give_blueprint_item`（`mcp-contract.md:716-743`）把串交到背包/光标。

### 1.3 输出

1. 合法蓝图串 `"0"+base64(zlib(json))`（与 `read_blueprint_library` 的 decode 互逆，codec `decode:311` ↔ `encode:329` 同为 0 版、stored-block zlib）。
2. 游戏内 ghost：`build_ghosts` 落地的 `entity-ghost`，带 `recipe` 字段可读回（`mcp-contract.md:690`）。

---

## 2. 现有代码盘点（真读 + 行号）

### 2.1 `solve_layout.lua` / `validate_layout.lua`
- **现状**：**文件不存在**。`find . -name solve_layout.lua -o validate_layout.lua` 在 `poc0-interop` 下无结果。它们仅在 `mcp-contract.md` 被定义（`§3.9` 行 553-603、`§3.10` 行 605-628）。
- 真正可复用的求解/校验实现是 **Interpose 引擎**：`interpose-src/engine/solve.lua`（求解 + finish 编号）、`interpose-src/engine/validate/init.lua` + `validate/flow.lua`/`lanes.lua`/`placement.lua`。
- **已知局限（契约与源码交叉确认）**：
  - 限**单产物**配方（`mcp-contract.md:603`：`多产物配方（byproducts）不支持，advanced oil 需拒绝并给替代路线`）；`solve.copies_for` 对 `p.outputs>1` 直接 `return 1,1`（`solve.lua:332-335`）——即多输出被降级为单链。
  - ≤100×100 空地矩形（`mcp-contract.md:592` `area>100×100 → E_VALIDATION`，`solve.budget` 按面积缩放 `solve.lua:419-430`）。
  - 不建模 byproducts / beacons / modules（裸机配比，`mcp-contract.md:603,110`）。
  - 含 4 个 `interpose-*-port` 自定义实体（`blueprint.lua:7-10`：`interpose-input-port`/`interpose-fluid-input-port`/`interpose-fluid-output-port`/`interpose-output-port`），是 `table.deepcopy` 出的真传送带/真管道（`mcp-contract.md:601`）。
  - **顺序硬约束**：`validate` 必须在 `strip_port_markers` 之前（`mcp-contract.md:628` 实测 validate-after 报 `no-input-port`/`no-output-port`），因为 validator 依赖 port 存在（`blueprint.load` 把 port 解析为 `input_port`/`output_port` 类型，`blueprint.lua:20-27`、`validate/placement.lua` 校验 port）。

### 2.2 蓝图串编解码
- **读侧（decode）已落地**：`read_library.lua:40-47` `decode_once` 调 `codec.decode`；`reencode_child` `:58-74` 已有 encode 回写（stored-block，注释明言 "far cheaper than an inflate"）。
- **写侧（encode）已存在**：
  - `interpose-src/engine/codec/blueprint_string.lua:329-357` `codec.encode(json_text)`：zlib 头 `0x78 0x01`（stored block）、分 ≤65535 块、末尾写 adler32、前缀 `"0"`。游戏按普通蓝图串读取（契约 `§3.15` 行 770 明确 "Interpose 自带 encode 用 zlib stored 块会产出超长串"）。
  - M1 vendored 同款：`m1-mods/factorio-llm-mcp_0.1.0/llm/blueprint_string.lua:329` `function codec.encode`。
  - **结论**：encode 不缺，缺的是把它接到 `export_blueprint_string`/`build_ghosts`/`give_blueprint_item` 的 handler（契约 `§3.15` 定义了 `export_blueprint_string`，但 `dispatch.lua` 未路由）。

### 2.3 `build_ghosts` / `give_blueprint_item`（写出侧 / 落成 ghost）
- **现状**：`grep -rl "build_ghosts"|"give_blueprint_item"` 仅在 `mcp-contract.md` 命中——**无源码实现**。
- 最接近的既有游戏侧落地代码是 Interpose 的 `demo.build_blueprint`（`interpose-src/mod/interpose/scripts/demo.lua:206-255`）：
  - `helpers.json_to_table(json)` 解析串 → 复制实体并 `entity_number` 重排（`:214-220`）；
  - `game.create_inventory(1)` → `inv.insert({name="blueprint"})` → `stack.set_blueprint_entities(entities)`（`:221-224`）；
  - `stack.build_blueprint({surface, force, position, build_mode=defines.build_mode.forced})` 生成 ghost（`:225-231`）；
  - **注意该 demo 用了 `g.revive()`（`:234`），与契约 `build_ghosts` "永不 revive" 相反**——M3 的 `build_ghosts` 必须**只保留 ghost、不 revive**（契约 `§3.12` 行 661、684、688）。
- `port` 实体靠 `tags.interpose_item` 携带物品名（`demo.lua:212`、`blueprint.load` `:113`）。

### 2.4 `dispatch.lua`：M3 工具路由与 SA 闸门（已读 `dispatch.lua`）
- **当前 ROUTES**（`dispatch.lua:13-19`）仅：`session_hello / read_blueprint_library / read_blueprint_item / list_prototypes / derive_supply_chain`。**M3 的 `solve_layout/validate_layout/build_ghosts/give_blueprint_item` 全部未注册**，M3 必须新建 handler 并加入 `ROUTES`。
- **SA 闸门**（`dispatch.lua:35-51`）：
  - `SA_READ_OK`（`:42-48`）= `{session_hello, read_blueprint_library, read_blueprint_item, list_prototypes, derive_supply_chain}`。
  - `if script.active_mods["space-age"] and not SA_READ_OK[tool] then return E_SURFACE_DISABLED`（`:49-51`）。
  - 因此 M3 的 4 个 derived/write 工具在 SA 下**必被 `E_SURFACE_DISABLED` 拦截**（`retryable:false`，契约 `§3.9` 行 82、`§1.9.6` 行 153-165）。契约定义 M3 构造范围为 base/Nauvis/V1，与之一致。
  - `sa_warn` 仅对 4 个 read 工具 + `derive_supply_chain` 发 `W_SPACE_AGE_ACTIVE`（`:55-60`），M3 写工具不发（直接拒）。
- **接入要点**：M3 需把 4 个 handler 加入 `ROUTES`，且无需为它们加 SA_READ_OK（它们本就该在 SA 下被拒）。`derive_supply_chain`（M2）保持 read 放行，作为 M3 的上游数据源。

---

## 3. M3 任务拆分（按阶段，标注复用/新建）与关键风险

### 阶段 0 — 接入路由骨架（新建，低风险）
- 新增 `llm/solve_layout.lua`、`llm/validate_layout.lua`、`llm/build_ghosts.lua`、`llm/give_blueprint_item.lua` 四个 handler，注册进 `dispatch.lua:13-19 ROUTES`。
- 复用：`dispatch.lua` 的 `util.env` 信封、`SA_READ_OK` 闸门（不加白名单，写工具自然被 SA 拒）。
- 风险：无（纯路由 + 错误码透传）。

### 阶段 A — 链分解器（复用 M2 + 新建映射）
- 复用：`derive_supply_chain` 的 `tree`/`children`/`rate`/`machineType`/`products`（`derive_supply_chain.lua:302-364`）。
- 新建：`tree → problem[]` 映射，按节点 `rate` 缩放、聚合 `children.need` 为 `inputs`、按 `type=="fluid"` 分 `fluid_inputs`。
- **R1（多产物）**：Interpose 不支持多产物（`solve.lua:332-335`、契约 `§3.9` 行 603）。方案：(a) 把每个非主产物视为链内独立需求线（M2 已把其纳入 `byproducts`/`netRaw`），或 (b) 选单产物替代路线（`routes[]` `derive_supply_chain.lua:521-546`）。advanced oil 类必须拒绝或绕行。

### 阶段 B — solve + validate（复用引擎，封装 job）
- 复用：`engine/solve.lua`（`job_new`/`job_step`/`finish`）、`engine/validate/init.lua`。
- 新建：把 Interpose 引擎包成 MCP `solve_layout`（job 模式跨 tick，`mcp-contract.md:134`）、`validate_layout`（`mcp-contract.md:605`）。
- 注意：`solve.finish` 已做 `validate.run` 自校验并赋 `entity_number`（`solve.lua:1011,1032,1054-1065`）；M3 顶层 composition 后仍需再 validate。
- **R2（面积）**：单 `problem` ≤100×100；整链若超界需**分块/多子蓝图**（见 §4 验收）。

### 阶段 C — 几何排布 + 连线 + 缓冲（M3 核心新建）
- 复用：Interpose 单机内部物流/平衡器（`engine/placement/balancer.lua`、`engine/routing/init.lua`）。
- 新建：**顶层编排层**——把多个子工厂 layout 平铺进总 area（网格/行排布），用 `interpose-*-port` marker 做跨子工厂连线（上游 output port → 下游 input port，参考 `solve.transport` 的 port 建模 `solve.lua:23-30,42-48`）；在端口间插 buffer（belt/chest）。
- **R3（端口连通）**：Interpose 不连跨子工厂端口，需新建路由；`can_place_entity` 不可预检 ghost（契约 `§3.12` 行 689），只能放置后归因 `find_entities_filtered`。
- **R4（确定性）**：引擎求解字节级确定（`mcp-contract.md:593`），但多子工厂组合顺序需固定才能保证可回归。

### 阶段 D — 配比供电 / 水 / 流体网（部分复用）
- 复用：单机电力 `power.cover`（`solve.lua:870-890`）、流体 `engine/fluids.lua`/`engine/placement/craft_fluids.lua`。
- 新建：跨子工厂统一电网（pole 串联）、`offshore-pump` 供水线、pipe 流体网接驳。
- **R5（电力预算）**：`machineMix`（`derive_supply_chain.lua:549-557`）给出理论机台数，但真实耗电/蒸汽需据 `netRaw` 水/蒸汽需求反推发电与泵（`mcp-contract.md:816` 已声明忽略 miner 矿脉丰度）。

### 阶段 E — beacons / modules 建模（可选，M3 后期）
- 当前 `moduleMultiplier=1.0`（`mcp-contract.md:110,477`），引擎"permanently excluded"。
- **R6（机台数误差）**：不建模则 M3 ghost 机台数 = M2 理论值，与真实产能有偏差（契约 `§3.16` 行 816 已注明）。是否纳入 M3 取决于验收口径，建议 M3 v1 仍用裸机、在 ghost 标注理论值。

### 阶段 F — 副产品 sink（M3 新建）
- 数据源：`byproducts[].voided`（`derive_supply_chain.lua:496-518`，`voided=max(0,rate-consumed)`）。
- 新建：对每个 `voided>0` 的物品，在对应副产输出口接 sink 实体（infinity chest 设为 dump / burner / 销毁器）。引擎无原生 sink 原语。
- **R7（sink 保真）**：sink 必须不反噬主产物速率（M2 已明确 void 不影响生产方机台数，`mcp-contract.md:817`），ghost 落点需避免与主线物流重叠。

### 阶段 G — encode + 交付（复用 encode，新建 handler）
- 复用：`codec.encode`（`blueprint_string.lua:329`）、`strip_port_markers` 语义（契约 `§3.11`）、`demo.build_blueprint` 落地骨架（`demo.lua:206-255`）。
- 新建：`build_ghosts`（只 ghost 不 revive，区别于 demo 的 `revive` `demo.lua:234`）、`give_blueprint_item`（背包/光标，禁写库 `mcp-contract.md:741,743`）。
- **R8（encode 互逆保真）**：`decode`(`blueprint_string.lua:311`) ↔ `encode`(`:329`) 同为 0 版 stored-block zlib；需保证 `entity_number` 重排一致、icon/tile 字段保留（`solve.finish` `:1011` 已连续编号；composition 后须重排）。
- **R9（性能）**：纯 Lua zlib 对 MB 级串极慢（契约 `§3.15` 行 770、`read_library.lua:23-29` 已记 >45s）。M3 单子蓝图应 ≤4KB 走 RCON（契约 `§3.12` 行 686、`§3.15` 行 769），超大走 `helpers.write_file`（须传 `for_player` + 预建目录 `mcp-contract.md:767`）。

### 阶段 H — 反推验证（新建，验收关键）
- 新建：对落地/编码后的蓝图 `codec.decode` → 重建 `tree` → 与 M2 `chains[].tree` 比对（节点集合、machineMix、netRaw、byproducts.voided 等价）。

---

## 4. M3 可验证验收门槛

对齐 M1「误差 0」/ M2「LIVE TEST PASS」风格，M3 验收须满足：

1. **无重叠**：子蓝图 ghost 放置后，全实体 0 重叠（`validate` 的 overlap=pass，`mcp-contract.md:622`）。
2. **端口连通**：上游 `interpose-output-port` 与下游 `interpose-input-port` 经物流/流体网连通（composition 后再 `validate`，connectivity=pass）。
3. **供电达标**：统一电网覆盖所有机器（power=pass，参考 `solve.lua:875 power.cover`）；水/蒸汽流体网连通（fluid 类需 `fluid_inputs` 到位）。
4. **配比达标**：各 `machineType` 实际 ghost 机台数 == 预测 `machineMix`（允许裸机理论值偏差，须标注；beacons/modules 不建模时 M3 v1 接受此偏差）。
5. **副产品 sink 落地**：每个 `byproducts[].voided>0` 物品均有对应 sink，且不影响主线速率（与 M2 `voided` 语义一致，`mcp-contract.md:817`）。
6. **蓝图串可逆**：encode 出的 `"0"+base64(zlib(json))` 能被 `codec.decode` 还原；反解回的需求树与 M2 `chain.tree` 在 {节点集, machineMix, netRaw, byproducts.voided} 上**等价**（允许 ghost 重排差异）。
7. **范围门控**：SA 存档下 4 个写工具返回 `E_SURFACE_DISABLED`；base/Nauvis 下正常（契约 `§1.9.6`、`:49-51`）。
8. **可回滚**：ghost 可 100% `clear_ghosts` 清除（契约 `§3.13`，唯一回滚手段），不碰真建筑。
9. **性能预算**：单子工厂 solve ≤ 契约 `§3.9` 行 594-598 分档（≤500 实体 15s / 500-1000 30s / >1000 120s）；`validate` ≤1s（≤500 实体，`§3.10` 行 627）；`build_ghosts` ≤2s（≤300 实体，`§3.12` 行 686）。

---

## 5. 开放问题（待 team-lead / 相关队友确认）

- **Q1（几何编排归属）**：跨子工厂顶层的平铺+连线是否复用 Interpose 的 `solve.transport` 思路（`solve.lua:41-222`），还是新建独立 composer？建议新建 composer，复用 port 实体定义。
- **Q2（多产物策略）**：advanced oil 等多产物配方，M3 v1 是"拒绝并给替代路线"还是"按主产物拆多线"？影响 `routes[]` 使用方式。
- **Q3（sink 实体选型）**：void 用 infinity chest（dump）/ burner / 销毁器？影响 ghost 真实性与后续可清除性。
- **Q4（beacons/modules 是否进 M3 v1）**：若不进，验收 4 的"配比达标"以理论裸机值为准；若进，需扩展引擎（成本高）。
- **Q5（encode 通道）**：单子蓝图 >4KB 时走 `helpers.write_file`（`for_player` + 预建目录）还是分块？见 R9。
- **Q6（面积超界）**：整链 >100×100 时是否允许多张子蓝图拼接？影响验收 2/3 的"单蓝图"定义。

---

## 附：关键文件行号索引

| 主题 | 文件:行 |
|---|---|
| M2 tree 节点字段 | `derive_supply_chain.lua:302-364` |
| M2 products 全产物 | `derive_supply_chain.lua:373-411` |
| M2 credited 信用缩放 | `derive_supply_chain.lua:413-459` |
| M2 netRaw flatten | `derive_supply_chain.lua:465-479` |
| M2 machineMix 汇总 | `derive_supply_chain.lua:549-557` |
| M2 byproducts 核算 | `derive_supply_chain.lua:496-518` |
| dispatch ROUTES | `dispatch.lua:13-19` |
| dispatch SA 闸门 | `dispatch.lua:35-51` |
| dispatch SA_READ_OK | `dispatch.lua:42-48` |
| 契约 solve_layout | `mcp-contract.md:553-603` |
| 契约 validate_layout | `mcp-contract.md:605-628` |
| 契约 strip_port_markers | `mcp-contract.md:630-657` |
| 契约 build_ghosts | `mcp-contract.md:659-692` |
| 契约 give_blueprint_item | `mcp-contract.md:716-743` |
| 契约 derive_supply_chain 字段口径 | `mcp-contract.md:788-827` |
| 契约 SA 范围门控 | `mcp-contract.md:153-165`、E_SURFACE_DISABLED `:82` |
| encode（写出侧，已存在） | `interpose-src/engine/codec/blueprint_string.lua:329-357`、M1 vendored `llm/blueprint_string.lua:329` |
| decode（读侧，已存在） | `interpose-src/engine/codec/blueprint_string.lua:311-326`、`read_library.lua:40-47` |
| 4 个 port marker 常量 | `interpose-src/engine/blueprint.lua:7-10` |
| port 类型解析 | `interpose-src/engine/blueprint.lua:20-27` |
| 求解/编号/finish | `interpose-src/engine/solve.lua:248,332-335,419-430,1011,1022-1075` |
| 单机电力覆盖 | `interpose-src/engine/solve.lua:870-890` |
| demo 落地 ghost（含 revive，M3 须改） | `interpose-src/mod/interpose/scripts/demo.lua:206-255` |
| 多产物降级 | `interpose-src/engine/solve.lua:332-335` |
| read_library decode/reencode | `read_library.lua:40-74` |
