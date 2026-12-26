//! What happens before a page goes (client-spec 9.5; HTML, section 7.4.2.4): it hears `beforeunload`, before the server gets a
//! request. If it cancels that and the user would lose something, the engine asks.
//!
//! Scripts run meanwhile, and the user can take any time. So nothing holds the lock of the host, and the tab keeps what should
//! happen next.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const requests = @import("requests.zig");
const form_submission = @import("form_submission.zig");
const navigations = @import("navigations.zig");
const Submission = form_submission.Submission;
const mock_host = @import("mock_host.zig");
const MockHost = mock_host.MockHost;
const TabState = mock_host.TabState;
const KeptPage = mock_host.KeptPage;
const TabID = types.TabID;

/// How long the engine waits for the script of a page
pub const PATIENCE_NS: u64 = std.time.ns_per_s;

/// What the script of a page does when it hears `beforeunload`. A test says it, because this engine runs no JavaScript.
pub const Listener = struct {
    cancels: bool = false,
    /// How long it takes. Null if the script never comes back.
    takes_ns: ?u64 = 0,
};

/// An address that leads out of the page. Nobody has asked the server for it yet.
pub const Opening = struct {
    request: *requests.Request,
    hint: types.PresentationHint,
    cause: mock_host.Cause = .{},
    /// The client tries it by itself, so there is no user to ask.
    is_without_user: bool = false,
};

/// A page that a server has sent, before the tab shows it
pub const Answer = struct {
    vml: []const u8,
    is_from_cache: bool = false,
    /// The last one, after all redirects
    request: *requests.Request,
    presentation_hint: types.PresentationHint,
    history_mode: mock_host.HistoryMode,

    /// Takes over the text, but nothing else, because the page can wait until the user has answered.
    pub fn create(allocator: Allocator, answer: Answer) Allocator.Error!*Answer {
        const self = try allocator.create(Answer);
        errdefer allocator.destroy(self);
        self.* = answer;
        self.history_mode = try answer.history_mode.clone(allocator);
        _ = answer.request.retain();
        return self;
    }

    pub fn destroy(self: *Answer, allocator: Allocator) void {
        allocator.free(self.vml);
        self.history_mode.deinit(allocator);
        self.request.release();
        allocator.destroy(self);
    }
};

/// A step to an entry that is there already, in the history or outside of it
pub const Step = struct {
    /// The ID of the entry
    to: u64,
    /// The client has named the entries that the user leaves, and they have this number. Null if that is everything that the step
    /// goes back over.
    named_for: ?u64 = null,
    /// Whether the engine can ask before it sends a form again
    consent: mock_host.Consent = .ask,
    /// Several threads can ask for steps at the same time, and the newest one counts. Null after a retry: nothing overtakes that.
    number: ?u64 = null,
    /// Who wants it: a script with `history.back()`, `history.go()` or `history.forward()`, or the client
    cause: mock_host.Cause = .{},
};

pub const Reload = struct {
    /// Whether the engine can ask before it sends a form again
    consent: mock_host.Consent,
    /// Who wants it: a script with `location.reload()`, or the client
    cause: mock_host.Cause = .{},
};

/// What leads out of a page
pub const Next = union(enum) {
    open: Opening,
    /// A form with `post`. Its data cannot be taken back, so nobody reads its files yet.
    send: *Submission,
    /// A page that is already there, because a test has given it, or because it has waited for the user
    show: *Answer,
    reload: Reload,
    step: Step,
    close,

    pub fn destroy(self: Next, allocator: Allocator) void {
        switch (self) {
            .open => |opening| opening.request.release(),
            .send => |submission| submission.destroy(),
            .show => |answer| answer.destroy(allocator),
            .reload, .step, .close => {},
        }
    }

    /// The client tries it by itself, so there is no user to ask.
    fn isWithoutUser(self: Next) bool {
        return switch (self) {
            .open => |opening| opening.is_without_user,
            .reload => |reload| reload.consent == .never_ask,
            .step => |step| step.consent == .never_ask,
            .send, .show, .close => false,
        };
    }
};

/// Something leads out of a page, but the page or the user still has to agree.
pub const Departure = struct {
    /// Tells it from a later one.
    number: u64,
    next: Next,
    is_from_page: bool,
    state: union(enum) {
        /// The script of the page runs. If it does not come back in time, it counts as if there were none.
        heard: struct {
            gives_up_at_ns: u64,
            /// When the script comes back, if that is known
            returns: ?struct { at_ns: u64, is_cancelled: bool } = null,
        },
        /// The user has to answer this dialog.
        asked: u64,
    },
    /// What the tab has loaded meanwhile. The page has agreed to be left for it before. So it comes if the user stays now.
    held: ?*Answer = null,

    /// The number of the step about which the user is asked. Until the answer comes, the entries that it leaves keep this number.
    pub fn stepInQuestion(self: *const Departure) ?u64 {
        return if (self.state == .asked and self.next == .step) self.next.step.named_for else null;
    }

    pub fn deinit(self: *Departure, allocator: Allocator) void {
        self.next.destroy(allocator);
        if (self.held) |answer| answer.destroy(allocator);
    }
};

/// Lets the page hear `beforeunload`, asks the user if it wants that, and then does `next`. Takes over `next`.
pub fn leave(host: *MockHost, tab_id: TabID, next: Next, is_from_page: bool) void {
    if (prepare(host, tab_id, next, is_from_page)) |agreed| goOn(host, tab_id, agreed);
}

/// The first part of `leave`. It returns what can happen right now, because nobody has to agree or everybody has. That can also
/// be something newer than `next`.
pub fn prepare(host: *MockHost, tab_id: TabID, next: Next, is_from_page: bool) ?Next {
    const number = blk: {
        host.mutex.lock();
        var should_drain = false;
        defer if (should_drain) host.drainDeliveriesLoop();
        defer host.mutex.unlock();
        const known_tab = if (host.is_shutdown) null else host.tabs.getPtr(tab_id);
        const tab = known_tab orelse {
            next.destroy(host.allocator);
            return null;
        };
        if (next == .step and tab.isOvertaken(next.step)) return null;
        if (tab.departure) |*departure| {
            interruptLocked(host, tab_id, tab, departure, next, is_from_page, &should_drain);
            return null;
        }
        if (is_from_page and next != .close and !navigations.canPageEnd(tab)) {
            refuseLocked(host, tab_id, next, "the app loads another page already", &should_drain) catch {};
            next.destroy(host.allocator);
            return null;
        }
        if (next == .step and !is_from_page) tab.takeOver(next.step);
        tab.page.has_cancelled = false;
        if (!isAnybodyInterested(host, tab)) return agreeLocked(tab, next);
        host.last_departure +%= 1;
        tab.departure = .{
            .number = host.last_departure,
            .next = next,
            .is_from_page = is_from_page,
            .state = .{ .heard = .{ .gives_up_at_ns = host.nowLocked() +| PATIENCE_NS } },
        };
        // The page in front can stay, and the user leaves only others with the step. Then it hears nothing.
        if (next == .step) if (tab.entryWithID(next.step.to)) |entry| if (tab.isInFront(entry)) {
            tab.departure.?.state.heard.returns = .{ .at_ns = host.nowLocked(), .is_cancelled = false };
            return decideLocked(host, tab_id, tab, &should_drain);
        };
        break :blk host.last_departure;
    };
    const is_cancelled = host.fireEvent(tab_id, &.{ .name = "beforeunload", .node_id = 0 });

    host.mutex.lock();
    var should_drain = false;
    defer if (should_drain) host.drainDeliveriesLoop();
    defer host.mutex.unlock();
    // Meanwhile, the tab can be gone, or the second can be over.
    const tab = host.tabs.getPtr(tab_id) orelse return null;
    const departure = if (tab.departure) |*known| known else return null;
    if (departure.number != number or departure.state != .heard) return null;
    // Without a listener, nobody can cancel the event.
    const listener = tab.page.unload_listener orelse Listener{};
    if (listener.takes_ns) |time| departure.state.heard.returns = .{
        .at_ns = host.nowLocked() +| time,
        .is_cancelled = tab.page.unload_listener != null and (is_cancelled or listener.cancels),
    };
    return decideLocked(host, tab_id, tab, &should_drain);
}

