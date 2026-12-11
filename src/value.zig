//! The template value model: `Value` and the heap types it points at.
//!
//! A `Value` is either fully owned or fully borrowed; `Value.deinit` frees a
//! string unconditionally, so the owner of a map of values must know which.

const std = @import("std");
const html_escape = @import("html_escape.zig");
const provenance = @import("provenance.zig");
const stats = @import("stats.zig");
const llama_repr = @import("llama_repr.zig");

/// Converts a float to an integer, truncating toward zero and saturating: a
/// NaN is 0, anything past the `i64` range its nearest end. This is
/// llama.cpp's `float_to_int` (common/jinja/value.h:240 @171527522), where a
/// plain cast would be undefined.
///
/// - `f`: The float.
/// - Returns: The integer.
pub fn floatToInt(f: f64) i64 {
    if (std.math.isNan(f)) return 0;
    if (f >= 9223372036854775808.0) return std.math.maxInt(i64);
    if (f <= -9223372036854775808.0) return std.math.minInt(i64);
    return @intFromFloat(f);
}

/// Callback invoked when an undefined value is accessed.
pub const UndefinedLogger = struct {
    /// Receives the undefined name and the operation that touched it.
    callback: *const fn (name: []const u8, operation: []const u8) void,
    /// Caller state; carried but never passed to `callback`.
    context: ?*anyopaque,

    /// Reports one access to `callback`.
    ///
    /// - `name`: Name of the undefined variable.
    /// - `operation`: What the template tried, e.g. `"toString"`.
    pub fn log(self: *const UndefinedLogger, name: []const u8, operation: []const u8) void {
        self.callback(name, operation);
    }
};

/// A name that resolved to nothing, carrying the policy for what using it does.
///
/// Defined here to avoid circular dependency.
pub const Undefined = struct {
    /// Name that failed to resolve; borrowed, never freed by `deinit`.
    name: []const u8,
    /// What using this value does: fail, print empty, print a hint, or chain.
    behavior: UndefinedBehavior,
    /// Optional access logger; borrowed.
    logger: ?*const UndefinedLogger = null,

    const Self = @This();
    /// Does nothing: the name is borrowed.
    ///
    /// - `allocator`: Ignored.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
        // Name is not owned by Undefined, so we don't free it
    }

    /// Raise error for strict mode
    fn failWithError(_: *const Self, _: []const u8) error{UndefinedError} {
        return error.UndefinedError;
    }

    /// Reports an access to the logger, if one is set.
    ///
    /// - `operation`: What the template tried, e.g. `"toBoolean"`.
    pub fn logAccess(self: *const Self, operation: []const u8) void {
        if (self.logger) |logger| {
            logger.log(self.name, operation);
        }
    }
};

/// Undefined behavior policy for handling undefined variables
pub const UndefinedBehavior = enum {
    strict, // Raise error immediately
    lenient, // Return empty string
    debug, // Return debug string
    chainable, // Allow chaining (undefined.attr)
};

/// Already-escaped HTML/XML content, which autoescaping leaves alone.
pub const Markup = struct {
    /// The escaped text; owned.
    content: []const u8,

    const Self = @This();

    /// Frees `content`; the `Markup` itself is the caller's to destroy.
    ///
    /// - `allocator`: Allocator `content` was drawn from.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
    }

    /// Wraps a copy of `content` as markup without escaping it.
    ///
    /// - `allocator`: Allocator the copy is drawn from.
    /// - `content`: Text already safe to emit; borrowed and copied.
    /// - Returns: The markup, owning its copy; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, content: []const u8) !Self {
        return Self{
            .content = try allocator.dupe(u8, content),
        };
    }
};

/// The outcome of an async filter, test or render, possibly still pending.
pub const AsyncResult = struct {
    /// The resolved value (null if not yet resolved)
    value: ?Value,
    /// Whether the async operation is complete
    completed: bool,
    /// Error message if operation failed
    error_message: ?[]const u8,
    /// Unique ID for tracking this async operation
    id: u64,

    const Self = @This();

    /// Creates a result for an operation that has not finished.
    ///
    /// - `id`: Tracking ID of the operation.
    /// - Returns: An incomplete result with no value or error.
    pub fn pending(id: u64) Self {
        return Self{
            .value = null,
            .completed = false,
            .error_message = null,
            .id = id,
        };
    }

    /// Creates a result for an operation that produced `val`.
    ///
    /// - `id`: Tracking ID of the operation.
    /// - `val`: The produced value; ownership passes to the result.
    /// - Returns: A completed result holding `val`.
    pub fn resolved(id: u64, val: Value) Self {
        return Self{
            .value = val,
            .completed = true,
            .error_message = null,
            .id = id,
        };
    }

    /// Creates a result for an operation that failed.
    ///
    /// - `id`: Tracking ID of the operation.
    /// - `err`: Error message; ownership passes to the result, which frees it in `deinit`.
    /// - Returns: A completed result holding no value.
    pub fn failed(id: u64, err: []const u8) Self {
        return Self{
            .value = null,
            .completed = true,
            .error_message = err,
            .id = id,
        };
    }

    /// Frees the value and error message; the `AsyncResult` itself is the caller's to destroy.
    ///
    /// - `allocator`: Allocator both were drawn from.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        if (self.value) |*v| {
            v.deinit(allocator);
        }
        if (self.error_message) |msg| {
            allocator.free(msg);
        }
    }
};

/// Signature of a native function a template can call.
///
/// It takes the allocator its result is drawn from, the positional arguments,
/// an optional context and an optional environment, and returns an owned value.
///
/// `ctx` is a `context.Context` pointer and `env` an `environment.Environment`
/// pointer, both erased to `anyopaque` to avoid a circular import.
pub const FunctionFn = *const fn (allocator: std.mem.Allocator, args: []Value, ctx: ?*anyopaque, env: ?*anyopaque) CallError!Value;

/// Errors a native callable may return.
pub const CallError = std.mem.Allocator.Error || error{
    RuntimeError,
    UndefinedError,
    InvalidArgument,
    TypeError,
    NotCallable,
};

/// Safety flags for callable objects (used in sandboxing).
pub const CallableSafetyFlags = struct {
    /// Callable has been marked as unsafe
    unsafe_callable: bool = false,
    /// Callable alters data (Django convention)
    alters_data: bool = false,
};

