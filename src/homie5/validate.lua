--- Structural validation of a device declaration table.
-- Validates and decorates the nested `device.nodes[...].properties[...]` table
-- the caller passes to `Device.new`, turning plain tables into `Property`/
-- `Node` instances in place. See `homie5.device`.

local pl_utils = require "pl.utils"
local datatypes = require "homie5.datatypes"
local Property = require "homie5.property"
local Node = require "homie5.node"

local _M = {}

--- Validates a Homie topic segment.
-- @tparam string segment the segment to validate
-- @tparam[opt] boolean attrib if truthy, validate it as an attribute, starting with a `$`
-- @treturn[1] string the (unchanged) segment
-- @treturn[2] nil
-- @treturn[2] string error message
function _M.validate_segment(segment, attrib)
  if type(segment) ~= "string" then
    return nil, "expected segment to be a string"
  end
  local t = segment
  if attrib then
    if t:sub(1, 1) ~= "$" then
      return nil, "attributes must start with a '$'"
    end
    t = t:sub(2, -1)
  end
  if t:match("^[a-z0-9]+[a-z0-9%-]*$") and t:sub(-1, -1) ~= "-" then
    return segment
  end
  return nil, ("invalid Homie topic segment; '%s', only: a-z, 0-9 and '-' " ..
               "(not start nor end with '-')"):format(segment)
end



--- Validates a Homie domain, normalizing it to include the trailing "/5".
-- Any trailing '/' is removed (leading ones are not).
-- @tparam string domain the domain to validate
-- @treturn[1] string the normalized domain
-- @treturn[2] nil
-- @treturn[2] string error message
function _M.validate_domain(domain)
  if type(domain) ~= "string" then
    return nil, "expected domain to be a string"
  end
  local d = domain
  d = d:gsub("/$", "") -- remove trailing '/'
  d = d:gsub("/5$", "") -- remove trailing '/5'
  local s = pl_utils.split(d, "/")
  for _, segment in ipairs(s) do
    if segment ~= "" then
      local ok, err = _M.validate_segment(segment)
      if not ok then
        return nil, err
      end
    end
  end
  return table.concat(s, "/") .. "/5"
end



