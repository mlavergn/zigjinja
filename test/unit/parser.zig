const std = @import("std");
const zigjinja = @import("zigjinja");
const environment = zigjinja.environment;
const parser = zigjinja.parser;
const lexer = zigjinja.lexer;
const nodes = zigjinja.nodes;

/// Renders `source` with no variables and asserts the output.
fn expectRenders(expected: []const u8, source: []const u8) !void {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var runtime = zigjinja.runtime.Runtime.init(&env, allocator);
    defer runtime.deinit();

    var vars = std.StringHashMap(zigjinja.Value).init(allocator);
    defer vars.deinit();

    const output = try runtime.renderString(source, vars, "parser-test");
    defer allocator.free(output);

    try std.testing.expectEqualStrings(expected, output);
}

/// Asserts `source` fails to parse rather than rendering something shorter.
fn expectSyntaxError(source: []const u8) !void {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var runtime = zigjinja.runtime.Runtime.init(&env, allocator);
    defer runtime.deinit();

    var vars = std.StringHashMap(zigjinja.Value).init(allocator);
    defer vars.deinit();

    try std.testing.expectError(error.SyntaxError, runtime.renderString(source, vars, "parser-test"));
}

test "parse plain text" {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const source = "Hello, World!";
    var lex = lexer.Lexer.init(&env, source, "test");
    const stream = try lex.tokenize(allocator);
    defer allocator.free(stream.tokens);

    var p = parser.Parser.init(&env, stream, "test", allocator);
    const template = try p.parse();
    defer {
        template.deinit(allocator);
        allocator.destroy(template);
    }

    try std.testing.expect(template.body.items.len == 1);
    const stmt = template.body.items[0];
    try std.testing.expect(stmt.tag == .output);
    const output: *nodes.Output = @ptrCast(@alignCast(stmt));
    try std.testing.expectEqualStrings("Hello, World!", output.content);
}

test "parse string literal expression" {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const source = "{{ 'hello' }}";
    var lex = lexer.Lexer.init(&env, source, "test");
    const stream = try lex.tokenize(allocator);
    defer allocator.free(stream.tokens);

    var p = parser.Parser.init(&env, stream, "test", allocator);
    const template = try p.parse();
    defer {
        template.deinit(allocator);
        allocator.destroy(template);
    }

    try std.testing.expect(template.body.items.len == 1);
    const stmt = template.body.items[0];
    try std.testing.expect(stmt.tag == .output);
    const output: *nodes.Output = @ptrCast(@alignCast(stmt));
    try std.testing.expect(output.nodes.items.len == 1);
    try std.testing.expect(output.nodes.items[0] == .string_literal);
}

test "parse integer literal expression" {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const source = "{{ 42 }}";
    var lex = lexer.Lexer.init(&env, source, "test");
    const stream = try lex.tokenize(allocator);
    defer allocator.free(stream.tokens);

    var p = parser.Parser.init(&env, stream, "test", allocator);
    const template = try p.parse();
    defer {
        template.deinit(allocator);
        allocator.destroy(template);
    }

    try std.testing.expect(template.body.items.len == 1);
    const stmt = template.body.items[0];
    try std.testing.expect(stmt.tag == .output);
    const output: *nodes.Output = @ptrCast(@alignCast(stmt));
    try std.testing.expect(output.nodes.items.len == 1);
    try std.testing.expect(output.nodes.items[0] == .integer_literal);
    const int_lit = output.nodes.items[0].integer_literal;
    try std.testing.expect(int_lit.value == 42);
}

test "parse boolean literal expression" {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const source = "{{ true }}";
    var lex = lexer.Lexer.init(&env, source, "test");
    const stream = try lex.tokenize(allocator);
    defer allocator.free(stream.tokens);

    var p = parser.Parser.init(&env, stream, "test", allocator);
    const template = try p.parse();
    defer {
        template.deinit(allocator);
        allocator.destroy(template);
    }

    try std.testing.expect(template.body.items.len == 1);
    const stmt = template.body.items[0];
    try std.testing.expect(stmt.tag == .output);
    const output: *nodes.Output = @ptrCast(@alignCast(stmt));
    try std.testing.expect(output.nodes.items.len == 1);
    try std.testing.expect(output.nodes.items[0] == .boolean_literal);
    const bool_lit = output.nodes.items[0].boolean_literal;
    try std.testing.expect(bool_lit.value == true);
}

