# PoC-B 代码几何侧报告

> 执行人：game-qa-engineer-2（QA）
> 执行时间：2026-11-02
> Interpose commit: `2c1495678ab63757f37c3236b4d2a78464c5b185`

---

## 1. 输入规格原文（供对照组使用）

### Case 1: circuits 4/s（基线）
```json
{
  "output": {"item": "electronic-circuit", "rate": "3/2", "position": {"x": 19.5, "y": 0.5}, "direction": 4},
  "inputs": [
    {"item": "iron-plate", "position": {"x": 0.5, "y": 0.5}, "direction": 4},
    {"item": "copper-plate", "position": {"x": 0.5, "y": 2.5}, "direction": 4}
  ],
  "area": [[0, 0], [20, 20]],
  "tiers": {"machine": "assembling-machine-2", "belt": "transport-belt", "underground": "underground-belt", "inserter": "inserter"}
}
```

### Case 2: fluid-plastic（belt + fluid）
```json
{
  "output": {"item": "plastic-bar", "rate": "1", "position": {"x": 29.5, "y": 10.5}, "direction": 4},
  "inputs": [
    {"item": "coal", "position": {"x": 0.5, "y": 10.5}, "direction": 4}
  ],
  "fluid_inputs": [
    {"fluid": "petroleum-gas", "position": {"x": 0.5, "y": 3.5}}
  ],
  "area": [[0, 0], [30, 22]],
  "tiers": {"machine": "assembling-machine-2", "belt": "transport-belt", "underground": "underground-belt", "inserter": "inserter"}
}
```

### Case 3: processing-unit 子链（3 原料）
```json
{
  "output": {"item": "processing-unit", "rate": "1/30", "position": {"x": 49.5, "y": 0.5}, "direction": 4},
  "inputs": [
    {"item": "electronic-circuit", "position": {"x": 0.5, "y": 0.5}, "direction": 4},
    {"item": "advanced-circuit", "position": {"x": 0.5, "y": 2.5}, "direction": 4}
  ],
  "fluid_inputs": [
    {"fluid": "sulfuric-acid", "position": {"x": 0.5, "y": 4.5}}
  ],
  "area": [[0, 0], [50, 50]],
  "tiers": {"machine": "assembling-machine-2", "belt": "transport-belt", "underground": "underground-belt", "inserter": "inserter"}
}
```

---

## 2. 离线流水线结果

### 2.1 Solve → Validate → Strip Markers

| Case | 实体数 | Validate | Markers Stripped | 静态校验 | 首试通过 |
|------|--------|----------|------------------|----------|----------|
| case1-circuits | 114 | PASS | 3 | PASS | ✅ |
| case2-fluid-plastic | 50 | PASS | 3 | PASS | ✅ |
| case3-processing-unit | 87 | PASS | 4 | PASS | ✅ |

**离线首试通过率：3/3 = 100%**

### 2.2 实体类型分布（剥离后）

**case1-circuits (114 entities):**
- transport-belt: 76
- inserter: 27
- express-transport-belt: 3 (原 markers)
- underground-belt: 2
- assembling-machine-2: 6

**case2-fluid-plastic (50 entities):**
- transport-belt: 37
- pipe-to-ground: 4
- pipe: 3 (原 fluid markers)
- inserter: 3
- express-transport-belt: 2 (原 belt markers)
- chemical-plant: 1

**case3-processing-unit (87 entities):**
- transport-belt: 72
- pipe-to-ground: 4
- inserter: 3
- express-transport-belt: 3 (原 markers)
- underground-belt: 2
- pipe: 2 (原 fluid markers)
- assembling-machine-2: 1

---

## 3. 游戏内导入结果

### ⚠️ 首跑结果（已废弃 — 用例间表面污染导致假失败）

> **隔离缺陷说明**：首跑三个用例在同一 `game.surfaces[1]` 上顺序放置 ghost，用例间不清场。三用例区域互相包含（case1 ⊂ case2 ⊂ case3），导致后续用例的 ghost 被前序用例残留实体阻塞。以下数据为**假失败**，不代表引擎约束或蓝图问题。

| Case | Ghost 放置 | 验证问题 | 放置错误 | 结果 |
|------|-----------|----------|----------|------|
| case1-circuits | 114/114 | 0 | 0 | ✅ PASS |
| case2-fluid-plastic | 42/50 | 0 | 8 | ❌ FAIL（假） |
| case3-processing-unit | 77/87 | 0 | 10 | ❌ FAIL（假） |

