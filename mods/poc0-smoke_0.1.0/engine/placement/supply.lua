--- #27: several input ports of one item. Barry: use belt balancers between the ports and the rows,
--- even when the counts are equal; ports on opposite sides, or more than 20 tiles apart, get their own.
---
--- 1. The ports are grouped: same facing, each within GROUP_DISTANCE tiles of another of the group.
--- 2. The rows that need the item are shared out over the groups, by their number of ports, each row
---    to the nearest group that still has room.
--- 3. In a group, the ports are taken in pairs (across the flow, in order). Each pair gets a balancer
---    in front of it (engine/placement/balancer): 2 -> 2 when two rows can share it, 2 -> 1 (both
---    belts onto one, one lane each) when there are fewer rows than ports; four ports for one row: a
---    4 -> 1 balancer. A port left over feeds rows by itself.
--- 4. Each balancer output (or lone port) is a source for its share of the group's rows, in order
---    across the flow; one that serves several rows gets a fan of splitters (engine/routing).
local direction = require("engine.model.direction")
local balancer = require("engine.placement.balancer")

local supply = {}

supply.GROUP_DISTANCE = 20

-- the coordinate across the flow of a direction (where ports stand side by side)
local function across(dir, x, y)
  return (dir == direction.NORTH or dir == direction.SOUTH) and x or y
end

local function first_goal(d)
  local g = d.goals[1]
  return g.x, g.y
end

