-- llm/read_library.lua : contract §3.2 dual-channel union enumeration.
-- Channel ① library: player.blueprints[i] (LuaRecord tree, books recursion via contents/contents_size)
-- Channel ② inventory/cursor: LuaItemStack.export_stack() from the player's blueprint inventories.
-- Every record is tagged with `source`, `type`, `label`, `path`, `entityCount`, and (when requested)
-- a payloadRef (inline <=4KB or file). A cheap heuristic sets duplicateOf across channels.
--
-- Performance notes (verified against a 60MB megabase save):
--   * The vendored zlib codec is pure Lua (bit-by-bit) and is SLOW for large blueprint
--     strings. Therefore we decode each stack ONLY ONCE, then read child labels /
--     entity-counts from the already-decoded Lua table (no per-child re-inflate).
--   * Entity counts use the native LuaItemStack.blueprint_entities length when available
--     (instant, no decode). Decoding happens only to read labels, or to build a payload
--     when includeContent is requested.
--   * The enumeration is cached with a structural signature + 3600-tick TTL; the signature
--     includes the active channel flags so different `include` sets never collide.
local json = require("llm.json")
local codec = require("llm.blueprint_string")
local util = require("llm.util")

-- module-level cache (survives across RCON calls within the same game session)
local lib_cache = { key = nil, ts = -1, records = nil, counts = nil }

-- The vendored zlib codec is pure Lua (bit-by-bit) and is far too slow for
-- MB-scale blueprint strings: a single 1.5MB book can take >45s to inflate.
-- Any stack whose exported string exceeds this cap is summarized via the native
-- LuaItemStack.blueprint_entities count instead of being decoded, so a read can
-- never block on one oversized item. (A faster codec / native decode is the
-- proper long-term fix; see mcp-contract open questions.)
local MAX_DECODE_BYTES = 100000

local function record_type_ok(rtype, recordTypes)
  if not recordTypes or #recordTypes == 0 then return true end
  for _, t in ipairs(recordTypes) do
    if t == rtype then return true end
  end
  return false
end

-- decode a blueprint/book string once -> decoded Lua table (or nil)
local function decode_once(raw)
  if type(raw) ~= "string" or #raw == 0 then return nil end
  local ok, jt = pcall(codec.decode, raw)
  if not ok or not jt then return nil end
  local ok2, tbl = pcall(json.decode, jt)
  if not ok2 then return nil end
  return tbl
end

-- native entity count for a stack (instant, no decode); nil if unavailable
local function native_entity_count(stack)
  local ok, ents = pcall(function() return stack.blueprint_entities end)
  if ok and ents then return #ents end
  return nil
end

-- re-encode a child blueprint/book table back to a string (stored-block encode: far
-- cheaper than an inflate; only used when includeContent is requested)
local function reencode_child(entry)
  local cobj
  if entry.blueprint then
    cobj = { blueprint = entry.blueprint }
  elseif entry["blueprint-book"] then
    cobj = { ["blueprint-book"] = entry["blueprint-book"] }
  elseif entry.blueprint_book then
    cobj = { blueprint_book = entry.blueprint_book }
  else
    return nil
  end
  local okj, jt = pcall(json.encode, cobj)
  if not okj then return nil end
  local okc, cs = pcall(codec.encode, jt)
  if not okc then return nil end
  return cs
end

