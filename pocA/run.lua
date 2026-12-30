--- PoC-A offline CLI driver (Lua 5.2, run from the poc0-interop root):
---   tools/lua524/lua52.exe pocA/run.lua <blueprint-string-file> <live-pack.json> [stock.json]
--- Prints the requirement table as deterministic JSON on stdout; errors on stderr, exit 1.
--- (This driver uses io; the analyzer itself (pocA/requirement.lua) does not and also runs in-game.)
package.path = "pocA/?.lua;mods/poc0-smoke_0.1.0/?.lua;" .. package.path

local req = require("requirement")
local json = require("cli.json")

local function read_all(path)
  local f, err = io.open(path, "rb")
  if not f then
    io.stderr:write("cannot open " .. path .. ": " .. tostring(err) .. "\n")
    os.exit(1)
  end
  local data = f:read("*a")
  f:close()
  return data
end

local bp_path, pack_path, stock_path = arg[1], arg[2], arg[3]
if not bp_path or not pack_path then
  io.stderr:write("usage: lua52 pocA/run.lua <blueprint-string-file> <live-pack.json> [stock.json]\n")
  os.exit(1)
end

local bp_string = read_all(bp_path):gsub("%s+$", "")
local pack = json.decode(read_all(pack_path))
local opts = {}
if stock_path then
  opts.stock = json.decode(read_all(stock_path))
end

local table_, err = req.analyze_string(bp_string, pack, opts)
if not table_ then
  io.stderr:write("analyze failed: " .. tostring(err) .. "\n")
  os.exit(1)
end
table_.meta.source = bp_path
print(json.encode(table_, { indent = "  " }))
