# M1 适配层说明：PoC-A 需求表 → 契约 §3.6

> 执行：contract-finalizer｜全程离线，未跑 Factorio 真机。
> 契约：`../mcp-contract.md` §3.6（402–463 行，camelCase schema）；PoC-A 基线：`../pocA/requirement.lua`（164 行，**未改动**）；schema：`../pocA/requirement-schema.json`；回归：`../pocA/check.lua`（87 断言）。

## 1. 交付物与复现命令

| 文件 | 性质 |
|---|---|
| `requirement_contract.lua` | 适配模块，纯 Lua 5.2，无 io/os，`require("requirement")` 后做字段映射 |
| `verify.lua` | 验证脚本（允许 io/os），5 张蓝图 + stock 变体 + 合成用例 + 87 基线复验 |
| `../out/m1-offline-verify-stdout.txt` | 验证 stdout 落盘（`tee` 产物） |

从 `poc0-interop` 根复现（package.path 沿用 PoC-A 写法）：

```bash
tools/lua524/lua52.exe m1-offline/verify.lua 2>&1 | tee out/m1-offline-verify-stdout.txt
tools/lua524/lua52.exe pocA/check.lua
```

实测结果：`== verify summary: 536 pass, 0 fail ==`（exit 0）；`== check summary: 87 pass, 0 fail ==`（exit 0，close()=`true exit 0`）。

## 2. 字段映射表（1:1 可映射项）

| PoC-A（snake_case） | 契约 §3.6（camelCase） |
|---|---|
| `meta.entity_count` | `meta.entityCount` |
| `meta.machine_count` | `meta.machineCount` |
| `meta.machines_by_recipe` | `meta.machinesByRecipe` |
| `meta.unattributed_machines` | `meta.unattributedMachines` |
| `meta.warnings` | `meta.warnings`（同名，内容经拆分，见 §4） |
| `items[].net_vs_stock` | `items[].netVsStock` |
| `items[].net_vs_capacity` | `items[].netVsCapacity` |
| `items[].closed_loop` | `items[].closedLoop` |
| `items[].consumed / produced / gross / net / role / balanced` | 同名原值 |
| `requirements[].net_vs_stock / net_vs_capacity` | `requirements[].netVsStock / netVsCapacity` |
| `requirements[].item / gross / net` | 同名原值 |
| `outputs[].item / surplus` | 同名原值 |

公式**保持 PoC-A 不变**（验证脚本逐行断言）：`gross = consumed`；`net = max(0, consumed − produced)`；`netVsStock = max(0, net − stock)`；`netVsCapacity = max(0, net − capacity)`（一期 capacity 恒空 → `= net`）。★ `net > 0` 才进 requirements，`net = 0` 的闭环中间产物自动排除（`product-also-intermediate` 的 copper-cable 已验证）。

## 3. 契约新增、PoC-A 无对应源的字段（新增，不是映射）

| 字段 | 生成方式 |
|---|---|
| `unit: "per_craft"` | 常量（契约 §1.4；输出中无 `per_sec`，脚本断言） |
| `closedLoopItems[]` | 由 `closed_loop == true` 的 items 行生成 `{item, consumed, produced, balanced}`，按 item 排序 |
| `unresolved[]` | 由 `meta.warnings` 文本结构化（见 §4）；并按 `machinesByRecipe` 补 `parameter-*` 占位行 |
| `modContext` | **调用方注入**（见 §4）；缺省为纯 base 摘要 |
| `items[].phase / items[].source` | 常量 `"item"` / `"computed"` |
| `outputs[].phase` | 常量 `"item"` |

`M.to_contract(t, opts)` 是核心映射函数；`M.analyze_string(bp_string, pack, pocA_opts, mod_context)` 是便捷封装（`pocA_opts` 原样透传 `{stock, capacity}`）。源表 `t` **只读不改**。

## 4. 不能 1:1 映射 / 有信息损失的项（如实上报）

