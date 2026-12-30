# M3 验收测试矩阵（m3-test-matrix.md）

> 阶段：Phase 1（起草验收测试矩阵，对齐 M3 设计 `m3-design.md` §4 九条门槛与 `mcp-contract.md` 的 v1 口径）
> 作者视角：游戏 QA 工程师（QA）
> 性质：**仅测试设计文档**，不实现被测代码、不启动 Factorio。
> 关键约束：**真机验证被 Host 安全策略拦截**——本机同一次 Bash 调用内启动 Factorio headless server + 拉起游戏进程会被 deny。因此所有「真机」用例一律标注 `状态: BLOCKED`，只设计好，待用户在安全提示处放行 Factorio 进程后运行。
> 标识符约定：接口名 / 错误码 / 字段名保留原文（英文），正文中文。

---

## 0. 被测接口与真值源（对齐 m3-design.md / mcp-contract.md）

| 接口 | 来源 | 类型 | 说明 |
|---|---|---|---|
| `decompose_chain(tree) → problem[]` | M3 新建（m3-design §1.2 [A]） | 纯转换（mod 侧 Lua） | `tree`（M2 `derive_supply_chain` 输出）→ 子工厂 `problem[]` |
| `solve_layout` | mcp-contract §3.9 | derived/write | Interpose 引擎封装，job 模式 |
| `validate_layout` | mcp-contract §3.10 | derived/write | 静态校验（overlap/ports/power/connectivity/ratios） |
| `build_ghosts` | mcp-contract §3.12 | derived/write | 落成 ghost，永不 revive |
| `give_blueprint_item` | mcp-contract §3.14 | derived/write | 交付蓝图串（背包/光标，禁写库） |
| `clear_ghosts` | mcp-contract §3.13 | 交付回滚 | 唯一回滚手段，必须 100% |
| `strip_port_markers` | mcp-contract §3.11 | 布局 | port marker→belt/pipe 改名（validate 之后） |
| `codec.encode` / `codec.decode` | blueprint_string.lua:329 / :311 | 编解码 | `"0"+base64(zlib stored-block))` |
| `derive_supply_chain` | mcp-contract §3.16 | 只读分析（M2） | **真值源**：`tree` / `machineMix` / `netRaw` / `byproducts.voided` |

**真值口径优先级**（同契约附录 A.4）：游戏运行时 > 离线引擎 > 外部计算器。`machineMix` / `netRaw` / `byproducts.voided` 以 `derive_supply_chain`（`source=runtime:prototypes`）为对照真值。

**离线 fixture 来源**：`decompose_chain` 的输入 `tree` 取 M2 `derive_supply_chain` 的实测 JSON（即 `diag_m2.py` 产出的 `m2-<tag>.json`）。该 fixture 由一次 M2 真机运行**预先采集**并存为测试数据；离线测试阶段只读取 fixture，**不再启动 Factorio**（满足「不启 Factorio」约束）。三档 target：`processing-unit`（含化工厂/炼油厂/组装机多机种 + 副产品 `uranium-238` voided>0）、`advanced-circuit`、`low-density-structure`。

---

## 1. 验收门槛 → 测试用例映射表

九条门槛（m3-design §4）逐条映射。类型：`离线` = 不启 Factorio；`真机` = Factorio headless + RCON，当前 `BLOCKED`。

