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
//!   const positionals = opt.parse(Options, &opts, args, &positionals_buf) catch |e| {
//!       if (e == error.Help) opt.printUsage(Options, stdout);
//!       return e;
//!   };
//!
//! Nested struct fields become prefixed options (`stream.thermal.bitrate` is
//! `--stream-thermal-bitrate`). Custom value types are parsed through hooks with the same
//! shape as kdl.zig decode options; see `parseWith`.

const std = @import("std");
const scanner = @import("scanner.zig");
const options = @import("options.zig");
const errors = @import("errors.zig");

pub const ParseError = errors.ParseError;

/// Hooks that add no custom scalar types.
pub const NoHooks = options.NoHooks;

pub fn Multi(comptime Elem: type, comptime capacity: usize) type {
    return options.Multi(Elem, capacity);
}

/// Parse one option value the way `parseWith(T, Hooks, ...)` would. Useful to share the
/// exact CLI value rules with other config sources.
pub fn parseValue(comptime T: type, comptime Hooks: type, text: []const u8) errors.ParseError!T {
    return options.parseValue(T, Hooks, text);
}

/// Parse args into opts struct. Returns remaining positional args in positionals_buf.
pub fn parse(comptime T: type, opts: *T, args: []const []const u8, positionals_buf: [][]const u8) errors.ParseError![]const []const u8 {
    return parseWith(T, NoHooks, opts, args, positionals_buf);
}

/// Like `parse`, with custom scalar hooks. `Hooks` may declare:
///
///   pub fn isScalar(comptime T: type) bool          // T is a leaf value, not a nested section
///   pub fn decodeScalar(comptime T: type, text: []const u8) !?T
///
/// `decodeScalar` is tried first for every value type; null falls back to built-in parsing
/// (an error for types marked by `isScalar`). Field `meta.parse` still wins over hooks.
pub fn parseWith(comptime T: type, comptime Hooks: type, opts: *T, args: []const []const u8, positionals_buf: [][]const u8) errors.ParseError![]const []const u8 {
    comptime options.validateOptionStruct(T, Hooks);

    var pos_idx: usize = 0;
    var arg_scanner = scanner.ArgScanner.init(args, 0);
    const resolver = options.OptionStructResolver(T, Hooks){};
    while (arg_scanner.next(resolver)) |token| {
        switch (token) {
            .help => return errors.ParseError.Help,
            .end_options => {},
            .positional => |pos| try appendPositional(positionals_buf, &pos_idx, pos.value),
            .option => |opt| {
                const found = try setOption(T, Hooks, opts, opt);
                if (!found) return errors.ParseError.UnknownOption;
            },
        }
    }

    return positionals_buf[0..pos_idx];
}

fn setOption(comptime T: type, comptime Hooks: type, opts: *T, opt: scanner.OptionToken) errors.ParseError!bool {
    return switch (opt.key) {
        .long => |name| if (opt.negated)
            options.setNegated(T, Hooks, opts, name, opt.value)
        else
            options.setLong(T, Hooks, opts, name, opt.value),
        .short => |short| options.setShort(T, Hooks, opts, short, opt.value),
    };
}

fn appendPositional(positionals_buf: [][]const u8, pos_idx: *usize, arg: []const u8) errors.ParseError!void {
    if (pos_idx.* >= positionals_buf.len) return errors.ParseError.TooManyPositionals;
    positionals_buf[pos_idx.*] = arg;
    pos_idx.* += 1;
}

const spaces = "                        "; // 24 spaces

/// Print usage/help for opts struct
pub fn printUsage(comptime T: type, writer: anytype) void {
    printUsageWith(T, NoHooks, writer);
}

/// Print usage/help for an opts struct parsed with `parseWith(T, Hooks, ...)`.
pub fn printUsageWith(comptime T: type, comptime Hooks: type, writer: anytype) void {
    const has_about = @hasDecl(T, "about");

    if (has_about) {
        writer.print("{s}", .{T.about.name}) catch return;
        if (@hasField(@TypeOf(T.about), "desc")) {
            writer.print(" - {s}", .{T.about.desc}) catch return;
        }
        writer.writeAll("\n\n") catch return;
        if (@hasField(@TypeOf(T.about), "usage")) {
            writer.writeAll(T.about.usage) catch return;
            writer.writeAll("\n") catch return;
        }
    }

    writer.writeAll("Options:\n") catch return;
    printFields(T, Hooks, writer);
    writer.writeAll("  -h, --help                  Show this help\n") catch return;
}

fn typeName(comptime T: type, comptime Hooks: type) []const u8 {
    if (T == []const u8) return "str";
    if (@typeInfo(T) == .optional) return typeName(@typeInfo(T).optional.child, Hooks);
    if (options.isCustomScalar(T, Hooks)) return shortTypeName(T);
    if (options.listElemType(T)) |Elem| return typeName(Elem, Hooks);
    if (@typeInfo(T) == .int or @typeInfo(T) == .float) return @typeName(T);
    if (@typeInfo(T) == .@"enum") return "enum";
    return "?";
}

/// Last segment of a type name: `std.Io.net.IpAddress` -> `IpAddress`.
fn shortTypeName(comptime T: type) []const u8 {
    const full = @typeName(T);
    const start = if (comptime std.mem.lastIndexOfScalar(u8, full, '.')) |dot| dot + 1 else 0;
    return full[start..];
}

fn commandPayloadType(comptime command_spec: anytype) type {
    if (comptime @TypeOf(command_spec) == type) return command_spec;
    return struct {
        options: command_spec.options,
        command_name: []const u8,
        command_index: usize,
        command: commandUnion(@field(command_spec, "commands")),
    };
}

fn commandUnion(comptime commands: anytype) type {
    const Commands = @TypeOf(commands);
    const field_names = @typeInfo(Commands).@"struct".field_names;
    comptime var field_types: [field_names.len]type = undefined;

    inline for (field_names, 0..) |field_name, idx| {
        field_types[idx] = commandPayloadType(@field(commands, field_name));
    }

    return @Union(.auto, std.meta.FieldEnum(Commands), field_names, &field_types, &@splat(.{}));
}

fn commandFound(comptime commands: anytype) type {
    return struct {
        command: commandUnion(commands),
        command_name: []const u8,
        command_index: usize,
    };
}

fn commandNameMatches(field_name: []const u8, arg: []const u8) bool {
    if (field_name.len != arg.len) return false;
    for (field_name, arg) |f, a| {
        const normalized = if (f == '_') '-' else f;
        if (normalized != a) return false;
    }
    return true;
}

fn commandSpecIsBranch(comptime command_spec: anytype) bool {
    return @TypeOf(command_spec) != type;
}

fn commandSpecOptions(comptime command_spec: anytype) type {
    return if (commandSpecIsBranch(command_spec)) command_spec.options else command_spec;
}

fn specHooks(comptime spec: anytype) type {
    return if (@hasField(@TypeOf(spec), "hooks")) spec.hooks else NoHooks;
}

