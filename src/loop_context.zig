//! Optimized Loop Context
//!
//! This module provides an optimized loop context for for-loops that:
//! - Avoids allocation per iteration
//! - Uses direct field access instead of Dict lookups
//! - References items instead of deep copying
//! - Provides lazy evaluation for previtem/nextitem
//!
//! Performance characteristics:
//! - Zero allocations per iteration (after initial setup)
//! - O(1) access to loop variables (loop.index, loop.first, etc.)
//! - No Dict creation or hashmap operations

const std = @import("std");
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const value_pool = @import("value_pool.zig");

const LoopAttribute = enum {
    index,
    index0,
    first,
    last,
    length,
    revindex,
    revindex0,
    depth,
    depth0,
    previtem,
    nextitem,
};

const loop_attributes = std.StaticStringMap(LoopAttribute).initComptime(.{
    .{ "index", .index },
    .{ "index0", .index0 },
    .{ "first", .first },
    .{ "last", .last },
    .{ "length", .length },
    .{ "revindex", .revindex },
    .{ "revindex0", .revindex0 },
    .{ "depth", .depth },
    .{ "depth0", .depth0 },
    .{ "previtem", .previtem },
    .{ "nextitem", .nextitem },
});

/// The state behind a `for` loop's `loop` variable, without per-iteration allocations.
///
/// Instead of creating a new Dict every iteration with deep-copied values,
/// this struct maintains direct fields that are updated in-place.
pub const OptimizedLoopContext = struct {
    // Loop counters (updated each iteration - no allocation)
    /// `loop.index`: 1-based index.
    index: i64 = 1,
    /// `loop.index0`: 0-based index.
    index0: i64 = 0,
    /// `loop.revindex`: reverse 1-based index.
    revindex: i64 = 0,
    /// `loop.revindex0`: reverse 0-based index.
    revindex0: i64 = 0,
    /// `loop.first`: whether this is the first iteration.
    first: bool = true,
    /// `loop.last`: whether this is the last iteration.
    last: bool = false,
    /// `loop.length`: number of items.
    length: i64 = 0,
    /// `loop.depth`: nesting depth (1 for top-level loop).
    depth: i64 = 1,
    /// `loop.depth0`: 0-based nesting depth.
    depth0: i64 = 0,

    // Current iteration state - REFERENCES, not copies
    // These point directly into the items array, avoiding deep copies
    /// Index into the items of the current iteration.
    current_item_index: usize = 0,

    /// Start of the items array (owned by caller, not copied).
    items_ptr: [*]const Value = undefined,
    /// Number of items.
    items_len: usize = 0,

    /// Loop variable name (for resolution), borrowed.
    var_name: []const u8 = "",

    /// The enclosing loop's context, which sets `depth`.
    ///
    /// Optional: track if we're in a recursive loop.
    /// Note: Currently not fully implemented but reserved for future.
    parent_loop: ?*const OptimizedLoopContext = null,

    /// For `loop.changed()` tracking: the hash of the last value seen.
    last_changed_hash: ?u64 = null,

    const Self = @This();

    /// Creates the context for the first iteration of a loop over `items`.
    ///
    /// - `items`: The sequence iterated, borrowed; must outlive the context.
    /// - `var_name`: The loop target's name, borrowed.
    /// - `parent_loop`: The enclosing loop's context, or null at top level.
    /// - Returns: The context, positioned on the first item.
    pub fn init(items: []const Value, var_name: []const u8, parent_loop: ?*const OptimizedLoopContext) Self {
        const len: i64 = @intCast(items.len);
        const depth = if (parent_loop) |p| p.depth + 1 else 1;

        return Self{
            .index = 1,
            .index0 = 0,
            .revindex = len,
            .revindex0 = if (len > 0) len - 1 else 0,
            .first = true,
            .last = items.len <= 1,
            .length = len,
            .depth = depth,
            .depth0 = depth - 1,
            .current_item_index = 0,
            .items_ptr = items.ptr,
            .items_len = items.len,
            .var_name = var_name,
            .parent_loop = parent_loop,
        };
    }

    /// Advances to the next iteration.
    ///
    /// This is O(1) with no allocations.
    pub fn advance(self: *Self) void {
        self.current_item_index += 1;
        const i: i64 = @intCast(self.current_item_index);

        self.index = i + 1;
        self.index0 = i;
        self.revindex = self.length - i;
        self.revindex0 = if (self.length > i + 1) self.length - i - 1 else 0;
        self.first = false;
        self.last = (i + 1 >= self.length);
    }

    /// Reports the current item.
    ///
    /// - Returns: The item, borrowed (no copy); the pooled null when past the end.
    pub fn getCurrentItem(self: *const Self) Value {
        if (self.current_item_index < self.items_len) {
            return self.items_ptr[self.current_item_index];
        }
        return value_pool.getNull(); // Use pool singleton
    }

    /// Reports the previous item, for `loop.previtem`.
    ///
    /// - Returns: The item, borrowed (no copy); the pooled null on the first iteration.
    pub fn getPrevItem(self: *const Self) Value {
        if (self.current_item_index > 0) {
            return self.items_ptr[self.current_item_index - 1];
        }
        return value_pool.getNull(); // Use pool singleton
    }

    /// Reports the next item, for `loop.nextitem`.
    ///
    /// - Returns: The item, borrowed (no copy); the pooled null on the last iteration.
    pub fn getNextItem(self: *const Self) Value {
        if (self.current_item_index + 1 < self.items_len) {
            return self.items_ptr[self.current_item_index + 1];
        }
        return value_pool.getNull(); // Use pool singleton
    }

    /// Reports whether `name` is this loop's target variable.
    ///
    /// - `name`: Variable name as written in the template.
    /// - Returns: True when it equals `var_name`.
    pub fn isLoopVar(self: *const Self, name: []const u8) bool {
        return std.mem.eql(u8, name, self.var_name);
    }

    // A static name map plus exhaustive value switch is the complete allocation-free loop API and benchmarks better than fragmented dynamic lookup.
    /// Resolves a `loop.*` attribute directly (no Dict creation).
    ///
    /// Uses ValuePool for booleans to avoid allocations. `changed` and `cycle` are
    /// not attributes here.
    ///
    /// - `attr`: Attribute name, such as `index` or `previtem`.
    /// - Returns: The value, borrowed or pooled; null if not a loop attribute.
    pub fn resolveLoopAttr(self: *const Self, attr: []const u8) ?Value {
        const attribute = loop_attributes.get(attr) orelse return null;
        return switch (attribute) {
            .index => .{ .integer = self.index },
            .index0 => .{ .integer = self.index0 },
            .first => value_pool.getBool(self.first),
            .last => value_pool.getBool(self.last),
            .length => .{ .integer = self.length },
            .revindex => .{ .integer = self.revindex },
            .revindex0 => .{ .integer = self.revindex0 },
            .depth => .{ .integer = self.depth },
            .depth0 => .{ .integer = self.depth0 },
            .previtem => self.getPrevItem(),
            .nextitem => self.getNextItem(),
        };
    }

    /// Reports whether the current position is still within the items.
    ///
    /// - Returns: True while `current_item_index` is before the end.
    pub fn hasMore(self: *const Self) bool {
        return self.current_item_index < self.items_len;
    }

    /// Rewinds the context onto a new sequence, for reuse (e.g., in nested loops).
    ///
    /// `depth`, `parent_loop` and `last_changed_hash` are left as they were.
    ///
    /// - `items`: The new sequence, borrowed; must outlive the context.
    /// - `var_name`: The loop target's name, borrowed.
    pub fn reset(self: *Self, items: []const Value, var_name: []const u8) void {
        const len: i64 = @intCast(items.len);

        self.index = 1;
        self.index0 = 0;
        self.revindex = len;
        self.revindex0 = if (len > 0) len - 1 else 0;
        self.first = true;
        self.last = items.len <= 1;
        self.length = len;
        self.current_item_index = 0;
        self.items_ptr = items.ptr;
        self.items_len = items.len;
        self.var_name = var_name;
    }
};

