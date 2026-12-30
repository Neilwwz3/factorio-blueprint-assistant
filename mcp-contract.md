# MCP 工具契约定稿 — Factorio 蓝图助手（M1 实现规格）

> **定稿日期 2026-11-03 | 基线 Factorio 2.1.24 stable（build 87808）| 协议 MCP 2026-07-28**
> 状态：**定稿**，供 M1 直接照此实现。本文自包含：每个工具给出名称 / 用途 / 输入 schema / 输出 schema / 错误语义 / 幂等性与副作用 / 性能预算 / 2.1.24 API 依赖与陷阱。
> 关联文档（相对路径，本文不复制其长表）：主报告 `../Factorio-LLM模组调研报告.md`（§6 架构与 DR-1~DR-9、§8 风险 R-27~R-35、§10 PoC 实测、§12 待验证项）；验收与风险册 `../phase3-qa-acceptance-and-poc.md`（附录 A–E）；实测证据 `out/save-verify-evidence.md`、`out/poc0-evidence.md`、`out/pocA-evidence.md`、`pocB/pocb-report.md`；需求表 JSON Schema `pocA/requirement-schema.json`。

---

## 1. 全局约定（所有工具共同遵守）

### 1.1 架构位置与分层映射

本契约挂在主报告 §6.1 四层架构上。工具名按定稿收敛，层语义不变：

| 本定稿工具 | §6.1 分层 | Phase 2 旧契约名（对齐用） |
|---|---|---|
| `session_hello` | Bridge | `session_hello` |
| `read_blueprint_library` / `read_blueprint_item` | ① observe + ② data | （新增，双通道读取） |
| `decode_blueprint` | ② data | （新增，显式解码链） |
| `summarize_blueprint` | ② data | `act_cost_to_build` 收敛为 `includeCost` 选项 |
| `compute_requirements` | ③ plan | `plan_bom` / Step 0 需求表 |
| `compute_rates` | ③ plan | `observe_capacity` 的速率半边 |
| `list_prototypes` | ② data | `data_*`（名字校验） |
| `solve_layout` / `validate_layout` / `strip_port_markers` | ③ plan | `plan_layout`（Interpose 引擎） |
| `build_ghosts` | ④ act | `act_commit_blueprint`（`mode:"ghost"`） |
| `clear_ghosts` | ④ act | `act_clear_ghosts` |
| `give_blueprint_item` | ④ act | `act_give_blueprint_item` |
| `export_blueprint_string` | ④ act | 蓝图串出口（大 payload 通道） |

链路：`MCP client ↔ Bridge（串行队列 + requestId）↔ RCON /sc ↔ Lua Mod ↔ 引擎/游戏 API`。分析类工具（decode / summarize / compute_*）可走离线引擎（与 mod 内嵌引擎同源，PoC-0 已证逐字节一致），但输出仍须携带 modContext（§1.5）。

### 1.2 统一响应信封

成功：
```json
{
  "ok": true,
  "tool": "compute_requirements",
  "requestId": "req-0001",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "modContext": { "base": "2.1.24", "mods": { "base": "2.1.24" }, "quality": false, "spaceAge": false, "source": "script.active_mods" },
  "data": { },
  "warnings": [ { "code": "W_UNATTRIBUTED_MACHINES", "message": "10 machines without recipe field; smelting layer deferred to M2" } ],
  "elapsedMs": 42
}
```

失败：
```json
{
  "ok": false,
  "tool": "solve_layout",
  "requestId": "req-0002",
  "error": {
    "code": "E_TIMEOUT",
    "message": "solve exceeded hard budget",
    "retryable": true,
    "hint": "reduce rate or area; inspect progress.stepsUsed",
    "detail": { "timeoutTier": ">1000", "hardMs": 120000, "elapsedMs": 121000 }
  }
}
```

规则：
- **mod 侧只回 `code`**，`retryable` / `hint` / `detail` 由 MCP 层补齐（主报告 §6.5）。
- **`modContext` 在所有读取/统计类工具输出中必带**（read_* / decode / summarize / compute_* / list_prototypes，实测口径 #4）；其余工具建议带。它是**信封顶层**字段，**不在 `data` 内**。
- **含数量的工具输出必带 `unit`**（§1.4）；`unit` 属 **`data` 内**字段（数量字段所在容器），非信封级。
- **字段归属（防示例漂移，2026-11-06 真机复核）**：`ok` / `tool` / `requestId` / `ctx` / `modContext` / `warnings` / `error` / `elapsedMs` 为**信封顶层**字段；`unit` 与各工具业务字段在 `data` 内。**各工具「输出 `data`」的 JSON 块一律仅为 `data` 片段**（§3.1–§3.9 各工具输出示例），其中出现的 `modContext` 均为示意，**实际由 §1.2 信封统一提供、不在 `data` 内**（真机 RCON 探针 `out/proto-base.out` / `out/proto-sa.out`：`modContext` 由 util.env 置顶层；M0 handler 同）；需求表内部的 `meta.warnings` 与信封级 `warnings` 是两个不同字段，不互相替代。
- **R-33 规范化**：任何来自 `cli.json` / Lua 空表编码的 `{}` 占位空数组，**MCP 层必须规范化为 `[]` 再交给模型**，不让模型适应。
- **R-18 溯源**：所有计算数字必须可溯源（`source` ∈ `game:cost_to_build` / `pack:live_pack` / `runtime:prototypes` / `engine:solve` / `computed` / `game:flow_statistics`），禁止无源数字。`runtime:prototypes` 用于 mod 侧运行时读 `prototypes.*`，`pack:live_pack` 用于离线 pack 执行位（§3.8）。
- 请求经 Bridge **串行下发**（RCON 单连接），`requestId` 必须回带（R-07）。

### 1.3 错误码（闭合集，共 20 个）

| code | 含义 | retryable | 主要触发工具 |
|---|---|---|---|
| `E_VALIDATION` | 输入 schema/参数非法 | false | 全部 |
| `E_NOT_FOUND` | 记录/物品/原型/作业不存在 | false | read_* / list_prototypes / solve_layout |
| `E_VERSION_MISMATCH` | 游戏版本或契约 checksum 不匹配（分级失败：hello 返回 `snapshot.status=MISMATCH` + warning，此后除 `debug_*` 外所有 action 硬失败） | false | 全部（会话后） |
| `E_SNAPSHOT_MISMATCH` | quality 配置与已加载快照标签不符 | false | compute_* / summarize |
| `E_QUALITY_UNAVAILABLE` | 请求需要 quality 而 mod 未启用（V1 `quality=none` 门控；`list_prototypes` 本期无 quality 入参、不触发，见 §3.8） | false | compute_* |
| `E_SURFACE_DISABLED` | 非 Nauvis / 检测到 Space Age 时，**derived/write 工具**硬失败（V1 构造范围限定 base；read 工具在 SA 下放行并附 `W_SPACE_AGE_ACTIVE`，见 §1.9.6）。**`list_prototypes` 属只读查询，不在拦截集内**（§1.9.6） | false | compute_* / summarize / solve_layout / build_ghosts / give_blueprint_item（不含 `list_prototypes`） |
| `W_SPACE_AGE_ACTIVE` *(warning)* | Space Age 活跃时 read 工具照常返回，但提示派生/写工具在 V1 被禁用；`list_prototypes` / `derive_supply_chain` 在 SA 下返回**存档原生 SA 原型全集**，须提示客户端结合 `modContext` 过滤后再用于 base 构造 | — | read_blueprint_library / read_blueprint_item / list_prototypes / derive_supply_chain |
| `E_BLUEPRINT_LIBRARY_READONLY` | 写玩家蓝图库被拒（防御性 dead code，E.8） | false | give_blueprint_item |
| `E_MODE_DISABLED` | `mode:"build"` 一期禁用（A.1） | false | build_ghosts |
| `E_BUSY` | RUNNING 作业收到冲突操作（须先 cancel） | true | solve_layout |
| `E_JOB_FAILED` | 长任务内部失败 | 视 detail | solve_layout |
| `E_TIMEOUT` | 超时（软=warning 可续跑，硬=FAILED） | true | solve_layout / build_ghosts |
| `E_DECODE_FAILED` | 蓝图串解码失败（坏串/截断/版本字节≠0） | false | decode_blueprint / 各消费方 |
| `E_UNKNOWN_RECIPE` | pack 中无此配方（strict 模式） | false | compute_* / summarize |
| `E_UNKNOWN_ENTITY` | 未知实体/原型（strict 模式） | false | compute_* / summarize / list_prototypes |
| `E_UNRESOLVED` | 循环配方超闸（maxDepth/maxExpansions，strict 模式） | false | compute_requirements |
| `E_PAYLOAD_TOO_LARGE` | 超出内联上限且无文件/句柄通道 | false | export_blueprint_string / read_* |
| `E_RCON_PAYLOAD_TOO_SLOW` | RCON 吞吐超时（语义按 A.5：**耗时阈值**触发，不是长度；`E_RCON_TOO_LONG` 废弃） | true | 大 payload 工具 |
| `E_READONLY` | 对只读对象写入（如 `valid_for_write=false`） | false | 交付类 |
| `E_NO_PLAYER` | 无可用玩家/角色（headless 空库等） | false | read_* / give_blueprint_item |
| `E_INTERNAL` | 内部错误兜底 | true | 全部 |

错误语义总则：**禁止静默失败**。失败必须结构化（列出缺失项/占用者/存活者），禁止返回 0 / nil 充当结果（A6）。

### 1.4 单位口径（unit 枚举，两套不混）

