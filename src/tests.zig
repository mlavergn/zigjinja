//! Jinja2-compatible Template Tests
//!
//! This module provides the test system for Jinja templates. Tests are used to check
//! properties of values using the `is` operator in templates.
//!
//! # Test Syntax
//!
//! ```jinja
//! {% if value is test_name %}...{% endif %}
//! {% if value is test_name(arg1, arg2) %}...{% endif %}
//! {% if value is not test_name %}...{% endif %}
//! ```
//!
//! # Built-in Tests
//!
//! ## Type Tests
//! - `string` - Is value a string?
//! - `number` - Is value a number (int or float)?
//! - `integer` - Is value an integer?
//! - `float` - Is value a float?
//! - `boolean` - Is value a boolean?
//! - `mapping` - Is value a dict/mapping?
//! - `sequence` - Is value a list/sequence?
//! - `iterable` - Can value be iterated?
//! - `callable` - Is value callable?
//!
//! ## Value Tests
//! - `defined` - Is value defined (not empty)?
//! - `undefined` - Is value undefined/empty?
//! - `none` - Is value null/none?
//! - `true` / `false` - Is value true/false?
//! - `empty` - Is value empty?
//!
//! ## Comparison Tests
//! - `equalto` / `eq` - Is value equal to argument?
//! - `ne` - Is value not equal to argument?
//! - `lt` / `le` / `gt` / `ge` - Numeric comparisons
//! - `sameas` - Is value same object as argument?
//!
//! ## String Tests
//! - `lower` - Is string all lowercase?
//! - `upper` - Is string all uppercase?
//! - `escaped` - Is string already escaped (Markup)?
//!
//! ## Number Tests
//! - `even` - Is number even?
//! - `odd` - Is number odd?
//! - `divisibleby` - Is number divisible by argument?
//!
//! ## Container Tests
//! - `in` - Is value in container?
//!
//! ## Environment Tests
//! - `filter` - Does filter exist in environment?
//! - `test` - Does test exist in environment?
//!
//! # Custom Tests
//!
//! ```zig
//! fn myTest(
//!     val: jinja.Value,
//!     args: []const jinja.Value,
//!     ctx: ?*anyopaque,
//!     env: ?*anyopaque,
//! ) bool {
//!     // Test value and return bool
//!     return true;
//! }
//!
//! try env.addTest("mytest", myTest);
//! ```

const std = @import("std");
const value_mod = @import("value.zig");
const PassArg = @import("pass_arg.zig").PassArg;

/// Re-export Value type for convenience
pub const Value = value_mod.Value;

