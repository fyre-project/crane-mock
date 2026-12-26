//! What a server lets its page load, and where the forms of the page can go: the header `Content-Security-Policy`
//! (https://w3c.github.io/webappsec-csp/). This engine does not read what is only about scripts, because it runs none.
//!
//! `header` is what the server has written. If it has sent several of these headers, there are commas between them. Each one is
//! a policy of its own, and all of them have to agree.
const std = @import("std");
const Allocator = std.mem.Allocator;
const addresses = @import("addresses.zig");
const Url = addresses.Url;

const spaces = " \t\n\r\x0c";

/// Whether nothing on the page can send a form: `sandbox` without `allow-forms`
pub fn forbidsForms(header: []const u8) bool {
    var policies = std.mem.splitScalar(u8, header, ',');
    while (policies.next()) |policy| {
        var words = std.mem.tokenizeAny(u8, directive(policy, "sandbox") orelse continue, spaces);
        const allows_them = while (words.next()) |word| {
            if (std.ascii.eqlIgnoreCase(word, "allow-forms")) break true;
        } else false;
        if (!allows_them) return true;
    }
    return false;
}

/// What a page wants to do, and the directives that say whether it can. If a policy does not have the first one, the next one counts.
pub const Use = enum {
    form,
    image,
    font,
    video,
    /// The standard has no directive for 3D models. This is the one for everything new.
    model,

    fn directives(self: Use) []const []const u8 {
        return switch (self) {
            .form => &.{"form-action"},
            .image => &.{ "img-src", "default-src" },
            .font => &.{ "font-src", "default-src" },
            .video => &.{ "media-src", "default-src" },
            .model => &.{ "connect-src", "default-src" },
        };
    }
};

/// The part of a policy that forbids something, such as `img-src` with `'self'`
pub const Refusal = struct { directive: []const u8, sources: []const u8 };

/// Why `page` cannot use `url`, or null if it can. If a redirect leads to `url`, the paths in the policy do not count, so that a page
/// does not learn where that is.
pub fn findRefusal(arena: Allocator, header: []const u8, use: Use, page: Url, url: Url, is_redirect: bool) Allocator.Error!?Refusal {
    var policies = std.mem.splitScalar(u8, header, ',');
    while (policies.next()) |policy| {
        const name, const sources = for (use.directives()) |name| {
            if (directive(policy, name)) |sources| break .{ name, sources };
        } else continue;
        var words = std.mem.tokenizeAny(u8, sources, spaces);
        const is_allowed = while (words.next()) |source| {
            if (try matches(arena, source, page, url, is_redirect)) break true;
        } else false;
        if (!is_allowed) return .{ .directive = name, .sources = sources };
    }
    return null;
}

/// If a policy has a directive several times, the first one counts.
fn directive(policy: []const u8, name: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, policy, ';');
    while (parts.next()) |part| {
        const text = std.mem.trim(u8, part, spaces);
        const end = std.mem.indexOfAny(u8, text, spaces) orelse text.len;
        if (std.ascii.eqlIgnoreCase(text[0..end], name)) return std.mem.trimStart(u8, text[end..], spaces);
    }
    return null;
}

/// Whether an address fits a source: `*`, `'self'`, a scheme such as `https:`, or a host such as `https://*.app.example:8443/orders/`.
/// `'none'` and everything that cannot be read fits none. `data:` only fits itself, and not `*`.
fn matches(arena: Allocator, source: []const u8, page: Url, url: Url, is_redirect: bool) Allocator.Error!bool {
    if (std.mem.eql(u8, source, "*")) return fitsScheme("http", url.scheme) or std.mem.eql(u8, page.scheme, url.scheme);
    if (std.ascii.eqlIgnoreCase(source, "'self'")) {
        const own, const host = .{ page.host orelse return false, url.host orelse return false };
        return std.mem.eql(u8, own, host) and page.port == url.port and fitsScheme(page.scheme, url.scheme);
    }
    const mark = std.mem.indexOf(u8, source, "://");
    const scheme = source[0 .. mark orelse source.len -| 1];
    if (mark == null and std.mem.endsWith(u8, source, ":")) return fitsScheme(scheme, url.scheme);

    const host = url.host orelse return false;
    if (!fitsScheme(if (mark == null) page.scheme else scheme, url.scheme)) return false;
    const rest = if (mark) |start| source[start + "://".len ..] else source;
    const site, const path = splitAt(rest, '/');
    const name, const port = splitAt(site, ':');
    if (!fitsHost(name, host) or !fitsPort(port, url)) return false;
    return is_redirect or try fitsPath(arena, path, url.path);
}

