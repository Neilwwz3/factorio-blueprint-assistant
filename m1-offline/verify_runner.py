"""M1 runner 自测（Python 标准库，从 poc0-interop 根运行）：
    python m1-offline/verify_runner.py 2>&1 | tee out/m1-runner-verify-stdout.txt

断言：
  1. 对 poca/ 5 张真实蓝图各跑一次 runner.analyze，与 m1-offline/verify.lua 的
     SHAPE 行逐字段一致（unit / 计数 / meta）；requirements 的 item+net 与手算一致。
  2. 回归 verify.lua（536 pass/0 fail）与 pocA/check.lua（87 pass/0 fail）不退化。
  3. R-33：已知数组字段为空时是 list；object 字段（unattributedMachines）保持 dict。
  4. 契约 §3.6 形状：camelCase 存在、snake_case 消除、公式正确、★ net=0 不进 requirements。
  5. cwd 独立性：切到 repo 根之外仍能调 analyze（cli.lua 绝对 package.path 生效）。
  6. R-33 规范化函数单元测试（不递归猜测）。
"""

import json
import os
import re
import subprocess
import sys
from pathlib import Path

import runner

REPO_ROOT = runner.REPO_ROOT
LUA = str(runner.LUA_EXE)
POCA = REPO_ROOT / "factorio-data/script-output/poca"

CASES = [
    "circuits", "fluid-plastic", "product-also-intermediate",
    "three-ingredients", "smelt-circuits",
]

# 手算真值（来自 pocA/check.lua 的 expect_req / 上次 verify.lua 的原始输出）
EXPECT_REQ_NET = {
    "circuits": {"copper-plate": 3, "copper-cable": 3, "iron-plate": 3},
    "fluid-plastic": {"coal": 1, "petroleum-gas": 20},
    "product-also-intermediate": {"copper-plate": 3, "iron-plate": 2},
    "three-ingredients": {"copper-plate": 1, "copper-cable": 1, "iron-plate": 4},
    "smelt-circuits": {"copper-cable": 2, "copper-plate": 2, "iron-plate": 2},
}

SHAPE_RE = re.compile(
    r"^SHAPE\s+(\S+)\s+"
    r"unit=(\S+)\s+"
    r"items=(\d+)\s+requirements=(\d+)\s+outputs=(\d+)\s+"
    r"closedLoopItems=(\d+)\s+unresolved=(\d+)\s+"
    r"meta=\{entityCount=(\d+),machineCount=(\d+),warnings=(\d+)\}"
)

PASS = 0
FAIL = 0


def check(case, name, ok, detail=""):
    global PASS, FAIL
    if ok:
        PASS += 1
    else:
        FAIL += 1
        print("FAIL  %-24s %s  [%s]" % (case, name, detail))


def lua_run(script):
    return subprocess.run(
        [LUA, script], cwd=str(REPO_ROOT), capture_output=True,
        text=True, encoding="utf-8", errors="replace",
    )


print("== M1 runner 自测 ==")
print("REPO_ROOT: %s" % REPO_ROOT)

# ---- 2. 回归 verify.lua / check.lua ---------------------------------------
verify_proc = lua_run("m1-offline/verify.lua")
verify_summary = re.search(r"== verify summary: (\d+) pass, (\d+) fail ==", verify_proc.stdout or "")
check("regression", "verify.lua exit 0", verify_proc.returncode == 0,
      "exit=%s stderr=%s" % (verify_proc.returncode, (verify_proc.stderr or "")[:200]))
check("regression", "verify.lua 536 pass/0 fail",
      bool(verify_summary) and verify_summary.group(1) == "536" and verify_summary.group(2) == "0",
      verify_summary.group(0) if verify_summary else "no summary")
print("verify.lua: %s (exit %d)" % (verify_summary.group(0) if verify_summary else "(no summary)", verify_proc.returncode))

check_proc = lua_run("pocA/check.lua")
check_summary = re.search(r"== check summary: (\d+) pass, (\d+) fail ==", check_proc.stdout or "")
check("regression", "check.lua exit 0", check_proc.returncode == 0)
check("regression", "check.lua 87 pass/0 fail",
      bool(check_summary) and check_summary.group(1) == "87" and check_summary.group(2) == "0",
      check_summary.group(0) if check_summary else "no summary")
print("check.lua:  %s (exit %d)" % (check_summary.group(0) if check_summary else "(no summary)", check_proc.returncode))