/// A page has come while something newer leads out of the one in front. It waits until that is settled. Returns false if it can be
/// shown now. Otherwise this takes over `answer`.
pub fn hold(host: *MockHost, tab_id: TabID, answer: *Answer) bool {
    host.mutex.lock();
    defer host.mutex.unlock();
    const tab = host.tabs.getPtr(tab_id) orelse return false;
    const departure = if (tab.departure) |*known| known else return false;
    if (!tab.isUnderWay(answer.history_mode.navigation().?) or departure.held != null) return false;
    departure.held = answer;
    return true;
}

/// A script wants to go somewhere, but something else comes first.
fn refuseLocked(host: *MockHost, tab_id: TabID, next: Next, why: []const u8, should_drain: *bool) Allocator.Error!void {
    const url = switch (next) {
        .open => |opening| try opening.request.publicURL(host.allocator),
        .send => |submission| try host.allocator.dupe(u8, submission.url),
        .show, .reload, .step, .close => return,
    };
    defer host.allocator.free(url);
    const message = try std.fmt.allocPrint(host.allocator, "Nothing goes to {s}, because {s}.", .{ url, why });
    defer host.allocator.free(message);
    try host.sendLocked(tab_id, .console, mock_host.encodeConsole(host.allocator, tab_id, .@"error", message), should_drain);
}

/// Something else leads out of the page before the last thing has been settled.
fn interruptLocked(host: *MockHost, tab_id: TabID, tab: *TabState, departure: *Departure, next: Next, is_from_page: bool, should_drain: *bool) void {
    if (departure.state == .heard and !is_from_page) {
        // The newest wish of the user counts, and it has a second of its own.
        if (next == .step) tab.takeOver(next.step);
        departure.next.destroy(host.allocator);
        departure.next = next;
        departure.is_from_page = false;
        departure.state.heard.gives_up_at_ns = host.nowLocked() +| PATIENCE_NS;
        return;
    }
    if (is_from_page) refuseLocked(host, tab_id, next, "the user has to answer first whether to leave the page", should_drain) catch {};
    // The client can have gone back already.
    if (next == .step) host.sendEntryLocked(tab_id, tab, .same_document_traverse, should_drain) catch {};
    next.destroy(host.allocator);
}

/// With this step, the user stays on the page after all. So nobody has to agree any more to what has led out of it.
pub fn stayOnPageLocked(host: *MockHost, tab_id: TabID, tab: *TabState, step: Step, should_drain: *bool) void {
    tab.takeOver(step);
    const departure = if (tab.departure) |known| known else return;
    if (departure.state != .heard) return;
    tab.departure = null;
    dropLocked(host, tab_id, tab, departure.held, .{ .step = step }, should_drain);
    departure.next.destroy(host.allocator);
}

/// Without a script or a page that has cancelled the event before, nothing can hold the user.
pub fn isAnybodyInterested(host: *const MockHost, tab: *const TabState) bool {
    if (tab.currentEntry() == null) return false;
    if (host.event_hook_box != null or tab.page.unload_listener != null) return true;
    return for (tab.kept_pages.values()) |kept| {
        if (kept.page.has_cancelled) break true;
    } else false;
}

/// The script of the page has come back, or its time is over. Returns what can happen now.
fn decideLocked(host: *MockHost, tab_id: TabID, tab: *TabState, should_drain: *bool) ?Next {
    const departure = &tab.departure.?;
    const heard = departure.state.heard;
    const now = host.nowLocked();
    const next, const held = .{ departure.next, departure.held };
    const is_in_time = heard.returns != null and heard.returns.?.at_ns <= heard.gives_up_at_ns;
    const is_over = now >= if (is_in_time) heard.returns.?.at_ns else heard.gives_up_at_ns;
    tab.page.has_cancelled = is_over and is_in_time and heard.returns.?.is_cancelled;
    const asker = findAsker(tab, next) orelse {
        // If a page below it asks, nobody has to wait for this one.
        if (!is_over) return null;
        warnLocked(host, tab_id, tab, next, if (is_in_time) .user_has_done_nothing else .too_late, should_drain);
        tab.departure = null;
        dropLocked(host, tab_id, tab, held, next, should_drain);
        return agreeLocked(tab, next);
    };
    const is_repeated = departure.is_from_page and tab.page.has_refused;
    if (is_repeated) {
        const message = "The page stays, because the user has just said so. A script can ask again after the next tap.";
        host.sendLocked(tab_id, .console, mock_host.encodeConsole(host.allocator, tab_id, .@"error", message), should_drain) catch {};
    } else if (!next.isWithoutUser()) {
        if (askLocked(host, tab_id, tab, asker, should_drain)) return null else |_| {}
    }
    tab.departure = null;
    return stayLocked(host, tab_id, tab, next, held, should_drain);
}

/// The page about which the user has to be asked, or null if nothing gets lost. The one in front comes first.
fn findAsker(tab: *const TabState, next: Next) ?*const mock_host.Page {
    if (tab.page.has_cancelled and tab.page.is_touched and losesPage(tab, next, tab.page.number)) return &tab.page;
    var nearest: ?*const KeptPage = null;
    for (tab.kept_pages.values()) |kept| {
        if (!tab.canAsk(kept) or !losesPage(tab, next, kept.page.number)) continue;
        if (nearest == null or placeOf(tab, kept) > placeOf(tab, nearest.?)) nearest = kept;
    }
    return if (nearest) |kept| &kept.page else null;
}

/// How near a covered page is to the user. One outside of the history is the last.
fn placeOf(tab: *const TabState, kept: *const KeptPage) i64 {
    return if (tab.firstEntryOf(kept.page.number)) |place| @intCast(place) else -1;
}

/// Whether the user can come back to a page now, but not after this
fn losesPage(tab: *const TabState, next: Next, page_number: u64) bool {
    var has_entry = false;
    for (tab.allEntries()) |entries| for (entries) |*entry| {
        if (entry.page_number != page_number or entry.is_left) continue;
        const is_left = switch (next) {
            .open => |opening| isLeftFor(tab, entry, opening.hint),
            .send => |submission| isLeftFor(tab, entry, submission.hint()),
            .show => |answer| isLeftFor(tab, entry, answer.presentation_hint),
            .reload => tab.isInFront(entry),
            .step => |step| tab.isLeftBy(step, entry),
            .close => true,
        };
        if (!is_left) return false;
        has_entry = true;
    };
    return has_entry;
}

/// Whether the user leaves this entry when a new page comes with `hint`
fn isLeftFor(tab: *const TabState, entry: *const mock_host.HistoryEntry, hint: types.PresentationHint) bool {
    return switch (hint) {
        .none => tab.isInFront(entry),
        // Only this entry goes. The page can have others, whose address a script has changed.
        .replace => entry == &tab.history.items[tab.currentEntry().?],
        .pop_to_root => true,
        // The page is still there, below the new one.
        .push, .sheet, .full_screen_cover => false,
    };
}

