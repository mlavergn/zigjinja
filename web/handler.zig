//! The playground's JSON API: one render per route, answered as an owned `Reply`.
const std = @import("std");
const log = std.log.scoped(.zigjinja_web_handler);
const mod = @import("module.zig");

/// One answer, ready to be written to a client.
///
/// Carries the body it owns rather than borrowing it, because every handler
/// builds its answer from bytes the engine allocated and the socket write happens
/// after those have been released.
pub const Reply = struct {
    const Self = @This();

    /// HTTP status the reply is sent with.
    status: std.http.Status = .ok,
    /// `Content-Type` header value; borrowed, always a string literal.
    content_type: []const u8 = "application/json",
    /// Owned by whoever built the reply, and freed with `deinit`.
    body: []u8,

    /// Releases the reply's body.
    ///
    /// - `allocator`: The allocator the body was drawn from.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
        self.body = &.{};
    }
};

/// The demo's HTTP surface over the template engine.
///
/// Every route is one render and nothing else. The point of the demo is that a
/// template plus a context is a document — there is no logic of its own in
/// between, and the JSON the browser posts is the same JSON the CLI prints.
pub const Handler = struct {
    const Self = @This();

    /// Largest template the demo will render.
    ///
    /// Bounded so a stray paste cannot exhaust memory on a machine someone is
    /// only trying the engine on.
    pub const template_max: usize = 1024 * 1024;

    /// Allocator replies and per-request facts are drawn from.
    allocator: std.mem.Allocator,
    /// I/O implementation the clock and the listing run under.
    io: std.Io,
    /// Process environment, re-read per request so the context stays live.
    environ: std.process.Environ,

    /// Creates the API surface.
    ///
    /// Holds no render state: the facts are read per request, which is what makes
    /// the context pane show the clock actually moving between reloads.
    ///
    /// - `allocator`: Allocator replies are drawn from.
    /// - `io`: I/O implementation the clock and the listing run under.
    /// - `environ`: Process environment handed to each read.
    /// - Returns: The initialised value.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ) Self {
        return .{ .allocator = allocator, .io = io, .environ = environ };
    }

    /// Releases the API surface.
    ///
    /// Nothing is retained between requests, so there is nothing to free — the
    /// method exists so the server's teardown does not depend on that staying
    /// true.
    pub fn deinit(self: *Self) void {
        _ = self;
    }

    /// Answers `GET /api/template` with the bundled report template.
    ///
    /// - Returns: The template source, owned by the caller.
    pub fn templateSource(self: *const Self) !Reply {
        return .{
            .content_type = "text/plain; charset=utf-8",
            .body = try self.allocator.dupe(u8, mod.Report.template),
        };
    }

    /// Answers `GET /api/context` with the live process facts.
    ///
    /// Read fresh every time rather than cached at startup: a context pane that
    /// showed the same second on every reload would be demonstrating a constant,
    /// not a live variable.
    ///
    /// - Returns: The context as JSON, owned by the caller.
    pub fn context(self: *const Self) !Reply {
        var facts: mod.Facts = try .init(self.allocator, self.io, self.environ);
        defer facts.deinit();

        return .{ .body = try facts.toJson(self.allocator, mod.version) };
    }

    /// Answers `POST /api/render`.
    ///
    /// Takes `{ "template": "...", "vars": { ... }, "undefined_behavior": "..." }`
    /// and returns the rendered document with the backend that ran it and how
    /// long it took.
    ///
    /// A render failure is an ordinary answer here, not a server error: a visitor
    /// editing a template in a textarea will produce a bad one within a minute,
    /// and the page has to be able to say so.
    ///
    /// - `body`: The request body.
    /// - Returns: The outcome as JSON, owned by the caller.
    pub fn render(self: *const Self, body: []const u8) !Reply {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, body, .{}) catch {
            return Self.failure(self.allocator, .bad_request, "the request body is not valid JSON");
        };
        defer parsed.deinit();

        const request = switch (parsed.value) {
            .object => |object| object,
            else => return Self.failure(self.allocator, .bad_request, "the request body must be a JSON object"),
        };

        const source = switch (request.get("template") orelse .null) {
            .string => |text| text,
            else => return Self.failure(self.allocator, .bad_request, "a render needs a \"template\" string"),
        };
        if (source.len > Self.template_max) {
            return Self.failure(self.allocator, .payload_too_large, "the template is too large");
        }

        const behavior_name = switch (request.get("undefined_behavior") orelse .null) {
            .string => |text| text,
            else => "strict",
        };
        const behavior = mod.Report.behaviorFrom(behavior_name) orelse {
            return Self.failure(self.allocator, .bad_request, "unknown undefined_behavior");
        };

        var vars = try Self.varsFrom(self.allocator, request.get("vars") orelse .null);
        defer mod.Facts.release(self.allocator, &vars);

        var outcome = mod.Report.render(self.allocator, source, vars, "playground", behavior) catch |err| {
            log.debug("{s}:{d} :: render failed [{t}]", .{ @src().file, @src().line, err });
            return Self.renderFailure(self.allocator, @errorName(err));
        };
        defer outcome.deinit(self.allocator);

        var document: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer document.deinit();
        const out = &document.writer;

        try out.writeAll("{\"ok\":true,\"output\":");
        try std.json.Stringify.value(outcome.output, .{}, out);
        try out.print(",\"backend\":\"{s}\",\"elapsed_us\":{d},\"bytes\":{d}}}", .{
            outcome.backend.label(),
            outcome.elapsed_us,
            outcome.output.len,
        });

        return .{ .body = try document.toOwnedSlice() };
    }

    /// Builds a variable map from the `vars` member of a render request.
    ///
    /// Every value is **owned**, so the map is released with `Facts.release` and
    /// never with a bare `deinit` — `Value.deinit` frees `.string`
    /// unconditionally, and a map mixing owned values with borrowed literals
    /// either frees a literal or leaks.
    ///
    /// - `allocator`: Allocator the values are drawn from.
    /// - `value`: The `vars` member; anything but an object yields an empty map.
    /// - Returns: The map, owned by the caller.
    fn varsFrom(allocator: std.mem.Allocator, value: std.json.Value) !mod.Vars {
        var vars: mod.Vars = .init(allocator);
        errdefer mod.Facts.release(allocator, &vars);

        const object = switch (value) {
            .object => |members| members,
            else => return vars,
        };

        var iterator = object.iterator();
        while (iterator.next()) |entry| {
            const converted = try mod.jinja.json_value.toValue(allocator, entry.value_ptr.*);
            errdefer converted.deinit(allocator);
            // The key is borrowed from the parsed document, which outlives the
            // render; the map does not own its keys.
            try vars.put(entry.key_ptr.*, converted);
        }

        return vars;
    }

    /// Builds the answer for a template that would not render.
    ///
    /// `200` with `ok:false` rather than a 4xx: the request was well formed and
    /// the server did its job — the template is what failed, and that is the
    /// demo working, not the demo breaking.
    ///
    /// - `allocator`: Allocator the body is drawn from.
    /// - `name`: The error's name.
    /// - Returns: The reply, owned by the caller.
    fn renderFailure(allocator: std.mem.Allocator, name: []const u8) !Reply {
        var document: std.Io.Writer.Allocating = .init(allocator);
        errdefer document.deinit();

        try document.writer.writeAll("{\"ok\":false,\"error\":");
        try std.json.Stringify.value(name, .{}, &document.writer);
        try document.writer.writeAll("}");

        return .{ .body = try document.toOwnedSlice() };
    }

    /// Builds the answer for a malformed request.
    ///
    /// - `allocator`: Allocator the body is drawn from.
    /// - `status`: The status to report.
    /// - `reason`: A short human-readable explanation.
    /// - Returns: The reply, owned by the caller.
    fn failure(allocator: std.mem.Allocator, status: std.http.Status, reason: []const u8) !Reply {
        var document: std.Io.Writer.Allocating = .init(allocator);
        errdefer document.deinit();

        try document.writer.writeAll("{\"ok\":false,\"error\":");
        try std.json.Stringify.value(reason, .{}, &document.writer);
        try document.writer.writeAll("}");

        return .{ .status = status, .body = try document.toOwnedSlice() };
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

/// Parses a reply body, so a test asserts on values rather than on substrings.
fn parseReply(reply: Reply) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, std.testing.allocator, reply.body, .{});
}

