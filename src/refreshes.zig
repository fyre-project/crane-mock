//! How long a page needs after the user has pulled a view down: `event.waitUntil(promise)` of `refresh` (VML 6.2). The web has this method
//! in service workers only, and the rules are the same (https://w3c.github.io/ServiceWorker/#extendableevent-interface).
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const NodeID = types.NodeID;

/// The page still hears this event, or one of its promises runs. After that, a script cannot call `waitUntil` any more.
const Refresh = struct {
    node_id: NodeID,
    has_waited: bool = false,
    /// The numbers of the promises that still run
    promises: std.ArrayList(u64) = .empty,
};

/// Those of one page
pub const Refreshes = struct {
    list: std.ArrayList(Refresh) = .empty,
    /// The number of the last promise
    last_promise: u64 = 0,

    pub fn deinit(self: *Refreshes, allocator: Allocator) void {
        self.clear(allocator);
        self.list.deinit(allocator);
        self.* = .{};
    }

    pub fn clear(self: *Refreshes, allocator: Allocator) void {
        for (self.list.items) |*one| one.promises.deinit(allocator);
        self.list.clearRetainingCapacity();
    }

    /// The page is about to hear `refresh` from this element.
    pub fn begin(self: *Refreshes, allocator: Allocator, node_id: NodeID) Allocator.Error!void {
        try self.list.append(allocator, .{ .node_id = node_id });
    }

    /// A script calls `waitUntil` of the last `refresh` of this element. Returns the number of the promise, or null if the event is over.
    pub fn wait(self: *Refreshes, allocator: Allocator, node_id: NodeID) Allocator.Error!?u64 {
        var i = self.list.items.len;
        while (i > 0) {
            i -= 1;
            const one = &self.list.items[i];
            if (one.node_id != node_id) continue;
            try one.promises.append(allocator, self.last_promise + 1);
            one.has_waited = true;
            self.last_promise += 1;
            return self.last_promise;
        }
        return null;
    }

    /// This promise has ended, whether it has worked or not.
    pub fn end(self: *Refreshes, promise: u64) void {
        for (self.list.items) |*one| if (std.mem.indexOfScalar(u64, one.promises.items, promise)) |i| {
            _ = one.promises.orderedRemove(i);
        };
    }

    /// Takes the next one that is over. No script may be busy now.
    pub fn takeNext(self: *Refreshes, allocator: Allocator) ?Refresh {
        return for (self.list.items, 0..) |*one, i| {
            if (one.promises.items.len > 0) continue;
            one.promises.deinit(allocator);
            break self.list.orderedRemove(i);
        } else null;
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

const mock_host = @import("mock_host.zig");
const page_scripts = @import("page_scripts.zig");
const TestApp = @import("test_app.zig").TestApp;

const lists = "<VStack><List id=\"mails\"/><List id=\"news\"/><Button id=\"button\"/></VStack>";
const done = "> mails is refreshed\n";
const nobody_waits = "> mails is refreshed, and no script has waited\n";

/// `script` runs when the page hears the first `refresh`.
fn open(script: *const fn (*TestApp) void) !*TestApp {
    const app = try TestApp.open(lists);
    app.page = lists;
    app.shows_changes = true;
    app.on, app.then = .{ "refresh", script };
    return app;
}

fn wait(app: *TestApp) void {
    app.run("mails", .@"event.waitUntil");
}

/// The promises have the numbers 1, 2, 3 and so on.
fn settle(app: *TestApp, promise: []const u8) void {
    app.runOnWindow(.@"promise.settled", &.{promise});
}

fn change(app: *TestApp) void {
    app.setAttribute("button", "label", "Loading") catch {};
}

fn expectOver(app: *TestApp, name: []const u8) !void {
    try app.expectRun("InvalidStateError", name, .@"event.waitUntil", &.{});
}

test "the client hears when the last promise of a refresh has ended" {
    const app = try open(wait);
    defer app.close();
    app.pull("mails");
    change(app);
    try app.expectLog("> button changes\n");
    settle(app, "1");
    try app.expectLog(done);
    // Each promise only ends once.
    settle(app, "1");
    try app.expectLog("");
}

test "without waitUntil, the client hears at once that no script waits" {
    const app = try open(change);
    defer app.close();
    app.pull("mails");
    try app.expectLog("> button changes\n" ++ nobody_waits);
    // The element can be gone.
    app.send(.{ .custom_event = .{ .node_id = 4711, .name = "refresh", .detail_json = null, .is_from_user = true } });
    try app.expectLog("> nobody is refreshed, and no script has waited\n");
}

test "a script can call waitUntil again as long as one of the promises runs" {
    const Scripts = struct {
        fn waitTwice(app: *TestApp) void {
            for (0..2) |_| wait(app);
        }
    };
    const app = try open(Scripts.waitTwice);
    defer app.close();
    try expectOver(app, "mails");
    app.pull("mails");
    settle(app, "1");
    wait(app);
    settle(app, "2");
    try app.expectLog("");
    try expectOver(app, "news");
    settle(app, "3");
    try app.expectLog(done);
    try expectOver(app, "mails");
    app.pull("mails");
    try app.expectLog(nobody_waits);
    try expectOver(app, "mails");
}

test "what a script does after its last promise comes first" {
    const Scripts = struct {
        fn waitForNothing(app: *TestApp) void {
            wait(app);
            settle(app, "1");
            change(app);
        }
        fn end(app: *TestApp) void {
            settle(app, "2");
            // Nobody has heard of the end yet, so the script can still wait for something else.
            wait(app);
            settle(app, "3");
            change(app);
        }
    };
    const app = try open(Scripts.waitForNothing);
    defer app.close();
    app.pull("mails");
    try app.expectLog("> button changes\n" ++ done);
    app.on, app.then = .{ "refresh", wait };
    app.pull("mails");
    app.on, app.then = .{ "click", Scripts.end };
    app.press("button");
    try app.expectLog("> button changes\n" ++ done);
}

test "a script can still call waitUntil after the answer to a dialog" {
    const Scripts = struct {
        fn ask(app: *TestApp) void {
            app.openDialog(1);
            app.after_answer = wait;
        }
    };
    const app = try open(Scripts.ask);
    defer app.close();
    app.pull("mails");
    try app.expectLog("> question confirm from https://app.example\n");
    app.answerQuestion(true);
    try app.expectLog("");
    settle(app, "1");
    try app.expectLog(done);
}

test "each refresh has its own promises" {
    const app = try open(wait);
    defer app.close();
    app.pull("mails");
    app.pull("news");
    try app.expectLog("> news is refreshed, and no script has waited\n");
    // The client sends a second one before the first one is over. A test can only call `waitUntil` of the last one.
    app.on, app.then = .{ "refresh", wait };
    app.pull("mails");
    settle(app, "2");
    try app.expectLog(done);
    settle(app, "1");
    try app.expectLog(done);
}

test "nobody waits any more when the page or the tab goes" {
    const Scripts = struct {
        fn goOn(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"/next"});
        }
        fn removeAndWait(app: *TestApp) void {
            const id = app.find("mails").id;
            app.change(&.{.{ .remove_node = id }}) catch {};
            var answer = page_scripts.run(app.host, app.tab_id, id, .@"event.waitUntil", &.{}) catch return;
            answer.deinit(app.host.allocator);
        }
    };
    const next = "GET https://app.example/next \n> page https://app.example/next\n";
    const app = try open(wait);
    defer app.close();
    app.pull("mails");
    app.go("/next");
    try app.expectLog(next ++ done);
    // The user comes back to the same page.
    app.host.goHistory(app.tab_id, -1);
    settle(app, "1");
    try app.expectLog("> page https://app.example/\n");
    try expectOver(app, "mails");
    // A script opens the next page.
    app.on, app.then = .{ "refresh", Scripts.goOn };
    app.pull("mails");
    try app.expectLog(next ++ nobody_waits);
    // Only the element goes. The promise still runs.
    app.on, app.then = .{ "refresh", Scripts.removeAndWait };
    app.pull("mails");
    try app.expectLog("");
    settle(app, "1");
    try app.expectLog(done);

    app.go("/");
    app.log.clearRetainingCapacity();
    app.on, app.then = .{ "refresh", wait };
    app.pull("mails");
    app.host.closeTab(app.tab_id, false);
    settle(app, "1");
    try app.expectLog("> the tab is gone\n");
}

