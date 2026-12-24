//! How far the clocks of a time zone are from UTC.
//!
//! The rules come from the database of the system, which macOS, iOS and most Linux systems have in `/usr/share/zoneinfo`. A real
//! engine brings its own. Where there is none, as on Windows and Android, every time counts as UTC.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Day = @import("dates.zig").Day;

const MAX_FILE_BYTES: usize = 256 * 1024;

pub const TimeZone = struct {
    /// When the clocks have been changed, in seconds since 1970, and what holds from then on
    changes: []const Change,
    /// What holds before the first change
    first_offset: i32,
    /// What holds after the last one, if the clocks go on changing every year
    rule: ?YearlyRule,

    const Change = struct { time: i64, offset: i32 };

    /// Returns null if the system does not know this name.
    pub fn load(allocator: Allocator, name: []const u8) Allocator.Error!?TimeZone {
        for (name) |sign| if (!std.ascii.isAlphanumeric(sign) and std.mem.indexOfScalar(u8, "_+-/", sign) == null) return null;
        if (name.len == 0 or name[0] == '/') return null;
        const path = try std.fmt.allocPrintSentinel(allocator, "/usr/share/zoneinfo/{s}", .{name}, 0);
        defer allocator.free(path);
        const file = try readFile(allocator, path) orelse return null;
        defer allocator.free(file);
        return parse(allocator, file);
    }

    pub fn deinit(self: *const TimeZone, allocator: Allocator) void {
        allocator.free(self.changes);
    }

    /// Seconds before UTC. `time` is in seconds since 1970.
    pub fn offsetAt(self: *const TimeZone, time: i64) i32 {
        const count = std.sort.partitionPoint(Change, self.changes, time, struct {
            fn isBefore(moment: i64, change: Change) bool {
                return change.time <= moment;
            }
        }.isBefore);
        if (count == self.changes.len) if (self.rule) |rule| return rule.offsetAt(time);
        return if (count == 0) self.first_offset else self.changes[count - 1].offset;
    }

    /// Reads a TZif file (RFC 9636). Its first part has only 32 bits for a time, so the second one counts.
    fn parse(allocator: Allocator, file: []const u8) Allocator.Error!?TimeZone {
        const first = Header.read(file) orelse return null;
        const second_start = Header.size + first.bodySize(4);
        if (second_start > file.len) return null;
        const header = Header.read(file[second_start..]) orelse return null;
        const body = file[second_start + Header.size ..];
        const size = header.bodySize(8);
        if (size > body.len or header.types == 0) return null;

        const types = body[header.times * 9 ..][0 .. header.types * 6];
        const changes = try allocator.alloc(Change, header.times);
        errdefer allocator.free(changes);
        for (changes, 0..) |*change, i| {
            const kind = body[header.times * 8 + i];
            if (kind >= header.types) {
                allocator.free(changes);
                return null;
            }
            change.* = .{
                .time = std.mem.readInt(i64, body[i * 8 ..][0..8], .big),
                .offset = std.mem.readInt(i32, types[@as(usize, kind) * 6 ..][0..4], .big),
            };
        }
        return .{
            .changes = changes,
            .first_offset = std.mem.readInt(i32, types[0..4], .big),
            .rule = YearlyRule.parse(std.mem.trim(u8, body[size..], "\n")),
        };
    }

    const Header = struct {
        const size = 44;
        utc_marks: usize,
        standard_marks: usize,
        leaps: usize,
        times: usize,
        types: usize,
        letters: usize,

        fn read(bytes: []const u8) ?Header {
            if (bytes.len < size or !std.mem.startsWith(u8, bytes, "TZif") or bytes[4] < '2') return null;
            var counts: [6]usize = undefined;
            for (&counts, 0..) |*count, i| {
                count.* = std.mem.readInt(u32, bytes[20 + i * 4 ..][0..4], .big);
                if (count.* > MAX_FILE_BYTES) return null;
            }
            return .{ .utc_marks = counts[0], .standard_marks = counts[1], .leaps = counts[2], .times = counts[3], .types = counts[4], .letters = counts[5] };
        }

        fn bodySize(self: Header, time_size: usize) usize {
            return self.times * (time_size + 1) + self.types * 6 + self.letters + self.leaps * (time_size + 4) + self.standard_marks + self.utc_marks;
        }
    };
};