/// Test function signature.
///
/// Takes value, args, optional context, optional environment, and returns boolean.
/// Environment is passed based on `pass_arg` setting in Test definition:
/// - `.none` - No special arguments (default)
/// - `.context` - Pass current template context
/// - `.eval_context` - Pass evaluation context
/// - `.environment` - Pass environment reference
pub const TestFn = *const fn (value: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool;

/// Async test function signature
///
/// Currently uses the same signature as `TestFn` because Zig's async model
/// differs from Python's async/await. See `async_utils.zig` for details.
///
/// ## Python vs Zig Async
///
/// Python Jinja2:
/// ```python
/// @pass_environment
/// async def do_async_test(env, value, *args):
///     result = await some_async_check(value)
///     return result
/// ```
///
/// Zig (callback-based):
/// ```zig
/// // Use async_utils.executeAsyncTest for callback-based execution
/// async_utils.executeAsyncTest(test_fn, val, args, ctx, env, callback);
/// ```
///
/// For true async support, use the callback utilities in `async_utils.zig`.
pub const AsyncTestFn = TestFn;

/// A registered test: its name, implementation, and calling convention.
pub const Test = struct {
    /// Name the test is invoked by after `is`.
    name: []const u8,
    /// Synchronous implementation.
    func: TestFn,
    /// Optional async test function (used when enable_async is true)
    async_func: ?AsyncTestFn = null,
    /// What argument should be passed to this test (context, eval_context, environment)
    pass_arg: PassArg = .none,
    /// Whether this test is marked as internal (shouldn't appear in tracebacks)
    is_internal: bool = false,
    /// Whether this test supports async execution
    is_async: bool = false,

    const Self = @This();

    /// Creates a synchronous test with no pass argument.
    ///
    /// - `name`: Name the test is invoked by; borrowed, not copied.
    /// - `func`: Implementation.
    /// - Returns: The definition.
    pub fn init(name: []const u8, func: TestFn) Self {
        return Self{
            .name = name,
            .func = func,
            .async_func = null,
            .pass_arg = .none,
            .is_internal = false,
            .is_async = false,
        };
    }

    /// Creates a test with an async variant, used when async rendering is enabled.
    ///
    /// - `name`: Name the test is invoked by; borrowed, not copied.
    /// - `func`: Synchronous implementation.
    /// - `async_func`: Implementation used under async rendering.
    /// - Returns: The definition, with `is_async` set.
    pub fn initAsync(name: []const u8, func: TestFn, async_func: AsyncTestFn) Self {
        return Self{
            .name = name,
            .func = func,
            .async_func = async_func,
            .pass_arg = .none,
            .is_internal = false,
            .is_async = true,
        };
    }

    /// Creates a test that receives an extra argument ahead of its value.
    ///
    /// - `name`: Name the test is invoked by; borrowed, not copied.
    /// - `func`: Implementation.
    /// - `pass_arg`: What the caller passes it (context, eval_context, environment).
    /// - Returns: The definition.
    pub fn withPassArg(name: []const u8, func: TestFn, pass_arg: PassArg) Self {
        return Self{
            .name = name,
            .func = func,
            .async_func = null,
            .pass_arg = pass_arg,
            .is_internal = false,
            .is_async = false,
        };
    }

    /// Creates a test with an explicit internal flag.
    ///
    /// - `name`: Name the test is invoked by; borrowed, not copied.
    /// - `func`: Implementation.
    /// - `is_internal`: Whether the test is hidden from tracebacks.
    /// - Returns: The definition.
    pub fn withInternal(name: []const u8, func: TestFn, is_internal: bool) Self {
        return Self{
            .name = name,
            .func = func,
            .async_func = null,
            .pass_arg = .none,
            .is_internal = is_internal,
            .is_async = false,
        };
    }
};

/// Compile-time interned map for O(1) builtin test lookup.
///
/// This is a performance optimization for the most frequently used tests. It
/// holds the functions in `BuiltinTests`, not the environment's replacements.
pub const BuiltinTestMap = std.StaticStringMap(TestFn).initComptime(.{
    .{ "defined", BuiltinTests.defined },
    .{ "undefined", BuiltinTests.undefined },
    .{ "equalto", BuiltinTests.equalto },
    .{ "eq", BuiltinTests.equalto }, // alias
    .{ "even", BuiltinTests.even },
    .{ "odd", BuiltinTests.odd },
    .{ "divisibleby", BuiltinTests.divisibleby },
    .{ "lower", BuiltinTests.lower },
    .{ "upper", BuiltinTests.upper },
    .{ "string", BuiltinTests.string },
    .{ "number", BuiltinTests.number },
    .{ "empty", BuiltinTests.empty },
    .{ "none", BuiltinTests.none },
    .{ "boolean", BuiltinTests.boolean },
    .{ "false", BuiltinTests.false },
    .{ "true", BuiltinTests.true },
    .{ "integer", BuiltinTests.integer },
    .{ "float", BuiltinTests.float },
    .{ "mapping", BuiltinTests.mapping },
    .{ "sequence", BuiltinTests.sequence },
    .{ "iterable", BuiltinTests.iterable },
    .{ "sameas", BuiltinTests.sameas },
    .{ "escaped", BuiltinTests.escaped },
    .{ "in", BuiltinTests.in },
    .{ "ne", BuiltinTests.ne },
    .{ "lt", BuiltinTests.lt },
    .{ "le", BuiltinTests.le },
    .{ "gt", BuiltinTests.gt },
    .{ "ge", BuiltinTests.ge },
});

/// Looks up a builtin test by name in the comptime map.
///
/// Sees only `BuiltinTestMap`, so it ignores an environment's own registrations,
/// including the `iterable`, `sequence` and `sameas` the environment replaces.
///
/// - `name`: Test name as written after `is`.
/// - Returns: The builtin implementation, or null when `name` is not a builtin
///   (requires dynamic lookup).
pub inline fn getBuiltinTest(name: []const u8) ?TestFn {
    return BuiltinTestMap.get(name);
}

/// Built-in tests, each a `TestFn`.
pub const BuiltinTests = struct {
    /// Reports whether a value is defined, i.e. not the undefined type.
    ///
    /// In Jinja2, `is defined` checks whether a variable exists, not whether it's
    /// truthy: a value of `false`, `0`, `""`, or `null` is still "defined".
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is not undefined.
    pub fn defined(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        _ = ctx;
        _ = env;
        // A value is defined if it's not the undefined type
        return switch (val) {
            .undefined => false,
            else => true,
        };
    }

    /// Reports whether a value is undefined; true only for undefined variables.
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is undefined.
    pub fn @"undefined"(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        return switch (val) {
            .undefined => true,
            else => false,
        };
    }

    /// Reports whether a value equals another value.
    ///
    /// - `val`: Value under test.
    /// - `args`: The comparand, first; with none the test is false.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether the two compare equal; a comparison error counts as false.
    pub fn equalto(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = ctx;
        _ = env;
        if (args.len == 0) {
            return false;
        }
        // Use proper value comparison
        return val.isEqual(args[0]) catch false;
    }

    /// Reports whether a number is even.
    ///
    /// - `val`: Value under test, as an integer.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` converts to an integer and is even; false otherwise.
    pub fn even(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        const num = val.toInteger() orelse return false;
        return @rem(num, 2) == 0;
    }

    /// Reports whether a number is odd.
    ///
    /// - `val`: Value under test, as an integer.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` converts to an integer whose remainder by 2 is 1; false otherwise.
    pub fn odd(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        const num = val.toInteger() orelse return false;
        return @rem(num, 2) == 1;
    }

    /// Reports whether a number is divisible by another.
    ///
    /// - `val`: Value under test, as an integer.
    /// - `args`: The divisor, first, as an integer; with none the test is false.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether both convert to integers and the divisor is non-zero and divides `val`.
    pub fn divisibleby(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = ctx;
        _ = env;
        if (args.len == 0) {
            return false;
        }
        const num = val.toInteger() orelse return false;
        const divisor = args[0].toInteger() orelse return false;
        if (divisor == 0) {
            return false;
        }
        // -1 divides everything; `@rem(minInt, -1)` would overflow
        return divisor == -1 or @rem(num, divisor) == 0;
    }

    /// `divisibleby` as llama.cpp's `test_is_divisibleby` answers it
    /// (value.cpp:506 @171527522), which `llama_cpp_semantics` uses: both
    /// integers -- not booleans or floats -- and a zero divisor an error, not
    /// false; -1 divides everything.
    ///
    /// - `val`: Value under test.
    /// - `args`: The divisor, first.
    /// - Returns: Whether the divisor divides `val`; fails with
    ///   `error.TypeError` on anything but two integers and
    ///   `error.DivisionByZero` on a zero divisor.
    pub fn divisiblebyLlama(val: Value, args: []const Value) error{ TypeError, DivisionByZero }!bool {
        if (args.len == 0 or val != .integer or args[0] != .integer) return error.TypeError;
        const divisor = args[0].integer;
        if (divisor == 0) return error.DivisionByZero;
        return divisor == -1 or @rem(val.integer, divisor) == 0;
    }

    /// Reports whether a value's string form has no uppercase ASCII letter.
    ///
    /// - `val`: Value under test, stringified.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether no character is uppercase; false when stringifying fails.
    pub fn lower(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        const str = val.toString(std.heap.page_allocator) catch return false;
        defer std.heap.page_allocator.free(str);
        for (str) |c| {
            if (std.ascii.isUpper(c)) {
                return false;
            }
        }
        return true;
    }

    /// Reports whether a value's string form has no lowercase ASCII letter.
    ///
    /// - `val`: Value under test, stringified.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether no character is lowercase; false when stringifying fails.
    pub fn upper(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        const str = val.toString(std.heap.page_allocator) catch return false;
        defer std.heap.page_allocator.free(str);
        for (str) |c| {
            if (std.ascii.isLower(c)) {
                return false;
            }
        }
        return true;
    }

    /// Reports whether a value is a string.
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is a string; markup does not count.
    pub fn string(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        return switch (val) {
            .string => true,
            else => false,
        };
    }

    /// Reports whether a value is a number (int or float).
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is an integer or a float.
    pub fn number(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        return switch (val) {
            .integer, .float => true,
            else => false,
        };
    }

    /// Reports whether a value is empty.
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` has length zero or is falsy.
    pub fn empty(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        return val.length() == 0 or !(val.isTruthy() catch false);
    }

    /// Reports whether a value is none/null.
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is null or undefined.
    pub fn none(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        return switch (val) {
            .null => true,
            .undefined => true,
            else => false,
        };
    }

    /// Reports whether a value is a boolean.
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is a boolean.
    pub fn boolean(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        return switch (val) {
            .boolean => true,
            else => false,
        };
    }

    /// Reports whether a value is the boolean false.
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is a boolean and false; other falsy values do not count.
    pub fn @"false"(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        return switch (val) {
            .boolean => |b| !b,
            else => false,
        };
    }

    /// Reports whether a value is the boolean true.
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is a boolean and true; other truthy values do not count.
    pub fn @"true"(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        return switch (val) {
            .boolean => |b| b,
            else => false,
        };
    }

    /// Reports whether a value is an integer.
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is an integer.
    pub fn integer(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        return switch (val) {
            .integer => true,
            else => false,
        };
    }

    /// Reports whether a value is a float.
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is a float.
    pub fn float(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        return switch (val) {
            .float => true,
            else => false,
        };
    }

    /// Reports whether a value is a mapping (dict).
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is a dict.
    pub fn mapping(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        return switch (val) {
            .dict => true,
            else => false,
        };
    }

    /// Reports whether a value is a sequence (list).
    ///
    /// The environment registers its own `sequence` in place of this one.
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is a list.
    pub fn sequence(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        return switch (val) {
            .list => true,
            else => false,
        };
    }

    /// Reports whether a value is iterable (list, dict, or string).
    ///
    /// The environment registers its own `iterable` in place of this one.
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is a list, dict, or string.
    pub fn iterable(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        return switch (val) {
            .list, .dict, .string => true,
            else => false,
        };
    }

    /// Reports whether a value is callable (function, macro, or callable object).
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is a callable, or a dict carrying `__call__` or `_macro`.
    pub fn callable(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;

        // Check if value is directly a callable type
        if (val.isCallable()) {
            return true;
        }

        // Check if value is a callable variant
        switch (val) {
            .callable => return true,
            .dict => |d| {
                // Check if dict has __call__ method (callable object pattern)
                if (d.map.get("__call__")) |_| {
                    return true;
                }
                // Check if it's a macro wrapper
                if (d.map.get("_macro")) |_| {
                    return true;
                }
                return false;
            },
            .string => |s| {
                _ = s;
                return false;
            },
            else => return false,
        }
    }

    /// Reports whether a value is the same as another.
    ///
    /// Compares by equality, not object identity as Jinja2 does. The environment
    /// registers its own `sameas` in place of this one.
    ///
    /// - `val`: Value under test.
    /// - `args`: The comparand, first; with none the test is false.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether the two compare equal; a comparison error counts as false.
    pub fn sameas(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = ctx;
        _ = env;
        if (args.len == 0) {
            return false;
        }
        // For now, use equality comparison
        // In full Jinja, this would check object identity
        return val.isEqual(args[0]) catch false;
    }

    /// Reports whether a value is escaped (marked as safe HTML/XML).
    ///
    /// - `val`: Value under test.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is markup.
    pub fn escaped(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = args;
        _ = ctx;
        _ = env;
        // Check if value is Markup type (escaped/safe)
        return switch (val) {
            .markup => true,
            else => false,
        };
    }

    /// Reports whether a value is in a container (test version of the `in` operator).
    ///
    /// - `val`: Value to look for.
    /// - `args`: The container, first: a list (element equality), dict (key), or string
    ///   (substring); with none the test is false.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is found; false for any other container or when stringifying fails.
    pub fn in(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = ctx;
        _ = env;
        if (args.len == 0) {
            return false;
        }
        const container = args[0];
        return switch (container) {
            .list => |l| {
                for (l.items.items) |item| {
                    if (val.isEqual(item) catch false) {
                        return true;
                    }
                }
                return false;
            },
            .dict => |d| {
                const val_str = val.toString(std.heap.page_allocator) catch return false;
                defer std.heap.page_allocator.free(val_str);
                return d.map.contains(val_str);
            },
            .string => |s| {
                const val_str = val.toString(std.heap.page_allocator) catch return false;
                defer std.heap.page_allocator.free(val_str);
                return std.mem.find(u8, s, val_str) != null;
            },
            else => false,
        };
    }

    /// Reports whether a filter exists by name; always false here.
    ///
    /// Environment-specific behavior is registered by Environment, which replaces this.
    ///
    /// - `val`: Unused.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: False.
    pub fn filter(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = val;
        _ = args;
        _ = ctx;
        _ = env;
        return false;
    }

    /// Reports whether a test exists by name; always false here.
    ///
    /// Environment-specific behavior is registered by Environment, which replaces this.
    ///
    /// - `val`: Unused.
    /// - `args`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: False.
    pub fn @"test"(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = val;
        _ = args;
        _ = ctx;
        _ = env;
        return false;
    }

    // ============================================================================
    // Comparison Tests (Jinja2 operator aliases)
    // ============================================================================

    /// Reports whether a value is less than another (matches Jinja2 operator.lt).
    ///
    /// Compares as integers when both convert (a float truncates, so `1.5 is lt 1.9`
    /// compares 1 with 1), else as floats when both convert, else bytewise when
    /// both are strings; any other pairing is false.
    ///
    /// Usage: `{{ 1 is lt 2 }}`, `{{ 1 is lt(2) }}`, `{{ 1 is lessthan 2 }}` -> True.
    ///
    /// - `val`: Left operand.
    /// - `args`: The right operand, first; with none the test is false.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is less than the operand.
    pub fn lt(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = ctx;
        _ = env;
        if (args.len == 0) return false;

        // Try integer comparison first
        const left_int = val.toInteger();
        const right_int = args[0].toInteger();
        if (left_int != null and right_int != null) {
            return left_int.? < right_int.?;
        }

        // Fall back to float comparison (more general)
        const left_float = val.toFloat();
        const right_float = args[0].toFloat();
        if (left_float != null and right_float != null) {
            return left_float.? < right_float.?;
        }

        // String comparison
        switch (val) {
            .string => |left_str| {
                switch (args[0]) {
                    .string => |right_str| {
                        return std.mem.order(u8, left_str, right_str) == .lt;
                    },
                    else => return false,
                }
            },
            else => return false,
        }
    }

    /// Reports whether a value is less than or equal to another (matches Jinja2 operator.le).
    ///
    /// Compares as integers when both convert (a float truncates, so `1.5 is lt 1.9`
    /// compares 1 with 1), else as floats when both convert, else bytewise when
    /// both are strings; any other pairing is false.
    ///
    /// Usage: `{{ 2 is le 2 }}`, `{{ 2 is le(2) }}` -> True.
    ///
    /// - `val`: Left operand.
    /// - `args`: The right operand, first; with none the test is false.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is less than or equal to the operand.
    pub fn le(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = ctx;
        _ = env;
        if (args.len == 0) return false;

        // Try integer comparison first
        const left_int = val.toInteger();
        const right_int = args[0].toInteger();
        if (left_int != null and right_int != null) {
            return left_int.? <= right_int.?;
        }

        // Fall back to float comparison
        const left_float = val.toFloat();
        const right_float = args[0].toFloat();
        if (left_float != null and right_float != null) {
            return left_float.? <= right_float.?;
        }

        // String comparison
        switch (val) {
            .string => |left_str| {
                switch (args[0]) {
                    .string => |right_str| {
                        const order = std.mem.order(u8, left_str, right_str);
                        return order == .lt or order == .eq;
                    },
                    else => return false,
                }
            },
            else => return false,
        }
    }

    /// Reports whether a value is greater than another (matches Jinja2 operator.gt).
    ///
    /// Compares as integers when both convert (a float truncates, so `1.5 is lt 1.9`
    /// compares 1 with 1), else as floats when both convert, else bytewise when
    /// both are strings; any other pairing is false.
    ///
    /// Usage: `{{ 2 is gt 1 }}`, `{{ 2 is gt(1) }}`, `{{ 2 is greaterthan 1 }}` -> True.
    ///
    /// - `val`: Left operand.
    /// - `args`: The right operand, first; with none the test is false.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is greater than the operand.
    pub fn gt(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = ctx;
        _ = env;
        if (args.len == 0) return false;

        // Try integer comparison first
        const left_int = val.toInteger();
        const right_int = args[0].toInteger();
        if (left_int != null and right_int != null) {
            return left_int.? > right_int.?;
        }

        // Fall back to float comparison
        const left_float = val.toFloat();
        const right_float = args[0].toFloat();
        if (left_float != null and right_float != null) {
            return left_float.? > right_float.?;
        }

        // String comparison
        switch (val) {
            .string => |left_str| {
                switch (args[0]) {
                    .string => |right_str| {
                        return std.mem.order(u8, left_str, right_str) == .gt;
                    },
                    else => return false,
                }
            },
            else => return false,
        }
    }

    /// Reports whether a value is greater than or equal to another (matches Jinja2 operator.ge).
    ///
    /// Compares as integers when both convert (a float truncates, so `1.5 is lt 1.9`
    /// compares 1 with 1), else as floats when both convert, else bytewise when
    /// both are strings; any other pairing is false.
    ///
    /// Usage: `{{ 2 is ge 2 }}`, `{{ 2 is ge(2) }}` -> True.
    ///
    /// - `val`: Left operand.
    /// - `args`: The right operand, first; with none the test is false.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether `val` is greater than or equal to the operand.
    pub fn ge(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = ctx;
        _ = env;
        if (args.len == 0) return false;

        // Try integer comparison first
        const left_int = val.toInteger();
        const right_int = args[0].toInteger();
        if (left_int != null and right_int != null) {
            return left_int.? >= right_int.?;
        }

        // Fall back to float comparison
        const left_float = val.toFloat();
        const right_float = args[0].toFloat();
        if (left_float != null and right_float != null) {
            return left_float.? >= right_float.?;
        }

        // String comparison
        switch (val) {
            .string => |left_str| {
                switch (args[0]) {
                    .string => |right_str| {
                        const order = std.mem.order(u8, left_str, right_str);
                        return order == .gt or order == .eq;
                    },
                    else => return false,
                }
            },
            else => return false,
        }
    }

    /// Reports whether a value differs from another (matches Jinja2 operator.ne).
    ///
    /// Usage: `{{ 1 is ne 2 }}`, `{{ 1 is ne(2) }}` -> True.
    ///
    /// - `val`: Value under test.
    /// - `args`: The comparand, first; with none the test is false.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether the two do not compare equal; a comparison error counts as equal.
    pub fn ne(val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
        _ = ctx;
        _ = env;
        if (args.len == 0) return false;
        return !(val.isEqual(args[0]) catch false);
    }
};
