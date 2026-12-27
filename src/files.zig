//! Files that a server sends to the user (client-spec 9.6). The client says where a file goes, and the engine writes it there as it
//! comes. The page hears nothing of it.
//!
//! A server is a stranger. So the engine only writes where the client wants it, and only if nothing is there yet.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const disk = @import("disk.zig");
const requests = @import("requests.zig");
const Request = requests.Request;
const mock_host = @import("mock_host.zig");
const vml_parser = @import("vml_parser.zig");
const MockHost = mock_host.MockHost;
const TabState = mock_host.TabState;
const TabID = types.TabID;

/// How many files a tab loads at the same time
pub const MAX_FILES: usize = 10;
/// How often the engine goes on by itself after the connection has broken, as in Chrome
const MAX_TRIES: u8 = 5;
/// The client hears at most ten times a second how much is there.
const REPORT_INTERVAL_NS: u64 = 100 * std.time.ns_per_ms;

/// An answer that is a file
pub const Answer = struct {
    /// The last one, after all redirects
    request: *Request,
    /// With this number, a test sends the rest.
    request_number: u64,
    response: types.RouteResponse,
    name: []const u8,
    media_type: []const u8,
    is_attachment: bool,

    pub fn deinit(self: *Answer, allocator: Allocator) void {
        self.request.release();
        self.response.deinit(allocator);
        allocator.free(self.name);
        allocator.free(self.media_type);
    }
};

/// A file that is not complete yet
pub const File = struct {
    id: u64,
    answer: Answer,
    size: ?u64,
    /// Where the engine writes it. Null until the client has said it
    target: ?struct { file: disk.File, path: [:0]const u8 } = null,
    received: u64 = 0,
    /// How often the engine has gone on by itself after a broken connection
    tries: u8 = 0,
    /// The request for the rest that waits for its answer
    asked_number: ?u64 = null,
    /// The engine does not go on by itself any more. What has come stays on the disk, until the client says what to do.
    is_broken_off: bool = false,
    /// What the client knows, and since when
    reported: u64 = 0,
    reported_at_ns: ?u64 = null,

    /// What is on the disk goes, too.
    pub fn destroy(self: *File, allocator: Allocator) void {
        if (self.target) |target| {
            target.file.close() catch {};
            disk.delete(target.path);
            allocator.free(target.path);
        }
        self.answer.deinit(allocator);
        allocator.destroy(self);
    }
};

/// What the client has said about a file, for a test
pub const Recorded = struct { id: u64, is_retry: bool, response: types.FileResponse = .{} };

const Found = struct { tab_id: TabID, tab: *TabState, file: *File };

fn findLocked(host: *MockHost, key: union(enum) { id: u64, request_number: u64, asked_number: u64 }) ?Found {
    var tabs = host.tabs.iterator();
    while (tabs.next()) |entry| for (entry.value_ptr.files.items) |file| {
        const is_this = switch (key) {
            .id => |id| file.id == id,
            .request_number => |number| file.answer.request_number == number,
            .asked_number => |number| file.asked_number == number,
        };
        if (is_this) return .{ .tab_id = entry.key_ptr.*, .tab = entry.value_ptr, .file = file };
    };
    return null;
}

/// Tells the client about a file, as soon as its headers are there, unless the tab loads too many already. Takes over what is in
/// `answer`.
pub fn offer(host: *MockHost, tab_id: TabID, navigation: u64, answer: *Answer, cause: mock_host.Cause) Allocator.Error!enum { is_known, is_one_too_many } {
    const url = try answer.request.publicURL(host.allocator);
    defer host.allocator.free(url);
    host.mutex.lock();
    var should_drain = false;
    defer if (should_drain) host.drainDeliveriesLoop();
    defer host.mutex.unlock();
    const tab = host.tabs.getPtr(tab_id) orelse return .is_known;
    if (!tab.isUnderWay(navigation)) return .is_known;
    var loading_count: usize = 0;
    for (tab.files.items) |file| loading_count += @intFromBool(!file.is_broken_off);
    if (loading_count >= MAX_FILES) return .is_one_too_many;
    try tab.files.ensureUnusedCapacity(host.allocator, 1);

    const message = types.FileOffer{
        .id = host.nextRequestIDLocked(),
        .tab_id = tab_id,
        .url = url,
        .name = answer.name,
        .media_type = answer.media_type,
        .size = requests.sizeOf(&answer.response),
        .is_attachment = answer.is_attachment,
        .has_user_activation = !cause.is_from_page or (cause.tap orelse 0) > tab.used_tap,
    };
    const payload = try mock_host.encodeFileOffer(host.allocator, &message);
    const file = host.allocator.create(File) catch |err| {
        host.allocator.free(payload);
        return err;
    };
    file.* = .{ .id = message.id, .answer = answer.*, .size = message.size };
    answer.* = .{ .request = answer.request.retain(), .request_number = 0, .response = .{}, .name = "", .media_type = "", .is_attachment = false };
    tab.files.appendAssumeCapacity(file);
    if (cause.tap) |tap| _ = tab.useUp(tap);
    warnAboutPageLocked(host, tab_id, file, file.answer.response.body, &should_drain);
    try host.sendLocked(tab_id, .file, payload, &should_drain);
    return .is_known;
}

/// The client says where the file goes. Without a path, it does not want the file, or no longer.
pub fn respond(host: *MockHost, id: u64, path: ?[]const u8) void {
    const goes_on = blk: {
        host.mutex.lock();
        var should_drain = false;
        defer if (should_drain) host.drainDeliveriesLoop();
        defer host.mutex.unlock();
        recordLocked(host, id, false, path) catch {};
        const found = findLocked(host, .{ .id = id }) orelse return;
        const file = found.file;
        const written = path orelse {
            // From now on, nothing comes about this file.
            host.pending_deliveries.purgeByID(host.allocator, &.{ .file, .file_progress }, id);
            if (found.tab.question) |question| if (std.meta.eql(question.about, .{ .file = id })) {
                found.tab.question = null;
                host.cancelRequestLocked(found.tab_id, found.tab, .{ .kind = .dialog, .id = question.id }, &should_drain);
            };
            removeLocked(host, found);
            return;
        };
        if (file.target != null) return;
        if (createTarget(host.allocator, file, written)) |_| {} else |_| {
            finishLocked(host, found, .cannot_be_written, &should_drain);
            return;
        }
        break :blk takeLocked(host, found, file.answer.response.body, file.answer.response.ending, &should_drain) == .goes_on;
    };
    if (goes_on) askForRest(host, id, false);
}

