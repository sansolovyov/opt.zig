const std = @import("std");
const scanner = @import("scanner.zig");

pub const ParseError = error{
    MissingValue,
    InvalidValue,
    UnknownOption,
    MissingCommand,
    UnknownCommand,
    Help,
    TooManyValues,
    TooManyPositionals,
};

pub const OptionName = scanner.OptionName;

/// Where a parse stopped. Pass one to a parse function to learn which argument failed;
/// it is reset at the start of every parse.
pub const Diagnostics = struct {
    pub const max_command_depth = 8;

    /// Index into args of the argument at fault; null when none is (missing command at the end).
    arg_index: ?usize = null,
    /// The option involved, as typed.
    option: ?OptionName = null,
    /// The offending text: an option's value, an extra positional, or an unknown command.
    value: ?[]const u8 = null,

    command_len: u8 = 0,
    command_buf: [max_command_depth][]const u8 = undefined,

    /// Reset diagnostic fields before a parse without overwriting `command_buf`.
    pub inline fn reset(self: *Diagnostics) void {
        self.arg_index = null;
        self.option = null;
        self.value = null;
        self.command_len = 0;
    }

    /// Commands entered before parsing stopped, outermost first, as typed. On
    /// `error.Help` pass this to `CommandParser.printUsage` to show the active command.
    pub fn commandPath(self: *const Diagnostics) []const []const u8 {
        return self.command_buf[0..self.command_len];
    }

    pub inline fn pushCommand(self: *Diagnostics, name: []const u8) void {
        // CommandParser rejects trees deeper than max_command_depth at comptime.
        self.command_buf[self.command_len] = name;
        self.command_len += 1;
    }

    /// One-line description of `err`, e.g. `invalid value 'abc' for --port`.
    pub fn write(self: *const Diagnostics, err: ParseError, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const option = self.option orelse OptionName{ .long = "" };
        const value = self.value orelse "";
        switch (err) {
            error.UnknownOption => try w.print("unknown option {f}", .{option}),
            error.MissingValue => try w.print("missing value for {f}", .{option}),
            error.InvalidValue => try w.print("invalid value '{s}' for {f}", .{ value, option }),
            error.TooManyValues => try w.print("too many values for {f}", .{option}),
            error.TooManyPositionals => try w.print("unexpected argument '{s}'", .{value}),
            error.UnknownCommand => try w.print("unknown command '{s}'", .{value}),
            error.MissingCommand => try w.writeAll("missing command"),
            error.Help => try w.writeAll("help requested"),
        }
    }
};
