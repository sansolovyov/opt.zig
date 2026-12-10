const std = @import("std");
const scanner = @import("scanner.zig");
const errors = @import("errors.zig");

const ParseError = errors.ParseError;

/// Option structs compiled into a table of `Spec`s, and binding of argv text to fields.
///
/// An option struct is flattened at comptime. Nested struct fields are sections: their
/// fields become options prefixed with the section name, so `stream.thermal.bitrate` is
/// the spec `stream_thermal_bitrate` (`--stream-thermal-bitrate`).
///
/// `Hooks` mirrors kdl.zig decode options for custom scalar types:
///   pub fn isScalar(comptime T: type) bool
///   pub fn decodeScalar(comptime T: type, text: []const u8) !?T
///   pub const strict_kebab: bool = false;
/// All declarations are optional.
pub const NoHooks = struct {};

/// Keys an option's `meta` entry may declare.
const meta_keys = [_][]const u8{ "name", "short", "help", "parse", "flag_value", "no_value", "skip" };
const section_forbidden_meta_keys = [_][]const u8{ "short", "help", "flag_value", "no_value" };
const about_keys = [_][]const u8{ "name", "desc", "usage" };
const hook_decls = [_][]const u8{ "isScalar", "decodeScalar", "strict_kebab" };

/// How an option binds argv text to its field.
pub const Kind = enum {
    /// `bool` or `?bool`: `--x` sets true, `--no-x` sets false, never takes a value.
    flag,
    /// A scalar or optional scalar parsed by `parseValue`.
    value,
    /// `Multi(T, n)`: each occurrence appends one parsed value.
    list,
    /// A field with `meta.parse`.
    custom,
};

/// Everything known about one option. Resolution, binding, help, and validation all read
/// this; nothing else inspects option field types or `meta`.
pub const Spec = struct {
    /// Flattened name in field form, e.g. "stream_thermal_bitrate".
    name: []const u8,
    short: ?u8,
    help: ?[]const u8,
    kind: Kind,
    mode: scanner.ValueMode,
    negatable: bool,
    /// Type parsed from one argv value: the scalar, the list item, or the field type for `.custom`.
    Value: type,
    /// Section field names from the option struct down to `Owner`.
    parents: []const []const u8,
    /// Struct type that declares the field (and its `meta`).
    Owner: type,
    field: []const u8,

    pub fn Field(comptime self: Spec) type {
        return @FieldType(self.Owner, self.field);
    }

    /// `--stream-thermal-bitrate`
    pub fn displayName(comptime self: Spec) []const u8 {
        return "--" ++ kebab(self.name);
    }
};

/// Runtime-only option lookup metadata stored in `.rodata` per scope.
pub const LookupEntry = struct {
    /// Kebab-normalized long name (no `_`), e.g. "stream-thermal-bitrate".
    name: []const u8,
    short: ?u8,
    mode: scanner.ValueMode,
    negatable: bool,
};

pub fn validateHooks(comptime Hooks: type) void {
    comptime {
        if (@typeInfo(Hooks) != .@"struct") {
            @compileError("hooks must be a struct: " ++ @typeName(Hooks));
        }
        const info = @typeInfo(Hooks).@"struct";
        if (info.field_names.len > 0) {
            @compileError("hooks must only contain declarations, not fields: " ++ @typeName(Hooks));
        }
        for (info.decl_names) |decl_name| {
            for (hook_decls) |known| {
                if (std.mem.eql(u8, decl_name, known)) break;
            } else @compileError("unknown hooks declaration '" ++ decl_name ++ "' on " ++ @typeName(Hooks) ++
                "; expected isScalar, decodeScalar, or strict_kebab");
        }
        if (@hasDecl(Hooks, "isScalar") and !@hasDecl(Hooks, "decodeScalar")) {
            @compileError("hooks declare isScalar but not decodeScalar: " ++ @typeName(Hooks));
        }
        _ = isStrictKebab(Hooks);
    }
}

pub fn specs(comptime T: type, comptime Hooks: type) []const Spec {
    comptime {
        @setEvalBranchQuota(100_000);
        if (@typeInfo(T) != .@"struct") @compileError("options must be a struct: " ++ @typeName(T));
        validateHooks(Hooks);
        const total = countSpecs(T, Hooks);
        var buf: [total]Spec = undefined;
        var pos: usize = 0;
        collectInto(T, Hooks, "", &.{}, &buf, &pos);
        const final = buf;
        return &final;
    }
}

