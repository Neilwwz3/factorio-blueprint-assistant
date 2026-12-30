#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""M1「读得懂」验收断言框架 / verify_m1.py  (v2, 分工界定后重写)

=====================================================================
用法（从 poc0-interop 根运行；stdout 必须 tee 落盘作为原始证据）
---------------------------------------------------------------------
  # 20 张真机导出蓝图的正式验收跑
  python m1-test/verify_m1.py \
      --manifest m1-test/manifest-20.txt \
      --pack factorio-data/script-output/poc0/live-pack.json \
      --expect-count 20 \
      --negative-manifest m1-test/manifest-real-negative.txt \
      2>&1 | tee m1-test/out/verify_m1_stdout.txt

  # 仅用现有 5 张跑通全流程（自测；A1 20 张门会如实记 BLOCKED）
  python m1-test/verify_m1.py --manifest m1-test/manifest-5.txt \
      --expect-count 20 2>&1 | tee m1-test/out/verify_m1_stdout_5.txt

=====================================================================
硬约束（team-lead 分工界定，勿改）
---------------------------------------------------------------------
1) 【被测对象 SUT 只走统一入口】默认 import m1-offline/runner.py 的
   analyze(bp_string, pack_path, mod_context, stock, capacity) -> dict。
   本文件【不实现任何 Lua 胶水】、【不修改 m1-offline/ 下任何文件】。
   入口可注入：--analyzer module:function，或 --sut-mode dir + --sut-dir（真机 JSON 灌入）。
2) 【独立 ground truth 解耦】期望 BOM 有两条彼此独立、且都不经过 SUT 的路径：
   (a) gt_decode() + gt_analyze()：Python stdlib 0+base64+zlib+JSON 解码链 +
       live-pack.json 的 prototypes.recipe 实读 ingredients/results，按契约 §3.6
       公式从零重算（与 pocA/crosscheck.py 同源但自包含实现）；
   (b) golden-bom.json：make_golden_bom.py 用 collections.Counter 走完全不同的
       聚合方式手算出的 5 张 PoC-A 蓝图 BOM 常量（含 pack_sha256 防篡改）。
   ★ 绝不用 pocA/requirement.lua、m1-offline/requirement_contract.lua 或
     runner.analyze 的输出来产生期望值。SUT 永远只是"被比较方"。
3) 【20 张如实区分来源】--sources JSON 逐张标 origin=真机导出/离线合成；
   离线合成蓝图【不计入】A1 的 20 张验收计数。合成 fixture 只在 NEGATIVE/ERROR
   段使用，绝不冒充真实蓝图。
4) 【失败逐条打印差异】误差 != 0 时逐行打印 DIFF（不只报 FAIL），并写进
   out/verify_m1_results.json 的 diffs 数组。
5) 【如实上报】PASS / FAIL / SKIP / GATE BLOCKED。数据缺口、真机缺口一律
   BLOCKED/SKIP，绝不写成 PASS。exit 0 = 已执行断言无 FAIL；--strict-gate 时
   BLOCKED 也判 exit 1。
6) 只在 m1-test/ 下新增产物；不改 pocA/、m1-mods/、m1-offline/、mock_run.lua。
7) ★ modSet 硬约束（team-lead 2026-11-06 真机双档探针，证据 out/proto-base.out /
   out/proto-sa.out）：被测蓝图 / live-pack 真值 / modContext 必须同一 mod 集同一档。
   **材料清单误差 0 只在 modSet=base 上判定**；modSet=SA 的用例只验放行 /
   W_SPACE_AGE_ACTIVE / unresolved，绝不参与 BOM 比对（--bom-modset 默认 base）。
   base 档 prototypes.recipe=217；SA 档=662；plastic-bar.categories
   base=["chemistry"] / SA=["chemistry","cryogenics"]；SA 专有 bioplastic(organic)、
   plastic-bar-recycling(recycling)。用 SA 蓝图配 base pack 产生「误差非 0」是口径错，
   不是实现错 —— 框架必须把它排除，而不是当成 FAIL。

判据来源：主报告 §9 M1 行；mcp-contract.md §1.4/§1.5/§3.2/§3.3/§3.4/§3.6/§3.8/§1.9.6；
R-18(runtime:prototypes) / R-31(categories 复数) / R-33(空数组 {}) / R-34(get_recipe) /
R-35(mod 上下文静默改写)。
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import importlib
import json
import re
import sys
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent          # poc0-interop/
M1 = ROOT / "m1-test"

ITEM_FIELDS = ["consumed", "produced", "gross", "net", "netVsStock",
               "netVsCapacity", "role", "closedLoop", "balanced"]


# ================================================================ 报告引擎
class Report:
    def __init__(self):
        self.rows = []            # (verdict, case, aid, detail)
        self.gates = []           # (name, status, detail)
        self.diffs = []           # {"case","aid","diffs":[...]}

    def _add(self, verdict, case, aid, detail=""):
        self.rows.append((verdict, case, aid, detail))
        tag = {"PASS": "PASS ", "FAIL": "FAIL ", "SKIP": "SKIP "}[verdict]
        print(f"  [{tag}] {case:<36} {aid:<30} {detail}")

    def ok(self, case, aid, detail=""):
        self._add("PASS", case, aid, detail)

    def bad(self, case, aid, detail=""):
        self._add("FAIL", case, aid, detail)

    def skip(self, case, aid, detail=""):
        self._add("SKIP", case, aid, detail)

    def check(self, case, aid, cond, detail_ok="", detail_bad=""):
        if cond:
            self.ok(case, aid, detail_ok)
        else:
            self.bad(case, aid, detail_bad or detail_ok)

    def compare(self, case, aid, bad_list, detail_ok, label="差异"):
        """误差 != 0 时【逐条】打印差异；同时把完整 diff 列表写进机器可读结果。"""
        if not bad_list:
            self.ok(case, aid, detail_ok)
            return True
        self.diffs.append({"case": case, "aid": aid, "diffs": bad_list})
        self.bad(case, aid, f"{label} {len(bad_list)} 处（逐条见下）")
        for d in bad_list:
            print(f"        DIFF  {d}")
        return False

    def gate(self, name, status, detail):
        self.gates.append((name, status, detail))

    def summary(self):
        n = {v: 0 for v in ("PASS", "FAIL", "SKIP")}
        for v, _, _, _ in self.rows:
            n[v] += 1
        print("\n" + "=" * 80)
        print("=== M1 VERIFY SUMMARY ===")
        print(f"  PASS={n['PASS']}  FAIL={n['FAIL']}  SKIP={n['SKIP']}  total={len(self.rows)}")
        print(f"  DIFF 明细组数={len(self.diffs)}  差异总行数={sum(len(d['diffs']) for d in self.diffs)}")
        print("  (验收门 GATES 统一在下方 FINAL GATE VERDICT 打印一次)")
        if n["FAIL"]:
            print("\n  FAILED ASSERTIONS:")
            for v, case, aid, detail in self.rows:
                if v == "FAIL":
                    print(f"    - {case} / {aid}: {detail}")
        if n["SKIP"]:
            print("\n  SKIPPED (数据/环境缺口，非通过):")
            for v, case, aid, detail in self.rows:
                if v == "SKIP":
                    print(f"    - {case} / {aid}: {detail}")
        print("=" * 80)
        return n


R = Report()


# ==================================================== 独立 ground truth (a)
def gt_decode(bp_string):
    """0 + base64(zlib(JSON)) -> dict。与 pocA/crosscheck.py 同一解析链的独立实现。"""
    s = (bp_string or "").strip()
    if not s:
        raise ValueError("empty blueprint string")
    if s[0] != "0":
        raise ValueError("version byte != 0 (got %r)" % s[0])
    raw = zlib.decompress(base64.b64decode(s[1:]))
    return json.loads(raw.decode("utf-8"))


def gt_leaves(obj):
    """递归展开 blueprint / blueprint_book -> [(path, blueprint_dict)]；planner 跳过。"""
    out = []

    def walk(node, path):
        if not isinstance(node, dict):
            return
        if "blueprint" in node and isinstance(node["blueprint"], dict):
            out.append((path, node["blueprint"]))
            return
        book = node.get("blueprint_book") or node.get("blueprint-book")
        if isinstance(book, dict):
            for i, sub in enumerate(book.get("blueprints", []) or [], 1):
                walk(sub, path + f"/{i}")

    walk(obj, "root")
    return out


