--- Homie device implementation.
-- A `Device` contains `Node` instances, which in turn hold `Property`
-- instances. `Device` takes care of the Homie-specific lifecycle: the
-- `$state` FSM, publishing `$description` and retained values, subscribing
-- to `/set` and broadcast topics, and restoring state from the broker.

local mqtt = require "mqtt"
local mqtt_loop = require "mqtt.loop"
local copas = require "copas"
local log = require("logging").defaultLogger()
local Semaphore = require "copas.semaphore"
local StateMachine = require "statemachine"
local Mediator = require "mediator2"
local cjson = require "cjson.safe"

local utils = require "homie5.utils"
local validate = require "homie5.validate"

local Device = {}
Device.__index = Device
require("homie5.meta")(Device)

log:info("[homie] loaded homie5 library; Device (version %s)", Device._VERSION)

--- Enum table with possible values for the device's `$state`. Use these instead of
-- magic strings. Note: `sleeping` has no implementation yet (tracked as future work) --
-- it exists here only so the value is available once it is.
-- @field Device.states
-- @usage
-- if mydevice:get_state() == mydevice.states.ready then
--   -- we're online, do something
-- end
Device.states = setmetatable({
  init = "init",
  ready = "ready",
  disconnected = "disconnected",
  sleeping = "sleeping",
  lost = "lost",
}, {
  __index = function(self, key)
    error("'" .. tostring(key) .. "' is not a valid device-state")
  end,
})

local VALID_LOG_LEVELS = {
  debug = true,
  info = true,
  warn = true,
  error = true,
  fatal = true,
}


-- mark a table as an array for jsonification, or if nil, passes it through
local function json_array(t)
  if t == nil then
    return nil
  end
  if type(t) ~= "table" then
    error(("expected a table, got: %s"):format(type(t)), 2)
  end
  return setmetatable(t, cjson.array_mt)
end


