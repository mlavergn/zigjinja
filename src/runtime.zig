//! Runtime Support
//!
//! This module provides runtime support structures and utilities for template execution.
//! It includes template references, module management, and undefined value handling.
//!
//! # Key Components
//!
//! ## TemplateReference
//!
//! Represents `self` in templates, allowing access to blocks:
//!
//! ```jinja
//! {{ self.header() }}
//! ```
//!
//! ```zig
//! var ref = jinja.runtime.TemplateReference.init(allocator, template, ctx, compiler);
//! ctx.setTemplateRef(&ref);
//! ```
//!
//! ## TemplateModule
//!
//! Represents an imported template module with exported variables and macros:
//!
//! ```jinja
//! {% import 'macros.html' as macros %}
//! {{ macros.button("Click me") }}
//! ```
//!
//! ## Undefined Handling
//!
//! The `UndefinedBehavior` enum controls how undefined variables are handled:
//!
//! | Behavior | Description |
//! |----------|-------------|
//! | `strict` | Raise error immediately |
//! | `lenient` | Return empty string (default) |
//! | `debug` | Return debug string `{{ var_name }}` |
//! | `chainable` | Allow chaining (undefined.attr returns undefined) |
//!
//! ```zig
//! env.undefined_behavior = .strict; // Raise errors for undefined vars
//! ```
//!
//! # Loop Context
//!
//! The `LoopContext` provides the `loop` variable in for loops:
//!
//! ```jinja
//! {% for item in items %}
//!     {{ loop.index }}      {# 1-based index #}
//!     {{ loop.index0 }}     {# 0-based index #}
//!     {{ loop.first }}      {# true for first item #}
//!     {{ loop.last }}       {# true for last item #}
//!     {{ loop.length }}     {# total items #}
//!     {{ loop.cycle('a', 'b') }}  {# alternating values #}
//! {% endfor %}
//! ```

const std = @import("std");
const environment = @import("environment.zig");
const context = @import("context.zig");
const compiler = @import("compiler.zig");
const runtime_types = @import("runtime_types.zig");
const value = @import("value.zig");

/// Re-export UndefinedBehavior and Undefined for convenience
pub const UndefinedBehavior = value.UndefinedBehavior;
/// Undefined-value payload; see `value.Undefined`.
pub const Undefined = value.Undefined;
/// The `self` object of a template; see `runtime_types.TemplateReference`.
pub const TemplateReference = runtime_types.TemplateReference;
/// An imported template's exports; see `runtime_types.TemplateModule`.
pub const TemplateModule = runtime_types.TemplateModule;

