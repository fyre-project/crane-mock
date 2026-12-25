//! The encodings in which a form can be sent, and the name of a file can come. A real engine knows all of the Encoding Standard. This
//! one only knows windows-1252 and those that a browser writes as UTF-8.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const TextEncoding = enum {
    utf_8,
    windows_1252,

    /// Null if this engine does not know the encoding with this name.
    pub fn find(label: []const u8) ?TextEncoding {
        for (utf_8_labels) |known| if (std.ascii.eqlIgnoreCase(label, known)) return .utf_8;
        for (windows_1252_labels) |known| if (std.ascii.eqlIgnoreCase(label, known)) return .windows_1252;
        return null;
    }

    /// The first name in `accept-charset` that is known counts.
    pub fn ofForm(accept_charset: []const u8) TextEncoding {
        var labels = std.mem.tokenizeAny(u8, accept_charset, " \t\n\r\x0c");
        while (labels.next()) |label| {
            if (find(label)) |known| return known;
            for (utf_16_labels) |known| if (std.ascii.eqlIgnoreCase(label, known)) return .utf_8;
        }
        return .utf_8;
    }

    pub fn name(self: TextEncoding) []const u8 {
        return switch (self) {
            .utf_8 => "UTF-8",
            .windows_1252 => "windows-1252",
        };
    }

    /// A character that the encoding does not have becomes `&#128512;`.
    pub fn encode(self: TextEncoding, allocator: Allocator, text: []const u8) Allocator.Error![]const u8 {
        if (self == .utf_8) return allocator.dupe(u8, text);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var characters = std.unicode.Utf8View.initUnchecked(text).iterator();
        while (characters.nextCodepoint()) |character| {
            if (windows1252Byte(character)) |byte| {
                try out.append(allocator, byte);
            } else {
                try out.print(allocator, "&#{d};", .{character});
            }
        }
        return out.toOwnedSlice(allocator);
    }

    /// Bytes that are no text become U+FFFD.
    pub fn decode(self: TextEncoding, allocator: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
        if (self == .utf_8) return std.fmt.allocPrint(allocator, "{f}", .{std.unicode.fmtUtf8(bytes)});
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (bytes) |byte| try out.print(allocator, "{u}", .{if (byte >= 0x80 and byte < 0xA0) windows_1252_specials[byte - 0x80] else byte});
        return out.toOwnedSlice(allocator);
    }
};

const utf_8_labels = [_][]const u8{ "utf-8", "utf8", "unicode-1-1-utf-8", "unicode11utf8", "unicode20utf8", "x-unicode20utf8" };
/// Browsers write a form in UTF-8 if the page asks for one of these.
const utf_16_labels = [_][]const u8{
    "utf-16",      "utf-16le",    "utf-16be",        "ucs-2", "unicode", "csunicode",
    "unicodefeff", "unicodefffe", "iso-10646-ucs-2",
};
const windows_1252_labels = [_][]const u8{
    "windows-1252",    "cp1252",     "x-cp1252",    "ansi_x3.4-1968", "ascii",  "us-ascii",
    "iso-8859-1",      "iso8859-1",  "iso88591",    "iso_8859-1",     "latin1", "l1",
    "iso_8859-1:1987", "iso-ir-100", "csisolatin1", "ibm819",         "cp819",
};

fn windows1252Byte(character: u21) ?u8 {
    if (character < 0x80 or (character >= 0xA0 and character <= 0xFF)) return @intCast(character);
    for (windows_1252_specials, 0x80..) |special, byte| if (special == character) return @intCast(byte);
    return null;
}

/// The characters from 0x80 to 0x9F
const windows_1252_specials = [32]u21{
    0x20AC, 0x81,   0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x8D, 0x017D, 0x8F,
    0x90,   0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x9D, 0x017E, 0x0178,
};

test "the encoding of a form" {
    const cases = [_]struct { []const u8, TextEncoding }{
        .{ "", .utf_8 },
        .{ "UTF-8", .utf_8 },
        .{ "utf-16", .utf_8 },
        .{ "Latin1", .windows_1252 },
        .{ "nonsense iso-8859-1 utf-8", .windows_1252 },
        .{ "utf-8,iso-8859-1", .utf_8 },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], TextEncoding.ofForm(case[0]));
    try std.testing.expectEqual(null, TextEncoding.find("utf-16"));
    try std.testing.expectEqual(null, TextEncoding.find(""));

    const allocator = std.testing.allocator;
    const texts = [_]struct { TextEncoding, []const u8, []const u8 }{
        .{ .utf_8, "a é €", "a é €" },
        .{ .windows_1252, "a é €Ÿ", "a \xE9 \x80\x9F" },
        .{ .windows_1252, "\u{1F600}Ж", "&#128512;&#1046;" },
    };
    for (texts) |case| {
        const encoded = try case[0].encode(allocator, case[1]);
        defer allocator.free(encoded);
        try std.testing.expectEqualStrings(case[2], encoded);
    }

    const bytes = [_]struct { TextEncoding, []const u8, []const u8 }{
        .{ .utf_8, "a é €", "a é €" },
        .{ .utf_8, "\xFFa\xE2\x82", "\u{FFFD}a\u{FFFD}" },
        .{ .windows_1252, "a \xE9 \x80\x9F\x81", "a é €Ÿ\u{81}" },
    };
    for (bytes) |case| {
        const text = try case[0].decode(allocator, case[1]);
        defer allocator.free(text);
        try std.testing.expectEqualStrings(case[2], text);
    }
}
