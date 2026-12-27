//! Days and times, as a control holds them (client-spec 3.4): `2026-12-24`, `18:30`, `18:30:15` or `2026-12-24T18:30`, in the time
//! zone of the user.
const std = @import("std");
const Allocator = std.mem.Allocator;
const TimeZone = @import("time_zones.zig").TimeZone;

/// What the clock of the user says. Without a time zone, it is UTC.
pub const Clock = struct {
    zone: ?*const TimeZone = null,
    /// The moment that `now` stands for, in seconds since 1970
    now: i64 = 0,
};

/// What a control shows.
pub const Parts = enum { day_and_time, day, time, time_with_seconds };

/// What the clock of the user shows at some moment.
pub const Moment = struct {
    /// Days since 1970
    day: i32 = 0,
    /// Of this day
    second: u32 = 0,

    pub fn at(clock: Clock) Moment {
        return fromSeconds(clock.now + if (clock.zone) |zone| zone.offsetAt(clock.now) else 0);
    }

    fn fromSeconds(seconds: i64) Moment {
        return .{ .day = @intCast(@divFloor(seconds, std.time.s_per_day)), .second = @intCast(@mod(seconds, std.time.s_per_day)) };
    }

    /// Compares only what the control shows.
    pub fn order(a: Moment, b: Moment, parts: Parts) std.math.Order {
        const days = std.math.order(a.day, b.day);
        const minutes = std.math.order(a.second / 60, b.second / 60);
        return switch (parts) {
            .day => days,
            .time => minutes,
            .time_with_seconds => std.math.order(a.second, b.second),
            .day_and_time => if (days == .eq) minutes else days,
        };
    }

    pub fn write(self: Moment, allocator: Allocator, parts: Parts) Allocator.Error![]u8 {
        const date = Day.of(self.day);
        const day = .{ @as(u32, @intCast(date.year)), date.month, date.day };
        const time = .{ self.second / 3600, self.second / 60 % 60 };
        return switch (parts) {
            .day => std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}", day),
            .time => std.fmt.allocPrint(allocator, "{d:0>2}:{d:0>2}", time),
            .time_with_seconds => std.fmt.allocPrint(allocator, "{d:0>2}:{d:0>2}:{d:0>2}", time ++ .{self.second % 60}),
            .day_and_time => std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}", day ++ time),
        };
    }
};

/// A day of the Gregorian calendar.
pub const Day = struct {
    year: i32,
    month: u8,
    day: u8,

    /// Counts in years that begin on 1 March, so that 29 February is their last day.
    pub fn number(self: Day) i32 {
        const year = self.year - @intFromBool(self.month <= 2);
        const month: i32 = @mod(@as(i32, self.month) - 3, 12);
        const day_of_year = @divFloor(153 * month + 2, 5) + self.day - 1;
        return 365 * year + @divFloor(year, 4) - @divFloor(year, 100) + @divFloor(year, 400) + day_of_year - 719468;
    }

    pub fn of(number_of_day: i32) Day {
        const days = number_of_day + 719468;
        const era = @divFloor(days, 146097);
        const day_of_era = @mod(days, 146097);
        const year_of_era = @divFloor(day_of_era - @divFloor(day_of_era, 1460) + @divFloor(day_of_era, 36524) - @divFloor(day_of_era, 146096), 365);
        const day_of_year = day_of_era - (365 * year_of_era + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100));
        const month = @divFloor(5 * day_of_year + 2, 153);
        const is_next_year = month >= 10;
        return .{
            .year = era * 400 + year_of_era + @intFromBool(is_next_year),
            .month = @intCast(if (is_next_year) month - 9 else month + 3),
            .day = @intCast(day_of_year - @divFloor(153 * month + 2, 5) + 1),
        };
    }

    fn isValid(self: Day) bool {
        if (self.month < 1 or self.month > 12 or self.day < 1) return false;
        const next = Day{ .year = self.year + @intFromBool(self.month == 12), .month = self.month % 12 + 1, .day = 1 };
        return self.day <= next.number() - (Day{ .year = self.year, .month = self.month, .day = 1 }).number();
    }
};