/// Whether the user leaves a covered page with this step that has cancelled the event
pub fn losesCoveredPage(tab: *const TabState, step: Step) bool {
    return for (tab.kept_pages.values()) |kept| {
        if (kept.page.has_cancelled and losesPage(tab, .{ .step = step }, kept.page.number)) break true;
    } else false;
}

fn askLocked(host: *MockHost, tab_id: TabID, tab: *TabState, asker: *const mock_host.Page, should_drain: *bool) Allocator.Error!void {
    const origin = try mock_host.originOf(host.allocator, asker.document.url);
    defer host.allocator.free(origin);
    const id = host.nextRequestIDLocked();
    const dialog = types.DialogRequest{ .id = id, .tab_id = tab_id, .kind = .before_unload, .origin = origin, .message = "" };
    if (host.delegate_box != null) try host.pending_deliveries.ensureUnusedCapacity(host.allocator, 1);
    const payload = try mock_host.encodeDialogRequest(host.allocator, &dialog);
    tab.page.pending_requests.put(host.allocator, .{ .kind = .dialog, .id = id }, {}) catch |err| {
        host.allocator.free(payload);
        return err;
    };
    tab.departure.?.state = .{ .asked = id };
    try host.sendLocked(tab_id, .dialog_request, payload, should_drain);
}

/// The user has answered the question with this number. Returns false if it was another one.
pub fn takeAnswer(host: *MockHost, tab_id: TabID, request_id: u64, is_accepted: bool) bool {
    const next = blk: {
        host.mutex.lock();
        var should_drain = false;
        defer if (should_drain) host.drainDeliveriesLoop();
        defer host.mutex.unlock();
        const tab = host.tabs.getPtr(tab_id) orelse return false;
        const departure = tab.departure orelse return false;
        if (departure.state != .asked or departure.state.asked != request_id) return false;
        tab.departure = null;
        if (is_accepted) {
            var next = departure.next;
            dropLocked(host, tab_id, tab, departure.held, next, &should_drain);
            if (next == .step) {
                // It is new again, so nothing from before the answer overtakes it.
                tab.last_step += 1;
                next.step.number = tab.last_step;
            }
            break :blk agreeLocked(tab, next);
        }
        tab.page.has_refused = true;
        break :blk stayLocked(host, tab_id, tab, departure.next, departure.held, &should_drain);
    };
    if (next) |agreed| goOn(host, tab_id, agreed);
    return true;
}

/// The user goes to `next`, so what has waited does not come any more.
fn dropLocked(host: *MockHost, tab_id: TabID, tab: *TabState, held: ?*Answer, next: Next, should_drain: *bool) void {
    const late = held orelse return;
    late.destroy(host.allocator);
    navigations.supersedeLocked(host, tab_id, tab, if (next == .step) .step else .new_page, should_drain);
}

/// The page stays. Takes over `next` and `held`, and returns what still has to happen.
fn stayLocked(host: *MockHost, tab_id: TabID, tab: *TabState, next: Next, held: ?*Answer, should_drain: *bool) ?Next {
    // The client can have gone back already.
    if (next == .step) host.sendEntryLocked(tab_id, tab, .same_document_traverse, should_drain) catch {};
    next.destroy(host.allocator);
    return .{ .show = held orelse return null };
}

/// Everybody has agreed. From here on, the next step counts from this one, until `goOn` is done with it.
fn agreeLocked(tab: *TabState, next: Next) Next {
    if (next == .step) tab.holdStep(next.step);
    return next;
}

/// Does what everybody has agreed to.
pub fn goOn(host: *MockHost, tab_id: TabID, next: Next) void {
    switch (next) {
        .open => |opening| {
            defer opening.request.release();
            host.loadPage(tab_id, opening.request, opening.hint, opening.cause);
        },
        .send => |submission| form_submission.readAndSend(host, tab_id, submission) catch {},
        .show => |page| {
            defer page.destroy(host.allocator);
            host.showAnswer(tab_id, page);
        },
        .reload => |reload| host.loadAgain(tab_id, reload),
        .step => |step| {
            defer host.letGoOfStep(tab_id, step);
            host.traverse(tab_id, step);
        },
        .close => host.closeNow(tab_id, .agreed),
    }
}

/// The clock has moved. Goes on with everything whose time has come.
pub fn checkClock(host: *MockHost) void {
    while (true) {
        host.mutex.lock();
        var should_drain = false;
        var tabs = host.tabs.iterator();
        const due = while (tabs.next()) |entry| {
            const departure = entry.value_ptr.departure orelse continue;
            if (departure.state != .heard) continue;
            const number = departure.number;
            const next = decideLocked(host, entry.key_ptr.*, entry.value_ptr, &should_drain);
            const is_open = if (entry.value_ptr.departure) |still| still.number == number and still.state == .heard else false;
            if (!is_open) break .{ entry.key_ptr.*, next };
        } else null;
        host.mutex.unlock();
        if (should_drain) host.drainDeliveriesLoop();
        const tab_id, const next = due orelse return;
        if (next) |agreed| goOn(host, tab_id, agreed);
    }
}

/// Why the user loses a page
pub const Reason = enum { user_has_done_nothing, too_late, client_does_not_ask, client_has_forgotten, script_leaves_all, too_many_entries, memory };

/// If a page has cancelled the event and goes without a question, its author wants to know why.
fn warnLocked(host: *MockHost, tab_id: TabID, tab: *TabState, next: Next, reason: Reason, should_drain: *bool) void {
    const is_too_late = reason == .too_late and tab.page.unload_listener != null;
    if ((is_too_late or tab.page.has_cancelled) and losesPage(tab, next, tab.page.number)) warnAboutLocked(host, tab_id, &tab.page, reason, should_drain);
    for (tab.kept_pages.values()) |kept| {
        if (!kept.page.has_cancelled or !losesPage(tab, next, kept.page.number)) continue;
        warnAboutLocked(host, tab_id, &kept.page, .user_has_done_nothing, should_drain);
    }
}

pub fn warnAboutLocked(host: *MockHost, tab_id: TabID, page: *const mock_host.Page, reason: Reason, should_drain: *bool) void {
    const why = switch (reason) {
        .user_has_done_nothing => "because the user has done nothing on the page",
        .too_late => "because the page has not answered to beforeunload within one second",
        .client_does_not_ask => "because the app has closed the window without a question",
        .client_has_forgotten => "because the app does not show the page any more",
        .script_leaves_all => "because a script of another page has gone back to the start with popToRoot",
        .too_many_entries => "because there were too many entries outside of the history",
        .memory => "because there was no memory left for the page",
    };
    const message = std.fmt.allocPrint(host.allocator, "Nobody was asked before leaving {s}, {s}.", .{ page.document.url, why }) catch return;
    defer host.allocator.free(message);
    host.sendLocked(tab_id, .console, mock_host.encodeConsole(host.allocator, tab_id, .warning, message), should_drain) catch {};
}

/// A script of the page starts to listen for `beforeunload`, or stops.
pub fn setListener(host: *MockHost, tab_id: TabID, listener: ?Listener) void {
    host.mutex.lock();
    var should_drain = false;
    if (host.tabs.getPtr(tab_id)) |tab| {
        tab.page.unload_listener = listener;
        updateLocked(host, tab_id, tab, &should_drain);
    }
    host.mutex.unlock();
    if (should_drain) host.drainDeliveriesLoop();
}

/// `window.close()`. Only the client knows which windows a script can close.
pub fn closeByScript(host: *MockHost, tab_id: TabID) void {
    host.mutex.lock();
    const is_closable = if (host.tabs.getPtr(tab_id)) |tab| tab.is_script_closable else return host.mutex.unlock();
    host.mutex.unlock();
    if (is_closable) return leave(host, tab_id, .close, true);
    host.emitConsole(tab_id, .@"error", "window.close() does nothing, because the app does not let a script close this window.");
}

