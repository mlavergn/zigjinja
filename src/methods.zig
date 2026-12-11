//! Python-style methods on values, as chat templates call them:
//! `content.strip()`, `message.get('name')`, `ns.calls.append(call)`.
//!
//! Jinja2 resolves these to the real Python methods. Templates written for
//! Hugging Face lean on them heavily, and llama.cpp's engine
//! (`common/jinja/value.cpp`) reimplements the ones templates use; this module
//! follows that reimplementation, including which results carry an input
//! mark (provenance.zig), so that a template renders and marks the same
//! bytes under both engines. A method not listed here falls back to the
//! filter of the same name, as before.
//!
//! The string methods are also what a *marked* string's same-named filter
//! runs (`compiler.zig`, `visitFilter`), because llama.cpp resolves a filter
//! and a method to one builtin: `content|trim` is `content.strip()`.

const std = @import("std");
const value_mod = @import("value.zig");
const provenance = @import("provenance.zig");
const exceptions = @import("exceptions.zig");
const llama_repr = @import("llama_repr.zig");

/// A method call's arguments.
pub const Args = struct {
    const Self = @This();

    /// Positional arguments, receiver excluded; borrowed.
    pos: []const value_mod.Value,
    /// Keyword arguments, when the call had any; borrowed.
    kw: ?*const std.StringHashMap(value_mod.Value) = null,

    /// llama.cpp's `get_kwarg_or_pos`: the keyword if given, else the
    /// positional at `index` (counted after the receiver), else null.
    fn get(self: *const Self, name: []const u8, index: usize) ?value_mod.Value {
        if (self.kw) |kw| if (kw.get(name)) |val| return val;
        if (index < self.pos.len) return self.pos[index];
        return null;
    }
};

/// What a method call can fail with.
pub const Error = exceptions.TemplateError || std.mem.Allocator.Error || value_mod.CallError || error{Overflow};

/// Names of the string builtins a marked string's filters route to.
pub const string_builtins = std.StaticStringMap(void).initComptime(.{
    .{"upper"},      .{"lower"},   .{"strip"},  .{"lstrip"}, .{"rstrip"}, .{"title"},
    .{"capitalize"}, .{"replace"}, .{"indent"}, .{"string"}, .{"safe"},   .{"trim"},
});

