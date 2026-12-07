//! Live process facts — user, working directory, UTC clock, directory listing — and
//! their conversion to the owned variable map and JSON context both demos render from.
const std = @import("std");
const log = std.log.scoped(.zigjinja_demo_facts);
const mod = @import("module.zig");

/// One visible entry in the working directory.
///
/// Carries only what the report template reads. `is_file` is stored rather than
/// derived in the template because `selectattr` tests an attribute for truth and
/// has no comparison form — the engine's filter takes one attribute name and
/// nothing else.
const Entry = struct {
    const Self = @This();

    name: []const u8,
    kind: []const u8,
    size: u64,
    is_file: bool,

    /// Orders two entries by name, case-sensitively.
    ///
    /// The template sorts as well, through the `sort` filter, but the listing
    /// is bounded by this same order, so the context it hands over is already
    /// in it.
    ///
    /// - `_`: Unused sort context.
    /// - `left`: First entry.
    /// - `right`: Second entry.
    /// - Returns: Whether `left` sorts before `right`.
    fn lessThan(_: void, left: Self, right: Self) bool {
        return std.mem.order(u8, left.name, right.name) == .lt;
    }
};

/// A wall-clock reading broken into the fields the report prints.
///
/// **UTC, deliberately.** Local time needs a timezone database, which neither
/// Zig 0.16's standard library nor this engine carries, and a report that
/// silently claims local time while printing UTC is worse than one that says
/// which it is. Every rendered timestamp is spelled with a `Z` or "(UTC)".
const Clock = struct {
    const Self = @This();

    /// Calendar year.
    year: u16,
    /// Month of the year, 1–12.
    month: u4,
    /// Day of the month, 1–31.
    day: u5,
    /// Hour of the day, 0–23.
    hour: u5,
    /// Minute of the hour, 0–59.
    minute: u6,
    /// Second of the minute, 0–59.
    second: u6,
    /// Days since the epoch, kept for the weekday calculation.
    epoch_day: u47,

    /// Scratch one formatted accessor needs. Every caller declares its own.
    pub const Buffer = [32]u8;

    const month_names: []const []const u8 = &.{
        "January",   "February", "March",    "April",
        "May",       "June",     "July",     "August",
        "September", "October",  "November", "December",
    };

    /// 1970-01-01 was a Thursday, which is where this rotation starts.
    const weekday_names: []const []const u8 = &.{
        "Thursday", "Friday", "Saturday", "Sunday", "Monday", "Tuesday", "Wednesday",
    };

    /// Splits a Unix timestamp into calendar fields.
    ///
    /// - `epoch_seconds`: Seconds since the Unix epoch.
    /// - Returns: The broken-down reading; a negative input clamps to the epoch.
    pub fn fromEpoch(epoch_seconds: i64) !Self {
        const seconds: u64 = @intCast(@max(0, epoch_seconds));
        const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
        const day_seconds = epoch.getDaySeconds();
        const epoch_day = epoch.getEpochDay();
        const year_day = epoch_day.calculateYearDay();
        const month_day = year_day.calculateMonthDay();

        return .{
            .year = year_day.year,
            .month = month_day.month.numeric(),
            .day = month_day.day_index + 1,
            .hour = day_seconds.getHoursIntoDay(),
            .minute = day_seconds.getMinutesIntoHour(),
            .second = day_seconds.getSecondsIntoMinute(),
            .epoch_day = epoch_day.day,
        };
    }

    /// Reports the reading as `YYYY-MM-DDTHH:MM:SSZ`.
    ///
    /// Every formatted accessor writes into a buffer the **caller** owns
    /// rather than a field of the clock. Sharing one scratch field would
    /// make `print("{s} {s}", .{ clock.iso(), clock.date() })` silently
    /// wrong — arguments are all evaluated before any is formatted, so the
    /// second call would overwrite the first's result.
    ///
    /// - `buffer`: Scratch to format into.
    /// - Returns: The reading, borrowed from `buffer`.
    pub fn iso(self: *const Self, buffer: *Buffer) []const u8 {
        return std.mem.print(buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
            self.year, self.month, self.day, self.hour, self.minute, self.second,
        }) catch "";
    }

    /// Reports the date as `YYYY-MM-DD`.
    ///
    /// - `buffer`: Scratch to format into.
    /// - Returns: The date, borrowed from `buffer`.
    pub fn date(self: *const Self, buffer: *Buffer) []const u8 {
        return std.mem.print(buffer, "{d:0>4}-{d:0>2}-{d:0>2}", .{
            self.year, self.month, self.day,
        }) catch "";
    }

    /// Reports the time of day as `HH:MM:SS`.
    ///
    /// - `buffer`: Scratch to format into.
    /// - Returns: The time, borrowed from `buffer`.
    pub fn time(self: *const Self, buffer: *Buffer) []const u8 {
        return std.mem.print(buffer, "{d:0>2}:{d:0>2}:{d:0>2}", .{
            self.hour, self.minute, self.second,
        }) catch "";
    }

    /// Reports the month's English name.
    ///
    /// - Returns: The name, a static string.
    pub fn monthName(self: *const Self) []const u8 {
        return Self.month_names[self.month - 1];
    }

    /// Reports the weekday's English name.
    ///
    /// - Returns: The name, a static string.
    pub fn weekdayName(self: *const Self) []const u8 {
        return Self.weekday_names[self.epoch_day % 7];
    }
};

