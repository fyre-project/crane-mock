//! What a server says about a file in `Content-Disposition` (RFC 6266), and the name that the user sees (client-spec 9.6; HTML,
//! section 4.6.6). The name comes from a stranger.
const std = @import("std");
const Allocator = std.mem.Allocator;
const addresses = @import("addresses.zig");
const isToken = @import("media_types.zig").isToken;
const TextEncoding = @import("text_encodings.zig").TextEncoding;

const MAX_BYTES: usize = 200;
/// Anything longer is no ending that a system would know.
const MAX_ENDING_BYTES: usize = 32;
const white_space = " \t\r\n";

pub const Disposition = struct {
    /// The server wants the user to save the content.
    is_attachment: bool = false,
    filename: ?[]const u8 = null,
};

pub fn readDisposition(arena: Allocator, header: []const u8) Allocator.Error!Disposition {
    var result = Disposition{};
    const end = std.mem.indexOfScalar(u8, header, ';') orelse header.len;
    const word = std.mem.trim(u8, header[0..end], white_space);
    var rest = header;
    // Some servers leave the word out. An unknown one means the same as `attachment`.
    if (isToken(word)) {
        result.is_attachment = !std.ascii.eqlIgnoreCase(word, "inline");
        rest = header[end..];
    }
    var has_extended = false;
    while (true) {
        rest = std.mem.trimStart(u8, rest, white_space ++ ";");
        const name_end = std.mem.indexOfAny(u8, rest, "=;") orelse return result;
        const name = std.mem.trim(u8, rest[0..name_end], white_space);
        if (rest[name_end] == ';') {
            rest = rest[name_end..];
            continue;
        }
        rest = std.mem.trimStart(u8, rest[name_end + 1 ..], white_space);
        const value = try readValue(arena, &rest);
        if (std.ascii.eqlIgnoreCase(name, "filename*")) {
            if (has_extended) continue;
            result.filename = try decodeExtended(arena, value) orelse continue;
            has_extended = true;
        } else if (std.ascii.eqlIgnoreCase(name, "filename") and result.filename == null) result.filename = try decode(arena, value);
    }
}

/// Reads a word, or a text in quotes, and moves `rest` to the next semicolon.
fn readValue(arena: Allocator, rest: *[]const u8) Allocator.Error![]const u8 {
    const text = rest.*;
    if (text.len == 0 or text[0] != '"') {
        const end = std.mem.indexOfScalar(u8, text, ';') orelse text.len;
        rest.* = text[end..];
        return std.mem.trimEnd(u8, text[0..end], white_space);
    }
    var value: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < text.len and text[i] != '"') : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) i += 1;
        try value.append(arena, text[i]);
    }
    rest.* = text[std.mem.indexOfScalarPos(u8, text, @min(i, text.len), ';') orelse text.len ..];
    return value.items;
}

/// Such as `UTF-8''%e2%82%ac.txt` (RFC 8187). Null if it is not valid.
fn decodeExtended(arena: Allocator, value: []const u8) Allocator.Error!?[]const u8 {
    var parts = std.mem.splitScalar(u8, value, '\'');
    const charset = parts.first();
    _ = parts.next() orelse return null;
    const encoded = parts.next() orelse return null;
    if (parts.next() != null) return null;
    const bytes = try readEscapes(arena, encoded, '%') orelse return null;
    if (std.ascii.eqlIgnoreCase(charset, "utf-8")) return if (std.unicode.utf8ValidateSlice(bytes)) bytes else null;
    if (!std.ascii.eqlIgnoreCase(charset, "iso-8859-1")) return null;
    var text: std.ArrayList(u8) = .empty;
    for (bytes) |byte| try text.print(arena, "{u}", .{byte});
    return text.items;
}

/// Reads escapes such as `%C3`, or `=C3` in a mail. Null if one is broken.
fn readEscapes(arena: Allocator, text: []const u8, sign: u8) Allocator.Error!?[]const u8 {
    var bytes: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != sign) {
            try bytes.append(arena, text[i]);
            continue;
        }
        if (i + 2 >= text.len) return null;
        try bytes.append(arena, std.fmt.parseInt(u8, text[i + 1 ..][0..2], 16) catch return null);
        i += 2;
    }
    return bytes.items;
}

