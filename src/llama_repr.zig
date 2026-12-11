//! Values as strings, the way llama.cpp's chat-template engine writes them.
//!
//! Chat templates turn tool definitions and tool-call arguments into text:
//! `'>>>' + call.name + '\n' + call.arguments` concatenates a mapping, `tool
//! | string` and `tool | tojson` write one, `content | trim` trims a list or
//! none. llama.cpp's engine (`common/jinja/value.h`, `value.cpp`) answers
//! each with Python's habits -- `{'name': 'x'}`, `None`, `True` -- and its
//! `tojson` keeps a mapping's insertion order, where Jinja2's sorts it. A
//! model was trained on what its template printed under Hugging Face's
//! Python, which llama.cpp follows, so this module follows llama.cpp:
//!
//! - `LlamaRepr.asString` is `value_t::as_string()`;
//! - `LlamaRepr.repr` is `value_to_string_repr()`;
//! - `LlamaRepr.json` is `value_to_json()`, with `tojson`'s separators, and
//!   `LlamaRepr.ensureAscii` its `json_ensure_ascii_preserving_format()`.

const std = @import("std");
const value_mod = @import("value.zig");
const exceptions = @import("exceptions.zig");

/// `JINJA_RECURSIVE_LIMIT` (llama.cpp `common/jinja/utils.h`): how deep
/// llama.cpp lets a template, a value or a chain of macro calls nest.
pub const recursive_limit: usize = 128;

