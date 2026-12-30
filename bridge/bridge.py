"""Bridge between an LLM/MCP client and the Factorio ``factorio-llm-mcp`` mod.

The bridge is an external Python process.  It talks to the game ONLY through
RCON (the Source RCON protocol, implemented in ``rcon.py``).  For every tool
call it:

  1. builds a compact JSON request object,
  2. wraps it in ONE RCON command::

         /sc rcon.print(remote.call("factorio_llm_mcp","dispatch",[==[<REQ>]==]))

  3. sends the command via :class:`RconClient` and reads back the JSON the mod
     prints,
  4. normalizes the response (error augmentation, R-33 array coercion, large
     payload / file channel), and returns a plain ``dict`` to the caller.

All calls are serialized through a single :class:`threading.Lock` so that only
ONE RCON command is in flight at a time.  This is the M0 gate requirement:
no deadlock under 100 consecutive calls.
"""

import base64
import hashlib
import json
import os
import threading

from rcon import (
    RconClient,
    RconError,
    RconTimeout,
    RconAuthError,
    RconConnectionClosed,
)


# ---- exceptions ---------------------------------------------------

class BridgeError(Exception):
    """Base class for bridge errors."""


class BridgeParseError(BridgeError):
    """Raised when the RCON response does not contain valid JSON."""


class BridgePayloadError(BridgeError):
    """Raised when a file-channel payload cannot be read from disk."""


class BridgeSecurityError(BridgeError):
    """Raised when a payloadRef path tries to escape script-output."""


class ContractMismatch(BridgeError):
    """Raised when an action tool is invoked while the snapshot is MISMATCH."""


# ---- error code augmentation -------------------------------------

# mod error.code -> (retryable, hint)
ERROR_MAP = {
    "E_VALIDATION": (False, "check input schema/parameters"),
    "E_NOT_FOUND": (False, "record/item/prototype/job does not exist"),
    "E_VERSION_MISMATCH": (False, "stop all actions; contract/snapshot mismatch"),
    "E_SNAPSHOT_MISMATCH": (False, "quality config does not match loaded snapshot"),
    "E_QUALITY_UNAVAILABLE": (False, "mod not enabled; quality requested"),
    "E_SURFACE_DISABLED": (False, "only Nauvis / base game supported in V1"),
    "E_BLUEPRINT_LIBRARY_READONLY": (False, "writing the player blueprint library is forbidden"),
    "E_MODE_DISABLED": (False, "mode 'build' is disabled in V1 (ghost only)"),
    "E_BUSY": (True, "a RUNNING job is in progress; cancel it first"),
    "E_JOB_FAILED": (True, "long-task internal failure; see detail"),
    "E_TIMEOUT": (True, "reduce rate or area; inspect progress.stepsUsed"),
    "E_DECODE_FAILED": (False, "blueprint string is corrupt/truncated"),
    "E_UNKNOWN_RECIPE": (False, "recipe not in pack (strict mode)"),
    "E_UNKNOWN_ENTITY": (False, "entity/prototype not found"),
    "E_UNRESOLVED": (False, "recipe loop exceeded maxDepth/maxExpansions"),
    "E_PAYLOAD_TOO_LARGE": (False, "payload exceeds inline limit and no file/handle channel"),
    "E_RCON_PAYLOAD_TOO_SLOW": (True, "RCON throughput timeout (time-based, not length)"),
    "E_READONLY": (False, "write attempted on a read-only object"),
    "E_NO_PLAYER": (False, "no usable player/character (headless empty library)"),
    "E_INTERNAL": (True, "internal error"),
}


# ---- R-33 normalization config -----------------------------------

# Array-typed fields that the mod sometimes emits as ``{}`` (dict) instead of
# ``[]``.  We coerce any of these that arrived as a dict back to an empty list.
_ARRAY_FIELDS = (
    "records", "warnings", "leaves", "unresolved",
    "requirements", "outputs", "closedLoopItems",
)
# Object-typed fields that must stay dicts (coerce a stray [] back to {}).
_OBJECT_FIELDS = ("items", "machinesByRecipe")


# ---- defaults -----------------------------------------------------

DEFAULT_WRITE_DATA = r"./factorio-data"

# Default RCON command template.  ``<<REQ_JSON>>`` is replaced with the compact
# request JSON.  [==[ ... ]==] are Lua long brackets that carry the JSON
# verbatim (no escaping of quotes / braces needed).
DEFAULT_CMD_TEMPLATE = (
    '/sc rcon.print(remote.call("factorio_llm_mcp","dispatch",'
    '[==[<<REQ_JSON>>]==]))'
)


