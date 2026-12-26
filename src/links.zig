//! What a link does (client-spec 9.1; HTML, "Following hyperlinks"). The manifest says which elements are links.
const std = @import("std");
const Allocator = std.mem.Allocator;
const addresses = @import("addresses.zig");
const control_values = @import("control_values.zig");
const form_submission = @import("form_submission.zig");
const mock_host = @import("mock_host.zig");
const types = @import("types.zig");
const Visit = form_submission.Visit;
const MockHost = mock_host.MockHost;
const NodeID = types.NodeID;
const TabID = types.TabID;

/// How the client shows an entry that a script still has to make. The router of a page stops the `click` of a link, loads what the
/// next page needs, and only then calls `pushState()`. That can be another address than the one of the link, for example that of a
/// login, so the next new entry counts, whatever its address is.
pub const Awaited = struct {
    hint: types.PresentationHint,
    source: ?NodeID = null,
    /// Where the link leads. Null if only the script knows that.
    url: ?[]const u8 = null,
    /// The user has done something else since. From then on, only the address of the link still counts.
    has_moved_on: bool = false,

    pub fn deinit(self: Awaited, allocator: Allocator) void {
        if (self.url) |url| allocator.free(url);
    }

    pub fn isFor(self: *const Awaited, allocator: Allocator, url: []const u8) Allocator.Error!bool {
        if (!self.has_moved_on) return true;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        return switch (try mock_host.compareAddresses(arena.allocator(), url, self.url orelse return false)) {
            .same, .same_place => true,
            .same_page, .another => false,
        };
    }
};

/// A link whose `click` the page is about to hear
pub const Link = struct {
    opens: types.LinkOpens,
    /// As the page has written it. A script can take the link out of the page during its `click`, and it leads there all the same.
    address: ?[]const u8,

    pub fn deinit(self: Link, allocator: Allocator) void {
        if (self.address) |address| allocator.free(address);
    }
};

/// Who has clicked it
pub const Clicker = enum { user, script };

/// The page is about to hear the `click` of this element. Returns null if it is no link. From now on, a script can make the entry to
/// which the link leads, during the `click` or later.
pub fn begin(host: *MockHost, tab_id: TabID, node_id: NodeID) Allocator.Error!?Link {
    const allocator = host.allocator;
    var visit = Visit.begin(host, tab_id) orelse return null;
    defer visit.end();
    const node = visit.find(node_id) orelse return null;
    const spec = visit.page().specOf(node) orelse return null;
    if (!spec.isLink()) return null;
    const address = addressOf(spec, node);
    const arena = visit.arena.allocator();
    const url = if (address) |raw| try addresses.resolveOnPage(arena, raw, visit.tab.page.address()) else null;
    const link = Link{ .opens = spec.link_opens, .address = if (address) |raw| try allocator.dupe(u8, raw) else null };
    errdefer link.deinit(allocator);
    visit.tab.page.awaitEntry(allocator, if (link.opens != .push) null else .{
        .hint = .push,
        .source = node_id,
        .url = if (url) |full| try full.write(allocator) else null,
    });
    return link;
}

/// No script has stopped the `click`, so the link leads to its address. Without one, only a script knows what comes.
pub fn follow(host: *MockHost, tab_id: TabID, node_id: NodeID, link: Link, clicker: Clicker) Allocator.Error!void {
    var arena = std.heap.ArenaAllocator.init(host.allocator);
    defer arena.deinit();
    const url, const cause, const goes_outside = blk: {
        var visit = Visit.begin(host, tab_id) orelse return;
        defer visit.end();
        const page = visit.page();
        const node = visit.find(node_id);
        if (node) |known| if (page.isDisabled(known)) return;
        const written = if (node) |known| if (page.specOf(known)) |spec| addressOf(spec, known) else null else link.address;
        const url = try resolve(&visit, node, written orelse return) orelse return;
        visit.tab.page.awaitEntry(host.allocator, null);
        var cause = switch (clicker) {
            .user => mock_host.Cause{ .tap = visit.tab.tap_count, .moment = visit.tab.page.transitions.now },
            .script => host.causeOfPageLocked(visit.tab),
        };
        cause.source = node_id;
        cause.hint = if (link.opens == .push) .push else .none;
        break :blk .{ try url.write(arena.allocator()), cause, link.opens == .in_browser or !isWebsite(url) };
    };
    if (goes_outside) return host.openOutside(tab_id, url, .browser, null, cause.is_from_page);
    try form_submission.planAddress(host, tab_id, url, .if_same, cause);
}

