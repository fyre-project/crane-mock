//! What kind of content an answer has (https://mimesniff.spec.whatwg.org/). This engine only stands in for a real one, so it does
//! not know an MP3 file without a tag.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// How many bytes can say what a content is
pub const HEADER_BYTES: usize = 1445;
/// A longer type says nothing to anybody.
const MAX_BYTES: usize = 255;
pub const UNKNOWN = "application/octet-stream";

/// The computed type of an answer, without parameters. `header` is what the server says, and `content` are the first bytes.
/// `is_final` says that the engine must not look at the content if the server names a type (`X-Content-Type-Options`).
pub fn computed(arena: Allocator, header: []const u8, content: []const u8, is_final: bool) Allocator.Error![]const u8 {
    const start = content[0..@min(content.len, HEADER_BYTES)];
    const supplied = try essence(arena, header) orelse return identify(start, !is_final);
    if (isHTML(supplied) or isXML(supplied)) return supplied;
    for ([_][]const u8{ "unknown/unknown", "application/unknown", "*/*" }) |unknown| {
        if (std.mem.eql(u8, supplied, unknown)) return identify(start, !is_final);
    }
    if (is_final) return supplied;
    // Some servers send these for everything that they do not know.
    for ([_][]const u8{ "text/plain", "text/plain; charset=ISO-8859-1", "text/plain; charset=iso-8859-1", "text/plain; charset=UTF-8" }) |usual| {
        if (std.mem.eql(u8, header, usual)) return if (isText(start)) "text/plain" else UNKNOWN;
    }
    const found = if (std.mem.startsWith(u8, supplied, "image/"))
        find(&images, start)
    else if (std.mem.startsWith(u8, supplied, "audio/") or std.mem.startsWith(u8, supplied, "video/") or std.mem.eql(u8, supplied, "application/ogg"))
        findMedia(start)
    else
        null;
    return found orelse supplied;
}

/// The type in a header, in lower case and without parameters. Null if there is none that is valid. The last one counts.
pub fn essence(arena: Allocator, header: []const u8) Allocator.Error!?[]const u8 {
    var found: ?[]const u8 = null;
    var is_quoted = false;
    var start: usize = 0;
    for (0..header.len + 1) |i| {
        if (i < header.len) {
            if (header[i] == '"') is_quoted = !is_quoted;
            if (is_quoted or header[i] != ',') continue;
        }
        const part = std.mem.trim(u8, header[start..i], " \t\r\n");
        start = i + 1;
        const slash = std.mem.indexOfScalar(u8, part, '/') orelse continue;
        const end = std.mem.indexOfScalarPos(u8, part, slash, ';') orelse part.len;
        const written = std.mem.trimEnd(u8, part[0..end], " \t\r\n");
        if (written.len > MAX_BYTES or !isToken(written[0..slash]) or !isToken(written[slash + 1 ..])) continue;
        if (found != null and std.mem.eql(u8, written, "*/*")) continue;
        found = try std.ascii.allocLowerString(arena, written);
    }
    return found;
}

pub fn isToken(text: []const u8) bool {
    for (text) |byte| if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", byte) == null) return false;
    return text.len > 0;
}

pub fn isHTML(media_type: []const u8) bool {
    return std.mem.eql(u8, media_type, "text/html");
}

fn isXML(media_type: []const u8) bool {
    return std.mem.endsWith(u8, media_type, "+xml") or std.mem.eql(u8, media_type, "text/xml") or std.mem.eql(u8, media_type, "application/xml");
}

const Pattern = struct { start: []const u8, media_type: []const u8, at_8: []const u8 = "" };

const images = [_]Pattern{
    .{ .start = "\x00\x00\x01\x00", .media_type = "image/x-icon" },
    .{ .start = "\x00\x00\x02\x00", .media_type = "image/x-icon" },
    .{ .start = "BM", .media_type = "image/bmp" },
    .{ .start = "GIF87a", .media_type = "image/gif" },
    .{ .start = "GIF89a", .media_type = "image/gif" },
    .{ .start = "RIFF", .at_8 = "WEBPVP", .media_type = "image/webp" },
    .{ .start = "\x89PNG\r\n\x1A\n", .media_type = "image/png" },
    .{ .start = "\xFF\xD8\xFF", .media_type = "image/jpeg" },
};