/// Some servers write a name with words as in an old mail, such as `=?UTF-8?B?w5xiZXI=?=` (RFC 2047). Chrome and Firefox understand that.
fn decode(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOf(u8, name, "=?") == null) return unescape(arena, name);
    var text: std.ArrayList(u8) = .empty;
    var is_after_word = false;
    var end: usize = 0;
    while (end < name.len) {
        const start = std.mem.indexOfNonePos(u8, name, end, white_space) orelse name.len;
        const space = name[end..start];
        end = std.mem.indexOfAnyPos(u8, name, start, white_space) orelse name.len;
        const word = try decodeWord(arena, name[start..end]);
        // White space between two such words only separates them.
        if (!is_after_word or word == null) try text.appendSlice(arena, space);
        try text.appendSlice(arena, word orelse try unescape(arena, name[start..end]));
        is_after_word = word != null;
    }
    return text.items;
}

/// Null if it is no such word, or a broken one
fn decodeWord(arena: Allocator, word: []const u8) Allocator.Error!?[]const u8 {
    var parts = std.mem.splitScalar(u8, word, '?');
    if (!std.mem.eql(u8, parts.first(), "=")) return null;
    const encoding = TextEncoding.find(parts.next() orelse return null) orelse return null;
    const kind = parts.next() orelse return null;
    const encoded = parts.next() orelse return null;
    if (encoded.len == 0 or !std.mem.eql(u8, parts.rest(), "=")) return null;
    if (std.ascii.eqlIgnoreCase(kind, "Q")) {
        const text = try std.mem.replaceOwned(u8, arena, encoded, "_", " ");
        return try encoding.decode(arena, try readEscapes(arena, text, '=') orelse return null);
    }
    if (!std.ascii.eqlIgnoreCase(kind, "B")) return null;
    const base64 = std.base64.standard.Decoder;
    const bytes = try arena.alloc(u8, base64.calcSizeForSlice(encoded) catch return null);
    base64.decode(bytes, encoded) catch return null;
    return try encoding.decode(arena, bytes);
}

/// Some servers write a name as in an address. Chrome and Firefox understand that. An escape only counts if the whole name is text then.
fn unescape(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const plain = std.Uri.percentDecodeInPlace(try arena.dupe(u8, name));
    return if (std.unicode.utf8ValidateSlice(plain)) plain else name;
}

/// The name in the header, or else in the last part of the address. It is empty if there is none.
pub fn nameOf(arena: Allocator, disposition: Disposition, url: []const u8) Allocator.Error![]const u8 {
    const given = try clean(arena, disposition.filename orelse "");
    if (given.len > 0) return given;
    const address = try addresses.resolveOnPage(arena, url, url) orelse return "";
    if (address.has_opaque_path) return "";
    const last = address.path[if (std.mem.lastIndexOfScalar(u8, address.path, '/')) |slash| slash + 1 else 0..];
    return clean(arena, try unescape(arena, last));
}

/// Leaves out folders, and dots and white space at both ends. Writes `_` for what a system forbids and what could deceive the user, as
/// Chrome and Firefox do.
fn clean(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const start = if (std.mem.lastIndexOfAny(u8, raw, "/\\")) |slash| slash + 1 else 0;
    var name: std.ArrayList(u8) = .empty;
    var signs = (std.unicode.Utf8View.init(raw[start..]) catch return "").iterator();
    while (signs.nextCodepointSlice()) |sign| {
        const code = std.unicode.utf8Decode(sign) catch unreachable;
        try name.appendSlice(arena, if (isForbidden(code)) "_" else sign);
    }
    return shorten(arena, trim(name.items));
}

/// Signs that no file can have on some system, control characters, line breaks, and signs that nobody sees or that change the direction
/// of the text
fn isForbidden(code: u21) bool {
    return switch (code) {
        '"', '*', ':', '<', '>', '?', '|' => true,
        0...0x1F, 0x7F...0x9F, 0xAD, 0x061C, 0x200B...0x200F, 0x2028...0x202E, 0x2060...0x206F => true,
        0xFEFF, 0xFFF9...0xFFFB, 0xE0001...0xE007F => true,
        else => false,
    };
}

fn trim(name: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = 0;
    var signs = std.unicode.Utf8View.initUnchecked(name).iterator();
    while (signs.nextCodepointSlice()) |sign| {
        const is_empty = switch (std.unicode.utf8Decode(sign) catch unreachable) {
            '.', ' ', 0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000 => true,
            else => false,
        };
        if (!is_empty) end = signs.i else if (end == 0) start = signs.i;
    }
    return if (end == 0) "" else name[start..end];
}

