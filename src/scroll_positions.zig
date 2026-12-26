//! Where the scroll views of a page are when the user leaves it, so that they can go back there. The page can have been
//! built again in the meantime, with other node IDs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const wire = @import("wire.zig");
const Scroll = @import("geometry.zig").GeometrySnapshot.Scroll;
pub const Scrolls = std.AutoHashMapUnmanaged(types.NodeID, Scroll);
const MutableTree = @import("mock_host.zig").MutableTree;

/// How many scroll views the engine remembers for a page, and how many bytes the ways to them can take. Pages come from
/// strangers, and the history has many entries.
pub const MAX_SAVED_SCROLLS: usize = 100;
pub const MAX_SAVED_BYTES: usize = 64 * 1024;

/// The way to an element: down from the nearest one with an `id` that no other element has, or from the root.
pub const Path = struct {
    anchor: ?[]const u8 = null,
    steps: []const Step = &.{},

    /// `index` counts the siblings with the same name.
    const Step = struct { tag_name: []const u8, index: u32 };

    fn size(self: *const Path) usize {
        var sum = if (self.anchor) |id| id.len else 0;
        for (self.steps) |step| sum += step.tag_name.len + @sizeOf(Step);
        return sum;
    }

    fn clone(self: *const Path, allocator: Allocator) Allocator.Error!Path {
        const anchor = if (self.anchor) |id| try allocator.dupe(u8, id) else null;
        errdefer if (anchor) |id| allocator.free(id);
        const steps = try allocator.alloc(Step, self.steps.len);
        var built: usize = 0;
        errdefer {
            for (steps[0..built]) |step| allocator.free(step.tag_name);
            allocator.free(steps);
        }
        for (self.steps, steps) |step, *copy| {
            copy.* = .{ .tag_name = try allocator.dupe(u8, step.tag_name), .index = step.index };
            built += 1;
        }
        return .{ .anchor = anchor, .steps = steps };
    }

    fn deinit(self: *const Path, allocator: Allocator) void {
        if (self.anchor) |id| allocator.free(id);
        for (self.steps) |step| allocator.free(step.tag_name);
        allocator.free(self.steps);
    }

    fn write(self: *const Path, enc: *wire.Encoder) Allocator.Error!void {
        try enc.writeOptStr(self.anchor);
        try enc.writeU32(@intCast(self.steps.len));
        for (self.steps) |step| {
            try enc.writeStr(step.tag_name);
            try enc.writeU32(step.index);
        }
    }

    /// The caller owns the result.
    fn read(allocator: Allocator, dec: *wire.Decoder) wire.WireError!Path {
        const anchor = try dec.readOptStrOwned(allocator);
        errdefer if (anchor) |id| allocator.free(id);
        const count = try dec.readU32();
        try dec.checkListPrealloc(count, MAX_SAVED_BYTES, 8);
        const steps = try allocator.alloc(Step, count);
        var built: usize = 0;
        errdefer {
            for (steps[0..built]) |step| allocator.free(step.tag_name);
            allocator.free(steps);
        }
        for (steps) |*step| {
            step.tag_name = try dec.readStrOwned(allocator);
            built += 1;
            step.index = try dec.readU32();
        }
        return .{ .anchor = anchor, .steps = steps };
    }
};

pub const SavedScroll = struct {
    view: Path,
    x: f64,
    y: f64,
    /// The first row on the screen, if this is a list that is not at its start.
    row: ?Path = null,

    pub fn clone(self: *const SavedScroll, allocator: Allocator) Allocator.Error!SavedScroll {
        const view = try self.view.clone(allocator);
        errdefer view.deinit(allocator);
        return .{ .view = view, .x = self.x, .y = self.y, .row = if (self.row) |*row| try row.clone(allocator) else null };
    }

    pub fn deinit(self: *const SavedScroll, allocator: Allocator) void {
        self.view.deinit(allocator);
        if (self.row) |*row| row.deinit(allocator);
    }
};

