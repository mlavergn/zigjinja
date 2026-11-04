//! Async Utilities for Zig Jinja
//!
//! This module provides utilities for working with async operations in Jinja templates.
//! It includes helpers for checking if values are awaitable, auto-awaiting async results,
//! and tracking async operations.
//!
//! # Python vs Zig Async Models
//!
//! **Important:** Zig's async model differs significantly from Python's async/await.
//!
//! ## Python Jinja2 Async
//!
//! Python Jinja2 uses native async/await with coroutines:
//!
//! ```python
//! async def auto_await(value):
//!     """Avoid a costly call to isawaitable"""
//!     if type(value) in _common_primitives:
//!         return value
//!     if inspect.isawaitable(value):
//!         return await value
//!     return value
//!
//! async def auto_aiter(iterable):
//!     if hasattr(iterable, "__aiter__"):
//!         return iterable.__aiter__()
//!     return _IteratorToAsyncIterator(iter(iterable))
//! ```
//!
//! ## Zig Approach
//!
//! Zig uses callback-based async patterns with explicit state management:
//!
//! ```zig
//! // Check if awaitable
//! if (AsyncIterator.isAwaitable(value)) {
//!     const result = try AsyncIterator.autoAwait(allocator, value);
//!     // Handle result
//! }
//!
//! // Callback-based async execution
//! fn executeAsync(callback: AsyncCallback, operation: AsyncOp) void {
//!     // Execute and call callback on completion
//! }
//! ```
//!
//! ## Key Differences
//!
//! | Feature | Python | Zig |
//! |---------|--------|-----|
//! | Syntax | `async`/`await` keywords | Explicit callbacks or polling |
//! | Coroutines | Native support | Manual state machines |
//! | Event Loop | Built-in (`asyncio`) | External or manual |
//! | Awaitable Check | `inspect.isawaitable()` | `isAwaitable()` type check |
//!
//! ## Limitations
//!
//! - No native coroutine support in Zig
//! - Async operations require manual tracking via `AsyncTracker`
//! - Blocking `autoAwait` for async results (returns as-is for caller to poll)
//! - Event loop integration is the caller's responsibility
//!
//! # Async Support
//!
//! Jinja templates can work with async values:
//! - Async filters that return `AsyncResult`
//! - Async callables marked with `is_async = true`
//! - Values that represent pending async operations
//!
//! # Key Functions
//!
//! ## isAwaitable
//!
//! Check if a value needs to be awaited:
//!
//! ```zig
//! if (jinja.async_utils.AsyncIterator.isAwaitable(value)) {
//!     // Value is an incomplete async result
//! }
//! ```
//!
//! ## autoAwait
//!
//! Automatically await a value if it's awaitable:
//!
//! ```zig
//! const result = try jinja.async_utils.AsyncIterator.autoAwait(allocator, value);
//! // Returns the resolved value or the original if not async
//! ```
//!
//! # Async Tracker
//!
//! Track multiple async operations and wait for completion:
//!
//! ```zig
//! var tracker = jinja.async_utils.AsyncTracker.init(allocator);
//! defer tracker.deinit();
//!
//! // Create and track async operations
//! const pending = try tracker.createPending();
//!
//! // Later, resolve or reject
//! try tracker.resolve(pending.id, result_value);
//! // or: try tracker.reject(pending.id, "Error message");
//!
//! // Check status
//! if (tracker.pendingCount() == 0) {
//!     // All operations finished
//! }
//! ```
//!
//! # Callback-Based Async
//!
//! For async filter/test execution, use the callback pattern:
//!
//! ```zig
//! const AsyncCallback = *const fn (result: AsyncResult) void;
//!
//! fn myAsyncCallback(result: AsyncResult) void {
//!     if (result.completed) {
//!         if (result.value) |val| {
//!             // Handle successful result
//!         } else if (result.error_message) |err| {
//!             // Handle error
//!         }
//!     }
//! }
//! ```
//!
//! # Enable Async Mode
//!
//! Set `enable_async = true` on the environment to enable async template loading
//! and async filter/test execution:
//!
//! ```zig
//! var env = jinja.Environment.init(allocator);
//! env.enable_async = true;
//! ```
//!
//! # Future Development
//!
//! When Zig's async/await stabilizes, this module can be extended to:
//! - Support native async frames
//! - Integrate with standard event loops
//! - Provide zero-allocation async iterators
//!
//! ## Zig Async Status (as of Zig 0.15)
//!
//! Zig's async/await was removed in Zig 0.11 and is being redesigned. Current status:
//! - **Removed**: The original `async`/`await`/`suspend`/`resume` keywords
//! - **Planned**: New design focusing on structured concurrency
//! - **Timeline**: No stable release date announced yet
//!
//! Track progress: https://github.com/ziglang/zig/issues/6025
//!
//! ## Migration Path
//!
//! When Zig async stabilizes, the following changes would be beneficial:
//!
//! ### 1. AsyncIterator → Native Async Iterator
//! ```zig
//! // Current (callback-based)
//! pub fn autoAwait(allocator: Allocator, value: Value) !Value
//!
//! // Future (native async)
//! pub async fn autoAwait(value: Value) Value
//! ```
//!
//! ### 2. Filter/Test Functions → Async Functions
//! ```zig
//! // Current
//! pub const FilterFn = *const fn (Allocator, Value, []Value, ...) anyerror!Value;
//!
//! // Future (optional async variant)
//! pub const AsyncFilterFn = async fn (Value, []Value, ...) Value;
//! ```
//!
//! ### 3. Template Rendering → Async Streaming
//! ```zig
//! // Current (blocking)
//! pub fn render(ctx: *Context, allocator: Allocator) ![]const u8
//!
//! // Future (async streaming)
//! pub async fn renderAsync(ctx: *Context, writer: anytype) !void
//! ```
//!
//! ## Current Workarounds
//!
//! Until native async is available, use:
//! - `AsyncTracker` for tracking pending operations
//! - Callback-based patterns via `AsyncCallback`
//! - Polling via `AsyncResult` value type

