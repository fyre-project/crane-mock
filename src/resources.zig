//! What a page shows besides its elements: images, fonts, 3D models and videos (client-spec 8.2). The client asks for each of them, and
//! the engine loads it, because only the engine knows what the server of the page allows. The rules are those of a browser
//! (https://fetch.spec.whatwg.org/).
//!
//! The client says when it needs a file no longer. So a file also goes on when its page goes away. It ends with its tab.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const addresses = @import("addresses.zig");
const content_policy = @import("content_policy.zig");
const control_values = @import("control_values.zig");
const fonts = @import("fonts.zig");
const media_types = @import("media_types.zig");
const requests = @import("requests.zig");
const Request = requests.Request;
const Sent = @import("files.zig").Sent;
const mock_host = @import("mock_host.zig");
const MockHost = mock_host.MockHost;
const TabState = mock_host.TabState;
const TabID = types.TabID;

/// No event has more bytes of a file than this. So a large one never is in memory as a whole just to get to the client.
pub const MAX_PIECE_BYTES: usize = 256 * 1024;
/// A font has to be in memory as a whole for its check. This is the limit of Chrome.
const MAX_FONT_BYTES: u64 = 128 * 1024 * 1024;

/// A file on its way to the client
pub const Load = struct {
    /// Without the address
    wanted: types.ResourceRequest,
    /// The page that shows the file, with what its server allows. Null for a screen of the app
    page: ?*Request,
    /// What the page wants, and what goes to a server now, after all redirects so far
    first: *Request,
    request: *Request,
    redirects: usize = 0,
    /// Whom another website has to allow, for a font or a 3D model
    asks_for: enum { nobody, page, unknown_page } = .nobody,
    /// The last request. Before the first one, it is a number that no request has.
    request_number: u64,
    state: enum {
        /// The engine is busy with it, so nobody else can send something for it.
        works,
        /// The server has not answered yet.
        asks,
        /// The next bytes can come.
        receives,
    } = .works,
    /// How many bytes this answer has, if the server says it
    expected: ?u64 = null,
    received: u64 = 0,
    /// A font, with what its server has said about it. The client hears nothing until all of it is there and has been checked.
    font: ?struct { answer: types.ResourceAnswer, bytes: std.ArrayList(u8) = .empty } = null,

    pub fn destroy(self: *Load, allocator: Allocator) void {
        self.forgetFont(allocator);
        self.wanted.deinit(allocator);
        if (self.page) |page| page.release();
        self.first.release();
        self.request.release();
        allocator.destroy(self);
    }

    fn forgetFont(self: *Load, allocator: Allocator) void {
        const font = if (self.font) |*known| known else return;
        if (font.answer.version) |version| allocator.free(version);
        font.bytes.deinit(allocator);
        self.font = null;
    }

    /// How many bytes the client and the engine take
    fn maxBytes(self: *const Load) u64 {
        const max = self.wanted.max_bytes orelse std.math.maxInt(u64);
        return if (self.wanted.kind == .font) @min(max, MAX_FONT_BYTES) else max;
    }

    fn needsPermission(self: *const Load) bool {
        return self.wanted.kind == .font or self.wanted.kind == .model;
    }
};

/// What the client has asked for, for a test without an engine
pub const Recorded = union(enum(u8)) {
    load: struct { tab_id: TabID, wanted: types.ResourceRequest } = 0,
    cancel: u64 = 1,

    pub fn deinit(self: *Recorded, allocator: Allocator) void {
        if (self.* == .load) self.load.wanted.deinit(allocator);
    }
};

const Found = struct { tab_id: TabID, tab: *TabState, load: *Load };

fn findLocked(host: *MockHost, key: union(enum) { id: u64, request_number: u64 }) ?Found {
    var tabs = host.tabs.iterator();
    while (tabs.next()) |entry| for (entry.value_ptr.resources.items) |one| {
        const is_this = switch (key) {
            .id => |id| one.wanted.id == id,
            .request_number => |number| one.request_number == number,
        };
        if (is_this) return .{ .tab_id = entry.key_ptr.*, .tab = entry.value_ptr, .load = one };
    };
    return null;
}

// ============================================================================
// What the client wants
// ============================================================================

/// The client wants a file. What becomes of it comes with CRANE_EVENT_RESOURCE.
pub fn load(host: *MockHost, tab_id: TabID, wanted: *const types.ResourceRequest) mock_host.HostError!void {
    // The engine can only check a whole font.
    if (wanted.range) |range| if (range.length == 0 or wanted.kind == .font) return error.InvalidArgument;
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const number = blk: {
        host.mutex.lock();
        var should_drain = false;
        defer if (should_drain) host.drainDeliveriesLoop();
        defer host.mutex.unlock();
        if (host.is_shutdown) return error.HostShutdown;
        const tab = host.tabs.getPtr(tab_id) orelse return error.NoSuchTab;
        if (host.mode == .programmatic) {
            try host.recorded_resources.ensureUnusedCapacity(host.allocator, 1);
            return host.recorded_resources.appendAssumeCapacity(.{ .load = .{ .tab_id = tab_id, .wanted = try wanted.clone(host.allocator) } });
        }
        if (findLocked(host, .{ .id = wanted.id }) != null) return error.InvalidArgument;
        try tab.resources.ensureUnusedCapacity(host.allocator, 1);

        const page = switch (pageOf(tab, wanted.node_id)) {
            .page => |page| page,
            .app => null,
            // The page has gone, or a script has taken the element away.
            .nowhere => return sendLocked(host, tab_id, wanted.id, .{ .failure = .not_allowed }, &should_drain),
        };
        const url = (if (page) |known| try addresses.resolveOnPage(arena, wanted.url, known.address()) else try addresses.resolve(arena, wanted.url, "")) orelse {
            try explainLocked(host, tab_id, wanted.kind, .{ wanted.url, null }, "the address is not valid", &should_drain);
            return sendLocked(host, tab_id, wanted.id, .{ .failure = .not_allowed }, &should_drain);
        };
        const number = host.last_request_number +% 1;
        tab.resources.appendAssumeCapacity(try create(host.allocator, wanted, page, try url.write(arena), number));
        host.last_request_number = number;
        break :blk number;
    };
    goOn(host, number);
}

fn create(allocator: Allocator, wanted: *const types.ResourceRequest, page: ?*const mock_host.Page, url: []const u8, number: u64) Allocator.Error!*Load {
    const self = try allocator.create(Load);
    errdefer allocator.destroy(self);
    const first = try Request.create(allocator, .{ .url = url });
    errdefer first.release();
    var copy = wanted.*;
    copy.url = "";
    copy = try copy.clone(allocator);
    errdefer copy.deinit(allocator);
    const owner = if (page) |known| try requestOf(allocator, known) else null;
    self.* = .{ .wanted = copy, .page = owner, .first = first, .request = first.retain(), .request_number = number };
    return self;
}

/// The request of a page, with its address and with what its server allows
fn requestOf(allocator: Allocator, page: *const mock_host.Page) Allocator.Error!*Request {
    return if (page.request) |request| request.retain() else try Request.create(allocator, .{ .url = page.address() });
}

/// The request of the page with this element, or null if no page has it. The caller releases the result.
pub fn requestOfPage(host: *MockHost, tab_id: TabID, node_id: types.NodeID) mock_host.HostError!?*Request {
    host.mutex.lock();
    defer host.mutex.unlock();
    if (host.is_shutdown) return error.HostShutdown;
    const tab = host.tabs.getPtr(tab_id) orelse return error.NoSuchTab;
    return switch (pageOf(tab, node_id)) {
        .page => |page| try requestOf(host.allocator, page),
        .app, .nowhere => null,
    };
}

/// The page with this element, in front or covered
fn pageOf(tab: *TabState, node_id: types.NodeID) union(enum) { page: *const mock_host.Page, app, nowhere } {
    if (node_id == 0) return if (tab.page.isThere()) .{ .page = &tab.page } else .app;
    if (tab.page.hasElement(node_id)) return .{ .page = &tab.page };
    return for (tab.kept_pages.values()) |kept| {
        if (kept.page.hasElement(node_id)) break .{ .page = &kept.page };
    } else .nowhere;
}

/// Says for each address whether a page may load from there: 1 if `load` would ask the server, and 0 if it would not. Nothing goes out for it.
/// The addresses are relative to `base`, for example to the playlist in which they are, and that one is relative to the page.
pub fn check(host: *MockHost, result_allocator: Allocator, tab_id: TabID, node_id: types.NodeID, kind: types.ResourceKind, base: []const u8, urls: []const []const u8) mock_host.HostError![]u8 {
    const answer = try result_allocator.alloc(u8, urls.len);
    errdefer result_allocator.free(answer);
    // Without an engine, nobody forbids anything.
    @memset(answer, @intFromBool(host.mode == .programmatic));
    const asker: struct { request: ?*Request, page_number: u64 } = blk: {
        host.mutex.lock();
        defer host.mutex.unlock();
        if (host.is_shutdown) return error.HostShutdown;
        const tab = host.tabs.getPtr(tab_id) orelse return error.NoSuchTab;
        if (host.mode == .programmatic) return answer;
        break :blk switch (pageOf(tab, node_id)) {
            .page => |page| .{ .request = try requestOf(host.allocator, page), .page_number = page.number },
            .app => .{ .request = null, .page_number = tab.page.number },
            .nowhere => return answer,
        };
    };
    defer if (asker.request) |request| request.release();

    // From here on, nobody else has to wait, because there can be thousands of addresses.
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rules = try Rules.of(arena, kind, asker.request);
    const start = if (asker.request) |request| try addresses.resolveOnPage(arena, base, request.content.url) else try addresses.resolve(arena, base, "");
    var refusals: std.AutoArrayHashMapUnmanaged(u64, Refused) = .empty;
    var scratch_state = std.heap.ArenaAllocator.init(host.allocator);
    defer scratch_state.deinit();
    for (urls, answer) |written, *is_allowed| {
        _ = scratch_state.reset(.retain_capacity);
        const scratch = scratch_state.allocator();
        const url = try addresses.resolveFrom(scratch, written, start);
        const reason = if (url) |known| try rules.refusalOf(scratch, known, try dataOf(scratch, known), false) else "the address is not valid";
        is_allowed.* = @intFromBool(reason == null);
        if (reason == null or refusals.count() == MAX_REFUSALS) continue;
        const refusal = try refusals.getOrPut(arena, keyOf(kind, url, reason.?));
        if (refusal.found_existing) continue;
        refusal.value_ptr.* = .{ .url = if (url) |known| try known.write(arena) else try arena.dupe(u8, written), .reason = try arena.dupe(u8, reason.?) };
    }
    if (refusals.count() > 0) explainAll(host, tab_id, asker.page_number, kind, &refusals);
    return answer;
}

/// So many of them get into the console of a page.
const MAX_REFUSALS: usize = 100;

const Refused = struct { url: []const u8, reason: []const u8 };