fn countSpecs(comptime T: type, comptime Hooks: type) usize {
    comptime {
        validateMetaEntries(T);
        validateAbout(T);
        const meta_only = isMetaOnly(T);
        var total: usize = 0;
        const info = @typeInfo(T).@"struct";
        for (info.field_names, info.field_types) |field_name, F| {
            if (isSkipped(T, field_name)) continue;
            if (meta_only and !hasMetaEntry(T, field_name)) continue;
            if (!hasMeta(T, field_name, "parse") and isSection(F, Hooks)) {
                total += countSpecs(F, Hooks);
            } else {
                total += 1;
            }
        }
        return total;
    }
}

fn collectInto(
    comptime T: type,
    comptime Hooks: type,
    comptime prefix: []const u8,
    comptime parents: []const []const u8,
    comptime out: []Spec,
    comptime pos: *usize,
) void {
    comptime {
        const meta_only = isMetaOnly(T);
        const info = @typeInfo(T).@"struct";
        for (info.field_names, info.field_types) |field_name, F| {
            if (isSkipped(T, field_name)) continue;
            if (meta_only and !hasMetaEntry(T, field_name)) continue;

            if (!hasMeta(T, field_name, "parse") and isSection(F, Hooks)) {
                for (section_forbidden_meta_keys) |key| {
                    if (hasMeta(T, field_name, key)) {
                        @compileError("meta ." ++ key ++ " is not allowed on nested option struct " ++ @typeName(T) ++ "." ++ field_name);
                    }
                }
                const section_prefix = if (metaName(T, field_name)) |custom| blk: {
                    if (custom.len == 0) break :blk prefix;
                    validateOptionName(T, field_name, custom);
                    break :blk prefix ++ custom ++ "_";
                } else blk: {
                    validateOptionName(T, field_name, field_name);
                    break :blk prefix ++ field_name ++ "_";
                };
                collectInto(F, Hooks, section_prefix, parents ++ .{@as([]const u8, field_name)}, out, pos);
            } else {
                if (@typeInfo(F) == .optional and isSection(@typeInfo(F).optional.child, Hooks)) {
                    @compileError("optional nested option structs are not supported: " ++ @typeName(T) ++ "." ++ field_name);
                }
                const local_name = if (metaName(T, field_name)) |custom| custom else field_name;
                validateOptionName(T, field_name, local_name);
                out[pos.*] = makeSpec(T, Hooks, prefix ++ local_name, parents, field_name);
                pos.* += 1;
            }
        }
    }
}

fn validateMetaEntries(comptime T: type) void {
    if (!@hasDecl(T, "meta")) return;
    const Meta = @TypeOf(T.meta);
    if (@typeInfo(Meta) != .@"struct") {
        @compileError("meta must be a struct on " ++ @typeName(T));
    }
    for (@typeInfo(Meta).@"struct".field_names) |field_name| {
        if (!@hasField(T, field_name)) {
            @compileError("meta entry has no matching option field: " ++ @typeName(T) ++ "." ++ field_name);
        }
        const Entry = @TypeOf(@field(T.meta, field_name));
        if (@typeInfo(Entry) != .@"struct") {
            @compileError("meta entry must be a struct on " ++ @typeName(T) ++ "." ++ field_name);
        }
        for (@typeInfo(Entry).@"struct".field_names) |key| {
            for (meta_keys) |known| {
                if (std.mem.eql(u8, key, known)) break;
            } else @compileError("unknown meta key ." ++ key ++ " on " ++ @typeName(T) ++ "." ++ field_name ++
                "; expected name, short, help, parse, flag_value, no_value, or skip");
        }
    }
}

fn validateAbout(comptime T: type) void {
    if (!@hasDecl(T, "about")) return;
    const About = @TypeOf(T.about);
    if (@typeInfo(About) != .@"struct") {
        @compileError("about must be a struct on " ++ @typeName(T));
    }
    for (@typeInfo(About).@"struct".field_names) |key| {
        for (about_keys) |known| {
            if (std.mem.eql(u8, key, known)) break;
        } else @compileError("unknown about key ." ++ key ++ " on " ++ @typeName(T) ++
            "; expected name, desc, or usage");
        _ = @as([]const u8, @field(T.about, key));
    }
}

