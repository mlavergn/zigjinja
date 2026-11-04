//! The local time zone's offset from UTC, for `strftime_now`.
//!
//! Hugging Face's `strftime_now` and llama.cpp's both format local time --
//! `std::localtime`, in llama.cpp's case -- and a template that prints today's
//! date (Llama 3.x does) prints a different day near midnight when the two
//! disagree on the zone. So this resolves the zone the way the C library
//! does:
//!
//! - `TZ`, when the process environment is reachable (a libc build): a path
//!   to a TZif file, a zone name under `/usr/share/zoneinfo`, or a POSIX TZ
//!   rule such as `EST5EDT,M3.2.0,M11.1.0`. A leading `:` is dropped, and an
//!   empty `TZ` is UTC, as glibc has it.
//! - Otherwise `/etc/localtime`, a TZif file.
//! - On Windows, which ships no TZif files, `GetTimeZoneInformation`.
//!
//! `std.tz` parses the TZif file; this module evaluates it, including the
//! POSIX rule in its footer. That footer matters: a "slim" TZif file -- the
//! default since tzcode 2020b -- lists no transitions after the zone's last
//! rule change, so today's offset exists only in the footer.
//!
//! Anything that fails resolves to UTC: a date one zone off is better than a
//! template that will not render.

const std = @import("std");
const builtin = @import("builtin");

const zoneinfo_dir = "/usr/share/zoneinfo/";

/// A day of the year in a POSIX TZ rule.
const RuleDate = union(enum) {
    /// `Jn`: 1-365, February 29 never counted.
    julian1: u16,
    /// `n`: 0-365, February 29 counted.
    julian0: u16,
    /// `Mm.w.d`: day `d` (0 = Sunday) of week `w` (5 = last) of month `m`.
    month: struct { m: u8, w: u8, d: u8 },
};

/// A POSIX TZ rule (POSIX.1-2017, 8.3, with RFC 8536's extensions: hours
/// past 24 and negative in a rule's time).
const Rule = struct {
    /// Seconds *west* of UTC, POSIX's sign.
    std_west: i64,
    dst: ?struct {
        west: i64,
        start: RuleDate,
        start_time: i64,
        end: RuleDate,
        end_time: i64,
    },
};

/// Reads a POSIX TZ rule left to right.
const RuleParser = struct {
    const Self = @This();

    s: []const u8,
    i: usize = 0,

    fn peek(self: *const Self) ?u8 {
        return if (self.i < self.s.len) self.s[self.i] else null;
    }

    fn eat(self: *Self, c: u8) bool {
        if (self.peek() == c) {
            self.i += 1;
            return true;
        }
        return false;
    }

    /// A zone abbreviation: three or more letters, or anything in `<...>`.
    fn name(self: *Self) bool {
        if (self.eat('<')) {
            const close = std.mem.findScalarPos(u8, self.s, self.i, '>') orelse return false;
            self.i = close + 1;
            return true;
        }
        const start = self.i;
        while (self.peek()) |c| {
            if (!std.ascii.isAlphabetic(c)) break;
            self.i += 1;
        }
        return self.i - start >= 3;
    }

    fn number(self: *Self) ?i64 {
        const start = self.i;
        while (self.peek()) |c| {
            if (!std.ascii.isDigit(c)) break;
            self.i += 1;
        }
        if (self.i == start) return null;
        return std.fmt.parseInt(i64, self.s[start..self.i], 10) catch null;
    }

    /// `[+-]hh[:mm[:ss]]` in seconds.
    fn time(self: *Self) ?i64 {
        var sign: i64 = 1;
        if (self.eat('-')) sign = -1 else _ = self.eat('+');
        var total = (self.number() orelse return null) * 3600;
        if (self.eat(':')) {
            total += (self.number() orelse return null) * 60;
            if (self.eat(':')) total += self.number() orelse return null;
        }
        return sign * total;
    }

    fn date(self: *Self) ?RuleDate {
        if (self.eat('J')) return .{ .julian1 = @intCast(self.number() orelse return null) };
        if (self.eat('M')) {
            const m = self.number() orelse return null;
            if (!self.eat('.')) return null;
            const w = self.number() orelse return null;
            if (!self.eat('.')) return null;
            const d = self.number() orelse return null;
            if (m < 1 or m > 12 or w < 1 or w > 5 or d > 6) return null;
            return .{ .month = .{ .m = @intCast(m), .w = @intCast(w), .d = @intCast(d) } };
        }
        return .{ .julian0 = @intCast(self.number() orelse return null) };
    }

    /// The whole rule.
    ///
    /// Return: null when the text is not a rule, or has anything after one.
    fn rule(self: *Self) ?Rule {
        if (!self.name()) return null;
        const std_west = self.time() orelse return null;
        if (self.peek() == null) return .{ .std_west = std_west, .dst = null };

        if (!self.name()) return null;
        var dst_west = std_west - 3600;
        if (self.peek()) |c| if (c != ',') {
            dst_west = self.time() orelse return null;
        };
        // No rule given: the US rule, as glibc and tzcode default to.
        var start: RuleDate = .{ .month = .{ .m = 3, .w = 2, .d = 0 } };
        var end: RuleDate = .{ .month = .{ .m = 11, .w = 1, .d = 0 } };
        var start_time: i64 = 7200;
        var end_time: i64 = 7200;
        if (self.eat(',')) {
            start = self.date() orelse return null;
            if (self.eat('/')) start_time = self.time() orelse return null;
            if (!self.eat(',')) return null;
            end = self.date() orelse return null;
            if (self.eat('/')) end_time = self.time() orelse return null;
        }
        if (self.peek() != null) return null;
        return .{ .std_west = std_west, .dst = .{
            .west = dst_west,
            .start = start,
            .start_time = start_time,
            .end = end,
            .end_time = end_time,
        } };
    }
};