fn validateCommandsAgainstScope(comptime commands: anytype, comptime Scope: type, comptime Hooks: type) void {
    inline for (@typeInfo(@TypeOf(commands)).@"struct".field_names) |field_name| {
        const command_spec = @field(commands, field_name);
        const Opts = commandSpecOptions(command_spec);
        options.validateNoDuplicatesBetween(Scope, Opts, Hooks);
        if (comptime commandSpecIsBranch(command_spec)) {
            validateCommandsAgainstScope(command_spec.commands, Scope, Hooks);
        }
    }
}

fn validateCommandTree(comptime commands: anytype, comptime Hooks: type) void {
    inline for (@typeInfo(@TypeOf(commands)).@"struct".field_names) |field_name| {
        const command_spec = @field(commands, field_name);
        const Opts = commandSpecOptions(command_spec);
        options.validateOptionStruct(Opts, Hooks);
        if (comptime commandSpecIsBranch(command_spec)) {
            validateCommandsAgainstScope(command_spec.commands, Opts, Hooks);
            validateCommandTree(command_spec.commands, Hooks);
        }
    }
}

fn validateCommandParserSpec(comptime spec: anytype) void {
    const Hooks = specHooks(spec);
    options.validateOptionStruct(spec.global, Hooks);
    validateCommandsAgainstScope(spec.commands, spec.global, Hooks);
    validateCommandTree(spec.commands, Hooks);
}

fn VisibleResolver(comptime G: type, comptime Scope: type, comptime Hooks: type) type {
    return struct {
        pub fn longValueMode(_: @This(), name: []const u8) ?scanner.ValueMode {
            return options.combineValueMode(
                options.longValueMode(G, Hooks, name),
                if (Scope != void) options.longValueMode(Scope, Hooks, name) else null,
            );
        }

        pub fn longNegatable(_: @This(), name: []const u8) bool {
            return options.longNegatable(G, Hooks, name) or
                (Scope != void and options.longNegatable(Scope, Hooks, name));
        }

        pub fn shortValueMode(_: @This(), short: u8) ?scanner.ValueMode {
            return options.combineValueMode(
                options.shortValueMode(G, Hooks, short),
                if (Scope != void) options.shortValueMode(Scope, Hooks, short) else null,
            );
        }
    };
}

fn setOptionInVisible(
    comptime G: type,
    comptime Scope: type,
    comptime Hooks: type,
    global: *G,
    scope: ?*Scope,
    opt: scanner.OptionToken,
) errors.ParseError!bool {
    if (try setOption(G, Hooks, global, opt)) return true;
    if (comptime Scope != void) return try setOption(Scope, Hooks, scope.?, opt);
    return false;
}

fn parseRemainingInVisible(
    comptime G: type,
    comptime Scope: type,
    comptime Hooks: type,
    global: *G,
    scope: *Scope,
    arg_scanner: *scanner.ArgScanner,
    positionals_buf: [][]const u8,
    pos_idx: *usize,
) errors.ParseError!void {
    const resolver = VisibleResolver(G, Scope, Hooks){};
    while (arg_scanner.next(resolver)) |token| {
        switch (token) {
            .help => return errors.ParseError.Help,
            .end_options => {},
            .positional => |pos| try appendPositional(positionals_buf, pos_idx, pos.value),
            .option => |opt| {
                const found = try setOptionInVisible(G, Scope, Hooks, global, scope, opt);
                if (!found) return errors.ParseError.UnknownOption;
            },
        }
    }
}

fn parseCommandIn(
    comptime G: type,
    comptime Scope: type,
    comptime Hooks: type,
    comptime commands: anytype,
    global: *G,
    scope: ?*Scope,
    arg_scanner: *scanner.ArgScanner,
    positionals_buf: [][]const u8,
    pos_idx: *usize,
) errors.ParseError!commandFound(commands) {
    const command_fields = @typeInfo(@TypeOf(commands)).@"struct".field_names;

    const resolver = VisibleResolver(G, Scope, Hooks){};
    while (arg_scanner.next(resolver)) |token| {
        switch (token) {
            .help => return errors.ParseError.Help,
            .end_options => return errors.ParseError.MissingCommand,
            .option => |opt| {
                const found = try setOptionInVisible(G, Scope, Hooks, global, scope, opt);
                if (!found) return errors.ParseError.UnknownOption;
            },
            .positional => |pos| {
                inline for (command_fields) |field_name| {
                    if (commandNameMatches(field_name, pos.value)) {
                        const command_spec = @field(commands, field_name);
                        if (comptime commandSpecIsBranch(command_spec)) {
                            var branch_options = command_spec.options{};
                            const child = try parseCommandIn(G, command_spec.options, Hooks, command_spec.commands, global, &branch_options, arg_scanner, positionals_buf, pos_idx);
                            const payload: commandPayloadType(command_spec) = .{
                                .options = branch_options,
                                .command_name = child.command_name,
                                .command_index = child.command_index,
                                .command = child.command,
                            };
                            return .{
                                .command = @unionInit(commandUnion(commands), field_name, payload),
                                .command_name = pos.value,
                                .command_index = pos.index,
                            };
                        } else {
                            var command_options = command_spec{};
                            try parseRemainingInVisible(G, command_spec, Hooks, global, &command_options, arg_scanner, positionals_buf, pos_idx);
                            return .{
                                .command = @unionInit(commandUnion(commands), field_name, command_options),
                                .command_name = pos.value,
                                .command_index = pos.index,
                            };
                        }
                    }
                }
                return errors.ParseError.UnknownCommand;
            },
        }
    }

    return errors.ParseError.MissingCommand;
}

pub fn CommandParser(comptime spec: anytype) type {
    return struct {
        comptime {
            validateCommandParserSpec(spec);
        }

        const Self = @This();
        const Hooks = specHooks(spec);

        pub const Global = spec.global;
        pub const Command = commandUnion(spec.commands);

        pub const Result = struct {
            global: Global,
            command: Command,
            command_name: []const u8,
            command_index: usize,
            positionals: []const []const u8,
        };

        pub fn parse(args: []const []const u8, positionals_buf: [][]const u8) errors.ParseError!Result {
            var global = Global{};
            var arg_scanner = scanner.ArgScanner.init(args, 0);
            var pos_idx: usize = 0;
            const found = try parseCommandIn(Global, void, Hooks, spec.commands, &global, null, &arg_scanner, positionals_buf, &pos_idx);
            return .{
                .global = global,
                .command = found.command,
                .command_name = found.command_name,
                .command_index = found.command_index,
                .positionals = positionals_buf[0..pos_idx],
            };
        }

        pub fn printUsage(writer: anytype) void {
            if (@hasField(@TypeOf(spec), "name")) {
                writer.print("Usage: {s} <command> [options]\n\n", .{spec.name}) catch return;
            }
            writer.writeAll("Commands:\n") catch return;
            inline for (@typeInfo(@TypeOf(spec.commands)).@"struct".field_names) |field_name| {
                writer.writeAll("  ") catch return;
                writeKebab(writer, field_name) catch return;
                writer.writeAll("\n") catch return;
            }
            writer.writeAll("\nGlobal options:\n") catch return;
            printFields(Global, Hooks, writer);
        }

        pub fn printCommandUsage(comptime tag: std.meta.Tag(Command), writer: anytype) void {
            const command_spec = @field(spec.commands, @tagName(tag));
            printFields(commandSpecOptions(command_spec), Hooks, writer);
        }
    };
}