/// Reads a day, a time, or both, in the forms of ISO 8601 that HTML knows: `2026-12-24T18:30:15.5+01:00`. The seconds and the
/// time zone can be missing, and a space can stand for the `T`. A day alone means its first minute, and a time alone is only
/// enough for a control that shows no day. Returns null if the text is something else.
pub fn read(text: []const u8, parts: Parts, zone: ?*const TimeZone) ?Moment {
    var scan = Scanner{ .text = text };
    if (parts == .time or parts == .time_with_seconds) if (scan.time()) |time| if (scan.isAtEnd()) return .{ .second = @intCast(time) };

    scan = .{ .text = text };
    const day = scan.day() orelse return null;
    if (scan.isAtEnd()) return .{ .day = day };
    if (!scan.skipOneOf("Tt ")) return null;
    const time = scan.time() orelse return null;
    var seconds = @as(i64, day) * std.time.s_per_day + time;
    if (!scan.isAtEnd()) {
        seconds -= scan.offset() orelse return null;
        if (!scan.isAtEnd()) return null;
        if (zone) |known| seconds += known.offsetAt(seconds);
    }
    const moment = Moment.fromSeconds(seconds);
    const year = Day.of(moment.day).year;
    return if (year >= 0 and year <= 9999) moment else null;
}

const Scanner = struct {
    text: []const u8,
    pos: usize = 0,

    fn isAtEnd(self: *const Scanner) bool {
        return self.pos == self.text.len;
    }

    fn skipOneOf(self: *Scanner, signs: []const u8) bool {
        if (self.isAtEnd() or std.mem.indexOfScalar(u8, signs, self.text[self.pos]) == null) return false;
        self.pos += 1;
        return true;
    }

    fn digits(self: *Scanner, count: usize, highest: u16) ?u16 {
        if (self.pos + count > self.text.len) return null;
        var result: u16 = 0;
        for (self.text[self.pos..][0..count]) |sign| {
            if (!std.ascii.isDigit(sign)) return null;
            result = result * 10 + sign - '0';
        }
        self.pos += count;
        return if (result <= highest) result else null;
    }

    fn day(self: *Scanner) ?i32 {
        const year = self.digits(4, 9999) orelse return null;
        if (!self.skipOneOf("-")) return null;
        const month = self.digits(2, 12) orelse return null;
        if (!self.skipOneOf("-")) return null;
        const date = Day{ .year = year, .month = @intCast(month), .day = @intCast(self.digits(2, 31) orelse return null) };
        return if (date.isValid()) date.number() else null;
    }

    /// In seconds
    fn time(self: *Scanner) ?i32 {
        const hour: i32 = self.digits(2, 23) orelse return null;
        if (!self.skipOneOf(":")) return null;
        const minute: i32 = self.digits(2, 59) orelse return null;
        var second: i32 = 0;
        if (self.skipOneOf(":")) {
            second = self.digits(2, 59) orelse return null;
            if (self.skipOneOf(".")) {
                if (!self.skipOneOf("0123456789")) return null;
                while (self.skipOneOf("0123456789")) {}
            }
        }
        return hour * 3600 + minute * 60 + second;
    }

    /// How far a time zone is before UTC, in seconds
    fn offset(self: *Scanner) ?i32 {
        if (self.skipOneOf("Zz")) return 0;
        const is_behind = self.skipOneOf("-");
        if (!is_behind and !self.skipOneOf("+")) return null;
        const hour: i32 = self.digits(2, 23) orelse return null;
        _ = self.skipOneOf(":");
        const minute: i32 = self.digits(2, 59) orelse return null;
        const seconds = hour * 3600 + minute * 60;
        return if (is_behind) -seconds else seconds;
    }
};

