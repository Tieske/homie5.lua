--- Generic utilities.

local Semaphore = require "copas.semaphore"

local _M = {}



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
