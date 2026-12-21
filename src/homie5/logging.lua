--- Lualogging logger that fans out to a Homie device's `$log` topics and
-- the process-wide default logger.
-- Every message reaches both: it is published through `homie5.device:log`
-- (the device's own `$log` topics -- not retained, not queued by the
-- broker, so a message sent while disconnected is simply lost), and it is
-- unconditionally forwarded to `logging.defaultLogger()` too, prefixed with
-- the device id. Each side is gated independently, by its own, already
-- correct level -- there is no shared/synced threshold between them.
--
-- Every `Device` already gets one of these for free, as `device.logger`
-- (see `homie5.device:__init`) -- this module is for building one by hand,
-- eg. for use outside a `Device`. The returned wrapper duck-types as a
-- regular lualogging logger (it has `getPrint` too), so it works anywhere
-- one is expected.
-- @usage
-- local Device = require "homie5.device"
--
-- local device = Device.new { id = "thermostat", uri = "localhost:1883", ... }
-- device:start()
--
-- -- publishes to the device's own $log/[level] topics, AND forwards to
-- -- `logging.defaultLogger()` (console, by default)
-- device.logger:warn("running low on memory")

--- lualogging module, required here once.
local logging = require "logging"

-- lualogging's uppercase level constants, mapped to the lowercase ones
-- `homie5.device:log` accepts.
local LEVEL_NAMES = {
  DEBUG = "debug",
  INFO = "info",
  WARN = "warn",
  ERROR = "error",
  FATAL = "fatal",
}

-- the levels that get a log-call convenience method; "OFF" does not (matches
-- lualogging's own `logging.new`, which never assigns one for it either).
local LOG_LEVELS = { "DEBUG", "INFO", "WARN", "ERROR", "FATAL" }

-- lualogging's `getPrint` is a plain `(self, level)` function with no state
-- tied to the instance it came from -- it only reads `self.level_order` and
-- calls `self:log(...)`. Reused as-is here (grabbed once off a throwaway
-- instance) so our wrapper duck-types as a proper lualogging logger, which
-- `logging.defaultLogger()`'s own setter requires.
local GET_PRINT = logging.new(function() end).getPrint

local M = setmetatable({}, {
  __call = function(self, ...)
    -- calling on the module instantiates a new logger
    return self.new(...)
  end,
})



--- Creates a new logger that publishes to a device's `$log/[level]` topics
-- and unconditionally forwards every message to the process-wide default
-- logger too.
-- @tparam table params
-- @tparam homie5.device params.device the device to log to
-- @tparam[opt] string params.logLevel starting log level for the `$log`
-- side, see `logging.new`
-- @treturn logger a lualogging-shaped logger object
function M.new(params)
  assert(type(params) == "table", "expected params to be a table")
  local device = assert(params.device, "params.device is required")
  local startLevel = params.logLevel or logging.defaultLevel()

  -- resolved once, right here, not re-looked-up per message: mirrors
  -- `luamqttt`'s own frozen-capture convention, so the whole stack shares
  -- one `logging.defaultLogger()` as its single system-wide sink.
  local system_logger = logging.defaultLogger()
  assert(not system_logger._homie5_device_logger,
         "the current logging.defaultLogger() is a homie5 device logger "..
         "itself -- forwarding to it would recurse forever")

  -- the `$log` side, gated by its own level (driven by the `homie-log/1/0`
  -- capability's `level` property, via `setLevel` below).
  local device_logger = logging.new(function(self, level, message)
    return device:log(LEVEL_NAMES[level], message)
  end, startLevel)

  local wrapper = { _homie5_device_logger = true, getPrint = GET_PRINT }

  for _, level in ipairs(LOG_LEVELS) do
    local name = level:lower()
    wrapper[name] = function(_, fmt, ...)
      device_logger[name](device_logger, fmt, ...)
      system_logger:log(level, "[%s] " .. tostring(fmt), device.id, ...)
    end
  end

  function wrapper:log(level, fmt, ...)
    return self[LEVEL_NAMES[level]](self, fmt, ...)
  end

  -- only the `$log` side's threshold ever changes here -- `system_logger`'s
  -- own level is independently owned (eg. by an env var) and is never
  -- written to by this wrapper.
  function wrapper:setLevel(level)
    device_logger:setLevel(level)
    -- mirror the $log side's own level/level_order onto the wrapper itself,
    -- so reading `device.logger.level` (a common introspection shortcut)
    -- keeps reflecting the threshold that actually governs `$log`.
    self.level = device_logger.level
    self.level_order = device_logger.level_order
  end

  -- initialize level/level_order (needed by getPrint's gate check), matching
  -- lualogging's own `logging.new`, which also sets the level once before
  -- returning.
  wrapper:setLevel(startLevel)

  return wrapper
end


return M