/// llama.cpp's string, repr and JSON writers, its equality, and its builtin
/// tables, as stateless functions.
pub const LlamaRepr = struct {
    const Self = @This();

    /// What the writers can fail with: a value llama.cpp has no string for,
    /// or allocation.
    pub const Error = exceptions.TemplateError || std.mem.Allocator.Error;

    /// One type's builtin names as a set, for a lookup that costs one
    /// comparison rather than one per name.
    ///
    /// - `names`: The type's builtin names.
    /// - Returns: The set, built at compile time.
    fn builtinSet(comptime names: []const []const u8) std.StaticStringMap(void) {
        const entries = comptime blk: {
            var kvs: [names.len]struct { []const u8 } = undefined;
            for (names, 0..) |n, i| kvs[i] = .{n};
            break :blk kvs;
        };
        return .initComptime(entries);
    }

    const string_builtins = builtinSet(&.{ "default", "upper", "lower", "strip", "rstrip", "lstrip", "title", "capitalize", "length", "startswith", "endswith", "split", "rsplit", "replace", "format", "int", "float", "string", "slice", "safe", "tojson", "indent", "join" });
    const number_builtins = builtinSet(&.{ "default", "abs", "int", "float", "safe", "string", "tojson" });
    const bool_builtins = builtinSet(&.{ "default", "int", "float", "safe", "string", "tojson" });
    const array_builtins = builtinSet(&.{ "default", "list", "first", "last", "length", "slice", "selectattr", "select", "rejectattr", "reject", "join", "string", "tojson", "map", "append", "pop", "sort", "reverse", "min", "max", "unique", "sum" });
    const object_builtins = builtinSet(&.{ "default", "get", "keys", "values", "items", "list", "tojson", "string", "length", "dictsort", "join" });
    const none_builtins = builtinSet(&.{ "default", "tojson", "string", "safe", "items", "map", "reject", "rejectattr", "select", "selectattr", "unique" });
    const undefined_builtins = builtinSet(&.{ "default", "capitalize", "first", "items", "join", "last", "length", "list", "lower", "map", "max", "min", "reject", "rejectattr", "replace", "reverse", "safe", "select", "selectattr", "sort", "string", "strip", "sum", "title", "truncate", "unique", "upper", "wordcount" });

    /// Writes `v` as llama.cpp's `value_t::as_string()` does.
    ///
    /// A value it has no string for -- an undefined, a callable -- is an
    /// error, as its `throw_type_error` is.
    ///
    /// - `allocator`: Owns the returned string.
    /// - `v`: The value to write.
    /// - Returns: The string, owned by the caller; fails with `error.TypeError`
    ///   when `v` itself is an undefined, callable, custom or async value.
    pub fn asString(allocator: std.mem.Allocator, v: value_mod.Value) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try appendString(&out, allocator, v);
        return out.toOwnedSlice(allocator);
    }

    /// Writes `v` as llama.cpp's `value_to_string_repr()` does.
    ///
    /// A string is quoted with `'` -- or written as JSON when it holds one --
    /// anything else as its `as_repr()`.
    ///
    /// - `allocator`: Owns the returned string.
    /// - `v`: The value to write.
    /// - Returns: The string, owned by the caller; fails only on allocation.
    pub fn repr(allocator: std.mem.Allocator, v: value_mod.Value) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try appendRepr(&out, allocator, v);
        return out.toOwnedSlice(allocator);
    }

    /// Writes `v` as llama.cpp's `value_to_json(val, indent, item_sep,
    /// key_sep)` does.
    ///
    /// A mapping keeps insertion order; a non-finite float is written as
    /// `NaN`/`Infinity`, which is not JSON, and anything without a JSON form as `null`.
    ///
    /// - `allocator`: Owns the returned string.
    /// - `v`: The value to write.
    /// - `indent`: Spaces per level, or negative for one line.
    /// - `item_sep`: Written between items.
    /// - `key_sep`: Written between a key and its value.
    /// - Returns: The JSON text, owned by the caller; fails only on allocation.
    pub fn json(allocator: std.mem.Allocator, v: value_mod.Value, indent: i64, item_sep: []const u8, key_sep: []const u8) Error![]u8 {
        return jsonSortKeys(allocator, v, indent, item_sep, key_sep, false);
    }

    /// Writes `v` as llama.cpp's `value_to_json(val, indent, item_sep,
    /// key_sep, sort_keys)` does (value.cpp:1857 @171527522): `json`, with
    /// every mapping's keys in UTF-8 byte order when `sort_keys` is set, as
    /// Python's `json.dumps(sort_keys=True)` orders them (byte order is code
    /// point order), equal keys -- a float key written like a string one --
    /// in insertion order.
    ///
    /// - `allocator`: Owns the returned string.
    /// - `v`: The value to write.
    /// - `indent`: Spaces per level, or negative for one line.
    /// - `item_sep`: Written between items.
    /// - `key_sep`: Written between a key and its value.
    /// - `sort_keys`: Whether to sort each mapping's keys.
    /// - Returns: The JSON text, owned by the caller; fails only on allocation.
    pub fn jsonSortKeys(allocator: std.mem.Allocator, v: value_mod.Value, indent: i64, item_sep: []const u8, key_sep: []const u8, sort_keys: bool) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try appendJson(&out, allocator, v, 0, .{ .indent = indent, .item_sep = item_sep, .key_sep = key_sep, .sort_keys = sort_keys });
        return out.toOwnedSlice(allocator);
    }

    /// How `appendJson` lays out what it writes: `jsonSortKeys`'s arguments.
    const JsonLayout = struct {
        indent: i64,
        item_sep: []const u8,
        key_sep: []const u8,
        sort_keys: bool = false,
    };

    /// Escapes every non-ASCII code point inside the strings of JSON text,
    /// keeping its layout.
    ///
    /// This is llama.cpp's `json_ensure_ascii_preserving_format()`; a
    /// malformed byte becomes `\ufffd`, and a code point past the BMP a
    /// surrogate pair.
    ///
    /// - `allocator`: Owns the returned string.
    /// - `s`: The JSON text.
    /// - Returns: The escaped text, owned by the caller; fails only on allocation.
    pub fn ensureAscii(allocator: std.mem.Allocator, s: []const u8) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var in_string = false;
        var escaped = false;
        var pos: usize = 0;
        while (pos < s.len) {
            const ch = s[pos];
            if (!in_string) {
                try out.append(allocator, ch);
                if (ch == '"') in_string = true;
                pos += 1;
                continue;
            }
            if (escaped) {
                try out.append(allocator, ch);
                escaped = false;
                pos += 1;
                continue;
            }
            if (ch == '\\') {
                try out.append(allocator, ch);
                escaped = true;
                pos += 1;
                continue;
            }
            if (ch == '"') {
                try out.append(allocator, ch);
                in_string = false;
                pos += 1;
                continue;
            }
            if (ch < 0x80) {
                try out.append(allocator, ch);
                pos += 1;
                continue;
            }
            const parsed = parseUtf8(s, pos) orelse {
                try out.appendSlice(allocator, "\\ufffd");
                pos += 1;
                continue;
            };
            try appendAsciiEscape(&out, allocator, parsed.cp);
            pos += parsed.len;
        }
        return out.toOwnedSlice(allocator);
    }

    /// Compares two values as llama.cpp's `==` (`value_t::equivalent`,
    /// value.h) does.
    ///
    /// Strings compare by text, numbers by both their integer and
    /// double, none and undefined each only to itself, and two lists or
    /// mappings element by element -- but only when neither holds a list or
    /// mapping, which makes such a value equal to nothing, itself included.
    ///
    /// - `a`: The left operand.
    /// - `b`: The right operand.
    /// - Returns: True when llama.cpp's engine finds them equal.
    pub fn equal(a: value_mod.Value, b: value_mod.Value) bool {
        switch (a) {
            .string, .markup => {
                const as = if (a == .string) a.string else a.markup.content;
                return switch (b) {
                    .string => |bs| std.mem.eql(u8, as, bs),
                    .markup => |m| std.mem.eql(u8, as, m.content),
                    else => false,
                };
            },
            .integer, .float, .boolean => {
                const x = numberPair(a).?;
                const y = numberPair(b) orelse return false;
                return x.i == y.i and x.f == y.f;
            },
            .null => return b == .null,
            .undefined => return b == .undefined,
            .list => |l| {
                if (b != .list or !hashable(a) or !hashable(b)) return false;
                const r = b.list.items.items;
                if (l.items.items.len != r.len) return false;
                for (l.items.items, r) |x, y| if (!equal(x, y)) return false;
                return true;
            },
            .dict => |d| {
                if (b != .dict or !hashable(a) or !hashable(b)) return false;
                const r = b.dict;
                if (d.map.count() != r.map.count()) return false;
                for (d.map.keys(), d.map.values(), r.map.keys(), r.map.values()) |ka, va, kb, vb| {
                    if (!std.mem.eql(u8, ka, kb) or !equal(va, vb)) return false;
                }
                return true;
            },
            else => return false,
        }
    }

    /// llama.cpp's `value_compare()` (value.cpp) for `eq`, which is not its
    /// `==` on values: numbers compare as floats, a string and a number as
    /// their strings, two booleans as booleans, and anything else, none with
    /// none included, is unequal.
    ///
    /// - `allocator`: Scratch for the strings of a number.
    /// - `a`: The first value.
    /// - `b`: The second value.
    /// - Returns: Whether they compare equal.
    pub fn compareEq(allocator: std.mem.Allocator, a: value_mod.Value, b: value_mod.Value) Error!bool {
        const a_num = a == .integer or a == .float;
        const b_num = b == .integer or b == .float;
        if (a_num and b_num) return numberPair(a).?.f == numberPair(b).?.f;
        const a_str = a == .string or a == .markup;
        const b_str = b == .string or b == .markup;
        if ((a_str or a_num) and (b_str or b_num)) {
            const x = try asString(allocator, a);
            defer allocator.free(x);
            const y = try asString(allocator, b);
            defer allocator.free(y);
            return std.mem.eql(u8, x, y);
        }
        if (a == .boolean and b == .boolean) return a.boolean == b.boolean;
        return false;
    }

    /// Resolves a filter's alias as llama.cpp's `filter_expression` does.
    ///
    /// `count`, `d`, `e` and `trim` are `length`, `default`, `escape`,
    /// `strip`.
    ///
    /// - `name`: The name the template wrote.
    /// - Returns: The canonical name, borrowed from `name` or static memory.
    pub fn canonicalFilter(name: []const u8) []const u8 {
        if (std.mem.eql(u8, name, "count")) return "length";
        if (std.mem.eql(u8, name, "d")) return "default";
        if (std.mem.eql(u8, name, "e")) return "escape";
        if (std.mem.eql(u8, name, "trim")) return "strip";
        return name;
    }

    /// Reports whether llama.cpp's engine has a builtin `name` for a value of
    /// `v`'s type.
    ///
    /// The tables are each type's `get_builtins()` (value.cpp): what a filter or
    /// a method call on it can reach. Anything else is an unknown filter
    /// there, or an undefined attribute that cannot be called.
    ///
    /// - `v`: The value whose type decides the table.
    /// - `name`: The canonical filter or method name.
    /// - Returns: True when the builtin exists, or for a type llama.cpp has
    ///   no table for.
    pub fn hasBuiltin(v: value_mod.Value, name: []const u8) bool {
        const table: *const std.StaticStringMap(void) = switch (v) {
            .string, .markup => &string_builtins,
            .integer, .float => &number_builtins,
            .boolean => &bool_builtins,
            .list => &array_builtins,
            // a namespace has no methods, as a context and a loop have none
            .dict => |d| if (d.shared) return false else &object_builtins,
            .null => &none_builtins,
            .undefined => &undefined_builtins,
            else => return true,
        };
        return table.has(name);
    }

    /// What one of llama.cpp's builtins accepts besides its input, as its
    /// `ensure_kwargs` and `ensure_count` check it (value.cpp, v0.9.0).
    const ArgRule = struct { kwargs: []const []const u8, max_count: usize };

    /// `upper`, `lower`, `title`, `capitalize`: the input alone.
    const no_args_rule: ArgRule = .{ .kwargs = &.{}, .max_count = 1 };
    /// `strip`: one more, positional or `chars`.
    const strip_rule: ArgRule = .{ .kwargs = &.{"chars"}, .max_count = 2 };
    /// `join`: two more, positional or `d` and `attribute`.
    const join_rule: ArgRule = .{ .kwargs = &.{ "d", "attribute" }, .max_count = 3 };

    /// The rule llama.cpp's builtin `name` for `v`'s type checks its
    /// arguments by, if it checks them.
    fn argRule(v: value_mod.Value, name: []const u8) ?ArgRule {
        const case_names = [_][]const u8{ "upper", "lower", "title", "capitalize" };
        switch (v) {
            .string, .markup, .undefined => {
                for (case_names) |n| if (std.mem.eql(u8, n, name)) return no_args_rule;
                if (std.mem.eql(u8, name, "strip")) return strip_rule;
                // v1.1.1: lstrip and rstrip check theirs as strip does (value.cpp:742 @1579b0254)
                if (v != .undefined and (std.mem.eql(u8, name, "lstrip") or std.mem.eql(u8, name, "rstrip"))) return strip_rule;
                if (v == .undefined and std.mem.eql(u8, name, "join")) return join_rule;
            },
            .list => if (std.mem.eql(u8, name, "join")) return join_rule,
            else => {},
        }
        return null;
    }

    /// Reports whether llama.cpp's builtin `name` for a value of `v`'s type
    /// accepts these arguments.
    ///
    /// Since v0.9.0 the case builtins take no argument, `strip` only `chars`
    /// and `join` only `d` and `attribute`, and each counts its input and
    /// every argument, keyword or not, against a maximum (`ensure_kwargs`,
    /// `ensure_count`). Any other builtin is not checked here.
    ///
    /// - `v`: The input, after any coercion to a string.
    /// - `name`: The canonical builtin name.
    /// - `n_positional`: The positional arguments after the input.
    /// - `kwargs`: The keyword arguments.
    /// - Returns: False where llama.cpp raises.
    pub fn builtinArgsOk(v: value_mod.Value, name: []const u8, n_positional: usize, kwargs: *const std.StringHashMap(value_mod.Value)) bool {
        const rule = argRule(v, name) orelse return true;
        var keys = kwargs.keyIterator();
        while (keys.next()) |key| {
            const known = for (rule.kwargs) |k| {
                if (std.mem.eql(u8, k, key.*)) break true;
            } else false;
            if (!known) return false;
        }
        return 1 + n_positional + kwargs.count() <= rule.max_count;
    }

    /// llama.cpp's `value_compare(a, b, lt)` (value.cpp:1612 @171527522),
    /// which `dictsort` orders by: two numbers by their doubles; a string
    /// against a number or another string by their strings; anything else
    /// is never less.
    ///
    /// - `allocator`: Scratch for the strings compared.
    /// - `a`, `b`: The values.
    /// - Returns: Whether `a` comes before `b`; fails with
    ///   `error.RuntimeError` for two booleans, which it cannot order.
    pub fn compareLess(allocator: std.mem.Allocator, a: value_mod.Value, b: value_mod.Value) Error!bool {
        const a_num = a == .integer or a == .float;
        const b_num = b == .integer or b == .float;
        if (a_num and b_num) return numberPair(a).?.f < numberPair(b).?.f;
        const a_str = a == .string or a == .markup;
        const b_str = b == .string or b == .markup;
        if ((a_str and (b_num or b_str)) or (b_str and a_num)) {
            const x = try asString(allocator, a);
            defer allocator.free(x);
            const y = try asString(allocator, b);
            defer allocator.free(y);
            return std.mem.order(u8, x, y) == .lt;
        }
        if (a == .boolean and b == .boolean) return exceptions.TemplateError.RuntimeError;
        return false;
    }

    /// An integer as llama.cpp's `value_int_t` keeps its double (value.h:438
    /// @171527522): the nearest double, or an infinity of its sign when that
    /// double does not truncate back to it -- 2^53 + 1 is `inf` -- so
    /// arithmetic on such an integer saturates.
    ///
    /// - `i`: The integer.
    /// - Returns: Its double as llama.cpp computes with it.
    pub fn intAsFloat(i: i64) f64 {
        const f: f64 = @floatFromInt(i);
        if (value_mod.floatToInt(f) != i) return if (i < 0) -std.math.inf(f64) else std.math.inf(f64);
        return f;
    }

    /// Whether `gather_string_parts_recursive()` (runtime.h) would refuse `v`:
    /// a list holding lists nested `recursive_limit` deep. A mapping ends the
    /// walk, as it gathers nothing.
    ///
    /// - `v`: The value about to be output.
    /// - `depth`: How deep `v` already is.
    /// - Returns: True when a list stands too deep.
    pub fn listNestedTooDeep(v: value_mod.Value, depth: usize) bool {
        if (v != .list) return false;
        if (depth >= recursive_limit) return true;
        for (v.list.items.items) |item| {
            if (listNestedTooDeep(item, depth + 1)) return true;
        }
        return false;
    }

    /// Drop the trailing zeros of the fraction written to `out` from `start`.
    fn trimFraction(out: *std.ArrayList(u8), start: usize) void {
        if (std.mem.indexOfScalar(u8, out.items[start..], '.') == null) return;
        var end = out.items.len;
        while (end > start and out.items[end - 1] == '0') end -= 1;
        out.shrinkRetainingCapacity(end);
    }

    /// `std::to_string(double)` -- C's `%f` -- with the trailing zeros
    /// llama.cpp's float `as_string` strips, one kept after the point.
    fn appendFloat(out: *std.ArrayList(u8), allocator: std.mem.Allocator, f: f64) Error!void {
        if (std.math.isNan(f)) return out.appendSlice(allocator, "nan");
        if (std.math.isInf(f)) return out.appendSlice(allocator, if (f < 0) "-inf" else "inf");
        const start = out.items.len;
        try appendFixed6(out, allocator, f);
        trimFraction(out, start);
        if (out.items[out.items.len - 1] == '.') try out.append(allocator, '0');
    }

    /// A finite double as C's `%f` writes it: its exact value rounded to six
    /// decimals, a tie to even, every integer digit exact (`1e23` is
    /// `99999999999999991611392.000000`). Zig's `{d:.6}` rounds the shortest
    /// digits instead, which differs past 2^53 and on ties.
    fn appendFixed6(out: *std.ArrayList(u8), allocator: std.mem.Allocator, f: f64) Error!void {
        const bits: u64 = @bitCast(f);
        if (bits >> 63 != 0) try out.append(allocator, '-');
        const biased: i32 = @intCast((bits >> 52) & 0x7ff);
        const frac = bits & ((@as(u64, 1) << 52) - 1);
        // f = m * 2^e
        const m: u64 = if (biased == 0) frac else frac | (@as(u64, 1) << 52);
        const e: i32 = if (biased == 0) -1074 else biased - 1075;
        if (e >= 0) {
            try appendShiftedInteger(out, allocator, m, @intCast(e));
            return out.appendSlice(allocator, ".000000");
        }
        // m * 10^6 / 2^s, rounded half to even: m < 2^53, so the product fits 73 bits.
        const s: u32 = @intCast(-e);
        const scaled: u128 = @as(u128, m) * 1_000_000;
        var q: u128 = 0;
        if (s < 128) {
            const shift: u7 = @intCast(s);
            q = scaled >> shift;
            const r = scaled & ((@as(u128, 1) << shift) - 1);
            const half = @as(u128, 1) << @intCast(s - 1);
            if (r > half or (r == half and q & 1 == 1)) q += 1;
        }
        try out.print(allocator, "{d}.{d:0>6}", .{ q / 1_000_000, @as(u32, @intCast(q % 1_000_000)) });
    }

    /// `m * 2^e` in decimal, exactly: base-10^9 limbs doubled 29 bits at a
    /// time. A double's integer part has at most 309 digits.
    fn appendShiftedInteger(out: *std.ArrayList(u8), allocator: std.mem.Allocator, m: u64, e: u32) Error!void {
        const base: u64 = 1_000_000_000;
        var limbs: [40]u64 = undefined; // least significant first
        var n: usize = 0;
        var v = m;
        while (true) {
            limbs[n] = v % base;
            n += 1;
            v /= base;
            if (v == 0) break;
        }
        var left = e;
        while (left > 0) {
            const k: u6 = @intCast(@min(left, 29));
            left -= k;
            var carry: u64 = 0;
            for (limbs[0..n]) |*limb| {
                const x = (limb.* << k) + carry;
                limb.* = x % base;
                carry = x / base;
            }
            while (carry > 0) {
                limbs[n] = carry % base;
                n += 1;
                carry /= base;
            }
        }
        try out.print(allocator, "{d}", .{limbs[n - 1]});
        var i = n - 1;
        while (i > 0) {
            i -= 1;
            try out.print(allocator, "{d:0>9}", .{limbs[i]});
        }
    }

    /// Writes `f` as llama.cpp's `float_repr` (value.cpp) does, which is
    /// Python's `repr()` and `str()` of a float.
    ///
    /// The shortest digits that read back as `f`, fixed for 1e-4 <= |f| < 1e16
    /// and `d.ddde+XX` otherwise, `nan`, `inf` and `-inf` as themselves. A
    /// float's `string` and `safe` write this.
    ///
    /// - `allocator`: Owns the returned string.
    /// - `f`: The double.
    /// - Returns: The string, owned by the caller; fails only on allocation.
    pub fn floatRepr(allocator: std.mem.Allocator, f: f64) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try appendFloatRepr(&out, allocator, f);
        return out.toOwnedSlice(allocator);
    }

    fn appendFloatRepr(out: *std.ArrayList(u8), allocator: std.mem.Allocator, f: f64) Error!void {
        if (std.math.isNan(f)) return out.appendSlice(allocator, "nan");
        if (std.math.isInf(f)) return out.appendSlice(allocator, if (f < 0) "-inf" else "inf");
        // The shortest digits that read back, the closest of them to `f`:
        // what float_repr's search over `%.*e` and `strtod` finds.
        var buf: [std.fmt.float.min_buffer_size]u8 = undefined;
        // a buffer of `min_buffer_size` always fits; the error cannot arise
        const sci = std.fmt.float.render(&buf, @abs(f), .{ .mode = .scientific }) catch return exceptions.TemplateError.RuntimeError;
        const e_at = std.mem.indexOfScalar(u8, sci, 'e').?;
        var digit_buf: [32]u8 = undefined;
        var n: usize = 0;
        for (sci[0..e_at]) |c| {
            if (c < '0' or c > '9') continue;
            digit_buf[n] = c;
            n += 1;
        }
        while (n > 1 and digit_buf[n - 1] == '0') n -= 1;
        const digits = digit_buf[0..n];
        const exp10 = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch return exceptions.TemplateError.RuntimeError;

        // fixed notation for 1e-4 <= |f| < 1e16, else d.ddde+XX
        const point = exp10 + 1; // digits before the decimal point
        if (std.math.signbit(f)) try out.append(allocator, '-');
        if (point > -4 and point <= 16) {
            if (point <= 0) {
                try out.appendSlice(allocator, "0.");
                try out.appendNTimes(allocator, '0', @intCast(-point));
                try out.appendSlice(allocator, digits);
            } else if (point >= n) {
                try out.appendSlice(allocator, digits);
                try out.appendNTimes(allocator, '0', @as(usize, @intCast(point)) - n);
                try out.appendSlice(allocator, ".0");
            } else {
                const p: usize = @intCast(point);
                try out.appendSlice(allocator, digits[0..p]);
                try out.append(allocator, '.');
                try out.appendSlice(allocator, digits[p..]);
            }
        } else {
            try out.append(allocator, digits[0]);
            if (n > 1) {
                try out.append(allocator, '.');
                try out.appendSlice(allocator, digits[1..]);
            }
            try out.print(allocator, "e{c}{d:0>2}", .{ @as(u8, if (exp10 < 0) '-' else '+'), @abs(exp10) });
        }
    }

    /// llama.cpp's `float_json` (value.cpp): a float as Python's
    /// `json.dumps` writes it, `NaN`, `Infinity` and `-Infinity` -- which are
    /// not JSON -- and `float_repr` otherwise.
    fn appendFloatJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, f: f64) Error!void {
        if (std.math.isNan(f)) return out.appendSlice(allocator, "NaN");
        if (std.math.isInf(f)) return out.appendSlice(allocator, if (f < 0) "-Infinity" else "Infinity");
        return appendFloatRepr(out, allocator, f);
    }

    fn appendString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, v: value_mod.Value) Error!void {
        switch (v) {
            .string => |s| try out.appendSlice(allocator, s),
            .markup => |m| try out.appendSlice(allocator, m.content),
            .integer => |i| try out.print(allocator, "{d}", .{i}),
            .float => |f| try appendFloat(out, allocator, f),
            .boolean => |b| try out.appendSlice(allocator, if (b) "True" else "False"),
            .null => try out.appendSlice(allocator, "None"),
            .list => |l| {
                try out.append(allocator, '[');
                for (l.items.items, 0..) |item, i| {
                    if (i > 0) try out.appendSlice(allocator, ", ");
                    try appendRepr(out, allocator, item);
                }
                try out.append(allocator, ']');
            },
            .dict => |d| {
                try out.append(allocator, '{');
                var it = d.map.iterator();
                var i: usize = 0;
                while (it.next()) |e| : (i += 1) {
                    if (i > 0) try out.appendSlice(allocator, ", ");
                    if (d.floatKey(e.key_ptr.*)) |f| {
                        try appendFloat(out, allocator, f);
                    } else if (d.intKey(e.key_ptr.*)) |k| {
                        try out.print(allocator, "{d}", .{k});
                    } else try appendRepr(out, allocator, .{ .string = e.key_ptr.* });
                    try out.appendSlice(allocator, ": ");
                    try appendRepr(out, allocator, e.value_ptr.*);
                }
                try out.append(allocator, '}');
            },
            else => return exceptions.TemplateError.TypeError,
        }
    }

    fn appendRepr(out: *std.ArrayList(u8), allocator: std.mem.Allocator, v: value_mod.Value) Error!void {
        switch (v) {
            .string => |s| {
                if (std.mem.indexOfScalar(u8, s, '\'') != null) return appendJson(out, allocator, v, 0, .{ .indent = -1, .item_sep = ", ", .key_sep = ": " });
                try out.append(allocator, '\'');
                try out.appendSlice(allocator, s);
                try out.append(allocator, '\'');
            },
            .undefined => |u| {
                if (u.name.len == 0) try out.appendSlice(allocator, "Undefined") else try out.print(allocator, "Undefined (hint: '{s}')", .{u.name});
            },
            .integer, .float, .boolean, .null, .list, .dict, .markup => try appendString(out, allocator, v),
            else => try out.appendSlice(allocator, "Function"),
        }
    }

    fn appendIndent(out: *std.ArrayList(u8), allocator: std.mem.Allocator, n: i64) Error!void {
        var i: i64 = 0;
        while (i < n) : (i += 1) try out.append(allocator, ' ');
    }

    fn appendJsonString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) Error!void {
        try out.append(allocator, '"');
        for (s) |c| switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0c => try out.appendSlice(allocator, "\\f"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => if (c < 0x20) try out.print(allocator, "\\u{x:0>4}", .{c}) else try out.append(allocator, c),
        };
        try out.append(allocator, '"');
    }

    /// `value_to_json_internal()` (value.cpp): a mapping in insertion order,
    /// or its keys in byte order with `layout.sort_keys`, a float as
    /// `std::ostream` writes a double, and a container nested past
    /// `recursive_limit` refused.
    fn appendJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, v: value_mod.Value, lvl: i64, layout: JsonLayout) Error!void {
        if ((v == .list or v == .dict) and lvl >= recursive_limit) return exceptions.TemplateError.RuntimeError;
        const indent = layout.indent;
        const newline = indent >= 0;
        switch (v) {
            .null, .undefined => try out.appendSlice(allocator, "null"),
            .boolean => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
            .integer => |i| try out.print(allocator, "{d}", .{i}),
            .float => |f| try appendFloatJson(out, allocator, f),
            .string => |s| try appendJsonString(out, allocator, s),
            .markup => |m| try appendJsonString(out, allocator, m.content),
            .list => |l| {
                try out.append(allocator, '[');
                if (l.items.items.len != 0) {
                    if (newline) try out.append(allocator, '\n');
                    for (l.items.items, 0..) |item, i| {
                        if (indent > 0) try appendIndent(out, allocator, lvl * indent + indent);
                        try appendJson(out, allocator, item, lvl + 1, layout);
                        if (i < l.items.items.len - 1) try out.appendSlice(allocator, layout.item_sep);
                        if (newline) try out.append(allocator, '\n');
                    }
                    if (indent > 0) try appendIndent(out, allocator, lvl * indent);
                }
                try out.append(allocator, ']');
            },
            .dict => |d| {
                try out.append(allocator, '{');
                const n = d.map.count();
                if (n != 0) {
                    // each key as it is written: a float key as `float_json` writes it
                    const keys = try allocator.alloc([]const u8, n);
                    defer allocator.free(keys);
                    var owned: std.ArrayList([]u8) = .empty;
                    defer {
                        for (owned.items) |k| allocator.free(k);
                        owned.deinit(allocator);
                    }
                    const order = try allocator.alloc(usize, n);
                    defer allocator.free(order);
                    for (d.map.keys(), keys, order, 0..) |key, *written, *slot, i| {
                        slot.* = i;
                        if (d.floatKey(key)) |f| {
                            var text: std.ArrayList(u8) = .empty;
                            errdefer text.deinit(allocator);
                            try appendFloatJson(&text, allocator, f);
                            const owned_key = try text.toOwnedSlice(allocator);
                            owned.append(allocator, owned_key) catch |err| {
                                allocator.free(owned_key);
                                return err;
                            };
                            written.* = owned_key;
                        } else written.* = key;
                    }
                    if (layout.sort_keys) std.sort.insertion(usize, order, keys, keyLessThan);
                    if (newline) try out.append(allocator, '\n');
                    const values = d.map.values();
                    for (order, 0..) |at, i| {
                        if (indent > 0) try appendIndent(out, allocator, lvl * indent + indent);
                        try appendJsonString(out, allocator, keys[at]);
                        try out.appendSlice(allocator, layout.key_sep);
                        try appendJson(out, allocator, values[at], lvl + 1, layout);
                        if (i < n - 1) try out.appendSlice(allocator, layout.item_sep);
                        if (newline) try out.append(allocator, '\n');
                    }
                    if (indent > 0) try appendIndent(out, allocator, lvl * indent);
                }
                try out.append(allocator, '}');
            },
            else => try out.appendSlice(allocator, "null"),
        }
    }

    /// Byte order of two written keys, by their index: `std::stable_sort`'s
    /// comparison in `value_to_json_internal`.
    fn keyLessThan(keys: []const []const u8, a: usize, b: usize) bool {
        return std.mem.order(u8, keys[a], keys[b]) == .lt;
    }

    /// One code point as `\uXXXX`, a pair of them past the BMP.
    fn appendAsciiEscape(out: *std.ArrayList(u8), allocator: std.mem.Allocator, cp: u21) Error!void {
        if (cp <= 0xFFFF) return out.print(allocator, "\\u{x:0>4}", .{cp});
        const c = @as(u32, cp) - 0x10000;
        try out.print(allocator, "\\u{x:0>4}", .{0xD800 + ((c >> 10) & 0x3FF)});
        try out.print(allocator, "\\u{x:0>4}", .{0xDC00 + (c & 0x3FF)});
    }

    /// `common_parse_utf8_codepoint`: the code point at `pos` and its length,
    /// or null for a malformed or cut sequence.
    ///
    /// - `s`: The bytes.
    /// - `pos`: Where the code point starts; below `s.len`.
    /// - Returns: The code point and its length in bytes, or null.
    pub fn parseUtf8(s: []const u8, pos: usize) ?struct { cp: u21, len: usize } {
        const c0 = s[pos];
        if (c0 & 0x80 == 0) return .{ .cp = c0, .len = 1 };
        if (c0 & 0x40 == 0) return null;
        if (c0 & 0x20 == 0) {
            if (pos + 1 >= s.len or s[pos + 1] & 0xc0 != 0x80) return null;
            return .{ .cp = (@as(u21, c0 & 0x1f) << 6) | (s[pos + 1] & 0x3f), .len = 2 };
        }
        if (c0 & 0x10 == 0) {
            if (pos + 2 >= s.len or s[pos + 1] & 0xc0 != 0x80 or s[pos + 2] & 0xc0 != 0x80) return null;
            return .{ .cp = (@as(u21, c0 & 0x0f) << 12) | (@as(u21, s[pos + 1] & 0x3f) << 6) | (s[pos + 2] & 0x3f), .len = 3 };
        }
        if (c0 & 0x08 == 0) {
            if (pos + 3 >= s.len or s[pos + 1] & 0xc0 != 0x80 or s[pos + 2] & 0xc0 != 0x80 or s[pos + 3] & 0xc0 != 0x80) return null;
            return .{ .cp = (@as(u21, c0 & 0x07) << 18) | (@as(u21, s[pos + 1] & 0x3f) << 12) | (@as(u21, s[pos + 2] & 0x3f) << 6) | (s[pos + 3] & 0x3f), .len = 4 };
        }
        return null;
    }

    /// Whether llama.cpp's engine can compare a container (`is_hashable`):
    /// one holding another container, or anything but a scalar, cannot.
    fn hashable(v: value_mod.Value) bool {
        switch (v) {
            .list => |l| for (l.items.items) |item| if (!scalar(item)) return false,
            .dict => |d| for (d.map.values()) |item| if (!scalar(item)) return false,
            else => {},
        }
        return true;
    }

    fn scalar(v: value_mod.Value) bool {
        return switch (v) {
            .string, .markup, .integer, .float, .boolean, .null => true,
            else => false,
        };
    }

    /// A number as llama.cpp keeps it: an integer and its double (`intAsFloat`),
    /// a double and its saturating truncation (0 when not finite).
    fn numberPair(v: value_mod.Value) ?struct { i: i64, f: f64 } {
        return switch (v) {
            .integer => |i| .{ .i = i, .f = intAsFloat(i) },
            .float => |f| .{ .i = if (std.math.isFinite(f)) value_mod.floatToInt(f) else 0, .f = f },
            .boolean => |b| .{ .i = @intFromBool(b), .f = if (b) 1 else 0 },
            else => null,
        };
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
}

