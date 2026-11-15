//! Abstract Syntax Tree (AST) Nodes
//!
//! This module defines the AST node types for parsed Jinja templates. The AST is produced
//! by the parser and consumed by the compiler/visitor for template rendering.
//!
//! # Node Hierarchy
//!
//! ```
//! Node (base)
//! ├── Template (root)
//! ├── Stmt (statements)
//! │   ├── Output        - {{ expression }}
//! │   ├── For           - {% for ... %}
//! │   ├── If            - {% if ... %}
//! │   ├── Block         - {% block ... %}
//! │   ├── Extends       - {% extends ... %}
//! │   ├── Include       - {% include ... %}
//! │   ├── Import        - {% import ... %}
//! │   ├── Macro         - {% macro ... %}
//! │   ├── Call          - {% call ... %}
//! │   ├── Set           - {% set ... %}
//! │   ├── With          - {% with ... %}
//! │   ├── FilterBlock   - {% filter ... %}
//! │   ├── Autoescape    - {% autoescape ... %}
//! │   ├── ExprStmt      - {% do ... %}
//! │   ├── DebugStmt     - {% debug %}
//! │   └── Comment       - {# ... #}
//! └── Expr (expressions)
//!     ├── Name          - variable
//!     ├── StringLiteral - "string"
//!     ├── IntegerLiteral - 42
//!     ├── FloatLiteral  - 3.14
//!     ├── BooleanLiteral - true/false
//!     ├── ListLiteral   - [1, 2, 3]
//!     ├── DictLiteral   - {"key": "value"}
//!     ├── BinExpr       - a + b
//!     ├── UnaryExpr     - -x, not x
//!     ├── CondExpr      - a if b else c
//!     ├── GetAttr       - obj.attr
//!     ├── GetItem       - obj[key]
//!     ├── CallExpr      - func(args)
//!     ├── FilterExpr    - value | filter
//!     ├── TestExpr      - value is test
//!     └── Concat        - "a" ~ "b"
//! ```
//!
//! # Node Location
//!
//! All nodes store location information (`lineno`, `filename`) for error reporting:
//!
//! ```zig
//! const node = expr.base;
//! std.debug.print("Error at {s}:{d}\n", .{
//!     node.filename orelse "<unknown>",
//!     node.lineno,
//! });
//! ```
//!
//! # Ownership Rules
//!
//! This module uses clear ownership semantics for memory management:
//!
//! ## 1. Template nodes own their child statements and expressions
//!
//! When a Template is deinitialized, it recursively frees all child nodes:
//!
//! ```zig
//! // Template owns all children - single deinit cleans everything
//! template.deinit(allocator);
//! allocator.destroy(template);
//! ```
//!
//! ## 2. Parent template references are NOT owned by child templates
//!
//! When using `{% extends %}`, the child template holds a reference to the parent,
//! but does NOT own it. The parent template must be freed separately:
//!
//! ```zig
//! // Parent is managed by the Environment's template cache
//! // Child template.parent_template is a borrowed reference
//! child_template.deinit(allocator);  // Does NOT free parent
//! ```
//!
//! ## 3. Environment references are borrowed, not owned
//!
//! Nodes store an opaque environment pointer for filter/test lookup during evaluation.
//! This is a borrowed reference - nodes never free the Environment.
//!
//! ## 4. String ownership
//!
//! String fields in nodes (names, content, etc.) are owned and duplicated at creation.
//! They are freed when the node is deinitialized.
//!
//! ## 5. Deinitialization pattern
//!
//! Always use `deinit()` followed by `destroy()`:
//!
//! ```zig
//! const template = try parser.parse();
//! defer {
//!     template.deinit(allocator);
//!     allocator.destroy(template);
//! }
//! ```
//!
//! # Memory Management
//!
//! Nodes own their children and must be deinitialized:
//!
//! ```zig
//! const template = try parser.parse();
//! defer {
//!     template.deinit(allocator);
//!     allocator.destroy(template);
//! }
//! ```

const std = @import("std");
const value_mod = @import("value.zig");
const exceptions = @import("exceptions.zig");
const semantics = @import("semantics.zig");

/// Error set for expression evaluation that combines allocator and template errors
pub const EvalError = std.mem.Allocator.Error || exceptions.TemplateError || value_mod.CallError || error{ NotImplemented, Overflow, InvalidCharacter };

// AST node definitions for Jinja templates
// This file defines the abstract syntax tree structure matching Jinja2
//
// Organization:
// 1. Base types (Node, Stmt, Expr)
// 2. Template (root node)
// 3. Statements (Output, Block, For, If, CommentStmt, etc.)
// 4. Expressions (Name, Literals, BinExpr, UnaryExpr, FilterExpr, Expression union)

// ============================================================================
// Base Types
// ============================================================================

/// Base node type that all AST nodes inherit from
pub const Node = struct {
    /// Line number where this node appears in the source
    lineno: usize,
    /// Filename where this node appears (if available)
    filename: ?[]const u8,
    /// Environment reference (set during parsing)
    environment: ?*anyopaque,

    const Self = @This();

    /// Deinitialize the node and free any allocated memory.
    ///
    /// The base node owns nothing, so this does nothing; the concrete node types free
    /// their own fields.
    ///
    /// - `allocator`: Unused.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
        // Base implementation - subclasses will override
    }
};

/// Statement type tag for type-safe dispatch
pub const StmtTag = enum {
    output,
    for_loop,
    if_stmt,
    block,
    extends,
    include,
    import,
    from_import,
    macro,
    call,
    call_block,
    set,
    with,
    filter_block,
    autoescape,
    comment,
    continue_stmt,
    break_stmt,
    /// Expression statement ({% do expr %}) - evaluates expression without output
    expr_stmt,
    /// Debug statement ({% debug %}) - outputs debug information
    debug_stmt,
};

/// Base type for all statements
pub const Stmt = struct {
    /// Source position.
    base: Node,
    /// Tag identifying the statement type for safe dispatch
    tag: StmtTag,

    const Self = @This();

    /// Deinitializes the header alone, which owns nothing.
    ///
    /// Use `deinitStmt` to free a statement through its concrete type.
    ///
    /// - `allocator`: Unused.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.base.deinit(allocator);
    }
};

/// Deinitializes and destroys a statement through its concrete type, chosen by tag.
///
/// Use this instead of directly calling stmt.deinit() when you have a *Stmt.
///
/// - `stmt`: Statement to free; it must have been created with `allocator`, and is
///   invalid afterwards.
/// - `allocator`: Allocator the statement was built with.
pub fn deinitStmt(stmt: *Stmt, allocator: std.mem.Allocator) void {
    switch (stmt.tag) {
        .output => {
            const output: *Output = @ptrCast(@alignCast(stmt));
            output.deinit(allocator);
            allocator.destroy(output);
        },
        .for_loop => {
            const for_loop: *For = @ptrCast(@alignCast(stmt));
            for_loop.deinit(allocator);
            allocator.destroy(for_loop);
        },
        .if_stmt => {
            const if_stmt: *If = @ptrCast(@alignCast(stmt));
            if_stmt.deinit(allocator);
            allocator.destroy(if_stmt);
        },
        .block => {
            const block: *Block = @ptrCast(@alignCast(stmt));
            block.deinit(allocator);
            allocator.destroy(block);
        },
        .extends => {
            const extends: *Extends = @ptrCast(@alignCast(stmt));
            extends.deinit(allocator);
            allocator.destroy(extends);
        },
        .include => {
            const include: *Include = @ptrCast(@alignCast(stmt));
            include.deinit(allocator);
            allocator.destroy(include);
        },
        .import => {
            const import_stmt: *Import = @ptrCast(@alignCast(stmt));
            import_stmt.deinit(allocator);
            allocator.destroy(import_stmt);
        },
        .from_import => {
            const from_import: *FromImport = @ptrCast(@alignCast(stmt));
            from_import.deinit(allocator);
            allocator.destroy(from_import);
        },
        .macro => {
            const macro: *Macro = @ptrCast(@alignCast(stmt));
            macro.deinit(allocator);
            allocator.destroy(macro);
        },
        .call => {
            const call: *Call = @ptrCast(@alignCast(stmt));
            call.deinit(allocator);
            allocator.destroy(call);
        },
        .filter_block => {
            const filter_block: *FilterBlock = @ptrCast(@alignCast(stmt));
            filter_block.deinit(allocator);
            allocator.destroy(filter_block);
        },
        .set => {
            const set: *Set = @ptrCast(@alignCast(stmt));
            set.deinit(allocator);
            allocator.destroy(set);
        },
        .with => {
            const with: *With = @ptrCast(@alignCast(stmt));
            with.deinit(allocator);
            allocator.destroy(with);
        },
        .autoescape => {
            const autoescape: *Autoescape = @ptrCast(@alignCast(stmt));
            autoescape.deinit(allocator);
            allocator.destroy(autoescape);
        },
        .comment => {
            const comment: *CommentStmt = @ptrCast(@alignCast(stmt));
            comment.deinit(allocator);
            allocator.destroy(comment);
        },
        .continue_stmt => {
            const continue_stmt: *ContinueStmt = @ptrCast(@alignCast(stmt));
            continue_stmt.deinit(allocator);
            allocator.destroy(continue_stmt);
        },
        .break_stmt => {
            const break_stmt: *BreakStmt = @ptrCast(@alignCast(stmt));
            break_stmt.deinit(allocator);
            allocator.destroy(break_stmt);
        },
        .expr_stmt => {
            const expr_stmt: *ExprStmt = @ptrCast(@alignCast(stmt));
            expr_stmt.deinit(allocator);
            allocator.destroy(expr_stmt);
        },
        .debug_stmt => {
            const debug_stmt: *DebugStmt = @ptrCast(@alignCast(stmt));
            debug_stmt.deinit(allocator);
            allocator.destroy(debug_stmt);
        },
        .call_block => {
            const call_block: *CallBlock = @ptrCast(@alignCast(stmt));
            call_block.deinit(allocator);
            allocator.destroy(call_block);
        },
    }
}

/// Base type for all expressions
pub const Expr = struct {
    /// Source position.
    base: Node,

    const Self = @This();

    /// Deinitializes the header alone, which owns nothing.
    ///
    /// - `allocator`: Unused.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.base.deinit(allocator);
    }
};

