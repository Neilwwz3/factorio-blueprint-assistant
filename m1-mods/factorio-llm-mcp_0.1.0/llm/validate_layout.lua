--- M3 (Phase 2) handler: validate_layout
---
--- Validates a previously solved layout. Two gates:
---   1) Q6 hard gate (task强制): any subfactory's real bounding box > 100x100 tiles -> E_VALIDATION
---      (layout.subfactories[].area is the per-subfactory global bbox written by the composer in
---      solve_layout; problem.load does NOT enforce the limit, so we must check it ourselves).
---   2) engine.validate.run over the WHOLE composed blueprint, WITH port markers still present (the
---      validator depends on input_port/output_port/fluid_port existing). So this runs BEFORE strip;
---      strip happens later, only in build_ghosts / give_blueprint_item.
---
--- Returns (data, warnings, err). Does NOT call util.env itself (v1 决策 #1).

local json = require("llm.json")
local engine = require("engine")
local live_pack = require("llm.live_pack")
local store = require("llm.m3_store")

local Q6_LIMIT = 100   -- tiles per side

--- Summarise engine validator output into the contract's check buckets.
local function summarize(v)
  local checks = { overlap = true, ports = true, power = true, connectivity = true, ratios = true }
  local errors = v and v.errors or {}
  for i = 1, #errors do
    local c = errors[i] and errors[i].code or ""
    if c:find("overlap") or c:find("collision") or c:find("inside") then checks.overlap = false end
    if c:find("port") or c:find("no%-output") or c:find("no%-input") then checks.ports = false end
    if c:find("power") or c:find("unpowered") then checks.power = false end
    if c:find("output") or c:find("input") or c:find("route") or c:find("missing")
       or c:find("unreached") or c:find("connected") then
      checks.connectivity = false
    end
    if c:find("ratio") or c:find("belt%-too%-slow") or c:find("slow") then checks.ratios = false end
  end
  return json.object(checks)
end

local function handle(req, ctx)
  req = req or {}
  local handle_id = req.handle
  if type(handle_id) ~= "number" then
    return nil, nil, { code = "E_VALIDATION" }
  end
  local layout = store.get_layout(handle_id)
  if not layout then
    return nil, nil, { code = "E_VALIDATION" }
  end

  -- Q6: scan each subfactory's real bounding box for > 100x100.
  local over = {}
  local subs = layout.subfactories or {}
  for i = 1, #subs do
    local a = subs[i] and subs[i].area
    if type(a) == "table" and #a == 2
       and type(a[1]) == "table" and type(a[2]) == "table" then
      local w = a[2][1] - a[1][1]
      local h = a[2][2] - a[1][2]
      if w > Q6_LIMIT or h > Q6_LIMIT then
        over[#over + 1] = { subfactory = subs[i].id, area = a, limit = Q6_LIMIT }
      end
    end
  end
  if #over > 0 then
    return nil, nil, { code = "E_VALIDATION" }
  end

  local pack = live_pack.build()
  if type(pack) ~= "table" then
    return nil, nil, { code = "E_INTERNAL" }
  end

  local area = layout.meta and layout.meta.area
  local v = engine.validate.run(layout.blueprint, pack, area and { area = area } or nil)
  local data = json.object({
    valid = v.ok,
    problems = v.errors or {},
    checks = summarize(v),
    overArea = over,
  })
  return data, v.warnings, nil
end

return { handle = handle }
