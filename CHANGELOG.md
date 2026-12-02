# Changelog

## Unreleased

- Added nested option structs: section fields become prefixed options (`--stream-thermal-bitrate`).
- Added float options.
- Added custom scalar hooks (`isScalar`/`decodeScalar`, shaped like kdl.zig decode options) via `parseWith`, `printUsageWith`, `parseValue`, and `CommandParser` `.hooks`.
- Enum values now also accept kebab spelling (`low-power` for `low_power`).
- Unsupported option field types are now compile errors instead of runtime `InvalidValue`.
- Long option names longer than 128 bytes no longer match a truncated option name.
- Flags (`bool`, `?bool`) reject values: `--verbose=false` is now `InvalidValue` instead of silently setting `true`.
- `--no-flag` on a `?bool` sets `false` (was `null`); `?bool` no longer shows `<?>` in help.
- `--no-x=value` is now `InvalidValue` instead of ignoring the value.
- Options named `no_*` are reachable: a full option name wins over `--no-*` negation, and `x` next to a negatable `no_x` is a compile error. `--no-x` for a non-negatable `x` is now `UnknownOption` (was `InvalidValue`).
- `CommandParser.printUsage` prints command names in kebab form, as they are typed.

## v0.2.0 - 2026-06-25

- Added `CommandParser` for nested subcommands with strict option visibility.
- Changed positional results to use caller-owned storage for zero-allocation parsing.
- Improved option parsing for inline-only `flag_value`, negative numeric values, and repeatable option overflow errors.
- Added validation for invalid metadata and ambiguous visible command options.
- Added CI test coverage.

## v0.1.0 - 2026-03-18

Initial release.
