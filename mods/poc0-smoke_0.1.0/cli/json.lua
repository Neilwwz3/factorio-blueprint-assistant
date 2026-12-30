--- JSON for the CLI and tools (never used by the engine, which works on plain tables).
--- decode: dkjson. encode: our own, deterministic: object keys sorted, numbers in shortest
--- round-trip form, so the same table always gives byte-identical output.
local dkjson = require("cli.vendor.dkjson") -- vendored (MIT), so the CLI needs nothing but Lua

local json = {}

local ARRAY = { __jsontype = "array" }
local OBJECT = { __jsontype = "object" }

--- Mark a table as a JSON array (needed for empty arrays; non-empty sequences are detected).
function json.array(t)
  return setmetatable(t or {}, ARRAY)
end

--- Mark a table as a JSON object (needed for empty objects).
function json.object(t)
  return setmetatable(t or {}, OBJECT)
end

--- Strict JSON syntax check (RFC 8259). dkjson alone is lenient: it accepts missing and trailing
--- commas and ignores text after the value, so a typo could silently change a file's meaning.
--- Returns nil when the text is valid JSON, else "message at line L, column C".
function json.check(s)
  local i, n = 1, #s
  local function fail(msg)
    local line, col = 1, 1
    for k = 1, math.min(i, n + 1) - 1 do
      if s:sub(k, k) == "\n" then
        line, col = line + 1, 1
      else
        col = col + 1
      end
    end
    error({ json_error = string.format("%s at line %d, column %d", msg, line, col) }, 0)
  end
  local function ws()
    i = s:find("[^ \t\r\n]", i) or n + 1
  end
  local value
  local function str()
    i = i + 1 -- opening quote
    while true do
      local c = s:sub(i, i)
      if c == "" then
        fail("unterminated string")
      elseif c == '"' then
        i = i + 1
        return
      elseif c == "\\" then
        local e = s:sub(i + 1, i + 1)
        if e == "u" then
          if not s:sub(i + 2, i + 5):match("^%x%x%x%x$") then
            fail("bad \\u escape")
          end
          i = i + 6
        elseif e ~= "" and ('"\\/bfnrt'):find(e, 1, true) then
          i = i + 2
        else
          fail("bad escape")
        end
      elseif c:byte() < 32 then
        fail("control character in string")
      else
        i = i + 1
      end
    end
  end
  local function container(open, close, member)
    i = i + 1
    ws()
    if s:sub(i, i) == close then
      i = i + 1
      return
    end
    while true do
      member()
      ws()
      local c = s:sub(i, i)
      if c == "," then
        i = i + 1
        ws()
        if s:sub(i, i) == close then
          fail("comma before " .. close)
        end
      elseif c == close then
        i = i + 1
        return
      else
        fail("expected , or " .. close .. " in " .. open .. close)
      end
    end
  end
  function value()
    ws()
    local c = s:sub(i, i)
    if c == "{" then
      container("{", "}", function()
        ws()
        if s:sub(i, i) ~= '"' then
          fail('expected a "name"')
        end
        str()
        ws()
        if s:sub(i, i) ~= ":" then
          fail("expected :")
        end
        i = i + 1
        value()
      end)
    elseif c == "[" then
      container("[", "]", value)
    elseif c == '"' then
      str()
    else
      local num = s:match("^-?%d+%.?%d*[eE]?[-+]?%d*", i)
      local lit = s:match("^%a+", i)
      if num and num ~= "" and num ~= "-" and not num:match("^-?0%d") then
        i = i + #num
      elseif lit == "true" or lit == "false" or lit == "null" then
        i = i + #lit
      else
        fail("no valid value")
      end
    end
  end
  local ok, e = pcall(function()
    value()
    ws()
    if i <= n then
      fail("text after the end of the JSON")
    end
  end)
  if ok then
    return nil
  end
  if type(e) == "table" and e.json_error then
    return e.json_error
  end
  error(e, 0)
end

--- Decode a JSON string. Decoded tables carry dkjson's array/object marks, so they re-encode the same.
--- Invalid JSON (checked strictly, see json.check) raises "JSON decode error: ...".
function json.decode(s)
  local problem = json.check(s)
  if problem then
    error("JSON decode error: " .. problem, 2)
  end
  local value, _, err = dkjson.decode(s, 1, json.null)
  if err then
    error("JSON decode error: " .. err, 2)
  end
  return value
end

json.null = setmetatable({}, {
  __jsontype = "null",
  __tostring = function()
    return "null"
  end,
})

local function is_array(t)
  local mt = getmetatable(t)
  if mt and mt.__jsontype then
    return mt.__jsontype == "array"
  end
  local n = #t
  if n == 0 then
    return next(t) == nil and false
  end
  local count = 0
  for _ in pairs(t) do
    count = count + 1
  end
  return count == n
end

local function encode_number(x)
  assert(x == x and x ~= math.huge and x ~= -math.huge, "cannot encode NaN or infinity")
  if x == math.floor(x) and math.abs(x) < 2 ^ 53 then
    return string.format("%d", x)
  end
  for _, fmt in ipairs({ "%.15g", "%.16g", "%.17g" }) do
    local s = string.format(fmt, x)
    if tonumber(s) == x then
      return s
    end
  end
end

local escapes =
  { ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

local function encode_string(s)
  return '"' .. s:gsub('[%c"\\]', function(c)
    return escapes[c] or string.format("\\u%04x", c:byte())
  end) .. '"'
end

local function sorted_keys(t)
  local keys = {}
  for k in pairs(t) do
    assert(type(k) == "string", "object keys must be strings, got " .. type(k))
    keys[#keys + 1] = k
  end
  table.sort(keys)
  return keys
end

local function encode(value, indent, depth, out)
  local tv = type(value)
  if value == json.null or value == nil then
    out[#out + 1] = "null"
  elseif tv == "boolean" then
    out[#out + 1] = tostring(value)
  elseif tv == "number" then
    out[#out + 1] = encode_number(value)
  elseif tv == "string" then
    out[#out + 1] = encode_string(value)
  elseif tv == "table" then
    local nl, pad, pad_in = "", "", ""
    if indent then
      nl = "\n"
      pad = string.rep(indent, depth)
      pad_in = pad .. indent
    end
    local sep = indent and ": " or ":"
    if is_array(value) then
      if #value == 0 then
        out[#out + 1] = "[]"
        return
      end
      out[#out + 1] = "[" .. nl
      for i = 1, #value do
        out[#out + 1] = pad_in
        encode(value[i], indent, depth + 1, out)
        out[#out + 1] = (i < #value and "," or "") .. nl
      end
      out[#out + 1] = pad .. "]"
    else
      local keys = sorted_keys(value)
      if #keys == 0 then
        out[#out + 1] = "{}"
        return
      end
      out[#out + 1] = "{" .. nl
      for i, k in ipairs(keys) do
        out[#out + 1] = pad_in .. encode_string(k) .. sep
        encode(value[k], indent, depth + 1, out)
        out[#out + 1] = (i < #keys and "," or "") .. nl
      end
      out[#out + 1] = pad .. "}"
    end
  else
    error("cannot encode a " .. tv)
  end
end

--- Encode a value. opts.indent: string per level (e.g. "  ") for pretty output; default compact.
function json.encode(value, opts)
  local out = {}
  encode(value, opts and opts.indent, 0, out)
  return table.concat(out)
end

function json.read_file(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return json.decode(s)
end

function json.write_file(path, value, opts)
  local f = assert(io.open(path, "wb"))
  f:write(json.encode(value, opts), "\n")
  f:close()
end

return json