/// The ending says what the file is, so it stays.
fn shorten(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    if (name.len <= MAX_BYTES) return name;
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len;
    const ending = if (name.len - dot <= MAX_ENDING_BYTES) name[dot..] else "";
    var length = MAX_BYTES - ending.len;
    while (name[length] & 0xC0 == 0x80) length -= 1;
    return std.mem.concat(arena, u8, &.{ name[0..length], ending });
}

test "the word and the name in Content-Disposition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, bool, ?[]const u8 }{
        .{ "attachment", true, null },
        .{ "ATTACHMENT; filename=\"a b.pdf\"", true, "a b.pdf" },
        .{ "inline; filename=a.pdf", false, "a.pdf" },
        .{ "something; filename=a.pdf", true, "a.pdf" },
        .{ "", false, null },
        .{ "filename=\"a.pdf\"", false, "a.pdf" },
        .{ "; filename=a.pdf", false, "a.pdf" },
        .{ "attachment; filename=\"a\\\"b;c.pdf\"; x=1", true, "a\"b;c.pdf" },
        .{ "attachment; filename=\"a.pdf", true, "a.pdf" },
        .{ "attachment; FileName = a.pdf ; b", true, "a.pdf" },
        .{ "attachment; filename=a.pdf; filename=b.pdf", true, "a.pdf" },
        .{ "attachment; filename=\"EUR.pdf\"; filename*=UTF-8''%e2%82%ac%20a.pdf", true, "€ a.pdf" },
        .{ "attachment; filename*=utf-8'de'%E2%82%AC.pdf; filename=EUR.pdf", true, "€.pdf" },
        .{ "attachment; filename*=iso-8859-1''%A3.pdf", true, "£.pdf" },
        .{ "attachment; filename*=UTF-8''%A3.pdf; filename=a.pdf", true, "a.pdf" },
        .{ "attachment; filename*=UTF-8''%4; filename=a.pdf", true, "a.pdf" },
        .{ "attachment; filename*=\"b.pdf\"; filename=a.pdf", true, "a.pdf" },
        .{ "attachment; filename*=koi8-r''b.pdf", true, null },
        .{ "attachment; filename=\"a%20%C3%9C.pdf\"", true, "a Ü.pdf" },
        .{ "attachment; filename=a%2520b%.pdf", true, "a%20b%.pdf" },
        .{ "attachment; filename=\"a%20%A3.pdf\"", true, "a%20%A3.pdf" },
        .{ "attachment; filename*=UTF-8''a%2520b.pdf", true, "a%20b.pdf" },
        .{ "attachment; xfilename=a.pdf; =b; filename", true, null },
        // As in a mail
        .{ "attachment; filename=\"=?UTF-8?B?w5xiZXJzaWNodC5jc3Y=?=\"", true, "Übersicht.csv" },
        .{ "attachment; filename==?utf-8?q?=c3=9cb_1=5F2.csv?=", true, "Üb 1_2.csv" },
        .{ "attachment; filename=\"=?ISO-8859-1?Q?=DCb=80.csv?=\"", true, "Üb€.csv" },
        .{ "attachment; filename=\"Bericht  =?UTF-8?B?w5xiZXI=?= \t =?UTF-8?B?c2ljaHQ=?= a%20b.csv\"", true, "Bericht  Übersicht a b.csv" },
        .{ "attachment; filename=\"=?UTF-8?B?/2E=?= =?UTF-8?Q?=E2=82?= =?UTF-8?Q?=AC%20?=\"", true, "\u{FFFD}a\u{FFFD}\u{FFFD}%20" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const found = try readDisposition(arena.allocator(), case[0]);
        try std.testing.expectEqual(case[1], found.is_attachment);
        try std.testing.expectEqualDeep(case[2], found.filename);
    }
}