test "a mapping writes as Python would, and as JSON in order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();
    const d = try allocator.create(value_mod.Dict);
    d.* = value_mod.Dict.init(allocator);
    try d.set("z", .{ .string = "it's" });
    try d.set("a", .null);
    try d.set("f", .{ .float = 2.5 });
    try std.testing.expectEqualStrings("{'z': \"it's\", 'a': None, 'f': 2.5}", try LlamaRepr.asString(allocator, .{ .dict = d }));
    try std.testing.expectEqualStrings("{\"z\": \"it's\", \"a\": null, \"f\": 2.5}", try LlamaRepr.json(allocator, .{ .dict = d }, -1, ", ", ": "));
    try std.testing.expectEqualStrings("\"\\u00e9\"", try LlamaRepr.ensureAscii(allocator, "\"\xc3\xa9\""));
    var out: std.ArrayList(u8) = .empty;
    for ([_]f64{ 0.1, 100000, 1e16, 0.0001, 0.00001, 3.14159265, 1e300, -2.5, std.math.nan(f64), -std.math.inf(f64) }) |f| {
        try LlamaRepr.appendFloatJson(&out, allocator, f);
        try out.append(allocator, ' ');
    }
    try std.testing.expectEqualStrings("0.1 100000.0 1e+16 0.0001 1e-05 3.14159265 1e+300 -2.5 NaN -Infinity ", out.items);
}

