const std = @import("std");
const options = @import("options.zig");
const parser = @import("parser.zig");

/// Help text, rendered at comptime from option specs and command trees.
const Entry = struct {
    left: []const u8,
    right: []const u8 = "",
};

const help_entry = Entry{ .left = "-h, --help", .right = "Show this help" };

/// Help column for option tables: at least 28 wide, wider when a name needs it.
const min_option_width = 28;

/// Help text for one or more option structs parsed together, as printed by `printUsage`
/// and `printUsageScopes`.
pub fn scopesHelp(comptime scopes: []const type, comptime Hooks: type) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        options.View(Hooks, scopes).validate();
        var out: []const u8 = "";
        if (scopes.len > 0 and @hasDecl(scopes[0], "about")) {
            const about = scopes[0].about;
            if (@hasField(@TypeOf(about), "name")) {
                out = out ++ about.name;
                if (@hasField(@TypeOf(about), "desc")) out = out ++ " - " ++ about.desc;
                out = out ++ "\n\n";
            } else if (@hasField(@TypeOf(about), "desc")) {
                out = out ++ about.desc ++ "\n\n";
            }
            if (@hasField(@TypeOf(about), "usage")) out = out ++ about.usage ++ "\n";
        }
        var total_entries: usize = 1;
        for (scopes) |S| total_entries += optionEntries(S, Hooks).len;
        var entries: [total_entries]Entry = undefined;
        var pos: usize = 0;
        for (scopes) |S| {
            const slice = optionEntries(S, Hooks);
            @memcpy(entries[pos..][0..slice.len], slice);
            pos += slice.len;
        }
        entries[pos] = help_entry;
        return out ++ "Options:\n" ++ table(&entries, optionWidth(&entries));
    }
}

/// Help text for a command, split into its command-specific prefix and the shared
/// global options section so commands with the same column width share one `.rodata`
/// literal for global options.
pub const CommandHelp = struct {
    local: []const u8,
    global: []const u8,

    pub fn write(self: CommandHelp, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.local.len > 0) try w.writeAll(self.local);
        return w.writeAll(self.global);
    }
};

/// Help text for the command at `path` (canonical field names; empty for the root).
pub fn commandHelp(comptime spec: anytype, comptime Hooks: type, comptime path: []const []const u8) CommandHelp {
    comptime {
        @setEvalBranchQuota(100_000);
        const node = walk(spec.commands, path, 1, .{
            .scopes = &.{spec.global},
            .depths = &.{0},
            .desc = if (@hasField(@TypeOf(spec), "desc")) spec.desc else null,
        });
        const scopes = node.scopes;
        const depths = node.depths;

        var local: []const u8 = "";
        if (@hasField(@TypeOf(spec), "name")) {
            local = local ++ usageLine(spec.name, path, node.commands != null);
        }
        if (node.desc) |d| local = local ++ d ++ "\n\n";
        if (node.commands) |commands| {
            local = local ++ "Commands:\n" ++ table(commands, commandWidth(commands)) ++ "\n";
        }

        // One width for all option tables so their help columns line up.
        var width: usize = optionWidth(&.{help_entry});
        for (scopes) |S| width = @max(width, optionWidth(optionEntries(S, Hooks)));

        // The command's own options first; global options (and help) live in `.global`.
        var i = scopes.len;
        while (i > 1) {
            i -= 1;
            const entries = optionEntries(scopes[i], Hooks);
            if (entries.len == 0) continue;
            local = local ++ scopeLabel(path, depths[i]) ++ ":\n" ++ table(entries, width) ++ "\n";
        }
        return .{
            .local = local,
            .global = globalSection(spec.global, Hooks, width),
        };
    }
}

fn usageLine(comptime name: []const u8, comptime path: []const []const u8, comptime has_commands: bool) []const u8 {
    const prefix = "Usage: ";
    const suffix = if (has_commands) " <command> [options]\n\n" else " [options]\n\n";
    var total: usize = prefix.len + name.len + suffix.len;
    for (path) |segment| total += 1 + segment.len;
    var buf: [total]u8 = @splat(' ');
    var pos: usize = 0;
    @memcpy(buf[pos..][0..prefix.len], prefix);
    pos += prefix.len;
    @memcpy(buf[pos..][0..name.len], name);
    pos += name.len;
    for (path) |segment| {
        const seg = options.kebab(segment);
        pos += 1;
        @memcpy(buf[pos..][0..seg.len], seg);
        pos += seg.len;
    }
    @memcpy(buf[pos..][0..suffix.len], suffix);
    const final = buf;
    return &final;
}

fn globalSection(comptime Global: type, comptime Hooks: type, comptime width: usize) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        const global_entries = optionEntries(Global, Hooks);
        var entries: [global_entries.len + 1]Entry = undefined;
        @memcpy(entries[0..global_entries.len], global_entries);
        entries[global_entries.len] = help_entry;
        return "Global options:\n" ++ table(&entries, width);
    }
}

/// What help needs to know about a node of the command tree.
const Node = struct {
    /// Option structs visible at the node, and the path depth each comes from.
    scopes: []const type,
    depths: []const usize,
    desc: ?[]const u8,
    /// Subcommand entries; null for a leaf command.
    commands: ?[]const Entry = null,
};