/// The first attribute that is not blank
fn addressOf(spec: *const types.ElementDefinitionSpec, node: *const mock_host.MutableNode) ?[]const u8 {
    return for (spec.link_attributes) |name| {
        const text = node.getAttribute(name) orelse continue;
        if (std.mem.trim(u8, text, " \t\r\n\x0c").len > 0) break text;
    } else null;
}

fn isWebsite(url: addresses.Url) bool {
    return std.mem.eql(u8, url.scheme, "https") or std.mem.eql(u8, url.scheme, "http");
}

/// The full address, or null if a link cannot lead there (client-spec 5.3). Then the console says why nothing happens.
fn resolve(visit: *Visit, node: ?*const mock_host.MutableNode, raw: []const u8) Allocator.Error!?addresses.Url {
    const url = try addresses.resolveOnPage(visit.arena.allocator(), raw, visit.tab.page.address()) orelse {
        if (node) |known| try visit.sendError(known, "The link leads nowhere, because its address is not valid.", .{});
        return null;
    };
    if (url.credentials.len > 0) {
        if (node) |known| try visit.sendError(known, "The link leads nowhere, because its address has a user name or a password.", .{});
        return null;
    }
    if (isWebsite(url) or std.mem.eql(u8, url.scheme, "mailto") or std.mem.eql(u8, url.scheme, "tel")) return url;
    const scheme, const rest = control_values.shorten(url.scheme);
    if (node) |known| try visit.sendError(known, "The link leads nowhere, because it can only go to https:, http:, mailto: and tel:, and not to {s}{s}:.", .{ scheme, rest });
    return null;
}

// ============================================================================
// Unit Tests
// ============================================================================

const TestApp = @import("test_app.zig").TestApp;

const page_with_links = "<ScrollView id=\"page\">" ++
    "<NavigationLink id=\"push\" destination=\"/next\"/><NavigationLink id=\"other\" destination=\"/done\"/><NavigationLink id=\"code\" value=\"5\"/>" ++
    "<HyperlinkButton id=\"in place\" NavigateUri=\"/next\"/><Link id=\"browser\" destination=\" \" href=\"/next\"/><TextField id=\"name\"/><Button id=\"button\"/>" ++
    "<WebForm id=\"form\" action=\"/send\"><Button id=\"send\" type=\"submit\"/></WebForm><Text id=\"there\"/></ScrollView>";

fn open() !*TestApp {
    const app = try TestApp.open(page_with_links);
    app.page = page_with_links;
    app.shows_history = true;
    return app;
}

fn stopClicks(_: *TestApp, event: *const types.PageEvent) bool {
    return std.mem.eql(u8, event.name, "click");
}

