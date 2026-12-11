//! Utility Functions and Performance Optimizations
//!
//! This module provides utility functions, data structures, and performance optimizations
//! used throughout the Jinja template engine.
//!
//! # Performance Utilities
//!
//! - `RenderArena` - Arena allocator for temporary rendering allocations
//! - `FixedTempBuffer` - Fixed-size stack buffer for small allocations
//! - `SmallString` - Small string optimization (stack allocation for short strings)
//! - `StringPool` - String interning for deduplication
//! - `fastIntToString` - Optimized integer-to-string conversion
//! - `fastBoolToString` - Zero-allocation boolean-to-string conversion
//!
//! # String Utilities
//!
//! - `escapeString` - Escape special characters in strings
//! - `unescapeString` - Unescape string literals
//! - `normalizeNewlines` - Normalize newline sequences
//!
//! # Helper Types
//!
//! - `PassArg` - What extra argument to pass to filters/tests (context, environment, etc.)
//! - `LRUCache` - Generic LRU (Least Recently Used) cache
//!
//! # Example
//!
//! ```zig
//! // Use arena allocator for temporary allocations
//! var arena = jinja.utils.RenderArena.init(allocator);
//! defer arena.deinit();
//!
//! const temp_str = try arena.allocator().dupe(u8, "temporary");
//! // All arena allocations freed at once in deinit
//! ```

const std = @import("std");
const value_mod = @import("value.zig");
const localtime = @import("localtime.zig");
const time = @import("time.zig");
const environment_mod = @import("environment.zig");

/// Re-export Value type for convenience
pub const Value = value_mod.Value;

// ============================================================================
// Performance Optimization Utilities
// ============================================================================

/// Longest string `SmallString` stores inline rather than on the heap.
pub const SMALL_STRING_SIZE = 64;

/// String copy that lives inline when it fits in `SMALL_STRING_SIZE` bytes and on
/// the heap otherwise.
pub const SmallString = struct {
    /// Inline storage, valid up to `len` when `overflow` is null.
    buffer: [SMALL_STRING_SIZE]u8,
    /// Length of the string, wherever it lives.
    len: usize,
    /// Owned heap copy for strings longer than `SMALL_STRING_SIZE`; null when inline.
    overflow: ?[]const u8,
    /// Allocator `overflow` is drawn from.
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Copies `str`, inline when it fits and to the heap otherwise.
    ///
    /// - `allocator`: Allocator a heap copy is drawn from.
    /// - `str`: Content to copy; borrowed.
    /// - Returns: The copy; release it with `deinit`. Fails only on allocation, which
    ///   only a string longer than `SMALL_STRING_SIZE` needs.
    pub fn init(allocator: std.mem.Allocator, str: []const u8) !Self {
        if (str.len <= SMALL_STRING_SIZE) {
            var result = Self{
                .buffer = undefined,
                .len = str.len,
                .overflow = null,
                .allocator = allocator,
            };
            @memcpy(result.buffer[0..str.len], str);
            return result;
        } else {
            return Self{
                .buffer = undefined,
                .len = str.len,
                .overflow = try allocator.dupe(u8, str),
                .allocator = allocator,
            };
        }
    }

    /// Exposes the stored content.
    ///
    /// - Returns: The content, borrowed; an inline string's view points into this
    ///   value and moves with it.
    pub inline fn slice(self: *const Self) []const u8 {
        if (self.overflow) |s| {
            return s;
        }
        return self.buffer[0..self.len];
    }

    /// Frees the heap copy, if any.
    pub fn deinit(self: *Self) void {
        if (self.overflow) |s| {
            self.allocator.free(s);
            self.overflow = null;
        }
    }
};

/// Arena for temporary render allocations that are all freed at once.
///
/// Distinct from `render_arena.zig`'s thread-local arena, which the engine's render
/// path actually uses.
pub const RenderArena = struct {
    /// Arena every allocation is drawn from.
    arena: std.heap.ArenaAllocator,

    const Self = @This();

    /// Creates an empty arena over `backing_allocator`.
    ///
    /// - `backing_allocator`: Allocator the arena's pages come from.
    /// - Returns: The arena; release it with `deinit`.
    pub fn init(backing_allocator: std.mem.Allocator) Self {
        return Self{
            .arena = std.heap.ArenaAllocator.init(backing_allocator),
        };
    }

    /// Exposes the arena as an allocator.
    ///
    /// - Returns: An allocator whose frees are deferred to `reset` or `deinit`.
    pub inline fn allocator(self: *Self) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// Frees every allocation at once, keeping the pages for reuse.
    pub fn reset(self: *Self) void {
        _ = self.arena.reset(.retain_capacity);
    }

    /// Returns every page to the backing allocator.
    pub fn deinit(self: *Self) void {
        self.arena.deinit();
    }
};

/// Allocator over a 4 KiB inline buffer, for temporaries of known small size.
pub const FixedTempBuffer = struct {
    /// Inline storage the allocator hands out.
    buffer: [4096]u8,
    /// Bump allocator over `buffer`.
    fba: std.heap.FixedBufferAllocator,

    const Self = @This();

    /// Creates the buffer with its allocator pointed at `buffer`.
    ///
    /// The allocator records the address of `buffer` in this function's frame, so
    /// the returned copy's `fba` does not point at the copy's own `buffer`.
    ///
    /// - Returns: The buffer by value.
    pub fn init() Self {
        var result = Self{
            .buffer = undefined,
            .fba = undefined,
        };
        result.fba = std.heap.FixedBufferAllocator.init(&result.buffer);
        return result;
    }

    /// Exposes the buffer as an allocator.
    ///
    /// - Returns: An allocator that fails with `error.OutOfMemory` once the 4 KiB are used.
    pub inline fn allocator(self: *Self) std.mem.Allocator {
        return self.fba.allocator();
    }

    /// Frees every allocation at once.
    pub fn reset(self: *Self) void {
        self.fba.reset();
    }
};

