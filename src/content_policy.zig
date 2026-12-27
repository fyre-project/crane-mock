//! What a server lets its page load, and where the forms of the page can go: the header `Content-Security-Policy`
//! (https://w3c.github.io/webappsec-csp/). This engine does not read what is only about scripts, because it runs none.
//!
//! `header` is what the server has written. If it has sent several of these headers, there are commas between them. Each one is
//! a policy of its own, and all of them have to agree.
const std = @import("std");
const Allocator = std.mem.Allocator;
const addresses = @import("addresses.zig");
const shorten = @import("control_values.zig").shorten;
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
    /// The address in a `<link>` or an `@import`
    stylesheet,
    /// A website inside of the page
    frame,

    fn directives(self: Use) []const []const u8 {
        return switch (self) {
            .form => &.{"form-action"},
            .image => &.{ "img-src", "default-src" },
            .font => &.{ "font-src", "default-src" },
            .video => &.{ "media-src", "default-src" },
            .model => &.{ "connect-src", "default-src" },
            .stylesheet => &.{ "style-src-elem", "style-src", "default-src" },
            .frame => &.{ "frame-src", "child-src", "default-src" },
        };
    }
};

/// The part of a policy that forbids something, such as `img-src` with `'self'`
pub const Refusal = struct {
    directive: []const u8,
    sources: []const u8,

    /// For the console
    pub fn describe(self: Refusal, arena: Allocator) Allocator.Error![]const u8 {
        const shown, const rest = shorten(self.sources);
        return std.fmt.allocPrint(arena, "{s} {s}{s} in Content-Security-Policy", .{ self.directive, shown, rest });
    }

    pub fn explain(self: Refusal, arena: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "the server of the page does not allow it ({s})", .{try self.describe(arena)});
    }

    /// The same for the address of a stylesheet
    pub fn explainAddress(self: Refusal, arena: Allocator, address: []const u8) Allocator.Error![]const u8 {
        const shown, const rest = shorten(address);
        return std.fmt.allocPrint(arena, "The stylesheet {s}{s} is not loaded: {s}.", .{ shown, rest, try self.explain(arena) });
    }
};

/// Why `page` cannot use `url`, or null if it can. If a redirect leads to `url`, the paths in the policy do not count, so that a page
/// does not learn where that is.
pub fn findRefusal(arena: Allocator, header: []const u8, use: Use, page: Url, url: Url, is_redirect: bool) Allocator.Error!?Refusal {
    return findRefusalWithNonce(arena, header, use, page, url, is_redirect, null);
}

fn findRefusalWithNonce(arena: Allocator, header: []const u8, use: Use, page: Url, url: Url, is_redirect: bool, nonce: ?[]const u8) Allocator.Error!?Refusal {
    var policies = std.mem.splitScalar(u8, header, ',');
    while (policies.next()) |policy| {
        const name, const sources = for (use.directives()) |name| {
            if (directive(policy, name)) |sources| break .{ name, sources };
        } else continue;
        var words = std.mem.tokenizeAny(u8, sources, spaces);
        const is_allowed = while (words.next()) |source| {
            if (isNonce(source, nonce) or try matches(arena, source, page, url, is_redirect)) break true;
        } else false;
        if (!is_allowed) return .{ .directive = name, .sources = sources };
    }
    return null;
}

/// Whether `http:` in an address of the page stands for `https:` (https://w3c.github.io/webappsec-upgrade-insecure-requests/)
pub fn needsHttps(header: []const u8) bool {
    var policies = std.mem.splitScalar(u8, header, ',');
    return while (policies.next()) |policy| {
        if (directive(policy, https_only) != null) break true;
    } else false;
}

const https_only = "upgrade-insecure-requests";

/// What the policies of a page say about the websites inside of it, for the web view that shows one. Each of them has a `frame-src` then, whatever
/// has stood for it. Everything else stays here, because a `nonce` of the page is nothing for a web view.
pub fn forFrames(arena: Allocator, header: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var policies = std.mem.splitScalar(u8, header, ',');
    while (policies.next()) |policy| {
        const start = out.items.len;
        const sources = for (Use.frame.directives()) |name| {
            if (directive(policy, name)) |sources| break sources;
        } else null;
        if (sources) |known| {
            try out.appendSlice(arena, "frame-src");
            if (!try appendWords(arena, &out, known, isSourceOfFrame)) try out.appendSlice(arena, " 'none'");
        }
        for ([_][]const u8{ "sandbox", https_only }) |name| {
            const value = directive(policy, name) orelse continue;
            if (out.items.len > start) try out.appendSlice(arena, "; ");
            try out.appendSlice(arena, name);
            _ = try appendWords(arena, &out, value, isPlain);
        }
        if (start > 0 and out.items.len > start) try out.insertSlice(arena, start, ", ");
    }
    return out.items;
}

