"""M1 被测对象统一入口（Python 侧，仅标准库）。

给「20 张蓝图材料清单误差 0」验收脚本用：
    from runner import analyze
    table = analyze(bp_string, pack_path="factorio-data/.../live-pack.json")

内部用 subprocess 调 tools/lua524/lua52.exe m1-offline/cli.lua，解析其单行 JSON。
Lua 侧需要 repo 根绝对路径来构造 package.path（见 cli.lua 注释），runner 从
__file__ 推出 REPO_ROOT，因此从任意 cwd 调用都可用。
"""

from __future__ import annotations

import json
import subprocess
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent  # .../poc0-interop
LUA_EXE = REPO_ROOT / "tools/lua524/lua52.exe"
CLI_LUA = REPO_ROOT / "m1-offline/cli.lua"
DEFAULT_PACK = "factorio-data/script-output/poc0/live-pack.json"

# ---- R-33 规范化白名单 -----------------------------------------------------
# cli.json（dkjson）把 Lua 空表编码成 {}，无法区分「空数组」与「空对象」。
# 按契约 §1.2 这本是 MCP 层职责；这里把规范化【前移到 runner】，
# Lua / cli.lua 层未改写序列化（如实记录，见 MAPPING.md）。
#
# 只按契约 §3.6 / pocA/requirement-schema.json 里【已知为数组】的字段做 {} -> []，
# 不递归猜测：items / meta.machinesByRecipe / meta.unattributedMachines 是对象(map)，
# 空 {} 本就是合法值，若转成 [] 会破坏 schema。
_ARRAY_FIELDS_TOP = ("closedLoopItems", "unresolved", "requirements", "outputs")
_ARRAY_FIELDS_META = ("warnings",)
# team-lead 白名单里也点名了 meta.unattributedMachines，但它按 schema 是
# object（机器名 -> 数量），故列入「保持 object」白名单、不动它（如实上报）。
_OBJECT_FIELDS_KEEP = ("unattributedMachines", "machinesByRecipe")


def _normalize(data: dict) -> dict:
    """按已知字段白名单把空 {} 还原成 []；对象字段保持 {}。不递归、不猜测。"""
    for key in _ARRAY_FIELDS_TOP:
        if isinstance(data.get(key), dict) and not data[key]:
            data[key] = []
    meta = data.get("meta")
    if isinstance(meta, dict):
        for key in _ARRAY_FIELDS_META:
            if isinstance(meta.get(key), dict) and not meta[key]:
                meta[key] = []
        # _OBJECT_FIELDS_KEEP 显式不动：空 map 的 {} 是正确编码
    return data


def _resolve(path: str | Path) -> Path:
    p = Path(path)
    return p if p.is_absolute() else REPO_ROOT / p


def analyze(
    bp_string: str,
    pack_path: str = DEFAULT_PACK,
    mod_context: dict | None = None,
    stock: dict | None = None,
    capacity: dict | None = None,
) -> dict:
    """蓝图串 -> 契约 §3.6 camelCase 需求表（dict）。

    bp_string 是蓝图串【内容】（"0"+base64+zlib(JSON)），不是文件路径；
    runner 把它写到临时文件再交给 cli.lua（cli.lua 接口是文件路径）。
    mod_context / stock / capacity 为 None 时不下发（modContext 由适配层填纯 base 缺省）。
    """
    if not isinstance(bp_string, str):
        raise TypeError("bp_string must be the blueprint string content, not a path")
    pack = _resolve(pack_path)

    opts = {}
    if mod_context is not None:
        opts["modContext"] = mod_context
    if stock is not None:
        opts["stock"] = stock
    if capacity is not None:
        opts["capacity"] = capacity

    with tempfile.TemporaryDirectory(prefix="m1cli-") as td:
        tmp = Path(td)
        bp_file = tmp / "blueprint.txt"
        bp_file.write_text(bp_string, encoding="utf-8")
        opts_file = tmp / "opts.json"
        opts_file.write_text(json.dumps(opts), encoding="utf-8")

        cmd = [
            str(LUA_EXE), str(CLI_LUA),
            str(REPO_ROOT), str(bp_file), str(pack), str(opts_file),
        ]
        proc = subprocess.run(
            cmd, capture_output=True, text=True,
            encoding="utf-8", errors="replace",
        )

    if proc.returncode != 0:
        raise RuntimeError(
            "cli.lua exit %d: %s" % (proc.returncode, (proc.stderr or "").strip())
        )
    stdout = (proc.stdout or "").strip()
    if not stdout:
        raise RuntimeError("cli.lua produced no stdout")
    try:
        data = json.loads(stdout)
    except json.JSONDecodeError as exc:
        raise RuntimeError("cli.lua stdout is not JSON: %s; raw=%r" % (exc, stdout[:200]))
    if not isinstance(data, dict):
        raise RuntimeError("cli.lua stdout is not a JSON object: %r" % (stdout[:200],))
    return _normalize(data)


if __name__ == "__main__":
    # 直接跑：python m1-offline/runner.py <blueprint-string-file>
    import sys

    if len(sys.argv) != 2:
        print("usage: python m1-offline/runner.py <blueprint-string-file>", file=sys.stderr)
        raise SystemExit(1)
    print(json.dumps(analyze(Path(sys.argv[1]).read_text(encoding="utf-8")), indent=2))
