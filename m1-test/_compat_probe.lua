package.path = "pocA/?.lua;m1-offline/?.lua;mods/poc0-smoke_0.1.0/?.lua;" .. package.path
local json = require("cli.json")
local codec = require("engine.codec.blueprint_string")
local f = io.open("m1-test/_compat_probe.txt"); local s = f:read("*a"); f:close()
local raw, err = codec.decode(s)
if not raw then print("DECODE FAIL: "..tostring(err)); os.exit(1) end
local ok, obj = pcall(json.decode, raw)
print("DECODE OK, entities=" .. tostring(obj and obj.blueprint and #obj.blueprint.entities))
local adapter = require("requirement_contract")
local pack = json.decode((function() local g=io.open("factorio-data/script-output/poc0/live-pack.json"); local d=g:read("*a"); g:close(); return d end)())
local out, e2 = adapter.analyze_string(s, pack, {}, {base="2.1.24",quality=false,spaceAge=false,source="save-native"})
if not out then print("ADAPTER FAIL: "..tostring(e2)); os.exit(1) end
print("ADAPTER OK unit="..tostring(out.unit).." unresolved="..tostring(#out.unresolved).." items="..tostring((function() local n=0; for _ in pairs(out.items) do n=n+1 end; return n end)()))