const media = [_]Pattern{
    .{ .start = "FORM", .at_8 = "AIFF", .media_type = "audio/aiff" },
    .{ .start = "ID3", .media_type = "audio/mpeg" },
    .{ .start = "OggS\x00", .media_type = "application/ogg" },
    .{ .start = "MThd\x00\x00\x00\x06", .media_type = "audio/midi" },
    .{ .start = "RIFF", .at_8 = "AVI ", .media_type = "video/avi" },
    .{ .start = "RIFF", .at_8 = "WAVE", .media_type = "audio/wave" },
};

const others = [_]Pattern{
    .{ .start = "%!PS-Adobe-", .media_type = "application/postscript" },
    .{ .start = "\xFE\xFF", .media_type = "text/plain" },
    .{ .start = "\xFF\xFE", .media_type = "text/plain" },
    .{ .start = "\xEF\xBB\xBF", .media_type = "text/plain" },
};

const archives = [_]Pattern{
    .{ .start = "\x1F\x8B\x08", .media_type = "application/x-gzip" },
    .{ .start = "PK\x03\x04", .media_type = "application/zip" },
    .{ .start = "Rar \x1A\x07\x00", .media_type = "application/x-rar-compressed" },
};

fn find(patterns: []const Pattern, content: []const u8) ?[]const u8 {
    return for (patterns) |pattern| {
        if (!std.mem.startsWith(u8, content, pattern.start)) continue;
        if (pattern.at_8.len == 0 or (content.len >= 8 and std.mem.startsWith(u8, content[8..], pattern.at_8))) break pattern.media_type;
    } else null;
}

fn findMedia(content: []const u8) ?[]const u8 {
    return find(&media, content) orelse if (isMP4(content)) "video/mp4" else if (isWebM(content)) "video/webm" else null;
}

fn isMP4(content: []const u8) bool {
    if (content.len < 12) return false;
    const size = std.mem.readInt(u32, content[0..4], .big);
    if (content.len < size or size % 4 != 0 or !std.mem.eql(u8, content[4..8], "ftyp")) return false;
    if (std.mem.eql(u8, content[8..11], "mp4")) return true;
    var i: usize = 16;
    return while (i + 3 <= size) : (i += 4) {
        if (std.mem.eql(u8, content[i..][0..3], "mp4")) break true;
    } else false;
}

fn isWebM(content: []const u8) bool {
    if (!std.mem.startsWith(u8, content, "\x1A\x45\xDF\xA3")) return false;
    const start = std.mem.indexOf(u8, content[0..@min(content.len, 38)], "\x42\x82") orelse return false;
    if (start + 2 >= content.len) return false;
    // The first byte of a number says how long it is.
    const length = @min(@as(usize, @clz(content[start + 2])) + 1, 8);
    const rest = content[@min(start + 2 + length, content.len)..];
    return std.mem.startsWith(u8, std.mem.trimStart(u8, rest, "\x00"), "webm");
}

/// The type of a content of which nobody has said anything
fn identify(content: []const u8, can_be_active: bool) []const u8 {
    if (can_be_active) {
        const text = std.mem.trimStart(u8, content, "\t\n\x0C\r ");
        const tags = [_][]const u8{ "<!DOCTYPE HTML", "<HTML", "<HEAD", "<SCRIPT", "<IFRAME", "<H1", "<DIV", "<FONT", "<TABLE", "<A", "<STYLE", "<TITLE", "<B", "<BODY", "<BR", "<P", "<!--" };
        for (tags) |tag| {
            if (std.ascii.startsWithIgnoreCase(text, tag) and text.len > tag.len and (text[tag.len] == ' ' or text[tag.len] == '>')) return "text/html";
        }
        if (std.mem.startsWith(u8, text, "<?xml")) return "text/xml";
        if (std.mem.startsWith(u8, content, "%PDF-")) return "application/pdf";
    }
    return find(&others, content) orelse find(&images, content) orelse findMedia(content) orelse find(&archives, content) orelse
        if (isText(content)) "text/plain" else UNKNOWN;
}

