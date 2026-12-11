-- Example: a minimal thermostat device, with one settable property.
--
-- Connects to a local MQTT broker, publishes its Homie 5 description and
-- state, and lets a controller change its target temperature through
-- "homie/5/thermostat/room/target-temp/set".
--
-- Run a broker first, e.g.: docker run --rm -p 1883:1883 eclipse-mosquitto:2

local copas = require "copas"
local Device = require "homie5.device"

local device = Device.new {
  id = "thermostat",
  uri = "localhost:1883",
  homie = "5.0",
  name = "Example Thermostat",

  -- declares the only alert this device will ever raise; `device.alerts`
  -- then exposes it as `device.alerts.overheat` instead of a magic string,
  -- and any other id passed to `alert()`/`get_alert()` raises an error
  alerts = { "overheat" },

  nodes = {
    room = {
      name = "Room",
      properties = {
        temperature = {
          name = "Current temperature", datatype = "float", unit = "°C", default = 21.0,
        },
        ["target-temp"] = {
          name = "Target temperature", datatype = "float", unit = "°C",
          settable = true, default = 21.0, format = "5:30",

          -- called whenever a controller publishes to ".../target-temp/set"
          execute = function(self, value, remote)
            -- `self` is the property; `self.device` is this same device, so
            -- this ends up on the device's own $log/info topic
            self.device.logger:info("target temperature set to %.1f (remote: %s)",
                                     value, tostring(remote))
            return self:update(value)
          end,
        },
      },
    },
  },
}

-- every device gets its own logger (`device.logger`), publishing to its own
-- $log/[level] topics and falling back to `logging.defaultLogger()` (console,
-- by default) while it's disconnected -- see `homie5.logging`.
device:start()

-- simulate the room slowly drifting towards its target, once a minute
copas.addthread(function()
  local room = device.nodes.room
  while true do
    copas.pause(60)
    local current = room.properties.temperature:get()
    local target = room.properties["target-temp"]:get()
    if current and target then
      local new_value = current + (target - current) * 0.1
      device.logger:debug("room drifting: %.2f -> %.2f (target %.2f)",
                           current, new_value, target)
      room.properties.temperature:set(new_value)

      if new_value > 30 then
        device:alert(device.alerts.overheat,
                      ("room temperature %.1f°C exceeds safe limit"):format(new_value))
      else
        device:alert(device.alerts.overheat) -- clear it, if it was set
      end
    end
  end
end)

copas.loop()