# 解析 verify.lua 的 SHAPE 行作为对比真值
shapes = {}
for line in (verify_proc.stdout or "").splitlines():
    m = SHAPE_RE.match(line)
    if m:
        shapes[m.group(1)] = {
            "unit": m.group(2),
            "items": int(m.group(3)), "requirements": int(m.group(4)),
            "outputs": int(m.group(5)), "closedLoopItems": int(m.group(6)),
            "unresolved": int(m.group(7)), "entityCount": int(m.group(8)),
            "machineCount": int(m.group(9)), "warnings": int(m.group(10)),
        }
# verify.lua 共打 7 行 SHAPE（5 张真实蓝图 + circuits+stock 变体 + synthetic-unresolved 合成用例）；
# 这里只要求 5 个被测 case 都在其中，不以总数 5 断言。
check("SHAPE", "all 5 cases have SHAPE lines",
      all(c in shapes for c in CASES),
      "missing: %s" % [c for c in CASES if c not in shapes])
print("SHAPE lines parsed: %d (5 张蓝图 + 2 个变体/合成用例; cases: %s)"
      % (len(shapes), ", ".join(sorted(shapes))))

# ---- 1. 5 张蓝图 runner.analyze vs verify.lua SHAPE ------------------------
for case in CASES:
    bp = (POCA / (case + ".txt")).read_text(encoding="utf-8")
    d = runner.analyze(bp)
    s = shapes.get(case)

    print("\n---- %s : runner.analyze ----" % case)
    print("SHAPE runner %-19s unit=%s items=%d requirements=%d outputs=%d closedLoopItems=%d unresolved=%d meta={entityCount=%s,machineCount=%s,warnings=%d}"
          % (case, d["unit"], len(d["items"]), len(d["requirements"]), len(d["outputs"]),
             len(d["closedLoopItems"]), len(d["unresolved"]),
             d["meta"]["entityCount"], d["meta"]["machineCount"], len(d["meta"]["warnings"])))
    print("requirements: %s" % json.dumps([{ "item": r["item"], "net": r["net"] } for r in d["requirements"]], sort_keys=True))

    if not s:
        check(case, "SHAPE baseline present", False, "missing in verify.lua output")
        continue
    check(case, "unit == per_craft", d["unit"] == "per_craft" and "per_sec" not in str(d))
    check(case, "unit == verify.lua", d["unit"] == s["unit"], "%s vs %s" % (d["unit"], s["unit"]))
    check(case, "items count == SHAPE", len(d["items"]) == s["items"])
    check(case, "requirements count == SHAPE", len(d["requirements"]) == s["requirements"])
    check(case, "outputs count == SHAPE", len(d["outputs"]) == s["outputs"])
    check(case, "closedLoopItems count == SHAPE", len(d["closedLoopItems"]) == s["closedLoopItems"])
    check(case, "unresolved count == SHAPE", len(d["unresolved"]) == s["unresolved"])
    check(case, "meta.entityCount == SHAPE", d["meta"]["entityCount"] == s["entityCount"])
    check(case, "meta.machineCount == SHAPE", d["meta"]["machineCount"] == s["machineCount"])
    check(case, "meta.warnings count == SHAPE", len(d["meta"]["warnings"]) == s["warnings"])

    # requirements 的 item/net 与手算一致
    got_net = {r["item"]: r["net"] for r in d["requirements"]}
    check(case, "requirements item/net == 手算", got_net == EXPECT_REQ_NET[case],
          "got %s want %s" % (got_net, EXPECT_REQ_NET[case]))

    # ---- 3/4. 契约 §3.6 形状 + R-33 --------------------------------------
    for k in ("closedLoopItems", "unresolved", "requirements", "outputs"):
        check(case, "array field %s is list" % k, isinstance(d[k], list), type(d[k]).__name__)
    check(case, "meta.warnings is list", isinstance(d["meta"]["warnings"], list))
    check(case, "meta.unattributedMachines is dict (object)",
          isinstance(d["meta"].get("unattributedMachines"), dict))
    check(case, "meta.machinesByRecipe is dict (object)",
          isinstance(d["meta"].get("machinesByRecipe"), dict))
    check(case, "items is dict (object)", isinstance(d["items"], dict))

    check(case, "meta camelCase", all(k in d["meta"] for k in
          ("entityCount", "machineCount", "machinesByRecipe", "unattributedMachines", "warnings")))
    check(case, "meta no snake_case", not any(k in d["meta"] for k in
          ("entity_count", "machine_count", "machines_by_recipe", "unattributed_machines")))
    check(case, "modContext present", isinstance(d.get("modContext"), dict)
          and d["modContext"].get("base") == "2.1.24")
    check(case, "declared_ports absent", "declared_ports" not in d)

    for name, row in d["items"].items():
        check(case, "item %s camelCase" % name,
              all(k in row for k in ("netVsStock", "netVsCapacity", "closedLoop", "phase", "source")))
        check(case, "item %s no snake" % name,
              not any(k in row for k in ("net_vs_stock", "net_vs_capacity", "closed_loop")))
        check(case, "item %s formula gross" % name, row["gross"] == row["consumed"])
        check(case, "item %s formula net" % name,
              row["net"] == max(0, row["consumed"] - row["produced"]))
        check(case, "item %s netVsStock" % name, row["netVsStock"] == row["net"])
        check(case, "item %s netVsCapacity" % name, row["netVsCapacity"] == row["net"])
        if row["net"] == 0:
            check(case, "★ no req for net=0 %s" % name,
                  name not in {r["item"] for r in d["requirements"]})

    for r in d["requirements"]:
        check(case, "req %s camelCase" % r["item"],
              "netVsStock" in r and "netVsCapacity" in r and "net_vs_stock" not in r)
    for r in d["outputs"]:
        check(case, "out %s phase" % r["item"], r.get("phase") == "item")

