//! A tab begins to load another page, and that ends with the page or without one (client-spec 4.2; HTML, section 7.4.2.2).
//!
//! A tab loads one page at a time. Something newer takes its place, and from then on, no answer to the older one counts any more.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const Request = @import("requests.zig").Request;
const form_submission = @import("form_submission.zig");
const leaving = @import("leaving.zig");
const mock_host = @import("mock_host.zig");
const MockHost = mock_host.MockHost;
const TabState = mock_host.TabState;
const TabID = types.TabID;

/// What comes next in a tab
pub const Navigation = struct {
    /// Tells it from a later one.
    number: u64,
    beginning: Beginning,
    /// How often the user had tapped, typed or pressed a key by then
    tap_count: u64,
    /// The tap that counts if the server leads to another website, however long that takes
    tap: ?u64,
    /// The client knows of it, so it also has to hear how it ends.
    is_told: bool = false,
    /// What is on its way to a server right now
    loading: ?*Loading = null,

    fn deinit(self: *const Navigation) void {
        if (self.beginning.request) |request| request.release();
        if (self.loading) |loading| loading.destroy();
    }
};

pub const Beginning = struct {
    /// What the server gets first. Null if a form still has to read its files.
    request: ?*Request,
    hint: types.PresentationHint = .none,
    /// The step that leads to an entry. Null for a new page, and if a page is loaded again.
    step: ?leaving.Step = null,
    cause: mock_host.Cause,
};