| unit | 含义 | 用途 | 典型字段 |
|---|---|---|---|
| `per_craft` | 每轮 craft 数（全部在架机器一轮） | Step 0 需求表（结构口径） | `gross` / `net` / `netVsStock` / `netVsCapacity` / `consumed` / `produced` |
| `per_sec` | 每秒速率 | M1 速率视图（速率口径） | `producedPerSec` / `consumedPerSec` |

硬规则：
- **凡物品/流体数量字段，必须位于带 `unit` 字段的容器内**；`per_craft` 与 `per_sec` **禁止出现在同一容器**（主报告 10.4 口径差教训）。
- 速率公式（`per_sec` 理论值）：`rate = amount / energy × crafting_speed × module_multiplier`；V1 `module_multiplier` 恒 1.0（modules/beacons 不建模，Interpose "permanently excluded"），字段保留。
- 整数计数（`entityCount` / `machineCount`）无量纲，不受此限。
- 实测统计换算：物品/流体原始 per-minute ÷60 → `perSec`；**per-minute 永不出现在返回体**（R-30）。

### 1.5 mod 上下文（R-35，实测口径 #4）

- **一切读取/统计类工具输出必须携带 `modContext`**（`script.active_mods` 摘要：base 版本、mods 集、quality/spaceAge 布尔、`source` 字段）。
- **离线管线必须用存档原生 mod 集**（实测：同一蓝图 SA 上下文 15558 实体 vs base-only 6536，SA 实体与 recipe 字段被静默剥离、全程无警告）。`modContext` 由调用方传入（来自 `session_hello` 或存档探测），工具原样回显。
- 上下文与蓝图原生 mod 集不符时，工具**必须**发 `W_MOD_CONTEXT_MISMATCH` warning 并在 `detail` 给出两侧摘要；不得假装一致。
- V1"纯 base"限定的是**助手造什么**，不限定**读什么**——读取必须全保真，范围限定放在分析层。

### 1.6 API 形态硬规则（2.1 迁移陷阱，实测口径 #5/#6）

1. **一律方法不用属性**：`get_recipe()` 不是 `.recipe`（R-34：`.recipe` 访问直接抛 `LuaEntity doesn't contain key recipe.`，ghost 与 real 都一样）；`recipe.categories` **复数数组**不是 `.category`（R-31：访问直接抛错，`recipe.category or "crafting"` 会崩或被 pcall 吞掉后静默回落 `"crafting"` 丢档位）；`script.active_mods` 不是 `game.active_mods`（后者整个属性不存在）。
2. **字段探测先 `pcall` 一次再写死用法**；维护"2.1.24 禁用字段清单"进代码注释与测试。
3. **静默语义封死**：
   - `LuaFlowStatistics` 对物品 **input=产出 / output=消耗**（R-30）——映射封死在 mod 侧，契约只暴露 `producedPerSec` / `consumedPerSec`；须用"1 台石炉炼铁板"锚点用例以物理常识校验方向，不用另一份代码互验。
   - `p.blueprints[99]` 越界**静默 nil** 不报错（R-27 家族）——契约层用显式 id，越界显式 `E_NOT_FOUND`，不暴露裸索引。
   - `cli.json` 空数组编码成 `{}`（R-33）——MCP 层规范化 `[]`。
   - `helpers.write_file` 须传 `for_player` 且目录预建。
4. 运行时拿不到 `data.raw`（只在 data stage），运行时用 `prototypes.*`（不是 `game.X_prototypes`）。

### 1.7 job 模式（长任务，实测口径 #8）

- 长耗时工具（本契约仅 `solve_layout`）走 **job 模式**：首调 `job.create` → 返回 `jobId` + `progress`；续调 `job.step(budgetTicks)` 跨 tick 推进，直到 `SUCCEEDED/FAILED/CANCELLED`。
- **默认 `budgetTicks = 50`**（实测 p50_tick 2–3ms，玩家无感；更高 budget 不减总 CPU，只增单 tick 尖峰）。
- **必须有进度回报字段**：`stepsUsed / stepsEstimated / elapsedMs / etaMs`（tier-800 ≈ 6273 ticks ≈ 105s 墙钟）。
- **超时分档**：≤500 实体→15s；500–1000→30s；>1000→120s。总闸：软 30s（warning + 可续跑）/ 硬 120s（`E_TIMEOUT`）。
- **max_tick 尖峰 482–762ms 不可预算掉**（初始设置/最终装配阶段无法被 budget 截断）——调用方 UI 必须容忍单 tick 卡顿并提示"正在计算复杂路由…"。
- job 状态机：`PENDING / RUNNING / SUCCEEDED / FAILED / CANCELLED / BLOCKED`。RUNNING 作业收到冲突操作 → `E_BUSY` + hint 引导先 cancel（防 agent 死循环）。

### 1.8 大 payload 传输（实测口径 #11）

- 有玩家在线时 RCON 吞吐 ≈ **170ms/KB** → **大 payload 压根不走 RCON**。
- **单条 RCON 命令 ≤ 4KB**。蓝图串一律走 **文件（`script-output/`，`for_player` + 预建目录）/ 句柄（handle）/ HTTP**。
- 所有可能返回大对象的工具返回 `payloadRef`：
```json
"payloadRef": { "kind": "inline" | "file" | "handle", "value": "0eNr…(仅 inline ≤4KB)", "path": "script-output/bp-x.txt", "id": "h-123", "bytes": 2566425, "sha256": "…" }
```
- `inline` 仅允许 ≤4KB；超限必须降级 `file`/`handle`，无通道可用时 `E_PAYLOAD_TOO_LARGE`。

### 1.9 安全硬约束（违反即实现错误）

1. 🔴 **禁止写玩家蓝图库**：`player.blueprints` / `game.blueprints` 赋值**静默失败**（R-27，两侧独立复现）。契约层不存在写库 action；唯一交付出口 = `give_blueprint_item`（背包/光标）或蓝图串。
2. 🔴 **永不 `revive()`**：一期只出 ghost 与图纸（方案 A，附录 A.1）。`build_blueprint` / `revive` 都不接 undo 参数，`LuaPlayer.undo_redo_stack` 只读、脚本无法触发 undo → **契约不承诺 undo**；回滚 = `clear_ghosts`（必须 100%）。
3. 🔴 **禁止 `remove_undo_item`**：名字像"撤销这一条"，实际只删记录不回滚实体（6.6）。
4. 🔴 **禁止作弊调用**：`research_all_technologies()` 等一律禁用（FLE `load_blueprint/server.lua` 第一行就是全解锁，抄来会搅乱科技树与成就）。
5. **成就**：`/sc` 永久禁用成就（装 mod 只切独立实例）。产品默认形态 = 不用 `/sc`、AI 只出图纸/放背包、玩家自己粘；凡经 `/sc` 执行的交付类工具输出必须带 `achievementWarning: true`。
6. **V1 范围门控**：Nauvis / base game / `quality=none` 是 V1 **构造（派生/写）行为**的范围。检测到 Space Age 或非 Nauvis surface 时，**derived/write 工具 → `E_SURFACE_DISABLED` 硬失败**（不给可能错的答案）；但 **read 类工具（`session_hello` / `read_blueprint_library` / `read_blueprint_item` / `list_prototypes` / `derive_supply_chain`）在 SA 下放行且全保真**（§1.5：读取必须全保真），并附 `W_SPACE_AGE_ACTIVE` 警告。详见 §1.9.6。

#### 1.9.6 Space Age 下的读取放行（2026-11-04 修订；2026-11-06 补 `list_prototypes`）

- **放行集**：`session_hello`、`read_blueprint_library`、`read_blueprint_item`、`list_prototypes`、`derive_supply_chain` 在 Space Age 存档上**允许执行**。读取是只读且必须全保真（§1.5），不受 V1 构造范围限制。
- **`list_prototypes` 的 SA 语义**：它在 SA 下返回的是**存档原生 SA 原型全集**（`prototypes.*` 在该存档 mod 集下的实际内容），**不是 base 子集**；`results[]` 会含 SA 专有配方/实体（如 `casting-iron`、`quantum-processor`）。客户端把它用于 **V1 base 构造前，必须结合输出中的 `modContext`（`spaceAge=true`）过滤**掉非 base 原型，否则会拿到 SA 专有配方并据此给出 base-only 的错误方案（与 R-35 同源：mod 上下文静默改写内容）。该过滤义务属于**客户端**，契约不要求 mod 侧裁剪（保持读取全保真）。
- **警告**：`read_blueprint_library` / `read_blueprint_item` / `list_prototypes` 在 SA 下**必须**在**信封顶层 `warnings`** 返回 `{code:"W_SPACE_AGE_ACTIVE", message:"..."}`；三个工具的 `code` 与 `message` 文本**逐字一致**（契约不另定义 message 字面值，以 mod 侧 dispatch 常量为准；实现侧须有 EXACT match 与跨工具一致性校验）；`session_hello` 已通过 `modContext.spaceAge=true` 表达，无需重复警告。`list_prototypes` 须返回该警告的理由同上：防客户端把 SA 专有配方直接用于 V1 base 构造。**SA 下所有响应（含 `E_NOT_FOUND` 等 `ok:false` 错误响应）都必须带该警告**（真机 `out/proto-sa.out`：exact-miss 的 `ok:false` 响应仍带 `warnings:[W_SPACE_AGE_ACTIVE]`）。
- **拦截集**：任何 **derived/write** 工具（`compute_*` / `summarize_blueprint` / `solve_layout` / `build_ghosts` / `give_blueprint_item` 等）在 SA 下 → `E_SURFACE_DISABLED`（`retryable:false`）。`list_prototypes` 与 `derive_supply_chain` 属只读分析查询，**不在拦截集内**。
- **判定**：以 `script.active_mods["space-age"]` 为真即视为 SA 活跃；非 Nauvis surface 同此处理（M1 不暴露多 surface 读取）。
- **客户端义务**：收到 `W_SPACE_AGE_ACTIVE` 时，派生/写类请求须先提示用户——V1 不在 SA 上构造，避免基于 SA 实体给出 base-only 的错误方案；`list_prototypes` 结果须先按 `modContext` 过滤再进入 V1 名字校验/构造。

