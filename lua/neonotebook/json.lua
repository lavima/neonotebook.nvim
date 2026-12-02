-- JSON encoder producing the same output as nbformat / Jupyter, i.e. Python's
--   json.dumps(nb, indent=1, sort_keys=True, ensure_ascii=False)
-- so that saving an unmodified notebook leaves the file byte-for-byte identical.
--
-- Decoding is done with vim.json.decode, which maps null -> vim.NIL and keeps
-- empty objects distinguishable from empty arrays (via vim.empty_dict()).

local M = {}

local empty_dict_mt = getmetatable(vim.empty_dict())

local escapes = {
  ['"'] = '\\"',
  ['\\'] = '\\\\',
  ['\b'] = '\\b',
  ['\f'] = '\\f',
  ['\n'] = '\\n',
  ['\r'] = '\\r',
  ['\t'] = '\\t',
}

local function encode_string(s)
  return '"' .. s:gsub('[%c"\\]', function(c)
    return escapes[c] or (c:byte() < 0x20 and string.format('\\u%04x', c:byte())) or c
  end) .. '"'
end

-- Mimic Python's float repr: the shortest representation that round-trips.
local function encode_number(n)
  if n ~= n then
    return 'NaN'
  elseif n == math.huge then
    return 'Infinity'
  elseif n == -math.huge then
    return '-Infinity'
  elseif n == math.floor(n) and math.abs(n) < 2 ^ 53 then
    -- Note: a float such as 1.0 is indistinguishable from 1 after decoding.
    return string.format('%d', n)
  end
  for precision = 1, 17 do
    local s = string.format('%.' .. precision .. 'g', n)
    if tonumber(s) == n then
      return s
    end
  end
  return string.format('%.17g', n)
end

local function is_array(t)
  if getmetatable(t) == empty_dict_mt then
    return false
  end
  return next(t) == nil or vim.islist(t)
end

local function encode_value(value, indent, out)
  local kind = type(value)
  if value == vim.NIL or value == nil then
    out[#out + 1] = 'null'
  elseif kind == 'boolean' then
    out[#out + 1] = value and 'true' or 'false'
  elseif kind == 'number' then
    out[#out + 1] = encode_number(value)
  elseif kind == 'string' then
    out[#out + 1] = encode_string(value)
  elseif kind == 'table' then
    local inner = indent .. ' '
    if is_array(value) then
      if #value == 0 then
        out[#out + 1] = '[]'
        return
      end
      out[#out + 1] = '[\n'
      for i, item in ipairs(value) do
        out[#out + 1] = inner
        encode_value(item, inner, out)
        out[#out + 1] = i < #value and ',\n' or '\n'
      end
      out[#out + 1] = indent .. ']'
    else
      local keys = vim.tbl_keys(value)
      if #keys == 0 then
        out[#out + 1] = '{}'
        return
      end
      table.sort(keys)
      out[#out + 1] = '{\n'
      for i, key in ipairs(keys) do
        out[#out + 1] = inner .. encode_string(tostring(key)) .. ': '
        encode_value(value[key], inner, out)
        out[#out + 1] = i < #keys and ',\n' or '\n'
      end
      out[#out + 1] = indent .. '}'
    end
  else
    error('neonotebook: cannot encode value of type ' .. kind)
  end
end

M.encode = function(value)
  local out = {}
  encode_value(value, '', out)
  return table.concat(out)
end

M.decode = function(text)
  return vim.json.decode(text)
end

return M