fn walk(comptime commands: anytype, comptime path: []const []const u8, comptime depth: usize, comptime here: Node) Node {
    if (path.len == 0) {
        var node = here;
        const names = parser.commandNames(commands);
        var cmds: [names.len]Entry = undefined;
        for (names, 0..) |name, i| {
            const Opts = parser.NodeOptions(@field(commands, name));
            cmds[i] = .{ .left = options.kebab(name), .right = aboutDesc(Opts) orelse "" };
        }
        const final = cmds;
        node.commands = &final;
        return node;
    }
    const child = @field(commands, path[0]);
    const Opts = parser.NodeOptions(child);
    const next = Node{
        .scopes = parser.childScopes(here.scopes, Opts),
        .depths = parser.pick(usize, here.depths ++ &[_]usize{depth}, parser.visibleAfter(here.scopes.len)),
        .desc = aboutDesc(Opts),
    };
    if (parser.isBranch(child)) return walk(child.commands, path[1..], depth + 1, next);
    return next;
}

fn scopeLabel(comptime path: []const []const u8, comptime depth: usize) []const u8 {
    if (depth == 0) return "Global options";
    if (depth == path.len) return "Options";
    var total: usize = "options".len;
    for (path[0..depth]) |segment| total += segment.len + 1;
    var buf: [total]u8 = @splat(' ');
    var pos: usize = 0;
    for (path[0..depth]) |segment| {
        const seg = options.kebab(segment);
        @memcpy(buf[pos..][0..seg.len], seg);
        pos += seg.len + 1;
    }
    @memcpy(buf[pos..][0.."options".len], "options");
    const final = buf;
    return &final;
}

fn aboutDesc(comptime T: type) ?[]const u8 {
    if (!@hasDecl(T, "about")) return null;
    if (!@hasField(@TypeOf(T.about), "desc")) return null;
    return T.about.desc;
}

fn ScopeEntries(comptime T: type, comptime Hooks: type) type {
    return struct {
        const all_specs = options.Scope(Hooks, T).all_specs;
        pub const entries: [all_specs.len]Entry = build();

        fn build() [all_specs.len]Entry {
            comptime {
                @setEvalBranchQuota(100_000);
                var buf: [all_specs.len]Entry = undefined;
                for (all_specs, 0..) |s, i| {
                    const left = blk: {
                        const prefix: []const u8 = if (s.short) |c| "-" ++ [_]u8{c} ++ ", " else "    ";
                        const name = s.displayName();
                        if (s.mode == .none) break :blk prefix ++ name;
                        break :blk prefix ++ name ++ " <" ++ typeName(s.Value, Hooks) ++ ">";
                    };
                    const right = blk: {
                        const help = s.help orelse "";
                        const def = defaultText(T, s) orelse break :blk help;
                        break :blk if (help.len > 0) help ++ " (default: " ++ def ++ ")" else "(default: " ++ def ++ ")";
                    };
                    buf[i] = .{ .left = left, .right = right };
                }
                return buf;
            }
        }
    };
}

fn optionEntries(comptime T: type, comptime Hooks: type) []const Entry {
    return &ScopeEntries(T, Hooks).entries;
}

fn typeName(comptime T: type, comptime Hooks: type) []const u8 {
    if (T == []const u8) return "str";
    if (@typeInfo(T) == .optional) return typeName(@typeInfo(T).optional.child, Hooks);
    if (options.isCustomScalar(T, Hooks)) return shortTypeName(T);
    if (options.isMulti(T)) return typeName(T.Item, Hooks);
    return switch (@typeInfo(T)) {
        .int, .float => @typeName(T),
        .@"enum" => "enum",
        else => "value",
    };
}

/// Last segment of a type name: `std.Io.net.IpAddress` -> `IpAddress`.
fn shortTypeName(comptime T: type) []const u8 {
    const full = @typeName(T);
    const start = if (std.mem.lastIndexOfScalar(u8, full, '.')) |dot| dot + 1 else 0;
    return full[start..];
}

fn defaultText(comptime Root: type, comptime s: options.Spec) ?[]const u8 {
    const F = s.Field();
    if (F == []const u8) return options.defaultOf(Root, s);
    return switch (@typeInfo(F)) {
        .int, .float => if (options.defaultOf(Root, s)) |def| std.fmt.comptimePrint("{d}", .{def}) else null,
        .@"enum" => if (options.defaultOf(Root, s)) |def| @tagName(def) else null,
        // Flags, optionals, lists, and custom scalars have no useful default text.
        else => null,
    };
}

fn optionWidth(comptime entries: []const Entry) usize {
    var width: usize = min_option_width;
    for (entries) |e| width = @max(width, e.left.len + 2);
    return width;
}

fn commandWidth(comptime entries: []const Entry) usize {
    var width: usize = 0;
    for (entries) |e| width = @max(width, e.left.len + 2);
    return width;
}

fn table(comptime entries: []const Entry, comptime width: usize) []const u8 {
    comptime {
        var total: usize = 0;
        for (entries) |e| {
            total += 2 + (if (e.right.len > 0) width + e.right.len else e.left.len) + 1;
        }
        var buf: [total]u8 = @splat(' ');
        var pos: usize = 0;
        for (entries) |e| {
            @memcpy(buf[pos + 2 ..][0..e.left.len], e.left);
            if (e.right.len > 0) {
                @memcpy(buf[pos + 2 + width ..][0..e.right.len], e.right);
                pos += 2 + width + e.right.len;
            } else {
                pos += 2 + e.left.len;
            }
            buf[pos] = '\n';
            pos += 1;
        }
        const final = buf;
        return &final;
    }
}
