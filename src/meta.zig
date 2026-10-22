//! Static analysis of a parsed template, without rendering it.
//!
//! The Zig answer to Python's `jinja2.meta`. Everything here walks an AST that
//! `Environment.fromString` already produced and answers questions about it —
//! no environment, no context, no output. `visitor.zig` walks the same tree to
//! *evaluate* it; this walks it to describe it.
//!
//! # Quick Start
//!
//! ```zig
//! var environment = jinja.Environment.init(allocator);
//! defer environment.deinit();
//!
//! const parsed = try environment.fromString("Hello {{ name }}", "greeting");
//! defer { parsed.deinit(allocator); allocator.destroy(parsed); }
//!
//! const wanted = try jinja.meta.findUndeclaredVariables(allocator, parsed);
//! defer jinja.meta.freeVariables(allocator, wanted);
//! // wanted == &.{"name"}
//! ```

const std = @import("std");
const nodes = @import("nodes.zig");

/// Names a template introduces for itself, and therefore never asks a caller for.
///
/// A `{% for item in items %}` body reads both `item` and `items`, but only
/// `items` has to come from outside — `item` is the loop's own. The same goes
/// for a `{% set %}` target, a `{% with %}` binding, a macro's parameters, and a
/// name imported from another template.
///
/// Scoped as a stack because Jinja's binding constructs nest: the frame a loop
/// pushes is popped at its `{% endfor %}`, so a name bound inside one is not
/// treated as bound after it.
const Scopes = struct {
    const Self = @This();

    allocator: std.mem.Allocator,

    /// Every name bound by an enclosing construct, innermost last.
    names: std.ArrayList([]const u8) = .empty,

    /// Where each open frame begins in `names`.
    frames: std.ArrayList(usize) = .empty,

    /// Releases both stacks.
    ///
    /// Parameters:
    /// - `self`: the scopes to tear down.
    ///
    /// Return: nothing. The names are borrowed from the AST and are not freed.
    fn deinit(self: *Self) void {
        self.names.deinit(self.allocator);
        self.frames.deinit(self.allocator);
    }

    /// Opens a frame.
    ///
    /// Parameters:
    /// - `self`: the scopes to push onto.
    ///
    /// Return: nothing on success; propagates allocation failures.
    fn push(self: *Self) !void {
        try self.frames.append(self.allocator, self.names.items.len);
    }

    /// Closes the innermost frame, forgetting everything it bound.
    ///
    /// Parameters:
    /// - `self`: the scopes to pop from.
    ///
    /// Return: nothing.
    fn pop(self: *Self) void {
        const mark = self.frames.pop() orelse return;
        self.names.shrinkRetainingCapacity(mark);
    }

    /// Binds a name in the innermost frame.
    ///
    /// Parameters:
    /// - `self`: the scopes to bind in.
    /// - `name`: the name, borrowed from the AST.
    ///
    /// Return: nothing on success; propagates allocation failures.
    fn bind(self: *Self, name: []const u8) !void {
        try self.names.append(self.allocator, name);
    }

    /// Whether any open frame binds `name`.
    ///
    /// Parameters:
    /// - `self`: the scopes to search.
    /// - `name`: the name to look for.
    ///
    /// Return: true when the template supplies it itself.
    fn bound(self: *const Self, name: []const u8) bool {
        for (self.names.items) |existing| {
            if (std.mem.eql(u8, existing, name)) return true;
        }
        return false;
    }
};

/// Collects the names a template reads but never binds.
const Collector = struct {
    const Self = @This();

    allocator: std.mem.Allocator,

    /// The answer, in first-appearance order and without duplicates.
    found: std.ArrayList([]const u8) = .empty,

    /// What the template binds for itself at this point in the walk.
    scopes: Scopes,

    /// Records `name` unless it is bound or already recorded.
    ///
    /// Order is first appearance rather than sorted, because a caller building a
    /// form wants the fields in the order the prose reads.
    ///
    /// Parameters:
    /// - `self`: the collector to record into.
    /// - `name`: the name read, borrowed from the AST.
    ///
    /// Return: nothing on success; propagates allocation failures.
    fn record(self: *Self, name: []const u8) !void {
        if (self.scopes.bound(name)) return;

        for (self.found.items) |existing| {
            if (std.mem.eql(u8, existing, name)) return;
        }

        try self.found.append(self.allocator, name);
    }
};