/// The client wants a file again that has broken off.
pub fn retry(host: *MockHost, id: u64) void {
    {
        host.mutex.lock();
        var should_drain = false;
        defer if (should_drain) host.drainDeliveriesLoop();
        defer host.mutex.unlock();
        recordLocked(host, id, true, null) catch {};
        const found = findLocked(host, .{ .id = id }) orelse return;
        if (!found.file.is_broken_off) return;
        // Data only goes out twice if the user says so.
        if (found.file.answer.request.content.method == .post) return host.askLocked(found.tab_id, found.tab, .{ .file = id }, &should_drain) catch {};
    }
    loadAgain(host, id);
}

/// Goes on where the file has broken off. If nobody knows whether the server still has the same one, it starts again.
pub fn loadAgain(host: *MockHost, id: u64) void {
    {
        host.mutex.lock();
        defer host.mutex.unlock();
        const found = findLocked(host, .{ .id = id }) orelse return;
        if (!found.file.is_broken_off) return;
        found.file.is_broken_off = false;
        found.file.tries = 0;
    }
    askForRest(host, id, true);
}

fn recordLocked(host: *MockHost, id: u64, is_retry: bool, path: ?[]const u8) Allocator.Error!void {
    var response = types.FileResponse{ .path = if (path) |text| try host.allocator.dupe(u8, text) else null };
    errdefer response.deinit(host.allocator);
    try host.recorded_files.append(host.allocator, .{ .id = id, .is_retry = is_retry, .response = response });
}

fn createTarget(allocator: Allocator, file: *File, path: []const u8) !void {
    const copy = try allocator.dupeZ(u8, path);
    errdefer allocator.free(copy);
    const made = try disk.File.create(copy);
    file.target = .{ .file = made, .path = copy };
}

/// What becomes of the bytes that a test sends as a server
pub const Sent = enum(c_int) {
    sent = 0,
    /// The client has not said yet where the file goes, so the engine takes nothing.
    later = 1,
    /// Nobody wants them any more.
    closed = 2,
};

/// The next part of an answer
pub fn send(host: *MockHost, request_number: u64, bytes: []const u8, ending: types.BodyEnding) Sent {
    const id = blk: {
        host.mutex.lock();
        var should_drain = false;
        defer if (should_drain) host.drainDeliveriesLoop();
        defer host.mutex.unlock();
        const found = findLocked(host, .{ .request_number = request_number }) orelse
            return if (findLocked(host, .{ .asked_number = request_number }) == null) .closed else .later;
        const file = found.file;
        if (file.answer.response.ending != .more_follows) return .closed;
        if (file.target == null) return .later;
        file.answer.response.ending = ending;
        if (file.received == 0) warnAboutPageLocked(host, found.tab_id, file, bytes, &should_drain);
        const id = file.id;
        if (takeLocked(host, found, bytes, ending, &should_drain) != .goes_on) return .sent;
        break :blk id;
    };
    askForRest(host, id, false);
    return .sent;
}

/// Writes the next bytes, and tells the client. `goes_on` means that the connection has broken before the end.
fn takeLocked(host: *MockHost, found: Found, bytes: []const u8, ending: types.BodyEnding, should_drain: *bool) enum { is_settled, goes_on } {
    const file = found.file;
    // The server has said how many there are. What comes after that counts for nothing.
    const part = if (file.size) |size| bytes[0..@intCast(@min(bytes.len, size - file.received))] else bytes;
    writeLocked(host, file, part) catch {
        finishLocked(host, found, .cannot_be_written, should_drain);
        return .is_settled;
    };
    if (if (file.size) |size| file.received == size else ending == .complete) {
        finishLocked(host, found, .complete, should_drain);
        return .is_settled;
    }
    reportLocked(host, found, should_drain);
    return if (ending == .more_follows) .is_settled else .goes_on;
}

fn writeLocked(host: *MockHost, file: *File, bytes: []const u8) disk.Error!void {
    if (host.disk_space) |*space| {
        if (space.* < bytes.len) return error.CannotBeWritten;
        space.* -= bytes.len;
    }
    try file.target.?.file.write(bytes, file.received);
    file.received += bytes.len;
}

fn reportLocked(host: *MockHost, found: Found, should_drain: *bool) void {
    const file = found.file;
    if (file.received == file.reported) return;
    if (file.reported_at_ns) |last| if (host.nowLocked() -| last < REPORT_INTERVAL_NS) return;
    sendProgressLocked(host, found, .loading, should_drain);
}

fn sendProgressLocked(host: *MockHost, found: Found, state: types.FileState, should_drain: *bool) void {
    found.file.reported = found.file.received;
    found.file.reported_at_ns = host.nowLocked();
    const progress = types.FileProgress{ .id = found.file.id, .tab_id = found.tab_id, .received = found.file.received, .state = state };
    host.sendLocked(found.tab_id, .file_progress, mock_host.encodeFileProgress(host.allocator, &progress), should_drain) catch {};
}

/// The file is complete, or the engine does not go on by itself. If it cannot be written, nothing of it stays.
fn finishLocked(host: *MockHost, found: Found, state: types.FileState, should_drain: *bool) void {
    const file = found.file;
    var end_state = state;
    if (state == .complete) {
        const target = file.target.?;
        if (target.file.close()) |_| {
            host.allocator.free(target.path);
        } else |_| {
            end_state = .cannot_be_written;
            disk.delete(target.path);
            host.allocator.free(target.path);
        }
        file.target = null;
    }
    sendProgressLocked(host, found, end_state, should_drain);
    file.is_broken_off = end_state == .broken_off;
    if (!file.is_broken_off) removeLocked(host, found);
}

fn removeLocked(host: *MockHost, found: Found) void {
    const i = std.mem.indexOfScalar(*File, found.tab.files.items, found.file).?;
    _ = found.tab.files.orderedRemove(i);
    found.file.destroy(host.allocator);
}

/// The connection has broken. Asks for what is missing, as browsers do. `is_wanted` says that the client has asked for it.
fn askForRest(host: *MockHost, id: u64, is_wanted: bool) void {
    var is_first = true;
    while (true) {
        var next = nextRequest(host, id, is_wanted and is_first) orelse return;
        defer next.question.deinit(host);
        defer next.request.release();
        is_first = false;
        var resolution = host.ask(next.tab_id, &next.question, next.request, .{}) catch MockHost.RouteResolution.not_found;
        defer resolution.deinit(host.allocator);
        if (resolution == .later or takeRest(host, next.question.number, &resolution) != .goes_on) return;
    }
}

/// A route that answers later has its answer now.
pub fn sendAnswer(host: *MockHost, request_number: u64, resolution: *MockHost.RouteResolution) Sent {
    switch (takeRest(host, request_number, resolution)) {
        .goes_on => |id| askForRest(host, id, false),
        .is_settled => {},
        .is_unknown => return .closed,
    }
    return .sent;
}

