const std = @import("std");

/// Scheme, host and port of an address.
const Origin = struct {
    scheme: []const u8,
    host: []const u8,
    port: ?u16,

    fn parse(address: []const u8) ?Origin {
        const uri = std.Uri.parse(address) catch return null;
        const host = switch (uri.host orelse return null) {
            .raw, .percent_encoded => |text| text,
        };
        return .{ .scheme = uri.scheme, .host = host, .port = uri.port orelse defaultPort(uri.scheme) };
    }

    fn defaultPort(scheme: []const u8) ?u16 {
        if (std.ascii.eqlIgnoreCase(scheme, "https")) return 443;
        if (std.ascii.eqlIgnoreCase(scheme, "http")) return 80;
        return null;
    }

    fn eql(a: Origin, b: Origin) bool {
        return std.ascii.eqlIgnoreCase(a.scheme, b.scheme) and
            std.ascii.eqlIgnoreCase(a.host, b.host) and
            a.port == b.port;
    }
};

/// Whether an app that shows only `sites` loads `address` into a tab.
/// A relative address stays on the site of the page.
pub fn isOwnAddress(sites: []const []const u8, address: []const u8) bool {
    const trimmed = std.mem.trim(u8, address, " \t\r\n");
    // Browsers skip control characters and read `\` as `/`, so another host could hide behind them.
    for (trimmed) |c| {
        if (c < 0x20 or c == '\\') return false;
    }
    if (isRelative(trimmed) or std.mem.eql(u8, trimmed, "about:blank")) return true;

    const origin = Origin.parse(trimmed) orelse return false;
    for (sites) |site| {
        const own = Origin.parse(site) orelse continue;
        if (own.eql(origin)) return true;
    }
    return false;
}

fn isRelative(address: []const u8) bool {
    if (std.mem.startsWith(u8, address, "//")) return false;
    const end = std.mem.indexOfAny(u8, address, ":/?#") orelse return true;
    return address[end] != ':';
}

test "an address is the app's own if scheme, host and port are those of a site" {
    const sites = [_][]const u8{ "https://app.example", "https://Shop.Example:443/", "http://localhost:4000", "http://[::1]" };
    const own = [_][]const u8{
        "https://app.example",
        "https://app.example/news?a=https://other.example#top",
        "HTTPS://APP.EXAMPLE:443/news",
        " https://app.example/ ",
        "https://user:pass@app.example/",
        "https://shop.example/",
        "http://localhost:4000/",
        "http://[::1]:80/",
        "/news",
        "news?a:b",
        "?page=2",
        "#top",
        "",
        "about:blank",
    };
    for (own) |address| {
        errdefer std.debug.print("{s}\n", .{address});
        try std.testing.expect(isOwnAddress(&sites, address));
    }
    const foreign = [_][]const u8{
        "https://other.example/",
        "http://app.example/",
        "https://app.example:8443/",
        "https://app.example.other.example/",
        "https://sub.app.example/",
        "https://app.example@other.example/",
        "https://other.example\\@app.example/",
        "\\\\other.example/",
        "/\t/other.example/",
        "ht\ntps://other.example/",
        "https:app.example",
        "https://",
        "https://app.example:x/",
        "//app.example/",
        "http://localhost/",
        "mailto:ada@app.example",
        "tel:123",
        "javascript:alert(1)",
        "file:///etc/hosts",
        "data:text/html,hi",
        "about:config",
    };
    for (foreign) |address| {
        errdefer std.debug.print("{s}\n", .{address});
        try std.testing.expect(!isOwnAddress(&sites, address));
    }
    try std.testing.expect(!isOwnAddress(&.{}, "https://app.example/"));
    try std.testing.expect(!isOwnAddress(&.{"not a site"}, "https://app.example/"));
}
