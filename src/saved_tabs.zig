//! The system often ends an app that waits in the background, and opens its windows again later. As in a browser, a tab then has its whole
//! history again (client-spec 4.4 and 9.1): each entry with its address and its state, with what the user has typed there, and with the
//! places of its scroll views. The page in front loads at once, and every other one when somebody goes there.
//!
//! Only the engine reads the bytes. A client keeps them until the next start, so they can be damaged, or from somebody else.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const wire = @import("wire.zig");
const addresses = @import("addresses.zig");
const leaving = @import("leaving.zig");
const navigations = @import("navigations.zig");
const scroll_positions = @import("scroll_positions.zig");
const KeptValues = @import("kept_values.zig").KeptValues;
const Request = @import("requests.zig").Request;
const SessionStorage = @import("session_storage.zig").SessionStorage;
const mock_host = @import("mock_host.zig");
const HistoryEntry = mock_host.HistoryEntry;
const HostError = mock_host.HostError;
const MockHost = mock_host.MockHost;
const TabState = mock_host.TabState;
const TabID = types.TabID;

/// "FYT" and the version. Nobody reads what another version has written.
const MAGIC: u32 = 0x46595401;
const MAX_ENTRIES: usize = mock_host.MAX_HISTORY_ENTRIES + mock_host.MAX_ENTRIES_OUTSIDE;
/// What is there in any case: `MAGIC`, two numbers, the length of a key, and how many entries and sites follow
const FIXED_BYTES: usize = 4 + 8 + 4 + 4 + 4 + 4;

/// What the bytes only have if there is room for it, from the most important to the least
const Extra = enum { values, state, scrolls };
const Extras = std.EnumArray(Extra, ?[]const u8);

const Room = struct {
    left: usize,

    fn take(self: *Room, size: usize) bool {
        if (size > self.left) return false;
        self.left -= size;
        return true;
    }
};

/// An entry that can be saved
const Candidate = struct {
    key: []const u8,
    /// What is always there, and what else there is
    head: []const u8,
    extras: Extras,
    /// Entries with the same number show the same document, so only one of them has what the user has typed there.
    document: usize,
    is_in: bool = false,
    has: std.EnumSet(Extra) = .initEmpty(),

    fn take(self: *Candidate, room: *Room) bool {
        // Each extra has one byte that says whether it is there.
        self.is_in = room.take(self.head.len + std.enums.values(Extra).len);
        return self.is_in;
    }

    fn takeExtra(self: *Candidate, room: *Room, extra: Extra) void {
        const bytes = self.extras.get(extra) orelse return;
        if (self.is_in and room.take(4 + bytes.len)) self.has.insert(extra);
    }
};

/// Everything that the tab needs to come back. What counts most goes first, and what does not fit into `max_bytes` any more is left out. It
/// is empty if there is nothing to save.
pub fn save(host: *MockHost, result_allocator: Allocator, tab_id: TabID, max_bytes: usize) HostError![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    defer arena_state.deinit();
    host.mutex.lock();
    defer host.mutex.unlock();
    if (host.is_shutdown) return error.HostShutdown;
    const tab = host.tabs.getPtr(tab_id) orelse return error.NoSuchTab;
    return result_allocator.dupe(u8, try write(arena_state.allocator(), host, tab, max_bytes));
}