fn writeKebab(writer: anytype, name: []const u8) !void {
    for (name) |c| try writer.writeByte(if (c == '_') '-' else c);
}

fn printFields(comptime T: type, comptime Hooks: type, writer: anytype) void {
    inline for (comptime options.leaves(T, Hooks)) |leaf| {
        const FieldType = options.LeafType(leaf);
        const short = comptime options.leafShort(leaf);
        const help: ?[]const u8 = comptime if (options.hasMeta(leaf.Owner, leaf.field, "help"))
            options.metaValue(leaf.Owner, leaf.field, "help")
        else
            null;
        const type_name = comptime typeName(FieldType, Hooks);
        const takes_value = comptime !options.isFlagType(FieldType);

        writer.writeAll("  ") catch return;

        if (short) |s| {
            writer.print("-{c}, ", .{s}) catch return;
        } else {
            writer.writeAll("    ") catch return;
        }

        writer.writeAll("--") catch return;
        writeKebab(writer, leaf.name) catch return;

        if (takes_value) {
            writer.print(" <{s}>", .{type_name}) catch return;
        }

        const name_len = leaf.name.len + 2 + (if (takes_value) type_name.len + 3 else 0);
        const pad = if (name_len < 24) 24 - name_len else 1;
        writer.writeAll(spaces[0..pad]) catch return;

        if (help) |h| {
            writer.writeAll(h) catch return;
        }

        if (comptime options.leafDefault(T, leaf)) |def| {
            if (FieldType == bool or options.isCustomScalar(FieldType, Hooks)) {
                // skip
            } else if (FieldType == []const u8) {
                writer.print(" (default: {s})", .{def}) catch return;
            } else if (@typeInfo(FieldType) == .optional) {
                // skip
            } else if (@typeInfo(FieldType) == .int or @typeInfo(FieldType) == .float) {
                writer.print(" (default: {d})", .{def}) catch return;
            } else if (@typeInfo(FieldType) == .@"enum") {
                writer.print(" (default: {s})", .{@tagName(def)}) catch return;
            }
        }

        writer.writeAll("\n") catch return;
    }
}

// ============ Tests ============

fn parseNoPositionals(comptime T: type, opts: *T, args: []const []const u8) errors.ParseError!void {
    var positionals: [0][]const u8 = .{};
    _ = try parse(T, opts, args, &positionals);
}

test "parse basic options" {
    const Opts = struct {
        name: []const u8 = "default",
        count: u32 = 0,
        verbose: bool = false,

        pub const meta = .{
            .name = .{ .short = 'n', .help = "Name" },
            .count = .{ .short = 'c', .help = "Count" },
            .verbose = .{ .short = 'v', .help = "Verbose" },
        };
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "-n", "foo", "-c", "42", "-v" });

    try std.testing.expectEqualStrings("foo", opts.name);
    try std.testing.expectEqual(@as(u32, 42), opts.count);
    try std.testing.expect(opts.verbose);
}

test "parse long options" {
    const Opts = struct {
        input_port: u16 = 5600,
        output_addr: []const u8 = "127.0.0.1",
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "--input-port", "1234", "--output-addr=192.168.1.1" });

    try std.testing.expectEqual(@as(u16, 1234), opts.input_port);
    try std.testing.expectEqualStrings("192.168.1.1", opts.output_addr);
}

test "parse returns positional args" {
    const Opts = struct {
        verbose: bool = false,

        pub const meta = .{ .verbose = .{ .short = 'v' } };
    };

    var opts = Opts{};
    var positionals: [256][]const u8 = undefined;
    const rest = try parse(Opts, &opts, &.{ "-v", "file1", "file2" }, &positionals);

    try std.testing.expect(opts.verbose);
    try std.testing.expectEqual(@as(usize, 2), rest.len);
    try std.testing.expectEqualStrings("file1", rest[0]);
}

test "positionals use caller-owned storage" {
    const Opts = struct {
        verbose: bool = false,
    };

    var first_opts = Opts{};
    var first_buf: [2][]const u8 = undefined;
    const first = try parse(Opts, &first_opts, &.{ "one", "two" }, &first_buf);

    var second_opts = Opts{};
    var second_buf: [1][]const u8 = undefined;
    _ = try parse(Opts, &second_opts, &.{"other"}, &second_buf);

    try std.testing.expectEqualStrings("one", first[0]);
    try std.testing.expectEqualStrings("two", first[1]);

    var too_small_opts = Opts{};
    var too_small: [1][]const u8 = undefined;
    try std.testing.expectError(errors.ParseError.TooManyPositionals, parse(Opts, &too_small_opts, &.{ "one", "two" }, &too_small));
}

test "help flag returns error" {
    const Opts = struct {
        name: []const u8 = "x",
    };

    var opts = Opts{};
    const result = parseNoPositionals(Opts, &opts, &.{"--help"});
    try std.testing.expectError(errors.ParseError.Help, result);
}

test "printUsage output" {
    const Opts = struct {
        replace: []const u8 = "",
        context: u8 = 2,
        dry_run: bool = false,

        pub const meta = .{
            .replace = .{ .short = 'r', .help = "Replacement string" },
            .context = .{ .short = 'C', .help = "Lines of context" },
            .dry_run = .{ .short = 'n', .help = "Preview changes" },
        };
        pub const about = .{ .name = "zg", .desc = "Fast search and replace" };
    };

    var buf: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    printUsage(Opts, &writer);
    const output = writer.buffered();

    try std.testing.expect(std.mem.indexOf(u8, output, "zg - Fast search and replace") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "-r, --replace") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "(default: 2)") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--dry-run") != null);
}