--- Validates a broadcast topic, fully qualifying it against the device's domain.
-- @tparam table device the device object (needs `device.domain`)
-- @tparam string topic the broadcast topic, relative or fully qualified
-- @treturn[1] string the fully qualified topic
-- @treturn[2] nil
-- @treturn[2] string error message
function _M.validate_broadcast_topic(device, topic)
  if topic:find("/$broadcast/", 1, true) then
    -- is fully qualified, so must match domain
    local start = device.domain .. "/$broadcast/"
    if topic:sub(1, #start) ~= start then
      return nil, ("broadcast topic '%s' doesn't match device domain '%s/$broadcast/'"):
                    format(topic, device.domain)
    end
    return topic
  end

  -- relative, so prefix with domain
  if topic:sub(1, 1) == "/" then
    return device.domain .. "/$broadcast" .. topic
  end
  return device.domain .. "/$broadcast/" .. topic
end



--- Validates a single `$profile` entry string, as defined by
-- `homie5-device-profiles` (not part of the Homie 5 core spec): a packed
-- `name/major/minor` string, e.g. `"homie-sensor-temperature/1/3"`. Only the
-- wire-format shape is checked here -- whether `name` is an actually-defined
-- capability/device profile is `homie5-device-profiles`' own concern, not
-- this library's.
-- @tparam string entry the profile entry to validate
-- @treturn[1] string name
-- @treturn[1] string major
-- @treturn[1] string minor
-- @treturn[2] nil
-- @treturn[2] string error message
function _M.validate_profile_entry(entry)
  if type(entry) ~= "string" then
    return nil, "expected profile entry to be a string"
  end
  local name, major, minor = entry:match("^(.-)/(%d+)/(%d+)$")
  if not name then
    return nil, ("invalid profile entry '%s', expected 'name/major/minor'"):format(entry)
  end
  local ok, err = _M.validate_segment(name)
  if not ok then
    return nil, ("invalid profile entry '%s': %s"):format(entry, err)
  end
  return name, major, minor
end



--- Validates a `profile` array (the `homie5-device-profiles` `$profile`
-- extension -- see `validate_profile_entry`).
-- @tparam table profile array of `name/major/minor` strings
-- @treturn[1] table the (unchanged) profile array
-- @treturn[2] nil
-- @treturn[2] string error message
function _M.validate_profile(profile)
  if type(profile) ~= "table" then
    return nil, "expected `profile` to be a table/array of strings"
  end
  for i, entry in ipairs(profile) do
    local ok, err = _M.validate_profile_entry(entry)
    if not ok then
      return nil, ("bad profile entry #%d: %s"):format(i, err)
    end
  end
  return profile
end



--- Validates a single property declaration table.
-- @tparam table prop the property table to verify (already given id/node/device/topic,
-- and a `Property` metatable)
-- @treturn[1] table the (decorated) property table
-- @treturn[2] nil
-- @treturn[2] string error message
function _M.validate_property(prop)
  if type(prop) ~= "table" then
    return nil, "expected 'property' to be a table"
  end

  if type(prop.name) ~= "string" or #prop.name < 1 then
    return nil, "expected `property.name` to be a string of at least 1 character"
  end

  if type(prop.datatype) ~= "string" or not datatypes.datatypes[prop.datatype] then
    return nil, "expected `property.datatype` to be a string and a valid datatype"
  end

  if prop.settable ~= nil then
    if type(prop.settable) ~= "boolean" then
      return nil, "expected `property.settable` to be a boolean if given"
    end
  else
    prop.settable = false
  end

  if prop.retained ~= nil then
    if type(prop.retained) ~= "boolean" then
      return nil, "expected `property.retained` to be a boolean if given"
    end
  else
    prop.retained = true
  end

  if prop.unit ~= nil then
    if type(prop.unit) ~= "string" or #prop.unit < 1 then
      return nil, "expected `property.unit` to be a string of at least 1 character if given"
    end
  end

  if prop.format ~= nil or prop.datatype == "color" or prop.datatype == "enum" then
    local ok, err = datatypes.validate_format(prop.datatype, prop.format)
    if not ok then
      return nil, err
    end
  end

  if prop.default ~= nil then
    local val, err = prop:validate(prop.default)
    if err then
      return nil, "bad default value: " .. err
    end
    prop.default = val
  end

  for key in pairs(prop) do
    if not ({
        name = true,
        datatype = true,
        settable = true,
        retained = true,
        format = true,
        unit = true,
        id = true,
        node = true,
        device = true,
        topic = true,
        super = true,
        default = true,
        unpack = true,
        validate = true,
        execute = true,
        values_same = true,
        pack = true,
      })[key] then
      return nil, "property contains unknown key '" .. tostring(key) .. "'"
    end
  end

  return prop
end



--- Validates a `properties` table, decorating each entry into a `Property` instance.
-- @tparam table props hash-table, property declaration table indexed by property-id
-- @tparam table node the owning node (already has id/device set)
-- @tparam table device the owning device
-- @treturn[1] table the (decorated) properties table
-- @treturn[2] nil
-- @treturn[2] string error message
function _M.validate_properties(props, node, device)
  if type(props) ~= "table" then
    return nil, "expected 'properties' to be a table"
  end

  for propid, prop in pairs(props) do
    local ok, err = _M.validate_segment(propid)
    if not ok then
      return nil, "bad property-id: " .. err
    end

    if type(prop) ~= "table" then
      return nil, "expected 'property' to be a table"
    end

    -- add the id, node and device, create topic, and make an object of type Property
    prop.id = propid
    prop.node = assert(node, "node parameter is missing")
    prop.device = assert(device, "device parameter is missing")
    prop.topic = device.base_topic .. node.id .. "/" .. propid
    setmetatable(prop, Property)
    prop.super = Property

    ok, err = _M.validate_property(prop)
    if not ok then
      return nil, "bad property '" .. propid .. "': " .. err
    end
  end

  return props
end



--- Validates a single node declaration table.
-- @tparam table node the node table to verify (already has id/device set, and a `Node` metatable)
-- @tparam table device the owning device
-- @treturn[1] table the (decorated) node table
-- @treturn[2] nil
-- @treturn[2] string error message
function _M.validate_node(node, device)
  if type(node) ~= "table" then
    return nil, "expected 'node' to be a table"
  end

  if type(node.name) ~= "string" or #node.name < 1 then
    return nil, "expected `node.name` to be a string of at least 1 character"
  end

  if type(node.properties) ~= "table" then
    return nil, "expected `node.properties` to be a table"
  end

  local ok, err = _M.validate_properties(node.properties, node, device)
  if not ok then
    return nil, err
  end

  if node.profile ~= nil then
    ok, err = _M.validate_profile(node.profile)
    if not ok then
      return nil, err
    end
  end

  for key in pairs(node) do
    if not ({
        name = true,
        properties = true,
        id = true,
        device = true,
        super = true,
        profile = true,
      })[key] then
      return nil, "node contains unknown key '" .. tostring(key) .. "'"
    end
  end

  return node
end



--- Validates a `nodes` table, decorating each entry into a `Node` instance.
-- @tparam table nodes hash-table, node declaration table indexed by node-id
-- @tparam table device the owning device
-- @treturn[1] table the (decorated) nodes table
-- @treturn[2] nil
-- @treturn[2] string error message
function _M.validate_nodes(nodes, device)
  if type(nodes) ~= "table" then
    return nil, "expected 'nodes' to be a table"
  end

  for nodeid, node in pairs(nodes) do
    local ok, err = _M.validate_segment(nodeid)
    if not ok then
      return nil, "bad nodeid: " .. err
    end

    if type(node) ~= "table" then
      return nil, "expected 'node' to be a table"
    end

    -- add the id and device, make an object of type Node
    node.id = nodeid
    node.device = assert(device, "device parameter is missing")
    setmetatable(node, Node)
    node.super = Node

    ok, err = _M.validate_node(node, device)
    if not ok then
      return nil, "bad node '" .. nodeid .. "': " .. err
    end
  end

  return nodes
end



--- Validates a device declaration table.
-- @tparam table device the device table to verify
-- @treturn[1] table the (decorated) device table
-- @treturn[2] nil
-- @treturn[2] string error message
function _M.validate_device(device)
  if type(device) ~= "table" then
    return nil, "expected 'device' to be a table"
  end

  if device.homie ~= "5.0" then
    return nil, "expected `device.homie` to be a string '5.0'"
  end

  if type(device.name) ~= "string" or #device.name < 1 then
    return nil, "expected `device.name` to be a string of at least 1 character"
  end

  if device.state ~= nil then
    return nil, "expected `device.state` to be 'nil', since it is managed by the homie library"
  end

  if device.extensions ~= nil then
    return nil, "expected `device.extensions` to be 'nil', since it is auto-derived " ..
                "from the device's and its nodes' `profile` fields"
  end

  if device.profile ~= nil then
    local ok, err = _M.validate_profile(device.profile)
    if not ok then
      return nil, err
    end
  end

  if type(device.nodes) ~= "table" then
    return nil, "expected `device.nodes` to be a table"
  end

  local ok, err = _M.validate_nodes(device.nodes, device)
  if not ok then
    return nil, err
  end

  return device
end



return _M
