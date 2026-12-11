//! Input provenance: which bytes of a string came from the caller's data.
//!
//! A chat template interleaves its own text with message content, and the
//! two must not be tokenized alike: a control token the template wrote is
//! meant, and one inside a message is an injection. llama.cpp's engine
//! (`common/jinja/string.h`) answers this by carrying, on every string, a list
//! of parts each with a `mark`, propagated through the operations that keep
//! the input's bytes. Since v1.1.1 the mark is a bit field whose `MARK_INPUT`
//! bit is set on all input, other bits left to the caller; llama.cpp's chat
//! code sets only that bit, so a part here is input or not. This module is
//! that scheme for zigjinja, and it follows llama.cpp's propagation rules so
//! the two engines mark the same bytes.
//!
//! # How a mark travels
//!
//! - **On values**, by address. `Value.string` stays a plain slice; a marked
//!   string's bytes live in memory this module owns and never reuses during a
//!   render, and the parts are looked up by the slice's address and length.
//!   `Value.deepCopy` hands back the same slice rather than a copy, and
//!   `Value.deinit` leaves it alone, so a mark survives every read of a
//!   variable. An operation that builds a new string from marked ones calls
//!   `mark` with the result's parts; anything that does not is unmarked,
//!   which is llama.cpp's default too.
//! - **In rendered text**, in band. Output is assembled by concatenation, so
//!   an input run is written between `open` and `close` sentinel bytes when a
//!   value is output, and decoded back into parts where rendered text becomes
//!   a value again (a macro's result, a `set` block) and at the end.
//!
//! Opt-in: nothing here runs unless a caller installs a `Provenance` as
//! `active` for the duration of a render.

const std = @import("std");
const value_mod = @import("value.zig");

/// One run of a string, either all input or all template text.
pub const Part = struct {
    /// Length of the run in bytes; may be zero.
    len: usize,
    /// Whether the run came from the caller's data rather than the template.
    input: bool,
    /// An input run the caller bound as a token it vouches for -- a model's
    /// BOS or EOS spelling -- rather than as data. It propagates exactly as
    /// input does; the caller decides what it is worth at the end.
    token: bool = false,
};

/// Opens an input run in rendered text.
pub const open: u8 = 0x1e;
/// Opens a token run (an input run with `Part.token`) in rendered text.
pub const open_token: u8 = 0x1d;
/// Closes either run in rendered text.
pub const close: u8 = 0x1f;
/// Stands for an empty template run in rendered text. llama.cpp keeps an
/// empty string as a part of its own wherever it is not next to another of
/// its kind -- a `bos_token` of "" before message text, say -- so one has to
/// survive output to be told apart from no part at all.
pub const empty_template: u8 = 0x1c;
/// Every sentinel byte; input bound to a template must not contain them.
pub const sentinels = [_]u8{ open_token, open, close, empty_template };

/// The render's provenance record, or null when nobody asked for one.
///
/// Thread-local because the values that carry marks cross APIs that take only
/// an allocator; a render runs on one thread.
pub threadlocal var active: ?*Provenance = null;

