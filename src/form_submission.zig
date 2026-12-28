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
const content_policy = @import("content_policy.zig");
const forms = @import("forms.zig");
const requests = @import("requests.zig");
const clock = @import("clock.zig");
const TextEncoding = @import("text_encodings.zig").TextEncoding;
const leaving = @import("leaving.zig");
const links = @import("links.zig");
const navigations = @import("navigations.zig");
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
        /// Another website. The system opens it in a browser.
        browser,
        mail,
    } = .tab,
    /// The name of the new window. Null for `_blank`.
    window_name: ?[]const u8 = null,
    /// The answer takes the place of the page in the history, because the page passes the user on, or has the same address.
    replaces_page: bool = false,
    cause: mock_host.Cause = .{},
    /// If the server of the page says where its forms can go
    sender: ?requests.Request.Sender = null,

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

    /// How the client shows the answer
    pub fn hint(self: *const Submission) types.PresentationHint {
        return if (self.replaces_page) .replace else self.cause.hint orelse .none;
    }

    fn hasSecret(self: *const Submission) bool {
        return for (self.entries.items) |entry| {
            if (entry.is_secret) break true;
        } else false;
    }
};

/// What a script has planned. It happens when all scripts of the page are done.
pub const Plan = union(enum) {
    form: *Submission,
    /// What `location.assign()` or `location.replace()` opens. The address belongs to the plan.
    address: struct { url: []const u8, replaces_page: bool, cause: mock_host.Cause },
    reload: mock_host.Cause,
    /// Through the history, to another page or to another entry of the same one
    step: leaving.Step,

    pub fn destroy(self: Plan, allocator: Allocator) void {
        switch (self) {
            .form => |submission| submission.destroy(),
            .address => |address| allocator.free(address.url),
            .reload, .step => {},
        }
    }

    /// Whether it leads this tab to another page, and is no step. In a browser, it also does so if the page is on another website.
    pub fn leadsElsewhere(self: Plan) bool {
        return switch (self) {
            .form => |submission| submission.destination == .tab or submission.destination == .browser,
            .address, .reload => true,
            .step => false,
        };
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

    /// What the server of the page says about its forms (`content_policy.zig`)
    fn policy(self: *const Visit) []const u8 {
        return if (self.tab.page.request) |request| request.content.policy else "";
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
        if (!form_checks.isChecked(checkedControl(member), member.node.attributes)) return null;
        return try self.findMistakes(member);
    }

    /// Also those of a control that takes no part in the checks
    pub fn findMistakes(self: *Visit, member: forms.Member) Allocator.Error!form_checks.Result {
        const result = try form_checks.check(self.arena.allocator(), checkedControl(member), member.node.attributes, &self.host.patterns);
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
    pub fn sendError(self: *Visit, node: *const Node, comptime format: []const u8, values: anytype) Allocator.Error!void {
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
        .is_typed = node.is_typed,
        .has_files = if (node.extras) |extras| extras.files.len > 0 else false,
        .custom_error = if (node.extras) |extras| extras.errorMessage() else "",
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

/// The Return key or a `MouseEvent` of a script clicks an element. If no listener cancels that, a button sends or resets its form,
/// a link leads to its address, and a toggle switches. When the user switches one, there is no `click`. Returns false if a listener has canceled it.
pub fn click(host: *MockHost, tab_id: TabID, node_id: NodeID) Allocator.Error!bool {
    var was_checked: ?bool = null;
    {
        var visit = Visit.begin(host, tab_id) orelse return true;
        defer visit.end();
        const page = visit.page();
        const node = visit.find(node_id) orelse return true;
        if (node.control_state == .checked and try page.kindOf(node) == .checkbox) {
            // As in a browser, the listeners see the new value already.
            was_checked = node.control_state.checked;
            try visit.tab.page.tree.setChecked(host.allocator, page.elements, node_id, !was_checked.?);
        }
    }
    const link = try links.begin(host, tab_id, node_id);
    defer if (link) |known| known.deinit(host.allocator);
    const is_canceled = host.fireEvent(tab_id, &.{ .name = "click", .node_id = node_id });
    if (was_checked) |old_value| {
        if (is_canceled) {
            var visit = Visit.begin(host, tab_id) orelse return false;
            defer visit.end();
            try visit.tab.page.tree.setChecked(host.allocator, visit.page().elements, node_id, old_value);
        }
        host.sendTouchedControls(tab_id);
        if (!is_canceled) for ([_][]const u8{ "input", "change" }) |name| {
            _ = host.fireEvent(tab_id, &.{ .name = name, .node_id = node_id });
        };
    } else if (!is_canceled) {
        if (link) |known| try links.follow(host, tab_id, node_id, known, .script) else try activate(host, tab_id, node_id);
    }
    return !is_canceled;
}

/// `click()` of a script. It does nothing on a disabled element, and during the event of another one.
pub fn clickByScript(host: *MockHost, tab_id: TabID, node_id: NodeID) Allocator.Error!void {
    {
        var visit = Visit.begin(host, tab_id) orelse return;
        defer visit.end();
        if (visit.page().isDisabled(visit.find(node_id) orelse return)) return;
    }
    if (!try start(host, tab_id, node_id, .is_clicking)) return;
    defer _ = finish(host, tab_id, node_id, .is_clicking);
    _ = try click(host, tab_id, node_id);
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
/// hears `submit` from the field itself. On a TV, this key is the way out of a field, so there the user presses the button.
fn submitImplicitly(host: *MockHost, tab_id: TabID, control_id: NodeID) Allocator.Error!void {
    const next: union(enum) { nothing, field, button: NodeID, form: NodeID } = blk: {
        var visit = Visit.begin(host, tab_id) orelse return;
        defer visit.end();
        const page = visit.page();
        const node = visit.find(control_id) orelse return;
        const form_id = try page.formOf(node) orelse break :blk .field;
        if (control_values.TextKind.of(page.specOf(node).?, node.attributes) == .multiline) break :blk .nothing;
        const is_tv = std.mem.eql(u8, visit.tab.profile.getParam("input") orelse "", "focus");
        var field_count: usize = 0;
        for (try page.membersOf(form_id)) |member| {
            if (member.kind == .submit) break :blk if (member.is_disabled or is_tv) .nothing else .{ .button = member.node.id };
            if (member.countsForReturn()) field_count += 1;
        }
        break :blk if (field_count > 1) .nothing else .{ .form = form_id };
    };
    switch (next) {
        .nothing => {},
        .field => _ = host.fireEvent(tab_id, &.{ .name = "submit", .node_id = control_id }),
        .button => |id| _ = try click(host, tab_id, id),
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
    const is_allowed = blk: {
        var visit = Visit.begin(host, tab_id) orelse return;
        defer visit.end();
        const form = visit.find(form_id) orelse return;
        const is_allowed = !content_policy.forbidsForms(visit.policy());
        // After `submit()`, the page still hears `formdata`, as in Chrome and WebKit.
        if (!is_allowed and how == .with_checks) return visit.sendError(form, NO_FORMS, .{});
        break :blk is_allowed;
    };
    if (how == .with_checks) {
        if (!try start(host, tab_id, form_id, .is_sending)) return;
        rememberSubmitter(host, tab_id, form_id, submitter);
    }
    defer if (how == .with_checks) rememberSubmitter(host, tab_id, form_id, null);
    if (how == .with_checks) {
        const goes_on = announce(host, tab_id, form_id, submitter);
        const is_there = finish(host, tab_id, form_id, .is_sending);
        if (!try goes_on or !is_there) return;
    }
    if (is_allowed and try dismiss(host, tab_id, form_id, submitter)) return;
    const submission = try collect(host, tab_id, form_id, submitter) orelse return;
    var visit = Visit.begin(host, tab_id) orelse return submission.destroy();
    defer visit.end();
    if (!(plan(&visit, submission, submitter) catch |err| {
        submission.destroy();
        return err;
    })) submission.destroy();
}

const NO_FORMS = "The form was not sent, because the server allows no forms on this page (sandbox in Content-Security-Policy).";

/// With `method="dialog"`, a form sends nothing. It only closes what is around it, and the page hears no `formdata`, as in Chrome and
/// WebKit. Returns false for every other form.
fn dismiss(host: *MockHost, tab_id: TabID, form_id: NodeID, submitter: ?NodeID) Allocator.Error!bool {
    var visit = Visit.begin(host, tab_id) orelse return false;
    defer visit.end();
    const attributes = Attributes.of(&visit, form_id, submitter) orelse return false;
    if (!std.ascii.eqlIgnoreCase(attributes.get("formmethod", "method"), "dialog")) return false;
    // Without a button, every browser gives the page an empty text.
    const value = if (attributes.button) |button| button.getAttribute("value") else "";
    const message = types.Dismiss{ .tab_id = tab_id, .node_id = form_id, .return_value = value };
    try visit.send(.dismiss, mock_host.encodeDismiss(host.allocator, &message));
    return true;
}

/// A script can take the button out of the page before the form knows where it goes. So the page keeps it until then.
fn rememberSubmitter(host: *MockHost, tab_id: TabID, form_id: NodeID, submitter: ?NodeID) void {
    var visit = Visit.begin(host, tab_id) orelse return;
    defer visit.end();
    const all = &visit.tab.page.tree.running;
    const running = all.getPtr(form_id) orelse return;
    running.forgetSubmitter(host.allocator);
    running.submitter = submitter;
    if (running.isIdle()) _ = all.remove(form_id);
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
    const attributes = Attributes.of(visit, submission.form_id, submitter) orelse return false;
    const form = attributes.form;
    if (content_policy.forbidsForms(visit.policy())) {
        try visit.sendError(form, NO_FORMS, .{});
        return false;
    }
    submission.is_post = std.ascii.eqlIgnoreCase(attributes.get("formmethod", "method"), "post");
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
        submission.destination = .mail;
    } else if (!is_web) {
        const scheme, const rest = control_values.shorten(url.scheme);
        try visit.sendError(form, "The form was not sent, because it can only go to https:, http: and mailto:, and not to {s}{s}:.", .{ scheme, rest });
        return false;
    } else if (url.credentials.len > 0) {
        try visit.sendError(form, "The form was not sent, because its address has a user name or a password.", .{});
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
    if (visit.policy().len > 0) {
        const page = try addresses.resolveOnPage(arena, page_url, page_url) orelse return false;
        if (try content_policy.findRefusal(arena, visit.policy(), .form, page, url, false)) |refusal| {
            try visit.sendError(form, "The form was not sent, because the server of the page does not allow its address ({s}).", .{try refusal.describe(arena)});
            return false;
        }
        submission.sender = .{ .url = try arena.dupe(u8, page_url), .policy = try arena.dupe(u8, visit.policy()) };
    }
    submission.url = try url.write(arena);
    if (submission.url.len > MAX_URL_BYTES) {
        try visit.sendError(form, "The form was not sent, because its address is too long. With method=\"post\", the data does not go into the address.", .{});
        return false;
    }
    submission.cause = visit.host.causeOfPageLocked(visit.tab);
    submission.cause.source = submitter;
    submission.cause.hint = .none;
    submission.replaces_page = passesUserOn(&visit.tab.page, submission.cause);

    if (is_web) {
        // The data of a `post` goes to another website, too, and its answer decides.
        if (!submission.is_post and !visit.host.isOwnLocked(submission.url)) submission.destination = .browser;
        const target = attributes.get("formtarget", "target");
        if (submission.destination == .tab and !isThisTab(target)) {
            if (submission.is_post or submission.hasSecret()) {
                const reason = if (submission.is_post) "only a form with method=\"get\" can" else "nobody else should see its password";
                const name, const rest = control_values.shorten(target);
                try visit.sendError(form, "The answer opens in this window, and not in \"{s}{s}\", because {s}.", .{ name, rest, reason });
            } else {
                submission.destination = .new_window;
                if (!std.ascii.eqlIgnoreCase(target, "_blank")) submission.window_name = try arena.dupe(u8, target);
            }
        }
    }

    const planned = &visit.tab.planned;
    try planned.ensureUnusedCapacity(visit.host.allocator, 1);
    for (planned.items, 0..) |earlier, i| if (earlier == .form and earlier.form.form_id == submission.form_id) {
        planned.orderedRemove(i).destroy(visit.host.allocator);
        break;
    };
    planned.appendAssumeCapacity(.{ .form = submission });
    return true;
}

/// A script or a link opens an address (HTML, 7.2.4). This waits for the end of the scripts, as a form does. Only another place on
/// the same page comes at once. `link` is null for a script. Its address takes the place of a page that still loads, unless the user
/// has just tapped. A link always makes a new entry, as in every browser.
pub fn planAddress(host: *MockHost, tab_id: TabID, url: []const u8, replaces: enum { if_same, always }, link: ?mock_host.Cause) Allocator.Error!void {
    const allocator = host.allocator;
    const next = blk: {
        var visit = Visit.begin(host, tab_id) orelse return;
        defer visit.end();
        const arena = visit.arena.allocator();
        const page = &visit.tab.page;
        const cause = link orelse host.causeOfPageLocked(visit.tab);
        const page_url = if (visit.tab.currentEntry() == null) "" else page.address();
        // The address of the page can change before the scripts are done.
        const full = if (mock_host.isRelative(url)) try addresses.resolve(arena, url, page_url) else null;
        const next = Plan{ .address = .{
            .url = try allocator.dupe(u8, if (full) |found| try found.write(arena) else url),
            .replaces_page = replaces == .always or (link == null and passesUserOn(page, cause)),
            .cause = cause,
        } };
        errdefer next.destroy(allocator);
        switch (try mock_host.compareAddresses(arena, next.address.url, page_url)) {
            .same_page, .same_place => break :blk next,
            .another, .same => return visit.tab.planned.append(allocator, next),
        }
    };
    defer next.destroy(allocator);
    try host.follow(tab_id, next.address.url, if (next.address.replaces_page) .always else .if_same, next.address.cause);
}

/// Whether a script leads away from a page that has not loaded completely. Then "back" does not lead to this page, unless the user has
/// just done something there.
fn passesUserOn(page: *const mock_host.Page, cause: mock_host.Cause) bool {
    return page.is_loading and (cause.tap == null or !page.is_touched);
}

/// A script goes through the history, or loads the page again with a `delta` of 0. Both wait for the end of the scripts. But the step
/// counts from where the page is now.
pub fn planStep(host: *MockHost, tab_id: TabID, delta: i64) Allocator.Error!void {
    var visit = Visit.begin(host, tab_id) orelse return;
    defer visit.end();
    const cause = host.causeOfPageLocked(visit.tab);
    const next: Plan = if (delta == 0) .{ .reload = cause } else .{ .step = visit.tab.countStep(delta, cause) orelse return };
    try visit.tab.planned.append(host.allocator, next);
}

/// The button can have each attribute of the form, too. Then that one counts, also if it is empty.
const Attributes = struct {
    form: *const Node,
    button: ?*const Node,

    /// Null if the form is gone
    fn of(visit: *Visit, form_id: NodeID, submitter: ?NodeID) ?Attributes {
        const button: ?*const Node = if (submitter) |id| visit.find(id) orelse visit.tab.page.tree.findRemoved(id) else null;
        return .{ .form = visit.find(form_id) orelse return null, .button = button };
    }

    fn get(self: Attributes, of_button: []const u8, of_form: []const u8) []const u8 {
        if (self.button) |button| if (button.getAttribute(of_button)) |value| return value;
        return self.form.getAttribute(of_form) orelse "";
    }
};

/// Whether an answer or a page with this `target` comes into the same tab
pub fn isThisTab(target: []const u8) bool {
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
    const text = if (submission.format == .plain) try form_data.writePlain(arena, entries, .utf_8) else try form_data.writeURLEncoded(arena, entries, submission.encoding);
    // Every sign is encoded, as in all browsers. By the standard, a mail app would lose what comes after the first `&`.
    const encoded = try form_data.urlEncoded(arena, text, .utf_8);
    try out.print(arena, "body={s}", .{try std.mem.replaceOwned(u8, arena, encoded, "+", "%20")});
    url.query = out.items;
}

/// Takes the next one of all plans: first what opens outside of this tab, then each step through the history, and at the end the last one
/// that leads this tab elsewhere. If a step comes together with something else, most browsers do what this does, and not what the
/// standard says.
pub fn takeNext(allocator: Allocator, tab: *TabState) ?Plan {
    const planned = &tab.planned;
    for (planned.items, 0..) |one, i| if (one == .form and !one.leadsElsewhere()) return planned.orderedRemove(i);
    var i: usize = 0;
    while (i < planned.items.len) {
        if (planned.items[i] != .step) {
            i += 1;
            continue;
        }
        const next = planned.orderedRemove(i);
        const place = tab.placeOf(next.step);
        const is_replaced = switch (place) {
            // A new entry has taken its place in the meantime.
            .nowhere => true,
            .this_page, .another_page => countsMore(planned.items[i..], place == .this_page),
        };
        if (is_replaced) continue;
        // If the page stays, a form still goes out. But what a script has opened before the step does not come any more.
        if (place == .this_page) forget(allocator, planned, i, .all_but_forms) else forget(allocator, planned, planned.items.len, .everything);
        tab.startStep(next.step);
        return next;
    }
    const last = planned.pop();
    forget(allocator, planned, planned.items.len, .everything);
    return last;
}

/// Whether the last one of these plans counts more than a step that comes before them: a reload, if the step stays on the page, and
/// otherwise a reload or an address right after a tap.
fn countsMore(later: []const Plan, is_within_page: bool) bool {
    var i = later.len;
    while (i > 0) {
        i -= 1;
        switch (later[i]) {
            .step => {},
            .form => return false,
            .address => |address| return !is_within_page and address.cause.tap != null,
            .reload => |cause| return is_within_page or cause.tap != null,
        }
    }
    return false;
}

/// Forgets the first plans. The steps through the history always stay.
pub fn forget(allocator: Allocator, planned: *std.ArrayList(Plan), count: usize, what: enum { everything, all_but_forms }) void {
    var i = count;
    while (i > 0) {
        i -= 1;
        const one = planned.items[i];
        if (one == .step or (one == .form and what == .all_but_forms)) continue;
        planned.orderedRemove(i).destroy(allocator);
    }
}

/// Does what a script has planned. Takes over `next`.
pub fn carryOut(host: *MockHost, tab_id: TabID, next: Plan) Allocator.Error!void {
    if (next == .form and next.form.destination == .tab) return send(host, tab_id, next.form);
    defer next.destroy(host.allocator);
    switch (next) {
        .form => |submission| {
            const target: types.OpenTarget = if (submission.destination == .new_window) .new_window else .browser;
            host.openOutside(tab_id, submission.url, target, submission.window_name, submission.cause.is_from_page);
        },
        .address => |address| try host.follow(tab_id, address.url, if (address.replaces_page) .always else .if_same, address.cause),
        .reload => |cause| host.reloadPage(tab_id, .ask, cause),
        .step => |step| host.takeCountedStep(tab_id, step),
    }
}

/// Takes over `submission`. With `post`, the user has to agree before the client reads its files and the data goes out, because nobody
/// can take that back later.
pub fn send(host: *MockHost, tab_id: TabID, submission: *Submission) Allocator.Error!void {
    const stays_on_page = blk: {
        var visit = Visit.begin(host, tab_id) orelse return submission.destroy();
        defer visit.end();
        const page = &visit.tab.page;
        page.awaitEntry(host.allocator, null);
        errdefer submission.destroy();
        const relation = try mock_host.compareAddresses(visit.arena.allocator(), submission.url, page.address());
        if (!submission.is_post and (relation == .same_page or relation == .same_place)) break :blk true;
        // After a `post`, every browser adds an entry instead, unlike the standard.
        if (relation == .same and !submission.is_post) submission.replaces_page = true;
        // A form that is tried again has its hint already.
        if (!submission.replaces_page) if (submission.cause.moment) |moment| {
            if (page.transitions.take(.{ .new = moment })) |hint| submission.cause.hint = hint;
        };
        break :blk false;
    };
    if (stays_on_page) {
        // Only the fragment is another one, or it asks for the same place again. The page stays, as after a link.
        defer submission.destroy();
        return host.follow(tab_id, submission.url, if (submission.replaces_page) .always else .if_same, submission.cause);
    }
    if (submission.is_post) return leaving.leave(host, tab_id, .{ .send = submission }, submission.cause.is_from_page);
    try readAndSend(host, tab_id, submission);
}

/// Nobody has to agree any more to the data of a `post`, and it has none in its address. If there are files in it, the client reads
/// them first.
pub fn readAndSend(host: *MockHost, tab_id: TabID, submission: *Submission) Allocator.Error!void {
    const upload = blk: {
        errdefer submission.destroy();
        const upload = try host.allocator.create(Upload);
        upload.* = .{ .submission = submission };
        break :blk upload;
    };
    if (submission.is_post) {
        const beginning = navigations.Beginning{ .request = null, .hint = submission.hint(), .cause = submission.cause };
        upload.navigation = navigations.begin(host, tab_id, submission.url, beginning) orelse return upload.destroy(host.allocator);
    }
    try upload.goOn(host, tab_id);
}

/// A form whose files the client reads, one part after the other
pub const Upload = struct {
    submission: *Submission,
    /// Null for a form with `get`, because its page has not agreed yet.
    navigation: ?u64 = null,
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
            if (!visit.tab.isUnderWay(self.navigation.?)) return self.destroy(host.allocator);
            errdefer self.destroy(host.allocator);
            try self.ask(&visit, file.*);
            visit.tab.upload = self;
            return;
        }
        const request = blk: {
            errdefer self.destroy(host.allocator);
            break :blk try self.write(host.allocator);
        };
        defer request.release();
        if (request.content.body.len > MAX_BODY_BYTES) return self.fail(host, tab_id, TOO_LARGE);
        const hint, const cause, const navigation = .{ submission.hint(), submission.cause, self.navigation };
        self.destroy(host.allocator);
        const number = navigation orelse return host.openPage(tab_id, request, hint, cause);
        host.show(tab_id, request, hint, .{ .push = .{ .navigation = number, .source = cause.source } }, cause);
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
        try visit.tab.page.pending_requests.put(visit.host.allocator, .{ .kind = .call, .id = call.id }, {});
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
        const submission, const navigation = .{ self.submission, self.navigation };
        host.allocator.destroy(self);
        for (submission.entries.items) |*entry| if (entry.value == .file) {
            entry.value.file.content = "";
        };
        host.failForm(tab_id, navigation, submission, message);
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
            .sender = submission.sender,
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

/// What a control says itself about its value, as with `setValidity()`. Without words, it takes that back.
pub fn setOwnValidity(host: *MockHost, tab_id: TabID, node_id: NodeID, message: []const u8) Allocator.Error!void {
    {
        var visit = Visit.begin(host, tab_id) orelse return;
        defer visit.end();
        const node = visit.find(node_id) orelse return;
        const spec = visit.page().specOf(node) orelse return;
        if (spec.formRoleOf(node.attributes) != .control) return;
        const extras = try node.getExtras(host.allocator);
        extras.setOwnError(host.allocator, try normalizeMessage(host.allocator, message));
        try withdrawMessageLocked(host, tab_id, visit.tab, &visit.should_drain);
    }
    host.updateValidityStyles(tab_id);
}

/// A message of a script or a control with the line breaks of HTML. The caller owns it.
pub fn normalizeMessage(allocator: Allocator, message: []const u8) Allocator.Error![]const u8 {
    const lines = try std.mem.replaceOwned(u8, allocator, message, "\r\n", "\n");
    std.mem.replaceScalar(u8, lines, '\r', '\n');
    return lines;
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
    // If some of them have failed, the others still count.
    if (files.len == 0 and (!detail.value.success or detail.value.text.len > 0)) return false;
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
        if (try page.kindOf(node) != .file) return false;
        // A modifier only makes a file field out of an element in a form.
        const is_control = if (page.specOf(node)) |spec| spec.formRoleOf(node.attributes) == .control else false;
        if (!is_control and try page.formOf(node) == null) return false;

        const extras = try node.getExtras(host.allocator);
        extras.setFiles(host.allocator, try copyRecords(host.allocator, records));
        try visit.tab.page.tree.readFiles(host.allocator, node, if (author == .user) .user else .script);
        if (author == .user) {
            node.has_user_validity = true;
            // The client takes its message away by itself.
            const reported = &visit.tab.page.reported_controls;
            if (std.mem.indexOfScalar(NodeID, reported.items, node_id)) |i| _ = reported.orderedRemove(i);
        }
        try withdrawMessageLocked(host, tab_id, visit.tab, &visit.should_drain);
    }
    host.sendTouchedControls(tab_id);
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

const TestApp = @import("test_app.zig").TestApp;
const page_scripts = @import("page_scripts.zig");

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
    // The client can have gone there already.
    try app.expectLog("> still the page https://app.example/\n");

    // This time, the server fails.
    try app.host.registerFailingRoute("/send", 503, "Busy", false);
    app.host.goHistory(app.tab_id, 1);
    app.answerQuestion(true);
    try app.expectLog(question ++ "> failure 503 https://app.example/send: Busy\n");
    try app.host.registerDynamicRoute("/send", .{ .zig = .{ .func = TestApp.onRequest, .ctx = app } }, false);
    // The client tries it by itself when the network is back. That never asks, and the page hears nothing of it.
    app.is_page_listening = true;
    app.host.retry(app.tab_id, false);
    try app.expectLog("");
    app.is_page_listening = false;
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
    try app.expectLog("> open https://pay.example/send?a=1 in the browser\n> open https://app.example/next?a=1 in the new_window help\n");
    app.answers = &.{.{ .status = 303, .location = "https://app.example/done" }};
    app.press("pay");
    try app.expectLog(sent ++ "GET https://app.example/done \n> page https://app.example/done\n");
}

test "nothing goes to an address with a user name or a password" {
    const app = try TestApp.open("<WebForm id=\"form\" action=\"https://bank.example@pay.example/send\"><TextField name=\"a\" value=\"1\"/>" ++
        "<Button id=\"get\" type=\"submit\"/><Button id=\"post\" type=\"submit\" formmethod=\"post\"/><Button id=\"own\" type=\"submit\" formaction=\"//:secret@app.example/send\"/>" ++
        "<Button id=\"right\" type=\"submit\" formaction=\"/send\" formmethod=\"post\"/></WebForm>");
    defer app.close();
    for ([_][]const u8{ "get", "post", "own" }) |button| {
        app.press(button);
        try app.expectLog("> console: <WebForm id=\"form\">: The form was not sent, because its address has a user name or a password.\n");
    }
    app.runOnWindow(.@"location.assign", &.{"//me@app.example/next"});
    app.runOnWindow(.@"location.replace", &.{"https://me:secret@app.example/next"});
    app.runOnWindow(.@"history.pushState", &.{"https://me@app.example/next"});
    const refused = "> console: Nothing opens, because the address has a user name or a password.\n";
    try app.expectLog(refused ++ refused);

    // The client refuses the address of another website itself. But it never hears where the data goes.
    app.runOnWindow(.@"location.assign", &.{"https://me@bank.example/"});
    try app.expectLog("> open https://me@bank.example/ in the browser\n");
    const failed = "The answer redirects to an address with a user name or a password: https://app.example/send\n";
    for ([_]struct { u16, []const u8, []const u8 }{
        .{ 303, "https://me@app.example/done", "> failure 303 https://app.example/send: " ++ failed },
        .{ 307, "https://me@pay.example/send", "> failure 307 https://app.example/send: " ++ failed },
        .{ 303, "https://me@pay.example/", "> open https://me@pay.example/ in the browser\n" },
    }) |case| {
        app.answers = &.{.{ .status = case[0], .location = case[1] }};
        app.press("right");
        const expected = try std.mem.concat(std.testing.allocator, u8, &.{ "POST https://app.example/send a=1\n", case[2] });
        defer std.testing.allocator.free(expected);
        try app.expectLog(expected);
    }
}

test "a form only goes where the server of its page allows it" {
    const allowed = [_]types.KeyValue{
        .{ .key = "content-security-policy", .value = "form-action 'self' https://pay.example/send" },
        .{ .key = "Content-Security-Policy", .value = "sandbox allow-forms; form-action *" },
    };
    const app = try TestApp.openWith(&allowed, "<WebForm id=\"form\" action=\"/send\" method=\"post\"><TextField name=\"a\" value=\"1\"/>" ++
        "<Button id=\"own\" type=\"submit\"/><Button id=\"pay\" type=\"submit\" formaction=\"https://pay.example/send\"/>" ++
        "<Button id=\"bank\" type=\"submit\" formaction=\"https://bank.example/send\"/><Button id=\"mail\" type=\"submit\" formaction=\"mailto:ada@app.example\"/></WebForm>");
    defer app.close();
    const refused = "> console: <WebForm id=\"form\">: The form was not sent, because the server of the page does not allow its address " ++
        "(form-action 'self' https://pay.example/send in Content-Security-Policy).\n";
    for ([_][]const u8{ "bank", "mail" }) |button| {
        app.press(button);
        try app.expectLog(refused);
    }
    // A redirect must not lead anywhere else, either. Its path does not count.
    const own, const pay = .{ "POST https://app.example/send a=1\n", "POST https://pay.example/send a=1\n" };
    for ([_]struct { []const u8, []const types.RouteResponse, []const u8 }{
        .{ "own", &.{.{ .status = 303, .location = "https://bank.example/" }}, own ++ "> failure 303 https://app.example/send: The answer redirects to an address that the page with the form does not allow: https://app.example/send\n" },
        .{ "pay", &.{.{ .status = 303, .location = "/thanks" }}, pay ++ "> open https://pay.example/thanks in the browser\n" },
        .{ "own", &.{ .{ .status = 307, .location = "/next" }, .{ .status = 204 } }, own ++ "POST https://app.example/next a=1\n" },
    }) |case| {
        app.answers = case[1];
        app.press(case[0]);
        try app.expectLog(case[2]);
    }

    // It belongs to the page, also with another address, and when the page is built again.
    app.runOnWindow(.@"history.pushState", &.{"/cart"});
    app.press("bank");
    try app.expectLog("> the same page is now https://app.example/cart\n" ++ refused);
    app.host.goHistory(app.tab_id, -1);
    app.go("/next");
    app.host.advanceClock(11 * std.time.ms_per_min);
    app.host.goHistory(app.tab_id, -1);
    app.press("bank");
    try app.expectLog("> still the page https://app.example/\nGET https://app.example/next \n> page https://app.example/next\n> page https://app.example/\n" ++ refused);
}

test "on a page in a sandbox, no form is sent" {
    const sandbox = [_]types.KeyValue{.{ .key = "Content-Security-Policy", .value = "sandbox allow-scripts" }};
    const app = try TestApp.openWith(&sandbox, "<WebForm id=\"form\" action=\"/send\"><TextField id=\"name\" required=\"true\"/><Button id=\"go\" type=\"submit\"/><Button id=\"undo\" type=\"reset\"/></WebForm>");
    defer app.close();
    app.is_page_listening = true;
    const refused = "> console: <WebForm id=\"form\">: The form was not sent, because the server allows no forms on this page (sandbox in Content-Security-Policy).\n";
    app.press("go");
    try app.expectLog("click go\n" ++ refused);
    app.run("form", .submit);
    app.run("form", .requestSubmit);
    try app.expectLog("formdata form\n" ++ refused ++ refused);
    app.press("undo");
    try app.expectLog("click undo\nreset form\n");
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

test "a control for files is a file field without a modifier" {
    const app = try TestApp.open("<VStack><WebForm id=\"form\" method=\"post\" enctype=\"multipart/form-data\" action=\"/send\">" ++
        "<PhotosPicker id=\"photo\" name=\"photo\" required=\"true\"/><Button id=\"go\" type=\"submit\"/></WebForm><PhotosPicker id=\"alone\"/></VStack>");
    defer app.close();
    app.is_page_listening = true;
    const chosen = "{\"files\": [{\"id\": \"a\", \"name\": \"a.png\", \"type\": \"image/png\", \"size\": 3}], \"success\": true}";
    const files = "[{\"id\":\"a\",\"name\":\"a.png\",\"type\":\"image/png\",\"size\":3}]";
    app.press("go");
    try app.expectLog("click go\ninvalid photo\n> wrong photo: valueMissing.files\n");
    for ([_][]const u8{ "photo", "alone" }) |name| {
        app.hear(name, "change", chosen);
        try app.expectRun(files, name, .files, &.{});
    }
    try app.expectLog("input photo\nchange photo\ninput alone\nchange alone\n");
    // It has no other value.
    app.typeInto("photo", "a.png", false);
    try std.testing.expectEqualStrings("a", app.find("photo").control_state.files[0]);
    app.press("go");
    try app.expectLog("click go\nsubmit form by go\nformdata form\nbeforeunload window\n" ++ read_a);
    app.run("form", .reset);
    try app.expectLog("reset form\n");
    try app.expectRun("[]", "photo", .files, &.{});
    try app.expectRun("\"valueMissing.files\"", "photo", .validationMessage, &.{});
}

const chosen_a = "{\"files\": [{\"id\": \"a\", \"name\": \"a\", \"size\": 1}]}";

test "the client hears which files a control for files has" {
    const app = try TestApp.open("<WebForm id=\"form\"><PhotosPicker id=\"photo\" name=\"photo\" value=\"x\"/><Button id=\"clear\" type=\"reset\"/>" ++
        "<Button id=\"other\" name=\"other\" style=\"fileImporter(isPresented: false)\"/></WebForm>");
    defer app.close();
    app.shows_files = true;
    // No attribute holds them.
    try app.setAttribute("photo", "value", "y");
    try std.testing.expectEqual(0, app.find("photo").control_state.files.len);
    try app.expectLog("");
    app.hear("photo", "change", chosen_a);
    try app.expectLog("> photo has a\n");
    try app.setAttribute("photo", "value", "z");
    try std.testing.expectEqualStrings("a", app.find("photo").control_state.files[0]);
    // The button of the form takes them away.
    app.press("clear");
    try app.expectLog("> photo has no files\n");
    // A script can set them, and `reset()` takes them away, too.
    try app.expectRun("null", "photo", .files, &.{"[{\"id\": \"b\", \"name\": \"b\", \"size\": 1}, {\"id\": \"c\", \"name\": \"c\", \"size\": 1}]"});
    try app.expectLog("> photo has b c\n");
    app.run("form", .reset);
    try app.expectLog("> photo has no files\n");
    // Nothing is new.
    app.run("form", .reset);
    try app.expectLog("");
    // A button that only opens a dialog for files shows none.
    app.hear("other", "change", chosen_a);
    try app.expectLog("");
    try std.testing.expectEqual(.none, app.find("other").control_state);
    // Only a choice and a script change them.
    const made_up = types.ControlState{ .files = &.{"z"} };
    try app.change(&.{.{ .set_control_state = .{ .node_id = app.find("photo").id, .state = made_up } }});
    app.send(.{ .edit_control = .{ .node_id = app.find("photo").id, .state = made_up, .edit_revision = 1, .is_final = true } });
    try std.testing.expectEqual(0, app.find("photo").control_state.files.len);
}

test "a page that comes back has no files" {
    const app = try TestApp.open("<WebForm id=\"form\"><PhotosPicker id=\"photo\" name=\"photo\"/></WebForm>");
    defer app.close();
    app.hear("photo", "change", chosen_a);
    app.go("/next");
    app.host.advanceClock(11 * std.time.ms_per_min);
    app.log.clearRetainingCapacity();
    app.host.goHistory(app.tab_id, -1);
    try app.expectLog("> page https://app.example/\n");
    try std.testing.expectEqual(0, app.find("photo").control_state.files.len);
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
    try app.expectLog("> forget the call\n" ++ read_a);
    app.answers = &.{.{ .status = 204 }};
    app.host.navigate(app.tab_id, "https://app.example/next", .none);
    try app.expectLog("> forget the call\nGET https://app.example/next \n");
    try app.answerCall(.{ .bytes = "abc" });
    try app.expectLog("");

    app.hear("photos", "change", "{\"files\": [{\"id\": \"a\", \"name\": \"a\", \"size\": 1}, {\"id\": \"b\", \"name\": \"b\", \"size\": 18446744073709551615}]}");
    app.press("go");
    try app.answerCall(.{ .bytes = "a" });
    try app.expectLog("> call fyre.files.read {\"id\":\"a\",\"offset\":0,\"length\":1}\n> failure null https://app.example/send: The data of the form is too large for this engine.\n");
    // The files go with a reset. If only some of them have come, these count. An event without files changes nothing, if it says why.
    app.run("form", .reset);
    const only_a = "[{\"id\":\"a\",\"name\":\"a\",\"type\":\"\",\"size\":1}]";
    for ([_]struct { []const u8, []const u8 }{
        .{ "{\"files\": [{\"id\": \"a\", \"name\": \"a\", \"size\": -1}]}", "[]" },
        .{ "{\"files\": [{\"id\": \"a\", \"name\": \"a\", \"size\": 1}], \"text\": [], \"success\": false}", only_a },
        .{ "{\"files\": [], \"text\": [\"A\"]}", only_a },
        .{ "{\"files\": [], \"success\": false}", only_a },
        .{ "{\"files\": []}", "[]" },
    }) |case| {
        app.hear("photos", "change", case[0]);
        errdefer std.debug.print("after {s}\n", .{case[0]});
        try app.expectRun(case[1], "photos", .files, &.{});
    }
    // A script can choose any words for the type, but no line breaks.
    try app.expectRun("null", "photos", .files, &.{"[{\"id\": \"a\", \"name\": \"a\", \"type\": \"text/plain\\r\\nX: 1\", \"size\": 1}]"});
    try app.expectRun("[{\"id\":\"a\",\"name\":\"a\",\"type\":\"\",\"size\":1}]", "photos", .files, &.{});
}

test "the Return key sends a form once, on the screen and on a keyboard" {
    const app = try TestApp.open(order_page);
    defer app.close();
    app.is_page_listening = true;
    app.answers = &([_]types.RouteResponse{.{ .status = 204 }} ** 3);
    const sent = "beforeunload window\nPOST https://app.example/send name=Ada\n";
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

test "a click of a script switches a toggle, and the client gets its new value" {
    const app = try TestApp.open("<vml><head><style>:checked { bold(); }</style></head><body><Toggle id=\"mail\"/>" ++
        "<Toggle id=\"off\" disabled=\"true\"/></body></vml>");
    defer app.close();
    app.is_page_listening = true;
    app.shows_toggles = true;
    app.run("mail", .click);
    try app.expectLog("click mail\n> mail is on\ninput mail\nchange mail\n");
    try std.testing.expectEqualStrings("bold()", app.find("mail").resolved_style_statements.?[0]);

    // A listener stops it, so the client hears nothing.
    app.script = struct {
        fn stop(_: *TestApp, _: *const types.PageEvent) bool {
            return true;
        }
    }.stop;
    app.run("mail", .click);
    try app.expectRun("false", "mail", .dispatchEvent, &.{ "click", "MouseEvent" });
    try app.expectLog("click mail\nclick mail\n");
    try std.testing.expect(app.find("mail").control_state.checked);
    app.script = null;

    // Of the three, only `click()` does nothing on a disabled element.
    app.run("off", .click);
    try app.expectLog("");
    try app.expectRun("true", "off", .dispatchEvent, &.{ "click", "Event" });
    try app.expectLog("click off\n");
    try app.expectRun("true", "off", .dispatchEvent, &.{ "click", "PointerEvent" });
    try app.expectLog("click off\n> off is on\ninput off\nchange off\n");
}

test "on a TV, the Return key is the way out of a field" {
    const only_field = "<WebForm id=\"form\" method=\"post\" action=\"/send\"><TextField id=\"name\" name=\"name\" value=\"Ada\"/></WebForm>";
    const disabled = "<WebForm><TextField id=\"name\"/><Button id=\"buy\" type=\"submit\" disabled=\"true\"/></WebForm>";
    const sent = "beforeunload window\nPOST https://app.example/send name=Ada\n";
    var params = [_]types.KeyValue{.{ .key = "input", .value = "focus" }};
    for ([_]struct { []const u8, []const u8 }{
        .{ order_page, "keydown name\nkeyup name\n" },
        .{ disabled, "keydown name\nkeyup name\n" },
        // Without a button, there is no other way to send the form.
        .{ only_field, "keydown name\nsubmit form\nformdata form\nkeyup name\n" ++ sent },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const app = try TestApp.open(case[0]);
        defer app.close();
        app.is_page_listening = true;
        app.answers = &.{.{ .status = 204 }};
        app.host.setClientProfile(app.tab_id, &.{ .params = &params }, null);
        app.log.clearRetainingCapacity();
        app.hear("name", "submit", null);
        try app.expectLog(case[1]);
    }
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

test "a text that the page only repeats is still one that the user has typed" {
    const app = try TestApp.open("<vml><head><style>:invalid { pale(); }</style></head><body><WebForm id=\"form\"><TextField id=\"name\" minlength=\"3\"/>" ++
        "<TextField id=\"mail\" type=\"email\" minlength=\"9\"/><TextEditor id=\"text\" minlength=\"4\"/></WebForm></body></vml>");
    defer app.close();
    const expectMistake = struct {
        fn run(self: *TestApp, name: []const u8, mistake: []const u8) !void {
            var buffer: [16]u8 = undefined;
            try self.expectRun(try std.fmt.bufPrint(&buffer, "\"{s}\"", .{mistake}), name, .validationMessage, &.{});
            const styles = self.find(name).resolved_style_statements orelse &.{};
            try std.testing.expectEqual(mistake.len > 0, styles.len == 1);
        }
    }.run;
    app.typeInto("name", "ab", false);
    try expectMistake(app, "name", "tooShort");
    try app.setAttribute("name", "value", "ab");
    try expectMistake(app, "name", "tooShort");
    // The user leaves the field.
    app.typeInto("name", "ab", true);
    try expectMistake(app, "name", "tooShort");

    try app.setAttribute("name", "value", "AB");
    try expectMistake(app, "name", "");
    app.typeInto("name", "AB", true);
    try expectMistake(app, "name", "");
    app.typeInto("name", "A", false);
    try expectMistake(app, "name", "tooShort");
    try app.expectRun("null", "name", .value, &.{"A"});
    try expectMistake(app, "name", "");
    app.typeInto("name", "B", false);
    try expectMistake(app, "name", "tooShort");
    app.run("form", .reset);
    try app.expectText("name", "AB");
    try expectMistake(app, "name", "");

    // A server gets the value and not the text, and writes it in its own way.
    app.typeInto("mail", " ada@b.c", false);
    try app.setAttribute("mail", "value", "ada@b.c");
    try app.expectText("mail", "ada@b.c");
    try expectMistake(app, "mail", "tooShort");
    app.typeInto("text", "a\nb", false);
    try app.setAttribute("text", "value", "a\r\nb");
    try app.expectText("text", "a\r\nb");
    try expectMistake(app, "text", "tooShort");
}

test "the server gets every line of a value that the page wrote in several lines (VML 3.3)" {
    const app = try TestApp.open("<WebForm id=\"form\" action=\"/send\">" ++
        "<TextEditor name=\"list\" value=\"Milk\nBread\n\tEggs\"/><Button id=\"go\" type=\"submit\"/></WebForm>");
    defer app.close();
    app.press("go");
    try app.expectLog("GET https://app.example/send?list=Milk%0D%0ABread%0D%0A%09Eggs \n" ++
        "> page https://app.example/send?list=Milk%0D%0ABread%0D%0A%09Eggs\n");
}

test "a text has to fit to the new type of its field" {
    const app = try TestApp.open("<WebForm id=\"form\"><TextField id=\"field\"/></WebForm>");
    defer app.close();
    // The type and the text, and then the new type and what is left
    for ([_][4][]const u8{
        .{ "email", "ada", "number", "" },
        .{ "text", "12", "number", "12" },
        .{ "text", " 12", "number", "" },
        .{ "number", "-", "text", "" },
        .{ "number", "12", "text", "12" },
        .{ "text", " ada@b.c ", "email", "ada@b.c" },
        .{ "email", " ada@b.c", "text", "ada@b.c" },
        .{ "text", " ada ", "search", " ada " },
        .{ "text", " ada ", "text", " ada " },
    }) |case| {
        errdefer std.debug.print("{s} becomes {s}\n", .{ case[0], case[2] });
        try app.setAttribute("field", "type", case[0]);
        app.typeInto("field", case[1], false);
        try app.setAttribute("field", "type", case[2]);
        try app.expectText("field", case[3]);
        try app.expectRun("\"\"", "field", .validationMessage, &.{});
    }
    try app.setAttribute("field", "type", "email");
    app.typeInto("field", "a@b.c , d@e.f", false);
    try app.setAttribute("field", "multiple", "true");
    try app.expectText("field", "a@b.c,d@e.f");
    // The user has not typed it like this, so its length does not count.
    try app.setAttribute("field", "minlength", "99");
    try app.expectRun("\"\"", "field", .validationMessage, &.{});
    app.typeInto("field", "a@b.c", false);
    try app.setAttribute("field", "type", "search");
    try app.expectRun("\"tooShort\"", "field", .validationMessage, &.{});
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

test "a page that has waited still has everything that the user has typed, also with autocomplete=\"off\"" {
    const app = try TestApp.open("<VStack><WebForm autocomplete=\"off\"><TextField id=\"a\" value=\"1\"/><TextField id=\"b\" value=\"1\" hidden=\"true\"/></WebForm>" ++
        "<TextField id=\"c\" value=\"1\" autocomplete=\"off\"/></VStack>");
    defer app.close();
    for ([_][]const u8{ "a", "b", "c" }) |field| app.typeInto(field, "2", true);
    app.go("/next");
    app.host.goHistory(app.tab_id, -1);
    for ([_][]const u8{ "a", "b", "c" }) |field| try app.expectText(field, "2");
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
            app.host.navigate(app.tab_id, "https://app.example/next", .none);
        }
        fn leaveAndComeBack(app: *TestApp) void {
            navigate(app);
            app.host.goHistory(app.tab_id, -1);
        }
        fn close(app: *TestApp) void {
            app.host.closeTab(app.tab_id, false);
        }
    };
    const clicked = "click buy\n";
    const submit_event = clicked ++ "submit form by buy\n";
    const formdata = submit_event ++ "formdata form\n";
    const sent = "beforeunload window\nPOST https://app.example/send name=Ada\n";
    const next = "beforeunload window\nGET https://app.example/next \n> page https://app.example/next\n";
    const gone = "> the tab is gone\n";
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
        .{ "submit", Scripts.leaveAndComeBack, submit_event ++ next ++ "beforeunload window\n> page https://app.example/\n" },
        .{ "formdata", Scripts.leaveAndComeBack, formdata ++ next ++ "beforeunload window\n> page https://app.example/\n" },
        .{ "click", Scripts.close, clicked ++ gone },
        .{ "submit", Scripts.close, submit_event ++ gone },
        .{ "formdata", Scripts.close, formdata ++ gone },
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

test "a button says where its form goes, also after a script has removed it" {
    const Scripts = struct {
        fn remove(app: *TestApp) void {
            app.change(&.{.{ .remove_node = app.find("buttons").id }}) catch {};
        }
        fn changeAndRemove(app: *TestApp) void {
            app.setAttribute("pay", "formaction", "/done") catch {};
            remove(app);
        }
        fn removeAndChange(app: *TestApp) void {
            const button = app.find("pay").id;
            remove(app);
            app.change(&.{.{ .set_attribute = .{ .node_id = button, .name = "formaction", .value = "/done" } }}) catch {};
        }
        fn move(app: *TestApp) void {
            var attributes = [_]types.KeyValue{ .{ .key = "type", .value = "submit" }, .{ .key = "name", .value = "do" }, .{ .key = "formaction", .value = "/done" } };
            const button = types.SubtreeNode{ .id = app.find("pay").id, .kind = .element, .tag_name = "Button", .attributes = &attributes };
            app.change(&.{.{ .insert_subtree = .{ .parent_id = app.find("page").id, .previous_sibling_id = null, .node = button } }}) catch {};
        }
        fn removeAndLeave(app: *TestApp) void {
            remove(app);
            app.answers = &.{};
            app.go("/next");
        }
    };
    for ([_]struct { []const u8, *const fn (*TestApp) void, []const u8 }{
        .{ "submit", Scripts.remove, "POST https://app.example/send note=x\n" },
        .{ "submit", Scripts.changeAndRemove, "POST https://app.example/done note=x\n" },
        .{ "submit", Scripts.removeAndChange, "POST https://app.example/done note=x\n" },
        .{ "submit", Scripts.move, "GET https://app.example/done?note=x \n" },
        .{ "formdata", Scripts.remove, "POST https://app.example/send note=x&do=pay\n" },
        .{ "click", Scripts.remove, "" },
        .{ "submit", Scripts.removeAndLeave, "GET https://app.example/next \n> page https://app.example/next\n" },
    }) |case| {
        const app = try TestApp.open("<VStack id=\"page\"><WebForm id=\"form\" action=\"/next\"><TextField name=\"note\" value=\"x\"/><HStack id=\"buttons\">" ++
            "<Button id=\"pay\" type=\"submit\" name=\"do\" value=\"pay\" formaction=\"/send\" formmethod=\"post\"/></HStack></WebForm></VStack>");
        defer app.close();
        app.on, app.then = .{ case[0], case[1] };
        app.answers = &.{.{ .status = 204 }};
        app.press("pay");
        errdefer std.debug.print("during {s}, expected {s}", .{ case[0], case[2] });
        try app.expectLog(case[2]);
        // Nothing of it is left.
        try std.testing.expectEqual(0, app.host.tabs.getPtr(app.tab_id).?.page.tree.running.count());
    }
}

test "of all that leads to another page, the last plan counts" {
    const Scripts = struct {
        fn open(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"/done"});
        }
        fn replace(app: *TestApp) void {
            app.runOnWindow(.@"location.replace", &.{"/done"});
        }
        fn openFar(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"https://bank.example/"});
        }
        fn openPlace(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"#there"});
        }
        fn openTwice(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"/next"});
            open(app);
        }
        fn openAndSend(app: *TestApp) void {
            open(app);
            app.run("form", .submit);
        }
        fn sendAndOpen(app: *TestApp) void {
            app.run("form", .submit);
            open(app);
        }
        fn sendAndReplace(app: *TestApp) void {
            app.run("form", .submit);
            replace(app);
        }
        fn sendAndOpenFar(app: *TestApp) void {
            app.run("form", .submit);
            openFar(app);
        }
        fn openAndPush(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"done"});
            app.runOnWindow(.@"history.pushState", &.{"/one/two"});
        }
        fn reload(app: *TestApp) void {
            app.runOnWindow(.@"location.reload", &.{});
        }
        fn reloadAndSend(app: *TestApp) void {
            app.runOnWindow(.@"history.go", &.{"0"});
            app.run("form", .submit);
        }
        fn sendAndReload(app: *TestApp) void {
            app.run("form", .submit);
            reload(app);
        }
        fn reloadAndOpen(app: *TestApp) void {
            reload(app);
            open(app);
        }
        fn openAndReload(app: *TestApp) void {
            open(app);
            reload(app);
        }
    };
    const sent = "POST https://app.example/send name=Ada\n> page https://app.example/send at 1 \n";
    const opened = "GET https://app.example/done \n> page https://app.example/done at 1 \n";
    const loaded_again = "GET https://app.example/ \n> page https://app.example/ at 0 \n";
    for ([_]struct { []const u8, *const fn (*TestApp) void, []const u8 }{
        .{ "click", Scripts.open, sent },
        .{ "submit", Scripts.open, sent },
        .{ "submit", Scripts.replace, sent },
        .{ "submit", Scripts.openFar, sent },
        .{ "submit", Scripts.openPlace, "> the same page is now https://app.example/#there at 1 \nPOST https://app.example/send name=Ada\n> page https://app.example/send at 2 \n" },
        .{ "keydown", Scripts.openTwice, opened },
        .{ "keydown", Scripts.openAndSend, sent },
        .{ "keydown", Scripts.sendAndOpen, opened },
        .{ "keydown", Scripts.sendAndReplace, "GET https://app.example/done \n> page https://app.example/done at 0 replace\n" },
        .{ "keydown", Scripts.sendAndOpenFar, "> open https://bank.example/ in the browser\n" },
        .{ "keydown", Scripts.openAndPush, "> the same page is now https://app.example/one/two at 1 \nGET https://app.example/done \n> page https://app.example/done at 2 \n" },
        .{ "submit", Scripts.reload, sent },
        .{ "keydown", Scripts.reloadAndSend, sent },
        .{ "keydown", Scripts.sendAndReload, loaded_again },
        .{ "keydown", Scripts.reloadAndOpen, opened },
        .{ "keydown", Scripts.openAndReload, loaded_again },
    }) |case| {
        const app = try TestApp.open(order_page);
        defer app.close();
        app.shows_history = true;
        app.on, app.then = .{ case[0], case[1] };
        if (std.mem.eql(u8, case[0], "keydown")) app.pressAnyKey() else app.press("buy");
        errdefer std.debug.print("during {s}, expected:\n{s}", .{ case[0], case[2] });
        try app.expectLog(case[2]);
    }
}

