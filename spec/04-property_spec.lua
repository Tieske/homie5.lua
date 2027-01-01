describe("homie5.property", function()


  local Property


  -- Builds a minimal stand-in for `Device`, recording every `$target` and
  -- value publish it's asked to send, so tests can assert on them without
  -- any real MQTT client or FSM involved.
  local function new_stub_device(init_phase)
    return {
      sent_targets = {},
      sent_values = {},

      logger = { debug = function() end },

      _is_init_phase = function() return init_phase end,

      _is_online = function() return true end,

      _send_property_target = function(self, topic, pvalue)
        self.sent_targets[#self.sent_targets + 1] = { topic = topic, pvalue = pvalue }
        return true
      end,

      _send_property_value = function(self, topic, pvalue, retained)
        self.sent_values[#self.sent_values + 1] = {
          topic = topic, pvalue = pvalue, retained = retained,
        }
        return true
      end,
    }
  end


  local function new_property(opts)
    opts.device = opts.device or new_stub_device(false)
    opts.topic = opts.topic or "homie/5/dev/node/prop"
    return setmetatable(opts, Property)
  end


  before_each(function()
    Property = require "homie5.property"
  end)



  describe("get() / set()", function()

    it("starts with no value", function()
      local prop = new_property({ datatype = "string", retained = true })

      assert.is_nil(prop:get())
    end)


    it("stores the value given to set()", function()
      local prop = new_property({ datatype = "string", retained = true })

      assert.is_true(prop:set("hello"))
      assert.equals("hello", prop:get())
    end)

  end)



  describe("unpack() / validate() / pack()", function()

    it("dispatches to the datatype's functions", function()
      local prop = new_property({ datatype = "integer", retained = true })

      assert.equals(5, (prop:unpack("5")))
      assert.equals(5, (prop:validate(5)))
      assert.equals("5", (prop:pack(5)))
    end)


    it("reports an error instead of crashing on a nil (zero-length payload) value", function()
      local prop = new_property({ datatype = "integer", retained = true })

      local v, err = prop:unpack(nil)

      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("values_same()", function()

    it("delegates to the datatype's comparison", function()
      local prop = new_property({ datatype = "integer", retained = true })

      assert.is_true(prop:values_same(5, 5))
      assert.is_false(prop:values_same(5, 6))
    end)

  end)



  describe("update()", function()

    it("sends a value update on the first call", function()
      local device = new_stub_device(false)
      local prop = new_property({ datatype = "string", retained = true, device = device })

      assert.is_true(prop:update("hello"))
      assert.equals(1, #device.sent_values)
      assert.equals("hello", device.sent_values[1].pvalue)
      assert.is_true(device.sent_values[1].retained)
    end)


    it("skips sending when the value is unchanged and retained", function()
      local device = new_stub_device(false)
      local prop = new_property({ datatype = "string", retained = true, device = device })

      prop:update("hello")
      prop:update("hello")

      assert.equals(1, #device.sent_values)
    end)


    it("always sends again when force is true", function()
      local device = new_stub_device(false)
      local prop = new_property({ datatype = "string", retained = true, device = device })

      prop:update("hello")
      prop:update("hello", true)

      assert.equals(2, #device.sent_values)
    end)


    it("always sends again for a non-retained property, even with the same value", function()
      local device = new_stub_device(false)
      local prop = new_property({ datatype = "string", retained = false, device = device })

      prop:update("hello")
      prop:update("hello")

      assert.equals(2, #device.sent_values)
      assert.is_false(device.sent_values[1].retained)
    end)


    it("rejects a value that fails validation, without sending", function()
      local device = new_stub_device(false)
      local prop = new_property({ datatype = "integer", retained = true, device = device })

      local ok, err = prop:update(1.5)

      assert.is_nil(ok)
      assert.is_string(err)
      assert.equals(0, #device.sent_values)
    end)


    it("registers a boolean property's first value, even when it's `false` " ..
       "(regression GH#34)", function()
      local device = new_stub_device(false)
      local prop = new_property({ datatype = "boolean", retained = true, device = device })

      assert.is_true(prop:update(false))
      assert.equals(1, #device.sent_values)
      assert.is_false(prop:get())
    end)


    it("applies a boolean `default = false` on a never-set property " ..
       "(regression GH#34)", function()
      -- mirrors the exact call sequence `Device:verify_initial_values()` uses
      local device = new_stub_device(false)
      local prop = new_property({
        datatype = "boolean", retained = true, device = device, default = false,
      })

      assert.is_nil(prop:get())
      local val = prop:get()
      if val == nil then val = prop.default end
      assert.is_true((prop:_set(val, nil)))
      assert.is_false(prop:get())
      assert.equals(1, #device.sent_values)
    end)

  end)



  describe("_set()", function()

    it("sends $target for a settable retained property", function()
      local device = new_stub_device(false)
      local prop = new_property({
        datatype = "string", retained = true, settable = true, device = device,
      })

      prop:_set("hello", nil)

      assert.equals(1, #device.sent_targets)
      assert.equals("hello", device.sent_targets[1].pvalue)
    end)


    it("does not send $target for a non-settable property", function()
      local device = new_stub_device(false)
      local prop = new_property({
        datatype = "string", retained = true, settable = false, device = device,
      })

      prop:_set("hello", nil)

      assert.equals(0, #device.sent_targets)
    end)


    it("does not send $target for a non-retained property", function()
      local device = new_stub_device(false)
      local prop = new_property({
        datatype = "string", retained = false, settable = true, device = device,
      })

      prop:_set("hello", nil)

      assert.equals(0, #device.sent_targets)
    end)


    it("treats a nil pvalue as a local (non-remote) set, packing the value itself", function()
      local device = new_stub_device(false)
      local prop = new_property({
        datatype = "integer", retained = true, settable = true, device = device,
      })

      prop:_set(5, nil)

      assert.equals("5", device.sent_targets[1].pvalue)
    end)


    it("uses the given pvalue as-is for a remote set", function()
      local device = new_stub_device(false)
      local prop = new_property({
        datatype = "integer", retained = true, settable = true, device = device,
      })

      prop:_set(5, "005")

      assert.equals("005", device.sent_targets[1].pvalue)
    end)


    it("passes the 'remote' flag through to execute()", function()
      local device = new_stub_device(false)
      local prop = new_property({ datatype = "integer", retained = true, device = device })
      local seen_remote

      prop.execute = function(self, value, remote)
        seen_remote = remote
        return self:update(value)
      end

      prop:_set(5, nil)
      assert.is_false(seen_remote)

      prop:_set(5, "5")
      assert.is_true(seen_remote)
    end)


    it("returns the validation error without calling execute()", function()
      local prop = new_property({ datatype = "integer", retained = true })
      prop.execute = function() error("execute should not have been called") end

      local ok, err = prop:_set(1.5, nil)

      assert.is_nil(ok)
      assert.is_string(err)
    end)


    it("raises a clear error when execute() returns neither truthy nor falsy+error", function()
      local prop = new_property({ datatype = "integer", retained = true })
      prop.execute = function() end -- misbehaving override: returns nothing

      assert.has_error(function() prop:_set(5, nil) end)
    end)

  end)



  describe("rset()", function()

    it("rejects a value for a non-settable property while operational", function()
      local device = new_stub_device(false) -- not in init phase
      local prop = new_property({
        datatype = "string", retained = true, settable = false, device = device,
      })

      local ok, err = prop:rset("hello")

      assert.is_nil(ok)
      assert.equals("property is not settable", err)
    end)


    it("accepts a value for a settable property while operational", function()
      local device = new_stub_device(false)
      local prop = new_property({
        datatype = "string", retained = true, settable = true, device = device,
      })

      assert.is_true(prop:rset("hello"))
      assert.equals("hello", prop:get())
    end)


    it("accepts a value for a settable, retained property during init (restore)", function()
      local device = new_stub_device(true) -- in init phase
      local prop = new_property({
        datatype = "string", retained = true, settable = true, device = device,
      })

      assert.is_true(prop:rset("hello"))
      assert.equals("hello", prop:get())
    end)


    it("skips a non-retained property during init without error", function()
      local device = new_stub_device(true)
      local prop = new_property({
        datatype = "string", retained = false, settable = true, device = device,
      })

      assert.is_true(prop:rset("hello"))
      assert.is_nil(prop:get())
    end)


    it("skips a retained, non-settable property during init without error", function()
      local device = new_stub_device(true)
      local prop = new_property({
        datatype = "string", retained = true, settable = false, device = device,
      })

      assert.is_true(prop:rset("hello"))
      assert.is_nil(prop:get())
    end)


    it("reports a bad-value error when unpacking fails", function()
      local device = new_stub_device(false)
      local prop = new_property({
        datatype = "integer", retained = true, settable = true, device = device,
      })

      local ok, err = prop:rset("not-an-integer")

      assert.is_nil(ok)
      assert.equals("bad value", err)
    end)


    it("reports a bad-value error when validation fails", function()
      local device = new_stub_device(false)
      local prop = new_property({
        datatype = "integer", retained = true, settable = true, device = device, format = "0:10",
      })

      local ok, err = prop:rset("50")

      assert.is_nil(ok)
      assert.equals("bad value", err)
    end)

  end)



  describe("get_description()", function()

    it("falls back to the datatype's default format when none is set", function()
      local prop = new_property({ datatype = "integer", retained = true, name = "Count" })

      assert.same({
        name = "Count",
        datatype = "integer",
        format = ":",
        settable = false,
        retained = true,
        unit = nil,
      }, prop:get_description())
    end)


    it("uses the property's own format when given", function()
      local prop = new_property({
        datatype = "integer", retained = true, name = "Count", format = "0:10",
      })

      assert.equals("0:10", prop:get_description().format)
    end)


    it("normalizes settable/retained to real booleans", function()
      local prop = new_property({ datatype = "string", name = "N", settable = nil, retained = nil })

      local description = prop:get_description()
      assert.is_boolean(description.settable)
      assert.is_boolean(description.retained)
    end)

  end)

end)
