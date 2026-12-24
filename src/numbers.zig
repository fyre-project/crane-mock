//! Numbers as a text: as HTML reads them, as JavaScript writes them, and as people read them.
const std = @import("std");

/// The longest text that `write` can need
pub const MAX_BYTES: usize = 32;

/// Reads a valid floating-point number of HTML, such as `-1.5e3`. Everything else is no number, also `+1`, `1.` and `1,5`.
pub fn read(text: []const u8) ?f64 {
    if (!isNumber(text)) return null;
    const number = std.fmt.parseFloat(f64, text) catch return null;
    return if (std.math.isFinite(number)) number else null;
}

fn isNumber(text: []const u8) bool {
    const unsigned = if (std.mem.startsWith(u8, text, "-")) text[1..] else text;
    const whole = countDigits(unsigned);
    var end = whole;
    if (end < unsigned.len and unsigned[end] == '.') {
        const fraction = countDigits(unsigned[end + 1 ..]);
        if (fraction == 0) return false;
        end += 1 + fraction;
    }
    if (end == 0) return false;
    if (end < unsigned.len and (unsigned[end] == 'e' or unsigned[end] == 'E')) {
        end += 1;
        if (end < unsigned.len and (unsigned[end] == '+' or unsigned[end] == '-')) end += 1;
        const exponent = countDigits(unsigned[end..]);
        if (exponent == 0) return false;
        end += exponent;
    }
    return end == unsigned.len;
}

fn countDigits(text: []const u8) usize {
    return std.mem.indexOfNone(u8, text, "0123456789") orelse text.len;
}

/// Writes a finite number as `String(number)` does in JavaScript: `0.5`, `100000`, `1e-7`.
pub fn write(buffer: *[MAX_BYTES]u8, number: f64) []const u8 {
    std.debug.assert(std.math.isFinite(number));
    if (number == 0) return "0";
    // Zig gives the shortest digits as `-1.25e-7`.
    var scientific: [MAX_BYTES]u8 = undefined;
    const written = std.fmt.bufPrint(&scientific, "{e}", .{@abs(number)}) catch unreachable;
    const e = std.mem.indexOfScalar(u8, written, 'e').?;
    // Where the point is, counted from the first digit
    const point = (std.fmt.parseInt(i32, written[e + 1 ..], 10) catch unreachable) + 1;
    var digit_buffer: [MAX_BYTES]u8 = undefined;
    var digits: std.ArrayList(u8) = .initBuffer(&digit_buffer);
    for (written[0..e]) |sign| if (sign != '.') digits.appendAssumeCapacity(sign);

    var out: std.ArrayList(u8) = .initBuffer(buffer);
    if (number < 0) out.appendAssumeCapacity('-');
    const count: i32 = @intCast(digits.items.len);
    if (point > 21 or point < -5) {
        out.appendAssumeCapacity(digits.items[0]);
        if (count > 1) {
            out.appendAssumeCapacity('.');
            out.appendSliceAssumeCapacity(digits.items[1..]);
        }
        out.printAssumeCapacity("e{s}{d}", .{ if (point > 0) "+" else "-", @abs(point - 1) });
    } else if (point <= 0) {
        out.appendSliceAssumeCapacity("0.");
        out.appendNTimesAssumeCapacity('0', @intCast(-point));
        out.appendSliceAssumeCapacity(digits.items);
    } else if (count <= point) {
        out.appendSliceAssumeCapacity(digits.items);
        out.appendNTimesAssumeCapacity('0', @intCast(point - count));
    } else {
        out.appendSliceAssumeCapacity(digits.items[0..@intCast(point)]);
        out.appendAssumeCapacity('.');
        out.appendSliceAssumeCapacity(digits.items[@intCast(point)..]);
    }
    return out.items;
}