/// Stands for all files of a kind from one website that the page may not load for the same reason.
fn keyOf(kind: types.ResourceKind, url: ?addresses.Url, reason: []const u8) u64 {
    var hasher = std.hash.Wyhash.init(@intFromEnum(kind));
    hasher.update(reason);
    if (url) |known| {
        for ([_][]const u8{ "\n", known.scheme, "\n", known.host orelse "" }) |part| hasher.update(part);
        std.hash.autoHash(&hasher, known.port);
    }
    return hasher.final();
}

/// Each of them gets into the console once, although the playlist of a live stream comes again every few seconds.
fn explainAll(host: *MockHost, tab_id: TabID, page_number: u64, kind: types.ResourceKind, refusals: *const std.AutoArrayHashMapUnmanaged(u64, Refused)) void {
    host.mutex.lock();
    var should_drain = false;
    defer if (should_drain) host.drainDeliveriesLoop();
    defer host.mutex.unlock();
    const tab = host.tabs.getPtr(tab_id) orelse return;
    const page = if (tab.page.number == page_number) &tab.page else if (tab.kept_pages.get(page_number)) |kept| &kept.page else return;
    for (refusals.keys(), refusals.values()) |key, refusal| {
        if (page.refusals.count() == MAX_REFUSALS) return;
        const known = page.refusals.getOrPut(host.allocator, key) catch return;
        if (!known.found_existing) explainLocked(host, tab_id, kind, .{ refusal.url, null }, refusal.reason, &should_drain) catch return;
    }
}

/// The client does not want the file any more. From now on, nothing comes about it.
pub fn cancel(host: *MockHost, id: u64) void {
    host.mutex.lock();
    defer host.mutex.unlock();
    if (host.mode == .programmatic) host.recorded_resources.append(host.allocator, .{ .cancel = id }) catch {};
    host.pending_deliveries.purgeByID(host.allocator, &.{.resource}, id);
    if (findLocked(host, .{ .id = id })) |found| removeLocked(host, found);
}

// ============================================================================
// Asking the server
// ============================================================================

const Next = union(enum) {
    ask: struct { tab_id: TabID, request: *Request, question: MockHost.Question, headers: MockHost.Headers },
    /// The address itself holds the file.
    data: []const u8,
};

/// Asks one server after the other, until one sends something that is no redirect. `first` is the last number of the load.
fn goOn(host: *MockHost, first: u64) void {
    var number = first;
    while (true) {
        var arena_state = std.heap.ArenaAllocator.init(host.allocator);
        defer arena_state.deinit();
        var next = prepare(host, arena_state.allocator(), number) orelse return;
        switch (next) {
            .data => |bytes| {
                _ = sendPieces(host, number, bytes, .complete, .works);
                return;
            },
            .ask => |*ask| {
                defer ask.question.deinit(host);
                defer ask.request.release();
                var resolution = host.ask(ask.tab_id, &ask.question, ask.request, ask.headers) catch MockHost.RouteResolution.silence;
                defer resolution.deinit(host.allocator);
                number = ask.question.number;
                if (resolution == .later or take(host, number, &resolution) != .goes_on) return;
            },
        }
    }
}

/// Everything for the next request, or null if there is none, because the page may not load this file. Then the client knows that.
fn prepare(host: *MockHost, arena: Allocator, number: u64) ?Next {
    host.mutex.lock();
    var should_drain = false;
    defer if (should_drain) host.drainDeliveriesLoop();
    defer host.mutex.unlock();
    const found = findLocked(host, .{ .request_number = number }) orelse return null;
    return prepareLocked(host, arena, found, &should_drain) catch {
        finishLocked(host, found, .{ .failure = .no_answer }, &should_drain);
        return null;
    };
}

fn prepareLocked(host: *MockHost, arena: Allocator, found: Found, should_drain: *bool) Allocator.Error!?Next {
    const one = found.load;
    const rules = try Rules.of(arena, one.wanted.kind, one.page);
    const page = rules.page;
    const url = (try addresses.resolveOnPage(arena, one.request.content.url, "")).?;
    const data = try dataOf(arena, url);
    if (try rules.refusalOf(arena, url, data, one.redirects > 0)) |reason| {
        try refuseLocked(host, found, reason, .not_allowed, should_drain);
        return null;
    }
    if (data) |known| {
        one.expected = known.bytes.len;
        try announceLocked(host, found, .{ .url = "", .status = 200, .media_type = known.media_type, .size = known.bytes.len }, should_drain);
        return .{ .data = known.bytes };
    }
    if (page != null and one.needsPermission()) one.asks_for = switch (one.asks_for) {
        .nobody => if (url.hasOriginOf(page.?)) .nobody else .page,
        // `Load.request` has moved on already, so a redirect has said whether this is still the same website.
        .page, .unknown_page => one.asks_for,
    };
    // Another website only answers if a test has registered its whole address.
    const is_own = if (page != null and url.hasOriginOf(page.?)) true else (page == null or host.sites != null) and host.isOwnLocked(one.request.content.url);
    const headers = try headersOf(arena, one, page);
    const question = try host.prepareLocked(found.tab_id, one.request, is_own);
    one.request_number, one.state = .{ question.number, .asks };
    return .{ .ask = .{ .tab_id = found.tab_id, .request = one.request.retain(), .question = question, .headers = headers } };
}

fn headersOf(arena: Allocator, one: *const Load, page: ?addresses.Url) Allocator.Error!MockHost.Headers {
    var others: std.ArrayList(types.KeyValue) = .empty;
    if (one.wanted.range) |range| {
        const last = if (range.length) |length| try std.fmt.allocPrint(arena, "{d}", .{range.offset +| (length - 1)}) else "";
        try others.append(arena, .{ .key = "Range", .value = try std.fmt.allocPrint(arena, "bytes={d}-{s}", .{ range.offset, last }) });
        // Otherwise the numbers would be those of the compressed file.
        try others.append(arena, .{ .key = "Accept-Encoding", .value = "identity" });
    } else if (one.wanted.known_version) |version| {
        if (try Version.read(arena, version)) |known| {
            // Another address must not hear of the file.
            if (std.mem.eql(u8, known.url, one.request.content.url)) try others.append(arena, .{ .key = known.header, .value = known.value });
        }
    }
    if (one.asks_for != .nobody) try others.append(arena, .{ .key = "Origin", .value = try originOf(arena, one, page) });
    return .{ .accept = if (one.wanted.accept.len > 0) one.wanted.accept else "*/*", .others = others.items };
}

fn originOf(arena: Allocator, one: *const Load, page: ?addresses.Url) Allocator.Error![]const u8 {
    const own = page orelse return "null";
    const host = own.host orelse return "null";
    if (one.asks_for == .unknown_page) return "null";
    const port = if (own.port) |port| try std.fmt.allocPrint(arena, ":{d}", .{port}) else "";
    return std.mem.concat(arena, u8, &.{ own.scheme, "://", host, port });
}

// ============================================================================
// What a page may load
// ============================================================================

/// What decides whether a page may load an address (client-spec 5.3 and 8.2)
const Rules = struct {
    kind: types.ResourceKind,
    /// Null for a screen of the app
    page: ?addresses.Url,
    /// What the server of the page allows
    policy: []const u8,

    fn of(arena: Allocator, kind: types.ResourceKind, page: ?*const Request) Allocator.Error!Rules {
        const request = page orelse return .{ .kind = kind, .page = null, .policy = "" };
        return .{ .kind = kind, .page = try addresses.resolveOnPage(arena, request.content.url, ""), .policy = request.content.policy };
    }

    /// Why the page may not load it. Null if it may. `data` is what is in the address.
    fn refusalOf(self: *const Rules, arena: Allocator, url: addresses.Url, data: ?addresses.Data, has_redirect: bool) Allocator.Error!?[]const u8 {
        const kind = self.kind;
        if (std.mem.eql(u8, url.scheme, "data") and !has_redirect and canBeData(kind)) {
            const known = data orelse return "the address is not valid";
            // The playlist holds it already, so nothing loads. Browsers take it whatever it is and whatever the policy says.
            if (kind == .part) return null;
            if (!fitsKind(kind, known.media_type)) return if (kind == .font) "it holds no font" else "it holds no image that is made of pixels";
        } else if (refusalOfAddress(self.page, url)) |reason| return reason;
        const refusal = try content_policy.findRefusal(arena, self.policy, switch (kind) {
            .image => .image,
            .font => .font,
            .model => .model,
            .video, .part => .video,
        }, self.page orelse return null, url, has_redirect) orelse return null;
        return try refusal.explain(arena);
    }
};

/// Why a page can get nothing from this address, whatever its server allows (client-spec 5.3). Null if it can. `page` is null for a screen of the app.
pub fn refusalOfAddress(page: ?addresses.Url, url: addresses.Url) ?[]const u8 {
    if (url.credentials.len > 0) return "an address must not have a user name or a password";
    if (!std.mem.eql(u8, url.scheme, "https")) {
        const is_local = page != null and std.mem.eql(u8, page.?.scheme, "http") and page.?.isOnThisComputer();
        if (!is_local or !std.mem.eql(u8, url.scheme, "http")) return "the address needs https:";
    }
    if (url.place() != .internet) {
        const own_host = (if (page) |known| known.host else null) orelse "";
        if (!std.mem.eql(u8, own_host, url.host.?)) return "a page must not load anything from the network of the user";
    }
    return null;
}

/// What is in the address itself, or null if nothing is, or if nobody can read it
fn dataOf(arena: Allocator, url: addresses.Url) Allocator.Error!?addresses.Data {
    return if (std.mem.eql(u8, url.scheme, "data")) try addresses.readData(arena, url) else null;
}

/// Whether an address can hold such a file itself
fn canBeData(kind: types.ResourceKind) bool {
    return kind == .image or kind == .font or kind == .part;
}

fn fitsKind(kind: types.ResourceKind, media_type: []const u8) bool {
    if (kind == .image) return std.mem.startsWith(u8, media_type, "image/") and !std.mem.eql(u8, media_type, "image/svg+xml");
    const is_old_name = std.mem.indexOf(u8, media_type, "font") != null or std.mem.endsWith(u8, media_type, "opentype");
    return std.mem.startsWith(u8, media_type, "font/") or (std.mem.startsWith(u8, media_type, "application/") and is_old_name);
}

/// Whether another website lets this page use its font or its 3D model (https://fetch.spec.whatwg.org/#cors-check)
fn isPermitted(arena: Allocator, one: *const Load, response: *const types.RouteResponse) Allocator.Error!bool {
    if (one.asks_for == .nobody) return true;
    const written = std.mem.trim(u8, response.header("Access-Control-Allow-Origin") orelse return false, " \t");
    const page = try addresses.resolveOnPage(arena, one.page.?.content.url, "");
    return std.mem.eql(u8, written, "*") or std.mem.eql(u8, written, try originOf(arena, one, page));
}

// ============================================================================
// What the server answers
// ============================================================================

/// A route that answers later has its answer now.
pub fn sendAnswer(host: *MockHost, request_number: u64, resolution: *MockHost.RouteResolution) Sent {
    switch (take(host, request_number, resolution)) {
        .goes_on => goOn(host, request_number),
        .is_settled => {},
        .is_unknown => return .closed,
    }
    return .sent;
}

