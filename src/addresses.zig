//! Addresses of stylesheets and fonts, resolved with the WHATWG URL algorithm
//! (https://url.spec.whatwg.org/). Only `http`, `https` and `data` are known here, because no other
//! scheme is ever allowed. A host name with letters outside of ASCII stays as it is.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Scheme = enum { http, https };

const Url = struct {
    scheme: Scheme,
    /// `user:password@`, or empty.
    credentials: []const u8 = "",
    /// Empty if the base is only a path, which the mock allows for a page.
    host: []const u8,
    port: ?u16 = null,
    path: []const u8,
    query: ?[]const u8 = null,
    fragment: ?[]const u8 = null,

    fn write(self: Url, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        if (self.host.len > 0) {
            try out.print(allocator, "{t}://{s}{s}", .{ self.scheme, self.credentials, self.host });
            if (self.port) |port| try out.print(allocator, ":{d}", .{port});
        } else if (std.mem.startsWith(u8, self.path, "//")) {
            // Otherwise the path would look like a host.
            try out.appendSlice(allocator, "/.");
        }
        try out.appendSlice(allocator, self.path);
        if (self.query) |query| try out.print(allocator, "?{s}", .{query});
        if (self.fragment) |fragment| try out.print(allocator, "#{s}", .{fragment});
        return out.toOwnedSlice(allocator);
    }

    fn isOnThisComputer(self: Url) bool {
        // An IPv4 address is always written with four numbers here.
        const is_ipv4 = std.mem.indexOfNone(u8, self.host, "0123456789.") == null;
        return std.mem.eql(u8, self.host, "localhost") or
            std.mem.endsWith(u8, self.host, ".localhost") or
            (is_ipv4 and std.mem.startsWith(u8, self.host, "127.")) or
            std.mem.eql(u8, self.host, "[::1]");
    }
};

/// Resolves the address of a stylesheet, or of a font if `allow_font_data` is true, against the page
/// or stylesheet that it is written in (VSS 2.3). Returns null if the address is not allowed:
/// only `https` is, `http` if the base comes from `http` on this computer, and `data:font/*` for a font.
/// The caller owns the result.
pub fn resolveAllowed(
    allocator: Allocator,
    raw: []const u8,
    raw_base: ?[]const u8,
    allow_font_data: bool,
) Allocator.Error!?[]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const text = try clean(aa, raw);
    if (text.len == 0) return null;
    if (splitScheme(text)) |parts| {
        if (std.ascii.eqlIgnoreCase(parts.scheme, "data")) {
            if (!allow_font_data or !isFontData(parts.rest)) return null;
            return try std.fmt.allocPrint(allocator, "data:{s}", .{try percentEncode(aa, parts.rest, "")});
        }
    }

    const base = try parseBase(aa, raw_base);
    const url = (try parse(aa, text, base)) orelse return null;
    if (url.scheme == .http) {
        const page = base orelse return null;
        if (page.scheme != .http or !page.isOnThisComputer()) return null;
    }
    return try url.write(allocator);
}

/// Writes an address without a base in its usual form, or returns null if it has none.
/// The caller owns the result.
pub fn normalize(allocator: Allocator, raw: []const u8) Allocator.Error!?[]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const url = (try parseBase(arena.allocator(), raw)) orelse return null;
    return try url.write(allocator);
}

fn parseBase(aa: Allocator, raw_base: ?[]const u8) Allocator.Error!?Url {
    const no_site = Url{ .scheme = .https, .host = "", .path = "/" };
    const text = try clean(aa, raw_base orelse return no_site);
    return if (text.len == 0) no_site else parse(aa, text, no_site);
}

/// Without the white space around it, and without tabs and line breaks anywhere.
fn clean(aa: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var start: usize = 0;
    var end = raw.len;
    while (start < end and raw[start] <= ' ') start += 1;
    while (end > start and raw[end - 1] <= ' ') end -= 1;

    const out = try aa.alloc(u8, end - start);
    var len: usize = 0;
    for (raw[start..end]) |b| {
        if (b == '\t' or b == '\n' or b == '\r') continue;
        out[len] = b;
        len += 1;
    }
    return out[0..len];
}

