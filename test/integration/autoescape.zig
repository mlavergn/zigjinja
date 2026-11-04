const std = @import("std");
const zigjinja = @import("zigjinja");
const environment = zigjinja.environment;
const parser = zigjinja.parser;
const lexer = zigjinja.lexer;
const nodes = zigjinja.nodes;

test "autoescape block parses correctly with true" {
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

    // Check that body has content
    try std.testing.expect(autoescape_stmt.body.items.len == 1);
}

test "autoescape block parses correctly with false" {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const source = "{% autoescape false %}World{% endautoescape %}";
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
    try std.testing.expect(stmt.tag == .autoescape);

    const autoescape_stmt: *nodes.Autoescape = @ptrCast(@alignCast(stmt));
    try std.testing.expect(autoescape_stmt.enabled == .boolean_literal);
    try std.testing.expect(autoescape_stmt.enabled.boolean_literal.value == false);
}

test "autoescape block parses with expression output inside" {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const source = "{% autoescape true %}{{ name }}{% endautoescape %}";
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
    try std.testing.expect(stmt.tag == .autoescape);

    const autoescape_stmt: *nodes.Autoescape = @ptrCast(@alignCast(stmt));

    // Body should have the {{ name }} expression output
    try std.testing.expect(autoescape_stmt.body.items.len == 1);
    try std.testing.expect(autoescape_stmt.body.items[0].tag == .output);
}

test "autoescape block parses with mixed content" {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const source = "{% autoescape true %}Hello {{ name }}!{% endautoescape %}";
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
    try std.testing.expect(stmt.tag == .autoescape);

    const autoescape_stmt: *nodes.Autoescape = @ptrCast(@alignCast(stmt));

    // Body should have: "Hello ", {{ name }}, "!"
    try std.testing.expect(autoescape_stmt.body.items.len == 3);
}
