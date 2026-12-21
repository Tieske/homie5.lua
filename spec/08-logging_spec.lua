local logging = require "logging"
local homie5_appender = require "homie5.logging"


describe("homie5.logging", function()


  local function fake_device(log_ok, id)
    local calls = {}
    return {
      id = id or "thermostat",
      calls = calls,
      log = function(self, level, message)
        calls[#calls + 1] = { level = level, message = message }
        return log_ok
      end,
    }
  end


  local function spy_logger()
    local calls = {}
    local logger = logging.new(function(self, level, message)
      calls[#calls + 1] = { level = level, message = message }
      return true
    end)
    return logger, calls
  end


  it("requires a device", function()
    assert.has_error(function() homie5_appender.new{} end)
  end)


  it("forwards log messages to the device, mapping levels to lowercase", function()
    local device = fake_device(true)
    local log = homie5_appender.new{ device = device }

    log:warn("running low on memory")

    assert.same({ { level = "warn", message = "running low on memory" } }, device.calls)
  end)


  it("always forwards to system_logger, regardless of whether $log publish succeeds", function()
    local device = fake_device(true)
    local sys, sys_calls = spy_logger()
    local log = homie5_appender.new{ device = device, system_logger = sys }

    log:info("all good")

    assert.same({ { level = "INFO", message = "[thermostat] all good" } }, sys_calls)
  end)


  it("still forwards to system_logger when $log publish fails", function()
    local device = fake_device(false)
    local sys, sys_calls = spy_logger()
    local log = homie5_appender.new{ device = device, system_logger = sys }

    log:error("oops")

    assert.same({ { level = "error", message = "oops" } }, device.calls)
    assert.same({ { level = "ERROR", message = "[thermostat] oops" } }, sys_calls)
  end)


  it("resolves system_logger once, at construction, not again per message", function()
    local original = logging.defaultLogger()
    local device = fake_device(false)
    local log = homie5_appender.new{ device = device }

    -- changing the default *after* `new` is called must NOT be picked up;
    -- unlike the old `backup_logger`, this is a one-time, frozen lookup.
    local later, later_calls = spy_logger()
    logging.defaultLogger(later)

    log:fatal("broker gone")

    logging.defaultLogger(original)

    assert.same({}, later_calls)
  end)


  it("does not re-resolve an explicitly given system_logger", function()
    local device = fake_device(false)
    local explicit, explicit_calls = spy_logger()
    local log = homie5_appender.new{ device = device, system_logger = explicit }

    local other, other_calls = spy_logger()
    logging.defaultLogger(other)

    log:fatal("broker gone")

    assert.same({ { level = "FATAL", message = "[thermostat] broker gone" } }, explicit_calls)
    assert.same({}, other_calls)
  end)


  it("rejects a system_logger that is itself a homie5 device logger", function()
    local other_device = fake_device(true, "other")
    local other_log = homie5_appender.new{ device = other_device }

    assert.has_error(function()
      homie5_appender.new{ device = fake_device(true), system_logger = other_log }
    end)
  end)


  it("rejects when the current default logger is itself a homie5 device logger", function()
    -- lualogging's own `defaultLogger()` setter requires a `getPrint` method
    -- to accept a new value, which our wrapper doesn't have -- so this
    -- scenario can't be set up through that setter. Stub the getter itself
    -- instead, bypassing that unrelated check to still exercise our own
    -- invariant.
    local original_fn = logging.defaultLogger
    local other_device = fake_device(true, "other")
    local other_log = homie5_appender.new{ device = other_device }
    logging.defaultLogger = function() return other_log end

    local ok = pcall(homie5_appender.new, { device = fake_device(true) })

    logging.defaultLogger = original_fn

    assert.is_false(ok)
  end)


  it("setLevel only re-thresholds $log, never system_logger's own level", function()
    local device = fake_device(true)
    local sys, sys_calls = spy_logger()
    local log = homie5_appender.new{ device = device, system_logger = sys }

    log:setLevel("ERROR")
    log:debug("quiet on $log, loud on the system logger")

    assert.same({}, device.calls)
    assert.same(
      { { level = "DEBUG", message = "[thermostat] quiet on $log, loud on the system logger" } },
      sys_calls)
  end)


  it("gates independently -- device more verbose than system_logger", function()
    local device = fake_device(true)
    local sys, sys_calls = spy_logger()
    sys:setLevel("ERROR")
    local log = homie5_appender.new{ device = device, system_logger = sys, logLevel = "DEBUG" }

    log:debug("visible on $log, not on the system logger")

    assert.same({ { level = "debug", message = "visible on $log, not on the system logger" } },
                device.calls)
    assert.same({}, sys_calls)
  end)


  it("gates independently -- system_logger more verbose than device", function()
    local device = fake_device(true)
    local sys, sys_calls = spy_logger()
    sys:setLevel("DEBUG")
    local log = homie5_appender.new{ device = device, system_logger = sys, logLevel = "INFO" }

    log:debug("blocked on $log, reaches system")

    assert.same({}, device.calls)
    assert.same(
      { { level = "DEBUG", message = "[thermostat] blocked on $log, reaches system" } },
      sys_calls
    )
  end)

end)