fn isMetaOnly(comptime T: type) bool {
    if (!@hasDecl(T, "meta_only")) return false;
    if (@TypeOf(T.meta_only) != bool) {
        @compileError("meta_only must be a bool on " ++ @typeName(T));
    }
    return T.meta_only;
}

fn isSkipped(comptime T: type, comptime field_name: []const u8) bool {
    if (!hasMeta(T, field_name, "skip")) return false;
    const skip = metaValue(T, field_name, "skip");
    if (@TypeOf(skip) != bool) {
        @compileError("meta .skip must be a bool on " ++ @typeName(T) ++ "." ++ field_name);
    }
    if (skip) {
        for (meta_keys) |key| {
            if (!std.mem.eql(u8, key, "skip") and hasMeta(T, field_name, key)) {
                @compileError("meta ." ++ key ++ " is not allowed with .skip = true on " ++ @typeName(T) ++ "." ++ field_name);
            }
        }
    }
    return skip;
}

fn metaName(comptime Owner: type, comptime field_name: []const u8) ?[]const u8 {
    if (!hasMeta(Owner, field_name, "name")) return null;
    const name: []const u8 = metaValue(Owner, field_name, "name");
    return name;
}

fn validateOptionName(comptime Owner: type, comptime field_name: []const u8, comptime name: []const u8) void {
    if (name.len == 0) {
        @compileError("option name must not be empty on " ++ @typeName(Owner) ++ "." ++ field_name);
    }
    if (name[0] == '-') {
        @compileError("option name must not start with '-' on " ++ @typeName(Owner) ++ "." ++ field_name);
    }
    for (name) |c| {
        if (c == '=' or c <= ' ') {
            @compileError("invalid character in option name on " ++ @typeName(Owner) ++ "." ++ field_name);
        }
    }
}

fn makeSpec(comptime Owner: type, comptime Hooks: type, comptime name: []const u8, comptime parents: []const []const u8, comptime field: []const u8) Spec {
    const F = @FieldType(Owner, field);
    const kind: Kind = if (hasMeta(Owner, field, "parse"))
        .custom
    else if (F == bool or F == ?bool)
        .flag
    else if (isMulti(F))
        .list
    else
        .value;

    const Value = switch (kind) {
        .flag => bool,
        .custom => F,
        .list => F.Item,
        .value => if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F,
    };
    if ((kind == .value or kind == .list) and !isScalar(Value, Hooks)) {
        @compileError("unsupported option type " ++ @typeName(F) ++ " for --" ++ kebab(name) ++
            "; use meta .parse or declare it in hooks isScalar/decodeScalar");
    }

    const has_flag_value = hasMeta(Owner, field, "flag_value");
    if (has_flag_value and (kind == .flag or kind == .list)) {
        @compileError("meta .flag_value is not allowed on --" ++ kebab(name) ++ ": it never takes a single value");
    }

    const short: ?u8 = if (hasMeta(Owner, field, "short")) metaValue(Owner, field, "short") else null;
    if (std.mem.eql(u8, "help", name)) @compileError("--help is reserved for help: " ++ @typeName(Owner) ++ "." ++ field);
    if (short != null and short.? == 'h') @compileError("-h is reserved for help: --" ++ kebab(name));

    return .{
        .name = name,
        .short = short,
        .help = if (hasMeta(Owner, field, "help")) metaValue(Owner, field, "help") else null,
        .kind = kind,
        .mode = if (kind == .flag) .none else if (has_flag_value) .optional_inline else .required,
        .negatable = hasMeta(Owner, field, "no_value") or kind == .flag or @typeInfo(F) == .optional,
        .Value = Value,
        .parents = parents,
        .Owner = Owner,
        .field = field,
    };
}

fn isSection(comptime F: type, comptime Hooks: type) bool {
    return @typeInfo(F) == .@"struct" and !isMulti(F) and !isCustomScalar(F, Hooks);
}

fn isScalar(comptime T: type, comptime Hooks: type) bool {
    return isCustomScalar(T, Hooks) or T == []const u8 or switch (@typeInfo(T)) {
        .int, .float, .@"enum" => true,
        else => false,
    };
}

