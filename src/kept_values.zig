//! What the user has changed in the controls of a page. The history keeps it when the engine lets go of the page. If the page is built
//! again after "back", it is there again, as in browsers (client-spec 9.1; HTML, "restore persisted state"). Passwords, open sections and
//! everything with `autocomplete="off"` start anew.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const wire = @import("wire.zig");
const forms = @import("forms.zig");
const mock_host = @import("mock_host.zig");
const ElementRegistry = @import("vml_custom_elements.zig").DialectCustomElementRegistry;
const Tree = mock_host.MutableTree;
const Node = mock_host.MutableNode;

/// How much of a page is kept at most. Pages come from strangers, and the history has many entries.
const MAX_BYTES: usize = 256 * 1024;

/// All entries of a page share it, and it never changes.
pub const KeptValues = struct {
    refcount: std.atomic.Value(usize) = .init(1),
    /// The values belong to it.
    arena: std.heap.ArenaAllocator,
    values: std.AutoArrayHashMapUnmanaged(Key, Value) = .empty,

    const Value = struct {
        state: types.ControlState,
        is_from_script: bool,
        /// It never gets into the bytes of a saved tab.
        is_private: bool = false,
    };

    /// Null if there is nothing to keep
    pub fn of(allocator: Allocator, tree: *const Tree, elements: ?*const ElementRegistry) Allocator.Error!?*KeptValues {
        const self = try allocator.create(KeptValues);
        self.* = .{ .arena = .init(allocator) };
        errdefer self.release();
        const own = self.arena.allocator();
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();

        var left: usize = MAX_BYTES;
        for (try controlsOf(&.{ .arena = scratch.allocator(), .tree = tree, .elements = elements })) |control| {
            const node = control.node;
            const is_from_script = node.changed_by == .script;
            // A live page often repeats what the user has typed. Then it still counts as typed.
            if (!node.is_typed and !is_from_script) continue;
            // Files do not come back with a page.
            if (node.control_state == .files) continue;
            const size = @sizeOf(Key) + @sizeOf(Value) + sizeOf(node.control_state);
            if (size > left) continue;
            left -= size;
            const state = try node.control_state.clone(own);
            try self.values.put(own, control.key, .{ .state = state, .is_from_script = is_from_script, .is_private = isPrivate(node) });
        }
        if (self.values.count() > 0) return self;
        self.release();
        return null;
    }

    pub fn retain(self: *KeptValues) *KeptValues {
        _ = self.refcount.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *KeptValues) void {
        if (self.refcount.fetchSub(1, .acq_rel) != 1) return;
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }

    /// Puts them into a page that has just been built. Returns whether anything is different now.
    pub fn putInto(self: *const KeptValues, allocator: Allocator, tree: *Tree, elements: ?*const ElementRegistry) Allocator.Error!bool {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        var has_changed = false;
        for (try controlsOf(&.{ .arena = scratch.allocator(), .tree = tree, .elements = elements })) |control| {
            const value = self.values.get(control.key) orelse continue;
            // After a restart, it can be anything.
            if (std.meta.activeTag(value.state) != std.meta.activeTag(control.node.control_state)) continue;
            const node = tree.nodes.getPtr(control.node.id).?;
            try node.setControlState(allocator, control.spec, tree.clock.zone, value.state, if (value.is_from_script) .script else .user);
            has_changed = true;
        }
        return has_changed;
    }

    /// Writes them for `saved_tabs`. Returns false if there is nothing to write.
    pub fn write(self: *const KeptValues, enc: *wire.Encoder) Allocator.Error!bool {
        var count: u32 = 0;
        for (self.values.values()) |value| count += @intFromBool(!value.is_private);
        try enc.writeU32(count);
        for (self.values.keys(), self.values.values()) |key, value| {
            if (value.is_private) continue;
            try enc.writeU64(key.hash);
            try enc.writeU32(key.number);
            try enc.writeBool(value.is_from_script);
            try enc.writeControlState(value.state);
        }
        return count > 0;
    }

    pub fn read(allocator: Allocator, dec: *wire.Decoder) wire.WireError!*KeptValues {
        const self = try allocator.create(KeptValues);
        self.* = .{ .arena = .init(allocator) };
        errdefer self.release();
        const own = self.arena.allocator();
        for (0..try dec.readU32()) |_| {
            const key = Key{ .hash = try dec.readU64(), .number = try dec.readU32() };
            const is_from_script = try dec.readBool();
            try self.values.put(own, key, .{ .state = try dec.readControlState(own), .is_from_script = is_from_script });
        }
        return self;
    }
};

