//! What happens when a form is sent or reset (client-spec 4.5; HTML, sections 4.10.21.3 to 4.10.22.3 and 4.10.23).
//!
//! Scripts of the page run in between. So nothing holds the lock of the host while they do, and every element is looked up
//! again after them. If the tab has gone to another page in the meantime, nothing more happens.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const wire = @import("wire.zig");
const vml_parser = @import("vml_parser.zig");
const addresses = @import("addresses.zig");
const control_values = @import("control_values.zig");
const form_data = @import("form_data.zig");
const form_checks = @import("form_checks.zig");
const forms = @import("forms.zig");
const requests = @import("requests.zig");
const page_scripts = @import("page_scripts.zig");
const clock = @import("clock.zig");
const TextEncoding = @import("text_encodings.zig").TextEncoding;
const mock_host = @import("mock_host.zig");
const MockHost = mock_host.MockHost;
const TabState = mock_host.TabState;
const Node = mock_host.MutableNode;
const NodeID = types.NodeID;
const TabID = types.TabID;

/// How many wrong controls the engine watches after it has told the client about them.
const MAX_REPORTED: usize = 100;
/// The most that fits into one field of a record. This engine has everything that it sends in the memory.
const MAX_BODY_BYTES: u64 = wire.MAX_STRING_BYTES;
/// As in Chrome
const MAX_URL_BYTES: usize = 2 * 1024 * 1024;
/// `fyre.files` gives at most this much for each call (client-spec 8.2).
const MAX_BYTES_FOR_EACH_READ: u64 = 1024 * 1024;

/// The data of a form on its way to a server
pub const Submission = struct {
    /// Everything below belongs to it.
    arena: std.heap.ArenaAllocator,
    form_id: NodeID,
    entries: std.ArrayList(form_data.Entry) = .empty,
    encoding: TextEncoding = .utf_8,
    format: form_data.Format = .urlencoded,
    is_post: bool = false,
    /// With the data, if the form has `get`
    url: []const u8 = "",
    destination: enum {
        tab,
        new_window,
        /// The system opens it: another website, or a mail.
        outside,
    } = .tab,
    /// The page has the same address, so the answer takes its place in the history.
    replaces_page: bool = false,

    fn create(allocator: Allocator, form_id: NodeID) Allocator.Error!*Submission {
        const self = try allocator.create(Submission);
        self.* = .{ .arena = .init(allocator), .form_id = form_id };
        return self;
    }

    pub fn destroy(self: *Submission) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn hasSecret(self: *const Submission) bool {
        return for (self.entries.items) |entry| {
            if (entry.is_secret) break true;
        } else false;
    }
};

/// The page of a tab while the host is locked
pub const Visit = struct {
    host: *MockHost,
    tab_id: TabID,
    tab: *TabState,
    arena: std.heap.ArenaAllocator,
    should_drain: bool = false,
    has_reported_a_slow_pattern: bool = false,

    pub fn begin(host: *MockHost, tab_id: TabID) ?Visit {
        host.mutex.lock();
        if (!host.is_shutdown) if (host.tabs.getPtr(tab_id)) |tab| {
            host.patterns.refill();
            return .{ .host = host, .tab_id = tab_id, .tab = tab, .arena = .init(host.allocator) };
        };
        host.mutex.unlock();
        return null;
    }

    pub fn end(self: *Visit) void {
        self.arena.deinit();
        self.host.mutex.unlock();
        if (self.should_drain) self.host.drainDeliveriesLoop();
    }

    /// Valid until `end`
    pub fn page(self: *Visit) forms.Page {
        return .{ .arena = self.arena.allocator(), .tree = &self.tab.page.tree, .elements = self.host.elementsLocked() };
    }

    pub fn find(self: *Visit, node_id: NodeID) ?*Node {
        return self.tab.page.tree.nodes.getPtr(node_id);
    }

    fn running(self: *Visit, node_id: NodeID) Allocator.Error!*forms.Running {
        const entry = try self.tab.page.tree.running.getOrPutValue(self.host.allocator, node_id, .{});
        return entry.value_ptr;
    }

    fn send(self: *Visit, kind: mock_host.EventKind, encoded: Allocator.Error![]u8) Allocator.Error!void {
        try self.host.sendLocked(self.tab_id, kind, encoded, &self.should_drain);
    }

    /// Null if the control takes no part in the checks
    pub fn check(self: *Visit, member: forms.Member) Allocator.Error!?form_checks.Result {
        const control = checkedControl(member);
        if (!form_checks.isChecked(control, member.node.attributes)) return null;
        const result = try form_checks.check(self.arena.allocator(), control, member.node.attributes, &self.host.patterns);
        // One is enough, because a page can have thousands of them.
        if (result.is_pattern_too_slow and !self.has_reported_a_slow_pattern) {
            self.has_reported_a_slow_pattern = true;
            try self.sendError(member.node, "The pattern takes too long, so it is ignored.", .{});
        }
        return result;
    }

    pub fn describe(self: *Visit, member: forms.Member, result: *const form_checks.Result) Allocator.Error![]const u8 {
        const texts = if (self.host.elementsLocked()) |known| known.manifest.validation_messages else &.{};
        const locale = self.tab.profile.getParam("locale") orelse "";
        return form_checks.describe(self.arena.allocator(), checkedControl(member), member.node.attributes, result, texts, locale);
    }

    /// Says in the console why the engine does not do what the page has asked for.
    fn sendError(self: *Visit, node: *const Node, comptime format: []const u8, values: anytype) Allocator.Error!void {
        const arena = self.arena.allocator();
        var message: std.ArrayList(u8) = .empty;
        try control_values.writeElement(arena, &message, node.tag_name, node.getAttribute("id"));
        try message.print(arena, format, values);
        try self.send(.console, mock_host.encodeConsole(self.host.allocator, self.tab_id, .@"error", message.items));
    }
};

fn checkedControl(member: forms.Member) form_checks.Control {
    const node = member.node;
    return .{
        .kind = member.kind,
        .spec = member.spec,
        .state = node.control_state,
        .is_disabled = member.is_disabled,
        .is_from_user = node.changed_by == .user,
        .has_files = if (node.extras) |extras| extras.files.len > 0 else false,
        .custom_error = if (node.extras) |extras| extras.custom_error else "",
    };
}

const Flag = enum { is_clicking, is_sending, is_resetting };

/// Returns false if this is going on already, or if the element is gone.
fn start(host: *MockHost, tab_id: TabID, node_id: NodeID, comptime flag: Flag) Allocator.Error!bool {
    var visit = Visit.begin(host, tab_id) orelse return false;
    defer visit.end();
    if (visit.find(node_id) == null) return false;
    const running = try visit.running(node_id);
    if (@field(running, @tagName(flag)) or running.submission != null) return false;
    @field(running, @tagName(flag)) = true;
    return true;
}

/// Returns false if the user has left the page in the meantime.
fn finish(host: *MockHost, tab_id: TabID, node_id: NodeID, comptime flag: Flag) bool {
    var visit = Visit.begin(host, tab_id) orelse return false;
    defer visit.end();
    const all = &visit.tab.page.tree.running;
    const running = all.getPtr(node_id) orelse return false;
    @field(running, @tagName(flag)) = false;
    if (running.isIdle()) _ = all.remove(node_id);
    return true;
}

// ============================================================================
// Clicks and the Return Key
// ============================================================================

/// The user or a script clicks an element. If no script cancels that, a button sends or resets its form.
pub fn click(host: *MockHost, tab_id: TabID, node_id: NodeID) Allocator.Error!void {
    {
        var visit = Visit.begin(host, tab_id) orelse return;
        defer visit.end();
        if (visit.page().isDisabled(visit.find(node_id) orelse return)) return;
    }
    if (!host.fireEvent(tab_id, &.{ .name = "click", .node_id = node_id })) try activate(host, tab_id, node_id);
}

/// `click()` of a script. During the event, another one does nothing.
pub fn clickByScript(host: *MockHost, tab_id: TabID, node_id: NodeID) Allocator.Error!void {
    if (!try start(host, tab_id, node_id, .is_clicking)) return;
    defer _ = finish(host, tab_id, node_id, .is_clicking);
    try click(host, tab_id, node_id);
}

/// What a button does after its `click`
pub fn activate(host: *MockHost, tab_id: TabID, node_id: NodeID) Allocator.Error!void {
    const kind, const form_id = blk: {
        var visit = Visit.begin(host, tab_id) orelse return;
        defer visit.end();
        const page = visit.page();
        const node = visit.find(node_id) orelse return;
        const kind = try page.kindOf(node) orelse return;
        if (kind != .submit and kind != .reset) return;
        // A script can have disabled it during `click`.
        if (page.isDisabled(node)) return;
        break :blk .{ kind, try page.formOf(node) orelse return };
    };
    if (kind == .submit) try submit(host, tab_id, form_id, node_id, .with_checks) else try reset(host, tab_id, form_id);
}

const return_key = "{\"key\":\"Enter\",\"code\":\"Enter\"}";

