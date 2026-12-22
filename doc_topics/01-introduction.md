# 1. Introduction

`homie5` is a Lua implementation of a [Homie 5.0](https://homieiot.github.io/)
device: the side that exposes nodes and properties over MQTT, not a
controller or discovery client.

## 1.1 Declaring a device

A device is a plain table of nodes, which are plain tables of properties,
passed to `homie5.device.new`:

```lua
local Device = require "homie5.device"

local device = Device.new {
  id = "thermostat",       -- becomes the MQTT topic segment
  uri = "localhost:1883",  -- the broker to connect to
  homie = "5.0",
  name = "Example Thermostat",

  nodes = {
    room = {
      name = "Room",
      properties = {
        temperature = {
          name = "Current temperature",
          datatype = "float",
          unit = "°C",
        },
        ["target-temp"] = {
          name = "Target temperature",
          datatype = "float",
          settable = true,
          default = 21.0,
        },
      },
    },
  },
}

device:start()
```

`device:start()` hooks the device into the [copas](https://github.com/lunarmodules/copas)
event loop (via `mqtt.loop`); run `copas.loop()` afterwards to actually connect
and keep the device running. See `examples/example1.lua.html` for a complete,
runnable example.

## 1.2 Properties

Each property declaration accepts (see `homie5.property`):

* `datatype` (required): one of `string`, `integer`, `float`, `boolean`,
  `enum`, `color`, `duration` or `json` (`datetime` is not implemented yet).
* `settable` (default `false`): whether a controller may change it, via
  `.../set`.
* `retained` (default `true`): whether the value survives a disconnect/restart
  on the broker.
* `unit`, `format`: see the [Homie specification](https://homieiot.github.io/)
  for the format syntax per datatype.
* `default`: the value used the first time the device starts (or when nothing
  could be restored, see `broker_state` below).

Reading and writing a property's value from your own code goes through
`Property:get()` and `Property:set()`. To react to a controller's own
`/set` requests, override `execute` on the property (see the example) --
the default implementation just calls `Property:update()` immediately.

## 1.3 Device lifecycle

A device moves through `init` → `ready` on every (re)connect, following the
Homie `$state` values; `device:get_state()` reports the current one (or `nil`
before the device has connected at all). `device:stop()` announces
`disconnected` and shuts the connection down cleanly.

## 1.4 Restoring state across restarts

Properties are normally reset to their `default` on every process restart.
To instead recover a settable property's last known value from the broker's
retained `.../$target` topic, pass `broker_state = <seconds>`: the device
subscribes to those topics for that many seconds right after connecting,
before falling back to `default` for anything it didn't hear back. This only
applies to settable properties -- a non-settable one always starts from
`default`, since it has no `$target` of its own to restore from.

## 1.5 Alerts and broadcasts

* `device:alert(id, message)` publishes a retained `$alert/[id]`; call it
  with no message (or `nil`) to clear it. `device:get_alert(id)` returns the
  last message set, or `nil` if it's currently cleared -- this is the
  device's own, process-local view, not read back from the broker, so it's
  `nil` again right after every restart.
* Pass `alerts = {"battery-low", "wifi-lost", ...}` to `Device.new` to
  declare a fixed set of alert ids up front: `alert()`/`get_alert()` then
  reject any other id, and every declared id gets cleared automatically on
  `start()`. Without it, any id is accepted, unmanaged.
* When declared, `device.alerts` becomes a lookup table you can use instead
  of the raw id strings, so a typo is caught immediately instead of silently
  doing nothing:

  ```lua
  local device = Device.new {
    ...
    alerts = { "battery-low", "wifi-lost" },
  }

  device:alert(device.alerts["battery-low"], "battery at 5%")
  device:alert(device.alerts.wifi_lost) -- typo: raises, instead of a no-op
  ```

  An id outside the declared list raises an error rather than returning `nil`.
* A `broadcast` table of `{ [topic] = handler }` entries lets the device react
  to `$broadcast` messages, which any device on the same domain may send and
  any device may receive.

## 1.6 Logging

* `device:log(level, message)` publishes a non-retained `$log/[level]`
  (`level` is one of `debug`, `info`, `warn`, `error`, `fatal`).

Every device gets its own [lualogging](https://lunarmodules.github.io/lualogging/)
-shaped logger for free, as `device.logger` -- `log:warn(...)`-style calls on
it reach two destinations at once:

```lua
device.logger:warn("running low on memory")
```

* it is published to the device's own `$log` topics (not retained, so a
  message sent while the device is disconnected is simply lost), and
* it is unconditionally forwarded, prefixed with the device id, to
  `logging.defaultLogger()`, resolved once, at device construction (not
  re-looked-up later, mirroring the convention `luamqttt` itself already
  uses for its own internal logging: configure your logger before creating
  anything).

Each destination is gated independently, by its own level: `$log` by this
device's `homie-log/1/0` threshold below, the default logger by whatever
level it already has. Neither is synced to the other, so a device's own
level can be more -- or less -- verbose than what the default logger is
currently configured to show, without either side leaking into the other's
visibility.

Pass `logger` in `Device.new{...}` to use a different logger instead -- e.g.
a plain console logger during development, so nothing is published to `$log`
at all. The default logger must not itself be another device's `.logger`,
or every one of its messages would recurse into it forever -- constructing
a device checks for this and raises an error rather than risk it. See
`homie5.logging` for building a logger by hand, and for internal library
diagnostics: every `Device` logs its own lifecycle at `debug` level through
`device.logger`.

Every device also auto-implements the
[`homie-log/1/0`](https://github.com/Tieske/homie5-device-profiles/blob/main/docs/cap-log.md)
capability -- a singleton `log` node with a settable, retained `level`
property that is the severity threshold for `device.logger`'s `$log` side
(the controller-facing one; the default logger's own level is unaffected).
There's no opt-out, the same as `device.logger` itself above. A root device
defaults to `"info"`; a child device defaults to `"parent"`, following its
nearest ancestor's resolved level (recursively). Override either default with
`logLevel` in `Device.new{...}`:

```lua
local device = Device.new {
  ...
  logLevel = "debug", -- overrides the "info"/"parent" default
}

device:get_log_level() --> the resolved, concrete level: never "parent"
```

Setting `level` -- locally through `device.nodes.log.properties.level`, or
remotely by a controller -- takes effect immediately: it re-thresholds
`device.logger`'s `$log` side and cascades into any direct child still left
on `"parent"`,
so an ancestor's level change propagates down without polling. `off` fully
suppresses `$log` publishing for that device (mapped to LuaLogging's own
`OFF` level); `parent` is only offered as a value on a child device, and only
when its parent also implements `homie-log/1/0`.

## 1.7 Device hierarchy

A device can have child devices of its own -- each a full sibling device
(own `$state`/`$description`/`$log`/etc., own base topic), sharing the
parent's MQTT connection rather than opening a new one. Only the root
device carries the MQTT Last-Will-and-Testament; a child is simply any
device with a parent.

Declare children up front, the same way as `nodes`:

```lua
local device = Device.new {
  id = "p1-bridge",
  ...
  children = {
    electricity = { homie = "5.0", name = "Electricity meter", nodes = {...} },
    gas         = { homie = "5.0", name = "Gas meter", nodes = {...} },
  },
}
device:start()
```

Children declared this way come online together with the device on
`start()`. To add or remove a child while already running, bracket the
change with `reconfigure()`/`commit()`:

```lua
device:reconfigure()
local gas = device:add_child("gas", { homie = "5.0", name = "Gas meter", nodes = {...} })
device:remove_child("some-other-child")
local ok, err = device:commit()
```

`reconfigure()` moves the device into a brief reconfiguration window
(`device:get_state()` reports `"init"`, same as the spec requires for any
`$description` change); `add_child`/`remove_child` just edit the children
list; `commit()` does the actual work in one fixed, blocking, acked
sequence: bring every newly added child fully online first, republish this
device's own `$description` exactly once with the final children list and
announce `$state = "ready"` again, then clear every removed child's own
retained topics. Batch as many additions/removals as needed inside one
`reconfigure()`/`commit()` bracket -- it only republishes the parent's
description once, however many children changed.

`add_child`/`remove_child` outside that bracket, while the device is
already `ready`, raise an error telling you to `reconfigure()` first.
Before the device has ever been `ready` (including before the first
`start()`), they're unrestricted -- that's how the `children = {...}`
declaration above works under the hood.

A child can have children of its own (no nesting-depth limit, per spec),
using the same `add_child`/`remove_child`/`reconfigure`/`commit` methods --
there's nothing root-specific about them. `remove_child` errors if the
target still has children of its own; remove those first. `start()`/
`stop()` remain root-only, since only the root owns the actual connection.
