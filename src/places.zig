//! A place on a page, such as the one that `#prices` at the end of an address names (HTML, 7.4.6.4).
const std = @import("std");
const Allocator = std.mem.Allocator;
const forms = @import("forms.zig");
const mock_host = @import("mock_host.zig");
const types = @import("types.zig");

pub const Place = union(enum) {
    nowhere,
    top,
    element: struct {
        id: types.NodeID,
        takes_focus: bool,
    },
};

/// Looks for the element with this ID, first as it stands in the address, then with its letters decoded. Without one, an empty
/// fragment and `top` name the top of the page. `fragment` is null if the address has none.
pub fn find(page: *const forms.Page, fragment: ?[]const u8) Allocator.Error!Place {
    const name = fragment orelse return .nowhere;
    if (name.len == 0) return .top;
    if (try page.firstWithID(name)) |node| return placeOf(page, node);
    const bytes = std.Uri.percentDecodeInPlace(try page.arena.dupe(u8, name));
    const decoded = try std.fmt.allocPrint(page.arena, "{f}", .{std.unicode.fmtUtf8(bytes)});
    if (try page.firstWithID(decoded)) |node| return placeOf(page, node);
    return if (std.ascii.eqlIgnoreCase(decoded, "top")) .top else .nowhere;
}

fn placeOf(page: *const forms.Page, node: *const mock_host.MutableNode) Allocator.Error!Place {
    return .{ .element = .{ .id = node.id, .takes_focus = try page.takesFocus(node) } };
}

// ============================================================================
// Unit Tests
// ============================================================================

const TestApp = @import("test_app.zig").TestApp;

/// A page whose client reports where its scroll view is, so that it also writes down the commands that it gets.
fn openArticle(page: []const u8) !*TestApp {
    const app = try TestApp.open(page);
    errdefer app.close();
    app.page = page;
    app.shows_history = true;
    app.is_page_listening = true;
    try app.scroll("page", 0, null);
    app.log.clearRetainingCapacity();
    return app;
}

const article = "<ScrollView id=\"page\"><TextField id=\"search\"/><Text id=\"prices\"/><TextField id=\"email\"/><TextField id=\"off\" disabled=\"\"/>" ++
    "<WebForm id=\"order\"><Button id=\"buy\" type=\"submit\"/></WebForm></ScrollView>";

fn focusOf(app: *TestApp) []const u8 {
    for ([_][]const u8{ "search", "prices", "email", "off", "order", "buy" }) |name| {
        if (app.find(name).interaction_states & types.InteractionStates.focus != 0) return name;
    }
    return "";
}

test "a fragment names an element as it stands there, or decoded, or the top of the page" {
    const page = "<ScrollView id=\"page\"><Text id=\"prices\"/><Text id=\"caf\u{e9} one\"/><Text id=\"a%20b\"/><Text id=\"a b\"/><Text id=\"100%\"/>" ++
        "<Text id=\"\u{fffd}\"/><Text id=\"twice\"/><VStack id=\"twice\"/><Text id=\"\"/>{s}</ScrollView>";
    inline for (.{ "", "<Text id=\"top\"/>" }) |last| {
        const app = try openArticle(std.fmt.comptimePrint(page, .{last}));
        defer app.close();
        const top = if (last.len > 0) "> scroll to top\n> focus top\n" else "> scroll body to 0\n";
        for ([_]struct { []const u8, []const u8 }{
            .{ "#prices", "> scroll to prices\n> focus prices\n" },
            .{ "#Prices", "" },
            .{ "#nothing", "" },
            .{ "#", "> scroll body to 0\n" },
            .{ "#top", top },
            .{ "#TOP", "> scroll body to 0\n" },
            .{ "#%74op", top },
            .{ "#caf%C3%A9%20one", "> scroll to caf\u{e9} one\n> focus caf\u{e9} one\n" },
            .{ "#caf\u{e9} one", "> scroll to caf\u{e9} one\n> focus caf\u{e9} one\n" },
            .{ "#a%20b", "> scroll to a%20b\n> focus a%20b\n" },
            .{ "#100%", "> scroll to 100%\n> focus 100%\n" },
            .{ "#100%25", "> scroll to 100%\n> focus 100%\n" },
            .{ "#%FF", "> scroll to \u{fffd}\n> focus \u{fffd}\n" },
            .{ "#twice", "> scroll to twice\n> focus twice\n" },
        }) |case| {
            errdefer std.debug.print("{s}\n", .{case[0]});
            app.is_page_listening = false;
            app.host.navigate(app.tab_id, case[0], .none);
            const start = std.mem.indexOfScalar(u8, app.log.items, '\n').? + 1;
            try std.testing.expectEqualStrings(case[1], app.log.items[start..]);
            app.log.clearRetainingCapacity();
        }
        // The last case has two of them, and the first one counts.
        const tree = &app.host.tabs.getPtr(app.tab_id).?.page.tree;
        try std.testing.expectEqualStrings("Text", tree.nodes.get(tree.target_id.?).?.tag_name);
    }
}