/// Tells the client which page can ask before the user leaves it, if that has changed. It needs to know that beforehand,
/// because a swipe begins before anybody can ask.
pub fn updateLocked(host: *MockHost, tab_id: TabID, tab: *TabState, should_drain: *bool) void {
    const entry = entryThatCanAsk(tab);
    if (tab.sent_entry_that_can_ask == entry) return;
    const payload = mock_host.encodeBeforeUnload(host.allocator, &.{ .tab_id = tab_id, .entry_index = entry }) catch return;
    host.sendLocked(tab_id, .before_unload, payload, should_drain) catch {};
    tab.sent_entry_that_can_ask = entry;
}

/// What the client gets instead of an entry if the page that can ask is outside of the history. So it is after the entry in
/// front, and no step back goes over it.
const OUTSIDE = std.math.maxInt(i32);

/// The first entry of the page that is nearest to the user, or -1 if none can ask
fn entryThatCanAsk(tab: *const TabState) i32 {
    const current = tab.currentEntry() orelse return -1;
    if (tab.page.unload_listener != null and tab.page.is_touched) return tab.clientIndex(tab.firstEntryOf(tab.page.number).?);
    var below: ?usize = null;
    // Such as a page in another stack
    var after: ?usize = null;
    var none: i32 = -1;
    for (tab.kept_pages.values()) |kept| {
        if (!tab.canAsk(kept)) continue;
        const first = tab.firstEntryOf(kept.page.number) orelse {
            none = OUTSIDE;
            continue;
        };
        if (first < current) below = @max(below orelse 0, first) else after = @min(after orelse first, first);
    }
    return tab.clientIndex(below orelse after orelse return none);
}

// ============================================================================
// Tests
// ============================================================================

const TestApp = @import("test_app.zig").TestApp;

const leaving_page = "<WebForm id=\"form\" method=\"post\" action=\"/next\"><TextField id=\"name\" name=\"a\" value=\"1\"/><Button id=\"go\" type=\"submit\"/>" ++
    "<Button id=\"there\" type=\"submit\" formaction=\"/send\"/></WebForm>";
const question = "> question before_unload from https://app.example\n";
const asks = "beforeunload window\n" ++ question;

/// `/next` lies on top of the first page. The user has done something on both, and both cancel the event.
fn openTwoPages() !*TestApp {
    const app = try TestApp.open(leaving_page);
    errdefer app.close();
    app.host.setTime(0);
    app.shows_history = true;
    app.is_page_listening = true;
    app.host.tabs.getPtr(app.tab_id).?.is_script_closable = true;
    for (0..2) |i| {
        if (i == 1) {
            app.answers = &.{.{ .body = leaving_page }};
            app.push("/next");
        }
        app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
        app.press("name");
    }
    try app.expectLog("> can ask: 0\nclick name\nbeforeunload window\nGET https://app.example/next \n> page https://app.example/next at 1 push\n> can ask: 1\nclick name\n");
    return app;
}

const Row = struct {
    does: *const fn (app: *TestApp) void,
    /// What happens before the question, or instead of it
    first: []const u8,
    /// What happens after a yes. Null if nobody is asked
    yes: ?[]const u8 = null,
    no: []const u8 = "",
    /// The page below has cancelled the event, too, so nobody waits for the one in front.
    asks_about_both: bool = false,
};

const Actions = struct {
    fn push(app: *TestApp) void {
        app.push("/done");
    }
    fn link(app: *TestApp) void {
        app.go("/done");
    }
    fn linkToPlace(app: *TestApp) void {
        app.go("/next#there");
    }
    fn linkToItself(app: *TestApp) void {
        app.host.navigate(app.tab_id, "https://app.example/next", .none);
    }
    fn formToItself(app: *TestApp) void {
        app.press("go");
    }
    fn formToAnother(app: *TestApp) void {
        app.press("there");
    }
    fn replace(app: *TestApp) void {
        app.runOnWindow(.@"location.replace", &.{"/done"});
    }
    fn assign(app: *TestApp) void {
        app.runOnWindow(.@"location.assign", &.{"/done"});
    }
    fn hint(comptime name: types.PresentationHint) *const fn (*TestApp) void {
        return struct {
            fn run(app: *TestApp) void {
                _ = app.host.loadVMLWithHint(app.tab_id, "https://app.example/done", "<Text/>", name, false) catch {};
            }
        }.run;
    }
    fn back(app: *TestApp) void {
        app.host.goHistory(app.tab_id, -1);
    }
    fn historyBack(app: *TestApp) void {
        app.runOnWindow(.@"history.back", &.{});
    }
    fn goToAnotherStack(app: *TestApp) void {
        app.returnTo("/", &.{});
    }
    fn goBackInStack(app: *TestApp) void {
        app.returnTo("/", &.{"/next"});
    }
    fn reload(app: *TestApp) void {
        app.host.reload(app.tab_id);
    }
    fn locationReload(app: *TestApp) void {
        app.runOnWindow(.@"location.reload", &.{});
    }
    fn close(app: *TestApp) void {
        app.host.closeTab(app.tab_id, true);
    }
    fn windowClose(app: *TestApp) void {
        app.runOnWindow(.@"window.close", &.{});
    }
    fn closeWithoutAsking(app: *TestApp) void {
        app.host.closeTab(app.tab_id, false);
    }
    fn pushState(app: *TestApp) void {
        app.runOnWindow(.@"history.pushState", &.{"/next?page=2"});
    }
    fn linkToAnotherSite(app: *TestApp) void {
        app.host.navigate(app.tab_id, "https://bank.example/", .none);
    }
    fn answer(comptime response: types.RouteResponse) *const fn (*TestApp) void {
        return struct {
            fn run(app: *TestApp) void {
                app.answers = &.{response};
                app.host.navigate(app.tab_id, "https://app.example/next", .none);
            }
        }.run;
    }
};

