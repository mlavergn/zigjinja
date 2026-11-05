//! Barrel for the command-line demo: the process facts, the render wrapper, and the
//! constants both demos share.
const std = @import("std");
const log = std.log.scoped(.zigjinja_demo_module);
const builtin = @import("builtin");

/// The template engine this demo exercises.
pub const jinja = @import("zigjinja");

/// Build-time constants, so nothing here re-declares a version.
pub const build_options = @import("build_options");

/// The live process facts the report renders from.
pub const Facts = @import("facts.zig").Facts;
/// The demo's parsed command line.
pub const Options = @import("options.zig").Options;
/// Compiles and renders the report fixture.
pub const Report = @import("report.zig").Report;
/// Which execution backend rendered a template.
pub const Backend = @import("report.zig").Backend;
/// A rendered report and the backend that produced it.
pub const Outcome = @import("report.zig").Outcome;

/// Whether this build carries debug assertions.
pub const is_debug = builtin.mode == .debug;

/// The engine's display name, as the report prints it.
///
/// Named once here because both demos print it and the fixture interpolates it;
/// three spellings of the same product name is two too many.
pub const engine_name: []const u8 = "Zig Jinja";

/// The version both demos report.
pub const version: []const u8 = build_options.version;

/// The variable map the engine renders against.
///
/// Aliased because the type is spelled in every signature that builds or takes
/// one, and the spelling is long enough to obscure them.
pub const Vars = std.StringHashMap(jinja.Value);

// -----------------------------------------------------------------------------
// Unit Tests

test {
    // The logger ZIGSTYLE asks every file for; a barrel has nothing to log.
    _ = log;
    std.testing.refAllDecls(@This());
}