/// `goes_on` means that the server leads to another address.
fn take(host: *MockHost, request_number: u64, resolution: *MockHost.RouteResolution) enum { goes_on, is_settled, is_unknown } {
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    defer arena_state.deinit();
    {
        host.mutex.lock();
        var should_drain = false;
        defer if (should_drain) host.drainDeliveriesLoop();
        defer host.mutex.unlock();
        // The client can have cancelled it meanwhile.
        const found = findLocked(host, .{ .request_number = request_number }) orelse return .is_unknown;
        if (found.load.state != .asks) return .is_unknown;
        found.load.state = .works;
        const what = takeLocked(host, arena_state.allocator(), found, resolution, &should_drain) catch blk: {
            finishLocked(host, found, .{ .failure = .no_answer }, &should_drain);
            break :blk .is_over;
        };
        switch (what) {
            .leads_on => return .goes_on,
            .is_over => return .is_settled,
            .has_bytes => {},
        }
    }
    _ = sendPieces(host, request_number, resolution.answer.body, resolution.answer.ending, .works);
    return .is_settled;
}

fn takeLocked(host: *MockHost, arena: Allocator, found: Found, resolution: *MockHost.RouteResolution, should_drain: *bool) Allocator.Error!enum { leads_on, is_over, has_bytes } {
    const one = found.load;
    var only_status: types.RouteResponse = .{ .content_type = "" };
    const response = switch (resolution.*) {
        .answer => |*answer| answer,
        .failure => |failure| blk: {
            only_status.status = @intCast(std.math.clamp(failure.status orelse {
                finishLocked(host, found, .{ .failure = .no_answer }, should_drain);
                return .is_over;
            }, 0, std.math.maxInt(u16)));
            break :blk &only_status;
        },
        .not_found, .later => {
            const message = try std.fmt.allocPrint(arena, "No route registered for the {s} {s}", .{ nounOf(one.wanted.kind), one.request.content.url });
            try host.sendLocked(found.tab_id, .console, mock_host.encodeConsole(host.allocator, found.tab_id, .@"error", message), should_drain);
            finishLocked(host, found, .{ .failure = .no_answer }, should_drain);
            return .is_over;
        },
    };
    if (!try isPermitted(arena, one, response)) {
        try refuseLocked(host, found, "the server there does not let this page use it (Access-Control-Allow-Origin)", .not_allowed, should_drain);
        return .is_over;
    }
    switch (response.status) {
        301, 302, 303, 307, 308 => if (response.location) |location| {
            const reason = if (one.redirects == mock_host.MAX_REDIRECTS) "there are too many redirects" else try follow(arena, one, response.status, location) orelse return .leads_on;
            try refuseLocked(host, found, reason, .not_allowed, should_drain);
            return .is_over;
        },
        else => {},
    }

    const has_part = response.status == 206;
    // After 416, only the size is there.
    const part = if (has_part or response.status == 416) requests.ContentRange.read(response) else null;
    const offset = if (part) |range| range.start else null;
    if (has_part and one.wanted.range != null and offset != one.wanted.range.?.offset) {
        const message = try std.fmt.allocPrint(arena, "The server sends another part of the {s} {s} than the one that the client wants.", .{ nounOf(one.wanted.kind), one.request.content.url });
        try host.sendLocked(found.tab_id, .console, mock_host.encodeConsole(host.allocator, found.tab_id, .@"error", message), should_drain);
        finishLocked(host, found, .{ .failure = .no_answer }, should_drain);
        return .is_over;
    }
    const is_final = std.ascii.eqlIgnoreCase(std.mem.trim(u8, response.header("X-Content-Type-Options") orelse "", " \t"), "nosniff");
    const is_known = response.status == 304;
    // As in browsers, a font only counts if the server has no error.
    const is_refused = one.wanted.kind == .font and (response.status < 200 or response.status >= 300);
    const answer = types.ResourceAnswer{
        .url = one.request.content.url,
        .status = response.status,
        .media_type = if (is_known) "" else try media_types.computed(arena, response.content_type orelse "", response.body, is_final),
        .size = if (is_known or is_refused) null else if (part) |range| range.size else requests.sizeOf(response),
        .offset = offset orelse 0,
        .version = if (is_known) one.wanted.known_version else try Version.of(arena, one.request.content.url, response),
        .can_be_kept = !hasWord(response.header("Cache-Control"), "no-store"),
    };
    if (resolution.* != .answer or response.status == 204 or is_known or is_refused) {
        try sendLocked(host, found.tab_id, one.wanted.id, .{ .answer = answer }, should_drain);
        finishLocked(host, found, .end, should_drain);
        return .is_over;
    }
    try announceLocked(host, found, answer, should_drain);
    one.expected = requests.sizeOf(response);
    if (one.expected) |size| if (size > one.maxBytes()) {
        finishLocked(host, found, .{ .failure = .too_large }, should_drain);
        return .is_over;
    };
    return .has_bytes;
}

/// Goes to the next address. Returns a reason if it is not valid.
fn follow(arena: Allocator, one: *Load, status: u16, location: []const u8) Allocator.Error!?[]const u8 {
    const next = try one.request.redirected(status, location) orelse return "its server leads to an address that is not valid";
    errdefer next.release();
    const from = (try addresses.resolveOnPage(arena, one.request.content.url, "")).?;
    const to = (try addresses.resolveOnPage(arena, next.content.url, "")).?;
    // If one foreign website leads to another one, that one does not hear for which page it is.
    if (one.asks_for == .page and !to.hasOriginOf(from)) one.asks_for = .unknown_page;
    one.request.release();
    one.request = next;
    one.redirects += 1;
    return null;
}

/// The next bytes of an answer
pub fn send(host: *MockHost, request_number: u64, bytes: []const u8, ending: types.BodyEnding) Sent {
    return sendPieces(host, request_number, bytes, ending, .receives);
}

/// `state` is the one in which these bytes can come. Then the client gets them in small pieces.
fn sendPieces(host: *MockHost, request_number: u64, bytes: []const u8, ending: types.BodyEnding, state: @FieldType(Load, "state")) Sent {
    var rest = bytes;
    while (true) {
        host.mutex.lock();
        var should_drain = false;
        defer if (should_drain) host.drainDeliveriesLoop();
        defer host.mutex.unlock();
        const found = findLocked(host, .{ .request_number = request_number }) orelse return .closed;
        const one = found.load;
        if (one.state != state) return .later;
        // The server has said how many there are. What comes after that counts for nothing.
        if (one.expected) |expected| rest = rest[0..@intCast(@min(rest.len, expected - one.received))];
        const piece = rest[0..@min(rest.len, MAX_PIECE_BYTES)];
        rest = rest[piece.len..];
        if (piece.len > one.maxBytes() - one.received) {
            finishLocked(host, found, .{ .failure = .too_large }, &should_drain);
            return .sent;
        }
        one.received += piece.len;
        const has_worked = if (one.font) |*font|
            font.bytes.appendSlice(host.allocator, piece)
        else if (piece.len > 0)
            sendLocked(host, found.tab_id, one.wanted.id, .{ .bytes = piece }, &should_drain);
        has_worked catch {
            finishLocked(host, found, .{ .failure = .no_answer }, &should_drain);
            return .sent;
        };
        const is_complete = if (one.expected) |expected| one.received == expected else rest.len == 0 and ending == .complete;
        if (is_complete and one.font != null) {
            one.state = .works;
            break;
        }
        if (is_complete) {
            finishLocked(host, found, .end, &should_drain);
            return .sent;
        }
        if (rest.len > 0) continue;
        if (ending == .more_follows) one.state = .receives else finishLocked(host, found, .{ .failure = .no_answer }, &should_drain);
        return .sent;
    }
    checkFont(host, request_number);
    return .sent;
}

// ============================================================================
// Fonts
// ============================================================================

/// What the server says about a file. For a font, that waits until the engine has checked it.
fn announceLocked(host: *MockHost, found: Found, answer: types.ResourceAnswer, should_drain: *bool) Allocator.Error!void {
    const one = found.load;
    if (one.wanted.kind != .font) return sendLocked(host, found.tab_id, one.wanted.id, .{ .answer = answer }, should_drain);
    var kept = answer;
    kept.version = if (answer.version) |version| try host.allocator.dupe(u8, version) else null;
    // The address stays where it is, because no redirect comes any more.
    kept.url = if (answer.url.len == 0) "" else one.request.content.url;
    one.font = .{ .answer = kept };
}

/// All of a font is there. Nobody else has to wait while the engine takes it apart and writes it anew.
fn checkFont(host: *MockHost, request_number: u64) void {
    host.mutex.lock();
    const waiting = findLocked(host, .{ .request_number = request_number }) orelse return host.mutex.unlock();
    var bytes = waiting.load.font.?.bytes;
    waiting.load.font.?.bytes = .empty;
    const max_bytes = waiting.load.maxBytes();
    host.mutex.unlock();
    defer bytes.deinit(host.allocator);

    const result: ?fonts.Result = fonts.rewrite(host.allocator, bytes.items, @intCast(max_bytes)) catch null;
    const font = if (result != null and result.? == .font) result.?.font else "";
    defer if (font.len > 0) host.allocator.free(font);
    {
        host.mutex.lock();
        var should_drain = false;
        defer if (should_drain) host.drainDeliveriesLoop();
        defer host.mutex.unlock();
        // The client can have cancelled it meanwhile.
        const found = findLocked(host, .{ .request_number = request_number }) orelse return;
        const is_good = passOnLocked(host, found, result, &should_drain) catch blk: {
            finishLocked(host, found, .{ .failure = .no_answer }, &should_drain);
            break :blk false;
        };
        if (!is_good) return;
    }
    _ = sendPieces(host, request_number, font, .complete, .works);
}

/// Returns whether the client gets the font.
fn passOnLocked(host: *MockHost, found: Found, result: ?fonts.Result, should_drain: *bool) Allocator.Error!bool {
    const one = found.load;
    switch (result orelse return error.OutOfMemory) {
        .font => |font| {
            var answer = one.font.?.answer;
            answer.media_type = if (std.mem.startsWith(u8, font, "OTTO")) "font/otf" else "font/ttf";
            answer.size = font.len;
            try sendLocked(host, found.tab_id, one.wanted.id, .{ .answer = answer }, should_drain);
            one.forgetFont(host.allocator);
            one.expected = font.len;
            one.received = 0;
            return true;
        },
        .too_large => finishLocked(host, found, .{ .failure = .too_large }, should_drain),
        .woff2 => try refuseLocked(host, found, "this engine cannot read WOFF2", .damaged, should_drain),
        .damaged => |table| {
            var name = table orelse "    ".*;
            // The name comes from the file, so it can be anything.
            for (&name) |*letter| if (!std.ascii.isPrint(letter.*)) {
                letter.* = '?';
            };
            var buffer: [64]u8 = undefined;
            const reason = std.fmt.bufPrint(&buffer, "its table \"{s}\" is missing or damaged", .{name}) catch unreachable;
            try refuseLocked(host, found, if (table == null) "it is damaged, or no font at all" else reason, .damaged, should_drain);
        },
    }
    return false;
}

