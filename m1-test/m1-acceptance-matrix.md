# M1「读得懂」验收矩阵与判定口径

> 负责人：game-qa-engineer-2（QA） | 任务 #37 | 基线 Factorio 2.1.24 stable
> 工作区：`.`
> 契约依据：主报告 §9 M1 行；`poc0-interop/mcp-contract.md` §1.4 / §1.5 / §3.2 / §3.3 / §3.4 / §3.6 / §3.8
> 红线：**不跑 Factorio 真机**；不改 `pocA/`、`m1-mods/`、`m1-offline/` 下任何实现文件；不改 `m1-test/mock_run.lua`；只在 `m1-test/` 下新增产物。
> 硬要求：**独立 ground truth**，禁止用被测实现自己验自己；如实上报数据缺口，不把「待验证」写成「通过」。
> **复测更新（2026-11-06 02:30）**：lead 已按 `real-export-checklist.md` **路径 A** 从 base 档真机 RCON 导出 20 张并回填，M1「同档同 mod 集」硬约束已满足，`M1 最终验收门` 由 BLOCKED 转 **PASS**。本文保留首跑全部原始数据，新增 §11 复测节；首跑的 BLOCKED 归因为**语料口径错（SA 上下文 × base-only pack），非实现缺陷**，与 PoC-B 假失败修正同口径处理。

---

## 0. 结论速览（先给判定，不粉饰）

| 项 | 结果 |
|---|---|
| 报告文件路径 | `poc0-interop/m1-test/m1-acceptance-matrix.md`（本文）、`poc0-interop/m1-test/real-export-checklist.md` |
| 框架 | `poc0-interop/m1-test/verify_m1.py`（v2，SUT 只 import `m1-offline/runner.py::analyze`） |
| 20 张来源分布（**首跑**） | 20 张全部「真机导出」、0 张离线合成：5 张 PoC-A base + 15 张真机存档 **SA 上下文**叶蓝图。因同档违规，此语料**已被复测语料取代**，原始数据保留见 §3 |
| 20 张来源分布（**复测·现行验收语料**） | **20 张全部「真机导出」且 `modSet=base`**：5 张 PoC-A base（带 hand BOM 金标准）+ 15 张 base 档实例 RCON 导出。清单 `m1-test/real-export-mixed/manifest-20.txt`；`session_hello.modContext` 实证 `spaceAge=false`、`activeMods={base,factorio-llm-mcp}`。逐张标注见 `real-export-mixed/manifest-20.sources.json`（`nativeModSet=base-only` 20/20） |
| 框架自测结果（**首跑**） | `PASS=625 / FAIL=0 / SKIP=74`，`exit 0`，差异条数 0；5 张自测 `PASS=196 / FAIL=0 / SKIP=21`（A1 门如实记 BLOCKED） |
| 框架自测结果（**复测·QA 亲自复跑**） | `PASS=652 / FAIL=0 / SKIP=48`，`total=700`，`exit 0`，**DIFF 明细组数=0**；`[MODSET] 同档违规=False`；`[PASS] M1 最终验收门（同档同 mod 集）`。原始 stdout `m1-test/out/verify_m1_stdout_retest.txt`（874 行），可复现命令见 §11.2 |
| 故障注入自测 | 故意篡改 SUT 输出 → 打印 10 行逐条 DIFF、`exit 1`，证明「误差非 0 时逐条打印差异」不是空话 |
| **M1 最终验收结论** | **M1 主判据通过**：A1（20 张同档蓝图材料清单误差 0）/ A2 / A3 / A4 / A5 全部 `FAIL=0`，`M1 最终验收门（同档同 mod 集）` = **PASS**。**剩余 3 项真机/bridge 依赖门仍 BLOCKED**（A6 modContext 真机一致性、存档原生 SA pack、`E_*` 结构化错误码），不得写成通过，见 §10 与 Task #44 |
| 仍缺什么 | ① R-35 in-game 静默剥离对照实验 + `script.active_mods` 与 `modContext` 一致性；② 存档原生 SA mod 集下重生成 pack（base 207 vs SA 662）；③ MCP/bridge 层 `E_DECODE_FAILED` / `E_UNRESOLVED` 错误信封与 `strict:true`。**「从 base 档真机导出 20 张」已由 lead 完成，不再是缺口** |

---

## 1. 测试范围与验收标准

### 1.1 M1 三条判据（主报告 §9 原文）

> **20 张蓝图材料清单与 `prototypes.recipe` 实读严格相等（误差 0）**；`net_vs_capacity` 正确扣除已有产能；`unresolved` 正确上报。

拆成 6 条可执行判据（A1–A6）+ 错误路径，均来自契约：

| 判据 | 契约出处 | 判据内容 |
|---|---|---|
| **A1** | §9、§3.6 | 20 张蓝图 BOM 与 `prototypes.recipe` 实读**严格相等，误差 0**；`gross/ net / netVsStock / netVsCapacity / role / closedLoop / balanced` 全字段 |
| **A2** | §3.6 | `netVsCapacity = max(0, net − capacity)` 正确扣除已有产能；一期 `capacity` 恒空时 `netVsCapacity == net`（接口保留） |
| **A3** | §3.6 | `unresolved` 显式上报：未知配方 / `parameter-*` 参数化 / 炉子无 recipe（`unattributedMachines` + warning）；**禁止静默返回 0** |
| **A4** | §3.6 DR-2b | 闭环中间产物 `net=0` **不进 `requirements`**（★ 不开子工厂），作为 PoC-A 已验证行为的回归断言 |
| **A5** | §1.4 | `unit:"per_craft"`；不得与 `per_sec` 混在同一容器（`compute_rates` 才是 per_sec） |
| **A6** | §1.5 / §1.9.6 / R-35 | `modContext` 与存档原生 mod 集一致；base-only 读 SA 蓝图会静默丢实体/recipe，读取必须全保真 |
| **错误路径** | §3.4 / §3.6 | 坏串/截断/版本字节≠0 → `E_DECODE_FAILED`；`strict:true` 且 unresolved 非空 → `E_UNKNOWN_RECIPE`/`E_UNRESOLVED` |

### 1.2 测试范围

- **被测对象（SUT）**：`m1-offline/runner.py::analyze(bp_string, pack_path, mod_context, stock, capacity) -> dict`，由 contract-finalizer 提供。内部链路 `runner.py → cli.lua → requirement_contract.lua → pocA/requirement.lua`。
- **被测范围**：契约 §3.6 camelCase 需求表的**离线计算正确性**（解析链 + 配方实读 + 公式 + 字段）。
- **不在范围**：RCON 往返、文件通道传输、mod 侧 `read_blueprint_library` / `read_blueprint_item` 路由、in-game `cost_to_build`、`compute_rates`（per_sec）、M2 布局与 ghost 落地。这些由 M0 门 / 其他验收线负责，本文只标注依赖。

### 1.3 环境与真值资产（只读）

