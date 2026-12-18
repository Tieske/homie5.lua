describe("homie5.validate", function()


  local validate
  local Property
  local Node


  before_each(function()
    validate = require "homie5.validate"
    Property = require "homie5.property"
    Node = require "homie5.node"
  end)



  describe("validate_segment()", function()

    it("accepts lowercase letters, digits and internal hyphens", function()
      assert.equals("my-node-1", (validate.validate_segment("my-node-1")))
    end)


    it("rejects uppercase letters", function()
      local v, err = validate.validate_segment("MyNode")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects a leading hyphen", function()
      local v, err = validate.validate_segment("-node")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects a trailing hyphen", function()
      local v, err = validate.validate_segment("node-")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects a non-string", function()
      local v, err = validate.validate_segment(5)
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("requires a leading '$' when validating an attribute", function()
      local v, err = validate.validate_segment("state", true)
      assert.is_nil(v)
      assert.is_string(err)

      assert.equals("$state", (validate.validate_segment("$state", true)))
    end)

  end)



  describe("validate_domain()", function()

    it("appends a trailing '/5'", function()
      assert.equals("homie/5", (validate.validate_domain("homie")))
    end)


    it("strips a trailing slash before appending", function()
      assert.equals("homie/5", (validate.validate_domain("homie/")))
    end)


    it("strips an already-present trailing '/5' before re-appending it", function()
      assert.equals("homie/5", (validate.validate_domain("homie/5")))
    end)


    it("rejects a domain with an invalid segment", function()
      local v, err = validate.validate_domain("Homie")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects a non-string", function()
      local v, err = validate.validate_domain(5)
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("validate_broadcast_topic()", function()

    local device


    before_each(function()
      device = { domain = "homie/5" }
    end)



    it("qualifies a relative topic against the device's domain", function()
      assert.equals("homie/5/$broadcast/alarm",
                     (validate.validate_broadcast_topic(device, "alarm")))
    end)


    it("qualifies a relative topic that starts with a slash", function()
      assert.equals("homie/5/$broadcast/alarm",
                     (validate.validate_broadcast_topic(device, "/alarm")))
    end)


    it("accepts an already fully-qualified topic matching the domain", function()
      local topic = "homie/5/$broadcast/alarm"
      assert.equals(topic, (validate.validate_broadcast_topic(device, topic)))
    end)


    it("rejects a fully-qualified topic from a different domain", function()
      local v, err = validate.validate_broadcast_topic(device, "other/5/$broadcast/alarm")
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("validate_profile_entry()", function()

    it("accepts a well-formed 'name/major/minor' entry", function()
      local name, major, minor = validate.validate_profile_entry("homie-sensor-temperature/1/3")
      assert.equals("homie-sensor-temperature", name)
      assert.equals("1", major)
      assert.equals("3", minor)
    end)


    it("rejects a non-string", function()
      local v, err = validate.validate_profile_entry(42)
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects an entry missing the major/minor parts", function()
      local v, err = validate.validate_profile_entry("homie-sensor-temperature")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects an entry with a non-numeric major/minor part", function()
      local v, err = validate.validate_profile_entry("homie-sensor-temperature/x/3")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects an entry whose name is not a valid Homie segment", function()
      local v, err = validate.validate_profile_entry("Homie-Sensor/1/3")
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("validate_profile()", function()

    it("accepts an array of well-formed entries", function()
      local v = validate.validate_profile {
        "homie-sensor-temperature/1/3",
        "power-switch/1/0",
      }
      assert.is_table(v)
    end)


    it("accepts an empty array", function()
      assert.is_table((validate.validate_profile({})))
    end)


    it("rejects a non-table", function()
      local v, err = validate.validate_profile("nope")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects an array with a bad entry", function()
      local v, err = validate.validate_profile { "homie-sensor-temperature/1/3", "bogus" }
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("validate_property()", function()

    it("defaults settable to false and retained to true", function()
      local prop = { name = "Temperature", datatype = "float" }

      local ok = validate.validate_property(prop)

      assert.is_false(ok.settable)
      assert.is_true(ok.retained)
    end)


    it("rejects a missing name", function()
      local v, err = validate.validate_property({ datatype = "float" })
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects an unknown datatype", function()
      local v, err = validate.validate_property({ name = "x", datatype = "not-a-type" })
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects a non-boolean settable", function()
      local v, err = validate.validate_property({
        name = "x", datatype = "float", settable = "yes",
      })
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("requires a format for an enum datatype", function()
      local v, err = validate.validate_property({ name = "x", datatype = "enum" })
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("validates the given default value against the datatype", function()
      local prop = setmetatable({
        name = "x", datatype = "integer", format = "0:10", default = 5,
      }, Property)

      local ok = validate.validate_property(prop)

      assert.equals(5, ok.default)
    end)


    it("rejects a default value that fails validation", function()
      local prop = setmetatable({
        name = "x", datatype = "integer", format = "0:10", default = 50,
      }, Property)

      local v, err = validate.validate_property(prop)

      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects an unknown key", function()
      local v, err = validate.validate_property({
        name = "x", datatype = "float", bogus = true,
      })
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("validate_properties()", function()

    local node, device


    before_each(function()
      node = { id = "sensor" }
      device = { base_topic = "homie/5/dev1/" }
    end)



    it("decorates each property with id, node, device, topic and the Property metatable", function()
      local props = { temp = { name = "Temperature", datatype = "float" } }

      local ok = validate.validate_properties(props, node, device)

      assert.equals("temp", ok.temp.id)
      assert.equals(node, ok.temp.node)
      assert.equals(device, ok.temp.device)
      assert.equals("homie/5/dev1/sensor/temp", ok.temp.topic)
      assert.equals(Property, getmetatable(ok.temp))
    end)


    it("rejects a bad property id", function()
      local props = { ["Bad Id"] = { name = "x", datatype = "float" } }

      local v, err = validate.validate_properties(props, node, device)

      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("validate_node()", function()

    it("rejects a missing name", function()
      local v, err = validate.validate_node({ properties = {} }, { base_topic = "x" })
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects a non-table properties field", function()
      local v, err = validate.validate_node({
        name = "x", properties = "nope",
      }, { base_topic = "x" })
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects an unknown key", function()
      local v, err = validate.validate_node({
        name = "x", properties = {}, bogus = true,
      }, { base_topic = "x" })
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("accepts a declared 'profile'", function()
      local v = validate.validate_node({
        name = "x", properties = {}, profile = { "homie-sensor-temperature/1/3" },
      }, { base_topic = "x" })
      assert.is_table(v)
    end)


    it("rejects a bad 'profile'", function()
      local v, err = validate.validate_node({
        name = "x", properties = {}, profile = { "bogus" },
      }, { base_topic = "x" })
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("validate_nodes()", function()

    local device


    before_each(function()
      device = { base_topic = "homie/5/dev1/" }
    end)



    it("decorates each node with id, device and the Node metatable", function()
      local nodes = { sensor = { name = "Sensor", properties = {} } }

      local ok = validate.validate_nodes(nodes, device)

      assert.equals("sensor", ok.sensor.id)
      assert.equals(device, ok.sensor.device)
      assert.equals(Node, getmetatable(ok.sensor))
    end)


    it("rejects a bad node id", function()
      local nodes = { ["Bad Id"] = { name = "x", properties = {} } }

      local v, err = validate.validate_nodes(nodes, device)

      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("validate_device()", function()

    local function new_device()
      return {
        homie = "5.0",
        name = "My Device",
        nodes = {},
        base_topic = "homie/5/my-device/",
      }
    end



    it("accepts a minimal valid device", function()
      local ok = validate.validate_device(new_device())
      assert.is_table(ok)
    end)


    it("rejects a homie version other than '5.0'", function()
      local device = new_device()
      device.homie = "4.0"

      local v, err = validate.validate_device(device)
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects a missing name", function()
      local device = new_device()
      device.name = nil

      local v, err = validate.validate_device(device)
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects a pre-set 'state' field", function()
      local device = new_device()
      device.state = "ready"

      local v, err = validate.validate_device(device)
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects a pre-set 'extensions' field", function()
      local device = new_device()
      device.extensions = { "org.example.ext" }

      local v, err = validate.validate_device(device)
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("accepts a declared 'profile'", function()
      local device = new_device()
      device.profile = { "homie-light-dimmable/1/0" }

      local v = validate.validate_device(device)
      assert.is_table(v)
    end)


    it("rejects a bad 'profile'", function()
      local device = new_device()
      device.profile = { "bogus" }

      local v, err = validate.validate_device(device)
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("decorates nested nodes and properties", function()
      local device = new_device()
      device.nodes = {
        sensor = {
          name = "Sensor",
          properties = {
            temp = { name = "Temperature", datatype = "float" },
          },
        },
      }

      local ok = validate.validate_device(device)

      assert.equals(Node, getmetatable(ok.nodes.sensor))
      assert.equals(Property, getmetatable(ok.nodes.sensor.properties.temp))
    end)

  end)

end)
