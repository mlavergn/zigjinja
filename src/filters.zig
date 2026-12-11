//! Jinja2-compatible Template Filters
//!
//! This module provides the filter system for Jinja templates. Filters are functions
//! that transform values in templates using the pipe (`|`) operator.
//!
//! # Filter Syntax
//!
//! ```jinja
//! {{ value | filter_name }}
//! {{ value | filter_name(arg1, arg2) }}
//! {{ value | filter1 | filter2 | filter3 }}
//! ```
//!
//! # Built-in Filters
//!
//! ## String Filters
//! - `capitalize` - Capitalize first character
//! - `lower` - Convert to lowercase
//! - `upper` - Convert to uppercase
//! - `title` - Titlecase string
//! - `trim` / `lstrip` / `rstrip` - Remove whitespace
//! - `startswith` / `endswith` - Test string prefixes and suffixes
//! - `escape` - HTML escape
//! - `truncate` - Truncate to length
//! - `wordwrap` - Wrap text at width
//! - `center` - Center in width
//! - `indent` - Add indentation
//! - `replace` - Replace substring
//! - `striptags` - Remove HTML tags
//! - `urlencode` - URL encode
//! - `format` - String formatting
//!
//! ## List/Sequence Filters
//! - `first` / `last` - Get first/last element
//! - `join` - Join with separator
//! - `sort` - Sort items
//! - `reverse` - Reverse order
//! - `unique` - Remove duplicates
//! - `batch` - Group into batches
//! - `slice` - Get slice of items
//! - `map` - Apply function to items
//! - `select` / `reject` - Filter items
//! - `selectattr` / `rejectattr` - Filter by attribute
//!
//! ## Number Filters
//! - `abs` - Absolute value
//! - `int` / `float` - Convert to number
//! - `round` - Round to precision
//! - `min` / `max` - Minimum/maximum
//! - `sum` - Sum of items
//!
//! ## Dict Filters
//! - `dictsort` - Sort dict by key/value
//! - `items` - Get key-value pairs
//!
//! ## Other Filters
//! - `default` - Default if undefined/empty
//! - `length` / `count` - Get length
//! - `safe` - Mark as already escaped
//! - `tojson` - Convert to JSON
//! - `pprint` - Pretty print
//! - `random` - Random element
//! - `filesizeformat` - Format file size
//! - `groupby` - Group items by attribute
//!
//! # Custom Filters
//!
//! ```zig
//! fn myFilter(
//!     allocator: std.mem.Allocator,
//!     val: jinja.Value,
//!     args: []jinja.Value,
//!     kwargs: *const std.StringHashMap(jinja.Value),
//!     ctx: ?*anyopaque,
//!     env: ?*anyopaque,
//! ) jinja.filters.FilterError!jinja.Value {
//!     // Transform value
//!     return jinja.Value{ .string = try allocator.dupe(u8, "result") };
//! }
//!
//! try env.addFilter("myfilter", myFilter);
//! ```

const std = @import("std");
const exceptions = @import("exceptions.zig");
const value_mod = @import("value.zig");
const PassArg = @import("pass_arg.zig").PassArg;
const value_format = @import("value_format.zig");
const support = @import("filter_support.zig");
const html_escape = @import("html_escape.zig");
const time = @import("time.zig");
const tests_mod = @import("tests.zig");
const llama_repr = @import("llama_repr.zig");
const environment_mod = @import("environment.zig");

/// Re-export Value type for convenience
pub const Value = value_mod.Value;

/// Error type for filter functions
pub const FilterError = exceptions.TemplateError || std.mem.Allocator.Error || error{ Overflow, InvalidCharacter };

const createList = support.createList;
const attributeTruthy = support.attributeTruthy;
const appendOwnedCopy = support.appendOwnedCopy;
const appendOwnedString = support.appendOwnedString;
const deinitGroups = support.deinitGroups;

/// The test named `name`: the environment's, which holds the builtins and any
/// the caller registered, or a builtin when there is no environment.
///
/// - `env`: The environment, if any.
/// - `name`: The test's name, as written.
/// - Returns: The test, or null when none has that name.
fn testNamed(env: ?*anyopaque, name: []const u8) ?tests_mod.TestFn {
    if (env) |e| return @as(*environment_mod.Environment, @ptrCast(@alignCast(e))).getTestFn(name);
    return tests_mod.BuiltinTestMap.get(name);
}

/// The filter named `name`: the environment's, which holds the builtins and
/// any the caller registered, or a builtin when there is no environment.
///
/// - `env`: The environment, if any.
/// - `name`: The filter's name, as written.
/// - Returns: The filter, or null when none has that name.
fn filterNamed(env: ?*anyopaque, name: []const u8) ?FilterFn {
    if (env) |e| return @as(*environment_mod.Environment, @ptrCast(@alignCast(e))).getFilterFn(name);
    return BuiltinFilterMap.get(name);
}

/// `select`/`reject` outside llama.cpp semantics: the items that pass the
/// named test with its arguments, or that are truthy without one, or with
/// `reject` the items that do not, as Jinja2's `select_or_reject` keeps them.
///
/// - `allocator`: Allocator the result is drawn from.
/// - `val`: The list to filter.
/// - `args`: An optional test name, then that test's arguments.
/// - `ctx`: Passed to the test.
/// - `env`: The environment the test is looked up in and passed.
/// - `reject`: True to keep the items that fail.
/// - Returns: A new list, owned by the caller; empty for none or undefined,
///   a deep copy of any other non-list; fails with `error.TypeError` on a
///   non-string test name and `error.RuntimeError` on an unknown one.
fn selectOrReject(allocator: std.mem.Allocator, val: Value, args: []Value, ctx: ?*anyopaque, env: ?*anyopaque, reject: bool) FilterError!Value {
    const test_fn: ?tests_mod.TestFn = if (args.len == 0) null else switch (args[0]) {
        .string => |name| testNamed(env, name) orelse return exceptions.TemplateError.RuntimeError,
        else => return exceptions.TemplateError.TypeError,
    };
    const test_args = if (args.len > 0) args[1..] else args;
    return switch (val) {
        .list => |l| {
            const result_list = try createList(allocator, l.items.items.len);
            errdefer (Value{ .list = result_list }).deinit(allocator);
            for (l.items.items) |item| {
                const passes = if (test_fn) |f| f(item, test_args, ctx, env) else item.isTruthy() catch false;
                if (passes != reject) try appendOwnedCopy(allocator, result_list, item);
            }
            return Value{ .list = result_list };
        },
        // Nothing to filter: llama.cpp's none and undefined give an empty list.
        .null, .undefined => Value{ .list = try createList(allocator, 0) },
        else => try val.deepCopy(allocator),
    };
}

/// `selectattr(attr)` and `selectattr(attr, test, *args)`: whether `item`'s
/// attribute is truthy, or passes the named built-in test with `args`. A
/// missing attribute is undefined, as in Jinja2.
fn attributeMatches(item: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) FilterError!bool {
    if (args.len == 0 or args[0] != .string) return exceptions.TemplateError.TypeError;
    if (args.len == 1) return attributeTruthy(item, args[0].string);
    if (args[1] != .string) return exceptions.TemplateError.TypeError;
    const test_fn = testNamed(env, args[1].string) orelse return exceptions.TemplateError.RuntimeError;
    const attr: Value = switch (item) {
        .dict => |dict| dict.get(args[0].string) orelse .{ .undefined = .{ .name = args[0].string, .behavior = .lenient } },
        else => .{ .undefined = .{ .name = args[0].string, .behavior = .lenient } },
    };
    return test_fn(attr, args[2..], ctx, env);
}

/// Filter function signature.
///
/// Takes value, args, kwargs, optional context, optional environment, and returns filtered value
///
/// Error set includes:
/// - `TemplateError` - template-level errors (invalid argument, etc.)
/// - `std.mem.Allocator.Error` - memory allocation failures
/// - `error.Overflow` / `error.InvalidCharacter` - numeric conversion errors
///
/// # Arguments
/// - `allocator` - Memory allocator for the filter
/// - `val` - The value being filtered (left side of |)
/// - `args` - Positional arguments passed to the filter
/// - `kwargs` - Keyword arguments passed to the filter (e.g., tojson(indent=4))
/// - `ctx` - Optional template context
/// - `env` - Optional environment
pub const FilterFn = *const fn (allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) FilterError!Value;

/// Async filter function signature
///
/// Currently uses the same signature as `FilterFn` because Zig's async model
/// differs from Python's async/await. See `async_utils.zig` for details.
///
/// ## Python vs Zig Async
///
/// Python Jinja2:
/// ```python
/// @pass_environment
/// async def do_async_filter(env, value, *args):
///     result = await some_async_operation(value)
///     return result
/// ```
///
/// Zig (callback-based):
/// ```zig
/// // Use async_utils.executeAsyncFilter for callback-based execution
/// async_utils.executeAsyncFilter(filter, allocator, val, args, ctx, env, callback);
/// ```
///
/// For true async support, use the callback utilities in `async_utils.zig`.
pub const AsyncFilterFn = FilterFn;