| 资产 | 路径 | 说明 |
|---|---|---|
| 配方真值 pack | `factorio-data/script-output/poc0/live-pack.json` | 游戏内 `prototypes.recipe` 实读导出；**207 配方 / 6 machines / 3 furnaces**；`sha256=04f0cb9d2f51f00c…`；生成时 `mods/mod-list.json` 为 **base-only**（4 个 DLC 全 `enabled:false`） |
| 5 张 PoC-A 真机蓝图串 | `factorio-data/script-output/poca/*.txt` | circuits / fluid-plastic / product-also-intermediate / three-ingredients / smelt-circuits。`report.txt` / `summary.txt` 是报告不是蓝图串，**已排除** |
| 真机存档库侧导出 | `pocB/save-test/script-output/prd-b-record-player_*.txt` | 454 records / 360 叶蓝图 / 51 书 / 43 planner；`LuaRecord:export_record()` 实调；证据 `prd-b-v3-results.json` |
| 独立解码参考 | `pocA/crosscheck.py` | Python stdlib `0+base64(zlib(JSON))` 链；⚠️ `helpers.decode_string` 对蓝图串返回 nil，禁用 |
| Python | 3.13 | 仅标准库 |
| 离线 Lua | `tools/lua524/lua52.exe` | runner.py 内部调用 |

---

## 2. 判定口径：独立 ground truth（禁止自己验自己）

### 2.1 两条彼此独立、且都不经过 SUT 的期望值路径

| 路径 | 实现 | 期望值来源 | 与 SUT 的关系 |
|---|---|---|---|
| **(a) 流式重算** `gt_analyze()` | `verify_m1.py` 内 Python stdlib：`gt_decode()` 走 `0+base64+zlib+JSON` → 逐实体累加 `consumed/produced` → 按契约 §3.6 公式重算 | 只用 `live-pack.json` 的 `recipes[].ingredients/results`（游戏内 `prototypes.recipe` 实读） | 完全不调用 Lua、不调用 `runner.analyze`、不读适配层输出 |
| **(b) 手算金标准** `golden-bom.json` | `m1-test/make_golden_bom.py` 用 `collections.Counter` 从 recipe 多重集出发**走完全不同的聚合方式**算出 5 张 PoC-A 蓝图 BOM 常量并落盘 | 同上 pack；另含 `pack_sha256` 与每张蓝图 `sha256` 防篡改 | 同上；且是**常量文件**，运行时不再计算 |

**明确禁止**：`pocA/requirement.lua` 的聚合逻辑、`m1-offline/requirement_contract.lua` 的输出、`runner.analyze` 的输出，都**不得**用来产生期望值。SUT 永远只是「被比较方」。

> (a) 与 (b) 的实现不同（逐实体流式 vs. Counter 多重集求和），且二者互不调用；若其中一条意外复刻了 SUT 的 bug，另一条仍会把差异暴露出来。另设 `RECIPE_ANCHORS` 5 条手工锚点（copper-cable / electronic-circuit / iron-gear-wheel / inserter / plastic-bar）证明 pack 是真实配方数据而非桩，并检查 `categories` 复数（R-31）。

### 2.2 「误差 0」的严格定义

- 数值字段：`gt == sut` **完全相等**（`eq_num` 先判 `a == b`，否则计算 `abs(float(a)-float(b))` 并打印差值）；不接受容差、不接受四舍五入。
- 集合字段：`machinesByRecipe` / `unattributedMachines` 逐键比较，多出/缺失都算差异。
- 列表字段：`requirements` / `outputs` / `closedLoopItems` 按 `item` 键对齐后逐字段比较。
- 旗标字段：`role` / `closedLoop` / `balanced` 严格相等。
- 额外一致性：`A1.8 item-provenance`（SUT 出现的每个 item 名必须能溯源到 pack 配方）、`A1.9 warnings-passthrough`（unknown-recipe 行已被结构化，不得残留自由文本）、`A1.10 phase/source` 字段存在性。
- **误差 ≠ 0 时逐条打印**：`Report.compare()` 把每一条差异单独打一行 `DIFF  …`，并写进 `out/verify_m1_results.json` 的 `diffs` 数组；不是只报一个 FAIL。实测故障注入输出见 §8.3。

### 2.3 SUT 只走统一入口（分工界定）

```python
# verify_m1.py 默认行为，无 Lua 胶水
sys.path.insert(0, str(ROOT / "m1-offline"))
from runner import analyze                       # 可注入：--analyzer module:function
sut = analyze(bp_string, pack_path=..., mod_context=..., stock=..., capacity=...)
```

- 不改 `m1-offline/` 下任何文件；不重复实现 `cli.lua` / 适配层。
- `--sut-mode dir`：从 `--sut-dir/<case>.json` 灌入真机 / bridge 预导出 JSON（真机联调入口）。
- **框架内不含任何自写 Lua 胶水**：早期 `sut_dump.lua` fallback 已移除，`--sut-mode` 只保留 `runner` / `dir`。
- `mock_run.lua` 语义未改动；`list_prototypes` 验证由独立文件 `verify_list_prototypes.lua` 负责（不在本框架内）。

### 2.4 20 张来源标注规则（硬过滤）

- `manifest-20.sources.json` 逐张标 `origin ∈ {真机导出, 离线合成}`、`nativeModSet`、`bucket`、`entities`、`recipeCoverage`、`role`。
- `verify_m1.py` 的 `classify_origin()` 按 `origin` 硬计数：**离线合成蓝图不计入 `--expect-count 20`**。
- 合成 fixture 只出现在 `[NEGATIVE-SYN]` / `[ERROR-PATH]` 段，日志逐条打印「来源=离线合成」，**绝不冒充真实蓝图**。
- 真机 SA 负向蓝图（5 张）另放 `manifest-real-negative.txt`，只验 A3，不计入 A1 的 20 张。

---

## 3. 20 行用例矩阵（首跑语料 · 逐张来源标注 / 期望 BOM 来源 / 判定口径）

> ⚠️ **本节是【首跑】语料矩阵，保留作为原始证据，但已不是现行验收语料**：BP-06..20 的 15 张为 SA 上下文真机导出，与 base-only pack 不同档，按 M1 硬约束只能证明机制、不能作为最终验收样本。**现行验收语料（20 张全部 `modSet=base`）见 §11.3 的复测矩阵**。
> 「来源」列只有两种合法值；本表 **20 行全部为「真机导出」**（0 张离线合成）。
> 期望 BOM 来源：BP-01..05 = 双真值（golden 手算常量 + `gt_analyze()` 独立重算）；BP-06..20 = `gt_analyze()` 从 `live-pack.json` 的 `prototypes.recipe` 独立重算。