/// What a server says when the engine asks for the rest. `goes_on` means that the engine has to ask again.
fn takeRest(host: *MockHost, request_number: u64, resolution: *MockHost.RouteResolution) union(enum) { goes_on: u64, is_settled, is_unknown } {
    host.mutex.lock();
    var should_drain = false;
    defer if (should_drain) host.drainDeliveriesLoop();
    defer host.mutex.unlock();
    // The client can have cancelled it meanwhile.
    const found = findLocked(host, .{ .asked_number = request_number }) orelse return .is_unknown;
    const file = found.file;
    file.asked_number = null;
    var only_status: types.RouteResponse = .{};
    defer only_status.deinit(host.allocator);
    const response = switch (resolution.*) {
        .answer => |*known| known,
        .failure => |failure| blk: {
            only_status.status = @intCast(std.math.clamp(failure.status orelse return .{ .goes_on = file.id }, 0, std.math.maxInt(u16)));
            break :blk &only_status;
        },
        .not_found, .later => return .{ .goes_on = file.id },
    };
    switch (useRest(host, found, response) catch .nothing) {
        .rest => {},
        .all_is_there => {
            finishLocked(host, found, .complete, &should_drain);
            return .is_settled;
        },
        .nothing => {
            finishLocked(host, found, .broken_off, &should_drain);
            return .is_settled;
        },
    }
    const kept = &file.answer.response;
    if (response.status == 206) {
        // A part does not have to repeat what the server has said about the file.
        std.mem.swap([]const u8, &kept.body, &response.body);
        kept.ending = response.ending;
    } else std.mem.swap(types.RouteResponse, kept, response);
    file.answer.request_number = request_number;
    const id = file.id;
    return if (takeLocked(host, found, kept.body, kept.ending, &should_drain) == .goes_on) .{ .goes_on = id } else .is_settled;
}

const Next = struct { tab_id: TabID, request: *Request, question: MockHost.Question };

/// Null if the engine cannot go on by itself. Then the file has broken off.
fn nextRequest(host: *MockHost, id: u64, is_wanted: bool) ?Next {
    host.mutex.lock();
    var should_drain = false;
    defer if (should_drain) host.drainDeliveriesLoop();
    defer host.mutex.unlock();
    const found = findLocked(host, .{ .id = id }) orelse return null;
    const file = found.file;
    var content = file.answer.request.content;
    // Without a mark for exactly this content, nobody knows whether the rest belongs to it.
    const validator = if (content.method == .get) requests.validatorOf(&file.answer.response) else null;
    if (is_wanted or (validator != null and file.tries < MAX_TRIES)) {
        if (!is_wanted) file.tries += 1;
        if (validator) |mark| content.range = .{ .start = file.received, .validator = mark };
        if (prepareLocked(host, found.tab_id, content)) |next| {
            file.asked_number = next.question.number;
            return next;
        } else |_| {}
    }
    finishLocked(host, found, .broken_off, &should_drain);
    return null;
}

fn prepareLocked(host: *MockHost, tab_id: TabID, content: Request.Content) Allocator.Error!Next {
    const request = try Request.create(host.allocator, content);
    errdefer request.release();
    return .{ .tab_id = tab_id, .request = request, .question = try host.prepareLocked(tab_id, request, true) };
}

/// What the answer to a request for the rest is good for
fn useRest(host: *MockHost, found: Found, response: *const types.RouteResponse) !enum { rest, all_is_there, nothing } {
    const file = found.file;
    const range = requests.ContentRange.read(response);
    switch (response.status) {
        206 => {
            const known = range orelse return .nothing;
            if (known.start != file.received or requests.isCompressed(response)) return .nothing;
            if (known.size) |size| if (size != file.size orelse size or size < file.received) return .nothing;
            const tag = response.header("ETag") orelse "";
            if (tag.len > 0 and !std.mem.eql(u8, tag, file.answer.response.header("ETag") orelse tag)) return .nothing;
            file.size = file.size orelse known.size;
            return .rest;
        },
        // The connection has broken right after the last byte.
        416 => return if (range != null and range.?.size == file.received) .all_is_there else .nothing,
        200 => {
            // The server sends all of it, for example because it has another version now. But it must still be such a file.
            var arena = std.heap.ArenaAllocator.init(host.allocator);
            defer arena.deinit();
            const meaning = try requests.meaningOf(arena.allocator(), response, host.dialectLocked(found.tab));
            if (meaning != .file or !std.mem.eql(u8, meaning.file.media_type, file.answer.media_type)) return .nothing;
            try file.target.?.file.cut(0);
            file.received = 0;
            file.size = requests.sizeOf(response);
            return .rest;
        },
        else => return .nothing,
    }
}

/// The clock has moved. The client hears the last number, also if nothing more comes for a while.
pub fn checkClock(host: *MockHost) void {
    host.mutex.lock();
    var should_drain = false;
    var tabs = host.tabs.iterator();
    while (tabs.next()) |entry| for (entry.value_ptr.files.items) |file| {
        reportLocked(host, .{ .tab_id = entry.key_ptr.*, .tab = entry.value_ptr, .file = file }, &should_drain);
    };
    host.mutex.unlock();
    if (should_drain) host.drainDeliveriesLoop();
}

/// Some servers send a page with the wrong type. Then the user gets a file with its source.
fn warnAboutPageLocked(host: *MockHost, tab_id: TabID, file: *const File, content: []const u8, should_drain: *bool) void {
    if (file.answer.is_attachment or !beginsLikePage(host, content)) return;
    const url = file.answer.request.publicURL(host.allocator) catch return;
    defer host.allocator.free(url);
    const message = std.fmt.allocPrint(host.allocator, "The server sends this as a file of the type {s}, but it begins like a VML page: {s}", .{ file.answer.media_type, url }) catch return;
    defer host.allocator.free(message);
    host.sendLocked(tab_id, .console, mock_host.encodeConsole(host.allocator, tab_id, .warning, message), should_drain) catch {};
}

fn beginsLikePage(host: *const MockHost, content: []const u8) bool {
    var rest = if (std.mem.startsWith(u8, content, "\xEF\xBB\xBF")) content[3..] else content;
    var had_doctype = false;
    while (true) {
        rest = std.mem.trimStart(u8, rest, " \t\r\n");
        if (!had_doctype) if (vml_parser.matchSafeLeadingDoctype(rest, 0)) |doctype| {
            had_doctype = true;
            rest = rest[doctype.end..];
            continue;
        };
        const end = if (std.mem.startsWith(u8, rest, "<?")) "?>" else if (std.mem.startsWith(u8, rest, "<!--")) "-->" else break;
        rest = rest[(std.mem.indexOf(u8, rest, end) orelse return false) + end.len ..];
    }
    if (rest.len < 2 or rest[0] != '<') return false;
    const name = rest[1 .. std.mem.indexOfAnyPos(u8, rest, 1, " \t\r\n/>") orelse return false];
    if (std.mem.eql(u8, name, "vml")) return true;
    return if (host.elementsLocked()) |elements| elements.lookup(name) != null else false;
}