test "parse name expression" {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const source = "{{ name }}";
    var lex = lexer.Lexer.init(&env, source, "test");
    const stream = try lex.tokenize(allocator);
    defer allocator.free(stream.tokens);

    var p = parser.Parser.init(&env, stream, "test", allocator);
    const template = try p.parse();
    defer {
        template.deinit(allocator);
        allocator.destroy(template);
    }

    try std.testing.expect(template.body.items.len == 1);
    const stmt = template.body.items[0];
    try std.testing.expect(stmt.tag == .output);
    const output: *nodes.Output = @ptrCast(@alignCast(stmt));
    try std.testing.expect(output.nodes.items.len == 1);
    try std.testing.expect(output.nodes.items[0] == .name);
    const name_expr = output.nodes.items[0].name;
    try std.testing.expectEqualStrings("name", name_expr.name);
}

test "parse binary addition expression" {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const source = "{{ 1 + 2 }}";
    var lex = lexer.Lexer.init(&env, source, "test");
    const stream = try lex.tokenize(allocator);
    defer allocator.free(stream.tokens);

    var p = parser.Parser.init(&env, stream, "test", allocator);
    const template = try p.parse();
    defer {
        template.deinit(allocator);
        allocator.destroy(template);
    }

    try std.testing.expect(template.body.items.len == 1);
    const stmt = template.body.items[0];
    try std.testing.expect(stmt.tag == .output);
    const output: *nodes.Output = @ptrCast(@alignCast(stmt));
    try std.testing.expect(output.nodes.items.len == 1);
    try std.testing.expect(output.nodes.items[0] == .bin_expr);
    const bin_expr = output.nodes.items[0].bin_expr;
    try std.testing.expect(bin_expr.op == .ADD);
}

test "parse filter expression" {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const source = "{{ 'hello' | upper }}";
    var lex = lexer.Lexer.init(&env, source, "test");
    const stream = try lex.tokenize(allocator);
    defer allocator.free(stream.tokens);

    var p = parser.Parser.init(&env, stream, "test", allocator);
    const template = try p.parse();
    defer {
        template.deinit(allocator);
        allocator.destroy(template);
    }

    try std.testing.expect(template.body.items.len == 1);
    const stmt = template.body.items[0];
    try std.testing.expect(stmt.tag == .output);
    const output: *nodes.Output = @ptrCast(@alignCast(stmt));
    try std.testing.expect(output.nodes.items.len == 1);
    try std.testing.expect(output.nodes.items[0] == .filter);
    const filter_expr = output.nodes.items[0].filter;
    try std.testing.expectEqualStrings("upper", filter_expr.name);
}

test "parse comment" {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const source = "{# This is a comment #}";
    var lex = lexer.Lexer.init(&env, source, "test");
    const stream = try lex.tokenize(allocator);
    defer allocator.free(stream.tokens);

    var p = parser.Parser.init(&env, stream, "test", allocator);
    const template = try p.parse();
    defer {
        template.deinit(allocator);
        allocator.destroy(template);
    }

    // Comments don't produce output statements
    try std.testing.expect(template.body.items.len == 0);
}