/// Whether there was one
fn appendWords(arena: Allocator, out: *std.ArrayList(u8), text: []const u8, isWanted: *const fn ([]const u8) bool) Allocator.Error!bool {
    const start = out.items.len;
    var words = std.mem.tokenizeAny(u8, text, spaces);
    while (words.next()) |word| if (isWanted(word)) try out.print(arena, " {s}", .{word});
    return out.items.len > start;
}

/// Of the words in quotes, only `'self'` says something about frames.
fn isSourceOfFrame(word: []const u8) bool {
    return isPlain(word) and (word[0] != '\'' or std.ascii.eqlIgnoreCase(word, "'self'"));
}

/// Nothing else fits an address, and it could mean something else where the client writes it.
fn isPlain(word: []const u8) bool {
    return for (word) |byte| {
        if (!std.ascii.isPrint(byte) or byte == '"' or byte == '<') break false;
    } else true;
}

/// What the server of a page allows as its styles (VSS 2.3)
pub const StylePolicy = struct {
    header: []const u8,
    /// The address of the page
    page: []const u8,

    /// What the page writes itself: the rules of a `<style>`, or a `style` attribute
    pub const OwnStyle = union(enum) { rules: struct { text: []const u8, nonce: ?[]const u8 }, attribute: []const u8 };

    /// Why a stylesheet does not load, or null if it does. `nonce` is that of a `<link>`, and an `@import` has none.
    pub fn findRefusalOfAddress(self: *const StylePolicy, arena: Allocator, address: []const u8, nonce: ?[]const u8) Allocator.Error!?Refusal {
        const page = try addresses.resolveOnPage(arena, self.page, "") orelse return null;
        const url = try addresses.resolveOnPage(arena, address, self.page) orelse return null;
        return findRefusalWithNonce(arena, self.header, .stylesheet, page, url, false, nonce);
    }

    /// Why a style does not count that the page has written itself, or null if it does. In a browser, `default-src` counts here, too. In
    /// VML, a `style` attribute holds the modifiers of an element, such as `padding()`. So a page would lose its whole look with
    /// `default-src 'self'`, which many servers send with all of their pages.
    pub fn findRefusalOfOwn(self: *const StylePolicy, style: OwnStyle) ?Refusal {
        const names: []const []const u8 = if (style == .rules) &.{ "style-src-elem", "style-src" } else &.{ "style-src-attr", "style-src" };
        var policies = std.mem.splitScalar(u8, self.header, ',');
        while (policies.next()) |policy| {
            const name, const sources = for (names) |name| {
                if (directive(policy, name)) |sources| break .{ name, sources };
            } else continue;
            if (!allowsOwnStyle(sources, style)) return .{ .directive = name, .sources = sources };
        }
        return null;
    }
};

/// https://w3c.github.io/webappsec-csp/#match-element-to-source-list
fn allowsOwnStyle(sources: []const u8, style: StylePolicy.OwnStyle) bool {
    const text, const nonce = switch (style) {
        .rules => |rules| .{ rules.text, rules.nonce },
        .attribute => |value| .{ value, null },
    };
    var allows_all = false;
    var hashes_count = style == .rules;
    var has_hash = false;
    // If the server names some styles, `'unsafe-inline'` is only there for old browsers.
    var names_some = false;
    var words = std.mem.tokenizeAny(u8, sources, spaces);
    while (words.next()) |word| {
        if (isNonce(word, nonce)) return true;
        if (std.ascii.eqlIgnoreCase(word, "'unsafe-inline'")) allows_all = true;
        if (std.ascii.eqlIgnoreCase(word, "'unsafe-hashes'")) hashes_count = true;
        if (quoted(word, "nonce-") != null) names_some = true;
        const sha2 = std.crypto.hash.sha2;
        inline for (.{ "sha256-", "sha384-", "sha512-" }, .{ sha2.Sha256, sha2.Sha384, sha2.Sha512 }) |kind, Hash| {
            if (quoted(word, kind)) |hash| {
                names_some = true;
                if (isHashOf(Hash, hash, text)) has_hash = true;
            }
        }
    }
    return (has_hash and hashes_count) or (allows_all and !names_some);
}

