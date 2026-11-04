//! String Pool - Interns strings to avoid duplicate allocations
//! Phase 4 optimization for string-heavy templates
//!
//! Template literals are interned at compile time, allowing:
//! - Zero-copy string references during render
//! - Reduced memory usage for repeated strings
//! - Fast string comparison by pointer equality

const std = @import("std");

/// Interning table for template literals.
///
/// Each distinct string is copied once and named by a stable `u32` index; the
/// pool owns every copy until `deinit`.
pub const StringPool = struct {
    /// Map from string content to index; keys borrow the copies in `storage`.
    strings: std.array_hash_map.String(u32),
    /// Owned copies of every interned string, in index order.
    storage: std.ArrayList([]const u8),
    /// Allocator the copies and both tables are drawn from.
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Creates an empty pool; allocates nothing until the first `intern`.
    ///
    /// - `allocator`: Allocator the copies and tables are drawn from.
    /// - Returns: The empty pool; release it with `deinit`.
    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .strings = .empty,
            .storage = std.ArrayList([]const u8).empty,
            .allocator = allocator,
        };
    }

    /// Frees every interned copy and both tables, invalidating all slices `get` returned.
    pub fn deinit(self: *Self) void {
        // Free all stored strings
        for (self.storage.items) |s| {
            self.allocator.free(s);
        }
        self.storage.deinit(self.allocator);
        self.strings.deinit(self.allocator);
    }

    /// Interns `s`, returning its index.
    ///
    /// A string already in the pool returns its existing index without allocating;
    /// a new one is copied, so `s` need not outlive the call.
    ///
    /// - `s`: Content to intern; borrowed.
    /// - Returns: The index naming the content; fails only on allocation.
    pub fn intern(self: *Self, s: []const u8) !u32 {
        // Check if already interned
        if (self.strings.get(s)) |idx| {
            return idx;
        }

        // New string - store it
        const idx: u32 = @intCast(self.storage.items.len);
        const owned = try self.allocator.dupe(u8, s);
        errdefer self.allocator.free(owned);

        try self.storage.append(self.allocator, owned);
        try self.strings.put(self.allocator, owned, idx);

        return idx;
    }

    /// Looks up interned content by index in O(1).
    ///
    /// - `idx`: An index `intern` returned; out of range is safety-checked illegal behaviour.
    /// - Returns: The content, borrowed from the pool and valid until `deinit`.
    pub fn get(self: *const Self, idx: u32) []const u8 {
        return self.storage.items[idx];
    }

    /// Reports whether `s` has been interned.
    ///
    /// - `s`: Content to look for.
    /// - Returns: True when the pool holds equal content.
    pub fn contains(self: *const Self, s: []const u8) bool {
        return self.strings.contains(s);
    }

    /// Finds the index of already-interned content without interning it.
    ///
    /// - `s`: Content to look for.
    /// - Returns: Its index, or null when it was never interned.
    pub fn indexOf(self: *const Self, s: []const u8) ?u32 {
        return self.strings.get(s);
    }

    /// Counts the distinct strings interned.
    ///
    /// - Returns: The number of entries, which is also the next index `intern` hands out.
    pub fn count(self: *const Self) usize {
        return self.storage.items.len;
    }

    /// Sums the length of every interned string.
    ///
    /// - Returns: Content bytes held, excluding table overhead.
    pub fn totalBytes(self: *const Self) usize {
        var total: usize = 0;
        for (self.storage.items) |s| {
            total += s.len;
        }
        return total;
    }
};

/// Zero-copy reference to a string held in a `StringPool`.
pub const InternedString = struct {
    /// Pool the string lives in; must outlive this reference.
    pool: *const StringPool,
    /// Index of the string within `pool`.
    index: u32,

    /// Resolves the reference to its content without allocating.
    ///
    /// - Returns: The content, borrowed from the pool.
    pub fn slice(self: InternedString) []const u8 {
        return self.pool.get(self.index);
    }

    /// Compares two references by content.
    ///
    /// References into the same pool compare by index, since interning makes equal
    /// content share one index; across pools the bytes are compared.
    ///
    /// - `other`: Reference to compare against.
    /// - Returns: True when both name equal content.
    pub fn eql(self: InternedString, other: InternedString) bool {
        if (self.pool == other.pool) {
            // Same pool - can compare indices directly
            return self.index == other.index;
        }
        // Different pools - must compare content
        return std.mem.eql(u8, self.slice(), other.slice());
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "StringPool basic operations" {
    const allocator = std.testing.allocator;

    var pool = StringPool.init(allocator);
    defer pool.deinit();

    // Intern strings
    const idx1 = try pool.intern("hello");
    const idx2 = try pool.intern("world");
    const idx3 = try pool.intern("hello"); // Should return same index

    try std.testing.expectEqual(idx1, idx3); // Same string = same index
    try std.testing.expect(idx1 != idx2); // Different strings = different indices

    // Retrieve strings
    try std.testing.expectEqualStrings("hello", pool.get(idx1));
    try std.testing.expectEqualStrings("world", pool.get(idx2));

    // Count
    try std.testing.expectEqual(@as(usize, 2), pool.count());
}

test "StringPool interned string comparison" {
    const allocator = std.testing.allocator;

    var pool = StringPool.init(allocator);
    defer pool.deinit();

    const idx1 = try pool.intern("test");
    const idx2 = try pool.intern("test");

    const s1 = InternedString{ .pool = &pool, .index = idx1 };
    const s2 = InternedString{ .pool = &pool, .index = idx2 };

    try std.testing.expect(s1.eql(s2)); // Should be equal (same pool, same index)
    try std.testing.expectEqualStrings("test", s1.slice());
}