/// Interning pool that shares one copy of each distinct string.
///
/// Distinct from `string_pool.zig`'s index-based `StringPool`.
pub const StringPool = struct {
    /// Interned copies, keyed and valued by the same owned slice.
    strings: std.StringHashMap([]const u8),
    /// Allocator the copies and table are drawn from.
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Creates an empty pool.
    ///
    /// - `allocator`: Allocator the copies and table are drawn from.
    /// - Returns: The pool; release it with `deinit`.
    pub fn init(allocator: std.mem.Allocator) Self {
        return Self{
            .strings = std.StringHashMap([]const u8).init(allocator),
            .allocator = allocator,
        };
    }

    /// Interns `str`, returning the existing copy when one is held.
    ///
    /// - `str`: Content to intern; borrowed.
    /// - Returns: The pooled copy, borrowed from the pool until `deinit`; fails only on allocation.
    pub fn intern(self: *Self, str: []const u8) ![]const u8 {
        if (self.strings.get(str)) |existing| {
            return existing;
        }
        const copy = try self.allocator.dupe(u8, str);
        try self.strings.put(copy, copy);
        return copy;
    }

    /// Frees every interned copy and the table.
    pub fn deinit(self: *Self) void {
        var iter = self.strings.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.strings.deinit();
    }
};

/// Applies a chain of filters with intermediates in an arena.
///
/// Only the final result is copied out, which reduces allocation overhead for
/// chained filters like `{{ value | upper | trim | escape }}`.
pub const FilterChainExecutor = struct {
    /// Arena intermediate values are drawn from; reset after each successful chain.
    arena: std.heap.ArenaAllocator,
    /// Allocator the final result is copied into.
    backing_allocator: std.mem.Allocator,

    const Self = @This();

    /// Creates an executor over `backing_allocator`.
    ///
    /// - `backing_allocator`: Allocator for the arena's pages and the final results.
    /// - Returns: The executor; release it with `deinit`.
    pub fn init(backing_allocator: std.mem.Allocator) Self {
        return Self{
            .arena = std.heap.ArenaAllocator.init(backing_allocator),
            .backing_allocator = backing_allocator,
        };
    }

    /// Applies argument-less filters to `initial_value` in order.
    ///
    /// Intermediate results are allocated in the arena and freed all at once; the
    /// final result is cloned to the backing allocator for caller ownership. An
    /// async filter's async variant runs when `env.enable_async` is set.
    ///
    /// - `env`: Environment providing `getFilter` and `enable_async`.
    /// - `initial_value`: Input to the first filter; borrowed and deep-copied.
    /// - `filter_names`: Filter names, applied first to last.
    /// - `ctx`: Render context passed through to every filter.
    /// - Returns: The final value, owned by the caller; fails with
    ///   `error.FilterNotFound` for an unregistered name, or with any filter's error.
    pub fn execute(self: *Self, env: anytype, initial_value: Value, filter_names: []const []const u8, ctx: ?*anyopaque) !Value {
        const arena_alloc = self.arena.allocator();
        var current = try initial_value.deepCopy(arena_alloc);

        // Apply each filter in the chain
        for (filter_names) |name| {
            const filter = env.getFilter(name) orelse {
                return error.FilterNotFound;
            };

            // Check if async should be used
            const use_async = env.enable_async and filter.is_async;

            // Apply filter using arena allocator for intermediates
            const empty_args: []Value = &.{};
            const result = if (use_async) blk: {
                if (filter.async_func) |async_func| {
                    break :blk try async_func(arena_alloc, current, empty_args, ctx, env);
                } else {
                    break :blk try filter.func(arena_alloc, current, empty_args, ctx, env);
                }
            } else try filter.func(arena_alloc, current, empty_args, ctx, env);

            // Don't deinit current - arena will handle it
            current = result;
        }

        // Clone final result to backing allocator for caller ownership
        const final_result = try current.deepCopy(self.backing_allocator);

        // Reset arena for reuse (keeps capacity)
        _ = self.arena.reset(.retain_capacity);

        return final_result;
    }

    /// Applies filters with positional arguments (e.g. `truncate(30)`) to `initial_value` in order.
    ///
    /// Same allocation and async behaviour as `execute`.
    ///
    /// - `env`: Environment providing `getFilter` and `enable_async`.
    /// - `initial_value`: Input to the first filter; borrowed and deep-copied.
    /// - `filter_calls`: Filter names with their arguments, applied first to last.
    /// - `ctx`: Render context passed through to every filter.
    /// - Returns: The final value, owned by the caller; fails with
    ///   `error.FilterNotFound` for an unregistered name, or with any filter's error.
    pub fn executeWithArgs(self: *Self, env: anytype, initial_value: Value, filter_calls: []const FilterCall, ctx: ?*anyopaque) !Value {
        const arena_alloc = self.arena.allocator();
        var current = try initial_value.deepCopy(arena_alloc);

        // Apply each filter in the chain
        for (filter_calls) |call| {
            const filter = env.getFilter(call.name) orelse {
                return error.FilterNotFound;
            };

            // Check if async should be used
            const use_async = env.enable_async and filter.is_async;

            // Apply filter using arena allocator for intermediates
            const result = if (use_async) blk: {
                if (filter.async_func) |async_func| {
                    break :blk try async_func(arena_alloc, current, call.args, ctx, env);
                } else {
                    break :blk try filter.func(arena_alloc, current, call.args, ctx, env);
                }
            } else try filter.func(arena_alloc, current, call.args, ctx, env);

            // Don't deinit current - arena will handle it
            current = result;
        }

        // Clone final result to backing allocator for caller ownership
        const final_result = try current.deepCopy(self.backing_allocator);

        // Reset arena for reuse (keeps capacity)
        _ = self.arena.reset(.retain_capacity);

        return final_result;
    }

    /// Frees the arena and everything still in it.
    pub fn deinit(self: *Self) void {
        self.arena.deinit();
    }
};

/// One filter application in a chain run by `FilterChainExecutor.executeWithArgs`.
pub const FilterCall = struct {
    /// Registered filter name.
    name: []const u8,
    /// Positional arguments passed to the filter; borrowed.
    args: []Value,
};