test "a step through the history waits for the scripts, and what else they have planned goes with it as in most browsers" {
    const Scripts = struct {
        fn back(app: *TestApp) void {
            app.runOnWindow(.@"history.back", &.{});
        }
        fn forward(app: *TestApp) void {
            app.runOnWindow(.@"history.forward", &.{});
        }
        fn sendForm(app: *TestApp) void {
            app.run("form", .submit);
        }
        fn search(app: *TestApp) void {
            app.run("search", .submit);
        }
        fn open(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"/done"});
        }
        fn reload(app: *TestApp) void {
            app.runOnWindow(.@"location.reload", &.{});
        }
        fn push(app: *TestApp) void {
            app.runOnWindow(.@"history.pushState", &.{"/next?page=2"});
        }
        fn both(comptime first: fn (*TestApp) void, comptime second: fn (*TestApp) void) *const fn (*TestApp) void {
            return struct {
                fn run(app: *TestApp) void {
                    first(app);
                    second(app);
                }
            }.run;
        }
        fn backTwiceAndSend(app: *TestApp) void {
            back(app);
            back(app);
            sendForm(app);
        }
        /// The page hears of the step later. So what it plans then comes after the form.
        fn sendAndOpenAfterStep(app: *TestApp) void {
            back(app);
            sendForm(app);
            app.on, app.then = .{ "popstate", open };
        }
    };
    const data = "formdata form\n";
    const to_first = "beforeunload window\n> page again https://app.example/ at 0 \n";
    const within = "> still the page https://app.example/next at 1 \npopstate window\n";
    const sent = "beforeunload window\nPOST https://app.example/send name=Ada\n> page https://app.example/send at 2 \n";
    const opened = "beforeunload window\nGET https://app.example/done \n> page https://app.example/done at 2 \n";
    const pushed = "> the same page is now https://app.example/next?page=2 at ";
    const loaded_again = "beforeunload window\nGET https://app.example/next";
    for ([_]struct { enum { press, key, timer }, *const fn (*TestApp) void, enum { another, own }, []const u8 }{
        // The entry before belongs to another page. So the step counts, whatever comes first.
        .{ .press, Scripts.back, .another, data ++ to_first },
        .{ .key, Scripts.both(Scripts.back, Scripts.sendForm), .another, data ++ to_first },
        .{ .key, Scripts.both(Scripts.sendForm, Scripts.back), .another, data ++ to_first },
        .{ .timer, Scripts.both(Scripts.back, Scripts.open), .another, to_first },
        .{ .key, Scripts.both(Scripts.open, Scripts.back), .another, to_first },
        .{ .timer, Scripts.both(Scripts.back, Scripts.reload), .another, to_first },
        .{ .key, Scripts.both(Scripts.reload, Scripts.back), .another, to_first },
        // Only an address or a reload counts more, if the user has just done something and it is the last plan after the step.
        .{ .key, Scripts.both(Scripts.back, Scripts.open), .another, opened },
        .{ .key, Scripts.both(Scripts.back, Scripts.reload), .another, loaded_again ++ " \n> page https://app.example/next at 1 \n" },
        .{ .key, Scripts.both(Scripts.back, Scripts.both(Scripts.open, Scripts.sendForm).*), .another, data ++ to_first },
        // What opens outside of the tab goes out in any case.
        .{ .key, Scripts.both(Scripts.back, Scripts.search), .another, "formdata search\n> open https://app.example/next?q=cats in the new_window help\n" ++ to_first },
        // Nothing comes after the page.
        .{ .press, Scripts.forward, .another, data ++ sent },
        // The page has made an entry of its own, and goes back from there.
        .{ .press, Scripts.back, .own, data ++ within ++ sent },
        .{ .key, Scripts.both(Scripts.back, Scripts.sendForm), .own, data ++ within ++ sent },
        .{ .key, Scripts.both(Scripts.sendForm, Scripts.back), .own, data ++ within ++ sent },
        .{ .key, Scripts.both(Scripts.back, Scripts.open), .own, within ++ opened },
        .{ .key, Scripts.both(Scripts.open, Scripts.back), .own, within },
        .{ .key, Scripts.both(Scripts.reload, Scripts.back), .own, within },
        // A reload after the step is for the address that the page has now.
        .{ .key, Scripts.both(Scripts.back, Scripts.reload), .own, loaded_again ++ "?sheet \n> page https://app.example/next?sheet at 2 \n" },
        .{ .key, Scripts.sendAndOpenAfterStep, .own, data ++ within ++ opened },
        // Each step counts from where the one before leads, and from where the page was when the script has asked for it.
        .{ .key, Scripts.both(Scripts.back, Scripts.forward), .own, within ++ "> still the page https://app.example/next?sheet at 2 \npopstate window\n" },
        .{ .key, Scripts.backTwiceAndSend, .own, data ++ within ++ to_first },
        .{ .key, Scripts.both(Scripts.back, Scripts.push), .own, pushed ++ "3 \n" ++ within },
        .{ .key, Scripts.both(Scripts.push, Scripts.back), .own, pushed ++ "3 \n> still the page https://app.example/next?sheet at 2 \npopstate window\n" },
    }) |case| {
        const app = try TestApp.open("<Text/>");
        defer app.close();
        app.answers = &.{.{ .body = order_page ++ "<WebForm id=\"search\" action=\"/next\" target=\"help\"><TextField name=\"q\" value=\"cats\"/></WebForm>" }};
        app.go("/next");
        if (case[2] == .own) app.runOnWindow(.@"history.pushState", &.{"/next?sheet"});
        app.log.clearRetainingCapacity();
        app.shows_history = true;
        app.is_page_listening = true;
        const heard = switch (case[0]) {
            .press => blk: {
                app.on, app.then = .{ "submit", case[1] };
                app.press("buy");
                break :blk "click buy\nsubmit form by buy\n";
            },
            .key => blk: {
                app.on, app.then = .{ "keydown", case[1] };
                app.pressAnyKey();
                break :blk "keydown window\n";
            },
            .timer => blk: {
                app.host.beginTask(app.tab_id);
                case[1](app);
                app.host.endTask(app.tab_id);
                break :blk "";
            },
        };
        const expected = try std.mem.concat(std.testing.allocator, u8, &.{ heard, case[3] });
        defer std.testing.allocator.free(expected);
        errdefer std.debug.print("after a {t}, the entry before is from {t} page, expected:\n{s}", .{ case[0], case[2], expected });
        try app.expectLog(expected);
    }

    // A new entry takes the place of the one to which the step leads.
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.runOnWindow(.@"history.pushState", &.{"/?page=2"});
    app.host.goHistory(app.tab_id, -1);
    app.log.clearRetainingCapacity();
    app.host.beginTask(app.tab_id);
    app.runOnWindow(.@"history.forward", &.{});
    app.runOnWindow(.@"history.pushState", &.{"/?page=3"});
    app.host.endTask(app.tab_id);
    try app.expectLog("> the same page is now https://app.example/?page=3\n");
}