pub fn cloneSaved(allocator: Allocator, saved: []const SavedScroll) Allocator.Error![]SavedScroll {
    var copy: std.ArrayList(SavedScroll) = .empty;
    errdefer {
        for (copy.items) |*item| item.deinit(allocator);
        copy.deinit(allocator);
    }
    try copy.ensureTotalCapacityPrecise(allocator, saved.len);
    for (saved) |*item| copy.appendAssumeCapacity(try item.clone(allocator));
    return copy.toOwnedSlice(allocator);
}

/// Writes them for `saved_tabs`.
pub fn writeSaved(enc: *wire.Encoder, saved: []const SavedScroll) Allocator.Error!void {
    try enc.writeU32(@intCast(saved.len));
    for (saved) |*item| {
        try item.view.write(enc);
        try enc.writeF64(item.x);
        try enc.writeF64(item.y);
        try enc.writeBool(item.row != null);
        if (item.row) |*row| try row.write(enc);
    }
}

/// The caller owns the result.
pub fn readSaved(allocator: Allocator, dec: *wire.Decoder) wire.WireError![]SavedScroll {
    const count = try dec.readU32();
    if (count > MAX_SAVED_SCROLLS) return error.LimitExceeded;
    var saved: std.ArrayList(SavedScroll) = .empty;
    errdefer {
        for (saved.items) |*item| item.deinit(allocator);
        saved.deinit(allocator);
    }
    for (0..count) |_| {
        const view = try Path.read(allocator, dec);
        var item = SavedScroll{ .view = view, .x = 0, .y = 0 };
        errdefer item.deinit(allocator);
        item.x, item.y = .{ try dec.readF64(), try dec.readF64() };
        for ([_]f64{ item.x, item.y }) |place| if (!std.math.isFinite(place) or place < 0) return error.LimitExceeded;
        if (try dec.readBool()) item.row = try Path.read(allocator, dec);
        try saved.append(allocator, item);
    }
    return saved.toOwnedSlice(allocator);
}

pub fn freeSaved(allocator: Allocator, saved: []SavedScroll) void {
    for (saved) |*item| item.deinit(allocator);
    allocator.free(saved);
}

/// A scroll view that is not where the user has left it yet.
const Pending = struct {
    saved: SavedScroll,
    view: ?types.NodeID = null,
    row: ?types.NodeID = null,
    /// How far the view could scroll when the client has last reported it. Null if it never has.
    end: ?Point = null,

    fn isComplete(self: *const Pending) bool {
        return self.view != null and (self.row != null or self.saved.row == null);
    }

    /// What brings the view there, or null while something is missing.
    fn command(self: *const Pending) ?types.RenderOp {
        if (!self.isComplete()) return null;
        if (self.row) |row| return .{ .scroll_into_view = .{ .node_id = row, .anchor = .top, .animated = false } };
        return .{ .scroll_to = .{ .node_id = self.view.?, .x = self.saved.x, .y = self.saved.y, .animated = false } };
    }
};

const Point = struct { x: f64, y: f64 };