test "a link to a place on the page scrolls there, and the scripts hear of it" {
    const app = try openArticle(article);
    defer app.close();
    const there = "popstate window\n> scroll to prices\n> focus prices\n";
    app.go("/#prices");
    try app.expectLog("> the same page is now https://app.example/#prices at 1 \n" ++ there ++ "hashchange window\n");
    // The same link again scrolls again, but nothing is new in the history.
    try app.scroll("page", 100, null);
    app.go("/#prices");
    try app.expectLog("> the same page is now https://app.example/#prices at 1 \n" ++ there);
    app.runOnWindow(.@"location.replace", &.{"#email"});
    try app.expectLog("> the same page is now https://app.example/#email at 1 \npopstate window\n> scroll to email\n> focus email\nhashchange window\n");
    // These two only change the address.
    for ([_]@import("page_scripts.zig").Name{ .@"history.pushState", .@"history.replaceState" }) |name| app.runOnWindow(name, &.{"#prices"});
    try app.expectLog("> the same page is now https://app.example/#prices at 2 \n> the same page is now https://app.example/#prices at 2 \n");
    // The way back leads to where the user was, and not to a place.
    try app.scroll("page", 700, null);
    app.host.goHistory(app.tab_id, -2);
    app.host.goHistory(app.tab_id, 2);
    try app.expectLog("> still the page https://app.example/ at 0 \npopstate window\n> scroll page to 0\nhashchange window\n" ++
        "> still the page https://app.example/#prices at 2 \npopstate window\n> scroll page to 700\nhashchange window\n");
}

