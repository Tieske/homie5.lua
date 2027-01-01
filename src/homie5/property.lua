--- Homie property implementation.
-- A `Property` belongs to a `Node`, and holds a single value of a Homie
-- datatype. See `homie5.device` for how properties are declared.

local datatypes = require "homie5.datatypes"

local Property = {}
Property.__index = Property

--- The name of the property (string, read-only).
-- @field Property.name

--- Is the property a `retained` value? (boolean, read-only)
-- @field Property.retained

--- Is the property a `settable` value? (boolean, read-only)
-- @field Property.settable

--- The value of the property, do not use. Please use `Property:get` and `Property:set` to
-- read/write the value.
-- @field Property.value

--- The owning `Device` of the property (read-only).
-- @field Property.device

--- The owning `Node` of the property (read-only).
-- @field Property.node

--- The MQTT topic for the property (string, read-only).
-- @field Property.topic

--- The property datatype (string, read-only).
-- @field Property.datatype

--- The property format (string, read-only).
-- @field Property.format

--- The property unit (string, read-only).
-- @field Property.unit

--- The property id, as it appears in the MQTT topic (string, read-only).
-- @field Property.id

--- The ancestor class (read-only). Useful when overriding methods, and needing access to
-- the original methods.
-- @field Property.super



--- Gets the current value.
--
-- *NOTE*: during initialization of a device this can return `nil`!
-- @return the (unpacked) value
-- @see Property:unpack
function Property:get()
  return self.value
end



--- Deserializes a value received over MQTT.
-- Override in case of (de)serialization needs.
--
-- *NOTE*: check return values!! `nil` is a valid value, so check 2nd return value for errors.
-- @tparam string value string value to unpack/deserialize
-- @return any type of value (including `nil`), returns an error string as 2nd value on errors.
-- @see Property:unpack
function Property:unpack(value)
  if value == nil then
    -- a zero-length MQTT payload decodes to `nil`, not "", at the wire level;
    -- guard here so a malformed/empty incoming message can't crash a datatype's
    -- unpack function (which all assume a string) when a remote client sends one.
    return nil, "received an empty MQTT payload, expected a value"
  end
  return datatypes.unpack[self.datatype](self, value)
end



--- Checks an (unpacked) value. Base implementation
-- only checks format. Override for more validation checks.
-- This also implements minor updates of the values, e.g. when a value is numeric
-- and a `step` is provided in the format, the value will be rounded to the nearest step.
-- Or truthy/falsy input for a boolean type that will be converted to a boolean value.
-- For color values it will return only a single type, based on precedence set. If the
-- value is an XYZ value, only 2 need to be present, the third will be calculated and added.
-- @param value the (unpacked) value to validate
-- @return `value` if ok, `nil+err` if not. The value returned can be falsy, so check the 2nd
-- return value for errors!
function Property:validate(value)
  return datatypes.validate[self.datatype](self, value)
end



--- Serializes a value to send over MQTT.
-- Override in case of (de)serialization needs. Since this method is only called after
-- `Property:validate`, it should always succeed. Any reason for not succeeding should
-- be handled when validating.
-- @param value the unpacked value to be serialized into a string
-- @return packed value (string), or nil+err on failure
-- @see Property:unpack
function Property:pack(value)
  return datatypes.pack[self.datatype](self, value)
end



--- Compares 2 (unpacked) values for equality. If old and new values are equal,
-- no updates need to be transmitted. If values are unpacked into complex structures
-- override this to check for equality.
-- @param value1 the (unpacked) value to compare with the 2nd
-- @param value2 the (unpacked) value to compare with the 1st
-- @return boolean
function Property:values_same(value1, value2)
  return datatypes.values_same(self.datatype, value1, value2)
end



