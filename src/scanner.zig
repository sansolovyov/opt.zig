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

/// One short option binding within a scope.
pub const ShortSlot = struct {
    byte: u8,
    mode: ValueMode,
    id: u16,
};

/// One slot in a comptime long-option lookup table (`name.len == 0` is empty).
pub const LongSlot = struct {
    name: []const u8 = "",
    match: Match = .help,
};

const empty_long_slot = [_]LongSlot{.{}};

/// Per-scope lookup tables shared across every `View` that includes the scope.
pub const ScopeTable = struct {
    scope: u8 = 0,
    shorts: []const ShortSlot = &.{},
    entries: []const LongSlot = &.{},
    long_slots: [*]const LongSlot = &empty_long_slot,
    long_mask: usize = 0,
};

pub inline fn normSep(strict_kebab: bool, c: u8) u8 {
    return if (!strict_kebab and c == '_') '-' else c;
}

inline fn findEq(s: []const u8) usize {
    const Vec = @Vector(8, u8);
    var i: usize = 0;
    while (i + 8 <= s.len) : (i += 8) {
        const chunk: Vec = s[i..][0..8].*;
        if (std.simd.firstTrue(chunk == @as(Vec, @splat('=')))) |off| return i + off;
    }
    while (i < s.len) : (i += 1) {
        if (s[i] == '=') return i;
    }
    return s.len;
}

/// Constant-time O(1) identifier hash sampling 4 positions plus length.
pub inline fn hashSpelling(strict_kebab: bool, text: []const u8) u32 {
    const n = text.len;
    if (n == 0) return 0;
    const b0: u32 = normSep(strict_kebab, text[0]);
    const b1: u32 = normSep(strict_kebab, text[n >> 2]);
    const b2: u32 = normSep(strict_kebab, text[(n * 3) >> 2]);
    const b3: u32 = normSep(strict_kebab, text[n - 1]);
    const sample: u32 = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
    const h = (sample ^ (@as(u32, @truncate(n)) *% 0x9e3779b1)) *% 0x85ebca6b;
    return h ^ (h >> 16);
}

inline fn eqlBytes(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    if (a.len >= 8 and b.len >= 8) {
        if (a.len <= 16 and b.len <= 16) {
            const a0 = std.mem.readInt(u64, a[0..8], .little);
            const b0 = std.mem.readInt(u64, b[0..8], .little);
            const a1 = std.mem.readInt(u64, a[a.len - 8 ..][0..8], .little);
            const b1 = std.mem.readInt(u64, b[b.len - 8 ..][0..8], .little);
            return ((a0 ^ b0) | (a1 ^ b1)) == 0;
        }
        return std.mem.eql(u8, a, b);
    }
    if (a.len >= 4 and b.len >= 4) {
        const a0 = std.mem.readInt(u32, a[0..4], .little);
        const b0 = std.mem.readInt(u32, b[0..4], .little);
        const a1 = std.mem.readInt(u32, a[a.len - 4 ..][0..4], .little);
        const b1 = std.mem.readInt(u32, b[b.len - 4 ..][0..4], .little);
        return ((a0 ^ b0) | (a1 ^ b1)) == 0;
    }
    for (a, b) |ca, cb| {
        if (ca != cb) return false;
    }
    return true;
}

/// Match a comptime-known kebab spelling against `text`. Unrolling `canonical` lets LLVM
/// coalesce non-hyphen runs into single 32/64-bit immediate word comparisons automatically.
pub inline fn matchComptime(comptime strict_kebab: bool, comptime canonical: []const u8, text: []const u8) bool {
    if (text.len != canonical.len) return false;
    inline for (canonical, 0..) |a, i| {
        const b = text[i];
        if (comptime !strict_kebab and a == '-') {
            if (b != '-' and b != '_') return false;
        } else {
            if (b != a) return false;
        }
    }
    return true;
}

