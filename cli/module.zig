const std = @import("std");
const builtin = @import("builtin");

/// The template engine this demo exercises.
pub const jinja = @import("zigjinja");

/// Build-time constants, so nothing here re-declares a version.
pub const build_options = @import("build_options");

pub const Facts = @import("facts.zig").Facts;
pub const Options = @import("main.zig").Options;
pub const Report = @import("report.zig").Report;
pub const Backend = @import("report.zig").Backend;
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

test {
    std.testing.refAllDecls(@This());
}