// ============================================================================
// Tests
// ============================================================================

const TestApp = @import("test_app.zig").TestApp;

/// An app with a folder of its own
const TestDisk = struct {
    app: *TestApp,
    folder: std.testing.TmpDir,
    root: [:0]const u8,

    const gpa = std.testing.allocator;

    fn open(page: []const u8) !TestDisk {
        const app = try TestApp.open(page);
        errdefer app.close();
        app.host.setTime(0);
        var folder = std.testing.tmpDir(.{ .iterate = true });
        errdefer folder.cleanup();
        return .{ .app = app, .folder = folder, .root = try folder.dir.realPathFileAlloc(std.testing.io, ".", gpa) };
    }

    fn close(self: *TestDisk) void {
        self.app.close();
        gpa.free(self.root);
        self.folder.cleanup();
    }

    /// The client says where the last file goes.
    fn save(self: *TestDisk, name: []const u8) !void {
        const path = try std.fs.path.join(gpa, &.{ self.root, name });
        defer gpa.free(path);
        respond(self.app.host, self.app.file, path);
    }

    fn cancel(self: *TestDisk) void {
        respond(self.app.host, self.app.file, null);
    }

    fn receive(self: *TestDisk, bytes: []const u8, ending: types.BodyEnding) Sent {
        return send(self.app.host, self.app.request_number, bytes, ending);
    }

    fn navigate(self: *TestDisk, answers: []const types.RouteResponse) void {
        self.app.answers = answers;
        self.app.host.navigate(self.app.tab_id, "https://app.example/next", .none);
    }

    /// The names of all files, and what is in them
    fn expect(self: *TestDisk, expected: []const u8) !void {
        var found: std.ArrayList(u8) = .empty;
        defer found.deinit(gpa);
        var entries = self.folder.dir.iterate();
        while (try entries.next(std.testing.io)) |entry| {
            const content = try self.folder.dir.readFileAlloc(std.testing.io, entry.name, gpa, .unlimited);
            defer gpa.free(content);
            try found.print(gpa, "{s}: {s}\n", .{ entry.name, content });
        }
        try std.testing.expectEqualStrings(expected, found.items);
    }
};

const hears = "beforeunload window\n";
const get = "GET https://app.example/next \n";
const pdf = "application/pdf";
var tagged = [_]types.KeyValue{ .{ .key = "ETag", .value = "\"v1\"" }, .{ .key = "Content-Length", .value = "10" } };
const offered = get ++ "> file \"next\" application/pdf of 10 bytes from https://app.example/next\n";
const get_rest = "GET https://app.example/next bytes=";

test "a file goes where the client wants it, and the page stays" {
    var home = try TestDisk.open("<Text id=\"text\"/>");
    defer home.close();
    const app = home.app;
    app.is_page_listening = true;
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
    app.press("text");
    try app.expectLog("> can ask: 0\nclick text\n");
    var headers = [_]types.KeyValue{ .{ .key = "Content-Disposition", .value = "attachment; filename=\"../a b.pdf\"" }, .{ .key = "Content-Length", .value = "5" } };
    // Nobody knows before the answer that it is a file. So the page can ask first, as in a browser.
    // What comes after the number of bytes that the server has named counts for nothing.
    home.navigate(&.{.{ .content_type = "application/pdf; a=b", .headers = &headers, .body = "%PDF-more" }});
    try app.expectLog(hears ++ "> question before_unload from https://app.example\n");
    app.answerQuestion(true);
    try app.expectLog(get ++ "> file \"a b.pdf\" application/pdf of 5 bytes from https://app.example/next, to save\n");
    try home.expect("");
    try home.save("1");
    try app.expectLog("> 5 bytes, complete\n");
    // Now it belongs to the client.
    try home.save("2");
    home.cancel();
    try app.expectLog("");
    try home.expect("1: %PDF-\n");

    // An empty one, after a redirect
    app.runOnWindow(.addEventListener, &.{"beforeunload"});
    home.navigate(&.{ .{ .status = 302, .location = "/done?a=/b.exe" }, .{ .content_type = "text/csv" } });
    try home.save("3");
    try app.expectLog(hears ++ get ++ "GET https://app.example/done?a=/b.exe \n> file \"done\" text/csv of null bytes from https://app.example/done?a=/b.exe\n> 0 bytes, complete\n");
    // Without a path, the client does not want it.
    home.navigate(&.{.{ .content_type = pdf, .body = "a" }});
    home.cancel();
    try home.save("4");
    try app.expectLog(hears ++ get ++ "> file \"next\" application/pdf of null bytes from https://app.example/next\n");
    try std.testing.expectEqual(1, app.host.tabs.getPtr(app.tab_id).?.history.items.len);
}

test "a file comes in pieces, and the client hears ten times a second how much is there" {
    var home = try TestDisk.open("<Text/>");
    defer home.close();
    const app = home.app;
    home.navigate(&.{.{ .content_type = pdf, .headers = &tagged, .body = "12", .ending = .more_follows }});
    // The engine loads no more until the client has answered.
    try std.testing.expectEqual(.later, home.receive("34", .more_follows));
    try app.expectLog(offered);
    try home.save("a");
    try app.expectLog("> 2 bytes, loading\n");
    try std.testing.expectEqual(.sent, home.receive("34", .more_follows));
    app.host.advanceClock(99);
    try std.testing.expectEqual(.sent, home.receive("5", .more_follows));
    try app.expectLog("");
    // Nothing more comes for a while, but the client hears the last number.
    app.host.advanceClock(1);
    try app.expectLog("> 5 bytes, loading\n");
    app.host.advanceClock(5000);
    try app.expectLog("");
    try std.testing.expectEqual(.sent, home.receive("6", .more_follows));
    try app.expectLog("> 6 bytes, loading\n");
    try home.expect("a: 123456\n");
    try std.testing.expectEqual(.sent, home.receive("7890", .more_follows));
    try app.expectLog("> 10 bytes, complete\n");
    try std.testing.expectEqual(.closed, home.receive("1", .more_follows));

    // The user cancels it. Nothing comes after that, and nothing stays on the disk.
    home.navigate(&.{.{ .content_type = pdf, .headers = &tagged, .body = "12", .ending = .more_follows }});
    try home.save("b");
    try std.testing.expectEqual(.sent, home.receive("34", .more_follows));
    try home.expect("a: 1234567890\nb: 1234\n");
    home.cancel();
    app.host.advanceClock(1000);
    try std.testing.expectEqual(.closed, home.receive("5", .more_follows));
    try app.expectLog(offered ++ "> 2 bytes, loading\n");
    try home.expect("a: 1234567890\n");
}

