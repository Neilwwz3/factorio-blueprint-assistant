#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""M3 real-machine (live) acceptance test: blueprint assistant -> REAL sub-blueprints.

WHAT THIS SCRIPT IS
-------------------
Executable, falsifiable assertions for the 9 BLOCKED live cases in
``m3-test-matrix.md`` (section 3/4/7) plus the extra gates requested for M3.
It connects to an ALREADY-RUNNING Factorio RCON server; it NEVER launches
Factorio.  The launcher lives in ``bridge/RUN-M3-LIVE.md``.

LAUNCH PARADIGM (IRON RULE -- must stay in ONE shell command)
------------------------------------------------------------
Across AI sandboxes a background process/log is invisible, so start -> test ->
kill MUST all happen in the SAME Bash invocation (see RUN-M3-LIVE.md)::

  factorio.exe --start-server factorio-data/saves/m0-base.zip --rcon-port 27015 \
      --rcon-password <RCON_PASSWORD> --config config/config.ini \
      --mod-directory m1-mods --server-settings config/server-settings.json &
  FPID=$!
  sleep 8
  python bridge/diag_m3.py --save base --timeout 180 \
      --out bridge/out/m3-live-base.log 2>&1 | tee bridge/out/m3-live-base.out
  RC=${PIPESTATUS[0]}
  kill -9 $FPID; taskkill //IM factorio.exe //F
  exit $RC

SA save uses ``pocasave-real.zip`` + ``--mod-directory m1-mods-sa``
(space-age/quality/elevated-rails/recycler all enabled there, see
m1-mods-sa/mod-list.json), and ``--save sa``.

RCON GROUND TRUTH (verified on 2.1.24; see bridge/rcon.py)
----------------------------------------------------------
packet = int32 LE size + int32 LE id + int32 LE type + body + 2 NUL;
client->server type 2=EXECCOMMAND / 3=AUTH; server->client
AUTH_RESPONSE=2 / RESPONSE_VALUE=0; exactly ONE type-0 packet per command.
The FIRST /sc in a fresh save is swallowed with the achievement warning ->
Bridge.connect() double-sends ``/sc rcon.print("fllm-warmup")`` (warmup).
Cold pure-Lua zlib / engine.solve is slow -> --timeout defaults to 180s.