fn isNonce(source: []const u8, nonce: ?[]const u8) bool {
    const known = nonce orelse return false;
    return known.len > 0 and std.mem.eql(u8, quoted(source, "nonce-") orelse return false, known);
}

/// The rest of a source such as `'nonce-1a2b'`
fn quoted(source: []const u8, kind: []const u8) ?[]const u8 {
    if (source.len < 2 or source[0] != '\'' or source[source.len - 1] != '\'') return null;
    const inside = source[1 .. source.len - 1];
    return if (std.ascii.startsWithIgnoreCase(inside, kind)) inside[kind.len..] else null;
}

fn isHashOf(comptime Hash: type, written: []const u8, text: []const u8) bool {
    var digest: [Hash.digest_length]u8 = undefined;
    Hash.hash(text, &digest, .{});
    const encoder = std.base64.standard.Encoder;
    var buffer: [encoder.calcSize(Hash.digest_length)]u8 = undefined;
    const encoded = encoder.encode(&buffer, &digest);
    if (written.len != encoded.len) return false;
    // A server can also write the hash in the form for addresses.
    return for (written, encoded) |letter, expected| {
        const plain: u8 = switch (letter) {
            '-' => '+',
            '_' => '/',
            else => letter,
        };
        if (plain != expected) break false;
    } else true;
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

test "a web view hears what the policies of a page say about websites, and nothing else" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "", "" },
        .{ "img-src 'none'; script-src 'nonce-1a2b'; form-action 'self'", "" },
        .{ "FRAME-SRC\t'Self'  https://parcels.example ; img-src *", "frame-src 'Self' https://parcels.example" },
        .{ "default-src 'self' 'nonce-1a2b' 'sha256-abc=' 'unsafe-inline' cdn.example", "frame-src 'self' cdn.example" },
        .{ "default-src 'nonce-1a2b'", "frame-src 'none'" },
        .{ "frame-src", "frame-src 'none'" },
        .{ "frame-src 'none'; child-src *", "frame-src 'none'" },
        .{ "child-src a.example; default-src *", "frame-src a.example" },
        // Each policy counts.
        .{ "frame-src *, img-src *,, child-src 'self'", "frame-src *, frame-src 'self'" },
        .{ "sandbox allow-scripts Allow-Forms; frame-src *", "frame-src *; sandbox allow-scripts Allow-Forms" },
        .{ "img-src *; Sandbox , Upgrade-Insecure-Requests", "sandbox, upgrade-insecure-requests" },
        .{ "frame-src \"><script> \x01 \xC3\xA4 a.example; sandbox \"", "frame-src a.example; sandbox" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqualStrings(case[1], try forFrames(arena, case[0]));
    }
    try std.testing.expect(needsHttps("img-src *, Upgrade-Insecure-Requests"));
    try std.testing.expect(!needsHttps("img-src upgrade-insecure-requests"));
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

