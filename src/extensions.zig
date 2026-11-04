//! Extension System
//!
//! This module provides the extension system for adding custom tags, filters, and tests
//! to Jinja templates. Extensions allow you to extend the template engine's functionality
//! without modifying the core implementation.
//!
//! # Built-in Extensions
//!
//! | Extension | Tag | Description |
//! |-----------|-----|-------------|
//! | `DoExtension` | `{% do %}` | Execute expression without output |
//! | `DebugExtension` | `{% debug %}` | Output debugging information |
//! | `LoopControlExtension` | `{% break %}`, `{% continue %}` | Loop control statements |
//!
//! # Creating Custom Extensions
//!
//! Extensions can provide:
//! - **Custom Tags**: New template tags (e.g., `{% mytag %}`)
//! - **Custom Filters**: New filters (e.g., `{{ value | myfilter }}`)
//! - **Custom Tests**: New tests (e.g., `{% if value is mytest %}`)
//!
//! ```zig
//! var ext = try jinja.extensions.Extension.init(allocator, "myextension");
//! defer ext.deinit();
//!
//! // Add custom tag
//! try ext.addTag("mytag");
//!
//! // Add custom filter
//! try ext.addFilter("myfilter", myFilterFn);
//!
//! // Add custom test
//! try ext.addTest("mytest", myTestFn);
//!
//! // Register with environment
//! try env.addExtension(&ext);
//! ```
//!
//! # Extension Priority
//!
//! Extensions are processed in order of priority (lower number = higher priority).
//! Default priority is 100. Use lower values for extensions that should run first:
//!
//! ```zig
//! ext.priority = 50; // Higher priority than default
//! ```
//!
//! # Extension Registry
//!
//! The `ExtensionRegistry` manages all registered extensions and provides:
//! - Tag lookup by name
//! - Filter/test lookup from all extensions
//! - Template source preprocessing
//! - Token stream filtering
//!
//! # Built-in Extension Usage
//!
//! ```jinja
//! {# DoExtension - execute expression without output #}
//! {% do items.append(new_item) %}
//!
//! {# DebugExtension - output debug info #}
//! {% debug %}
//!
//! {# LoopControlExtension - loop control #}
//! {% for item in items %}
//!     {% if item.skip %}{% continue %}{% endif %}
//!     {% if item.done %}{% break %}{% endif %}
//!     {{ item.name }}
//! {% endfor %}
//! ```

const std = @import("std");
const nodes = @import("nodes.zig");
const parser = @import("parser.zig");
const filters = @import("filters.zig");
const tests = @import("tests.zig");
const owned_registry = @import("owned_registry.zig");
const lexer = @import("lexer.zig");