1. **`unresolved` 是重构，不是等价映射**：
   - PoC-A 的 `warnings` 是自由文本，且 `unknown-recipe: XXX` **每个实体各追加一条**（重复）。适配层按 name 折叠成一条聚合行，`machines` 从 `machines_by_recipe[XXX]` **精确恢复**（不是猜测，比 warning 条数更准）；代价是丢失"哪条 warning 对应哪个实体"的逐实体信息（契约未要求，可接受）。
   - `parameter-*` 的 unknown-recipe 文本被**改判**为 `{kind:"parameterised", ref, placeholder:true}`（契约 §3.6：占位符 + warning 而非报错），kind 语义相对源文本发生变化。
   - `unattributed` 文本 warning 契约未定义对应 kind → **原样保留在 `meta.warnings`，不进 `unresolved`**（信息不丢失，但也没有结构化）。
   - 因此 `meta.warnings` 不再是 PoC-A warnings 的原样副本，这是契约要求的拆分所致。
   - 5 张真实蓝图全为 clean（`unresolved` 全空），故另加**合成用例**精确驱动这部分逻辑：重复折叠 / parameter 覆盖 / machines 恢复 / unattributed 透传，共 2 条 unresolved（`casting-iron` machines=2、`parameter-0` placeholder=true）。
2. **`phase` 一律 `"item"` 是降级，不是真值**：PoC-A 没有 fluid/item 区分；`fluid-plastic` 的 `petroleum-gas` 语义上是流体，却被标成 item。契约 §3.6 要 `outputs[].phase` 供 DR-4 判"不可储存液/气必须标处理方案"——**该能力在 M1 适配层尚未实现**，M2 需从 pack 的 ingredient type / `prototypes.fluid` 补真值。不粉饰。
3. **`source` 一律 `"computed"`**：PoC-A 无逐字段溯源；契约 §1.2 / R-18 的细粒度溯源（`game:cost_to_build` / `pack:live_pack` / `engine:solve`）留给 M2。
4. **`modContext` 完全新增**：PoC-A 没有任何 mod 上下文概念（正是 R-35 风险点）。适配层**不臆造**，由调用方注入；验证脚本注入纯 base 摘要（这 5 张蓝图由纯 base 测试场景生成，见 `../out/pocA-evidence.md`）。生产环境必须按契约 §1.5 用**存档原生 mod 集**的 `script.active_mods` 摘要注入，否则会静默得到残缺结果。

## 5. `declared_ports` 处置理由

- 契约 §3.6 输出 schema **未定义** `declared_ports`（它只是 PoC-A schema 的 optional 字段，来自 Interpose port tag 的 I/O 声明）。
- 决定：**源表 `t.declared_ports` 保留不动**（适配层只读，不删除、不修改 `requirement.lua` 本体），但**不映射进对外输出**。
  1. 塞入契约未定义字段 = 契约漂移（附录 E.4 明确要防）；
  2. 该字段对 vanilla 蓝图本就 absent，对 Interpose 布局是内部信息，M1 不消费；
  3. M2 若需要，先在契约里显式新增字段再映射，而不是现在偷偷加。
- 验证脚本断言 `out.declared_ports == nil` **且** `src.declared_ports ~= nil`，证明"内部保留 / 对外不暴露"两件事同时成立。

## 6. 关键原始输出行（摘自 `../out/m1-offline-verify-stdout.txt`）

