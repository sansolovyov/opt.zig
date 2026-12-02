const std = @import("std");
const scanner = @import("scanner.zig");
const errors = @import("errors.zig");

/// Option-struct reflection, metadata lookup, value parsing, and field binding.
///
/// An option struct is flattened into leaves at comptime. Nested struct fields are
/// sections: their fields become options prefixed with the section name, so
/// `stream.thermal.bitrate` is the leaf `stream_thermal_bitrate` (`--stream-thermal-bitrate`).
///
/// `Hooks` mirrors kdl.zig decode options for custom scalar types:
///   pub fn isScalar(comptime T: type) bool
///   pub fn decodeScalar(comptime T: type, text: []const u8) !?T
/// Both are optional.
pub const NoHooks = struct {};

pub const Leaf = struct {
    /// Flattened option name in field form (underscores), e.g. "stream_thermal_bitrate".
    name: []const u8,
    /// Section field names from the root struct down to `Owner`.
    parents: []const []const u8,
    /// Struct type that declares the field (and its `meta`).
    Owner: type,
    field: []const u8,
};

pub fn leaves(comptime T: type, comptime Hooks: type) []const Leaf {
    comptime {
        @setEvalBranchQuota(100_000);
        return collectLeaves(T, Hooks, "", &.{});
    }
}

fn collectLeaves(comptime T: type, comptime Hooks: type, comptime prefix: []const u8, comptime parents: []const []const u8) []const Leaf {
    comptime {
        var out: []const Leaf = &.{};
        const info = @typeInfo(T).@"struct";
        for (info.field_names, info.field_types) |field_name, F| {
            if (!hasMeta(T, field_name, "parse") and isSectionType(F, Hooks)) {
                out = out ++ collectLeaves(F, Hooks, prefix ++ field_name ++ "_", parents ++ .{@as([]const u8, field_name)});
            } else {
                out = out ++ .{Leaf{ .name = prefix ++ field_name, .parents = parents, .Owner = T, .field = field_name }};
            }
        }
        return out;
    }
}

fn isSectionType(comptime F: type, comptime Hooks: type) bool {
    return @typeInfo(F) == .@"struct" and listElemType(F) == null and !isCustomScalar(F, Hooks);
}

pub fn isCustomScalar(comptime T: type, comptime Hooks: type) bool {
    if (comptime @hasDecl(Hooks, "isScalar")) return Hooks.isScalar(T);
    return false;
}

fn PathType(comptime T: type, comptime path: []const []const u8) type {
    if (path.len == 0) return T;
    return PathType(@FieldType(T, path[0]), path[1..]);
}

fn pathPtr(comptime T: type, ptr: *T, comptime path: []const []const u8) *PathType(T, path) {
    if (path.len == 0) return ptr;
    return pathPtr(@FieldType(T, path[0]), &@field(ptr.*, path[0]), path[1..]);
}

pub fn LeafType(comptime leaf: Leaf) type {
    return @FieldType(leaf.Owner, leaf.field);
}

pub fn hasMeta(comptime Owner: type, comptime field: []const u8, comptime key: []const u8) bool {
    if (!@hasDecl(Owner, "meta")) return false;
    if (!@hasField(@TypeOf(Owner.meta), field)) return false;
    return @hasField(@TypeOf(@field(Owner.meta, field)), key);
}

pub fn metaValue(comptime Owner: type, comptime field: []const u8, comptime key: []const u8) @TypeOf(@field(@field(Owner.meta, field), key)) {
    return @field(@field(Owner.meta, field), key);
}

pub fn leafShort(comptime leaf: Leaf) ?u8 {
    if (!hasMeta(leaf.Owner, leaf.field, "short")) return null;
    return metaValue(leaf.Owner, leaf.field, "short");
}

/// Default value of a leaf as seen from the root struct: a parent's default wins over
/// the nested struct's own field default.
pub fn leafDefault(comptime Root: type, comptime leaf: Leaf) ?LeafType(leaf) {
    return pathDefault(Root, leaf.parents ++ .{leaf.field});
}