fn write(arena: Allocator, host: *MockHost, tab: *TabState, max_bytes: usize) Allocator.Error![]const u8 {
    const front = tab.entryInFront() orelse return "";
    var writer = Writer{ .arena = arena, .host = host, .tab = tab };
    const history = try arena.alloc(Candidate, tab.history.items.len);
    for (tab.history.items, history) |*entry, *candidate| candidate.* = try writer.describe(entry, false);
    const outside = try arena.alloc(Candidate, tab.outside.items.len);
    for (tab.outside.items, outside) |*entry, *candidate| candidate.* = try writer.describe(entry, true);

    // 1. The page in front, with everything that belongs to it
    var room = Room{ .left = max_bytes };
    if (!room.take(FIXED_BYTES + history[front].key.len) or !history[front].take(&room)) return "";
    var order: std.ArrayList(*Candidate) = .empty;
    try order.append(arena, &history[front]);
    for (std.enums.values(Extra)) |extra| history[front].takeExtra(&room, extra);

    // 2. All other entries. In the history, nothing can be missing between two of them.
    var i = front;
    while (i > 0 and history[i - 1].take(&room)) : (i -= 1) try order.append(arena, &history[i - 1]);
    const first = i;
    i = outside.len;
    while (i > 0) : (i -= 1) if (outside[i - 1].take(&room)) try order.append(arena, &outside[i - 1]);
    for (history[front + 1 ..]) |*candidate| if (candidate.take(&room)) try order.append(arena, candidate) else break;
    for (order.items[1..]) |candidate| candidate.takeExtra(&room, .state);

    // 3. What the scripts keep. Half of it could confuse them, so each site has everything or nothing. The one in front comes first.
    var sites: std.ArrayList([]const u8) = .empty;
    const own_site = try mock_host.originOf(arena, tab.history.items[front].url);
    for ([_]bool{ true, false }) |is_own| for (tab.session_storage.sites.keys()) |site| {
        if (std.mem.eql(u8, site, own_site) != is_own) continue;
        var enc = wire.Encoder.init(arena);
        try tab.session_storage.writeSite(&enc, site);
        if (room.take(enc.buf.items.len)) try sites.append(arena, enc.buf.items);
    };

    // 4. What the other pages need to look as before
    for (order.items[1..]) |candidate| candidate.takeExtra(&room, .scrolls);
    var has_values = try std.DynamicBitSetUnmanaged.initEmpty(arena, writer.documents.count());
    for (order.items, 0..) |candidate, place| {
        if (has_values.isSet(candidate.document)) continue;
        if (place > 0) candidate.takeExtra(&room, .values);
        if (candidate.has.contains(.values)) has_values.set(candidate.document);
    }

    var enc = wire.Encoder.init(arena);
    try enc.writeU32(MAGIC);
    try enc.writeU64(host.last_entry_id);
    try enc.writeU32(@intCast(tab.clientIndex(first)));
    try enc.writeStr(history[front].key);
    try enc.writeU32(@intCast(order.items.len));
    for ([_][]const Candidate{ history, outside }) |list| for (list) |*candidate| {
        if (!candidate.is_in) continue;
        try enc.buf.appendSlice(arena, candidate.head);
        for (std.enums.values(Extra)) |extra| try enc.writeOptBytes(if (candidate.has.contains(extra)) candidate.extras.get(extra) else null);
    };
    try enc.writeU32(@intCast(sites.items.len));
    for (sites.items) |site| try enc.buf.appendSlice(arena, site);
    std.debug.assert(enc.buf.items.len == max_bytes - room.left);
    return enc.buf.items;
}

const Writer = struct {
    arena: Allocator,
    host: *MockHost,
    tab: *TabState,
    /// What the user has typed on each page
    documents: std.AutoArrayHashMapUnmanaged(u64, ?[]const u8) = .empty,

    fn describe(self: *Writer, entry: *const HistoryEntry, is_outside: bool) Allocator.Error!Candidate {
        const document = try self.documents.getOrPut(self.arena, entry.page_number);
        if (!document.found_existing) document.value_ptr.* = try self.valuesOf(entry);

        var enc = wire.Encoder.init(self.arena);
        try enc.writeBool(is_outside);
        try enc.writeStr(entry.key);
        try enc.writeStr(try self.withoutPassword(entry.url));
        try enc.writeOptStr(entry.title);
        try enc.writeU8(@intFromEnum(entry.presentation_hint));
        try enc.writeU32(@intCast(document.index));
        try enc.writeBool(entry.is_left);
        try enc.writeBool(entry.scroll_restoration == .manual);
        return .{
            .key = entry.key,
            .head = enc.buf.items,
            .extras = .init(.{ .values = document.value_ptr.*, .state = entry.state, .scrolls = try self.scrollsOf(entry) }),
            .document = document.index,
        };
    }

    /// The answer to a form comes back by its address alone, so it can be another page.
    fn valuesOf(self: *Writer, entry: *const HistoryEntry) Allocator.Error!?[]const u8 {
        if (entry.request.content.method == .post) return null;
        const covered = self.tab.kept_pages.get(entry.page_number) orelse self.tab.taken_pages.get(entry.page_number);
        const page = if (self.tab.isInFront(entry)) &self.tab.page else if (covered) |kept| &kept.page else null;
        const values = if (page) |known|
            try KeptValues.of(self.host.allocator, &known.tree, self.host.elementsLocked()) orelse return null
        else
            (entry.values orelse return null).retain();
        defer values.release();
        var enc = wire.Encoder.init(self.arena);
        return if (try values.write(&enc)) enc.buf.items else null;
    }

    fn scrollsOf(self: *Writer, entry: *const HistoryEntry) Allocator.Error!?[]const u8 {
        const allocator = self.host.allocator;
        const is_in_front = if (self.tab.currentEntry()) |current| self.tab.history.items[current].id == entry.id else false;
        const scrolls = if (is_in_front) try self.host.saveScrollsLocked(self.tab) else entry.scrolls;
        defer if (is_in_front) scroll_positions.freeSaved(allocator, scrolls);
        if (scrolls.len == 0) return null;
        var enc = wire.Encoder.init(self.arena);
        try scroll_positions.writeSaved(&enc, scrolls);
        return enc.buf.items;
    }

    fn withoutPassword(self: *Writer, url: []const u8) Allocator.Error![]const u8 {
        if (!try addresses.hasCredentials(self.arena, url)) return url;
        var known = try addresses.resolve(self.arena, url, "") orelse return url;
        known.credentials = "";
        return known.write(self.arena);
    }
};

