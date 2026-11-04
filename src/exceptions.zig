//! Exception Types and Error Handling
//!
//! This module provides comprehensive error handling for Jinja templates, including
//! detailed error contexts, template stack traces, and helper functions for creating
//! informative error messages.
//!
//! # Error Types
//!
//! | Error | Description |
//! |-------|-------------|
//! | `SyntaxError` | Invalid template syntax |
//! | `RuntimeError` | Error during template execution |
//! | `TemplateNotFound` | Template file not found |
//! | `UndefinedError` | Undefined variable accessed (strict mode) |
//! | `SecurityError` | Sandbox violation |
//! | `TypeError` | Type mismatch in operation |
//! | `DivisionByZero` | Division by zero |
//! | `AttributeError` | Attribute doesn't exist |
//! | `IndexError` | Index out of bounds |
//!
//! # Error Context
//!
//! All errors include an `ErrorContext` with:
//! - Error message
//! - Filename and line number
//! - Source code snippet (optional)
//! - Column number (optional)
//! - Template call stack (for nested templates)
//! - Cause chain (for wrapped errors)
//!
//! # Usage
//!
//! ```zig
//! // Create syntax error with context
//! var err = try jinja.exceptions.SyntaxError.initWithSource(
//!     allocator,
//!     "unexpected token 'end'",
//!     "template.jinja",
//!     42,
//!     "{% end %}",
//!     4,
//! );
//! defer err.deinit(allocator);
//!
//! // Format error for display
//! std.debug.print("{}\n", .{err.context});
//! ```
//!
//! # Error Formatting
//!
//! Errors format with full context:
//!
//! ```
//! template.jinja:42:4: unexpected token 'end'
//!   {% end %}
//!
//! Template call stack:
//!   1. base.jinja:10: in template 'base.jinja' (block 'content')
//!   2. index.jinja:5: in template 'index.jinja'
//! ```

const std = @import("std");

/// Base error type for all template-related errors.
///
/// This error union contains all possible errors that can occur during template
/// parsing, compilation, or rendering. Use pattern matching to handle specific errors.
///
/// # Example
///
/// ```zig
/// const result = env.getTemplate("missing.jinja") catch |err| {
///     switch (err) {
///         error.TemplateNotFound => {
///             std.debug.print("Template not found\n");
///             return;
///         },
///         error.SyntaxError => {
///             std.debug.print("Syntax error in template\n");
///             return;
///         },
///         else => return err,
///     }
/// };
/// ```
pub const TemplateError = error{
    /// Syntax error in template
    SyntaxError,
    /// Runtime error during template execution
    RuntimeError,
    /// Template file not found
    TemplateNotFound,
    /// Undefined variable or value accessed
    UndefinedError,
    /// Template assertion failed
    TemplateAssertionError,
    /// Security violation (sandbox violation)
    SecurityError,
    /// Multiple templates not found
    TemplatesNotFound,
    /// Type error (wrong type for operation)
    TypeError,
    /// Division by zero
    DivisionByZero,
    /// Attribute access error (attribute doesn't exist)
    AttributeError,
    /// Index error (index out of bounds)
    IndexError,
    /// Continue statement (internal use)
    ContinueError,
    /// Break statement (internal use)
    BreakError,
    /// Execution timeout exceeded
    TimeoutError,
    /// A render limit other than time was exceeded: macro nesting or memory
    LimitExceeded,
};

/// Template stack entry for tracking template call chain
pub const TemplateStackEntry = struct {
    /// Template name
    name: []const u8,
    /// Filename where the template was called from
    filename: ?[]const u8,
    /// Line number where the template was called from
    lineno: ?usize,
    /// Block name if called from within a block
    block_name: ?[]const u8,

    const Self = @This();

    /// Frees the entry's strings, which it owns.
    ///
    /// - `allocator`: The allocator the strings were drawn from.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.filename) |f| {
            allocator.free(f);
        }
        if (self.block_name) |b| {
            allocator.free(b);
        }
    }
};

