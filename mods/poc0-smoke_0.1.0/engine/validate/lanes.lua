--- Validation stage 5c: belt lanes. A belt has two lanes, left and right (as the belt runs; the game's
--- transport lines 1 and 2), and items stay on their lane:
---   * straight on, through a curve, an underground pair or a splitter: the same lane;
---   * side-loaded (a belt that runs into the side of another, which is no curve): every item onto the
---     lane on that side;
---   * an inserter or a drill drops onto the lane its drop point lies on (an inserter: the far lane);
---   * an input port carries its item on both lanes.
--- A belt is a curve when one belt runs into it from a side and none from behind or from the other
--- side. Pushes items lane by lane from the sources to a fixed point (after engine/validate/flow, which
--- says what each inserter carries), then reports a lane that carries two items: one item fills its
--- lane, and the other then waits behind it (an inserter that needs both stops, the 0.7.1 bug).
local direction = require("engine.model.direction")

local lanes = {}

local LANED = { belt = true, underground = true, splitter = true, input_port = true, output_port = true }
-- (a port is a belt in the game: it curves like one)
local CURVES = { belt = true, input_port = true, output_port = true }

local function left_of(dir)
  local v = direction.vector(dir)
  return { x = v.y, y = -v.x }
end

--- Which lane of `belt` a point (x, y) on it lies on: 1 (left), 2 (right), or nil on the middle line.
local function lane_at(belt, x, y)
  local cx, cy = math.floor(x) + 0.5, math.floor(y) + 0.5
  local l = left_of(belt.dir)
  local d = (x - cx) * l.x + (y - cy) * l.y
  if d > 1e-6 then
    return 1
  elseif d < -1e-6 then
    return 2
  end
  return nil
end

local function sorted_keys(set)
  local out = {}
  for k in pairs(set) do
    out[#out + 1] = k
  end
  table.sort(out)
  return out
end

--- Run the lane check. edges: engine/validate/flow's edge list; items: what each entity carries (flow's
--- state). Returns problems, warnings, lane state (id -> {[1] = set, [2] = set}).
function lanes.check(model, edges, items)
  local problems, warnings = {}, {}
  local lane = {}
  for _, e in ipairs(model.entities) do
    if LANED[e.kind] then
      lane[e.id] = { {}, {} }
      if e.kind == "input_port" and e.item then
        lane[e.id][1][e.item], lane[e.id][2][e.item] = true, true
      end
    end
  end

  -- feeders of each laned entity, to tell a curve from a side-load
  local feeders = {}
  for _, ed in ipairs(edges) do
    if LANED[ed.from.kind] and lane[ed.to.id] then
      feeders[ed.to.id] = feeders[ed.to.id] or {}
      table.insert(feeders[ed.to.id], ed.from)
    end
  end
  local function is_curve(t)
    if not CURVES[t.kind] then
      return false
    end
    local behind, sides = false, {}
    for _, f in ipairs(feeders[t.id] or {}) do
      if f.dir == t.dir then
        behind = true
      else
        sides[f.dir] = true
      end
    end
    local n = 0
    for _ in pairs(sides) do
      n = n + 1
    end
    return not behind and n == 1
  end

  -- each edge as a lane map: {from lane -> to lane} for belts; a fixed target lane for inserters and
  -- drills (nil: both, when the drop point is on the middle line)
  local moves = {}
  for _, ed in ipairs(edges) do
    local f, t = ed.from, ed.to
    if lane[t.id] and LANED[f.kind] then
      local map = { 1, 2 }
      local paired = f.kind == "underground" and f.io == "input" and t.kind == "underground"
      if not paired and f.dir ~= t.dir and not is_curve(t) then
        -- side-loaded: onto the lane on the side the feeder comes from
        local v = direction.vector(f.dir)
        local l = left_of(t.dir)
        local side = (-v.x * l.x - v.y * l.y) > 0 and 1 or 2
        map = { side, side }
      end
      moves[#moves + 1] = { from = f, to = t, map = map }
    elseif lane[t.id] and (f.kind == "inserter" or f.kind == "drill") then
      local p = f.kind == "inserter" and f.proto.insert_position or f.proto.drop
      local d = direction.rotate({ x = p[1], y = p[2] }, f.dir)
      moves[#moves + 1] = { from = f, to = t, drop = lane_at(t, f.x + d.x, f.y + d.y) or 0 }
    end
  end

  local changed = true
  while changed do
    changed = false
    for _, m in ipairs(moves) do
      local into = lane[m.to.id]
      if m.map then
        local out = lane[m.from.id]
        for k = 1, 2 do
          for item in pairs(out[k]) do
            if not into[m.map[k]][item] then
              into[m.map[k]][item] = true
              changed = true
            end
          end
        end
      else
        for item in pairs(items[m.from.id] or {}) do
          for k = 1, 2 do
            if (m.drop == 0 or m.drop == k) and not into[k][item] then
              into[k][item] = true
              changed = true
            end
          end
        end
      end
    end
  end

  -- where a mixed lane starts (a lane that got its items from no single lane before it), and whether
  -- it reaches a belt an inserter picks from (an error then; a warning when it only passes by)
  local feeds_pickup, stack = {}, {}
  for _, ed in ipairs(edges) do
    if ed.to.kind == "inserter" and lane[ed.from.id] and not feeds_pickup[ed.from.id] then
      feeds_pickup[ed.from.id] = true
      stack[#stack + 1] = ed.from
    end
  end
  local into_of = {}
  for _, m in ipairs(moves) do
    into_of[m.to.id] = into_of[m.to.id] or {}
    table.insert(into_of[m.to.id], m)
  end
  while #stack > 0 do
    local e = table.remove(stack)
    for _, m in ipairs(into_of[e.id] or {}) do
      if m.map and not feeds_pickup[m.from.id] then
        feeds_pickup[m.from.id] = true
        stack[#stack + 1] = m.from
      end
    end
  end
  local function inherited(e, k, got)
    for _, m in ipairs(into_of[e.id] or {}) do
      for j = 1, 2 do
        if m.map and m.map[j] == k then
          local all = true
          for _, item in ipairs(got) do
            all = all and lane[m.from.id][j][item] == true
          end
          if all then
            return true
          end
        end
      end
    end
    return false
  end
  for _, e in ipairs(model.entities) do
    for k = 1, 2 do
      local got = lane[e.id] and sorted_keys(lane[e.id][k]) or {}
      if #got > 1 and not inherited(e, k, got) then
        local message = string.format(
          "%s and %s meet on the %s lane of %s at %g, %g: one fills the lane and the other waits behind it",
          table.concat(got, ", ", 1, #got - 1),
          got[#got],
          k == 1 and "left" or "right",
          e.name,
          e.x,
          e.y
        )
        local list = feeds_pickup[e.id] and problems or warnings
        list[#list + 1] = { code = "lane-mixed", entity = e.id, position = { x = e.x, y = e.y }, message = message }
      end
    end
  end
  return problems, warnings, lane
end

return lanes
