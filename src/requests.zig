//! What a navigation asks a server for, and what its answer means (client-spec 4.5 and 9.1).
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const addresses = @import("addresses.zig");
const file_names = @import("file_names.zig");
const media_types = @import("media_types.zig");

/// A page, its entry in the history and a failed navigation share one, so that all of them can ask again.
pub const Request = struct {
    refcount: std.atomic.Value(usize) = .init(1),
    allocator: Allocator,
    content: Content,

    pub const Content = struct {
        method: enum { get, post } = .get,
        /// The whole address, also with what the client must not see
        url: []const u8,
        content_type: []const u8 = "",
        body: []const u8 = "",
        /// The passwords in the data of a form, once as they are and once as they stand in an address
        secrets: []const []const u8 = &.{},
        /// The address is that of a form with a password, even if it is empty.
        has_secret_query: bool = false,
        /// The `Content-Security-Policy` of the page that has come
        policy: []const u8 = "",
        /// The `Referrer-Policy` of that page: one of `referrer_policies`, or empty
        referrer_policy: []const u8 = "",
        /// If a form has sent this, and the server of its page says where forms can go. That goes for redirects, too.
        sender: ?Sender = null,
        /// Only what comes after this many bytes, if the server still has the file that `validator` stands for
        range: ?Range = null,

        fn dropData(self: *Content) void {
            self.method = .get;
            self.content_type = "";
            self.body = "";
        }
    };

    pub const Range = struct { start: u64, validator: []const u8 };
    /// The page with the form
    pub const Sender = struct { url: []const u8, policy: []const u8 };

    /// Copies everything.
    pub fn create(allocator: Allocator, content: Content) Allocator.Error!*Request {
        const request = try allocator.create(Request);
        errdefer allocator.destroy(request);
        var copy = content;
        copy.url = try allocator.dupe(u8, content.url);
        errdefer allocator.free(copy.url);
        copy.content_type = try allocator.dupe(u8, content.content_type);
        errdefer allocator.free(copy.content_type);
        copy.body = try allocator.dupe(u8, content.body);
        errdefer allocator.free(copy.body);
        copy.secrets = try types.dupeStringSlice(allocator, content.secrets);
        errdefer types.freeStringSlice(allocator, copy.secrets);
        copy.policy = try allocator.dupe(u8, content.policy);
        errdefer allocator.free(copy.policy);
        if (content.sender) |sender| {
            const url = try allocator.dupe(u8, sender.url);
            errdefer allocator.free(url);
            copy.sender = .{ .url = url, .policy = try allocator.dupe(u8, sender.policy) };
        }
        errdefer if (copy.sender) |sender| for ([_][]const u8{ sender.url, sender.policy }) |text| allocator.free(text);
        if (content.range) |range| copy.range = .{ .start = range.start, .validator = try allocator.dupe(u8, range.validator) };
        request.* = .{ .allocator = allocator, .content = copy };
        return request;
    }

    pub fn retain(self: *Request) *Request {
        _ = self.refcount.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *Request) void {
        if (self.refcount.fetchSub(1, .acq_rel) != 1) return;
        const allocator = self.allocator;
        for ([_][]const u8{ self.content.url, self.content.content_type, self.content.body, self.content.policy }) |text| allocator.free(text);
        if (self.content.sender) |sender| for ([_][]const u8{ sender.url, sender.policy }) |text| allocator.free(text);
        types.freeStringSlice(allocator, self.content.secrets);
        if (self.content.range) |range| allocator.free(range.validator);
        allocator.destroy(self);
    }

    pub fn methodName(self: *const Request) []const u8 {
        return if (self.content.method == .post) "POST" else "GET";
    }

    /// The address for the client, the history and every message: without its query if a password is in it. The caller owns
    /// the result.
    pub fn publicURL(self: *const Request, allocator: Allocator) Allocator.Error![]u8 {
        const url = self.content.url;
        const query = std.mem.indexOfScalar(u8, url, '?') orelse return allocator.dupe(u8, url);
        const fragment = std.mem.indexOfScalar(u8, url, '#') orelse url.len;
        if (query > fragment or !self.content.has_secret_query) return allocator.dupe(u8, url);
        return std.mem.concat(allocator, u8, &.{ url[0..query], url[fragment..] });
    }

    /// The page has come, and its server has sent this with it. The caller releases the result.
    pub fn answered(self: *Request, policy: []const u8, referrer_policy: []const u8) Allocator.Error!*Request {
        const is_known = std.mem.eql(u8, policy, self.content.policy) and std.mem.eql(u8, referrer_policy, self.content.referrer_policy);
        if (self.content.sender == null and is_known) return self.retain();
        var content = self.content;
        content.policy, content.referrer_policy, content.sender = .{ policy, referrer_policy, null };
        return create(self.allocator, content);
    }

    /// Asks for another address of the same page, or returns null if it is not valid.
    pub fn moved(self: *const Request, url: []const u8) Allocator.Error!?*Request {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var next = try self.withAddress(arena.allocator(), url) orelse return null;
        // It is still the query that the form has written.
        const is_same_query = std.mem.eql(u8, withoutFragment(next.url), withoutFragment(self.content.url));
        if (is_same_query) next.has_secret_query = self.content.has_secret_query;
        next.dropData();
        return try create(self.allocator, next);
    }

    /// The next request after a redirect, or null if its address is not valid. After most of them, the data stays behind.
    pub fn redirected(self: *const Request, status: u16, location: []const u8) Allocator.Error!?*Request {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var next = try self.withAddress(arena.allocator(), location) orelse return null;
        // As in a browser, the user still gets to the place on the page that was asked for.
        const fragment = self.content.url[withoutFragment(self.content.url).len..];
        if (std.mem.indexOfScalar(u8, next.url, '#') == null) next.url = try std.mem.concat(arena.allocator(), u8, &.{ next.url, fragment });
        next.policy, next.referrer_policy = .{ "", "" };
        if (status != 307 and status != 308) next.dropData();
        return try create(self.allocator, next);
    }

    fn withAddress(self: *const Request, arena: Allocator, url: []const u8) Allocator.Error!?Content {
        const target = try addresses.resolveOnPage(arena, url, self.content.url) orelse return null;
        var next = self.content;
        next.url = try target.write(arena);
        // A server can write the password into the new address, too.
        next.has_secret_query = target.query != null and try containsSecret(arena, target.query.?, next.secrets);
        return next;
    }
};

