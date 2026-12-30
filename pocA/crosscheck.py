#!/usr/bin/env python3
"""PoC-A cross-check: decode blueprint strings with the PRD-stated parse chain
   0 + base64(zlib(JSON)) using Python's stdlib, print entity/recipe composition.
Run from the poc0-interop root:
   python pocA/crosscheck.py factorio-data/script-output/poca/circuits.txt ...
Used as independent evidence that the Lua codec decode (engine.codec.blueprint_string)
sees the same JSON as the reference implementation of the documented chain.
"""
import base64, json, sys, zlib
from collections import Counter


def main(paths):
    for path in paths:
        s = open(path, encoding="utf-8").read().strip()
        assert s[0] == "0", f"{path}: version byte is {s[0]!r}, want '0'"
        raw = zlib.decompress(base64.b64decode(s[1:]))
        obj = json.loads(raw)
        ents = obj["blueprint"]["entities"]
        recipes = Counter(e["recipe"] for e in ents if "recipe" in e)
        names = Counter(e["name"] for e in ents)
        tagged = [
            (e["name"], e.get("tags"))
            for e in ents
            if e.get("tags")
        ]
        print(f"{path}")
        print(f"  version_byte=0 entities={len(ents)}")
        print(f"  recipes={dict(recipes)}")
        print(f"  names={dict(names)}")
        print(f"  tagged={tagged}")
        print(f"  json_keys={sorted(obj['blueprint'].keys())}")


if __name__ == "__main__":
    main(sys.argv[1:])