const hears = "beforeunload window\n";
const get_done = "GET https://app.example/done \n";
const get_next = "GET https://app.example/next \n";
const done_in_place = "> page https://app.example/done at 2 \n> can ask: 0\n";
const done_instead = "> page https://app.example/done at 1 replace\n> can ask: 0\n";
const back_again = "> page again https://app.example/ at 0 \n> can ask: 0\n";
const stays = "> still the page https://app.example/next at 1 \n";
/// Each row of the table in section 9.5
const rows = [_]Row{
    // Another page comes on top of it.
    .{ .does = Actions.push, .first = hears ++ get_done ++ "> page https://app.example/done at 2 push\n" },
    .{ .does = Actions.hint(.push), .first = hears ++ "> page https://app.example/done at 2 push\n" },
    .{ .does = Actions.hint(.sheet), .first = hears ++ "> page https://app.example/done at 2 sheet\n" },
    // Another page takes its place on the screen. The server only hears of it after a yes.
    .{ .does = Actions.link, .first = asks, .yes = get_done ++ done_in_place },
    .{ .does = Actions.assign, .first = asks, .yes = get_done ++ done_in_place },
    .{ .does = Actions.hint(.none), .first = asks, .yes = done_in_place },
    .{ .does = Actions.formToAnother, .first = "click there\nsubmit form by there\nformdata form\n" ++ asks, .yes = "POST https://app.example/send a=1\n> page https://app.example/send at 2 \n> can ask: 0\n" },
    .{ .does = Actions.formToItself, .first = "click go\nsubmit form by go\nformdata form\n" ++ asks, .yes = "POST https://app.example/next a=1\n> page https://app.example/next at 2 \n> can ask: 0\n" },
    // It also takes its place in the history.
    .{ .does = Actions.linkToItself, .first = asks, .yes = get_next ++ "> page https://app.example/next at 1 replace\n> can ask: 0\n" },
    .{ .does = Actions.replace, .first = asks, .yes = get_done ++ done_instead },
    .{ .does = Actions.hint(.replace), .first = asks, .yes = done_instead },
    .{ .does = Actions.hint(.pop_to_root), .first = asks, .yes = "> page https://app.example/done at 0 pop_to_root\n> can ask: -1\n", .asks_about_both = true },
    // The page stays, but nobody knows that before the answer is there.
    .{ .does = Actions.answer(.{ .status = 204 }), .first = asks, .yes = get_next },
    .{ .does = Actions.answer(.{ .status = 500 }), .first = asks, .yes = get_next ++ "> failure 500 https://app.example/next: The answer has no VML page: https://app.example/next\n" },
    .{ .does = Actions.answer(.{ .body = "<Text>" }), .first = asks, .yes = get_next ++ "> console: Malformed XML document\n> failure null https://app.example/next: Malformed XML document\n" },
    // The user goes back.
    .{ .does = Actions.back, .first = asks, .yes = back_again, .no = stays },
    .{ .does = Actions.historyBack, .first = asks, .yes = back_again, .no = stays },
    .{ .does = Actions.goBackInStack, .first = asks, .yes = back_again, .no = stays },
    .{ .does = Actions.goToAnotherStack, .first = hears ++ back_again },
    // The page loads again.
    .{ .does = Actions.reload, .first = asks, .yes = get_next ++ "> page https://app.example/next at 1 \n> can ask: 0\n" },
    .{ .does = Actions.locationReload, .first = asks, .yes = get_next ++ "> page https://app.example/next at 1 \n> can ask: 0\n" },
    // The window closes.
    .{ .does = Actions.close, .first = asks, .yes = "> the tab is gone\n", .asks_about_both = true },
    .{ .does = Actions.windowClose, .first = asks, .yes = "> the tab is gone\n", .asks_about_both = true },
    .{ .does = Actions.closeWithoutAsking, .first = "> console: Nobody was asked before leaving https://app.example/, because the app has closed the window without a question.\n> the tab is gone\n" },
    // The page stays.
    .{ .does = Actions.pushState, .first = "> the same page is now https://app.example/next?page=2 at 2 \n" },
    .{ .does = Actions.linkToPlace, .first = "> the same page is now https://app.example/next#there at 2 \npopstate window\nhashchange window\n" },
    .{ .does = Actions.linkToAnotherSite, .first = "> open https://bank.example/ in the browser\n" },
};

test "every step out of a page, who hears it, and who is asked" {
    for (rows, 1..) |row, number| {
        for ([_]?bool{ null, false, true }) |is_accepted| {
            errdefer std.debug.print("in row {d} with {any}\n", .{ number, is_accepted });
            const app = try openTwoPages();
            defer app.close();
            app.answers = &.{};
            row.does(app);
            try app.expectLog(row.first);
            const wants_to_leave = is_accepted orelse continue;
            const yes = row.yes orelse break;
            app.answerQuestion(wants_to_leave);
            try app.expectLog(if (wants_to_leave) yes else row.no);
            // A second answer counts for nothing.
            app.answerQuestion(true);
            try app.expectLog("");
        }
    }
}

test "a page that does not answer cannot hold the user for longer than a second" {
    const late = "> console: Nobody was asked before leaving https://app.example/next, because the page has not answered to beforeunload within one second.\n";
    for (rows, 1..) |row, number| {
        errdefer std.debug.print("in row {d}\n", .{number});
        const app = try openTwoPages();
        defer app.close();
        app.answers = &.{};
        app.runOnWindow(.addEventListener, &.{ "beforeunload", "hang" });
        row.does(app);
        const end = std.mem.indexOf(u8, row.first, hears) orelse {
            try app.expectLog(row.first);
            continue;
        };
        if (row.asks_about_both) {
            try app.expectLog(row.first);
            app.answerQuestion(true);
            try app.expectLog(row.yes.?);
            continue;
        }
        try app.expectLog(row.first[0 .. end + hears.len]);
        app.host.advanceClock(999);
        try app.expectLog("");
        app.host.advanceClock(1);
        const rest = row.yes orelse row.first[end + hears.len ..];
        // Now that another page is on top of it, it cannot ask any more, but the one below can.
        const is_covered = row.yes == null and std.mem.indexOf(u8, rest, " at 2 ") != null;
        const parts = [_][]const u8{ if (row.yes != null) late else "", rest, if (is_covered) "> can ask: 0\n" else "" };
        const expected = try std.mem.concat(std.testing.allocator, u8, &parts);
        defer std.testing.allocator.free(expected);
        try app.expectLog(expected);
        app.host.advanceClock(5000);
        try app.expectLog("");
    }
}

test "the user is asked only if a page would lose something, and once for all of them" {
    const app = try openTwoPages();
    defer app.close();
    const why = "> console: Nobody was asked before leaving https://app.example/next, because the user has done nothing on the page.\n";
    // Nobody has touched the page since it has loaded.
    app.answers = &([_]types.RouteResponse{.{ .body = leaving_page }} ** 2);
    app.host.reload(app.tab_id);
    app.answerQuestion(true);
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
    app.log.clearRetainingCapacity();
    app.host.reload(app.tab_id);
    try app.expectLog(hears ++ why ++ get_next ++ "> page https://app.example/next at 1 \n");

    // The page only listens, and cancels nothing. The one below still asks when the window closes.
    app.runOnWindow(.addEventListener, &.{"beforeunload"});
    app.press("name");
    try app.expectLog("> can ask: 1\nclick name\n");
    app.host.closeTab(app.tab_id, true);
    try app.expectLog(asks);
    app.answerQuestion(false);
    app.runOnWindow(.removeEventListener, &.{"beforeunload"});
    try app.expectLog("> can ask: 0\n");

    // What does not lead out of the page still works while the question is open, and everything else does not.
    app.host.closeTab(app.tab_id, true);
    app.log.clearRetainingCapacity();
    app.host.closeTab(app.tab_id, true);
    app.host.reload(app.tab_id);
    app.host.navigate(app.tab_id, "https://app.example/done", .none);
    app.runOnWindow(.@"window.close", &.{});
    app.runOnWindow(.@"location.assign", &.{"/done"});
    app.press("there");
    app.runOnWindow(.@"history.pushState", &.{"/next?page=2"});
    app.host.goHistory(app.tab_id, -1);
    app.host.goHistory(app.tab_id, -1);
    try app.expectLog("> console: Nothing goes to https://app.example/done, because the user has to answer first whether to leave the page.\n" ++
        "click there\nsubmit form by there\nformdata form\n" ++
        "> console: Nothing goes to https://app.example/send, because the user has to answer first whether to leave the page.\n" ++
        "> the same page is now https://app.example/next?page=2 at 2 \n> still the page https://app.example/next at 1 \npopstate window\n" ++ stays);
    app.host.closeTab(app.tab_id, false);
    try app.expectLog("> forget the dialog\n> console: Nobody was asked before leaving https://app.example/, because the app has closed the window without a question.\n> the tab is gone\n");
    app.answerQuestion(true);
    try app.expectLog("");
}

