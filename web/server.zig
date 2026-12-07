//! The playground's loopback HTTP server: one connection at a time, keep-alive off.
const std = @import("std");
const log = std.log.scoped(.zigjinja_web_server);
const mod = @import("module.zig");

/// The demo's HTTP front end.
///
/// Deliberately the plainest server that can exercise the engine: one connection
/// at a time, on the loopback interface, with no TLS and no authentication. It
/// exists to show what the template engine does, and every request it serves
/// turns into a render the moment it has been routed.
///
/// **Not a production server, and it is not trying to be.** Serving one
/// connection at a time is also what keeps the demo's own behaviour out of the
/// way — and it is load bearing rather than merely simple: the engine's render
/// arena is thread-local, so a concurrent server would be demonstrating the
/// allocator's threading rather than the engine's rendering.
pub const Server = struct {
    const Self = @This();

    /// Head and body buffers per connection. Large enough for the page and for a
    /// pasted template, and small enough to sit on the stack.
    const buffer_size: usize = 64 * 1024;

    /// Largest request body the demo accepts.
    const body_max: usize = 4 * 1024 * 1024;

    /// The IANA user port range, inclusive: below it needs privileges, and above
    /// it is the ephemeral range the OS hands out to outbound connections.
    pub const min_port: u16 = 1024;
    /// Upper end of the IANA user port range, inclusive.
    pub const max_port: u16 = 49151;

    /// Environment variable the port is read from.
    pub const port_variable: []const u8 = "ZIGJINJA_WEB_PORT";

    /// Environment variable that suppresses the browser launch when set to `0`.
    pub const open_variable: []const u8 = "ZIGJINJA_WEB_OPEN";

    /// Allocator request bodies and replies are drawn from.
    allocator: std.mem.Allocator,
    /// I/O implementation the socket and every render run under.
    io: std.Io,
    /// Answers the API routes.
    handler: mod.Handler,
    /// TCP port `run` binds on the loopback interface.
    port: u16,

    /// Creates a server bound to nothing yet.
    ///
    /// Binding happens in `run`, so a caller that only wants to know the
    /// configuration never takes the port.
    ///
    /// - `allocator`: Allocator replies are drawn from.
    /// - `io`: I/O implementation the socket and every render run under.
    /// - `environ`: Process environment handed to each context read.
    /// - `port`: TCP port to listen on, or null to pick one at random.
    /// - Returns: The initialised value.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, port: ?u16) Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
        return .{
            .allocator = allocator,
            .io = io,
            .handler = .init(allocator, io, environ),
            .port = port orelse Self.randomPort(io),
        };
    }

    /// Releases the server.
    ///
    /// The listening socket is closed by `run`, which is the only thing that
    /// opens one.
    pub fn deinit(self: *Self) void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
        self.handler.deinit();
    }

    /// Binds the port and serves until the process is stopped.
    ///
    /// Never returns on its own: a demo runs until someone interrupts it. A
    /// connection that fails mid-request is logged and dropped rather than taking
    /// the server down, so a browser that gives up does not end the session.
    ///
    /// - `out`: Where the startup banner is written.
    /// - `environ`: Process environment, read for the browser opt-out.
    /// - Returns: Fails only when the port cannot be bound.
    pub fn run(self: *Self, out: *std.Io.Writer, environ: std.process.Environ) !void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
        var listener = try address.listen(self.io, .{ .reuse_address = true });
        defer listener.socket.close(self.io);

        try out.print("{s} {s} playground on http://127.0.0.1:{d}\n", .{
            mod.engine_name, mod.version, self.port,
        });
        try out.print("  template  the bundled markdown report, editable in the page\n", .{});
        try out.print("  context   read fresh per request — user, directory, UTC clock\n", .{});
        try out.print("  stop      ctrl-c\n\n", .{});
        try out.flush();

        // After the banner, not before: if the launch fails the operator still has
        // the address on screen, which is the whole fallback.
        if (self.wantsBrowser(environ)) {
            var url_buffer: [64]u8 = undefined;
            const url = std.mem.print(&url_buffer, "http://127.0.0.1:{d}/", .{self.port}) catch return;
            self.openInBrowser(url);
        }

        while (true) self.acceptOne(&listener);
    }

    /// Accepts one connection, serves it, and closes it.
    ///
    /// Split out of `run`'s loop so a test can drive exactly one connection —
    /// `run` itself never returns. A connection that fails mid-request is logged
    /// and dropped rather than taking the server down, so a browser that gives up
    /// does not end the session.
    ///
    /// - `listener`: The bound listening socket.
    pub fn acceptOne(self: *Self, listener: *std.Io.net.Server) void {
        const stream = listener.accept(self.io) catch |err| {
            log.debug("{s}:{d} :: accept failed [{t}]", .{ @src().file, @src().line, err });
            return;
        };
        defer stream.close(self.io);

        self.serve(stream) catch |err| {
            log.debug("{s}:{d} :: connection ended [{t}]", .{ @src().file, @src().line, err });
        };
    }

    /// Reports the port the demo should bind.
    ///
    /// A port is a per-machine value, so there is no default worth hardcoding: an
    /// environment naming none asks for a random one instead. Anything
    /// unparseable is treated the same way, so a typo costs a different port
    /// rather than a demo that will not start.
    ///
    /// - `allocator`: Allocator the environment value is read into.
    /// - `environ`: Process environment the port is read from.
    /// - Returns: The port named, or null to pick one at random.
    pub fn portFrom(allocator: std.mem.Allocator, environ: std.process.Environ) ?u16 {
        const text = environ.getAlloc(allocator, Self.port_variable) catch return null;
        defer allocator.free(text);
        return std.fmt.parseInt(u16, text, 10) catch null;
    }

    /// Serves one request, then closes the connection.
    ///
    /// **Keep-alive is deliberately off, and that is not a simplification.** This
    /// server accepts one connection at a time, and a browser opens several at
    /// once — the page's two startup fetches race, and a favicon probe joins them.
    /// Held open by keep-alive, the first connection would never close, so the
    /// others would sit unaccepted forever and the page would hang half-loaded.
    /// Closing after each response lets the kernel queue the rest and the accept
    /// loop take them in turn.
    ///
    /// A sequential client never notices; a browser does, immediately.
    ///
    /// - `stream`: The accepted connection.
    fn serve(self: *Self, stream: std.Io.net.Stream) !void {
        var read_buffer: [Self.buffer_size]u8 = undefined;
        var write_buffer: [Self.buffer_size]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var writer = stream.writer(self.io, &write_buffer);

        var http: std.http.Server = .init(&reader.interface, &writer.interface);
        if (http.reader.state != .ready) return;

        var request = http.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing => return,
            else => return err,
        };
        try self.dispatch(&request);
    }

    /// Routes one request and writes its answer.
    ///
    /// The whole routing table, kept in one function so the demo's surface can be
    /// read top to bottom. Anything unrecognised is a `404` rather than a hang.
    ///
    /// - `request`: The request to answer.
    fn dispatch(self: *Self, request: *std.http.Server.Request) !void {
        const path = Self.pathOf(request.head.target);
        const method = request.head.method;

        if (std.mem.eql(u8, path, "/") and method == .GET) {
            return request.respond(mod.Page.html, .{
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "content-type", .value = mod.Page.contentType() }},
            });
        }

        if (std.mem.eql(u8, path, mod.Page.marked_path) and method == .GET) {
            return request.respond(mod.Page.marked, .{
                .keep_alive = false,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = mod.Page.scriptContentType() },
                    // The bundle is pinned to a version and served from the
                    // binary, so it cannot change without a rebuild.
                    .{ .name = "cache-control", .value = "public, max-age=31536000, immutable" },
                },
            });
        }

        if (std.mem.eql(u8, path, "/api/template")) {
            if (method != .GET) return Self.fail(request, .method_not_allowed, "the template takes GET");
            return Self.answer(request, self.handler.templateSource());
        }

        if (std.mem.eql(u8, path, "/api/context")) {
            if (method != .GET) return Self.fail(request, .method_not_allowed, "the context takes GET");
            return Self.answer(request, self.handler.context());
        }

        if (std.mem.eql(u8, path, "/api/render")) {
            if (method != .POST and method != .PUT) {
                return Self.fail(request, .method_not_allowed, "a render takes POST");
            }
            // Refused before reading when the client declares the length, and
            // after when a chunked body runs over: either way a 413 goes out
            // rather than a connection dropped with no answer.
            const too_large = "the request body is too large";
            if (request.head.content_length) |length| {
                if (length > Self.body_max) {
                    // Declined, not deferred: `respond` would otherwise send
                    // `100 Continue` first and invite the upload it refuses.
                    request.head.expect = null;
                    return Self.fail(request, .payload_too_large, too_large);
                }
            }
            const body = self.readBody(request) catch |err| switch (err) {
                error.StreamTooLong => return Self.fail(request, .payload_too_large, too_large),
                else => return err,
            };
            defer self.allocator.free(body);
            return Self.answer(request, self.handler.render(body));
        }

        return Self.fail(request, .not_found, "no such route");
    }

    /// Writes a handler's outcome, whichever way it went.
    ///
    /// The one place an error becomes a status, so no handler writes a response
    /// of its own and the mapping cannot drift between routes.
    ///
    /// - `request`: The request being answered.
    /// - `outcome`: What the handler produced.
    fn answer(request: *std.http.Server.Request, outcome: anyerror!mod.Reply) !void {
        var reply = outcome catch |err| {
            log.debug("{s}:{d} :: handler failed [{t}]", .{ @src().file, @src().line, err });
            return Self.fail(request, .internal_server_error, @errorName(err));
        };
        defer reply.deinit();

        try request.respond(reply.body, .{
            .status = reply.status,
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "content-type", .value = reply.content_type }},
        });
    }

    /// Writes an error as JSON.
    ///
    /// JSON rather than plain text so a client parses one shape whatever
    /// happened, which is what lets the page report a failure without a second
    /// code path.
    ///
    /// - `request`: The request being answered.
    /// - `status`: The status to report.
    /// - `reason`: A short human-readable explanation.
    fn fail(request: *std.http.Server.Request, status: std.http.Status, reason: []const u8) !void {
        var buffer: [256]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        // A reason too long for the buffer still answers in the same shape.
        const body = if (mod.Reply.writeFailure(&out, reason)) out.buffered() else |_| "{\"ok\":false,\"error\":\"failed\"}";
        try request.respond(body, .{
            .status = status,
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        });
    }

    /// Reads a request's whole body.
    ///
    /// **Invalidates every slice in `request.head`**, including the target and the
    /// content type, because the body reader reuses the buffer they point into.
    /// Anything still needed afterwards must be copied before this is called —
    /// which is why the routes above read the path before reaching here.
    ///
    /// - `request`: The request whose body is read.
    /// - Returns: The body, owned by the caller.
    fn readBody(self: *Self, request: *std.http.Server.Request) ![]u8 {
        var buffer: [Self.buffer_size]u8 = undefined;
        const reader = try request.readerExpectContinue(&buffer);
        return reader.allocRemaining(self.allocator, .limited(Self.body_max));
    }

    /// Reports whether the demo should open a browser at startup.
    ///
    /// On by default, because a demo that makes the operator copy a URL out of
    /// the terminal has an avoidable step in it. Off when the opt-out variable is
    /// `0`, which is what a headless host, a scripted run, or anyone who simply
    /// wants the server and not a new tab will want.
    ///
    /// - `environ`: Process environment the setting is read from.
    /// - Returns: Whether a browser should be launched.
    fn wantsBrowser(self: *const Self, environ: std.process.Environ) bool {
        const text = environ.getAlloc(self.allocator, Self.open_variable) catch return true;
        defer self.allocator.free(text);
        return !std.mem.eql(u8, text, "0");
    }

    /// Launches the system browser at the demo page, best effort.
    ///
    /// Failure is deliberately not fatal: a headless host has no browser to
    /// launch, the launcher may not be on `PATH`, and the server is perfectly
    /// usable without one — the address is already on screen either way.
    ///
    /// - `url`: The address to open.
    fn openInBrowser(self: *const Self, url: []const u8) void {
        const argv: []const []const u8 = if (mod.is_darwin)
            &.{ "open", url }
        else if (mod.is_windows)
            // The empty argument is the window title `start` expects before a
            // URL; without it the URL is consumed as the title and nothing opens.
            &.{ "cmd", "/c", "start", "", url }
        else
            &.{ "xdg-open", url };

        var child = std.process.spawn(self.io, .{
            .argv = argv,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |err| {
            log.warn("{s}:{d} :: could not launch a browser for [{s}] [{t}]", .{
                @src().file, @src().line, url, err,
            });
            return;
        };

        // The launcher exits as soon as it has handed the URL off; waiting reaps
        // it rather than leaving a zombie for the lifetime of the server.
        _ = child.wait(self.io) catch |err| {
            log.warn("{s}:{d} :: browser launcher did not exit cleanly [{t}]", .{
                @src().file, @src().line, err,
            });
        };
    }

    /// Picks a port at random from the user range.
    ///
    /// Random rather than fixed so several demos can run side by side, and so a
    /// port left open by an earlier run is not the one the next one wants. Drawn
    /// from `io.random`, the seeded generator rather than `randomSecure`: the
    /// port only has to be unlikely to collide, and nothing about it is a secret.
    ///
    /// A collision shows up as a bind failure at startup rather than as anything
    /// subtler — the port variable is the way out.
    ///
    /// - `io`: I/O implementation supplying the entropy.
    /// - Returns: A port in `min_port...max_port`.
    fn randomPort(io: std.Io) u16 {
        var bytes: [2]u8 = undefined;
        io.random(&bytes);

        const span: u32 = @as(u32, Self.max_port) - Self.min_port + 1;
        const value: u32 = std.mem.readInt(u16, &bytes, .little);
        return @intCast(Self.min_port + value % span);
    }

    /// Reports the path part of a request target, without any query.
    ///
    /// The demo routes on the path alone; a query is the client's business and is
    /// never part of which route answers.
    ///
    /// - `target`: The request target as sent.
    /// - Returns: The path, borrowed from `target`.
    fn pathOf(target: []const u8) []const u8 {
        const mark = std.mem.findScalar(u8, target, '?') orelse return target;
        return target[0..mark];
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "a server with no port named picks one in the user range" {
    var server: Server = .init(std.testing.allocator, std.testing.io, .{ .block = .empty }, null);
    defer server.deinit();

    try std.testing.expect(server.port >= Server.min_port);
    try std.testing.expect(server.port <= Server.max_port);
}

test "a server binds the port it is given" {
    var server: Server = .init(std.testing.allocator, std.testing.io, .{ .block = .empty }, 8080);
    defer server.deinit();

    try std.testing.expectEqual(@as(u16, 8080), server.port);
}

test "an environment naming no port asks for a random one" {
    try std.testing.expectEqual(
        @as(?u16, null),
        Server.portFrom(std.testing.allocator, .{ .block = .empty }),
    );
}

test "the path drops a query" {
    try std.testing.expectEqualStrings("/api/render", Server.pathOf("/api/render?x=1"));
    try std.testing.expectEqualStrings("/api/render", Server.pathOf("/api/render"));
    try std.testing.expectEqualStrings("/", Server.pathOf("/?"));
}

test "a browser is launched unless the environment opts out" {
    var server: Server = .init(std.testing.allocator, std.testing.io, .{ .block = .empty }, 8080);
    defer server.deinit();

    try std.testing.expect(server.wantsBrowser(.{ .block = .empty }));
}

/// Sends one raw request to a freshly bound server and reads the start of its
/// answer, so a test asserts on the bytes a client actually receives.
///
/// - `io`: I/O implementation the server and the client run under.
/// - `request`: The request, head and any body, as sent on the wire.
/// - `seen`: Where the answer is read into.
/// - Returns: The answer's leading bytes, borrowed from `seen`, lowercased so
///   a header written by std.http matches whatever its case; skips the test
///   when no port could be bound.
fn exchange(io: std.Io, request: []const u8, seen: *[512]u8) ![]const u8 {
    var server: Server = .init(std.testing.allocator, io, .{ .block = .empty }, null);
    defer server.deinit();

    // `std.Io.net.Server` does not report the address it bound, so a port-0 bind
    // could not be connected to. Ports are drawn the way the server draws them
    // and retried on collision.
    var address: std.Io.net.IpAddress = undefined;
    var listener: std.Io.net.Server = found: {
        var attempt: usize = 0;
        while (attempt < 16) : (attempt += 1) {
            address = .{ .ip4 = .loopback(Server.randomPort(io)) };
            break :found address.listen(io, .{ .reuse_address = true }) catch continue;
        }
        return error.SkipZigTest;
    };
    defer listener.socket.close(io);

    const Client = struct {
        const Self = @This();

        fn run(client_io: std.Io, target: std.Io.net.IpAddress, bytes: []const u8, into: *[512]u8, length: *usize) void {
            var stream = target.connect(client_io, .{ .mode = .stream }) catch return;
            defer stream.close(client_io);

            var write_buffer: [256]u8 = undefined;
            var writer = stream.writer(client_io, &write_buffer);
            writer.interface.writeAll(bytes) catch return;
            writer.interface.flush() catch return;

            var read_buffer: [512]u8 = undefined;
            var reader = stream.reader(client_io, &read_buffer);
            length.* = reader.interface.readSliceShort(into) catch 0;
        }
    };

    var length: usize = 0;
    var thread = try std.Thread.spawn(.{}, Client.run, .{ io, address, request, seen, &length });

    server.acceptOne(&listener);
    thread.join();

    for (seen[0..length]) |*byte| byte.* = std.ascii.toLower(byte.*);
    return seen[0..length];
}

test "a response closes the connection, which a serial server requires" {
    // The regression this guards is total, not cosmetic: with keep-alive on, a
    // browser's first connection stays open, the parallel ones it opens for the
    // page's two startup fetches are never accepted, and the playground hangs
    // half-loaded. A sequential client like curl never sees it.
    var seen: [512]u8 = undefined;
    const answer = try exchange(std.testing.io, "GET /api/template HTTP/1.1\r\nHost: x\r\n\r\n", &seen);

    try std.testing.expect(answer.len > 0);
    try std.testing.expect(std.mem.find(u8, answer, "connection: close") != null);
}

test "an oversized body is refused with a 413, not a dropped connection" {
    var request_buffer: [128]u8 = undefined;
    const request = try std.mem.print(
        &request_buffer,
        "POST /api/render HTTP/1.1\r\nHost: x\r\nContent-Length: {d}\r\n\r\n",
        .{Server.body_max + 1},
    );

    var seen: [512]u8 = undefined;
    const answer = try exchange(std.testing.io, request, &seen);

    try std.testing.expect(std.mem.startsWith(u8, answer, "http/1.1 413"));
    try std.testing.expect(std.mem.find(u8, answer, "too large") != null);
}