test "printUsage reflects field types and defaults" {
    const Opts = struct {
        label: []const u8 = "sample",
        mode: enum { fast, slow } = .fast,
        limit: ?u32 = null,
        enabled: ?bool = null,
        exclude: Multi([]const u8, 2) = .{},
        count: u16,
    };

    var buf: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    printUsage(Opts, &writer);
    const output = writer.buffered();

    try std.testing.expect(std.mem.indexOf(u8, output, "--label <str>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "(default: sample)") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--mode <enum>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "(default: fast)") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--limit <u32>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--exclude <str>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--count <u16>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "(default: null)") == null);
}

test "CommandParser usage output" {
    const Global = struct {
        verbose: bool = false,
        pub const meta = .{ .verbose = .{ .short = 'v', .help = "Verbose output" } };
    };
    const Build = struct { jobs: u8 = 1 };
    const Service = struct { name: []const u8 = "default" };
    const Cli = CommandParser(.{
        .name = "myapp",
        .global = Global,
        .commands = .{
            .build = Build,
            .service = .{
                .options = Service,
                .commands = .{ .status = struct {} },
            },
        },
    });

    var buf: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    Cli.printUsage(&writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "Usage: myapp <command> [options]") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "  build\n  service\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "-v, --verbose") != null);

    writer = std.Io.Writer.fixed(&buf);
    Cli.printCommandUsage(.build, &writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "--jobs <u8>") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "(default: 1)") != null);

    writer = std.Io.Writer.fixed(&buf);
    Cli.printCommandUsage(.service, &writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "--name <str>") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "(default: default)") != null);
}

test "optional field" {
    const Opts = struct {
        config: ?[]const u8 = null,
        limit: ?u32 = null,
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "--config", "foo.toml", "--limit", "100" });

    try std.testing.expectEqualStrings("foo.toml", opts.config.?);
    try std.testing.expectEqual(@as(u32, 100), opts.limit.?);
}

test "enum field" {
    const Mode = enum { fast, slow, auto };
    const Opts = struct {
        mode: Mode = .auto,
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "--mode", "fast" });

    try std.testing.expectEqual(Mode.fast, opts.mode);
}

test "required values may start with dash" {
    const Opts = struct {
        offset: i8 = 0,
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "--offset", "-1" });

    try std.testing.expectEqual(@as(i8, -1), opts.offset);
}

test "CommandParser finds command after valued global option" {
    const Global = struct {
        service: []const u8 = "default",
        verbose: bool = false,

        pub const meta = .{
            .service = .{ .short = 's', .help = "Service" },
            .verbose = .{ .short = 'v', .help = "Verbose" },
        };
    };
    const Restart = struct {
        force: bool = false,

        pub const meta = .{ .force = .{ .short = 'f', .help = "Force" } };
    };
    const Status = struct {};

    const Cli = CommandParser(.{
        .name = "zctl",
        .global = Global,
        .commands = .{
            .restart = Restart,
            .status = Status,
        },
    });

    var positionals: [256][]const u8 = undefined;
    const parsed = try Cli.parse(&.{ "--service", "cam", "restart", "--force", "pos" }, &positionals);
    try std.testing.expectEqualStrings("cam", parsed.global.service);
    try std.testing.expectEqualStrings("restart", parsed.command_name);
    try std.testing.expectEqual(@as(usize, 2), parsed.command_index);
    switch (parsed.command) {
        .restart => |restart| try std.testing.expect(restart.force),
        else => return error.TestExpectedEqual,
    }
    try std.testing.expectEqual(@as(usize, 1), parsed.positionals.len);
    try std.testing.expectEqualStrings("pos", parsed.positionals[0]);

    const combined = try Cli.parse(&.{ "restart", "-vf" }, &positionals);
    try std.testing.expect(combined.global.verbose);
    try std.testing.expect(combined.command.restart.force);

    const stopped = try Cli.parse(&.{ "restart", "--", "--force", "pos" }, &positionals);
    try std.testing.expect(!stopped.command.restart.force);
    try std.testing.expectEqual(@as(usize, 2), stopped.positionals.len);
    try std.testing.expectEqualStrings("--force", stopped.positionals[0]);
    try std.testing.expectEqualStrings("pos", stopped.positionals[1]);

    try std.testing.expectError(errors.ParseError.MissingCommand, Cli.parse(&.{ "--", "restart" }, &positionals));
    try std.testing.expectError(errors.ParseError.Help, Cli.parse(&.{"--help"}, &positionals));
}

test "CommandParser supports nested command groups" {
    const Global = struct {
        verbose: bool = false,
        pub const meta = .{ .verbose = .{ .short = 'v' } };
    };
    const Service = struct {
        name: []const u8 = "default",
        pub const meta = .{ .name = .{ .short = 'n' } };
    };
    const Restart = struct {
        force: bool = false,
        pub const meta = .{ .force = .{ .short = 'f' } };
    };
    const Status = struct {};

    const Cli = CommandParser(.{
        .name = "app",
        .global = Global,
        .commands = .{
            .service = .{
                .options = Service,
                .commands = .{
                    .restart = Restart,
                    .status = Status,
                },
            },
        },
    });

    var positionals: [256][]const u8 = undefined;
    const parsed = try Cli.parse(&.{ "--verbose", "service", "--name", "cam", "restart", "--force", "pos1" }, &positionals);
    try std.testing.expect(parsed.global.verbose);
    try std.testing.expectEqualStrings("service", parsed.command_name);
    try std.testing.expectEqual(@as(usize, 1), parsed.command_index);
    switch (parsed.command) {
        .service => |service| {
            try std.testing.expectEqualStrings("cam", service.options.name);
            try std.testing.expectEqualStrings("restart", service.command_name);
            try std.testing.expectEqual(@as(usize, 4), service.command_index);
            switch (service.command) {
                .restart => |restart| try std.testing.expect(restart.force),
                else => return error.TestExpectedEqual,
            }
        },
    }
    try std.testing.expectEqual(@as(usize, 1), parsed.positionals.len);
    try std.testing.expectEqualStrings("pos1", parsed.positionals[0]);

    try std.testing.expectError(errors.ParseError.MissingCommand, Cli.parse(&.{ "service", "--", "restart" }, &positionals));
    try std.testing.expectError(errors.ParseError.UnknownOption, Cli.parse(&.{ "service", "--force", "restart" }, &positionals));
    try std.testing.expectError(errors.ParseError.UnknownOption, Cli.parse(&.{ "service", "restart", "--name", "cam" }, &positionals));
}

test "CommandParser rejects command options before the command name" {
    const Global = struct {};
    const Restart = struct {
        force: bool = false,
        pub const meta = .{ .force = .{ .short = 'f' } };
    };
    const Cli = CommandParser(.{
        .global = Global,
        .commands = .{ .restart = Restart },
    });

    var positionals: [256][]const u8 = undefined;
    try std.testing.expectError(errors.ParseError.UnknownOption, Cli.parse(&.{ "--force", "restart" }, &positionals));
    try std.testing.expectError(errors.ParseError.UnknownOption, Cli.parse(&.{ "-f", "restart" }, &positionals));
}

test "CommandParser allows sibling commands to reuse option spelling" {
    const Global = struct {};
    const Build = struct {
        output: []const u8 = "",
        pub const meta = .{ .output = .{ .short = 'x' } };
    };
    const Status = struct {
        execute: bool = false,
        pub const meta = .{ .execute = .{ .short = 'x' } };
    };
    const Cli = CommandParser(.{
        .global = Global,
        .commands = .{
            .build = Build,
            .status = Status,
        },
    });

    var positionals: [256][]const u8 = undefined;
    const build = try Cli.parse(&.{ "build", "-x", "zig-out" }, &positionals);
    try std.testing.expectEqualStrings("zig-out", build.command.build.output);

    const status = try Cli.parse(&.{ "status", "-x" }, &positionals);
    try std.testing.expect(status.command.status.execute);
}