/// The scroll views of the current page that still have to go back to where they were.
pub const Restoration = struct {
    /// In the order of the page
    pending: std.ArrayList(Pending) = .empty,
    /// The number of the last report of the client before this page was there. An older one says nothing, because the client
    /// may have built the views again since then.
    last_report: u64 = 0,

    pub fn init(allocator: Allocator, saved: []const SavedScroll) Allocator.Error!Restoration {
        var self = Restoration{};
        errdefer self.deinit(allocator);
        try self.pending.ensureTotalCapacityPrecise(allocator, saved.len);
        for (saved) |*item| self.pending.appendAssumeCapacity(.{ .saved = try item.clone(allocator) });
        return self;
    }

    pub fn deinit(self: *Restoration, allocator: Allocator) void {
        self.stop(allocator);
        self.pending.deinit(allocator);
        self.* = .{};
    }

    pub fn stop(self: *Restoration, allocator: Allocator) void {
        for (self.pending.items) |*item| item.saved.deinit(allocator);
        self.pending.clearRetainingCapacity();
    }

    /// The page has scrolled to this element, so the scroll views around it stay there.
    pub fn stopAround(self: *Restoration, allocator: Allocator, tree: *const MutableTree, node_id: types.NodeID) void {
        var i = self.pending.items.len;
        while (i > 0) {
            i -= 1;
            const item = &self.pending.items[i];
            if (!isInside(tree, node_id, item.view orelse continue)) continue;
            item.saved.deinit(allocator);
            _ = self.pending.orderedRemove(i);
        }
    }

    /// A script can have removed an element.
    fn forgetMissing(self: *Restoration, tree: *const MutableTree) void {
        for (self.pending.items) |*item| {
            if (item.view) |view| if (!tree.nodes.contains(view)) {
                item.view = null;
            };
            if (item.row) |row| if (!tree.nodes.contains(row)) {
                item.row = null;
            };
        }
    }

    /// Looks for the elements that are missing, and adds a command for each scroll view that can go back now but could not
    /// before.
    pub fn find(self: *Restoration, allocator: Allocator, tree: *const MutableTree, commands: *std.ArrayList(types.RenderOp)) Allocator.Error!void {
        self.forgetMissing(tree);
        const is_complete = for (self.pending.items) |*item| {
            if (!item.isComplete()) break false;
        } else true;
        if (is_complete) return;

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var index = try PageIndex.init(arena.allocator(), tree);
        try commands.ensureUnusedCapacity(allocator, self.pending.items.len);
        // From the inside to the outside, because `scroll_into_view` also moves the views around the row.
        var i = self.pending.items.len;
        while (i > 0) {
            i -= 1;
            const item = &self.pending.items[i];
            if (item.isComplete()) continue;
            if (item.view == null) item.view = try index.find(&item.saved.view);
            if (item.row == null) item.row = if (item.saved.row) |*row| try index.find(row) else null;
            const command = item.command() orelse continue;
            commands.appendAssumeCapacity(command);
            // The client carries it out after its next report.
            item.end = null;
        }
    }

    /// The commands for all scroll views that are not there yet. A full copy of the page needs them, too.
    pub fn repeat(self: *Restoration, allocator: Allocator, tree: *const MutableTree, commands: *std.ArrayList(types.RenderOp)) Allocator.Error!void {
        self.forgetMissing(tree);
        var i = self.pending.items.len;
        while (i > 0) {
            i -= 1;
            if (self.pending.items[i].command()) |command| try commands.append(allocator, command);
        }
    }

    /// Compares with what the client has reported. If the content of a view has got longer and it is still not there, it
    /// adds a command.
    pub fn check(
        self: *Restoration,
        allocator: Allocator,
        tree: *const MutableTree,
        scrolls: *const Scrolls,
        commands: *std.ArrayList(types.RenderOp),
    ) Allocator.Error!void {
        if (self.isStoppedByUser(tree, scrolls)) return self.stop(allocator);
        self.forgetMissing(tree);
        try commands.ensureUnusedCapacity(allocator, self.pending.items.len);
        var i = self.pending.items.len;
        while (i > 0) {
            i -= 1;
            const item = &self.pending.items[i];
            const scroll = scrolls.get(item.view orelse continue) orelse continue;
            if (scroll.last_report <= self.last_report) continue;
            const saved = Point{ .x = item.saved.x, .y = item.saved.y };
            const offset = Point{ .x = scroll.metrics.offset_x, .y = scroll.metrics.offset_y };
            if (isClose(offset, saved) or (item.row != null and scroll.first_row == item.row)) {
                item.saved.deinit(allocator);
                _ = self.pending.orderedRemove(i);
                continue;
            }
            const end = endOf(&scroll.metrics);
            const old = item.end orelse {
                // The client may not have carried out the first command yet.
                item.end = end;
                continue;
            };
            const is_longer = end.x >= old.x + 1 or end.y >= old.y + 1;
            if (is_longer or end.x < old.x or end.y < old.y) item.end = end;
            if (!is_longer) continue;
            // It can already be as near as possible.
            if (item.row == null and isClose(offset, .{ .x = @min(saved.x, end.x), .y = @min(saved.y, end.y) })) continue;
            if (item.command()) |command| commands.appendAssumeCapacity(command);
        }
    }

    pub fn isStoppedByUser(self: *const Restoration, tree: *const MutableTree, scrolls: *const Scrolls) bool {
        var all = scrolls.iterator();
        while (all.next()) |scroll| {
            if (scroll.value_ptr.last_user_report > self.last_report and tree.nodes.contains(scroll.key_ptr.*)) return true;
        }
        return false;
    }

    /// Writes down where the scroll views of the page are, in the order of the page. One that is not back at its place yet
    /// keeps it. The caller owns the result.
    pub fn save(
        self: *const Restoration,
        allocator: Allocator,
        tree: *const MutableTree,
        scrolls: *const Scrolls,
    ) Allocator.Error![]SavedScroll {
        const waiting: []const Pending = if (self.isStoppedByUser(tree, scrolls)) &.{} else self.pending.items;
        var ids = scrolls.keyIterator();
        const is_scrollable = while (ids.next()) |id| {
            if (tree.nodes.contains(id.*)) break true;
        } else false;
        if (!is_scrollable and waiting.len == 0) return &.{};

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var index = try PageIndex.init(arena.allocator(), tree);
        var result: std.ArrayList(SavedScroll) = .empty;
        errdefer {
            for (result.items) |*item| item.deinit(allocator);
            result.deinit(allocator);
        }
        var left: usize = MAX_SAVED_BYTES;

        var views: std.AutoHashMapUnmanaged(types.NodeID, *const SavedScroll) = .empty;
        for (waiting) |*item| {
            if (item.view) |view| {
                try views.put(arena.allocator(), view, &item.saved);
            } else {
                try append(allocator, &result, &left, item.saved);
            }
        }
        for (index.order.items) |id| {
            if (result.items.len == MAX_SAVED_SCROLLS) break;
            if (views.get(id)) |saved| {
                try append(allocator, &result, &left, saved.*);
                continue;
            }
            const scroll = scrolls.get(id) orelse continue;
            const end = endOf(&scroll.metrics);
            const x = std.math.clamp(scroll.metrics.offset_x, 0, end.x);
            const y = std.math.clamp(scroll.metrics.offset_y, 0, end.y);
            const view = try index.pathTo(id, left) orelse continue;
            // At its start, a list also shows what is above its first row.
            const row = if (x < 1 and y < 1) null else scroll.first_row;
            const is_row = row != null and isInside(tree, row.?, id);
            try append(allocator, &result, &left, .{
                .view = view,
                .x = x,
                .y = y,
                .row = if (is_row) try index.pathTo(row.?, left) else null,
            });
        }
        return result.toOwnedSlice(allocator);
    }

    fn append(allocator: Allocator, result: *std.ArrayList(SavedScroll), left: *usize, saved: SavedScroll) Allocator.Error!void {
        const size = saved.view.size() + if (saved.row) |*row| row.size() else 0;
        if (result.items.len == MAX_SAVED_SCROLLS or size > left.*) return;
        try result.ensureUnusedCapacity(allocator, 1);
        result.appendAssumeCapacity(try saved.clone(allocator));
        left.* -= size;
    }
};