// ============================================================================
// Inlined Hot Path Functions
// ============================================================================

/// Compares two strings byte for byte.
///
/// - `a`: First string.
/// - `b`: Second string.
/// - Returns: True when both have the same length and bytes.
pub inline fn fastStringEqual(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Formats `n` in decimal.
///
/// Uses a lookup table for 0..99 and `print` otherwise; both paths allocate.
///
/// - `allocator`: Allocator the string is drawn from.
/// - `n`: Integer to format.
/// - Returns: The decimal text, owned by the caller; fails only on allocation.
pub inline fn fastIntToString(allocator: std.mem.Allocator, n: i64) ![]const u8 {
    // Use lookup table for small positive integers (0-99)
    if (n >= 0 and n < 100) {
        const small_ints = [_][]const u8{
            "0",  "1",  "2",  "3",  "4",  "5",  "6",  "7",  "8",  "9",
            "10", "11", "12", "13", "14", "15", "16", "17", "18", "19",
            "20", "21", "22", "23", "24", "25", "26", "27", "28", "29",
            "30", "31", "32", "33", "34", "35", "36", "37", "38", "39",
            "40", "41", "42", "43", "44", "45", "46", "47", "48", "49",
            "50", "51", "52", "53", "54", "55", "56", "57", "58", "59",
            "60", "61", "62", "63", "64", "65", "66", "67", "68", "69",
            "70", "71", "72", "73", "74", "75", "76", "77", "78", "79",
            "80", "81", "82", "83", "84", "85", "86", "87", "88", "89",
            "90", "91", "92", "93", "94", "95", "96", "97", "98", "99",
        };
        return allocator.dupe(u8, small_ints[@intCast(n)]);
    }
    return allocator.print("{d}", .{n});
}

/// Writes a boolean as Python does, without allocating.
///
/// - `b`: Truth value.
/// - Returns: Static `"True"` or `"False"`.
pub inline fn fastBoolToString(b: bool) []const u8 {
    return if (b) "True" else "False";
}

/// What extra argument a filter or test receives; see `pass_arg.zig`.
pub const PassArg = @import("pass_arg.zig").PassArg;

/// Marker for code that should not appear in tracebacks.
///
/// Nothing consults it: `isInternal` answers false for every type.
pub const InternalCode = struct {
    /// Mark a function as internal (for traceback filtering).
    pub const mark = struct {
        /// Flag the marker carries.
        pub const internal = true;
    };

    /// Reports whether `T` should be treated as internal for traceback filtering.
    ///
    /// Zig cannot tag functions the way Python decorators do, so this is a stub.
    ///
    /// - `T`: Type to classify; ignored.
    /// - Returns: Always false.
    pub fn isInternal(comptime T: type) bool {
        _ = T;
        // In Zig, we can't mark functions at runtime like Python decorators
        // Instead, we'll use a naming convention or explicit flag
        return false;
    }
};

/// Cycles through a fixed list of values, wrapping at the end.
///
/// The `cycler()` template global builds a dict instead; this is the Zig-side form.
pub const Cycler = struct {
    /// Owned deep copies of the values, in cycle order.
    values: std.ArrayList(Value),
    /// Position of the value `next` returns next.
    index: usize,
    /// Allocator the copies and the list are drawn from.
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Creates a cycler over deep copies of `values`.
    ///
    /// - `allocator`: Allocator the copies are drawn from.
    /// - `values`: Values to cycle; borrowed and deep-copied.
    /// - Returns: The cycler, positioned at the first value; release it with `deinit`.
    ///   Fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, values: []const Value) !Self {
        // Use same pattern as bytecode.zig - create ArrayList directly
        var cycler = Self{
            .values = undefined,
            .index = 0,
            .allocator = allocator,
        };
        // Zig 0.15: Initialize as empty, allocator passed to methods
        cycler.values = std.ArrayList(Value).empty;

        for (values) |val| {
            // Deep copy values to avoid ownership issues
            const copied_val = try val.deepCopy(allocator);
            try cycler.values.append(allocator, copied_val);
        }

        return cycler;
    }

    /// Frees every held value and the list.
    pub fn deinit(self: *Self) void {
        for (self.values.items) |*val| {
            val.deinit(self.allocator);
        }
        self.values.deinit(self.allocator);
    }

    /// Returns the current value and advances, wrapping after the last.
    ///
    /// - Returns: A deep copy owned by the caller; null when the cycler is empty or
    ///   the copy fails to allocate.
    pub fn next(self: *Self) Value {
        if (self.values.items.len == 0) {
            return Value{ .null = {} };
        }

        const val = self.values.items[self.index];
        self.index = (self.index + 1) % self.values.items.len;

        // Return a deep copy
        return val.deepCopy(self.allocator) catch Value{ .null = {} };
    }

    /// Rewinds to the first value.
    pub fn reset(self: *Self) void {
        self.index = 0;
    }
};

/// Joins values with a fixed separator.
///
/// The `joiner()` template global builds a dict instead; this is the Zig-side form.
pub const Joiner = struct {
    /// Owned copy of the separator.
    separator: []const u8,
    /// Allocator the separator and joined strings are drawn from.
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Creates a joiner with its own copy of `separator`.
    ///
    /// - `allocator`: Allocator the separator copy and results are drawn from.
    /// - `separator`: Text written between values; borrowed and copied.
    /// - Returns: The joiner; release it with `deinit`. Fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, separator: []const u8) !Self {
        return Self{
            .separator = try allocator.dupe(u8, separator),
            .allocator = allocator,
        };
    }

    /// Frees the separator copy.
    pub fn deinit(self: *Self) void {
        self.allocator.free(self.separator);
    }

    /// Joins the string forms of `values` with the separator.
    ///
    /// - `values`: Values to join; borrowed.
    /// - Returns: The joined text, owned by the caller and freed with the joiner's
    ///   allocator; fails when a value has no string form, or on allocation.
    pub fn join(self: *Self, values: []const Value) ![]const u8 {
        if (values.len == 0) {
            return try self.allocator.dupe(u8, "");
        }

        var result = std.ArrayList(u8).empty;
        defer result.deinit(self.allocator);

        for (values, 0..) |val, i| {
            if (i > 0) {
                try result.appendSlice(self.allocator, self.separator);
            }

            const str = try val.toString(self.allocator);
            defer self.allocator.free(str);
            try result.appendSlice(self.allocator, str);
        }

        return try result.toOwnedSlice(self.allocator);
    }
};