pub fn withoutFragment(url: []const u8) []const u8 {
    return url[0 .. std.mem.indexOfScalar(u8, url, '#') orelse url.len];
}

/// What comes after the `#`, as it stands in the address. Null if there is none.
pub fn fragmentOf(url: []const u8) ?[]const u8 {
    const start = std.mem.indexOfScalar(u8, url, '#') orelse return null;
    return url[start + 1 ..];
}

/// Whether two addresses name the same place on their pages. An empty fragment is another one than none.
pub fn haveSameFragment(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a[withoutFragment(a).len..], b[withoutFragment(b).len..]);
}

fn containsSecret(arena: Allocator, query: []const u8, secrets: []const []const u8) Allocator.Error!bool {
    const decoded = try arena.dupe(u8, query);
    std.mem.replaceScalar(u8, decoded, '+', ' ');
    const plain = std.Uri.percentDecodeInPlace(decoded);
    for (secrets) |secret| {
        if (std.mem.indexOf(u8, query, secret) != null or std.mem.indexOf(u8, plain, secret) != null) return true;
    }
    return false;
}

/// The `Content-Security-Policy` of a page. If there are several of them, all count.
pub fn policyOf(arena: Allocator, response: *const types.RouteResponse) Allocator.Error![]const u8 {
    var found: std.ArrayList(u8) = .empty;
    for (response.headers) |header| {
        if (!std.ascii.eqlIgnoreCase(header.key, "Content-Security-Policy")) continue;
        if (found.items.len > 0) try found.append(arena, ',');
        try found.appendSlice(arena, header.value);
    }
    return found.items;
}

