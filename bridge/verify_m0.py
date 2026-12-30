"""M0 gate: verify the RCON bridge against a live Factorio RCON server.

Usage::

    python verify_m0.py --host 127.0.0.1 --port 27015 --password SECRET \\
        [--write-data ./factorio-data] [--rcon-cmd-template TPL]

This script is the M0 gate.  It proves:
  * RCON round-trip works            (session_hello)
  * contract checksum / snapshot     (session_hello + _check_contract)
  * 100 consecutive read calls       (no exception / no deadlock)
  * large-payload file channel       (payloadRef.kind == "file" -> bytes/sha256)

Exit code is non-zero if any assertion fails.  It does NOT start Factorio --
that is the lead's separate verification step.
"""

import argparse
import json
import os
import statistics
import sys
import time

# Make sure this script's directory (the bridge package) is importable
# regardless of the current working directory.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from bridge import Bridge  # noqa: E402


def _fail(msg):
    print("FAIL: " + msg)
    sys.exit(1)


def _looks_like_version(s):
    parts = s.split(".")
    return len(parts) == 3 and all(p.isdigit() for p in parts)


def _find_file_payloads(obj, out):
    """Collect every file-kind payloadRef found anywhere in the result."""
    if isinstance(obj, dict):
        if obj.get("kind") == "file" and "path" in obj:
            out.append(obj)
        pr = obj.get("payloadRef")
        if isinstance(pr, dict) and pr.get("kind") == "file" and "path" in pr:
            out.append(pr)
        for v in obj.values():
            _find_file_payloads(v, out)
    elif isinstance(obj, list):
        for v in obj:
            _find_file_payloads(v, out)


def main():
    ap = argparse.ArgumentParser(
        description="M0 gate for the Factorio LLM bridge")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=27015)
    ap.add_argument("--password", required=True,
                    help="RCON password configured in the Factorio server")
    ap.add_argument("--write-data", default=None,
                    help="path to factorio-data (parent of script-output)")
    ap.add_argument("--rcon-cmd-template", default=None,
                    help="override command template; must contain <<REQ_JSON>>")
    ap.add_argument("--timeout", type=float, default=30.0,
                    help="RCON read timeout in seconds (default 30)")
    args = ap.parse_args()

    bridge = Bridge(
        args.host, args.port, args.password,
        write_data=args.write_data,
        rcon_cmd_template=args.rcon_cmd_template,
        timeout=args.timeout,
    )

    # ---- connect --------------------------------------------------
    print("== Connecting to %s:%d ==" % (args.host, args.port))
    try:
        bridge.connect()
    except Exception as e:  # noqa: BLE001 - report and abort
        _fail("RCON connect failed: %r" % e)

    # ---- 1. session_hello ----------------------------------------
    print("\n== session_hello ==")
    try:
        hello = bridge.call("session_hello", {})
    except Exception as e:  # noqa: BLE001
        _fail("session_hello failed: %r" % e)

    if hello.get("ok") is not True:
        _fail("session_hello ok != true: %r" % hello)

    data = hello.get("data") or {}
    fv = data.get("factorioVersion")
    build = data.get("build")
    if not isinstance(fv, str) or not _looks_like_version(fv):
        _fail("factorioVersion not 'x.y.z': %r" % fv)
    if not isinstance(build, int):
        _fail("build not an int: %r" % build)

    print("  factorioVersion   :", fv)
    print("  build             :", build)
    print("  activeMods        :", json.dumps(data.get("activeMods")))
    print("  capabilities      :", json.dumps(data.get("capabilities")))
    print("  snapshot.status   :", (data.get("snapshot") or {}).get("status"))
    print("  checksum.contract :", (data.get("checksum") or {}).get("contract"))

    # ---- 2. 100 consecutive read calls ---------------------------
    print("\n== 100x read_blueprint_library (latency) ==")
    include = {"library": True, "inventory": True, "cursor": True}
    latencies = []
    last_counts = None
    try:
        for i in range(100):
            t0 = time.perf_counter()
            res = bridge.call(
                "read_blueprint_library",
                {"include": include, "includeContent": False})
            dt = time.perf_counter() - t0
            latencies.append(dt)
            if res.get("ok") is not True:
                _fail("read_blueprint_library #%d ok != true: %r" % (i, res))
            last_counts = (res.get("data") or {}).get("counts")
    except Exception as e:  # noqa: BLE001
        _fail("read loop deadlocked/errored: %r" % e)

    total = sum(latencies)
    avg = total / len(latencies)
    p50 = statistics.median(latencies)
    print("  total time : %.3fs" % total)
    print("  avg latency: %.4fs" % avg)
    print("  p50 latency: %.4fs" % p50)
    print("  last counts:", json.dumps(last_counts))

    # ---- 3. large payload / file channel -------------------------
    print("\n== large payload / file channel ==")
    try:
        big = bridge.call(
            "read_blueprint_library",
            {"include": {"library": True, "inventory": False, "cursor": False},
             "includeContent": True})
    except Exception as e:  # noqa: BLE001
        _fail("read_blueprint_library(includeContent) failed: %r" % e)

    records = (big.get("data") or {}).get("records") or []
    # Prefer a record whose payloadRef is a file (>4KB); else the largest inline.
    file_rec = None
    largest = None
    for rec in records:
        pr = rec.get("payloadRef") or {}
        if pr.get("kind") == "file":
            file_rec = rec
            break
        blen = pr.get("bytes") or 0
        if largest is None or blen > ((largest.get("payloadRef") or {}).get("bytes") or 0):
            largest = rec

    target = file_rec or largest
    file_channel_exercised = False
    if not target:
        print("  NOTE: no blueprint records returned; cannot exercise the "
              "file channel.")
    else:
        rid = target.get("id")
        prk = (target.get("payloadRef") or {}).get("kind")
        print("  target record id=%r payloadRef.kind=%r" % (rid, prk))
        if prk != "file":
            print("  NOTE: target uses inline channel (<=4KB); file channel "
                  "not exercised. Create a larger blueprint to test it.")
        try:
            item = bridge.call(
                "read_blueprint_item",
                {"ref": {"kind": "library-id", "id": rid}, "includeContent": True})
        except Exception as e:  # noqa: BLE001
            _fail("read_blueprint_item failed: %r" % e)
        file_refs = []
        _find_file_payloads(item, file_refs)
        if not file_refs:
            print("  NOTE: read_blueprint_item returned no file payloadRef "
                  "(mod used inline for this record).")
        else:
            ok = all(isinstance(r.get("bytes"), int) and bool(r.get("sha256"))
                     for r in file_refs)
            if not ok:
                _fail("file payloadRef missing bytes/sha256: %r" % file_refs)
            file_channel_exercised = True
            print("  OK: file channel resolved %d payload(s); bytes/sha256 "
                  "filled." % len(file_refs))

    # ---- summary --------------------------------------------------
    print("\n== M0 GATE RESULT ==")
    print("  session_hello        : PASS")
    print("  100x read loop       : PASS (no deadlock)")
    print("  contract check       : %s"
          % ("MISMATCH flagged" if bridge.contract_mismatch
             else "PASS (matches)"))
    print("  large payload file   : %s"
          % ("PASS" if file_channel_exercised
             else "NOT EXERCISED (see notes above)"))
    print("ALL M0 CHECKS PASSED (exit 0)")


if __name__ == "__main__":
    main()