/// What the bytes say about an entry. Its texts are still in there.
const SavedEntry = struct {
    is_outside: bool,
    key: []const u8,
    url: []const u8,
    title: ?[]const u8,
    hint: types.PresentationHint,
    document: u32,
    is_left: bool,
    scroll_restoration: mock_host.ScrollRestoration,
    extras: Extras,

    fn read(arena: Allocator, dec: *wire.Decoder) wire.WireError!SavedEntry {
        var entry: SavedEntry = undefined;
        entry.is_outside = try dec.readBool();
        entry.key = try dec.readStrBorrowed();
        entry.url = try dec.readStrBorrowed();
        entry.title = if (try dec.readBool()) try dec.readStrBorrowed() else null;
        entry.hint = std.enums.fromInt(types.PresentationHint, try dec.readU8()) orelse return error.InvalidTag;
        entry.document = try dec.readU32();
        entry.is_left = try dec.readBool();
        entry.scroll_restoration = if (try dec.readBool()) .manual else .auto;
        for (std.enums.values(Extra)) |extra| entry.extras.set(extra, if (try dec.readBool()) try dec.readBytesBorrowed() else null);
        if (entry.key.len == 0 or entry.document >= MAX_ENTRIES) return error.LimitExceeded;
        if (entry.extras.get(.state)) |state| if (!try std.json.validate(arena, state)) return error.InvalidTag;
        return entry;
    }
};

/// Everything in the bytes, in the form that the tab needs
const Restored = struct {
    allocator: Allocator,
    last_entry_id: u64 = 0,
    first_index: u32 = 0,
    front: []const u8 = "",
    /// Those in the history, and those outside of it
    entries: [2]std.ArrayList(HistoryEntry) = .{ .empty, .empty },
    storage: SessionStorage = .{},

    fn deinit(self: *Restored) void {
        for (&self.entries) |*entries| {
            for (entries.items) |*entry| entry.deinit(self.allocator);
            entries.deinit(self.allocator);
        }
        self.storage.deinit(self.allocator);
    }

    fn read(self: *Restored, arena: Allocator, bytes: []const u8) wire.WireError!void {
        const allocator = self.allocator;
        var dec = wire.Decoder.init(bytes);
        if (try dec.readU32() != MAGIC) return error.InvalidMagic;
        self.last_entry_id = try dec.readU64();
        self.first_index = try dec.readU32();
        // So that nobody can count further than a number goes
        if (self.last_entry_id > std.math.maxInt(i64) or self.first_index > std.math.maxInt(i32) - mock_host.MAX_HISTORY_ENTRIES) return error.LimitExceeded;
        self.front = try dec.readStrBorrowed();

        var values = [_]?*KeptValues{null} ** MAX_ENTRIES;
        defer for (values) |known| if (known) |one| one.release();
        var keys: std.StringHashMapUnmanaged(void) = .empty;
        const count = try dec.readU32();
        if (count > MAX_ENTRIES) return error.LimitExceeded;
        for (0..count) |_| {
            const saved = try SavedEntry.read(arena, &dec);
            if ((try keys.getOrPut(arena, saved.key)).found_existing) return error.InvalidTag;
            const request = try Request.create(allocator, .{ .url = saved.url });
            defer request.release();
            var entry = try HistoryEntry.init(allocator, &.{ .url = saved.url, .title = saved.title }, request, "", saved.hint);
            errdefer entry.deinit(allocator);
            entry.key = try allocator.dupe(u8, saved.key);
            entry.page_number = saved.document;
            entry.is_left = saved.is_left;
            entry.scroll_restoration = saved.scroll_restoration;
            if (saved.extras.get(.state)) |state| entry.state = try allocator.dupe(u8, state);
            if (saved.extras.get(.scrolls)) |scrolls| {
                var part = wire.Decoder.init(scrolls);
                entry.scrolls = try scroll_positions.readSaved(allocator, &part);
                try part.expectEnd();
            }
            if (saved.extras.get(.values)) |typed| {
                if (values[saved.document] != null) return error.InvalidTag;
                var part = wire.Decoder.init(typed);
                values[saved.document] = try KeptValues.read(allocator, &part);
                try part.expectEnd();
            }
            try self.entries[@intFromBool(saved.is_outside)].append(allocator, entry);
        }
        if (self.entries[0].items.len > mock_host.MAX_HISTORY_ENTRIES or self.entries[1].items.len > mock_host.MAX_ENTRIES_OUTSIDE) return error.LimitExceeded;
        for (&self.entries) |*entries| for (entries.items) |*entry| entry.keepValues(values[@intCast(entry.page_number)]);

        const site_count = try dec.readU32();
        try dec.checkListPrealloc(site_count, wire.MAX_LIST_ITEMS, 8);
        for (0..site_count) |_| try self.storage.readSite(allocator, &dec);
        try dec.expectEnd();
    }

    /// Drops the addresses that do not belong to the app any more.
    fn dropForeignLocked(self: *Restored, host: *const MockHost) void {
        for (&self.entries) |*entries| {
            var i: usize = 0;
            while (i < entries.items.len) {
                if (host.isOwnLocked(entries.items[i].url)) {
                    i += 1;
                    continue;
                }
                var foreign = entries.orderedRemove(i);
                foreign.deinit(self.allocator);
            }
        }
    }

    fn find(self: *Restored, key: []const u8) ?*HistoryEntry {
        for (&self.entries) |*entries| for (entries.items) |*entry| if (std.mem.eql(u8, entry.key, key)) return entry;
        return null;
    }
};

