//! An app can have a stack in each of its tabs, but there is only one history (client-spec 9.1). As in a browser, a new page drops
//! all entries after the current one. Another stack can still show some of them, so the engine keeps those outside of the history.
//!
//! These are the tests for that. `returnToEntry`, `forgetEntry` and what the history does are in `mock_host.zig`.
const std = @import("std");
const types = @import("types.zig");
const mock_host = @import("mock_host.zig");
const MockHost = mock_host.MockHost;
const TestApp = @import("test_app.zig").TestApp;

const form = "<VStack><TextField id=\"name\" value=\"\"/></VStack>";

/// The first page is the inbox. Every page has a text field.
fn openStacks() !*TestApp {
    const app = try TestApp.open(form);
    errdefer app.close();
    app.host.setTime(0);
    app.shows_history = true;
    app.page = form;
    for ([_][]const u8{ "/mail", "/other", "/profile", "/password", "/about", "/page" }) |path| {
        try app.host.registerDynamicRoute(path, .{ .zig = .{ .func = TestApp.onRequest, .ctx = app } }, false);
    }
    return app;
}

/// In the inbox, the user has opened a mail. In the settings, they have opened the profile, changed the name, and gone on to the
/// password. Back in the inbox, they have opened another mail. So the history has lost two entries.
fn openWithTwoOutside() !*TestApp {
    const app = try openStacks();
    errdefer app.close();
    app.go("/mail");
    app.go("/profile");
    app.typeInto("name", "Ada", true);
    app.go("/password");
    app.returnTo("/mail", &.{});
    app.go("/other");
    try app.expectEntries("/ /mail [/other] + /profile /password");
    app.log.clearRetainingCapacity();
    return app;
}

test "a page that another stack still shows comes back as the user has left it" {
    const app = try openStacks();
    defer app.close();
    // In the inbox, the user opens a mail. In the settings, they open the profile and change the name.
    app.go("/mail");
    app.go("/profile");
    app.typeInto("name", "Ada", true);
    // In the inbox, they go back to the list and open another mail.
    app.returnTo("/mail", &.{});
    app.returnTo("/", &.{"/mail"});
    app.go("/other");
    try app.expectEntries("/ [/other] + /profile");
    app.log.clearRetainingCapacity();
    app.returnTo("/profile", &.{});
    try app.expectLog("> page again https://app.example/profile at 2 \n");
    try app.expectText("name", "Ada");
    try app.expectEntries("/ /other [/profile]");
}

test "the same in one document, whose entries a script has made" {
    const app = try openStacks();
    defer app.close();
    app.is_page_listening = true;
    app.runOnWindow(.@"history.pushState", &.{"/mail"});
    app.runOnWindow(.@"history.pushState", &.{"/profile"});
    app.typeInto("name", "Ada", true);
    app.returnTo("/mail", &.{});
    app.returnTo("/", &.{"/mail"});
    app.runOnWindow(.@"history.pushState", &.{"/other"});
    try app.expectEntries("/ [/other] + /profile");
    app.log.clearRetainingCapacity();
    // It is the same page, so it stays in front, and its script hears `popstate`.
    app.returnTo("/profile", &.{});
    try app.expectLog("> the same page is now https://app.example/profile at 2 \npopstate window\n");
    try app.expectText("name", "Ada");
    try app.expectEntries("/ /other [/profile]");
    app.runOnWindow(.@"history.back", &.{});
    try app.expectLog("> still the page https://app.example/other at 1 \npopstate window\n");
}

test "the user goes back in a stack whose entries are outside of the history" {
    const app = try openWithTwoOutside();
    defer app.close();
    app.returnTo("/password", &.{});
    try app.expectEntries("/ /mail /other [/password] + /profile");
    // The entry takes the place of the one that the user leaves. So `history.back()` does not lead there again.
    app.returnTo("/profile", &.{"/password"});
    try app.expectEntries("/ /mail /other [/profile]");
    try app.expectText("name", "Ada");
    // Settings showed the first mail before. The step goes over the other mail, which the inbox still shows.
    app.returnTo("/mail", &.{"/profile"});
    try app.expectEntries("/ [/mail] /other /profile");
    app.go("/about");
    try app.expectEntries("/ /mail [/about] + /other");
    try app.expectLog("> page again https://app.example/password at 3 \n> page again https://app.example/profile at 3 \n> page again https://app.example/mail at 1 \n" ++
        "GET https://app.example/about \n> page https://app.example/about at 2 \n");
}

test "an entry comes back as often as the user goes to it" {
    const app = try openWithTwoOutside();
    defer app.close();
    for ([_][]const u8{ "/page?1", "/page?2" }) |path| {
        app.returnTo("/password", &.{});
        app.returnTo("/other", &.{});
        app.go(path);
    }
    try app.expectEntries("/ /mail /other [/page?2] + /profile /page?1 /password");
    // The client can call twice before it hears of the first time.
    app.log.clearRetainingCapacity();
    app.returnTo("/profile", &.{});
    app.returnTo("/profile", &.{});
    try app.expectLog("> page again https://app.example/profile at 4 \n> still the page https://app.example/profile at 4 \n");
    try app.expectEntries("/ /mail /other /page?2 [/profile] + /page?1 /password");
}