fn pathDefault(comptime T: type, comptime path: []const []const u8) ?PathType(T, path) {
    const F = @FieldType(T, path[0]);
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_attrs) |field_name, attrs| {
        if (comptime std.mem.eql(u8, field_name, path[0])) {
            if (comptime attrs.defaultValue(F)) |def| return pathValue(F, def, path[1..]);
            if (path.len == 1) return null;
            return pathDefault(F, path[1..]);
        }
    }
    unreachable;
}

fn pathValue(comptime T: type, comptime value: T, comptime path: []const []const u8) PathType(T, path) {
    if (path.len == 0) return value;
    return pathValue(@FieldType(T, path[0]), @field(value, path[0]), path[1..]);
}

/// `bool` and `?bool` are flags: they never take a value.
pub fn isFlagType(comptime F: type) bool {
    return F == bool or F == ?bool;
}

/// Whether `--no-<name>` applies to the leaf.
fn isNegatable(comptime leaf: Leaf) bool {
    const F = LeafType(leaf);
    return hasMeta(leaf.Owner, leaf.field, "no_value") or F == bool or @typeInfo(F) == .optional;
}

fn leafValueMode(comptime leaf: Leaf) scanner.ValueMode {
    if (isFlagType(LeafType(leaf))) return .none;
    if (hasMeta(leaf.Owner, leaf.field, "flag_value")) return .optional_inline;
    return .required;
}

pub fn longValueMode(comptime T: type, comptime Hooks: type, name: []const u8) ?scanner.ValueMode {
    inline for (comptime leaves(T, Hooks)) |leaf| {
        if (std.mem.eql(u8, leaf.name, name)) return comptime leafValueMode(leaf);
    }
    return null;
}

pub fn longNegatable(comptime T: type, comptime Hooks: type, name: []const u8) bool {
    inline for (comptime leaves(T, Hooks)) |leaf| {
        if (comptime !isNegatable(leaf)) continue;
        if (std.mem.eql(u8, leaf.name, name)) return true;
    }
    return false;
}

pub fn shortValueMode(comptime T: type, comptime Hooks: type, short: u8) ?scanner.ValueMode {
    inline for (comptime leaves(T, Hooks)) |leaf| {
        if (comptime leafShort(leaf)) |s| {
            if (s == short) return comptime leafValueMode(leaf);
        }
    }
    return null;
}

pub fn combineValueMode(a: ?scanner.ValueMode, b: ?scanner.ValueMode) ?scanner.ValueMode {
    if (a == .required or b == .required) return .required;
    if (a == .optional_inline or b == .optional_inline) return .optional_inline;
    if (a != null or b != null) return .none;
    return null;
}

pub fn OptionStructResolver(comptime T: type, comptime Hooks: type) type {
    return struct {
        pub fn longValueMode(_: @This(), name: []const u8) ?scanner.ValueMode {
            return longValueModeFor(T, Hooks, name);
        }

        pub fn longNegatable(_: @This(), name: []const u8) bool {
            return longNegatableFor(T, Hooks, name);
        }

        pub fn shortValueMode(_: @This(), short: u8) ?scanner.ValueMode {
            return shortValueModeFor(T, Hooks, short);
        }
    };
}

// Aliases so the resolver methods above can forward without shadowing their own names.
const longValueModeFor = longValueMode;
const longNegatableFor = longNegatable;
const shortValueModeFor = shortValueMode;

pub fn setLong(comptime T: type, comptime Hooks: type, opts: *T, name: []const u8, value: ?[]const u8) errors.ParseError!bool {
    inline for (comptime leaves(T, Hooks)) |leaf| {
        if (std.mem.eql(u8, leaf.name, name)) {
            try setValue(leaf.Owner, Hooks, pathPtr(T, opts, leaf.parents), leaf.field, value);
            return true;
        }
    }
    return false;
}