test "a refresh survives running out of memory" {
    const Steps = struct {
        fn listOf(host: *mock_host.MockHost, tab_id: types.TabID) NodeID {
            const tree = &host.tabs.getPtr(tab_id).?.page.tree;
            return tree.nodes.getPtr(tree.root_id.?).?.child_ids.items[0];
        }
        fn call(host: *mock_host.MockHost, tab_id: types.TabID, node_id: NodeID, name: page_scripts.Name, arguments: []const []const u8) void {
            var answer = page_scripts.run(host, tab_id, node_id, name, arguments) catch return;
            answer.deinit(host.allocator);
        }
        fn hear(ctx: ?*anyopaque, tab_id: types.TabID, _: []const u8) bool {
            const host: *mock_host.MockHost = @ptrCast(@alignCast(ctx.?));
            for (0..2) |_| call(host, tab_id, listOf(host, tab_id), .@"event.waitUntil", &.{});
            return false;
        }
        fn load(host: *mock_host.MockHost, tab_id: types.TabID) void {
            _ = host.loadVML(tab_id, "https://app.example/", "<VStack><List/></VStack>", false) catch return;
            host.setEventHook(.{ .zig = .{ .func = hear, .ctx = host } }) catch return;
        }
        fn pull(host: *mock_host.MockHost, tab_id: types.TabID) void {
            const event = types.InputEvent{ .custom_event = .{ .node_id = listOf(host, tab_id), .name = "refresh", .detail_json = null } };
            for (0..2) |_| host.dispatchInput(tab_id, &event, null);
            for ([_][]const u8{ "1", "2" }) |promise| call(host, tab_id, 0, .@"promise.settled", &.{promise});
            _ = host.loadVML(tab_id, "https://app.example/next", "<VStack><List/></VStack>", false) catch return;
        }
    };
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{Steps.load}, Steps.pull);
}