// ============================================================================
// Template (Root Node)
// ============================================================================

/// Template node - the root of the AST
pub const Template = struct {
    /// Source position.
    base: Node,
    /// List of statements in the template body
    body: std.ArrayList(*Stmt),
    /// Map of block definitions
    blocks: std.StringHashMap(*Block),
    /// Name of the template
    name: ?[]const u8,
    /// Parent template (if extends)
    parent: ?*Template,

    /// Creates an empty template.
    ///
    /// - `allocator`: Allocator the block map is drawn from.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The template, with an empty body and no blocks, name or parent.
    pub fn init(allocator: std.mem.Allocator, lineno: usize, filename: ?[]const u8) Template {
        return Template{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .body = std.ArrayList(*Stmt).empty,
            .blocks = std.StringHashMap(*Block).init(allocator),
            .name = null,
            .parent = null,
        };
    }

    /// Frees the body's statements, the block map with its keys, and the name.
    ///
    /// Block nodes are freed as part of the body, not through the map. `parent` is
    /// borrowed and left alone. The template itself is the caller's to destroy.
    ///
    /// - `allocator`: Allocator the template was built with.
    pub fn deinit(self: *Template, allocator: std.mem.Allocator) void {
        for (self.body.items) |stmt| {
            // Use type-safe dispatch based on tag
            // All statements are heap-allocated and need both deinit() and destroy()
            switch (stmt.tag) {
                .autoescape => {
                    const autoescape_stmt: *Autoescape = @ptrCast(@alignCast(stmt));
                    autoescape_stmt.deinit(allocator);
                    allocator.destroy(autoescape_stmt);
                },
                .output => {
                    const output: *Output = @ptrCast(@alignCast(stmt));
                    output.deinit(allocator);
                    allocator.destroy(output);
                },
                .block => {
                    const block: *Block = @ptrCast(@alignCast(stmt));
                    block.deinit(allocator);
                    allocator.destroy(block);
                },
                .extends => {
                    const extends: *Extends = @ptrCast(@alignCast(stmt));
                    extends.deinit(allocator);
                    allocator.destroy(extends);
                },
                .include => {
                    const include: *Include = @ptrCast(@alignCast(stmt));
                    include.deinit(allocator);
                    allocator.destroy(include);
                },
                .import => {
                    const import_stmt: *Import = @ptrCast(@alignCast(stmt));
                    import_stmt.deinit(allocator);
                    allocator.destroy(import_stmt);
                },
                .from_import => {
                    const from_import: *FromImport = @ptrCast(@alignCast(stmt));
                    from_import.deinit(allocator);
                    allocator.destroy(from_import);
                },
                .for_loop => {
                    const for_loop: *For = @ptrCast(@alignCast(stmt));
                    for_loop.deinit(allocator);
                    allocator.destroy(for_loop);
                },
                .if_stmt => {
                    const if_stmt: *If = @ptrCast(@alignCast(stmt));
                    if_stmt.deinit(allocator);
                    allocator.destroy(if_stmt);
                },
                .comment => {
                    const comment: *CommentStmt = @ptrCast(@alignCast(stmt));
                    comment.deinit(allocator);
                    allocator.destroy(comment);
                },
                .continue_stmt => {
                    const continue_stmt: *ContinueStmt = @ptrCast(@alignCast(stmt));
                    continue_stmt.deinit(allocator);
                    allocator.destroy(continue_stmt);
                },
                .break_stmt => {
                    const break_stmt: *BreakStmt = @ptrCast(@alignCast(stmt));
                    break_stmt.deinit(allocator);
                    allocator.destroy(break_stmt);
                },
                .expr_stmt => {
                    const expr_stmt: *ExprStmt = @ptrCast(@alignCast(stmt));
                    expr_stmt.deinit(allocator);
                    allocator.destroy(expr_stmt);
                },
                .debug_stmt => {
                    const debug_stmt: *DebugStmt = @ptrCast(@alignCast(stmt));
                    debug_stmt.deinit(allocator);
                    allocator.destroy(debug_stmt);
                },
                .macro => {
                    const macro: *Macro = @ptrCast(@alignCast(stmt));
                    macro.deinit(allocator);
                    allocator.destroy(macro);
                },
                .call => {
                    const call: *Call = @ptrCast(@alignCast(stmt));
                    call.deinit(allocator);
                    allocator.destroy(call);
                },
                .call_block => {
                    const call_block: *CallBlock = @ptrCast(@alignCast(stmt));
                    call_block.deinit(allocator);
                    allocator.destroy(call_block);
                },
                .set => {
                    const set: *Set = @ptrCast(@alignCast(stmt));
                    set.deinit(allocator);
                    allocator.destroy(set);
                },
                .with => {
                    const with: *With = @ptrCast(@alignCast(stmt));
                    with.deinit(allocator);
                    allocator.destroy(with);
                },
                .filter_block => {
                    const filter_block: *FilterBlock = @ptrCast(@alignCast(stmt));
                    filter_block.deinit(allocator);
                    allocator.destroy(filter_block);
                },
            }
        }
        self.body.deinit(allocator);
        // Free block map keys (the Block nodes themselves are already freed as part of body)
        var block_iter = self.blocks.iterator();
        while (block_iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
        }
        self.blocks.deinit();
        if (self.name) |name| {
            allocator.free(name);
        }
        // Parent template is a borrowed reference (not owned) - see Ownership Rules in module docs
    }
};

// ============================================================================
// Statements
// ============================================================================

/// Output statement - renders expressions (also used for plain text)
pub const Output = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// Content to output (for plain text) or expressions to render
    content: []const u8,
    /// Expressions to output (if any)
    nodes: std.ArrayList(Expression),

    const Self = @This();

    /// Creates an output node for literal template text.
    ///
    /// - `allocator`: Allocator `content` is copied into.
    /// - `content`: Text to emit; copied.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node, owning its copy of `content`; fails only on allocation.
    pub fn initPlainText(allocator: std.mem.Allocator, content: []const u8, lineno: usize, filename: ?[]const u8) !Self {
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .output,
            },
            .content = try allocator.dupe(u8, content),
            .nodes = std.ArrayList(Expression).empty,
        };
    }

    /// Creates an output node for `{{ }}` expressions, with an empty expression list.
    ///
    /// - `allocator`: Unused; kept so node constructors share one shape.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node, with no content and no expressions.
    pub fn initExpression(allocator: std.mem.Allocator, lineno: usize, filename: ?[]const u8) Self {
        _ = allocator;
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .output,
            },
            .content = "",
            .nodes = std.ArrayList(Expression).empty,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        if (self.content.len > 0) {
            allocator.free(self.content);
        }
        for (self.nodes.items) |*expr| {
            expr.deinit(allocator);
        }
        self.nodes.deinit(allocator);
        // Self is destroyed by the caller after deinit returns - standard Zig pattern
    }

    /// Evaluate the output node.
    ///
    /// Context is required for variable resolution in expressions. With no
    /// expressions the node renders its plain text; otherwise it renders each
    /// expression's string form, concatenated, and the text is not included.
    ///
    /// - `ctx`: Render context: anything with `resolve` and `environment`, as
    ///   `Expression.eval` requires.
    /// - `allocator`: Allocator the result and intermediate values are drawn from.
    /// - Returns: String representation of the output, owned by the caller.
    pub fn eval(self: *const Self, ctx: anytype, allocator: std.mem.Allocator) ![]const u8 {
        if (self.nodes.items.len == 0) {
            // Plain text output
            return try allocator.dupe(u8, self.content);
        }

        // Expression output - evaluate each expression and convert to string
        var result = std.ArrayList(u8).empty;
        defer result.deinit(allocator);

        for (self.nodes.items) |*expr| {
            var expr_value = try expr.eval(ctx, allocator);
            defer expr_value.deinit(allocator);
            const expr_str = try expr_value.toString(allocator);
            defer allocator.free(expr_str);
            try result.appendSlice(allocator, expr_str);
        }

        return try result.toOwnedSlice(allocator);
    }
};

/// Block statement
pub const Block = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// Block name
    name: []const u8,
    /// Block body statements
    body: std.ArrayList(*Stmt),
    /// Whether this block is required
    required: bool,
    /// Whether this block is scoped
    scoped: bool,

    const Self = @This();

    /// Creates a `{% block %}` node with an empty body, neither required nor scoped.
    ///
    /// - `allocator`: Allocator `name` is copied into.
    /// - `name`: Block name; copied.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node, owning its copy of `name`; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, name: []const u8, lineno: usize, filename: ?[]const u8) !Self {
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .block,
            },
            .name = try allocator.dupe(u8, name),
            .body = std.ArrayList(*Stmt).empty,
            .required = false,
            .scoped = false,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        for (self.body.items) |stmt| {
            deinitStmt(stmt, allocator);
        }
        self.body.deinit(allocator);
        allocator.free(self.name);
    }
};

/// Extends statement
pub const Extends = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// Template name expression
    template: Expression,

    const Self = @This();

    /// Creates an `{% extends %}` node.
    ///
    /// - `allocator`: Unused; kept so node constructors share one shape.
    /// - `template`: Parent template name expression; ownership moves to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(allocator: std.mem.Allocator, template: Expression, lineno: usize, filename: ?[]const u8) Self {
        _ = allocator;
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .extends,
            },
            .template = template,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.template.deinit(allocator);
    }
};

/// Include statement
pub const Include = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// Template name expression
    template: Expression,
    /// Whether to include with context
    with_context: bool,
    /// Whether to ignore missing templates
    ignore_missing: bool,

    const Self = @This();

    /// Creates an `{% include %}` node, with context and not ignoring missing templates.
    ///
    /// - `allocator`: Unused; kept so node constructors share one shape.
    /// - `template`: Included template name expression; ownership moves to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(allocator: std.mem.Allocator, template: Expression, lineno: usize, filename: ?[]const u8) Self {
        _ = allocator;
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .include,
            },
            .template = template,
            .with_context = true,
            .ignore_missing = false,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.template.deinit(allocator);
    }
};

