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
        @setEvalBranchQuota(1_000_000);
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
        var entries: []const Entry = &.{};
        for (scopes) |S| entries = entries ++ optionEntries(S, Hooks);
        entries = entries ++ &[_]Entry{help_entry};
        return out ++ "Options:\n" ++ table(entries, optionWidth(entries));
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
        @setEvalBranchQuota(1_000_000);
        const node = walk(spec.commands, path, 1, .{
            .scopes = &.{spec.global},
            .depths = &.{0},
            .desc = if (@hasField(@TypeOf(spec), "desc")) spec.desc else null,
        });
        const scopes = node.scopes;
        const depths = node.depths;

        var local: []const u8 = "";
        if (@hasField(@TypeOf(spec), "name")) {
            local = local ++ "Usage: " ++ spec.name;
            for (path) |segment| local = local ++ " " ++ options.kebab(segment);
            local = local ++ (if (node.commands != null) " <command>" else "") ++ " [options]\n\n";
        }
        if (node.desc) |d| local = local ++ d ++ "\n\n";
        if (node.commands) |commands| {
            local = local ++ "Commands:\n" ++ table(commands, commandWidth(commands)) ++ "\n";
        }

        // One width for all option tables so their help columns line up.
        var all: []const Entry = &.{help_entry};
        for (scopes) |S| all = all ++ optionEntries(S, Hooks);
        const width = optionWidth(all);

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

fn globalSection(comptime Global: type, comptime Hooks: type, comptime width: usize) []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        const entries = optionEntries(Global, Hooks) ++ &[_]Entry{help_entry};
        return "Global options:\n" ++ table(entries, width);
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
        node.commands = &.{};
        for (parser.commandNames(commands)) |name| {
            const Opts = parser.NodeOptions(@field(commands, name));
            node.commands = node.commands.? ++ &[_]Entry{.{ .left = options.kebab(name), .right = aboutDesc(Opts) orelse "" }};
        }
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
    var label: []const u8 = "";
    for (path[0..depth]) |segment| label = label ++ options.kebab(segment) ++ " ";
    return label ++ "options";
}

fn aboutDesc(comptime T: type) ?[]const u8 {
    if (!@hasDecl(T, "about")) return null;
    if (!@hasField(@TypeOf(T.about), "desc")) return null;
    return T.about.desc;
}

fn optionEntries(comptime T: type, comptime Hooks: type) []const Entry {
    var out: []const Entry = &.{};
    for (options.specs(T, Hooks)) |s| {
        var left: []const u8 = if (s.short) |c| "-" ++ [_]u8{c} ++ ", " else "    ";
        left = left ++ s.displayName();
        if (s.mode != .none) left = left ++ " <" ++ typeName(s.Value, Hooks) ++ ">";

        var right: []const u8 = s.help orelse "";
        if (defaultText(T, s)) |def| {
            right = right ++ (if (right.len > 0) " " else "") ++ "(default: " ++ def ++ ")";
        }
        out = out ++ &[_]Entry{.{ .left = left, .right = right }};
    }
    return out;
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
    const def = options.defaultOf(Root, s) orelse return null;
    if (F == []const u8) return def;
    return switch (@typeInfo(F)) {
        .int, .float => std.fmt.comptimePrint("{d}", .{def}),
        .@"enum" => @tagName(def),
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

fn spaces(comptime n: usize) []const u8 {
    const buf: [n]u8 = @splat(' ');
    return &buf;
}

fn table(comptime entries: []const Entry, comptime width: usize) []const u8 {
    var out: []const u8 = "";
    for (entries) |e| {
        out = out ++ "  " ++ e.left;
        if (e.right.len > 0) out = out ++ spaces(width - e.left.len) ++ e.right;
        out = out ++ "\n";
    }
    return out;
}
