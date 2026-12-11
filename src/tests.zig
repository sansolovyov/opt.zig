const std = @import("std");
const opt = @import("opt.zig");
const errors = @import("errors.zig");
const options = @import("options.zig");
const scanner = @import("scanner.zig");
const usage = @import("usage.zig");

const ParseError = opt.ParseError;
const Diagnostics = opt.Diagnostics;
const OptionName = opt.OptionName;
const NoHooks = opt.NoHooks;
const Multi = opt.Multi;
const parseValue = opt.parseValue;
const parse = opt.parse;
const parseWith = opt.parseWith;
const parseScopes = opt.parseScopes;
const parseScopesWith = opt.parseScopesWith;
const printUsage = opt.printUsage;
const printUsageWith = opt.printUsageWith;
const printUsageScopes = opt.printUsageScopes;
const printUsageScopesWith = opt.printUsageScopesWith;
const CommandParser = opt.CommandParser;

fn parseNoPositionals(comptime T: type, opts: *T, args: []const []const u8) errors.ParseError!void {
    var positionals: [0][]const u8 = .{};
    _ = try parse(T, opts, args, &positionals, null);
}

fn TestParsed(comptime Cli: type) type {
    return struct {
        global: Cli.Global,
        command: Cli.Command,
        command_name: []const u8,
        command_index: usize,
        positionals: []const []const u8,
    };
}

/// `Cli.parse` with a default-initialized global, returned alongside the result.
fn parseCli(comptime Cli: type, args: []const []const u8, positionals_buf: [][]const u8) errors.ParseError!TestParsed(Cli) {
    var global: Cli.Global = .{};
    const r = try Cli.parse(&global, args, positionals_buf, null);
    return .{ .global = global, .command = r.command, .command_name = r.command_name, .command_index = r.command_index, .positionals = r.positionals };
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
    const rest = try parse(Opts, &opts, &.{ "-v", "file1", "file2" }, &positionals, null);

    try std.testing.expect(opts.verbose);
    try std.testing.expectEqual(@as(usize, 2), rest.len);
    try std.testing.expectEqualStrings("file1", rest[0]);
}

test "empty positional arguments are preserved before and after double dash" {
    const Opts = struct {};
    var opts = Opts{};
    var positionals: [4][]const u8 = undefined;
    const rest = try parse(Opts, &opts, &.{ "", "file", "--", "", "" }, &positionals, null);

    try std.testing.expectEqual(@as(usize, 4), rest.len);
    try std.testing.expectEqualStrings("", rest[0]);
    try std.testing.expectEqualStrings("file", rest[1]);
    try std.testing.expectEqualStrings("", rest[2]);
    try std.testing.expectEqualStrings("", rest[3]);

    var diag: Diagnostics = .{};
    try std.testing.expectError(error.TooManyPositionals, parse(Opts, &opts, &.{ "--", "" }, positionals[0..0], &diag));
    try std.testing.expectEqual(@as(?usize, 1), diag.arg_index);
    try std.testing.expectEqualStrings("", diag.value.?);
}

test "empty option values are not missing values" {
    const Opts = struct {
        text: []const u8 = "default",
        count: u32 = 1,
        pub const meta = .{ .text = .{ .short = 't' } };
    };

    const cases = [_][]const []const u8{
        &.{ "--text", "" },
        &.{"--text="},
        &.{ "-t", "" },
    };
    for (cases) |args| {
        var opts = Opts{};
        try parseNoPositionals(Opts, &opts, args);
        try std.testing.expectEqualStrings("", opts.text);
    }

    var opts = Opts{};
    try std.testing.expectError(error.InvalidValue, parseNoPositionals(Opts, &opts, &.{ "--count", "" }));
}

test "positionals use caller-owned storage" {
    const Opts = struct {
        verbose: bool = false,
    };

    var first_opts = Opts{};
    var first_buf: [2][]const u8 = undefined;
    const first = try parse(Opts, &first_opts, &.{ "one", "two" }, &first_buf, null);

    var second_opts = Opts{};
    var second_buf: [1][]const u8 = undefined;
    _ = try parse(Opts, &second_opts, &.{"other"}, &second_buf, null);

    try std.testing.expectEqualStrings("one", first[0]);
    try std.testing.expectEqualStrings("two", first[1]);

    var too_small_opts = Opts{};
    var too_small: [1][]const u8 = undefined;
    try std.testing.expectError(errors.ParseError.TooManyPositionals, parse(Opts, &too_small_opts, &.{ "one", "two" }, &too_small, null));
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
    try printUsage(Opts, &writer);
    const output = writer.buffered();

    try std.testing.expect(std.mem.indexOf(u8, output, "zg - Fast search and replace") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "-r, --replace") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Replacement string\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "(default: )") == null);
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
    try printUsage(Opts, &writer);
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
    try Cli.printUsage(&.{}, &writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "Usage: myapp <command> [options]") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "  build\n  service\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "-v, --verbose") != null);

    writer = std.Io.Writer.fixed(&buf);
    try Cli.printUsage(&.{"build"}, &writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "--jobs <u8>") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "(default: 1)") != null);

    writer = std.Io.Writer.fixed(&buf);
    try Cli.printUsage(&.{"service"}, &writer);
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
    const parsed = try parseCli(Cli, &.{ "--service", "cam", "restart", "--force", "pos" }, &positionals);
    try std.testing.expectEqualStrings("cam", parsed.global.service);
    try std.testing.expectEqualStrings("restart", parsed.command_name);
    try std.testing.expectEqual(@as(usize, 2), parsed.command_index);
    switch (parsed.command) {
        .restart => |restart| try std.testing.expect(restart.force),
        else => return error.TestExpectedEqual,
    }
    try std.testing.expectEqual(@as(usize, 1), parsed.positionals.len);
    try std.testing.expectEqualStrings("pos", parsed.positionals[0]);

    const combined = try parseCli(Cli, &.{ "restart", "-vf" }, &positionals);
    try std.testing.expect(combined.global.verbose);
    try std.testing.expect(combined.command.restart.force);

    const stopped = try parseCli(Cli, &.{ "restart", "--", "--force", "pos" }, &positionals);
    try std.testing.expect(!stopped.command.restart.force);
    try std.testing.expectEqual(@as(usize, 2), stopped.positionals.len);
    try std.testing.expectEqualStrings("--force", stopped.positionals[0]);
    try std.testing.expectEqualStrings("pos", stopped.positionals[1]);

    try std.testing.expectError(errors.ParseError.MissingCommand, parseCli(Cli, &.{ "--", "restart" }, &positionals));
    try std.testing.expectError(errors.ParseError.Help, parseCli(Cli, &.{"--help"}, &positionals));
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
    const parsed = try parseCli(Cli, &.{ "--verbose", "service", "--name", "cam", "restart", "--force", "pos1" }, &positionals);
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

    try std.testing.expectError(errors.ParseError.MissingCommand, parseCli(Cli, &.{ "service", "--", "restart" }, &positionals));
    try std.testing.expectError(errors.ParseError.UnknownOption, parseCli(Cli, &.{ "service", "--force", "restart" }, &positionals));
    try std.testing.expectError(errors.ParseError.UnknownOption, parseCli(Cli, &.{ "service", "restart", "--name", "cam" }, &positionals));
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
    try std.testing.expectError(errors.ParseError.UnknownOption, parseCli(Cli, &.{ "--force", "restart" }, &positionals));
    try std.testing.expectError(errors.ParseError.UnknownOption, parseCli(Cli, &.{ "-f", "restart" }, &positionals));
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
    const build = try parseCli(Cli, &.{ "build", "-x", "zig-out" }, &positionals);
    try std.testing.expectEqualStrings("zig-out", build.command.build.output);

    const status = try parseCli(Cli, &.{ "status", "-x" }, &positionals);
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
    const rest = try parse(Opts, &opts, &.{ "--sudo", "src:dst", "ygs", "--restart", "cmd" }, &positionals, null);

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
    const rest = try parse(Opts, &opts, &.{ "-v", "--", "-not-an-option", "file" }, &positionals, null);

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
    const rest = try parse(Opts, &opts, &.{ "--no-config", "file" }, &positionals, null);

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
    const parsed = try parseCli(Cli, &.{ "--no-config", "run" }, &command_positionals);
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
    const parsed = try parseCli(Cli, &.{ "--compress", "run" }, &positionals);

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
        const rest = try parse(Opts, &opts, &.{ "--compress", "file" }, &positionals, null);
        try std.testing.expectEqual(Compress.on, opts.compress);
        try std.testing.expectEqual(@as(usize, 1), rest.len);
        try std.testing.expectEqualStrings("file", rest[0]);
    }

    // -c followed by positional (not consumed as value)
    {
        var opts = Opts{};
        var positionals: [2][]const u8 = undefined;
        const rest = try parse(Opts, &opts, &.{ "-c", "file" }, &positionals, null);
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
        const rest = try parse(Opts, &opts, &.{"metabase-enterprise"}, &positionals, null);
        try std.testing.expectEqualStrings("", opts.exclude); // -e not triggered
        try std.testing.expectEqual(@as(usize, 1), rest.len);
        try std.testing.expectEqualStrings("metabase-enterprise", rest[0]);
    }

    // Same with other options present
    {
        var opts = Opts{};
        var positionals: [256][]const u8 = undefined;
        const rest = try parse(Opts, &opts, &.{ "-v", "metabase-enterprise" }, &positionals, null);
        try std.testing.expect(opts.verbose);
        try std.testing.expectEqualStrings("", opts.exclude);
        try std.testing.expectEqual(@as(usize, 1), rest.len);
        try std.testing.expectEqualStrings("metabase-enterprise", rest[0]);
    }

    // Actual -e flag still works
    {
        var opts = Opts{};
        var positionals: [256][]const u8 = undefined;
        const rest = try parse(Opts, &opts, &.{ "-e", "pattern", "metabase-enterprise" }, &positionals, null);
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
        const rest = try parse(Opts, &opts, &.{ "-vf", "file1", "file2" }, &positionals, null);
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
    try printUsageWith(Opts, TestHooks, &writer);
    const output = writer.buffered();

    try std.testing.expect(std.mem.indexOf(u8, output, "--rs-readout-ms <f32>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Sensor readout (default: 8.5)") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--rs-bands\n") != null);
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
    const parsed = try parseCli(Cli, &.{ "--net-dest", "h:5", "run", "-s", "0.5" }, &positionals);
    try std.testing.expectEqual(@as(u16, 5), parsed.global.net.dest.?.port);
    try std.testing.expectEqual(@as(f32, 0.5), parsed.command.run.scale);

    var buf: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try Cli.printUsage(&.{}, &writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "--net-dest <TestEndpoint>") != null);
}

