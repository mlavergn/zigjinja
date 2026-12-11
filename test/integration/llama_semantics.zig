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

test "only a list, a mapping or a string iterates, and undefined is empty" {
    try expectRenders(&.{
        .{ .source = "{% for x in missing %}a{% endfor %}.", .expected = "." },
        .{ .source = "{% for k in {'a': 1, 'b': 2} %}{{ k }}{% endfor %}", .expected = "ab" },
        .{ .source = "{% for x in [1, 2] %}{{ loop.previtem }}{% endfor %}", .expected = "1" },
        // v1.1.1: a string iterates as its bytes
        .{ .source = "{% for c in 'ab' %}{{ c }}{{ loop.length }}{% endfor %}|{% for c in '' %}x{% else %}e{% endfor %}|{% for c in '\u{00e9}' %}{{ loop.length }}{% endfor %}|{% for c in 'abc' if c != 'b' %}{{ c }}{% endfor %}", .expected = "a2b2|e|22|ac" },
    });
    try expectRaises(&.{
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
        // sort_keys since v1.1.0: every mapping's keys in byte order (test-jinja.cpp @171527522)
        .{ .source = "{{ {'name': 'f', 'args': {'z': 1, 'a': [{'y': 2, 'b': 3}]}} | tojson(sort_keys=true, separators=(',', ':')) }}", .expected = "{\"args\":{\"a\":[{\"b\":3,\"y\":2}],\"z\":1},\"name\":\"f\"}" },
        .{ .source = "{{ {'b': 1, 'a': 2, 'B': 3, '\xc3\xa9': 4, '': 5, 'aa': 6} | tojson(sort_keys=true) }}", .expected = "{\"\": 5, \"B\": 3, \"a\": 2, \"aa\": 6, \"b\": 1, \"\xc3\xa9\": 4}" },
        .{ .source = "{{ {'b': 1, 'a': 2} | tojson(sort_keys=true, indent=2) }}", .expected = "{\n  \"a\": 2,\n  \"b\": 1\n}" },
        .{ .source = "{{ {'b': 1, 'a': 2} | tojson(none, none, none, true) }}|{{ {'b': 1, 'a': 2} | tojson(sort_keys=false) }}", .expected = "{\"a\": 2, \"b\": 1}|{\"b\": 1, \"a\": 2}" },
        .{ .source = "{{ {2: 'a', 10: 'b', 1.5: 'c'} | tojson(sort_keys=true) }}", .expected = "{\"1.5\": \"c\", \"10\": \"b\", \"2\": \"a\"}" },
    });
}