test "a tap on a link is heard by the page, and leads to its address" {
    for ([_]struct { []const u8, []const u8 }{
        .{ "<NavigationLink id=\"a\" destination=\"next\"/>", "beforeunload window\nGET https://app.example/next \n> page https://app.example/next at 1 push\n" },
        .{ "<HyperlinkButton id=\"a\" NavigateUri=\"next\"/>", "beforeunload window\nGET https://app.example/next \n> page https://app.example/next at 1 \n" },
        .{ "<Link id=\"a\" destination=\"next\"/>", "> open https://app.example/next in the browser\n" },
        // The address of the page itself. The new one takes its place.
        .{ "<NavigationLink id=\"a\" destination=\"/\"/>", "beforeunload window\nGET https://app.example/ \n> page https://app.example/ at 0 replace\n" },
        // A place on the page is never a push, but another page of a router is.
        .{ "<VStack><NavigationLink id=\"a\" destination=\"#there\"/><Text id=\"there\"/></VStack>", "> the same page is now https://app.example/#there at 1 \npopstate window\nhashchange window\n" },
        .{ "<NavigationLink id=\"a\" destination=\"#/mail/5\"/>", "> the same page is now https://app.example/#/mail/5 at 1 push\npopstate window\nhashchange window\n" },
        // Other websites, a mail and a phone
        .{ "<NavigationLink id=\"a\" destination=\"https://bank.example/\"/>", "> open https://bank.example/ in the browser\n" },
        .{ "<HyperlinkButton id=\"a\" NavigateUri=\"https://bank.example/\"/>", "> open https://bank.example/ in the browser\n" },
        .{ "<NavigationLink id=\"a\" destination=\"mailto:ada@app.example\"/>", "> open mailto:ada@app.example in the browser\n" },
        .{ "<Link id=\"a\" destination=\"tel:+15551234567\"/>", "> open tel:+15551234567 in the browser\n" },
        // The first attribute that is not blank
        .{ "<Link id=\"a\" destination=\" \" href=\"/done\"/>", "> open https://app.example/done in the browser\n" },
        .{ "<NavigationLink id=\"a\" destination=\"\" href=\"/done\"/>", "" },
        .{ "<NavigationLink id=\"a\"/>", "" },
        // What nobody opens
        .{ "<NavigationLink id=\"a\" destination=\"javascript:void(0)\"/>", "> console: <NavigationLink id=\"a\">: The link leads nowhere, because it can only go to https:, http:, mailto: and tel:, and not to javascript:.\n" },
        .{ "<Link id=\"a\" destination=\"exampleapp://orders\"/>", "> console: <Link id=\"a\">: The link leads nowhere, because it can only go to https:, http:, mailto: and tel:, and not to exampleapp:.\n" },
        .{ "<Link id=\"a\" destination=\"https://bank.example@evil.example/\"/>", "> console: <Link id=\"a\">: The link leads nowhere, because its address has a user name or a password.\n" },
        .{ "<NavigationLink id=\"a\" destination=\"https://\"/>", "> console: <NavigationLink id=\"a\">: The link leads nowhere, because its address is not valid.\n" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        for ([_]Clicker{ .user, .script }) |clicker| {
            const app = try TestApp.open(case[0]);
            defer app.close();
            app.shows_history = true;
            app.is_page_listening = true;
            const node_id = app.find("a").id;
            switch (clicker) {
                .user => app.press("a"),
                .script => app.run("a", .click),
            }
            try std.testing.expectStringStartsWith(app.log.items, "click a\n");
            try std.testing.expectEqualStrings(case[1], app.log.items["click a\n".len..]);
            if (std.mem.indexOf(u8, case[1], " at ") != null) try std.testing.expectEqual(node_id, app.source);
        }
    }
}

test "a link that is disabled does nothing, and a stopped click leads nowhere" {
    for ([_][]const u8{ "disabled=\"\"", "aria-disabled=\"true\"" }) |attribute| {
        var buffer: [128]u8 = undefined;
        const app = try TestApp.open(try std.fmt.bufPrint(&buffer, "<NavigationLink id=\"a\" destination=\"/next\" {s}/>", .{attribute}));
        defer app.close();
        app.is_page_listening = true;
        app.press("a");
        app.run("a", .click);
        try app.expectLog("");
    }
    const app = try open();
    defer app.close();
    app.is_page_listening = true;
    app.script = stopClicks;
    for ([_][]const u8{ "push", "in place", "browser" }) |link| app.press(link);
    try app.expectLog("click push\nclick in place\nclick browser\n");
}

test "a new entry that a script makes after a stopped click belongs to the link" {
    const Step = union(enum) {
        /// The page stops it.
        tap: []const u8,
        types,
        key,
        /// The client sends more after a tap: the focus, a key that goes up, and events that come from no user.
        rest_of_the_tap,
        push: []const u8,
        change: []const u8,
        open: []const u8,
        swap: []const u8,
        place: []const u8,
        send_form,
        /// The server answers with 204, so the page stays.
        send_form_for_nothing,
        go: i64,
        app_opens: []const u8,

        fn take(self: @This(), app: *TestApp) void {
            switch (self) {
                .tap => |name| app.press(name),
                .types => app.typeInto("name", "Ada", false),
                .key => app.pressAnyKey(),
                .rest_of_the_tap => {
                    app.send(.{ .focus = null });
                    app.send(.{ .key = .{ .node_id = null, .key = "Enter", .code = "Enter", .is_down = false, .modifiers = 0 } });
                    app.send(.{ .custom_event = .{ .node_id = app.find("page").id, .name = "appear", .detail_json = null } });
                },
                .push => |url| app.runOnWindow(.@"history.pushState", &.{url}),
                .change => |url| app.runOnWindow(.@"history.replaceState", &.{url}),
                .open => |url| app.runOnWindow(.@"location.assign", &.{url}),
                .swap => |url| app.runOnWindow(.@"location.replace", &.{url}),
                .place => |name| app.runOnWindow(.@"location.hash", &.{name}),
                .send_form => app.run("form", .submit),
                .send_form_for_nothing => {
                    app.answers = &.{.{ .status = 204 }};
                    app.run("form", .submit);
                },
                .go => |delta| app.host.goHistory(app.tab_id, delta),
                .app_opens => |url| app.go(url),
            }
        }
    };
    for ([_]struct { steps: []const Step, hint: types.PresentationHint = .none, source: []const u8 = "" }{
        .{ .steps = &.{ .{ .tap = "push" }, .{ .push = "/next" } }, .hint = .push, .source = "push" },
        // Vue Router writes the address in another way, and changes the old entry first.
        .{ .steps = &.{ .{ .tap = "push" }, .{ .change = "/?from" }, .{ .push = "/./next" } }, .hint = .push, .source = "push" },
        // A guard sends the user to the login.
        .{ .steps = &.{ .{ .tap = "push" }, .rest_of_the_tap, .{ .push = "/login" } }, .hint = .push, .source = "push" },
        .{ .steps = &.{ .{ .tap = "push" }, .{ .open = "/done" } }, .hint = .push, .source = "push" },
        // Only one entry
        .{ .steps = &.{ .{ .tap = "push" }, .{ .push = "/next" }, .{ .push = "/done" } } },
        // Neither of these is a new entry.
        .{ .steps = &.{ .{ .tap = "push" }, .{ .swap = "#there" }, .{ .push = "/next" } }, .hint = .push, .source = "push" },
        // A place on the page is never a push, but it is the entry of the link.
        .{ .steps = &.{ .{ .tap = "push" }, .{ .place = "there" } }, .source = "push" },
        .{ .steps = &.{ .{ .tap = "push" }, .{ .push = "/#there" } }, .source = "push" },
        .{ .steps = &.{ .{ .tap = "push" }, .{ .push = "/#elsewhere" } }, .hint = .push, .source = "push" },
        .{ .steps = &.{ .{ .tap = "push" }, .{ .place = "there" }, .{ .push = "/next" } } },
        // Now the user does something else, so only the address of the link still counts.
        .{ .steps = &.{ .{ .tap = "push" }, .types, .{ .push = "/login" } } },
        .{ .steps = &.{ .{ .tap = "push" }, .types, .{ .push = "/login" }, .{ .push = "/next" } }, .hint = .push, .source = "push" },
        .{ .steps = &.{ .{ .tap = "push" }, .{ .tap = "button" }, .{ .open = "/next" } }, .hint = .push, .source = "push" },
        .{ .steps = &.{ .{ .tap = "push" }, .key, .{ .push = "/login" } }, .hint = .push, .source = "push" },
        // Another link takes its place.
        .{ .steps = &.{ .{ .tap = "push" }, .{ .tap = "other" }, .{ .push = "/login" } }, .hint = .push, .source = "other" },
        .{ .steps = &.{ .{ .tap = "push" }, .{ .tap = "in place" }, .{ .push = "/next" } } },
        .{ .steps = &.{ .{ .tap = "push" }, .{ .tap = "browser" }, .{ .push = "/next" } } },
        // Only the script knows where this one leads.
        .{ .steps = &.{ .{ .tap = "code" }, .{ .push = "/orders/5" } }, .hint = .push, .source = "code" },
        .{ .steps = &.{ .{ .tap = "code" }, .types, .{ .push = "/orders/5" } } },
        // A form, a step through the history, the app and another page end it.
        .{ .steps = &.{ .{ .tap = "push" }, .send_form } },
        .{ .steps = &.{ .{ .tap = "push" }, .send_form_for_nothing, .{ .push = "/next" } } },
        .{ .steps = &.{ .{ .push = "/?a" }, .{ .tap = "push" }, .{ .go = -1 }, .{ .push = "/next" } } },
        .{ .steps = &.{ .{ .tap = "push" }, .{ .app_opens = "/done" }, .{ .push = "/next" } } },
        .{ .steps = &.{ .{ .tap = "push" }, .{ .app_opens = "/done" }, .{ .go = -1 }, .{ .push = "/next" } } },
        // Nobody has tapped on a link.
        .{ .steps = &.{.{ .push = "/next" }} },
        .{ .steps = &.{ .{ .tap = "button" }, .{ .push = "/next" } } },
    }, 1..) |case, number| {
        errdefer std.debug.print("in case {d}\n", .{number});
        const app = try open();
        defer app.close();
        app.script = stopClicks;
        const source: ?NodeID = if (case.source.len > 0) app.find(case.source).id else null;
        for (case.steps) |step| step.take(app);
        try std.testing.expectEqual(case.hint, app.hint);
        try std.testing.expectEqual(source, app.source);
    }
}

test "a script can change what a link does while the page hears its click" {
    const Scripts = struct {
        fn remove(app: *TestApp) void {
            app.change(&.{.{ .remove_node = app.find("push").id }}) catch {};
        }
        fn move(app: *TestApp) void {
            app.setAttribute("push", "destination", "/done") catch {};
        }
        fn forget(app: *TestApp) void {
            app.setAttribute("push", "destination", "") catch {};
        }
        fn disable(app: *TestApp) void {
            app.setAttribute("push", "disabled", "") catch {};
        }
        fn goElsewhere(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"/done"});
        }
        fn pushToo(app: *TestApp) void {
            app.runOnWindow(.@"history.pushState", &.{"/?x"});
        }
        fn clickAgain(app: *TestApp) void {
            app.on = "click";
            app.then = clickAgain;
            app.run("push", .click);
        }
    };
    const next = "GET https://app.example/next \n> page https://app.example/next at 1 push\n";
    const done = "GET https://app.example/done \n> page https://app.example/done at 1 push\n";
    for ([_]struct { *const fn (*TestApp) void, []const u8 }{
        .{ Scripts.remove, next },
        .{ Scripts.move, done },
        .{ Scripts.forget, "" },
        .{ Scripts.disable, "" },
        // Of all that leads elsewhere, the last one counts.
        .{ Scripts.goElsewhere, next },
        .{ Scripts.pushToo, "> the same page is now https://app.example/?x at 1 push\nGET https://app.example/next \n> page https://app.example/next at 2 push\n" },
        .{ Scripts.clickAgain, next },
    }, 1..) |case, number| {
        errdefer std.debug.print("in case {d}\n", .{number});
        const app = try open();
        defer app.close();
        app.on, app.then = .{ "click", case[0] };
        app.press("push");
        try app.expectLog(case[1]);
    }
}

