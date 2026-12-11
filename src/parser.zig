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
// `.{ .options = Opts, .commands = .{ ... } }` (`.options` defaults to `EmptyOptions`).

pub const EmptyOptions = struct {};

const spec_keys = [_][]const u8{ "name", "desc", "global", "hooks", "commands" };
const branch_keys = [_][]const u8{ "options", "commands" };

pub fn isBranch(comptime node: anytype) bool {
    return @TypeOf(node) != type;
}

pub fn NodeOptions(comptime node: anytype) type {
    if (!isBranch(node)) return node;
    return if (@hasField(@TypeOf(node), "options")) node.options else EmptyOptions;
}

pub fn commandNames(comptime commands: anytype) []const []const u8 {
    return @typeInfo(@TypeOf(commands)).@"struct".field_names;
}

pub fn CommandUnion(comptime commands: anytype) type {
    const names = commandNames(commands);
    @setEvalBranchQuota(options.evalQuota(names.len));
    comptime var types: [names.len]type = undefined;
    inline for (names, 0..) |name, i| types[i] = Payload(@field(commands, name));
    return @Union(.auto, std.meta.FieldEnum(@TypeOf(commands)), names, &types, &@splat(.{}));
}

fn Payload(comptime node: anytype) type {
    if (comptime !isBranch(node)) return node;
    return struct {
        options: NodeOptions(node),
        command_name: []const u8,
        command_index: usize,
        command: CommandUnion(node.commands),
    };
}

pub fn validateSpec(comptime spec: anytype) void {
    comptime {
        const Spec = @TypeOf(spec);
        if (@typeInfo(Spec) != .@"struct") {
            @compileError("CommandParser spec must be a struct");
        }
        for (@typeInfo(Spec).@"struct".field_names) |key| {
            for (spec_keys) |known| {
                if (std.mem.eql(u8, key, known)) break;
            } else @compileError("unknown CommandParser spec field ." ++ key ++
                "; expected name, desc, global, hooks, or commands");
        }
        if (!@hasField(Spec, "global")) @compileError("CommandParser spec requires .global");
        if (@TypeOf(spec.global) != type) @compileError("CommandParser .global must be a type");
        if (!@hasField(Spec, "commands")) @compileError("CommandParser spec requires .commands");
        if (@hasField(Spec, "hooks") and @TypeOf(spec.hooks) != type) {
            @compileError("CommandParser .hooks must be a type");
        }
        if (@hasField(Spec, "name")) _ = @as([]const u8, spec.name);
        if (@hasField(Spec, "desc")) _ = @as([]const u8, spec.desc);
    }
}

/// Validate every set of options visible together (global alone at the root, and global
/// paired with each command's own options), command names, branch shapes, and tree depth.
pub fn validateTree(comptime Hooks: type, comptime Global: type, comptime commands: anytype) void {
    options.View(Hooks, &.{Global}).validate();
    validateCommands(Hooks, Global, commands, 0);
}

fn validateCommandName(comptime name: []const u8) void {
    if (name.len == 0) {
        @compileError("command name must not be empty");
    }
    if (name[0] == '-') {
        @compileError("command name must not start with '-': " ++ name);
    }
    for (name) |c| {
        if (c <= ' ') {
            @compileError("invalid character in command name: " ++ name);
        }
    }
}

fn validateBranch(comptime name: []const u8, comptime node: anytype) void {
    const Node = @TypeOf(node);
    if (@typeInfo(Node) != .@"struct") {
        @compileError("command '" ++ name ++ "' must be an option struct type or a branch struct");
    }
    for (@typeInfo(Node).@"struct".field_names) |key| {
        for (branch_keys) |known| {
            if (std.mem.eql(u8, key, known)) break;
        } else @compileError("unknown branch field ." ++ key ++ " on command '" ++ name ++
            "'; expected options or commands");
    }
    if (!@hasField(Node, "commands")) {
        @compileError("command branch '" ++ name ++ "' requires .commands");
    }
    if (@hasField(Node, "options") and @TypeOf(node.options) != type) {
        @compileError("command branch '" ++ name ++ "' .options must be a type");
    }
}

