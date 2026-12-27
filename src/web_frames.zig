//! A website inside of a page, as in an `<iframe>` (client-spec 8.2). A web view of the client shows it, because this engine only knows VML. The
//! engine says whether the page may show it, and what the web view needs to go on by the same rules: at each redirect and each link inside.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const addresses = @import("addresses.zig");
const content_policy = @import("content_policy.zig");
const mock_host = @import("mock_host.zig");
const resources = @import("resources.zig");
const MockHost = mock_host.MockHost;

/// What the client needs to show the website at `written` in the element `node_id`. Null if the page may not show it. Then the console says why.
/// Nothing goes out for it. The caller owns the result.
pub fn open(host: *MockHost, allocator: Allocator, tab_id: types.TabID, node_id: types.NodeID, written: []const u8) mock_host.HostError!?types.WebFrame {
    const page = try resources.requestOfPage(host, tab_id, node_id) orelse {
        // Without an engine, nobody forbids anything.
        return if (host.mode == .programmatic) try (types.WebFrame{ .url = written }).clone(allocator) else null;
    };
    defer page.release();
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const policy = page.content.policy;
    const own = (try addresses.resolveOnPage(arena, page.content.url, "")).?;
    const reason = blk: {
        var url = try addresses.resolveOnPage(arena, written, page.content.url) orelse break :blk "the address is not valid";
        if (std.mem.eql(u8, url.scheme, "http") and !url.isOnThisComputer() and content_policy.needsHttps(policy)) url.scheme = "https";
        if (resources.refusalOfAddress(own, url)) |reason| break :blk reason;
        if (try content_policy.findRefusal(arena, policy, .frame, own, url, false)) |refusal| break :blk try refusal.explain(arena);
        return try (types.WebFrame{
            .url = try url.write(arena),
            .policy = try content_policy.forFrames(arena, policy),
            .referrer_policy = page.content.referrer_policy,
        }).clone(allocator);
    };
    host.emitConsole(tab_id, .@"error", try std.fmt.allocPrint(arena, "The website {s} is not shown: {s}.", .{ try resources.show(arena, written), reason }));
    return null;
}

// ============================================================================
// Tests
// ============================================================================

const TestApp = @import("test_app.zig").TestApp;

const web_page = "<vml><body><VStack><WebView id=\"web\"/></VStack></body></vml>";

fn says(key: []const u8, value: []const u8) types.KeyValue {
    return .{ .key = key, .value = value };
}

/// What the client gets for an address on this page, in one line. `no` if nothing.
fn expectFrame(app: *TestApp, node_id: types.NodeID, url: []const u8, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    var frame = try open(app.host, allocator, app.tab_id, node_id, url) orelse return std.testing.expectEqualStrings(expected, "no");
    defer frame.deinit(allocator);
    const line = try std.fmt.allocPrint(allocator, "{s} [{s}] [{s}]", .{ frame.url, frame.policy, frame.referrer_policy });
    defer allocator.free(line);
    try std.testing.expectEqualStrings(expected, line);
}

const parcels = "https://parcels.example";

test "a page can show a website, if its server and the address allow it" {
    const not_shown = " is not shown: ";
    const not_allowed = "the server of the page does not allow it (";
    const by_policy = " in Content-Security-Policy).\n";
    for ([_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ "", parcels ++ "/track/42?a=1#map", parcels ++ "/track/42?a=1#map [] []", "" },
        .{ "", "/help.html", "https://app.example/help.html [] []", "" },
        .{ "frame-src " ++ parcels, parcels ++ "/", parcels ++ "/ [frame-src " ++ parcels ++ "] []", "" },
        // The first one that is there counts.
        .{ "default-src 'none'; child-src 'none'; frame-src https:", parcels, parcels ++ "/ [frame-src https:] []", "" },
        .{ "default-src 'none'; child-src https:", parcels, parcels ++ "/ [frame-src https:] []", "" },
        .{ "default-src 'self'", "/a", "https://app.example/a [frame-src 'self'] []", "" },
        .{ "default-src 'self'", parcels, "no", parcels ++ not_shown ++ not_allowed ++ "default-src 'self'" ++ by_policy },
        .{ "frame-src *, child-src 'none'", parcels, "no", parcels ++ not_shown ++ not_allowed ++ "child-src 'none'" ++ by_policy },
        .{ "", "http://parcels.example/", "no", "http://parcels.example/" ++ not_shown ++ "the address needs https:.\n" },
        .{ "upgrade-insecure-requests", "http://parcels.example/", parcels ++ "/ [upgrade-insecure-requests] []", "" },
        .{ "upgrade-insecure-requests; frame-src 'self'", "http://parcels.example/", "no", "http://parcels.example/" ++ not_shown ++ not_allowed ++ "frame-src 'self'" ++ by_policy },
        .{ "upgrade-insecure-requests", "http://localhost/", "no", "http://localhost/" ++ not_shown ++ "the address needs https:.\n" },
        .{ "frame-src *", "javascript:alert(1)", "no", "javascript:alert(1)" ++ not_shown ++ "the address needs https:.\n" },
        .{ "frame-src data:", "data:text/html,a", "no", "data:text/html,a" ++ not_shown ++ "the address needs https:.\n" },
        .{ "", "about:blank", "no", "about:blank" ++ not_shown ++ "the address needs https:.\n" },
        .{ "", "file:///etc/passwd", "no", "file:///etc/passwd" ++ not_shown ++ "the address needs https:.\n" },
        .{ "", "https://[", "no", "https://[" ++ not_shown ++ "the address is not valid.\n" },
        .{ "", "https://192.168.0.1/", "no", "https://192.168.0.1/" ++ not_shown ++ "a page must not load anything from the network of the user.\n" },
        .{ "", "https://ada:secret@parcels.example/", "no", parcels ++ "/" ++ not_shown ++ "an address must not have a user name or a password.\n" },
    }) |case| {
        errdefer std.debug.print("{s}: {s}\n", .{ case[0], case[1] });
        const app = try TestApp.openWith(&.{says("Content-Security-Policy", case[0])}, web_page);
        defer app.close();
        try expectFrame(app, app.find("web").id, case[1], case[2]);
        const message = if (case[3].len == 0) "" else try std.mem.concat(std.testing.allocator, u8, &.{ "> console: The website ", case[3] });
        defer std.testing.allocator.free(message);
        try app.expectLog(message);
    }
}