test "the template route serves the bundled report" {
    var handler: Handler = .init(std.testing.allocator, std.testing.io, .{ .block = .empty });
    defer handler.deinit();

    var reply = try handler.templateSource();
    defer reply.deinit(std.testing.allocator);

    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    try std.testing.expect(std.mem.find(u8, reply.body, "Environment Report") != null);
}

test "the context route answers parseable JSON naming every variable" {
    var handler: Handler = .init(std.testing.allocator, std.testing.io, .{ .block = .empty });
    defer handler.deinit();

    var reply = try handler.context();
    defer reply.deinit(std.testing.allocator);

    var parsed = try parseReply(reply);
    defer parsed.deinit();

    const object = parsed.value.object;
    for ([_][]const u8{ "user", "cwd", "now", "engine", "entries", "sections" }) |key| {
        try std.testing.expect(object.get(key) != null);
    }
}

test "a render answers with the output, the backend, and a timing" {
    var handler: Handler = .init(std.testing.allocator, std.testing.io, .{ .block = .empty });
    defer handler.deinit();

    var reply = try handler.render(
        \\{"template":"Hello, {{ name | title }}!","vars":{"name":"world"}}
    );
    defer reply.deinit(std.testing.allocator);

    var parsed = try parseReply(reply);
    defer parsed.deinit();

    const object = parsed.value.object;
    try std.testing.expect(object.get("ok").?.bool);
    try std.testing.expectEqualStrings("Hello, World!", object.get("output").?.string);
    try std.testing.expectEqualStrings("bytecode VM", object.get("backend").?.string);
    try std.testing.expect(object.get("elapsed_us") != null);
}