pub fn isCustomScalar(comptime T: type, comptime Hooks: type) bool {
    if (comptime @hasDecl(Hooks, "isScalar")) return Hooks.isScalar(T);
    return false;
}

pub fn isStrictKebab(comptime Hooks: type) bool {
    if (comptime @hasDecl(Hooks, "strict_kebab")) {
        if (@TypeOf(Hooks.strict_kebab) != bool) {
            @compileError("hooks strict_kebab must be a bool: " ++ @typeName(Hooks));
        }
        return Hooks.strict_kebab;
    }
    return false;
}

fn hasMetaEntry(comptime Owner: type, comptime field: []const u8) bool {
    if (!@hasDecl(Owner, "meta")) return false;
    return @hasField(@TypeOf(Owner.meta), field);
}

fn hasMeta(comptime Owner: type, comptime field: []const u8, comptime key: []const u8) bool {
    if (!hasMetaEntry(Owner, field)) return false;
    return @hasField(@TypeOf(@field(Owner.meta, field)), key);
}

fn metaValue(comptime Owner: type, comptime field: []const u8, comptime key: []const u8) @TypeOf(@field(@field(Owner.meta, field), key)) {
    return @field(@field(Owner.meta, field), key);
}

/// Match a kebab-normalized spelling (no `_`) against `text`, honoring `strict_kebab`.
pub fn matchSpelling(strict_kebab: bool, canonical: []const u8, text: []const u8) bool {
    if (strict_kebab) return std.mem.eql(u8, canonical, text);
    return spellingMatches(canonical, text);
}

/// Match a kebab-normalized spelling (no `_`) against `text`: `-` in `canonical` also
/// matches `_` in `text`, so `dry-run` and `dry_run` both match `dry-run`.
pub fn spellingMatches(canonical: []const u8, text: []const u8) bool {
    if (canonical.len != text.len) return false;
    for (canonical, text) |a, b| {
        if (a != b and !(a == '-' and b == '_')) return false;
    }
    return true;
}

pub fn sameSpelling(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (ca != cb and !(isSeparator(ca) and isSeparator(cb))) return false;
    }
    return true;
}

fn isSeparator(c: u8) bool {
    return c == '-' or c == '_';
}

pub fn kebab(comptime name: []const u8) []const u8 {
    comptime {
        const has_underscore = for (name) |c| {
            if (c == '_') break true;
        } else false;
        if (!has_underscore) return name;
        var buf: [name.len]u8 = undefined;
        for (name, 0..) |c, i| buf[i] = if (c == '_') '-' else c;
        const final = buf;
        return &final;
    }
}

// ---------------------------------------------------------------------------
// Scopes and Views: one compiled lookup table + bind function per option struct,
// composed into a thin View over the scopes visible at one point of a parse.

/// One option struct compiled into a `.rodata` lookup table and a single `bind` function.
/// Shared across every `View` that includes `S` (e.g. `Global` across all subcommands).
pub fn Scope(comptime Hooks: type, comptime S: type) type {
    return struct {
        pub const all_specs: []const Spec = validateScope(specs(S, Hooks));
        pub const lookup: [all_specs.len]LookupEntry = buildLookup();

        fn buildLookup() [all_specs.len]LookupEntry {
            comptime {
                var out: [all_specs.len]LookupEntry = undefined;
                for (all_specs, 0..) |s, i| {
                    out[i] = .{
                        .name = kebab(s.name),
                        .short = s.short,
                        .mode = s.mode,
                        .negatable = s.negatable,
                    };
                }
                return out;
            }
        }

        pub fn bind(ptr: *S, local_id: u16, negated: bool, value: ?[]const u8) ParseError!void {
            if (comptime all_specs.len == 0) unreachable;
            switch (local_id) {
                inline 0...all_specs.len - 1 => |i| {
                    const s = all_specs[i];
                    const field_ptr = fieldPtr(s, ptr);
                    if (comptime s.negatable) {
                        if (negated) return bindNegated(s, field_ptr, value);
                    }
                    return bindValue(Hooks, s, field_ptr, value);
                },
                else => unreachable,
            }
        }
    };
}