test "one question for all pages that the user leaves, also for those outside of the history" {
    const app = try openStacks();
    defer app.close();
    app.is_page_listening = true;
    app.go("/mail");
    for ([_][]const u8{ "/profile", "/password" }) |path| {
        app.push(path);
        app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
        app.typeInto("name", "Ada", true);
    }
    app.log.clearRetainingCapacity();
    app.returnTo("/mail", &.{});
    try app.expectLog("beforeunload window\n> page again https://app.example/mail at 1 \n> can ask: 2\n");
    // Nobody asks about them, because the settings still show them. But they count when the window closes.
    app.go("/other");
    try app.expectLog("beforeunload window\nGET https://app.example/other \n> page https://app.example/other at 2 \n> can ask: 2147483647\n");
    app.host.closeTab(app.tab_id, true);
    try app.expectLog("beforeunload window\n> question before_unload from https://app.example\n");
    app.answerQuestion(false);

    app.returnTo("/password", &.{});
    app.runOnWindow(.removeEventListener, &.{"beforeunload"});
    app.log.clearRetainingCapacity();
    // From here, the user goes back by two pages at once.
    for ([_]bool{ false, true }) |is_accepted| {
        app.returnTo("/mail", &.{ "/password", "/profile", "/unknown" });
        try app.expectLog("beforeunload window\n> question before_unload from https://app.example\n");
        app.answerQuestion(is_accepted);
        try app.expectLog(if (is_accepted) "> page again https://app.example/mail at 1 \n> can ask: -1\n" else "> still the page https://app.example/password at 3 \n");
        try app.expectEntries(if (is_accepted) "/ [/mail] /other /password" else "/ /mail /other [/password] + /profile");
    }
    app.returnTo("/other", &.{});
    app.go("/about");
    try app.expectEntries("/ /mail /other [/about]");
}

test "a step within one document leaves a page of another one" {
    const app = try openStacks();
    defer app.close();
    app.is_page_listening = true;
    // The first page has an entry in both stacks.
    app.runOnWindow(.@"history.pushState", &.{"/profile"});
    app.returnTo("/", &.{});
    app.go("/mail");
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
    app.typeInto("name", "Ada", true);
    app.returnTo("/profile", &.{});
    try app.expectEntries("/ /mail [/profile]");
    app.log.clearRetainingCapacity();
    // The page in front stays, so it hears nothing. But the user leaves the mail.
    for ([_]bool{ false, true }) |is_accepted| {
        app.returnTo("/", &.{ "/mail", "/profile" });
        try app.expectLog("> question before_unload from https://app.example\n");
        app.answerQuestion(is_accepted);
        try app.expectLog(if (is_accepted) "> still the page https://app.example/ at 0 \n> can ask: -1\npopstate window\n" else "> still the page https://app.example/profile at 2 \n");
    }
    // The user sees another page than the engine, and goes back to the one that is in front there.
    app.go("/other");
    try app.expectEntries("/ [/other]");
    app.returnTo("/", &.{});
    app.go("/about");
    try app.expectEntries("/ [/about] + /other");
    app.log.clearRetainingCapacity();
    app.returnTo("/about", &.{"/other"});
    try app.expectLog("> still the page https://app.example/about at 1 \n");
    try app.expectEntries("/ [/about]");
}

test "the client forgets an entry" {
    const app = try openWithTwoOutside();
    defer app.close();
    app.forget("/password");
    app.forget("/unknown");
    // This one is in front, so the user can see it.
    app.forget("/other");
    try app.expectEntries("/ /mail [/other] + /profile");
    // One in the history stays there for the script, but not any longer.
    app.returnTo("/profile", &.{});
    app.returnTo("/mail", &.{});
    app.forget("/other");
    try app.expectEntries("/ [/mail] /other /profile");
    app.go("/about");
    try app.expectEntries("/ /mail [/about] + /profile");
    app.log.clearRetainingCapacity();
    // The engine does not have it any more, so it asks the server.
    app.returnTo("/password", &.{});
    try app.expectLog("GET https://app.example/password \n> page https://app.example/password at 3 \n");

    // If the page wanted to ask, its author wants to know why nobody did.
    const other = try openStacks();
    defer other.close();
    other.go("/mail");
    other.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
    other.typeInto("name", "Ada", true);
    other.runOnWindow(.@"history.pushState", &.{"/profile"});
    other.returnTo("/", &.{});
    other.log.clearRetainingCapacity();
    other.forget("/profile");
    try other.expectLog("");
    other.forget("/mail");
    try other.expectLog("> console: Nobody was asked before leaving https://app.example/profile, because the app does not show the page any more.\n> can ask: -1\n");
}

