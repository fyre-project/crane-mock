const std = @import("std");
const Allocator = std.mem.Allocator;
const addresses = @import("addresses.zig");

/// Whether an app that shows only `sites` loads `address` into a tab. Both are read as `crane_resolve_url` does it.
/// A relative address stays on the site of the page.
pub fn isOwnAddress(allocator: Allocator, sites: []const []const u8, address: []const u8) Allocator.Error!bool {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const url = (try addresses.resolve(aa, address, "")) orelse {
        const relative = (try addresses.resolveOnUnknownSite(aa, address, "https")) orelse return false;
        return relative.host == null;
    };
    if (std.mem.eql(u8, url.scheme, "about") and std.mem.eql(u8, url.path, "blank")) return true;
    // From a page with https, `https:app.example` leads to a page of the same site. So it is not clear what it means.
    const on_page = (try addresses.resolveOnUnknownSite(aa, address, url.scheme)) orelse return false;
    if (on_page.host == null) return false;

    for (sites) |site| {
        const own = (try addresses.resolve(aa, site, "")) orelse continue;
        if (isSameSite(own, url)) return true;
    }
    return false;
}

fn isSameSite(a: addresses.Url, b: addresses.Url) bool {
    const host = a.host orelse return false;
    return std.mem.eql(u8, a.scheme, b.scheme) and std.mem.eql(u8, host, b.host orelse return false) and a.port == b.port;
}

test "an address is the app's own if scheme, host and port are those of a site" {
    const allocator = std.testing.allocator;
    const sites = [_][]const u8{ "https://app.example", "https://Shop.Example:443/", "http://localhost:4000", "http://[::1]", "https://xn--mnchen-3ya.example", "https://Почта.example/start", "http://127.0.0.1:4000" };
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
        "about:blank#top",
        // As a browser reads them
        "https:\\\\app.example\\news",
        "ht\ntps://app.example/",
        "https://%61pp.example/",
        "https://app.example\\@other.example/",
        "http://[0:0:0:0:0:0:0:1]/",
        "https://münchen.example/tickets",
        "https://MÜNCHEN.example/",
        "https://xn--mnchen-3ya.example/tickets",
        "https://почта.example/",
        "https://xn--80a1acny.example/",
        "http://2130706433:4000/",
    };
    for (own) |address| {
        errdefer std.debug.print("{s}\n", .{address});
        try std.testing.expect(try isOwnAddress(allocator, &sites, address));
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
        "https:/app.example",
        "https:\\app.example",
        "https://munchen.example/",
        "https://münchen.example.evil.example/",
        "https://münchen.example:8443/",
        "https://app.example／.evil.example/",
        "https://مثال.example/",
        "exampleapp://app.example/",
        "ws://localhost:4000/",
        "file://app.example/",
    };
    for (foreign) |address| {
        errdefer std.debug.print("{s}\n", .{address});
        try std.testing.expect(!try isOwnAddress(allocator, &sites, address));
    }
    try std.testing.expect(!try isOwnAddress(allocator, &.{}, "https://app.example/"));

    // A site that cannot be read never matches, not even the same text.
    for ([_][]const u8{ "not a site", "", "/news", "mailto:ada@app.example", "https://" }) |site| {
        try std.testing.expect(!try isOwnAddress(allocator, &.{site}, "https://app.example/"));
    }
    for ([_][]const u8{ "https://a b/", "https://مثال.example/", "https://app.example:x/", "mailto:ada@app.example" }) |text| {
        try std.testing.expect(!try isOwnAddress(allocator, &.{text}, text));
    }

    try std.testing.checkAllAllocationFailures(allocator, struct {
        fn run(failing: std.mem.Allocator) !void {
            try std.testing.expect(try isOwnAddress(failing, &.{ "https://app.example", "https://münchen.example" }, "https://xn--mnchen-3ya.example/"));
        }
    }.run, .{});
}
