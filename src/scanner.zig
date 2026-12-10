const std = @import("std");

pub const ValueMode = enum(u2) { none, required, optional_inline };

/// What an option spelling refers to, as decided by the caller's resolver.
pub const Match = union(enum) {
    help,
    option: struct {
        id: u16,
        scope: u8 = 0,
        mode: ValueMode,
    },
    negated: struct {
        id: u16,
        scope: u8 = 0,
    },
};

/// Stateless option spelling resolver passed to `ArgScanner.next`.
///
///   resolveLong(text: []const u8) ?Match   // name as typed, without `--`
///   resolveShort(c: u8) ?Match
pub const Resolver = struct {
    resolveLong: *const fn (text: []const u8) ?Match,
    resolveShort: *const fn (c: u8) ?Match,
};

/// An option as typed: a long name without `--` and `=value`, or a short letter.
pub const OptionName = union(enum) {
    long: []const u8,
    short: u8,

    pub fn format(self: OptionName, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .long => |name| try w.print("--{s}", .{name}),
            .short => |c| try w.print("-{c}", .{c}),
        }
    }
};

pub const Token = union(enum) {
    help,
    end_options,
    unknown,
    positional: struct {
        index: usize,
        value: []const u8,
    },
    option: struct {
        value: ?[]const u8,
        id: u16,
        scope: u8,
        negated: bool,
    },
};

/// Owns argv syntax: dashes, `=value`, short bundles, `--`, and value consumption.
/// A `Resolver` decides what each spelling means.
pub const ArgScanner = struct {
    args: []const []const u8,
    i: usize = 0,
    short_i: usize = 0,
    /// Index in `args` of the most recently yielded `.option` or `.unknown` token.
    token_index: usize = 0,
    /// Short option letter for the most recently yielded short `.option` or `.unknown` token.
    last_short: u8 = 0,
    stop_options: bool = false,

    pub fn init(args: []const []const u8) ArgScanner {
        return .{ .args = args };
    }

    /// Reconstruct the option spelling as typed for the most recently yielded
    /// `.option` or `.unknown` token. Called only on the error path.
    pub fn optionName(self: *const ArgScanner) OptionName {
        const arg = self.args[self.token_index];
        if (arg.len > 2 and arg[0] == '-' and arg[1] == '-') {
            const body = arg[2..];
            const eq = std.mem.indexOfScalar(u8, body, '=');
            return .{ .long = if (eq) |e| body[0..e] else body };
        }
        return .{ .short = self.last_short };
    }

    /// Consume the next argument as a value, whatever it looks like.
    fn takeValue(self: *ArgScanner) ?[]const u8 {
        if (self.i >= self.args.len) return null;
        defer self.i += 1;
        return self.args[self.i];
    }

    pub fn next(self: *ArgScanner, resolver: Resolver) ?Token {
        while (self.i < self.args.len) {
            const arg = self.args[self.i];
            const index = self.i;

            if (self.short_i != 0) return self.nextShort(resolver);

            if (self.stop_options) {
                self.i += 1;
                return .{ .positional = .{ .index = index, .value = arg } };
            }

            if (std.mem.eql(u8, arg, "--")) {
                self.stop_options = true;
                self.i += 1;
                return .end_options;
            }

            if (arg.len > 2 and arg[0] == '-' and arg[1] == '-') {
                const body = arg[2..];
                const eq = std.mem.indexOfScalar(u8, body, '=');
                const typed = if (eq) |e| body[0..e] else body;
                var value: ?[]const u8 = if (eq) |e| body[e + 1 ..] else null;
                self.i += 1;
                self.token_index = index;

                const match = resolver.resolveLong(typed) orelse return .unknown;
                switch (match) {
                    .help => return .help,
                    .option => |o| {
                        if (value == null and o.mode == .required) value = self.takeValue();
                        return .{ .option = .{ .value = value, .id = o.id, .scope = o.scope, .negated = false } };
                    },
                    .negated => |o| {
                        return .{ .option = .{ .value = value, .id = o.id, .scope = o.scope, .negated = true } };
                    },
                }
            }

            if (arg.len >= 2 and arg[0] == '-') {
                self.short_i = 1;
                continue;
            }

            self.i += 1;
            return .{ .positional = .{ .index = index, .value = arg } };
        }

        return null;
    }

    /// One letter of a short bundle such as `-vdn`. A value-taking letter consumes the
    /// rest of the bundle (`-nfoo`) or, when required, the next argument.
    fn nextShort(self: *ArgScanner, resolver: Resolver) Token {
        const arg = self.args[self.i];
        const index = self.i;
        const c = arg[self.short_i];
        const rest = arg[self.short_i + 1 ..];
        self.token_index = index;
        self.last_short = c;

        const match = resolver.resolveShort(c) orelse {
            self.endBundle();
            return .unknown;
        };
        const o = switch (match) {
            .help => {
                self.endBundle();
                return .help;
            },
            .option => |o| o,
            .negated => unreachable,
        };

        var value: ?[]const u8 = null;
        if (o.mode == .none) {
            self.short_i += 1;
            if (rest.len == 0) self.endBundle();
        } else {
            self.endBundle();
            if (rest.len > 0) {
                value = rest;
            } else if (o.mode == .required) {
                value = self.takeValue();
            }
        }
        return .{ .option = .{ .value = value, .id = o.id, .scope = o.scope, .negated = false } };
    }

    fn endBundle(self: *ArgScanner) void {
        self.short_i = 0;
        self.i += 1;
    }
};
