local FakeBroker4 = require "busted-luamqttt.fake_broker4"

local Device = require "homie5.device"


describe("homie5.device: homie-log/1/0 capability", function()


  local broker


  local function new_device(opts)
    opts.homie = opts.homie or "5.0"
    opts.name = opts.name or "Test Device"
    opts.nodes = opts.nodes or {}
    opts.uri = opts.uri or "fake-broker"
    opts.connector = opts.connector or broker:connector()
    return Device.new(opts)
  end


  local function child_opts(opts)
    opts = opts or {}
    opts.homie = opts.homie or "5.0"
    opts.name = opts.name or "Test Child"
    opts.nodes = opts.nodes or {}
    return opts
  end


  before_each(function()
    broker = FakeBroker4.new()
  end)


  after_each(function()
    broker:stop()
  end)



  describe("node auto-added", function()

    it("adds a singleton 'log' node with a 'level' property, no opt-out", function()
      local device = new_device({ id = "dev1" })

      assert.is_table(device.nodes.log)
      assert.is_table(device.nodes.log.properties.level)
      assert.same({ "homie-log/1/0" }, device.nodes.log.profile)
    end)


    it("gives a root device a format without 'parent'", function()
      local device = new_device({ id = "dev1" })

      assert.equals("debug,info,warn,error,fatal,off", device.nodes.log.properties.level.format)
    end)


    it("gives a child device a format including 'parent'", function()
      local device = new_device({ id = "bridge" })
      local child = device:add_child("gas", child_opts())

      assert.equals(
        "debug,info,warn,error,fatal,off,parent", child.nodes.log.properties.level.format)
    end)


    it("rejects a device that declares its own 'log' node", function()
      assert.has_error(function()
        new_device({ id = "dev1", nodes = { log = { name = "x", properties = {} } } })
      end)
    end)

  end)



  describe("default/override logLevel", function()

    it("defaults a root device to 'info'", function()
      local device = new_device({ id = "dev1" })

      assert.equals("info", device:get_log_level())
    end)


    it("defaults a child device to 'parent', resolved to the root's level", function()
      local device = new_device({ id = "bridge" })
      local child = device:add_child("gas", child_opts())

      assert.equals("info", child:get_log_level())
    end)


    it("accepts an explicit 'logLevel' override on construction", function()
      local device = new_device({ id = "dev1", logLevel = "debug" })

      assert.equals("debug", device:get_log_level())
    end)


    it("rejects logLevel = 'parent' on a root device", function()
      assert.has_error(function()
        new_device({ id = "dev1", logLevel = "parent" })
      end)
    end)

  end)



  describe("effective threshold (self.logger)", function()

    it("applies the resolved level to self.logger on construction", function()
      local device = new_device({ id = "dev1", logLevel = "warn" })

      assert.equals("WARN", device.logger.level)
    end)


    it("'off' suppresses self.logger entirely", function()
      local device = new_device({ id = "dev1", logLevel = "off" })

      assert.equals("OFF", device.logger.level)
    end)


    it("setting 'level' through the property changes self.logger's threshold", function()
      local device = new_device({ id = "dev1" })

      device.nodes.log.properties.level:set("error")

      assert.equals("ERROR", device.logger.level)
    end)


    it("a child in 'parent' mode follows a live change to its parent's level", function()
      local device = new_device({ id = "bridge" })
      local child = device:add_child("gas", child_opts())

      assert.equals("INFO", child.logger.level)

      device.nodes.log.properties.level:set("debug")

      assert.equals("DEBUG", child.logger.level)
    end)


    it("a child with an explicit level ignores its parent's change", function()
      local device = new_device({ id = "bridge" })
      local child = device:add_child("gas", child_opts{ logLevel = "error" })

      device.nodes.log.properties.level:set("debug")

      assert.equals("ERROR", child.logger.level)
    end)


    it("a custom logger without setLevel is left alone instead of erroring", function()
      local custom_logger = { debug = function() end }

      assert.has_no.errors(function()
        new_device({ id = "dev1", logger = custom_logger })
      end)
    end)

  end)

end)