/// A callable value: a native function, or a handle naming a filter, test or macro.
///
/// `deinit` frees `name`, so a callable that will be deinitialized must own it.
pub const Callable = struct {
    /// Name of the callable (optional for anonymous functions)
    name: ?[]const u8,
    /// Whether this callable is async
    is_async: bool,
    /// Type of callable
    callable_type: CallableType,
    /// Function pointer for direct function calls (optional)
    func: ?FunctionFn,
    /// Whether this is a bound method (has self argument)
    is_method: bool = false,
    /// Safety flags for sandboxing
    flags: ?CallableSafetyFlags = null,

    /// What kind of thing the callable names.
    pub const CallableType = enum {
        filter,
        test_fn,
        macro,
        function,
        method,
    };

    const Self = @This();

    /// Creates a callable with no function pointer, which `call` refuses.
    ///
    /// - `name`: Name; ownership passes to the callable if it is later deinitialized.
    /// - `callable_type`: Kind; `.method` also sets `is_method`.
    /// - `is_async`: Whether the callable is async.
    /// - Returns: The callable.
    pub fn init(name: []const u8, callable_type: CallableType, is_async: bool) Self {
        return Self{
            .name = name,
            .is_async = is_async,
            .callable_type = callable_type,
            .func = null,
            .is_method = callable_type == .method,
            .flags = null,
        };
    }

    /// Creates a `.function` callable backed by `func`.
    ///
    /// - `name`: Name; ownership passes to the callable if it is later deinitialized.
    /// - `func`: Native function `call` invokes.
    /// - `is_async`: Whether the callable is async.
    /// - Returns: The callable.
    pub fn initWithFunc(name: []const u8, func: FunctionFn, is_async: bool) Self {
        return Self{
            .name = name,
            .is_async = is_async,
            .callable_type = .function,
            .func = func,
            .is_method = false,
            .flags = null,
        };
    }

    /// Creates a callable flagged unsafe, which the sandbox refuses to call.
    ///
    /// - `name`: Name; ownership passes to the callable if it is later deinitialized.
    /// - `callable_type`: Kind of callable.
    /// - Returns: A synchronous callable with no function pointer.
    pub fn initUnsafe(name: []const u8, callable_type: CallableType) Self {
        return Self{
            .name = name,
            .is_async = false,
            .callable_type = callable_type,
            .func = null,
            .is_method = false,
            .flags = CallableSafetyFlags{ .unsafe_callable = true },
        };
    }

    /// Flags this callable as unsafe, keeping any other flags.
    pub fn markUnsafe(self: *Self) void {
        if (self.flags) |*flags| {
            flags.unsafe_callable = true;
        } else {
            self.flags = CallableSafetyFlags{ .unsafe_callable = true };
        }
    }

    /// Flags this callable as altering data, keeping any other flags.
    pub fn markAltersData(self: *Self) void {
        if (self.flags) |*flags| {
            flags.alters_data = true;
        } else {
            self.flags = CallableSafetyFlags{ .alters_data = true };
        }
    }

    /// Invokes the function pointer.
    ///
    /// - `allocator`: Allocator the result is drawn from.
    /// - `args`: Positional arguments; borrowed.
    /// - `ctx`: `context.Context` pointer, or null.
    /// - `env`: `environment.Environment` pointer, or null.
    /// - Returns: The function's result, owned by the caller; fails with
    ///   `error.NotCallable` when there is no function pointer, or with the function's error.
    pub fn call(self: *const Self, allocator: std.mem.Allocator, args: []Value, ctx: ?*anyopaque, env: ?*anyopaque) CallError!Value {
        if (self.func) |func| {
            return try func(allocator, args, ctx, env);
        }
        return error.NotCallable;
    }

    /// Frees `name`; the `Callable` itself is the caller's to destroy.
    ///
    /// - `allocator`: Allocator `name` was drawn from.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        if (self.name) |name| {
            allocator.free(name);
        }
    }
};

/// Dispatch table that lets templates read fields of, and call methods on, arbitrary Zig types.
///
/// Every entry but `type_name` is optional; a missing entry makes the operation unsupported.
pub const CustomVTable = struct {
    /// Get a field value by name
    /// Returns null if field doesn't exist
    getField: ?*const fn (ptr: *anyopaque, field_name: []const u8, allocator: std.mem.Allocator) CallError!?Value,

    /// Get a method by name (returns a callable)
    /// Returns null if method doesn't exist
    getMethod: ?*const fn (ptr: *anyopaque, method_name: []const u8, allocator: std.mem.Allocator) CallError!?FunctionFn,

    /// Get an item by index (for subscript access like obj[key])
    /// Returns null if subscript access is not supported
    getItem: ?*const fn (ptr: *anyopaque, index: Value, allocator: std.mem.Allocator) CallError!?Value,

    /// Get the length of the object (for len() filter)
    /// Returns null if length is not applicable
    getLength: ?*const fn (ptr: *anyopaque) ?usize,

    /// Get an iterator over the object (for iteration in for loops)
    /// Returns null if iteration is not supported
    getIterator: ?*const fn (ptr: *anyopaque, allocator: std.mem.Allocator) CallError!?*List,

    /// Convert to string representation
    /// Returns null to use default string representation
    toString: ?*const fn (ptr: *anyopaque, allocator: std.mem.Allocator) CallError!?[]const u8,

    /// Convert to boolean (for truthiness tests)
    /// Returns null to use default (true for non-null objects)
    toBool: ?*const fn (ptr: *anyopaque) ?bool,

    /// Cleanup function called when the CustomObject is destroyed
    /// The ptr parameter is the same pointer passed to CustomObject.init
    deinit: ?*const fn (ptr: *anyopaque, allocator: std.mem.Allocator) void,

    /// Type name for debugging/error messages
    type_name: []const u8,
};

