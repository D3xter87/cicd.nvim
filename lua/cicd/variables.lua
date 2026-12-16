-- Job variables: parsing the `KEY=value` editor text and normalizing what a
-- Lua caller hands to `cicd.api.run`. Pure logic, no UI and no HTTP.
--
-- Everything downstream (providers) consumes one shape: an ordered list of
-- `{ key = "<name>", value = "<string>" }`.

local M = {}

-- What CI systems accept as an environment variable name.
local KEY_PATTERN = "^[A-Za-z_][A-Za-z0-9_]*$"

---@param key any
---@return boolean
local function valid_key(key)
  return type(key) == "string" and key:match(KEY_PATTERN) ~= nil
end

---Parses editor lines, one `KEY=value` per line. Blank lines and lines whose
---first non-blank character is `#` are skipped. The line is split on the
---*first* `=`: the key is trimmed, the value is taken verbatim (spaces, quotes
---and further `=` are part of the value -- there is no shell-style quoting).
---@param lines string[]
---@return { key: string, value: string }[]|nil list, string|nil err
function M.parse_lines(lines)
  local list, seen = {}, {}
  for i, line in ipairs(lines or {}) do
    if not line:match("^%s*$") and not line:match("^%s*#") then
      local eq = line:find("=", 1, true)
      if not eq then
        return nil, string.format("line %d: expected KEY=value", i)
      end
      local key = vim.trim(line:sub(1, eq - 1))
      if not valid_key(key) then
        return nil, string.format("line %d: invalid variable name '%s'", i, key)
      end
      if seen[key] then
        return nil, string.format("line %d: duplicate variable '%s'", i, key)
      end
      seen[key] = true
      table.insert(list, { key = key, value = line:sub(eq + 1) })
    end
  end
  return list
end

---Normalizes variables given from Lua: either a map `{ KEY = "value" }` or a
---list `{ { key = "KEY", value = "value" }, ... }`. A map comes out sorted by
---key (Lua tables have no order of their own); a list keeps its order. Values
---are stringified. nil / empty input yields an empty list.
---@param vars table|nil
---@return { key: string, value: string }[]|nil list, string|nil err
function M.normalize(vars)
  if vars == nil then return {} end
  if type(vars) ~= "table" then
    return nil, "variables must be a table"
  end

  local list, seen = {}, {}
  local function add(key, value)
    if not valid_key(key) then
      return "invalid variable name '" .. tostring(key) .. "'"
    end
    if seen[key] then
      return "duplicate variable '" .. key .. "'"
    end
    if value == nil or value == vim.NIL then
      return "variable '" .. key .. "' has no value"
    end
    seen[key] = true
    table.insert(list, { key = key, value = tostring(value) })
  end

  if vars[1] ~= nil then
    for _, item in ipairs(vars) do
      if type(item) ~= "table" then
        return nil, "variables list entries must be { key = ..., value = ... }"
      end
      local err = add(item.key, item.value)
      if err then return nil, err end
    end
    return list
  end

  local keys = {}
  for key in pairs(vars) do table.insert(keys, key) end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  for _, key in ipairs(keys) do
    local err = add(key, vars[key])
    if err then return nil, err end
  end
  return list
end

return M
