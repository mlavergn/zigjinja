//! Limited Allocator
//!
//! Wraps an allocator and refuses any allocation, resize or remap that would
//! take the bytes it has handed out past a budget. Growth is counted and frees
//! are not: under a render arena a free gives nothing back anyway, and a
//! monotonic count also bounds how much work a render can do by allocating.
//!
//! `renderWithOptions` puts one over the render arena when `max_bytes` is set,
//! and reads `exceeded` to tell a budget refusal from the machine running out.

const std = @import("std");

/// An allocator that fails once its budget is spent.
pub const LimitedAllocator = struct {
    const Self = @This();

    /// The allocator every request is passed on to.
    parent: std.mem.Allocator,

    /// Bytes that may be handed out in all.
    limit: usize,

    /// Bytes handed out so far, frees not subtracted.
    used: usize = 0,

    /// Whether a request was refused for the budget.
    exceeded: bool = false,

    /// Wrap an allocator with a budget.
    ///
    /// - `parent`: The allocator to pass requests on to.
    /// - `limit`: The bytes it may hand out in all.
    /// - Returns: The initialised value.
    pub fn init(parent: std.mem.Allocator, limit: usize) Self {
        return .{ .parent = parent, .limit = limit };
    }

    /// The allocator interface over this budget.
    ///
    /// - `self`: The budget; must outlive the interface.
    /// - Returns: The allocator.
    pub fn allocator(self: *Self) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    /// Spend `bytes` of the budget, or record that it would be overspent.
    ///
    /// - `self`: The budget.
    /// - `bytes`: The growth asked for.
    /// - Returns: True when it fits and has been counted.
    fn spend(self: *Self, bytes: usize) bool {
        if (bytes > self.limit - self.used) {
            self.exceeded = true;
            return false;
        }
        self.used += bytes;
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!self.spend(len)) return null;
        return self.parent.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.spend(new_len - memory.len)) return false;
        return self.parent.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.spend(new_len - memory.len)) return null;
        return self.parent.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(memory, alignment, ret_addr);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "limited allocator refuses past its budget and says so" {
    var limited = LimitedAllocator.init(std.testing.allocator, 64);
    const budget = limited.allocator();

    const first = try budget.alloc(u8, 48);
    defer budget.free(first);
    try std.testing.expectEqual(48, limited.used);
    try std.testing.expect(!limited.exceeded);

    // A refused request is not counted.
    try std.testing.expectError(error.OutOfMemory, budget.alloc(u8, 32));
    try std.testing.expectEqual(48, limited.used);
    try std.testing.expect(limited.exceeded);

    // A free does not refund: the budget counts what was handed out.
    const second = try budget.alloc(u8, 16);
    budget.free(second);
    try std.testing.expectEqual(64, limited.used);
    try std.testing.expectError(error.OutOfMemory, budget.alloc(u8, 1));
}
