//! Addresses, read with the WHATWG URL algorithm (https://url.spec.whatwg.org/).
//!
//! Two things are missing, because this engine only stands in for a real one. In a `file:` address, a drive letter
//! of Windows is an ordinary folder. And a host name can only have the letters of `host_names.zig`: an address with
//! others is not valid.

const std = @import("std");
const Allocator = std.mem.Allocator;
const host_names = @import("host_names.zig");
const media_types = @import("media_types.zig");

pub const Url = struct {
    /// In lower case.
    scheme: []const u8,
    /// `user:password@`, or empty.
    credentials: []const u8 = "",
    /// Null if there is none, as in `mailto:ada@app.example`. A website always has one, unless the base of an
    /// address is only a path, which the mock allows for a page.
    host: ?[]const u8 = null,
    /// Null if it is the usual one of the scheme.
    port: ?u16 = null,
    /// If it is opaque, everything after the scheme. Otherwise it starts with a slash, or is empty.
    path: []const u8,
    has_opaque_path: bool = false,
    query: ?[]const u8 = null,
    fragment: ?[]const u8 = null,

    pub fn write(self: Url, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        const is_path_only = self.host == null and isWebsite(self.scheme);
        if (!is_path_only) try out.print(allocator, "{s}:", .{self.scheme});
        if (self.host) |host| {
            try out.print(allocator, "//{s}{s}", .{ self.credentials, host });
            if (self.port) |port| try out.print(allocator, ":{d}", .{port});
        } else if (!self.has_opaque_path and std.mem.startsWith(u8, self.path, "//")) {
            // Otherwise the path would look like a host.
            try out.appendSlice(allocator, "/.");
        }
        try out.appendSlice(allocator, self.path);
        if (self.query) |query| try out.print(allocator, "?{s}", .{query});
        if (self.fragment) |fragment| try out.print(allocator, "#{s}", .{fragment});
        return out.toOwnedSlice(allocator);
    }

    pub fn isOnThisComputer(self: Url) bool {
        const host = self.host orelse return false;
        // An IPv4 address is always written with four numbers here.
        const is_ipv4 = std.mem.indexOfNone(u8, host, "0123456789.") == null;
        return std.mem.eql(u8, host, "localhost") or
            std.mem.endsWith(u8, host, ".localhost") or
            (is_ipv4 and std.mem.startsWith(u8, host, "127.")) or
            std.mem.eql(u8, host, "[::1]");
    }

    /// From far away to very near, as the address says it. Nobody asks here where a name leads.
    pub const Place = enum { internet, network_of_the_user, computer_of_the_user };

    pub fn place(self: Url) Place {
        const host = self.host orelse return .internet;
        const name = if (std.mem.endsWith(u8, host, ".")) host[0 .. host.len - 1] else host;
        if (std.mem.eql(u8, name, "localhost") or std.mem.endsWith(u8, name, ".localhost")) return .computer_of_the_user;
        if (std.mem.startsWith(u8, host, "[")) {
            const pieces = parseIpv6(host[1 .. host.len - 1]) orelse return .internet;
            // An IPv4 address in the form of an IPv6 address
            if (std.mem.allEqual(u16, pieces[0..5], 0) and pieces[5] == 0xFFFF) return placeOf(pieces[6]);
            if (std.mem.allEqual(u16, pieces[0..7], 0) and pieces[7] <= 1) return .computer_of_the_user;
            const is_local = pieces[0] & 0xFE00 == 0xFC00 or pieces[0] & 0xFFC0 == 0xFE80;
            return if (is_local) .network_of_the_user else .internet;
        }
        if (std.mem.indexOfNone(u8, name, "0123456789.") != null) return .internet;
        const address = parseIpv4(name) orelse return .internet;
        return placeOf(@intCast(address >> 16));
    }

    /// `start` is the first half of an IPv4 address.
    fn placeOf(start: u16) Place {
        return switch (start >> 8) {
            0, 127 => .computer_of_the_user,
            10 => .network_of_the_user,
            else => switch (start) {
                0xA9FE, 0xAC10...0xAC1F, 0xC0A8 => .network_of_the_user,
                else => .internet,
            },
        };
    }

    /// Scheme, host and port
    pub fn hasOriginOf(self: Url, other: Url) bool {
        const has_same_host = if (self.host) |host| std.mem.eql(u8, host, other.host orelse return false) else other.host == null;
        return has_same_host and std.mem.eql(u8, self.scheme, other.scheme) and self.port == other.port;
    }
};