test "a step counts from the newest one of a script, also while an older one of the user is going on" {
    const Scripts = struct {
        /// The page hears `popstate`, because the user has gone back within it.
        fn goOn(app: *TestApp) void {
            app.on, app.then = .{ "beforeunload", userGoesBack };
            app.runOnWindow(.@"history.back", &.{});
        }
        fn userGoesBack(app: *TestApp) void {
            app.host.goHistory(app.tab_id, -1);
        }
    };
    const app = try TestApp.open("<Text/>");
    defer app.close();
    for ([_][]const u8{ "/next", "/done" }) |path| app.go(path);
    app.runOnWindow(.@"history.pushState", &.{"/done?own"});
    app.on, app.then = .{ "popstate", Scripts.goOn };
    app.host.goHistory(app.tab_id, -1);
    try app.expectEntries("[/] /next /done /done?own");
    try std.testing.expectEqual(null, app.host.tabs.getPtr(app.tab_id).?.counted);
}

test "a form that leads to the page itself changes the fragment, replaces the page, or covers it after a post" {
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "/next?q=cats#results", "action=\"/next#results\"", "> the same page is now https://app.example/next?q=cats#results at 1 \n" },
        .{ "/next?q=cats#top", "action=\"/next#results\"", "> the same page is now https://app.example/next?q=cats#results at 2 \n" },
        .{ "/next?q=cats", "action=\"/next#results\"", "> the same page is now https://app.example/next?q=cats#results at 2 \n" },
        .{ "/next?q=cats#results", "action=\"/next\"", "GET https://app.example/next?q=cats \n> page https://app.example/next?q=cats at 2 \n" },
        .{ "/next?q=cats", "action=\"/next\"", "GET https://app.example/next?q=cats \n> page https://app.example/next?q=cats at 1 replace\n" },
        .{ "/next#a", "method=\"post\" action=\"/next#a\"", "POST https://app.example/next#a q=cats\n> page https://app.example/next#a at 2 \n" },
        .{ "/next#a", "method=\"post\" action=\"/next#b\"", "POST https://app.example/next#b q=cats\n> page https://app.example/next#b at 2 \n" },
        .{ "/next#a", "method=\"post\" action=\"/next\"", "POST https://app.example/next q=cats\n> page https://app.example/next at 2 \n" },
        .{ "/next#a", "method=\"post\"", "POST https://app.example/next#a q=cats\n> page https://app.example/next#a at 2 \n" },
    }) |case| {
        const app = try TestApp.open("<Text/>");
        defer app.close();
        const page = try std.fmt.allocPrint(std.testing.allocator, "<WebForm {s}><TextField name=\"q\" value=\"cats\"/><Button id=\"go\" type=\"submit\"/></WebForm>", .{case[1]});
        defer std.testing.allocator.free(page);
        app.page = page;
        app.go(case[0]);
        app.log.clearRetainingCapacity();
        app.shows_history = true;
        app.press("go");
        errdefer std.debug.print("from {s} with {s}\n", .{ case[0], case[1] });
        try app.expectLog(case[2]);
    }
}