/// The last line of a TZif file, such as `CET-1CEST,M3.5.0,M10.5.0/3`.
const YearlyRule = struct {
    standard: i32,
    summer: i32,
    /// When summer time starts and ends, in the time that holds until then. Null if the clocks never change.
    switches: ?[2]Switch,

    /// The `week`th `weekday` of a month, or the last one if it is 5
    const Switch = struct {
        month: u8,
        week: u8,
        weekday: u8,
        time: i32 = 2 * 3600,

        /// In seconds since 1970, without the offset
        fn inYear(self: Switch, year: i32) i64 {
            const first = (Day{ .year = year, .month = self.month, .day = 1 }).number();
            const next = (Day{ .year = year + @intFromBool(self.month == 12), .month = self.month % 12 + 1, .day = 1 }).number();
            // 1970 started on a Thursday.
            var day = first + @mod(@as(i32, self.weekday) - @mod(first + 4, 7), 7) + 7 * (@as(i32, self.week) - 1);
            if (day >= next) day -= 7;
            return @as(i64, day) * std.time.s_per_day + self.time;
        }
    };

    fn offsetAt(self: YearlyRule, time: i64) i32 {
        const switches = self.switches orelse return self.standard;
        const year = Day.of(@intCast(std.math.clamp(@divFloor(time + self.standard, std.time.s_per_day), -1_000_000, 10_000_000))).year;
        const start = switches[0].inYear(year) - self.standard;
        const end = switches[1].inYear(year) - self.summer;
        const is_summer = if (start < end) time >= start and time < end else time >= start or time < end;
        return if (is_summer) self.summer else self.standard;
    }

    fn parse(text: []const u8) ?YearlyRule {
        var parts = std.mem.splitScalar(u8, text, ',');
        var names = parts.first();
        const standard = -(readOffset(&names) orelse return null);
        if (names.len == 0) return .{ .standard = standard, .summer = standard, .switches = null };
        const summer = if (readOffset(&names)) |offset| -offset else standard + 3600;
        const start = readSwitch(parts.next() orelse return null) orelse return null;
        const end = readSwitch(parts.next() orelse return null) orelse return null;
        return .{ .standard = standard, .summer = summer, .switches = .{ start, end } };
    }

    /// Skips a name such as `CET` or `<+03>`, and reads the hours after it.
    fn readOffset(text: *[]const u8) ?i32 {
        const rest = text.*;
        const name_end = if (std.mem.startsWith(u8, rest, "<"))
            (std.mem.indexOfScalar(u8, rest, '>') orelse return null) + 1
        else
            std.mem.indexOfNone(u8, rest, std.ascii.letters) orelse rest.len;
        const end = std.mem.indexOfNonePos(u8, rest, name_end, "+-:0123456789") orelse rest.len;
        text.* = rest[end..];
        return readTime(rest[name_end..end]);
    }

    /// `-3:30` in seconds
    fn readTime(text: []const u8) ?i32 {
        const is_negative = std.mem.startsWith(u8, text, "-");
        var numbers = std.mem.splitScalar(u8, std.mem.trimStart(u8, text, "+-"), ':');
        var seconds: i32 = 0;
        for ([_]i32{ 3600, 60, 1 }) |unit| {
            seconds += unit * (std.fmt.parseInt(u8, numbers.next() orelse break, 10) catch return null);
        }
        return if (is_negative) -seconds else seconds;
    }

    /// `M10.5.0/3`. The other two forms of POSIX are not in use any more.
    fn readSwitch(text: []const u8) ?Switch {
        if (!std.mem.startsWith(u8, text, "M")) return null;
        const slash = std.mem.indexOfScalar(u8, text, '/');
        var numbers = std.mem.splitScalar(u8, text[1 .. slash orelse text.len], '.');
        var found: [3]u8 = undefined;
        for (&found, [_]u8{ 12, 5, 6 }) |*number, highest| {
            number.* = std.fmt.parseInt(u8, numbers.next() orelse return null, 10) catch return null;
            if (number.* > highest) return null;
        }
        if (found[0] == 0 or found[1] == 0) return null;
        var result = Switch{ .month = found[0], .week = found[1], .weekday = found[2] };
        if (slash) |i| result.time = readTime(text[i + 1 ..]) orelse return null;
        return result;
    }
};

/// Returns null if there is no such file. A missing file is no mistake here.
fn readFile(allocator: Allocator, path: [:0]const u8) Allocator.Error!?[]u8 {
    if (comptime builtin.os.tag == .windows) return null;
    if (comptime !builtin.os.tag.isDarwin()) {
        const io = std.Io.Threaded.global_single_threaded.io();
        return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(MAX_FILE_BYTES)) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }
    // `std.Io.Threaded` of Zig 0.16 does not compile for arm64_32, the processor of older Apple Watches.
    const file = std.c.open(path, .{});
    if (file < 0) return null;
    defer _ = std.c.close(file);
    const buffer = try allocator.alloc(u8, MAX_FILE_BYTES);
    defer allocator.free(buffer);
    var len: usize = 0;
    while (len < buffer.len) {
        const count = std.c.read(file, buffer[len..].ptr, buffer.len - len);
        if (count < 0) return null;
        if (count == 0) break;
        len += @intCast(count);
    }
    return try allocator.dupe(u8, buffer[0..len]);
}