/// The second part starts with `sign`, or is empty.
fn splitAt(text: []const u8, sign: u8) struct { []const u8, []const u8 } {
    const at = std.mem.indexOfScalar(u8, text, sign) orelse text.len;
    return .{ text[0..at], text[at..] };
}

/// Whoever allows `http:` also allows `https:`.
fn fitsScheme(allowed: []const u8, scheme: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(allowed, scheme)) return true;
    return std.ascii.eqlIgnoreCase(allowed, "http") and std.mem.eql(u8, scheme, "https");
}

fn fitsHost(allowed: []const u8, host: []const u8) bool {
    if (std.mem.eql(u8, allowed, "*")) return true;
    // `*.app.example` has all hosts below `app.example`, but not this one itself.
    if (std.mem.startsWith(u8, allowed, "*.")) return std.ascii.endsWithIgnoreCase(host, allowed[1..]);
    return std.ascii.eqlIgnoreCase(allowed, host);
}

/// `allowed` starts with a colon, or is empty. Then only the usual port of the scheme fits.
fn fitsPort(allowed: []const u8, url: Url) bool {
    if (allowed.len == 0) return url.port == null;
    if (std.mem.eql(u8, allowed, ":*")) return true;
    const number = std.fmt.parseInt(u16, allowed[1..], 10) catch return false;
    return number == url.port orelse if (std.mem.eql(u8, url.scheme, "https")) @as(u16, 443) else 80;
}

/// With a slash at its end, `allowed` is a folder. Otherwise it is exactly this address. Without a path, everything fits.
fn fitsPath(arena: Allocator, allowed: []const u8, path: []const u8) Allocator.Error!bool {
    if (allowed.len == 0) return true;
    const is_folder = std.mem.endsWith(u8, allowed, "/");
    var pieces = std.mem.splitScalar(u8, if (is_folder) allowed[0 .. allowed.len - 1] else allowed, '/');
    var given = std.mem.splitScalar(u8, path, '/');
    while (pieces.next()) |piece| {
        const other = given.next() orelse return false;
        const decoded = std.Uri.percentDecodeInPlace(try arena.dupe(u8, piece));
        if (!std.mem.eql(u8, decoded, std.Uri.percentDecodeInPlace(try arena.dupe(u8, other)))) return false;
    }
    return (given.next() == null) != is_folder;
}