### 1.10 公共参数 ctx（每个工具输入第一块）

```json
"ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" }
```
一期恒 `nauvis/none`，**字段必须在**（二期新增参数是破坏性重构，一期忽略只是几行 if——主报告 §6.5）。

---

## 2. 工具清单总览

| # | 工具 | 组 | 执行位 | 副作用 | unit | 预算（摘要） |
|---|---|---|---|---|---|---|
| 1 | `session_hello` | 会话 | mod | 无 | — | ≤0.5s |
| 2 | `read_blueprint_library` | 读取 | mod | 无（只读） | — | 枚举 ≤3s |
| 3 | `read_blueprint_item` | 读取 | mod | 无 | — | ≤1s/项 |
| 4 | `decode_blueprint` | 读取 | 离线 | 无 | — | ≤0.5s/串 |
| 5 | `summarize_blueprint` | 读取 | 离线/ingame | 无（临时清单） | per_craft | ≤2s（≤200 实体） |
| 6 | `compute_requirements` | 分析 | 离线 | 无 | per_craft | ≤2s（≤500 实体） |
| 7 | `compute_rates` | 分析 | 离线+mod | 无（读统计） | per_sec | ≤2s / 读数 ≤1s |
| 8 | `list_prototypes` | 分析 | mod/离线 | 无 | — | ≤1s |
| 9 | `solve_layout` | 布局 | mod/离线同源 | 无（纯计算） | — | job；见 §3.9 |
| 10 | `validate_layout` | 布局 | 同上 | 无 | — | ≤1s |
| 11 | `strip_port_markers` | 布局 | 同上 | 无 | — | ≤0.2s |
| 12 | `build_ghosts` | 交付 | mod | **世界新增 ghost** | — | ≤2s（≤300 实体） |
| 13 | `clear_ghosts` | 交付 | mod | **销毁 ghost** | — | ≤2s（≤500） |
| 14 | `give_blueprint_item` | 交付 | mod | **背包/光标新增物品** | — | ≤0.5s |
| 15 | `export_blueprint_string` | 交付 | mod | 无（area-create 为快照导出） | — | 导出 ≤1s |
| 16 | `derive_supply_chain` | 分析 | mod | 无（只读） | per_sec（机台数归一） | ≤2s |

---

## 3. 工具规格

### 3.1 `session_hello`

- **用途**：会话注册。返回游戏版本、active mods、capabilities、契约/mod checksum；客户端**按 capabilities 降级，不写死版本号**。
- **执行位**：mod 侧（RCON 往返）。
- **输入**：
```json
{
  "tool": "session_hello",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "client": { "name": "mcp-bridge", "version": "0.1.0", "contractChecksum": "sha256:…" }
}
```
- **输出** `data`：
```json
{
  "factorioVersion": "2.1.24",
  "build": 87808,
  "activeMods": { "base": "2.1.24" },
  "modContext": { "quality": false, "spaceAge": false, "source": "script.active_mods" },
  "capabilities": {
    "readLibrary": true, "readInventory": true, "decode": true,
    "solveLayout": true, "buildGhosts": true, "giveBlueprintItem": true,
    "modes": ["ghost"], "surfaces": ["nauvis"], "debug": false
  },
  "checksum": { "contract": "sha256:…", "modDispatch": "sha256:…" },
  "snapshot": { "status": "OK", "expected": "…", "actual": "…" }
}
```
- **错误语义**：hello 自身仅在连接失败/内部错误时 `ok:false`。版本/快照不匹配 → `ok:true` + `snapshot.status:"MISMATCH"` + warning（分级失败，附录 E.5），**此后除 `debug_*` 外所有 action 硬失败 `E_VERSION_MISMATCH`**。客户端必须在见到 `MISMATCH` 时停止后续 action（必测用例，防 warning 被忽略）。
- **幂等性/副作用**：幂等、只读。
- **性能预算**：≤0.5s。
- **API 依赖与陷阱**：`script.active_mods`（**不是 `game.active_mods`**，后者整个属性不存在）；`helpers.table_to_json` 组包；checksum 注册防契约漂移（附录 E.4：checksum 只验注入 Lua 未改，契约漂移靠 schema hash）。

### 3.2 `read_blueprint_library`

- **用途**：**双通道并集枚举**玩家蓝图资产（实测口径 #1）：① 库通道 `player.blueprints[i]:export_record()` + 书递归 `LuaRecord.contents/contents_size`（实测 454 记录、最深 5 层）；② 背包/光标通道 `LuaItemStack.export_stack()`（实测 683 叶）。每条标注 `source`。**两通道交集仅 165 标签，必须合并枚举**，不合并内容。
- **执行位**：mod 侧。
- **输入**：
```json
{
  "tool": "read_blueprint_library",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "include": { "library": true, "inventory": true, "cursor": true },
  "recordTypes": ["blueprint", "blueprint-book", "upgrade-planner", "deconstruction-planner"],
  "expandBooks": true,
  "maxDepth": 8,
  "includeContent": false,
  "filter": { "labelContains": "围墙" }
}
```
- **输出** `data`：
```json
{
  "records": [
    {
      "id": "lib:0:2:7",
      "source": "library",
      "type": "blueprint",
      "label": "围墙",
      "path": ["dlc蓝图2025.04.11", "防御"],
      "entityCount": 11,
      "payloadRef": { "kind": "handle", "id": "h-123", "bytes": 65536, "sha256": "…" },
      "duplicateOf": null
    },
    {
      "id": "inv:slot3:leaf12",
      "source": "inventory",
      "type": "blueprint",
      "label": "围墙",
      "path": ["book2"],
      "entityCount": 11,
      "payloadRef": { "kind": "handle", "id": "h-124" },
      "duplicateOf": "lib:0:2:7"
    }
  ],
  "counts": {
    "library": 454, "inventoryLeaves": 683,
    "byType": { "blueprint": 360, "blueprint-book": 51, "upgrade-planner": 36, "deconstruction-planner": 7 }
  },
  "modContext": { "base": "2.1.24", "quality": true, "spaceAge": true, "source": "script.active_mods" }
}
```
- **错误语义**：空库/只读/单通道异常 → **优雅降级**到另一通道或返回空集 + warning，不卡死（10.6 定档）；找不到的 id → 显式 `E_NOT_FOUND`（**越界不得静默 nil**）；任何写库意图 → `E_BLUEPRINT_LIBRARY_READONLY`；无玩家 → `E_NO_PLAYER`。
- **幂等性/副作用**：只读、幂等。🔴 禁止赋值 `player.blueprints` / `game.blueprints`（R-27 静默失败）。
- **性能预算**：枚举 ≤3s（454 记录实测量级）；内容导出走 `payloadRef`，不占 RCON 往返。
- **API 依赖与陷阱**：
  - `LuaRecord:export_record()`（2.0.67+，实测 454/454 返回 `0eNr…`）；`LuaRecord.contents` / `contents_size`（书递归，sparse array；对非书记录调用报 "Record is not a BlueprintBookRecord."）；`LuaItemStack.export_stack()`。
  - **记录类型必须处理 planner**（实测 43 条：upgrade-planner 36 + deconstruction-planner 7）——只认 blueprint/book 会静默丢内容。
  - `p.blueprints[99]` 越界**静默 nil**（R-27 家族）→ 契约用显式 id。
  - 跨通道重复标签：`duplicateOf` 互指，**不合并**（内容可能因 mod 上下文不同而不同）。
  - headless 下 `get_inventory(defines.inventory.item_blueprint_book)` 不可用 → 书整本 `export_stack()` + 离线解嵌套（10.6 提取技巧）。

### 3.3 `read_blueprint_item`

- **用途**：读单个蓝图物品/记录（书返回树摘要 + 逐叶引用）。
- **执行位**：mod 侧。
- **输入**：
```json
{
  "tool": "read_blueprint_item",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "ref": { "kind": "inventory-slot", "slot": 3 },
  "includeContent": true
}
```
`ref.kind` ∈ `inventory-slot` | `cursor` | `library-id`（与 3.2 的 `records[].id` 同空间）。
- **输出** `data`：
```json
{
  "item": {
    "label": "万瓶1.4", "type": "blueprint", "entityCount": 15558,
    "icons": ["item:transport-belt"], "version": "2.0.60-0", "hasParameters": false
  },
  "leaves": [ { "index": 0, "label": "…", "entityCount": 12, "payloadRef": { "kind": "file", "path": "script-output/bp-x.txt", "bytes": 2566425 } } ],
  "modContext": { "base": "2.1.24", "quality": true, "spaceAge": true, "source": "script.active_mods" }
}
```
- **错误语义**：`E_NOT_FOUND`（槽位空/id 不存在）；`E_DECODE_FAILED`（导出串坏）；`E_READONLY`（尝试写入路径）。
- **幂等性/副作用**：只读、幂等。
- **性能预算**：≤1s/项；大串（实测 65KB–2.5MB）走 `payloadRef`，禁止内联。
- **API 依赖与陷阱**：`LuaItemStack.export_stack()` / `is_blueprint`；图标字段是 `preview_icons` / `default_icons`（不是 `icons`）；**mod 上下文静默改写导出内容**（R-35，同槽位 6536 vs 15558）→ 必须带 `modContext`。