test "the client forgets an entry while the tab is on its way there" {
    const Server = struct {
        fn answer(ctx: ?*anyopaque, allocator: std.mem.Allocator, request_wire: []const u8) std.mem.Allocator.Error!?[]u8 {
            const app: *TestApp = @ptrCast(@alignCast(ctx.?));
            app.host.forgetEntry(app.tab_id, "new");
            return TestApp.onRequest(ctx, allocator, request_wire);
        }
    };
    const app = try openStacks();
    defer app.close();
    try app.host.registerDynamicRoute("/page", .{ .zig = .{ .func = Server.answer, .ctx = app } }, false);
    app.host.returnToEntry(app.tab_id, "new", "https://app.example/page", &.{});
    app.host.reload(app.tab_id);
    try app.expectLog("GET https://app.example/page \n> page https://app.example/page at 1 \n" ** 2);
    try app.expectEntries("/ [/page]");
}

test "an entry that the engine does not have is a new one with the same key" {
    const app = try openStacks();
    defer app.close();
    app.host.returnToEntry(app.tab_id, "never", "https://app.example/profile", &.{});
    try app.expectLog("GET https://app.example/profile \n> page https://app.example/profile at 1 \n");
    try std.testing.expectEqualStrings("never", app.keyOf("/profile"));
    try app.expectEntries("/ [/profile]");
    // The user goes back to a page that the engine does not have, and the server sends none. So the page stays.
    try app.host.registerFailingRoute("/other", 503, "Busy", false);
    app.host.returnToEntry(app.tab_id, "gone", "https://app.example/other", &.{"never"});
    try app.expectLog("> failure 503 https://app.example/other: Busy\n");
    try app.expectEntries("/ [/profile] + /other");
    try app.host.registerDynamicRoute("/other", .{ .zig = .{ .func = TestApp.onRequest, .ctx = app } }, false);
    app.host.retry(app.tab_id, true);
    try app.expectLog("GET https://app.example/other \n> page https://app.example/other at 1 \n");
    try app.expectEntries("/ [/other]");
    // It has everything that an entry needs, also when memory is short.
    app.go("/about");
    app.host.notifyMemoryPressure(1);
    app.log.clearRetainingCapacity();
    app.returnTo("/other", &.{});
    try app.expectLog("> page https://app.example/other at 1 \n");

    // The engine never uses a key twice, also not one that the client has named.
    app.host.returnToEntry(app.tab_id, "entry-9", "https://app.example/page", &.{});
    for (0..5) |i| {
        var buffer: [16]u8 = undefined;
        app.go(try std.fmt.bufPrint(&buffer, "/page?{d}", .{i}));
    }
    const entries = app.host.tabs.getPtr(app.tab_id).?.history.items;
    for (entries, 0..) |*entry, i| for (entries[0..i]) |*other| try std.testing.expect(!std.mem.eql(u8, entry.key, other.key));
}

test "a page outside of the history follows the limits of every covered page" {
    const app = try openWithTwoOutside();
    defer app.close();
    // After ten minutes, the engine builds it again, without the server. What was typed is still there.
    app.host.advanceClock(10 * std.time.ms_per_min + 1);
    app.returnTo("/profile", &.{});
    try app.expectLog("> page https://app.example/profile at 3 \n");
    try app.expectText("name", "Ada");
    app.returnTo("/other", &.{});
    app.go("/about");
    app.host.notifyMemoryPressure(1);
    try std.testing.expectEqual(0, app.host.tabs.getPtr(app.tab_id).?.kept_pages.count());
    try app.expectEntries("/ /mail /other [/about] + /password /profile");

    // One that can ask stays until there is no memory at all.
    app.returnTo("/profile", &.{});
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
    app.typeInto("name", "Grace", true);
    app.returnTo("/about", &.{});
    app.go("/page");
    app.host.advanceClock(10 * std.time.ms_per_min + 1);
    app.host.notifyMemoryPressure(0);
    app.log.clearRetainingCapacity();
    app.host.closeTab(app.tab_id, false);
    try app.expectLog("> console: Nobody was asked before leaving https://app.example/profile, because the app has closed the window without a question.\n> the tab is gone\n");
}

test "the answer to a form comes back, and is sent again only after a question" {
    const page = "<WebForm method=\"post\" action=\"/send\"><Button id=\"go\" type=\"submit\" name=\"a\" value=\"1\"/></WebForm>";
    const app = try openStacks();
    defer app.close();
    app.answers = &.{.{ .body = page }};
    app.go("/profile");
    app.press("go");
    try app.expectEntries("/ /profile [/send]");
    app.returnTo("/", &.{});
    app.go("/other");
    app.log.clearRetainingCapacity();
    app.returnTo("/send", &.{});
    try app.expectLog("> page again https://app.example/send at 2 \n");
    app.returnTo("/other", &.{});
    app.go("/about");
    app.host.notifyMemoryPressure(1);
    app.log.clearRetainingCapacity();
    for ([_]bool{ false, true }) |is_accepted| {
        app.returnTo("/send", &.{});
        try app.expectLog("> question send_again from https://app.example\n");
        app.answerQuestion(is_accepted);
        try app.expectLog(if (is_accepted) "POST https://app.example/send a=1\n> page https://app.example/send at 3 \n" else "> still the page https://app.example/about at 2 \n");
    }
    try app.expectEntries("/ /other /about [/send] + /profile");
}

