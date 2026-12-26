//! How a script says that its next page is a push or a sheet: `document.startViewTransition({ types, update })` (client-spec 9.1; CSS View
//! Transitions, Level 2). Only two things matter here: the names in `types`, and when `update` runs. A client animates what a native app
//! animates, and never the transition of a page.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const Hint = types.PresentationHint;

const hints = std.StaticStringMap(Hint).initComptime(.{
    .{ "push", .push },
    .{ "sheet", .sheet },
    .{ "fullScreenCover", .full_screen_cover },
    .{ "popToRoot", .pop_to_root },
});

/// All other names belong to the page.
fn hintOf(names: []const []const u8) ?Hint {
    return for (names) |name| {
        if (hints.get(name)) |hint| break hint;
    } else null;
}

const Transition = struct {
    /// When `update` was called. That is its number, too.
    began: u64,
    /// When the promise of `update` has settled. An address that a script has planned before that still counts.
    ended: ?u64 = null,
    hint: ?Hint,
    /// The entry in front, if a script had just made it. Some routers do that first, and call `startViewTransition()` when they have
    /// loaded what the next page needs.
    entry: ?u64,
};

/// Those of one page that have not given their hint to an entry yet
pub const Transitions = struct {
    list: std.ArrayList(Transition) = .empty,
    /// Counts what begins and ends.
    now: u64 = 0,
    /// The entry that a script of the page has made in place, as long as the user has done nothing on the page since
    fresh_entry: ?u64 = null,

    pub fn deinit(self: *Transitions, allocator: Allocator) void {
        self.list.deinit(allocator);
        self.* = .{};
    }

    /// `update` runs from now on. Returns the number of the transition.
    pub fn begin(self: *Transitions, allocator: Allocator, names: []const []const u8) Allocator.Error!u64 {
        try self.list.append(allocator, .{ .began = self.now + 1, .hint = hintOf(names), .entry = self.fresh_entry });
        self.fresh_entry = null;
        self.now += 1;
        return self.now;
    }

    /// A script has changed `types`.
    pub fn setTypes(self: *Transitions, number: u64, names: []const []const u8) void {
        for (self.list.items) |*one| if (one.began == number) {
            one.hint = hintOf(names);
        };
    }

    /// The promise of `update` has settled.
    pub fn end(self: *Transitions, number: u64) void {
        for (self.list.items) |*one| if (one.began == number and one.ended == null) {
            self.now += 1;
            one.ended = self.now;
        };
    }

    /// The entry that gets a hint
    const Taker = union(enum) {
        /// A new one, which a script has made or planned at this moment
        new: u64,
        /// The one in front, before anything on the page changes
        front: u64,
        /// The one in front, after `update` has made no new one
        front_at_the_end: u64,
    };

    /// If several transitions can give a hint, the last one counts. Each of them only gives it once.
    pub fn take(self: *Transitions, taker: Taker) ?Hint {
        var i = self.list.items.len;
        while (i > 0) {
            i -= 1;
            const one = self.list.items[i];
            const fits = switch (taker) {
                .new => |moment| one.began <= moment and (one.ended == null or moment < one.ended.?),
                .front => |entry| one.entry == entry,
                .front_at_the_end => |entry| one.entry == entry and one.ended != null,
            };
            if (!fits) continue;
            const hint = one.hint orelse continue;
            _ = self.list.orderedRemove(i);
            return hint;
        }
        return null;
    }

    /// `update` has changed the page, so the client cannot show any more how it was before.
    pub fn noteChange(self: *Transitions) void {
        for (self.list.items) |*one| one.entry = null;
    }

    /// The user has done something on the page, or goes elsewhere. So the entry in front stays as it came.
    pub fn forgetFront(self: *Transitions) void {
        self.fresh_entry = null;
        self.noteChange();
    }

    pub fn forgetEnded(self: *Transitions) void {
        var i = self.list.items.len;
        while (i > 0) {
            i -= 1;
            if (self.list.items[i].ended != null) _ = self.list.orderedRemove(i);
        }
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

const mock_host = @import("mock_host.zig");
const page_scripts = @import("page_scripts.zig");
const TestApp = @import("test_app.zig").TestApp;

const page = "<ScrollView id=\"page\"><NavigationLink id=\"forward\" destination=\"/next\"/><HyperlinkButton id=\"link\" NavigateUri=\"/next\"/>" ++
    "<HyperlinkButton id=\"hash\" NavigateUri=\"#/orders/5\"/><WebForm id=\"get\" action=\"/next\"/><WebForm id=\"post\" method=\"post\" action=\"/send\"/>" ++
    "<Button id=\"button\"/><Text id=\"there\"/></ScrollView>";

const Step = union(enum) {
    /// A script calls `startViewTransition()` with these types.
    begin: []const []const u8,
    /// The promise of `update` settles, that of the first, the second or a later transition.
    end: usize,
    types: struct { usize, []const []const u8 },
    push: []const u8,
    swap: []const u8,
    open: []const u8,
    replace: []const u8,
    place: []const u8,
    go: i64,
    click: []const u8,
    submit: []const u8,
    /// The page changes something.
    change,
    /// The user
    tap: []const u8,
    key,
    app_opens: []const u8,
};

/// The numbers of the transitions of a test, in their order
const Script = struct {
    app: *TestApp,
    numbers: [4][]const u8 = undefined,
    count: usize = 0,

    fn deinit(self: *Script) void {
        for (self.numbers[0..self.count]) |number| std.testing.allocator.free(number);
    }

    fn run(self: *Script, steps: []const Step) !void {
        const app = self.app;
        for (steps) |step| switch (step) {
            .begin => |names| {
                self.numbers[self.count] = (try page_scripts.run(app.host, app.tab_id, 0, .@"document.startViewTransition", names)).value;
                self.count += 1;
            },
            .end => |i| app.runOnWindow(.@"transition.updateCallbackDone", &.{self.numbers[i]}),
            .types => |new| {
                var arguments: [4][]const u8 = undefined;
                arguments[0] = self.numbers[new[0]];
                @memcpy(arguments[1..][0..new[1].len], new[1]);
                app.runOnWindow(.@"transition.types", arguments[0 .. new[1].len + 1]);
            },
            .push => |url| app.runOnWindow(.@"history.pushState", &.{url}),
            .swap => |url| app.runOnWindow(.@"history.replaceState", &.{url}),
            .open => |url| app.runOnWindow(.@"location.assign", &.{url}),
            .replace => |url| app.runOnWindow(.@"location.replace", &.{url}),
            .place => |name| app.runOnWindow(.@"location.hash", &.{name}),
            .go => |delta| app.host.goHistory(app.tab_id, delta),
            .click => |name| app.run(name, .click),
            .submit => |name| app.run(name, .submit),
            .change => try app.change(&.{.{ .set_attribute = .{ .node_id = app.find("there").id, .name = "title", .value = "new" } }}),
            .tap => |name| app.press(name),
            .key => app.pressAnyKey(),
            .app_opens => |url| app.go(url),
        };
    }
};

fn open() !*TestApp {
    const app = try TestApp.open(page);
    app.page = page;
    app.shows_history = true;
    app.shows_changes = true;
    return app;
}

test "a script says how its next page opens, whatever leads there" {
    for ([_]Step{
        .{ .push = "/next" },    .{ .push = "/#/orders/5" }, .{ .place = "/orders/5" }, .{ .open = "/next" }, .{ .click = "link" },
        .{ .click = "forward" }, .{ .tap = "link" },         .{ .tap = "forward" },     .{ .submit = "get" }, .{ .submit = "post" },
    }) |way| for ([_]struct { []const []const u8, ?Hint }{
        .{ &.{"push"}, .push },
        .{ &.{"sheet"}, .sheet },
        .{ &.{"fullScreenCover"}, .full_screen_cover },
        .{ &.{"popToRoot"}, .pop_to_root },
        // The first one of the four counts. A page can have others of its own.
        .{ &.{ "forwards", "sheet", "push" }, .sheet },
        .{ &.{}, null },
        .{ &.{ "Push", "push ", "replace" }, null },
        .{ &.{ "fullscreencover", "pop_to_root" }, null },
    }) |case| {
        errdefer std.debug.print("{any} with {s}\n", .{ way, if (case[0].len > 0) case[0][0] else "nothing" });
        const app = try open();
        defer app.close();
        var script = Script{ .app = app };
        defer script.deinit();
        try script.run(&.{ .{ .begin = case[0] }, way });
        // Without such a name, a link for a push still is one.
        const is_push = switch (way) {
            .click, .tap => |name| std.mem.eql(u8, name, "forward"),
            else => false,
        };
        try std.testing.expectEqual(case[1] orelse if (is_push) Hint.push else Hint.none, app.hint);
    };
}

const now = "> the same page is now ";
const still = "> still the page ";

/// Without the site in the addresses
fn expectLog(app: *TestApp, expected: []const u8) !void {
    const short = try std.mem.replaceOwned(u8, std.testing.allocator, app.log.items, TestApp.origin, "");
    defer std.testing.allocator.free(short);
    app.log.clearRetainingCapacity();
    try std.testing.expectEqualStrings(expected, short);
}

const Case = struct { steps: []const Step, expected: []const u8, entries: []const u8 = "" };

fn play(cases: []const Case) !void {
    for (cases, 1..) |case, number| {
        errdefer std.debug.print("in case {d}\n", .{number});
        const app = try open();
        defer app.close();
        var script = Script{ .app = app };
        defer script.deinit();
        try script.run(case.steps);
        try expectLog(app, case.expected);
        if (case.entries.len > 0) try app.expectEntries(case.entries);
    }
}

test "the first new entry gets the hint, as long as update runs" {
    const push = [_][]const u8{"push"};
    try play(&.{
        .{ .steps = &.{ .{ .begin = &push }, .{ .push = "/a" }, .{ .push = "/b" }, .{ .end = 0 }, .{ .push = "/c" } }, .expected = now ++ "/a at 1 push\n" ++ now ++ "/b at 2 \n" ++ now ++ "/c at 3 \n" },
        .{ .steps = &.{ .{ .begin = &push }, .{ .end = 0 }, .{ .push = "/a" } }, .expected = now ++ "/a at 1 \n" },
        // A page from the server comes late, and has it all the same.
        .{ .steps = &.{ .{ .begin = &push }, .{ .open = "/next" } }, .expected = "GET /next \n> page /next at 1 push\n" },
        // None of these is a new entry.
        .{
            .steps = &.{ .{ .begin = &push }, .{ .swap = "/?a" }, .{ .replace = "#there" }, .{ .push = "/b" }, .{ .swap = "/c" } },
            .expected = now ++ "/?a at 0 \n" ++ now ++ "/?a#there at 0 \n" ++ now ++ "/b at 1 push\n" ++ now ++ "/c at 1 \n",
        },
        .{ .steps = &.{ .{ .push = "/a" }, .{ .begin = &push }, .{ .go = -1 }, .{ .push = "/b" } }, .expected = now ++ "/a at 1 \n" ++ still ++ "/ at 0 \n" ++ now ++ "/b at 1 push\n" },
        .{ .steps = &.{ .{ .begin = &push }, .{ .open = "/" } }, .expected = "GET / \n> page / at 0 replace\n" },
        .{ .steps = &.{ .{ .begin = &push }, .{ .open = "https://bank.example/" }, .{ .push = "/a" } }, .expected = "> open https://bank.example/ in the browser\n" ++ now ++ "/a at 1 push\n" },
        // A place on the page is one, but the page is there already.
        .{ .steps = &.{ .{ .begin = &push }, .{ .place = "there" }, .{ .push = "/a" } }, .expected = now ++ "/#there at 1 \n" ++ now ++ "/a at 2 \n" },
        // `types` counts as it is when the entry is made.
        .{ .steps = &.{ .{ .begin = &.{} }, .{ .types = .{ 0, &.{ "mine", "sheet" } } }, .{ .push = "/a" } }, .expected = now ++ "/a at 1 sheet\n" },
        .{ .steps = &.{ .{ .begin = &push }, .{ .types = .{ 0, &.{} } }, .{ .push = "/a" } }, .expected = now ++ "/a at 1 \n" },
        // A second transition ends nothing. If both can give a hint, the last one counts.
        .{ .steps = &.{ .{ .begin = &push }, .{ .begin = &.{} }, .{ .push = "/a" }, .{ .push = "/b" } }, .expected = now ++ "/a at 1 push\n" ++ now ++ "/b at 2 \n" },
        .{ .steps = &.{ .{ .begin = &push }, .{ .begin = &.{"sheet"} }, .{ .push = "/a" }, .{ .push = "/b" } }, .expected = now ++ "/a at 1 sheet\n" ++ now ++ "/b at 2 push\n" },
        .{ .steps = &.{ .{ .begin = &push }, .{ .begin = &.{"sheet"} }, .{ .end = 1 }, .{ .push = "/a" } }, .expected = now ++ "/a at 1 push\n" },
        // The app opens its pages as it likes.
        .{ .steps = &.{ .{ .begin = &push }, .{ .app_opens = "/next" } }, .expected = "GET /next \n> page /next at 1 \n" },
    });
}

test "what a script has planned counts from the moment at which it has planned it" {
    const Handlers = struct {
        fn begin(app: *TestApp) void {
            app.runOnWindow(.@"document.startViewTransition", &.{"push"});
        }
        fn end(app: *TestApp) void {
            app.runOnWindow(.@"transition.updateCallbackDone", &.{"1"});
        }
        fn openInside(app: *TestApp) void {
            begin(app);
            for ([_][]const u8{ "/done", "/next" }) |url| app.runOnWindow(.@"location.assign", &.{url});
            end(app);
            app.runOnWindow(.@"history.pushState", &.{"/a"});
        }
        fn openBefore(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"/next"});
            begin(app);
            end(app);
        }
        fn openAfter(app: *TestApp) void {
            begin(app);
            end(app);
            app.runOnWindow(.@"location.assign", &.{"/next"});
        }
    };
    for ([_]struct { *const fn (*TestApp) void, []const u8 }{
        .{ Handlers.openInside, now ++ "/a at 1 \nGET /next \n> page /next at 2 push\n" },
        .{ Handlers.openBefore, "GET /next \n> page /next at 1 \n" },
        .{ Handlers.openAfter, "GET /next \n> page /next at 1 \n" },
    }) |case| {
        const app = try open();
        defer app.close();
        app.on, app.then = .{ "click", case[0] };
        app.press("button");
        try expectLog(app, case[1]);
        // Nothing is left of it.
        try std.testing.expectEqual(0, app.host.tabs.getPtr(app.tab_id).?.page.transitions.list.items.len);
    }
}