/// The marks for one render.
pub const Provenance = struct {
    const Self = @This();

    const Entry = struct {
        len: usize,
        parts: []const Part,
    };

    /// Holds every marked string. Never freed piecemeal, so an address it
    /// handed out is never reused for another string while the record lives.
    arena: std.heap.ArenaAllocator,
    /// Each stored string's parts, keyed by the address of its first byte.
    entries: std.AutoHashMapUnmanaged(usize, Entry) = .empty,

    /// Creates an empty record.
    ///
    /// - `backing`: Allocator for the record's own memory.
    /// - Returns: An empty record; release with `deinit`.
    pub fn init(backing: std.mem.Allocator) Self {
        return .{ .arena = std.heap.ArenaAllocator.init(backing) };
    }

    /// Frees every marked string. Values still holding one are invalid after.
    pub fn deinit(self: *Self) void {
        self.arena.deinit();
    }

    /// Stores `bytes` with the given parts.
    ///
    /// - `bytes`: The string's content; copied.
    /// - `parts`: Runs covering `bytes` exactly, in order; copied. Empty runs are
    ///   kept: llama.cpp keeps them, and "every part is input" sees them.
    /// - Returns: The stored copy, owned by this record. A `Value` may hold it;
    ///   `Value.deinit` will not free it. Fails only on allocation.
    pub fn mark(self: *Self, bytes: []const u8, parts: []const Part) ![]const u8 {
        const allocator = self.arena.allocator();
        // A zero-length allocation has no unique address; one spare byte gives it one.
        const storage = try allocator.alloc(u8, bytes.len + 1);
        @memcpy(storage[0..bytes.len], bytes);
        const copy = storage[0..bytes.len];
        try self.entries.put(allocator, @intFromPtr(copy.ptr), .{
            .len = bytes.len,
            .parts = try allocator.dupe(Part, parts),
        });
        return copy;
    }

    /// Stores `bytes` as one input run. See `mark`.
    ///
    /// - `bytes`: The string's content; copied.
    /// - Returns: The stored copy, owned by this record; fails only on allocation.
    pub fn markInput(self: *Self, bytes: []const u8) ![]const u8 {
        return self.mark(bytes, &.{.{ .len = bytes.len, .input = true }});
    }

    /// Stores `bytes` as one token run. See `Part.token`.
    ///
    /// - `bytes`: The token's spelling; copied.
    /// - Returns: The stored copy, owned by this record; fails only on allocation.
    pub fn markToken(self: *Self, bytes: []const u8) ![]const u8 {
        return self.mark(bytes, &.{.{ .len = bytes.len, .input = true, .token = true }});
    }

    /// Reports the parts of a stored string.
    ///
    /// Matched by address and length, so a copy of a stored string, or a
    /// sub-slice of one, is not found.
    ///
    /// - `bytes`: The string to look up.
    /// - Returns: The parts, borrowed from the record, or null for a string this
    ///   record did not store, which is all template text.
    pub fn partsOf(self: *const Self, bytes: []const u8) ?[]const Part {
        const entry = self.entries.get(@intFromPtr(bytes.ptr)) orelse return null;
        if (entry.len != bytes.len) return null;
        return entry.parts;
    }

    /// Reports whether `bytes` is a string this record stored, and so not the
    /// caller's to free.
    ///
    /// - `bytes`: The string to look up.
    /// - Returns: True when `partsOf` finds it.
    pub fn owns(self: *const Self, bytes: []const u8) bool {
        return self.partsOf(bytes) != null;
    }

    /// Reports whether every part of `bytes` is input -- llama.cpp's
    /// `common_mark() != 0` (string.cpp:116 @1579b0254), which decides
    /// whether a derived string is marked. A string of no parts has no
    /// common mark since v1.1.1, so is not input (v1.1.0's
    /// `all_parts_are_input` held it was).
    ///
    /// - `bytes`: The string to look up.
    /// - Returns: True when it has parts and every one is input; false for an
    ///   unmarked string.
    pub fn allInput(self: *const Self, bytes: []const u8) bool {
        const parts = self.partsOf(bytes) orelse return false;
        if (parts.len == 0) return false;
        for (parts) |part| if (!part.input) return false;
        return true;
    }

    /// Reports whether any byte of `bytes` is input.
    ///
    /// - `bytes`: The string to look up.
    /// - Returns: True when a non-empty input run exists; false for an unmarked
    ///   string.
    pub fn anyInput(self: *const Self, bytes: []const u8) bool {
        const parts = self.partsOf(bytes) orelse return false;
        for (parts) |part| if (part.input and part.len > 0) return true;
        return false;
    }

    /// Reports the parts of `bytes`, or one template run for an unmarked string.
    ///
    /// - `bytes`: The string to look up.
    /// - `one`: Caller scratch the single template run is written into.
    /// - Returns: The parts, borrowed from the record or from `one`.
    pub fn partsOrTemplate(self: *const Self, bytes: []const u8, one: *[1]Part) []const Part {
        if (self.partsOf(bytes)) |parts| return parts;
        one.* = .{.{ .len = bytes.len, .input = false }};
        return one;
    }

    /// Marks `derived` input when every part of `source` is input (`allInput`),
    /// and otherwise leaves it as it is: llama.cpp's `mark_input_based_on`
    /// (string.cpp:145 @1579b0254), which adds the bits common to all of
    /// `source`'s parts, here the one input bit.
    ///
    /// - `derived`: The string built from `source`.
    /// - `source`: The string it was built from.
    /// - Returns: The string to use in place of `derived`: a stored copy owned by
    ///   the record when marked, `derived` itself otherwise. Fails only on allocation.
    pub fn basedOn(self: *Self, derived: []const u8, source: []const u8) ![]const u8 {
        if (!self.allInput(source)) return derived;
        return self.markInput(derived);
    }

    /// Concatenates strings, keeping each one's parts as they are --
    /// llama.cpp's `string::append`.
    ///
    /// - `pieces`: The strings to join, in order.
    /// - Returns: The joined string, stored here when any piece was marked; null
    ///   when none was, so the caller builds a plain string as before. Fails only
    ///   on allocation.
    pub fn concat(self: *Self, pieces: []const []const u8) !?[]const u8 {
        var marked = false;
        for (pieces) |piece| {
            if (self.partsOf(piece) != null) marked = true;
        }
        if (!marked) return null;

        const allocator = self.arena.allocator();
        var bytes: std.ArrayList(u8) = .empty;
        var parts: std.ArrayList(Part) = .empty;
        for (pieces) |piece| {
            try bytes.appendSlice(allocator, piece);
            var one: [1]Part = undefined;
            try parts.appendSlice(allocator, self.partsOrTemplate(piece, &one));
        }
        return try self.mark(bytes.items, parts.items);
    }

    /// Writes `bytes` to rendered output with its input runs between the
    /// sentinels.
    ///
    /// An empty run of either kind goes out too, as llama.cpp keeps an empty
    /// part: an input one between the sentinels, a template one -- and an
    /// unmarked empty string -- as `empty_template`.
    ///
    /// - `out`: Rendered output to append to.
    /// - `allocator`: Allocator `out` grows with.
    /// - `bytes`: The string being output.
    /// - Returns: Nothing; fails only on allocation.
    pub fn encode(self: *const Self, out: *std.ArrayList(u8), allocator: std.mem.Allocator, bytes: []const u8) !void {
        const parts = self.partsOf(bytes) orelse {
            if (bytes.len == 0) return out.append(allocator, empty_template);
            return out.appendSlice(allocator, bytes);
        };
        var at: usize = 0;
        for (parts) |part| {
            const run = bytes[at..][0..part.len];
            at += part.len;
            if (run.len == 0 and !part.input) {
                try out.append(allocator, empty_template);
                continue;
            }
            if (part.input) try out.append(allocator, if (part.token) open_token else open);
            try out.appendSlice(allocator, run);
            if (part.input) try out.append(allocator, close);
        }
    }

    /// Turns rendered text back into a string value's content.
    ///
    /// Empty text with no sentinel is a string of no parts -- llama.cpp's
    /// gathering of nothing -- so that it outputs no part either.
    ///
    /// - `text`: Rendered output, with sentinels.
    /// - Returns: The text without sentinels, stored here with its parts when it
    ///   held any sentinel (or was empty); otherwise `text` itself, which then
    ///   needs none. `error.Unbalanced` when the sentinels do not pair up.
    pub fn decode(self: *Self, text: []const u8) ![]const u8 {
        if (text.len == 0) return self.mark("", &.{});
        if (std.mem.findAny(u8, text, &sentinels) == null) return text;
        const allocator = self.arena.allocator();
        var bytes: std.ArrayList(u8) = .empty;
        var parts: std.ArrayList(Part) = .empty;
        var current: Part = .{ .len = 0, .input = false };
        var run_start: usize = 0;
        for (text) |ch| {
            if (ch == empty_template) {
                if (current.input) return error.Unbalanced;
                current.len = bytes.items.len - run_start;
                try Self.appendRun(allocator, &parts, current);
                try Self.appendEmptyTemplate(allocator, &parts);
                run_start = bytes.items.len;
                current = .{ .len = 0, .input = false };
                continue;
            }
            const opening = ch == open or ch == open_token;
            if (opening or ch == close) {
                if (opening == current.input) return error.Unbalanced;
                current.len = bytes.items.len - run_start;
                try Self.appendRun(allocator, &parts, current);
                run_start = bytes.items.len;
                current = .{ .len = 0, .input = opening, .token = ch == open_token };
                continue;
            }
            try bytes.append(allocator, ch);
        }
        if (current.input) return error.Unbalanced;
        current.len = bytes.items.len - run_start;
        try Self.appendRun(allocator, &parts, current);
        return try self.mark(bytes.items, parts.items);
    }

    /// Marks every string inside `val` as input, in place: list items and
    /// dict values, not dict keys -- what llama.cpp's
    /// `global_from_json(..., mark_input = true)` does to bound data.
    ///
    /// Each string is replaced by a record-owned copy, and the slice it replaces
    /// is not freed: an owned original must be freed through another reference
    /// or it leaks.
    ///
    /// - `val`: The value to mark, rewritten in place.
    /// - Returns: Nothing; fails only on allocation.
    pub fn markValue(self: *Self, val: *value_mod.Value) !void {
        switch (val.*) {
            .string => |s| val.* = .{ .string = try self.markInput(s) },
            .list => |list| for (list.items.items) |*item| try self.markValue(item),
            .dict => |dict| {
                var it = dict.map.iterator();
                while (it.next()) |entry| try self.markValue(entry.value_ptr);
            },
            else => {},
        }
    }

    /// Reports the parts of `bytes` in this thread's `active` record.
    ///
    /// - `bytes`: The string to look up.
    /// - Returns: The parts, borrowed from the record; null when no record is
    ///   active or it did not store `bytes`.
    pub fn activePartsOf(bytes: []const u8) ?[]const Part {
        const record = active orelse return null;
        return record.partsOf(bytes);
    }

    /// Reports whether this thread's `active` record stored `bytes`, so that it
    /// is not the caller's to free or copy.
    ///
    /// - `bytes`: The string to look up.
    /// - Returns: True when a record is active and owns `bytes`.
    pub fn activeOwns(bytes: []const u8) bool {
        const record = active orelse return false;
        return record.owns(bytes);
    }

    /// Appends a run, merging it into the previous one when it is the same
    /// kind -- llama.cpp's `gather_string_parts`, which is what rendered
    /// output goes through, and which merges an empty part into a
    /// neighbour of its kind but keeps one between two of the other kind. A
    /// token run is kept apart from the input around it, so the caller can
    /// still find it.
    ///
    /// An empty template run is dropped here: in rendered text it is only
    /// the gap before an opening sentinel or after a closing one. One a
    /// value held goes out as `empty_template`, which
    /// `appendEmptyTemplate` keeps. An empty input run is kept.
    fn appendEmptyTemplate(allocator: std.mem.Allocator, parts: *std.ArrayList(Part)) !void {
        if (parts.items.len > 0 and !parts.items[parts.items.len - 1].input) return;
        try parts.append(allocator, .{ .len = 0, .input = false });
    }

    fn appendRun(allocator: std.mem.Allocator, parts: *std.ArrayList(Part), run: Part) !void {
        if (run.len == 0 and !run.input) return;
        if (parts.items.len > 0) {
            const last = &parts.items[parts.items.len - 1];
            if (last.input == run.input and !last.token and !run.token) {
                last.len += run.len;
                return;
            }
        }
        try parts.append(allocator, run);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
}

test "concat keeps each piece's parts, and an unmarked join stays unmarked" {
    var record = Provenance.init(std.testing.allocator);
    defer record.deinit();

    const input = try record.markInput("hi");
    const joined = (try record.concat(&.{ "<a>", input, "" })).?;
    try std.testing.expectEqualStrings("<a>hi", joined);
    const parts = record.partsOf(joined).?;
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expect(!parts[0].input and parts[1].input and !parts[2].input);
    try std.testing.expect(!record.allInput(joined));

    try std.testing.expect(try record.concat(&.{ "a", "b" }) == null);
}

test "encode and decode round-trip, merging runs" {
    var record = Provenance.init(std.testing.allocator);
    defer record.deinit();

    const input = try record.markInput("x");
    const joined = (try record.concat(&.{ input, input, "t" })).?;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try record.encode(&out, std.testing.allocator, joined);
    try std.testing.expectEqualStrings("\x1ex\x1f\x1ex\x1ft", out.items);

    const back = try record.decode(out.items);
    try std.testing.expectEqualStrings("xxt", back);
    const parts = record.partsOf(back).?;
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqual(Part{ .len = 2, .input = true }, parts[0]);

    try std.testing.expectError(error.Unbalanced, record.decode("\x1ea"));
}

test "an empty input run survives output, as llama.cpp's empty part does" {
    var record = Provenance.init(std.testing.allocator);
    defer record.deinit();

    const empty = try record.markInput("");
    const joined = (try record.concat(&.{ "<a>", empty, "<b>" })).?;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try record.encode(&out, std.testing.allocator, joined);
    try std.testing.expectEqualStrings("<a>\x1e\x1f<b>", out.items);

    const back = try record.decode(out.items);
    try std.testing.expectEqualStrings("<a><b>", back);
    const parts = record.partsOf(back).?;
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expectEqual(Part{ .len = 0, .input = true }, parts[1]);

    // next to input it merges away; alone it is the only part
    const merged = try record.decode("\x1e\x1f\x1ex\x1f");
    try std.testing.expectEqual(@as(usize, 1), record.partsOf(merged).?.len);
    const alone = try record.decode("\x1e\x1f");
    try std.testing.expectEqual(@as(usize, 1), record.partsOf(alone).?.len);
}

test "an empty template run survives output between input, and empty text is no part" {
    var record = Provenance.init(std.testing.allocator);
    defer record.deinit();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try record.encode(&out, std.testing.allocator, "");
    try record.encode(&out, std.testing.allocator, try record.markInput("x"));
    try std.testing.expectEqualStrings("\x1c\x1ex\x1f", out.items);
    const back = try record.decode(out.items);
    const parts = record.partsOf(back).?;
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqual(Part{ .len = 0, .input = false }, parts[0]);

    // next to template text it merges away
    const merged = try record.decode("a\x1cb");
    try std.testing.expectEqualStrings("ab", merged);
    try std.testing.expectEqual(@as(usize, 1), record.partsOf(merged).?.len);

    const nothing = try record.decode("");
    try std.testing.expectEqual(@as(usize, 0), record.partsOf(nothing).?.len);
    out.clearRetainingCapacity();
    try record.encode(&out, std.testing.allocator, nothing);
    try std.testing.expectEqualStrings("", out.items);
}