/// https://w3c.github.io/webappsec-referrer-policy/#referrer-policies
const referrer_policies = [_][]const u8{
    "no-referrer",   "no-referrer-when-downgrade", "same-origin",                     "origin",
    "strict-origin", "origin-when-cross-origin",   "strict-origin-when-cross-origin", "unsafe-url",
};

/// The `Referrer-Policy` of a page. The last word that a browser knows counts, and it is empty if there is none.
pub fn referrerPolicyOf(response: *const types.RouteResponse) []const u8 {
    var found: []const u8 = "";
    for (response.headers) |header| {
        if (!std.ascii.eqlIgnoreCase(header.key, "Referrer-Policy")) continue;
        var words = std.mem.tokenizeAny(u8, header.value, ", \t");
        while (words.next()) |word| for (referrer_policies) |known| {
            if (std.ascii.eqlIgnoreCase(word, known)) found = known;
        };
    }
    return found;
}

/// More than any browser takes. A server can send whatever it wants.
const MAX_HEADER_BYTES: usize = 256 * 1024;

/// What an answer is (client-spec 9.6)
pub const Meaning = union(enum) {
    /// The tab shows it, whatever its status is.
    page,
    /// Nothing on the screen changes.
    nothing,
    redirect,
    /// There is nothing to show.
    failure,
    file: File,

    pub const File = struct { media_type: []const u8, disposition: file_names.Disposition };
};

/// `dialect` is the one of the client, such as `swiftui`. Everything is allocated with `arena`.
pub fn meaningOf(arena: Allocator, response: *const types.RouteResponse, dialect: []const u8) Allocator.Error!Meaning {
    var header_bytes: usize = 0;
    for (response.headers) |header| header_bytes +|= header.key.len + header.value.len;
    if (header_bytes > MAX_HEADER_BYTES) return .failure;
    switch (response.status) {
        204, 205 => return .nothing,
        301, 302, 303, 307, 308 => if (response.location != null) return .redirect,
        else => {},
    }
    const disposition = try file_names.readDisposition(arena, response.header("Content-Disposition") orelse "");
    const own_type = try std.fmt.allocPrint(arena, "text/{s}+vml", .{dialect});
    // Most tests answer with a page, so they need no type for that.
    const written = response.content_type orelse own_type;
    const is_final = std.ascii.eqlIgnoreCase(std.mem.trim(u8, response.header("X-Content-Type-Options") orelse "", " \t"), "nosniff");
    const media_type = try media_types.computed(arena, written, response.body, is_final);
    const file = Meaning{ .file = .{ .media_type = media_type, .disposition = disposition } };
    const is_success = response.status >= 200 and response.status < 300;
    if (is_success and disposition.is_attachment) return file;
    if (isVML(media_type, dialect)) return if (response.body.len > 0) .page else .failure;
    if (response.status < 200 or response.status >= 400) return .failure;
    if (media_types.isHTML(media_type) or std.mem.eql(u8, media_type, "application/xhtml+xml") or isVML(media_type, null)) return .failure;
    const is_nothing = response.body.len == 0 and response.ending == .complete and try media_types.essence(arena, written) == null;
    return if (is_nothing) .failure else file;
}

/// Whether it is a page in this dialect, or in any one if it is null
fn isVML(media_type: []const u8, dialect: ?[]const u8) bool {
    const slash = std.mem.indexOfScalar(u8, media_type, '/') orelse return false;
    if (!std.mem.eql(u8, media_type[0..slash], "text") and !std.mem.eql(u8, media_type[0..slash], "application")) return false;
    const subtype = media_type[slash + 1 ..];
    if (!std.mem.endsWith(u8, subtype, "+vml")) return false;
    return dialect == null or std.ascii.eqlIgnoreCase(subtype[0 .. subtype.len - "+vml".len], dialect.?);
}

/// How many bytes the server wants to send, if it says that, and if it does not compress them
pub fn sizeOf(response: *const types.RouteResponse) ?u64 {
    if (isCompressed(response)) return null;
    const written = std.mem.trim(u8, response.header("Content-Length") orelse return null, " \t");
    for (written) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseInt(u64, written, 10) catch null;
}

