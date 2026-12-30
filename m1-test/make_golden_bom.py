#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""生成 M1 A1 的「手算 BOM 金标准」golden-bom.json（独立 ground truth 的第二条路径）。

与 verify_m1.py 的 gt_analyze() 并列但实现完全不同：
  - 本脚本用 collections.Counter 直接从蓝图串解码出的 recipe 多重集出发，
    逐条查 pack.recipes[name].ingredients / results 求和；
  - verify_m1.py 的 gt_analyze() 是逐实体流式累加。
两者都不调用 SUT（runner.analyze / pocA/requirement.lua / 适配层）来产生期望值。

数据来源（硬约束）：
  - 蓝图串：factorio-data/script-output/poca/*.txt（5 张真机导出）
  - 配方真值：factorio-data/script-output/poc0/live-pack.json
               （游戏内 prototypes.recipe 实读导出，207 条配方）
  - 解码链：0 + base64(zlib(JSON))，与 pocA/crosscheck.py 相同的 Python stdlib 链

用法（从 poc0-interop 根）：
  python m1-test/make_golden_bom.py
产物：m1-test/golden-bom.json（含 pack_sha256 / 每张蓝图 sha256，供篡改检测）
"""
from __future__ import annotations

import base64
import collections
import hashlib
import json
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PACK = ROOT / "factorio-data/script-output/poc0/live-pack.json"
POCA = ROOT / "factorio-data/script-output/poca"
OUT = ROOT / "m1-test/golden-bom.json"

# 只列 5 张真实蓝图串；report.txt / summary.txt 是报告不是蓝图串，绝不纳入
NAMES = [
    "circuits",
    "fluid-plastic",
    "product-also-intermediate",
    "three-ingredients",
    "smelt-circuits",
]


def decode(path: Path):
    s = path.read_text(encoding="utf-8").strip()
    assert s and s[0] == "0", f"{path}: version byte != 0"
    return json.loads(zlib.decompress(base64.b64decode(s[1:])))


def amount(entry: dict):
    """契约 §3.6 expected_amount：amount / (min+max)/2 / probability。"""
    a = entry.get("amount")
    if a is None and "amount_min" in entry:
        a = (entry["amount_min"] + entry.get("amount_max", entry["amount_min"])) / 2
    if a is None:
        a = 1
    if entry.get("probability") is not None:
        a = a * entry["probability"]
    return a


def main():
    pack = json.loads(PACK.read_text(encoding="utf-8"))
    recipes = pack["recipes"]
    crafters = set(pack.get("machines") or {}) | set(pack.get("furnaces") or {})

    gold = {
        "_meta": {
            "pack": str(PACK).replace("\\", "/"),
            "pack_sha256": hashlib.sha256(PACK.read_bytes()).hexdigest(),
            "recipe_count": len(recipes),
            "provenance": (
                "hand-computed BOM: decode 5 real blueprint strings with Python stdlib "
                "(0+base64+zlib+JSON), sum recipes[].ingredients/results from live-pack.json "
                "(in-game prototypes.recipe export). SUT is NEVER used to produce expected values."
            ),
        },
        "blueprints": {},
    }

    for name in NAMES:
        f = POCA / (name + ".txt")
        obj = decode(f)
        ents = obj["blueprint"]["entities"]

        recipe_counts = collections.Counter(e["recipe"] for e in ents if "recipe" in e)
        consumed = collections.Counter()
        produced = collections.Counter()
        for rname, n in recipe_counts.items():
            r = recipes[rname]  # 5 张 PoC-A 蓝图的配方必须全部在 pack 内；缺则直接抛错
            for ing in r.get("ingredients") or []:
                consumed[ing["name"]] += n * amount(ing)
            for prod in r.get("results") or []:
                produced[prod["name"]] += n * amount(prod)

        unattributed = collections.Counter(
            e["name"] for e in ents
            if "recipe" not in e and e.get("name") in crafters
        )

        items = {}
        for k in sorted(set(consumed) | set(produced)):
            c, p = consumed[k], produced[k]
            net = max(0, c - p)
            items[k] = {
                "consumed": c, "produced": p, "gross": c, "net": net,
                "netVsStock": net, "netVsCapacity": net,
                "role": "intermediate" if (c > 0 and p > 0) else ("input" if c > 0 else "output"),
                "closedLoop": c > 0 and p > 0,
                "balanced": c > 0 and p > 0 and c == p,
            }

        requirements = [
            {"item": k, "gross": v["gross"], "net": v["net"],
             "netVsStock": v["netVsStock"], "netVsCapacity": v["netVsCapacity"]}
            for k, v in sorted(items.items()) if v["net"] > 0
        ]
        outputs = [
            {"item": k, "surplus": v["produced"] - v["consumed"]}
            for k, v in sorted(items.items()) if v["produced"] - v["consumed"] > 0
        ]
        closed_loop_items = [
            {"item": k, "consumed": v["consumed"], "produced": v["produced"],
             "balanced": v["balanced"]}
            for k, v in sorted(items.items()) if v["closedLoop"]
        ]

        gold["blueprints"][name] = {
            "sha256": hashlib.sha256(f.read_bytes()).hexdigest(),
            "entityCount": len(ents),
            "machineCount": sum(recipe_counts.values()),
            "machinesByRecipe": dict(recipe_counts),
            "unattributedMachines": dict(unattributed),
            "items": items,
            "requirements": requirements,
            "outputs": outputs,
            "closedLoopItems": closed_loop_items,
            "unresolved": [],
        }

    OUT.write_text(json.dumps(gold, indent=1, ensure_ascii=False), encoding="utf-8")
    print(f"written {OUT}")
    print(f"pack_sha256 = {gold['_meta']['pack_sha256']}")
    for n, v in gold["blueprints"].items():
        print(f"  {n:<32} entities={v['entityCount']:<5} machines={v['machineCount']:<4} "
              f"requirements={len(v['requirements'])} outputs={len(v['outputs'])} "
              f"closedLoopItems={len(v['closedLoopItems'])} "
              f"unattributed={v['unattributedMachines']}")


if __name__ == "__main__":
    main()
