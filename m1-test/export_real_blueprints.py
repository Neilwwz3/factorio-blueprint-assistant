#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""真机 RCON 导出 20 张蓝图串（供 M1 验收回灌）——【由 team-lead 执行，QA 不跑真机】。

⚠️ 本脚本由 game-qa-engineer-2 编写但**从未在本会话执行**（遵守「不跑 Factorio 真机」红线）。
   执行人 = team-lead。游戏实例、RCON 服务由 lead 启动。

用途：从 M1 目标实例的蓝图库导出 20 张【真机导出】叶蓝图串，生成
  real-export/bp-*.txt、real-export/manifest-real-20.txt、
  real-export/manifest-real-20.sources.json、real-export/session-modcontext.json
然后用回灌命令跑验收：
  python m1-test/verify_m1.py --manifest m1-test/real-export/manifest-real-20.txt \
      --sources m1-test/real-export/manifest-real-20.sources.json \
      --expected-modcontext "$(cat m1-test/real-export/session-modcontext.json)" \
      --expect-count 20 2>&1 | tee m1-test/out/verify_m1_stdout_real.txt

用法：
  python m1-test/export_real_blueprints.py --password <RCON_PASSWORD> \
      [--host 127.0.0.1] [--port 27015] \
      [--write-data "./factorio-data"] \
      [--count 20] [--require-base]
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import sys
import zlib
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
BRIDGE_DIR = ROOT / "bridge"
sys.path.insert(0, str(BRIDGE_DIR))
from bridge import Bridge  # noqa: E402  (bridge/bridge.py)

DEFAULT_WRITE_DATA = r"./factorio-data"


def decode_check(s: str):
    """独立链 0+base64(zlib(JSON))；禁 helpers.decode_string（对蓝图串返回 nil）。"""
    s = (s or "").strip()
    if not s or s[0] != "0":
        raise ValueError("version byte != 0")
    obj = json.loads(zlib.decompress(base64.b64decode(s[1:])))
    if not isinstance(obj.get("blueprint"), dict):
        raise ValueError("not a leaf blueprint (book/planner)")
    return obj["blueprint"]


