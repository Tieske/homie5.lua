--- Generic utilities.

local Semaphore = require "copas.semaphore"
local cjson = require "cjson.safe"

local _M = {}



--- Marks a table as a JSON array for `cjson`'s encoder (an empty Lua table
-- would otherwise encode as `{}`, not `[]`). Passes `nil` through unchanged.
-- @tparam[opt] table t the table to mark
-- @treturn table|nil the same table, marked as an array
function _M.json_array(t)
  if t == nil then
    return nil
  end
  if type(t) ~= "table" then
    error(("expected a table, got: %s"):format(type(t)), 2)
  end
  return setmetatable(t, cjson.array_mt)
end



--- (Un)subscribes to/from a list of topics, and waits until every broker ack is received
-- (or the timeout elapses). Each call is independent -- no state survives between calls.
-- @tparam mqtt-client mqtt the mqtt client
-- @tparam array topics list of topic strings
-- @tparam boolean unsub subscribe (falsy) or unsubscribe (truthy)
-- @tparam number timeout timeout in seconds
-- @treturn[1] true
-- @treturn[2] nil
-- @treturn[2] string error message
function _M.subscribe_topics(mqtt, topics, unsub, timeout)
  assert(timeout, "timeout is a required parameter")

  if #topics == 0 then
    return true -- nothing to do
  end

  local method = unsub and mqtt.unsubscribe or mqtt.subscribe
  local sem = Semaphore.new(#topics, 0, timeout)
  local failed

  for _, topic in ipairs(topics) do
    local ok, err = method(mqtt, {
      topic = topic,
      qos = 1,
      callback = function() sem:give(1) end,
    })
    if not ok then
      failed = err
      sem:give(1) -- this one will never ack, so don't block the wait on it
    end
  end

  local ok, err = sem:take(#topics, timeout)
  if not ok then
    return nil, err
  end
  if failed then
    return nil, failed
  end
  return true
end



--- Publishes a hash-table of topics, and waits until every broker ack is received
-- (or the timeout elapses). Each call is independent -- no state survives between calls.
-- @tparam mqtt-client mqtt the mqtt client
-- @tparam table list hash-table of payload (string) by topic
-- @tparam number qos QoS to publish with
-- @tparam boolean retain retain flag to publish with
-- @tparam number timeout timeout in seconds
-- @treturn[1] true
-- @treturn[2] nil
-- @treturn[2] string error message
function _M.publish_topics(mqtt, list, qos, retain, timeout)
  assert(timeout, "timeout is a required parameter")

  local topics = {}
  for topic in pairs(list) do
    topics[#topics + 1] = topic
  end

  if #topics == 0 then
    return true -- nothing to do
  end

  local sem = Semaphore.new(#topics, 0, timeout)
  local failed

  for _, topic in ipairs(topics) do
    local ok, err = mqtt:publish {
      topic = topic,
      payload = list[topic],
      qos = qos,
      retain = retain,
      callback = function() sem:give(1) end,
    }
    if not ok then
      failed = err
      sem:give(1) -- this one will never ack, so don't block the wait on it
    end
  end

  local ok, err = sem:take(#topics, timeout)
  if not ok then
    return nil, err
  end
  if failed then
    return nil, failed
  end
  return true
end



--- Creates a read-only lookup table from a list of (string) ids: each id maps
-- to itself, and indexing with an id not in the list raises a hard error
-- instead of silently returning `nil` -- so a typo'd id fails loudly rather
-- than being treated as "unset". Similar in spirit to Penlight's
-- `pl.utils.enum`, without taking a dependency on Penlight.
-- @tparam array ids list of (string) ids; must not contain duplicates
-- @treturn table the lookup table, e.g. `t.foo == "foo"`, `t.bar` errors if
-- `"bar"` wasn't in `ids`
function _M.enum(ids)
  local t = {}
  local names = {}
  for _, id in ipairs(ids) do
    assert(type(id) == "string", "expected id to be a string")
    assert(t[id] == nil, "duplicate id: '" .. id .. "'")
    t[id] = id
    names[#names + 1] = "'" .. id .. "'"
  end
  table.sort(names)
  local expected = table.concat(names, ", ")

  return setmetatable(t, {
    __index = function(_, key)
      error(("'%s' is not a valid value (expected one of: %s)")
            :format(tostring(key), expected), 2)
    end,
    __newindex = function(_, key)
      error(("cannot add '%s': this table is read-only"):format(tostring(key)), 2)
    end,
  })
end



--- Turns a string into a valid Homie identifier.
-- @tparam string name a string, typically a human readable name
-- @treturn[1] string the Homie ID
-- @treturn[2] nil
-- @treturn[2] string error message
function _M.slugify(name)
  local name_out = name:lower():gsub("[^a-z0-9]", "-"):gsub("^[^a-z]+", ""):
      gsub("[^a-z0-9]+$", ""):gsub("%-%-+", "-")

  if name_out == "" then
    return nil, ("cannot slugify '%s', no valid characters left"):format(name)
  end
  return name_out
end



return _M
