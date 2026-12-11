const std = @import("std");
const zigjinja = @import("zigjinja");
const environment = zigjinja.environment;
const compiler = zigjinja.compiler;
const context = zigjinja.context;
const nodes = zigjinja.nodes;
const value = zigjinja.value;

test "visit string literal" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const string_lit = try allocator.create(nodes.StringLiteral);
    string_lit.* = try nodes.StringLiteral.init(allocator, "hello", 1, "test");
    defer {
        string_lit.deinit(allocator);
        allocator.destroy(string_lit);
    }

    var comp = compiler.Compiler.init(&env, "test", allocator);
    defer comp.deinit();

    var frame = compiler.Frame.init("test", null, allocator);
    defer frame.deinit();

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();
    var ctx = try context.Context.init(&env, vars, "test", allocator);
    defer ctx.deinit();

    var expr = nodes.Expression{ .string_literal = string_lit };
    var result = try comp.visitExpression(&expr, &frame, &ctx);
    defer result.deinit(allocator);

    try std.testing.expect(result == .string);
    try std.testing.expectEqualStrings("hello", result.string);
}

test "visit integer literal" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const int_lit = try allocator.create(nodes.IntegerLiteral);
    int_lit.* = nodes.IntegerLiteral.init(1, "test", 42);
    defer {
        int_lit.deinit(allocator);
        allocator.destroy(int_lit);
    }

    var comp = compiler.Compiler.init(&env, "test", allocator);
    defer comp.deinit();

    var frame = compiler.Frame.init("test", null, allocator);
    defer frame.deinit();

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();
    var ctx = try context.Context.init(&env, vars, "test", allocator);
    defer ctx.deinit();

    var expr = nodes.Expression{ .integer_literal = int_lit };
    var result = try comp.visitExpression(&expr, &frame, &ctx);
    defer result.deinit(allocator);

    try std.testing.expect(result == .integer);
    try std.testing.expect(result.integer == 42);
}

test "visit boolean literal" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const bool_lit = try allocator.create(nodes.BooleanLiteral);
    bool_lit.* = nodes.BooleanLiteral.init(1, "test", true);
    defer {
        bool_lit.deinit(allocator);
        allocator.destroy(bool_lit);
    }

    var comp = compiler.Compiler.init(&env, "test", allocator);
    defer comp.deinit();

    var frame = compiler.Frame.init("test", null, allocator);
    defer frame.deinit();

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();
    var ctx = try context.Context.init(&env, vars, "test", allocator);
    defer ctx.deinit();

    var expr = nodes.Expression{ .boolean_literal = bool_lit };
    var result = try comp.visitExpression(&expr, &frame, &ctx);
    defer result.deinit(allocator);

    try std.testing.expect(result == .boolean);
    try std.testing.expect(result.boolean == true);
}

test "visit name expression resolves variable" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const name_node = try allocator.create(nodes.Name);
    name_node.* = try nodes.Name.init(allocator, "test_var", .load, 1, "test");
    defer {
        name_node.deinit(allocator);
        allocator.destroy(name_node);
    }

    var comp = compiler.Compiler.init(&env, "test", allocator);
    defer comp.deinit();

    var frame = compiler.Frame.init("test", null, allocator);
    defer frame.deinit();

    // Set variable in context
    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();
    const name_copy = try allocator.dupe(u8, "test_var");
    defer allocator.free(name_copy);
    const val_copy = try allocator.dupe(u8, "test_value");
    // We own val_copy - context doesn't free it because owns_vars=false
    defer allocator.free(val_copy);
    try vars.put(name_copy, value.Value{ .string = val_copy });

    var ctx = try context.Context.init(&env, vars, "test", allocator);
    defer ctx.deinit();

    var expr = nodes.Expression{ .name = name_node };
    var result = try comp.visitExpression(&expr, &frame, &ctx);
    // visitExpression returns a deep copy - caller owns it and must clean it up
    defer result.deinit(allocator);

    try std.testing.expect(result == .string);
    try std.testing.expectEqualStrings("test_value", result.string);
}

