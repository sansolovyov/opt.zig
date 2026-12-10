const std = @import("std");
const scanner = @import("scanner.zig");
const options = @import("options.zig");
const errors = @import("errors.zig");

const ParseError = errors.ParseError;
const Diagnostics = errors.Diagnostics;

// ---------------------------------------------------------------------------
// Command trees
//
// A command spec is either an option struct type (a leaf command) or a branch
// `.{ .options = Opts, .commands = .{ ... } }`.

pub fn isBranch(comptime node: anytype) bool {
    return @TypeOf(node) != type;
}

pub fn NodeOptions(comptime node: anytype) type {
    return if (isBranch(node)) node.options else node;
}

pub fn commandNames(comptime commands: anytype) []const []const u8 {
    return @typeInfo(@TypeOf(commands)).@"struct".field_names;
}

pub fn CommandUnion(comptime commands: anytype) type {
    const names = commandNames(commands);
    comptime var types: [names.len]type = undefined;
    inline for (names, 0..) |name, i| types[i] = Payload(@field(commands, name));
    return @Union(.auto, std.meta.FieldEnum(@TypeOf(commands)), names, &types, &@splat(.{}));
}

fn Payload(comptime node: anytype) type {
    if (comptime !isBranch(node)) return node;
    return struct {
        options: node.options,
        command_name: []const u8,
        command_index: usize,
        command: CommandUnion(node.commands),
    };
}

/// Indices into `parent scopes ++ .{command options}` visible inside a command: the
/// global options and the command's own. This is the one definition of visibility;
/// parsing, validation, and help all derive from it.
pub fn visibleAfter(comptime depth: usize) []const usize {
    return &.{ 0, depth };
}

pub fn childScopes(comptime scopes: []const type, comptime Child: type) []const type {
    return pick(type, scopes ++ &[_]type{Child}, visibleAfter(scopes.len));
}

/// Select `items` by index; used with `visibleAfter` for scopes and anything parallel to them.
pub fn pick(comptime E: type, comptime items: []const E, comptime indices: []const usize) []const E {
    comptime {
        var out: [indices.len]E = undefined;
        for (indices, 0..) |src, i| out[i] = items[src];
        const final = out;
        return &final;
    }
}

fn childPtrs(comptime scopes: []const type, comptime Child: type, ptrs: options.Ptrs(scopes), child: *Child) options.Ptrs(childScopes(scopes, Child)) {
    var out: options.Ptrs(childScopes(scopes, Child)) = undefined;
    inline for (comptime visibleAfter(scopes.len), 0..) |src, i| {
        out[i] = if (src == scopes.len) child else ptrs[src];
    }
    return out;
}

/// Validate every set of options visible together, and the tree depth.
pub fn validateTree(comptime Hooks: type, comptime scopes: []const type, comptime commands: anytype, comptime depth: usize) void {
    options.View(Hooks, scopes).validate();
    if (commandNames(commands).len > 0 and depth >= Diagnostics.max_command_depth) {
        @compileError("command tree deeper than " ++ std.fmt.comptimePrint("{d}", .{Diagnostics.max_command_depth}));
    }
    inline for (commandNames(commands)) |name| {
        const node = @field(commands, name);
        const child = childScopes(scopes, NodeOptions(node));
        if (comptime isBranch(node)) {
            validateTree(Hooks, child, node.commands, depth + 1);
        } else {
            options.View(Hooks, child).validate();
        }
    }
}

// ---------------------------------------------------------------------------
// Parsing

pub const Positionals = struct {
    buf: [][]const u8,
    len: usize = 0,

    fn append(self: *Positionals, value: []const u8) error{TooManyPositionals}!void {
        if (self.len >= self.buf.len) return error.TooManyPositionals;
        self.buf[self.len] = value;
        self.len += 1;
    }

    pub fn slice(self: *const Positionals) []const []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Found = struct {
    name: []const u8,
    index: usize,
};

fn OutCommand(comptime commands: anytype) type {
    return if (commandNames(commands).len > 0) *CommandUnion(commands) else void;
}

fn LevelResult(comptime commands: anytype) type {
    return if (commandNames(commands).len > 0) Found else void;
}

fn fail(diag: ?*Diagnostics, index: ?usize, option: ?errors.OptionName, value: ?[]const u8, err: ParseError) ParseError {
    if (diag) |d| {
        d.arg_index = index;
        d.option = option;
        d.value = value;
    }
    return err;
}

fn failOption(diag: ?*Diagnostics, sc: *const scanner.ArgScanner, value: ?[]const u8, err: ParseError) ParseError {
    if (diag) |d| {
        d.arg_index = sc.token_index;
        d.option = sc.optionName();
        d.value = value;
    }
    return err;
}

/// Parse one level: options visible in `scopes` and positionals until the args end or,
/// when `commands` is non-empty, until a command name hands off to the next level.
/// Initializes the matched command variant directly into `out_command`.
pub fn parseLevel(
    comptime Hooks: type,
    comptime scopes: []const type,
    comptime commands: anytype,
    ptrs: options.Ptrs(scopes),
    sc: *scanner.ArgScanner,
    positionals: *Positionals,
    diag: ?*Diagnostics,
    out_command: OutCommand(commands),
) ParseError!LevelResult(commands) {
    const V = options.View(Hooks, scopes);
    const has_commands = comptime commandNames(commands).len > 0;
    const Union = if (has_commands) CommandUnion(commands) else void;

    while (sc.next(V.resolver)) |token| switch (token) {
        .help => return ParseError.Help,
        .end_options => if (has_commands) return fail(diag, null, null, null, ParseError.MissingCommand),
        .unknown => return failOption(diag, sc, null, ParseError.UnknownOption),
        .option => |o| V.bind(ptrs, o.scope, o.id, o.negated, o.value) catch |e| return failOption(diag, sc, o.value, e),
        .positional => |p| if (!has_commands) {
            positionals.append(p.value) catch |e| return fail(diag, p.index, null, p.value, e);
        } else {
            inline for (comptime commandNames(commands)) |name| {
                if (options.matchSpelling(comptime options.isStrictKebab(Hooks), comptime options.kebab(name), p.value)) {
                    if (diag) |d| d.pushCommand(p.value);
                    out_command.* = @unionInit(Union, name, undefined);
                    try parseCommand(Hooks, scopes, @field(commands, name), ptrs, sc, positionals, diag, &@field(out_command.*, name));
                    return .{
                        .name = p.value,
                        .index = p.index,
                    };
                }
            }
            return fail(diag, p.index, null, p.value, ParseError.UnknownCommand);
        },
    };

    if (has_commands) return fail(diag, null, null, null, ParseError.MissingCommand) else return;
}

fn parseCommand(
    comptime Hooks: type,
    comptime scopes: []const type,
    comptime node: anytype,
    ptrs: options.Ptrs(scopes),
    sc: *scanner.ArgScanner,
    positionals: *Positionals,
    diag: ?*Diagnostics,
    out: *Payload(node),
) ParseError!void {
    const Opts = NodeOptions(node);
    if (comptime !isBranch(node)) {
        out.* = .{};
        const child = childPtrs(scopes, Opts, ptrs, out);
        return parseLevel(Hooks, childScopes(scopes, Opts), .{}, child, sc, positionals, diag, {});
    }
    out.options = .{};
    const child = childPtrs(scopes, Opts, ptrs, &out.options);
    const found = try parseLevel(Hooks, childScopes(scopes, Opts), node.commands, child, sc, positionals, diag, &out.command);
    out.command_name = found.name;
    out.command_index = found.index;
}