fn parseWithNoPositionals(comptime T: type, comptime Hooks: type, opts: *T, args: []const []const u8) errors.ParseError!void {
    var positionals: [0][]const u8 = .{};
    _ = try parseWith(T, Hooks, opts, args, &positionals, null);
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
        const rest = try parse(Opts, &opts, &.{ "--color", "file" }, &positionals, null);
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
    try printUsage(Opts, &writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "-c, --color\n") != null);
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
    const parsed = try parseCli(Cli, &.{ "run", "--no-cache", "--no-wait" }, &positionals);
    try std.testing.expect(!parsed.global.cache);
    try std.testing.expect(parsed.command.run.no_wait);
}

test "CommandParser usage prints kebab command names" {
    const Cli = CommandParser(.{
        .global = struct {},
        .commands = .{ .dry_run = struct {} },
    });

    var positionals: [1][]const u8 = undefined;
    _ = try parseCli(Cli, &.{"dry-run"}, &positionals);

    var buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try Cli.printUsage(&.{}, &writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "  dry-run\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "dry_run") == null);
}

test "Diagnostics point at the failing argument" {
    const Opts = struct {
        port: u16 = 0,
        verbose: bool = false,
        pub const meta = .{ .port = .{ .short = 'p' }, .verbose = .{ .short = 'v' } };
    };

    var diag: Diagnostics = .{};
    var opts = Opts{};
    var positionals: [1][]const u8 = undefined;
    var buf: [128]u8 = undefined;

    const Case = struct { args: []const []const u8, err: ParseError, index: ?usize, message: []const u8 };
    const cases = [_]Case{
        .{ .args = &.{ "-v", "--port", "big" }, .err = error.InvalidValue, .index = 1, .message = "invalid value 'big' for --port" },
        .{ .args = &.{ "-v", "-pbig" }, .err = error.InvalidValue, .index = 1, .message = "invalid value 'big' for -p" },
        .{ .args = &.{"--prot=1"}, .err = error.UnknownOption, .index = 0, .message = "unknown option --prot" },
        .{ .args = &.{"-vx"}, .err = error.UnknownOption, .index = 0, .message = "unknown option -x" },
        .{ .args = &.{"--port"}, .err = error.MissingValue, .index = 0, .message = "missing value for --port" },
        .{ .args = &.{"--verbose=yes"}, .err = error.InvalidValue, .index = 0, .message = "invalid value 'yes' for --verbose" },
        .{ .args = &.{ "a", "b" }, .err = error.TooManyPositionals, .index = 1, .message = "unexpected argument 'b'" },
    };
    for (cases) |case| {
        try std.testing.expectError(case.err, parse(Opts, &opts, case.args, &positionals, &diag));
        try std.testing.expectEqual(case.index, diag.arg_index);
        var writer = std.Io.Writer.fixed(&buf);
        try diag.write(case.err, &writer);
        try std.testing.expectEqualStrings(case.message, writer.buffered());
    }

    // A successful parse resets stale diagnostics.
    _ = try parse(Opts, &opts, &.{"-v"}, &positionals, &diag);
    try std.testing.expectEqual(@as(?usize, null), diag.arg_index);
}

test "help is resolved like any other option" {
    const Opts = struct {
        verbose: bool = false,
        pub const meta = .{ .verbose = .{ .short = 'v' } };
    };

    var opts = Opts{};
    try std.testing.expectError(errors.ParseError.Help, parseNoPositionals(Opts, &opts, &.{"-vh"}));
    try std.testing.expect(opts.verbose);
    try std.testing.expectError(errors.ParseError.Help, parseNoPositionals(Opts, &opts, &.{"--help"}));
}

const TestCli = CommandParser(.{
    .name = "ctl",
    .global = struct {
        verbose: bool = false,
        config: []const u8 = "default.conf",
        pub const meta = .{ .verbose = .{ .short = 'v', .help = "Verbose" } };
    },
    .commands = .{
        .build = struct {
            jobs: u8 = 1,
            pub const about = .{ .desc = "Build things" };
        },
        .service = .{
            .options = struct {
                name: []const u8 = "all",
                pub const about = .{ .desc = "Manage services" };
            },
            .commands = .{
                .restart = struct {
                    // Never visible together with `service --name`, so the spelling is free.
                    name: []const u8 = "",
                    pub const about = .{ .desc = "Restart a service" };
                },
            },
        },
    },
});

test "CommandParser parses into a pre-filled global" {
    var global: TestCli.Global = .{ .config = "from-file.conf" };
    var positionals: [1][]const u8 = undefined;
    const parsed = try TestCli.parse(&global, &.{ "-v", "build" }, &positionals, null);
    try std.testing.expect(global.verbose);
    try std.testing.expectEqualStrings("from-file.conf", global.config);
    try std.testing.expectEqual(@as(u8, 1), parsed.command.build.jobs);
}

test "CommandParser branch and child options are scoped separately" {
    var global: TestCli.Global = .{};
    var positionals: [1][]const u8 = undefined;
    const parsed = try TestCli.parse(&global, &.{ "service", "--name", "cam", "restart", "--name", "db" }, &positionals, null);
    try std.testing.expectEqualStrings("cam", parsed.command.service.options.name);
    try std.testing.expectEqualStrings("db", parsed.command.service.command.restart.name);
}

test "CommandParser help follows the command path" {
    var global: TestCli.Global = .{};
    var positionals: [1][]const u8 = undefined;
    var diag: Diagnostics = .{};
    var buf: [1024]u8 = undefined;

    try std.testing.expectError(error.Help, TestCli.parse(&global, &.{ "service", "restart", "-h" }, &positionals, &diag));
    try std.testing.expectEqual(@as(usize, 2), diag.commandPath().len);

    var writer = std.Io.Writer.fixed(&buf);
    try TestCli.printUsage(diag.commandPath(), &writer);
    const restart = writer.buffered();
    try std.testing.expect(std.mem.startsWith(u8, restart, "Usage: ctl service restart [options]\n\nRestart a service\n"));
    try std.testing.expect(std.mem.indexOf(u8, restart, "Options:\n      --name <str>") != null);
    try std.testing.expect(std.mem.indexOf(u8, restart, "Global options:\n  -v, --verbose") != null);
    try std.testing.expect(std.mem.indexOf(u8, restart, "-h, --help") != null);

    writer = std.Io.Writer.fixed(&buf);
    try TestCli.printUsage(&.{}, &writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "Commands:\n  build    Build things\n  service  Manage services\n") != null);

    writer = std.Io.Writer.fixed(&buf);
    try TestCli.printUsage(&.{"service"}, &writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "Usage: ctl service <command> [options]") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "  restart  Restart a service\n") != null);

    try std.testing.expectError(error.UnknownCommand, TestCli.printUsage(&.{"nope"}, &writer));
    try std.testing.expectError(error.UnknownCommand, TestCli.printUsage(&.{ "build", "x" }, &writer));
}

test "CommandParser diagnostics name the unknown command" {
    var global: TestCli.Global = .{};
    var positionals: [1][]const u8 = undefined;
    var diag: Diagnostics = .{};
    try std.testing.expectError(error.UnknownCommand, TestCli.parse(&global, &.{ "-v", "deploy" }, &positionals, &diag));
    try std.testing.expectEqual(@as(?usize, 1), diag.arg_index);
    try std.testing.expectEqualStrings("deploy", diag.value.?);
    try std.testing.expectError(error.MissingCommand, TestCli.parse(&global, &.{"-v"}, &positionals, &diag));
    try std.testing.expectEqual(@as(?usize, null), diag.arg_index);
}

test "help columns widen for long option names" {
    const Opts = struct {
        stream: struct { a_rather_long_nested_option: u32 = 1 } = .{},
        short: u8 = 2,
    };

    var buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try printUsage(Opts, &writer);
    const output = writer.buffered();
    const long_line = "      --stream-a-rather-long-nested-option <u32>  (default: 1)\n";
    try std.testing.expect(std.mem.indexOf(u8, output, long_line) != null);
    const col = std.mem.indexOf(u8, long_line, "(default").?;
    const short_line_start = std.mem.indexOf(u8, output, "      --short <u8>").?;
    try std.testing.expectEqualStrings("(default: 2)", output[short_line_start + col ..][0..12]);
}