| 门槛# | 门槛名 | 用例 ID | 用例名称 | 类型 | 前置条件 | 步骤摘要 | 断言摘要 | 通过判据 |
|---|---|---|---|---|---|---|---|---|
| 1 | 无重叠 | TC-RT-GEO-01 | ghost 几何无重叠 | 真机(BLOCKED) | M3 已落地某 target 的 ghost | build_ghosts → RCON 枚举 entity-ghost → 两两 AABB 比对 | 任意两实体 overlap area==0 | overlap=0（100%） |
| 2 | 端口连通 | TC-RT-PORT-01 | 跨子工厂端口连通 | 真机(BLOCKED) | 同上 + composition 完成 | 取每对 output-port→input-port，RCON 探测 belt/pipe 物流网连通 | validate.checks.ports=="pass" 且 声明端口对 100% 可达 | 连通率=100% |
| 3 | 供电达标 | TC-RT-PWR-01 | 统一电网覆盖 | 真机(BLOCKED) | 同上 | RCON 取每台 machine 的 electric_network_id，与 pole 网络比对 | validate.checks.power=="pass" 且 100% 机器入网 | 覆盖率=100% |
| 4 | 配比达标 | TC-DEC-02 | 机台数= machineMix（离线一致） | 离线 | M2 fixture 已加载 | 对 decompose_chain 输出按 machineType 汇总 machines | Σproblem.machines == machineMix[±1e-6] | 误差≤1e-6 |
| 4 | 配比达标 | TC-RT-RATIO-01 | 满负荷产出= netRaw（真机） | 真机(BLOCKED) | ghost 已落地，跑 3600 tick | 读 flow_statistics：target producedPerSec≈1.0，raw consumed≈netRaw | producedPerSec(target)≈1.0；各 netRaw 项 consumed≈netRaw | 误差≤1e-6 |
| 5 | 副产品 sink | TC-DEC-03 | voided>0 生成 sink problem（离线） | 离线 | M2 fixture 含 byproducts | 对每个 voided>0 项，断言 decompose_chain 产出对应 sink problem | sink problem 数==voided>0 项数；target item 一致 | 100% 覆盖 |
| 5 | 副产品 sink | TC-RT-SINK-01 | 副产物进 infinity chest（真机） | 真机(BLOCKED) | ghost 含 sink 实体 | RCON 查 infinity chest 过滤项==voided 物品；flow 验证主速率不变 | sink 实体存在；副产速率进 sink≈voided；主产不变 | 覆盖=100%，主线偏差≤1e-6 |
| 6 | 蓝图串可逆 | TC-CODEC-01 | encode→decode 可逆（离线） | 离线 | layout JSON 已知 | codec.encode(layout)→串→codec.decode→实体集 | decode 实体集==原 layout（排除 entity_number）；版本字节=="0" | 集合相等，数值≤1e-6 |
| 6 | 蓝图串可逆 | TC-RT-BP-01 | 蓝图串游戏可读+实体一致（真机） | 真机(BLOCKED) | give_blueprint_item 已交付串 | RCON：用串 import 临时 blueprint，比对实体名/位置 | 实体名集合==layout；version="0" | 集合相等，位置≤ε |
| 7 | 范围门控 | TC-HDL-03 / TC-SA-01 | SA 闸门（离线 mock） | 离线 | mock `script.active_mods["space-age"]=true` | 调 4 写工具 + 读工具 | 4 写工具 E_SURFACE_DISABLED；读工具不受影响 | 写 100% 拒，读 0% 拒 |
| 7 | 范围门控 | TC-SA-02 | SA 闸门（真机） | 真机(BLOCKED) | 加载 SA 存档 | 调 4 写工具；调 derive_supply_chain 等读工具 | 写 E_SURFACE_DISABLED；读 ok+W_SPACE_AGE_ACTIVE | 同离线 |
| 8 | 可回滚 | TC-RT-ROLL-01 | clear_ghosts 回滚 | 真机(BLOCKED) | ghost 已落地 | build_ghosts→clear_ghosts→RCON 复核 | destroyed==placed；remaining==0；无真建筑被删 | survivors==[] |
| 9 | 性能预算 | TC-PERF-01 | solve/validate/build 预算 | 真机(BLOCKED) | 各档实体测 | 计时 solve/validate/build_ghosts | solve≤分档；validate≤1s(≤500)；build≤2s(≤300) | 全档不超时 |