/// A page that comes from a server
pub const Loading = struct {
    allocator: Allocator,
    /// What the tab wants, and what it asks for now, after all redirects so far
    first: *Request,
    request: *Request,
    redirects: usize = 0,
    presentation_hint: types.PresentationHint,
    history_mode: mock_host.HistoryMode,
    cause: mock_host.Cause,
    /// The number of the last request, and whether a cache answers to it
    request_number: u64 = 0,
    is_from_cache: bool = false,

    /// Copies everything, because the server can answer much later.
    pub fn create(
        allocator: Allocator,
        request: *Request,
        presentation_hint: types.PresentationHint,
        history_mode: mock_host.HistoryMode,
        cause: mock_host.Cause,
    ) Allocator.Error!*Loading {
        const self = try allocator.create(Loading);
        errdefer allocator.destroy(self);
        const mode = try history_mode.clone(allocator);
        self.* = .{ .allocator = allocator, .first = request.retain(), .request = request.retain(), .presentation_hint = presentation_hint, .history_mode = mode, .cause = cause };
        return self;
    }

    pub fn destroy(self: *Loading) void {
        self.first.release();
        self.request.release();
        self.history_mode.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};

/// Finds the route for the next request of a page. From now on, `take` finds `loading`, also if the route answers on another thread before
/// it has returned. Returns null if something newer has taken the place of this page. Takes over `loading`.
pub fn prepare(host: *MockHost, tab_id: TabID, loading: *Loading, is_own: bool) ?MockHost.Question {
    const number = loading.history_mode.navigation().?;
    {
        host.mutex.lock();
        defer host.mutex.unlock();
        if (host.tabs.getPtr(tab_id)) |tab| if (tab.isUnderWay(number)) {
            if (host.prepareLocked(tab_id, loading.request, is_own)) |question| {
                loading.request_number, loading.is_from_cache = .{ question.number, question.is_from_cache };
                tab.navigation.?.loading = loading;
                return question;
            } else |_| {}
        };
    }
    loading.destroy();
    end(host, tab_id, number, .no_page);
    return null;
}

/// The page that waits for the answer to this request
fn findLocked(host: *MockHost, request_number: u64) ?struct { tab_id: TabID, navigation: *Navigation } {
    var tabs = host.tabs.iterator();
    while (tabs.next()) |entry| {
        const navigation = if (entry.value_ptr.navigation) |*known| known else continue;
        const loading = navigation.loading orelse continue;
        if (loading.request_number == request_number) return .{ .tab_id = entry.key_ptr.*, .navigation = navigation };
    }
    return null;
}

pub fn isWaitingFor(host: *MockHost, request_number: u64) bool {
    host.mutex.lock();
    defer host.mutex.unlock();
    return findLocked(host, request_number) != null;
}

/// Whoever has the answer to a request takes the page. Null if nobody waits for it any more.
pub fn take(host: *MockHost, request_number: u64) ?struct { tab_id: TabID, loading: *Loading } {
    host.mutex.lock();
    defer host.mutex.unlock();
    const found = findLocked(host, request_number) orelse return null;
    defer found.navigation.loading = null;
    return .{ .tab_id = found.tab_id, .loading = found.navigation.loading.? };
}

/// The tab goes to another page now, and to no older one any more. Returns the number of this navigation.
pub fn beginLocked(host: *MockHost, tab_id: TabID, tab: *TabState, beginning: Beginning, should_drain: *bool) u64 {
    supersedeLocked(host, tab_id, tab, if (beginning.step == null) .new_page else .step, should_drain);
    if (tab.failed) |*failed| failed.deinit();
    tab.failed = null;
    tab.last_navigation += 1;
    // The user can also have tapped on the page right before the client begins something.
    const cause = if (beginning.cause.isFromClient()) host.causeOfPageLocked(tab) else beginning.cause;
    tab.navigation = .{ .number = tab.last_navigation, .beginning = beginning, .tap_count = tab.tap_count, .tap = cause.tap };
    if (beginning.request) |request| _ = request.retain();
    return tab.last_navigation;
}

/// The client hears that the page loads. If the engine has kept the page, it is there at once, so nobody has to know.
pub fn tellLocked(host: *MockHost, tab_id: TabID, tab: *TabState, started: *const types.NavigationStarted, should_drain: *bool) void {
    host.sendLocked(tab_id, .navigation_started, mock_host.encodeNavigationStarted(host.allocator, started), should_drain) catch return;
    tab.navigation.?.is_told = true;
}

/// Everybody has agreed to a new page. Returns the number of this navigation, or null if the tab is gone.
pub fn begin(host: *MockHost, tab_id: TabID, url: []const u8, beginning: Beginning) ?u64 {
    host.mutex.lock();
    var should_drain = false;
    defer if (should_drain) host.drainDeliveriesLoop();
    defer host.mutex.unlock();
    const tab = if (host.is_shutdown) return null else host.tabs.getPtr(tab_id) orelse return null;
    const number = beginLocked(host, tab_id, tab, beginning, &should_drain);
    const started = types.NavigationStarted{ .tab_id = tab_id, .url = url, .presentation_hint = beginning.hint, .source_node_id = beginning.cause.source };
    tellLocked(host, tab_id, tab, &started, &should_drain);
    return number;
}

/// The page is there. Its navigation event says so.
pub fn arriveLocked(tab: *TabState) void {
    if (tab.navigation) |*navigation| navigation.deinit();
    tab.navigation = null;
}

/// Something newer leads elsewhere. If that is no step, the client hears which page stays until then, because it can have gone back
/// already.
pub fn supersedeLocked(host: *MockHost, tab_id: TabID, tab: *TabState, by: enum { step, new_page }, should_drain: *bool) void {
    const old = tab.navigation orelse return;
    if (old.beginning.step != null and by == .new_page) host.sendEntryLocked(tab_id, tab, .same_document_traverse, should_drain) catch {};
    forgetLocked(host, tab_id, tab, .superseded, should_drain);
}

/// No page comes. The one in front stays.
pub fn endLocked(host: *MockHost, tab_id: TabID, tab: *TabState, reason: types.AbortReason, should_drain: *bool) void {
    const old = tab.navigation orelse return;
    if (reason != .failure) {
        // The client can have gone back already.
        if (old.beginning.step != null) host.sendEntryLocked(tab_id, tab, .same_document_traverse, should_drain) catch {};
        // If the tab has shown no page yet, `retry` asks for this one again.
        if (tab.currentEntry() == null) if (old.beginning.step) |step| {
            tab.keepForRetry(.{ .traverse = .{ .to = step.to } });
        } else if (old.beginning.request) |request| {
            tab.keepForRetry(.{ .open = .{ .request = request.retain(), .presentation_hint = old.beginning.hint } });
        };
    }
    forgetLocked(host, tab_id, tab, reason, should_drain);
}

/// Does nothing if this navigation has ended already.
pub fn end(host: *MockHost, tab_id: TabID, number: u64, reason: types.AbortReason) void {
    host.mutex.lock();
    var should_drain = false;
    if (host.tabs.getPtr(tab_id)) |tab| if (tab.isUnderWay(number)) endLocked(host, tab_id, tab, reason, &should_drain);
    host.mutex.unlock();
    if (should_drain) host.drainDeliveriesLoop();
}

fn forgetLocked(host: *MockHost, tab_id: TabID, tab: *TabState, reason: types.AbortReason, should_drain: *bool) void {
    const old = tab.navigation.?;
    tab.navigation = null;
    defer old.deinit();
    host.cancelUploadLocked(tab_id, tab, should_drain);
    if (!old.is_told) return;
    const aborted = types.NavigationAborted{ .tab_id = tab_id, .reason = reason };
    host.sendLocked(tab_id, .navigation_aborted, mock_host.encodeNavigationAborted(host.allocator, &aborted), should_drain) catch {};
}

/// The user does not want to wait any longer, or a script calls `window.stop()`. As in most browsers, that also takes back what the
/// script has planned before, except for a step through the history.
pub fn stop(host: *MockHost, tab_id: TabID, who: enum { client, page }) void {
    host.mutex.lock();
    var should_drain = false;
    if (host.tabs.getPtr(tab_id)) |tab| {
        if (who == .page) form_submission.forget(host.allocator, &tab.planned, tab.planned.items.len, .everything);
        if (who == .client or canPageEnd(tab)) endLocked(host, tab_id, tab, .stopped, &should_drain);
    }
    host.mutex.unlock();
    if (should_drain) host.drainDeliveriesLoop();
}

/// What the client loads is the wish of the user, such as a page of a notification. No script ends that by itself, but only if the
/// user has done something on the page since. The real Crane and Chrome do the same.
pub fn canPageEnd(tab: *const TabState) bool {
    const navigation = tab.navigation orelse return true;
    return !navigation.beginning.cause.isFromClient() or navigation.tap_count != tab.tap_count;
}

// ============================================================================
// Tests
// ============================================================================

const page_scripts = @import("page_scripts.zig");
const TestApp = @import("test_app.zig").TestApp;

const page = "<ScrollView id=\"page\"><NavigationLink id=\"forward\" destination=\"/next\"/><HyperlinkButton id=\"link\" NavigateUri=\"/next\"/>" ++
    "<HyperlinkButton id=\"again\" NavigateUri=\"/done\"/><HyperlinkButton id=\"place\" NavigateUri=\"#there\"/><HyperlinkButton id=\"bank\" NavigateUri=\"https://bank.example/\"/>" ++
    "<HyperlinkButton id=\"mail\" NavigateUri=\"mailto:ada@app.example\"/><WebForm id=\"window\" action=\"/next\" target=\"_blank\"/>" ++
    "<WebForm id=\"get\" action=\"/next\"><Button id=\"search\" type=\"submit\"/></WebForm>" ++
    "<WebForm id=\"post\" method=\"post\" action=\"/send\"><TextField id=\"name\" name=\"a\" value=\"1\"/><Button id=\"send\" type=\"submit\"/></WebForm>" ++
    "<WebForm id=\"upload\" method=\"post\" enctype=\"multipart/form-data\" action=\"/send\"><Button id=\"photos\" name=\"photos\" style=\"fileImporter(isPresented: false)\"/>" ++
    "<Button id=\"send photos\" type=\"submit\"/></WebForm><Text id=\"there\"/></ScrollView>";

const done = "https://app.example/done";
const next = "https://app.example/next";
const send = "https://app.example/send";
const second = "https://app.example/?tab=2";

/// How a page begins to load, and what everybody writes down then
const Way = struct {
    name: []const u8,
    does: *const fn (app: *TestApp) void,
    loads: []const u8 = next,
    asks: []const u8 = "GET " ++ next ++ " \n",
    comes: []const u8 = "> page " ++ next ++ " at 3 \n",
    begun_by: enum { user, script, client } = .user,
    is_step: bool = false,
    is_reload: bool = false,
    /// One for each kind, because all pairs would take too long.
    is_typical: bool = false,

    fn press(comptime name: []const u8) *const fn (*TestApp) void {
        return struct {
            fn do(app: *TestApp) void {
                app.press(name);
            }
        }.do;
    }

    fn run(comptime method: page_scripts.Name, comptime arguments: []const []const u8) *const fn (*TestApp) void {
        return struct {
            fn do(app: *TestApp) void {
                app.runOnWindow(method, arguments);
            }
        }.do;
    }

    fn open(comptime hint: types.PresentationHint) *const fn (*TestApp) void {
        return struct {
            fn do(app: *TestApp) void {
                app.host.navigate(app.tab_id, next, hint);
            }
        }.do;
    }

    fn submit(app: *TestApp) void {
        app.run("post", .submit);
    }
    fn click(app: *TestApp) void {
        app.run("forward", .click);
    }
    fn reload(app: *TestApp) void {
        app.host.reload(app.tab_id);
    }
    fn back(app: *TestApp) void {
        app.host.goHistory(app.tab_id, -1);
    }
    fn returnToAnother(app: *TestApp) void {
        app.returnTo("/next", &.{});
    }
};

const get_second = "GET " ++ second ++ " \n";
const ways = [_]Way{
    .{ .name = "a link for a push", .does = Way.press("forward"), .loads = next ++ " as push by forward", .comes = "> page " ++ next ++ " at 3 push\n" },
    .{ .name = "a link", .does = Way.press("link"), .loads = next ++ " by link", .is_typical = true },
    .{ .name = "a link to the page itself", .does = Way.press("again"), .loads = done ++ " as replace by again", .asks = "GET " ++ done ++ " \n", .comes = "> page " ++ done ++ " at 2 replace\n" },
    .{ .name = "a form with get", .does = Way.press("search"), .loads = next ++ "? by search", .asks = "GET " ++ next ++ "? \n", .comes = "> page " ++ next ++ "? at 3 \n" },
    .{ .name = "a form with post", .does = Way.press("send"), .loads = send ++ " by send", .asks = "POST " ++ send ++ " a=1\n", .comes = "> page " ++ send ++ " at 3 \n" },
    .{ .name = "submit()", .does = Way.submit, .loads = send, .asks = "POST " ++ send ++ " a=1\n", .comes = "> page " ++ send ++ " at 3 \n", .begun_by = .script },
    .{ .name = "click()", .does = Way.click, .loads = next ++ " as push by forward", .comes = "> page " ++ next ++ " at 3 push\n", .begun_by = .script },
    .{ .name = "location.assign()", .does = Way.run(.@"location.assign", &.{"/next"}), .begun_by = .script, .is_typical = true },
    .{ .name = "location.replace()", .does = Way.run(.@"location.replace", &.{"/next"}), .loads = next ++ " as replace", .comes = "> page " ++ next ++ " at 2 replace\n", .begun_by = .script },
    .{ .name = "location.reload()", .does = Way.run(.@"location.reload", &.{}), .loads = done ++ " again", .asks = "GET " ++ done ++ " \n", .comes = "> page " ++ done ++ " at 2 \n", .begun_by = .script, .is_reload = true },
    .{ .name = "history.back()", .does = Way.run(.@"history.back", &.{}), .loads = second ++ " again", .asks = get_second, .comes = "> page " ++ second ++ " at 1 \n", .begun_by = .script, .is_step = true },
    .{ .name = "the client", .does = Way.open(.none), .begun_by = .client, .is_typical = true },
    .{ .name = "the client with a push", .does = Way.open(.push), .loads = next ++ " as push", .comes = "> page " ++ next ++ " at 3 push\n", .begun_by = .client },
    .{ .name = "the client with a sheet", .does = Way.open(.sheet), .loads = next ++ " as sheet", .comes = "> page " ++ next ++ " at 3 sheet\n", .begun_by = .client },
    .{ .name = "a reload of the client", .does = Way.reload, .loads = done ++ " again", .asks = "GET " ++ done ++ " \n", .comes = "> page " ++ done ++ " at 2 \n", .begun_by = .client, .is_reload = true },
    .{ .name = "back", .does = Way.back, .loads = second ++ " again", .asks = get_second, .comes = "> page " ++ second ++ " at 1 \n", .begun_by = .client, .is_step = true, .is_typical = true },
    .{ .name = "an entry that the engine does not have", .does = Way.returnToAnother, .loads = next ++ " at an unknown entry", .begun_by = .client, .is_step = true },
};

/// The user is on the page with the most ways out. "Back" leads to an entry whose page the engine does not have any more.
fn open() !*TestApp {
    const app = try TestApp.open(page);
    errdefer app.close();
    app.page = page;
    app.shows_history = true;
    app.shows_loading = true;
    app.runOnWindow(.@"history.pushState", &.{"/?tab=2"});
    app.go("/done");
    app.host.notifyMemoryPressure(2);
    app.log.clearRetainingCapacity();
    return app;
}

const stays = "> still the page " ++ done ++ " at 2 \n";

fn urlOf(way: Way) []const u8 {
    return way.loads[0 .. std.mem.indexOfScalar(u8, way.loads, ' ') orelse way.loads.len];
}

/// Everything that has happened, and nothing loads any more
fn expectLogOf(app: *TestApp, parts: []const []const u8) !void {
    const expected = try std.mem.concat(std.testing.allocator, u8, parts);
    defer std.testing.allocator.free(expected);
    try app.expectLog(expected);
    try std.testing.expectEqual(null, app.host.tabs.getPtr(app.tab_id).?.navigation);
}

test "the client hears that a page loads, whatever has led to it" {
    for (ways) |way| {
        errdefer std.debug.print("{s}\n", .{way.name});
        const app = try open();
        defer app.close();
        way.does(app);
        try expectLogOf(app, &.{ "> loads ", way.loads, "\n", way.asks, way.comes });
    }
}

test "the client hears why no page comes, after what there is to say about it" {
    const pdf = types.RouteResponse{ .content_type = "application/pdf", .body = "%PDF-1.7" };
    for (ways) |way| {
        for ([_]struct { types.RouteResponse, types.AbortReason, []const u8 }{
            .{ .{ .status = 204 }, .no_page, "" },
            .{ .{ .status = 302, .location = "https://bank.example/" }, .other_website, "> open https://bank.example/ in the browser\n" },
            .{ pdf, .file, "> file \"" },
            .{ .{ .status = 500 }, .failure, "> failure 500 " },
            .{ .{ .body = "<Text>" }, .failure, "> console: Malformed VML document\n> failure null " },
            .{ .{ .body = "<!DOCTYPE html><Text/>" }, .failure, "> console: VML security violation: DTD/ENTITY declarations are forbidden\n> failure null " },
        }) |case| {
            errdefer std.debug.print("{s} and {s}\n", .{ way.name, @tagName(case[1]) });
            const app = try open();
            defer app.close();
            app.answers = &.{case[0]};
            way.does(app);
            const begin_of_log = try std.mem.concat(std.testing.allocator, u8, &.{ "> loads ", way.loads, "\n", way.asks, case[2] });
            defer std.testing.allocator.free(begin_of_log);
            try std.testing.expectStringStartsWith(app.log.items, begin_of_log);
            const more = app.log.items[begin_of_log.len..];
            // The client can have gone back already. After a failure, it knows that the page stays.
            const stays_too = if (way.is_step and case[1] != .failure) stays else "";
            const end_of_log = try std.mem.concat(std.testing.allocator, u8, &.{ stays_too, "> loads nothing: ", @tagName(case[1]), "\n" });
            defer std.testing.allocator.free(end_of_log);
            try std.testing.expectStringEndsWith(more, end_of_log);
            switch (case[1]) {
                .file, .failure => {
                    // One line about the file or the failure
                    try std.testing.expect(std.mem.indexOf(u8, more, urlOf(way)) != null);
                    try std.testing.expectEqual(1, std.mem.count(u8, more[0 .. more.len - end_of_log.len], "\n"));
                },
                else => try std.testing.expectEqualStrings(end_of_log, more),
            }
            try std.testing.expectEqual(null, app.host.tabs.getPtr(app.tab_id).?.navigation);
            try app.expectEntries(if (std.mem.indexOf(u8, way.name, "does not have") == null) "/ /?tab=2 [/done]" else "/ /?tab=2 [/done] + /next");
        }
    }
}

test "a server can answer later" {
    for (ways) |way| for ([_]bool{ false, true }) |has_redirect| {
        errdefer std.debug.print("{s}, with a redirect: {}\n", .{ way.name, has_redirect });
        const app = try open();
        defer app.close();
        app.answers_later = true;
        way.does(app);
        try app.expectLog(try std.fmt.bufPrint(&log_buffer, "> loads {s}\n{s}", .{ way.loads, way.asks }));
        if (has_redirect) {
            app.answers = &.{.{ .status = 303, .location = "/next?again" }};
            try std.testing.expectEqual(.sent, try app.answerNow());
            try app.expectLog("GET " ++ next ++ "?again \n");
        }
        const request_number = app.request_number;
        try std.testing.expectEqual(.sent, try app.answerNow());
        if (has_redirect) {
            try std.testing.expectStringStartsWith(app.log.items, "> page " ++ next ++ "?again at ");
            app.log.clearRetainingCapacity();
        } else try expectLogOf(app, &.{way.comes});
        // There is only one answer to each request.
        try std.testing.expectEqual(.closed, try app.answerTo(request_number));
        try expectLogOf(app, &.{});
    };
}

var log_buffer: [1024]u8 = undefined;

test "an answer that comes later is no page, or comes too late" {
    const Case = struct { *const fn (*TestApp) void, []const u8 };
    const nothing = Way.run(.@"location.hash", &.{"there"});
    const Meanwhile = struct {
        fn stop(app: *TestApp) void {
            app.host.stop(app.tab_id);
        }
        fn close(app: *TestApp) void {
            app.host.closeTab(app.tab_id, false);
        }
        fn mail(app: *TestApp) void {
            app.press("mail");
        }
        fn silence(app: *TestApp) void {
            std.testing.expectEqual(.sent, app.host.sendAnswerWire(app.request_number, "")) catch @panic("nobody waits");
        }
        fn nonsense(app: *TestApp) void {
            std.testing.expectEqual(.sent, app.host.sendAnswerWire(app.request_number, "\x01")) catch @panic("nobody waits");
        }
        fn later(app: *TestApp) void {
            std.testing.expectEqual(.sent, app.host.sendAnswer(app.request_number, .{ .ending = .later })) catch @panic("nobody waits");
        }
    };
    const silence = "> failure null " ++ next ++ ": The server has not answered.\n> loads nothing: failure\n";
    for ([_]Case{
        .{ Meanwhile.stop, "> loads nothing: stopped\n" },
        .{ Meanwhile.close, "> the tab is gone\n" },
        .{ Meanwhile.mail, "> loads nothing: superseded\n> open mailto:ada@app.example in the browser\n" },
        .{ Meanwhile.silence, silence },
        .{ Meanwhile.nonsense, silence },
        .{ Meanwhile.later, silence },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const app = try open();
        defer app.close();
        app.answers_later = true;
        app.press("link");
        app.log.clearRetainingCapacity();
        case[0](app);
        try app.expectLog(case[1]);
        try std.testing.expectEqual(.closed, try app.answerNow());
        try app.expectLog("");
    }
    // What stays on the page does not end it, and a file is no page.
    const app = try open();
    defer app.close();
    app.answers_later = true;
    app.press("link");
    nothing(app);
    app.log.clearRetainingCapacity();
    app.answers = &.{.{ .content_type = "application/pdf", .body = "%PDF-1.7", .ending = .more_follows }};
    try std.testing.expectEqual(.later, app.host.sendBody(app.request_number, "rest", .complete));
    try std.testing.expectEqual(.sent, try app.answerNow());
    try expectLogOf(app, &.{"> file \"next\" application/pdf of null bytes from " ++ next ++ "\n> loads nothing: file\n"});
    try std.testing.expectEqual(.later, @import("files.zig").send(app.host, app.request_number, "rest", .complete));
}

test "an answer that comes later waits while the user is asked" {
    const app = try open();
    defer app.close();
    app.answers_later = true;
    app.press("link");
    const first = app.request_number;
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
    app.press("again");
    try std.testing.expectEqual(.sent, try app.answerTo(first));
    try std.testing.expect(std.mem.indexOf(u8, app.log.items, "> page ") == null);
    app.log.clearRetainingCapacity();
    app.answerQuestion(false);
    try expectLogOf(app, &.{"> page " ++ next ++ " at 3 \n> can ask: -1\n"});
}

test "a route can send its answer before it has returned, also on another thread" {
    const Server = struct {
        host: *MockHost,
        has_thread: bool,

        fn onRequest(ctx: ?*anyopaque, gpa: Allocator, request_wire: []const u8) Allocator.Error!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const number = std.mem.readInt(u64, request_wire[0..8], .little);
            if (self.has_thread) {
                const thread = std.Thread.spawn(.{}, answer, .{ self.host, number }) catch unreachable;
                thread.join();
            } else answer(self.host, number);
            return try mock_host.encodeRouteResponse(gpa, &.{ .ending = .later });
        }

        fn answer(host: *MockHost, number: u64) void {
            const bytes = mock_host.encodeRouteResponse(std.heap.page_allocator, &.{ .body = "<Text>Here</Text>" }) catch unreachable;
            defer std.heap.page_allocator.free(bytes);
            std.testing.expectEqual(.sent, host.sendAnswerWire(number, bytes)) catch @panic("nobody waits");
        }
    };
    const app = try open();
    defer app.close();
    for ([_]bool{ false, true }, [_][]const u8{ "/a", "/b" }, 3..) |has_thread, path, i| {
        var server = Server{ .host = app.host, .has_thread = has_thread };
        try app.host.registerDynamicRoute(path, .{ .zig = .{ .func = Server.onRequest, .ctx = &server } }, false);
        app.go(path);
        try app.expectLog(try std.fmt.bufPrint(&log_buffer, "> loads https://app.example{s}\n> page https://app.example{s} at {d} \n", .{ path, path, i }));
    }
}

test "what loads nothing has no such event" {
    const app = try open();
    defer app.close();
    app.press("place");
    app.host.goHistory(app.tab_id, -1);
    app.runOnWindow(.@"history.pushState", &.{"/done?a"});
    app.runOnWindow(.@"location.hash", &.{"there"});
    for ([_][]const u8{ "bank", "mail" }) |link| app.press(link);
    app.run("window", .submit);
    app.host.navigate(app.tab_id, "https://bank.example/", .none);
    // The page of a test, and the one before, which the engine has kept
    const commit = try app.host.loadVML(app.tab_id, next, page, false);
    if (commit) |bytes| std.testing.allocator.free(bytes);
    app.host.goHistory(app.tab_id, -1);
    app.host.goHistory(app.tab_id, 1);
    // A page that is broken
    try std.testing.expectError(error.ParseFailed, app.host.loadVML(app.tab_id, next, "<Text>", false));
    app.host.stop(app.tab_id);
    try std.testing.expect(std.mem.indexOf(u8, app.log.items, "> page again") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.log.items, "loads") == null);
}