test "meta skip excludes fields, unsupported types, and sections" {
    const Internal = struct {
        raw: [8]u8 = @splat(0),
        ptr: ?*u8 = null,
    };
    const Opts = struct {
        port: u16 = 8080,
        secret: []const u8 = "hidden",
        buf: [16]u8 = @splat(0),
        internal: Internal = .{},
        opt_internal: ?Internal = null,
        help: bool = false,
        kept: bool = false,

        pub const meta = .{
            .secret = .{ .skip = true },
            .buf = .{ .skip = true },
            .internal = .{ .skip = true },
            .opt_internal = .{ .skip = true },
            .help = .{ .skip = true },
            .kept = .{ .skip = false, .short = 'k' },
        };
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "--port", "9000", "-k" });
    try std.testing.expectEqual(@as(u16, 9000), opts.port);
    try std.testing.expect(opts.kept);

    try std.testing.expectError(error.UnknownOption, parseNoPositionals(Opts, &opts, &.{ "--secret", "x" }));
    try std.testing.expectError(error.UnknownOption, parseNoPositionals(Opts, &opts, &.{ "--internal-raw", "x" }));
    try std.testing.expectError(error.Help, parseNoPositionals(Opts, &opts, &.{"--help"}));

    var buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try printUsage(Opts, &writer);
    const output = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "--port <u16>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "-k, --kept") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--buf") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--internal") == null);
}

test "meta_only opt-in mode parses only fields listed in meta" {
    const Internal = struct {
        slots: [4]u32 = @splat(0),
    };
    const Stream = struct {
        bitrate: u32 = 2000,
        scratch: [4]u8 = @splat(0),

        pub const meta_only = true;
        pub const meta = .{
            .bitrate = .{ .help = "Bitrate" },
        };
    };
    const Opts = struct {
        port: u16 = 8080,
        internal_array: [32]u8 = @splat(0),
        internal_struct: Internal = .{},
        opt_struct: ?Internal = null,
        stream: Stream = .{},
        unlisted_scalar: u32 = 1,
        disabled: bool = false,

        pub const meta_only = true;
        pub const meta = .{
            .port = .{ .short = 'p' },
            .stream = .{},
            .disabled = .{ .skip = true },
        };
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "-p", "1234", "--stream-bitrate", "5000" });
    try std.testing.expectEqual(@as(u16, 1234), opts.port);
    try std.testing.expectEqual(@as(u32, 5000), opts.stream.bitrate);

    try std.testing.expectError(error.UnknownOption, parseNoPositionals(Opts, &opts, &.{ "--unlisted-scalar", "2" }));
    try std.testing.expectError(error.UnknownOption, parseNoPositionals(Opts, &opts, &.{"--disabled"}));
    try std.testing.expectError(error.UnknownOption, parseNoPositionals(Opts, &opts, &.{ "--stream-scratch", "x" }));

    var buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try printUsage(Opts, &writer);
    const output = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "-p, --port <u16>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--stream-bitrate <u32>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "unlisted") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "disabled") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "scratch") == null);

    // meta_only with no meta decl yields an empty option set.
    const Empty = struct {
        hidden: [4]u8 = @splat(0),
        pub const meta_only = true;
    };
    var empty = Empty{};
    var pos: [1][]const u8 = undefined;
    const rest = try parse(Empty, &empty, &.{"pos"}, &pos, null);
    try std.testing.expectEqual(@as(usize, 1), rest.len);
    try std.testing.expectError(error.UnknownOption, parseNoPositionals(Empty, &empty, &.{ "--hidden", "x" }));
}

test "meta name renames long options and sections" {
    const Control = struct {
        bind_addr: []const u8 = "127.0.0.1:8080",
        enable_tls: bool = false,

        pub const meta = .{
            .bind_addr = .{ .name = "bind", .short = 'b', .help = "Control bind address" },
            .enable_tls = .{ .name = "tls" },
        };
    };
    const Flat = struct {
        threads: u8 = 4,
    };
    const Opts = struct {
        listen_addr: []const u8 = "0.0.0.0:9000",
        control_server: Control = .{ .bind_addr = "0.0.0.0:8081" },
        flat_section: Flat = .{ .threads = 8 },

        pub const meta = .{
            .listen_addr = .{ .name = "bind", .help = "Main bind address" },
            .control_server = .{ .name = "ctrl" },
            .flat_section = .{ .name = "" },
        };
    };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{
        "--bind",      "10.0.0.1:1",
        "--ctrl-bind", "10.0.0.2:2",
        "--ctrl-tls",  "--threads",
        "2",
    });
    try std.testing.expectEqualStrings("10.0.0.1:1", opts.listen_addr);
    try std.testing.expectEqualStrings("10.0.0.2:2", opts.control_server.bind_addr);
    try std.testing.expect(opts.control_server.enable_tls);
    try std.testing.expectEqual(@as(u8, 2), opts.flat_section.threads);

    // Negation and short flag still work with renamed fields.
    try parseNoPositionals(Opts, &opts, &.{ "-b", "10.0.0.3:3", "--no-ctrl-tls" });
    try std.testing.expectEqualStrings("10.0.0.3:3", opts.control_server.bind_addr);
    try std.testing.expect(!opts.control_server.enable_tls);

    // Original field names are not accepted once renamed.
    try std.testing.expectError(error.UnknownOption, parseNoPositionals(Opts, &opts, &.{ "--listen-addr", "x" }));
    try std.testing.expectError(error.UnknownOption, parseNoPositionals(Opts, &opts, &.{ "--control-server-bind", "x" }));
    try std.testing.expectError(error.UnknownOption, parseNoPositionals(Opts, &opts, &.{ "--ctrl-bind-addr", "x" }));
    try std.testing.expectError(error.UnknownOption, parseNoPositionals(Opts, &opts, &.{ "--flat-section-threads", "1" }));

    var buf: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try printUsage(Opts, &writer);
    const output = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "--bind <str>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Main bind address (default: 0.0.0.0:9000)") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "-b, --ctrl-bind <str>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Control bind address (default: 0.0.0.0:8081)") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--ctrl-tls\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--threads <u8>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "(default: 8)") != null);
}