/// Runtime system for executing compiled templates.
///
/// A thin convenience layer over the environment: it holds no state of its own
/// beyond the environment and the allocator results are drawn from.
pub const Runtime = struct {
    /// Environment templates are parsed, compiled and rendered under; borrowed.
    environment: *environment.Environment,
    /// Allocator rendered output and per-call temporaries are drawn from.
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Creates a runtime over `env`.
    ///
    /// - `env`: Environment to render under; borrowed, must outlive the runtime.
    /// - `allocator`: Allocator results and temporaries are drawn from.
    /// - Returns: The runtime; `deinit` releases nothing but is kept for symmetry.
    pub fn init(env: *environment.Environment, allocator: std.mem.Allocator) Self {
        return Self{
            .environment = env,
            .allocator = allocator,
        };
    }

    /// Releases the runtime; it owns nothing, so this does nothing.
    pub fn deinit(self: *Self) void {
        _ = self;
    }

    /// Renders a compiled template against `ctx`.
    ///
    /// - `compiled_template`: Template to render.
    /// - `ctx`: Variables and scope for the render.
    /// - Returns: The rendered text, owned by the caller and drawn from the
    ///   runtime's allocator; fails with any render error.
    pub fn render(self: *Self, compiled_template: *const compiler.CompiledTemplate, ctx: *context.Context) ![]const u8 {
        return try compiled_template.render(ctx, self.allocator);
    }

    /// Renders a compiled template on the async path.
    ///
    /// This method properly handles async filters and tests when enable_async is
    /// true. It runs to completion and returns the text; it walks the AST even
    /// when bytecode exists.
    ///
    /// - `compiled_template`: Template to render.
    /// - `ctx`: Variables and scope for the render.
    /// - Returns: The rendered text, owned by the caller; fails with
    ///   `error.AsyncNotEnabled` unless the environment has `enable_async` set, or
    ///   with any render error.
    pub fn renderAsync(self: *Self, compiled_template: *const compiler.CompiledTemplate, ctx: *context.Context) ![]const u8 {
        if (!self.environment.enable_async) {
            return error.AsyncNotEnabled;
        }
        // Use async rendering which handles async filters/tests
        return try compiled_template.renderAsync(ctx, self.allocator);
    }

    /// Parses, compiles and renders `source` in one call.
    ///
    /// The parsed template stays in the environment's cache when caching is on,
    /// and is freed here otherwise.
    ///
    /// - `source`: Template source text.
    /// - `vars`: Variables for the render; deep-copied into the context, so the
    ///   map and its values stay the caller's.
    /// - `name`: Template name for errors and cache keys; null for anonymous.
    /// - Returns: The rendered text, owned by the caller; fails with any parse,
    ///   compile or render error.
    pub fn renderString(self: *Self, source: []const u8, vars: std.StringHashMap(context.Value), name: ?[]const u8) ![]const u8 {
        // Create template from string
        const template = try self.environment.fromString(source, name);
        // Only free template if caching is disabled - otherwise cache owns it
        defer if (self.environment.template_cache == null) {
            template.deinit(self.allocator);
            self.allocator.destroy(template);
        };

        // Compile template
        var compiled = try compiler.compile(self.environment, template, name, self.allocator);
        defer compiled.deinit();

        // Create context
        var ctx = try context.Context.init(self.environment, vars, name, self.allocator);
        defer ctx.deinit();

        // Render
        return try compiled.render(&ctx, self.allocator);
    }

    /// Parses, compiles and renders `source` on the async path; see `renderString`.
    ///
    /// - `source`: Template source text.
    /// - `vars`: Variables for the render; deep-copied, so they stay the caller's.
    /// - `name`: Template name for errors and cache keys; null for anonymous.
    /// - Returns: The rendered text, owned by the caller; fails with
    ///   `error.AsyncNotEnabled` unless `enable_async` is set, or with any parse,
    ///   compile or render error.
    pub fn renderStringAsync(self: *Self, source: []const u8, vars: std.StringHashMap(context.Value), name: ?[]const u8) ![]const u8 {
        if (!self.environment.enable_async) {
            return error.AsyncNotEnabled;
        }

        // Create template from string
        const template = try self.environment.fromString(source, name);
        // Only free template if caching is disabled - otherwise cache owns it
        defer if (self.environment.template_cache == null) {
            template.deinit(self.allocator);
            self.allocator.destroy(template);
        };

        // Compile template
        var compiled = try compiler.compile(self.environment, template, name, self.allocator);
        defer compiled.deinit();

        // Create context
        var ctx = try context.Context.init(self.environment, vars, name, self.allocator);
        defer ctx.deinit();

        // Render asynchronously
        return try compiled.renderAsync(&ctx, self.allocator);
    }

    /// Renders a compiled template against a fresh root context built from `vars`.
    ///
    /// - `compiled_template`: Template to render.
    /// - `vars`: Variables for the render; deep-copied, so they stay the caller's.
    /// - Returns: The rendered text, owned by the caller; fails with any render error.
    pub fn renderWithVars(self: *Self, compiled_template: *compiler.CompiledTemplate, vars: std.StringHashMap(context.Value)) ![]const u8 {
        var ctx = try context.Context.init(self.environment, vars, null, self.allocator);
        defer ctx.deinit();
        return try self.render(compiled_template, &ctx);
    }

    /// Checks that async is enabled, then renders as `renderWithVars` does.
    ///
    /// Despite the name it calls the synchronous `render`, not `renderAsync`.
    ///
    /// - `compiled_template`: Template to render.
    /// - `vars`: Variables for the render; deep-copied, so they stay the caller's.
    /// - Returns: The rendered text, owned by the caller; fails with
    ///   `error.AsyncNotEnabled` unless `enable_async` is set, or with any render
    ///   error.
    pub fn renderWithVarsAsync(self: *Self, compiled_template: *compiler.CompiledTemplate, vars: std.StringHashMap(context.Value)) ![]const u8 {
        if (!self.environment.enable_async) {
            return error.AsyncNotEnabled;
        }
        return try self.renderWithVars(compiled_template, vars);
    }
};
