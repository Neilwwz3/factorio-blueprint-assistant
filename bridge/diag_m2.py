"""M2 real-machine integration test for derive_supply_chain.

Run from a Factorio RCON server started in the SAME shell invocation:

  factorio.exe --start-server factorio-data/saves/m0-base.zip --rcon-port 27015 \
      --rcon-password <RCON_PASSWORD> --config config/config.ini \
      --mod-directory m1-mods --server-settings config/server-settings.json &
  FPID=$!
  sleep 8
  python bridge/diag_m2.py --target processing-unit --target advanced-circuit 2>&1 | tee bridge/m2-<tag>.out
  kill -9 $FPID; taskkill //IM factorio.exe //F

This script only connects to an already-running server; it never launches Factorio.
It proves the M2 tool returns a correct supply-chain tree + net raw demand through the
real remote interface (source = runtime:prototypes).
"""
import argparse
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from bridge import Bridge  # noqa: E402

HOST, PORT = "127.0.0.1", 27015


def emit(tag, value):
    print("[%s] %s" % (tag, value), flush=True)


def _print_tree(node, depth=0):
    pad = "  " * depth
    if not isinstance(node, dict):
        return
    kind = node.get("kind")
    item = node.get("item")
    need = node.get("need")
    need_s = (" need=%.3f" % need) if isinstance(need, (int, float)) else ""
    if kind == "recipe":
        m = node.get("machineType")
        mcs = (" machine=%s cs=%.2f x%.3f" % (m, node.get("craftingSpeed", 0),
              node.get("machines", 0))) if m else " [NO MACHINE]"
        cred = " [CREDITED]" if node.get("credited") else ""
        emit("tree", "%s▸ %s  (recipe=%s makes=%.3f t=%.2f rate=%.4f%s%s%s)"
             % (pad, item, node.get("recipe"), node.get("makes", 0),
                node.get("time", 0), node.get("rate", 0), need_s, mcs, cred))
        for p in (node.get("products") or []):
            flag = "MAIN" if p.get("isMain") else "side"
            emit("tree", "%s    · %s [%s] amount=%.3f rate=%.4f"
                 % (pad, p.get("name"), flag, p.get("amount", 0), p.get("rate", 0)))
    elif kind == "resource":
        emit("tree", "%s• %s  [RAW resource]%s" % (pad, item, need_s))
    elif kind == "fluid-source":
        emit("tree", "%s≈ %s  [fluid source (pump), cost~0]%s" % (pad, item, need_s))
    elif kind == "unknown":
        emit("tree", "%s? %s  [NO RECIPE / unknown]%s" % (pad, item, need_s))
    elif kind == "cycle":
        emit("tree", "%s⟳ %s  [CYCLE/truncated]%s" % (pad, item, need_s))
    else:
        emit("tree", "%s· %s  [%s]%s" % (pad, item, kind, need_s))
    for c in node.get("children") or []:
        _print_tree(c, depth + 1)


def _machine_stats(node, acc):
    """acc = [recipe_nodes, assigned, unassigned_names]"""
    if not isinstance(node, dict):
        return
    if node.get("kind") == "recipe":
        acc[0] += 1
        if node.get("machineType"):
            acc[1] += 1
        else:
            acc[2].append(node.get("item"))
    for c in node.get("children") or []:
        _machine_stats(c, acc)