test "repeatable option appends" {
    const Opts = struct {
        exclude: Multi([]const u8, 8) = .{},

        pub const meta = .{ .exclude = .{ .short = 'x', .help = "Exclude" } };
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "-x", "log", "-x", "pyc" });

    const got = opts.exclude.constSlice();
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("log", got[0]);
    try std.testing.expectEqualStrings("pyc", got[1]);
}

test "repeatable option overflow reports TooManyValues" {
    const Opts = struct {
        exclude: Multi([]const u8, 1) = .{},
    };

    var opts = Opts{};
    try std.testing.expectError(errors.ParseError.TooManyValues, parseNoPositionals(Opts, &opts, &.{ "--exclude", "log", "--exclude", "pyc" }));
}

test "trailing options after positionals" {
    const Opts = struct {
        sudo: bool = false,
        restart: []const u8 = "",
    };

    var opts = Opts{};
    var positionals: [256][]const u8 = undefined;
    // ship --sudo zig-out/bin/wizig:/usr/bin/wizig ygs --restart 'sudo systemctl restart wizig'
    const rest = try parse(Opts, &opts, &.{ "--sudo", "src:dst", "ygs", "--restart", "cmd" }, &positionals);

    try std.testing.expect(opts.sudo);
    try std.testing.expectEqualStrings("cmd", opts.restart); // parsed even after positional
    try std.testing.expectEqual(@as(usize, 2), rest.len);
    try std.testing.expectEqualStrings("src:dst", rest[0]);
    try std.testing.expectEqualStrings("ygs", rest[1]);
}

test "double dash stops option parsing" {
    const Opts = struct {
        verbose: bool = false,
        pub const meta = .{ .verbose = .{ .short = 'v' } };
    };

    var opts = Opts{};
    var positionals: [256][]const u8 = undefined;
    const rest = try parse(Opts, &opts, &.{ "-v", "--", "-not-an-option", "file" }, &positionals);

    try std.testing.expect(opts.verbose);
    try std.testing.expectEqual(@as(usize, 2), rest.len);
    try std.testing.expectEqualStrings("-not-an-option", rest[0]);
    try std.testing.expectEqualStrings("file", rest[1]);
}

test "negated bool with --no-*" {
    const Opts = struct {
        verbose: bool = true,
        debug: bool = false,
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "--no-verbose", "--debug" });

    try std.testing.expect(!opts.verbose);
    try std.testing.expect(opts.debug);
}

test "negated optional with --no-*" {
    const Opts = struct {
        config: ?[]const u8 = "default.conf",
        limit: ?u32 = 100,
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "--no-config", "--no-limit" });

    try std.testing.expectEqual(@as(?[]const u8, null), opts.config);
    try std.testing.expectEqual(@as(?u32, null), opts.limit);
}

test "negated options do not consume following positionals or commands" {
    const Opts = struct {
        config: ?[]const u8 = "default.conf",
    };

    var opts = Opts{};
    var positionals: [256][]const u8 = undefined;
    const rest = try parse(Opts, &opts, &.{ "--no-config", "file" }, &positionals);

    try std.testing.expectEqual(@as(?[]const u8, null), opts.config);
    try std.testing.expectEqual(@as(usize, 1), rest.len);
    try std.testing.expectEqualStrings("file", rest[0]);

    const Global = struct {
        config: ?[]const u8 = "default.conf",
    };
    const Run = struct {};
    const Cli = CommandParser(.{
        .global = Global,
        .commands = .{ .run = Run },
    });

    var command_positionals: [256][]const u8 = undefined;
    const parsed = try Cli.parse(&.{ "--no-config", "run" }, &command_positionals);
    try std.testing.expectEqual(@as(?[]const u8, null), parsed.global.config);
    try std.testing.expectEqualStrings("run", parsed.command_name);
}

test "negated with no_value in meta" {
    const Compress = enum { off, on, auto };
    const Opts = struct {
        compress: Compress = .auto,

        pub const meta = .{
            .compress = .{ .no_value = .off },
        };
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{"--no-compress"});

    try std.testing.expectEqual(Compress.off, opts.compress);
}

test "flag_value for value-optional flags" {
    const Compress = enum { off, on, auto };
    const Opts = struct {
        compress: Compress = .auto,

        pub const meta = .{
            .compress = .{ .flag_value = .on },
        };
    };

    // --compress alone uses flag_value
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{"--compress"});
        try std.testing.expectEqual(Compress.on, opts.compress);
    }

    // --compress=auto still parses the value
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{"--compress=off"});
        try std.testing.expectEqual(Compress.off, opts.compress);
    }
}

test "flag_value and no_value together" {
    const Compress = enum { off, on, auto };
    const Opts = struct {
        compress: Compress = .auto,

        pub const meta = .{
            .compress = .{ .flag_value = .on, .no_value = .off },
        };
    };

    // --compress → .on
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{"--compress"});
        try std.testing.expectEqual(Compress.on, opts.compress);
    }

    // --no-compress → .off
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{"--no-compress"});
        try std.testing.expectEqual(Compress.off, opts.compress);
    }

    // --compress=auto → .auto
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{"--compress=auto"});
        try std.testing.expectEqual(Compress.auto, opts.compress);
    }
}

test "flag_value before command does not consume command name" {
    const Compress = enum { off, on, auto };
    const Global = struct {
        compress: Compress = .auto,

        pub const meta = .{
            .compress = .{ .flag_value = .on },
        };
    };
    const Run = struct {};
    const Cli = CommandParser(.{
        .global = Global,
        .commands = .{ .run = Run },
    });

    var positionals: [2][]const u8 = undefined;
    const parsed = try Cli.parse(&.{ "--compress", "run" }, &positionals);

    try std.testing.expectEqual(Compress.on, parsed.global.compress);
    try std.testing.expectEqualStrings("run", parsed.command_name);
}

