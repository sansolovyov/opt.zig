# opt.zig

Declarative CLI option parsing for Zig. Define options as a struct, get parsing and help generation for free.

Requires Zig 0.17.0 or newer. For local development, run `mise install` and `mise exec -- make test`.

## Usage

```zig
const std = @import("std");
const opt = @import("opt");

const Options = struct {
    output: []const u8 = "out.txt",
    port: u16 = 8080,
    verbose: bool = false,

    pub const meta = .{
        .output = .{ .short = 'o', .help = "Output file" },
        .port = .{ .short = 'p', .help = "Server port" },
        .verbose = .{ .short = 'v', .help = "Verbose output" },
    };
    pub const about = .{ .name = "myapp", .desc = "Does useful things" };
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    var opts = Options{};
    var positionals_buf: [256][]const u8 = undefined;
    var diag: opt.Diagnostics = .{};
    const positionals = opt.parse(Options, &opts, args[1..], &positionals_buf, &diag) catch |e| {
        if (e == error.Help) {
            try opt.printUsage(Options, stdout);
            try stdout.flush();
            return;
        }
        // Prints e.g. "invalid value 'abc' for --port"
        try diag.write(e, stdout);
        try stdout.writeAll("\n");
        try stdout.flush();
        return e;
    };

    // opts.port, opts.verbose, etc are now populated
    // positionals contains remaining non-option arguments
    _ = positionals;
}
```

## Features

- **Struct-based definition** - fields become options, defaults become defaults
- **Auto-generated help** - from field names, types, and metadata, rendered at comptime
- **Error diagnostics** - which argument failed and why, e.g. `invalid value 'abc' for --port`
- **Zero allocations** - everything is comptime or stack-allocated
- **Short and long options** - `-v` and `--verbose`
- **Inline values** - `-p8080` and `--port=8080`
- **Negation with `--no-*`** - `--no-verbose` sets bool to false, `--no-config` sets optional to null
- **Value-optional flags** - `--compress` alone vs inline values like `--compress=gzip` via `flag_value`
- **Custom parsers** - `parse` in meta for octal, special formats, validation
- **Repeatable options** - `Multi(T, capacity)` for `-x foo -x bar`
- **Subcommands** - `CommandParser` for git-style and nested command CLIs
- **Nested option structs** - `stream.thermal.bitrate` becomes `--stream-thermal-bitrate`
- **Custom scalar hooks** - one value parser shared with config decoders such as kdl.zig
- **Type support** - strings, integers, floats, bools, enums, optionals

## Installation

Add to `build.zig.zon`:

```zig
.dependencies = .{
    .opt = .{
        .url = "https://github.com/piranha/opt.zig/archive/refs/heads/main.tar.gz",
        .hash = "...",
    },
},
```

Then in `build.zig`:

```zig
const opt = b.dependency("opt", .{});
exe.root_module.addImport("opt", opt.module("opt"));
```

## API

### `parse(T, *T, args, positionals_buf, ?*Diagnostics) ![][]const u8`

Parse args into the struct. The struct may be pre-filled (defaults, a config file); the command line overrides it. Returns positional arguments stored in the caller-owned `positionals_buf`.

### `Diagnostics`

Pass `&diag` to any parse function to learn where parsing stopped: `arg_index`, the `option` as typed, and the offending `value`. `diag.write(err, writer)` prints a one-line message such as `unknown option --prot` or `missing value for -p`. For `CommandParser`, `diag.commandPath()` lists the commands entered, so `error.Help` can show the right command's help.

### `CommandParser(spec) type`

Generate a parser for global options plus one or more command levels. Commands and options are defined with normal Zig structs. Global options are visible before commands; command options become visible only after their command name.