test "parseScopesWith and printUsageScopesWith span multiple structs" {
    const Global = struct {
        config_path: ?[]const u8 = null,
        verbose: bool = false,

        pub const meta = .{
            .config_path = .{ .name = "config", .short = 'c', .help = "Config file" },
            .verbose = .{ .short = 'v', .help = "Verbose logging" },
        };
        pub const about = .{ .name = "starxpyw", .desc = "Multi-scope demo" };
    };
    const Control = struct {
        bind_addr: ?TestEndpoint = null,
        auth: bool = true,

        pub const meta = .{
            .bind_addr = .{ .name = "bind", .short = 'b', .help = "Control endpoint" },
        };
    };
    const Config = struct {
        fps: u32 = 30,
        orient: TestOrientation = .none,
        internal_buf: [16]u8 = @splat(0),

        pub const meta = .{
            .internal_buf = .{ .skip = true },
        };
    };

    var global: Global = .{};
    var control: Control = .{};
    var config: Config = .{ .fps = 60 }; // pre-filled from config file
    var pos_buf: [4][]const u8 = undefined;
    var diag: Diagnostics = .{};

    const rest = try parseScopesWith(
        &.{ Global, Control, Config },
        TestHooks,
        .{ &global, &control, &config },
        &.{ "-vb", "127.0.0.1:9000", "--config", "app.kdl", "--no-auth", "--orient", "90", "input.raw" },
        &pos_buf,
        &diag,
    );
    try std.testing.expect(global.verbose);
    try std.testing.expectEqualStrings("app.kdl", global.config_path.?);
    try std.testing.expectEqualStrings("127.0.0.1", control.bind_addr.?.host);
    try std.testing.expectEqual(@as(u16, 9000), control.bind_addr.?.port);
    try std.testing.expect(!control.auth);
    try std.testing.expectEqual(@as(u32, 60), config.fps);
    try std.testing.expectEqual(TestOrientation.rot90, config.orient);
    try std.testing.expectEqual(@as(usize, 1), rest.len);
    try std.testing.expectEqualStrings("input.raw", rest[0]);

    // Diagnostics report errors from any scope.
    try std.testing.expectError(
        error.InvalidValue,
        parseScopesWith(&.{ Global, Control, Config }, TestHooks, .{ &global, &control, &config }, &.{ "--fps", "fast" }, &pos_buf, &diag),
    );
    try std.testing.expectEqual(@as(?usize, 0), diag.arg_index);
    try std.testing.expectEqualStrings("fast", diag.value.?);

    // parseScopes works with NoHooks too.
    var g2: Global = .{};
    var c2: struct { port: u16 = 1 } = .{};
    const rest2 = try parseScopes(&.{ Global, @TypeOf(c2) }, .{ &g2, &c2 }, &.{ "-v", "--port", "2", "pos" }, &pos_buf, null);
    try std.testing.expect(g2.verbose);
    try std.testing.expectEqual(@as(u16, 2), c2.port);
    try std.testing.expectEqual(@as(usize, 1), rest2.len);

    // Empty scopes still handle --help and positionals.
    const empty_rest = try parseScopes(&.{}, .{}, &.{"arg"}, &pos_buf, null);
    try std.testing.expectEqual(@as(usize, 1), empty_rest.len);
    try std.testing.expectError(error.Help, parseScopes(&.{}, .{}, &.{"--help"}, &pos_buf, null));

    // printUsageScopesWith renders about + all scopes + help.
    var buf: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try printUsageScopesWith(&.{ Global, Control, Config }, TestHooks, &writer);
    const output = writer.buffered();
    try std.testing.expect(std.mem.startsWith(u8, output, "starxpyw - Multi-scope demo\n\nOptions:\n"));
    try std.testing.expect(std.mem.indexOf(u8, output, "-c, --config <str>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "-b, --bind <TestEndpoint>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--fps <u32>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--internal-buf") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "-h, --help") != null);
}

test "Hooks.strict_kebab rejects underscore option and command spellings" {
    const StrictHooks = struct {
        pub const strict_kebab = true;
    };
    const Opts = struct {
        dry_run: bool = false,
        stream: struct { day_fps: u32 = 30 } = .{},
        bind_addr: []const u8 = "",

        pub const meta = .{
            .bind_addr = .{ .name = "bind_host" },
        };
    };

    var opts = Opts{};
    try parseWithNoPositionals(Opts, StrictHooks, &opts, &.{ "--dry-run", "--stream-day-fps", "60", "--bind-host", "127.0.0.1" });
    try std.testing.expect(opts.dry_run);
    try std.testing.expectEqual(@as(u32, 60), opts.stream.day_fps);
    try std.testing.expectEqualStrings("127.0.0.1", opts.bind_addr);

    try parseWithNoPositionals(Opts, StrictHooks, &opts, &.{"--no-dry-run"});
    try std.testing.expect(!opts.dry_run);

    try std.testing.expectError(error.UnknownOption, parseWithNoPositionals(Opts, StrictHooks, &opts, &.{"--dry_run"}));
    try std.testing.expectError(error.UnknownOption, parseWithNoPositionals(Opts, StrictHooks, &opts, &.{"--no_dry-run"}));
    try std.testing.expectError(error.UnknownOption, parseWithNoPositionals(Opts, StrictHooks, &opts, &.{"--no-dry_run"}));
    try std.testing.expectError(error.UnknownOption, parseWithNoPositionals(Opts, StrictHooks, &opts, &.{ "--stream_day_fps", "10" }));
    try std.testing.expectError(error.UnknownOption, parseWithNoPositionals(Opts, StrictHooks, &opts, &.{ "--bind_host", "x" }));

    const Cli = CommandParser(.{
        .global = struct { log_level: u8 = 0 },
        .hooks = StrictHooks,
        .commands = .{ .dry_run = struct {} },
    });
    var pos: [1][]const u8 = undefined;
    _ = try parseCli(Cli, &.{ "--log-level", "1", "dry-run" }, &pos);
    try std.testing.expectError(error.UnknownOption, parseCli(Cli, &.{ "--log_level", "1", "dry-run" }, &pos));
    try std.testing.expectError(error.UnknownCommand, parseCli(Cli, &.{"dry_run"}, &pos));

    var buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try Cli.printUsage(&.{"dry-run"}, &writer);
    try std.testing.expectError(error.UnknownCommand, Cli.printUsage(&.{"dry_run"}, &writer));
}

test "Scope lookup table is runtime data and shared across views" {
    const Global = struct {
        dry_run: bool = false,
        port: u16 = 8080,
        pub const meta = .{ .dry_run = .{ .short = 'n' } };
    };
    const Sub = struct {
        target_name: []const u8 = "",
        pub const meta = .{ .target_name = .{ .short = 't' } };
    };

    const G = options.Scope(NoHooks, Global);
    const entries: []const options.LookupEntry = &G.lookup;
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("dry-run", entries[0].name);
    try std.testing.expectEqual(@as(?u8, 'n'), entries[0].short);
    try std.testing.expect(entries[0].negatable);
    try std.testing.expectEqualStrings("port", entries[1].name);
    try std.testing.expect(!entries[1].negatable);

    // Views resolve into (scope, local_id) pairs and expose a concrete scanner.Resolver.
    const V = options.View(NoHooks, &.{ Global, Sub });
    const resolver: scanner.Resolver = V.resolver;
    const m_global = resolver.resolveLong("port").?;
    try std.testing.expectEqual(@as(u8, 0), m_global.option.scope);
    try std.testing.expectEqual(@as(u16, 1), m_global.option.id);
    const m_neg = resolver.resolveLong("no-dry-run").?;
    try std.testing.expectEqual(@as(u8, 0), m_neg.negated.scope);
    try std.testing.expectEqual(@as(u16, 0), m_neg.negated.id);
    const m_sub = resolver.resolveLong("target_name").?;
    try std.testing.expectEqual(@as(u8, 1), m_sub.option.scope);
    try std.testing.expectEqual(@as(u16, 0), m_sub.option.id);
    const m_short = resolver.resolveShort('t').?;
    try std.testing.expectEqual(@as(u8, 1), m_short.option.scope);
    try std.testing.expectEqual(@as(u16, 0), m_short.option.id);

    // Runtime spelling matching works with non-comptime slices.
    var canonical_buf = "dry-run".*;
    const canonical: []const u8 = &canonical_buf;
    try std.testing.expect(options.spellingMatches(canonical, "dry-run"));
    try std.testing.expect(options.spellingMatches(canonical, "dry_run"));
    try std.testing.expect(!options.spellingMatches(canonical, "dry--un"));
    try std.testing.expect(options.matchSpelling(true, canonical, "dry-run"));
    try std.testing.expect(!options.matchSpelling(true, canonical, "dry_run"));
}

test "hyphenated enum tag accepts underscore spelling" {
    const Mode = enum { @"high-speed", normal };
    const Opts = struct { mode: Mode = .normal };

    var opts = Opts{};
    try parseNoPositionals(Opts, &opts, &.{ "--mode", "high_speed" });
    try std.testing.expectEqual(Mode.@"high-speed", opts.mode);
    try parseNoPositionals(Opts, &opts, &.{ "--mode", "normal" });
    try std.testing.expectEqual(Mode.normal, opts.mode);
    try std.testing.expectError(error.InvalidValue, parseNoPositionals(Opts, &opts, &.{ "--mode", "unknown" }));
}

test "CommandParser help shares global options section across commands with equal width" {
    const Global = struct {
        verbose: bool = false,
        pub const meta = .{ .verbose = .{ .short = 'v', .help = "Verbose output" } };
    };
    const spec = .{
        .name = "app",
        .global = Global,
        .commands = .{
            .alpha = struct { count: u8 = 1 },
            .beta = struct {},
            .wide = struct { a_very_long_option_that_widens_help: u32 = 2 },
        },
    };
    const root_help = comptime usage.commandHelp(spec, NoHooks, &.{});
    const alpha_help = comptime usage.commandHelp(spec, NoHooks, &.{"alpha"});
    const beta_help = comptime usage.commandHelp(spec, NoHooks, &.{"beta"});
    const wide_help = comptime usage.commandHelp(spec, NoHooks, &.{"wide"});

    // Commands with the same option column width share one `.rodata` global section.
    try std.testing.expectEqual(root_help.global.ptr, alpha_help.global.ptr);
    try std.testing.expectEqual(root_help.global.ptr, beta_help.global.ptr);
    try std.testing.expectEqualStrings(root_help.global, alpha_help.global);
    try std.testing.expect(root_help.global.ptr != wide_help.global.ptr);

    // Output stays aligned and byte-identical for commands with options, without options, and with wide options.
    const Cli = CommandParser(spec);
    var buf: [1024]u8 = undefined;

    var w = std.Io.Writer.fixed(&buf);
    try Cli.printUsage(&.{"alpha"}, &w);
    try std.testing.expectEqualStrings(
        \\Usage: app alpha [options]
        \\
        \\Options:
        \\      --count <u8>            (default: 1)
        \\
        \\Global options:
        \\  -v, --verbose               Verbose output
        \\  -h, --help                  Show this help
        \\
    , w.buffered());

    w = std.Io.Writer.fixed(&buf);
    try Cli.printUsage(&.{"beta"}, &w);
    try std.testing.expectEqualStrings(
        \\Usage: app beta [options]
        \\
        \\Global options:
        \\  -v, --verbose               Verbose output
        \\  -h, --help                  Show this help
        \\
    , w.buffered());

    w = std.Io.Writer.fixed(&buf);
    try Cli.printUsage(&.{"wide"}, &w);
    const wide_out = w.buffered();
    const opt_col = std.mem.indexOf(u8, wide_out, "(default: 2)").? -
        std.mem.indexOf(u8, wide_out, "      --a-very-long-option-that-widens-help").?;
    const glob_col = std.mem.indexOf(u8, wide_out, "Verbose output").? -
        std.mem.indexOf(u8, wide_out, "  -v, --verbose").?;
    try std.testing.expectEqual(opt_col, glob_col);

    // Unnamed parser with an empty leaf command has an empty local prefix and still prints global options.
    const Minimal = CommandParser(.{
        .global = Global,
        .commands = .{ .noop = struct {} },
    });
    w = std.Io.Writer.fixed(&buf);
    try Minimal.printUsage(&.{"noop"}, &w);
    try std.testing.expectEqualStrings(
        \\Global options:
        \\  -v, --verbose               Verbose output
        \\  -h, --help                  Show this help
        \\
    , w.buffered());
}

test "large command tree with mixed option types validates and renders help cleanly" {
    const Level = enum { debug, info, warn, err_high };
    const Net = struct {
        host: []const u8 = "127.0.0.1",
        port: u16 = 8080,
        tls: bool = false,
        timeout_ms: ?u32 = null,
    };
    const Global = struct {
        verbose: bool = false,
        quiet: bool = false,
        color: bool = true,
        dry_run: bool = false,
        strict: ?bool = null,
        log_level: Level = .info,
        config: ?[]const u8 = null,
        workers: u16 = 4,
        ratio: f32 = 0.5,
        tags: Multi([]const u8, 8) = .{},
        not_color: bool = false,
        nocolor: bool = false,
        net: Net = .{},
        opt_01: u32 = 1,
        opt_02: u32 = 2,
        opt_03: u32 = 3,
        opt_04: u32 = 4,
        opt_05: u32 = 5,
        opt_06: u32 = 6,
        opt_07: u32 = 7,
        opt_08: u32 = 8,
        opt_09: u32 = 9,
        opt_10: u32 = 10,
        opt_11: bool = false,
        opt_12: bool = false,
        opt_13: bool = false,
        opt_14: bool = false,
        opt_15: bool = false,
        opt_16: ?u32 = null,
        opt_17: ?u32 = null,
        opt_18: ?u32 = null,
        opt_19: ?u32 = null,
        opt_20: ?u32 = null,
    };
    const Cmd = struct {
        target: []const u8 = "all",
        force: bool = false,
        jobs: u8 = 2,
        include: Multi([]const u8, 4) = .{},
        pub const about = .{ .desc = "Run subcommand" };
    };
    const Cli = CommandParser(.{
        .name = "bigapp",
        .global = Global,
        .commands = .{
            .cmd_01 = Cmd,
            .cmd_02 = Cmd,
            .cmd_03 = Cmd,
            .cmd_04 = Cmd,
            .cmd_05 = Cmd,
            .cmd_06 = Cmd,
            .cmd_07 = Cmd,
            .cmd_08 = Cmd,
            .cmd_09 = Cmd,
            .cmd_10 = Cmd,
            .cmd_11 = Cmd,
            .cmd_12 = Cmd,
            .group = .{
                .options = struct { group_flag: bool = false },
                .commands = .{
                    .sub_a = Cmd,
                    .sub_b = Cmd,
                },
            },
        },
    });

    var pos: [4][]const u8 = undefined;
    const r = try parseCli(Cli, &.{ "--no-color", "--net-port", "9000", "--log-level", "err-high", "group", "sub-a", "--jobs", "8" }, &pos);
    try std.testing.expect(!r.global.color);
    try std.testing.expectEqual(@as(u16, 9000), r.global.net.port);
    try std.testing.expectEqual(Level.err_high, r.global.log_level);
    try std.testing.expectEqual(@as(u8, 8), r.command.group.command.sub_a.jobs);

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try Cli.printUsage(&.{}, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "Usage: bigapp <command> [options]\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "  cmd-12") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "--net-port <u16>") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "(default: 8080)") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "(default: false)") == null);

    w = std.Io.Writer.fixed(&buf);
    try Cli.printUsage(&.{ "group", "sub-a" }, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "Usage: bigapp group sub-a [options]\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "--jobs <u8>") != null);
}

test "scanner payload types stay compact" {
    try std.testing.expect(@sizeOf(?scanner.Match) <= 8);
    try std.testing.expect(@sizeOf(scanner.Token) <= 32);
    try std.testing.expect(@sizeOf(?scanner.Token) <= 40);
}

test "Diagnostics.reset clears fields without overwriting command_buf" {
    const Opts = struct {
        port: u16 = 8080,
        verbose: bool = false,
        pub const meta = .{
            .port = .{ .short = 'p' },
            .verbose = .{ .short = 'v' },
        };
    };

    var diag: Diagnostics = .{};
    diag.pushCommand("sentinel-cmd");
    diag.command_buf[1] = "untouched-slot";
    diag.arg_index = 3;
    diag.option = .{ .long = "port" };
    diag.value = "bad";

    var opts: Opts = .{};
    var pos: [4][]const u8 = undefined;
    _ = try parse(Opts, &opts, &.{"-v"}, &pos, &diag);

    try std.testing.expectEqual(@as(?usize, null), diag.arg_index);
    try std.testing.expectEqual(@as(?OptionName, null), diag.option);
    try std.testing.expectEqual(@as(?[]const u8, null), diag.value);
    try std.testing.expectEqual(@as(usize, 0), diag.commandPath().len);
    // Reset leaves the unused 128-byte command_buf untouched.
    try std.testing.expectEqualStrings("sentinel-cmd", diag.command_buf[0]);
    try std.testing.expectEqualStrings("untouched-slot", diag.command_buf[1]);
}

test "error diagnostics reconstruct option names across long, negated, and bundled short forms" {
    const Opts = struct {
        my_port: u16 = 8080,
        verbose: bool = false,
        pub const meta = .{
            .my_port = .{ .short = 'p' },
            .verbose = .{ .short = 'v' },
        };
    };

    const Case = struct {
        args: []const []const u8,
        err: ParseError,
        index: usize,
        msg: []const u8,
    };
    const cases = [_]Case{
        .{ .args = &.{ "-v", "--my_port=abc" }, .err = error.InvalidValue, .index = 1, .msg = "invalid value 'abc' for --my_port" },
        .{ .args = &.{"--no-verbose=1"}, .err = error.InvalidValue, .index = 0, .msg = "invalid value '1' for --no-verbose" },
        .{ .args = &.{"-vpabc"}, .err = error.InvalidValue, .index = 0, .msg = "invalid value 'abc' for -p" },
        .{ .args = &.{ "-vp", "abc" }, .err = error.InvalidValue, .index = 0, .msg = "invalid value 'abc' for -p" },
        .{ .args = &.{"-vp"}, .err = error.MissingValue, .index = 0, .msg = "missing value for -p" },
        .{ .args = &.{"-vx"}, .err = error.UnknownOption, .index = 0, .msg = "unknown option -x" },
        .{ .args = &.{ "-v", "--bogus=1" }, .err = error.UnknownOption, .index = 1, .msg = "unknown option --bogus" },
        .{ .args = &.{"---"}, .err = error.UnknownOption, .index = 0, .msg = "unknown option ---" },
    };

    var pos: [4][]const u8 = undefined;
    var diag: Diagnostics = .{};
    var buf: [128]u8 = undefined;
    for (cases) |c| {
        var opts: Opts = .{};
        try std.testing.expectError(c.err, parse(Opts, &opts, c.args, &pos, &diag));
        try std.testing.expectEqual(@as(?usize, c.index), diag.arg_index);
        var w = std.Io.Writer.fixed(&buf);
        try diag.write(c.err, &w);
        try std.testing.expectEqualStrings(c.msg, w.buffered());
    }
}

test "CommandParser.parseInto initializes large and nested command variants in place" {
    const Global = struct {
        verbose: bool = false,
        pub const meta = .{ .verbose = .{ .short = 'v' } };
    };
    const HeavyLeaf = struct {
        items: Multi([]const u8, 64) = .{},
        count: u32 = 7,
        pub const meta = .{ .items = .{ .short = 'i' } };
    };
    const BranchOpts = struct {
        name: []const u8 = "default",
    };
    const Cli = CommandParser(.{
        .global = Global,
        .commands = .{
            .empty = struct {},
            .heavy = HeavyLeaf,
            .group = .{
                .options = BranchOpts,
                .commands = .{
                    .sub = HeavyLeaf,
                },
            },
        },
    });

    var pos: [8][]const u8 = undefined;
    var diag: Diagnostics = .{};

    // Heavy leaf command initialized in place.
    {
        var global: Global = .{};
        var result: Cli.Result = undefined;
        try Cli.parseInto(&global, &result, &.{ "-v", "heavy", "-i", "a", "-i", "b", "pos1" }, &pos, &diag);
        try std.testing.expect(global.verbose);
        try std.testing.expectEqualStrings("heavy", result.command_name);
        try std.testing.expectEqual(@as(usize, 1), result.command_index);
        try std.testing.expectEqual(@as(usize, 1), result.positionals.len);
        try std.testing.expectEqualStrings("pos1", result.positionals[0]);
        try std.testing.expectEqual(@as(u32, 7), result.command.heavy.count);
        try std.testing.expectEqual(@as(usize, 2), result.command.heavy.items.constSlice().len);
        try std.testing.expectEqualStrings("a", result.command.heavy.items.constSlice()[0]);
        try std.testing.expectEqualStrings("b", result.command.heavy.items.constSlice()[1]);
    }

    // Nested branch command initialized in place.
    {
        var global: Global = .{};
        var result: Cli.Result = undefined;
        try Cli.parseInto(&global, &result, &.{ "group", "--name", "cam", "sub", "--count", "42", "-i", "x" }, &pos, &diag);
        try std.testing.expectEqualStrings("group", result.command_name);
        try std.testing.expectEqualStrings("cam", result.command.group.options.name);
        try std.testing.expectEqualStrings("sub", result.command.group.command_name);
        try std.testing.expectEqual(@as(usize, 3), result.command.group.command_index);
        try std.testing.expectEqual(@as(u32, 42), result.command.group.command.sub.count);
        try std.testing.expectEqualStrings("x", result.command.group.command.sub.items.constSlice()[0]);
    }

    // Zero-sized leaf command works cleanly.
    {
        var global: Global = .{};
        var result: Cli.Result = undefined;
        try Cli.parseInto(&global, &result, &.{"empty"}, &pos, &diag);
        try std.testing.expect(result.command == .empty);
    }

    // Error populates diagnostics and commandPath accurately.
    {
        var global: Global = .{};
        var result: Cli.Result = undefined;
        try std.testing.expectError(error.InvalidValue, Cli.parseInto(&global, &result, &.{ "group", "sub", "--count", "nope" }, &pos, &diag));
        try std.testing.expectEqual(@as(?usize, 2), diag.arg_index);
        try std.testing.expectEqualStrings("nope", diag.value.?);
        try std.testing.expectEqual(@as(usize, 2), diag.commandPath().len);
        try std.testing.expectEqualStrings("group", diag.commandPath()[0]);
        try std.testing.expectEqualStrings("sub", diag.commandPath()[1]);
    }
}

test "printUsage omits empty string defaults" {
    const Opts = struct {
        bare: []const u8 = "",
        described: []const u8 = "",
        non_empty: []const u8 = "abc",

        pub const meta = .{
            .described = .{ .help = "Optional value" },
            .non_empty = .{ .help = "Has default" },
        };
    };

    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try printUsage(Opts, &w);
    try std.testing.expectEqualStrings(
        \\Options:
        \\      --bare <str>
        \\      --described <str>       Optional value
        \\      --non-empty <str>       Has default (default: abc)
        \\  -h, --help                  Show this help
        \\
    , w.buffered());
}

test "CommandParser falls back to Global.about for name and desc" {
    const Global = struct {
        verbose: bool = false,

        pub const meta = .{ .verbose = .{ .short = 'v', .help = "Verbose" } };
        pub const about = .{ .name = "mycli", .desc = "Manage things" };
    };
    const Build = struct {
        release: bool = false,
        pub const about = .{ .desc = "Build project" };
    };
    const Noop = struct {};

    const Cli = CommandParser(.{
        .global = Global,
        .commands = .{
            .build = Build,
            .noop = Noop,
        },
    });

    var buf: [1024]u8 = undefined;

    // Root uses Global.about.name and Global.about.desc.
    var w = std.Io.Writer.fixed(&buf);
    try Cli.printUsage(&.{}, &w);
    try std.testing.expectEqualStrings(
        \\Usage: mycli <command> [options]
        \\
        \\Manage things
        \\
        \\Commands:
        \\  build  Build project
        \\  noop
        \\
        \\Global options:
        \\  -v, --verbose               Verbose
        \\  -h, --help                  Show this help
        \\
    , w.buffered());

    // Subcommand inherits Global.about.name and uses its own about.desc.
    w = std.Io.Writer.fixed(&buf);
    try Cli.printUsage(&.{"build"}, &w);
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), "Usage: mycli build [options]\n\nBuild project\n\nOptions:\n"));

    // Subcommand without about.desc does not inherit Global.about.desc.
    w = std.Io.Writer.fixed(&buf);
    try Cli.printUsage(&.{"noop"}, &w);
    try std.testing.expectEqualStrings(
        \\Usage: mycli noop [options]
        \\
        \\Global options:
        \\  -v, --verbose               Verbose
        \\  -h, --help                  Show this help
        \\
    , w.buffered());

    // Explicit spec .name and .desc override Global.about independently.
    const OverrideName = CommandParser(.{
        .name = "custom",
        .global = Global,
        .commands = .{ .noop = Noop },
    });
    w = std.Io.Writer.fixed(&buf);
    try OverrideName.printUsage(&.{}, &w);
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), "Usage: custom <command> [options]\n\nManage things\n\n"));

    const OverrideDesc = CommandParser(.{
        .desc = "Custom desc",
        .global = Global,
        .commands = .{ .noop = Noop },
    });
    w = std.Io.Writer.fixed(&buf);
    try OverrideDesc.printUsage(&.{}, &w);
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), "Usage: mycli <command> [options]\n\nCustom desc\n\n"));
}