/// What stands for exactly this file, so that nobody has to load the same one twice. Only the engine can read it.
const Version = struct {
    header: []const u8,
    url: []const u8,
    value: []const u8,

    /// Null if the server does not say which one it is, or if nobody may keep the file.
    fn of(arena: Allocator, url: []const u8, response: *const types.RouteResponse) Allocator.Error!?[]const u8 {
        if (response.status < 200 or response.status >= 300 or hasWord(response.header("Cache-Control"), "no-store")) return null;
        const tag = std.mem.trim(u8, response.header("ETag") orelse "", " \t");
        if (tag.len > 0) return try std.mem.concat(arena, u8, &.{ "If-None-Match ", url, " ", tag });
        // `Vary: *` means that more than the request decides which file comes. So the date could belong to any of them.
        if (hasWord(response.header("Vary"), "*")) return null;
        const date = std.mem.trim(u8, response.header("Last-Modified") orelse return null, " \t");
        return if (date.len == 0) null else try std.mem.concat(arena, u8, &.{ "If-Modified-Since ", url, " ", date });
    }

    fn read(arena: Allocator, written: []const u8) Allocator.Error!?Version {
        const text = try arena.dupe(u8, written);
        var parts = std.mem.splitScalar(u8, text, ' ');
        const header, const url = .{ parts.first(), parts.next() orelse return null };
        const is_known = std.mem.eql(u8, header, "If-None-Match") or std.mem.eql(u8, header, "If-Modified-Since");
        return if (is_known) .{ .header = header, .url = url, .value = parts.rest() } else null;
    }
};

/// Whether a list in a header has this word
fn hasWord(header: ?[]const u8, word: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, header orelse return false, ", \t");
    return while (words.next()) |one| {
        if (std.ascii.eqlIgnoreCase(one, word)) break true;
    } else false;
}

// ============================================================================
// What the client hears
// ============================================================================

fn sendLocked(host: *MockHost, tab_id: TabID, id: u64, part: types.ResourceEvent.Part, should_drain: *bool) Allocator.Error!void {
    const event = types.ResourceEvent{ .id = id, .tab_id = tab_id, .part = part };
    try host.sendLocked(tab_id, .resource, mock_host.encodeResourceEvent(host.allocator, &event), should_drain);
}

/// Nothing more comes for this file.
fn finishLocked(host: *MockHost, found: Found, part: types.ResourceEvent.Part, should_drain: *bool) void {
    sendLocked(host, found.tab_id, found.load.wanted.id, part, should_drain) catch {};
    removeLocked(host, found);
}

fn removeLocked(host: *MockHost, found: Found) void {
    const i = std.mem.indexOfScalar(*Load, found.tab.resources.items, found.load).?;
    _ = found.tab.resources.orderedRemove(i);
    found.load.destroy(host.allocator);
}

/// The page does not get the file. The console says why.
fn refuseLocked(host: *MockHost, found: Found, reason: []const u8, failure: types.ResourceFailure, should_drain: *bool) Allocator.Error!void {
    const one = found.load;
    const last = if (one.redirects > 0) one.request.content.url else null;
    try explainLocked(host, found.tab_id, one.wanted.kind, .{ one.first.content.url, last }, reason, should_drain);
    finishLocked(host, found, .{ .failure = failure }, should_drain);
}

/// `urls` are what the page wants, and where the redirects have led.
fn explainLocked(host: *MockHost, tab_id: TabID, kind: types.ResourceKind, urls: struct { []const u8, ?[]const u8 }, reason: []const u8, should_drain: *bool) Allocator.Error!void {
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const detour = if (urls[1]) |last| try std.mem.concat(arena, u8, &.{ " after a redirect to ", try show(arena, last) }) else "";
    const message = try std.fmt.allocPrint(arena, "The {s} {s} is not loaded{s}: {s}.", .{ nounOf(kind), try show(arena, urls[0]), detour, reason });
    try host.sendLocked(tab_id, .console, mock_host.encodeConsole(host.allocator, tab_id, .@"error", message), should_drain);
}

/// An address for the console, without a password
pub fn show(arena: Allocator, written: []const u8) Allocator.Error![]const u8 {
    const known = try addresses.resolve(arena, written, "");
    const has_password = known != null and known.?.credentials.len > 0;
    var plain = known orelse addresses.Url{ .scheme = "", .path = "" };
    plain.credentials = "";
    const text, const rest = control_values.shorten(if (has_password) try plain.write(arena) else written);
    return std.mem.concat(arena, u8, &.{ text, rest });
}

fn nounOf(kind: types.ResourceKind) []const u8 {
    return switch (kind) {
        .image => "image",
        .font => "font",
        .model => "3D model",
        .video => "video",
        .part => "part of a stream",
    };
}

// ============================================================================
// Tests
// ============================================================================

const TestApp = @import("test_app.zig").TestApp;

const image_page = "<VStack id=\"page\"><AsyncImage id=\"image\"/><NavigationLink id=\"link\" destination=\"/next\"/></VStack>";
const cdn = "https://cdn.example";

fn open(policy: []const u8) !*TestApp {
    const app = try TestApp.openWith(&.{.{ .key = "Content-Security-Policy", .value = policy }}, image_page);
    errdefer app.close();
    try app.serve(&.{ "/a", "/b", cdn ++ "/a", cdn ++ "/b", cdn ++ "/images/a", "https://other.example/a" });
    return app;
}

/// The client wants a file for the image on the page.
fn want(app: *TestApp, kind: types.ResourceKind, url: []const u8) !void {
    try load(app.host, app.tab_id, &.{ .id = 1, .node_id = app.find("image").id, .kind = kind, .url = url });
}

fn says(comptime key: []const u8, comptime value: []const u8) types.KeyValue {
    return .{ .key = key, .value = value };
}

const png = types.RouteResponse{ .content_type = "image/png", .body = "png" };
/// The client gets it as it is, because the engine finds nothing to change in it.
const ttf = types.RouteResponse{ .content_type = "font/ttf", .body = fonts.small_file };
const whole_font = std.fmt.comptimePrint("{0d} bytes\n> 1: {0d} bytes\n> 1: the end\n", .{fonts.small_file.len});

test "the engine loads what a page shows" {
    const app = try open("");
    defer app.close();
    app.answers = &.{.{ .content_type = "Image/PNG; a=b", .headers = @constCast(&[_]types.KeyValue{says("Content-Length", "3")}), .body = "png" }};
    try want(app, .image, "a");
    try app.expectLog("GET https://app.example/a \n> 1: 200 image/png from https://app.example/a, 3 bytes\n> 1: \"png\"\n> 1: the end\n");
    // The type can be missing. The status is up to the client, because browsers also show an image that comes with 404.
    app.answers = &.{.{ .status = 404, .content_type = "", .body = "GIF89a" }};
    try want(app, .image, "/a#top");
    try app.expectLog("GET https://app.example/a#top \n> 1: 404 image/gif from https://app.example/a#top\n> 1: \"GIF89a\"\n> 1: the end\n");
    app.answers = &.{.{ .content_type = "image/png" }};
    try want(app, .image, "/a");
    try app.expectLog("GET https://app.example/a \n> 1: 200 image/png from https://app.example/a\n> 1: the end\n");

    // Nobody answers.
    try want(app, .image, "/c");
    try app.expectLog("> console: No route registered for the image https://app.example/c\n> 1: no_answer\n");
    try app.host.registerFailingRoute("/c", 500, "Broken", false);
    try want(app, .image, "/c");
    try app.expectLog("> 1: 500 text/plain from https://app.example/c\n> 1: the end\n");
    try app.host.registerFailingRoute("/c", null, "Broken", false);
    try want(app, .image, "/c");
    try app.expectLog("> 1: no_answer\n");
}

test "a file comes in small pieces, and also bit by bit" {
    const app = try open("");
    defer app.close();
    const large = try std.testing.allocator.alloc(u8, 2 * MAX_PIECE_BYTES + 5);
    defer std.testing.allocator.free(large);
    @memset(large, 'a');
    app.answers = &.{.{ .content_type = "image/png", .body = large }};
    try want(app, .image, "/a");
    try app.expectLog("GET https://app.example/a \n> 1: 200 image/png from https://app.example/a\n> 1: 262144 bytes\n> 1: 262144 bytes\n> 1: \"aaaaa\"\n> 1: the end\n");

    const start = "GET https://app.example/a \n> 1: 200 image/png from https://app.example/a";
    app.answers = &.{.{ .content_type = "image/png", .body = "1", .ending = .more_follows }};
    try want(app, .image, "/a");
    try app.expectLog(start ++ "\n> 1: \"1\"\n");
    try std.testing.expectEqual(.sent, app.host.sendBody(app.request_number, "2", .more_follows));
    try std.testing.expectEqual(.sent, app.host.sendBody(app.request_number, "", .more_follows));
    try std.testing.expectEqual(.closed, app.host.sendBody(app.request_number, "", .later));
    try std.testing.expectEqual(.sent, app.host.sendBody(app.request_number, "3", .complete));
    try std.testing.expectEqual(.closed, app.host.sendBody(app.request_number, "4", .complete));
    try app.expectLog("> 1: \"2\"\n> 1: \"3\"\n> 1: the end\n");

    // The size says when it is complete. Less than that is a broken connection.
    var headers = [_]types.KeyValue{says("Content-Length", "3")};
    for ([_]types.BodyEnding{ .complete, .more_follows, .broken }) |ending| {
        app.answers = &.{.{ .content_type = "image/png", .headers = &headers, .body = "1234", .ending = ending }};
        try want(app, .image, "/a");
        try app.expectLog(start ++ ", 3 bytes\n> 1: \"123\"\n> 1: the end\n");
    }
    for ([_]types.BodyEnding{ .complete, .broken }) |ending| {
        app.answers = &.{.{ .content_type = "image/png", .headers = &headers, .body = "12", .ending = ending }};
        try want(app, .image, "/a");
        try app.expectLog(start ++ ", 3 bytes\n> 1: \"12\"\n> 1: no_answer\n");
    }
}

test "the client says how many bytes it takes" {
    const app = try open("");
    defer app.close();
    const wanted = types.ResourceRequest{ .id = 1, .kind = .image, .url = "https://app.example/a", .max_bytes = 3 };
    const start = "GET https://app.example/a \n> 1: 200 image/png from https://app.example/a";
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "3", "123", ", 3 bytes\n> 1: \"123\"\n> 1: the end\n" },
        .{ "4", "1234", ", 4 bytes\n> 1: too_large\n" },
        .{ "?", "123", "\n> 1: \"123\"\n> 1: the end\n" },
        .{ "?", "1234", "\n> 1: too_large\n" },
    }) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case[0], case[1] });
        var headers = [_]types.KeyValue{.{ .key = "Content-Length", .value = case[0] }};
        app.answers = &.{.{ .content_type = "image/png", .headers = &headers, .body = case[1] }};
        try load(app.host, app.tab_id, &wanted);
        const expected = try std.mem.concat(std.testing.allocator, u8, &.{ start, case[2] });
        defer std.testing.allocator.free(expected);
        try app.expectLog(expected);
    }
}

