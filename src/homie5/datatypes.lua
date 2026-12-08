--- Per-datatype (de)serialization and validation for Homie 5 properties.
--
-- Each Homie datatype has 3 functions here: `unpack` (wire string → Lua value),
-- `validate` (checks/normalizes a Lua value, e.g. step-rounding or format checks),
-- and `pack` (Lua value → wire string). `Property` dispatches to these by
-- `datatype`; see `homie5.property`.
--
-- `datetime` is not implemented yet (tracked as future work) -- all three of
-- its functions return `nil, "datatype 'datetime' is not implemented yet"`.
--
-- `json` only validates that a value parses/encodes as JSON -- it does not
-- enforce a JSON Schema against `format` (unlike some other Homie
-- implementations). Schema enforcement may be added later as an opt-in.

local pl_utils = require "pl.utils"
local stringx = require "pl.stringx"
local pl_tablex = require "pl.tablex"
local cjson = require "cjson.safe"

local EMPTY_STRING_PLACEHOLDER = string.char(0) -- used to replace empty strings in MQTT values

local _M = {}

_M.EMPTY_STRING_PLACEHOLDER = EMPTY_STRING_PLACEHOLDER

--- Valid Homie datatypes (hash-table, also used as a membership check).
_M.datatypes = {
  string = true,
  integer = true,
  float = true,
  boolean = true,
  enum = true,
  color = true,
  datetime = true,
  duration = true,
  json = true,
}

--- Default `format` values per datatype, when a property declares none.
-- Datatypes not listed here either don't use `format` (`string`, `datetime`)
-- or require one to be given explicitly (`enum`, `color`).
_M.DEFAULT_FORMATS = {
  integer = ":",
  float = ":",
  boolean = "false,true",
}

local DATETIME_NOT_IMPLEMENTED = "datatype 'datetime' is not implemented yet"


-- rounds the value to the nearest step (for integer and float formats)
local function round_step(prop, value)
  local min, max, step = pl_utils.splitv(prop.format or "", ":", 3)
  min = tonumber(min or "")
  max = tonumber(max or "")
  step = tonumber(step or "")
  local base = min or max or prop.value or 0
  if not step then
    return value
  end
  return math.floor((value - base) / step + 0.5) * step + base
end


local function check_min_max(prop, value)
  if not prop.format then
    return true
  end

  local min, max = pl_utils.splitv(prop.format or "", ":", 2)
  min = tonumber(min) or -math.huge
  max = tonumber(max) or math.huge
  return value >= min and value <= max
end