/// The variables a template reads without supplying them itself.
///
/// What a caller must provide for the template to render under
/// `UndefinedBehavior.strict`. Loop targets, `{% set %}` and `{% with %}`
/// bindings, macro parameters and imported names are excluded — the template
/// introduces those — and so are filter and test names, which are looked up in
/// the environment's registries rather than the context.
///
/// A name read *before* the statement that binds it is still reported, because
/// at that point in the render it genuinely does come from the caller.
///
/// Parameters:
/// - `allocator`: allocator for the returned list; the names inside it are
///   borrowed from `template` and live as long as it does.
/// - `template`: a template parsed by `Environment.fromString`.
///
/// Return: the names, in first appearance order and without duplicates. Free it
/// with `freeVariables`. Propagates allocation failures.
pub fn findUndeclaredVariables(allocator: std.mem.Allocator, template: *nodes.Template) ![][]const u8 {
    var collector = Collector{
        .allocator = allocator,
        .scopes = .{ .allocator = allocator },
    };
    defer collector.scopes.deinit();
    errdefer collector.found.deinit(allocator);

    try collector.scopes.push();
    defer collector.scopes.pop();

    for (template.body.items) |stmt| try walkStmt(&collector, stmt);

    return collector.found.toOwnedSlice(allocator);
}

/// Releases a list from `findUndeclaredVariables`.
///
/// Only the list itself: every name in it points into the template's own
/// storage and is freed with the template.
///
/// Parameters:
/// - `allocator`: the allocator the list came from.
/// - `variables`: the list to release.
///
/// Return: nothing.
pub fn freeVariables(allocator: std.mem.Allocator, variables: [][]const u8) void {
    allocator.free(variables);
}

