describe("homie5.node", function()


  local Node


  before_each(function()
    Node = require "homie5.node"
  end)



  describe("get_description()", function()

    it("returns the node's name and an empty properties table when it has none", function()
      local node = setmetatable({ name = "My Node", properties = {} }, Node)

      assert.same({ name = "My Node", properties = {} }, node:get_description())
    end)


    it("includes each property's own description, indexed by property id", function()
      local fake_property = {
        get_description = function() return { name = "fake", datatype = "string" } end,
      }
      local node = setmetatable({
        name = "My Node",
        properties = { temp = fake_property },
      }, Node)

      assert.same({
        name = "My Node",
        properties = { temp = { name = "fake", datatype = "string" } },
      }, node:get_description())
    end)


    it("omits '$profile' when no profile was declared", function()
      local node = setmetatable({ name = "My Node", properties = {} }, Node)

      assert.is_nil(node:get_description()["$profile"])
    end)


    it("includes '$profile' as-is when declared", function()
      local node = setmetatable({
        name = "My Node",
        properties = {},
        profile = { "homie-sensor-temperature/1/3" },
      }, Node)

      assert.same({ "homie-sensor-temperature/1/3" }, node:get_description()["$profile"])
    end)

  end)

end)