test "only an element that can have the keyboard gets the focus, but the others lose it" {
    const app = try openArticle(article);
    defer app.close();
    for ([_]struct { []const u8, []const u8 }{
        .{ "#nothing", "search" }, .{ "#top", "search" }, .{ "#prices", "" }, .{ "#email", "email" }, .{ "#off", "" }, .{ "#buy", "buy" }, .{ "#order", "" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        if (case[1].len == 0) app.send(.{ .focus = app.find("search").id });
        if (std.mem.eql(u8, case[1], "search")) app.send(.{ .focus = app.find("search").id });
        app.host.navigate(app.tab_id, case[0], .none);
        try std.testing.expectEqualStrings(case[1], focusOf(app));
    }
}

test "a new page opens at the place in its address, unless the user comes back to it" {
    const app = try openArticle(article);
    defer app.close();
    app.go("/next#email");
    const opened = "GET https://app.example/next#email \n";
    try app.expectLog("beforeunload window\n" ++ opened ++ "> page https://app.example/next#email at 1 \n> scroll to email\n> focus email\n");
    try std.testing.expectEqualStrings("email", focusOf(app));

    // Now the user is elsewhere on the page.
    try app.scroll("page", 300, null);
    app.host.reload(app.tab_id);
    try app.expectLog("beforeunload window\n" ++ opened ++ "> scroll page to 300\n> page https://app.example/next#email at 1 \n");
    app.go("/done");
    app.host.notifyMemoryPressure(1);
    app.log.clearRetainingCapacity();
    app.host.goHistory(app.tab_id, -1);
    try app.expectLog("beforeunload window\n> scroll page to 300\n> page https://app.example/next#email at 1 \n");

    // A script wants to scroll by itself, but not on the next page.
    app.runOnWindow(.@"history.scrollRestoration", &.{"manual"});
    app.host.reload(app.tab_id);
    try app.expectLog("beforeunload window\n" ++ opened ++ "> page https://app.example/next#email at 1 \n");
    app.runOnWindow(.@"location.replace", &.{"/done#prices"});
    try app.expectLog("beforeunload window\nGET https://app.example/done#prices \n> page https://app.example/done#prices at 1 replace\n> scroll to prices\n> focus prices\n");
}

test "a new page is at its place when it hears load, and a script that moves on until then leaves nothing in the history" {
    const app = try openArticle(article);
    defer app.close();
    app.on = "load";
    app.then = struct {
        fn run(self: *TestApp) void {
            self.runOnWindow(.@"location.hash", &.{"prices"});
            self.is_page_listening = false;
        }
    }.run;
    app.go("/next#email");
    const there = "popstate window\n> scroll to prices\n> focus prices\nhashchange window\n";
    try app.expectLog("beforeunload window\nGET https://app.example/next#email \n> page https://app.example/next#email at 1 \n" ++
        "> scroll to email\n> focus email\n> the same page is now https://app.example/next#prices at 1 \n" ++ there);
    app.runOnWindow(.@"location.hash", &.{"email"});
    try app.expectLog("> the same page is now https://app.example/next#email at 2 \n> scroll to email\n> focus email\n");
}

test "a client that reports no positions gets to the place again after a reload" {
    const app = try TestApp.open(article);
    defer app.close();
    app.page = article;
    app.go("/next#email");
    app.send(.{ .focus = null });
    app.host.reload(app.tab_id);
    try std.testing.expectEqualStrings("email", focusOf(app));
}

test "a script can go on when it hears that the page is at another place" {
    const app = try openArticle(article);
    defer app.close();
    app.on = "popstate";
    app.then = struct {
        fn run(self: *TestApp) void {
            self.host.navigate(self.tab_id, "#email", .none);
        }
    }.run;
    app.go("/#prices");
    try app.expectLog("> the same page is now https://app.example/#prices at 1 \npopstate window\n" ++
        "> the same page is now https://app.example/#email at 2 \npopstate window\n> scroll to email\n> focus email\nhashchange window\n");
    // It can also take the target away. Then nothing scrolls, and the focus stays.
    app.on = "popstate";
    app.then = struct {
        fn run(self: *TestApp) void {
            self.change(&.{.{ .remove_node = self.find("prices").id }}) catch {};
        }
    }.run;
    app.go("/#prices");
    try app.expectLog("> the same page is now https://app.example/#prices at 3 \npopstate window\nhashchange window\n");
}

test "after a jump, no list goes back to a row that comes later" {
    const app = try openArticle("<VStack><ScrollView id=\"page\"><Text id=\"prices\"/></ScrollView><List id=\"list\"><HStack id=\"row 1\"/><HStack id=\"row 2\"/></List></VStack>");
    defer app.close();
    app.is_page_listening = false;
    try app.scroll("list", 900, "row 2");
    app.runOnWindow(.@"history.pushState", &.{"/send"});
    var attributes = [_]types.KeyValue{.{ .key = "id", .value = "row 2" }};
    const row = types.RenderOp{ .insert_subtree = .{
        .parent_id = app.find("list").id,
        .previous_sibling_id = app.find("row 1").id,
        .node = .{ .id = try app.host.allocateNodeIDs(app.tab_id, 1), .kind = .element, .tag_name = "HStack", .attributes = &attributes },
    } };
    try app.change(&.{.{ .remove_node = app.find("row 2").id }});
    app.host.goHistory(app.tab_id, -1);
    app.go("/#prices");
    app.log.clearRetainingCapacity();
    try app.change(&.{row});
    try app.expectLog("");
}

test "location.hash leads to a place, but not twice" {
    const app = try openArticle(article);
    defer app.close();
    app.is_page_listening = false;
    const Script = struct {
        fn expectHash(self: *TestApp, expected: []const u8) !void {
            var answer = try @import("page_scripts.zig").run(self.host, self.tab_id, 0, .@"location.hash", &.{});
            defer answer.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings(expected, answer.value);
        }
    };
    for ([_]struct { []const u8, []const u8, []const u8 }{
        // Here, all browsers do something else than the standard, which wants a new entry for the address with an empty fragment.
        .{ "", "", "\"\"" },
        .{ "prices", "> the same page is now https://app.example/#prices at 1 \n> scroll to prices\n> focus prices\n", "\"#prices\"" },
        .{ "#prices", "", "\"#prices\"" },
        .{ "caf\u{e9}", "> the same page is now https://app.example/#caf%C3%A9 at 2 \n", "\"#caf%C3%A9\"" },
        .{ "caf\u{e9}", "", "\"#caf%C3%A9\"" },
        .{ "", "> the same page is now https://app.example/# at 3 \n> scroll body to 0\n", "\"\"" },
        .{ "#", "", "\"\"" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        app.runOnWindow(.@"location.hash", &.{case[0]});
        try app.expectLog(case[1]);
        try Script.expectHash(app, case[2]);
    }
}

test ":target finds the element that the address names, until the user goes elsewhere" {
    const app = try openArticle("<vml><head><style>:target { target(); } VStack:has(:target) { around(); }</style></head><body><ScrollView id=\"page\">" ++
        "<Text id=\"prices\"/><VStack id=\"box\"><Text id=\"email\"/></VStack></ScrollView></body></vml>");
    defer app.close();
    const Styles = struct {
        fn expect(self: *TestApp, expected: []const u8) !void {
            var found: std.ArrayList(u8) = .empty;
            defer found.deinit(std.testing.allocator);
            for ([_][]const u8{ "prices", "box", "email" }) |name| for (self.find(name).resolved_style_statements orelse &.{}) |style| {
                try found.print(std.testing.allocator, "{s} {s} ", .{ name, style });
            };
            try std.testing.expectEqualStrings(expected, found.items);
        }
    };
    const inside = "box around() email target() ";
    try Styles.expect(app, "");
    app.go("/#prices");
    try Styles.expect(app, "prices target() ");
    app.go("/#email");
    try Styles.expect(app, inside);
    // A script that only changes the address moves nothing.
    app.runOnWindow(.@"history.pushState", &.{"#prices"});
    try Styles.expect(app, inside);
    app.host.goHistory(app.tab_id, -2);
    try Styles.expect(app, "prices target() ");
    app.go("/#nothing");
    try Styles.expect(app, "");
    app.go("/next#email");
    try Styles.expect(app, inside);
    try app.scroll("page", 300, null);
    app.host.reload(app.tab_id);
    try Styles.expect(app, inside);
}

/// The first ones cannot have the focus, or do not want it.
const fields = "<ScrollView id=\"page\"><TextField id=\"off\" autofocus=\"true\" disabled=\"true\"/>" ++
    "<VStack hidden=\"true\"><TextField id=\"hidden\" autofocus=\"true\"/></VStack><Text id=\"text\" autofocus=\"true\"/>" ++
    "<TextField id=\"no\" autofocus=\"false\"/><TextField id=\"email\" autofocus=\"true\"/><TextField id=\"name\" autofocus=\"\"/><Text id=\"prices\"/></ScrollView>";

fn expectFocus(app: *TestApp, name: []const u8) !void {
    const tree = &app.host.tabs.getPtr(app.tab_id).?.page.tree;
    try std.testing.expectEqual(@intFromBool(name.len > 0), tree.focused_node_ids.count());
    if (name.len > 0) try std.testing.expect(tree.focused_node_ids.contains(app.find(name).id));
}

test "the first element with autofocus that can have the focus gets it as soon as a page is there" {
    const app = try openArticle(fields);
    defer app.close();
    app.is_page_listening = false;
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "/next", "> show email\n> focus email\n", "email" },
        // A place in the address counts more, if it is there.
        .{ "/next?1#prices", "> scroll to prices\n> focus prices\n", "" },
        .{ "/next?2#name", "> scroll to name\n> focus name\n", "name" },
        .{ "/next?3#nothing", "> show email\n> focus email\n", "email" },
        .{ "/next?4#top", "> scroll body to 0\n> show email\n> focus email\n", "email" },
    }, 1..) |case, entry| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        app.go(case[0]);
        var buffer: [256]u8 = undefined;
        try app.expectLog(try std.fmt.bufPrint(&buffer, "GET https://app.example{0s} \n> page https://app.example{0s} at {1d} \n{2s}", .{ case[0], entry, case[1] }));
        try expectFocus(app, case[2]);
    }

    // A page that has waited is as the user has left it. One that is built again is a new one.
    app.send(.{ .focus = app.find("name").id });
    app.go("/done");
    app.log.clearRetainingCapacity();
    app.host.goHistory(app.tab_id, -1);
    try expectFocus(app, "name");
    try std.testing.expect(std.mem.indexOf(u8, app.log.items, "> focus") == null);
    app.host.reload(app.tab_id);
    try expectFocus(app, "email");
    app.send(.{ .focus = null });
    app.go("/done");
    app.host.notifyMemoryPressure(1);
    app.host.goHistory(app.tab_id, -1);
    try expectFocus(app, "email");
}