> 注：门槛 4 / 5 / 6 / 7 均有「离线一致 + 真机闭环」两层；离线层现在即可验证**规格一致性**，真机层在放行后验证**游戏内真实行为**。

---

## 2. 离线单元测试（不启 Factorio）

### 2.1 链分解器 `decompose_chain`（纯转换，推荐 Lua stub + Python 交叉校验）

**被测函数**：`decompose_chain(tree) → problem[]`（m3-design §1.2 [A]）。
**Fixture**：`m2-<target>.json`（M2 `derive_supply_chain` 实测，`source=runtime:prototypes`），target ∈ {processing-unit, advanced-circuit, low-density-structure}。
**运行方式（二选一，均不启 Factorio）**：
- A. Lua stub：`luajit`/`busted` 加载 `decompose_chain.lua`，stub 掉 `prototypes`/`engine`，直接喂 fixture `tree` 断言输出。
- B. Python 对照：把 fixture `tree` 按同一映射规则在 Python 内重算，断言与 Lua 实现输出字节级一致（交叉验证，防单边漂移）。

#### TC-DEC-01：problem 数量与字段完整
- 步骤：walk `tree`，收集 `kind=="recipe" && machineType!=nil` 的节点 N；调用 `decompose_chain(tree)` 得 `problems`。
- 断言：
  - `len(problems) == len(N)`（每有机器型的 recipe 节点产 1 个 problem）。
  - 每个 problem：`output.item==node.item`、`output.rate==node.rate`（容忍浮点 1e-9）、含 `position`/`direction`/`area`/`tiers`。
  - `problem.inputs` = 按 item 聚合的 `children.need` 之和；`problem.fluid_inputs` = `type=="fluid"` 的 children 子集；两集合并集 == children 全量。
  - `problem.area` 为矩形且 `width<=100 && height<=100`（硬约束，mcp-contract §3.9）。
  - `problem.machineType == node.machineType`。
- 通过判据：全部等式成立，无孤儿节点、无丢失 children。

#### TC-DEC-02：配比一致（与 M2 `machineMix`）
- 步骤：对 fixture 的 `chain.machineMix` 与 `decompose_chain` 输出做按机种汇总。
- 断言：
  - 对每个 `machineType X ∈ machineMix`：`Σ(problem.machines for problem.machineType==X) == machineMix[X]`，误差 `≤1e-6`。
  - 每个 problem：`problem.recipe == node.recipe`、`problem.machines == node.machines`（误差 `≤1e-9`）。
  - `machineMix` 的机种集合 == problem 实际出现的 `machineType` 集合。
- 通过判据：Σ 误差全档 `≤1e-6`。**此用例即「配比正确」的离线核心判据**。

#### TC-DEC-03：副产品 `voided>0` 生成 sink problem
- 步骤：取 fixture `chain.byproducts[]`，筛 `voided>0` 项；检查 `decompose_chain` 是否对每项产出 sink problem。
- 断言：
  - sink problem 数量 == `count(byproducts[].voided>0)`。
  - 每个 sink problem：`target==byproduct.name`、`is_sink==true`（或等价标记），挂接在产生该副产品的节点 output 口。
  - `voided<=0` 的项**不**生成 sink problem。
- 通过判据：覆盖 `=100%`，无误生成。
- 说明：`processing-unit` 的 `uranium-238`（`voided≈141.857`）必命中此用例；`advanced-circuit`/`low-density-structure` 若无 voided 项则该用例自动 PASS（0 项 0 问题）。

#### TC-DEC-04：三档 fixture 一致回归
- 步骤：对 `advanced-circuit`、`low-density-structure` 重复 TC-DEC-01~03。
- 断言：三档均通过 DEC-01（problem 数量>0、字段完整）、DEC-02（machineMix 一致）；DEC-03 按各档实际 voided 情况判定。
- 通过判据：三档全 PASS。

### 2.2 四个 handler 逻辑（mock `engine.solve` / `engine.validate` / `codec`）