# ---- bridge -------------------------------------------------------

class Bridge:
    """Serial, RCON-backed bridge to the Factorio mod."""

    # Contract version the bridge expects the mod to report back.
    CONTRACT_VERSION = "2026-07-28"

    def __init__(self, host, port, password, write_data=None, timeout=30.0,
                 rcon_cmd_template=None, inline_payload_content=False):
        self.write_data = write_data or DEFAULT_WRITE_DATA
        self.rcon = RconClient(host, port, password, timeout=timeout)
        self._lock = threading.Lock()           # single serial queue
        self._req_counter = 0
        self._connected = False
        self._contract_mismatch = False
        self.cmd_template = rcon_cmd_template or DEFAULT_CMD_TEMPLATE
        self.inline_payload_content = inline_payload_content

    # -- lifecycle --------------------------------------------------

    def connect(self):
        self.rcon.connect()
        self._connected = True
        self._console_warmup()

    def _console_warmup(self):
        """Clear Factorio 2.0's one-time ``/sc`` confirmation.

        The first console command in a fresh save is swallowed with the
        warning "Using Lua console commands will disable achievements.
        Please repeat the command to proceed." and replies with an empty
        body.  Send a harmless print twice (the second one acts as the
        repeat) so the first real tool call is never eaten.
        """
        warmup = '/sc rcon.print("fllm-warmup")'
        for _ in range(2):
            try:
                self.rcon.exec_command(warmup)
            except RconError:
                pass

    def close(self):
        self.rcon.close()
        self._connected = False

    @property
    def contract_mismatch(self):
        """True once session_hello flagged a contract/snapshot MISMATCH."""
        return self._contract_mismatch

    # -- request id -------------------------------------------------

    def _next_request_id(self):
        self._req_counter += 1
        return "req-%d" % self._req_counter

    # -- main entry point ------------------------------------------

    def call(self, tool, params=None, ctx=None, request_id=None):
        """Invoke a mod tool and return the normalized response dict.

        Builds the request ``{tool, ctx, requestId, ...params}``, encodes it
        compact, sends it through RCON inside the serial lock, parses the JSON
        substring, then augments errors, coerces R-33 arrays and resolves any
        ``payloadRef.kind == "file"`` on disk.
        """
        # Gate: refuse action tools while the snapshot is MISMATCH.  M1 only
        # ships session_hello + read tools, so this never fires in M1; it is in
        # place for later action tools.
        self._enforce_contract_gate(tool)

        params = params or {}
        with self._lock:  # <-- only one in-flight RCON command at a time
            request_id = request_id or self._next_request_id()
            req = {
                "tool": tool,
                "ctx": ctx if ctx is not None else {},
                "requestId": request_id,
            }
            req.update(params)
            req_json = json.dumps(req, separators=(",", ":"),
                                  ensure_ascii=False)
            cmd = self.cmd_template.replace("<<REQ_JSON>>", req_json)
            raw = self.rcon.exec_command(cmd)

        result = self._extract_json(raw)
        self._coerce_arrays(result)
        if result.get("ok") is False and "error" in result:
            self._augment_error(result)
        self._resolve_payload_refs(result)
        if tool == "session_hello":
            self._check_contract(result)
        return result

    # -- contract gate ---------------------------------------------

    def _enforce_contract_gate(self, tool):
        if not self._contract_mismatch:
            return
        # Safe (non-action) tools are never refused.
        if tool == "session_hello" or tool.startswith("read") \
                or tool.startswith("session_"):
            return
        raise ContractMismatch(
            "contract/snapshot MISMATCH; refusing action tool %r. "
            "Stop all actions until the contract matches." % tool)

    # -- JSON extraction -------------------------------------------

    @staticmethod
    def _extract_json(text):
        """Find the first '{' and last '}' and json.loads that substring."""
        if text is None:
            raise BridgeParseError("empty RCON response")
        text = text.strip()
        start = text.find("{")
        if start == -1:
            raise BridgeParseError("no '{' found in RCON response: %r"
                                   % text[:200])
        end = text.rfind("}")
        if end <= start:
            raise BridgeParseError("no closing '}' in RCON response: %r"
                                   % text[:200])
        sub = text[start:end + 1]
        try:
            return json.loads(sub)
        except json.JSONDecodeError as e:
            # Include the bytes around the failure position: large payloads can
            # be truncated or contain a non-JSON literal (nan/inf), and the
            # first 200 chars alone never show the actual corruption.
            lo = max(0, (e.pos or 0) - 120)
            hi = min(len(sub), (e.pos or 0) + 120)
            raise BridgeParseError(
                "JSON decode error: %s at pos=%d context=%r (substr=%r)"
                % (e, e.pos, sub[lo:hi], sub[:200]))

    # -- error augmentation ----------------------------------------

    @staticmethod
    def _augment_error(result):
        """Fill error.retryable / error.hint / error.detail on the bridge side."""
        err = result.get("error")
        if not isinstance(err, dict):
            return
        code = err.get("code", "E_INTERNAL")
        retryable, hint = ERROR_MAP.get(code, (True, "internal error"))
        err["retryable"] = retryable
        err["hint"] = hint
        if "detail" not in err:
            err["detail"] = {}

    # -- R-33 array coercion ---------------------------------------

    @staticmethod
    def _coerce_arrays(obj):
        """Coerce known array fields that arrived as {} (dict) back to [].

        Keep known object fields (items, machinesByRecipe, byType) as dicts.
        """
        if not isinstance(obj, dict):
            return
        # Top-level array fields.
        for f in _ARRAY_FIELDS:
            if f in obj and isinstance(obj[f], dict):
                obj[f] = []
        # data sub-object.
        data = obj.get("data")
        if isinstance(data, dict):
            for f in _ARRAY_FIELDS:
                if f in data and isinstance(data[f], dict):
                    data[f] = []
            # Keep object fields as dicts (defensive against stray []).
            for f in _OBJECT_FIELDS:
                if f in data and isinstance(data[f], list):
                    data[f] = {}
            # byType: an object whose VALUES are arrays -> coerce each value.
            by_type = data.get("byType")
            if isinstance(by_type, dict):
                for k, v in list(by_type.items()):
                    if isinstance(v, dict):
                        by_type[k] = []
        # ctx / modContext are objects -> left untouched.

    # -- large payload / file channel ------------------------------

    def _resolve_payload_refs(self, obj):
        """Walk the result; for every file payloadRef, read it from disk."""
        def walk(o):
            if isinstance(o, dict):
                if o.get("kind") == "file" and "path" in o:
                    self._read_payload_file(o)
                pr = o.get("payloadRef")
                if isinstance(pr, dict) and pr.get("kind") == "file" \
                        and "path" in pr:
                    self._read_payload_file(pr)
                for v in o.values():
                    walk(v)
            elif isinstance(o, list):
                for v in o:
                    walk(v)
        walk(obj)

    def _read_payload_file(self, payload_ref):
        """Read a script-output file and fill bytes / sha256 (and content)."""
        rel = payload_ref.get("path")
        if not rel:
            return
        base = os.path.normpath(
            os.path.join(self.write_data, "script-output"))
        abs_path = os.path.normpath(os.path.join(base, rel))
        # Prevent path traversal outside script-output.
        if abs_path != base and not abs_path.startswith(base + os.sep):
            raise BridgeSecurityError(
                "payloadRef path escapes script-output: %r" % rel)
        if not os.path.isfile(abs_path):
            raise BridgePayloadError(
                "payload file not found: %s" % abs_path)
        with open(abs_path, "rb") as f:
            content = f.read()
        # Fill only what the mod omitted.
        payload_ref["bytes"] = payload_ref.get("bytes", len(content))
        if "sha256" not in payload_ref:
            payload_ref["sha256"] = hashlib.sha256(content).hexdigest()
        if self.inline_payload_content:
            # base64 keeps binary safe inside JSON.
            payload_ref["content"] = base64.b64encode(content).decode("ascii")

    # -- contract check (session_hello) ----------------------------

    def _check_contract(self, result):
        """Compare mod contract checksum with CONTRACT_VERSION.

        On mismatch we do NOT raise: hello stays ok:true but we flag
        ``data.snapshot.status = "MISMATCH"`` and append a W_CONTRACT_MISMATCH
        warning.  The bridge then refuses subsequent action tools.
        """
        data = result.get("data")
        if not isinstance(data, dict):
            return
        checksum = data.get("checksum")
        mod_contract = checksum.get("contract") if isinstance(
            checksum, dict) else None
        if mod_contract != self.CONTRACT_VERSION:
            snapshot = data.get("snapshot")
            if not isinstance(snapshot, dict):
                snapshot = {}
                data["snapshot"] = snapshot
            snapshot["status"] = "MISMATCH"
            warnings = result.get("warnings")
            if not isinstance(warnings, list):
                warnings = []
                result["warnings"] = warnings
            warnings.append({
                "code": "W_CONTRACT_MISMATCH",
                "message": "mod contract %r != bridge CONTRACT_VERSION %r"
                           % (mod_contract, self.CONTRACT_VERSION),
            })
            self._contract_mismatch = True