test "a page from the server has it, however late it comes" {
    const app = try open();
    defer app.close();
    app.shows_loading, app.answers_later = .{ true, true };
    app.answers = &.{.{ .status = 302, .location = "/done" }};
    var script = Script{ .app = app };
    defer script.deinit();
    try script.run(&.{ .{ .begin = &.{"sheet"} }, .{ .open = "/next" }, .{ .end = 0 } });
    for (0..2) |_| try std.testing.expectEqual(.sent, try app.answerNow());
    try expectLog(app, "> loads /next as sheet\nGET /next \nGET /done \n> page /done at 1 sheet\n");
}

test "it counts more than the hint of a link, which is used up then" {
    const app = try open();
    defer app.close();
    app.script = struct {
        fn stop(_: *TestApp, event: *const types.PageEvent) bool {
            return std.mem.eql(u8, event.name, "click");
        }
    }.stop;
    var script = Script{ .app = app };
    defer script.deinit();
    const link = app.find("forward").id;
    try script.run(&.{ .{ .tap = "forward" }, .{ .begin = &.{"sheet"} }, .{ .push = "/a" } });
    try std.testing.expectEqual(link, app.source);
    try script.run(&.{.{ .push = "/b" }});
    try std.testing.expectEqual(null, app.source);
    try expectLog(app, now ++ "/a at 1 sheet\n" ++ now ++ "/b at 2 \n");
    // What the client has already shown as a push stays one.
    try script.run(&.{ .{ .tap = "forward" }, .{ .push = "/c" }, .{ .begin = &.{"sheet"} }, .{ .end = 1 } });
    try expectLog(app, now ++ "/c at 3 push\n");
}