test "the server of a page says what the page may load" {
    const Case = struct { []const u8, types.ResourceKind, []const u8, ?[]const u8 };
    for ([_]Case{
        .{ "img-src 'self'", .image, "/a", null },
        .{ "img-src 'self'", .image, cdn ++ "/a", "img-src 'self'" },
        .{ "img-src " ++ cdn ++ "/images/", .image, cdn ++ "/images/a", null },
        .{ "img-src " ++ cdn ++ "/images/", .image, cdn ++ "/a", "img-src " ++ cdn ++ "/images/" },
        .{ "default-src 'self'", .image, cdn ++ "/a", "default-src 'self'" },
        .{ "default-src 'self'; font-src 'none'", .font, "/a", "font-src 'none'" },
        .{ "default-src 'self'; media-src *", .video, cdn ++ "/a", null },
        .{ "media-src 'self'", .video, cdn ++ "/a", "media-src 'self'" },
        .{ "media-src 'self'", .part, cdn ++ "/a", "media-src 'self'" },
        // The playlist has it already, so nothing goes over the network. No browser asks the policy here.
        .{ "media-src 'none'", .part, "data:video/mp2t;base64,R0c=", null },
        // The standard has nothing for 3D models. So what counts for everything new counts for them.
        .{ "connect-src 'self'", .model, cdn ++ "/a", "connect-src 'self'" },
        .{ "img-src 'none'; font-src 'none'; media-src 'none'", .model, "/a", null },
        .{ "img-src 'self'", .image, "data:image/png;base64,AA==", "img-src 'self'" },
        .{ "img-src data:", .image, "data:image/png;base64,AA==", null },
    }) |case| {
        errdefer std.debug.print("{s}: {s}\n", .{ case[0], case[2] });
        const app = try open(case[0]);
        defer app.close();
        app.answers = &.{png};
        try want(app, case[1], case[2]);
        const directive = case[3] orelse {
            try std.testing.expectStringEndsWith(app.log.items, "> 1: the end\n");
            continue;
        };
        const expected = try std.fmt.allocPrint(std.testing.allocator, "> console: The {s} {s}{s} is not loaded: the server of the page does not allow it ({s} in Content-Security-Policy).\n> 1: not_allowed\n", .{
            nounOf(case[1]), if (case[2][0] == '/') "https://app.example" else "", case[2], directive,
        });
        defer std.testing.allocator.free(expected);
        try app.expectLog(expected);
    }
}

test "a page also may not load an address to which another one leads" {
    const start = "GET https://app.example/a \n";
    const loaded = "GET " ++ cdn ++ "/b \n> 1: 200 image/png from " ++ cdn ++ "/b\n> 1: \"png\"\n> 1: the end\n";
    const refused = "> console: The image https://app.example/a is not loaded after a redirect to ";
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "", cdn ++ "/b", loaded },
        // A page must not learn from its policy where a redirect leads. So the path in it does not count then.
        .{ "img-src 'self' " ++ cdn ++ "/images/", cdn ++ "/b", loaded },
        .{ "img-src 'self'", cdn ++ "/b", refused ++ cdn ++ "/b: the server of the page does not allow it (img-src 'self' in Content-Security-Policy).\n> 1: not_allowed\n" },
        .{ "", "http://cdn.example/b", refused ++ "http://cdn.example/b: the address needs https:.\n> 1: not_allowed\n" },
        .{ "", "data:image/png,a", refused ++ "data:image/png,a: the address needs https:.\n> 1: not_allowed\n" },
        .{ "", "https://ada:secret@cdn.example/b", refused ++ cdn ++ "/b: an address must not have a user name or a password.\n> 1: not_allowed\n" },
        .{ "", "https://192.168.0.1/b", refused ++ "https://192.168.0.1/b: a page must not load anything from the network of the user.\n> 1: not_allowed\n" },
        .{ "", "https://[", "> console: The image https://app.example/a is not loaded: its server leads to an address that is not valid.\n> 1: not_allowed\n" },
    }) |case| {
        errdefer std.debug.print("{s}: {s}\n", .{ case[0], case[1] });
        const app = try open(case[0]);
        defer app.close();
        app.answers = &.{ .{ .status = 302, .location = case[1] }, png };
        try want(app, .image, "/a");
        const expected = try std.mem.concat(std.testing.allocator, u8, &.{ start, case[2] });
        defer std.testing.allocator.free(expected);
        try app.expectLog(expected);
    }

    const app = try open("");
    defer app.close();
    var redirects: [mock_host.MAX_REDIRECTS + 1]types.RouteResponse = @splat(.{ .status = 307, .location = "/b" });
    app.answers = &redirects;
    try want(app, .image, "/a");
    try std.testing.expectEqual(0, app.answers.len);
    try std.testing.expectStringEndsWith(app.log.items, refused ++ "https://app.example/b: there are too many redirects.\n> 1: not_allowed\n");
    // One less is fine. Without an address, it is an answer like any other one.
    app.log.clearRetainingCapacity();
    app.answers = redirects[1..];
    try want(app, .image, "/a");
    try std.testing.expectStringEndsWith(app.log.items, "> 1: the end\n");
    app.answers = &.{.{ .status = 302, .content_type = "" }};
    app.log.clearRetainingCapacity();
    try want(app, .image, "/a");
    try app.expectLog(start ++ "> 1: 302 text/plain from https://app.example/a\n> 1: the end\n");
    // A server cannot lead to what an address holds itself.
    app.answers = &.{.{ .status = 302, .location = "data:video/mp2t,a" }};
    try want(app, .part, "/a");
    try app.expectLog(start ++ "> console: The part of a stream https://app.example/a is not loaded after a redirect to data:video/mp2t,a: the address needs https:.\n> 1: not_allowed\n");
}

test "another website has to let a page use its fonts and its 3D models" {
    const refused = " is not loaded: the server there does not let this page use it (Access-Control-Allow-Origin).\n> 1: not_allowed\n";
    for ([_]struct { types.ResourceKind, []const u8, ?[]const u8, bool }{
        .{ .font, "/a", null, true },
        .{ .font, cdn ++ "/a", null, false },
        .{ .font, cdn ++ "/a", " * ", true },
        .{ .font, cdn ++ "/a", "https://app.example", true },
        .{ .font, cdn ++ "/a", "https://app.example/", false },
        .{ .font, cdn ++ "/a", "https://other.example", false },
        .{ .font, cdn ++ "/a", "null", false },
        .{ .model, cdn ++ "/a", null, false },
        .{ .model, cdn ++ "/a", "*", true },
        .{ .image, cdn ++ "/a", null, true },
        .{ .video, cdn ++ "/a", null, true },
    }) |case| {
        errdefer std.debug.print("{s} {s} {?s}\n", .{ @tagName(case[0]), case[1], case[2] });
        const app = try open("");
        defer app.close();
        app.shows_headers = true;
        var headers = [_]types.KeyValue{.{ .key = "Access-Control-Allow-Origin", .value = case[2] orelse "" }};
        app.answers = &.{.{ .content_type = "font/ttf", .headers = if (case[2] != null) &headers else &.{}, .body = fonts.small_file }};
        try want(app, case[0], case[1]);
        const asks = (case[0] == .font or case[0] == .model) and case[1][0] != '/';
        try std.testing.expectEqual(asks, std.mem.indexOf(u8, app.log.items, "  Origin: https://app.example\n") != null);
        try std.testing.expectStringEndsWith(app.log.items, if (case[3]) "> 1: the end\n" else refused);
    }

    // The redirect needs it, too. If it leads to a third website, nobody there hears for which page that is, as in browsers.
    const allowed = [_]types.KeyValue{says("Access-Control-Allow-Origin", "*")};
    const for_page = [_]types.KeyValue{says("Access-Control-Allow-Origin", "https://app.example")};
    const for_nobody = [_]types.KeyValue{says("Access-Control-Allow-Origin", "null")};
    for ([_]struct { []const types.KeyValue, []const u8, []const types.KeyValue, []const u8, bool }{
        .{ &.{}, cdn ++ "/b", &allowed, "", false },
        .{ &allowed, cdn ++ "/b", &for_page, "https://app.example", true },
        .{ &allowed, "https://other.example/a", &allowed, "null", true },
        .{ &allowed, "https://other.example/a", &for_page, "null", false },
        .{ &allowed, "https://other.example/a", &for_nobody, "null", true },
        .{ &allowed, "https://app.example/a", &.{}, "null", false },
        .{ &allowed, "https://app.example/a", &allowed, "null", true },
    }, 0..) |case, i| {
        errdefer std.debug.print("redirect {d}\n", .{i});
        const app = try open("");
        defer app.close();
        app.shows_headers = true;
        app.answers = &.{
            .{ .status = 302, .location = case[1], .headers = @constCast(case[0]) },
            .{ .content_type = "font/ttf", .headers = @constCast(case[2]), .body = fonts.small_file },
        };
        try want(app, .font, cdn ++ "/a");
        const second = std.mem.lastIndexOf(u8, app.log.items, "GET ").?;
        var buffer: [64]u8 = undefined;
        if (case[3].len > 0) try std.testing.expect(std.mem.indexOf(u8, app.log.items[second..], try std.fmt.bufPrint(&buffer, "  Origin: {s}\n", .{case[3]})) != null) else try std.testing.expectEqual(0, second);
        try std.testing.expectStringEndsWith(app.log.items, if (case[4]) "> 1: the end\n" else "> 1: not_allowed\n");
    }
}

test "what a page may load does not change when another page covers it" {
    const app = try open("img-src 'self'");
    defer app.close();
    const old_image = app.find("image").id;
    const refused = "> console: The image " ++ cdn ++ "/a is not loaded: the server of the page does not allow it (img-src 'self' in Content-Security-Policy).\n> 1: not_allowed\n";
    const loaded = "GET " ++ cdn ++ "/a \n> 1: 200 image/png from " ++ cdn ++ "/a\n> 1: \"png\"\n> 1: the end\n";
    app.page = image_page;
    app.push("/next");
    app.log.clearRetainingCapacity();
    for ([_]struct { u64, []const u8 }{
        .{ app.find("image").id, loaded },
        .{ old_image, refused },
        // A screen of the app goes with the page in front. An element that is not there any more gets nothing.
        .{ 0, loaded },
        .{ 999, "> 1: not_allowed\n" },
    }) |case| {
        app.answers = &.{png};
        try load(app.host, app.tab_id, &.{ .id = 1, .node_id = case[0], .kind = .image, .url = cdn ++ "/a" });
        try app.expectLog(case[1]);
    }

    // What has begun goes on by the rules of its page, also if the page has gone.
    app.host.goHistory(app.tab_id, -1);
    app.log.clearRetainingCapacity();
    app.answers_later = true;
    try want(app, .image, "/a");
    const request_number = app.request_number;
    app.answers_later = false;
    _ = try app.host.loadVML(app.tab_id, "https://app.example/next", "<Text/>", false);
    app.log.clearRetainingCapacity();
    app.answers = &.{.{ .status = 302, .location = cdn ++ "/a" }};
    try std.testing.expectEqual(.sent, try app.answerTo(request_number));
    try app.expectLog("> console: The image https://app.example/a is not loaded after a redirect to " ++ cdn ++ "/a: the server of the page does not allow it (img-src 'self' in Content-Security-Policy).\n> 1: not_allowed\n");
}