test "what a page opens or sends while it loads takes its place in the history" {
    const Scripts = struct {
        fn submit(app: *TestApp) void {
            app.run("form", .submit);
        }
        fn open(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"/done"});
        }
        fn tapAndSubmit(app: *TestApp) void {
            app.pressAnyKey();
            app.run("form", .submit);
        }
        fn tapAndOpen(app: *TestApp) void {
            app.pressAnyKey();
            open(app);
        }
    };
    const loaded = "GET https://app.example/next \n> page https://app.example/next at 1 \n";
    const sent = "POST https://app.example/send name=Ada\n> page https://app.example/send at ";
    const opened = "GET https://app.example/done \n> page https://app.example/done at ";
    for ([_]struct { *const fn (*TestApp) void, []const u8 }{
        .{ Scripts.submit, loaded ++ sent ++ "1 replace\n" },
        .{ Scripts.open, loaded ++ opened ++ "1 replace\n" },
        // The user has already seen the page.
        .{ Scripts.tapAndSubmit, loaded ++ sent ++ "2 \n" },
        .{ Scripts.tapAndOpen, loaded ++ opened ++ "2 \n" },
    }) |case| {
        const app = try TestApp.open(order_page);
        defer app.close();
        app.shows_history = true;
        app.on, app.then = .{ "load", case[0] };
        app.answers = &.{.{ .body = order_page }};
        app.go("/next");
        try app.expectLog(case[1]);
    }

    // Afterwards, both keep the page.
    const app = try TestApp.open(order_page);
    defer app.close();
    app.shows_history = true;
    app.answers = &.{.{ .body = order_page }};
    app.go("/next");
    app.run("form", .submit);
    Scripts.open(app);
    try app.expectLog(loaded ++ sent ++ "2 \n" ++ opened ++ "3 \n");
}