pub fn setNegated(comptime T: type, comptime Hooks: type, opts: *T, name: []const u8, value: ?[]const u8) errors.ParseError!bool {
    inline for (comptime leaves(T, Hooks)) |leaf| {
        if (comptime !isNegatable(leaf)) continue;
        if (std.mem.eql(u8, leaf.name, name)) {
            // `--no-x=value` is meaningless.
            if (value != null) return errors.ParseError.InvalidValue;
            setNegatedValue(leaf.Owner, pathPtr(T, opts, leaf.parents), leaf.field);
            return true;
        }
    }
    return false;
}

pub fn setShort(comptime T: type, comptime Hooks: type, opts: *T, short: u8, value: ?[]const u8) errors.ParseError!bool {
    inline for (comptime leaves(T, Hooks)) |leaf| {
        if (comptime leafShort(leaf)) |s| {
            if (s == short) {
                try setValue(leaf.Owner, Hooks, pathPtr(T, opts, leaf.parents), leaf.field, value);
                return true;
            }
        }
    }
    return false;
}

fn setNegatedValue(comptime T: type, opts: *T, comptime field_name: []const u8) void {
    const F = @FieldType(T, field_name);

    if (comptime hasMeta(T, field_name, "no_value")) {
        @field(opts, field_name) = metaValue(T, field_name, "no_value");
    } else if (comptime isFlagType(F)) {
        // Flags: --no-foo sets to false (`?bool` is a tri-state: unset/true/false)
        @field(opts, field_name) = false;
    } else {
        // Other optionals: --no-foo sets to null
        @field(opts, field_name) = null;
    }
}

fn setValue(comptime T: type, comptime Hooks: type, opts: *T, comptime field_name: []const u8, value: ?[]const u8) errors.ParseError!void {
    const F = @FieldType(T, field_name);

    // Flags never take a value: `--verbose=false` is an error, not `true`.
    if (comptime isFlagType(F)) {
        if (value != null) return errors.ParseError.InvalidValue;
        @field(opts, field_name) = true;
        return;
    }

    // No value provided - check for flag_value in meta
    const text = value orelse {
        if (comptime hasMeta(T, field_name, "flag_value")) {
            @field(opts, field_name) = metaValue(T, field_name, "flag_value");
            return;
        }
        return errors.ParseError.MissingValue;
    };

    // Field-specific parser in meta wins over hooks and built-ins.
    if (comptime hasMeta(T, field_name, "parse")) {
        const result = metaValue(T, field_name, "parse")(text);
        if (@typeInfo(@TypeOf(result)) == .error_union) {
            @field(opts, field_name) = result catch return errors.ParseError.InvalidValue;
        } else if (@typeInfo(@TypeOf(result)) == .optional) {
            @field(opts, field_name) = result orelse return errors.ParseError.InvalidValue;
        } else {
            @field(opts, field_name) = result;
        }
        return;
    }

    // Repeatable options: append when the field is a list-like type.
    if (comptime listElemType(F)) |Elem| {
        const parsed = try parseValue(Elem, Hooks, text);
        var list_ptr = &@field(opts, field_name);
        list_ptr.append(parsed) catch |e| {
            const name = @errorName(e);
            if (std.mem.eql(u8, name, "OutOfMemory")) return errors.ParseError.OutOfMemory;
            if (std.mem.eql(u8, name, "Overflow")) return errors.ParseError.TooManyValues;
            return errors.ParseError.InvalidValue;
        };
        return;
    }

    @field(opts, field_name) = try parseValue(F, Hooks, text);
}

