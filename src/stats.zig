//! Usage statistics: which values a render touched, and how.
//!
//! llama.cpp decides what a chat template can do -- typed content, a system
//! role, tools, parallel calls, reasoning effort -- by rendering it over probe
//! conversations with `context::is_get_stats` on and then asking, of the
//! values it bound, whether the render *used* each one and which operations
//! it applied (`common/jinja/caps.cpp`, `value_t::stats_t`). This module is
//! that bookkeeping for zigjinja, recorded at the points llama.cpp's runtime
//! records it (`common/jinja/runtime.cpp`, `value.cpp`):
//!
//! - an identifier that resolves to a value marks it used;
//! - `obj.attr` marks `obj` used with the operation `attr` (llama.cpp tries
//!   the attribute as a builtin first), then `object_access`, and the result
//!   used;
//! - `obj[i]` marks `obj` used with `array_access` for an integer index and
//!   `object_access` for a string one, and the result used; a slice records
//!   `slice`;
//! - a filter marks its input used with the filter's name (`trim` is
//!   `strip`, `count` is `length`, `d` is `default`, `e` is `escape`), and
//!   `tojson`, and `string` of a list or mapping, mark it used all the way
//!   down;
//! - a method call marks its receiver used with the method's name;
//! - a test marks its subject used with `test_is_<name>`;
//! - a `for` marks its iterable used with `array_access`, and a mapping
//!   with `object_access` too.
//!
//! # Identity
//!
//! llama.cpp's values are shared pointers, so a value read through a
//! variable, a loop or an attribute is the bound value itself. zigjinja
//! copies on every read, so identity is carried instead: `Value.deepCopy`
//! calls `alias`, which maps the copy's address to its original's, and every
//! question is asked of the original. A string the provenance record owns is
//! not copied at all (see provenance.zig) and so is its own original. A
//! zero-length string has no address of its own and records nothing.
//!
//! Addresses are the keys, so no address may be reused while the record
//! lives. A render enforces that for its own values: while a record is
//! active, `CompiledTemplate` renders through the render arena's retaining
//! allocator, which never frees before the render ends. The values bound to
//! the render are the caller's: keep them, and the `Context`'s copies of
//! them, alive and unfreed until the record has been read.
//!
//! Opt-in, like provenance: nothing here runs unless a caller installs a
//! `Stats` as `active` for the duration of a render. The `Stats.active*`
//! helpers are what the engine calls; each is a no-op when nothing is active.

const std = @import("std");
const value_mod = @import("value.zig");

/// The render's statistics, or null when nobody asked for them.
///
/// Thread-local for the reason `provenance.active` is: the values cross APIs
/// that take only an allocator.
pub threadlocal var active: ?*Stats = null;

