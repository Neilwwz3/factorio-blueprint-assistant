-- llm/read_item.lua : contract §3.3 read a single blueprint item / record.
-- ref.kind ∈ inventory-slot | cursor | library-id. Returns item metadata (label/type/entityCount/
-- icons/version/hasParameters) plus, for books, a per-leaf summary. Content (payloadRef) is emitted
-- only when includeContent is true and always goes through the inline/file channel (never inline if
-- it would exceed 4KB -- contract §1.8). modContext is mandatory (R-35: the save-native mod set can
-- silently rewrite blueprint content).
local json = require("llm.json")
local codec = require("llm.blueprint_string")
local util = require("llm.util")

local function icons_of(bp)
  local icons = json.array({})
  local src = bp.icons or bp.preview_icons or bp.default_icons
  if src then
    for _, ic in ipairs(src) do
      if ic and ic.signal and ic.signal.name then
        icons[#icons + 1] = (ic.signal.type or "item") .. ":" .. ic.signal.name
      elseif ic and ic.name then
        icons[#icons + 1] = (ic.type or "item") .. ":" .. ic.name
      end
    end
  end
  return icons
end

-- Decode a blueprint string and extract item metadata. Returns a table or nil.
local function build_item_meta(bp_string)
  local info = util.analyze_blueprint(bp_string)
  if not info then return nil end
  local ok, tbl = pcall(json.decode, info.json_text)
  if not ok then return nil end
  local bk = tbl["blueprint_book"] or tbl["blueprint-book"]
  if bk then
    return {
      label = bk.label or "<book>",
      type = "blueprint-book",
      entityCount = 0,
      icons = json.array({}),
      version = bk.version,
      hasParameters = info.hasParameters,
      isBook = true,
      book = bk,
    }
  end
  local bp = tbl.blueprint or tbl["blueprint-book"]
  if bp then
    return {
      label = bp.label or "<unnamed>",
      type = "blueprint",
      entityCount = info.entityCount,
      icons = icons_of(bp),
      version = bp.version,
      hasParameters = info.hasParameters,
      isBook = false,
    }
  end
  return nil
end

local function handle_item(req, ctx)
  local player = util.find_player(ctx)
  if not player then
    return nil, nil, { code = "E_NO_PLAYER" }
  end
  local ref = req.ref
  if type(ref) ~= "table" then
    return nil, nil, { code = "E_VALIDATION" }
  end

  local bp_string, id_hint
  if ref.kind == "library-id" then
    local id = ref.id or ""
    local positions = {}
    for token in string.gmatch(id, "[^:]+") do
      if token ~= "lib" then
        positions[#positions + 1] = tonumber(token)
      end
    end
    local record = util.walk_library(player, positions)
    if not record then
      return nil, nil, { code = "E_NOT_FOUND" }
    end
    local ok2, s = pcall(function() return record:export_record() end)
    if not (ok2 and type(s) == "string") then
      return nil, nil, { code = "E_DECODE_FAILED" }
    end
    bp_string = s
    id_hint = id
  elseif ref.kind == "inventory-slot" then
    local kind = ref.inventory or "character_main"
    local def = defines.inventory[kind]
    if not def then
      return nil, nil, { code = "E_VALIDATION" }
    end
    local inv = player.get_inventory(def)
    if not inv then
      return nil, nil, { code = "E_NOT_FOUND" }
    end
    local slot = ref.slot
    local stack = inv[slot]
    if not (stack and stack.valid_for_read and (stack.is_blueprint or stack.is_blueprint_book)) then
      return nil, nil, { code = "E_NOT_FOUND" }
    end
    local ok2, s = pcall(function() return stack:export_stack() end)
    if not (ok2 and type(s) == "string") then
      return nil, nil, { code = "E_DECODE_FAILED" }
    end
    bp_string = s
    id_hint = "inv:" .. kind .. ":" .. tostring(slot)
  elseif ref.kind == "cursor" then
    local stack = player.cursor_stack
    if not (stack and stack.valid_for_read and (stack.is_blueprint or stack.is_blueprint_book)) then
      return nil, nil, { code = "E_NOT_FOUND" }
    end
    local ok2, s = pcall(function() return stack:export_stack() end)
    if not (ok2 and type(s) == "string") then
      return nil, nil, { code = "E_DECODE_FAILED" }
    end
    bp_string = s
    id_hint = "cur:single"
  else
    return nil, nil, { code = "E_VALIDATION" }
  end

  local meta = build_item_meta(bp_string)
  if not meta then
    return nil, nil, { code = "E_DECODE_FAILED" }
  end

  local item = json.object({
    label = meta.label,
    type = meta.type,
    entityCount = meta.entityCount,
    icons = meta.icons,
    version = meta.version,
    hasParameters = meta.hasParameters,
  })

  local leaves = json.array({})
  if meta.isBook then
    for j, child in ipairs(meta.book.blueprints or {}) do
      local leaf_bp = child.blueprint or child["blueprint_book"] or child["blueprint-book"]
      if leaf_bp then
        local ok4, ls = pcall(function()
          return codec.encode(json.encode({ blueprint = leaf_bp }))
        end)
        if ok4 then
          local linfo = util.analyze_blueprint(ls)
          local leaf = json.object({
            index = j,
            label = leaf_bp.label or meta.label,
            entityCount = linfo and linfo.entityCount or 0,
            payloadRef = nil,
          })
          if req.includeContent then
            leaf.payloadRef = util.make_payload(ls, id_hint .. ":" .. tostring(j))
          end
          leaves[#leaves + 1] = leaf
        end
      end
    end
  end

  local data = json.object({ item = item, leaves = leaves })
  if req.includeContent and not meta.isBook then
    data.payloadRef = util.make_payload(bp_string, id_hint)
  end
  return data, nil, nil
end

return { handle_item = handle_item }