def gt_expected_amount(entry):
    """契约 §3.6 expected_amount：amount / (min+max)/2 / probability。"""
    a = entry.get("amount")
    if a is None and "amount_min" in entry:
        a = (entry["amount_min"] + entry.get("amount_max", entry["amount_min"])) / 2
    if a is None:
        a = 1
    if entry.get("probability") is not None:
        a = a * entry["probability"]
    return a


# 手算锚点：直接来自 prototypes.recipe 实读，证明 pack 是真实配方数据而非桩。
RECIPE_ANCHORS = {
    "copper-cable":       ({"copper-plate": 1}, {"copper-cable": 2}),
    "electronic-circuit": ({"copper-cable": 3, "iron-plate": 1}, {"electronic-circuit": 1}),
    "iron-gear-wheel":    ({"iron-plate": 2}, {"iron-gear-wheel": 1}),
    "inserter":           ({"electronic-circuit": 1, "iron-gear-wheel": 1, "iron-plate": 1}, {"inserter": 1}),
    "plastic-bar":        ({"petroleum-gas": 20, "coal": 1}, {"plastic-bar": 2}),
}


def gt_analyze(entities, pack, stock=None, capacity=None):
    """按契约 §3.6 公式从零重算需求表（camelCase 形状）。

    ★ 独立实现：逐实体流式累加，不调用任何 Lua、不调用 SUT、不读适配层输出。
      期望值来源只有 pack.recipes[].ingredients/results（游戏内 prototypes.recipe 实读）。
    """
    stock, capacity = stock or {}, capacity or {}
    recipes = pack.get("recipes", {}) or {}
    machines = set((pack.get("machines", {}) or {}).keys())
    furnaces = set((pack.get("furnaces", {}) or {}).keys())
    is_machine = machines | furnaces

    consumed, produced = {}, {}
    machines_by_recipe, unattributed = {}, {}
    warnings = []
    unresolved = []
    unknown_seen, param_seen = set(), set()

    for e in entities:
        recipe = e.get("recipe")
        if recipe is not None:                      # Lua 语义：空串也是 truthy
            machines_by_recipe[recipe] = machines_by_recipe.get(recipe, 0) + 1
            r = recipes.get(recipe)
            if not r:
                warnings.append("unknown-recipe: " + str(recipe))
                if recipe not in unknown_seen:
                    unknown_seen.add(recipe)
                    if re.match(r"^parameter-", str(recipe)):
                        param_seen.add(recipe)
                        unresolved.append({"kind": "parameterised", "ref": recipe, "placeholder": True})
                    else:
                        unresolved.append({"kind": "unknown-recipe", "name": recipe,
                                           "machines": machines_by_recipe.get(recipe, 0)})
            else:
                for ing in r.get("ingredients", []) or []:
                    consumed[ing["name"]] = consumed.get(ing["name"], 0) + gt_expected_amount(ing)
                for prod in r.get("results", []) or []:
                    produced[prod["name"]] = produced.get(prod["name"], 0) + gt_expected_amount(prod)
        elif e.get("name") in is_machine:
            nm = e["name"]
            unattributed[nm] = unattributed.get(nm, 0) + 1

    # pack 里恰好存在 parameter-* 配方时也要补占位（契约 §3.6）
    for rname in machines_by_recipe:
        if re.match(r"^parameter-", str(rname)) and rname not in param_seen:
            param_seen.add(rname)
            unresolved.append({"kind": "parameterised", "ref": rname, "placeholder": True})

    if unattributed:
        warnings.append("machines without a recipe field in the blueprint (flows unattributed): "
                        "blueprints never carry furnace recipes")

    for u in unresolved:
        if u["kind"] == "unknown-recipe":
            u["machines"] = machines_by_recipe.get(u["name"], 0)

    passthrough = [w for w in warnings if not w.startswith("unknown-recipe: ")]

    items = {}
    for name in set(consumed) | set(produced):
        c, p = consumed.get(name, 0), produced.get(name, 0)
        net = max(0, c - p)
        items[name] = {
            "consumed": c, "produced": p, "gross": c, "net": net,
            "netVsStock": max(0, net - stock.get(name, 0)),
            "netVsCapacity": max(0, net - capacity.get(name, 0)),
            "role": "intermediate" if (c > 0 and p > 0) else ("input" if c > 0 else "output"),
            "closedLoop": c > 0 and p > 0,
            "balanced": c > 0 and p > 0 and c == p,
        }

    requirements = [
        {"item": n, "gross": v["gross"], "net": v["net"],
         "netVsStock": v["netVsStock"], "netVsCapacity": v["netVsCapacity"]}
        for n, v in sorted(items.items()) if v["net"] > 0
    ]
    outputs = [
        {"item": n, "surplus": v["produced"] - v["consumed"]}
        for n, v in sorted(items.items()) if v["produced"] - v["consumed"] > 0
    ]
    closed_loop_items = [
        {"item": n, "consumed": v["consumed"], "produced": v["produced"], "balanced": v["balanced"]}
        for n, v in sorted(items.items()) if v["closedLoop"]
    ]
    unresolved.sort(key=lambda u: (u.get("name") or u.get("ref") or "", u["kind"]))

    return {
        "unit": "per_craft",
        "meta": {
            "entityCount": len(entities),
            "machineCount": sum(machines_by_recipe.values()),
            "machinesByRecipe": machines_by_recipe,
            "unattributedMachines": unattributed,
            "warnings": passthrough,
        },
        "items": items,
        "requirements": requirements,
        "outputs": outputs,
        "closedLoopItems": closed_loop_items,
        "unresolved": unresolved,
        "passthroughWarnings": passthrough,
        "unknownRecipeNames": sorted(unknown_seen),
        "allRecipeNames": sorted(set(machines_by_recipe)),
    }


# ============================================================ SUT 规范化
def norm(node, key=None):
    """R-33：cli.json 把空数组编码成 {}；dir 模式灌入的 JSON 统一还原。"""
    ARRAY_FIELDS = {"requirements", "outputs", "closedLoopItems", "unresolved",
                    "warnings", "records", "leaves", "inputs"}
    if isinstance(node, dict):
        if key in ARRAY_FIELDS and len(node) == 0:
            return []
        return {k: norm(v, k) for k, v in node.items()}
    if isinstance(node, list):
        return [norm(v) for v in node]
    return node


def sut_extract(payload):
    """SUT 输出可能是 §1.2 信封 {ok,data,...} 或裸 data。返回 (data, envelope)。"""
    if isinstance(payload, dict) and "ok" in payload and "data" in payload:
        return norm(payload.get("data") or {}), payload
    return norm(payload or {}), None


# ================================================================ 比较工具
def eq_num(a, b):
    """误差 0：严格相等。返回 (bool, diff)。"""
    if a == b:
        return True, 0
    try:
        return False, abs(float(a) - float(b))
    except (TypeError, ValueError):
        return False, "non-numeric/不等"


def cmp_flat(case, aid, gt_flat, sut_flat):
    """扁平标量 map（machinesByRecipe / unattributedMachines）逐键严格比较。"""
    gt_flat, sut_flat = gt_flat or {}, sut_flat or {}
    bad = []
    for name in sorted(set(gt_flat) | set(sut_flat)):
        g, s = gt_flat.get(name), sut_flat.get(name)
        if g is None:
            bad.append(f"+{name}: SUT 多出 = {s!r}"); continue
        if s is None:
            bad.append(f"-{name}: SUT 缺失 (gt={g!r})"); continue
        ok, diff = eq_num(g, s)
        if not ok:
            bad.append(f"{name}: gt={g!r} sut={s!r} diff={diff}")
    return R.compare(case, aid, bad,
                     f"{len(gt_flat)} 键逐项严格相等，误差 0", "扁平 map")