const std = @import("std");
const value_mod = @import("value.zig");
const filters = @import("filters.zig");
const context = @import("context.zig");
const environment = @import("environment.zig");

/// Re-export Value type for convenience
pub const Value = value_mod.Value;

/// Re-export async-related types: the state of one async operation.
pub const AsyncResult = value_mod.AsyncResult;
/// Re-export of the callable value type, whose `is_async` marks it awaitable.
pub const Callable = value_mod.Callable;

/// Callback type for async operation completion.
///
/// Called when an async operation completes (successfully or with error).
pub const AsyncCallback = *const fn (result: AsyncResult) void;

/// Runs a filter and delivers its outcome to `callback` as an `AsyncResult`.
///
/// This provides a callback-based interface for async filter execution,
/// allowing integration with external event loops.
///
/// For now, executes synchronously and calls callback immediately.
/// Future: integrate with event loop for true async execution.
///
/// - `filter`: The filter to run; its synchronous `func` is called.
/// - `allocator`: Allocator handed to the filter.
/// - `val`: The filter's input.
/// - `args`: The filter's arguments.
/// - `ctx`: Render context handed to the filter, or null.
/// - `env`: Environment handed to the filter, or null.
/// - `callback`: Receives a resolved result holding the filter's output, or a
///   failed one carrying the error's name.
pub fn executeAsyncFilter(filter: filters.Filter, allocator: std.mem.Allocator, val: Value, args: []Value, ctx: ?*context.Context, env: ?*environment.Environment, callback: AsyncCallback) void {
    // Execute synchronously and call callback with result
    const result = filter.func(allocator, val, args, ctx, env) catch |err| {
        // Create failed async result
        const failed = AsyncResult.failed(generateAsyncId(), @errorName(err));
        callback(failed);
        return;
    };

    // Create successful async result
    const success = AsyncResult.resolved(generateAsyncId(), result);
    callback(success);
}