fn endOf(metrics: *const types.ScrollMetrics) Point {
    return .{
        .x = @max(metrics.content_width - metrics.viewport_width, 0),
        .y = @max(metrics.content_height - metrics.viewport_height, 0),
    };
}

fn isClose(a: Point, b: Point) bool {
    return @abs(a.x - b.x) < 1 and @abs(a.y - b.y) < 1;
}

/// Finds the way to an element, and an element by its way. It looks at each child of an element only once, however many ways
/// lead through it.
const PageIndex = struct {
    arena: Allocator,
    tree: *const MutableTree,
    /// All elements in the order of the page
    order: std.ArrayList(types.NodeID) = .empty,
    /// The element with each `id`, or null if several have it.
    ids: std.StringHashMapUnmanaged(?types.NodeID) = .empty,
    /// The elements in a parent by their names, for each parent that was needed so far.
    children: std.AutoHashMapUnmanaged(types.NodeID, std.StringHashMapUnmanaged(std.ArrayList(types.NodeID))) = .empty,
    /// The place of each child of these parents among its siblings with the same name.
    positions: std.AutoHashMapUnmanaged(types.NodeID, u32) = .empty,

    fn init(arena: Allocator, tree: *const MutableTree) Allocator.Error!PageIndex {
        var self = PageIndex{ .arena = arena, .tree = tree };
        var stack: std.ArrayList(types.NodeID) = .empty;
        if (tree.root_id) |root_id| try stack.append(arena, root_id);
        while (stack.pop()) |id| {
            const node = tree.nodes.getPtr(id) orelse continue;
            if (node.kind != .element and node.parent_id != null) continue;
            try self.order.append(arena, id);
            if (node.attributes.get("id")) |explicit_id| if (explicit_id.len > 0) {
                const known = try self.ids.getOrPut(arena, explicit_id);
                known.value_ptr.* = if (known.found_existing) null else id;
            };
            var i = node.child_ids.items.len;
            while (i > 0) {
                i -= 1;
                try stack.append(arena, node.child_ids.items[i]);
            }
        }
        return self;
    }

    fn childrenOf(self: *PageIndex, parent: types.NodeID) Allocator.Error!*std.StringHashMapUnmanaged(std.ArrayList(types.NodeID)) {
        const known = try self.children.getOrPut(self.arena, parent);
        if (known.found_existing) return known.value_ptr;
        known.value_ptr.* = .empty;
        const node = self.tree.nodes.getPtr(parent) orelse return known.value_ptr;
        for (node.child_ids.items) |id| {
            const child = self.tree.nodes.getPtr(id) orelse continue;
            if (child.kind != .element) continue;
            const same_name = try known.value_ptr.getOrPutValue(self.arena, child.tag_name, .empty);
            try self.positions.put(self.arena, id, @intCast(same_name.value_ptr.items.len));
            try same_name.value_ptr.append(self.arena, id);
        }
        return known.value_ptr;
    }

    /// Returns null if the way takes more than `limit` bytes. Its names belong to the page.
    fn pathTo(self: *PageIndex, target: types.NodeID, limit: usize) Allocator.Error!?Path {
        var steps: std.ArrayList(Path.Step) = .empty;
        var path = Path{};
        var size: usize = 0;
        var id = target;
        while (true) {
            const node = self.tree.nodes.getPtr(id) orelse return null;
            if (node.attributes.get("id")) |explicit_id| if (self.ids.get(explicit_id)) |owner| if (owner == id) {
                path.anchor = explicit_id;
                break;
            };
            const parent = node.parent_id orelse break;
            _ = try self.childrenOf(parent);
            const index = self.positions.get(id) orelse return null;
            size += node.tag_name.len + @sizeOf(Path.Step);
            if (size > limit) return null;
            try steps.append(self.arena, .{ .tag_name = node.tag_name, .index = index });
            id = parent;
        }
        std.mem.reverse(Path.Step, steps.items);
        path.steps = steps.items;
        return path;
    }

    fn find(self: *PageIndex, path: *const Path) Allocator.Error!?types.NodeID {
        var id = if (path.anchor) |explicit_id|
            (self.ids.get(explicit_id) orelse return null) orelse return null
        else
            self.tree.root_id orelse return null;
        for (path.steps) |step| {
            const same_name = (try self.childrenOf(id)).get(step.tag_name) orelse return null;
            if (step.index >= same_name.items.len) return null;
            id = same_name.items[step.index];
        }
        return id;
    }
};