pub fn isCompressed(response: *const types.RouteResponse) bool {
    const written = std.mem.trim(u8, response.header("Content-Encoding") orelse return false, " \t");
    return written.len > 0 and !std.ascii.eqlIgnoreCase(written, "identity");
}

/// What stands for exactly this content, so that nobody gets the parts of two different files (RFC 9110, section 13.1.5). Null if
/// the server does not say it, or if it sends no parts.
pub fn validatorOf(response: *const types.RouteResponse) ?[]const u8 {
    if (isCompressed(response) or std.ascii.eqlIgnoreCase(response.header("Accept-Ranges") orelse "", "none")) return null;
    const tag = std.mem.trim(u8, response.header("ETag") orelse "", " \t");
    if (tag.len > 1 and tag[0] == '"') return tag;
    return response.header("Last-Modified");
}

/// `bytes 5-9/10`
pub const ContentRange = struct {
    /// Null if the server has nothing for this range
    start: ?u64,
    size: ?u64,

    pub fn read(response: *const types.RouteResponse) ?ContentRange {
        const written = std.mem.trim(u8, response.header("Content-Range") orelse return null, " \t");
        if (!std.ascii.startsWithIgnoreCase(written, "bytes ")) return null;
        const slash = std.mem.indexOfScalar(u8, written, '/') orelse return null;
        const range, const size = .{ std.mem.trim(u8, written["bytes ".len..slash], " "), written[slash + 1 ..] };
        const dash = std.mem.indexOfScalar(u8, range, '-');
        return .{
            .start = if (dash) |i| std.fmt.parseInt(u64, range[0..i], 10) catch return null else null,
            .size = std.fmt.parseInt(u64, size, 10) catch null,
        };
    }
};

test "the client never gets an address with a password" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { []const u8, bool, []const u8 }{
        .{ "https://app.example/send?pin=1234#done", true, "https://app.example/send#done" },
        .{ "https://app.example/send?pin=", true, "https://app.example/send" },
        .{ "https://app.example/send?q=cats", false, "https://app.example/send?q=cats" },
        .{ "https://app.example/send#a?b", true, "https://app.example/send#a?b" },
        .{ "/send?pin=1", true, "/send" },
    };
    for (cases) |case| {
        const request = try Request.create(allocator, .{ .url = case[0], .has_secret_query = case[1] });
        defer request.release();
        const url = try request.publicURL(allocator);
        defer allocator.free(url);
        try std.testing.expectEqualStrings(case[2], url);
    }
}

test "a redirect keeps the data only with 307 and 308, and hides a password again" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { u16, []const u8, ?[]const u8, bool, bool }{
        .{ 301, "/thanks", "https://app.example/thanks", false, false },
        .{ 302, "done?id=5#top", "https://app.example/a/done?id=5#top", false, false },
        .{ 303, "https://b.example/", "https://b.example/", false, false },
        .{ 307, "/again?x=1", "https://app.example/again?x=1", true, false },
        .{ 308, "", "https://app.example/a/send?q=1", true, false },
        .{ 303, "/welcome?pin=p%C3%A4ss+1", "https://app.example/welcome?pin=p%C3%A4ss+1", false, true },
        .{ 303, "/welcome?pin=p%c3%a4ss%201&a=1", "https://app.example/welcome?pin=p%c3%a4ss%201&a=1", false, true },
        .{ 303, "https://[", null, false, false },
    };
    const request = try Request.create(allocator, .{
        .method = .post,
        .url = "https://app.example/a/send?q=1",
        .content_type = "text/plain",
        .body = "pin=päss 1\r\n",
        .secrets = &.{ "päss 1", "p%C3%A4ss+1" },
    });
    defer request.release();
    for (cases) |case| {
        errdefer std.debug.print("{d} {s}\n", .{ case[0], case[1] });
        const next = try request.redirected(case[0], case[1]) orelse {
            try std.testing.expectEqual(null, case[2]);
            continue;
        };
        defer next.release();
        try std.testing.expectEqualStrings(case[2].?, next.content.url);
        try std.testing.expectEqual(case[3], next.content.method == .post);
        try std.testing.expectEqualStrings(if (case[3]) request.content.body else "", next.content.body);
        try std.testing.expectEqual(case[4], next.content.has_secret_query);
    }
}