test "a server says which stylesheets its page can load, and which styles it can write itself" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const own = "https://app.example/a.vss";
    const foreign = "https://cdn.example/a.vss";
    for ([_]struct { []const u8, []const u8, ?[]const u8, ?[]const u8 }{
        .{ "", foreign, null, null },
        .{ "style-src 'self'", own, null, null },
        .{ "style-src 'self'", foreign, null, "style-src" },
        .{ "default-src 'self'", foreign, null, "default-src" },
        .{ "default-src 'self'; style-src https://cdn.example", foreign, null, null },
        .{ "style-src *; style-src-elem 'self'", foreign, null, "style-src-elem" },
        .{ "style-src 'self'; style-src-attr *", foreign, null, "style-src" },
        .{ "style-src 'unsafe-inline'", own, null, "style-src" },
        // The nonce of a <link> is enough, in each policy.
        .{ "style-src 'nonce-1a'", foreign, "1a", null },
        .{ "style-src 'nonce-1a'", foreign, "1A", "style-src" },
        .{ "style-src 'nonce-1a'", foreign, null, "style-src" },
        .{ "style-src 'nonce-1a', default-src 'self'", foreign, "1a", "default-src" },
        .{ "style-src 'nonce-'", foreign, "", "style-src" },
    }) |case| {
        errdefer std.debug.print("{s}: {s}\n", .{ case[0], case[1] });
        const policy = StylePolicy{ .header = case[0], .page = "https://app.example/news" };
        const refusal = try policy.findRefusalOfAddress(arena, case[1], case[2]);
        try std.testing.expectEqualDeep(case[3], if (refusal) |found| found.directive else null);
    }

    const rules = StylePolicy.OwnStyle{ .rules = .{ .text = "Text { bold(); }", .nonce = "1a" } };
    const attribute = StylePolicy.OwnStyle{ .attribute = "padding(8)" };
    // printf 'Text { bold(); }' | openssl dgst -sha256 -binary | base64
    const hash_of_rules = "vV+0sMBiwD5vnYDJkamHRDLmlHoj74x5dY5o4vm6690=";
    const hash_of_attribute = "SMRaAFB05xwBB93hB_hPQI5f1U5Tt1m8b3t8i4skpNwkIyK-Pxx7g6vXDSeY4tfQn8JF0pVz6Q92XUgHIoUdAA==";
    for ([_]struct { []const u8, StylePolicy.OwnStyle, ?[]const u8 }{
        .{ "", rules, null },
        .{ "", attribute, null },
        // Unlike in a browser, nobody loses the modifiers of a page by accident.
        .{ "default-src 'self'", rules, null },
        .{ "default-src 'none'", attribute, null },
        .{ "style-src 'self'", rules, "style-src" },
        .{ "style-src 'self'", attribute, "style-src" },
        .{ "style-src 'self' 'unsafe-inline'", rules, null },
        .{ "style-src 'self' 'UNSAFE-INLINE'", attribute, null },
        .{ "style-src 'none'; style-src-elem 'unsafe-inline'", rules, null },
        .{ "style-src 'none'; style-src-elem 'unsafe-inline'", attribute, "style-src" },
        .{ "style-src 'none'; style-src-attr 'unsafe-inline'", rules, "style-src" },
        .{ "style-src 'none'; style-src-attr 'unsafe-inline'", attribute, null },
        .{ "style-src 'unsafe-inline', style-src 'self'", rules, "style-src" },
        // With a nonce or a hash, only what has it counts.
        .{ "style-src 'nonce-1a'", rules, null },
        .{ "style-src 'nonce-2b' 'unsafe-inline'", rules, "style-src" },
        .{ "style-src 'nonce-1a' 'unsafe-inline'", attribute, "style-src" },
        .{ "style-src 'sha256-" ++ hash_of_rules ++ "'", rules, null },
        .{ "style-src 'SHA256-" ++ hash_of_rules ++ "' 'unsafe-inline'", attribute, "style-src" },
        .{ "style-src 'sha512-" ++ hash_of_attribute ++ "'", attribute, "style-src" },
        .{ "style-src 'sha512-" ++ hash_of_attribute ++ "' 'unsafe-hashes'", attribute, null },
        .{ "style-src 'sha384-" ++ hash_of_rules ++ "'", rules, "style-src" },
        .{ "style-src 'sha256-'", rules, "style-src" },
    }) |case| {
        errdefer std.debug.print("{s}: {s}\n", .{ case[0], @tagName(case[1]) });
        const refusal = (StylePolicy{ .header = case[0], .page = "https://app.example/news" }).findRefusalOfOwn(case[1]);
        try std.testing.expectEqualDeep(case[2], if (refusal) |found| found.directive else null);
    }
}

const TestApp = @import("test_app.zig").TestApp;
const types = @import("types.zig");