test "a step counts from the one before, also while the script of the page still runs" {
    const Case = struct { steps: []const i64, leads_to: []const u8 };
    for ([_]Case{
        .{ .steps = &.{ -1, -1 }, .leads_to = "> page again https://app.example/ at 0 \n" },
        .{ .steps = &.{ -1, -1, -1 }, .leads_to = "> page again https://app.example/ at 0 \n" },
        .{ .steps = &.{ -2, 1 }, .leads_to = "> page again https://app.example/next at 1 \n" },
        .{ .steps = &.{ -1, -1, 1 }, .leads_to = "> page again https://app.example/next at 1 \n" },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case.steps});
        const app = try TestApp.open("<Text/>");
        defer app.close();
        app.host.setTime(0);
        app.shows_history = true;
        app.go("/next");
        app.go("/done");
        app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault", "900" });
        app.log.clearRetainingCapacity();
        for (case.steps) |delta| app.host.goHistory(app.tab_id, delta);
        try app.expectLog("");
        app.host.advanceClock(900);
        const warning = "> console: Nobody was asked before leaving https://app.example/done, because the user has done nothing on the page.\n";
        try std.testing.expectStringStartsWith(app.log.items, warning);
        try std.testing.expectEqualStrings(case.leads_to, app.log.items[warning.len..]);
    }
}

test "nobody is asked if the user goes back, but then stays on the page after all" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.host.setTime(0);
    app.shows_history = true;
    app.go("/next");
    app.go("/done");
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault", "900" });
    app.pressAnyKey();
    app.log.clearRetainingCapacity();
    const back_and_forward = [_]i64{ -1, 1 };
    for (back_and_forward) |delta| app.host.goHistory(app.tab_id, delta);
    try app.expectLog("> still the page https://app.example/done at 2 \n");
    app.host.advanceClock(5000);
    try app.expectLog("");
    // The next step counts from this page again.
    for (back_and_forward ++ .{-1}) |delta| app.host.goHistory(app.tab_id, delta);
    try app.expectLog("> still the page https://app.example/done at 2 \n");
    app.host.advanceClock(900);
    app.answerQuestion(true);
    try app.expectLog(question ++ "> page again https://app.example/next at 1 \n> can ask: -1\n");
}

test "a step also counts from one that has waited and is just going on" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.host.setTime(0);
    for ([_][]const u8{ "/next", "/done", "/send" }) |path| app.go(path);
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault", "900" });
    // The warning for the author comes when the page has answered, right before the step leads to the other page.
    const Client = struct {
        app: *TestApp,
        has_stepped: bool = false,
        entry_index: i32 = -1,

        fn onMessage(ctx: ?*anyopaque, kind: mock_host.EventKind, _: TabID, payload: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (kind == .console and !self.has_stepped) {
                self.has_stepped = true;
                self.app.host.goHistory(self.app.tab_id, -1);
            }
            if (kind != .navigation) return;
            var dec = @import("wire.zig").Decoder.init(payload);
            var event = dec.readNavigationEvent(std.testing.allocator) catch unreachable;
            defer event.deinit(std.testing.allocator);
            self.entry_index = event.entry_index;
        }
    };
    var client = Client{ .app = app };
    try app.host.setDelegate(.{ .zig = .{ .func = Client.onMessage, .ctx = &client } });
    app.host.goHistory(app.tab_id, -1);
    // The page answers to each of the two steps.
    for (0..2) |_| app.host.advanceClock(900);
    try std.testing.expectEqual(1, client.entry_index);
    try std.testing.expectEqual(null, app.host.tabs.getPtr(app.tab_id).?.counted);
}

test "a step goes on after the answer, also if the user has moved within the page meanwhile" {
    const app = try openTwoPages();
    defer app.close();
    app.runOnWindow(.@"history.pushState", &.{"/next?tab=2"});
    app.log.clearRetainingCapacity();
    app.host.goHistory(app.tab_id, -2);
    app.host.goHistory(app.tab_id, -1);
    try app.expectLog(asks ++ "> still the page https://app.example/next at 1 \npopstate window\n");
    app.answerQuestion(true);
    try app.expectLog("> page again https://app.example/ at 0 \n> can ask: 0\n");
}

test "random users take quick steps, and always get to where they want to be" {
    for (0..200) |seed| {
        var generator = std.Random.DefaultPrng.init(seed);
        const random = generator.random();
        const app = try TestApp.open("<Text/>");
        defer app.close();
        app.host.setTime(0);
        // One page has two entries. The scripts of some pages need 900 milliseconds until the user can leave them.
        const page_of = [_]usize{ 0, 1, 2, 2, 3, 4 };
        var is_slow: [5]bool = undefined;
        for (page_of, 0..) |page, entry| {
            var buffer: [16]u8 = undefined;
            const url = try std.fmt.bufPrint(&buffer, "/next?{d}", .{entry});
            if (entry > 0 and page == page_of[entry - 1]) {
                app.runOnWindow(.@"history.pushState", &.{url});
                continue;
            }
            if (entry > 0) app.go(url);
            app.host.advanceClock(1000);
            is_slow[page] = random.boolean();
            if (is_slow[page]) app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault", "900" });
        }

        var front: usize = page_of.len - 1;
        var wanted = front;
        var time: u64 = 0;
        var goes_on_at: u64 = 0;
        var log: std.ArrayList(u8) = .empty;
        defer log.deinit(std.testing.allocator);
        errdefer std.debug.print("user {d}:{s}\n", .{ seed, log.items });
        for (0..30) |_| {
            if (random.boolean()) {
                const delta = random.intRangeAtMost(i64, -3, 3);
                try log.print(std.testing.allocator, " step {d},", .{delta});
                app.host.goHistory(app.tab_id, delta);
                const next: usize = @intCast(std.math.clamp(@as(i64, @intCast(wanted)) + delta, 0, page_of.len - 1));
                // The page only hears it again if nobody has wanted to leave it before.
                if (next != wanted and front == wanted) goes_on_at = time + 900;
                wanted = next;
                if (page_of[front] == page_of[wanted] or !is_slow[page_of[front]]) front = wanted;
            } else {
                const some_time = random.uintLessThan(u64, 1000);
                try log.print(std.testing.allocator, " wait {d},", .{some_time});
                app.host.advanceClock(some_time);
                time += some_time;
                if (time >= goes_on_at) front = wanted;
            }
            try std.testing.expectEqual(front, app.host.tabs.getPtr(app.tab_id).?.currentEntry());
        }
    }
}

test "a client can answer the question as soon as it comes" {
    const app = try openTwoPages();
    defer app.close();
    const Client = struct {
        host: *MockHost,
        is_accepted: bool = false,
        log: [8]mock_host.EventKind = undefined,
        count: usize = 0,

        fn onMessage(ctx: ?*anyopaque, kind: mock_host.EventKind, _: TabID, payload: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.log[self.count] = kind;
            self.count += 1;
            if (kind == .dialog_request) self.host.respondDialog(std.mem.readInt(u64, payload[0..8], .little), &.{ .accepted = self.is_accepted }, null);
        }
    };
    var client = Client{ .host = app.host };
    try app.host.setDelegate(.{ .zig = .{ .func = Client.onMessage, .ctx = &client } });
    app.host.goHistory(app.tab_id, -1);
    try std.testing.expectEqualSlices(mock_host.EventKind, &.{ .dialog_request, .navigation }, client.log[0..client.count]);
    client = .{ .host = app.host, .is_accepted = true };
    app.host.closeTab(app.tab_id, true);
    try std.testing.expectEqualSlices(mock_host.EventKind, &.{ .dialog_request, .tab_destroyed }, client.log[0..client.count]);
}

