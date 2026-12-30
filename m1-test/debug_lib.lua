local moddir = "mods/factorio-llm-mcp_0.1.0"
package.path = moddir .. "/?.lua;" .. package.path
_G.log = function() end
_G.defines = { inventory = { item_blueprint_book = 1, item_main = 2, item_quickbar = 3 } }
local json = require("llm.json")
local codec = require("llm.blueprint_string")
_G.helpers = { write_file = function(n,d) return true end }
local s1 = codec.encode(json.encode({blueprint={entities={{entity_number=1},{entity_number=2}},label="A",version="2.0.60-0",icons={}}}))
local lib = { { type="blueprint", label="A", valid=true, index=1, contents={}, contents_size=0, get_blueprint_entity_count=function() return 2 end, export_record=function() return s1 end } }
local inv = { [5]={valid_for_read=true,is_blueprint=true,is_blueprint_book=false,export_stack=function() return s1 end} }
local mockPlayer = { name="mock", force={name="player"}, blueprints=lib, get_inventory=function(k) return k==1 and inv or nil end, cursor_stack={valid_for_read=false} }
_G.game = { version="2.1.24", tick=100, players={mockPlayer} }
_G.script = { active_mods={base="2.1.24"}, on_init=function() end, test_arg=nil }
_G.remote = { interfaces={}, add_interface=function(n,t) _G.remote.interfaces[n]=t end }
require("control")
local disp = _G.remote.interfaces["factorio_llm_mcp"].dispatch
local req = json.encode({tool="read_blueprint_library",requestId="r",ctx={surface="nauvis",force="player",qualityProfile="none"},include={library=true,inventory=true,cursor=false}})
print("RAW:", disp(req))