test "a link that a script clicks while the page loads makes a new entry, unlike an address that it opens" {
    const Scripts = struct {
        fn click(app: *TestApp) void {
            app.run("push", .click);
        }
        fn go(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"/next"});
        }
    };
    const start = "GET https://app.example/done \n> page https://app.example/done at 1 \nGET https://app.example/next \n> page https://app.example/next at ";
    for ([_]struct { *const fn (*TestApp) void, []const u8 }{ .{ Scripts.click, "2 push\n" }, .{ Scripts.go, "1 replace\n" } }) |case| {
        const app = try open();
        defer app.close();
        app.on, app.then = .{ "load", case[0] };
        app.go("/done");
        try std.testing.expectStringStartsWith(app.log.items, start);
        try std.testing.expectEqualStrings(case[1], app.log.items[start.len..]);
    }
}

test "the user can still choose another link while the page answers to the first one, but a script cannot" {
    for ([_]bool{ true, false }) |is_tap| {
        const app = try open();
        defer app.close();
        app.host.setTime(0);
        app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault", "900" });
        app.press("in place");
        app.log.clearRetainingCapacity();
        if (is_tap) app.press("other") else app.run("other", .click);
        app.host.advanceClock(900);
        const refused = "> console: Nothing goes to https://app.example/done, because the user has to answer first whether to leave the page.\n";
        const asks = refused ++ "> question before_unload from https://app.example\n";
        try app.expectLog(if (is_tap) "GET https://app.example/done \n> page https://app.example/done at 1 push\n" else asks);
    }
}