/// Mutable bag of named values.
///
/// The `namespace()` template global builds a dict instead; this is the Zig-side form.
pub const Namespace = struct {
    /// Owned keys mapped to owned values.
    vars: std.StringHashMap(Value),
    /// Allocator keys, values and `toDict` results are drawn from.
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Creates an empty namespace.
    ///
    /// - `allocator`: Allocator keys and values are drawn from.
    /// - Returns: The namespace; release it with `deinit`.
    pub fn init(allocator: std.mem.Allocator) Self {
        return Self{
            .vars = std.StringHashMap(Value).init(allocator),
            .allocator = allocator,
        };
    }

    /// Frees every key and value and the table.
    pub fn deinit(self: *Self) void {
        var iter = self.vars.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(self.allocator);
        }
        self.vars.deinit();
    }

    /// Binds `name` to `value`, freeing any value it replaces.
    ///
    /// An existing key is reused rather than copied again.
    ///
    /// - `name`: Variable name; borrowed and copied when new.
    /// - `value`: Value to store; ownership passes to the namespace.
    /// - Returns: Nothing; fails only on allocation, leaving `value` with the caller.
    pub inline fn set(self: *Self, name: []const u8, value: Value) !void {
        // Check if key already exists to avoid unnecessary duplication
        if (self.vars.getEntry(name)) |entry| {
            // Key already exists, just update value
            entry.value_ptr.*.deinit(self.allocator);
            entry.value_ptr.* = value;
        } else {
            // New key, duplicate it
            const name_copy = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(name_copy);
            try self.vars.put(name_copy, value);
        }
    }

    /// Looks up a variable.
    ///
    /// - `name`: Variable name.
    /// - Returns: The value, borrowed from the namespace; null when unbound.
    pub fn get(self: *Self, name: []const u8) ?Value {
        return self.vars.get(name);
    }

    /// Copies the namespace into a new dict value.
    ///
    /// - Returns: A `.dict` holding deep copies, owned by the caller; fails only on allocation.
    pub fn toDict(self: *Self) !Value {
        const Dict = value_mod.Dict;
        const dict = try self.allocator.create(Dict);
        dict.* = Dict.init(self.allocator);
        // `Dict.deinit` destroys the node too
        errdefer dict.deinit(self.allocator);

        var iter = self.vars.iterator();
        while (iter.next()) |entry| {
            // dict.set() will duplicate the key, so we don't need to do it here
            // Deep copy the value to avoid ownership issues
            try setOwned(self.allocator, dict, entry.key_ptr.*, try entry.value_ptr.*.deepCopy(self.allocator));
        }

        return Value{ .dict = dict };
    }
};

// ============================================================================
// Global Functions (Jinja2 parity: range, dict, lipsum, cycler, joiner, namespace)
// ============================================================================

/// Errors the template globals in this file can return.
pub const GlobalError = std.mem.Allocator.Error || error{
    RuntimeError,
    UndefinedError,
    InvalidArgument,
    TypeError,
    NotCallable,
};

/// Implements the `range([start,] stop[, step])` template global.
///
/// Builds a list containing an arithmetic progression of integers:
/// `range(stop)` is `[0, 1, ..., stop-1]`, `range(start, stop)` is
/// `[start, ..., stop-1]`, and `range(start, stop, step)` is
/// `[start, start+step, ...]` up to but excluding `stop`. Float arguments are
/// truncated to integers.
///
/// - `allocator`: Allocator the list is drawn from.
/// - `args`: One to three integer or float arguments.
/// - `ctx`: Render context; ignored.
/// - `env`: Environment; ignored.
/// - Returns: An owned `.list` of integers; fails with `error.InvalidArgument` for
///   no or more than three arguments or a zero step, `error.TypeError` for a
///   non-numeric argument, or on allocation.
pub fn rangeGlobal(allocator: std.mem.Allocator, args: []Value, ctx: ?*anyopaque, env: ?*anyopaque) GlobalError!Value {
    _ = ctx;
    _ = env;

    if (args.len == 0 or args.len > 3) {
        return error.InvalidArgument;
    }

    var start: i64 = 0;
    var stop: i64 = 0;
    var step: i64 = 1;

    // Parse arguments based on count
    switch (args.len) {
        1 => {
            // range(stop)
            stop = switch (args[0]) {
                .integer => |i| i,
                .float => |f| value_mod.floatToInt(f),
                else => return error.TypeError,
            };
        },
        2 => {
            // range(start, stop)
            start = switch (args[0]) {
                .integer => |i| i,
                .float => |f| value_mod.floatToInt(f),
                else => return error.TypeError,
            };
            stop = switch (args[1]) {
                .integer => |i| i,
                .float => |f| value_mod.floatToInt(f),
                else => return error.TypeError,
            };
        },
        3 => {
            // range(start, stop, step)
            start = switch (args[0]) {
                .integer => |i| i,
                .float => |f| value_mod.floatToInt(f),
                else => return error.TypeError,
            };
            stop = switch (args[1]) {
                .integer => |i| i,
                .float => |f| value_mod.floatToInt(f),
                else => return error.TypeError,
            };
            step = switch (args[2]) {
                .integer => |i| i,
                .float => |f| value_mod.floatToInt(f),
                else => return error.TypeError,
            };
            // Step cannot be zero
            if (step == 0) {
                return error.InvalidArgument;
            }
        },
        else => return error.InvalidArgument,
    }

    // Create result list
    const list = try allocator.create(value_mod.List);
    errdefer allocator.destroy(list);
    list.* = value_mod.List.init(allocator);
    errdefer list.deinit(allocator);

    // Generate integers
    var current = start;
    if (step > 0) {
        while (current < stop) : (current += step) {
            try list.append(Value{ .integer = current });
        }
    } else {
        // Negative step
        while (current > stop) : (current += step) {
            try list.append(Value{ .integer = current });
        }
    }

    return Value{ .list = list };
}