### 3.4 `decode_blueprint`

- **用途**：**显式解码链** `0` + base64 + zlib → JSON（实测口径 #3）。支持 blueprint / book / planner，书可递归展开。
- **执行位**：离线（MCP 侧或 mod 侧 `engine.codec`，两侧同源）。
- **输入**：
```json
{
  "tool": "decode_blueprint",
  "payload": { "kind": "inline", "value": "0eNr…" },
  "expandBooks": true,
  "maxDepth": 8,
  "modContext": { "base": "2.1.24", "quality": true, "spaceAge": true, "source": "save-native" }
}
```
`payload.kind` ∈ `inline`（≤4KB）| `file` | `handle`。
- **输出** `data`：
```json
{
  "kind": "blueprint",
  "json": { "blueprint": { "entities": [], "icons": [], "label": "…", "item": "blueprint", "version": "…" } },
  "leaves": [ { "label": "…", "entityCount": 114 } ],
  "stats": { "entityCount": 114, "tileCount": 0, "hasParameters": false, "parameterRefs": [] },
  "modContext": { "base": "2.1.24", "quality": true, "spaceAge": true, "source": "save-native" }
}
```
- **错误语义**：坏串/截断/版本字节 ≠ `0` → `E_DECODE_FAILED`；`parameter-0` 参数化蓝图**不是错误**——返回占位符 + warning（实测口径 #9）。
- **幂等性/副作用**：纯函数、幂等、确定性（同输入逐字节一致，N3）。
- **性能预算**：≤0.5s/串。
- **API 依赖与陷阱**：
  - 🔴 **禁止 `helpers.decode_string`**——函数存在但对蓝图串返回 `nil`（8/8 实测）。解码一律走 `0`+base64+zlib+JSON 显式链（`engine.codec.blueprint_string` / 任意语言 stdlib；PoC-A 用 Python zlib 独立交叉一致）。
  - `cli.json` 空数组 → `{}`（R-33）：本工具输出经 MCP 层规范化 `[]`。
  - 蓝图 JSON 顶层键实测：`entities, icons, label, item, version`（火车蓝图另含 `wires, schedules, stock_connections`）；书：`active_index, blueprints, description, item, label, version`。
  - 带 quality 的蓝图 JSON 结构未定（open question Q3）——解析不得因未知字段崩，未知字段透传。

### 3.5 `summarize_blueprint`

- **用途**：蓝图概览摘要（直方图、机器/配方分布、轻量需求预览、可选建造成本）。**供 LLM 理解，不作计算依据**（计算依据是 3.6）。
- **执行位**：双位——`mode:"offline"`（pack 驱动）/ `mode:"ingame"`（权威 `cost_to_build`）。
- **输入**：
```json
{
  "tool": "summarize_blueprint",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "blueprint": { "kind": "handle", "id": "h-123" },
  "mode": "ingame",
  "includeCost": true,
  "strict": false,
  "pack": { "kind": "handle", "id": "pack-1" },
  "modContext": { "base": "2.1.24", "quality": true, "spaceAge": true, "source": "save-native" }
}
```
- **输出** `data`：
```json
{
  "label": "circuits",
  "entityCount": 114,
  "histogram": {
    "entities": { "assembling-machine-2": 6, "transport-belt": 76 },
    "recipes": { "copper-cable": 3, "electronic-circuit": 3 }
  },
  "unattributedMachines": { "stone-furnace": 10 },
  "requirementsPreview": {
    "unit": "per_craft",
    "top": [ { "item": "iron-plate", "gross": 450, "net": 450, "source": "computed" } ]
  },
  "costToBuild": {
    "source": "game:cost_to_build",
    "unit": "items",
    "items": { "transport-belt": 76, "inserter": 27 }
  },
  "warnings": [ "W_UNATTRIBUTED_MACHINES: 10 machines without recipe field" ],
  "modContext": { "base": "2.1.24", "quality": true, "spaceAge": true, "source": "save-native" }
}
```
- **错误语义**：默认宽松——未知配方/实体进 `warnings` + `unresolved` 风格列出（真实语料 238/683 叶含 SA unknown-recipes 是常态）；`strict:true` 时 → `E_UNKNOWN_RECIPE` / `E_UNKNOWN_ENTITY`（A6：结构化列出缺失项，**禁止静默返回 0 或猜测**）。`E_DECODE_FAILED` 同 3.4。
- **幂等性/副作用**：offline = 纯函数；ingame + `includeCost` = 只读（`game.create_inventory(1)` + `import_stack()` 临时清单，**全程不放任何东西、不动玩家物品**，主报告 §5.2"白送的"）。
- **性能预算**：≤2s（≤200 实体，对齐 N1 P95≤2s）。
- **API 依赖与陷阱**：`LuaItemStack.cost_to_build`（游戏自算，A7 验收权威）；实体配方读取**一律 `get_recipe()` 方法**（R-34：`.recipe` 直接崩）；机器档位读 **`recipe.categories` 复数数组**（R-31：`.category` 直接崩）；离线模式数字 `source:"computed"` 与 ingame `source:"game:cost_to_build"` 必须区分标注。

### 3.6 `compute_requirements`

- **用途**：**Step 0 结构口径权威需求表**（完整 PoC-A schema，`pocA/requirement-schema.json`）。它是分解器（DR-1~DR-9）与 M1 验收的唯一数据源。
- **执行位**：离线（pack 驱动；pack 用 `live_pack` 在**存档原生 mod 集**下生成）。
- **输入**：
```json
{
  "tool": "compute_requirements",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "blueprint": { "kind": "handle", "id": "h-123" },
  "stock": { "iron-plate": 100 },
  "capacity": { },
  "pack": { "kind": "handle", "id": "pack-1" },
  "strict": false,
  "modContext": { "base": "2.1.24", "quality": true, "spaceAge": true, "source": "save-native" }
}
```
`capacity` 一期恒空（接口保留，恒 0）。
- **输出** `data`（口径写死，实测口径 #7/#9）：
```json
{
  "unit": "per_craft",
  "meta": {
    "entityCount": 114, "machineCount": 9,
    "machinesByRecipe": { "copper-cable": 3, "electronic-circuit": 3 },
    "unattributedMachines": { "stone-furnace": 10 },
    "warnings": [ "10 unattributed machines (no recipe field); smelting layer deferred to M2" ]
  },
  "items": {
    "iron-plate": {
      "consumed": 450, "produced": 0, "gross": 450, "net": 450,
      "netVsStock": 350, "netVsCapacity": 450,
      "role": "input", "phase": "item", "closedLoop": false, "balanced": false, "source": "computed"
    },
    "copper-cable": {
      "consumed": 6, "produced": 6, "gross": 6, "net": 0,
      "netVsStock": 0, "netVsCapacity": 0,
      "role": "intermediate", "phase": "item", "closedLoop": true, "balanced": true, "source": "computed"
    }
  },
  "requirements": [ { "item": "iron-plate", "gross": 450, "net": 450, "netVsStock": 350, "netVsCapacity": 450 } ],
  "outputs": [ { "item": "electronic-circuit", "surplus": 3, "phase": "item" } ],
  "closedLoopItems": [ { "item": "copper-cable", "consumed": 6, "produced": 6, "balanced": true } ],
  "unresolved": [
    { "kind": "unknown-recipe", "name": "casting-iron", "machines": 2 },
    { "kind": "parameterised", "ref": "parameter-0", "placeholder": true }
  ],
  "modContext": { "base": "2.1.24", "quality": true, "spaceAge": true, "source": "save-native" }
}
```
公式（写死，验收 A1–A7 对齐）：`gross = consumed`；`net = max(0, consumed − produced)`；`netVsStock = max(0, net − stock)`；`netVsCapacity = max(0, net − capacity)`。
- **错误语义**：默认宽松——`unresolved[]` + warnings 显式上报（禁止静默截断/返回 0）；`strict:true` 且 `unresolved` 非空 → `E_UNKNOWN_RECIPE` / `E_UNKNOWN_ENTITY` / `E_UNRESOLVED`（循环配方超 `maxDepth=64` / `maxExpansions=2000` 双闸）。
- **幂等性/副作用**：纯函数、幂等、确定性（同输入 5 次排序后逐字节一致，N3）。
- **性能预算**：≤2s（≤500 实体）；>500（如 15558 实体巨图）≤10s，可分块。
- **API 依赖与陷阱**：
  - pack 配方数据源自 `live_pack`（`prototypes.recipe` / **`r.categories` 复数数组**，R-31）；机器无 recipe 字段（炉子为主）→ `unattributedMachines` + warning（实测 346/683 叶、78/85 unattributed 叶含炉子）——熔炼层 M2 补，本口径"要 plate 不要 ore"是已知局限。
  - **闭环中间产物 net=0 自动排除出 `requirements`**（`balanced/closed_loop` 旗标；实测 loader 链 cons=prod=1 不进表）——这是 DR-2b/DR-3 的数据基础。
  - `parameter-0` 参数化蓝图 → 占位符 + warning **而非报错**（静态无解是常态，12/683 叶）。
  - `outputs[].phase`（`item|fluid`）供 DR-4 副产物四分支判"不可储存液/气必须标处理方案"。
  - 与 DR-1~DR-9 一致性：本表是分解器输入（主报告 §6.2 Step 0/1、§6.4）；`netVsCapacity` 供 DR-2b 终止判定；`closedLoopItems` 保证"gap≈0 不开子工厂"。
  - mod 上下文必须与蓝图原生 mod 集一致（R-35：base-only 读 SA 蓝图静默丢实体/recipe，756 叶"无 recipe"大半是假象）。

