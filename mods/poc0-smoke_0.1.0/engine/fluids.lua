--- M13: fluids. Pipes from fluid inputs to fluid outputs, never letting two fluids touch.
---
--- In the game, fluid entities next to each other join when both have a connection facing the other:
--- a pipe has one on all four sides, a pipe-to-ground only on its open side (its `direction`) and
--- under the ground towards its partner. Two fluids that join mix, and untangling that costs the
--- player a lot of time. So the router never puts a piece where it would face a piece of another fluid
--- that faces it back, and the validator checks the result network by network.
---
--- Problem (kind "fluid"): inputs and outputs {fluid, position, direction} (a pipe on that tile; the
--- fluid enters an input moving `direction`, and leaves an output moving `direction`; an output with
--- `conn = true` is a machine's fluid connection instead: one side only, `direction`, on the machine's
--- tile, no pipe placed), keep (optional: machine connections no fluid may reach, {position,
--- direction}: a recipe does not use them), area, obstacles
--- (tiles nothing may stand on; pipes may pass under them with pipe-to-ground), tiers {pipe,
--- underground}. Every output needs an input of its fluid. Outputs of a fluid that is already piped
--- branch off that fluid's pipes.
local direction = require("engine.model.direction")
local heap = require("engine.model.heap")
local issues = require("engine.issues")
local catalogue = require("engine.catalogue")

local fluids = {}

local function key(x, y)
  return x .. "," .. y
end

local DIRS = { direction.NORTH, direction.EAST, direction.SOUTH, direction.WEST }

local function vec(d)
  return direction.vector(d)
end

local function back(d)
  return (d + 8) % 16
end

-- does the piece at tile (x, y) have a connection facing the neighbouring tile in direction d?
local function faces(piece, d)
  if piece.kind == "pipe" then
    return true
  end
  return piece.dir == d -- pipe-to-ground: only its open side
end