test "the client hears when a click is over, whatever comes of it" {
    const Case = struct { page: []const u8, answer: types.RouteResponse = .{ .body = "<Text>Done</Text>" }, log: []const u8 };
    for ([_]Case{
        // Another page
        .{
            .page = "<NavigationLink id=\"a\" destination=\"/next\"/>",
            .log = "> loads https://app.example/next as push by a\nGET https://app.example/next \n> page https://app.example/next\n> over: a\n",
        },
        .{
            .page = "<WebForm action=\"/send\"><Button id=\"a\" type=\"submit\"/></WebForm>",
            .log = "> loads https://app.example/send? by a\nGET https://app.example/send? \n> page https://app.example/send?\n> over: a\n",
        },
        // No page
        .{
            .page = "<NavigationLink id=\"a\" destination=\"/next\"/>",
            .answer = .{ .status = 204 },
            .log = "> loads https://app.example/next as push by a\nGET https://app.example/next \n> loads nothing: no_page\n> over: a\n",
        },
        .{
            .page = "<NavigationLink id=\"a\" destination=\"/next\"/>",
            .answer = .{ .content_type = "application/pdf" },
            .log = "> loads https://app.example/next as push by a\nGET https://app.example/next \n" ++
                "> file \"next\" application/pdf of null bytes from https://app.example/next\n> loads nothing: file\n> over: a\n",
        },
        // No request
        .{
            .page = "<WebForm action=\"/send\"><TextField id=\"name\" name=\"name\" required=\"\"/><Button id=\"a\" type=\"submit\"/></WebForm>",
            .log = "> wrong name: Empty\n> over: a\n",
        },
        .{
            .page = "<WebForm id=\"form\" method=\"dialog\"><Button id=\"a\" type=\"submit\" value=\"yes\"/></WebForm>",
            .log = "> dismiss form yes\n> over: a\n",
        },
        // A place on this page, and another website
        .{
            .page = "<VStack><NavigationLink id=\"a\" destination=\"#there\"/><Text id=\"there\"/></VStack>",
            .log = "> the same page is now https://app.example/#there\n> over: a\n",
        },
        .{ .page = "<Link id=\"a\" destination=\"https://bank.example/\"/>", .log = "> open https://bank.example/ in the browser\n> over: a\n" },
        // Nothing
        .{ .page = "<NavigationLink id=\"a\"/>", .log = "> over: a\n" },
        .{
            .page = "<Link id=\"a\" destination=\"https://\"/>",
            .log = "> console: <Link id=\"a\">: The link leads nowhere, because its address is not valid.\n> over: a\n",
        },
        .{ .page = "<NavigationLink id=\"a\" destination=\"/next\" disabled=\"\"/>", .log = "> over: a\n" },
        .{ .page = "<Button id=\"a\"/>", .log = "> over: a\n" },
    }, 1..) |case, number| {
        errdefer std.debug.print("in case {d}\n", .{number});
        const app = try TestApp.open(case.page);
        defer app.close();
        app.shows_loading, app.shows_clicks = .{ true, true };
        app.answers = &.{case.answer};
        app.press("a");
        try app.expectLog(case.log);
    }
}