test "something newer takes its place, but a script does not end by itself what the client has begun" {
    for (ways) |newer| for (ways) |older| {
        if (!newer.is_typical and !older.is_typical) continue;
        // A step counts from an older one, and a reload waits for it.
        if (older.is_step and (newer.is_step or newer.is_reload)) continue;
        errdefer std.debug.print("{s}, and then {s}\n", .{ older.name, newer.name });
        const app = try open();
        defer app.close();
        app.meanwhile = newer.does;
        older.does(app);
        const begins = [_][]const u8{ "> loads ", older.loads, "\n", older.asks };
        if (older.begun_by == .client and newer.begun_by == .script) {
            const says_so = !newer.is_step and !newer.is_reload;
            const console = [_][]const u8{ "> console: Nothing goes to ", urlOf(newer), ", because the app loads another page already.\n" };
            try expectLogOf(app, &(begins ++ (if (says_so) console else [_][]const u8{""} ** 3) ++ [_][]const u8{older.comes}));
            continue;
        }
        const ends = [_][]const u8{ if (older.is_step) stays else "", "> loads nothing: superseded\n" };
        try expectLogOf(app, &(begins ++ ends ++ [_][]const u8{ "> loads ", newer.loads, "\n", newer.asks, newer.comes }));
    };
}

