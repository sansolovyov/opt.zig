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

/// Comptime branch quota scaled to `count` items with a generous base floor.
pub fn evalQuota(comptime count: usize) usize {
    return @max(1_000_000, count *| 4_000);
}

/// Everything known about one option. Resolution, binding, help, and validation all read
/// this; nothing else inspects option field types or `meta`.
pub const Spec = struct {
    /// Flattened name in field form, e.g. "stream_thermal_bitrate".
    name: []const u8,
    /// Kebab-normalized long name computed once, e.g. "stream-thermal-bitrate".
    canonical: []const u8,
    short: ?u8,
    help: ?[]const u8,
    kind: Kind,
    mode: scanner.ValueMode,
    negatable: bool,
    /// Type parsed from one argv value: the scalar, the list item, or the field type for `.custom`.
    Value: type,
    /// Section field names and struct indices from the option struct down to `Owner`.
    parents: []const []const u8,
    parent_indices: []const usize,
    /// Struct type that declares the field (and its `meta`).
    Owner: type,
    field: []const u8,
    field_index: usize,

    pub fn Field(comptime self: Spec) type {
        return @FieldType(self.Owner, self.field);
    }

    /// `--stream-thermal-bitrate`
    pub fn displayName(comptime self: Spec) []const u8 {
        return "--" ++ self.canonical;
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
        if (@typeInfo(T) != .@"struct") @compileError("options must be a struct: " ++ @typeName(T));
        @setEvalBranchQuota(evalQuota(@typeInfo(T).@"struct".field_names.len));
        validateHooks(Hooks);
        var visited_fields: usize = 0;
        const total = countSpecs(T, Hooks, &visited_fields);
        @setEvalBranchQuota(evalQuota(total));
        var buf: [total]Spec = undefined;
        var pos: usize = 0;
        collectInto(T, Hooks, "", &.{}, &.{}, &buf, &pos);
        const final = buf;
        return &final;
    }
}