/// Extension interface for custom tags, filters, and tests.
pub const Extension = struct {
    /// Allocator the name, tags, and registry entries are drawn from.
    allocator: std.mem.Allocator,
    /// Identifier, e.g. `jinja2.ext.do`; owned.
    name: []const u8,
    /// Environment this extension is bound to, or null when unbound.
    environment: ?*anyopaque,

    /// Tags that this extension handles; each owned.
    tags: std.ArrayList([]const u8),

    /// Custom filters provided by this extension; keys and filters owned.
    filters: std.StringHashMap(*filters.Filter),

    /// Custom tests provided by this extension; keys and tests owned.
    tests: std.StringHashMap(*tests.Test),

    /// Extension priority (lower = higher priority, default 100).
    priority: u32,

    const Self = @This();

    /// Initialize a new extension with no tags, filters, or tests, at priority 100.
    ///
    /// - `allocator`: Allocator the extension's storage is drawn from.
    /// - `name`: Identifier; copied.
    /// - Returns: The extension, owned by the caller and freed with `deinit`; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, name: []const u8) !Self {
        return Self{
            .allocator = allocator,
            .name = try allocator.dupe(u8, name),
            .environment = null,
            .tags = std.ArrayList([]const u8).empty,
            .filters = std.StringHashMap(*filters.Filter).init(allocator),
            .tests = std.StringHashMap(*tests.Test).init(allocator),
            .priority = 100, // Default priority
        };
    }

    /// Bind extension to an environment: a copy of this extension carrying `env`.
    ///
    /// Tags and filter/test keys are copied; the filter and test definitions
    /// themselves are shared with this extension, not copied.
    ///
    /// - `env`: Environment pointer to bind to; any single-item pointer.
    /// - Returns: The bound copy, owned by the caller; fails only on allocation.
    pub fn bind(self: *Self, env: anytype) !Self {
        var bound = try Self.init(self.allocator, self.name);
        bound.environment = @ptrCast(env);
        bound.priority = self.priority;

        // Copy tags
        for (self.tags.items) |tag| {
            try bound.tags.append(self.allocator, try self.allocator.dupe(u8, tag));
        }

        // Copy filters
        var filter_iter = self.filters.iterator();
        while (filter_iter.next()) |entry| {
            const name_copy = try self.allocator.dupe(u8, entry.key_ptr.*);
            try bound.filters.put(name_copy, entry.value_ptr.*);
        }

        // Copy tests
        var test_iter = self.tests.iterator();
        while (test_iter.next()) |entry| {
            const name_copy = try self.allocator.dupe(u8, entry.key_ptr.*);
            try bound.tests.put(name_copy, entry.value_ptr.*);
        }

        return bound;
    }

    /// Preprocess source before lexing.
    ///
    /// Extensions can override this to modify source code; the default returns it unchanged.
    ///
    /// - `source`: Template source; borrowed.
    /// - `name`: Template name, if any; unused by the default.
    /// - `filename`: Template file name, if any; unused by the default.
    /// - Returns: A copy of the processed source, owned by the caller and drawn from the extension's allocator.
    pub fn preprocess(self: *Self, source: []const u8, name: ?[]const u8, filename: ?[]const u8) ![]const u8 {
        _ = name;
        _ = filename;
        // Default implementation - return source unchanged
        return try self.allocator.dupe(u8, source);
    }

    /// Filter token stream after lexing.
    ///
    /// Extensions can override this to modify, insert, or remove tokens; the default
    /// returns a new stream over the same tokens.
    ///
    /// - `stream`: Stream to filter; its tokens are shared, not copied.
    /// - Returns: The filtered stream.
    pub fn filterStream(self: *Self, stream: *lexer.TokenStream) !lexer.TokenStream {
        _ = self;
        // Default implementation - return stream unchanged
        // Create a new stream with the same tokens
        return lexer.TokenStream.init(stream.tokens);
    }

    /// Deinitialize the extension, freeing its name, tags, filters, and tests.
    pub fn deinit(self: *Self) void {
        self.allocator.free(self.name);

        for (self.tags.items) |tag| {
            self.allocator.free(tag);
        }
        self.tags.deinit(self.allocator);

        var filter_iter = self.filters.iterator();
        while (filter_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.filters.deinit();

        var test_iter = self.tests.iterator();
        while (test_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.tests.deinit();
    }

    /// Add a tag that this extension handles.
    ///
    /// - `tag`: Tag name as written after `{%`; copied.
    /// - Returns: Nothing; fails with `error.OutOfMemory` when the copy or the append cannot allocate.
    pub fn addTag(self: *Self, tag: []const u8) !void {
        const tag_copy = try self.allocator.dupe(u8, tag);
        try self.tags.append(self.allocator, tag_copy);
    }

    /// Add a custom filter, replacing any of the same name.
    ///
    /// - `name`: Filter name; copied.
    /// - `filter_func`: Implementation.
    /// - Returns: Nothing; fails with `error.OutOfMemory`, keeping any previous entry, when it cannot allocate.
    pub fn addFilter(self: *Self, name: []const u8, filter_func: filters.FilterFn) !void {
        try owned_registry.putNamed(filters.Filter, self.allocator, &self.filters, name, filters.Filter.init("", filter_func));
    }

    /// Add a custom test, replacing any of the same name.
    ///
    /// - `name`: Test name; copied.
    /// - `test_func`: Implementation.
    /// - Returns: Nothing; fails with `error.OutOfMemory`, keeping any previous entry, when it cannot allocate.
    pub fn addTest(self: *Self, name: []const u8, test_func: tests.TestFn) !void {
        try owned_registry.putNamed(tests.Test, self.allocator, &self.tests, name, tests.Test.init("", test_func));
    }

    /// Parse a custom tag (to be implemented by extensions).
    ///
    /// The default handles nothing.
    ///
    /// - `pars`: Parser positioned at the tag.
    /// - `tag`: Tag name being parsed.
    /// - Returns: A statement node or null if this extension doesn't handle the tag.
    pub fn parseTag(self: *Self, pars: *parser.Parser, tag: []const u8) !?*nodes.Stmt {
        _ = self;
        _ = pars;
        _ = tag;
        // Default implementation - extensions should override
        return null;
    }

    /// Return an attribute node for the current extension.
    ///
    /// This is useful to pass constants on extensions to generated template code.
    /// Matches Python's Extension.attr() method.
    ///
    /// - `attr_name`: Attribute name; copied into the node.
    /// - `lineno`: Source line for the node; null means 0.
    /// - Returns: The node, owned by the caller; its identifier borrows this extension's name.
    pub fn attr(self: *const Self, attr_name: []const u8, lineno: ?usize) !*nodes.ExtensionAttribute {
        const ext_attr = try self.allocator.create(nodes.ExtensionAttribute);
        ext_attr.* = nodes.ExtensionAttribute{
            .base = nodes.Node{
                .lineno = lineno orelse 0,
                .filename = null,
                .environment = self.environment,
            },
            .identifier = self.name,
            .name = try self.allocator.dupe(u8, attr_name),
        };
        return ext_attr;
    }

    /// Call a method of the extension: an expression calling `attr(method_name)`.
    ///
    /// This is a shortcut for attr() + Call node.
    /// Matches Python's Extension.call_method() method.
    ///
    /// - `method_name`: Method name; copied into the attribute node.
    /// - `args`: Positional argument expressions, ownership passing to the node; null means none.
    /// - `lineno`: Source line for the nodes; null means 0.
    /// - Returns: The call expression, owned by the caller.
    pub fn callMethod(self: *const Self, method_name: []const u8, args: ?std.ArrayList(nodes.Expression), lineno: ?usize) !nodes.Expression {
        // Create extension attribute reference
        const ext_attr = try self.attr(method_name, lineno);

        // Create call expression
        const call_expr = try self.allocator.create(nodes.CallExpr);
        call_expr.* = nodes.CallExpr{
            .base = nodes.Node{
                .lineno = lineno orelse 0,
                .filename = null,
                .environment = self.environment,
            },
            .func = nodes.Expression{ .extension_attribute = ext_attr },
            .args = args orelse std.ArrayList(nodes.Expression).empty,
            .kwargs = std.StringHashMap(nodes.Expression).init(self.allocator),
            .dyn_args = null,
            .dyn_kwargs = null,
        };

        return nodes.Expression{ .call_expr = call_expr };
    }
};

/// Extension registry for managing extensions, in priority order.
pub const ExtensionRegistry = struct {
    /// Registered extensions, sorted by priority; owned, destroyed by `deinit`.
    extensions: std.ArrayList(*Extension),
    /// Allocator the list is drawn from, and that `deinit` destroys extensions with.
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Initialize a new, empty extension registry.
    ///
    /// - `allocator`: Allocator the list is drawn from.
    /// - Returns: The registry; free it with `deinit`.
    pub fn init(allocator: std.mem.Allocator) Self {
        return Self{
            .extensions = std.ArrayList(*Extension).empty,
            .allocator = allocator,
        };
    }

    /// Deinitialize the registry, deinitializing and destroying every registered extension.
    pub fn deinit(self: *Self) void {
        for (self.extensions.items) |ext| {
            ext.deinit();
            self.allocator.destroy(ext);
        }
        self.extensions.deinit(self.allocator);
    }

    /// Register an extension, keeping the list sorted by priority.
    ///
    /// - `extension`: Heap-allocated with this registry's allocator; ownership passes to the registry.
    /// - Returns: Nothing; fails with `error.OutOfMemory` when the list cannot grow, leaving ownership with the caller.
    pub fn register(self: *Self, extension: *Extension) !void {
        try self.extensions.append(self.allocator, extension);
        // Sort by priority (lower priority = higher priority)
        std.mem.sort(*Extension, self.extensions.items, {}, comparePriority);
    }

    /// Compare extensions by priority
    fn comparePriority(_: void, a: *Extension, b: *Extension) bool {
        return a.priority < b.priority;
    }

    /// Get an extension by name.
    ///
    /// - `name`: Extension identifier, e.g. `jinja2.ext.do`.
    /// - Returns: The first match in priority order, borrowed, or null.
    pub fn get(self: *Self, name: []const u8) ?*Extension {
        for (self.extensions.items) |ext| {
            if (std.mem.eql(u8, ext.name, name)) {
                return ext;
            }
        }
        return null;
    }

    /// Get all extensions sorted by priority.
    ///
    /// - Returns: The registry's own slice, borrowed; invalidated by `register`.
    pub fn iterExtensions(self: *const Self) []*Extension {
        return self.extensions.items;
    }

    /// Preprocess source with all extensions (in priority order).
    ///
    /// - `source`: Template source; borrowed.
    /// - `name`: Template name, if any, passed to each extension.
    /// - `filename`: Template file name, if any, passed to each extension.
    /// - Returns: The processed source, owned by the caller and drawn from the registry's allocator.
    pub fn preprocess(self: *Self, source: []const u8, name: ?[]const u8, filename: ?[]const u8) ![]const u8 {
        var current_source = try self.allocator.dupe(u8, source);
        errdefer self.allocator.free(current_source);

        // Apply preprocessing from each extension in priority order
        for (self.extensions.items) |ext| {
            const new_source_const = try ext.preprocess(current_source, name, filename);
            if (!std.mem.eql(u8, current_source, source)) {
                // Free previous source if it was modified
                self.allocator.free(current_source);
            }
            // Duplicate the const slice to get a mutable one
            current_source = try self.allocator.dupe(u8, new_source_const);
        }

        return current_source;
    }

    /// Filter token stream with all extensions (in priority order).
    ///
    /// - `stream`: Stream to filter.
    /// - Returns: The stream after every extension has filtered it.
    pub fn filterStream(self: *Self, stream: *lexer.TokenStream) !lexer.TokenStream {
        var current_stream = stream.*;

        // Apply filter_stream from each extension in priority order
        for (self.extensions.items) |ext| {
            current_stream = try ext.filterStream(&current_stream);
        }

        return current_stream;
    }

    /// Check if a tag is handled by any extension.
    ///
    /// - `tag`: Tag name.
    /// - Returns: Whether any registered extension lists `tag`.
    pub fn handlesTag(self: *Self, tag: []const u8) bool {
        for (self.extensions.items) |ext| {
            for (ext.tags.items) |ext_tag| {
                if (std.mem.eql(u8, ext_tag, tag)) {
                    return true;
                }
            }
        }
        return false;
    }

    /// Parse a tag using extensions (check in priority order).
    ///
    /// - `pars`: Parser positioned at the tag.
    /// - `tag`: Tag name.
    /// - Returns: The first statement an extension listing `tag` produces, or null when none does.
    pub fn parseTag(self: *Self, pars: *parser.Parser, tag: []const u8) !?*nodes.Stmt {
        for (self.extensions.items) |ext| {
            for (ext.tags.items) |ext_tag| {
                if (std.mem.eql(u8, ext_tag, tag)) {
                    if (try ext.parseTag(pars, tag)) |stmt| {
                        return stmt;
                    }
                }
            }
        }
        return null;
    }
};

// ============================================================================
// Built-in Extensions
// ============================================================================

/// Expression Statement Extension (do extension).
///
/// Adds a `do` tag to Jinja that evaluates an expression without outputting the result.
/// This is useful for calling functions/methods for their side effects.
///
/// Example:
///   {% do items.append('item') %}
///   {% do counter.increment() %}
///
/// Matches Python's jinja2.ext.ExprStmtExtension (aliased as `do`)
pub const DoExtension = struct {
    /// The underlying extension, registering the `do` tag.
    extension: Extension,

    const Self = @This();

    /// Initialize the do extension.
    ///
    /// - `allocator`: Allocator the extension's storage is drawn from.
    /// - Returns: The extension, owned by the caller and freed with `deinit`; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator) !Self {
        var ext = try Extension.init(allocator, "jinja2.ext.do");
        try ext.addTag("do");

        return Self{
            .extension = ext,
        };
    }

    /// Get the underlying extension.
    ///
    /// - Returns: A pointer into this struct, valid while it lives and stays put.
    pub fn getExtension(self: *Self) *Extension {
        return &self.extension;
    }

    /// Deinitialize the extension.
    pub fn deinit(self: *Self) void {
        self.extension.deinit();
    }
};