fn isInside(tree: *const MutableTree, inner: types.NodeID, outer: types.NodeID) bool {
    var id = inner;
    while (tree.nodes.getPtr(id)) |node| {
        id = node.parent_id orelse return false;
        if (id == outer) return true;
    }
    return false;
}

// ============================================================================
// Unit Tests
// ============================================================================

const vml_parser = @import("vml_parser.zig");

fn testTree(allocator: Allocator, page: []const u8) !MutableTree {
    var next_id: types.NodeID = 1;
    var root = try vml_parser.parseRaw(allocator, page, null, &next_id);
    defer root.deinit(allocator);
    var tree = MutableTree{};
    errdefer tree.deinit(allocator);
    try std.testing.expect(try tree.reset(allocator, &root.children[0]));
    return tree;
}

/// The element with this name in its attribute `n`
fn named(tree: *const MutableTree, name: []const u8) ?types.NodeID {
    var nodes = tree.nodes.valueIterator();
    while (nodes.next()) |node| {
        if (node.attributes.get("n")) |n| if (std.mem.eql(u8, n, name)) return node.id;
    }
    return null;
}

test "an element is found again by its id or by its way" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { before: []const u8, after: []const u8, is_found: bool = true }{
        // An `id` counts wherever the element is.
        .{ .before = "<A><B/><List id=\"l\" n=\"x\"/></A>", .after = "<A><C><List/><List id=\"l\" n=\"x\"/></C></A>" },
        // Two elements with the same `id`
        .{ .before = "<A><B id=\"l\"/><List id=\"l\" n=\"x\"/></A>", .after = "<A><B/><List n=\"x\"/></A>" },
        .{ .before = "<A><List id=\"l\" n=\"x\"/></A>", .after = "<A><List id=\"l\"/><List id=\"l\" n=\"x\"/></A>", .is_found = false },
        .{ .before = "<A><List id=\"\" n=\"x\"/></A>", .after = "<A><List n=\"x\"/></A>" },
        // Only siblings with the same name count, and no text.
        .{ .before = "<A>text<List/><B/><List n=\"x\"/></A>", .after = "<A><List/><List n=\"x\"/><B/></A>" },
        .{ .before = "<A><List/><List n=\"x\"/></A>", .after = "<A><List n=\"x\"/></A>", .is_found = false },
        .{ .before = "<A><B><List n=\"x\"/></B></A>", .after = "<A><C><List n=\"x\"/></C></A>", .is_found = false },
        // From the nearest `id` on
        .{ .before = "<A id=\"a\"><B id=\"b\"><C/><C><List n=\"x\"/></C></B></A>", .after = "<A><A><B id=\"b\"><C/><C><List n=\"x\"/></C></B></A></A>" },
        .{ .before = "<A n=\"x\"/>", .after = "<B n=\"x\"/>" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case.before, case.after });
        var before = try testTree(allocator, case.before);
        defer before.deinit(allocator);
        var after = try testTree(allocator, case.after);
        defer after.deinit(allocator);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var old = try PageIndex.init(arena.allocator(), &before);
        var new = try PageIndex.init(arena.allocator(), &after);
        const path = (try old.pathTo(named(&before, "x").?, MAX_SAVED_BYTES)).?;
        const found = try new.find(&path);
        try std.testing.expectEqual(if (case.is_found) named(&after, "x") else null, found);
    }
}