test "the client hears that a click is over although the server still works, or the element is gone" {
    const app = try open();
    defer app.close();
    app.shows_history = false;
    app.shows_loading, app.shows_clicks, app.answers_later = .{ true, true, true };
    app.press("in place");
    try app.expectLog("> loads https://app.example/next by in place\nGET https://app.example/next \n> over: in place\n");
    _ = try app.answerNow();
    try app.expectLog("> page https://app.example/next\n");
    app.send(.{ .activate = 4711 });
    try app.expectLog("> over: nobody\n");
    // There is no such tab.
    app.host.dispatchInput(app.tab_id + 1, &.{ .activate = 1 }, null);
    try app.expectLog("");
}

test "a click is over when its scripts are, and only one of the user counts" {
    const Scripts = struct {
        fn change(app: *TestApp) void {
            app.setAttribute("push", "label", "Next") catch {};
        }
        fn goElsewhere(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"/done"});
            change(app);
        }
        fn push(app: *TestApp) void {
            app.runOnWindow(.@"history.pushState", &.{"/?x"});
        }
        fn remove(app: *TestApp) void {
            app.change(&.{.{ .remove_node = app.find("push").id }}) catch {};
        }
        fn click(app: *TestApp) void {
            app.run("browser", .click);
        }
        /// The client sends another tap before the first one is over.
        fn press(app: *TestApp) void {
            app.on, app.then = .{ "click", goElsewhere };
            app.press("button");
            change(app);
        }
        fn letAppGo(app: *TestApp) void {
            app.go("/done");
        }
        fn close(app: *TestApp) void {
            app.host.closeTab(app.tab_id, false);
        }
        /// Only the script that hears it first stops the click.
        fn stop(app: *TestApp, event: *const types.PageEvent) bool {
            return std.mem.eql(u8, event.name, "click") and app.used.contains(event.node_id);
        }
    };
    const done = "GET https://app.example/done \n> page https://app.example/done\n";
    for ([_]struct { *const fn (*TestApp) void, []const u8 }{
        .{ Scripts.change, "> push changes\n> over: push\n" },
        .{ Scripts.goElsewhere, "> push changes\n" ++ done ++ "> over: push\n" },
        .{ Scripts.push, "> the same page is now https://app.example/?x\n> over: push\n" },
        .{ Scripts.remove, "> over: push\n" },
        .{ Scripts.click, "> open https://app.example/next in the browser\n> over: push\n" },
        .{ Scripts.press, "> push changes\n> push changes\n" ++ done ++ "> over: button\n> over: push\n" },
        .{ Scripts.letAppGo, done ++ "> over: push\n" },
        .{ Scripts.close, "> the tab is gone\n" },
    }, 1..) |case, number| {
        errdefer std.debug.print("in case {d}\n", .{number});
        const app = try open();
        defer app.close();
        app.shows_history = false;
        app.shows_clicks, app.shows_changes = .{ true, true };
        app.on, app.then, app.script = .{ "click", case[0], Scripts.stop };
        app.press("push");
        try app.expectLog(case[1]);
        // A script has clicked, and not the user.
        if (number != 8) app.run("button", .click);
        try app.expectLog("");
    }
}

