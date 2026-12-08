--- Lualogging appender that forwards to a Homie device's `$log` topics.
-- Publishes each log message through `homie5.device:log`. The device's
-- `$log` topics are not retained and not queued by the broker, so while
-- the device is disconnected a message would simply be lost; this appender
-- falls back to another logger in that case instead -- see `M.new`.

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
-- device can't publish; defaults to `logging.defaultLogger()`
-- @tparam[opt] string params.logLevel starting log level, see `logging.new`
-- @treturn logger a lualogging logger object
function M.new(params)
  assert(type(params) == "table", "expected params to be a table")
  local device = assert(params.device, "params.device is required")
  local backup_logger = params.backup_logger or logging.defaultLogger()
  local startLevel = params.logLevel or logging.defaultLevel()

  return logging.new(function(self, level, message)
    local ok = device:log(LEVEL_NAMES[level], message)
    if not ok then
      return backup_logger:log(level, message)
    end
    return true
  end, startLevel)
end


logging.homie5 = M
return M