/// Two controls of two versions of a page are the same if they have the same element, `type` and name, are in a form with the same
/// `action`, and have as many of these before them. As in browsers, their place on the page does not count.
const Key = struct { hash: u64, number: u32 };

const Control = struct { key: Key, node: *const Node, spec: *const types.ElementDefinitionSpec };

/// Everything on a page whose value can come back, also a list of tabs, which no form sends
fn controlsOf(page: *const forms.Page) Allocator.Error![]const Control {
    var form_of: std.AutoHashMapUnmanaged(types.NodeID, *const Node) = .empty;
    for (try page.all()) |item| if (item.form_id) |id| try form_of.put(page.arena, item.member.node.id, page.tree.nodes.getPtr(id).?);

    var counts: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    var found: std.ArrayList(Control) = .empty;
    var walk = try forms.Walk.start(page);
    while (try walk.next()) |place| {
        const node = place.node;
        const spec = place.spec orelse continue;
        if (node.control_state == .none or spec.value_is_secret or forms.isHidden(node)) continue;
        // A section is open or closed as the page says, like `<details>`.
        if (spec.control_state_schema == .checked and spec.form_role == .none) continue;
        const form = form_of.get(node.id);
        if (isQuiet(node) or (form != null and isQuiet(form.?))) continue;

        const action = if (form) |known| known.getAttribute("action") orelse "" else "";
        var hash = std.hash.Wyhash.init(0);
        for ([_][]const u8{ action, node.tag_name, node.getAttribute("type") orelse "", nameOf(node) }) |text| {
            // A page can have a very long address and very many controls.
            hash.update(text[0..@min(text.len, 1000)]);
            hash.update(&.{0});
        }
        const count = try counts.getOrPutValue(page.arena, hash.final(), 0);
        try found.append(page.arena, .{ .key = .{ .hash = count.key_ptr.*, .number = count.value_ptr.* }, .node = node, .spec = spec });
        count.value_ptr.* += 1;
    }
    return found.items;
}

/// `autocomplete="off"` on a form counts for all its controls, whatever they say themselves.
fn isQuiet(node: *const Node) bool {
    return std.ascii.eqlIgnoreCase(node.getAttribute("autocomplete") orelse "", "off");
}

/// What nobody should find on the device, whatever a page does with it: a code, the number of a card, or a password that the user can see.
fn isPrivate(node: *const Node) bool {
    var words = std.mem.tokenizeAny(u8, node.getAttribute("autocomplete") orelse "", " \t\r\n\x0c");
    while (words.next()) |word| {
        if (std.ascii.startsWithIgnoreCase(word, "cc-")) return true;
        for ([_][]const u8{ "current-password", "new-password", "one-time-code" }) |name| if (std.ascii.eqlIgnoreCase(word, name)) return true;
    }
    return false;
}

fn nameOf(node: *const Node) []const u8 {
    const name = node.getAttribute("name") orelse "";
    return if (name.len > 0) name else node.getAttribute("id") orelse "";
}

fn sizeOf(state: types.ControlState) usize {
    return switch (state) {
        .none, .checked, .numeric => 0,
        .text => |text| text.value.len,
        .date, .color, .json => |text| text.len,
        .selection, .multi_date, .files => |texts| blk: {
            var sum: usize = 0;
            for (texts) |text| sum += text.len + @sizeOf([]const u8);
            break :blk sum;
        },
    };
}

// ============================================================================
// Tests
// ============================================================================

const TestApp = @import("test_app.zig").TestApp;