### 3.7 `compute_rates`

- **用途**：速率口径（`per_sec`）视图——理论速率（M1 速率公式）+ 实测统计（语义化字段）。
- **执行位**：理论 = 离线；实测 = mod 侧（统计映射封死在 mod 侧）。
- **输入**：
```json
{
  "tool": "compute_rates",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "blueprint": { "kind": "handle", "id": "h-123" },
  "mode": "both",
  "moduleMultiplier": 1.0,
  "statistics": { "surface": "nauvis", "force": "player", "window": "one_minute", "minSampleTicks": 3600 },
  "pack": { "kind": "handle", "id": "pack-1" },
  "modContext": { "base": "2.1.24", "quality": true, "spaceAge": true, "source": "save-native" }
}
```
- **输出** `data`：
```json
{
  "unit": "per_sec",
  "items": {
    "iron-plate": {
      "theoretical": { "producedPerSec": 0.75, "consumedPerSec": 1.5, "source": "computed" },
      "measured": { "producedPerSec": 0.74, "consumedPerSec": 1.48, "window": "one_minute", "sampleTicks": 3600, "source": "game:flow_statistics" }
    }
  },
  "warnings": [],
  "modContext": { "base": "2.1.24", "quality": true, "spaceAge": true, "source": "save-native" }
}
```
- **错误语义**：采样不足（< `minSampleTicks`）→ 不给 `measured` 数 + warning（**禁止拿半窗读数充数**）；统计对象不存在 → `E_NOT_FOUND`。
- **幂等性/副作用**：theoretical = 纯函数；measured = 只读。
- **性能预算**：theoretical ≤2s；measured 读取 ≤1s（采样前置由调用方保证：跑满 3600 tick）。
- **API 依赖与陷阱**（实测口径 #6）：
  - 🔴 `LuaFlowStatistics` 对物品 **input = 产出、output = 消耗**（R-30，与直觉相反）——映射封死在 mod 侧，**契约只暴露 `producedPerSec` / `consumedPerSec`**，per-minute 永不出现。
  - 采样档位：`one_minute`（3600 tick 恰好 300 sample 满窗）；**禁用 `one_hour` 档**（窗口 3600 秒，只推进 60 秒读数严重偏低）。
  - 映射方向必须有"锚点用例"（1 台石炉炼铁板，`producedPerSec ≈ 理论值`）用物理常识校验，**不用另一份代码互验**（否则映射写反时契约与测试双重失效）。
  - 电力统计方法名未核实（open question Q2）。
  - `unit:"per_sec"` 禁与 `per_craft` 混容器。

### 3.8 `list_prototypes`

- **用途**：名字校验与原型查询（R-18 反幻觉：模型输出的每个名字须经 `prototypes.*` 校验存在）。
- **执行位**：mod 侧（运行时 `prototypes.*`）或离线 pack（同一份 `live_pack`）。
- **输入**：
```json
{
  "tool": "list_prototypes",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "query": { "kind": "recipe", "name": "plastic-bar" },
  "fields": ["categories", "ingredients", "products", "energy"],
  "limit": 50,
  "modContext": { "base": "2.1.24", "quality": true, "spaceAge": true, "source": "save-native" }
}
```
`query.kind` ∈ `item | recipe | entity | fluid | technology`；`name` 精确（不存在 → `E_NOT_FOUND`）；`nameContains` 模糊（空结果是正常返回、不是错误，真机空结果 JSON 为 `[]`）。输入示例里的 `modContext` 是**调用方声明的上下文**（离线工具用，§1.5），与信封顶层输出的 `modContext` 不冲突、不是 `data` 内字段。
- **输出** `data`（本块仅为 **data 片段**，`modContext` 由 §1.2 信封统一提供、置顶层，不在 `data` 内；真机 `out/proto-base.out` / `out/proto-sa.out` 同）：
```json
{
  "results": [
    {
      "name": "plastic-bar", "kind": "recipe",
      "categories": ["chemistry", "cryogenics"],
      "ingredients": [ { "name": "coal", "amount": 1 }, { "name": "petroleum-gas", "amount": 20, "phase": "fluid" } ],
      "products": [ { "name": "plastic-bar", "amount": 2 } ],
      "energy": 1.0, "source": "pack:live_pack"
    }
  ]
}
```
上例为 **SA 档**（`spaceAge=true`）真值：`plastic-bar.categories = ["chemistry","cryogenics"]`；**base 档**为 `["chemistry"]`（真机实测 `out/proto-base.out` / `out/proto-sa.out`）。示例取 SA 档是为展示 `categories` 复数数组，**不得当作 base 真值**。
- **错误语义**：精确名不存在 → `E_NOT_FOUND`（这是给模型的"你编了个名字"信号）；kind 非法 → `E_VALIDATION`。V1 `quality=none` 硬门控（§1.9.6），本工具输入**不接受 quality 参数**，故不触发 `E_QUALITY_UNAVAILABLE`（§1.3 已把 `list_prototypes` 从触发工具移除）；查询不存在的 quality 原型按 `E_NOT_FOUND` 处理。**quality 入参与 `E_QUALITY_UNAVAILABLE` 路径 V1 未实现、预留 M2**；选「调整错误表适用工具」而非保留触发工具的理由：本期无 quality 入参、无触发路径，保留会形成附录 E.4 契约漂移，M2 引入 quality 时再同时恢复入参与错误码。
- **Space Age 行为**：`list_prototypes` 属只读查询，SA 下**放行且全保真**，返回**存档原生 SA 原型全集**（非 base 子集）、须带 `W_SPACE_AGE_ACTIVE` 警告、**不**触发 `E_SURFACE_DISABLED`；客户端用于 V1 base 构造前须结合 `modContext` 过滤 SA 专有原型。详见 §1.9.6。
- **字段口径裁定（2026-11-06，实现侧提问）**：
  - **`phase` 不强制与 §3.6 需求表逐字段 1:1 统一**。本工具 `ingredients[]` / `products[]` 用紧凑写法：`phase:"fluid"` 必须显式标注，**缺省即 `phase:"item"`**；§3.6 的 `items[]` / `outputs[]` 每行带 `phase` 是需求表行级字段，供 DR-4 判"不可储存液/气处理方案"。两者共用枚举 `item | fluid`，字段密度按各自用途刻意不同；调用方解析本工具结果时须把缺省视为 `item`。
  - **`source` 按执行位取值（R-18 溯源，与 §1.2 枚举一致）**：mod 侧运行时读 `prototypes.*` → `runtime:prototypes`；离线 pack 执行位读 `live_pack` → `pack:live_pack`。两者由**执行位**区分（见本工具开头「执行位」条），既不靠顶层 `modContext` 区分，也不是同一逻辑标签的两种写法。§1.2 R-18 枚举已含两值。**已对齐、无已知偏差**：实现侧 `llm/list_prototypes.lua` 三副本 SOURCE 统一为 `runtime:prototypes`（`diff -q` 三副本 IDENTICAL）、`m1-test` 断言同步（`52 PASS/0 FAIL × 3`）；真机双档回归 `out/proto-source-base.out` / `out/proto-source-sa.out` 中 base 与 SA 的**所有**响应 `source` 均为 `runtime:prototypes`（SA 仍带 `W_SPACE_AGE_ACTIVE`、recipe 217/662 不变、`E_NOT_FOUND` 与 fuzzy `[]` 正常）。**上例（第 531 行）取离线 pack 执行位**，故 `source: "pack:live_pack"` 与该位取值一致、按 team-lead 裁决保留不回滚；mod 侧调用请以 `runtime:prototypes` 为准。SA 下数据源是存档原生 SA 原型全集（§1.9.6），由 `modContext.spaceAge=true` 表达，**不得**据 `pack:live_pack` 推断它是离线 base pack。⚠️ **离线 pack 执行位本期未实现**：现有 `live_pack.json` 仅为 base 档、无 SA 档 pack，故上例是**口径示意、不可由真机复现**；真机可复现的只有 mod 侧执行位（证据 `out/proto-source-base.out` / `out/proto-source-sa.out`），**M1 验收断言一律以 mod 侧实测 `runtime:prototypes` 为准**。
- **幂等性/副作用**：只读、幂等。
- **性能预算**：≤1s。
- **API 依赖与陷阱（2026-11-06 真机 RCON 实测，证据 `out/proto-base.out` / `out/proto-sa.out`）**：
  - `prototypes.recipe` / `prototypes.item` / `prototypes.entity` / `prototypes.fluid` / `prototypes.technology` **五容器全部存在**，均为 `LuaCustomTable`(userdata)；**不是 `game.X_prototypes`**。`helpers.table_to_json` 存在（function），`helpers.game_version = "2.1.24"`。
  - **`recipe.categories` 复数数组**（R-31）：`.category` 两档都抛 `LuaRecipePrototype doesn't contain key category.`；plastic-bar base `["chemistry"]` / SA `["chemistry","cryogenics"]`。
  - 元素形状（运行时原型真值）：`ingredients[i] = {amount:number, name:string, type:"item"|"fluid"}`；`products[i]` 另有 `affected_by_quality` / `independent_probability` / `shared_probability`；`energy` 为 number。契约 `data.results[]` 里的 `ingredients` / `products` 是**投影后的精简形状**（`{name, amount}`，fluid 另带 `phase`，与 §3.8 上例一致），不是原型直出；真机 end-to-end 信封已按此投影返回。
  - recipe 总数：**base 217 / SA 662**。SA 档 fuzzy `plastic` 实锤 SA 专有配方会进结果（`bioplastic`(organic)、`plastic-bar-recycling`(recycling)），印证 §1.9.6 的客户端过滤义务。
  - 🔴 **M1 真值 pack 必须与蓝图同源同档**：用 base pack 校验 SA 蓝图会把 SA 专有配方判成 `E_UNKNOWN_RECIPE` 造成**假失败**（反之 SA pack 给 base 蓝图会引入不存在的配方）。判定与过滤以顶层 `modContext` 为准（§1.5 / §1.9.6）。
  - 运行时拿不到 `data.raw`；显示名对照 `--dump-prototype-locale`（R-13），缺失回退内部名并显式说明。

