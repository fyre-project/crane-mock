const std = @import("std");
const Allocator = std.mem.Allocator;
const lock = @import("lock.zig");
const types = @import("types.zig");

/// Batch update payload for `GeometrySnapshot.updateNodes`.
pub const NodeUpdate = struct {
    node_id: types.NodeID,
    frame: types.Rect,
    is_rendered: bool,
    z_order: i64 = 0,
    scroll: ?types.ScrollMetrics = null,
    rendered_text: ?[]const u8 = null,
};

/// Thread-safe, lock-protected snapshot of rendered node geometry, scroll metrics,
/// rendered text, and viewport metrics with 100% behavioral parity with Swift `GeometrySnapshot`.
pub const GeometrySnapshot = struct {
    /// 128-bit monotonic update order `(epoch, sequence)` providing a total strict weak
    /// ordering for hit-test tie-breaking without inverting on `u64.max` wraparound.
    const UpdateOrder = struct {
        epoch: u64 = 0,
        sequence: u64 = 1,

        const initial: UpdateOrder = .{ .epoch = 0, .sequence = 1 };

        fn lessThan(lhs: UpdateOrder, rhs: UpdateOrder) bool {
            return lhs.epoch < rhs.epoch or (lhs.epoch == rhs.epoch and lhs.sequence < rhs.sequence);
        }

        fn greaterThan(lhs: UpdateOrder, rhs: UpdateOrder) bool {
            return rhs.lessThan(lhs);
        }

        fn allocateNext(self: *UpdateOrder) UpdateOrder {
            const current = self.*;
            if (self.sequence == std.math.maxInt(u64)) {
                self.sequence = 1;
                self.epoch +%= 1;
            } else {
                self.sequence +%= 1;
            }
            return current;
        }
    };

    const NodeEntry = struct {
        frame: types.Rect,
        is_rendered: bool,
        z_order: i64,
        update_order: UpdateOrder,
    };

    const HitTarget = struct {
        id: types.NodeID,
        frame: types.Rect,
        z_order: i64,
        update_order: UpdateOrder,

        fn sortDesc(_: void, lhs: HitTarget, rhs: HitTarget) bool {
            if (lhs.z_order != rhs.z_order) {
                return lhs.z_order > rhs.z_order;
            }
            return lhs.update_order.greaterThan(rhs.update_order);
        }
    };

    /// What the client has said about a scroll view.
    pub const Scroll = struct {
        metrics: types.ScrollMetrics,
        /// The first row of a list on the screen, or null if nobody has said it since the last step.
        first_row: ?types.NodeID = null,
        /// The number of the last report about this view, and of the last one that came from the user.
        last_report: u64 = 0,
        last_user_report: u64 = 0,
    };

    allocator: Allocator,
    /// The client is one owner, and each tab that has these positions is another one.
    refcount: std.atomic.Value(usize) = .init(1),
    mutex: lock.Mutex = .{},
    nodes: std.AutoHashMapUnmanaged(types.NodeID, NodeEntry) = .empty,
    rendered_texts: std.AutoHashMapUnmanaged(types.NodeID, []u8) = .empty,
    scrolls: std.AutoHashMapUnmanaged(types.NodeID, Scroll) = .empty,
    /// Counts everything that the client says about scroll views.
    scroll_reports: u64 = 0,
    viewport_metrics: types.ViewportMetrics = .{},
    next_update_order: UpdateOrder = UpdateOrder.initial,
    hit_targets: std.ArrayList(HitTarget) = .empty,
    hit_targets_dirty: bool = false,

    pub fn init(allocator: Allocator) GeometrySnapshot {
        return .{ .allocator = allocator };
    }

    /// One that several owners share. The last `release` frees it.
    pub fn create(allocator: Allocator) Allocator.Error!*GeometrySnapshot {
        const self = try allocator.create(GeometrySnapshot);
        self.* = init(allocator);
        return self;
    }

    pub fn retain(self: *GeometrySnapshot) void {
        _ = self.refcount.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *GeometrySnapshot) void {
        if (self.refcount.fetchSub(1, .acq_rel) != 1) return;
        self.deinit();
        self.allocator.destroy(self);
    }

    pub fn deinit(self: *GeometrySnapshot) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var text_it = self.rendered_texts.valueIterator();
        while (text_it.next()) |val_ptr| {
            self.allocator.free(val_ptr.*);
        }
        self.rendered_texts.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.scrolls.deinit(self.allocator);
        self.hit_targets.deinit(self.allocator);
    }

    /// Clears all tracked node geometries, rendered texts, and scroll metrics while preserving
    /// the current viewport metrics.
    pub fn reset(self: *GeometrySnapshot) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var text_it = self.rendered_texts.valueIterator();
        while (text_it.next()) |val_ptr| {
            self.allocator.free(val_ptr.*);
        }
        self.rendered_texts.clearAndFree(self.allocator);
        self.nodes.clearAndFree(self.allocator);
        self.scrolls.clearAndFree(self.allocator);
        self.hit_targets.clearAndFree(self.allocator);
        self.hit_targets_dirty = false;
        self.next_update_order = UpdateOrder.initial;
    }

    /// Updates or inserts layout geometry for `node_id`.
    ///
    /// - Frames with non-finite coordinates or extents (`NaN`, `±Infinity`) are rejected without
    ///   modifying any existing entry.
    /// - Negative `width` or `height` values are clamped to `0`.
    /// - When `scroll` is `null`, any existing scroll metrics for `node_id` are preserved;
    ///   when non-null and finite, negative extents are clamped to `0` while negative bounce
    ///   offsets are preserved.
    /// - When `rendered_text` is `null`, any previously stored rendered text for `node_id` is removed.
    pub fn updateNode(
        self: *GeometrySnapshot,
        node_id: types.NodeID,
        frame: types.Rect,
        is_rendered: bool,
        z_order: i64,
        scroll: ?types.ScrollMetrics,
        rendered_text: ?[]const u8,
    ) Allocator.Error!void {
        const sanitized_frame = sanitizeFrame(frame) orelse return;
        const sanitized_scroll: ?types.ScrollMetrics = if (scroll) |s| sanitizeScroll(s) else null;

        self.mutex.lock();
        defer self.mutex.unlock();

        try self.applySingleNodeUpdateLocked(
            node_id,
            sanitized_frame,
            is_rendered,
            z_order,
            sanitized_scroll,
            rendered_text,
            true,
        );
    }

    /// Batch-updates layout geometry for multiple nodes in a single lock acquisition.
    /// Entries with non-finite frames are skipped; negative `width` or `height` values are clamped to `0`.
    pub fn updateNodes(self: *GeometrySnapshot, updates: []const NodeUpdate) Allocator.Error!void {
        if (updates.len == 0) return;

        self.mutex.lock();
        defer self.mutex.unlock();

        var removed_any_text = false;
        for (updates) |upd| {
            const sanitized_frame = sanitizeFrame(upd.frame) orelse continue;
            const sanitized_scroll: ?types.ScrollMetrics = if (upd.scroll) |s| sanitizeScroll(s) else null;
            const had_text = self.rendered_texts.contains(upd.node_id);
            try self.applySingleNodeUpdateLocked(
                upd.node_id,
                sanitized_frame,
                upd.is_rendered,
                upd.z_order,
                sanitized_scroll,
                upd.rendered_text,
                false,
            );
            if (upd.rendered_text == null and had_text) {
                removed_any_text = true;
            }
        }
        if (removed_any_text) {
            self.compactStorageIfNeededLocked();
        }
    }

    /// Updates scroll metrics for `node_id`, ignoring payloads containing non-finite values.
    /// Negative `content_width`, `content_height`, `viewport_width`, and `viewport_height`
    /// extents are clamped to `0`, while negative `offset_x`/`offset_y` values are preserved
    /// for overscroll bounce. `is_from_user` says that the user scrolls right now.
    pub fn updateScroll(
        self: *GeometrySnapshot,
        node_id: types.NodeID,
        metrics: types.ScrollMetrics,
        is_from_user: bool,
    ) Allocator.Error!void {
        const sanitized = sanitizeScroll(metrics) orelse return;
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.scrolls.ensureUnusedCapacity(self.allocator, 1);
        self.putScrollAssumeCapacityLocked(node_id, sanitized);
        if (is_from_user) self.scrolls.getPtr(node_id).?.last_user_report = self.scroll_reports;
    }

    /// Says which row of a list is the first one on the screen, or null if there is none. A list that has not reported
    /// its position has no first row.
    pub fn updateFirstRow(self: *GeometrySnapshot, node_id: types.NodeID, row: ?types.NodeID) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const scroll = self.scrolls.getPtr(node_id) orelse return;
        self.scroll_reports += 1;
        scroll.last_report = self.scroll_reports;
        scroll.first_row = row;
    }

    /// Removes geometry, rendered text, and scroll metrics for a single node and compacts
    /// backing storage when over-provisioned.
    pub fn removeNode(self: *GeometrySnapshot, node_id: types.NodeID) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.removeSingleNodeLocked(node_id);
        self.compactStorageIfNeededLocked();
    }

    /// Batch-removes geometry, rendered text, and scroll metrics for `ids` in a single lock acquisition.
    pub fn removeNodes(self: *GeometrySnapshot, ids: []const types.NodeID) void {
        if (ids.len == 0) return;

        self.mutex.lock();
        defer self.mutex.unlock();

        for (ids) |id| {
            self.removeSingleNodeLocked(id);
        }
        self.compactStorageIfNeededLocked();
    }

    /// Updates the current viewport dimensions and display metrics.
    /// Rejects non-finite metrics as well as `scale_factor <= 0` or `refresh_rate_hz <= 0`.
    /// Negative `width` or `height` values are clamped to `0`.
    pub fn updateViewport(self: *GeometrySnapshot, vp: types.ViewportMetrics) void {
        if (!std.math.isFinite(vp.width) or
            !std.math.isFinite(vp.height) or
            !std.math.isFinite(vp.scale_factor) or
            !std.math.isFinite(vp.refresh_rate_hz) or
            vp.scale_factor <= 0 or
            vp.refresh_rate_hz <= 0)
        {
            return;
        }
        const sanitized = types.ViewportMetrics{
            .width = if (vp.width <= 0) 0 else vp.width,
            .height = if (vp.height <= 0) 0 else vp.height,
            .scale_factor = vp.scale_factor,
            .refresh_rate_hz = vp.refresh_rate_hz,
        };

        self.mutex.lock();
        defer self.mutex.unlock();
        self.viewport_metrics = sanitized;
    }

    /// Returns the current viewport metrics.
    pub fn viewport(self: *GeometrySnapshot) types.ViewportMetrics {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.viewport_metrics;
    }

    /// Performs synchronous point hit-testing across all rendered nodes.
    /// Returns the node with the highest `z_order` whose frame contains `(x, y)`, breaking ties
    /// in favor of the most recently updated node. Skips unrendered and zero-area/non-finite rects.
    pub fn hitTest(self: *GeometrySnapshot, x: f64, y: f64) ?types.NodeID {
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) return null;

        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.rebuildHitTargetsIfNeededLocked()) {
            for (self.hit_targets.items) |target| {
                if (target.frame.contains(x, y)) {
                    return target.id;
                }
            }
            return null;
        }

        // OOM fallback: zero-allocation linear scan maintaining exact zOrder / updateOrder semantics.
        var best_id: ?types.NodeID = null;
        var best_z: i64 = std.math.minInt(i64);
        var best_order: UpdateOrder = .{ .epoch = 0, .sequence = 0 };

        var it = self.nodes.iterator();
        while (it.next()) |entry| {
            const node = entry.value_ptr.*;
            if (!node.is_rendered or node.frame.width <= 0 or node.frame.height <= 0) continue;
            if (!node.frame.contains(x, y)) continue;
            const better = if (best_id == null)
                true
            else if (node.z_order != best_z)
                node.z_order > best_z
            else
                node.update_order.greaterThan(best_order);

            if (better) {
                best_id = entry.key_ptr.*;
                best_z = node.z_order;
                best_order = node.update_order;
            }
        }
        return best_id;
    }

    /// Returns the stored layout rectangle for `node_id`, or `null` if not tracked.
    pub fn layoutBox(self: *GeometrySnapshot, node_id: types.NodeID) ?types.Rect {
        self.mutex.lock();
        defer self.mutex.unlock();
        const entry = self.nodes.get(node_id) orelse return null;
        return entry.frame;
    }

    /// Returns client rectangles for `node_id`, or an empty slice when unknown or not rendered.
    pub fn clientRects(self: *GeometrySnapshot, allocator: Allocator, node_id: types.NodeID) Allocator.Error![]types.Rect {
        self.mutex.lock();
        defer self.mutex.unlock();
        const entry = self.nodes.get(node_id) orelse return &.{};
        if (!entry.is_rendered) return &.{};
        const out = try allocator.alloc(types.Rect, 1);
        out[0] = entry.frame;
        return out;
    }

    /// Returns whether `node_id` is currently marked as rendered.
    pub fn isRendered(self: *GeometrySnapshot, node_id: types.NodeID) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const entry = self.nodes.get(node_id) orelse return false;
        return entry.is_rendered;
    }

    /// Returns the most recently reported scroll metrics for `node_id`, if any.
    pub fn scrollPosition(self: *GeometrySnapshot, node_id: types.NodeID) ?types.ScrollMetrics {
        return (self.scrollOf(node_id) orelse return null).metrics;
    }

    pub fn scrollOf(self: *GeometrySnapshot, node_id: types.NodeID) ?Scroll {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.scrolls.get(node_id);
    }

    /// A copy of everything that is known about scroll views. The caller owns it.
    pub fn allScrolls(self: *GeometrySnapshot, allocator: Allocator) Allocator.Error!std.AutoHashMapUnmanaged(types.NodeID, Scroll) {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.scrolls.clone(allocator);
    }

    pub fn scrollReports(self: *GeometrySnapshot) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.scroll_reports;
    }

    /// Returns a freshly allocated copy of the most recently reported rendered text for `node_id`,
    /// or `null` if none is stored. Caller owns the returned slice and must free it with `allocator`.
    pub fn renderedText(
        self: *GeometrySnapshot,
        allocator: Allocator,
        node_id: types.NodeID,
    ) Allocator.Error!?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const stored = self.rendered_texts.get(node_id) orelse return null;
        return try allocator.dupe(u8, stored);
    }

    /// Number of nodes currently tracked with layout geometry.
    pub fn trackedNodeCount(self: *GeometrySnapshot) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return @as(usize, self.nodes.count());
    }

    // =========================================================================
    // Internal Locked Helpers
    // =========================================================================

    fn applySingleNodeUpdateLocked(
        self: *GeometrySnapshot,
        node_id: types.NodeID,
        sanitized_frame: types.Rect,
        is_rendered: bool,
        z_order: i64,
        sanitized_scroll: ?types.ScrollMetrics,
        rendered_text: ?[]const u8,
        compact_on_text_removal: bool,
    ) Allocator.Error!void {
        // Prepare all fallible allocations before mutating maps so OOM leaves existing state intact.
        const owned_text: ?[]u8 = if (rendered_text) |txt| try self.allocator.dupe(u8, txt) else null;
        errdefer if (owned_text) |t| self.allocator.free(t);

        try self.nodes.ensureUnusedCapacity(self.allocator, 1);
        if (owned_text != null) {
            try self.rendered_texts.ensureUnusedCapacity(self.allocator, 1);
        }
        if (sanitized_scroll != null) {
            try self.scrolls.ensureUnusedCapacity(self.allocator, 1);
        }

        const was_rendered = if (self.nodes.get(node_id)) |existing| existing.is_rendered else false;
        const order = self.next_update_order.allocateNext();
        self.nodes.putAssumeCapacity(node_id, .{
            .frame = sanitized_frame,
            .is_rendered = is_rendered,
            .z_order = z_order,
            .update_order = order,
        });

        if (is_rendered or was_rendered) {
            self.hit_targets_dirty = true;
        }

        if (sanitized_scroll) |s| {
            self.putScrollAssumeCapacityLocked(node_id, s);
        }

        if (owned_text) |new_text| {
            const gop = self.rendered_texts.getOrPutAssumeCapacity(node_id);
            if (gop.found_existing) {
                self.allocator.free(gop.value_ptr.*);
            }
            gop.value_ptr.* = new_text;
        } else if (self.rendered_texts.fetchRemove(node_id)) |kv| {
            self.allocator.free(kv.value);
            if (compact_on_text_removal) {
                self.compactStorageIfNeededLocked();
            }
        }
    }

    fn putScrollAssumeCapacityLocked(self: *GeometrySnapshot, node_id: types.NodeID, metrics: types.ScrollMetrics) void {
        const known = self.scrolls.getOrPutAssumeCapacity(node_id);
        const scroll = known.value_ptr;
        if (!known.found_existing) scroll.* = .{ .metrics = metrics };
        // Another row is the first one now.
        if (scroll.metrics.offset_x != metrics.offset_x or scroll.metrics.offset_y != metrics.offset_y) scroll.first_row = null;
        scroll.metrics = metrics;
        self.scroll_reports += 1;
        scroll.last_report = self.scroll_reports;
    }

    fn removeSingleNodeLocked(self: *GeometrySnapshot, node_id: types.NodeID) void {
        if (self.nodes.fetchRemove(node_id)) |removed| {
            if (removed.value.is_rendered) {
                self.hit_targets_dirty = true;
            }
        }
        if (self.rendered_texts.fetchRemove(node_id)) |removed_text| {
            self.allocator.free(removed_text.value);
        }
        _ = self.scrolls.remove(node_id);
    }

    fn compactStorageIfNeededLocked(self: *GeometrySnapshot) void {
        compactMapIfNeeded(self.allocator, &self.nodes);
        compactMapIfNeeded(self.allocator, &self.rendered_texts);
        compactMapIfNeeded(self.allocator, &self.scrolls);

        const node_count = @as(usize, self.nodes.count());
        if (node_count == 0) {
            self.hit_targets.clearAndFree(self.allocator);
            self.hit_targets_dirty = false;
        } else if (self.hit_targets.capacity > @max(@as(usize, 64), node_count * 4)) {
            self.hit_targets.clearAndFree(self.allocator);
            self.hit_targets_dirty = true;
        }
    }

    fn compactMapIfNeeded(allocator: Allocator, map: anytype) void {
        const count = @as(usize, map.count());
        const cap = @as(usize, map.capacity());
        if (count == 0) {
            if (cap > 0) {
                map.clearAndFree(allocator);
            }
            return;
        }
        if (cap <= @max(@as(usize, 64), count * 4)) {
            return;
        }
        var compacted: @TypeOf(map.*) = .empty;
        compacted.ensureTotalCapacity(allocator, @intCast(count)) catch return;
        var it = map.iterator();
        while (it.next()) |entry| {
            compacted.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
        }
        map.deinit(allocator);
        map.* = compacted;
    }

    fn rebuildHitTargetsIfNeededLocked(self: *GeometrySnapshot) bool {
        if (!self.hit_targets_dirty) return true;

        const node_count = @as(usize, self.nodes.count());
        if (self.hit_targets.capacity > @max(@as(usize, 64), node_count * 4)) {
            self.hit_targets.clearAndFree(self.allocator);
        } else {
            self.hit_targets.clearRetainingCapacity();
        }

        if (node_count == 0) {
            self.hit_targets.clearAndFree(self.allocator);
            self.hit_targets_dirty = false;
            return true;
        }

        self.hit_targets.ensureTotalCapacity(self.allocator, node_count) catch return false;
        var it = self.nodes.iterator();
        while (it.next()) |entry| {
            const node = entry.value_ptr.*;
            if (!node.is_rendered or node.frame.width <= 0 or node.frame.height <= 0) continue;
            self.hit_targets.appendAssumeCapacity(.{
                .id = entry.key_ptr.*,
                .frame = node.frame,
                .z_order = node.z_order,
                .update_order = node.update_order,
            });
        }

        if (self.hit_targets.items.len == 0) {
            self.hit_targets.clearAndFree(self.allocator);
        } else {
            std.mem.sort(HitTarget, self.hit_targets.items, {}, HitTarget.sortDesc);
        }

        self.hit_targets_dirty = false;
        return true;
    }

    fn sanitizeFrame(frame: types.Rect) ?types.Rect {
        if (!std.math.isFinite(frame.x) or
            !std.math.isFinite(frame.y) or
            !std.math.isFinite(frame.width) or
            !std.math.isFinite(frame.height))
        {
            return null;
        }
        return .{
            .x = frame.x,
            .y = frame.y,
            .width = if (frame.width <= 0) 0 else frame.width,
            .height = if (frame.height <= 0) 0 else frame.height,
        };
    }

    fn sanitizeScroll(metrics: types.ScrollMetrics) ?types.ScrollMetrics {
        if (!std.math.isFinite(metrics.offset_x) or
            !std.math.isFinite(metrics.offset_y) or
            !std.math.isFinite(metrics.content_width) or
            !std.math.isFinite(metrics.content_height) or
            !std.math.isFinite(metrics.viewport_width) or
            !std.math.isFinite(metrics.viewport_height))
        {
            return null;
        }
        return .{
            .offset_x = metrics.offset_x,
            .offset_y = metrics.offset_y,
            .content_width = if (metrics.content_width <= 0) 0 else metrics.content_width,
            .content_height = if (metrics.content_height <= 0) 0 else metrics.content_height,
            .viewport_width = if (metrics.viewport_width <= 0) 0 else metrics.viewport_width,
            .viewport_height = if (metrics.viewport_height <= 0) 0 else metrics.viewport_height,
        };
    }
};