test "CommandParser branch omits .options and allows cousin command reuse" {
    const Global = struct {
        verbose: bool = false,
        pub const meta = .{ .verbose = .{ .short = 'v', .help = "Verbose" } };
        pub const about = .{ .name = "ctl" };
    };
    const RunOpts = struct {
        force: bool = false,
        pub const about = .{ .desc = "Run it" };
    };
    const Cli = CommandParser(.{
        .global = Global,
        .commands = .{
            .service = .{
                .commands = .{
                    .run = RunOpts,
                },
            },
            .job = .{
                .commands = .{
                    .run = RunOpts,
                },
            },
        },
    });

    var pos: [4][]const u8 = undefined;
    const r = try parseCli(Cli, &.{ "service", "-v", "run", "--force", "api" }, &pos);
    try std.testing.expect(r.global.verbose);
    try std.testing.expectEqualStrings("service", r.command_name);
    try std.testing.expectEqualStrings("run", r.command.service.command_name);
    try std.testing.expect(r.command.service.command.run.force);
    try std.testing.expectEqual(@as(usize, 1), r.positionals.len);
    try std.testing.expectEqualStrings("api", r.positionals[0]);

    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try Cli.printUsage(&.{"service"}, &w);
    try std.testing.expectEqualStrings(
        \\Usage: ctl service <command> [options]
        \\
        \\Commands:
        \\  run  Run it
        \\
        \\Global options:
        \\  -v, --verbose               Verbose
        \\  -h, --help                  Show this help
        \\
    , w.buffered());
}