test "visit binary addition expression" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const left_lit = try allocator.create(nodes.IntegerLiteral);
    left_lit.* = nodes.IntegerLiteral.init(1, "test", 10);
    // Don't defer free - bin_expr owns it

    const right_lit = try allocator.create(nodes.IntegerLiteral);
    right_lit.* = nodes.IntegerLiteral.init(1, "test", 20);
    // Don't defer free - bin_expr owns it

    const bin_expr = try allocator.create(nodes.BinExpr);
    bin_expr.* = nodes.BinExpr{
        .base = nodes.Node{ .lineno = 1, .filename = "test", .environment = null },
        .left = nodes.Expression{ .integer_literal = left_lit },
        .right = nodes.Expression{ .integer_literal = right_lit },
        .op = .ADD,
    };
    // bin_expr.deinit will free left_lit and right_lit
    defer {
        bin_expr.deinit(allocator);
        allocator.destroy(bin_expr);
    }

    var comp = compiler.Compiler.init(&env, "test", allocator);
    defer comp.deinit();

    var frame = compiler.Frame.init("test", null, allocator);
    defer frame.deinit();

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();
    var ctx = try context.Context.init(&env, vars, "test", allocator);
    defer ctx.deinit();

    var expr = nodes.Expression{ .bin_expr = bin_expr };
    var result = try comp.visitExpression(&expr, &frame, &ctx);
    defer result.deinit(allocator);

    try std.testing.expect(result == .integer);
    try std.testing.expect(result.integer == 30);
}

test "visit output statement with plain text" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const output = try allocator.create(nodes.Output);
    output.* = try nodes.Output.initPlainText(allocator, "Hello", 1, "test");
    defer {
        output.deinit(allocator);
        allocator.destroy(output);
    }

    var comp = compiler.Compiler.init(&env, "test", allocator);
    defer comp.deinit();

    var frame = compiler.Frame.init("test", null, allocator);
    defer frame.deinit();

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();
    var ctx = try context.Context.init(&env, vars, "test", allocator);
    defer ctx.deinit();

    const result = try comp.visitOutput(output, &frame, &ctx);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("Hello", result);
}

test "renderWithOptions basic rendering" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    // Note: env.deinit() will clean up cached templates
    defer env.deinit();

    // Create a simple template (will be cached by environment)
    const template = try env.fromString("Hello {{ name }}!", "test");
    // Don't deinit template - it's managed by the cache

    // Compile it
    var comp = compiler.Compiler.init(&env, "test", allocator);
    defer comp.deinit();
    var compiled = try comp.compile(template, false);
    defer compiled.deinit();

    // Create context with a variable
    var vars = std.StringHashMap(value.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }
    const name_str = try allocator.dupe(u8, "World");
    try vars.put("name", value.Value{ .string = name_str });
    var ctx = try context.Context.init(&env, vars, "test", allocator);
    defer ctx.deinit();

    // Render with options (no timeout, no tracing)
    const result = try compiled.renderWithOptions(&ctx, allocator, .{});
    defer allocator.free(result);

    try std.testing.expectEqualStrings("Hello World!", result);
}

test "renderWithOptions with timeout succeeds for quick templates" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    // Note: env.deinit() will clean up cached templates
    defer env.deinit();

    // Create a simple template (will be cached by environment)
    const template = try env.fromString("Quick: {{ 1 + 2 }}", "test");
    // Don't deinit template - it's managed by the cache

    // Compile it
    var comp = compiler.Compiler.init(&env, "test", allocator);
    defer comp.deinit();
    var compiled = try comp.compile(template, false);
    defer compiled.deinit();

    // Create empty context
    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();
    var ctx = try context.Context.init(&env, vars, "test", allocator);
    defer ctx.deinit();

    // Render with generous timeout (should succeed)
    const result = try compiled.renderWithOptions(&ctx, allocator, .{
        .timeout_ms = 10000, // 10 second timeout
        .debug_trace = false,
    });
    defer allocator.free(result);

    try std.testing.expectEqualStrings("Quick: 3", result);
}