test "nobody is asked about a covered page on which the user has done nothing, but the console says so" {
    const start = "> console: Nobody was asked before leaving https://app.example/, because ";
    const end = ".\n> the tab is gone\n";
    for ([_]bool{ true, false }) |can_ask| {
        const app = try TestApp.open("<Text/>");
        defer app.close();
        app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
        app.push("/next");
        app.log.clearRetainingCapacity();
        app.host.closeTab(app.tab_id, can_ask);
        try app.expectLog(if (can_ask) start ++ "the user has done nothing on the page" ++ end else start ++ "the app has closed the window without a question" ++ end);
    }
}

test "a page that another stack still shows is not lost, so nobody asks about it" {
    const app = try openTwoPages();
    defer app.close();
    // The user goes to the first stack. The page of the second one stays, and the first one can ask, too.
    app.returnTo("/", &.{});
    app.runOnWindow(.removeEventListener, &.{"beforeunload"});
    try app.expectLog(hears ++ back_again ++ "> can ask: 1\n");
    // No step back goes over a page outside of the history, but it counts when the window closes.
    app.host.navigate(app.tab_id, "https://app.example/done", .none);
    try app.expectLog(hears ++ get_done ++ "> page https://app.example/done at 1 \n> can ask: 2147483647\n");
    app.host.closeTab(app.tab_id, true);
    try app.expectLog(asks);
    app.answerQuestion(false);
    app.host.closeTab(app.tab_id, false);
    try app.expectLog("> console: Nobody was asked before leaving https://app.example/next, because the app has closed the window without a question.\n> the tab is gone\n");

    // The same after `pushState`, and after a form. With the hint `pop_to_root`, all of them go.
    const other = try openTwoPages();
    defer other.close();
    other.returnTo("/", &.{});
    other.runOnWindow(.removeEventListener, &.{"beforeunload"});
    other.log.clearRetainingCapacity();
    other.runOnWindow(.@"history.pushState", &.{"/orders"});
    try other.expectLog("> the same page is now https://app.example/orders at 1 \n> can ask: 2147483647\n");
    other.answers = &.{};
    other.press("there");
    try other.expectLog("click there\nsubmit form by there\nformdata form\n" ++ hears ++ "POST https://app.example/send a=1\n> page https://app.example/send at 2 \n");
    Actions.hint(.pop_to_root)(other);
    try other.expectLog(asks);
    other.answerQuestion(true);
    try other.expectLog("> page https://app.example/done at 0 pop_to_root\n> can ask: -1\n");
    try other.expectEntries("[/done]");
}

test "a client that goes back twice while the question is open only goes back once" {
    const app = try openTwoPages();
    defer app.close();
    for (0..2) |_| app.returnTo("/", &.{"/next"});
    try app.expectLog(asks ++ stays);
    app.answerQuestion(true);
    try app.expectLog(back_again);
    // The user has left the second page, so only the first one could ask.
    app.runOnWindow(.removeEventListener, &.{"beforeunload"});
    try app.expectLog("> can ask: -1\n");
}

test "the user also leaves an entry that a script adds while the question is open" {
    const app = try openTwoPages();
    defer app.close();
    app.returnTo("/", &.{});
    app.push("/done");
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
    app.runOnWindow(.@"history.pushState", &.{"/orders"});
    app.pressAnyKey();
    app.returnTo("/next", &.{ "/done", "/orders" });
    app.runOnWindow(.@"history.pushState", &.{"/orders?page=2"});
    app.log.clearRetainingCapacity();
    app.answerQuestion(true);
    try app.expectLog("> page again https://app.example/next at 1 \n");
    try app.expectEntries("/ [/next]");
}

test "a page that the user has left asks no more, until the user goes forward over it" {
    const app = try openTwoPages();
    defer app.close();
    app.push("/done");
    app.host.goHistory(app.tab_id, -2);
    try app.expectLog(hears ++ get_done ++ "> page https://app.example/done at 2 push\n" ++ asks);
    app.answerQuestion(true);
    try app.expectLog("> page again https://app.example/ at 0 \n> can ask: 0\n");
    app.runOnWindow(.removeEventListener, &.{"beforeunload"});
    app.host.goHistory(app.tab_id, 2);
    try app.expectLog("> can ask: -1\n" ++ hears ++ "> page again https://app.example/done at 2 \n> can ask: 1\n");
    app.host.closeTab(app.tab_id, true);
    try app.expectLog(asks);
}

test "a page that has made room for another one asks no more, until the user comes back to it" {
    const app = try openTwoPages();
    defer app.close();
    // All entries of the page go off the screen, so it asks from each of them.
    app.runOnWindow(.@"history.pushState", &.{"/next?page=2"});
    app.go("/done");
    try app.expectLog("> the same page is now https://app.example/next?page=2 at 2 \n" ++ asks);
    app.answerQuestion(true);
    try app.expectLog(get_done ++ "> page https://app.example/done at 3 \n> can ask: 0\n");
    // The first page still lies below them. Without it, nobody would have to be asked.
    app.host.closeTab(app.tab_id, true);
    try app.expectLog(asks);
    app.answerQuestion(false);
    app.host.goHistory(app.tab_id, -1);
    try app.expectText("name", "1");
    try app.expectLog(hears ++ "> page again https://app.example/next?page=2 at 2 \n> can ask: 1\n");
    app.go("/done");
    try app.expectLog(asks);
    app.answerQuestion(false);
    try app.expectLog("");

    // Without the first page
    const other = try TestApp.open(leaving_page);
    defer other.close();
    other.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
    other.press("name");
    other.go("/done");
    other.answerQuestion(true);
    other.log.clearRetainingCapacity();
    other.host.closeTab(other.tab_id, true);
    try other.expectLog("> the tab is gone\n");
}

test "a page that can ask stays until there is no memory at all" {
    const app = try TestApp.open("<VStack><TextField id=\"name\" value=\"1\" autocomplete=\"off\"/></VStack>");
    defer app.close();
    app.host.setTime(0);
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
    app.typeInto("name", "2", true);
    app.push("/next");
    app.log.clearRetainingCapacity();
    for (0..mock_host.MAX_KEPT_PAGES + 2) |number| {
        var buffer: [64]u8 = undefined;
        app.host.navigate(app.tab_id, std.fmt.bufPrint(&buffer, "https://app.example/done?{d}", .{number}) catch unreachable, .none);
    }
    app.host.advanceClock(11 * std.time.ms_per_min);
    app.host.notifyMemoryPressure(0);
    app.host.goHistory(app.tab_id, -11);
    // It comes back with everything that was typed, also where the system fills in nothing.
    try app.expectText("name", "2");
    app.log.clearRetainingCapacity();
    app.host.goHistory(app.tab_id, 1);
    app.host.notifyMemoryPressure(1);
    try app.expectLog("> page https://app.example/next\n> console: Nobody was asked before leaving https://app.example/, because there was no memory left for the page.\n> can ask: -1\n");
}