| # | 用例 ID | 蓝图文件（相对 poc0-interop） | 来源 | 原生档 | 规模档 | 实体数 | 期望 BOM 来源 | 主要断言 | 优先级 | 风险点 |
|---|---|---|---|---|---|---|---|---|---|---|
| 1 | BP-01 | `factorio-data/script-output/poca/circuits.txt` | 真机导出 | base-only | 100-500 | 114 | golden + 重算 | A1/A2/A4/A5：copper-cable 闭环 cons=9 prod=6 | P0 | 闭环项 `net≠0`，`closedLoop` 旗标易误判（框架已修） |
| 2 | BP-02 | `…/poca/fluid-plastic.txt` | 真机导出 | base-only | 10-100 | 50 | golden + 重算 | A1：流体配方 petroleum-gas | P0 | `phase` 一律 `"item"`，fluid 真值 M2 才补 |
| 3 | BP-03 | `…/poca/product-also-intermediate.txt` | 真机导出 | base-only | 100-500 | 176 | golden + 重算 | A1/A4：产物同时是中间产物 | P0 | 闭环回归 |
| 4 | BP-04 | `…/poca/three-ingredients.txt` | 真机导出 | base-only | 100-500 | 205 | golden + 重算 | A1/A4：3 条 closedLoopItems | P0 | 多配方聚合顺序（已按 item 排序比对） |
| 5 | BP-05 | `…/poca/smelt-circuits.txt` | 真机导出 | base-only | 100-500 | 262 | golden + 重算 | A3：10 座 stone-furnace 无 recipe | P0 | 炉子熔炼层 M2 才补；必须 `unattributedMachines` + warning，禁止静默 |
| 6 | BP-06 | `…/prd-b-record-player_1_22_5.txt` | 真机导出 | SA | 1-10 | 3 | 重算 | A1 极小图 / loader 三档 | P1 | SA 上下文 × base pack（同档风险） |
| 7 | BP-07 | `…/prd-b-record-player_1_33_14.txt` | 真机导出 | SA | 1-10 | 6 | 重算 | A1 电池装备双配方 | P1 | 同上 |
| 8 | BP-08 | `…/prd-b-record-player_1_33_21.txt` | 真机导出 | SA | 1-10 | 6 | 重算 | A1 护盾装备双配方 | P1 | 同上 |
| 9 | BP-09 | `…/prd-b-record-player_1_12_4.txt` | 真机导出 | SA | 1-10 | 9 | 重算 | A4 copper-cable 闭环 | P1 | 含 `electromagnetic-plant`（SA 机器） |
| 10 | BP-10 | `…/prd-b-record-player_1_24_1.txt` | 真机导出 | SA | 10-100 | 15 | 重算 | A1 单配方 | P1 | 含 `foundry`（SA 机器） |
| 11 | BP-11 | `…/prd-b-record-player_1_6_1.txt` | 真机导出 | SA | 10-100 | 21 | 重算 | A1 红瓶+齿轮 | P1 | 同上 |
| 12 | BP-12 | `…/prd-b-record-player_1_12_5.txt` | 真机导出 | SA | 10-100 | 27 | 重算 | A1 6 种模块配方 | P1 | 多 items 全字段比对 |
| 13 | BP-13 | `…/prd-b-record-player_1_12_9.txt` | 真机导出 | SA | 10-100 | 61 | 重算 | A1 12 种配方 | P1 | 同上 |
| 14 | BP-14 | `…/prd-b-record-player_1_12_10.txt` | 真机导出 | SA | 100-500 | 118 | 重算 | A1 rocket-fuel / solid-fuel | P1 | 流体配方 |
| 15 | BP-15 | `…/prd-b-record-player_1_6_24_1.txt` | 真机导出 | SA | 100-500 | 151 | 重算 | A1 7 配方混合产线 | P1 | 同上 |
| 16 | BP-16 | `…/prd-b-record-player_1_6_7_1.txt` | 真机导出 | SA | 100-500 | 368 | 重算 | A1 `uranium-processing` probability 字段 | P0 | `expected_amount` 的 probability 分支，易被漏乘 |
| 17 | BP-17 | `…/prd-b-record-player_1_6_13_3.txt` | 真机导出 | SA | 100-500 | 490 | 重算 | A4 processing-unit 深层中间产物 | P1 | 含 `stack-inserter` |
| 18 | BP-18 | `…/prd-b-record-player_1_6_24_4.txt` | 真机导出 | SA | 500+ | 513 | 重算 | A1 500+ 边界 / 15 配方 | P1 | 契约 §3.6 `>500 实体 ≤10s` 预算 |
| 19 | BP-19 | `…/prd-b-record-player_1_6_17.txt` | 真机导出 | SA | 500+ | 2727 | 重算 | A1 大图 | P1 | 同上 |
| 20 | BP-20 | `…/prd-b-record-player_1_6_2.txt` | 真机导出 | SA | 500+ | 6061 | 重算 | A1 超大图 / 73 配方 / 81 items | P0 | 实测 runner 单次 0.74s，仍在预算内 |

**规模档分布**：`1-10=4 / 10-100=5 / 100-500=8 / 500+=3`（与 `verify_m1_results.json` 一致）。
**来源分布**：真机导出 20 / 离线合成 0 / 未标注 0。
**抽样准则**：BP-06..20 从库侧 360 张叶蓝图中筛出「配方全部落在 base pack 207 条内」的 51 张 clean 叶，再按规模档分层抽取，保证 A1 的 `prototypes.recipe` 实读口径**在该 pack 下完整**；含 SA 专有配方的 123 张叶不进 A1，只进 A3 负向。

---

## 4. 判据 → 断言矩阵（含错误路径）

| 判据 | 用例 | 输入 | 期望 | 断言方式（verify_m1.py） | 优先级 | 风险点 | 当前状态 |
|---|---|---|---|---|---|---|---|
| A1.0 配方真值锚点 | GLOBAL + 每用例 | `live-pack.json` | 5 条手算锚点 in/out 全等；`categories` 复数 | `RECIPE_ANCHORS` 逐条比对 | P0 | R-31 `.category` 硬错误 | **PASS** |
| A1.1–A1.7 BOM 严格相等 | 20 张 | bp 串 + pack | 全字段误差 0 | `cmp_flat` / `cmp_map` / `cmp_list_of_maps` | P0 | 见 §2.2 | **PASS（机制）** |
| B0 手算金标准 | BP-01..05 | `golden-bom.json` | 全字段误差 0 | `assert_golden()`，先校 `pack_sha256` + 蓝图 `sha256` | P0 | pack/蓝图漂移会使金标准失效 → SKIP | **PASS 5/5** |
| A1.8–A1.10 | 20 张 | SUT 输出 | item 可溯源 / passthrough warnings / phase+source 存在 | `item-provenance` / `warnings-passthrough` / `phase/source-shape` | P1 | `phase` 恒 item、`source` 恒 computed（已知局限） | **PASS** |
| A2.1 capacity 恒空 | 20 张 | 不传 capacity | `netVsCapacity == net` | 逐 item 比对 | P0 | 一期接口保留行为 | **PASS** |
| A2.2 / A2.3 非空扣除 | 20 张 × 2 变体 | `capacity`/`stock` 由 GT 的 requirements 派生注入 | `max(0, net − capacity/stock)` 逐字段误差 0 | runner 变体调用 + `cmp_map` | P0 | 变体值由独立 GT 生成，不取自 SUT | **PASS** |
| A3.1–A3.4 unresolved | 20 张 + 5 张真机 SA 负向 + 3 张合成 | 未知配方 / `parameter-0` / 炉子 | 种类一致、machines 计数精确、placeholder=true、禁止静默 0 | `assert_a3()` | P0 | `parameter-*` 走 `parameterised` 也是合法上报（框架已修） | **PASS** |
| A3.5 / A3.6 炉子无 recipe | BP-05 + `np-furnace-no-recipe` | 10 座 stone-furnace | `unattributedMachines` + ≥1 warning | `assert_a3()` | P0 | 熔炼层 M2 才补 | **PASS** |
| A4 闭环 net=0 | 20 张 | GT items | `net=0` 的闭环项不出现在 requirements；`closedLoop` 旗标与 closedLoopItems 完整 | `assert_a4()` | P0 | ★ 不开子工厂 | **PASS** |
| A5 unit 口径 | 20 张 | SUT 容器 | `unit=="per_craft"`；无 `perSec/per_sec` 字段 | `assert_a5()` + 递归 `has_per_sec_leak()` | P0 | `compute_rates` 才是 per_sec | **PASS** |
| A6.1/2/3/5 modContext | 20 张 + GLOBAL 探针 | 注入自定义 modContext | 字段存在、四要素齐全、注入原样回显 | `assert_a6()` + `GLOBAL_modcontext_probe` | P1 | 适配层缺省填纯 base（调用方注入） | **PASS（离线部分）** |
| A6.3/4 真机一致性 | 需真机 | `script.active_mods` | 与存档原生 mod 集一致；base-only 遇 SA 配方显式 unresolved | 反向锚点 `R-35-anchor` | P0 | R-35 in-game 静默剥离实体 | **BLOCKED** |
| E1 坏串 | `err-version-byte` / `err-truncated` / `err-not-base64` / `err-empty` | 4 类坏串 | 独立 GT 解码链拒绝；SUT 显式拒绝（`E_DECODE_FAILED`） | `E1.1 gt-rejects` / `E1.2 sut-rejects` | P0 | 结构化错误码在 bridge 层 | **PASS（拒绝行为）/ BLOCKED（错误码）** |
| E1.3 / E2 strict 错误码 | 需 bridge | `strict:true` + unresolved | `E_UNKNOWN_RECIPE` / `E_UNRESOLVED` 信封 | 默认 SKIP，`--strict-tests` 亦只 SKIP | P1 | 离线适配层只回 `(nil, err)` | **BLOCKED** |