/// Import statement
pub const Import = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// Template name expression
    template: Expression,
    /// Import target name
    target: []const u8,
    /// Whether to import with context
    with_context: bool,

    const Self = @This();

    /// Creates an `{% import ... as target %}` node, without context.
    ///
    /// - `allocator`: Allocator `target` is copied into.
    /// - `template`: Imported template name expression; ownership moves to the node.
    /// - `target`: Name the module is bound to; copied.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, template: Expression, target: []const u8, lineno: usize, filename: ?[]const u8) !Self {
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .import,
            },
            .template = template,
            .target = try allocator.dupe(u8, target),
            .with_context = false,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.template.deinit(allocator);
        allocator.free(self.target);
    }
};

/// From import statement
pub const FromImport = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// Template name expression
    template: Expression,
    /// List of names to import
    imports: std.ArrayList([]const u8),
    /// Whether to import with context
    with_context: bool,

    const Self = @This();

    /// Creates a `{% from ... import %}` node with no names yet, without context.
    ///
    /// - `allocator`: Unused; kept so node constructors share one shape.
    /// - `template`: Imported template name expression; ownership moves to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node. Names appended to `imports` must be owned; `deinit` frees them.
    pub fn init(allocator: std.mem.Allocator, template: Expression, lineno: usize, filename: ?[]const u8) Self {
        _ = allocator;
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .from_import,
            },
            .template = template,
            .imports = std.ArrayList([]const u8).empty,
            .with_context = false,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.template.deinit(allocator);
        for (self.imports.items) |import_name| {
            allocator.free(import_name);
        }
        self.imports.deinit(allocator);
    }
};

/// For loop statement
pub const For = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// Loop variable name
    target: Expression,
    /// Iterable expression
    iter: Expression,
    /// Optional inline loop filter (`for item in items if predicate`).
    test_expr: ?Expression,
    /// Loop body statements
    body: std.ArrayList(*Stmt),
    /// Else clause statements (if any)
    else_body: std.ArrayList(*Stmt),

    const Self = @This();

    /// Creates a `{% for %}` node with empty bodies and no inline filter.
    ///
    /// - `allocator`: Unused; kept so node constructors share one shape.
    /// - `target`: Loop target expression; ownership moves to the node.
    /// - `iter`: Iterable expression; ownership moves to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(allocator: std.mem.Allocator, target: Expression, iter: Expression, lineno: usize, filename: ?[]const u8) Self {
        _ = allocator;
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .for_loop,
            },
            .target = target,
            .iter = iter,
            .test_expr = null,
            .body = std.ArrayList(*Stmt).empty,
            .else_body = std.ArrayList(*Stmt).empty,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.target.deinit(allocator);
        self.iter.deinit(allocator);
        if (self.test_expr) |*test_expr| test_expr.deinit(allocator);
        for (self.body.items) |stmt| {
            deinitStmt(stmt, allocator);
        }
        self.body.deinit(allocator);
        for (self.else_body.items) |stmt| {
            deinitStmt(stmt, allocator);
        }
        self.else_body.deinit(allocator);
    }
};

/// If statement
pub const If = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// Condition expression
    condition: Expression,
    /// If body statements
    body: std.ArrayList(*Stmt),
    /// Elif conditions, parallel to `elif_bodies`.
    elif_conditions: std.ArrayList(Expression),
    /// Elif bodies, one per entry of `elif_conditions`.
    elif_bodies: std.ArrayList(std.ArrayList(*Stmt)),
    /// Else body statements
    else_body: std.ArrayList(*Stmt),

    const Self = @This();

    /// Creates an `{% if %}` node with empty bodies and no `elif`s.
    ///
    /// - `allocator`: Unused; kept so node constructors share one shape.
    /// - `condition`: Condition expression; ownership moves to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(allocator: std.mem.Allocator, condition: Expression, lineno: usize, filename: ?[]const u8) Self {
        _ = allocator;
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .if_stmt,
            },
            .condition = condition,
            .body = std.ArrayList(*Stmt).empty,
            .elif_conditions = std.ArrayList(Expression).empty,
            .elif_bodies = std.ArrayList(std.ArrayList(*Stmt)).empty,
            .else_body = std.ArrayList(*Stmt).empty,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.condition.deinit(allocator);
        for (self.body.items) |stmt| {
            deinitStmt(stmt, allocator);
        }
        self.body.deinit(allocator);
        for (self.elif_conditions.items) |*expr| {
            expr.deinit(allocator);
        }
        self.elif_conditions.deinit(allocator);
        for (self.elif_bodies.items) |*body| {
            for (body.items) |stmt| {
                deinitStmt(stmt, allocator);
            }
            body.deinit(allocator);
        }
        self.elif_bodies.deinit(allocator);
        for (self.else_body.items) |stmt| {
            deinitStmt(stmt, allocator);
        }
        self.else_body.deinit(allocator);
    }
};

/// Comment statement - ignored during rendering
pub const CommentStmt = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,

    const Self = @This();

    /// Creates a comment node.
    ///
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(lineno: usize, filename: ?[]const u8) Self {
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .comment,
            },
        };
    }

    /// Does nothing: the node owns no memory. Present so every node tears down the
    /// same way.
    ///
    /// - `allocator`: Unused.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }

    /// Evaluate the comment (returns empty string).
    ///
    /// - `allocator`: Unused.
    /// - Returns: An empty static string; freeing it is a no-op.
    pub fn eval(self: *const Self, allocator: std.mem.Allocator) ![]const u8 {
        _ = self;
        _ = allocator;
        return "";
    }
};

/// Continue statement (for loops)
pub const ContinueStmt = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,

    const Self = @This();

    /// Creates a `{% continue %}` node.
    ///
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(lineno: usize, filename: ?[]const u8) Self {
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .continue_stmt,
            },
        };
    }

    /// Does nothing: the node owns no memory. Present so every node tears down the
    /// same way.
    ///
    /// - `allocator`: Unused.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }
};

/// Break statement (for loops)
pub const BreakStmt = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,

    const Self = @This();

    /// Creates a `{% break %}` node.
    ///
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(lineno: usize, filename: ?[]const u8) Self {
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .break_stmt,
            },
        };
    }

    /// Does nothing: the node owns no memory. Present so every node tears down the
    /// same way.
    ///
    /// - `allocator`: Unused.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }
};

/// Expression statement - evaluates expression without producing output
/// This is used by the `do` extension: {% do expr %}
/// Matches Python's jinja2.nodes.ExprStmt
pub const ExprStmt = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// The expression to evaluate
    node: Expression,

    const Self = @This();

    /// Creates a `{% do %}` node.
    ///
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - `node`: Expression to evaluate; ownership moves to the node.
    /// - Returns: The node.
    pub fn init(lineno: usize, filename: ?[]const u8, node: Expression) Self {
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .expr_stmt,
            },
            .node = node,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.node.deinit(allocator);
    }
};

/// Debug statement - outputs debug information about context, filters, and tests
/// This is used by the `debug` extension: {% debug %}
/// Matches Python's jinja2.ext.DebugExtension
pub const DebugStmt = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,

    const Self = @This();

    /// Creates a `{% debug %}` node.
    ///
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(lineno: usize, filename: ?[]const u8) Self {
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .debug_stmt,
            },
        };
    }

    /// Does nothing: the node owns no memory. Present so every node tears down the
    /// same way.
    ///
    /// - `allocator`: Unused.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }
};

/// Macro argument definition
pub const MacroArg = struct {
    /// Parameter name; owned.
    name: []const u8,
    /// Default value expression, or null when the parameter is required; owned.
    default_value: ?Expression,

    const Self = @This();

    /// Creates a macro parameter.
    ///
    /// - `allocator`: Allocator `name` is copied into.
    /// - `name`: Parameter name; copied.
    /// - `default_value`: Default value expression, or null; ownership moves to the argument.
    /// - Returns: The argument; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, name: []const u8, default_value: ?Expression) !Self {
        return Self{
            .name = try allocator.dupe(u8, name),
            .default_value = default_value,
        };
    }

    /// Frees the name and the default value expression.
    ///
    /// - `allocator`: Allocator the argument was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.default_value) |*default_val| {
            default_val.deinit(allocator);
        }
    }
};

/// Macro statement
pub const Macro = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// Macro name
    name: []const u8,
    /// Macro arguments
    args: std.ArrayList(MacroArg),
    /// Macro body statements
    body: std.ArrayList(*Stmt),
    /// Whether the macro catches extra positional arguments as `varargs`
    /// This is true if `varargs` is referenced in the macro body
    catch_varargs: bool,
    /// Whether the macro catches extra keyword arguments as `kwargs`
    /// This is true if `kwargs` is referenced in the macro body
    catch_kwargs: bool,

    const Self = @This();

    /// Creates a `{% macro %}` node with no parameters and an empty body.
    ///
    /// - `allocator`: Allocator `name` is copied into.
    /// - `name`: Macro name; copied.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, name: []const u8, lineno: usize, filename: ?[]const u8) !Self {
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .macro,
            },
            .name = try allocator.dupe(u8, name),
            .args = std.ArrayList(MacroArg).empty,
            .body = std.ArrayList(*Stmt).empty,
            .catch_varargs = false,
            .catch_kwargs = false,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        for (self.args.items) |*arg| {
            arg.deinit(allocator);
        }
        self.args.deinit(allocator);
        for (self.body.items) |stmt| {
            deinitStmt(stmt, allocator);
        }
        self.body.deinit(allocator);
    }
};

/// Call statement (macro call)
pub const Call = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// Macro name expression
    macro_expr: Expression,
    /// Positional arguments
    args: std.ArrayList(Expression),
    /// Keyword arguments (name -> expression)
    kwargs: std.StringHashMap(Expression),

    const Self = @This();

    /// Creates a call node with no arguments.
    ///
    /// - `allocator`: Allocator the keyword-argument map is drawn from.
    /// - `macro_expr`: Callee expression; ownership moves to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node. Keys put in `kwargs` must be owned; `deinit` frees them.
    pub fn init(allocator: std.mem.Allocator, macro_expr: Expression, lineno: usize, filename: ?[]const u8) Self {
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .call,
            },
            .macro_expr = macro_expr,
            .args = std.ArrayList(Expression).empty,
            .kwargs = std.StringHashMap(Expression).init(allocator),
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.macro_expr.deinit(allocator);
        for (self.args.items) |*arg| {
            arg.deinit(allocator);
        }
        self.args.deinit(allocator);
        var kw_iter = self.kwargs.iterator();
        while (kw_iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        self.kwargs.deinit();
    }
};