--- Load and check a fluid problem. Returns problem or nil, issues.
function fluids.load(raw, pack)
  local errs = {}
  local function err(code, message, hint)
    errs[#errs + 1] = issues.new(code, message, hint)
  end
  local p = { kind = "fluid", inputs = {}, outputs = {}, area = raw.area, obstacles = raw.obstacles or {} }
  local t = raw.tiers or {}
  local pipe, ptg = catalogue.pipes(pack) -- M15: the game's pipes, whatever their names
  p.tiers = { pipe = t.pipe or pipe, underground = t.underground or ptg }
  if not (pack.pipes and pack.pipes[p.tiers.pipe]) then
    err(
      "unknown-tier",
      "the game pack knows no pipe " .. tostring(p.tiers.pipe),
      "set tiers.pipe to a pipe of the game"
    )
  end
  local ug = pack.pipes and pack.pipes[p.tiers.underground]
  if not (ug and ug.underground) then
    err(
      "unknown-tier",
      "the game pack knows no pipe-to-ground " .. tostring(p.tiers.underground),
      "set tiers.underground to a pipe-to-ground of the game"
    )
  end
  p.reach = ug and ug.underground or 0
  if type(raw.area) ~= "table" then
    err("bad-area", "a fluid problem needs an area", "add area: [[x1, y1], [x2, y2]]")
  end
  local fluids_in = {}
  p.keep = {}
  for _, list in ipairs({ { raw.inputs, p.inputs }, { raw.outputs, p.outputs }, { raw.keep, p.keep } }) do
    for _, port in ipairs(list[1] or {}) do
      list[2][#list[2] + 1] = {
        fluid = port.fluid,
        x = math.floor(port.position.x),
        y = math.floor(port.position.y),
        dir = port.direction or 0,
        position = port.position,
        direction = port.direction or 0,
        conn = port.conn or list[2] == p.keep or nil,
      }
    end
  end
  for _, inp in ipairs(p.inputs) do
    fluids_in[inp.fluid] = true
  end
  -- ports are pipes: two of different fluids side by side would join before any pipe is laid
  local all = {}
  for _, list in ipairs({ p.inputs, p.outputs }) do
    for _, port in ipairs(list) do
      all[#all + 1] = port
    end
  end
  for i, u in ipairs(all) do
    for j = i + 1, #all do
      local w = all[j]
      -- (a machine's connection faces one way only: it never touches a neighbour by itself)
      if u.fluid ~= w.fluid and not u.conn and not w.conn and math.abs(u.x - w.x) + math.abs(u.y - w.y) == 1 then
        err(
          "fluid-ports-touch",
          string.format("the %s and %s ports are next to each other: their pipes would join", u.fluid, w.fluid),
          "leave at least one tile between ports of different fluids"
        )
      end
    end
  end
  if #p.outputs == 0 then
    err("missing-output", "a fluid problem needs an output", "add an output with a fluid")
  end
  for _, o in ipairs(p.outputs) do
    if not fluids_in[o.fluid] then
      err("missing-input", "nothing supplies " .. tostring(o.fluid), "add an input for " .. tostring(o.fluid))
    end
  end
  if #errs > 0 then
    return nil, errs
  end
  return p, {}
end

--- Route the pipes. Returns entities (blueprint entities without entity_number) or nil, issues.
--- With p.optional (oil fields): an output no route reaches is left out (its pipe too) instead of
--- failing; the third result lists those outputs.
function fluids.route(p)
  local a = p.area
  local blocked = {}
  for _, t in ipairs(p.obstacles) do
    blocked[key(t.x, t.y)] = true
  end
  -- placed pieces by tile: {kind = "pipe" | "ug", dir (ug: open side), fluid}
  local placed = {}
  local entities = {}
  local ugs = {} -- placed pipe-to-ground, for the "nothing between a pair" rule: {x, y, dir}
  -- the same, by column and by row; and the pairs (their two ends), by column and by row
  local ugs_at_x, ugs_at_y, pairs_at_x, pairs_at_y = {}, {}, {}, {}
  local function add_to(index, k, v)
    index[k] = index[k] or {}
    index[k][#index[k] + 1] = v
  end
  local function inside(x, y)
    return x >= a[1][1] and y >= a[1][2] and x < a[2][1] and y < a[2][2]
  end
  local function put(x, y, piece)
    placed[key(x, y)] = piece
    if piece.kind == "pipe" then
      entities[#entities + 1] = { name = p.tiers.pipe, position = { x = x + 0.5, y = y + 0.5 } }
    else
      local e = { name = p.tiers.underground, position = { x = x + 0.5, y = y + 0.5 } }
      if piece.dir ~= 0 then
        e.direction = piece.dir
      end
      entities[#entities + 1] = e
      local u = { x = x, y = y, dir = piece.dir }
      ugs[#ugs + 1] = u
      add_to(ugs_at_x, x, u)
      add_to(ugs_at_y, y, u)
    end
  end
  -- the ports are pipes of their fluid from the start: other fluids keep away from them
  for _, port in ipairs(p.inputs) do
    if not placed[key(port.x, port.y)] then
      put(port.x, port.y, { kind = "pipe", fluid = port.fluid })
    end
  end
  for _, port in ipairs(p.outputs) do
    if port.conn then
      placed[key(port.x, port.y)] = { kind = "conn", dir = port.dir, fluid = port.fluid }
    elseif not placed[key(port.x, port.y)] then
      put(port.x, port.y, { kind = "pipe", fluid = port.fluid })
    end
  end
  -- connections no fluid may reach: as a piece of no fluid, which every fluid keeps away from
  for _, k in ipairs(p.keep or {}) do
    placed[key(k.x, k.y)] = { kind = "conn", dir = k.dir, fluid = "" }
  end
  -- may a piece of `fluid` stand on (x, y)? `open`: the directions it has a connection on (a pipe:
  -- all four). It must not face, or be faced by, a piece of another fluid.
  local function free(x, y)
    return inside(x, y) and not blocked[key(x, y)] and not placed[key(x, y)]
  end
  local function safe(x, y, fluid, open, extra)
    for _, d in ipairs(DIRS) do
      local v = vec(d)
      local nk = key(x + v.x, y + v.y)
      local n = placed[nk] or (extra and extra[nk])
      if n and n.fluid ~= fluid then
        -- they join when both face each other
        if open[d] and faces(n, back(d)) then
          return false
        end
      end
    end
    return true
  end
  local ALL = { [direction.NORTH] = true, [direction.EAST] = true, [direction.SOUTH] = true, [direction.WEST] = true }
  -- would a pipe-to-ground pair from (x1, y1) to (x2, y2) on an axis cross another pair's line, or
  -- would a pipe-to-ground land between another pair? (pairs join with the nearest one in line)
  local function ug_line_clear(x1, y1, x2, y2)
    if x1 == x2 then
      for _, u in ipairs(ugs_at_x[x1] or {}) do
        if u.y > math.min(y1, y2) and u.y < math.max(y1, y2) then
          return false
        end
      end
    else
      for _, u in ipairs(ugs_at_y[y1] or {}) do
        if u.x > math.min(x1, x2) and u.x < math.max(x1, x2) then
          return false
        end
      end
    end
    return true
  end
  local function lands_between_pair(x, y)
    -- a new pipe-to-ground between the ends of an existing pair, whichever way it faces: the validator
    -- (as the game) pairs an end with the first pipe-to-ground in line, so one across the line would
    -- split the pair (as #23 for belts)
    for _, pr in ipairs(pairs_at_x[x] or {}) do
      if y > pr[1] and y < pr[2] then
        return true
      end
    end
    for _, pr in ipairs(pairs_at_y[y] or {}) do
      if x > pr[1] and x < pr[2] then
        return true
      end
    end
    return false
  end

  -- every output, in a fixed order: sorted by fluid (p.fluid_order first, if given), then position
  local order = {}
  for _, o in ipairs(p.outputs) do
    order[#order + 1] = o
  end
  local rank = {}
  for i, f in ipairs(p.fluid_order or {}) do
    rank[f] = i
  end
  table.sort(order, function(u, v)
    if u.fluid ~= v.fluid then
      local ru, rv = rank[u.fluid] or math.huge, rank[v.fluid] or math.huge
      if ru ~= rv then
        return ru < rv
      end
      return u.fluid < v.fluid
    end
    if u.y ~= v.y then
      return u.y < v.y
    end
    return u.x < v.x
  end)
  local unrouted = {} -- p.optional: outputs no route reaches
  local connected = {} -- tiles joined to a fluid's input, per fluid
  for _, inp in ipairs(p.inputs) do
    connected[inp.fluid] = connected[inp.fluid] or {}
    connected[inp.fluid][key(inp.x, inp.y)] = { x = inp.x, y = inp.y }
  end
  for _, o in ipairs(order) do
    local F = o.fluid
    -- already joined (an output next to the network)?
    local done_already = false
    local found
    for _, d in ipairs(DIRS) do
      local v = vec(d)
      local n = connected[F][key(o.x + v.x, o.y + v.y)]
      local piece = n and placed[key(n.x, n.y)]
      if piece and faces(piece, back(d)) and (not o.conn or o.dir == d) then
        done_already = true
      end
    end
    if not done_already then
      -- A*: a node is a placed piece of fluid F from which the pipe goes on: a pipe (any side) or the
      -- exit of a pipe-to-ground (only straight on). A path that would put two pieces on one tile (a
      -- pipe, and later a pipe-to-ground there) is searched again with that tile avoided.
      local avoid = {}
      local parent
      local starts = {}
      for _, t in pairs(connected[F]) do
        starts[#starts + 1] = t
      end
      table.sort(starts, function(u, w) -- a fixed order: never the order of pairs()
        if u.y ~= w.y then
          return u.y < w.y
        end
        return u.x < w.x
      end)
      for _ = 1, 20 do
        local open = heap.new()
        parent = {}
        local seen = {}
        local function h(x, y)
          return math.abs(x - o.x) + math.abs(y - o.y)
        end
        for _, t in ipairs(starts) do
          local piece = placed[key(t.x, t.y)]
          local id = "s" .. key(t.x, t.y)
          parent[id] = { start = true }
          heap.push(open, h(t.x, t.y), { id = id, x = t.x, y = t.y, g = 0, piece = piece })
        end
        found = nil
        local expansions = 0
        while not heap.empty(open) do
          local cur = heap.pop(open)
          ---@cast cur -nil
          expansions = expansions + 1
          if expansions > (p.max_expansions or 200000) then
            break
          end
          -- a budget shared by every output (and every try): the game does this in one tick
          if p.budget then
            p.budget.left = p.budget.left - 1
            if p.budget.left < 0 then
              break
            end
          end
          -- reached: the current piece faces the output, which faces it back (a pipe)
          local dx, dy = o.x - cur.x, o.y - cur.y
          if math.abs(dx) + math.abs(dy) == 1 then
            local d = (dx == 1 and direction.EAST)
              or (dx == -1 and direction.WEST)
              or (dy == 1 and direction.SOUTH)
              or direction.NORTH
            if faces(cur.piece, d) and (not o.conn or o.dir == back(d)) then
              found = cur
              break
            end
          end
          -- the tiles on this node's own path: no new piece may go on one of them (a pipe where the path
          -- already has a pipe-to-ground, or the reverse)
          local on_path = {}
          local walk = cur.id
          while parent[walk] and not parent[walk].start do
            local st = parent[walk]
            on_path[key(st.x, st.y)] = true
            if st.ex then
              on_path[key(st.ex, st.ey)] = true
            end
            walk = st.from
          end
          local dirs = cur.piece.kind == "pipe" and DIRS or { cur.piece.dir }
          for _, d in ipairs(dirs) do
            local v = vec(d)
            local tx, ty = cur.x + v.x, cur.y + v.y
            local kt = key(tx, ty)
            if free(tx, ty) and not avoid[kt] and not on_path[kt] then
              -- a pipe on (tx, ty). Its state includes the side it was entered from: two paths to one
              -- tile then stay apart, one of which may still put a pipe-to-ground beside it.
              local id = "p" .. kt .. ":" .. d
              if not seen[id] and safe(tx, ty, F, ALL) then
                seen[id] = true
                parent[id] = { from = cur.id, kind = "pipe", x = tx, y = ty }
                local g = cur.g + 1
                heap.push(open, g + h(tx, ty), { id = id, x = tx, y = ty, g = g, piece = { kind = "pipe", fluid = F } })
              end
              -- a pipe-to-ground pair: entry on (tx, ty) open towards cur, exit k tiles on, open onwards
              if safe(tx, ty, F, { [back(d)] = true }) and not lands_between_pair(tx, ty) then
                local exit_open = { [d] = true }
                for k = 2, p.reach do
                  local ex, ey = tx + v.x * k, ty + v.y * k
                  if not inside(ex, ey) then
                    break
                  end
                  -- (a pipe-to-ground between them: no longer pair goes past it either)
                  if not ug_line_clear(tx, ty, ex, ey) then
                    break
                  end
                  local ke = key(ex, ey)
                  if free(ex, ey) and not avoid[ke] and not on_path[ke] then
                    local eid = "u" .. kt .. ">" .. ke
                    if not seen[eid] and safe(ex, ey, F, exit_open) and not lands_between_pair(ex, ey) then
                      seen[eid] = true
                      parent[eid] = { from = cur.id, kind = "ug", x = tx, y = ty, ex = ex, ey = ey, dir = d }
                      local g = cur.g + 3
                      heap.push(
                        open,
                        g + h(ex, ey),
                        { id = eid, x = ex, y = ey, g = g, piece = { kind = "ug", dir = d, fluid = F } }
                      )
                    end
                  end
                end
              end
            end
          end
        end
        if not found then
          break
        end
        -- the path's tiles, each once
        local on_path, twice = {}, nil
        local walk = found.id
        while parent[walk] and not parent[walk].start do
          local st = parent[walk]
          for _, t in ipairs(st.kind == "pipe" and { { st.x, st.y } } or { { st.x, st.y }, { st.ex, st.ey } }) do
            local k = key(t[1], t[2])
            twice = on_path[k] and k or twice
            on_path[k] = true
          end
          walk = st.from
        end
        if not twice then
          break
        end
        avoid[twice] = true
        found = nil
      end
      if not found and p.optional then
        unrouted[#unrouted + 1] = o
      elseif not found then
        return nil,
          {
            issues.new(
              "no-route",
              "no pipe route for "
                .. F
                .. " to its output at "
                .. o.x
                .. ", "
                .. o.y
                .. " without touching another fluid",
              "make the area larger, or move the ports apart: pipes of different fluids must not touch"
            ),
          }
      end
      local chain = {}
      local id = found and found.id
      while parent[id] and not parent[id].start do
        table.insert(chain, 1, parent[id])
        id = parent[id].from
      end
      for _, step in ipairs(chain) do
        if step.kind == "pipe" then
          put(step.x, step.y, { kind = "pipe", fluid = F })
          connected[F][key(step.x, step.y)] = { x = step.x, y = step.y }
        else
          put(step.x, step.y, { kind = "ug", dir = back(step.dir), fluid = F })
          put(step.ex, step.ey, { kind = "ug", dir = step.dir, fluid = F })
          if step.x == step.ex then
            add_to(pairs_at_x, step.x, { math.min(step.y, step.ey), math.max(step.y, step.ey) })
          else
            add_to(pairs_at_y, step.y, { math.min(step.x, step.ex), math.max(step.x, step.ex) })
          end
          connected[F][key(step.x, step.y)] = { x = step.x, y = step.y }
          connected[F][key(step.ex, step.ey)] = { x = step.ex, y = step.ey }
        end
      end
    end
    if found or done_already then
      connected[F][key(o.x, o.y)] = { x = o.x, y = o.y }
    end
  end
  if #unrouted > 0 then
    -- drop the pipes of the outputs left out
    local drop = {}
    for _, o in ipairs(unrouted) do
      drop[key(o.x, o.y)] = true
    end
    local kept = {}
    for _, e in ipairs(entities) do
      if not drop[key(math.floor(e.position.x), math.floor(e.position.y))] then
        kept[#kept + 1] = e
      end
    end
    entities = kept
  end
  return entities, {}, unrouted
end

--- Check pipes: which pieces join (both face each other; pipe-to-ground pairs under the ground), and
--- that no network holds two fluids and every output's network holds its fluid's input.
--- entities: blueprint entities (pipes and pipe-to-ground); inputs/outputs as in the problem.
--- Returns {ok, errors = issues}.
function fluids.validate(entities, p, pack)
  local pieces = {}
  local list = {}
  for _, e in ipairs(entities) do
    local x, y = math.floor(e.position.x), math.floor(e.position.y)
    local piece = { x = x, y = y }
    if pack.pipes[e.name] and pack.pipes[e.name].underground then
      piece.kind, piece.dir, piece.reach = "ug", e.direction or 0, pack.pipes[e.name].underground
    else
      piece.kind = "pipe"
    end
    pieces[key(x, y)] = piece
    list[#list + 1] = piece
  end
  -- machines' fluid connections (one side each), used or not
  for _, group in ipairs({ p.inputs, p.outputs, p.keep or {} }) do
    for _, c in ipairs(group) do
      if c.conn then
        local piece = { x = c.x, y = c.y, kind = "conn", dir = c.dir }
        pieces[key(c.x, c.y)] = piece
        list[#list + 1] = piece
      end
    end
  end
  local parent = {}
  local function find(k)
    while parent[k] and parent[k] ~= k do
      k = parent[k]
    end
    return k
  end
  local function union(a, b)
    local ra, rb = find(a), find(b)
    if ra ~= rb then
      parent[ra] = rb
    end
  end
  for _, piece in ipairs(list) do
    local k = key(piece.x, piece.y)
    parent[k] = parent[k] or k
    for _, d in ipairs(DIRS) do
      local v = vec(d)
      local nk = key(piece.x + v.x, piece.y + v.y)
      local n = pieces[nk]
      if n and faces(piece, d) and faces(n, back(d)) then
        parent[nk] = parent[nk] or nk
        union(k, nk)
      end
    end
    if piece.kind == "ug" then
      -- the partner: the nearest pipe-to-ground under the ground (away from the open side), facing back
      local u = (piece.dir + 8) % 16
      local v = vec(u)
      for k2 = 1, piece.reach do
        local n = pieces[key(piece.x + v.x * k2, piece.y + v.y * k2)]
        if n and n.kind == "ug" then
          if n.dir == u then
            local nk = key(n.x, n.y)
            parent[nk] = parent[nk] or nk
            union(k, nk)
          end
          break
        end
      end
    end
  end
  local errors = {}
  local fluid_of = {}
  for _, port in ipairs(p.inputs) do
    local r = find(key(port.x, port.y))
    if fluid_of[r] and fluid_of[r] ~= port.fluid then
      errors[#errors + 1] = issues.new(
        "fluids-mix",
        port.fluid .. " and " .. fluid_of[r] .. " are in one pipe network",
        "keep pipes of different fluids apart"
      )
    end
    fluid_of[r] = port.fluid
  end
  for _, port in ipairs(p.outputs) do
    local r = find(key(port.x, port.y))
    if fluid_of[r] ~= port.fluid then
      errors[#errors + 1] = issues.new(
        fluid_of[r] and "fluids-mix" or "output-unfed",
        "the output for "
          .. port.fluid
          .. " at "
          .. port.x
          .. ", "
          .. port.y
          .. " gets "
          .. tostring(fluid_of[r] or "nothing"),
        "route a pipe from the " .. port.fluid .. " input"
      )
    end
  end
  for _, k in ipairs(p.keep or {}) do
    local f = fluid_of[find(key(k.x, k.y))]
    if f then
      errors[#errors + 1] = issues.new(
        "fluids-mix",
        "a machine's unused fluid connection at " .. k.x .. ", " .. k.y .. " gets " .. f,
        "keep pipes away from fluid connections a recipe does not use"
      )
    end
  end
  return { ok = #errors == 0, errors = errors }
end

-- the ports' entity names (the mod's prototypes); the engine places them on the port tiles
fluids.INPUT_PORT = "interpose-fluid-input-port"
fluids.OUTPUT_PORT = "interpose-fluid-output-port"
fluids.PORT_TAG = "interpose_item" -- as engine/blueprint.lua PORT_ITEM_TAG: the port's fluid

--- Solve a fluid problem: returns result {blueprint, report, plan, layout, warnings} or nil, issues.
function fluids.solve(raw, pack)
  local p, errors = fluids.load(raw, pack)
  if not p then
    return nil, errors
  end
  local entities
  entities, errors = fluids.route(p)
  if not entities then
    return nil, errors
  end
  -- the pipes on the port tiles are the ports themselves
  local port_at = {}
  for _, list in ipairs({ { p.inputs, fluids.INPUT_PORT }, { p.outputs, fluids.OUTPUT_PORT } }) do
    for _, port in ipairs(list[1]) do
      port_at[key(port.x, port.y)] = { name = list[2], fluid = port.fluid }
    end
  end
  for i, e in ipairs(entities) do
    e.entity_number = i
    local port = port_at[key(math.floor(e.position.x), math.floor(e.position.y))]
    if port then
      e.name, e.tags = port.name, { [fluids.PORT_TAG] = port.fluid }
    end
  end
  local report = fluids.validate(entities, p, pack)
  if not report.ok then
    return nil,
      {
        issues.new(
          "internal",
          "the pipes do not validate: " .. report.errors[1].message,
          "please report this, with the problem file"
        ),
      }
  end
  local label = {}
  for _, o in ipairs(p.outputs) do
    label[#label + 1] = o.fluid
  end
  return {
    blueprint = {
      blueprint = {
        item = "blueprint",
        label = "Interpose: pipes for " .. table.concat(label, ", "),
        entities = entities,
      },
    },
    report = report,
    plan = { steps = {}, inputs = {}, warnings = {} },
    layout = { rows = {}, entities = entities },
    warnings = {},
  }, {}
end

return fluids