---

## 5. 20 张蓝图数据获取路径（真机 RCON 导出步骤清单）

> **完整可复制清单见 `poc0-interop/m1-test/real-export-checklist.md`**（含 Python 代码、工具名、ref、文件通道路径、验收回灌命令）。本节只给要点与判定。

### 5.1 已落盘的 20 张（**首跑语料**，保留原始证据）

> ⚠️ 这 20 张含 15 张 SA 上下文蓝图，因同档违规**已被 §11 的 base 档语料取代**。以下为原始证据链，不作现行验收依据。

- `manifest-20.txt`：20 行路径，5 张 `factorio-data/script-output/poca/*.txt` + 15 张 `pocB/save-test/script-output/prd-b-record-player_*.txt`。
- `manifest-20.sources.json`：逐张 `origin/nativeModSet/bucket/entities/recipeCoverage/role`。
- 证据链：Task #18 的 `save-probe/control.lua` v3 在 Factorio 2.1.24 实机载入 `简单2.zip`（= `factorio-data/saves/pocasave-real.zip` 的隔离副本，见 `out/save-verify-evidence.md` §1），调 `LuaRecord:export_record()` 得到的 454 records；`prd-b-v3-results.json` 记录 `count=1` 根书、`contents_size=42`、导出串长度 2,566,425。
- **现行语料**：`real-export-mixed/manifest-20.txt` + `.sources.json`（20/20 `modSet=base`），逐张明细见 §11.3。

### 5.2 若 lead 要求「从 M1 目标实例重新导出 20 张」，执行清单（摘要）

> ✅ **本节步骤已由 lead 实际执行**（路径 A，2026-11-06），产物与复测结果见 §11 / `real-export-checklist.md` 「执行状态回执」。以下保留为可复现清单。

1. 启动带 `factorio-llm-mcp_0.1.0` 的隔离实例，加载 `pocasave-real.zip`，开 RCON（`--rcon-port/--rcon-password`），`write-data` 指向 `…/poc0-interop/factorio-data`。
2. `session_hello` → 记录顶层 `modContext`（**必须 base 档**：`spaceAge:false`，DLC 全关），这是 R-35 同档判定的依据。
3. `read_blueprint_library{include:{library:true,inventory:true,cursor:true}, recordTypes:[blueprint,blueprint-book,upgrade-planner,deconstruction-planner], expandBooks:true, maxDepth:8, includeContent:true}` → 拿 `records[].id` 与 `payloadRef`。
4. 大 payload（>4KB）走文件通道：`payloadRef.kind=="file"` → 读 `<write-data>/script-output/<path>`，文件名规则 `fllm_<id 中非单词字符替换为 _>.bp`（如 `lib:0:2:7` → `fllm_lib_0_2_7.bp`）；≤4KB 走 `payloadRef.value` 内联。也可用 `read_blueprint_item{ref:{kind:"library-id",id},includeContent:true}` 逐条取，书会返回 `leaves[].payloadRef`。
5. 只取 `type=="blueprint"` 的**叶**记录（书/planner 不作为单张蓝图计数），按 `1-10/10-100/100-500/500+` 分层各取若干，凑满 20 张。
6. 每张用独立链 `0+base64(zlib(JSON))` 解码验证（禁用 `helpers.decode_string`），写到 `m1-test/real-export/*.txt`，并写 `manifest-real-20.txt` + `manifest-real-20.sources.json`（`origin:"真机导出"`、`nativeModSet` 取自 `session_hello.modContext`）。
7. 回灌：`python m1-test/verify_m1.py --manifest m1-test/real-export/manifest-real-20.txt --sources … --expected-modcontext '<session_hello 的 modContext JSON>' --expect-count 20 2>&1 | tee m1-test/out/verify_m1_stdout_real.txt`。

### 5.3 「离线即可覆盖 20 张」的结论与边界

**结论：离线可以覆盖 20 张真实蓝图（非合成），但只覆盖「机制维度」，不能替代 M1 最终验收。**

- ✅ 已覆盖：解析链 `0+base64+zlib+JSON`、BOM 公式与全字段、`netVsCapacity/netVsStock` 扣除、`unresolved` 三类上报、闭环排除、`unit` 口径、规模 1→6061 实体、probability 分支、手算金标准双真值。
- ❌ 当时不能覆盖（**首跑**）：① RCON 往返与文件通道 `bytes/sha256` 回填；② `script.active_mods` 与 `modContext` 一致性（R-35 in-game 静默剥离）；③ **同档同 mod 集**（15 张 SA 上下文导出 × base-only pack）；④ MCP/bridge 层结构化 `E_*` 错误码；⑤ `cost_to_build` / `per_sec` / M2 熔炼层。
- 🔄 **③ 已由 lead 执行路径 A 收口**：base 档真机 RCON 导出 20 张（`session_hello.modContext.spaceAge=false`）落盘后，`[MODSET] 同档违规=False`、`M1 最终验收门` 转 PASS。①②④⑤ 仍为缺口（①②④ 属 Task #44，⑤ 属 M2）。详见 §11。

---

## 6. 质量项检查

| 质量项 | 检查方式 | 实测 |
|---|---|---|
| 性能 | 6061 实体超大图单次 `runner.analyze` 计时；契约 §3.6 `>500 实体 ≤10s` | 0.74s（单张），20 张 × 3 变体整轮 < 2 分钟，远在预算内 |
| 存档安全 | 全程只读工作区副本；未触碰 `%APPDATA%/Factorio` 下真实 saves/mods；未改游戏安装目录 | 通过；所有真机蓝图串均为既有 `script-output` 产物 |
| 兼容性 / 环境 | 从 `poc0-interop` 根调用；`runner.py` 自行从 `__file__` 推 `REPO_ROOT`，cwd 无关 | 通过；`runner` / `dir` 双模式 + `--analyzer` 可注入 |
| 数据一致性 | pack `sha256` 与 `golden-bom.json` 内记录比对；每张蓝图 `sha256` 比对 | 通过（`04f0cb9d2f51f00c…` 一致，5/5 金标准生效） |
| 隔离性 | 合成 fixture 与真机蓝图分目录、分 manifest；`origin` 硬过滤 | 通过（20 张中合成=0） |