/// Match a kebab-normalized spelling (no `_`) against `text`: `-` in `canonical` also
/// matches `_` in `text` unless `strict_kebab` is set.
pub inline fn matchCanonical(strict_kebab: bool, canonical: []const u8, text: []const u8) bool {
    if (canonical.len != text.len) return false;
    if (eqlBytes(canonical, text)) return true;
    if (strict_kebab) return false;
    for (canonical, text) |a, b| {
        if (a != b and !(a == '-' and b == '_')) return false;
    }
    return true;
}

inline fn withScope(m: Match, scope: u8) Match {
    return switch (m) {
        .help => .help,
        .option => |o| .{ .option = .{ .id = o.id, .scope = scope, .mode = o.mode } },
        .negated => |o| .{ .negated = .{ .id = o.id, .scope = scope } },
    };
}

inline fn withScopeComptime(m: Match, comptime scope: u8) Match {
    if (comptime scope == 0) return m;
    return withScope(m, scope);
}

noinline fn probeLongSlots(comptime strict_kebab: bool, slots: [*]const LongSlot, mask: usize, text: []const u8) ?*const LongSlot {
    const h = hashSpelling(strict_kebab, text);
    var idx: usize = h & mask;
    while (true) : (idx = (idx + 1) & mask) {
        const slot = &slots[idx];
        if (slot.name.len == 0) return null;
        if (matchCanonical(strict_kebab, slot.name, text)) return slot;
    }
}

/// Stateless option spelling resolver over one or more `ScopeTable`s.
pub const Resolver = struct {
    scopes: []const ScopeTable,
    strict_kebab: bool,

    pub inline fn resolveLong(self: Resolver, text: []const u8) ?Match {
        if (text.len == 0) return null;
        if (eqlBytes(text, "help")) return .help;
        for (self.scopes) |st| {
            const hit = if (self.strict_kebab)
                probeLongSlots(true, st.long_slots, st.long_mask, text)
            else
                probeLongSlots(false, st.long_slots, st.long_mask, text);
            if (hit) |slot| return withScope(slot.match, st.scope);
        }
        return null;
    }

    pub inline fn resolveLongComptime(comptime self: Resolver, text: []const u8) ?Match {
        if (text.len == 0) return null;
        if (matchComptime(true, "help", text)) return .help;
        inline for (self.scopes) |st| {
            if (comptime st.entries.len > 0) {
                inline for (st.entries) |e| {
                    if (matchComptime(self.strict_kebab, e.name, text)) return withScopeComptime(e.match, st.scope);
                }
            } else {
                if (probeLongSlots(self.strict_kebab, st.long_slots, st.long_mask, text)) |slot| {
                    return withScopeComptime(slot.match, st.scope);
                }
            }
        }
        return null;
    }

    pub inline fn resolveShort(self: Resolver, c: u8) ?Match {
        if (c == 'h') return .help;
        for (self.scopes) |st| {
            for (st.shorts) |s| {
                if (s.byte == c) return .{ .option = .{ .id = s.id, .scope = st.scope, .mode = s.mode } };
            }
        }
        return null;
    }

    pub inline fn resolveShortComptime(comptime self: Resolver, c: u8) ?Match {
        if (c == 'h') return .help;
        inline for (self.scopes) |st| {
            inline for (st.shorts) |s| {
                if (c == s.byte) return .{ .option = .{ .id = s.id, .scope = st.scope, .mode = s.mode } };
            }
        }
        return null;
    }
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
    positional,
    option: struct {
        id: u16,
        scope: u8,
        negated: bool,
        has_value: bool,
    },
};