test "a page that the user has left while it was loading stays in the history when it sends a form later" {
    const app = try TestApp.open(order_page);
    defer app.close();
    app.shows_history = true;
    app.on, app.then = .{ "load", struct {
        fn followLink(tab: *TestApp) void {
            tab.go("/done");
        }
    }.followLink };
    app.answers = &.{.{ .body = order_page }};
    app.go("/next");
    app.host.goHistory(app.tab_id, -1);
    app.run("form", .submit);
    try app.expectLog("GET https://app.example/next \n> page https://app.example/next at 1 \n" ++
        "GET https://app.example/done \n> page https://app.example/done at 2 \n> page again https://app.example/next at 1 \n" ++
        "POST https://app.example/send name=Ada\n> page https://app.example/send at 2 \n");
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
                    .{ .tag_name = "SecureField", .form_role = .control, .control_state_schema = .text, .value_is_secret = true },
                    .{ .tag_name = "Button", .form_role = .button },
                }),
                .file_modifiers = &.{"fileImporter"},
            }) catch return;
            host.registerRoute("/send", "<Text/>", false) catch return;
            host.setEventHook(.{ .zig = .{ .func = hear, .ctx = host } }) catch return;
            _ = host.loadVML(tab_id, "https://app.example/", "<vml><head><style>:user-invalid{a()}</style></head><body><WebForm method=\"post\" enctype=\"multipart/form-data\" action=\"/send\">" ++
                "<SecureField name=\"a\" required=\"true\" pattern=\"b+\"/><Text name=\"f\" style=\"fileImporter(1)\"/><Button type=\"submit\"/></WebForm></body></vml>", false) catch return;
        }

        /// In `submit`, a script removes the button, opens an address, loads the page again and goes back within it. The form still knows
        /// where it goes.
        fn hear(context: ?*anyopaque, tab_id: TabID, event: []const u8) bool {
            if (!std.mem.startsWith(u8, event[4..], "submit")) return false;
            const host: *MockHost = @ptrCast(@alignCast(context.?));
            _ = host.emitOpsSlice(tab_id, &.{.{ .remove_node = button }}, null, null, false) catch {};
            planAddress(host, tab_id, "/next", .if_same, null) catch {};
            planStep(host, tab_id, 0) catch {};
            _ = host.changeAddress(tab_id, "/?page=2", .push, .{}) catch null;
            planStep(host, tab_id, -1) catch {};
            return false;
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

// ============================================================================
// The Base of All Form Controls
// ============================================================================

test "every form control says its value with its attribute, or with the alias `value`" {
    const app = try TestApp.open("<WebForm id=\"form\" action=\"/send\">" ++
        "<TextField id=\"a\" name=\"a\" text=\"one\"/><TextField id=\"b\" name=\"b\" value=\"no\" text=\"two\"/>" ++
        "<Toggle id=\"c\" name=\"c\" isOn=\"true\"/><Toggle id=\"d\" name=\"d\" value=\"true\" isOn=\"false\"/>" ++
        "<Toggle id=\"e\" name=\"e\"/><Toggle id=\"f\" name=\"f\" checked=\"true\"/><Toggle id=\"g\" name=\"g\" value=\"\"/>" ++
        "<Picker id=\"h\" name=\"h\" selection=\"x\"/><Slider id=\"i\" name=\"i\" value=\"4\"/><Button id=\"go\" type=\"submit\"/></WebForm>");
    defer app.close();
    for ([_][2][]const u8{
        .{ "a", "\"one\"" },   .{ "b", "\"two\"" },  .{ "c", "\"true\"" }, .{ "d", "\"false\"" }, .{ "e", "\"false\"" },
        .{ "f", "\"false\"" }, .{ "g", "\"true\"" }, .{ "h", "\"x\"" },    .{ "i", "\"4\"" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try app.expectRun(case[1], case[0], .value, &.{});
    }
    // A toggle sends `true`, and nothing while it is off.
    app.press("go");
    const sent = "https://app.example/send?a=one&b=two&c=true&g=true&h=x&i=4";
    try app.expectLog("GET " ++ sent ++ " \n> page " ++ sent ++ "\n");
}

test "a toggle shows what a script and a user say, and only `true` and `false` count" {
    const app = try TestApp.open("<Toggle id=\"t\" value=\"false\"/>");
    defer app.close();
    app.shows_toggles = true;
    try app.expectRun("null", "t", .value, &.{"true"});
    try app.expectLog("> t is on\n");
    try app.expectRun("\"true\"", "t", .value, &.{});
    try app.expectRun("true", "t", .checked, &.{});
    try app.expectRun("null", "t", .value, &.{"monday"});
    try app.expectLog("> t is off\n");
    try app.expectRun("null", "t", .checked, &.{"true"});
    try app.expectLog("> t is on\n");

    // The alias is a property, too.
    try app.expectProperty("\"true\"", "t", "isOn", &.{});
    try app.expectProperty("null", "t", "isOn", &.{"false"});
    try app.expectLog("> t is off\n");
    try app.expectProperty("\"false\"", "t", "isOn", &.{});
    try std.testing.expectEqual(null, try page_scripts.runProperty(app.host, app.tab_id, app.find("t").id, "selection", &.{}));

    try app.setAttribute("t", "value", "monday");
    try app.expectLog("> console: <Toggle id=\"t\">: value=\"monday\" is neither true nor false, so it counts as false.\n");
}

test "a control with a value of its own sends JSON, or a field for each of its members" {
    const app = try TestApp.open("<WebForm id=\"form\" action=\"/send\">" ++
        "<PriceRange id=\"price\" name=\"price\" value='{\"low\": 20, \"high\": 80}' required=\"true\"/>" ++
        "<Drawing id=\"map\" name=\"map\" value='{ \"b\": [1, \"x\"], \"a\": null }'/><Button id=\"go\" type=\"submit\"/></WebForm>");
    defer app.close();
    try app.expectRun("\"{\\\"low\\\":20,\\\"high\\\":80}\"", "price", .value, &.{});
    app.press("go");
    const map = "map=%7B%22b%22%3A%5B1%2C%22x%22%5D%2C%22a%22%3Anull%7D";
    const sent = "https://app.example/send?price%5Blow%5D=20&price%5Bhigh%5D=80&" ++ map;
    try app.expectLog("GET " ++ sent ++ " \n> page " ++ sent ++ "\n");
}

test "the fields of a value have the names of its members in brackets" {
    const app = try TestApp.open("<WebForm id=\"form\" action=\"/send\"><PriceRange id=\"price\" name=\"filter[price]\"/>" ++
        "<Button id=\"go\" type=\"submit\"/></WebForm>");
    defer app.close();
    app.answers = &.{ .{ .status = 204 }, .{ .status = 204 }, .{ .status = 204 }, .{ .status = 204 } };
    const prefix = "filter%5Bprice%5D";
    for ([_][2][]const u8{
        .{
            "{\"range\":{\"low\":1.50},\"days\":[\"a\",\"b\"],\"rows\":[{\"n\":1}],\"gone\":null,\"none\":[],\"on\":false}",
            prefix ++ "%5Brange%5D%5Blow%5D=1.50&" ++ prefix ++ "%5Bdays%5D%5B%5D=a&" ++ prefix ++ "%5Bdays%5D%5B%5D=b&" ++
                prefix ++ "%5Brows%5D%5B0%5D%5Bn%5D=1&" ++ prefix ++ "%5Bon%5D=false",
        },
        .{ "[1,2]", prefix ++ "%5B%5D=1&" ++ prefix ++ "%5B%5D=2" },
        .{ "\"cheap\"", prefix ++ "=cheap" },
        // Nothing, like a member that is missing
        .{ "null", "" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try app.expectRun("null", "price", .value, &.{case[0]});
        app.press("go");
        var buffer: [512]u8 = undefined;
        try app.expectLog(try std.fmt.bufPrint(&buffer, "GET https://app.example/send?{s} \n", .{case[1]}));
    }
}

test "a value of its own is missing while it is empty, `null` or no JSON" {
    const app = try TestApp.open("<WebForm id=\"form\" action=\"/send\"><PriceRange id=\"price\" name=\"price\" required=\"true\"/>" ++
        "<Appointment id=\"day\" name=\"day\" required=\"true\"/><Swatch id=\"color\" name=\"color\" required=\"true\"/>" ++
        "<Button id=\"go\" type=\"submit\"/></WebForm>");
    defer app.close();
    for ([_][]const u8{ "price", "day", "color" }) |name| try app.expectRun("\"Empty\"", name, .validationMessage, &.{});
    for ([_][]const u8{ "", " ", "null" }) |value| {
        try app.setAttribute("price", "value", value);
        try app.expectRun("\"Empty\"", "price", .validationMessage, &.{});
        try app.expectRun("\"\"", "price", .value, &.{});
    }
    try app.expectLog("");
    try app.setAttribute("price", "value", "{oops");
    try app.expectLog("> console: <PriceRange id=\"price\">: value=\"{oops\" is not JSON, so it counts as empty.\n");
    try app.expectRun("\"Empty\"", "price", .validationMessage, &.{});
    // What is nested too deeply counts as no JSON.
    try app.setAttribute("price", "value", "[" ** 100 ++ "]" ** 100);
    app.log.clearRetainingCapacity();
    try app.expectRun("\"\"", "price", .value, &.{});
    try app.setAttribute("price", "value", "{}");
    try app.expectRun("\"\"", "price", .validationMessage, &.{});
}

test "an edit of the user writes JSON in one way, and the same value in another order changes nothing" {
    const app = try TestApp.open("<WebForm id=\"form\"><PriceRange id=\"price\" name=\"price\" value='{\"low\":20,\"high\":80}'/></WebForm>");
    defer app.close();
    app.is_page_listening = true;
    const price = app.find("price").id;
    const edit = struct {
        fn send(self: *TestApp, node_id: NodeID, text: []const u8, is_final: bool) void {
            self.edits += 1;
            self.send(.{ .edit_control = .{ .node_id = node_id, .state = .{ .json = text }, .edit_revision = self.edits, .is_final = is_final } });
        }
    }.send;
    edit(app, price, "{ \"high\": 90, \"low\": 30 }", true);
    try app.expectLog("input price\nchange price\n");
    try app.expectRun("\"{\\\"high\\\":90,\\\"low\\\":30}\"", "price", .value, &.{});
    edit(app, price, "{\"low\":30.0,\"high\":90}", false);
    try app.expectLog("");
    try app.expectRun("\"{\\\"high\\\":90,\\\"low\\\":30}\"", "price", .value, &.{});
    edit(app, price, "null", false);
    try app.expectLog("input price\n");
    try app.expectRun("\"\"", "price", .value, &.{});
    app.run("form", .reset);
    try app.expectRun("\"{\\\"low\\\":20,\\\"high\\\":80}\"", "price", .value, &.{});
}

test "a control can say itself that what the user has entered is wrong" {
    const app = try TestApp.open("<WebForm id=\"form\" action=\"/send\"><PriceRange id=\"price\" name=\"price\" value='{\"low\":20}'/>" ++
        "<Button id=\"go\" type=\"submit\"/></WebForm>");
    defer app.close();
    const price = app.find("price").id;
    const say = struct {
        fn run(self: *TestApp, node_id: NodeID, message: ?[]const u8) void {
            self.send(.{ .set_validity = .{ .node_id = node_id, .message = message } });
        }
    }.run;
    const expectMessage = struct {
        fn run(self: *TestApp, message: []const u8) !void {
            var buffer: [64]u8 = undefined;
            try self.expectRun(try std.fmt.bufPrint(&buffer, "\"{s}\"", .{message}), "price", .validationMessage, &.{});
        }
    }.run;
    say(app, price, "Too low");
    try expectMessage(app, "Too low");
    try app.expectRun("false", "form", .checkValidity, &.{});
    app.press("go");
    try app.expectLog("> wrong price: Too low\n");
    // What a script says comes first.
    try app.expectRun("null", "price", .setCustomValidity, &.{"Taken"});
    try expectMessage(app, "Taken");
    try app.expectRun("null", "price", .setCustomValidity, &.{""});
    try expectMessage(app, "Too low");
    try app.expectLog("");
    // A value of the page takes it away, and the control can say it again.
    try app.setAttribute("price", "value", "{\"low\":30}");
    try app.expectLog("> nothing is wrong\n");
    try expectMessage(app, "");
    say(app, price, "Too low");
    // The same value changes nothing.
    try app.setAttribute("price", "value", "{ \"low\": 30 }");
    try expectMessage(app, "Too low");
    // A value of a script takes it away, too.
    try app.expectRun("null", "price", .value, &.{"{\"low\":40}"});
    try expectMessage(app, "");
    say(app, price, "Too low");
    app.run("form", .reset);
    try expectMessage(app, "");
    // The user's own edit does not. The control says what it thinks of it.
    say(app, price, "Too low");
    app.send(.{ .edit_control = .{ .node_id = price, .state = .{ .json = "{\"low\":50}" }, .edit_revision = 1, .is_final = true } });
    try expectMessage(app, "Too low");
    say(app, price, null);
    try expectMessage(app, "");
}

test "what a control says about itself counts for nothing while it is disabled or read-only" {
    const app = try TestApp.open("<WebForm id=\"form\"><PriceRange id=\"off\" name=\"a\" disabled=\"true\"/>" ++
        "<PriceRange id=\"fixed\" name=\"b\" readonly=\"true\"/></WebForm>");
    defer app.close();
    for ([_][]const u8{ "off", "fixed" }) |name| {
        app.send(.{ .set_validity = .{ .node_id = app.find(name).id, .message = "Too low" } });
        try app.expectRun("false", name, .willValidate, &.{});
        try app.expectRun("\"\"", name, .validationMessage, &.{});
    }
    try app.expectRun("true", "form", .checkValidity, &.{});
}