/// Puts the history of a saved tab in place of the one that the tab has, and loads the page of the entry with this key, like a step through
/// the history. Without a key, that is the page that was in front. What the tab has shown so far is gone at once, and nobody is asked.
///
/// If the bytes are damaged, or if there is no such entry, nothing changes.
pub fn restore(host: *MockHost, tab_id: TabID, saved: []const u8, entry_key: []const u8) HostError!void {
    if (try host.recordRestore(tab_id, saved, entry_key)) return;
    const allocator = host.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    // After the exchange, this has what is left over.
    var restored = Restored{ .allocator = allocator };
    defer restored.deinit();
    restored.read(arena_state.allocator(), saved) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.ParseFailed;

    var page = mock_host.Page{ .document = .{ .url = try allocator.dupe(u8, mock_host.FALLBACK_URL) } };
    defer page.deinit(allocator);
    var dropped_pages: std.ArrayList(*mock_host.KeptPage) = .empty;
    defer mock_host.freeKeptPages(allocator, &dropped_pages);
    var should_drain = false;
    const step = blk: {
        host.mutex.lock();
        defer host.mutex.unlock();
        if (host.is_shutdown) return error.HostShutdown;
        const tab = host.tabs.getPtr(tab_id) orelse return error.NoSuchTab;
        restored.dropForeignLocked(host);
        const front = restored.find(if (entry_key.len > 0) entry_key else restored.front) orelse return error.InvalidArgument;

        // From here on, nothing can fail.
        navigations.supersedeLocked(host, tab_id, tab, .step, &should_drain);
        if (tab.departure) |*departure| departure.deinit(allocator);
        tab.departure = null;
        tab.forgetForms(allocator, false);
        host.endPageLocked(tab_id, tab, &should_drain);
        std.mem.swap(mock_host.Page, &tab.page, &page);
        if (tab.failed) |*failed| failed.deinit();
        tab.failed = null;

        host.last_entry_id = @max(host.last_entry_id, restored.last_entry_id);
        for (&restored.entries) |*entries| for (entries.items) |*entry| {
            host.last_entry_id += 1;
            entry.id = host.last_entry_id;
            entry.page_number += tab.last_page_number + 1;
        };
        tab.last_page_number += MAX_ENTRIES;
        const front_id = front.id;
        std.mem.swap(std.ArrayList(HistoryEntry), &tab.history, &restored.entries[0]);
        std.mem.swap(std.ArrayList(HistoryEntry), &tab.outside, &restored.entries[1]);
        std.mem.swap(SessionStorage, &tab.session_storage, &restored.storage);
        tab.history_base_index = restored.first_index;
        tab.current_index = -1;
        tab.tree_version +%= 1;
        host.dropPagesWithoutEntryLocked(tab_id, tab, &.{}, .client_has_forgotten, &dropped_pages, &should_drain);
        leaving.updateLocked(host, tab_id, tab, &should_drain);

        const step = tab.noteStep(front_id, true);
        tab.takeOver(step);
        break :blk step;
    };
    if (should_drain) host.drainDeliveriesLoop();
    defer host.letGoOfStep(tab_id, step);
    host.traverse(tab_id, step);
}

// ============================================================================
// Tests
// ============================================================================

const page_scripts = @import("page_scripts.zig");
const TestApp = @import("test_app.zig").TestApp;

const form = "<ScrollView id=\"page\"><TextField id=\"name\"/><SecureField id=\"password\"/></ScrollView>";
const plenty = 64 * 1024;

fn serve(app: *TestApp) !void {
    app.page = form;
    app.shows_history = true;
    app.shows_loading = true;
    try app.serve(&.{ "/orders", "/orders/42", "/item", "/mail", "/profile", "/other" });
}

fn expectScript(app: *TestApp, expected: []const u8, method: page_scripts.Name, arguments: []const []const u8) !void {
    var answer = try page_scripts.run(app.host, app.tab_id, 0, method, arguments);
    defer answer.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(expected, if (answer == .value) answer.value else answer.@"error".name);
}

fn saveTab(app: *TestApp, max_bytes: usize) ![]u8 {
    return save(app.host, std.testing.allocator, app.tab_id, max_bytes);
}

/// The user has opened the orders, one of them, its second tab, and on a sheet an item. They have typed something on two of these pages.
fn openOrders() !*TestApp {
    const app = try TestApp.open(form);
    errdefer app.close();
    try serve(app);
    app.go("/orders");
    app.push("/orders/42");
    app.typeInto("name", "Ada", true);
    app.typeInto("password", "Secret", true);
    try app.scroll("page", 300, null);
    app.runOnWindow(.@"history.pushState", &.{ "/orders/42?tab=2", "{\"tab\":2}" });
    app.runOnWindow(.@"sessionStorage.setItem", &.{ "cart", "3" });
    app.host.navigate(app.tab_id, "https://app.example/item", .sheet);
    app.typeInto("name", "Grace", true);
    try app.expectEntries("/ /orders /orders/42 /orders/42?tab=2 [/item]");
    app.log.clearRetainingCapacity();
    return app;
}

