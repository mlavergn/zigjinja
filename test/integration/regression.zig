const std = @import("std");
const zigjinja = @import("zigjinja");
const environment = zigjinja.environment;
const runtime = zigjinja.runtime;
const value = zigjinja.value;
const loaders = zigjinja.loaders;

// ============================================================================
// Corner Case Tests (Jinja2 TestCorner)
// ============================================================================

test "regression - assigned scoping in for loop" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    // Loop variable should not override outer variable after loop
    const source =
        \\{% for item in [1, 2, 3, 4] %}[{{ item }}]{% endfor %}{{ item }}
    ;

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();
    const item_key = try allocator.dupe(u8, "item");
    defer allocator.free(item_key);
    try vars.put(item_key, value.Value{ .integer = 42 });

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("[1][2][3][4]42", result);
}

test "regression - set after for loop" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source =
        \\{% for item in [1, 2, 3, 4] %}[{{ item }}]{% endfor %}{% set item = 42 %}{{ item }}
    ;

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("[1][2][3][4]42", result);
}

// ============================================================================
// Bug Fix Tests (Jinja2 TestBug)
// ============================================================================

test "regression - partial conditional assignments" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source = "{% if b %}{% set a = 42 %}{% endif %}{{ a }}";

    // Without b set - should use outer a
    {
        var vars = std.StringHashMap(value.Value).init(allocator);
        defer vars.deinit();
        const a_key = try allocator.dupe(u8, "a");
        defer allocator.free(a_key);
        try vars.put(a_key, value.Value{ .integer = 23 });

        const result = try rt.renderString(source, vars, "test");
        defer allocator.free(result);

        try std.testing.expectEqualStrings("23", result);
    }

    // With b = true - should use inner set a
    {
        var vars = std.StringHashMap(value.Value).init(allocator);
        defer vars.deinit();
        const b_key = try allocator.dupe(u8, "b");
        defer allocator.free(b_key);
        try vars.put(b_key, value.Value{ .boolean = true });

        const result = try rt.renderString(source, vars, "test");
        defer allocator.free(result);

        try std.testing.expectEqualStrings("42", result);
    }
}

test "regression - old macro loop scoping bug" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source = "{% for i in [1, 2] %}{{ i }}{% endfor %}{% macro i() %}3{% endmacro %}{{ i() }}";

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("123", result);
}

test "regression - else loop bug" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source =
        \\{% for x in y %}{{ loop.index0 }}{% else %}{% for i in range(3) %}{{ i }}{% endfor %}{% endfor %}
    ;

    // Empty list should trigger else clause
    var vars = std.StringHashMap(value.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.deinit(allocator);
        }
        vars.deinit();
    }

    const empty_list = try allocator.create(value.List);
    empty_list.* = value.List.init(allocator);
    // Don't defer deinit - ownership transfers to Value
    try vars.put("y", value.Value{ .list = empty_list });

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Should render the else block
    try std.testing.expect(std.mem.find(u8, result, "012") != null);
}

test "regression - empty if" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source = "{% if foo %}{% else %}42{% endif %}";

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();
    const foo_key = try allocator.dupe(u8, "foo");
    defer allocator.free(foo_key);
    try vars.put(foo_key, value.Value{ .boolean = false });

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("42", result);
}

test "regression - variable reuse" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source = "{% for x in x.y %}{{ x }}{% endfor %}";

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.deinit(allocator);
        }
        vars.deinit();
    }

    // Create x.y = [0, 1, 2]
    // Note: ownership transfers to vars, so no separate deinit on inner_dict
    const inner_dict = try allocator.create(value.Dict);
    inner_dict.* = value.Dict.init(allocator);

    const y_list = try allocator.create(value.List);
    y_list.* = value.List.init(allocator);
    try y_list.append(value.Value{ .integer = 0 });
    try y_list.append(value.Value{ .integer = 1 });
    try y_list.append(value.Value{ .integer = 2 });

    try inner_dict.set("y", value.Value{ .list = y_list });
    try vars.put("x", value.Value{ .dict = inner_dict });

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("012", result);
}

test "regression - include cycle returns runtime error" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const main_source = "Before {% include 'main.jinja' %} After";

    var mapping = std.StringHashMap([]const u8).init(allocator);
    try mapping.put(try allocator.dupe(u8, "main.jinja"), try allocator.dupe(u8, main_source));

    var loader = loaders.DictLoader.init(allocator, mapping);
    env.loader = &loader.loader;

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    try std.testing.expectError(error.RuntimeError, rt.renderString(main_source, vars, "main.jinja"));
}

test "regression - inheritance cycle returns runtime error" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const parent_source =
        \\{% extends "child.jinja" %}
        \\{% block content %}Parent{% endblock %}
    ;

    const child_source =
        \\{% extends "parent.jinja" %}
        \\{% block content %}Child{% endblock %}
    ;

    var mapping = std.StringHashMap([]const u8).init(allocator);
    try mapping.put(try allocator.dupe(u8, "parent.jinja"), try allocator.dupe(u8, parent_source));
    try mapping.put(try allocator.dupe(u8, "child.jinja"), try allocator.dupe(u8, child_source));

    var loader = loaders.DictLoader.init(allocator, mapping);
    env.loader = &loader.loader;

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    try std.testing.expectError(error.RuntimeError, rt.renderString(child_source, vars, "child.jinja"));
}