/// A registered filter: its name, implementation, and calling convention.
pub const Filter = struct {
    /// Name the filter is invoked by after `|`.
    name: []const u8,
    /// Synchronous implementation.
    func: FilterFn,
    /// Optional async filter function (used when enable_async is true)
    async_func: ?AsyncFilterFn = null,
    /// What argument should be passed to this filter (context, eval_context, environment)
    pass_arg: PassArg = .none,
    /// Whether this filter is marked as internal (shouldn't appear in tracebacks)
    is_internal: bool = false,
    /// Whether this filter supports async execution
    is_async: bool = false,

    const Self = @This();

    /// Creates a synchronous filter with no pass argument.
    ///
    /// - `name`: Name the filter is invoked by; borrowed, not copied.
    /// - `func`: Implementation.
    /// - Returns: The definition.
    pub fn init(name: []const u8, func: FilterFn) Self {
        return Self{
            .name = name,
            .func = func,
            .async_func = null,
            .pass_arg = .none,
            .is_internal = false,
            .is_async = false,
        };
    }

    /// Create an async filter, used when async rendering is enabled.
    ///
    /// - `name`: Name the filter is invoked by; borrowed, not copied.
    /// - `func`: Synchronous implementation.
    /// - `async_func`: Implementation used under async rendering.
    /// - Returns: The definition, with `is_async` set.
    pub fn initAsync(name: []const u8, func: FilterFn, async_func: AsyncFilterFn) Self {
        return Self{
            .name = name,
            .func = func,
            .async_func = async_func,
            .pass_arg = .none,
            .is_internal = false,
            .is_async = true,
        };
    }

    /// Create a filter with pass argument decorator.
    ///
    /// - `name`: Name the filter is invoked by; borrowed, not copied.
    /// - `func`: Implementation.
    /// - `pass_arg`: What the caller passes it (context, eval_context, environment).
    /// - Returns: The definition.
    pub fn withPassArg(name: []const u8, func: FilterFn, pass_arg: PassArg) Self {
        return Self{
            .name = name,
            .func = func,
            .async_func = null,
            .pass_arg = pass_arg,
            .is_internal = false,
            .is_async = false,
        };
    }

    /// Create a filter with an explicit internal flag.
    ///
    /// - `name`: Name the filter is invoked by; borrowed, not copied.
    /// - `func`: Implementation.
    /// - `is_internal`: Whether the filter is hidden from tracebacks.
    /// - Returns: The definition.
    pub fn withInternal(name: []const u8, func: FilterFn, is_internal: bool) Self {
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

/// Compile-time interned map for O(1) builtin filter lookup.
///
/// This is a performance optimization for the most frequently used filters.
pub const BuiltinFilterMap = std.StaticStringMap(FilterFn).initComptime(.{
    .{ "abs", BuiltinFilters.abs },
    .{ "capitalize", BuiltinFilters.capitalize },
    .{ "default", BuiltinFilters.default },
    .{ "d", BuiltinFilters.default }, // alias
    .{ "lower", BuiltinFilters.lower },
    .{ "upper", BuiltinFilters.upper },
    .{ "length", BuiltinFilters.length },
    .{ "reverse", BuiltinFilters.reverse },
    .{ "replace", BuiltinFilters.replace },
    .{ "split", BuiltinFilters.split },
    .{ "startswith", BuiltinFilters.startswith },
    .{ "endswith", BuiltinFilters.endswith },
    .{ "trim", BuiltinFilters.trim },
    .{ "lstrip", BuiltinFilters.lstrip },
    .{ "rstrip", BuiltinFilters.rstrip },
    .{ "attr", BuiltinFilters.attr },
    .{ "center", BuiltinFilters.center },
    .{ "escape", BuiltinFilters.escape },
    .{ "e", BuiltinFilters.escape }, // alias
    .{ "forceescape", BuiltinFilters.forceescape },
    .{ "format", BuiltinFilters.format },
    .{ "indent", BuiltinFilters.indent },
    .{ "join", BuiltinFilters.join },
    .{ "striptags", BuiltinFilters.striptags },
    .{ "title", BuiltinFilters.title },
    .{ "truncate", BuiltinFilters.truncate },
    .{ "urlencode", BuiltinFilters.urlencode },
    .{ "urlize", BuiltinFilters.urlize },
    .{ "wordcount", BuiltinFilters.wordcount },
    .{ "wordwrap", BuiltinFilters.wordwrap },
    .{ "xmlattr", BuiltinFilters.xmlattr },
    .{ "batch", BuiltinFilters.batch },
    .{ "first", BuiltinFilters.first },
    .{ "last", BuiltinFilters.last },
    .{ "list", BuiltinFilters.list },
    .{ "map", BuiltinFilters.map },
    .{ "reject", BuiltinFilters.reject },
    .{ "rejectattr", BuiltinFilters.rejectattr },
    .{ "select", BuiltinFilters.select },
    .{ "selectattr", BuiltinFilters.selectattr },
    .{ "slice", BuiltinFilters.slice },
    .{ "sort", BuiltinFilters.sort },
    .{ "sum", BuiltinFilters.sum },
    .{ "unique", BuiltinFilters.unique },
    .{ "float", BuiltinFilters.float },
    .{ "int", BuiltinFilters.int },
    .{ "round", BuiltinFilters.round },
    .{ "min", BuiltinFilters.min },
    .{ "max", BuiltinFilters.max },
    .{ "dictsort", BuiltinFilters.dictsort },
    .{ "items", BuiltinFilters.items },
    .{ "count", BuiltinFilters.count },
    .{ "filesizeformat", BuiltinFilters.filesizeformat },
    .{ "groupby", BuiltinFilters.groupby },
    .{ "pprint", BuiltinFilters.pprint },
    .{ "random", BuiltinFilters.random },
    .{ "safe", BuiltinFilters.safe },
    .{ "string", BuiltinFilters.string },
    .{ "tojson", BuiltinFilters.tojson },
    .{ "mark_safe", BuiltinFilters.markSafe },
    .{ "mark_unsafe", BuiltinFilters.markUnsafe },
});

/// Fast path for looking up builtin filters in the comptime map.
///
/// - `name`: Filter name as written after `|`.
/// - Returns: The builtin implementation, or null if the filter is not a builtin
///   (requires dynamic lookup).
pub inline fn getBuiltinFilter(name: []const u8) ?FilterFn {
    return BuiltinFilterMap.get(name);
}

/// Built-in filters, each a `FilterFn`.
/// One parameter of a builtin filter: its Jinja2 name, and the value it takes
/// when a later parameter is given and it is not, or null for one Jinja2
/// requires.
const FilterParam = struct {
    /// Jinja2's name for the parameter.
    name: []const u8,
    /// The value an omitted parameter takes; null when it is required.
    default: ?Value = null,
};

/// Binds a builtin filter's keyword arguments to the positions it reads, as
/// Python binds a call: `truncate(end='!')` reads as `truncate(255, false,
/// '!')`, a parameter skipped before the last one given taking its default.
/// Keywords that name no parameter are left in `kwargs` for the filter.
///
/// - `slots`: Storage for the bound arguments, `params.len` long.
/// - `args`: The positional arguments; borrowed, as is everything returned.
/// - `kwargs`: The keyword arguments; borrowed.
/// - `env`: The environment, if any; under `llama_cpp_semantics` nothing is bound.
/// - `params`: The filter's parameters in Jinja2's order.
/// - Returns: `args` when no keyword names an unfilled parameter, else the
///   bound arguments in `slots`; fails with `error.TypeError` for a parameter
///   given both by position and by keyword, or a required one skipped.
fn bindKeywords(slots: []Value, args: []Value, kwargs: *const std.StringHashMap(Value), env: ?*anyopaque, comptime params: []const FilterParam) FilterError![]Value {
    // llama.cpp's builtins bind their own arguments (`llamaArg`)
    if (kwargs.count() == 0 or BuiltinFilters.llamaMode(env)) return args;
    for (params[0..@min(args.len, params.len)]) |param| {
        if (kwargs.contains(param.name)) return exceptions.TemplateError.TypeError;
    }
    if (args.len >= params.len) return args;

    var bound = args.len;
    for (params[args.len..], args.len..) |param, i| {
        if (kwargs.get(param.name)) |given| {
            slots[i] = given;
            bound = i + 1;
        }
    }
    if (bound == args.len) return args;
    @memcpy(slots[0..args.len], args);
    for (params[args.len..bound], args.len..) |param, i| {
        if (!kwargs.contains(param.name)) slots[i] = param.default orelse return exceptions.TemplateError.TypeError;
    }
    return slots[0..bound];
}

pub const BuiltinFilters = struct {
    /// Return the absolute value of a number.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: Number, or a value convertible to one.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A float for a float or float-like string, else an integer; a non-number comes back as a deep copy, owned by the caller.
    pub fn abs(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        // Check if it's a float first to preserve float type
        if (val == .float) {
            const float_val = val.float;
            const abs_val = if (float_val < 0) -float_val else float_val;
            return Value{ .float = abs_val };
        }

        // Check if it's an integer
        if (val == .integer) {
            const num = val.integer;
            const abs_val = if (num < 0) -num else num;
            return Value{ .integer = abs_val };
        }

        // Try to convert to number
        const num = val.toInteger() orelse {
            const float_val = val.toFloat() orelse {
                // If not a number, return as-is
                return try val.deepCopy(allocator);
            };
            const abs_val = if (float_val < 0) -float_val else float_val;
            return Value{ .float = abs_val };
        };

        const abs_val = if (num < 0) -num else num;
        return Value{ .integer = abs_val };
    }

    /// Capitalize the first character of a string and lowercase the rest (ASCII).
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller.
    pub fn capitalize(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        if (str.len == 0) {
            return Value{ .string = try allocator.dupe(u8, "") };
        }

        var result = try allocator.alloc(u8, str.len);
        errdefer allocator.free(result);

        result[0] = std.ascii.toUpper(str[0]);
        for (str[1..], 1..) |c, i| {
            result[i] = std.ascii.toLower(c);
        }

        return Value{ .string = result };
    }

    /// Return a default value if the value is missing.
    ///
    /// `default(value, default_value='', boolean=false)`: only an undefined
    /// value is replaced -- or, with `boolean`, any falsy one. None counts as
    /// missing, as in llama.cpp's engine (`default_value`, value.cpp); Jinja2
    /// keeps it. `false`, `0` and `''` are values and stay.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input.
    /// - `raw_args`: `default_value`, then `boolean`, by position.
    /// - `kwargs`: The same by name; a keyword `boolean` takes precedence over the positional one.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A deep copy of the default (`''` when none is given) or of `val`, owned by the caller.
    pub fn default(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        var arg_slots: [2]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{ .{ .name = "default_value", .default = .{ .string = "" } }, .{ .name = "boolean", .default = .{ .boolean = false } } });
        _ = ctx;

        // `default(value, default_value='', boolean=false)`: only an undefined
        // value is replaced -- or, with `boolean`, any falsy one. None counts as
        // missing, as in llama.cpp's engine (`default_value`, value.cpp); Jinja2
        // keeps it. `false`, `0` and `''` are values and stay.
        const check_bool = if (kwargs.get("boolean")) |flag|
            flag.isTruthy() catch false
        else if (args.len > 1)
            args[1].isTruthy() catch false
        else
            false;
        const missing = if (check_bool) !(val.isTruthy() catch false) else (val == .undefined or val == .null);
        if (missing) {
            if (args.len > 0) {
                // Return a deep copy to avoid ownership issues
                return try args[0].deepCopy(allocator);
            }
            return Value{ .string = try allocator.dupe(u8, "") };
        }

        // Return a deep copy of the original value to avoid ownership issues
        return try val.deepCopy(allocator);
    }

    /// Convert string to lowercase (ASCII).
    ///
    /// Phase 4 optimized: input already lowercase skips the second allocation.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller; the stringified input itself when nothing needed changing.
    pub fn lower(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        const str = try val.toString(allocator);

        // FAST PATH: Check if already lowercase
        var needs_change = false;
        for (str) |c| {
            if (std.ascii.isUpper(c)) {
                needs_change = true;
                break;
            }
        }

        if (!needs_change) {
            // Already lowercase - return as-is
            return Value{ .string = str };
        }

        // SLOW PATH: Allocate and convert
        defer allocator.free(str);
        const result = try allocator.alloc(u8, str.len);
        for (str, 0..) |c, i| {
            result[i] = std.ascii.toLower(c);
        }

        return Value{ .string = result };
    }

    /// Convert string to uppercase (ASCII).
    ///
    /// Phase 4 optimized: input already uppercase skips the second allocation.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller; the stringified input itself when nothing needed changing.
    pub fn upper(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        const str = try val.toString(allocator);

        // FAST PATH: Check if already uppercase
        var needs_change = false;
        for (str) |c| {
            if (std.ascii.isLower(c)) {
                needs_change = true;
                break;
            }
        }

        if (!needs_change) {
            // Already uppercase - return as-is
            return Value{ .string = str };
        }

        // SLOW PATH: Allocate and convert
        defer allocator.free(str);
        const result = try allocator.alloc(u8, str.len);
        for (str, 0..) |c, i| {
            result[i] = std.ascii.toUpper(c);
        }

        return Value{ .string = result };
    }

    /// Return length of a string, list, dict, or custom object.
    ///
    /// - `val`: The filter's input.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: The length as an integer; zero for any other type.
    pub fn length(_: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        const len = val.length();
        return Value{ .integer = @intCast(len) };
    }

    /// Reverse a sequence, as Jinja2's `reverse` does: a list's items, a
    /// string's code points, a mapping's keys.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A reversed list of copies, or a reversed string, owned by the caller; an empty list for undefined; fails with `error.TypeError` for a value that is no sequence.
    pub fn reverse(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        switch (val) {
            .list => |l| {
                const elements = l.items.items;
                const result = try createList(allocator, elements.len);
                errdefer (Value{ .list = result }).deinit(allocator);
                var i = elements.len;
                while (i > 0) {
                    i -= 1;
                    result.items.appendAssumeCapacity(try elements[i].deepCopy(allocator));
                }
                return .{ .list = result };
            },
            .dict => |d| {
                const keys = d.map.keys();
                const result = try createList(allocator, keys.len);
                errdefer (Value{ .list = result }).deinit(allocator);
                var i = keys.len;
                while (i > 0) {
                    i -= 1;
                    result.items.appendAssumeCapacity(try d.keyValue(allocator, keys[i]));
                }
                return .{ .list = result };
            },
            .string => |text| return .{ .string = try reverseCodepoints(allocator, text) },
            .markup => |markup| {
                const content = try reverseCodepoints(allocator, markup.content);
                errdefer allocator.free(content);
                const reversed = try allocator.create(value_mod.Markup);
                reversed.* = .{ .content = content };
                return .{ .markup = reversed };
            },
            .undefined => return .{ .list = try createList(allocator, 0) },
            else => return exceptions.TemplateError.TypeError,
        }
    }

    /// A string with its code points in reverse order, as Python's `s[::-1]`
    /// gives it; bytes of malformed UTF-8 are reversed one by one.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `text`: The string; borrowed.
    /// - Returns: The reversed string, owned by the caller.
    fn reverseCodepoints(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
        const result = try allocator.alloc(u8, text.len);
        var read: usize = 0;
        var write = text.len;
        while (read < text.len) {
            const len = std.unicode.utf8ByteSequenceLength(text[read]) catch 1;
            const step = if (read + len <= text.len and std.unicode.utf8ValidateSlice(text[read .. read + len])) len else 1;
            write -= step;
            @memcpy(result[write .. write + step], text[read .. read + step]);
            read += step;
        }
        return result;
    }

    /// Replace every occurrence of old with new.
    ///
    /// An empty `old` inserts `new` at every boundary, as Python/Jinja does.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `raw_args`: `old`, then `new`, both stringified.
    /// - `kwargs`: `old` and `new` by name.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller; a deep copy of `val` when fewer than two arguments are given.
    pub fn replace(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        var arg_slots: [2]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{ .{ .name = "old" }, .{ .name = "new" } });
        _ = ctx;

        if (args.len < 2) {
            return try val.deepCopy(allocator);
        }

        const str = try val.toString(allocator);
        defer allocator.free(str);

        const old_str_val = try args[0].toString(allocator);
        defer allocator.free(old_str_val);

        const new_str_val = try args[1].toString(allocator);
        defer allocator.free(new_str_val);

        if (old_str_val.len > 0) {
            return Value{ .string = try std.mem.replaceOwned(u8, allocator, str, old_str_val, new_str_val) };
        }

        // Python/Jinja inserts the replacement at every boundary for an empty needle.
        var result = std.ArrayList(u8).empty;
        defer result.deinit(allocator);
        try result.ensureTotalCapacity(allocator, str.len + (str.len + 1) * new_str_val.len);
        result.appendSliceAssumeCapacity(new_str_val);
        for (str) |byte| {
            result.appendAssumeCapacity(byte);
            result.appendSliceAssumeCapacity(new_str_val);
        }
        return Value{ .string = try result.toOwnedSlice(allocator) };
    }

    inline fn splitExplicit(allocator: std.mem.Allocator, str: []const u8, sep: []const u8, maxsplit: i64) !Value {
        const separator_count = std.mem.count(u8, str, sep);
        const split_limit = if (maxsplit < 0)
            separator_count
        else
            @min(separator_count, std.math.cast(usize, maxsplit) orelse std.math.maxInt(usize));
        const capacity = std.math.add(usize, split_limit, 1) catch return error.OutOfMemory;
        const result_list = try createList(allocator, capacity);
        errdefer result_list.deinit(allocator);

        var splits: i64 = 0;
        var start: usize = 0;
        while (std.mem.findPos(u8, str, start, sep)) |idx| {
            if (maxsplit >= 0 and splits >= maxsplit) break;
            try appendOwnedString(allocator, result_list, str[start..idx]);
            start = idx + sep.len;
            splits += 1;
        }
        try appendOwnedString(allocator, result_list, str[start..]);
        return .{ .list = result_list };
    }

    inline fn splitWhitespace(allocator: std.mem.Allocator, str: []const u8, maxsplit: i64) !Value {
        const max_items: ?usize = if (maxsplit < 0) null else limit: {
            const converted = std.math.cast(usize, maxsplit) orelse std.math.maxInt(usize);
            break :limit std.math.add(usize, converted, 1) catch std.math.maxInt(usize);
        };
        var capacity: usize = 0;
        var capacity_iter = std.mem.tokenizeAny(u8, str, " \t\n\r");
        while (capacity_iter.next()) |_| {
            capacity += 1;
            if (max_items) |limit| {
                if (capacity >= limit) break;
            }
        }
        const result_list = try createList(allocator, capacity);
        errdefer result_list.deinit(allocator);

        var splits: i64 = 0;
        var iter = std.mem.tokenizeAny(u8, str, " \t\n\r");
        while (iter.next()) |token| {
            if (maxsplit >= 0 and splits >= maxsplit) {
                const rest = std.mem.trimStart(u8, str[iter.index - token.len ..], " \t\n\r");
                try appendOwnedString(allocator, result_list, rest);
                break;
            }
            try appendOwnedString(allocator, result_list, token);
            splits += 1;
        }
        return .{ .list = result_list };
    }

    /// Split a string into a list, following Python str.split semantics.
    ///
    /// With a separator, split on every occurrence and keep empty segments;
    /// with no separator (or none), split on whitespace runs and drop empties.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `raw_args`: `sep`, stringified, then `maxsplit` (negative means unlimited).
    /// - `kwargs`: `sep` and `maxsplit` by name.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A list of owned strings, owned by the caller; fails with `error.TypeError` on an empty separator.
    pub fn split(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        var arg_slots: [2]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{ .{ .name = "sep", .default = .{ .null = {} } }, .{ .name = "maxsplit", .default = .{ .integer = -1 } } });
        _ = ctx;

        const str = try val.toString(allocator);
        defer allocator.free(str);
        const maxsplit: i64 = if (args.len >= 2) (args[1].toInteger() orelse -1) else -1;

        const has_sep = args.len >= 1 and args[0] != .null and args[0] != .undefined;
        if (!has_sep) return splitWhitespace(allocator, str, maxsplit);

        const sep = try args[0].toString(allocator);
        defer allocator.free(sep);
        if (sep.len == 0) return exceptions.TemplateError.TypeError;
        return splitExplicit(allocator, str, sep, maxsplit);
    }

    fn normalizeStringStart(raw: i64, len: usize) ?usize {
        const signed_len: i64 = @intCast(len);
        if (raw > signed_len) return null;
        return @intCast(@max(if (raw < 0) signed_len + raw else raw, 0));
    }

    fn normalizeStringEnd(raw: i64, len: usize) usize {
        const signed_len: i64 = @intCast(len);
        return @intCast(std.math.clamp(if (raw < 0) signed_len + raw else raw, 0, signed_len));
    }

    fn stringHasAffix(allocator: std.mem.Allocator, val: Value, args: []Value, comptime suffix: bool) !Value {
        if (args.len == 0 or args.len > 3) return exceptions.TemplateError.TypeError;

        const str = try val.toString(allocator);
        defer allocator.free(str);
        const affix = try args[0].toString(allocator);
        defer allocator.free(affix);

        const start = if (args.len >= 2)
            normalizeStringStart(args[1].toInteger() orelse return exceptions.TemplateError.TypeError, str.len) orelse return .{ .boolean = false }
        else
            0;
        const end = if (args.len >= 3)
            normalizeStringEnd(args[2].toInteger() orelse return exceptions.TemplateError.TypeError, str.len)
        else
            str.len;
        if (start > end) return .{ .boolean = false };

        const window = str[start..end];
        return .{ .boolean = if (suffix)
            std.mem.endsWith(u8, window, affix)
        else
            std.mem.startsWith(u8, window, affix) };
    }

    /// Python-style string prefix predicate, including optional start/end bounds.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: `prefix`, stringified, then optional `start` and `end`; negatives count from the end.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether the bounded window starts with the prefix; fails with `error.TypeError` on no prefix, more than three arguments, or a non-integer bound.
    pub fn startswith(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        _ = ctx;
        _ = env;
        return stringHasAffix(allocator, val, args, false);
    }

    /// Python-style string suffix predicate, including optional start/end bounds.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: `suffix`, stringified, then optional `start` and `end`; negatives count from the end.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: Whether the bounded window ends with the suffix; fails with `error.TypeError` on no suffix, more than three arguments, or a non-integer bound.
    pub fn endswith(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        _ = ctx;
        _ = env;
        return stringHasAffix(allocator, val, args, true);
    }

    /// Strip spaces, tabs, and line breaks from both ends.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller.
    pub fn trim(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        const trimmed = std.mem.trim(u8, str, " \t\n\r");
        return Value{ .string = try allocator.dupe(u8, trimmed) };
    }

    /// Strip spaces, tabs, and line breaks from the left.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller.
    pub fn lstrip(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        const trimmed = std.mem.trimStart(u8, str, " \t\n\r");
        return Value{ .string = try allocator.dupe(u8, trimmed) };
    }

    /// Strip spaces, tabs, and line breaks from the right.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller.
    pub fn rstrip(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        const trimmed = std.mem.trimEnd(u8, str, " \t\n\r");
        return Value{ .string = try allocator.dupe(u8, trimmed) };
    }

    // ============================================================================
    // String Filters (Additional)
    // ============================================================================

    /// Get an attribute from an object (for dicts).
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: Dict to read from.
    /// - `raw_args`: Attribute name, stringified.
    /// - `kwargs`: `name` (for `attr`) or `attribute` (for `groupby`) by name.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: The attribute's value borrowed from `val`, not copied; none when `val` is not a dict or lacks the key; a deep copy of `val` when no name is given.
    pub fn attr(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        var arg_slots: [1]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{.{ .name = "name" }});
        _ = ctx;

        if (args.len == 0) {
            return try val.deepCopy(allocator);
        }

        const attr_name_val = try args[0].toString(allocator);
        defer allocator.free(attr_name_val);

        return switch (val) {
            .dict => |d| {
                if (d.get(attr_name_val)) |attr_val| {
                    return attr_val;
                }
                return Value{ .null = {} };
            },
            else => Value{ .null = {} },
        };
    }

    /// Center a string in a field of the given width.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `raw_args`: `width`, clamped to `max_filter_width` (default 80), then a fill string of at least one byte, whose first byte pads.
    /// - `kwargs`: `width` by name.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller; the input unchanged when already as wide.
    pub fn center(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        var arg_slots: [1]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{.{ .name = "width", .default = .{ .integer = 80 } }});
        _ = ctx;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        const raw_width = if (args.len > 0) (args[0].toInteger() orelse 80) else 80;
        const width = std.math.clamp(raw_width, 0, max_filter_width);
        const fill = if (args.len > 1) try args[1].toString(allocator) else null;
        defer if (fill) |f| allocator.free(f);
        // Python's `str.center` takes exactly one fill character
        if (fill) |f| if (f.len == 0) return exceptions.TemplateError.TypeError;
        const fillchar: u8 = if (fill) |f| f[0] else ' ';

        if (width <= @as(i64, @intCast(str.len))) {
            return Value{ .string = try allocator.dupe(u8, str) };
        }

        const padding: usize = @intCast(@divTrunc(width - @as(i64, @intCast(str.len)), 2));
        const total_len: usize = @intCast(width);

        var result = try allocator.alloc(u8, total_len);
        errdefer allocator.free(result);

        // Left padding
        for (0..padding) |i| {
            result[i] = fillchar;
        }

        // String content
        for (str, padding..) |c, i| {
            result[i] = c;
        }

        // Right padding
        for (padding + str.len..total_len) |i| {
            result[i] = fillchar;
        }

        return Value{ .string = result };
    }

    /// HTML escape, with a fast path that skips the copy when nothing needs escaping.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A plain string, owned by the caller; not marked safe.
    pub fn escape(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        const str = try val.toString(allocator);

        // FAST PATH: Check if any escaping is needed
        // This avoids allocation for strings with no special characters
        if (!html_escape.needsEscaping(str, false)) {
            // No escaping needed - return as-is (already allocated by toString)
            return Value{ .string = str };
        }

        // SLOW PATH: Actual escaping needed
        defer allocator.free(str);

        return Value{ .string = try html_escape.escapeOwned(allocator, str, false) };
    }

    /// Force HTML escape (same as escape for now).
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: Passed to `escape`.
    /// - `kwargs`: Passed to `escape`.
    /// - `ctx`: Passed to `escape`.
    /// - `env`: Passed to `escape`.
    /// - Returns: As `escape`.
    pub fn forceescape(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        return escape(allocator, val, args, kwargs, ctx, env);
    }

    /// Formats a string as Jinja2's `format` does, with Python's `%`
    /// operator: `value % args`, or `value % kwargs` for `%(name)s`.
    /// Under `llama_cpp_semantics` it is llama.cpp's, which fills `{}`
    /// placeholders in order.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: Format string, stringified.
    /// - `args`: Values for the conversions, in order.
    /// - `kwargs`: Values for `%(name)` conversions; not with `args`.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` switches to llama.cpp's `{}` placeholders.
    /// - Returns: A new string, owned by the caller; fails with `error.TypeError` when the arguments do not match the conversions, as Python's `%` does.
    pub fn format(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = ctx;
        if (llamaMode(env)) return formatBraces(allocator, val, args);
        if (args.len > 0 and kwargs.count() > 0) return exceptions.TemplateError.TypeError;

        const format_str = try val.toString(allocator);
        defer allocator.free(format_str);
        var result = std.ArrayList(u8).empty;
        defer result.deinit(allocator);
        try result.ensureTotalCapacity(allocator, format_str.len);

        var next_arg: usize = 0;
        var i: usize = 0;
        while (i < format_str.len) {
            const c = format_str[i];
            i += 1;
            if (c != '%') {
                try result.append(allocator, c);
                continue;
            }
            if (i >= format_str.len) return exceptions.TemplateError.TypeError;

            // %(name) takes its value from the keyword arguments
            var named: ?Value = null;
            if (format_str[i] == '(') {
                const close = std.mem.findScalarPos(u8, format_str, i, ')') orelse return exceptions.TemplateError.TypeError;
                named = kwargs.get(format_str[i + 1 .. close]) orelse return exceptions.TemplateError.TypeError;
                i = close + 1;
            }
            var spec: PrintfSpec = .{};
            while (i < format_str.len) : (i += 1) switch (format_str[i]) {
                '-' => spec.left = true,
                '+' => spec.plus = true,
                ' ' => spec.space = true,
                '0' => spec.zero = true,
                '#' => spec.alternate = true,
                else => break,
            };
            while (i < format_str.len and std.ascii.isDigit(format_str[i])) : (i += 1) spec.width = spec.width * 10 + (format_str[i] - '0');
            if (i < format_str.len and format_str[i] == '.') {
                i += 1;
                var precision: usize = 0;
                while (i < format_str.len and std.ascii.isDigit(format_str[i])) : (i += 1) precision = precision * 10 + (format_str[i] - '0');
                spec.precision = precision;
            }
            if (i >= format_str.len) return exceptions.TemplateError.TypeError;
            const conversion = format_str[i];
            i += 1;
            if (conversion == '%') {
                try result.append(allocator, '%');
                continue;
            }

            const arg = named orelse blk: {
                if (kwargs.count() > 0 or next_arg >= args.len) return exceptions.TemplateError.TypeError;
                next_arg += 1;
                break :blk args[next_arg - 1];
            };
            try appendPrintf(allocator, &result, arg, conversion, spec);
        }
        // Python: "not all arguments converted during string formatting"
        if (next_arg < args.len) return exceptions.TemplateError.TypeError;

        return Value{ .string = try result.toOwnedSlice(allocator) };
    }

    /// llama.cpp's `format` (value.cpp:903 @1579b0254): each `{}` takes the
    /// next argument, stringified.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: Format string, stringified.
    /// - `args`: Values for the placeholders in order.
    /// - Returns: A new string, owned by the caller; a placeholder past the last argument expands to nothing.
    fn formatBraces(allocator: std.mem.Allocator, val: Value, args: []Value) !Value {
        const format_str = try val.toString(allocator);
        defer allocator.free(format_str);

        var result = std.ArrayList(u8).empty;
        defer result.deinit(allocator);
        try result.ensureTotalCapacity(allocator, format_str.len);

        var arg_index: usize = 0;
        var i: usize = 0;

        while (i < format_str.len) {
            if (i + 1 < format_str.len and format_str[i] == '{' and format_str[i + 1] == '}') {
                if (arg_index < args.len) {
                    const arg_str = try args[arg_index].toString(allocator);
                    defer allocator.free(arg_str);
                    try result.appendSlice(allocator, arg_str);
                    arg_index += 1;
                }
                i += 2;
            } else {
                try result.append(allocator, format_str[i]);
                i += 1;
            }
        }

        return Value{ .string = try result.toOwnedSlice(allocator) };
    }

    /// One `%` conversion's flags, width and precision.
    const PrintfSpec = struct {
        /// `-`: pad on the right.
        left: bool = false,
        /// `+`: sign positive numbers.
        plus: bool = false,
        /// ` `: a space before positive numbers.
        space: bool = false,
        /// `0`: pad numbers with zeros after the sign.
        zero: bool = false,
        /// `#`: `0x`/`0o` prefixes, trailing zeros kept by `g`.
        alternate: bool = false,
        /// Minimum field width.
        width: usize = 0,
        /// Digits after the point, or a string's maximum length.
        precision: ?usize = null,
    };

    /// Appends `arg` converted as Python's `%` converts it.
    ///
    /// - `allocator`: Allocator `result` grows from.
    /// - `result`: The output.
    /// - `arg`: The value to convert; borrowed.
    /// - `conversion`: The conversion character (`s`, `d`, `f`, ...).
    /// - `spec`: Its flags, width and precision.
    /// - Returns: Nothing; fails with `error.TypeError` for a value the conversion does not take, or an unknown conversion.
    fn appendPrintf(allocator: std.mem.Allocator, result: *std.ArrayList(u8), arg: Value, conversion: u8, spec: PrintfSpec) !void {
        var body = std.ArrayList(u8).empty;
        defer body.deinit(allocator);
        var negative = false;
        var numeric = true;
        var prefix: []const u8 = "";
        switch (conversion) {
            's', 'r' => {
                numeric = false;
                const text = try arg.toString(allocator);
                defer allocator.free(text);
                const quoted = conversion == 'r' and (arg == .string or arg == .markup);
                if (quoted) try body.append(allocator, '\'');
                try body.appendSlice(allocator, text);
                if (quoted) try body.append(allocator, '\'');
                if (spec.precision) |p| if (body.items.len > p) body.shrinkRetainingCapacity(p);
            },
            'c' => {
                numeric = false;
                switch (arg) {
                    .integer => |code| {
                        const cp = std.math.cast(u21, code) orelse return exceptions.TemplateError.TypeError;
                        var buf: [4]u8 = undefined;
                        const len = std.unicode.utf8Encode(cp, &buf) catch return exceptions.TemplateError.TypeError;
                        try body.appendSlice(allocator, buf[0..len]);
                    },
                    .string => |text| {
                        if (std.unicode.utf8CountCodepoints(text) catch 0 != 1) return exceptions.TemplateError.TypeError;
                        try body.appendSlice(allocator, text);
                    },
                    else => return exceptions.TemplateError.TypeError,
                }
            },
            'd', 'i', 'u', 'x', 'X', 'o' => {
                const n: i64 = switch (arg) {
                    .integer => |n| n,
                    .boolean => |b| @intFromBool(b),
                    .float => |f| if (std.math.isFinite(f)) value_mod.floatToInt(@trunc(f)) else return exceptions.TemplateError.TypeError,
                    else => return exceptions.TemplateError.TypeError,
                };
                negative = n < 0;
                const magnitude = @abs(n);
                switch (conversion) {
                    'x' => try body.print(allocator, "{x}", .{magnitude}),
                    'X' => try body.print(allocator, "{X}", .{magnitude}),
                    'o' => try body.print(allocator, "{o}", .{magnitude}),
                    else => try body.print(allocator, "{d}", .{magnitude}),
                }
                if (spec.alternate) prefix = switch (conversion) {
                    'x' => "0x",
                    'X' => "0X",
                    'o' => "0o",
                    else => "",
                };
                if (spec.precision) |p| while (body.items.len < p) try body.insert(allocator, 0, '0');
            },
            'f', 'F', 'e', 'E', 'g', 'G' => {
                const f: f64 = switch (arg) {
                    .integer => |n| @floatFromInt(n),
                    .float => |f| f,
                    .boolean => |b| if (b) 1 else 0,
                    else => return exceptions.TemplateError.TypeError,
                };
                negative = std.math.signbit(f) and !std.math.isNan(f);
                try appendFloat(allocator, &body, @abs(f), conversion, spec.precision orelse 6, spec.alternate);
            },
            else => return exceptions.TemplateError.TypeError,
        }

        const sign: []const u8 = if (!numeric) "" else if (negative) "-" else if (spec.plus) "+" else if (spec.space) " " else "";
        const len = sign.len + prefix.len + body.items.len;
        const pad = if (spec.width > len) spec.width - len else 0;
        if (!spec.left and !(spec.zero and numeric)) try result.appendNTimes(allocator, ' ', pad);
        try result.appendSlice(allocator, sign);
        try result.appendSlice(allocator, prefix);
        if (!spec.left and spec.zero and numeric) try result.appendNTimes(allocator, '0', pad);
        try result.appendSlice(allocator, body.items);
        if (spec.left) try result.appendNTimes(allocator, ' ', pad);
    }

    /// Appends a non-negative float as Python's `%f`, `%e` or `%g` writes it:
    /// `inf` and `nan` as words, an exponent signed and at least two digits.
    ///
    /// - `allocator`: Allocator `body` grows from.
    /// - `body`: The output.
    /// - `f`: The magnitude; its sign is written by the caller.
    /// - `conversion`: `f`, `F`, `e`, `E`, `g` or `G`.
    /// - `precision`: Digits after the point (`f`, `e`) or significant digits (`g`).
    /// - `alternate`: Whether `g` keeps trailing zeros.
    /// - Returns: Nothing; fails only on allocation.
    fn appendFloat(allocator: std.mem.Allocator, body: *std.ArrayList(u8), f: f64, conversion: u8, precision: usize, alternate: bool) !void {
        const capital = std.ascii.isUpper(conversion);
        if (std.math.isInf(f) or std.math.isNan(f)) {
            const word: []const u8 = if (std.math.isNan(f)) "nan" else "inf";
            for (word) |c| try body.append(allocator, if (capital) std.ascii.toUpper(c) else c);
            return;
        }
        const kind = std.ascii.toLower(conversion);
        if (kind == 'f') return body.print(allocator, "{d:.[1]}", .{ f, @min(precision, 100) });
        if (kind == 'e') return appendScientific(allocator, body, f, @min(precision, 100), capital);

        // %g: scientific when the exponent is below -4 or not below the precision
        const significant = @max(@min(precision, 100), 1);
        var exponent: i64 = if (f == 0) 0 else @intFromFloat(@floor(std.math.log10(f)));
        // rounding to `significant` digits can carry into the next power of ten
        var probe: [128]u8 = undefined;
        const rounded = std.fmt.bufPrint(&probe, "{e:.[1]}", .{ f, significant - 1 }) catch "";
        if (std.mem.findScalar(u8, rounded, 'e')) |at| exponent = std.fmt.parseInt(i64, rounded[at + 1 ..], 10) catch exponent;
        const start = body.items.len;
        if (exponent < -4 or exponent >= @as(i64, @intCast(significant))) {
            try appendScientific(allocator, body, f, significant - 1, capital);
        } else {
            try body.print(allocator, "{d:.[1]}", .{ f, @as(usize, @intCast(@as(i64, @intCast(significant)) - 1 - exponent)) });
        }
        if (alternate) return;
        // strip trailing zeros of the fraction, and a point left bare
        const text = body.items[start..];
        const mantissa_end = std.mem.findAny(u8, text, "eE") orelse text.len;
        if (std.mem.findScalar(u8, text[0..mantissa_end], '.') == null) return;
        var cut = mantissa_end;
        while (cut > 0 and text[cut - 1] == '0') cut -= 1;
        if (cut > 0 and text[cut - 1] == '.') cut -= 1;
        const tail_len = text.len - mantissa_end;
        std.mem.copyForwards(u8, body.items[start + cut ..], text[mantissa_end..]);
        body.shrinkRetainingCapacity(start + cut + tail_len);
    }

    /// Appends a non-negative float in Python's `%e` form, `1.500000e+06`.
    ///
    /// - `allocator`: Allocator `body` grows from.
    /// - `body`: The output.
    /// - `f`: The magnitude.
    /// - `precision`: Digits after the point.
    /// - `capital`: Whether the exponent marker is `E`.
    /// - Returns: Nothing; fails only on allocation.
    fn appendScientific(allocator: std.mem.Allocator, body: *std.ArrayList(u8), f: f64, precision: usize, capital: bool) !void {
        const start = body.items.len;
        try body.print(allocator, "{e:.[1]}", .{ f, precision });
        // Zig writes `1.5e6`; Python signs the exponent and gives it two digits
        const at = start + (std.mem.findScalar(u8, body.items[start..], 'e') orelse return);
        const exponent = std.fmt.parseInt(i64, body.items[at + 1 ..], 10) catch 0;
        body.shrinkRetainingCapacity(at);
        try body.print(allocator, "{c}{c}{d:0>2}", .{ @as(u8, if (capital) 'E' else 'e'), @as(u8, if (exponent < 0) '-' else '+'), @abs(exponent) });
    }

    /// Indent every non-empty line after the first with a prefix, as Jinja2's
    /// `do_indent` does: blank lines too with `blank`, the first too with `first`.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `raw_args`: `width`, a prefix string or a count of spaces (default 4), `first`, then `blank`, as Jinja2 takes them; under llama.cpp semantics llama.cpp's `width`, `first`, `blank`.
    /// - `kwargs`: The same by name.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` switches to llama.cpp's behaviour.
    /// - Returns: A new string, owned by the caller.
    pub fn indent(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        if (llamaMode(env)) return indentLlama(allocator, val, raw_args, kwargs);
        var arg_slots: [3]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{ .{ .name = "width", .default = .{ .integer = 4 } }, .{ .name = "first", .default = .{ .boolean = false } }, .{ .name = "blank", .default = .{ .boolean = false } } });
        _ = ctx;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        // `width` is a prefix string or a count of spaces, as in Jinja2
        var prefix: std.ArrayList(u8) = .empty;
        defer prefix.deinit(allocator);
        const width: Value = if (args.len > 0) args[0] else .{ .integer = 4 };
        switch (width) {
            .string => |text| try prefix.appendSlice(allocator, text),
            .markup => |markup| try prefix.appendSlice(allocator, markup.content),
            else => {
                const spaces = width.toInteger() orelse return exceptions.TemplateError.TypeError;
                try prefix.appendNTimes(allocator, ' ', @intCast(std.math.clamp(spaces, 0, max_filter_width)));
            },
        }
        const indent_first = args.len > 1 and try args[1].isTruthy();
        const blank = args.len > 2 and try args[2].isTruthy();

        // Jinja2's `do_indent`: every line after the first gets the prefix,
        // an empty one only with `blank`, the first only with `first`.
        var result = std.ArrayList(u8).empty;
        defer result.deinit(allocator);
        if (indent_first) try result.appendSlice(allocator, prefix.items);
        var lines = std.mem.splitScalar(u8, str, '\n');
        try result.appendSlice(allocator, lines.first());
        while (lines.next()) |line| {
            try result.append(allocator, '\n');
            if (blank or line.len > 0) try result.appendSlice(allocator, prefix.items);
            try result.appendSlice(allocator, line);
        }

        return Value{ .string = try result.toOwnedSlice(allocator) };
    }

    /// Join list items with a separator.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List whose items are stringified.
    /// - `raw_args`: Separator `d`, stringified (default empty); under llama.cpp semantics `d`, `attribute`.
    /// - `kwargs`: `d` by name; under llama.cpp semantics `d` and `attribute`.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` switches to llama.cpp's behaviour.
    /// - Returns: A new string, owned by the caller; a non-list comes back stringified.
    pub fn join(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = ctx;
        if (llamaMode(env) and val == .list) return joinLlama(allocator, val, raw_args, kwargs);
        var arg_slots: [1]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{.{ .name = "d", .default = .{ .string = "" } }});

        const separator_str = if (args.len > 0) (try args[0].toString(allocator)) else "";
        defer if (args.len > 0) allocator.free(separator_str);
        const separator = if (args.len > 0) separator_str else "";

        return switch (val) {
            .list => |l| {
                var result = std.ArrayList(u8).empty;
                defer result.deinit(allocator);

                for (l.items.items, 0..) |item, i| {
                    if (i > 0) {
                        try result.appendSlice(allocator, separator);
                    }
                    const item_str = try item.toString(allocator);
                    defer allocator.free(item_str);
                    try result.appendSlice(allocator, item_str);
                }

                return Value{ .string = try result.toOwnedSlice(allocator) };
            },
            else => {
                const str = try val.toString(allocator);
                defer allocator.free(str);
                return Value{ .string = try allocator.dupe(u8, str) };
            },
        };
    }

    /// llama.cpp's `join` (value.cpp): the delimiter `d` and an `attribute` to
    /// take of each item, by keyword or position; an item that is no string or
    /// number raises.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The list.
    /// - `args`: `d`, then `attribute`, by position.
    /// - `kwargs`: The same, by name.
    /// - Returns: A new string, owned by the caller.
    fn joinLlama(allocator: std.mem.Allocator, val: Value, args: []const Value, kwargs: *const std.StringHashMap(Value)) !Value {
        if (args.len + kwargs.count() > 2) return exceptions.TemplateError.TypeError;
        const delim_val: ?Value = kwargs.get("d") orelse if (args.len > 0) args[0] else null;
        const attribute: ?Value = kwargs.get("attribute") orelse if (args.len > 1) args[1] else null;
        const attr_name: ?[]const u8 = if (attribute) |a| switch (a) {
            .undefined => null,
            .string => |s| s,
            else => "",
        } else null;
        const delim: []u8 = if (delim_val) |d| (if (d == .undefined) try allocator.dupe(u8, "") else try llama_repr.LlamaRepr.asString(allocator, d)) else try allocator.dupe(u8, "");
        defer allocator.free(delim);

        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(allocator);
        const list_items = val.list.items.items;
        for (list_items, 0..) |item, i| {
            const piece: Value = if (attr_name) |name| switch (item) {
                .dict => |dict| dict.get(name) orelse .{ .undefined = .{ .name = name, .behavior = .lenient } },
                else => .{ .undefined = .{ .name = name, .behavior = .lenient } },
            } else item;
            switch (piece) {
                .string, .markup, .integer, .float => {},
                else => return exceptions.TemplateError.RuntimeError,
            }
            const text = try llama_repr.LlamaRepr.asString(allocator, piece);
            defer allocator.free(text);
            try result.appendSlice(allocator, text);
            if (i + 1 < list_items.len) try result.appendSlice(allocator, delim);
        }
        return Value{ .string = try result.toOwnedSlice(allocator) };
    }

    /// Strip HTML tags: everything from `<` through the next `>`.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller.
    pub fn striptags(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        var result = std.ArrayList(u8).empty;
        defer result.deinit(allocator);
        try result.ensureTotalCapacity(allocator, str.len);

        var i: usize = 0;
        while (i < str.len) {
            if (i < str.len and str[i] == '<') {
                // Skip until closing >
                while (i < str.len and str[i] != '>') {
                    i += 1;
                }
                if (i < str.len) i += 1; // Skip the >
            } else {
                result.appendAssumeCapacity(str[i]);
                i += 1;
            }
        }

        return Value{ .string = try result.toOwnedSlice(allocator) };
    }

    /// Title case: uppercase each letter after whitespace, lowercase the rest (ASCII).
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller.
    pub fn title(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        if (str.len == 0) {
            return Value{ .string = try allocator.dupe(u8, "") };
        }

        var result = try allocator.alloc(u8, str.len);
        errdefer allocator.free(result);

        var prev_was_space = true;
        for (str, 0..) |c, i| {
            if (std.ascii.isWhitespace(c)) {
                result[i] = c;
                prev_was_space = true;
            } else if (prev_was_space) {
                result[i] = std.ascii.toUpper(c);
                prev_was_space = false;
            } else {
                result[i] = std.ascii.toLower(c);
            }
        }

        return Value{ .string = result };
    }

    /// Truncate a string to a length, ending in a suffix.
    ///
    /// Without `killwords` the cut moves back to the last space before the limit.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `raw_args`: `length` (default 255, clamped between the suffix length and `max_filter_width`), `killwords`, then the suffix `end` (default `...`).
    /// - `kwargs`: `length`, `killwords` and `end` by name.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller; the input unchanged when it already fits.
    pub fn truncate(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        var arg_slots: [3]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{ .{ .name = "length", .default = .{ .integer = 255 } }, .{ .name = "killwords", .default = .{ .boolean = false } }, .{ .name = "end", .default = .{ .string = "..." } } });
        _ = ctx;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        const raw_max_length = if (args.len > 0) (args[0].toInteger() orelse 255) else 255;
        const killwords = if (args.len > 1) (args[1].toBoolean() catch false) else false;
        const end_str_val = if (args.len > 2) (try args[2].toString(allocator)) else "...";
        defer if (args.len > 2) allocator.free(end_str_val);
        const end_str = if (args.len > 2) end_str_val else "...";
        // Clamp below by the suffix length (a smaller value would underflow the
        // truncation width) and above by the shared filter-argument cap.
        const max_length = std.math.clamp(raw_max_length, @as(i64, @intCast(end_str.len)), max_filter_width);

        if (@as(i64, @intCast(str.len)) <= max_length) {
            return Value{ .string = try allocator.dupe(u8, str) };
        }

        const trunc_len: usize = @intCast(max_length - @as(i64, @intCast(end_str.len)));

        if (killwords or trunc_len == 0) {
            var result = try allocator.alloc(u8, trunc_len + end_str.len);
            errdefer allocator.free(result);
            @memcpy(result[0..trunc_len], str[0..trunc_len]);
            @memcpy(result[trunc_len..], end_str);
            return Value{ .string = result };
        }

        // Find last space before truncation point
        var last_space: usize = trunc_len;
        while (last_space > 0 and str[last_space - 1] != ' ') {
            last_space -= 1;
        }

        if (last_space == 0) {
            last_space = trunc_len;
        }

        var result = try allocator.alloc(u8, last_space + end_str.len);
        errdefer allocator.free(result);
        @memcpy(result[0..last_space], str[0..last_space]);
        @memcpy(result[last_space..], end_str);

        return Value{ .string = result };
    }

    /// URL encode: percent-encode every byte but ASCII letters, digits, and `-_.~`.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller.
    pub fn urlencode(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        var result = std.ArrayList(u8).empty;
        defer result.deinit(allocator);
        try result.ensureTotalCapacity(allocator, str.len * 3);

        for (str) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
                result.appendAssumeCapacity(c);
            } else {
                try result.print(allocator, "%{X:0>2}", .{c});
            }
        }

        return Value{ .string = try result.toOwnedSlice(allocator) };
    }

    /// Convert URLs to links (simplified).
    ///
    /// Wraps each `http://` or `https://` run up to whitespace in an `<a>` tag; nothing is escaped.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller.
    pub fn urlize(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        // Simple URL detection - just wrap URLs in <a> tags
        // This is a simplified version
        var result = std.ArrayList(u8).empty;
        defer result.deinit(allocator);
        const result_capacity = try support.urlOutputCapacity(str.len);
        try result.ensureTotalCapacity(allocator, result_capacity);

        var i: usize = 0;
        while (i < str.len) {
            // Check for http:// or https://
            if (i + 7 < str.len and std.mem.eql(u8, str[i .. i + 7], "http://")) {
                const url_start = i;
                while (i < str.len and !std.ascii.isWhitespace(str[i])) {
                    i += 1;
                }
                const url = str[url_start..i];
                const url_str = try allocator.print("<a href=\"{s}\">{s}</a>", .{ url, url });
                defer allocator.free(url_str);
                try result.appendSlice(allocator, url_str);
            } else if (i + 8 < str.len and std.mem.eql(u8, str[i .. i + 8], "https://")) {
                const url_start = i;
                while (i < str.len and !std.ascii.isWhitespace(str[i])) {
                    i += 1;
                }
                const url = str[url_start..i];
                const url_str = try allocator.print("<a href=\"{s}\">{s}</a>", .{ url, url });
                defer allocator.free(url_str);
                try result.appendSlice(allocator, url_str);
            } else {
                result.appendAssumeCapacity(str[i]);
                i += 1;
            }
        }

        return Value{ .string = try result.toOwnedSlice(allocator) };
    }

    /// Count words: runs of non-whitespace.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: The count as an integer.
    pub fn wordcount(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        var word_count: usize = 0;
        var in_word = false;

        for (str) |c| {
            if (std.ascii.isWhitespace(c)) {
                in_word = false;
            } else {
                if (!in_word) {
                    word_count += 1;
                    in_word = true;
                }
            }
        }

        return Value{ .integer = @intCast(word_count) };
    }

    fn appendWrappedWord(allocator: std.mem.Allocator, output: *std.ArrayList(u8), word: []const u8, width: usize, line_length: *usize) !void {
        if (word.len == 0) return;
        if (line_length.* > 0 and line_length.* + 1 + word.len > width) {
            try output.append(allocator, '\n');
            line_length.* = 0;
        } else if (line_length.* > 0) {
            try output.append(allocator, ' ');
            line_length.* += 1;
        }
        try output.appendSlice(allocator, word);
        line_length.* += word.len;
    }

    /// Word wrap text at a width.
    ///
    /// Existing newlines are kept; a word longer than the width is never broken.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `raw_args`: `width`, clamped to 1..`max_filter_width` (default 79), then `break_long_words`, read and ignored.
    /// - `kwargs`: `width` and `break_long_words` by name.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller; whitespace runs collapse to single spaces or line breaks.
    pub fn wordwrap(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        var arg_slots: [2]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{ .{ .name = "width", .default = .{ .integer = 79 } }, .{ .name = "break_long_words", .default = .{ .boolean = true } } });
        _ = ctx;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        const raw_wrap_width = if (args.len > 0) (args[0].toInteger() orelse 79) else 79;
        const width: usize = @intCast(std.math.clamp(raw_wrap_width, 1, max_filter_width));
        _ = if (args.len > 1) (args[1].toBoolean() catch true) else true; // break_long_words - not fully implemented yet

        var result = std.ArrayList(u8).empty;
        defer result.deinit(allocator);
        // Wrapping replaces or drops whitespace, so output never exceeds input length.
        try result.ensureTotalCapacity(allocator, str.len);

        var line_len: usize = 0;
        var word_start: usize = 0;
        var i: usize = 0;

        while (i < str.len) {
            if (str[i] == '\n') {
                try appendWrappedWord(allocator, &result, str[word_start..i], width, &line_len);
                try result.append(allocator, '\n');
                line_len = 0;
                word_start = i + 1;
                i += 1;
            } else if (std.ascii.isWhitespace(str[i])) {
                try appendWrappedWord(allocator, &result, str[word_start..i], width, &line_len);
                word_start = i + 1;
                i += 1;
            } else {
                i += 1;
            }
        }

        // Last word
        try appendWrappedWord(allocator, &result, str[word_start..], width, &line_len);

        return Value{ .string = try result.toOwnedSlice(allocator) };
    }

    /// Format a dict as XML attributes: `key="value"` pairs separated by spaces.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: Dict of attributes; values are stringified.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller; empty for a non-dict. Values are escaped, keys are not.
    pub fn xmlattr(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        return switch (val) {
            .dict => |d| {
                var result = std.ArrayList(u8).empty;
                defer result.deinit(allocator);
                try result.ensureTotalCapacity(allocator, d.map.count());

                var iter = d.map.iterator();
                var is_first_entry = true;
                while (iter.next()) |entry| {
                    if (!is_first_entry) {
                        try result.append(allocator, ' ');
                    }
                    const key = entry.key_ptr.*;
                    const val_str = try entry.value_ptr.*.toString(allocator);
                    defer allocator.free(val_str);

                    // Escape XML special chars in value
                    var escaped_val = std.ArrayList(u8).empty;
                    defer escaped_val.deinit(allocator);
                    const escaped_capacity = std.math.mul(usize, val_str.len, 6) catch return error.OutOfMemory;
                    try escaped_val.ensureTotalCapacity(allocator, escaped_capacity);
                    for (val_str) |c| {
                        switch (c) {
                            '&' => escaped_val.appendSliceAssumeCapacity("&amp;"),
                            '<' => escaped_val.appendSliceAssumeCapacity("&lt;"),
                            '>' => escaped_val.appendSliceAssumeCapacity("&gt;"),
                            '"' => escaped_val.appendSliceAssumeCapacity("&quot;"),
                            else => escaped_val.appendAssumeCapacity(c),
                        }
                    }

                    const escaped = try escaped_val.toOwnedSlice(allocator);
                    defer allocator.free(escaped);
                    const attr_str = try allocator.print("{s}=\"{s}\"", .{ key, escaped });
                    defer allocator.free(attr_str);
                    try result.appendSlice(allocator, attr_str);
                    is_first_entry = false;
                }

                return Value{ .string = try result.toOwnedSlice(allocator) };
            },
            else => Value{ .string = try allocator.dupe(u8, "") },
        };
    }

    // ============================================================================
    // List/Sequence Filters
    // ============================================================================

    /// Batch items into lists of a given size.
    ///
    /// The last batch is always padded to full size, with none when no `fill_with` is given.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to batch.
    /// - `raw_args`: `linecount`, clamped to 1..`max_filter_width` (default 1), then `fill_with` (default none).
    /// - `kwargs`: `linecount` and `fill_with` by name.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A list of lists, owned by the caller; a non-list comes back as a one-item list.
    pub fn batch(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        var arg_slots: [2]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{ .{ .name = "linecount" }, .{ .name = "fill_with", .default = .{ .null = {} } } });
        _ = ctx;

        const raw_batch_size = if (args.len > 0) (args[0].toInteger() orelse 1) else 1;
        const batch_size: usize = @intCast(std.math.clamp(raw_batch_size, 1, max_filter_width));
        const fill_with = if (args.len > 1) args[1] else Value{ .null = {} };

        return switch (val) {
            .list => |l| {
                const batch_count = (l.items.items.len + batch_size - 1) / batch_size;
                const batch_list = try createList(allocator, batch_count);
                errdefer batch_list.deinit(allocator);

                var i: usize = 0;
                while (i < l.items.items.len) {
                    const batch_item_list = try createList(allocator, batch_size);
                    errdefer batch_item_list.deinit(allocator);

                    const end = @min(i + batch_size, l.items.items.len);
                    for (l.items.items[i..end]) |item| {
                        batch_item_list.items.appendAssumeCapacity(try item.deepCopy(allocator));
                    }

                    // Fill with fill_with if needed
                    while (batch_item_list.items.items.len < batch_size) {
                        batch_item_list.items.appendAssumeCapacity(try fill_with.deepCopy(allocator));
                    }

                    batch_list.items.appendAssumeCapacity(Value{ .list = batch_item_list });
                    i += batch_size;
                }

                return Value{ .list = batch_list };
            },
            else => {
                // Convert to list first
                const single_list = try createList(allocator, 1);
                single_list.items.appendAssumeCapacity(try val.deepCopy(allocator));
                return Value{ .list = single_list };
            },
        };
    }

    /// Get the first item of a list or string.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A deep copy of a list's first item, owned by the caller; a string's first byte as a new owned string; none when empty or another type.
    pub fn first(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        return switch (val) {
            .list => |l| {
                if (l.items.items.len > 0) {
                    return l.items.items[0].deepCopy(allocator);
                }
                return Value{ .null = {} };
            },
            .string => |s| {
                if (s.len > 0) {
                    var result = try allocator.alloc(u8, 1);
                    result[0] = s[0];
                    return Value{ .string = result };
                }
                return Value{ .null = {} };
            },
            else => Value{ .null = {} },
        };
    }

    /// Get the last item of a list or string.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A deep copy of a list's last item, owned by the caller; a string's last byte as a new owned string; none when empty or another type.
    pub fn last(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        return switch (val) {
            .list => |l| {
                if (l.items.items.len > 0) {
                    return l.items.items[l.items.items.len - 1].deepCopy(allocator);
                }
                return Value{ .null = {} };
            },
            .string => |s| {
                if (s.len > 0) {
                    var result = try allocator.alloc(u8, 1);
                    result[0] = s[s.len - 1];
                    return Value{ .string = result };
                }
                return Value{ .null = {} };
            },
            else => Value{ .null = {} },
        };
    }

    /// Convert to a list.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A deep copy of a list, a mapping's keys in order, a string's bytes as one-byte strings, or a one-item list of anything else; owned by the caller.
    pub fn list(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        return switch (val) {
            // Already a list. Copied rather than passed through: the caller frees the
            // input after the filter returns, so handing the same payload back is a
            // use-after-free.
            .list => try val.deepCopy(allocator),
            // a mapping's keys, in order, as in Jinja2
            .dict => |d| {
                const result_list = try createList(allocator, d.map.count());
                errdefer (Value{ .list = result_list }).deinit(allocator);
                for (d.map.keys()) |key| {
                    result_list.items.appendAssumeCapacity(try d.keyValue(allocator, key));
                }
                return Value{ .list = result_list };
            },
            .string => |s| {
                const result_list = try createList(allocator, s.len);
                for (s) |c| {
                    // List filter returns owned one-byte strings; Value has no borrowed-string variant.
                    var char_str = try allocator.alloc(u8, 1);
                    char_str[0] = c;
                    result_list.items.appendAssumeCapacity(Value{ .string = char_str });
                }
                return Value{ .list = result_list };
            },
            else => {
                const result_list = try createList(allocator, 1);
                result_list.items.appendAssumeCapacity(try val.deepCopy(allocator));
                return Value{ .list = result_list };
            },
        };
    }

    /// Map over items, as Jinja2's `map` does: `map(attribute='x', default=d)`
    /// takes an attribute of each, `map('name', ...)` applies the filter of
    /// that name with the rest of the arguments, and `map()` stringifies each.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to map.
    /// - `args`: A filter name, then that filter's arguments; under llama.cpp semantics llama.cpp's.
    /// - `kwargs`: `attribute` and `default`, or the filter's keyword arguments.
    /// - `ctx`: Passed to the filter.
    /// - `env`: The environment, if any; the filter is looked up in it, and under `llama_cpp_semantics` llama.cpp's behaviour applies.
    /// - Returns: A new list, owned by the caller; empty for none or undefined, a one-item list of any other non-list; fails with `error.RuntimeError` on an unknown filter and `error.TypeError` on a name that is not a string.
    pub fn map(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        if (llamaMode(env)) return mapLlama(allocator, val, args, kwargs);

        // Jinja2's `prepare_map`: an `attribute` keyword without positional
        // arguments picks attributes; otherwise the first argument names a filter
        const attribute: ?Value = if (args.len == 0) kwargs.get("attribute") else null;
        const filter_fn: ?FilterFn = if (attribute != null or args.len == 0) null else switch (args[0]) {
            .string => |name| filterNamed(env, name) orelse return exceptions.TemplateError.RuntimeError,
            else => return exceptions.TemplateError.TypeError,
        };
        const attr_name = if (attribute) |a| try a.toString(allocator) else null;
        defer if (attr_name) |name| allocator.free(name);
        const missing: Value = kwargs.get("default") orelse .{ .null = {} };

        return switch (val) {
            .list => |l| {
                const result_list = try createList(allocator, l.items.items.len);
                errdefer (Value{ .list = result_list }).deinit(allocator);

                for (l.items.items) |item| {
                    const mapped = if (attr_name) |name| switch (item) {
                        .dict => |d| try (d.get(name) orelse missing).deepCopy(allocator),
                        else => try item.deepCopy(allocator),
                    } else if (filter_fn) |f|
                        try f(allocator, item, args[1..], kwargs, ctx, env)
                    else
                        Value{ .string = try item.toString(allocator) };
                    result_list.items.appendAssumeCapacity(mapped);
                }

                return Value{ .list = result_list };
            },
            .null, .undefined => Value{ .list = try createList(allocator, 0) },
            else => {
                const result_list = try createList(allocator, 1);
                result_list.items.appendAssumeCapacity(try val.deepCopy(allocator));
                return Value{ .list = result_list };
            },
        };
    }

    /// Reject the items that pass a test, or the truthy ones without one.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to filter.
    /// - `args`: An optional test name, then its arguments; under llama.cpp semantics llama.cpp's.
    /// - `kwargs`: Unused.
    /// - `ctx`: Passed to the test.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` switches to llama.cpp's behaviour and is passed to the test.
    /// - Returns: A new list, owned by the caller; empty for none or undefined, a deep copy of any other non-list; fails with `error.RuntimeError` on an unknown test.
    pub fn reject(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        if (llamaMode(env) and val == .list) return selectOrRejectLlama(allocator, val, args, ctx, env, true, false);
        return selectOrReject(allocator, val, args, ctx, env, true);
    }

    /// Reject items by attribute: keep those whose attribute fails the check.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to filter.
    /// - `args`: Attribute name, then an optional builtin test name and its arguments.
    /// - `kwargs`: Unused.
    /// - `ctx`: Passed to the test.
    /// - `env`: The environment, if any, passed to the test; under `llama_cpp_semantics` switches to llama.cpp's behaviour.
    /// - Returns: A new list, owned by the caller; empty for none or undefined, a deep copy of any other non-list; fails with `error.TypeError` on a non-string name and `error.RuntimeError` on an unknown test.
    pub fn rejectattr(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        if (llamaMode(env) and val == .list) return selectOrRejectLlama(allocator, val, args, ctx, env, true, true);

        return switch (val) {
            .list => |l| {
                const result_list = try createList(allocator, l.items.items.len);
                errdefer (Value{ .list = result_list }).deinit(allocator);

                for (l.items.items) |item| {
                    if (!(try attributeMatches(item, args, ctx, env))) try appendOwnedCopy(allocator, result_list, item);
                }

                return Value{ .list = result_list };
            },
            // Nothing to filter: llama.cpp's none and undefined give an empty list.
            .null, .undefined => Value{ .list = try createList(allocator, 0) },
            else => try val.deepCopy(allocator),
        };
    }

    /// llama.cpp's `select_or_reject` (value.cpp): each item, or with
    /// `lookup_attr` its attribute `args[0]`, kept when truthy or, given a test
    /// name next, when it passes that test with the arguments after the name.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The list to filter.
    /// - `args`: The positional arguments after the input.
    /// - `ctx`: Passed to the test.
    /// - `env`: Passed to the test.
    /// - `is_reject`: Keep the items that fail instead.
    /// - `lookup_attr`: The first argument names an attribute.
    /// - Returns: A new list, owned by the caller; fails with `error.TypeError`
    ///   on a missing or non-string name and `error.RuntimeError` on an unknown
    ///   test, the list's size notwithstanding.
    fn selectOrRejectLlama(allocator: std.mem.Allocator, val: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque, comptime is_reject: bool, comptime lookup_attr: bool) !Value {
        const test_pos: usize = if (lookup_attr) 1 else 0;
        if (args.len < test_pos) return exceptions.TemplateError.TypeError;
        if (lookup_attr and args[0] != .string) return exceptions.TemplateError.TypeError;

        var test_fn: ?tests_mod.TestFn = null;
        var divisibleby = false;
        if (args.len > test_pos) {
            if (args[test_pos] != .string) return exceptions.TemplateError.TypeError;
            test_fn = tests_mod.BuiltinTestMap.get(args[test_pos].string) orelse return exceptions.TemplateError.RuntimeError;
            divisibleby = std.mem.eql(u8, args[test_pos].string, "divisibleby");
        }

        const list_items = val.list.items.items;
        const result_list = try createList(allocator, list_items.len);
        errdefer (Value{ .list = result_list }).deinit(allocator);
        for (list_items) |item| {
            const subject: Value = if (lookup_attr) switch (item) {
                .dict => |dict| dict.get(args[0].string) orelse .{ .undefined = .{ .name = args[0].string, .behavior = .lenient } },
                else => .{ .undefined = .{ .name = args[0].string, .behavior = .lenient } },
            } else item;
            var selected = if (divisibleby)
                try tests_mod.BuiltinTests.divisiblebyLlama(subject, args[test_pos + 1 ..])
            else if (test_fn) |f| f(subject, args[test_pos + 1 ..], ctx, env) else subject.isTruthy() catch false;
            if (is_reject) selected = !selected;
            if (selected) try appendOwnedCopy(allocator, result_list, item);
        }
        return Value{ .list = result_list };
    }

    /// Select the items that pass a test, or the truthy ones without one.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to filter.
    /// - `args`: An optional test name, then its arguments; under llama.cpp semantics llama.cpp's.
    /// - `kwargs`: Unused.
    /// - `ctx`: Passed to the test.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` switches to llama.cpp's behaviour and is passed to the test.
    /// - Returns: A new list, owned by the caller; empty for none or undefined, a deep copy of any other non-list; fails with `error.RuntimeError` on an unknown test.
    pub fn select(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        if (llamaMode(env) and val == .list) return selectOrRejectLlama(allocator, val, args, ctx, env, false, false);
        return selectOrReject(allocator, val, args, ctx, env, false);
    }

    /// Select items by attribute: keep those whose attribute passes the check.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to filter.
    /// - `args`: Attribute name, then an optional builtin test name and its arguments.
    /// - `kwargs`: Unused.
    /// - `ctx`: Passed to the test.
    /// - `env`: The environment, if any, passed to the test; under `llama_cpp_semantics` switches to llama.cpp's behaviour.
    /// - Returns: A new list, owned by the caller; empty for none or undefined, a deep copy of any other non-list; fails with `error.TypeError` on a non-string name and `error.RuntimeError` on an unknown test.
    pub fn selectattr(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        if (llamaMode(env) and val == .list) return selectOrRejectLlama(allocator, val, args, ctx, env, false, true);

        return switch (val) {
            .list => |l| {
                const result_list = try createList(allocator, l.items.items.len);
                errdefer (Value{ .list = result_list }).deinit(allocator);

                for (l.items.items) |item| {
                    if (try attributeMatches(item, args, ctx, env)) try appendOwnedCopy(allocator, result_list, item);
                }

                return Value{ .list = result_list };
            },
            // Nothing to filter: llama.cpp's none and undefined give an empty list.
            .null, .undefined => Value{ .list = try createList(allocator, 0) },
            else => try val.deepCopy(allocator),
        };
    }

    /// Slice a list or string into chunks of a given size.
    ///
    /// List chunks are padded to full size with `fill_with`; string chunks are not. Unlike Jinja2's
    /// `slice`, the argument is the size of each chunk, not the number of chunks.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List or string to slice.
    /// - `raw_args`: Chunk size `slices`, clamped to 1..`max_filter_width` (default 1), then `fill_with` (default none).
    /// - `kwargs`: `slices` and `fill_with` by name.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new list of chunks, owned by the caller; a one-item list of any other type.
    pub fn slice(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        var arg_slots: [2]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{ .{ .name = "slices" }, .{ .name = "fill_with", .default = .{ .null = {} } } });
        _ = ctx;

        const raw_slice_size = if (args.len > 0) (args[0].toInteger() orelse 1) else 1;
        const slice_size: usize = @intCast(std.math.clamp(raw_slice_size, 1, max_filter_width));
        const fill_with = if (args.len > 1) args[1] else Value{ .null = {} };

        return switch (val) {
            .list => |l| {
                const slice_count = (l.items.items.len + slice_size - 1) / slice_size;
                const result_list = try createList(allocator, slice_count);

                var i: usize = 0;
                while (i < l.items.items.len) {
                    const slice_list = try createList(allocator, slice_size);
                    errdefer slice_list.deinit(allocator);

                    const end = @min(i + slice_size, l.items.items.len);
                    for (l.items.items[i..end]) |item| {
                        slice_list.items.appendAssumeCapacity(try item.deepCopy(allocator));
                    }

                    // Fill with fill_with if needed
                    while (slice_list.items.items.len < slice_size) {
                        slice_list.items.appendAssumeCapacity(try fill_with.deepCopy(allocator));
                    }

                    result_list.items.appendAssumeCapacity(Value{ .list = slice_list });
                    i += slice_size;
                }

                return Value{ .list = result_list };
            },
            .string => |s| {
                const slice_count = (s.len + slice_size - 1) / slice_size;
                const result_list = try createList(allocator, slice_count);

                var i: usize = 0;
                while (i < s.len) {
                    const end = @min(i + slice_size, s.len);
                    // Slice filter returns owned string slices; borrowing source storage would outlive the input Value.
                    const slice_str = try allocator.dupe(u8, s[i..end]);
                    result_list.items.appendAssumeCapacity(Value{ .string = slice_str });
                    i += slice_size;
                }

                return Value{ .list = result_list };
            },
            else => {
                const result_list = try createList(allocator, 1);
                result_list.items.appendAssumeCapacity(try val.deepCopy(allocator));
                return Value{ .list = result_list };
            },
        };
    }

    /// Upper bound for template-supplied width/size filter arguments (center,
    /// truncate, wordwrap, batch, slice). Prevents a template from requesting
    /// gigabyte-scale padding or batch capacity; generous for any real template.
    const max_filter_width: i64 = 1_000_000;

    /// Follows a dotted attribute path (dict keys, list indices) to a sort key;
    /// none where the path breaks off, the item itself without a path.
    fn sortAttributeValue(item: Value, attribute: ?[]const u8) Value {
        const path = attribute orelse return item;
        var current = item;
        var parts = std.mem.splitScalar(u8, path, '.');
        while (parts.next()) |part| {
            if (part.len == 0) continue;
            current = switch (current) {
                .dict => |dict| dict.get(part) orelse return .{ .null = {} },
                .list => |sequence| blk: {
                    const index = std.fmt.parseInt(usize, part, 10) catch return .{ .null = {} };
                    if (index >= sequence.items.items.len) return .{ .null = {} };
                    break :blk sequence.items.items[index];
                },
                else => return .{ .null = {} },
            };
        }
        return current;
    }

    /// Python's ordering of two values, as Jinja2's `sort`, `min` and `max`
    /// compare them: numbers (booleans among them) by value, strings by their
    /// bytes with ASCII case folded unless `case_sensitive`, lists item by item
    /// and then by length.
    ///
    /// - `a`: The left value; borrowed.
    /// - `b`: The right value; borrowed.
    /// - `case_sensitive`: Whether case decides between two strings.
    /// - Returns: How `a` orders against `b`; fails with `error.TypeError` for
    ///   a pair Python cannot order (`1` and `'a'`, a mapping, none).
    fn jinjaOrder(a: Value, b: Value, case_sensitive: bool) FilterError!std.math.Order {
        if (a == .integer and b == .integer) return std.math.order(a.integer, b.integer);
        if (jinjaNumber(a)) |x| {
            if (jinjaNumber(b)) |y| return std.math.order(x, y);
        }
        if (jinjaText(a)) |x| {
            if (jinjaText(b)) |y| {
                if (case_sensitive) return std.mem.order(u8, x, y);
                const shared = @min(x.len, y.len);
                for (x[0..shared], y[0..shared]) |p, q| {
                    const order = std.math.order(std.ascii.toLower(p), std.ascii.toLower(q));
                    if (order != .eq) return order;
                }
                return std.math.order(x.len, y.len);
            }
        }
        if (a == .list and b == .list) {
            const x = a.list.items.items;
            const y = b.list.items.items;
            const shared = @min(x.len, y.len);
            for (x[0..shared], y[0..shared]) |p, q| {
                const order = try jinjaOrder(p, q, case_sensitive);
                if (order != .eq) return order;
            }
            return std.math.order(x.len, y.len);
        }
        return exceptions.TemplateError.TypeError;
    }

    /// A number or boolean as Python orders it, or null for anything else.
    ///
    /// - `v`: The value.
    /// - Returns: Its value as a float, booleans as 0 and 1.
    fn jinjaNumber(v: Value) ?f64 {
        return switch (v) {
            .integer => |i| @floatFromInt(i),
            .float => |f| f,
            .boolean => |b| if (b) 1 else 0,
            else => null,
        };
    }

    /// A string's text, or null for anything else.
    ///
    /// - `v`: The value.
    /// - Returns: The text, borrowed from `v`.
    fn jinjaText(v: Value) ?[]const u8 {
        return switch (v) {
            .string => |text| text,
            .markup => |markup| markup.content,
            else => null,
        };
    }

    /// llama.cpp's `sort` (value.cpp): `reverse`, `case_sensitive` and
    /// `attribute` by keyword or at positions 1-3, the comparison its
    /// `value_compare` makes -- numbers as numbers, anything with a string as
    /// strings, always case-sensitive (its `case_sensitive` is read and
    /// ignored) -- and equal items kept in order, as libc++'s `std::sort`
    /// keeps the short lists templates sort. An attribute on items that are
    /// not mappings (or, for an integer attribute, lists) is an error.
    ///
    /// - `allocator`: Owns the returned value.
    /// - `val`: The filter's input.
    /// - `args`: The positional arguments after the input.
    /// - `kwargs`: The keyword arguments.
    /// - Returns: The sorted copy, owned by `allocator`.
    fn sortLlama(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value)) !Value {
        if (1 + args.len + kwargs.count() > 4) return exceptions.TemplateError.RuntimeError;
        if (val != .list) return exceptions.TemplateError.TypeError;
        const reverse_value: Value = kwargs.get("reverse") orelse (if (args.len > 0) args[0] else Value{ .undefined = .{ .name = "", .behavior = .lenient } });
        const attribute: ?Value = kwargs.get("attribute") orelse (if (args.len > 2) args[2] else null);
        const reverse_order = try reverse_value.isTruthy();

        const Entry = struct { value: Value, key: Value };
        var entries = std.ArrayList(Entry).empty;
        defer entries.deinit(allocator);
        for (val.list.items.items) |item| {
            var key = item;
            if (attribute) |attr_value| switch (attr_value) {
                .undefined => {},
                .integer => |index| {
                    if (item != .list) return exceptions.TemplateError.RuntimeError;
                    const n: i64 = @intCast(item.list.items.items.len);
                    const i = if (index < 0) index + n else index;
                    key = if (i >= 0 and i < n) item.list.items.items[@intCast(i)] else .{ .null = {} };
                },
                else => {
                    if (item != .dict) return exceptions.TemplateError.RuntimeError;
                    const name = try llama_repr.LlamaRepr.asString(allocator, attr_value);
                    defer allocator.free(name);
                    key = item.dict.get(name) orelse .{ .null = {} };
                },
            };
            try entries.append(allocator, .{ .value = item, .key = key });
        }

        const SortContext = struct {
            const Self = @This();
            reverse: bool,
            allocator: std.mem.Allocator,
            failed: *bool,

            fn order(self: Self, left: Value, right: Value) std.math.Order {
                const ln: ?f64 = switch (left) {
                    .integer => |i| @floatFromInt(i),
                    .float => |f| f,
                    else => null,
                };
                const rn: ?f64 = switch (right) {
                    .integer => |i| @floatFromInt(i),
                    .float => |f| f,
                    else => null,
                };
                if (ln != null and rn != null) return std.math.order(ln.?, rn.?);
                if (left != .string and right != .string) {
                    self.failed.* = true;
                    return .eq;
                }
                const ls = llama_repr.LlamaRepr.asString(self.allocator, left) catch {
                    self.failed.* = true;
                    return .eq;
                };
                defer self.allocator.free(ls);
                const rs = llama_repr.LlamaRepr.asString(self.allocator, right) catch {
                    self.failed.* = true;
                    return .eq;
                };
                defer self.allocator.free(rs);
                return std.mem.order(u8, ls, rs);
            }

            fn lessThan(self: Self, left: Entry, right: Entry) bool {
                const o = self.order(left.key, right.key);
                return if (self.reverse) o == .gt else o == .lt;
            }
        };
        var failed = false;
        std.sort.insertion(Entry, entries.items, SortContext{ .reverse = reverse_order, .allocator = allocator, .failed = &failed }, SortContext.lessThan);
        if (failed) return exceptions.TemplateError.TypeError;

        const result = try allocator.create(value_mod.List);
        result.* = value_mod.List.init(allocator);
        errdefer result.deinit(allocator);
        try result.items.ensureTotalCapacity(allocator, entries.items.len);
        for (entries.items) |entry| result.items.appendAssumeCapacity(try entry.value.deepCopy(allocator));
        return .{ .list = result };
    }

    /// Stable O(n log n) sequence sort with keys computed once per item.
    fn sortJinja2(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        _ = ctx;
        _ = env;

        var reverse_order = false;
        var case_sensitive = false;
        var attribute: ?[]const u8 = null;
        if (args.len > 0 and args[0] == .boolean) reverse_order = args[0].boolean;
        if (args.len > 1 and args[1] == .boolean) case_sensitive = args[1].boolean;
        if (args.len > 2 and args[2] == .string) attribute = args[2].string;
        // Preserve the prior convenience form where a lone string is the attribute.
        for (args) |arg| if (arg == .string) {
            attribute = arg.string;
        };

        if (val != .list) return try val.deepCopy(allocator);

        // keys are borrowed from `val`, which outlives the sort
        const Entry = struct {
            value: Value,
            key: Value,
        };
        var entries = std.ArrayList(Entry).empty;
        defer entries.deinit(allocator);
        try entries.ensureTotalCapacity(allocator, val.list.items.items.len);
        errdefer for (entries.items) |*entry| entry.value.deinit(allocator);

        for (val.list.items.items) |item| {
            entries.appendAssumeCapacity(.{ .value = try item.deepCopy(allocator), .key = sortAttributeValue(item, attribute) });
        }

        const SortContext = struct {
            reverse: bool,
            case_sensitive: bool,
            failed: ?FilterError = null,

            fn lessThan(sort_context: *@This(), left: Entry, right: Entry) bool {
                const order = jinjaOrder(left.key, right.key, sort_context.case_sensitive) catch |err| {
                    sort_context.failed = err;
                    return false;
                };
                return if (sort_context.reverse) order == .gt else order == .lt;
            }
        };
        var sort_context: SortContext = .{ .reverse = reverse_order, .case_sensitive = case_sensitive };
        std.sort.block(Entry, entries.items, &sort_context, SortContext.lessThan);
        if (sort_context.failed) |err| return err;

        const result = try allocator.create(value_mod.List);
        result.* = value_mod.List.init(allocator);
        errdefer result.deinit(allocator);
        try result.items.ensureTotalCapacity(allocator, entries.items.len);
        for (entries.items) |entry| result.items.appendAssumeCapacity(entry.value);
        entries.clearRetainingCapacity();
        return .{ .list = result };
    }

    /// Sort a list: Jinja2's, or llama.cpp's under `llama_cpp_semantics`.
    ///
    /// - `allocator`: Owns the returned value.
    /// - `val`: The filter's input.
    /// - `raw_args`: `reverse`, `case_sensitive`, then `attribute`, by position.
    /// - `kwargs`: The same by name; under llama.cpp semantics llama.cpp's own.
    /// - `ctx`: The template context, if any.
    /// - `env`: The environment, if any; decides which semantics apply.
    /// - Returns: The sorted copy, owned by `allocator`.
    pub fn sort(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        if (llamaMode(env)) return sortLlama(allocator, val, raw_args, kwargs);
        var arg_slots: [3]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{ .{ .name = "reverse", .default = .{ .boolean = false } }, .{ .name = "case_sensitive", .default = .{ .boolean = false } }, .{ .name = "attribute", .default = .{ .null = {} } } });
        return sortJinja2(allocator, val, args, kwargs, ctx, env);
    }

    /// Report whether the environment a filter runs in asked for llama.cpp's
    /// semantics (`Environment.llama_cpp_semantics`).
    ///
    /// - `env`: The filter's environment argument, if any.
    /// - Returns: True when it did.
    fn llamaMode(env: ?*anyopaque) bool {
        const environment: *const environment_mod.Environment = @ptrCast(@alignCast(env orelse return false));
        return environment.llama_cpp_semantics;
    }

    /// Find an argument as llama.cpp's `get_kwarg_or_pos` does: by keyword,
    /// else at `pos` counting the input as position 0.
    ///
    /// - `args`: The positional arguments after the input.
    /// - `kwargs`: The keyword arguments.
    /// - `name`: The keyword.
    /// - `pos`: The position, the input being 0.
    /// - Returns: The argument, or null when given neither way.
    fn llamaArg(args: []Value, kwargs: *const std.StringHashMap(Value), name: []const u8, pos: usize) ?Value {
        if (kwargs.get(name)) |v| return v;
        return if (pos >= 1 and pos - 1 < args.len) args[pos - 1] else null;
    }

    /// llama.cpp's `indent` (value.cpp): `width` spaces (or that string,
    /// or four), every line after the first unless `first`, empty lines
    /// only when `blank`.
    ///
    /// - `allocator`: Owns the returned value.
    /// - `val`: The filter's input.
    /// - `args`: The positional arguments after the input.
    /// - `kwargs`: The keyword arguments.
    /// - Returns: The indented string, owned by `allocator`.
    fn indentLlama(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value)) !Value {
        if (1 + args.len + kwargs.count() > 4) return exceptions.TemplateError.RuntimeError;
        if (val != .string) return exceptions.TemplateError.TypeError;
        const first_line = if (llamaArg(args, kwargs, "first", 2)) |v| try v.isTruthy() else false;
        const blank = if (llamaArg(args, kwargs, "blank", 3)) |v| try v.isTruthy() else false;
        var prefix: std.ArrayList(u8) = .empty;
        defer prefix.deinit(allocator);
        const width = llamaArg(args, kwargs, "width", 1);
        if (width != null and width.? == .integer) {
            try prefix.appendNTimes(allocator, ' ', @intCast(@max(width.?.integer, 0)));
        } else if (width != null and width.? == .string) {
            try prefix.appendSlice(allocator, width.?.string);
        } else {
            try prefix.appendSlice(allocator, "    ");
        }
        const input = val.string;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        // `std::getline` over the input: the lines between newlines, and a
        // last one only when text follows the last newline.
        var start: usize = 0;
        while (start < input.len) {
            const end = std.mem.indexOfScalarPos(u8, input, start, '\n') orelse input.len;
            const line = input[start..end];
            const at_start = out.items.len == 0;
            if (!at_start) try out.append(allocator, '\n');
            if (if (at_start) first_line else (line.len != 0 or blank)) try out.appendSlice(allocator, prefix.items);
            try out.appendSlice(allocator, line);
            start = end + 1;
        }
        if (input.len != 0 and input[input.len - 1] == '\n') {
            try out.append(allocator, '\n');
            if (blank) try out.appendSlice(allocator, prefix.items);
        }
        return .{ .string = try out.toOwnedSlice(allocator) };
    }

    /// llama.cpp's `map` (value.cpp): only the `attribute=` form -- an
    /// item's attribute, or its `default` -- a string or integer attribute.
    ///
    /// - `allocator`: Owns the returned value.
    /// - `val`: The filter's input.
    /// - `args`: The positional arguments after the input.
    /// - `kwargs`: The keyword arguments.
    /// - Returns: The mapped list, owned by `allocator`.
    fn mapLlama(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value)) !Value {
        if (val == .null or val == .undefined) return Value{ .list = try createList(allocator, 0) };
        if (val != .list) return exceptions.TemplateError.TypeError;
        if (kwargs.count() == 0) return exceptions.TemplateError.RuntimeError;
        const attribute = llamaArg(args, kwargs, "attribute", 1) orelse return exceptions.TemplateError.RuntimeError;
        if (attribute != .string and attribute != .integer) return exceptions.TemplateError.RuntimeError;
        const default_val: Value = kwargs.get("default") orelse .{ .undefined = .{ .name = "", .behavior = .lenient } };
        const result = try createList(allocator, val.list.items.items.len);
        errdefer result.deinit(allocator);
        for (val.list.items.items) |item| {
            const got: Value = attributeLlama(item, attribute) orelse default_val;
            result.items.appendAssumeCapacity(try got.deepCopy(allocator));
        }
        return Value{ .list = result };
    }

    /// llama.cpp's `get_attribute` (value.cpp:296 @171527522): a list item
    /// by an integer, a boolean or a string of digits as its index (negative
    /// from the end), a mapping's item by key, nothing of anything else.
    ///
    /// - `item`: The value the attribute is read from.
    /// - `attribute`: The attribute, not undefined.
    /// - Returns: The attribute, borrowed from `item`; null when missing.
    fn attributeLlama(item: Value, attribute: Value) ?Value {
        switch (item) {
            .list => |l| {
                const index: i64 = switch (attribute) {
                    .integer => |i| i,
                    .boolean => |b| @intFromBool(b),
                    .string => |text| blk: {
                        if (text.len == 0) return null;
                        for (text) |c| if (!std.ascii.isDigit(c)) return null;
                        break :blk std.fmt.parseInt(i64, text, 10) catch return null;
                    },
                    else => return null,
                };
                const n: i64 = @intCast(l.items.items.len);
                const k = if (index < 0) index + n else index;
                return if (k >= 0 and k < n) l.items.items[@intCast(k)] else null;
            },
            .dict => |d| return if (attribute == .string) d.get(attribute.string) else null,
            else => return null,
        }
    }

    /// llama.cpp's `sum` (value.cpp:1102 @171527522, new in v1.1.0): the
    /// items, or their `attribute`, added to `start` as `+` adds them -- in
    /// doubles, an integer result unless `start` or an item is a float -- and
    /// any item that is not an integer or a float, or lacks the attribute,
    /// raises. An undefined input sums to 0.
    ///
    /// - `val`: The filter's input.
    /// - `args`: `attribute` and `start`, positionally.
    /// - `kwargs`: `attribute` and `start`.
    /// - Returns: The sum.
    fn sumLlama(val: Value, args: []Value, kwargs: *const std.StringHashMap(Value)) !Value {
        if (val == .undefined) return Value{ .integer = 0 };
        if (val != .list) return exceptions.TemplateError.TypeError;
        var keys = kwargs.keyIterator();
        while (keys.next()) |key| {
            if (!std.mem.eql(u8, key.*, "attribute") and !std.mem.eql(u8, key.*, "start")) return exceptions.TemplateError.RuntimeError;
        }
        if (1 + args.len + kwargs.count() > 3) return exceptions.TemplateError.RuntimeError;
        const attribute: ?Value = if (llamaArg(args, kwargs, "attribute", 1)) |a| (if (a == .undefined) null else a) else null;
        const start: ?Value = if (llamaArg(args, kwargs, "start", 2)) |a| (if (a == .undefined) null else a) else null;
        var is_float = start != null and start.? == .float;
        var total: f64 = if (start) |s| switch (s) {
            .integer => |i| llama_repr.LlamaRepr.intAsFloat(i),
            .float => |f| f,
            .boolean => |b| if (b) 1.0 else 0.0,
            else => return exceptions.TemplateError.TypeError,
        } else 0.0;
        for (val.list.items.items) |item| {
            const v = if (attribute) |a| (attributeLlama(item, a) orelse return exceptions.TemplateError.RuntimeError) else item;
            switch (v) {
                .integer => |i| total += llama_repr.LlamaRepr.intAsFloat(i),
                .float => |f| {
                    is_float = true;
                    total += f;
                },
                else => return exceptions.TemplateError.RuntimeError,
            }
        }
        return if (is_float) Value{ .float = total } else Value{ .integer = value_mod.floatToInt(total) };
    }

    /// Sum the numeric items of a list, as Jinja2's `sum(iterable,
    /// attribute=None, start=0)`.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to sum; items (or attributes) that convert to neither
    ///   number are skipped.
    /// - `args`: `attribute`, then `start`, positionally.
    /// - `kwargs`: `attribute` -- a key, an index, or a dotted path of them --
    ///   and `start`, the number the sum starts from.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` switches to llama.cpp's behaviour.
    /// - Returns: An integer, or a float once `start` or any item is a float (or
    ///   only converts to one), or once integers overflow. A non-list comes back
    ///   as a deep copy, owned by the caller.
    pub fn sum(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = ctx;
        if (llamaMode(env)) return sumLlama(val, args, kwargs);
        if (val != .list) return try val.deepCopy(allocator);

        const attribute: ?Value = kwargs.get("attribute") orelse if (args.len > 0) args[0] else null;
        const start: ?Value = kwargs.get("start") orelse if (args.len > 1) args[1] else null;

        var total_int: i64 = 0;
        var total_float: f64 = 0.0;
        var has_float = false;
        if (start) |s| switch (s) {
            .float => |f| {
                total_float = f;
                has_float = true;
            },
            else => total_int = s.toInteger() orelse 0,
        };

        for (val.list.items.items) |item| {
            const v = if (attribute) |a| (attributePath(item, a) orelse continue) else item;
            const number: Value = switch (v) {
                .integer, .float => v,
                else => if (v.toInteger()) |i| Value{ .integer = i } else if (v.toFloat()) |f| Value{ .float = f } else continue,
            };
            if (number == .integer and !has_float) {
                if (std.math.add(i64, total_int, number.integer)) |added| {
                    total_int = added;
                    continue;
                } else |_| {}
            }
            if (!has_float) {
                total_float = @floatFromInt(total_int);
                has_float = true;
            }
            total_float += if (number == .float) number.float else @floatFromInt(number.integer);
        }
        return if (has_float) Value{ .float = total_float } else Value{ .integer = total_int };
    }

    /// Jinja2's `make_attrgetter` lookup: `attribute` as a mapping key or a
    /// list index, a string split on dots into a path of them.
    ///
    /// - `item`: The value to read from.
    /// - `attribute`: A string (path) or an integer.
    /// - Returns: The value found, borrowed from `item`; null when missing.
    fn attributePath(item: Value, attribute: Value) ?Value {
        var buffer: [24]u8 = undefined;
        const path = switch (attribute) {
            .string => |text| text,
            .integer => |i| std.fmt.bufPrint(&buffer, "{d}", .{i}) catch return null,
            else => return null,
        };
        var current = item;
        var steps = std.mem.splitScalar(u8, path, '.');
        while (steps.next()) |step| {
            current = switch (current) {
                .dict => |d| d.get(step),
                .list => |l| blk: {
                    const index = std.fmt.parseInt(usize, step, 10) catch break :blk null;
                    break :blk if (index < l.items.items.len) l.items.items[index] else null;
                },
                else => null,
            } orelse return null;
        }
        return current;
    }

    /// Get unique items, keeping first occurrences in order, as Jinja2's
    /// `unique` does: strings compared without regard to ASCII case unless
    /// `case_sensitive`, by an `attribute` path when one is given.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to deduplicate.
    /// - `raw_args`: `case_sensitive` (default false), then `attribute`; under llama.cpp semantics llama.cpp's.
    /// - `kwargs`: The same by name.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` switches to llama.cpp's behaviour.
    /// - Returns: A new list of copies, owned by the caller; a deep copy of a non-list.
    pub fn unique(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        if (llamaMode(env) and val == .list) return uniqueLlama(allocator, val, raw_args, kwargs);
        _ = ctx;
        var arg_slots: [2]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{ .{ .name = "case_sensitive", .default = .{ .boolean = false } }, .{ .name = "attribute", .default = .{ .null = {} } } });
        const case_sensitive = args.len > 0 and try args[0].isTruthy();
        const attribute: ?[]const u8 = if (args.len > 1) switch (args[1]) {
            .string => |text| text,
            .null, .undefined => null,
            else => return exceptions.TemplateError.TypeError,
        } else null;

        return switch (val) {
            .list => |l| {
                const result_list = try createList(allocator, l.items.items.len);
                errdefer (Value{ .list = result_list }).deinit(allocator);

                // keys are borrowed from `val`
                var seen = std.ArrayList(Value).empty;
                defer seen.deinit(allocator);
                try seen.ensureTotalCapacity(allocator, l.items.items.len);

                for (l.items.items) |item| {
                    const key = sortAttributeValue(item, attribute);
                    const is_duplicate = for (seen.items) |seen_key| {
                        if (try sameKey(key, seen_key, case_sensitive)) break true;
                    } else false;
                    if (!is_duplicate) {
                        seen.appendAssumeCapacity(key);
                        result_list.items.appendAssumeCapacity(try item.deepCopy(allocator));
                    }
                }

                return Value{ .list = result_list };
            },
            else => try val.deepCopy(allocator),
        };
    }

    /// Whether two `unique` keys are the same: two strings compared without
    /// regard to ASCII case unless `case_sensitive`, anything else by equality.
    ///
    /// - `a`: One key; borrowed.
    /// - `b`: The other; borrowed.
    /// - `case_sensitive`: Whether case tells two strings apart.
    /// - Returns: True when they are the same key.
    fn sameKey(a: Value, b: Value, case_sensitive: bool) !bool {
        if (!case_sensitive) {
            if (jinjaText(a)) |x| if (jinjaText(b)) |y| return std.ascii.eqlIgnoreCase(x, y);
        }
        return a.isEqual(b);
    }

    /// llama.cpp's `unique` (value.cpp): the first item of each `value_compare`
    /// equal key, the key being the item or its `attribute`. `case_sensitive`
    /// is read and not honoured, as there.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The list.
    /// - `args`: `case_sensitive`, then `attribute`, by position.
    /// - `kwargs`: The same, by name.
    /// - Returns: A new list, owned by the caller.
    fn uniqueLlama(allocator: std.mem.Allocator, val: Value, args: []const Value, kwargs: *const std.StringHashMap(Value)) !Value {
        if (args.len + kwargs.count() > 2) return exceptions.TemplateError.TypeError;
        const attribute: ?Value = kwargs.get("attribute") orelse if (args.len > 1) args[1] else null;
        const attr_name: ?[]const u8 = if (attribute) |a| switch (a) {
            .undefined => null,
            .string => |s| s,
            else => "",
        } else null;

        const list_items = val.list.items.items;
        const result_list = try createList(allocator, list_items.len);
        errdefer (Value{ .list = result_list }).deinit(allocator);
        var seen = std.ArrayList(Value).empty;
        defer seen.deinit(allocator);
        try seen.ensureTotalCapacity(allocator, list_items.len);
        next: for (list_items) |item| {
            const key: Value = if (attr_name) |name| switch (item) {
                .dict => |dict| dict.get(name) orelse .{ .undefined = .{ .name = name, .behavior = .lenient } },
                else => .{ .undefined = .{ .name = name, .behavior = .lenient } },
            } else item;
            for (seen.items) |s| {
                if (try llama_repr.LlamaRepr.compareEq(allocator, s, key)) continue :next;
            }
            seen.appendAssumeCapacity(key);
            result_list.items.appendAssumeCapacity(try item.deepCopy(allocator));
        }
        return Value{ .list = result_list };
    }

    // ============================================================================
    // Number Filters
    // ============================================================================

    /// Convert to float, as Jinja2's `float` does.
    ///
    /// - `allocator`: Allocator a returned default is copied with.
    /// - `val`: The filter's input: a number, a boolean, or a string Python's `float()` reads.
    /// - `raw_args`: `default`, returned when `val` converts to no float (default 0.0).
    /// - `kwargs`: `default` by name.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` `default` is not read.
    /// - Returns: The float, or a copy of `default`, owned by the caller.
    pub fn float(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = ctx;
        var arg_slots: [1]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{.{ .name = "default", .default = .{ .float = 0.0 } }});
        if (llamaMode(env)) {
            if (val.toFloat()) |f| return Value{ .float = f };
            if (val.toInteger()) |i| return Value{ .float = @floatFromInt(i) };
            return Value{ .float = 0.0 };
        }

        const parsed: ?f64 = switch (val) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            .boolean => |b| if (b) 1 else 0,
            .string => |text| pythonFloat(text),
            .markup => |markup| pythonFloat(markup.content),
            else => null,
        };
        if (parsed) |f| return Value{ .float = f };
        return if (args.len > 0) try args[0].deepCopy(allocator) else Value{ .float = 0.0 };
    }

    /// Python's `float(text)`: the number with surrounding whitespace ignored,
    /// `inf` and `nan` included, or null for text that is no number.
    ///
    /// - `text`: The text.
    /// - Returns: The number, or null.
    fn pythonFloat(text: []const u8) ?f64 {
        const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
        if (trimmed.len == 0) return null;
        // `parseFloat` reads hex floats (`0x1A`), which Python's `float()` does not
        if (std.mem.findAny(u8, trimmed, "xX") != null) return null;
        return std.fmt.parseFloat(f64, trimmed) catch null;
    }

    /// Convert to integer, as Jinja2's `int` does: a string is read in `base`,
    /// or failing that as a float and truncated.
    ///
    /// - `allocator`: Allocator a returned default is copied with.
    /// - `val`: The filter's input.
    /// - `raw_args`: `default`, returned when `val` converts to no integer (default 0), then the string's `base` (default 10, 0 to read a prefix).
    /// - `kwargs`: `default` and `base` by name.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` neither argument is read.
    /// - Returns: The integer, or a copy of `default`, owned by the caller; fails with `error.TypeError` for a base that is not 0 or 2 to 36.
    pub fn int(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = ctx;
        var arg_slots: [2]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{ .{ .name = "default", .default = .{ .integer = 0 } }, .{ .name = "base", .default = .{ .integer = 10 } } });
        if (llamaMode(env)) {
            if (val.toInteger()) |i| return Value{ .integer = i };
            if (val.toFloat()) |f| return Value{ .integer = value_mod.floatToInt(f) };
            return Value{ .integer = 0 };
        }

        const base: u8 = if (args.len > 1) blk: {
            const b = args[1].toInteger() orelse return exceptions.TemplateError.TypeError;
            if (b != 0 and (b < 2 or b > 36)) return exceptions.TemplateError.TypeError;
            break :blk @intCast(b);
        } else 10;
        // NaN is no integer, so it takes `default`, as Python's `int()` fails
        // on it; an infinity saturates as every float conversion here does
        const truncated = struct {
            fn f(x: f64) ?i64 {
                return if (std.math.isNan(x)) null else value_mod.floatToInt(@trunc(x));
            }
        }.f;
        const parsed: ?i64 = switch (val) {
            .integer => |i| i,
            .boolean => |b| @intFromBool(b),
            .float => |f| truncated(f),
            .string => |text| pythonInt(text, base) orelse if (pythonFloat(text)) |f| truncated(f) else null,
            .markup => |markup| pythonInt(markup.content, base) orelse if (pythonFloat(markup.content)) |f| truncated(f) else null,
            else => null,
        };
        if (parsed) |i| return Value{ .integer = i };
        return if (args.len > 0) try args[0].deepCopy(allocator) else Value{ .integer = 0 };
    }

    /// Python's `int(text, base)`: the integer with surrounding whitespace
    /// ignored and a `0x`, `0o` or `0b` prefix allowed where `base` matches
    /// it (any of them for base 0), or null for text that is no integer.
    ///
    /// - `text`: The text.
    /// - `base`: 0, or 2 to 36.
    /// - Returns: The integer, or null.
    fn pythonInt(text: []const u8, base: u8) ?i64 {
        var digits = std.mem.trim(u8, text, &std.ascii.whitespace);
        var negative = false;
        if (digits.len > 0 and (digits[0] == '-' or digits[0] == '+')) {
            negative = digits[0] == '-';
            digits = digits[1..];
        }
        var radix = base;
        if (digits.len > 2 and digits[0] == '0') {
            const marked: u8 = switch (std.ascii.toLower(digits[1])) {
                'x' => 16,
                'o' => 8,
                'b' => 2,
                else => 0,
            };
            if (marked != 0) {
                // a prefix must match the base, which `parseInt` does not check
                if (base != 0 and base != marked) return null;
                radix = marked;
                digits = digits[2..];
            }
        }
        if (radix == 0) radix = 10;
        if (digits.len == 0 or digits[0] == '_' or digits[0] == '+' or digits[0] == '-') return null;
        const magnitude = std.fmt.parseInt(i64, digits, radix) catch return null;
        return if (negative) -magnitude else magnitude;
    }

    /// Round a number, as Jinja2's `round` does: `common` is Python's
    /// `round`, ties to even; `ceil` and `floor` round up or down.
    ///
    /// - `val`: The filter's input.
    /// - `raw_args`: `precision` in decimal places (default 0), then `method`: `common`, `ceil` or `floor` (default `common`).
    /// - `kwargs`: `precision` and `method` by name.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any.
    /// - Returns: A float; an integer for an integer input rounded `common`, as Python's `round` gives; fails with `error.RuntimeError` for an unknown method and `error.TypeError` for a non-number.
    pub fn round(_: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = ctx;
        var arg_slots: [2]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{ .{ .name = "precision", .default = .{ .integer = 0 } }, .{ .name = "method", .default = .{ .string = "common" } } });

        const precision = if (args.len > 0) (args[0].toInteger() orelse return exceptions.TemplateError.TypeError) else 0;
        const method = if (args.len > 1) switch (args[1]) {
            .string => |text| text,
            else => return exceptions.TemplateError.RuntimeError,
        } else "common";
        const common = std.mem.eql(u8, method, "common");
        if (!common and !std.mem.eql(u8, method, "ceil") and !std.mem.eql(u8, method, "floor")) {
            return exceptions.TemplateError.RuntimeError;
        }

        const number: f64 = switch (val) {
            .integer => |i| @floatFromInt(i),
            .float => |f| f,
            .boolean => |b| if (b) 1 else 0,
            else => return exceptions.TemplateError.TypeError,
        };
        const multiplier = std.math.pow(f64, 10.0, @floatFromInt(std.math.clamp(precision, -308, 308)));
        const scaled = number * multiplier;
        const rounded = if (!common)
            (if (std.mem.eql(u8, method, "ceil")) @ceil(scaled) else @floor(scaled))
        else if (@abs(scaled - @trunc(scaled)) == 0.5)
            // an exact tie goes to the even neighbour, as Python's `round` does
            2.0 * @round(scaled / 2.0)
        else
            @round(scaled);
        const result = rounded / multiplier;

        if (common and val == .integer) return Value{ .integer = value_mod.floatToInt(result) };
        return Value{ .float = result };
    }

    /// Smallest item of a list, as Jinja2 orders it (`sort`).
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to search.
    /// - `raw_args`: `case_sensitive` (default false), then an `attribute` path to compare by.
    /// - `kwargs`: The same by name.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` llama.cpp's comparison applies.
    /// - Returns: A copy of the item, owned by the caller; undefined for an empty list; fails with `error.TypeError` for a non-list or items that cannot be ordered.
    pub fn min(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = ctx;
        return extreme(allocator, val, raw_args, kwargs, env, true);
    }

    /// Largest item of a list, as Jinja2 orders it (`sort`).
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to search.
    /// - `raw_args`: `case_sensitive` (default false), then an `attribute` path to compare by.
    /// - `kwargs`: The same by name.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` llama.cpp's comparison applies.
    /// - Returns: A copy of the item, owned by the caller; undefined for an empty list; fails with `error.TypeError` for a non-list or items that cannot be ordered.
    pub fn max(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = ctx;
        return extreme(allocator, val, raw_args, kwargs, env, false);
    }

    /// The first smallest or largest item of a list, copied: Jinja2's
    /// `do_min`/`do_max`, or llama.cpp's (value.cpp:1312 @1579b0254), which
    /// takes `attribute` at position 2, ignores `case_sensitive` and orders as
    /// its `value_compare` does.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The list.
    /// - `raw_args`: `case_sensitive`, then `attribute`.
    /// - `kwargs`: The same by name.
    /// - `env`: The environment, if any.
    /// - `find_minimum`: True for `min`, false for `max`.
    /// - Returns: A copy of the item, owned by the caller; undefined for an
    ///   empty list.
    fn extreme(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), env: ?*anyopaque, comptime find_minimum: bool) !Value {
        var arg_slots: [2]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{ .{ .name = "case_sensitive", .default = .{ .boolean = false } }, .{ .name = "attribute", .default = .{ .null = {} } } });
        if (val != .list) return exceptions.TemplateError.TypeError;
        const items_in = val.list.items.items;
        if (items_in.len == 0) return undefinedIn(env);

        const llama = llamaMode(env);
        const attribute_value: ?Value = if (llama) llamaArg(args, kwargs, "attribute", 2) else if (args.len > 1) args[1] else null;
        const attribute: ?[]const u8 = if (attribute_value) |a| switch (a) {
            .string => |text| text,
            .null, .undefined => null,
            else => return exceptions.TemplateError.TypeError,
        } else null;
        const case_sensitive = !llama and args.len > 0 and try args[0].isTruthy();

        var selected = items_in[0];
        for (items_in[1..]) |item| {
            const candidate = sortAttributeValue(item, attribute);
            const current = sortAttributeValue(selected, attribute);
            const replaces = if (llama)
                try llama_repr.LlamaRepr.compareLess(allocator, if (find_minimum) candidate else current, if (find_minimum) current else candidate)
            else
                try jinjaOrder(candidate, current, case_sensitive) == if (find_minimum) std.math.Order.lt else std.math.Order.gt;
            if (replaces) selected = item;
        }
        return try selected.deepCopy(allocator);
    }

    /// An undefined value with the environment's undefined behavior, as a
    /// filter answers when there is nothing to return (`min` of `[]`).
    ///
    /// - `env`: The environment, if any.
    /// - Returns: The undefined; it owns nothing.
    fn undefinedIn(env: ?*anyopaque) Value {
        const behavior = if (env) |e| @as(*const environment_mod.Environment, @ptrCast(@alignCast(e))).undefined_behavior else .lenient;
        return .{ .undefined = .{ .name = "", .behavior = behavior } };
    }

    // ============================================================================
    // Dict Filters
    // ============================================================================

    /// Sort a dictionary into `(key, value)` pairs.
    ///
    /// Stable dictionary sort supporting key/value and case modes; sort keys are stringified.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: Dict to sort.
    /// - `raw_args`: `case_sensitive` (default false), `by`: `key` or `value` (default `key`), then `reverse` (default false).
    /// - `kwargs`: The same by name.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` switches to llama.cpp's ordering.
    /// - Returns: A list of two-item lists, owned by the caller; a deep copy of a non-dict; fails with `error.TypeError` when `by` is neither `key` nor `value`.
    pub fn dictsort(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = ctx;
        if (llamaMode(env) and val == .dict) return dictsortLlama(allocator, val.dict, raw_args, kwargs);
        var arg_slots: [3]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{ .{ .name = "case_sensitive", .default = .{ .boolean = false } }, .{ .name = "by", .default = .{ .string = "key" } }, .{ .name = "reverse", .default = .{ .boolean = false } } });

        if (val != .dict) return try val.deepCopy(allocator);
        const case_sensitive = args.len > 0 and try args[0].toBoolean();
        const by = if (args.len > 1 and args[1] == .string) args[1].string else "key";
        if (!std.mem.eql(u8, by, "key") and !std.mem.eql(u8, by, "value")) {
            return exceptions.TemplateError.TypeError;
        }
        const descending = args.len > 2 and try args[2].toBoolean();

        const Entry = struct {
            key: []const u8,
            value: Value,
            sort_key: []u8,
        };
        var entries = std.ArrayList(Entry).empty;
        defer entries.deinit(allocator);
        try entries.ensureTotalCapacity(allocator, val.dict.map.count());
        defer for (entries.items) |entry| allocator.free(entry.sort_key);

        var iterator = val.dict.map.iterator();
        while (iterator.next()) |map_entry| {
            const sort_value = if (std.mem.eql(u8, by, "key"))
                Value{ .string = map_entry.key_ptr.* }
            else
                map_entry.value_ptr.*;
            const sort_key = @constCast(try sort_value.toString(allocator));
            if (!case_sensitive) {
                for (sort_key) |*byte| byte.* = std.ascii.toLower(byte.*);
            }
            entries.appendAssumeCapacity(.{
                .key = map_entry.key_ptr.*,
                .value = map_entry.value_ptr.*,
                .sort_key = sort_key,
            });
        }

        // Descending keeps equal keys in order, as Python's `reverse=True` does.
        const SortContext = struct {
            descending: bool,
            fn lessThan(self: @This(), left: Entry, right: Entry) bool {
                const wanted: std.math.Order = if (self.descending) .gt else .lt;
                return std.mem.order(u8, left.sort_key, right.sort_key) == wanted;
            }
        };
        std.sort.block(Entry, entries.items, SortContext{ .descending = descending }, SortContext.lessThan);

        const result = try allocator.create(value_mod.List);
        result.* = value_mod.List.init(allocator);
        errdefer result.deinit(allocator);
        try result.items.ensureTotalCapacity(allocator, entries.items.len);

        for (entries.items) |entry| {
            // A `(key, value)` pair per entry, as Jinja2 returns, so `for k, v in d|dictsort` unpacks.
            const pair = try createList(allocator, 2);
            errdefer pair.deinit(allocator);
            // Each returned pair must own its key and value independently of the source mapping.
            pair.items.appendAssumeCapacity(try val.dict.keyValue(allocator, entry.key));
            pair.items.appendAssumeCapacity(try entry.value.deepCopy(allocator));
            result.items.appendAssumeCapacity(.{ .list = pair });
        }
        return .{ .list = result };
    }

    /// llama.cpp's `dictsort` (value.cpp:1487 @171527522): by key, or by
    /// value with `by='value'`, as `value_compare` orders them -- numbers as
    /// numbers, a string against a number or a string as strings, always
    /// case-sensitive -- descending with `reverse`; two booleans raise.
    ///
    /// - `allocator`: Owns the returned value.
    /// - `dict`: The mapping.
    /// - `args`: `case_sensitive` (ignored), `by`, `reverse`, positionally.
    /// - `kwargs`: The same by keyword.
    /// - Returns: A list of `(key, value)` pairs, owned by the caller; a key
    ///   written as an integer or a float comes back as one.
    fn dictsortLlama(allocator: std.mem.Allocator, dict: *value_mod.Dict, args: []Value, kwargs: *const std.StringHashMap(Value)) !Value {
        const by_value = if (llamaArg(args, kwargs, "by", 2)) |by| by == .string and std.mem.eql(u8, by.string, "value") else false;
        const descending = if (llamaArg(args, kwargs, "reverse", 3)) |r| try r.isTruthy() else false;
        const n = dict.map.count();
        const keys = try allocator.alloc(Value, n);
        var made: usize = 0;
        defer {
            for (keys[0..made]) |k| k.deinit(allocator);
            allocator.free(keys);
        }
        for (dict.map.keys()) |key| {
            keys[made] = try dict.keyValue(allocator, key);
            made += 1;
        }
        const order = try allocator.alloc(usize, n);
        defer allocator.free(order);
        for (order, 0..) |*slot, i| slot.* = i;
        const SortContext = struct {
            sort_keys: []const Value,
            reverse: bool,
            allocator: std.mem.Allocator,
            failed: ?llama_repr.LlamaRepr.Error = null,

            fn lessThan(self: *@This(), a: usize, b: usize) bool {
                const x = self.sort_keys[a];
                const y = self.sort_keys[b];
                const less = llama_repr.LlamaRepr.compareLess(self.allocator, if (self.reverse) y else x, if (self.reverse) x else y) catch |err| {
                    self.failed = err;
                    return false;
                };
                return less;
            }
        };
        var sort_context: SortContext = .{ .sort_keys = if (by_value) dict.map.values() else keys, .reverse = descending, .allocator = allocator };
        std.sort.insertion(usize, order, &sort_context, SortContext.lessThan);
        if (sort_context.failed) |err| return err;

        const result = try createList(allocator, n);
        errdefer (Value{ .list = result }).deinit(allocator);
        for (order) |at| {
            const pair = try createList(allocator, 2);
            errdefer pair.deinit(allocator);
            pair.items.appendAssumeCapacity(try keys[at].deepCopy(allocator));
            pair.items.appendAssumeCapacity(try dict.map.values()[at].deepCopy(allocator));
            result.items.appendAssumeCapacity(.{ .list = pair });
        }
        return .{ .list = result };
    }

    /// Get items as a list of key-value pairs.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: Dict to list.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` none and undefined give an empty list.
    /// - Returns: A list of two-item lists, owned by the caller; a one-item list of any other type.
    pub fn items(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        // llama.cpp's none and undefined have no items: an empty list.
        if (llamaMode(env) and (val == .undefined or val == .null)) return Value{ .list = try createList(allocator, 0) };

        return switch (val) {
            .dict => |d| {
                const result_list = try createList(allocator, d.map.count());

                var iter = d.map.iterator();
                while (iter.next()) |entry| {
                    // Items returns owned key/value pair lists; nested list values must own their containers.
                    const entry_list = try createList(allocator, 2);
                    errdefer entry_list.deinit(allocator);
                    // Items result owns the copied key string in each returned pair.
                    entry_list.items.appendAssumeCapacity(try d.keyValue(allocator, entry.key_ptr.*));
                    entry_list.items.appendAssumeCapacity(try entry.value_ptr.*.deepCopy(allocator));
                    result_list.items.appendAssumeCapacity(Value{ .list = entry_list });
                }

                return Value{ .list = result_list };
            },
            else => {
                const result_list = try createList(allocator, 1);
                result_list.items.appendAssumeCapacity(try val.deepCopy(allocator));
                return Value{ .list = result_list };
            },
        };
    }

    // ============================================================================
    // Other Filters
    // ============================================================================

    /// Count items: a list's or dict's entries, a string's bytes.
    ///
    /// - `val`: The filter's input.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: The count as an integer; 1 for any other type.
    pub fn count(_: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        return switch (val) {
            .list => |l| Value{ .integer = @intCast(l.items.items.len) },
            .dict => |d| Value{ .integer = @intCast(d.map.count()) },
            .string => |s| Value{ .integer = @intCast(s.len) },
            else => Value{ .integer = 1 },
        };
    }

    /// Format a byte count as a human-readable file size in binary units (B, KB, MB, GB, TB).
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: Byte count; anything not numeric counts as 0.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller.
    pub fn filesizeformat(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        const bytes_int = val.toInteger();
        const bytes_float = val.toFloat();
        const bytes_f: f64 = if (bytes_int) |b| @as(f64, @floatFromInt(b)) else bytes_float orelse 0.0;

        const kb: f64 = 1024;
        const mb = kb * 1024;
        const gb = mb * 1024;
        const tb = gb * 1024;

        const abs_bytes = if (bytes_f < 0) -bytes_f else bytes_f;

        if (abs_bytes < kb) {
            return Value{ .string = try allocator.print("{d} B", .{@as(i64, @intFromFloat(bytes_f))}) };
        } else if (abs_bytes < mb) {
            return Value{ .string = try allocator.print("{d:.1} KB", .{bytes_f / kb}) };
        } else if (abs_bytes < gb) {
            return Value{ .string = try allocator.print("{d:.1} MB", .{bytes_f / mb}) };
        } else if (abs_bytes < tb) {
            return Value{ .string = try allocator.print("{d:.1} GB", .{bytes_f / gb}) };
        } else {
            return Value{ .string = try allocator.print("{d:.1} TB", .{bytes_f / tb}) };
        }
    }

    /// Group list items by attribute (simplified).
    ///
    /// Groups are keyed by the stringified attribute and come out in hash-map order, without
    /// the grouper Jinja2 pairs each group with.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to group; a non-dict item, or one missing the attribute, groups under none.
    /// - `raw_args`: Attribute name, stringified.
    /// - `kwargs`: `name` (for `attr`) or `attribute` (for `groupby`) by name.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A list of groups, each a list of deep copies, owned by the caller; a deep copy of a non-list.
    pub fn groupby(allocator: std.mem.Allocator, val: Value, raw_args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        var arg_slots: [1]Value = undefined;
        const args = try bindKeywords(&arg_slots, raw_args, kwargs, env, &.{.{ .name = "attribute" }});
        _ = ctx;

        const attr_name = if (args.len > 0) (try args[0].toString(allocator)) else "";
        defer if (args.len > 0) allocator.free(attr_name);

        return switch (val) {
            .list => |l| {
                // Group items by attribute value
                var groups = std.StringHashMap(*value_mod.List).init(allocator);
                var groups_own_lists = true;
                defer deinitGroups(allocator, &groups, groups_own_lists);
                try groups.ensureTotalCapacity(@intCast(l.items.items.len));

                for (l.items.items) |item| {
                    const group_key = switch (item) {
                        .dict => |d| d.get(attr_name) orelse Value{ .null = {} },
                        else => Value{ .null = {} },
                    };

                    const group_key_str = try group_key.toString(allocator);

                    if (groups.get(group_key_str)) |group_list| {
                        allocator.free(group_key_str);
                        try appendOwnedCopy(allocator, group_list, item);
                    } else {
                        const new_group = try createList(allocator, 1);
                        errdefer new_group.deinit(allocator);
                        try appendOwnedCopy(allocator, new_group, item);
                        groups.putAssumeCapacity(group_key_str, new_group);
                    }
                }

                const result_list = try createList(allocator, groups.count());

                var iter = groups.iterator();
                while (iter.next()) |entry| {
                    result_list.items.appendAssumeCapacity(Value{ .list = entry.value_ptr.* });
                }
                groups_own_lists = false;

                return Value{ .list = result_list };
            },
            else => try val.deepCopy(allocator),
        };
    }

    /// Pretty print with indentation.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input.
    /// - `args`: Second argument is the indent width (default 2); the first is ignored.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller.
    pub fn pprint(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        _ = ctx;
        _ = env;
        var indent_size: usize = 2;
        if (args.len > 1) {
            if (args[1].toInteger()) |size| indent_size = @intCast(@max(0, size));
        }
        return .{ .string = try value_format.pretty(allocator, val, indent_size) };
    }

    /// Pick an item from a list, indexed by the current second.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to pick from.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: The item borrowed from `val`, not copied; none for an empty list; a deep copy of a non-list, owned by the caller.
    pub fn random(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        return switch (val) {
            .list => |l| {
                if (l.items.items.len == 0) {
                    return Value{ .null = {} };
                }
                // Simple random - use index based on current time
                const index: usize = @intCast(@mod(time.timestamp(), @as(i64, @intCast(l.items.items.len))));
                return l.items.items[index];
            },
            else => try val.deepCopy(allocator),
        };
    }

    /// Mark as safe: wrap the stringified value in markup.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` returns llama.cpp's string forms instead.
    /// - Returns: Markup owned by the caller; already-escaped input comes back as a deep copy. Under llama.cpp semantics a string, as llama.cpp has no markup.
    pub fn safe(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;

        // If already escaped, return as-is
        if (val.isEscaped()) {
            return try val.deepCopy(allocator);
        }

        // llama.cpp has no markup: each type's `safe` builtin (value.cpp)
        // gives a string back -- a string itself, so its input marks travel
        // (`"Use '"|safe + name`); none, a boolean and a float as their
        // `string`, an integer as JSON, an undefined as "".
        if (llamaMode(env)) switch (val) {
            .string => return try val.deepCopy(allocator),
            .null, .boolean => return Value{ .string = try llama_repr.LlamaRepr.asString(allocator, val) },
            .float => |f| return Value{ .string = try llama_repr.LlamaRepr.floatRepr(allocator, f) },
            .integer => |i| return Value{ .string = try std.fmt.allocPrint(allocator, "{d}", .{i}) },
            .undefined => return Value{ .string = try allocator.dupe(u8, "") },
            else => {},
        };

        // Convert to string and mark as safe
        const str = try val.toString(allocator);

        const markup = try allocator.create(value_mod.Markup);
        markup.* = value_mod.Markup{ .content = str };

        return Value{ .markup = markup };
    }

    /// Mark value as safe (alias for safe) - matches Jinja2's do_mark_safe.
    ///
    /// Usage: `{{ "<b>bold</b>"|mark_safe }}`
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input.
    /// - `args`: Passed to `safe`.
    /// - `kwargs`: Passed to `safe`.
    /// - `ctx`: Passed to `safe`.
    /// - `env`: Passed to `safe`.
    /// - Returns: As `safe`.
    pub fn markSafe(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        // Simply delegate to safe filter
        return BuiltinFilters.safe(allocator, val, args, kwargs, ctx, env);
    }

    /// Mark value as unsafe (remove safe marking) - matches Jinja2's do_mark_unsafe.
    ///
    /// Converts Markup back to plain string, removing safe marking.
    /// Usage: `{{ markup_value|mark_unsafe }}`
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller.
    pub fn markUnsafe(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        // If value is Markup, extract content as plain string
        return switch (val) {
            .markup => |m| Value{ .string = try allocator.dupe(u8, m.content) },
            .string => |s| Value{ .string = try allocator.dupe(u8, s) },
            else => {
                // Convert non-string values to string
                const str = try val.toString(allocator);
                return Value{ .string = str };
            },
        };
    }

    /// Convert to string.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` containers, none, booleans and floats are written as llama.cpp writes them.
    /// - Returns: A new string, owned by the caller.
    pub fn string(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;

        // Under llama_cpp_semantics a container, none or a boolean is
        // written as llama.cpp's `as_string` writes it: `{'k': 'v'}`, `None`,
        // `True`; a float as its `string` builtin does, Python's `str()`.
        if (llamaMode(env)) switch (val) {
            .list, .dict, .null, .boolean => return Value{ .string = try llama_repr.LlamaRepr.asString(allocator, val) },
            .float => |f| return Value{ .string = try llama_repr.LlamaRepr.floatRepr(allocator, f) },
            else => {},
        };
        const str = try val.toString(allocator);
        defer allocator.free(str);
        return Value{ .string = try allocator.dupe(u8, str) };
    }

    fn tojsonJinja2(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = ctx;
        _ = env;
        var indent_size: ?usize = null;
        if (kwargs.get("indent")) |indent_value| {
            if (indent_value.toInteger()) |size| {
                if (size > 0) indent_size = @intCast(size);
            }
        } else if (args.len > 0) {
            if (args[0].toInteger()) |size| {
                if (size > 0) indent_size = @intCast(size);
            }
        }
        return .{ .string = try value_format.json(allocator, val, indent_size) };
    }

    /// Convert to JSON with optional indentation: Jinja2's, or llama.cpp's
    /// (Hugging Face's arguments, insertion order) under
    /// `llama_cpp_semantics`. Usage: `{{ data | tojson }}` or
    /// `{{ data | tojson(indent=4) }}`.
    ///
    /// - `allocator`: Owns the returned value.
    /// - `val`: The filter's input.
    /// - `args`: The positional arguments after the input.
    /// - `kwargs`: The keyword arguments.
    /// - `ctx`: The template context, if any.
    /// - `env`: The environment, if any; decides which semantics apply.
    /// - Returns: The JSON text, owned by `allocator`.
    pub fn tojson(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        if (!llamaMode(env)) return tojsonJinja2(allocator, val, args, kwargs, ctx, env);
        // llama.cpp's `tojson` (value.cpp), which is Hugging Face's:
        // `ensure_ascii`, `indent`, `separators` and `sort_keys` by keyword
        // or at positions 1-4, a mapping's keys in insertion order, items
        // separated by ", " on one line and "," across lines.
        if (1 + args.len + kwargs.count() > 5) return exceptions.TemplateError.RuntimeError;
        var json_indent: i64 = -1;
        if (llamaArg(args, kwargs, "indent", 2)) |v| if (v == .integer) {
            json_indent = v.integer;
        };
        // since llama.cpp v1.1.0 (value.cpp:285 @171527522)
        const sort_keys = if (llamaArg(args, kwargs, "sort_keys", 4)) |v| try v.isTruthy() else false;
        const ensure_ascii = if (llamaArg(args, kwargs, "ensure_ascii", 1)) |v| try v.isTruthy() else false;
        var item_sep: []const u8 = if (json_indent < 0) ", " else ",";
        var key_sep: []const u8 = ": ";
        var owned: [2]?[]u8 = .{ null, null };
        defer for (owned) |o| if (o) |x| allocator.free(x);
        if (llamaArg(args, kwargs, "separators", 3)) |v| if (v == .list) {
            const seps = v.list.items.items;
            if (seps.len > 0) {
                owned[0] = try llama_repr.LlamaRepr.asString(allocator, seps[0]);
                item_sep = owned[0].?;
            }
            if (seps.len > 1) {
                owned[1] = try llama_repr.LlamaRepr.asString(allocator, seps[1]);
                key_sep = owned[1].?;
            }
        };
        const text = try llama_repr.LlamaRepr.jsonSortKeys(allocator, val, json_indent, item_sep, key_sep, sort_keys);
        if (!ensure_ascii) return .{ .string = text };
        defer allocator.free(text);
        return .{ .string = try llama_repr.LlamaRepr.ensureAscii(allocator, text) };
    }
};
