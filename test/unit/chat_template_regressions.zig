//! Regression tests for parser and runtime bugs surfaced by real-world LLM
//! chat templates (DeepSeek-R1 in particular):
//! - parser infinite loop on {% set x = <postfix-on-literal> %} inside a block
//! - postfix trailers (.attr / [index] / (call)) after literals and call results
//! - negative indexing on strings and lists
//! - `is not <test>` negation
//! - split() string method / filter
//!
//! And from rendering llama.cpp's 68 model templates against its own engine
//! (llamazig's `make jinja-diff`): dict and tuple literals, statement keywords
//! used as names, conditional expressions without `else`, empty `else`
//! branches, statements nested in `set`/`filter`/`with` blocks, `-#}`,
//! `trim_blocks`/`lstrip_blocks`, `and`/`or` operands, `default`,
//! `selectattr` tests, attributes of scalars, and Python's dict, list and
//! string methods.
const std = @import("std");
const testing = std.testing;
const zigjinja = @import("zigjinja");
const environment = zigjinja.environment;
const runtime = zigjinja.runtime;
const value = zigjinja.value;

/// Render a template with no variables and compare against expected output
fn expectRender(expected: []const u8, source: []const u8) !void {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try testing.expectEqualStrings(expected, result);
}

test "set with subscript on literal inside if does not hang" {
    // Regression: this template spun forever in Parser.parse() because
    // parseStatement returned null without consuming tokens
    try expectRender("ok", "{% if true %}{% set c = [1,2][0] %}{% endif %}ok");
    try expectRender("ok", "{% if false %}{% set c = [1,2][0] %}{% endif %}ok");
    try expectRender("1", "{% if true %}{% set c = [1,2][0] %}{{ c }}{% endif %}");
    try expectRender("1", "{% for i in [1] %}{% set c = [1,2][0] %}{{ c }}{% endfor %}");
}

test "orphaned end tag is skipped instead of hanging" {
    try expectRender("ok", "{% endif %}ok");
    try expectRender("ok", "{% endfor %}ok");
}

test "negative indexing on strings and lists" {
    try expectRender("c", "{{ 'abc'[-1] }}");
    try expectRender("y", "{{ ['x','y'][-1] }}");
    try expectRender("y", "{% set l = ['x','y'] %}{{ l[-1] }}");
}

test "postfix trailers on literals and call results" {
    try expectRender("bcd", "{{ 'abcdef'[1:4] }}");
    try expectRender("2", "{{ range(3)[-1] }}");
    try expectRender("a", "{{ ('a,b').split(',')[0] }}");
    try expectRender("B", "{{ 'a b c'.split(' ')[1].upper() }}");
}

test "split filter follows Python str.split semantics" {
    try expectRender("b", "{{ 'a</think>b'.split('</think>')[-1] }}");
    try expectRender("b", "{{ ('a,b'|split(','))[-1] }}");
    // explicit separator keeps empty segments
    try expectRender("3", "{{ 'a,,b'.split(',')|length }}");
    // no separator splits on whitespace runs and drops empties
    try expectRender("2", "{{ '  a   b '.split()|length }}");
    // maxsplit limits the number of splits
    try expectRender("b,c", "{{ 'a,b,c'.split(',', 1)[-1] }}");
}

test "string predicate methods support chat-template guards" {
    try expectRender("true", "{{ '<tool_response>x'.startswith('<tool_response>') }}");
    try expectRender("false", "{{ '<tool_response>x'.endswith('</tool_response>') }}");
    try expectRender("false", "{{ 'abc'.startswith('', 4) }}");
}

test "mapping items method supports tuple loop targets" {
    try expectRender(
        "name=zigjinja",
        "{% for key, item in dict(name='zigjinja').items() %}{{ key }}={{ item }}{% endfor %}",
    );
}

test "chat-template concatenation and boolean guards are lazy" {
    try expectRender("a1b", "{{ 'a' ~ 1 ~ 'b' }}");
    try expectRender("ok", "{% if false and raise_exception('bad') %}bad{% else %}ok{% endif %}");
    try expectRender("ok", "{% if true or raise_exception('bad') %}ok{% endif %}");
}

test "whitespace-control markers trim only adjacent template data" {
    try expectRender("ab", "a   {{- 'b' }}");
    try expectRender("ab", "a{{ 'b' -}}   ");
    try expectRender("ab c", "a{%- set value = 'b' -%}{{ value }} c");
}