// =============================================================================
// Unit Tests
// =============================================================================

test "CRUD lifecycle for layoutBox, isRendered, clientRects, scroll, and renderedText" {
    const allocator = std.testing.allocator;
    var snap = GeometrySnapshot.init(allocator);
    defer snap.deinit();

    try std.testing.expectEqual(@as(usize, 0), snap.trackedNodeCount());
    try std.testing.expect(snap.layoutBox(1) == null);
    try std.testing.expect(!snap.isRendered(1));
    try std.testing.expect((try snap.renderedText(allocator, 1)) == null);

    const box = types.Rect{ .x = 10, .y = 20, .width = 120, .height = 44 };
    try snap.updateNode(1, box, true, 1, null, "Submit");

    try std.testing.expectEqual(@as(usize, 1), snap.trackedNodeCount());
    try std.testing.expectEqual(box, snap.layoutBox(1).?);
    try std.testing.expect(snap.isRendered(1));

    const rects = try snap.clientRects(allocator, 1);
    defer allocator.free(rects);
    try std.testing.expectEqual(@as(usize, 1), rects.len);
    try std.testing.expectEqual(box, rects[0]);

    const txt = (try snap.renderedText(allocator, 1)).?;
    defer allocator.free(txt);
    try std.testing.expectEqualStrings("Submit", txt);

    // Updating to not rendered and null text clears renderedText and hides from clientRects.
    const hidden = types.Rect{ .x = 10, .y = 20, .width = 0, .height = 0 };
    try snap.updateNode(1, hidden, false, 0, null, null);
    try std.testing.expectEqual(@as(usize, 1), snap.trackedNodeCount());
    try std.testing.expectEqual(hidden, snap.layoutBox(1).?);
    try std.testing.expect(!snap.isRendered(1));
    try std.testing.expect((try snap.renderedText(allocator, 1)) == null);
    const empty_rects = try snap.clientRects(allocator, 1);
    try std.testing.expectEqual(@as(usize, 0), empty_rects.len);

    // Removing clears everything.
    snap.removeNode(1);
    try std.testing.expectEqual(@as(usize, 0), snap.trackedNodeCount());
    try std.testing.expect(snap.layoutBox(1) == null);
}