# ---- 6. R-33 规范化函数单元测试（不递归猜测）------------------------------
probe = {
    "closedLoopItems": {}, "unresolved": {}, "requirements": {}, "outputs": {},
    "meta": {"warnings": {}, "unattributedMachines": {}, "machinesByRecipe": {}},
    "items": {},
}
norm = runner._normalize(probe)
print("\n---- R-33 _normalize probe ----")
print(json.dumps(norm, sort_keys=True))
for k in ("closedLoopItems", "unresolved", "requirements", "outputs"):
    check("R-33", "%s {} -> []" % k, isinstance(norm[k], list) and len(norm[k]) == 0)
check("R-33", "meta.warnings {} -> []", isinstance(norm["meta"]["warnings"], list))
check("R-33", "meta.unattributedMachines stays {}", isinstance(norm["meta"]["unattributedMachines"], dict))
check("R-33", "meta.machinesByRecipe stays {}", isinstance(norm["meta"]["machinesByRecipe"], dict))
check("R-33", "items (not whitelisted) stays {}", isinstance(norm["items"], dict))

# ---- 可选参数透传：modContext / stock / capacity --------------------------
bp_circuits = (POCA / "circuits.txt").read_text(encoding="utf-8")
mc = {
    "base": "2.1.24", "quality": False, "spaceAge": False,
    "source": "save-native", "note": "runner-opts-probe",
}
d3 = runner.analyze(
    bp_circuits, mod_context=mc,
    stock={"copper-plate": 1, "iron-plate": 5}, capacity={},
)
print("\n---- opts 透传 (modContext/stock/capacity) ----")
print(json.dumps({
    "modContext": d3["modContext"],
    "copper-plate.netVsStock": d3["items"]["copper-plate"]["netVsStock"],
    "iron-plate.netVsStock": d3["items"]["iron-plate"]["netVsStock"],
    "copper-cable.netVsStock": d3["items"]["copper-cable"]["netVsStock"],
}, sort_keys=True))
check("opts", "modContext injected", d3["modContext"].get("note") == "runner-opts-probe")
check("opts", "stock copper-plate netVsStock==2", d3["items"]["copper-plate"]["netVsStock"] == 2)
check("opts", "stock iron-plate netVsStock==0", d3["items"]["iron-plate"]["netVsStock"] == 0)
check("opts", "stock copper-cable netVsStock==3", d3["items"]["copper-cable"]["netVsStock"] == 3)
check("opts", "capacity empty -> netVsCapacity==net",
      d3["items"]["copper-plate"]["netVsCapacity"] == d3["items"]["copper-plate"]["net"])

# ---- 5. cwd 独立性 --------------------------------------------------------
old_cwd = os.getcwd()
try:
    os.chdir(REPO_ROOT.parent)
    d2 = runner.analyze((POCA / "circuits.txt").read_text(encoding="utf-8"))
    check("cwd-independence", "analyze from non-root cwd", d2["unit"] == "per_craft"
          and len(d2["requirements"]) == 3, "unit=%s req=%d" % (d2["unit"], len(d2["requirements"])))
finally:
    os.chdir(old_cwd)
print("cwd-independence: analyze() 从 %s 调用成功" % REPO_ROOT.parent)

print("\n== runner verify summary: %d pass, %d fail ==" % (PASS, FAIL))
sys.exit(0 if FAIL == 0 else 1)