const SchemeParts = struct { scheme: []const u8, rest: []const u8 };

fn splitScheme(text: []const u8) ?SchemeParts {
    if (text.len == 0 or !std.ascii.isAlphabetic(text[0])) return null;
    for (text, 0..) |b, i| {
        if (b == ':') return .{ .scheme = text[0..i], .rest = text[i + 1 ..] };
        if (!std.ascii.isAlphanumeric(b) and b != '+' and b != '-' and b != '.') return null;
    }
    return null;
}

fn isSlash(b: u8) bool {
    return b == '/' or b == '\\';
}

/// Returns null for an address that is not valid, or that has another scheme than `http` and `https`.
fn parse(aa: Allocator, text: []const u8, base: ?Url) Allocator.Error!?Url {
    var scheme = if (base) |b| b.scheme else Scheme.https;
    var rest = text;
    var is_relative = true;
    if (splitScheme(text)) |parts| {
        scheme = if (std.ascii.eqlIgnoreCase(parts.scheme, "https"))
            .https
        else if (std.ascii.eqlIgnoreCase(parts.scheme, "http"))
            .http
        else
            return null;
        rest = parts.rest;
        is_relative = base != null and base.?.scheme == scheme;
    }

    const has_authority = rest.len >= 2 and isSlash(rest[0]) and isSlash(rest[1]);
    if (!is_relative or has_authority) {
        while (rest.len > 0 and isSlash(rest[0])) rest = rest[1..];
        const end = std.mem.indexOfAny(u8, rest, "/\\?#") orelse rest.len;
        var url = (try parseAuthority(aa, scheme, rest[0..end])) orelse return null;
        try parsePath(aa, rest[end..], &url);
        return url;
    }

    var url = base orelse return null;
    try parsePath(aa, rest, &url);
    return url;
}

fn parseAuthority(aa: Allocator, scheme: Scheme, authority: []const u8) Allocator.Error!?Url {
    var url = Url{ .scheme = scheme, .host = "", .path = "/" };
    var site = authority;
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        site = authority[at + 1 ..];
        const colon = std.mem.indexOfScalar(u8, authority[0..at], ':') orelse at;
        const reserved = " \"#<>?^`{}/:;=@[\\]|";
        const user = try percentEncode(aa, authority[0..colon], reserved);
        const password = try percentEncode(aa, authority[@min(colon + 1, at)..at], reserved);
        if (password.len > 0) {
            url.credentials = try std.fmt.allocPrint(aa, "{s}:{s}@", .{ user, password });
        } else if (user.len > 0) {
            url.credentials = try std.fmt.allocPrint(aa, "{s}@", .{user});
        }
    }

    const host_end = if (std.mem.startsWith(u8, site, "["))
        (std.mem.indexOfScalar(u8, site, ']') orelse return null) + 1
    else
        std.mem.indexOfScalar(u8, site, ':') orelse site.len;
    url.host = (try parseHost(aa, site[0..host_end])) orelse return null;

    const port = site[host_end..];
    if (port.len > 1) {
        for (port[1..]) |b| if (!std.ascii.isDigit(b)) return null;
        const number = std.fmt.parseInt(u16, port[1..], 10) catch return null;
        const default: u16 = if (scheme == .https) 443 else 80;
        if (number != default) url.port = number;
    }
    if (port.len > 0 and port[0] != ':') return null;
    return url;
}

fn parseHost(aa: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.startsWith(u8, raw, "[")) {
        const pieces = parseIpv6(raw[1 .. raw.len - 1]) orelse return null;
        return try writeIpv6(aa, pieces);
    }

    const host = std.Uri.percentDecodeInPlace(try aa.dupe(u8, raw));
    if (host.len == 0 or !std.unicode.utf8ValidateSlice(host)) return null;
    for (host) |*b| {
        if (b.* <= ' ' or b.* == 0x7F or std.mem.indexOfScalar(u8, "#/:<>?@[\\]^|%", b.*) != null) return null;
        b.* = std.ascii.toLower(b.*);
    }

    const labels = if (std.mem.endsWith(u8, host, ".")) host[0 .. host.len - 1] else host;
    const last = if (std.mem.lastIndexOfScalar(u8, labels, '.')) |dot| labels[dot + 1 ..] else labels;
    const is_number = last.len > 0 and
        (std.mem.indexOfNone(u8, last, "0123456789") == null or parseIpv4Number(last) != null);
    if (!is_number) return host;

    const address = parseIpv4(labels) orelse return null;
    return try std.fmt.allocPrint(aa, "{d}.{d}.{d}.{d}", .{
        address >> 24, address >> 16 & 0xFF, address >> 8 & 0xFF, address & 0xFF,
    });
}