test "a page cannot fill the history with positions" {
    const allocator = std.testing.allocator;
    var page: std.ArrayList(u8) = .empty;
    defer page.deinit(allocator);
    // 150 scroll views next to each other. Then they are 200 levels deep, below names of 100 bytes.
    for ([_]usize{ 0, 200 }, [_]usize{ MAX_SAVED_SCROLLS, 2 }) |depth, expected| {
        page.clearRetainingCapacity();
        const name = "A" ** 100;
        for (0..depth) |_| try page.appendSlice(allocator, "<" ++ name ++ ">");
        try page.appendSlice(allocator, "<Group>");
        for (0..150) |_| try page.appendSlice(allocator, "<List/>");
        try page.appendSlice(allocator, "</Group>");
        for (0..depth) |_| try page.appendSlice(allocator, "</" ++ name ++ ">");
        var tree = try testTree(allocator, page.items);
        defer tree.deinit(allocator);

        var scrolls: Scrolls = .empty;
        defer scrolls.deinit(allocator);
        var nodes = tree.nodes.valueIterator();
        while (nodes.next()) |node| if (std.mem.eql(u8, node.tag_name, "List")) {
            try scrolls.put(allocator, node.id, .{ .metrics = .{ .offset_y = 5, .content_height = 100 } });
        };
        // An element of another page
        try scrolls.put(allocator, 9_999_999, .{ .metrics = .{} });

        const saved = try (Restoration{}).save(allocator, &tree, &scrolls);
        defer freeSaved(allocator, saved);
        try std.testing.expectEqual(expected, saved.len);
        try std.testing.expectEqual(@as(u32, 0), saved[0].view.steps[depth].index);
        try std.testing.expectEqual(@as(u32, 1), saved[1].view.steps[depth].index);
    }
}