/// Opens a page with this policy that has styles from everywhere: from its own website, from another one, in a `<style>` and in a `style`
/// attribute.
fn openStyledPage(policy: []const u8) !*TestApp {
    const app = try TestApp.open("<Text/>");
    errdefer app.close();
    for ([_]struct { []const u8, []const u8 }{
        .{ "/own.vss", "Text { own(); }" },
        .{ "https://cdn.example/linked.vss", "Text { linked(); }" },
        .{ "https://cdn.example/imported.vss", "Text { imported(); }" },
        .{ "https://cdn.example/later.vss", "Text { later(); }" },
    }) |sheet| try app.host.registerStylesheet(sheet[0], "text/swiftui+vss", sheet[1], false);
    app.answers = &.{.{
        .headers = @constCast(&[_]types.KeyValue{.{ .key = "Content-Security-Policy", .value = policy }}),
        .body = "<vml><head><link rel=\"stylesheet\" type=\"text/swiftui+vss\" href=\"own.vss\"/>" ++
            "<link rel=\"stylesheet\" type=\"text/swiftui+vss\" href=\"https://cdn.example/linked.vss\"/>" ++
            "<style type=\"text/swiftui+vss\" nonce=\"1a\">@import \"https://cdn.example/imported.vss\"; Text { written(); }</style></head>" ++
            "<body><VStack id=\"stack\" style=\"spacing()\"><Text id=\"text\" style=\"--a: b; attribute()\"/></VStack></body></vml>",
    }};
    app.go("/next");
    return app;
}

fn expectStyles(app: *TestApp, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    const found = try std.mem.join(allocator, " ", app.find("text").resolved_style_statements orelse &.{});
    defer allocator.free(found);
    try std.testing.expectEqualStrings(expected, found);
}

test "the styles of a page that its server does not allow do not count" {
    const start = "GET https://app.example/next \n";
    const end = "> page https://app.example/next\n";
    const refused = " is not loaded: the server of the page does not allow it (";
    const cdn = "> console: The stylesheet https://cdn.example/";
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "", "own() linked() imported() written() attribute()", "" },
        .{
            "default-src 'self'", "own() written() attribute()",
            cdn ++ "linked.vss" ++ refused ++ "default-src 'self' in Content-Security-Policy).\n" ++
                cdn ++ "imported.vss" ++ refused ++ "default-src 'self' in Content-Security-Policy).\n",
        },
        .{
            "style-src 'self'", "own()",
            cdn ++ "linked.vss" ++ refused ++ "style-src 'self' in Content-Security-Policy).\n" ++
                "> console: A <style> does not count, because the server of the page does not allow it (style-src 'self' in Content-Security-Policy).\n" ++
                "> console: A style attribute does not count, because the server of the page does not allow it (style-src 'self' in Content-Security-Policy). So its element has none of these modifiers.\n",
        },
        .{
            "style-src-elem https://cdn.example 'nonce-1a'; style-src-attr 'unsafe-inline'",                                                                      "linked() imported() written() attribute()",
            "> console: The stylesheet https://app.example/own.vss" ++ refused ++ "style-src-elem https://cdn.example 'nonce-1a' in Content-Security-Policy).\n",
        },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const app = try openStyledPage(case[0]);
        defer app.close();
        const expected = try std.mem.concat(std.testing.allocator, u8, &.{ start, case[2], end });
        defer std.testing.allocator.free(expected);
        try app.expectLog(expected);
        try expectStyles(app, case[1]);
    }
}

test "the console says once what the server does not allow, also if a script adds it later" {
    const app = try openStyledPage("style-src 'self'");
    defer app.close();
    app.log.clearRetainingCapacity();
    // The styles are resolved again, but nothing is new.
    try app.setAttribute("text", "class", "large");
    try app.setAttribute("text", "style", "attribute(2)");
    try expectStyles(app, "own()");
    try app.expectLog("");
    var attributes = [_]types.KeyValue{ .{ .key = "rel", .value = "stylesheet" }, .{ .key = "type", .value = "text/swiftui+vss" }, .{ .key = "href", .value = "https://cdn.example/later.vss" } };
    const link = types.SubtreeNode{ .id = 900, .kind = .element, .tag_name = "link", .attributes = &attributes };
    try app.change(&.{.{ .insert_subtree = .{ .parent_id = app.find("stack").id, .previous_sibling_id = null, .node = link } }});
    try expectStyles(app, "own()");
    try app.expectLog("> console: The stylesheet https://cdn.example/later.vss is not loaded: the server of the page does not allow it (style-src 'self' in Content-Security-Policy).\n");

    // The page comes back with the same styles, and says nothing again.
    app.go("/done");
    app.host.goHistory(app.tab_id, -1);
    try expectStyles(app, "own()");
    try std.testing.expect(std.mem.indexOf(u8, app.log.items, "console") == null);
}