test "hitTest prioritizes zOrder desc, updateOrder desc across extremes, visibility flips, and compaction" {
    const allocator = std.testing.allocator;
    var snap = GeometrySnapshot.init(allocator);
    defer snap.deinit();

    const shared = types.Rect{ .x = 0, .y = 0, .width = 200, .height = 200 };

    // Same zOrder: later update wins.
    try snap.updateNode(10, shared, true, 0, null, null);
    try snap.updateNode(20, shared, true, 0, null, null);
    try std.testing.expectEqual(@as(?types.NodeID, 20), snap.hitTest(50, 50));

    // Re-updating node 10 makes it win the tie.
    try snap.updateNode(10, shared, true, 0, null, null);
    try std.testing.expectEqual(@as(?types.NodeID, 10), snap.hitTest(50, 50));

    // Higher zOrder wins regardless of update order; unrendered nodes skipped.
    try snap.updateNode(30, .{ .x = 20, .y = 20, .width = 100, .height = 100 }, true, 5, null, null);
    try snap.updateNode(40, shared, true, 2, null, null);
    try snap.updateNode(50, shared, false, 99, null, null);
    try std.testing.expectEqual(@as(?types.NodeID, 30), snap.hitTest(50, 50));
    try std.testing.expectEqual(@as(?types.NodeID, 40), snap.hitTest(150, 150));
    try std.testing.expectEqual(@as(?types.NodeID, null), snap.hitTest(250, 250));

    // Extreme i64 zOrder bounds (i64.min, i64.max).
    snap.reset();
    const box = types.Rect{ .x = 0, .y = 0, .width = 100, .height = 100 };
    try snap.updateNode(1, box, true, std.math.maxInt(i64), null, null);
    try snap.updateNode(2, box, true, std.math.minInt(i64), null, null);
    try snap.updateNode(3, box, true, 10, null, null);
    try std.testing.expectEqual(@as(?types.NodeID, 1), snap.hitTest(50, 50));

    try snap.updateNode(1, box, false, std.math.maxInt(i64), null, null);
    try std.testing.expectEqual(@as(?types.NodeID, 3), snap.hitTest(50, 50));

    try snap.updateNode(1, box, true, std.math.maxInt(i64), null, null);
    try std.testing.expectEqual(@as(?types.NodeID, 1), snap.hitTest(50, 50));
    snap.removeNode(1);
    try std.testing.expectEqual(@as(?types.NodeID, 3), snap.hitTest(50, 50));

    // Bulk insert + removal triggering storage compaction.
    snap.reset();
    var id: types.NodeID = 1;
    while (id <= 200) : (id += 1) {
        try snap.updateNode(id, box, true, @intCast(id % 5), null, "Node");
    }
    try std.testing.expectEqual(@as(usize, 200), snap.trackedNodeCount());

    var to_remove: [195]types.NodeID = undefined;
    for (0..195) |i| to_remove[i] = @as(types.NodeID, i) + 1;
    snap.removeNodes(&to_remove);
    try std.testing.expectEqual(@as(usize, 5), snap.trackedNodeCount());
    // Remaining IDs: 196..200 with zOrders 1, 2, 3, 4, 0 -> node 199 (zOrder 4) wins.
    try std.testing.expectEqual(@as(?types.NodeID, 199), snap.hitTest(25, 25));

    // Batch updateNodes tie-break at zOrder 4: node 196 updated after 199 wins.
    try snap.updateNodes(&.{
        .{ .node_id = 199, .frame = box, .is_rendered = true, .z_order = 4 },
        .{ .node_id = 196, .frame = box, .is_rendered = true, .z_order = 4 },
    });
    try std.testing.expectEqual(@as(?types.NodeID, 196), snap.hitTest(25, 25));
}

