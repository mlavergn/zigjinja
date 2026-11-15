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
        // Since llama.cpp v0.9.0 (`apply_filter_by_name`) a filter with
        // arguments coerces its input too.
        .{ .source = "{{ 5 | replace('5', '6') }}", .expected = "6" },
        .{ .source = "{{ none | replace('o', '0') }}", .expected = "N0ne" },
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
        .{ .source = "{{ 1000000.0 | tojson }}", .expected = "1000000.0" },
    });
    try expectRaises(&.{"{{ {'b': 1} | tojson(sort_keys=true) }}"});
}

test "a float writes as Python does: string and safe as str(), tojson as json.dumps" {
    try expectRenders(&.{
        // its `as_string` stays std::to_string, trailing zeros trimmed
        .{ .source = "{{ '' ~ (1.0 / 3.0) ~ '|' ~ ('1e23' | float) ~ '|' ~ 0.00001 }}", .expected = "0.333333|99999999999999991611392.0|0.00001" },
        .{ .source = "{{ (1.0 / 3.0) | string }}|{{ 0.00001 | string }}|{{ ('1e16' | float) | safe }}|{{ ('1e15' | float) | string }}", .expected = "0.3333333333333333|1e-05|1e+16|1000000000000000.0" },
        .{ .source = "{{ ('nan' | float) | string }}|{{ ('-inf' | float) | safe }}|{{ 5 | float | string }}", .expected = "nan|-inf|5.0" },
        .{ .source = "{{ [0.1 + 0.2, ('nan' | float), ('inf' | float), ('-inf' | float), 1e-5 * 1.0] | tojson }}", .expected = "[0.30000000000000004, NaN, Infinity, -Infinity, 1e-05]" },
        // a float key stays a float
        .{ .source = "{{ {0.5: 'a', ('1e-5' | float): 'b', ('nan' | float): 'c', 'k': 1.5} | tojson }}", .expected = "{\"0.5\": \"a\", \"1e-05\": \"b\", \"NaN\": \"c\", \"k\": 1.5}" },
        .{ .source = "{% set d = {('1e-5' | float): 'b'} %}{% set e = [d] %}{{ e | tojson }}{{ d | string }}", .expected = "[{\"1e-05\": \"b\"}]{0.00001: 'b'}" },
    });
}

test "safe gives a string back, as each type's builtin writes it" {
    try expectRenders(&.{
        .{ .source = "[{{ none | safe }}][{{ true | safe }}][{{ 5 | safe }}][{{ 0.5 | safe }}][{{ ('a' | safe) + 'b' }}][{{ (none | safe) ~ '.' }}]", .expected = "[None][True][5][0.5][ab][None.]" },
    });
}

test "adjacent string literals are one string" {
    try expectRenders(&.{
        .{ .source = "{{ 'a' 'b' }}", .expected = "ab" },
        .{ .source = "{{ 'x' + 'a'\n  \"b\" ~ 'c' }}|{{ ('p' 'q') | upper }}", .expected = "xabc|PQ" },
    });
}

