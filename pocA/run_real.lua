--- save-verify task 2: run the requirement pipeline over REAL blueprint strings.
---   tools/lua524/lua52.exe pocA/run_real.lua <strings-manifest.txt> <live-pack.json> <out.json>
--- Manifest: one path per line (the raw "0"+base64(zlib(JSON)) strings exported from the real save).
--- Each string may be a blueprint OR a blueprint book (recursively flattened to leaves) or a
--- planner (skipped). Per-leaf analysis uses pocA/requirement.lua unchanged (the same chain the
--- offline golden checks and the in-game path use).
--- Read-only. This driver uses io; requirement.lua does not.
package.path = "pocA/?.lua;mods/poc0-smoke_0.1.0/?.lua;" .. package.path

local req = require("requirement")
local json = require("cli.json")
local codec = require("engine.codec.blueprint_string")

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

local manifest_path, pack_path, out_path = arg[1], arg[2], arg[3]
if not manifest_path or not pack_path or not out_path then
  io.stderr:write("usage: lua52 pocA/run_real.lua <strings-manifest.txt> <live-pack.json> <out.json>\n")
  os.exit(1)
end

local pack = json.decode(read_all(pack_path))

--- decode one raw string -> lua object (nil, err)
local function decode_obj(str)
  local raw, err = codec.decode(str)
  if not raw then
    return nil, "codec.decode: " .. tostring(err)
  end
  local ok, obj = pcall(json.decode, raw)
  if not ok then
    return nil, "json.decode: " .. tostring(obj)
  end
  return obj
end

--- recursively flatten a decoded object into leaf blueprints
local leaves = {}
local function flatten(obj, path, source)
  if type(obj) ~= "table" then
    return
  end
  if obj.blueprint then
    local bp = obj.blueprint
    leaves[#leaves + 1] = {
      path = path,
      source = source,
      label = bp.label,
      item = bp.item,
      entities = bp.entities or {},
      icons = bp.icons or {},
      has_parameters = bp.parameters ~= nil,
      tile_count = #(bp.tiles or {}),
    }
  elseif obj.blueprint_book then
    local book = obj.blueprint_book
    local subs = book.blueprints or {}
    for i, sub in ipairs(subs) do
      flatten(sub, path .. "/" .. tostring(i), source)
    end
  else
    -- deconstruction_planner / upgrade_planner / unknown: counted by caller via kind
  end
end

local function kind_of(obj)
  if type(obj) ~= "table" then
    return "not-a-table"
  end
  if obj.blueprint then
    return "blueprint"
  elseif obj.blueprint_book then
    return "blueprint_book"
  elseif obj.deconstruction_planner then
    return "deconstruction_planner"
  elseif obj.upgrade_planner then
    return "upgrade_planner"
  end
  return "unknown"
end

