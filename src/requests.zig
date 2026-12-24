//! What a navigation asks a server for, and what its answer means (client-spec 4.5 and 9.1).
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const addresses = @import("addresses.zig");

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
    };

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
        for ([_][]const u8{ self.content.url, self.content.content_type, self.content.body }) |text| allocator.free(text);
        types.freeStringSlice(allocator, self.content.secrets);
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

    /// Asks for another address of the same page, or returns null if it is not valid.
    pub fn moved(self: *const Request, url: []const u8) Allocator.Error!?*Request {
        const next = try self.redirected(303, url) orelse return null;
        // It is still the query that the form has written.
        const is_same_query = std.mem.eql(u8, withoutFragment(next.content.url), withoutFragment(self.content.url));
        if (is_same_query) next.content.has_secret_query = self.content.has_secret_query;
        return next;
    }

    /// The next request after a redirect, or null if its address is not valid. After most of them, the data stays behind.
    pub fn redirected(self: *const Request, status: u16, location: []const u8) Allocator.Error!?*Request {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const target = try addresses.resolveOnPage(arena.allocator(), location, self.content.url) orelse return null;
        var next = self.content;
        next.url = try target.write(arena.allocator());
        // A server can write the password into the new address, too.
        next.has_secret_query = target.query != null and try containsSecret(arena.allocator(), target.query.?, next.secrets);
        if (status != 307 and status != 308) {
            next.method = .get;
            next.content_type = "";
            next.body = "";
        }
        return try create(self.allocator, next);
    }
};

pub fn withoutFragment(url: []const u8) []const u8 {
    return url[0 .. std.mem.indexOfScalar(u8, url, '#') orelse url.len];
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

pub const Meaning = enum {
    /// The tab shows it, whatever its status is.
    page,
    /// Nothing on the screen changes.
    nothing,
    redirect,
    /// There is nothing to show, or it is no VML.
    no_page,
};

pub fn meaningOf(response: *const types.RouteResponse) Meaning {
    switch (response.status) {
        204, 205 => return .nothing,
        301, 302, 303, 307, 308 => if (response.location != null) return .redirect,
        else => {},
    }
    return if (response.body.len > 0 and isVML(response.content_type)) .page else .no_page;
}

fn isVML(content_type: ?[]const u8) bool {
    const written = content_type orelse return true;
    const end = std.mem.indexOfScalar(u8, written, ';') orelse written.len;
    const media_type = std.mem.trim(u8, written[0..end], " \t");
    if (!std.ascii.endsWithIgnoreCase(media_type, "+vml")) return false;
    return std.ascii.startsWithIgnoreCase(media_type, "text/") or std.ascii.startsWithIgnoreCase(media_type, "application/");
}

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

test "what an answer means" {
    const cases = [_]struct { types.RouteResponse, Meaning }{
        .{ .{ .body = "<Text/>" }, .page },
        .{ .{ .status = 422, .content_type = "Text/SwiftUI+VML; charset=utf-8", .body = "<Text/>" }, .page },
        .{ .{ .content_type = "application/swiftui+vml", .body = "<Text/>" }, .page },
        .{ .{ .content_type = "text/html", .body = "<p>" }, .no_page },
        .{ .{ .content_type = "image/a+vml", .body = "<p>" }, .no_page },
        .{ .{ .status = 404 }, .no_page },
        .{ .{ .status = 204, .body = "<Text/>" }, .nothing },
        .{ .{ .status = 205 }, .nothing },
        .{ .{ .status = 303, .location = "/" }, .redirect },
        .{ .{ .status = 302, .body = "<Text/>" }, .page },
        .{ .{ .status = 200, .location = "/", .body = "<Text/>" }, .page },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], meaningOf(&case[0]));
}
