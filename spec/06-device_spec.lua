local copas = require "copas"
local mqtt = require "mqtt"
local mqtt_loop = require "mqtt.loop"
local bc = require "busted-copas"
local FakeBroker4 = require "busted-luamqttt.fake_broker4"
local cjson = require "cjson.safe"

local Device = require "homie5.device"


describe("homie5.device", function()


  local broker


  local function new_device(opts)
    opts.homie = opts.homie or "5.0"
    opts.name = opts.name or "Test Device"
    opts.nodes = opts.nodes or {}
    opts.uri = opts.uri or "fake-broker"
    opts.connector = opts.connector or broker:connector()
    return Device.new(opts)
  end


  -- A plain luamqtt client on the same fake broker, to observe/inject
  -- messages from "outside" the device under test.
  local function new_observer(id)
    local client = mqtt.client{
      id = id, uri = "fake-broker", clean = true, connector = broker:connector(),
    }
    local connected = false
    client:on("connect", function() connected = true end)
    mqtt_loop.add(client)
    bc.wait(function() return connected end)
    return client
  end


  local function table_contains(list, value)
    for _, v in ipairs(list) do
      if v == value then return true end
    end
    return false
  end


  local function find_broker_connection(client_id)
    for conn in pairs(broker.connections) do
      if conn.client_id == client_id then return conn end
    end
    return nil
  end


  -- A logger stub recording every `debug` format string passed to it, so a
  -- test can assert `_on_message`'s "unknown topic" fallback never fires for
  -- a topic that was actually handled (regression: mediator2 only counts a
  -- subscriber as having matched when it returns a non-nil 2nd value, which
  -- `_on_message` relies on, so every internal subscriber must provide one).
  local function new_recording_logger()
    local debug_fmts = {}
    return { debug = function(_, fmt) debug_fmts[#debug_fmts + 1] = fmt end }, debug_fmts
  end


  before_each(function()
    broker = FakeBroker4.new()
  end)


  after_each(function()
    broker:stop()
  end)



  describe("construction", function()

    it("rejects colon-call notation", function()
      assert.has_error(function() Device:new({ id = "dev1" }) end)
    end)


    it("rejects an invalid homie version", function()
      assert.has_error(function() new_device({ id = "dev1", homie = "4.0" }) end)
    end)


    it("rejects an invalid domain segment", function()
      assert.has_error(function() new_device({ id = "dev1", domain = "Not Valid" }) end)
    end)


    it("configures $state=lost as the MQTT last will", function()
      local device = new_device({ id = "dev1" })

      assert.equals("homie/5/dev1/$state", device.mqtt.opts.will.topic)
      assert.equals("lost", device.mqtt.opts.will.payload)
      assert.equals(2, device.mqtt.opts.will.qos)
      assert.is_true(device.mqtt.opts.will.retain)
    end)


    it("auto-creates a logger that publishes to its own $log topics", function()
      local device = new_device({ id = "dev1" })

      assert.is_not_nil(device.logger)
      assert.equals("function", type(device.logger.debug))
    end)


    it("accepts a logger passed in through the options table, unchanged", function()
      local custom_logger = { debug = function() end }
      local device = new_device({ id = "dev1", logger = custom_logger })

      assert.equals(custom_logger, device.logger)
    end)

  end)



  describe("lifecycle", function()

    it("reports no state before starting", function()
      local device = new_device({ id = "dev1" })

      assert.is_nil(device:get_state())
    end)


    it("reaches 'ready' after starting", bc.timeout(3, function()
      local device = new_device({ id = "dev1" })
      device:start()

      bc.wait(function() return device:get_state() == "ready" end)
    end))


    it("announces $state through init and ready in order", bc.timeout(3, function()
      local observer = new_observer("observer")
      local states, subscribed = {}, false

      observer:on("subscribe", function() subscribed = true end)
      observer:on("message", function(packet) states[#states + 1] = packet.payload end)
      observer:subscribe{ topic = "homie/5/dev1/$state" }
      bc.wait(function() return subscribed end)

      local device = new_device({ id = "dev1" })
      device:start()

      bc.wait(function() return device:get_state() == "ready" end)
      bc.wait(function() return #states >= 2 end)

      assert.same({ "init", "ready" }, states)
    end))


    it("announces $state=disconnected and transitions on stop()", bc.timeout(3, function()
      local device = new_device({ id = "dev1" })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      local observer = new_observer("observer")
      local received, subscribed = nil, false
      observer:on("subscribe", function() subscribed = true end)
      observer:on("message", function(packet) received = packet.payload end)
      observer:subscribe{ topic = "homie/5/dev1/$state" }
      bc.wait(function() return subscribed end)

      device:stop()

      bc.wait(function() return received ~= nil end)
      assert.equals("disconnected", received)
      assert.equals("disconnected", device:get_state())
    end))

  end)



  describe("$description", function()

    it("publishes homie, version, name and the declared nodes", bc.timeout(3, function()
      local observer = new_observer("observer")
      local received, subscribed = nil, false
      observer:on("subscribe", function() subscribed = true end)
      observer:on("message", function(packet) received = packet.payload end)
      observer:subscribe{ topic = "homie/5/dev1/$description" }
      bc.wait(function() return subscribed end)

      local device = new_device({
        id = "dev1",
        name = "My Device",
        nodes = {
          sensor = {
            name = "Sensor",
            properties = {
              temp = { name = "Temperature", datatype = "integer", default = 21 },
            },
          },
        },
      })
      device:start()

      bc.wait(function() return received ~= nil end)
      local description = cjson.decode(received)

      assert.equals("5.0", description.homie)
      assert.equals("My Device", description.name)
      assert.is_number(description.version)
      assert.is_table(description.nodes.sensor)
      assert.is_table(description.nodes.sensor.properties.temp)
      assert.same({}, description.children)
      -- always present: the auto-added `log` node (homie-log/1/0) carries a
      -- `$profile`, so the profile extension is always advertised.
      assert.same({ "nl.thijsschreijer.profiles:1.0" }, description.extensions)
      assert.is_nil(description.root)
      assert.is_nil(description.parent)
    end))

  end)



  describe("$profile", function()

    local function new_profiled_device(opts)
      opts.nodes = {
        sensor = {
          name = "Sensor",
          profile = { "homie-sensor-temperature/1/3" },
          properties = {
            temp = { name = "Temperature", datatype = "integer", default = 21 },
          },
        },
      }
      return new_device(opts)
    end


    it("lists the node's '$profile' and the auto-derived extension in $description",
       bc.timeout(3, function()
      local observer = new_observer("observer")
      local received, subscribed = nil, false
      observer:on("subscribe", function() subscribed = true end)
      observer:on("message", function(packet) received = packet.payload end)
      observer:subscribe{ topic = "homie/5/dev1/$description" }
      bc.wait(function() return subscribed end)

      new_profiled_device({ id = "dev1" }):start()

      bc.wait(function() return received ~= nil end)
      local description = cjson.decode(received)

      assert.same({ "homie-sensor-temperature/1/3" }, description.nodes.sensor["$profile"])
      assert.same({ "nl.thijsschreijer.profiles:1.0" }, description.extensions)
    end))


    it("publishes the nested '$profile/<name>/<major>' = minor topic",
       bc.timeout(3, function()
      local observer = new_observer("observer")
      local received, subscribed = nil, false
      observer:on("subscribe", function() subscribed = true end)
      observer:on("message", function(packet)
        received = packet.payload
      end)
      observer:subscribe{ topic = "homie/5/dev1/sensor/$profile/homie-sensor-temperature/1" }
      bc.wait(function() return subscribed end)

      new_profiled_device({ id = "dev1" }):start()

      bc.wait(function() return received ~= nil end)
      assert.equals("3", received)
    end))


    it("lists a device-level '$profile' and the auto-derived extension in $description",
       bc.timeout(3, function()
      local observer = new_observer("observer")
      local received, subscribed = nil, false
      observer:on("subscribe", function() subscribed = true end)
      observer:on("message", function(packet) received = packet.payload end)
      observer:subscribe{ topic = "homie/5/dev1/$description" }
      bc.wait(function() return subscribed end)

      new_device({ id = "dev1", profile = { "homie-light-dimmable/1/0" } }):start()

      bc.wait(function() return received ~= nil end)
      local description = cjson.decode(received)

      assert.same({ "homie-light-dimmable/1/0" }, description["$profile"])
      assert.same({ "nl.thijsschreijer.profiles:1.0" }, description.extensions)
    end))


    it("publishes the device-level nested '$profile/<name>/<major>' = minor topic",
       bc.timeout(3, function()
      local observer = new_observer("observer")
      local received, subscribed = nil, false
      observer:on("subscribe", function() subscribed = true end)
      observer:on("message", function(packet) received = packet.payload end)
      observer:subscribe{ topic = "homie/5/dev1/$profile/homie-light-dimmable/1" }
      bc.wait(function() return subscribed end)

      new_device({ id = "dev1", profile = { "homie-light-dimmable/1/0" } }):start()

      bc.wait(function() return received ~= nil end)
      assert.equals("0", received)
    end))

  end)



  describe("retained property publishing", function()

    it("publishes both the value and $target for a settable retained property",
       bc.timeout(3, function()
      local observer = new_observer("observer")
      local value_seen, target_seen, subscribed_count = nil, nil, 0

      observer:on("subscribe", function() subscribed_count = subscribed_count + 1 end)
      observer:on("message", function(packet)
        if packet.topic == "homie/5/dev1/sensor/temp" then
          value_seen = packet.payload
        elseif packet.topic == "homie/5/dev1/sensor/temp/$target" then
          target_seen = packet.payload
        end
      end)
      observer:subscribe{ topic = "homie/5/dev1/sensor/temp" }
      observer:subscribe{ topic = "homie/5/dev1/sensor/temp/$target" }
      bc.wait(function() return subscribed_count == 2 end)

      local device = new_device({
        id = "dev1",
        nodes = {
          sensor = {
            name = "Sensor",
            properties = {
              temp = {
                name = "Temperature", datatype = "integer", default = 21, settable = true,
              },
            },
          },
        },
      })
      device:start()

      bc.wait(function() return value_seen ~= nil and target_seen ~= nil end)
      assert.equals("21", value_seen)
      assert.equals("21", target_seen)
    end))


    it("publishes the value but never $target for a non-settable retained property " ..
       "(regression)", bc.timeout(3, function()
      local observer = new_observer("observer")
      local value_seen, target_seen, subscribed_count = nil, nil, 0

      observer:on("subscribe", function() subscribed_count = subscribed_count + 1 end)
      observer:on("message", function(packet)
        if packet.topic == "homie/5/dev1/sensor/temp" then
          value_seen = packet.payload
        elseif packet.topic == "homie/5/dev1/sensor/temp/$target" then
          target_seen = packet.payload
        end
      end)
      observer:subscribe{ topic = "homie/5/dev1/sensor/temp" }
      observer:subscribe{ topic = "homie/5/dev1/sensor/temp/$target" }
      bc.wait(function() return subscribed_count == 2 end)

      local device = new_device({
        id = "dev1",
        nodes = {
          sensor = {
            name = "Sensor",
            properties = {
              temp = { name = "Temperature", datatype = "integer", default = 21 },
            },
          },
        },
      })
      device:start()

      bc.wait(function() return value_seen ~= nil end)
      copas.pause(0.2) -- give an (unwanted) $target publish a chance to arrive

      assert.equals("21", value_seen)
      assert.is_nil(target_seen)
    end))


    it("publishes nothing for a retained property with no 'default' and no value yet",
       bc.timeout(3, function()
      local observer = new_observer("observer")
      local description_seen, value_seen, target_seen, subscribed_count = nil, nil, nil, 0

      observer:on("subscribe", function() subscribed_count = subscribed_count + 1 end)
      observer:on("message", function(packet)
        if packet.topic == "homie/5/dev1/$description" then
          description_seen = packet.payload
        elseif packet.topic == "homie/5/dev1/sensor/temp" then
          value_seen = packet.payload
        elseif packet.topic == "homie/5/dev1/sensor/temp/$target" then
          target_seen = packet.payload
        end
      end)
      observer:subscribe{ topic = "homie/5/dev1/$description" }
      observer:subscribe{ topic = "homie/5/dev1/sensor/temp" }
      observer:subscribe{ topic = "homie/5/dev1/sensor/temp/$target" }
      bc.wait(function() return subscribed_count == 3 end)

      local device = new_device({
        id = "dev1",
        nodes = {
          sensor = {
            name = "Sensor",
            properties = {
              temp = { name = "Temperature", datatype = "integer", settable = true },
            },
          },
        },
      })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)
      copas.pause(0.2) -- give any (unwanted) retained publish a chance to arrive

      assert.is_not_nil(description_seen) -- $description itself still goes out
      assert.is_nil(value_seen)
      assert.is_nil(target_seen)
      assert.is_nil(device.nodes.sensor.properties.temp:get())
    end))

  end)



  describe("settable properties", function()

    it("updates the value when set remotely through '/set'", bc.timeout(3, function()
      local device = new_device({
        id = "dev1",
        nodes = {
          sensor = {
            name = "Sensor",
            properties = {
              ["target-temp"] = {
                name = "Target temperature", datatype = "integer", settable = true, default = 20,
              },
            },
          },
        },
      })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      local observer = new_observer("observer")
      observer:publish{ topic = "homie/5/dev1/sensor/target-temp/set", payload = "25" }

      bc.wait(function() return device.nodes.sensor.properties["target-temp"]:get() == 25 end)
    end))


    it("does not log 'unknown topic' for a '/set' that was actually handled (regression)",
    bc.timeout(3, function()
      local logger, debug_fmts = new_recording_logger()
      local device = new_device({
        id = "dev1",
        logger = logger,
        nodes = {
          sensor = {
            name = "Sensor",
            properties = {
              ["target-temp"] = {
                name = "Target temperature", datatype = "integer", settable = true, default = 20,
              },
            },
          },
        },
      })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      local observer = new_observer("observer")
      observer:publish{ topic = "homie/5/dev1/sensor/target-temp/set", payload = "25" }
      bc.wait(function() return device.nodes.sensor.properties["target-temp"]:get() == 25 end)

      assert.is_false(table_contains(debug_fmts, "[homie] received unknown topic: %s"))
    end))


    it("survives a zero-length payload published to a '/set' topic", bc.timeout(3, function()
      local device = new_device({
        id = "dev1",
        nodes = {
          sensor = {
            name = "Sensor",
            properties = {
              ["target-temp"] = {
                name = "Target temperature", datatype = "integer", settable = true, default = 20,
              },
            },
          },
        },
      })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      local observer = new_observer("observer")
      observer:publish{ topic = "homie/5/dev1/sensor/target-temp/set", payload = "" }

      -- the bad message must not crash the device's message handling; a later,
      -- well-formed message on the same topic should still go through fine.
      copas.pause(0.2)
      observer:publish{ topic = "homie/5/dev1/sensor/target-temp/set", payload = "25" }
      bc.wait(function() return device.nodes.sensor.properties["target-temp"]:get() == 25 end)
    end))


    it("does not register a '/set' subscription for a non-settable property", function()
      local device = new_device({
        id = "dev1",
        nodes = {
          sensor = {
            name = "Sensor",
            properties = {
              temp = { name = "Temperature", datatype = "integer", settable = false },
            },
          },
        },
      })

      assert.is_false(table_contains(device._settable_topics, "homie/5/dev1/sensor/temp/set"))
    end)


    it("does not register a '$target' restore subscription for a non-settable property",
    function()
      local device = new_device({
        id = "dev1",
        nodes = {
          sensor = {
            name = "Sensor",
            properties = {
              temp = { name = "Temperature", datatype = "integer", settable = false },
            },
          },
        },
      })

      assert.is_false(
        table_contains(device._restore_topics, "homie/5/dev1/sensor/temp/$target"))
    end)

  end)



  describe("broadcast", function()

    it("subscribes at the broker and invokes the handler on a matching message", bc.timeout(3,
    function()
      local seen_device, seen_msg
      local device = new_device({
        id = "dev1",
        broadcast = {
          alarm = function(device, msg)
            seen_device = device
            seen_msg = msg
          end,
        },
      })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      local observer = new_observer("observer")
      observer:publish{ topic = "homie/5/$broadcast/alarm", payload = "fire" }

      bc.wait(function() return seen_msg ~= nil end)
      assert.equals(device, seen_device)
      assert.equals("fire", seen_msg.payload)
    end))


    it("does not log 'unknown topic' for a broadcast that was actually handled (regression)",
    bc.timeout(3, function()
      local logger, debug_fmts = new_recording_logger()
      local seen_msg
      local device = new_device({
        id = "dev1",
        logger = logger,
        broadcast = {
          alarm = function(_, msg) seen_msg = msg end,
        },
      })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      local observer = new_observer("observer")
      observer:publish{ topic = "homie/5/$broadcast/alarm", payload = "fire" }
      bc.wait(function() return seen_msg ~= nil end)

      assert.is_false(table_contains(debug_fmts, "[homie] received unknown topic: %s"))
    end))

  end)



  describe("alert()", function()

    it("publishes a retained message with the given id and message", bc.timeout(3, function()
      local observer = new_observer("observer")
      local received, subscribed = nil, false
      observer:on("subscribe", function() subscribed = true end)
      observer:on("message", function(packet) received = packet end)
      observer:subscribe{ topic = "homie/5/dev1/$alert/battery-low" }
      bc.wait(function() return subscribed end)

      local device = new_device({ id = "dev1" })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      device:alert("battery-low", "battery at 5%")

      bc.wait(function() return received ~= nil end)
      assert.equals("battery at 5%", received.payload)
      assert.is_true(received.retain)
    end))


    it("clears the alert with an empty payload when no message is given", bc.timeout(3, function()
      local observer = new_observer("observer")
      local received, got_message, subscribed = nil, false, false
      observer:on("subscribe", function() subscribed = true end)
      observer:on("message", function(packet)
        got_message = true
        received = packet.payload
      end)
      observer:subscribe{ topic = "homie/5/dev1/$alert/battery-low" }
      bc.wait(function() return subscribed end)

      local device = new_device({ id = "dev1" })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      device:alert("battery-low")

      bc.wait(function() return got_message end)
      -- a zero-length MQTT payload decodes as `nil`, not "", at the wire level
      assert.is_true(received == nil or received == "")
    end))


    it("rejects an empty string message (pass nil to clear instead)", function()
      local device = new_device({ id = "dev1" })

      assert.has_error(function() device:alert("battery-low", "") end)
    end)


    it("accepts any id when 'alerts' was not declared", function()
      local device = new_device({ id = "dev1" })

      assert.has_no.errors(function() device:alert("whatever-id", "msg") end)
    end)


    it("rejects an id outside the declared 'alerts' list", function()
      local device = new_device({ id = "dev1", alerts = { "battery-low" } })

      assert.has_error(function() device:alert("wifi-lost", "msg") end)
    end)


    it("accepts a declared id", function()
      local device = new_device({ id = "dev1", alerts = { "battery-low" } })

      assert.has_no.errors(function() device:alert("battery-low", "msg") end)
    end)


    it("rejects a duplicate id in the declared 'alerts' list", function()
      assert.has_error(function()
        new_device({ id = "dev1", alerts = { "battery-low", "battery-low" } })
      end)
    end)


    it("exposes the declared ids as an enum-style table, instead of magic strings", function()
      local device = new_device({ id = "dev1", alerts = { "battery-low", "wifi-lost" } })

      assert.equals("battery-low", device.alerts["battery-low"])
      assert.has_error(function() return device.alerts["unknown-id"] end)
    end)


    it("leaves 'alerts' nil when not declared", function()
      local device = new_device({ id = "dev1" })

      assert.is_nil(device.alerts)
    end)


    describe("get_alert()", function()

      it("returns nil before anything was ever set", function()
        local device = new_device({ id = "dev1" })

        assert.is_nil(device:get_alert("battery-low"))
      end)


      it("returns the last message set", function()
        local device = new_device({ id = "dev1" })
        device:alert("battery-low", "battery at 5%")

        assert.equals("battery at 5%", device:get_alert("battery-low"))
      end)


      it("returns nil again once cleared", function()
        local device = new_device({ id = "dev1" })
        device:alert("battery-low", "battery at 5%")
        device:alert("battery-low")

        assert.is_nil(device:get_alert("battery-low"))
      end)


      it("rejects an id outside the declared 'alerts' list", function()
        local device = new_device({ id = "dev1", alerts = { "battery-low" } })

        assert.has_error(function() device:get_alert("wifi-lost") end)
      end)

    end)


    describe("clearing declared alerts on start", function()

      it("clears every declared alert's retained topic", bc.timeout(3, function()
        local observer = new_observer("observer")
        -- a zero-length MQTT payload decodes as `nil`, not "", at the wire
        -- level, so track receipt separately rather than keying off the payload.
        local got_message, payload = {}, {}
        observer:on("message", function(packet)
          got_message[packet.topic] = true
          payload[packet.topic] = packet.payload
        end)
        local subscribed = false
        observer:on("subscribe", function() subscribed = true end)
        observer:subscribe{ topic = "homie/5/dev1/$alert/+" }
        bc.wait(function() return subscribed end)

        local device = new_device({ id = "dev1", alerts = { "battery-low", "wifi-lost" } })
        device:start()
        bc.wait(function() return device:get_state() == "ready" end)

        bc.wait(function()
          return got_message["homie/5/dev1/$alert/battery-low"]
             and got_message["homie/5/dev1/$alert/wifi-lost"]
        end)
        assert.is_true(payload["homie/5/dev1/$alert/battery-low"] == nil
                        or payload["homie/5/dev1/$alert/battery-low"] == "")
        assert.is_true(payload["homie/5/dev1/$alert/wifi-lost"] == nil
                        or payload["homie/5/dev1/$alert/wifi-lost"] == "")
      end))


      it("does not publish anything when no 'alerts' were declared", bc.timeout(3, function()
        local device = new_device({ id = "dev1" })
        local publishes = {}
        local original_publish = device.mqtt.publish
        device.mqtt.publish = function(self, opts)
          publishes[#publishes + 1] = opts.topic
          return original_publish(self, opts)
        end

        device:start()
        bc.wait(function() return device:get_state() == "ready" end)

        for _, topic in ipairs(publishes) do
          assert.does_not_match("%$alert/", topic)
        end
      end))

    end)

  end)



  describe("log()", function()

    it("publishes a non-retained message on $log/[level]", bc.timeout(3, function()
      local observer = new_observer("observer")
      local received, subscribed = nil, false
      observer:on("subscribe", function() subscribed = true end)
      observer:on("message", function(packet) received = packet end)
      observer:subscribe{ topic = "homie/5/dev1/$log/warn" }
      bc.wait(function() return subscribed end)

      local device = new_device({ id = "dev1" })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      device:log("warn", "running low on memory")

      bc.wait(function() return received ~= nil end)
      assert.equals("running low on memory", received.payload)
      assert.is_false(received.retain)
    end))


    it("rejects an invalid log level", function()
      local device = new_device({ id = "dev1" })

      assert.has_error(function() device:log("bogus", "oops") end)
    end)

  end)



  describe("restoring state from the broker", function()

    it("applies the declared default when there is nothing to restore", bc.timeout(3, function()
      local device = new_device({
        id = "dev1",
        nodes = {
          sensor = {
            name = "Sensor",
            properties = {
              temp = { name = "Temperature", datatype = "integer", default = 21 },
            },
          },
        },
      })
      device:start()

      bc.wait(function() return device:get_state() == "ready" end)
      assert.equals(21, device.nodes.sensor.properties.temp:get())
    end))


    it("restores a settable property's value from the broker's $target topic", bc.timeout(3,
    function()
      local device = new_device({
        id = "dev1",
        broker_state = 1,
        nodes = {
          sensor = {
            name = "Sensor",
            properties = {
              temp = { name = "Temperature", datatype = "integer", default = 0, settable = true },
            },
          },
        },
      })
      device:start()

      local restore_topic = "homie/5/dev1/sensor/temp/$target"
      bc.wait(function()
        local conn = find_broker_connection("dev1")
        return conn ~= nil and table_contains(conn.subscriptions, restore_topic)
      end)

      local observer = new_observer("observer")
      observer:publish{ topic = restore_topic, payload = "42" }

      bc.wait(function() return device:get_state() == "ready" end, 3)
      assert.equals(42, device.nodes.sensor.properties.temp:get())
    end))


    it("does not log 'unknown topic' for a '$target' that was actually handled (regression)",
    bc.timeout(3, function()
      local logger, debug_fmts = new_recording_logger()
      local device = new_device({
        id = "dev1",
        logger = logger,
        broker_state = 1,
        nodes = {
          sensor = {
            name = "Sensor",
            properties = {
              temp = { name = "Temperature", datatype = "integer", default = 0, settable = true },
            },
          },
        },
      })
      device:start()

      local restore_topic = "homie/5/dev1/sensor/temp/$target"
      bc.wait(function()
        local conn = find_broker_connection("dev1")
        return conn ~= nil and table_contains(conn.subscriptions, restore_topic)
      end)

      local observer = new_observer("observer")
      observer:publish{ topic = restore_topic, payload = "42" }
      bc.wait(function() return device.nodes.sensor.properties.temp:get() == 42 end)

      assert.is_false(table_contains(debug_fmts, "[homie] received unknown topic: %s"))
    end))


    it("never restores a non-settable property from $target, even with broker_state set " ..
       "(regression)", bc.timeout(3, function()
      local device = new_device({
        id = "dev1",
        broker_state = 1,
        nodes = {
          sensor = {
            name = "Sensor",
            properties = {
              temp = { name = "Temperature", datatype = "integer", default = 0 },
            },
          },
        },
      })
      device:start()

      -- give the (non-existent) restore window a moment, then confirm it
      -- never subscribed to $target for this non-settable property at all
      copas.pause(0.3)
      local conn = find_broker_connection("dev1")
      assert.is_false(
        table_contains(conn.subscriptions, "homie/5/dev1/sensor/temp/$target"))

      bc.wait(function() return device:get_state() == "ready" end, 3)
      assert.equals(0, device.nodes.sensor.properties.temp:get())
    end))

  end)



  describe("device hierarchy", function()

    local function child_opts(opts)
      opts = opts or {}
      opts.homie = opts.homie or "5.0"
      opts.name = opts.name or "Test Child"
      opts.nodes = opts.nodes or {}
      return opts
    end


    it("declared children come online together with the parent, sharing its connection",
       bc.timeout(3, function()
      local device = new_device({
        id = "bridge",
        children = { gas = child_opts({ name = "Gas meter" }) },
      })
      device:start()

      bc.wait(function() return device:get_state() == "ready" end)
      bc.wait(function() return device.children.gas:get_state() == "ready" end)

      -- one shared connection: no separate broker connection for the child
      assert.is_not_nil(find_broker_connection("bridge"))
      assert.is_nil(find_broker_connection("gas"))
    end))


    it("add_child() before start() just registers, no broker activity", function()
      local device = new_device({ id = "bridge" })
      local child = device:add_child("gas", child_opts())

      assert.equals("gas", child.id)
      assert.is_nil(child:get_state())
      assert.equals(child, device.children.gas)
    end)


    it("add_child()/remove_child() error once ready, outside a reconfigure() bracket",
       bc.timeout(3, function()
      local device = new_device({ id = "bridge" })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      assert.has_error(function() device:add_child("gas", child_opts()) end)
    end))


    it("reconfigure()/commit() brings a newly added child online and lists it",
       bc.timeout(3, function()
      local parent_desc, child_state, subscribed_count = nil, nil, 0
      local observer = new_observer("observer")
      observer:on("subscribe", function() subscribed_count = subscribed_count + 1 end)
      observer:on("message", function(packet)
        if packet.topic == "homie/5/bridge/$description" then
          parent_desc = packet.payload
        elseif packet.topic == "homie/5/gas/$state" then
          child_state = packet.payload
        end
      end)
      observer:subscribe{ topic = "homie/5/bridge/$description" }
      observer:subscribe{ topic = "homie/5/gas/$state" }
      bc.wait(function() return subscribed_count == 2 end)

      local device = new_device({ id = "bridge" })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      device:reconfigure()
      local child = device:add_child("gas", child_opts({ name = "Gas meter" }))
      local ok = device:commit()

      assert.is_true(ok)
      assert.equals("ready", child:get_state())

      bc.wait(function() return child_state == "ready" end)
      bc.wait(function()
        return parent_desc ~= nil and table_contains(cjson.decode(parent_desc).children, "gas")
      end)
    end))


    it("reconfigure()/commit() clears a removed child's topics and delists it",
       bc.timeout(3, function()
      local device = new_device({ id = "bridge" })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      device:reconfigure()
      device:add_child("gas", child_opts())
      assert.is_true(device:commit())
      bc.wait(function() return device.children.gas:get_state() == "ready" end)

      local got_state, state_payload, parent_desc, subscribed_count = false, nil, nil, 0
      local observer = new_observer("observer")
      observer:on("subscribe", function() subscribed_count = subscribed_count + 1 end)
      observer:on("message", function(packet)
        if packet.topic == "homie/5/gas/$state" then
          got_state = true
          state_payload = packet.payload
        elseif packet.topic == "homie/5/bridge/$description" then
          parent_desc = packet.payload
        end
      end)
      observer:subscribe{ topic = "homie/5/gas/$state" }
      observer:subscribe{ topic = "homie/5/bridge/$description" }
      bc.wait(function() return subscribed_count == 2 end)

      device:reconfigure()
      device:remove_child("gas")
      assert.is_true(device:commit())

      bc.wait(function() return got_state end)
      assert.is_true(state_payload == nil or state_payload == "")

      bc.wait(function()
        return parent_desc ~= nil and not table_contains(cjson.decode(parent_desc).children, "gas")
      end)
    end))


    it("reconfigure()/commit() clears a removed child's '$profile' sub-topics too",
       bc.timeout(3, function()
      local device = new_device({ id = "bridge" })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      device:reconfigure()
      device:add_child("gas", child_opts({
        nodes = {
          sensor = {
            name = "Sensor",
            profile = { "homie-sensor-volume/1/0" },
            properties = {
              value = { name = "Volume", datatype = "float" },
            },
          },
        },
      }))
      assert.is_true(device:commit())
      bc.wait(function() return device.children.gas:get_state() == "ready" end)

      local profile_cleared, subscribed = false, false
      local observer = new_observer("observer")
      observer:on("subscribe", function() subscribed = true end)
      observer:on("message", function(packet)
        if packet.payload == nil or packet.payload == "" then
          profile_cleared = true
        end
      end)
      observer:subscribe{ topic = "homie/5/gas/sensor/$profile/homie-sensor-volume/1" }
      bc.wait(function() return subscribed end)

      device:reconfigure()
      device:remove_child("gas")
      assert.is_true(device:commit())

      bc.wait(function() return profile_cleared end)
    end))


    it("reconfigure()/commit() clears a removed child's device-level '$profile' sub-topics too",
       bc.timeout(3, function()
      local device = new_device({ id = "bridge" })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      device:reconfigure()
      device:add_child("gas", child_opts({ profile = { "homie-sensor/1/0" } }))
      assert.is_true(device:commit())
      bc.wait(function() return device.children.gas:get_state() == "ready" end)

      local profile_cleared, subscribed = false, false
      local observer = new_observer("observer")
      observer:on("subscribe", function() subscribed = true end)
      observer:on("message", function(packet)
        if packet.payload == nil or packet.payload == "" then
          profile_cleared = true
        end
      end)
      observer:subscribe{ topic = "homie/5/gas/$profile/homie-sensor/1" }
      bc.wait(function() return subscribed end)

      device:reconfigure()
      device:remove_child("gas")
      assert.is_true(device:commit())

      bc.wait(function() return profile_cleared end)
    end))


    it("commit() keeps a removal queued for retry when clearing its topics fails",
       bc.timeout(3, function()
      local device = new_device({ id = "bridge" })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      device:reconfigure()
      device:add_child("gas", child_opts())
      assert.is_true(device:commit())
      bc.wait(function() return device.children.gas:get_state() == "ready" end)

      local child = device.children.gas
      device:reconfigure()
      device:remove_child("gas")

      local original_publish = device.mqtt.publish
      device.mqtt.publish = function(self, opts)
        if opts.topic == "homie/5/gas/$state" and opts.payload == "" then
          return false, "simulated publish failure"
        end
        return original_publish(self, opts)
      end

      local ok, err = device:commit()
      device.mqtt.publish = original_publish

      assert.is_nil(ok)
      assert.matches("simulated publish failure", err)
      -- still queued for retry, not silently dropped
      assert.equals(child, device._pending_removal.gas)

      -- a later reconfigure()/commit() (with the broker reachable again)
      -- retries clearing it
      device:reconfigure()
      assert.is_true(device:commit())
      assert.is_nil(device._pending_removal.gas)
    end))


    it("reconfigure() surfaces a failed $state announcement instead of swallowing it",
       bc.timeout(3, function()
      local device = new_device({ id = "bridge" })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      local original_publish = device.mqtt.publish
      device.mqtt.publish = function(self, opts)
        if opts.topic == "homie/5/bridge/$state" and opts.payload == "init" then
          return false, "simulated publish failure"
        end
        return original_publish(self, opts)
      end

      local ok, err = device:reconfigure()
      device.mqtt.publish = original_publish

      assert.is_nil(ok)
      assert.matches("simulated publish failure", err)
      -- the FSM already moved into the reconfiguration window either way --
      -- only the broker never acknowledged being told about it
      assert.equals("init", device:get_state())

      -- a plain retry, broker reachable again, still works normally
      assert.is_true(device:commit())
    end))


    it("commit() surfaces a failed final ready announcement instead of swallowing it",
       bc.timeout(3, function()
      local device = new_device({ id = "bridge" })
      device:start()
      bc.wait(function() return device:get_state() == "ready" end)

      device:reconfigure()
      local child = device:add_child("gas", child_opts())

      local original_publish = device.mqtt.publish
      device.mqtt.publish = function(self, opts)
        if opts.topic == "homie/5/bridge/$state" and opts.payload == "ready" then
          return false, "simulated publish failure"
        end
        return original_publish(self, opts)
      end

      local ok, err = device:commit()
      device.mqtt.publish = original_publish

      assert.is_nil(ok)
      assert.matches("simulated publish failure", err)
      -- the FSM already moved to "ready" structurally -- only the final
      -- announce wasn't acknowledged; the child still came online regardless
      assert.equals("ready", device:get_state())
      assert.equals("ready", child:get_state())

      -- a reconfigure()/commit() retry, broker reachable again, still works
      device:reconfigure()
      assert.is_true(device:commit())
    end))


    it("remove_child() errors if the target still has children of its own", function()
      local device = new_device({ id = "bridge" })
      local mid = device:add_child("mid", child_opts())
      mid:add_child("leaf", child_opts())

      assert.has_error(function() device:remove_child("mid") end)
    end)


    it("computes root/parent ids correctly across nesting depth", function()
      local device = new_device({ id = "root" })
      local mid = device:add_child("mid", child_opts())
      local leaf = mid:add_child("leaf", child_opts())

      local root_desc = device:get_description()
      assert.is_nil(root_desc.root)
      assert.is_nil(root_desc.parent)

      local mid_desc = mid:get_description()
      assert.equals("root", mid_desc.root)
      assert.equals("root", mid_desc.parent)

      local leaf_desc = leaf:get_description()
      assert.equals("root", leaf_desc.root)
      assert.equals("mid", leaf_desc.parent)
    end)


    it("rejects a duplicate device id anywhere in the tree, not just among direct siblings",
       function()
      local device = new_device({ id = "bridge" })
      local mid = device:add_child("mid", child_opts())

      assert.has_error(function() mid:add_child("bridge", child_opts()) end)
    end)


    it("start()/stop() must be called on the root device", function()
      local device = new_device({ id = "bridge" })
      local child = device:add_child("gas", child_opts())

      assert.has_error(function() child:start() end)
      assert.has_error(function() child:stop() end)
    end)

  end)

end)
