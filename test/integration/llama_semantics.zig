//! `Environment.llama_cpp_semantics`: the places llama.cpp's chat-template
//! engine (`common/jinja/runtime.cpp`, `value.cpp`) departs from Jinja2, each
//! pinned here so a regression shows up in this suite rather than only in
//! llamazig's `jinja-diff`. Expected text and which inputs raise follow
//! llama.cpp, not zigjinja's Jinja2 mode; like `jinja-diff`, a raise is
//! checked as a raise, not by its error name.

const std = @import("std");
const zigjinja = @import("zigjinja");

/// A source and the text llama.cpp renders for it.
const Case = struct { source: []const u8, expected: []const u8 };

/// Render `source` with llama.cpp semantics on, no variables bound.
///
/// - `allocator`: Owns the returned text.
/// - `source`: The template.
/// - Returns: The rendered text, owned by the caller.
fn render(allocator: std.mem.Allocator, source: []const u8) ![]const u8 {
    var env = zigjinja.environment.Environment.init(allocator);
    defer env.deinit();
    env.llama_cpp_semantics = true;
    var rt = zigjinja.runtime.Runtime.init(&env, allocator);
    defer rt.deinit();
    var vars = std.StringHashMap(zigjinja.value.Value).init(allocator);
    defer vars.deinit();
    return rt.renderString(source, vars, "llama");
}

/// Assert each case renders its expected text.
///
/// - `cases`: The sources and the text llama.cpp renders for each.
fn expectRenders(cases: []const Case) !void {
    const allocator = std.testing.allocator;
    for (cases) |case| {
        const out = render(allocator, case.source) catch |err| {
            std.debug.print("raised {t} for: {s}\n", .{ err, case.source });
            return err;
        };
        defer allocator.free(out);
        std.testing.expectEqualStrings(case.expected, out) catch |err| {
            std.debug.print("for: {s}\n", .{case.source});
            return err;
        };
    }
}

/// Assert each source raises.
///
/// - `sources`: Templates llama.cpp raises on.
fn expectRaises(sources: []const []const u8) !void {
    const allocator = std.testing.allocator;
    for (sources) |source| {
        if (render(allocator, source)) |out| {
            defer allocator.free(out);
            std.debug.print("rendered \"{s}\" instead of raising for: {s}\n", .{ out, source });
            return error.TestExpectedError;
        } else |_| {}
    }
}

test "== compares as llama.cpp's equivalent does" {
    try expectRenders(&.{
        .{ .source = "{{ [1, 'a'] == [1, 'a'] }}", .expected = "true" },
        .{ .source = "{{ {'k': 1} == {'k': 1} }}", .expected = "true" },
        // A container holding a container equals nothing, itself included.
        .{ .source = "{{ [[1]] == [[1]] }}", .expected = "false" },
        .{ .source = "{{ 1 == 1.0 }}", .expected = "true" },
        .{ .source = "{{ '1' == 1 }}", .expected = "false" },
        .{ .source = "{{ none == none }}", .expected = "true" },
        .{ .source = "{{ [[1]] != [[1]] }}", .expected = "true" },
    });
}

test "none and undefined operands raise unless joined to a string" {
    try expectRenders(&.{
        .{ .source = "{{ 'n=' + none }}", .expected = "n=" },
        .{ .source = "{{ missing + 'x' }}", .expected = "x" },
        .{ .source = "{{ none + ('x' | safe) }}", .expected = "x" },
        .{ .source = "{{ ('x' | safe) + missing }}", .expected = "x" },
        .{ .source = "{{ 'a' in missing }}", .expected = "false" },
        .{ .source = "{{ none in {'a': 1} }}", .expected = "false" },
    });
    try expectRaises(&.{
        "{{ none + 1 }}",
        "{{ missing - 1 }}",
        "{{ none * 2 }}",
        "{{ missing + missing }}",
        "{{ [1] - [1] }}",
        "{{ [1] in {'a': 1} }}",
    });
}

