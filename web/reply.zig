//! One API answer, owning its body until it has been written to the client.
const std = @import("std");
const log = std.log.scoped(.zigjinja_web_reply);

/// One answer, ready to be written to a client.
///
/// Carries the body it owns rather than borrowing it, because every handler
/// builds its answer from bytes the engine allocated and the socket write happens
/// after those have been released.
pub const Reply = struct {
    const Self = @This();

    /// Allocator `body` was drawn from and is released to.
    allocator: std.mem.Allocator,
    /// HTTP status the reply is sent with.
    status: std.http.Status = .ok,
    /// `Content-Type` header value; borrowed, always a string literal.
    content_type: []const u8 = "application/json",
    /// Owned by whoever built the reply, and freed with `deinit`.
    body: []u8,

    /// Releases the reply's body.
    pub fn deinit(self: *Self) void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
        self.allocator.free(self.body);
        self.body = &.{};
    }
};