/// Render `source` with `options` through the bytecode VM and through the AST,
/// expecting both to fail with `expected`.
///
/// - `source`: The template.
/// - `options`: The limits to render under.
/// - `expected`: The error both paths must return.
fn expectLimit(source: []const u8, options: environment.RenderOptions, expected: anyerror) !void {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();
    const template = try env.fromString(source, "limits");

    for ([_]bool{ true, false }) |use_bytecode| {
        var comp = compiler.Compiler.init(&env, "limits", allocator);
        defer comp.deinit();
        var compiled = try comp.compile(template, use_bytecode);
        defer compiled.deinit();

        var vars = std.StringHashMap(value.Value).init(allocator);
        defer vars.deinit();
        var ctx = try context.Context.init(&env, vars, "limits", allocator);
        defer ctx.deinit();

        try std.testing.expectError(expected, compiled.renderWithOptions(&ctx, allocator, options));
    }
}

test "renderWithOptions stops a macro that calls itself at max_depth" {
    try expectLimit("{% macro f(n) %}{{ f(n) }}{% endmacro %}{{ f(1) }}", .{ .max_depth = 32 }, error.LimitExceeded);
}

test "renderWithOptions stops nested loops at timeout_ms" {
    try expectLimit("{% for i in range(20000) %}{% for j in range(20000) %}{% endfor %}{% endfor %}", .{ .timeout_ms = 50 }, error.TimeoutError);
}

test "renderWithOptions stops a render that allocates past max_bytes" {
    try expectLimit("{% for i in range(1000000) %}{{ i }}{% endfor %}", .{ .max_bytes = 1024 * 1024 }, error.LimitExceeded);
}

test "renderWithOptions leaves a render within its limits alone" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();
    const template = try env.fromString("{% macro f(n) %}{% if n > 0 %}{{ n }}{{ f(n - 1) }}{% endif %}{% endmacro %}{{ f(5) }}", "limits");

    var comp = compiler.Compiler.init(&env, "limits", allocator);
    defer comp.deinit();
    var compiled = try comp.compile(template, true);
    defer compiled.deinit();

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();
    var ctx = try context.Context.init(&env, vars, "limits", allocator);
    defer ctx.deinit();

    const result = try compiled.renderWithOptions(&ctx, allocator, .{ .timeout_ms = 10000, .max_depth = 32, .max_bytes = 1024 * 1024 });
    defer allocator.free(result);
    try std.testing.expectEqualStrings("54321", result);
}

/// Render `source` through `Runtime.renderString` with llama.cpp semantics
/// set as `llama`, no variables bound.
///
/// - `allocator`: Owns the returned text.
/// - `source`: The template.
/// - `llama`: The value of `Environment.llama_cpp_semantics`.
/// - Returns: The rendered text, owned by the caller.
fn renderLlama(allocator: std.mem.Allocator, source: []const u8, llama: bool) ![]const u8 {
    var env = environment.Environment.init(allocator);
    defer env.deinit();
    env.llama_cpp_semantics = llama;
    var rt = zigjinja.runtime.Runtime.init(&env, allocator);
    defer rt.deinit();
    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();
    return rt.renderString(source, vars, "llama");
}

test "llama mode always compiles to the AST path" {
    const allocator = std.testing.allocator;
    var env = environment.Environment.init(allocator);
    defer env.deinit();

    for ([_]bool{ false, true }) |llama| {
        env.llama_cpp_semantics = llama;
        // The environment's template cache owns the parsed template.
        const template = try env.fromString("{{ 1 + 2 }}", "backend");
        var compiled = try compiler.compile(&env, template, "backend", allocator);
        defer compiled.deinit();
        try std.testing.expectEqual(!llama, compiled.bytecode != null);
    }
}

