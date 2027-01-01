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

### Version 0.2.4, released 01-Jan-2027

- fix: a retained `boolean` property's first write was silently dropped
  whenever that value happened to be `false`, and a `boolean` property's
  own `default = false` was never applied at startup, for the same
  reason -- `values_same()` coerces both sides through `not not` for
  booleans, so a never-set property (`nil`) and a new value of `false`
  both collapsed to `false` and looked unchanged. A property's first
  write is now never treated as a no-op, regardless of what
  `values_same()` reports for that datatype.

### Version 0.2.3, released 30-Dec-2026

- fix: a device tree's `broker_state` restore ran sequentially, inline in
  the depth-first connect walk -- a root with N children each needing
  `broker_state` seconds to restore took `sum(broker_state)` to start
  instead of `max(broker_state)`. Every device's restore now runs
  concurrently via `copas.future`, joined before the connect walk
  continues; the child-before-parent ordering guarantee is unaffected.

### Version 0.2.2, released 22-Dec-2026

- fix: `$target` is only published, and only restored via `broker_state`, for
  settable retained properties. A non-settable property mirrors a
  measured/reported value with no target concept of its own; publishing
  `$target` for it violates the Homie5 spec's bridging-device rule, and
  broker-based restore now only applies to settable properties -- a
  non-settable one always starts from its declared `default`.

### Version 0.2.1, released 22-Dec-2026

- fix: `_on_message` logged a spurious "received unknown topic" debug message
  for every `/set`, `/$target` restore, and broadcast message actually
  handled -- `mediator2` only counts a subscriber as matched when it returns
  a non-nil 2nd value, which none of these internal subscribers did.

### Version 0.2.0, released 21-Dec-2026

- feat: every `Device` implements the `homie-log/1/0` capability by
  default -- an auto-added `log` node with a settable/retained `level`
  property controlling `device.logger`'s threshold on its `$log` side, no
  opt-out. Every log call also unconditionally forwards to `logging.defaultLogger()`.

### Version 0.1.0, released 19-Dec-2026

- initial release
