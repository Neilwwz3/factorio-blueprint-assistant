# Factorio ↔ LLM Bridge (POC0 interop)

An external **pure-standard-library Python** process that bridges an LLM/MCP
client to a running Factorio game. It communicates with the game **only over
RCON** (the Source RCON protocol, which Factorio implements exactly) and never
starts the game itself.

The Factorio mod `factorio-llm-mcp` (v0.1.0) registers the remote interface
`factorio_llm_mcp` with one method `dispatch(req_json_string)`. The bridge
wraps each request in a single RCON command, reads the JSON the mod prints
back, and normalizes it for the model.

## Files

| File | Purpose |
|------|---------|
| `rcon.py` | `RconClient` — Source RCON client (connect/auth/exec). |
| `bridge.py` | `Bridge` — serial queue, request building, response normalization. |
| `verify_m0.py` | M0 gate CLI: proves RCON round-trip, contract logic, 100-call no-deadlock, file channel. |

## Prerequisites (on the user's Windows machine)

1. Factorio is installed and the `factorio-llm-mcp` mod is enabled.
2. The game runs an **RCON server** with a known host/port and password.
   (Factorio's `--rcon-port`, `--rcon-password` startup options, or the
   equivalent in the server config.)
3. The `write-data` directory is reachable from this Python process. The mod
   writes large payloads to `<write-data>/script-output/...`. Default:
   `./factorio-data`.
   Override with `--write-data`.

## Running the M0 gate

From this `bridge/` directory:

```bat
python verify_m0.py --host 127.0.0.1 --port 27015 --password YOUR_RCON_PASSWORD
```

Optional flags:

```bat
python verify_m0.py ^
    --host 127.0.0.1 ^
    --port 27015 ^
    --password YOUR_RCON_PASSWORD ^
    --write-data "./factorio-data" ^
    --rcon-cmd-template "/sc rcon.print(remote.call(\"factorio_llm_mcp\",\"dispatch\",[==[<<REQ_JSON>>]==]))"
```

The script exits non-zero on any assertion failure. It prints a human-readable
report covering:

* **session_hello** — asserts `data.factorioVersion` looks like `2.1.24` and
  `data.build` is an `int`, and prints version/build/activeMods/capabilities.
* **100× `read_blueprint_library`** — measures total time, avg and p50 latency,
  and the union `counts` from the last call; proves no deadlock under load.
* **large payload / file channel** — reads the largest blueprint with
  `includeContent:true` and verifies the bridge filled `bytes`/`sha256` from
  the on-disk file. If no blueprint is large enough (>4KB), the file channel is
  reported as *not exercised* (create a bigger blueprint to test it).

## Using the `Bridge` programmatically

```python
from bridge import Bridge

b = Bridge("127.0.0.1", 27015, "SECRET", write_data=r"./factorio-data")
b.connect()
hello = b.call("session_hello", {})
lib  = b.call("read_blueprint_library",
              {"include": {"library": True, "inventory": True, "cursor": True},
               "includeContent": False})
b.close()
```

`call(tool, params=None, ctx=None, request_id=None)` always returns a `dict`.

## What the bridge does to the response

1. **JSON extraction** — joins all RCON response text, finds the first `{` and
   last `}`, and `json.loads` that substring (tolerant of multi-packet /
   multi-line responses).
2. **Error augmentation** — on `ok:false` it fills `error.retryable` (bool),
   `error.hint` (string) and `error.detail` (object) from the contract map.
   The mod only emits `error.code`.
3. **R-33 normalization** — any array-typed field that the mod emitted as `{}`
   instead of `[]` is coerced to `[]`. Affected fields: `records`, `warnings`,
   `leaves`, `unresolved`, `requirements`, `outputs`, `closedLoopItems`,
   `byType` *values*, and `warnings`/`records` under `data`. Object-typed
   fields (`data.items`, `machinesByRecipe`) are kept as objects.
4. **File channel** — for any `payloadRef.kind == "file"` the bridge reads
   `<write_data>/script-output/<payloadRef.path>`, fills `payloadRef.bytes`
   (size) and `payloadRef.sha256` (hashlib) if the mod omitted them, and
   optionally stores base64 `payloadRef.content` when
   `inline_payload_content=True`.

## Contract / snapshot enforcement

`Bridge.CONTRACT_VERSION = "2026-07-28"`. After `session_hello`, the bridge
compares `data.checksum.contract` with that constant. On mismatch it does
**not** raise — it sets `data.snapshot.status = "MISMATCH"` and appends a
`W_CONTRACT_MISMATCH` warning. Any *action* tool called afterwards raises
`ContractMismatch` before sending. M1 only ships `session_hello` + read tools,
so this gate never fires yet; it is in place for later action tools.

## Command template assumption

The default command sent over RCON is:

```
/sc rcon.print(remote.call("factorio_llm_mcp","dispatch",[==[<REQ_JSON>]==]))
```

`<REQ_JSON>` is the compact request JSON (no spaces, UTF-8). The Lua long
brackets `[==[ ... ]==]` carry the JSON verbatim so quotes/braces need no
escaping. Override the whole template with `--rcon-cmd-template`; it must
contain the placeholder `<<REQ_JSON>>`.

## Assumptions about the mod's envelope (please confirm against the mod)

* Envelope on success:
  `{ok:true, tool, requestId, ctx, modContext, data, warnings:[{code,message}]}`
* Envelope on error:
  `{ok:false, tool, requestId, error:{code:"E_..."}}` (bridge adds
  `retryable`/`hint`/`detail`).
* `session_hello` → `data` has at least `factorioVersion` (str "x.y.z"),
  `build` (int), `activeMods` (list), `capabilities` (list/dict),
  `checksum.contract` (str), `snapshot.status` (str).
* `read_blueprint_library` → `data.records` (list; each record may carry
  `id`/`name`, `entityCount`, `exported` when `includeContent:true`),
  `data.counts` (dict of counts, used as the "union counts").
* `read_blueprint_item` → returns its content via `payloadRef` (either
  `kind:"inline"` with `value`, or `kind:"file"` with `path`; the bridge
  resolves the file). The record identifier is sent as `id` (falls back to
  `name` if `id` is absent).