test "a page that makes many entries only loses its own" {
    const app = try openWithTwoOutside();
    defer app.close();
    app.returnTo("/mail", &.{});
    app.go("/about");
    for (0..3) |round| {
        app.go("/page");
        var buffer: [32]u8 = undefined;
        for (0..60) |i| app.runOnWindow(.@"history.pushState", &.{try std.fmt.bufPrint(&buffer, "/page?{d}-{d}", .{ round, i })});
        app.returnTo("/about", &.{});
        app.go("/other");
        app.returnTo("/about", &.{"/other"});
    }
    const tab = app.host.tabs.getPtr(app.tab_id).?;
    try std.testing.expectEqual(mock_host.MAX_ENTRIES_OUTSIDE, tab.outside.items.len);
    app.log.clearRetainingCapacity();
    app.returnTo("/profile", &.{});
    try app.expectText("name", "Ada");

    // The first entries of a long history stay for the stack that shows them.
    for (0..mock_host.MAX_HISTORY_ENTRIES) |i| {
        var buffer: [32]u8 = undefined;
        app.go(try std.fmt.bufPrint(&buffer, "/page?{d}", .{i}));
    }
    try std.testing.expectEqual(mock_host.MAX_HISTORY_ENTRIES, tab.history.items.len);
    app.log.clearRetainingCapacity();
    app.returnTo("/", &.{});
    try app.expectLog("> page https://app.example/ at 204 \n");
    try std.testing.expectEqual(mock_host.MAX_HISTORY_ENTRIES, tab.history.items.len);
    try std.testing.expectEqualStrings("https://app.example/", tab.history.items[tab.currentEntry().?].url);
}

test "if there are too many entries outside of the history, the console says which draft is lost" {
    const app = try openStacks();
    defer app.close();
    app.go("/profile");
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
    app.typeInto("name", "Ada", true);
    // The user opens one page after the other in the settings. A new page in the inbox drops them all from the history.
    for ([_][]const u8{ "/mail", "/other" }) |mail| {
        var buffer: [32]u8 = undefined;
        for (0..60) |i| app.push(try std.fmt.bufPrint(&buffer, "/page?{s}-{d}", .{ mail[1..], i }));
        app.returnTo("/", &.{});
        app.log.clearRetainingCapacity();
        app.go(mail);
    }
    try app.expectLog("GET https://app.example/other \n> page https://app.example/other at 1 \n" ++
        "> console: Nobody was asked before leaving https://app.example/profile, because there were too many entries outside of the history.\n> can ask: -1\n");
}

test "keeping entries outside of the history survives running out of memory" {
    const Steps = struct {
        const origin = "https://app.example";

        fn keyOf(host: *MockHost, tab_id: types.TabID, path: []const u8) []const u8 {
            for (host.tabs.getPtr(tab_id).?.allEntries()) |entries| for (entries) |*entry| {
                if (std.mem.eql(u8, entry.url[origin.len..], path)) return entry.key;
            };
            return "unknown";
        }
        fn returnTo(host: *MockHost, tab_id: types.TabID, comptime path: []const u8, left: []const []const u8) void {
            // The keys belong to the engine, which can free them meanwhile.
            var buffer: [64]u8 = undefined;
            const key = std.fmt.bufPrint(&buffer, "{s}", .{keyOf(host, tab_id, path)}) catch unreachable;
            host.returnToEntry(tab_id, key, origin ++ path, left);
        }
        /// The tab never waits for a page that does not come.
        fn expectRest(host: *MockHost, tab_id: types.TabID) void {
            std.debug.assert(host.tabs.getPtr(tab_id).?.navigation == null);
        }
        fn loseTwo(host: *MockHost, tab_id: types.TabID) void {
            defer expectRest(host, tab_id);
            for ([_][]const u8{ "/", "/mail", "/profile", "/password" }) |path| {
                var buffer: [64]u8 = undefined;
                const url = std.fmt.bufPrint(&buffer, origin ++ "{s}", .{path}) catch unreachable;
                host.registerRoute(path, form, false) catch return;
                _ = host.loadVML(tab_id, url, form, false) catch return;
            }
            returnTo(host, tab_id, "/mail", &.{});
            _ = host.loadVML(tab_id, origin ++ "/other", form, false) catch return;
        }
        fn comeBack(host: *MockHost, tab_id: types.TabID) void {
            defer expectRest(host, tab_id);
            returnTo(host, tab_id, "/password", &.{});
            returnTo(host, tab_id, "/profile", &.{keyOf(host, tab_id, "/password")});
        }
        fn comeBackWithinPage(host: *MockHost, tab_id: types.TabID) void {
            defer expectRest(host, tab_id);
            _ = host.changeAddress(tab_id, "/settings", .push, .{}) catch return;
            returnTo(host, tab_id, "/profile", &.{});
            _ = host.changeAddress(tab_id, "/inbox", .push, .{}) catch return;
            returnTo(host, tab_id, "/settings", &.{});
            returnTo(host, tab_id, "/new", &.{});
            host.forgetEntry(tab_id, "unknown");
        }
    };
    const steps = [_]*const fn (*MockHost, types.TabID) void{ Steps.loseTwo, Steps.comeBack, Steps.comeBackWithinPage };
    for (steps, 0..) |step, i| try mock_host.expectSurvivesOutOfMemoryAfter(steps[0..i], step);
}