---

## 7. 现在能验 / 必须等真机 / 已知局限

### 7.1 现在（离线）就能验且已验
A1 全字段严格相等（20 张，误差 0）、B0 手算金标准（5 张）、A2 三类扣除、A3 三类 unresolved + 真机 SA 负向 + 合成负向、A4 闭环排除、A5 unit 口径、A6 字段存在/形状/注入回环、E1 坏串被显式拒绝、SUT 输出可溯源性与 R-33 空数组规范化。

### 7.2 必须等真机数据
1. ~~**同档 20 张**（base 档真机导出）~~ → ✅ **已完成**（lead 执行路径 A，20/20 `modSet=base`，见 §11）。**存档原生 SA pack**（`live_pack` 在 SA mod 集下重跑，base 217 / SA 662 配方差异见 `out/proto-base.out` / `out/proto-sa.out`）仍缺，但按硬约束「材料清单误差 0 只在 `modSet=base` 上判定」，本轮 base 验收不依赖它。
2. `modContext` 与 `script.active_mods` 一致；R-35 对照实验（同槽位 SA 档 15558 实体 vs base-only 6536 实体）。**仍缺**。
3. MCP/bridge 层 `E_DECODE_FAILED` / `E_UNKNOWN_RECIPE` / `E_UNRESOLVED` 结构化错误信封与 `strict:true`。**仍缺**。
4. ~~`read_blueprint_library` / `read_blueprint_item` 的 `payloadRef` 文件通道端到端~~ → ✅ **20 张真机导出已实跑**（`real_export_stdout.txt` / `_v2.txt`：inline + file 两种 `payloadRef.kind` 均出现）。

> 上述仍缺的 2/3 与 SA pack 共 3 项，归 Task #44「M1 剩余三项真机/bridge 依赖门」，**不得冒充已通过**。

### 7.3 已知局限（不掩饰）
- **furnace 熔炼层 M2 才补**：蓝图从不在实体上带炉子 recipe，10 座 stone-furnace 只能进 `unattributedMachines` + warning，BOM 里「要 plate 不要 ore」。
- **pack 为 base-only 207 配方**：无 `casting-iron` / `quantum-processor` 等 SA 配方；123/360 张真机叶含 SA 未知配方，这批只能验 A3 上报，不能验 A1 完整 BOM。
- **`phase` 一律 `"item"`、`source` 一律 `"computed"`**（`m1-offline/MAPPING.md` 已声明）：fluid/item 真值、ingame `game:cost_to_build` 未纳入。
- **适配层 `modContext` 由调用方注入**，缺省填纯 base `2.1.24/false/false/save-native`；离线无法核对真实 mod 集。
- **strict 错误码属 bridge 层**：离线 `cli.lua` 只回 `(nil, err)` 并 `os.exit(1)`，本框架把它记为「显式拒绝 PASS」+「错误码 BLOCKED」，不冒充 `E_*` 已验。
- **`declared_ports` 不对外暴露**（适配层内部保留），本框架不对其断言。
- ~~**20 张中 15 张原生档为 SA**~~（**首跑语料局限，已收口**）：首跑虽配方全在 base pack 内使 A1 公式一致性成立，但按 M1 硬约束「材料清单误差 0 只在 base 档判定」，那 15 张只能证明机制。复测已换成 20/20 `modSet=base` 的真机语料，此局限不再适用于现行验收样本（见 §11）。

---

## 8. 实测证据（可复现命令 + 原始输出）

### 8.1 正式 20 张跑（**首跑语料**，保留原始证据）

> ⚠️ 本节输出对应 §3 的首跑语料（5 base + 15 SA）。其 `M1 最终验收门 = BLOCKED` 是**语料口径错**，不是实现缺陷。**现行结论见 §8.5 复测**。

```bash
cd .
mkdir -p m1-test/out
python m1-test/verify_m1.py \
  --manifest m1-test/manifest-20.txt \
  --sources m1-test/manifest-20.sources.json \
  --pack factorio-data/script-output/poc0/live-pack.json \
  --expect-count 20 \
  --negative-manifest m1-test/manifest-real-negative.txt \
  2>&1 | tee m1-test/out/verify_m1_stdout.txt
```

原始输出：`m1-test/out/verify_m1_stdout.txt`（899 行）、机器可读 `m1-test/out/verify_m1_results.json`、逐用例 SUT 原始 JSON `m1-test/out/raw/*.json`。

```
  PASS=625  FAIL=0  SKIP=74  total=699
  DIFF 明细组数=0  差异总行数=0
  VERIFY_EXIT=0
```

最终门禁（**首跑原文摘录**）：
```
[PASS] golden BOM 可用 / 20 张来源标注完整性 / A1 pack 配方覆盖
[PASS] A1 20 张蓝图误差 0（机制验证）: 20 张全部严格相等（误差 0）
[PASS] golden BOM 手算锚点: 5 组手算常量与 SUT 逐字段严格相等（误差 0）
[PASS] A2 / A3 / A4 / A5
[BLOCKED] A6 modContext 真机一致性
[BLOCKED] pack 与存档原生 mod 集一致 (R-35)
[BLOCKED] 错误码 E_DECODE_FAILED / E_UNRESOLVED
[BLOCKED] M1 最终验收门（同档同 mod 集）: pack 为 base-only，但 15/20 张蓝图是 SA 上下文真机导出…
```
> 这一行 BLOCKED 是首跑语料（15 张 SA）触发的 `modset_mismatch=True` 分支（`verify_m1.py:1231`）。复测换成 base 语料后走 `verify_m1.py:1237` 的 PASS 分支，判定逻辑未改、只是输入语料变了。

### 8.2 5 张自测跑（数据缺口如实呈现）

```bash
python m1-test/verify_m1.py --manifest m1-test/manifest-5.txt \
  --sources m1-test/manifest-20.sources.json --expect-count 20 \
  --out-dir m1-test/out/smoke5 2>&1 | tee m1-test/out/verify_m1_stdout_5.txt
```
```
PASS=196  FAIL=0  SKIP=21  total=217   exit 0
[BLOCKED] A1 20 张蓝图误差 0: 数据缺口：真机导出 5 张 / 判据要求 20 张；机制已在 5 张上验证，但 M1 门未满足，不得记为通过
```

### 8.3 故障注入：证明「误差非 0 时逐条打印差异」