test "a click is not over as long as its script waits for the answer to a dialog" {
    const Scripts = struct {
        fn ask(app: *TestApp) void {
            app.openDialog(1);
            app.after_answer = goOn;
        }
        fn askTwice(app: *TestApp) void {
            app.openDialog(1);
            app.after_answer = ask;
        }
        fn goOn(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"/done"});
            app.setAttribute("push", "label", "Next") catch {};
        }
    };
    const question = "> question confirm from https://app.example\n";
    const done = "GET https://app.example/done \n> page https://app.example/done\n";
    const app = try open();
    defer app.close();
    app.shows_history = false;
    app.shows_clicks, app.shows_changes = .{ true, true };
    app.script = stopClicks;

    // The rest of the script belongs to the click, too. Meanwhile, another one has to wait.
    app.on, app.then = .{ "click", Scripts.askTwice };
    app.press("push");
    app.press("button");
    try app.expectLog(question);
    app.answerQuestion(true);
    try app.expectLog(question);
    app.answerQuestion(false);
    try app.expectLog("> push changes\n" ++ done ++ "> over: push\n> over: button\n");

    // Nobody answers any more, because the page goes away.
    app.host.goHistory(app.tab_id, -1);
    app.on, app.then = .{ "click", Scripts.ask };
    app.press("push");
    try app.expectLog("> page https://app.example/\n" ++ question);
    app.go("/done");
    try app.expectLog("GET https://app.example/done \n> forget the dialog\n> page https://app.example/done\n> over: push\n");

    // The dialog belongs to the next page.
    app.host.goHistory(app.tab_id, -1);
    app.script = null;
    app.on, app.then = .{ "load", Scripts.ask };
    app.press("in place");
    try app.expectLog("> page https://app.example/\nGET https://app.example/next \n> page https://app.example/next\n" ++ question ++ "> over: in place\n");

    // Nothing comes after the end of the tab.
    app.go("/");
    app.log.clearRetainingCapacity();
    app.script = stopClicks;
    app.on, app.then = .{ "click", Scripts.ask };
    app.press("push");
    app.host.closeTab(app.tab_id, false);
    try app.expectLog(question ++ "> forget the dialog\n> the tab is gone\n");
}

test "a question of the engine does not hold the end of a click up" {
    const app = try open();
    defer app.close();
    app.shows_history = false;
    app.shows_loading, app.shows_clicks = .{ true, true };
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault", "0" });
    app.pressAnyKey();
    app.log.clearRetainingCapacity();
    const asks = "> question before_unload from https://app.example\n> over: in place\n";
    app.press("in place");
    try app.expectLog(asks);
    app.answerQuestion(false);
    try app.expectLog("");
    app.press("in place");
    try app.expectLog(asks);
    app.answerQuestion(true);
    try app.expectLog("> loads https://app.example/next by in place\nGET https://app.example/next \n> page https://app.example/next\n> can ask: -1\n");
}

test "one tap is only good for one website, one window, one mail or one file" {
    const page = "<VStack><Button id=\"button\"/><Link id=\"news\" destination=\"https://news.example/\"/>" ++
        "<WebForm id=\"window\" target=\"print\" action=\"/next\"><TextField name=\"a\" value=\"1\"/></WebForm>" ++
        "<WebForm id=\"mail\" action=\"mailto:ada@app.example\"><TextField name=\"a\" value=\"1\"/></WebForm></VStack>";
    const Scripts = struct {
        fn website(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"https://bank.example/"});
        }
        fn link(app: *TestApp) void {
            app.run("news", .click);
        }
        fn window(app: *TestApp) void {
            app.run("window", .submit);
        }
        fn openWindow(app: *TestApp) void {
            app.runOnWindow(.@"window.open", &.{"/done"});
        }
        fn mail(app: *TestApp) void {
            app.run("mail", .submit);
        }
        fn redirect(app: *TestApp) void {
            app.answers = &.{.{ .status = 302, .location = "https://bank.example/" }};
            app.runOnWindow(.@"location.assign", &.{"/next"});
        }
        fn file(app: *TestApp) void {
            app.answers = &.{.{ .content_type = "application/pdf" }};
            app.runOnWindow(.@"location.assign", &.{"/next"});
        }
    };
    const ways = [_]struct { *const fn (*TestApp) void, []const u8 }{
        .{ Scripts.website, "> open https://bank.example/ in the browser" },
        .{ Scripts.link, "> open https://news.example/ in the browser" },
        .{ Scripts.window, "> open https://app.example/next?a=1 in the new_window print" },
        .{ Scripts.openWindow, "> open https://app.example/done in the new_window" },
        .{ Scripts.mail, "> open mailto:ada@app.example?a=1 in the browser" },
        .{ Scripts.redirect, "GET https://app.example/next \n> open https://bank.example/ in the browser" },
        .{ Scripts.file, "GET https://app.example/next \n> file \"next\" application/pdf of null bytes from https://app.example/next" },
    };
    const allocator = std.testing.allocator;
    for (ways, 0..) |first, i| for (ways, 0..) |second, j| {
        errdefer std.debug.print("first {d}, then {d}\n", .{ i, j });
        const app = try TestApp.open(page);
        defer app.close();
        app.shows_taps = true;
        app.press("button");
        for ([_]@TypeOf(first){ first, second }) |way| way[0](app);
        const expected = try std.fmt.allocPrint(allocator, "{s}\n{s}, without a tap\n", .{ first[1], second[1] });
        defer allocator.free(expected);
        try app.expectLog(expected);
    };
    // The tap can also be the one on the link.
    const app = try TestApp.open(page);
    defer app.close();
    app.shows_taps = true;
    app.press("news");
    Scripts.website(app);
    try app.expectLog("> open https://news.example/ in the browser\n> open https://bank.example/ in the browser, without a tap\n");
}