/// Runs a test and delivers its boolean outcome to `callback` as an `AsyncResult`.
///
/// Same pattern as executeAsyncFilter but for test functions: synchronous, and the
/// callback is called before this returns.
///
/// - `test_fn`: The test to run.
/// - `val`: The value under test.
/// - `args`: The test's arguments.
/// - `ctx`: Render context handed to the test, or null.
/// - `env`: Environment handed to the test, or null.
/// - `callback`: Receives a resolved result holding the boolean.
pub fn executeAsyncTest(test_fn: *const fn (Value, []const Value, ?*context.Context, ?*environment.Environment) bool, val: Value, args: []const Value, ctx: ?*context.Context, env: ?*environment.Environment, callback: AsyncCallback) void {
    // Execute test synchronously
    const result = test_fn(val, args, ctx, env);

    // Create async result with boolean value
    const success = AsyncResult.resolved(generateAsyncId(), Value{ .boolean = result });
    callback(success);
}

/// Common primitive types that are never awaitable
/// These types can be returned immediately without checking
/// Check if a value type is a common primitive (never awaitable)
fn isCommonPrimitive(val: Value) bool {
    return switch (val) {
        .integer, .float, .boolean, .string, .null => true,
        else => false,
    };
}

/// Namespace for Jinja2's `auto_await` family over zigjinja values.
///
/// Async iterator wrapper: converts a regular iterator into an async iterator.
pub const AsyncIterator = struct {
    const Self = @This();

    /// Reports whether a value is awaitable (can be awaited).
    ///
    /// In Zig, this checks if the value represents an async operation.
    /// A value is awaitable if it's an async_result that hasn't completed, or
    /// a callable marked as async.
    ///
    /// - `val`: The value to inspect.
    /// - Returns: True for a pending async result or an async callable.
    pub fn isAwaitable(val: Value) bool {
        // Fast path: common primitives are never awaitable
        if (isCommonPrimitive(val)) {
            return false;
        }

        // Check for async result type
        switch (val) {
            .async_result => |ar| {
                // Only awaitable if not yet completed
                return !ar.completed;
            },
            .callable => |c| {
                // Callable is awaitable if marked as async
                return c.is_async;
            },
            else => return false,
        }
    }

    /// Awaits a value if it's awaitable, otherwise returns it as-is.
    ///
    /// Equivalent to Python's auto_await. Nothing blocks: a non-awaitable value
    /// comes back immediately, a completed async_result yields a deep copy of
    /// its value (or `null` when it has none), and a pending one comes back
    /// unchanged for the caller to poll. An async callable is not invoked: it
    /// yields a new pending async_result that nothing will resolve.
    ///
    /// - `allocator`: Allocator the copy or the new pending result is drawn from.
    /// - `val`: The value to await.
    /// - Returns: `val` itself, a deep copy owned by the caller, or a new pending
    ///   result owned by the caller; fails with `error.AsyncError` when `val` is
    ///   a completed result that failed.
    pub fn autoAwait(allocator: std.mem.Allocator, val: Value) !Value {
        // Fast path: common primitives are never awaitable
        if (isCommonPrimitive(val)) {
            return val;
        }

        // Handle async_result types - always check for completed value
        // This must happen BEFORE the isAwaitable check because completed
        // async_results are not "awaitable" but we still want to extract their value
        switch (val) {
            .async_result => |ar| {
                // If already completed, return the resolved value
                if (ar.completed) {
                    if (ar.value) |v| {
                        // Return a deep copy to avoid ownership issues
                        return try v.deepCopy(allocator);
                    } else if (ar.error_message) |_| {
                        return error.AsyncError;
                    }
                    return Value{ .null = {} };
                }

                // Zig Async Implementation Note:
                // ============================
                // Unlike Python's `await` which suspends the coroutine until
                // the async value resolves, Zig requires explicit polling or
                // callback-based handling.
                //
                // Integration options:
                // 1. Use AsyncTracker to poll for completion
                // 2. Use executeAsyncFilter with callback for event-loop integration
                // 3. Return async_result and let caller manage polling
                //
                // Currently: Return the async result for caller to handle
                // The caller is responsible for polling via AsyncTracker or callbacks
                return val;
            },
            .callable => |c| {
                if (c.is_async) {
                    // For async callables, we'd invoke and await
                    // For now, return a pending async result
                    const pending = try allocator.create(AsyncResult);
                    pending.* = AsyncResult.pending(generateAsyncId());
                    return Value{ .async_result = pending };
                }
                return val;
            },
            else => return val,
        }
    }

    /// Wraps a value as an `AsyncIterable`.
    ///
    /// Equivalent to Python's auto_aiter.
    ///
    /// - `allocator`: Allocator the iterable's items are copied with.
    /// - `iterable`: The value to iterate, borrowed.
    /// - Returns: The iterable, positioned at the start; never fails.
    pub fn autoAiter(allocator: std.mem.Allocator, iterable: Value) !AsyncIterable {
        // Create an async iterator from the iterable
        return AsyncIterable{
            .value = iterable,
            .allocator = allocator,
        };
    }

    /// Collects an async iterable's items.
    ///
    /// Equivalent to Python's auto_to_list, but the result is a dict keyed by
    /// each item's index as a decimal string ("0", "1", …), not a list.
    ///
    /// - `allocator`: Allocator the copies and the dict are drawn from.
    /// - `iterable`: The iterable to drain; copied, so the caller's is not advanced.
    /// - Returns: The dict value, owned by the caller.
    pub fn autoToList(allocator: std.mem.Allocator, iterable: AsyncIterable) !Value {
        var list = std.ArrayList(Value).empty;
        errdefer {
            for (list.items) |*item| {
                item.deinit(allocator);
            }
            list.deinit(allocator);
        }

        // Iterate through async iterable and collect items
        var iter = iterable;
        while (try iter.next()) |item| {
            const item_copy = try item.deepCopy(allocator);
            try list.append(allocator, item_copy);
        }

        // Create proper list value type
        const list_dict = try allocator.create(value_mod.Dict);
        list_dict.* = value_mod.Dict.init(allocator);
        errdefer list_dict.deinit(allocator);
        errdefer allocator.destroy(list_dict);

        // Store items in dict (simplified - in full implementation would use proper list type)
        for (list.items, 0..) |item, i| {
            const key = try allocator.print("{}", .{i});
            defer allocator.free(key);
            try list_dict.set(key, item);
        }

        return Value{ .dict = list_dict };
    }
};