```zig
const Cli = opt.CommandParser(.{
    .name = "myapp",
    .global = GlobalOpts,
    .commands = .{
        .build = BuildOpts,
        .service = .{
            .options = ServiceOpts,
            .commands = .{
                .restart = RestartOpts,
                .status = StatusOpts,
            },
        },
    },
});

var global: GlobalOpts = .{};
var positionals_buf: [256][]const u8 = undefined;
const parsed = try Cli.parse(&global, args, &positionals_buf, &diag);
```

Global options are parsed into the caller's `global`, which may be pre-filled. The result contains `command`, `command_name`, `command_index`, and `positionals`. The `positionals` slice uses the caller-owned buffer. Optional `.name` and `.desc` fields on the spec fall back to `GlobalOpts.about.name` and `GlobalOpts.about.desc`. Branch `.options` is optional and defaults to an empty struct when a command group has no options of its own.

`Cli.printUsage(path, writer)` prints help for the command at `path` (`&.{}` for the top level, `&.{ "service", "restart" }` for a nested command); unknown paths are `error.UnknownCommand`.

### `parseWith(T, Hooks, *T, args, positionals_buf, ?*Diagnostics) ![][]const u8`

Like `parse`, with [custom scalar hooks](#custom-scalar-hooks). `CommandParser` takes the same hooks as `.hooks` in its spec.

### `parseScopes(scopes, ptrs, args, positionals_buf, ?*Diagnostics) ![][]const u8` / `parseScopesWith(scopes, Hooks, ptrs, args, positionals_buf, ?*Diagnostics) ![][]const u8`

Parse args into multiple option structs together without wrapping them in a single struct:

```zig
const pos = try opt.parseScopesWith(
    &.{ Global, Control, Config },
    Hooks,
    .{ &global, &control, &config },
    args,
    &positionals_buf,
    &diag,
);
```

Option names, short flags, and `--no-*` negations are validated for uniqueness across all scopes at comptime.

### `printUsage(T, *std.Io.Writer) !void` / `printUsageWith(T, Hooks, *std.Io.Writer) !void`

Print help text. The text is built at comptime; printing only writes it. Flush buffered writers after printing. `printUsageScopes(scopes, writer)` and `printUsageScopesWith(scopes, Hooks, writer)` print combined help for multiple scopes (using `about` from the first scope, if present).

### `parseValue(T, Hooks, text) !T`

Parse a single value with the same rules as the CLI.

### `Multi(T, capacity) type`

Fixed-capacity list for repeatable options. It is the only list type opt.zig recognizes; overflowing it is `error.TooManyValues`.

## Metadata

Optional `meta` decl for renaming, skipping, short names, help text, and special behaviors:

```zig
pub const meta = .{
    .bind_addr = .{ .name = "bind", .short = 'b', .help = "Bind address" },
    .count = .{ .help = "Number of iterations" },          // no short
    .compress = .{ .flag_value = .on, .no_value = .off },  // see below
    .internal_buf = .{ .skip = true },                     // ignored by CLI parser
};
```

Valid keys are `name`, `short`, `help`, `parse`, `flag_value`, `no_value`, and `skip`. Unknown keys in `meta`, `about`, `Hooks`, `CommandParser` specs, or command branches, `meta` entries without a matching field, `.skip = true` combined with other keys, duplicate long or short options, and colliding or invalid sibling command names are compile errors. `-h` and `--help` are reserved for help. `flag_value` is not allowed on flags (`bool`, `?bool`) or `Multi` lists. For `CommandParser`, options visible together (global options plus the current command's) must be unique; other commands may reuse spellings.

- `.name = "bind"` renames a long option (and its `--no-*` negation) without changing the Zig field name. On a nested option struct, `.name` renames its prefix (or flattens it with `.name = ""`).
- `.skip = true` excludes a field or nested struct completely (including unsupported types such as arrays or internal state).
- `pub const meta_only = true;` on an option struct switches that struct to opt-in mode: only fields listed in its `meta` are exposed as CLI options.

Long names accept `-` and `_` interchangeably: `--dry-run` and `--dry_run` both set `dry_run`. The same holds for command names and enum values. Set `pub const strict_kebab = true;` on `Hooks` to require `-` (reject `_`) in long options, `--no-*` negations, and command names.

Optional `about` decl for program info (for `CommandParser`, `Global.about` provides default `.name` and `.desc` when omitted from the spec, and `about.desc` on a command's options struct describes the command in help):

```zig
pub const about = .{
    .name = "myapp",
    .desc = "One-line description",
    .usage = "Usage: myapp [options] <file>...",  // optional
};
```

## Positional arguments

Options are parsed throughout the argument list, and non-option arguments are returned as positionals:

```zig
// myapp --verbose file1 --output out.txt file2
// Result: verbose=true, output="out.txt", positionals=["file1", "file2"]
```

Use `--` to explicitly end option parsing:

```zig
// myapp -v -- --not-an-option
// Result: verbose=true, positionals=["--not-an-option"]
```

## Negation with `--no-*`

The `--no-*` prefix negates options:

| Field type | `--no-flag` behavior |
|------------|---------------------|
| `bool`, `?bool` | sets to `false` |
| `?T` (other optionals) | sets to `null` |
| any (with `no_value`) | sets to `no_value` |

```zig
const Opts = struct {
    verbose: bool = true,           // --no-verbose → false
    config: ?[]const u8 = "a.conf", // --no-config → null
    compress: Compress = .auto,     // --no-compress → .off (via meta)

    pub const meta = .{
        .compress = .{ .no_value = .off },
    };
};
```

`bool` and `?bool` are flags: `--verbose` sets `true`, and any value (`--verbose=false`, `--no-verbose=x`) is `error.InvalidValue`. `?bool` is a tri-state: `null` until `--flag` or `--no-flag` is given.

Only the field types above have a `--no-*` form; `--no-port` on a `u16` is `error.UnknownOption`. A full option name wins over negation, so a field `no_cache` is set by `--no-cache`. Declaring both `cache` and `no_cache` when `cache` is negatable is a compile error, since `--no-cache` would be ambiguous.

## Value-optional flags with `flag_value`

Some flags work both with and without values (`--compress` vs `--compress=gzip`). Use `flag_value` in meta. The value is optional only when written inline; `--compress file` sets the flag value and leaves `file` positional.

```zig
const Compress = enum { off, on, auto, gzip, lz4 };

const Opts = struct {
    compress: Compress = .auto,

    pub const meta = .{
        .compress = .{ .flag_value = .on, .no_value = .off },
    };
};

// Results:
// (nothing)        → .auto (default)
// --compress       → .on (flag_value)
// --compress=gzip  → .gzip (parsed)
// --no-compress    → .off (no_value)
```

## Custom parsers

For special formats like octal, use `parse` in meta. The function can return `T`, `?T`, or `!T`:

```zig
const Opts = struct {
    chmod: ?u16 = 0o755,

    pub const meta = .{
        .chmod = .{
            .parse = struct {
                fn p(val: []const u8) ?u16 {
                    return std.fmt.parseInt(u16, val, 8) catch null;
                }
            }.p,
            .help = "File mode in octal",
        },
    };
};

// --chmod 644    → 0o644
// --chmod 755    → 0o755
// --chmod 899    → error (invalid octal)
// --no-chmod     → null
```

## Nested option structs

A struct-typed field is a section. Its fields become options prefixed with the section name, so a config shaped like a sectioned file maps to flat flags:

```zig
const Thermal = struct {
    bitrate: u32 = 2000,
    pub const meta = .{ .bitrate = .{ .help = "Thermal bitrate" } };
};
const Opts = struct {
    stream: struct { thermal: Thermal = .{} } = .{},
    rs: struct { yaw_sign: f32 = 1 } = .{},
};

// --stream-thermal-bitrate 4000 --rs-yaw-sign -1
```

Each section struct may declare its own `meta`. Help shows the effective default, so a parent default such as `rs: Rs = .{ .yaw_sign = -1 }` wins over `Rs`'s own default. Flattened names must be unique: `stream.thermal_bitrate` next to `stream.thermal.bitrate` is a compile error. A section field may use `name` (or `""` to flatten) and `skip`, but cannot take `short`, `help`, `flag_value`, or `no_value`. Optional sections (`?Section`) are not supported.

## Custom scalar hooks

Types that opt.zig does not parse itself (addresses, domain enums with aliases) go through a hooks type. It has the same shape as kdl.zig decode options, with option text in place of a KDL node:

```zig
const Hooks = struct {
    /// Treat T as a single value, not a nested section. Required for structs and unions.
    pub fn isScalar(comptime T: type) bool {
        return T == std.Io.net.IpAddress;
    }

    /// Tried first for every value type. Return null to fall back to built-in parsing.
    pub fn decodeScalar(comptime T: type, text: []const u8) !?T {
        if (T == std.Io.net.IpAddress) return try std.Io.net.IpAddress.parseLiteral(text);
        if (T == Orientation) return Orientation.parse(text);
        return null;
    }
};

_ = try opt.parseWith(Opts, Hooks, &opts, args, &positionals_buf, null);
```

To share one value parser between a KDL file and the CLI, write it once and call it from both hooks:

```zig
fn parseValue(comptime T: type, text: []const u8) !?T { ... }

const KdlHooks = struct {
    pub const isScalar = CliHooks.isScalar;
    pub fn decodeScalar(comptime T: type, node: *const kdl.Node) !?T {
        if (!isScalar(T) and T != Orientation) return null;
        return parseValue(T, try kdl.nodeString(node));
    }
};
const CliHooks = struct {
    pub fn isScalar(comptime T: type) bool { return T == std.Io.net.IpAddress; }
    pub fn decodeScalar(comptime T: type, text: []const u8) !?T { return parseValue(T, text); }
};
```

A hook error or a null for an `isScalar` type becomes `error.InvalidValue`. A field's `meta.parse` wins over hooks. Enum values match their tag exactly or in kebab form (`low-power` for `low_power`), the same rule kdl.zig uses.

## Subcommands

```zig
const Global = struct {
    verbose: bool = false,
    service: []const u8 = "default",

    pub const meta = .{
        .verbose = .{ .short = 'v' },
        .service = .{ .short = 's', .help = "Service name" },
    };
};

const BuildOpts = struct {
    release: bool = false,
    pub const about = .{ .desc = "Build the project" };
};
const RestartOpts = struct { force: bool = false };
const StatusOpts = struct {};
const ServiceOpts = struct { name: []const u8 = "cam" };

const Cli = opt.CommandParser(.{
    .name = "myapp",
    .global = Global,
    .commands = .{
        .build = BuildOpts,
        .service = .{
            .options = ServiceOpts,
            .commands = .{
                .restart = RestartOpts,
                .status = StatusOpts,
            },
        },
    },
});

var global: Global = .{};
var positionals_buf: [256][]const u8 = undefined;
var diag: opt.Diagnostics = .{};
const parsed = Cli.parse(&global, args, &positionals_buf, &diag) catch |e| {
    if (e == error.Help) return Cli.printUsage(diag.commandPath(), stdout); // `myapp service -h`
    try diag.write(e, stderr);
    return e;
};
switch (parsed.command) {
    .build => |build| try runBuild(global, build, parsed.positionals),
    .service => |service| switch (service.command) {
        .restart => |restart| try restartService(global, service.options, restart),
        .status => |status| try serviceStatus(global, service.options, status),
    },
}
```

Command parsing is strict about option visibility: global options are visible everywhere, and a command's options are visible only after its name and before any nested command name. For nested commands, parent command options must appear before the nested command name, so a parent and its child may both declare `--name`.

```sh
myapp --service cam service --name cam restart --force
```

Command-specific options before their command name are rejected, so `myapp --force restart` is an unknown option unless `force` is global.
