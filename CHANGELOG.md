# CHANGELOG for `mock_redis_lua_extension`

Inspired by [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).

Note: this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.4.0] - Unreleased
### Changed
- Reuse one Lua state per thread, shared by every wrapped MockRedis instance, instead of building a new state
  for every `eval`/`evalsha`. Ruby callbacks are bound once and each script is compiled once; each call still gets
  its own globals table, so `KEYS`, `ARGV` and any globals a script assigns do not leak between calls. This roughly
  halves the cost of a script call.
- Pass `KEYS` and `ARGV` to Lua as raw strings rather than as Ruby `String#inspect` literals, which Lua could
  misread (for example `\u0001`).

### Fixed
- Lua states are now closed. Previously every script call leaked its state (about 55 KB of native memory per call).
- `MockRedisLuaExtension.wrap` now includes the module on the instance instead of prepending it, so singleton methods and test stubs can override `evalsha` and the other wrapped methods.

## [0.3.0] - 2024-10-15
### Changed
- Use Digest::SHA1 instead of Digest::SHA256 for hex_digest.

## [0.2.0] - 2023-05-16
### Fixed
- Lua Numbers without decimals will now be converted to integer strings.

### Added
- Added `PUBLISH` to allowable function calls.