test "a float writes as Python does: string and safe as str(), tojson as json.dumps" {
    try expectRenders(&.{
        // its `as_string` stays std::to_string, trailing zeros trimmed
        .{ .source = "{{ '' ~ (1.0 / 3.0) ~ '|' ~ ('1e23' | float) ~ '|' ~ 0.00001 }}", .expected = "0.333333|99999999999999991611392.0|0.00001" },
        .{ .source = "{{ (1.0 / 3.0) | string }}|{{ 0.00001 | string }}|{{ ('1e16' | float) | safe }}|{{ ('1e15' | float) | string }}", .expected = "0.3333333333333333|1e-05|1e+16|1000000000000000.0" },
        .{ .source = "{{ ('nan' | float) | string }}|{{ ('-inf' | float) | safe }}|{{ 5 | float | string }}", .expected = "nan|-inf|5.0" },
        .{ .source = "{{ [0.1 + 0.2, ('nan' | float), ('inf' | float), ('-inf' | float), ('1e-5' | float) * 1.0] | tojson }}", .expected = "[0.30000000000000004, NaN, Infinity, -Infinity, 1e-05]" },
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
        // `sum` exists since v1.1.0
        .{ .source = "{{ [[1, 2]]|map('sum')|join(',') }}", .expected = "3" },
    });
    try expectRaises(&.{
        "{{ [{'name': 'alice'}]|map('upper', attribute='name')|join(',') }}",
        "{{ [missing]|map('lower', attribute='name')|join(',') }}",
        "{{ [1]|map(1)|join(',') }}",
        "{{ [1]|map('nope')|join(',') }}",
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

// llama.cpp v1.1.0 (common/jinja @171527522); expectations from its
// test-jinja.cpp and from its engine, through llamazig's jinja-diff probes.

test "arithmetic is computed in doubles, // floors and % is Python's (v1.1.0, v1.1.1)" {
    try expectRenders(&.{
        .{ .source = "{% set a = 10 %}{% set b = 3 %}{{ 7 // 2 }},{{ -7 // 2 }},{{ 7 // -2 }},{{ (7.5 // 2) | string }},{{ a // b }}", .expected = "3,-4,-4,3.0,3" },
        // the most negative integer divided by -1 wraps
        .{ .source = "{% set m = -9223372036854775807 - 1 %}{{ m // -1 }}|{{ m // 2 }}", .expected = "-9223372036854775808|-4611686018427387904" },
        // v1.1.1: the divisor's sign, an integer pair exactly, any other a float
        .{ .source = "{% set a = -7 %}{% set b = -3 %}{{ 7 % 3 }},{{ a % 3 }},{{ 7 % b }},{{ a % b }},{{ 9007199254740993 % 2 }},{{ a % -1 }}", .expected = "1,2,-2,-1,1,0" },
        .{ .source = "{% set b = -2 %}{% set c = -7.5 %}{{ (7.5 % 2) | string }},{{ (c % 2) | string }},{{ (7.5 % b) | string }},{{ (6.0 % b) | string }},{{ (6 % 3.0) | string }}", .expected = "1.5,0.5,-0.5,-0.0,0.0" },
        .{ .source = "{{ (1 / 0) | string }},{{ (1.0 // 0) | string }},{{ (7 / 2) | string }}", .expected = "inf,inf,3.5" },
        // an integer's double is infinite when it does not round-trip, and
        // an integer result saturates
        .{ .source = "{{ 9007199254740993 + 0 }},{{ 3037000500 * 3037000500 }},{{ -9223372036854775807 - 10 }},{{ 3 * 4 }}", .expected = "9223372036854775807,9223372036854775807,-9223372036854775808,12" },
        .{ .source = "{{ '-' * 3 }}|{{ 2 * 'ab' }}|{{ 'x' * 0 }}|{{ 'x' * -1 }}", .expected = "---|abab||" },
    });
    try expectRaises(&.{
        "{{ 1 // 0 }}",
        "{{ 7 % 0 }}",
        "{{ true + 1 }}",
        "{{ 1 - true }}",
        "{{ [1] + 1 }}",
        "{{ {} + {} }}",
        "{{ 'x' * true }}",
        "{{ 'x' * 2.0 }}",
    });
}

test "strings compare in byte order, other mixed pairs raise (v1.1.0)" {
    try expectRenders(&.{
        .{ .source = "{{ 'b' > 'a' }},{{ 'VBD' > 'VB' }},{{ 'a' <= 'a' }},{{ 'Z' < 'a' }},{{ 'ab' >= 'b' }},{{ '\xc3\xa9' > 'z' }},{{ '' < 'a' }}", .expected = "true,true,true,true,false,true,true" },
        .{ .source = "{{ 'a' < 'b' < 'c' }},{{ 'a' < 'c' < 'b' }}", .expected = "true,false" },
    });
    try expectRaises(&.{
        "{{ 'a' < 1 }}",
        "{{ true < 2 }}",
        "{{ [1] < [2] }}",
        "{{ none < 1 }}",
        "{{ {} < {} }}",
    });
}

/// `{{ ` and `n` minus signs before `1 }}`; called at compile time.
fn signedOne(comptime n: usize) []const u8 {
    const minus: [n]u8 = @splat('-');
    return "{{ " ++ minus ++ "1 }}";
}

test "a sign is unary wherever an operand starts (v1.1.0)" {
    try expectRenders(&.{
        .{ .source = "{% set x = true %}{{ 1 if false else -1 }},{{ not -1 }},{{ x and -2 }},{{ -3 if x }}", .expected = "-1,false,-2,-3" },
        .{ .source = "{% if false %}a{% elif -1 < 0 %}b{% endif %}", .expected = "b" },
        .{ .source = "{% set x = 3 %}{{ -x }},{{ - 1 }},{{ --x }},{{ 1 - -x }},{{ 1 -1 }},{{ x -1 }},{{ [x, -1][-1] }},{{ +x }},{{ -x|abs }}", .expected = "-3,-1,3,4,0,2,-1,3,3" },
        .{ .source = "{% set a = {'else': 3} %}{{ a.else - 1 }}", .expected = "2" },
        // a filter or a test takes the whole unary expression
        .{ .source = "{{ -1|abs }},{{ -(3|abs) }},{{ -2 is number }},{{ 4 is divisibleby(-2) }}", .expected = "1,-3,true,true" },
        .{ .source = comptime signedOne(126), .expected = "1" },
    });
    try expectRaises(&.{
        "{{ ~1 }}",
        "{{ }}",
        "{{ -'a' }}",
        "{{ -[1, 2]|length }}",
        // a test takes a bare argument only when a literal, list, dict or
        // name follows, and a sign is none: `(4 is divisibleby) - 2`
        "{{ 4 is divisibleby -2 }}",
        // every sign is a level of the parser's depth guard now
        comptime signedOne(127),
    });
}

test "sum adds the items or an attribute of them to start (v1.1.0)" {
    try expectRenders(&.{
        .{ .source = "{{ ([1, 2.5, 3]|sum) | string }},{{ [1, 2]|sum(start=10) }},{{ [{'w': 1}, {'w': 2}]|sum(attribute='w') }},{{ []|sum }}", .expected = "6.5,13,3,0" },
        .{ .source = "{{ [[1, 2], [3]]|sum(attribute='0') }},{{ [[1, 2], [3]]|sum(attribute=0) }},{{ [{'w': 1}]|sum('w', 5) }},{{ [1, 2]|sum(start=true) }},{{ missing|sum }},{{ [1, 2].sum() }}", .expected = "4,4,6,4,0,3" },
        .{ .source = "{{ ([1, 2]|sum(start=1.5)) | string }},{{ ([0.1, 0.2]|sum) | string }}", .expected = "4.5,0.30000000000000004" },
    });
    try expectRaises(&.{
        "{{ [true, 1]|sum }}",
        "{{ ['a']|sum }}",
        "{{ [{'w': 1}, {'x': 2}]|sum(attribute='w') }}",
        "{{ [1, 2]|sum(attribute='w') }}",
        "{{ [1, 2]|sum(foo=1) }}",
        "{{ [1]|sum('w', 1, 2) }}",
        "{{ [1, 2]|sum(start='a') }}",
        "{{ [1, 2]|sum(start=none) }}",
        "{{ {'a': 1}|sum }}",
        "{{ 'abc'|sum }}",
    });
}

test "divisibleby takes two integers and refuses zero (v1.1.0)" {
    try expectRenders(&.{
        .{ .source = "{% set m = -9223372036854775807 - 1 %}{{ m is divisibleby(-1) }},{{ 9 is divisibleby 3 }},{{ 10 is divisibleby 3 }},{{ -9 is divisibleby(-3) }}", .expected = "true,true,false,true" },
        .{ .source = "{{ [1, 2, 3, 4]|select('divisibleby', 2)|list }}", .expected = "[2, 4]" },
    });
    try expectRaises(&.{
        "{{ 10 is divisibleby(0) }}",
        "{{ 10 is not divisibleby 0 }}",
        "{{ 10 is divisibleby 2.5 }}",
        "{{ 10.0 is divisibleby 2 }}",
        "{{ 10 is divisibleby true }}",
        "{{ [1, 2]|select('divisibleby', 0)|list }}",
    });
}

test "a float becomes an integer saturating, NaN as 0 (v1.1.0)" {
    try expectRenders(&.{
        .{ .source = "{% set big = 1.0 * 9223372036854775807 * 4 %}{{ big|int }},{{ (-big)|int }},{{ (0.0 / 0)|int }},{{ (1.0 / 0)|int }},{{ 2.9|int }},{{ -2.9|int }}", .expected = "9223372036854775807,-9223372036854775808,0,9223372036854775807,2,-2" },
    });
}

test "a caller can be kept and called after its block (v1.1.0)" {
    try expectRenders(&.{
        .{ .source = "{% set ns = namespace(f=none) %}{% macro keep() %}{% set ns.f = caller %}{% endmacro %}{% macro outer(p) %}{% call keep() %}[{{ p }}]{% endcall %}{% endmacro %}{{ outer('a') }}{{ outer('b') }}{{ ns.f() }}{{ ns.f() }}", .expected = "[b][b]" },
        .{ .source = "{% macro m() %}{% set f = caller %}{{ f() }}{{ caller() }}{% set d = {'g': caller} %}{{ d.g() }}{% endmacro %}{% call m() %}x{% endcall %}", .expected = "xxx" },
    });
}

test "an integer mapping key stays an integer" {
    try expectRenders(&.{
        .{ .source = "{% set d = {16: 'c', 2: 'a', 10: 'b'} %}{% for k, v in d|dictsort %}{{ k + 1 }}{{ v }}{% endfor %}|{{ d|string }}|{% for k in d %}{{ k * 2 }},{% endfor %}|{{ d.keys()|list }}|{% for k, v in d|dictsort(reverse=true) %}{{ k }}{% endfor %}", .expected = "3a11b17c|{16: 'c', 2: 'a', 10: 'b'}|32,4,20,|[16, 2, 10]|16102" },
        // ByteDance Seed-OSS's thinking budget table: the first gear at or past the budget
        .{ .source = "{% set ns = namespace(interval=none) %}{% for k, v in {0: 0, 512: 128, 1024: 256, 16384: 1024}|dictsort %}{% if ns.interval is none and 600 <= k %}{% set ns.interval = v %}{% endif %}{% endfor %}{{ ns.interval }}", .expected = "256" },
        // dictsort is case-sensitive there
        .{ .source = "{% for k, v in {'b': 1, 'B': 2, 'a': 3}|dictsort %}{{ k }}{% endfor %}", .expected = "Bab" },
    });
}

test "a failed call still evaluates its arguments first, as llama.cpp's does" {
    try expectRaises(&.{"{{ nofn(1 // 0) }}"});
    const allocator = std.testing.allocator;
    var env = zigjinja.environment.Environment.init(allocator);
    defer env.deinit();
    env.llama_cpp_semantics = true;
    var record = zigjinja.stats.Stats.init(allocator);
    defer record.deinit();
    zigjinja.stats.active = &record;
    defer zigjinja.stats.active = null;
    var rt = zigjinja.runtime.Runtime.init(&env, allocator);
    defer rt.deinit();
    var vars = std.StringHashMap(zigjinja.value.Value).init(allocator);
    defer vars.deinit();
    const bound: zigjinja.value.Value = .{ .string = "hi" };
    try vars.put("x", bound);
    try std.testing.expectError(error.RuntimeError, rt.renderString("{{ nofn(x) }}", vars, "llama"));
    try std.testing.expect(record.isUsed(bound));
}

test "a slice of input or a repeated input string stays input" {
    const allocator = std.testing.allocator;
    var env = zigjinja.environment.Environment.init(allocator);
    defer env.deinit();
    env.llama_cpp_semantics = true;
    var record = zigjinja.provenance.Provenance.init(allocator);
    defer record.deinit();
    zigjinja.provenance.active = &record;
    defer zigjinja.provenance.active = null;
    var rt = zigjinja.runtime.Runtime.init(&env, allocator);
    defer rt.deinit();
    var vars = std.StringHashMap(zigjinja.value.Value).init(allocator);
    defer vars.deinit();
    try vars.put("x", .{ .string = try record.markInput("hello") });
    const out = try rt.renderString("{{ x[1:3] }}|{{ x * 2 }}|{{ x[0] }}", vars, "llama");
    defer allocator.free(out);
    const text = try record.decode(out);
    try std.testing.expectEqualStrings("el|hellohello|h", text);
    // "el" and "hellohello" are input; the separators and a single
    // character, which llama.cpp builds anew, are not
    const parts = record.partsOf(text).?;
    try std.testing.expectEqual(@as(usize, 4), parts.len);
    try std.testing.expectEqual(zigjinja.provenance.Part{ .len = 2, .input = true }, parts[0]);
    try std.testing.expectEqual(zigjinja.provenance.Part{ .len = 1, .input = false }, parts[1]);
    try std.testing.expectEqual(zigjinja.provenance.Part{ .len = 10, .input = true }, parts[2]);
    try std.testing.expectEqual(zigjinja.provenance.Part{ .len = 2, .input = false }, parts[3]);
}

test "strip takes Unicode whitespace and code points, and none (v1.1.1)" {
    try expectRenders(&.{
        .{ .source = "{% set s = '\u{3000}\u{00a0}hello\u{2003}\u{202f}' %}[{{ s|trim }}]|[{{ s.strip() }}]|[{{ s.lstrip() }}]|[{{ s.rstrip() }}]", .expected = "[hello]|[hello]|[hello\u{2003}\u{202f}]|[\u{3000}\u{a0}hello]" },
        .{ .source = "{% set t = '\u{3001}hi\u{3002}' %}{% set u = '\u{3000}\u{3001}hi\u{3000}' %}{% set c = '\u{3000}' %}[{{ t|trim(c) }}]|[{{ u|trim(c) }}]|[{{ u.rstrip(chars=c) }}]", .expected = "[\u{3001}hi\u{3002}]|[\u{3001}hi]|[\u{3000}\u{3001}hi]" },
        .{ .source = "{% set v = '\u{3000}hello\u{00a0}' %}[{{ v|trim(none) }}]|[{{ v|trim(chars=none) }}]|[{{ v.lstrip(none) }}]", .expected = "[hello]|[hello]|[hello\u{a0}]" },
    });
    try expectRaises(&.{
        "{{ 'hello'.strip(123) }}",
        "{{ 'xx'.lstrip('x', 'y') }}",
        "{{ 'xx'.rstrip(foo='x') }}",
    });
}

test "format fills {} placeholders, as llama.cpp's does" {
    try expectRenders(&.{
        .{ .source = "{{ 'a{}b{}' | format(1, 'x') }}", .expected = "a1bx" },
    });
}

test "replace with a count of 0 replaces nothing (v1.1.1)" {
    try expectRenders(&.{
        .{ .source = "{{ 'hello world'|replace('world', 'llama', 0) }}|{{ 'abc'|replace('', '-', 0) }}|{{ 'banana'|replace('a', 'X', -1) }}|{{ 'hello world'.replace('world', 'llama', 0) }}", .expected = "hello world|abc|bXnXnX|hello world" },
    });
}

test "a function is truthy and has no attributes (v1.1.1)" {
    try expectRenders(&.{
        .{ .source = "{% set p = {'type': 'array'} %}{{ 'yes' if p['items'] else 'no' }}|{{ p['items']['type'] is defined }}|{{ p.keys is defined }}|{{ p.default is defined }}|{{ 'y' if 'abc'.upper else 'n' }}|{{ 'abc'.upper.foo is defined }}", .expected = "yes|false|true|false|y|false" },
        .{ .source = "{% macro mm() %}m{% endmacro %}{{ 'y' if mm else 'n' }}{{ mm is defined }}", .expected = "ytrue" },
        // a macro kept in a variable is still that macro
        .{ .source = "{% macro mm(x) %}m{{ x }}{% endmacro %}{% set f = mm %}{{ f(1) }}|{{ f(x=2) }}", .expected = "m1|m2" },
    });
}

test "a macro is a defined function under strict undefined too (v1.1.1)" {
    const allocator = std.testing.allocator;
    var env = zigjinja.environment.Environment.init(allocator);
    defer env.deinit();
    env.llama_cpp_semantics = true;
    env.undefined_behavior = .strict;
    var rt = zigjinja.runtime.Runtime.init(&env, allocator);
    defer rt.deinit();
    var vars = std.StringHashMap(zigjinja.value.Value).init(allocator);
    defer vars.deinit();
    const out = try rt.renderString("{% macro mm() %}m{% endmacro %}{{ mm is defined }}|{{ 'y' if mm else 'n' }}|{{ missing is defined }}", vars, "llama");
    defer allocator.free(out);
    try std.testing.expectEqualStrings("true|y|false", out);
}

test "dict and namespace take a mapping or pairs before keywords (v1.1.1)" {
    try expectRenders(&.{
        .{ .source = "{% set d = {'a': 1, 'b': 2} %}{{ dict(d, c=3)|tojson }}|{{ dict(d, a=9)|tojson }}|{{ dict([['x', 1], ['y', 2]])|tojson }}|{{ dict(k='v')|tojson }}|{{ namespace(d, b=5).b }}", .expected = "{\"a\": 1, \"b\": 2, \"c\": 3}|{\"a\": 9, \"b\": 2}|{\"x\": 1, \"y\": 2}|{\"k\": \"v\"}|5" },
    });
    try expectRaises(&.{
        "{{ dict([1, 2]) }}",
        "{{ dict('ab') }}",
        "{{ dict({'a': 1}, {'b': 2}) }}",
        "{{ dict(none, a=1) }}",
    });
}

test "a string of no parts is not input (v1.1.1)" {
    const allocator = std.testing.allocator;
    var env = zigjinja.environment.Environment.init(allocator);
    defer env.deinit();
    env.llama_cpp_semantics = true;
    var record = zigjinja.provenance.Provenance.init(allocator);
    defer record.deinit();
    zigjinja.provenance.active = &record;
    defer zigjinja.provenance.active = null;
    var rt = zigjinja.runtime.Runtime.init(&env, allocator);
    defer rt.deinit();
    var vars = std.StringHashMap(zigjinja.value.Value).init(allocator);
    defer vars.deinit();
    try vars.put("x", .{ .string = try record.markInput("   ") });
    try vars.put("y", .{ .string = try record.markInput("ab") });
    const out = try rt.renderString("{{ (x|trim).replace('', 'R') }}|{{ y.replace('', '-') }}", vars, "llama");
    defer allocator.free(out);
    const text = try record.decode(out);
    try std.testing.expectEqualStrings("R|-a-b-", text);
    // "R" is built from a string of no parts: template text; "-a-b-" from input
    const parts = record.partsOf(text).?;
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqual(zigjinja.provenance.Part{ .len = 2, .input = false }, parts[0]);
    try std.testing.expectEqual(zigjinja.provenance.Part{ .len = 5, .input = true }, parts[1]);
}