/// Error context providing detailed information about where an error occurred
///
/// Provides comprehensive error information including:
/// - Error message
/// - File location (filename, line number, column)
/// - Source code snippet around the error
/// - Template call stack (for nested templates)
/// - Chained errors (cause chain)
///
/// This enables detailed error reporting and debugging of template issues.
pub const ErrorContext = struct {
    /// Error message describing what went wrong
    message: []const u8,
    /// Filename where the error occurred (if available)
    filename: ?[]const u8,
    /// Line number where the error occurred (if available)
    lineno: ?usize,
    /// Source code snippet around the error (if available)
    source: ?[]const u8,
    /// Column number where the error occurred (if available)
    column: ?usize,
    /// Template stack (call chain) leading to this error
    template_stack: std.ArrayList(TemplateStackEntry),
    /// Chained error (cause of this error)
    cause: ?*ErrorContext = null,

    const Self = @This();

    /// Creates an error context with no source snippet, column, or stack.
    ///
    /// - `allocator`: Allocator the copies are drawn from; pass the same one to `deinit`.
    /// - `message`: What went wrong; copied.
    /// - `filename`: Template the error is in, or null; copied.
    /// - `lineno`: 1-based line of the error, or null.
    /// - Returns: The context, owning copies of its strings; release with `deinit`.
    pub fn init(allocator: std.mem.Allocator, message: []const u8, filename: ?[]const u8, lineno: ?usize) !Self {
        return Self{
            .message = try allocator.dupe(u8, message),
            .filename = if (filename) |f| try allocator.dupe(u8, f) else null,
            .lineno = lineno,
            .source = null,
            .column = null,
            .template_stack = std.ArrayList(TemplateStackEntry).empty,
            .cause = null,
        };
    }

    /// Creates an error context carrying a source snippet.
    ///
    /// - `allocator`: Allocator the copies are drawn from; pass the same one to `deinit`.
    /// - `message`: What went wrong; copied.
    /// - `filename`: Template the error is in, or null; copied.
    /// - `lineno`: 1-based line of the error, or null.
    /// - `source`: Source snippet around the error; copied.
    /// - `column`: 1-based column of the error, or null.
    /// - Returns: The context, owning copies of its strings; release with `deinit`.
    pub fn initWithSource(allocator: std.mem.Allocator, message: []const u8, filename: ?[]const u8, lineno: ?usize, source: []const u8, column: ?usize) !Self {
        return Self{
            .message = try allocator.dupe(u8, message),
            .filename = if (filename) |f| try allocator.dupe(u8, f) else null,
            .lineno = lineno,
            .source = try allocator.dupe(u8, source),
            .column = column,
            .template_stack = std.ArrayList(TemplateStackEntry).empty,
            .cause = null,
        };
    }

    /// Creates an error context with a template call stack.
    ///
    /// - `allocator`: Allocator the copies are drawn from; pass the same one to `deinit`.
    /// - `message`: What went wrong; copied.
    /// - `filename`: Template the error is in, or null; copied.
    /// - `lineno`: 1-based line of the error, or null.
    /// - `template_stack`: Call chain leading to the error; ownership moves to the context.
    /// - Returns: The context, owning copies of its strings and the stack; release with `deinit`.
    pub fn initWithStack(allocator: std.mem.Allocator, message: []const u8, filename: ?[]const u8, lineno: ?usize, template_stack: std.ArrayList(TemplateStackEntry)) !Self {
        return Self{
            .message = try allocator.dupe(u8, message),
            .filename = if (filename) |f| try allocator.dupe(u8, f) else null,
            .lineno = lineno,
            .source = null,
            .column = null,
            .template_stack = template_stack,
            .cause = null,
        };
    }

    /// Chains this error with the error that caused it.
    ///
    /// The cause is borrowed: `deinit` does not free it.
    ///
    /// - `cause`: The underlying error; must outlive this context.
    pub fn withCause(self: *Self, cause: *ErrorContext) void {
        self.cause = cause;
    }

    /// Appends an entry to the template call stack.
    ///
    /// - `allocator`: Allocator the entry's copies and the stack are drawn from.
    /// - `name`: Template name; copied.
    /// - `filename`: File the template was called from, or null; copied.
    /// - `lineno`: Line it was called from, or null.
    /// - `block_name`: Enclosing block, or null; copied.
    /// - Returns: Nothing; fails only on allocation, leaving the stack unchanged.
    pub fn addStackEntry(self: *Self, allocator: std.mem.Allocator, name: []const u8, filename: ?[]const u8, lineno: ?usize, block_name: ?[]const u8) !void {
        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);

        const filename_copy = if (filename) |f| try allocator.dupe(u8, f) else null;
        errdefer if (filename_copy) |fc| allocator.free(fc);

        const block_name_copy = if (block_name) |b| try allocator.dupe(u8, b) else null;
        errdefer if (block_name_copy) |bc| allocator.free(bc);

        try self.template_stack.append(allocator, TemplateStackEntry{
            .name = name_copy,
            .filename = filename_copy,
            .lineno = lineno,
            .block_name = block_name_copy,
        });
    }

    /// Frees the context's strings and stack entries.
    ///
    /// `cause` is not freed, as it may be owned elsewhere.
    ///
    /// - `allocator`: The allocator the context was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
        if (self.filename) |f| {
            allocator.free(f);
        }
        if (self.source) |s| {
            allocator.free(s);
        }

        // Free template stack entries
        for (self.template_stack.items) |*entry| {
            entry.deinit(allocator);
        }
        self.template_stack.deinit();

        // Note: cause is not freed here as it may be owned elsewhere
    }

    /// Writes the error as text: the call stack, then `file:line:col: message`, the
    /// snippet, and any cause chain.
    ///
    /// Uses the pre-0.15 `format` signature, so `{f}` does not reach it; call it directly.
    ///
    /// - `fmt`: Ignored format string.
    /// - `options`: Ignored format options.
    /// - `writer`: Destination with a `print` method.
    /// - Returns: Nothing; fails with whatever `writer` fails with.
    pub fn format(self: Self, comptime fmt: []const u8, options: std.fmt.FormatOptions, writer: anytype) !void {
        _ = fmt;
        _ = options;

        // Print template stack (call chain) if present
        if (self.template_stack.items.len > 0) {
            try writer.print("Template call stack:\n", .{});
            for (self.template_stack.items, 0..) |entry, i| {
                try writer.print("  {d}. ", .{i + 1});
                if (entry.filename) |f| {
                    try writer.print("{s}", .{f});
                    if (entry.lineno) |ln| {
                        try writer.print(":{d}", .{ln});
                    }
                    try writer.print(": ", .{});
                }
                try writer.print("in template '{s}'", .{entry.name});
                if (entry.block_name) |b| {
                    try writer.print(" (block '{s}')", .{b});
                }
                try writer.print("\n", .{});
            }
            try writer.print("\n", .{});
        }

        // Print error location
        if (self.filename) |f| {
            try writer.print("{s}", .{f});
            if (self.lineno) |ln| {
                try writer.print(":{d}", .{ln});
                if (self.column) |col| {
                    try writer.print(":{d}", .{col});
                }
            }
            try writer.print(": ", .{});
        } else if (self.lineno) |ln| {
            try writer.print("line {d}: ", .{ln});
        }

        try writer.print("{s}", .{self.message});

        if (self.source) |s| {
            try writer.print("\n  {s}", .{s});
        }

        // Print chained error (cause) if present
        if (self.cause) |cause| {
            try writer.print("\n\nCaused by:\n", .{});
            try cause.format("", .{}, writer);
        }
    }

    /// Formats the error, call stack and cause chain included, as one string.
    ///
    /// - `allocator`: Allocator the string is drawn from.
    /// - Returns: The traceback, owned by the caller.
    pub fn formatTraceback(self: Self, allocator: std.mem.Allocator) ![]const u8 {
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(allocator);
        const writer = buf.writer();

        try self.format("", .{}, writer);

        return try buf.toOwnedSlice();
    }
};