**被测控制流**（mcp-contract 顺序硬约束：先 validate 后 strip）：
`solve_layout` → `validate_layout` → `strip_port_markers` → `codec.encode`（供 `give_blueprint_item`）/ `build_ghosts`（用 stripped layout）。
mock 对象：`engine.solve`（返回 layout handle）、`engine.validate`（返回 `checks`）、`codec.encode/decode`、`dispatch` 的 SA 闸门。

#### TC-HDL-01：控制流与错误传播
- 步骤：给定合法 problem，依次调用 4 handler（含 strip/encode），mock 均返回成功。
- 断言：
  - 调用顺序严格为 solve→validate→strip→encode/build→give；validate **先于** strip（顺序硬编码，违反即失败）。
  - 每步 `ok:true` 且 handle 正确传递下一步。
  - 错误传播：若 `engine.solve` 返回 `E_JOB_FAILED`，下游（validate/build/give）**不被调用**，直接透传 `E_JOB_FAILED`（`retryable` 按契约）。
- 通过判据：顺序正确 + 错误不穿透。

#### TC-HDL-02：`E_VALIDATION`（面积超界等）
- 步骤：
  - `solve_layout` 入参 `area=[[0,0],[120,120]]`（width>100）→ 期望 `E_VALIDATION`。
  - `inputs>4` 种 / `5+ ingredients` / `rate` 非法（非正数或超物理带宽）→ 期望 `E_VALIDATION`。
- 断言：返回 `ok:false, code:E_VALIDATION, retryable:false`（mcp-contract §3.9）。
- 通过判据：三类非法输入全命中 `E_VALIDATION`。

#### TC-HDL-03：`E_SURFACE_DISABLED`（SA 闸门，离线 mock）
- 步骤：mock `script.active_mods["space-age"]=true`；分别调用 `solve_layout`/`validate_layout`/`build_ghosts`/`give_blueprint_item`。
- 断言：四个均返回 `ok:false, code:E_SURFACE_DISABLED, retryable:false`；而读工具（`derive_supply_chain`/`read_*`/`list_prototypes`）**不受影响**（仍 `ok:true` 或按各自错误码）。
- 通过判据：4 写工具 100% 拒，读工具 0% 拒（见 §4 TC-SA-01 同义）。

#### TC-HDL-04：边界错误码
- `build_ghosts` 入参 `mode:"build"` → `E_MODE_DISABLED`（一期禁用，mcp-contract §3.12）。
- `solve_layout` 在 RUNNING job 收到 create → `E_BUSY` + hint「先 cancel」。
- `clear_ghosts` 后 `remaining>0` → `ok:false, E_INTERNAL`，`detail.survivors[]` 显式暴露。
- 通过判据：三个边界码全部按契约返回。

### 2.3 `codec.encode`/`decode` 可逆（纯 Python/Lua，不启 Factorio）

#### TC-CODEC-01：zlib stored-block 编解码互逆
- 步骤：用 layout JSON（含 entities）跑 `codec.encode` → `"0"+base64(zlib(json))`；再 `codec.decode` 回 JSON。
  - Python 侧用标准 `zlib`（stored block：等效 `zlib.compressobj(9, zlib.DEFLATED, 0)` 或直接对齐 `0x78 0x01` stored-block 头 + adler32 尾）复刻 `blueprint_string.lua:329`。
- 断言：
  - 版本字节 == `"0"`。
  - decode 后 `entities` 集合（按 `name`+`position` 归一化，排除 `entity_number` 重排差异）== 原 layout 实体集。
  - 与 M1 vendored / Interpose 同款 encode 产出**字节级一致**（PoC-0 已证离线/mod 同源）。
- 通过判据：互逆成功且字节级一致。

---

## 3. 真机测试（Factorio headless + RCON，沿用 diag_m2.py 范式）