/// `127.0.0.1`, and the short, octal and hexadecimal forms of it such as `0x7f.1`.
fn parseIpv4(text: []const u8) ?u32 {
    var address: u64 = 0;
    var count: u6 = 0;
    var parts = std.mem.splitScalar(u8, text, '.');
    while (parts.next()) |part| {
        const number = parseIpv4Number(part) orelse return null;
        count += 1;
        if (count > 4) return null;
        if (parts.peek() == null) {
            // The last number fills all bytes that are left.
            const bits = 8 * (5 - count);
            return if (number >> bits == 0) @intCast(address << bits | number) else null;
        }
        if (number > 0xFF) return null;
        address = address << 8 | number;
    }
    return null;
}

fn parseIpv4Number(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    const is_hex = text.len >= 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X');
    const base: u8 = if (is_hex) 16 else if (text.len >= 2 and text[0] == '0') 8 else 10;
    const digits = if (is_hex) text[2..] else text;
    var number: u64 = 0;
    for (digits) |b| {
        const digit = std.fmt.charToDigit(b, base) catch return null;
        // A larger number is not valid anyway.
        number = @min(number * base + digit, 1 << 40);
    }
    return number;
}

fn parseIpv6(text: []const u8) ?[8]u16 {
    var pieces: [8]u16 = @splat(0);
    const gap = std.mem.indexOf(u8, text, "::") orelse {
        return if (parsePieces(text, &pieces) == 8) pieces else null;
    };
    const before = parsePieces(text[0..gap], &pieces) orelse return null;
    var tail: [8]u16 = undefined;
    const after = parsePieces(text[gap + 2 ..], &tail) orelse return null;
    if (before + after > 7) return null;
    @memcpy(pieces[8 - after ..], tail[0..after]);
    return pieces;
}

/// Returns how many pieces `text` has.
fn parsePieces(text: []const u8, out: *[8]u16) ?usize {
    if (text.len == 0) return 0;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, text, ':');
    while (parts.next()) |part| {
        if (parts.peek() == null and std.mem.indexOfScalar(u8, part, '.') != null) {
            if (count > 6 or std.mem.count(u8, part, ".") != 3) return null;
            if (std.mem.indexOfNone(u8, part, "0123456789.") != null) return null;
            const address = parseIpv4(part) orelse return null;
            out[count] = @intCast(address >> 16);
            out[count + 1] = @truncate(address);
            return count + 2;
        }
        if (count == 8 or part.len == 0 or part.len > 4) return null;
        if (std.mem.indexOfNone(u8, part, "0123456789abcdefABCDEF") != null) return null;
        out[count] = std.fmt.parseInt(u16, part, 16) catch return null;
        count += 1;
    }
    return count;
}

fn writeIpv6(aa: Allocator, pieces: [8]u16) Allocator.Error![]const u8 {
    // The first of the longest runs of zeros becomes `::`.
    var gap_start: usize = 8;
    var gap_len: usize = 1;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const start = i;
        while (i < 8 and pieces[i] == 0) i += 1;
        if (i - start > gap_len) {
            gap_start = start;
            gap_len = i - start;
        }
    }

    var out: std.ArrayList(u8) = .empty;
    try out.append(aa, '[');
    i = 0;
    while (i < 8) {
        if (i == gap_start) {
            try out.appendSlice(aa, "::");
            i += gap_len;
            continue;
        }
        if (i > 0 and i != gap_start + gap_len) try out.append(aa, ':');
        try out.print(aa, "{x}", .{pieces[i]});
        i += 1;
    }
    try out.append(aa, ']');
    return out.items;
}