**假失败根因**（三份 stripped.json 交叉核对确认）：
- case1 ∩ case2 = 13 个坐标完全重叠（如 (4.5,8.5) 两案均为 transport-belt）
- case1 ∩ case3 = 24 个坐标重叠（如 (0.5,0.5)/(0.5,2.5) 为 case1 端口 marker 位）
- case3 共 26 个坐标被 case1/case2 占用

---

### 3.2 复测结果（v3：隔离 + 诊断修正后）

**修正内容**：
1. **清场隔离**：每用例开始前 `surface.find_entities()` 全量 destroy，用例坐标与规格一致
2. **错误可诊断**：`create_entity` 失败时用 `find_entities_filtered{radius=1}` 列出阻塞者
3. **mod-list.json 对齐纯 base**：禁用 elevated-rails/quality/recycler/space-age
4. **`can_place_entity` 不可作 ghost 预检**（见 §5 发现 4）

| Case | Ghost 放置 | 放置错误 | 验证问题 | 结果 |
|------|-----------|----------|----------|------|
| case1-circuits | **114/114** | 0 | 0 | ✅ PASS |
| case2-fluid-plastic | **50/50** | 0 | 0 | ✅ PASS |
| case3-processing-unit | **87/87** | 0 | 0 | ✅ PASS |

**复测首试通过率：3/3 = 100%**
**Ghost 落成率：251/251 = 100%**
**退出码：0（script.finish_test(true)）**

---

## 4. 通过率汇总

| 指标 | 阈值 | 首跑（假失败） | 复测（隔离修正后） | 结论 |
|------|------|---------------|-------------------|------|
| 代码几何首试通过率（离线） | ≥90% | 100% | **100%** | ✅ 达标 |
| 代码几何首试通过率（游戏内） | ≥90% | ~~33.3%~~ | **100%** | ✅ 达标 |
| 与"模型几何"对照组差距 | ≥20pp | 待测 | 待测 | — |
| Ghost 落成率 | ≥95% | ~~91.3%~~ | **100%** (251/251) | ✅ 达标 |
| 存档零污染 | 必须 | ✅ | ✅ | ✅ |

---

## 5. 意外发现

1. **首跑"游戏内 33.3% 通过"是假失败** — 根因是用例间表面污染（test isolation 失败），不是引擎约束、不是 marker 碰撞箱问题、不是流体实体额外约束。case1 先跑在干净表面 114/114 全过，也反证了剥离产物本身可放置。
2. **`can_place_entity` 不可作 ghost 放置预检** — 它比 `create_entity` 严格得多：会检查地形/水碰撞，而 `create_entity` 创建 ghost 时绕过地形检查。实测用 `can_place_entity` 预检后 case1 仅 33/114 通过（81 个误报"no entities within radius 1"），直接 `create_entity` 则 114/114。诊断应在 `create_entity` 失败后做 `find_entities_filtered`，而非预检拦截。
3. **纯 base 基线下 mod-list.json 需手动禁用 DLC** — Factorio 2.1.24 默认启用 elevated-rails/quality/recycler/space-age，`--test-scenario` 启动时 4 个 DLC 全部加载。须在 mod-list.json 中 `enabled: false` 对齐 PoC-0 纯 base 基线。
4. **Marker 剥离层级不匹配** — `strip-markers.lua` 硬编码 `express-transport-belt`，但三用例 `tiers.belt` 均为 `transport-belt`。已修复：`run-pocb.lua` 从 `problem.tiers.belt` 取替换名；`strip-markers.lua` 新增第三参数 `[belt-tier]`。当前 stripped.json 仍为 express-transport-belt（同碰撞箱，不影响放置），后续重跑 solve 时生效。

---

## 6. 产物路径

| 产物 | 路径 |
|------|------|
| 本报告 | `poc0-interop/pocB/pocb-report.md` |
| 离线流水线脚本 | `poc0-interop/pocB/run-pocb.lua` |
| Marker 剥离脚本 | `poc0-interop/pocB/strip-markers.lua` |
| Case 3 问题定义 | `poc0-interop/pocB/case3-processing-unit.json` |
| 解决方案输出 | `poc0-interop/pocB/case{1,2,3}-*-solve.json` |
| 剥离后蓝图 | `poc0-interop/pocB/case{1,2,3}-*-stripped.json` |
| 游戏测试场景（v3 隔离修正） | `poc0-interop/pocB/game-test/scenarios/pocb-test/` |
| mod-list.json（纯 base 基线） | `poc0-interop/pocB/game-test/mods/mod-list.json` |