test "without a page, only the address counts" {
    const app = try TestApp.openWith(&.{}, image_page);
    defer app.close();
    try app.serve(&.{ "/a", cdn ++ "/a" });
    const tab_id = try app.host.createTab(null, null);
    for ([_]struct { []const u8, []const u8 }{
        .{ "data:image/png;base64,cG5n", "> 1: 200 image/png from , 3 bytes\n> 1: \"png\"\n> 1: the end\n" },
        .{ cdn ++ "/a", "GET " ++ cdn ++ "/a \n> 1: 200 image/png from " ++ cdn ++ "/a\n> 1: \"png\"\n> 1: the end\n" },
        .{ "/a", "> console: The image /a is not loaded: the address is not valid.\n> 1: not_allowed\n" },
        .{ "https://localhost/a", "> console: The image https://localhost/a is not loaded: a page must not load anything from the network of the user.\n> 1: not_allowed\n" },
    }) |case| {
        app.answers = &.{png};
        try load(app.host, tab_id, &.{ .id = 1, .kind = .image, .url = case[0] });
        try app.expectLog(case[1]);
    }
}

/// Asks for an element of the page, and compares the answer: `y` for each address from which the page may load, and `n` for each other one.
fn expectAnswer(app: *TestApp, node_id: types.NodeID, kind: types.ResourceKind, base: []const u8, urls: []const []const u8, expected: []const u8) !void {
    const answer = try check(app.host, std.testing.allocator, app.tab_id, node_id, kind, base, urls);
    defer std.testing.allocator.free(answer);
    for (answer) |*one| one.* = if (one.* == 1) 'y' else if (one.* == 0) 'n' else '?';
    try std.testing.expectEqualStrings(expected, answer);
}

test "the client can ask first, and gets the same answer as for a load" {
    const urls = [_][]const u8{
        "/a",                      "a?b#c",            cdn ++ "/a",                      cdn ++ "/images/a",     "https://other.example/a",    "http://app.example/a",
        "https://192.168.0.1/a",   "https://[::1]/a",  "https://ada:secret@app.example", "//app.example:8443/a", "data:image/png;base64,cG5n", "data:font/ttf,ttf",
        "data:image/png;base64,a", "data:text/html,a", "blob:https://app.example/1",     "file:///etc/passwd",   "javascript:alert(1)",        "https://[",
        "",
    };
    for ([_][]const u8{
        "",
        "default-src 'self'",
        "default-src 'none'; img-src * data:; media-src " ++ cdn ++ "/images/; font-src 'self' data:; connect-src https:",
        "img-src 'self', img-src " ++ cdn,
        "media-src 'none'; img-src 'none'; font-src 'none'; connect-src 'none'",
    }) |policy| for (std.enums.values(types.ResourceKind)) |kind| for (urls) |url| {
        errdefer std.debug.print("{s}: {t} {s}\n", .{ policy, kind, url });
        const app = try open(policy);
        defer app.close();
        try want(app, kind, url);
        // The page may load a broken font. It just does not get it.
        const is_refused = std.mem.startsWith(u8, app.log.items, "> console: The ") and std.mem.endsWith(u8, app.log.items, "> 1: not_allowed\n");
        const message = app.log.items[0..if (is_refused) std.mem.indexOfScalar(u8, app.log.items, '\n').? + 1 else 0];
        const expected = try std.testing.allocator.dupe(u8, message);
        defer std.testing.allocator.free(expected);
        app.log.clearRetainingCapacity();
        try expectAnswer(app, app.find("image").id, kind, "", &.{url}, if (is_refused) "n" else "y");
        try app.expectLog(expected);
    };
}

test "the parts of a stream are relative to its playlist, and the console names each website once" {
    const app = try open("media-src 'self' " ++ cdn ++ "/films/");
    defer app.close();
    const parts = [_][]const u8{
        "1.ts",                       "../films/2.ts",              "../3.ts",                 "/4.ts",              "//app.example/5.ts",      "https://app.example/6.ts",
        "https://other.example/7.ts", "https://other.example/8.ts", "http://cdn.example/9.ts", "data:video/mp2t,G",  "data:video/mp2t,H",       "https://ada:secret@app.example/a",
        "https://[",                  "https://]",                  "https://10.0.0.1/a",      "https://10.0.0.1/b", "https://10.0.0.1:8443/b",
    };
    const answer = "yynnyynnnyynnnnnn";
    const by_the_policy = ": the server of the page does not allow it (media-src 'self' " ++ cdn ++ "/films/ in Content-Security-Policy).\n";
    const network = " is not loaded: a page must not load anything from the network of the user.\n";
    const messages = "> console: The part of a stream " ++ cdn ++ "/3.ts is not loaded" ++ by_the_policy ++
        "> console: The part of a stream https://other.example/7.ts is not loaded" ++ by_the_policy ++
        "> console: The part of a stream http://cdn.example/9.ts is not loaded: the address needs https:.\n" ++
        "> console: The part of a stream https://app.example/a is not loaded: an address must not have a user name or a password.\n" ++
        "> console: The part of a stream https://[ is not loaded: the address is not valid.\n" ++
        "> console: The part of a stream https://10.0.0.1/a" ++ network ++ "> console: The part of a stream https://10.0.0.1:8443/b" ++ network;
    const film = app.find("image").id;
    try expectAnswer(app, film, .part, cdn ++ "/films/list.m3u8?a=/b/", &parts, answer);
    try app.expectLog(messages);
    // The playlist of a live stream comes again every few seconds, with other parts.
    try expectAnswer(app, film, .part, cdn ++ "/films/list.m3u8", &.{ "10.ts", "/11.ts", "https://other.example/12.ts" }, "ynn");
    try app.expectLog("");
    // Another reason is something new. The playlist can be relative to the page.
    try expectAnswer(app, film, .part, "/films/list.m3u8", &.{ "1.ts", "http://other.example/1.ts" }, "yn");
    try app.expectLog("> console: The part of a stream http://other.example/1.ts is not loaded: the address needs https:.\n");
    // If the address of a playlist holds it, nothing can be relative to that.
    try expectAnswer(app, film, .part, "data:application/vnd.apple.mpegurl,a", &.{ "1.ts", "/1.ts", "https://app.example/1.ts" }, "nny");
    try app.expectLog("");
    // Each page has its own console.
    app.push("/next");
    app.log.clearRetainingCapacity();
    try expectAnswer(app, 0, .part, "", &.{ "http://other.example/1.ts", "https://other.example/1.ts" }, "ny");
    try app.expectLog("> console: The part of a stream http://other.example/1.ts is not loaded: the address needs https:.\n");
    try expectAnswer(app, film, .part, "", &.{ "http://other.example/1.ts", "https://other.example/1.ts" }, "nn");
    try app.expectLog("");
    // Nobody shows this video any more, or nobody asks for anything.
    try expectAnswer(app, 999, .part, "", &.{"/1.ts"}, "n");
    try expectAnswer(app, film, .part, "", &.{}, "");
    try app.expectLog("");
}

test "during development, the parts of a stream can also come from a server on this computer" {
    const app = try open("");
    defer app.close();
    const local = "http://localhost:4000";
    try app.own(&.{local});
    _ = try app.host.loadVML(app.tab_id, local ++ "/", image_page, false);
    const parts = [_][]const u8{ "1.ts", "http://localhost:5000/1.ts", "http://127.0.0.1:4000/1.ts", "http://cdn.example/1.ts", cdn ++ "/1.ts" };
    try expectAnswer(app, app.find("image").id, .part, "list.m3u8", &parts, "yynyy");
}

test "a playlist with thousands of websites does not fill the console" {
    const app = try open("media-src 'self'");
    defer app.close();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parts: [3000][]const u8 = undefined;
    for (&parts, 0..) |*part, i| part.* = try std.fmt.allocPrint(arena, "https://{d}.example/a", .{i});
    const answer = try arena.alloc(u8, parts.len);
    @memset(answer, 'n');
    for (0..2) |_| try expectAnswer(app, app.find("image").id, .part, "", &parts, answer);
    try std.testing.expectEqual(MAX_REFUSALS, std.mem.count(u8, app.log.items, "> console: "));
    app.log.clearRetainingCapacity();
}

test "without a page, or without an engine, the client also gets an answer" {
    const app = try open("media-src 'none'");
    defer app.close();
    app.tab_id = try app.host.createTab(null, null);
    app.log.clearRetainingCapacity();
    const urls = [_][]const u8{ cdn ++ "/a", "/a", "http://cdn.example/a" };
    try expectAnswer(app, 0, .part, "", &urls, "ynn");
    try app.expectLog("> console: The part of a stream /a is not loaded: the address is not valid.\n> console: The part of a stream http://cdn.example/a is not loaded: the address needs https:.\n");
    try expectAnswer(app, 0, .part, cdn ++ "/list.m3u8", &urls, "yyn");
    try expectAnswer(app, 7, .part, "", &urls, "nnn");
    try app.expectLog("");
    try std.testing.expectError(error.NoSuchTab, check(app.host, std.testing.allocator, 99, 0, .part, "", &urls));

    const host = try MockHost.create(std.testing.allocator, .programmatic, "swiftui", .none);
    defer host.destroy();
    host.start();
    const tab_id = try host.createTab(null, null);
    const answer = try check(host, std.testing.allocator, tab_id, 7, .part, "", &urls);
    defer std.testing.allocator.free(answer);
    try std.testing.expectEqualSlices(u8, &.{ 1, 1, 1 }, answer);
    host.shutdown();
    try std.testing.expectError(error.HostShutdown, check(host, std.testing.allocator, tab_id, 7, .part, "", &urls));
}

test "an address can hold an image, a font or a part of a stream itself" {
    const app = try open("");
    defer app.close();
    const refused = " is not loaded: ";
    for ([_]struct { types.ResourceKind, []const u8, []const u8 }{
        .{ .image, "data:image/png;base64,cG5n", "> 1: 200 image/png from , 3 bytes\n> 1: \"png\"\n> 1: the end\n" },
        .{ .image, "data:image/gif,", "> 1: 200 image/gif from , 0 bytes\n> 1: the end\n" },
        .{ .font, "data:application/x-font-ttf,ttf", "> console: The font data:application/x-font-ttf,ttf" ++ refused ++ "it is damaged, or no font at all.\n> 1: damaged\n" },
        // The type does not matter for a part. A key often has the one of a text.
        .{ .part, "data:video/mp2t;base64,R0c=", "> 1: 200 video/mp2t from , 2 bytes\n> 1: \"GG\"\n> 1: the end\n" },
        .{ .part, "data:;base64,MDEyMzQ1Njc4OWFiY2RlZg==", "> 1: 200 text/plain from , 16 bytes\n> 1: \"0123456789abcdef\"\n> 1: the end\n" },
        .{ .part, "data:;base64,a", "> console: The part of a stream data:;base64,a" ++ refused ++ "the address is not valid.\n> 1: not_allowed\n" },
        .{ .image, "data:image/svg+xml,<svg/>", "> console: The image data:image/svg+xml,<svg/>" ++ refused ++ "it holds no image that is made of pixels.\n> 1: not_allowed\n" },
        .{ .image, "data:font/ttf,ttf", "> console: The image data:font/ttf,ttf" ++ refused ++ "it holds no image that is made of pixels.\n> 1: not_allowed\n" },
        .{ .font, "data:image/png,png", "> console: The font data:image/png,png" ++ refused ++ "it holds no font.\n> 1: not_allowed\n" },
        .{ .image, "data:image/png;base64,a", "> console: The image data:image/png;base64,a" ++ refused ++ "the address is not valid.\n> 1: not_allowed\n" },
        .{ .video, "data:video/mp4,mp4", "> console: The video data:video/mp4,mp4" ++ refused ++ "the address needs https:.\n> 1: not_allowed\n" },
        .{ .model, "data:model/vnd.usdz+zip,a", "> console: The 3D model data:model/vnd.usdz+zip,a" ++ refused ++ "the address needs https:.\n> 1: not_allowed\n" },
        .{ .image, "//ada:secret@cdn.example/a", "> console: The image " ++ cdn ++ "/a" ++ refused ++ "an address must not have a user name or a password.\n> 1: not_allowed\n" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[1]});
        try want(app, case[0], case[1]);
        try app.expectLog(case[2]);
    }
}

