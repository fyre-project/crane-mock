//! What a script of a page can do with a form and its controls, with the history and with the window. This engine runs no
//! JavaScript, so a test calls these methods in its place. No client needs them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const control_values = @import("control_values.zig");
const form_checks = @import("form_checks.zig");
const form_submission = @import("form_submission.zig");
const forms = @import("forms.zig");
const leaving = @import("leaving.zig");
const navigations = @import("navigations.zig");
const addresses = @import("addresses.zig");
const requests = @import("requests.zig");
const Visit = form_submission.Visit;
const mock_host = @import("mock_host.zig");
const MockHost = mock_host.MockHost;
const ScrollRestoration = mock_host.ScrollRestoration;
const NodeID = types.NodeID;
const TabID = types.TabID;
const Answer = types.CallResponse;

/// First the methods of forms, controls and `FormData`. Then come the properties, which are set with an argument and read
/// without one.
pub const Name = enum {
    click,
    submit,
    /// With the node ID of a button, or without
    requestSubmit,
    reset,
    checkValidity,
    reportValidity,
    setCustomValidity,
    /// Only the event, without what usually follows from it. A `click` that is a `MouseEvent` or a `PointerEvent` does the same
    /// as `click()`. So the second argument is the interface of the event.
    dispatchEvent,
    /// Of the last `refresh` that this element has heard. The answer is a number for the promise.
    @"event.waitUntil",
    /// These four change or read the data of a form during `formdata`.
    append,
    delete,
    set,
    entries,
    value,
    checked,
    files,
    validationMessage,
    validity,
    willValidate,
    /// These belong to the window. Its node ID is 0.
    addEventListener,
    removeEventListener,
    /// `update` is called, and runs until its promise has settled. The answer is a number, for the other two.
    @"document.startViewTransition",
    @"transition.types",
    @"transition.updateCallbackDone",
    /// One of `event.waitUntil` has ended, whether it has worked or not.
    @"promise.settled",
    @"history.back",
    @"history.forward",
    @"history.go",
    @"history.length",
    @"history.pushState",
    @"history.replaceState",
    @"history.scrollRestoration",
    @"history.state",
    @"location.assign",
    @"location.hash",
    @"location.replace",
    @"location.reload",
    @"sessionStorage.getItem",
    @"sessionStorage.removeItem",
    @"sessionStorage.setItem",
    @"window.close",
    @"window.open",
    @"window.stop",
};