/// One entry of the static `sections` list.
const Section = struct {
    const Self = @This();

    name: []const u8,
    summary: []const u8,
    enabled: bool,
};

/// The process facts both demos render from.
///
/// The whole point of the demo is that the variables are live: the user, the
/// directory, and the clock are read at render time rather than baked into a
/// fixture. Everything here is turned into `jinja.Value` by `toVars`, and every
/// value it produces is **owned** — `release` is what frees them, and the map
/// must never be mixed with borrowed string literals.
pub const Facts = struct {
    const Self = @This();

    /// Most entries a listing reports. A directory can hold a great many files,
    /// and a demo report is not the place to find that out.
    pub const entry_max: usize = 64;

    /// Environment variables the username is read from, in order.
    pub const user_variables: []const []const u8 = &.{ "USER", "LOGNAME", "USERNAME" };

    /// Reported when the environment names no user at all.
    pub const unknown_user: []const u8 = "unknown";

    /// Static content the template branches over.
    ///
    /// Static on purpose: the report needs something with a boolean to filter on
    /// so `selectattr` and an `{% if %}` have real work to do, and inventing a
    /// live source for it would only obscure what the template is demonstrating.
    const sections: []const Section = &.{
        .{ .name = "where and when", .summary = "user, directory, and the UTC clock", .enabled = true },
        .{ .name = "working directory", .summary = "a bounded listing of what is here", .enabled = true },
        .{ .name = "colophon", .summary = "the context, as JSON", .enabled = false },
    };

    /// Allocator every field is drawn from and released to.
    allocator: std.mem.Allocator,
    /// Login name of whoever is running the demo.
    user: []const u8,
    /// Absolute path of the working directory the demo was launched from.
    cwd: []const u8,
    /// Seconds since the Unix epoch, read once so every field of the rendered
    /// report agrees on what "now" was.
    epoch_seconds: i64,
    /// Visible entries of `cwd`, sorted by name, bounded by `entry_max`.
    entries: []Entry,

    /// Reads the process facts.
    ///
    /// The listing is best effort: a directory that cannot be opened or read
    /// yields no entries rather than failing the render, because a report about
    /// the environment is still worth having when one part of it is unreadable.
    ///
    /// - `allocator`: Allocator every field is drawn from.
    /// - `io`: I/O implementation the clock, the path, and the listing run under.
    /// - `environ`: Process environment the username is read from.
    /// - Returns: The facts, owned by the caller; fails only on allocation.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ) !Self {
        const user = try Self.readUser(allocator, environ);
        errdefer allocator.free(user);

        // `currentPathAlloc` returns a sentinel-terminated slice; copied to a
        // plain one so the free matches the allocation.
        const current = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(current);
        const cwd = try allocator.dupe(u8, current);
        errdefer allocator.free(cwd);

        const entries = Self.readEntries(allocator, io) catch |err| switch (err) {
            // Running out of memory is a failure like any other allocation here;
            // only the directory itself is best effort.
            error.OutOfMemory => return error.OutOfMemory,
            else => blk: {
                log.debug("{s}:{d} :: listing unavailable [{t}]", .{ @src().file, @src().line, err });
                break :blk try allocator.alloc(Entry, 0);
            },
        };

        return .{
            .allocator = allocator,
            .user = user,
            .cwd = cwd,
            // Read through the library's own clock, which is what a template
            // calling into the engine would see.
            .epoch_seconds = mod.jinja.time.timestamp(),
            .entries = entries,
        };
    }

    /// Releases the facts.
    pub fn deinit(self: *Self) void {
        for (self.entries) |entry| self.allocator.free(entry.name);
        self.allocator.free(self.entries);
        self.allocator.free(self.cwd);
        self.allocator.free(self.user);
    }

    /// Builds the variable map the report template renders from.
    ///
    /// **Every value in the returned map is owned**, including the strings, so
    /// the caller releases it with `release` and never with a bare `deinit`.
    /// `Value.deinit` frees `.string` unconditionally, so a map mixing owned
    /// values with borrowed literals either frees a literal or leaks — the two
    /// disciplines cannot share a map.
    ///
    /// - `version`: Engine version to report, borrowed for the call only.
    /// - Returns: The variable map, owned by the caller.
    pub fn toVars(self: *const Self, version: []const u8) !mod.Vars {
        var vars: mod.Vars = .init(self.allocator);
        errdefer Self.release(self.allocator, &vars);

        try self.putString(&vars, "user", self.user);
        try self.putString(&vars, "cwd", self.cwd);

        const now = try self.clockDict();
        errdefer now.deinit(self.allocator);
        try vars.put("now", .{ .dict = now });

        const engine = try self.engineDict(version);
        errdefer engine.deinit(self.allocator);
        try vars.put("engine", .{ .dict = engine });

        const entries = try self.entryList();
        errdefer entries.deinit(self.allocator);
        try vars.put("entries", .{ .list = entries });

        const section_values = try self.sectionList();
        errdefer section_values.deinit(self.allocator);
        try vars.put("sections", .{ .list = section_values });

        return vars;
    }

    /// Releases a map built by `toVars`.
    ///
    /// Every value is freed before the map itself, which is the discipline for an
    /// owned map — the same one `src/chat_template_cli.zig` follows.
    ///
    /// - `allocator`: The allocator the values were drawn from.
    /// - `vars`: The map to release.
    pub fn release(allocator: std.mem.Allocator, vars: *mod.Vars) void {
        var iterator = vars.iterator();
        while (iterator.next()) |entry| entry.value_ptr.deinit(allocator);
        vars.deinit();
    }

    /// Renders the facts as the JSON the web demo's context pane is seeded with.
    ///
    /// Produced from the same values `toVars` builds, so the JSON a visitor edits
    /// in the browser is the shape the template actually receives.
    ///
    /// - `version`: Engine version to report.
    /// - Returns: The JSON document, owned by the caller.
    pub fn toJson(self: *const Self, version: []const u8) ![]u8 {
        var body: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer body.deinit();
        const out = &body.writer;

        const clock = try Clock.fromEpoch(self.epoch_seconds);
        // One buffer each: all three are arguments to a single `print`, which
        // evaluates every argument before formatting any of them.
        var iso_buffer: Clock.Buffer = undefined;
        var date_buffer: Clock.Buffer = undefined;
        var time_buffer: Clock.Buffer = undefined;

        try out.writeAll("{\n  \"user\": ");
        try std.json.Stringify.value(self.user, .{}, out);
        try out.writeAll(",\n  \"cwd\": ");
        try std.json.Stringify.value(self.cwd, .{}, out);
        try out.print(
            \\,
            \\  "now": {{
            \\    "iso": "{s}", "date": "{s}", "time": "{s}",
            \\    "year": {d}, "month": {d}, "month_name": "{s}", "day": {d}, "weekday": "{s}"
            \\  }},
            \\  "engine": {{ "name": "{s}", "version": "{s}" }},
            \\  "entries": [
        , .{
            clock.iso(&iso_buffer), clock.date(&date_buffer), clock.time(&time_buffer),
            clock.year,             clock.month,              clock.monthName(),
            clock.day,              clock.weekdayName(),      mod.engine_name,
            version,
        });

        for (self.entries, 0..) |entry, index| {
            try out.writeAll(if (index == 0) "\n    " else ",\n    ");
            try out.writeAll("{ \"name\": ");
            try std.json.Stringify.value(entry.name, .{}, out);
            try out.print(", \"kind\": \"{s}\", \"size\": {d}, \"is_file\": {} }}", .{
                entry.kind, entry.size, entry.is_file,
            });
        }

        try out.writeAll(if (self.entries.len == 0) "],\n  \"sections\": [\n" else "\n  ],\n  \"sections\": [\n");
        for (Self.sections, 0..) |section, index| {
            try out.print("    {{ \"name\": \"{s}\", \"summary\": \"{s}\", \"enabled\": {} }}{s}\n", .{
                section.name,
                section.summary,
                section.enabled,
                if (index + 1 == Self.sections.len) "" else ",",
            });
        }
        try out.writeAll("  ]\n}\n");

        return body.toOwnedSlice();
    }

    /// Reads the login name from the environment.
    ///
    /// Three names are consulted because there is no portable one: POSIX shells
    /// set `USER`, `login(1)` and cron set `LOGNAME`, and Windows sets `USERNAME`.
    /// An environment naming none yields `unknown_user` rather than failing — a
    /// report with no name on it is still a report.
    ///
    /// - `allocator`: Allocator the name is read into.
    /// - `environ`: Process environment to read.
    /// - Returns: The name, owned by the caller.
    fn readUser(allocator: std.mem.Allocator, environ: std.process.Environ) ![]const u8 {
        for (Self.user_variables) |key| {
            const value = environ.getAlloc(allocator, key) catch continue;
            if (value.len > 0) return value;
            allocator.free(value);
        }
        return allocator.dupe(u8, Self.unknown_user);
    }

    /// Lists the working directory.
    ///
    /// - `allocator`: Allocator the entries are drawn from.
    /// - `io`: I/O implementation the directory is read under.
    /// - Returns: The entries, as `listEntries` reports them, owned by the caller.
    fn readEntries(allocator: std.mem.Allocator, io: std.Io) ![]Entry {
        var directory = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
        defer directory.close(io);
        return Self.listEntries(allocator, io, directory);
    }

    /// Lists a directory's visible entries: the first `entry_max` by name.
    ///
    /// Read-only, and hidden entries are skipped: a demo that printed someone's
    /// dotfiles would be reporting more than it was asked to. The bound is
    /// applied by name rather than by arrival, because the iterator's order is
    /// the filesystem's, and stopping at the 64th entry it happened to return
    /// would report a different 64 per filesystem. An entry whose size cannot be
    /// read is reported at zero rather than dropped, since its name is the
    /// interesting part.
    ///
    /// - `allocator`: Allocator the entries are drawn from.
    /// - `io`: I/O implementation the directory is read under.
    /// - `directory`: The directory to list, opened for iteration.
    /// - Returns: The entries, sorted by name and owned by the caller.
    fn listEntries(allocator: std.mem.Allocator, io: std.Io, directory: std.Io.Dir) ![]Entry {
        var collected: std.ArrayList(Entry) = .empty;
        errdefer {
            for (collected.items) |entry| allocator.free(entry.name);
            collected.deinit(allocator);
        }

        var iterator = directory.iterate();
        while (try iterator.next(io)) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.') continue;

            // Once full, a newcomer takes the place of the last name kept, and
            // only when it sorts before it; the rest are never stat'd or copied.
            var replaced: ?usize = null;
            if (collected.items.len >= Self.entry_max) {
                var last: usize = 0;
                for (collected.items, 0..) |kept, index| {
                    if (std.mem.order(u8, kept.name, collected.items[last].name) == .gt) last = index;
                }
                if (std.mem.order(u8, entry.name, collected.items[last].name) != .lt) continue;
                replaced = last;
            }

            const is_file = entry.kind == .file;
            // Best effort: a broken symlink or a directory denied to this user
            // still deserves its name in the listing.
            const size: u64 = if (is_file) size: {
                const stat = directory.statFile(io, entry.name, .{}) catch break :size 0;
                break :size stat.size;
            } else 0;

            const name = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(name);
            const listed: Entry = .{
                .name = name,
                .kind = if (is_file) "file" else if (entry.kind == .directory) "directory" else "other",
                .size = size,
                .is_file = is_file,
            };

            if (replaced) |index| {
                allocator.free(collected.items[index].name);
                collected.items[index] = listed;
            } else {
                try collected.append(allocator, listed);
            }
        }

        const entries = try collected.toOwnedSlice(allocator);
        std.mem.sort(Entry, entries, {}, Entry.lessThan);
        return entries;
    }

    /// Builds the `now` dictionary.
    ///
    /// - Returns: The dictionary, owned by the caller.
    fn clockDict(self: *const Self) !*mod.jinja.value.Dict {
        const clock = try Clock.fromEpoch(self.epoch_seconds);
        var buffer: Clock.Buffer = undefined;

        const dict = try self.newDict();
        errdefer dict.deinit(self.allocator);

        // One buffer, reused: `setString` copies before the next call formats
        // over it.
        try self.setString(dict, "iso", clock.iso(&buffer));
        try self.setString(dict, "date", clock.date(&buffer));
        try self.setString(dict, "time", clock.time(&buffer));
        try self.setString(dict, "month_name", clock.monthName());
        try self.setString(dict, "weekday", clock.weekdayName());
        try dict.set("year", .{ .integer = clock.year });
        try dict.set("month", .{ .integer = clock.month });
        try dict.set("day", .{ .integer = clock.day });

        return dict;
    }

    /// Builds the `engine` dictionary.
    ///
    /// - `version`: Engine version to report.
    /// - Returns: The dictionary, owned by the caller.
    fn engineDict(self: *const Self, version: []const u8) !*mod.jinja.value.Dict {
        const dict = try self.newDict();
        errdefer dict.deinit(self.allocator);

        try self.setString(dict, "name", mod.engine_name);
        try self.setString(dict, "version", version);

        return dict;
    }

    /// Builds the `entries` list.
    ///
    /// - Returns: The list, owned by the caller.
    fn entryList(self: *const Self) !*mod.jinja.value.List {
        const list = try self.newList();
        errdefer list.deinit(self.allocator);

        for (self.entries) |entry| {
            const dict = try self.newDict();
            errdefer dict.deinit(self.allocator);

            try self.setString(dict, "name", entry.name);
            try self.setString(dict, "kind", entry.kind);
            try dict.set("size", .{ .integer = @intCast(entry.size) });
            try dict.set("is_file", .{ .boolean = entry.is_file });

            try list.append(.{ .dict = dict });
        }

        return list;
    }

    /// Builds the static `sections` list.
    ///
    /// - Returns: The list, owned by the caller.
    fn sectionList(self: *const Self) !*mod.jinja.value.List {
        const list = try self.newList();
        errdefer list.deinit(self.allocator);

        for (Self.sections) |section| {
            const dict = try self.newDict();
            errdefer dict.deinit(self.allocator);

            try self.setString(dict, "name", section.name);
            try self.setString(dict, "summary", section.summary);
            try dict.set("enabled", .{ .boolean = section.enabled });

            try list.append(.{ .dict = dict });
        }

        return list;
    }

    /// Allocates an empty dictionary on the heap.
    ///
    /// `Value.dict` holds a pointer, so every dictionary the demo builds is
    /// heap-allocated and released through `Value.deinit`.
    ///
    /// - Returns: The dictionary, owned by the caller.
    fn newDict(self: *const Self) !*mod.jinja.value.Dict {
        const dict = try self.allocator.create(mod.jinja.value.Dict);
        dict.* = .init(self.allocator);
        return dict;
    }

    /// Allocates an empty list on the heap.
    ///
    /// - Returns: The list, owned by the caller.
    fn newList(self: *const Self) !*mod.jinja.value.List {
        const list = try self.allocator.create(mod.jinja.value.List);
        list.* = .init(self.allocator);
        return list;
    }

    /// Stores an owned copy of `text` under `key`.
    ///
    /// Duped rather than borrowed because `Dict` takes ownership of the value and
    /// `Value.deinit` frees `.string` unconditionally.
    ///
    /// - `dict`: Dictionary to store into.
    /// - `key`: Key to store under.
    /// - `text`: Text to copy.
    fn setString(self: *const Self, dict: *mod.jinja.value.Dict, key: []const u8, text: []const u8) !void {
        const owned = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned);
        try dict.set(key, .{ .string = owned });
    }

    /// Stores an owned copy of `text` in the variable map.
    ///
    /// - `vars`: Map to store into.
    /// - `key`: Variable name, borrowed — the map does not own its keys.
    /// - `text`: Text to copy.
    fn putString(self: *const Self, vars: *mod.Vars, key: []const u8, text: []const u8) !void {
        const owned = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned);
        try vars.put(key, .{ .string = owned });
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "the username falls through to the next variable and then to unknown" {
    const name = try Facts.readUser(std.testing.allocator, .{ .block = .empty });
    defer std.testing.allocator.free(name);

    try std.testing.expectEqualStrings(Facts.unknown_user, name);
}

