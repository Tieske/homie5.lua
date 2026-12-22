# 2. Advanced topics

## 2.1 Testing your own device

`homie5.device.new` accepts a `connector` option -- the same seam
[busted-luamqttt](https://github.com/Tieske/busted-luamqttt) uses to drive a
device against an in-process fake broker instead of a real one:

```lua
local FakeBroker4 = require "busted-luamqttt.fake_broker4"
local broker = FakeBroker4.new()

local device = Device.new {
  id = "test-device",
  uri = "fake-broker",           -- required by luamqtt, but unused by the fake connector
  connector = broker:connector(),
  homie = "5.0",
  name = "Test Device",
  nodes = { ... },
}
```

See this project's own `spec/06-device_spec.lua` for worked examples, and
`spec/07-conformance_spec.lua` for the handful of scenarios (retained-message
delivery, restoring state across a reconnect) that need a real broker, via
`busted-luamqttt.real_broker`.

## 2.2 Overriding `execute` vs. `update`

`Property:update(value)` is the low-level call: it validates, checks whether
the value actually changed, and publishes if so. `Property:execute(value, remote)`
sits above it and is what actually runs when a value is set --
locally (`Property:set()`) or remotely (through `.../set`, with `remote =
true`). Override `execute` when setting a property should *do* something
(e.g. drive real hardware) rather than just record a new value; call
`self:update(...)` once that's done (possibly more than once, for a
long-running change -- see `homie5.property`).

## 2.3 Call order: `set`, `rset`, and validation

```text
rset(pvalue)                          -- remote, via MQTT .../set
  gate: init-phase (retained + settable only) or settable
  unpack(pvalue) -> value
  _set(value, pvalue)
    validate(value)
    remote = true
    if retained and settable: publish $target
    execute(value, remote)            -- default: update(value)
      validate(value)  -- again
      pack + compare + publish value

set(value)                            -- local application code
  _set(value, nil)
    validate(value)
    remote = false; pvalue = pack(value)
    if retained and settable: publish $target
    execute(value, remote)            -- default: update(value)
      validate(value)  -- again
      pack + compare + publish value
```

A few things that aren't obvious from reading either call alone:

* `rset` gates the attempt before touching the value at all: during the
  device's init phase a settable retained property accepts it (restoring
  `$target`); once operational, every settable property does, whether
  retained or not.
* `validate` runs twice in the default path: once in `_set`, and again
  inside `update`. That's not redundant -- `execute` can be overridden to
  *not* call `update` immediately (e.g. a long-running hardware change), so
  `update` must stand on its own and revalidate whatever it's eventually
  called with.
* `$target` (the value the device is working towards) and the property's
  actual value are two different publishes: `_set` always publishes
  `$target` first (for settable retained properties), then `execute`/`update`
  publishes the value itself once it has actually changed.

## 2.4 What's not implemented yet

* The `datetime` datatype.
* The `sleeping` device state.
* An outgoing send-queue for values set while disconnected -- property
  updates made while offline are simply dropped, not queued.

## 2.5 Logging

`homie5` logs through [LuaLogging](https://github.com/lunarmodules/lualogging)'s
default logger. Configure that logger (level, appender, ...) the way you
would for any other LuaLogging-based library; `homie5` itself doesn't touch
the logging configuration beyond calling `require("logging").defaultLogger()`.

This is the library's own internal diagnostic logger, not `device.logger` --
see [1.5 Alerts, logging and broadcasts](01-introduction.md.html#1_5_Alerts__logging_and_broadcasts)
for the per-device `$log`/`homie-log/1/0` model. Every device's log messages
also unconditionally land here too, so this default logger gives a single
destination with both the library's own diagnostics and every device's own
messages.

**Configure the default logger before constructing a device.**
`device.logger` captures `logging.defaultLogger()` once, at construction
time -- not re-looked-up on every message. Set up the default logger (an
env-configured one, a syslog appender, whatever) *before* calling
`Device.new{...}`; configuring it afterwards leaves any device already
built still forwarding to whatever the default logger was at the time it
was constructed.

```lua
require("logging.envconfig").set_default_logger("MY_APP_LOG") -- configure first
local device = Device.new { ... }                             -- then construct
```

Pointing the default logger at a device's own `.logger` -- directly, or
transitively -- would recurse forever, since every message `.logger`
handles would forward right back into itself. `Device.new` checks for this
and raises an error instead.

**Building a `device.logger`-shaped logger by hand.**
`homie5.logging` is what builds `device.logger` under the hood; use it
directly to get the same `$log` + default-logger fan-out for a logger that
isn't tied to a `Device.new{...}` call -- for example, code that runs
before a device exists, or a helper module that only has a device
reference, not a `Device.new{...}` call site of its own:

```lua
local homie5_logging = require "homie5.logging"

local logger = homie5_logging.new {
  device = some_device,     -- required; whose '$log' topics to publish to
  logLevel = "info",        -- optional, defaults to LuaLogging's own defaultLevel()
}

logger:warn("running low on memory") -- same fan-out as device.logger
```

The returned logger duck-types as a real LuaLogging logger (it implements
`getPrint`), so it works anywhere one is expected -- e.g. passed as
`logger` to another library's own `Device.new{...}`-style constructor.