/// Implements the `dict(...)` template global: `dict(foo='bar')`,
/// `dict(existing, foo='bar')`, `dict([['k', v], ...], foo='bar')`.
///
/// As llama.cpp's `toobject` builds it (value.cpp:380 @1579b0254): a first
/// positional mapping is copied, a first positional list of pairs inserted
/// pair by pair, then the keyword arguments, a key already present replaced
/// where it stands. Any other positional argument raises, as does a pair
/// that is not a list of two.
///
/// - `allocator`: Allocator the dict and its copies are drawn from.
/// - `args`: Positional arguments, then the keyword arguments as one dict
///   flagged `is_kwargs`; borrowed.
/// - `ctx`: Render context; ignored.
/// - `env`: Environment; ignored.
/// - Returns: An owned `.dict`; fails with `error.RuntimeError` on an argument
///   llama.cpp rejects.
pub fn dictGlobal(allocator: std.mem.Allocator, args: []Value, ctx: ?*anyopaque, env: ?*anyopaque) GlobalError!Value {
    _ = ctx;
    _ = env;

    const dict = try allocator.create(value_mod.Dict);
    dict.* = value_mod.Dict.init(allocator);
    // `Dict.deinit` destroys the node too
    errdefer dict.deinit(allocator);
    try fillMapping(allocator, dict, args);
    return Value{ .dict = dict };
}

/// Binds `val` at `key` in `dict`, which owns it from then on; when binding
/// fails, `val` is freed, so the caller never holds a value it cannot tell
/// whether it still owns.
///
/// - `allocator`: Allocator `val` was drawn from.
/// - `dict`: The mapping bound into.
/// - `key`: The key; borrowed and copied when new.
/// - `val`: The value; owned by `dict` on success, freed on failure.
fn setOwned(allocator: std.mem.Allocator, dict: *value_mod.Dict, key: []const u8, val: Value) GlobalError!void {
    dict.set(key, val) catch |err| {
        val.deinit(allocator);
        return err;
    };
}

/// Fills `dict` from a `dict()` or `namespace()` call's arguments, as
/// llama.cpp's `toobject` does (value.cpp:380 @1579b0254). See `dictGlobal`.
///
/// - `allocator`: Allocator the copied keys and values are drawn from.
/// - `dict`: The mapping to fill.
/// - `args`: The call's arguments, keywords last as one dict flagged
///   `is_kwargs`; borrowed.
fn fillMapping(allocator: std.mem.Allocator, dict: *value_mod.Dict, args: []const Value) GlobalError!void {
    var iter_first = false;
    if (args.len > 0 and !(args[0] == .dict and args[0].dict.is_kwargs)) switch (args[0]) {
        .list => |list| {
            iter_first = true;
            for (list.items.items) |pair| {
                if (pair != .list or pair.list.items.items.len != 2) return error.RuntimeError;
                try setMappingEntry(allocator, dict, pair.list.items.items[0], pair.list.items.items[1]);
            }
        },
        .dict => |src| {
            iter_first = true;
            try copyMappingEntries(allocator, dict, src);
        },
        else => {},
    };
    for (args) |arg| {
        if (arg == .dict and arg.dict.is_kwargs) {
            try copyMappingEntries(allocator, dict, arg.dict);
        } else if (!iter_first) {
            return error.RuntimeError;
        }
        iter_first = false;
    }
}

/// Copies every entry of `src` into `dict`, deep, keeping integer and float
/// keys what they were written as.
///
/// - `allocator`: Allocator the copied values are drawn from.
/// - `dict`: The mapping copied into.
/// - `src`: The mapping copied from; borrowed.
fn copyMappingEntries(allocator: std.mem.Allocator, dict: *value_mod.Dict, src: *const value_mod.Dict) GlobalError!void {
    var iter = src.map.iterator();
    while (iter.next()) |entry| {
        try setOwned(allocator, dict, entry.key_ptr.*, try entry.value_ptr.*.deepCopy(allocator));
        if (src.intKey(entry.key_ptr.*)) |i| try dict.setIntKey(entry.key_ptr.*, i);
        if (src.floatKey(entry.key_ptr.*)) |f| try dict.setFloatKey(entry.key_ptr.*, f);
    }
}

/// Binds one `[key, value]` pair of `dict([...])`: a string key as itself,
/// an integer as its text remembered as an integer, anything else as its
/// text.
///
/// - `allocator`: Allocator the key's text and the value's copy are drawn from.
/// - `dict`: The mapping bound into.
/// - `key`: The pair's key; borrowed.
/// - `val`: The pair's value; borrowed and copied deep.
fn setMappingEntry(allocator: std.mem.Allocator, dict: *value_mod.Dict, key: Value, val: Value) GlobalError!void {
    const text: []const u8 = switch (key) {
        .string => |k| k,
        .integer => |i| try std.fmt.allocPrint(allocator, "{d}", .{i}),
        else => key.toString(allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.RuntimeError,
        },
    };
    defer if (key != .string) allocator.free(text);
    try setOwned(allocator, dict, text, try val.deepCopy(allocator));
    if (key == .integer) try dict.setIntKey(text, key.integer);
}