test "the user goes back while a page loads, and it waits until the user has answered" {
    const Server = struct {
        fn answer(ctx: ?*anyopaque, allocator: Allocator, request_wire: []const u8) Allocator.Error!?[]u8 {
            const self: *TestApp = @ptrCast(@alignCast(ctx.?));
            self.host.goHistory(self.tab_id, -1);
            return TestApp.onRequest(ctx, allocator, request_wire);
        }
    };
    const send = "POST https://app.example/send a=1\n";
    const pressed = "click there\nsubmit form by there\nformdata form\n";
    for ([_]struct { *const fn (*TestApp) void, []const u8, []const u8 }{
        .{ Actions.formToAnother, pressed ++ asks ++ asks ++ send, "> page https://app.example/send at 2 \n> can ask: 0\n" },
        .{ Actions.link, asks ++ asks ++ get_done, done_in_place },
    }) |case| for ([_]bool{ true, false }) |leaves| {
        const app = try openTwoPages();
        defer app.close();
        for ([_][]const u8{ "/send", "/done" }) |path| try app.host.registerDynamicRoute(path, .{ .zig = .{ .func = Server.answer, .ctx = app } }, false);
        app.answers = &.{};
        case[0](app);
        app.answerQuestion(true);
        try app.expectLog(case[1]);
        // The answer has come meanwhile. The page had agreed to be left for it.
        app.answerQuestion(leaves);
        try std.testing.expectStringStartsWith(app.log.items, if (leaves) back_again else stays);
        try std.testing.expectEqualStrings(if (leaves) "" else case[2], app.log.items[if (leaves) back_again.len else stays.len..]);
        app.log.clearRetainingCapacity();
        app.answerQuestion(false);
        try app.expectLog("");
    };

    // It is dropped, too, if the script of the page has nothing against the step, but takes its time.
    const other = try openTwoPages();
    defer other.close();
    try other.host.registerDynamicRoute("/send", .{ .zig = .{ .func = Server.answer, .ctx = other } }, false);
    other.answers = &.{};
    setListener(other.host, other.tab_id, .{ .takes_ns = 900 * std.time.ns_per_ms });
    other.press("there");
    for (0..2) |_| other.host.advanceClock(900);
    try other.expectLog(pressed ++ hears ++ hears ++ send ++ back_again);
}

test "a script can take its time, and the newest wish of the user counts" {
    const app = try openTwoPages();
    defer app.close();
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault", "900" });
    app.host.reload(app.tab_id);
    app.host.advanceClock(899);
    try app.expectLog(hears);
    app.host.advanceClock(1);
    try app.expectLog(question);
    // While the question is open, no time counts.
    app.host.advanceClock(60_000);
    app.answerQuestion(false);
    app.host.reload(app.tab_id);
    app.host.advanceClock(500);
    app.host.goHistory(app.tab_id, -1);
    app.runOnWindow(.@"location.reload", &.{});
    app.host.advanceClock(400);
    try app.expectLog(hears ++ question);
    app.answerQuestion(true);
    try app.expectLog(back_again);

    // One millisecond too late
    const other = try openTwoPages();
    defer other.close();
    other.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault", "1001" });
    other.host.goHistory(other.tab_id, -1);
    other.host.advanceClock(5000);
    try other.expectLog(hears ++ "> console: Nobody was asked before leaving https://app.example/next, because the page has not answered to beforeunload within one second.\n" ++ back_again);
}

test "a script does something else while it hears the event" {
    const Scripts = struct {
        fn assign(app: *TestApp) void {
            app.runOnWindow(.@"location.assign", &.{"/done"});
        }
        fn back(app: *TestApp) void {
            app.runOnWindow(.@"history.back", &.{});
        }
        fn close(app: *TestApp) void {
            app.host.closeTab(app.tab_id, false);
        }
        fn hang(app: *TestApp) void {
            app.host.advanceClock(1000);
        }
        fn stopListening(app: *TestApp) void {
            app.runOnWindow(.removeEventListener, &.{"beforeunload"});
        }
    };
    const why = "Nobody was asked before leaving https://app.example/";
    for ([_]struct { *const fn (*TestApp) void, []const u8 }{
        .{ Scripts.assign, hears ++ "> console: Nothing goes to https://app.example/done, because the user has to answer first whether to leave the page.\n" ++ question },
        .{ Scripts.back, hears ++ stays ++ question },
        .{ Scripts.close, hears ++ "> console: " ++ why ++ ", because the app has closed the window without a question.\n> the tab is gone\n" },
        .{ Scripts.hang, hears ++ "> console: " ++ why ++ "next, because the page has not answered to beforeunload within one second.\n" ++ get_next ++ "> page https://app.example/next at 1 \n> can ask: 0\n" },
        .{ Scripts.stopListening, hears ++ "> can ask: 0\n" ++ get_next ++ "> page https://app.example/next at 1 \n" },
    }, 1..) |case, number| {
        errdefer std.debug.print("in case {d}\n", .{number});
        const app = try openTwoPages();
        defer app.close();
        app.answers = &.{};
        app.on, app.then = .{ "beforeunload", case[0] };
        app.host.reload(app.tab_id);
        try app.expectLog(case[1]);
    }
}

test "without the user, a page that has something to lose stays" {
    const app = try openTwoPages();
    defer app.close();
    try app.host.registerFailingRoute("/next", 503, "Busy", false);
    app.host.reload(app.tab_id);
    app.answerQuestion(true);
    try app.expectLog(asks ++ "> failure 503 https://app.example/next: Busy\n");
    app.host.retry(app.tab_id, false);
    try app.expectLog(hears);
    app.host.retry(app.tab_id, true);
    try app.expectLog(asks);
    app.answerQuestion(false);

    // The same with the address of another page
    try app.host.registerFailingRoute("/done", 503, "Busy", false);
    app.go("/done");
    app.answerQuestion(true);
    try app.expectLog(asks ++ "> failure 503 https://app.example/done: Busy\n");
    app.host.retry(app.tab_id, false);
    try app.expectLog(hears);
    app.host.retry(app.tab_id, true);
    app.answerQuestion(true);
    try app.expectLog(asks ++ "> failure 503 https://app.example/done: Busy\n");

    // Only the client knows which windows a script can close.
    app.host.tabs.getPtr(app.tab_id).?.is_script_closable = false;
    app.runOnWindow(.@"window.close", &.{});
    try app.expectLog("> console: window.close() does nothing, because the app does not let a script close this window.\n");
}

test "leaving a page survives running out of memory" {
    const Steps = struct {
        fn load(host: *MockHost, tab_id: TabID) void {
            for ([_][]const u8{ "https://app.example/", "https://app.example/next" }) |url| {
                _ = host.loadVMLWithHint(tab_id, url, "<Text/>", .push, false) catch return;
                setListener(host, tab_id, .{ .cancels = true });
                host.dispatchInput(tab_id, &.{ .key = .{ .node_id = null, .key = "a", .code = "a", .is_down = true, .modifiers = 0 } }, null);
            }
        }
        fn answerLast(host: *MockHost, is_accepted: bool) void {
            host.respondDialog(host.last_request_id, &.{ .accepted = is_accepted }, null);
        }
        fn stayAndLeave(host: *MockHost, tab_id: TabID) void {
            for ([_]bool{ false, true }) |is_accepted| {
                host.goHistory(tab_id, -1);
                answerLast(host, is_accepted);
            }
        }
        fn open(host: *MockHost, tab_id: TabID) void {
            host.navigate(tab_id, "/done", .none);
            answerLast(host, true);
        }
        fn replace(host: *MockHost, tab_id: TabID) void {
            _ = host.loadVMLWithHint(tab_id, "https://app.example/done", "<Text/>", .replace, false) catch return;
            answerLast(host, true);
            _ = host.changeAddress(tab_id, "#a", .push, .{}) catch return;
            host.goHistory(tab_id, -1);
        }
        fn waitAndClose(host: *MockHost, tab_id: TabID) void {
            setListener(host, tab_id, .{ .takes_ns = null });
            host.reload(tab_id);
            host.advanceClock(1000);
            host.closeTab(tab_id, true);
        }
    };
    const steps = [_]*const fn (*MockHost, TabID) void{ Steps.load, Steps.stayAndLeave, Steps.replace, Steps.open, Steps.waitAndClose };
    for (steps, 0..) |step, i| try mock_host.expectSurvivesOutOfMemoryAfter(steps[0..i], step);
}