test "the client only gets a font that the engine has checked" {
    const app = try open("");
    defer app.close();
    const start = "GET https://app.example/a \n";
    // However the server sends it, the client hears nothing until all of it is there.
    var headers = [_]types.KeyValue{says("ETag", "\"1\"")};
    app.answers = &.{.{ .content_type = "text/plain", .headers = &headers, .body = fonts.small_file[0..100], .ending = .more_follows }};
    try want(app, .font, "/a");
    try app.expectLog(start);
    try std.testing.expectEqual(.sent, app.host.sendBody(app.request_number, fonts.small_file[100..], .complete));
    try app.expectLog("> 1: 200 font/ttf from https://app.example/a, " ++ whole_font);
    try std.testing.expectEqualStrings("If-None-Match https://app.example/a \"1\"", app.version.?);

    const allocator = std.testing.allocator;
    const file = try allocator.dupe(u8, fonts.small_file);
    defer allocator.free(file);
    const glyf_at = std.mem.indexOf(u8, file, "glyf").?;
    fonts.put(u32, file, glyf_at + 8, 0x7FFFFFFC);
    const strange = try allocator.dupe(u8, file);
    defer allocator.free(strange);
    strange[glyf_at..][0..4].* = "g\x07\xFFf".*;
    for ([_]struct { []const u8, []const u8 }{
        .{ file, "its table \"glyf\" is missing or damaged" },
        .{ strange, "its table \"g??f\" is missing or damaged" },
        .{ "<!doctype html>", "it is damaged, or no font at all" },
        .{ "wOF2\x00\x01\x00\x00", "this engine cannot read WOFF2" },
    }) |case| {
        app.answers = &.{.{ .content_type = "font/ttf", .body = case[0] }};
        try want(app, .font, "/a");
        const expected = try std.fmt.allocPrint(allocator, start ++ "> console: The font https://app.example/a is not loaded: {s}.\n> 1: damaged\n", .{case[1]});
        defer allocator.free(expected);
        try app.expectLog(expected);
    }
    // No browser shows a font that comes with an error, so nobody gets its bytes.
    app.answers = &.{.{ .status = 404, .content_type = "font/ttf", .body = fonts.small_file }};
    try want(app, .font, "/a");
    try app.expectLog(start ++ "> 1: 404 font/ttf from https://app.example/a\n> 1: the end\n");
    app.answers = &.{.{ .content_type = "font/ttf", .body = fonts.small_file[0..100], .ending = .broken }};
    try want(app, .font, "/a");
    try app.expectLog(start ++ "> 1: no_answer\n");
    for ([_]u64{ fonts.small_file.len, fonts.small_file.len - 1 }) |max_bytes| {
        app.answers = &.{ttf};
        try load(app.host, app.tab_id, &.{ .id = 1, .kind = .font, .url = "/a", .max_bytes = max_bytes });
        try app.expectLog(if (max_bytes == fonts.small_file.len) start ++ "> 1: 200 font/ttf from https://app.example/a, " ++ whole_font else start ++ "> 1: too_large\n");
    }
    // A part of a font says nothing about the rest.
    try std.testing.expectError(error.InvalidArgument, load(app.host, app.tab_id, &.{ .id = 1, .kind = .font, .url = "/a", .range = .{ .offset = 0 } }));
}

test "a video comes in the parts that the player asks for" {
    const app = try open("");
    defer app.close();
    app.shows_headers = true;
    const start = "GET https://app.example/a\n  Accept: */*\n  Range: bytes=";
    const end = "\n  Accept-Encoding: identity\n";
    const part = [_]types.KeyValue{ says("Content-Range", "bytes 5-7/90"), says("Content-Length", "3") };
    for ([_]struct { types.ByteRange, types.RouteResponse, []const u8 }{
        .{ .{ .offset = 5, .length = 3 }, .{ .status = 206, .content_type = "video/mp4", .headers = @constCast(&part), .body = "567" }, start ++ "5-7" ++ end ++
            "> 1: 206 video/mp4 from https://app.example/a, 90 bytes, from byte 5 on\n> 1: \"567\"\n> 1: the end\n" },
        // Some servers send no parts, but the whole file.
        .{ .{ .offset = 5 }, .{ .content_type = "video/mp4", .body = "0123456789" }, start ++ "5-" ++ end ++
            "> 1: 200 video/mp4 from https://app.example/a\n> 1: \"0123456789\"\n> 1: the end\n" },
        .{ .{ .offset = 99, .length = 1 }, .{ .status = 416, .content_type = "", .headers = @constCast(&[_]types.KeyValue{says("Content-Range", "bytes */90")}) }, start ++ "99-99" ++ end ++
            "> 1: 416 text/plain from https://app.example/a, 90 bytes\n> 1: the end\n" },
        .{ .{ .offset = 6 }, .{ .status = 206, .content_type = "video/mp4", .headers = @constCast(&part), .body = "567" }, start ++ "6-" ++ end ++
            "> console: The server sends another part of the video https://app.example/a than the one that the client wants.\n> 1: no_answer\n" },
        .{ .{ .offset = std.math.maxInt(u64), .length = 9 }, .{ .status = 204, .content_type = "" }, start ++ "18446744073709551615-18446744073709551615" ++ end ++
            "> 1: 204 text/plain from https://app.example/a\n> 1: the end\n" },
    }) |case| {
        app.answers = &.{case[1]};
        try load(app.host, app.tab_id, &.{ .id = 1, .kind = .video, .url = "/a", .range = case[0] });
        try app.expectLog(case[2]);
    }
    try std.testing.expectError(error.InvalidArgument, load(app.host, app.tab_id, &.{ .id = 1, .kind = .video, .url = "/a", .range = .{ .offset = 5, .length = 0 } }));
}

test "the client does not get a file again that it still has" {
    const Case = struct {
        /// What the server says about the file, and what the engine sends the next time
        headers: []const types.KeyValue,
        asks: []const u8,
        can_be_kept: bool = true,
    };
    const tag = says("ETag", "\"1 a\"");
    const date = says("Last-Modified", "Thu, 24 Dec 2026 18:30:00 GMT");
    for ([_]Case{
        .{ .headers = &.{tag}, .asks = "  If-None-Match: \"1 a\"\n" },
        .{ .headers = &.{ date, tag }, .asks = "  If-None-Match: \"1 a\"\n" },
        .{ .headers = &.{date}, .asks = "  If-Modified-Since: Thu, 24 Dec 2026 18:30:00 GMT\n" },
        .{ .headers = &.{ tag, says("Vary", "Accept, *") }, .asks = "  If-None-Match: \"1 a\"\n" },
        .{ .headers = &.{ date, says("Vary", "*") }, .asks = "" },
        .{ .headers = &.{ tag, says("Cache-Control", "private, No-Store") }, .asks = "", .can_be_kept = false },
        .{ .headers = &.{}, .asks = "" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.asks});
        const app = try open("");
        defer app.close();
        app.shows_headers = true;
        app.answers = &.{ .{ .status = 302, .location = "/b" }, .{ .content_type = "image/png", .headers = @constCast(case.headers), .body = "png" } };
        try want(app, .image, "/a");
        try std.testing.expectEqual(case.asks.len > 0, app.version != null);
        try std.testing.expectEqual(case.can_be_kept, app.can_be_kept);
        app.log.clearRetainingCapacity();

        const known = try std.testing.allocator.dupe(u8, app.version orelse "nonsense");
        defer std.testing.allocator.free(known);
        // Only the address from which the file has come hears of it.
        app.answers = &.{ .{ .status = 302, .location = "/b" }, .{ .status = 304, .content_type = "" } };
        try load(app.host, app.tab_id, &.{ .id = 1, .kind = .image, .url = "/a", .known_version = known });
        const expected = try std.mem.concat(std.testing.allocator, u8, &.{
            "GET https://app.example/a\n  Accept: */*\nGET https://app.example/b\n  Accept: */*\n", case.asks,
            "> 1: 304  from https://app.example/b\n> 1: the end\n",
        });
        defer std.testing.allocator.free(expected);
        try app.expectLog(expected);
        try std.testing.expectEqualStrings(known, app.version.?);
    }
}

test "the client says what it can use" {
    const app = try open("");
    defer app.close();
    app.shows_headers = true;
    app.answers = &.{png};
    try load(app.host, app.tab_id, &.{ .id = 1, .kind = .image, .url = "/a", .accept = "image/avif, image/png" });
    try app.expectLog("GET https://app.example/a\n  Accept: image/avif, image/png\n> 1: 200 image/png from https://app.example/a\n> 1: \"png\"\n> 1: the end\n");
    // This is still the one of the last page.
    const accept = app.host.tabs.getPtr(app.tab_id).?.last_request_accept_header.?;
    try std.testing.expectStringStartsWith(accept, "text/swiftui+vml");
}

