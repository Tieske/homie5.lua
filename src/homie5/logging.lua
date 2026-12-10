--- Lualogging appender that forwards to a Homie device's `$log` topics.
-- Publishes each log message through `homie5.device:log`. The device's
-- `$log` topics are not retained and not queued by the broker, so while
-- the device is disconnected a message would simply be lost; this appender
-- falls back to another logger in that case instead -- see `M.new`.
--
-- Every `Device` already gets one of these for free, as `device.logger`
-- (see `homie5.device:__init`) -- this module is for building one by hand,
-- eg. to pass a different `backup_logger`, or for use outside a `Device`.
-- @usage
-- local Device = require "homie5.device"
--
-- local device = Device.new { id = "thermostat", uri = "localhost:1883", ... }
-- device:start()
--
-- -- publishes to the device's own $log/[level] topics, falling back to
-- -- `logging.defaultLogger()` (console, by default) whenever it can't
-- -- (e.g. it's disconnected)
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

local M = setmetatable({}, {
  __call = function(self, ...)
    -- calling on the module instantiates a new logger
    return self.new(...)
  end,
})



--- Creates a new logger that publishes to a device's `$log/[level]` topics.
-- If the device can't publish (eg. it isn't connected), the message is
-- handed to `backup_logger` instead -- it is not buffered or replayed once
-- the device reconnects.
-- @tparam table params
-- @tparam homie5.device params.device the device to log to
-- @tparam[opt] logger params.backup_logger logger to fall back to when the
-- device can't publish. When omitted, every fallback looks up
-- `logging.defaultLogger()` again at that moment, so pointing the global
-- default elsewhere later is picked up automatically; an explicit
-- `backup_logger` is used as-is and does not change afterwards.
-- @tparam[opt] string params.logLevel starting log level, see `logging.new`
-- @treturn logger a lualogging logger object
function M.new(params)
  assert(type(params) == "table", "expected params to be a table")
  local device = assert(params.device, "params.device is required")
  local backup_logger = params.backup_logger
  local startLevel = params.logLevel or logging.defaultLevel()

  return logging.new(function(self, level, message)
    local ok = device:log(LEVEL_NAMES[level], message)
    if not ok then
      return (backup_logger or logging.defaultLogger()):log(level, message)
    end
    return true
  end, startLevel)
end


return M