test "a step counts from the entry to which the one before leads, and a reload waits for it" {
    const app = try open();
    defer app.close();
    app.meanwhile = Way.back;
    Way.back(app);
    // The engine still has the source of the first page.
    try expectLogOf(app, &.{ "> loads " ++ second ++ " again\n" ++ get_second, "> loads nothing: superseded\n> loads https://app.example/ again\n> page https://app.example/ at 0 \n" });
    const other = try open();
    defer other.close();
    other.meanwhile = Way.reload;
    Way.back(other);
    try expectLogOf(other, &.{ "> loads " ++ second ++ " again\n" ++ get_second, "> page " ++ second ++ " at 1 \n" });
}

fn stopLoading(app: *TestApp) void {
    app.host.stop(app.tab_id);
}

test "nothing more comes after stop()" {
    for (ways) |way| for ([_]bool{ true, false }) |is_script| {
        errdefer std.debug.print("{s}, stopped by a script: {any}\n", .{ way.name, is_script });
        const app = try open();
        defer app.close();
        app.meanwhile = if (is_script) Way.run(.@"window.stop", &.{}) else stopLoading;
        way.does(app);
        const has_stopped = !is_script or way.begun_by != .client;
        const stopped = [_][]const u8{ if (way.is_step) stays else "", "> loads nothing: stopped\n" };
        try expectLogOf(app, &([_][]const u8{ "> loads ", way.loads, "\n", way.asks } ++ (if (has_stopped) stopped else [_][]const u8{ way.comes, "" })));
        // Now nothing loads any more, so there is nothing to stop, and the next page comes as always.
        stopLoading(app);
        try app.expectLog("");
        app.go("/send");
        try std.testing.expect(std.mem.indexOf(u8, app.log.items, "> page " ++ send ++ " at ") != null);
    };
}