把 `out/raw/circuits.json` 篡改 4 类差异（entityCount 113、iron-plate.gross 999、多出 bogus-item、缺失 copper-plate 行），用 `--sut-mode dir` 灌入：
```
python m1-test/verify_m1.py --manifest m1-test/out/diff_demo_manifest.txt \
  --sut-mode dir --sut-dir m1-test/out/diff_demo \
  --expect-count 1 --no-capacity-variants --out-dir m1-test/out/diff_demo_out \
  2>&1 | tee m1-test/out/verify_m1_diff_demo.txt
```
原始输出 `m1-test/out/verify_m1_diff_demo.txt`，`exit=1`，10 行逐条 DIFF，例如：
```
  [FAIL ] circuits  B0 golden-BOM-strict  golden BOM 5 处（逐条见下）
        DIFF  meta.entityCount: golden=114 sut=113 diff=1.0
        DIFF  items.bogus-item: SUT 多出
        DIFF  items.iron-plate.gross: golden=3 sut=999 diff=996.0
        DIFF  items.iron-plate.netVsCapacity: golden=3 sut=7 diff=4.0
        DIFF  requirements.copper-plate: SUT 缺失
```

### 8.4 基线（只读复现，未修改）
```
tools/lua524/lua52.exe pocA/check.lua   ->  == check summary: 87 pass, 0 fail ==
python pocA/crosscheck.py factorio-data/script-output/poca/*.txt  -> 5 张 version_byte=0 解码成功
```
> 数字口径说明：`87 pass` 是 `pocA/check.lua` 的独立基线断言，**不是** `m1-offline/MAPPING.md` 的 `verify_runner.py` 自测数。后者本轮由 contract-finalizer 从 `281 pass` 更正为 **`286 pass, 0 fail`**（`MAPPING.md` 第 122 行已核实）；本矩阵从未引用该数字，故无偏差需同步。

### 8.5 复测（**现行验收依据** · QA 亲自复跑，非引用历史文件）

lead 完成 base 档真机导出后，QA 用同一份 `verify_m1.py` 从零复跑，原始 stdout 落盘 `m1-test/out/verify_m1_stdout_retest.txt`（874 行，与 lead 的 `verify_m1_stdout_mixed2.txt` 行数/判定一致）：

```bash
cd .
python m1-test/verify_m1.py \
  --manifest m1-test/real-export-mixed/manifest-20.txt \
  --sources m1-test/real-export-mixed/manifest-20.sources.json \
  --expected-modcontext "$(cat m1-test/real-export-v2/session-modcontext.json)" \
  --expect-count 20 \
  --negative-manifest m1-test/manifest-real-negative.txt \
  2>&1 | tee m1-test/out/verify_m1_stdout_retest.txt
```

```
  PASS=652  FAIL=0  SKIP=48  total=700
  DIFF 明细组数=0  差异总行数=0
  PIPE_EXIT=0

=== FINAL GATE VERDICT ===
  [MODSET] pack=base-only:True  语料原生档分布={'base-only': 20}  SA 上下文蓝图=0  同档违规=False
  [PASS] 20 张来源标注完整性: 真机导出 20 张 / 离线合成 0 张（合成不计入）
  [PASS] A1 pack 配方覆盖: 20 张已解码蓝图的配方全部落在 pack 的 207 条内
  [PASS] A1 20 张蓝图误差 0（机制验证）: 20 张全部严格相等（误差 0）
  [PASS] golden BOM 手算锚点 / A2 / A3 / A4 / A5
  [BLOCKED] A6 modContext 真机一致性
  [BLOCKED] pack 与存档原生 mod 集一致 (R-35)
  [BLOCKED] 错误码 E_DECODE_FAILED / E_UNRESOLVED
  [PASS] M1 最终验收门（同档同 mod 集）: 语料原生档={'base-only': 20} 与 pack 档位一致
```

> 唯一含 `DIFF ` 字样的行是第 802 行的汇总 `DIFF 明细组数=0  差异总行数=0`，**无任何实际差异行**。机器可读结果 `m1-test/out/verify_m1_results.json` 的 `modset` 段：`pack_base_only=true, native_sets={"base-only":20}, sa_sourced=0, same_modset_violation=false`。

---

## 9. 缺陷清单

| 编号 | 级别 | 现象 / 复现步骤 | 归因建议 | 状态 |
|---|---|---|---|---|
| M1-QA-01 | **高（验收口径）** | `live-pack.json` 为 base-only 207 配方；**首跑** 15/20 张验收蓝图为 SA 上下文真机导出，含 `electromagnetic-plant`/`foundry`/`stack-inserter`/`turbo-loader`。按 M1 硬约束「误差 0 只在 base 档判定」，那 20 张只能证明机制 | **数据侧 / lead**：从 base 档真机导出 20 张（路径 A），或让 `live_pack` 在存档原生 SA mod 集下重生成 pack（路径 B），再重跑本框架 | **已修（复测收口）**：lead 执行路径 A，20/20 `modSet=base`，`M1 最终验收门` 转 PASS；见 §11。路径 B（原生 SA pack）另归 Task #44 |
| M1-QA-02 | 中（产品） | 契约 §3.6 的 `E_DECODE_FAILED` / `E_UNKNOWN_RECIPE` / `E_UNRESOLVED` 结构化错误信封在离线适配层不存在，`cli.lua` 只 `(nil,err)` + `exit 1` | **bridge/MCP 层**：不属于被测实现 `runner.analyze` 的职责；真机联调用 `--sut-dir` 灌入 bridge JSON 后本框架可自动验 | **BLOCKED（真机缺口）** |
| M1-QA-03 | 中（产品已知局限） | `phase` 一律 `"item"`、`source` 一律 `"computed"`；炉子无 recipe 只能 `unattributedMachines` + warning | **适配层 / M2**：`m1-offline/MAPPING.md` 已声明；熔炼层与 fluid 真值 M2 补 | **接受（已知局限，非缺陷）** |
| M1-QA-04 | 低（框架自身，已修） | 框架 v1 `cmp_map()` 把扁平 map 当嵌套字典遍历导致 `TypeError`；`_load_analyzer` 返回 `(fn,None)` 元组被误判为入口不可用；A4.2 把 `closedLoop` 错限为 `net==0`；A6.4 只认 `unknown-recipe` 漏判合法的 `parameterised` 上报 | **验收框架侧（我）**：已全部修复并重跑，最终 `FAIL=0` | **已修** |
| M1-QA-05 | 低（流程，已修） | 首版 `tee … | head -60` 触发 SIGPIPE，原始 stdout 只落 60 行 | **验收框架侧（我）**：改为 `tee <file> > /dev/null`，下游过滤改查文件；最终 899 行完整落盘 | **已修** |

> 说明：**M1-QA-01 是语料口径（数据侧）、M1-QA-02 是环境层缺口，都不是被测实现 `runner.analyze` 的缺陷**；不把锅混为一谈。被测实现在首跑 20 张与复测 20 张 × 全字段上均 `FAIL=0`。M1-QA-01 已由 lead 的路径 A 收口；M1-QA-02 与 A6 / SA pack 共 3 项归 Task #44，仍 BLOCKED。

---

## 10. 验收结论

**M1「读得懂」主判据：通过（同档同 mod 集门 PASS）；剩余 3 项真机/bridge 依赖门仍 BLOCKED，整体记为「有条件通过 · 待 Task #44」。**

