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
        self.allocator.free(self.body);
        self.body = &.{};
    }

    /// Writes the one failure shape every route answers with,
    /// `{"ok":false,"error":"..."}`, with `reason` escaped.
    ///
    /// Shared by the handler, which builds its reply on the heap, and the
    /// server, which writes into a stack buffer so a failure caused by running
    /// out of memory can still be reported.
    ///
    /// - `out`: Where the document is written.
    /// - `reason`: A short human-readable explanation.
    /// - Returns: Fails only when `out` cannot take the bytes.
    pub fn writeFailure(out: *std.Io.Writer, reason: []const u8) std.Io.Writer.Error!void {
        try std.json.Stringify.value(.{ .ok = false, .@"error" = reason }, .{}, out);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    // Nothing here does I/O to trace.
    _ = log;
}

test "a failure is one JSON shape, with the reason escaped" {
    var buffer: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try Reply.writeFailure(&out, "a \"quoted\" reason");

    try std.testing.expectEqualStrings("{\"ok\":false,\"error\":\"a \\\"quoted\\\" reason\"}", out.buffered());
}