/// Python's methods on strings, dicts and lists.
pub const Methods = struct {
    const Self = @This();

    /// Calls method `name` on a string.
    ///
    /// A result built from marked input is marked through the active provenance
    /// record and lives in its arena; `string` and `safe` on a marked string hand
    /// back the receiver's own slice. `Value.deinit` leaves both alone.
    ///
    /// - `allocator`: Allocator for the result.
    /// - `input`: The receiver's content; borrowed.
    /// - `name`: The method; `trim` is accepted as `strip`, as llama.cpp aliases
    ///   the filter.
    /// - `args`: The call's arguments, receiver excluded.
    /// - Returns: The result, owned by the caller, or null when `name` is not a
    ///   string method here; fails with `error.TypeError` on a wrongly typed
    ///   argument and `error.RuntimeError` on one Python would reject by value.
    pub fn callString(allocator: std.mem.Allocator, input: []const u8, name: []const u8, args: Args) Error!?value_mod.Value {
        if (std.mem.eql(u8, name, "upper")) return try perPart(allocator, input, upperPart);
        if (std.mem.eql(u8, name, "lower")) return try perPart(allocator, input, lowerPart);
        if (std.mem.eql(u8, name, "title")) return try perPart(allocator, input, titlePart);
        if (std.mem.eql(u8, name, "capitalize")) return try perPart(allocator, input, capitalizePart);
        if (std.mem.eql(u8, name, "strip") or std.mem.eql(u8, name, "trim")) return try strip(allocator, input, true, true, args);
        if (std.mem.eql(u8, name, "lstrip")) return try strip(allocator, input, true, false, args);
        if (std.mem.eql(u8, name, "rstrip")) return try strip(allocator, input, false, true, args);
        if (std.mem.eql(u8, name, "startswith") or std.mem.eql(u8, name, "endswith")) {
            const affix = try stringArg(args.get("", 0) orelse return exceptions.TemplateError.TypeError);
            // Python's optional `start` and `end` bound the text searched.
            const len: i64 = @intCast(input.len);
            const start = try sliceBound(args.get("", 1), 0, len);
            const end = @min(try sliceBound(args.get("", 2), len, len), len);
            if (start > len) return .{ .boolean = false };
            const text = if (start <= end) input[@intCast(start)..@intCast(end)] else "";
            const hit = if (name[0] == 's') std.mem.startsWith(u8, text, affix) else std.mem.endsWith(u8, text, affix);
            return .{ .boolean = hit };
        }
        if (std.mem.eql(u8, name, "split")) return try split(allocator, input, args, false);
        if (std.mem.eql(u8, name, "rsplit")) return try split(allocator, input, args, true);
        if (std.mem.eql(u8, name, "replace")) return try replace(allocator, input, args);
        if (std.mem.eql(u8, name, "format")) return try format(allocator, input, args);
        if (std.mem.eql(u8, name, "indent")) return try indent(allocator, input, args);
        // No-ops that keep the receiver's marks.
        if (std.mem.eql(u8, name, "string") or std.mem.eql(u8, name, "safe")) return try same(allocator, input);
        return null;
    }

    /// Calls method `name` on a dict: `get`, `keys`, `values`, `items`.
    ///
    /// `get` returns none, not undefined, for a missing key without a default,
    /// and takes its default positionally only.
    ///
    /// - `allocator`: Allocator for the result.
    /// - `dict`: The receiver; borrowed and left unchanged.
    /// - `name`: The method.
    /// - `args`: The call's arguments, receiver excluded.
    /// - Returns: The result, a deep copy owned by the caller, or null when `name`
    ///   is not a dict method here; fails with `error.TypeError` when `get` has
    ///   no string key.
    pub fn callDict(allocator: std.mem.Allocator, dict: *const value_mod.Dict, name: []const u8, args: Args) Error!?value_mod.Value {
        if (std.mem.eql(u8, name, "get")) {
            const key = try stringArg(args.get("", 0) orelse return exceptions.TemplateError.TypeError);
            if (dict.get(key)) |found| return try found.deepCopy(allocator);
            // Upstream's default is none, not undefined.
            if (args.pos.len > 1) return try args.pos[1].deepCopy(allocator);
            return .null;
        }
        if (std.mem.eql(u8, name, "keys") or std.mem.eql(u8, name, "values") or std.mem.eql(u8, name, "items")) {
            const list = try allocator.create(value_mod.List);
            list.* = value_mod.List.init(allocator);
            errdefer (value_mod.Value{ .list = list }).deinit(allocator);
            var it = dict.map.iterator();
            while (it.next()) |entry| {
                const key = try dict.keyValue(allocator, entry.key_ptr.*);
                if (name[0] == 'k') {
                    try list.append(key);
                    continue;
                }
                const val = try entry.value_ptr.deepCopy(allocator);
                if (name[0] == 'v') {
                    key.deinit(allocator);
                    try list.append(val);
                    continue;
                }
                const pair = try allocator.create(value_mod.List);
                pair.* = value_mod.List.init(allocator);
                try pair.append(key);
                try pair.append(val);
                try list.append(.{ .list = pair });
            }
            return .{ .list = list };
        }
        return null;
    }

    /// Calls a mutating method on a list, in place: `append`, `pop`.
    ///
    /// - `allocator`: Allocator for the result.
    /// - `list`: The stored list itself, not a copy, so the change is seen by
    ///   everything holding it.
    /// - `name`: The method.
    /// - `args`: The call's arguments, receiver excluded.
    /// - Returns: The result (none for `append`, the removed item for `pop`),
    ///   owned by the caller, or null when `name` is not one of these; fails with
    ///   `error.TypeError` on a wrong argument and `error.RuntimeError` when `pop`'s
    ///   index is out of range.
    pub fn callList(allocator: std.mem.Allocator, list: *value_mod.List, name: []const u8, args: Args) Error!?value_mod.Value {
        if (std.mem.eql(u8, name, "append")) {
            if (args.pos.len != 1) return exceptions.TemplateError.TypeError;
            try list.append(try args.pos[0].deepCopy(list.allocator));
            return .null;
        }
        if (std.mem.eql(u8, name, "pop")) {
            const len: i64 = @intCast(list.items.items.len);
            var index: i64 = -1;
            if (args.pos.len > 0) index = switch (args.pos[0]) {
                .integer => |i| i,
                else => return exceptions.TemplateError.TypeError,
            };
            if (index < 0) index += len;
            if (index < 0 or index >= len) return exceptions.TemplateError.RuntimeError;
            const popped = list.items.orderedRemove(@intCast(index));
            defer popped.deinit(list.allocator);
            return try popped.deepCopy(allocator);
        }
        return null;
    }

    /// A Python slice bound: none means `default`, negatives count from the end,
    /// and the result is clamped to `[0, len]` -- except past the end, which
    /// `startswith` needs to see.
    fn sliceBound(val: ?value_mod.Value, default: i64, len: i64) Error!i64 {
        const v = val orelse return default;
        return switch (v) {
            .null, .undefined => default,
            .integer => |i| if (i < 0) @max(i + len, 0) else i,
            else => exceptions.TemplateError.TypeError,
        };
    }

    fn stringArg(val: value_mod.Value) Error![]const u8 {
        return switch (val) {
            .string => |s| s,
            else => exceptions.TemplateError.TypeError,
        };
    }

    /// A result string with the given parts, or a plain copy when there is no
    /// provenance record or nothing in it is marked.
    fn result(allocator: std.mem.Allocator, bytes: []const u8, parts: []const provenance.Part) Error!value_mod.Value {
        if (provenance.active) |record| {
            for (parts) |part| if (part.input) return .{ .string = try record.mark(bytes, parts) };
        }
        return .{ .string = try allocator.dupe(u8, bytes) };
    }

    /// A result string marked input when every part of `source` was --
    /// llama.cpp's `mark_input_based_on`.
    fn resultBasedOn(allocator: std.mem.Allocator, bytes: []const u8, source: []const u8) Error!value_mod.Value {
        if (provenance.active) |record| {
            if (record.allInput(source)) return .{ .string = try record.markInput(bytes) };
        }
        return .{ .string = try allocator.dupe(u8, bytes) };
    }

    fn same(allocator: std.mem.Allocator, input: []const u8) Error!value_mod.Value {
        if (provenance.Provenance.activeOwns(input)) return .{ .string = input };
        return .{ .string = try allocator.dupe(u8, input) };
    }

    /// Parts of `input`: its marks, or one template run.
    fn partsOf(input: []const u8, one: *[1]provenance.Part) []const provenance.Part {
        if (provenance.Provenance.activePartsOf(input)) |parts| return parts;
        one.* = .{.{ .len = input.len, .input = false }};
        return one;
    }

    /// Applies a length-preserving transform to each part separately, as
    /// llama.cpp's `apply_transform` does: `capitalize` capitalizes every
    /// part, not just the string's first.
    fn perPart(allocator: std.mem.Allocator, input: []const u8, comptime f: fn ([]u8) void) Error!value_mod.Value {
        var one: [1]provenance.Part = undefined;
        const parts = partsOf(input, &one);
        const bytes = try allocator.dupe(u8, input);
        defer allocator.free(bytes);
        var at: usize = 0;
        for (parts) |part| {
            f(bytes[at..][0..part.len]);
            at += part.len;
        }
        return result(allocator, bytes, parts);
    }

    fn upperPart(s: []u8) void {
        for (s) |*c| c.* = std.ascii.toUpper(c.*);
    }

    fn lowerPart(s: []u8) void {
        for (s) |*c| c.* = std.ascii.toLower(c.*);
    }

    fn capitalizePart(s: []u8) void {
        if (s.len == 0) return;
        s[0] = std.ascii.toUpper(s[0]);
        for (s[1..]) |*c| c.* = std.ascii.toLower(c.*);
    }

    fn titlePart(s: []u8) void {
        var next_upper = true;
        for (s) |*c| {
            if (isSpace(c.*)) {
                next_upper = true;
            } else if (next_upper) {
                c.* = std.ascii.toUpper(c.*);
                next_upper = false;
            } else {
                c.* = std.ascii.toLower(c.*);
            }
        }
    }

    /// C's `isspace` in the "C" locale.
    fn isSpace(c: u8) bool {
        return switch (c) {
            ' ', '\t', '\n', 0x0b, 0x0c, '\r' => true,
            else => false,
        };
    }

    /// Python's `str.isspace()` of one code point, as llama.cpp tests it
    /// (`is_unicode_whitespace`, string.cpp:210 @1579b0254).
    ///
    /// - `cp`: The code point.
    /// - Returns: True for whitespace.
    fn isUnicodeSpace(cp: u21) bool {
        return (cp >= 0x0009 and cp <= 0x000D) or
            (cp >= 0x001C and cp <= 0x0020) or
            cp == 0x0085 or
            cp == 0x00A0 or
            cp == 0x1680 or
            (cp >= 0x2000 and cp <= 0x200A) or
            cp == 0x2028 or
            cp == 0x2029 or
            cp == 0x202F or
            cp == 0x205F or
            cp == 0x3000;
    }

    /// The code points of `chars`, a malformed byte skipped so it never
    /// matches a raw byte of the input (`decode_utf8_cpts`, string.cpp:224
    /// @1579b0254).
    ///
    /// - `allocator`: Allocator the list is drawn from.
    /// - `chars`: The bytes to decode.
    /// - Returns: The code points, owned by the caller.
    fn decodeCodepoints(allocator: std.mem.Allocator, chars: []const u8) Error!std.ArrayList(u21) {
        var cps: std.ArrayList(u21) = .empty;
        errdefer cps.deinit(allocator);
        var pos: usize = 0;
        while (pos < chars.len) {
            if (llama_repr.LlamaRepr.parseUtf8(chars, pos)) |cp| {
                try cps.append(allocator, cp.cp);
                pos += cp.len;
            } else pos += 1;
        }
        return cps;
    }

    /// llama.cpp's `string::strip` (string.cpp:240 @1579b0254): over the whole
    /// string, code point by code point, Python's whitespace or the code
    /// points of `chars`; on the left it stops at the first malformed byte,
    /// on the right a malformed byte is kept. Every part keeps the bytes of
    /// it that remain, and a part left with none -- an empty one anywhere
    /// included -- is dropped, so a string stripped to nothing has no parts.
    ///
    /// The arguments are checked as `string_strip_impl` checks them
    /// (value.cpp:742 @1579b0254): `chars` is none or a string.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `input`: The string to strip; borrowed.
    /// - `left`: Whether to strip the start.
    /// - `right`: Whether to strip the end.
    /// - `args`: The call's arguments: `chars`, positional or keyword.
    /// - Returns: The stripped string, owned by the caller, its parts kept.
    fn strip(allocator: std.mem.Allocator, input: []const u8, left: bool, right: bool, args: Args) Error!value_mod.Value {
        const chars: ?[]const u8 = if (args.get("chars", 0)) |val| switch (val) {
            .undefined, .null => null,
            else => try stringArg(val),
        } else null;

        var one: [1]provenance.Part = undefined;
        const parts = partsOf(input, &one);
        // a string of no parts strips to itself
        if (parts.len == 0) return try same(allocator, input);

        var char_cps: std.ArrayList(u21) = .empty;
        defer char_cps.deinit(allocator);
        if (chars) |c| char_cps = try decodeCodepoints(allocator, c);
        const set: ?[]const u21 = if (chars != null) char_cps.items else null;
        const matches = struct {
            fn f(cps: ?[]const u21, cp: u21) bool {
                const list = cps orelse return isUnicodeSpace(cp);
                return std.mem.findScalar(u21, list, cp) != null;
            }
        }.f;

        var start: usize = 0;
        var end: usize = input.len;
        if (left) {
            while (start < end) {
                const cp = llama_repr.LlamaRepr.parseUtf8(input, start) orelse break;
                if (!matches(set, cp.cp)) break;
                start += cp.len;
            }
        }
        if (right) {
            var new_end = start;
            var pos = start;
            while (pos < end) {
                if (llama_repr.LlamaRepr.parseUtf8(input, pos)) |cp| {
                    pos += cp.len;
                    if (!matches(set, cp.cp)) new_end = pos;
                } else {
                    pos += 1;
                    new_end = pos;
                }
            }
            end = new_end;
        }

        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        var out_parts: std.ArrayList(provenance.Part) = .empty;
        defer out_parts.deinit(allocator);
        var offset: usize = 0;
        for (parts) |part| {
            const part_start = offset;
            const part_end = offset + part.len;
            offset = part_end;
            const keep_start = @max(part_start, start);
            const keep_end = @min(part_end, end);
            if (keep_start < keep_end) {
                try bytes.appendSlice(allocator, input[keep_start..keep_end]);
                var kept = part;
                kept.len = keep_end - keep_start;
                try out_parts.append(allocator, kept);
            }
        }

        // no part left: a string of no parts, which outputs nothing and marks
        // nothing built from it
        if (out_parts.items.len == 0) {
            if (provenance.active) |record| return .{ .string = try record.mark("", &.{}) };
        }
        return result(allocator, bytes.items, out_parts.items);
    }

    /// `split` and `rsplit`. Only the piece left over after the last split is
    /// marked, and only when the whole input was input, as in llama.cpp.
    ///
    /// With no separator this splits on runs of whitespace and drops empty
    /// pieces, as Python does. llama.cpp splits on a single space there (a FIXME
    /// in its source); no template it ships calls `split()` without one.
    fn split(allocator: std.mem.Allocator, input: []const u8, args: Args, reverse: bool) Error!value_mod.Value {
        const sep: ?[]const u8 = if (args.get("sep", 0)) |val| switch (val) {
            .null, .undefined => null,
            else => try stringArg(val),
        } else null;
        const delim = sep orelse return splitWhitespace(allocator, input, args, reverse);
        if (delim.len == 0) return exceptions.TemplateError.RuntimeError;
        var maxsplit: i64 = -1;
        if (args.get("maxsplit", 1)) |val| maxsplit = switch (val) {
            .integer => |i| i,
            else => return exceptions.TemplateError.TypeError,
        };

        const list = try allocator.create(value_mod.List);
        list.* = value_mod.List.init(allocator);
        errdefer (value_mod.Value{ .list = list }).deinit(allocator);

        var rest = input;
        while (maxsplit != 0) : (maxsplit -= 1) {
            if (reverse) {
                const pos = std.mem.findLast(u8, rest, delim) orelse break;
                try list.append(.{ .string = try allocator.dupe(u8, rest[pos + delim.len ..]) });
                rest = rest[0..pos];
            } else {
                const pos = std.mem.find(u8, rest, delim) orelse break;
                try list.append(.{ .string = try allocator.dupe(u8, rest[0..pos]) });
                rest = rest[pos + delim.len ..];
            }
        }
        try list.append(try resultBasedOn(allocator, rest, input));
        if (reverse) std.mem.reverse(value_mod.Value, list.items.items);
        return .{ .list = list };
    }

    /// Python's `str.split()` and `str.rsplit()` with no separator.
    fn splitWhitespace(allocator: std.mem.Allocator, input: []const u8, args: Args, reverse: bool) Error!value_mod.Value {
        var maxsplit: i64 = -1;
        if (args.get("maxsplit", 1)) |val| maxsplit = switch (val) {
            .integer => |i| i,
            else => return exceptions.TemplateError.TypeError,
        };

        const list = try allocator.create(value_mod.List);
        list.* = value_mod.List.init(allocator);
        errdefer (value_mod.Value{ .list = list }).deinit(allocator);

        var rest = if (reverse) std.mem.trimEnd(u8, input, " \t\n\r\x0b\x0c") else std.mem.trimStart(u8, input, " \t\n\r\x0b\x0c");
        while (rest.len > 0 and maxsplit != 0) : (maxsplit -= 1) {
            if (reverse) {
                var start = rest.len;
                while (start > 0 and !isSpace(rest[start - 1])) start -= 1;
                if (start == 0) break;
                try list.append(.{ .string = try allocator.dupe(u8, rest[start..]) });
                rest = std.mem.trimEnd(u8, rest[0..start], " \t\n\r\x0b\x0c");
            } else {
                var end: usize = 0;
                while (end < rest.len and !isSpace(rest[end])) end += 1;
                if (end == rest.len) break;
                try list.append(.{ .string = try allocator.dupe(u8, rest[0..end]) });
                rest = std.mem.trimStart(u8, rest[end..], " \t\n\r\x0b\x0c");
            }
        }
        if (rest.len > 0) try list.append(try resultBasedOn(allocator, rest, input));
        if (reverse) std.mem.reverse(value_mod.Value, list.items.items);
        return .{ .list = list };
    }

    fn replace(allocator: std.mem.Allocator, input: []const u8, args: Args) Error!value_mod.Value {
        if (args.pos.len < 2) return exceptions.TemplateError.TypeError;
        const old = try stringArg(args.pos[0]);
        const new = try stringArg(args.pos[1]);
        var count: i64 = -1;
        if (args.pos.len > 2) switch (args.pos[2]) {
            // llama.cpp implements no positive count.
            .integer => |n| {
                if (n > 0) return exceptions.TemplateError.RuntimeError;
                count = n;
            },
            else => return exceptions.TemplateError.TypeError,
        };

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        // a count of 0 replaces nothing (v1.1.1, value.cpp:881 @1579b0254)
        if (count == 0 or std.mem.eql(u8, old, new)) {
            try out.appendSlice(allocator, input);
        } else if (old.len == 0) {
            try out.appendSlice(allocator, new);
            for (input) |c| {
                try out.append(allocator, c);
                try out.appendSlice(allocator, new);
            }
        } else {
            var rest = input;
            while (std.mem.find(u8, rest, old)) |pos| {
                try out.appendSlice(allocator, rest[0..pos]);
                try out.appendSlice(allocator, new);
                rest = rest[pos + old.len ..];
            }
            try out.appendSlice(allocator, rest);
        }
        return resultBasedOn(allocator, out.items, input);
    }

    /// `'{} and {}'.format(a, b)`: positional `{}` only. The literal text is
    /// marked when the format string was all input; each argument keeps its
    /// own parts.
    fn format(allocator: std.mem.Allocator, fmt: []const u8, args: Args) Error!value_mod.Value {
        const fmt_input = if (provenance.active) |record| record.allInput(fmt) else false;
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        var parts: std.ArrayList(provenance.Part) = .empty;
        defer parts.deinit(allocator);
        var owned: std.ArrayList([]const u8) = .empty;
        defer {
            for (owned.items) |s| allocator.free(s);
            owned.deinit(allocator);
        }

        var literal_start: usize = 0;
        var next_arg: usize = 0;
        var i: usize = 0;
        while (i < fmt.len) : (i += 1) {
            if (fmt[i] != '{') continue;
            if (i + 1 >= fmt.len or fmt[i + 1] != '}') return exceptions.TemplateError.RuntimeError;
            try appendPiece(allocator, &bytes, &parts, fmt[literal_start..i], .{ .len = i - literal_start, .input = fmt_input });
            if (next_arg >= args.pos.len) return exceptions.TemplateError.RuntimeError;
            const arg = args.pos[next_arg];
            next_arg += 1;
            const text = switch (arg) {
                .string => |s| s,
                else => blk: {
                    const s = try arg.toString(allocator);
                    try owned.append(allocator, s);
                    break :blk s;
                },
            };
            var one: [1]provenance.Part = undefined;
            const arg_parts = if (arg == .string) partsOf(text, &one) else blk: {
                one = .{.{ .len = text.len, .input = false }};
                break :blk &one;
            };
            try bytes.appendSlice(allocator, text);
            try parts.appendSlice(allocator, arg_parts);
            i += 1;
            literal_start = i + 1;
        }
        try appendPiece(allocator, &bytes, &parts, fmt[literal_start..], .{ .len = fmt.len - literal_start, .input = fmt_input });
        return result(allocator, bytes.items, parts.items);
    }

    fn appendPiece(allocator: std.mem.Allocator, bytes: *std.ArrayList(u8), parts: *std.ArrayList(provenance.Part), text: []const u8, part: provenance.Part) !void {
        // llama.cpp flushes a literal only when it is non-empty.
        if (text.len == 0) return;
        try bytes.appendSlice(allocator, text);
        try parts.append(allocator, part);
    }

    /// llama.cpp's `indent(width=4, first=false, blank=false)`.
    fn indent(allocator: std.mem.Allocator, input: []const u8, args: Args) Error!value_mod.Value {
        var pad_buf: std.ArrayList(u8) = .empty;
        defer pad_buf.deinit(allocator);
        if (args.get("width", 0)) |width| switch (width) {
            .integer => |n| try pad_buf.appendNTimes(allocator, ' ', @intCast(@max(n, 0))),
            .string => |s| try pad_buf.appendSlice(allocator, s),
            else => try pad_buf.appendSlice(allocator, "    "),
        } else try pad_buf.appendSlice(allocator, "    ");
        const first = if (args.get("first", 1)) |v| try v.isTruthy() else false;
        const blank = if (args.get("blank", 2)) |v| try v.isTruthy() else false;

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        // `std::getline` over the input: no final empty line after a trailing newline.
        const body = if (std.mem.endsWith(u8, input, "\n")) input[0 .. input.len - 1] else input;
        if (input.len > 0) {
            var lines = std.mem.splitScalar(u8, body, '\n');
            var first_line = true;
            while (lines.next()) |line| {
                if (!first_line) try out.append(allocator, '\n');
                if (if (first_line) first else (line.len > 0 or blank)) try out.appendSlice(allocator, pad_buf.items);
                try out.appendSlice(allocator, line);
                first_line = false;
            }
            if (input[input.len - 1] == '\n') {
                try out.append(allocator, '\n');
                if (blank) try out.appendSlice(allocator, pad_buf.items);
            }
        }
        return resultBasedOn(allocator, out.items, input);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
}

test "strip works part by part and keeps marks" {
    var record = provenance.Provenance.init(std.testing.allocator);
    defer record.deinit();
    provenance.active = &record;
    defer provenance.active = null;

    const input = try record.markInput("  hi ");
    const joined = (try record.concat(&.{ " ", input, "\n" })).?;
    const out = (try Methods.callString(std.testing.allocator, joined, "strip", .{ .pos = &.{} })).?;
    try std.testing.expectEqualStrings("hi", out.string);
    try std.testing.expect(record.allInput(out.string));
}

test "split marks only the last piece, and only of all-input text" {
    var record = provenance.Provenance.init(std.testing.allocator);
    defer record.deinit();
    provenance.active = &record;
    defer provenance.active = null;

    const input = try record.markInput("a</think>b");
    const out = (try Methods.callString(std.testing.allocator, input, "split", .{ .pos = &.{.{ .string = "</think>" }} })).?;
    defer out.deinit(std.testing.allocator);
    const items = out.list.items.items;
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expect(!record.anyInput(items[0].string));
    try std.testing.expect(record.allInput(items[1].string));
}

test "format keeps argument marks and template literals trusted" {
    var record = provenance.Provenance.init(std.testing.allocator);
    defer record.deinit();
    provenance.active = &record;
    defer provenance.active = null;

    const arg = try record.markInput("x");
    const out = (try Methods.callString(std.testing.allocator, "<{}>", "format", .{ .pos = &.{.{ .string = arg }} })).?;
    try std.testing.expectEqualStrings("<x>", out.string);
    const parts = record.partsOf(out.string).?;
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expect(!parts[0].input and parts[1].input and !parts[2].input);
}

test "pop and append change the list in place" {
    const allocator = std.testing.allocator;
    const list = try allocator.create(value_mod.List);
    list.* = value_mod.List.init(allocator);
    const val: value_mod.Value = .{ .list = list };
    defer val.deinit(allocator);

    _ = try Methods.callList(allocator, list, "append", .{ .pos = &.{.{ .integer = 7 }} });
    _ = try Methods.callList(allocator, list, "append", .{ .pos = &.{.{ .integer = 8 }} });
    const popped = (try Methods.callList(allocator, list, "pop", .{ .pos = &.{.{ .integer = 0 }} })).?;
    try std.testing.expectEqual(@as(i64, 7), popped.integer);
    try std.testing.expectEqual(@as(usize, 1), list.items.items.len);
}