def main():
    ap = argparse.ArgumentParser(description="M2 derive_supply_chain live test")
    ap.add_argument("--host", default=HOST)
    ap.add_argument("--port", type=int, default=PORT)
    ap.add_argument("--password", required=True)
    ap.add_argument("--write-data", default=None)
    ap.add_argument("--target", action="append", default=[])
    ap.add_argument("--max-depth", type=int, default=64)
    ap.add_argument("--timeout", type=float, default=60.0)
    ap.add_argument("--tag", default="m2")
    args = ap.parse_args()

    if not args.target:
        args.target = ["processing-unit"]

    bridge = Bridge(args.host, args.port, args.password,
                    write_data=args.write_data, timeout=args.timeout)

    # ---- connect with retry (server may still be booting) ----------
    emit("m2", "connecting to %s:%d ..." % (args.host, args.port))
    connected = False
    for attempt in range(40):
        try:
            bridge.connect()
            connected = True
            break
        except Exception as e:  # noqa: BLE001
            time.sleep(1.0)
            if attempt % 5 == 4:
                emit("m2", "  retry %d: %r" % (attempt + 1, e))
    if not connected:
        emit("m2", "FAIL: could not connect to RCON server")
        sys.exit(1)
    emit("m2", "connected")

    # ---- session_hello --------------------------------------------
    hello = bridge.call("session_hello", {})
    if hello.get("ok") is not True:
        emit("m2", "FAIL: session_hello ok != true: %r" % hello)
        sys.exit(1)
    hd = hello.get("data") or {}
    emit("m2", "factorioVersion=%s build=%s spaceAge=%s"
         % (hd.get("factorioVersion"), hd.get("build"),
            (hd.get("modContext") or {}).get("spaceAge")))
    emit("m2", "activeMods=%s" % json.dumps(hd.get("activeMods")))

    # ---- derive_supply_chain --------------------------------------
    params = {"targets": args.target, "maxDepth": args.max_depth}
    res = bridge.call("derive_supply_chain", params)
    emit("m2", "derive_supply_chain ok=%s" % res.get("ok"))
    if res.get("ok") is not True:
        emit("m2", "FAIL: derive_supply_chain error: %s"
             % json.dumps(res.get("error")))
        sys.exit(1)

    data = res.get("data") or {}
    emit("m2", "source=%s" % data.get("source"))
    chains = data.get("chains") or []
    emit("m2", "chains=%d" % len(chains))

    tree_ok = True
    raw_ok = True
    for it in chains:
        tgt = it.get("target")
        emit("m2", "==== TARGET: %s ====" % tgt)
        emit("m2", "-- supply-chain tree --")
        _print_tree(it.get("tree"))
        emit("m2", "-- net raw demand (per 1 unit) --")
        net = it.get("netRaw") or []
        for r in net:
            emit("m2", "  %-28s %10.3f  [%s]" % (r.get("name"), r.get("amount", 0), r.get("kind")))
        emit("m2", "-- alternative routes --")
        for route in (it.get("routes") or []):
            alts = route.get("alternatives") or []
            emit("m2", "  %s: %d routes" % (route.get("item"), len(alts)))
            for a in alts:
                emit("m2", "      %s (out=%.3f)" % (a.get("recipe"), a.get("out")))
        emit("m2", "-- machine mix (machines to sustain 1 %s/sec) --" % tgt)
        mix = it.get("machineMix") or {}
        if mix:
            for mt, cnt in sorted(mix.items(), key=lambda kv: -kv[1]):
                emit("m2", "  %-28s %10.3f" % (mt, cnt))
        else:
            emit("m2", "  (none assigned)")
        # assertions
        if not net:
            emit("m2", "WARN: %s net raw empty" % tgt)
            raw_ok = False
        if (it.get("tree") or {}).get("kind") in (None, "unknown"):
            emit("m2", "WARN: %s tree unresolved" % tgt)
            tree_ok = False
        mstat = [0, 0, []]
        _machine_stats(it.get("tree"), mstat)
        emit("m2", "machine assignment: %d recipe-nodes, %d assigned, %d unassigned"
             % (mstat[0], mstat[1], len(mstat[2])))
        if mstat[0] > 0 and mstat[1] == 0:
            emit("m2", "WARN: %s no recipe node got a machine (machine index broken?)" % tgt)
            tree_ok = False

        # ---- M2.5 byproducts / void accounting ----
        emit("m2", "-- byproducts / void (M2.5) --")
        for b in (it.get("byproducts") or []):
            emit("m2", "  %-28s rate=%.4f consumed=%.4f used=%.4f voided=%.4f [%s]"
                 % (b.get("name"), b.get("rate", 0), b.get("consumed", 0),
                    b.get("used", 0), b.get("voided", 0), b.get("type")))
            if b.get("voided", 0) < -1e-6:
                emit("m2", "WARN: %s negative voided" % b.get("name"))
                raw_ok = False
            if b.get("used", 0) > b.get("rate", 0) + 1e-6:
                emit("m2", "WARN: %s used>rate" % b.get("name"))
                raw_ok = False

    out_path = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                            "m2-%s.json" % args.tag)
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(res, f, indent=2, ensure_ascii=False)
    emit("m2", "full JSON written -> %s" % out_path)

    verdict = (tree_ok and raw_ok and data.get("source") == "runtime:prototypes"
               and len(chains) == len(args.target))
    if verdict:
        emit("m2", "M2 LIVE TEST: PASS")
        sys.exit(0)
    else:
        emit("m2", "M2 LIVE TEST: FAIL")
        sys.exit(1)


if __name__ == "__main__":
    main()