### 3.9 `solve_layout`

- **用途**：布局求解（Interpose `engine.solve`，MIT，pin commit `2c1495678ab63757f37c3236b4d2a78464c5b185`）。产出完整布局（机器/机械臂/传送带/地下带/分流器平衡器/电线杆/管道），精确配比、确定性输出。**job 模式**（`job_new` / `job_step(budget)` 跨 tick）。
- **执行位**：mod 侧（`engine/` 嵌入）或离线 CLI 同源引擎（PoC-0 已证与 CLI 逐字节一致）。
- **输入**（首调 = create；续调 = step）：
```json
{
  "tool": "solve_layout",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "problem": {
    "output": { "item": "electronic-circuit", "rate": "3/2", "position": { "x": 19.5, "y": 0.5 }, "direction": 4 },
    "inputs": [ { "item": "iron-plate", "position": { "x": 0.5, "y": 0.5 }, "direction": 4 } ],
    "fluid_inputs": [ { "fluid": "petroleum-gas", "position": { "x": 0.5, "y": 3.5 } } ],
    "area": [ [0, 0], [20, 20] ],
    "tiers": { "machine": "assembling-machine-2", "belt": "transport-belt", "underground": "underground-belt", "inserter": "inserter" },
    "surface": "nauvis", "auto_inputs": false, "kind": "default"
  },
  "job": { "create": true, "budgetTicks": 50, "timeoutTier": "auto" }
}
```
续调：`{ "tool": "solve_layout", "job": { "id": "job-7", "step": true, "budgetTicks": 50 } }`
- **输出** `data`：
```json
{
  "job": {
    "id": "job-7", "status": "RUNNING",
    "progress": { "stepsUsed": 120, "stepsEstimated": 6273, "elapsedMs": 2100, "etaMs": 102000 },
    "timeoutTier": "500-1000", "softMs": 30000, "hardMs": 120000
  },
  "layout": {
    "payloadRef": { "kind": "handle", "id": "lay-1" },
    "entityCount": 114,
    "score": { "utilisation": 0.42, "buildCost": { "iron-plate": 450, "copper-plate": 95 } }
  },
  "warnings": [],
  "modContext": { "base": "2.1.24", "quality": false, "spaceAge": false, "source": "script.active_mods" }
}
```
（`layout` 仅在 `SUCCEEDED` 时出现；含 `interpose-*-port` marker，**必须先 `validate_layout` 再 `strip_port_markers`**。）
- **错误语义**：`E_BUSY`（RUNNING 时收到 create）；`E_JOB_FAILED`（引擎内部失败）；`E_TIMEOUT`（软超时 = warning + 可续跑；硬超时 = FAILED）；`E_VALIDATION`（problem 非法：`area` > 100×100、原料 > 4 种、5+ ingredients、rate 非法）；rate 超物理带宽（实测 2 输入端口电子电路 max ≈ 5/s，rate=6 不可行）→ `E_JOB_FAILED` + 明确 hint（**如实上报硬约束，属"资源可选项"该暴露的事实**）。
- **幂等性/副作用**：求解纯计算、无世界副作用；**相同 problem 输出字节级一致**（确定性实测 sha256 稳定，golden 可回归）；job 句柄非幂等（每次 create 新 id）。
- **性能预算**（实测口径 #8）：
  - 墙钟 p50：309 实体 **80ms** / 379 实体 **554ms** / 1333 实体 **28.1s**；tier-800 ≈ 6273 ticks ≈ **105s**。
  - `budgetTicks` 默认 **50**（p50_tick 2–3ms）；**max_tick 尖峰 482–762ms 不可预算掉**。
  - 超时分档：≤500 实体 15s / 500–1000 30s / >1000 120s。
  - **路由步骤数是性能自变量**（379 实体双链比 262 实体单链慢 5.4 倍）——预算估算看 `stepsEstimated`，不只看实体数。
- **API 依赖与陷阱**：
  - `engine.job_new` / `engine.job_step(job, pack, budget)`（跨 tick 状态须 `script.register_metatable` 注册 `fraction` 与 `heap`）；`require` 只能在加载期（`control.lua` 顶层）调用，游戏内函数内 `require` 致命。
  - 解决输出含 4 个 `interpose-*-port` 自定义实体（是 `table.deepcopy` 出的真传送带/真管道）；顺序硬约束：**先 validate 后 strip**。
  - `tiers.belt` 层级由调用方指定（纯 base 2.1.24 时 `belts[#belts]` = `express-transport-belt`，开 Space Age 是 `turbo-transport-belt`；marker 剥离替换名取 `problem.tiers.belt`，**禁止硬编码拔高层级**——PoC-B 教训）。
  - 限制：多产物配方（byproducts）不支持（advanced oil 需拒绝并给替代路线）；modules/beacons 不建模（裸机配比）；只在空地矩形 ≤100×100 内建。

### 3.10 `validate_layout`

- **用途**：静态校验布局（`engine.validate`）——重叠/端口/连通/供电/配比。
- **执行位**：同 `solve_layout`。
- **输入**：
```json
{
  "tool": "validate_layout",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "layout": { "kind": "handle", "id": "lay-1" }
}
```
- **输出** `data`：
```json
{
  "valid": true,
  "problems": [],
  "checks": { "overlap": "pass", "ports": "pass", "power": "pass", "connectivity": "pass", "ratios": "pass" }
}
```
- **错误语义**：校验不通过**不是错误**——`ok:true` + `valid:false` + `problems[]`（调用方决定重试）；输入坏 → `E_VALIDATION`。
- **幂等性/副作用**：纯函数、幂等。
- **性能预算**：≤1s（≤500 实体）。
- **API 依赖与陷阱**：**必须在 `strip_port_markers` 之前调用**（validator 要求 port 存在；实测 validate-after 报 `no-input-port`/`no-output-port`，顺序约束成立）。

### 3.11 `strip_port_markers`

- **用途**：端口 marker 剥离——`interpose-input-port` 等 4 个自定义实体改名为 `tiers.belt`（流体 marker → `pipe`），删除 `tags.interpose_item`。
- **执行位**：离线 / mod 侧（纯表变换）。
- **输入**：
```json
{
  "tool": "strip_port_markers",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "layout": { "kind": "handle", "id": "lay-1" },
  "tiers": { "belt": "transport-belt" }
}
```
- **输出** `data`：
```json
{
  "layout": { "kind": "handle", "id": "lay-2" },
  "entityCount": 114,
  "stripped": [
    { "entityIndex": 71, "from": "interpose-output-port", "to": "transport-belt" },
    { "entityIndex": 72, "from": "interpose-fluid-output-port", "to": "pipe" }
  ]
}
```
- **错误语义**：layout 缺 `tiers` 信息 → `E_VALIDATION`；无 marker 可剥 → 空 `stripped` 正常返回（幂等二调）。
- **幂等性/副作用**：纯函数、幂等（二次调用无变化）。
- **性能预算**：≤0.2s。
- **API 依赖与陷阱**：顺序硬约束（先 validate 后 strip，实测）；替换名取 `tiers.belt`（实测三用例均请求 `transport-belt`，旧脚本硬编码 `express-transport-belt` 属私自拔高层级）；未装 Interpose mod 的游戏导入时 4 个端口实体名不存在 → `import_stack()` 返回 -1，仅这 4 格被丢弃、不整图失败（推断，未实测）。

### 3.12 `build_ghosts`

- **用途**：把蓝图/布局落成 **ghost**（`build_blueprint{force_build=true}` 或逐实体 `create_entity{name="entity-ghost", ...}`）。**永不 revive**。
- **执行位**：mod 侧。
- **输入**：
```json
{
  "tool": "build_ghosts",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "blueprint": { "kind": "handle", "id": "lay-2" },
  "placement": { "position": { "x": 0, "y": 0 }, "direction": 0, "forceBuild": true },
  "mode": "ghost",
  "dryRun": false
}
```
- **输出** `data`：
```json
{
  "requested": 114, "placed": 114,
  "failed": [ { "position": { "x": 4.5, "y": 8.5 }, "entity": "transport-belt", "occupant": "transport-belt" } ],
  "ghostRefs": { "kind": "handle", "id": "g-1" },
  "achievementWarning": true,
  "undo": { "supported": false, "rollback": "clear_ghosts" }
}
```
- **错误语义**：`mode:"build"` → `E_MODE_DISABLED`（一期；M4 开启需三件套：undo 打包 + `act_clear_entities` + 确认门禁，附录 A.1）；放置失败**不抛错**——`failed[]` 结构化列出 + **占用者归因**（`create_entity` 失败只回 nil，必须 `find_entities_filtered{radius=1}` 找阻塞者——PoC-B 教训，否则错误信息把人引向错误假设）；超时 → `E_TIMEOUT`。
- **幂等性/副作用**：**非幂等**（重复调用叠加或碰撞失败）；副作用 = 世界新增 ghost；不消耗物品、**不进 undo 栈**、可 100% 回滚（`clear_ghosts`）。
- **性能预算**：≤2s（≤300 实体，实测 251/251 落成）；蓝图串经文件/句柄传入（单命令 ≤4KB）。
- **API 依赖与陷阱**：
  - 🔴 **`build_blueprint` / `revive` 都不接 undo 参数**；`LuaPlayer.undo_redo_stack` 只读、脚本无法触发 undo（主报告 §6.6）→ **契约不承诺 undo**，回滚只靠 `clear_ghosts` 与永不 revive。
  - 🔴 **`can_place_entity` 不可作 ghost 预检**（实测把 114/114 打成 33/114，81 个误报）：它查地形/水碰撞，而 ghost 创建绕过地形检查（与原版一致）。正确姿势：直接放置，失败后归因。与 DR-9"选区拒坏地形、ghost 落地不因地形拒放"自洽。
  - ghost 创建时传 `recipe` 字段即可读回 `get_recipe()`（PRD-A 已验证，产品形态不用改）；🔴 `.recipe` 属性访问直接崩（R-34）。
  - `achievementWarning: true`（`/sc` 路径永久禁用成就；产品默认形态不用 `/sc`）。