/// Call block statement (call macro with body)
pub const CallBlock = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// Call expression
    call_expr: Expression,
    /// Call block body
    body: std.ArrayList(*Stmt),

    const Self = @This();

    /// Creates a `{% call %}` block node with an empty body.
    ///
    /// - `allocator`: Unused; kept so node constructors share one shape.
    /// - `call_expr`: Call expression; ownership moves to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(allocator: std.mem.Allocator, call_expr: Expression, lineno: usize, filename: ?[]const u8) Self {
        _ = allocator; // Reserved for potential string duplication
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .call_block,
            },
            .call_expr = call_expr,
            .body = std.ArrayList(*Stmt).empty,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.call_expr.deinit(allocator);
        for (self.body.items) |stmt| {
            deinitStmt(stmt, allocator);
        }
        self.body.deinit(allocator);
    }
};

/// Set statement (variable assignment)
/// Supports both simple assignment ({% set x = val %}) and namespace attribute
/// assignment ({% set ns.attr = val %}) for Jinja2 namespace() compatibility.
pub const Set = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// Variable name (for simple) or namespace name (for namespace attr)
    name: []const u8,
    /// Optional attribute name for namespace attribute assignment (e.g., "found" in ns.found)
    target_attr: ?[]const u8,
    /// Value expression
    value: Expression,
    /// Body statements (for set block variant)
    body: ?std.ArrayList(*Stmt),
    /// The names of a tuple target, `{% set a, b = expr %}`, owned; null for
    /// a single name. `name` is then the first of them.
    tuple_targets: ?std.ArrayList([]const u8) = null,
    /// Whether a tuple target holds something other than a plain name
    /// (`ns.attr`, an expression), which llama.cpp refuses when the set runs.
    tuple_invalid: bool = false,

    const Self = @This();

    /// Creates a `{% set name = value %}` node.
    ///
    /// - `allocator`: Allocator `name` is copied into.
    /// - `name`: Variable name; copied.
    /// - `value`: Value expression; ownership moves to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node, with no attribute target and no body; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, name: []const u8, value: Expression, lineno: usize, filename: ?[]const u8) !Self {
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .set,
            },
            .name = try allocator.dupe(u8, name),
            .target_attr = null,
            .value = value,
            .body = null,
        };
    }

    /// Initialize with namespace attribute target (e.g., {% set ns.attr = val %}).
    ///
    /// - `allocator`: Allocator `name` and `attr` are copied into.
    /// - `name`: Namespace variable name; copied.
    /// - `attr`: Attribute assigned on the namespace; copied.
    /// - `value`: Value expression; ownership moves to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node, with no body; fails only on allocation.
    pub fn initWithAttr(allocator: std.mem.Allocator, name: []const u8, attr: []const u8, value: Expression, lineno: usize, filename: ?[]const u8) !Self {
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .set,
            },
            .name = try allocator.dupe(u8, name),
            .target_attr = try allocator.dupe(u8, attr),
            .value = value,
            .body = null,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.target_attr) |attr| {
            allocator.free(attr);
        }
        self.value.deinit(allocator);
        if (self.body) |*body| {
            for (body.items) |stmt| {
                deinitStmt(stmt, allocator);
            }
            body.deinit(allocator);
        }
        if (self.tuple_targets) |*targets| {
            for (targets.items) |target| allocator.free(target);
            targets.deinit(allocator);
        }
    }
};

/// With statement (scoped variables)
pub const With = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// Target variable names
    targets: std.ArrayList([]const u8),
    /// Value expressions
    values: std.ArrayList(Expression),
    /// With body statements
    body: std.ArrayList(*Stmt),

    const Self = @This();

    /// Creates a `{% with %}` node with no bindings and an empty body.
    ///
    /// - `allocator`: Unused; kept so node constructors share one shape.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node. Names appended to `targets` must be owned; `deinit` frees them.
    pub fn init(allocator: std.mem.Allocator, lineno: usize, filename: ?[]const u8) Self {
        _ = allocator;
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .with,
            },
            .targets = std.ArrayList([]const u8).empty,
            .values = std.ArrayList(Expression).empty,
            .body = std.ArrayList(*Stmt).empty,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        for (self.targets.items) |target| {
            allocator.free(target);
        }
        self.targets.deinit(allocator);
        for (self.values.items) |*value| {
            value.deinit(allocator);
        }
        self.values.deinit(allocator);
        for (self.body.items) |stmt| {
            deinitStmt(stmt, allocator);
        }
        self.body.deinit(allocator);
    }
};

/// Filter block statement
pub const FilterBlock = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// Filter expression
    filter_expr: Expression,
    /// Filter block body
    body: std.ArrayList(*Stmt),

    const Self = @This();

    /// Creates a `{% filter %}` block node with an empty body.
    ///
    /// - `allocator`: Unused; kept so node constructors share one shape.
    /// - `filter_expr`: Filter chain expression; ownership moves to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(allocator: std.mem.Allocator, filter_expr: Expression, lineno: usize, filename: ?[]const u8) Self {
        _ = allocator;
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .filter_block,
            },
            .filter_expr = filter_expr,
            .body = std.ArrayList(*Stmt).empty,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.filter_expr.deinit(allocator);
        for (self.body.items) |stmt| {
            deinitStmt(stmt, allocator);
        }
        self.body.deinit(allocator);
    }
};

/// Autoescape block statement
pub const Autoescape = struct {
    /// Statement header; a `*Stmt` to it is cast back to this type by tag.
    base: Stmt,
    /// Autoescape expression (evaluates to bool)
    enabled: Expression,
    /// Autoescape block body
    body: std.ArrayList(*Stmt),

    const Self = @This();

    /// Creates an `{% autoescape %}` block node with an empty body.
    ///
    /// - `allocator`: Unused; kept so node constructors share one shape.
    /// - `enabled`: Expression deciding whether escaping is on; ownership moves to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(allocator: std.mem.Allocator, enabled: Expression, lineno: usize, filename: ?[]const u8) Self {
        _ = allocator;
        return Self{
            .base = Stmt{
                .base = Node{
                    .lineno = lineno,
                    .filename = filename,
                    .environment = null,
                },
                .tag = .autoescape,
            },
            .enabled = enabled,
            .body = std.ArrayList(*Stmt).empty,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.enabled.deinit(allocator);
        // Clean up body statements - we own them and need to free them
        for (self.body.items) |stmt| {
            // Use the module-level deinitStmt helper
            deinitStmt(stmt, allocator);
        }
        self.body.deinit(allocator);
    }
};

// ============================================================================
// Expressions
// ============================================================================

/// Name expression - variable reference
pub const Name = struct {
    /// Source position.
    base: Node,
    /// Variable name
    name: []const u8,
    /// Context: 'load', 'store', or 'param'
    ctx: NameContext,

    const Self = @This();

    /// How a name is used: read (`load`), assigned (`store`), or bound as a parameter (`param`).
    pub const NameContext = enum {
        load,
        store,
        param,
    };

    /// Creates a name reference.
    ///
    /// - `allocator`: Allocator `name` is copied into.
    /// - `name`: Variable name; copied.
    /// - `ctx`: How the name is used.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, name: []const u8, ctx: NameContext, lineno: usize, filename: ?[]const u8) !Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .name = try allocator.dupe(u8, name),
            .ctx = ctx,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }
};

/// Literal expression base
pub const Literal = struct {
    /// Source position.
    base: Node,

    const Self = @This();

    /// Does nothing: the node owns no memory. Present so every node tears down the
    /// same way.
    ///
    /// - `allocator`: Unused.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }
};

/// String literal expression
pub const StringLiteral = struct {
    /// Source position.
    base: Node,
    /// String value (without quotes)
    value: []const u8,

    const Self = @This();

    /// Creates a string literal, processing its escape sequences.
    ///
    /// `\n`, `\r`, `\t`, `\\`, `\'`, `\"`, `\0` and `\xHH` are decoded, the
    /// last as the code point `HH` in UTF-8; any other backslash is kept as
    /// written. The parser refuses a malformed `\x` (`Parser.hexEscapesValid`).
    ///
    /// - `allocator`: Allocator the decoded value is drawn from.
    /// - `val`: Literal text without its quotes; escapes still encoded.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node, owning the decoded value; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, val: []const u8, lineno: usize, filename: ?[]const u8) !Self {
        // Process escape sequences in the string
        const unescaped = try unescapeString(allocator, val);
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .value = unescaped,
        };
    }

    /// Process escape sequences in a string literal
    fn unescapeString(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
        // Quick check: if no backslashes, return as-is
        var has_backslash = false;
        for (input) |c| {
            if (c == '\\') {
                has_backslash = true;
                break;
            }
        }
        if (!has_backslash) {
            return try allocator.dupe(u8, input);
        }

        // Process escape sequences
        var result = try std.ArrayList(u8).initCapacity(allocator, input.len);
        errdefer result.deinit(allocator);

        var i: usize = 0;
        while (i < input.len) {
            if (input[i] == '\\' and i + 1 < input.len) {
                const next = input[i + 1];
                switch (next) {
                    'n' => {
                        try result.append(allocator, '\n');
                        i += 2;
                    },
                    'r' => {
                        try result.append(allocator, '\r');
                        i += 2;
                    },
                    't' => {
                        try result.append(allocator, '\t');
                        i += 2;
                    },
                    '\\' => {
                        try result.append(allocator, '\\');
                        i += 2;
                    },
                    '\'' => {
                        try result.append(allocator, '\'');
                        i += 2;
                    },
                    '"' => {
                        try result.append(allocator, '"');
                        i += 2;
                    },
                    '0' => {
                        try result.append(allocator, 0);
                        i += 2;
                    },
                    'x' => {
                        const digits = if (i + 4 <= input.len) input[i + 2 .. i + 4] else "";
                        const cpt = std.fmt.parseInt(u8, digits, 16) catch {
                            try result.append(allocator, input[i]);
                            i += 1;
                            continue;
                        };
                        var utf8: [2]u8 = undefined;
                        const n = std.unicode.utf8Encode(cpt, &utf8) catch @panic("a byte is always an encodable code point");
                        try result.appendSlice(allocator, utf8[0..n]);
                        i += 4;
                    },
                    else => {
                        // Unknown escape sequence - keep as is
                        try result.append(allocator, input[i]);
                        i += 1;
                    },
                }
            } else {
                try result.append(allocator, input[i]);
                i += 1;
            }
        }

        return try result.toOwnedSlice(allocator);
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.value);
    }

    /// Evaluate the string literal.
    ///
    /// - `allocator`: Allocator the copy is drawn from.
    /// - Returns: A string value holding a copy of the literal, owned by the caller.
    pub fn eval(self: *const Self, allocator: std.mem.Allocator) !value_mod.Value {
        return value_mod.Value{ .string = try allocator.dupe(u8, self.value) };
    }
};

