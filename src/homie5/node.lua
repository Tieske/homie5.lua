--- Homie node implementation.
-- A `Node` is a pure grouping/namespacing container for `Property` instances --
-- it has no lifecycle behaviour of its own. See `homie5.device` for how nodes
-- are declared.

local utils = require "homie5.utils"

local Node = {}
Node.__index = Node

--- The node id, as it appears in the MQTT topic (string, read-only).
-- @field Node.id

--- The ancestor class (read-only). Useful when overriding methods, and needing access to
-- the original methods.
-- @field Node.super

--- The owning `Device` of the Node (read-only).
-- @field Node.device

--- The name of the Node (string, read-only).
-- @field Node.name

--- Hash-table with the Node's properties indexed by `Property.id` (read-only).
-- @field Node.properties



--- The node's `homie5-device-profiles` `$profile` entries, if declared
-- (array of `name/major/minor` strings; read-only).
-- @field Node.profile



--- Returns a newly built description table of the node, for the device's `$description`.
-- @treturn table
function Node:get_description()
  local description = {
    name = self.name,
    properties = {},
  }

  if self.profile then
    description["$profile"] = utils.json_array(self.profile)
  end

  for property_id, property in pairs(self.properties) do
    description.properties[property_id] = property:get_description()
  end

  return description
end



return Node