/// Reads path, query and fragment from `text`, relative to the ones that `url` has.
fn parsePath(aa: Allocator, text: []const u8, url: *Url) Allocator.Error!void {
    var rest = text;
    url.fragment = null;
    if (std.mem.indexOfScalar(u8, rest, '#')) |hash| {
        url.fragment = try percentEncode(aa, rest[hash + 1 ..], " \"<>`");
        rest = rest[0..hash];
    }
    const question = std.mem.indexOfScalar(u8, rest, '?');
    if (question != null or rest.len > 0) url.query = null;
    if (question) |q| {
        url.query = try percentEncode(aa, rest[q + 1 ..], " \"#<>'");
        rest = rest[0..q];
    }
    if (rest.len == 0) return;

    var segments: std.ArrayList([]const u8) = .empty;
    if (isSlash(rest[0])) {
        rest = rest[1..];
    } else {
        // Everything after the first slash and up to the last one.
        const last_slash = std.mem.lastIndexOfScalar(u8, url.path, '/').?;
        if (last_slash > 0) {
            var folders = std.mem.splitScalar(u8, url.path[1..last_slash], '/');
            while (folders.next()) |folder| try segments.append(aa, folder);
        }
    }

    var parts = std.mem.splitAny(u8, rest, "/\\");
    while (parts.next()) |part| {
        const is_last = parts.peek() == null;
        const dots = countDots(part);
        if (dots == 2) _ = segments.pop();
        if (dots == 0) {
            try segments.append(aa, try percentEncode(aa, part, " \"#<>?^`{}"));
        } else if (is_last) {
            try segments.append(aa, "");
        }
    }

    var path: std.ArrayList(u8) = .empty;
    for (segments.items) |segment| {
        try path.append(aa, '/');
        try path.appendSlice(aa, segment);
    }
    url.path = path.items;
}

/// 1 for `.` and 2 for `..`, also if they are written as `%2e`, and 0 for everything else.
fn countDots(segment: []const u8) usize {
    var rest = segment;
    var count: usize = 0;
    while (rest.len > 0) : (count += 1) {
        if (rest[0] == '.') {
            rest = rest[1..];
        } else if (std.ascii.startsWithIgnoreCase(rest, "%2e")) {
            rest = rest[3..];
        } else {
            return 0;
        }
    }
    return if (count <= 2) count else 0;
}

/// Escapes control characters, everything outside of ASCII, and the characters in `reserved`.
fn percentEncode(aa: Allocator, text: []const u8, reserved: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(aa, text.len);
    for (text) |b| {
        if (b < ' ' or b > '~' or std.mem.indexOfScalar(u8, reserved, b) != null) {
            try out.print(aa, "%{X:0>2}", .{b});
        } else {
            try out.append(aa, b);
        }
    }
    return out.items;
}

/// `rest` is what follows `data:`.
fn isFontData(rest: []const u8) bool {
    const comma = std.mem.indexOfScalar(u8, rest, ',') orelse return false;
    const media_type = std.mem.trim(u8, std.mem.sliceTo(rest[0..comma], ';'), " ");
    return media_type.len > "font/".len and std.ascii.startsWithIgnoreCase(media_type, "font/");
}