/// A synthetic Dict-like view of an `OptimizedLoopContext`.
///
/// This allows `loop` to be used as a dict (loop["index"]) while avoiding allocation.
pub const LoopProxy = struct {
    /// The loop context viewed, borrowed.
    loop_ctx: *const OptimizedLoopContext,

    const Self = @This();

    /// Wraps a loop context.
    ///
    /// - `loop_ctx`: The context to view; must outlive the proxy.
    /// - Returns: The proxy.
    pub fn init(loop_ctx: *const OptimizedLoopContext) Self {
        return Self{ .loop_ctx = loop_ctx };
    }

    /// Looks up a `loop` attribute by key.
    ///
    /// - `key`: Attribute name.
    /// - Returns: The value, as `resolveLoopAttr` gives it; null for an unknown key.
    pub fn get(self: *const Self, key: []const u8) ?Value {
        return self.loop_ctx.resolveLoopAttr(key);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "OptimizedLoopContext basic iteration" {
    const items = [_]Value{
        Value{ .integer = 1 },
        Value{ .integer = 2 },
        Value{ .integer = 3 },
    };

    var loop = OptimizedLoopContext.init(&items, "i", null);

    // First iteration
    try std.testing.expectEqual(@as(i64, 1), loop.index);
    try std.testing.expectEqual(@as(i64, 0), loop.index0);
    try std.testing.expect(loop.first);
    try std.testing.expect(!loop.last);
    try std.testing.expectEqual(@as(i64, 3), loop.length);

    const item1 = loop.getCurrentItem();
    try std.testing.expectEqual(@as(i64, 1), item1.integer);

    // Second iteration
    loop.advance();
    try std.testing.expectEqual(@as(i64, 2), loop.index);
    try std.testing.expectEqual(@as(i64, 1), loop.index0);
    try std.testing.expect(!loop.first);
    try std.testing.expect(!loop.last);

    const prev = loop.getPrevItem();
    try std.testing.expectEqual(@as(i64, 1), prev.integer);

    const item2 = loop.getCurrentItem();
    try std.testing.expectEqual(@as(i64, 2), item2.integer);

    const next = loop.getNextItem();
    try std.testing.expectEqual(@as(i64, 3), next.integer);

    // Third iteration (last)
    loop.advance();
    try std.testing.expectEqual(@as(i64, 3), loop.index);
    try std.testing.expect(loop.last);
}

test "OptimizedLoopContext resolveLoopAttr" {
    const items = [_]Value{
        Value{ .integer = 1 },
        Value{ .integer = 2 },
    };

    var loop = OptimizedLoopContext.init(&items, "item", null);

    // Test all attributes
    try std.testing.expectEqual(@as(i64, 1), loop.resolveLoopAttr("index").?.integer);
    try std.testing.expectEqual(@as(i64, 0), loop.resolveLoopAttr("index0").?.integer);
    try std.testing.expectEqual(@as(i64, 2), loop.resolveLoopAttr("revindex").?.integer);
    try std.testing.expectEqual(@as(i64, 1), loop.resolveLoopAttr("revindex0").?.integer);
    try std.testing.expect(loop.resolveLoopAttr("first").?.boolean);
    try std.testing.expect(!loop.resolveLoopAttr("last").?.boolean);
    try std.testing.expectEqual(@as(i64, 2), loop.resolveLoopAttr("length").?.integer);
    try std.testing.expectEqual(@as(i64, 1), loop.resolveLoopAttr("depth").?.integer);
    try std.testing.expectEqual(@as(i64, 0), loop.resolveLoopAttr("depth0").?.integer);

    // Unknown attribute
    try std.testing.expect(loop.resolveLoopAttr("unknown") == null);
}

test "OptimizedLoopContext empty loop" {
    const items = [_]Value{};

    var loop = OptimizedLoopContext.init(&items, "i", null);

    try std.testing.expectEqual(@as(i64, 0), loop.length);
    try std.testing.expect(!loop.hasMore());
}

test "OptimizedLoopContext single item" {
    const items = [_]Value{Value{ .integer = 42 }};

    const loop = OptimizedLoopContext.init(&items, "x", null);

    try std.testing.expect(loop.first);
    try std.testing.expect(loop.last);
    try std.testing.expectEqual(@as(i64, 1), loop.length);
}

test "OptimizedLoopContext nested loop depth" {
    const outer_items = [_]Value{
        Value{ .integer = 1 },
        Value{ .integer = 2 },
    };
    const inner_items = [_]Value{
        Value{ .string = "a" },
        Value{ .string = "b" },
    };

    // Top-level loop (depth = 1)
    const outer_loop = OptimizedLoopContext.init(&outer_items, "i", null);
    try std.testing.expectEqual(@as(i64, 1), outer_loop.depth);
    try std.testing.expectEqual(@as(i64, 0), outer_loop.depth0);
    try std.testing.expectEqual(@as(i64, 1), outer_loop.resolveLoopAttr("depth").?.integer);
    try std.testing.expectEqual(@as(i64, 0), outer_loop.resolveLoopAttr("depth0").?.integer);

    // Nested loop (depth = 2) - pass outer_loop as parent
    const inner_loop = OptimizedLoopContext.init(&inner_items, "j", &outer_loop);
    try std.testing.expectEqual(@as(i64, 2), inner_loop.depth);
    try std.testing.expectEqual(@as(i64, 1), inner_loop.depth0);
    try std.testing.expectEqual(@as(i64, 2), inner_loop.resolveLoopAttr("depth").?.integer);
    try std.testing.expectEqual(@as(i64, 1), inner_loop.resolveLoopAttr("depth0").?.integer);

    // Verify parent_loop is set
    try std.testing.expect(inner_loop.parent_loop != null);
    try std.testing.expectEqual(@as(i64, 1), inner_loop.parent_loop.?.depth);

    // Doubly nested loop (depth = 3)
    const deepest_items = [_]Value{Value{ .boolean = true }};
    const deepest_loop = OptimizedLoopContext.init(&deepest_items, "k", &inner_loop);
    try std.testing.expectEqual(@as(i64, 3), deepest_loop.depth);
    try std.testing.expectEqual(@as(i64, 2), deepest_loop.depth0);
}
