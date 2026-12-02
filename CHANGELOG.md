# Changelog

## Unreleased

- Added nested option structs: section fields become prefixed options (`--stream-thermal-bitrate`).
- Added float options.
- Added custom scalar hooks (`isScalar`/`decodeScalar`, shaped like kdl.zig decode options) via `parseWith`, `printUsageWith`, `parseValue`, and `CommandParser` `.hooks`.
- Enum values now also accept kebab spelling (`low-power` for `low_power`).
- Unsupported option field types are now compile errors instead of runtime `InvalidValue`.
- Long option names longer than 128 bytes no longer match a truncated option name.

## v0.2.0 - 2026-06-25

- Added `CommandParser` for nested subcommands with strict option visibility.
- Changed positional results to use caller-owned storage for zero-allocation parsing.
- Improved option parsing for inline-only `flag_value`, negative numeric values, and repeatable option overflow errors.
- Added validation for invalid metadata and ambiguous visible command options.
- Added CI test coverage.

## v0.1.0 - 2026-03-18

Initial release.