### 3.13 `clear_ghosts`

- **用途**：清除区域 ghost——**唯一回滚手段，必须 100%**（M2 验收门槛）。
- **执行位**：mod 侧。
- **输入**：
```json
{
  "tool": "clear_ghosts",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "area": [ [0, 0], [20, 20] ],
  "ghostRefs": { "kind": "handle", "id": "g-1" }
}
```
（`ghostRefs` 优先；无则按 `area` 清该区域全部 ghost。）
- **输出** `data`：
```json
{ "destroyed": 114, "remaining": 0, "verified": true, "survivors": [] }
```
- **错误语义**：`remaining > 0` → `ok:false` + `E_INTERNAL` + `detail.survivors[]`（回滚保证被破坏必须显式暴露，不得假装成功）。
- **幂等性/副作用**：幂等（清两次无害）；**只毁 ghost**（`entity-ghost` / `tile-ghost`），不碰真建筑。
- **性能预算**：≤2s（≤500 ghost）。
- **API 依赖与陷阱**：不可用 undo 代替（脚本触发不了）；🔴 禁止 `remove_undo_item`（只删记录不回滚实体，主报告 §6.6）。

### 3.14 `give_blueprint_item`

- **用途**：交付蓝图物品到背包/光标——**唯一交付出口**（实测口径 #2/#10）。
- **执行位**：mod 侧。
- **输入**：
```json
{
  "tool": "give_blueprint_item",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "blueprint": { "kind": "inline", "value": "0eNr…" },
  "target": "inventory",
  "label": "电子电路供料 4/s"
}
```
`target` ∈ `inventory` | `cursor`。
- **输出** `data`：
```json
{
  "itemRef": { "kind": "inventory-slot", "slot": 3 },
  "label": "电子电路供料 4/s",
  "entityCount": 114,
  "achievementWarning": true
}
```
- **错误语义**：目标槽满/无空位 → `E_VALIDATION` + hint（换 `target` 或清槽）；写库路径 → `E_BLUEPRINT_LIBRARY_READONLY`（防御性 dead code，附录 E.8）；无玩家 → `E_NO_PLAYER`。
- **幂等性/副作用**：**非幂等**（每调一次新增一个物品）；副作用 = 玩家背包/光标新增物品；**不写蓝图库**。
- **性能预算**：≤0.5s。
- **API 依赖与陷阱**：🔴 `player.blueprints` / `game.blueprints` 赋值**静默失败**（R-27 两侧独立复现）——契约层根本不存在写库 action；`blueprint_to_setup` 读即错；`valid_for_write=false`（my-blueprints 架对脚本只读）；`game.blueprints`（game 页签）虽可写但**产品禁止**（出口唯一化）。

### 3.15 `export_blueprint_string`

- **用途**：导出蓝图串（玩家手动粘贴 / 跨进程传输的最终形态）。
- **执行位**：mod 侧。
- **输入**：
```json
{
  "tool": "export_blueprint_string",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "ref": { "kind": "library-id", "id": "lib:0:2:7" },
  "prefer": "file"
}
```
`ref.kind` ∈ `library-id` | `inventory-slot` | `cursor` | `area-create`（`area-create` 附 `area` 字段，走 `create_blueprint{...}` + `export_stack()` 快照导出）。
- **输出** `data`：
```json
{
  "payloadRef": { "kind": "file", "path": "script-output/bp-x.txt", "bytes": 2566425, "sha256": "…" },
  "label": "万瓶1.4",
  "entityCount": 15558
}
```
- **错误语义**：`inline` 请求超 4KB 且无文件/句柄通道 → `E_PAYLOAD_TOO_LARGE`；内联尝试导致吞吐超时 → `E_RCON_PAYLOAD_TOO_SLOW`（按 A.5 语义：**耗时阈值**触发，不是长度）；`helpers.write_file` 未传 `for_player` / 目录未建 → `E_INTERNAL` + hint。
- **幂等性/副作用**：只读、幂等（`area-create` 为纯快照导出，不改世界）。
- **性能预算**：导出 ≤1s；**传输不走 RCON**（170ms/KB）；单命令 ≤4KB。
- **API 依赖与陷阱**：`LuaRecord:export_record()` / `LuaItemStack.export_stack()` / `create_blueprint{...}`；`helpers.write_file` 须传 `for_player` 且目录预建（R-33 同族）；Interpose 自带 encode 用 zlib stored 块会产出超长串——嵌入路径全程 Lua 表 → `set_blueprint_entities` 不经字符串，**仅导出时才编码**。

---

### 3.16 `derive_supply_chain`（M2 蓝图助手核心）

- **用途**：蓝图助手核心（M2）。给定目标物品，递归展开 `prototypes.recipe` 供应链到原材料，输出子工厂树 `tree`、净原料需求 `netRaw`、替代路线 `routes`、机台数/配比估算（`machineMix` / 节点 `machines`，M2.2 新增），以及副产品/销毁核算（`byproducts`，M2.5 新增）。
- **执行位**：mod 侧（运行时 `prototypes.*`），`source = "runtime:prototypes"`。与 §3.8 同一执行位与同源约束（R-18 溯源）。
- **输入**：
```json
{
  "tool": "derive_supply_chain",
  "ctx": { "surface": "nauvis", "force": "player", "qualityProfile": "none" },
  "targets": ["processing-unit"],
  "maxDepth": 64
}
```
`targets` 为物品/流体/配方名数组（也可单名 `target`）；不存在的名字 → `E_NOT_FOUND`（R-18 反幻觉，与 §3.8 同口径）；空/非法 → `E_VALIDATION`。`maxDepth` 可选（默认 64，环/截断保护）。
- **输出** `data`（仅 data 片段；`modContext` 由 §1.2 信封顶层提供）：
```json
{
  "source": "runtime:prototypes",
  "chains": [
    {
      "target": "processing-unit",
      "tree": { "item":"processing-unit", "depth":0, "kind":"recipe", "type":"item",
                "recipe":"processing-unit", "makes":1, "time":10, "rate":1.0,
                "machineType":"assembling-machine-3", "craftingSpeed":1.5, "machines":0.667,
                "products":[ {"name":"processing-unit","type":"item","amount":1,"rate":1.0,"isMain":true} ],
                "credited":false, "children":[ "..." ] },
      "netRaw": [ { "name":"copper-ore", "amount":40, "kind":"resource" }, "..." ],
      "routes": [ { "item":"copper-plate", "alternatives":[ { "recipe":"...", "out":1, "ingredients":["..."] } ] } ],
      "machineMix": { "assembling-machine-3": 12.3, "chemical-plant": 4.1, "refinery": 1.0 },
      "byproducts": [ { "name":"uranium-238", "type":"item", "rate":141.857, "consumed":0, "used":0, "voided":141.857 } ]
    }
  ]
}
```
- **字段口径**：
  - `tree` 每个 `recipe` 节点含 `recipe`(所选配方名) / `makes`(每批产出) / `time`(配方 energy) / `machineType`(匹配到的生产机原型名) / `craftingSpeed` / `machines`(维持根目标 1 个/秒所需的该节点机台数) / `children[]`(配料子节点，各带 `need` 配料量、`type`)。`resource` / `fluid-source` 为零成本叶子（`children=[]`）。`unknown` 节点表示原型存在但无前向配方（未计入 netRaw，如实暴露）。
  - `netRaw`：生产 1 单位目标摊平后的净原料需求（按 amount 降序）；`kind` ∈ `resource` | `fluid-source` | `unresolved`。与离线 PoC-A（`m2-poc/supply_chain.py`）逐位一致（base 档真机实测）。
  - `routes`：任何有 >1 条前向配方的 intermediates 的替代生产路线（含 `ingredients`），供 AI 选路线。
  - `machineMix`（M2.2）：整条链维持 **1 目标/秒** 所需的**各类机台总数**（按 `machineType` 汇总），即"配比/组合"——例如造 processing-unit 需 X 台组装机 + Y 台化工厂 + Z 台炼油厂。
  - `byproducts`（M2.5）：链级**副产品（联合产物 / side-product）核算**数组，每个元素 `{name, type, rate, consumed, used, voided}`：`rate` = 该物品作为某配方**非主产品**在整条链上的总产出速率；`consumed` = 该物品在链内被当作**输入**消耗的总速率；`used = min(rate, consumed)`（被链内其它配方内部复用、不计入净原料）；`voided = max(0, rate − consumed)`（**必须销毁 / 倒入 sink 的溢出量**）。`voided > 0` 即该副产品在链内无人消费、必须处理——AI 据其规划 void / sink 或改用替代路线减少溢出。`consumed > 0` 表示该副产品被链内复用。`products` 全为单产物配方时本数组为空。
  - 节点新增 `products`：`recipe` 节点的**全部产物**（含主产品与副产品），各 `{name, type, amount, rate, isMain}`，让 AI 看清每个配方到底产出什么；`rate` 为该产物实际产出速率（已含 M2.5 信用缩放），主产品 `isMain=true`。
  - 节点新增 `rate`（该节点实际产出速率，根=1.0）、`credited`（M2.5 信用缩放把该主产品线机台数压低时置 `true`，表示该主产品线被副产品抵扣、已缩容；其 `machines` 同步下调、`netRaw` 联动减少）。
  - **机台数算法（M2.2）**：根目标归一为产出速率 **1 个/秒**；向下传播各子节点速率 `R_child = R_parent × need / makes`；节点机台数 `machines = R_node × time / (makes × crafting_speed)`。生产机原型取自 `get_entity_filtered({type ∈ assembling-machine / furnace / chemical-plant / refinery})` 的 `crafting_speed` 与 `crafting_categories`，按"配方 categories 命中且 crafting_speed 最高"选机；无命中则 `machineType=null`（如实暴露、不臆造）。⚠️ 此为**理论满负荷**估算（忽略 beacon/模块/产能科技/质量/ miner 矿脉丰度），仅供蓝图助手初版配比参考；进阶因子留待 M3。资源开采（mining-drill / pumpjack / offshore-pump）因依赖地图矿脉，本期不估算。
  - **副产品 / 销毁算法（M2.5，精确处理）**：配方以固定比例产出**一组**产物（联合产物）。选定主产品决定该配方运转速率 `crafts = R_node / makes`，每个**非主产品**即以 `crafts × amount` 的速率作为**副产品**产出。信用迭代（≤16 次、因子 `f=max(0, demand(X)−sideProductRate(X)) / mainProd(X) ∈ [0,1]`）把"同一物品既被当副产品产出、又被当主产品单独建线生产"的那条主产品线机台数按 `f` 缩容（`node.credited=true`、`machines` 与 `netRaw` 联动下调），消除重复建线；迭代收敛（因子有界）。对每个被当作副产品的物品在链级报告 `voided = max(0, rate − consumed)`——**即必须销毁 / 倒入 sink 的溢出量**（销毁不改变其生产方机台数，因为主产品需求不变、副产品是连带产出）。`used = min(rate, consumed)` 表示被链内其它配方内部复用、不计入净原料。⚠️ `f` 有界 `[0,1]`，对罕见的互副产品环（A 副产 B、B 副产 A）至多 16 次迭代后停止、结果有界但不保证全局最优；如实暴露即可。
