#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
PoC-B model-geometry control arm: layout DESIGN BY LLM (team lead), no solver.
Generates model-case{1,2,3}-*.json + Lua modules for the game test scenario,
and validates: no duplicate tiles, all inside area, inserters have neighbors.

Fairness: this design must NOT copy code-arm outputs (case*-solve/stripped.json,
game-test/case*.lua). Designs are hand-routed below from the specs verbatim.

2.1.24 GROUND TRUTH (in-game probe 2026-11-03, model-probe-run.log):
  directions are 16-way: N=0, E=4, S=8, W=12
  inserter direction = PICKUP side; drop goes to the OPPOSITE tile
  spec ports use direction=4 (= east): items flow east INTO the build (inputs)
  and east OUT of the build (outputs).
"""
import json, os, sys

OUT = os.path.dirname(os.path.abspath(__file__))
N, E, S, W = 0, 4, 8, 12


def belt(x, y, d, name="transport-belt"):
    return {"name": name, "position": {"x": x + 0.5, "y": y + 0.5}, "direction": d}


def pipe(x, y):
    return {"name": "pipe", "position": {"x": x + 0.5, "y": y + 0.5}}


def inserter(x, y, pickup_dir):
    return {"name": "inserter", "position": {"x": x + 0.5, "y": y + 0.5},
            "direction": pickup_dir}


def machine(x, y, name, recipe):
    return {"name": name, "position": {"x": x + 0.5, "y": y + 0.5}, "recipe": recipe}


# ---------------------------------------------------------------- Case 1
# spec: EC out (19,0) dir4; iron in (0,0) dir4; copper in (0,2) dir4; area 20x20
# recipes: 1 iron + 3 cable -> 2 EC ; 1 copper -> 2 cable  => 2 cable machines : 1 EC
def case1():
    ents = []
    # ports (spec verbatim: direction 4)
    ents.append(belt(0, 0, E))   # iron in
    ents.append(belt(0, 2, E))   # copper in
    ents.append(belt(19, 0, E))  # EC out
    # copper: (1,2)->(2,2) south to (2,13)  [feeds cable A/B]
    ents.append(belt(1, 2, E)); ents.append(belt(2, 2, S))
    for y in range(3, 14):
        ents.append(belt(2, y, S))
    # iron: (1..11,0) east, (11,1..4) south  [feeds EC machine north]
    for x in range(1, 12):
        ents.append(belt(x, 0, E))
    for y in range(1, 5):
        ents.append(belt(11, y, S))
    # cable: (8,7..12) south  [A and B drop on its ends, EC picks (8,8)]
    for y in range(7, 13):
        ents.append(belt(8, y, S))
    # output: (14..18,7) east, (18,6..1) north, (18,0) east into port
    for x in range(14, 19):
        ents.append(belt(x, 7, E))
    for y in range(1, 7):
        ents.append(belt(18, y, N))
    ents.append(belt(18, 0, E))
    # machines (3x3, center tile coords)
    ents.append(machine(5, 7, "assembling-machine-2", "copper-cable"))    # occ 4-6,6-8
    ents.append(machine(5, 12, "assembling-machine-2", "copper-cable"))   # occ 4-6,11-13
    ents.append(machine(11, 7, "assembling-machine-2", "electronic-circuit"))  # occ 10-12,6-8
    # inserters (dir = pickup side)
    ents.append(inserter(3, 7, W))   # (2,7) copper -> (4,7) cable A
    ents.append(inserter(3, 12, W))  # (2,12) copper -> (4,12) cable B
    ents.append(inserter(7, 7, W))   # (6,7) cable A -> (8,7) belt
    ents.append(inserter(7, 12, W))  # (6,12) cable B -> (8,12) belt
    ents.append(inserter(9, 8, W))   # (8,8) cable belt -> (10,8) EC machine
    ents.append(inserter(11, 5, N))  # (11,4) iron belt -> (11,6) EC machine
    ents.append(inserter(13, 7, W))  # (12,7) EC machine -> (14,7) belt
    return ents, (20, 20)


# ---------------------------------------------------------------- Case 2
# spec: plastic out (29,10) dir4; coal in (0,10) dir4; petro-gas pipe (0,3); area 30x22
# recipe: 1 coal + 20 petro-gas -> 2 plastic-bar (chemical-plant)
def case2():
    ents = []
    # ports (spec verbatim)
    ents.append(belt(0, 10, E))    # coal in
    ents.append(belt(29, 10, E))   # plastic out
    ents.append(pipe(0, 3))        # fluid in
    # pipes to plant west edge
    for x in range(1, 9):
        ents.append(pipe(x, 3))
    # coal: (1..10,10) east, (10,9..6) north -> inserter (10,5)
    for x in range(1, 11):
        ents.append(belt(x, 10, E))
    for y in range(6, 10):
        ents.append(belt(10, y, N))
    # output: (13..27,3) east, (28,3..9) south, (28,10) east into port
    for x in range(13, 28):
        ents.append(belt(x, 3, E))
    for y in range(3, 10):
        ents.append(belt(28, y, S))
    ents.append(belt(28, 10, E))
    # machine (chemical-plant 3x3: occ 9-11,2-4)
    ents.append(machine(10, 3, "chemical-plant", "plastic-bar"))
    # inserters
    ents.append(inserter(10, 5, S))  # picks (10,6) drops (10,4) plant
    ents.append(inserter(12, 3, W))  # picks (11,3) plant drops (13,3)
    return ents, (30, 22)


# ---------------------------------------------------------------- Case 3
# spec: PU out (49,0) dir4; EC in (0,0) dir4; AC in (0,2) dir4; sulfuric pipe (0,4); area 50x50
# recipe: 5 EC + 20 sulfuric-acid + 2 AC -> 2 PU (AM2)
def case3():
    ents = []
    # ports (spec verbatim)
    ents.append(belt(0, 0, E))   # EC in
    ents.append(belt(0, 2, E))   # AC in
    ents.append(belt(49, 0, E))  # PU out
    ents.append(pipe(0, 4))      # sulfuric in
    # EC: (1,0)(2,0) east, (2,1..9) south -> inserter (3,9)
    ents.append(belt(1, 0, E)); ents.append(belt(2, 0, E))
    for y in range(1, 10):
        ents.append(belt(2, y, S))
    # AC: (1,2) east, (1,3..10) south, (2,10) east -> inserter (3,10)
    ents.append(belt(1, 2, E))
    for y in range(3, 11):
        ents.append(belt(1, y, S))
    ents.append(belt(2, 10, E))
    # fluid: (0,5..11) south, (1..3,11) east -> plant edge (4,11)
    for y in range(5, 12):
        ents.append(pipe(0, y))
    for x in range(1, 4):
        ents.append(pipe(x, 11))
    # output: (8..46,10) east, (47,10..1) north, (47,0)(48,0) east into port
    for x in range(8, 47):
        ents.append(belt(x, 10, E))
    for y in range(1, 11):
        ents.append(belt(47, y, N))
    ents.append(belt(47, 0, E))
    ents.append(belt(48, 0, E))
    # machine (AM2 3x3: occ 4-6,9-11)
    ents.append(machine(5, 10, "assembling-machine-2", "processing-unit"))
    # inserters
    ents.append(inserter(3, 9, W))   # (2,9) EC -> (4,9) machine
    ents.append(inserter(3, 10, W))  # (2,10) AC -> (4,10) machine
    ents.append(inserter(7, 10, W))  # (6,10) machine -> (8,10) belt
    return ents, (50, 50)


# ---------------------------------------------------------------- validation
def validate(ents, area):
    w, h = area
    problems = []
    seen = {}
    for e in ents:
        x, y = e["position"]["x"], e["position"]["y"]
        if e["name"] in ("assembling-machine-2", "chemical-plant"):
            cx, cy = int(x - 0.5), int(y - 0.5)
            occ = [(cx + dx, cy + dy) for dx in (-1, 0, 1) for dy in (-1, 0, 1)]
        else:
            occ = [(int(x - 0.5), int(y - 0.5))]
        for t in occ:
            if not (0 <= t[0] < w and 0 <= t[1] < h):
                problems.append(f"OUT-OF-AREA {e['name']} at tile {t}")
            if t in seen:
                problems.append(f"OVERLAP tile {t}: {e['name']} vs {seen[t]}")
            seen[t] = e["name"]
    tiles = list(seen.keys())
    for e in ents:
        if e["name"] != "inserter":
            continue
        tx, ty = int(e["position"]["x"] - 0.5), int(e["position"]["y"] - 0.5)
        if not any(abs(o[0] - tx) <= 2 and abs(o[1] - ty) <= 2 and (o[0], o[1]) != (tx, ty)
                   for o in tiles):
            problems.append(f"INSERTER-NO-NEIGHBOR at ({tx},{ty})")
    # spec-verbatim check: port tiles must match spec exactly
    return problems


SPEC_PORTS = {
    "case1-circuits": [(( 0, 0), 4), (( 0, 2), 4), ((19, 0), 4)],
    "case2-fluid-plastic": [((0, 10), 4), ((29, 10), 4)],  # + pipe (0,3) dirless
    "case3-processing-unit": [((0, 0), 4), ((0, 2), 4), ((49, 0), 4)],
}


def check_ports(name, ents):
    probs = []
    for (tx, ty), d in SPEC_PORTS[name]:
        hit = [e for e in ents
               if abs(e["position"]["x"] - (tx + 0.5)) < 1e-9
               and abs(e["position"]["y"] - (ty + 0.5)) < 1e-9]
        if not hit:
            probs.append(f"PORT-MISSING at ({tx},{ty})")
        elif hit[0].get("direction") != d:
            probs.append(f"PORT-DIR at ({tx},{ty}): got {hit[0].get('direction')} want {d}")
    return probs


def to_lua(ents):
    lines = ["-- MODEL-GEOMETRY arm: designed by LLM directly, no Interpose solver",
             "-- directions 16-way (N=0,E=4,S=8,W=12); inserter dir = pickup side",
             "return {", "  blueprint = {", "    entities = {"]
    for e in ents:
        p = e["position"]
        s = f'      {{ name = "{e["name"]}", position = {{ x = {p["x"]}, y = {p["y"]} }}'
        if "direction" in e:
            s += f', direction = {e["direction"]}'
        if "recipe" in e:
            s += f', recipe = "{e["recipe"]}"'
        s += " },"
        lines.append(s)
    lines += ["    },", "  },", "}"]
    return "\n".join(lines)


def main():
    cases = [("case1-circuits", case1), ("case2-fluid-plastic", case2), ("case3-processing-unit", case3)]
    ok = True
    for name, fn in cases:
        ents, area = fn()
        probs = validate(ents, area) + check_ports(name, ents)
        print(f"{name}: {len(ents)} entities -> {'OK' if not probs else 'PROBLEMS'}")
        for p in probs:
            print("   ", p); ok = False
        with open(os.path.join(OUT, f"model-{name}-design.json"), "w", encoding="utf-8") as f:
            json.dump({"blueprint": {"entities": ents}, "area": area,
                       "designer": "LLM-direct (team lead), no solver",
                       "spec_source": "pocb-report.md section 1 verbatim",
                       "direction_convention": "16-way N=0/E=4/S=8/W=12; inserter=probe-verified"},
                      f, indent=2)
        with open(os.path.join(OUT, f"model-{name}.lua"), "w", encoding="utf-8") as f:
            f.write(to_lua(ents) + "\n")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
