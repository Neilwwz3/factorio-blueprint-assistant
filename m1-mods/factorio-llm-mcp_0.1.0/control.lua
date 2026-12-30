-- factorio-llm-mcp control.lua
-- Registers the remote interface that the RCON bridge calls. IMPORTANT (Factorio 2.1.24 hard rule):
-- require() only works during control.lua PARSING, so every module is required here at the top level.
-- remote.add_interface is also invoked at parse time so the interface is available even if on_init was
-- already consumed by an older save; the pcall tolerates "already exists".
local dispatch = require("llm.dispatch")

local function make_dispatcher()
  return function(req_json)
    local ok, res = pcall(dispatch.run, req_json)
    if not ok then
      -- last-resort envelope so the RCON command never dies silently
      return '{"ok":false,"tool":"<crash>","requestId":"req-unknown","error":{"code":"E_INTERNAL"}}'
    end
    return res
  end
end

local function register()
  local ok, err = pcall(remote.add_interface, "factorio_llm_mcp", { dispatch = make_dispatcher() })
  if not ok and not tostring(err):find("already") then
    log("[factorio_llm_mcp] interface registration failed: " .. tostring(err))
  end
end

register()
script.on_init(register)