test "nested loop exits preserve the active loop and outer variable" {
    try expectRender(
        "empty",
        "{% for outer in [] %}{% for inner in [1] %}bad{% endfor %}{% else %}empty{% endfor %}",
    );
    try expectRender(
        "1121",
        "{% for outer in [1,2] %}{% for inner in [1,2] %}{{ outer }}{{ inner }}{% break %}{% endfor %}{% endfor %}",
    );
    try expectRender(
        "1222",
        "{% for outer in [1,2] %}{% for inner in [1,2] %}{% if inner == 1 %}{% continue %}{% endif %}{{ outer }}{{ inner }}{% endfor %}{% endfor %}",
    );
    try expectRender(
        "outer",
        "{% set item = 'outer' %}{% for item in [1,2] %}{% break %}{% endfor %}{{ item }}",
    );
    try expectRender(
        "ab",
        "{% for outer in [1,2] %}{% for inner in [1] %}{% break %}{% endfor %}{{ loop.cycle('a','b') }}{% endfor %}",
    );
}

test "is not negates a test" {
    try expectRender("T", "{% if 'x' is not none %}T{% else %}F{% endif %}");
    try expectRender("F", "{% if none is not none %}T{% else %}F{% endif %}");
    try expectRender("T", "{% set l = ['v'] %}{% if l[0] is not none %}T{% else %}F{% endif %}");
    try expectRender("T", "{% if 'x' is not defined %}F{% else %}T{% endif %}");
}

test "deepseek r1 assistant content shape renders" {
    // The exact statement shape from the DeepSeek-R1 chat template that
    // previously hung the parser and then failed with AttributeError in the
    // tree interpreter (namespace attr set disables the bytecode VM)
    try expectRender(
        "<A>y<E>",
        "{% set ns = namespace(is_tool=false) %}" ++
            "{% set content = 'x</think>y' %}" ++
            "{%- if ns.is_tool %}TOOL{%- set ns.is_tool = false -%}{%- else %}" ++
            "{% if '</think>' in content %}{% set content = content.split('</think>')[-1] %}{% endif %}" ++
            "{{ '<A>' + content + '<E>' }}" ++
            "{%- endif %}",
    );
}