/// A template syntax error with its location.
pub const SyntaxError = struct {
    /// Where and what went wrong; owned.
    context: ErrorContext,

    /// Creates a syntax error.
    ///
    /// - `allocator`: Allocator the context's copies are drawn from; pass the same one to `deinit`.
    /// - `message`: What went wrong; copied.
    /// - `filename`: Template the error is in, or null; copied.
    /// - `lineno`: 1-based line of the error, or null.
    /// - Returns: The error; release with `deinit`.
    pub fn init(allocator: std.mem.Allocator, message: []const u8, filename: ?[]const u8, lineno: ?usize) !SyntaxError {
        return SyntaxError{
            .context = try ErrorContext.init(allocator, message, filename, lineno),
        };
    }

    /// Creates a syntax error carrying a source snippet.
    ///
    /// - `allocator`: Allocator the context's copies are drawn from; pass the same one to `deinit`.
    /// - `message`: What went wrong; copied.
    /// - `filename`: Template the error is in, or null; copied.
    /// - `lineno`: 1-based line of the error, or null.
    /// - `source`: Source snippet around the error; copied.
    /// - `column`: 1-based column of the error, or null.
    /// - Returns: The error; release with `deinit`.
    pub fn initWithSource(allocator: std.mem.Allocator, message: []const u8, filename: ?[]const u8, lineno: ?usize, source: []const u8, column: ?usize) !SyntaxError {
        return SyntaxError{
            .context = try ErrorContext.initWithSource(allocator, message, filename, lineno, source, column),
        };
    }

    /// Frees the error's context and strings.
    ///
    /// - `allocator`: The allocator the error was built with.
    pub fn deinit(self: *SyntaxError, allocator: std.mem.Allocator) void {
        self.context.deinit(allocator);
    }
};