test "a float's repr is Python's: shortest digits, fixed for 1e-4 <= |f| < 1e16" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();
    const Pair = struct { f: f64, s: []const u8 };
    for ([_]Pair{
        .{ .f = 0.0, .s = "0.0" },                               .{ .f = -0.0, .s = "-0.0" },
        .{ .f = 1.0, .s = "1.0" },                               .{ .f = 0.30000000000000004, .s = "0.30000000000000004" },
        .{ .f = 1e-4, .s = "0.0001" },                           .{ .f = 9.9999e-5, .s = "9.9999e-05" },
        .{ .f = 1e15, .s = "1000000000000000.0" },               .{ .f = 1e16, .s = "1e+16" },
        .{ .f = 9999999999999998.0, .s = "9999999999999998.0" }, .{ .f = 123456789012345678.0, .s = "1.2345678901234568e+17" },
        .{ .f = 5e-324, .s = "5e-324" },                         .{ .f = 1.7976931348623157e308, .s = "1.7976931348623157e+308" },
        .{ .f = 1e23, .s = "1e+23" },                            .{ .f = -1.5, .s = "-1.5" },
        .{ .f = std.math.inf(f64), .s = "inf" },                 .{ .f = std.math.nan(f64), .s = "nan" },
    }) |p| {
        try std.testing.expectEqualStrings(p.s, try LlamaRepr.floatRepr(allocator, p.f));
    }
}