test "nothing comes any more when the client has cancelled a file, or when the tab is closed" {
    const app = try open("");
    defer app.close();
    app.answers_later = true;
    try want(app, .image, "/a");
    try std.testing.expectError(error.InvalidArgument, want(app, .image, "/b"));
    try app.expectLog("GET https://app.example/a \n");
    // The server is still busy.
    try std.testing.expectEqual(.later, app.host.sendBody(app.request_number, "png", .complete));
    cancel(app.host, 1);
    cancel(app.host, 1);
    try std.testing.expectEqual(.closed, try app.answerNow());
    try app.expectLog("");

    // In the middle of the file
    app.answers_later = false;
    app.answers = &.{.{ .content_type = "image/png", .body = "1", .ending = .more_follows }};
    try want(app, .image, "/a");
    cancel(app.host, 1);
    try std.testing.expectEqual(.closed, app.host.sendBody(app.request_number, "2", .complete));
    try app.expectLog("GET https://app.example/a \n> 1: 200 image/png from https://app.example/a\n> 1: \"1\"\n");

    // The client does it as soon as it has the first bytes, and asks for another file with the same number.
    const large = try std.testing.allocator.alloc(u8, 2 * MAX_PIECE_BYTES);
    defer std.testing.allocator.free(large);
    @memset(large, 'a');
    const Client = struct {
        fn onBytes(client: *TestApp, id: u64) void {
            client.on_bytes = null;
            cancel(client.host, id);
        }
        fn onBytesAndGoOn(client: *TestApp, id: u64) void {
            onBytes(client, id);
            client.answers = &.{png};
            want(client, .image, "/b") catch @panic("it is not cancelled");
        }
    };
    app.on_bytes = Client.onBytesAndGoOn;
    app.answers = &.{.{ .content_type = "image/png", .body = large }};
    try want(app, .image, "/a");
    try app.expectLog("GET https://app.example/a \n> 1: 200 image/png from https://app.example/a\n> 1: 262144 bytes\n" ++
        "GET https://app.example/b \n> 1: 200 image/png from https://app.example/b\n> 1: \"png\"\n> 1: the end\n");
    // With the last bytes, the end is already on its way.
    app.on_bytes = Client.onBytes;
    app.answers = &.{png};
    try want(app, .image, "/a");
    try app.expectLog("GET https://app.example/a \n> 1: 200 image/png from https://app.example/a\n> 1: \"png\"\n");

    app.answers_later = true;
    try want(app, .image, "/a");
    app.host.closeTab(app.tab_id, false);
    try std.testing.expectEqual(.closed, try app.answerNow());
    try app.expectLog("GET https://app.example/a \n> the tab is gone\n");
    try std.testing.expectError(error.NoSuchTab, load(app.host, app.tab_id, &.{ .id = 1, .kind = .image, .url = cdn ++ "/a" }));
}

test "a server can answer later with a file for a page" {
    const app = try open("img-src 'self'");
    defer app.close();
    app.answers_later = true;
    try want(app, .image, "/a");
    app.answers = &.{.{ .status = 302, .location = "/b" }};
    const first = app.request_number;
    try std.testing.expectEqual(.sent, try app.answerNow());
    try std.testing.expectEqual(.closed, try app.answerTo(first));
    app.answers = &.{.{ .content_type = "image/png", .body = "1", .ending = .more_follows }};
    try std.testing.expectEqual(.sent, try app.answerNow());
    try std.testing.expectEqual(.closed, try app.answerNow());
    try std.testing.expectEqual(.sent, app.host.sendBody(app.request_number, "2", .complete));
    try app.expectLog("GET https://app.example/a \nGET https://app.example/b \n> 1: 200 image/png from https://app.example/b\n> 1: \"1\"\n> 1: \"2\"\n> 1: the end\n");

    try want(app, .image, "/a");
    try std.testing.expectEqual(.sent, app.host.sendAnswerWire(app.request_number, ""));
    try app.expectLog("GET https://app.example/a \n> 1: no_answer\n");
    try want(app, .image, "/a");
    app.answers = &.{.{ .status = 302, .location = cdn ++ "/a" }};
    try std.testing.expectEqual(.sent, try app.answerNow());
    try std.testing.expectStringEndsWith(app.log.items, "> 1: not_allowed\n");
}

test "one route can answer everything that has no route of its own" {
    const app = try open("");
    defer app.close();
    try app.serve(&.{"*"});
    for ([_][]const u8{ "/c", "https://third.example/a?b" }) |url| {
        app.answers = &.{png};
        try want(app, .image, url);
        try std.testing.expectStringEndsWith(app.log.items, "> 1: the end\n");
        app.log.clearRetainingCapacity();
    }
    // The own route of an address comes first, and so does a cache. Without a network, there is only the cache.
    try app.host.registerRoute("/c", "<Text>c</Text>", false);
    try app.host.registerRoute("/d", "<Text>d</Text>", true);
    for ([_][]const u8{ "/c", "/d" }) |url| {
        try want(app, .image, url);
        try std.testing.expect(std.mem.indexOf(u8, app.log.items, "GET ") == null);
        app.log.clearRetainingCapacity();
    }
    app.host.setSimulatedOffline(true);
    try want(app, .image, "/d");
    try app.expectLog("> 1: 200 text/plain from https://app.example/d\n> 1: \"<Text>d</Text>\"\n> 1: the end\n");
    try want(app, .image, "/e");
    try app.expectLog("> 1: no_answer\n");
    // Pages come from there, too, also when they are loaded again.
    app.host.setSimulatedOffline(false);
    app.go("/e");
    app.host.reload(app.tab_id);
    try app.expectLog("GET https://app.example/e \n> page https://app.example/e\n" ** 2);
}

test "without an engine, a test sees what the client asks for" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .programmatic, "swiftui", .none);
    defer host.destroy();
    const tab_id = try host.createTab("https://app.example/", null);
    const wanted = types.ResourceRequest{ .id = 7, .node_id = 3, .kind = .video, .url = "/a", .accept = "video/mp4", .range = .{ .offset = 5 } };
    try load(host, tab_id, &wanted);
    cancel(host, 7);
    const answer = try host.query(allocator, .recorded_resources, 0);
    defer allocator.free(answer);
    var dec = @import("wire.zig").Decoder.init(answer);
    try std.testing.expectEqual(2, try dec.readU32());
    try std.testing.expectEqual(0, try dec.readU8());
    try std.testing.expectEqual(tab_id, try dec.readU64());
    var seen = try dec.readResourceRequest(allocator);
    defer seen.deinit(allocator);
    try std.testing.expectEqualDeep(wanted, seen);
    try std.testing.expectEqual(1, try dec.readU8());
    try std.testing.expectEqual(7, try dec.readU64());
    try dec.expectEnd();
}

test "every file that begins to load also ends, whatever happens at the same time" {
    const Client = struct {
        ends: [4 * 50]u8 = @splat(0),

        fn onMessage(ctx: ?*anyopaque, kind: mock_host.EventKind, _: TabID, payload: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (kind == .resource and payload[16] >= 2) self.ends[std.mem.readInt(u64, payload[0..8], .little)] += 1;
        }

        /// A server that answers later, but at once
        fn onRequest(ctx: ?*anyopaque, gpa: Allocator, request_wire: []const u8) Allocator.Error!?[]u8 {
            const host: *MockHost = @ptrCast(@alignCast(ctx.?));
            const number = std.mem.readInt(u64, request_wire[0..8], .little);
            const bytes = mock_host.encodeRouteResponse(std.heap.page_allocator, &png) catch unreachable;
            defer std.heap.page_allocator.free(bytes);
            _ = host.sendAnswerWire(number, bytes);
            return try mock_host.encodeRouteResponse(gpa, &.{ .ending = .later });
        }
    };
    const host = try MockHost.create(std.testing.allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    var client = Client{};
    try host.setDelegate(.{ .zig = .{ .func = Client.onMessage, .ctx = &client } });
    try host.registerRoute("/", "<Text/>", false);
    try host.registerDynamicRoute("/a", .{ .zig = .{ .func = Client.onRequest, .ctx = host } }, false);
    const tab_id = try host.createTab("https://app.example/", null);
    var is_cancelled: [client.ends.len]bool = @splat(false);
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, struct {
        fn run(shared: *MockHost, tab: TabID, first: usize, cancelled: []bool) void {
            var generator = std.Random.DefaultPrng.init(first);
            for (cancelled, first..) |*is_gone, id| {
                load(shared, tab, &.{ .id = id, .kind = .image, .url = "/a" }) catch @panic("nothing loads");
                if (id % 10 == 0) shared.reload(tab);
                if (generator.random().boolean()) {
                    is_gone.* = true;
                    cancel(shared, id);
                }
            }
        }
    }.run, .{ host, tab_id, i * 50, is_cancelled[i * 50 ..][0..50] });
    for (threads) |thread| thread.join();
    for (client.ends, is_cancelled) |ends, is_gone| try std.testing.expect(ends == 1 or (is_gone and ends == 0));
    try std.testing.expectEqual(0, host.tabs.getPtr(tab_id).?.resources.items.len);
}

test "asking whether a page may load survives running out of memory" {
    const Steps = struct {
        fn open(host: *MockHost, tab_id: TabID) void {
            _ = host.loadVML(tab_id, "https://app.example/", "<Text/>", false) catch return;
        }
        fn ask(host: *MockHost, tab_id: TabID) void {
            const answer = check(host, host.allocator, tab_id, 0, .video, "/list.m3u8", &.{ "1.ts", "http://cdn.example/1.ts", "https://[" }) catch return;
            defer host.allocator.free(answer);
            std.testing.expectEqualSlices(u8, &.{ 1, 0, 0 }, answer) catch @panic("a wrong answer");
        }
    };
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{Steps.open}, Steps.ask);
}

test "loading files for a page survives running out of memory" {
    const Steps = struct {
        fn serve(_: ?*anyopaque, allocator: Allocator, request_wire: []const u8) Allocator.Error!?[]u8 {
            const is_first = std.mem.indexOf(u8, request_wire, "example/a") != null;
            const policy = says("Content-Security-Policy", "img-src 'self'");
            const answer: types.RouteResponse = if (is_first)
                .{ .status = 302, .location = "/b", .headers = @constCast(&[_]types.KeyValue{says("Access-Control-Allow-Origin", "*")}) }
            else if (std.mem.indexOf(u8, request_wire, "example/c") != null)
                ttf
            else if (std.mem.indexOf(u8, request_wire, "example/b") != null)
                .{ .content_type = "image/png", .headers = @constCast(&[_]types.KeyValue{ says("ETag", "\"1\""), says("Access-Control-Allow-Origin", "null") }), .body = "png", .ending = .more_follows }
            else
                .{ .headers = @constCast(&[_]types.KeyValue{policy}), .body = image_page };
            return try mock_host.encodeRouteResponse(allocator, &answer);
        }

        fn open(host: *MockHost, tab_id: TabID) void {
            for ([_][]const u8{ "/", "/a", "/b", "/c", cdn ++ "/a", cdn ++ "/b" }) |url| host.registerDynamicRoute(url, .{ .zig = .{ .func = serve } }, false) catch return;
            host.navigate(tab_id, "https://app.example/", .none);
        }

        fn loadAll(host: *MockHost, tab_id: TabID) void {
            for ([_]types.ResourceRequest{
                .{ .id = 1, .kind = .image, .url = "/a", .known_version = "If-None-Match https://app.example/b \"1\"" },
                .{ .id = 2, .kind = .font, .url = cdn ++ "/a", .accept = "font/ttf" },
                .{ .id = 3, .kind = .image, .url = cdn ++ "/a" },
                .{ .id = 4, .kind = .video, .url = "/b", .range = .{ .offset = 0 } },
                .{ .id = 5, .kind = .font, .url = "data:font/ttf;base64,AAAA" },
                .{ .id = 6, .kind = .font, .url = "/c" },
            }) |wanted| {
                load(host, tab_id, &wanted) catch {};
                _ = host.sendBody(host.last_request_number, "png", .complete);
            }
            cancel(host, 1);
        }
    };
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{Steps.open}, Steps.loadAll);
}