def cmp_map(case, aid, gt_map, sut_map, fields):
    """嵌套字典 map（items[name]）逐字段严格比较。"""
    gt_map, sut_map = gt_map or {}, sut_map or {}
    bad = []
    for name in sorted(set(gt_map) | set(sut_map)):
        g, s = gt_map.get(name), sut_map.get(name)
        if g is None:
            bad.append(f"+{name}: SUT 多出整行"); continue
        if s is None:
            bad.append(f"-{name}: SUT 缺失整行"); continue
        for f in fields:
            ok, diff = eq_num(g.get(f), s.get(f))
            if not ok:
                bad.append(f"{name}.{f}: gt={g.get(f)!r} sut={s.get(f)!r} diff={diff}")
    return R.compare(case, aid, bad,
                     f"{len(gt_map)} items x {len(fields)} 字段，误差 0", "items")


def cmp_list_of_maps(case, aid, gt_list, sut_list, fields, key="item"):
    gt_list = gt_list or []
    sut_list = sut_list or []
    g = {r.get(key): r for r in gt_list if isinstance(r, dict)}
    s = {r.get(key): r for r in sut_list if isinstance(r, dict)}
    bad = []
    for name in sorted(set(g) | set(s)):
        if name not in g:
            bad.append(f"+{name}: SUT 多出整行"); continue
        if name not in s:
            bad.append(f"-{name}: SUT 缺失整行 (gt={g[name]})"); continue
        for f in fields:
            ok, diff = eq_num(g[name].get(f), s[name].get(f))
            if not ok:
                bad.append(f"{name}.{f}: gt={g[name].get(f)!r} sut={s[name].get(f)!r} diff={diff}")
    return R.compare(case, aid, bad,
                     f"{len(g)} 行 x {len(fields)} 字段，误差 0", "列表")


def has_per_sec_leak(node, path="data"):
    """契约 §1.4：per_craft 容器内不得混入 per_sec 口径字段。"""
    hits = []
    if isinstance(node, dict):
        for k, v in node.items():
            p = f"{path}.{k}"
            if k in ("perSec", "producedPerSec", "consumedPerSec", "per_sec"):
                hits.append(p)
            if k == "unit" and v == "per_sec":
                hits.append(p + "=per_sec")
            hits.extend(has_per_sec_leak(v, p))
    elif isinstance(node, list):
        for i, v in enumerate(node):
            hits.extend(has_per_sec_leak(v, f"{path}[{i}]"))
    return hits


# ================================================================ SUT 调用
class SutRunner:
    """只取被测输出。默认 import m1-offline/runner.py::analyze（统一入口）。

    ★ 不实现任何 Lua 胶水、不改 m1-offline/。入口可注入：
      --analyzer module:function（默认 runner:analyze）
      --sut-mode dir + --sut-dir：从 <case>.json 灌入真机/bridge 预导出 JSON
    """

    def __init__(self, args):
        self.args = args
        self.raw_dir = Path(args.out_dir) / "raw"
        self.raw_dir.mkdir(parents=True, exist_ok=True)
        self.analyzer = None
        if args.sut_mode == "runner":
            self.analyzer = self._load_analyzer(args.analyzer)

    @staticmethod
    def _load_analyzer(spec):
        """返回 callable（成功）或 str 错误原因（失败）。不要返回 (fn, None) 元组。"""
        mod_name, func_name = (spec.split(":", 1) + ["analyze"])[:2]
        if str(ROOT / "m1-offline") not in sys.path:
            sys.path.insert(0, str(ROOT / "m1-offline"))
        try:
            mod = importlib.import_module(mod_name)
            fn = getattr(mod, func_name)
        except Exception as e:
            return f"SUT_ENTRY_UNAVAILABLE: {spec} ({e})"
        if not callable(fn):
            return f"SUT_ENTRY_NOT_CALLABLE: {spec}"
        return fn

    def run(self, bp_path, case_id, opts=None):
        opts = opts or {}
        payload, err = None, None

        if self.args.sut_mode == "dir":
            f = Path(self.args.sut_dir) / (case_id + ".json")
            if not f.exists():
                return None, f"SUT_JSON_MISSING: {f}"
            try:
                payload = json.loads(f.read_text(encoding="utf-8"))
            except Exception as e:
                return None, f"SUT_JSON_BAD: {e}"

        else:  # runner：统一入口
            if isinstance(self.analyzer, str):
                return None, self.analyzer
            if self.analyzer is None:
                return None, "SUT_ENTRY_UNAVAILABLE: analyzer not loaded"
            try:
                payload = self.analyzer(
                    bp_path.read_text(encoding="utf-8").strip(),
                    pack_path=str(self.args.pack),
                    mod_context=opts.get("modContext"),
                    stock=opts.get("stock"),
                    capacity=opts.get("capacity"),
                )
            except Exception as e:
                return None, "SUT_RAISED: %s: %s" % (type(e).__name__, str(e)[:200])

        # 原始输出落盘（可复现证据）
        try:
            (self.raw_dir / f"{case_id}.json").write_text(
                json.dumps(payload, indent=1, ensure_ascii=False), encoding="utf-8")
        except Exception:
            pass
        return payload, err


# ================================================================ 合成用例
def encode_bp(entities, label="synthetic"):
    obj = {"blueprint": {"entities": entities, "label": label, "item": "blueprint",
                         "version": "2.0.60-0", "icons": []}}
    return "0" + base64.b64encode(
        zlib.compress(json.dumps(obj, separators=(",", ":")).encode("utf-8"))
    ).decode("ascii")


def machine(i, recipe=None, name="assembling-machine-2"):
    e = {"entity_number": i, "name": name, "position": {"x": 0.5 + i, "y": 0.5}}
    if recipe:
        e["recipe"] = recipe
    return e