test "a file that cannot be written leaves nothing behind" {
    var home = try TestDisk.open("<Text/>");
    defer home.close();
    const app = home.app;
    try home.folder.dir.writeFile(std.testing.io, .{ .sub_path = "mine", .data = "mine" });
    for ([_][]const u8{ "mine", "missing/a" }) |name| {
        home.navigate(&.{.{ .content_type = pdf, .headers = &tagged, .body = "1234567890" }});
        try home.save(name);
        try app.expectLog(offered ++ "> 0 bytes, cannot_be_written\n");
    }
    // The disk gets full.
    app.host.disk_space = 7;
    home.navigate(&.{.{ .content_type = pdf, .headers = &tagged, .body = "12345", .ending = .more_follows }});
    try home.save("a");
    try std.testing.expectEqual(.sent, home.receive("67890", .complete));
    try app.expectLog(offered ++ "> 5 bytes, loading\n> 5 bytes, cannot_be_written\n");
    try home.expect("mine: mine\n");
}

test "after a broken connection, the engine asks for the rest" {
    const Answer206 = struct {
        fn of(comptime range: []const u8, comptime body: []const u8, comptime ending: types.BodyEnding) types.RouteResponse {
            const headers = struct {
                var list = [_]types.KeyValue{ .{ .key = "Content-Range", .value = range }, .{ .key = "ETag", .value = "\"v1\"" } };
            };
            return .{ .status = 206, .content_type = pdf, .headers = &headers.list, .body = body, .ending = ending };
        }
    };
    var new_version = [_]types.KeyValue{ .{ .key = "ETag", .value = "\"v2\"" }, .{ .key = "Content-Length", .value = "3" } };
    var date_only = [_]types.KeyValue{.{ .key = "Last-Modified", .value = "Thu, 24 Dec 2026 10:00:00 GMT" }};
    var without_tag = [_]types.KeyValue{.{ .key = "Content-Length", .value = "10" }};
    var all_there = [_]types.KeyValue{.{ .key = "Content-Range", .value = "bytes */4" }};
    // A part does not have to repeat what the server has said about the file.
    var parts = [_]types.KeyValue{ .{ .key = "Content-Range", .value = "bytes 4-9/10" }, .{ .key = "Content-Range", .value = "bytes 6-9/10" } };
    var other_part = [_]types.KeyValue{ .{ .key = "Content-Range", .value = "bytes 4-9/10" }, .{ .key = "ETag", .value = "\"v2\"" } };
    const if_modified = " if it is still Thu, 24 Dec 2026 10:00:00 GMT\n";
    const first = types.RouteResponse{ .content_type = pdf, .headers = &tagged, .body = "1234", .ending = .broken };
    const first_without_size = types.RouteResponse{ .content_type = pdf, .headers = &date_only, .body = "1234", .ending = .broken };
    const unknown_size = get ++ "> file \"next\" application/pdf of null bytes from https://app.example/next\n";
    const at_4 = "> 4 bytes, loading\n" ++ get_rest ++ "4- if it is still \"v1\"\n";
    const broken_off = "> 4 bytes, broken_off\n";
    for ([_]struct { []const types.RouteResponse, []const u8, []const u8 }{
        .{ &.{ first, Answer206.of("bytes 4-9/10", "567890", .complete) }, offered ++ at_4 ++ "> 10 bytes, complete\n", "1234567890" },
        // The connection can break several times. A file that ends too early is broken, too.
        .{ &.{ first, Answer206.of("bytes 4-9/10", "56", .complete), Answer206.of("bytes 6-9/*", "7890", .broken) }, offered ++ at_4 ++ get_rest ++ "6- if it is still \"v1\"\n> 10 bytes, complete\n", "1234567890" },
        // The server has another version now.
        .{ &.{ first, .{ .content_type = pdf, .headers = &new_version, .body = "ABC" } }, offered ++ at_4 ++ "> 3 bytes, complete\n", "ABC" },
        // Instead of the file, it sends a page, an error, or other bytes than the engine has asked for.
        .{ &.{ first, .{ .body = "<Text/>" } }, offered ++ at_4 ++ broken_off, "1234" },
        .{ &.{ first, .{ .status = 403 } }, offered ++ at_4 ++ broken_off, "1234" },
        .{ &.{ first, .{ .content_type = "text/plain", .body = "Sorry" } }, offered ++ at_4 ++ broken_off, "1234" },
        .{ &.{ first, Answer206.of("bytes 0-9/10", "1234567890", .complete) }, offered ++ at_4 ++ broken_off, "1234" },
        .{ &.{ first, Answer206.of("bytes 4-9/11", "567890", .complete) }, offered ++ at_4 ++ broken_off, "1234" },
        .{ &.{ first, .{ .status = 206, .headers = &other_part, .body = "567890" } }, offered ++ at_4 ++ broken_off, "1234" },
        .{ &.{ first_without_size, .{ .status = 206, .headers = parts[0..1], .body = "56", .ending = .broken }, .{ .status = 206, .headers = parts[1..], .body = "7890" } }, unknown_size ++ "> 4 bytes, loading\n" ++ get_rest ++ "4-" ++ if_modified ++ get_rest ++ "6-" ++ if_modified ++ "> 10 bytes, complete\n", "1234567890" },
        // More is there already than the file would have.
        .{ &.{ first_without_size, Answer206.of("bytes 4-9/3", "567890", .complete) }, unknown_size ++ "> 4 bytes, loading\n" ++ get_rest ++ "4- if it is still Thu, 24 Dec 2026 10:00:00 GMT\n" ++ broken_off, "1234" },
        // Nobody knows whether it would still be the same file.
        .{ &.{.{ .content_type = pdf, .headers = &without_tag, .body = "1234", .ending = .broken }}, offered ++ "> 4 bytes, loading\n" ++ broken_off, "1234" },
        // The server has never said how long it is. It says so only now.
        .{ &.{ first_without_size, .{ .status = 416, .headers = &all_there } }, unknown_size ++ "> 4 bytes, loading\n" ++ get_rest ++ "4- if it is still Thu, 24 Dec 2026 10:00:00 GMT\n> 4 bytes, complete\n", "1234" },
        .{ &.{ first_without_size, Answer206.of("bytes 4-9/10", "567890", .complete) }, unknown_size ++ "> 4 bytes, loading\n" ++ get_rest ++ "4- if it is still Thu, 24 Dec 2026 10:00:00 GMT\n> 10 bytes, complete\n", "1234567890" },
        // Five times are enough.
        .{ &([_]types.RouteResponse{first} ++ [_]types.RouteResponse{Answer206.of("bytes 4-9/10", "", .broken)} ** 9), offered ++ "> 4 bytes, loading\n" ++ (get_rest ++ "4- if it is still \"v1\"\n") ** 5 ++ broken_off, "1234" },
    }, 1..) |case, number| for ([_]bool{ false, true }) |answers_later| {
        errdefer std.debug.print("in case {d}, answers later: {}\n", .{ number, answers_later });
        var home = try TestDisk.open("<Text/>");
        defer home.close();
        home.app.answers_later = answers_later;
        home.navigate(case[0]);
        if (answers_later) try std.testing.expectEqual(.sent, try home.app.answerNow());
        try home.save("a");
        while (answers_later and home.app.answers.len > 0 and try home.app.answerNow() == .sent) {}
        try home.app.expectLog(case[1]);
        const expected = try std.mem.concat(std.testing.allocator, u8, &.{ "a: ", case[2], "\n" });
        defer std.testing.allocator.free(expected);
        try home.expect(expected);
        // Only the client gives up a file that has broken off. A complete one belongs to it.
        home.cancel();
        try home.expect(if (std.mem.endsWith(u8, case[1], broken_off)) "" else expected);
    };
}