test "a known timestamp breaks into known calendar fields" {
    // 2026-09-13T18:04:11Z, a Sunday.
    const clock = try Clock.fromEpoch(1_789_322_651);
    var buffer: Clock.Buffer = undefined;

    try std.testing.expectEqual(@as(u16, 2026), clock.year);
    try std.testing.expectEqual(@as(u4, 9), clock.month);
    try std.testing.expectEqual(@as(u5, 13), clock.day);
    try std.testing.expectEqualStrings("September", clock.monthName());
    try std.testing.expectEqualStrings("Sunday", clock.weekdayName());
    try std.testing.expectEqualStrings("2026-09-13T18:04:11Z", clock.iso(&buffer));
    try std.testing.expectEqualStrings("2026-09-13", clock.date(&buffer));
    try std.testing.expectEqualStrings("18:04:11", clock.time(&buffer));
}

test "the epoch itself is a Thursday" {
    const clock = try Clock.fromEpoch(0);
    var buffer: Clock.Buffer = undefined;

    try std.testing.expectEqualStrings("Thursday", clock.weekdayName());
    try std.testing.expectEqualStrings("1970-01-01T00:00:00Z", clock.iso(&buffer));
}

test "a negative timestamp clamps to the epoch rather than wrapping" {
    const clock = try Clock.fromEpoch(-1);
    var buffer: Clock.Buffer = undefined;

    try std.testing.expectEqualStrings("1970-01-01T00:00:00Z", clock.iso(&buffer));
}