> **每条用例顶部强制标注**：`状态: BLOCKED — 待用户在安全提示放行 Factorio 进程`。
> **运行范式**（同 `diag_m2.py`：同一次 Bash 调用内 启动→测试→kill；跨 sandbox 后台任务不可见，禁止拆命令）：
```
factorio.exe --start-server factorio-data/saves/m3-base.zip --rcon-port 27015 \
    --rcon-password <RCON_PASSWORD> --config config/config.ini \
    --mod-directory m1-mods --server-settings config/server-settings.json &
FPID=$!
sleep 8
python bridge/diag_m3.py --target processing-unit --target advanced-circuit --target low-density-structure 2>&1 | tee bridge/m3-<tag>.out
# 收尾（必须 kill，否则进程滞留被 Host 视为未释放）
kill -9 $FPID; taskkill //IM factorio.exe //F
```
> 客户端 `bridge/diag_m3.py` 复用 `bridge.Bridge`（RCON 串行队列，`diag_m2.py` 同款），连接重试 40 次 × 1s，调用 `session_hello` → `derive_supply_chain`（取真值）→ `solve_layout` → `validate_layout` → `strip_port_markers` → `build_ghosts`/`give_blueprint_item` → `clear_ghosts` 链路。

### TC-RT-GEO-01　`状态: BLOCKED — 待用户在安全提示放行 Factorio 进程`
- 前置：M3 已对 `processing-unit` 落地 ghost（base 存档）。
- 步骤：
  1. `build_ghosts` 返回 `placed` 数。
  2. RCON `/sc` 枚举该区域 `entity-ghost`，取每实体 AABB。
  3. 两两计算 overlap area。
- 断言：任意两实体 `overlap_area == 0`；`validate_layout.checks.overlap == "pass"`。
- 通过判据：overlap = 0（100% 无重叠）。

### TC-RT-PORT-01　`状态: BLOCKED — 待用户在安全提示放行 Factorio 进程`
- 步骤：取 composition 后每对 `interpose-output-port → interpose-input-port`（stripped 后为 belt/pipe）；RCON 探测物流/流体网连通（相邻 belt 同向连接、pipe 同一流体网）。
- 断言：声明端口对 100% 连通；`validate_layout.checks.ports == "pass"` 且 `connectivity == "pass"`。
- 通过判据：端口连通率 = 100%。

### TC-RT-PWR-01　`状态: BLOCKED — 待用户在安全提示放行 Factorio 进程`
- 步骤：RCON 取每台 machine 的 `electric_network_id`，与 electric_pole 所在网络比对；fluid 类须 `fluid_inputs` 到位（offshore-pump + pipe 网）。
- 断言：100% 机器入电网；`validate_layout.checks.power == "pass"`。
- 通过判据：电网覆盖率 = 100%。

### TC-RT-RATIO-01　`状态: BLOCKED — 待用户在安全提示放行 Factorio 进程`
- 步骤：
  1. 落地 ghost 后**激活工厂**（注意：ghost 不 revive，本用例需额外走 revive 通道或单独造可运行副本——见下方「实现备注」）。
  2. 跑满 `one_minute` 窗（3600 tick，mcp-contract §3.7 禁用 `one_hour`）。
  3. 读 `flow_statistics`：`producedPerSec(target)`、`consumedPerSec(raw)`（R-30：input=产出/output=消耗，映射封死在 mod 侧）。
- 断言：
  - `producedPerSec(target) ≈ 1.0`（根目标 1 个/秒，容忍 `≤1e-2` 量纲波动）。
  - 对每个 `netRaw[]` 项：`consumedPerSec(name) ≈ netRaw[name]`（误差 `≤1e-6`，裸机理论值口径）。
  - 与 `derive_supply_chain` 真值一致。