- **错误语义**：精确名不存在 → `E_NOT_FOUND`；`targets`/`target` 空或非法 → `E_VALIDATION`；Lua 异常被 `pcall` 包成 `E_INTERNAL`（任何 Lua 报错都不会逃逸进 RCON 命令）。
- **Space Age 行为**：`derive_supply_chain` 属只读分析，在 SA 下放行且全保真（§1.9.6 放行集），返回存档原生 SA 原型全集、须带 `W_SPACE_AGE_ACTIVE`（`dispatch.sa_warn` 已含本工具）；**不**触发 `E_SURFACE_DISABLED`。客户端用于 V1 base 构造前须结合 `modContext` 过滤 SA 专有原型（同 §3.8 义务）。
- **幂等性/副作用**：只读、幂等。
- **性能预算**：≤2s（base；`build_index` 遍历 217 配方、`collect_resources`/`build_machines` 各一次 `get_entity_filtered`；`MAX_NODES=5000` 上限）。
- **API 依赖与陷阱（2.1.24 真机 RCON 实测）**：
  - 读 `prototypes.recipe` / `prototypes.item` / `prototypes.fluid` + `prototypes.get_entity_filtered({filter="type",type="resource"})` 取资源（**无 `prototypes.resource` 容器**，R-35 同族坑；资源名即矿出 item/fluid 名）。
  - 生产机取 `get_entity_filtered({type ∈ assembling-machine / furnace})`；**`crafting_speed` 是方法 `e.get_crafting_speed()`（点号形式，返回 number；冒号形式 `e:get_crafting_speed()` 会把 self 当 quality 参数、报 "Invalid QualityID"）**，`crafting_categories` 是属性（字典形式）。`oil-refinery` / `chemical-plant` 实为 `type="assembling-machine"`（带流体旗标），故只需查 assembling-machine + furnace 两类即覆盖全部生产机。
  - `probabilities`/`amount_min+max` 经 `expected_amount` 折算（同 §3.8 / live_pack.chance）；桶装/回收/parameter 配方已在 `build_index` 排除防环。
  - 字段读取全部 `pcall` 包裹（2.1 对已移除 key 抛错）。

---

## 4. 实测口径 → 落点索引

| # | 实测口径（均有证据） | 落点 |
|---|---|---|
| 1 | 读取双通道并集 + 来源标注（library/inventory/paste）+ planner 记录 43 条 + 书 5 层递归 | §3.2 / §3.3 / §3.4（paste 通道 = `decode_blueprint` 的 `source:"paste"` 消费方） |
| 2 | 禁写蓝图库（R-27） | §1.9 / §3.14 / `E_BLUEPRINT_LIBRARY_READONLY` |
| 3 | 解码链显式 `0`+base64+zlib，禁 `helpers.decode_string`（8/8 返回 nil） | §3.4 |
| 4 | mod 上下文声明（R-35：15558 vs 6536） | §1.5，全部读取/统计工具输出 `modContext` |
| 5 | 方法不用属性（R-31 `.category` 抛错 / R-34 `.recipe` 抛错 / `script.active_mods`） | §1.6，§3.5–§3.8 / §3.12 |
| 6 | 静默语义（R-30 input=产出 / R-33 `{}`→`[]` / 越界静默 nil） | §3.7 / §1.2 / §3.2 |
| 7 | 单位双口径（per_craft vs per_sec，`unit` 枚举不混） | §1.4，§3.6（per_craft）/ §3.7（per_sec） |
| 8 | job 模式 + 进度回报 + 超时分档 + max_tick 尖峰 | §1.7，§3.9 |
| 9 | 需求表口径（closed_loop 排除 / unattributed_machines / parameter-0 占位） | §3.6 / §3.5 |
| 10 | 交付动作集 + 无 undo（永不 revive、clear_ghosts 100%） | §1.9，§3.12–§3.14 |
| 11 | 大 payload 不走 RCON（170ms/KB，单命令 ≤4KB） | §1.8，§3.15 |

---

## 5. open questions（未定论，M1/M4 开工前收敛）

| # | 问题 | 影响工具 | 来源 |
|---|---|---|---|
| **Q1** | `build_blueprint` 的确切签名：变更日志称 `item_index`、运行时文档称 `undo_index`，**参数名不一致**；是否接受 undo 参数亦未实测 | `build_ghosts`（备用逐实体路线）、M4 回滚路线 | 主报告 §12 #2/#3、§6.6 |
| **Q2** | `get_flow_count` 的 `count` / `sample_index` 签名；电力统计方法名（`get_electric_network_statistics(surface)` 未核实） | `compute_rates`（measured 路径） | 主报告 §12 #6 |
| **Q3** | 带 quality 的蓝图 JSON 结构（quality 字段如何出现在 entities/items） | `decode_blueprint` / `summarize_blueprint` / `compute_*` 的防御性兼容（V1 quality=none 只需不崩） | 主报告 §12 #9 |
| **Q4** | `entity-ghost` 经 `create_entity` 能否带 recipe / quality / direction（走逐个建造路线的前提） | `build_ghosts`（整体导入失败时的备用路径） | 主报告 §12 #5 |
| **Q5** | codex 观测字段 `lanes` / `lane_mix` / `trace` / `problems` 在 2.1.24 的可取得性（2.0 传送带重写过 lane 语义） | 未来 `observe_*` 扩展；决定是否补世界观测工具 | 主报告 §12 #4、附录 E.7 |
| **Q6** | 双通道对账精确数字（按 683 版重算交集标签；现值 165 基于截断版 383） | `read_blueprint_library` 的 `duplicateOf` 启发式精度 | 主报告 10.6 |

> 验证方式建议（主报告 §12）：一律 `serpent.block()` 打真值，不靠精读源码推断。

## 6. 与既有决策的一致性声明

- 分解规则 **DR-1~DR-9**（主报告 §6.4）不在本契约内实现，但 `compute_requirements` 的输出字段（`netVsCapacity` / `closedLoopItems` / `outputs[].phase` / `unattributedMachines`）是其唯一输入面，口径已对齐。
- **方案 A（永不 revive）**、`mode` 一期只接受 `"ghost"`、M4 开启 `build` 需三件套（附录 A.1/C.2）已写入 §3.12。
- 错误码含附录 A.5 三条新增（`E_VERSION_MISMATCH` / `E_SNAPSHOT_MISMATCH` / `E_BLUEPRINT_LIBRARY_READONLY`），`E_RCON_TOO_LONG` 按 A.5 更名为 `E_RCON_PAYLOAD_TOO_SLOW`（语义=吞吐超时）。
- 通过率口径按**整张用例**计（附录 A.2）、阈值分层（附录 A.3）、ground truth 优先级"游戏 > 外部计算器"（附录 A.4）属验收册职责，本契约以 `source` 字段支撑其实施。
