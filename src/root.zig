//! Zig Jinja - A high-performance Jinja2-compatible templating engine for Zig
//!
//! This module provides the main entry point and exports all public APIs for the Jinja template engine.
//! It includes convenience functions for quick template evaluation and exports all sub-modules.
//!
//! # Quick Start
//!
//! ```zig
//! const std = @import("std");
//! const jinja = @import("zigjinja");
//!
//! pub fn main() !void {
//!     var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
//!     defer _ = gpa.deinit();
//!     const allocator = gpa.allocator();
//!
//!     // Quick evaluation from file
//!     const output = try jinja.evalFile(allocator, "template.jinja");
//!     defer allocator.free(output);
//!     std.debug.print("{s}\n", .{output});
//! }
//! ```
//!
//! # Module Structure
//!
//! - `environment` - Core environment configuration and template loading
//! - `context` - Template variable resolution and scoping
//! - `value` - Value types for template variables
//! - `compiler` - Template compilation and rendering
//! - `parser` - Template parsing and AST generation
//! - `lexer` - Template tokenization
//! - `filters` - Built-in and custom filters
//! - `tests` - Built-in and custom tests
//! - `loaders` - Template loaders for various sources
//! - `exceptions` - Error types and error handling
//! - `extensions` - Extension system for custom functionality
//! - `cache` - Template caching system
//! - `bytecode` - Bytecode compilation and VM
//! - `optimizer` - AST optimization passes

const std = @import("std");
const Lexer = @import("lexer.zig").Lexer;
const Parser = @import("parser.zig").Parser;
const environment_mod = @import("environment.zig");
const nodes_mod = @import("nodes.zig");

/// Lexer module - tokenizes template source code
pub const lexer = @import("lexer.zig");
/// Parser module - parses tokens into AST
pub const parser = @import("parser.zig");
/// Compiler module - compiles AST to executable code
pub const compiler = @import("compiler.zig");
/// CompiledTemplate type for rendering templates
pub const CompiledTemplate = compiler.CompiledTemplate;
/// Runtime module - runtime utilities and helpers
pub const runtime = @import("runtime.zig");
/// Bounded dynamic-JSON conversion used by the chat-template CLI.
pub const json_value = @import("json_value.zig");
/// Sandbox module - restricted range, attribute, and callable helpers
pub const sandbox = @import("sandbox.zig");
/// Environment module - core environment configuration
pub const environment = environment_mod;
/// Nodes module - AST node definitions
pub const nodes = nodes_mod;

// Re-export commonly used environment types and functions
/// The main Environment struct for configuring template rendering
pub const Environment = environment_mod.Environment;
/// Value type used for template variables and expressions
pub const Value = environment_mod.Value;
/// Finalize callback type for processing variable output
pub const FinalizeFn = environment_mod.FinalizeFn;
/// Autoescape configuration type - can be bool or function
pub const AutoescapeConfig = environment_mod.AutoescapeConfig;
/// Render options for timeout and debug tracing support
pub const RenderOptions = environment_mod.RenderOptions;
/// Get or create a cached spontaneous environment
pub const getSpontaneousEnvironment = environment_mod.getSpontaneousEnvironment;
/// Clear the spontaneous environment cache
pub const clearSpontaneousCache = environment_mod.clearSpontaneousCache;
/// Context module - template variable resolution and scoping
pub const context = @import("context.zig");
/// Value module - value types for template variables
pub const value = @import("value.zig");
/// Input provenance - which bytes of a string came from the caller's data; see provenance.zig.
pub const provenance = @import("provenance.zig");
/// Usage statistics for capability probes; see stats.zig.
pub const stats = @import("stats.zig");
/// Values as llama.cpp's chat-template engine writes them; see llama_repr.zig.
pub const llama_repr = @import("llama_repr.zig");
/// Methods module - Python-style methods callable on values (`s.upper()`, `d.items()`)
pub const methods = @import("methods.zig");
/// Local time module - the local zone's offset from UTC, for `strftime_now`
pub const localtime = @import("localtime.zig");
/// Filters module - filter function definitions
pub const filters = @import("filters.zig");
/// Tests module - test function definitions
pub const tests = @import("tests.zig");
/// Loaders module - template loaders for various sources
pub const loaders = @import("loaders.zig");
/// Exceptions module - error types and error handling
pub const exceptions = @import("exceptions.zig");
/// Defaults module - default configuration constants
pub const defaults = @import("defaults.zig");
/// Utils module - utility functions and helpers
pub const utils = @import("utils.zig");
/// Time module - process clock reads and elapsed-time measurement
pub const time = @import("time.zig");
/// Errors module - syntax error definitions
pub const errors = @import("errors.zig");
/// Visitor module - AST visitor pattern implementation
pub const visitor = @import("visitor.zig");

