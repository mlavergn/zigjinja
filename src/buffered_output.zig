//! Buffered Output - Efficient string concatenation for template rendering
//! Phase 4 optimization to reduce allocations and improve cache locality
//!
//! Instead of many small allocations, buffers output in a fixed-size buffer
//! and flushes to the final output when full.

const std = @import("std");

/// Writer that batches small writes into a 4 KiB inline buffer before appending
/// them to a caller-supplied list.
///
/// Content is split between `buffer` and `final_output` until `flush` or `finish`;
/// read `final_output` only after flushing.
pub const BufferedOutput = struct {
    /// Inline buffer batching small writes.
    buffer: [buffer_size]u8,
    /// Bytes of `buffer` in use.
    pos: usize,
    /// List flushed content is appended to; borrowed from the caller.
    final_output: *std.ArrayList(u8),
    /// Allocator `final_output` grows with; must be the list's own allocator.
    allocator: std.mem.Allocator,

    const Self = @This();
    const buffer_size = 4096;

    /// Creates an empty writer over `final_output`.
    ///
    /// - `allocator`: Allocator `final_output` grows with.
    /// - `final_output`: List flushed content is appended to; must outlive the writer.
    /// - Returns: The writer; it holds no resources of its own.
    pub fn init(allocator: std.mem.Allocator, final_output: *std.ArrayList(u8)) Self {
        return .{
            .buffer = undefined,
            .pos = 0,
            .final_output = final_output,
            .allocator = allocator,
        };
    }

    /// Appends `data`, flushing first when it does not fit.
    ///
    /// Data larger than the whole buffer bypasses it and goes straight to `final_output`.
    ///
    /// - `data`: Bytes to write; copied.
    /// - Returns: Nothing; fails only when growing `final_output` fails.
    pub fn write(self: *Self, data: []const u8) !void {
        if (data.len == 0) return;

        // If data fits in remaining buffer space, just copy
        if (self.pos + data.len <= buffer_size) {
            @memcpy(self.buffer[self.pos..][0..data.len], data);
            self.pos += data.len;
            return;
        }

        // Flush current buffer first
        try self.flush();

        // If data is larger than buffer, write directly to output
        if (data.len > buffer_size) {
            try self.final_output.appendSlice(self.allocator, data);
        } else {
            // Copy to buffer
            @memcpy(self.buffer[0..data.len], data);
            self.pos = data.len;
        }
    }

    /// Appends one byte, flushing first when the buffer is full.
    ///
    /// - `byte`: Byte to write.
    /// - Returns: Nothing; fails only when growing `final_output` fails.
    pub fn writeByte(self: *Self, byte: u8) !void {
        if (self.pos >= buffer_size) {
            try self.flush();
        }
        self.buffer[self.pos] = byte;
        self.pos += 1;
    }

    /// Appends `n` in decimal without an intermediate allocation.
    ///
    /// - `n`: Integer to write.
    /// - Returns: Nothing; fails only when growing `final_output` fails.
    pub fn writeInt(self: *Self, n: i64) !void {
        // Ensure we have space for max i64 digits (20) + sign
        if (self.pos + 21 > buffer_size) {
            try self.flush();
        }

        const written = std.fmt.printInt(
            self.buffer[self.pos..],
            n,
            10,
            .lower,
            .{},
        );
        self.pos += written;
    }

    /// Appends `f` in `std.fmt.float.render`'s default form without an intermediate allocation.
    ///
    /// - `f`: Float to write.
    /// - Returns: Nothing; fails when growing `final_output` fails or the renderer rejects the buffer.
    pub fn writeFloat(self: *Self, f: f64) !void {
        // Ensure we have space for float representation
        if (self.pos + std.fmt.float.min_buffer_size > buffer_size) {
            try self.flush();
        }

        // Use fmt.float.render for proper representation
        const result = try std.fmt.float.render(self.buffer[self.pos..], f, .{});
        self.pos += result.len;
    }

    /// Moves buffered bytes to `final_output` and empties the buffer.
    ///
    /// - Returns: Nothing; fails only when growing `final_output` fails, leaving the buffer intact.
    pub fn flush(self: *Self) !void {
        if (self.pos > 0) {
            try self.final_output.appendSlice(self.allocator, self.buffer[0..self.pos]);
            self.pos = 0;
        }
    }

    /// Exposes the bytes not yet flushed.
    ///
    /// - Returns: A view into the inline buffer, invalidated by the next write or flush.
    pub fn buffered(self: *const Self) []const u8 {
        return self.buffer[0..self.pos];
    }

    /// Measures everything written so far.
    ///
    /// - Returns: Flushed plus buffered byte count.
    pub fn totalLen(self: *const Self) usize {
        return self.final_output.items.len + self.pos;
    }

    /// Flushes and takes the accumulated output, leaving `final_output` empty.
    ///
    /// - Returns: All written bytes, owned by the caller and freed with `allocator`;
    ///   fails only on allocation.
    pub fn finish(self: *Self) ![]u8 {
        try self.flush();
        return try self.final_output.toOwnedSlice(self.allocator);
    }
};