/// An iterator over a list, string, or dict that yields owned copies.
pub const AsyncIterable = struct {
    /// The value iterated, borrowed.
    value: Value,
    /// Allocator each yielded item is drawn from.
    allocator: std.mem.Allocator,
    /// Position of the next item.
    index: usize = 0,

    const Self = @This();

    /// Yields the next item.
    ///
    /// A list yields a deep copy of each item, a string a one-byte string per
    /// byte, and a dict a one-entry dict per key/value pair. Any other value
    /// yields nothing.
    ///
    /// - Returns: The item, owned by the caller; null once exhausted.
    pub fn next(self: *Self) !?Value {
        // For now, handle sync iterables (lists, strings, dicts)
        switch (self.value) {
            .list => |l| {
                if (self.index >= l.items.items.len) {
                    return null;
                }
                const item = l.items.items[self.index];
                self.index += 1;
                return try item.deepCopy(self.allocator);
            },
            .string => |s| {
                if (self.index >= s.len) {
                    return null;
                }
                const char_str = try self.allocator.print("{c}", .{s[self.index]});
                self.index += 1;
                return Value{ .string = char_str };
            },
            .dict => |d| {
                // Iterate through dict keys
                var iter = d.items.iterator();
                var i: usize = 0;
                while (iter.next()) |entry| : (i += 1) {
                    if (i == self.index) {
                        self.index += 1;
                        // Return key-value pair as a dict
                        const pair_dict = try self.allocator.create(value_mod.Dict);
                        pair_dict.* = value_mod.Dict.init(self.allocator);
                        // Note: Dict.set duplicates keys internally, so pass original key directly
                        try pair_dict.set(entry.key_ptr.*, try entry.value_ptr.*.deepCopy(self.allocator));
                        return Value{ .dict = pair_dict };
                    }
                }
                return null;
            },
            else => return null,
        }
    }

    /// Rewinds the iterator to the beginning.
    pub fn reset(self: *Self) void {
        self.index = 0;
    }
};