/// Custom object wrapper - represents an arbitrary Zig struct in templates
///
/// This allows passing custom Zig types to templates and accessing their
/// fields and methods. The vtable provides runtime dispatch for field/method access.
///
/// # Example Usage
///
/// ```zig
/// const User = struct {
///     name: []const u8,
///     age: u32,
///
///     pub fn greet(self: *const User, allocator: std.mem.Allocator) ![]const u8 {
///         return try allocator.print("Hello, {s}!", .{self.name});
///     }
/// };
///
/// // Create vtable for User type
/// const user_vtable = CustomVTable{
///     .getField = User.getFieldImpl,
///     .getMethod = User.getMethodImpl,
///     // ... other vtable entries
/// };
///
/// // Wrap a User instance
/// var user = User{ .name = "Alice", .age = 30 };
/// const custom = try CustomObject.init(allocator, &user, &user_vtable);
/// const value = Value{ .custom = custom };
/// ```
pub const CustomObject = struct {
    /// Pointer to the underlying object (type-erased)
    ptr: *anyopaque,

    /// VTable for runtime dispatch
    vtable: *const CustomVTable,

    /// Whether this CustomObject owns the underlying data
    /// If true, deinit will call vtable.deinit
    owns_data: bool,

    const Self = @This();

    /// Wraps `ptr` for use as a `.custom` value.
    ///
    /// - `allocator`: Allocator the wrapper is drawn from.
    /// - `ptr`: Object to expose; must outlive the wrapper.
    /// - `vtable`: Dispatch table for `ptr`; must outlive the wrapper.
    /// - `owns_data`: Whether `deinit` runs `vtable.deinit` on `ptr`.
    /// - Returns: A heap wrapper, released with `deinit`; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, ptr: *anyopaque, vtable: *const CustomVTable, owns_data: bool) !*Self {
        const custom = try allocator.create(Self);
        custom.* = Self{
            .ptr = ptr,
            .vtable = vtable,
            .owns_data = owns_data,
        };
        return custom;
    }

    /// Reads a field through the vtable.
    ///
    /// - `field_name`: Field to read.
    /// - `allocator`: Allocator passed to the vtable entry.
    /// - Returns: The field value as the vtable returns it; null when the field or
    ///   the entry is missing. Fails with the vtable entry's error.
    pub fn getField(self: *const Self, field_name: []const u8, allocator: std.mem.Allocator) CallError!?Value {
        if (self.vtable.getField) |getFieldFn| {
            return try getFieldFn(self.ptr, field_name, allocator);
        }
        return null;
    }

    /// Looks up a method through the vtable.
    ///
    /// - `method_name`: Method to find.
    /// - `allocator`: Allocator passed to the vtable entry.
    /// - Returns: The method's function pointer; null when the method or the entry
    ///   is missing. Fails with the vtable entry's error.
    pub fn getMethod(self: *const Self, method_name: []const u8, allocator: std.mem.Allocator) CallError!?FunctionFn {
        if (self.vtable.getMethod) |getMethodFn| {
            return try getMethodFn(self.ptr, method_name, allocator);
        }
        return null;
    }

    /// Subscripts the object through the vtable.
    ///
    /// - `index`: Subscript key; borrowed.
    /// - `allocator`: Allocator passed to the vtable entry.
    /// - Returns: The item as the vtable returns it; null when absent or subscripting
    ///   is unsupported. Fails with the vtable entry's error.
    pub fn getItem(self: *const Self, index: Value, allocator: std.mem.Allocator) CallError!?Value {
        if (self.vtable.getItem) |getItemFn| {
            return try getItemFn(self.ptr, index, allocator);
        }
        return null;
    }

    /// Measures the object through the vtable.
    ///
    /// - Returns: Its length, or null when length does not apply.
    pub fn getLength(self: *const Self) ?usize {
        if (self.vtable.getLength) |getLengthFn| {
            return getLengthFn(self.ptr);
        }
        return null;
    }

    /// Lists the object's items through the vtable, for iteration.
    ///
    /// - `allocator`: Allocator passed to the vtable entry.
    /// - Returns: The items as the vtable returns them; null when iteration is
    ///   unsupported. Fails with the vtable entry's error.
    pub fn getIterator(self: *const Self, allocator: std.mem.Allocator) CallError!?*List {
        if (self.vtable.getIterator) |getIteratorFn| {
            return try getIteratorFn(self.ptr, allocator);
        }
        return null;
    }

    /// Writes the object as a string through the vtable.
    ///
    /// - `allocator`: Allocator passed to the vtable entry.
    /// - Returns: The string as the vtable returns it; null to use the default
    ///   representation. Fails with the vtable entry's error.
    pub fn toString(self: *const Self, allocator: std.mem.Allocator) CallError!?[]const u8 {
        if (self.vtable.toString) |toStringFn| {
            return try toStringFn(self.ptr, allocator);
        }
        return null;
    }

    /// Tests the object for truth through the vtable.
    ///
    /// - Returns: The vtable's answer; true when it gives none.
    pub fn toBool(self: *const Self) bool {
        if (self.vtable.toBool) |toBoolFn| {
            if (toBoolFn(self.ptr)) |b| {
                return b;
            }
        }
        // Default: custom objects are truthy
        return true;
    }

    /// Names the wrapped type, for messages.
    ///
    /// - Returns: `vtable.type_name`, borrowed.
    pub fn typeName(self: *const Self) []const u8 {
        return self.vtable.type_name;
    }

    /// Runs `vtable.deinit` when the wrapper owns the data, then destroys the wrapper.
    ///
    /// - `allocator`: Allocator the wrapper was drawn from; also passed to `vtable.deinit`.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        if (self.owns_data) {
            if (self.vtable.deinit) |deinitFn| {
                deinitFn(self.ptr, allocator);
            }
        }
        allocator.destroy(self);
    }
};

/// How `Value.toString` writes none, booleans, floats, and the values inside a
/// list or mapping.
pub const StringStyle = enum {
    /// Python's `str()`, as Jinja2 writes values: `None`, `True`, `3.0`,
    /// `[1, 'a', None]`, `{'k': True}`.
    python,
    /// The form `llama_cpp_semantics` writes, as llama.cpp's engine does for
    /// none and booleans: none empty, booleans lower-case, a float in its
    /// shortest digits (`3`), the items of a list or mapping unquoted.
    llamaCpp,

    /// The style an environment's renders write in.
    ///
    /// - `llama_cpp_semantics`: The environment's flag.
    /// - Returns: `.llamaCpp` when it is set, else `.python`.
    pub fn of(llama_cpp_semantics: bool) StringStyle {
        return if (llama_cpp_semantics) .llamaCpp else .python;
    }
};

/// What writing a value as text can fail with: a strict undefined, a cycle or
/// nesting too deep (`error.Overflow`), or allocation.
const ToStringError = llama_repr.LlamaRepr.Error || error{Overflow};

/// The style `Value.toString` writes in on this thread: Python's, unless a
/// render or parse under `llama_cpp_semantics` has set it for its duration
/// (`CompiledTemplate.render`, `Environment.parse`), which restores it after.
pub threadlocal var string_style: StringStyle = .python;