test "a redirect keeps the fragment, unless it has one of its own" {
    const allocator = std.testing.allocator;
    const request = try Request.create(allocator, .{ .url = "https://app.example/comments?page=2#new" });
    defer request.release();
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "/article", "https://app.example/article#new", "https://app.example/article" },
        .{ "?page=3", "https://app.example/comments?page=3#new", "https://app.example/comments?page=3" },
        .{ "/article#top", "https://app.example/article#top", "https://app.example/article#top" },
        .{ "/article#", "https://app.example/article#", "https://app.example/article#" },
        .{ "https://news.example/", "https://news.example/#new", "https://news.example/" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const redirected = (try request.redirected(303, case[0])).?;
        defer redirected.release();
        try std.testing.expectEqualStrings(case[1], redirected.content.url);
        // With `pushState`, the address is what the script says.
        const moved = (try request.moved(case[0])).?;
        defer moved.release();
        try std.testing.expectEqualStrings(case[2], moved.content.url);
    }
}

test "a request remembers what the servers have said about forms" {
    const allocator = std.testing.allocator;
    var headers = [_]types.KeyValue{
        .{ .key = "Content-Security-Policy", .value = "form-action 'self'" },
        .{ .key = "X", .value = "1" },
        .{ .key = "content-security-policy", .value = "sandbox" },
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const policy = try policyOf(arena.allocator(), &.{ .headers = &headers });
    try std.testing.expectEqualStrings("form-action 'self',sandbox", policy);

    const sent = try Request.create(allocator, .{ .method = .post, .url = "https://app.example/send", .body = "a=1", .sender = .{ .url = "https://app.example/", .policy = "form-action *" } });
    defer sent.release();
    const passed_on = (try sent.redirected(307, "/next")).?;
    defer passed_on.release();
    try std.testing.expectEqualStrings("form-action *", passed_on.content.sender.?.policy);
    const page = try passed_on.answered(policy, "origin");
    defer page.release();
    try std.testing.expectEqual(null, page.content.sender);
    try std.testing.expectEqualStrings("a=1", page.content.body);
    const moved = (try page.moved("#top")).?;
    defer moved.release();
    const next = (try page.redirected(302, "/other")).?;
    defer next.release();
    try std.testing.expectEqualStrings(policy, moved.content.policy);
    try std.testing.expectEqualStrings("origin", moved.content.referrer_policy);
    try std.testing.expectEqualStrings("", next.content.policy);
    try std.testing.expectEqualStrings("", next.content.referrer_policy);
    const same = try page.answered(policy, "origin");
    defer same.release();
    try std.testing.expectEqual(page, same);
}

test "what an answer means" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var attachment = [_]types.KeyValue{.{ .key = "content-disposition", .value = "attachment" }};
    var inline_file = [_]types.KeyValue{.{ .key = "Content-Disposition", .value = "inline; filename=a.html" }};
    var too_much = [_]types.KeyValue{.{ .key = "X", .value = "a" ** (MAX_HEADER_BYTES + 1) }};
    const pdf, const html, const vml = .{ "application/pdf", "text/html; charset=utf-8", "text/swiftui+vml" };
    const page = "<Text/>";
    for ([_]struct { types.RouteResponse, std.meta.Tag(Meaning), []const u8 }{
        .{ .{ .body = page }, .page, "" },
        .{ .{ .status = 422, .content_type = "Text/SwiftUI+VML; charset=utf-8", .body = page }, .page, "" },
        .{ .{ .content_type = "application/swiftui+vml", .body = page }, .page, "" },
        .{ .{ .content_type = vml, .headers = &attachment, .body = page }, .file, vml },
        .{ .{ .status = 404, .content_type = vml, .headers = &attachment, .body = page }, .page, "" },
        .{ .{ .content_type = vml }, .failure, "" },
        .{ .{ .content_type = "text/jetpack+vml", .body = page }, .failure, "" },
        .{ .{ .content_type = html, .body = "<p>" }, .failure, "" },
        .{ .{ .content_type = html, .headers = &inline_file, .body = "<p>" }, .failure, "" },
        .{ .{ .content_type = html, .headers = &attachment, .body = "<p>" }, .file, "text/html" },
        .{ .{ .content_type = "application/xhtml+xml", .body = "<p>" }, .failure, "" },
        .{ .{ .content_type = "image/a+vml", .body = "<p>" }, .file, "image/a+vml" },
        .{ .{ .content_type = pdf, .body = "%PDF-" }, .file, pdf },
        .{ .{ .content_type = pdf }, .file, pdf },
        .{ .{ .status = 404, .content_type = pdf, .body = "%PDF-" }, .failure, "" },
        .{ .{ .status = 500, .content_type = pdf, .headers = &attachment, .body = "%PDF-" }, .failure, "" },
        .{ .{ .content_type = "", .body = "%PDF-" }, .file, pdf },
        .{ .{ .content_type = "", .body = "<html>" }, .failure, "" },
        .{ .{ .content_type = "" }, .failure, "" },
        .{ .{ .content_type = "", .headers = &attachment }, .file, "text/plain" },
        .{ .{ .content_type = pdf, .headers = &too_much }, .failure, "" },
        .{ .{ .status = 404 }, .failure, "" },
        .{ .{ .status = 204, .headers = &attachment, .body = page }, .nothing, "" },
        .{ .{ .status = 205 }, .nothing, "" },
        .{ .{ .status = 303, .location = "/" }, .redirect, "" },
        .{ .{ .status = 302, .body = page }, .page, "" },
        .{ .{ .status = 302, .content_type = pdf }, .file, pdf },
        .{ .{ .status = 200, .location = "/", .body = page }, .page, "" },
    }, 1..) |case, number| {
        errdefer std.debug.print("in case {d}\n", .{number});
        const meaning = try meaningOf(arena.allocator(), &case[0], "swiftui");
        try std.testing.expectEqual(case[1], std.meta.activeTag(meaning));
        if (meaning == .file) try std.testing.expectEqualStrings(case[2], meaning.file.media_type);
    }
}