/// Walks one statement.
///
/// The error set is spelled out rather than inferred: `walkStmt`, `walkExpr` and
/// `walkExprMap` call each other, and Zig cannot infer a set around a cycle.
/// Allocation is the only thing any of them can fail at.
///
/// `Stmt` is a base struct carrying a tag rather than a union, so every arm is
/// reached by `@ptrCast` on that tag — the shape `nodes.deinitStmt` already
/// uses. The switch is exhaustive on purpose: a tag added upstream must fail to
/// compile here rather than silently drop whatever it contains.
///
/// Parameters:
/// - `collector`: where read names are recorded.
/// - `stmt`: the statement to walk.
///
/// Return: nothing on success; propagates allocation failures.
fn walkStmt(collector: *Collector, stmt: *nodes.Stmt) std.mem.Allocator.Error!void {
    switch (stmt.tag) {
        .output => {
            const node: *nodes.Output = @ptrCast(@alignCast(stmt));
            for (node.nodes.items) |expr| try walkExpr(collector, expr);
        },

        .for_loop => {
            const node: *nodes.For = @ptrCast(@alignCast(stmt));

            // The iterable is read in the enclosing scope; the target is bound
            // only for the body. `{% for item in items %}` wants `items`.
            try walkExpr(collector, node.iter);

            try collector.scopes.push();
            defer collector.scopes.pop();

            try bindTarget(collector, node.target);

            // Jinja gives every loop body a `loop` object of its own.
            try collector.scopes.bind("loop");

            if (node.test_expr) |expr| try walkExpr(collector, expr);
            for (node.body.items) |child| try walkStmt(collector, child);
            for (node.else_body.items) |child| try walkStmt(collector, child);
        },

        .if_stmt => {
            const node: *nodes.If = @ptrCast(@alignCast(stmt));

            try walkExpr(collector, node.condition);
            for (node.body.items) |child| try walkStmt(collector, child);

            for (node.elif_conditions.items) |expr| try walkExpr(collector, expr);
            for (node.elif_bodies.items) |body| {
                for (body.items) |child| try walkStmt(collector, child);
            }

            for (node.else_body.items) |child| try walkStmt(collector, child);
        },

        .block => {
            const node: *nodes.Block = @ptrCast(@alignCast(stmt));
            for (node.body.items) |child| try walkStmt(collector, child);
        },

        .extends => {
            const node: *nodes.Extends = @ptrCast(@alignCast(stmt));
            try walkExpr(collector, node.template);
        },

        .include => {
            const node: *nodes.Include = @ptrCast(@alignCast(stmt));
            try walkExpr(collector, node.template);
        },

        .import => {
            const node: *nodes.Import = @ptrCast(@alignCast(stmt));
            try walkExpr(collector, node.template);
            // `{% import "x" as helpers %}` binds `helpers` from here on.
            try collector.scopes.bind(node.target);
        },

        .from_import => {
            const node: *nodes.FromImport = @ptrCast(@alignCast(stmt));
            try walkExpr(collector, node.template);
            for (node.imports.items) |name| try collector.scopes.bind(name);
        },

        .macro => {
            const node: *nodes.Macro = @ptrCast(@alignCast(stmt));

            // The macro's own name is callable afterwards; its parameters are
            // bound only inside it, and a parameter default is evaluated in the
            // enclosing scope.
            try collector.scopes.bind(node.name);

            for (node.args.items) |arg| {
                if (arg.default_value) |expr| try walkExpr(collector, expr);
            }

            try collector.scopes.push();
            defer collector.scopes.pop();

            for (node.args.items) |arg| try collector.scopes.bind(arg.name);
            if (node.catch_varargs) try collector.scopes.bind("varargs");
            if (node.catch_kwargs) try collector.scopes.bind("kwargs");

            for (node.body.items) |child| try walkStmt(collector, child);
        },

        .call => {
            const node: *nodes.Call = @ptrCast(@alignCast(stmt));
            try walkExpr(collector, node.macro_expr);
            for (node.args.items) |expr| try walkExpr(collector, expr);
            try walkExprMap(collector, node.kwargs);
        },

        .call_block => {
            const node: *nodes.CallBlock = @ptrCast(@alignCast(stmt));
            try walkExpr(collector, node.call_expr);
            for (node.body.items) |child| try walkStmt(collector, child);
        },

        .set => {
            const node: *nodes.Set = @ptrCast(@alignCast(stmt));

            // The value is read before the name is bound, so `{% set x = x %}`
            // correctly reports the outer `x`.
            try walkExpr(collector, node.value);
            if (node.body) |body| {
                for (body.items) |child| try walkStmt(collector, child);
            }

            // `{% set ns.attr = … %}` assigns through an existing namespace
            // rather than introducing a name, so the namespace itself is a read.
            if (node.target_attr != null) {
                try collector.record(node.name);
            } else {
                try collector.scopes.bind(node.name);
            }
        },

        .with => {
            const node: *nodes.With = @ptrCast(@alignCast(stmt));

            // Values are evaluated outside the block they bind.
            for (node.values.items) |expr| try walkExpr(collector, expr);

            try collector.scopes.push();
            defer collector.scopes.pop();

            for (node.targets.items) |name| try collector.scopes.bind(name);
            for (node.body.items) |child| try walkStmt(collector, child);
        },

        .filter_block => {
            const node: *nodes.FilterBlock = @ptrCast(@alignCast(stmt));
            try walkFilterChain(collector, node.filter_expr);
            for (node.body.items) |child| try walkStmt(collector, child);
        },

        .autoescape => {
            const node: *nodes.Autoescape = @ptrCast(@alignCast(stmt));
            try walkExpr(collector, node.enabled);
            for (node.body.items) |child| try walkStmt(collector, child);
        },

        .expr_stmt => {
            const node: *nodes.ExprStmt = @ptrCast(@alignCast(stmt));
            try walkExpr(collector, node.node);
        },

        // Nothing to read: a comment carries text, and the loop-control and
        // debug statements carry no expression at all.
        .comment, .continue_stmt, .break_stmt, .debug_stmt => {},
    }
}

/// Binds whatever names a `{% for %}` target introduces.
///
/// A target is a single name or a list of them — `{% for k, v in pairs %}` — and
/// neither is a read.
///
/// Parameters:
/// - `collector`: whose scopes the names are bound in.
/// - `target`: the loop target expression.
///
/// Return: nothing on success; propagates allocation failures.
fn bindTarget(collector: *Collector, target: nodes.Expression) std.mem.Allocator.Error!void {
    switch (target) {
        .name => |name| try collector.scopes.bind(name.name),
        .list_literal => |list| {
            for (list.elements.items) |element| try bindTarget(collector, element);
        },
        // Anything else is not a binding form; walking it keeps a read inside
        // it — `{% for x in y %}` with an odd target — from being lost.
        else => try walkExpr(collector, target),
    }
}

