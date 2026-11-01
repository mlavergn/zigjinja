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

/// llama.cpp's string, repr and JSON writers, its equality, and its builtin
/// tables, as stateless functions.
pub const LlamaRepr = struct {
    const Self = @This();

    /// What the writers can fail with: a value llama.cpp has no string for,
    /// or allocation.
    pub const Error = exceptions.TemplateError || std.mem.Allocator.Error;

    const string_builtins = [_][]const u8{ "default", "upper", "lower", "strip", "rstrip", "lstrip", "title", "capitalize", "length", "startswith", "endswith", "split", "rsplit", "replace", "format", "int", "float", "string", "slice", "safe", "tojson", "indent", "join" };
    const number_builtins = [_][]const u8{ "default", "abs", "int", "float", "safe", "string", "tojson" };
    const bool_builtins = [_][]const u8{ "default", "int", "float", "safe", "string", "tojson" };
    const array_builtins = [_][]const u8{ "default", "list", "first", "last", "length", "slice", "selectattr", "select", "rejectattr", "reject", "join", "string", "tojson", "map", "append", "pop", "sort", "reverse", "min", "max", "unique" };
    const object_builtins = [_][]const u8{ "default", "get", "keys", "values", "items", "tojson", "string", "length", "dictsort", "join" };
    const none_builtins = [_][]const u8{ "default", "tojson", "string", "safe", "items", "map", "reject", "rejectattr", "select", "selectattr", "unique" };
    const undefined_builtins = [_][]const u8{ "default", "capitalize", "first", "items", "join", "last", "length", "list", "lower", "map", "max", "min", "reject", "rejectattr", "replace", "reverse", "safe", "select", "selectattr", "sort", "string", "strip", "sum", "title", "truncate", "unique", "upper", "wordcount" };

    /// Write `v` as llama.cpp's `value_t::as_string()` does. A value it has
    /// no string for -- an undefined, a callable -- is an error, as its
    /// `throw_type_error` is.
    ///
    /// - `allocator`: Owns the returned string.
    /// - `v`: The value to write.
    /// - Returns: The string, owned by the caller.
    pub fn asString(allocator: std.mem.Allocator, v: value_mod.Value) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try appendString(&out, allocator, v);
        return out.toOwnedSlice(allocator);
    }

    /// Write `v` as llama.cpp's `value_to_string_repr()` does: a string
    /// quoted with `'` -- or as JSON when it holds one -- anything else as
    /// its `as_repr()`.
    ///
    /// - `allocator`: Owns the returned string.
    /// - `v`: The value to write.
    /// - Returns: The string, owned by the caller.
    pub fn repr(allocator: std.mem.Allocator, v: value_mod.Value) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try appendRepr(&out, allocator, v);
        return out.toOwnedSlice(allocator);
    }

    /// Write `v` as llama.cpp's `value_to_json(val, indent, item_sep,
    /// key_sep)` does: a mapping in insertion order.
    ///
    /// - `allocator`: Owns the returned string.
    /// - `v`: The value to write.
    /// - `indent`: Spaces per level, or negative for one line.
    /// - `item_sep`: Written between items.
    /// - `key_sep`: Written between a key and its value.
    /// - Returns: The JSON text, owned by the caller.
    pub fn json(allocator: std.mem.Allocator, v: value_mod.Value, indent: i64, item_sep: []const u8, key_sep: []const u8) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try appendJson(&out, allocator, v, 0, indent, item_sep, key_sep);
        return out.toOwnedSlice(allocator);
    }

    /// Escape every non-ASCII code point inside the strings of JSON text,
    /// keeping its layout, as llama.cpp's
    /// `json_ensure_ascii_preserving_format()` does; a malformed byte becomes
    /// `\ufffd`.
    ///
    /// - `allocator`: Owns the returned string.
    /// - `s`: The JSON text.
    /// - Returns: The escaped text, owned by the caller.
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

    /// Compare two values as llama.cpp's `==` (`value_t::equivalent`,
    /// value.h) does: strings by text, numbers by both their integer and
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

    /// Resolve a filter's name as llama.cpp's `filter_expression` does:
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

    /// Report whether llama.cpp's engine has a builtin `name` for a value of
    /// `v`'s type (each type's `get_builtins()`, value.cpp): what a filter or
    /// a method call on it can reach. Anything else is an unknown filter
    /// there, or an undefined attribute that cannot be called.
    ///
    /// - `v`: The value whose type decides the table.
    /// - `name`: The canonical filter or method name.
    /// - Returns: True when the builtin exists, or for a type llama.cpp has
    ///   no table for.
    pub fn hasBuiltin(v: value_mod.Value, name: []const u8) bool {
        const table: []const []const u8 = switch (v) {
            .string, .markup => &string_builtins,
            .integer, .float => &number_builtins,
            .boolean => &bool_builtins,
            .list => &array_builtins,
            .dict => &object_builtins,
            .null => &none_builtins,
            .undefined => &undefined_builtins,
            else => return true,
        };
        for (table) |t| if (std.mem.eql(u8, t, name)) return true;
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
        try out.print(allocator, "{d:.6}", .{f});
        trimFraction(out, start);
        if (out.items[out.items.len - 1] == '.') try out.append(allocator, '0');
    }

    /// A double as `std::ostream` writes it by default: C's `%g`, six
    /// significant digits, trailing zeros dropped, an exponent below -4 or at
    /// least 6 written `e+XX`.
    fn appendShortest(out: *std.ArrayList(u8), allocator: std.mem.Allocator, f: f64) Error!void {
        if (std.math.isNan(f)) return out.appendSlice(allocator, if (std.math.signbit(f)) "-nan" else "nan");
        if (std.math.isInf(f)) return out.appendSlice(allocator, if (f < 0) "-inf" else "inf");
        if (f == 0) return out.appendSlice(allocator, if (std.math.signbit(f)) "-0" else "0");
        // Rounded to six significant digits, the exponent decides the style.
        const start = out.items.len;
        try out.print(allocator, "{e:.5}", .{f});
        const e_at = start + std.mem.indexOfScalar(u8, out.items[start..], 'e').?;
        const exp = parseExponent(out.items[e_at + 1 ..]);
        if (exp < -4 or exp >= 6) {
            out.shrinkRetainingCapacity(e_at);
            trimFraction(out, start);
            if (out.items[out.items.len - 1] == '.') out.shrinkRetainingCapacity(out.items.len - 1);
            const abs_exp: u32 = @intCast(if (exp < 0) -exp else exp);
            try out.print(allocator, "e{c}{d:0>2}", .{ @as(u8, if (exp < 0) '-' else '+'), abs_exp });
            return;
        }
        out.shrinkRetainingCapacity(start);
        const precision: usize = @intCast(5 - exp);
        switch (precision) {
            inline 0...9 => |p| try out.print(allocator, "{d:." ++ std.fmt.comptimePrint("{d}", .{p}) ++ "}", .{f}),
            else => unreachable,
        }
        trimFraction(out, start);
        if (out.items[out.items.len - 1] == '.') out.shrinkRetainingCapacity(out.items.len - 1);
    }

    /// The exponent `{e}` formatting wrote: an optional sign, then digits.
    fn parseExponent(digits: []const u8) i32 {
        var rest = digits;
        var negative = false;
        if (rest.len > 0 and (rest[0] == '-' or rest[0] == '+')) {
            negative = rest[0] == '-';
            rest = rest[1..];
        }
        var exp: i32 = 0;
        for (rest) |c| exp = exp * 10 + (c - '0');
        return if (negative) -exp else exp;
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
                    try appendRepr(out, allocator, .{ .string = e.key_ptr.* });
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
                if (std.mem.indexOfScalar(u8, s, '\'') != null) return appendJson(out, allocator, v, 0, -1, ", ", ": ");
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
    /// a float as `std::ostream` writes a double.
    fn appendJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, v: value_mod.Value, lvl: i64, indent: i64, item_sep: []const u8, key_sep: []const u8) Error!void {
        const newline = indent >= 0;
        switch (v) {
            .null, .undefined => try out.appendSlice(allocator, "null"),
            .boolean => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
            .integer => |i| try out.print(allocator, "{d}", .{i}),
            .float => |f| try appendShortest(out, allocator, f),
            .string => |s| try appendJsonString(out, allocator, s),
            .markup => |m| try appendJsonString(out, allocator, m.content),
            .list => |l| {
                try out.append(allocator, '[');
                if (l.items.items.len != 0) {
                    if (newline) try out.append(allocator, '\n');
                    for (l.items.items, 0..) |item, i| {
                        if (indent > 0) try appendIndent(out, allocator, lvl * indent + indent);
                        try appendJson(out, allocator, item, lvl + 1, indent, item_sep, key_sep);
                        if (i < l.items.items.len - 1) try out.appendSlice(allocator, item_sep);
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
                    if (newline) try out.append(allocator, '\n');
                    var it = d.map.iterator();
                    var i: usize = 0;
                    while (it.next()) |e| : (i += 1) {
                        if (indent > 0) try appendIndent(out, allocator, lvl * indent + indent);
                        try appendJsonString(out, allocator, e.key_ptr.*);
                        try out.appendSlice(allocator, key_sep);
                        try appendJson(out, allocator, e.value_ptr.*, lvl + 1, indent, item_sep, key_sep);
                        if (i < n - 1) try out.appendSlice(allocator, item_sep);
                        if (newline) try out.append(allocator, '\n');
                    }
                    if (indent > 0) try appendIndent(out, allocator, lvl * indent);
                }
                try out.append(allocator, '}');
            },
            else => try out.appendSlice(allocator, "null"),
        }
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
    fn parseUtf8(s: []const u8, pos: usize) ?struct { cp: u21, len: usize } {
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

    /// A number as llama.cpp keeps it: an integer and its double, a double
    /// and its truncation (0 when not finite).
    fn numberPair(v: value_mod.Value) ?struct { i: i64, f: f64 } {
        return switch (v) {
            .integer => |i| .{ .i = i, .f = @floatFromInt(i) },
            .float => |f| .{ .i = if (std.math.isFinite(f) and @abs(f) < 9.2e18) @intFromFloat(f) else 0, .f = f },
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
    for ([_]f64{ 0.1, 100000, 1000000, 0.0001, 0.00001, 3.14159265, 1e300, -2.5 }) |f| {
        try LlamaRepr.appendShortest(&out, allocator, f);
        try out.append(allocator, ' ');
    }
    try std.testing.expectEqualStrings("0.1 100000 1e+06 0.0001 1e-05 3.14159 1e+300 -2.5 ", out.items);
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
    for ([_]f64{ 2.0, 2.5, 0.1, 1e20, -0.25, 1234567.0 }) |f| {
        try LlamaRepr.appendFloat(&out, allocator, f);
        try out.append(allocator, ' ');
    }
    try std.testing.expectEqualStrings("2.0 2.5 0.1 100000000000000000000.0 -0.25 1234567.0 ", out.items);
}