test "a script opens a window, and says how large it is" {
    const app = try TestApp.open("<Button id=\"button\"/>");
    defer app.close();
    app.shows_taps = true;
    app.shows_loading = true;
    const size = "width=400,height=600";
    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{ "/print", "print", size }, "> open https://app.example/print in the new_window print with " ++ size ++ "\n" },
        // Everything else is up to the app.
        .{ &.{ "/print", "Print", " Width = 400 ; popup, noopener" }, "> open https://app.example/print in the new_window Print with  Width = 400 ; popup, noopener\n" },
        .{ &.{ "print?a#b", "_BLANK", size }, "> open https://app.example/print?a#b in the new_window with " ++ size ++ "\n" },
        .{ &.{ "/print", "" }, "> open https://app.example/print in the new_window\n" },
        .{ &.{"/print"}, "> open https://app.example/print in the new_window\n" },
        .{ &.{ "https://bank.example/", "bank", size }, "> open https://bank.example/ in the browser with " ++ size ++ "\n" },
        .{ &.{ "mailto:ada@app.example", "_blank" }, "> open mailto:ada@app.example in the browser\n" },
        // This is the window itself.
        .{ &.{ "/next", "_self", size }, "> loads https://app.example/next\nGET https://app.example/next \n> page https://app.example/next\n" },
        .{ &.{ "/done", "_TOP" }, "> loads https://app.example/done\nGET https://app.example/done \n> page https://app.example/done\n" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[1]});
        app.pressAnyKey();
        app.runOnWindow(.@"window.open", case[0]);
        try app.expectLog(case[1]);
    }
    try app.expectRunOnWindow("SyntaxError", .@"window.open", &.{"https://"});
    try app.expectLog("");
}

test "a window that a script opens does not end what the tab loads" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.shows_loading = true;
    app.meanwhile = struct {
        fn run(self: *TestApp) void {
            for ([_][]const u8{ "/print", "https://bank.example/" }) |url| self.runOnWindow(.@"window.open", &.{url});
        }
    }.run;
    app.go("/next");
    try app.expectLog("> loads https://app.example/next\nGET https://app.example/next \n> open https://app.example/print in the new_window\n" ++
        "> open https://bank.example/ in the browser\n> page https://app.example/next\n");
}

test "an app can say how the client shows an address" {
    const app = try open();
    defer app.close();
    app.log.clearRetainingCapacity();
    for ([_]types.PresentationHint{ .none, .push, .sheet, .replace, .pop_to_root }, 0..) |hint, number| {
        var buffer: [64]u8 = undefined;
        app.host.navigate(app.tab_id, try std.fmt.bufPrint(&buffer, "https://app.example/next?{d}", .{number}), hint);
        try std.testing.expectEqual(hint, app.hint);
        try std.testing.expectEqual(null, app.source);
    }
    try app.expectEntries("[/next?4]");
    app.host.navigate(app.tab_id, "#there", .push);
    try std.testing.expectEqual(.none, app.hint);
}

test "a form names the button that has sent it" {
    const app = try open();
    defer app.close();
    const button = app.find("send").id;
    app.press("send");
    try std.testing.expectEqual(button, app.source);
    app.host.goHistory(app.tab_id, -1);
    try std.testing.expectEqual(null, app.source);
    app.run("form", .submit);
    try std.testing.expectEqual(null, app.source);
}

test "following a link survives running out of memory" {
    const Steps = struct {
        fn load(host: *MockHost, tab_id: TabID) void {
            host.registerDialectManifest(&@import("vml_custom_elements.zig").test_manifest) catch return;
            _ = host.loadVML(tab_id, "https://app.example/", "<VStack><NavigationLink destination=\"/next\"/><Link href=\"javascript:a\"/></VStack>", false) catch return;
        }
        fn tap(host: *MockHost, tab_id: TabID) void {
            const page = &host.tabs.getPtr(tab_id).?.page;
            const root = page.tree.nodes.getPtr(page.tree.root_id.?).?;
            for (root.child_ids.items) |id| host.dispatchInput(tab_id, &.{ .activate = id }, null);
            _ = host.changeAddress(tab_id, "/next", .push, .{ .is_from_page = true }) catch return;
        }
    };
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{}, Steps.load);
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{Steps.load}, Steps.tap);
}
