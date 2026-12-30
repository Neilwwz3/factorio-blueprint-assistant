--- M15 part B: Auto for the goal "Adequate". Per tier the options are ordered cheapest first (the
--- slowest the player has researched first); the problem starts with the first of each, and moves up a
--- tier only when that gets past a refusal before routing (engine/solve.lua, solve.fits):
---   belt-too-slow   -> the next belt (with its underground: the same speed, engine/catalogue.lua)
---   area-too-small  -> the next machine, else the next inserter (fewer, faster machines)
--- In the common case the first of each fits, the same tiers a new player's defaults are.
--- Part C, the player's goal (the dialog): "adequate" (above), "best" (the fastest of each), "cheap"
--- (of the combinations that fit, the fewest raw materials for the rows' buildings), "dopest" (as
--- best; the mod passes every entity, researched or not).
local catalogue = require("engine.catalogue")
local solve = require("engine.solve")
local score = require("engine.score")

local auto_tiers = {}

local function copy(t)
  local out = {}
  for k, v in pairs(t) do
    out[k] = v
  end
  return out
end

--- raw: a problem (craft) whose tiers are set or not; options: { belt = {...}, machine = {...},
--- inserter = {...} } (any may be missing: that tier stays as given). Returns the problem with the
--- chosen tiers (a copy), and the names picked per tier.
function auto_tiers.pick(raw, pack, options, goal)
  goal = goal or "adequate"
  local at = {}
  for key, list in pairs(options) do
    if #list > 0 then
      at[key] = 1
    end
  end
  local function with_tiers()
    local p = copy(raw)
    p.tiers = copy(raw.tiers or {})
    for key, i in pairs(at) do
      p.tiers[key] = options[key][i]
    end
    if at.belt then
      p.tiers.underground = catalogue.belt_family(pack, p.tiers.belt) or p.tiers.underground
      p.tiers.splitter = nil -- follows the belt (engine/problem.lua)
    end
    return p
  end
  local function up(key)
    if at[key] and at[key] < #options[key] then
      at[key] = at[key] + 1
      return true
    end
    return false
  end
  local function picks(p)
    local out = {}
    for key in pairs(at) do
      out[key] = p.tiers[key]
    end
    return out
  end
  if goal == "best" or goal == "dopest" then
    for key in pairs(at) do
      at[key] = #options[key]
    end
    local p = with_tiers()
    return p, picks(p)
  end
  if goal == "cheap" then
    -- every combination (at most a few dozen; each check takes milliseconds), the cheapest that fits
    local keys = {}
    for key in pairs(at) do
      keys[#keys + 1] = key
    end
    table.sort(keys)
    local best_p, best_cost
    local function walk(i)
      if i > #keys then
        local p = with_tiers()
        local ok, layout = solve.fits(p, pack)
        if ok then
          local cost = layout and score.raw_cost(layout.entities, pack) or nil
          if not best_p or (cost and best_cost and cost < best_cost) then
            best_p, best_cost = p, cost
          end
        end
        return
      end
      for j = 1, #options[keys[i]] do
        at[keys[i]] = j
        walk(i + 1)
      end
    end
    walk(1)
    if best_p then
      return best_p, picks(best_p)
    end
    for key in pairs(at) do
      at[key] = 1 -- nothing fits: the slowest, and the solve says why
    end
    local p = with_tiers()
    return p, picks(p)
  end
  local p = with_tiers()
  for _ = 1, 20 do
    local ok, errors = solve.fits(p, pack)
    if ok then
      break
    end
    local codes = {}
    for _, e in ipairs(errors or {}) do
      codes[e.code] = true
    end
    local moved = false
    if codes["belt-too-slow"] then
      moved = up("belt")
    end
    -- (M12: no faster belt, but rows that are too big for the area: double-sided rows may fit with faster
    -- machines; and so does a best-effort target at the most the lanes carry)
    if not moved and codes["area-too-small"] then
      moved = up("machine") or up("inserter")
    end
    if not moved then
      break -- nothing better to try: the solve says why
    end
    p = with_tiers()
  end
  return p, picks(p)
end

return auto_tiers