/// Implements the `lipsum(n=5, html=True, min=20, max=100)` template global.
///
/// Generates lorem ipsum text for layout testing, read positionally:
/// `n` paragraphs (default 5), wrapped in `<p>` when `html` (default true).
/// Every paragraph has the same, deterministic `(min + max) / 2` words
/// (defaults 20 and 100). An argument of the wrong type, or a non-positive
/// count, takes its default.
///
/// - `allocator`: Allocator the text is drawn from.
/// - `args`: Up to four positional arguments: `n`, `html`, `min`, `max`.
/// - `ctx`: Render context; ignored.
/// - `env`: Environment; ignored.
/// - Returns: An owned `.string`; fails only on allocation.
pub fn lipsumGlobal(allocator: std.mem.Allocator, args: []Value, ctx: ?*anyopaque, env: ?*anyopaque) GlobalError!Value {
    _ = ctx;
    _ = env;

    // Parse arguments with defaults
    var n: usize = 5;
    var html: bool = true;
    var min_words: usize = 20;
    var max_words: usize = 100;

    if (args.len > 0) {
        n = switch (args[0]) {
            .integer => |i| if (i > 0) @intCast(i) else 5,
            else => 5,
        };
    }
    if (args.len > 1) {
        html = switch (args[1]) {
            .boolean => |b| b,
            else => true,
        };
    }
    if (args.len > 2) {
        min_words = switch (args[2]) {
            .integer => |i| if (i > 0) @intCast(i) else 20,
            else => 20,
        };
    }
    if (args.len > 3) {
        max_words = switch (args[3]) {
            .integer => |i| if (i > 0) @intCast(i) else 100,
            else => 100,
        };
    }

    // Generate lorem ipsum text
    var result = std.ArrayList(u8).empty;
    defer result.deinit(allocator);

    const avg_words = (min_words + max_words) / 2;

    for (0..n) |i| {
        if (html) {
            try result.appendSlice(allocator, "<p>");
        }

        const paragraph = try generateLoremIpsum(allocator, avg_words);
        defer allocator.free(paragraph);
        try result.appendSlice(allocator, paragraph);

        if (html) {
            try result.appendSlice(allocator, "</p>");
        }

        if (i < n - 1) {
            try result.appendSlice(allocator, if (html) "\n" else "\n\n");
        }
    }

    const output = try result.toOwnedSlice(allocator);
    return Value{ .string = output };
}

/// Generates `words` words of lorem ipsum, cycling the vocabulary deterministically.
///
/// - `allocator`: Allocator the text is drawn from.
/// - `words`: Number of space-separated words.
/// - Returns: The text, owned by the caller; empty for zero words. Fails only on allocation.
pub fn generateLoremIpsum(allocator: std.mem.Allocator, words: usize) ![]const u8 {
    const lorem_words = [_][]const u8{
        "lorem",      "ipsum",        "dolor",   "sit",     "amet",      "consectetur",
        "adipiscing", "elit",         "sed",     "do",      "eiusmod",   "tempor",
        "incididunt", "ut",           "labore",  "et",      "dolore",    "magna",
        "aliqua",     "enim",         "ad",      "minim",   "veniam",    "quis",
        "nostrud",    "exercitation", "ullamco", "laboris", "nisi",      "ut",
        "aliquip",    "ex",           "ea",      "commodo", "consequat",
    };

    var result = std.ArrayList(u8).empty;
    defer result.deinit(allocator);
    var output_size: usize = if (words > 0) words - 1 else 0;
    for (0..words) |index| output_size += lorem_words[index % lorem_words.len].len;
    try result.ensureTotalCapacity(allocator, output_size);

    for (0..words) |i| {
        if (i > 0) {
            result.appendAssumeCapacity(' ');
        }
        const word = lorem_words[i % lorem_words.len];
        result.appendSliceAssumeCapacity(word);
    }

    return try result.toOwnedSlice(allocator);
}

/// Implements the `raise_exception(message)` template global, which always fails.
///
/// This is commonly used in chat templates to validate template inputs. The
/// message is not kept.
///
/// Example:
///   {{ raise_exception("Invalid input: messages must alternate") }}
///
/// This is the global function available in Jinja templates as `raise_exception()`.
/// Note: This is not a standard Jinja2 function, but is commonly used in
/// HuggingFace chat templates for validation.
///
/// - `allocator`: Ignored.
/// - `args`: The message; ignored.
/// - `ctx`: Render context; ignored.
/// - `env`: Environment; ignored.
/// - Returns: Never a value; always fails with `error.RuntimeError`.
pub fn raiseExceptionGlobal(allocator: std.mem.Allocator, args: []Value, ctx: ?*anyopaque, env: ?*anyopaque) GlobalError!Value {
    _ = ctx;
    _ = env;
    _ = allocator;

    // Get error message from first argument
    if (args.len == 0) {
        return error.RuntimeError;
    }

    // The message can be used for debugging, but we always return RuntimeError
    // In a more sophisticated implementation, we could store the message
    // in the error context for better error reporting
    return error.RuntimeError;
}

/// Implements the `cycler(*items)` template global.
///
/// Builds a dict tagged `_type: "cycler"` holding deep copies of the items in
/// `_items` and the position in `_pos`. Nothing in the engine reads those fields
/// yet, so `.next()` and `.reset()` are not implemented and the example below
/// describes Jinja2, not this engine.
///
/// Example:
///   {% set row_class = cycler("odd", "even") %}
///   {{ row_class.next() }}  -> "odd"
///   {{ row_class.next() }}  -> "even"
///   {{ row_class.next() }}  -> "odd"
///
/// - `allocator`: Allocator the dict and copies are drawn from.
/// - `args`: Items to cycle through; borrowed and deep-copied.
/// - `ctx`: Render context; ignored.
/// - `env`: Environment; ignored.
/// - Returns: An owned `.dict`; fails with `error.InvalidArgument` when `args` is
///   empty, or on allocation.
pub fn cyclerGlobal(allocator: std.mem.Allocator, args: []Value, ctx: ?*anyopaque, env: ?*anyopaque) GlobalError!Value {
    _ = ctx;
    _ = env;

    if (args.len == 0) {
        return error.InvalidArgument;
    }

    // Create a dict to represent the cycler object
    // This will have 'items', 'pos', and methods as attributes
    const dict = try allocator.create(value_mod.Dict);
    dict.* = value_mod.Dict.init(allocator);
    // `Dict.deinit` destroys the node too
    errdefer dict.deinit(allocator);

    // Store items as a list
    const items_list = try allocator.create(value_mod.List);
    items_list.* = value_mod.List.init(allocator);
    const items = Value{ .list = items_list };
    {
        // the dict owns the list once `setOwned` takes it
        errdefer items.deinit(allocator);
        for (args) |arg| {
            const copied = try arg.deepCopy(allocator);
            items_list.append(copied) catch |err| {
                copied.deinit(allocator);
                return err;
            };
        }
    }

    try setOwned(allocator, dict, "_items", items);
    try setOwned(allocator, dict, "_pos", Value{ .integer = 0 });
    try setOwned(allocator, dict, "_type", Value{ .string = try allocator.dupe(u8, "cycler") });

    return Value{ .dict = dict };
}

