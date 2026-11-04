//! Entry point of the command-line demo: renders the markdown report from live process facts.
const std = @import("std");
const mod = @import("module.zig");

/// Largest template file the demo will read.
///
/// Generous for any real template and small enough that a mistyped path to
/// something enormous fails quickly instead of filling memory.
const template_max: usize = 4 * 1024 * 1024;

/// What the command line asked for.
///
/// Parsed into a value rather than acted on inline so the parse is testable
/// without running a render.
pub const Options = struct {
    const Self = @This();

    /// Template to render, or null for the one built into the binary.
    template_path: ?[]const u8 = null,
    /// Where the render is written, or null for standard output.
    output_path: ?[]const u8 = null,
    /// Print the JSON context instead of rendering.
    context_only: bool = false,
    /// Print usage and exit.
    help: bool = false,

    /// Parses arguments, skipping the executable name.
    ///
    /// A flag that takes a value and is given none is an error rather than a
    /// silent default: `--out` with nothing after it is a mistake worth naming.
    ///
    /// - `arguments`: The arguments after the executable name.
    /// - Returns: The parsed options, borrowing `arguments`; fails with
    ///   `error.MissingTemplatePath` or `error.MissingOutputPath` for a flag missing its
    ///   value and `error.UnknownArgument` for anything unrecognised.
    pub fn parse(arguments: []const []const u8) !Self {
        var options: Self = .{};

        var index: usize = 0;
        while (index < arguments.len) : (index += 1) {
            const argument = arguments[index];

            if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) {
                options.help = true;
                continue;
            }
            if (std.mem.eql(u8, argument, "--context")) {
                options.context_only = true;
                continue;
            }
            if (std.mem.eql(u8, argument, "--template")) {
                index += 1;
                if (index >= arguments.len) return error.MissingTemplatePath;
                options.template_path = arguments[index];
                continue;
            }
            if (std.mem.eql(u8, argument, "--out")) {
                index += 1;
                if (index >= arguments.len) return error.MissingOutputPath;
                options.output_path = arguments[index];
                continue;
            }
            return error.UnknownArgument;
        }

        return options;
    }
};

/// Usage text, printed for `--help` and for a malformed command line.
const usage =
    \\zigjinja-demo — render a markdown report from live process facts
    \\
    \\usage: zigjinja-demo [--template PATH] [--out PATH] [--context]
    \\
    \\  --template PATH  render PATH instead of the built-in report template
    \\  --out PATH       write the render to PATH instead of standard output
    \\  --context        print the JSON context instead of rendering
    \\  --help, -h       print this text
    \\
    \\The context is read fresh on every run: the login name from the
    \\environment, the working directory, the UTC clock, and a bounded listing
    \\of the directory the demo was launched from.
    \\
;

/// Logging configuration: debug output in debug builds, warnings and above otherwise.
pub const std_options: std.Options = .{
    .log_level = if (mod.is_debug) .debug else .warn,
};

/// Renders the report template against live process facts.
///
/// The markdown goes to standard output and the one-line summary to standard
/// error, so `zigjinja-demo > report.md` captures clean markdown while the
/// reader still sees which backend ran.
///
/// - `init`: Runtime-supplied process state.
/// - Returns: Nothing on success; fails with the parse error after printing usage, with
///   the render error after naming it on standard error, or with any I/O error.
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var out_buffer: [16 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buffer);
    const out = &stdout.interface;

    var error_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &error_buffer);
    const errors = &stderr.interface;

    // `Args` is an iterator, not a slice, and the strings it yields are only
    // valid while it lives — so they are copied out and kept for the whole run,
    // since the parsed options borrow them.
    var argument_iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer argument_iterator.deinit();
    var arguments: std.ArrayList([]const u8) = .empty;
    defer {
        for (arguments.items) |argument| allocator.free(argument);
        arguments.deinit(allocator);
    }
    _ = argument_iterator.skip();
    while (argument_iterator.next()) |argument| {
        try arguments.append(allocator, try allocator.dupe(u8, argument));
    }

    const options = Options.parse(arguments.items) catch |err| {
        try errors.print("{s}\n\n{s}", .{ @errorName(err), usage });
        try errors.flush();
        return err;
    };

    if (options.help) {
        try out.writeAll(usage);
        return out.flush();
    }

    var facts: mod.Facts = try .init(allocator, io, init.minimal.environ);
    defer facts.deinit();

    if (options.context_only) {
        const document = try facts.toJson(allocator, mod.version);
        defer allocator.free(document);
        try out.writeAll(document);
        return out.flush();
    }

    // Borrowed when it names a path, embedded otherwise — freed only in the
    // first case, which is what `loaded` tracks.
    const loaded: ?[]const u8 = if (options.template_path) |path|
        try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(template_max))
    else
        null;
    defer if (loaded) |source| allocator.free(source);
    const source = loaded orelse mod.Report.template;
    const name = options.template_path orelse "report.md.jinja";

    var vars = try facts.toVars(allocator, mod.version);
    defer mod.Facts.release(allocator, &vars);

    // Strict, so a variable the template names but the context does not carry is
    // an error. That is the mode worth demonstrating: it is what catches a name
    // the engine would otherwise resolve by accident.
    var outcome = mod.Report.render(allocator, source, vars, name, .strict) catch |err| {
        try errors.print("{s}: {s}\n", .{ name, @errorName(err) });
        try errors.flush();
        return err;
    };
    defer outcome.deinit(allocator);

    if (options.output_path) |path| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = outcome.output });
        try out.print("wrote {s}\n", .{path});
        try out.flush();
    } else {
        try out.writeAll(outcome.output);
        try out.flush();
    }

    try errors.print("\nrendered {d} bytes via the {s} in {d}µs\n", .{
        outcome.output.len,
        outcome.backend.label(),
        outcome.elapsed_us,
    });
    try errors.flush();
}

// -----------------------------------------------------------------------------
// Unit Tests

test "no arguments means the built-in template to standard output" {
    const options = try Options.parse(&.{});

    try std.testing.expectEqual(@as(?[]const u8, null), options.template_path);
    try std.testing.expectEqual(@as(?[]const u8, null), options.output_path);
    try std.testing.expect(!options.context_only);
    try std.testing.expect(!options.help);
}

test "every flag parses" {
    const options = try Options.parse(&.{ "--template", "a.jinja", "--out", "b.md", "--context" });

    try std.testing.expectEqualStrings("a.jinja", options.template_path.?);
    try std.testing.expectEqualStrings("b.md", options.output_path.?);
    try std.testing.expect(options.context_only);
}

test "both spellings of help parse" {
    try std.testing.expect((try Options.parse(&.{"--help"})).help);
    try std.testing.expect((try Options.parse(&.{"-h"})).help);
}

test "a flag missing its value is an error, not a default" {
    try std.testing.expectError(error.MissingTemplatePath, Options.parse(&.{"--template"}));
    try std.testing.expectError(error.MissingOutputPath, Options.parse(&.{"--out"}));
}

test "an unknown argument is refused" {
    try std.testing.expectError(error.UnknownArgument, Options.parse(&.{"--colour"}));
}

test "usage names every flag it accepts" {
    for ([_][]const u8{ "--template", "--out", "--context", "--help" }) |flag| {
        try std.testing.expect(std.mem.find(u8, usage, flag) != null);
    }
}