test "a date is written in one form, as the control shows it" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { []const u8, Parts, ?[]const u8 }{
        .{ "2026-12-24", .day, "2026-12-24" },
        .{ "2026-12-24", .day_and_time, "2026-12-24T00:00" },
        .{ "2026-12-24T18:30", .day_and_time, "2026-12-24T18:30" },
        .{ "2026-12-24t18:30:59.999", .day_and_time, "2026-12-24T18:30" },
        .{ "2026-12-24 18:30", .day, "2026-12-24" },
        .{ "2026-12-24 18:30", .time, "18:30" },
        .{ "18:30", .time, "18:30" },
        .{ "08:05:15.25", .time, "08:05" },
        .{ "08:05:15.25", .time_with_seconds, "08:05:15" },
        .{ "18:30", .time_with_seconds, "18:30:00" },
        .{ "23:59:59.999", .time_with_seconds, "23:59:59" },
        .{ "2026-12-24", .time_with_seconds, "00:00:00" },
        .{ "2026-12-24T23:30:05-03:30", .time_with_seconds, "03:00:05" },
        .{ "18:30:60", .time_with_seconds, null },
        .{ "2024-02-29", .day, "2024-02-29" },
        .{ "2000-02-29", .day, "2000-02-29" },
        .{ "0001-01-01", .day, "0001-01-01" },
        // Without a time zone of the user, it is UTC.
        .{ "2026-12-24T23:30:00Z", .day_and_time, "2026-12-24T23:30" },
        .{ "2026-12-24T23:30:00-03:30", .day_and_time, "2026-12-25T03:00" },
        .{ "2026-01-01T00:15+0100", .day_and_time, "2025-12-31T23:15" },
        // A control for a day needs a day.
        .{ "18:30", .day, null },
        .{ "18:30", .day_and_time, null },
        .{ "18:30Z", .time, null },
        .{ "", .day, null },
        .{ "tomorrow", .day, null },
        .{ "24.12.2026", .day, null },
        .{ "2026-12", .day, null },
        .{ "20261224", .day, null },
        .{ "2026-13-01", .day, null },
        .{ "2026-00-01", .day, null },
        .{ "2026-04-31", .day, null },
        .{ "2026-12-00", .day, null },
        .{ "2026-02-29", .day, null },
        .{ "1900-02-29", .day, null },
        .{ "2026-12-2", .day, null },
        .{ "+026-12-24", .day, null },
        .{ "2026-12-24T", .day, null },
        .{ "2026-12-24T18", .day_and_time, null },
        .{ "2026-12-24T18:3", .day_and_time, null },
        .{ "2026-12-24T24:00", .day_and_time, null },
        .{ "2026-12-24T18:60", .day_and_time, null },
        .{ "2026-12-24T18:30:60", .day_and_time, null },
        .{ "2026-12-24T18:30:0", .day_and_time, null },
        .{ "2026-12-24T18:30:00.", .day_and_time, null },
        .{ "2026-12-24T18:30:00Zulu", .day_and_time, null },
        .{ "2026-12-24T18:30:00+1", .day_and_time, null },
        .{ "2026-12-24T18:30:00+24:00", .day_and_time, null },
        .{ "2026-12-24T18:30:00+01:0", .day_and_time, null },
        .{ "2026-12-24X18:30", .day_and_time, null },
        .{ "2026-12-24Z", .day, null },
        .{ "9999-12-31T23:30-01:00", .day, null },
        .{ "1766534400", .day, null },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} as {t}\n", .{ case[0], case[1] });
        const moment = read(case[0], case[1], null) orelse {
            try std.testing.expectEqual(null, case[2]);
            continue;
        };
        const written = try moment.write(allocator, case[1]);
        defer allocator.free(written);
        try std.testing.expectEqualStrings(case[2] orelse "nothing", written);
    }
}

test "every day has one number" {
    var number: i32 = (Day{ .year = 1, .month = 1, .day = 1 }).number();
    try std.testing.expectEqual(0, (Day{ .year = 1970, .month = 1, .day = 1 }).number());
    var before = Day.of(number - 1);
    while (before.year < 2500) : (number += 1) {
        const day = Day.of(number);
        try std.testing.expectEqual(number, day.number());
        try std.testing.expect(day.isValid());
        const is_next = day.day == before.day + 1 and day.month == before.month;
        if (!is_next) try std.testing.expect(day.day == 1 and !(Day{ .year = before.year, .month = before.month, .day = before.day + 1 }).isValid());
        before = day;
    }
}

test "a control compares only what it shows" {
    const early = read("2026-12-24T18:30", .day_and_time, null).?;
    const late = read("2026-12-25T08:00", .day_and_time, null).?;
    try std.testing.expectEqual(.lt, early.order(late, .day_and_time));
    try std.testing.expectEqual(.lt, early.order(late, .day));
    try std.testing.expectEqual(.gt, early.order(late, .time));
    try std.testing.expectEqual(.eq, early.order(.{ .day = early.day }, .day));
    try std.testing.expectEqual(.gt, early.order(.{ .day = early.day }, .day_and_time));
    const later = read("2026-12-24T18:30:59", .day_and_time, null).?;
    for ([_]Parts{ .day, .time, .day_and_time }) |parts| try std.testing.expectEqual(.eq, early.order(later, parts));
    try std.testing.expectEqual(.lt, early.order(later, .time_with_seconds));
}