test "a server says where a form can go" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const app, const local = .{ "https://app.example/cart", "http://localhost:4000/" };
    const Case = struct { []const u8, []const u8, []const u8, bool };
    for ([_]Case{
        // Without a directive, everything is allowed.
        .{ "", app, "https://evil.example/", true },
        .{ "default-src 'none'; frame-ancestors 'none'", app, "https://evil.example/", true },
        .{ "form-action", app, app, false },
        .{ "form-action 'none'", app, app, false },
        .{ " ;; FORM-Action\t'NONE' ;", app, app, false },
        .{ "form-action nonsense", app, app, false },
        .{ "form-action 'none' https://pay.example", app, "https://pay.example/", true },
        // The first directive counts, and each policy.
        .{ "form-action *; form-action 'none'", app, app, true },
        .{ "form-action *, form-action 'none'", app, app, false },
        .{ "form-action *,, form-action 'self'", app, app, true },
        .{ "form-action *", app, "https://evil.example/", true },
        .{ "form-action *", app, "mailto:ada@app.example", false },
        .{ "form-action mailto:", app, "mailto:ada@app.example", true },

        .{ "form-action 'self'", app, "https://app.example/send", true },
        .{ "form-action 'Self'", app, "https://evil.example/", false },
        .{ "form-action 'self'", app, "https://app.example:8443/", false },
        .{ "form-action 'self'", app, "http://app.example/", false },
        .{ "form-action 'self'", app, "mailto:ada@app.example", false },
        .{ "form-action 'self'", local, "http://localhost:4000/send", true },
        .{ "form-action 'self'", local, "https://localhost:4000/send", true },
        .{ "form-action 'self'", "http://localhost/", "https://localhost/send", true },

        .{ "form-action https:", app, "https://pay.example/", true },
        .{ "form-action https:", local, local, false },
        .{ "form-action HTTP:", app, "https://pay.example/", true },
        .{ "form-action https://pay.example", app, "https://pay.example/now", true },
        .{ "form-action https://pay.example:443", app, "https://PAY.example/now", true },
        .{ "form-action https://pay.example", app, "https://pay.example:8443/", false },
        .{ "form-action https://pay.example:*", app, "https://pay.example:8443/", true },
        .{ "form-action https://pay.example:x", app, "https://pay.example/", false },
        .{ "form-action http://localhost:4000", local, local, true },
        // Without a scheme, it is that of the page.
        .{ "form-action pay.example", app, "https://pay.example/", true },
        .{ "form-action pay.example", app, "http://pay.example/", false },
        .{ "form-action *.pay.example", app, "https://eu.west.pay.example/", true },
        .{ "form-action *.pay.example", app, "https://pay.example/", false },
        .{ "form-action *.pay.example", app, "https://notpay.example/", false },

        .{ "form-action https://pay.example/now", app, "https://pay.example/now?a=1#b", true },
        .{ "form-action https://pay.example/now", app, "https://pay.example/now/", false },
        .{ "form-action https://pay.example/now", app, "https://pay.example/Now", false },
        .{ "form-action https://pay.example/a%20b", app, "https://pay.example/a b", true },
        .{ "form-action https://pay.example/eu/", app, "https://pay.example/eu/now/fast", true },
        .{ "form-action https://pay.example/eu/", app, "https://pay.example/eu", false },
        .{ "form-action https://pay.example/", app, "https://pay.example/now", true },
    }) |case| {
        errdefer std.debug.print("{s}: {s} to {s}\n", .{ case[0], case[1], case[2] });
        const page, const url = .{ (try addresses.resolve(arena, case[1], "")).?, (try addresses.resolve(arena, case[2], "")).? };
        try std.testing.expectEqual(case[3], try findRefusal(arena, case[0], .form, page, url, false) == null);
    }
    const page = (try addresses.resolve(arena, app, "")).?;
    const url = (try addresses.resolve(arena, "https://pay.example/thanks", "")).?;
    try std.testing.expectEqual(null, try findRefusal(arena, "form-action https://pay.example/now", .form, page, url, true));
    const refusal = (try findRefusal(arena, "form-action  'self' https:/pay ", .form, page, url, true)).?;
    try std.testing.expectEqualStrings("form-action", refusal.directive);
    try std.testing.expectEqualStrings("'self' https:/pay", refusal.sources);

    for ([_]struct { []const u8, bool }{
        .{ "", false },
        .{ "sandbox", true },
        .{ "sandbox allow-scripts", true },
        .{ "Sandbox allow-scripts Allow-Forms", false },
        .{ "sandbox allow-forms, sandbox allow-scripts", true },
        .{ "form-action 'self'; sandbox allow-forms; sandbox", false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqual(case[1], forbidsForms(case[0]));
    }
}

test "a server says from where its page can load files" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page = (try addresses.resolve(arena, "https://app.example/news", "")).?;
    for ([_]struct { []const u8, Use, []const u8, ?[]const u8 }{
        .{ "", .image, "https://other.example/a.png", null },
        .{ "img-src 'self'", .image, "https://other.example/a.png", "img-src" },
        .{ "img-src 'self'", .image, "https://app.example/a.png", null },
        // Each kind has its own directive.
        .{ "img-src 'self'", .font, "https://other.example/a.ttf", null },
        .{ "font-src 'self'", .font, "https://other.example/a.ttf", "font-src" },
        .{ "media-src 'self'", .video, "https://other.example/a.mp4", "media-src" },
        .{ "connect-src 'self'", .model, "https://other.example/a.usdz", "connect-src" },
        // Without it, `default-src` counts, but not for forms.
        .{ "default-src 'self'", .image, "https://other.example/a.png", "default-src" },
        .{ "default-src 'self'", .font, "https://other.example/a.ttf", "default-src" },
        .{ "default-src 'self'", .video, "https://other.example/a.mp4", "default-src" },
        .{ "default-src 'self'", .model, "https://other.example/a.usdz", "default-src" },
        .{ "default-src 'self'", .form, "https://other.example/send", null },
        .{ "default-src 'none'; img-src https://other.example", .image, "https://other.example/a.png", null },
        .{ "default-src *; img-src 'none'", .image, "https://other.example/a.png", "img-src" },
        // Every policy counts.
        .{ "img-src *, default-src 'self'", .image, "https://other.example/a.png", "default-src" },
        // The data in an address
        .{ "img-src *", .image, "data:image/png;base64,AA==", "img-src" },
        .{ "img-src 'self' data:", .image, "data:image/png;base64,AA==", null },
        .{ "default-src 'self'", .font, "data:font/ttf;base64,AA==", "default-src" },
        .{ "", .font, "data:font/ttf;base64,AA==", null },
    }) |case| {
        errdefer std.debug.print("{s}: {s}\n", .{ case[0], case[2] });
        const url = (try addresses.resolve(arena, case[2], "")).?;
        const refusal = try findRefusal(arena, case[0], case[1], page, url, false);
        try std.testing.expectEqualDeep(case[3], if (refusal) |found| found.directive else null);
    }
}
