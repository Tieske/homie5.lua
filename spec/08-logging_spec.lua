local logging = require "logging"
local homie5_appender = require "homie5.logging"


describe("homie5.logging", function()


  local function fake_device(log_ok)
    local calls = {}
    return {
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


  it("does not fall back to backup_logger when the device publishes successfully", function()
    local device = fake_device(true)
    local backup, backup_calls = spy_logger()
    local log = homie5_appender.new{ device = device, backup_logger = backup }

    log:info("all good")

    assert.same({}, backup_calls)
  end)


  it("falls back to backup_logger when the device can't publish", function()
    local device = fake_device(false)
    local backup, backup_calls = spy_logger()
    local log = homie5_appender.new{ device = device, backup_logger = backup }

    log:error("oops")

    assert.same({ { level = "error", message = "oops" } }, device.calls)
    assert.same({ { level = "ERROR", message = "oops" } }, backup_calls)
  end)


  it("defaults backup_logger to logging.defaultLogger(), looked up dynamically", function()
    local original = logging.defaultLogger()
    local device = fake_device(false)
    local log = homie5_appender.new{ device = device }

    -- changing the default *after* `new` is called must still be picked up;
    -- the lookup is not a one-time snapshot taken at `new` time.
    local backup, backup_calls = spy_logger()
    logging.defaultLogger(backup)

    log:fatal("broker gone")

    logging.defaultLogger(original)

    assert.same({ { level = "FATAL", message = "broker gone" } }, backup_calls)
  end)


  it("does not re-resolve an explicitly given backup_logger", function()
    local device = fake_device(false)
    local explicit, explicit_calls = spy_logger()
    local log = homie5_appender.new{ device = device, backup_logger = explicit }

    local other, other_calls = spy_logger()
    logging.defaultLogger(other)

    log:fatal("broker gone")

    assert.same({ { level = "FATAL", message = "broker gone" } }, explicit_calls)
    assert.same({}, other_calls)
  end)

end)