/// Parse one option value. `Hooks.decodeScalar` is consulted first for every value type,
/// like kdl.zig; returning null falls back to built-in parsing unless the type is a
/// custom scalar.
pub fn parseValue(comptime T: type, comptime Hooks: type, text: []const u8) errors.ParseError!T {
    if (@typeInfo(T) == .optional) return try parseValue(@typeInfo(T).optional.child, Hooks, text);

    if (comptime @hasDecl(Hooks, "decodeScalar")) {
        const result = Hooks.decodeScalar(T, text);
        const decoded: ?T = if (@typeInfo(@TypeOf(result)) == .error_union) result catch return errors.ParseError.InvalidValue else result;
        if (decoded) |v| return v;
        if (comptime isCustomScalar(T, Hooks)) return errors.ParseError.InvalidValue;
    }

    if (T == []const u8) return text;

    switch (@typeInfo(T)) {
        .int => return std.fmt.parseInt(T, text, 0) catch return errors.ParseError.InvalidValue,
        .float => return std.fmt.parseFloat(T, text) catch return errors.ParseError.InvalidValue,
        .@"enum" => return parseEnum(T, text) orelse return errors.ParseError.InvalidValue,
        else => return errors.ParseError.InvalidValue,
    }
}

/// Enum tags match exactly or in kebab form (`high_performance` or `high-performance`),
/// matching kdl.zig's default field-name rule.
fn parseEnum(comptime T: type, text: []const u8) ?T {
    if (std.meta.stringToEnum(T, text)) |exact| return exact;
    inline for (@typeInfo(T).@"enum".field_names) |tag| {
        if (kebabMatches(tag, text)) return @field(T, tag);
    }
    return null;
}

fn kebabMatches(comptime name: []const u8, text: []const u8) bool {
    if (name.len != text.len) return false;
    for (name, text) |n, t| {
        if (n != t and !(n == '_' and t == '-')) return false;
    }
    return true;
}