test "an undefined has llama.cpp's builtins and no others" {
    const missing: value_mod.Value = .{ .undefined = .{ .name = "x", .behavior = .lenient } };
    for ([_][]const u8{ "default", "upper", "title", "truncate", "unique", "wordcount", "sum" }) |name| {
        try std.testing.expect(LlamaRepr.hasBuiltin(missing, name));
    }
    try std.testing.expect(!LlamaRepr.hasBuiltin(missing, "tojson"));
    try std.testing.expect(!LlamaRepr.hasBuiltin(missing, "abs"));
}

test "a mapping has llama.cpp's default" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();
    const d = try allocator.create(value_mod.Dict);
    d.* = value_mod.Dict.init(allocator);
    const mapping: value_mod.Value = .{ .dict = d };
    for ([_][]const u8{ "default", "get", "items", "tojson" }) |name| {
        try std.testing.expect(LlamaRepr.hasBuiltin(mapping, name));
    }
    try std.testing.expect(!LlamaRepr.hasBuiltin(mapping, "upper"));
}

test "a float writes as std::to_string does, trailing zeros trimmed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();
    var out: std.ArrayList(u8) = .empty;
    for ([_]f64{ 2.0, 2.5, 0.1, 1e20, -0.25, 1234567.0, 1e23, 0.0078125, 0.0234375, -1e-300, 0.0000005 }) |f| {
        try LlamaRepr.appendFloat(&out, allocator, f);
        try out.append(allocator, ' ');
    }
    // %f rounds the exact value, a tie to even: 1e23 is 99999999999999991611392, 1/128 is 0.0078125
    try std.testing.expectEqualStrings("2.0 2.5 0.1 100000000000000000000.0 -0.25 1234567.0 99999999999999991611392.0 0.007812 0.023438 -0.0 0.0 ", out.items);
}
