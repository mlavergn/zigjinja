//! Entry point of the command-line demo: renders the markdown report from live process facts.
const std = @import("std");
const log = std.log.scoped(.zigjinja_demo_main);
const mod = @import("module.zig");

/// Largest template file the demo will read.
///
/// Generous for any real template and small enough that a mistyped path to
/// something enormous fails quickly instead of filling memory.
const template_max: usize = 4 * 1024 * 1024;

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
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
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

    const options = mod.Options.parse(arguments.items) catch |err| {
        try errors.print("{s}\n\n{s}", .{ @errorName(err), mod.Options.usage });
        try errors.flush();
        return err;
    };

    if (options.help) {
        try out.writeAll(mod.Options.usage);
        return out.flush();
    }

    var facts: mod.Facts = try .init(allocator, io, init.minimal.environ);
    defer facts.deinit();

    if (options.context_only) {
        const document = try facts.toJson(mod.version);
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

    var vars = try facts.toVars(mod.version);
    defer mod.Facts.release(allocator, &vars);

    // Strict, so a variable the template names but the context does not carry is
    // an error. That is the mode worth demonstrating: it is what catches a name
    // the engine would otherwise resolve by accident.
    var outcome = mod.Report.render(allocator, source, vars, name, .strict) catch |err| {
        try errors.print("{s}: {s}\n", .{ name, @errorName(err) });
        try errors.flush();
        return err;
    };
    defer outcome.deinit();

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