/// Async variant decorator helper.
///
/// Used to mark functions as having async variants.
pub const AsyncVariant = struct {
    /// Reports whether `env` asks for async execution.
    ///
    /// - `env`: Pointer to any struct; read for an `enable_async` or else an
    ///   `is_async` field.
    /// - Returns: That field's value, or false when it has neither.
    pub fn shouldUseAsync(env: anytype) bool {
        // Check if environment has async enabled
        if (@hasField(@TypeOf(env.*), "enable_async")) {
            return env.enable_async;
        }
        if (@hasField(@TypeOf(env.*), "is_async")) {
            return env.is_async;
        }
        return false;
    }
};

/// Global async ID counter for generating unique IDs
var async_id_counter: u64 = 0;

/// Generates a unique async operation ID.
///
/// Thread-safe using atomic operations.
///
/// - Returns: The next ID from a process-wide counter, starting at 0.
pub fn generateAsyncId() u64 {
    return @atomicRmw(u64, &async_id_counter, .Add, 1, .monotonic);
}

/// Async operation tracker.
///
/// Manages pending async operations and their results. The tracker owns every
/// result it creates, and every value or message stored in one.
pub const AsyncTracker = struct {
    /// Every tracked operation, completed or not, by ID.
    pending: std.AutoHashMap(u64, *AsyncResult),
    /// Allocator the results and their messages are drawn from.
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Creates an empty tracker.
    ///
    /// - `allocator`: Allocator the results and their messages are drawn from.
    /// - Returns: The tracker; release with `deinit`.
    pub fn init(allocator: std.mem.Allocator) Self {
        return Self{
            .pending = std.AutoHashMap(u64, *AsyncResult).init(allocator),
            .allocator = allocator,
        };
    }

    /// Frees the tracker and every result still tracked, with their values.
    pub fn deinit(self: *Self) void {
        var iter = self.pending.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.*.deinit(self.allocator);
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.pending.deinit();
    }

    /// Creates and tracks a new pending operation.
    ///
    /// - Returns: The result, owned by the tracker; fails only on allocation.
    pub fn createPending(self: *Self) !*AsyncResult {
        const id = generateAsyncId();
        const result = try self.allocator.create(AsyncResult);
        result.* = AsyncResult.pending(id);
        try self.pending.put(id, result);
        return result;
    }

    /// Completes an operation with a value; an unknown ID is ignored.
    ///
    /// - `id`: The operation's ID.
    /// - `val`: The value; ownership moves to the tracker.
    /// - Returns: Nothing; never fails.
    pub fn resolve(self: *Self, id: u64, val: Value) !void {
        if (self.pending.get(id)) |result| {
            result.value = val;
            result.completed = true;
        }
    }

    /// Completes an operation with an error message; an unknown ID is ignored.
    ///
    /// - `id`: The operation's ID.
    /// - `err_msg`: The message; copied.
    /// - Returns: Nothing; fails only on allocation.
    pub fn reject(self: *Self, id: u64, err_msg: []const u8) !void {
        if (self.pending.get(id)) |result| {
            result.error_message = try self.allocator.dupe(u8, err_msg);
            result.completed = true;
        }
    }

    /// Reports whether an operation is complete.
    ///
    /// - `id`: The operation's ID.
    /// - Returns: True when it completed, or when the ID is not tracked.
    pub fn isComplete(self: *Self, id: u64) bool {
        if (self.pending.get(id)) |result| {
            return result.completed;
        }
        return true; // Not found = treat as complete
    }

    /// Looks up an operation's result, completed or not.
    ///
    /// - `id`: The operation's ID.
    /// - Returns: The result, owned by the tracker; null when the ID is not tracked.
    pub fn getResult(self: *Self, id: u64) ?*AsyncResult {
        return self.pending.get(id);
    }

    /// Stops tracking an operation.
    ///
    /// The result is not freed: fetch it with `getResult` first and free it, or
    /// it leaks.
    ///
    /// - `id`: The operation's ID.
    pub fn remove(self: *Self, id: u64) void {
        _ = self.pending.remove(id);
    }

    /// Counts the operations that have completed.
    ///
    /// Despite the name, nothing blocks or waits.
    ///
    /// - Returns: The number of completed operations.
    pub fn waitAll(self: *Self) usize {
        var completed: usize = 0;
        var iter = self.pending.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.*.completed) {
                completed += 1;
            }
        }
        return completed;
    }

    /// Counts the operations not yet completed.
    ///
    /// - Returns: The number of pending operations.
    pub fn pendingCount(self: *Self) usize {
        var count: usize = 0;
        var iter = self.pending.iterator();
        while (iter.next()) |entry| {
            if (!entry.value_ptr.*.completed) {
                count += 1;
            }
        }
        return count;
    }
};