/// Implements the `joiner(sep=", ")` template global.
///
/// Builds a dict tagged `_type: "joiner"` holding `_sep` and `_used: false`.
/// Nothing in the engine reads those fields yet, so the result is not callable
/// and the example below describes Jinja2, not this engine.
///
/// Example:
///   {% set make_comma = joiner() %}
///   {% for item in items %}{{ make_comma() }}{{ item }}{% endfor %}
///
/// - `allocator`: Allocator the dict is drawn from.
/// - `args`: An optional string separator; any other first argument keeps `", "`.
/// - `ctx`: Render context; ignored.
/// - `env`: Environment; ignored.
/// - Returns: An owned `.dict`; fails only on allocation.
pub fn joinerGlobal(allocator: std.mem.Allocator, args: []Value, ctx: ?*anyopaque, env: ?*anyopaque) GlobalError!Value {
    _ = ctx;
    _ = env;

    // Get separator (default ", ")
    var sep: []const u8 = ", ";
    if (args.len > 0) {
        if (args[0] == .string) {
            sep = args[0].string;
        }
    }

    // Create a dict to represent the joiner object
    const dict = try allocator.create(value_mod.Dict);
    dict.* = value_mod.Dict.init(allocator);
    // `Dict.deinit` destroys the node too
    errdefer dict.deinit(allocator);

    try setOwned(allocator, dict, "_sep", Value{ .string = try allocator.dupe(u8, sep) });
    try setOwned(allocator, dict, "_used", Value{ .boolean = false });
    try setOwned(allocator, dict, "_type", Value{ .string = try allocator.dupe(u8, "joiner") });

    return Value{ .dict = dict };
}

/// Implements the `namespace(**kwargs)` template global.
///
/// Builds a dict tagged `_type: "namespace"` that templates can assign
/// attributes to and read them from. Its arguments seed it as `dict()`'s do
/// (`fillMapping`): a mapping or a list of pairs, then keywords. Under
/// `llama_cpp_semantics` the dict is marked `shared`, so copies of it alias
/// one mapping.
///
/// Example:
///   {% set ns = namespace(count=0) %}
///   {% for item in items %}
///     {% set ns.count = ns.count + 1 %}
///   {% endfor %}
///   {{ ns.count }}
///
/// - `allocator`: Allocator the dict and copies are drawn from.
/// - `args`: Optionally a mapping or a list of pairs, then the keyword
///   arguments as one dict flagged `is_kwargs`; borrowed.
/// - `ctx`: Render context; ignored.
/// - `env`: The `Environment`, or null; read only for `llama_cpp_semantics`.
/// - Returns: An owned `.dict`; fails with `error.RuntimeError` on an argument
///   llama.cpp rejects.
pub fn namespaceGlobal(allocator: std.mem.Allocator, args: []Value, ctx: ?*anyopaque, env: ?*anyopaque) GlobalError!Value {
    _ = ctx;

    // Create a dict to represent the namespace object
    const dict = try allocator.create(value_mod.Dict);
    dict.* = value_mod.Dict.init(allocator);
    // `Dict.deinit` destroys the node too
    errdefer dict.deinit(allocator);

    // Mark this as a namespace for special handling
    try setOwned(allocator, dict, "_type", Value{ .string = try allocator.dupe(u8, "namespace") });
    // llama.cpp's namespace is one object however it is passed around.
    if (env) |e| {
        const environment: *const environment_mod.Environment = @ptrCast(@alignCast(e));
        dict.shared = environment.llama_cpp_semantics;
    }

    // the arguments as `dict()` reads them (llama.cpp's `toobject`)
    try fillMapping(allocator, dict, args);

    return Value{ .dict = dict };
}