```
SHAPE circuits                   unit=per_craft items=4 requirements=3 outputs=1 closedLoopItems=1 unresolved=0 meta={entityCount=114,machineCount=6,warnings=0}
SHAPE fluid-plastic              unit=per_craft items=3 requirements=2 outputs=1 closedLoopItems=0 unresolved=0 meta={entityCount=50,machineCount=1,warnings=0}
SHAPE product-also-intermediate  unit=per_craft items=4 requirements=2 outputs=1 closedLoopItems=1 unresolved=0 meta={entityCount=176,machineCount=5,warnings=0}
SHAPE three-ingredients          unit=per_craft items=6 requirements=3 outputs=1 closedLoopItems=3 unresolved=0 meta={entityCount=205,machineCount=4,warnings=0}
SHAPE smelt-circuits             unit=per_craft items=4 requirements=3 outputs=1 closedLoopItems=1 unresolved=0 meta={entityCount=262,machineCount=4,warnings=1}
SHAPE circuits+stock             unit=per_craft items=4 requirements=3 outputs=1 closedLoopItems=1 unresolved=0 meta={entityCount=114,machineCount=6,warnings=0}
SHAPE synthetic-unresolved       unit=per_craft items=0 requirements=0 outputs=0 closedLoopItems=0 unresolved=2 meta={entityCount=7,machineCount=3,warnings=1}

== PoC-A 87 断言基线复验（popen tools\lua524\lua52.exe pocA/check.lua 2>&1）==
check.lua summary: == check summary: 87 pass, 0 fail ==
check.lua close(): ok=true why=exit code=0

== verify summary: 536 pass, 0 fail ==
```

★ 闭环排除的原始证据（`product-also-intermediate`，`../out/m1-offline-verify-stdout.txt:212-219, 226, 298-313`）：
```
"closedLoopItems": [ { "balanced": true, "consumed": 6, "item": "copper-cable", "produced": 6 } ],
"copper-cable": { ... "net": 0, "closedLoop": true, "balanced": true, ... },
"requirements": [ { "item": "copper-plate", "net": 3 }, { "item": "iron-plate", "net": 2 } ]   // 无 copper-cable
```

## 7. 已知坑与边界

- **R-33 复现**：`cli.json` 把空数组编码成 `{}`（stdout 中 `"unresolved": {}`、`"warnings": {}`、`"unattributedMachines": {}` 可见）。契约 §1.2 规定由 **MCP 层**规范化为 `[]`；本离线适配层输出 Lua 表，空表在 Lua 层无对象/数组歧义，**序列化差异不在此层消除**（未偷偷改写，如实保留）。
- 契约 §1.4：`unit` 恒 `per_craft`，输出中无 `per_sec`（脚本有断言）。
- `io.popen` 在 Windows 走 cmd.exe，exe 路径必须用反斜杠（`tools\lua524\lua52.exe`），正斜杠会被当成命令名——这是验证脚本内 `CHECK_CMD` 用长字符串写明反斜杠的原因（实测过）。
- 5 个 case 名与 `check.lua` 一致；`poca/` 目录里另有 `report.txt` / `summary.txt`（报告文件，非蓝图串），未纳入。

## 8. 被测对象统一入口（2026-11-06 新增）

M1「20 张蓝图材料清单误差 0」验收脚本需要 Python 侧批量求值，故新增：

| 文件 | 用途 |
|---|---|
| `cli.lua` | Lua 侧入口（允许 io/os）：`lua52.exe m1-offline/cli.lua <repo_root_abs> <bp_string_file> <pack_file> [opts_json_file]` → stdout **单行 JSON**（§3.6 形状）。`package.path` 依据传入的 repo 根绝对路径构造（统一正斜杠 + 保留原 path 兜底），因此**从任意 cwd 调用都能 require 成功**；不能改回相对写法。opts 文件为 `{"modContext":{...},"stock":{...},"capacity":{...}}`，缺省 modContext 由适配层填纯 base。 |
| `runner.py` | Python 标准库入口：`analyze(bp_string, pack_path="factorio-data/script-output/poc0/live-pack.json", mod_context=None, stock=None, capacity=None) -> dict`。`bp_string` 是蓝图串**内容**不是路径，runner 写临时文件交给 cli.lua；`REPO_ROOT` 由 `__file__` 推出，相对 pack 路径自动解析到 repo 根。用法：`sys.path.insert(0, "m1-offline"); import runner`。 |
| `verify_runner.py` | 自测：5 张蓝图 × `runner.analyze` 对比 `verify.lua` 的 SHAPE、回归 536/87、R-33 规范化单测、cwd 独立性。 |

