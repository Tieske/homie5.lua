# CHANGELOG

## Versioning

This library is versioned based on Semantic Versioning ([SemVer](https://semver.org/)).

#### Version scoping

The scope of what is covered by the version number excludes:

- error messages; the text of the messages can change, unless specifically documented.

#### Releasing new versions

- create a release branch
- update the changelog below
- update version and copyright-years in `./LICENSE.md` and `./src/homie5/init.lua` (in doc-comments
  header, and in module constants)
- create a new rockspec and update the version inside the new rockspec:<br/>
  `cp homie5-scm-1.rockspec ./rockspecs/homie5-X.Y.Z-1.rockspec`
- test: run `make test` and `make lint`
- clean and render the docs: run `make clean` and `make docs`
- commit the changes as `release X.Y.Z`
- push the commit, and create a release PR
- after merging tag the release commit with `X.Y.Z`
- upload to LuaRocks:<br/>
  `luarocks upload ./rockspecs/homie5-X.Y.Z-1.rockspec --api-key=ABCDEFGH`
- test the newly created rock:<br/>
  `luarocks install homie5`

## Version history

### Unreleased

- feat: every `Device` now implements the `homie-log/1/0` capability by
  default -- an auto-added `log` node with a settable/retained `level`
  property controlling `device.logger`'s threshold, no opt-out. Root
  devices default to `"info"`, child devices to `"parent"` (follow the
  resolved level of the nearest ancestor), both overridable via the new
  `logLevel` option on `Device.new`. (#16)
- feat: `device.logger` now unconditionally forwards every message to a
  `system_logger` too (renamed from `backup_logger`, no longer a fallback
  used only when `$log` publishing fails), prefixed with the device id.
  Each destination is gated independently by its own level -- no syncing.
  `system_logger` is resolved once, at device construction (explicit option,
  or `logging.defaultLogger()` looked up right then, not re-resolved later);
  constructing one raises an error if the resolved `system_logger` is itself
  a homie5 device logger, which would otherwise recurse forever. New
  `system_logger` option on `Device.new` and `homie5.logging.new`.

### Version 0.1.0, released 19-Dec-2026

- initial release
