--- M1 被测对象统一入口（Lua 侧，允许 io/os）。
--- 用法（从任意 cwd 均可，参数一律用绝对路径最稳）：
---   tools/lua524/lua52.exe m1-offline/cli.lua <repo_root_abs> <bp_string_file> <pack_file> [opts_json_file]
---
--- 输出：契约 §3.6 结果的【单行 JSON】（json.encode 不传 indent）写到 stdout；
---       错误写 stderr 并 os.exit(1)。
---
--- ★ package.path 必须依据传入的 repo 根【绝对路径】构造。
---   PoC-A / 适配层原先靠相对 package.path
---   （"pocA/?.lua;m1-offline/?.lua;mods/poc0-smoke_0.1.0/?.lua;"），
---   只有从 poc0-interop 根运行才 require 得到；Python 验收脚本从任意 cwd 调用会失败。
---   这里把 repo_root 统一成正斜杠前缀，拼出绝对 package.path，并保留原 path 兜底。
---   切勿改回相对写法。
---
--- opts_json_file（可选）：{"modContext":{...},"stock":{...},"capacity":{...}}。
---   modContext 缺省时由适配层用纯 base 缺省值填充（契约 §3.6 要求必带该字段）。
---
--- R-33：cli.json（dkjson）把 Lua 空表编码成 {}（如 "unresolved": {}）。
---   本层【不改写序列化】——按契约 §1.2 规范化属于 MCP 层职责；
---   本任务的 runner.py 把该职责前移，按已知数组字段白名单还原（见 runner.py 注释）。

local repo_root = arg[1]
local bp_path, pack_path, opts_path = arg[2], arg[3], arg[4]

if not repo_root or not bp_path or not pack_path then
  io.stderr:write("usage: lua52 m1-offline/cli.lua <repo_root_abs> <bp_string_file> <pack_file> [opts_json_file]\n")
  os.exit(1)
end

-- Windows 反斜杠统一成正斜杠，去掉尾部斜杠；Lua 的 require/io.open 都接受正斜杠
repo_root = repo_root:gsub("\\", "/"):gsub("/+$", "")

package.path = table.concat({
  repo_root .. "/pocA/?.lua",
  repo_root .. "/m1-offline/?.lua",
  repo_root .. "/mods/poc0-smoke_0.1.0/?.lua",
  package.path, -- 兜底
}, ";")

local adapter = require("requirement_contract")
local json = require("cli.json")

local function read_all(path)
  local f, err = io.open(path, "rb")
  if not f then
    io.stderr:write("cannot open " .. tostring(path) .. ": " .. tostring(err) .. "\n")
    os.exit(1)
  end
  local data = f:read("*a")
  f:close()
  return data
end

-- 与 pocA/check.lua 一致：蓝图串文件尾部空白要去掉
local bp_string = read_all(bp_path):gsub("%s+$", "")
local pack = json.decode(read_all(pack_path))
if type(pack) ~= "table" then
  io.stderr:write("pack is not a JSON object: " .. tostring(pack_path) .. "\n")
  os.exit(1)
end

local opts = {}
if opts_path then
  local raw = read_all(opts_path)
  if raw:match("%S") then
    local decoded = json.decode(raw)
    if type(decoded) ~= "table" then
      io.stderr:write("opts file is not a JSON object: " .. tostring(opts_path) .. "\n")
      os.exit(1)
    end
    opts = decoded
  end
end

local result, err = adapter.analyze_string(
  bp_string,
  pack,
  { stock = opts.stock, capacity = opts.capacity },
  opts.modContext)
if not result then
  io.stderr:write("analyze failed: " .. tostring(err) .. "\n")
  os.exit(1)
end

-- 单行 JSON：不传 indent。空数组仍是 {}（R-33，交由 runner.py 规范化，本层不改）
local ok, encoded = pcall(json.encode, result)
if not ok then
  io.stderr:write("json.encode failed: " .. tostring(encoded) .. "\n")
  os.exit(1)
end
print(encoded)
