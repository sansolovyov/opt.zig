//! Declarative CLI option parsing for Zig
//!
//! Define options as a struct with defaults and optional metadata:
//!
//!   const Options = struct {
//!       interface: []const u8 = "wlan0",
//!       port: u16 = 5600,
//!       verbose: bool = false,
//!
//!       pub const meta = .{
//!           .interface = .{ .short = 'i', .help = "Network interface" },
//!           .port = .{ .short = 'p', .help = "UDP port" },
//!           .verbose = .{ .short = 'v', .help = "Verbose output" },
//!       };
//!       pub const about = .{ .name = "myapp", .desc = "Does things" };
//!   };
//!
//!   var opts = Options{};
//!   var positionals_buf: [256][]const u8 = undefined;
//!   var diag: opt.Diagnostics = .{};
//!   const positionals = opt.parse(Options, &opts, args, &positionals_buf, &diag) catch |e| {
//!       if (e == error.Help) return opt.printUsage(Options, stdout);
//!       try diag.write(e, stderr);
//!       return e;
//!   };
//!
//! Nested struct fields become prefixed options (`stream.thermal.bitrate` is
//! `--stream-thermal-bitrate`). Custom value types are parsed through hooks with the same
//! shape as kdl.zig decode options; see `parseWith`.

const std = @import("std");
const scanner = @import("scanner.zig");
const options = @import("options.zig");
const parser = @import("parser.zig");
const usage = @import("usage.zig");
const errors = @import("errors.zig");

pub const ParseError = errors.ParseError;
pub const Diagnostics = errors.Diagnostics;
pub const OptionName = errors.OptionName;

/// Hooks that add no custom scalar types.
pub const NoHooks = options.NoHooks;

/// Fixed-capacity list for repeatable options (`-x a -x b`).
pub fn Multi(comptime Elem: type, comptime capacity: usize) type {
    return options.Multi(Elem, capacity);
}

/// Tuple of mutable pointers matching `scopes`, passed to `parseScopes` / `parseScopesWith`.
pub fn Ptrs(comptime scopes: []const type) type {
    return options.Ptrs(scopes);
}

/// Parse one option value the way `parseWith(T, Hooks, ...)` would. Useful to share the
/// exact CLI value rules with other config sources.
pub fn parseValue(comptime T: type, comptime Hooks: type, text: []const u8) ParseError!T {
    return options.parseValue(T, Hooks, text);
}

/// Parse args into `opts`, which may be pre-filled (defaults, a config file). Returns the
/// positional args, stored in `positionals_buf`. On error, `diag` (if given) tells where.
pub inline fn parse(comptime T: type, opts: *T, args: []const []const u8, positionals_buf: [][]const u8, diag: ?*Diagnostics) ParseError![]const []const u8 {
    return parseWith(T, NoHooks, opts, args, positionals_buf, diag);
}

/// Like `parse`, with custom scalar hooks. `Hooks` may declare:
///
///   pub fn isScalar(comptime T: type) bool          // T is a leaf value, not a nested section
///   pub fn decodeScalar(comptime T: type, text: []const u8) !?T
///   pub const strict_kebab: bool = false;           // reject `_` in long options and commands
///
/// `decodeScalar` is tried first for every value type; null falls back to built-in parsing
/// (an error for types marked by `isScalar`). Field `meta.parse` still wins over hooks.
pub inline fn parseWith(comptime T: type, comptime Hooks: type, opts: *T, args: []const []const u8, positionals_buf: [][]const u8, diag: ?*Diagnostics) ParseError![]const []const u8 {
    return parseScopesWith(&.{T}, Hooks, .{opts}, args, positionals_buf, diag);
}

/// Parse args into multiple option structs together (e.g. `&.{ Global, Control, Config }`),
/// validating that option names and short flags are unambiguous across all scopes.
pub inline fn parseScopes(comptime scopes: []const type, ptrs: Ptrs(scopes), args: []const []const u8, positionals_buf: [][]const u8, diag: ?*Diagnostics) ParseError![]const []const u8 {
    return parseScopesWith(scopes, NoHooks, ptrs, args, positionals_buf, diag);
}

/// Like `parseScopes`, with custom scalar hooks.
pub inline fn parseScopesWith(comptime scopes: []const type, comptime Hooks: type, ptrs: Ptrs(scopes), args: []const []const u8, positionals_buf: [][]const u8, diag: ?*Diagnostics) ParseError![]const []const u8 {
    if (diag) |d| d.reset();
    var sc = scanner.ArgScanner.init(args);
    var positionals: parser.Positionals = .{ .buf = positionals_buf };
    try parser.parseLevel(Hooks, scopes, .{}, ptrs, &sc, &positionals, diag, {});
    return positionals.slice();
}