/// A text control has sent `submit`, because the user has pressed Return in it. A client tells about the key itself only if
/// it is a hardware keyboard, and not in a field for a password.
pub fn pressReturn(host: *MockHost, tab_id: TabID, control_id: NodeID) Allocator.Error!void {
    const key = blk: {
        var visit = Visit.begin(host, tab_id) orelse return;
        defer visit.end();
        const node = visit.find(control_id) orelse return;
        const spec = visit.page().specOf(node) orelse return;
        // A style can name any event, so it could press the button of a form with this one.
        if (spec.control_state_schema != .text or visit.page().isDisabled(node)) return;
        defer node.return_key = .not_pressed;
        break :blk node.return_key;
    };
    const is_unknown = key == .not_pressed;
    const event = types.PageEvent{ .name = "keydown", .node_id = control_id, .detail_json = return_key };
    const is_canceled = if (is_unknown) host.fireEvent(tab_id, &event) else key == .canceled;
    if (!is_canceled) try submitImplicitly(host, tab_id, control_id);
    if (is_unknown) _ = host.fireEvent(tab_id, &.{ .name = "keyup", .node_id = control_id, .detail_json = return_key });
}

/// Return clicks the first submit button. Without one, it sends the form if no other field counts. Without a form, the page
/// hears `submit` from the field itself.
fn submitImplicitly(host: *MockHost, tab_id: TabID, control_id: NodeID) Allocator.Error!void {
    const next: union(enum) { nothing, field, button: NodeID, form: NodeID } = blk: {
        var visit = Visit.begin(host, tab_id) orelse return;
        defer visit.end();
        const page = visit.page();
        const node = visit.find(control_id) orelse return;
        const form_id = try page.formOf(node) orelse break :blk .field;
        if (control_values.TextKind.of(page.specOf(node).?, node.attributes) == .multiline) break :blk .nothing;
        var field_count: usize = 0;
        for (try page.membersOf(form_id)) |member| {
            if (member.kind == .submit) break :blk if (member.is_disabled) .nothing else .{ .button = member.node.id };
            if (member.countsForReturn()) field_count += 1;
        }
        break :blk if (field_count > 1) .nothing else .{ .form = form_id };
    };
    switch (next) {
        .nothing => {},
        .field => _ = host.fireEvent(tab_id, &.{ .name = "submit", .node_id = control_id }),
        .button => |id| try click(host, tab_id, id),
        .form => |id| try submit(host, tab_id, id, null, .with_checks),
    }
}

// ============================================================================
// Sending
// ============================================================================

/// `submitter` is the button. The method `submit()` of a script comes `without_checks`, and the page hears no `submit`.
pub fn submit(
    host: *MockHost,
    tab_id: TabID,
    form_id: NodeID,
    submitter: ?NodeID,
    how: enum { with_checks, without_checks },
) Allocator.Error!void {
    if (how == .with_checks) {
        if (!try start(host, tab_id, form_id, .is_sending)) return;
        const goes_on = announce(host, tab_id, form_id, submitter);
        const is_there = finish(host, tab_id, form_id, .is_sending);
        if (!try goes_on or !is_there) return;
    }
    const submission = try collect(host, tab_id, form_id, submitter) orelse return;
    var visit = Visit.begin(host, tab_id) orelse return submission.destroy();
    defer visit.end();
    if (!(plan(&visit, submission, submitter) catch |err| {
        submission.destroy();
        return err;
    })) submission.destroy();
}

/// Checks the values, and lets the page hear `submit`. Returns false if the form stays.
fn announce(host: *MockHost, tab_id: TabID, form_id: NodeID, submitter: ?NodeID) Allocator.Error!bool {
    const is_checked = blk: {
        var visit = Visit.begin(host, tab_id) orelse return false;
        defer visit.end();
        const form = visit.find(form_id) orelse return false;
        for (try visit.page().membersOf(form_id)) |member| visit.find(member.node.id).?.has_user_validity = true;
        const button = if (submitter) |id| visit.find(id) else null;
        const is_off = vml_parser.readBool("novalidate", form.getAttribute("novalidate")) or
            (button != null and vml_parser.readBool("formnovalidate", button.?.getAttribute("formnovalidate")));
        break :blk !is_off;
    };
    host.updateValidityStyles(tab_id);
    if (is_checked and !try check(host, tab_id, .{ .form = form_id }, .and_tell_the_user)) return false;
    return !host.fireEvent(tab_id, &.{ .name = "submit", .node_id = form_id, .submitter = submitter });
}

/// Constructs the entry list. During `formdata`, a script can change it. Returns null if the form is gone after that, or if
/// this is going on already.
fn collect(host: *MockHost, tab_id: TabID, form_id: NodeID, submitter: ?NodeID) Allocator.Error!?*Submission {
    {
        const submission = try Submission.create(host.allocator, form_id);
        var is_taken = false;
        defer if (!is_taken) submission.destroy();
        var visit = Visit.begin(host, tab_id) orelse return null;
        defer visit.end();
        const form = visit.find(form_id) orelse return null;
        const running = try visit.running(form_id);
        if (running.submission != null) return null;
        submission.encoding = .ofForm(form.getAttribute("accept-charset") orelse "");
        var page = visit.page();
        const members = try page.membersOf(form_id);
        page.arena = submission.arena.allocator();
        submission.entries = try page.collect(members, submitter, submission.encoding, visit.tab.profile.getParam("dir") orelse "ltr");
        running.submission = submission;
        is_taken = true;
    }
    _ = host.fireEvent(tab_id, &.{ .name = "formdata", .node_id = form_id });

    var visit = Visit.begin(host, tab_id) orelse return null;
    defer visit.end();
    // If the user has left the page, its data is gone, too.
    const all = &visit.tab.page.tree.running;
    const running = all.getPtr(form_id) orelse return null;
    const submission = running.submission.?;
    running.submission = null;
    if (running.isIdle()) _ = all.remove(form_id);
    if (visit.find(form_id) != null) return submission;
    submission.destroy();
    return null;
}

/// Finds out where the data goes. Returns false if it goes nowhere. Otherwise the tab has taken over `submission`, and sends
/// it when all scripts are done.
fn plan(visit: *Visit, submission: *Submission, submitter: ?NodeID) Allocator.Error!bool {
    const arena = submission.arena.allocator();
    const form = visit.find(submission.form_id) orelse return false;
    const button: ?*const Node = if (submitter) |id| visit.find(id) else null;
    const attributes = Attributes{ .form = form, .button = button };

    const method = attributes.get("formmethod", "method");
    if (std.ascii.eqlIgnoreCase(method, "dialog")) {
        const value = if (button) |known| known.getAttribute("value") else null;
        const dismiss = types.Dismiss{ .tab_id = visit.tab_id, .node_id = form.id, .return_value = value };
        try visit.send(.dismiss, mock_host.encodeDismiss(visit.host.allocator, &dismiss));
        return false;
    }
    submission.is_post = std.ascii.eqlIgnoreCase(method, "post");
    submission.format = form_data.Format.read(attributes.get("formenctype", "enctype")) orelse .urlencoded;

    const page_url = visit.tab.page.address();
    const action = attributes.get("formaction", "action");
    var url = try addresses.resolveOnPage(arena, if (action.len > 0) action else page_url, page_url) orelse {
        try visit.sendError(form, "The form was not sent, because its address is not valid.", .{});
        return false;
    };
    const is_web = std.mem.eql(u8, url.scheme, "https") or std.mem.eql(u8, url.scheme, "http");
    if (std.mem.eql(u8, url.scheme, "mailto")) {
        try writeMail(submission, &url);
        submission.destination = .outside;
    } else if (!is_web) {
        const scheme, const rest = control_values.shorten(url.scheme);
        try visit.sendError(form, "The form was not sent, because it can only go to https:, http: and mailto:, and not to {s}{s}:.", .{ scheme, rest });
        return false;
    } else if (submission.is_post) {
        const page = try addresses.resolveOnPage(arena, page_url, page_url);
        const is_local = page != null and std.mem.eql(u8, page.?.scheme, "http") and page.?.isOnThisComputer();
        if (std.mem.eql(u8, url.scheme, "http") and !is_local) {
            try visit.sendError(form, "The form was not sent, because everybody on the way could read it. The address needs https:.", .{});
            return false;
        }
    } else {
        url.query = try form_data.writeURLEncoded(arena, submission.entries.items, submission.encoding);
    }
    submission.url = try url.write(arena);
    if (submission.url.len > MAX_URL_BYTES) {
        try visit.sendError(form, "The form was not sent, because its address is too long. With method=\"post\", the data does not go into the address.", .{});
        return false;
    }
    submission.replaces_page = std.mem.eql(u8, submission.url, page_url);

    if (is_web) {
        // The data of a `post` goes to another website, too, and its answer decides.
        if (!submission.is_post and !visit.host.isOwnLocked(submission.url)) submission.destination = .outside;
        const target = attributes.get("formtarget", "target");
        if (submission.destination == .tab and !isThisTab(target)) {
            if (submission.is_post or submission.hasSecret()) {
                const reason = if (submission.is_post) "only a form with method=\"get\" can" else "nobody else should see its password";
                const name, const rest = control_values.shorten(target);
                try visit.sendError(form, "The answer opens in this window, and not in \"{s}{s}\", because {s}.", .{ name, rest, reason });
            } else submission.destination = .new_window;
        }
    }

    const planned = &visit.tab.planned;
    try planned.ensureUnusedCapacity(visit.host.allocator, 1);
    for (planned.items, 0..) |earlier, i| if (earlier.form_id == submission.form_id) {
        planned.orderedRemove(i).destroy();
        break;
    };
    planned.appendAssumeCapacity(submission);
    return true;
}

