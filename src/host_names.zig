//! Names of websites in other alphabets, such as `münchen.example`, which is `xn--mnchen-3ya.example`.
//!
//! A real engine knows the whole table of UTS 46. This one knows the letters of Latin, Greek, Cyrillic, Chinese,
//! Japanese and Korean, and refuses all others. So it never leads to another website than a browser does.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Letters that stay as they are, or become the one that is `shift` places further.
const Letters = struct {
    first: u21,
    last: u21,
    shift: i32 = 0,
    /// A capital letter and its small one follow each other.
    in_pairs: bool = false,

    fn map(self: Letters, letter: u21) u21 {
        if (self.in_pairs) return letter + @as(u21, if ((letter - self.first) % 2 == 0) 1 else 0);
        return @intCast(@as(i32, letter) + self.shift);
    }
};

const known_letters = [_]Letters{
    .{ .first = 0x00C0, .last = 0x00D6, .shift = 0x20 },
    .{ .first = 0x00D8, .last = 0x00DE, .shift = 0x20 },
    .{ .first = 0x00DF, .last = 0x00F6 },
    .{ .first = 0x00F8, .last = 0x00FF },
    .{ .first = 0x0100, .last = 0x012F, .in_pairs = true },
    .{ .first = 0x0131, .last = 0x0131 },
    .{ .first = 0x0134, .last = 0x0137, .in_pairs = true },
    .{ .first = 0x0138, .last = 0x0138 },
    .{ .first = 0x0139, .last = 0x013E, .in_pairs = true },
    .{ .first = 0x0141, .last = 0x0148, .in_pairs = true },
    .{ .first = 0x014A, .last = 0x0177, .in_pairs = true },
    .{ .first = 0x0178, .last = 0x0178, .shift = -0x79 },
    .{ .first = 0x0179, .last = 0x017E, .in_pairs = true },
    // Greek
    .{ .first = 0x0386, .last = 0x0386, .shift = 0x26 },
    .{ .first = 0x0388, .last = 0x038A, .shift = 0x25 },
    .{ .first = 0x038C, .last = 0x038C, .shift = 0x40 },
    .{ .first = 0x038E, .last = 0x038F, .shift = 0x3F },
    .{ .first = 0x0390, .last = 0x0390 },
    .{ .first = 0x0391, .last = 0x03A1, .shift = 0x20 },
    .{ .first = 0x03A3, .last = 0x03AB, .shift = 0x20 },
    .{ .first = 0x03AC, .last = 0x03CE },
    // Cyrillic
    .{ .first = 0x0400, .last = 0x040F, .shift = 0x50 },
    .{ .first = 0x0410, .last = 0x042F, .shift = 0x20 },
    .{ .first = 0x0430, .last = 0x045F },
    .{ .first = 0x048A, .last = 0x04BF, .in_pairs = true },
    .{ .first = 0x04C1, .last = 0x04CE, .in_pairs = true },
    .{ .first = 0x04CF, .last = 0x04CF },
    .{ .first = 0x04D0, .last = 0x052F, .in_pairs = true },
    // Vietnamese
    .{ .first = 0x1EA0, .last = 0x1EFF, .in_pairs = true },
    // Chinese, Japanese and Korean
    .{ .first = 0x3002, .last = 0x3002, .shift = '.' - 0x3002 },
    .{ .first = 0x3005, .last = 0x3007 },
    .{ .first = 0x3041, .last = 0x3096 },
    .{ .first = 0x30A0, .last = 0x30FE },
    .{ .first = 0x3400, .last = 0x4DBF },
    .{ .first = 0x4E00, .last = 0x9FFF },
    .{ .first = 0xAC00, .last = 0xD7A3 },
    // The wide forms of ASCII
    .{ .first = 0xFF01, .last = 0xFF5E, .shift = '!' - 0xFF01 },
    .{ .first = 0xFF61, .last = 0xFF61, .shift = '.' - 0xFF61 },
};

/// The letter as it stands in a name, or null if it is not a known one.
fn mapLetter(letter: u21) ?u21 {
    if (letter < 0x80) return std.ascii.toLower(@intCast(letter));
    for (known_letters) |letters| {
        if (letter < letters.first) return null;
        if (letter <= letters.last) {
            const mapped = letters.map(letter);
            return if (mapped < 0x80) std.ascii.toLower(@intCast(mapped)) else mapped;
        }
    }
    return null;
}