/// Walks a `{% filter %}` head without mistaking the filter for a variable.
///
/// `{% filter upper %}` parses `upper` as an ordinary `Name`, indistinguishable
/// at the AST level from a variable read — but `Compiler.visitFilterBlock`
/// resolves it through `Environment.getFilter`, never through the context. So
/// the chain's base name is skipped, while any argument in it is a real read:
/// `{% filter join(sep) %}` wants `sep`.
///
/// Parameters:
/// - `collector`: where read names are recorded.
/// - `expr`: the filter block's head expression.
///
/// Return: nothing on success; propagates allocation failures.
fn walkFilterChain(collector: *Collector, expr: nodes.Expression) std.mem.Allocator.Error!void {
    switch (expr) {
        .name => {},
        .filter => |node| {
            try walkFilterChain(collector, node.node);
            for (node.args.items) |arg| try walkExpr(collector, arg);
            try walkExprMap(collector, node.kwargs);
        },
        .call_expr => |node| {
            try walkFilterChain(collector, node.func);
            for (node.args.items) |arg| try walkExpr(collector, arg);
            try walkExprMap(collector, node.kwargs);
        },
        else => try walkExpr(collector, expr),
    }
}

/// Walks one expression.
///
/// Parameters:
/// - `collector`: where read names are recorded.
/// - `expr`: the expression to walk.
///
/// Return: nothing on success; propagates allocation failures.
fn walkExpr(collector: *Collector, expr: nodes.Expression) std.mem.Allocator.Error!void {
    switch (expr) {
        .name => |node| {
            // `.store` and `.param` are bindings the enclosing statement has
            // already dealt with; only a load comes from the caller.
            if (node.ctx == .load) try collector.record(node.name);
        },

        // A namespace reference reads the namespace, never the attribute.
        .nsref => |node| try collector.record(node.name),

        .string_literal, .integer_literal, .float_literal, .boolean_literal, .null_literal => {},

        .list_literal => |node| {
            for (node.elements.items) |element| try walkExpr(collector, element);
        },

        .dict_literal => |node| {
            for (node.keys.items) |key| try walkExpr(collector, key);
            for (node.values.items) |val| try walkExpr(collector, val);
        },

        .bin_expr => |node| {
            try walkExpr(collector, node.left);
            try walkExpr(collector, node.right);
        },

        .unary_expr => |node| try walkExpr(collector, node.node),

        // The filter's own name is resolved in the environment's registry, not
        // in the context, so it is not a variable. Its arguments are.
        .filter => |node| {
            try walkExpr(collector, node.node);
            for (node.args.items) |arg| try walkExpr(collector, arg);
            try walkExprMap(collector, node.kwargs);
        },

        // Likewise a test name: `x is divisibleby 3` reads `x`, not `divisibleby`.
        .test_expr => |node| {
            try walkExpr(collector, node.node);
            for (node.args.items) |arg| try walkExpr(collector, arg);
        },

        // An attribute is a key into a value, not a name of its own.
        .getattr => |node| try walkExpr(collector, node.node),

        .getitem => |node| {
            try walkExpr(collector, node.node);
            try walkExpr(collector, node.arg);
        },

        // Source order, not field order: `{{ a if b else c }}` reads a, b, c on
        // the page, and the documented contract is first appearance — which is
        // the order a caller building a form wants its fields in.
        .cond_expr => |node| {
            try walkExpr(collector, node.true_expr);
            try walkExpr(collector, node.condition);
            try walkExpr(collector, node.false_expr);
        },

        .call_expr => |node| {
            try walkExpr(collector, node.func);
            for (node.args.items) |arg| try walkExpr(collector, arg);
            try walkExprMap(collector, node.kwargs);
        },

        .slice => |node| {
            if (node.start) |part| try walkExpr(collector, part);
            if (node.stop) |part| try walkExpr(collector, part);
            if (node.step) |part| try walkExpr(collector, part);
        },

        .concat => |node| {
            for (node.nodes.items) |part| try walkExpr(collector, part);
        },

        // Environment and extension attributes are resolved off the environment,
        // and the context references are the whole context rather than a name in
        // it. An imported or internal name was introduced by the compiler.
        .environment_attribute,
        .extension_attribute,
        .imported_name,
        .internal_name,
        .context_reference,
        .derived_context_reference,
        => {},
    }
}

/// Walks every value of a keyword-argument map.
///
/// Parameters:
/// - `collector`: where read names are recorded.
/// - `map`: the keyword arguments; keys are argument names, not variables.
///
/// Return: nothing on success; propagates allocation failures.
fn walkExprMap(collector: *Collector, map: std.StringHashMap(nodes.Expression)) std.mem.Allocator.Error!void {
    var entries = map.iterator();
    while (entries.next()) |entry| try walkExpr(collector, entry.value_ptr.*);
}
