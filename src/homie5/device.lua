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
local Future = require "copas.future"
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

-- the `homie5-device-profiles` extension id/version this library advertises
-- in `$description.extensions` whenever any node declares a `profile` --
-- provisional until registered for real via a PR to `homieiot/convention`.
local PROFILE_EXTENSION_ID = "nl.thijsschreijer.profiles:1.0"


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
    -- return a 2nd result value to indicate it was handled. Will be stored in
    -- mediator2's result array.
    return Mediator.CONTINUE, true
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
-- @tparam[opt] string opts.logLevel starting value for the auto-added `homie-log/1/0`
-- capability's `level` property (see `get_log_level`); defaults to `"info"` for a root
-- device, `"parent"` for a child device (added via `add_child`).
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
  -- `$log` topics AND unconditionally forwards every message to
  -- `logging.defaultLogger()` too (see `homie5.logging`). Pass `logger` in
  -- the options table to override, eg. with a plain console logger during
  -- development.
  self.logger = self.logger or require("homie5.logging").new {
    device = self,
  }

  -- device hierarchy: only ever set by `add_child`, never by a caller
  -- directly -- a child shares its parent's connection/dispatch instead of
  -- opening its own (see the `mqtt`/`mediator` setup below).
  local parent_device = self._parent_device

  -- domain: Base topic
  if parent_device then
    self.domain = parent_device.domain
  else
    self.domain = assert(validate.validate_domain(self.domain or "homie"))
  end

  -- id: Homie device ID
  if self.id == nil then
    self.id = ("homie-lua-%07x"):format(math.random(1, 0xFFFFFFF))
  end
  self.id = assert(validate.validate_segment(self.id))

  -- base_topic
  self.base_topic = self.domain .. "/" .. self.id .. "/"

  -- device hierarchy: a tree-wide id registry, shared by every device in
  -- the tree (not just direct siblings) -- two devices sharing an id would
  -- silently collide on the same base_topic. Also this device's `root`/
  -- `parent` ids for `$description` (both nil for the root device itself,
  -- per spec).
  self._id_registry = parent_device and parent_device._id_registry or {}
  assert(not self._id_registry[self.id], "duplicate device id in this tree: '" .. self.id .. "'")
  self._id_registry[self.id] = true
  if parent_device then
    self.parent_id = parent_device.id
    self.root_id = parent_device.root_id or parent_device.id
  end

  -- broker state (recover state from broker on initialization)
  if self.broker_state == nil then
    self.broker_state = false
  end
  if self.broker_state ~= false then
    assert(type(self.broker_state) == "number" and self.broker_state > 0,
           "expected 'broker_state' to be false, or a number greater than 0")
  end

  -- a child shares its parent's mediator -- see `_on_message`, which only
  -- ever runs once per tree (wired by `start()`, root-only), dispatching
  -- through whichever device's subscriber closures match the topic.
  self.mediator = parent_device and parent_device.mediator or Mediator()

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

  -- `homie-log/1/0` capability (see homie5-device-profiles' `cap-log.md`):
  -- every device gets a singleton `log` node with a settable/retained
  -- `level` property controlling what `self.logger` actually publishes.
  -- No opt-out, same precedent as `self.logger` itself above. Root devices
  -- default to "info", child devices to "parent" (follow the nearest
  -- ancestor's resolved level) -- both overridable via `opts.logLevel`. A
  -- root device given `logLevel = "parent"` fails below, in
  -- `validate_device`: `parent` is never in a root device's `format`, so
  -- the (resolved) default fails the property's own enum validation.
  self.nodes = self.nodes or {}
  assert(self.nodes.log == nil,
         "the 'log' node-id is reserved for the homie-log/1/0 capability")
  local log_format = "debug,info,warn,error,fatal,off"
  if parent_device then
    log_format = log_format .. ",parent"
  end
  local log_level = self.logLevel
  if log_level == nil then
    log_level = parent_device and "parent" or "info"
  end
  self.logLevel = nil
  self.nodes.log = {
    name = "Logging",
    profile = { "homie-log/1/0" },
    properties = {
      level = {
        name = "Log level",
        datatype = "enum",
        format = log_format,
        settable = true,
        retained = true,
        default = log_level,
        execute = function(prop, value, remote)
          -- always resync, even if the retained-publish below fails (eg.
          -- while disconnected): `prop:update` already stores the new
          -- value locally before attempting to publish, so the in-process
          -- threshold must track it regardless of publish outcome.
          local ok, err = prop:update(value)
          prop.device:_apply_log_level()
          return ok, err
        end,
      },
    },
  }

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
      if prop.retained and prop.settable then
        local topic = prop.topic .. "/$target"
        self._restore_topics[#self._restore_topics + 1] = topic
        self.mediator:addSubscriber(split_topic(topic), function(msg)
          self.mqtt:acknowledge(msg)
          self.logger:debug("[homie] restoring state from broker for '%s'", prop.topic)
          prop:rset(msg.payload)
          -- return a 2nd result value to indicate it was handled. Will be stored in
          -- mediator2's result array.
          return Mediator.CONTINUE, true
        end)
      end

      if prop.settable then
        local topic = prop.topic .. "/set"
        self._settable_topics[#self._settable_topics + 1] = topic
        self.mediator:addSubscriber(split_topic(topic), function(msg)
          self.mqtt:acknowledge(msg)
          prop:rset(msg.payload)
          -- return a 2nd result value to indicate it was handled. Will be stored in
          -- mediator2's result array.
          return Mediator.CONTINUE, true
        end)
      end
    end
  end

  -- Instantiate mqtt client. `clean = "first"` starts clean only on the very
  -- first connect, then luamqtt switches it to `false` so later reconnects
  -- resume the session. A child device shares its parent's connection
  -- instead -- only the root ever carries the MQTT Last-Will-and-Testament,
  -- per spec.
  if parent_device then
    self.mqtt = parent_device.mqtt
  else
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
  end

  self._initializing = false

  -- suppresses property publishes while restoring/verifying initial values
  -- during init, so only `_publish_device`'s one bulk publish announces them --
  -- flipped true just before that call, see `_run_init_sequence`.
  self._send_updates = false

  self.fsm = self._device_fsm_class({ device = self })

  -- direct children, keyed by id; see `add_child`/`remove_child`. Declaring
  -- `children` in `Device.new` is pure sugar for calling `add_child` here --
  -- one code path for "child exists," not two.
  local declared_children = self.children
  self.children = {}
  self._pending_removal = {}
  if declared_children ~= nil then
    assert(type(declared_children) == "table", "expected 'children' to be a table")
    for id, opts in pairs(declared_children) do
      self:add_child(id, opts)
    end
  end

  -- apply the resolved starting log level now, so `self.logger` is already
  -- correctly thresholded even before `start()` runs `verify_initial_values`
  -- (which re-applies it again once any broker-restored value is known).
  self:_apply_log_level()
end



--- Returns this device's effective `homie-log/1/0` severity threshold,
-- resolving a `level` of `"parent"` by walking up to the nearest ancestor
-- with a concrete value. Never itself returns `"parent"`.
-- @treturn string one of "debug", "info", "warn", "error", "fatal", "off"
function Device:get_log_level()
  local prop = self.nodes.log.properties.level
  local value = prop:get()
  if value == nil then
    value = prop.default
  end
  if value == "parent" then
    assert(self._parent_device,
           "device '" .. self.id .. "' has logLevel 'parent' but no parent device")
    return self._parent_device:get_log_level()
  end
  return value
end



-- (Re-)applies this device's resolved `homie-log/1/0` level to `self.logger`,
-- then cascades into any direct child currently set to `"parent"` -- so an
-- ancestor's level change propagates down immediately, without a child
-- having to poll for it. A child not in `"parent"` mode is left alone: its
-- effective level doesn't depend on this device. A `logger` passed in
-- through `opts.logger` may not implement `setLevel` (eg. a minimal stub
-- during development) -- skip applying to it rather than erroring.
function Device:_apply_log_level()
  if self.logger.setLevel then
    self.logger:setLevel(self:get_log_level():upper())
  end
  for _, child in pairs(self.children) do
    local child_prop = child.nodes.log.properties.level
    local child_value = child_prop:get()
    if child_value == nil then
      child_value = child_prop.default
    end
    if child_value == "parent" then
      child:_apply_log_level()
    end
  end
end



--- Returns the device's current `$state` (one of `Device.states`), or `nil` if it
-- has never connected yet.
-- @treturn string|nil
function Device:get_state()
  local state = self.fsm:get_current_state()
  if state == "offline" then
    return nil
  end
  if state == "reconfiguring" then
    -- internal-only FSM node; the wire-level `$state` it announces is
    -- "init", same as the spec requires for any `$description` change --
    -- see `reconfigure`.
    return self.states.init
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
  local children_ids = {}
  for id in pairs(self.children) do
    children_ids[#children_ids + 1] = id
  end

  -- auto-derived, same as `children` above: whenever the device itself, or
  -- any of its nodes, declares a `profile`, the matching extension-id gets
  -- listed here -- the caller never sets `extensions` itself (see
  -- `validate_device`).
  local extensions = {}
  if self.profile then
    extensions[1] = PROFILE_EXTENSION_ID
  else
    for _, node in pairs(self.nodes) do
      if node.profile then
        extensions[1] = PROFILE_EXTENSION_ID
        break
      end
    end
  end

  local description = {
    homie = self.homie,
    version = 1, -- no description-versioning scheme implemented yet
    name = self.name,
    nodes = {},
    children = utils.json_array(children_ids),
    root = self.root_id,     -- nil for the root device itself, per spec
    parent = self.parent_id, -- nil for the root device itself, per spec
    extensions = utils.json_array(extensions),
  }

  if self.profile then
    description["$profile"] = utils.json_array(self.profile)
  end

  for nodeid, node in pairs(self.nodes) do
    description.nodes[nodeid] = node:get_description()
  end

  return description
end



-- Builds the {topic = payload} entry for `$description`; shared by
-- `_publish_device` and the lighter `_publish_description`.
function Device:_description_topic()
  return self.base_topic .. "$description", cjson.encode(self:get_description())
end



-- Publishes just `$description` -- not property values -- used by `commit`
-- to republish a changed `children` list without resending everything.
function Device:_publish_description()
  local topic, payload = self:_description_topic()
  return utils.publish_topics(self.mqtt, { [topic] = payload }, 2, true, 60)
end



-- Publishes $description plus every retained property's value, and every
-- settable retained property's $target.
-- A retained property that still has no value (no `default`, and nothing
-- restored from the broker) is skipped entirely, rather than publishing a
-- placeholder -- so a timeseries logger subscribed to it sees no datapoint
-- at all until the device has a real value to report, instead of a bogus
-- one appearing on every restart.
function Device:_publish_device()
  local topics = {}
  local topic, payload = self:_description_topic()
  topics[topic] = payload
  if self.profile then
    for _, entry in ipairs(self.profile) do
      local name, major, minor = validate.validate_profile_entry(entry)
      topics[self.base_topic .. "$profile/" .. name .. "/" .. major] = minor
    end
  end
  for _, node in pairs(self.nodes) do
    if node.profile then
      for _, entry in ipairs(node.profile) do
        local name, major, minor = validate.validate_profile_entry(entry)
        topics[self.base_topic .. node.id .. "/$profile/" .. name .. "/" .. major] = minor
      end
    end
    for _, prop in pairs(node.properties) do
      if prop.retained then
        local value = prop:get()
        if value ~= nil then
          local pvalue = prop:pack(value)
          topics[prop.topic] = pvalue
          if prop.settable then
            topics[prop.topic .. "/$target"] = pvalue
          end
        end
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



-- Restores settable retained properties' values from the broker's "/$target"
-- topics: subscribes, waits `self.broker_state` seconds, then unsubscribes
-- again. Run concurrently across the whole device tree, via a
-- `copas.future` per device -- see `_restore_tree_from_broker` -- rather
-- than awaited inline here.
function Device:_restore_from_broker()
  local ok, err = utils.subscribe_topics(self.mqtt, self._restore_topics, false, 60)
  if not ok then
    return nil, err
  end

  copas.pause(self.broker_state)

  return utils.subscribe_topics(self.mqtt, self._restore_topics, true, 60)
end



-- Unpacks a `copas.future`'s pcall-style result into this module's own
-- `ok, err` convention. `future:get()` returns `true, <the future's own
-- return values>` if its function ran to completion (even if that
-- function itself reported failure as `nil, err`), or `false, errmsg` if
-- the function raised a Lua error instead of returning normally.
local function future_result(future)
  local completed, ok, err = future:get()
  if not completed then
    return nil, ok -- `ok` here is actually the Lua error message
  end
  return ok, err
end



-- Recurses through `device` and every descendant, kicking off a
-- `copas.future` for each one that still needs its broker-state restored:
-- skips any device with `broker_state == false`, and any already `"ready"`
-- from a warm reconnect (same skip `_handle_connect_self` applies to
-- individual devices). Appends `{device = device, future = future}` to
-- `futures` for each one started.
local function collect_restore_futures(device, futures)
  if device.broker_state and device.fsm:get_current_state() ~= "ready" then
    futures[#futures + 1] = {
      device = device,
      future = Future.addnamedthread(device.id, function()
        return device:_restore_from_broker()
      end),
    }
  end
  for _, child in pairs(device.children) do
    collect_restore_futures(child, futures)
  end
end



-- Runs every device-in-the-tree's broker-state restore concurrently, then
-- waits for all of them, storing each device's own `_restore_ok`/
-- `_restore_err` for `_run_init_sequence` to pick up. A tree of N devices
-- each needing `broker_state` seconds to restore then takes roughly
-- `max(broker_state)` overall instead of `sum(broker_state)` -- previously,
-- the depth-first connect walk ran each device's restore inline, one after
-- another, in the same coroutine. Called once per connect, from
-- `_on_connect`, before the depth-first walk starts; only meaningful on
-- the root (the one device `_on_connect` is ever called on), but recurses
-- through the whole tree from there.
function Device:_restore_tree_from_broker()
  local futures = {}
  collect_restore_futures(self, futures)
  for _, entry in ipairs(futures) do
    entry.device._restore_ok, entry.device._restore_err = future_result(entry.future)
  end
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
-- this is deferred to a future sibling repo (see plan.md's parked items).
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
-- `_send_property_value`) -- there is no send-queue yet, this is deferred to a
-- future sibling repo (see plan.md's parked items). Only called by
-- `Property:_set` for settable retained properties.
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
-- Pass `nil`, or omit `message`, to clear the alert; an empty string is
-- rejected, so there's exactly one way to clear an alert.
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



-- Runs the rest of the first-connect sequence: verify -> publish -> subscribe
-- (broker-state restore, if any, already ran tree-wide just before this --
-- see `_restore_tree_from_broker`). Called from the FSM's "init" state `enter`
-- callback. On any failure, logs and returns, leaving the FSM in "init" --
-- the next CONNECT retries from scratch. On success, transitions the FSM on
-- to "ready" itself.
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
    -- already run concurrently for the whole tree, in `_restore_tree_from_broker`,
    -- called from `_on_connect` before this device's own init sequence started.
    if not self._restore_ok then
      self.logger:debug(
        "[homie] init sequence aborted, failed restoring state from broker: %s",
        self._restore_err)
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



-- Shared by the "ready"/"reconfiguring"/"disconnected" FSM states: just
-- announce $state. `transition_to` only ever passes back the *first* value
-- an `enter` callback returns, and only ever as a go/no-go for the already-
-- completed transition (see statemachine.lua's docs: "enter cannot reject or
-- undo the transition... handle an entry operation's failure separately") --
-- so a `nil, err` announce failure can't be reported through its return.
-- Stash it on the device instead; `reconfigure()`/`commit()` read it back
-- right after calling `transition_to`.
local function announce_state_on_enter(state_name)
  return function(sm, ctx)
    ctx.device._announce_ok, ctx.device._announce_err =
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
-- "reconfiguring" is also internal-only -- see `reconfigure`.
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
      transitions = {
        ready = allow_transition,
        disconnected = allow_transition,
        reconfiguring = allow_transition,
      },
    },
    reconfiguring = {
      -- same wire-level `$state = "init"` the spec requires for any
      -- `$description` change, but distinct from the heavy connect-time
      -- `init` state above: entering it must NOT re-run `_run_init_sequence`
      -- (no re-clearing alerts, no broker-restore, no re-subscribe -- only
      -- `$description` changed, see `reconfigure`/`commit`).
      enter = announce_state_on_enter("init"),
      transitions = { ready = allow_transition, disconnected = allow_transition },
    },
    disconnected = {
      enter = announce_state_on_enter("disconnected"),
      transitions = {},
    },
  },
}



-- Per-device connect/reconnect handling: re-announce if already `ready`,
-- otherwise (re)try the init sequence. Applied to every device in a tree,
-- not only the one that owns the connection -- see `_handle_connect_recursive`.
function Device:_handle_connect_self()
  local state = self.fsm:get_current_state()

  if state == "ready" then
    -- warm reconnect after already having been ready: just re-announce $state
    -- to overwrite the will; retained values/subscriptions are assumed to
    -- still be in place (reconnect scenarios belong in the conformance tier,
    -- against a real broker, rather than the fake-broker unit tests).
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



-- Recurses depth-first -- every descendant before `self` -- so a child is
-- always brought fully online (or re-announced) before any ancestor that
-- would list it in its own `$description`.
function Device:_handle_connect_recursive()
  for _, child in pairs(self.children) do
    child:_handle_connect_recursive()
  end
  self:_handle_connect_self()
end



function Device:_on_connect(connack)
  if connack.rc ~= 0 then
    return -- connection failed, exit and wait for reconnect
  end
  self:_restore_tree_from_broker()
  self:_handle_connect_recursive()
end



function Device:_on_message(msg)
  local results = self.mediator:publish(split_topic(msg.topic), msg)
  if #results == 0 then
    self.logger:debug("[homie] received unknown topic: %s", msg.topic)
  end
end



--- Adds a child device to this device's tree. Before this device has ever
-- been `ready` (including before the first `start()`, or while still
-- connecting for the first time), this just registers the child -- it comes
-- online together with this device, no broker activity yet. Once this
-- device is `ready`, call `reconfigure()` first; `add_child` then only
-- mutates the children list, with the actual publishing done by `commit()`.
-- @tparam string id the child's device id, unique across the whole tree
-- @tparam[opt={}] table opts same as `Device.new`'s `opts`, except `domain`
-- (inherited from this device) and `id` (use the `id` argument instead)
-- @treturn Device the newly created child device
-- @see Device:remove_child
-- @see Device:reconfigure
function Device:add_child(id, opts)
  assert(self.fsm:get_current_state() ~= "ready",
         "add_child() requires reconfigure() first once the device is ready")

  opts = opts or {}
  assert(type(opts) == "table", "expected 'opts' to be a table")
  opts.id = id
  opts._parent_device = self -- forces this device's own domain, see `__init`

  local child = Device.new(opts)
  self.children[id] = child
  return child
end



--- Removes a child device, following the same timing rules as `add_child`.
-- @tparam string id the child's device id
-- @see Device:add_child
-- @see Device:reconfigure
function Device:remove_child(id)
  assert(self.fsm:get_current_state() ~= "ready",
         "remove_child() requires reconfigure() first once the device is ready")

  local child = self.children[id]
  assert(child, "no such child: '" .. id .. "'")
  assert(next(child.children) == nil,
         "cannot remove child '" .. id .. "': it still has children of its own")

  self.children[id] = nil
  self._id_registry[id] = nil
  self._pending_removal[id] = child
end



--- Moves this device from `ready` into a lightweight reconfiguration window
-- -- wire-level `$state = "init"`, same as the spec requires for any
-- `$description` change -- so `add_child`/`remove_child` can be called.
-- Finish with `commit()`. The device is already in the reconfiguration
-- window on return either way; a `nil+err` return only means the broker
-- never acknowledged the `$state` announcement -- `add_child`/`remove_child`
-- and `commit()` can still be used normally.
-- @treturn[1] true
-- @treturn[2] nil
-- @treturn[2] string error message
-- @see Device:commit
function Device:reconfigure()
  assert(self.fsm:get_current_state() == "ready",
         "reconfigure() requires the device to be ready")
  self.fsm:transition_to("reconfiguring")
  if not self._announce_ok then
    return nil, self._announce_err
  end
  return true
end



--- Ends a `reconfigure()` window: brings every newly-added child fully
-- online (child-first, per spec), republishes this device's own
-- `$description` exactly once with the final children list, announces
-- `$state = "ready"` again, then clears every removed child's own retained
-- topics (parent-update-first, per spec). Blocks until every publish
-- involved is acknowledged. The device is already `ready` by the time this
-- returns `nil+err` for the `$state` announcement itself not having been
-- acknowledged -- call `reconfigure()`/`commit()` again to retry just that.
-- @treturn[1] true
-- @treturn[2] nil
-- @treturn[2] string error message
-- @see Device:reconfigure
function Device:commit()
  assert(self.fsm:get_current_state() == "reconfiguring",
         "commit() requires a matching reconfigure() first")

  for _, child in pairs(self.children) do
    if child.fsm:get_current_state() == "offline" then
      child.fsm:transition_to("init")
    end
  end

  local ok, err = self:_publish_description()
  if not ok then
    return nil, err
  end

  self.fsm:transition_to("ready")
  if not self._announce_ok then
    return nil, self._announce_err
  end

  for id, child in pairs(self._pending_removal) do
    if child.fsm:get_current_state() ~= "offline" then
      -- was actually published at some point; nothing to retract otherwise
      ok, err = self:_clear_child_topics(child)
      if not ok then
        -- leave it in `_pending_removal` so a later `commit()` retries clearing
        -- it instead of losing track of it entirely
        return nil, err
      end
    end
    self._pending_removal[id] = nil
  end

  return true
end



-- Clears a removed child's own retained topics: `$state` first (an empty
-- retained payload there means "this device no longer exists", per spec),
-- then its other retained attributes and property values.
function Device:_clear_child_topics(child)
  local ok, err = utils.publish_topics(
    child.mqtt, { [child.base_topic .. "$state"] = "" }, 2, true, 60)
  if not ok then
    return nil, err
  end

  local topics = { [child.base_topic .. "$description"] = "" }
  for id in pairs(child.alerts or {}) do
    topics[child.base_topic .. "$alert/" .. id] = ""
  end
  for id in pairs(child._alert_state) do
    topics[child.base_topic .. "$alert/" .. id] = ""
  end
  if child.profile then
    for _, entry in ipairs(child.profile) do
      local name, major = validate.validate_profile_entry(entry)
      topics[child.base_topic .. "$profile/" .. name .. "/" .. major] = ""
    end
  end
  for _, node in pairs(child.nodes) do
    if node.profile then
      for _, entry in ipairs(node.profile) do
        local name, major = validate.validate_profile_entry(entry)
        topics[child.base_topic .. node.id .. "/$profile/" .. name .. "/" .. major] = ""
      end
    end
    for _, prop in pairs(node.properties) do
      topics[prop.topic] = ""
      if prop.retained then
        topics[prop.topic .. "/$target"] = ""
      end
    end
  end

  return utils.publish_topics(child.mqtt, topics, 2, true, 60)
end



--- Starts the device. Hooks up the MQTT event handlers and adds the client to
-- the Copas MQTT loop. The device will connect, go through its init sequence
-- (publishing `$description` and subscriptions, recovering state from the
-- broker if configured to), reach `ready`, and reconnect automatically on
-- connection loss. Must be called on the root device -- a child comes online
-- automatically together with its tree, see `add_child`.
function Device:start()
  assert(self._parent_device == nil, "start() must be called on the root device")
  self.logger:debug("[homie] starting homie device '%s'", self.id)

  self.mqtt:on {
    connect = function(connack) self:_on_connect(connack) end,
    message = function(msg) self:_on_message(msg) end,
  }

  mqtt_loop.add(self.mqtt)
end



--- Stops the device cleanly: announces `$state = disconnected` for every
-- device in the tree, then shuts down the shared MQTT client (which
-- disables any further reconnects). Must be called on the root device.
function Device:stop()
  assert(self._parent_device == nil, "stop() must be called on the root device")
  self:_disconnect_recursive()
  self.mqtt:shutdown()
end



-- Recurses depth-first -- every descendant before `self` -- announcing
-- `$state = disconnected` for the whole tree before the shared connection
-- actually shuts down.
function Device:_disconnect_recursive()
  for _, child in pairs(self.children) do
    child:_disconnect_recursive()
  end
  self.fsm:transition_to("disconnected")
end



if _G._TEST then
  -- export local functions for test purposes
  Device._split_topic = split_topic
end


return Device