/// Implements the `strftime_now(format)` template global.
///
/// Formats the current local time according to the provided format string;
/// the zone is resolved as the C library resolves it (localtime.zig).
/// Uses strftime-compatible format specifiers.
///
/// Supported format specifiers:
/// - %Y - Year with century (e.g., 2026)
/// - %m - Month as zero-padded decimal (01-12)
/// - %d - Day as zero-padded decimal (01-31)
/// - %H - Hour (24-hour) as zero-padded decimal (00-23)
/// - %M - Minute as zero-padded decimal (00-59)
/// - %S - Second as zero-padded decimal (00-59)
/// - %b - Abbreviated month name (Jan, Feb, etc.)
/// - %B - Full month name (January, February, etc.)
/// - %a - Abbreviated weekday name (Sun, Mon, etc.)
/// - %A - Full weekday name (Sunday, Monday, etc.)
/// - %j - Day of year as zero-padded decimal (001-366)
/// - %w - Weekday as decimal (0=Sunday, 6=Saturday)
/// - %y - Year without century (00-99)
/// - %I - Hour (12-hour) as zero-padded decimal (01-12)
/// - %p - AM or PM
/// - %h - Same as %b
/// - %n, %t - Newline, tab
/// - %% - Literal %
///
/// Any other specifier is written through unchanged, `%` included.
///
/// Example:
///   {{ strftime_now("%d %b %Y") }}  -> "01 Jan 2026"
///   {{ strftime_now("%Y-%m-%d %H:%M:%S") }}  -> "2026-01-01 12:30:45"
///
/// This is for HuggingFace template compatibility. The clock is `time.timestamp`,
/// so `time.fixed_timestamp` pins it.
///
/// - `allocator`: Allocator the output (and the zone lookup) draws from.
/// - `args`: The format string first; further arguments are ignored.
/// - `ctx`: Render context; ignored.
/// - `env`: Environment; ignored.
/// - Returns: An owned `.string`; fails with `error.InvalidArgument` when no format
///   is given, `error.TypeError` when it is not a string, or on allocation.
pub fn strftimeNowGlobal(allocator: std.mem.Allocator, args: []Value, ctx: ?*anyopaque, env: ?*anyopaque) GlobalError!Value {
    _ = ctx;
    _ = env;

    if (args.len < 1) {
        return error.InvalidArgument;
    }

    // Get format string from first argument
    const format = switch (args[0]) {
        .string => |s| s,
        else => return error.TypeError,
    };

    // Local time, as Hugging Face's and llama.cpp's `strftime_now` give it.
    const utc = time.timestamp();
    const timestamp = utc + localtime.LocalTime.utcOffset(allocator, utc);
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = @intCast(timestamp) };
    const day_seconds = epoch_seconds.getDaySeconds();
    const epoch_day = epoch_seconds.getEpochDay();
    const year_day = epoch_day.calculateYearDay();

    // Format according to strftime spec
    var buffer = std.ArrayList(u8).empty;
    errdefer buffer.deinit(allocator);
    const output_capacity = std.math.mul(usize, format.len, 10) catch return error.OutOfMemory;
    try buffer.ensureTotalCapacity(allocator, output_capacity);

    var i: usize = 0;
    while (i < format.len) {
        if (format[i] == '%' and i + 1 < format.len) {
            i += 1;
            switch (format[i]) {
                'd' => {
                    // Day of month (01-31)
                    const md = year_day.calculateMonthDay();
                    try buffer.print(allocator, "{d:0>2}", .{md.day_index + 1});
                },
                'm' => {
                    // Month (01-12)
                    const md = year_day.calculateMonthDay();
                    try buffer.print(allocator, "{d:0>2}", .{md.month.numeric()});
                },
                'Y' => {
                    // Year with century
                    try buffer.print(allocator, "{d}", .{year_day.year});
                },
                'y' => {
                    // Year without century (00-99)
                    const year_short = @mod(year_day.year, 100);
                    try buffer.print(allocator, "{d:0>2}", .{year_short});
                },
                'H' => {
                    // Hour (00-23)
                    try buffer.print(allocator, "{d:0>2}", .{day_seconds.getHoursIntoDay()});
                },
                'I' => {
                    // Hour (01-12)
                    const hours = day_seconds.getHoursIntoDay();
                    const hour12 = if (hours == 0) 12 else if (hours > 12) hours - 12 else hours;
                    try buffer.print(allocator, "{d:0>2}", .{hour12});
                },
                'M' => {
                    // Minute (00-59)
                    try buffer.print(allocator, "{d:0>2}", .{day_seconds.getMinutesIntoHour()});
                },
                'S' => {
                    // Second (00-59)
                    try buffer.print(allocator, "{d:0>2}", .{day_seconds.getSecondsIntoMinute()});
                },
                'p' => {
                    // AM/PM
                    const hours = day_seconds.getHoursIntoDay();
                    try buffer.appendSlice(allocator, if (hours < 12) "AM" else "PM");
                },
                'b', 'h' => {
                    // Abbreviated month name
                    const md = year_day.calculateMonthDay();
                    try buffer.appendSlice(allocator, monthAbbrev(md.month));
                },
                'B' => {
                    // Full month name
                    const md = year_day.calculateMonthDay();
                    try buffer.appendSlice(allocator, monthFull(md.month));
                },
                'a' => {
                    // Abbreviated weekday name
                    // Calculate day of week: (days_since_epoch + 4) % 7, where 0=Sunday
                    // Unix epoch (Jan 1, 1970) was a Thursday (day 4)
                    const days: i32 = @intCast(epoch_day.day);
                    const dow: usize = @intCast(@mod(days + 4, 7));
                    try buffer.appendSlice(allocator, weekday_abbrevs_sunday[dow]);
                },
                'A' => {
                    // Full weekday name
                    const days: i32 = @intCast(epoch_day.day);
                    const dow: usize = @intCast(@mod(days + 4, 7));
                    try buffer.appendSlice(allocator, weekday_full_names_sunday[dow]);
                },
                'w' => {
                    // Weekday as decimal (0=Sunday, 6=Saturday)
                    const days: i32 = @intCast(epoch_day.day);
                    const dow = @mod(days + 4, 7);
                    try buffer.print(allocator, "{d}", .{dow});
                },
                'j' => {
                    // Day of year (001-366)
                    try buffer.print(allocator, "{d:0>3}", .{year_day.day + 1});
                },
                '%' => {
                    // Literal %
                    try buffer.append(allocator, '%');
                },
                'n' => {
                    // Newline
                    try buffer.append(allocator, '\n');
                },
                't' => {
                    // Tab
                    try buffer.append(allocator, '\t');
                },
                else => {
                    // Unknown specifier - output as-is
                    try buffer.append(allocator, '%');
                    try buffer.append(allocator, format[i]);
                },
            }
        } else {
            try buffer.append(allocator, format[i]);
        }
        i += 1;
    }

    return Value{ .string = try buffer.toOwnedSlice(allocator) };
}

const month_abbrevs = [_][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

const month_full_names = [_][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};

// Sunday-indexed weekday arrays (0=Sunday, 6=Saturday) for strftime compatibility
const weekday_abbrevs_sunday = [_][]const u8{
    "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat",
};

const weekday_full_names_sunday = [_][]const u8{
    "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
};

fn monthAbbrev(month: std.time.epoch.Month) []const u8 {
    return month_abbrevs[month.numeric() - 1];
}

fn monthFull(month: std.time.epoch.Month) []const u8 {
    return month_full_names[month.numeric() - 1];
}