/// An error raised while rendering, with its location.
pub const RuntimeError = struct {
    /// Where and what went wrong; owned.
    context: ErrorContext,

    /// Creates a runtime error.
    ///
    /// - `allocator`: Allocator the context's copies are drawn from; pass the same one to `deinit`.
    /// - `message`: What went wrong; copied.
    /// - `filename`: Template the error is in, or null; copied.
    /// - `lineno`: 1-based line of the error, or null.
    /// - Returns: The error; release with `deinit`.
    pub fn init(allocator: std.mem.Allocator, message: []const u8, filename: ?[]const u8, lineno: ?usize) !RuntimeError {
        return RuntimeError{
            .context = try ErrorContext.init(allocator, message, filename, lineno),
        };
    }

    /// Frees the error's context and strings.
    ///
    /// - `allocator`: The allocator the error was built with.
    pub fn deinit(self: *RuntimeError, allocator: std.mem.Allocator) void {
        self.context.deinit(allocator);
    }
};

/// A template a loader could not find.
pub const TemplateNotFoundError = struct {
    /// Where and what went wrong; owned.
    context: ErrorContext,

    /// Creates the error, with the message "Template '<name>' not found".
    ///
    /// - `allocator`: Allocator the context's copies are drawn from; pass the same one to `deinit`.
    /// - `template_name`: Name that was looked up.
    /// - Returns: The error; release with `deinit`.
    pub fn init(allocator: std.mem.Allocator, template_name: []const u8) !TemplateNotFoundError {
        const message = try allocator.print("Template '{s}' not found", .{template_name});
        errdefer allocator.free(message);
        return TemplateNotFoundError{
            .context = try ErrorContext.init(allocator, message, null, null),
        };
    }

    /// Frees the error's context and strings.
    ///
    /// - `allocator`: The allocator the error was built with.
    pub fn deinit(self: *TemplateNotFoundError, allocator: std.mem.Allocator) void {
        self.context.deinit(allocator);
    }
};