test "a string + anything writes the other side as llama.cpp's as_string" {
    try expectRenders(&.{
        .{ .source = "{{ 'a' + [1, 'b'] }}", .expected = "a[1, 'b']" },
        .{ .source = "{{ {'k': none} + 'z' }}", .expected = "{'k': None}z" },
        .{ .source = "{{ true + 'x' }}", .expected = "Truex" },
        .{ .source = "{{ 'v' + 2.5 }}", .expected = "v2.5" },
        .{ .source = "{{ ('x' | safe) + 1 }}", .expected = "x1" },
    });
}

test "only a list or a mapping iterates, and undefined is empty" {
    try expectRenders(&.{
        .{ .source = "{% for x in missing %}a{% endfor %}.", .expected = "." },
        .{ .source = "{% for k in {'a': 1, 'b': 2} %}{{ k }}{% endfor %}", .expected = "ab" },
        .{ .source = "{% for x in [1, 2] %}{{ loop.previtem }}{% endfor %}", .expected = "1" },
    });
    try expectRaises(&.{
        "{% for c in 'ab' %}{{ c }}{% endfor %}",
        "{% for x in none %}{% endfor %}",
        "{% for x in 3 %}{% endfor %}",
    });
}

test "a subscript needs a list, a mapping or a string" {
    try expectRenders(&.{
        .{ .source = "{{ [1, 2][-1] }}", .expected = "2" },
        .{ .source = "{{ 'abc'[1] }}", .expected = "b" },
        .{ .source = "{{ {'a': 1}['a'] }}", .expected = "1" },
    });
    try expectRaises(&.{
        "{{ none[0] }}",
        "{{ 5[0] }}",
        "{{ {'a': 1}[[1]] }}",
    });
}

test "a filter or method exists only among the value's type's builtins" {
    try expectRenders(&.{
        .{ .source = "{{ {'a': 1} | default({}) | length }}", .expected = "1" },
        .{ .source = "[{{ missing | upper }}]", .expected = "[]" },
        .{ .source = "{{ 'a b'.split() | length }}", .expected = "2" },
        .{ .source = "{{ [1, 2] | count }}", .expected = "2" },
    });
    try expectRaises(&.{
        "{{ 5 | length }}",
        "{{ 'x' | abs }}",
        "{{ {'a': 1} | abs }}",
        "{{ 'x'.nope() }}",
        "{{ [1].upper() }}",
    });
}

test "a string filter writes a non-string input as as_string first" {
    try expectRenders(&.{
        .{ .source = "{{ none | trim }}", .expected = "None" },
        .{ .source = "{{ 5 | upper }}", .expected = "5" },
        .{ .source = "{{ [1, 'a'] | upper }}", .expected = "[1, 'A']" },
        .{ .source = "{{ true | lower }}", .expected = "true" },
        // Coerced first, then filtered as the string it became.
        .{ .source = "{{ {'a': 1} | upper }}", .expected = "{'A': 1}" },
        .{ .source = "{{ 'x' | replace('x', 'y') }}", .expected = "y" },
    });
    // With arguments the input is not coerced, and a number or none has no
    // `replace`.
    try expectRaises(&.{
        "{{ 5 | replace('5', '6') }}",
        "{{ none | replace('a', 'b') }}",
    });
}

test "string writes a container, none or a boolean as Python does" {
    try expectRenders(&.{
        .{ .source = "{{ [1, 'a', none] | string }}", .expected = "[1, 'a', None]" },
        .{ .source = "{{ {'k': true} | string }}", .expected = "{'k': True}" },
        .{ .source = "{{ none | string }}", .expected = "None" },
        .{ .source = "{{ \"it's\" | string }}", .expected = "it's" },
        .{ .source = "{{ [\"it's\"] | string }}", .expected = "[\"it's\"]" },
    });
}