test "flag_value followed by other flags" {
    const Compress = enum { off, on, auto };
    const Opts = struct {
        compress: Compress = .auto,
        verbose: bool = false,
        level: u8 = 1,

        pub const meta = .{
            .compress = .{ .short = 'c', .flag_value = .on },
            .verbose = .{ .short = 'v' },
        };
    };

    // --compress followed by --verbose (not consumed as value)
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{ "--compress", "--verbose" });
        try std.testing.expectEqual(Compress.on, opts.compress);
        try std.testing.expect(opts.verbose);
    }

    // --compress followed by -v (not consumed as value)
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{ "--compress", "-v" });
        try std.testing.expectEqual(Compress.on, opts.compress);
        try std.testing.expect(opts.verbose);
    }

    // --compress followed by positional (not consumed as value)
    {
        var opts = Opts{};
        var positionals: [2][]const u8 = undefined;
        const rest = try parse(Opts, &opts, &.{ "--compress", "file" }, &positionals);
        try std.testing.expectEqual(Compress.on, opts.compress);
        try std.testing.expectEqual(@as(usize, 1), rest.len);
        try std.testing.expectEqualStrings("file", rest[0]);
    }

    // -c followed by positional (not consumed as value)
    {
        var opts = Opts{};
        var positionals: [2][]const u8 = undefined;
        const rest = try parse(Opts, &opts, &.{ "-c", "file" }, &positionals);
        try std.testing.expectEqual(Compress.on, opts.compress);
        try std.testing.expectEqual(@as(usize, 1), rest.len);
        try std.testing.expectEqualStrings("file", rest[0]);
    }

    // Optional values are still accepted inline
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{"-coff"});
        try std.testing.expectEqual(Compress.off, opts.compress);
    }

    // --compress at end of args
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{"--compress"});
        try std.testing.expectEqual(Compress.on, opts.compress);
    }

    // --level still requires value (no flag_value)
    {
        var opts = Opts{};
        const result = parseNoPositionals(Opts, &opts, &.{"--level"});
        try std.testing.expectError(errors.ParseError.MissingValue, result);
    }
}

test "custom parse function" {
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

    // Valid octal
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{ "--chmod", "644" });
        try std.testing.expectEqual(@as(?u16, 0o644), opts.chmod);
    }

    // Another valid octal
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{ "--chmod", "755" });
        try std.testing.expectEqual(@as(?u16, 0o755), opts.chmod);
    }

    // Invalid octal (has 8 and 9)
    {
        var opts = Opts{};
        const result = parseNoPositionals(Opts, &opts, &.{ "--chmod", "899" });
        try std.testing.expectError(errors.ParseError.InvalidValue, result);
    }
}

test "custom parse function returning error union" {
    const Opts = struct {
        port: u16 = 8080,

        pub const meta = .{
            .port = .{
                .parse = struct {
                    fn p(val: []const u8) error{InvalidPort}!u16 {
                        const n = std.fmt.parseInt(u16, val, 10) catch return error.InvalidPort;
                        if (n < 1024) return error.InvalidPort; // reject privileged ports
                        return n;
                    }
                }.p,
            },
        };
    };

    // Valid port
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{ "--port", "3000" });
        try std.testing.expectEqual(@as(u16, 3000), opts.port);
    }

    // Invalid (privileged port)
    {
        var opts = Opts{};
        const result = parseNoPositionals(Opts, &opts, &.{ "--port", "80" });
        try std.testing.expectError(errors.ParseError.InvalidValue, result);
    }
}

test "hyphenated positional not treated as option" {
    const Opts = struct {
        exclude: []const u8 = "",
        verbose: bool = false,

        pub const meta = .{
            .exclude = .{ .short = 'e', .help = "Exclude pattern" },
            .verbose = .{ .short = 'v', .help = "Verbose" },
        };
    };

    // "metabase-enterprise" contains "-e" but shouldn't trigger the -e short option
    {
        var opts = Opts{};
        var positionals: [256][]const u8 = undefined;
        const rest = try parse(Opts, &opts, &.{"metabase-enterprise"}, &positionals);
        try std.testing.expectEqualStrings("", opts.exclude); // -e not triggered
        try std.testing.expectEqual(@as(usize, 1), rest.len);
        try std.testing.expectEqualStrings("metabase-enterprise", rest[0]);
    }

    // Same with other options present
    {
        var opts = Opts{};
        var positionals: [256][]const u8 = undefined;
        const rest = try parse(Opts, &opts, &.{ "-v", "metabase-enterprise" }, &positionals);
        try std.testing.expect(opts.verbose);
        try std.testing.expectEqualStrings("", opts.exclude);
        try std.testing.expectEqual(@as(usize, 1), rest.len);
        try std.testing.expectEqualStrings("metabase-enterprise", rest[0]);
    }

    // Actual -e flag still works
    {
        var opts = Opts{};
        var positionals: [256][]const u8 = undefined;
        const rest = try parse(Opts, &opts, &.{ "-e", "pattern", "metabase-enterprise" }, &positionals);
        try std.testing.expectEqualStrings("pattern", opts.exclude);
        try std.testing.expectEqual(@as(usize, 1), rest.len);
        try std.testing.expectEqualStrings("metabase-enterprise", rest[0]);
    }
}

test "custom parse with --no-* still works" {
    const Opts = struct {
        chmod: ?u16 = 0o755,

        pub const meta = .{
            .chmod = .{
                .parse = struct {
                    fn p(val: []const u8) ?u16 {
                        return std.fmt.parseInt(u16, val, 8) catch null;
                    }
                }.p,
            },
        };
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{"--no-chmod"});
    try std.testing.expectEqual(@as(?u16, null), opts.chmod);
}

test "combined short flags GNU-style" {
    const Opts = struct {
        verbose: bool = false,
        debug: bool = false,
        force: bool = false,
        name: []const u8 = "default",
        count: u32 = 0,

        pub const meta = .{
            .verbose = .{ .short = 'v' },
            .debug = .{ .short = 'd' },
            .force = .{ .short = 'f' },
            .name = .{ .short = 'n' },
            .count = .{ .short = 'c' },
        };
    };

    // Combined bool flags: -vdf
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{"-vdf"});
        try std.testing.expect(opts.verbose);
        try std.testing.expect(opts.debug);
        try std.testing.expect(opts.force);
    }

    // Combined bools followed by value option: -vdn hello
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{ "-vdn", "hello" });
        try std.testing.expect(opts.verbose);
        try std.testing.expect(opts.debug);
        try std.testing.expectEqualStrings("hello", opts.name);
    }

    // Combined bools with inline value: -vdnhello
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{"-vdnhello"});
        try std.testing.expect(opts.verbose);
        try std.testing.expect(opts.debug);
        try std.testing.expectEqualStrings("hello", opts.name);
    }

    // Value option first consumes rest: -nfoo (name="foo", not -n -f -o -o)
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{"-nfoo"});
        try std.testing.expect(!opts.force); // -f not triggered
        try std.testing.expectEqualStrings("foo", opts.name);
    }

    // Combined with positionals
    {
        var opts = Opts{};
        var positionals: [256][]const u8 = undefined;
        const rest = try parse(Opts, &opts, &.{ "-vf", "file1", "file2" }, &positionals);
        try std.testing.expect(opts.verbose);
        try std.testing.expect(opts.force);
        try std.testing.expectEqual(@as(usize, 2), rest.len);
        try std.testing.expectEqualStrings("file1", rest[0]);
    }

    // Single short flag still works
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{"-v"});
        try std.testing.expect(opts.verbose);
        try std.testing.expect(!opts.debug);
    }
}