test "a script does not go back within the page while a step of the client leads elsewhere, but it can close the window" {
    const app = try open();
    defer app.close();
    app.runOnWindow(.@"location.hash", &.{"there"});
    app.host.tabs.getPtr(app.tab_id).?.is_script_closable = true;
    app.log.clearRetainingCapacity();
    app.meanwhile = Way.run(.@"history.forward", &.{});
    app.host.goHistory(app.tab_id, -2);
    try expectLogOf(app, &.{ "> loads " ++ second ++ " again\n" ++ get_second, "> page " ++ second ++ " at 1 \n" });
    app.meanwhile = Way.run(.@"window.close", &.{});
    app.host.navigate(app.tab_id, next, .none);
    try app.expectLog("> loads " ++ next ++ "\nGET " ++ next ++ " \n> the tab is gone\n");
}

test "a script can stop what the client has begun if the user has done something on the page since" {
    const app = try open();
    defer app.close();
    app.meanwhile = struct {
        fn do(self: *TestApp) void {
            self.pressAnyKey();
            self.runOnWindow(.@"window.stop", &.{});
        }
    }.do;
    app.host.navigate(app.tab_id, next, .none);
    try expectLogOf(app, &.{"> loads " ++ next ++ "\nGET " ++ next ++ " \n> loads nothing: stopped\n"});
}