const TestApp = @import("test_app.zig").TestApp;

/// A script has made a second entry for the page, and the user has scrolled at both of them.
fn openTwoEntries() !*TestApp {
    const app = try TestApp.open("<VStack><ScrollView id=\"main\"><Text/></ScrollView><List id=\"list\"><HStack id=\"row 1\"/><HStack id=\"row 2\"/></List></VStack>");
    errdefer app.close();
    app.shows_history = true;
    app.is_page_listening = true;
    try app.scroll("main", 300, null);
    try app.scroll("list", 900, "row 2");
    app.runOnWindow(.@"history.pushState", &.{"/send"});
    try app.scroll("main", 800, null);
    try app.scroll("list", 0, "row 1");
    app.log.clearRetainingCapacity();
    return app;
}

const at_first = "> still the page https://app.example/ at 0 \npopstate window\n";
const at_second = "> still the page https://app.example/send at 1 \npopstate window\n";

test "after a step within a page, its scroll views go back to where they were at that entry" {
    const app = try openTwoEntries();
    defer app.close();
    // As in a browser, the scripts of the page hear of the step first.
    app.host.goHistory(app.tab_id, -1);
    try app.expectLog(at_first ++ "> scroll to row 2\n> scroll main to 300\n");
    app.host.goHistory(app.tab_id, 1);
    try app.expectLog(at_second ++ "> scroll list to 0\n> scroll main to 800\n");

    // If a script brings a row back later, the list waits for it.
    var attributes = [_]types.KeyValue{.{ .key = "id", .value = "row 2" }};
    const row = types.RenderOp{ .insert_subtree = .{
        .parent_id = app.find("list").id,
        .previous_sibling_id = app.find("row 1").id,
        .node = .{ .id = try app.host.allocateNodeIDs(app.tab_id, 1), .kind = .element, .tag_name = "HStack", .attributes = &attributes },
    } };
    try app.change(&.{.{ .remove_node = app.find("row 2").id }});
    app.host.goHistory(app.tab_id, -1);
    try app.expectLog(at_first ++ "> scroll main to 300\n");
    try app.change(&.{row});
    try app.expectLog("> scroll to row 2\n");

    // The script can also go on when it hears `popstate`. Then only the last step counts.
    app.on = "popstate";
    app.then = struct {
        fn run(self: *TestApp) void {
            self.runOnWindow(.@"history.back", &.{});
        }
    }.run;
    app.host.goHistory(app.tab_id, 1);
    try app.expectLog(at_second ++ at_first ++ "> scroll to row 2\n> scroll main to 300\n");
}

test "a page that comes back for another entry than the one it was at hears that, and goes back to where it was there" {
    const Case = struct { by: i64, expected: []const u8 };
    const other_page = "beforeunload window\n";
    const first = "> page again https://app.example/ at 0 \n";
    const second = "> page again https://app.example/send at 1 \n";
    const at_300 = "> scroll to row 2\n> scroll main to 300\n";
    const at_800 = "> scroll list to 0\n> scroll main to 800\n";
    for ([_]Case{
        // Here, the positions come together with the page, and a client that still has the views leaves them out.
        .{ .by = -1, .expected = other_page ++ at_800 ++ second },
        .{ .by = -2, .expected = other_page ++ first ++ "popstate window\n" ++ at_300 },
    }) |case| {
        const app = try openTwoEntries();
        defer app.close();
        app.go("/next");
        app.log.clearRetainingCapacity();
        app.host.goHistory(app.tab_id, case.by);
        try app.expectLog(case.expected);
    }

    // Another page takes the place of the entry at which the page was, and it only has the first one left.
    const app = try openTwoEntries();
    defer app.close();
    app.runOnWindow(.@"location.replace", &.{"/next"});
    app.log.clearRetainingCapacity();
    app.host.goHistory(app.tab_id, -1);
    try app.expectLog(other_page ++ first ++ "popstate window\n" ++ at_300);
}