test "a router that makes the entry first can still say how it opens, until the page changes" {
    const push = [_][]const u8{"push"};
    const a = now ++ "/a at 1 \n";
    const a_is_a_push = now ++ "/a at 1 push\n";
    const change = "> there changes\n";
    try play(&.{
        // The client hears it before the first change of `update`, or at the end.
        .{ .steps = &.{ .{ .push = "/a" }, .{ .begin = &push }, .change, .change, .{ .end = 0 } }, .expected = a ++ a_is_a_push ++ change ++ change },
        .{ .steps = &.{ .{ .push = "/a" }, .change, .{ .begin = &push }, .{ .end = 0 }, .change }, .expected = a ++ change ++ a_is_a_push ++ change },
        .{ .steps = &.{ .{ .push = "/a" }, .{ .swap = "/b" }, .{ .begin = &push }, .{ .end = 0 } }, .expected = a ++ now ++ "/b at 1 \n" ++ now ++ "/b at 1 push\n" },
        .{ .steps = &.{ .{ .place = "/orders/5" }, .{ .begin = &push }, .{ .end = 0 } }, .expected = now ++ "/#/orders/5 at 1 \n" ++ now ++ "/#/orders/5 at 1 push\n" },
        .{ .steps = &.{ .{ .push = "/a" }, .{ .begin = &.{} }, .{ .types = .{ 0, &push } }, .change }, .expected = a ++ a_is_a_push ++ change },
        // A new entry counts more. After that, the older one stays as it is.
        .{ .steps = &.{ .{ .push = "/a" }, .{ .begin = &push }, .{ .push = "/b" }, .change, .{ .end = 0 } }, .expected = a ++ now ++ "/b at 2 push\n" ++ change },
        .{ .steps = &.{ .{ .push = "/a" }, .{ .begin = &push }, .change, .{ .push = "/b" }, .{ .end = 0 } }, .expected = a ++ a_is_a_push ++ change ++ now ++ "/b at 2 \n" },
        // Too late: the page has changed already.
        .{ .steps = &.{ .{ .push = "/a" }, .{ .begin = &.{} }, .change, .{ .types = .{ 0, &push } }, .{ .end = 0 } }, .expected = a ++ change },
        // The user has done something on the page since. A key is not enough, because it can be the end of the tap.
        .{ .steps = &.{ .{ .push = "/a" }, .key, .{ .begin = &push }, .{ .end = 0 } }, .expected = a ++ a_is_a_push },
        .{ .steps = &.{ .{ .push = "/a" }, .{ .tap = "button" }, .{ .begin = &push }, .change, .{ .end = 0 } }, .expected = a ++ change },
        .{ .steps = &.{ .{ .push = "/a" }, .{ .begin = &push }, .{ .tap = "button" }, .change, .{ .end = 0 } }, .expected = a ++ change },
        // Another transition has come since, so that one was for the entry.
        .{ .steps = &.{ .{ .push = "/a" }, .{ .begin = &.{} }, .{ .begin = &push }, .change, .{ .end = 1 }, .{ .end = 0 } }, .expected = a ++ change },
        // The entry in front is another one now.
        .{ .steps = &.{ .{ .push = "/a" }, .{ .begin = &push }, .{ .go = -1 }, .change, .{ .end = 0 } }, .expected = a ++ still ++ "/ at 0 \n" ++ change },
        .{ .steps = &.{ .{ .push = "/a" }, .{ .go = -1 }, .{ .go = 1 }, .{ .begin = &push }, .{ .end = 0 } }, .expected = a ++ still ++ "/ at 0 \n" ++ still ++ "/a at 1 \n" },
        // No script has made these, or the page is there already.
        .{ .steps = &.{ .{ .tap = "hash" }, .{ .begin = &push }, .{ .end = 0 } }, .expected = now ++ "/#/orders/5 at 1 \n" },
        .{ .steps = &.{ .{ .app_opens = "/#/orders/5" }, .{ .begin = &push }, .{ .end = 0 } }, .expected = now ++ "/#/orders/5 at 1 \n" },
        .{ .steps = &.{ .{ .push = "/#there" }, .{ .begin = &push }, .{ .end = 0 } }, .expected = now ++ "/#there at 1 \n" },
        .{ .steps = &.{ .{ .open = "/next" }, .{ .begin = &push }, .{ .end = 0 } }, .expected = "GET /next \n> page /next at 1 \n" },
        .{ .steps = &.{ .{ .begin = &push }, .change, .{ .end = 0 } }, .expected = change },
    });
}