test "addresses are resolved like in a browser" {
    const page = "https://app.example/shop/orders?page=2#top";
    const cases = [_]struct { raw: []const u8, base: ?[]const u8 = page, expected: ?[]const u8 }{
        .{ .raw = "logo.vss", .expected = "https://app.example/shop/logo.vss" },
        .{ .raw = "../a.vss", .expected = "https://app.example/a.vss" },
        .{ .raw = "../../../a.vss", .expected = "https://app.example/a.vss" },
        .{ .raw = "/x/a/%2e%2E/./b.vss", .expected = "https://app.example/x/b.vss" },
        .{ .raw = "/x/..", .expected = "https://app.example/" },
        .{ .raw = "/a//b/", .expected = "https://app.example/a//b/" },
        .{ .raw = "a..b.vss", .expected = "https://app.example/shop/a..b.vss" },
        .{ .raw = "...", .expected = "https://app.example/shop/..." },
        .{ .raw = "?q=a'b", .expected = "https://app.example/shop/orders?q=a%27b" },
        .{ .raw = "#x", .expected = "https://app.example/shop/orders?page=2#x" },
        .{ .raw = "//cdn.example/a.vss", .expected = "https://cdn.example/a.vss" },
        .{ .raw = "\\\\cdn.example\\a.vss", .expected = "https://cdn.example/a.vss" },
        .{ .raw = " https://cdn.example/\r\na.vss\n", .expected = "https://cdn.example/a.vss" },
        .{ .raw = "HTTPS://CDN.Example:443", .expected = "https://cdn.example/" },
        .{ .raw = "https://cdn.example:8443/a", .expected = "https://cdn.example:8443/a" },
        .{ .raw = "https:a.vss", .expected = "https://app.example/shop/a.vss" },
        .{ .raw = "https:/a.vss", .expected = "https://app.example/a.vss" },
        .{ .raw = "https:a.vss", .base = "http://localhost/", .expected = "https://a.vss/" },
        .{ .raw = "größe 1.vss", .expected = "https://app.example/shop/gr%C3%B6%C3%9Fe%201.vss" },
        .{ .raw = "/a\x00b", .expected = "https://app.example/a%00b" },
        .{ .raw = "https://me:se/cret@app.example/", .expected = null },
        .{ .raw = "https://me:s;t@app.example/", .expected = "https://me:s%3Bt@app.example/" },
        .{ .raw = "https://a@b@app.example/", .expected = "https://a%40b@app.example/" },
        .{ .raw = "https://%41pp.example/", .expected = "https://app.example/" },
        .{ .raw = "https://0x7f.1/a", .expected = "https://127.0.0.1/a" },
        .{ .raw = "https://2130706433/", .expected = "https://127.0.0.1/" },
        .{ .raw = "https://0300.0250.1./", .expected = "https://192.168.0.1/" },
        .{ .raw = "https://[::FFFF:192.168.0.1]/", .expected = "https://[::ffff:c0a8:1]/" },
        .{ .raw = "https://[1:0:0:2:0:0:0:3]:9/", .expected = "https://[1:0:0:2::3]:9/" },
        .{ .raw = "https://[::]/", .expected = "https://[::]/" },
        .{ .raw = "https://[1:2:3:4:5:6:7:0]/", .expected = "https://[1:2:3:4:5:6:7:0]/" },

        .{ .raw = "", .expected = null },
        .{ .raw = " \n ", .expected = null },
        .{ .raw = "https://", .expected = null },
        .{ .raw = "https://a b/", .expected = null },
        .{ .raw = "https://a%00b/", .expected = null },
        .{ .raw = "https://a%zz/", .expected = null },
        .{ .raw = "https://user@/", .expected = null },
        .{ .raw = "https://a:b/", .expected = null },
        .{ .raw = "https://a:65536/", .expected = null },
        .{ .raw = "https://1.2.3.4.5/", .expected = null },
        .{ .raw = "https://1.2.3.256/", .expected = null },
        .{ .raw = "https://a.0x/", .expected = null },
        .{ .raw = "https://99999999999999999999999999/", .expected = null },
        .{ .raw = "https://[::1/", .expected = null },
        .{ .raw = "https://[::1]a/", .expected = null },
        .{ .raw = "https://[1::2::3]/", .expected = null },
        .{ .raw = "https://[:::]/", .expected = null },
        .{ .raw = "https://[1:2:3:4:5:6:7]/", .expected = null },
        .{ .raw = "https://[1:2:3:4:5:6:7:8:9]/", .expected = null },
        .{ .raw = "https://[1:2:3:4:5:6:7:1.2.3.4]/", .expected = null },

        // A page can also be known by its path only.
        .{ .raw = "../a.vss?v=1", .base = "/shop/orders?page=2", .expected = "/a.vss?v=1" },
        .{ .raw = "a.vss", .base = null, .expected = "/a.vss" },
        .{ .raw = "a.vss", .base = "", .expected = "/a.vss" },
        .{ .raw = "//cdn.example/a.vss", .base = "/shop", .expected = "https://cdn.example/a.vss" },
        .{ .raw = "a.vss", .base = "file:///tmp/app.vss", .expected = null },
        .{ .raw = "a.vss", .base = "javascript:alert(1)", .expected = null },
        .{ .raw = "https://app.example/a.vss", .base = "javascript:alert(1)", .expected = "https://app.example/a.vss" },
    };
    const allocator = std.testing.allocator;
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.raw});
        const actual = try resolveAllowed(allocator, case.raw, case.base, false);
        defer if (actual) |text| allocator.free(text);
        try std.testing.expectEqualStrings(case.expected orelse "null", actual orelse "null");
    }
}