test "a step to an entry with another fragment is heard twice" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.is_page_listening = true;
    for ([_][]const u8{ "/#a", "/#b" }) |url| app.runOnWindow(.@"history.pushState", &.{url});
    app.runOnWindow(.@"history.pushState", &.{"/?page=2#b"});
    app.log.clearRetainingCapacity();
    const both = "popstate window\nhashchange window\n";
    app.host.goHistory(app.tab_id, -1);
    try app.expectLog("> still the page https://app.example/#b\npopstate window\n");
    app.host.goHistory(app.tab_id, -1);
    try app.expectLog("> still the page https://app.example/#a\n" ++ both);
    app.go("/next");
    app.log.clearRetainingCapacity();
    app.host.goHistory(app.tab_id, -2);
    try app.expectLog("beforeunload window\n> page https://app.example/\n" ++ both);

    // A script that hears of the step can go on to another page. That one hears nothing of it.
    app.on = "popstate";
    app.then = struct {
        fn run(self: *TestApp) void {
            self.runOnWindow(.@"location.assign", &.{"/done"});
        }
    }.run;
    app.host.goHistory(app.tab_id, 1);
    try app.expectLog("> still the page https://app.example/#a\npopstate window\nbeforeunload window\nGET https://app.example/done \n> page https://app.example/done\n");
}

test "with history.scrollRestoration = \"manual\", a script scrolls the page by itself" {
    const app = try openTwoEntries();
    defer app.close();
    const Script = struct {
        fn expectMode(self: *TestApp, expected: []const u8) !void {
            var answer = try @import("page_scripts.zig").run(self.host, self.tab_id, 0, .@"history.scrollRestoration", &.{});
            defer answer.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings(expected, answer.value);
        }
    };
    try Script.expectMode(app, "\"auto\"");
    // That goes for the entry in front, and for those that a script makes from there.
    for ([_][]const u8{ "manual", "wrong" }) |mode| app.runOnWindow(.@"history.scrollRestoration", &.{mode});
    app.runOnWindow(.@"history.pushState", &.{"/help"});
    try Script.expectMode(app, "\"manual\"");
    try app.scroll("main", 50, null);
    app.log.clearRetainingCapacity();
    app.host.goHistory(app.tab_id, -1);
    app.host.goHistory(app.tab_id, -1);
    try app.expectLog(at_second ++ at_first ++ "> scroll to row 2\n> scroll main to 300\n");
    app.host.goHistory(app.tab_id, 1);
    try app.expectLog(at_second);

    // A page that waits comes back as it was, but not one that is built again.
    app.page = "<ScrollView id=\"main\"/>";
    try app.scroll("main", 700, null);
    for ([_]bool{ true, false }) |is_kept| {
        app.go("/next");
        if (!is_kept) app.host.notifyMemoryPressure(1);
        app.log.clearRetainingCapacity();
        app.host.goHistory(app.tab_id, -1);
        const start = if (is_kept) "beforeunload window\n" else "beforeunload window\nGET https://app.example/send \n";
        try std.testing.expect(std.mem.startsWith(u8, app.log.items, start));
        try std.testing.expectEqual(is_kept, std.mem.indexOf(u8, app.log.items, "> scroll main to 700\n") != null);
    }
    try app.scroll("main", 700, null);
    app.log.clearRetainingCapacity();
    app.host.reload(app.tab_id);
    try app.expectLog("beforeunload window\nGET https://app.example/send \n> page https://app.example/send at 1 \n");
}