/// A variable that was read while undefined.
pub const UndefinedError = struct {
    /// Where and what went wrong; owned.
    context: ErrorContext,
    /// Name of the undefined variable; owned.
    variable_name: []const u8,

    /// Creates the error, with the message "Undefined variable: '<name>'".
    ///
    /// - `allocator`: Allocator the context's copies are drawn from; pass the same one to `deinit`.
    /// - `variable_name`: Name that was undefined; copied.
    /// - `filename`: Template the error is in, or null; copied.
    /// - `lineno`: 1-based line of the error, or null.
    /// - Returns: The error; release with `deinit`.
    pub fn init(allocator: std.mem.Allocator, variable_name: []const u8, filename: ?[]const u8, lineno: ?usize) !UndefinedError {
        const message = try allocator.print("Undefined variable: '{s}'", .{variable_name});
        errdefer allocator.free(message);
        return UndefinedError{
            .context = try ErrorContext.init(allocator, message, filename, lineno),
            .variable_name = try allocator.dupe(u8, variable_name),
        };
    }

    /// Frees the error's context and strings.
    ///
    /// - `allocator`: The allocator the error was built with.
    pub fn deinit(self: *UndefinedError, allocator: std.mem.Allocator) void {
        self.context.deinit(allocator);
        allocator.free(self.variable_name);
    }
};

/// A sandbox violation.
pub const SecurityError = struct {
    /// Where and what went wrong; owned.
    context: ErrorContext,
    /// Kind of violation, such as an unsafe attribute; owned.
    violation_type: []const u8,

    /// Creates the error, with the message "Security violation (<type>): <message>".
    ///
    /// - `allocator`: Allocator the context's copies are drawn from; pass the same one to `deinit`.
    /// - `violation_type`: Kind of violation; copied.
    /// - `message`: What was attempted.
    /// - `filename`: Template the error is in, or null; copied.
    /// - `lineno`: 1-based line of the error, or null.
    /// - Returns: The error; release with `deinit`.
    pub fn init(allocator: std.mem.Allocator, violation_type: []const u8, message: []const u8, filename: ?[]const u8, lineno: ?usize) !SecurityError {
        const full_message = try allocator.print("Security violation ({s}): {s}", .{ violation_type, message });
        errdefer allocator.free(full_message);
        return SecurityError{
            .context = try ErrorContext.init(allocator, full_message, filename, lineno),
            .violation_type = try allocator.dupe(u8, violation_type),
        };
    }

    /// Creates the error with a source snippet.
    ///
    /// - `allocator`: Allocator the context's copies are drawn from; pass the same one to `deinit`.
    /// - `violation_type`: Kind of violation; copied.
    /// - `message`: What was attempted.
    /// - `filename`: Template the error is in, or null; copied.
    /// - `lineno`: 1-based line of the error, or null.
    /// - `source`: Source snippet around the error; copied.
    /// - `column`: 1-based column of the error, or null.
    /// - Returns: The error; release with `deinit`.
    pub fn initWithSource(allocator: std.mem.Allocator, violation_type: []const u8, message: []const u8, filename: ?[]const u8, lineno: ?usize, source: []const u8, column: ?usize) !SecurityError {
        const full_message = try allocator.print("Security violation ({s}): {s}", .{ violation_type, message });
        errdefer allocator.free(full_message);
        return SecurityError{
            .context = try ErrorContext.initWithSource(allocator, full_message, filename, lineno, source, column),
            .violation_type = try allocator.dupe(u8, violation_type),
        };
    }

    /// Frees the error's context and strings.
    ///
    /// - `allocator`: The allocator the error was built with.
    pub fn deinit(self: *SecurityError, allocator: std.mem.Allocator) void {
        self.context.deinit(allocator);
        allocator.free(self.violation_type);
    }
};