fn validateScope(comptime list: []const Spec) []const Spec {
    comptime {
        @setEvalBranchQuota(100_000);
        if (list.len > std.math.maxInt(u16) + 1) {
            @compileError("too many options in a single scope (max 65536)");
        }
        for (list, 0..) |a, i| {
            for (list[i + 1 ..]) |b| validatePair(a, b);
        }
        return list;
    }
}

noinline fn resolveLongTables(tables: []const []const LookupEntry, strict_kebab: bool, text: []const u8) ?scanner.Match {
    if (std.mem.eql(u8, "help", text)) return .help;
    for (tables, 0..) |entries, scope_idx| {
        for (entries, 0..) |entry, local_id| {
            if (matchSpelling(strict_kebab, entry.name, text)) {
                return .{ .option = .{ .scope = @intCast(scope_idx), .id = @intCast(local_id), .mode = entry.mode } };
            }
        }
    }
    // A full name always wins; `no-x` is a negation only when nothing is named `no_x`.
    const neg_sep = text.len > 3 and (if (strict_kebab) text[2] == '-' else isSeparator(text[2]));
    if (neg_sep and text[0] == 'n' and text[1] == 'o') {
        const rest = text[3..];
        for (tables, 0..) |entries, scope_idx| {
            for (entries, 0..) |entry, local_id| {
                if (entry.negatable and matchSpelling(strict_kebab, entry.name, rest)) {
                    return .{ .negated = .{ .scope = @intCast(scope_idx), .id = @intCast(local_id) } };
                }
            }
        }
    }
    return null;
}

noinline fn resolveShortTables(tables: []const []const LookupEntry, c: u8) ?scanner.Match {
    if (c == 'h') return .help;
    for (tables, 0..) |entries, scope_idx| {
        for (entries, 0..) |entry, local_id| {
            if (entry.short) |short| {
                if (short == c) return .{ .option = .{ .scope = @intCast(scope_idx), .id = @intCast(local_id), .mode = entry.mode } };
            }
        }
    }
    return null;
}

/// Tuple of pointers to the option structs of a view.
pub fn Ptrs(comptime scopes: []const type) type {
    comptime {
        var types: [scopes.len]type = undefined;
        for (scopes, 0..) |S, i| types[i] = *S;
        return @Tuple(&types);
    }
}

/// The options visible together: validates ambiguity across scopes, iterates each
/// scope's `.rodata` lookup table, and dispatches `bind` by `(scope_idx, local_id)`.
pub fn View(comptime Hooks: type, comptime scopes: []const type) type {
    return struct {
        const validated: void = validateCross();
        const tables: [scopes.len][]const LookupEntry = buildTables();

        pub const resolver: scanner.Resolver = .{
            .resolveLong = resolveLong,
            .resolveShort = resolveShort,
        };

        pub fn validate() void {
            _ = validated;
        }

        fn validateCross() void {
            comptime {
                @setEvalBranchQuota(100_000);
                if (scopes.len > std.math.maxInt(u8) + 1) {
                    @compileError("too many scopes in view (max 256)");
                }
                validateHooks(Hooks);
                for (scopes, 0..) |Sa, i| {
                    const sa = Scope(Hooks, Sa).all_specs;
                    for (scopes[i + 1 ..]) |Sb| {
                        const sb = Scope(Hooks, Sb).all_specs;
                        for (sa) |a| {
                            for (sb) |b| validatePair(a, b);
                        }
                    }
                }
            }
        }

        fn buildTables() [scopes.len][]const LookupEntry {
            comptime {
                _ = validated;
                var out: [scopes.len][]const LookupEntry = undefined;
                for (scopes, 0..) |S, i| out[i] = &Scope(Hooks, S).lookup;
                return out;
            }
        }

        pub fn resolveLong(text: []const u8) ?scanner.Match {
            return resolveLongTables(&tables, comptime isStrictKebab(Hooks), text);
        }

        pub fn resolveShort(c: u8) ?scanner.Match {
            return resolveShortTables(&tables, c);
        }

        pub fn bind(ptrs: Ptrs(scopes), scope_idx: u8, local_id: u16, negated: bool, value: ?[]const u8) ParseError!void {
            if (comptime scopes.len == 0) unreachable;
            switch (scope_idx) {
                inline 0...scopes.len - 1 => |i| {
                    return Scope(Hooks, scopes[i]).bind(ptrs[i], local_id, negated, value);
                },
                else => unreachable,
            }
        }
    };
}