/// Builder that records output segments and assembles them in one allocation.
///
/// Strings are recorded by reference, not copied, so every appended slice must
/// stay alive until `finalize`. Numbers are formatted only at `finalize`.
pub const OutputBuilder = struct {
    /// Recorded segments, in output order.
    segments: std.ArrayList(Segment),
    /// Upper bound on the assembled length; numbers count at their widest form.
    total_estimated: usize,
    /// Allocator the segment list and the assembled output are drawn from.
    allocator: std.mem.Allocator,

    const Self = @This();

    const Segment = union(enum) {
        /// Static string (no allocation during output)
        static: []const u8,
        /// Dynamic string (already allocated)
        dynamic: []const u8,
        /// Integer (format on finalize)
        integer: i64,
        /// Float (format on finalize)
        float: f64,
    };

    /// Creates an empty builder, preallocating room for `estimated_segments`.
    ///
    /// A failed preallocation is swallowed: the builder starts empty and grows on demand.
    ///
    /// - `allocator`: Allocator the segment list and output are drawn from.
    /// - `estimated_segments`: Capacity hint for the segment list.
    /// - Returns: The builder; release it with `deinit`.
    pub fn init(allocator: std.mem.Allocator, estimated_segments: usize) Self {
        return .{
            .segments = std.ArrayList(Segment).initCapacity(allocator, estimated_segments) catch .empty,
            .total_estimated = 0,
            .allocator = allocator,
        };
    }

    /// Frees the segment list; appended strings are borrowed and left alone.
    pub fn deinit(self: *Self) void {
        self.segments.deinit(self.allocator);
    }

    /// Records a string by reference, without copying.
    ///
    /// - `s`: Bytes to emit; must outlive `finalize`.
    /// - Returns: Nothing; fails only on allocation.
    pub fn appendStatic(self: *Self, s: []const u8) !void {
        try self.segments.append(self.allocator, .{ .static = s });
        self.total_estimated += s.len;
    }

    /// Records a runtime-produced string by reference, without copying or taking ownership.
    ///
    /// Behaves exactly as `appendStatic`; the distinction is a label only.
    ///
    /// - `s`: Bytes to emit; must outlive `finalize`, and remain the caller's to free.
    /// - Returns: Nothing; fails only on allocation.
    pub fn appendDynamic(self: *Self, s: []const u8) !void {
        try self.segments.append(self.allocator, .{ .dynamic = s });
        self.total_estimated += s.len;
    }

    /// Records an integer, formatted in decimal at `finalize`.
    ///
    /// - `n`: Integer to emit.
    /// - Returns: Nothing; fails only on allocation.
    pub fn appendInt(self: *Self, n: i64) !void {
        try self.segments.append(self.allocator, .{ .integer = n });
        self.total_estimated += 21; // Max i64 length
    }

    /// Records a float, formatted by `std.fmt.float.render` at `finalize`.
    ///
    /// - `f`: Float to emit.
    /// - Returns: Nothing; fails only on allocation.
    pub fn appendFloat(self: *Self, f: f64) !void {
        try self.segments.append(self.allocator, .{ .float = f });
        // Must match what `float.render` asserts, not what a float prints
        self.total_estimated += std.fmt.float.min_buffer_size;
    }

    /// Assembles every recorded segment into one string.
    ///
    /// Allocates `total_estimated` bytes, writes the segments, then shrinks to fit.
    ///
    /// - Returns: The assembled output, owned by the caller; fails on allocation or
    ///   when float rendering fails.
    pub fn finalize(self: *Self) ![]u8 {
        var result = try self.allocator.alloc(u8, self.total_estimated);
        var pos: usize = 0;

        for (self.segments.items) |segment| {
            switch (segment) {
                .static, .dynamic => |s| {
                    @memcpy(result[pos..][0..s.len], s);
                    pos += s.len;
                },
                .integer => |n| {
                    const written = std.fmt.printInt(result[pos..], n, 10, .lower, .{});
                    pos += written;
                },
                .float => |f| {
                    const written = try std.fmt.float.render(result[pos..], f, .{});
                    pos += written.len;
                },
            }
        }

        // Shrink to actual size
        if (pos < result.len) {
            return self.allocator.realloc(result, pos) catch result[0..pos];
        }
        return result[0..pos];
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "BufferedOutput basic writes" {
    const allocator = std.testing.allocator;

    var output = std.ArrayList(u8).empty;
    defer output.deinit(allocator);

    var buf = BufferedOutput.init(allocator, &output);

    try buf.write("Hello, ");
    try buf.write("World!");
    try buf.flush();

    try std.testing.expectEqualStrings("Hello, World!", output.items);
}

test "BufferedOutput writeInt" {
    const allocator = std.testing.allocator;

    var output = std.ArrayList(u8).empty;
    defer output.deinit(allocator);

    var buf = BufferedOutput.init(allocator, &output);

    try buf.write("Value: ");
    try buf.writeInt(42);
    try buf.flush();

    try std.testing.expectEqualStrings("Value: 42", output.items);
}

test "BufferedOutput large write" {
    const allocator = std.testing.allocator;

    var output = std.ArrayList(u8).empty;
    defer output.deinit(allocator);

    var buf = BufferedOutput.init(allocator, &output);

    // Write more than buffer size
    const large: [5000]u8 = @splat('x');
    try buf.write(&large);
    try buf.flush();

    try std.testing.expectEqual(@as(usize, 5000), output.items.len);
}

test "OutputBuilder segments" {
    const allocator = std.testing.allocator;

    var builder = OutputBuilder.init(allocator, 4);
    defer builder.deinit();

    try builder.appendStatic("Count: ");
    try builder.appendInt(123);
    try builder.appendStatic(" items");

    const result = try builder.finalize();
    defer allocator.free(result);

    try std.testing.expectEqualStrings("Count: 123 items", result);
}