test "the rest of a file can come later, or not at all" {
    var home = try TestDisk.open("<Text/>");
    defer home.close();
    const app = home.app;
    home.navigate(&.{.{ .content_type = pdf, .headers = &tagged, .body = "1234", .ending = .broken }});
    // No request has this number.
    try std.testing.expectEqual(.closed, app.host.sendAnswerWire(0, ""));
    app.answers_later = true;
    try home.save("a");
    const asks = get_rest ++ "4- if it is still \"v1\"\n";
    try app.expectLog(offered ++ "> 4 bytes, loading\n" ++ asks);
    try std.testing.expectEqual(.later, app.host.sendBody(app.request_number, "567890", .complete));
    // The server does not answer after all, so the engine asks once more.
    const request_number = app.request_number;
    try std.testing.expectEqual(.sent, app.host.sendAnswerWire(request_number, ""));
    try app.expectLog(asks);
    try std.testing.expectEqual(.closed, app.host.sendAnswerWire(request_number, ""));
    home.cancel();
    try std.testing.expectEqual(.closed, try app.answerNow());
    try app.expectLog("");
    try home.expect("");
}

const broken_file = types.RouteResponse{ .content_type = pdf, .body = "1234", .ending = .broken };
const without_size = "> file \"next\" application/pdf of null bytes from https://app.example/next\n";

test "a file that has broken off goes on where it has stopped, if the client wants it" {
    var home = try TestDisk.open("<Text/>");
    defer home.close();
    const app = home.app;
    var part = [_]types.KeyValue{.{ .key = "Content-Range", .value = "bytes 4-9/10" }};
    const begins = types.RouteResponse{ .content_type = pdf, .headers = &tagged, .body = "12", .ending = .more_follows };
    const at_4 = get_rest ++ "4- if it is still \"v1\"\n";
    home.navigate(&.{ begins, .{ .status = 503 } });
    try home.save("a");
    _ = home.receive("34", .broken);
    try app.expectLog(offered ++ "> 2 bytes, loading\n" ++ at_4 ++ "> 4 bytes, broken_off\n");
    app.host.advanceClock(1000);
    try app.expectLog("");
    // The user goes on to another page, and the client tries the page again by itself. The file does not care.
    app.host.navigate(app.tab_id, "https://app.example/done", .none);
    app.host.retry(app.tab_id, false);
    try app.expectLog("GET https://app.example/done \n> page https://app.example/done\nGET https://app.example/done \n> page https://app.example/done\n");
    try home.expect("a: 1234\n");
    // Each time that the client wants it, the engine tries it again.
    app.answers = &.{ .{ .body = "<Text/>" }, .{ .status = 206, .headers = &part, .body = "567890" } };
    retry(app.host, app.file);
    try app.expectLog(at_4 ++ "> 4 bytes, broken_off\n");
    retry(app.host, app.file);
    try app.expectLog(at_4 ++ "> 10 bytes, complete\n");
    retry(app.host, app.file);
    try app.expectLog("");
    try home.expect("a: 1234567890\n");

    // Without a mark, the engine starts again. After the client has given it up, nothing is left to try.
    home.navigate(&.{ broken_file, broken_file });
    try home.save("b");
    retry(app.host, app.file);
    const broken_twice = "> 4 bytes, loading\n> 4 bytes, broken_off\n" ++ get ++ "> 4 bytes, broken_off\n";
    try app.expectLog(get ++ without_size ++ broken_twice);
    try home.expect("a: 1234567890\nb: 1234\n");
    home.cancel();
    retry(app.host, app.file);
    try app.expectLog("");
    try home.expect("a: 1234567890\n");

    // After five times, the engine gives up, but the client can ask for five more.
    const nothing_new = types.RouteResponse{ .status = 206, .headers = &part, .ending = .broken };
    home.navigate(&([_]types.RouteResponse{.{ .content_type = pdf, .headers = &tagged, .body = "1234", .ending = .broken }} ++ [_]types.RouteResponse{nothing_new} ** 11));
    try home.save("b");
    try app.expectLog(offered ++ "> 4 bytes, loading\n" ++ at_4 ** 5 ++ "> 4 bytes, broken_off\n");
    retry(app.host, app.file);
    try app.expectLog(at_4 ** 6 ++ "> 4 bytes, broken_off\n");
    home.cancel();

    // It can also be that it could not be written. Then everything is over.
    app.host.disk_space = 0;
    home.navigate(&.{broken_file});
    try home.save("c");
    retry(app.host, app.file);
    try app.expectLog(get ++ without_size ++ "> 0 bytes, cannot_be_written\n");
}