test "what the headers say about the content" {
    const Case = struct { []const u8, []const u8, ?u64, ?[]const u8 };
    for ([_]Case{
        .{ "Content-Length", "10", 10, null },
        .{ "content-length", "-1", null, null },
        .{ "Content-Length", "99999999999999999999", null, null },
        .{ "ETag", "\"a\"", 5, "\"a\"" },
        .{ "ETag", "W/\"a\"", 5, null },
        .{ "Last-Modified", "Thu, 24 Dec 2026 10:00:00 GMT", 5, "Thu, 24 Dec 2026 10:00:00 GMT" },
        .{ "Content-Encoding", "gzip", null, null },
        .{ "Content-Encoding", "identity", 5, null },
    }) |case| {
        errdefer std.debug.print("{s}: {s}\n", .{ case[0], case[1] });
        var headers = [_]types.KeyValue{ .{ .key = case[0], .value = case[1] }, .{ .key = "Content-Length", .value = "5" } };
        const response = types.RouteResponse{ .headers = &headers };
        try std.testing.expectEqual(case[2], sizeOf(&response));
        try std.testing.expectEqualDeep(case[3], validatorOf(&response));
    }
    for ([_]struct { []const u8, ?ContentRange }{
        .{ "bytes 5-9/10", .{ .start = 5, .size = 10 } },
        .{ "Bytes 5-9/*", .{ .start = 5, .size = null } },
        .{ "bytes */10", .{ .start = null, .size = 10 } },
        .{ "bytes a-9/10", null },
        .{ "items 5-9/10", null },
        .{ "", null },
    }) |case| {
        var headers = [_]types.KeyValue{.{ .key = "Content-Range", .value = case[0] }};
        try std.testing.expectEqualDeep(case[1], ContentRange.read(&.{ .headers = &headers }));
    }
}