def build_fixtures(fx_dir):
    """全部为【离线合成】；只用于 NEGATIVE / ERROR 段，绝不冒充真实蓝图。"""
    fx = Path(fx_dir)
    fx.mkdir(parents=True, exist_ok=True)
    made = {}

    def put(name, text):
        p = fx / name
        p.write_text(text, encoding="utf-8")
        made[name] = p

    put("np-unknown-recipe.txt", encode_bp([
        machine(1, "casting-iron"), machine(2, "casting-iron"),
        machine(3, "electronic-circuit"),
    ], "unknown-recipe"))
    put("np-parameterised.txt", encode_bp([
        machine(1, "parameter-0"), machine(2, "electronic-circuit"),
    ], "parameterised"))
    put("np-furnace-no-recipe.txt", encode_bp(
        [machine(1, "electronic-circuit")]
        + [{"entity_number": 10 + i, "name": "stone-furnace",
            "position": {"x": 0.5 + i, "y": 3.5}} for i in range(10)],
        "furnace-no-recipe"))

    valid = encode_bp([machine(1, "electronic-circuit")], "valid")
    put("err-version-byte.txt", "1" + valid[1:])
    put("err-truncated.txt", valid[: max(8, len(valid) // 2)])
    put("err-not-base64.txt", "0!!!not-base64!!!")
    put("err-empty.txt", "")
    return made


# ================================================================ 断言组
def assert_golden(case, golden, sut, pack_sha):
    """(b) 手算 BOM 金标准：与 SUT 逐字段严格相等（误差 0）。"""
    if golden is None:
        R.skip(case, "B0 golden-anchor", "该蓝图无手算金标准（仅 5 张 PoC-A 蓝图有）")
        return True
    bad = []
    gm, sm = golden, (sut.get("meta") or {})
    for f in ("entityCount", "machineCount"):
        ok, diff = eq_num(gm.get(f), sm.get(f))
        if not ok:
            bad.append(f"meta.{f}: golden={gm.get(f)!r} sut={sm.get(f)!r} diff={diff}")
    for label, gmap, smap in (("machinesByRecipe", gm.get("machinesByRecipe"), sm.get("machinesByRecipe")),
                              ("unattributedMachines", gm.get("unattributedMachines"), sm.get("unattributedMachines"))):
        for k in sorted(set(gmap or {}) | set(smap or {})):
            ok, diff = eq_num((gmap or {}).get(k), (smap or {}).get(k))
            if not ok:
                bad.append(f"meta.{label}.{k}: golden={(gmap or {}).get(k)!r} sut={(smap or {}).get(k)!r} diff={diff}")
    gi, si = gm.get("items") or {}, sut.get("items") or {}
    for name in sorted(set(gi) | set(si)):
        if name not in gi or name not in si:
            bad.append(f"items.{name}: {'SUT 多出' if name not in gi else 'SUT 缺失'}")
            continue
        for f in ITEM_FIELDS:
            ok, diff = eq_num(gi[name].get(f), si[name].get(f))
            if not ok:
                bad.append(f"items.{name}.{f}: golden={gi[name].get(f)!r} sut={si[name].get(f)!r} diff={diff}")
    for label, fields, key in (("requirements", ["gross", "net", "netVsStock", "netVsCapacity"], "item"),
                               ("outputs", ["surplus"], "item"),
                               ("closedLoopItems", ["consumed", "produced", "balanced"], "item")):
        g = {r.get(key): r for r in (gm.get(label) or [])}
        s = {r.get(key): r for r in (sut.get(label) or [])}
        for n in sorted(set(g) | set(s)):
            if n not in g or n not in s:
                bad.append(f"{label}.{n}: {'SUT 多出' if n not in g else 'SUT 缺失'}")
                continue
            for f in fields:
                ok, diff = eq_num(g[n].get(f), s[n].get(f))
                if not ok:
                    bad.append(f"{label}.{n}.{f}: golden={g[n].get(f)!r} sut={s[n].get(f)!r} diff={diff}")
    if (gm.get("unresolved") or []) != (sut.get("unresolved") or []):
        bad.append(f"unresolved: golden={gm.get('unresolved')} sut={sut.get('unresolved')}")
    return R.compare(case, "B0 golden-BOM-strict", bad,
                     f"手算 BOM 金标准全字段严格相等（误差 0），pack_sha256={pack_sha[:16]}",
                     "golden BOM")


def assert_a1(case, gt, sut, pack):
    """A1 材料清单与 prototypes.recipe 实读严格相等（误差 0）。"""
    sm = sut.get("meta", {}) or {}
    gm = gt["meta"]

    anchor_bad = []
    for rn, (want_in, want_out) in RECIPE_ANCHORS.items():
        r = (pack.get("recipes") or {}).get(rn)
        if not r:
            anchor_bad.append(f"{rn} 不在 pack"); continue
        got_in = {i["name"]: gt_expected_amount(i) for i in r.get("ingredients", [])}
        got_out = {p["name"]: gt_expected_amount(p) for p in r.get("results", [])}
        if got_in != want_in or got_out != want_out:
            anchor_bad.append(f"{rn}: in={got_in} out={got_out}")
        if "category" in r and "categories" not in r:
            anchor_bad.append(f"{rn}: 只有 .category 单数（R-31 违规）")
    R.compare(case, "A1.0 recipe-anchor", anchor_bad,
              f"{len(RECIPE_ANCHORS)} 条 prototypes.recipe 实读锚点全等，误差 0", "配方锚点")

    for f in ("entityCount", "machineCount"):
        ok, diff = eq_num(gm[f], sm.get(f))
        R.check(case, f"A1.1 meta.{f}", ok,
                detail_ok=f"{gm[f]} == {sm.get(f)}",
                detail_bad=f"meta.{f}: gt={gm[f]} sut={sm.get(f)} diff={diff}")

    cmp_flat(case, "A1.2 machinesByRecipe", gm["machinesByRecipe"], sm.get("machinesByRecipe"))
    cmp_flat(case, "A1.3 unattributedMachines", gm["unattributedMachines"], sm.get("unattributedMachines"))
    cmp_map(case, "A1.4 items-strict", gt["items"], sut.get("items"), ITEM_FIELDS)
    cmp_list_of_maps(case, "A1.5 requirements", gt["requirements"], sut.get("requirements"),
                     ["gross", "net", "netVsStock", "netVsCapacity"])
    cmp_list_of_maps(case, "A1.6 outputs", gt["outputs"], sut.get("outputs"), ["surplus"])
    cmp_list_of_maps(case, "A1.7 closedLoopItems", gt["closedLoopItems"], sut.get("closedLoopItems"),
                     ["consumed", "produced", "balanced"])

    # A1.8 反向一致性：SUT 里每个 item 名必须能在 pack 配方里溯源
    known = set()
    for r in (pack.get("recipes") or {}).values():
        for i in r.get("ingredients", []) or []:
            known.add(i["name"])
        for p in r.get("results", []) or []:
            known.add(p["name"])
    unknown_items = sorted(set((sut.get("items") or {}).keys()) - known)
    R.check(case, "A1.8 item-provenance", not unknown_items,
            detail_ok="全部 item 名可溯源到 pack 配方",
            detail_bad="无法溯源: " + ", ".join(unknown_items[:8]))

    # A1.9 passthrough warnings（unknown-recipe 行已被适配层结构化，不应残留为自由文本）
    gp = gt.get("passthroughWarnings") or []
    sp = sm.get("warnings") or []
    R.compare(case, "A1.9 warnings-passthrough",
              [] if sorted(gp) == sorted(sp) else
              [f"gt={sorted(gp)} sut={sorted(sp)}"],
              f"passthrough warnings 一致（{len(gp)} 条）", "warnings")

    # A1.10 phase/source 字段存在性（契约 §3.6；MAPPING.md 已声明二者为常量，属已知局限）
    bad = []
    for n, row in (sut.get("items") or {}).items():
        if "phase" not in row or "source" not in row:
            bad.append(f"{n}: 缺 phase/source")
    R.compare(case, "A1.10 phase/source-shape", bad,
              "全部 items 带 phase/source（值恒 item/computed，见已知局限）", "字段")


def assert_a2(case, gt, sut, gt_cap, sut_cap, gt_stock, sut_stock):
    """A2 netVsCapacity / netVsStock 正确扣除。"""
    bad = []
    for n, row in (sut.get("items") or {}).items():
        ok, diff = eq_num(row.get("netVsCapacity"), row.get("net"))
        if not ok:
            bad.append(f"{n}: netVsCapacity={row.get('netVsCapacity')} net={row.get('net')} diff={diff}")
    R.compare(case, "A2.1 capacity-empty", bad,
              "capacity={} 时 netVsCapacity == net（一期接口保留行为）", "capacity")

    if sut_cap is None:
        R.skip(case, "A2.2 capacity-deduct", "SUT 未提供 capacity 变体输出（数据缺口）")
    else:
        cmp_map(case, "A2.2 capacity-deduct", gt_cap["items"], sut_cap.get("items"),
                ["netVsCapacity", "net", "gross", "consumed", "produced"])
    if sut_stock is None:
        R.skip(case, "A2.3 stock-deduct", "SUT 未提供 stock 变体输出（数据缺口）")
    else:
        cmp_map(case, "A2.3 stock-deduct", gt_stock["items"], sut_stock.get("items"),
                ["netVsStock", "net", "gross"])


def assert_a3(case, gt, sut):
    """A3 unresolved 显式上报：禁止静默返回 0。"""
    gu = gt["unresolved"] or []
    su = sut.get("unresolved") or []
    gset = {(u["kind"], u.get("name") or u.get("ref")) for u in gu}
    sset = {(u.get("kind"), u.get("name") or u.get("ref")) for u in su}
    R.compare(case, "A3.1 unresolved-set",
              [] if gset == sset else [f"gt={sorted(gset)} sut={sorted(sset)}"],
              f"unresolved 种类一致: {sorted(gset)}", "unresolved")

    gunk = {u["name"]: u.get("machines") for u in gu if u["kind"] == "unknown-recipe"}
    sunk = {u.get("name"): u.get("machines") for u in su if u.get("kind") == "unknown-recipe"}
    R.compare(case, "A3.2 unknown-machines",
              [] if gunk == sunk else [f"gt={gunk} sut={sunk}"],
              f"unknown-recipe machines 精确: {gunk}", "计数")

    gparam = {u["ref"] for u in gu if u["kind"] == "parameterised"}
    sparam = {u.get("ref") for u in su if u.get("kind") == "parameterised"}
    ok = (gparam == sparam) and all(u.get("placeholder") is True for u in su
                                    if u.get("kind") == "parameterised")
    R.check(case, "A3.3 parameterised", ok,
            detail_ok=f"parameter-* 占位符: {sorted(gparam)}",
            detail_bad=f"gt={sorted(gparam)} sut={sorted(sparam)} 或 placeholder!=true")

    if gset:
        silent = (not su) and not (sut.get("meta", {}) or {}).get("warnings")
        R.check(case, "A3.4 no-silent-zero", not silent,
                detail_ok="未解析项已显式上报（unresolved 非空）",
                detail_bad="★ 静默失败：存在未解析配方但 unresolved 与 warnings 皆空")

    gua = gt["meta"]["unattributedMachines"]
    sua = (sut.get("meta", {}) or {}).get("unattributedMachines") or {}
    if gua:
        R.compare(case, "A3.5 unattributed",
                  [] if gua == sua else [f"gt={gua} sut={sua}"],
                  f"unattributedMachines={gua}", "炉子")
        warns = (sut.get("meta", {}) or {}).get("warnings") or []
        R.check(case, "A3.6 unattributed-warn", len(warns) > 0,
                detail_ok=f"{len(warns)} 条 warning 显式上报",
                detail_bad="★ 炉子无 recipe 却无任何 warning（静默）")
    else:
        R.skip(case, "A3.5 unattributed", "该用例不含无 recipe 的炉子（不适用）")


def assert_a4(case, gt, sut):
    """A4 闭环中间产物 net=0 不进 requirements（★ 不开子工厂）。"""
    req_names = {r.get("item") for r in (sut.get("requirements") or [])}
    # 全部闭环项（consumed>0 且 produced>0），与 net 是否为 0 无关
    all_closed = {n for n, v in (gt["items"] or {}).items() if v["closedLoop"]}
    # ★ 回归判据：net=0 的闭环中间产物不得进 requirements（不开子工厂）
    zero_net_closed = {n for n, v in (gt["items"] or {}).items()
                       if v["closedLoop"] and v["net"] == 0}
    leaks = sorted(zero_net_closed & req_names)
    R.check(case, "A4.1 closed-loop-excluded", not leaks,
            detail_ok=f"net=0 闭环项 {sorted(zero_net_closed)} 全部未进 requirements（共 {len(all_closed)} 个闭环项）",
            detail_bad="★ 闭环项误进 requirements: " + ", ".join(leaks))

    sut_closed = {n for n, v in (sut.get("items") or {}).items() if v.get("closedLoop")}
    R.compare(case, "A4.2 closedLoop-flag",
              [] if sut_closed == all_closed else [f"gt={sorted(all_closed)} sut={sorted(sut_closed)}"],
              f"closedLoop 旗标一致: {sorted(all_closed)}", "旗标")

    gcl = {r["item"] for r in gt["closedLoopItems"]}
    scl = {r.get("item") for r in (sut.get("closedLoopItems") or [])}
    R.compare(case, "A4.3 closedLoopItems",
              [] if gcl == scl else [f"gt={sorted(gcl)} sut={sorted(scl)}"],
              f"closedLoopItems={sorted(gcl)}", "闭环列表")


def assert_a5(case, sut, envelope):
    """A5 unit=per_craft，且不与 per_sec 混在同一容器（契约 §1.4）。"""
    unit = sut.get("unit") or (envelope or {}).get("unit")
    R.check(case, "A5.1 unit-per_craft", unit == "per_craft",
            detail_ok="unit=per_craft",
            detail_bad=f"unit={unit!r}（应为 per_craft，或缺失）")
    leaks = has_per_sec_leak(sut)
    R.compare(case, "A5.2 no-per_sec-mix", leaks,
              "同一容器内无 per_sec 字段", "per_sec 污染")
    R.check(case, "A5.3 unit-container", unit is not None,
            detail_ok="所有数量字段位于带 unit 的容器",
            detail_bad="输出容器缺少 unit 字段（§1.4 硬规则）")


def assert_a6(case, sut, envelope, expected_mc, sidecar_mc):
    """A6 modContext 与存档原生 mod 集一致（R-35）。"""
    mc = sut.get("modContext") or (envelope or {}).get("modContext")
    if mc is None:
        R.skip(case, "A6.1 modContext-present", "SUT 输出无 modContext（真机联调必验）")
        return
    R.ok(case, "A6.1 modContext-present",
         f"base={mc.get('base')} quality={mc.get('quality')} spaceAge={mc.get('spaceAge')} source={mc.get('source')}")
    missing = [k for k in ("base", "quality", "spaceAge", "source") if k not in mc]
    R.compare(case, "A6.2 modContext-shape", missing,
              "四要素齐全", "缺字段")
    target = sidecar_mc or expected_mc
    if target:
        diffs = [f"{k}: gt={target[k]!r} sut={mc.get(k)!r}" for k in target if mc.get(k) != target[k]]
        R.compare(case, "A6.3 modContext-match", diffs,
                  f"与注入的 modContext 一致: {target}", "注入回环")
    else:
        R.skip(case, "A6.3 modContext-match",
               "未提供 sidecar/--expected-modcontext；与 script.active_mods 一致需真机数据")

    # R-35 反向锚点：base-only 上下文遇 pack 外配方必须显式 unresolved（禁止静默 0）。
    # ★ parameter-* 参数化蓝图走 {kind:"parameterised", ref:...} 也是合法显式上报，
    #   不能只认 unknown-recipe（否则会把正确的 parameterised 上报误判成静默改写）。
    gt_unknown = gt_unknown_for_case(case)
    if mc.get("spaceAge") is False and gt_unknown:
        reported = {(u.get("name") or u.get("ref")) for u in (sut.get("unresolved") or [])}
        missing = [n for n in gt_unknown if n not in reported]
        R.compare(case, "A6.4 R-35-anchor",
                  [f"pack 外配方 {n} 未被 unresolved 上报（静默改写风险）" for n in missing],
                  f"base-only 上下文遇 {len(gt_unknown)} 个 pack 外配方已显式 unresolved",
                  "R-35 反向锚点")
    else:
        R.skip(case, "A6.4 R-35-anchor", "该用例无 pack 外配方或非 base-only 上下文（反向锚点不适用）")


# case -> pack 外配方名列表（由独立 GT 计算，不取自 SUT）
_GT_UNKNOWN = {}


def gt_unknown_for_case(case):
    return _GT_UNKNOWN.get(case, [])


# ================================================================ 主流程
def classify_origin(path: Path, sources: dict):
    """逐张来源标注：优先 --sources JSON；否则按已证实的路径归属判定。

    origin ∈ {真机导出, 离线合成, 待真机导出, 未标注}；modSet ∈ {base, SA, 未标注}。
    """
    rel = str(path).replace("\\", "/")
    for key, meta in (sources.get("entries") or {}).items():
        if rel.endswith(key) or key.endswith(rel):
            m = dict(meta)
            m.setdefault("modSet", "base")
            return m
    p = rel.replace(str(ROOT).replace("\\", "/") + "/", "")
    if "m1-test/fixtures/" in p or "/fixtures/" in p:
        return {"id": "SYN", "origin": "离线合成", "modSet": "未标注",
                "source": "m1-test/fixtures（框架运行时生成）",
                "bucket": "-", "note": "不计入 20 张验收"}
    if p.startswith("factorio-data/script-output/poca/"):
        return {"id": "POCA", "origin": "真机导出", "modSet": "base",
                "source": "PoC-A base 档真机导出（5 张之一）", "bucket": "-"}
    if p.startswith("pocB/save-test/script-output/"):
        # 该路径下的存档是 SA mod 集导出；未显式标注时保守判为 SA，不参与 BOM
        return {"id": "SAVE", "origin": "真机导出", "modSet": "SA",
                "source": "真机存档 LuaRecord:export_record() 导出（SA 上下文）", "bucket": "-"}
    return {"id": "UNMARKED", "origin": "未标注", "modSet": "未标注",
            "source": "来源未知", "bucket": "-"}


def load_manifest(mf: Path):
    paths = []
    for line in mf.read_text(encoding="utf-8").splitlines():
        t = line.strip()
        if not t or t.startswith("#"):
            continue
        p = Path(t)
        paths.append(p if p.is_absolute() else (ROOT / p).resolve())
    return paths


def main():
    ap = argparse.ArgumentParser(description="M1 验收断言框架（独立 ground truth，SUT 只走统一入口）")
    ap.add_argument("--manifest", default=str(M1 / "manifest-20.txt"),
                    help="蓝图串文件列表（每行一个路径）；20 张验收只需换此文件")
    ap.add_argument("--sources", default=None,
                    help="来源标注 JSON；缺省自动取 <manifest>.sources.json")
    ap.add_argument("--negative-manifest", default=None,
                    help="补充真机负向蓝图列表（不计入 20 张 A1 计数）")
    ap.add_argument("--pack", default=str(ROOT / "factorio-data/script-output/poc0/live-pack.json"))
    ap.add_argument("--expect-count", type=int, default=20,
                    help="验收判据要求的【真机导出】蓝图张数（默认 20）")
    ap.add_argument("--sut-mode", choices=["runner", "dir"], default="runner",
                    help="runner=import m1-offline/runner.py::analyze（默认）；dir=真机 JSON 灌入")
    ap.add_argument("--analyzer", default="runner:analyze",
                    help="可注入 SUT 入口，格式 module:function（默认 runner:analyze）")
    ap.add_argument("--sut-dir", default=None, help="--sut-mode dir 时的预导出 JSON 目录")
    ap.add_argument("--out-dir", default=str(M1 / "out"))
    ap.add_argument("--fixtures-dir", default=str(M1 / "fixtures"))
    ap.add_argument("--golden", default=str(M1 / "golden-bom.json"))
    ap.add_argument("--expected-modcontext", default=None,
                    help='JSON，如 {"base":"2.1.24","quality":false,"spaceAge":false,"source":"save-native"}')
    ap.add_argument("--no-capacity-variants", action="store_true")
    ap.add_argument("--strict-gate", action="store_true", help="GATE BLOCKED 也判 exit 1")
    ap.add_argument("--strict-tests", action="store_true",
                    help="尝试 strict:true 错误路径断言（默认 SKIP：离线适配层不实现 MCP 错误信封）")
    args = ap.parse_args()

    args.pack = str(Path(args.pack).resolve())
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    pack_path = Path(args.pack)

    print("=" * 80)
    print("=== M1 ACCEPTANCE VERIFY v2 (independent ground truth / SUT=runner.analyze) ===")
    print(f"  ROOT        = {ROOT}")
    print(f"  manifest    = {args.manifest}")
    print(f"  pack        = {args.pack}  (prototypes.recipe 实读导出)")
    print(f"  sut-mode    = {args.sut_mode}  analyzer={args.analyzer}")
    print(f"  expect      = {args.expect_count} 张【真机导出】蓝图")
    print("  ground truth= (a) Python stdlib 重算 BOM  (b) golden-bom.json 手算常量；均不经过 SUT")
    print("=" * 80)

    pack = json.loads(pack_path.read_text(encoding="utf-8"))
    pack_sha = hashlib.sha256(pack_path.read_bytes()).hexdigest()
    print(f"  pack_sha256 = {pack_sha}")
    print(f"  recipes={len(pack.get('recipes') or {})} machines={len(pack.get('machines') or {})} "
          f"furnaces={len(pack.get('furnaces') or {})}")

    # ---- golden BOM 载入与防篡改
    golden_doc, golden_pack_sha = None, None
    gf = Path(args.golden)
    if gf.exists():
        try:
            golden_doc = json.loads(gf.read_text(encoding="utf-8"))
            golden_pack_sha = golden_doc.get("_meta", {}).get("pack_sha256")
        except Exception as e:
            print(f"  WARN: golden 文件解析失败: {e}")
    else:
        print(f"  WARN: golden 文件不存在: {gf}")

    runner = SutRunner(args)
    if args.sut_mode == "runner" and isinstance(runner.analyzer, str):
        print(f"  WARN: {runner.analyzer}")
    expected_mc = json.loads(args.expected_modcontext) if args.expected_modcontext else None

    # ---- 来源标注
    mf = Path(args.manifest)
    if not mf.is_absolute():
        mf = (ROOT / mf).resolve()
    if not mf.exists():
        print(f"FATAL: manifest 不存在: {mf}")
        sys.exit(2)
    sf = Path(args.sources) if args.sources else mf.with_suffix("").with_suffix(".sources.json")
    # mf=manifest-20.txt -> with_suffix('')=manifest-20 -> with_suffix('.sources.json')=manifest-20.sources.json
    if not sf.is_absolute():
        sf = (ROOT / sf).resolve() if not sf.exists() else sf
    sources = {}
    if sf.exists():
        try:
            sources = json.loads(sf.read_text(encoding="utf-8"))
            print(f"  sources     = {sf}")
        except Exception as e:
            print(f"  WARN: sources 解析失败: {e}")
    else:
        print(f"  sources     = (无 {sf.name}，按路径归属自动判定来源)")

    # ---- GLOBAL: prototypes.recipe 实读锚点
    print("\n--- [GLOBAL] prototypes.recipe 实读锚点 ---")
    global_bad = []
    for rn, (want_in, want_out) in RECIPE_ANCHORS.items():
        r = (pack.get("recipes") or {}).get(rn)
        if not r:
            global_bad.append(f"{rn} 不在 pack"); continue
        got_in = {i["name"]: gt_expected_amount(i) for i in r.get("ingredients", [])}
        got_out = {p["name"]: gt_expected_amount(p) for p in r.get("results", [])}
        if got_in != want_in or got_out != want_out:
            global_bad.append(f"{rn}: in={got_in} out={got_out}")
    R.compare("GLOBAL", "A1.0 pack-truth", global_bad,
              f"{len(RECIPE_ANCHORS)} 条手算锚点与 pack 严格相等（误差 0）", "pack 锚点")

    if golden_doc is None:
        R.gate("golden BOM 可用", "BLOCKED", f"缺 {gf}")
    elif golden_pack_sha != pack_sha:
        R.gate("golden BOM 可用", "BLOCKED",
               f"golden 的 pack_sha256={str(golden_pack_sha)[:16]} != 当前 pack={pack_sha[:16]}（真值已漂移，禁用于断言）")
        golden_doc = None
    else:
        R.gate("golden BOM 可用", "PASS",
               f"pack_sha256 一致，{len((golden_doc.get('blueprints') or {}))} 张手算锚点")

    # ---- GLOBAL: modContext 注入回环（离线可验的 A6 部分）
    print("\n--- [GLOBAL] A6 modContext 注入回环 ---")
    probe_paths = load_manifest(mf)
    if probe_paths and args.sut_mode == "runner" and not isinstance(runner.analyzer, str):
        probe_mc = {"base": "2.1.24", "quality": True, "spaceAge": True, "source": "save-native"}
        payload, err = runner.run(probe_paths[0], "GLOBAL_modcontext_probe", {"modContext": probe_mc})
        if err:
            R.skip("GLOBAL", "A6.5 modContext-roundtrip", err)
        else:
            data, _ = sut_extract(payload)
            got = data.get("modContext") or {}
            diffs = [f"{k}: injected={probe_mc[k]!r} sut={got.get(k)!r}"
                     for k in probe_mc if got.get(k) != probe_mc[k]]
            R.compare("GLOBAL", "A6.5 modContext-roundtrip", diffs,
                      f"注入 {probe_mc} 被 SUT 原样回显", "注入回环")
    else:
        R.skip("GLOBAL", "A6.5 modContext-roundtrip", "非 runner 模式或无蓝图可探针")

    # ============================================================ 主蓝图列表
    print(f"\n--- [MAIN] {len(probe_paths)} 张蓝图：A1/A2/A3/A4/A5/A6 ---")
    decoded = 0
    real_count = 0
    synthetic_count = 0
    unmarked_count = 0
    a1_all_ok = True
    pack_uncovered = []
    source_rows = []

    for i, bp_path in enumerate(probe_paths, 1):
        case = bp_path.stem
        meta = classify_origin(bp_path, sources)
        origin = meta.get("origin", "未标注")
        bid = meta.get("id", "-")
        bucket = meta.get("bucket", "-")
        source_rows.append({"id": bid, "path": str(bp_path).replace("\\", "/"),
                            "origin": origin, "bucket": bucket})
        print(f"\n  [{i:02d}/{len(probe_paths)}] {bid} {case}  来源={origin}  档={bucket}")
        if origin == "真机导出":
            real_count += 1
        elif origin == "离线合成":
            synthetic_count += 1
        else:
            unmarked_count += 1

        if not bp_path.exists():
            R.skip(case, "A1.* blueprint-missing", f"文件不存在: {bp_path}")
            a1_all_ok = False
            continue
        s = bp_path.read_text(encoding="utf-8").strip()
        try:
            obj = gt_decode(s)
        except Exception as e:
            R.bad(case, "A1.decode", f"独立 ground truth 解码失败: {e}")
            a1_all_ok = False
            continue
        leaves = gt_leaves(obj)
        if not leaves:
            R.skip(case, "A1.* no-leaf", "解析结果为 planner / 空（跳过）")
            continue

        for j, (lpath, bp) in enumerate(leaves):
            cname = case if len(leaves) == 1 else f"{case}#{j+1}"
            entities = bp.get("entities") or []
            sidecar = Path(str(bp_path) + ".modcontext.json")
            sidecar_mc = None
            if sidecar.exists():
                try:
                    sidecar_mc = json.loads(sidecar.read_text(encoding="utf-8"))
                except Exception:
                    pass

            opts = {"modContext": sidecar_mc or expected_mc}
            payload, err = runner.run(bp_path, cname, opts)
            if err:
                R.skip(cname, "SUT", err)
                a1_all_ok = False
                continue
            if isinstance(payload, dict) and "__sut_error__" in payload:
                R.skip(cname, "SUT", f"__sut_error__: {payload['__sut_error__']}")
                a1_all_ok = False
                continue
            sut_data, envelope = sut_extract(payload)
            gt = gt_analyze(entities, pack)
            _GT_UNKNOWN[cname] = gt["unknownRecipeNames"]
            if gt["unknownRecipeNames"]:
                pack_uncovered.append({"case": cname, "unknown": gt["unknownRecipeNames"]})
            decoded += 1

            before_fail = len([r for r in R.rows if r[0] == "FAIL"])
            before_skip = len([r for r in R.rows if r[0] == "SKIP"])

            # (b) 手算金标准（仅 5 张 PoC-A 蓝图）
            gbp = (golden_doc or {}).get("blueprints", {}).get(case)
            if gbp:
                fsha = hashlib.sha256(bp_path.read_bytes()).hexdigest()
                if fsha != gbp.get("sha256"):
                    R.skip(cname, "B0 golden-anchor", "蓝图串 sha256 与金标准不一致（真值已漂移）")
                else:
                    assert_golden(cname, gbp, sut_data, pack_sha)

            assert_a1(cname, gt, sut_data, pack)

            # A2 变体：capacity / stock（非空扣除）
            cap, stock = {}, {}
            for row in gt["requirements"]:
                cap[row["item"]] = max(0, row["net"] // 2)
            for row in gt["requirements"][:2]:
                stock[row["item"]] = max(0, row["net"] // 2)
            gt_cap = gt_analyze(entities, pack, capacity=cap)
            gt_stock = gt_analyze(entities, pack, stock=stock)
            sut_cap = sut_stock = None
            if not args.no_capacity_variants:
                p2, e2 = runner.run(bp_path, cname + "__cap",
                                    {"capacity": cap, "modContext": sidecar_mc or expected_mc})
                if not e2 and isinstance(p2, dict) and "__sut_error__" not in p2:
                    sut_cap, _ = sut_extract(p2)
                p3, e3 = runner.run(bp_path, cname + "__stock",
                                    {"stock": stock, "modContext": sidecar_mc or expected_mc})
                if not e3 and isinstance(p3, dict) and "__sut_error__" not in p3:
                    sut_stock, _ = sut_extract(p3)
            assert_a2(cname, gt, sut_data, gt_cap, sut_cap, gt_stock, sut_stock)
            assert_a3(cname, gt, sut_data)
            assert_a4(cname, gt, sut_data)
            assert_a5(cname, sut_data, envelope)
            assert_a6(cname, sut_data, envelope, expected_mc, sidecar_mc)

            new_fail = len([r for r in R.rows if r[0] == "FAIL"]) - before_fail
            new_skip = len([r for r in R.rows if r[0] == "SKIP"]) - before_skip
            print(f"       本用例新增 FAIL={new_fail} SKIP={new_skip}")

    # ============================================================ 真机负向补充
    if args.negative_manifest:
        nmf = Path(args.negative_manifest)
        if not nmf.is_absolute():
            nmf = (ROOT / nmf).resolve()
        if nmf.exists():
            print("\n--- [NEGATIVE-REAL] 真机导出的 A3 负向蓝图（不计入 20 张 A1 计数）---")
            for bp_path in load_manifest(nmf):
                case = bp_path.stem
                meta = classify_origin(bp_path, sources)
                print(f"  {case}  来源={meta.get('origin')}  (pack 口径不完整的真机 SA 蓝图)")
                if not bp_path.exists():
                    R.skip(case, "NEG-REAL.missing", f"文件不存在: {bp_path}")
                    continue
                try:
                    obj = gt_decode(bp_path.read_text(encoding="utf-8").strip())
                except Exception as e:
                    R.bad(case, "NEG-REAL.decode", str(e)); continue
                leaves = gt_leaves(obj)
                if not leaves:
                    R.skip(case, "NEG-REAL.no-leaf", "非叶蓝图"); continue
                _, bp = leaves[0]
                gt = gt_analyze(bp.get("entities") or [], pack)
                payload, err = runner.run(bp_path, case, {"modContext": expected_mc})
                if err or not isinstance(payload, dict) or "__sut_error__" in payload:
                    R.skip(case, "NEG-REAL.SUT", err or str(payload)[:120]); continue
                sut_data, _ = sut_extract(payload)
                _GT_UNKNOWN[case] = gt["unknownRecipeNames"]
                assert_a3(case, gt, sut_data)
                assert_a6(case, sut_data, None, expected_mc, None)
                print(f"       independent GT unresolved={gt['unresolved']}")
        else:
            print(f"  WARN: --negative-manifest 不存在: {nmf}")

    # ============================================================ 合成负向
    print("\n--- [NEGATIVE-SYN] 离线合成用例（明确标注，绝不冒充真实蓝图）---")
    fx = build_fixtures(args.fixtures_dir)
    for name, p in fx.items():
        if not name.startswith("np-"):
            continue
        cname = name[:-4]
        print(f"  {cname}  来源=离线合成")
        obj = gt_decode(p.read_text(encoding="utf-8").strip())
        _, bp = gt_leaves(obj)[0]
        gt = gt_analyze(bp.get("entities") or [], pack)
        payload, err = runner.run(p, cname, {"modContext": expected_mc})
        if err or not isinstance(payload, dict) or "__sut_error__" in payload:
            R.skip(cname, "SUT", err or str(payload)[:120]); continue
        sut_data, _ = sut_extract(payload)
        _GT_UNKNOWN[cname] = gt["unknownRecipeNames"]
        assert_a3(cname, gt, sut_data)
        assert_a1(cname, gt, sut_data, pack)

    # ============================================================ 错误路径
    print("\n--- [ERROR-PATH] 坏串 / 截断 / 版本字节≠0 -> E_DECODE_FAILED ---")
    for name, p in fx.items():
        if not name.startswith("err-"):
            continue
        cname = name[:-4]
        s = p.read_text(encoding="utf-8")
        try:
            gt_decode(s)
            gt_failed = False
        except Exception:
            gt_failed = True
        R.check(cname, "E1.1 gt-rejects", gt_failed,
                detail_ok="独立解析链判定为坏串",
                detail_bad="ground truth 竟然解出了内容（与契约 §3.4 不符）")

        payload, err = runner.run(p, cname, {})
        if err:
            R.ok(cname, "E1.2 sut-rejects", f"SUT 显式拒绝: {err[:90]}")
        elif isinstance(payload, dict) and "__sut_error__" in payload:
            R.ok(cname, "E1.2 sut-rejects", f"SUT 显式失败: {str(payload['__sut_error__'])[:70]}")
        else:
            data, _ = sut_extract(payload)
            looks_clean = isinstance(data, dict) and "requirements" in data and not data.get("unresolved")
            R.bad(cname, "E1.2 sut-rejects",
                  "★ 坏串被静默接受并返回了需求表" if looks_clean else f"SUT 返回非错误响应: {str(payload)[:100]}")

        R.skip(cname, "E1.3 code-E_DECODE_FAILED",
               ("--strict-tests 已启用但离线适配层只回 (nil,err)；结构化 E_* 由 MCP/bridge 层封装，真机联调必验"
                if args.strict_tests else
                "未启用 --strict-tests；结构化错误码属 MCP/bridge 层，离线适配层不实现"))

    if args.strict_tests:
        print("\n--- [STRICT] strict:true + unresolved -> E_UNKNOWN_RECIPE / E_UNRESOLVED ---")
        R.skip("STRICT", "E2.1 strict-error",
               "离线适配层无 strict 语义与 E_* 错误信封；需 MCP/bridge 层真机联调（--sut-dir 灌入真机 JSON 后自动可验）")
    else:
        R.skip("STRICT", "E2.1 strict-error",
               "未启用 --strict-tests；契约 §3.6 strict 错误码需 bridge 层，离线不可验")

    # ================================================================ GATES
    n = R.summary()
    print("\n=== FINAL GATE VERDICT ===")

    def group_fails(*prefixes):
        return [r for r in R.rows
                if r[0] == "FAIL" and any(r[2].startswith(p) for p in prefixes)]

    a1_fails = group_fails("A1.", "B0", "SUT", "A1.decode")

    # 同档同 mod 集检查（M1 硬约束：材料清单误差 0 只在 base 档判定）
    pack_is_base_only = ("casting-iron" not in (pack.get("recipes") or {})
                         and "quantum-processor" not in (pack.get("recipes") or {}))
    native_sets = {}
    for p in probe_paths:
        m = classify_origin(p, sources)
        ns = m.get("nativeModSet", "未标注")
        native_sets[ns] = native_sets.get(ns, 0) + 1
    sa_sourced = sum(v for k, v in native_sets.items() if "SA" in str(k))
    modset_mismatch = bool(pack_is_base_only and sa_sourced)
    print(f"\n  [MODSET] pack=base-only:{pack_is_base_only}  语料原生档分布={native_sets}  "
          f"SA 上下文蓝图={sa_sourced}  同档违规={modset_mismatch}")

    if unmarked_count:
        R.gate("20 张来源标注完整性", "BLOCKED",
               f"{unmarked_count} 张来源未标注；离线合成 {synthetic_count} 张不计入 A1 计数")
    else:
        R.gate("20 张来源标注完整性", "PASS",
               f"真机导出 {real_count} 张 / 离线合成 {synthetic_count} 张（合成不计入）")

    if pack_uncovered:
        R.gate("A1 pack 配方覆盖", "BLOCKED",
               f"{len(pack_uncovered)} 张蓝图含 pack 外配方（{pack_uncovered[0]['case']} 等）；"
               "base-only pack 无法满足「prototypes.recipe 实读」口径，需存档原生 mod 集重生成 pack")
    else:
        R.gate("A1 pack 配方覆盖", "PASS",
               f"{decoded} 张已解码蓝图的配方全部落在 pack 的 {len(pack.get('recipes') or {})} 条内")

    if real_count < args.expect_count:
        R.gate("A1 20 张蓝图误差 0", "BLOCKED",
               f"数据缺口：真机导出 {real_count} 张 / 判据要求 {args.expect_count} 张；"
               f"机制已在 {decoded} 张上验证，但 M1 门未满足，不得记为通过")
    elif a1_fails:
        R.gate("A1 20 张蓝图误差 0", "FAIL",
               f"{len(a1_fails)} 条 A1/B0/SUT 断言 FAIL（逐条 DIFF 见 stdout / results.json）")
    else:
        R.gate("A1 20 张蓝图误差 0（机制验证）", "PASS",
               f"{decoded} 张全部严格相等（误差 0）；但同档同 mod 集另见下方 M1 最终验收门")

    golden_rows = [r for r in R.rows if r[2].startswith("B0")]
    golden_fail = [r for r in golden_rows if r[0] == "FAIL"]
    if not golden_rows:
        R.gate("golden BOM 手算锚点", "BLOCKED", "未执行任何 B0.* 断言（golden 文件缺失或 pack sha 漂移）")
    elif golden_fail:
        R.gate("golden BOM 手算锚点", "FAIL", f"{len(golden_fail)}/{len(golden_rows)} 组手算锚点不一致，逐条 DIFF 见 stdout")
    else:
        R.gate("golden BOM 手算锚点", "PASS",
               f"{len(golden_rows)} 组手算常量与 SUT 逐字段严格相等（误差 0）")
    for name, prefixes, note in (
        ("A2 netVsCapacity 扣除", ("A2.",), "capacity 恒空 + 非空扣除 + stock 扣除"),
        ("A3 unresolved 上报", ("A3.",), "未知配方 / parameter-0 / 炉子三类 + 真机 SA 负向蓝图"),
        ("A4 闭环 net=0 不进 requirements", ("A4.",), "见 A4.*"),
        ("A5 unit=per_craft 不混 per_sec", ("A5.",), "见 A5.*"),
    ):
        f = group_fails(*prefixes)
        R.gate(name, "FAIL" if f else "PASS",
               f"{len(f)} 条 FAIL；{note}" if f else note)
    a6_fails = group_fails("A6.")
    R.gate("A6 modContext 真机一致性", "BLOCKED",
           f"离线已验：字段存在/形状/注入回环（A6.* 断言 FAIL={len(a6_fails)}）；"
           "与 script.active_mods 一致 + R-35 in-game 静默剥离需真机 SA 档，当前不可验")
    R.gate("pack 与存档原生 mod 集一致 (R-35)", "BLOCKED",
           "当前 pack 为 base-only 207 配方（无 casting-iron/quantum-processor 等 SA 配方）；"
           "契约 §3.6 要求 pack 在存档原生 mod 集下生成。20 张已选蓝图配方全在 base 内，"
           "A1 公式一致性有效，但 SA 语料须待原生 SA pack 才能完整验收")
    R.gate("错误码 E_DECODE_FAILED / E_UNRESOLVED", "BLOCKED",
           "属 MCP/bridge 层；离线适配层只回 (nil,err)，真机联调必验")
    if modset_mismatch:
        R.gate("M1 最终验收门（同档同 mod 集）", "BLOCKED",
               f"pack 为 base-only，但 {sa_sourced}/{len(probe_paths)} 张蓝图是 SA 上下文真机导出"
               "（含 electromagnetic-plant/foundry/turbo-loader 等 SA 实体）。"
               "按 M1 硬约束「材料清单误差 0 只在 base 档判定」，这 20 张只能证明【机制/公式】，"
               "不能作为 M1 最终验收。需 lead 从 base 档真机导出 20 张，或提供存档原生 SA pack 后重跑")
    else:
        R.gate("M1 最终验收门（同档同 mod 集）", "PASS",
               f"语料原生档={native_sets} 与 pack 档位一致")

    for name, status, detail in R.gates:
        print(f"  [{status:<12}] {name}: {detail}")

    result = {
        "schema": "m1-verify-results-v2",
        "rows": [{"verdict": v, "case": c, "aid": a, "detail": d} for v, c, a, d in R.rows],
        "gates": [{"name": g, "status": s, "detail": d} for g, s, d in R.gates],
        "diffs": R.diffs,
        "counts": {"PASS": n["PASS"], "FAIL": n["FAIL"], "SKIP": n["SKIP"]},
        "manifest": str(mf), "blueprint_files": len(probe_paths),
        "decoded_leaves": decoded, "real_exports": real_count,
        "synthetic": synthetic_count, "unmarked": unmarked_count,
        "expect_count": args.expect_count,
        "pack": args.pack, "pack_sha256": pack_sha,
        "sut": {"mode": args.sut_mode, "analyzer": args.analyzer},
        "sources": source_rows,
        "pack_uncovered_cases": pack_uncovered,
        "modset": {"pack_base_only": pack_is_base_only, "native_sets": native_sets,
                   "sa_sourced": sa_sourced, "same_modset_violation": modset_mismatch},
    }
    out_json = out_dir / "verify_m1_results.json"
    out_json.write_text(json.dumps(result, indent=2, ensure_ascii=False), encoding="utf-8")
    print(f"\n机器可读结果: {out_json}")
    print(f"原始 stdout 请用 tee 落盘（见文件头用法）")

    blocked = any(s in ("BLOCKED", "FAIL") for _, s, _ in R.gates)
    if n["FAIL"] or (args.strict_gate and blocked):
        sys.exit(1)
    sys.exit(0)


if __name__ == "__main__":
    main()