/// Debug Extension: a `{% debug %}` tag that dumps the available variables, filters, and tests.
///
/// Example:
///   <pre>{% debug %}</pre>
///
/// Output format:
///   {'context': {...}, 'filters': [...], 'tests': [...]}
///
/// Matches Python's jinja2.ext.DebugExtension (aliased as `debug`)
pub const DebugExtension = struct {
    /// The underlying extension, registering the `debug` tag.
    extension: Extension,

    const Self = @This();

    /// Initialize the debug extension.
    ///
    /// - `allocator`: Allocator the extension's storage is drawn from.
    /// - Returns: The extension, owned by the caller and freed with `deinit`; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator) !Self {
        var ext = try Extension.init(allocator, "jinja2.ext.debug");
        try ext.addTag("debug");

        return Self{
            .extension = ext,
        };
    }

    /// Get the underlying extension.
    ///
    /// - Returns: A pointer into this struct, valid while it lives and stays put.
    pub fn getExtension(self: *Self) *Extension {
        return &self.extension;
    }

    /// Deinitialize the extension.
    pub fn deinit(self: *Self) void {
        self.extension.deinit();
    }
};

/// Loop Control Extension.
///
/// Adds break and continue support to template loops.
/// Note: Break and continue are built into the parser, this extension is for compatibility
///
/// Example:
///   {% for item in items %}
///     {% if item.skip %}{% continue %}{% endif %}
///     {% if item.stop %}{% break %}{% endif %}
///     {{ item }}
///   {% endfor %}
///
/// Matches Python's jinja2.ext.LoopControlExtension (aliased as `loopcontrols`)
pub const LoopControlExtension = struct {
    /// The underlying extension, registering the `break` and `continue` tags.
    extension: Extension,

    const Self = @This();

    /// Initialize the loop control extension.
    ///
    /// - `allocator`: Allocator the extension's storage is drawn from.
    /// - Returns: The extension, owned by the caller and freed with `deinit`; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator) !Self {
        var ext = try Extension.init(allocator, "jinja2.ext.loopcontrols");
        // break and continue are handled by the parser directly
        // but we register the tags for compatibility
        try ext.addTag("break");
        try ext.addTag("continue");

        return Self{
            .extension = ext,
        };
    }

    /// Get the underlying extension.
    ///
    /// - Returns: A pointer into this struct, valid while it lives and stays put.
    pub fn getExtension(self: *Self) *Extension {
        return &self.extension;
    }

    /// Deinitialize the extension.
    pub fn deinit(self: *Self) void {
        self.extension.deinit();
    }
};