- 通过判据：target 与 raw 速率误差全 ≤ 1e-6（裸机口径；beacons/modules 不建模，m3-design R6 已知偏差，v1 接受）。
- **实现备注**：ghost 永不 revive（契约硬约束），故「满负荷仿真」需另建可运行副本或专用 revive 测试存档；该副本**不在 M3 交付物内**，仅用于本验收。需 team-lead 确认 revive 通道是否借 M4 三件套临时开 `mode:"build"` 于此用例。

### TC-RT-BP-01　`状态: BLOCKED — 待用户在安全提示放行 Factorio 进程`
- 步骤：`give_blueprint_item`（或 `export_blueprint_string`）得串 → RCON 内用串 `import_stack`/临时 blueprint 反解 → 比对实体名集合与位置。
- 断言：实体名集合 == `solve_layout` 产出的 layout；version 字节 == `"0"`；`codec.decode`（离线侧 TC-CODEC-01）与之互逆。
- 通过判据：集合相等、位置 `≤ε`、可读。

### TC-RT-SINK-01　`状态: BLOCKED — 待用户在安全提示放行 Factorio 进程`
- 步骤：针对 `processing-unit` 的 `uranium-238`（`voided>0`），RCON 查 sink 实体（infinity chest 配置 dump / burner / 销毁器，待 Q3 定）。
- 断言：sink 实体存在且过滤项 == voided 物品；副产速率进 sink ≈ `voided`；主线生产速率不变（`voided` 不影响生产方机台数，mcp-contract §3.16）。
- 通过判据：voided>0 项 100% 有 sink；主线速率偏差 ≤ 1e-6。

### TC-RT-ROLL-01　`状态: BLOCKED — 待用户在安全提示放行 Factorio 进程`
- 步骤：`build_ghosts` → 记录 `placed` → `clear_ghosts` → RCON 复核区域 ghost 数。
- 断言：`destroyed == placed`、`remaining == 0`、`survivors == []`；真建筑（非 ghost）未被触碰；二次 clear 幂等。
- 通过判据：survivors == []（回滚 100%）。

---

## 4. SA 闸门测试

### 4.1 离线（TC-SA-01 / TC-HDL-03 同义）
- mock `script.active_mods["space-age"]=true`，断言 4 写工具返回 `E_SURFACE_DISABLED`、读工具放行（见 §2.2 TC-HDL-03）。

### 4.2 真机（TC-SA-02）　`状态: BLOCKED — 待用户在安全提示放行 Factorio 进程`
- 前置：加载 Space Age 存档（如 `m3-sa.zip`）。
- 步骤：
  1. 调 `solve_layout`/`validate_layout`/`build_ghosts`/`give_blueprint_item` → 期望 `E_SURFACE_DISABLED`。
  2. 调 `derive_supply_chain`/`read_blueprint_library`/`read_blueprint_item`/`list_prototypes` → 期望 `ok:true` + 信封 `warnings:[W_SPACE_AGE_ACTIVE]` + `modContext.spaceAge==true`。
- 断言：
  - 写工具 100% 返回 `E_SURFACE_DISABLED`（`retryable:false`）。
  - 读工具 0% 被拒，且 `W_SPACE_AGE_ACTIVE` 文本跨工具逐字一致（mcp-contract §1.9.6）。
- 通过判据：写拒读放，warning 一致。

---

## 5. 验收门槛 / 通过阈值（量化标准）

