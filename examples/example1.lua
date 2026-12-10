-- Example: a minimal thermostat device, with one settable property.
--
-- Connects to a local MQTT broker, publishes its Homie 5 description and
-- state, and lets a controller change its target temperature through
-- "homie/5/thermostat/room/target-temp/set".
--
-- Run a broker first, e.g.: docker run --rm -p 1883:1883 eclipse-mosquitto:2

local copas = require "copas"
local logging = require "logging"
local Device = require "homie5.device"

local device = Device.new {
  id = "thermostat",
  uri = "localhost:1883",
  homie = "5.0",
  name = "Example Thermostat",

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
            logging.defaultLogger():info("target temperature set to %.1f (remote: %s)",
                                          value, tostring(remote))
            return self:update(value)
          end,
        },
      },
    },
  },
}

-- publish log messages to the device's own $log topics too, falling back
-- to the previous default logger (console) while it's disconnected
logging.defaultLogger(require("homie5.logging").new { device = device })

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
      logging.defaultLogger():debug("room drifting: %.2f -> %.2f (target %.2f)",
                                     current, new_value, target)
      room.properties.temperature:set(new_value)
    end
  end
end)

copas.loop()