/// The caller owns the answer: a JSON value, or an exception.
pub fn run(host: *MockHost, tab_id: TabID, node_id: NodeID, name: Name, arguments: []const []const u8) Allocator.Error!Answer {
    host.beginTask(tab_id);
    defer host.endTask(tab_id);
    if (node_id == 0) return runOnWindow(host, tab_id, name, arguments);
    // The element of the event can be gone by now.
    if (name == .@"event.waitUntil") return waitUntil(host, tab_id, node_id);
    const allocator = host.allocator;
    const kind = blk: {
        var visit = Visit.begin(host, tab_id) orelse return notFound(allocator);
        defer visit.end();
        break :blk try visit.page().kindOf(visit.find(node_id) orelse return notFound(allocator));
    };
    const first: ?[]const u8 = if (arguments.len > 0) arguments[0] else null;
    switch (name) {
        .click => try form_submission.clickByScript(host, tab_id, node_id),
        .submit => try form_submission.submit(host, tab_id, node_id, null, .without_checks),
        .requestSubmit => {
            const button = if (first) |text| std.fmt.parseInt(NodeID, text, 10) catch 0 else null;
            if (button) |id| if (try refuseSubmitter(host, tab_id, node_id, id)) |refusal| return refusal;
            try form_submission.submit(host, tab_id, node_id, button, .with_checks);
        },
        .reset => try form_submission.reset(host, tab_id, node_id),
        .checkValidity, .reportValidity => {
            const scope: form_submission.Scope = if (kind == .form) .{ .form = node_id } else .{ .control = node_id };
            return json(allocator, try form_submission.check(host, tab_id, scope, if (name == .checkValidity) .silently else .and_tell_the_user));
        },
        .setCustomValidity => try setCustomValidity(host, tab_id, node_id, first orelse ""),
        .dispatchEvent => {
            const interface = if (arguments.len > 1) arguments[1] else "Event";
            const is_from_mouse = std.mem.eql(u8, interface, "MouseEvent") or std.mem.eql(u8, interface, "PointerEvent");
            if (is_from_mouse and std.mem.eql(u8, first.?, "click")) return json(allocator, try form_submission.click(host, tab_id, node_id));
            return json(allocator, !host.fireEvent(tab_id, &.{ .name = first orelse "", .node_id = node_id }));
        },
        .append, .delete, .set, .entries => return changeEntries(host, tab_id, node_id, name, arguments),
        .value => if (first) |text| {
            try setValue(host, tab_id, node_id, kind, text);
        } else return readProperty(host, tab_id, node_id, name),
        .checked => if (first) |text| {
            emit(host, tab_id, .{ .set_control_state = .{ .node_id = node_id, .state = .{ .checked = std.mem.eql(u8, text, "true") } } });
        } else return readProperty(host, tab_id, node_id, name),
        .files => if (first) |text| {
            if (!try form_submission.setFilesFromJSON(host, tab_id, node_id, text)) return exception(allocator, "TypeError", "These are no files, or the element cannot have any.");
        } else return readProperty(host, tab_id, node_id, name),
        .validationMessage, .validity, .willValidate => return readProperty(host, tab_id, node_id, name),
        .@"event.waitUntil" => unreachable,
        .addEventListener,
        .removeEventListener,
        .@"document.startViewTransition",
        .@"transition.types",
        .@"transition.updateCallbackDone",
        .@"promise.settled",
        .@"history.back",
        .@"history.forward",
        .@"history.go",
        .@"history.length",
        .@"history.pushState",
        .@"history.replaceState",
        .@"history.scrollRestoration",
        .@"history.state",
        .@"location.assign",
        .@"location.hash",
        .@"location.replace",
        .@"location.reload",
        .@"sessionStorage.getItem",
        .@"sessionStorage.removeItem",
        .@"sessionStorage.setItem",
        .@"window.close",
        .@"window.open",
        .@"window.stop",
        => return exception(allocator, "TypeError", "This belongs to the window. Its node ID is 0."),
    }
    return .{ .value = try allocator.dupe(u8, "null") };
}

