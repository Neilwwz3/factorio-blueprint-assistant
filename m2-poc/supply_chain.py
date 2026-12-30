#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""M2-PoC-A：供应链递归展开（离线，复用 live-pack.json）。

蓝图助手的第一步：给定一个目标物品（如 processing-unit），从 pack 的 recipes
递归展开到原材料，输出：
  1) 子工厂树（每节点 = 物品 + 生产它的配方 + 子依赖）
  2) 摊平的原材料需求（产出 1 单位目标所需的净原料）
  3) 资源方案：raw resource 列出 resource 实体；中间品若有多个生产配方则列出替代路线

纯 Python，不依赖 Factorio。复用 factorio-data/script-output/poc0/live-pack.json。

用法：
  python m2-poc/supply_chain.py --target processing-unit
  python m2-poc/supply_chain.py --target advanced-circuit --target electric-engine-unit
"""
from __future__ import annotations

import argparse
import json
import os
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
PACK = os.path.join(ROOT, "factorio-data", "script-output", "poc0", "live-pack.json")

# 不向下递归的“终态”物品：流体/物品若本身就是资源（pumpjack / 矿机挖出）则作叶子。
_visited_guard = 64  # 防环（同一物品在同一分支递归深度上限）

# 流体源（离岸泵直接产出，非矿采、无配方）：成本视为 0 的叶子。
FLUID_SOURCES = {"water", "steam"}


def load_pack():
    p = json.load(open(PACK, encoding="utf-8"))
    return p


def is_aux_recipe(rname, r):
    """桶装 / 拆桶 / 回收 / 参数配方都不是“正向生产”，供应链展开必须排除，否则成环。"""
    n = rname.lower()
    if "barrel" in n or n.startswith("empty-") or n.startswith("fill-"):
        return True
    if "recycling" in n:
        return True
    cats = r.get("categories") or []
    if any("recycling" in str(c).lower() for c in cats):
        return True
    return False


def build_index(pack):
    # product -> list of (recipe_name, result_amount, type)；排除桶装/回收/参数等辅助配方
    prod = defaultdict(list)
    for rname, r in pack["recipes"].items():
        if is_aux_recipe(rname, r):
            continue
        for res in r.get("results") or []:
            amt = res.get("amount")
            if amt is None:
                lo, hi = res.get("amount_min"), res.get("amount_max")
                amt = ((lo or 0) + (hi or 0)) / 2.0
            amt = amt * (res.get("probability") or 1)
            if amt and amt > 0:
                prod[res["name"]].append((rname, amt, res.get("type")))
    return prod


def pick_recipe(pack, prod, item):
    cands = prod.get(item, [])
    if not cands:
        return None
    # 选产出 X 量最大、配料最少的“正向”配方；处理副产品（如铀）时取唯一配方即可
    best = None
    for rname, amt, _t in cands:
        r = pack["recipes"][rname]
        ning = len([i for i in (r.get("ingredients") or [])])
        score = (amt, -ning)
        if best is None or score > best[0]:
            best = (score, rname, amt)
    return best[1], best[2]


def expand(pack, prod, resources, item, depth=0, path=None):
    path = path or []
    if item in path:  # 真环（应为空，辅助配方已排除）
        return {"item": item, "cycle": True, "children": []}
    if depth > _visited_guard:
        return {"item": item, "cycle": True, "children": []}
    node = {"item": item, "depth": depth}
    if item in resources:
        node["kind"] = "resource"
        node["resource_entity"] = item
        node["children"] = []
        return node
    if item in FLUID_SOURCES:
        node["kind"] = "fluid-source"
        node["resource_entity"] = item
        node["children"] = []
        return node
    picked = pick_recipe(pack, prod, item)
    if picked is None:
        node["kind"] = "unknown"
        node["children"] = []
        return node
    rname, out_amt = picked
    r = pack["recipes"][rname]
    node["kind"] = "recipe"
    node["recipe"] = rname
    node["makes"] = out_amt
    children = []
    for ing in (r.get("ingredients") or []):
        amt = ing.get("amount")
        if amt is None:
            lo, hi = ing.get("amount_min"), ing.get("amount_max")
            amt = ((lo or 0) + (hi or 0)) / 2.0
        amt = amt * (ing.get("probability") or 1)
        if not amt or amt <= 0:
            continue
        sub = expand(pack, prod, resources, ing["name"], depth + 1, path + [item])
        sub["need"] = amt
        children.append(sub)
    node["children"] = children
    return node


def flatten(tree, per_target=1.0, acc=None):
    """摊平：产出 1 单位目标所需的净原料（按 makes 比例折算）。"""
    acc = acc if acc is not None else defaultdict(float)
    kind = tree.get("kind")
    if kind == "resource":
        acc[tree["item"]] += per_target
        return acc
    if kind == "recipe":
        # 该配方产出 makes 单位目标物品；要 1 单位，需 1/makes 批
        batch = per_target / (tree.get("makes") or 1)
        for c in tree.get("children") or []:
            flatten(c, batch * (c.get("need") or 0), acc)
    return acc


def resource_options(pack, prod, resources, item):
    """中间品若有多个生产配方，列出替代路线（资源方案的一部分）。"""
    out = []
    for rname, amt, _t in prod.get(item, []):
        r = pack["recipes"][rname]
        ings = [(i["name"], i.get("amount") or ((i.get("amount_min",0)+i.get("amount_max",0))/2.0)) for i in (r.get("ingredients") or [])]
        out.append({"recipe": rname, "out": round(amt, 3), "ingredients": ings})
    return out


def print_tree(node, indent=0):
    pad = "  " * indent
    if node.get("kind") == "resource":
        print("%s• %s  [RAW resource: %s]" % (pad, node["item"], node.get("resource_entity")))
    elif node.get("kind") == "fluid-source":
        print("%s≈ %s  [fluid source (pump), 成本≈0]" % (pad, node["item"]))
    elif node.get("kind") == "recipe":
        print("%s▸ %s  (recipe=%s, makes=%.3f)" % (pad, node["item"], node["recipe"], node.get("makes", 0)))
    elif node.get("kind") == "unknown":
        print("%s? %s  [NO RECIPE / 未知]" % (pad, node["item"]))
    elif node.get("cycle"):
        print("%s⟳ %s  [CYCLE]" % (pad, node["item"]))
    for c in node.get("children") or []:
        print_tree(c, indent + 1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--target", action="append", default=[], required=True)
    ap.add_argument("--pack", default=PACK)
    args = ap.parse_args()

    pack = load_pack()
    prod = build_index(pack)
    resources = set(pack.get("resources", {}).keys())
    print("pack recipes=%d resources=%d" % (len(pack["recipes"]), len(resources)))

    for t in args.target:
        print("\n" + "=" * 60)
        print("TARGET: %s" % t)
        tree = expand(pack, prod, resources, t)
        print("--- 子工厂树 ---")
        print_tree(tree)
        print("--- 净原料需求（产 1 单位 %s）---" % t)
        flat = flatten(tree)
        for k, v in sorted(flat.items(), key=lambda kv: -kv[1]):
            tag = "  [RAW]" if k in resources else "  [intermediate-unresolved?]"
            print("  %-28s %.3f%s" % (k, v, tag))
        ro = resource_options(pack, prod, resources, t)
        if len(ro) > 1:
            print("--- 资源方案：%s 的 %d 条生产路线 ---" % (t, len(ro)))
            for o in ro:
                print("  route %s (out=%.3f): %s" % (o["recipe"], o["out"], o["ingredients"]))


if __name__ == "__main__":
    main()