/// Win32's `TIME_ZONE_INFORMATION`; only the layout is the ABI's.
const TimeZoneInformation = extern struct {
    bias: i32,
    standard_name: [32]u16,
    standard_date: [8]u16,
    standard_bias: i32,
    daylight_name: [32]u16,
    daylight_date: [8]u16,
    daylight_bias: i32,
};

extern "kernel32" fn GetTimeZoneInformation(info: *TimeZoneInformation) callconv(.winapi) u32;

/// Resolves the local zone's offset from UTC.
pub const LocalTime = struct {
    const Self = @This();

    /// Seconds east of UTC in the local zone at `timestamp`.
    ///
    /// Resolves the zone as the module doc describes: Windows' own settings, else
    /// `TZ` as a TZif path, a zoneinfo name or a POSIX rule, else `/etc/localtime`.
    ///
    /// - `allocator`: Scratch for the TZif file; nothing is kept.
    /// - `timestamp`: Seconds since the Unix epoch.
    /// - Returns: The offset; 0 (UTC) when the zone cannot be determined.
    pub fn utcOffset(allocator: std.mem.Allocator, timestamp: i64) i64 {
        if (builtin.os.tag == .windows) return Self.windowsOffset();

        if (Self.tzEnv()) |tz_raw| {
            const tz = if (std.mem.startsWith(u8, tz_raw, ":")) tz_raw[1..] else tz_raw;
            if (tz.len == 0) return 0;
            if (Self.zoneFileOffset(allocator, tz, timestamp)) |offset| return offset;
            return Self.posixOffset(tz, timestamp) orelse 0;
        }
        return Self.tzifFileOffset(allocator, "/etc/localtime", timestamp) orelse 0;
    }

    /// Seconds east of UTC that a TZif file gives `timestamp`.
    ///
    /// Past the last transition, or with none, the footer's POSIX rule governs
    /// (RFC 8536, 3.3); before the first, time type 0 applies (3.2).
    ///
    /// - `allocator`: Scratch for the parse; nothing is kept.
    /// - `bytes`: The TZif file's contents, borrowed for the call.
    /// - `timestamp`: Seconds since the Unix epoch.
    /// - Returns: The offset; null when the file does not parse.
    pub fn tzifOffset(allocator: std.mem.Allocator, bytes: []const u8, timestamp: i64) ?i64 {
        var reader: std.Io.Reader = .fixed(bytes);
        var tz = std.Tz.parse(allocator, &reader) catch return null;
        defer tz.deinit();

        const transitions = tz.transitions;
        if (transitions.len == 0 or timestamp >= transitions[transitions.len - 1].ts) {
            // Past the last transition the footer's rule governs (RFC 8536, 3.3).
            if (tz.footer) |footer| if (Self.posixOffset(footer, timestamp)) |offset| return offset;
            if (transitions.len > 0) return transitions[transitions.len - 1].timetype.offset;
            return tz.timetypes[0].offset;
        }
        // Before the first transition, time type 0 applies (RFC 8536, 3.2).
        if (timestamp < transitions[0].ts) return tz.timetypes[0].offset;
        var low: usize = 0;
        var high: usize = transitions.len;
        while (high - low > 1) {
            const mid = low + (high - low) / 2;
            if (transitions[mid].ts <= timestamp) low = mid else high = mid;
        }
        return transitions[low].timetype.offset;
    }

    /// Seconds east of UTC that a POSIX TZ rule gives `timestamp`.
    ///
    /// - `spec`: The rule, such as `EST5EDT,M3.2.0,M11.1.0`; no leading `:`.
    /// - `timestamp`: Seconds since the Unix epoch.
    /// - Returns: The offset; null when `spec` does not parse.
    pub fn posixOffset(spec: []const u8, timestamp: i64) ?i64 {
        var parser: RuleParser = .{ .s = spec };
        const rule = parser.rule() orelse return null;
        const dst = rule.dst orelse return -rule.std_west;

        // The year by local standard time, which is what the rule's dates are in.
        const year = Self.yearOf(timestamp - rule.std_west);
        // DST starts at the given local standard time and ends at the given local
        // daylight time; both are converted to UTC by their own offset.
        const start = Self.dateStart(year, dst.start) + dst.start_time + rule.std_west;
        const end = Self.dateStart(year, dst.end) + dst.end_time + dst.west;
        const in_dst = if (start < end)
            timestamp >= start and timestamp < end
        else
            // Southern hemisphere: DST spans the new year.
            !(timestamp >= end and timestamp < start);
        return -(if (in_dst) dst.west else rule.std_west);
    }

    /// `TZ`, when this build can read the environment.
    fn tzEnv() ?[]const u8 {
        if (!builtin.link_libc) return null;
        const value = std.c.getenv("TZ") orelse return null;
        return std.mem.span(value);
    }

    /// `TZ` as a TZif file: a path, or a name under the zoneinfo directory.
    fn zoneFileOffset(allocator: std.mem.Allocator, tz: []const u8, timestamp: i64) ?i64 {
        if (tz[0] == '/') return Self.tzifFileOffset(allocator, tz, timestamp);
        // A name with `..` could walk out of the zoneinfo tree; the C library refuses those too.
        if (std.mem.find(u8, tz, "..") != null) return null;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}{s}", .{ zoneinfo_dir, tz }) catch return null;
        return Self.tzifFileOffset(allocator, path, timestamp);
    }

    fn tzifFileOffset(allocator: std.mem.Allocator, path: []const u8, timestamp: i64) ?i64 {
        const io = std.Io.Threaded.global_single_threaded.io();
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch return null;
        defer allocator.free(bytes);
        return Self.tzifOffset(allocator, bytes, timestamp);
    }

    fn isLeap(year: i64) bool {
        return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    }

    fn daysInMonth(year: i64, month: u8) i64 {
        const days = [_]i64{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
        return if (month == 2 and Self.isLeap(year)) 29 else days[month - 1];
    }

    /// Days from 1970-01-01 to `year`-`month`-`day` (Howard Hinnant's
    /// `days_from_civil`).
    fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
        const y = if (month <= 2) year - 1 else year;
        const era = @divFloor(y, 400);
        const yoe = y - era * 400;
        const mp = @mod(month + 9, 12);
        const doy = @divFloor(153 * mp + 2, 5) + day - 1;
        const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
        return era * 146097 + doe - 719468;
    }

    fn yearOf(timestamp: i64) i64 {
        // An estimate, then corrected: the year whose January 1 is at or before it.
        var year = 1970 + @divFloor(timestamp, 31556952);
        while (Self.daysFromCivil(year, 1, 1) * 86400 > timestamp) year -= 1;
        while (Self.daysFromCivil(year + 1, 1, 1) * 86400 <= timestamp) year += 1;
        return year;
    }

    /// Seconds since the epoch of local midnight, as if UTC, on the rule's date.
    fn dateStart(year: i64, date: RuleDate) i64 {
        const jan1 = Self.daysFromCivil(year, 1, 1);
        const day: i64 = switch (date) {
            .julian1 => |n| jan1 + n - 1 + @as(i64, if (Self.isLeap(year) and n >= 60) 1 else 0),
            .julian0 => |n| jan1 + n,
            .month => |md| blk: {
                const first = Self.daysFromCivil(year, md.m, 1);
                // 1970-01-01 was a Thursday, weekday 4.
                const first_weekday = @mod(first + 4, 7);
                var dom: i64 = 1 + @mod(@as(i64, md.d) - first_weekday + 7, 7) + (@as(i64, md.w) - 1) * 7;
                while (dom > Self.daysInMonth(year, md.m)) dom -= 7;
                break :blk first + dom - 1;
            },
        };
        return day * 86400;
    }

    /// The current offset from Windows' own zone settings; `TZ` is not consulted.
    fn windowsOffset() i64 {
        var info: TimeZoneInformation = undefined;
        const id = GetTimeZoneInformation(&info);
        const bias: i64 = info.bias + switch (id) {
            1 => info.standard_bias,
            2 => info.daylight_bias,
            else => 0,
        };
        return -bias * 60;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
}

