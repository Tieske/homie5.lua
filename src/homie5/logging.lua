--- Lualogging logger that fans out to a Homie device's `$log` topics and a
-- system logger.
-- Every message reaches both: it is published through `homie5.device:log`
-- (the device's own `$log` topics -- not retained, not queued by the
-- broker, so a message sent while disconnected is simply lost), and it is
-- unconditionally forwarded to `system_logger` too, prefixed with the
-- device id. Each side is gated independently, by its own, already correct
-- level -- there is no shared/synced threshold between them.
--
-- Every `Device` already gets one of these for free, as `device.logger`
-- (see `homie5.device:__init`) -- this module is for building one by hand,
-- eg. to pass a different `system_logger`, or for use outside a `Device`.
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

local M = setmetatable({}, {
  __call = function(self, ...)
    -- calling on the module instantiates a new logger
    return self.new(...)
  end,
})



-- Renders `fmt, ...` into a single, already-formatted message, the same way
-- lualogging's own (private) message formatting does. Needed here because
-- the result is formatted once and forwarded as a plain string to *both*
-- children, rather than risking a stray `%` in the rendered message being
-- misinterpreted by a second, independent format pass on the system side.
local function render(fmt, ...)
  local f_type = type(fmt)
  if f_type == "string" then
    if select("#", ...) > 0 then
      local ok, msg = pcall(string.format, fmt, ...)
      if ok then
        return msg
      end
      return "Error formatting log message: " .. msg
    end
    return fmt
  elseif f_type == "function" then
    return fmt(...)
  end
  return tostring(fmt)
end



--- Creates a new logger that publishes to a device's `$log/[level]` topics
-- and unconditionally forwards every message to a system logger too.
-- @tparam table params
-- @tparam homie5.device params.device the device to log to
-- @tparam[opt] logger params.system_logger logger every message is also
-- unconditionally forwarded to (prefixed with the device id), independently
-- of whatever `$log` publishing does -- not just a fallback for when it
-- fails. Resolved once, right here, not re-looked-up later: an explicit
-- `system_logger` is used as-is; omitted, `logging.defaultLogger()` is
-- looked up now. Must not itself be a homie5 device logger -- that would
-- recurse forever once that other device also forwards to it.
-- @tparam[opt] string params.logLevel starting log level for the `$log`
-- side, see `logging.new`
-- @treturn logger a lualogging-shaped logger object
function M.new(params)
  assert(type(params) == "table", "expected params to be a table")
  local device = assert(params.device, "params.device is required")
  local startLevel = params.logLevel or logging.defaultLevel()

  local system_logger = params.system_logger or logging.defaultLogger()
  assert(not system_logger._homie5_device_logger,
         "params.system_logger (or the current logging.defaultLogger()) is "..
         "a homie5 device logger itself -- forwarding to it would recurse forever")

  -- the `$log` side: unchanged responsibility, gated by its own level
  -- (driven by the `homie-log/1/0` capability's `level` property, via
  -- `setLevel` below).
  local device_logger = logging.new(function(self, level, message)
    return device:log(LEVEL_NAMES[level], message)
  end, startLevel)

  local wrapper = { _homie5_device_logger = true }

  for _, level in ipairs(LOG_LEVELS) do
    local name = level:lower()
    wrapper[name] = function(_, fmt, ...)
      local msg = render(fmt, ...)
      device_logger:log(level, msg)
      system_logger:log(level, "[%s] %s", device.id, msg)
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

  -- mirrors lualogging's own `getPrint`; also doubles as the signal
  -- `logging.defaultLogger()` checks for to confirm it was handed a real
  -- logger object (see lualogging's `logging.defaultLogger`).
  function wrapper:getPrint(level)
    return function(...)
      local args = { n = select("#", ...), ... }
      for i = 1, args.n do args[i] = tostring(args[i]) end
      self:log(level, table.concat(args, " ", 1, args.n))
    end
  end

  return wrapper
end


return M