/// Meta module - static analysis of a parsed template, without rendering it
pub const meta = @import("meta.zig");
/// Extensions module - extension system for custom functionality
pub const extensions = @import("extensions.zig");
/// Cache module - template caching system
pub const cache = @import("cache.zig");
/// Canonical template-cache implementation used by Environment and cache aliases.
pub const template_cache = @import("template_cache.zig");
/// Pass-argument metadata shared by filters, tests, and extensions.
pub const pass_arg = @import("pass_arg.zig");
/// Optimizer module - AST optimization passes
pub const optimizer = @import("optimizer.zig");
/// Bytecode module - bytecode compilation and VM
pub const bytecode = @import("bytecode.zig");
/// Async utils module - async utilities and helpers
pub const async_utils = @import("async_utils.zig");
/// Diagnostics module - performance profiling and analysis
pub const diagnostics = @import("diagnostics.zig");
/// Counting allocator - allocation tracking for profiling
pub const counting_allocator = @import("counting_allocator.zig");
/// Limited allocator - the byte budget behind `RenderOptions.max_bytes`
pub const limited_allocator = @import("limited_allocator.zig");
/// Optimized loop context - zero-allocation loop iteration
pub const loop_context = @import("loop_context.zig");
/// Render arena - bulk memory allocation for rendering
pub const render_arena = @import("render_arena.zig");
/// Value pool - flyweight values for common cases
pub const value_pool = @import("value_pool.zig");

/// String pool module - for interning template literals (Phase 4)
pub const string_pool = @import("string_pool.zig");

/// Buffered output module - for efficient string concatenation (Phase 4)
pub const buffered_output = @import("buffered_output.zig");

/// AOT compiler module - compile templates to native Zig code (Phase 7)
pub const aot_compiler = @import("aot_compiler.zig");

/// SIMD utilities module - SIMD-accelerated string operations (Phase 7)
pub const simd_utils = @import("simd_utils.zig");

/// Evaluates a template file and returns the rendered output.
///
/// This is a convenience function that creates a default environment, reads the template
/// relative to the working directory, and evaluates it with an empty context, the same way
/// `eval` does — including its limit to output and comment statements.
///
/// **Note:** This function uses a default environment with no variables. For more control,
/// use `Environment` directly.
///
/// # Example
/// ```zig
/// const output = try jinja.evalFile(allocator, "templates/index.jinja");
/// defer allocator.free(output);
/// ```
///
/// - `allocator`: Memory allocator to use
/// - `path`: Path to the template file
/// - Returns: Rendered template output as a string. The caller is responsible for freeing
///   the memory. Fails with `error.FileNotFound` when the file is missing,
///   `error.OutOfMemory` when allocation fails, or with a template parsing or rendering error.
pub fn evalFile(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    return evalFileTraced(allocator, path, false);
}

/// Evaluates a template string and returns the rendered output.
///
/// This is a convenience function that creates a default environment, parses the template
/// string, and evaluates it with an empty context.
///
/// Only top-level output (text and `{{ }}`) and comment statements are evaluated; every
/// other statement — `if`, `for`, `set`, a macro — yields no output rather than an error.
/// Use `Environment` and `compiler.compile`, or `runtime.Runtime.renderString`, for a
/// full render.
///
/// **Note:** This function uses a default environment with no variables. For more control,
/// use `Environment` directly.
///
/// # Example
/// ```zig
/// const output = try jinja.eval(allocator, "Hello, {{ name }}!");
/// defer allocator.free(output);
/// ```
///
/// - `allocator`: Memory allocator to use
/// - `content`: Template source code as a string
/// - Returns: Rendered template output as a string. The caller is responsible for freeing
///   the memory. Fails with `error.OutOfMemory` when allocation fails, or with a template
///   parsing or rendering error.
pub fn eval(allocator: std.mem.Allocator, content: []const u8) ![]const u8 {
    return evalTraced(allocator, content, false);
}

fn evalFileTraced(allocator: std.mem.Allocator, path: []const u8, debug: bool) ![]const u8 {
    const content = try std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), path, allocator, .limited(defaults.MAX_TEMPLATE_SIZE_BYTES));
    defer allocator.free(content);

    return try evalTraced(allocator, content, debug);
}

fn evalTraced(allocator: std.mem.Allocator, content: []const u8, debug: bool) ![]const u8 {
    // Create a default environment
    var env = environment_mod.Environment.init(allocator);
    defer env.deinit();

    // Tokenize
    var lex = Lexer.init(&env, content, "none");
    var stream = try lex.tokenize(allocator);
    defer allocator.free(stream.tokens);

    if (debug) {
        std.debug.print("\n==== Tokens ====\n", .{});
        var debug_stream = stream;
        while (debug_stream.hasNext()) {
            if (debug_stream.current()) |token| {
                token.log();
                _ = debug_stream.next();
            }
        }
        std.debug.print("=========\n", .{});
    }

    // Reset stream for parsing
    stream.cursor = 0;

    // Parse into AST
    var p = Parser.init(&env, stream, "none", allocator);
    const template = try p.parse();
    defer {
        template.deinit(allocator);
        allocator.destroy(template);
    }

    // Evaluate template
    return try evalTemplate(template, allocator);
}