/// Integer literal expression
pub const IntegerLiteral = struct {
    /// Source position.
    base: Node,
    /// Integer value
    value: i64,

    const Self = @This();

    /// Creates an integer literal.
    ///
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - `val`: The literal's value.
    /// - Returns: The node.
    pub fn init(lineno: usize, filename: ?[]const u8, val: i64) Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .value = val,
        };
    }

    /// Does nothing: the node owns no memory. Present so every node tears down the
    /// same way.
    ///
    /// - `allocator`: Unused.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }

    /// Evaluate the integer literal.
    ///
    /// - `allocator`: Unused.
    /// - Returns: An integer value; never fails.
    pub fn eval(self: *const Self, allocator: std.mem.Allocator) !value_mod.Value {
        _ = allocator;
        return value_mod.Value{ .integer = self.value };
    }
};

/// Boolean literal expression
pub const BooleanLiteral = struct {
    /// Source position.
    base: Node,
    /// Boolean value
    value: bool,

    const Self = @This();

    /// Creates a boolean literal.
    ///
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - `val`: The literal's value.
    /// - Returns: The node.
    pub fn init(lineno: usize, filename: ?[]const u8, val: bool) Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .value = val,
        };
    }

    /// Does nothing: the node owns no memory. Present so every node tears down the
    /// same way.
    ///
    /// - `allocator`: Unused.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }

    /// Evaluate the boolean literal.
    ///
    /// - `allocator`: Unused.
    /// - Returns: A boolean value; never fails.
    pub fn eval(self: *const Self, allocator: std.mem.Allocator) !value_mod.Value {
        _ = allocator;
        return value_mod.Value{ .boolean = self.value };
    }
};

/// Float literal expression
pub const FloatLiteral = struct {
    /// Source position.
    base: Node,
    /// Float value
    value: f64,

    const Self = @This();

    /// Creates a float literal.
    ///
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - `val`: The literal's value.
    /// - Returns: The node.
    pub fn init(lineno: usize, filename: ?[]const u8, val: f64) Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .value = val,
        };
    }

    /// Does nothing: the node owns no memory. Present so every node tears down the
    /// same way.
    ///
    /// - `allocator`: Unused.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }

    /// Evaluate the float literal.
    ///
    /// - `allocator`: Unused.
    /// - Returns: A float value; never fails.
    pub fn eval(self: *const Self, allocator: std.mem.Allocator) !value_mod.Value {
        _ = allocator;
        return value_mod.Value{ .float = self.value };
    }
};

/// Null literal expression (null, none, None)
pub const NullLiteral = struct {
    /// Source position.
    base: Node,

    const Self = @This();

    /// Creates a null literal.
    ///
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(lineno: usize, filename: ?[]const u8) Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
        };
    }

    /// Does nothing: the node owns no memory. Present so every node tears down the
    /// same way.
    ///
    /// - `allocator`: Unused.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }

    /// Evaluate the null literal.
    ///
    /// - `allocator`: Unused.
    /// - Returns: The null value; never fails.
    pub fn eval(self: *const Self, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;
        _ = allocator;
        return value_mod.Value{ .null = {} };
    }
};

/// List literal expression [a, b, c]
pub const ListLiteral = struct {
    /// Source position.
    base: Node,
    /// Elements in the list
    elements: std.ArrayList(Expression),

    const Self = @This();

    /// Creates an empty list literal.
    ///
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(lineno: usize, filename: ?[]const u8) Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .elements = std.ArrayList(Expression).empty,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        for (self.elements.items) |*elem| {
            elem.deinit(allocator);
        }
        self.elements.deinit(allocator);
    }
};

/// A dict literal, `{key: value, ...}`. Keys and values pair up by index,
/// in source order, which is also the order the dict iterates in.
pub const DictLiteral = struct {
    /// Source position.
    base: Node,
    /// Key expressions, in source order.
    keys: std.ArrayList(Expression),
    /// Value expressions, one per key.
    values: std.ArrayList(Expression),

    const Self = @This();

    /// Creates an empty dict literal.
    ///
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(lineno: usize, filename: ?[]const u8) Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .keys = std.ArrayList(Expression).empty,
            .values = std.ArrayList(Expression).empty,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        for (self.keys.items) |*key| key.deinit(allocator);
        for (self.values.items) |*val| val.deinit(allocator);
        self.keys.deinit(allocator);
        self.values.deinit(allocator);
    }
};

/// Binary expression
pub const BinExpr = struct {
    /// Source position.
    base: Node,
    /// Left operand
    left: Expression,
    /// Right operand
    right: Expression,
    /// Operator token kind
    op: TokenKind,

    const Self = @This();
    const TokenKind = @import("lexer.zig").TokenKind;

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.left.deinit(allocator);
        self.right.deinit(allocator);
    }
};

/// Two or more comparisons in a row, `a < b <= c`: the same as `a < b and
/// b <= c`, with every operand evaluated at most once and the chain stopping
/// at the first false comparison (llama.cpp's `comparison_chain_expression`,
/// Python's and Jinja2's `Compare`). A single comparison stays a `BinExpr`.
pub const CompareChain = struct {
    /// Source position.
    base: Node,
    /// The operands, one more than `ops`.
    operands: std.ArrayList(Expression),
    /// The comparison between operand `i` and operand `i + 1`.
    ops: std.ArrayList(Op),

    /// One comparison of the chain.
    pub const Op = struct {
        /// Comparison token kind (`EQ`, `LT`, `IN`, ...).
        kind: TokenKind,
        /// Whether the comparison is negated (`not in`).
        negate: bool = false,
    };

    const Self = @This();
    const TokenKind = @import("lexer.zig").TokenKind;

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        for (self.operands.items) |*operand| operand.deinit(allocator);
        self.operands.deinit(allocator);
        self.ops.deinit(allocator);
    }
};

/// An unpacked call argument, `*list` or `**dict`. It appears only in the
/// positional arguments of a call, a filter or a test, and is expanded when
/// the call is evaluated (llama.cpp's `spread_expression`).
pub const Spread = struct {
    /// Source position.
    base: Node,
    /// The expression unpacked.
    argument: Expression,
    /// `**`: a dict unpacked into keyword arguments; otherwise `*`, a list
    /// unpacked into positional ones.
    is_kwargs: bool,

    const Self = @This();

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.argument.deinit(allocator);
    }
};

/// An already evaluated value, standing in for an argument expression once
/// the arguments of a call with `Spread`s have been expanded. Never produced
/// by the parser.
pub const ValueLiteral = struct {
    /// Source position.
    base: Node,
    /// The value, owned by the node.
    value: value_mod.Value,

    const Self = @This();

    /// Frees the value.
    ///
    /// - `allocator`: Allocator the value was drawn from.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.value.deinit(allocator);
    }
};

/// Unary expression
pub const UnaryExpr = struct {
    /// Source position.
    base: Node,
    /// Operand
    node: Expression,
    /// Operator token kind
    op: TokenKind,

    const Self = @This();
    const TokenKind = @import("lexer.zig").TokenKind;

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.node.deinit(allocator);
    }
};

/// Filter expression - applies a filter to an expression
pub const FilterExpr = struct {
    /// Source position.
    base: Node,
    /// Expression to filter
    node: Expression,
    /// Filter name
    name: []const u8,
    /// Filter positional arguments
    args: std.ArrayList(Expression),
    /// Filter keyword arguments (kwargs)
    kwargs: std.StringHashMap(Expression),

    const Self = @This();

    /// Creates a filter application with no arguments.
    ///
    /// Unlike the other nodes, the name is taken over rather than copied.
    ///
    /// - `allocator`: Allocator the keyword-argument map is drawn from.
    /// - `node`: Expression being filtered; ownership moves to the node.
    /// - `name`: Filter name; must be allocated with `allocator`, and ownership moves
    ///   to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node. Keys put in `kwargs` must be owned; `deinit` frees them.
    pub fn init(allocator: std.mem.Allocator, node: Expression, name: []const u8, lineno: usize, filename: ?[]const u8) !Self {
        return Self{
            .base = Node.init(.filter_expr, lineno, filename, null),
            .node = node,
            .name = name,
            .args = std.ArrayList(Expression).empty,
            .kwargs = std.StringHashMap(Expression).init(allocator),
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.node.deinit(allocator);
        allocator.free(self.name);
        for (self.args.items) |*arg| {
            arg.deinit(allocator);
        }
        self.args.deinit(allocator);
        // Free kwargs keys and deinit expression values
        var iter = self.kwargs.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        self.kwargs.deinit();
    }
};

/// Get attribute expression - access object attribute (obj.attr)
pub const Getattr = struct {
    /// Source position.
    base: Node,
    /// Object expression
    node: Expression,
    /// Attribute name
    attr: []const u8,

    const Self = @This();

    /// Creates an attribute access, `node.attr`.
    ///
    /// - `allocator`: Allocator `attr` is copied into.
    /// - `node`: Object expression; ownership moves to the node.
    /// - `attr`: Attribute name; copied.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, node: Expression, attr: []const u8, lineno: usize, filename: ?[]const u8) !Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .node = node,
            .attr = try allocator.dupe(u8, attr),
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.node.deinit(allocator);
        allocator.free(self.attr);
    }
};

/// Get item expression - access list/dict item (obj[index])
pub const Getitem = struct {
    /// Source position.
    base: Node,
    /// Object expression
    node: Expression,
    /// Index/key expression
    arg: Expression,

    const Self = @This();

    /// Creates a subscript, `node[arg]`.
    ///
    /// - `node`: Object expression; ownership moves to the node.
    /// - `arg`: Index, key or slice expression; ownership moves to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(node: Expression, arg: Expression, lineno: usize, filename: ?[]const u8) Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .node = node,
            .arg = arg,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.node.deinit(allocator);
        self.arg.deinit(allocator);
    }
};