test "the listing is bounded and skips hidden entries" {
    const entries = try Facts.readEntries(std.testing.allocator, std.testing.io);
    defer {
        for (entries) |entry| std.testing.allocator.free(entry.name);
        std.testing.allocator.free(entries);
    }

    try std.testing.expect(entries.len <= Facts.entry_max);
    for (entries) |entry| try std.testing.expect(entry.name[0] != '.');
}

test "a listing over the bound keeps the first entries by name, not by arrival" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // Created last-name-first, so a listing that stopped at the bound in
    // arrival order would keep the wrong end on a filesystem that returns
    // creation order.
    const count = Facts.entry_max + 6;
    var index: usize = count;
    while (index > 0) {
        index -= 1;
        var name_buffer: [16]u8 = undefined;
        const name = try std.mem.print(&name_buffer, "f{d:0>3}", .{index});
        const file = try tmp.dir.createFile(io, name, .{});
        file.close(io);
    }
    const hidden = try tmp.dir.createFile(io, ".hidden", .{});
    hidden.close(io);

    const entries = try Facts.listEntries(std.testing.allocator, io, tmp.dir);
    defer {
        for (entries) |entry| std.testing.allocator.free(entry.name);
        std.testing.allocator.free(entries);
    }

    try std.testing.expectEqual(Facts.entry_max, entries.len);
    for (entries, 0..) |entry, position| {
        var expected_buffer: [16]u8 = undefined;
        const expected = try std.mem.print(&expected_buffer, "f{d:0>3}", .{position});
        try std.testing.expectEqualStrings(expected, entry.name);
        try std.testing.expect(entry.is_file);
    }
}

test "every value the map holds is owned, so releasing it leaks nothing" {
    var facts: Facts = try .init(std.testing.allocator, std.testing.io, .{ .block = .empty });
    defer facts.deinit();

    var vars = try facts.toVars("0.0.0-test");
    defer Facts.release(std.testing.allocator, &vars);

    try std.testing.expect(vars.get("user") != null);
    try std.testing.expect(vars.get("cwd") != null);
    try std.testing.expect(vars.get("now").? == .dict);
    try std.testing.expect(vars.get("engine").? == .dict);
    try std.testing.expect(vars.get("entries").? == .list);
    try std.testing.expect(vars.get("sections").? == .list);
}

test "the JSON context names every variable the template reads" {
    var facts: Facts = try .init(std.testing.allocator, std.testing.io, .{ .block = .empty });
    defer facts.deinit();

    const document = try facts.toJson("0.0.0-test");
    defer std.testing.allocator.free(document);

    for ([_][]const u8{ "user", "cwd", "now", "engine", "entries", "sections", "month_name" }) |key| {
        try std.testing.expect(std.mem.find(u8, document, key) != null);
    }

    // It has to survive a round trip, because the web demo hands it to a browser
    // that will parse it.
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, document, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
}
