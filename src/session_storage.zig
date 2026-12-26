//! What the scripts of a tab keep for as long as the tab is there (HTML, `sessionStorage`). Each site has its own.
const std = @import("std");
const Allocator = std.mem.Allocator;
const wire = @import("wire.zig");

pub const SessionStorage = struct {
    /// By the origin of the site, such as `https://app.example`
    sites: std.StringArrayHashMapUnmanaged(Items) = .empty,

    pub const Items = std.StringArrayHashMapUnmanaged([]const u8);

    /// How much each site can keep, as in browsers
    pub const MAX_BYTES: usize = 5 * 1024 * 1024;

    pub fn deinit(self: *SessionStorage, allocator: Allocator) void {
        for (self.sites.keys(), self.sites.values()) |site, *items| {
            allocator.free(site);
            freeItems(allocator, items);
        }
        self.sites.deinit(allocator);
        self.* = .{};
    }

    fn freeItems(allocator: Allocator, items: *Items) void {
        for (items.keys(), items.values()) |key, value| for ([_][]const u8{ key, value }) |text| allocator.free(text);
        items.deinit(allocator);
    }

    pub fn get(self: *const SessionStorage, site: []const u8, key: []const u8) ?[]const u8 {
        const items = self.sites.getPtr(site) orelse return null;
        return items.get(key);
    }

    /// Copies everything. Returns false if the site already keeps too much.
    pub fn set(self: *SessionStorage, allocator: Allocator, site: []const u8, key: []const u8, value: []const u8) Allocator.Error!bool {
        const items = self.sites.getPtr(site) orelse blk: {
            const own_site = try allocator.dupe(u8, site);
            errdefer allocator.free(own_site);
            try self.sites.put(allocator, own_site, .empty);
            break :blk self.sites.getPtr(site).?;
        };
        const old = items.get(key);
        const size = sizeOf(items) - (if (old) |text| key.len + text.len else 0);
        if (size + key.len + value.len > MAX_BYTES) return false;
        const own_value = try allocator.dupe(u8, value);
        errdefer allocator.free(own_value);
        if (items.getPtr(key)) |known| {
            allocator.free(known.*);
            known.* = own_value;
            return true;
        }
        const own_key = try allocator.dupe(u8, key);
        errdefer allocator.free(own_key);
        try items.put(allocator, own_key, own_value);
        return true;
    }

    pub fn remove(self: *SessionStorage, allocator: Allocator, site: []const u8, key: []const u8) void {
        const items = self.sites.getPtr(site) orelse return;
        const old = items.fetchOrderedRemove(key) orelse return;
        for ([_][]const u8{ old.key, old.value }) |text| allocator.free(text);
    }

    fn sizeOf(items: *const Items) usize {
        var sum: usize = 0;
        for (items.keys(), items.values()) |key, value| sum += key.len + value.len;
        return sum;
    }

    /// Writes one site for `saved_tabs`.
    pub fn writeSite(self: *const SessionStorage, enc: *wire.Encoder, site: []const u8) Allocator.Error!void {
        const items = self.sites.getPtr(site).?;
        try enc.writeStr(site);
        try enc.writeU32(@intCast(items.count()));
        for (items.keys(), items.values()) |key, value| {
            try enc.writeStr(key);
            try enc.writeStr(value);
        }
    }

    pub fn readSite(self: *SessionStorage, allocator: Allocator, dec: *wire.Decoder) wire.WireError!void {
        const site = try dec.readStrBorrowed();
        const count = try dec.readU32();
        try dec.checkListPrealloc(count, wire.MAX_LIST_ITEMS, 8);
        for (0..count) |_| {
            const key = try dec.readStrBorrowed();
            if (!try self.set(allocator, site, key, try dec.readStrBorrowed())) return error.LimitExceeded;
        }
    }
};

test "each site keeps its own things, and not too much" {
    const allocator = std.testing.allocator;
    var storage = SessionStorage{};
    defer storage.deinit(allocator);
    const app = "https://app.example";
    try std.testing.expect(try storage.set(allocator, app, "cart", "1"));
    try std.testing.expect(try storage.set(allocator, app, "cart", "2"));
    try std.testing.expect(try storage.set(allocator, "https://pay.example", "cart", "3"));
    try std.testing.expectEqualStrings("2", storage.get(app, "cart").?);
    try std.testing.expectEqualStrings("3", storage.get("https://pay.example", "cart").?);

    const much = try allocator.alloc(u8, SessionStorage.MAX_BYTES - "cart".len);
    defer allocator.free(much);
    @memset(much, 'a');
    // What takes the place of something else only counts once.
    try std.testing.expect(try storage.set(allocator, app, "cart", much));
    try std.testing.expect(!try storage.set(allocator, app, "b", ""));
    try std.testing.expect(!try storage.set(allocator, app, "cart2", ""));
    storage.remove(allocator, app, "cart");
    storage.remove(allocator, app, "cart");
    storage.remove(allocator, "https://bank.example", "cart");
    try std.testing.expectEqual(null, storage.get(app, "cart"));
    try std.testing.expect(try storage.set(allocator, app, "b", ""));
}

test "it survives running out of memory" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: Allocator) !void {
            var storage = SessionStorage{};
            defer storage.deinit(allocator);
            for ([_][]const u8{ "a", "b", "a" }) |key| _ = try storage.set(allocator, "https://app.example", key, "text");
        }
    }.run, .{});
}