test "non-finite rejection, viewport validation, negative clamping, and scroll bounce preservation" {
    const allocator = std.testing.allocator;
    var snap = GeometrySnapshot.init(allocator);
    defer snap.deinit();

    const valid_frame = types.Rect{ .x = 10, .y = 20, .width = 100, .height = 50 };
    try snap.updateNode(1, valid_frame, true, 1, null, "OK");

    const nan = std.math.nan(f64);
    const inf = std.math.inf(f64);
    const bad_frames = [_]types.Rect{
        .{ .x = nan, .y = 0, .width = 10, .height = 10 },
        .{ .x = 0, .y = inf, .width = 10, .height = 10 },
        .{ .x = 0, .y = 0, .width = -inf, .height = 10 },
        .{ .x = 0, .y = 0, .width = 10, .height = nan },
    };
    for (bad_frames) |bf| {
        try snap.updateNode(1, bf, false, 99, null, "Bad");
        try snap.updateNode(2, bf, true, 0, null, null);
    }
    try std.testing.expectEqual(@as(usize, 1), snap.trackedNodeCount());
    try std.testing.expectEqual(valid_frame, snap.layoutBox(1).?);
    try std.testing.expect(snap.layoutBox(2) == null);

    // Negative frame width/height clamped to 0 and excluded from hitTest.
    try snap.updateNode(3, .{ .x = 5, .y = 6, .width = -20, .height = -30 }, true, 0, null, null);
    try std.testing.expectEqual(types.Rect{ .x = 5, .y = 6, .width = 0, .height = 0 }, snap.layoutBox(3).?);
    try std.testing.expectEqual(@as(?types.NodeID, null), snap.hitTest(5, 6));
    try std.testing.expectEqual(@as(?types.NodeID, null), snap.hitTest(nan, 30));
    try std.testing.expectEqual(@as(?types.NodeID, null), snap.hitTest(30, inf));

    // Viewport validation & reset preservation.
    const baseline_vp = types.ViewportMetrics{ .width = 400, .height = 800, .scale_factor = 2, .refresh_rate_hz = 60 };
    snap.updateViewport(baseline_vp);
    snap.updateViewport(.{ .width = 500, .height = 900, .scale_factor = 0, .refresh_rate_hz = 60 });
    snap.updateViewport(.{ .width = 500, .height = 900, .scale_factor = -2, .refresh_rate_hz = 60 });
    snap.updateViewport(.{ .width = 500, .height = 900, .scale_factor = 2, .refresh_rate_hz = 0 });
    snap.updateViewport(.{ .width = 500, .height = 900, .scale_factor = 2, .refresh_rate_hz = -120 });
    snap.updateViewport(.{ .width = nan, .height = 800, .scale_factor = 2, .refresh_rate_hz = 60 });
    snap.updateViewport(.{ .width = 400, .height = inf, .scale_factor = 2, .refresh_rate_hz = 60 });
    try std.testing.expectEqual(baseline_vp, snap.viewport());

    // Negative width/height clamped to 0 while valid scale/refresh accepted.
    snap.updateViewport(.{ .width = -120, .height = -45.5, .scale_factor = 3, .refresh_rate_hz = 120 });
    const clamped_vp = types.ViewportMetrics{ .width = 0, .height = 0, .scale_factor = 3, .refresh_rate_hz = 120 };
    try std.testing.expectEqual(clamped_vp, snap.viewport());

    // Scroll metrics clamp negative extents to 0 while preserving negative rubber-band bounce offsets.
    try snap.updateScroll(10, .{
        .offset_x = -18.5,
        .offset_y = -42.0,
        .content_width = -200,
        .content_height = -800,
        .viewport_width = -100,
        .viewport_height = -300,
    }, false);
    const expected_scroll = types.ScrollMetrics{
        .offset_x = -18.5,
        .offset_y = -42.0,
        .content_width = 0,
        .content_height = 0,
        .viewport_width = 0,
        .viewport_height = 0,
    };
    try std.testing.expectEqual(expected_scroll, snap.scrollPosition(10).?);

    // Non-finite scroll rejected without clobbering existing scroll.
    try snap.updateScroll(10, .{ .offset_x = nan }, false);
    try snap.updateScroll(10, .{ .offset_y = inf }, false);
    try snap.updateScroll(10, .{ .content_width = -inf }, false);
    try std.testing.expectEqual(expected_scroll, snap.scrollPosition(10).?);

    // updateNode with scroll == null preserves existing scroll.
    try snap.updateNode(10, valid_frame, true, 0, null, null);
    try std.testing.expectEqual(expected_scroll, snap.scrollPosition(10).?);

    // reset clears nodes/scrolls/texts while preserving viewport.
    snap.reset();
    try std.testing.expectEqual(@as(usize, 0), snap.trackedNodeCount());
    try std.testing.expect(snap.scrollPosition(10) == null);
    try std.testing.expectEqual(clamped_vp, snap.viewport());
}