/// Writes a name as DNS knows it, or returns null if it is not valid. Characters that no host may have, such as a
/// slash, are still in the result. Everything is allocated with `arena`.
pub fn toAscii(arena: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
    const view = std.unicode.Utf8View.init(name) catch return null;
    var letters: std.ArrayList(u21) = .empty;
    try letters.ensureTotalCapacity(arena, name.len);
    var it = view.iterator();
    while (it.nextCodepoint()) |letter| letters.appendAssumeCapacity(mapLetter(letter) orelse return null);

    var out: std.ArrayList(u8) = .empty;
    var labels = std.mem.splitScalar(u21, letters.items, '.');
    while (labels.next()) |label| {
        const is_ascii = for (label) |letter| {
            if (letter >= 0x80) break false;
        } else true;
        const is_encoded = label.len >= 4 and std.mem.eql(u21, label[0..4], &.{ 'x', 'n', '-', '-' });
        const start = out.items.len;
        if (is_ascii) {
            for (label) |letter| try out.append(arena, @intCast(letter));
            if (is_encoded and !try isPunycode(arena, out.items[start + 4 ..])) return null;
        } else {
            if (is_encoded) return null;
            try out.appendSlice(arena, "xn--");
            if (!try writePunycode(arena, label, &out)) return null;
        }
        if (labels.peek() != null) try out.append(arena, '.');
    }
    return out.items;
}

/// Whether `text`, which comes after `xn--`, stands for a name that is written like that.
fn isPunycode(arena: Allocator, text: []const u8) Allocator.Error!bool {
    const label = (try readPunycode(arena, text)) orelse return false;
    var is_ascii = true;
    for (label) |letter| {
        if (letter >= 0x80) is_ascii = false;
        // A letter that is not known can be right.
        if ((mapLetter(letter) orelse letter) != letter) return false;
    }
    var again: std.ArrayList(u8) = .empty;
    return !is_ascii and try writePunycode(arena, label, &again) and std.mem.eql(u8, text, again.items);
}

// Punycode, RFC 3492.

const base = 36;
const first_letter = 0x80;

/// How the number of a letter is split into digits, which depends on the ones before it.
const Digits = struct {
    bias: u32 = 72,

    /// The smallest digit at `position` that is not the last one.
    fn threshold(self: Digits, position: u32) u32 {
        const at = base * (position + 1);
        return std.math.clamp(at -| self.bias, 1, 26);
    }

    fn adapt(self: *Digits, number: u32, count: u32, is_first: bool) void {
        var delta = if (is_first) number / 700 else number / 2;
        delta += delta / count;
        var position: u32 = 0;
        while (delta > (base - 1) * 26 / 2) : (position += 1) delta /= base - 1;
        self.bias = base * position + base * delta / (delta + 38);
    }
};

/// Returns false if the name is too long to be one.
fn writePunycode(arena: Allocator, label: []const u21, out: *std.ArrayList(u8)) Allocator.Error!bool {
    if (label.len > 1024) return false;
    var done: u32 = 0;
    for (label) |letter| {
        if (letter >= first_letter) continue;
        try out.append(arena, @intCast(letter));
        done += 1;
    }
    const ascii_count = done;
    if (ascii_count > 0) try out.append(arena, '-');

    var digits = Digits{};
    var number: u32 = 0;
    var letter: u32 = first_letter;
    while (done < label.len) {
        var next: u32 = std.math.maxInt(u32);
        for (label) |other| {
            if (other >= letter) next = @min(next, other);
        }
        number = std.math.add(u32, number, std.math.mul(u32, next - letter, done + 1) catch return false) catch return false;
        letter = next;
        for (label) |other| {
            if (other < letter) number += 1;
            if (other != letter) continue;
            var rest = number;
            var position: u32 = 0;
            while (true) : (position += 1) {
                const threshold = digits.threshold(position);
                if (rest < threshold) break;
                try out.append(arena, digitToChar(threshold + (rest - threshold) % (base - threshold)));
                rest = (rest - threshold) / (base - threshold);
            }
            try out.append(arena, digitToChar(rest));
            digits.adapt(number, done + 1, done == ascii_count);
            number = 0;
            done += 1;
        }
        number += 1;
        letter += 1;
    }
    return true;
}