- **通过部分（复测，§11 为唯一现行依据）**：
  - **A1 主判据**：20 张 `modSet=base` 真机蓝图，材料清单与 `prototypes.recipe` 实读 pack 全字段严格相等、**误差 0**，且有 5 张独立手算金标准（双真值交叉）。满足 lead 的硬约束「材料清单误差 0 只在 `modSet=base` 上判定」。
  - `M1 最终验收门（同档同 mod 集）` = **PASS**：`[MODSET] 语料原生档分布={'base-only': 20}、SA 上下文蓝图=0、同档违规=False`，被测蓝图 / pack / `modContext` 三者同为 base 档。
  - A2 / A3 / A4 / A5 全部 `FAIL=0`；SUT 统一入口 cwd 无关、R-33 规范化生效；框架逐条 DIFF 能力经故障注入实测；`--expected-modcontext` 把真机 `script.active_mods` 注入后 A6.3 由 SKIP 转 PASS。
- **未判定 / 仍 BLOCKED 部分（不得写成通过）**：
  1. `A6 modContext 真机一致性`：字段存在/形状/注入回环离线已验（`FAIL=0`），但与 `script.active_mods` 逐项一致 + R-35 in-game 静默剥离对照实验需真机 SA 档。
  2. `pack 与存档原生 mod 集一致 (R-35)`：现行 pack 为 base-only 207 配方；存档原生 SA 档约 662 配方（`plastic-bar.categories` 由 `["chemistry"]` 变 `["chemistry","cryogenics"]`）。仅当未来要用 SA 语料参与 BOM 时才是阻断项；本轮 base 验收不受影响。
  3. `E_DECODE_FAILED / E_UNRESOLVED` 结构化错误信封与 `strict:true`：属 MCP/bridge 层，离线适配层只回 `(nil, err)`。
- **归因隔离**：首跑的 `M1 最终验收门 BLOCKED` 是**语料口径错**（15 张 SA 上下文 × base-only pack），经 lead 路径 A 换成 base 语料后消除，**不是被测实现缺陷，也不是判定逻辑放水**（同一份 `verify_m1.py` 走 `modset_mismatch` 数据驱动分支）。被测实现在两轮 20 张上均 `FAIL=0`。
- **遗留风险 / 不可冒称**：对外只能说「**M1 机制层与同档门已通过**」，不能说「M1 全部达成」。若未来把 `manifest-sa.txt` 的 15 张 SA 语料拿去做 BOM 比对，必须先按 `real-export-checklist.md` §0 路径 B 在存档原生 SA mod 集下重生成 pack，否则会出现 SA 专有配方（`bioplastic` / `plastic-bar-recycling`）造成的**假失败——那是口径错，不是实现错**。

---

## 11. 复测：base 档 20 张真机语料收口（**现行验收依据**）

> 本节是 §0 结论与 §10 判定的唯一现行依据。§3 / §8.1 的首跑数据全部保留但已被取代。
> 触发：lead 执行 `real-export-checklist.md` 路径 A（`export_real_blueprints.py --require-base`），产出 base 档真机语料；QA 复跑验证。

### 11.1 硬约束对齐（team-lead 2026-11-06 真机探针）

| 约束 | 证据 | 结论 |
|---|---|---|
| 被测蓝图 / pack / `modContext` 三者同档同 mod 集 | `session-modcontext.json`: `{"base":"2.1.24","mods":{"base":"2.1.24","factorio-llm-mcp":"0.1.0"},"quality":false,"source":"script.active_mods","spaceAge":false}`；pack = base-only `live-pack.json`（`sha256=04f0cb9d…`，207 配方） | ✅ 三者皆 base |
| 材料清单误差 0 **只在 `modSet=base` 判定** | `real-export-mixed/manifest-20.sources.json`：20/20 `nativeModSet=base-only`；`[MODSET] SA 上下文蓝图=0` | ✅ 满足 |
| SA 档语料只验放行 / `W_SPACE_AGE_ACTIVE`，不参与 BOM | `manifest-sa.txt`（15 张，`bomParticipates:false`）另列；`manifest-real-negative.txt`（5 张）只进 A3 负向 | ✅ 未混入 20 张 |
| `helpers.table_to_json` 在 2.1.24 真机为 function，导出脚本可直接用 | lead 真机探针确认（`out/proto-base.out` / `out/proto-sa.out`） | ✅ 无需绕 `serpent.line` |
| base 217 / SA 662 配方差异；`plastic-bar.categories` 由 `["chemistry"]` 变 `["chemistry","cryogenics"]` | `out/proto-base.out` / `out/proto-sa.out` | ✅ 已纳入「口径错」归因，不误判为实现缺陷 |

### 11.2 可复现命令与原始输出

见 §8.5（命令 + `tee` 落盘 + 874 行原始 stdout + `PIPE_EXIT=0`）。附加证据：

| 文件 | 内容 |
|---|---|
| `out/real_export_stdout.txt` / `out/real_export_stdout_v2.txt` | 真机 RCON 导出原始 stdout：`records=521`、`byType={blueprint:384,blueprint-book:51,deconstruction-planner:7,upgrade-planner:36}`、`leaf blueprint candidates=420/128`、逐张 `[01]..[20]` 的 id/label/entityCount/bucket |
| `real-export/session-modcontext.json` / `real-export-v2/session-modcontext.json` | `session_hello` 顶层 `modContext` + `activeMods`，`spaceAge=false` |
| `real-export*/manifest-real-20.txt` + `.sources.json` | 逐张 `origin=真机导出`、`exportMethod`（inline / file 两种 `payloadRef.kind`）、`nativeModSet`、`bucket`、`entities`、`label`、`sha256` |
| `out/verify_m1_stdout_retest.txt` / `out/verify_m1_results.json` | QA 复跑原始 stdout 与机器可读结果 |

### 11.3 现行 20 张用例矩阵（逐张标注 `modSet`）

> 下表逐行由 `real-export-mixed/manifest-20.sources.json` 的 `id/bucket/exportMethod` 与 `0+base64(zlib(JSON))` 独立解码出的 `entities` 长度生成，**未人工转录导出 stdout 的顺序**（该顺序与 `bp-NN.txt` 编号不同，且 mixed 清单剔除了 `bp-06.txt`）。