/// Value type for template variables and expressions
///
/// This union type can represent all Jinja value types including strings, numbers,
/// booleans, lists, dictionaries, markup (escaped HTML), null, undefined values,
/// async results, and callables.
///
/// Values are used throughout the template engine for:
/// - Template variables
/// - Expression evaluation results
/// - Filter inputs and outputs
/// - Test inputs
/// - Function arguments and return values
/// - Async operation results
///
/// **Memory Management:** Values that contain allocated memory (strings, lists, dicts, markup)
/// must be deinitialized using `deinit()` when done. The caller is responsible for freeing
/// the memory.
///
/// # Example
///
/// ```zig
/// // Create a string value
/// const name = try allocator.dupe(u8, "World");
/// const name_val = jinja.Value{ .string = name };
/// defer name_val.deinit(allocator);
///
/// // Create a list value
/// const list = try jinja.value.List.init(allocator);
/// try list.append(jinja.Value{ .integer = 1 });
/// const list_val = jinja.Value{ .list = list };
/// defer list_val.deinit(allocator);
/// ```
pub const Value = union(enum) {
    /// Text; owned unless the whole value is borrowed (see the module doc).
    string: []const u8,
    /// Already-escaped text.
    markup: *Markup,
    integer: i64,
    float: f64,
    boolean: bool,
    list: *List,
    dict: *Dict,
    /// A name that resolved to nothing, with its undefined policy.
    undefined: Undefined,
    null: void,
    /// Async result wrapper for async operations
    async_result: *AsyncResult,
    /// Callable value (function, filter, macro)
    callable: *Callable,
    /// Custom object wrapper for arbitrary Zig types
    custom: *CustomObject,

    const Self = @This();
    const max_traversal_depth: usize = 64;
    const EqualityError = error{ Overflow, UndefinedError };

    const TraversalState = struct {
        pointers: [max_traversal_depth]usize = undefined,
        len: usize = 0,

        fn enter(self: *TraversalState, pointer: usize) !void {
            if (self.len >= max_traversal_depth) return error.Overflow;
            for (self.pointers[0..self.len]) |active| {
                if (active == pointer) return error.Overflow;
            }
            self.pointers[self.len] = pointer;
            self.len += 1;
        }

        fn leave(self: *TraversalState) void {
            self.len -= 1;
        }
    };

    const EqualityState = struct {
        pairs: [max_traversal_depth]struct { left: usize, right: usize } = undefined,
        len: usize = 0,

        fn enter(self: *EqualityState, left: usize, right: usize) !bool {
            for (self.pairs[0..self.len]) |pair| {
                if (pair.left == left and pair.right == right) return false;
            }
            if (self.len >= max_traversal_depth) return error.Overflow;
            self.pairs[self.len] = .{ .left = left, .right = right };
            self.len += 1;
            return true;
        }

        fn leave(self: *EqualityState) void {
            self.len -= 1;
        }
    };

    /// Frees everything the value owns.
    ///
    /// A string is freed unconditionally, unless the active provenance record
    /// owns it. A list, dict, markup, async result or callable is freed along with
    /// the heap node it points at, and a custom object's wrapper (with its data when
    /// it owns it); a `shared` dict is left to its render's arena.
    /// An undefined's name is never freed. Takes a const pointer since deinit only
    /// reads the value to determine what to free. Hot path - inlined for performance.
    ///
    /// - `allocator`: Allocator the value's memory was drawn from.
    pub inline fn deinit(self: *const Self, allocator: std.mem.Allocator) void {
        switch (self.*) {
            // A marked string belongs to the provenance record; see provenance.zig.
            .string => |s| if (!provenance.Provenance.activeOwns(s)) allocator.free(s),
            .markup => |m| {
                var markup_mut = m;
                markup_mut.deinit(allocator);
                allocator.destroy(m);
            },
            .list => |l| l.deinit(allocator),
            // A shared mapping (a llama.cpp-mode namespace) is every reader's;
            // its render's arena frees it.
            .dict => |d| if (!d.shared) d.deinit(allocator),
            .undefined => {}, // Undefined doesn't own its name, so no cleanup needed
            .async_result => |ar| {
                var ar_mut = ar;
                ar_mut.deinit(allocator);
                allocator.destroy(ar);
            },
            .callable => |c| {
                var c_mut = c;
                c_mut.deinit(allocator);
                allocator.destroy(c);
            },
            .custom => |custom| {
                var custom_mut = custom;
                custom_mut.deinit(allocator);
            },
            else => {},
        }
    }

    /// Writes the value as display text.
    ///
    /// Booleans write as `true`/`false`, null as empty, a list as `[a, b]` and a
    /// dict as `{"k": v}` in insertion order. An undefined follows its behaviour:
    /// empty for lenient and chainable, a `{ undefined variable 'x' }` hint for debug.
    ///
    /// - `allocator`: Allocator the text is drawn from.
    /// - Returns: The text, owned by the caller; fails with `error.UndefinedError`
    ///   for a strict undefined, `error.Overflow` for a cycle or nesting 64 deep,
    ///   or on allocation.
    pub inline fn toString(self: Self, allocator: std.mem.Allocator) ![]const u8 {
        return switch (self) {
            .list, .dict, .async_result => {
                var state = TraversalState{};
                return self.toStringWithState(allocator, &state);
            },
            else => self.scalarToString(allocator),
        };
    }

    inline fn scalarToString(self: Self, allocator: std.mem.Allocator) ![]const u8 {
        return switch (self) {
            .string => |string| allocator.dupe(u8, string),
            .markup => |markup| allocator.dupe(u8, markup.content),
            .integer => |integer| allocator.print("{d}", .{integer}),
            .float => |float| if (string_style == .python) llama_repr.LlamaRepr.floatRepr(allocator, float) else allocator.print("{d}", .{float}),
            .boolean => |boolean| allocator.dupe(u8, if (string_style == .python) (if (boolean) "True" else "False") else (if (boolean) "true" else "false")),
            .undefined => |undefined_value| {
                undefined_value.logAccess("toString");
                return switch (undefined_value.behavior) {
                    .strict => error.UndefinedError,
                    .lenient, .chainable => allocator.dupe(u8, ""),
                    .debug => allocator.print("{{ undefined variable '{s}' }}", .{undefined_value.name}),
                };
            },
            .null => allocator.dupe(u8, if (string_style == .python) "None" else ""),
            .callable => |callable| allocator.print("<{s} {s}>", .{
                switch (callable.callable_type) {
                    .filter => "filter",
                    .test_fn => "test",
                    .macro => "macro",
                    .function => "function",
                    .method => "method",
                },
                callable.name orelse "<anonymous>",
            }),
            .custom => |custom| {
                if (custom.toString(allocator)) |maybe_string| {
                    if (maybe_string) |string| return string;
                } else |_| {}
                return allocator.print("<{s} object>", .{custom.typeName()});
            },
            .list, .dict, .async_result => unreachable,
        };
    }

    fn toStringWithState(self: Self, allocator: std.mem.Allocator, state: *TraversalState) ![]const u8 {
        return switch (self) {
            .string, .markup, .integer, .float, .boolean, .undefined, .null, .callable, .custom => self.scalarToString(allocator),
            .list => |l| {
                try state.enter(@intFromPtr(l));
                defer state.leave();
                // Convert list to string representation
                var result = std.ArrayList(u8).empty;
                defer result.deinit(allocator);
                try result.append(allocator, '[');
                for (l.items.items, 0..) |item, i| {
                    if (i > 0) try result.appendSlice(allocator, ", ");
                    try item.appendItem(&result, allocator, state);
                }
                try result.append(allocator, ']');
                return try result.toOwnedSlice(allocator);
            },
            .dict => |d| {
                try state.enter(@intFromPtr(d));
                defer state.leave();
                // Convert dict to string representation
                var result = std.ArrayList(u8).empty;
                defer result.deinit(allocator);
                try result.append(allocator, '{');
                var iter = d.map.iterator();
                var first = true;
                while (iter.next()) |entry| {
                    if (!first) try result.appendSlice(allocator, ", ");
                    first = false;
                    try appendKey(&result, allocator, d, entry.key_ptr.*);
                    try result.appendSlice(allocator, ": ");
                    try entry.value_ptr.*.appendItem(&result, allocator, state);
                }
                try result.append(allocator, '}');
                return try result.toOwnedSlice(allocator);
            },
            .async_result => |ar| {
                if (ar.completed) {
                    if (ar.value) |v| {
                        try state.enter(@intFromPtr(ar));
                        defer state.leave();
                        return try v.toStringWithState(allocator, state);
                    } else if (ar.error_message) |msg| {
                        return try allocator.print("<async error: {s}>", .{msg});
                    }
                }
                return try allocator.print("<async pending:{d}>", .{ar.id});
            },
        };
    }

    /// Appends a list item or mapping value as the string style writes it
    /// there: Python's `repr()` -- a string quoted, markup as `Markup('...')`
    /// -- or, under `.llamaCpp`, as `toString` writes it.
    ///
    /// - `result`: The text being built.
    /// - `allocator`: Allocator `result` grows from.
    /// - `state`: The containers being written, for cycle detection.
    /// - Returns: Nothing; fails on allocation, an undefined under strict, or
    ///   a cycle (`error.Overflow`).
    fn appendItem(self: Self, result: *std.ArrayList(u8), allocator: std.mem.Allocator, state: *TraversalState) ToStringError!void {
        if (string_style == .python) switch (self) {
            .string => |text| return appendPythonQuoted(result, allocator, text),
            .markup => |markup| {
                try result.appendSlice(allocator, "Markup(");
                try appendPythonQuoted(result, allocator, markup.content);
                return result.append(allocator, ')');
            },
            .undefined => return result.appendSlice(allocator, "Undefined"),
            else => {},
        };
        const text = try self.toStringWithState(allocator, state);
        defer allocator.free(text);
        try result.appendSlice(allocator, text);
    }

    /// Appends a mapping key as the string style writes it: Python's
    /// `repr()`, a key written as an integer or float bare and any other
    /// quoted, or under `.llamaCpp` in double quotes.
    ///
    /// - `result`: The text being built.
    /// - `allocator`: Allocator `result` grows from.
    /// - `dict`: The mapping, which remembers how its keys were written.
    /// - `key`: The key.
    /// - Returns: Nothing; fails only on allocation.
    fn appendKey(result: *std.ArrayList(u8), allocator: std.mem.Allocator, dict: *const Dict, key: []const u8) !void {
        if (string_style != .python) {
            try result.append(allocator, '"');
            try result.appendSlice(allocator, key);
            return result.append(allocator, '"');
        }
        if (dict.intKey(key) != null or dict.floatKey(key) != null) return result.appendSlice(allocator, key);
        try appendPythonQuoted(result, allocator, key);
    }

    /// Appends `text` quoted as Python's `repr()` quotes a string: in single
    /// quotes, or double when it holds a single quote and no double one, with
    /// backslashes, that quote and control characters escaped.
    ///
    /// - `result`: The text being built.
    /// - `allocator`: Allocator `result` grows from.
    /// - `text`: The string.
    /// - Returns: Nothing; fails only on allocation.
    fn appendPythonQuoted(result: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) !void {
        const quote: u8 = if (std.mem.findScalar(u8, text, '\'') != null and std.mem.findScalar(u8, text, '"') == null) '"' else '\'';
        try result.append(allocator, quote);
        for (text) |c| switch (c) {
            '\\' => try result.appendSlice(allocator, "\\\\"),
            '\n' => try result.appendSlice(allocator, "\\n"),
            '\r' => try result.appendSlice(allocator, "\\r"),
            '\t' => try result.appendSlice(allocator, "\\t"),
            0...8, 11, 12, 14...31, 127 => try result.print(allocator, "\\x{x:0>2}", .{c}),
            else => {
                if (c == quote) try result.append(allocator, '\\');
                try result.append(allocator, c);
            },
        };
        try result.append(allocator, quote);
    }

    /// Converts the value to an integer, if possible.
    ///
    /// Floats truncate and saturate (`floatToInt`: a NaN is 0), decimal
    /// strings parse, booleans are 0 or 1. Hot path - inlined for performance.
    ///
    /// - Returns: The integer, or null for any other value or an unparsable string.
    pub inline fn toInteger(self: Self) ?i64 {
        return switch (self) {
            .integer => |i| i,
            .float => |f| floatToInt(f),
            .string => |s| std.fmt.parseInt(i64, s, 10) catch null,
            .boolean => |b| if (b) 1 else 0,
            else => null,
        };
    }

    /// Converts the value to a float, if possible.
    ///
    /// Hot path - inlined for performance.
    ///
    /// - Returns: The float, or null for a non-numeric, non-boolean value or an
    ///   unparsable string.
    pub inline fn toFloat(self: Self) ?f64 {
        return switch (self) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            .string => |s| std.fmt.parseFloat(f64, s) catch null,
            .boolean => |b| if (b) 1.0 else 0.0,
            else => null,
        };
    }

    /// Tests the value for truth as Jinja does.
    ///
    /// Empty strings and containers, zero, null and non-strict undefined are false;
    /// callables are true; a pending or failed async result is false.
    ///
    /// - Returns: The truth value; fails with `error.UndefinedError` for a strict undefined.
    pub fn toBoolean(self: Self) !bool {
        return switch (self) {
            .boolean => |b| b,
            .integer => |i| i != 0,
            .float => |f| f != 0.0,
            .string => |s| s.len > 0,
            .markup => |m| m.content.len > 0,
            .list => |l| l.items.items.len > 0,
            .dict => |d| d.map.count() > 0,
            .null => false,
            .undefined => |u| {
                // Log access if logger is set
                u.logAccess("toBoolean");

                // Strict mode raises error
                if (u.behavior == .strict) {
                    return error.UndefinedError;
                }
                // Other modes return false
                return false;
            },
            .async_result => |ar| {
                // Completed async results with values are truthy
                if (ar.completed and ar.value != null) {
                    return try ar.value.?.toBoolean();
                }
                // Pending or error async results are falsy
                return false;
            },
            .callable => true, // Callables are always truthy
            .custom => |custom| custom.toBool(), // Use custom toBool or default to true
        };
    }

    /// Reports whether the value is already escaped markup.
    ///
    /// Hot path - inlined for performance.
    ///
    /// - Returns: True only for `.markup`.
    pub inline fn isEscaped(self: Self) bool {
        return switch (self) {
            .markup => true,
            else => false,
        };
    }

    /// Escapes the value's display text for HTML/XML, `/` included.
    ///
    /// Optimized to count special characters first to pre-allocate result buffer.
    ///
    /// - `allocator`: Allocator the escaped markup is drawn from.
    /// - Returns: Markup that is the value itself when already escaped (aliasing
    ///   `self`, not a copy) and new owned markup otherwise; fails as `toString` does.
    pub fn escape(self: Self, allocator: std.mem.Allocator) !Self {
        // If already escaped, return as-is
        if (self.isEscaped()) {
            return self;
        }

        // Convert to string first
        const str = try self.toString(allocator);
        defer allocator.free(str);

        // If no special characters, return as markup without escaping
        if (!html_escape.needsEscaping(str, true)) {
            const content_copy = try allocator.dupe(u8, str);
            errdefer allocator.free(content_copy);
            const markup = try allocator.create(Markup);
            markup.* = Markup{ .content = content_copy };
            return Self{ .markup = markup };
        }

        const escaped_content = try html_escape.escapeOwned(allocator, str, true);
        errdefer allocator.free(escaped_content);
        const markup = try allocator.create(Markup);
        markup.* = Markup{ .content = escaped_content };

        return Self{ .markup = markup };
    }

    /// Tests the value for truth (non-empty, non-zero, non-null); same as `toBoolean`.
    ///
    /// - Returns: The truth value; fails with `error.UndefinedError` for a strict undefined.
    pub fn isTruthy(self: Self) !bool {
        return self.toBoolean();
    }

    /// Measures a string in bytes, a list or dict in entries, or a custom object
    /// through its vtable.
    ///
    /// Optimized hot path - inlined for performance.
    ///
    /// - Returns: The length; 0 for every other value, including markup.
    pub inline fn length(self: Self) usize {
        return switch (self) {
            .string => |s| s.len,
            .list => |l| l.items.items.len,
            .dict => |d| d.map.count(),
            .custom => |custom| custom.getLength() orelse 0,
            else => 0,
        };
    }

    /// Compares two values for equality.
    ///
    /// Values of different tags compare only as numbers: integers, floats,
    /// booleans and numeric strings by value, anything else unequal (markup
    /// included, even to a string of the same text). Lists and dicts compare
    /// structurally, dicts regardless of order, a cycle counting as equal;
    /// custom objects compare by identity.
    ///
    /// - `other`: Value to compare against.
    /// - Returns: Whether they are equal; fails with `error.UndefinedError` when
    ///   both are undefined and `self` is strict, `error.Overflow` when nesting exceeds 64.
    pub fn isEqual(self: Self, other: Self) !bool {
        var state = EqualityState{};
        return self.isEqualWithState(other, &state);
    }

    fn equalLists(left: *List, right: *List, state: *EqualityState) EqualityError!bool {
        if (left.items.items.len != right.items.items.len) return false;
        if (!(try state.enter(@intFromPtr(left), @intFromPtr(right)))) return true;
        defer state.leave();
        for (left.items.items, right.items.items) |left_item, right_item| {
            if (!(try left_item.isEqualWithState(right_item, state))) return false;
        }
        return true;
    }

    fn equalDicts(left: *Dict, right: *Dict, state: *EqualityState) EqualityError!bool {
        if (left.map.count() != right.map.count()) return false;
        if (!(try state.enter(@intFromPtr(left), @intFromPtr(right)))) return true;
        defer state.leave();
        var iterator = left.map.iterator();
        while (iterator.next()) |entry| {
            const right_value = right.map.get(entry.key_ptr.*) orelse return false;
            if (!(try entry.value_ptr.*.isEqualWithState(right_value, state))) return false;
        }
        return true;
    }

    fn equalAsync(left: *AsyncResult, right: *AsyncResult, state: *EqualityState) EqualityError!bool {
        if (left.id != right.id or left.completed != right.completed) return false;
        if (left.value == null or right.value == null) return left.value == null and right.value == null;
        if (!(try state.enter(@intFromPtr(left), @intFromPtr(right)))) return true;
        defer state.leave();
        return left.value.?.isEqualWithState(right.value.?, state);
    }

    fn equalUndefined(left: Undefined, right: Undefined) EqualityError!bool {
        left.logAccess("isEqual");
        if (left.behavior == .strict) return error.UndefinedError;
        return std.mem.eql(u8, left.name, right.name) and left.behavior == right.behavior;
    }

    fn equalCallable(left: *Callable, right: *Callable) bool {
        const names_equal = if (left.name != null and right.name != null)
            std.mem.eql(u8, left.name.?, right.name.?)
        else
            left.name == null and right.name == null;
        return names_equal and left.is_async == right.is_async and left.callable_type == right.callable_type;
    }

    fn equalSameScalar(self: Self, other: Self) EqualityError!bool {
        return switch (self) {
            .string => |value| std.mem.eql(u8, value, other.string),
            .markup => |value| std.mem.eql(u8, value.content, other.markup.content),
            .integer => |value| value == other.integer,
            .float => |value| value == other.float,
            .boolean => |value| value == other.boolean,
            .null => true,
            .undefined => |value| equalUndefined(value, other.undefined),
            .callable => |value| equalCallable(value, other.callable),
            .custom => |value| value.ptr == other.custom.ptr and value.vtable == other.custom.vtable,
            .list, .dict, .async_result => unreachable,
        };
    }

    fn equalMixedNumeric(self: Self, other: Self) EqualityError!bool {
        if (self == .integer and other == .float) return @as(f64, @floatFromInt(self.integer)) == other.float;
        if (self == .float and other == .integer) return self.float == @as(f64, @floatFromInt(other.integer));

        if (self == .float or other == .float) {
            const left = self.toFloat() orelse return false;
            const right = other.toFloat() orelse return false;
            if (left == right) return true;
            if (!std.math.isFinite(left) or !std.math.isFinite(right)) return false;
            return @abs(left - right) < 1e-10;
        }

        const left = self.toInteger() orelse return false;
        const right = other.toInteger() orelse return false;
        return left == right;
    }

    fn isEqualWithState(self: Self, other: Self, state: *EqualityState) EqualityError!bool {
        if (@backingInt(self) != @backingInt(other)) return self.equalMixedNumeric(other);
        return switch (self) {
            .list => |value| equalLists(value, other.list, state),
            .dict => |value| equalDicts(value, other.dict, state),
            .async_result => |value| equalAsync(value, other.async_result, state),
            else => self.equalSameScalar(other),
        };
    }

    /// Hashes the value, stable across runs and bounded in depth.
    ///
    /// Shared by AST and bytecode loop.changed paths. Undefined, async, callable
    /// and custom values each hash to one constant.
    ///
    /// - Returns: The hash.
    pub fn hash(self: Self) u64 {
        return self.hashAtDepth(0);
    }

    fn hashAtDepth(self: Self, depth: usize) u64 {
        if (depth >= max_traversal_depth) return 0x9E37_79B9_7F4A_7C15;
        return switch (self) {
            .integer => |integer| @bitCast(integer),
            .float => |float| @bitCast(float),
            .boolean => |boolean| @intFromBool(boolean),
            .null => 0,
            .string => |string| std.hash.Wyhash.hash(0, string),
            .markup => |markup| std.hash.Wyhash.hash(0, markup.content),
            .list => |list| blk: {
                var result: u64 = 0;
                for (list.items.items) |item| result = result *% 31 +% item.hashAtDepth(depth + 1);
                break :blk result;
            },
            .dict => |dict| blk: {
                var result: u64 = 0;
                var iter = dict.map.iterator();
                while (iter.next()) |entry| {
                    result = result *% 31 +% std.hash.Wyhash.hash(0, entry.key_ptr.*);
                    result = result *% 31 +% entry.value_ptr.*.hashAtDepth(depth + 1);
                }
                break :blk result;
            },
            .undefined => 0xDEAD_BEEF,
            .async_result => 0xCAFE_BABE,
            .callable => 0xFEED_FACE,
            .custom => 0x00C0_FFEE,
        };
    }

    /// Copies the value and everything it owns.
    ///
    /// Recursively copies nested structures (lists, dicts). Three things are
    /// shared rather than copied: a string the active provenance record owns, a
    /// `shared` dict, and a custom object's data (the copy wraps it without owning
    /// it). Under an active stats record the copy answers for the original.
    ///
    /// - `allocator`: Allocator the copy is drawn from.
    /// - Returns: An owned copy, released with `deinit`; fails only on allocation.
    pub fn deepCopy(self: Self, allocator: std.mem.Allocator) std.mem.Allocator.Error!Self {
        const copy = try self.deepCopyOnce(allocator);
        errdefer copy.deinit(allocator);
        // A read of the same value, as far as usage statistics go; see stats.zig.
        try stats.Stats.activeAlias(copy, self);
        return copy;
    }

    fn deepCopyOnce(self: Self, allocator: std.mem.Allocator) std.mem.Allocator.Error!Self {
        return switch (self) {
            // Shared, not copied, so the mark travels with it; see provenance.zig.
            .string => |s| if (provenance.Provenance.activeOwns(s)) Self{ .string = s } else Self{ .string = try allocator.dupe(u8, s) },
            .markup => |m| {
                const markup_copy = try allocator.create(Markup);
                markup_copy.* = try Markup.init(allocator, m.content);
                return Self{ .markup = markup_copy };
            },
            .integer => |i| Self{ .integer = i },
            .float => |f| Self{ .float = f },
            .boolean => |b| Self{ .boolean = b },
            .null => Self{ .null = {} },
            .undefined => |u| {
                const name_copy = try allocator.dupe(u8, u.name);
                return Self{ .undefined = Undefined{
                    .name = name_copy,
                    .behavior = u.behavior,
                    .logger = u.logger,
                } };
            },
            .list => |l| {
                // Deep copy list - create new list and copy all items
                const new_list = try allocator.create(List);
                new_list.* = List.init(allocator);
                // `List.deinit` frees the items copied so far and the node
                errdefer new_list.deinit(allocator);
                try new_list.items.ensureTotalCapacity(allocator, l.items.items.len);

                for (l.items.items) |item| {
                    new_list.items.appendAssumeCapacity(try item.deepCopy(allocator));
                }

                return Self{ .list = new_list };
            },
            // Read again, a shared mapping is the same mapping.
            .dict => |d| if (d.shared) return Self{ .dict = d } else {
                // Deep copy dict - create new dict and copy all key-value pairs
                const new_dict = try allocator.create(Dict);
                new_dict.* = Dict.init(allocator);
                // `Dict.deinit` frees the entries copied so far and the node
                errdefer new_dict.deinit(allocator);

                var iter = d.map.iterator();
                while (iter.next()) |entry| {
                    // Note: Dict.set duplicates keys internally, so pass original key directly
                    var val_copy = try entry.value_ptr.*.deepCopy(allocator);
                    errdefer val_copy.deinit(allocator);

                    try new_dict.set(entry.key_ptr.*, val_copy);
                }
                for (d.float_keys.keys(), d.float_keys.values()) |k, f| try new_dict.setFloatKey(k, f);
                for (d.int_keys.keys(), d.int_keys.values()) |k, i| try new_dict.setIntKey(k, i);

                return Self{ .dict = new_dict };
            },
            .async_result => |ar| {
                const new_ar = try allocator.create(AsyncResult);
                errdefer allocator.destroy(new_ar);

                new_ar.* = AsyncResult{
                    .value = if (ar.value) |v| try v.deepCopy(allocator) else null,
                    .completed = ar.completed,
                    .error_message = if (ar.error_message) |msg| try allocator.dupe(u8, msg) else null,
                    .id = ar.id,
                };

                return Self{ .async_result = new_ar };
            },
            .callable => |c| {
                const new_c = try allocator.create(Callable);
                errdefer allocator.destroy(new_c);

                new_c.* = Callable{
                    .name = if (c.name) |name| try allocator.dupe(u8, name) else null,
                    .is_async = c.is_async,
                    .callable_type = c.callable_type,
                    .func = c.func, // Function pointers can be copied directly
                    .is_method = c.is_method,
                    .flags = c.flags, // Safety flags are just copied
                };

                return Self{ .callable = new_c };
            },
            .custom => |c| {
                // For custom objects, create a new wrapper that references the same data
                // but doesn't own it (shallow copy - the original still owns the data)
                const new_custom = try allocator.create(CustomObject);
                errdefer allocator.destroy(new_custom);

                new_custom.* = CustomObject{
                    .ptr = c.ptr,
                    .vtable = c.vtable,
                    .owns_data = false, // Copy doesn't own the data
                };

                return Self{ .custom = new_custom };
            },
        };
    }

    /// Reports whether the value is async.
    ///
    /// - Returns: True for an async result or an async callable.
    pub fn isAsync(self: Self) bool {
        return switch (self) {
            .async_result => true,
            .callable => |c| c.is_async,
            else => false,
        };
    }

    /// Reports whether the value is a callable.
    ///
    /// - Returns: True only for `.callable`.
    pub fn isCallable(self: Self) bool {
        return switch (self) {
            .callable => true,
            else => false,
        };
    }

    /// Reads a completed async result's value.
    ///
    /// - Returns: The value, borrowed; null when pending, failed, or not async.
    pub fn getAsyncValue(self: Self) ?Value {
        return switch (self) {
            .async_result => |ar| if (ar.completed) ar.value else null,
            else => null,
        };
    }

    /// Reports whether the value is ready to use.
    ///
    /// - Returns: An async result's completion state; true for every non-async value.
    pub fn isAsyncComplete(self: Self) bool {
        return switch (self) {
            .async_result => |ar| ar.completed,
            else => true, // Non-async values are always "complete"
        };
    }

    /// Reports whether the value wraps a custom object.
    ///
    /// - Returns: True only for `.custom`.
    pub fn isCustom(self: Self) bool {
        return switch (self) {
            .custom => true,
            else => false,
        };
    }

    /// Extracts the custom object wrapper.
    ///
    /// - Returns: The wrapper, borrowed; null for any other value.
    pub fn getCustom(self: Self) ?*CustomObject {
        return switch (self) {
            .custom => |c| c,
            else => null,
        };
    }
};

