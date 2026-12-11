# Changelog

## v0.4.4 - 2026-12-11

- Replaced sparse 24-byte `SpellingTable.slots` arrays with dense 8-byte `LongEntry` tables, compact `u16` hash buckets, and packed name byte blobs (zero pointers/relocations), cutting `.rodata` spelling table size by ~7.8x on typical schemas.
- Made `u64`/`i64` integer parsers lazy via type-deduplicated `BindFn` binders instead of an eager integer `switch` in `options.bindField`, eliminating unused `std.fmt.parseInt` instantiations in binaries without numeric (or signed) CLI options.
- Shrunk `FieldDesc` from 40 B to 24 B by moving rare `no_value`/`flag_value` metadata into optional `FieldExtra`, deduplicated `probeLongSlots` in `Resolver.resolveLong`, and replaced `Writer.print` calls in `Diagnostics.write` / `OptionName.format` with direct `writeAll`/`writeByte`.

## v0.4.3 - 2026-12-11

- Replaced code-unrolled per-field option binding (`inline` switch over all fields in a scope) with static `.rodata` `FieldDesc` tables and non-generic runtime scanning/binding (`ArgScanner.next`, `options.bindField`, `parser.parseOptionsRuntime`), reducing CLI-layer LLVM IR to O(1) with respect to option count and speeding up compilation on large schemas.
- Deduplicated integer parsing (`<= 64` bits) through shared `u64`/`i64` parsers, made float parsers lazy per type, and computed long-option spelling hashes once across all scopes in `Resolver.resolveLong`.

## v0.4.2 - 2026-12-10

- Sped up runtime parsing (~3x faster than `v0.4.1`, ~2x faster than `v0.4.0`) with an inlined register-sized `ArgScanner`, shared per-scope O(1) `.rodata` spelling tables (`comptime`-unrolled for small scopes and command sets), register-passed option binding, bulk positional copying after `--`, and cold error-diagnostic paths.
- Replaced quadratic `O(N²)` comptime validation and default lookup across `Scope`, `View`, `CommandParser`, and `usage` with `O(N)` short-option tables, `O(N log N)` sorted binary search over pre-normalized kebab names, and direct `O(depth)` field-attribute indexing.
- Scaled comptime `@setEvalBranchQuota` limits with option and command counts so large multi-section schemas compile reliably.

## v0.4.1 - 2026-12-10

- Added `CommandParser.parseInto` to initialize `Result` and `Command` variants in place without copying large command unions, plus `Diagnostics.reset`.
- `CommandParser` spec `.name` and `.desc` now fall back to `Global.about.name` and `Global.about.desc`, and branch `.options` is optional (defaults to an empty struct).
- Tightened comptime validation: unknown keys in `about`, `Hooks`, `CommandParser` specs, or command branches, and invalid or colliding sibling command names are now compile errors.
- Empty `[]const u8` defaults are no longer shown as `(default: )` in help output.
- Reduced compile-time overhead, binary size, and stack usage by splitting per-scope lookup tables, deduplicating the `Global options` help section in `.rodata`, removing quadratic comptime allocations, and shrinking scanner payloads.

## v0.4.0 - 2026-12-10

- Added `.skip = true` in `meta` to exclude individual fields or nested structs (including unsupported types such as arrays or internal state), and `pub const meta_only = true;` for opt-in option structs.
- Added `.name` in `meta` to rename long options (and their `--no-*` negations) or rename/flatten nested option struct prefixes (`.name = ""`).
- Added `parseScopes`, `parseScopesWith`, `printUsageScopes`, `printUsageScopesWith`, and `Ptrs` to parse and render help across multiple option structs together.
- Added optional `strict_kebab = true` on `Hooks` to require `-` (reject `_`) in long options, `--no-*` negations, and command names.

## v0.3.0 - 2026-12-02

- Added nested option structs: section fields become prefixed options (`--stream-thermal-bitrate`).
- Added float options.
- Added custom scalar hooks (`isScalar`/`decodeScalar`, shaped like kdl.zig decode options) via `parseWith`, `printUsageWith`, `parseValue`, and `CommandParser` `.hooks`.
- Enum values now also accept kebab spelling (`low-power` for `low_power`).
- Unsupported option field types are now compile errors instead of runtime `InvalidValue`.
- Flags (`bool`, `?bool`) reject values: `--verbose=false` is now `InvalidValue` instead of silently setting `true`.
- `--no-flag` on a `?bool` sets `false` (was `null`); `?bool` no longer shows `<?>` in help.
- `--no-x=value` is now `InvalidValue` instead of ignoring the value.
- Options named `no_*` are reachable: a full option name wins over `--no-*` negation, and `x` next to a negatable `no_x` is a compile error. `--no-x` for a non-negatable `x` is now `UnknownOption` (was `InvalidValue`).
- `CommandParser.printUsage` prints command names in kebab form, as they are typed.

### Breaking

- `parse`, `parseWith`, and `CommandParser.parse` take a `?*Diagnostics` last argument.
- `CommandParser.parse(&global, ...)` parses into a caller-owned (optionally pre-filled) global; `Result.global` is gone.
- `printUsage`/`printUsageWith` take a `*std.Io.Writer` and return its errors instead of swallowing them.
- `CommandParser.printUsage(path, writer)` replaces `printUsage(writer)` and `printCommandUsage(tag, writer)`, and works for nested commands.
- `-h`/`--help` are reserved: an option named `help` or with `.short = 'h'` is a compile error (was silently shadowed by help).
- Unknown `meta` keys, `.help` on nested option structs, and `.flag_value` on flags or lists are compile errors.
- Only `Multi` is recognized as a repeatable option type; `ParseError.OutOfMemory` is gone.
- Command names accept `_` as well as `-`, like option names and enum values.

### Added

- `Diagnostics`: argument index, option, and value of a parse error, plus `write` for a one-line message and `commandPath` for command-aware help.
- Command help shows `about.desc` of command option structs and lists subcommands with descriptions.
- Help columns widen to fit long (nested) option names.
- Short help works inside bundles (`-vh`).

### Fixed

- Empty positional arguments are preserved, including after `--`.
- A command's options no longer clash at compile time with options of its parent command, which are never visible together.

## v0.2.0 - 2026-06-25

- Added `CommandParser` for nested subcommands with strict option visibility.
- Changed positional results to use caller-owned storage for zero-allocation parsing.
- Improved option parsing for inline-only `flag_value`, negative numeric values, and repeatable option overflow errors.
- Added validation for invalid metadata and ambiguous visible command options.
- Added CI test coverage.

## v0.1.0 - 2026-03-18

Initial release.