/// Test expression - applies a test to an expression (value is test)
pub const TestExpr = struct {
    /// Source position.
    base: Node,
    /// Expression to test
    node: Expression,
    /// Test name
    name: []const u8,
    /// Test arguments
    args: std.ArrayList(Expression),

    const Self = @This();

    /// Creates a test application, `node is name`, with no arguments.
    ///
    /// - `allocator`: Allocator `name` is copied into.
    /// - `node`: Expression being tested; ownership moves to the node.
    /// - `name`: Test name; copied.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, node: Expression, name: []const u8, lineno: usize, filename: ?[]const u8) !Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .node = node,
            .name = try allocator.dupe(u8, name),
            .args = std.ArrayList(Expression).empty,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.node.deinit(allocator);
        allocator.free(self.name);
        for (self.args.items) |*arg| {
            arg.deinit(allocator);
        }
        self.args.deinit(allocator);
    }
};

/// Conditional expression (x if y else z)
pub const CondExpr = struct {
    /// Source position.
    base: Node,
    /// Condition expression
    condition: Expression,
    /// True branch expression
    true_expr: Expression,
    /// False branch expression
    false_expr: Expression,

    const Self = @This();

    /// Creates a conditional expression, `true_expr if condition else false_expr`.
    ///
    /// - `condition`: Condition; ownership moves to the node.
    /// - `true_expr`: Value when the condition is truthy; ownership moves to the node.
    /// - `false_expr`: Value otherwise; ownership moves to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(condition: Expression, true_expr: Expression, false_expr: Expression, lineno: usize, filename: ?[]const u8) Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .condition = condition,
            .true_expr = true_expr,
            .false_expr = false_expr,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.condition.deinit(allocator);
        self.true_expr.deinit(allocator);
        self.false_expr.deinit(allocator);
    }
};

/// Function call expression
pub const CallExpr = struct {
    /// Source position.
    base: Node,
    /// Function expression (name or attribute access)
    func: Expression,
    /// Positional arguments
    args: std.ArrayList(Expression),
    /// Keyword arguments (name -> expression)
    kwargs: std.StringHashMap(Expression),

    const Self = @This();

    /// Creates a call expression with no arguments.
    ///
    /// - `allocator`: Allocator the keyword-argument map is drawn from.
    /// - `func`: Callee expression; ownership moves to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node. Keys put in `kwargs` must be owned; `deinit` frees them.
    pub fn init(allocator: std.mem.Allocator, func: Expression, lineno: usize, filename: ?[]const u8) Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .func = func,
            .args = std.ArrayList(Expression).empty,
            .kwargs = std.StringHashMap(Expression).init(allocator),
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.func.deinit(allocator);
        for (self.args.items) |*arg| {
            arg.deinit(allocator);
        }
        self.args.deinit(allocator);
        var kw_iter = self.kwargs.iterator();
        while (kw_iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        self.kwargs.deinit();
    }
};

/// Namespace reference expression - reference to a namespace value assignment
/// Used for accessing attributes of namespace objects (e.g., imported template namespaces)
pub const NSRef = struct {
    /// Source position.
    base: Node,
    /// Namespace name
    name: []const u8,
    /// Attribute name
    attr: []const u8,

    const Self = @This();

    /// Creates a namespace reference, `name.attr`.
    ///
    /// - `allocator`: Allocator `name` and `attr` are copied into.
    /// - `name`: Namespace name; copied.
    /// - `attr`: Attribute name; copied.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, name: []const u8, attr: []const u8, lineno: usize, filename: ?[]const u8) !Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .name = try allocator.dupe(u8, name),
            .attr = try allocator.dupe(u8, attr),
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.attr);
    }
};

/// Slice expression - slicing syntax [start:end:step]
pub const Slice = struct {
    /// Source position.
    base: Node,
    /// Start expression (optional)
    start: ?Expression,
    /// Stop expression (optional)
    stop: ?Expression,
    /// Step expression (optional)
    step: ?Expression,

    const Self = @This();

    /// Creates a slice, `[start:stop:step]`.
    ///
    /// - `start`: Start expression, or null; ownership moves to the node.
    /// - `stop`: Stop expression, or null; ownership moves to the node.
    /// - `step`: Step expression, or null; ownership moves to the node.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(start: ?Expression, stop: ?Expression, step: ?Expression, lineno: usize, filename: ?[]const u8) Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .start = start,
            .stop = stop,
            .step = step,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        if (self.start) |*s| s.deinit(allocator);
        if (self.stop) |*s| s.deinit(allocator);
        if (self.step) |*s| s.deinit(allocator);
    }
};

/// Concat expression - concatenates list of expressions after converting to strings
/// This is an optimization node for string concatenation
pub const Concat = struct {
    /// Source position.
    base: Node,
    /// List of expressions to concatenate
    nodes: std.ArrayList(Expression),

    const Self = @This();

    /// Creates an empty concatenation.
    ///
    /// - `allocator`: Unused; kept so node constructors share one shape.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(allocator: std.mem.Allocator, lineno: usize, filename: ?[]const u8) Self {
        _ = allocator;
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .nodes = std.ArrayList(Expression).empty,
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        for (self.nodes.items) |*node| {
            node.deinit(allocator);
        }
        self.nodes.deinit(allocator);
    }
};

/// Environment attribute expression - loads an attribute from the environment object
/// Useful for extensions that want to call callbacks stored on the environment
pub const EnvironmentAttribute = struct {
    /// Source position.
    base: Node,
    /// Attribute name
    name: []const u8,

    const Self = @This();

    /// Creates an environment attribute node.
    ///
    /// - `allocator`: Allocator `name` is copied into.
    /// - `name`: Attribute name; copied.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, name: []const u8, lineno: usize, filename: ?[]const u8) !Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .name = try allocator.dupe(u8, name),
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }
};

/// Extension attribute expression - returns attribute of an extension bound to the environment
/// The identifier is the identifier of the Extension
pub const ExtensionAttribute = struct {
    /// Source position.
    base: Node,
    /// Extension identifier
    identifier: []const u8,
    /// Attribute name
    name: []const u8,

    const Self = @This();

    /// Creates an extension attribute node.
    ///
    /// - `allocator`: Allocator `identifier` and `name` are copied into.
    /// - `identifier`: Extension identifier; copied.
    /// - `name`: Attribute name; copied.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, identifier: []const u8, name: []const u8, lineno: usize, filename: ?[]const u8) !Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .identifier = try allocator.dupe(u8, identifier),
            .name = try allocator.dupe(u8, name),
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.identifier);
        allocator.free(self.name);
    }
};

/// Imported name expression - returns imported name on evaluation
/// Imports are optimized by the compiler so there is no need to assign them to local variables
pub const ImportedName = struct {
    /// Source position.
    base: Node,
    /// Import name (e.g., "cgi.escape")
    importname: []const u8,

    const Self = @This();

    /// Creates an imported name node.
    ///
    /// - `allocator`: Allocator `importname` is copied into.
    /// - `importname`: Import name; copied.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, importname: []const u8, lineno: usize, filename: ?[]const u8) !Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .importname = try allocator.dupe(u8, importname),
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.importname);
    }
};

/// Internal name expression - an internal name in the compiler
/// Cannot be created directly - use parser's free_identifier method
/// This identifier is not available from the template and is not treated specially by the compiler
pub const InternalName = struct {
    /// Source position.
    base: Node,
    /// Internal name
    name: []const u8,

    const Self = @This();

    /// Creates an internal name node.
    ///
    /// - `allocator`: Allocator `name` is copied into.
    /// - `name`: Internal name; copied.
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, name: []const u8, lineno: usize, filename: ?[]const u8) !Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
            .name = try allocator.dupe(u8, name),
        };
    }

    /// Frees everything the node owns, children included; the node itself is the
    /// caller's to destroy.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }
};

/// Context reference expression - returns the current template context
/// Can be used like a Name node and will return the current Context object
pub const ContextReference = struct {
    /// Source position.
    base: Node,

    const Self = @This();

    /// Creates a context reference node.
    ///
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(lineno: usize, filename: ?[]const u8) Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
        };
    }

    /// Does nothing: the node owns no memory. Present so every node tears down the
    /// same way.
    ///
    /// - `allocator`: Unused.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }
};

/// Derived context reference expression - returns current template context including locals
/// Behaves exactly like ContextReference, but includes local variables (e.g., from a for loop)
pub const DerivedContextReference = struct {
    /// Source position.
    base: Node,

    const Self = @This();

    /// Creates a derived context reference node.
    ///
    /// - `lineno`: Source line the node starts on.
    /// - `filename`: Template name for error reporting, or null; borrowed.
    /// - Returns: The node.
    pub fn init(lineno: usize, filename: ?[]const u8) Self {
        return Self{
            .base = Node{
                .lineno = lineno,
                .filename = filename,
                .environment = null,
            },
        };
    }

    /// Does nothing: the node owns no memory. Present so every node tears down the
    /// same way.
    ///
    /// - `allocator`: Unused.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }
};