/// `expectRender` with `trim_blocks` and `lstrip_blocks` on, as chat
/// templates are rendered.
fn expectRenderBlocks(expected: []const u8, source: []const u8) !void {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var env = environment.Environment.init(allocator);
    defer env.deinit();
    env.trim_blocks = true;
    env.lstrip_blocks = true;

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(value.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try testing.expectEqualStrings(expected, result);
}

test "dict literals, nested ones closing with }} inside {{ }}" {
    try expectRender("ok", "{% set x = {} %}ok");
    try expectRender("21", "{% set x = {'a': 1, 'b': {'c': 2},} %}{{ x.b.c }}{{ x['a'] }}");
    try expectRender("1", "{{ {'a': {'b': 1}}['a']['b'] }}");
    // Insertion order, as a Python dict iterates.
    try expectRender("zay", "{% for k in {'z': 1, 'a': 2, 'y': 3} %}{{ k }}{% endfor %}");
}

test "tuple literals and unpacking" {
    try expectRender("b", "{{ ('a', 'b')[1] }}");
    try expectRender("x1y2", "{% for a, b in [('x', 1), ('y', 2)] %}{{ a }}{{ b }}{% endfor %}");
    try expectRender("1", "{{ (1,)[0] }}");
}

test "statement keywords are names outside the statement position" {
    try expectRender("12", "{% for call in [1, 2] %}{{ call }}{% endfor %}");
    try expectRender("3", "{% set block = 3 %}{{ block }}");
    try expectRender("5", "{% macro f(call) %}{{ call }}{% endmacro %}{{ f(5) }}");
}

test "a conditional expression without else is undefined when false" {
    try expectRender("a,b", "{% for x in ['a', 'b'] %}{{ x }}{{ ',' if not loop.last }}{% endfor %}");
}

test "an empty else or elif branch does not swallow what follows" {
    try expectRender("AMARK", "{% if true %}A{% else %}{% endif %}MARK");
    try expectRender("MARK", "{% set t = true %}{% if not t %}A{% elif t %}{% else %}C{% endif %}MARK");
    // Constant conditions are folded; a false one must still reach its elifs.
    try expectRender("MARK", "{% if false %}A{% elif true %}{% else %}C{% endif %}MARK");
    try expectRender("DMARK", "{% if false %}A{% elif false %}{% elif true %}D{% endif %}MARK");
}

test "statements nested in set, filter and with blocks" {
    try expectRender("[AB]", "{% set x %}{% if true %}A{% endif %}B{% endset %}[{{ x }}]");
    try expectRender("AB", "{% filter upper %}{% if true %}a{% endif %}b{% endfilter %}");
    try expectRender("ab", "{% with %}{% if true %}a{% endif %}b{% endwith %}");
    try expectRender("[x]", "{% set s %}{% filter trim %}  x  {% endfilter %}{% endset %}[{{ s }}]");
}

test "-#} trims after a comment" {
    try expectRender("B", "{#- x -#}\n\nB");
}

test "trim_blocks and lstrip_blocks" {
    // The template's own trailing newline goes too (keep_trailing_newline off).
    try expectRenderBlocks("a\nb", "{% if true %}\na\n    {% endif %}\nb\n");
    // Whitespace after other text on the line is not a line's indentation.
    try expectRenderBlocks("x  y", "x  {% if true %}y{% endif %}");
    // `{{ }}` takes neither.
    try expectRenderBlocks("  1\n.", "  {{ 1 }}\n.");
}

test "and and or return an operand" {
    try expectRender("b", "{{ '' or 'b' }}");
    try expectRender("a", "{{ 'a' or 'b' }}");
    try expectRender("b", "{{ 'a' and 'b' }}");
    try expectRender("0", "{{ 0 and 'b' }}");
}

test "default replaces only undefined and none, unless boolean" {
    try expectRender("[X][][false][0][X][X]", "[{{ missing | default('X') }}][{{ '' | default('X') }}][{{ false | default('X') }}][{{ 0 | default('X') }}][{{ none | default('X') }}][{{ '' | default('X', true) }}]");
}

test "selectattr and rejectattr apply their test" {
    try expectRender("1:2", "{% set m = [{'role': 'system'}, {'role': 'user'}, {'role': 'user'}] %}{{ m | selectattr('role', 'equalto', 'system') | list | length }}:{{ m | rejectattr('role', 'equalto', 'system') | list | length }}");
    try expectRender("0", "{{ none | selectattr('type', 'equalto', 'x') | list | length }}");
}

test "an attribute of a scalar is undefined" {
    try expectRender("no", "{% set c = 'text' %}{{ 'yes' if c[0].type == 'thinking' else 'no' }}");
}

test "dict methods" {
    try expectRender("1|d|None", "{% set d = {'a': 1} %}{{ d.get('a') }}|{{ d.get('b', 'd') }}|{{ d.get('b') is none and 'None' }}");
    try expectRender("a=1,b=2,", "{% for k, v in {'a': 1, 'b': 2}.items() %}{{ k }}={{ v }},{% endfor %}");
    try expectRender("ab12", "{% set d = {'a': 1, 'b': 2} %}{{ d.keys() | join('') }}{{ d.values() | join('') }}");
}

test "list append and pop change the stored list" {
    try expectRender("12|1|2", "{% set ns = namespace(ids=[]) %}{% set _ = ns.ids.append(1) %}{% set _ = ns.ids.append(2) %}{{ ns.ids | join('') }}|{{ ns.ids.pop(0) }}|{{ ns.ids | join('') }}");
}

test "string methods as llama.cpp implements them" {
    try expectRender("b", "{{ 'a</think>b'.split('</think>')[-1] }}");
    // No separator: runs of whitespace, as Python splits.
    try expectRender("2", "{{ ' a  b '.split() | length }}");
    try expectRender("a|b c", "{{ 'a b c'.split(None, 1) | join('|') }}");
    try expectRender("a b|c", "{{ 'a b c'.rsplit(None, 1) | join('|') }}");
    try expectRender("x", "{{ '--x--'.strip('-') }}");
    try expectRender("x  ", "{{ '  x  '.lstrip() }}");
    try expectRender("<a|b>", "{{ '<{}|{}>'.format('a', 'b') }}");
    try expectRender("a-c", "{{ 'abc'.replace('b', '-') }}");
    try expectRender("yes", "{{ 'abc'.startswith('ab') and 'abc'.endswith('bc') and 'yes' }}");
    try expectRender("yes", "{{ 'abc'.endswith('c', 0, 99) and 'abc'.startswith('b', -2) and 'yes' }}");
}

test "dictsort gives key, value pairs" {
    try expectRender("a1x2", "{% for k, v in {'x': 2, 'a': 1} | dictsort %}{{ k }}{{ v }}{% endfor %}");
}