const long_form = "<VStack><WebForm action=\"/send\"><TextField id=\"name\" name=\"name\" value=\"\"/><TextField name=\"untouched\" value=\"old\"/>" ++
    "<SecureField id=\"pin\" value=\"\"/><TextField id=\"card\" autocomplete=\"OFF\"/><TextField id=\"token\" hidden=\"true\" value=\"old\"/>" ++
    "<Toggle id=\"news\" name=\"news\"/><Slider id=\"volume\" min=\"0\" max=\"10\" value=\"1\"/><Table id=\"rows\" selection=\"\"/></WebForm>" ++
    "<WebForm autocomplete=\"off\"><TextField id=\"quiet\"/><TextField id=\"loud\" autocomplete=\"name\"/></WebForm>" ++
    "<DisclosureGroup id=\"more\"/><TabView id=\"tabs\" selection=\"home\"/>" ++
    "<TextField id=\"by script\" value=\"old\"/><TextField id=\"by page\" value=\"old\"/><TextField id=\"by both\" value=\"old\"/></VStack>";

fn edit(app: *TestApp, control: *const Node, state: types.ControlState) void {
    app.send(.{ .edit_control = .{ .node_id = control.id, .state = state, .edit_revision = 1, .is_final = true } });
}

/// The user has filled in a long form and is on the next page. The engine does not have the first one any more.
fn openFormAndLeave() !*TestApp {
    const app = try TestApp.open(long_form);
    errdefer app.close();
    for ([_][]const u8{ "name", "pin", "card", "token", "quiet", "loud", "by page", "by both" }) |field| app.typeInto(field, "Ada", true);
    for ([_][]const u8{ "news", "more" }) |name| edit(app, app.find(name), .{ .checked = true });
    for ([_][]const u8{ "rows", "tabs" }) |name| edit(app, app.find(name), .{ .selection = &.{"b"} });
    edit(app, app.find("volume"), .{ .numeric = .{ .value = 7 } });
    try app.expectRun("null", "by script", .value, &.{"Ada"});
    // A live page often repeats what the user has typed.
    for ([_][]const u8{ "by page", "by both" }, [_][]const u8{ "page", "Ada" }) |field, value| try app.setAttribute(field, "value", value);
    app.go("/next");
    app.host.advanceClock(11 * std.time.ms_per_min);
    app.log.clearRetainingCapacity();
    return app;
}

test "what the user has typed is still there if the page has to be built again" {
    const app = try openFormAndLeave();
    defer app.close();
    // Twice, because the second time, the engine has built the page itself.
    for (0..2) |_| {
        app.host.goHistory(app.tab_id, -1);
        try app.expectLog("> page https://app.example/\n");
        for ([_]struct { []const u8, []const u8 }{
            .{ "name", "Ada" },
            .{ "pin", "" },
            .{ "card", "" },
            .{ "token", "old" },
            .{ "quiet", "" },
            .{ "loud", "" },
            .{ "by script", "Ada" },
            .{ "by page", "old" },
            .{ "by both", "Ada" },
        }) |field| {
            errdefer std.debug.print("in {s}\n", .{field[0]});
            try app.expectText(field[0], field[1]);
        }
        for ([_][]const u8{ "news", "more" }, [_]bool{ true, false }) |name, expected| try std.testing.expectEqual(expected, app.find(name).control_state.checked);
        for ([_][]const u8{ "rows", "tabs" }) |name| try std.testing.expectEqualStrings("b", app.find(name).control_state.selection[0]);
        try std.testing.expectEqual(7, app.find("volume").control_state.numeric.value);
        try std.testing.expectEqual(10, app.find("volume").control_state.numeric.max);
        app.go("/next");
        app.host.advanceClock(11 * std.time.ms_per_min);
        app.log.clearRetainingCapacity();
    }

    // It is not for a new page with the same address.
    app.answers = &.{.{ .body = long_form }};
    app.go("/");
    try app.expectText("name", "");
    // And after a reload, the page starts anew.
    app.host.goHistory(app.tab_id, -2);
    try app.expectText("name", "Ada");
    app.answers = &.{.{ .body = long_form }};
    app.host.reload(app.tab_id);
    try app.expectText("name", "");
}

