--- Factorio 2.1.24 require() shim for the vendored Interpose engine.
---
--- Factorio's require() maps "engine" to __factorio-llm-mcp__/engine.lua ONLY;
--- it does NOT resolve a directory to <dir>/init.lua (unlike stock Lua's
--- "?/init.lua" package.path entry).  Without this file the control-stage
--- chain control.lua -> llm/dispatch.lua -> llm/solve_layout.lua aborts with:
---   "module engine not found; no such file __factorio-llm-mcp__/engine.lua"
--- and the headless server exits during InitializationFailed (no RCON ever).
---
--- llm/solve_layout.lua and llm/validate_layout.lua keep require("engine").
--- That also lets the offline harness (m3-test/run.lua:124) preset
--- package.loaded["engine"] = mock_engine, so the real engine is never loaded
--- in unit tests that have no prototypes.* / live pack.
---
--- Live server : require("engine") -> this file -> engine.init -> real engine.
--- Offline test: package.loaded["engine"] already set -> this file is skipped.

return require("engine.init")