test "a POSIX rule switches at the local times it names" {
    const rule = "EST5EDT,M3.2.0,M11.1.0";
    // 2026-03-08 is the second Sunday of March: 02:00 EST is 07:00 UTC.
    try std.testing.expectEqual(@as(?i64, -5 * 3600), LocalTime.posixOffset(rule, 1772953199));
    try std.testing.expectEqual(@as(?i64, -4 * 3600), LocalTime.posixOffset(rule, 1772953200));
    // 2026-11-01, first Sunday of November: 02:00 EDT is 06:00 UTC.
    try std.testing.expectEqual(@as(?i64, -4 * 3600), LocalTime.posixOffset(rule, 1793512799));
    try std.testing.expectEqual(@as(?i64, -5 * 3600), LocalTime.posixOffset(rule, 1793512800));
}

test "a southern-hemisphere rule spans the new year" {
    const rule = "AEST-10AEDT,M10.1.0,M4.1.0/3";
    // 2026-01-15 is summer in Sydney; 2026-07-15 is winter.
    try std.testing.expectEqual(@as(?i64, 11 * 3600), LocalTime.posixOffset(rule, 1768435200));
    try std.testing.expectEqual(@as(?i64, 10 * 3600), LocalTime.posixOffset(rule, 1784073600));
}