test "only https, local http and font data are allowed" {
    const cases = [_]struct { raw: []const u8, base: ?[]const u8 = "https://app.example/", font: bool = false, allowed: bool }{
        .{ .raw = "javascript:alert(1)", .allowed = false },
        .{ .raw = " java\nscript:alert(1)", .allowed = false },
        .{ .raw = "vbscript:a", .allowed = false },
        .{ .raw = "intent://a", .allowed = false },
        .{ .raw = "file:///etc/passwd", .allowed = false },
        .{ .raw = "file:///tmp/a.vss", .base = "file:///tmp/b.vss", .allowed = false },
        .{ .raw = "http://cdn.example/a.vss", .allowed = false },
        .{ .raw = "http://cdn.example/a.vss", .base = null, .allowed = false },
        .{ .raw = "a.vss", .base = "http://app.example/", .allowed = false },
        .{ .raw = "a.vss", .base = "http://localhost.evil.example/", .allowed = false },
        .{ .raw = "a.vss", .base = "http://127.evil.example/", .allowed = false },
        .{ .raw = "a.vss", .base = "http://127.0.0.1.evil.example/", .allowed = false },
        .{ .raw = "http://cdn.example/a.vss", .base = "https://localhost/", .allowed = false },
        .{ .raw = "a.vss", .base = "http://localhost:4000/", .allowed = true },
        .{ .raw = "http://cdn.example/a.vss", .base = "http://127.1:4000/", .allowed = true },
        .{ .raw = "a.vss", .base = "http://app.localhost/", .allowed = true },
        .{ .raw = "a.vss", .base = "http://[::1]:4000/", .allowed = true },
        .{ .raw = "data:font/ttf;base64,AA==", .allowed = false },
        .{ .raw = "data:font/ttf;base64,AA==", .font = true, .allowed = true },
        .{ .raw = "DATA:Font/woff2,", .font = true, .allowed = true },
        .{ .raw = "data:font/,", .font = true, .allowed = false },
        .{ .raw = "data:font/ttf", .font = true, .allowed = false },
        .{ .raw = "data:image/png;base64,AA==", .font = true, .allowed = false },
        .{ .raw = "data:text/html,<b>", .font = true, .allowed = false },
    };
    const allocator = std.testing.allocator;
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.raw});
        const actual = try resolveAllowed(allocator, case.raw, case.base, case.font);
        defer if (actual) |text| allocator.free(text);
        try std.testing.expectEqual(case.allowed, actual != null);
    }
}

test "addresses are safe with any bytes and without memory" {
    var prng = std.Random.DefaultPrng.init(1);
    const alphabet = "htps:/\\.%2e[]@?#0xaf \x00\xc3";
    for (0..20_000) |_| {
        var buf: [24]u8 = undefined;
        const text = buf[0..prng.random().uintLessThan(usize, buf.len + 1)];
        for (text) |*b| b.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        for ([_]?[]const u8{ null, text, "https://a.example/b/c" }) |base| {
            const first = (try resolveAllowed(std.testing.allocator, text, base, true)) orelse continue;
            defer std.testing.allocator.free(first);
            const again = (try normalize(std.testing.allocator, first)) orelse continue;
            defer std.testing.allocator.free(again);
            try std.testing.expectEqualStrings(first, again);
        }
    }

    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: Allocator) !void {
            const url = (try resolveAllowed(allocator, "//u:p@[::1]:1/ä/../b?c#d", "https://a.example/", true)).?;
            defer allocator.free(url);
        }
    }.run, .{});
}
