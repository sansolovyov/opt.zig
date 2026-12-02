const std = @import("std");

pub const ValueMode = enum { none, required, optional_inline };

/// Longest long-option name (without `--`) the scanner normalizes; option structs are
/// validated against it at comptime.
pub const max_name_len = 128;

pub const OptionKey = union(enum) {
    long: []const u8,
    short: u8,
};

pub const OptionToken = struct {
    index: usize,
    key: OptionKey,
    negated: bool = false,
    value: ?[]const u8 = null,
};

pub const ArgToken = union(enum) {
    help,
    end_options,
    positional: struct {
        index: usize,
        value: []const u8,
    },
    option: OptionToken,
};

/// Owns argv tokenization: dash syntax, short bundles, --, help, and value consumption.
/// Callers supply value-mode and negation lookup so the scanner can stay syntax-focused
/// while parsers decide what each emitted token means.
pub const ArgScanner = struct {
    args: []const []const u8,
    i: usize = 0,
    short_i: usize = 0,
    stop_options: bool = false,
    name_buf: [max_name_len]u8 = undefined,

    pub fn init(args: []const []const u8, start_index: usize) ArgScanner {
        return .{ .args = args, .i = start_index };
    }

    fn takeRequiredValue(self: *ArgScanner) ?[]const u8 {
        if (self.i + 1 >= self.args.len) return null;
        self.i += 1;
        return self.args[self.i];
    }

    pub fn next(self: *ArgScanner, resolver: anytype) ?ArgToken {
        while (self.i < self.args.len) {
            const arg = self.args[self.i];

            if (self.short_i != 0) {
                const current_index = self.i;
                const short = arg[self.short_i];
                const mode = resolver.shortValueMode(short);

                switch (mode orelse .none) {
                    .none => {
                        self.short_i += 1;
                        if (self.short_i >= arg.len) {
                            self.short_i = 0;
                            self.i += 1;
                        }
                        return .{ .option = .{ .index = current_index, .key = .{ .short = short } } };
                    },
                    .required, .optional_inline => |value_mode| {
                        var value: ?[]const u8 = null;
                        if (self.short_i + 1 < arg.len) {
                            value = arg[self.short_i + 1 ..];
                        } else if (value_mode == .required) {
                            value = self.takeRequiredValue();
                        }

                        self.short_i = 0;
                        self.i += 1;
                        return .{ .option = .{ .index = current_index, .key = .{ .short = short }, .value = value } };
                    },
                }
            }

            if (arg.len == 0) {
                self.i += 1;
                continue;
            }

            const current_index = self.i;

            if (self.stop_options) {
                self.i += 1;
                return .{ .positional = .{ .index = current_index, .value = arg } };
            }

            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                self.i += 1;
                return .help;
            }

            if (std.mem.eql(u8, arg, "--")) {
                self.stop_options = true;
                self.i += 1;
                return .end_options;
            }

            if (arg.len > 2 and arg[0] == '-' and arg[1] == '-') {
                var name: []const u8 = arg[2..];
                var value: ?[]const u8 = null;

                if (std.mem.indexOfScalar(u8, name, '=')) |eq| {
                    value = name[eq + 1 ..];
                    name = name[0..eq];
                }

                const norm_name = normalizeName(name, &self.name_buf);
                // The full name wins; `no_` is a negation only when no option has the full name.
                const mode = resolver.longValueMode(norm_name);
                if (mode == null and std.mem.startsWith(u8, norm_name, "no_") and resolver.longNegatable(norm_name[3..])) {
                    self.i += 1;
                    return .{ .option = .{ .index = current_index, .key = .{ .long = norm_name[3..] }, .negated = true, .value = value } };
                }

                if (value == null and mode == .required) {
                    value = self.takeRequiredValue();
                }

                self.i += 1;
                return .{ .option = .{ .index = current_index, .key = .{ .long = norm_name }, .value = value } };
            }

            if (arg.len >= 2 and arg[0] == '-' and arg[1] != '-') {
                self.short_i = 1;
                continue;
            }

            self.i += 1;
            return .{ .positional = .{ .index = current_index, .value = arg } };
        }

        return null;
    }
};

fn normalizeName(name: []const u8, buf: []u8) []const u8 {
    // Longer than any valid option: return as-is so it cannot match a truncated name.
    if (name.len > buf.len) return name;
    for (name, 0..) |c, j| buf[j] = if (c == '-') '_' else c;
    return buf[0..name.len];
}