test "Hooks allows private helper declarations" {
    const HelperHooks = struct {
        const prefix = "ok:";

        fn stripPrefix(text: []const u8) ?[]const u8 {
            return if (std.mem.startsWith(u8, text, prefix)) text[prefix.len..] else null;
        }

        pub fn decodeScalar(comptime T: type, text: []const u8) !?T {
            if (T == []const u8) return stripPrefix(text) orelse return error.Invalid;
            return null;
        }
    };
    const Opts = struct { tag: []const u8 = "" };
    var opts: Opts = .{};
    try parseWithNoPositionals(Opts, HelperHooks, &opts, &.{ "--tag", "ok:ready" });
    try std.testing.expectEqualStrings("ready", opts.tag);
    try std.testing.expectEqualStrings("val", try parseValue([]const u8, HelperHooks, "ok:val"));
}

test "hash-backed ScopeTable preserves no_* precedence, strict_kebab, and non-ASCII short rejection" {
    const BigOpts = struct {
        no_cache: bool = false,
        no_proxy: []const u8 = "",
        dry_run: bool = false,
        color: bool = true,
        opt_01: u32 = 1,
        opt_02: u32 = 2,
        opt_03: u32 = 3,
        opt_04: u32 = 4,
        opt_05: u32 = 5,
        opt_06: u32 = 6,
        opt_07: u32 = 7,
        opt_08: u32 = 8,
        opt_09: u32 = 9,
        opt_10: ?u32 = 10,

        pub const meta = .{
            .dry_run = .{ .short = 'n' },
        };
    };
    const StrictHooks = struct {
        pub const strict_kebab: bool = true;
    };

    var opts: BigOpts = .{};
    try parseNoPositionals(BigOpts, &opts, &.{
        "--no-cache",
        "--no_proxy=local",
        "--dry_run",
        "--no_color",
        "--opt_09",
        "99",
        "--no-opt-10",
    });
    try std.testing.expect(opts.no_cache);
    try std.testing.expectEqualStrings("local", opts.no_proxy);
    try std.testing.expect(opts.dry_run);
    try std.testing.expect(!opts.color);
    try std.testing.expectEqual(@as(u32, 99), opts.opt_09);
    try std.testing.expectEqual(@as(?u32, null), opts.opt_10);

    // `--no-no-cache` negates `no_cache` in the hash-backed table too.
    try parseNoPositionals(BigOpts, &opts, &.{"--no-no-cache"});
    try std.testing.expect(!opts.no_cache);

    // Runtime `Resolver` path agrees with comptime path.
    const resolver: scanner.Resolver = options.View(NoHooks, &.{BigOpts}).resolver;
    try std.testing.expect(resolver.resolveLong("help").? == .help);
    try std.testing.expect(resolver.resolveLong("no-cache").? == .option);
    try std.testing.expect(resolver.resolveLong("no-no-cache").? == .negated);
    try std.testing.expectEqual(@as(?scanner.Match, null), resolver.resolveShort(0xff));

    // `strict_kebab` rejects `_` in hash-backed long options and `--no-*` negations.
    var strict_opts: BigOpts = .{};
    try parseWithNoPositionals(BigOpts, StrictHooks, &strict_opts, &.{ "--dry-run", "--no-color", "--opt-09=77" });
    try std.testing.expect(strict_opts.dry_run);
    try std.testing.expect(!strict_opts.color);
    try std.testing.expectEqual(@as(u32, 77), strict_opts.opt_09);
    try std.testing.expectError(error.UnknownOption, parseWithNoPositionals(BigOpts, StrictHooks, &strict_opts, &.{"--dry_run"}));
    try std.testing.expectError(error.UnknownOption, parseWithNoPositionals(BigOpts, StrictHooks, &strict_opts, &.{"--no_color"}));

    // Non-ASCII short flag is reported cleanly as UnknownOption.
    var diag: Diagnostics = .{};
    var pos: [2][]const u8 = undefined;
    try std.testing.expectError(error.UnknownOption, parse(BigOpts, &opts, &.{"-\xff"}, &pos, &diag));
    try std.testing.expectEqual(@as(?usize, 0), diag.arg_index);
    try std.testing.expectEqual(@as(u8, 0xff), diag.option.?.short);
}