test "quoted names, minutes, and a half-hour DST" {
    const rule = "<+1030>-10:30<+11>-11,M10.1.0,M4.1.0";
    try std.testing.expectEqual(@as(?i64, 11 * 3600), LocalTime.posixOffset(rule, 1768435200));
    try std.testing.expectEqual(@as(?i64, 10 * 3600 + 1800), LocalTime.posixOffset(rule, 1784073600));
    try std.testing.expectEqual(@as(?i64, 0), LocalTime.posixOffset("UTC0", 0));
    try std.testing.expectEqual(@as(?i64, null), LocalTime.posixOffset("nonsense", 0));
}

test "days from civil agrees with the epoch" {
    try std.testing.expectEqual(@as(i64, 0), LocalTime.daysFromCivil(1970, 1, 1));
    try std.testing.expectEqual(@as(i64, 20475), LocalTime.daysFromCivil(2026, 1, 22));
    try std.testing.expectEqual(@as(i64, 2026), LocalTime.yearOf(1768435200));
    try std.testing.expectEqual(@as(i64, 2025), LocalTime.yearOf(1767225599));
}

test "a TZif file: transitions, then the footer past them" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, zoneinfo_dir ++ "America/New_York", allocator, .limited(1 << 20)) catch
        return error.SkipZigTest;
    defer allocator.free(bytes);
    try std.testing.expectEqual(@as(?i64, -5 * 3600), LocalTime.tzifOffset(allocator, bytes, 1772953199));
    try std.testing.expectEqual(@as(?i64, -4 * 3600), LocalTime.tzifOffset(allocator, bytes, 1772953200));
    // 2100-07-01: past any transition a slim file lists, so only the footer knows.
    try std.testing.expectEqual(@as(?i64, -4 * 3600), LocalTime.tzifOffset(allocator, bytes, 4118083200));
    try std.testing.expectEqual(@as(?i64, -5 * 3600), LocalTime.tzifOffset(allocator, bytes, 4102444800));
}
