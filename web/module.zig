const std = @import("std");
const builtin = @import("builtin");

/// The template engine this demo exercises.
pub const jinja = @import("zigjinja");

/// The command-line demo's barrel.
///
/// The process facts and the render wrapper are shared with it rather than
/// reimplemented: both demos answer the same question from the same data, and a
/// second copy of the clock arithmetic is a second place for it to be wrong.
pub const cli = @import("zigjinja_demo");

pub const Facts = cli.Facts;
pub const Report = cli.Report;
pub const Backend = cli.Backend;
pub const Outcome = cli.Outcome;
pub const Vars = cli.Vars;
pub const engine_name = cli.engine_name;
pub const version = cli.version;

pub const Handler = @import("handler.zig").Handler;
pub const Reply = @import("handler.zig").Reply;
pub const Page = @import("page.zig").Page;
pub const Server = @import("server.zig").Server;

/// Whether this build carries debug assertions.
pub const is_debug = builtin.mode == .debug;

pub const is_darwin = builtin.os.tag.isDarwin();
pub const is_windows = builtin.os.tag == .windows;

test {
    std.testing.refAllDecls(@This());
}