fn cmdLess(canonicals: []const []const u8, a_idx: usize, b_idx: usize) bool {
    return switch (std.mem.order(u8, canonicals[a_idx], canonicals[b_idx])) {
        .lt => true,
        .gt => false,
        .eq => a_idx < b_idx,
    };
}

fn siftDownCommands(canonicals: []const []const u8, order: []usize, root_in: usize, end: usize) void {
    var root = root_in;
    while (root * 2 + 1 < end) {
        const left = root * 2 + 1;
        var swap_idx = root;
        if (cmdLess(canonicals, order[swap_idx], order[left])) {
            swap_idx = left;
        }
        if (left + 1 < end and cmdLess(canonicals, order[swap_idx], order[left + 1])) {
            swap_idx = left + 1;
        }
        if (swap_idx == root) return;
        std.mem.swap(usize, &order[root], &order[swap_idx]);
        root = swap_idx;
    }
}

fn validateCommandNamesDisjoint(comptime names: []const []const u8) void {
    comptime {
        const n = names.len;
        @setEvalBranchQuota(options.evalQuota(n));
        var canonicals: [n][]const u8 = undefined;
        for (names, 0..) |name, i| {
            validateCommandName(name);
            canonicals[i] = options.kebab(name);
        }
        if (n <= 1) return;

        var order: [n]usize = undefined;
        for (0..n) |i| order[i] = i;

        var start: usize = n / 2;
        while (start > 0) {
            start -= 1;
            siftDownCommands(&canonicals, &order, start, n);
        }
        var end: usize = n;
        while (end > 1) {
            end -= 1;
            std.mem.swap(usize, &order[0], &order[end]);
            siftDownCommands(&canonicals, &order, 0, end);
        }

        for (order[0 .. n - 1], order[1..n]) |ia, ib| {
            if (std.mem.eql(u8, canonicals[ia], canonicals[ib])) {
                @compileError("duplicate command '" ++ canonicals[ia] ++ "'");
            }
        }
    }
}

fn validateCommands(comptime Hooks: type, comptime Global: type, comptime commands: anytype, comptime depth: usize) void {
    if (@typeInfo(@TypeOf(commands)) != .@"struct") {
        @compileError("commands must be a struct");
    }
    const names = commandNames(commands);
    if (names.len == 0) {
        @compileError("commands must declare at least one command");
    }
    if (depth >= Diagnostics.max_command_depth) {
        @compileError("command tree deeper than " ++ std.fmt.comptimePrint("{d}", .{Diagnostics.max_command_depth}));
    }
    @setEvalBranchQuota(options.evalQuota(names.len));
    validateCommandNamesDisjoint(names);
    for (names) |name| {
        const node = @field(commands, name);
        if (comptime isBranch(node)) validateBranch(name, node);
        options.View(Hooks, &.{ Global, NodeOptions(node) }).validate();
        if (comptime isBranch(node)) {
            validateCommands(Hooks, Global, node.commands, depth + 1);
        }
    }
}

// ---------------------------------------------------------------------------
// Parsing