/// Async generator wrapper.
///
/// Allows iterating over async values, awaiting each as it is reached.
pub const AsyncGenerator = struct {
    /// The values to yield; owned.
    items: std.ArrayList(Value),
    /// Position of the next item.
    index: usize,
    /// Allocator the items and awaited copies are drawn from.
    allocator: std.mem.Allocator,
    /// Tracker the generator was created with; not read.
    tracker: ?*AsyncTracker,

    const Self = @This();

    /// Creates an empty generator.
    ///
    /// - `allocator`: Allocator the items are drawn from.
    /// - `tracker`: Tracker to associate, or null; borrowed.
    /// - Returns: The generator; release with `deinit`.
    pub fn init(allocator: std.mem.Allocator, tracker: ?*AsyncTracker) Self {
        return Self{
            .items = std.ArrayList(Value).empty,
            .index = 0,
            .allocator = allocator,
            .tracker = tracker,
        };
    }

    /// Frees the generator and every item it holds.
    pub fn deinit(self: *Self) void {
        for (self.items.items) |*item| {
            item.deinit(self.allocator);
        }
        self.items.deinit();
    }

    /// Appends an item.
    ///
    /// - `val`: The item; ownership moves to the generator.
    /// - Returns: Nothing; fails only on allocation.
    pub fn push(self: *Self, val: Value) !void {
        try self.items.append(val);
    }

    /// Yields the next item, awaiting it if necessary.
    ///
    /// - Returns: The item, borrowed from the generator, or the `autoAwait` result
    ///   owned by the caller when it was awaitable; null once exhausted.
    pub fn next(self: *Self) !?Value {
        if (self.index >= self.items.items.len) {
            return null;
        }

        const item = self.items.items[self.index];
        self.index += 1;

        // Auto-await if necessary
        if (AsyncIterator.isAwaitable(item)) {
            return try AsyncIterator.autoAwait(self.allocator, item);
        }

        return item;
    }

    /// Rewinds the generator to the beginning.
    pub fn reset(self: *Self) void {
        self.index = 0;
    }

    /// Collects every item into a list, awaiting each awaitable one.
    ///
    /// Independent of the position `next` has reached.
    ///
    /// - Returns: A list value of deep copies, owned by the caller.
    pub fn toList(self: *Self) !Value {
        const list = try self.allocator.create(value_mod.List);
        list.* = value_mod.List.init(self.allocator);
        errdefer list.deinit(self.allocator);

        for (self.items.items) |item| {
            var resolved = item;
            if (AsyncIterator.isAwaitable(item)) {
                resolved = try AsyncIterator.autoAwait(self.allocator, item);
            }
            const item_copy = try resolved.deepCopy(self.allocator);
            try list.append(item_copy);
        }

        return Value{ .list = list };
    }
};