test "the clocks of a time zone" {
    const allocator = std.testing.allocator;
    const day = std.time.s_per_day;
    const cases = [_]struct { []const u8, i64, i32 }{
        .{ "UTC", 0, 0 },
        .{ "Europe/Berlin", 1798135200, 3600 }, // 24 December 2026
        .{ "Europe/Berlin", 1782237600, 7200 }, // 23 June 2026
        .{ "America/New_York", 1798135200, -5 * 3600 },
        .{ "America/New_York", 1782237600, -4 * 3600 },
        .{ "Asia/Kolkata", 1782237600, 5 * 3600 + 1800 },
        // Winter is in June there.
        .{ "Australia/Sydney", 1798135200, 11 * 3600 },
        .{ "Australia/Sydney", 1782237600, 10 * 3600 },
        // Long after the last change that a file lists
        .{ "Europe/Berlin", 1782237600 + 36525 * day, 7200 },
        .{ "Europe/Berlin", 1798135200 + 36525 * day, 3600 },
        .{ "America/Santiago", 1798135200 + 36525 * day, -3 * 3600 },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} at {d}\n", .{ case[0], case[1] });
        const zone = (try TimeZone.load(allocator, case[0])) orelse return error.SkipZigTest;
        defer zone.deinit(allocator);
        try std.testing.expectEqual(case[2], zone.offsetAt(case[1]));
    }

    for ([_][]const u8{ "", "Mars/Olympus", "../../../etc/passwd", "/etc/passwd", "Europe", "Europe/Ber lin" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try std.testing.expect(try TimeZone.load(allocator, name) == null);
    }
    try std.testing.checkAllAllocationFailures(allocator, struct {
        fn run(failing: Allocator) !void {
            const zone = try TimeZone.load(failing, "Europe/Berlin") orelse return;
            zone.deinit(failing);
        }
    }.run, .{});
}

test "the rule for every year after the last change" {
    // The first second of summer time, and the first one after it
    const cases = [_]struct { []const u8, i32, i32, []const i64 }{
        .{ "EST5EDT,M3.2.0,M11.1.0", -5 * 3600, -4 * 3600, &.{ 2215062000, 2235621600 } },
        .{ "<+0330>-3:30", 3 * 3600 + 1800, 3 * 3600 + 1800, &.{} },
        .{ "IST-1GMT0,M10.5.0,M3.5.0/1", 3600, 0, &.{} },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const rule = YearlyRule.parse(case[0]).?;
        try std.testing.expectEqual(case[1], rule.standard);
        try std.testing.expectEqual(case[2], rule.summer);
        for (case[3], 0..) |time, i| {
            const before, const after = if (i == 0) .{ rule.standard, rule.summer } else .{ rule.summer, rule.standard };
            try std.testing.expectEqual(before, rule.offsetAt(time - 1));
            try std.testing.expectEqual(after, rule.offsetAt(time));
        }
    }
    for ([_][]const u8{ "", "EST", "EST5EDT", "EST5EDT,J60,J300", "EST5EDT,M13.1.0,M11.1.0", "EST5EDT,M3.2.0", "EST5EDT,M3.2.0,M11.0.0", "<EST5" }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expect(YearlyRule.parse(text) == null);
    }
}

test "a damaged file is refused" {
    const allocator = std.testing.allocator;
    const file = (try readFile(allocator, "/usr/share/zoneinfo/Europe/Berlin")) orelse return error.SkipZigTest;
    defer allocator.free(file);
    for (0..file.len) |len| {
        const zone = try TimeZone.parse(allocator, file[0..len]) orelse continue;
        zone.deinit(allocator);
    }
    var prng = std.Random.DefaultPrng.init(1);
    for (0..2000) |_| {
        const i = prng.random().uintLessThan(usize, file.len);
        const byte = file[i];
        file[i] = prng.random().int(u8);
        defer file[i] = byte;
        const zone = try TimeZone.parse(allocator, file) orelse continue;
        _ = zone.offsetAt(0);
        _ = zone.offsetAt(std.math.maxInt(i48));
        zone.deinit(allocator);
    }
}