/// A number with all of its digits, so that `0.3` is exactly three steps of `0.1`.
pub const Decimal = struct {
    digits: i128,
    /// How many of them come after the point
    scale: u8,

    /// Returns null if the text is no number, or if it has too many digits.
    pub fn read(text: []const u8) ?Decimal {
        if (!isNumber(text)) return null;
        const e = std.mem.indexOfAny(u8, text, "eE") orelse text.len;
        const exponent = if (e < text.len) std.fmt.parseInt(i32, text[e + 1 ..], 10) catch return null else 0;
        const point = std.mem.indexOfScalar(u8, text[0..e], '.') orelse e;
        var digits: i128 = 0;
        for (text[0..e]) |sign| {
            if (!std.ascii.isDigit(sign)) continue;
            digits = std.math.mul(i128, digits, 10) catch return null;
            digits = std.math.add(i128, digits, sign - '0') catch return null;
        }
        if (text[0] == '-') digits = -digits;
        const scale = @as(i64, @intCast(if (point < e) e - point - 1 else 0)) - exponent;
        if (scale > MAX_SCALE or scale < -MAX_SCALE) return null;
        if (scale >= 0) return .{ .digits = digits, .scale = @intCast(scale) };
        return .{ .digits = withZeros(digits, @intCast(-scale)) orelse return null, .scale = 0 };
    }

    const MAX_SCALE = 30;

    /// Adds zeros at the end of the digits.
    fn withZeros(digits: i128, count: u8) ?i128 {
        return std.math.mul(i128, digits, std.math.powi(i128, 10, count) catch return null) catch null;
    }

    /// The nearest numbers below and above this one that are some steps away from `base`. Both are the same if it is on a
    /// step itself. Returns null if there are too many digits.
    pub fn neighbors(self: Decimal, base: Decimal, step: Decimal) ?[2]Decimal {
        const scale = @max(self.scale, base.scale, step.scale);
        const value = withZeros(self.digits, scale - self.scale) orelse return null;
        const start = withZeros(base.digits, scale - base.scale) orelse return null;
        const length = withZeros(step.digits, scale - step.scale) orelse return null;
        const rest = @mod(std.math.sub(i128, value, start) catch return null, length);
        if (rest == 0) return .{ self, self };
        const below = value - rest;
        return .{ .{ .digits = below, .scale = scale }, .{ .digits = std.math.add(i128, below, length) catch return null, .scale = scale } };
    }

    pub fn toFloat(self: Decimal) f64 {
        return @as(f64, @floatFromInt(self.digits)) / std.math.pow(f64, 10, @floatFromInt(self.scale));
    }
};

/// Writes a number for people in this `locale`, such as `1.234,5` for German. A real engine knows every language.
pub fn writeForPeople(out: *std.ArrayList(u8), allocator: std.mem.Allocator, number: f64, locale: []const u8) std.mem.Allocator.Error!void {
    var buffer: [MAX_BYTES]u8 = undefined;
    const written = write(&buffer, number);
    const format = NumberFormat.of(locale);
    const unsigned = if (written[0] == '-') written[1..] else written;
    if (written[0] == '-') try out.append(allocator, '-');
    if (std.mem.indexOfScalar(u8, unsigned, 'e') != null) return out.appendSlice(allocator, unsigned);
    const point = std.mem.indexOfScalar(u8, unsigned, '.') orelse unsigned.len;
    for (unsigned[0..point], 0..) |digit, i| {
        if (i > 0 and (point - i) % 3 == 0 and point >= 4 + format.ungrouped) try out.appendSlice(allocator, format.group);
        try out.append(allocator, digit);
    }
    if (point < unsigned.len) try out.print(allocator, "{s}{s}", .{ format.decimal, unsigned[point + 1 ..] });
}

const NumberFormat = struct {
    decimal: []const u8,
    group: []const u8,
    /// `1234`, but `12.345`
    ungrouped: usize = 0,

    fn of(locale: []const u8) NumberFormat {
        const language = locale[0 .. std.mem.indexOfAny(u8, locale, "-_") orelse locale.len];
        if (std.ascii.startsWithIgnoreCase(locale, "de-CH")) return .{ .decimal = ".", .group = "’" };
        const formats = .{
            .{ "de da el hr id is it nl ro sl tr vi", NumberFormat{ .decimal = ",", .group = "." } },
            .{ "es pt", NumberFormat{ .decimal = ",", .group = ".", .ungrouped = 1 } },
            .{ "fr", NumberFormat{ .decimal = ",", .group = "\u{202F}" } },
            .{ "cs fi hu nb nn no ru sk sv uk", NumberFormat{ .decimal = ",", .group = "\u{A0}" } },
            .{ "pl bg", NumberFormat{ .decimal = ",", .group = "\u{A0}", .ungrouped = 1 } },
        };
        inline for (formats) |entry| {
            var languages = std.mem.splitScalar(u8, entry[0], ' ');
            while (languages.next()) |known| if (std.ascii.eqlIgnoreCase(language, known)) return entry[1];
        }
        return .{ .decimal = ".", .group = "," };
    }
};