fn validatePair(comptime a: Spec, comptime b: Spec) void {
    if (sameSpelling(a.name, b.name)) {
        @compileError("duplicate option " ++ a.displayName() ++ " in " ++ @typeName(a.Owner) ++ " and " ++ @typeName(b.Owner));
    }
    if (a.short != null and b.short != null and a.short.? == b.short.?) {
        @compileError("duplicate short option -" ++ [_]u8{a.short.?} ++ " on " ++ a.displayName() ++ " and " ++ b.displayName());
    }
    if (negates(a, b) or negates(b, a)) {
        @compileError("ambiguous options " ++ a.displayName() ++ " and " ++ b.displayName() ++ ": one spells the negation of the other");
    }
}

/// `--no-<b>` would be ambiguous: `a` is spelled `no_<b>` and `b` can be negated.
fn negates(comptime a: Spec, comptime b: Spec) bool {
    return b.negatable and a.name.len == b.name.len + 3 and
        a.name[0] == 'n' and a.name[1] == 'o' and isSeparator(a.name[2]) and
        sameSpelling(b.name, a.name[3..]);
}

fn fieldPtr(comptime s: Spec, root: anytype) *s.Field() {
    const Root = @typeInfo(@TypeOf(root)).pointer.child;
    return &@field(pathPtr(Root, root, s.parents).*, s.field);
}

fn pathPtr(comptime T: type, ptr: *T, comptime path: []const []const u8) *PathType(T, path) {
    if (path.len == 0) return ptr;
    return pathPtr(@FieldType(T, path[0]), &@field(ptr.*, path[0]), path[1..]);
}

fn bindNegated(comptime s: Spec, ptr: *s.Field(), value: ?[]const u8) ParseError!void {
    // `--no-x=value` is meaningless.
    if (value != null) return ParseError.InvalidValue;
    if (comptime hasMeta(s.Owner, s.field, "no_value")) {
        ptr.* = metaValue(s.Owner, s.field, "no_value");
    } else if (comptime s.kind == .flag) {
        // `?bool` is a tri-state: unset, `--x`, `--no-x`.
        ptr.* = false;
    } else if (comptime @typeInfo(s.Field()) == .optional) {
        ptr.* = null;
    } else unreachable; // the view never resolves `--no-x` for a non-negatable option
}

fn bindValue(comptime Hooks: type, comptime s: Spec, ptr: *s.Field(), value: ?[]const u8) ParseError!void {
    if (comptime s.kind == .flag) {
        // Flags never take a value: `--verbose=false` is an error, not `true`.
        if (value != null) return ParseError.InvalidValue;
        ptr.* = true;
        return;
    }

    const text = value orelse {
        if (comptime hasMeta(s.Owner, s.field, "flag_value")) {
            ptr.* = metaValue(s.Owner, s.field, "flag_value");
            return;
        }
        return ParseError.MissingValue;
    };

    switch (comptime s.kind) {
        .flag => unreachable,
        .value => ptr.* = try parseValue(s.Value, Hooks, text),
        .list => ptr.append(try parseValue(s.Value, Hooks, text)) catch return ParseError.TooManyValues,
        .custom => {
            const result = metaValue(s.Owner, s.field, "parse")(text);
            ptr.* = switch (@typeInfo(@TypeOf(result))) {
                .error_union => result catch return ParseError.InvalidValue,
                .optional => result orelse return ParseError.InvalidValue,
                else => result,
            };
        },
    }
}

/// Default of an option as seen from its option struct: a parent's default wins over the
/// nested struct's own field default.
pub fn defaultOf(comptime Root: type, comptime s: Spec) ?s.Field() {
    return fieldDefault(Root, s.parents, s.field);
}

fn PathType(comptime T: type, comptime path: []const []const u8) type {
    if (path.len == 0) return T;
    return PathType(@FieldType(T, path[0]), path[1..]);
}