test "multi-threaded writer and reader stress test with zero leaks" {
    const allocator = std.testing.allocator;
    var snap = GeometrySnapshot.init(allocator);
    defer snap.deinit();

    const iterations: usize = 600;

    const WriterCtx = struct {
        snap: *GeometrySnapshot,
        writer_idx: usize,
        iters: usize,

        fn run(ctx: @This()) void {
            var txt_buf: [64]u8 = undefined;
            for (0..ctx.iters) |step| {
                const node_id: types.NodeID = @intCast((ctx.writer_idx * 16) + (step % 16) + 1);
                const rect = types.Rect{
                    .x = @floatFromInt(step % 100),
                    .y = @floatFromInt(ctx.writer_idx * 20),
                    .width = 50,
                    .height = 50,
                };
                const label = std.fmt.bufPrint(&txt_buf, "Node-{d}-{d}", .{ node_id, step }) catch unreachable;
                const scroll_opt: ?types.ScrollMetrics = if (step % 3 == 0) .{
                    .offset_y = @floatFromInt(step),
                    .content_height = 2000,
                    .viewport_height = 500,
                } else null;

                ctx.snap.updateNode(
                    node_id,
                    rect,
                    (step % 5) != 0,
                    @intCast(step % 4),
                    scroll_opt,
                    label,
                ) catch unreachable;

                if (step % 17 == 0) {
                    ctx.snap.removeNode(node_id);
                }
            }
        }
    };

    const ViewportCtx = struct {
        snap: *GeometrySnapshot,
        iters: usize,

        fn run(ctx: @This()) void {
            for (0..ctx.iters) |step| {
                ctx.snap.updateViewport(.{
                    .width = 390.0 + @as(f64, @floatFromInt(step % 50)),
                    .height = 844,
                    .scale_factor = 3,
                    .refresh_rate_hz = 120,
                });
            }
        }
    };

    const ReaderCtx = struct {
        snap: *GeometrySnapshot,
        alloc: Allocator,
        reader_idx: usize,
        iters: usize,

        fn run(ctx: @This()) void {
            for (0..ctx.iters) |step| {
                const node_id: types.NodeID = @intCast((step % 64) + 1);
                _ = ctx.snap.layoutBox(node_id);
                _ = ctx.snap.isRendered(node_id);
                _ = ctx.snap.scrollPosition(node_id);
                if (ctx.snap.renderedText(ctx.alloc, node_id) catch unreachable) |txt| {
                    ctx.alloc.free(txt);
                }
                _ = ctx.snap.hitTest(
                    @floatFromInt((step + ctx.reader_idx * 13) % 120),
                    @floatFromInt((ctx.reader_idx * 20) + 10),
                );
                const vp = ctx.snap.viewport();
                std.debug.assert(vp.scale_factor >= 1.0);
                _ = ctx.snap.trackedNodeCount();
            }
        }
    };

    var threads: [9]std.Thread = undefined;
    for (0..4) |i| {
        threads[i] = try std.Thread.spawn(.{}, WriterCtx.run, .{WriterCtx{
            .snap = &snap,
            .writer_idx = i,
            .iters = iterations,
        }});
    }
    threads[4] = try std.Thread.spawn(.{}, ViewportCtx.run, .{ViewportCtx{
        .snap = &snap,
        .iters = iterations,
    }});
    for (0..4) |i| {
        threads[5 + i] = try std.Thread.spawn(.{}, ReaderCtx.run, .{ReaderCtx{
            .snap = &snap,
            .alloc = allocator,
            .reader_idx = i,
            .iters = iterations,
        }});
    }

    for (&threads) |*t| t.join();

    // Verify snapshot remains completely consistent after stress finishes.
    snap.reset();
    try std.testing.expectEqual(@as(usize, 0), snap.trackedNodeCount());
    try snap.updateNode(999, .{ .x = 0, .y = 0, .width = 10, .height = 10 }, true, 0, null, null);
    try std.testing.expectEqual(@as(?types.NodeID, 999), snap.hitTest(5, 5));
}