/// A template assertion that failed.
pub const TemplateAssertionError = struct {
    /// Where and what went wrong; owned.
    context: ErrorContext,
    /// The assertion's own message; owned.
    assertion_message: []const u8,

    /// Creates the error, with the message "Template assertion failed: <message>".
    ///
    /// - `allocator`: Allocator the context's copies are drawn from; pass the same one to `deinit`.
    /// - `assertion_message`: The assertion's message; copied.
    /// - `filename`: Template the error is in, or null; copied.
    /// - `lineno`: 1-based line of the error, or null.
    /// - Returns: The error; release with `deinit`.
    pub fn init(allocator: std.mem.Allocator, assertion_message: []const u8, filename: ?[]const u8, lineno: ?usize) !TemplateAssertionError {
        const message = try allocator.print("Template assertion failed: {s}", .{assertion_message});
        errdefer allocator.free(message);
        return TemplateAssertionError{
            .context = try ErrorContext.init(allocator, message, filename, lineno),
            .assertion_message = try allocator.dupe(u8, assertion_message),
        };
    }

    /// Creates the error with a source snippet.
    ///
    /// - `allocator`: Allocator the context's copies are drawn from; pass the same one to `deinit`.
    /// - `assertion_message`: The assertion's message; copied.
    /// - `filename`: Template the error is in, or null; copied.
    /// - `lineno`: 1-based line of the error, or null.
    /// - `source`: Source snippet around the error; copied.
    /// - `column`: 1-based column of the error, or null.
    /// - Returns: The error; release with `deinit`.
    pub fn initWithSource(allocator: std.mem.Allocator, assertion_message: []const u8, filename: ?[]const u8, lineno: ?usize, source: []const u8, column: ?usize) !TemplateAssertionError {
        const message = try allocator.print("Template assertion failed: {s}", .{assertion_message});
        errdefer allocator.free(message);
        return TemplateAssertionError{
            .context = try ErrorContext.initWithSource(allocator, message, filename, lineno, source, column),
            .assertion_message = try allocator.dupe(u8, assertion_message),
        };
    }

    /// Frees the error's context and strings.
    ///
    /// - `allocator`: The allocator the error was built with.
    pub fn deinit(self: *TemplateAssertionError, allocator: std.mem.Allocator) void {
        self.context.deinit(allocator);
        allocator.free(self.assertion_message);
    }
};

/// Extracts the lines around `lineno` from `source`.
///
/// - `allocator`: Allocator the snippet is drawn from.
/// - `source`: Whole template source.
/// - `lineno`: 1-based line to centre on; must be greater than `context_lines`.
/// - `context_lines`: Lines to include on each side.
/// - Returns: The lines joined with `\n`, owned by the caller.
pub fn extractSourceSnippet(allocator: std.mem.Allocator, source: []const u8, lineno: usize, context_lines: usize) ![]const u8 {
    var lines = std.ArrayList([]const u8).empty;
    defer lines.deinit(allocator);

    var line_start: usize = 0;
    var current_line: usize = 1;

    for (source, 0..) |c, i| {
        if (c == '\n') {
            if (current_line >= lineno - context_lines and current_line <= lineno + context_lines) {
                const line = source[line_start..i];
                try lines.append(allocator, line);
            }
            line_start = i + 1;
            current_line += 1;
            if (current_line > lineno + context_lines) break;
        }
    }

    // Handle last line if needed
    if (current_line <= lineno + context_lines and line_start < source.len) {
        const line = source[line_start..];
        if (current_line >= lineno - context_lines) {
            try lines.append(allocator, line);
        }
    }

    return try std.mem.join(allocator, "\n", lines.items);
}

