//! Shared HTML escaping with an explicit slash policy.
const std = @import("std");

/// Reports whether `input` holds any byte `escapeOwned` would replace.
///
/// Lets a caller skip the allocation when the text is already safe.
///
/// - `input`: Text to scan.
/// - `escape_slash`: Whether `/` counts as needing escape.
/// - Returns: True when at least one of `&`, `<`, `>`, `"`, `'` (and `/` under `escape_slash`) occurs.
pub fn needsEscaping(input: []const u8, escape_slash: bool) bool {
    for (input) |byte| {
        switch (byte) {
            '&', '<', '>', '"', '\'' => return true,
            '/' => if (escape_slash) return true,
            else => {},
        }
    }
    return false;
}

/// Escapes `input` for HTML text and attribute contexts.
///
/// `&`, `<`, `>`, `"` become named entities, `'` becomes `&#x27;`, and `/` becomes
/// `&#x2F;` when `escape_slash` is set. The output is sized in one pass before writing.
///
/// - `allocator`: Allocator the escaped copy is drawn from.
/// - `input`: Text to escape; borrowed.
/// - `escape_slash`: Whether `/` is escaped as well.
/// - Returns: A new escaped slice owned by the caller, even when nothing needed escaping;
///   fails with `error.Overflow` when the escaped length would exceed `usize`, or on allocation.
pub fn escapeOwned(allocator: std.mem.Allocator, input: []const u8, escape_slash: bool) ![]u8 {
    var capacity = input.len;
    for (input) |byte| {
        capacity = try std.math.add(usize, capacity, switch (byte) {
            '&' => 4,
            '<', '>' => 3,
            '"' => 5,
            '\'' => 5,
            '/' => if (escape_slash) 5 else 0,
            else => 0,
        });
    }

    var output = std.ArrayList(u8).empty;
    errdefer output.deinit(allocator);
    try output.ensureTotalCapacity(allocator, capacity);
    for (input) |byte| {
        const replacement: ?[]const u8 = switch (byte) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#x27;",
            '/' => if (escape_slash) "&#x2F;" else null,
            else => null,
        };
        if (replacement) |escaped| output.appendSliceAssumeCapacity(escaped) else output.appendAssumeCapacity(byte);
    }
    return output.toOwnedSlice(allocator);
}
