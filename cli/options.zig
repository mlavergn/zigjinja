//! The demo's command line: what it accepts, and its parse.
const std = @import("std");
const log = std.log.scoped(.zigjinja_demo_options);

/// What the command line asked for.
///
/// Parsed into a value rather than acted on inline so the parse is testable
/// without running a render.
pub const Options = struct {
    const Self = @This();

    /// Usage text, printed for `--help` and for a malformed command line.
    pub const usage =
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
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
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
        try std.testing.expect(std.mem.find(u8, Options.usage, flag) != null);
    }
}