/// The button can have each attribute of the form, too. Then that one counts, also if it is empty.
const Attributes = struct {
    form: *const Node,
    button: ?*const Node,

    fn get(self: Attributes, of_button: []const u8, of_form: []const u8) []const u8 {
        if (self.button) |button| if (button.getAttribute(of_button)) |value| return value;
        return self.form.getAttribute(of_form) orelse "";
    }
};

fn isThisTab(target: []const u8) bool {
    if (target.len == 0) return true;
    return for ([_][]const u8{ "_self", "_parent", "_top" }) |name| {
        if (std.ascii.eqlIgnoreCase(target, name)) break true;
    } else false;
}

/// "Mail with headers" and "Mail as body" of HTML
fn writeMail(submission: *Submission, url: *addresses.Url) Allocator.Error!void {
    const arena = submission.arena.allocator();
    const entries = submission.entries.items;
    if (!submission.is_post) {
        const headers = try form_data.writeURLEncoded(arena, entries, submission.encoding);
        url.query = try std.mem.replaceOwned(u8, arena, headers, "+", "%20");
        return;
    }
    var out: std.ArrayList(u8) = .empty;
    if (url.query) |query| if (query.len > 0) try out.print(arena, "{s}&", .{query});
    try out.appendSlice(arena, "body=");
    if (submission.format == .plain) {
        for (try form_data.writePlain(arena, entries, .utf_8)) |byte| {
            const is_plain = byte > ' ' and byte < 0x7F and std.mem.indexOfScalar(u8, "\"#<>?`{}%&", byte) == null;
            if (is_plain) try out.append(arena, byte) else try out.print(arena, "%{X:0>2}", .{byte});
        }
    } else {
        try out.appendSlice(arena, try form_data.writeURLEncoded(arena, entries, submission.encoding));
    }
    url.query = out.items;
}

/// Sends what the scripts of the page have planned. A later form ends the navigation of an earlier one before it has begun.
pub fn sendPlanned(host: *MockHost, tab_id: TabID) Allocator.Error!void {
    var planned: std.ArrayList(*Submission) = .empty;
    defer planned.deinit(host.allocator);
    {
        var visit = Visit.begin(host, tab_id) orelse return;
        defer visit.end();
        std.mem.swap(std.ArrayList(*Submission), &planned, &visit.tab.planned);
    }
    defer for (planned.items) |submission| submission.destroy();
    while (planned.items.len > 0) {
        const submission = planned.orderedRemove(0);
        const is_replaced = submission.destination == .tab and for (planned.items) |later| {
            if (later.destination == .tab) break true;
        } else false;
        if (is_replaced) {
            submission.destroy();
        } else switch (submission.destination) {
            .tab => try send(host, tab_id, submission),
            .new_window, .outside => {
                defer submission.destroy();
                host.openOutside(tab_id, submission.url, if (submission.destination == .outside) .browser else .new_window);
            },
        }
    }
}

/// Takes over `submission`. If there are files in it, the client reads them first.
pub fn send(host: *MockHost, tab_id: TabID, submission: *Submission) Allocator.Error!void {
    const upload = blk: {
        errdefer submission.destroy();
        const upload = try host.allocator.create(Upload);
        upload.* = .{ .submission = submission };
        break :blk upload;
    };
    try upload.goOn(host, tab_id);
}

/// A form whose files the client reads, one part after the other
pub const Upload = struct {
    submission: *Submission,
    /// The entry with the file that is being read
    index: usize = 0,
    content: std.ArrayList(u8) = .empty,
    /// The size of all files that have been read
    total: u64 = 0,
    /// The call that the client has to answer
    call_id: u64 = 0,

    pub fn destroy(self: *Upload, allocator: Allocator) void {
        self.submission.destroy();
        allocator.destroy(self);
    }

    /// Asks for the next part, or sends the form if there is none. The tab or the next page takes over this upload.
    fn goOn(self: *Upload, host: *MockHost, tab_id: TabID) Allocator.Error!void {
        const submission = self.submission;
        const reads_files = submission.is_post and submission.format == .multipart;
        while (reads_files and self.index < submission.entries.items.len) : (self.index += 1) {
            const value = &submission.entries.items[self.index].value;
            if (value.* != .file or value.file.id.len == 0) continue;
            const file = &value.file;
            if (self.content.items.len == file.size) {
                file.content = self.content.items;
                self.content = .empty;
                self.total += file.size;
                continue;
            }
            if (self.total +| file.size > MAX_BODY_BYTES) return self.fail(host, tab_id, TOO_LARGE);
            var visit = Visit.begin(host, tab_id) orelse return self.destroy(host.allocator);
            defer visit.end();
            errdefer self.destroy(host.allocator);
            try self.ask(&visit, file.*);
            host.cancelUploadLocked(tab_id, visit.tab, &visit.should_drain);
            visit.tab.upload = self;
            return;
        }
        const request = blk: {
            errdefer self.destroy(host.allocator);
            break :blk try self.write(host.allocator);
        };
        defer request.release();
        if (request.content.body.len > MAX_BODY_BYTES) return self.fail(host, tab_id, TOO_LARGE);
        const replaces_page = submission.replaces_page;
        self.destroy(host.allocator);
        host.openForm(tab_id, request, replaces_page);
    }

    const TOO_LARGE = "The data of the form is too large for this engine.";

    fn ask(self: *Upload, visit: *Visit, file: form_data.File) Allocator.Error!void {
        const arena = visit.arena.allocator();
        const offset = self.content.items.len;
        const argument = try std.json.Stringify.valueAlloc(arena, .{
            .id = file.id,
            .offset = offset,
            .length = @min(file.size - offset, MAX_BYTES_FOR_EACH_READ),
        }, .{});
        self.call_id = visit.host.nextRequestIDLocked();
        const page_url = visit.tab.page.document.url;
        const call = types.Call{
            .id = self.call_id,
            .tab_id = visit.tab_id,
            .node_id = self.submission.form_id,
            .origin = try mock_host.originOf(arena, page_url),
            .url = page_url,
            .target = "fyre.files",
            .method = "read",
            .argument_json = argument,
        };
        try visit.tab.pending_requests.put(visit.host.allocator, .{ .kind = .call, .id = call.id }, {});
        try visit.send(.call, mock_host.encodeCall(visit.host.allocator, &call));
    }

    /// Takes the answer to `call_id`. The tab does not have this upload any more.
    pub fn receive(self: *Upload, host: *MockHost, tab_id: TabID, response: *const types.CallResponse) Allocator.Error!void {
        const file = self.submission.entries.items[self.index].value.file;
        const left = file.size - self.content.items.len;
        const is_right = response.* == .bytes and response.bytes.len > 0 and response.bytes.len <= @min(left, MAX_BYTES_FOR_EACH_READ);
        if (!is_right) return self.fail(host, tab_id, "A file of the form cannot be read any more.");
        self.content.ensureTotalCapacityPrecise(self.submission.arena.allocator(), @intCast(file.size)) catch |err| {
            self.destroy(host.allocator);
            return err;
        };
        self.content.appendSliceAssumeCapacity(response.bytes);
        try self.goOn(host, tab_id);
    }

    /// Nothing has been sent, so `retry` can read the files again.
    fn fail(self: *Upload, host: *MockHost, tab_id: TabID, message: []const u8) void {
        const submission = self.submission;
        host.allocator.destroy(self);
        for (submission.entries.items) |*entry| if (entry.value == .file) {
            entry.value.file.content = "";
        };
        host.failForm(tab_id, submission, message);
    }

    /// The request with the data. The caller releases it.
    fn write(self: *Upload, allocator: Allocator) Allocator.Error!*requests.Request {
        const submission = self.submission;
        const arena = submission.arena.allocator();
        var secrets: std.ArrayList([]const u8) = .empty;
        for (submission.entries.items) |entry| {
            if (!entry.is_secret or entry.value != .text or entry.value.text.len == 0) continue;
            try secrets.append(arena, entry.value.text);
            try secrets.append(arena, try form_data.urlEncoded(arena, entry.value.text, submission.encoding));
        }
        var content = requests.Request.Content{
            .url = submission.url,
            .secrets = secrets.items,
            .has_secret_query = !submission.is_post and submission.hasSecret(),
        };
        if (submission.is_post) {
            content.method = .post;
            content.content_type = submission.format.mediaType();
            content.body = switch (submission.format) {
                .urlencoded => try form_data.writeURLEncoded(arena, submission.entries.items, submission.encoding),
                .plain => try form_data.writePlain(arena, submission.entries.items, submission.encoding),
                .multipart => blk: {
                    const parts = try form_data.writeMultipart(arena, submission.entries.items, submission.encoding, clock.now());
                    content.content_type = try std.fmt.allocPrint(arena, "multipart/form-data; boundary={s}", .{parts.boundary});
                    break :blk parts.body;
                },
            };
        }
        return requests.Request.create(allocator, content);
    }
};