// ============================================================================
// Users who do whatever comes to their mind
// ============================================================================

const MAX = 64;
const Set = std.StaticBitSet(MAX);

const List = struct {
    items: [MAX]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const List) []const u8 {
        return self.items[0..self.len];
    }
    fn add(self: *List, item: u8) void {
        self.items[self.len] = item;
        self.len += 1;
    }
    fn last(self: *const List) ?u8 {
        return if (self.len > 0) self.items[self.len - 1] else null;
    }
    fn indexOf(self: *const List, item: u8) ?usize {
        return std.mem.indexOfScalar(u8, self.slice(), item);
    }
    fn replace(self: *List, old: u8, new: u8) void {
        std.mem.replaceScalar(u8, self.items[0..self.len], old, new);
    }
};

const Step = union(enum) {
    /// The user follows a link for a push. The new page has tabs or not.
    open: bool,
    push_state,
    /// The user goes back in the stack of the chosen tab, by one page or by several, or leaves a page without tabs.
    back: usize,
    choose_other_tab,
    /// A script goes through the history.
    go: i64,
    /// `location.replace()`
    replace: bool,
    pop_to_root,
};

/// A client with a stack in each of two tabs, as simple as possible, and next to it the history of a browser. It says what the
/// engine has to do. An entry is known by its number, which is also in its address.
const Model = struct {
    entries: [MAX]Entry = undefined,
    count: u8 = 0,
    places: [MAX]Place = undefined,
    place_count: usize = 1,
    history: List = .{},
    index: usize = 0,
    /// The user has gone back from these.
    left: Set = .initEmpty(),
    /// The history has lost these, but a stack still shows them.
    outside: Set = .initEmpty(),

    const Entry = struct {
        has_tabs: bool,
        /// The first entry of the same document
        document: u8,
        /// Where it was: in the stack of a tab on the page `place`, with these entries below. Null if it covers everything.
        home: ?struct { place: u8, tab: usize, below: List } = null,
        /// The tab that was chosen when the user has gone on
        tab: usize = 0,
    };

    /// A page that covers everything below it, and what the user has opened in its tabs. The first entry of a stack is the one
    /// that was in front before.
    const Place = struct {
        number: u8,
        front: u8,
        tab: usize = 0,
        stacks: [2]List = .{ .{}, .{} },

        fn forgetStacksWithOneEntry(self: *Place) void {
            for (&self.stacks) |*stack| if (stack.len == 1) {
                stack.len = 0;
            };
        }
    };

    /// What the client asks the engine for, and the documents that the user loses with it
    const Plan = struct {
        returns_to: ?u8 = null,
        leaves: Set = .initEmpty(),
        lost: Set = .initEmpty(),
    };

    fn init() Model {
        var self = Model{};
        self.history.add(self.add(true, null));
        self.places[0] = .{ .number = 0, .front = 0 };
        return self;
    }

    fn top(self: *Model) *Place {
        return &self.places[self.place_count - 1];
    }

    fn front(self: *const Model) u8 {
        return self.places[self.place_count - 1].front;
    }

    fn add(self: *Model, has_tabs: bool, document: ?u8) u8 {
        self.entries[self.count] = .{ .has_tabs = has_tabs, .document = document orelse self.count };
        self.count += 1;
        return self.count - 1;
    }

    /// What the user sees, also after going back
    fn shown(self: *const Model) Set {
        var found = Set.initEmpty();
        for (self.places[0..self.place_count]) |*place| {
            found.set(place.front);
            for (&place.stacks) |*stack| for (stack.slice()) |entry| found.set(entry);
        }
        return found;
    }

    /// The documents to which the user can come back now, but no longer without these entries
    fn lostWith(self: *const Model, leaves: Set) Set {
        var lost = Set.initEmpty();
        var stays = Set.initEmpty();
        for (0..self.count) |entry| {
            const is_there = self.outside.isSet(entry) or self.history.indexOf(@intCast(entry)) != null;
            if (!is_there or self.left.isSet(entry)) continue;
            (if (leaves.isSet(entry)) &lost else &stays).set(self.entries[entry].document);
        }
        return lost.differenceWith(stays);
    }

    /// What the user or a script can do now, and how often that happens
    fn chooseStep(self: *Model, random: std.Random) Step {
        const has_tabs = self.entries[self.front()].has_tabs;
        const depth = if (has_tabs) self.top().stacks[self.top().tab].len else self.place_count;
        while (true) {
            const step: Step = switch (random.uintLessThan(u8, 45)) {
                0...7 => .{ .open = true },
                8 => .{ .open = false },
                9...12 => .push_state,
                13...26 => .choose_other_tab,
                27...34 => .{ .back = 1 },
                35...37 => .{ .back = 2 },
                38 => .{ .replace = true },
                39 => .{ .replace = false },
                40...43 => .{ .go = ([_]i64{ -2, -1, 1, 2 })[random.uintLessThan(usize, 4)] },
                else => .pop_to_root,
            };
            const is_possible = switch (step) {
                .open, .push_state, .replace => true,
                .choose_other_tab => has_tabs,
                .back => |by| depth > by and (has_tabs or by == 1),
                .go => |by| @as(i64, @intCast(self.index)) + by >= 0 and @as(i64, @intCast(self.index)) + by < self.history.len,
                .pop_to_root => self.history.len > 6,
            };
            if (is_possible) return step;
        }
    }

    fn take(self: *Model, step: Step) Plan {
        const old = self.front();
        const has_tabs = self.entries[old].has_tabs;
        self.entries[old].tab = self.top().tab;
        switch (step) {
            .open, .push_state => {
                const entry = if (step == .open) self.add(step.open, null) else self.add(has_tabs, self.entries[old].document);
                self.showNew(entry);
                self.put(self.index + 1, entry);
                return .{};
            },
            .choose_other_tab => {
                const place = self.top();
                place.tab = 1 - place.tab;
                self.entries[old].tab = place.tab;
                const last = place.stacks[place.tab].last() orelse return .{};
                if (last == old) return .{};
                place.front = last;
                self.visit(last, .initEmpty());
                return .{ .returns_to = last };
            },
            .back => |pages| {
                var popped = Set.initEmpty();
                if (has_tabs) {
                    const stack = &self.top().stacks[self.top().tab];
                    for (stack.slice()[stack.len - pages ..]) |entry| popped.set(entry);
                    stack.len -= pages;
                    self.top().front = stack.last().?;
                    self.top().forgetStacksWithOneEntry();
                } else {
                    popped.set(old);
                    self.place_count -= 1;
                }
                const target = self.front();
                var plan = Plan{ .returns_to = target, .leaves = popped.differenceWith(self.shown()) };
                plan.lost = self.lostWith(plan.leaves);
                plan.lost.unset(self.entries[target].document);
                self.visit(target, plan.leaves);
                return plan;
            },
            .go => |by| {
                const target: usize = @intCast(@as(i64, @intCast(self.index)) + by);
                var leaves = Set.initEmpty();
                var i = target + 1;
                while (i <= self.index) : (i += 1) leaves.set(self.history.items[i]);
                var lost = self.lostWith(leaves);
                lost.unset(self.entries[self.history.items[target]].document);
                self.left.setUnion(leaves);
                self.arriveAt(target);
                self.goThroughHistory(self.history.items[target], leaves);
                return .{ .lost = lost };
            },
            .replace => |new_has_tabs| {
                var leaves = Set.initEmpty();
                leaves.set(old);
                const lost = self.lostWith(leaves);
                const entry = self.add(new_has_tabs, null);
                self.replaceFront(old, entry);
                self.history.items[self.index] = entry;
                return .{ .lost = lost };
            },
            .pop_to_root => {
                const lost = self.lostWith(.initFull());
                const tab = if (has_tabs) self.top().tab else 0;
                const entry = self.add(true, null);
                self.places[0] = .{ .number = entry, .front = entry, .tab = tab };
                self.place_count = 1;
                self.history = .{};
                self.history.add(entry);
                self.index = 0;
                self.outside = .initEmpty();
                self.left = .initEmpty();
                return .{ .lost = lost };
            },
        }
    }

    // --- The history

    fn put(self: *Model, place: usize, entry: u8) void {
        for (self.history.slice()[place..]) |old| if (!self.left.isSet(old)) self.outside.set(old);
        self.history.len = place;
        self.history.add(entry);
        self.index = place;
    }

    /// The user can go back to everything that is before it.
    fn arriveAt(self: *Model, place: usize) void {
        self.index = place;
        for (self.history.slice()[0 .. place + 1]) |entry| self.left.unset(entry);
    }

    /// The user goes to an entry that a stack shows. If the history does not have it, the same history comes about in a browser when
    /// the user goes back to the last page that stays, and opens this one from there.
    fn visit(self: *Model, entry: u8, leaves: Set) void {
        self.left.setUnion(leaves);
        self.outside = self.outside.differenceWith(leaves);
        if (self.history.indexOf(entry) == null) {
            self.outside.unset(entry);
            var place = self.index + 1;
            while (place > 0 and self.left.isSet(self.history.items[place - 1])) place -= 1;
            self.put(place, entry);
        }
        self.arriveAt(self.history.indexOf(entry).?);
        const home = self.entries[entry].home orelse return;
        if (home.place == self.top().number and self.top().stacks[home.tab].len == 0) self.restoreStackOf(entry);
    }

    // --- The stacks

    /// A page with the same tabs appears in the stack of the chosen tab. Every other page covers everything.
    fn showNew(self: *Model, entry: u8) void {
        const place = self.top();
        if (!self.entries[place.front].has_tabs or !self.entries[entry].has_tabs) return self.cover(entry, 0);
        const stack = &place.stacks[place.tab];
        if (stack.len == 0) stack.add(place.front);
        self.entries[entry].home = .{ .place = place.number, .tab = place.tab, .below = stack.* };
        stack.add(entry);
        place.front = entry;
    }

    fn cover(self: *Model, entry: u8, tab: usize) void {
        self.places[self.place_count] = .{ .number = entry, .front = entry, .tab = tab };
        self.place_count += 1;
    }

    /// The stack in which an entry was is there again, with what the history still has of it.
    fn restoreStackOf(self: *Model, entry: u8) void {
        const home = self.entries[entry].home.?;
        const place = self.history.indexOf(entry).?;
        var stack = List{};
        for (home.below.slice()) |one| if (self.history.indexOf(one)) |i| if (i < place) stack.add(one);
        if (stack.len == 0 and place > 0) stack.add(self.history.items[place - 1]);
        if (stack.len > 0) stack.add(entry);
        self.top().stacks[home.tab] = stack;
    }

    /// A script goes to an entry. What it goes back over goes off all stacks, and everything else stays there.
    fn goThroughHistory(self: *Model, entry: u8, leaves: Set) void {
        while (self.place_count > 1 and leaves.isSet(self.top().number)) self.place_count -= 1;
        for (self.places[0..self.place_count]) |*place| self.removeFrom(place, leaves, entry);
        const place = self.top();
        const home = self.entries[entry].home;
        if (entry != place.number and (home == null or home.?.place != place.number)) return self.cover(entry, self.entries[entry].tab);
        place.front = entry;
        for (&place.stacks) |*stack| if (stack.indexOf(entry)) |i| if (i > 0) return;
        if (entry != place.number) self.restoreStackOf(entry);
    }

    /// If the first entry of a stack is gone, the one that is in front now takes its place.
    fn removeFrom(self: *Model, place: *Place, gone: Set, new_front: u8) void {
        for (&place.stacks) |*stack| {
            const old = stack.*;
            stack.len = 0;
            for (old.slice(), 0..) |entry, i| {
                if (!gone.isSet(entry)) stack.add(entry) else if (i == 0) stack.add(new_front);
            }
        }
        while (gone.isSet(place.front)) {
            const home = self.entries[place.front].home orelse break;
            place.front = place.stacks[home.tab].last() orelse home.below.items[0];
            place.tab = self.entries[place.front].tab;
        }
        place.forgetStacksWithOneEntry();
    }

    fn replaceFront(self: *Model, old: u8, new: u8) void {
        const place = self.top();
        const keeps_tabs = self.entries[old].has_tabs and self.entries[new].has_tabs;
        if (self.entries[old].has_tabs and !keeps_tabs and old != place.number) {
            // It cannot be in the stack of a tab, so it covers the tabs.
            var gone = Set.initEmpty();
            gone.set(old);
            const below = for (&place.stacks) |*stack| {
                const i = stack.indexOf(old) orelse continue;
                if (i > 0) break stack.items[i - 1];
            } else place.number;
            self.removeFrom(place, gone, below);
            return self.cover(new, 0);
        }
        self.entries[new].home = self.entries[old].home;
        for (self.entries[0..self.count]) |*entry| if (entry.home) |*home| {
            if (home.place == old) home.place = if (keeps_tabs) new else MAX;
            home.below.replace(old, new);
        };
        if (place.number == old) place.number = new;
        place.front = new;
        if (keeps_tabs) {
            for (&place.stacks) |*stack| stack.replace(old, new);
        } else place.stacks = .{ .{}, .{} };
        if (!keeps_tabs) place.tab = 0;
    }
};