test "a number keeps its digits between two steps" {
    const cases = [_]struct { []const u8, []const u8, []const u8, ?[2]f64 }{
        .{ "0.3", "0", "0.1", .{ 0.3, 0.3 } },
        .{ "0.35", "0", "0.1", .{ 0.3, 0.4 } },
        .{ "4", "1", "2", .{ 3, 5 } },
        .{ "-4", "-10", "2", .{ -4, -4 } },
        .{ "-3.5", "0", "1", .{ -4, -3 } },
        .{ "1e2", "0", "1.5e1", .{ 90, 105 } },
        .{ "25e-1", "0", "0.5", .{ 2.5, 2.5 } },
        .{ "1e29", "0", "1e-29", null },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} from {s} in steps of {s}\n", .{ case[0], case[1], case[2] });
        const found = Decimal.read(case[0]).?.neighbors(Decimal.read(case[1]).?, Decimal.read(case[2]).?) orelse {
            try std.testing.expectEqual(null, case[3]);
            continue;
        };
        try std.testing.expectEqual(case[3], .{ found[0].toFloat(), found[1].toFloat() });
    }
    for ([_][]const u8{ "", "a", "1.", "1e40", "1e-40", "1234567890123456789012345678901234567890", "1e99999999999" }) |text| {
        try std.testing.expectEqual(null, Decimal.read(text));
    }
}

test "people read numbers in many ways" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { []const u8, f64, []const u8 }{
        .{ "en-US", 1234567.25, "1,234,567.25" },
        .{ "", 999, "999" },
        .{ "de-DE", -1234.5, "-1.234,5" },
        .{ "de-CH", 1234.5, "1’234.5" },
        .{ "es-ES", 1234.5, "1234,5" },
        .{ "es_ES", 12345, "12.345" },
        .{ "FR", 0.5, "0,5" },
        .{ "sv", 1000, "1\u{A0}000" },
        .{ "en", 1e21, "1e+21" },
    };
    for (cases) |case| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try writeForPeople(&out, allocator, case[1], case[0]);
        try std.testing.expectEqualStrings(case[2], out.items);
    }
}

test "a number is read as HTML does it" {
    const cases = [_]struct { []const u8, ?f64 }{
        .{ "0", 0 },
        .{ "-0", -0.0 },
        .{ "007", 7 },
        .{ "1.50", 1.5 },
        .{ ".5", 0.5 },
        .{ "-.5e1", -5 },
        .{ "1e3", 1000 },
        .{ "1E+3", 1000 },
        .{ "25e-2", 0.25 },
        .{ "123456789012345678901234567890", 1.2345678901234568e29 },
        .{ "", null },
        .{ "-", null },
        .{ ".", null },
        .{ "+1", null },
        .{ "1.", null },
        .{ "1,5", null },
        .{ " 1", null },
        .{ "1 ", null },
        .{ "1e", null },
        .{ "1e+", null },
        .{ "e1", null },
        .{ "1_000", null },
        .{ "0x10", null },
        .{ "NaN", null },
        .{ "Infinity", null },
        .{ "inf", null },
        .{ "--1", null },
        // Too large for a number
        .{ "1e999", null },
        .{ "-1e999", null },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqual(case[1], read(case[0]));
    }
}

test "a number is written as JavaScript does it" {
    const cases = [_]struct { f64, []const u8 }{
        .{ 0, "0" },
        .{ -0.0, "0" },
        .{ 1, "1" },
        .{ -7, "-7" },
        .{ 0.5, "0.5" },
        .{ -0.25, "-0.25" },
        .{ 0.30000000000000004, "0.30000000000000004" },
        .{ 100, "100" },
        .{ 1234.5, "1234.5" },
        .{ 1e20, "100000000000000000000" },
        .{ 1.2345678901234568e20, "123456789012345680000" },
        .{ 1e21, "1e+21" },
        .{ 1.5e300, "1.5e+300" },
        .{ 0.000001, "0.000001" },
        .{ 0.00000123, "0.00000123" },
        .{ 1e-7, "1e-7" },
        .{ -1.25e-7, "-1.25e-7" },
        .{ std.math.floatMax(f64), "1.7976931348623157e+308" },
        .{ -std.math.floatTrueMin(f64), "-5e-324" },
    };
    for (cases) |case| {
        var buffer: [MAX_BYTES]u8 = undefined;
        try std.testing.expectEqualStrings(case[1], write(&buffer, case[0]));
    }

    var prng = std.Random.DefaultPrng.init(7);
    for (0..10_000) |_| {
        const number: f64 = @bitCast(prng.random().int(u64));
        if (!std.math.isFinite(number)) continue;
        var buffer: [MAX_BYTES]u8 = undefined;
        try std.testing.expectEqual(number, try std.fmt.parseFloat(f64, write(&buffer, number)));
    }
}