// ============================================================================
// Whitespace Handling
// ============================================================================

test "regression - whitespace control" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source = "{%- for i in [1, 2, 3] -%}{{ i }}{%- endfor -%}";

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // No extra whitespace should be in output
    try std.testing.expectEqualStrings("123", result);
}

test "regression - preserve internal whitespace" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source = "{{ 'hello   world' }}";

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Internal whitespace in strings should be preserved
    try std.testing.expectEqualStrings("hello   world", result);
}

// ============================================================================
// Filter Chaining
// ============================================================================

test "regression - filter chaining" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source = "{{ 'HELLO'|lower|upper }}";

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("HELLO", result);
}

// ============================================================================
// Nested Loop Scoping
// ============================================================================

test "regression - nested loop scoping" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source =
        \\{% for outer in [1, 2] %}{% for inner in [3, 4] %}{{ outer }}{{ inner }}{% endfor %}{% endfor %}
    ;

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("13142324", result);
}

// ============================================================================
// Conditional Expression Edge Cases
// ============================================================================

test "regression - conditional in expression" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source = "{{ 'yes' if true else 'no' }}";

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("yes", result);
}

test "regression - conditional with undefined" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source = "{{ 'yes' if missing is defined else 'no' }}";

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("no", result);
}

// ============================================================================
// Escape Sequence Handling
// ============================================================================

test "regression - string escape sequences" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source = "{{ 'hello\\nworld' }}";

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Should render with actual newline
    try std.testing.expect(std.mem.find(u8, result, "\n") != null);
}

// ============================================================================
// Arithmetic Edge Cases
// ============================================================================

test "regression - integer division" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source = "{{ 7 // 2 }}";

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("3", result);
}

test "regression - modulo operator" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source = "{{ 7 % 3 }}";

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("1", result);
}

test "regression - power operator" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    const source = "{{ 2 ** 8 }}";

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("256", result);
}

test "regression - unary minus keeps a float's fraction on every path" {
    const allocator = std.testing.allocator;
    var env = zigjinja.environment.Environment.init(allocator);
    defer env.deinit();
    var rt = zigjinja.runtime.Runtime.init(&env, allocator);
    defer rt.deinit();
    var vars = std.StringHashMap(zigjinja.value.Value).init(allocator);
    defer vars.deinit();

    // a literal is folded by the optimizer, a variable runs on the VM, and the
    // `for ... if` loop forces the AST interpreter
    const body = "{{ -2.5 }}|{% set x = 2.5 %}{{ -x }}|{{ -(1.5) }}|{{ -0.5 * 2 }}|{{ -3 }}|{{ -true }}";
    const ast = "{% for _ in [1] if true %}" ++ body ++ "{% endfor %}";
    for ([_][]const u8{ body, ast }) |source| {
        const out = try rt.renderString(source, vars, "negate");
        defer allocator.free(out);
        try std.testing.expectEqualStrings("-2.5|-2.5|-1.5|-1.0|-3|-1", out);
    }
    // Python's unary `-` takes no string, numeric or not
    for ([_][]const u8{ "{{ -'3' }}", "{% set s = '3' %}{{ -s }}", "{% for _ in [1] if true %}{{ -'3' }}{% endfor %}" }) |source| {
        try std.testing.expectError(error.TypeError, rt.renderString(source, vars, "negate"));
    }
}

test "regression - values print as Jinja2 prints them, and as llama.cpp does under its semantics" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap(zigjinja.value.Value).init(allocator);
    defer vars.deinit();

    // the bytecode path, the AST path (forced by `for ... if`) and constants
    // the optimizer folds (`'x' ~ none ~ false`) all write Python's `str()`
    const body = "{{ none }}|{{ true }}|{{ 3.0 }}|{{ [1, 'a', none, true, 2.5] }}|{{ {'a': none, 'b': \"it's\", 'c': 'x\\ny'} }}|{{ 'x' ~ none ~ false }}|{{ 1e16 }}|{{ [none] | join }}";
    const expected = "None|True|3.0|[1, 'a', None, True, 2.5]|{'a': None, 'b': \"it's\", 'c': 'x\\ny'}|xNoneFalse|1e+16|None";
    {
        var env = zigjinja.environment.Environment.init(allocator);
        defer env.deinit();
        var rt = zigjinja.runtime.Runtime.init(&env, allocator);
        defer rt.deinit();
        for ([_][]const u8{ body, "{% for _ in [1] if true %}" ++ body ++ "{% endfor %}" }) |source| {
            const out = try rt.renderString(source, vars, "python");
            defer allocator.free(out);
            try std.testing.expectEqualStrings(expected, out);
        }
    }
    {
        var env = zigjinja.environment.Environment.init(allocator);
        defer env.deinit();
        env.llama_cpp_semantics = true;
        var rt = zigjinja.runtime.Runtime.init(&env, allocator);
        defer rt.deinit();
        // output keeps llama.cpp's form; `~` writes Python's there too
        const out = try rt.renderString("{{ none }}|{{ true }}|{{ 3.0 }}|{{ 'x' ~ true }}", vars, "llama");
        defer allocator.free(out);
        try std.testing.expectEqualStrings("|true|3|xTrue", out);
    }
    // a render restores the thread's style, Python's outside any render
    try std.testing.expectEqual(zigjinja.value.StringStyle.python, zigjinja.value.string_style);
}