_M.unpack = {

  string = function(prop, value)
    if value == EMPTY_STRING_PLACEHOLDER then
      return ""
    end
    return value
  end,

  integer = function(prop, value)
    if value:match("^%-?%d+$") then
      local v = tonumber(value)
      if v then
        return v
      end
    end
    return nil, ("bad integer value: '%s'"):format(value)
  end,

  float = function(prop, value)
    -- optional sign, digits (with optional fraction, or a leading-dot fraction),
    -- optional exponent -- deliberately NOT accepting hex float syntax.
    if value:match("^[%+%-]?%d+%.?%d*[eE]?[%+%-]?%d*$") or
       value:match("^[%+%-]?%.%d+[eE]?[%+%-]?%d*$") then
      local v = tonumber(value)
      if v and not value:find("[xX]") then
        return v
      end
    end
    return nil, ("bad float value: '%s'"):format(value)
  end,

  boolean = function(prop, value)
    if value == "true" or value == "false" then
      return value == "true"
    end
    return nil, ("bad boolean value: '%s'"):format(value)
  end,

  enum = function(prop, value)
    return value
  end,

  color = function(prop, value)
    local v = { value:match("^rgb,([%d%.e]+),([%d%.e]+),([%d%.e]+)$") }
    if v[1] then
      v = { r = tonumber(v[1]), g = tonumber(v[2]), b = tonumber(v[3]) }
      if v.r and v.g and v.b then
        return v
      end
    end

    v = { value:match("^hsv,([%d%.e]+),([%d%.e]+),([%d%.e]+)$") }
    if v[1] then
      v = { h = tonumber(v[1]), s = tonumber(v[2]), v = tonumber(v[3]) }
      if v.h and v.s and v.v then
        return v
      end
    end

    v = { value:match("^xyz,([%d%.e]+),([%d%.e]+)$") }
    if v[1] then
      v = { x = tonumber(v[1]), y = tonumber(v[2]) }
      if v.x and v.y then
        return v
      end
    end

    return nil, ("bad color value: '%s'"):format(value)
  end,

  datetime = function(prop, value)
    return nil, DATETIME_NOT_IMPLEMENTED
  end,

  duration = function(prop, value)
    -- "PThHmMsS"
    if value:sub(1, 2) == "PT" then
      value = value:sub(3, -1)
      local h = value:match("^([^H]+)H")
      if h then
        value = value:sub(#h + 2, -1)
        h = tonumber(h)
      else
        h = 0
      end

      local m = value:match("^([^M]+)M")
      if m then
        value = value:sub(#m + 2, -1)
        m = tonumber(m)
      else
        m = 0
      end

      local s = value:match("^([^S]+)S")
      if s then
        value = value:sub(#s + 2, -1)
        s = tonumber(s)
      else
        s = 0
      end

      if value == "" and h and m and s then
        return h * 60 * 60 + m * 60 + s
      end
    end
    return nil, ("bad duration value: '%s'"):format(value)
  end,

  json = function(prop, value)
    local v, err = cjson.decode(value)
    if v == nil then
      return nil, ("bad json value '%s', decoder: %s"):format(value:sub(1, 100), err)
    end
    return v
  end,

}


_M.validate = {

  string = function(prop, value)
    if type(value) == "string" then
      return value
    end
    return nil, ("value is not of type string, got: '%s' (%s)"):format(tostring(value), type(value))
  end,

  integer = function(prop, value)
    if type(value) == "number" then
      if math.floor(value) == value then
        local rounded_value = round_step(prop, value)
        if check_min_max(prop, rounded_value) then
          return rounded_value
        end
      end
    end
    return nil, ("value is not an integer matching format '%s', got: '%s' (%s)"):
                  format(tostring(prop.format), tostring(value), type(value))
  end,

  float = function(prop, value)
    if type(value) == "number" then
      local ret_value = round_step(prop, value)
      if check_min_max(prop, ret_value) then
        return ret_value
      end
    end
    return nil, ("value is not a float matching format '%s', got: '%s' (%s)"):
                  format(tostring(prop.format), tostring(value), type(value))
  end,

  boolean = function(prop, value)
    -- using Lua falsy/truthy, no hard boolean checks
    return not not value -- force returning a boolean
  end,

  enum = function(prop, value)
    if type(value) ~= "string" or value == "" or value:find(",") then
      return nil, ("value must be a non-empty string, and may not contain ',', got: '%s' (%s)"):
                    format(tostring(value), type(value))
    end
    if ("," .. prop.format .. ","):find("," .. value .. ",", 1, true) then
      return value
    end
    return nil, ("value '%s' not found in enum list: %s"):format(tostring(value), prop.format)
  end,

  color = function(prop, value)
    if type(value) ~= "table" then
      return nil, "value must be a table type, got: " .. type(value)
    end

    local v
    local formats = pl_utils.split(prop.format, ",")
    for _, format in ipairs(formats) do
      if format == "rgb" and value.r and value.g and value.b then
        v = { r = value.r, g = value.g, b = value.b }
      end
      if format == "hsv" and value.h and value.s and value.v then
        v = { h = value.h, s = value.s, v = value.v }
      end
      if format == "xyz" then
        local cnt = ((value.x and 1 or 0) + (value.y and 1 or 0) + (value.z and 1 or 0))
        if cnt >= 2 then
          -- we have at least 2 of the three values, calculate the third
          if value.x and value.y then -- if z was given, we overwrite it...
            v = { x = value.x, y = value.y }
            v.z = 1 - (tonumber(v.x) or 0) - (tonumber(v.y) or 0)
          elseif value.x and value.z then
            v = { x = value.x, z = value.z }
            v.y = 1 - (tonumber(v.x) or 0) - (tonumber(v.z) or 0)
          else
            v = { y = value.y, z = value.z }
            v.x = 1 - (tonumber(v.y) or 0) - (tonumber(v.z) or 0)
          end
        end
      end
      if v then
        for _, val in pairs(v) do
          if type(val) ~= "number" then
            v = nil
            break
          end
        end
        if v then
          break
        end
      end
    end

    if v and v.h then -- hsv value
      if v.h < 0 or v.h > 360 then
        return nil, "hsv value h must be from 0 to 360, got: " .. tostring(v.h)
      end
      if v.s < 0 or v.s > 100 or v.v < 0 or v.v > 100 then
        return nil, ("hsv values s and v must be from 0 to 100, got: %s, %s"):
                      format(tostring(v.s), tostring(v.v))
      end

    elseif v and v.r then -- rgb value
      if v.r < 0 or v.r > 255 or v.g < 0 or v.g > 255 or v.b < 0 or v.b > 255 then
        return nil, ("rgb values must be from 0 to 255, got: %s, %s, %s"):
                      format(tostring(v.r), tostring(v.g), tostring(v.b))
      end

    elseif v and v.x then -- xyz value
      if v.x < 0 or v.x > 1 or v.y < 0 or v.y > 1 then
        return nil, ("xyz values must be from 0 to 1, got: %s, %s"):
                      format(tostring(v.x), tostring(v.y))
      end

    else
      return nil, "bad color value, no valid format found"
    end

    return v
  end,

  datetime = function(prop, value)
    return nil, DATETIME_NOT_IMPLEMENTED
  end,

  duration = function(prop, value)
    if type(value) == "number" and value >= 0 then
      return value
    end
    return nil, ("value is not a valid duration, got: %s (%s)"):format(tostring(value), type(value))
  end,

  json = function(prop, value)
    -- parse-only: confirm it round-trips through cjson, no schema enforcement.
    local ok, err = cjson.encode(value)
    if not ok then
      return nil, ("value does not encode as json: %s"):format(err)
    end
    return value
  end,

}


_M.pack = {

  string = function(prop, value)
    if value == "" then
      return EMPTY_STRING_PLACEHOLDER
    end
    return value
  end,

  integer = function(prop, value)
    return tostring(value)
  end,

  float = function(prop, value)
    return tostring(value)
  end,

  boolean = function(prop, value)
    return tostring(not not value)
  end,

  enum = function(prop, value)
    return value
  end,

  color = function(prop, value)
    local formats = pl_utils.split(prop.format, ",")
    for _, format in ipairs(formats) do
      if format == "hsv" and value.h and value.s and value.v then
        return ("hsv,%s,%s,%s"):format(tostring(value.h), tostring(value.s), tostring(value.v))
      end
      if format == "rgb" and value.r and value.g and value.b then
        return ("rgb,%s,%s,%s"):format(tostring(value.r), tostring(value.g), tostring(value.b))
      end
      if format == "xyz" and value.x and value.y then
        return ("xyz,%s,%s"):format(tostring(value.x), tostring(value.y))
      end
    end
    error("unreachable: color value validated, but no matching format found to pack it")
  end,

  datetime = function(prop, value)
    return nil, DATETIME_NOT_IMPLEMENTED
  end,

  duration = function(prop, value)
    local h = math.floor(value / (60 * 60))
    value = value - h * 60 * 60
    local m = math.floor(value / 60)
    local s = value - m * 60

    local ret = ""
    if h > 0 then
      ret = ret .. tostring(h) .. "H"
    end
    if m > 0 then
      ret = ret .. tostring(m) .. "M"
    end
    if s > 0 then
      ret = ret .. tostring(s) .. "S"
    end
    if ret == "" then
      ret = "0S"
    end
    return "PT" .. ret
  end,

  json = function(prop, value)
    return cjson.encode(value)
  end,

}


--- Compares 2 (unpacked) values of the given datatype for equality.
-- @tparam string datatype the Homie datatype of both values
-- @param value1 the (unpacked) value to compare with the 2nd
-- @param value2 the (unpacked) value to compare with the 1st
-- @treturn boolean
function _M.values_same(datatype, value1, value2)
  if datatype == "boolean" then
    value1 = not not value1
    value2 = not not value2
  end

  if type(value1) ~= type(value2) then
    return false
  end

  if datatype == "color" or datatype == "json" then
    return pl_tablex.deepcompare(value1, value2)
  end

  return value1 == value2
end


--- Validates a `format` string for a given datatype.
-- @tparam string datatype MUST be a valid datatype, not validated here
-- @tparam string format the format string to validate
-- @treturn[1] string the (unchanged) format string
-- @treturn[2] nil
-- @treturn[2] string error message
function _M.validate_format(datatype, format)
  if type(format) ~= "string" then
    return nil, "expected `property.format` to be a string"
  end
  if format == "" then
    return nil, ("format '%s' is not valid for datatype '%s'"):format(format, datatype)
  end

  if datatype == "integer" or datatype == "float" then
    local min, max, step, too_many = pl_utils.splitv(format, ":", 3)
    if too_many then
      return nil, ("format '%s' is not valid for datatype '%s'"):format(format, datatype)
    end
    if min == nil or min == "" then
      min = nil
    else
      min = tonumber(min)
      if not min then
        return nil, ("format '%s' is not valid for datatype '%s'"):format(format, datatype)
      end
    end
    if max == nil or max == "" then
      max = nil
    else
      max = tonumber(max)
      if not max then
        return nil, ("format '%s' is not valid for datatype '%s'"):format(format, datatype)
      end
    end
    if step ~= nil and step ~= "" then
      step = tonumber(step)
      if not step then
        return nil, ("format '%s' is not valid for datatype '%s'"):format(format, datatype)
      end
      if step <= 0 then
        return nil, ("format '%s' is not valid for datatype '%s'"):format(format, datatype)
      end
    end
    if min and max and min > max then
      return nil, ("format '%s' is not valid for datatype '%s'"):format(format, datatype)
    end

  elseif datatype == "enum" then
    local enum = stringx.split(format, ",")
    for _, val in ipairs(enum) do
      if val == "" then
        return nil, "enum format cannot have empty strings"
      end
      if stringx.strip(val) ~= val then
        return nil, "enum format cannot have leading/trailing whitespace"
      end
    end

  elseif datatype == "boolean" then
    local falsy, truthy, too_many = pl_utils.splitv(format, ",", 3)
    if falsy == nil or truthy == nil or too_many ~= nil then
      return nil, ("format '%s' is not valid for datatype '%s'"):format(format, datatype)
    end
    if falsy == "" or truthy == "" then
      return nil, "boolean format cannot have empty strings"
    end

  elseif datatype == "color" then
    local list = stringx.split(format, ",")
    for _, fmt in ipairs(list) do
      if fmt ~= "hsv" and fmt ~= "rgb" and fmt ~= "xyz" then
        return nil, ("format '%s' is not valid for datatype '%s'"):format(format, datatype)
      end
    end

  else
    return nil, ("datatype '%s' does not use a format"):format(datatype)
  end

  return format
end


return _M