test "the data of a form only goes out again for a file if the user says so" {
    var home = try TestDisk.open("<WebForm id=\"form\" method=\"post\" action=\"/send\"><Button id=\"go\" type=\"submit\" name=\"a\" value=\"1\"/></WebForm>");
    defer home.close();
    const app = home.app;
    const sent = "POST https://app.example/send a=1\n";
    const send_again = "> question send_again from https://app.example\n";
    app.answers = &.{ .{ .content_type = pdf, .headers = &tagged, .body = "1234", .ending = .broken }, .{ .content_type = pdf, .body = "1" } };
    app.press("go");
    try home.save("a");
    try app.expectLog(sent ++ "> file \"send\" application/pdf of 10 bytes from https://app.example/send\n> 4 bytes, loading\n> 4 bytes, broken_off\n");
    retry(app.host, app.file);
    retry(app.host, app.file);
    try app.expectLog(send_again);
    app.answerQuestion(false);
    try app.expectLog("");
    try home.expect("a: 1234\n");
    retry(app.host, app.file);
    app.answerQuestion(true);
    try app.expectLog(send_again ++ sent ++ "> 1 bytes, complete\n");
    try home.expect("a: 1\n");

    // The question goes with the file.
    app.answers = &.{broken_file};
    app.press("go");
    try home.save("b");
    retry(app.host, app.file);
    app.log.clearRetainingCapacity();
    home.cancel();
    try app.expectLog("> forget the dialog\n");
    app.answerQuestion(true);
    try app.expectLog("");

    // After a redirect, the file is no longer the answer to the data.
    app.answers = &.{ .{ .status = 303, .location = "/next" }, broken_file, .{ .content_type = pdf, .body = "1" } };
    app.press("go");
    try home.save("b");
    retry(app.host, app.file);
    try app.expectLog(sent ++ get ++ without_size ++ "> 4 bytes, loading\n> 4 bytes, broken_off\n" ++ get ++ "> 1 bytes, complete\n");
}

test "each tap is for one file" {
    var home = try TestDisk.open("<Text id=\"text\"/>");
    defer home.close();
    const app = home.app;
    const Server = struct {
        fn slow(ctx: ?*anyopaque, allocator: Allocator, request_wire: []const u8) Allocator.Error!?[]u8 {
            const self: *TestApp = @ptrCast(@alignCast(ctx.?));
            self.host.advanceClock(20_000);
            return TestApp.onRequest(ctx, allocator, request_wire);
        }
    };
    try app.host.registerDynamicRoute("/next", .{ .zig = .{ .func = Server.slow, .ctx = app } }, false);
    app.answers = &([_]types.RouteResponse{.{ .content_type = pdf }} ** 6);
    // The client has opened the address.
    app.host.navigate(app.tab_id, "https://app.example/next", .none);
    try app.expectLog(get ++ without_size);
    const without_tap = get ++ "> file \"next\" application/pdf of null bytes from https://app.example/next, without a tap\n";
    app.runOnWindow(.@"location.assign", &.{"/next"});
    try app.expectLog(without_tap);
    // A tap counts from the start of the navigation, however long the server needs.
    app.press("text");
    app.runOnWindow(.@"location.assign", &.{"/next"});
    try app.expectLog(get ++ without_size);
    app.press("text");
    app.answers = &([_]types.RouteResponse{.{ .content_type = pdf }} ** 6);
    try app.host.registerDynamicRoute("/next", .{ .zig = .{ .func = TestApp.onRequest, .ctx = app } }, false);
    app.runOnWindow(.@"location.assign", &.{"/next"});
    app.runOnWindow(.@"location.assign", &.{"/next"});
    // The file has used up the tap for everything else, too.
    app.runOnWindow(.@"location.assign", &.{"https://bank.example/"});
    try app.expectLog(get ++ without_size ++ without_tap ++ "> open https://bank.example/ in the browser\n");
    try std.testing.expectEqual(null, app.host.tabs.getPtr(app.tab_id).?.last_user_input_ns);

    // While the server still thinks about the first one, a script asks for a second one. So the first one does not come any more.
    const Script = struct {
        fn assign(ctx: ?*anyopaque, allocator: Allocator, request_wire: []const u8) Allocator.Error!?[]u8 {
            const self: *TestApp = @ptrCast(@alignCast(ctx.?));
            self.runOnWindow(.@"location.assign", &.{"/done"});
            return TestApp.onRequest(ctx, allocator, request_wire);
        }
    };
    try app.host.registerDynamicRoute("/next", .{ .zig = .{ .func = Script.assign, .ctx = app } }, false);
    app.press("text");
    app.runOnWindow(.@"location.assign", &.{"/next"});
    try app.expectLog("GET https://app.example/done \n> file \"done\" application/pdf of null bytes from https://app.example/done\n" ++ get);
}

test "a client can take a file and change its mind at once" {
    var home = try TestDisk.open("<Text/>");
    defer home.close();
    const Client = struct {
        host: *MockHost,
        path: []const u8,
        messages: usize = 0,

        fn onMessage(ctx: ?*anyopaque, kind: mock_host.EventKind, _: TabID, payload: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (kind == .file_progress) self.messages += 1;
            if (kind != .file) return;
            const id = std.mem.readInt(u64, payload[0..8], .little);
            respond(self.host, id, self.path);
            respond(self.host, id, null);
        }
    };
    const path = try std.fs.path.join(std.testing.allocator, &.{ home.root, "a" });
    defer std.testing.allocator.free(path);
    var client = Client{ .host = home.app.host, .path = path };
    try home.app.host.setDelegate(.{ .zig = .{ .func = Client.onMessage, .ctx = &client } });
    home.navigate(&.{.{ .content_type = pdf, .body = "12", .ending = .more_follows }});
    try std.testing.expectEqual(0, client.messages);
    try home.expect("");
}

test "the files of a tab end with it, and there are never too many" {
    var home = try TestDisk.open("<Text/>");
    defer home.close();
    const app = home.app;
    const many = [_]types.RouteResponse{.{ .content_type = pdf, .body = "12", .ending = .more_follows }} ** (MAX_FILES + 2);
    home.navigate(&many);
    for (1..MAX_FILES) |_| app.host.navigate(app.tab_id, "https://app.example/next", .none);
    try home.save("a");
    app.log.clearRetainingCapacity();
    const request_number = app.request_number;
    app.host.navigate(app.tab_id, "https://app.example/next", .none);
    try app.expectLog(get ++ "> failure null https://app.example/next: This tab loads too many files at the same time.\n");
    // One that has broken off does not load any more, so there is room for another one.
    const broken_file_id = app.file;
    try std.testing.expectEqual(.sent, send(app.host, request_number, "", .broken));
    app.host.retry(app.tab_id, true);
    try home.save("b");
    respond(app.host, broken_file_id, null);
    try home.expect("b: 12\n");
    app.log.clearRetainingCapacity();
    app.host.closeTab(app.tab_id, true);
    try std.testing.expectEqual(.closed, home.receive("3", .complete));
    try app.expectLog("> the tab is gone\n");
    try home.expect("");
}

