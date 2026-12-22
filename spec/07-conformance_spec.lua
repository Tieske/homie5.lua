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
            temp = { name = "Temperature", datatype = "integer", default = 0, settable = true },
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
            temp = { name = "Temperature", datatype = "integer", default = 0, settable = true },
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



  it("re-announces every device in a tree (not just the root) after a live reconnect",
  bc.timeout(10, function()
    if skip_if_unavailable() then return end

    local tree = new_device("bridge", {
      children = {
        gas = { name = "Gas meter", homie = "5.0", nodes = {} },
      },
    })
    tree:start()
    bc.wait(function() return tree:get_state() == "ready" end)
    bc.wait(function() return tree.children.gas:get_state() == "ready" end)

    local root_ready_count, child_ready_count = 0, 0
    local observer = new_client("observer")
    observer:on("message", function(packet)
      if packet.payload == "ready" then
        if packet.topic == "homie/5/bridge/$state" then
          root_ready_count = root_ready_count + 1
        elseif packet.topic == "homie/5/gas/$state" then
          child_ready_count = child_ready_count + 1
        end
      end
    end)
    local subscribed_count = 0
    observer:on("subscribe", function() subscribed_count = subscribed_count + 1 end)
    observer:subscribe{ topic = "homie/5/bridge/$state" }
    observer:subscribe{ topic = "homie/5/gas/$state" }
    bc.wait(function() return subscribed_count == 2 end)

    -- $state is retained, so subscribing above already delivered one "ready"
    -- for each device -- wait for that before forcing the reconnect, so the
    -- counts below cleanly isolate what the reconnect itself re-announces.
    bc.wait(function() return root_ready_count == 1 and child_ready_count == 1 end)

    -- Force a live reconnect of the shared connection: luamqtt's own
    -- `reconnect` backoff defaults to 30s, far too slow for a test, so
    -- reset `last_connect_time` to make it retry on the very next
    -- `step()` instead of waiting out the backoff.
    tree.mqtt:close_connection("simulated test disconnect")
    tree.mqtt.last_connect_time = 0

    bc.wait(function() return root_ready_count == 2 and child_ready_count == 2 end, 8)

    tree:stop()
  end))

end)