fn countSpecs(comptime T: type, comptime Hooks: type, comptime visited_fields: *usize) usize {
    comptime {
        const info = @typeInfo(T).@"struct";
        visited_fields.* += info.field_names.len;
        @setEvalBranchQuota(evalQuota(visited_fields.*));
        validateMetaEntries(T);
        validateAbout(T);
        const meta_only = isMetaOnly(T);
        var total: usize = 0;
        for (info.field_names, info.field_types) |field_name, F| {
            if (isSkipped(T, field_name)) continue;
            if (meta_only and !hasMetaEntry(T, field_name)) continue;
            if (!hasMeta(T, field_name, "parse") and isSection(F, Hooks)) {
                total += countSpecs(F, Hooks, visited_fields);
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
    comptime parent_indices: []const usize,
    comptime out: []Spec,
    comptime pos: *usize,
) void {
    comptime {
        const meta_only = isMetaOnly(T);
        const info = @typeInfo(T).@"struct";
        for (info.field_names, info.field_types, 0..) |field_name, F, field_idx| {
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
                collectInto(
                    F,
                    Hooks,
                    section_prefix,
                    parents ++ .{@as([]const u8, field_name)},
                    parent_indices ++ .{field_idx},
                    out,
                    pos,
                );
            } else {
                if (@typeInfo(F) == .optional and isSection(@typeInfo(F).optional.child, Hooks)) {
                    @compileError("optional nested option structs are not supported: " ++ @typeName(T) ++ "." ++ field_name);
                }
                const local_name = if (metaName(T, field_name)) |custom| custom else field_name;
                validateOptionName(T, field_name, local_name);
                out[pos.*] = makeSpec(T, Hooks, prefix ++ local_name, parents, parent_indices, field_name, field_idx);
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

fn makeSpec(
    comptime Owner: type,
    comptime Hooks: type,
    comptime name: []const u8,
    comptime parents: []const []const u8,
    comptime parent_indices: []const usize,
    comptime field: []const u8,
    comptime field_index: usize,
) Spec {
    const canonical = kebab(name);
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
        @compileError("unsupported option type " ++ @typeName(F) ++ " for --" ++ canonical ++
            "; use meta .parse or declare it in hooks isScalar/decodeScalar");
    }

    const has_flag_value = hasMeta(Owner, field, "flag_value");
    if (has_flag_value and (kind == .flag or kind == .list)) {
        @compileError("meta .flag_value is not allowed on --" ++ canonical ++ ": it never takes a single value");
    }

    const short: ?u8 = if (hasMeta(Owner, field, "short")) metaValue(Owner, field, "short") else null;
    if (std.mem.eql(u8, "help", canonical)) @compileError("--help is reserved for help: " ++ @typeName(Owner) ++ "." ++ field);
    if (short) |c| {
        if (c == 'h') @compileError("-h is reserved for help: --" ++ canonical);
        if (c >= 128) @compileError("short option must be ASCII: --" ++ canonical);
    }

    return .{
        .name = name,
        .canonical = canonical,
        .short = short,
        .help = if (hasMeta(Owner, field, "help")) metaValue(Owner, field, "help") else null,
        .kind = kind,
        .mode = if (kind == .flag) .none else if (has_flag_value) .optional_inline else .required,
        .negatable = hasMeta(Owner, field, "no_value") or kind == .flag or @typeInfo(F) == .optional,
        .Value = Value,
        .parents = parents,
        .parent_indices = parent_indices,
        .Owner = Owner,
        .field = field,
        .field_index = field_index,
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

pub const matchComptime = scanner.matchComptime;
/// Match a kebab-normalized spelling (no `_`) against `text`, honoring `strict_kebab`.
pub inline fn matchSpelling(strict_kebab: bool, canonical: []const u8, text: []const u8) bool {
    return scanner.matchCanonical(strict_kebab, canonical, text);
}

/// Match a kebab-normalized spelling (no `_`) against `text`: `-` in `canonical` also
/// matches `_` in `text`, so `dry-run` and `dry_run` both match `dry-run`.
pub fn spellingMatches(canonical: []const u8, text: []const u8) bool {
    return scanner.matchCanonical(false, canonical, text);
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
// Comptime open-addressed spelling table

pub fn SpellingTable(comptime input: []const scanner.LongSlot, comptime strict_kebab: bool) type {
    return struct {
        const cap: usize = if (input.len == 0)
            1
        else
            std.math.ceilPowerOfTwoAssert(usize, @max(2, input.len + (input.len >> 1) + 1));
        pub const mask: u32 = @intCast(cap - 1);

        const Built = struct {
            names_len: usize,
            entry_count: usize,
            names_buf: [maxNamesLen()]u8,
            entries_buf: [input.len]scanner.LongEntry,
            buckets: [cap]u16,
        };

        fn maxNamesLen() usize {
            comptime {
                @setEvalBranchQuota(evalQuota(input.len));
                var total: usize = 0;
                for (input) |e| total += e.name.len;
                return total;
            }
        }

        const built: Built = build();
        pub const names: [built.names_len]u8 = built.names_buf[0..built.names_len].*;
        pub const entries: [built.entry_count]scanner.LongEntry = built.entries_buf[0..built.entry_count].*;
        pub const buckets: [cap]u16 = built.buckets;

        fn build() Built {
            comptime {
                if (input.len > std.math.maxInt(u16)) {
                    @compileError("too many long option spellings in a single scope (max 65535)");
                }
                @setEvalBranchQuota(evalQuota(input.len));
                var out: Built = .{
                    .names_len = 0,
                    .entry_count = 0,
                    .names_buf = undefined,
                    .entries_buf = undefined,
                    .buckets = @splat(scanner.empty_bucket),
                };
                for (input) |e| {
                    if (e.name.len > std.math.maxInt(u16)) {
                        @compileError("option name too long: " ++ e.name);
                    }
                    var idx: usize = scanner.hashSpelling(strict_kebab, e.name) & (cap - 1);
                    while (true) : (idx = (idx + 1) & (cap - 1)) {
                        const slot = out.buckets[idx];
                        if (slot == scanner.empty_bucket) {
                            if (out.names_len > std.math.maxInt(u24)) {
                                @compileError("total option name bytes in a single scope exceed 16 MiB");
                            }
                            const off: u24 = @intCast(out.names_len);
                            @memcpy(out.names_buf[out.names_len..][0..e.name.len], e.name);
                            out.names_len += e.name.len;
                            const entry: scanner.LongEntry = switch (e.match) {
                                .option => |o| .{
                                    .name_off = off,
                                    .name_len = @intCast(e.name.len),
                                    .id = o.id,
                                    .mode = o.mode,
                                    .negated = false,
                                },
                                .negated => |o| .{
                                    .name_off = off,
                                    .name_len = @intCast(e.name.len),
                                    .id = o.id,
                                    .mode = .none,
                                    .negated = true,
                                },
                                .help => unreachable,
                            };
                            const entry_idx: u16 = @intCast(out.entry_count);
                            out.entries_buf[entry_idx] = entry;
                            out.entry_count += 1;
                            out.buckets[idx] = entry_idx;
                            break;
                        }
                        const existing = out.entries_buf[slot];
                        const existing_name = out.names_buf[existing.name_off..][0..existing.name_len];
                        if (scanner.matchCanonical(strict_kebab, existing_name, e.name)) {
                            // Earlier entry wins (full option name over `--no-*`).
                            break;
                        }
                    }
                }
                return out;
            }
        }
    };
}

// ---------------------------------------------------------------------------
// Scopes and Views: per-scope validation + bind, composed into an O(1) `.rodata` View.

/// One option struct compiled into per-scope lookup and field-descriptor tables in `.rodata`.
/// Shared across every `View` that includes `S` (e.g. `Global` across all subcommands).
pub fn Scope(comptime Hooks: type, comptime S: type) type {
    return struct {
        const strict: bool = isStrictKebab(Hooks);
        pub const all_specs: []const Spec = validateScope(specs(S, Hooks));
        pub const lookup: [all_specs.len]LookupEntry = buildLookup();
        pub const field_descs: [all_specs.len]FieldDesc = buildFieldDescs();

        const short_slots: [countShorts()]scanner.ShortSlot = buildShorts();
        const LongTable = SpellingTable(&buildLongs(), strict);

        pub fn scopeTable(comptime scope_idx: u8) scanner.ScopeTable {
            return .{
                .scope = scope_idx,
                .shorts = &short_slots,
                .long_names = &LongTable.names,
                .long_entries = &LongTable.entries,
                .long_buckets = &LongTable.buckets,
                .long_mask = LongTable.mask,
            };
        }

        fn buildFieldDescs() [all_specs.len]FieldDesc {
            comptime {
                @setEvalBranchQuota(evalQuota(all_specs.len));
                var out: [all_specs.len]FieldDesc = undefined;
                for (all_specs, 0..) |s, i| {
                    out[i] = makeFieldDesc(S, Hooks, s);
                }
                return out;
            }
        }

        fn buildLookup() [all_specs.len]LookupEntry {
            comptime {
                @setEvalBranchQuota(evalQuota(all_specs.len));
                var out: [all_specs.len]LookupEntry = undefined;
                for (all_specs, 0..) |s, i| {
                    out[i] = .{
                        .name = s.canonical,
                        .short = s.short,
                        .mode = s.mode,
                        .negatable = s.negatable,
                    };
                }
                return out;
            }
        }

        fn countShorts() usize {
            comptime {
                @setEvalBranchQuota(evalQuota(all_specs.len));
                var n: usize = 0;
                for (all_specs) |s| {
                    if (s.short != null) n += 1;
                }
                return n;
            }
        }

        fn buildShorts() [countShorts()]scanner.ShortSlot {
            comptime {
                @setEvalBranchQuota(evalQuota(all_specs.len));
                var out: [countShorts()]scanner.ShortSlot = undefined;
                var pos: usize = 0;
                for (all_specs, 0..) |s, local_id| {
                    if (s.short) |c| {
                        out[pos] = .{
                            .byte = c,
                            .mode = s.mode,
                            .id = @intCast(local_id),
                        };
                        pos += 1;
                    }
                }
                return out;
            }
        }

        fn countLongs() usize {
            comptime {
                @setEvalBranchQuota(evalQuota(all_specs.len));
                var n: usize = 0;
                for (all_specs) |s| {
                    n += 1;
                    if (s.negatable) n += 1;
                }
                return n;
            }
        }

        fn buildLongs() [countLongs()]scanner.LongSlot {
            comptime {
                @setEvalBranchQuota(evalQuota(all_specs.len));
                var out: [countLongs()]scanner.LongSlot = undefined;
                var pos: usize = 0;
                // Positive options first so full names win over `--no-*` negations.
                for (all_specs, 0..) |s, local_id| {
                    out[pos] = .{
                        .name = s.canonical,
                        .match = .{ .option = .{
                            .id = @intCast(local_id),
                            .mode = s.mode,
                        } },
                    };
                    pos += 1;
                }
                for (all_specs, 0..) |s, local_id| {
                    if (s.negatable) {
                        out[pos] = .{
                            .name = "no-" ++ s.canonical,
                            .match = .{ .negated = .{
                                .id = @intCast(local_id),
                            } },
                        };
                        pos += 1;
                    }
                }
                return out;
            }
        }
    };
}

fn validateScope(comptime list: []const Spec) []const Spec {
    comptime {
        @setEvalBranchQuota(evalQuota(list.len));
        if (list.len > std.math.maxInt(u16) + 1) {
            @compileError("too many options in a single scope (max 65536)");
        }
        validateSpecList(list);
        return list;
    }
}

fn specLess(comptime list: []const Spec, a_idx: usize, b_idx: usize) bool {
    return switch (std.mem.order(u8, list[a_idx].canonical, list[b_idx].canonical)) {
        .lt => true,
        .gt => false,
        .eq => a_idx < b_idx,
    };
}

fn siftDownSpecs(comptime list: []const Spec, order: []usize, root_in: usize, end: usize) void {
    var root = root_in;
    while (root * 2 + 1 < end) {
        const left = root * 2 + 1;
        var swap_idx = root;
        if (specLess(list, order[swap_idx], order[left])) {
            swap_idx = left;
        }
        if (left + 1 < end and specLess(list, order[swap_idx], order[left + 1])) {
            swap_idx = left + 1;
        }
        if (swap_idx == root) return;
        std.mem.swap(usize, &order[root], &order[swap_idx]);
        root = swap_idx;
    }
}

fn binarySearchCanonical(comptime list: []const Spec, order: []const usize, target: []const u8) ?usize {
    var lo: usize = 0;
    var hi: usize = order.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, list[order[mid]].canonical, target)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return order[mid],
        }
    }
    return null;
}

/// Validate short-option uniqueness in O(N) and long-option / `--no-*` uniqueness in O(N log N).
fn validateSpecList(comptime list: []const Spec) void {
    comptime {
        const n = list.len;
        if (n <= 1) return;
        @setEvalBranchQuota(evalQuota(n));

        var seen_short: [256]?usize = @splat(null);
        for (list, 0..) |s, i| {
            if (s.short) |c| {
                if (seen_short[c]) |prev_idx| {
                    const prev = list[prev_idx];
                    @compileError("duplicate short option -" ++ [_]u8{c} ++ " on " ++ prev.displayName() ++ " and " ++ s.displayName());
                }
                seen_short[c] = i;
            }
        }

        var order: [n]usize = undefined;
        for (0..n) |i| order[i] = i;

        var start: usize = n / 2;
        while (start > 0) {
            start -= 1;
            siftDownSpecs(list, &order, start, n);
        }
        var end: usize = n;
        while (end > 1) {
            end -= 1;
            std.mem.swap(usize, &order[0], &order[end]);
            siftDownSpecs(list, &order, 0, end);
        }

        for (order[0 .. n - 1], order[1..n]) |ia, ib| {
            const a = list[ia];
            const b = list[ib];
            if (std.mem.eql(u8, a.canonical, b.canonical)) {
                @compileError("duplicate option " ++ a.displayName() ++ " in " ++ @typeName(a.Owner) ++ " and " ++ @typeName(b.Owner));
            }
        }

        for (list, 0..) |a, ia| {
            if (a.canonical.len > 3 and std.mem.startsWith(u8, a.canonical, "no-")) {
                if (binarySearchCanonical(list, &order, a.canonical[3..])) |ib| {
                    const b = list[ib];
                    if (b.negatable) {
                        const first = if (ia < ib) a else b;
                        const second = if (ia < ib) b else a;
                        @compileError("ambiguous options " ++ first.displayName() ++ " and " ++ second.displayName() ++ ": one spells the negation of the other");
                    }
                }
            }
        }
    }
}

/// Tuple of pointers to the option structs of a view.
pub fn Ptrs(comptime scopes: []const type) type {
    comptime {
        var types: [scopes.len]type = undefined;
        for (scopes, 0..) |S, i| types[i] = *S;
        return @Tuple(&types);
    }
}

/// The options visible together: validates ambiguity across scopes and composes their
/// shared per-scope lookup tables without duplicating `.rodata` across subcommands.
pub fn View(comptime Hooks: type, comptime scopes: []const type) type {
    return struct {
        const strict: bool = isStrictKebab(Hooks);
        const validated: void = validateCross();
        const scope_tables: [countNonEmptyScopes()]scanner.ScopeTable = buildScopeTables();
        pub const field_tables: [scopes.len][]const FieldDesc = buildFieldTables();

        pub const resolver: scanner.Resolver = .{
            .scopes = &scope_tables,
            .strict_kebab = strict,
        };

        pub fn validate() void {
            _ = validated;
        }

        fn buildFieldTables() [scopes.len][]const FieldDesc {
            comptime {
                _ = validated;
                var out: [scopes.len][]const FieldDesc = undefined;
                for (scopes, 0..) |S, i| {
                    out[i] = &Scope(Hooks, S).field_descs;
                }
                return out;
            }
        }

        fn countNonEmptyScopes() usize {
            comptime {
                _ = validated;
                var n: usize = 0;
                for (scopes) |S| {
                    if (Scope(Hooks, S).all_specs.len > 0) n += 1;
                }
                return n;
            }
        }

        fn buildScopeTables() [countNonEmptyScopes()]scanner.ScopeTable {
            comptime {
                _ = validated;
                var out: [countNonEmptyScopes()]scanner.ScopeTable = undefined;
                var pos: usize = 0;
                for (scopes, 0..) |S, scope_idx| {
                    const Sc = Scope(Hooks, S);
                    if (Sc.all_specs.len > 0) {
                        out[pos] = Sc.scopeTable(@intCast(scope_idx));
                        pos += 1;
                    }
                }
                return out;
            }
        }

        fn validateCross() void {
            comptime {
                if (scopes.len > std.math.maxInt(u8) + 1) {
                    @compileError("too many scopes in view (max 256)");
                }
                validateHooks(Hooks);
                if (scopes.len == 0) return;
                if (scopes.len == 1) {
                    _ = Scope(Hooks, scopes[0]).all_specs;
                    return;
                }
                var total: usize = 0;
                for (scopes) |S| total += Scope(Hooks, S).all_specs.len;
                @setEvalBranchQuota(evalQuota(total));
                var combined: [total]Spec = undefined;
                var pos: usize = 0;
                for (scopes) |S| {
                    const slice = Scope(Hooks, S).all_specs;
                    @memcpy(combined[pos..][0..slice.len], slice);
                    pos += slice.len;
                }
                const final = combined;
                validateSpecList(&final);
            }
        }
    };
}

// ---------------------------------------------------------------------------
// Table-driven field descriptors and non-generic runtime binder

pub const BindFn = *const fn (dst: [*]u8, text: []const u8) ParseError!void;

pub const FieldKind = enum(u8) {
    flag_bool,
    flag_opt_bool,
    string,
    opt_string,
    custom_fn,
};

/// Optional extra metadata for fields that have `no_value` or `flag_value` bytes.
pub const FieldExtra = struct {
    /// Value bytes to copy into the field on `--no-x` (for negatable non-flag options).
    no_value: ?*const anyopaque = null,
    /// Value bytes to copy into the field on `--x` without a value (`meta.flag_value`).
    flag_value: ?*const anyopaque = null,
    field_size: u32,
};

/// Static descriptor stored in `.rodata` per option field (24 bytes).
pub const FieldDesc = struct {
    offset: u32,
    kind: FieldKind,
    /// Type-deduplicated parser/writer for `.custom_fn`.
    bind_fn: ?BindFn = null,
    /// Present only when the field has `no_value` or `flag_value`.
    extra: ?*const FieldExtra = null,
};

fn fieldOffset(comptime T: type, comptime parents: []const []const u8, comptime field: []const u8) usize {
    if (parents.len == 0) return @offsetOf(T, field);
    return @offsetOf(T, parents[0]) + fieldOffset(@FieldType(T, parents[0]), parents[1..], field);
}

fn staticConstPtr(comptime T: type, comptime value: T) *const anyopaque {
    const Holder = struct {
        const val: T = value;
    };
    return @ptrCast(&Holder.val);
}

fn builtinFieldKind(comptime F: type) ?FieldKind {
    return if (F == []const u8)
        .string
    else if (F == ?[]const u8)
        .opt_string
    else
        null;
}

fn valueBinder(comptime Hooks: type, comptime F: type) BindFn {
    const EffectiveHooks = if (@hasDecl(Hooks, "decodeScalar")) Hooks else NoHooks;
    return struct {
        fn bind(dst: [*]u8, text: []const u8) ParseError!void {
            const Value = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
            @as(*F, @ptrCast(@alignCast(dst))).* = try parseValue(Value, EffectiveHooks, text);
        }
    }.bind;
}

fn listBinder(comptime Hooks: type, comptime ListType: type) BindFn {
    const EffectiveHooks = if (@hasDecl(Hooks, "decodeScalar")) Hooks else NoHooks;
    return struct {
        fn bind(dst: [*]u8, text: []const u8) ParseError!void {
            const ptr: *ListType = @ptrCast(@alignCast(dst));
            const item = if (comptime ListType.Item == []const u8 and !@hasDecl(EffectiveHooks, "decodeScalar"))
                text
            else
                try parseValue(ListType.Item, EffectiveHooks, text);
            ptr.append(item) catch return ParseError.TooManyValues;
        }
    }.bind;
}

fn customParseBinder(comptime F: type, comptime parse_fn: anytype) BindFn {
    return struct {
        fn bind(dst: [*]u8, text: []const u8) ParseError!void {
            const result = parse_fn(text);
            @as(*F, @ptrCast(@alignCast(dst))).* = switch (@typeInfo(@TypeOf(result))) {
                .error_union => result catch return ParseError.InvalidValue,
                .optional => result orelse return ParseError.InvalidValue,
                else => result,
            };
        }
    }.bind;
}

fn makeFieldDesc(comptime Root: type, comptime Hooks: type, comptime s: Spec) FieldDesc {
    comptime {
        const F = s.Field();
        const offset = fieldOffset(Root, s.parents, s.field);
        const field_size: u32 = @intCast(@sizeOf(F));

        const no_value: ?*const anyopaque = if (hasMeta(s.Owner, s.field, "no_value"))
            staticConstPtr(F, metaValue(s.Owner, s.field, "no_value"))
        else if (s.kind == .flag)
            null
        else if (@typeInfo(F) == .optional)
            staticConstPtr(F, null)
        else
            null;

        const flag_value: ?*const anyopaque = if (s.kind != .flag and hasMeta(s.Owner, s.field, "flag_value"))
            staticConstPtr(F, metaValue(s.Owner, s.field, "flag_value"))
        else
            null;

        const kind_and_fn: struct { FieldKind, ?BindFn } = switch (s.kind) {
            .flag => .{ if (F == bool) .flag_bool else .flag_opt_bool, null },
            .custom => .{ .custom_fn, customParseBinder(F, metaValue(s.Owner, s.field, "parse")) },
            .list => .{ .custom_fn, listBinder(Hooks, F) },
            .value => if (!@hasDecl(Hooks, "decodeScalar")) blk: {
                if (builtinFieldKind(F)) |k| break :blk .{ k, null };
                break :blk .{ .custom_fn, valueBinder(Hooks, F) };
            } else .{ .custom_fn, valueBinder(Hooks, F) },
        };

        const extra: ?*const FieldExtra = if (no_value != null or flag_value != null) blk: {
            const Holder = struct {
                const val: FieldExtra = .{
                    .no_value = no_value,
                    .flag_value = flag_value,
                    .field_size = field_size,
                };
            };
            break :blk &Holder.val;
        } else null;

        return .{
            .offset = @intCast(offset),
            .kind = kind_and_fn[0],
            .bind_fn = kind_and_fn[1],
            .extra = extra,
        };
    }
}

noinline fn parseU64(text: []const u8) ParseError!u64 {
    return std.fmt.parseInt(u64, text, 0) catch return ParseError.InvalidValue;
}

noinline fn parseI64(text: []const u8) ParseError!i64 {
    return std.fmt.parseInt(i64, text, 0) catch return ParseError.InvalidValue;
}

inline fn parseUnsigned(comptime T: type, text: []const u8) ParseError!T {
    const v = try parseU64(text);
    return std.math.cast(T, v) orelse return ParseError.InvalidValue;
}

inline fn parseSigned(comptime T: type, text: []const u8) ParseError!T {
    const v = try parseI64(text);
    return std.math.cast(T, v) orelse return ParseError.InvalidValue;
}

/// Bind one parsed option token into the target struct using its `.rodata` `FieldDesc`.
/// Non-generic so LLVM IR size is O(1) regardless of the number of option fields.
pub fn bindField(base: [*]u8, desc: *const FieldDesc, negated: bool, has_value: bool, text: []const u8) ParseError!void {
    const dst = base + desc.offset;
    if (negated) {
        // `--no-x=value` is meaningless.
        if (has_value) return ParseError.InvalidValue;
        if (desc.extra) |ex| {
            if (ex.no_value) |src| {
                if (ex.field_size > 0) {
                    @memcpy(dst[0..ex.field_size], @as([*]const u8, @ptrCast(src))[0..ex.field_size]);
                }
                return;
            }
        }
        switch (desc.kind) {
            .flag_bool => @as(*bool, @ptrCast(dst)).* = false,
            .flag_opt_bool => @as(*?bool, @ptrCast(dst)).* = false,
            else => unreachable,
        }
        return;
    }
    if (desc.kind == .flag_bool or desc.kind == .flag_opt_bool) {
        // Flags never take a value: `--verbose=false` is an error, not `true`.
        if (has_value) return ParseError.InvalidValue;
        if (desc.kind == .flag_bool) {
            @as(*bool, @ptrCast(dst)).* = true;
        } else {
            @as(*?bool, @ptrCast(dst)).* = true;
        }
        return;
    }
    if (!has_value) {
        if (desc.extra) |ex| {
            if (ex.flag_value) |src| {
                if (ex.field_size > 0) {
                    @memcpy(dst[0..ex.field_size], @as([*]const u8, @ptrCast(src))[0..ex.field_size]);
                }
                return;
            }
        }
        return ParseError.MissingValue;
    }
    switch (desc.kind) {
        .flag_bool, .flag_opt_bool => unreachable,
        .string => @as(*[]const u8, @ptrCast(@alignCast(dst))).* = text,
        .opt_string => @as(*?[]const u8, @ptrCast(@alignCast(dst))).* = text,
        .custom_fn => return desc.bind_fn.?(dst, text),
    }
}

/// Default of an option as seen from its option struct: a parent's default wins over the
/// nested struct's own field default.
pub fn defaultOf(comptime Root: type, comptime s: Spec) ?s.Field() {
    return fieldDefault(Root, s.parents, s.parent_indices, s.field, s.field_index);
}

fn PathType(comptime T: type, comptime path: []const []const u8) type {
    if (path.len == 0) return T;
    return PathType(@FieldType(T, path[0]), path[1..]);
}

fn fieldDefault(
    comptime T: type,
    comptime parents: []const []const u8,
    comptime parent_indices: []const usize,
    comptime field: []const u8,
    comptime field_index: usize,
) ?@FieldType(PathType(T, parents), field) {
    comptime {
        const name = if (parents.len > 0) parents[0] else field;
        const idx = if (parent_indices.len > 0) parent_indices[0] else field_index;
        const F = @FieldType(T, name);
        const attrs = @typeInfo(T).@"struct".field_attrs[idx];
        if (attrs.defaultValue(F)) |def| {
            if (parents.len == 0) return def;
            return @field(pathValue(F, def, parents[1..]), field);
        }
        if (parents.len == 0) return null;
        return fieldDefault(F, parents[1..], parent_indices[1..], field, field_index);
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
        .int => |info| {
            if (comptime info.bits <= 64) {
                return if (comptime info.signedness == .unsigned)
                    parseUnsigned(T, text)
                else
                    parseSigned(T, text);
            }
            return std.fmt.parseInt(T, text, 0) catch return ParseError.InvalidValue;
        },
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
        @setEvalBranchQuota(evalQuota(names.len));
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
        if (matchSpelling(false, e.name, text)) return e.value;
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

        pub inline fn append(self: *Self, item: Elem) error{Overflow}!void {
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