/// Resolves an address against the document that it is written in, or returns null if it is not valid. Without a
/// valid base, only a full address has a result. Everything is allocated with `arena`.
pub fn resolve(arena: Allocator, raw: []const u8, raw_base: []const u8) Allocator.Error!?Url {
    return parse(arena, try clean(arena, raw), try parse(arena, try clean(arena, raw_base), null));
}

/// The same for a page that can be known by its path only.
pub fn resolveOnPage(arena: Allocator, raw: []const u8, raw_page: []const u8) Allocator.Error!?Url {
    return parse(arena, try clean(arena, raw), try parseBase(arena, raw_page));
}

/// The same for one of many addresses in the same document. `base` is null if its address is not known.
pub fn resolveFrom(arena: Allocator, raw: []const u8, base: ?Url) Allocator.Error!?Url {
    return parse(arena, try clean(arena, raw), base);
}

/// Resolves an address against a page of which only the scheme is known. The result has no host if it stays on the
/// site of the page.
pub fn resolveOnUnknownSite(arena: Allocator, raw: []const u8, scheme: []const u8) Allocator.Error!?Url {
    return parse(arena, try clean(arena, raw), .{ .scheme = scheme, .path = "/" });
}

/// Resolves the address of a stylesheet, or of a font if `allow_font_data` is true, against the page
/// or stylesheet that it is written in (VSS 2.3). Returns null if the address is not allowed:
/// only `https` is, `http` if the base comes from `http` on this computer, and `data:font/*` for a font.
/// None of them can have a user name or a password (client-spec 5.3).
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
    const base = try parseBase(aa, raw_base);
    const url = (try parse(aa, text, base)) orelse return null;
    if (url.credentials.len > 0) return null;
    if (std.mem.eql(u8, url.scheme, "data")) {
        if (!allow_font_data or !isFontData(url.path)) return null;
    } else if (std.mem.eql(u8, url.scheme, "http")) {
        const page = base orelse return null;
        if (!std.mem.eql(u8, page.scheme, "http") or !page.isOnThisComputer()) return null;
    } else if (!std.mem.eql(u8, url.scheme, "https")) {
        return null;
    }
    return try url.write(allocator);
}

/// What the console says about an address that `resolveAllowed` has refused. It never shows a password. `what` is for example
/// `@import URL`. The caller owns the result.
pub fn explainRefusal(allocator: Allocator, what: []const u8, raw: []const u8, raw_base: ?[]const u8) Allocator.Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    if (try parse(aa, try clean(aa, raw), try parseBase(aa, raw_base))) |found| if (found.credentials.len > 0) {
        var url = found;
        url.credentials = "";
        return std.fmt.allocPrint(allocator, "Rejected {s} '{s}', because it has a user name or a password.", .{ what, try url.write(aa) });
    };
    return std.fmt.allocPrint(allocator, "Rejected unsafe or invalid {s} '{s}'.", .{ what, raw });
}

/// The full address of a font, or null if it is not valid. The page can be known by its path only. The client decides whether it
/// is allowed.
/// The caller owns the result.
pub fn resolveFont(allocator: Allocator, raw: []const u8, raw_page: ?[]const u8) Allocator.Error!?[]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const url = (try parse(aa, try clean(aa, raw), try parseBase(aa, raw_page))) orelse return null;
    return try url.write(allocator);
}

/// What is in a `data:` address
pub const Data = struct { media_type: []const u8, bytes: []const u8 };

