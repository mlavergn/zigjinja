const std = @import("std");
const mod = @import("module.zig");

/// Which of the engine's two execution backends ran a render.
///
/// `compile()` picks the backend by exclusion: `templateHasUnsupportedFeatures`
/// walks the AST and falls back to the tree-walking interpreter when it finds
/// `import`, `from_import`, `include`, `extends`, `filter_block`, a non-name
/// `for` target, a `for ... if`, a block-bodied `{% set %}`, or a `set` to an
/// attribute. Everything else is compiled to bytecode.
///
/// Reported because nothing else in the repository shows a human which path ran,
/// and the two must agree on every template — a demo that makes the choice
/// visible is a demo that makes disagreement visible.
pub const Backend = enum {
    bytecode,
    ast,

    /// Reports the backend's name for display.
    pub fn label(self: Backend) []const u8 {
        return switch (self) {
            .bytecode => "bytecode VM",
            .ast => "AST interpreter",
        };
    }
};

/// What one render produced.
///
/// The output is owned; the backend and the timing are what the demos put in
/// front of the reader.
pub const Outcome = struct {
    const Self = @This();

    /// The rendered document, owned by whoever holds this.
    output: []const u8,
    /// Which backend executed it.
    backend: Backend,
    /// Wall time for compile plus render, in microseconds.
    elapsed_us: u64,

    /// Releases the outcome.
    ///
    /// - `allocator`: The allocator the output was drawn from.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
        self.output = &.{};
    }
};

/// Renders a template and reports how it was executed.
///
/// Deliberately uses the **manual four-step flow** — `fromString`, `compile`,
/// `Context.init`, `render` — rather than `Runtime.renderString`, which does all
/// four in one call. The long flow is the only one that hands the
/// `CompiledTemplate` back, and `compiled.bytecode` is the field that says which
/// backend will run. The README documents both; this is where the long one earns
/// its keep.
pub const Report = struct {
    const Self = @This();

    /// The report template both demos render by default.
    ///
    /// Reaches the binary as a build-declared anonymous import rather than a
    /// relative `@embedFile`, so the fixture can live outside this directory
    /// without the module reaching up out of its own tree.
    pub const template: []const u8 = @embedFile("report_template");

    /// Renders `source` against `vars`.
    ///
    /// The caller owns `vars` and every value in it; this borrows both for the
    /// duration of the render and frees neither.
    ///
    /// - `allocator`: Allocator the output is drawn from.
    /// - `source`: Template source.
    /// - `vars`: Variables to render against.
    /// - `name`: Template name, used in error messages.
    /// - `undefined_behavior`: How an undefined variable is treated.
    /// - Returns: The outcome, owned by the caller.
    pub fn render(allocator: std.mem.Allocator, source: []const u8, vars: mod.Vars, name: []const u8, undefined_behavior: mod.jinja.value.UndefinedBehavior) !Outcome {
        var timer: mod.jinja.time.Timer = .start();

        var environment = mod.jinja.Environment.init(allocator);
        defer environment.deinit();
        environment.undefined_behavior = undefined_behavior;

        const parsed = try environment.fromString(source, name);
        // The environment's cache owns the template once caching is on; only an
        // uncached one is ours to free.
        defer if (environment.template_cache == null) {
            parsed.deinit(allocator);
            allocator.destroy(parsed);
        };

        var compiled = try mod.jinja.compiler.compile(&environment, parsed, name, allocator);
        defer compiled.deinit();

        // Read before rendering: the field is what `compile` decided, and the
        // render does not change it.
        const backend: Backend = if (compiled.bytecode != null) .bytecode else .ast;

        var context = try mod.jinja.context.Context.init(&environment, vars, name, allocator);
        defer context.deinit();

        const output = try compiled.render(&context, allocator);
        errdefer allocator.free(output);

        return .{
            .output = output,
            .backend = backend,
            .elapsed_us = timer.elapsedNs() / std.time.ns_per_us,
        };
    }

    /// Parses an `undefined_behavior` name.
    ///
    /// Accepts exactly the four the engine defines, so an unrecognised name is a
    /// caller error rather than a silent fallback to the most permissive mode —
    /// quietly downgrading `strict` would hide the very mistakes it exists to
    /// catch.
    ///
    /// - `name`: The mode name.
    /// - Returns: The mode, or null when the name is not one of the four.
    pub fn behaviorFrom(name: []const u8) ?mod.jinja.value.UndefinedBehavior {
        const known = .{
            .{ "strict", mod.jinja.value.UndefinedBehavior.strict },
            .{ "lenient", mod.jinja.value.UndefinedBehavior.lenient },
            .{ "debug", mod.jinja.value.UndefinedBehavior.debug },
            .{ "chainable", mod.jinja.value.UndefinedBehavior.chainable },
        };
        inline for (known) |pair| {
            if (std.mem.eql(u8, name, pair[0])) return pair[1];
        }
        return null;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "the bundled template is embedded and is the report" {
    try std.testing.expect(Report.template.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, Report.template, "Environment Report") != null);
}

test "the bundled template renders and runs on the bytecode backend" {
    var facts: mod.Facts = try .init(std.testing.allocator, std.testing.io, .{ .block = .empty });
    defer facts.deinit();

    var vars = try facts.toVars(std.testing.allocator, "0.0.0-test");
    defer mod.Facts.release(std.testing.allocator, &vars);

    var outcome = try Report.render(std.testing.allocator, Report.template, vars, "report", .strict);
    defer outcome.deinit(std.testing.allocator);

    try std.testing.expect(outcome.output.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, outcome.output, "# Environment Report") != null);
    // The fixture avoids every construct on the fallback list, so a change that
    // pushes it onto the AST path should fail here rather than pass unnoticed.
    try std.testing.expectEqual(Backend.bytecode, outcome.backend);
}