fn isText(content: []const u8) bool {
    if (find(&others, content)) |media_type| if (std.mem.eql(u8, media_type, "text/plain")) return true;
    return for (content) |byte| switch (byte) {
        0...8, 0x0B, 0x0E...0x1A, 0x1C...0x1F => break false,
        else => {},
    } else true;
}

test "the type that a server names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "text/csv", "text/csv" },
        .{ " Text/SwiftUI+VML ; charset=utf-8", "text/swiftui+vml" },
        .{ "", null },
        .{ "text", null },
        .{ "/csv", null },
        .{ "text/", null },
        .{ "text/c v", null },
        .{ "text/html, application/pdf", "application/pdf" },
        .{ "text/html, */*", "text/html" },
        .{ "text/html, nothing", "text/html" },
        .{ "text/plain; a=\"b, image/png\"", "text/plain" },
        .{ "a/" ++ "b" ** 300, null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqualDeep(case[1], try essence(arena.allocator(), case[0]));
    }
}

test "the type that a content has" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const png, const pdf = .{ "\x89PNG\r\n\x1A\n...", "%PDF-1.7" };
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "", pdf, "application/pdf" },
        .{ "", "  <!doctype html><p>", "text/html" },
        .{ "", "<Table>", "text/html" },
        .{ "", "<vml><body/></vml>", "text/plain" },
        .{ "", "<?xml version=\"1.0\"?><a/>", "text/xml" },
        .{ "", png, "image/png" },
        .{ "", "\xFF\xD8\xFF\xE0", "image/jpeg" },
        .{ "", "RIFF1234WEBPVP8 ", "image/webp" },
        .{ "", "RIFF1234WAVE", "audio/wave" },
        .{ "", "\x00\x00\x00\x18ftypisom\x00\x00\x00\x00mp42mp41", "video/mp4" },
        .{ "", "\x1A\x45\xDF\xA3\x01\x42\x82\x84webm", "video/webm" },
        .{ "", "\x1A\x45\xDF\xA3\x42\x82\x00", UNKNOWN },
        .{ "", "PK\x03\x04", "application/zip" },
        .{ "", "a,b\n1,2", "text/plain" },
        .{ "", "a\x00b", UNKNOWN },
        .{ "", "", "text/plain" },
        .{ "*/*", png, "image/png" },
        .{ "application/pdf", "<html>", "application/pdf" },
        .{ "text/plain", "a\x01", UNKNOWN },
        .{ "text/plain; charset=utf-8", "a\x01", "text/plain" },
        .{ "text/plain", "\xEF\xBB\xBF\x01", "text/plain" },
        .{ "image/gif", png, "image/png" },
        .{ "image/gif", "?", "image/gif" },
        .{ "image/svg+xml", png, "image/svg+xml" },
        .{ "audio/mpeg", "OggS\x00", "application/ogg" },
        .{ "text/html", pdf, "text/html" },
    }) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case[0], case[1] });
        try std.testing.expectEqualStrings(case[2], try computed(arena.allocator(), case[0], case[1], false));
    }
    // The server says that nobody should guess.
    try std.testing.expectEqualStrings("image/gif", try computed(arena.allocator(), "image/gif", png, true));
    try std.testing.expectEqualStrings("text/plain", try computed(arena.allocator(), "text/plain", "\x01", true));
    try std.testing.expectEqualStrings("text/plain", try computed(arena.allocator(), "", "<html>", true));
    try std.testing.expectEqualStrings("image/png", try computed(arena.allocator(), "", png, true));
}