test "a call with keywords compiles to bytecode only for a macro the VM can pass them to" {
    const allocator = std.testing.allocator;
    var env = zigjinja.environment.Environment.init(allocator);
    defer env.deinit();
    var vars = std.StringHashMap(zigjinja.value.Value).init(allocator);
    defer vars.deinit();

    const cases = [_]struct { source: []const u8, bytecode: bool, expected: []const u8 }{
        // the VM's keyword call reaches macros only, so these would render ""
        .{ .source = "{% set ns = namespace(a=1) %}{{ ns.a }}", .bytecode = false, .expected = "1" },
        .{ .source = "{{ dict(a=1) | tojson }}", .bytecode = false, .expected = "{\"a\": 1}" },
        // a macro called with keywords keeps bytecode, before or after its definition
        .{ .source = "{% macro m(x) %}<{{ x }}>{% endmacro %}{{ m(x=1) }}", .bytecode = true, .expected = "<1>" },
        .{ .source = "{% macro a() %}{{ b(x=2) }}{% endmacro %}{% macro b(x) %}[{{ x }}]{% endmacro %}{{ a() }}", .bytecode = true, .expected = "[2]" },
        // a call block's keywords would be dropped by the VM's caller call
        .{ .source = "{% macro m(x, y=0) %}[{{ caller() }}{{ x }}{{ y }}]{% endmacro %}{% call m(1, y=2) %}c{% endcall %}", .bytecode = false, .expected = "[c12]" },
        .{ .source = "{% macro m(x, y=0) %}[{{ caller() }}{{ x }}{{ y }}]{% endmacro %}{% call m(1) %}c{% endcall %}", .bytecode = true, .expected = "[c10]" },
    };
    for (cases) |case| {
        // The environment's template cache owns the parsed template.
        const template = try env.fromString(case.source, "keywords");
        var compiled = try zigjinja.compiler.compile(&env, template, "keywords", allocator);
        defer compiled.deinit();
        try std.testing.expectEqual(case.bytecode, compiled.bytecode != null);

        var ctx = try zigjinja.context.Context.init(&env, vars, "keywords", allocator);
        defer ctx.deinit();
        const out = try compiled.render(&ctx, allocator);
        defer allocator.free(out);
        try std.testing.expectEqualStrings(case.expected, out);
    }
}

test "llama mode joins with ~ only when one side of the first pair is a string" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "{{ none ~ 'x' }}", .expected = "x" },
        .{ .source = "{{ 'x' ~ missing }}", .expected = "x" },
        .{ .source = "{{ 'x' ~ none ~ 1 }}", .expected = "x1" },
        .{ .source = "{{ [1] ~ 'x' }}", .expected = "[1]x" },
    };
    for (cases) |case| {
        const out = try renderLlama(allocator, case.source, true);
        defer allocator.free(out);
        try std.testing.expectEqualStrings(case.expected, out);
    }
    for ([_][]const u8{ "{{ none ~ none }}", "{{ missing ~ 5 }}", "{{ 1 ~ 2 }}", "{{ 1 ~ 2 ~ 'x' }}" }) |source| {
        try std.testing.expectError(error.RuntimeError, renderLlama(allocator, source, true));
    }
    // Jinja2's `~` is unchanged outside llama mode.
    const out = try renderLlama(allocator, "{{ 1 ~ 2 }}", false);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("12", out);
}

test "llama mode filters an undefined with its builtins" {
    const allocator = std.testing.allocator;
    const out = try renderLlama(allocator, "[{{ missing | upper }}{{ missing | title }}]", true);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("[]", out);
}