/// Fixed-capacity list for repeatable options (no allocator required).
///
///   const Opts = struct {
///       exclude: opt.Multi([]const u8, 32) = .{},
///       pub const meta = .{ .exclude = .{ .short = 'x' } };
///   };
pub fn Multi(comptime Elem: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();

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

pub fn listElemType(comptime ListT: type) ?type {
    if (@typeInfo(ListT) != .@"struct") return null;

    if (!@hasDecl(ListT, "append")) return null;
    const append_info = @typeInfo(@TypeOf(ListT.append));
    if (append_info != .@"fn") return null;
    const params = append_info.@"fn".param_types;
    if (params.len != 2) return null;

    const fields = @typeInfo(ListT).@"struct".field_names;
    var elem: ?type = null;
    inline for (fields) |field_name| {
        if (std.mem.eql(u8, field_name, "items")) {
            const info = @typeInfo(@FieldType(ListT, field_name));
            if (info == .pointer and info.pointer.size == .slice) elem = info.pointer.child;
        }
        if (std.mem.eql(u8, field_name, "buffer")) {
            const info = @typeInfo(@FieldType(ListT, field_name));
            if (info == .array) elem = info.array.child;
        }
    }

    const found = elem orelse return null;
    const item_param = params[1] orelse return null;
    if (item_param != found) return null;

    return found;
}

fn isBuiltinScalar(comptime T: type) bool {
    return T == []const u8 or switch (@typeInfo(T)) {
        .int, .float, .@"enum" => true,
        else => false,
    };
}

fn isValueType(comptime T: type, comptime Hooks: type) bool {
    if (isCustomScalar(T, Hooks)) return true;
    if (@typeInfo(T) == .optional) {
        const Child = @typeInfo(T).optional.child;
        return Child == bool or (@typeInfo(Child) != .optional and isValueType(Child, Hooks));
    }
    if (listElemType(T)) |Elem| return isValueType(Elem, Hooks);
    return T == bool or isBuiltinScalar(T);
}

/// `--no-<b>` would be ambiguous: `a` is spelled `no_<b>` and `b` can be negated.
fn negationClash(comptime a: Leaf, comptime b: Leaf) bool {
    return isNegatable(b) and std.mem.eql(u8, a.name, "no_" ++ b.name);
}

fn validateNoNegationClash(comptime a: Leaf, comptime b: Leaf) void {
    if (negationClash(a, b) or negationClash(b, a)) {
        @compileError("ambiguous option names: " ++ displayName(a) ++ " and " ++ displayName(b) ++ " (negation of the other)");
    }
}

fn displayName(comptime leaf: Leaf) []const u8 {
    comptime {
        var buf: [leaf.name.len]u8 = undefined;
        for (leaf.name, 0..) |c, i| buf[i] = if (c == '_') '-' else c;
        const final = buf;
        return "--" ++ &final;
    }
}

fn validateMeta(comptime T: type, comptime Hooks: type) void {
    const info = @typeInfo(T).@"struct";

    if (@hasDecl(T, "meta")) {
        for (@typeInfo(@TypeOf(T.meta)).@"struct".field_names) |meta_field| {
            if (!@hasField(T, meta_field)) {
                @compileError("meta entry has no matching option field: " ++ @typeName(T) ++ "." ++ meta_field);
            }
        }
    }

    for (info.field_names, info.field_types) |field_name, F| {
        if (hasMeta(T, field_name, "parse")) continue;
        if (isSectionType(F, Hooks)) {
            for (.{ "short", "flag_value", "no_value" }) |key| {
                if (hasMeta(T, field_name, key)) {
                    @compileError("meta ." ++ key ++ " is not allowed on nested option struct " ++ @typeName(T) ++ "." ++ field_name);
                }
            }
            validateMeta(F, Hooks);
        } else if (@typeInfo(F) == .optional and isSectionType(@typeInfo(F).optional.child, Hooks)) {
            @compileError("optional nested option structs are not supported: " ++ @typeName(T) ++ "." ++ field_name);
        }
    }
}

pub fn validateOptionStruct(comptime T: type, comptime Hooks: type) void {
    comptime {
        @setEvalBranchQuota(1_000_000);
        if (@typeInfo(T) != .@"struct") @compileError("options must be a struct: " ++ @typeName(T));
        if (@hasDecl(Hooks, "isScalar") and !@hasDecl(Hooks, "decodeScalar")) {
            @compileError("hooks declare isScalar but not decodeScalar: " ++ @typeName(Hooks));
        }

        validateMeta(T, Hooks);

        const all = leaves(T, Hooks);
        for (all, 0..) |leaf, idx| {
            if (leaf.name.len > scanner.max_name_len) {
                @compileError("option name too long: " ++ displayName(leaf));
            }
            if (!hasMeta(leaf.Owner, leaf.field, "parse") and !isValueType(LeafType(leaf), Hooks)) {
                @compileError("unsupported option type " ++ @typeName(LeafType(leaf)) ++ " for " ++ displayName(leaf) ++
                    "; use meta .parse or declare it in hooks isScalar/decodeScalar");
            }
            for (all[idx + 1 ..]) |other| {
                if (std.mem.eql(u8, leaf.name, other.name)) {
                    @compileError("duplicate long option " ++ displayName(leaf) ++ " in " ++ @typeName(T));
                }
                validateNoNegationClash(leaf, other);
                if (leafShort(leaf)) |a| {
                    if (leafShort(other)) |b| {
                        if (a == b) @compileError("duplicate short option in " ++ @typeName(T) ++ ": " ++ displayName(leaf) ++ " and " ++ displayName(other));
                    }
                }
            }
        }
    }
}

pub fn validateNoDuplicatesBetween(comptime A: type, comptime B: type, comptime Hooks: type) void {
    comptime {
        @setEvalBranchQuota(1_000_000);
        for (leaves(A, Hooks)) |a| {
            for (leaves(B, Hooks)) |b| {
                if (std.mem.eql(u8, a.name, b.name)) {
                    @compileError("duplicate long option in visible command path: " ++ displayName(a) ++ " in " ++ @typeName(A) ++ " and " ++ @typeName(B));
                }
                validateNoNegationClash(a, b);
                if (leafShort(a)) |sa| {
                    if (leafShort(b)) |sb| {
                        if (sa == sb) @compileError("duplicate short option in visible command path between " ++ @typeName(A) ++ " and " ++ @typeName(B));
                    }
                }
            }
        }
    }
}
