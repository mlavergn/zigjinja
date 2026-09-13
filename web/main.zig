const std = @import("std");
const mod = @import("module.zig");

pub const std_options: std.Options = .{
    .log_level = if (mod.is_debug) .debug else .warn,
};

/// Serves the template playground over HTTP until the process is stopped.
///
/// The whole demo is one binary: it binds a loopback port and serves a page that
/// renders an editable template against the live process facts, reporting which
/// of the engine's two backends ran each time. Nothing is written to disk and
/// nothing is retained between requests.
///
/// The port comes from `ZIGJINJA_WEB_PORT` when it is set, because a fixed port
/// is exactly the kind of value that is already taken on someone else's machine.
///
/// - `init`: Runtime-supplied process state.
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);

    const port = mod.Server.portFrom(allocator, init.minimal.environ);

    var server: mod.Server = .init(allocator, io, init.minimal.environ, port);
    defer server.deinit();

    try server.run(&stdout.interface, init.minimal.environ);
}