test "a word of a mail that is broken or does not stand alone stays as it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "=?UTF-8?Q?=C3=9Cb.csv", "=?UTF-8?Q?=C3=9Cb.csv?", "=?UTF-8?Q?a.csv?=?=", "=?UTF-8?Q?a?=.csv", "a=?UTF-8?Q?b.csv?=",
        "=?UTF-8?Q?=C3=9?=",     "=?UTF-8?Q?=XY.csv?=",    "=?UTF-8?Q?a b?=",     "=?UTF-8?B?w5xi*?=", "=?UTF-8?B?w5xiZXI?=",
        "=?UTF-8?X?a.csv?=",     "=?UTF-8??a.csv?=",       "=?UTF-8?Q??=",        "=?nope?Q?a.csv?=",  "=?UTF-16?B?AGEALgBiAA==?=",
        "=?UTF-8*de?Q?a.csv?=",  "=?",                     "?=",                  "=?a.csv",           "a=?b?=c.csv",
    }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        const header = try std.fmt.allocPrint(arena.allocator(), "attachment; filename=\"{s}\"", .{name});
        try std.testing.expectEqualStrings(name, (try readDisposition(arena.allocator(), header)).filename.?);
    }
}

test "the name of a file cannot deceive anybody" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { ?[]const u8, []const u8, []const u8 }{
        .{ "invoice.pdf", "https://app.example/42", "invoice.pdf" },
        .{ null, "https://app.example/invoices/42.pdf?a=/b.exe#c.exe", "42.pdf" },
        .{ null, "/files/Gr%C3%B6%C3%9Fe%20%231.pdf", "Größe #1.pdf" },
        .{ null, "https://app.example/a%2Fb%5Cc.pdf", "c.pdf" },
        .{ null, "https://app.example/%A3.pdf", "%A3.pdf" },
        .{ null, "https://app.example/reports/", "" },
        .{ null, "https://app.example", "" },
        .{ "../../etc/passwd", "/", "passwd" },
        .{ "C:\\Windows\\a.exe", "/", "a.exe" },
        .{ "folder/", "/b.pdf", "b.pdf" },
        .{ "..", "/b.pdf", "b.pdf" },
        .{ " . \u{A0}.htaccess. \u{3000}", "/", "htaccess" },
        .{ "a\x00\n\u{85}\u{2028}b.txt", "/", "a____b.txt" },
        .{ "invoice\u{202E}fdp.exe", "/", "invoice_fdp.exe" },
        .{ "\u{61C}\u{200E}\u{AD}\u{2066}\u{FEFF}\u{E0041}a", "/", "______a" },
        .{ "\"10:30\" *<a>? b|c.pdf", "/", "_10_30_ __a__ b_c.pdf" },
        .{ " .?", "/b.pdf", "_" },
        .{ "a" ** 300 ++ ".pdf", "/", "a" ** 196 ++ ".pdf" },
        .{ "\u{20AC}" ** 100 ++ ".tar", "/", "\u{20AC}" ** 65 ++ ".tar" },
        .{ "a." ++ "b" ** 300, "/", "a." ++ "b" ** 198 },
    }) |case| {
        errdefer std.debug.print("{?s} {s}\n", .{ case[0], case[1] });
        try std.testing.expectEqualStrings(case[2], try nameOf(arena.allocator(), .{ .filename = case[0] }, case[1]));
    }
}

test "headers and content are safe with any bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const media_types = @import("media_types.zig");
    const requests = @import("requests.zig");
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    const parts = [_][]const u8{ "attachment", "filename", "filename*", "=", "\"", "\\", ";", " ", "'", "UTF-8''", "%", "%E2%80%AE", "/", "..", "bytes ", "-", "*", "9", "\x1A\x45\xDF\xA3", "\x42\x82", "\x00\x00\x00\x18ftyp", "mp4", "\xFF", "\u{20AC}", "<!--", " =?utf-8?B?", " =?latin1?q?", "w5xi", "=C3", "=2F", "?=" };
    for (0..20_000) |_| {
        var buffer: [128]u8 = undefined;
        var text: std.ArrayList(u8) = .initBuffer(&buffer);
        for (0..random.uintLessThan(usize, 8)) |_| text.appendSliceAssumeCapacity(parts[random.uintLessThan(usize, parts.len)]);
        _ = arena.reset(.retain_capacity);
        const name = try nameOf(arena.allocator(), try readDisposition(arena.allocator(), text.items), "https://app.example/a.pdf");
        try std.testing.expect(name.len <= MAX_BYTES and std.unicode.utf8ValidateSlice(name) and std.mem.indexOfAny(u8, name, "/\\\x00") == null);
        _ = try media_types.computed(arena.allocator(), text.items, text.items, random.boolean());
        var headers = [_]@import("types.zig").KeyValue{.{ .key = "Content-Range", .value = text.items }};
        _ = requests.ContentRange.read(&.{ .headers = &headers });
    }
}