/// The system ends the app. The next start has a new engine, and its tab opens the first page before the client has what was saved.
fn restart(app: *TestApp, max_bytes: usize) !struct { *TestApp, []u8 } {
    const saved = try saveTab(app, max_bytes);
    errdefer std.testing.allocator.free(saved);
    app.close();
    const next = try TestApp.open(form);
    errdefer next.close();
    try serve(next);
    return .{ next, saved };
}

test "after a restart, a tab has its whole history again" {
    const app, const saved = try restart(try openOrders(), plenty);
    defer app.close();
    defer std.testing.allocator.free(saved);
    app.is_page_listening = true;
    try restore(app.host, app.tab_id, saved, "");
    const item = "https://app.example/item";
    try app.expectLog("> loads " ++ item ++ " at an unknown entry as sheet\nGET " ++ item ++ " \n> page " ++ item ++ " at 4 sheet\n");
    try app.expectEntries("/ /orders /orders/42 /orders/42?tab=2 [/item]");
    try app.expectText("name", "Grace");
    try app.expectText("password", "");
    try expectScript(app, "5", .@"history.length", &.{});
    try expectScript(app, "null", .@"history.state", &.{});
    try expectScript(app, "\"3\"", .@"sessionStorage.getItem", &.{"cart"});

    // A script goes back. Only now, the server gets the request for this page.
    try app.scroll("page", 1, null);
    const second = "https://app.example/orders/42?tab=2";
    app.runOnWindow(.@"history.back", &.{});
    try app.expectLog("beforeunload window\n> loads " ++ second ++ " at an unknown entry\nGET " ++ second ++ " \n> scroll page to 300\n> page " ++ second ++ " at 3 \n");
    try app.expectText("name", "Ada");
    try app.expectText("password", "");
    try expectScript(app, "{\"tab\":2}", .@"history.state", &.{});
    // Both entries still are the same document.
    app.runOnWindow(.@"history.back", &.{});
    try app.expectLog("> still the page https://app.example/orders/42 at 2 \npopstate window\n> scroll page to 300\n");
    try expectScript(app, "null", .@"history.state", &.{});
    app.host.goHistory(app.tab_id, 2);
    try app.expectLog("beforeunload window\n> scroll page to 1\n> page again " ++ item ++ " at 4 sheet\n");
}

test "the client says which page comes first" {
    const app, const saved = try restart(try openOrders(), plenty);
    defer app.close();
    defer std.testing.allocator.free(saved);
    // The user was on a sheet. So first comes the page below it.
    var key: []const u8 = "";
    var restored = Restored{ .allocator = std.testing.allocator };
    defer restored.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try restored.read(arena.allocator(), saved);
    key = restored.entries[0].items[3].key;
    const sheet = restored.entries[0].items[4].key;
    try std.testing.expectEqualStrings(sheet, restored.front);
    try restore(app.host, app.tab_id, saved, key);
    try app.expectEntries("/ /orders /orders/42 [/orders/42?tab=2] /item");
    app.log.clearRetainingCapacity();
    app.host.returnToEntry(app.tab_id, sheet, "https://app.example/item", &.{});
    try app.expectLog("> loads https://app.example/item at an unknown entry as sheet\nGET https://app.example/item \n> page https://app.example/item at 4 sheet\n");
    try app.expectText("name", "Grace");
    try app.expectEntries("/ /orders /orders/42 /orders/42?tab=2 [/item]");

    try std.testing.expectError(error.InvalidArgument, restore(app.host, app.tab_id, saved, "entry-99"));
    try std.testing.expectError(error.NoSuchTab, restore(app.host, 99, saved, ""));
    try std.testing.expectError(error.NoSuchTab, save(app.host, std.testing.allocator, 99, plenty));
    try app.expectEntries("/ /orders /orders/42 /orders/42?tab=2 [/item]");
}

test "pages of other stacks come back, too, and no key is used twice" {
    const first = try TestApp.open(form);
    {
        errdefer first.close();
        try serve(first);
        first.go("/mail");
        first.go("/profile");
        first.typeInto("name", "Ada", true);
        first.returnTo("/mail", &.{});
        first.returnTo("/", &.{"/mail"});
        first.go("/other");
        try first.expectEntries("/ [/other] + /profile");
    }
    const app, const saved = try restart(first, plenty);
    defer app.close();
    defer std.testing.allocator.free(saved);
    try restore(app.host, app.tab_id, saved, "");
    try app.expectEntries("/ [/other] + /profile");
    const tab = app.host.tabs.getPtr(app.tab_id).?;
    var known: std.StringHashMapUnmanaged(void) = .empty;
    defer known.deinit(std.testing.allocator);
    for (tab.allEntries()) |entries| for (entries) |*entry| try known.put(std.testing.allocator, entry.key, {});
    app.host.returnToEntry(app.tab_id, tab.outside.items[0].key, "https://app.example/profile", &.{});
    try app.expectEntries("/ /other [/profile]");
    try app.expectText("name", "Ada");
    app.go("/item");
    const new = tab.history.items[tab.currentEntry().?].key;
    // The mail is gone, but a client can still know its key.
    try std.testing.expect(!known.contains(new) and !std.mem.eql(u8, new, "entry-2"));
}