/// Jinja list: an ordered sequence of owned values.
///
/// `deinit` destroys the list itself, so a `List` that will be deinitialized must
/// have been made with `allocator.create`.
pub const List = struct {
    /// The elements, owned by the list.
    items: std.ArrayList(Value),
    /// Allocator `append` grows `items` with.
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Creates an empty list.
    ///
    /// - `allocator`: Allocator the elements array grows with.
    /// - Returns: The empty list, by value; store it in a heap node before `deinit`.
    pub fn init(allocator: std.mem.Allocator) Self {
        // Use same pattern as bytecode.zig - initialize separately
        var list = Self{
            .items = undefined,
            .allocator = allocator,
        };
        // Zig 0.15: Initialize as empty, allocator passed to methods
        list.items = std.ArrayList(Value).empty;
        return list;
    }

    /// Frees every element, the elements array, and the list node itself.
    ///
    /// - `allocator`: Allocator the elements and the node were drawn from; must be
    ///   the list's own allocator.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        for (self.items.items) |*item| {
            item.deinit(allocator);
        }
        self.items.deinit(allocator);
        allocator.destroy(self);
    }

    /// Appends `value`, taking ownership of it.
    ///
    /// - `value`: Element to add.
    /// - Returns: Nothing; fails only on allocation, leaving `value` with the caller.
    pub fn append(self: *Self, value: Value) !void {
        try self.items.append(self.allocator, value);
    }

    /// Reads an element by position.
    ///
    /// - `index`: Zero-based position.
    /// - Returns: The element, borrowed from the list; null when out of range.
    pub fn get(self: *const Self, index: usize) ?Value {
        if (index < self.items.items.len) {
            return self.items.items[index];
        }
        return null;
    }
};