/// Owns argv syntax: dashes, `=value`, short bundles, `--`, and value consumption.
/// A `Resolver` decides what each spelling means.
pub const ArgScanner = struct {
    args: []const []const u8,
    value: []const u8 = "",
    i: usize = 0,
    short_i: usize = 0,
    /// Index in `args` of the most recently yielded token.
    token_index: usize = 0,
    /// Short option letter for the most recently yielded short `.option` or `.unknown` token.
    last_short: u8 = 0,
    stop_options: bool = false,

    pub inline fn init(args: []const []const u8) ArgScanner {
        return .{ .args = args };
    }

    /// Reconstruct the option spelling as typed for an `.option` or `.unknown` token.
    /// Called only on the error path.
    pub fn reconstructOptionName(args: []const []const u8, token_index: usize, last_short: u8) OptionName {
        const arg = args[token_index];
        if (arg.len > 2 and arg[0] == '-' and arg[1] == '-') {
            const body = arg[2..];
            for (body, 0..) |c, idx| {
                if (c == '=') return .{ .long = body[0..idx] };
            }
            return .{ .long = body };
        }
        return .{ .short = last_short };
    }

    pub fn optionName(self: *const ArgScanner) OptionName {
        return reconstructOptionName(self.args, self.token_index, self.last_short);
    }

    /// Drain all remaining arguments at once (used after `--` when no commands are active).
    pub inline fn takeRemaining(self: *ArgScanner) []const []const u8 {
        const rem = self.args[self.i..];
        self.i = self.args.len;
        return rem;
    }

    /// Consume the next argument as a value, whatever it looks like.
    inline fn takeValue(self: *ArgScanner) ?[]const u8 {
        if (self.i >= self.args.len) return null;
        defer self.i += 1;
        return self.args[self.i];
    }

    pub inline fn next(self: *ArgScanner, comptime resolver: Resolver) ?Token {
        while (self.i < self.args.len) {
            if (self.short_i != 0) return self.nextShort(resolver);

            const index = self.i;
            const arg = self.args[index];

            if (self.stop_options or arg.len < 2 or arg[0] != '-') {
                self.token_index = index;
                self.i = index + 1;
                return .positional;
            }

            if (arg[1] != '-') {
                self.short_i = 1;
                continue;
            }

            if (arg.len == 2) {
                self.stop_options = true;
                self.i = index + 1;
                return .end_options;
            }

            const body = arg[2..];
            const eq_pos = findEq(body);
            const typed = body[0..eq_pos];
            var has_value = eq_pos < body.len;
            if (has_value) self.value = body[eq_pos + 1 ..];
            self.i = index + 1;
            self.token_index = index;

            const match = resolver.resolveLongComptime(typed) orelse return .unknown;
            switch (match) {
                .help => return .help,
                .option => |o| {
                    if (!has_value and o.mode == .required) {
                        if (self.takeValue()) |v| {
                            self.value = v;
                            has_value = true;
                        }
                    }
                    return .{ .option = .{ .id = o.id, .scope = o.scope, .negated = false, .has_value = has_value } };
                },
                .negated => |o| {
                    return .{ .option = .{ .id = o.id, .scope = o.scope, .negated = true, .has_value = has_value } };
                },
            }
        }

        return null;
    }

    /// One letter of a short bundle such as `-vdn`. A value-taking letter consumes the
    /// rest of the bundle (`-nfoo`) or, when required, the next argument.
    inline fn nextShort(self: *ArgScanner, comptime resolver: Resolver) Token {
        const index = self.i;
        const arg = self.args[index];
        const c = arg[self.short_i];
        const rest = arg[self.short_i + 1 ..];
        self.token_index = index;
        self.last_short = c;

        const match = resolver.resolveShortComptime(c) orelse {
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

        var has_value = false;
        if (o.mode == .none) {
            self.short_i += 1;
            if (rest.len == 0) self.endBundle();
        } else {
            self.endBundle();
            if (rest.len > 0) {
                self.value = rest;
                has_value = true;
            } else if (o.mode == .required) {
                if (self.takeValue()) |v| {
                    self.value = v;
                    has_value = true;
                }
            }
        }
        return .{ .option = .{ .id = o.id, .scope = o.scope, .negated = false, .has_value = has_value } };
    }

    inline fn endBundle(self: *ArgScanner) void {
        self.short_i = 0;
        self.i += 1;
    }
};