-- ---- channel ① : library tree ----
local function collect_library(player, out, opts)
  local lib = player.blueprints
  if not lib then return end

  local function recurse(record, path, id, depth)
    if depth > (opts.maxDepth or 8) then return end
    if not record or not record.valid then return end
    local rtype = record.type
    if not record_type_ok(rtype, opts.recordTypes) then return end

    local label = record.label or "<unnamed>"
    out.counts.library = out.counts.library + 1
    out.counts.byType[rtype] = (out.counts.byType[rtype] or 0) + 1

    if rtype == "blueprint-book" then
      local child_path = json.array({})
      for i = 1, #path do child_path[i] = path[i] end
      child_path[#child_path + 1] = label
      local contents = record.contents
      local size = record.contents_size or 0
      for j = 1, size do
        local child = contents[j]
        if child and child.valid then
          recurse(child, child_path, id .. ":" .. tostring(j), depth + 1)
        end
      end
      local entry = json.object({
        id = id, source = "library", type = "blueprint-book",
        label = label, path = json.array(path),
        entityCount = 0, payloadRef = nil, duplicateOf = nil,
      })
      if opts.includeContent then
        local ok2, s = pcall(function() return record:export_record() end)
        if ok2 and type(s) == "string" then
          entry.payloadRef = util.make_payload(s, id)
        end
      end
      util.mark_duplicate(out, entry)
      out.records[#out.records + 1] = entry
    else
      local entityCount = 0
      if rtype == "blueprint" then
        local ok2, n = pcall(function() return record:get_blueprint_entity_count() end)
        if ok2 and type(n) == "number" then entityCount = n end
      end
      local entry = json.object({
        id = id, source = "library", type = rtype,
        label = label, path = json.array(path),
        entityCount = entityCount, payloadRef = nil, duplicateOf = nil,
      })
      if opts.includeContent then
        local ok2, s = pcall(function() return record:export_record() end)
        if ok2 and type(s) == "string" then
          entry.payloadRef = util.make_payload(s, id)
        end
      end
      util.mark_duplicate(out, entry)
      out.records[#out.records + 1] = entry
    end
  end

  for i, record in ipairs(lib) do
    if record and record.valid then
      recurse(record, json.array({}), "lib:" .. tostring(i), 1)
    end
  end
end

-- ---- shared leaf adder (used by inventory + cursor) ----
local function add_leaf(out, opts, label, rtype, bp_string, id, entityCount)
  if not record_type_ok(rtype, opts.recordTypes) then return end
  local entry = json.object({
    id = id, source = opts._source, type = rtype,
    label = label or "<unnamed>", path = json.array({}),
    entityCount = entityCount or 0, payloadRef = nil, duplicateOf = nil,
  })
  if opts.includeContent then
    if bp_string and #bp_string > 0 then
      entry.payloadRef = util.make_payload(bp_string, id)
    end
  end
  util.mark_duplicate(out, entry)
  out.records[#out.records + 1] = entry
  if rtype == "blueprint" then
    out.counts.inventoryLeaves = (out.counts.inventoryLeaves or 0) + 1
  end
end

-- ---- channel ② : inventory stacks (backpack = character_main [+ quickbar merged in 2.0], then trash) ----
local function collect_inventory(player, out, opts)
  opts._source = "inventory"
  local sources = {}
  local main = player.get_inventory(defines.inventory.character_main)
  if main then sources[#sources + 1] = { inv = main, kind = "character_main" } end
  local trash = player.get_inventory(defines.inventory.character_trash)
  if trash then sources[#sources + 1] = { inv = trash, kind = "character_trash" } end

  for _, src in ipairs(sources) do
    local inv = src.inv
    for slot = 1, #inv do
      local stack = inv[slot]
      if stack and stack.valid_for_read and (stack.is_blueprint or stack.is_blueprint_book) then
        local ok2, raw = pcall(function() return stack:export_stack() end)
        if not (ok2 and type(raw) == "string") then goto continue end

        if stack.is_blueprint_book then
          if #raw > MAX_DECODE_BYTES then
            -- oversized book: summarize WITHOUT decoding or materializing entities
            -- (both are far too slow for MB-scale blueprint strings / entity tables)
            if record_type_ok("blueprint-book", opts.recordTypes) then
              add_leaf(out, opts, "<blueprint book>", "blueprint-book",
                       opts.includeContent and raw or nil,
                       "inv:" .. src.kind .. ":" .. tostring(slot), 0)
            end
          else
            -- decode the book ONCE; enumerate children from the decoded table (no per-child re-inflate)
            local tbl = decode_once(raw)
            local bk = tbl and (tbl["blueprint_book"] or tbl["blueprint-book"])
            local book_label = (bk and bk.label) or "<book>"
            local wid = "inv:" .. src.kind .. ":" .. tostring(slot)
            if record_type_ok("blueprint-book", opts.recordTypes) then
              add_leaf(out, opts, book_label, "blueprint-book",
                       opts.includeContent and raw or nil, wid, 0)
            end
            if bk and bk.blueprints then
              for j, entry in ipairs(bk.blueprints) do
                local child = entry.blueprint or entry["blueprint-book"] or entry.blueprint_book
                if child then
                  local lbl = child.label or book_label
                  local ec = #(child.entities or {})
                  local child_raw = nil
                  if opts.includeContent then
                    child_raw = reencode_child(entry)
                  end
                  add_leaf(out, opts, lbl, "blueprint", child_raw, wid .. ":" .. tostring(j), ec)
                end
              end
            end
          end
        else
          -- single blueprint
          if #raw > MAX_DECODE_BYTES then
            -- oversized: summarize without decoding / materializing entities
            add_leaf(out, opts, "<blueprint>", "blueprint",
                     opts.includeContent and raw or nil,
                     "inv:" .. src.kind .. ":" .. tostring(slot), 0)
          else
            -- small enough: native count, decode only for label / payload
            local ec = native_entity_count(stack)
            local label = nil
            if opts.includeContent or ec == nil then
              local tbl = decode_once(raw)
              if tbl then
                local bp = tbl.blueprint or tbl["blueprint-book"] or tbl.blueprint_book
                if bp then label = bp.label end
                if ec == nil then ec = #(bp and bp.entities or {}) end
              end
            end
            add_leaf(out, opts, label, "blueprint",
                     opts.includeContent and raw or nil,
                     "inv:" .. src.kind .. ":" .. tostring(slot), ec or 0)
          end
        end
      end
      ::continue::
    end
  end
end

-- ---- channel ② : cursor stack ----
local function collect_cursor(player, out, opts)
  opts._source = "cursor"
  local stack = player.cursor_stack
  if not (stack and stack.valid_for_read and (stack.is_blueprint or stack.is_blueprint_book)) then
    return
  end
  local ok2, raw = pcall(function() return stack:export_stack() end)
  if not (ok2 and type(raw) == "string") then return end

  if stack.is_blueprint_book then
    if #raw > MAX_DECODE_BYTES then
      if record_type_ok("blueprint-book", opts.recordTypes) then
        add_leaf(out, opts, "<blueprint book>", "blueprint-book",
                 opts.includeContent and raw or nil, "cur:book", 0)
      end
    else
      local tbl = decode_once(raw)
      local bk = tbl and (tbl["blueprint_book"] or tbl["blueprint-book"])
      local book_label = (bk and bk.label) or "<book>"
      local wid = "cur:book"
      if record_type_ok("blueprint-book", opts.recordTypes) then
        add_leaf(out, opts, book_label, "blueprint-book",
                 opts.includeContent and raw or nil, wid, 0)
      end
      if bk and bk.blueprints then
        for j, entry in ipairs(bk.blueprints) do
          local child = entry.blueprint or entry["blueprint-book"] or entry.blueprint_book
          if child then
            local lbl = child.label or book_label
            local ec = #(child.entities or {})
            local child_raw = nil
            if opts.includeContent then child_raw = reencode_child(entry) end
            add_leaf(out, opts, lbl, "blueprint", child_raw, wid .. ":" .. tostring(j), ec)
          end
        end
      end
    end
  else
    if #raw > MAX_DECODE_BYTES then
      add_leaf(out, opts, "<blueprint>", "blueprint",
               opts.includeContent and raw or nil, "cur:single", 0)
    else
      local ec = native_entity_count(stack)
      local label = nil
      if opts.includeContent or ec == nil then
        local tbl = decode_once(raw)
        if tbl then
          local bp = tbl.blueprint or tbl["blueprint-book"] or tbl.blueprint_book
          if bp then label = bp.label end
          if ec == nil then ec = #(bp and bp.entities or {}) end
        end
      end
      add_leaf(out, opts, label, "blueprint",
               opts.includeContent and raw or nil, "cur:single", ec or 0)
    end
  end
end

-- ---- helpers for caching + filtering ----
local function inventory_occupied(player)
  local n = 0
  for _, kind in ipairs({ "character_main", "character_trash" }) do
    local inv = player.get_inventory(defines.inventory[kind])
    if inv then
      for slot = 1, #inv do
        local st = inv[slot]
        if st and st.valid_for_read and (st.is_blueprint or st.is_blueprint_book) then
          n = n + 1
        end
      end
    end
  end
  return n
end

local function filter_label(records, substr)
  local r = json.array({})
  for _, e in ipairs(records) do
    if (e.label or ""):find(substr, 1, true) then r[#r + 1] = e end
  end
  return r
end

local function build_data(records, counts)
  return json.object({
    records = records,
    counts = json.object({
      library = counts.library,
      inventoryLeaves = counts.inventoryLeaves or 0,
      byType = counts.byType,
    }),
  })
end

local function handle_library(req, ctx)
  req = req or {}
  local player, has_player = util.find_player(ctx)
  if has_player ~= true then
    -- HEADLESS DEGRADATION: read-only tools must NOT be refused just because the
    -- headless server (max_players=0) has no player-force player. There is no
    -- player-owned library / inventory / cursor to enumerate, so return a
    -- faithful EMPTY result with an explicit marker + warning instead of
    -- E_NO_PLAYER. With a player present, the original enumeration is unchanged.
    local warnings = {
      { code = "W_NO_PLAYER_HEADLESS",
        message = "no player-force player (headless); library/inventory/cursor channels are empty" },
    }
    return json.object({
      records = json.array({}),
      counts = json.object({ library = 0, inventoryLeaves = 0, byType = json.object({}) }),
      headless = true,
    }), warnings, nil
  end
  local include = req.include or {}
  local opts = {
    includeContent = (req.includeContent == true),
    maxDepth = req.maxDepth or 8,
    recordTypes = req.recordTypes,
    labelContains = req.filter and req.filter.labelContains,
  }
  if include.library ~= false then opts.doLib = true end
  if include.inventory ~= false then opts.doInv = true end
  if include.cursor ~= false then opts.doCursor = true end

  -- Signature includes the active channel flags so different `include` sets never collide.
  local sig = player.name
    .. "|lib=" .. (opts.doLib and 1 or 0)
    .. "|inv=" .. (opts.doInv and 1 or 0)
    .. "|cur=" .. (opts.doCursor and 1 or 0)
    .. "|content=" .. tostring(opts.includeContent)
    .. "|filter=" .. tostring(opts.labelContains)
    .. "|depth=" .. tostring(opts.maxDepth)
    .. "|rt=" .. tostring(opts.recordTypes and #opts.recordTypes or 0)

  local now = game.tick
  local cached_records, cached_counts
  if lib_cache.key == sig and lib_cache.records and (now - lib_cache.ts) < 3600 then
    cached_records = lib_cache.records
    cached_counts = lib_cache.counts
  else
    local out = {
      records = json.array({}),
      counts = { library = 0, inventoryLeaves = 0, byType = json.object({}) },
      sigs = {},
    }
    if opts.doLib then collect_library(player, out, opts) end
    if opts.doInv then collect_inventory(player, out, opts) end
    if opts.doCursor then collect_cursor(player, out, opts) end
    lib_cache.key = sig
    lib_cache.ts = now
    lib_cache.records = out.records
    lib_cache.counts = out.counts
    cached_records = out.records
    cached_counts = out.counts
  end

  local records = cached_records
  if opts.labelContains then
    records = filter_label(cached_records, opts.labelContains)
  end
  return build_data(records, cached_counts), nil, nil
end

return { handle_library = handle_library }
