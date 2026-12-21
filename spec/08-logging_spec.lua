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


  -- sets `logging.defaultLogger()` to `logger`; call the returned function
  -- to put it back.
  local function stub_default_logger(logger)
    local original = logging.defaultLogger()
    logging.defaultLogger(logger)
    return function() logging.defaultLogger(original) end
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


  it("always forwards to the default logger, regardless of $log publish outcome", function()
    local device = fake_device(true)
    local sys, sys_calls = spy_logger()
    local restore = stub_default_logger(sys)
    local log = homie5_appender.new{ device = device }
    restore()

    log:info("all good")

    assert.same({ { level = "INFO", message = "[thermostat] all good" } }, sys_calls)
  end)


  it("still forwards to the default logger when $log publish fails", function()
    local device = fake_device(false)
    local sys, sys_calls = spy_logger()
    local restore = stub_default_logger(sys)
    local log = homie5_appender.new{ device = device }
    restore()

    log:error("oops")

    assert.same({ { level = "error", message = "oops" } }, device.calls)
    assert.same({ { level = "ERROR", message = "[thermostat] oops" } }, sys_calls)
  end)


  it("resolves the default logger once, at construction, not again per message", function()
    local device = fake_device(false)
    local first, first_calls = spy_logger()
    local restore = stub_default_logger(first)
    local log = homie5_appender.new{ device = device }
    restore()

    local later, later_calls = spy_logger()
    restore = stub_default_logger(later)
    log:fatal("broker gone")
    restore()

    assert.same({ { level = "FATAL", message = "[thermostat] broker gone" } }, first_calls)
    assert.same({}, later_calls)
  end)


  it("exposes getPrint, duck-typing as a regular lualogging logger", function()
    local device = fake_device(true)
    local log = homie5_appender.new{ device = device }

    local info_print = log:getPrint("INFO")
    info_print("hello", "world")

    assert.same({ { level = "info", message = "hello world" } }, device.calls)
  end)


  it("rejects when the default logger is itself a homie5 device logger", function()
    local other_device = fake_device(true, "other")
    local other_log = homie5_appender.new{ device = other_device }
    local restore = stub_default_logger(other_log)

    local ok = pcall(homie5_appender.new, { device = fake_device(true) })

    restore()
    assert.is_false(ok)
  end)


  it("setLevel only re-thresholds $log, never the default logger's own level", function()
    local device = fake_device(true)
    local sys, sys_calls = spy_logger()
    local restore = stub_default_logger(sys)
    local log = homie5_appender.new{ device = device }
    restore()

    log:setLevel("ERROR")
    log:debug("quiet on $log, loud on the system logger")

    assert.same({}, device.calls)
    assert.same(
      { { level = "DEBUG", message = "[thermostat] quiet on $log, loud on the system logger" } },
      sys_calls)
  end)


  it("gates independently -- device more verbose than the default logger", function()
    local device = fake_device(true)
    local sys, sys_calls = spy_logger()
    sys:setLevel("ERROR")
    local restore = stub_default_logger(sys)
    local log = homie5_appender.new{ device = device, logLevel = "DEBUG" }
    restore()

    log:debug("visible on $log, not on the system logger")

    assert.same({ { level = "debug", message = "visible on $log, not on the system logger" } },
                device.calls)
    assert.same({}, sys_calls)
  end)


  it("gates independently -- the default logger more verbose than device", function()
    local device = fake_device(true)
    local sys, sys_calls = spy_logger()
    sys:setLevel("DEBUG")
    local restore = stub_default_logger(sys)
    local log = homie5_appender.new{ device = device, logLevel = "INFO" }
    restore()

    log:debug("blocked on $log, reaches system")

    assert.same({}, device.calls)
    assert.same(
      { { level = "DEBUG", message = "[thermostat] blocked on $log, reaches system" } },
      sys_calls
    )
  end)

end)