test "the web view hears how the page treats its referrer" {
    for ([_]struct { []const types.KeyValue, []const u8 }{
        .{ &.{says("Referrer-Policy", "no-referrer")}, "no-referrer" },
        // The last one that is known counts.
        .{ &.{says("referrer-policy", "no-referrer, Same-Origin , new-one")}, "same-origin" },
        .{ &.{ says("Referrer-Policy", "origin"), says("Referrer-Policy", "unsafe-url") }, "unsafe-url" },
        .{ &.{says("Referrer-Policy", "never\"><script>")}, "" },
    }) |case| {
        const app = try TestApp.openWith(case[0], web_page);
        defer app.close();
        const expected = try std.fmt.allocPrint(std.testing.allocator, parcels ++ "/ [] [{s}]", .{case[1]});
        defer std.testing.allocator.free(expected);
        try expectFrame(app, app.find("web").id, parcels, expected);
    }
}

test "a covered page keeps its own rules for websites, and without a page there is none" {
    const app = try TestApp.openWith(&.{ says("Content-Security-Policy", "frame-src 'self'"), says("Referrer-Policy", "origin") }, web_page);
    defer app.close();
    const web = app.find("web").id;
    app.answers = &.{.{ .body = "<WebView id=\"next\"/>" }};
    app.push("/next");
    app.log.clearRetainingCapacity();
    try expectFrame(app, web, "/a", "https://app.example/a [frame-src 'self'] [origin]");
    try expectFrame(app, app.find("next").id, parcels, parcels ++ "/ [] []");
    // Nobody shows this element any more.
    try expectFrame(app, 999, parcels, "no");
    try app.expectLog("");
    try std.testing.expectError(error.NoSuchTab, open(app.host, std.testing.allocator, 99, web, parcels));

    // A screen of the app has no website, because nobody would say what it may do.
    app.tab_id = try app.host.createTab(null, null);
    app.log.clearRetainingCapacity();
    try expectFrame(app, 0, parcels, "no");
    try app.expectLog("");
}

test "during development, a website can also come from a server on this computer" {
    const app = try TestApp.open(web_page);
    defer app.close();
    try app.own(&.{"http://localhost:4000"});
    _ = try app.host.loadVML(app.tab_id, "http://localhost:4000/", web_page, false);
    const web = app.find("web").id;
    try expectFrame(app, web, "/help", "http://localhost:4000/help [] []");
    try expectFrame(app, web, "http://localhost:5000/", "http://localhost:5000/ [] []");
    try expectFrame(app, web, parcels, parcels ++ "/ [] []");
    app.log.clearRetainingCapacity();
}

test "without an engine, a client shows every website" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .programmatic, "swiftui", .none);
    defer host.destroy();
    host.start();
    const tab_id = try host.createTab(null, null);
    var frame = (try open(host, allocator, tab_id, 7, "http://any.example")).?;
    defer frame.deinit(allocator);
    try std.testing.expectEqualDeep(types.WebFrame{ .url = "http://any.example" }, frame);
    host.shutdown();
    try std.testing.expectError(error.HostShutdown, open(host, allocator, tab_id, 7, "a"));
}

test "a website for a page survives running out of memory" {
    const Steps = struct {
        fn serve(_: ?*anyopaque, allocator: Allocator, _: []const u8) Allocator.Error!?[]u8 {
            const headers = [_]types.KeyValue{ says("Content-Security-Policy", "frame-src https:"), says("Referrer-Policy", "origin") };
            return try mock_host.encodeRouteResponse(allocator, &.{ .headers = @constCast(&headers), .body = "<WebView/>" });
        }
        fn load(host: *MockHost, tab_id: types.TabID) void {
            host.registerDynamicRoute("/", .{ .zig = .{ .func = serve } }, false) catch return;
            host.navigate(tab_id, "https://app.example/", .none);
        }
        fn ask(host: *MockHost, tab_id: types.TabID) void {
            var frame = open(host, host.allocator, tab_id, 0, "/a") catch return orelse return;
            defer frame.deinit(host.allocator);
            std.testing.expectEqualStrings("https://app.example/a", frame.url) catch @panic("a wrong answer");
            if (open(host, host.allocator, tab_id, 0, "http://a.example/") catch null) |_| @panic("a wrong answer");
        }
    };
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{Steps.load}, Steps.ask);
}
