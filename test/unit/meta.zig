const std = @import("std");
const zigjinja = @import("zigjinja");
const environment = zigjinja.environment;
const meta = zigjinja.meta;

/// Parses `source` and returns the variables it reads but never binds.
///
/// The caller frees the result with `meta.freeVariables`; the environment and
/// the parsed template are torn down here, so every returned name is duped out
/// of the AST before it dies.
fn undeclared(allocator: std.mem.Allocator, source: []const u8) ![][]const u8 {
    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const parsed = try env.fromString(source, "test");
    defer if (env.template_cache == null) {
        parsed.deinit(allocator);
        allocator.destroy(parsed);
    };

    const borrowed = try meta.findUndeclaredVariables(allocator, parsed);
    defer meta.freeVariables(allocator, borrowed);

    const owned = try allocator.alloc([]const u8, borrowed.len);
    errdefer allocator.free(owned);
    for (borrowed, 0..) |name, index| owned[index] = try allocator.dupe(u8, name);

    return owned;
}

/// Releases what `undeclared` returned.
fn release(allocator: std.mem.Allocator, names: [][]const u8) void {
    for (names) |name| allocator.free(name);
    allocator.free(names);
}

/// Asserts the exact list, in order.
fn expectNames(allocator: std.mem.Allocator, source: []const u8, expected: []const []const u8) !void {
    const found = try undeclared(allocator, source);
    defer release(allocator, found);

    std.testing.expectEqual(expected.len, found.len) catch |err| {
        std.debug.print("source: {s}\nfound:", .{source});
        for (found) |name| std.debug.print(" {s}", .{name});
        std.debug.print("\n", .{});
        return err;
    };

    for (expected, found) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "meta: a template with no placeholders wants nothing" {
    try expectNames(std.testing.allocator, "just prose, no holes", &.{});
}

test "meta: a bare variable is wanted" {
    try expectNames(std.testing.allocator, "Hello {{ name }}", &.{"name"});
}

test "meta: a variable used twice is reported once, in first-appearance order" {
    try expectNames(std.testing.allocator, "{{ b }} {{ a }} {{ b }}", &.{ "b", "a" });
}

test "meta: a filter name is not a variable, but its arguments are" {
    // `default` is resolved in the environment's filter registry, never in the
    // context — offering it as a field would be asking for the impossible.
    try expectNames(std.testing.allocator, "{{ name | default(\"anon\") }}", &.{"name"});
    try expectNames(std.testing.allocator, "{{ name | default(fallback) }}", &.{ "name", "fallback" });
}

test "meta: a test name is not a variable" {
    // This parser wants the argument parenthesised; `is divisibleby 3` is a
    // syntax error rather than a supported spelling.
    try expectNames(std.testing.allocator, "{% if x is divisibleby(3) %}y{% endif %}", &.{"x"});
    try expectNames(std.testing.allocator, "{% if x is defined %}y{% endif %}", &.{"x"});
}

test "meta: an attribute is not a variable" {
    try expectNames(std.testing.allocator, "{{ user.name }}", &.{"user"});
    try expectNames(std.testing.allocator, "{{ user['name'] }}", &.{"user"});
    // The subscript itself can be one.
    try expectNames(std.testing.allocator, "{{ user[key] }}", &.{ "user", "key" });
}

test "meta: a variable inside a conditional is found" {
    try expectNames(
        std.testing.allocator,
        "{% if scope %}for {{ scope }}{% else %}{{ fallback }}{% endif %}",
        &.{ "scope", "fallback" },
    );
}

test "meta: an elif branch is walked too" {
    try expectNames(
        std.testing.allocator,
        "{% if a %}1{% elif b %}{{ c }}{% else %}{{ d }}{% endif %}",
        &.{ "a", "b", "c", "d" },
    );
}

test "meta: a loop target is supplied by the loop, not by the caller" {
    // The whole reason this is an AST walk rather than a regex: `item` is the
    // loop's own, and a form that asked for it would be asking for nonsense.
    try expectNames(
        std.testing.allocator,
        "{% for item in items %}{{ item }}{% endfor %}",
        &.{"items"},
    );
}

test "meta: the loop object is the loop's own" {
    try expectNames(
        std.testing.allocator,
        "{% for x in xs %}{{ loop.index }}{% endfor %}",
        &.{"xs"},
    );
}

test "meta: a loop target stops being bound after the loop" {
    // The frame is popped at `endfor`, so the later read is a real one.
    try expectNames(
        std.testing.allocator,
        "{% for item in items %}{{ item }}{% endfor %}{{ item }}",
        &.{ "items", "item" },
    );
}

test "meta: a set target is bound, and its value is read" {
    try expectNames(std.testing.allocator, "{% set greeting = salutation %}{{ greeting }}", &.{"salutation"});
}

test "meta: a set reading the name it binds reports the outer one" {
    // `{% set x = x %}` reads the caller's `x` before binding its own.
    try expectNames(std.testing.allocator, "{% set x = x %}{{ x }}", &.{"x"});
}

test "meta: a with block binds its targets only inside itself" {
    try expectNames(
        std.testing.allocator,
        "{% with total = a %}{{ total }}{% endwith %}{{ total }}",
        &.{ "a", "total" },
    );
}

test "meta: macro parameters are the macro's own" {
    try expectNames(
        std.testing.allocator,
        "{% macro row(label, value) %}{{ label }}: {{ value }}{% endmacro %}{{ row(x, y) }}",
        &.{ "x", "y" },
    );
}

test "meta: a macro parameter default is read in the enclosing scope" {
    try expectNames(
        std.testing.allocator,
        "{% macro row(label=fallback) %}{{ label }}{% endmacro %}",
        &.{"fallback"},
    );
}

test "meta: nested scopes do not leak outward" {
    try expectNames(
        std.testing.allocator,
        "{% for a in outer %}{% for b in a %}{{ b }}{% endfor %}{% endfor %}",
        &.{"outer"},
    );
}

test "meta: a conditional expression walks all three parts" {
    try expectNames(std.testing.allocator, "{{ a if b else c }}", &.{ "a", "b", "c" });
}

test "meta: binary and unary expressions are walked" {
    try expectNames(std.testing.allocator, "{{ a + b * c }}", &.{ "a", "b", "c" });
    try expectNames(std.testing.allocator, "{{ not flag }}", &.{"flag"});
}

test "meta: list literals and their elements are walked" {
    try expectNames(std.testing.allocator, "{{ [a, b, 3] }}", &.{ "a", "b" });
}

test "meta: a call's function and arguments are both read" {
    try expectNames(std.testing.allocator, "{{ fn(a, b) }}", &.{ "fn", "a", "b" });
}

test "meta: a for/else body is walked" {
    try expectNames(
        std.testing.allocator,
        "{% for x in xs %}{{ x }}{% else %}{{ empty }}{% endfor %}",
        &.{ "xs", "empty" },
    );
}

test "meta: a filter block names a filter, not a variable" {
    // `upper` parses as an ordinary Name, but the compiler resolves it through
    // the filter registry — offering it as a field would ask for the impossible.
    try expectNames(
        std.testing.allocator,
        "{% filter upper %}{{ name }}{% endfilter %}",
        &.{"name"},
    );
}

test "meta: the real fixture shapes" {
    // Straight from `../zigprompts/fixtures` once the `<x>` placeholders become
    // real ones: this is the shape the console has to build a form from.
    try expectNames(
        std.testing.allocator,
        "Write a concise commit message for {{ scope }}. {{ synopsis | default(\"Describe what changed.\") }}",
        &.{ "scope", "synopsis" },
    );
}