| 门槛# | 量化标准 | PASS | FAIL |
|---|---|---|---|
| 1 无重叠 | overlap area | == 0（100% 实体无重叠） | > 0 |
| 2 端口连通 | 声明端口对连通率 | == 100% | < 100% |
| 3 供电 | 机器电网覆盖率 | == 100% | 任一机器未入网 |
| 4 配比 | 离线 Σproblem.machines vs machineMix；真机 producedPerSec/consumed vs netRaw | 误差 ≤ 1e-6 | > 1e-6 |
| 5 副产品 sink | voided>0 项 sink 覆盖率；主线速率偏差 | 覆盖=100%，偏差 ≤ 1e-6 | 任一漏覆盖或主线偏差 > 1e-6 |
| 6 蓝图串可逆 | decode 树 vs chain.tree 在 {节点集, machineMix, netRaw, voided} | 集合相等，数值 ≤ 1e-6 | 任一不等 |
| 7 范围门控 | SA 下 4 写工具拒 / 读工具放 | 写 100% 拒，读 0% 拒 | 任一写工具放行或读工具被拒 |
| 8 可回滚 | clear_ghosts | destroyed==placed，remaining==0 | survivors > 0 |
| 9 性能 | solve 分档 / validate ≤1s(≤500) / build ≤2s(≤300) | 全档不超时 | 任一超预算 |

**整体通过阈值**：九条门槛全部 PASS 方视为 M3 验收通过。当前可先行闭合的是**离线层**（门槛 4/5/6/7 的离线一致部分 + 全部 handler 错误码）；**真机层**（门槛 1/2/3 + 4/5/6/7/8/9 的游戏内闭环）在 Factorio 放行前为 BLOCKED，不构成通过。

---

## 6. 依赖与开放问题（影响测试设计，需 team-lead / 相关队友收敛）

| 开放问题 | 出处 | 对测试的影响 |
|---|---|---|
| Q1 顶层几何编排归属（复用 transport vs 新建 composer） | m3-design §5 | 决定 TC-RT-GEO-01/PORT-01 的「端口对」如何枚举与声明 |
| Q2 多产物策略（拒绝给替代路线 vs 主产物拆多线） | m3-design §5 | 影响 `advanced oil` 类 target 是否进 fixture；TC-DEC-* 需据此决定断言形态 |
| Q3 sink 实体选型（infinity chest/burner/销毁器） | m3-design §5 | 直接决定 TC-RT-SINK-01 的探测方式（过滤项/销毁计数） |
| Q4 beacons/modules 是否进 v1 | m3-design §5 | 决定门槛 4「配比达标」以理论裸机值为准（v1 接受偏差，已写入 §5 阈值） |
| Q5 encode 通道（>4KB 走 write_file vs 分块） | m3-design §5 | 影响 TC-RT-BP-01 串获取路径（inline/file/handle） |
| Q6 面积超界（>100×100 允许多子蓝图拼接？） | m3-design §5 | 影响门槛 1/2/3「单蓝图」定义与 TC-RT-GEO-01 区域枚举 |

> 测试矩阵已按 v1 口径（裸机、单子蓝图、sink=infinity chest dump 假设）起草；上述开放问题收敛后，对应用例的「枚举方式 / 探测字段」需回填更新。

---

## 7. BLOCKED 条目清单（待 Factorio 放行后运行）

| 用例 ID | 名称 | 阻断原因 |
|---|---|---|
| TC-RT-GEO-01 | ghost 几何无重叠 | 真机，需启 Factorio |
| TC-RT-PORT-01 | 跨子工厂端口连通 | 真机 |
| TC-RT-PWR-01 | 统一电网覆盖 | 真机 |
| TC-RT-RATIO-01 | 满负荷产出= netRaw | 真机 + 需可运行副本（见实现备注） |
| TC-RT-BP-01 | 蓝图串游戏可读+实体一致 | 真机 |
| TC-RT-SINK-01 | 副产物进 infinity chest | 真机 |
| TC-RT-ROLL-01 | clear_ghosts 回滚 | 真机 |
| TC-SA-02 | SA 闸门真机 | 真机（需 SA 存档） |
| TC-PERF-01 | solve/validate/build 预算 | 真机计时（引擎离线可部分基准，dispatch+ghost 落地仅真机） |

**可离线先行闭合的用例**：TC-DEC-01~04、TC-HDL-01~04、TC-CODEC-01、TC-SA-01（=TC-HDL-03）、TC-PERF-01 的引擎离线基准部分。