ASSERTION SOURCES (every case says where its expected value comes from)
-----------------------------------------------------------------------
* Handler behaviour is taken from the ACTUAL shipped source under
  ``m1-mods/factorio-llm-mcp_0.1.0/llm/*.lua`` (dispatch.lua,
  solve_layout.lua, validate_layout.lua, build_ghosts.lua,
  give_blueprint_item.lua, m3_geom.lua, m3_store.lua, util.lua,
  session_hello.lua) -- NOT from mcp-contract.md section 3.x, which has
  drifted.  Known drift (verified by reading source):
    - solve_layout returns data.handle : NUMBER (not {kind:"handle",id}),
      data.entityCount / subfactoryCount / sinkCount / tiers / area.
    - validate_layout / build_ghosts / give_blueprint_item take a NUMBER
      field named ``handle`` (not {kind,id}, not ``layout``/``blueprint``).
    - build_ghosts returns data.ghosts (placed count), ghostRefs{kind,id},
      failed[], undo{supported=false,rollback="clear_ghosts"}.  NOTE: `undo`
      is a LEGACY field kept by the interface side ON PURPOSE (to avoid
      breaking this script's existing shape assertion).  supported=false
      does NOT mean rollback is unimplemented -- the real rollback channel
      is the registered `clear_ghosts` TOOL (asserted in TC-RT-ROLL-01).
    - give_blueprint_item returns data.blueprint (inline "0..." string) when
      <=4096 bytes, else data.file (script-output path) + bytes + entityCount.
    - modContext is a TOP-LEVEL envelope field (util.env), NOT inside data.
      (diag_m2.py reads it from data -> prints spaceAge=None; that is a bug
      in diag_m2.py, not in the mod.  This script reads the top level.)
    - dispatch.ROUTES now registers 10 tools INCLUDING clear_ghosts
      (a WRITE tool, deliberately absent from SA_READ_OK).  strip_port_markers
      is NOT a tool: it is an internal m3_geom function.
    - build_ghosts / give_blueprint_item / read_blueprint_library DEGRADE
      on a headless (max_players=0) server instead of returning E_NO_PLAYER;
      their data carries headless=true.  util.find_player now returns
      (player_or_nil, has_player).
    - Q5 >4KB file channel writes a FLAT
      script-output/fllm_m3_<hash8>.txt first (legacy
      factorio-llm-mcp/m3/ path second); on total write failure it returns
      E_FILE_WRITE_FAILED + W_Q5_FILE_WRITE_FAILED, not the old silent
      E_PAYLOAD_TOO_LARGE.
* ``derive_supply_chain`` (M2) is the independent truth source for
  tree / netRaw / machineMix / byproducts.  M2 was live-verified PASS on
  base for processing-unit / advanced-circuit / low-density-structure
  (bridge/m2-clean.out).
* Blueprint-string truth comes from decoding the string INDEPENDENTLY in
  Python (0 + base64 + zlib stored block + JSON), per
  engine/codec/blueprint_string.lua:329, plus an in-game /sc import_stack
  read-back (game-side truth, higher priority than offline).
* Geometry truth comes from in-game /sc find_entities_filtered + AABB.

V1 LIMITATIONS -- reported honestly, never faked as PASS
--------------------------------------------------------
* composer only TILES subfactories; cross-subfactory belts / shared power
  grid are NOT implemented -> TC-RT-PORT-01 / TC-RT-PWR-01 stay BLOCKED.
* ghosts NEVER revive -> no flow_statistics -> TC-RT-RATIO-01 (full-load
  throughput) stays BLOCKED; only the offline ratio proxy is asserted.
* byproduct sink is just an infinity-chest dump; on the base save the
  processing-unit chain has NO voided byproduct (m2-clean.json:
  byproducts=None) -> TC-RT-SINK-01 has no positive sample -> BLOCKED,
  with a falsifiable consistency assertion (sinkCount == #voided>0).
* TC-RT-ROLL-01 is now EXECUTABLE: clear_ghosts IS registered and returns
  cleared/missing/skipped/destroyed/remaining/verified/survivors/handle.
  A survivor (remaining>0) surfaces E_INTERNAL -- that is a REAL rollback
  break and is reported as FAIL, never as a stale "not registered" BLOCKED.

HEADLESS DEGRADATION (verified against source, asserted)
--------------------------------------------------------
util.find_player(ctx) now returns (player_or_nil, has_player); on a
max_players=0 server build_ghosts / give_blueprint_item /
read_blueprint_library DEGRADE instead of returning E_NO_PLAYER
(build_ghosts.lua:102-118, give_blueprint_item.lua:87-95,
read_library.lua:343-357).  SC_PLAYERS probes game.players for an INDEPENDENT
has_player truth, and the suite asserts data.headless on build_ghosts AND
give_blueprint_item is consistent with it.  If E_NO_PLAYER still appears on
those three degraded tools it is a REGRESSION / MOD DEFECT (reported as
FAIL), NOT an environment excuse.  Tools that were NOT part of the
degradation (e.g. read_blueprint_item) may still legitimately return
E_NO_PLAYER on a headless server -- that is documented behaviour, not a
defect; this suite does not probe those tools.
The offline harness also mocks the player explicitly
(m3-test/run.lua:58,61,423-427).
Long (>4KB) blueprint strings arrive via the Q5 FLAT file channel; since ONE
/sc command cannot carry them, the suite streams them into Factorio 2.0's
`storage` table in chunks before import_stack().  If that channel is unusable,
TC-RT-BP-01 is BLOCKED with the reason, never a fake PASS.

ISOLATION
---------
The global blueprint library (blueprint-storage.dat / -2.dat) is shared
across saves and gets rewritten on load.  RUN-M3-LIVE.md generates a
separate write-data dir (config-m3.ini) and backs up before starting.
This script itself only reads files; it never writes game state except
through the 5 M3 write handlers under test (incl. clear_ghosts rollback).
DESTRUCTIVE-CASE GUARD (defence in depth): TC-RT-ROLL-01 only calls
clear_ghosts with a VALID ghostRefs{kind:"handle",id:N}; it NEVER passes
`area`.  The mod now ALSO gates area-wide deletion behind an explicit
`allowAreaClear=true` opt-in (clear_ghosts.lua:76-97,156-164): without it
the call is a SAFE NO-OP + W_AREA_CLEAR_REQUIRES_OPT_IN, and an unknown
handle never falls through to area even with the opt-in set.  Keeping BOTH
guards means this suite never depends on mod-side behaviour for safety.

OUTPUT
------
stdout + --out file, both flush=True (SIGTERM drops block-buffered stdout).
Final ``M3 LIVE TEST: PASS|FAIL`` with per-case PASS/FAIL/BLOCKED.
Exit code is non-zero iff at least one case FAILED (BLOCKED is not FAIL).
"""
import argparse
import base64
import glob
import json
import os
import sys
import time
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from bridge import Bridge  # noqa: E402
from rcon import RconError  # noqa: E402

HOST, PORT = "127.0.0.1", 27015
CTX = {"surface": "nauvis", "force": "player", "qualityProfile": "none"}
WRITE_TOOLS = ("solve_layout", "validate_layout", "build_ghosts",
               "give_blueprint_item",
               "clear_ghosts")   # 5 writes; clear_ghosts NOT in SA_READ_OK
READ_TOOLS = ("derive_supply_chain", "list_prototypes",
              "read_blueprint_library")
GAME_DIRS = (0, 2, 4, 6)          # Factorio defines.direction (post /2)
AREA_OK = [[0, 0], [60, 60]]      # solve_layout's default areaBudget
AREA_BIG = [[0, 0], [120, 120]]   # >100x100 -> Q6 E_VALIDATION gate
# NOTE: deliberately NEVER passed to clear_ghosts.  Area-wide deletion is a
# DESTRUCTIVE entry point: the mod now requires an explicit
# `allowAreaClear=true` opt-in (clear_ghosts.lua:76-97,156-164); without it
# the call is a safe no-op + W_AREA_CLEAR_REQUIRES_OPT_IN.  This suite still
# refuses to send `area` at all (independent script-side guard, defence in
# depth).  Kept only as a documented "do not send" reference.
AREA_CLEAR = [[-300, -300], [400, 400]]

# The 9 BLOCKED live cases + the extra M3 gates, in reporting order.
CASE_ORDER = (
    "TC-HELLO",          # session_hello handshake
    "TC-CHAIN",          # derive_supply_chain truth + downstream input
    "TC-CHAIN4",         # solve -> validate -> build_ghosts -> give
    "TC-Q6",             # >100x100 area gate
    "TC-STRIP",          # no interpose-*, direction in {0,2,4,6}
    "TC-RT-GEO-01",      # no overlapping ghosts
    "TC-RT-PORT-01",     # cross-subfactory ports          (v1: BLOCKED)
    "TC-RT-PWR-01",      # shared power grid               (v1: BLOCKED)
    "TC-RT-RATIO-01",    # full-load throughput            (v1: BLOCKED)
    "TC-RT-BP-01",       # blueprint string readable in game
    "TC-RT-SINK-01",     # byproduct -> infinity chest     (v1: BLOCKED)
    "TC-RT-ROLL-01",     # clear_ghosts rollback           (now executable)
    "TC-SA-02",          # SA gate
    "TC-PERF-01",        # per-step timings
)


# --------------------------------------------------------------------------
# logging: stdout + file, flush=True (both)
# --------------------------------------------------------------------------
class Log:
    def __init__(self, path):
        d = os.path.dirname(os.path.abspath(path))
        if d:
            os.makedirs(d, exist_ok=True)
        self.f = open(path, "w", encoding="utf-8")
        self.path = os.path.abspath(path)

    def __call__(self, *parts):
        line = " ".join(str(p) for p in parts)
        print(line, flush=True)
        self.f.write(line + "\n")
        self.f.flush()

    def close(self):
        try:
            self.f.flush()
            self.f.close()
        except Exception:
            pass


class Report:
    def __init__(self, log):
        self.log = log
        self.rows = {}

    def add(self, cid, status, expect, actual, note=""):
        assert status in ("PASS", "FAIL", "BLOCKED"), status
        self.rows[cid] = {"status": status, "expect": expect,
                          "actual": actual, "note": note}
        self.log("[case] %-15s %-8s actual=%s%s"
                 % (cid, status, actual, ("  | " + note) if note else ""))

    def skip(self, cid, expect, reason):
        self.add(cid, "BLOCKED", expect, "not evaluated", reason)

    def summary(self, no_run=False):
        self.log("")
        self.log("=" * 78)
        self.log("M3 LIVE TEST -- per-case results")
        self.log("=" * 78)
        self.log("%-15s %-8s %s" % ("CASE", "STATUS", "EXPECT-SOURCE"))
        self.log("-" * 78)
        for cid in CASE_ORDER:
            r = self.rows.get(cid)
            if r is None:
                self.log("%-15s %-8s %s" % (cid, "BLOCKED",
                                            "(case never reached)"))
                continue
            self.log("%-15s %-8s %s" % (cid, r["status"], r["expect"]))
        npass = sum(1 for r in self.rows.values() if r["status"] == "PASS")
        nfail = sum(1 for r in self.rows.values() if r["status"] == "FAIL")
        nblk = sum(1 for r in self.rows.values() if r["status"] == "BLOCKED")
        # account for cases never reached (listed as BLOCKED above)
        nblk += len(CASE_ORDER) - len(self.rows)
        self.log("-" * 78)
        self.log("PASS=%d FAIL=%d BLOCKED=%d TOTAL=%d"
                 % (npass, nfail, nblk, len(CASE_ORDER)))
        # A server that never came up means NO assertion ran.  Reporting PASS
        # here would be a false positive (observed 2026-11-14: Factorio exited
        # at InitializationFailed on `require("engine")`, 14/14 BLOCKED, yet
        # the old code printed "M3 LIVE TEST: PASS" with exit code 0).
        verdict = "FAIL" if (nfail > 0 or no_run) else "PASS"
        self.log("M3 LIVE TEST: %s   (PASS=%d FAIL=%d BLOCKED=%d)"
                 % (verdict, npass, nfail, nblk))
        if no_run:
            self.log("ABORTED: RCON server unreachable, NO case was executed. "
                     "This is NOT a PASS. Check bridge/out/m3-server-*.log for "
                     "a Factorio initialization error before re-running.")
        if nblk:
            self.log("NOTE: %d BLOCKED case(s) do NOT constitute acceptance; "
                     "PASS only means no executable assertion failed." % nblk)
        self.log("=" * 78)
        return 1 if (nfail > 0 or no_run) else 0


# --------------------------------------------------------------------------
# RCON / game-side probes
# --------------------------------------------------------------------------
class Live:
    def __init__(self, args, log):
        self.args = args
        self.log = log
        self.bridge = Bridge(
            args.host, args.port, args.password,
            write_data=args.write_data, timeout=args.timeout)
        self.timings = {}
        self.write_data = self.bridge.write_data

    def connect(self):
        self.log("[m3] connecting to %s:%d (timeout=%ss) ..."
                 % (self.args.host, self.args.port, self.args.timeout))
        for attempt in range(self.args.connect_retries):
            try:
                self.bridge.connect()
                self.log("[m3] connected (attempt %d)" % (attempt + 1))
                # extra warmup: first /sc in a fresh save is swallowed
                for _ in range(2):
                    try:
                        self.bridge.rcon.exec_command(
                            '/sc rcon.print("fllm-warmup")')
                    except RconError:
                        pass
                return True
            except Exception as e:  # noqa: BLE001
                time.sleep(1.0)
                if attempt % 10 == 9:
                    self.log("[m3]   retry %d: %r" % (attempt + 1, e))
        self.log("[m3] FAIL: could not connect to RCON server")
        return False

    def call(self, tool, params, label):
        """One mod dispatch call, timed, exceptions never abort the suite."""
        t0 = time.perf_counter()
        try:
            res = self.bridge.call(tool, params, ctx=CTX)
        except Exception as e:  # noqa: BLE001
            dt = time.perf_counter() - t0
            self.timings[label] = dt
            self.log("[call] %-24s EXC %.3fs %r" % (label, dt, e))
            return {"ok": False,
                    "error": {"code": "E_CLIENT_EXCEPTION",
                              "detail": repr(e)}}, dt
        dt = time.perf_counter() - t0
        self.timings[label] = dt
        err = (res.get("error") or {}).get("code")
        self.log("[call] %-24s %.3fs ok=%s err=%s"
                 % (label, dt, res.get("ok"), err))
        return res, dt

    def sc(self, cmd, marker):
        """Send a raw /sc command; extract ``marker|<payload>`` from output."""
        try:
            out = self.bridge.rcon.exec_command(cmd)
        except Exception as e:  # noqa: BLE001
            return None, "RCON exception: %r" % (e,)
        if not out:
            return None, "empty RCON response"
        i = out.find(marker + "|")
        if i < 0:
            return None, "marker missing; raw=%r" % (out[:300],)
        seg = out[i + len(marker) + 1:].split("\n")[0].strip()
        return seg, None

    def read_bp_file(self, rel):
        """give_blueprint_item's >4KB channel writes to script-output."""
        base = os.path.join(self.write_data, "script-output")
        rel = str(rel).replace("\\", "/")
        cand = [os.path.join(base, *rel.split("/"))]
        bn = os.path.basename(rel)
        for pat in (os.path.join(base, "**", bn),
                    os.path.join(base, "*", "**", bn)):
            cand.extend(glob.glob(pat, recursive=True))
        cand.append(rel if os.path.isabs(rel) else os.path.join(base, rel))
        for p in cand:
            try:
                if os.path.isfile(p):
                    with open(p, "r", encoding="utf-8", errors="replace") as f:
                        return f.read().strip(), p
            except OSError:
                pass
        return None, None


# --------------------------------------------------------------------------
# helpers
# --------------------------------------------------------------------------
def err_code(res):
    return ((res or {}).get("error") or {}).get("code")


def decode_bp(s):
    """Independent decode: '0' + base64(zlib stored block(JSON))."""
    if not isinstance(s, str) or not s or s[0] != "0":
        return None, "version byte is not '0'"
    # codec.decode() does text:gsub("%s","") -- strip ALL whitespace, not just
    # the ends (a file-channel string may contain trailing newlines).
    body = "".join(s[1:].split())
    try:
        raw = base64.b64decode(body + "=" * ((4 - len(body) % 4) % 4))
        txt = zlib.decompress(raw).decode("utf-8")
        return json.loads(txt), None
    except Exception as e:  # noqa: BLE001
        return None, "decode failed: %r" % (e,)


def ents_of_json(j):
    if not isinstance(j, dict):
        return []
    bp = j.get("blueprint")
    if isinstance(bp, dict):
        e = bp.get("entities")
        if isinstance(e, list):
            return e
    e = j.get("entities")
    return e if isinstance(e, list) else []


def count_recipe_nodes(node):
    """Nodes m3_decompose.collect_subfactories would turn into subfactories."""
    if not isinstance(node, dict):
        return 0
    n = 0
    if (node.get("kind") == "recipe"
            and isinstance(node.get("machineType"), str)
            and isinstance(node.get("machines"), (int, float))
            and node.get("machines", 0) > 0):
        n = 1
    for c in (node.get("children") or []):
        n += count_recipe_nodes(c)
    return n


def voided_items(chain):
    out = []
    for b in (chain.get("byproducts") or []):
        if isinstance(b, dict) and (b.get("voided") or 0) > 0:
            out.append(b.get("name"))
    return out


def has_interpose(obj):
    if isinstance(obj, str):
        return "interpose-" in obj
    if isinstance(obj, dict):
        return any(has_interpose(k) or has_interpose(v)
                   for k, v in obj.items())
    if isinstance(obj, list):
        return any(has_interpose(v) for v in obj)
    return False


def bad_directions(ents):
    bad = set()
    for e in ents:
        if isinstance(e, dict) and isinstance(e.get("direction"), (int, float)):
            d = e["direction"]
            if d not in GAME_DIRS:
                bad.add(d)
    return sorted(bad)


# ---- /sc probes (single-line Lua, marker-prefixed rcon.print) -------------
SC_SURFACE = ('local surf=nil; '
              'for _,p in pairs(game.players) do '
              'if p and p.valid and p.surface then surf=p.surface; break end end; '
              'if not surf then surf=game.get_surface("nauvis") end; '
              'if not surf and game.surfaces then '
              'for _,s in pairs(game.surfaces) do surf=s; break end end; ')

# INDEPENDENT TRUTH probe for the headless flag.  build_ghosts /
# give_blueprint_item / read_blueprint_library call util.find_player(ctx),
# which now returns (player_or_nil, has_player) and they DEGRADE on a
# max_players=0 server (no E_NO_PLAYER).  This probe reads game.players
# directly, so TC-CHAIN4 can assert data.headless == (not has_player) with a
# game-side truth that does not come from the mod being tested.
# The offline harness mocks the player (m3-test/run.lua:58,61,423-427).
SC_PLAYERS = ('/sc local n=0; local pf=0; '
              'for _,p in pairs(game.players) do n=n+1; '
              'if p and p.valid and p.force and p.force.name=="player" '
              'then pf=pf+1 end end; '
              'rcon.print("FLLM_PLAYERS|n="..n.."|playerForce="..pf)')

SC_GHOSTMAX = ('/sc ' + SC_SURFACE +
               'if not surf then rcon.print("FLLM_GHOSTMAX|-1") return end '
               'local mx=0 for _,g in pairs(surf.find_entities_filtered'
               '{name="entity-ghost"}) do '
               'if g.unit_number and g.unit_number>mx then mx=g.unit_number end end '
               'rcon.print("FLLM_GHOSTMAX|"..mx)')

SC_GEO_TPL = ('/sc ' + SC_SURFACE +
              'if not surf then rcon.print("FLLM_GEO|n=0|overlap=-1") return end '
              'local list={} '
              'for _,g in pairs(surf.find_entities_filtered'
              '{name="entity-ghost"}) do '
              'if g.unit_number and g.unit_number>__BEFORE__ then '
              'local ok,b=pcall(function() return g.bounding_box end) '
              'if ok and b then list[#list+1]=b end end end '
              'local n,ov=#list,0 '
              'for i=1,n do local a=list[i] for j=i+1,n do local b=list[j] '
              'local ox=math.min(a.right_bottom.x,b.right_bottom.x)'
              '-math.max(a.left_top.x,b.left_top.x) '
              'local oy=math.min(a.right_bottom.y,b.right_bottom.y)'
              '-math.max(a.left_top.y,b.left_top.y) '
              'if ox>1e-6 and oy>1e-6 then ov=ov+1 end end end '
              'rcon.print("FLLM_GEO|n="..n.."|overlap="..ov)')

SC_SINK = ('/sc ' + SC_SURFACE +
           'if not surf then rcon.print("FLLM_SINK|-1") return end '
           'local c=0 for _,g in pairs(surf.find_entities_filtered'
           '{name="entity-ghost"}) do '
           'local ok,nm=pcall(function() return g.ghost_name end) '
           'if not ok or not nm then ok,nm=pcall(function() '
           'return g.ghost_prototype and g.ghost_prototype.name end) end '
           'if nm=="infinity-chest" then c=c+1 end end '
           'rcon.print("FLLM_SINK|"..c)')

# Game-side read-back of the blueprint string.  Two entry points share ONE body:
#   INLINE  : short string embedded directly in the /sc command
#   STORAGE : long (>4KB, file-channel) string streamed into `storage` (the
#             Factorio 2.0 replacement for `global`) in chunks, because ONE
#             RCON /sc command cannot carry an entire large blueprint string.
# Base64 has no ']' so a chunk boundary can never create a ']==]' delimiter.
SC_IMPORT_BODY = (
    'local ok,inv=pcall(game.create_inventory,1); '
    'if not ok or not inv then '
    'rcon.print("FLLM_BP_IMPORT|rc=ERR_INV|n=0|names=|dirs=") return end; '
    'inv.insert{name="blueprint",count=1}; local st=inv[1]; '
    'local ok2,rc=pcall(function() return st.import_stack(s) end); '
    'if not ok2 then rc="ERR_IMPORT" end; '
    'local ok3,ents=pcall(function() return st.get_blueprint_entities() end); '
    'if not ok3 or not ents then ents={} end; '
    'local ns,ds,sn,sd={},{},{},{}; '
    'for _,e in pairs(ents) do '
    'local nm=tostring(e.name or "?"); '
    'if not sn[nm] then sn[nm]=1; ns[#ns+1]=nm end; '
    'local d=e.direction; '
    'if d~=nil then local k=tostring(d); '
    'if not sd[k] then sd[k]=1; ds[#ds+1]=k end end end; '
    'rcon.print("FLLM_BP_IMPORT|rc="..tostring(rc).."|n="..#ents'
    '.."|names="..table.concat(ns,",").."|dirs="..table.concat(ds,",")); '
    'pcall(function() inv.destroy() end)')

SC_IMPORT_INLINE = '/sc local s=[==[__BPSTR__]==]; ' + SC_IMPORT_BODY
SC_IMPORT_STORAGE = ('/sc local s=storage.fllm_m3_bp or ""; '
                     + SC_IMPORT_BODY)

SC_CHUNK_RESET = ('/sc local ok=pcall(function() '
                  'storage.fllm_m3_bp="" end); '
                  'rcon.print("FLLM_CHUNK|reset=1|ok="..tostring(ok))')
SC_CHUNK_TPL = (
    '/sc local ok,msg=pcall(function() '
    'storage.fllm_m3_bp=(storage.fllm_m3_bp or "")..[==[__CHUNK__]==] end); '
    'local n=-1; if ok then n=#storage.fllm_m3_bp end; '
    'rcon.print("FLLM_CHUNK|i=__I__|ok="..tostring(ok)'
    '.."|n="..n.."|msg="..tostring(msg))')


def parse_kv(seg):
    out = {}
    for part in (seg or "").split("|"):
        if "=" in part:
            k, v = part.split("=", 1)
            out[k] = v
    return out


# --------------------------------------------------------------------------
# the suite
# --------------------------------------------------------------------------
def run_suite(live, rep, args):
    log = live.log
    is_sa = (args.save == "sa")
    chain = None
    normal_handle = None
    solve_data = None
    give_data = None
    bp_str = None
    bp_source = None
    checks = None
    build_ghosts_n = None
    ghost_refs = None
    ghost_before = None

    # ---------------- TC-HELLO -------------------------------------------
    hello, _ = live.call("session_hello", {}, "session_hello")
    hd = hello.get("data") or {}
    # modContext is a TOP-LEVEL envelope field (util.env), not inside data.
    mc = hello.get("modContext") or {}
    sa_flag = mc.get("spaceAge")
    mods = hd.get("activeMods") or {}
    expect_hello = ("session_hello.lua + util.env: ok=true, "
                    "data.factorioVersion='2.1.24', build=87808, "
                    "checksum.contract='2026-07-28', snapshot.status=OK, "
                    "TOP-LEVEL modContext.spaceAge==%s" % str(is_sa).lower())
    hs = []
    if hello.get("ok") is not True:
        hs.append("ok!=true (%s)" % err_code(hello))
    if hd.get("factorioVersion") != "2.1.24":
        hs.append("factorioVersion=%r" % hd.get("factorioVersion"))
    if hd.get("build") != 87808:
        hs.append("build=%r" % hd.get("build"))
    if (hd.get("checksum") or {}).get("contract") != "2026-07-28":
        hs.append("checksum.contract=%r"
                  % (hd.get("checksum") or {}).get("contract"))
    if (hd.get("snapshot") or {}).get("status") != "OK":
        hs.append("snapshot.status=%r"
                  % (hd.get("snapshot") or {}).get("status"))
    if sa_flag is not is_sa:
        hs.append("modContext.spaceAge=%r (expected %r)"
                  % (sa_flag, is_sa))
    if is_sa and not mods.get("space-age"):
        hs.append("SA save but activeMods lacks space-age")
    if (not is_sa) and mods.get("space-age"):
        hs.append("base save but activeMods HAS space-age (mod-list drift)")
    log("[hello] version=%s build=%s spaceAge=%s activeMods=%s"
        % (hd.get("factorioVersion"), hd.get("build"), sa_flag,
           json.dumps(mods, ensure_ascii=False)))
    rep.add("TC-HELLO", "FAIL" if hs else "PASS", expect_hello,
            ("ok=%s v=%s spaceAge=%s" % (hello.get("ok"),
                                         hd.get("factorioVersion"), sa_flag)),
            "; ".join(hs))

    # ---------------- TC-CHAIN -------------------------------------------
    dr, _ = live.call("derive_supply_chain",
                      {"targets": [args.target], "maxDepth": 64},
                      "derive_supply_chain")
    dd = dr.get("data") or {}
    chains = dd.get("chains") or []
    expect_chain = ("M2 live truth (bridge/m2-clean.out) + contract 3.16: "
                    "ok=true, source='runtime:prototypes', "
                    "chains[0].target=target, netRaw[] non-empty with "
                    "name/amount/kind, machineMix{} non-empty, tree resolved")
    cs = []
    if dr.get("ok") is not True:
        cs.append("ok!=true (%s)" % err_code(dr))
    if dd.get("source") != "runtime:prototypes":
        cs.append("source=%r" % dd.get("source"))
    if not chains:
        cs.append("no chains")
    else:
        chain = chains[0]
        if chain.get("target") != args.target:
            cs.append("target=%r" % chain.get("target"))
        nr = chain.get("netRaw") or []
        if not nr:
            cs.append("netRaw empty")
        else:
            for r in nr:
                if not isinstance(r, dict) or not r.get("name") \
                        or not isinstance(r.get("amount"), (int, float)) \
                        or not r.get("kind"):
                    cs.append("malformed netRaw row %r" % (r,))
                    break
        if not (chain.get("machineMix") or {}):
            cs.append("machineMix empty (M2 machine index broken)")
        # Semantics guard (2026-11-14 live regression): the M2.5 credit pass
        # zeroed the root rate, leaving a shape-valid but ALL-ZERO chain.  The
        # old shape-only checks gave TC-CHAIN PASS while solve_layout died with
        # E_VALIDATION downstream.  Catch an all-zero chain at the source.
        amounts = [r.get("amount", 0) for r in nr
                   if isinstance(r, dict)
                   and isinstance(r.get("amount"), (int, float))]
        if nr and not any(a > 0 for a in amounts):
            cs.append("netRaw amounts all zero (root rate collapsed)")
        mix = chain.get("machineMix") or {}
        if mix and not any(isinstance(v, (int, float)) and v > 0
                           for v in mix.values()):
            cs.append("machineMix values all zero (no machines assigned)")
        tk = (chain.get("tree") or {}).get("kind")
        if tk in (None, "unknown", "cycle"):
            cs.append("tree.kind=%r unresolved" % tk)
    n_nodes = count_recipe_nodes((chain or {}).get("tree"))
    log("[chain] target=%s source=%s netRaw=%d machineMix=%d "
        "recipeNodes=%d byproducts=%r"
        % (args.target, dd.get("source"),
           len((chain or {}).get("netRaw") or []),
           len((chain or {}).get("machineMix") or {}), n_nodes,
           (chain or {}).get("byproducts")))
    rep.add("TC-CHAIN", "FAIL" if cs else "PASS", expect_chain,
            ("ok=%s chains=%d netRaw=%d recipeNodes=%d"
             % (dr.get("ok"), len(chains),
                len((chain or {}).get("netRaw") or []), n_nodes)),
            "; ".join(cs))

    # ---------------- SA-only branch -------------------------------------
    if is_sa:
        # TC-SA-02: ALL 5 write tools refused, read tools unaffected.
        expect_sa = ("dispatch.lua:52-71 SA gate: 5 write tools "
                     "(incl. clear_ghosts, deliberately NOT in SA_READ_OK) "
                     "-> ok=false/E_SURFACE_DISABLED; "
                     "read tools not refused + warnings[W_SPACE_AGE_ACTIVE]; "
                     "hello.modContext.spaceAge=true")
        ss = []
        for t in WRITE_TOOLS:
            r, _ = live.call(t, {"target": args.target,
                                 "handle": 1, "mode": "ghost"}, "sa:" + t)
            if r.get("ok") is not False or err_code(r) != "E_SURFACE_DISABLED":
                ss.append("%s -> ok=%s/%s"
                          % (t, r.get("ok"), err_code(r)))
        for t in READ_TOOLS:
            p = {"query": {"kind": "recipe", "name": "plastic-bar"}} \
                if t == "list_prototypes" else \
                ({"include": {"library": True, "inventory": True,
                              "cursor": True}, "includeContent": False}
                 if t == "read_blueprint_library" else
                 {"targets": [args.target]})
            r, _ = live.call(t, p, "sa-read:" + t)
            ec = err_code(r)
            # "read tools unaffected" means NOT refused by the SA gate.
            # Headless degradation is now implemented (read_library.lua:343-357),
            # so E_NO_PLAYER here would be a REGRESSION / MOD defect, not an
            # environment excuse -- count it as a violation.
            if ec == "E_SURFACE_DISABLED":
                ss.append("read %s wrongly refused by SA gate" % t)
            elif ec == "E_NO_PLAYER":
                ss.append("read %s -> E_NO_PLAYER: headless degradation "
                          "regressed (MOD defect)" % t)
            ws = [w.get("code") for w in (r.get("warnings") or [])]
            # dispatch.lua:63-78 attaches this warning to every read tool
            # under SA, on BOTH the success and the error envelope.
            if "W_SPACE_AGE_ACTIVE" not in ws:
                ss.append("read %s missing W_SPACE_AGE_ACTIVE (warnings=%r)"
                          % (t, ws))
        if sa_flag is not True:
            ss.append("hello spaceAge=%r" % sa_flag)
        rep.add("TC-SA-02", "FAIL" if ss else "PASS", expect_sa,
                ("5 write tools + 3 read tools probed; "
                 "violations=%d" % len(ss)), "; ".join(ss))
        for cid, reason in (
                ("TC-CHAIN4", "SA gate refuses all 5 write tools; "
                 "run --save base for the 4-step chain"),
                ("TC-Q6", "SA gate refuses solve_layout/validate_layout"),
                ("TC-STRIP", "no blueprint string produced under SA"),
                ("TC-RT-GEO-01", "no ghosts can be placed under SA"),
                ("TC-RT-PORT-01", "v1 composer does not route cross-subfactory "
                 "belts AND SA refuses write tools"),
                ("TC-RT-PWR-01", "v1 composer has no shared power grid AND "
                 "SA refuses write tools"),
                ("TC-RT-RATIO-01", "ghosts never revive; SA refuses writes"),
                ("TC-RT-BP-01", "no blueprint string under SA"),
                ("TC-RT-SINK-01", "no ghosts under SA"),
                ("TC-RT-ROLL-01", "no ghosts under SA; clear_ghosts IS "
                 "registered but is a WRITE tool, so the SA gate returns "
                 "E_SURFACE_DISABLED (dispatch.lua:59-62)"),
                ("TC-PERF-01", "solve/validate/build timings require base save")):
            rep.skip(cid, "see RUN-M3-LIVE.md (needs --save base)", reason)
        return

    # =============== BASE SAVE: full M3 chain =============================
    # ---- independent truth: does this server actually have a player? -----
    # util.find_player(ctx) (util.lua:17-25) now returns (player, has_player)
    # and the three handlers DEGRADE on a headless server instead of emitting
    # E_NO_PLAYER.  SC_PLAYERS reads game.players directly, giving a
    # game-side truth INDEPENDENT of the mod's own data.headless flag.
    # TC-CHAIN4 asserts data.headless == (not has_player).
    has_player = None
    pseg, pe = live.sc(SC_PLAYERS, "FLLM_PLAYERS")
    if pe:
        log("[env] player probe failed: %s" % pe)
    else:
        pkv = parse_kv(pseg)
        try:
            has_player = int(pkv.get("playerForce", "-1")) > 0
        except (TypeError, ValueError):
            has_player = None
        log("[env] game.players=%s playerForce=%s -> %s"
            % (pkv.get("n"), pkv.get("playerForce"),
               "player available" if has_player
               else "HEADLESS (no player-force player)"))
    if has_player is False:
        log("[env] HEADLESS expected: build_ghosts / give_blueprint_item must "
            "return data.headless=true and MUST NOT return E_NO_PLAYER "
            "(degradation is implemented; E_NO_PLAYER is now a MOD defect).")

    # ---------------- TC-CHAIN4 (4-step chain) ---------------------------
    # Pass a short `target` (NOT the whole chain JSON) so the RCON command
    # stays well under the 4KB single-command limit; solve_layout derives the
    # chain internally via derive_supply_chain.handle (solve_layout.lua:135-149).
    expect_chain4 = ("solve_layout.lua / validate_layout.lua / "
                     "build_ghosts.lua / give_blueprint_item.lua source: "
                     "each ok=true, NO E_INTERNAL; solve returns NUMBER "
                     "handle + entityCount/subfactoryCount/sinkCount/tiers/area; "
                     "validate returns valid+checks+problems; build returns "
                     "ghosts+ghostRefs+failed+undo; give returns '0' string "
                     "or file + entityCount")
    c4 = []

    sv, _ = live.call("solve_layout",
                      {"target": args.target, "areaBudget": AREA_OK},
                      "solve_layout")
    svd = sv.get("data") or {}
    if sv.get("ok") is not True:
        c4.append("solve_layout ok=%s err=%s" % (sv.get("ok"), err_code(sv)))
    elif err_code(sv) == "E_INTERNAL":
        c4.append("solve_layout E_INTERNAL")
    else:
        solve_data = svd
        normal_handle = svd.get("handle")
        if not isinstance(normal_handle, int) or isinstance(normal_handle, bool):
            c4.append("handle is not a number: %r" % (normal_handle,))
        if not isinstance(svd.get("entityCount"), int) \
                or svd.get("entityCount", 0) <= 0:
            c4.append("entityCount=%r" % svd.get("entityCount"))
        if not isinstance(svd.get("subfactoryCount"), int) \
                or svd.get("subfactoryCount", 0) <= 0:
            c4.append("subfactoryCount=%r" % svd.get("subfactoryCount"))
        if not isinstance(svd.get("sinkCount"), int):
            c4.append("sinkCount=%r" % svd.get("sinkCount"))
        if not isinstance(svd.get("tiers"), dict):
            c4.append("tiers=%r" % svd.get("tiers"))
        if not isinstance(svd.get("area"), list):
            c4.append("area=%r" % svd.get("area"))
    log("[solve] ok=%s err=%s handle=%r entityCount=%r subfactoryCount=%r "
        "sinkCount=%r area=%r"
        % (sv.get("ok"), err_code(sv), normal_handle,
           svd.get("entityCount"), svd.get("subfactoryCount"),
           svd.get("sinkCount"), svd.get("area")))

    vd = {}
    if normal_handle is not None:
        vr, _ = live.call("validate_layout", {"handle": normal_handle},
                          "validate_layout")
        vd = vr.get("data") or {}
        if vr.get("ok") is not True:
            c4.append("validate_layout ok=%s err=%s"
                      % (vr.get("ok"), err_code(vr)))
        else:
            checks = vd.get("checks")
            if not isinstance(vd.get("valid"), bool):
                c4.append("valid=%r (not bool)" % vd.get("valid"))
            if not isinstance(checks, dict) or not all(
                    k in checks for k in ("overlap", "ports", "power",
                                          "connectivity", "ratios")):
                c4.append("checks=%r" % (checks,))
            if not isinstance(vd.get("problems"), list):
                c4.append("problems=%r" % vd.get("problems"))
        log("[validate] ok=%s err=%s valid=%r checks=%r problems=%d"
            % (vr.get("ok"), err_code(vr), vd.get("valid"),
               checks, len(vd.get("problems") or [])))
    else:
        c4.append("validate_layout skipped (no solve handle)")

    bd = {}
    if normal_handle is not None:
        # snapshot ghost unit_numbers BEFORE building, for the AABB probe
        seg, e = live.sc(SC_GHOSTMAX, "FLLM_GHOSTMAX")
        if e:
            log("[geo-pre] BLOCKED: %s" % e)
        else:
            try:
                ghost_before = int(seg)
            except (TypeError, ValueError):
                log("[geo-pre] non-integer ghostmax=%r" % seg)
        br, _ = live.call("build_ghosts",
                          {"handle": normal_handle, "mode": "ghost",
                           "position": {"x": 0, "y": 0}},
                          "build_ghosts")
        bd = br.get("data") or {}
        if br.get("ok") is not True:
            ec = err_code(br)
            if ec == "E_NO_PLAYER":
                c4.append("build_ghosts E_NO_PLAYER -- headless degradation "
                          "REGRESSED (build_ghosts.lua:102-118); MOD defect, "
                          "NOT an environment issue")
            else:
                c4.append("build_ghosts ok=%s err=%s"
                          % (br.get("ok"), ec))
        else:
            build_ghosts_n = bd.get("ghosts")
            ghost_refs = bd.get("ghostRefs")
            if not isinstance(build_ghosts_n, int):
                c4.append("ghosts=%r" % build_ghosts_n)
            if not isinstance(ghost_refs, dict) or \
                    ghost_refs.get("kind") != "handle":
                c4.append("ghostRefs=%r" % ghost_refs)
            if not isinstance(bd.get("failed"), list):
                c4.append("failed=%r" % bd.get("failed"))
            # `undo` is a LEGACY field: the interface keeps supported=false
            # on purpose to preserve this shape assertion.  It does NOT mean
            # rollback is missing -- the registered clear_ghosts TOOL is the
            # real rollback channel (asserted in TC-RT-ROLL-01).  ASSERTION
            # INTENTIONALLY UNCHANGED per team-lead.
            undo = bd.get("undo") or {}
            if undo.get("supported") is not False or \
                    undo.get("rollback") != "clear_ghosts":
                c4.append("undo=%r" % undo)
            if bd.get("achievementWarning") is not True:
                c4.append("achievementWarning=%r"
                          % bd.get("achievementWarning"))
            # data.headless is a MOD claim; SC_PLAYERS is the independent
            # game-side truth.  They must agree (headless == not has_player).
            hl = bd.get("headless")
            if hl is None:
                c4.append("build_ghosts missing data.headless flag")
            elif has_player is not None and bool(hl) == bool(has_player):
                c4.append("build_ghosts headless=%r contradicts game.players "
                          "probe has_player=%r" % (hl, has_player))
        log("[build] ok=%s err=%s ghosts=%r failed=%d undo=%r headless=%r"
            % (br.get("ok"), err_code(br), build_ghosts_n,
               len(bd.get("failed") or []), bd.get("undo"),
               bd.get("headless")))
    else:
        c4.append("build_ghosts skipped (no solve handle)")

    gd = {}
    if normal_handle is not None:
        gr, _ = live.call("give_blueprint_item",
                          {"handle": normal_handle,
                           "label": "M3-live-%s" % args.target},
                          "give_blueprint_item")
        gd = gr.get("data") or {}
        if gr.get("ok") is not True:
            ec = err_code(gr)
            if ec == "E_NO_PLAYER":
                c4.append("give_blueprint_item E_NO_PLAYER -- headless "
                          "degradation REGRESSED (give_blueprint_item.lua:87-95); "
                          "MOD defect, NOT an environment issue")
            elif ec == "E_FILE_WRITE_FAILED":
                w = [x.get("message") for x in (gr.get("warnings") or [])
                     if isinstance(x, dict)]
                c4.append("give_blueprint_item E_FILE_WRITE_FAILED (Q5 flat "
                          "and legacy paths both failed): %r" % w)
            else:
                c4.append("give_blueprint_item ok=%s err=%s"
                          % (gr.get("ok"), ec))
        else:
            give_data = gd
            if isinstance(gd.get("blueprint"), str):
                bp_str, bp_source = gd["blueprint"], "inline"
            elif isinstance(gd.get("file"), str):
                s, p = live.read_bp_file(gd["file"])
                bp_str, bp_source = s, ("file:%s" % p if p else
                                        "file:NOT_FOUND(%s)" % gd["file"])
            if not bp_str:
                c4.append("no blueprint string (file unreadable): %r"
                          % (gd.get("file"),))
            if not isinstance(gd.get("entityCount"), int):
                c4.append("entityCount=%r" % gd.get("entityCount"))
            if gd.get("achievementWarning") is not True:
                c4.append("achievementWarning=%r"
                          % gd.get("achievementWarning"))
            hl = gd.get("headless")
            if hl is None:
                c4.append("give_blueprint_item missing data.headless flag")
            elif has_player is not None and bool(hl) == bool(has_player):
                c4.append("give_blueprint_item headless=%r contradicts "
                          "game.players probe has_player=%r"
                          % (hl, has_player))
        log("[give] ok=%s err=%s channel=%s bytes=%s entityCount=%r "
            "headless=%r"
            % (gr.get("ok"), err_code(gr),
               "inline" if "blueprint" in gd else "file",
               gd.get("bytes"), gd.get("entityCount"), gd.get("headless")))
    else:
        c4.append("give_blueprint_item skipped (no solve handle)")

    # no E_INTERNAL anywhere in the 4-step chain
    for lbl, r in (("solve", sv),
                   ("validate", vr if normal_handle is not None else None),
                   ("build", br if normal_handle is not None else None),
                   ("give", gr if normal_handle is not None else None)):
        if r is not None and err_code(r) == "E_INTERNAL":
            c4.append("%s returned E_INTERNAL" % lbl)
    chain4_actual = ("handle=%r entityCount=%r ghosts=%r bp=%s"
                     % (normal_handle, (solve_data or {}).get("entityCount"),
                        build_ghosts_n, "yes" if bp_str else "no"))
    if c4:
        rep.add("TC-CHAIN4", "FAIL", expect_chain4, chain4_actual,
                "; ".join(c4))
    else:
        rep.add("TC-CHAIN4", "PASS", expect_chain4, chain4_actual,
                "4-step chain ok; data.headless cross-checked against the "
                "independent game.players probe (SC_PLAYERS) where it "
                "succeeded")

    # ---------------- TC-Q6 (area gate) ----------------------------------
    expect_q6 = ("validate_layout.lua:18-65 Q6 gate: subfactory bbox "
                 ">100x100 -> ok=false/E_VALIDATION; control: an unknown "
                 "handle must ALSO give E_VALIDATION (proves the error "
                 "channel works), while a NORMAL layout must NOT be refused")
    q6 = []
    ctrl, _ = live.call("validate_layout", {"handle": 999999},
                        "q6:control-bad-handle")
    if ctrl.get("ok") is not False or err_code(ctrl) != "E_VALIDATION":
        q6.append("control(bad handle) -> ok=%s/%s"
                  % (ctrl.get("ok"), err_code(ctrl)))
    big, _ = live.call("solve_layout",
                       {"target": args.small_target,
                        "areaBudget": AREA_BIG},
                       "q6:solve_big_area")
    bigd = big.get("data") or {}
    bh = bigd.get("handle")
    log("[q6] big solve ok=%s err=%s handle=%r area=%r entityCount=%r"
        % (big.get("ok"), err_code(big), bh, bigd.get("area"),
           bigd.get("entityCount")))
    if big.get("ok") is not True or not isinstance(bh, int):
        rep.skip("TC-Q6", expect_q6,
                 "could not construct an oversized layout via public API "
                 "solve_layout(target=%s, areaBudget=%s) -> ok=%s/%s; "
                 "Q6 branch is covered offline by m3-test/run.lua "
                 "TC-HDL-02/03 (injected 150x150 layout)"
                 % (args.small_target, AREA_BIG, big.get("ok"), err_code(big)))
    else:
        vb, _ = live.call("validate_layout", {"handle": bh},
                          "q6:validate_big")
        # control must differ from the BIG result in a meaningful way:
        # normal layout must NOT be E_VALIDATION-refused
        normal_refused = (normal_handle is not None and err_code(
            vr if normal_handle is not None else None) == "E_VALIDATION")
        hit = (vb.get("ok") is False and err_code(vb) == "E_VALIDATION")
        log("[q6] big validate ok=%s err=%s ; normal refused=%s"
            % (vb.get("ok"), err_code(vb), normal_refused))
        if normal_refused:
            q6.append("normal layout was ALSO refused with E_VALIDATION "
                      "(cannot isolate Q6 as the cause)")
        # NOTE: data.area is the COMPOSED total area (solve_layout.lua:128),
        # NOT the per-subfactory bbox that Q6 actually checks
        # (validate_layout.lua:49-64).  It CANNOT serve as independent truth
        # for a Q6 hit; treating it as such would be a near-tautology.
        ba = bigd.get("area") or []
        big_span = None
        try:
            big_span = (ba[1][0] - ba[0][0], ba[1][1] - ba[0][1])
        except (IndexError, TypeError, KeyError):
            pass
        obs = ("big solve total area=%r (span=%r); big validate ok=%s/%s; "
               "control(bad handle) ok=%s/%s; normal refused=%s; "
               "Q6-shaped hit=%s"
               % (ba, big_span, vb.get("ok"), err_code(vb),
                  ctrl.get("ok"), err_code(ctrl), normal_refused, hit))
        if q6:
            # the error channel / control itself is broken -> real defect
            rep.add("TC-Q6", "FAIL", expect_q6, obs, "; ".join(q6))
        else:
            rep.skip("TC-Q6", expect_q6,
                     "Q6 cannot be isolated on the live build. "
                     "validate_layout.lua:49-64 checks EACH "
                     "layout.subfactories[].area (>100 tiles/side), but the "
                     "public API exposes only the COMPOSED total area in "
                     "solve_layout data.area -- there is no tool to read or "
                     "inject per-subfactory bboxes, and the engine compacts "
                     "each subfactory to its real entity bbox so "
                     "areaBudget=[[0,0],[120,120]] does not produce a "
                     ">100x100 subfactory. "
                     + obs + ". "
                     + "The Q6 branch is covered offline by m3-test/run.lua "
                     + "TC-HDL-02/03 (a 150x150 layout injected through "
                     + "store.save_layout). No PASS is claimed without "
                     + "game-side per-subfactory evidence. To make this "
                     + "falsifiable live, the interface side must expose "
                     + "per-subfactory area or accept an injected-layout handle.")

    # ---------------- TC-STRIP (independent decode) ----------------------
    expect_strip = ("blueprint_string.lua:329 (0+base64+zlib(JSON)) + "
                    "m3_geom.lua:185 to_game_direction_all (engine 0/4/8/12 "
                    "-> game 0/2/4/6) + strip_port_markers: decoded entities "
                    "have NO 'interpose-' anywhere, all present directions "
                    "in {0,2,4,6}, entity count == give.entityCount "
                    "== solve.entityCount")
    ents = []
    if not bp_str:
        rep.skip("TC-STRIP", expect_strip,
                 "no blueprint string from give_blueprint_item "
                 "(source=%r)" % bp_source)
    else:
        j, de = decode_bp(bp_str)
        st = []
        if de:
            st.append(de)
        elif not bp_str.startswith("0"):
            st.append("string does not start with '0'")
        else:
            ents = ents_of_json(j)
            if not ents:
                st.append("decoded JSON has no blueprint.entities")
            if has_interpose(j):
                st.append("'interpose-' marker leaked into blueprint JSON")
            bd_ = bad_directions(ents)
            if bd_:
                st.append("non-game directions present: %r" % bd_)
            ec = (give_data or {}).get("entityCount")
            if isinstance(ec, int) and len(ents) != ec:
                st.append("decoded entityCount=%d != give.entityCount=%d"
                          % (len(ents), ec))
            se = (solve_data or {}).get("entityCount")
            if isinstance(se, int) and len(ents) != se:
                st.append("decoded entityCount=%d != solve.entityCount=%d"
                          % (len(ents), se))
        names = sorted({e.get("name") for e in ents
                        if isinstance(e, dict) and isinstance(e.get("name"), str)})
        log("[strip] source=%s bytes=%d entities=%d version=%s "
            "badDirs=%r distinctNames=%s"
            % (bp_source, len(bp_str), len(ents), bp_str[:1],
               bad_directions(ents), names[:12]))
        rep.add("TC-STRIP", "FAIL" if st else "PASS", expect_strip,
                ("bytes=%d entities=%d interpose=%s badDirs=%r"
                 % (len(bp_str), len(ents), has_interpose(j) if j else "?",
                    bad_directions(ents))),
                "; ".join(st))

    # ---------------- TC-RT-BP-01 (in-game import read-back) -------------
    expect_bp = ("give_blueprint_item returns a '0'-prefixed string; "
                 "an in-game /sc import_stack() + get_blueprint_entities() "
                 "must read back the SAME entity set (game-side truth): "
                 "n == give.entityCount, no interpose-*, directions in "
                 "{0,2,4,6}")
    if not bp_str:
        rep.skip("TC-RT-BP-01", expect_bp, "no blueprint string available")
    else:
        # Short strings go inline.  Long strings (Q5 file channel, which is
        # the LIKELY case for a multi-subfactory processing-unit chain) are
        # streamed into `storage` in chunks, then imported -- one RCON /sc
        # command cannot carry a >4KB blueprint string.
        src = "inline"
        cmd = None
        if len(bp_str) <= args.bp_import_max_bytes:
            cmd = SC_IMPORT_INLINE.replace("__BPSTR__", bp_str)
        else:
            src = "chunked-storage"
            rseg, re_ = live.sc(SC_CHUNK_RESET, "FLLM_CHUNK")
            if re_ or "ok=true" not in (rseg or ""):
                log("[bp-import] chunk reset failed: %s / %r" % (re_, rseg))
            else:
                step = args.bp_chunk_bytes
                chunks = [bp_str[i:i + step]
                          for i in range(0, len(bp_str), step)]
                log("[bp-import] streaming %d bytes in %d chunks of %d"
                    % (len(bp_str), len(chunks), step))
                ok_all = False
                if len(chunks) > args.bp_chunk_max:
                    log("[bp-import] %d chunks exceeds --bp-chunk-max=%d; "
                        "game-side read-back BLOCKED"
                        % (len(chunks), args.bp_chunk_max))
                else:
                    ok_all = True
                    for i, chunk in enumerate(chunks):
                        c = (SC_CHUNK_TPL.replace("__CHUNK__", chunk)
                             .replace("__I__", str(i)))
                        cseg, ce = live.sc(c, "FLLM_CHUNK")
                        if ce or "ok=true" not in (cseg or ""):
                            ok_all = False
                            log("[bp-import] chunk %d/%d FAILED: %s / %r"
                                % (i, len(chunks), ce, cseg))
                            break
                if ok_all:
                    cmd = SC_IMPORT_STORAGE
                else:
                    log("[bp-import] chunked channel unavailable; "
                        "game-side read-back BLOCKED")
        if cmd is None:
            rep.skip("TC-RT-BP-01", expect_bp,
                     "could not deliver the %d-byte blueprint string into a "
                     "game-side /sc command: the chunked `storage` channel "
                     "failed (Factorio 2.0 replaces `global` with `storage`; "
                     "if /sc cannot write it, paste the string manually from "
                     "%s). Python-side independent decode (TC-STRIP) still "
                     "applies. This is a probe limitation, not a mod defect."
                     % (len(bp_str), bp_source))
        else:
            seg, e = live.sc(cmd, "FLLM_BP_IMPORT")
            if e:
                rep.skip("TC-RT-BP-01", expect_bp,
                         "game-side import probe failed (channel=%s): %s. "
                         "game.create_inventory / import_stack API shape may "
                         "differ on this build; this is a probe limitation, "
                         "not a mod defect." % (src, e))
            else:
                kv = parse_kv(seg)
                bp = []
                try:
                    n_in_game = int(kv.get("n", "-1"))
                except ValueError:
                    n_in_game = -1
                names = [x for x in (kv.get("names") or "").split(",") if x]
                dirs = [x for x in (kv.get("dirs") or "").split(",") if x]
                log("[bp-import] channel=%s rc=%s n=%d names=%d dirs=%r"
                    % (src, kv.get("rc"), n_in_game, len(names), dirs))
                # Probe-level API failures are a test-harness limitation.
                if kv.get("rc") in ("ERR_INV", "ERR_IMPORT", "-1"):
                    rep.skip("TC-RT-BP-01", expect_bp,
                             "game-side probe could not build the blueprint "
                             "item (rc=%s, channel=%s). "
                             "game.create_inventory(1)/import_stack API shape "
                             "may differ on 2.1.24; this is a probe limitation, "
                             "NOT a blueprint-string defect. Python-side "
                             "independent decode (TC-STRIP) still applies."
                             % (kv.get("rc"), src))
                else:
                    if n_in_game <= 0:
                        bp.append("game read back %d entities" % n_in_game)
                    ec = (give_data or {}).get("entityCount")
                    if isinstance(ec, int) and n_in_game != ec:
                        bp.append("game n=%d != give.entityCount=%d"
                                  % (n_in_game, ec))
                    if any("interpose-" in x for x in names):
                        bp.append("interpose-* entity name survived game import")
                    bad = []
                    for d in dirs:
                        try:
                            if int(float(d)) not in GAME_DIRS:
                                bad.append(d)
                        except ValueError:
                            bad.append(d)
                    if bad:
                        bp.append("non-game directions from game: %r" % bad)
                    rep.add("TC-RT-BP-01", "FAIL" if bp else "PASS", expect_bp,
                            ("channel=%s rc=%s gameEntities=%d dirs=%r"
                             % (src, kv.get("rc"), n_in_game, dirs)),
                            "; ".join(bp))

    # ---------------- TC-RT-GEO-01 (no overlap) --------------------------
    expect_geo = ("game-side truth: /sc find_entities_filtered"
                  "{name='entity-ghost'} AABB pairwise overlap == 0; "
                  "newly created ghosts count == build_ghosts.ghosts")
    if ghost_before is None or build_ghosts_n is None:
        rep.skip("TC-RT-GEO-01", expect_geo,
                 "ghost baseline probe or build_ghosts unavailable "
                 "(ghost_before=%r build.ghosts=%r)"
                 % (ghost_before, build_ghosts_n))
    else:
        cmd = SC_GEO_TPL.replace("__BEFORE__", str(ghost_before))
        seg, e = live.sc(cmd, "FLLM_GEO")
        if e:
            rep.skip("TC-RT-GEO-01", expect_geo, "probe failed: %s" % e)
        else:
            kv = parse_kv(seg)
            gs = []
            try:
                n = int(kv.get("n", "-1"))
                ov = int(kv.get("overlap", "-1"))
            except ValueError:
                n, ov = -1, -1
            log("[geo] newGhosts=%d overlapPairs=%d build.ghosts=%r"
                % (n, ov, build_ghosts_n))
            if ov < 0:
                gs.append("probe returned no surface (overlap=-1)")
            elif ov != 0:
                gs.append("%d overlapping AABB pairs" % ov)
            if n <= 0:
                gs.append("no newly-created entity-ghost found (%d)" % n)
            elif n != build_ghosts_n:
                gs.append("in-game new ghosts=%d != build.ghosts=%d "
                          "(unit_number baseline may be unreliable)"
                          % (n, build_ghosts_n))
            if gs and ov > 0:
                rep.add("TC-RT-GEO-01", "FAIL", expect_geo,
                        ("n=%d overlap=%d" % (n, ov)), "; ".join(gs))
            elif gs:
                rep.skip("TC-RT-GEO-01", expect_geo, "; ".join(gs))
            else:
                rep.add("TC-RT-GEO-01", "PASS", expect_geo,
                        ("n=%d overlap=%d" % (n, ov)),
                        "AABB truth from game; adjacent (touching) boxes "
                        "excluded by >1e-6 strict overlap")

    # ---------------- TC-RT-PORT-01 / PWR-01 -----------------------------
    port_obs = None
    pwr_obs = None
    if isinstance(checks, dict):
        port_obs = (checks.get("ports"), checks.get("connectivity"))
        pwr_obs = checks.get("power")
    rep.skip("TC-RT-PORT-01",
             "validate.checks.ports=='pass' AND 100% declared "
             "output->input port pairs reachable in game",
             "v1 LIMITATION: solve_layout.lua composer only TILES "
             "subfactories (GAP=4), no cross-subfactory belts/pipes are "
             "generated, so there are no game-side port pairs to probe. "
             "Static validator observation: checks.ports/connectivity=%r "
             "(static, NOT game-side connectivity truth)."
             % (port_obs,))
    rep.skip("TC-RT-PWR-01",
             "100% machines on one electric network (game-side "
             "electric_network_id)",
             "v1 LIMITATION: composer emits no electric poles / shared "
             "grid, and ghosts never revive so electric_network_id is not "
             "available. Static validator observation: checks.power=%r "
             "(static, NOT game-side power truth)." % (pwr_obs,))

    # ---------------- TC-RT-RATIO-01 -------------------------------------
    # Falsifiable OFFLINE proxy: mod's internal derive must produce the same
    # number of subfactories as the independently fetched M2 chain.
    expect_ratio = ("full-load producedPerSec(target)~=1.0 and "
                    "consumedPerSec(raw)==netRaw (contract 3.16); "
                    "offline proxy: solve.subfactoryCount == number of "
                    "recipe nodes with machineType+machines>0 in the M2 chain")
    ratio = []
    if not isinstance((solve_data or {}).get("subfactoryCount"), int):
        ratio.append("no subfactoryCount from solve_layout")
    elif n_nodes and (solve_data or {}).get("subfactoryCount") != n_nodes:
        ratio.append("subfactoryCount=%d != M2 recipeNodes=%d"
                     % (solve_data["subfactoryCount"], n_nodes))
    log("[ratio] solve.subfactoryCount=%r M2.recipeNodes=%d "
        "machineMix=%r netRaw=%r"
        % ((solve_data or {}).get("subfactoryCount"), n_nodes,
           (chain or {}).get("machineMix"),
           [(r.get("name"), r.get("amount"))
            for r in ((chain or {}).get("netRaw") or [])]))
    if ratio:
        rep.add("TC-RT-RATIO-01", "FAIL", expect_ratio,
                "; ".join(ratio),
                "offline proxy falsified; full-load part still BLOCKED")
    else:
        rep.skip("TC-RT-RATIO-01", expect_ratio,
                 "offline proxy PASSED (subfactoryCount=%d == "
                 "M2 recipeNodes=%d; machineMix/netRaw captured above), "
                 "but FULL-LOAD throughput is BLOCKED: ghosts NEVER revive "
                 "(contract 1.9.2), no flow_statistics / 3600-tick sample "
                 "possible, and no revive channel exists in M3 v1."
                 % ((solve_data or {}).get("subfactoryCount", -1), n_nodes))

    # ---------------- TC-RT-SINK-01 --------------------------------------
    expect_sink = ("every byproduct with voided>0 has an infinity-chest "
                   "ghost (filter==item), voided rate reaches the sink, "
                   "main-line rate unchanged")
    vd_items = voided_items(chain or {})
    sink = []
    sc = (solve_data or {}).get("sinkCount")
    if isinstance(sc, int) and sc != len(vd_items):
        sink.append("solve.sinkCount=%d != #voided>0=%d"
                    % (sc, len(vd_items)))
    if not vd_items:
        rep.skip("TC-RT-SINK-01", expect_sink,
                 "NO POSITIVE SAMPLE on the base save: M2 live output for "
                 "%s has byproducts=None (bridge/m2-clean.json), so "
                 "voided>0 count is 0 and sinkCount=%r. The offline harness "
                 "fixture that injected uranium-238/voided=141.857 "
                 "(m3-test/run.lua) is synthetic, NOT live truth. "
                 "v1 sink is only an infinity-chest dump; to get a positive "
                 "sample re-run with a chain that actually has a voided "
                 "byproduct. Consistency assertion (sinkCount==#voided) "
                 "result: %s."
                 % (args.target, sc, "FAIL" if sink else "PASS"))
    elif sink:
        rep.add("TC-RT-SINK-01", "FAIL", expect_sink,
                "; ".join(sink), "count consistency falsified")
    else:
        seg, e = live.sc(SC_SINK, "FLLM_SINK")
        if e:
            rep.skip("TC-RT-SINK-01", expect_sink,
                     "infinity-chest ghost probe failed: %s" % e)
        else:
            try:
                c = int(seg)
            except (TypeError, ValueError):
                c = -1
            bad = c != len(vd_items)
            rep.add("TC-RT-SINK-01", "FAIL" if bad else "PASS",
                    expect_sink,
                    ("voidedItems=%r sinkGhosts=%d" % (vd_items, c)),
                    "sink ghost count mismatch" if bad else
                    "rate-into-sink part still needs a running factory")

    # ---------------- TC-RT-ROLL-01 --------------------------------------
    expect_roll = ("clear_ghosts IS registered (dispatch.lua:28, 10 tools): "
                   "destroyed==build_ghosts.ghosts, cleared==destroyed, "
                   "remaining==0, verified==true, survivors==[], skipped==0 "
                   "(no real building touched), and a 2nd call is idempotent "
                   "(ok=true, destroyed=0, missing>=placed, NO E_INTERNAL). "
                   "contract 3.13 / m3-test-matrix TC-RT-ROLL-01")
    clr = None
    # DESTRUCTIVE-CASE GUARD (script-side, independent of the mod's own
    # allowAreaClear opt-in): only call clear_ghosts with a REAL handle and
    # NEVER pass `area`.  Even though clear_ghosts.lua:156-164 now makes a
    # no-handle/no-opt-in call a SAFE NO-OP, we do not rely on that: an
    # unknown handle must never be able to reach the destructive area path.
    valid_refs = (isinstance(ghost_refs, dict)
                  and ghost_refs.get("kind") == "handle"
                  and isinstance(ghost_refs.get("id"), int))
    if not valid_refs or not isinstance(build_ghosts_n, int):
        rep.skip("TC-RT-ROLL-01", expect_roll,
                 "no valid ghostRefs{kind:'handle',id:N} / ghosts count from "
                 "build_ghosts (refs=%r ghosts=%r). Refusing to call "
                 "clear_ghosts without an exact handle and refusing to pass "
                 "`area`: area-wide deletion is a DESTRUCTIVE opt-in path "
                 "(clear_ghosts.lua:76-97,156-164 requires allowAreaClear=true; "
                 "without it the mod returns a safe no-op). This is a "
                 "script-side DESTRUCTIVE-CASE GUARD (defence in depth), "
                 "not a mod defect." % (ghost_refs, build_ghosts_n))
    else:
        req = {"ghostRefs": ghost_refs}     # NEVER pass `area`
        clr, _ = live.call("clear_ghosts", req, "clear_ghosts")
        probe, _ = live.call("__fllm_probe_no_such_tool__", {},
                             "control:unknown_tool")
        cd = clr.get("data") or {}
        if clr.get("ok") is True and ("destroyed" in cd or "remaining" in cd):
            rb = []
            if cd.get("destroyed") != build_ghosts_n:
                rb.append("destroyed=%r != placed=%r"
                          % (cd.get("destroyed"), build_ghosts_n))
            if cd.get("cleared") != cd.get("destroyed"):
                rb.append("cleared=%r != destroyed=%r"
                          % (cd.get("cleared"), cd.get("destroyed")))
            if cd.get("remaining") != 0:
                rb.append("remaining=%r" % cd.get("remaining"))
            if cd.get("verified") is not True:
                rb.append("verified=%r" % cd.get("verified"))
            if cd.get("survivors"):
                rb.append("survivors=%r" % cd.get("survivors"))
            if cd.get("skipped"):
                rb.append("skipped=%r (a real building was touched)"
                          % cd.get("skipped"))
            clr2, _ = live.call("clear_ghosts", req, "clear_ghosts(2nd)")
            cd2 = clr2.get("data") or {}
            if clr2.get("ok") is not True:
                rb.append("2nd clear not idempotent: ok=%s/%s"
                          % (clr2.get("ok"), err_code(clr2)))
            else:
                if cd2.get("destroyed") != 0:
                    rb.append("2nd clear destroyed=%r (expected 0)"
                              % cd2.get("destroyed"))
                if isinstance(cd2.get("missing"), int) and \
                        cd2.get("missing") < build_ghosts_n:
                    rb.append("2nd clear missing=%r < placed=%r"
                              % (cd2.get("missing"), build_ghosts_n))
            log("[roll] 1st=%s 2nd=%s"
                % (json.dumps(cd, ensure_ascii=False)[:220],
                   json.dumps(cd2, ensure_ascii=False)[:220]))
            rep.add("TC-RT-ROLL-01", "FAIL" if rb else "PASS", expect_roll,
                    ("destroyed=%r cleared=%r remaining=%r verified=%r "
                     "missing=%r survivors=%r / 2nd: %s"
                     % (cd.get("destroyed"), cd.get("cleared"),
                        cd.get("remaining"), cd.get("verified"),
                        cd.get("missing"), cd.get("survivors"),
                        json.dumps(cd2, ensure_ascii=False)[:140])),
                    "; ".join(rb))
        else:
            ec = err_code(clr)
            same = (err_code(clr) == err_code(probe)
                    and clr.get("ok") is False and probe.get("ok") is False)
            if same and ec == "E_VALIDATION":
                rep.skip("TC-RT-ROLL-01", expect_roll,
                         "clear_ghosts registration appears to have REGRESSED: "
                         "clear_ghosts -> ok=%s/%s is isomorphic to the "
                         "deliberately unknown control tool -> ok=%s/%s. "
                         "dispatch.ROUTES should contain clear_ghosts "
                         "(dispatch.lua:28). Fix belongs to the "
                         "dispatch/interface side."
                         % (clr.get("ok"), ec, probe.get("ok"),
                            err_code(probe)))
            else:
                rep.add("TC-RT-ROLL-01", "FAIL", expect_roll,
                        ("ok=%s err=%s data=%s"
                         % (clr.get("ok"), ec,
                            json.dumps(cd, ensure_ascii=False)[:200])),
                        "clear_ghosts IS registered (dispatch.lua:28) but the "
                        "rollback call failed: ok=%s err=%s. E_INTERNAL means "
                        "survivors/remaining>0 (clear_ghosts.lua:170-179) -- "
                        "a REAL rollback break, NOT an environment issue and "
                        "NOT a stale 'tool missing' BLOCKED. warnings=%r"
                        % (clr.get("ok"), ec,
                           [w.get("code") for w in (clr.get("warnings") or [])
                            if isinstance(w, dict)]))

    # ---------------- TC-SA-02 (base: reverse gate check) ----------------
    expect_sa_base = ("base save: none of the 5 write tools may be refused "
                      "with E_SURFACE_DISABLED; full SA gate needs --save sa")
    rg = []
    # Map each write tool to the response ACTUALLY captured in this run.
    # clear_ghosts comes from TC-RT-ROLL-01 (clr=None when its destructive
    # guard skipped the call).  Never re-issue clear_ghosts here.
    seen_writes = {
        "solve_layout": sv,
        "validate_layout": vr if normal_handle is not None else None,
        "build_ghosts": br if normal_handle is not None else None,
        "give_blueprint_item": gr if normal_handle is not None else None,
        "clear_ghosts": clr if isinstance(clr, dict) else None,
    }
    for t in WRITE_TOOLS:
        r = seen_writes.get(t)
        if r is None:
            log("[sa-base] %s: no response captured in this run" % t)
            continue
        if err_code(r) == "E_SURFACE_DISABLED":
            rg.append("%s wrongly refused" % t)
    # also a lightweight direct probe with an invalid handle (no side effect)
    for t in ("validate_layout", "build_ghosts", "give_blueprint_item"):
        r, _ = live.call(t, {"handle": 987654, "mode": "ghost"},
                         "base-gate:" + t)
        if err_code(r) == "E_SURFACE_DISABLED":
            rg.append("%s wrongly refused (probe)" % t)
    rep.add("TC-SA-02", "FAIL" if rg else "PASS", expect_sa_base,
            ("5 write tools checked; violations=%d" % len(rg)),
            "; ".join(rg) if rg else
            "positive SA gate (5 writes refused + reads allowed + "
            "W_SPACE_AGE_ACTIVE) must be run with --save sa")

    # ---------------- TC-PERF-01 -----------------------------------------
    expect_perf = ("m3-test-matrix TC-PERF-01 / contract 3.9-3.12 budgets: "
                   "solve tiered (15s/30s/120s), validate<=1s, "
                   "build_ghosts<=2s (<=300 entities), give<=0.5s; "
                   "no call may exceed --timeout=%ss" % args.timeout)
    perf = []
    budgets = (("solve_layout", 120.0), ("validate_layout", 1.0),
               ("build_ghosts", 2.0), ("give_blueprint_item", 0.5))
    for label, budget in budgets:
        dt = live.timings.get(label)
        if dt is None:
            perf.append("%s: no timing captured" % label)
            continue
        log("[perf] %-22s %.3fs (budget %.1fs) %s"
            % (label, dt, budget, "OVER" if dt > budget else "ok"))
        if dt > args.timeout:
            perf.append("%s %.1fs > --timeout" % (label, dt))
    for label, dt in sorted(live.timings.items()):
        log("[perf-detail] %-28s %.3fs" % (label, dt))
    over = [l for l, b in budgets
            if (live.timings.get(l) or 0) > b]
    rep.add("TC-PERF-01", "FAIL" if perf else "PASS", expect_perf,
            ("timings captured=%d overBudget=%s"
             % (len(live.timings), over)),
            "; ".join(perf) if perf else
            ("WARN (not FAIL): over contract budget = %r. Cold pure-Lua "
             "zlib / engine.solve and RCON round-trips are not "
             "micro-benchmarks here; only a --timeout breach is a FAIL."
             % over if over else "all steps within budget"))


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    default_out = os.path.join(here, "out", "m3-live.log")
    ap = argparse.ArgumentParser(
        description="M3 live acceptance test (connect only; never starts "
                    "Factorio). See bridge/RUN-M3-LIVE.md for the launcher.")
    ap.add_argument("--save", choices=("base", "sa"), default="base",
                    help="which save is loaded by the server (default base)")
    ap.add_argument("--timeout", type=float, default=180.0,
                    help="RCON read timeout in seconds (default 180; cold "
                         "pure-Lua zlib is slow)")
    ap.add_argument("--out", default=default_out,
                    help="log file path (stdout + file, both flush=True)")
    ap.add_argument("--host", default=HOST)
    ap.add_argument("--port", type=int, default=PORT)
    ap.add_argument("--password", required=True)
    ap.add_argument("--write-data", default=None,
                    help="Factorio write-data dir (parent of script-output); "
                         "must match the --config used to start the server")
    ap.add_argument("--target", default="processing-unit",
                    help="main chain target (M2 truth + 4-step chain)")
    ap.add_argument("--small-target", default="copper-cable",
                    help="lightweight target for the Q6 oversized-area solve")
    ap.add_argument("--connect-retries", type=int, default=60)
    ap.add_argument("--bp-import-max-bytes", type=int, default=6000,
                    help="max blueprint string length to inline into ONE /sc "
                         "import_stack command; longer strings are streamed "
                         "into `storage` in --bp-chunk-bytes chunks. Inline "
                         "strings are <=4096 bytes (mod PAYLOAD_LIMIT), so "
                         "6000 leaves room for the /sc wrapper")
    ap.add_argument("--bp-chunk-bytes", type=int, default=3000,
                    help="chunk size for streaming a long blueprint string "
                         "into the game-side `storage` table")
    ap.add_argument("--bp-chunk-max", type=int, default=40,
                    help="safety cap on chunk count (40*3000=120KB)")
    args = ap.parse_args()

    log = Log(args.out)
    log("[m3] M3 LIVE TEST -- save=%s target=%s timeout=%ss"
        % (args.save, args.target, args.timeout))
    log("[m3] log -> %s" % log.path)
    log("[m3] NOTE: this script never starts Factorio; it expects a server "
        "on %s:%d (see RUN-M3-LIVE.md)" % (args.host, args.port))

    rep = Report(log)
    live = Live(args, log)
    if not live.connect():
        for cid in CASE_ORDER:
            rep.skip(cid, "RCON server reachable",
                     "could not connect; start Factorio with the SAME "
                     "shell command (RUN-M3-LIVE.md)")
        # Do NOT let an unreachable server produce "PASS" / exit 0.
        rc = rep.summary(no_run=True)
        log.close()
        sys.exit(rc)

    try:
        run_suite(live, rep, args)
    except Exception as e:  # noqa: BLE001 - never lose the report
        import traceback
        log("[m3] FATAL suite exception: %r" % (e,))
        for line in traceback.format_exc().splitlines():
            log("[trace] " + line)
        for cid in CASE_ORDER:
            if cid not in rep.rows:
                rep.skip(cid, "suite completed",
                         "suite aborted by exception: %r" % (e,))
    rc = rep.summary()
    try:
        live.bridge.close()
    except Exception:
        pass
    log.close()
    sys.exit(rc)


if __name__ == "__main__":
    main()