test "an element with autofocus gets nothing if something has the focus already, or has had it by autofocus" {
    const Script = struct {
        fn focusName(app: *TestApp) void {
            app.change(&.{.{ .set_focus = app.find("name").id }}) catch {};
        }
        fn addInFront(app: *TestApp) void {
            add(app, "in front") catch {};
        }
        /// As the first element of the page
        fn add(app: *TestApp, name: []const u8) !void {
            var attributes = [_]types.KeyValue{ .{ .key = "id", .value = name }, .{ .key = "autofocus", .value = "" } };
            const field = types.SubtreeNode{ .id = try app.host.allocateNodeIDs(app.tab_id, 1), .kind = .element, .tag_name = "TextField", .attributes = &attributes };
            try app.change(&.{.{ .insert_subtree = .{ .parent_id = app.find("page").id, .previous_sibling_id = null, .node = field } }});
        }
    };
    const app = try openArticle(fields);
    defer app.close();
    // A script is first.
    app.on, app.then = .{ "load", Script.focusName };
    app.go("/next");
    try expectFocus(app, "name");
    app.send(.{ .focus = null });
    try Script.add(app, "later");
    try expectFocus(app, "");

    // On this page, the first one comes later.
    app.page = "<ScrollView id=\"page\"><TextField id=\"name\"/></ScrollView>";
    app.go("/done");
    try expectFocus(app, "");
    app.log.clearRetainingCapacity();
    try Script.add(app, "first");
    try app.expectLog("> show first\n> focus first\n");
    try expectFocus(app, "first");
    app.send(.{ .focus = null });
    try Script.add(app, "second");
    try app.expectLog("");
    try expectFocus(app, "");
    // The user is already in a field.
    app.go("/done?2");
    app.send(.{ .focus = app.find("name").id });
    try Script.add(app, "too late");
    try expectFocus(app, "name");

    // What a script adds while the page loads only counts after the elements of the page itself.
    for ([_]struct { []const u8, []const u8 }{ .{ "<TextField id=\"own\" autofocus=\"true\"/>", "own" }, .{ "", "in front" } }, 3..) |case, number| {
        var page: [128]u8 = undefined;
        app.page = try std.fmt.bufPrint(&page, "<ScrollView id=\"page\">{s}</ScrollView>", .{case[0]});
        app.on, app.then = .{ "load", Script.addInFront };
        var path: [16]u8 = undefined;
        app.go(try std.fmt.bufPrint(&path, "/done?{d}", .{number}));
        try expectFocus(app, case[1]);
    }
}