--- Group sources (each {x, y, dir, from_x, from_y, label}: the tile in front of a port) by facing and
--- distance. Returns groups, each a list of sources sorted across the flow.
function supply.groups(sources)
  local list = {}
  for _, s in ipairs(sources) do
    list[#list + 1] = s
  end
  table.sort(list, function(a, b)
    if a.dir ~= b.dir then
      return a.dir < b.dir
    end
    local ka, kb = across(a.dir, a.x, a.y), across(b.dir, b.x, b.y)
    if ka ~= kb then
      return ka < kb
    end
    return a.x + a.y < b.x + b.y
  end)
  local groups = {}
  for _, s in ipairs(list) do
    local home
    for _, g in ipairs(groups) do
      if g[1].dir == s.dir then
        for _, t in ipairs(g) do
          if math.abs(t.x - s.x) + math.abs(t.y - s.y) <= supply.GROUP_DISTANCE then
            home = g
          end
        end
      end
      if home then
        break
      end
    end
    if home then
      home[#home + 1] = s
    else
      groups[#groups + 1] = { s }
    end
  end
  return groups
end

--- Share users (demands with goals) over the groups: by number of ports (largest remainders), each
--- user to the nearest group with room. Returns a list per group.
function supply.share(groups, users)
  local n, m = 0, #users
  for _, g in ipairs(groups) do
    n = n + #g
  end
  local room, given = {}, 0
  local rest = {}
  for i, g in ipairs(groups) do
    local exact = m * #g / n
    room[i] = math.floor(exact)
    given = given + room[i]
    rest[#rest + 1] = { i = i, frac = exact - room[i] }
  end
  table.sort(rest, function(a, b)
    if a.frac ~= b.frac then
      return a.frac > b.frac
    end
    return a.i < b.i
  end)
  for k = 1, m - given do
    room[rest[k].i] = room[rest[k].i] + 1
  end
  local sorted = {}
  for _, d in ipairs(users) do
    sorted[#sorted + 1] = d
  end
  table.sort(sorted, function(a, b)
    local ax, ay = first_goal(a)
    local bx, by = first_goal(b)
    if ay ~= by then
      return ay < by
    end
    return ax < bx
  end)
  local out = {}
  for i = 1, #groups do
    out[i] = {}
  end
  for _, d in ipairs(sorted) do
    local ux, uy = first_goal(d)
    local best, best_d
    for i, g in ipairs(groups) do
      if room[i] > 0 then
        local cx, cy = 0, 0
        for _, s in ipairs(g) do
          cx, cy = cx + s.x, cy + s.y
        end
        cx, cy = cx / #g, cy / #g
        local dist = math.abs(cx - ux) + math.abs(cy - uy)
        if not best_d or dist < best_d then
          best, best_d = i, dist
        end
      end
    end
    room[best] = room[best] - 1
    table.insert(out[best], d)
  end
  return out
end

--- Plan one group: its balancers and the sources they give. ports: the group (sorted across the flow);
--- users: its demands; free(x, y): may this tile be used; tiers: {belt, splitter}.
--- Returns { sources = { {source, users} }, nets = port -> balancer nets, entities, tiles } or nil.
function supply.plan_group(ports, users, free, tiers, item)
  local m = #users
  local out = { sources = {}, nets = {}, entities = {}, tiles = {} }
  if m == 0 then
    return out
  end
  local dir = ports[1].dir
  -- the pieces: pairs of ports with a balancer, or a lone port; how many sources each gives
  local pieces = {}
  local k = 1
  while k <= #ports do
    if k + 1 <= #ports then
      pieces[#pieces + 1] = { ports = { ports[k], ports[k + 1] }, outs = 2 }
      k = k + 2
    else
      pieces[#pieces + 1] = { ports = { ports[k] }, outs = 1 }
      k = k + 1
    end
  end
  local total = 0
  for _, p in ipairs(pieces) do
    total = total + p.outs
  end
  -- fewer rows than ports: merge pairs (2 -> 1), from the last one back
  for i = #pieces, 1, -1 do
    if total > m and pieces[i].outs == 2 then
      pieces[i].outs, total = 1, total - 1
    end
  end
  -- four ports for one row: one 4 -> 1 balancer
  if total > m and #ports == 4 and m == 1 then
    pieces = { { ports = ports, outs = 1 } }
  end
  local used = {}
  local function ok(x, y)
    return not used[x .. "," .. y] and free(x, y)
  end
  local v = direction.vector(dir)
  local u = direction.vector((dir + 4) % 16)
  for _, piece in ipairs(pieces) do
    if #piece.ports == 1 then
      out.sources[#out.sources + 1] = { source = piece.ports[1] }
    else
      local block = balancer.oriented(assert(balancer.block(#piece.ports, piece.outs)), dir)
      -- where: in front of the ports, as near as there is room (all its tiles, the tiles before its
      -- inputs and after its outputs free)
      local cx, cy = 0, 0
      for _, s in ipairs(piece.ports) do
        cx, cy = cx + s.x, cy + s.y
      end
      -- the ports' middle, in tile units (a tile's centre is at +0.5): the block goes straight ahead
      local mid_x, mid_y = cx / #piece.ports + 0.5, cy / #piece.ports + 0.5
      cx, cy = math.floor(cx / #piece.ports), math.floor(cy / #piece.ports)
      local at, best
      for by = cy - 16, cy + 16 do
        for bx = cx - 16, cx + 16 do
          -- every tile of it in front of the ports (at least one tile past the tiles before them)
          local near, fits = math.huge, true
          local function check(x, y)
            fits = fits and ok(x, y)
            near = math.min(near, (x - cx) * v.x + (y - cy) * v.y)
          end
          for _, part in ipairs(block.parts) do
            for _, t in ipairs(part.tiles) do
              check(bx + t[1], by + t[2])
            end
          end
          for _, t in ipairs(block.inputs) do
            local tv = direction.vector(t.dir)
            check(bx + t.x - tv.x, by + t.y - tv.y)
          end
          for _, t in ipairs(block.outputs) do
            check(bx + t.x, by + t.y)
          end
          -- in front of every splitter: its own tiles or free (an output it leaves free stays empty)
          local own = {}
          for _, part in ipairs(block.parts) do
            for _, t in ipairs(part.tiles) do
              own[t[1] .. "," .. t[2]] = true
            end
          end
          for _, part in ipairs(block.parts) do
            if part.kind == "splitter" then
              for _, t in ipairs(part.tiles) do
                if not own[(t[1] + v.x) .. "," .. (t[2] + v.y)] then
                  fits = fits and ok(bx + t[1] + v.x, by + t[2] + v.y)
                end
              end
            end
          end
          if fits and near >= 1 then
            local mx, my = bx + block.width / 2, by + block.height / 2
            local lateral = math.abs((mx - mid_x) * u.x + (my - mid_y) * u.y)
            local score = near + lateral
            if not best or score < best then
              at, best = { bx, by }, score
            end
          end
        end
      end
      if not at then
        return nil
      end
      local bx, by = at[1], at[2]
      for _, part in ipairs(block.parts) do
        for _, t in ipairs(part.tiles) do
          used[(bx + t[1]) .. "," .. (by + t[2])] = true
          out.tiles[#out.tiles + 1] = { bx + t[1], by + t[2] }
        end
      end
      for _, t in ipairs(block.inputs) do
        local tv = direction.vector(t.dir)
        used[(bx + t.x - tv.x) .. "," .. (by + t.y - tv.y)] = true
        -- the tile before an input stays clear of other fans too
        out.tiles[#out.tiles + 1] = { bx + t.x - tv.x, by + t.y - tv.y }
      end
      -- the outputs stay usable (a fan may stand there); a splitter output the block leaves free is kept
      local is_output = {}
      for _, t in ipairs(block.outputs) do
        used[(bx + t.x) .. "," .. (by + t.y)] = true
        is_output[(bx + t.x) .. "," .. (by + t.y)] = true
      end
      for _, part in ipairs(block.parts) do
        if part.kind == "splitter" then
          for _, t in ipairs(part.tiles) do
            local fx, fy = bx + t[1] + v.x, by + t[2] + v.y
            if not used[fx .. "," .. fy] and not is_output[fx .. "," .. fy] then
              used[fx .. "," .. fy] = true
              out.tiles[#out.tiles + 1] = { fx, fy }
            end
          end
        end
      end
      for _, e in ipairs(balancer.entities(block, bx, by, tiers)) do
        out.entities[#out.entities + 1] = e
      end
      -- the ports to the balancer's inputs, in order across the flow
      local t_in = {}
      for _, t in ipairs(block.inputs) do
        t_in[#t_in + 1] = t
      end
      table.sort(t_in, function(a, b)
        return across(dir, a.x, a.y) < across(dir, b.x, b.y)
      end)
      for i, s in ipairs(piece.ports) do
        local t = t_in[i]
        local tv = direction.vector(t.dir)
        out.nets[#out.nets + 1] = {
          item = item,
          from = s,
          goals = { { x = bx + t.x, y = by + t.y, dirs = { [t.dir] = true } } },
          -- (the port's own front tile too: no other belt crosses this short way in)
          reserve = { { x = bx + t.x - tv.x, y = by + t.y - tv.y }, { x = s.x, y = s.y } },
          label = s.label .. " -> balancer",
        }
      end
      local t_out = {}
      for _, t in ipairs(block.outputs) do
        t_out[#t_out + 1] = t
      end
      table.sort(t_out, function(a, b)
        return across(dir, a.x, a.y) < across(dir, b.x, b.y)
      end)
      for i, t in ipairs(t_out) do
        out.sources[#out.sources + 1] = {
          source = {
            x = bx + t.x,
            y = by + t.y,
            dir = t.dir,
            from_x = bx + t.feeder[1],
            from_y = by + t.feeder[2],
            label = item .. " balancer output " .. i,
          },
        }
      end
    end
  end
  -- the rows to the sources, in order across the flow, as evenly as possible
  local sorted = {}
  for _, d in ipairs(users) do
    sorted[#sorted + 1] = d
  end
  table.sort(sorted, function(a, b)
    local ax, ay = first_goal(a)
    local bx, by = first_goal(b)
    local ka, kb = across(dir, ax, ay), across(dir, bx, by)
    if ka ~= kb then
      return ka < kb
    end
    return ax + ay < bx + by
  end)
  table.sort(out.sources, function(a, b)
    return across(dir, a.source.x, a.source.y) < across(dir, b.source.x, b.source.y)
  end)
  local s_count = math.min(#out.sources, #sorted)
  local next_user = 1
  for i = 1, s_count do
    local share = math.floor(#sorted / s_count) + (i <= #sorted % s_count and 1 or 0)
    out.sources[i].users = {}
    for _ = 1, share do
      table.insert(out.sources[i].users, sorted[next_user])
      next_user = next_user + 1
    end
  end
  for i = s_count + 1, #out.sources do
    out.sources[i].users = {}
  end
  return out
end

return supply