// ============================================================================
// Checking the Values
// ============================================================================

pub const Scope = union(enum) { form: NodeID, control: NodeID };

/// Each wrong control hears `invalid`. If no script cancels that, the client can tell the user what is wrong with it. Returns
/// whether all values are right.
pub fn check(host: *MockHost, tab_id: TabID, scope: Scope, how: enum { silently, and_tell_the_user }) Allocator.Error!bool {
    var wrong: std.ArrayList(NodeID) = .empty;
    defer wrong.deinit(host.allocator);
    {
        var visit = Visit.begin(host, tab_id) orelse return true;
        defer visit.end();
        const page = visit.page();
        var one: [1]forms.Member = undefined;
        const members: []const forms.Member = switch (scope) {
            .form => |id| try page.membersOf(id),
            .control => |id| blk: {
                one[0] = try page.memberOf(visit.find(id) orelse return true) orelse return true;
                break :blk &one;
            },
        };
        for (members) |member| {
            const result = try visit.check(member) orelse continue;
            if (result.first() != null) try wrong.append(host.allocator, member.node.id);
        }
    }
    if (wrong.items.len == 0) return true;

    var unhandled: usize = 0;
    for (wrong.items) |id| {
        if (host.fireEvent(tab_id, &.{ .name = "invalid", .node_id = id })) continue;
        wrong.items[unhandled] = id;
        unhandled += 1;
    }
    if (how == .and_tell_the_user) try tell(host, tab_id, wrong.items[0..unhandled]);
    return false;
}

/// Tells the client about these controls, after all that the page has changed in the meantime.
fn tell(host: *MockHost, tab_id: TabID, controls: []const NodeID) Allocator.Error!void {
    var visit = Visit.begin(host, tab_id) orelse return;
    defer visit.end();
    const arena = visit.arena.allocator();
    const page = visit.page();
    var wrong: std.ArrayList(types.InvalidControl) = .empty;
    const reported = &visit.tab.page.reported_controls;
    reported.clearRetainingCapacity();
    for (controls) |id| {
        const member = try page.memberOf(visit.find(id) orelse continue) orelse continue;
        const result = try visit.check(member) orelse continue;
        // A script has corrected it.
        if (result.first() == null) continue;
        try wrong.append(arena, .{ .node_id = id, .message = try visit.describe(member, &result) });
        if (reported.items.len < MAX_REPORTED) try reported.append(host.allocator, id);
    }
    if (wrong.items.len == 0) return;
    const message = types.InvalidControls{ .tab_id = tab_id, .controls = wrong.items };
    try visit.send(.invalid_controls, mock_host.encodeInvalidControls(host.allocator, &message));
}

/// The page or a script has changed something. If a control that the client knows as wrong is right now, the message on the
/// screen goes. Call it with the lock of the host.
pub fn withdrawMessageLocked(host: *MockHost, tab_id: TabID, tab: *TabState, should_drain: *bool) Allocator.Error!void {
    const reported = &tab.page.reported_controls;
    if (reported.items.len == 0) return;
    host.patterns.refill();
    var visit = Visit{ .host = host, .tab_id = tab_id, .tab = tab, .arena = .init(host.allocator) };
    defer visit.arena.deinit();
    const page = visit.page();
    for (reported.items) |id| {
        // Its message has gone with it.
        const member = try page.memberOf(visit.find(id) orelse continue) orelse continue;
        if (try visit.check(member)) |result| if (result.first() != null) continue;
        reported.clearRetainingCapacity();
        try visit.send(.invalid_controls, mock_host.encodeInvalidControls(host.allocator, &.{ .tab_id = tab_id }));
        if (visit.should_drain) should_drain.* = true;
        return;
    }
}

// ============================================================================
// Reset
// ============================================================================

pub fn reset(host: *MockHost, tab_id: TabID, form_id: NodeID) Allocator.Error!void {
    if (!try start(host, tab_id, form_id, .is_resetting)) return;
    const is_canceled = host.fireEvent(tab_id, &.{ .name = "reset", .node_id = form_id });
    if (!finish(host, tab_id, form_id, .is_resetting) or is_canceled) return;
    {
        var visit = Visit.begin(host, tab_id) orelse return;
        defer visit.end();
        const page = visit.page();
        for (try page.membersOf(form_id)) |member| {
            try visit.tab.page.tree.resetControl(host.allocator, page.elements, member.node.id);
        }
    }
    host.sendTouchedControls(tab_id);
}

// ============================================================================
// Files
// ============================================================================

/// What the client says about a file (client-spec 8.2)
pub const FileRecord = struct { id: []const u8, name: []const u8, type: []const u8 = "", size: u64 };