| # | 用例 ID | 文件（相对 `poc0-interop`） | 来源 / exportMethod | modSet | 规模档 | 实体数 | 期望 BOM 来源 | 判定 |
|---|---|---|---|---|---|---|---|---|
| 1 | BP-01 | `factorio-data/script-output/poca/circuits.txt` | 真机导出 · `script-output/poca`（base-only 实例） | **base** | 100-500 | 114 | golden + 重算 | A1 误差 0 |
| 2 | BP-02 | `…/poca/fluid-plastic.txt` | 真机导出 · 同上 | **base** | 10-100 | 50 | golden + 重算 | A1 误差 0 |
| 3 | BP-03 | `…/poca/product-also-intermediate.txt` | 真机导出 · 同上 | **base** | 100-500 | 176 | golden + 重算 | A1 误差 0 |
| 4 | BP-04 | `…/poca/three-ingredients.txt` | 真机导出 · 同上 | **base** | 100-500 | 205 | golden + 重算 | A1 误差 0 |
| 5 | BP-05 | `…/poca/smelt-circuits.txt` | 真机导出 · 同上 | **base** | 100-500 | 262 | golden + 重算 | A1 误差 0 |
| 6 | R-01 | `m1-test/real-export-v2/bp-01.txt` | 真机导出 · `payloadRef.kind=inline` `lib:1:6:4:1:2` | **base** | 1-10 | 1 | 重算 | A1 误差 0 |
| 7 | R-02 | `…/bp-02.txt` | 真机导出 · inline `lib:1:6:1` | **base** | 10-100 | 21 | 重算 | A1 误差 0 |
| 8 | R-03 | `…/bp-03.txt` | 真机导出 · inline `lib:1:6:20` | **base** | 100-500 | 102 | 重算 | A1 误差 0 |
| 9 | R-04 | `…/bp-04.txt` | 真机导出 · **`payloadRef.kind=file`** `lib:1:1:3` | **base** | 500+ | 505 | 重算 | A1 误差 0 |
| 10 | R-05 | `…/bp-05.txt` | 真机导出 · inline `lib:1:6:4:1:3` | **base** | 1-10 | 1 | 重算 | A1 误差 0 |
| 11 | R-07 | `…/bp-07.txt` | 真机导出 · inline `lib:1:1:23` | **base** | 100-500 | 106 | 重算 | A1 误差 0 |
| 12 | R-08 | `…/bp-08.txt` | 真机导出 · **file** `lib:1:6:24:4` | **base** | 500+ | 513 | 重算 | A1 误差 0 |
| 13 | R-09 | `…/bp-09.txt` | 真机导出 · inline `lib:1:33:1` | **base** | 1-10 | 1 | 重算 | A1 误差 0 |
| 14 | R-10 | `…/bp-10.txt` | 真机导出 · inline `lib:1:33:9` | **base** | 10-100 | 21 | 重算 | A1 误差 0 |
| 15 | R-11 | `…/bp-11.txt` | 真机导出 · inline `lib:1:24:12:5` | **base** | 100-500 | 117 | 重算 | A1 误差 0 |
| 16 | R-12 | `…/bp-12.txt` | 真机导出 · **file** `lib:1:1:25:1` | **base** | 500+ | 514 | 重算 | A1 误差 0 |
| 17 | R-13 | `…/bp-13.txt` | 真机导出 · inline `lib:1:33:2` | **base** | 1-10 | 1 | 重算 | A1 误差 0 |
| 18 | R-14 | `…/bp-14.txt` | 真机导出 · inline `lib:1:24:12:27` | **base** | 10-100 | 27 | 重算 | A1 误差 0 |
| 19 | R-15 | `…/bp-15.txt` | 真机导出 · inline `lib:1:12:10` | **base** | 100-500 | 118 | 重算 | A1 误差 0 |
| 20 | R-16 | `…/bp-16.txt` | 真机导出 · **file** `inv:character_main:5:19` | **base** | 500+ | 522 | 重算 | A1 误差 0 |

**来源分布**：真机导出 **20** / 离线合成 **0** / 待真机导出 **0**；`modSet=base` **20/20**，SA **0/20**。
**规模档**：`1-10=4 / 10-100=4 / 100-500=8 / 500+=4`（四档全覆盖；最大 522 实体，仍在 §3.6 `>500 实体 ≤10s` 预算内）。
**通道覆盖**：`payloadRef.kind=inline` 11 张 + `file` 4 张（`bp-04/08/12/16`）+ 5 张 `poca` 既有产物 → 两种 RCON payload 通道都被 A1 实跑覆盖。
**期望 BOM 来源**：BP-01..05 为 `golden-bom.json` 手算常量 + `gt_analyze()` 独立重算（双真值）；R-01..R-16 为 `gt_analyze()` 从 `live-pack.json` 的 `prototypes.recipe` 从零重算。**两条真值路径均不经过 SUT**。
**首跑 vs 复测差异**：仅语料（15 张 SA → 15 张 base）与断言总数（625 → 652，因真机 `modContext` 注入使 A6.3 由 SKIP 转 PASS）；判定逻辑、pack、被测入口、独立真值实现均未改。

### 11.4 复测判定

| 门 | 状态 | 备注 |
|---|---|---|
| A1 20 张误差 0（同档） | **PASS** | 主判据达成 |
| A2 / A3 / A4 / A5 | **PASS** | 全 `FAIL=0` |
| golden BOM 双真值 / 20 张来源标注完整性 / A1 pack 配方覆盖 | **PASS** | 20 张配方全落在 pack 207 条内 |
| **M1 最终验收门（同档同 mod 集）** | **PASS** | `same_modset_violation=false` |
| A6 modContext 真机一致性 / 原生 SA pack (R-35) / `E_*` 错误码 | **BLOCKED** | 3 项归 Task #44，不得冒充通过 |

---

## 附：本轮新增/使用文件清单（全部在 `poc0-interop/m1-test/` 下）

| 文件 | 用途 |
|---|---|
| `m1-acceptance-matrix.md` | 本文（20 行用例 + 期望 BOM 来源 + 判定口径） |
| `real-export-checklist.md` | 交 lead 执行的真机 RCON 导出步骤清单 |
| `verify_m1.py` | 可执行断言框架（v2，SUT=`runner.analyze`，逐条 DIFF） |
| `make_golden_bom.py` / `golden-bom.json` | 手算 BOM 金标准生成器与常量（含 sha256 防篡改） |
| `manifest-5.txt` | 5 张自测清单 |
| `manifest-20.txt` / `manifest-20.sources.json` | **首跑** 20 张清单 + 逐张来源标注（保留作原始证据，已被 §11 复测语料取代） |
| `manifest-sa.txt` / `manifest-sa.sources.json` | 15 张 SA 档真机语料，`bomParticipates:false`，只验放行 / A3 / R-35 反向锚点 |
| `manifest-real-negative.txt` | 5 张真机 SA 负向（不计入 20 张） |
| `real-export/` / `real-export-v2/` | lead 路径 A 真机 RCON 导出产物：`bp-01..20.txt`、`manifest-real-20.txt` + `.sources.json`、`session-modcontext.json`（`spaceAge=false`） |
| `real-export-mixed/manifest-20.txt` + `.sources.json` | **现行验收语料**：5 张 PoC-A base（golden）+ 15 张 base RCON，20/20 `modSet=base` |
| `out/real_export_stdout.txt` / `out/real_export_stdout_v2.txt` | 真机导出脚本原始 stdout（521 records / 叶蓝图候选 / 逐张 bucket） |
| `out/verify_m1_stdout.txt` | **首跑** 20 张原始 stdout（`PASS=625`，最终门 BLOCKED，口径错） |
| `out/verify_m1_stdout_mixed2.txt` | lead 回填后的复跑 stdout（`PASS=652`，最终门 PASS） |
| `out/verify_m1_stdout_retest.txt` | **QA 亲自复跑**原始 stdout（874 行，`PASS=652`，最终门 PASS，现行依据） |
| `out/verify_m1_results.json` | 复测机器可读结果（`modset.same_modset_violation=false`） |
| `out/verify_m1_stdout_5.txt` / `out/smoke5/` | 5 张自测原始输出 |
| `out/verify_m1_diff_demo.txt` / `out/diff_demo*/` | 故障注入逐条 DIFF 证据 |
| `out/raw/*.json` | 逐用例 SUT 原始输出（可复现比对） |
| `fixtures/` | 运行时生成的 7 张离线合成 fixture（明确标注，不计入 20 张） |
| `export_real_blueprints.py` | 交 lead 执行的真机 RCON 导出脚本（**已由 lead 执行**；QA 本会话未跑 Factorio 真机） |
| ~~`sut_dump.lua`~~ | 早期 fallback 已删除（框架不再含自写 Lua 胶水）；`mock_run.lua` 未改动 |