fn runOnWindow(host: *MockHost, tab_id: TabID, name: Name, arguments: []const []const u8) Allocator.Error!Answer {
    const allocator = host.allocator;
    const first = if (arguments.len > 0) arguments[0] else "";
    switch (name) {
        .addEventListener, .removeEventListener => {
            if (!std.mem.eql(u8, first, "beforeunload")) return exception(allocator, "TypeError", "The engine only has to know who listens for beforeunload.");
            const listener = readListener(arguments[1..]) orelse return exception(allocator, "TypeError", "A test can say preventDefault or hang, and how many milliseconds that takes.");
            leaving.setListener(host, tab_id, if (name == .addEventListener) listener else null);
        },
        .@"document.startViewTransition" => {
            var visit = Visit.begin(host, tab_id) orelse return notFound(allocator);
            defer visit.end();
            return json(allocator, try visit.tab.page.transitions.begin(allocator, arguments));
        },
        .@"transition.types", .@"transition.updateCallbackDone" => {
            const number = std.fmt.parseInt(u64, first, 10) catch return exception(allocator, "TypeError", "The first argument is the number of the transition.");
            {
                var visit = Visit.begin(host, tab_id) orelse return notFound(allocator);
                defer visit.end();
                const transitions = &visit.tab.page.transitions;
                if (name == .@"transition.types") transitions.setTypes(number, arguments[1..]) else transitions.end(number);
            }
            // The entry in front has its hint now, before the script goes on.
            host.presentFront(tab_id, .at_the_end);
        },
        .@"promise.settled" => {
            const promise = std.fmt.parseInt(u64, first, 10) catch return exception(allocator, "TypeError", "The argument is the number of the promise.");
            var visit = Visit.begin(host, tab_id) orelse return notFound(allocator);
            defer visit.end();
            visit.tab.page.refreshes.end(promise);
        },
        .@"history.back" => try form_submission.planStep(host, tab_id, -1),
        .@"history.forward" => try form_submission.planStep(host, tab_id, 1),
        .@"history.go" => try form_submission.planStep(host, tab_id, std.fmt.parseInt(i64, first, 10) catch 0),
        .@"history.pushState", .@"history.replaceState" => {
            const state = if (arguments.len > 1 and !std.mem.eql(u8, arguments[1], "null")) arguments[1] else null;
            if (state) |text| if (!try std.json.validate(allocator, text)) return exception(allocator, "DataCloneError", "The state is no JSON.");
            const cause = mock_host.Cause{ .is_from_page = true };
            const entry = try host.changeEntry(tab_id, first, state, if (name == .@"history.pushState") .push else .replace, cause);
            if (entry == null) return exception(allocator, "SecurityError", "The address is not valid, or on another site.");
        },
        .@"history.length", .@"history.state" => {
            var visit = Visit.begin(host, tab_id) orelse return notFound(allocator);
            defer visit.end();
            if (name == .@"history.length") {
                const start, const end = visit.tab.partForScripts();
                return json(allocator, end - start);
            }
            const entry = visit.tab.currentEntry() orelse return notFound(allocator);
            return .{ .value = try allocator.dupe(u8, visit.tab.history.items[entry].state orelse "null") };
        },
        .@"sessionStorage.getItem", .@"sessionStorage.removeItem", .@"sessionStorage.setItem" => {
            var visit = Visit.begin(host, tab_id) orelse return notFound(allocator);
            defer visit.end();
            const storage = &visit.tab.session_storage;
            const site = try mock_host.originOf(allocator, visit.tab.page.address());
            defer allocator.free(site);
            if (name == .@"sessionStorage.getItem") return json(allocator, storage.get(site, first));
            if (name == .@"sessionStorage.removeItem") {
                storage.remove(allocator, site, first);
            } else if (!try storage.set(allocator, site, first, if (arguments.len > 1) arguments[1] else "undefined")) {
                return exception(allocator, "QuotaExceededError", "The site keeps too much already.");
            }
        },
        .@"history.scrollRestoration" => {
            var visit = Visit.begin(host, tab_id) orelse return notFound(allocator);
            defer visit.end();
            const entry = visit.tab.currentEntry() orelse return notFound(allocator);
            const mode = &visit.tab.history.items[entry].scroll_restoration;
            if (arguments.len == 0) return json(allocator, @tagName(mode.*));
            mode.* = std.meta.stringToEnum(ScrollRestoration, first) orelse mode.*;
        },
        .@"location.assign" => try form_submission.planAddress(host, tab_id, first, .if_same, null),
        .@"location.hash" => {
            var arena_state = std.heap.ArenaAllocator.init(allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const url = blk: {
                var visit = Visit.begin(host, tab_id) orelse return notFound(allocator);
                defer visit.end();
                break :blk try arena.dupe(u8, visit.tab.page.address());
            };
            const place = requests.fragmentOf(url) orelse "";
            if (arguments.len == 0) return json(allocator, if (place.len > 0) try std.mem.concat(arena, u8, &.{ "#", place }) else "");
            const next = if (std.mem.startsWith(u8, first, "#")) first else try std.mem.concat(arena, u8, &.{ "#", first });
            const target = try addresses.resolveOnPage(arena, next, url) orelse return notFound(allocator);
            // Unlike a link, it does nothing if this is the place already. Every browser also does nothing with an empty place on an
            // address without one, although the standard wants a new entry there.
            if (!std.mem.eql(u8, target.fragment.?, place)) try form_submission.planAddress(host, tab_id, next, .if_same, null);
        },
        .@"location.replace" => try form_submission.planAddress(host, tab_id, first, .always, null),
        .@"location.reload" => try form_submission.planStep(host, tab_id, 0),
        .@"window.close" => leaving.closeByScript(host, tab_id),
        .@"window.open" => {
            const target = if (arguments.len > 1) arguments[1] else "_blank";
            const features = if (arguments.len > 2) arguments[2] else "";
            // The window itself has a name, too.
            if (target.len > 0 and form_submission.isThisTab(target)) {
                try form_submission.planAddress(host, tab_id, first, .if_same, null);
            } else if (!try host.openWindow(tab_id, first, target, features)) return exception(allocator, "SyntaxError", "The address is not valid.");
        },
        .@"window.stop" => navigations.stop(host, tab_id, .page),
        else => return notFound(allocator),
    }
    return .{ .value = try allocator.dupe(u8, "null") };
}

fn waitUntil(host: *MockHost, tab_id: TabID, node_id: NodeID) Allocator.Error!Answer {
    const allocator = host.allocator;
    var visit = Visit.begin(host, tab_id) orelse return notFound(allocator);
    defer visit.end();
    const promise = try visit.tab.page.refreshes.wait(allocator, node_id) orelse {
        return exception(allocator, "InvalidStateError", "The event is over, and none of its promises runs any more.");
    };
    return json(allocator, promise);
}

/// What the listener for `beforeunload` does: nothing, `preventDefault` or `hang`, and how many milliseconds it takes
fn readListener(words: []const []const u8) ?leaving.Listener {
    var listener = leaving.Listener{};
    if (words.len == 0) return listener;
    if (std.mem.eql(u8, words[0], "hang")) return .{ .takes_ns = null };
    if (!std.mem.eql(u8, words[0], "preventDefault")) return null;
    listener.cancels = true;
    if (words.len > 1) listener.takes_ns = (std.fmt.parseInt(u64, words[1], 10) catch return null) *| std.time.ns_per_ms;
    return listener;
}

fn json(allocator: Allocator, value: anytype) Allocator.Error!Answer {
    return .{ .value = try std.json.Stringify.valueAlloc(allocator, value, .{}) };
}

fn exception(allocator: Allocator, name: []const u8, message: []const u8) Allocator.Error!Answer {
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    return .{ .@"error" = .{ .name = owned_name, .message = try allocator.dupe(u8, message) } };
}

fn notFound(allocator: Allocator) Allocator.Error!Answer {
    return exception(allocator, "NotFoundError", "The element is not in the page.");
}

/// The exception of `requestSubmit()` for anything but a submit button of this form
fn refuseSubmitter(host: *MockHost, tab_id: TabID, form_id: NodeID, button_id: NodeID) Allocator.Error!?Answer {
    var visit = Visit.begin(host, tab_id) orelse return try notFound(host.allocator);
    defer visit.end();
    const page = visit.page();
    const button = visit.find(button_id);
    if (button == null or try page.kindOf(button.?) != .submit) return try exception(host.allocator, "TypeError", "The element is no submit button.");
    if (try page.formOf(button.?) != form_id) return try exception(host.allocator, "NotFoundError", "The button belongs to another form.");
    return null;
}

fn setCustomValidity(host: *MockHost, tab_id: TabID, node_id: NodeID, message: []const u8) Allocator.Error!void {
    {
        var visit = Visit.begin(host, tab_id) orelse return;
        defer visit.end();
        const node = visit.find(node_id) orelse return;
        const extras = try node.getExtras(host.allocator);
        extras.setCustomError(host.allocator, try form_submission.normalizeMessage(host.allocator, message));
        try form_submission.withdrawMessageLocked(host, tab_id, visit.tab, &visit.should_drain);
    }
    host.updateValidityStyles(tab_id);
}

fn emit(host: *MockHost, tab_id: TabID, op: types.RenderOp) void {
    const commit_wire = host.emitOpsSlice(tab_id, &.{op}, null, null, false) catch return;
    if (commit_wire) |bytes| host.allocator.free(bytes);
}

/// A property that only this element has: the attribute that `value` is an alias of, which does all that `value` does. Null if
/// `name` is none.
pub fn runProperty(host: *MockHost, tab_id: TabID, node_id: NodeID, name: []const u8, arguments: []const []const u8) Allocator.Error!?Answer {
    const is_alias = blk: {
        var visit = Visit.begin(host, tab_id) orelse break :blk false;
        defer visit.end();
        const node = visit.find(node_id) orelse break :blk false;
        const spec = visit.page().specOf(node) orelse break :blk false;
        break :blk spec.value_alias.len > 0 and std.mem.eql(u8, spec.value_alias, name);
    };
    if (!is_alias) return null;
    return try run(host, tab_id, node_id, .value, arguments);
}

/// A button has its value in the attribute, as in HTML.
fn setValue(host: *MockHost, tab_id: TabID, node_id: NodeID, kind: ?forms.Kind, text: []const u8) Allocator.Error!void {
    switch (kind orelse return) {
        .form, .file => return,
        .submit, .reset, .button => return emit(host, tab_id, .{ .set_attribute = .{ .node_id = node_id, .name = "value", .value = text } }),
        .text, .checkbox, .range, .select, .date, .color, .json => {},
    }
    const state = blk: {
        var visit = Visit.begin(host, tab_id) orelse return;
        defer visit.end();
        const node = visit.find(node_id) orelse return;
        const spec = visit.page().specOf(node).?;
        const time = node.ownClock(visit.tab.page.tree.clock.zone);
        const names = spec.valueNames();
        const attribute = types.KeyValue{ .key = if (names.len > 0) names[0] else "", .value = text };
        break :blk try control_values.parseValue(host.allocator, spec, node.attributes, time, attribute) orelse
            try control_values.readDefault(host.allocator, spec, node.attributes, time);
    };
    defer state.deinit(host.allocator);
    emit(host, tab_id, .{ .set_control_state = .{ .node_id = node_id, .state = state } });
}

fn readProperty(host: *MockHost, tab_id: TabID, node_id: NodeID, name: Name) Allocator.Error!Answer {
    const allocator = host.allocator;
    var visit = Visit.begin(host, tab_id) orelse return notFound(allocator);
    defer visit.end();
    const node = visit.find(node_id) orelse return notFound(allocator);
    const member = try visit.page().memberOf(node) orelse return .{ .value = try allocator.dupe(u8, "null") };
    switch (name) {
        .value => return json(allocator, try visit.page().valueOf(member)),
        .checked => return json(allocator, node.control_state == .checked and node.control_state.checked),
        .willValidate => return json(allocator, try visit.check(member) != null),
        .validationMessage => return json(allocator, if (try visit.check(member)) |found| try visit.describe(member, &found) else ""),
        .files => {
            const files = if (node.extras) |extras| extras.files else &.{};
            const records = try visit.arena.allocator().alloc(form_submission.FileRecord, files.len);
            for (files, records) |file, *record| record.* = .{ .id = file.id, .name = file.name, .type = file.media_type, .size = file.size };
            return json(allocator, records);
        },
        .validity => {
            var validity: struct {
                customError: bool = false,
                badInput: bool = false,
                valueMissing: bool = false,
                typeMismatch: bool = false,
                patternMismatch: bool = false,
                tooLong: bool = false,
                tooShort: bool = false,
                rangeUnderflow: bool = false,
                rangeOverflow: bool = false,
                stepMismatch: bool = false,
                valid: bool = true,
            } = .{};
            const found = try visit.findMistakes(member);
            inline for (comptime std.enums.values(form_checks.Mistake)) |mistake| @field(validity, @tagName(mistake)) = found.mistakes.contains(mistake);
            validity.valid = found.first() == null;
            return json(allocator, validity);
        },
        else => unreachable,
    }
}

/// The methods of `event.formData`. They only work while the page hears `formdata`.
fn changeEntries(host: *MockHost, tab_id: TabID, form_id: NodeID, name: Name, arguments: []const []const u8) Allocator.Error!Answer {
    const allocator = host.allocator;
    var visit = Visit.begin(host, tab_id) orelse return notFound(allocator);
    defer visit.end();
    const running = visit.tab.page.tree.running.getPtr(form_id);
    const submission = (if (running) |known| known.submission else null) orelse
        return exception(allocator, "InvalidStateError", "The form is not collecting its data.");
    const entries = &submission.entries;
    if (name == .entries) {
        const Shown = struct { name: []const u8, value: []const u8 };
        const shown = try visit.arena.allocator().alloc(Shown, entries.items.len);
        for (entries.items, shown) |entry, *item| {
            item.* = .{ .name = entry.name, .value = if (entry.value == .text) entry.value.text else entry.value.file.name };
        }
        return json(allocator, shown);
    }

    if (arguments.len < @as(usize, if (name == .delete) 1 else 2)) return exception(allocator, "TypeError", "An argument is missing.");
    const arena = submission.arena.allocator();
    var place: ?usize = null;
    if (name != .append) {
        // `set` takes the place of the first one, and the others go.
        var i: usize = 0;
        while (i < entries.items.len) {
            if (!std.mem.eql(u8, entries.items[i].name, arguments[0])) {
                i += 1;
                continue;
            }
            if (place == null) place = i;
            _ = entries.orderedRemove(i);
        }
    }
    if (name != .delete) try entries.insert(arena, place orelse entries.items.len, .{
        .name = try arena.dupe(u8, arguments[0]),
        .value = .{ .text = try arena.dupe(u8, arguments[1]) },
    });
    return .{ .value = try allocator.dupe(u8, "null") };
}