test "the scroll views around an element with autofocus do not go back to where they were, but the others do" {
    const app = try openArticle("<VStack><ScrollView id=\"page\"><TextField id=\"email\" autofocus=\"true\"/></ScrollView><ScrollView id=\"prices\"/></VStack>");
    defer app.close();
    app.is_page_listening = false;
    for ([_][]const u8{ "page", "prices" }) |name| try app.scroll(name, 900, null);
    app.host.reload(app.tab_id);
    try app.expectLog("GET https://app.example/ \n> scroll prices to 900\n> scroll page to 900\n> page https://app.example/ at 0 \n> show email\n> focus email\n");
    // Most of their content comes later.
    for ([_]f64{ 500, 5400 }) |height| {
        for ([_][]const u8{ "page", "prices" }) |name| {
            try app.geometry.?.updateScroll(app.find(name).id, .{ .content_height = height, .viewport_height = 400 }, false);
        }
        app.host.notifyLayoutUpdated(app.tab_id);
    }
    try app.expectLog("> scroll prices to 900\n");
}

test "a jump and autofocus survive running out of memory" {
    const Steps = struct {
        fn load(host: *mock_host.MockHost, tab_id: types.TabID) void {
            const page = "<vml><head><style>:target { target(); }</style></head><body><Text id=\"prices\"/><TextField id=\"email\"/></body></vml>";
            _ = host.loadVML(tab_id, "https://app.example/#prices", page, false) catch return;
        }
        fn describeField(host: *mock_host.MockHost, _: types.TabID) void {
            var elements = [_]types.ElementDefinitionSpec{.{ .tag_name = "TextField", .form_role = .control, .control_state_schema = .text }};
            host.registerDialectManifest(&.{ .dialect = "swiftui", .elements = &elements }) catch {};
        }
        fn openField(host: *mock_host.MockHost, tab_id: types.TabID) void {
            _ = host.loadVML(tab_id, "https://app.example/", "<TextField autofocus=\"true\"/>", false) catch return;
        }
        fn jump(host: *mock_host.MockHost, tab_id: types.TabID) void {
            host.navigate(tab_id, "#%65mail", .none);
            host.goHistory(tab_id, -1);
        }
    };
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{}, Steps.load);
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{Steps.load}, Steps.jump);
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{Steps.describeField}, Steps.openField);
}