test "the client says which tab has stayed selected, and the page hears nothing of that" {
    const app = try TestApp.open("<VStack><TabView id=\"tabs\" selection=\"home\"/><TextField id=\"name\"/></VStack>");
    defer app.close();
    app.is_page_listening = true;
    const kept = types.InputEvent{ .edit_control = .{
        .node_id = app.find("tabs").id,
        .state = .{ .selection = &.{"mail"} },
        .edit_revision = 1,
        .is_final = true,
        .is_from_user = false,
    } };
    app.send(kept);
    try app.expectLog("");
    try std.testing.expectEqualStrings("mail", app.find("tabs").control_state.selection[0]);
    // Nobody has touched the page, so it cannot ask before somebody leaves it.
    try std.testing.expect(!app.host.tabs.getPtr(app.tab_id).?.page.is_touched);

    // The user goes back to the first tab.
    edit(app, app.find("tabs"), .{ .selection = &.{"home"} });
    try app.expectLog("input tabs\nchange tabs\n");
    app.send(kept);
    try app.expectLog("");

    // What the page selects itself after it has come counts more, however late the client hears of it.
    try app.setAttribute("tabs", "selection", "news");
    app.send(kept);
    try std.testing.expectEqualStrings("news", app.find("tabs").control_state.selection[0]);
    try app.change(&.{.{ .set_control_state = .{ .node_id = app.find("tabs").id, .state = .{ .selection = &.{"home"} } } }});
    app.send(kept);
    try std.testing.expectEqualStrings("home", app.find("tabs").control_state.selection[0]);
    app.push("/#more");
    app.log.clearRetainingCapacity();
    app.send(kept);
    try std.testing.expectEqualStrings("mail", app.find("tabs").control_state.selection[0]);

    // It is there again, as everything that somebody has chosen, if the engine has to build the page again.
    app.is_page_listening = false;
    app.go("/next");
    app.host.advanceClock(11 * std.time.ms_per_min);
    app.host.goHistory(app.tab_id, -1);
    try std.testing.expectEqualStrings("mail", app.find("tabs").control_state.selection[0]);
    // The page has come again. So the client can say it once more.
    app.send(.{ .edit_control = .{ .node_id = app.find("tabs").id, .state = .{ .selection = &.{"home"} }, .edit_revision = 1, .is_from_user = false } });
    try std.testing.expectEqualStrings("home", app.find("tabs").control_state.selection[0]);
}

test "what the user has typed also comes back into a new version of the page, but not after a redirect" {
    const new_version = types.RouteResponse{ .body = "<VStack><TextField id=\"name\"/><TextField id=\"city\" value=\"new\"/></VStack>" };
    for ([_]struct { []const types.RouteResponse, []const u8 }{
        .{ &.{new_version}, "Ada" },
        .{ &.{ .{ .status = 302, .location = "/done" }, new_version }, "" },
    }) |case| {
        const app = try TestApp.open("<VStack><TextField id=\"name\"/><TextField id=\"city\" value=\"old\"/></VStack>");
        defer app.close();
        // Its source does not belong to the address any more, so the server is asked again.
        app.runOnWindow(.@"history.replaceState", &.{"/next"});
        app.typeInto("name", "Ada", true);
        // The client sends a text once more when the user leaves the field, also if it is the same.
        app.typeInto("city", "old", true);
        app.go("/done");
        app.host.notifyMemoryPressure(1);
        app.answers = case[0];
        app.host.goHistory(app.tab_id, -1);
        try app.expectText("name", case[1]);
        try app.expectText("city", "new");
    }
}

/// All text fields in the order of the page
fn textFieldsOf(arena: Allocator, app: *TestApp) ![]const *const Node {
    const page = forms.Page{ .arena = arena, .tree = &app.host.tabs.getPtr(app.tab_id).?.page.tree, .elements = null };
    var found: std.ArrayList(*const Node) = .empty;
    var walk = try forms.Walk.start(&page);
    while (try walk.next()) |place| if (place.node.control_state == .text) try found.append(arena, place.node);
    return found.items;
}