const User = struct {
    app: *TestApp,
    model: Model = .init(),
    random: std.Random,
    /// Some documents want to ask before the user leaves them.
    can_ask: Set = .initEmpty(),
    steps: std.ArrayList(Step) = .empty,

    const allocator = std.testing.allocator;

    fn pathOf(buffer: []u8, entry: usize) []const u8 {
        return if (entry == 0) "/" else std.fmt.bufPrint(buffer, "/page?{d}", .{entry}) catch unreachable;
    }

    /// The user types something on a new page, so that everybody sees whether it is still the same one later.
    fn arrive(self: *User) void {
        var buffer: [8]u8 = undefined;
        const entry = self.model.front();
        self.app.typeInto("name", std.fmt.bufPrint(&buffer, "{d}", .{entry}) catch unreachable, true);
        if (!self.random.boolean()) return;
        self.can_ask.set(entry);
        self.app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
    }

    fn take(self: *User, step: Step) !void {
        const app, const host = .{ self.app, self.app.host };
        try self.steps.append(allocator, step);
        const before = self.model;
        const could_ask = self.can_ask;
        const plan = self.model.take(step);
        app.log.clearRetainingCapacity();
        var buffer: [32]u8 = undefined;
        const path = pathOf(&buffer, self.model.count - 1);
        switch (step) {
            .open => app.push(path),
            .push_state => app.runOnWindow(.@"history.pushState", &.{path}),
            .replace => app.runOnWindow(.@"location.replace", &.{path}),
            .pop_to_root => {
                var address: [64]u8 = undefined;
                _ = try host.loadVMLWithHint(app.tab_id, try std.fmt.bufPrint(&address, TestApp.origin ++ "{s}", .{path}), form, .pop_to_root, false);
            },
            .go => |by| app.runOnWindow(.@"history.go", &.{try std.fmt.bufPrint(&buffer, "{d}", .{by})}),
            .back, .choose_other_tab => if (plan.returns_to) |entry| {
                var paths: [MAX][32]u8 = undefined;
                var leaves: [8][]const u8 = undefined;
                var count: usize = 0;
                var entries = plan.leaves.iterator(.{});
                while (entries.next()) |one| : (count += 1) leaves[count] = pathOf(&paths[one], one);
                app.returnTo(pathOf(&buffer, entry), leaves[0..count]);
            },
        }

        // The user is asked if a page is lost that wants to ask, and never about one that stays.
        const has_question = std.mem.indexOf(u8, app.log.items, "> question before_unload") != null;
        try std.testing.expectEqual(plan.lost.intersectWith(could_ask).count() > 0, has_question);
        const is_leaving = !has_question or self.random.boolean();
        if (has_question) app.answerQuestion(is_leaving);
        // Only a new page comes from the server, or one that the engine does not keep any more. After a no, nobody asks the server.
        const has_request = std.mem.indexOf(u8, app.log.items, "GET ") != null;
        if (step == .open or step == .replace) try std.testing.expectEqual(is_leaving, has_request) else if (has_request) try std.testing.expect(!self.isKept());
        if (!is_leaving) {
            // Nothing has changed, also for the client.
            const steps_back = step == .go or plan.returns_to != null;
            try std.testing.expectEqual(steps_back, std.mem.indexOf(u8, app.log.items, "> still the page") != null);
            const count = self.model.count;
            self.model = before;
            // But the address of a new page has been used.
            while (self.model.count < count) _ = self.model.add(false, null);
            // Otherwise, a script could not lead to a question again.
            app.pressAnyKey();
        } else switch (step) {
            .open, .replace, .pop_to_root => self.arrive(),
            else => {},
        }
        // Going back from the page in front makes the history of a script no longer.
        if (step == .back and plan.leaves.isSet(before.front())) try std.testing.expect(self.model.history.len <= before.history.len);

        const shown = self.model.shown();
        var forgotten = self.model.outside.differenceWith(shown).iterator(.{});
        while (forgotten.next()) |entry| {
            app.forget(pathOf(&buffer, entry));
            self.model.outside.unset(entry);
        }
        try self.check();
    }

    /// The engine has everything that the model has, and a script sees the history of a browser.
    fn check(self: *User) !void {
        const model, const tab = .{ &self.model, self.app.host.tabs.getPtr(self.app.tab_id).? };
        var buffer: [32]u8 = undefined;
        try std.testing.expectEqual(model.history.len, tab.history.items.len);
        try std.testing.expectEqual(model.index, tab.currentEntry());
        for (model.history.slice(), tab.history.items) |entry, *found| {
            try std.testing.expectEqualStrings(pathOf(&buffer, entry), found.url[TestApp.origin.len..]);
        }
        try std.testing.expectEqual(model.outside.count(), tab.outside.items.len);
        for (tab.outside.items) |*found| {
            const number = found.url[TestApp.origin.len + "/page?".len ..];
            try std.testing.expect(model.outside.isSet(try std.fmt.parseInt(usize, number, 10)));
        }
        // No stack shows anything that the user has left.
        const known = blk: {
            var set = model.outside;
            for (model.history.slice()) |entry| set.set(entry);
            break :blk set;
        };
        try std.testing.expect(model.shown().intersectWith(known).intersectWith(model.left).count() == 0);

        const document = model.entries[model.front()].document;
        const text = self.app.find("name").control_state.text.value;
        if (text.len > 0 or self.isKept()) try std.testing.expectEqual(document, try std.fmt.parseInt(u8, text, 10));
    }

    /// Whether the engine has to have the page in front as the user has left it: if it can ask, or if there were not many yet.
    fn isKept(self: *const User) bool {
        const entries = self.model.entries[0..self.model.count];
        var pages: usize = 0;
        for (entries, 0..) |*entry, i| pages += @intFromBool(entry.document == i);
        return pages <= mock_host.MAX_KEPT_PAGES or self.can_ask.isSet(entries[self.model.front()].document);
    }
};

// If a client can only say of a whole step whether the user leaves its pages, 1,500 such users have to load 41 pages again, are asked
// 428 times for nothing, and lose 79 pages without a question.
test "random users go through two stacks, and lose no page that one of them still shows" {
    for (0..50) |seed| {
        var generator = std.Random.DefaultPrng.init(seed);
        const app = try openStacks();
        defer app.close();
        var user = User{ .app = app, .random = generator.random() };
        defer user.steps.deinit(std.testing.allocator);
        errdefer std.debug.print("user {d}: {any}\n", .{ seed, user.steps.items });
        user.arrive();
        for (0..40) |_| try user.take(user.model.chooseStep(user.random));
    }
}