test "window.stop() also takes back what the script has planned, except for a step" {
    const Scripts = struct {
        fn plan(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"/next"});
            app.run("post", .submit);
            app.runOnWindow(.@"location.reload", &.{});
            app.runOnWindow(.@"window.stop", &.{});
        }
        fn planStep(app: *TestApp) void {
            app.runOnWindow(.@"history.back", &.{});
            app.runOnWindow(.@"window.stop", &.{});
        }
    };
    const app = try open();
    defer app.close();
    app.on, app.then = .{ "click", Scripts.plan };
    app.press("place");
    try expectLogOf(app, &.{"> the same page is now " ++ done ++ "#there at 3 \n"});
    app.on, app.then = .{ "popstate", Scripts.planStep };
    app.host.goHistory(app.tab_id, -1);
    try expectLogOf(app, &.{ "> still the page " ++ done ++ " at 2 \n> loads " ++ second ++ " again\n" ++ get_second, "> page " ++ second ++ " at 1 \n" });
}

test "what stays on the page does not end what a link has begun, but a step of the user and another app do" {
    const goes_on = "> page " ++ next ++ " ";
    const ends = "> loads nothing: superseded\n";
    const place = done ++ "#there";
    for ([_]struct { *const fn (*TestApp) void, []const u8, []const u8, []const u8 }{
        .{ Way.run(.@"history.pushState", &.{"/done?a"}), "> the same page is now " ++ done ++ "?a at 4 \n", goes_on, "at 5 \n" },
        .{ Way.run(.@"history.replaceState", &.{"/done?a"}), "> the same page is now " ++ done ++ "?a at 3 \n", goes_on, "at 4 \n" },
        .{ Way.run(.@"location.hash", &.{"else"}), "> the same page is now " ++ done ++ "#else at 4 \n", goes_on, "at 5 \n" },
        .{ Way.press("place"), "> the same page is now " ++ place ++ " at 3 \n", goes_on, "at 4 \n" },
        .{ Way.run(.@"history.back", &.{}), "> still the page " ++ done ++ " at 2 \n", goes_on, "at 3 \n" },
        .{ openWindow, "> open " ++ next ++ "? in the new_window\n", goes_on, "at 4 \n" },
        .{ Way.back, ends, "> still the page " ++ done ++ " at 2 \n", "" },
        .{ Way.press("bank"), ends, "> open https://bank.example/ in the browser\n", "" },
        .{ Way.press("mail"), ends, "> open mailto:ada@app.example in the browser\n", "" },
    }, 1..) |case, number| {
        errdefer std.debug.print("in case {d}\n", .{number});
        const app = try open();
        defer app.close();
        app.press("place");
        app.log.clearRetainingCapacity();
        app.meanwhile = case[0];
        app.press("link");
        try expectLogOf(app, &.{ "> loads " ++ next ++ " by link\nGET " ++ next ++ " \n", case[1], case[2], case[3] });
    }
}

fn openWindow(app: *TestApp) void {
    app.run("window", .submit);
}

test "a page that is loaded again comes at the entry that a script has made since" {
    const app = try open();
    defer app.close();
    app.meanwhile = Way.run(.@"history.pushState", &.{"/done?a"});
    app.host.reload(app.tab_id);
    try expectLogOf(app, &.{"> loads " ++ done ++ " again\nGET " ++ done ++ " \n> the same page is now " ++ done ++ "?a at 3 \n> page " ++ done ++ " at 3 \n"});
}

test "nobody follows a redirect if something newer has come" {
    const app = try open();
    defer app.close();
    app.answers = &.{.{ .status = 302, .location = "/done" }};
    app.meanwhile = stopLoading;
    app.press("link");
    try expectLogOf(app, &.{"> loads " ++ next ++ " by link\nGET " ++ next ++ " \n> loads nothing: stopped\n"});
}

test "a form begins to load before the client reads its files" {
    const Actions = struct {
        fn fail(app: *TestApp) void {
            app.answerCall(.{ .@"error" = .{ .name = "NotFoundError", .message = "" } }) catch {};
        }
    };
    for ([_]struct { *const fn (*TestApp) void, []const u8 }{
        .{ stopLoading, "> forget the call\n> loads nothing: stopped\n" },
        .{ Way.press("link"), "> forget the call\n> loads nothing: superseded\n> loads " ++ next ++ " by link\nGET " ++ next ++ " \n> page " ++ next ++ " at 3 \n" },
        .{ Actions.fail, "> failure null " ++ send ++ ": A file of the form cannot be read any more.\n> loads nothing: failure\n" },
    }) |case| {
        const app = try open();
        defer app.close();
        app.hear("photos", "change", "{\"files\": [{\"id\": \"a\", \"name\": \"a.txt\", \"type\": \"text/plain\", \"size\": 3}]}");
        app.press("send photos");
        try app.expectLog("> loads " ++ send ++ " by send photos\n> call fyre.files.read {\"id\":\"a\",\"offset\":0,\"length\":3}\n");
        case[0](app);
        try expectLogOf(app, &.{case[1]});
        // Nobody waits for the file any more.
        try app.answerCall(.{ .bytes = "abc" });
        try app.expectLog("");
    }
}