test "a sheet stays one for later steps, and popToRoot leaves all other entries" {
    try play(&.{
        .{
            .steps = &.{ .{ .begin = &.{"sheet"} }, .{ .push = "/a" }, .{ .swap = "/b" }, .{ .go = -1 }, .{ .go = 1 } },
            .expected = now ++ "/a at 1 sheet\n" ++ now ++ "/b at 1 \n" ++ still ++ "/ at 0 \n" ++ still ++ "/b at 1 sheet\n",
        },
        .{
            .steps = &.{ .{ .push = "/a" }, .{ .begin = &.{"fullScreenCover"} }, .{ .end = 0 }, .{ .go = -1 }, .{ .go = 1 } },
            .expected = now ++ "/a at 1 \n" ++ now ++ "/a at 1 full_screen_cover\n" ++ still ++ "/ at 0 \n" ++ still ++ "/a at 1 full_screen_cover\n",
        },
        .{
            .steps = &.{ .{ .push = "/a" }, .{ .open = "/next" }, .{ .push = "/b" }, .{ .begin = &.{"popToRoot"} }, .{ .push = "/c" }, .{ .push = "/d" } },
            .expected = now ++ "/a at 1 \nGET /next \n> page /next at 2 \n" ++ now ++ "/b at 3 \n" ++ now ++ "/c at 0 pop_to_root\n" ++ now ++ "/d at 1 \n",
            .entries = "/c [/d]",
        },
        .{
            .steps = &.{ .{ .open = "/next" }, .{ .push = "/a" }, .{ .push = "/b" }, .{ .begin = &.{"popToRoot"} }, .{ .end = 0 } },
            .expected = "GET /next \n> page /next at 1 \n" ++ now ++ "/a at 2 \n" ++ now ++ "/b at 3 \n" ++ now ++ "/b at 0 pop_to_root\n",
            .entries = "[/b]",
        },
    });
}