fn readPunycode(arena: Allocator, text: []const u8) Allocator.Error!?[]const u21 {
    if (text.len > 1024) return null;
    var label: std.ArrayList(u21) = .empty;
    var rest = text;
    if (std.mem.lastIndexOfScalar(u8, text, '-')) |hyphen| {
        for (text[0..hyphen]) |b| try label.append(arena, b);
        rest = text[hyphen + 1 ..];
    }

    var digits = Digits{};
    var number: u32 = 0;
    var letter: u32 = first_letter;
    while (rest.len > 0) {
        const before = number;
        var weight: u32 = 1;
        var position: u32 = 0;
        while (true) : (position += 1) {
            if (rest.len == 0) return null;
            const digit = charToDigit(rest[0]) orelse return null;
            rest = rest[1..];
            number = std.math.add(u32, number, std.math.mul(u32, digit, weight) catch return null) catch return null;
            const threshold = digits.threshold(position);
            if (digit < threshold) break;
            weight = std.math.mul(u32, weight, base - threshold) catch return null;
        }
        const count: u32 = @intCast(label.items.len + 1);
        digits.adapt(number - before, count, before == 0);
        letter = std.math.add(u32, letter, number / count) catch return null;
        if (letter > 0x10FFFF or !std.unicode.utf8ValidCodepoint(@intCast(letter))) return null;
        number %= count;
        try label.insert(arena, number, @intCast(letter));
        number += 1;
    }
    return label.items;
}

fn digitToChar(digit: u32) u8 {
    return @intCast(if (digit < 26) 'a' + digit else '0' + digit - 26);
}

fn charToDigit(char: u8) ?u32 {
    return switch (char) {
        'a'...'z' => char - 'a',
        '0'...'9' => char - '0' + 26,
        else => null,
    };
}

test "names in other alphabets are written as DNS knows them" {
    const cases = [_]struct { name: []const u8, expected: ?[]const u8 }{
        .{ .name = "App.Example", .expected = "app.example" },
        .{ .name = "münchen.example", .expected = "xn--mnchen-3ya.example" },
        .{ .name = "MÜNCHEN.example", .expected = "xn--mnchen-3ya.example" },
        .{ .name = "straße.example", .expected = "xn--strae-oqa.example" },
        .{ .name = "łódź.example", .expected = "xn--d-uga0v4h.example" },
        .{ .name = "Αθήνα.example", .expected = "xn--jxafb0a0a.example" },
        .{ .name = "ПОЧТА.example", .expected = "xn--80a1acny.example" },
        .{ .name = "例え.テスト", .expected = "xn--r8jz45g.xn--zckzah" },
        .{ .name = "例え。テスト", .expected = "xn--r8jz45g.xn--zckzah" },
        .{ .name = "中文.example", .expected = "xn--fiq228c.example" },
        .{ .name = "한국.example", .expected = "xn--3e0b707e.example" },
        .{ .name = "ＡＰＰ．example", .expected = "app.example" },
        // The caller refuses the slash.
        .{ .name = "app.example／.evil.example", .expected = "app.example/.evil.example" },
        .{ .name = "XN--Mnchen-3ya.example", .expected = "xn--mnchen-3ya.example" },
        // Arabic, which only this form can have here.
        .{ .name = "xn--mgbh0fb.example", .expected = "xn--mgbh0fb.example" },
        .{ .name = "مثال.example", .expected = null },
        // The letter and its dots are two characters. A browser puts them together.
        .{ .name = "mu\u{308}nchen.example", .expected = null },
        .{ .name = "xn--.example", .expected = null },
        .{ .name = "xn--abc-.example", .expected = null },
        .{ .name = "xn--99999999.example", .expected = null },
        .{ .name = "xn--mnchen-3yaü.example", .expected = null },
        .{ .name = "\xff.example", .expected = null },
        .{ .name = "", .expected = "" },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        const actual = try toAscii(arena.allocator(), case.name);
        try std.testing.expectEqualStrings(case.expected orelse "null", actual orelse "null");
    }
}