/// The statistics for one render.
pub const Stats = struct {
    const Self = @This();

    /// Holds every map below and the operation names they keep.
    arena: std.heap.ArenaAllocator,
    /// A copy's address to its original's.
    canon: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    /// The addresses of the originals the render used.
    used: std.AutoHashMapUnmanaged(usize, void) = .empty,
    /// The operations applied to each original, by its address.
    ops: std.AutoHashMapUnmanaged(usize, std.StringHashMapUnmanaged(void)) = .empty,

    /// Creates an empty record.
    ///
    /// - `backing`: The allocator for the record's own memory.
    /// - Returns: The record; release it with `deinit`.
    pub fn init(backing: std.mem.Allocator) Self {
        return .{ .arena = std.heap.ArenaAllocator.init(backing) };
    }

    /// Frees the record and everything it recorded.
    pub fn deinit(self: *Self) void {
        self.arena.deinit();
    }

    /// Record that `copy` is `of`, read again.
    ///
    /// - `copy`: The value a read produced.
    /// - `of`: The value it was read from.
    /// - Returns: Nothing; fails with `error.OutOfMemory` when the record cannot grow.
    pub fn alias(self: *Self, copy: value_mod.Value, of: value_mod.Value) std.mem.Allocator.Error!void {
        const c = address(copy) orelse return;
        const o = address(of) orelse return;
        if (c == o) return;
        try self.canon.put(self.arena.allocator(), c, self.original(o));
    }

    /// Mark `v` used: llama.cpp's `stats_t::mark_used(v)`.
    ///
    /// - `v`: The value the render used.
    /// - Returns: Nothing; fails with `error.OutOfMemory` when the record cannot grow.
    pub fn markUsed(self: *Self, v: value_mod.Value) std.mem.Allocator.Error!void {
        const a = address(v) orelse return;
        try self.used.put(self.arena.allocator(), self.original(a), {});
    }

    /// Mark `v` and everything in it used: llama.cpp's
    /// `stats_t::mark_used(v, true)`.
    ///
    /// - `v`: The value the render used, all the way down.
    /// - Returns: Nothing; fails with `error.OutOfMemory` when the record cannot grow.
    pub fn markUsedDeep(self: *Self, v: value_mod.Value) std.mem.Allocator.Error!void {
        try self.markUsed(v);
        switch (v) {
            .list => |l| for (l.items.items) |item| try self.markUsedDeep(item),
            .dict => |d| {
                var it = d.map.iterator();
                while (it.next()) |entry| try self.markUsedDeep(entry.value_ptr.*);
            },
            else => {},
        }
    }

    /// Record that the render applied `name` to `v`: llama.cpp's
    /// `v->stats.ops.insert(op)`.
    ///
    /// - `v`: The value operated on.
    /// - `name`: The operation; copied into the record.
    /// - Returns: Nothing; fails with `error.OutOfMemory` when the record cannot grow.
    pub fn addOp(self: *Self, v: value_mod.Value, name: []const u8) std.mem.Allocator.Error!void {
        const a = address(v) orelse return;
        const allocator = self.arena.allocator();
        const g = try self.ops.getOrPut(allocator, self.original(a));
        if (!g.found_existing) g.value_ptr.* = .empty;
        if (g.value_ptr.contains(name)) return;
        try g.value_ptr.put(allocator, try allocator.dupe(u8, name), {});
    }

    /// Report whether the render used `v`.
    ///
    /// - `v`: The value bound to the render, or a copy of it.
    /// - Returns: True when the render used it.
    pub fn isUsed(self: *const Self, v: value_mod.Value) bool {
        const a = address(v) orelse return false;
        return self.used.contains(self.original(a));
    }

    /// Report whether the render applied `name` to `v`.
    ///
    /// - `v`: The value bound to the render, or a copy of it.
    /// - `name`: The operation asked about.
    /// - Returns: True when the render applied it.
    pub fn hasOp(self: *const Self, v: value_mod.Value, name: []const u8) bool {
        const a = address(v) orelse return false;
        const set = self.ops.getPtr(self.original(a)) orelse return false;
        return set.contains(name);
    }

    /// List every operation applied to `v`, for debugging.
    ///
    /// - `v`: The value bound to the render, or a copy of it.
    /// - Returns: The operation names, borrowed from the record, or null when
    ///   none was applied.
    pub fn opsOf(self: *const Self, v: value_mod.Value) ?*const std.StringHashMapUnmanaged(void) {
        const a = address(v) orelse return null;
        return self.ops.getPtr(self.original(a));
    }

    /// `markUsed` on the active record, if any.
    ///
    /// - `v`: The value the render used.
    /// - Returns: Nothing; fails with `error.OutOfMemory` when the active record cannot
    ///   grow, never when none is installed.
    pub inline fn activeUsed(v: value_mod.Value) std.mem.Allocator.Error!void {
        if (active) |record| {
            @branchHint(.unlikely);
            try record.markUsed(v);
        }
    }

    /// `markUsedDeep` on the active record, if any.
    ///
    /// - `v`: The value the render used, all the way down.
    /// - Returns: Nothing; fails with `error.OutOfMemory` when the active record cannot
    ///   grow, never when none is installed.
    pub inline fn activeUsedDeep(v: value_mod.Value) std.mem.Allocator.Error!void {
        if (active) |record| {
            @branchHint(.unlikely);
            try record.markUsedDeep(v);
        }
    }

    /// `markUsed` and `addOp` on the active record, if any.
    ///
    /// - `v`: The value operated on.
    /// - `name`: The operation.
    /// - Returns: Nothing; fails with `error.OutOfMemory` when the active record cannot
    ///   grow, never when none is installed.
    pub inline fn activeOp(v: value_mod.Value, name: []const u8) std.mem.Allocator.Error!void {
        if (active) |record| {
            @branchHint(.unlikely);
            try record.markUsed(v);
            try record.addOp(v, name);
        }
    }

    /// `alias` on the active record, if any.
    ///
    /// - `copy`: The value a read produced.
    /// - `of`: The value it was read from.
    /// - Returns: Nothing; fails with `error.OutOfMemory` when the active record cannot
    ///   grow, never when none is installed.
    pub inline fn activeAlias(copy: value_mod.Value, of: value_mod.Value) std.mem.Allocator.Error!void {
        if (active) |record| {
            @branchHint(.unlikely);
            try record.alias(copy, of);
        }
    }

    /// The address a value is known by, or null for one with none.
    fn address(v: value_mod.Value) ?usize {
        return switch (v) {
            .string => |s| if (s.len == 0) null else @intFromPtr(s.ptr),
            .list => |l| @intFromPtr(l),
            .dict => |d| @intFromPtr(d),
            else => null,
        };
    }

    /// The original `a` is a copy of, or `a` itself.
    fn original(self: *const Self, a: usize) usize {
        return self.canon.get(a) orelse a;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
}

test "a copy answers for its original" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();
    var s = Stats.init(std.testing.allocator);
    defer s.deinit();
    active = &s;
    defer active = null;

    const list = try allocator.create(value_mod.List);
    list.* = value_mod.List.init(allocator);
    try list.items.append(allocator, .{ .string = try allocator.dupe(u8, "x") });
    const original_value: value_mod.Value = .{ .list = list };
    const copy = try original_value.deepCopy(allocator);
    try Stats.activeOp(copy.list.items.items[0], "test_is_string");
    try std.testing.expect(s.isUsed(original_value.list.items.items[0]));
    try std.testing.expect(s.hasOp(original_value.list.items.items[0], "test_is_string"));
    try std.testing.expect(!s.isUsed(original_value));
}