test "parse autoescape block" {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const source = "{% autoescape true %}Hello{% endautoescape %}";
    var lex = lexer.Lexer.init(&env, source, "test");
    const stream = try lex.tokenize(allocator);
    defer allocator.free(stream.tokens);

    var p = parser.Parser.init(&env, stream, "test", allocator);
    const template = try p.parse();
    defer {
        template.deinit(allocator);
        allocator.destroy(template);
    }

    // Should have one autoescape statement
    try std.testing.expect(template.body.items.len == 1);
    const stmt = template.body.items[0];
    try std.testing.expect(stmt.tag == .autoescape);

    // Cast to Autoescape to check internals
    const autoescape_stmt: *nodes.Autoescape = @ptrCast(@alignCast(stmt));

    // Check that the enabled expression is a boolean literal (true)
    try std.testing.expect(autoescape_stmt.enabled == .boolean_literal);
    try std.testing.expect(autoescape_stmt.enabled.boolean_literal.value == true);

    // Check that body has one item (the "Hello" text)
    try std.testing.expect(autoescape_stmt.body.items.len == 1);
}

test "parse survives adversarially deep expression nesting via depth budget" {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    // 50k nested parens would exhaust the native stack without the parser's
    // expression-depth budget (256). With it, parseOr fails the statement with
    // SyntaxError — reported rather than swallowed — so parsing ends in a clean
    // error instead of crashing the process or silently yielding an empty body.
    var source = std.ArrayList(u8).empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, "{{ ");
    try source.appendNTimes(allocator, '(', 50_000);
    try source.append(allocator, '1');
    try source.appendNTimes(allocator, ')', 50_000);
    try source.appendSlice(allocator, " }}");

    var lex = lexer.Lexer.init(&env, source.items, "test");
    const stream = try lex.tokenize(allocator);
    defer allocator.free(stream.tokens);

    var p = parser.Parser.init(&env, stream, "test", allocator);
    try std.testing.expectError(error.SyntaxError, p.parse());
}

test "a newline inside a tag is whitespace, not the end of the template" {
    // A newline inside `{% %}` used to lex as DATA, which ended the tag's token
    // run: everything after the tag was silently dropped and the parse still
    // succeeded. Jinja2 accepts newlines anywhere inside a tag.
    try expectRenders("[yes]", "[{% if 1 ==\n1 %}yes{% endif %}]");
    try expectRenders("[a-b]", "[{% set n = [\n  \"a\",\n  \"b\",\n] %}{{ n | join(\"-\") }}]");
    try expectRenders("[3]", "[{{ 1 +\n2 }}]");
}

test "a syntax error is reported rather than recovered from silently" {
    // The parser recovers past a bad tag so it can scan the whole template, but
    // the error it recovered from is re-raised when parsing ends. Without that,
    // `{% for %}after` parsed "successfully" into the text before the tag and
    // dropped the rest, so a typo produced a shorter document and exit code 0.
    for ([_][]const u8{
        "before{% for %}after",
        "{{ 1 + }}",
        "{% if %}x{% endif %}",
    }) |source| {
        try expectSyntaxError(source);
    }
}

test "an unknown tag is skipped and its body still renders" {
    // Jinja2 raises on an unknown tag. This engine must not, and the reason is
    // llama.cpp: real model chat templates carry tags it does not implement —
    // `{% generation %}`, HuggingFace's assistant-token masking marker, is the
    // common one — and minja skips them and renders the body. Failing the whole
    // template over an annotation would make this engine useless for the GGUF
    // templates it exists to render.
    try expectRenders("[x]", "[{% generation %}x{% endgeneration %}]");
    try expectRenders("ab", "{% for c in [\"a\", \"b\"] %}{% generation %}{{ c }}{% endgeneration %}{% endfor %}");

    // An unknown tag inside a loop body used to consume the token after it,
    // swallowing the loop's content and running the body parse to EOF.
    try expectRenders("[a][b]", "{% for c in [\"a\", \"b\"] %}{% nosuchtag %}[{{ c }}]{% endfor %}");
}

test "a stray end tag stays tolerated, which chat templates depend on" {
    // Jinja2 raises here. This engine deliberately does not — real Hugging Face
    // templates ship orphaned end tags, and making syntax errors fatal must not
    // quietly take that tolerance away with them.
    try expectRenders("ok", "{% endif %}ok");
    try expectRenders("ok", "{% endfor %}ok");
}