test "a tab that is saved while the engine brings a page back has what the user has typed there" {
    const Saved = struct {
        var bytes: []u8 = &.{};

        fn save(app: *TestApp) void {
            bytes = saveTab(app, plenty) catch &.{};
        }
    };
    const first = try openOrders();
    {
        errdefer first.close();
        first.answers_later = true;
        first.go("/other");
        // The client hears that `/other` does not come. By then, the step has taken the page.
        first.when_nothing_loads = Saved.save;
        first.host.goHistory(first.tab_id, -1);
    }
    first.close();
    defer std.testing.allocator.free(Saved.bytes);

    const app = try TestApp.open(form);
    defer app.close();
    try serve(app);
    try restore(app.host, app.tab_id, Saved.bytes, "");
    app.host.goHistory(app.tab_id, -1);
    try app.expectEntries("/ /orders /orders/42 [/orders/42?tab=2] /item");
    try app.expectText("name", "Ada");
}

const secrets = "<VStack><TextField id=\"name\"/><SecureField id=\"pin\"/><TextField id=\"shown\" autocomplete=\"Current-Password\"/>" ++
    "<TextField id=\"new\" autocomplete=\"new-password\"/><TextField id=\"card\" autocomplete=\"section-a billing cc-number\"/>" ++
    "<TextField id=\"code\" autocomplete=\"one-time-code\"/><TextField id=\"off\" autocomplete=\"off\"/><TextField id=\"token\" hidden=\"true\"/>" ++
    "<WebForm action=\"/send\"><SecureField id=\"query\" name=\"p\" value=\"\"/><Button id=\"go\" type=\"submit\"/></WebForm></VStack>";

test "no password, no code and no number of a card gets into the bytes" {
    const app = try TestApp.open(secrets);
    defer app.close();
    for ([_][]const u8{ "pin", "shown", "new", "card", "code", "off", "token", "query" }) |name| app.typeInto(name, "Geheim", true);
    app.typeInto("name", "Ada", true);
    // The page in front, one that waits, and one that the engine does not have any more
    for (0..3) |i| {
        const saved = try saveTab(app, plenty);
        defer std.testing.allocator.free(saved);
        errdefer std.debug.print("in round {d}: {s}\n", .{ i, saved });
        try std.testing.expect(std.mem.indexOf(u8, saved, "Ada") != null);
        try std.testing.expectEqual(null, std.mem.indexOf(u8, saved, "Geheim"));
        if (i == 0) {
            app.press("go");
            try app.expectLog("GET https://app.example/send?p=Geheim \n> page https://app.example/send\n");
        } else app.host.notifyMemoryPressure(1);
    }
    app.host.navigate(app.tab_id, "https://ada:Geheim@app.example/next", .none);
    const saved = try saveTab(app, plenty);
    defer std.testing.allocator.free(saved);
    try std.testing.expect(std.mem.indexOf(u8, saved, "https://app.example/next") != null);
    try std.testing.expectEqual(null, std.mem.indexOf(u8, saved, "Geheim"));
}

test "the answer to a form with post comes back by its address, without the data" {
    const first = try TestApp.open("<WebForm method=\"post\" action=\"/send\"><TextField id=\"name\" name=\"name\"/><Button id=\"go\" type=\"submit\"/></WebForm>");
    {
        errdefer first.close();
        first.typeInto("name", "Ada", true);
        first.answers = &.{.{ .body = form }};
        first.press("go");
        first.typeInto("name", "Grace", true);
    }
    const app, const saved = try restart(first, plenty);
    defer app.close();
    defer std.testing.allocator.free(saved);
    try std.testing.expectEqual(null, std.mem.indexOf(u8, saved, "Grace"));
    try restore(app.host, app.tab_id, saved, "");
    try app.expectLog("> loads https://app.example/send at an unknown entry\nGET https://app.example/send \n> page https://app.example/send at 1 \n");
    try app.expectText("name", "");
}