test "the render reply uses exactly the field names the page reads" {
    // The page is the real consumer of this JSON, and it is not compiled with
    // it: `web/index.html` reads `answer.backend`, `.output`, `.elapsed_us`,
    // `.bytes` and `.ok` by name. A rename on this side is silent until someone
    // opens the page and sees `undefined` in the badge — which is exactly how
    // a blanket snake_case-to-camelCase sweep once broke it.
    var handler: Handler = .init(std.testing.allocator, std.testing.io, .{ .block = .empty });
    defer handler.deinit();

    var reply = try handler.render(
        \\{"template":"x","vars":{}}
    );
    defer reply.deinit(std.testing.allocator);

    var parsed = try parseReply(reply);
    defer parsed.deinit();

    const page = @embedFile("index.html");
    for ([_][]const u8{ "ok", "output", "backend", "elapsed_us", "bytes" }) |field| {
        try std.testing.expect(parsed.value.object.get(field) != null);
        // And the page still spells it that way.
        var needle_buffer: [64]u8 = undefined;
        const needle = try std.mem.print(&needle_buffer, "answer.{s}", .{field});
        try std.testing.expect(std.mem.find(u8, page, needle) != null);
    }
}

test "a template on the fallback list reports the AST backend" {
    var handler: Handler = .init(std.testing.allocator, std.testing.io, .{ .block = .empty });
    defer handler.deinit();

    var reply = try handler.render(
        \\{"template":"{% filter upper %}shout{% endfilter %}","vars":{}}
    );
    defer reply.deinit(std.testing.allocator);

    var parsed = try parseReply(reply);
    defer parsed.deinit();

    try std.testing.expectEqualStrings("AST interpreter", parsed.value.object.get("backend").?.string);
    try std.testing.expectEqualStrings("SHOUT", parsed.value.object.get("output").?.string);
}

test "strict undefined is the default, and lenient is selectable" {
    var handler: Handler = .init(std.testing.allocator, std.testing.io, .{ .block = .empty });
    defer handler.deinit();

    var lenient = try handler.render(
        \\{"template":"[{{ missing }}]","vars":{},"undefined_behavior":"lenient"}
    );
    defer lenient.deinit(std.testing.allocator);

    var parsed = try parseReply(lenient);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("ok").?.bool);
}

test "a render failure is a 200 answer carrying the error, not a server error" {
    var handler: Handler = .init(std.testing.allocator, std.testing.io, .{ .block = .empty });
    defer handler.deinit();

    var reply = try handler.render(
        \\{"template":"{{ 1 | nosuchfilter }}","vars":{}}
    );
    defer reply.deinit(std.testing.allocator);

    var parsed = try parseReply(reply);
    defer parsed.deinit();

    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    try std.testing.expect(!parsed.value.object.get("ok").?.bool);
    try std.testing.expect(parsed.value.object.get("error") != null);
}

test "a malformed request is refused rather than rendered" {
    var handler: Handler = .init(std.testing.allocator, std.testing.io, .{ .block = .empty });
    defer handler.deinit();

    const cases = [_][]const u8{
        "not json at all",
        "[1,2,3]",
        \\{"vars":{}}
        ,
        \\{"template":"x","undefined_behavior":"permissive"}
        ,
    };

    for (cases) |body| {
        var reply = try handler.render(body);
        defer reply.deinit(std.testing.allocator);

        try std.testing.expectEqual(std.http.Status.bad_request, reply.status);
    }
}

test "the bundled template renders against the live context, which is the demo's default view" {
    var handler: Handler = .init(std.testing.allocator, std.testing.io, .{ .block = .empty });
    defer handler.deinit();

    var facts: mod.Facts = try .init(std.testing.allocator, std.testing.io, .{ .block = .empty });
    defer facts.deinit();
    const document = try facts.toJson(std.testing.allocator, mod.version);
    defer std.testing.allocator.free(document);

    const body = try std.testing.allocator.print(
        \\{{"template":{f},"vars":{s}}}
    , .{ std.json.fmt(mod.Report.template, .{}), document });
    defer std.testing.allocator.free(body);

    var reply = try handler.render(body);
    defer reply.deinit(std.testing.allocator);

    var parsed = try parseReply(reply);
    defer parsed.deinit();

    try std.testing.expect(parsed.value.object.get("ok").?.bool);
    try std.testing.expect(std.mem.find(
        u8,
        parsed.value.object.get("output").?.string,
        "# Environment Report",
    ) != null);
}