/// Expression union type
/// This union represents all possible expression types in the AST
pub const Expression = union(enum) {
    string_literal: *StringLiteral,
    integer_literal: *IntegerLiteral,
    float_literal: *FloatLiteral,
    boolean_literal: *BooleanLiteral,
    null_literal: *NullLiteral,
    list_literal: *ListLiteral,
    dict_literal: *DictLiteral,
    name: *Name,
    bin_expr: *BinExpr,
    unary_expr: *UnaryExpr,
    filter: *FilterExpr,
    getattr: *Getattr,
    getitem: *Getitem,
    test_expr: *TestExpr,
    cond_expr: *CondExpr,
    call_expr: *CallExpr,
    nsref: *NSRef,
    slice: *Slice,
    concat: *Concat,
    environment_attribute: *EnvironmentAttribute,
    extension_attribute: *ExtensionAttribute,
    imported_name: *ImportedName,
    internal_name: *InternalName,
    context_reference: *ContextReference,
    derived_context_reference: *DerivedContextReference,
    compare_chain: *CompareChain,
    spread: *Spread,
    value_literal: *ValueLiteral,

    /// Deinitializes and destroys the node the expression points at, recursively.
    ///
    /// The `Expression` value itself is not freed; it is usually held by value in its parent.
    ///
    /// - `allocator`: Allocator the node was built with.
    pub fn deinit(self: *const Expression, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .string_literal => |lit| {
                lit.deinit(allocator);
                allocator.destroy(lit);
            },
            .integer_literal => |lit| {
                lit.deinit(allocator);
                allocator.destroy(lit);
            },
            .float_literal => |lit| {
                lit.deinit(allocator);
                allocator.destroy(lit);
            },
            .boolean_literal => |lit| {
                lit.deinit(allocator);
                allocator.destroy(lit);
            },
            .null_literal => |lit| {
                lit.deinit(allocator);
                allocator.destroy(lit);
            },
            .list_literal => |lit| {
                lit.deinit(allocator);
                allocator.destroy(lit);
            },
            .dict_literal => |lit| {
                lit.deinit(allocator);
                allocator.destroy(lit);
            },
            .name => |n| {
                n.deinit(allocator);
                allocator.destroy(n);
            },
            .bin_expr => |bin| {
                bin.deinit(allocator);
                allocator.destroy(bin);
            },
            .unary_expr => |unary| {
                unary.deinit(allocator);
                allocator.destroy(unary);
            },
            .filter => |f| {
                f.deinit(allocator);
                allocator.destroy(f);
            },
            .getattr => |g| {
                g.deinit(allocator);
                allocator.destroy(g);
            },
            .getitem => |g| {
                g.deinit(allocator);
                allocator.destroy(g);
            },
            .test_expr => |t| {
                t.deinit(allocator);
                allocator.destroy(t);
            },
            .cond_expr => |c| {
                c.deinit(allocator);
                allocator.destroy(c);
            },
            .call_expr => |c| {
                c.deinit(allocator);
                allocator.destroy(c);
            },
            .nsref => |n| {
                n.deinit(allocator);
                allocator.destroy(n);
            },
            .slice => |s| {
                s.deinit(allocator);
                allocator.destroy(s);
            },
            .concat => |c| {
                c.deinit(allocator);
                allocator.destroy(c);
            },
            .environment_attribute => |e| {
                e.deinit(allocator);
                allocator.destroy(e);
            },
            .extension_attribute => |e| {
                e.deinit(allocator);
                allocator.destroy(e);
            },
            .imported_name => |i| {
                i.deinit(allocator);
                allocator.destroy(i);
            },
            .internal_name => |i| {
                i.deinit(allocator);
                allocator.destroy(i);
            },
            .context_reference => |c| {
                c.deinit(allocator);
                allocator.destroy(c);
            },
            .derived_context_reference => |d| {
                d.deinit(allocator);
                allocator.destroy(d);
            },
            .compare_chain => |c| {
                c.deinit(allocator);
                allocator.destroy(c);
            },
            .spread => |sp| {
                sp.deinit(allocator);
                allocator.destroy(sp);
            },
            .value_literal => |v| {
                v.deinit(allocator);
                allocator.destroy(v);
            },
        }
    }

    /// Evaluate expression with context.
    ///
    /// Context is required for variable resolution, filters, tests, etc. This is the
    /// AST nodes' own minimal evaluator; the `Compiler` is the full one. Calls are not
    /// executed: a macro or filter called by name yields undefined, and a global yields
    /// its value uncalled.
    ///
    /// - `ctx`: Render context: anything with `resolve`, `environment` and `getMacro`.
    /// - `allocator`: Allocator the result and intermediate values are drawn from.
    /// - Returns: The value, owned by the caller. Fails with `error.NotImplemented` for
    ///   slices, environment, extension and internal names; `error.RuntimeError` for an
    ///   unknown filter, test or operator; `error.UndefinedError` for a missing
    ///   namespace or imported name, or a strict undefined attribute access.
    pub fn eval(self: *const Expression, ctx: anytype, allocator: std.mem.Allocator) EvalError!value_mod.Value {
        return switch (self.*) {
            .string_literal => |lit| try lit.eval(allocator),
            .integer_literal => |lit| try lit.eval(allocator),
            .float_literal => |lit| try lit.eval(allocator),
            .boolean_literal => |lit| try lit.eval(allocator),
            .null_literal => |lit| try lit.eval(allocator),
            .list_literal => |lit| try self.evalListLiteral(lit, ctx, allocator),
            .dict_literal => |lit| try self.evalDictLiteral(lit, ctx, allocator),
            .name => |n| try self.evalName(n, ctx, allocator),
            .bin_expr => |bin| try self.evalBinExpr(bin, ctx, allocator),
            .unary_expr => |unary| try self.evalUnaryExpr(unary, ctx, allocator),
            .filter => |f| try self.evalFilter(f, ctx, allocator),
            .getattr => |g| try self.evalGetattr(g, ctx, allocator),
            .getitem => |g| try self.evalGetitem(g, ctx, allocator),
            .test_expr => |t| try self.evalTestExpr(t, ctx, allocator),
            .cond_expr => |c| try self.evalCondExpr(c, ctx, allocator),
            .call_expr => |c| try self.evalCallExpr(c, ctx, allocator),
            .nsref => |n| try self.evalNSRef(n, ctx, allocator),
            .slice => return error.NotImplemented, // Slice is handled in Getitem
            .concat => |c| try self.evalConcat(c, ctx, allocator),
            .environment_attribute => return error.NotImplemented, // Requires compiler
            .extension_attribute => return error.NotImplemented, // Requires compiler
            .imported_name => |i| try self.evalImportedName(i, ctx, allocator),
            .internal_name => return error.NotImplemented, // Internal names not evaluable
            .context_reference => |c| try self.evalContextReference(c, ctx, allocator),
            .derived_context_reference => |d| try self.evalDerivedContextReference(d, ctx, allocator),
            .compare_chain => return error.NotImplemented, // Requires compiler
            .spread => return error.NotImplemented, // Expanded by the call that holds it
            .value_literal => |v| try copyValue(allocator, v.value),
        };
    }

    /// Evaluate name expression - resolve variable from context
    fn evalName(self: *const Expression, node: *Name, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;
        // Resolve name from context
        const val = ctx.resolve(node.name);
        // Check if value is undefined
        if (val != .undefined) {
            // Return a copy of the value (caller will own it)
            return try copyValue(allocator, val);
        }

        // Variable not found - return undefined based on environment's undefined behavior
        const env = ctx.environment;
        const behavior = env.undefined_behavior;
        const name_copy = try allocator.dupe(u8, node.name);
        return value_mod.Value{ .undefined = value_mod.Undefined{
            .name = name_copy,
            .behavior = behavior,
        } };
    }

    /// Evaluate binary expression
    fn evalBinExpr(self: *const Expression, node: *BinExpr, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;

        // Evaluate left and right operands
        var left_val = try node.left.eval(ctx, allocator);
        defer left_val.deinit(allocator);

        var right_val = try node.right.eval(ctx, allocator);
        defer right_val.deinit(allocator);

        const op = semantics.BinaryOp.fromTokenKind(node.op) orelse return exceptions.TemplateError.RuntimeError;
        return semantics.evalBinary(allocator, left_val, right_val, op);
    }

    /// Evaluate unary expression
    fn evalUnaryExpr(self: *const Expression, node: *UnaryExpr, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;

        // Evaluate operand
        var operand_val = try node.node.eval(ctx, allocator);
        defer operand_val.deinit(allocator);

        return switch (node.op) {
            .NOT => {
                const result = !(operand_val.isTruthy() catch false);
                return value_mod.Value{ .boolean = result };
            },
            .ADD => {
                // Unary plus - convert to number if possible
                return try copyValue(allocator, operand_val);
            },
            .SUB => {
                // Unary minus - negate number
                return switch (operand_val) {
                    .integer => |i| value_mod.Value{ .integer = -i },
                    .float => |f| value_mod.Value{ .float = -f },
                    else => {
                        // Try to convert to number
                        if (operand_val.toInteger()) |i| {
                            return value_mod.Value{ .integer = -i };
                        } else if (operand_val.toFloat()) |f| {
                            return value_mod.Value{ .float = -f };
                        } else {
                            return exceptions.TemplateError.RuntimeError;
                        }
                    },
                };
            },
            else => {
                // Unknown unary operator
                return exceptions.TemplateError.RuntimeError;
            },
        };
    }

    /// Evaluate filter expression
    fn evalFilter(self: *const Expression, node: *FilterExpr, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;
        // Evaluate base expression
        var base_val = try node.node.eval(ctx, allocator);
        defer base_val.deinit(allocator);

        // Get filter from environment
        const env = ctx.environment;
        const filter = env.getFilter(node.name) orelse {
            return exceptions.TemplateError.RuntimeError;
        };

        // Evaluate filter arguments
        var filter_args = std.ArrayList(value_mod.Value).empty;
        defer {
            for (filter_args.items) |*arg| {
                arg.deinit(allocator);
            }
            filter_args.deinit(allocator);
        }

        for (node.args.items) |*arg_expr| {
            const arg_val = try arg_expr.eval(ctx, allocator);
            try filter_args.append(allocator, arg_val);
        }

        // Evaluate kwargs
        var filter_kwargs = std.StringHashMap(value_mod.Value).init(allocator);
        defer {
            var iter = filter_kwargs.iterator();
            while (iter.next()) |entry| {
                entry.value_ptr.*.deinit(allocator);
            }
            filter_kwargs.deinit();
        }
        var kwarg_iter = node.kwargs.iterator();
        while (kwarg_iter.next()) |entry| {
            const kwarg_val = try entry.value_ptr.*.eval(ctx, allocator);
            try filter_kwargs.put(entry.key_ptr.*, kwarg_val);
        }

        // Apply filter
        const filtered_value = try filter.func(
            allocator,
            base_val,
            filter_args.items,
            &filter_kwargs,
            ctx,
            env,
        );

        return filtered_value;
    }

    /// Evaluate getattr expression
    fn evalGetattr(self: *const Expression, node: *Getattr, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;
        // Evaluate object expression
        var obj_val = try node.node.eval(ctx, allocator);
        defer obj_val.deinit(allocator);

        // Get attribute from object
        return try getAttribute(obj_val, node.attr, ctx, allocator);
    }

    /// Evaluate getitem expression
    fn evalGetitem(self: *const Expression, node: *Getitem, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;
        // Evaluate object expression
        var obj_val = try node.node.eval(ctx, allocator);
        defer obj_val.deinit(allocator);

        // Evaluate index/key expression
        var index_val = try node.arg.eval(ctx, allocator);
        defer index_val.deinit(allocator);

        // Get item from object
        return semantics.getItem(allocator, obj_val, index_val, ctx.environment.undefined_behavior);
    }

    /// Evaluate list literal expression
    fn evalListLiteral(self: *const Expression, node: *ListLiteral, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;
        // Create a new list
        const list = try allocator.create(value_mod.List);
        list.* = value_mod.List.init(allocator);
        errdefer {
            list.deinit(allocator);
        }

        // Evaluate each element and add to list
        for (node.elements.items) |*elem_expr| {
            const elem_val = try elem_expr.eval(ctx, allocator);
            try list.append(elem_val);
        }

        return value_mod.Value{ .list = list };
    }

    fn evalDictLiteral(self: *const Expression, node: *DictLiteral, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;
        const dict = try allocator.create(value_mod.Dict);
        dict.* = value_mod.Dict.init(allocator);
        errdefer dict.deinit(allocator);

        for (node.keys.items, node.values.items) |*key_expr, *val_expr| {
            var key_val = try key_expr.eval(ctx, allocator);
            defer key_val.deinit(allocator);
            const key = try key_val.toString(allocator);
            defer allocator.free(key);
            var val = try val_expr.eval(ctx, allocator);
            errdefer val.deinit(allocator);
            try dict.set(key, val);
        }
        return value_mod.Value{ .dict = dict };
    }

    /// Evaluate test expression
    fn evalTestExpr(self: *const Expression, node: *TestExpr, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;
        // Evaluate base expression
        var base_val = try node.node.eval(ctx, allocator);
        defer base_val.deinit(allocator);

        // Get test from environment
        const env = ctx.environment;
        const test_func = env.getTest(node.name) orelse {
            return exceptions.TemplateError.RuntimeError;
        };

        // Evaluate test arguments
        var test_args = std.ArrayList(value_mod.Value).empty;
        defer {
            for (test_args.items) |*arg| {
                arg.deinit(allocator);
            }
            test_args.deinit(allocator);
        }

        for (node.args.items) |*arg_expr| {
            const arg_val = try arg_expr.eval(ctx, allocator);
            try test_args.append(allocator, arg_val);
        }

        // Determine which arguments to pass based on pass_arg setting
        const env_to_pass = switch (test_func.pass_arg) {
            .environment => env,
            else => null,
        };
        const ctx_to_pass = switch (test_func.pass_arg) {
            .context => ctx,
            else => ctx, // Always pass context for now
        };

        // Apply test
        const test_result = test_func.func(
            base_val,
            test_args.items,
            ctx_to_pass,
            env_to_pass,
        );

        return value_mod.Value{ .boolean = test_result };
    }

    /// Evaluate conditional expression (x if y else z)
    fn evalCondExpr(self: *const Expression, node: *CondExpr, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;
        // Evaluate condition
        var cond_val = try node.condition.eval(ctx, allocator);
        defer cond_val.deinit(allocator);

        // Return true branch if condition is truthy, else false branch
        if (cond_val.isTruthy() catch false) {
            return try node.true_expr.eval(ctx, allocator);
        } else {
            return try node.false_expr.eval(ctx, allocator);
        }
    }

    /// Evaluate function call expression
    fn evalCallExpr(self: *const Expression, node: *CallExpr, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;
        // Evaluate function expression
        var func_val = try node.func.eval(ctx, allocator);
        defer func_val.deinit(allocator);

        // For now, we'll handle macro calls and basic function calls
        // Get function name if it's a name expression
        if (node.func == .name) {
            const func_name_node = node.func.name;
            const func_name = func_name_node.name;
            const env = ctx.environment;

            // Check if it's a macro
            if (ctx.getMacro(func_name)) |_| {
                // Convert to Expression list for callMacro
                var expr_args = std.ArrayList(Expression).empty;
                defer expr_args.deinit(allocator);
                for (node.args.items) |arg| {
                    try expr_args.append(allocator, arg);
                }

                // Call macro - this requires compiler, so we'll need to handle it differently
                // For now, return undefined
                const name_copy = try allocator.dupe(u8, func_name);
                return value_mod.Value{ .undefined = value_mod.Undefined{
                    .name = name_copy,
                    .behavior = env.undefined_behavior,
                } };
            }

            // Check if it's a filter (filters can be called as functions)
            if (env.getFilter(func_name)) |_| {
                // Filters require compiler to call, so return undefined for now
                // This will be handled by the compiler's visitCallExpr
                const name_copy = try allocator.dupe(u8, func_name);
                return value_mod.Value{ .undefined = value_mod.Undefined{
                    .name = name_copy,
                    .behavior = env.undefined_behavior,
                } };
            }

            // Check if it's a global function
            if (env.getGlobal(func_name)) |global_val| {
                // For now, return the global value as-is
                // Full callable support would require compiler
                return try copyValue(allocator, global_val);
            }

            // Function not found
            const name_copy = try allocator.dupe(u8, func_name);
            return value_mod.Value{ .undefined = value_mod.Undefined{
                .name = name_copy,
                .behavior = env.undefined_behavior,
            } };
        }

        // Non-name function expressions require compiler to evaluate
        // Return undefined for now
        const name_copy = try allocator.dupe(u8, "call");
        return value_mod.Value{ .undefined = value_mod.Undefined{
            .name = name_copy,
            .behavior = ctx.environment.undefined_behavior,
        } };
    }

    /// Evaluate NSRef expression - namespace reference
    fn evalNSRef(self: *const Expression, node: *NSRef, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;
        // Resolve namespace from context
        const namespace_val = ctx.resolve(node.name);
        if (namespace_val == .undefined) {
            return exceptions.TemplateError.UndefinedError;
        }
        defer namespace_val.deinit(allocator);

        // Get attribute from namespace (typically a dict)
        if (namespace_val == .dict) {
            if (namespace_val.dict.get(node.attr)) |attr_val| {
                return try copyValue(allocator, attr_val);
            }
        }

        // Return undefined if attribute not found
        const attr_name_copy = try allocator.dupe(u8, node.attr);
        return value_mod.Value{ .undefined = value_mod.Undefined{
            .name = attr_name_copy,
            .behavior = ctx.environment.undefined_behavior,
        } };
    }

    /// Evaluate Concat expression - concatenate expressions as strings
    fn evalConcat(self: *const Expression, node: *Concat, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;
        var result = std.ArrayList(u8).empty;
        defer result.deinit(allocator);

        // Evaluate and concatenate all expressions
        for (node.nodes.items) |*expr| {
            const val = try expr.eval(ctx, allocator);
            defer val.deinit(allocator);

            const str = try val.toString(allocator);
            defer allocator.free(str);
            try result.appendSlice(allocator, str);
        }

        const result_str = try result.toOwnedSlice(allocator);
        return value_mod.Value{ .string = result_str };
    }

    /// Evaluate ImportedName expression - get imported name value
    fn evalImportedName(self: *const Expression, node: *ImportedName, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;
        // Imported names are resolved from context (from import statements)
        const val = ctx.resolve(node.importname);
        if (val == .undefined) {
            return exceptions.TemplateError.UndefinedError;
        }
        return try copyValue(allocator, val);
    }

    /// Evaluate ContextReference expression - get current template context
    fn evalContextReference(self: *const Expression, node: *ContextReference, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;
        _ = node;
        return semantics.contextToValue(allocator, ctx);
    }

    /// Evaluate DerivedContextReference expression - get current context including locals
    fn evalDerivedContextReference(self: *const Expression, node: *DerivedContextReference, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        _ = self;
        _ = node;
        return semantics.contextToValue(allocator, ctx);
    }

    /// Helper to copy a value (uses deepCopy)
    fn copyValue(allocator: std.mem.Allocator, val: value_mod.Value) !value_mod.Value {
        return try val.deepCopy(allocator);
    }

    /// Helper to get attribute from object
    fn getAttribute(obj: value_mod.Value, attr: []const u8, ctx: anytype, allocator: std.mem.Allocator) !value_mod.Value {
        // Handle undefined with chainable behavior
        if (obj == .undefined) {
            const u = obj.undefined;
            // Log access if logger is set
            u.logAccess("getAttribute");

            // Chainable mode returns undefined for chained access
            if (u.behavior == .chainable) {
                const attr_copy = try allocator.dupe(u8, attr);
                return value_mod.Value{ .undefined = value_mod.Undefined{
                    .name = attr_copy,
                    .behavior = .chainable,
                    .logger = u.logger,
                } };
            }
            // Strict mode raises error
            if (u.behavior == .strict) {
                return exceptions.TemplateError.UndefinedError;
            }
            // Other modes return undefined
            const attr_copy = try allocator.dupe(u8, attr);
            return value_mod.Value{ .undefined = value_mod.Undefined{
                .name = attr_copy,
                .behavior = u.behavior,
                .logger = u.logger,
            } };
        }

        // For dict, try to get key
        if (obj == .dict) {
            if (obj.dict.get(attr)) |val| {
                return try copyValue(allocator, val);
            }
        }

        // Handle string attributes (like .upper, .lower, etc.)
        if (obj == .string) {
            // String methods could be implemented here
            // For now, only dict attributes are supported
        }

        // Handle custom object types
        if (obj == .custom) {
            const custom = obj.custom;

            // Try to get field value first
            if (try custom.getField(attr, allocator)) |field_val| {
                return field_val;
            }

            // Try to get method as a callable
            if (try custom.getMethod(attr, allocator)) |method_fn| {
                // Wrap the method in a Callable value
                const callable = try allocator.create(value_mod.Callable);
                callable.* = value_mod.Callable{
                    .name = try allocator.dupe(u8, attr),
                    .is_async = false,
                    .callable_type = .function,
                    .func = method_fn,
                };
                return value_mod.Value{ .callable = callable };
            }

            // Field/method not found on custom object
            const name_copy = try allocator.dupe(u8, attr);
            const env = ctx.environment;
            return value_mod.Value{ .undefined = value_mod.Undefined{
                .name = name_copy,
                .behavior = env.undefined_behavior,
            } };
        }

        // Attribute not found - return undefined
        const name_copy = try allocator.dupe(u8, attr);
        const env = ctx.environment;
        return value_mod.Value{ .undefined = value_mod.Undefined{
            .name = name_copy,
            .behavior = env.undefined_behavior,
        } };
    }

    // Binary operator evaluation helpers
};