test "UpdateOrder 128-bit monotonic tie-breaking does not invert across u64.max wraparound and Rect handles 1e308" {
    const allocator = std.testing.allocator;
    var snap = GeometrySnapshot.init(allocator);
    defer snap.deinit();

    // Force sequence to u64.max so the second update crosses into epoch 1, sequence 1.
    snap.next_update_order = .{ .epoch = 0, .sequence = std.math.maxInt(u64) };
    const box = types.Rect{ .x = 0, .y = 0, .width = 50, .height = 50 };
    try snap.updateNode(1, box, true, 0, null, null);
    try snap.updateNode(2, box, true, 0, null, null);
    try std.testing.expectEqual(@as(?types.NodeID, 2), snap.hitTest(25, 25));

    // Large coordinate Rect.contains overflow safety.
    const huge = types.Rect{ .x = 1e308, .y = 1e308, .width = 1e308, .height = 1e308 };
    try std.testing.expect(huge.contains(1.5e308, 1.5e308));
    try std.testing.expect(!huge.contains(0.5e308, 1.5e308));
}

test "GeometrySnapshot knows who scrolls, and forgets the first row with the next step" {
    const snap = try GeometrySnapshot.create(std.testing.allocator);
    defer snap.release();
    // Two owners, as with a tab
    snap.retain();
    snap.release();

    // Without a position, there is no list.
    snap.updateFirstRow(7, 80);
    try std.testing.expect(snap.scrollOf(7) == null);

    try snap.updateScroll(7, .{ .offset_y = 100, .content_height = 5000, .viewport_height = 500 }, true);
    snap.updateFirstRow(7, 80);
    try std.testing.expectEqual(GeometrySnapshot.Scroll{
        .metrics = .{ .offset_y = 100, .content_height = 5000, .viewport_height = 500 },
        .first_row = 80,
        .last_report = 2,
        .last_user_report = 1,
    }, snap.scrollOf(7).?);

    // The content grows, and the list stays where it is.
    try snap.updateScroll(7, .{ .offset_y = 100, .content_height = 9000, .viewport_height = 500 }, false);
    try std.testing.expectEqual(@as(?types.NodeID, 80), snap.scrollOf(7).?.first_row);
    try snap.updateNode(7, .{ .width = 10, .height = 10 }, true, 0, .{ .offset_y = 140, .content_height = 9000, .viewport_height = 500 }, null);
    try std.testing.expectEqual(@as(?types.NodeID, null), snap.scrollOf(7).?.first_row);
    try std.testing.expectEqual(@as(u64, 1), snap.scrollOf(7).?.last_user_report);

    // What is broken does not count.
    try snap.updateScroll(7, .{ .offset_y = std.math.nan(f64) }, true);
    try std.testing.expectEqual(@as(u64, 4), snap.scrollReports());

    // The numbers go on, because a tab remembers one.
    snap.reset();
    try std.testing.expect(snap.scrollOf(7) == null);
    try snap.updateScroll(7, .{}, true);
    try std.testing.expectEqual(@as(u64, 5), snap.scrollOf(7).?.last_user_report);
}