/// Reads a `data:` address (https://fetch.spec.whatwg.org/#data-url-processor), or returns null if it is not valid.
pub fn readData(arena: Allocator, url: Url) Allocator.Error!?Data {
    const all = try std.mem.concat(arena, u8, &.{ url.path, if (url.query != null) "?" else "", url.query orelse "" });
    const comma = std.mem.indexOfScalar(u8, all, ',') orelse return null;
    var written = std.mem.trim(u8, all[0..comma], &std.ascii.whitespace);
    var bytes: []const u8 = std.Uri.percentDecodeInPlace(all[comma + 1 ..]);
    if (std.ascii.endsWithIgnoreCase(written, "base64")) {
        const rest = std.mem.trimEnd(u8, written[0 .. written.len - "base64".len], " ");
        if (std.mem.endsWith(u8, rest, ";")) {
            written = rest[0 .. rest.len - 1];
            bytes = try decodeBase64(arena, bytes) orelse return null;
        }
    }
    return .{ .media_type = try media_types.essence(arena, written) orelse "text/plain", .bytes = bytes };
}

/// As `atob` does it (https://infra.spec.whatwg.org/#forgiving-base64-decode)
fn decodeBase64(arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len / 4 * 3 + 3);
    var end: usize = 0;
    var bits: u24 = 0;
    var count: usize = 0;
    for (text) |byte| {
        if (std.ascii.isWhitespace(byte) and byte != '\x0B') continue;
        if (byte == '=') {
            end += 1;
            continue;
        }
        const value: u6 = switch (byte) {
            'A'...'Z' => @intCast(byte - 'A'),
            'a'...'z' => @intCast(byte - 'a' + 26),
            '0'...'9' => @intCast(byte - '0' + 52),
            '+' => 62,
            '/' => 63,
            else => return null,
        };
        if (end > 0) return null;
        bits = bits << 6 | value;
        count += 1;
        if (count % 4 == 0) out.appendSliceAssumeCapacity(&.{ @truncate(bits >> 16), @truncate(bits >> 8), @truncate(bits) });
    }
    if (end > 0 and (end > 2 or (count + end) % 4 != 0)) return null;
    switch (count % 4) {
        0 => {},
        1 => return null,
        2 => out.appendAssumeCapacity(@truncate(bits >> 4)),
        3 => out.appendSliceAssumeCapacity(&.{ @truncate(bits >> 10), @truncate(bits >> 2) }),
        else => unreachable,
    }
    return out.items;
}