test "if there is little room, what counts most stays" {
    const allocator = std.testing.allocator;
    const app = try openOrders();
    defer app.close();
    const all = try saveTab(app, plenty);
    defer allocator.free(all);
    // From what counts most to what counts least: what is typed on the page in front, the entries, the states, what the scripts keep,
    // where the other pages were, and what is typed there. Two entries show the same page.
    var last = [_]usize{ 1, 5, 1, 1, 2, 2 };
    var max_bytes = all.len + 1;
    while (max_bytes > 0) {
        max_bytes -= 1;
        const saved = try saveTab(app, max_bytes);
        defer allocator.free(saved);
        errdefer std.debug.print("with {d} of {d} bytes\n", .{ max_bytes, all.len });
        try std.testing.expect(saved.len <= max_bytes);
        if (saved.len == 0) break;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var restored = Restored{ .allocator = allocator };
        defer restored.deinit();
        try restored.read(arena.allocator(), saved);
        const entries = restored.entries[0].items;
        // The page in front is always there, and those right before it.
        try std.testing.expectEqualStrings("https://app.example/item", entries[entries.len - 1].url);
        try std.testing.expectEqual(5, restored.first_index + entries.len);
        var now = [_]usize{ 0, entries.len, 0, restored.storage.sites.count(), 0, 0 };
        for (entries, 1..) |*entry, count| {
            now[if (count == entries.len) 0 else 5] += @intFromBool(entry.values != null);
            now[2] += @intFromBool(entry.state != null);
            now[4] += @intFromBool(entry.scrolls.len > 0);
        }
        if (max_bytes >= all.len) try std.testing.expectEqual(last, now);
        // With less room, there is never more of anything, unless something goes that counts more.
        for (now, last) |count, before| if (count != before) {
            try std.testing.expect(count < before);
            break;
        };
        last = now;
    }
    // At last, only the address of the page in front was left.
    try std.testing.expectEqual([_]usize{ 0, 1, 0, 0, 0, 0 }, last);
}

test "a long text on the page in front stays, or it goes alone" {
    const allocator = std.testing.allocator;
    const app = try openOrders();
    defer app.close();
    const text = try allocator.alloc(u8, 5000);
    defer allocator.free(text);
    @memset(text, 'a');
    app.typeInto("name", text, true);
    // One byte decides between the text and everything else.
    var max_bytes = text.len;
    const alone = while (max_bytes < plenty) : (max_bytes += 1) {
        const saved = try saveTab(app, max_bytes);
        if (std.mem.indexOf(u8, saved, text) != null) break saved;
        allocator.free(saved);
    } else return error.TestUnexpectedResult;
    defer allocator.free(alone);
    const others = try saveTab(app, max_bytes - 1);
    defer allocator.free(others);
    for ([_][]const u8{ alone, others }, [_]usize{ 1, 5 }) |saved, count| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var restored = Restored{ .allocator = allocator };
        defer restored.deinit();
        try restored.read(arena.allocator(), saved);
        try std.testing.expectEqual(count, restored.entries[0].items.len);
    }
}

test "without a network, the page waits until there is one, and nothing gets lost" {
    const app, const saved = try restart(try openOrders(), plenty);
    defer app.close();
    defer std.testing.allocator.free(saved);
    app.host.setSimulatedOffline(true);
    try restore(app.host, app.tab_id, saved, "");
    app.log.clearRetainingCapacity();
    // The system can end the app again before the page was there.
    const again = try saveTab(app, plenty);
    defer std.testing.allocator.free(again);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var restored = Restored{ .allocator = std.testing.allocator };
    defer restored.deinit();
    try restored.read(arena.allocator(), again);
    try std.testing.expectEqual(5, restored.entries[0].items.len);
    try std.testing.expectEqualStrings("https://app.example/item", restored.find(restored.front).?.url);
    try std.testing.expect(restored.find(restored.front).?.values != null);

    app.host.setSimulatedOffline(false);
    app.host.retry(app.tab_id, true);
    try app.expectLog("> loads https://app.example/item at an unknown entry as sheet\nGET https://app.example/item \n> page https://app.example/item at 4 sheet\n");
    try app.expectText("name", "Grace");
}

test "the user can also go back before the page has come, or stop it" {
    const app, const saved = try restart(try openOrders(), plenty);
    defer app.close();
    defer std.testing.allocator.free(saved);
    app.answers_later = true;
    try restore(app.host, app.tab_id, saved, "");
    app.log.clearRetainingCapacity();
    app.host.stop(app.tab_id);
    try app.expectLog("> loads nothing: stopped\n");
    app.host.retry(app.tab_id, true);
    try app.expectLog("> loads https://app.example/item at an unknown entry as sheet\nGET https://app.example/item \n");
    app.host.goHistory(app.tab_id, -1);
    _ = try app.answerNow();
    try app.expectLog("> loads nothing: superseded\n> loads https://app.example/orders/42?tab=2 at an unknown entry\nGET https://app.example/orders/42?tab=2 \n" ++
        "> page https://app.example/orders/42?tab=2 at 3 \n");
    try app.expectEntries("/ /orders /orders/42 [/orders/42?tab=2] /item");
}

test "nobody is asked about the page that the tab has shown so far" {
    const app, const saved = try restart(try openOrders(), plenty);
    defer app.close();
    defer std.testing.allocator.free(saved);
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
    app.typeInto("name", "Mary", true);
    app.go("/other");
    app.openDialog(7);
    try app.expectLog("> can ask: 0\n> question before_unload from https://app.example\n> question confirm from https://app.example\n");
    try restore(app.host, app.tab_id, saved, "");
    try app.expectLog("> forget the dialog\n> forget the dialog\n> can ask: -1\n> loads https://app.example/item at an unknown entry as sheet\n" ++
        "GET https://app.example/item \n> page https://app.example/item at 4 sheet\n");
    // It works a second time, too.
    try restore(app.host, app.tab_id, saved, "");
    try app.expectLog("> loads https://app.example/item again as sheet\nGET https://app.example/item \n> page https://app.example/item at 4 sheet\n");
    try app.expectEntries("/ /orders /orders/42 /orders/42?tab=2 [/item]");
}