/// Print help for an option struct. Flush buffered writers afterwards.
pub fn printUsage(comptime T: type, w: *std.Io.Writer) std.Io.Writer.Error!void {
    return printUsageWith(T, NoHooks, w);
}

/// Print help for an option struct parsed with `parseWith(T, Hooks, ...)`.
pub fn printUsageWith(comptime T: type, comptime Hooks: type, w: *std.Io.Writer) std.Io.Writer.Error!void {
    return printUsageScopesWith(&.{T}, Hooks, w);
}

/// Print help for multiple option structs parsed together with `parseScopes`.
pub fn printUsageScopes(comptime scopes: []const type, w: *std.Io.Writer) std.Io.Writer.Error!void {
    return printUsageScopesWith(scopes, NoHooks, w);
}

/// Print help for multiple option structs parsed together with `parseScopesWith`.
pub fn printUsageScopesWith(comptime scopes: []const type, comptime Hooks: type, w: *std.Io.Writer) std.Io.Writer.Error!void {
    return w.writeAll(comptime usage.scopesHelp(scopes, Hooks));
}

/// Parser for global options plus one or more command levels:
///
///   opt.CommandParser(.{
///       .name = "app",                      // optional; falls back to `Global.about.name`
///       .desc = "Does things",              // optional; falls back to `Global.about.desc`
///       .global = Global,                   // options visible everywhere
///       .hooks = Hooks,                     // optional custom scalar hooks
///       .commands = .{
///           .build = BuildOpts,             // leaf command
///           .service = .{                   // branch (`.options` is optional, defaults to empty)
///               .options = ServiceOpts,
///               .commands = .{ .restart = RestartOpts },
///           },
///       },
///   })
///
/// A command's options are visible after its name, together with the global options.
/// An options struct may declare `pub const about = .{ .desc = "..." }` for help.
pub fn CommandParser(comptime spec: anytype) type {
    comptime parser.validateSpec(spec);
    const Hooks = if (@hasField(@TypeOf(spec), "hooks")) spec.hooks else NoHooks;
    comptime parser.validateTree(Hooks, spec.global, spec.commands);

    return struct {
        pub const Global = spec.global;
        pub const Command = parser.CommandUnion(spec.commands);

        pub const Result = struct {
            command: Command,
            command_name: []const u8,
            command_index: usize,
            positionals: []const []const u8,
        };

        /// Parse args into `global` and `result` in place, avoiding copies of large `Command`
        /// unions. `global` may be pre-filled; `result` is initialized on success and left
        /// undefined on error.
        pub inline fn parseInto(global: *Global, result: *Result, args: []const []const u8, positionals_buf: [][]const u8, diag: ?*Diagnostics) ParseError!void {
            if (diag) |d| d.reset();
            var sc = scanner.ArgScanner.init(args);
            var positionals: parser.Positionals = .{ .buf = positionals_buf };
            const found = try parser.parseLevel(Hooks, &.{Global}, spec.commands, .{global}, &sc, &positionals, diag, &result.command);
            result.command_name = found.name;
            result.command_index = found.index;
            result.positionals = positionals.slice();
        }

        /// Parse args into `global`, which may be pre-filled (defaults, a config file), and
        /// the selected command. On error, `diag` (if given) tells where; on `error.Help`,
        /// `diag.commandPath()` is the command whose help was asked for.
        pub inline fn parse(global: *Global, args: []const []const u8, positionals_buf: [][]const u8, diag: ?*Diagnostics) ParseError!Result {
            var result: Result = undefined;
            try parseInto(global, &result, args, positionals_buf, diag);
            return result;
        }

        pub const PrintError = std.Io.Writer.Error || error{UnknownCommand};

        /// Print help for the command at `path` (names as typed; empty for the top level).
        pub fn printUsage(path: []const []const u8, w: *std.Io.Writer) PrintError!void {
            return printNode(spec.commands, &.{}, path, w);
        }

        fn printNode(comptime commands: anytype, comptime prefix: []const []const u8, path: []const []const u8, w: *std.Io.Writer) PrintError!void {
            if (path.len == 0) return (comptime usage.commandHelp(spec, Hooks, prefix)).write(w);
            const names = comptime parser.commandNames(commands);
            const cmd_id = parser.CommandLookup(Hooks, commands).find(path[0]) orelse return error.UnknownCommand;
            switch (cmd_id) {
                inline 0...names.len - 1 => |idx| {
                    const name = names[idx];
                    const node = @field(commands, name);
                    const here = prefix ++ &[_][]const u8{name};
                    if (comptime parser.isBranch(node)) return printNode(node.commands, here, path[1..], w);
                    if (path.len > 1) return error.UnknownCommand;
                    return (comptime usage.commandHelp(spec, Hooks, here)).write(w);
                },
                else => unreachable,
            }
        }
    };
}

test {
    _ = @import("tests.zig");
}
