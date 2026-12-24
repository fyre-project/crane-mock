//! The data of a form, and the three ways to write it (HTML, sections 4.10.22.4 to 4.10.22.8). Everything here belongs to
//! an arena.
const std = @import("std");
const Allocator = std.mem.Allocator;
const TextEncoding = @import("text_encodings.zig").TextEncoding;

/// A file that the user has chosen (client-spec 8.2)
pub const File = struct {
    /// What the client knows it by
    id: []const u8 = "",
    name: []const u8 = "",
    media_type: []const u8 = "",
    size: u64 = 0,
    /// Only while the form is sent
    content: []const u8 = "",
};

pub const Entry = struct {
    name: []const u8,
    value: union(enum) { text: []const u8, file: File },
    /// The value is a password, or was in a control that hides it.
    is_secret: bool = false,
};

/// The `enctype` of a form
pub const Format = enum {
    urlencoded,
    multipart,
    plain,

    pub fn read(text: []const u8) ?Format {
        for ([_]Format{ .urlencoded, .multipart, .plain }) |format| {
            if (std.ascii.eqlIgnoreCase(text, format.mediaType())) return format;
        }
        return null;
    }

    pub fn mediaType(self: Format) []const u8 {
        return switch (self) {
            .urlencoded => "application/x-www-form-urlencoded",
            .multipart => "multipart/form-data",
            .plain => "text/plain",
        };
    }
};

/// `a=1&b=2`, for an address or a body
pub fn writeURLEncoded(arena: Allocator, entries: []const Entry, encoding: TextEncoding) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (entries, 0..) |entry, i| {
        if (i > 0) try out.append(arena, '&');
        try percentEncode(arena, &out, try encoding.encode(arena, try withLineBreaks(arena, entry.name)));
        try out.append(arena, '=');
        try percentEncode(arena, &out, try encoding.encode(arena, try textOf(arena, entry)));
    }
    return out.items;
}

/// How a text stands in `writeURLEncoded`
pub fn urlEncoded(arena: Allocator, text: []const u8, encoding: TextEncoding) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try percentEncode(arena, &out, try encoding.encode(arena, try withLineBreaks(arena, text)));
    return out.items;
}

pub fn writePlain(arena: Allocator, entries: []const Entry, encoding: TextEncoding) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (entries) |entry| {
        try out.print(arena, "{s}={s}\r\n", .{ try withLineBreaks(arena, entry.name), try textOf(arena, entry) });
    }
    return encoding.encode(arena, out.items);
}

pub const Multipart = struct { body: []const u8, boundary: []const u8 };

/// `seed` makes the boundary a different one each time.
pub fn writeMultipart(arena: Allocator, entries: []const Entry, encoding: TextEncoding, seed: u64) Allocator.Error!Multipart {
    var random = std.Random.DefaultPrng.init(seed);
    while (true) {
        const boundary = try std.fmt.allocPrint(arena, "----FyreFormBoundary{x:0>16}", .{random.next()});
        var out: std.ArrayList(u8) = .empty;
        for (entries) |entry| {
            const name = try quoted(arena, try encoding.encode(arena, try withLineBreaks(arena, entry.name)));
            try out.print(arena, "--{s}\r\nContent-Disposition: form-data; name=\"{s}\"", .{ boundary, name });
            switch (entry.value) {
                .text => |text| try out.print(arena, "\r\n\r\n{s}\r\n", .{try encoding.encode(arena, try withLineBreaks(arena, text))}),
                .file => |file| try out.print(arena, "; filename=\"{s}\"\r\nContent-Type: {s}\r\n\r\n{s}\r\n", .{
                    try quoted(arena, try encoding.encode(arena, file.name)),
                    if (file.media_type.len > 0) file.media_type else "application/octet-stream",
                    file.content,
                }),
            }
        }
        try out.print(arena, "--{s}--\r\n", .{boundary});
        // Nobody can end a part early, also not with a file that has exactly this text in it.
        if (std.mem.count(u8, out.items, boundary) == entries.len + 1) return .{ .body = out.items, .boundary = boundary };
    }
}

