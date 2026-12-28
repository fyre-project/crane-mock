//! What the tests of the engine use to play an app.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const wire = @import("wire.zig");
const page_scripts = @import("page_scripts.zig");
const mock_host = @import("mock_host.zig");
const GeometrySnapshot = @import("geometry.zig").GeometrySnapshot;
const MockHost = mock_host.MockHost;
const Node = mock_host.MutableNode;
const NodeID = types.NodeID;
const TabID = types.TabID;

/// An app with one tab, a server and a client. The scripts of its page are functions of a test. Everybody writes down what
/// they get: the server a request, the page an event, and the client a message, which starts with `>`.
pub const TestApp = struct {
    host: *MockHost,
    tab_id: TabID = 0,
    log: std.ArrayList(u8) = .empty,
    /// What the server answers next. After the last one, it always answers with the same page.
    answers: []const types.RouteResponse = &.{},
    page: []const u8 = "<Text>Done</Text>",
    /// What a script does with an event. If it returns true, it cancels the event.
    script: ?*const fn (app: *TestApp, event: *const types.PageEvent) bool = null,
    is_page_listening: bool = false,
    /// What a script does when it hears this event for the first time
    on: []const u8 = "",
    then: ?*const fn (app: *TestApp) void = null,
    /// The client also writes down where in the history a page is.
    shows_history: bool = false,
    /// The client also writes down when a page begins to load, and when that ends without one.
    shows_loading: bool = false,
    /// What happens while the server works on its next answer
    meanwhile: ?*const fn (app: *TestApp) void = null,
    /// The server also writes down all headers but the types of a page.
    shows_headers: bool = false,
    /// The server only answers when the test says so, with `answerNow`.
    answers_later: bool = false,
    /// What the client does when it hears that a page does not come
    when_nothing_loads: ?*const fn (app: *TestApp) void = null,
    /// The client also writes down when a toggle gets a value from the page.
    shows_toggles: bool = false,
    /// The client also writes down which files a control has when the engine says so.
    shows_files: bool = false,
    /// The client also writes down which elements get another attribute.
    shows_changes: bool = false,
    /// The client also writes down if it must not open the browser, because the user has not tapped.
    shows_taps: bool = false,
    /// The client also writes down when a click is over.
    shows_clicks: bool = false,
    /// The names of what the user has pressed or pulled down. Their page can be gone when the client hears of them again.
    used: std.AutoHashMapUnmanaged(NodeID, []const u8) = .empty,
    /// How the last new entry is shown, and which element has led there
    hint: types.PresentationHint = .none,
    source: ?types.NodeID = null,
    /// The key of the entry with which an address came last
    keys: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Where the scroll views are. As soon as the user has scrolled one, the client also writes down where the engine scrolls, and
    /// what gets the focus.
    geometry: ?*GeometrySnapshot = null,
    /// The last dialog or call that waits for the client
    question: u64 = 0,
    /// What a script does after the answer to its dialog
    after_answer: ?*const fn (app: *TestApp) void = null,
    /// The last file, and the last request that a server has got
    file: u64 = 0,
    request_number: u64 = 0,
    edits: u64 = 0,
    /// What the server has said about the last file of a page
    version: ?[]const u8 = null,
    can_be_kept: bool = true,
    /// What the client does when it gets bytes of one
    on_bytes: ?*const fn (app: *TestApp, id: u64) void = null,

    const allocator = std.testing.allocator;
    pub const origin = "https://app.example";
    const texts = [_]types.KeyValue{ .{ .key = "valueMissing", .value = "Empty" }, .{ .key = "typeMismatch.email", .value = "No email" } };

    /// `page` is what the server sends for `/`.
    pub fn open(page: []const u8) !*TestApp {
        return openWith(&.{}, page);
    }

    pub fn openWith(headers: []const types.KeyValue, page: []const u8) !*TestApp {
        return openIn(allocator, headers, page);
    }

    /// The engine gets its memory from `memory`.
    pub fn openIn(memory: Allocator, headers: []const types.KeyValue, page: []const u8) !*TestApp {
        const app = try allocator.create(TestApp);
        app.* = .{ .host = MockHost.create(memory, .local_vml, "swiftui", .{ .zig = .{ .func = onMessage, .ctx = app } }) catch |err| {
            allocator.destroy(app);
            return err;
        } };
        errdefer app.close();
        const host = app.host;
        host.start();
        var manifest = @import("vml_custom_elements.zig").test_manifest;
        manifest.file_modifiers = &.{"fileImporter"};
        manifest.validation_messages = &texts;
        try host.registerDialectManifest(&manifest);
        try app.own(&.{origin});
        for ([_][]const u8{ "/", "/send", "/next", "/done", "https://pay.example/", "https://pay.example/send", "https://bank.example/send" }) |url| {
            try host.registerDynamicRoute(url, .{ .zig = .{ .func = onRequest, .ctx = app } }, false);
        }
        try host.setEventHook(.{ .zig = .{ .func = onEvent, .ctx = app } });
        try host.setDialogHook(.{ .zig = .{ .func = onAnswer, .ctx = app } });
        app.answers = &.{.{ .headers = @constCast(headers), .body = page }};
        app.tab_id = try host.createTab(origin ++ "/", null);
        try app.expectLog("GET https://app.example/ \n> page https://app.example/\n");
        return app;
    }

    pub fn close(self: *TestApp) void {
        self.host.destroy();
        if (self.geometry) |geometry| geometry.release();
        self.log.deinit(allocator);
        self.used.deinit(allocator);
        if (self.version) |version| allocator.free(version);
        var keys = self.keys.iterator();
        while (keys.next()) |entry| for ([_][]const u8{ entry.key_ptr.*, entry.value_ptr.* }) |text| allocator.free(text);
        self.keys.deinit(allocator);
        allocator.destroy(self);
    }

    pub fn own(self: *TestApp, sites: []const []const u8) !void {
        var enc = wire.Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeStrList(sites);
        self.host.setSitesWire(enc.buf.items);
    }

    // ------------------------------------------------------------------------
    // What everybody gets
    // ------------------------------------------------------------------------

    fn write(self: *TestApp, comptime format: []const u8, values: anytype) void {
        self.log.print(allocator, format ++ "\n", values) catch @panic("no memory for the log");
    }

    pub fn onRequest(ctx: ?*anyopaque, gpa: Allocator, request_wire: []const u8) Allocator.Error!?[]u8 {
        const self: *TestApp = @ptrCast(@alignCast(ctx.?));
        var dec = wire.Decoder.init(request_wire);
        var request = dec.readRouteRequest(gpa) catch return null;
        defer request.deinit(gpa);
        self.request_number = request.id;
        if (self.shows_headers) {
            self.write("{s} {s}", .{ request.method, request.url });
            if (!std.mem.startsWith(u8, request.accept, "text/swiftui+vml")) self.write("  Accept: {s}", .{request.accept});
            for (request.headers) |header| self.write("  {s}: {s}", .{ header.key, header.value });
        } else if (request.header("Range")) |range| {
            self.write("{s} {s} {s} if it is still {s}", .{ request.method, request.url, range, request.header("If-Range").? });
        } else self.write("{s} {s} {s}", .{ request.method, request.url, request.body });
        const next = if (self.answers_later) types.RouteResponse{ .ending = .later } else self.nextAnswer();
        if (self.meanwhile) |meanwhile| {
            self.meanwhile = null;
            meanwhile(self);
        }
        return try mock_host.encodeRouteResponse(gpa, &next);
    }

    fn nextAnswer(self: *TestApp) types.RouteResponse {
        if (self.answers.len == 0) return .{ .body = self.page };
        defer self.answers = self.answers[1..];
        return self.answers[0];
    }

    /// The server answers to its last request.
    pub fn answerNow(self: *TestApp) !@import("files.zig").Sent {
        return self.answerTo(self.request_number);
    }

    pub fn answerTo(self: *TestApp, request_number: u64) !@import("files.zig").Sent {
        const next = self.nextAnswer();
        const bytes = try mock_host.encodeRouteResponse(allocator, &next);
        defer allocator.free(bytes);
        return self.host.sendAnswerWire(request_number, bytes);
    }

    pub fn onEvent(ctx: ?*anyopaque, _: TabID, event_wire: []const u8) bool {
        const self: *TestApp = @ptrCast(@alignCast(ctx.?));
        var dec = wire.Decoder.init(event_wire);
        var event = dec.readPageEvent(allocator) catch return false;
        defer event.deinit(allocator);
        // Every new page hears `load`.
        if (self.is_page_listening and !std.mem.eql(u8, event.name, "load")) {
            if (event.submitter) |button| {
                self.write("{s} {s} by {s}", .{ event.name, self.nameOf(event.node_id), self.nameOf(button) });
            } else self.write("{s} {s}", .{ event.name, self.nameOf(event.node_id) });
        }
        if (self.then) |then| if (std.mem.eql(u8, event.name, self.on)) {
            self.then = null;
            then(self);
        };
        return if (self.script) |script| script(self, &event) else false;
    }

    fn onAnswer(ctx: ?*anyopaque, _: u64, _: []const u8) void {
        const self: *TestApp = @ptrCast(@alignCast(ctx.?));
        const goOn = self.after_answer orelse return;
        self.after_answer = null;
        goOn(self);
    }

    fn onMessage(ctx: ?*anyopaque, kind: mock_host.EventKind, _: TabID, payload: []const u8) void {
        const self: *TestApp = @ptrCast(@alignCast(ctx.?));
        self.readMessage(kind, payload) catch self.write("> something that cannot be read", .{});
    }

    fn readMessage(self: *TestApp, kind: mock_host.EventKind, payload: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var dec = wire.Decoder.init(payload);
        switch (kind) {
            .render_commit => for ((try dec.readRenderCommit(arena)).ops) |op| switch (op) {
                .scroll_to => |place| if (self.geometry != null) self.write("> scroll {s} to {d}", .{ self.nameOf(place.node_id), place.y }),
                .scroll_into_view => |row| if (self.geometry != null) {
                    self.write("> {s} {s}", .{ if (row.anchor == .nearest) "show" else "scroll to", self.nameOf(row.node_id) });
                },
                .set_focus => |id| if (self.geometry != null) self.write("> focus {s}", .{if (id) |node_id| self.nameOf(node_id) else "nothing"}),
                .set_attribute => |new| if (self.shows_changes) self.write("> {s} changes", .{self.nameOf(new.node_id)}),
                .set_control_state => |control| if (self.shows_toggles and control.state == .checked) {
                    self.write("> {s} is {s}", .{ self.nameOf(control.node_id), if (control.state.checked) "on" else "off" });
                } else if (self.shows_files and control.state == .files) {
                    const ids = if (control.state.files.len > 0) try std.mem.join(arena, " ", control.state.files) else "no files";
                    self.write("> {s} has {s}", .{ self.nameOf(control.node_id), ids });
                },
                else => {},
            },
            .navigation => {
                const event = try dec.readNavigationEvent(arena);
                try self.rememberKey(event.url, event.entry_key);
                self.hint, self.source = .{ event.presentation_hint, event.source_node_id };
                const what = switch (event.kind) {
                    .committed => if (self.shows_history and event.is_restored) "page again" else "page",
                    .same_document_push, .same_document_replace => "the same page is now",
                    .same_document_traverse => "still the page",
                };
                if (!self.shows_history) return self.write("> {s} {s}", .{ what, event.url });
                const hint = if (event.presentation_hint == .none) "" else @tagName(event.presentation_hint);
                self.write("> {s} {s} at {d} {s}", .{ what, event.url, event.entry_index, hint });
            },
            .navigation_failure => {
                const failure = try dec.readNavigationFailure(arena);
                self.write("> failure {?d} {s}: {s}", .{ failure.status_code, failure.url, failure.message });
            },
            .navigation_started => if (self.shows_loading) {
                const started = try dec.readNavigationStarted(arena);
                const is_known = if (started.entry_key) |key| std.mem.eql(u8, self.keys.get(started.url) orelse "", key) else false;
                self.write("> loads {s}{s}{s}{s}{s}{s}", .{
                    started.url,
                    if (is_known) " again" else if (started.entry_key != null) " at an unknown entry" else "",
                    if (started.presentation_hint == .none) "" else " as ",
                    if (started.presentation_hint == .none) "" else @tagName(started.presentation_hint),
                    if (started.source_node_id == null) "" else " by ",
                    if (started.source_node_id) |id| self.nameOf(id) else "",
                });
            },
            .navigation_aborted => {
                if (self.shows_loading) self.write("> loads nothing: {s}", .{@tagName((try dec.readNavigationAborted()).reason)});
                if (self.when_nothing_loads) |does| {
                    self.when_nothing_loads = null;
                    does(self);
                }
            },
            .dialog_request => {
                const dialog = try dec.readDialogRequest(arena);
                self.question = dialog.id;
                self.write("> question {s} from {s}", .{ @tagName(dialog.kind), dialog.origin });
            },
            .call => {
                const call = try dec.readCall(arena);
                self.question = call.id;
                self.write("> call {s}.{s} {s}", .{ call.target, call.method, call.argument_json });
            },
            .request_cancelled => self.write("> forget the {s}", .{@tagName((try dec.readRequestCancelled()).kind)}),
            .open_url => {
                const open_url = try dec.readOpenURL(arena);
                const tap = if (self.shows_taps and !open_url.has_user_activation) ", without a tap" else "";
                const features = if (open_url.window_features.len > 0) try std.fmt.allocPrint(arena, " with {s}", .{open_url.window_features}) else "";
                const name = if (open_url.window_name) |name| try std.fmt.allocPrint(arena, " {s}", .{name}) else "";
                self.write("> open {s} in the {s}{s}{s}{s}", .{ open_url.url, @tagName(open_url.target), name, features, tap });
            },
            .console => {
                _ = try dec.readU64();
                _ = try dec.readU8();
                self.write("> console: {s}", .{try dec.readStrBorrowed()});
            },
            .invalid_controls => {
                const wrong = try dec.readInvalidControls(arena);
                for (wrong.controls) |control| self.write("> wrong {s}: {s}", .{ self.nameOf(control.node_id), control.message });
                if (wrong.controls.len == 0) self.write("> nothing is wrong", .{});
            },
            .dismiss => {
                const dismiss = try dec.readDismiss(arena);
                self.write("> dismiss {s} {?s}", .{ self.nameOf(dismiss.node_id), dismiss.return_value });
            },
            .activated => if (self.shows_clicks) {
                self.write("> over: {s}", .{self.used.get((try dec.readActivated()).node_id) orelse "nobody"});
            },
            .refreshed => {
                const refreshed = try dec.readRefreshed();
                const name = self.used.get(refreshed.node_id) orelse "nobody";
                self.write("> {s} is refreshed{s}", .{ name, if (refreshed.has_waited) "" else ", and no script has waited" });
            },
            .before_unload => self.write("> can ask: {d}", .{(try dec.readBeforeUnload()).entry_index}),
            .tab_destroyed => self.write("> the tab is gone", .{}),
            .file => {
                const file = try dec.readFileOffer(arena);
                self.file = file.id;
                self.write("> file \"{s}\" {s} of {?d} bytes from {s}{s}{s}", .{
                    file.name,
                    file.media_type,
                    file.size,
                    file.url,
                    if (file.is_attachment) ", to save" else "",
                    if (file.has_user_activation) "" else ", without a tap",
                });
            },
            .resource => {
                const event = try dec.readResourceEvent(arena);
                switch (event.part) {
                    .answer => |answer| {
                        self.write("> {d}: {d} {s} from {s}{s}{s}", .{
                            event.id,
                            answer.status,
                            answer.media_type,
                            answer.url,
                            if (answer.size) |size| try std.fmt.allocPrint(arena, ", {d} bytes", .{size}) else "",
                            if (answer.offset > 0) try std.fmt.allocPrint(arena, ", from byte {d} on", .{answer.offset}) else "",
                        });
                        self.can_be_kept = answer.can_be_kept;
                        if (self.version) |old| allocator.free(old);
                        self.version = null;
                        self.version = if (answer.version) |version| try allocator.dupe(u8, version) else null;
                    },
                    .bytes => |bytes| if (bytes.len < 100) self.write("> {d}: \"{s}\"", .{ event.id, bytes }) else self.write("> {d}: {d} bytes", .{ event.id, bytes.len }),
                    .end => self.write("> {d}: the end", .{event.id}),
                    .failure => |failure| self.write("> {d}: {s}", .{ event.id, @tagName(failure) }),
                }
                if (event.part == .bytes) if (self.on_bytes) |on_bytes| on_bytes(self, event.id);
            },
            .file_progress => {
                const progress = try dec.readFileProgress();
                self.write("> {d} bytes, {s}", .{ progress.received, @tagName(progress.state) });
            },
            else => {},
        }
    }

    fn rememberKey(self: *TestApp, url: []const u8, key: []const u8) !void {
        const known = try self.keys.getOrPut(allocator, url);
        if (known.found_existing) allocator.free(known.value_ptr.*) else known.key_ptr.* = try allocator.dupe(u8, url);
        known.value_ptr.* = try allocator.dupe(u8, key);
    }

    /// What has been written since the last time
    pub fn expectLog(self: *TestApp, expected: []const u8) !void {
        defer self.log.clearRetainingCapacity();
        try std.testing.expectEqualStrings(expected, self.log.items);
    }

    // ------------------------------------------------------------------------
    // What a test does
    // ------------------------------------------------------------------------

    pub fn find(self: *TestApp, name: []const u8) *Node {
        var nodes = self.host.tabs.getPtr(self.tab_id).?.page.tree.nodes.valueIterator();
        return while (nodes.next()) |node| {
            if (std.mem.eql(u8, node.getAttribute("id") orelse continue, name)) break node;
        } else std.debug.panic("no element with the id {s}", .{name});
    }

    fn nameOf(self: *TestApp, node_id: NodeID) []const u8 {
        if (node_id == 0) return "window";
        const tab = self.host.tabs.getPtr(self.tab_id) orelse return "nobody";
        const node = tab.page.tree.nodes.getPtr(node_id) orelse return "nobody";
        return node.getAttribute("id") orelse node.tag_name;
    }

    /// The server also answers at these addresses.
    pub fn serve(self: *TestApp, urls: []const []const u8) !void {
        for (urls) |url| try self.host.registerDynamicRoute(url, .{ .zig = .{ .func = onRequest, .ctx = self } }, false);
    }

    pub fn send(self: *TestApp, event: types.InputEvent) void {
        self.host.dispatchInput(self.tab_id, &event, null);
    }

    fn use(self: *TestApp, name: []const u8) NodeID {
        const id = self.find(name).id;
        self.used.put(allocator, id, name) catch @panic("no memory for a name");
        return id;
    }

    pub fn press(self: *TestApp, name: []const u8) void {
        self.send(.{ .activate = self.use(name) });
    }

    /// The user pulls a list down.
    pub fn pull(self: *TestApp, name: []const u8) void {
        self.send(.{ .custom_event = .{ .node_id = self.use(name), .name = "refresh", .detail_json = null, .is_from_user = true } });
    }

    pub fn typeInto(self: *TestApp, name: []const u8, text: []const u8, is_final: bool) void {
        self.edits += 1;
        self.send(.{ .edit_control = .{ .node_id = self.find(name).id, .state = .{ .text = .{ .value = text } }, .edit_revision = self.edits, .is_final = is_final } });
    }

    pub fn pressKey(self: *TestApp, name: []const u8, key: []const u8, is_down: bool) void {
        self.send(.{ .key = .{ .node_id = self.find(name).id, .key = key, .code = key, .is_down = is_down, .modifiers = 0 } });
    }

    /// The user does something on the page, whatever is on it.
    pub fn pressAnyKey(self: *TestApp) void {
        self.send(.{ .key = .{ .node_id = null, .key = "a", .code = "KeyA", .is_down = true, .modifiers = 0 } });
    }

    pub fn hear(self: *TestApp, name: []const u8, event: []const u8, detail: ?[]const u8) void {
        self.send(.{ .custom_event = .{ .node_id = self.find(name).id, .name = event, .detail_json = detail, .is_from_user = true } });
    }

    /// The user scrolls a view, a list until this row is at the top.
    pub fn scroll(self: *TestApp, name: []const u8, y: f64, row: ?[]const u8) !void {
        if (self.geometry == null) {
            self.geometry = try GeometrySnapshot.create(allocator);
            try self.host.setGeometry(self.tab_id, self.geometry);
        }
        const view = self.find(name).id;
        try self.geometry.?.updateScroll(view, .{ .offset_y = y, .content_height = 5400, .viewport_height = 400 }, true);
        if (row) |first| self.geometry.?.updateFirstRow(view, self.find(first).id);
        self.host.notifyLayoutUpdated(self.tab_id);
    }

    pub fn go(self: *TestApp, path: []const u8) void {
        var buffer: [128]u8 = undefined;
        self.host.navigate(self.tab_id, addressOf(&buffer, path), .none);
    }

    /// The page comes on top of the one in front.
    pub fn push(self: *TestApp, path: []const u8) void {
        var buffer: [128]u8 = undefined;
        self.host.navigate(self.tab_id, addressOf(&buffer, path), .push);
    }

    /// The user goes to a page that a stack still shows, back from the pages `left`.
    pub fn returnTo(self: *TestApp, path: []const u8, left: []const []const u8) void {
        var buffer: [128]u8 = undefined;
        var keys: [8][]const u8 = undefined;
        for (left, keys[0..left.len]) |one, *key| key.* = self.keyOf(one);
        self.host.returnToEntry(self.tab_id, self.keyOf(path), addressOf(&buffer, path), keys[0..left.len]);
    }

    pub fn forget(self: *TestApp, path: []const u8) void {
        self.host.forgetEntry(self.tab_id, self.keyOf(path));
    }

    /// The key of an entry as the client knows it, or the path itself if no entry has it
    pub fn keyOf(self: *TestApp, path: []const u8) []const u8 {
        var buffer: [128]u8 = undefined;
        return self.keys.get(addressOf(&buffer, path)) orelse path;
    }

    fn addressOf(buffer: []u8, path: []const u8) []const u8 {
        return std.fmt.bufPrint(buffer, origin ++ "{s}", .{path}) catch unreachable;
    }

    /// Everything in the history, with the entry in front in brackets, and after a `+` what is outside of it.
    pub fn expectEntries(self: *TestApp, expected: []const u8) !void {
        const tab = self.host.tabs.getPtr(self.tab_id).?;
        var found: std.ArrayList(u8) = .empty;
        defer found.deinit(allocator);
        for (tab.history.items, 0..) |*entry, i| {
            const path = entry.url[origin.len..];
            if (i > 0) try found.append(allocator, ' ');
            if (i == tab.currentEntry()) try found.print(allocator, "[{s}]", .{path}) else try found.appendSlice(allocator, path);
        }
        for (tab.outside.items, 0..) |*entry, i| {
            try found.print(allocator, "{s} {s}", .{ if (i == 0) " +" else "", entry.url[origin.len..] });
        }
        try std.testing.expectEqualStrings(expected, found.items);
    }

    /// A script of the page calls `confirm()`.
    pub fn openDialog(self: *TestApp, id: u64) void {
        var enc = wire.Encoder.init(allocator);
        defer enc.deinit();
        const dialog = types.DialogRequest{ .id = id, .tab_id = self.tab_id, .kind = .confirm, .origin = origin, .message = "Sure?" };
        enc.writeDialogRequest(&dialog) catch @panic("no memory for a dialog");
        self.host.emitDialogWire(enc.buf.items);
    }

    pub fn answerQuestion(self: *TestApp, is_accepted: bool) void {
        self.host.respondDialog(self.question, &.{ .accepted = is_accepted }, null);
    }

    pub fn answerCall(self: *TestApp, response: types.CallResponse) !void {
        var enc = wire.Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeCallResponse(&response);
        self.host.respondCallWire(self.question, enc.buf.items);
    }

    /// Runs a method of a script and compares what it returns.
    pub fn expectRun(self: *TestApp, expected: []const u8, name: []const u8, method: page_scripts.Name, arguments: []const []const u8) !void {
        var answer = try page_scripts.run(self.host, self.tab_id, self.find(name).id, method, arguments);
        defer answer.deinit(allocator);
        try std.testing.expectEqualStrings(expected, if (answer == .value) answer.value else answer.@"error".name);
    }

    /// The same for a property that only this element has, such as the alias of a value
    pub fn expectProperty(self: *TestApp, expected: []const u8, name: []const u8, property: []const u8, arguments: []const []const u8) !void {
        var answer = (try page_scripts.runProperty(self.host, self.tab_id, self.find(name).id, property, arguments)).?;
        defer answer.deinit(allocator);
        try std.testing.expectEqualStrings(expected, if (answer == .value) answer.value else answer.@"error".name);
    }

    /// The same for a method of the window
    pub fn expectRunOnWindow(self: *TestApp, expected: []const u8, method: page_scripts.Name, arguments: []const []const u8) !void {
        var answer = try page_scripts.run(self.host, self.tab_id, 0, method, arguments);
        defer answer.deinit(allocator);
        try std.testing.expectEqualStrings(expected, if (answer == .value) answer.value else answer.@"error".name);
    }

    /// Runs a method of the window, the history or the address.
    pub fn runOnWindow(self: *TestApp, method: page_scripts.Name, arguments: []const []const u8) void {
        var answer = page_scripts.run(self.host, self.tab_id, 0, method, arguments) catch return;
        answer.deinit(allocator);
    }

    pub fn run(self: *TestApp, name: []const u8, method: page_scripts.Name) void {
        var answer = page_scripts.run(self.host, self.tab_id, self.find(name).id, method, &.{}) catch return;
        answer.deinit(allocator);
    }

    /// The page changes something.
    pub fn change(self: *TestApp, ops: []const types.RenderOp) !void {
        _ = try self.host.emitOpsSlice(self.tab_id, ops, null, null, false);
    }

    pub fn setAttribute(self: *TestApp, name: []const u8, attribute: []const u8, value: []const u8) !void {
        try self.change(&.{.{ .set_attribute = .{ .node_id = self.find(name).id, .name = attribute, .value = value } }});
    }

    pub fn expectText(self: *TestApp, name: []const u8, text: []const u8) !void {
        try std.testing.expectEqualStrings(text, self.find(name).control_state.text.value);
    }
};