test "a step through the history and a reload can end with a file" {
    var home = try TestDisk.open("<Text/>");
    defer home.close();
    const app = home.app;
    // The engine has never got a page from this address, so it has to ask the server when it no longer has the page.
    app.runOnWindow(.@"history.replaceState", &.{"/?page=2"});
    app.host.navigate(app.tab_id, "https://app.example/done", .none);
    app.host.notifyMemoryPressure(1);
    app.log.clearRetainingCapacity();
    const answer = types.RouteResponse{ .content_type = pdf, .body = "1" };
    app.answers = &.{ answer, answer };
    app.host.goHistory(app.tab_id, -1);
    // The client can have gone back already.
    try app.expectLog("GET https://app.example/?page=2 \n> file \"\" application/pdf of null bytes from https://app.example/?page=2\n> still the page https://app.example/done\n");
    app.host.reload(app.tab_id);
    try app.expectLog("GET https://app.example/done \n> file \"done\" application/pdf of null bytes from https://app.example/done\n");

    // Without a page, `retry` asks for the first address again.
    app.answers = &.{ answer, .{ .body = "<Text/>" } };
    const tab_id = try app.host.createTab("https://app.example/next", null);
    app.host.retry(tab_id, true);
    try app.expectLog(get ++ without_size ++ get ++ "> page https://app.example/next\n");
}

test "the console says so if a server sends a page as a file" {
    var home = try TestDisk.open("<Text/>");
    defer home.close();
    const app = home.app;
    const warning = "> console: The server sends this as a file of the type text/plain, but it begins like a VML page: https://app.example/next\n";
    const file = "> file \"next\" text/plain of null bytes from https://app.example/next";
    var attachment = [_]types.KeyValue{.{ .key = "Content-Disposition", .value = "attachment" }};
    for ([_]struct { []const u8, bool }{
        .{ "<vml>", true },
        .{ "\xEF\xBB\xBF <?print wide?>\n<!-- a --><vml lang=\"de\">", true },
        .{ "<!doctype swiftui+vml>\n<vml><body/></vml>", true },
        .{ "<!DOCTYPE vml><vml>", true },
        .{ "<?print wide?><!-- a -->\n<!doctype swiftui+vml> <!-- b -->\n<vml>", true },
        .{ "<!doctype swiftui+vml><Button>A</Button>", true },
        // Not the doctype of a VML page, or not one of them
        .{ "<!doctype html><vml>", false },
        .{ "<!doctype swiftui+vml [<!ENTITY a \"b\">]><vml>", false },
        .{ "<!doctype swiftui+vml><!doctype swiftui+vml><vml>", false },
        .{ "<!doctype swiftui+vml>", false },
        .{ "<Button>A</Button>", true },
        .{ "<vmlx>", false },
        .{ "<svg/>", false },
        .{ "vml", false },
        .{ "<vml", false },
        .{ "<!-- <vml>", false },
        .{ "", false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        home.navigate(&.{.{ .content_type = "text/plain", .body = case[0] }});
        try app.expectLog(if (case[1]) get ++ warning ++ file ++ "\n" else get ++ file ++ "\n");
        home.cancel();
    }
    // The server says that this is meant to be a file.
    home.navigate(&.{.{ .content_type = "text/plain", .headers = &attachment, .body = "<vml>" }});
    try app.expectLog(get ++ file ++ ", to save\n");
    home.cancel();
    // The first bytes come later.
    home.navigate(&.{.{ .content_type = "text/plain", .ending = .more_follows }});
    try home.save("a");
    _ = home.receive("<vml/>", .complete);
    try app.expectLog(get ++ file ++ "\n" ++ warning ++ "> 6 bytes, complete\n");
}

test "another website can answer to data with a file, and nobody sees a password" {
    var home = try TestDisk.open("<WebForm id=\"form\" action=\"/send\"><SecureField name=\"pin\" value=\"1234\"/><Button id=\"go\" type=\"submit\"/>" ++
        "<Button id=\"pay\" type=\"submit\" formmethod=\"post\" formaction=\"https://pay.example/send\"/></WebForm>");
    defer home.close();
    const app = home.app;
    app.answers = &([_]types.RouteResponse{broken_file} ** 3);
    app.press("go");
    try app.expectLog("GET https://app.example/send?pin=1234 \n> file \"send\" application/pdf of null bytes from https://app.example/send\n");
    app.press("pay");
    try home.save("a");
    try app.expectLog("POST https://pay.example/send pin=1234\n> file \"send\" application/pdf of null bytes from https://pay.example/send\n> 4 bytes, loading\n> 4 bytes, broken_off\n");
    for (std.enums.values(mock_host.QueryKind)) |kind| {
        const answer = try app.host.query(std.testing.allocator, kind, app.tab_id);
        defer std.testing.allocator.free(answer);
        try std.testing.expect(std.mem.indexOf(u8, answer, "pin=") == null);
    }
}

test "loading files survives running out of memory" {
    const Steps = struct {
        var path: [std.fs.max_path_bytes]u8 = undefined;
        var path_length: usize = 0;
        /// The server does not answer for a while.
        var is_away = false;

        fn serve(ctx: ?*anyopaque, allocator: Allocator, request_wire: []const u8) Allocator.Error!?[]u8 {
            _ = ctx;
            const is_rest = std.mem.indexOf(u8, request_wire, "bytes=") != null;
            if (is_rest and is_away) return null;
            var headers = [_]types.KeyValue{ .{ .key = "ETag", .value = "\"a\"" }, .{ .key = "Content-Range", .value = "bytes 2-4/5" } };
            return try mock_host.encodeRouteResponse(allocator, &.{
                .status = if (is_rest) 206 else 200,
                .content_type = pdf,
                .headers = &headers,
                .body = if (is_rest) "345" else "12",
                .ending = if (is_rest) .complete else .broken,
            });
        }

        fn load(host: *MockHost, tab_id: TabID) void {
            disk.delete(path[0..path_length :0]);
            host.registerDynamicRoute("/a", .{ .zig = .{ .func = serve } }, false) catch return;
            host.navigate(tab_id, "/a", .none);
            respond(host, host.last_request_id, path[0..path_length]);
        }

        fn cancel(host: *MockHost, tab_id: TabID) void {
            host.navigate(tab_id, "/a", .none);
            respond(host, host.last_request_id, null);
        }

        fn loadAgain(host: *MockHost, tab_id: TabID) void {
            disk.delete(path[0..path_length :0]);
            host.navigate(tab_id, "/a", .none);
            const id = host.last_request_id;
            is_away = true;
            respond(host, id, path[0..path_length]);
            is_away = false;
            retry(host, id);
        }
    };
    var home = try TestDisk.open("<Text/>");
    defer home.close();
    Steps.path_length = (try std.fmt.bufPrintZ(&Steps.path, "{s}/a", .{home.root})).len;
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{}, Steps.load);
    // The last time, there was enough memory for all of it.
    try home.expect("a: 12345\n");
    disk.delete(Steps.path[0..Steps.path_length :0]);
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{Steps.load}, Steps.cancel);
    try mock_host.expectSurvivesOutOfMemoryAfter(&.{Steps.load}, Steps.loadAgain);
    try home.expect("a: 12345\n");
}
