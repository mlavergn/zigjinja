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

/// `selectattr(attr)` and `selectattr(attr, test, *args)`: whether `item`'s
/// attribute is truthy, or passes the named built-in test with `args`. A
/// missing attribute is undefined, as in Jinja2.
fn attributeMatches(item: Value, args: []const Value, ctx: ?*anyopaque, env: ?*anyopaque) FilterError!bool {
    if (args.len == 0 or args[0] != .string) return exceptions.TemplateError.TypeError;
    if (args.len == 1) return attributeTruthy(item, args[0].string);
    if (args[1] != .string) return exceptions.TemplateError.TypeError;
    const test_fn = tests_mod.BuiltinTestMap.get(args[1].string) orelse return exceptions.TemplateError.RuntimeError;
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
    /// - `args`: `default_value`, then `boolean`.
    /// - `kwargs`: `boolean`, which takes precedence over the positional one.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A deep copy of the default (`''` when none is given) or of `val`, owned by the caller.
    pub fn default(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = ctx;
        _ = env;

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

    /// Reverse a string, byte by byte.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified; a list is stringified too, not reversed.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller.
    pub fn reverse(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        var result = try allocator.alloc(u8, str.len);
        errdefer allocator.free(result);

        for (str, 0..) |c, i| {
            result[str.len - 1 - i] = c;
        }

        return Value{ .string = result };
    }

    /// Replace every occurrence of old with new.
    ///
    /// An empty `old` inserts `new` at every boundary, as Python/Jinja does.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: `old`, then `new`, both stringified.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller; a deep copy of `val` when fewer than two arguments are given.
    pub fn replace(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        _ = ctx;
        _ = env;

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
    /// - `args`: `sep`, stringified, then `maxsplit` (negative means unlimited).
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A list of owned strings, owned by the caller; fails with `error.TypeError` on an empty separator.
    pub fn split(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        _ = ctx;
        _ = env;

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
    /// - `args`: Attribute name, stringified.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: The attribute's value borrowed from `val`, not copied; none when `val` is not a dict or lacks the key; a deep copy of `val` when no name is given.
    pub fn attr(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        _ = ctx;
        _ = env;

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
    /// - `args`: `width`, clamped to `max_filter_width` (default the input's length), then a fill string whose first byte pads.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller; the input unchanged when already as wide.
    pub fn center(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        _ = ctx;
        _ = env;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        const raw_width = if (args.len > 0) (args[0].toInteger() orelse @as(i64, @intCast(str.len))) else @as(i64, @intCast(str.len));
        const width = std.math.clamp(raw_width, 0, max_filter_width);
        const fillchar = if (args.len > 1) (try args[1].toString(allocator))[0] else ' ';
        if (args.len > 1) allocator.free(try args[1].toString(allocator));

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

    /// String formatting (simple version - supports `{}` placeholders).
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: Format string, stringified.
    /// - `args`: Values for the placeholders in order, each stringified.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller; a placeholder past the last argument expands to nothing.
    pub fn format(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        _ = ctx;
        _ = env;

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

    /// Indent every line after the first with a prefix.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: The filter's input, stringified.
    /// - `args`: Prefix, stringified (default four spaces); under llama.cpp semantics `width`, `first`, `blank`.
    /// - `kwargs`: Used only under llama.cpp semantics: `width`, `first`, `blank`.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` switches to llama.cpp's behaviour.
    /// - Returns: A new string, owned by the caller.
    pub fn indent(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        if (llamaMode(env)) return indentLlama(allocator, val, args, kwargs);
        _ = ctx;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        const prefix_str = if (args.len > 0) (try args[0].toString(allocator)) else "    ";
        defer if (args.len > 0) allocator.free(prefix_str);
        const prefix = if (args.len > 0) prefix_str else "    ";

        var result = std.ArrayList(u8).empty;
        defer result.deinit(allocator);

        var line_start: usize = 0;
        var is_first_line = true;

        for (str, 0..) |c, i| {
            if (c == '\n') {
                if (!is_first_line) {
                    try result.appendSlice(allocator, prefix);
                }
                try result.appendSlice(allocator, str[line_start .. i + 1]);
                line_start = i + 1;
                is_first_line = false;
            }
        }

        // Last line
        if (line_start < str.len) {
            if (!is_first_line) {
                try result.appendSlice(allocator, prefix);
            }
            try result.appendSlice(allocator, str[line_start..]);
        }

        return Value{ .string = try result.toOwnedSlice(allocator) };
    }

    /// Join list items with a separator.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List whose items are stringified.
    /// - `args`: Separator, stringified (default empty); under llama.cpp semantics `d`, `attribute`.
    /// - `kwargs`: Used only under llama.cpp semantics: `d`, `attribute`.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` switches to llama.cpp's behaviour.
    /// - Returns: A new string, owned by the caller; a non-list comes back stringified.
    pub fn join(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = ctx;
        if (llamaMode(env) and val == .list) return joinLlama(allocator, val, args, kwargs);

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
    /// - `args`: `length` (default the input's length, clamped between the suffix length and `max_filter_width`), `killwords`, then the suffix (default `...`).
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller; the input unchanged when it already fits.
    pub fn truncate(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        _ = ctx;
        _ = env;

        const str = try val.toString(allocator);
        defer allocator.free(str);

        const raw_max_length = if (args.len > 0) (args[0].toInteger() orelse @as(i64, @intCast(str.len))) else @as(i64, @intCast(str.len));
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
    /// - `args`: `width`, clamped to 1..`max_filter_width` (default 79), then `break_long_words`, read and ignored.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new string, owned by the caller; whitespace runs collapse to single spaces or line breaks.
    pub fn wordwrap(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        _ = ctx;
        _ = env;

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
    /// - `args`: `linecount`, clamped to 1..`max_filter_width` (default 1), then `fill_with` (default none).
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A list of lists, owned by the caller; a non-list comes back as a one-item list.
    pub fn batch(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        _ = ctx;
        _ = env;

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

    /// Map over items: take an attribute of each, or stringify each (simplified).
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to map.
    /// - `args`: Attribute name, stringified; a non-dict item passes through, a missing key gives none. Under llama.cpp semantics `attribute`.
    /// - `kwargs`: Used only under llama.cpp semantics: `attribute`, `default`.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` switches to llama.cpp's behaviour.
    /// - Returns: A new list, owned by the caller; empty for none or undefined, a one-item list of any other non-list.
    pub fn map(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        if (llamaMode(env)) return mapLlama(allocator, val, args, kwargs);
        _ = ctx;

        const attr_name = if (args.len > 0) (try args[0].toString(allocator)) else "";
        defer if (args.len > 0) allocator.free(attr_name);

        return switch (val) {
            .list => |l| {
                const result_list = try createList(allocator, l.items.items.len);

                for (l.items.items) |item| {
                    if (args.len > 0) {
                        // Get attribute
                        const mapped_val = switch (item) {
                            .dict => |d| d.get(attr_name) orelse Value{ .null = {} },
                            else => item,
                        };
                        result_list.items.appendAssumeCapacity(try mapped_val.deepCopy(allocator));
                    } else {
                        // Just convert to string
                        const item_str = try item.toString(allocator);
                        result_list.items.appendAssumeCapacity(Value{ .string = item_str });
                    }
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

    /// Reject truthy items, keeping the falsy ones.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to filter.
    /// - `args`: Unused, a test name not being supported; under llama.cpp semantics a test name and its arguments.
    /// - `kwargs`: Unused.
    /// - `ctx`: Used only under llama.cpp semantics: passed to the test.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` switches to llama.cpp's behaviour and is passed to the test.
    /// - Returns: A new list, owned by the caller; empty for none or undefined, a deep copy of any other non-list.
    pub fn reject(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        if (llamaMode(env) and val == .list) return selectOrRejectLlama(allocator, val, args, ctx, env, true, false);

        return switch (val) {
            .list => |l| {
                const result_list = try createList(allocator, l.items.items.len);

                for (l.items.items) |item| {
                    if (!(item.isTruthy() catch false)) {
                        try appendOwnedCopy(allocator, result_list, item);
                    }
                }

                return Value{ .list = result_list };
            },
            // Nothing to filter: llama.cpp's none and undefined give an empty list.
            .null, .undefined => Value{ .list = try createList(allocator, 0) },
            else => try val.deepCopy(allocator),
        };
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

    /// Select truthy items.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to filter.
    /// - `args`: Unused, a test name not being supported; under llama.cpp semantics a test name and its arguments.
    /// - `kwargs`: Unused.
    /// - `ctx`: Used only under llama.cpp semantics: passed to the test.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` switches to llama.cpp's behaviour and is passed to the test.
    /// - Returns: A new list, owned by the caller; empty for none or undefined, a deep copy of any other non-list.
    pub fn select(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        if (llamaMode(env) and val == .list) return selectOrRejectLlama(allocator, val, args, ctx, env, false, false);

        return switch (val) {
            .list => |l| {
                const result_list = try createList(allocator, l.items.items.len);

                for (l.items.items) |item| {
                    if (item.isTruthy() catch false) {
                        try appendOwnedCopy(allocator, result_list, item);
                    }
                }

                return Value{ .list = result_list };
            },
            // Nothing to filter: llama.cpp's none and undefined give an empty list.
            .null, .undefined => Value{ .list = try createList(allocator, 0) },
            else => try val.deepCopy(allocator),
        };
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
    /// - `args`: Chunk size, clamped to 1..`max_filter_width` (default 1), then `fill_with` (default none).
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A new list of chunks, owned by the caller; a one-item list of any other type.
    pub fn slice(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        _ = ctx;
        _ = env;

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

    fn ownedSortKey(allocator: std.mem.Allocator, item: Value, attribute: ?[]const u8, case_sensitive: bool) ![]u8 {
        const key_value = sortAttributeValue(item, attribute);
        const key = @constCast(try key_value.toString(allocator));
        if (!case_sensitive) {
            for (key) |*byte| byte.* = std.ascii.toLower(byte.*);
        }
        return key;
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

        const Entry = struct {
            value: Value,
            key: []u8,
        };
        var entries = std.ArrayList(Entry).empty;
        defer entries.deinit(allocator);
        try entries.ensureTotalCapacity(allocator, val.list.items.items.len);
        errdefer {
            for (entries.items) |*entry| {
                entry.value.deinit(allocator);
                allocator.free(entry.key);
            }
        }

        for (val.list.items.items) |item| {
            var item_copy = try item.deepCopy(allocator);
            errdefer item_copy.deinit(allocator);
            const key = try ownedSortKey(allocator, item, attribute, case_sensitive);
            entries.appendAssumeCapacity(.{ .value = item_copy, .key = key });
        }

        const SortContext = struct {
            reverse: bool,

            fn lessThan(sort_context: @This(), left: Entry, right: Entry) bool {
                const order = std.mem.order(u8, left.key, right.key);
                return if (sort_context.reverse) order == .gt else order == .lt;
            }
        };
        std.sort.block(Entry, entries.items, SortContext{ .reverse = reverse_order }, SortContext.lessThan);

        const result = try allocator.create(value_mod.List);
        result.* = value_mod.List.init(allocator);
        errdefer result.deinit(allocator);
        try result.items.ensureTotalCapacity(allocator, entries.items.len);
        for (entries.items) |entry| result.items.appendAssumeCapacity(entry.value);
        for (entries.items) |entry| allocator.free(entry.key);
        return .{ .list = result };
    }

    /// Sort a list: Jinja2's, or llama.cpp's under `llama_cpp_semantics`.
    ///
    /// - `allocator`: Owns the returned value.
    /// - `val`: The filter's input.
    /// - `args`: The positional arguments after the input.
    /// - `kwargs`: The keyword arguments.
    /// - `ctx`: The template context, if any.
    /// - `env`: The environment, if any; decides which semantics apply.
    /// - Returns: The sorted copy, owned by `allocator`.
    pub fn sort(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        if (llamaMode(env)) return sortLlama(allocator, val, args, kwargs);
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

    /// Get unique items, keeping first occurrences in order.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `val`: List to deduplicate, compared by equality.
    /// - `args`: `case_sensitive`, read and ignored; under llama.cpp semantics `attribute` after it.
    /// - `kwargs`: Used only under llama.cpp semantics: `case_sensitive`, `attribute`.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` switches to llama.cpp's behaviour.
    /// - Returns: A new list, owned by the caller; a deep copy of a non-list.
    pub fn unique(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        if (llamaMode(env) and val == .list) return uniqueLlama(allocator, val, args, kwargs);
        _ = ctx;

        _ = if (args.len > 0) (try args[0].toBoolean()) else true; // case_sensitive - not used in current implementation

        return switch (val) {
            .list => |l| {
                const result_list = try createList(allocator, l.items.items.len);

                var seen = std.ArrayList(Value).empty;
                defer seen.deinit(allocator);
                try seen.ensureTotalCapacity(allocator, l.items.items.len);

                for (l.items.items) |item| {
                    var is_duplicate = false;
                    for (seen.items) |seen_item| {
                        if (try item.isEqual(seen_item)) {
                            is_duplicate = true;
                            break;
                        }
                    }
                    if (!is_duplicate) {
                        seen.appendAssumeCapacity(item);
                        result_list.items.appendAssumeCapacity(try item.deepCopy(allocator));
                    }
                }

                return Value{ .list = result_list };
            },
            else => try val.deepCopy(allocator),
        };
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

    /// Convert to float.
    ///
    /// - `val`: The filter's input.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: The float, or 0.0 when `val` converts to no number.
    pub fn float(_: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        if (val.toFloat()) |f| {
            return Value{ .float = f };
        }
        if (val.toInteger()) |i| {
            return Value{ .float = @as(f64, @floatFromInt(i)) };
        }
        return Value{ .float = 0.0 };
    }

    /// Convert to integer, truncating a float.
    ///
    /// - `val`: The filter's input.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: The integer, or 0 when `val` converts to no number.
    pub fn int(_: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;

        if (val.toInteger()) |i| {
            return Value{ .integer = i };
        }
        if (val.toFloat()) |f| {
            return Value{ .integer = value_mod.floatToInt(f) };
        }
        return Value{ .integer = 0 };
    }

    /// Round a number to a precision.
    ///
    /// - `val`: The filter's input.
    /// - `args`: `precision` in decimal places (default 0).
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: An integer at precision 0, else a float; an integer input comes back unchanged, a non-number as 0.0.
    pub fn round(_: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        _ = ctx;
        _ = env;

        const precision = if (args.len > 0) (args[0].toInteger() orelse 0) else 0;

        const float_val = val.toFloat() orelse {
            if (val.toInteger()) |i| {
                return Value{ .integer = i };
            }
            return Value{ .float = 0.0 };
        };

        const multiplier = std.math.pow(f64, 10.0, @as(f64, @floatFromInt(precision)));
        const rounded = @round(float_val * multiplier) / multiplier;

        if (precision == 0) {
            return Value{ .integer = value_mod.floatToInt(rounded) };
        } else {
            return Value{ .float = rounded };
        }
    }

    /// The numerically smallest or largest list item, borrowed.
    fn extreme(val: Value, find_minimum: bool) Value {
        if (val != .list or val.list.items.items.len == 0) return if (val == .list) .{ .null = {} } else val;
        var selected = val.list.items.items[0];
        for (val.list.items.items[1..]) |item| {
            const selected_number = selected.toFloat() orelse continue;
            const item_number = item.toFloat() orelse continue;
            if ((find_minimum and item_number < selected_number) or (!find_minimum and item_number > selected_number)) {
                selected = item;
            }
        }
        return selected;
    }

    /// Minimum value of a list, compared numerically.
    ///
    /// - `val`: List to search; items that convert to no number are skipped.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: The item borrowed from `val`, not copied; none for an empty list; a non-list `val` itself.
    pub fn min(_: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;
        return extreme(val, true);
    }

    /// Maximum value of a list, compared numerically.
    ///
    /// - `val`: List to search; items that convert to no number are skipped.
    /// - `args`: Unused.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: The item borrowed from `val`, not copied; none for an empty list; a non-list `val` itself.
    pub fn max(_: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = args;
        _ = kwargs;
        _ = ctx;
        _ = env;
        return extreme(val, false);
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
    /// - `args`: `case_sensitive` (default false), then `by`: `key` or `value` (default `key`).
    /// - `kwargs`: Used only under llama.cpp semantics: `case_sensitive`, `by`, `reverse`.
    /// - `ctx`: Unused.
    /// - `env`: The environment, if any; under `llama_cpp_semantics` switches to llama.cpp's ordering.
    /// - Returns: A list of two-item lists, owned by the caller; a deep copy of a non-dict; fails with `error.TypeError` when `by` is neither `key` nor `value`.
    pub fn dictsort(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = ctx;
        if (llamaMode(env) and val == .dict) return dictsortLlama(allocator, val.dict, args, kwargs);

        if (val != .dict) return try val.deepCopy(allocator);
        const case_sensitive = args.len > 0 and try args[0].toBoolean();
        const by = if (args.len > 1 and args[1] == .string) args[1].string else "key";
        if (!std.mem.eql(u8, by, "key") and !std.mem.eql(u8, by, "value")) {
            return exceptions.TemplateError.TypeError;
        }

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

        const SortContext = struct {
            fn lessThan(_: @This(), left: Entry, right: Entry) bool {
                return std.mem.order(u8, left.sort_key, right.sort_key) == .lt;
            }
        };
        std.sort.block(Entry, entries.items, SortContext{}, SortContext.lessThan);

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
    /// - `args`: Attribute name, stringified.
    /// - `kwargs`: Unused.
    /// - `ctx`: Unused.
    /// - `env`: Unused.
    /// - Returns: A list of groups, each a list of deep copies, owned by the caller; a deep copy of a non-list.
    pub fn groupby(allocator: std.mem.Allocator, val: Value, args: []Value, kwargs: *const std.StringHashMap(Value), ctx: ?*anyopaque, env: ?*anyopaque) !Value {
        _ = kwargs;
        _ = ctx;
        _ = env;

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