/// Only `multipart/form-data` sends what is in a file. The others send its name.
fn textOf(arena: Allocator, entry: Entry) Allocator.Error![]const u8 {
    return switch (entry.value) {
        .text => |text| withLineBreaks(arena, text),
        .file => |file| withLineBreaks(arena, file.name),
    };
}

/// Each line break becomes `\r\n`.
fn withLineBreaks(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfAny(u8, text, "\r\n") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    for (text, 0..) |sign, i| {
        if (sign == '\n' and i > 0 and text[i - 1] == '\r') continue;
        if (sign == '\r' or sign == '\n') try out.appendSlice(arena, "\r\n") else try out.append(arena, sign);
    }
    return out.items;
}

fn quoted(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name) |sign| switch (sign) {
        '\n', '\r', '"' => try out.print(arena, "%{X:0>2}", .{sign}),
        else => try out.append(arena, sign),
    };
    return out.items;
}

fn percentEncode(arena: Allocator, out: *std.ArrayList(u8), bytes: []const u8) Allocator.Error!void {
    for (bytes) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '*', '-', '.', '_' => try out.append(arena, byte),
        ' ' => try out.append(arena, '+'),
        else => try out.print(arena, "%{X:0>2}", .{byte}),
    };
}

test "the data of a form is written in three ways" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const entries = [_]Entry{
        .{ .name = "a b", .value = .{ .text = "1&2=ü*-._~" } },
        .{ .name = "x\ny\"", .value = .{ .text = "\rA\r\nB\n" } },
        .{ .name = "file", .value = .{ .file = .{ .name = "a \"b\"\n.txt", .media_type = "text/plain", .content = "c\nd" } } },
        .{ .name = "none", .value = .{ .file = .{} } },
    };
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "a+b=1%262%3D%C3%BC*-._%7E&x%0D%0Ay%22=%0D%0AA%0D%0AB%0D%0A&file=a+%22b%22%0D%0A.txt&none=",
        try writeURLEncoded(a, &entries, .utf_8),
    );
    try std.testing.expectEqualStrings("a+b=1%262%3D%FC*-._%7E", try writeURLEncoded(a, entries[0..1], .windows_1252));
    try std.testing.expectEqualStrings("", try writeURLEncoded(a, &.{}, .utf_8));
    try std.testing.expectEqualStrings(
        "a b=1&2=\xFC*-._~\r\nx\r\ny\"=\r\nA\r\nB\r\n\r\nfile=a \"b\"\r\n.txt\r\nnone=\r\n",
        try writePlain(a, &entries, .windows_1252),
    );

    const parts = try writeMultipart(a, &entries, .utf_8, 1);
    const expected = "--%Content-Disposition: form-data; name=\"a b\"%%1&2=ü*-._~%" ++
        "--%Content-Disposition: form-data; name=\"x!0D!0Ay!22\"%%%A%B%%" ++
        "--%Content-Disposition: form-data; name=\"file\"; filename=\"a !22b!22!0A.txt\"%Content-Type: text/plain%%c\nd%" ++
        "--%Content-Disposition: form-data; name=\"none\"; filename=\"\"%Content-Type: application/octet-stream%%%----%";
    var body = try std.mem.replaceOwned(u8, a, parts.body, "%", "!");
    body = try std.mem.replaceOwned(u8, a, body, parts.boundary, "");
    try std.testing.expectEqualStrings(expected, try std.mem.replaceOwned(u8, a, body, "\r\n", "%"));

    // Without data, only the end is there.
    const empty = try writeMultipart(a, &.{}, .utf_8, 1);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "--{s}--\r\n", .{parts.boundary}), empty.body);
    // A text that has the boundary in it gets another one.
    const text = Entry{ .name = "a", .value = .{ .text = parts.boundary } };
    try std.testing.expect(!std.mem.eql(u8, parts.boundary, (try writeMultipart(a, &.{text}, .utf_8, 1)).boundary));
}