test "llama mode resolves an unknown name without allocating" {
    const allocator = std.testing.allocator;
    var env = environment.Environment.init(allocator);
    defer env.deinit();
    env.llama_cpp_semantics = true;

    const name_node = try allocator.create(nodes.Name);
    name_node.* = try nodes.Name.init(allocator, "missing", .load, 1, "test");
    defer {
        name_node.deinit(allocator);
        allocator.destroy(name_node);
    }
    var comp = compiler.Compiler.init(&env, "test", allocator);
    defer comp.deinit();
    var frame = compiler.Frame.init("test", null, allocator);
    defer frame.deinit();
    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();
    var ctx = try context.Context.init(&env, vars, "test", allocator);
    defer ctx.deinit();

    var expr = nodes.Expression{ .name = name_node };
    const result = try comp.visitExpression(&expr, &frame, &ctx);
    defer result.deinit(allocator);
    try std.testing.expect(result == .undefined);
    try std.testing.expectEqualStrings("missing", result.undefined.name);
}

test "stats never credit a bound value with what a later value at its old address did" {
    const allocator = std.testing.allocator;
    var env = environment.Environment.init(allocator);
    defer env.deinit();
    // Statistics are recorded on the AST path, which llama mode forces.
    env.llama_cpp_semantics = true;
    var record = zigjinja.stats.Stats.init(allocator);
    defer record.deinit();
    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();
    const bound: value.Value = .{ .string = "hello" };
    try vars.put("x", bound);

    zigjinja.stats.active = &record;
    defer zigjinja.stats.active = null;
    var rt = zigjinja.runtime.Runtime.init(&env, allocator);
    defer rt.deinit();
    // `x`'s copy is freed as the arena's newest allocation; the literal is
    // allocated next, where the copy was.
    const out = try rt.renderString("{% if x %}{% endif %}{{ 'abc' is string }}", vars, "probe");
    defer allocator.free(out);

    try std.testing.expectEqualStrings("true", out);
    try std.testing.expect(record.isUsed(bound));
    try std.testing.expect(!record.hasOp(bound, "test_is_string"));
}

test "a bytecode template renders on the AST while provenance or stats are active" {
    const allocator = std.testing.allocator;
    var env = environment.Environment.init(allocator);
    defer env.deinit();
    // The environment's template cache owns the parsed template.
    const template = try env.fromString("A{{ x }}", "records");
    var compiled = try compiler.compile(&env, template, "records", allocator);
    defer compiled.deinit();
    try std.testing.expect(compiled.bytecode != null);

    // Input marks survive: the VM writes none, so input would read as template text.
    {
        var record = zigjinja.provenance.Provenance.init(allocator);
        defer record.deinit();
        var vars = std.StringHashMap(value.Value).init(allocator);
        defer vars.deinit();
        try vars.put("x", .{ .string = try record.markInput("hi") });
        zigjinja.provenance.active = &record;
        defer zigjinja.provenance.active = null;
        var ctx = try context.Context.init(&env, vars, "records", allocator);
        defer ctx.deinit();
        const out = try compiled.render(&ctx, allocator);
        defer allocator.free(out);
        const text = try record.decode(out);
        try std.testing.expectEqualStrings("Ahi", text);
        try std.testing.expect(record.anyInput(text));
        try std.testing.expect(!record.allInput(text));
    }

    // Usage is recorded: the VM records none, so the template would look unused.
    {
        var record = zigjinja.stats.Stats.init(allocator);
        defer record.deinit();
        var vars = std.StringHashMap(value.Value).init(allocator);
        defer vars.deinit();
        const bound: value.Value = .{ .string = "hi" };
        try vars.put("x", bound);
        zigjinja.stats.active = &record;
        defer zigjinja.stats.active = null;
        var ctx = try context.Context.init(&env, vars, "records", allocator);
        defer ctx.deinit();
        const out = try compiled.render(&ctx, allocator);
        defer allocator.free(out);
        try std.testing.expectEqualStrings("Ahi", out);
        try std.testing.expect(record.isUsed(bound));
    }
}