/// Evaluate a template node
fn evalTemplate(template: *nodes_mod.Template, allocator: std.mem.Allocator) ![]const u8 {
    // Get environment from template
    const env_ptr = template.base.environment orelse {
        // Create default environment if none
        var default_env = environment_mod.Environment.init(allocator);
        defer default_env.deinit();
        var empty_vars = std.StringHashMap(context.Value).init(allocator);
        defer empty_vars.deinit();
        var ctx = try context.Context.init(&default_env, empty_vars, null, allocator);
        defer ctx.deinit();

        var out = std.ArrayList(u8).empty;
        defer out.deinit(allocator);

        for (template.body.items) |stmt| {
            const stmt_result = try evalStmt(stmt, &ctx, allocator);
            defer allocator.free(stmt_result);
            try out.appendSlice(allocator, stmt_result);
        }

        return try out.toOwnedSlice(allocator);
    };
    const env: *environment_mod.Environment = @ptrCast(@alignCast(env_ptr));

    // Create context with environment
    var empty_vars = std.StringHashMap(context.Value).init(allocator);
    defer empty_vars.deinit();
    var ctx = try context.Context.init(env, empty_vars, null, allocator);
    defer ctx.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);

    for (template.body.items) |stmt| {
        const stmt_result = try evalStmt(stmt, &ctx, allocator);
        defer allocator.free(stmt_result);
        try out.appendSlice(allocator, stmt_result);
    }

    return try out.toOwnedSlice(allocator);
}

/// Evaluate a statement
/// Uses type-safe dispatch based on statement tag
fn evalStmt(stmt: *nodes_mod.Stmt, ctx: *context.Context, allocator: std.mem.Allocator) ![]const u8 {
    // Use switch statement for type-safe dispatch
    return switch (stmt.tag) {
        .output => {
            const output: *nodes_mod.Output = @ptrCast(@alignCast(stmt));
            return try output.eval(ctx, allocator);
        },
        .comment => {
            // Comments produce no output
            return try allocator.dupe(u8, "");
        },
        else => {
            // All statement types should be handled above
            // If we reach here, it's an unhandled statement type
            return try allocator.dupe(u8, "");
        },
    };
}

fn evalFixture(allocator: std.mem.Allocator, path: []const u8, debug: bool) !void {
    const source_path = try std.mem.concat(allocator, u8, &[_][]const u8{ path, "/test.jinja" });
    defer allocator.free(source_path);

    const source = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, source_path, allocator, .limited(defaults.MAX_TEMPLATE_SIZE_BYTES));
    defer allocator.free(source);

    const expected_path = try std.mem.concat(allocator, u8, &[_][]const u8{ path, "/test.html" });
    defer allocator.free(expected_path);

    const expected = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, expected_path, allocator, .limited(defaults.MAX_TEMPLATE_SIZE_BYTES));
    defer allocator.free(expected);

    const actual = try evalTraced(allocator, source, debug);
    defer allocator.free(actual);

    try std.testing.expectEqualStrings(expected, actual);
}

// -----------------------------------------------------------------------------
// Unit Tests

test "comment_muli_line" {
    try evalFixture(std.testing.allocator, "test/comment_multi_line", false);
}

test "comment_single_line" {
    try evalFixture(std.testing.allocator, "test/comment_single_line", false);
}

test "expression_literal_boolean" {
    try evalFixture(std.testing.allocator, "test/expression_literal_boolean", false);
}

test "expresssion_literal_integer" {
    try evalFixture(std.testing.allocator, "test/expression_literal_integer", false);
}

test "expresssion_literal_string_double_quote" {
    try evalFixture(std.testing.allocator, "test/expression_literal_string_double_quote", false);
}

test "expresssion_literal_string_quote" {
    try evalFixture(std.testing.allocator, "test/expression_literal_string_quote", false);
}

test "plaintext" {
    try evalFixture(std.testing.allocator, "test/plaintext", false);
}

// test {
//     const allocator = std.testing.page_allocator;

//     var lexer = Lexer.init("<html>{# 'my comment' #}hello {{ 'world' }}</html>", "none");

//     var tokens = std.ArrayList(Token).init(allocator);
//     while (lexer.has_next()) {
//         try tokens.append(lexer.next());
//     }

//     const ast = try Ast.parse(allocator, tokens);
//     std.debug.print("{s}\n", .{try ast.eval()});
//     @panic("");
// }

// Referencing every re-exported module forces the test step to compile them.
// Without this Zig analyses lazily, and `zig build test` passes unchecked.
test {
    std.testing.refAllDecls(@This());
}