test "double-dash bulk positional drain reports exact overflowing index and value" {
    const Opts = struct {
        verbose: bool = false,
        pub const meta = .{ .verbose = .{ .short = 'v' } };
    };

    var opts: Opts = .{};
    var pos: [4][]const u8 = undefined;
    var diag: Diagnostics = .{};

    const got = try parse(Opts, &opts, &.{ "p0", "-v", "--", "--p1", "-p2", "p3" }, &pos, &diag);
    try std.testing.expect(opts.verbose);
    try std.testing.expectEqual(@as(usize, 4), got.len);
    try std.testing.expectEqualStrings("p0", got[0]);
    try std.testing.expectEqualStrings("--p1", got[1]);
    try std.testing.expectEqualStrings("-p2", got[2]);
    try std.testing.expectEqualStrings("p3", got[3]);

    // Overflow at the 5th positional (index 6 in args: "p0", "-v", "p1", "--", "p2", "p3", "overflow").
    opts = .{};
    try std.testing.expectError(
        error.TooManyPositionals,
        parse(Opts, &opts, &.{ "p0", "-v", "p1", "--", "p2", "p3", "overflow", "later" }, &pos, &diag),
    );
    try std.testing.expectEqual(@as(?usize, 6), diag.arg_index);
    try std.testing.expectEqualStrings("overflow", diag.value.?);
}

test "CommandParser hash lookup and Multi default initialization in subcommands" {
    const StrictHooks = struct {
        pub const strict_kebab: bool = true;
    };
    const Section = struct {
        presets: Multi([]const u8, 4) = blk: {
            var m: Multi([]const u8, 4) = .{};
            m.append("base") catch unreachable;
            break :blk m;
        },
    };
    const SubOpts = struct {
        tags: Multi([]const u8, 8) = .{},
        sec: Section = .{},
        jobs: u8 = 3,
    };
    const Empty = struct {};

    const Cli = CommandParser(.{
        .global = Empty,
        .commands = .{
            .c_01 = Empty,
            .c_02 = Empty,
            .c_03 = Empty,
            .c_04 = Empty,
            .c_05 = Empty,
            .c_06 = Empty,
            .c_07 = Empty,
            .c_08 = Empty,
            .run_job = SubOpts,
        },
    });
    const StrictCli = CommandParser(.{
        .global = Empty,
        .hooks = StrictHooks,
        .commands = .{
            .c_01 = Empty,
            .c_02 = Empty,
            .c_03 = Empty,
            .c_04 = Empty,
            .c_05 = Empty,
            .c_06 = Empty,
            .c_07 = Empty,
            .c_08 = Empty,
            .run_job = SubOpts,
        },
    });

    var pos: [2][]const u8 = undefined;
    const r1 = try parseCli(Cli, &.{ "run_job", "--tags", "extra", "--sec-presets", "pro" }, &pos);
    try std.testing.expectEqual(@as(u8, 3), r1.command.run_job.jobs);
    try std.testing.expectEqual(@as(usize, 1), r1.command.run_job.tags.constSlice().len);
    try std.testing.expectEqualStrings("extra", r1.command.run_job.tags.constSlice()[0]);
    try std.testing.expectEqual(@as(usize, 2), r1.command.run_job.sec.presets.constSlice().len);
    try std.testing.expectEqualStrings("base", r1.command.run_job.sec.presets.constSlice()[0]);
    try std.testing.expectEqualStrings("pro", r1.command.run_job.sec.presets.constSlice()[1]);

    const r2 = try parseCli(StrictCli, &.{ "run-job", "--jobs", "9" }, &pos);
    try std.testing.expectEqual(@as(u8, 9), r2.command.run_job.jobs);

    var g: Empty = .{};
    var diag: Diagnostics = .{};
    try std.testing.expectError(error.UnknownCommand, StrictCli.parse(&g, &.{"run_job"}, &pos, &diag));
    try std.testing.expectEqualStrings("run_job", diag.value.?);
}