pub const Positionals = struct {
    buf: [][]const u8,
    len: usize = 0,

    inline fn append(self: *Positionals, value: []const u8) error{TooManyPositionals}!void {
        if (self.len >= self.buf.len) return error.TooManyPositionals;
        self.buf[self.len] = value;
        self.len += 1;
    }

    pub inline fn slice(self: *const Positionals) []const []const u8 {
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

inline fn fail(diag: ?*Diagnostics, index: ?usize, option: ?errors.OptionName, value: ?[]const u8, err: ParseError) ParseError {
    @branchHint(.cold);
    if (diag) |d| {
        d.arg_index = index;
        d.option = option;
        d.value = value;
    }
    return err;
}

inline fn failOption(
    diag: ?*Diagnostics,
    args: []const []const u8,
    token_index: usize,
    last_short: u8,
    value: ?[]const u8,
    err: ParseError,
) ParseError {
    @branchHint(.cold);
    if (diag) |d| {
        d.arg_index = token_index;
        d.option = scanner.ArgScanner.reconstructOptionName(args, token_index, last_short);
        d.value = value;
    }
    return err;
}

pub fn CommandLookup(comptime Hooks: type, comptime commands: anytype) type {
    return struct {
        const names = commandNames(commands);
        const strict = options.isStrictKebab(Hooks);
        const Table = options.SpellingTable(if (names.len <= 8) &.{} else buildEntries(), strict);

        fn buildEntries() []const scanner.LongSlot {
            comptime {
                @setEvalBranchQuota(options.evalQuota(names.len));
                var buf: [names.len]scanner.LongSlot = undefined;
                for (names, 0..) |name, idx| {
                    buf[idx] = .{
                        .name = options.kebab(name),
                        .match = .{ .option = .{ .id = @intCast(idx), .mode = .none } },
                    };
                }
                const final = buf;
                return &final;
            }
        }

        pub inline fn find(text: []const u8) ?u16 {
            if (comptime names.len <= 8) {
                inline for (names, 0..) |name, idx| {
                    if (scanner.matchComptime(strict, comptime options.kebab(name), text)) return @intCast(idx);
                }
                return null;
            }
            if (text.len == 0) return null;
            const h = scanner.hashSpelling(strict, text);
            var idx: usize = h & Table.mask;
            while (true) : (idx = (idx + 1) & Table.mask) {
                const slot = Table.slots[idx];
                if (slot.name.len == 0) return null;
                if (scanner.matchCanonical(strict, slot.name, text)) return slot.match.option.id;
            }
        }
    };
}

inline fn packScopePtrs(comptime scopes: []const type, ptrs: options.Ptrs(scopes)) [scopes.len][*]u8 {
    var raw: [scopes.len][*]u8 = undefined;
    inline for (scopes, 0..) |S, i| {
        raw[i] = if (comptime @sizeOf(S) == 0) @ptrFromInt(16) else @ptrCast(ptrs[i]);
    }
    return raw;
}

/// Non-generic runtime parser for a scope set without subcommands.
/// Compiled once regardless of how many option structs or fields exist.
pub fn parseOptionsRuntime(
    resolver: *const scanner.Resolver,
    field_tables: []const []const options.FieldDesc,
    scope_ptrs: []const [*]u8,
    sc: *scanner.ArgScanner,
    positionals: *Positionals,
    diag: ?*Diagnostics,
) ParseError!void {
    while (sc.next(resolver)) |token| switch (token) {
        .help => return ParseError.Help,
        .end_options => {
            const start_idx = sc.i;
            const rem = sc.takeRemaining();
            if (positionals.len + rem.len > positionals.buf.len) {
                const bad = positionals.buf.len - positionals.len;
                return fail(diag, start_idx + bad, null, rem[bad], ParseError.TooManyPositionals);
            }
            if (rem.len > 0) {
                @memcpy(positionals.buf[positionals.len..][0..rem.len], rem);
                positionals.len += rem.len;
            }
            return;
        },
        .unknown => return failOption(diag, sc.args, sc.token_index, sc.last_short, null, ParseError.UnknownOption),
        .option => |o| {
            const desc = &field_tables[o.scope][o.id];
            options.bindField(scope_ptrs[o.scope], desc, o.negated, o.has_value, sc.value) catch |e|
                return failOption(diag, sc.args, sc.token_index, sc.last_short, if (o.has_value) sc.value else null, e);
        },
        .positional => {
            const pos_index = sc.token_index;
            const pos_val = sc.args[pos_index];
            positionals.append(pos_val) catch |e| return fail(diag, pos_index, null, pos_val, e);
        },
    };
}

/// Non-generic runtime parser for a command level: consumes options until a command
/// positional is encountered, or fails with `MissingCommand`.
fn parseUntilCommand(
    resolver: *const scanner.Resolver,
    field_tables: []const []const options.FieldDesc,
    scope_ptrs: []const [*]u8,
    sc: *scanner.ArgScanner,
    diag: ?*Diagnostics,
) ParseError!Found {
    while (sc.next(resolver)) |token| switch (token) {
        .help => return ParseError.Help,
        .end_options => return fail(diag, null, null, null, ParseError.MissingCommand),
        .unknown => return failOption(diag, sc.args, sc.token_index, sc.last_short, null, ParseError.UnknownOption),
        .option => |o| {
            const desc = &field_tables[o.scope][o.id];
            options.bindField(scope_ptrs[o.scope], desc, o.negated, o.has_value, sc.value) catch |e|
                return failOption(diag, sc.args, sc.token_index, sc.last_short, if (o.has_value) sc.value else null, e);
        },
        .positional => {
            const pos_index = sc.token_index;
            return .{
                .name = sc.args[pos_index],
                .index = pos_index,
            };
        },
    };
    return fail(diag, null, null, null, ParseError.MissingCommand);
}

/// Parse one level: options visible in `scopes` and positionals until the args end or,
/// when `commands` is non-empty, until a command name hands off to the next level.
/// Initializes the matched command variant directly into `out_command`.
pub inline fn parseLevel(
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
    V.validate();
    const names = comptime commandNames(commands);
    comptime @setEvalBranchQuota(options.evalQuota(names.len));
    const has_commands = names.len > 0;
    const raw_ptrs = packScopePtrs(scopes, ptrs);

    if (!has_commands) {
        return parseOptionsRuntime(&V.resolver, &V.field_tables, &raw_ptrs, sc, positionals, diag);
    }

    const Union = CommandUnion(commands);
    const pos = try parseUntilCommand(&V.resolver, &V.field_tables, &raw_ptrs, sc, diag);
    const cmd_id = CommandLookup(Hooks, commands).find(pos.name) orelse
        return fail(diag, pos.index, null, pos.name, ParseError.UnknownCommand);
    if (diag) |d| d.pushCommand(pos.name);
    switch (cmd_id) {
        inline 0...names.len - 1 => |idx| {
            const name = names[idx];
            const child = @field(commands, name);
            out_command.* = @unionInit(Union, name, undefined);
            try parseCommand(Hooks, scopes[0], child, ptrs[0], sc, positionals, diag, &@field(out_command.*, name));
            return pos;
        },
        else => unreachable,
    }
}

fn hasMultiField(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    if (options.isMulti(T)) return true;
    const fields = @typeInfo(T).@"struct".field_types;
    @setEvalBranchQuota(options.evalQuota(fields.len));
    for (fields) |F| {
        if (hasMultiField(F)) return true;
    }
    return false;
}

inline fn initOptions(comptime T: type, ptr: *T) void {
    if (comptime !hasMultiField(T)) {
        ptr.* = .{};
        return;
    }
    initOptionsFrom(T, ptr, T{});
}

fn initOptionsFrom(comptime T: type, ptr: *T, comptime def: T) void {
    const info = @typeInfo(T).@"struct";
    comptime @setEvalBranchQuota(options.evalQuota(info.field_names.len));
    inline for (info.field_names, info.field_types) |name, F| {
        if (comptime options.isMulti(F)) {
            const f_def = @field(def, name);
            @field(ptr.*, name).len = f_def.len;
            if (comptime f_def.len > 0) {
                @memcpy(@field(ptr.*, name).buffer[0..f_def.len], f_def.buffer[0..f_def.len]);
            }
        } else if (comptime hasMultiField(F)) {
            initOptionsFrom(F, &@field(ptr.*, name), @field(def, name));
        } else {
            @field(ptr.*, name) = @field(def, name);
        }
    }
}

fn parseCommand(
    comptime Hooks: type,
    comptime Global: type,
    comptime node: anytype,
    global: *Global,
    sc: *scanner.ArgScanner,
    positionals: *Positionals,
    diag: ?*Diagnostics,
    out: *Payload(node),
) ParseError!void {
    const Opts = NodeOptions(node);
    const scopes: []const type = &.{ Global, Opts };
    if (comptime !isBranch(node)) {
        initOptions(Opts, out);
        return parseLevel(Hooks, scopes, .{}, .{ global, out }, sc, positionals, diag, {});
    }
    initOptions(Opts, &out.options);
    const found = try parseLevel(Hooks, scopes, node.commands, .{ global, &out.options }, sc, positionals, diag, &out.command);
    out.command_name = found.name;
    out.command_index = found.index;
}