test "tojson keeps insertion order and takes Hugging Face's arguments" {
    try expectRenders(&.{
        .{ .source = "{{ {'b': 1, 'a': [true, none]} | tojson }}", .expected = "{\"b\": 1, \"a\": [true, null]}" },
        .{ .source = "{{ {'b': 1, 'a': 2} | tojson(indent=2) }}", .expected = "{\n  \"b\": 1,\n  \"a\": 2\n}" },
        .{ .source = "{{ ['x', 'y'] | tojson(separators=(',', ':')) }}", .expected = "[\"x\",\"y\"]" },
        .{ .source = "{{ '\xc3\xa9' | tojson(ensure_ascii=true) }}", .expected = "\"\\u00e9\"" },
        .{ .source = "{{ 1000000.0 | tojson }}", .expected = "1e+06" },
    });
    try expectRaises(&.{"{{ {'b': 1} | tojson(sort_keys=true) }}"});
}

test "sort compares numbers as numbers and anything with a string as strings" {
    try expectRenders(&.{
        .{ .source = "{{ [3, 1, 2] | sort | join(',') }}", .expected = "1,2,3" },
        .{ .source = "{{ [3, 1, 2] | sort(true) | join(',') }}", .expected = "3,2,1" },
        .{ .source = "{{ [1, 'a', 0.5] | sort | join(',') }}", .expected = "0.5,1,a" },
        .{ .source = "{{ ['b', 'B', 'a'] | sort | join(',') }}", .expected = "B,a,b" },
        .{ .source = "{{ [{'n': 2}, {'n': 1}] | sort(attribute='n') | map(attribute='n') | join(',') }}", .expected = "1,2" },
    });
    try expectRaises(&.{
        "{{ [[1], [2]] | sort }}",
        "{{ [1, 2] | sort(attribute='n') }}",
    });
}

test "indent and map follow llama.cpp" {
    try expectRenders(&.{
        .{ .source = "{{ 'a\nb' | indent(2) }}", .expected = "a\n  b" },
        .{ .source = "{{ 'a\nb' | indent(2, true) }}", .expected = "  a\n  b" },
        .{ .source = "{{ 'a\n\nb' | indent(2) }}", .expected = "a\n\n  b" },
        .{ .source = "{{ 'a\n\nb' | indent(2, blank=true) }}", .expected = "a\n  \n  b" },
        .{ .source = "{{ 'a\nb' | indent('> ') }}", .expected = "a\n> b" },
        .{ .source = "{{ [{'n': 1}, {}] | map(attribute='n', default=0) | join(',') }}", .expected = "1,0" },
        .{ .source = "{{ none | map(attribute='n') | length }}", .expected = "0" },
        .{ .source = "{{ none | items | length }}", .expected = "0" },
    });
    try expectRaises(&.{
        "{{ ['a'] | map('upper') | join }}",
        "{{ 5 | indent }}",
    });
}

test "a namespace is one object wherever it is passed" {
    try expectRenders(&.{
        .{ .source = "{% set ns = namespace(n=0) %}{% macro bump(x) %}{% set x.n = 1 %}{% endmacro %}{{ bump(ns) }}{{ ns.n }}", .expected = "1" },
    });
}

test "a test takes one argument without parentheses (v0.6.0)" {
    try expectRenders(&.{
        .{ .source = "{% if 6 is divisibleby 3 %}a{% endif %}{% if 7 is divisibleby 2 %}b{% endif %}", .expected = "a" },
        .{ .source = "{% if 2 is eq 2 and 3 is ge 1 %}c{% endif %}", .expected = "c" },
        .{ .source = "{{ 'x' if 2 is gt 1 else 'y' }}", .expected = "x" },
    });
}

test "a mapping is iterable and a sequence (v0.6.0)" {
    try expectRenders(&.{
        .{ .source = "{% if {'a': 1} is iterable %}a{% endif %}{% if {'a': 1} is sequence %}b{% endif %}{% if 'ab' is sequence %}c{% endif %}{% if 1 is iterable %}d{% endif %}", .expected = "abc" },
    });
}

test "sameas answers by value for none, booleans and small integers (v0.6.0)" {
    try expectRenders(&.{
        .{ .source = "{% if none is sameas none %}a{% endif %}{% if true is sameas true %}b{% endif %}{% if 256 is sameas 256 %}c{% endif %}{% if 257 is sameas 257 %}d{% endif %}{% if 1 is sameas true %}e{% endif %}{% if 'a' is sameas 'a' %}f{% endif %}", .expected = "abc" },
    });
}