test "the first page of a tab can be stopped, and comes after a retry" {
    const app = try open();
    defer app.close();
    app.meanwhile = struct {
        fn do(self: *TestApp) void {
            self.host.stop(self.host.next_tab_id - 1);
        }
    }.do;
    const tab_id = try app.host.createTab(next, null);
    const begins = "> loads " ++ next ++ "\nGET " ++ next ++ " \n";
    try app.expectLog(begins ++ "> loads nothing: stopped\n");
    app.host.retry(tab_id, true);
    try app.expectLog(begins ++ "> page " ++ next ++ " at 0 \n");
}

/// The user has something to lose now, and wants to go elsewhere.
fn wantToLeave(app: *TestApp) void {
    app.pressAnyKey();
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
    app.press("again");
}

const asks_to_leave = "> question before_unload from https://app.example\n";

test "a page still loads while the user is asked about something newer, and comes if the user stays" {
    const dropped = "> loads nothing: superseded\n> loads " ++ done ++ " as replace by again\nGET " ++ done ++ " \n> page " ++ done ++ " at 2 replace\n";
    for (ways) |way| {
        errdefer std.debug.print("{s}\n", .{way.name});
        const begins = [_][]const u8{ "> loads ", way.loads, "\n", way.asks, asks_to_leave };
        for ([_]bool{ true, false }) |leaves| {
            const app = try open();
            defer app.close();
            app.meanwhile = wantToLeave;
            way.does(app);
            try expectVisible(app, &begins);
            app.answerQuestion(leaves);
            try expectVisible(app, if (leaves) &.{ if (way.is_step) stays else "", dropped } else &.{way.comes});
            try std.testing.expectEqual(null, app.host.tabs.getPtr(app.tab_id).?.navigation);
        }
        // The same if the user answers before the server does
        const app = try open();
        defer app.close();
        app.meanwhile = struct {
            fn do(self: *TestApp) void {
                wantToLeave(self);
                self.answerQuestion(false);
            }
        }.do;
        way.does(app);
        try expectVisible(app, &(begins ++ [_][]const u8{way.comes}));
    }
}

test "what is no page does not wait for the user, and nothing comes after stop()" {
    const begins = "> loads " ++ next ++ " by link\nGET " ++ next ++ " \n" ++ asks_to_leave;
    for ([_]types.RouteResponse{ .{ .status = 204 }, .{ .body = page } }) |answer| {
        const app = try open();
        defer app.close();
        app.answers = &.{answer};
        app.meanwhile = wantToLeave;
        app.press("link");
        const is_page = answer.status == 200;
        try expectVisible(app, &.{ begins, if (is_page) "" else "> loads nothing: no_page\n" });
        stopLoading(app);
        try expectVisible(app, &.{if (is_page) "> loads nothing: stopped\n" else ""});
        app.answerQuestion(false);
        try expectVisible(app, &.{""});
    }
}

test "a page that has waited does not come if the user only moves on the page in front" {
    const app = try open();
    defer app.close();
    app.host.setTime(0);
    app.runOnWindow(.@"location.hash", &.{"there"});
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault", "900" });
    app.meanwhile = struct {
        fn do(self: *TestApp) void {
            self.host.goHistory(self.tab_id, -2);
        }
    }.do;
    app.host.navigate(app.tab_id, next, .none);
    app.host.advanceClock(900);
    app.log.clearRetainingCapacity();
    // The script of the page has not answered to the step back yet.
    app.host.goHistory(app.tab_id, 2);
    try expectLogOf(app, &.{"> loads nothing: superseded\n> still the page " ++ done ++ "#there at 3 \n"});
    app.host.advanceClock(5000);
    try app.expectLog("");
}

/// Without what the client hears about pages that can ask
fn expectVisible(app: *TestApp, parts: []const []const u8) !void {
    const expected = try std.mem.concat(std.testing.allocator, u8, parts);
    defer std.testing.allocator.free(expected);
    var found: std.ArrayList(u8) = .empty;
    defer found.deinit(std.testing.allocator);
    var lines = std.mem.splitScalar(u8, app.log.items, '\n');
    while (lines.next()) |line| {
        if (line.len > 0 and !std.mem.startsWith(u8, line, "> can ask")) try found.print(std.testing.allocator, "{s}\n", .{line});
    }
    app.log.clearRetainingCapacity();
    try std.testing.expectEqualStrings(expected, found.items);
}

test "the moment of the tap counts, however long the user and the server need" {
    const file = types.RouteResponse{ .content_type = "application/pdf" };
    const another_website = types.RouteResponse{ .status = 302, .location = "https://bank.example/" };
    const Server = struct {
        fn think(app: *TestApp) void {
            app.host.advanceClock(6_000);
        }
        fn thinkWhileTheUserTaps(app: *TestApp) void {
            think(app);
            app.pressAnyKey();
        }
    };
    for (ways) |way| for ([_]types.RouteResponse{ another_website, file }) |answer| for ([_]struct { bool, bool, bool }{
        .{ false, false, false }, .{ true, false, false }, .{ true, true, false }, .{ true, false, true },
    }) |before| {
        const has_tapped, const can_ask, const answers_later = before;
        const is_file = answer.status == 200;
        errdefer std.debug.print("{s}, a file: {any}, after a tap: {any}, can ask: {any}, later: {any}\n", .{ way.name, is_file, has_tapped, can_ask, answers_later });
        const app = try open();
        defer app.close();
        app.shows_taps = true;
        app.host.setTime(0);
        app.answers = &.{answer};
        app.answers_later = answers_later;
        app.meanwhile = if (has_tapped) Server.think else Server.thinkWhileTheUserTaps;
        if (can_ask) app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
        if (has_tapped) app.pressAnyKey();
        way.does(app);
        // Below a push or a sheet, the page stays, so it does not ask.
        const has_asked = app.question > 0;
        if (has_asked) {
            app.host.advanceClock(10_000);
            app.answerQuestion(true);
        }
        if (answers_later) try std.testing.expectEqual(.sent, try app.answerNow());
        const counts = switch (way.begun_by) {
            .user => true,
            .script => has_tapped,
            // What the client begins has a tap only if the user has just tapped on the page. A file does not need one.
            .client => is_file or (has_tapped and !has_asked),
        };
        const what = if (is_file) "> file " else "> open https://bank.example/ in the browser";
        const line = std.mem.indexOf(u8, app.log.items, what) orelse return error.NothingHasCome;
        const rest = app.log.items[line..];
        try std.testing.expectEqual(!counts, std.mem.endsWith(u8, rest[0..std.mem.indexOfScalar(u8, rest, '\n').?], ", without a tap"));
        try std.testing.expectEqual(null, app.host.tabs.getPtr(app.tab_id).?.navigation);
    };
}