test "nested structs become prefixed options" {
    const Thermal = struct {
        bitrate: u32 = 2000,
        orient: enum { none, rot180 } = .none,
        enabled: bool = false,

        pub const meta = .{
            .bitrate = .{ .short = 'b', .help = "Thermal bitrate" },
        };
    };
    const Stream = struct {
        thermal: Thermal = .{},
        day_fps: u32 = 30,
    };
    const Opts = struct {
        stream: Stream = .{},
        verbose: bool = false,
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "--stream-thermal-bitrate", "4000", "--stream-thermal-orient=rot180", "--stream-thermal-enabled", "--stream-day-fps", "60" });
    try std.testing.expectEqual(@as(u32, 4000), opts.stream.thermal.bitrate);
    try std.testing.expectEqual(.rot180, opts.stream.thermal.orient);
    try std.testing.expect(opts.stream.thermal.enabled);
    try std.testing.expectEqual(@as(u32, 60), opts.stream.day_fps);

    try parseNoPositionals(Opts, &opts, &.{ "-b", "1", "--no-stream-thermal-enabled" });
    try std.testing.expectEqual(@as(u32, 1), opts.stream.thermal.bitrate);
    try std.testing.expect(!opts.stream.thermal.enabled);

    try std.testing.expectError(errors.ParseError.UnknownOption, parseNoPositionals(Opts, &opts, &.{ "--stream", "x" }));
    try std.testing.expectError(errors.ParseError.UnknownOption, parseNoPositionals(Opts, &opts, &.{ "--thermal-bitrate", "1" }));
}

test "float options" {
    const Rs = struct {
        readout_ms: f32 = 16.7,
        yaw_sign: f64 = 1.0,
    };
    const Opts = struct {
        rs: Rs = .{},
        tele_optical_scale: f32 = 1.0,
        gain: ?f32 = null,
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "--rs-readout-ms", "8.5", "--rs-yaw-sign", "-1", "--tele-optical-scale=2.25", "--gain", "3e-1" });
    try std.testing.expectEqual(@as(f32, 8.5), opts.rs.readout_ms);
    try std.testing.expectEqual(@as(f64, -1), opts.rs.yaw_sign);
    try std.testing.expectEqual(@as(f32, 2.25), opts.tele_optical_scale);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), opts.gain.?, 1e-6);
    try std.testing.expectError(errors.ParseError.InvalidValue, parseNoPositionals(Opts, &opts, &.{ "--tele-optical-scale", "big" }));
}

test "enum values accept kebab spelling" {
    const Opts = struct { mode: enum { low_power, high } = .high };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "--mode", "low-power" });
    try std.testing.expectEqual(.low_power, opts.mode);
    try parseNoPositionals(Opts, &opts, &.{ "--mode", "high" });
    try parseNoPositionals(Opts, &opts, &.{ "--mode", "low_power" });
    try std.testing.expectEqual(.low_power, opts.mode);
}

const TestOrientation = enum { none, rot90, rot270 };
const TestEndpoint = struct { host: []const u8, port: u16 };

const TestHooks = struct {
    pub fn isScalar(comptime T: type) bool {
        return T == TestEndpoint;
    }

    pub fn decodeScalar(comptime T: type, text: []const u8) error{BadValue}!?T {
        if (T == TestEndpoint) {
            const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return error.BadValue;
            const port = std.fmt.parseInt(u16, text[colon + 1 ..], 10) catch return error.BadValue;
            return .{ .host = text[0..colon], .port = port };
        }
        if (T == TestOrientation) {
            if (std.mem.eql(u8, text, "90") or std.mem.eql(u8, text, "cw90")) return .rot90;
            if (std.mem.eql(u8, text, "270")) return .rot270;
            return null; // fall back to tag names
        }
        return null;
    }
};

test "custom scalar hooks" {
    const Tracker = struct {
        dest: ?TestEndpoint = null,
        orient: TestOrientation = .none,
    };
    const Opts = struct {
        metadata_dest: TestEndpoint = .{ .host = "10.0.44.90", .port = 5603 },
        tracker: Tracker = .{},
        peers: Multi(TestEndpoint, 2) = .{},
        port: u16 = 0,
    };

    var opts = Opts{};
    try parseWithNoPositionals(Opts, TestHooks, &opts, &.{
        "--metadata-dest",  "1.2.3.4:99",
        "--tracker-dest",   "5.6.7.8:1",
        "--tracker-orient", "cw90",
        "--peers",          "a:1",
        "--peers=b:2",      "--port",
        "0x10",
    });
    try std.testing.expectEqualStrings("1.2.3.4", opts.metadata_dest.host);
    try std.testing.expectEqual(@as(u16, 99), opts.metadata_dest.port);
    try std.testing.expectEqual(@as(u16, 1), opts.tracker.dest.?.port);
    try std.testing.expectEqual(TestOrientation.rot90, opts.tracker.orient);
    try std.testing.expectEqual(@as(usize, 2), opts.peers.len);
    try std.testing.expectEqualStrings("b", opts.peers.constSlice()[1].host);
    try std.testing.expectEqual(@as(u16, 16), opts.port);

    try parseWithNoPositionals(Opts, TestHooks, &opts, &.{ "--tracker-orient", "rot270", "--no-tracker-dest" });
    try std.testing.expectEqual(TestOrientation.rot270, opts.tracker.orient);
    try std.testing.expectEqual(@as(?TestEndpoint, null), opts.tracker.dest);

    try std.testing.expectError(errors.ParseError.InvalidValue, parseWithNoPositionals(Opts, TestHooks, &opts, &.{ "--metadata-dest", "nope" }));
    try std.testing.expectError(errors.ParseError.InvalidValue, parseWithNoPositionals(Opts, TestHooks, &opts, &.{ "--tracker-orient", "sideways" }));

    // The same value rules are available outside argv parsing.
    try std.testing.expectEqual(TestOrientation.rot270, try parseValue(TestOrientation, TestHooks, "270"));
    try std.testing.expectEqual(@as(u16, 7), (try parseValue(TestEndpoint, TestHooks, "h:7")).port);
}

test "meta parse wins over hooks" {
    const Opts = struct {
        orient: TestOrientation = .none,

        pub const meta = .{
            .orient = .{ .parse = struct {
                fn p(_: []const u8) TestOrientation {
                    return .rot270;
                }
            }.p },
        };
    };

    var opts = Opts{};
    try parseWithNoPositionals(Opts, TestHooks, &opts, &.{ "--orient", "90" });
    try std.testing.expectEqual(TestOrientation.rot270, opts.orient);
}