--- Called when remotely setting the value, through the MQTT topic.
-- There should be no need to override this method.
-- This executes: `Property:unpack`, `Property:validate`, `Property:set`, in that order.
-- Logs an error if something is wrong, and doesn't change the value in that case.
-- @tparam string pvalue string, the packed value as received.
-- @return `true` or `nil+err`
-- @see Property:set
function Property:rset(pvalue)
  if self.device:_is_init_phase() then
    -- device is still in its init phase, restoring a settable property's
    -- last commanded value from the broker's retained $target topic (see
    -- `homie5.device:__init`'s restore subscriptions).
    if not self.retained or not self.settable then
      self.device.logger:debug(
        "[homie] rset: skipping non-restorable property during init phase '%s'", self.topic)
      return true
    end
  else
    -- operational: block the attempt if not settable
    if not self.settable then
      self.device.logger:debug(
        "[homie] rset: attempt to set a non-settable property '%s' (ignoring)", self.topic)
      return nil, "property is not settable"
    end
  end

  local value, err = self:unpack(pvalue)
  if err then -- note: check err, not value!
    self.device.logger:debug("[homie] rset: remote device tried setting '%s' with a bad value " ..
             "that failed unpacking: %s", self.topic, err)
    return nil, "bad value"
  end

  self.device.logger:debug("[homie] rset: setting '%s = %s'", self.topic, pvalue)
  local ok, err = self:_set(value, pvalue)
  if not ok then
    self.device.logger:debug(
      "[homie] rset: remote device tried setting '%s' with a bad value: %s", self.topic, err)
    return nil, "bad value"
  end
  return true
end



-- internal set implementation
-- @param value the (unpacked) value to set
-- @tparam[opt] string pvalue the packed value to set. It should only be provided when
-- the value is set through MQTT (`Property:rset`), and never through `Property:set`.
-- @return truthy on success or falsy+error
function Property:_set(value, pvalue)
  local value, err = self:validate(value)
  if err then
    return nil, err
  end

  local remote = true
  if pvalue == nil then
    remote = false
    pvalue = self:pack(value)
  end

  if self.retained and self.settable then
    -- $target: signals the value the device is working towards, whether
    -- driven by this remote `/set` or by the device's own internal logic.
    -- Only settable properties get one -- a non-settable property mirrors
    -- a measured/reported value with no target concept of its own; per the
    -- Homie5 spec, a bridging device must not invent one for it.
    self.device:_send_property_target(self.topic, pvalue)
  end

  local ok, err = self:execute(value, remote)
  if ok or err ~= nil then
    return ok, err
  end

  -- ensure we log this common user error to provide some nice and easy feedback
  local info = debug.getinfo(self.execute)
  error(("the 'execute' method (defined: %s:%s) failed: should return either 'truthy', " ..
         "or 'falsy + error'"):format(tostring(info.source), tostring(info.linedefined)))
end



--- Local application code can set a value through this method.
-- @param value the (unpacked) value to set
-- @return truthy on success or falsy+error
function Property:set(value)
  return self:_set(value, nil)
end



--- Local application code should implement this method for settable properties.
-- Implement actual changing device behaviour here
-- by overriding. When overriding, it should call `Property:update` and return success or failure.
--
-- If the method is an instantaneous action, then it can immediately call `Property:update`.
-- However, if the change takes some time, then the method should start a task that will
-- (repeatedly) call `Property:update` with actual status updates.
--
-- Default just calls `Property:update` with the given value.
-- @param value the (unpacked and validated) value to set
-- @tparam[opt=false] bool remote if truthy, the change came in over MQTT (via `Property:rset`)
-- @return truthy on success or falsy+error
function Property:execute(value, remote)
  return self:update(value)
end



--- Validates the value and updates `Property.value`. Will send the MQTT update message. No need to
-- override.
--
-- *NOTE*: if the property is NOT 'retained', then `force` will always be set to `true`.
-- @param value the new (unpacked) value to set
-- @tparam[opt=false] bool force set to truthy to always send an update, even if unchanged.
-- @return true, or nil+error
function Property:update(value, force)
  local value, err = self:validate(value)
  if err then
    return nil, err
  end

  if not self.retained then
    -- if not retained then always update
    force = true
  end

  if not force then
    -- a property's very first write is never a no-op, regardless of what
    -- values_same() would say for this datatype -- `nil` (never set) isn't
    -- a real value to compare against, it's the absence of one (eg. a
    -- boolean's `not not nil == false`, which would otherwise wrongly look
    -- "the same" as an actual `false`; GH#34).
    if self:get() ~= nil and self:values_same(value, self:get()) then
      return true -- no need for updates
    end
  end

  local pvalue, err = self:pack(value)
  if not pvalue then
    return nil, err
  end

  self.value = value

  -- craft mqtt packet and send it
  return self.device:_send_property_value(self.topic, pvalue, self.retained)
end



--- Returns a newly built description table of the property, for the device's `$description`.
-- @treturn table
function Property:get_description()
  return {
    name = self.name,
    datatype = self.datatype,
    format = self.format or datatypes.DEFAULT_FORMATS[self.datatype] or nil,
    settable = not not self.settable,
    retained = not not self.retained,
    unit = self.unit,
  }
end



return Property
