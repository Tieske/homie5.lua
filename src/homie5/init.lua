--- Homie 5 device implementation in Lua.
--
-- Build a Homie 5 (IoT-over-MQTT convention) device by declaring a nested
-- table of `Device.nodes[...].properties[...]`, then calling `Device.new`.
-- See `homie5.device` for the full `Device`/`Node`/`Property` API, and
-- `examples/` for a complete, runnable device declaration.
--
-- @copyright Copyright (c) 2026-2026 Thijs Schreijer
-- @author Thijs Schreijer
-- @license MIT, see `LICENSE.md`.

return require "homie5.device"