/// Dict type for Jinja dictionaries/maps
///
/// Iterates in insertion order, as a Python dict does; templates that walk a
/// dict (`items()`, `tojson`, a `for` over keys) print in that order.
///
/// `deinit` destroys the dict itself, so a `Dict` that will be deinitialized must
/// have been made with `allocator.create`.
pub const Dict = struct {
    /// Owned keys mapped to owned values, in insertion order.
    map: std.StringArrayHashMapUnmanaged(Value),
    /// Allocator keys, values and both tables are drawn from.
    allocator: std.mem.Allocator,
    /// Passed by reference rather than copied, and never freed singly: a
    /// `namespace()` under `Environment.llama_cpp_semantics`, which a macro
    /// given it can change, as llama.cpp's shared objects can be.
    shared: bool = false,
    /// The keys llama.cpp's engine would keep as floats -- `{0.5: 'a'}`
    /// under `Environment.llama_cpp_semantics` -- by their stored text, so
    /// `tojson` can write such a key as the float it was. Empty for nearly
    /// every mapping.
    float_keys: std.StringArrayHashMapUnmanaged(f64) = .empty,
    /// The keys llama.cpp's engine would keep as integers -- `{0: 'a'}`
    /// under `Environment.llama_cpp_semantics` -- by their stored text, so
    /// iterating, `items` and `dictsort` give back the integer, and `string`
    /// writes it unquoted. Empty for nearly every mapping.
    int_keys: std.StringArrayHashMapUnmanaged(i64) = .empty,
    /// The keyword arguments of a call to a global, which come to it as one
    /// trailing dict: tells `dict(d, k=v)` from `dict(d1, d2)`. Not copied.
    is_kwargs: bool = false,

    const Self = @This();

    /// Creates an empty dict.
    ///
    /// - `allocator`: Allocator keys, values and tables are drawn from.
    /// - Returns: The empty dict, by value; store it in a heap node before `deinit`.
    pub fn init(allocator: std.mem.Allocator) Self {
        return Self{
            .map = .empty,
            .allocator = allocator,
        };
    }

    /// Frees every key and value, both tables, and the dict node itself.
    ///
    /// Ignores `shared`; `Value.deinit` is what honours it.
    ///
    /// - `allocator`: Allocator the entries and the node were drawn from; must be
    ///   the dict's own allocator.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        var iter = self.map.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        self.map.deinit(self.allocator);
        for (self.float_keys.keys()) |k| self.allocator.free(k);
        self.float_keys.deinit(self.allocator);
        for (self.int_keys.keys()) |k| self.allocator.free(k);
        self.int_keys.deinit(self.allocator);
        allocator.destroy(self);
    }

    /// Records that `key`, already set, was a float key `f`.
    ///
    /// - `key`: The key as stored; copied the first time it is recorded.
    /// - `f`: The float it was written as.
    /// - Returns: Nothing; fails only on allocation.
    pub fn setFloatKey(self: *Self, key: []const u8, f: f64) !void {
        const gop = try self.float_keys.getOrPut(self.allocator, key);
        if (!gop.found_existing) {
            gop.key_ptr.* = self.allocator.dupe(u8, key) catch |err| {
                _ = self.float_keys.pop();
                return err;
            };
        }
        gop.value_ptr.* = f;
    }

    /// Looks up the float a key was written as.
    ///
    /// - `key`: The key as stored.
    /// - Returns: The float `key` was written as, or null for a string key.
    pub fn floatKey(self: *const Self, key: []const u8) ?f64 {
        if (self.float_keys.count() == 0) return null;
        return self.float_keys.get(key);
    }

    /// Records that `key`, already set, was an integer key `i`.
    ///
    /// - `key`: The key as stored; copied the first time it is recorded.
    /// - `i`: The integer it was written as.
    /// - Returns: Nothing; fails only on allocation.
    pub fn setIntKey(self: *Self, key: []const u8, i: i64) !void {
        const gop = try self.int_keys.getOrPut(self.allocator, key);
        if (!gop.found_existing) {
            gop.key_ptr.* = self.allocator.dupe(u8, key) catch |err| {
                _ = self.int_keys.pop();
                return err;
            };
        }
        gop.value_ptr.* = i;
    }

    /// Looks up the integer a key was written as.
    ///
    /// - `key`: The key as stored.
    /// - Returns: The integer `key` was written as, or null for any other key.
    pub fn intKey(self: *const Self, key: []const u8) ?i64 {
        if (self.int_keys.count() == 0) return null;
        return self.int_keys.get(key);
    }

    /// A key as a value: the integer or float it was written as
    /// (`setIntKey`, `setFloatKey`), else the string.
    ///
    /// - `allocator`: Allocator a string key's copy is drawn from.
    /// - `key`: The key as stored.
    /// - Returns: The key, owned by the caller.
    pub fn keyValue(self: *const Self, allocator: std.mem.Allocator, key: []const u8) !Value {
        if (self.intKey(key)) |i| return .{ .integer = i };
        if (self.floatKey(key)) |f| return .{ .float = f };
        return .{ .string = try allocator.dupe(u8, key) };
    }

    /// Binds `key` to `value`, taking ownership of `value`.
    ///
    /// Replacing a key keeps its position, as a Python dict does, and frees the
    /// value it replaces. A new key is copied.
    ///
    /// - `key`: Key; borrowed.
    /// - `value`: Value to store.
    /// - Returns: Nothing; fails only on allocation, leaving `value` with the caller.
    pub fn set(self: *Self, key: []const u8, value: Value) !void {
        if (self.map.getPtr(key)) |existing| {
            existing.deinit(self.allocator);
            existing.* = value;
            return;
        }
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        try self.map.put(self.allocator, key_copy, value);
    }

    /// Looks up a value by key.
    ///
    /// - `key`: Key to find.
    /// - Returns: The value, borrowed from the dict; null when absent.
    pub fn get(self: *const Self, key: []const u8) ?Value {
        return self.map.get(key);
    }
};