test "a page that can ask is lost with popToRoot, and the console says why" {
    const lost = "> console: Nobody was asked before leaving /, because a script of another page has gone back to the start with popToRoot.\n";
    for ([_]bool{ true, false }) |is_new| {
        const app = try open();
        defer app.close();
        app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
        app.pressAnyKey();
        app.push("/next");
        if (!is_new) app.runOnWindow(.@"history.pushState", &.{"/a"});
        app.log.clearRetainingCapacity();
        app.runOnWindow(.@"document.startViewTransition", &.{"popToRoot"});
        if (is_new) app.runOnWindow(.@"history.pushState", &.{"/a"}) else app.runOnWindow(.@"transition.updateCallbackDone", &.{"1"});
        try expectLog(app, lost ++ now ++ "/a at 0 pop_to_root\n> can ask: -1\n");
        try std.testing.expectEqual(0, app.host.tabs.getPtr(app.tab_id).?.kept_pages.count());
    }
}

test "a transition survives running out of memory" {
    const Steps = struct {
        fn call(host: *mock_host.MockHost, tab_id: types.TabID, name: page_scripts.Name, arguments: []const []const u8) void {
            var answer = page_scripts.run(host, tab_id, 0, name, arguments) catch return;
            answer.deinit(host.allocator);
        }
        fn load(host: *mock_host.MockHost, tab_id: types.TabID) void {
            _ = host.loadVML(tab_id, "https://app.example/", "<Text/>", false) catch return;
            _ = host.loadVML(tab_id, "https://app.example/next", "<Text/>", false) catch return;
        }
        fn present(host: *mock_host.MockHost, tab_id: types.TabID) void {
            call(host, tab_id, .@"history.pushState", &.{"/a"});
            call(host, tab_id, .@"document.startViewTransition", &.{"sheet"});
            call(host, tab_id, .@"transition.updateCallbackDone", &.{"1"});
            call(host, tab_id, .@"document.startViewTransition", &.{"popToRoot"});
            call(host, tab_id, .@"history.pushState", &.{"/b"});
        }
    };
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{Steps.load}, Steps.present);
}