复现（从 `poc0-interop` 根）：
```bash
python m1-offline/verify_runner.py 2>&1 | tee out/m1-runner-verify-stdout.txt
```
实测 `== runner verify summary: 286 pass, 0 fail ==`（exit 0）；脚本内复验 `verify.lua 536 pass/0 fail`、`check.lua 87 pass/0 fail`。

### R-33 规范化的处置（如实）

- 契约 §1.2 规定 `cli.json` 空数组 `{} → []` 是 **MCP 层**职责。本轮把它**前移到 runner.py**：Lua / cli.lua 层**未改写序列化**（cli.lua 的 `json.encode` 不带 indent，原样输出 `{}`）。
- 规范化**只按已知字段白名单**、不递归猜测：数组字段 `closedLoopItems` / `unresolved` / `requirements` / `outputs` / `meta.warnings` 的空 `{}` 还原为 `[]`；对象字段 `meta.unattributedMachines` / `meta.machinesByRecipe` / `items` **保持 `{}`**（它们是 map，转成 `[]` 会破坏 `pocA/requirement-schema.json` 的 `type:object`）。
- ✅ **team-lead 已裁决：维持 `{}`**：派单白名单把 `meta.unattributedMachines` 误列入「还原为 `[]`」的数组字段；但 `pocA/requirement-schema.json:16` 定义它是 `"type":"object","additionalProperties":{"type":"integer"}`（机器名 → 数量），契约 §3.6 示例也是 `{"stone-furnace": 10}`，转 `[]` 会破坏 schema。runner.py 把它列入 `_OBJECT_FIELDS_KEEP` 保持 `{}`，并在自测里断言它是 `dict`——该处置经 team-lead 独立复核批准，runner.py 不用改。

## 9. 契约漂移修补（同一轮，仅改 `../mcp-contract.md`）

`list_prototypes` 被加入 Space Age 读取放行集后，契约同步：放行集、`E_SURFACE_DISABLED` / `W_SPACE_AGE_ACTIVE` 适用工具、§1.9.6 的 SA 语义（返回**存档原生 SA 原型全集**、客户端须结合 `modContext` 过滤后才能用于 V1 base 构造、须返回 `W_SPACE_AGE_ACTIVE`）、§3.8 的 SA 行为说明。改动行号见交付汇报。契约其余条款未动。

### 9.1 2026-11-06 实现侧口径裁定（mod-interface-expert-2 提出，契约已定稿）

- **`W_SPACE_AGE_ACTIVE`**：dispatch 已把 `list_prototypes` 纳入 sa_warn，code/message 逐字未改；契约 §1.9.6 已同步，并明确三个 read 工具 code/message **逐字一致**、警告置于**信封顶层 `warnings`**。
- **`phase`**：裁定**不统一**——§3.8 保持「仅 fluid 显式标 `phase`、缺省即 `item`」的紧凑写法（实现无需改）；§3.6 每行带 `phase` 是需求表 DR-4 行级字段。两者共用枚举 `item|fluid`，字段密度按用途刻意不同。
- **`modContext`**：裁定**信封顶层**（§1.2），§3.8 输出示例已移出 `data`；实现侧本就置顶层，无需改。§1.2 新增「字段归属」澄清，覆盖全篇工具示例（示例里重复出现的 `modContext` 仅为示意）。
- **`source`**：R-18 枚举新增 `runtime:prototypes`；按执行位取值（mod 侧 `prototypes.*` → `runtime:prototypes`，离线 pack → `pack:live_pack`）。**已对齐、无已知偏差**：实现侧三副本 SOURCE 统一为 `runtime:prototypes`、`m1-test` 断言同步、真机双档回归 `out/proto-source-base.out` / `out/proto-source-sa.out` 所有响应 `source` 均为 `runtime:prototypes`；契约 §3.8 的 source 口径已按此确定口径定稿（见交付汇报行号）。
- **`E_QUALITY_UNAVAILABLE`**：§1.3 触发工具移除 `list_prototypes`（本期无 quality 入参、无触发路径），保留 `compute_*`。