/// Whether an address has a user name or a password. Nobody may follow one that has (client-spec 5.3).
pub fn hasCredentials(allocator: Allocator, address: []const u8) Allocator.Error!bool {
    if (std.mem.indexOfScalar(u8, address, '@') == null) return false;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const url = (try parseBase(arena.allocator(), address)) orelse return false;
    return url.credentials.len > 0;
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
    const no_site = Url{ .scheme = "https", .path = "/" };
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

/// The schemes whose addresses always have a host, with their usual ports.
const website_ports = std.StaticStringMap(u16).initComptime(.{
    .{ "https", 443 },
    .{ "http", 80 },
    .{ "wss", 443 },
    .{ "ws", 80 },
    .{ "ftp", 21 },
});

fn isWebsite(scheme: []const u8) bool {
    return website_ports.has(scheme);
}

/// In these addresses, a backslash is a slash. The standard calls their schemes special.
fn isSpecial(scheme: []const u8) bool {
    return isWebsite(scheme) or std.mem.eql(u8, scheme, "file");
}

/// Everything that `parse` returns can point into `text` and `base`.
fn parse(aa: Allocator, text: []const u8, base: ?Url) Allocator.Error!?Url {
    var scheme = if (base) |b| b.scheme else "";
    var rest = text;
    var is_relative = base != null;
    if (splitScheme(text)) |parts| {
        scheme = try std.ascii.allocLowerString(aa, parts.scheme);
        rest = parts.rest;
        is_relative = base != null and isSpecial(scheme) and std.mem.eql(u8, base.?.scheme, scheme);
        if (!isSpecial(scheme) and !std.mem.startsWith(u8, rest, "/")) {
            var url = Url{ .scheme = scheme, .path = "", .has_opaque_path = true };
            url.path = try percentEncode(aa, try parseQuery(aa, rest, &url), "");
            return url;
        }
    } else if (base == null) {
        return null;
    } else if (base.?.has_opaque_path) {
        if (!std.mem.startsWith(u8, rest, "#")) return null;
        var url = base.?;
        _ = try parseQuery(aa, rest, &url);
        return url;
    }

    const is_file = std.mem.eql(u8, scheme, "file");
    const slashes = if (isSpecial(scheme)) "/\\" else "/";
    const has_authority = rest.len >= 2 and isOneOf(rest[0], slashes) and isOneOf(rest[1], slashes);
    var url = Url{ .scheme = scheme, .path = if (isSpecial(scheme)) "/" else "" };
    if (has_authority or (!is_relative and isWebsite(scheme))) {
        rest = if (isWebsite(scheme)) std.mem.trimStart(u8, rest, slashes) else rest[2..];
        const end = std.mem.indexOfAny(u8, rest, if (isSpecial(scheme)) "/\\?#" else "/?#") orelse rest.len;
        if (!try parseAuthority(aa, rest[0..end], &url)) return null;
        rest = rest[end..];
    } else if (is_relative) {
        url = base.?;
    } else if (is_file) {
        url.host = "";
    }
    try parsePath(aa, rest, slashes, &url);
    return url;
}

fn isOneOf(b: u8, list: []const u8) bool {
    return std.mem.indexOfScalar(u8, list, b) != null;
}

/// Reads user name, password, host and port. Returns false if they are not valid.
fn parseAuthority(aa: Allocator, authority: []const u8, url: *Url) Allocator.Error!bool {
    if (std.mem.eql(u8, url.scheme, "file")) {
        const host = if (authority.len == 0) "" else (try parseHost(aa, authority, true)) orelse return false;
        url.host = if (std.mem.eql(u8, host, "localhost")) "" else host;
        return true;
    }

    var site = authority;
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        site = authority[at + 1 ..];
        if (site.len == 0) return false;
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
        (std.mem.indexOfScalar(u8, site, ']') orelse return false) + 1
    else
        std.mem.indexOfScalar(u8, site, ':') orelse site.len;
    const port = site[host_end..];
    if (host_end == 0) {
        // Only an address of an app can do without a name, as in `exampleapp:///orders`.
        if (isSpecial(url.scheme) or port.len > 0) return false;
        url.host = "";
        return true;
    }
    url.host = (try parseHost(aa, site[0..host_end], isSpecial(url.scheme))) orelse return false;

    if (port.len > 0 and port[0] != ':') return false;
    if (port.len > 1) {
        for (port[1..]) |b| if (!std.ascii.isDigit(b)) return false;
        const number = std.fmt.parseInt(u16, port[1..], 10) catch return false;
        if (number != website_ports.get(url.scheme)) url.port = number;
    }
    return true;
}

fn parseHost(aa: Allocator, raw: []const u8, is_special: bool) Allocator.Error!?[]const u8 {
    if (std.mem.startsWith(u8, raw, "[")) {
        if (!std.mem.endsWith(u8, raw, "]")) return null;
        const pieces = parseIpv6(raw[1 .. raw.len - 1]) orelse return null;
        return try writeIpv6(aa, pieces);
    }
    const forbidden = "\x00\t\n\r #/:<>?@[\\]^|";
    if (!is_special) {
        return if (std.mem.indexOfAny(u8, raw, forbidden) == null) try percentEncode(aa, raw, "") else null;
    }

    const decoded = std.Uri.percentDecodeInPlace(try aa.dupe(u8, raw));
    const host = (try host_names.toAscii(aa, decoded)) orelse return null;
    if (host.len == 0) return null;
    for (host) |b| {
        if (b <= ' ' or b == 0x7F or b == '%' or isOneOf(b, forbidden)) return null;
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

/// Reads query and fragment from `text`, and returns what comes before them.
fn parseQuery(aa: Allocator, text: []const u8, url: *Url) Allocator.Error![]const u8 {
    var rest = text;
    url.fragment = null;
    if (std.mem.indexOfScalar(u8, rest, '#')) |hash| {
        url.fragment = try percentEncode(aa, rest[hash + 1 ..], " \"<>`");
        rest = rest[0..hash];
    }
    const question = std.mem.indexOfScalar(u8, rest, '?');
    if (question != null or rest.len > 0) url.query = null;
    if (question) |q| {
        url.query = try percentEncode(aa, rest[q + 1 ..], if (isSpecial(url.scheme)) " \"#<>'" else " \"#<>");
        rest = rest[0..q];
    }
    return rest;
}

/// Reads path, query and fragment from `text`, relative to the ones that `url` has.
fn parsePath(aa: Allocator, text: []const u8, slashes: []const u8, url: *Url) Allocator.Error!void {
    var rest = try parseQuery(aa, text, url);
    if (rest.len == 0) return;

    var segments: std.ArrayList([]const u8) = .empty;
    if (isOneOf(rest[0], slashes)) {
        rest = rest[1..];
    } else if (std.mem.lastIndexOfScalar(u8, url.path, '/')) |last_slash| {
        // Everything after the first slash and up to the last one.
        if (last_slash > 0) {
            var folders = std.mem.splitScalar(u8, url.path[1..last_slash], '/');
            while (folders.next()) |folder| try segments.append(aa, folder);
        }
    }

    var parts = std.mem.splitAny(u8, rest, slashes);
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

/// Where the user name and the password of an address are in a text. `at` is where the `@` after them is.
pub const UserInfo = struct { start: usize, at: usize };

/// The next ones at or after `from`: what comes after `//`, or after `http:` or `https:`, up to the last `@` in front of the next
/// `/`, `\`, `?` or `#`. A password can have any other sign, also a quotation mark or a space. So in a text with several addresses
/// this can be more than a password.
pub fn findUserInfo(text: []const u8, from: usize) ?UserInfo {
    var start: ?usize = null;
    var at: ?usize = null;
    var slashes: usize = 0;
    var is_after_scheme = false;
    for (text[from..], from..) |byte, i| switch (byte) {
        '/', '\\', '?', '#' => {
            if (at) |found| return .{ .start = start.?, .at = found };
            if (byte == '?' or byte == '#') {
                start = null;
                slashes = 0;
                is_after_scheme = false;
                continue;
            }
            slashes += 1;
            // Browsers also take `https:/me@bank.example` for an address, and `https:me@bank.example`.
            start = if (slashes > 1 or is_after_scheme) i + 1 else null;
        },
        // A browser reads an address as if these were not there.
        '\t', '\n', '\r' => {},
        '@' => {
            if (start != null) at = i;
            slashes = 0;
            is_after_scheme = false;
        },
        else => {
            slashes = 0;
            const before = text[0 .. i + 1];
            is_after_scheme = byte == ':' and
                (std.ascii.endsWithIgnoreCase(before, "http:") or std.ascii.endsWithIgnoreCase(before, "https:"));
            if (is_after_scheme and start == null) start = i + 1;
        },
    };
    return if (at) |found| .{ .start = start.?, .at = found } else null;
}

/// A text for the console with `…` in place of every user name and password of an address (client-spec 5.3), or null if it has
/// none. The caller owns the result.
pub fn hideUserInfo(allocator: Allocator, text: []const u8) Allocator.Error!?[]u8 {
    var found = findUserInfo(text, 0) orelse return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var done: usize = 0;
    while (true) {
        try out.appendSlice(allocator, text[done..found.start]);
        try out.appendSlice(allocator, "…");
        done = found.at;
        found = findUserInfo(text, done + 1) orelse break;
    }
    try out.appendSlice(allocator, text[done..]);
    return try out.toOwnedSlice(allocator);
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
        .{ .raw = "https://münchen.example/a.vss", .expected = "https://xn--mnchen-3ya.example/a.vss" },
        .{ .raw = "größe 1.vss", .expected = "https://app.example/shop/gr%C3%B6%C3%9Fe%201.vss" },
        .{ .raw = "/a\x00b", .expected = "https://app.example/a%00b" },
        .{ .raw = "https://me:se/cret@app.example/", .expected = null },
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

test "an address says whether it leads into the network of the user, and to the same origin" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, Url.Place }{
        .{ "https://app.example/", .internet },
        .{ "https://172.32.0.1/", .internet },
        .{ "https://169.253.0.1/", .internet },
        .{ "https://[2001:db8::1]/", .internet },
        .{ "https://10.example/", .internet },
        .{ "https://localhost.example/", .internet },
        .{ "https://10.0.0.5/", .network_of_the_user },
        .{ "https://169.254.169.254/", .network_of_the_user },
        .{ "https://172.16.0.1/", .network_of_the_user },
        .{ "https://172.31.255.255/", .network_of_the_user },
        .{ "https://192.168.0.1/", .network_of_the_user },
        .{ "https://[fd00::1]/", .network_of_the_user },
        .{ "https://[fe80::1]/", .network_of_the_user },
        .{ "https://[::ffff:192.168.0.1]/", .network_of_the_user },
        .{ "https://localhost/", .computer_of_the_user },
        .{ "https://localhost./", .computer_of_the_user },
        .{ "http://app.localhost:4000/", .computer_of_the_user },
        .{ "https://0x7f.1/", .computer_of_the_user },
        .{ "https://0.0.0.0/", .computer_of_the_user },
        .{ "https://[::1]/", .computer_of_the_user },
        .{ "https://[::]/", .computer_of_the_user },
        .{ "https://[::ffff:127.0.0.1]/", .computer_of_the_user },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqual(case[1], (try resolve(arena, case[0], "")).?.place());
    }
    for ([_]struct { []const u8, bool }{
        .{ "https://app.example:443/other", true },
        .{ "HTTPS://APP.example", true },
        .{ "https://app.example:8443/", false },
        .{ "https://cdn.app.example/", false },
        .{ "http://app.example:443/", false },
        .{ "data:,", false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const page = (try resolve(arena, "https://app.example/news", "")).?;
        try std.testing.expectEqual(case[1], page.hasOriginOf((try resolve(arena, case[0], "")).?));
    }
    const page = (try resolveOnPage(arena, "/a", "")).?;
    try std.testing.expect(page.hasOriginOf((try resolveOnPage(arena, "b", "/c/d")).?));
    try std.testing.expect(!page.hasOriginOf((try resolve(arena, "https://app.example/", "")).?));
}

test "a data: address holds a file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, ?Data }{
        .{ "data:image/png;base64,AAEC", .{ .media_type = "image/png", .bytes = "\x00\x01\x02" } },
        .{ "DATA:Image/PNG ; charset=a ; BASE64,AAE=", .{ .media_type = "image/png", .bytes = "\x00\x01" } },
        .{ "data:font/ttf;base64,A A\tE", .{ .media_type = "font/ttf", .bytes = "\x00\x01" } },
        .{ "data:font/ttf;base64,AB", .{ .media_type = "font/ttf", .bytes = "\x00" } },
        .{ "data:font/ttf;base64,A%41%3D%3D#top", .{ .media_type = "font/ttf", .bytes = "\x00" } },
        .{ "data:text/plain,a%20b?c,d#e", .{ .media_type = "text/plain", .bytes = "a b?c,d" } },
        .{ "data:,a", .{ .media_type = "text/plain", .bytes = "a" } },
        .{ "data:;base64,", .{ .media_type = "text/plain", .bytes = "" } },
        .{ "data:image/png;base64", null },
        .{ "data:image/png;base64,A", null },
        .{ "data:image/png;base64,AA=", null },
        .{ "data:image/png;base64,AAA===", null },
        .{ "data:image/png;base64,A=AA", null },
        .{ "data:image/png;base64,AA_-", null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqualDeep(case[1], try readData(arena, (try resolve(arena, case[0], "")).?));
    }
}

test "a user name and a password in an address" {
    for ([_]struct { []const u8, bool }{
        .{ "https://bank.example@evil.example/", true },
        .{ "https://me:secret@app.example/orders", true },
        .{ "https://:secret@app.example/", true },
        .{ "https://@app.example/", false },
        .{ "https://app.example/@me?to=ada@app.example#a@b", false },
        .{ "mailto:ada@app.example", false },
        .{ "/orders/@me", false },
        .{ "https://me@[", false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqual(case[1], try hasCredentials(std.testing.allocator, case[0]));
    }
    for ([_][2][]const u8{
        .{ "https://me:s;t@app.example/", "https://me:s%3Bt@app.example/" },
        .{ "https://a@b@app.example/", "https://a%40b@app.example/" },
    }) |case| {
        const url = (try normalize(std.testing.allocator, case[0])).?;
        defer std.testing.allocator.free(url);
        try std.testing.expectEqualStrings(case[1], url);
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
        .{ .raw = "https://bank.example@evil.example/a.vss", .allowed = false },
        .{ .raw = "//:secret@app.example/a.vss", .allowed = false },
        .{ .raw = "http://ada@localhost:4000/a.ttf", .base = "http://localhost:4000/", .font = true, .allowed = false },
        .{ .raw = "https://@cdn.example/a.vss", .allowed = true },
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

test "the console says why an address is refused, without its password" {
    const allocator = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "//ada:secret@cdn.example/a.vss?v=1", "Rejected @import URL 'https://cdn.example/a.vss?v=1', because it has a user name or a password." },
        .{ "ftp://:secret@cdn.example/a.vss", "Rejected @import URL 'ftp://cdn.example/a.vss', because it has a user name or a password." },
        .{ "http://cdn.example/a.vss", "Rejected unsafe or invalid @import URL 'http://cdn.example/a.vss'." },
        .{ "https://a b/", "Rejected unsafe or invalid @import URL 'https://a b/'." },
    }) |case| {
        const message = try explainRefusal(allocator, "@import URL", case[0], "https://app.example/");
        defer allocator.free(message);
        try std.testing.expectEqualStrings(case[1], message);
    }
}

test "a text for the console has no user names and passwords of the addresses in it" {
    const allocator = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "https://me:secret@bank.example/a@b?c@d", "https://…@bank.example/a@b?c@d" },
        .{ "//secret@bank.example", "//…@bank.example" },
        .{ "\\\\me:secret@bank.example", "\\\\…@bank.example" },
        .{ "HTTPS:me:secret@bank.example", "HTTPS:…@bank.example" },
        .{ "http:/me:secret@bank.example", "http:/…@bank.example" },
        .{ "https:/\t/me:sec\nret@bank.example", "https:/\t/…@bank.example" },
        .{ "ftp://me:secret@x@bank.example#e@f", "ftp://…@bank.example#e@f" },
        .{ "a('https://me:it's \"a\" secret@bank.example') 'https://secret@b.example/'", "a('https://…@bank.example') 'https://…@b.example/'" },
        .{ "mailto:me@example.com or @media, https://bank.example/@me", "mailto:me@example.com or @media, https://bank.example/@me" },
        .{ "https://bank.example", "https://bank.example" },
        .{ "@", "@" },
        .{ "", "" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const hidden = try hideUserInfo(allocator, case[0]);
        defer if (hidden) |text| allocator.free(text);
        try std.testing.expectEqualStrings(case[1], hidden orelse case[0]);
    }
}

test "a text of any length for the console takes no longer than its length" {
    const allocator = std.testing.allocator;
    const length = 1_000_000;
    for ([_][]const u8{ "/", "a", "https:", "//a", "@", "/@", "\t" }) |part| {
        const text = try allocator.alloc(u8, length);
        defer allocator.free(text);
        for (text, 0..) |*byte, i| byte.* = part[i % part.len];
        text[length - 1] = '@';
        const hidden = try hideUserInfo(allocator, text);
        if (hidden) |found| allocator.free(found);
    }
}

test "addresses are safe with any bytes and without memory" {
    var prng = std.Random.DefaultPrng.init(1);
    const alphabet = "htps:/\\.%2e[]@?#0xaf \x00\xc3";
    // The allocator of the other tests also notes where each piece comes from. With so many of them, that takes minutes.
    var debug: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
    const gpa = debug.allocator();
    for (0..20_000) |_| {
        var buf: [24]u8 = undefined;
        const text = buf[0..prng.random().uintLessThan(usize, buf.len + 1)];
        for (text) |*b| b.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        for ([_]?[]const u8{ null, text, "https://a.example/b/c" }) |base| {
            const first = (try resolveAllowed(gpa, text, base, true)) orelse continue;
            defer gpa.free(first);
            const again = (try normalize(gpa, first)) orelse continue;
            defer gpa.free(again);
            try std.testing.expectEqualStrings(first, again);
        }
    }
    try std.testing.expectEqual(.ok, debug.deinit());

    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: Allocator) !void {
            const url = (try resolveAllowed(allocator, "//[::1]:1/ä/../b?c#d", "https://a.example/", true)).?;
            defer allocator.free(url);
            allocator.free(try explainRefusal(allocator, "URL", "//u:p@[::1]:1/ä/../b?c#d", "https://a.example/"));
        }
    }.run, .{});
}