test "large 300-option struct with shared section prefixes scales across parse, scopesHelp, and commandHelp" {
    const Mode = enum { auto, low_latency, high_quality };

    // 24 options per leaf section.
    const LeafCluster = struct {
        ch_01: u32 = 1,
        ch_02: u32 = 2,
        ch_03: u32 = 3,
        ch_04: u32 = 4,
        ch_05: u32 = 5,
        ch_06: u32 = 6,
        ch_07: u32 = 7,
        ch_08: u32 = 8,
        ch_09: u32 = 9,
        ch_10: u32 = 10,
        ch_11: u32 = 11,
        ch_12: u32 = 12,
        ch_13: u32 = 13,
        ch_14: u32 = 14,
        ch_15: u32 = 15,
        ch_16: u32 = 16,
        enabled: bool = false,
        keep_alive: bool = true,
        no_jitter: bool = false,
        limit_kbps: ?u32 = null,
        label: ?[]const u8 = null,
        mode: Mode = .auto,
        gain: f32 = 1.25,
        tags: Multi([]const u8, 4) = .{},
    };

    // 4 * 24 = 96 options per pipeline stage.
    const Pipeline = struct {
        ingest: LeafCluster = .{},
        encode: LeafCluster = .{},
        transport: LeafCluster = .{},
        archive: LeafCluster = .{},
    };

    // 3 * 96 + 12 = 300 options sharing `stream_*` prefixes and leaf suffixes.
    const LargeGlobal = struct {
        verbose: bool = false,
        quiet: bool = false,
        dry_run: bool = false,
        no_banner: bool = false,
        port: u16 = 7000,
        workers: u16 = 4,
        bind_host: []const u8 = "0.0.0.0",
        config_path: ?[]const u8 = null,
        retry_limit: u32 = 5,
        flush_ms: u32 = 250,
        metrics_port: u16 = 9100,
        audit_log: bool = false,
        stream_primary: Pipeline = .{},
        stream_backup: Pipeline = .{},
        stream_diagnostic: Pipeline = .{},

        pub const meta = .{
            .verbose = .{ .short = 'v', .help = "Enable verbose logging" },
            .quiet = .{ .short = 'q', .help = "Quiet mode" },
            .dry_run = .{ .short = 'n', .help = "Dry run" },
            .port = .{ .short = 'p', .help = "Listen port" },
            .workers = .{ .short = 'w', .help = "Worker count" },
        };
        pub const about = .{
            .name = "megadaemon",
            .desc = "High-channel streaming service",
        };
    };

    const ExtraScope = struct {
        extra_alpha: u32 = 11,
        extra_beta: bool = false,
        extra_no_sync: bool = false,
        extra_target: []const u8 = "edge",

        pub const meta = .{
            .extra_beta = .{ .short = 'b', .help = "Beta toggle" },
        };
    };

    const SubRun = struct {
        sub_workers: u8 = 8,
        sub_force: bool = false,
        pub const meta = .{
            .sub_force = .{ .short = 'f', .help = "Force execution" },
        };
        pub const about = .{ .desc = "Run pipeline" };
    };

    try std.testing.expectEqual(@as(usize, 300), options.Scope(NoHooks, LargeGlobal).all_specs.len);

    // 1. Direct `parse` + `parseScopes` (304 options across 2 scopes) with shared prefixes/suffixes.
    var large: LargeGlobal = .{};
    var extra: ExtraScope = .{};
    var pos: [4][]const u8 = undefined;
    var diag: Diagnostics = .{};
    const rest = try parseScopes(
        &.{ LargeGlobal, ExtraScope },
        .{ &large, &extra },
        &.{
            "-vp",
            "8443",
            "--no-banner",
            "--stream-primary-ingest-ch-01",
            "101",
            "--stream-backup-encode-ch-16=216",
            "--no-stream-diagnostic-archive-keep-alive",
            "--stream-diagnostic-transport-no-jitter",
            "--stream_backup_transport_mode",
            "low-latency",
            "--stream-primary-archive-tags=t1",
            "-b",
            "--extra-no-sync",
            "input.raw",
        },
        &pos,
        &diag,
    );
    try std.testing.expect(large.verbose);
    try std.testing.expectEqual(@as(u16, 8443), large.port);
    try std.testing.expect(large.no_banner);
    try std.testing.expectEqual(@as(u32, 101), large.stream_primary.ingest.ch_01);
    try std.testing.expectEqual(@as(u32, 216), large.stream_backup.encode.ch_16);
    try std.testing.expect(!large.stream_diagnostic.archive.keep_alive);
    try std.testing.expect(large.stream_diagnostic.transport.no_jitter);
    try std.testing.expectEqual(Mode.low_latency, large.stream_backup.transport.mode);
    try std.testing.expectEqualStrings("t1", large.stream_primary.archive.tags.constSlice()[0]);
    try std.testing.expect(extra.extra_beta);
    try std.testing.expect(extra.extra_no_sync);
    try std.testing.expectEqual(@as(usize, 1), rest.len);
    try std.testing.expectEqualStrings("input.raw", rest[0]);

    // 2. `scopesHelp` / `printUsageScopes` over 304 options.
    var help_buf: [65536]u8 = undefined;
    var w = std.Io.Writer.fixed(&help_buf);
    try printUsageScopes(&.{ LargeGlobal, ExtraScope }, &w);
    const scopes_out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, scopes_out, "megadaemon - High-channel streaming service\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, scopes_out, "--stream-primary-ingest-ch-01 <u32>") != null);
    try std.testing.expect(std.mem.indexOf(u8, scopes_out, "--stream-diagnostic-archive-ch-16 <u32>") != null);
    try std.testing.expect(std.mem.indexOf(u8, scopes_out, "(default: 16)") != null);
    try std.testing.expect(std.mem.indexOf(u8, scopes_out, "-b, --extra-beta") != null);

    // 3. `CommandParser` (`validateTree`, `parse`, and `commandHelp` / `printUsage`) with 300 global options.
    const Cli = CommandParser(.{
        .global = LargeGlobal,
        .commands = .{
            .run = SubRun,
            .check = struct { strict_check: bool = false },
        },
    });

    var cmd_global: LargeGlobal = .{};
    const cmd_res = try Cli.parse(
        &cmd_global,
        &.{ "--stream-backup-ingest-ch-08", "808", "run", "-f", "--sub-workers", "12", "--no-stream-primary-encode-keep-alive" },
        &pos,
        &diag,
    );
    try std.testing.expectEqual(@as(u32, 808), cmd_global.stream_backup.ingest.ch_08);
    try std.testing.expect(!cmd_global.stream_primary.encode.keep_alive);
    try std.testing.expect(cmd_res.command.run.sub_force);
    try std.testing.expectEqual(@as(u8, 12), cmd_res.command.run.sub_workers);

    w = std.Io.Writer.fixed(&help_buf);
    try Cli.printUsage(&.{}, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "Usage: megadaemon <command> [options]\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "--stream-diagnostic-archive-gain <f32>") != null);

    w = std.Io.Writer.fixed(&help_buf);
    try Cli.printUsage(&.{"run"}, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "Usage: megadaemon run [options]\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "-f, --sub-force") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "--stream-primary-ingest-ch-01 <u32>") != null);
}

test "FieldDesc table is static .rodata shared across Views and deduplicates BindFn by type" {
    const Global = struct {
        a: u16 = 1,
        b: u16 = 2,
        flag: bool = false,
        opt_flag: ?bool = null,
    };
    const SubA = struct { x: u32 = 0 };
    const SubB = struct { y: u32 = 0 };

    const V1 = options.View(NoHooks, &.{ Global, SubA });
    const V2 = options.View(NoHooks, &.{ Global, SubB });

    try std.testing.expectEqual(V1.field_tables[0].ptr, V2.field_tables[0].ptr);
    try std.testing.expectEqual(@as(usize, 4), V1.field_tables[0].len);
    try std.testing.expectEqual(@offsetOf(Global, "a"), V1.field_tables[0][0].offset);
    try std.testing.expectEqual(@offsetOf(Global, "b"), V1.field_tables[0][1].offset);
    try std.testing.expectEqual(options.FieldKind.custom_fn, V1.field_tables[0][0].kind);
    try std.testing.expectEqual(options.FieldKind.custom_fn, V1.field_tables[0][1].kind);
    try std.testing.expectEqual(V1.field_tables[0][0].bind_fn.?, V1.field_tables[0][1].bind_fn.?);
    try std.testing.expectEqual(options.FieldKind.flag_bool, V1.field_tables[0][2].kind);
    try std.testing.expectEqual(options.FieldKind.flag_opt_bool, V1.field_tables[0][3].kind);

    // With Hooks.decodeScalar, multiple fields of the same type share one BindFn pointer.
    const H = struct {
        pub fn decodeScalar(comptime T: type, text: []const u8) !?T {
            if (T == u16 and std.mem.eql(u8, text, "http")) return 80;
            return null;
        }
    };
    const ScH = options.Scope(H, Global);
    try std.testing.expectEqual(options.FieldKind.custom_fn, ScH.field_descs[0].kind);
    try std.testing.expectEqual(options.FieldKind.custom_fn, ScH.field_descs[1].kind);
    try std.testing.expectEqual(ScH.field_descs[0].bind_fn.?, ScH.field_descs[1].bind_fn.?);
    try std.testing.expectEqual(options.FieldKind.flag_bool, ScH.field_descs[2].kind);

    var g: Global = .{};
    var pos: [2][]const u8 = undefined;
    _ = try parseWith(Global, H, &g, &.{ "--a=http", "--b=8080", "--flag", "--no-opt-flag" }, &pos, null);
    try std.testing.expectEqual(@as(u16, 80), g.a);
    try std.testing.expectEqual(@as(u16, 8080), g.b);
    try std.testing.expect(g.flag);
    try std.testing.expectEqual(@as(?bool, false), g.opt_flag);
}

test "table-driven binder handles zero-sized scopes/fields, integer bounds, and exotic types" {
    const Empty = struct {};
    const OnlyEnum = enum { only };
    const Opts = struct {
        only: OnlyEnum = .only,
        a_u8: u8 = 0,
        a_i8: i8 = 0,
        a_i16: i16 = 0,
        a_i64: i64 = 0,
        a_usize: usize = 0,
        a_isize: isize = 0,
        a_u12: u12 = 0,
        opt_u8: ?u8 = null,
        opt_i32: ?i32 = null,
        opt_i16: ?i16 = null,
        opt_f64: ?f64 = null,
        tri_flag: ?bool = true,

        pub const meta = .{
            .tri_flag = .{ .no_value = @as(?bool, null) },
        };
    };

    var empty: Empty = .{};
    var o: Opts = .{};
    var pos: [2][]const u8 = undefined;
    var diag: Diagnostics = .{};

    _ = try parseScopes(&.{ Empty, Opts }, .{ &empty, &o }, &.{
        "--only=only",
        "--a-u8=255",
        "--a-i8=-128",
        "--a-i16=-32768",
        "--a-i64=-1000000000000",
        "--a-usize=42",
        "--a-isize=-42",
        "--a-u12=4095",
        "--opt-u8=7",
        "--opt-i32=-9",
        "--opt-i16=-11",
        "--opt-f64=3.5",
        "--no-tri-flag",
    }, &pos, &diag);

    try std.testing.expectEqual(OnlyEnum.only, o.only);
    try std.testing.expectEqual(@as(u8, 255), o.a_u8);
    try std.testing.expectEqual(@as(i8, -128), o.a_i8);
    try std.testing.expectEqual(@as(i16, -32768), o.a_i16);
    try std.testing.expectEqual(@as(i64, -1000000000000), o.a_i64);
    try std.testing.expectEqual(@as(usize, 42), o.a_usize);
    try std.testing.expectEqual(@as(isize, -42), o.a_isize);
    try std.testing.expectEqual(@as(u12, 4095), o.a_u12);
    try std.testing.expectEqual(@as(?u8, 7), o.opt_u8);
    try std.testing.expectEqual(@as(?i32, -9), o.opt_i32);
    try std.testing.expectEqual(@as(?i16, -11), o.opt_i16);
    try std.testing.expectEqual(@as(?f64, 3.5), o.opt_f64);
    try std.testing.expectEqual(@as(?bool, null), o.tri_flag);

    // Overflow / underflow / invalid 1-tag enum
    try std.testing.expectError(ParseError.InvalidValue, parse(Opts, &o, &.{"--a-u8=256"}, &pos, &diag));
    try std.testing.expectError(ParseError.InvalidValue, parse(Opts, &o, &.{"--a-u8=-1"}, &pos, &diag));
    try std.testing.expectError(ParseError.InvalidValue, parse(Opts, &o, &.{"--a-i8=-129"}, &pos, &diag));
    try std.testing.expectError(ParseError.InvalidValue, parse(Opts, &o, &.{"--a-i8=128"}, &pos, &diag));
    try std.testing.expectError(ParseError.InvalidValue, parse(Opts, &o, &.{"--a-u12=4096"}, &pos, &diag));
    try std.testing.expectError(ParseError.InvalidValue, parse(Opts, &o, &.{"--only=other"}, &pos, &diag));
}

test "SpellingTable stores dense 8-byte LongEntry table and compact u16 buckets" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(scanner.LongEntry));

    // Empty table has 1 empty bucket and 0 entries.
    const EmptyTable = options.SpellingTable(&.{}, false);
    try std.testing.expectEqual(@as(usize, 0), EmptyTable.entries.len);
    try std.testing.expectEqual(@as(usize, 1), EmptyTable.buckets.len);
    try std.testing.expectEqual(scanner.empty_bucket, EmptyTable.buckets[0]);
    try std.testing.expectEqual(@as(?scanner.LongEntry, null), scanner.probeLongSlots(
        false,
        &EmptyTable.names,
        &EmptyTable.entries,
        &EmptyTable.buckets,
        EmptyTable.mask,
        scanner.hashSpelling(false, "anything"),
        "anything",
    ));

    // 33 spellings -> 33 dense entries (264 B) + 64 u16 buckets (128 B) = 392 B (was 3,072 B).
    const entries_33 = comptime blk: {
        var buf: [33]scanner.LongSlot = undefined;
        for (0..33) |i| {
            buf[i] = .{
                .name = std.fmt.comptimePrint("option-{d:0>2}", .{i}),
                .match = .{ .option = .{ .id = @intCast(i), .mode = .required } },
            };
        }
        break :blk buf;
    };
    const T33 = options.SpellingTable(&entries_33, false);
    try std.testing.expectEqual(@as(usize, 33), T33.entries.len);
    try std.testing.expectEqual(@as(usize, 64), T33.buckets.len);
    try std.testing.expectEqual(@as(usize, 264), @sizeOf(@TypeOf(T33.entries)));
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(@TypeOf(T33.buckets)));
    for (entries_33, 0..) |e, i| {
        const h = scanner.hashSpelling(false, e.name);
        const found = scanner.probeLongSlots(false, &T33.names, &T33.entries, &T33.buckets, T33.mask, h, e.name).?;
        try std.testing.expectEqual(@as(u16, @intCast(i)), found.id);
        try std.testing.expect(!found.negated);
    }
}