test "each loop iteration has its own scope, a namespace is shared" {
    try expectRenders(&.{
        .{ .source = "{% set x = 'o' %}{% for i in [1, 2, 3] %}{{ x }}{% set x = i %}{{ x }}{% endfor %}{{ x }}", .expected = "o1o2o3o" },
        .{ .source = "{% for i in [1, 2] %}{{ 'y' if y is defined else 'n' }}{% set y = i %}{% endfor %}{{ 'y' if y is defined else 'n' }}", .expected = "nnn" },
        .{ .source = "{% set ns = namespace(n=0) %}{% for i in [1, 2, 3] %}{% set ns.n = ns.n + i %}{% endfor %}{{ ns.n }}", .expected = "6" },
        .{ .source = "{% for i in [1, 2] %}{% for j in [1, 2] %}{{ z | default('-') }}{% set z = j %}{% endfor %}{% endfor %}", .expected = "----" },
        .{ .source = "{% for i in [] %}{% else %}{% set e = 1 %}{% endfor %}{{ e }}", .expected = "1" },
    });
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

test "case filters take no arguments, strip only chars, join only d and attribute (v0.9.0)" {
    try expectRenders(&.{
        .{ .source = "{{ 'xyxhelloxyx'|trim(chars='xy') }}|{{ missing|trim(chars='xy') }}", .expected = "hello|" },
        .{ .source = "{{ arr|join(d='-', attribute='name') }}", .expected = "" },
        .{ .source = "{{ 'hello'|upper() }}{{ missing|upper }}", .expected = "HELLO" },
        .{ .source = "{{ [{'name': 'a'}, {'name': 'b'}]|join(d='-', attribute='name') }}", .expected = "a-b" },
        .{ .source = "{% filter upper %}hi{% endfilter %}{{ 'hello'.strip('h') }}{{ ['a  ']|map('trim', 'x')|join }}", .expected = "HIelloa  " },
        .{ .source = "{{ 1.5 | replace('.', ',') }}|{{ [1] | replace('1', '2') }}|{{ 12 | title }}", .expected = "1,5|[2]|12" },
    });
    try expectRaises(&.{
        "{{ 'hello'|upper(attribute='name') }}",
        "{{ missing|upper(attribute='name') }}",
        "{{ 'hello'|lower('extra') }}",
        "{{ missing|lower('extra') }}",
        "{{ 'hello'|title(attribute='name') }}",
        "{{ missing|title('extra') }}",
        "{{ 'hello'|capitalize('extra') }}",
        "{{ missing|capitalize(attribute='name') }}",
        "{{ 'hello'.upper(attribute='name') }}",
        "{{ 'hello'|trim(attribute='name') }}",
        "{{ missing|trim(attribute='name') }}",
        "{{ 'hello'|trim('x', 'y') }}",
        "{{ missing|trim('x', 'y') }}",
        "{{ 'hello'|trim('x', chars='y') }}",
        "{{ ['a', 'b']|join(typo='name') }}",
        "{{ []|join(typo='name') }}",
        "{{ missing|join(typo='name') }}",
        "{{ missing|join('a', 'b', 'c') }}",
        "{{ [1, 2]|sum }}",
        "{% filter upper(attribute='x') %}hi{% endfilter %}",
        "{{ 'hello'.strip('h', 'o') }}",
        "{{ ['a', 'b']|map('upper', 'x')|join }}",
    });
}

test "map applies a filter by name to each item (v0.9.0)" {
    try expectRenders(&.{
        .{ .source = "{{ ['1', '2', '3']|map('int')|list|join(',') }}", .expected = "1,2,3" },
        .{ .source = "{{ ['string', 'null']|map('upper')|list|join(',') }}", .expected = "STRING,NULL" },
        .{ .source = "{{ [{'name': 'alice'}, {'name': 'bob'}]|map(attribute='name')|map('upper')|join(',') }}", .expected = "ALICE,BOB" },
        .{ .source = "{{ ['cat', 'bat']|map('replace', 'a', 'o')|join(',') }}", .expected = "cot,bot" },
        .{ .source = "{{ [[{'name': 'a'}, {'name': 'b'}], [{'name': 'c'}]]|map('join', '-', attribute='name')|join(';') }}", .expected = "a-b;c" },
        .{ .source = "{{ ['cat', 'hello']|map('count')|join(',') }}", .expected = "3,5" },
        .{ .source = "{{ [[{'name': 'a'}, {'name': 'b'}]]|map('join', d='-', attribute='name')|join(';') }}", .expected = "a-b" },
        .{ .source = "{{ ['', 'value']|map('d', 'fallback', true)|join(',') }}", .expected = "fallback,value" },
        .{ .source = "{{ [1, none]|map('trim')|join(',') }}", .expected = "1,None" },
        .{ .source = "{{ ('a', 'b')|map('upper')|join(',') }}", .expected = "A,B" },
    });
    try expectRaises(&.{
        "{{ [{'name': 'alice'}]|map('upper', attribute='name')|join(',') }}",
        "{{ [missing]|map('lower', attribute='name')|join(',') }}",
        "{{ [1]|map(1)|join(',') }}",
        "{{ [1]|map('nope')|join(',') }}",
        "{{ [[1, 2]]|map('sum')|join(',') }}",
        "{{ [1]|map()|join(',') }}",
    });
}

test "comparisons chain as llama.cpp v1.0.0's do" {
    try expectRenders(&.{
        .{ .source = "{{ 1 < 2 < 3 }}", .expected = "true" },
        .{ .source = "{{ 1 < 3 < 2 }}", .expected = "false" },
        .{ .source = "{{ 3 > 2 >= 2 == 2 }}", .expected = "true" },
        // `'a' in 'abc' and 'abc' == true`, not `('a' in 'abc') == true`
        .{ .source = "{{ 'a' in 'abc' == true }}", .expected = "false" },
        .{ .source = "{{ 'x' not in 'abc' not in ['q'] }}", .expected = "true" },
        // the chain stops at the first false comparison, as `and` does
        .{ .source = "{{ 2 < 1 < nofn() }}", .expected = "false" },
        .{ .source = "{{ 1 == 1 }}", .expected = "true" },
    });
    try expectRaises(&.{"{{ 1 < 2 < nofn() }}"});
}

test "* and ** unpack call arguments as llama.cpp v1.0.0's do" {
    const m = "{% macro m(a, b) %}{{ a }}-{{ b }}{% endmacro %}";
    try expectRenders(&.{
        .{ .source = "{{ range(*[1, 4]) | list }}", .expected = "[1, 2, 3]" },
        .{ .source = m ++ "{{ m(**{'b': 2, 'a': 1}) }}", .expected = "1-2" },
        .{ .source = m ++ "{{ m(*[1], **{'b': 3}) }}", .expected = "1-3" },
        .{ .source = m ++ "{{ m(*[], *['x', 'y']) }}", .expected = "x-y" },
        .{ .source = "{{ 'a-b-c' | replace(*['-', '+']) }}", .expected = "a+b+c" },
        .{ .source = "{{ [1, 2] | join(**{'d': '|'}) }}", .expected = "1|2" },
        .{ .source = "{{ 6 is divisibleby(*[3]) }}", .expected = "true" },
    });
    try expectRaises(&.{
        "{{ range(*5) }}",
        m ++ "{{ m(**[1, 2]) }}",
        m ++ "{{ m(*{'a': 1}) }}",
        "{% macro f(*a) %}{% endmacro %}",
        "{% macro f(**a) %}{% endmacro %}",
        "{{ 2 ** 3 }}",
        "{{ (*[1]) }}",
    });
}

test "set unpacks a tuple target as llama.cpp's does" {
    try expectRenders(&.{
        .{ .source = "{% set a, b = [1, 2] %}{{ a }}-{{ b }}", .expected = "1-2" },
        .{ .source = "{% set a, b = 3, 4 %}{{ a }}-{{ b }}", .expected = "3-4" },
        .{ .source = "{% set x = 5, 6 %}{{ x | length }}", .expected = "2" },
        .{ .source = "{% for p in [[1, 'a'], [2, 'b']] %}{% set n, s = p %}{{ n }}{{ s }}{% endfor %}", .expected = "1a2b" },
    });
    try expectRaises(&.{
        "{% set a, b = [1] %}",
        "{% set a, b = [1, 2, 3] %}",
        "{% set a, b = 'ab' %}",
        "{% set ns = namespace(x=0) %}{% set ns.x, b = [1, 2] %}",
        "{% set a, b %}xy{% endset %}",
    });
}

test "append returns the list, as llama.cpp's does" {
    try expectRenders(&.{
        .{ .source = "{% set l = [1] %}{{ l.append(2) }}|{{ l }}", .expected = "[1, 2]|[1, 2]" },
    });
}

/// A native function: the number of positional arguments it got.
fn countArgs(allocator: std.mem.Allocator, args: []zigjinja.value.Value, ctx: ?*anyopaque, env: ?*anyopaque) zigjinja.value.CallError!zigjinja.value.Value {
    _ = allocator;
    _ = ctx;
    _ = env;
    return .{ .integer = @intCast(args.len) };
}

test "a native function bound as a variable is called" {
    const allocator = std.testing.allocator;
    var env = zigjinja.environment.Environment.init(allocator);
    defer env.deinit();
    env.llama_cpp_semantics = true;
    var rt = zigjinja.runtime.Runtime.init(&env, allocator);
    defer rt.deinit();
    var vars = std.StringHashMap(zigjinja.value.Value).init(allocator);
    defer vars.deinit();
    const callable = try allocator.create(zigjinja.value.Callable);
    callable.* = zigjinja.value.Callable.initWithFunc(try allocator.dupe(u8, "nargs"), countArgs, false);
    const fn_value: zigjinja.value.Value = .{ .callable = callable };
    defer fn_value.deinit(allocator);
    try vars.put("nargs", fn_value);
    const out = try rt.renderString("{{ nargs(1, 2, 3) }}", vars, "llama");
    defer allocator.free(out);
    try std.testing.expectEqualStrings("3", out);
}
