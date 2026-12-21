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
  default -- a settable/retained `level` property gating `device.logger`'s
  `$log` side (root devices default to `"info"`, children to `"parent"`,
  both overridable via `logLevel`). `device.logger` also unconditionally
  forwards every message to an independently-gated `system_logger` (renamed
  from `backup_logger`, no longer failure-only), resolved once at
  construction; it raises if that would recurse into another device's own
  logger. (#16, #18)

### Version 0.1.0, released 19-Dec-2026

- initial release
