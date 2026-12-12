--- Conformance tier: scenarios that need a real broker's retained-message
-- behaviour, which `FakeBroker4` deliberately does not implement. Skips
-- gracefully when neither docker nor podman is available.

local copas = require "copas"
local mqtt = require "mqtt"
local mqtt_loop = require "mqtt.loop"
local bc = require "busted-copas"
local RealBroker = require "busted-luamqttt.real_broker"
local Device = require "homie5.device"


describe("conformance: real broker", function()


  local broker, uri, start_err


  before_each(function()
    local new_ok, result = pcall(RealBroker.new)
    if not new_ok then
      start_err = result
      return
    end
    local ok, info = pcall(result.start, result)
    if not ok then
      start_err = info
      return
    end
    broker = result
    uri = info.uri
  end)


  after_each(function()
    if broker then
      broker:stop()
    end
  end)


  local function skip_if_unavailable()
    if not broker then
      pending("real broker unavailable: " .. tostring(start_err))
      return true
    end
    return false
  end


  local function new_device(id, opts)
    opts = opts or {}
    opts.id = id
    opts.uri = uri
    opts.homie = opts.homie or "5.0"
    opts.name = opts.name or "Test Device"
    opts.nodes = opts.nodes or {}
    return Device.new(opts)
  end


  local function new_client(id)
    local client = mqtt.client{ id = id, uri = uri, clean = true }
    local connected = false
    client:on("connect", function() connected = true end)
    mqtt_loop.add(client)
    bc.wait(function() return connected end)
    return client
  end



  it("retains $description so a late subscriber still receives it", bc.timeout(10, function()
    if skip_if_unavailable() then return end

    local device = new_device("dev1")
    device:start()
    bc.wait(function() return device:get_state() == "ready" end)

    local observer = new_client("observer")
    local received, subscribed
    observer:on("subscribe", function() subscribed = true end)
    observer:on("message", function(packet) received = packet end)
    observer:subscribe{ topic = "homie/5/dev1/$description" }

    bc.wait(function() return subscribed end)
    bc.wait(function() return received ~= nil end)

    assert.is_true(received.retain)
    assert.matches('"homie":"5.0"', received.payload, 1, true)

    device:stop()
  end))



  it("restores a retained property's value from the broker across a reconnect", bc.timeout(15,
  function()
    if skip_if_unavailable() then return end

    local function nodes_def()
      return {
        sensor = {
          name = "Sensor",
          properties = {
            temp = { name = "Temperature", datatype = "integer", default = 0 },
          },
        },
      }
    end

    local device1 = new_device("dev1", { nodes = nodes_def() })
    device1:start()
    bc.wait(function() return device1:get_state() == "ready" end)

    assert.is_truthy(device1.nodes.sensor.properties.temp:set(42))
    copas.pause(0.3) -- give the retained publish a moment to actually hit the wire

    device1:stop()

    local device2 = new_device("dev1", { nodes = nodes_def(), broker_state = 2 })
    device2:start()
    bc.wait(function() return device2:get_state() == "ready" end, 10)

    assert.equals(42, device2.nodes.sensor.properties.temp:get())

    device2:stop()
  end))



  it("restores a child's retained property across a reconnect of the whole tree",
  bc.timeout(15, function()
    if skip_if_unavailable() then return end

    local function child_nodes_def()
      return {
        sensor = {
          name = "Sensor",
          properties = {
            temp = { name = "Temperature", datatype = "integer", default = 0 },
          },
        },
      }
    end

    local function new_tree(broker_state)
      return new_device("bridge", {
        broker_state = broker_state,
        children = {
          gas = {
            name = "Gas meter",
            homie = "5.0",
            nodes = child_nodes_def(),
            broker_state = broker_state,
          },
        },
      })
    end

    local tree1 = new_tree(false)
    tree1:start()
    bc.wait(function() return tree1:get_state() == "ready" end)
    bc.wait(function() return tree1.children.gas:get_state() == "ready" end)

    assert.is_truthy(tree1.children.gas.nodes.sensor.properties.temp:set(42))
    copas.pause(0.3) -- give the retained publish a moment to actually hit the wire

    tree1:stop()

    -- simulate the whole process restarting and reconnecting: fresh `Device`
    -- instances, same ids, `broker_state` so each one restores from retained
    -- state rather than its own hardcoded default
    local tree2 = new_tree(2)
    tree2:start()
    bc.wait(function() return tree2:get_state() == "ready" end, 10)
    bc.wait(function() return tree2.children.gas:get_state() == "ready" end, 10)

    -- the child, not just the root, must have run its own restore-from-broker
    -- sequence on reconnect of the shared connection
    assert.equals(42, tree2.children.gas.nodes.sensor.properties.temp:get())

    tree2:stop()
  end))

end)