fn fieldDefault(comptime T: type, comptime parents: []const []const u8, comptime field: []const u8) ?@FieldType(PathType(T, parents), field) {
    comptime {
        const name = if (parents.len > 0) parents[0] else field;
        const F = @FieldType(T, name);
        const info = @typeInfo(T).@"struct";
        for (info.field_names, info.field_attrs) |field_name, attrs| {
            if (std.mem.eql(u8, field_name, name)) {
                if (attrs.defaultValue(F)) |def| {
                    if (parents.len == 0) return def;
                    return @field(pathValue(F, def, parents[1..]), field);
                }
                if (parents.len == 0) return null;
                return fieldDefault(F, parents[1..], field);
            }
        }
        unreachable;
    }
}

fn pathValue(comptime T: type, comptime value: T, comptime path: []const []const u8) PathType(T, path) {
    if (path.len == 0) return value;
    return pathValue(@FieldType(T, path[0]), @field(value, path[0]), path[1..]);
}

// ---------------------------------------------------------------------------
// Values

/// Parse one option value. `Hooks.decodeScalar` is consulted first for every value type,
/// like kdl.zig; returning null falls back to built-in parsing unless the type is a
/// custom scalar.
pub fn parseValue(comptime T: type, comptime Hooks: type, text: []const u8) ParseError!T {
    comptime validateHooks(Hooks);
    if (@typeInfo(T) == .optional) return try parseValue(@typeInfo(T).optional.child, Hooks, text);

    if (comptime @hasDecl(Hooks, "decodeScalar")) {
        const result = Hooks.decodeScalar(T, text);
        const decoded: ?T = if (@typeInfo(@TypeOf(result)) == .error_union) result catch return ParseError.InvalidValue else result;
        if (decoded) |v| return v;
        if (comptime isCustomScalar(T, Hooks)) return ParseError.InvalidValue;
    }

    if (T == []const u8) return text;

    switch (@typeInfo(T)) {
        .int => return std.fmt.parseInt(T, text, 0) catch return ParseError.InvalidValue,
        .float => return std.fmt.parseFloat(T, text) catch return ParseError.InvalidValue,
        .@"enum" => return parseEnum(T, text) orelse return ParseError.InvalidValue,
        else => return ParseError.InvalidValue,
    }
}

fn hasSeparator(text: []const u8) bool {
    for (text) |c| {
        if (isSeparator(c)) return true;
    }
    return false;
}

/// Enum tags match exactly or in kebab form (`high_performance` or `high-performance`),
/// matching kdl.zig's default field-name rule.
fn parseEnum(comptime T: type, text: []const u8) ?T {
    if (std.meta.stringToEnum(T, text)) |exact| return exact;
    const Entry = struct { name: []const u8, value: T };
    const entries = comptime blk: {
        const names = @typeInfo(T).@"enum".field_names;
        var count: usize = 0;
        for (names) |tag| {
            if (hasSeparator(tag)) count += 1;
        }
        var buf: [count]Entry = undefined;
        var i: usize = 0;
        for (names) |tag| {
            if (hasSeparator(tag)) {
                buf[i] = .{ .name = kebab(tag), .value = @field(T, tag) };
                i += 1;
            }
        }
        break :blk buf;
    };
    for (entries) |e| {
        if (spellingMatches(e.name, text)) return e.value;
    }
    return null;
}

/// Fixed-capacity list for repeatable options (no allocator required).
///
///   const Opts = struct {
///       exclude: opt.Multi([]const u8, 32) = .{},
///       pub const meta = .{ .exclude = .{ .short = 'x' } };
///   };
pub fn Multi(comptime Elem: type, comptime max_len: usize) type {
    return struct {
        const Self = @This();
        pub const Item = Elem;
        pub const capacity = max_len;

        buffer: [capacity]Elem = undefined,
        len: usize = 0,

        pub fn append(self: *Self, item: Elem) error{Overflow}!void {
            if (self.len >= capacity) return error.Overflow;
            self.buffer[self.len] = item;
            self.len += 1;
        }

        pub fn slice(self: *Self) []Elem {
            return self.buffer[0..self.len];
        }

        pub fn constSlice(self: *const Self) []const Elem {
            return self.buffer[0..self.len];
        }
    };
}

pub fn isMulti(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    if (!@hasDecl(T, "Item") or !@hasDecl(T, "capacity")) return false;
    if (@TypeOf(T.Item) != type or @TypeOf(T.capacity) != usize) return false;
    return T == Multi(T.Item, T.capacity);
}
