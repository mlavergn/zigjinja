//! Barrel for the web playground: the HTTP server, the render handler, the embedded
//! page, and what it borrows from the command-line demo.
const std = @import("std");
const log = std.log.scoped(.zigjinja_web_module);
const builtin = @import("builtin");

/// The template engine this demo exercises.
pub const jinja = @import("zigjinja");

/// The command-line demo's barrel.
///
/// The process facts and the render wrapper are shared with it rather than
/// reimplemented: both demos answer the same question from the same data, and a
/// second copy of the clock arithmetic is a second place for it to be wrong.
pub const cli = @import("zigjinja_demo");

/// The live process facts, shared with the command-line demo.
pub const Facts = cli.Facts;
/// The render wrapper, shared with the command-line demo.
pub const Report = cli.Report;
/// Which execution backend rendered a template.
pub const Backend = cli.Backend;
/// A rendered template and the backend that produced it.
pub const Outcome = cli.Outcome;
/// The variable map the engine renders against.
pub const Vars = cli.Vars;
/// The engine's display name.
pub const engine_name = cli.engine_name;
/// The version both demos report.
pub const version = cli.version;

/// Turns a render request into a reply.
pub const Handler = @import("handler.zig").Handler;
/// What `/api/render` answers with.
pub const Reply = @import("reply.zig").Reply;
/// The embedded playground page.
pub const Page = @import("page.zig").Page;
/// The loopback HTTP server.
pub const Server = @import("server.zig").Server;

/// Whether this build carries debug assertions.
pub const is_debug = builtin.mode == .debug;

/// Whether the target is a Darwin system.
pub const is_darwin = builtin.os.tag.isDarwin();
/// Whether the target is Windows.
pub const is_windows = builtin.os.tag == .windows;

// -----------------------------------------------------------------------------
// Unit Tests

test {
    // The logger ZIGSTYLE asks every file for; a barrel has nothing to log.
    _ = log;
    std.testing.refAllDecls(@This());
}