-- splits an MQTT topic into its '/'-separated segments, for mediator2 dispatch.
local function split_topic(topic)
  local segments = {}
  topic:gsub("([^/]*)", function(c) segments[#segments + 1] = c end)
  return segments
end


-- wraps a broadcast handler: acknowledges the message, then calls the handler
-- with the device injected as the first argument.
local function create_broadcast_handler(device, handler)
  return function(msg)
    local ok, err = device.mqtt:acknowledge(msg)
    if not ok then
      device.logger:debug("[homie] failed to acknowledge broadcast message: %s", err)
    end
    handler(device, msg)
    return Mediator.CONTINUE
  end
end



--- Instantiate a new Homie device.
-- @tparam table[opt={}] opts Options table to create the instance from.
-- @tparam[opt="homie"] string opts.domain base domain
-- @tparam[opt] string opts.id device id. Defaults to `homie-lua-xxxxxxx` randomized.
-- @tparam[opt] string opts.uri the mqtt broker uri to connect to.
-- @tparam[opt] table opts.connector a luamqtt connector prototype (see `mqtt.client`);
-- lets tests drive the device against `busted-luamqttt`'s `FakeBroker4` instead of a real broker.
-- @tparam[opt] number opts.version the MQTT protocol version to use (luamqtt's `mqtt.client`
-- option); Homie itself always runs MQTT 3.1.1, so leave this unset in production code --
-- it exists only as a test seam.
-- @treturn Device new device object.
function Device.new(opts, empty)
  if empty ~= nil then error("do not call 'new' with colon-notation", 2) end
  assert(type(opts) == "table", "expected 'opts' to be a table")
  local self = setmetatable(opts, Device)
  self.super = Device
  self:__init()
  return self
end



--- Initializer, called upon instantiation.
function Device:__init()
  -- per-device logger; defaults to one that publishes to this device's own
  -- `$log` topics (falling back to `logging.defaultLogger()` when it can't).
  -- Pass `logger` in the options table to override, eg. with a console logger
  -- during development.
  self.logger = self.logger or require("homie5.logging").new { device = self }

  -- domain: Base topic
  self.domain = assert(validate.validate_domain(self.domain or "homie"))

  -- id: Homie device ID
  if self.id == nil then
    self.id = ("homie-lua-%07x"):format(math.random(1, 0xFFFFFFF))
  end
  self.id = assert(validate.validate_segment(self.id))

  -- base_topic
  self.base_topic = self.domain .. "/" .. self.id .. "/"

  -- broker state (recover state from broker on initialization)
  if self.broker_state == nil then
    self.broker_state = false
  end
  if self.broker_state ~= false then
    assert(type(self.broker_state) == "number" and self.broker_state > 0,
           "expected 'broker_state' to be false, or a number greater than 0")
  end

  self.mediator = Mediator()

  -- broadcast subscriptions (local dispatch only; the actual broker subscription
  -- happens once per connect, in `_subscribe_broadcasts`)
  local bc = self.broadcast or {}
  self.broadcast = {}
  assert(type(bc) == "table", "expected 'broadcast' to be a table")
  self._broadcast_topics = {}
  for raw_topic, handler in pairs(bc) do
    local topic = assert(validate.validate_broadcast_topic(self, raw_topic))
    assert(type(handler) == "function", "expected broadcast handler to be a function")

    self.broadcast[topic] = true
    self._broadcast_topics[#self._broadcast_topics + 1] = topic

    local segments = split_topic(topic)
    local options = {}
    for i, segment in ipairs(segments) do
      if segment == "+" then
        segments[i] = Mediator.WILDCARD
      end
    end
    if segments[#segments] == "#" then
      segments[#segments] = Mediator.WILDCARD
      options.skipChildren = false
    else
      options.skipChildren = true
    end
    self.mediator:addSubscriber(segments, create_broadcast_handler(self, handler), options)
  end

  -- managed alert ids: when declared, `alert()`/`get_alert()` reject any id
  -- outside this set, and every id in it gets cleared on start (see
  -- `_clear_managed_alerts`). Omit `alerts` entirely to allow any id,
  -- unmanaged -- today's behaviour. When declared, `self.alerts` becomes an
  -- enum-style table (see `utils.enum`): `self.alerts.foo == "foo"`, but an
  -- id outside the declared list raises instead of silently returning `nil`,
  -- so the ids are usable in place of magic strings.
  if self.alerts ~= nil then
    local declared = self.alerts
    assert(type(declared) == "table", "expected 'alerts' to be a table")
    for _, id in ipairs(declared) do
      assert(validate.validate_segment(id))
    end
    self.alerts = utils.enum(declared)
  end
  -- id -> last message set through `alert()`, nil once cleared; process-local
  -- only, never read back from the broker.
  self._alert_state = {}

  -- Validate device and nodes; this also turns every nested property/node table
  -- into a `Property`/`Node` instance.
  assert(validate.validate_device(self))

  -- settable ("/set") and restore ("/$target") subscriptions: registered once,
  -- for the lifetime of the device. Only the broker-level (un)subscribe is
  -- repeated per connect.
  self._settable_topics = {}
  self._restore_topics = {}
  for _, node in pairs(self.nodes) do
    for _, prop in pairs(node.properties) do
      if prop.retained then
        local topic = prop.topic .. "/$target"
        self._restore_topics[#self._restore_topics + 1] = topic
        self.mediator:addSubscriber(split_topic(topic), function(msg)
          self.mqtt:acknowledge(msg)
          self.logger:debug("[homie] restoring state from broker for '%s'", prop.topic)
          prop:rset(msg.payload)
          return Mediator.CONTINUE
        end)
      end

      if prop.settable then
        local topic = prop.topic .. "/set"
        self._settable_topics[#self._settable_topics + 1] = topic
        self.mediator:addSubscriber(split_topic(topic), function(msg)
          self.mqtt:acknowledge(msg)
          prop:rset(msg.payload)
          return Mediator.CONTINUE
        end)
      end
    end
  end

  -- Instantiate mqtt client. `clean = "first"` starts clean only on the very
  -- first connect, then luamqtt switches it to `false` so later reconnects
  -- resume the session.
  self.mqtt = mqtt.client {
    uri = self.uri,
    id = self.id,
    version = self.version,
    connector = self.connector,
    clean = "first",
    reconnect = true,
    will = {
      topic = self.base_topic .. "$state",
      payload = self.states.lost,
      qos = 2,
      retain = true,
    },
  }

  self._initializing = false

  -- suppresses property publishes while restoring/verifying initial values
  -- during init, so only `_publish_device`'s one bulk publish announces them --
  -- flipped true just before that call, see `_run_init_sequence`.
  self._send_updates = false

  self.fsm = self._device_fsm_class({ device = self })
end



--- Returns the device's current `$state` (one of `Device.states`), or `nil` if it
-- has never connected yet.
-- @treturn string|nil
function Device:get_state()
  local state = self.fsm:get_current_state()
  if state == "offline" then
    return nil
  end
  return state
end



-- true while the device is in its init phase (including restoring state).
function Device:_is_init_phase()
  return self.fsm:get_current_state() == "init"
end



--- Method to verify initial values. Can be used to verify values received from
-- the broker, or to just initialize values. When this returns the values must be in
-- a consistent state. This is only called on device start, not on reconnects.
-- Default behaviour is to keep existing state.
function Device:verify_initial_values()
  -- override in instances
  for _, node in pairs(self.nodes) do
    for _, prop in pairs(node.properties) do
      local v = prop:get()
      if v == nil then v = prop.default end
      local val, err = prop:validate(v)
      if err then
        self.logger:debug(
          "[homie] no acceptable value available for property '%s': %s", prop.topic, err)
      else
        prop:_set(val, nil)
      end
    end
  end
end



--- Returns the JSON structure describing the device, for `$description`.
-- @treturn table
function Device:get_description()
  local description = {
    homie = self.homie,
    version = 1, -- no description-versioning scheme implemented yet
    name = self.name,
    nodes = {},
    children = json_array({}), -- device hierarchy: future work, see homie5-core-plan.md
    root = nil,                -- device hierarchy: future work, see homie5-core-plan.md
    parent = nil,               -- device hierarchy: future work, see homie5-core-plan.md
    extensions = json_array({}),
  }

  for nodeid, node in pairs(self.nodes) do
    description.nodes[nodeid] = node:get_description()
  end

  return description
end



-- Publishes $description plus every retained property's value and $target.
function Device:_publish_device()
  local topics = {}
  topics[self.base_topic .. "$description"] = cjson.encode(self:get_description())
  for _, node in pairs(self.nodes) do
    for _, prop in pairs(node.properties) do
      if prop.retained then
        local pvalue = prop:pack(prop:get())
        topics[prop.topic] = pvalue
        topics[prop.topic .. "/$target"] = pvalue
      end
    end
  end

  return utils.publish_topics(self.mqtt, topics, 2, true, 60)
end



-- Subscribes to every settable property's "/set" topic, and every declared
-- broadcast topic (using real MQTT wildcard syntax, not mediator2's segments).
function Device:_subscribe_operational()
  local ok, err = utils.subscribe_topics(self.mqtt, self._settable_topics, false, 60)
  if not ok then
    return nil, err
  end
  return utils.subscribe_topics(self.mqtt, self._broadcast_topics, false, 60)
end



-- Restores retained property values from the broker's "/$target" topics:
-- subscribes, waits `self.broker_state` seconds, then unsubscribes again.
function Device:_restore_from_broker()
  local ok, err = utils.subscribe_topics(self.mqtt, self._restore_topics, false, 60)
  if not ok then
    return nil, err
  end

  copas.pause(self.broker_state)

  return utils.subscribe_topics(self.mqtt, self._restore_topics, true, 60)
end



-- Publishes the device's `$state`, and blocks until the broker acknowledges it.
function Device:_announce_state(name, timeout)
  timeout = timeout or 30
  local payload = assert(self.states[name])
  local sem = Semaphore.new(1, 0, timeout)

  self.logger:debug("[homie] setting device state: '%s$state = %s'", self.base_topic, name)
  local ok, err = self.mqtt:publish {
    topic = self.base_topic .. "$state",
    payload = payload,
    qos = 2,
    retain = true,
    callback = function() sem:give(1) end,
  }
  if not ok then
    self.logger:debug("[homie] failed publishing device state '%s': %s", name, err)
    return nil, err
  end

  local ok2, err2 = sem:take(1, timeout)
  if not ok2 then
    self.logger:debug("[homie] timed out waiting for device state ack '%s': %s", name, err2)
    return nil, err2
  end
  return true
end



-- Sends an MQTT message with a property's value update. No-op while offline, or
-- while still restoring/verifying initial values during init (those are published
-- together in one go by `_publish_device` instead) -- there is no send-queue yet,
-- see homie5-core-plan.md's deferred scope.
-- @tparam string topic to post to
-- @tparam string pvalue the packed/serialized value to send over the wire
-- @tparam boolean retained the retain flag to use when sending
function Device:_send_property_value(topic, pvalue, retained)
  if not self._send_updates then
    return true
  end

  return self.mqtt:publish {
    topic = topic,
    payload = pvalue,
    qos = retained and 2 or 0, -- "exactly once" (2) unless non-retained, then "at most once" (0)
    retain = retained,
  }
end



-- Sends an MQTT message with a property's $target update. No-op while offline, or
-- while still restoring/verifying initial values during init (see
-- `_send_property_value`) -- there is no send-queue yet, see homie5-core-plan.md's
-- deferred scope. Only called by `Property:_set` for retained properties.
-- @tparam string topic property topic to post to, WITHOUT the "/$target" suffix.
-- @tparam string pvalue the packed/serialized value to send over the wire
function Device:_send_property_target(topic, pvalue)
  if not self._send_updates then
    return true
  end

  return self.mqtt:publish {
    topic = topic .. "/$target",
    payload = pvalue,
    qos = 2,
    retain = true,
  }
end



--- Publishes (or clears) a device alert on `$alert/[id]`.
-- Pass `nil`, or omit `message`, to clear the alert. An empty string is
-- rejected -- MQTT clears a retained topic with an empty payload, but that's
-- a wire-level detail this api doesn't expose.
-- If `alerts` was declared in `Device.new`, `id` must be one of them.
-- @tparam string id the alert id
-- @tparam[opt] string message the alert message; omit (or pass `nil`) to clear
-- @treturn true|packet_id|false ok, or false+err; see `mqtt.client:publish`
-- @see Device:get_alert
function Device:alert(id, message)
  assert(validate.validate_segment(id))
  if self.alerts then
    id = self.alerts[id] -- raises if `id` wasn't declared
  end
  assert(message == nil or (type(message) == "string" and message ~= ""),
         "expected 'message' to be nil, or a non-empty string")

  self._alert_state[id] = message
  self.logger:debug("[homie] alert '%s' %s", id,
                     message and ("set: " .. message) or "cleared")

  return self.mqtt:publish {
    topic = self.base_topic .. "$alert/" .. id,
    payload = message or "",
    qos = 2,
    retain = true,
  }
end



--- Returns an alert's last known message, or `nil` if it is currently
-- cleared (or was never set). This is the device's own, process-local view,
-- not read back from the broker -- it is always `nil` right after a restart,
-- even for an alert that was still active when the device last stopped.
-- If `alerts` was declared in `Device.new`, `id` must be one of them.
-- @tparam string id the alert id
-- @treturn string|nil
-- @see Device:alert
function Device:get_alert(id)
  assert(validate.validate_segment(id))
  if self.alerts then
    id = self.alerts[id] -- raises if `id` wasn't declared
  end
  return self._alert_state[id]
end



-- Clears every declared alert (see the `alerts` option in `Device.new`).
-- No-op if no `alerts` were declared. Called once, on start.
function Device:_clear_managed_alerts()
  if not self.alerts then
    return true
  end

  local topics = {}
  local ids = {}
  for id in pairs(self.alerts) do
    topics[self.base_topic .. "$alert/" .. id] = ""
    ids[#ids + 1] = id
    self._alert_state[id] = nil
  end

  local ok, err = utils.publish_topics(self.mqtt, topics, 2, true, 60)
  if ok then
    self.logger:debug("[homie] cleared %d declared alert(s) on start: %s",
                       #ids, table.concat(ids, ", "))
  end
  return ok, err
end



--- Publishes a non-retained log message on `$log/[level]`.
-- @tparam string level one of "debug", "info", "warn", "error", "fatal"
-- @tparam string message the message to log
-- @treturn true|packet_id|false ok, or false+err; see `mqtt.client:publish`
function Device:log(level, message)
  assert(VALID_LOG_LEVELS[level], "invalid log level: " .. tostring(level))
  return self.mqtt:publish {
    topic = self.base_topic .. "$log/" .. level,
    payload = message,
    qos = 0,
    retain = false,
  }
end



-- Runs the full first-connect sequence: restore -> verify -> publish -> subscribe.
-- Called from the FSM's "init" state `enter` callback. On any failure, logs and
-- returns, leaving the FSM in "init" -- the next CONNECT retries from scratch.
-- On success, transitions the FSM on to "ready" itself.
function Device:_run_init_sequence(sm)
  self._send_updates = false

  local ok, err = self:_announce_state("init")
  if not ok then
    self.logger:debug("[homie] init sequence aborted: %s", err)
    return
  end

  ok, err = self:_clear_managed_alerts()
  if not ok then
    self.logger:debug("[homie] init sequence aborted, failed clearing alerts: %s", err)
    return
  end

  if self.broker_state then
    ok, err = self:_restore_from_broker()
    if not ok then
      self.logger:debug(
        "[homie] init sequence aborted, failed restoring state from broker: %s", err)
      return
    end
  end

  self:verify_initial_values()

  -- from here on, property updates are sent individually again; everything set
  -- above (restored or default values) goes out together in the call below.
  self._send_updates = true

  ok, err = self:_publish_device()
  if not ok then
    self.logger:debug("[homie] init sequence aborted, failed publishing device: %s", err)
    self._send_updates = false
    return
  end

  ok, err = self:_subscribe_operational()
  if not ok then
    self.logger:debug("[homie] init sequence aborted, failed subscribing: %s", err)
    self._send_updates = false
    return
  end

  sm:transition_to("ready")
end



-- Shared by the "ready" and "disconnected" FSM states: just announce $state.
local function announce_state_on_enter(state_name)
  return function(sm, ctx)
    ctx.device:_announce_state(state_name)
  end
end


local function allow_transition()
  return true
end


-- The FSM class is built once at module load and shared by every Device
-- instance (each instance gets its own context/`ctx`, see `__init`).
-- States map 1:1 onto the Homie $state values the device can reach by itself
-- ("sleeping" and "lost" are not reachable this way -- see `Device.states`).
-- "offline" is this FSM's own pre-connect placeholder, not a Homie $state.
Device._device_fsm_class = StateMachine {
  initial_state = "offline",
  states = {
    offline = {
      transitions = { init = allow_transition, disconnected = allow_transition },
    },
    init = {
      enter = function(sm, ctx)
        ctx.device:_run_init_sequence(sm)
      end,
      transitions = {
        init = allow_transition,
        ready = allow_transition,
        disconnected = allow_transition,
      },
    },
    ready = {
      enter = announce_state_on_enter("ready"),
      transitions = { ready = allow_transition, disconnected = allow_transition },
    },
    disconnected = {
      enter = announce_state_on_enter("disconnected"),
      transitions = {},
    },
  },
}



function Device:_on_connect(connack)
  if connack.rc ~= 0 then
    return -- connection failed, exit and wait for reconnect
  end

  local state = self.fsm:get_current_state()

  if state == "ready" then
    -- warm reconnect after already having been ready: just re-announce $state
    -- to overwrite the will; retained values/subscriptions are assumed to
    -- still be in place (see homie5-core-plan.md's testability notes on why
    -- reconnect scenarios belong in the conformance tier, against a real broker).
    self.fsm:transition_to("ready")
    return
  end

  if self._initializing then
    -- a previous CONNECT's init sequence is still running (e.g. blocked on
    -- `copas.pause` while restoring broker state) -- this is a reconnect that
    -- raced it; ignore it and let the in-progress one finish or fail on its own.
    self.logger:debug("[homie] ignoring CONNECT received while still initializing")
    return
  end

  self._initializing = true
  self.fsm:transition_to("init")
  self._initializing = false
end



function Device:_on_message(msg)
  local results = self.mediator:publish(split_topic(msg.topic), msg)
  if #results == 0 then
    self.logger:debug("[homie] received unknown topic: %s", msg.topic)
  end
end



--- Starts the device. Hooks up the MQTT event handlers and adds the client to
-- the Copas MQTT loop. The device will connect, go through its init sequence
-- (publishing `$description` and subscriptions, recovering state from the
-- broker if configured to), reach `ready`, and reconnect automatically on
-- connection loss.
function Device:start()
  self.logger:debug("[homie] starting homie device '%s'", self.id)

  self.mqtt:on {
    connect = function(connack) self:_on_connect(connack) end,
    message = function(msg) self:_on_message(msg) end,
  }

  mqtt_loop.add(self.mqtt)
end



--- Stops the device cleanly: announces `$state = disconnected`, then shuts
-- down the MQTT client (which disables any further reconnects).
function Device:stop()
  self.fsm:transition_to("disconnected")
  self.mqtt:shutdown()
end



if _G._TEST then
  -- export local functions for test purposes
  Device._json_array = json_array
  Device._split_topic = split_topic
end


return Device
