-- PoC-0 task 3: what does `belts[#belts]` resolve to under this mod set (base 2.1.24)?
-- The selection logic below is a VERBATIM copy of mod/interpose/prototypes/ports.lua lines 12-53
-- (placing_item + buildable + the belt/pipe picks), run at data-final-fixes so it sees every loaded
-- mod's prototypes exactly like Interpose's own data stage does. The result goes to the game log.
local function placing_item(entity_name)
  local found
  for _, group in ipairs({ "item", "item-with-entity-data" }) do
    for name, i in pairs(data.raw[group] or {}) do
      if i.place_result == entity_name and (not found or name < found.name) then
        found = i
      end
    end
  end
  return found
end

local function buildable(type_name, key)
  local list = {}
  for name, e in pairs(data.raw[type_name] or {}) do
    local item = not e.hidden and not name:find("^interpose%-") and placing_item(name)
    if item then
      list[#list + 1] = { entity = e, item = item }
    end
  end
  table.sort(list, function(a, b)
    local ka, kb = key(a.entity), key(b.entity)
    if ka ~= kb then
      return ka < kb
    end
    return a.entity.name < b.entity.name
  end)
  return list
end

local belts = buildable("transport-belt", function(e)
  return e.speed or 0
end)
local port_belt, cheap_belt = belts[#belts], belts[1]
local pipes = buildable("pipe", function()
  return 0
end)
local port_pipe = pipes[1]

local parts = {}
for i, be in ipairs(belts) do
  parts[#parts + 1] = string.format("%d:%s(speed=%s,item=%s)", i, be.entity.name, tostring(be.entity.speed), be.item.name)
end
log("POC0-BELT-TRUTH belts[#belts]=" .. port_belt.entity.name .. " (item " .. port_belt.item.name .. ")")
log("POC0-BELT-TRUTH belts[1]=" .. cheap_belt.entity.name .. " (item " .. cheap_belt.item.name .. ")")
log("POC0-BELT-TRUTH ordered belts: " .. table.concat(parts, " "))
log("POC0-BELT-TRUTH pipes[1]=" .. port_pipe.entity.name .. " (item " .. port_pipe.item.name .. ")")