test "the tap also counts if a form is sent again" {
    const again = struct {
        fn reload(app: *TestApp) void {
            app.runOnWindow(.@"location.reload", &.{});
        }
        fn back(app: *TestApp) void {
            app.runOnWindow(.@"history.back", &.{});
        }
    };
    for ([_]*const fn (*TestApp) void{ again.reload, again.back }) |does| {
        const app = try open();
        defer app.close();
        app.shows_taps = true;
        app.host.setTime(0);
        app.press("send");
        if (does == again.back) {
            app.go("/next");
            app.host.notifyMemoryPressure(2);
        }
        app.host.advanceClock(10_000);
        app.pressAnyKey();
        does(app);
        app.host.advanceClock(10_000);
        app.log.clearRetainingCapacity();
        app.answers = &.{.{ .status = 303, .location = "https://bank.example/" }};
        app.answerQuestion(true);
        try std.testing.expect(std.mem.indexOf(u8, app.log.items, "> open https://bank.example/ in the browser\n") != null);
    }
}

test "Retry counts like a tap for another website, but only if the user has pressed it" {
    const another_website = types.RouteResponse{ .status = 302, .location = "https://bank.example/" };
    for (ways) |way| for ([_]bool{ true, false }) |is_from_user| {
        errdefer std.debug.print("{s}, by the user: {any}\n", .{ way.name, is_from_user });
        const app = try open();
        defer app.close();
        app.shows_taps = true;
        app.host.setTime(0);
        app.answers = &.{ .{ .status = 500 }, another_website };
        way.does(app);
        app.host.advanceClock(6_000);
        app.log.clearRetainingCapacity();
        app.host.retry(app.tab_id, is_from_user);
        const is_post = std.mem.startsWith(u8, way.asks, "POST");
        // The engine asks before it sends a form again, and never does that without the user.
        if (is_post and is_from_user) app.answerQuestion(true);
        const opens = "> open https://bank.example/ in the browser";
        const comes = if (is_post and !is_from_user) "" else if (is_from_user) opens ++ "\n" else opens ++ ", without a tap\n";
        const line = std.mem.indexOf(u8, app.log.items, opens) orelse app.log.items.len;
        try std.testing.expectStringStartsWith(app.log.items[line..], comes);
        try std.testing.expectEqual(comes.len == 0, line == app.log.items.len);
    };

    // A form whose files could not be read. A script has used up the tap that has sent it.
    const app = try open();
    defer app.close();
    app.shows_taps = true;
    app.hear("photos", "change", "{\"files\": [{\"id\": \"a\", \"name\": \"a.txt\", \"type\": \"text/plain\", \"size\": 3}]}");
    app.press("send photos");
    openWindow(app);
    try app.answerCall(.{ .@"error" = .{ .name = "NotFoundError", .message = "" } });
    app.host.retry(app.tab_id, true);
    app.answers = &.{another_website};
    try app.answerCall(.{ .bytes = "abc" });
    try std.testing.expect(std.mem.indexOf(u8, app.log.items, "> open https://bank.example/ in the browser\n") != null);
}

test "a page still loads or has come, whatever happens at the same time" {
    // Each message fits to the one before, also if several threads begin and stop at once.
    const Client = struct {
        is_loading: bool = false,
        mistakes: usize = 0,
        pages: usize = 0,

        fn onMessage(ctx: ?*anyopaque, kind: mock_host.EventKind, _: TabID, payload: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (kind) {
                .navigation_started => {
                    if (self.is_loading) self.mistakes += 1;
                    self.is_loading = true;
                },
                .navigation_aborted => {
                    if (!self.is_loading) self.mistakes += 1;
                    self.is_loading = false;
                },
                .navigation => if (payload[8] == 0) {
                    var dec = @import("wire.zig").Decoder.init(payload);
                    var event = dec.readNavigationEvent(std.heap.page_allocator) catch unreachable;
                    defer event.deinit(std.heap.page_allocator);
                    // A page that the engine has kept is there at once.
                    if (event.is_restored == self.is_loading) self.mistakes += 1;
                    self.is_loading = false;
                    self.pages += 1;
                },
                else => {},
            }
        }
    };
    const host = try MockHost.create(std.testing.allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    for ([_][]const u8{ "/a", "/b", "/c" }) |path| try host.registerRoute(path, "<Text/>", false);
    const tab_id = try host.createTab("/a", null);
    var client = Client{};
    try host.setDelegate(.{ .zig = .{ .func = Client.onMessage, .ctx = &client } });
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, seed| thread.* = try std.Thread.spawn(.{}, struct {
        fn run(shared: *MockHost, tab: TabID, number: usize) void {
            var generator = std.Random.DefaultPrng.init(number);
            const random = generator.random();
            for (0..200) |_| switch (random.uintLessThan(u8, 6)) {
                0 => shared.navigate(tab, "/b", .none),
                1 => shared.navigate(tab, "/c", .push),
                2 => shared.goHistory(tab, -1),
                3 => shared.goHistory(tab, 1),
                4 => shared.reload(tab),
                else => shared.stop(tab),
            };
        }
    }.run, .{ host, tab_id, seed });
    for (threads) |thread| thread.join();
    try std.testing.expectEqual(0, client.mistakes);
    try std.testing.expect(!client.is_loading and client.pages > 0);
    try std.testing.expectEqual(null, host.tabs.getPtr(tab_id).?.navigation);
}

test "loading and stopping survives running out of memory" {
    const Steps = struct {
        fn load(host: *MockHost, tab_id: TabID) void {
            host.registerRoute("/next", "<Text/>", false) catch return;
            host.navigate(tab_id, "/next", .none);
            host.navigate(tab_id, "/next?a", .push);
        }
        fn goOn(host: *MockHost, tab_id: TabID) void {
            host.reload(tab_id);
            host.goHistory(tab_id, -1);
            host.navigate(tab_id, "/missing", .none);
            host.stop(tab_id);
        }
    };
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{}, Steps.load);
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{Steps.load}, Steps.goOn);
}