test "an address that does not belong to the app any more is left out" {
    const app = try openOrders();
    defer app.close();
    try app.own(&.{ TestApp.origin, "https://pay.example" });
    app.host.navigate(app.tab_id, "https://pay.example/", .none);
    const saved = try saveTab(app, plenty);
    defer std.testing.allocator.free(saved);
    try app.own(&.{TestApp.origin});
    try std.testing.expectError(error.InvalidArgument, restore(app.host, app.tab_id, saved, ""));
    app.host.goHistory(app.tab_id, -1);
    const next = try saveTab(app, plenty);
    defer std.testing.allocator.free(next);
    try restore(app.host, app.tab_id, next, "");
    try app.expectEntries("/ /orders /orders/42 /orders/42?tab=2 [/item]");
}

test "damaged bytes change nothing" {
    const allocator = std.testing.allocator;
    const app = try openOrders();
    defer app.close();
    const saved = try saveTab(app, plenty);
    defer allocator.free(saved);
    for (0..saved.len) |length| try std.testing.expectError(error.ParseFailed, restore(app.host, app.tab_id, saved[0..length], ""));
    const longer = try std.mem.concat(allocator, u8, &.{ saved, "a" });
    defer allocator.free(longer);
    try std.testing.expectError(error.ParseFailed, restore(app.host, app.tab_id, longer, ""));
    // Another version
    const other = try allocator.dupe(u8, saved);
    defer allocator.free(other);
    other[0] = 2;
    try std.testing.expectError(error.ParseFailed, restore(app.host, app.tab_id, other, ""));
    try app.expectLog("");
    try app.expectEntries("/ /orders /orders/42 /orders/42?tab=2 [/item]");
}

test "whatever is in the bytes, the engine goes on" {
    const allocator = std.testing.allocator;
    const app = try openOrders();
    defer app.close();
    app.runOnWindow(.@"history.replaceState", &.{ "/item?a", "[1,\"b\",null]" });
    const saved = try saveTab(app, plenty);
    defer allocator.free(saved);
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    var accepted: usize = 0;
    for (0..3000) |round| {
        const bytes = try allocator.dupe(u8, saved);
        defer allocator.free(bytes);
        if (round % 3 == 0) random.bytes(bytes[4..]) else for (0..1 + random.uintLessThan(usize, 4)) |_| {
            const place = 4 + random.uintLessThan(usize, bytes.len - 4);
            // Mostly small numbers, because a length is one.
            bytes[place] = if (random.boolean()) random.int(u8) else random.uintLessThan(u8, 9);
        }
        restore(app.host, app.tab_id, bytes, "") catch continue;
        accepted += 1;
        // The user goes through all pages, and the app saves the tab again.
        for (0..4) |_| app.host.goHistory(app.tab_id, -1);
        app.host.goHistory(app.tab_id, 3);
        app.runOnWindow(.@"history.pushState", &.{"/other"});
        app.go("/orders");
        allocator.free(try saveTab(app, plenty));
        app.log.clearRetainingCapacity();
    }
    // So the changes have got further than the first checks.
    try std.testing.expect(accepted > 300);
}

test "it survives running out of memory" {
    const Steps = struct {
        fn typeAndLeave(host: *MockHost, tab_id: TabID) void {
            host.registerDialectManifest(&.{ .dialect = "swiftui", .elements = @constCast(&[_]types.ElementDefinitionSpec{
                .{ .tag_name = "TextField", .form_role = .control, .control_state_schema = .text },
            }) }) catch return;
            for ([_][]const u8{ "/", "/next" }) |path| host.registerRoute(path, "<TextField name=\"name\"/>", false) catch return;
            host.navigate(tab_id, "https://app.example/", .none);
            // The document is the first node.
            host.dispatchInput(tab_id, &.{ .edit_control = .{ .node_id = 2, .state = .{ .text = .{ .value = "Ada" } }, .edit_revision = 1, .is_final = true } }, null);
            var answer = page_scripts.run(host, tab_id, 0, .@"sessionStorage.setItem", &.{ "a", "1" }) catch return;
            answer.deinit(host.allocator);
            host.navigate(tab_id, "https://app.example/next", .push);
        }
        fn saveAndRestore(host: *MockHost, tab_id: TabID) void {
            const saved = save(host, std.testing.allocator, tab_id, plenty) catch return;
            defer std.testing.allocator.free(saved);
            restore(host, tab_id, saved, "") catch return;
            host.goHistory(tab_id, -1);
        }
    };
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{Steps.typeAndLeave}, Steps.saveAndRestore);
}