-- read manifest
local files = {}
for line in io.lines(manifest_path) do
  local trimmed = line:match("^%s*(.-)%s*$")
  if trimmed ~= "" then
    files[#files + 1] = trimmed
  end
end

local report = {
  strings_total = #files,
  strings_decoded = 0,
  strings_failed = 0,
  string_kinds = {},
  failed_strings = {},
  leaves_total = 0,
  classes = {},
  unknown_recipe_tally = {},
  unattributed_leaves = {},
  closed_loop_leaves = {},
  parameterised_leaves = {},
  leaves = {},
}

local function tally(t, k)
  t[k] = (t[k] or 0) + 1
end

for _, fpath in ipairs(files) do
  local s = read_all(fpath):gsub("%s+$", "")
  local obj, err = decode_obj(s)
  if not obj then
    report.strings_failed = report.strings_failed + 1
    report.failed_strings[#report.failed_strings + 1] = { file = fpath, error = err }
  else
    report.strings_decoded = report.strings_decoded + 1
    local k = kind_of(obj)
    tally(report.string_kinds, k)
    local before = #leaves
    flatten(obj, k, fpath)
    if #leaves == before and k ~= "blueprint_book" and k ~= "blueprint" then
      -- planners etc: nothing to analyze
    end
  end
end

report.leaves_total = #leaves

for li, leaf in ipairs(leaves) do
  local result = req.analyze(leaf.entities, pack, {})
  local meta = result.meta
  local warnings = meta.warnings or {}

  -- classification
  local has_unknown = false
  local has_unattr = false
  local param_recipe = false
  for _, w in ipairs(warnings) do
    if w:find("unknown-recipe", 1, true) then
      has_unknown = true
      local rname = w:match("unknown%-recipe: (.+)$")
      if rname then
        tally(report.unknown_recipe_tally, rname)
      end
    end
    if w:find("unattributed", 1, true) or w:find("without a recipe", 1, true) then
      has_unattr = true
    end
  end
  for rname, _ in pairs(meta.machines_by_recipe or {}) do
    if rname:find("^parameter%-") then
      param_recipe = true
    end
  end

  local class
  if param_recipe then
    class = "parameterised"
  elseif has_unknown then
    class = "unknown-recipes"
  elseif meta.machine_count == 0 then
    class = "no-recipe-machines"
  else
    class = "clean"
  end
  tally(report.classes, class)

  -- closed-loop items: produced>0 and consumed>0
  local cl_items = {}
  for name, row in pairs(result.items or {}) do
    if row.closed_loop then
      cl_items[#cl_items + 1] = {
        item = name,
        consumed = row.consumed,
        produced = row.produced,
        balanced = row.balanced,
        net = row.net,
      }
    end
  end
  table.sort(cl_items, function(a, b)
    return a.item < b.item
  end)
  if #cl_items > 0 then
    report.closed_loop_leaves[#report.closed_loop_leaves + 1] = {
      leaf_index = li,
      path = leaf.path,
      source = leaf.source,
      label = leaf.label,
      entity_count = #leaf.entities,
      closed_loop_items = cl_items,
      class = class,
    }
  end

  if has_unattr then
    report.unattributed_leaves[#report.unattributed_leaves + 1] = {
      leaf_index = li,
      path = leaf.path,
      label = leaf.label,
      entity_count = #leaf.entities,
      unattributed_machines = meta.unattributed_machines,
      -- the limitation in action: requirements ask for plates, nothing asks for ore
      requirements = result.requirements,
    }
  end

  if param_recipe then
    report.parameterised_leaves[#report.parameterised_leaves + 1] = {
      leaf_index = li,
      path = leaf.path,
      label = leaf.label,
      entity_count = #leaf.entities,
      machines_by_recipe = meta.machines_by_recipe,
    }
  end

  -- compact per-leaf record (requirements kept: needed for the >=3 hand-checks)
  report.leaves[li] = {
    index = li,
    path = leaf.path,
    source = leaf.source,
    label = leaf.label,
    item = leaf.item,
    entity_count = #leaf.entities,
    class = class,
    has_parameters = leaf.has_parameters,
    machine_count = meta.machine_count,
    machines_by_recipe = meta.machines_by_recipe,
    unattributed_machines = meta.unattributed_machines,
    warnings = warnings,
    requirements = result.requirements,
    outputs = result.outputs,
    closed_loop_items = cl_items,
  }
end

local f = io.open(out_path, "wb")
if not f then
  io.stderr:write("cannot write " .. out_path .. "\n")
  os.exit(1)
end
f:write(json.encode(report, { indent = "  " }))
f:write("\n")
f:close()

-- text summary on stdout
print("strings: " .. report.strings_decoded .. " decoded / " .. report.strings_failed .. " failed / " .. report.strings_total .. " total")
local ks = {}
for k, v in pairs(report.string_kinds) do
  ks[#ks + 1] = k .. "=" .. v
end
table.sort(ks)
print("string kinds: " .. table.concat(ks, ", "))
print("leaves: " .. report.leaves_total)
local cs = {}
for k, v in pairs(report.classes) do
  cs[#cs + 1] = k .. "=" .. v
end
table.sort(cs)
print("classes: " .. table.concat(cs, ", "))
local us = {}
for k, v in pairs(report.unknown_recipe_tally) do
  us[#us + 1] = k .. "=" .. v
end
table.sort(us)
print("unknown recipes (" .. #us .. " distinct): " .. table.concat(us, ", "))
print("closed-loop leaves: " .. #report.closed_loop_leaves)
print("unattributed leaves: " .. #report.unattributed_leaves)
print("parameterised leaves: " .. #report.parameterised_leaves)
print("wrote " .. out_path)
