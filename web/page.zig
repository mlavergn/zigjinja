//! The playground page and its vendored markdown renderer, embedded in the binary.
const std = @import("std");
const log = std.log.scoped(.zigjinja_web_page);

/// The static assets the demo serves, embedded rather than read from disk.
///
/// Embedded so the executable is the whole demo: `zig build demo` produces one
/// binary that serves a working page with no working directory, no asset path,
/// and nothing to install. The page talks to the same JSON API a non-browser
/// client would, so what it exercises is the API rather than a private back
/// channel.
pub const Page = struct {
    const Self = @This();

    /// The page's markup, script, and styling, as one document.
    pub const html: []const u8 = @embedFile("index.html");

    /// The vendored markdown renderer the preview pane uses.
    ///
    /// Served from the binary rather than a CDN so the demo works with no
    /// network. `web/vendor/README.md` records where it came from and what it is.
    pub const marked: []const u8 = @embedFile("vendor/marked.umd.js");

    /// SHA-256 of `marked`, as recorded in `web/vendor/README.md`.
    ///
    /// Duplicated from that file on purpose: the test below is what keeps the two
    /// honest, so a bundle swapped or edited without updating its provenance
    /// fails the build rather than quietly shipping.
    pub const marked_digest: []const u8 = "b147274a9ce27d17276587167e49483d719f6893eeca3a3667a59797661d3556";

    /// The path the page loads the renderer from.
    pub const marked_path: []const u8 = "/vendor/marked.umd.js";

    /// Reports the content type the page is served with.
    ///
    /// Named here rather than spelled at the response site so the page and its
    /// type cannot drift apart, and stated with a charset because a browser that
    /// guesses one will occasionally guess wrong.
    ///
    /// - Returns: The `Content-Type` value for `html`, a static string.
    pub fn contentType() []const u8 {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
        return "text/html; charset=utf-8";
    }

    /// Reports the content type the renderer is served with.
    ///
    /// - Returns: The `Content-Type` value for `marked`, a static string.
    pub fn scriptContentType() []const u8 {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
        return "text/javascript; charset=utf-8";
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "the page is embedded and is a document" {
    try std.testing.expect(Page.html.len > 0);
    try std.testing.expect(std.mem.find(u8, Page.html, "<!doctype html>") != null);
}

test "the page loads the renderer from the path the server answers" {
    try std.testing.expect(std.mem.find(u8, Page.html, Page.marked_path) != null);
}

test "the vendored renderer matches its recorded digest" {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(Page.marked, &digest, .{});

    var hex: [std.crypto.hash.sha2.Sha256.digest_length * 2]u8 = undefined;
    _ = try std.mem.print(&hex, "{x}", .{&digest});

    try std.testing.expectEqualStrings(Page.marked_digest, &hex);
}

test "the vendored renderer is the UMD build, so a plain script tag defines the global" {
    try std.testing.expect(std.mem.find(u8, Page.marked, "marked") != null);
    // The UMD preamble; the ESM build has an `export` instead and would leave
    // `window.marked` undefined.
    try std.testing.expect(std.mem.find(u8, Page.marked, "module.exports") != null);
}