/// Finds the 1-based column of a byte offset.
///
/// - `source`: Whole template source.
/// - `position`: Byte offset; clamped to the end of `source`.
/// - Returns: The column, counted in bytes from the start of the line.
pub fn findColumn(source: []const u8, position: usize) usize {
    var col: usize = 1;
    var i: usize = 0;
    while (i < position and i < source.len) : (i += 1) {
        if (source[i] == '\n') {
            col = 1;
        } else {
            col += 1;
        }
    }
    return col;
}

/// Finds the 1-based line of a byte offset.
///
/// - `source`: Whole template source.
/// - `position`: Byte offset; clamped to the end of `source`.
/// - Returns: The line number.
pub fn findLineNumber(source: []const u8, position: usize) usize {
    var line: usize = 1;
    var i: usize = 0;
    while (i < position and i < source.len) : (i += 1) {
        if (source[i] == '\n') {
            line += 1;
        }
    }
    return line;
}

// ============================================================================
// Common Error Message Helpers
// ============================================================================

/// Builds an "unexpected token" message: "Expected <expected>, got '<got>'".
///
/// - `allocator`: Allocator the message is drawn from.
/// - `expected`: What the parser wanted.
/// - `got`: The token it found.
/// - Returns: The message, owned by the caller.
pub fn unexpectedTokenMessage(allocator: std.mem.Allocator, expected: []const u8, got: []const u8) ![]const u8 {
    return try allocator.print("Expected {s}, got '{s}'", .{ expected, got });
}

/// Builds an "undefined variable" message: "'<name>' is undefined".
///
/// - `allocator`: Allocator the message is drawn from.
/// - `name`: The variable's name.
/// - Returns: The message, owned by the caller.
pub fn undefinedVariableMessage(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    return try allocator.print("'{s}' is undefined", .{name});
}

/// Builds a "filter not found" message: "No filter named '<name>'".
///
/// - `allocator`: Allocator the message is drawn from.
/// - `name`: The filter's name.
/// - Returns: The message, owned by the caller.
pub fn filterNotFoundMessage(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    return try allocator.print("No filter named '{s}'", .{name});
}

/// Builds a "test not found" message: "No test named '<name>'".
///
/// - `allocator`: Allocator the message is drawn from.
/// - `name`: The test's name.
/// - Returns: The message, owned by the caller.
pub fn testNotFoundMessage(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    return try allocator.print("No test named '{s}'", .{name});
}

/// Builds a type-error message: "<operation> requires <expected>, got <got>".
///
/// - `allocator`: Allocator the message is drawn from.
/// - `operation`: The operation that failed.
/// - `expected`: The type it requires.
/// - `got`: The type it was given.
/// - Returns: The message, owned by the caller.
pub fn typeErrorMessage(allocator: std.mem.Allocator, operation: []const u8, expected: []const u8, got: []const u8) ![]const u8 {
    return try allocator.print("{s} requires {s}, got {s}", .{ operation, expected, got });
}

/// Builds a "block not found" message: "Block '<name>' not found".
///
/// - `allocator`: Allocator the message is drawn from.
/// - `name`: The block's name.
/// - Returns: The message, owned by the caller.
pub fn blockNotFoundMessage(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    return try allocator.print("Block '{s}' not found", .{name});
}

/// Builds a "macro not found" message: "Macro '<name>' not found".
///
/// - `allocator`: Allocator the message is drawn from.
/// - `name`: The macro's name.
/// - Returns: The message, owned by the caller.
pub fn macroNotFoundMessage(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    return try allocator.print("Macro '{s}' not found", .{name});
}

/// Builds a wrong-argument-count message: "<name>() takes <expected> argument(s), <got> given".
///
/// - `allocator`: Allocator the message is drawn from.
/// - `name`: The callable's name.
/// - `expected`: Arguments it takes.
/// - `got`: Arguments it was given.
/// - Returns: The message, owned by the caller.
pub fn wrongArgumentCountMessage(allocator: std.mem.Allocator, name: []const u8, expected: usize, got: usize) ![]const u8 {
    return try allocator.print("{s}() takes {d} argument(s), {d} given", .{ name, expected, got });
}