/// The event of a modifier with which the user has chosen files, or has taken all of them away (client-spec 8.2). Returns
/// true if they are the value of a file field now.
pub fn takeFiles(host: *MockHost, tab_id: TabID, node_id: NodeID, detail_json: []const u8) Allocator.Error!bool {
    const Detail = struct { files: []const FileRecord, text: []const []const u8 = &.{}, success: bool = true };
    const detail = std.json.parseFromSlice(Detail, host.allocator, detail_json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer detail.deinit();
    const files = detail.value.files;
    if (!detail.value.success or (files.len == 0 and detail.value.text.len > 0)) return false;
    return setFiles(host, tab_id, node_id, files, .user);
}

/// The property `files`. A script can set it, too.
pub fn setFilesFromJSON(host: *MockHost, tab_id: TabID, node_id: NodeID, files_json: []const u8) Allocator.Error!bool {
    const files = std.json.parseFromSlice([]const FileRecord, host.allocator, files_json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer files.deinit();
    return setFiles(host, tab_id, node_id, files.value, .script);
}

fn setFiles(host: *MockHost, tab_id: TabID, node_id: NodeID, records: []const FileRecord, author: enum { user, script }) Allocator.Error!bool {
    {
        var visit = Visit.begin(host, tab_id) orelse return false;
        defer visit.end();
        const page = visit.page();
        const node = visit.find(node_id) orelse return false;
        if (try page.kindOf(node) != .file or try page.formOf(node) == null) return false;

        const extras = try node.getExtras(host.allocator);
        extras.setFiles(host.allocator, try copyRecords(host.allocator, records));
        if (author == .user) {
            node.has_user_validity = true;
            // The client takes its message away by itself.
            const reported = &visit.tab.page.reported_controls;
            if (std.mem.indexOfScalar(NodeID, reported.items, node_id)) |i| _ = reported.orderedRemove(i);
        }
        try withdrawMessageLocked(host, tab_id, visit.tab, &visit.should_drain);
    }
    host.updateValidityStyles(tab_id);
    return true;
}

fn copyRecords(allocator: Allocator, records: []const FileRecord) Allocator.Error![]const form_data.File {
    const files = try allocator.alloc(form_data.File, records.len);
    @memset(files, .{});
    errdefer forms.freeFiles(allocator, files);
    for (records, files) |record, *file| {
        file.id = try allocator.dupe(u8, record.id);
        file.name = try allocator.dupe(u8, record.name);
        // As with `File` in a browser, a type with any other sign counts as none. So it cannot add a header to the data.
        const is_printable = for (record.type) |sign| {
            if (sign < ' ' or sign > '~') break false;
        } else true;
        if (is_printable) file.media_type = try allocator.dupe(u8, record.type);
        file.size = record.size;
    }
    return files;
}

// ============================================================================
// Tests
// ============================================================================

/// An app with one tab, a server and a client. The scripts of its page are functions of a test. Everybody writes down what
/// they get: the server a request, the page an event, and the client a message, which starts with `>`.
const TestApp = struct {
    host: *MockHost,
    tab_id: TabID = 0,
    log: std.ArrayList(u8) = .empty,
    /// What the server answers next. After the last one, it always answers with a short page.
    answers: []const types.RouteResponse = &.{},
    /// What a script does with an event. If it returns true, it cancels the event.
    script: ?*const fn (app: *TestApp, event: *const types.PageEvent) bool = null,
    is_page_listening: bool = false,
    /// What a script does when it hears this event for the first time
    on: []const u8 = "",
    then: ?*const fn (app: *TestApp) void = null,
    /// The last dialog or call that waits for the client
    question: u64 = 0,
    edits: u64 = 0,

    const allocator = std.testing.allocator;
    const origin = "https://app.example";
    const texts = [_]types.KeyValue{ .{ .key = "valueMissing", .value = "Empty" }, .{ .key = "typeMismatch.email", .value = "No email" } };

    /// `page` is what the server sends for `/`.
    fn open(page: []const u8) !*TestApp {
        const app = try allocator.create(TestApp);
        app.* = .{ .host = MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = onMessage, .ctx = app } }) catch |err| {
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
        app.answers = &.{.{ .body = page }};
        app.tab_id = try host.createTab(origin ++ "/", null);
        try app.expectLog("GET https://app.example/ \n> page https://app.example/\n");
        return app;
    }

    fn close(self: *TestApp) void {
        self.host.destroy();
        self.log.deinit(allocator);
        allocator.destroy(self);
    }

    fn own(self: *TestApp, sites: []const []const u8) !void {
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

    fn onRequest(ctx: ?*anyopaque, gpa: Allocator, request_wire: []const u8) Allocator.Error!?[]u8 {
        const self: *TestApp = @ptrCast(@alignCast(ctx.?));
        var dec = wire.Decoder.init(request_wire);
        var request = dec.readRouteRequest(gpa) catch return null;
        defer request.deinit(gpa);
        self.write("{s} {s} {s}", .{ request.method, request.url, request.body });
        if (self.answers.len == 0) return try mock_host.encodeRouteResponse(gpa, &.{ .body = "<Text>Done</Text>" });
        defer self.answers = self.answers[1..];
        return try mock_host.encodeRouteResponse(gpa, &self.answers[0]);
    }

    fn onEvent(ctx: ?*anyopaque, _: TabID, event_wire: []const u8) bool {
        const self: *TestApp = @ptrCast(@alignCast(ctx.?));
        var dec = wire.Decoder.init(event_wire);
        var event = dec.readPageEvent(allocator) catch return false;
        defer event.deinit(allocator);
        if (self.is_page_listening) {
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
            .navigation => self.write("> page {s}", .{(try dec.readNavigationEvent(arena)).url}),
            .navigation_failure => {
                const failure = try dec.readNavigationFailure(arena);
                self.write("> failure {?d} {s}: {s}", .{ failure.status_code, failure.url, failure.message });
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
                self.write("> open {s} in the {s}", .{ open_url.url, @tagName(open_url.target) });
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
            else => {},
        }
    }

    /// What has been written since the last time
    fn expectLog(self: *TestApp, expected: []const u8) !void {
        defer self.log.clearRetainingCapacity();
        try std.testing.expectEqualStrings(expected, self.log.items);
    }

    // ------------------------------------------------------------------------
    // What a test does
    // ------------------------------------------------------------------------

    fn find(self: *TestApp, name: []const u8) *Node {
        var nodes = self.host.tabs.getPtr(self.tab_id).?.page.tree.nodes.valueIterator();
        return while (nodes.next()) |node| {
            if (std.mem.eql(u8, node.getAttribute("id") orelse continue, name)) break node;
        } else std.debug.panic("no element with the id {s}", .{name});
    }

    fn nameOf(self: *TestApp, node_id: NodeID) []const u8 {
        const tab = self.host.tabs.getPtr(self.tab_id) orelse return "nobody";
        const node = tab.page.tree.nodes.getPtr(node_id) orelse return "nobody";
        return node.getAttribute("id") orelse node.tag_name;
    }

    fn send(self: *TestApp, event: types.InputEvent) void {
        self.host.dispatchInput(self.tab_id, &event, null);
    }

    fn press(self: *TestApp, name: []const u8) void {
        self.send(.{ .activate = self.find(name).id });
    }

    fn typeInto(self: *TestApp, name: []const u8, text: []const u8, is_final: bool) void {
        self.edits += 1;
        self.send(.{ .edit_control = .{ .node_id = self.find(name).id, .state = .{ .text = .{ .value = text } }, .edit_revision = self.edits, .is_final = is_final } });
    }

    fn pressKey(self: *TestApp, name: []const u8, key: []const u8, is_down: bool) void {
        self.send(.{ .key = .{ .node_id = self.find(name).id, .key = key, .code = key, .is_down = is_down, .modifiers = 0 } });
    }

    fn hear(self: *TestApp, name: []const u8, event: []const u8, detail: ?[]const u8) void {
        self.send(.{ .custom_event = .{ .node_id = self.find(name).id, .name = event, .detail_json = detail, .is_from_user = true } });
    }

    fn answerQuestion(self: *TestApp, is_accepted: bool) void {
        self.host.respondDialog(self.question, &.{ .accepted = is_accepted }, null);
    }

    fn answerCall(self: *TestApp, response: types.CallResponse) !void {
        var enc = wire.Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeCallResponse(&response);
        self.host.respondCallWire(self.question, enc.buf.items);
    }

    /// Runs a method of a script and compares what it returns.
    fn expectRun(self: *TestApp, expected: []const u8, name: []const u8, method: page_scripts.Name, arguments: []const []const u8) !void {
        var answer = try page_scripts.run(self.host, self.tab_id, self.find(name).id, method, arguments);
        defer answer.deinit(allocator);
        try std.testing.expectEqualStrings(expected, if (answer == .value) answer.value else answer.@"error".name);
    }

    fn run(self: *TestApp, name: []const u8, method: page_scripts.Name) void {
        var answer = page_scripts.run(self.host, self.tab_id, self.find(name).id, method, &.{}) catch return;
        answer.deinit(allocator);
    }

    /// The page changes something.
    fn change(self: *TestApp, ops: []const types.RenderOp) !void {
        _ = try self.host.emitOpsSlice(self.tab_id, ops, null, null, false);
    }

    fn expectText(self: *TestApp, name: []const u8, text: []const u8) !void {
        try std.testing.expectEqualStrings(text, self.find(name).control_state.text.value);
    }
};

const order_page = "<WebForm id=\"form\" method=\"post\" action=\"/send\"><TextField id=\"name\" name=\"name\" value=\"Ada\"/>" ++
    "<Button id=\"buy\" type=\"submit\"/></WebForm>";

test "a page is shown whatever its status is, and other answers change nothing or are a failure" {
    const app = try TestApp.open(order_page);
    defer app.close();
    const sent = "POST https://app.example/send name=Ada\n";
    for ([_]struct { []const u8, []const types.RouteResponse }{
        .{ "", &.{.{ .status = 204 }} },
        .{ "", &.{.{ .status = 205, .body = "<Text/>" }} },
        .{ "> failure 500 https://app.example/send: The answer has no VML page: https://app.example/send\n", &.{.{ .status = 500 }} },
        .{ "> failure 200 https://app.example/send: The answer has no VML page: https://app.example/send\n", &.{.{ .content_type = "text/html", .body = "<p>" }} },
        .{ "> failure 302 https://app.example/send: The answer redirects to an address that is not valid: https://app.example/send\n", &.{.{ .status = 302, .location = "https://[" }} },
        .{ "> open https://bank.example/ in the browser\n", &.{.{ .status = 303, .location = "https://bank.example/" }} },
        // Each time with the same form
        .{ "> page https://app.example/send\n", &.{.{ .status = 422, .body = order_page }} },
        .{ "GET https://app.example/done?id=5 \n> page https://app.example/done?id=5\n", &.{ .{ .status = 303, .location = "/done?id=5" }, .{ .status = 404, .body = order_page } } },
        .{ "POST https://app.example/next name=Ada\nGET https://app.example/done \n> page https://app.example/done\n", &.{ .{ .status = 307, .location = "/next" }, .{ .status = 301, .location = "/done" }, .{ .body = order_page } } },
    }) |case| {
        app.answers = case[1];
        app.press("buy");
        errdefer std.debug.print("after {s}", .{case[0]});
        const expected = try std.mem.concat(std.testing.allocator, u8, &.{ sent, case[0] });
        defer std.testing.allocator.free(expected);
        try app.expectLog(expected);
    }

    // A server can send the engine around in circles.
    const again = types.RouteResponse{ .status = 308, .location = "/send" };
    app.answers = &([_]types.RouteResponse{again} ** 30);
    app.press("buy");
    try std.testing.expectEqual(30 - 1 - 20, app.answers.len);
    try std.testing.expect(std.mem.endsWith(u8, app.log.items, "> failure null https://app.example/send: Too many redirects, the last one to https://app.example/send\n"));
}

test "the data of a form is never sent twice without asking" {
    const app = try TestApp.open(order_page);
    defer app.close();
    const sent = "POST https://app.example/send name=Ada\n> page https://app.example/send\n";
    const question = "> question send_again from https://app.example\n";
    const failure = "> failure null https://app.example/send: The form was not sent again.\n";
    const back = "> page https://app.example/\n";
    app.press("buy");
    try app.expectLog(sent);

    // Reloading asks, but only once.
    app.host.reload(app.tab_id);
    app.host.reload(app.tab_id);
    try app.expectLog(question);
    app.answerQuestion(false);
    app.answerQuestion(true);
    try app.expectLog("");
    app.host.reload(app.tab_id);
    app.answerQuestion(true);
    try app.expectLog(question ++ sent);

    // The engine still has both pages.
    app.host.goHistory(app.tab_id, -1);
    app.host.goHistory(app.tab_id, 1);
    try app.expectLog(back ++ "> page https://app.example/send\n");

    // After ten minutes it has not.
    app.host.goHistory(app.tab_id, -1);
    app.host.advanceClock(11 * std.time.ms_per_min);
    app.host.goHistory(app.tab_id, 1);
    try app.expectLog(back ++ question);
    app.answerQuestion(false);
    try app.expectLog(failure);
    // The client tries it by itself when the network is back. That never asks.
    app.host.retry(app.tab_id, false);
    try app.expectLog("");
    app.host.retry(app.tab_id, true);
    app.answerQuestion(false);
    try app.expectLog(question ++ failure);
    app.host.retry(app.tab_id, true);
    app.answerQuestion(true);
    try app.expectLog(question ++ sent);

    // The question belongs to the page that the user has left.
    app.host.reload(app.tab_id);
    app.host.goHistory(app.tab_id, -1);
    try app.expectLog(question ++ "> forget the dialog\n" ++ back);
    app.answerQuestion(true);
    try app.expectLog("");
}

test "a form that has failed goes out again only if the user wants it" {
    const app = try TestApp.open(order_page);
    defer app.close();
    try app.host.registerFailingRoute("/send", 503, "Busy", false);
    app.press("buy");
    try app.expectLog("> failure 503 https://app.example/send: Busy\n");
    app.host.retry(app.tab_id, false);
    try app.expectLog("");
    app.host.retry(app.tab_id, true);
    try app.expectLog("> question send_again from https://app.example\n");
    app.answerQuestion(false);
    try app.expectLog("");
    try app.host.registerDynamicRoute("/send", .{ .zig = .{ .func = TestApp.onRequest, .ctx = app } }, false);
    app.host.retry(app.tab_id, true);
    app.answerQuestion(true);
    try app.expectLog("> question send_again from https://app.example\nPOST https://app.example/send name=Ada\n> page https://app.example/send\n");
    // Now nothing has failed any more, so this is a reload.
    app.host.retry(app.tab_id, false);
    try app.expectLog("");
}

test "another website gets the data, but it cannot show anything" {
    const app = try TestApp.open("<WebForm id=\"form\" method=\"post\" action=\"https://pay.example/send\"><TextField name=\"a\" value=\"1\"/><Button id=\"pay\" type=\"submit\"/>" ++
        "<Button id=\"look\" type=\"submit\" formmethod=\"get\"/><Button id=\"new\" type=\"submit\" formaction=\"/next\" formmethod=\"get\" formtarget=\"help\"/></WebForm>");
    defer app.close();
    const sent = "POST https://pay.example/send a=1\n";
    for ([_]struct { []const u8, []const types.RouteResponse }{
        .{ "> console: The answer of another website is not shown: https://pay.example/send\n", &.{.{ .body = "<Text/>" }} },
        .{ "> console: The answer of another website is not shown: https://pay.example/send\n", &.{.{ .status = 500 }} },
        .{ "", &.{.{ .status = 204 }} },
        .{ "> open https://pay.example/thanks in the browser\n", &.{.{ .status = 303, .location = "/thanks" }} },
        .{ "POST https://bank.example/send a=1\n> console: The answer of another website is not shown: https://bank.example/send\n", &.{ .{ .status = 307, .location = "https://bank.example/send" }, .{ .body = "<Text/>" } } },
    }) |case| {
        app.answers = case[1];
        app.press("pay");
        const expected = try std.mem.concat(std.testing.allocator, u8, &.{ sent, case[0] });
        defer std.testing.allocator.free(expected);
        try app.expectLog(expected);
    }
    app.press("look");
    app.press("new");
    try app.expectLog("> open https://pay.example/send?a=1 in the browser\n> open https://app.example/next?a=1 in the new_window\n");
    app.answers = &.{.{ .status = 303, .location = "https://app.example/done" }};
    app.press("pay");
    try app.expectLog(sent ++ "GET https://app.example/done \n> page https://app.example/done\n");
}

test "a password is only in the request" {
    const app = try TestApp.open("<WebForm id=\"form\" action=\"/send\"><SecureField id=\"pin\" name=\"pin\" value=\"tea &amp; milk\"/><Button id=\"go\" type=\"submit\"/>" ++
        "<Button id=\"new\" type=\"submit\" formtarget=\"_blank\"/><Button id=\"http\" type=\"submit\" formmethod=\"post\" formaction=\"http://app.example/\"/></WebForm>");
    defer app.close();
    app.press("http");
    try app.expectLog("> console: <WebForm id=\"form\">: The form was not sent, because everybody on the way could read it. The address needs https:.\n");
    app.press("new");
    try app.expectLog("> console: <WebForm id=\"form\">: The answer opens in this window, and not in \"_blank\", because nobody else should see its password.\n" ++
        "GET https://app.example/send?pin=tea+%26+milk \n> page https://app.example/send\n");

    // The history, a reload and the failures know the address, but do not show it.
    app.host.reload(app.tab_id);
    try app.expectLog("GET https://app.example/send?pin=tea+%26+milk \n> page https://app.example/send\n");
    try app.host.registerFailingRoute("/send", 500, "Broken", false);
    app.host.reload(app.tab_id);
    try app.expectLog("> failure 500 https://app.example/send: Broken\n");
    app.host.goHistory(app.tab_id, -1);
    app.press("go");
    try app.expectLog("> page https://app.example/\n> failure 500 https://app.example/send: Broken\n");
    // The server can put it into the next address, too.
    try app.host.registerDynamicRoute("/send", .{ .zig = .{ .func = TestApp.onRequest, .ctx = app } }, false);
    app.answers = &.{ .{ .status = 302, .location = "/next?was=tea%20&%20milk" }, .{ .status = 302, .location = "/next?was=tea%20%26%20milk#top" } };
    app.press("go");
    try app.expectLog("GET https://app.example/send?pin=tea+%26+milk \nGET https://app.example/next?was=tea%20&%20milk \n" ++
        "GET https://app.example/next?was=tea%20%26%20milk#top \n> page https://app.example/next#top\n");
    for (std.enums.values(mock_host.QueryKind)) |kind| {
        const answer = try app.host.query(std.testing.allocator, kind, app.tab_id);
        defer std.testing.allocator.free(answer);
        for ([_][]const u8{ "tea &", "tea+", "tea%20" }) |secret| try std.testing.expect(std.mem.indexOf(u8, answer, secret) == null);
    }
}

const files_page = "<WebForm id=\"form\" method=\"post\" enctype=\"multipart/form-data\" action=\"/send\"><Button id=\"photos\" name=\"photos\" style=\"fileImporter(isPresented: false)\"/>" ++
    "<Button id=\"go\" type=\"submit\"/></WebForm>";
const read_a = "> call fyre.files.read {\"id\":\"a\",\"offset\":0,\"length\":3}\n";

test "the client reads the files of a form, one part after the other" {
    const allocator = std.testing.allocator;
    const app = try TestApp.open(files_page);
    defer app.close();
    app.hear("photos", "change", "{\"files\": [{\"id\": \"a\", \"name\": \"a.txt\", \"type\": \"text/plain\", \"size\": 3}, {\"id\": \"b\", \"name\": \"b.bin\", \"size\": 1048578}]}");
    try app.expectRun("[{\"id\":\"a\",\"name\":\"a.txt\",\"type\":\"text/plain\",\"size\":3},{\"id\":\"b\",\"name\":\"b.bin\",\"type\":\"\",\"size\":1048578}]", "photos", .files, &.{});
    app.press("go");
    try app.expectLog(read_a);
    const first = app.question;
    try app.answerCall(.{ .bytes = "abc" });
    try app.expectLog("> call fyre.files.read {\"id\":\"b\",\"offset\":0,\"length\":1048576}\n");
    // A second answer to the same call counts for nothing.
    const second = app.question;
    app.question = first;
    try app.answerCall(.{ .bytes = "abc" });
    app.question = second;
    const part = "x" ** (1024 * 1024);
    try app.answerCall(.{ .bytes = part });
    try app.expectLog("> call fyre.files.read {\"id\":\"b\",\"offset\":1048576,\"length\":2}\n");
    try app.answerCall(.{ .bytes = "yz" });

    const rest = app.log.items["POST https://app.example/send --".len..];
    const boundary = rest[0..std.mem.indexOfScalar(u8, rest, '\r').?];
    const expected = try std.fmt.allocPrint(allocator, "POST https://app.example/send --{0s}\r\nContent-Disposition: form-data; name=\"photos\"; filename=\"a.txt\"\r\nContent-Type: text/plain\r\n\r\nabc\r\n" ++
        "--{0s}\r\nContent-Disposition: form-data; name=\"photos\"; filename=\"b.bin\"\r\nContent-Type: application/octet-stream\r\n\r\n{1s}yz\r\n--{0s}--\r\n\n" ++
        "> page https://app.example/send\n", .{ boundary, part });
    defer allocator.free(expected);
    try std.testing.expect(std.mem.eql(u8, expected, app.log.items));
}

test "nothing is sent if a file of the form is gone" {
    const app = try TestApp.open(files_page);
    defer app.close();
    app.hear("photos", "change", "{\"files\": [{\"id\": \"a\", \"name\": \"a.txt\", \"size\": 3}]}");
    for ([_]types.CallResponse{
        .{ .@"error" = .{ .name = "NotFoundError", .message = "It is gone." } },
        .{ .value = "null" },
        .{ .bytes = "" },
        .{ .bytes = "abcd" },
    }) |answer| {
        app.press("go");
        try app.answerCall(answer);
        try app.expectLog(read_a ++ "> failure null https://app.example/send: A file of the form cannot be read any more.\n");
    }
    // Nothing has been sent yet, so the engine does not ask the user.
    app.host.retry(app.tab_id, false);
    try app.expectLog("");
    app.host.retry(app.tab_id, true);
    try app.answerCall(.{ .bytes = "ab" });
    try app.expectLog(read_a ++ "> call fyre.files.read {\"id\":\"a\",\"offset\":2,\"length\":1}\n");

    // A new navigation ends the one before it.
    app.press("go");
    try app.expectLog(read_a ++ "> forget the call\n");
    app.answers = &.{.{ .status = 204 }};
    app.host.navigate(app.tab_id, "https://app.example/next");
    try app.expectLog("> forget the call\nGET https://app.example/next \n");
    try app.answerCall(.{ .bytes = "abc" });
    try app.expectLog("");

    app.hear("photos", "change", "{\"files\": [{\"id\": \"a\", \"name\": \"a\", \"size\": 1}, {\"id\": \"b\", \"name\": \"b\", \"size\": 18446744073709551615}]}");
    app.press("go");
    try app.answerCall(.{ .bytes = "a" });
    try app.expectLog("> call fyre.files.read {\"id\":\"a\",\"offset\":0,\"length\":1}\n> failure null https://app.example/send: The data of the form is too large for this engine.\n");
    // The files go with a reset, and an event without files changes nothing.
    app.run("form", .reset);
    app.hear("photos", "change", "{\"files\": [], \"text\": [\"A\"]}");
    app.hear("photos", "change", "{\"files\": [{\"id\": \"a\", \"name\": \"a\", \"size\": 1}], \"success\": false}");
    app.hear("photos", "change", "{\"files\": [{\"id\": \"a\", \"name\": \"a\", \"size\": -1}]}");
    try app.expectRun("[]", "photos", .files, &.{});
    // A script can choose any words for the type, but no line breaks.
    try app.expectRun("null", "photos", .files, &.{"[{\"id\": \"a\", \"name\": \"a\", \"type\": \"text/plain\\r\\nX: 1\", \"size\": 1}]"});
    try app.expectRun("[{\"id\":\"a\",\"name\":\"a\",\"type\":\"\",\"size\":1}]", "photos", .files, &.{});
}

test "the Return key sends a form once, on the screen and on a keyboard" {
    const app = try TestApp.open(order_page);
    defer app.close();
    app.is_page_listening = true;
    app.answers = &([_]types.RouteResponse{.{ .status = 204 }} ** 3);
    const sent = "POST https://app.example/send name=Ada\n";
    // On the screen, the client only says that the user has pressed it.
    app.hear("name", "submit", null);
    try app.expectLog("keydown name\nclick buy\nsubmit form by buy\nformdata form\nkeyup name\n" ++ sent);
    app.pressKey("name", "Enter", true);
    app.hear("name", "submit", null);
    app.pressKey("name", "Enter", false);
    try app.expectLog("keydown name\nclick buy\nsubmit form by buy\nformdata form\n" ++ sent ++ "keyup name\n");

    app.script = struct {
        fn cancelKey(_: *TestApp, event: *const types.PageEvent) bool {
            return std.mem.eql(u8, event.name, "keydown");
        }
    }.cancelKey;
    app.hear("name", "submit", null);
    app.pressKey("name", "Enter", true);
    app.hear("name", "submit", null);
    try app.expectLog("keydown name\nkeyup name\nkeydown name\n");
    app.script = null;
    app.hear("name", "submit", null);
    try app.expectLog("keydown name\nclick buy\nsubmit form by buy\nformdata form\nkeyup name\n" ++ sent);
}

test "the selectors follow what the user and the scripts do" {
    const app = try TestApp.open("<vml><head><style>:user-invalid { red(); } :invalid { pale(); } WebForm:valid > Button { bright(); }</style></head><body>" ++
        "<WebForm id=\"form\" action=\"/send\"><TextField id=\"name\" required=\"true\"/><TextField id=\"mail\" type=\"email\"/><Button id=\"go\" type=\"submit\"/></WebForm></body></vml>");
    defer app.close();
    const Look = struct { form: []const u8, name: []const u8, mail: []const u8, go: []const u8 = "" };
    const expectLook = struct {
        fn run(self: *TestApp, look: Look) !void {
            inline for (@typeInfo(Look).@"struct".fields) |field| {
                errdefer std.debug.print("{s}\n", .{field.name});
                const styles = try std.mem.join(std.testing.allocator, " ", self.find(field.name).resolved_style_statements orelse &.{});
                defer std.testing.allocator.free(styles);
                try std.testing.expectEqualStrings(@field(look, field.name), styles);
            }
        }
    }.run;
    try expectLook(app, .{ .form = "pale()", .name = "pale()", .mail = "" });
    app.typeInto("mail", "nobody", false);
    try expectLook(app, .{ .form = "pale()", .name = "pale()", .mail = "pale()" });
    app.typeInto("mail", "nobody", true);
    try expectLook(app, .{ .form = "pale()", .name = "pale()", .mail = "red() pale()" });
    app.press("go");
    try app.expectLog("> wrong name: Empty\n> wrong mail: No email\n");
    try expectLook(app, .{ .form = "pale()", .name = "red() pale()", .mail = "red() pale()" });
    app.typeInto("mail", "", false);
    app.typeInto("name", "Ada", false);
    try expectLook(app, .{ .form = "", .name = "", .mail = "", .go = "bright()" });

    try app.expectRun("null", "name", .setCustomValidity, &.{"Taken"});
    try expectLook(app, .{ .form = "pale()", .name = "red() pale()", .mail = "" });
    try app.expectRun("\"Taken\"", "name", .validationMessage, &.{});
    app.run("form", .reset);
    try expectLook(app, .{ .form = "pale()", .name = "pale()", .mail = "" });
    try app.expectRun("null", "name", .setCustomValidity, &.{""});
    try app.expectRun("\"Empty\"", "name", .validationMessage, &.{});
    // A control can go to another form, and out of the page.
    try app.change(&.{.{ .set_attribute = .{ .node_id = app.find("name").id, .name = "form", .value = "nowhere" } }});
    try expectLook(app, .{ .form = "", .name = "pale()", .mail = "", .go = "bright()" });
    try app.change(&.{.{ .remove_attribute = .{ .node_id = app.find("name").id, .name = "form" } }});
    try expectLook(app, .{ .form = "pale()", .name = "pale()", .mail = "" });
    try app.change(&.{.{ .set_attribute = .{ .node_id = app.find("name").id, .name = "disabled", .value = "true" } }});
    try expectLook(app, .{ .form = "", .name = "", .mail = "", .go = "bright()" });
}

test "the message on the screen stays while the value is wrong" {
    const app = try TestApp.open("<WebForm id=\"form\"><TextField id=\"code\" pattern=\"[0-9]+\" value=\"none\"/><TextField id=\"city\"/></WebForm>");
    defer app.close();
    try app.expectRun("false", "form", .reportValidity, &.{});
    try app.expectLog("> wrong code: patternMismatch\n");
    app.typeInto("city", "Rome", false);
    try app.expectLog("");

    // The checks before have needed all their time. This one gets its own.
    var should_drain = false;
    {
        app.host.mutex.lock();
        defer app.host.mutex.unlock();
        app.host.patterns.steps = 1;
        try withdrawMessageLocked(app.host, app.tab_id, app.host.tabs.getPtr(app.tab_id).?, &should_drain);
    }
    if (should_drain) app.host.drainDeliveriesLoop();
    try app.expectLog("");
}

test "the message on the screen goes when a script corrects the value" {
    const app = try TestApp.open("<WebForm id=\"form\"><TextField id=\"name\" required=\"true\"/><TextField id=\"city\" required=\"true\"/><Text id=\"text\">A</Text></WebForm>");
    defer app.close();
    try app.expectRun("false", "form", .checkValidity, &.{});
    try app.expectLog("");
    try app.expectRun("false", "form", .reportValidity, &.{});
    try app.expectLog("> wrong name: Empty\n> wrong city: Empty\n");
    // The client takes the message away by itself when the user types.
    app.typeInto("name", "A", false);
    try app.expectLog("");
    try app.expectRun("null", "city", .value, &.{"B"});
    try app.expectLog("> nothing is wrong\n");
    try app.expectRun("null", "city", .value, &.{""});
    try app.expectRun("false", "city", .reportValidity, &.{});
    try app.change(&.{.{ .remove_attribute = .{ .node_id = app.find("city").id, .name = "required" } }});
    try app.expectLog("> wrong city: Empty\n> nothing is wrong\n");
    try app.expectRun("true", "form", .reportValidity, &.{});
    // Neither the user nor the engine can check a text.
    try app.expectRun("true", "text", .reportValidity, &.{});
    try app.expectRun("null", "text", .willValidate, &.{});
    try app.expectLog("");
}

test "a control with autocomplete=\"off\" starts anew when the user comes back" {
    const app = try TestApp.open("<VStack><WebForm id=\"form\" autocomplete=\"OFF\"><TextField id=\"a\" value=\"1\"/><TextField id=\"b\" value=\"1\" autocomplete=\"name\"/>" ++
        "<TextField id=\"c\" value=\"1\" hidden=\"true\"/></WebForm><TextField id=\"d\" value=\"1\" form=\"form\"/><TextField id=\"e\" value=\"1\"/><TextField id=\"f\" value=\"1\" autocomplete=\" Off\"/></VStack>");
    defer app.close();
    const fields = [_]struct { []const u8, []const u8 }{ .{ "a", "1" }, .{ "b", "2" }, .{ "c", "2" }, .{ "d", "1" }, .{ "e", "2" }, .{ "f", "1" } };
    for (fields) |field| app.typeInto(field[0], "2", true);
    app.host.navigate(app.tab_id, "https://app.example/next");
    app.host.goHistory(app.tab_id, -1);
    for (fields) |field| {
        errdefer std.debug.print("{s}\n", .{field[0]});
        try app.expectText(field[0], field[1]);
    }
}

test "a script can do anything while a form is on its way" {
    const Scripts = struct {
        fn requestSubmit(app: *TestApp) void {
            app.run("form", .requestSubmit);
        }
        fn submit(app: *TestApp) void {
            app.run("form", .submit);
        }
        fn click(app: *TestApp) void {
            app.run("buy", .click);
        }
        fn reset(app: *TestApp) void {
            app.run("form", .reset);
        }
        fn remove(app: *TestApp) void {
            app.change(&.{.{ .remove_node = app.find(if (std.mem.eql(u8, app.on, "click")) "buy" else "form").id }}) catch {};
        }
        fn navigate(app: *TestApp) void {
            app.host.navigate(app.tab_id, "https://app.example/next");
        }
        fn leaveAndComeBack(app: *TestApp) void {
            navigate(app);
            app.host.goHistory(app.tab_id, -1);
        }
        fn close(app: *TestApp) void {
            app.host.closeTab(app.tab_id);
        }
    };
    const clicked = "click buy\n";
    const submit_event = clicked ++ "submit form by buy\n";
    const formdata = submit_event ++ "formdata form\n";
    const sent = "POST https://app.example/send name=Ada\n";
    const next = "GET https://app.example/next \n> page https://app.example/next\n";
    for ([_]struct { []const u8, *const fn (*TestApp) void, []const u8 }{
        // While the form is being sent, it cannot be sent again. But a `submit()` counts until the data is collected.
        .{ "submit", Scripts.requestSubmit, formdata ++ sent },
        .{ "formdata", Scripts.requestSubmit, formdata ++ sent },
        .{ "formdata", Scripts.submit, formdata ++ sent },
        .{ "submit", Scripts.submit, submit_event ++ "formdata form\nformdata form\n" ++ sent },
        .{ "submit", Scripts.reset, submit_event ++ "reset form\nformdata form\n" ++ sent },
        .{ "click", Scripts.click, clicked ++ formdata ++ "submit form by buy\nformdata form\n" ++ sent },
        .{ "click", Scripts.remove, clicked },
        .{ "submit", Scripts.remove, submit_event },
        .{ "formdata", Scripts.remove, formdata },
        .{ "click", Scripts.navigate, clicked ++ next },
        .{ "submit", Scripts.navigate, submit_event ++ next },
        .{ "formdata", Scripts.navigate, formdata ++ next },
        .{ "submit", Scripts.leaveAndComeBack, submit_event ++ next ++ "> page https://app.example/\n" },
        .{ "formdata", Scripts.leaveAndComeBack, formdata ++ next ++ "> page https://app.example/\n" },
        .{ "click", Scripts.close, clicked },
        .{ "submit", Scripts.close, submit_event },
        .{ "formdata", Scripts.close, formdata },
    }) |case| {
        const app = try TestApp.open(order_page);
        defer app.close();
        app.is_page_listening = true;
        app.on, app.then = .{ case[0], case[1] };
        app.answers = &.{ .{ .body = "<Text/>" }, .{ .status = 204 } };
        if (std.mem.endsWith(u8, case[2], sent)) app.answers = app.answers[1..];
        app.press("buy");
        errdefer std.debug.print("during {s}, expected:\n{s}", .{ case[0], case[2] });
        try app.expectLog(case[2]);
    }
}

test "what a form has sent stays in the history, but not forever" {
    const app = try TestApp.open(order_page);
    defer app.close();
    app.answers = &.{.{ .body = "<WebForm method=\"post\" action=\"/next\"><Button id=\"more\" type=\"submit\" name=\"a\" value=\"12345\"/></WebForm>" }};
    app.press("buy");
    app.press("more");
    try app.expectLog("POST https://app.example/send name=Ada\n> page https://app.example/send\nPOST https://app.example/next a=12345\n> page https://app.example/next\n");
    app.host.tabs.getPtr(app.tab_id).?.limitSentData(std.testing.allocator, 10);
    app.host.advanceClock(11 * std.time.ms_per_min);
    app.host.goHistory(app.tab_id, -1);
    try app.expectLog("GET https://app.example/send \n> page https://app.example/send\n");
    app.host.advanceClock(11 * std.time.ms_per_min);
    app.host.goHistory(app.tab_id, 1);
    try app.expectLog("> question send_again from https://app.example\n");
}

test "a tab that has no page yet asks for its first address again" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.answers = &.{ .{ .status = 302, .location = "https://bank.example/" }, .{ .status = 204 } };
    const tab_id = try app.host.createTab("https://app.example/next", null);
    app.host.retry(tab_id, true);
    app.host.retry(tab_id, false);
    try app.expectLog("GET https://app.example/next \n> open https://bank.example/ in the browser\nGET https://app.example/next \nGET https://app.example/next \n> page https://app.example/next\n");
}

test "forms survive running out of memory" {
    const Steps = struct {
        // The first node is the document.
        const field: NodeID = 3;
        const file: NodeID = 4;
        const button: NodeID = 5;

        fn load(host: *MockHost, tab_id: TabID) void {
            host.registerDialectManifest(&.{
                .dialect = "swiftui",
                .elements = @constCast(&[_]types.ElementDefinitionSpec{
                    .{ .tag_name = "WebForm", .form_role = .form },
                    .{ .tag_name = "SecureField", .form_role = .control, .control_state_schema = .text, .value_attributes = &.{"value"}, .value_is_secret = true },
                    .{ .tag_name = "Button", .form_role = .button },
                }),
                .file_modifiers = &.{"fileImporter"},
            }) catch return;
            host.registerRoute("/send", "<Text/>", false) catch return;
            _ = host.loadVML(tab_id, "https://app.example/", "<vml><head><style>:user-invalid{a()}</style></head><body><WebForm method=\"post\" enctype=\"multipart/form-data\" action=\"/send\">" ++
                "<SecureField name=\"a\" required=\"true\" pattern=\"b+\"/><Text name=\"f\" style=\"fileImporter(1)\"/><Button type=\"submit\"/></WebForm></body></vml>", false) catch return;
        }

        fn sendWrongValue(host: *MockHost, tab_id: TabID) void {
            host.dispatchInput(tab_id, &.{ .activate = button }, null);
        }

        fn correctValue(host: *MockHost, tab_id: TabID) void {
            host.dispatchInput(tab_id, &.{ .edit_control = .{ .node_id = field, .state = .{ .text = .{ .value = "bb" } }, .edit_revision = 1, .is_final = true } }, null);
            host.dispatchInput(tab_id, &.{ .custom_event = .{ .node_id = file, .name = "change", .detail_json = "{\"files\":[{\"id\":\"1\",\"name\":\"n\",\"size\":1}]}" } }, null);
        }

        fn send(host: *MockHost, tab_id: TabID) void {
            host.dispatchInput(tab_id, &.{ .custom_event = .{ .node_id = field, .name = "submit", .detail_json = null } }, null);
            // Tag 2 for bytes, their length, and one byte
            host.respondCallWire(host.last_request_id, "\x02\x01\x00\x00\x00x");
        }

        fn sendAgain(host: *MockHost, tab_id: TabID) void {
            host.reload(tab_id);
            host.respondDialog(host.last_request_id, &.{ .accepted = true }, null);
            host.goHistory(tab_id, -1);
        }
    };
    const steps = [_]*const fn (*MockHost, TabID) void{ Steps.load, Steps.sendWrongValue, Steps.correctValue, Steps.send, Steps.sendAgain };
    for (steps, 0..) |step, i| try mock_host.expectSurvivesOutOfMemoryAfter(steps[0..i], step);
}