def bucket(n: int) -> str:
    return "1-10" if n <= 10 else "10-100" if n <= 100 else "100-500" if n <= 500 else "500+"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=27015)
    ap.add_argument("--password", required=True, help="Factorio --rcon-password")
    ap.add_argument("--write-data", default=DEFAULT_WRITE_DATA,
                    help="factorio-data 目录（script-output 的父目录）")
    ap.add_argument("--out-dir", default=str(HERE / "real-export"))
    ap.add_argument("--count", type=int, default=20)
    ap.add_argument("--require-base", action="store_true",
                    help="要求 session_hello 的 modContext.spaceAge=false（M1 硬约束：同档 base）")
    ap.add_argument("--timeout", type=float, default=180.0,
                    help="RCON 读超时（秒）。includeContent:true 冷调用会触发纯 Lua zlib 全量 inflate，"
                         "Bridge 默认 30s 实测不够（M0 门为此加过 --timeout 90），这里留足 180s。")
    ap.add_argument("--min-entities", type=int, default=1,
                    help="排除实体数 < N 的蓝图；0 实体蓝图会被 SUT 拒绝（A1 退化成 SKIP）")
    ap.add_argument("--min-recipes", type=int, default=1,
                    help="排除带 recipe 的实体数 < N 的蓝图；无配方蓝图 BOM 全空，误差 0 是平凡的")
    args = ap.parse_args()

    out = Path(args.out_dir)
    out.mkdir(parents=True, exist_ok=True)
    script_output = Path(args.write_data) / "script-output"

    # ---- 1) 连接 + 会话登记（记录原生 mod 集，R-35 判定依据）
    b = Bridge(args.host, args.port, args.password,
               write_data=args.write_data, inline_payload_content=True,
               timeout=args.timeout)
    b.connect()
    hello = b.call("session_hello", {})
    if not hello.get("ok", True):
        raise RuntimeError("session_hello failed: %r" % hello)
    mc = hello.get("modContext") or (hello.get("data") or {}).get("modContext") or {}
    active = (hello.get("data") or {}).get("activeMods") or {}
    print("session_hello.modContext =", json.dumps(mc, ensure_ascii=False))
    print("session_hello.activeMods =", json.dumps(active, ensure_ascii=False))
    if args.require_base and mc.get("spaceAge") is not False:
        print("!! WARN: 当前实例不是 base 档（spaceAge=%r）。按 M1 硬约束，"
              "材料清单误差 0 只在 base 档判定。" % mc.get("spaceAge"))
    (out / "session-modcontext.json").write_text(
        json.dumps(mc, ensure_ascii=False), encoding="utf-8")

    # ---- 2) 枚举蓝图库（双通道并集，planner 类型必须显式列出）
    lib = b.call("read_blueprint_library", {
        "include": {"library": True, "inventory": True, "cursor": True},
        "recordTypes": ["blueprint", "blueprint-book",
                        "upgrade-planner", "deconstruction-planner"],
        "expandBooks": True,
        "maxDepth": 8,
        "includeContent": True,
    })
    if lib.get("ok") is False:
        raise RuntimeError("read_blueprint_library failed: %r" % lib.get("error"))
    records = (lib.get("data") or {}).get("records") or []
    print("records =", len(records), "counts =", (lib.get("data") or {}).get("counts"))

    # ---- 3) 解析每条记录的蓝图串（inline ≤4KB / file 大 payload）
    candidates = []
    for rec in records:
        if rec.get("type") != "blueprint":
            continue
        rid = rec.get("id")
        pr = rec.get("payloadRef") or {}
        s = None
        if pr.get("kind") == "inline":
            s = pr.get("value")
        elif pr.get("kind") == "file":
            # bridge 已把 bytes/sha256 回填；content 在 inline_payload_content=True 时是 base64
            if pr.get("content"):
                s = base64.b64decode(pr["content"]).decode("utf-8")
            else:
                f = script_output / pr["path"]
                if not f.is_file():
                    raise RuntimeError("payloadRef 文件不存在: %s" % f)
                s = f.read_text(encoding="utf-8")
        if not s:
            # 兜底：逐条 read_blueprint_item
            item = b.call("read_blueprint_item",
                          {"ref": {"kind": "library-id", "id": rid},
                           "includeContent": True})
            d = item.get("data") or {}
            pr2 = d.get("payloadRef") or {}
            if pr2.get("kind") == "inline":
                s = pr2.get("value")
            elif pr2.get("kind") == "file":
                s = (script_output / pr2["path"]).read_text(encoding="utf-8")
        if not s:
            print("  SKIP no payload:", rid, rec.get("label"))
            continue
        try:
            bp = decode_check(s)
        except Exception as e:
            print("  SKIP bad string:", rid, str(e)[:80])
            continue
        ents = bp.get("entities") or []
        n = len(ents)
        nr = sum(1 for e in ents if e.get("recipe"))
        # 0 实体蓝图会被 SUT 拒绝（SKIP）；无配方蓝图 BOM 平凡为空，误差 0 没有信息量。
        if n < args.min_entities or nr < args.min_recipes:
            continue
        candidates.append({
            "id": rid, "label": rec.get("label") or "", "source": rec.get("source"),
            "path": rec.get("path"), "entityCount": n, "recipeCount": nr, "bucket": bucket(n),
            "string": s.strip(),
            "sha256": hashlib.sha256(s.strip().encode("utf-8")).hexdigest(),
            "payloadKind": (rec.get("payloadRef") or {}).get("kind"),
        })
    print("leaf blueprint candidates =", len(candidates))

    # ---- 4) 按规模档分层抽 20 张（1-10/10-100/100-500/500+ 尽量都覆盖）
    by_bucket = defaultdict(list)
    for c in candidates:
        by_bucket[c["bucket"]].append(c)
    for k in by_bucket:
        by_bucket[k].sort(key=lambda c: c["entityCount"])
    order = ["1-10", "10-100", "100-500", "500+"]
    picked, idx = [], {k: 0 for k in order}
    while len(picked) < args.count and any(idx[k] < len(by_bucket[k]) for k in order):
        for k in order:
            if idx[k] < len(by_bucket[k]) and len(picked) < args.count:
                picked.append(by_bucket[k][idx[k]])
                idx[k] += 1
    if len(picked) < args.count:
        raise RuntimeError("可用叶蓝图不足 %d 张（只有 %d 张）" % (args.count, len(picked)))

    # ---- 5) 落盘 20 张 + manifest + sources + 证据
    manifest_lines = ["# 由 export_real_blueprints.py 从真机 RCON 导出的 %d 张叶蓝图" % len(picked)]
    sources = {"schema": "m1-blueprint-sources-v1",
               "purpose": "真机导出 20 张（lead 执行 export_real_blueprints.py 生成）",
               "entries": {}}
    for i, c in enumerate(picked, 1):
        fname = "bp-%02d.txt" % i
        (out / fname).write_text(c["string"], encoding="utf-8")
        rel = "%s/%s" % (out.relative_to(ROOT).as_posix(), fname)
        manifest_lines.append(rel)
        sources["entries"][rel] = {
            "id": "R-%02d" % i, "origin": "真机导出",
            "source": "M1 目标实例 read_blueprint_library / read_blueprint_item（RCON）",
            "exportMethod": "payloadRef.kind=%s, record id=%s" % (c["payloadKind"], c["id"]),
            "nativeModSet": "base-only" if mc.get("spaceAge") is False else "SA/modded",
            "bucket": c["bucket"], "entities": c["entityCount"],
            "label": c["label"], "sha256": c["sha256"],
            "recipeCoverage": "unknown", "golden": None,
            "role": "M1 A1 验收语料",
        }
        print("  [%02d] %-10s entities=%-6s id=%s label=%r" %
              (i, c["bucket"], c["entityCount"], c["id"], c["label"][:24]))
    (out / "manifest-real-20.txt").write_text("\n".join(manifest_lines) + "\n", encoding="utf-8")
    (out / "manifest-real-20.sources.json").write_text(
        json.dumps(sources, indent=2, ensure_ascii=False), encoding="utf-8")

    print("\n导出完成：%s" % out)
    print("分发：%s" % {k: sum(1 for c in picked if c["bucket"] == k) for k in order})
    print("下一步（回灌验收）：")
    print('  python m1-test/verify_m1.py --manifest m1-test/real-export/manifest-real-20.txt \\')
    print('      --sources m1-test/real-export/manifest-real-20.sources.json \\')
    print('      --expected-modcontext "$(cat m1-test/real-export/session-modcontext.json)" \\')
    print('      --expect-count 20 2>&1 | tee m1-test/out/verify_m1_stdout_real.txt')
    b.close()


if __name__ == "__main__":
    main()