test "a control gets its value back if its element, its type and its name are still the same" {
    const before = "<VStack><WebForm action=\"/send\"><TextField id=\"a\" name=\"a\"/><TextField name=\"b\"/><TextField name=\"b\"/></WebForm><TextField id=\"c\"/></VStack>";
    for ([_]struct { []const u8, []const u8 }{
        .{ before, "[1][2][3][4]" },
        // At other places, and with another `id`
        .{ "<HStack><TextField id=\"c\"/><WebForm action=\"/send\"><Text/><HStack><TextField name=\"b\"/></HStack><TextField name=\"b\"/><TextField id=\"x\" name=\"a\"/></WebForm></HStack>", "[4][2][3][1]" },
        // Another type, another element, and other names
        .{ "<VStack><WebForm action=\"/send\"><TextField name=\"a\" type=\"email\"/><TextEditor name=\"b\"/><TextField name=\"B\"/></WebForm><TextField id=\"d\"/></VStack>", "[][][][]" },
        // Another form before it, and a control that names its form
        .{ "<VStack><WebForm action=\"/other\"><TextField name=\"a\"/></WebForm><WebForm id=\"form\" action=\"/send\"/><TextField form=\"form\" name=\"a\"/><TextField name=\"b\"/></VStack>", "[][1][]" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const app = try TestApp.open(before);
        defer app.close();
        app.runOnWindow(.@"history.replaceState", &.{"/next"});
        for (try textFieldsOf(arena, app), 1..) |field, number| edit(app, field, .{ .text = .{ .value = try std.fmt.allocPrint(arena, "{d}", .{number}) } });
        app.go("/done");
        app.host.notifyMemoryPressure(1);
        app.answers = &.{.{ .body = case[0] }};
        app.host.goHistory(app.tab_id, -1);
        var found: std.ArrayList(u8) = .empty;
        for (try textFieldsOf(arena, app)) |field| try found.print(arena, "[{s}]", .{field.control_state.text.value});
        try std.testing.expectEqualStrings(case[1], found.items);
    }
}

test "the answer to a form that is sent again starts anew" {
    const app = try TestApp.open("<WebForm method=\"post\" action=\"/send\"><Button id=\"go\" type=\"submit\"/></WebForm>");
    defer app.close();
    app.answers = &.{.{ .body = long_form }};
    app.press("go");
    app.typeInto("name", "Ada", true);
    app.go("/next");
    app.host.notifyMemoryPressure(1);
    app.host.goHistory(app.tab_id, -1);
    app.answers = &.{.{ .body = long_form }};
    app.answerQuestion(true);
    try app.expectText("name", "");
}

test "what the user has typed survives running out of memory" {
    const Steps = struct {
        fn typeAndLeave(host: *mock_host.MockHost, tab_id: types.TabID) void {
            host.registerDialectManifest(&.{ .dialect = "swiftui", .elements = @constCast(&[_]types.ElementDefinitionSpec{
                .{ .tag_name = "WebForm", .form_role = .form },
                .{ .tag_name = "TextField", .form_role = .control, .control_state_schema = .text },
                .{ .tag_name = "Table", .control_state_schema = .selection, .value_attributes = &.{"selection"} },
            }) }) catch return;
            const page = "<WebForm action=\"/send\"><TextField name=\"name\"/><Table selection=\"a\"/></WebForm>";
            _ = host.loadVML(tab_id, "https://app.example/", page, false) catch return;
            // The document is the first node, and the form the second one.
            for ([_]types.ControlState{ .{ .text = .{ .value = "Ada" } }, .{ .selection = &.{"b"} } }, 3..) |state, id| {
                host.dispatchInput(tab_id, &.{ .edit_control = .{ .node_id = id, .state = state, .edit_revision = 1, .is_final = true } }, null);
            }
            _ = host.loadVML(tab_id, "https://app.example/next", "<Text/>", false) catch return;
        }
        fn dropAndComeBack(host: *mock_host.MockHost, tab_id: types.TabID) void {
            host.notifyMemoryPressure(1);
            host.goHistory(tab_id, -1);
        }
    };
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{Steps.typeAndLeave}, Steps.dropAndComeBack);
}