test "a template using a fallback feature reports the AST backend" {
    var vars: mod.Vars = .init(std.testing.allocator);
    defer vars.deinit();

    // `filter_block` is on the exclusion list, so this cannot compile to bytecode.
    var outcome = try Report.render(
        std.testing.allocator,
        "{% filter upper %}shout{% endfilter %}",
        vars,
        "fallback",
        .strict,
    );
    defer outcome.deinit(std.testing.allocator);

    try std.testing.expectEqual(Backend.ast, outcome.backend);
    try std.testing.expectEqualStrings("SHOUT", outcome.output);
}

test "an unknown filter surfaces as an error rather than partial output" {
    var vars: mod.Vars = .init(std.testing.allocator);
    defer vars.deinit();

    try std.testing.expectError(
        error.RuntimeError,
        Report.render(std.testing.allocator, "{{ 1 | nosuchfilter }}", vars, "broken", .strict),
    );
}

test "a malformed tag truncates the render instead of failing" {
    var vars: mod.Vars = .init(std.testing.allocator);
    defer vars.deinit();

    // Documents engine behaviour rather than endorsing it. The parser reports no
    // syntax error for a malformed tag, so text before the bad tag renders and
    // everything after it is silently dropped. A newline anywhere inside a
    // `{% %}` tag does the same thing.
    //
    // The web demo therefore cannot rely on an error to tell a visitor their
    // template is wrong: truncated output is the only signal there is.
    var outcome = try Report.render(std.testing.allocator, "before{% for %}after", vars, "malformed", .strict);
    defer outcome.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("before", outcome.output);
}

test "every undefined-behavior name maps, and nothing else does" {
    try std.testing.expectEqual(mod.jinja.value.UndefinedBehavior.strict, Report.behaviorFrom("strict").?);
    try std.testing.expectEqual(mod.jinja.value.UndefinedBehavior.lenient, Report.behaviorFrom("lenient").?);
    try std.testing.expectEqual(mod.jinja.value.UndefinedBehavior.debug, Report.behaviorFrom("debug").?);
    try std.testing.expectEqual(mod.jinja.value.UndefinedBehavior.chainable, Report.behaviorFrom("chainable").?);
    try std.testing.expectEqual(@as(?mod.jinja.value.UndefinedBehavior, null), Report.behaviorFrom("permissive"));
}

test "the backend labels are distinct" {
    try std.testing.expect(!std.mem.eql(u8, Backend.bytecode.label(), Backend.ast.label()));
}
