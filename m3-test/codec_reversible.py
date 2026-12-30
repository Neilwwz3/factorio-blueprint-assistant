#!/usr/bin/env python3
"""
codec_reversible.py  -- pure-Python re-implementation of Factorio blueprint_string
algorithm, used as an OFFLINE cross-check for TC-CODEC-01.

Factorio blueprint strings are:  "0" + base64( zlib( JSON ) )  where the zlib
stream uses STORED blocks (header 0x78 0x01, i.e. deflate level 0).  The game
reads them like any other blueprint string.

This script reproduces the *format* (version byte "0", zlib stored-block,
base64) and verifies an encode -> decode round-trip is lossless.

NOTE: this only proves the offline byte-format is reversible. Whether the string
is actually *readable inside the game* (prototype validity, etc.) remains
BLOCKED until a real Factorio run is permitted by the Host safety policy.
"""
import base64
import json
import zlib

# ---- encode: JSON text -> "0" + base64( zlib_stored( text ) ) -----------------

def encode(json_text: str) -> str:
    data = json_text.encode("utf-8")
    # level 0 => stored blocks; wbits=15 (zlib header + adler32 trailer).
    co = zlib.compressobj(0, zlib.DEFLATED, 15)
    compressed = co.compress(data) + co.flush()
    return "0" + base64.b64encode(compressed).decode("ascii")


# ---- decode: "0" + base64( zlib( JSON ) ) -> JSON text ------------------------

def decode(bp_string: str) -> str:
    s = bp_string.strip()
    if not s.startswith("0"):
        raise ValueError("unknown blueprint string version (expected 0)")
    raw = base64.b64decode(s[1:])
    return zlib.decompress(raw).decode("utf-8")


# ---- round-trip self test ----------------------------------------------------

def _norm_entities(ents):
    out = []
    for e in ents or []:
        p = e.get("position", {}) or {}
        out.append("%s@%s,%s|dir=%s" % (
            e.get("name"), p.get("x"), p.get("y"), e.get("direction")))
    out.sort()
    return out


def main():
    bp = {
        "blueprint": {
            "item": "blueprint",
            "label": "m3-test",
            "entities": [
                {"name": "assembling-machine-3", "position": {"x": 1, "y": 2}, "direction": 2, "entity_number": 1},
                {"name": "transport-belt",       "position": {"x": 3, "y": 4}, "direction": 2, "entity_number": 2},
                {"name": "pipe",                 "position": {"x": 5, "y": 6}, "direction": 0, "entity_number": 3},
            ],
        }
    }
    text = json.dumps(bp, separators=(",", ":"), sort_keys=True)
    s = encode(text)
    assert s[0] == "0", "version byte missing"
    out = decode(s)
    assert out == text, "round-trip not byte-identical"
    tbl = json.loads(out)
    a = _norm_entities(bp["blueprint"]["entities"])
    b = _norm_entities(tbl["blueprint"]["entities"])
    assert a == b, "entity set changed after round-trip"
    print("PASS  codec_reversible.py : encode/decode round-trip lossless (version byte '0', zlib stored-block, base64)")
    print("NOTE  game-internal readability of the string remains BLOCKED (needs Factorio).")


if __name__ == "__main__":
    main()