test "printUsage flattens nested options with effective defaults" {
    const Rs = struct {
        readout_ms: f32 = 16.7,
        bands: bool = false,

        pub const meta = .{ .readout_ms = .{ .help = "Sensor readout" } };
    };
    const Opts = struct {
        rs: Rs = .{ .readout_ms = 8.5 },
        dest: TestEndpoint = .{ .host = "h", .port = 1 },
        count: u16,
    };

    var buf: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    printUsageWith(Opts, TestHooks, &writer);
    const output = writer.buffered();

    try std.testing.expect(std.mem.indexOf(u8, output, "--rs-readout-ms <f32>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Sensor readout (default: 8.5)") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--rs-bands ") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--dest <TestEndpoint>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--count <u16>") != null);
}

test "CommandParser supports nested options and hooks" {
    const Net = struct { dest: ?TestEndpoint = null };
    const Global = struct { net: Net = .{} };
    const Run = struct {
        scale: f32 = 1,
        pub const meta = .{ .scale = .{ .short = 's' } };
    };
    const Cli = CommandParser(.{
        .global = Global,
        .hooks = TestHooks,
        .commands = .{ .run = Run },
    });

    var positionals: [4][]const u8 = undefined;
    const parsed = try Cli.parse(&.{ "--net-dest", "h:5", "run", "-s", "0.5" }, &positionals);
    try std.testing.expectEqual(@as(u16, 5), parsed.global.net.dest.?.port);
    try std.testing.expectEqual(@as(f32, 0.5), parsed.command.run.scale);

    var buf: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    Cli.printUsage(&writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "--net-dest <TestEndpoint>") != null);
}

test "overlong option names do not match truncated names" {
    const Opts = struct { a: bool = false };
    var opts = Opts{};
    const long = "--" ++ @as([scanner.max_name_len + 1]u8, @splat('a'));
    try std.testing.expectError(errors.ParseError.UnknownOption, parseNoPositionals(Opts, &opts, &.{long}));
}

fn parseWithNoPositionals(comptime T: type, comptime Hooks: type, opts: *T, args: []const []const u8) errors.ParseError!void {
    var positionals: [0][]const u8 = .{};
    _ = try parseWith(T, Hooks, opts, args, &positionals);
}

test "meta parse returning error union of optional keeps null in optional field" {
    const Opts = struct {
        level: ?u8 = 3,

        pub const meta = .{
            .level = .{ .parse = struct {
                fn p(val: []const u8) error{Bad}!?u8 {
                    if (std.mem.eql(u8, val, "none")) return null;
                    return std.fmt.parseInt(u8, val, 10) catch error.Bad;
                }
            }.p },
        };
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "--level", "none" });
    try std.testing.expectEqual(@as(?u8, null), opts.level);
    try std.testing.expectError(errors.ParseError.InvalidValue, parseNoPositionals(Opts, &opts, &.{ "--level", "x" }));
}

test "exact enum tag wins over kebab match" {
    const E = enum { a_b, @"a-b" };
    const Opts = struct { e: E = .a_b };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "--e", "a-b" });
    try std.testing.expectEqual(E.@"a-b", opts.e);
    try parseNoPositionals(Opts, &opts, &.{ "--e", "a_b" });
    try std.testing.expectEqual(E.a_b, opts.e);
}

test "flags reject values" {
    const Opts = struct {
        verbose: bool = false,
        color: ?bool = null,
    };

    var opts = Opts{};
    try std.testing.expectError(errors.ParseError.InvalidValue, parseNoPositionals(Opts, &opts, &.{"--verbose=false"}));
    try std.testing.expectError(errors.ParseError.InvalidValue, parseNoPositionals(Opts, &opts, &.{"--verbose="}));
    try std.testing.expectError(errors.ParseError.InvalidValue, parseNoPositionals(Opts, &opts, &.{"--color=true"}));
    try std.testing.expect(!opts.verbose);
    try std.testing.expectEqual(@as(?bool, null), opts.color);
}

test "optional bool is a tri-state flag" {
    const Opts = struct {
        color: ?bool = null,
        pub const meta = .{ .color = .{ .short = 'c' } };
    };

    {
        var opts = Opts{};
        var positionals: [1][]const u8 = undefined;
        const rest = try parse(Opts, &opts, &.{ "--color", "file" }, &positionals);
        try std.testing.expectEqual(@as(?bool, true), opts.color);
        try std.testing.expectEqual(@as(usize, 1), rest.len);
    }
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{"-c"});
        try std.testing.expectEqual(@as(?bool, true), opts.color);
    }
    {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, &.{"--no-color"});
        try std.testing.expectEqual(@as(?bool, false), opts.color);
    }

    var buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    printUsage(Opts, &writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "-c, --color ") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "<") == null);
}

test "negation rejects inline values" {
    const Opts = struct {
        verbose: bool = true,
        config: ?[]const u8 = "a.conf",
    };

    var opts = Opts{};
    try std.testing.expectError(errors.ParseError.InvalidValue, parseNoPositionals(Opts, &opts, &.{"--no-verbose=x"}));
    try std.testing.expectError(errors.ParseError.InvalidValue, parseNoPositionals(Opts, &opts, &.{"--no-config="}));
    try std.testing.expect(opts.verbose);
    try std.testing.expectEqualStrings("a.conf", opts.config.?);
}

test "full option name wins over negation" {
    const Net = struct { no_delay: bool = false };
    const Opts = struct {
        no_cache: bool = false,
        no_proxy: []const u8 = "",
        net: Net = .{},
        port: u16 = 1,
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "--no-cache", "--no-proxy", "localhost", "--net-no-delay" });
    try std.testing.expect(opts.no_cache);
    try std.testing.expectEqualStrings("localhost", opts.no_proxy);
    try std.testing.expect(opts.net.no_delay);

    // `--no-no-cache` negates the `no_cache` flag itself.
    try parseNoPositionals(Opts, &opts, &.{"--no-no-cache"});
    try std.testing.expect(!opts.no_cache);

    // Only negatable options have a `--no-*` form.
    try std.testing.expectError(errors.ParseError.UnknownOption, parseNoPositionals(Opts, &opts, &.{"--no-port"}));
    try std.testing.expectError(errors.ParseError.UnknownOption, parseNoPositionals(Opts, &opts, &.{"--no-"}));
}

test "CommandParser negation resolves across visible scopes" {
    const Global = struct { cache: bool = true };
    const Run = struct { no_wait: bool = false };
    const Cli = CommandParser(.{
        .global = Global,
        .commands = .{ .run = Run },
    });

    var positionals: [1][]const u8 = undefined;
    const parsed = try Cli.parse(&.{ "run", "--no-cache", "--no-wait" }, &positionals);
    try std.testing.expect(!parsed.global.cache);
    try std.testing.expect(parsed.command.run.no_wait);
}

test "CommandParser usage prints kebab command names" {
    const Cli = CommandParser(.{
        .global = struct {},
        .commands = .{ .dry_run = struct {} },
    });

    var positionals: [1][]const u8 = undefined;
    _ = try Cli.parse(&.{"dry-run"}, &positionals);

    var buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    Cli.printUsage(&writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "  dry-run\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "dry_run") == null);
}
