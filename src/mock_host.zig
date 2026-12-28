const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const lock = @import("lock.zig");
const clock = @import("clock.zig");
const types = @import("types.zig");
const wire = @import("wire.zig");
const profile_mod = @import("profile.zig");
const vml_parser = @import("vml_parser.zig");
const vml_custom_elements = @import("vml_custom_elements.zig");
const control_values = @import("control_values.zig");
const forms = @import("forms.zig");
const form_data = @import("form_data.zig");
const Patterns = @import("pattern.zig").Patterns;
const form_submission = @import("form_submission.zig");
const content_policy = @import("content_policy.zig");
const leaving = @import("leaving.zig");
const navigations = @import("navigations.zig");
const Loading = navigations.Loading;
const Transitions = @import("view_transitions.zig").Transitions;
const Refreshes = @import("refreshes.zig").Refreshes;
const files = @import("files.zig");
const resources = @import("resources.zig");
const file_names = @import("file_names.zig");
const Submission = form_submission.Submission;
const requests = @import("requests.zig");
const Request = requests.Request;
const Clock = @import("dates.zig").Clock;
const TimeZone = @import("time_zones.zig").TimeZone;
const ElementRegistry = vml_custom_elements.DialectCustomElementRegistry;
const vss_parser = @import("vss_parser.zig");
const addresses = @import("addresses.zig");
const vss_engine = @import("vss_engine.zig");
const GeometrySnapshot = @import("geometry.zig").GeometrySnapshot;
const scroll_positions = @import("scroll_positions.zig");
const KeptValues = @import("kept_values.zig").KeptValues;
const SessionStorage = @import("session_storage.zig").SessionStorage;
const places = @import("places.zig");
const links = @import("links.zig");
const isOwnAddress = @import("sites.zig").isOwnAddress;

/// How many entries a history has at most, so that the user can go back that far
pub const MAX_HISTORY_ENTRIES: usize = 200;
/// A script only sees the last ones, as in Chrome and Firefox.
const MAX_ENTRIES_FOR_SCRIPTS: usize = 50;
/// How many entries the engine keeps outside of the history of a tab. A page can make as many as it wants.
pub const MAX_ENTRIES_OUTSIDE: usize = 100;
/// As in a browser
pub const MAX_REDIRECTS: usize = 20;
/// The route with this address answers everything that no other one does, also for other websites.
const EVERYTHING = "*";
pub const MAX_HISTORY_DELTA: i64 = 1024;
pub const MAX_RECORDED_INPUTS: usize = 4096;
/// How many pages of all tabs wait for the user to come back, and for how long. These are the limits of Crane.
pub const MAX_KEPT_PAGES: usize = 8;
pub const MAX_KEPT_PAGES_WHEN_MEMORY_IS_SHORT: usize = 3;
/// What the forms of a tab have sent stays in its history up to this size.
pub const MAX_SENT_BYTES: usize = 64 * 1024 * 1024;
pub const KEPT_PAGE_LIFE_NS: u64 = 10 * std.time.ns_per_min;
/// How many values the engine reports for each page because it cannot read them. Pages come from strangers.
pub const MAX_WRONG_VALUES: usize = 100;
/// The same for problems with its styles
const MAX_STYLE_MESSAGES: usize = 100;
/// How long a tap counts (client-spec 9.1).
pub const USER_ACTIVATION_NS: u64 = 5 * std.time.ns_per_s;
pub const FALLBACK_URL: []const u8 = "about:blank";
pub const OFFLINE_ERROR_MESSAGE: []const u8 = "The Internet connection appears to be offline.";

// ============================================================================
// C-ABI Compatible Slice & Callback Types
// ============================================================================

pub const CBytes = extern struct {
    ptr: ?[*]const u8 = null,
    len: usize = 0,

    pub fn fromSlice(s: []const u8) CBytes {
        return .{
            .ptr = if (s.len > 0) s.ptr else null,
            .len = s.len,
        };
    }

    pub fn toSlice(self: CBytes) ?[]const u8 {
        if (self.len == 0) return "";
        const p = self.ptr orelse return null;
        return p[0..self.len];
    }
};

pub const COwnedBytes = extern struct {
    ptr: ?[*]u8 = null,
    len: usize = 0,
};

pub const HostMode = enum(u32) {
    local_vml = 0,
    programmatic = 1,
};

pub const EventKind = enum(u32) {
    render_commit = 1,
    navigation = 2,
    dialog_request = 3,
    console = 4,
    navigation_failure = 5,
    connection_state = 6,
    font_face = 7,
    open_url = 8,
    call = 9,
    measure = 10,
    request_cancelled = 11,
    hover = 12,
    invalid_controls = 13,
    dismiss = 14,
    before_unload = 15,
    tab_destroyed = 16,
    file = 17,
    file_progress = 18,
    navigation_started = 19,
    navigation_aborted = 20,
    resource = 21,
    activated = 22,
    refreshed = 23,
    /// A test can send any other number, too.
    _,
};

pub const QueryKind = enum(u32) {
    summary = 1,
    open_tabs = 2,
    tab_tree = 3,
    tab_history = 4,
    last_accept_header = 5,
    recorded_inputs = 6,
    recorded_navs = 7,
    recorded_dialogs = 8,
    recorded_profiles = 9,
    recorded_reachability = 10,
    recorded_memory = 12,
    capability_ids = 13,
    dialect_manifest = 14,
    devtools_info = 15,
    recorded_files = 16,
    recorded_resources = 17,
};

pub const HostError = error{
    HostShutdown,
    NoSuchTab,
    InvalidArgument,
    ParseFailed,
    NavigationFailed,
    OutOfMemory,
};

pub const DestroyCtxFn = *const fn (?*anyopaque) callconv(.c) void;

pub const ZigEventFn = *const fn (ctx: ?*anyopaque, kind: EventKind, tab_id: types.TabID, payload: []const u8) void;
pub const CEventFn = *const fn (ctx: ?*anyopaque, kind: u32, tab_id: u64, payload: CBytes) callconv(.c) void;

pub const EventCallback = union(enum) {
    none,
    zig: struct {
        func: ZigEventFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
    c: struct {
        func: CEventFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
};

/// Gets a `RouteRequest` and returns a `RouteResponse`, or null if the server does not answer.
pub const ZigDynamicRouteFn = *const fn (ctx: ?*anyopaque, allocator: Allocator, request_wire: []const u8) Allocator.Error!?[]u8;
pub const CDynamicRouteFn = *const fn (ctx: ?*anyopaque, request_wire: CBytes) callconv(.c) COwnedBytes;

pub const DynamicRouteCallback = union(enum) {
    zig: struct {
        func: ZigDynamicRouteFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
    c: struct {
        func: CDynamicRouteFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
};

pub const ZigInputHookFn = *const fn (ctx: ?*anyopaque, tab_id: types.TabID, input_wire: []const u8) void;
pub const CInputHookFn = *const fn (ctx: ?*anyopaque, tab_id: u64, input_wire: CBytes) callconv(.c) void;

pub const InputHookCallback = union(enum) {
    none,
    zig: struct {
        func: ZigInputHookFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
    c: struct {
        func: CInputHookFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
};

/// Hears each event of a page, as its scripts would. Returns true if a script cancels it.
pub const ZigEventHookFn = *const fn (ctx: ?*anyopaque, tab_id: types.TabID, event_wire: []const u8) bool;
pub const CEventHookFn = *const fn (ctx: ?*anyopaque, tab_id: u64, event_wire: CBytes) callconv(.c) bool;

pub const EventHookCallback = union(enum) {
    none,
    zig: struct {
        func: ZigEventHookFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
    c: struct {
        func: CEventHookFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
};

pub const ZigDialogHookFn = *const fn (ctx: ?*anyopaque, request_id: u64, response_wire: []const u8) void;
pub const CDialogHookFn = *const fn (ctx: ?*anyopaque, request_id: u64, response_wire: CBytes) callconv(.c) void;

pub const DialogHookCallback = union(enum) {
    none,
    zig: struct {
        func: ZigDialogHookFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
    c: struct {
        func: CDialogHookFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
};

pub const ZigCallHookFn = *const fn (ctx: ?*anyopaque, call_id: u64, response_wire: []const u8) void;
pub const CCallHookFn = *const fn (ctx: ?*anyopaque, call_id: u64, response_wire: CBytes) callconv(.c) void;

pub const CallHookCallback = union(enum) {
    none,
    zig: struct {
        func: ZigCallHookFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
    c: struct {
        func: CCallHookFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
};

pub const ZigProfileHookFn = *const fn (ctx: ?*anyopaque, tab_id: types.TabID, profile_wire: []const u8) void;
pub const CProfileHookFn = *const fn (ctx: ?*anyopaque, tab_id: u64, profile_wire: CBytes) callconv(.c) void;

pub const ProfileHookCallback = union(enum) {
    none,
    zig: struct {
        func: ZigProfileHookFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
    c: struct {
        func: CProfileHookFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
};

pub const CSupportsProbeFn = *const fn (ctx: ?*anyopaque, modifier_statement: CBytes) callconv(.c) bool;

pub const ProbeCallback = union(enum) {
    none,
    zig: struct {
        func: vss_engine.ProbeFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
    c: struct {
        func: CSupportsProbeFn,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,
    },
};

// ============================================================================
// Ref-Counted Callback Boxes (Safe Invocation & Destruction Outside Mutex)
// ============================================================================

fn RefCallbackBox(comptime Payload: type) type {
    return struct {
        const Self = @This();
        refcount: std.atomic.Value(usize) = std.atomic.Value(usize).init(1),
        payload: Payload,
        ctx: ?*anyopaque = null,
        destroy_ctx: ?DestroyCtxFn = null,

        fn create(allocator: Allocator, payload: Payload, ctx: ?*anyopaque, destroy_ctx: ?DestroyCtxFn) Allocator.Error!*Self {
            const box = try allocator.create(Self);
            box.* = .{
                .payload = payload,
                .ctx = ctx,
                .destroy_ctx = destroy_ctx,
            };
            return box;
        }

        fn retain(self: *Self) void {
            _ = self.refcount.fetchAdd(1, .monotonic);
        }

        fn release(self: *Self, allocator: Allocator) void {
            if (self.refcount.fetchSub(1, .acq_rel) == 1) {
                if (self.destroy_ctx) |destroy| {
                    destroy(self.ctx);
                }
                allocator.destroy(self);
            }
        }
    };
}

const EventBoxPayload = union(enum) {
    zig: ZigEventFn,
    c: CEventFn,
};
const EventBox = RefCallbackBox(EventBoxPayload);

const DynamicRouteBoxPayload = union(enum) {
    zig: ZigDynamicRouteFn,
    c: CDynamicRouteFn,
};
const DynamicRouteBox = RefCallbackBox(DynamicRouteBoxPayload);

const InputHookBoxPayload = union(enum) {
    zig: ZigInputHookFn,
    c: CInputHookFn,
};
const InputHookBox = RefCallbackBox(InputHookBoxPayload);

const EventHookBoxPayload = union(enum) {
    zig: ZigEventHookFn,
    c: CEventHookFn,
};
const EventHookBox = RefCallbackBox(EventHookBoxPayload);

const DialogHookBoxPayload = union(enum) {
    zig: ZigDialogHookFn,
    c: CDialogHookFn,
};
const DialogHookBox = RefCallbackBox(DialogHookBoxPayload);

const CallHookBoxPayload = union(enum) {
    zig: ZigCallHookFn,
    c: CCallHookFn,
};
const CallHookBox = RefCallbackBox(CallHookBoxPayload);

const ProfileHookBoxPayload = union(enum) {
    zig: ZigProfileHookFn,
    c: CProfileHookFn,
};
const ProfileHookBox = RefCallbackBox(ProfileHookBoxPayload);

const ProbeBoxPayload = union(enum) {
    zig: vss_engine.ProbeFn,
    c: CSupportsProbeFn,
};
const ProbeBox = RefCallbackBox(ProbeBoxPayload);

const RegistryBox = struct {
    refcount: std.atomic.Value(usize) = std.atomic.Value(usize).init(1),
    registry: ElementRegistry,

    fn create(allocator: Allocator, registry: ElementRegistry) Allocator.Error!*RegistryBox {
        const box = try allocator.create(RegistryBox);
        box.* = .{ .registry = registry };
        return box;
    }

    fn retain(self: *RegistryBox) void {
        _ = self.refcount.fetchAdd(1, .monotonic);
    }

    fn release(self: *RegistryBox, allocator: Allocator) void {
        if (self.refcount.fetchSub(1, .acq_rel) == 1) {
            self.registry.deinit(allocator);
            allocator.destroy(self);
        }
    }
};

fn lookUp(elements: ?*const ElementRegistry, tag_name: []const u8) ?*const types.ElementDefinitionSpec {
    return if (elements) |known| known.lookup(tag_name) else null;
}

fn probeBoxAdapter(ctx: ?*anyopaque, stmt: []const u8) bool {
    const box: *ProbeBox = @ptrCast(@alignCast(ctx orelse return false));
    return switch (box.payload) {
        .zig => |f| f(box.ctx, stmt),
        .c => |f| f(box.ctx, CBytes.fromSlice(stmt)),
    };
}

// ============================================================================
// Ring-Buffer FIFO Delivery Queue
// ============================================================================

const DeliveryEvent = struct {
    kind: EventKind,
    tab_id: ?types.TabID,
    payload: []u8,

    fn deinit(self: *const DeliveryEvent, allocator: Allocator) void {
        if (self.payload.len > 0) allocator.free(self.payload);
    }
};

const EvictedDeliveryRing = struct {
    storage: []?DeliveryEvent = &.{},
    head: usize = 0,
    count: usize = 0,

    fn deinit(self: *EvictedDeliveryRing, allocator: Allocator) void {
        if (self.storage.len == 0) return;
        const mask = self.storage.len - 1;
        for (0..self.count) |i| {
            const idx = (self.head + i) & mask;
            if (self.storage[idx]) |*ev| {
                ev.deinit(allocator);
                self.storage[idx] = null;
            }
        }
        allocator.free(self.storage);
        self.* = .{};
    }
};

const DeliveryQueue = struct {
    const RETAINED_IDLE_CAPACITY: usize = 64;

    storage: []?DeliveryEvent = &.{},
    head: usize = 0,
    count: usize = 0,

    fn deinit(self: *DeliveryQueue, allocator: Allocator) void {
        var evicted = self.removeAllReturningEvicted();
        evicted.deinit(allocator);
    }

    /// Takes away what nobody has heard yet about this file.
    /// Drops everything of these kinds that is about this ID.
    pub fn purgeByID(self: *DeliveryQueue, allocator: Allocator, kinds: []const EventKind, id: u64) void {
        var kept: usize = 0;
        for (0..self.count) |i| {
            const slot = &self.storage[(self.head + i) & (self.storage.len - 1)];
            const event = slot.*.?;
            slot.* = null;
            // All these events start with the ID.
            const is_known = std.mem.indexOfScalar(EventKind, kinds, event.kind) != null;
            if (is_known and event.payload.len >= 8 and std.mem.readInt(u64, event.payload[0..8], .little) == id) {
                event.deinit(allocator);
                continue;
            }
            self.storage[(self.head + kept) & (self.storage.len - 1)] = event;
            kept += 1;
        }
        self.count = kept;
    }

    pub fn ensureUnusedCapacity(self: *DeliveryQueue, allocator: Allocator, additional: usize) Allocator.Error!void {
        const needed = self.count + additional;
        while (self.storage.len < needed) {
            try self.grow(allocator);
        }
    }

    fn enqueue(self: *DeliveryQueue, allocator: Allocator, event: DeliveryEvent) Allocator.Error!void {
        if (self.count == self.storage.len) {
            try self.grow(allocator);
        }
        const tail_idx = (self.head + self.count) & (self.storage.len - 1);
        self.storage[tail_idx] = event;
        self.count += 1;
    }

    fn dequeue(self: *DeliveryQueue, allocator: Allocator) ?DeliveryEvent {
        if (self.count == 0) {
            self.compactIfIdle(allocator);
            return null;
        }
        const event = self.storage[self.head];
        self.storage[self.head] = null;
        self.head = (self.head + 1) & (self.storage.len - 1);
        self.count -= 1;
        if (self.count == 0) {
            self.compactIfIdle(allocator);
        }
        return event;
    }

    fn purgeForTab(
        self: *DeliveryQueue,
        allocator: Allocator,
        tab_id: types.TabID,
        out_purged: *std.ArrayList(DeliveryEvent),
    ) void {
        if (self.count == 0) return;
        const mask = self.storage.len - 1;
        var write_offset: usize = 0;
        for (0..self.count) |read_offset| {
            const read_idx = (self.head + read_offset) & mask;
            const item = self.storage[read_idx] orelse continue;
            if (item.tab_id != null and item.tab_id.? == tab_id) {
                self.storage[read_idx] = null;
                out_purged.append(allocator, item) catch {
                    item.deinit(allocator);
                };
            } else {
                if (write_offset != read_offset) {
                    const write_idx = (self.head + write_offset) & mask;
                    self.storage[write_idx] = item;
                    self.storage[read_idx] = null;
                }
                write_offset += 1;
            }
        }
        self.count = write_offset;
        if (self.count == 0) {
            self.compactIfIdle(allocator);
        }
    }

    fn removeAllReturningEvicted(self: *DeliveryQueue) EvictedDeliveryRing {
        const evicted = EvictedDeliveryRing{
            .storage = self.storage,
            .head = self.head,
            .count = self.count,
        };
        self.storage = &.{};
        self.head = 0;
        self.count = 0;
        return evicted;
    }

    fn compactIfIdle(self: *DeliveryQueue, allocator: Allocator) void {
        if (self.count != 0) return;
        self.head = 0;
        if (self.storage.len > RETAINED_IDLE_CAPACITY) {
            allocator.free(self.storage);
            self.storage = &.{};
        }
    }

    fn grow(self: *DeliveryQueue, allocator: Allocator) Allocator.Error!void {
        const old_cap = self.storage.len;
        const new_cap: usize = if (old_cap == 0) 16 else old_cap * 2;
        const next = try allocator.alloc(?DeliveryEvent, new_cap);
        @memset(next, null);
        if (old_cap > 0) {
            const mask = old_cap - 1;
            for (0..self.count) |i| {
                const src = (self.head + i) & mask;
                next[i] = self.storage[src];
                self.storage[src] = null;
            }
            allocator.free(self.storage);
        }
        self.storage = next;
        self.head = 0;
    }
};

// ============================================================================
// Strictly Iterative MutableTree (Per-Tab Live DOM)
// ============================================================================

pub const MutableNode = struct {
    id: types.NodeID,
    parent_id: ?types.NodeID = null,
    kind: types.NodeKind,
    tag_name: []u8 = "",
    text_value: []u8 = "",
    attributes: std.StringArrayHashMapUnmanaged([]u8) = .empty,
    control_state: types.ControlState = .none,
    /// The state that the client knows, if the page may have changed it since then.
    sent_control_state: ?types.ControlState = null,
    /// Who has set the value last. As in a browser, what the user or a script has set stays when the page takes the
    /// attribute away.
    changed_by: Author = .page,
    /// The user has typed the text, also if the page has repeated it since then. Only then its length counts.
    is_typed: bool = false,
    /// When the element came into the page, in seconds since 1970
    came_at: i64 = 0,
    /// The user has changed the value, or has tried to send it. Before that, `:user-invalid` does not match.
    has_user_validity: bool = false,
    /// What has happened to the Return key since the last `submit` of this control
    return_key: enum { not_pressed, pressed, canceled } = .not_pressed,
    extras: ?*forms.Extras = null,
    interaction_states: u32 = 0,
    resolved_style_statements: ?[]const []const u8 = null,
    prepared_modifiers: u8 = 0,
    child_ids: std.ArrayList(types.NodeID) = .empty,

    const Author = enum { page, script, user };

    pub fn deinit(self: *MutableNode, allocator: Allocator) void {
        freeOwnedStr(allocator, self.tag_name);
        freeOwnedStr(allocator, self.text_value);
        var it = self.attributes.iterator();
        while (it.next()) |e| {
            freeOwnedStr(allocator, e.key_ptr.*);
            freeOwnedStr(allocator, e.value_ptr.*);
        }
        self.attributes.deinit(allocator);
        self.control_state.deinit(allocator);
        self.forgetSentControlState(allocator);
        if (self.resolved_style_statements) |stmts| {
            types.freeStringSlice(allocator, stmts);
        }
        self.child_ids.deinit(allocator);
        if (self.extras) |extras| {
            extras.deinit(allocator);
            allocator.destroy(extras);
        }
        self.extras = null;
        self.tag_name = "";
        self.text_value = "";
        self.control_state = .none;
        self.resolved_style_statements = null;
    }

    pub fn getExtras(self: *MutableNode, allocator: Allocator) Allocator.Error!*forms.Extras {
        if (self.extras) |extras| return extras;
        const extras = try allocator.create(forms.Extras);
        extras.* = .{};
        self.extras = extras;
        return extras;
    }

    /// Takes over `state`. What the control has said about a value goes with that value, unless the user changes it: then the
    /// control says again what it thinks.
    fn takeControlState(self: *MutableNode, allocator: Allocator, state: types.ControlState, by: Author) void {
        if (by != .user and !state.hasSameValue(self.control_state)) if (self.extras) |extras| extras.setOwnError(allocator, "");
        self.control_state.deinit(allocator);
        self.control_state = state;
        if (state == .checked) self.setInteractionState(types.InteractionStates.checked, state.checked);
    }

    /// Sets the value, as the user or a script does it. What is no value of this control changes nothing if it comes from the
    /// client. After a script, the default counts, as if an attribute could not be read.
    pub fn setControlState(
        self: *MutableNode,
        allocator: Allocator,
        spec: ?*const types.ElementDefinitionSpec,
        zone: ?*const TimeZone,
        state: types.ControlState,
        author: Author,
    ) Allocator.Error!void {
        if (spec == null or spec.?.control_state_schema == .none) {
            const copy = try state.clone(allocator);
            return self.takeControlState(allocator, if (copy == .text) control_values.withSelection(copy.text.value, copy.text.selection_start, copy.text.selection_end) else copy, author);
        }
        const known = spec.?;
        // Only a choice of the user and a script give a control its files (`MutableTree.readFiles`).
        if (known.control_state_schema == .files) return;
        const time = self.ownClock(zone);
        const next = if (author == .user)
            try control_values.normalize(allocator, known, self.attributes, time, state, .user) orelse return
        else
            try control_values.normalize(allocator, known, self.attributes, time, state, .page) orelse
                try control_values.readDefault(allocator, known, self.attributes, time);
        // When the user leaves a field, the client sends its text once more, also if it comes from the page.
        if (author != .user) self.is_typed = false else if (!next.hasSameValue(self.control_state)) self.is_typed = true;
        const is_the_same = self.saysTheSameJSON(allocator, next) catch |err| {
            next.deinit(allocator);
            return err;
        };
        if (is_the_same) next.deinit(allocator) else self.takeControlState(allocator, next, author);
        self.changed_by = author;
    }

    /// The same JSON in another order is the same value, and it stays as it is written.
    fn saysTheSameJSON(self: *const MutableNode, allocator: Allocator, next: types.ControlState) Allocator.Error!bool {
        if (next != .json or self.control_state != .json) return false;
        return control_values.isSameJSON(allocator, next.json, self.control_state.json);
    }

    pub fn ownClock(self: *const MutableNode, zone: ?*const TimeZone) Clock {
        return .{ .zone = zone, .now = self.came_at };
    }

    fn forgetSentControlState(self: *MutableNode, allocator: Allocator) void {
        if (self.sent_control_state) |state| state.deinit(allocator);
        self.sent_control_state = null;
    }

    /// `spec` is what the manifest says about this element, here and below.
    fn setAttribute(
        self: *MutableNode,
        allocator: Allocator,
        spec: ?*const types.ElementDefinitionSpec,
        zone: ?*const TimeZone,
        name: []const u8,
        value: []const u8,
    ) Allocator.Error!void {
        const old_kind = self.textKind(spec);
        const owned_val = try dupeOwnedStr(allocator, value);
        var val_owned = true;
        errdefer if (val_owned) freeOwnedStr(allocator, owned_val);

        if (self.attributes.getPtr(name)) |existing_val| {
            freeOwnedStr(allocator, existing_val.*);
            existing_val.* = owned_val;
            val_owned = false;
        } else {
            const owned_key = try dupeOwnedStr(allocator, name);
            errdefer freeOwnedStr(allocator, owned_key);
            try self.attributes.put(allocator, owned_key, owned_val);
            val_owned = false;
        }
        // The page can always change the value with its attribute.
        if (spec) |known| if (self.isFirstOf(known.valueNames(), name)) {
            self.changed_by = .page;
        };
        try self.syncDerivedState(allocator, spec, zone, name, old_kind);
    }

    fn removeAttribute(
        self: *MutableNode,
        allocator: Allocator,
        spec: ?*const types.ElementDefinitionSpec,
        zone: ?*const TimeZone,
        name: []const u8,
    ) Allocator.Error!void {
        const old_kind = self.textKind(spec);
        const removed = self.attributes.fetchOrderedRemove(name) orelse return;
        freeOwnedStr(allocator, removed.key);
        freeOwnedStr(allocator, removed.value);
        try self.syncDerivedState(allocator, spec, zone, name, old_kind);
    }

    fn textKind(self: *const MutableNode, spec: ?*const types.ElementDefinitionSpec) control_values.TextKind {
        return .of(spec orelse return .text, self.attributes);
    }

    /// Reads what depends on the attribute `name`, after it has changed.
    fn syncDerivedState(
        self: *MutableNode,
        allocator: Allocator,
        spec: ?*const types.ElementDefinitionSpec,
        zone: ?*const TimeZone,
        name: []const u8,
        old_kind: control_values.TextKind,
    ) Allocator.Error!void {
        const disables = for (vml_parser.disabling_attributes) |disabling| {
            if (std.mem.eql(u8, name, disabling)) break true;
        } else saysState(spec, name, .disabled);
        if (disables) {
            self.setInteractionState(types.InteractionStates.disabled, vml_parser.isDisabled(spec, self.attributes));
        }
        // If the element has a value that says whether it is checked, only that counts.
        if (self.control_state != .checked and saysState(spec, name, .checked)) {
            self.setInteractionState(types.InteractionStates.checked, vml_parser.hasState(spec, self.attributes, .checked));
        }

        const known = spec orelse return;
        // No attribute holds the files of a control.
        if (self.control_state == .none or self.control_state == .files) return;
        if (control_values.dependsOn(known, name)) {
            if (self.changed_by == .page) {
                try self.readValue(allocator, known, zone);
            } else if (self.control_state == .text and (self.textKind(known) != old_kind or std.mem.eql(u8, name, "multiple"))) {
                // As in HTML, the text has to fit to the new type. What was no value for the old one goes.
                var text = self.control_state.text;
                text.value = try old_kind.sanitize(allocator, text.value, false);
                defer allocator.free(text.value);
                const state = (try control_values.normalize(allocator, known, self.attributes, self.ownClock(zone), .{ .text = text }, .page)).?;
                self.is_typed = self.is_typed and state.hasSameValue(self.control_state);
                self.takeControlState(allocator, state, .page);
            } else if (try control_values.normalize(allocator, known, self.attributes, self.ownClock(zone), self.control_state, .user)) |state| {
                self.takeControlState(allocator, state, .page);
            }
        }
        if (self.control_state == .text) {
            const text = &self.control_state.text;
            const start, const end = .{ known.selection_start_attribute, known.selection_end_attribute };
            if (!std.mem.eql(u8, name, start) and !std.mem.eql(u8, name, end)) return;
            const length = control_values.utf16Length(text.value);
            text.selection_start = self.readTextOffset(start, length);
            text.selection_end = self.readTextOffset(end, length);
        }
    }

    pub fn getAttribute(self: *const MutableNode, name: []const u8) ?[]const u8 {
        return self.attributes.get(name);
    }

    fn hasEmptyTag(self: *const MutableNode) bool {
        return (self.attributes.get("tag") orelse return false).len == 0;
    }

    fn setInteractionState(self: *MutableNode, state: u32, is_on: bool) void {
        if (is_on) self.interaction_states |= state else self.interaction_states &= ~state;
    }

    /// Whether the attribute `name` can say that an element is in `state`.
    fn saysState(spec: ?*const types.ElementDefinitionSpec, name: []const u8, state: types.ElementState) bool {
        const known = spec orelse return false;
        for (known.state_attributes) |item| {
            if (item.state == state and std.mem.eql(u8, item.name, name)) return true;
        }
        return false;
    }

    /// Whether `name` is one of `attributes`, and the element has none that comes before it. If it has, that one counts.
    fn isFirstOf(self: *const MutableNode, attributes: []const []const u8, name: []const u8) bool {
        for (attributes) |attribute| {
            if (std.mem.eql(u8, attribute, name)) return true;
            if (self.attributes.contains(attribute)) return false;
        }
        return false;
    }

    /// Takes the value of the control from its attributes.
    fn readValue(self: *MutableNode, allocator: Allocator, spec: *const types.ElementDefinitionSpec, zone: ?*const TimeZone) Allocator.Error!void {
        var next = try control_values.readControlState(allocator, spec, self.attributes, self.ownClock(zone));
        if (next == .text) {
            // As in a browser, the same text changes nothing, and a new one puts the cursor at its end.
            if (self.control_state == .text and std.mem.eql(u8, next.text.value, self.control_state.text.value)) return next.deinit(allocator);
            errdefer next.deinit(allocator);
            self.is_typed = self.is_typed and try control_values.haveSameValue(allocator, spec, self.attributes, next, self.control_state);
            next.text.selection_start = null;
            next.text.selection_end = null;
        }
        if (next == .json) {
            errdefer next.deinit(allocator);
            if (try self.saysTheSameJSON(allocator, next)) return next.deinit(allocator);
        }
        self.takeControlState(allocator, next, .page);
    }

    fn readTextOffset(self: *const MutableNode, name: []const u8, length: usize) ?i32 {
        const offset = vml_parser.readTextOffset(self.attributes, name) orelse return null;
        return if (offset >= 0 and offset <= length) offset else null;
    }

    fn insertChildAfter(self: *MutableNode, allocator: Allocator, child_id: types.NodeID, prev_sibling_id: ?types.NodeID) Allocator.Error!void {
        if (prev_sibling_id) |prev_id| {
            for (self.child_ids.items, 0..) |existing, i| {
                if (existing == prev_id) {
                    try self.child_ids.insert(allocator, i + 1, child_id);
                    return;
                }
            }
            try self.child_ids.append(allocator, child_id);
        } else {
            try self.child_ids.insert(allocator, 0, child_id);
        }
    }

    fn removeChildId(self: *MutableNode, target_id: types.NodeID) void {
        var i: usize = 0;
        while (i < self.child_ids.items.len) {
            if (self.child_ids.items[i] == target_id) {
                _ = self.child_ids.orderedRemove(i);
            } else {
                i += 1;
            }
        }
    }
};

/// What the client knows about the styles of a node.
const SentStyles = struct {
    statements: ?[]const []const u8 = null,
    prepared_modifiers: u8 = 0,
};

pub const MutableTree = struct {
    const InsertPosition = union(enum) {
        prepend,
        after_sibling: types.NodeID,
        append,
    };

    root_id: ?types.NodeID = null,
    nodes: std.AutoHashMapUnmanaged(types.NodeID, MutableNode) = .empty,
    focused_node_ids: std.AutoHashMapUnmanaged(types.NodeID, void) = .empty,
    /// The element that the address has named when the user came to this place on the page
    target_id: ?types.NodeID = null,
    /// The number of the newest edit for each control that the user has edited.
    edit_revisions: std.AutoArrayHashMapUnmanaged(types.NodeID, u64) = .empty,
    /// The controls whose state the page may have changed since the last commit
    touched_controls: std.ArrayList(types.NodeID) = .empty,
    /// The controls that have got a value from the page since the client has heard of this entry
    new_values: std.AutoHashMapUnmanaged(types.NodeID, void) = .empty,
    /// What the clock of the user says when new elements come
    clock: Clock = .{},
    /// The forms and buttons about which the page hears an event right now
    running: std.AutoHashMapUnmanaged(types.NodeID, forms.Running) = .empty,

    pub fn deinit(self: *MutableTree, allocator: Allocator) void {
        self.endRunning(allocator);
        self.running.deinit(allocator);
        self.edit_revisions.deinit(allocator);
        self.touched_controls.deinit(allocator);
        self.new_values.deinit(allocator);
        var it = self.nodes.valueIterator();
        while (it.next()) |node| {
            node.deinit(allocator);
        }
        self.nodes.deinit(allocator);
        self.focused_node_ids.deinit(allocator);
        self.root_id = null;
    }

    /// Nothing goes on with a page that the user has left.
    fn endRunning(self: *MutableTree, allocator: Allocator) void {
        var all = self.running.valueIterator();
        while (all.next()) |running| {
            if (running.submission) |submission| submission.destroy();
            running.forgetSubmitter(allocator);
        }
        self.running.clearRetainingCapacity();
    }

    /// Takes over a node that a script has removed. A button whose form is just being sent is still needed.
    fn dispose(self: *MutableTree, allocator: Allocator, node: MutableNode) void {
        var removed = node;
        var all = self.running.valueIterator();
        while (all.next()) |running| if (running.submitter == node.id) {
            if (running.removed_submitter) |*older| older.deinit(allocator);
            running.removed_submitter = node;
            return;
        };
        removed.deinit(allocator);
    }

    /// A script can change such a button after it has removed it.
    pub fn findRemoved(self: *MutableTree, node_id: types.NodeID) ?*MutableNode {
        var all = self.running.valueIterator();
        return while (all.next()) |running| {
            if (running.submitter == node_id) if (running.removed_submitter) |*button| break button;
        } else null;
    }

    /// Switches a toggle. The client hears of it with the next commit, or with `sendTouchedControls`.
    pub fn setChecked(self: *MutableTree, allocator: Allocator, elements: ?*const ElementRegistry, node_id: types.NodeID, is_checked: bool) Allocator.Error!void {
        const node = self.nodes.getPtr(node_id) orelse return;
        try self.keepSentControlState(allocator, node);
        try node.setControlState(allocator, lookUp(elements, node.tag_name), self.clock.zone, .{ .checked = is_checked }, .script);
    }

    /// The value of a control for files is the list of their ids. The client hears of it with the next commit, or with
    /// `sendTouchedControls`.
    pub fn readFiles(self: *MutableTree, allocator: Allocator, node: *MutableNode, by: MutableNode.Author) Allocator.Error!void {
        if (node.control_state != .files) return;
        const chosen: []const form_data.File = if (node.extras) |extras| extras.files else &.{};
        const ids = try allocator.alloc([]const u8, chosen.len);
        defer allocator.free(ids);
        for (chosen, ids) |file, *id| id.* = file.id;
        try self.keepSentControlState(allocator, node);
        node.takeControlState(allocator, .{ .files = try types.dupeStringSlice(allocator, ids) }, by);
    }

    /// Gives a control the value of its attributes again, and takes its files away. What `setCustomValidity()` has said stays.
    pub fn resetControl(self: *MutableTree, allocator: Allocator, elements: ?*const ElementRegistry, node_id: types.NodeID) Allocator.Error!void {
        const node = self.nodes.getPtr(node_id) orelse return;
        node.has_user_validity = false;
        if (node.extras) |extras| extras.setFiles(allocator, &.{});
        const spec = lookUp(elements, node.tag_name) orelse return;
        if (node.control_state == .none) return;
        try self.keepSentControlState(allocator, node);
        node.changed_by = .page;
        node.is_typed = false;
        try node.readValue(allocator, spec, self.clock.zone);
        try self.updateEmptySelection(allocator, elements, node_id, null);
    }

    /// Iteratively verifies that every node ID inside `root` is unique.
    /// Populates `out_ids` with all IDs on success; returns `false` on any duplicate ID.
    fn collectUniqueSubtreeIDs(
        allocator: Allocator,
        root: *const types.SubtreeNode,
        out_ids: *std.AutoHashMapUnmanaged(types.NodeID, void),
    ) Allocator.Error!bool {
        var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, root);

        while (stack.items.len > 0) {
            const cur = stack.pop().?;
            const gop = try out_ids.getOrPut(allocator, cur.id);
            if (gop.found_existing) return false;
            for (cur.children) |*child| {
                try stack.append(allocator, child);
            }
        }
        return true;
    }

    /// Resets the tree from `root` atomically. Rejects subtrees containing duplicate IDs
    /// cleanly without modifying the existing live tree.
    pub fn reset(self: *MutableTree, allocator: Allocator, root: *const types.SubtreeNode) Allocator.Error!bool {
        var unique_ids: std.AutoHashMapUnmanaged(types.NodeID, void) = .empty;
        defer unique_ids.deinit(allocator);
        if (!(try collectUniqueSubtreeIDs(allocator, root, &unique_ids))) {
            return false;
        }

        // Build replacement tree completely before swapping so OOM never corrupts live tree.
        var next = MutableTree{ .clock = self.clock };
        errdefer next.deinit(allocator);
        next.root_id = root.id;
        try next.insertSubtreeNodes(allocator, root, null);

        self.deinit(allocator);
        self.* = next;
        return true;
    }

    /// `elements` says which attributes hold the value of a control.
    pub fn apply(
        self: *MutableTree,
        allocator: Allocator,
        elements: ?*const ElementRegistry,
        ops: []const types.RenderOp,
        style_table: []const []const u8,
    ) Allocator.Error!void {
        for (ops) |*op| {
            switch (op.*) {
                .reset_document => |*document| {
                    _ = try self.reset(allocator, &document.root);
                },
                .insert_subtree => |*ins| {
                    try self.applyInsertSubtree(allocator, ins.parent_id, ins.previous_sibling_id, &ins.node);
                    if (try self.hasEmptyTag(allocator, ins.node.id)) try self.updateEmptySelection(allocator, elements, ins.parent_id, true);
                },
                .remove_node => |node_id| {
                    const node = self.nodes.getPtr(node_id) orelse continue;
                    const parent_id = node.parent_id;
                    const had_empty_tag = try self.hasEmptyTag(allocator, node_id);
                    self.detachAndEvict(allocator, node_id);
                    if (had_empty_tag) if (parent_id) |id| try self.updateEmptySelection(allocator, elements, id, null);
                },
                .set_attribute => |a| try self.changeAttribute(allocator, elements, a.node_id, a.name, a.value),
                .remove_attribute => |a| try self.changeAttribute(allocator, elements, a.node_id, a.name, null),
                .set_text => |t| {
                    if (self.nodes.getPtr(t.node_id)) |node| {
                        const dup = try dupeOwnedStr(allocator, t.text);
                        freeOwnedStr(allocator, node.text_value);
                        node.text_value = dup;
                    }
                },
                .set_control_state => |c| {
                    if (self.nodes.getPtr(c.node_id)) |node| {
                        if (c.acknowledged_edit_revision > 0) {
                            const newest = try self.edit_revisions.getOrPutValue(allocator, c.node_id, 0);
                            newest.value_ptr.* = @max(newest.value_ptr.*, c.acknowledged_edit_revision);
                        }
                        const author: MutableNode.Author = if (c.acknowledged_edit_revision > 0) .user else .script;
                        if (author == .script) try self.new_values.put(allocator, c.node_id, {});
                        try node.setControlState(allocator, lookUp(elements, node.tag_name), self.clock.zone, c.state, author);
                        node.forgetSentControlState(allocator);
                    }
                },
                .set_focus => |target_id| {
                    _ = try self.setFocusTarget(allocator, target_id);
                },
                .set_interaction_states => |s| {
                    if (self.nodes.getPtr(s.node_id)) |node| {
                        node.interaction_states = s.states;
                        if ((s.states & types.InteractionStates.focus) != 0) {
                            try self.focused_node_ids.put(allocator, s.node_id, {});
                        } else {
                            _ = self.focused_node_ids.remove(s.node_id);
                        }
                    }
                },
                .set_resolved_styles => |s| {
                    if (self.nodes.getPtr(s.node_id)) |node| {
                        const cloned: ?[]const []const u8 = if (s.statements) |stmts|
                            try types.dupeStringSlice(allocator, stmts)
                        else
                            null;
                        if (node.resolved_style_statements) |old| {
                            types.freeStringSlice(allocator, old);
                        }
                        node.resolved_style_statements = cloned;
                    }
                },
                .set_interned_styles => |s| {
                    if (self.nodes.getPtr(s.node_id)) |node| {
                        var resolved: std.ArrayList([]const u8) = .empty;
                        errdefer {
                            for (resolved.items) |str| allocator.free(str);
                            resolved.deinit(allocator);
                        }
                        try resolved.ensureTotalCapacity(allocator, s.indices.len);
                        for (s.indices) |idx| {
                            if (idx < style_table.len) {
                                resolved.appendAssumeCapacity(try allocator.dupe(u8, style_table[idx]));
                            }
                        }
                        const owned = try resolved.toOwnedSlice(allocator);
                        if (node.resolved_style_statements) |old| {
                            types.freeStringSlice(allocator, old);
                        }
                        node.resolved_style_statements = owned;
                    }
                },
                .set_prepared_modifiers => |s| {
                    if (self.nodes.getPtr(s.node_id)) |node| node.prepared_modifiers = s.prepared_modifiers;
                },
                .scroll_to, .scroll_into_view => {},
            }
        }
    }

    /// The operations of a commit with a copy of this tree: `reset_op`, and then the newest answer for
    /// each control that the user has edited, because the client may have missed it. `scrolls` come last.
    fn copyWithAnswers(
        self: *const MutableTree,
        allocator: Allocator,
        reset_op: types.RenderOp,
        scrolls: []const types.RenderOp,
    ) Allocator.Error![]types.RenderOp {
        var ops: std.ArrayList(types.RenderOp) = .empty;
        errdefer {
            for (ops.items) |*op| if (op.* == .set_control_state) op.deinit(allocator);
            ops.deinit(allocator);
        }
        try ops.append(allocator, reset_op);

        const ids = try allocator.dupe(types.NodeID, self.edit_revisions.keys());
        defer allocator.free(ids);
        std.mem.sort(types.NodeID, ids, {}, std.sort.asc(types.NodeID));
        for (ids) |id| {
            const node = self.nodes.get(id) orelse continue;
            try ops.ensureUnusedCapacity(allocator, 1);
            ops.appendAssumeCapacity(.{ .set_control_state = .{
                .node_id = id,
                .state = try node.control_state.clone(allocator),
                .acknowledged_edit_revision = self.edit_revisions.get(id).?,
            } });
        }
        try ops.appendSlice(allocator, scrolls);
        return ops.toOwnedSlice(allocator);
    }

    /// Frees all but the document, which `copyWithAnswers` did not copy.
    fn freeCopyWithAnswers(allocator: Allocator, ops: []types.RenderOp) void {
        for (ops[1..]) |*op| op.deinit(allocator);
        allocator.free(ops);
    }

    /// Remembers what the client knows about a control before the page changes something.
    fn keepSentControlState(self: *MutableTree, allocator: Allocator, node: *MutableNode) Allocator.Error!void {
        if (node.control_state == .none or node.sent_control_state != null) return;
        try self.touched_controls.ensureUnusedCapacity(allocator, 1);
        node.sent_control_state = try node.control_state.clone(allocator);
        self.touched_controls.appendAssumeCapacity(node.id);
    }

    /// Without a `value`, it removes the attribute.
    fn changeAttribute(
        self: *MutableTree,
        allocator: Allocator,
        elements: ?*const ElementRegistry,
        node_id: types.NodeID,
        name: []const u8,
        value: ?[]const u8,
    ) Allocator.Error!void {
        const node = self.nodes.getPtr(node_id) orelse self.findRemoved(node_id) orelse return;
        const spec = lookUp(elements, node.tag_name);
        const had_empty_tag = node.hasEmptyTag();
        try self.keepSentControlState(allocator, node);
        if (value) |text| {
            if (spec) |known| if (node.isFirstOf(known.valueNames(), name)) try self.new_values.put(allocator, node_id, {});
            try node.setAttribute(allocator, spec, self.clock.zone, name, text);
        } else {
            try node.removeAttribute(allocator, spec, self.clock.zone, name);
        }
        const has_empty_tag = node.hasEmptyTag();
        if (had_empty_tag != has_empty_tag) if (node.parent_id) |id| {
            try self.updateEmptySelection(allocator, elements, id, if (has_empty_tag) true else null);
        };
        if (node.control_state != .selection) return;
        if (spec) |known| if (control_values.dependsOn(known, name)) try self.updateEmptySelection(allocator, elements, node_id, null);
    }

    /// An empty selection selects the element inside with `tag=""`, if there is one (client-spec 3.4). This updates the
    /// nearest selection around `node_id`, or this node itself. `known_answer` says whether there is one, if that is known.
    fn updateEmptySelection(
        self: *MutableTree,
        allocator: Allocator,
        elements: ?*const ElementRegistry,
        node_id: types.NodeID,
        known_answer: ?bool,
    ) Allocator.Error!void {
        var id = node_id;
        const control = while (self.nodes.getPtr(id)) |node| {
            if (node.control_state == .selection) break node;
            id = node.parent_id orelse return;
        } else return;
        const spec = lookUp(elements, control.tag_name) orelse return;
        if (control.changed_by != .page or !control_values.hasEmptySelection(spec, control.attributes)) return;
        const has_tag = known_answer orelse for (control.child_ids.items) |child| {
            if (try self.hasEmptyTag(allocator, child)) break true;
        } else false;
        if (has_tag == (control.control_state.selection.len > 0)) return;
        try self.keepSentControlState(allocator, control);
        control.takeControlState(allocator, .{ .selection = try types.dupeStringSlice(allocator, if (has_tag) &.{""} else &.{}) }, .page);
    }

    /// Whether this element has `tag=""`, or one inside of it
    fn hasEmptyTag(self: *const MutableTree, allocator: Allocator, node_id: types.NodeID) Allocator.Error!bool {
        var stack: std.ArrayList(types.NodeID) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, node_id);
        while (stack.pop()) |id| {
            const node = self.nodes.getPtr(id) orelse continue;
            if (node.hasEmptyTag()) return true;
            // The rows of another control are not its own.
            if (node.control_state != .selection) try stack.appendSlice(allocator, node.child_ids.items);
        }
        return false;
    }

    /// How many control states `ops` can add to a commit at most.
    fn countControlsToAdd(self: *const MutableTree, allocator: Allocator, ops: []const types.RenderOp) Allocator.Error!usize {
        var ids: std.AutoHashMapUnmanaged(types.NodeID, void) = .empty;
        defer ids.deinit(allocator);
        var others: usize = 0;
        for (ops) |op| {
            const id = attributeNodeID(op) orelse {
                // It can be in a selection.
                others += @intFromBool(op == .insert_subtree or op == .remove_node);
                continue;
            };
            // A node that is missing can come with the same operations.
            if (self.nodes.get(id)) |node| if (node.control_state == .none) continue;
            try ids.put(allocator, id, {});
        }
        return ids.count() + others;
    }

    /// Encodes `commit` again with the states as the engine writes them, with a `set_control_state` for each control whose
    /// state the page has changed, and with `scrolls`. Returns null if there is nothing to add. The operations must be applied
    /// already.
    fn encodeWithControlStates(
        self: *MutableTree,
        allocator: Allocator,
        commit: *const types.RenderCommit,
        scrolls: []const types.RenderOp,
    ) Allocator.Error!?[]u8 {
        var ops: std.ArrayList(types.RenderOp) = .empty;
        // The states belong to the nodes.
        defer ops.deinit(allocator);
        for (commit.ops, 0..) |op, i| {
            if (op != .set_control_state) continue;
            const node = self.nodes.getPtr(op.set_control_state.node_id) orelse continue;
            if (node.control_state.eql(op.set_control_state.state)) continue;
            if (ops.items.len == 0) try ops.appendSlice(allocator, commit.ops);
            ops.items[i].set_control_state.state = node.control_state;
        }

        var done: std.AutoHashMapUnmanaged(types.NodeID, void) = .empty;
        defer done.deinit(allocator);
        for (self.touched_controls.items) |id| {
            const node = self.nodes.getPtr(id) orelse continue;
            const sent = node.sent_control_state orelse continue;
            if (sent.eql(node.control_state)) continue;
            if (done.count() == 0) {
                // These states come from the caller.
                for (commit.ops) |other| if (other == .set_control_state) {
                    try done.put(allocator, other.set_control_state.node_id, {});
                };
            }
            if ((try done.getOrPut(allocator, id)).found_existing) continue;
            if (ops.items.len == 0) try ops.appendSlice(allocator, commit.ops);
            try ops.append(allocator, .{ .set_control_state = .{ .node_id = id, .state = node.control_state } });
        }
        if (scrolls.len > 0 and @max(ops.items.len, commit.ops.len) + scrolls.len <= wire.MAX_COMMIT_OPS) {
            if (ops.items.len == 0) try ops.appendSlice(allocator, commit.ops);
            try ops.appendSlice(allocator, scrolls);
        }
        if (ops.items.len == 0) return null;

        var full = commit.*;
        full.ops = ops.items;
        return try encodeRenderCommit(allocator, &full);
    }

    pub fn forgetSentControlStates(self: *MutableTree, allocator: Allocator) void {
        for (self.touched_controls.items) |id| {
            if (self.nodes.getPtr(id)) |node| node.forgetSentControlState(allocator);
        }
        self.touched_controls.clearRetainingCapacity();
    }

    pub fn setHoverState(self: *MutableTree, node_id: types.NodeID, is_hovering: bool) bool {
        const node = self.nodes.getPtr(node_id) orelse return false;
        const was_hovering = (node.interaction_states & types.InteractionStates.hover) != 0;
        if (was_hovering == is_hovering) return false;
        if (is_hovering) {
            node.interaction_states |= types.InteractionStates.hover;
        } else {
            node.interaction_states &= ~types.InteractionStates.hover;
        }
        return true;
    }

    /// Nothing in a `<template>` is part of the page yet.
    fn isInTemplate(self: *const MutableTree, node_id: types.NodeID) bool {
        var id = node_id;
        while (self.nodes.getPtr(id)) |node| {
            if (node.kind == .template) return true;
            id = node.parent_id orelse return false;
        }
        return false;
    }

    fn forgetStates(self: *MutableTree, states: u32) void {
        var it = self.nodes.valueIterator();
        while (it.next()) |node| node.interaction_states &= ~states;
    }

    /// Copies the styles of `root`, which has the same elements.
    fn takeStyles(self: *MutableTree, allocator: Allocator, root: *const types.SubtreeNode) Allocator.Error!void {
        var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, root);
        while (stack.pop()) |source| {
            for (source.children) |*child| try stack.append(allocator, child);
            const node = self.nodes.getPtr(source.id) orelse continue;
            const statements: ?[]const []const u8 = if (source.resolved_style_statements) |list| try types.dupeStringSlice(allocator, list) else null;
            if (node.resolved_style_statements) |old| types.freeStringSlice(allocator, old);
            node.resolved_style_statements = statements;
            node.prepared_modifiers = source.prepared_modifiers;
        }
    }

    pub fn setFocusTarget(self: *MutableTree, allocator: Allocator, target_id: ?types.NodeID) Allocator.Error!bool {
        const effective_target: ?types.NodeID = if (target_id) |tid|
            (if (self.nodes.contains(tid)) tid else null)
        else
            null;

        const changed: bool = blk: {
            if (effective_target) |et| {
                break :blk !(self.focused_node_ids.count() == 1 and self.focused_node_ids.contains(et));
            } else {
                break :blk self.focused_node_ids.count() > 0;
            }
        };

        var it = self.focused_node_ids.keyIterator();
        while (it.next()) |fid_ptr| {
            const fid = fid_ptr.*;
            if (effective_target == null or fid != effective_target.?) {
                if (self.nodes.getPtr(fid)) |n| {
                    n.interaction_states &= ~types.InteractionStates.focus;
                }
            }
        }
        self.focused_node_ids.clearRetainingCapacity();

        if (effective_target) |et| {
            if (self.nodes.getPtr(et)) |n| {
                n.interaction_states |= types.InteractionStates.focus;
            }
            try self.focused_node_ids.put(allocator, et, {});
        }
        return changed;
    }

    fn applyInsertSubtree(
        self: *MutableTree,
        allocator: Allocator,
        parent_id: types.NodeID,
        previous_sibling_id: ?types.NodeID,
        new_node: *const types.SubtreeNode,
    ) Allocator.Error!void {
        if (!self.nodes.contains(parent_id)) return;

        var subtree_ids: std.AutoHashMapUnmanaged(types.NodeID, void) = .empty;
        defer subtree_ids.deinit(allocator);
        if (!(try collectUniqueSubtreeIDs(allocator, new_node, &subtree_ids))) {
            return;
        }

        var existing_conflicts: std.ArrayList(types.NodeID) = .empty;
        defer existing_conflicts.deinit(allocator);
        var sid_it = subtree_ids.keyIterator();
        while (sid_it.next()) |id_ptr| {
            if (self.nodes.contains(id_ptr.*)) {
                try existing_conflicts.append(allocator, id_ptr.*);
            }
        }

        if (existing_conflicts.items.len > 0) {
            // Walk ancestors with Floyd cycle detection + hop bound (`<= nodes.count()`).
            var ancestor: ?types.NodeID = parent_id;
            var slow_ancestor: ?types.NodeID = parent_id;
            var advance_slow = false;
            var remaining_hops: usize = self.nodes.count();
            while (ancestor) |anc_id| {
                if (subtree_ids.contains(anc_id)) return;
                if (remaining_hops == 0) return;
                remaining_hops -= 1;
                ancestor = if (self.nodes.get(anc_id)) |n| n.parent_id else null;
                if (advance_slow) {
                    if (slow_ancestor) |slow_id| {
                        slow_ancestor = if (self.nodes.get(slow_id)) |n| n.parent_id else null;
                    }
                    if (ancestor != null and ancestor == slow_ancestor) return;
                }
                advance_slow = !advance_slow;
            }
        }

        // Resolve the surviving insertion anchor BEFORE evicting conflicting live nodes.
        const insert_position: InsertPosition = blk: {
            if (previous_sibling_id) |prev_id| {
                const parent_children = self.nodes.get(parent_id).?.child_ids.items;
                var found_idx: ?usize = null;
                for (parent_children, 0..) |cid, idx| {
                    if (cid == prev_id) {
                        found_idx = idx;
                        break;
                    }
                }
                if (found_idx) |sib_idx| {
                    var idx: isize = @intCast(sib_idx);
                    while (idx >= 0) : (idx -= 1) {
                        const candidate = parent_children[@intCast(idx)];
                        if (!subtree_ids.contains(candidate)) {
                            break :blk .{ .after_sibling = candidate };
                        }
                    }
                    break :blk .prepend;
                } else {
                    break :blk .append;
                }
            } else {
                break :blk .prepend;
            }
        };

        for (existing_conflicts.items) |conflict_id| {
            self.detachAndEvict(allocator, conflict_id);
        }

        if (!self.nodes.contains(parent_id)) return;

        try self.insertSubtreeNodes(allocator, new_node, parent_id);
        const parent = self.nodes.getPtr(parent_id).?;
        switch (insert_position) {
            .prepend => try parent.child_ids.insert(allocator, 0, new_node.id),
            .after_sibling => |anchor_id| try parent.insertChildAfter(allocator, new_node.id, anchor_id),
            .append => try parent.child_ids.append(allocator, new_node.id),
        }
    }

    fn insertSubtreeNodes(
        self: *MutableTree,
        allocator: Allocator,
        subtree: *const types.SubtreeNode,
        parent_id: ?types.NodeID,
    ) Allocator.Error!void {
        const Item = struct {
            node: *const types.SubtreeNode,
            parent: ?types.NodeID,
        };
        var stack: std.ArrayList(Item) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, .{ .node = subtree, .parent = parent_id });

        while (stack.items.len > 0) {
            const cur = stack.pop().?;
            const src = cur.node;

            var mnode = MutableNode{
                .id = src.id,
                .parent_id = cur.parent,
                .kind = src.kind,
                .interaction_states = src.interaction_states,
                .prepared_modifiers = src.prepared_modifiers,
                .came_at = self.clock.now,
            };
            errdefer mnode.deinit(allocator);

            mnode.tag_name = try dupeOwnedStr(allocator, src.tag_name);
            mnode.text_value = try dupeOwnedStr(allocator, src.text_value);
            mnode.control_state = try src.control_state.clone(allocator);
            if (src.resolved_style_statements) |stmts| {
                mnode.resolved_style_statements = try types.dupeStringSlice(allocator, stmts);
            }
            if (src.attributes.len > 0) {
                try mnode.attributes.ensureTotalCapacity(allocator, src.attributes.len);
                for (src.attributes) |kv| {
                    const owned_val = try dupeOwnedStr(allocator, kv.value);
                    errdefer freeOwnedStr(allocator, owned_val);
                    if (mnode.attributes.getPtr(kv.key)) |existing_v| {
                        freeOwnedStr(allocator, existing_v.*);
                        existing_v.* = owned_val;
                    } else {
                        const owned_key = try dupeOwnedStr(allocator, kv.key);
                        errdefer freeOwnedStr(allocator, owned_key);
                        try mnode.attributes.put(allocator, owned_key, owned_val);
                    }
                }
            }
            if (src.children.len > 0) {
                try mnode.child_ids.ensureTotalCapacity(allocator, src.children.len);
                for (src.children) |*child| {
                    mnode.child_ids.appendAssumeCapacity(child.id);
                }
            }

            if ((src.interaction_states & types.InteractionStates.focus) != 0) {
                try self.focused_node_ids.put(allocator, src.id, {});
            }

            try stack.ensureUnusedCapacity(allocator, src.children.len);
            const gop = try self.nodes.getOrPut(allocator, src.id);
            if (gop.found_existing) {
                gop.value_ptr.deinit(allocator);
            }
            // Now the tree frees it, so nothing may fail any more.
            gop.value_ptr.* = mnode;

            var i = src.children.len;
            while (i > 0) {
                i -= 1;
                stack.appendAssumeCapacity(.{ .node = &src.children[i], .parent = src.id });
            }
        }
    }

    fn detachAndEvict(self: *MutableTree, allocator: Allocator, node_id: types.NodeID) void {
        const existing = self.nodes.get(node_id) orelse return;
        if (existing.parent_id) |pid| {
            if (self.nodes.getPtr(pid)) |parent| {
                parent.removeChildId(node_id);
            }
        } else if (self.root_id != null and self.root_id.? == node_id) {
            self.root_id = null;
        }

        var stack: std.ArrayList(types.NodeID) = .empty;
        defer stack.deinit(allocator);
        stack.append(allocator, node_id) catch {
            // Best-effort single removal on OOM.
            if (self.nodes.fetchRemove(node_id)) |kv| {
                self.dispose(allocator, kv.value);
                _ = self.focused_node_ids.remove(node_id);
            }
            return;
        };

        while (stack.items.len > 0) {
            const cur_id = stack.pop().?;
            const kv = self.nodes.fetchRemove(cur_id) orelse continue;
            _ = self.focused_node_ids.remove(cur_id);
            for (kv.value.child_ids.items) |cid| {
                stack.append(allocator, cid) catch {};
            }
            self.dispose(allocator, kv.value);
        }
    }

    /// Iteratively materializes the live tree into an owned `types.SubtreeNode` (zero recursion).
    pub fn materialize(self: *const MutableTree, allocator: Allocator) Allocator.Error!?types.SubtreeNode {
        const rid = self.root_id orelse return null;
        if (!self.nodes.contains(rid)) return null;

        const Frame = struct {
            id: types.NodeID,
            child_count: isize, // -1 = unexpanded, >= 0 = ready to build with N children
        };

        var visited: std.AutoHashMapUnmanaged(types.NodeID, void) = .empty;
        defer visited.deinit(allocator);
        try visited.ensureTotalCapacity(allocator, @intCast(self.nodes.count()));
        try visited.put(allocator, rid, {});

        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, .{ .id = rid, .child_count = -1 });

        var results: std.ArrayList(types.SubtreeNode) = .empty;
        defer results.deinit(allocator);
        errdefer {
            for (results.items) |*n| n.deinit(allocator);
        }

        var valid_children: std.ArrayList(types.NodeID) = .empty;
        defer valid_children.deinit(allocator);

        while (stack.items.len > 0) {
            const frame = stack.pop().?;
            const entry = self.nodes.getPtr(frame.id) orelse continue;

            if (frame.child_count < 0) {
                valid_children.clearRetainingCapacity();
                for (entry.child_ids.items) |cid| {
                    if (!self.nodes.contains(cid)) continue;
                    const gop = try visited.getOrPut(allocator, cid);
                    if (!gop.found_existing) {
                        try valid_children.append(allocator, cid);
                    }
                }
                try stack.append(allocator, .{ .id = frame.id, .child_count = @intCast(valid_children.items.len) });
                var i = valid_children.items.len;
                while (i > 0) {
                    i -= 1;
                    try stack.append(allocator, .{ .id = valid_children.items[i], .child_count = -1 });
                }
            } else {
                const count: usize = @intCast(frame.child_count);
                var children: []types.SubtreeNode = &.{};
                if (count > 0) {
                    children = try allocator.alloc(types.SubtreeNode, count);
                    const start = results.items.len - count;
                    @memcpy(children, results.items[start..]);
                    results.shrinkRetainingCapacity(start);
                }
                errdefer {
                    for (children) |*c| c.deinit(allocator);
                    if (children.len > 0) allocator.free(children);
                }

                const tag = if (entry.tag_name.len > 0) try allocator.dupe(u8, entry.tag_name) else "";
                errdefer if (tag.len > 0) allocator.free(tag);
                const text = if (entry.text_value.len > 0) try allocator.dupe(u8, entry.text_value) else "";
                errdefer if (text.len > 0) allocator.free(text);

                var attrs: []types.KeyValue = &.{};
                if (entry.attributes.count() > 0) {
                    attrs = try allocator.alloc(types.KeyValue, entry.attributes.count());
                    var built: usize = 0;
                    errdefer {
                        for (attrs[0..built]) |kv| {
                            allocator.free(kv.key);
                            allocator.free(kv.value);
                        }
                        allocator.free(attrs);
                    }
                    var ait = entry.attributes.iterator();
                    while (ait.next()) |kv| {
                        const k = try allocator.dupe(u8, kv.key_ptr.*);
                        errdefer allocator.free(k);
                        const v = try allocator.dupe(u8, kv.value_ptr.*);
                        attrs[built] = .{ .key = k, .value = v };
                        built += 1;
                    }
                }
                errdefer types.freeKVSlice(allocator, attrs);

                const cs = try entry.control_state.clone(allocator);
                errdefer cs.deinit(allocator);

                const stmts: ?[]const []const u8 = if (entry.resolved_style_statements) |s|
                    try types.dupeStringSlice(allocator, s)
                else
                    null;
                errdefer if (stmts) |s| types.freeStringSlice(allocator, s);

                try results.append(allocator, .{
                    .id = entry.id,
                    .kind = entry.kind,
                    .tag_name = tag,
                    .text_value = text,
                    .attributes = attrs,
                    .control_state = cs,
                    .interaction_states = entry.interaction_states,
                    .resolved_style_statements = stmts,
                    .prepared_modifiers = entry.prepared_modifiers,
                    .marks = .{
                        .is_typed = entry.is_typed,
                        .has_user_validity = entry.has_user_validity,
                        .has_custom_error = if (entry.extras) |extras| extras.errorMessage().len > 0 else false,
                        .has_files = if (entry.extras) |extras| extras.files.len > 0 else false,
                        .is_target = entry.id == self.target_id,
                    },
                    .children = children,
                });
            }
        }

        if (results.items.len == 0) return null;
        return results.pop().?;
    }

    fn snapshotStyles(self: *const MutableTree, allocator: Allocator) Allocator.Error!std.AutoHashMapUnmanaged(types.NodeID, SentStyles) {
        var map: std.AutoHashMapUnmanaged(types.NodeID, SentStyles) = .empty;
        errdefer freeStyleSnapshot(allocator, &map);
        try map.ensureTotalCapacity(allocator, @intCast(self.nodes.count()));
        var it = self.nodes.iterator();
        while (it.next()) |e| {
            const cloned: ?[]const []const u8 = if (e.value_ptr.resolved_style_statements) |s|
                try types.dupeStringSlice(allocator, s)
            else
                null;
            map.putAssumeCapacity(e.key_ptr.*, .{ .statements = cloned, .prepared_modifiers = e.value_ptr.prepared_modifiers });
        }
        return map;
    }
};

// ============================================================================
// History, Route, Stylesheet & Recording Structs
// ============================================================================

pub const HistoryEntry = struct {
    /// Tells it from all others, as long as it exists
    id: u64 = 0,
    /// As the client knows it
    url: []u8,
    request: *Request,
    /// The source of the page, as from a cache. It is empty for the answer to a form, which is in no cache, for an address that a script
    /// has given to the page, and after a restart.
    vml: []u8,
    key: []u8,
    title: ?[]u8 = null,
    /// What a script has given to `pushState()` or `replaceState()`, as JSON
    state: ?[]u8 = null,
    presentation_hint: types.PresentationHint = .none,
    /// Which page it shows. Several entries can show the same one.
    page_number: u64 = 0,
    /// Where its scroll views were when the user has left it.
    scrolls: []scroll_positions.SavedScroll = &.{},
    /// What the user has changed on the page, once the engine does not have it any more
    values: ?*KeptValues = null,
    /// Whether the engine brings them back there, or a script does (`history.scrollRestoration`).
    scroll_restoration: ScrollRestoration = .auto,
    /// The user has gone back from it, and no stack shows it any more.
    is_left: bool = false,
    /// The number of the last step for which the client has named it (`leaving.Step`)
    named_for: u64 = 0,

    /// The entry of a new page. It gets its key later.
    pub fn init(
        allocator: Allocator,
        document: *const DocumentInfo,
        request: *Request,
        vml: []const u8,
        presentation_hint: types.PresentationHint,
    ) Allocator.Error!HistoryEntry {
        var entry = HistoryEntry{ .url = "", .request = request.retain(), .vml = "", .key = "", .presentation_hint = presentation_hint };
        errdefer entry.deinit(allocator);
        entry.url = try dupeOwnedStr(allocator, document.url);
        if (request.content.method == .get) entry.vml = try dupeOwnedStr(allocator, vml);
        entry.title = if (document.title) |title| try dupeOwnedStr(allocator, title) else null;
        return entry;
    }

    pub fn deinit(self: *HistoryEntry, allocator: Allocator) void {
        freeOwnedStr(allocator, self.url);
        self.request.release();
        freeOwnedStr(allocator, self.vml);
        freeOwnedStr(allocator, self.key);
        if (self.title) |t| freeOwnedStr(allocator, t);
        if (self.state) |state| allocator.free(state);
        scroll_positions.freeSaved(allocator, self.scrolls);
        self.keepValues(null);
        self.url = "";
        self.vml = "";
        self.key = "";
        self.title = null;
        self.state = null;
        self.scrolls = &.{};
    }

    pub fn keepValues(self: *HistoryEntry, values: ?*KeptValues) void {
        if (self.values) |old| old.release();
        self.values = if (values) |known| known.retain() else null;
    }

    fn clone(self: *const HistoryEntry, allocator: Allocator) Allocator.Error!HistoryEntry {
        const u = try dupeOwnedStr(allocator, self.url);
        errdefer freeOwnedStr(allocator, u);
        const v = try dupeOwnedStr(allocator, self.vml);
        errdefer freeOwnedStr(allocator, v);
        const k = try dupeOwnedStr(allocator, self.key);
        errdefer freeOwnedStr(allocator, k);
        const t: ?[]u8 = if (self.title) |tt| try dupeOwnedStr(allocator, tt) else null;
        errdefer if (t) |tt| freeOwnedStr(allocator, tt);
        const state = if (self.state) |known| try allocator.dupe(u8, known) else null;
        errdefer if (state) |copy| allocator.free(copy);
        const scrolls = try scroll_positions.cloneSaved(allocator, self.scrolls);
        return .{
            .id = self.id,
            .url = u,
            .request = self.request.retain(),
            .vml = v,
            .key = k,
            .title = t,
            .state = state,
            .presentation_hint = self.presentation_hint,
            .page_number = self.page_number,
            .scrolls = scrolls,
            .values = if (self.values) |values| values.retain() else null,
            .scroll_restoration = self.scroll_restoration,
        };
    }
};

pub const ScrollRestoration = enum { auto, manual };

/// Whether the engine can ask the user before it sends a form a second time
pub const Consent = enum { ask, given, never_ask };

/// Who has begun a navigation: the client, or a script or a form of the page
pub const Cause = struct {
    is_from_page: bool = false,
    /// The number of the tap, if the page has begun it right after one
    tap: ?u64 = null,
    /// The user has pressed "Retry". That counts like a tap on the page, but no script can use it.
    is_retry_of_user: bool = false,
    /// The link that has been clicked, or the button that has sent the form
    source: ?types.NodeID = null,
    /// How the client shows a new entry, if the link or the app says so. Null for a script. Then a link can still wait for this entry.
    hint: ?types.PresentationHint = null,
    /// When it has begun on the page (`Transitions.now`). Null if that is right now, or if the client has begun it.
    moment: ?u64 = null,

    /// Neither a script nor a tap on the page has begun it.
    pub fn isFromClient(self: Cause) bool {
        return !self.is_from_page and self.tap == null;
    }
};

pub const HistoryMode = union(enum) {
    push: struct { navigation: u64, source: ?types.NodeID = null },
    /// A test has given the page, so nothing has been loaded.
    push_or_hint,
    reload_current: struct { navigation: u64 },
    traverse: struct {
        step: leaving.Step,
        navigation: u64,
        scrolls: []const scroll_positions.SavedScroll,
        values: ?*KeptValues,
    },

    pub const Change = enum { push, replace, pop_to_root, reload, traverse };

    /// The number of the navigation that has led to the page
    pub fn navigation(self: HistoryMode) ?u64 {
        return switch (self) {
            .push_or_hint => null,
            inline else => |mode| mode.navigation,
        };
    }

    /// For a page that waits before it is shown
    pub fn clone(self: HistoryMode, allocator: Allocator) Allocator.Error!HistoryMode {
        var copy = self;
        if (self != .traverse) return copy;
        copy.traverse.scrolls = try scroll_positions.cloneSaved(allocator, self.traverse.scrolls);
        if (self.traverse.values) |values| _ = values.retain();
        return copy;
    }

    /// Only for a copy
    pub fn deinit(self: *HistoryMode, allocator: Allocator) void {
        if (self.* != .traverse) return;
        scroll_positions.freeSaved(allocator, @constCast(self.traverse.scrolls));
        if (self.traverse.values) |values| values.release();
    }

    /// What a new page does with the history. `has_page` says whether there is one already.
    pub fn changeWith(self: HistoryMode, hint: types.PresentationHint, has_page: bool) Change {
        return switch (self) {
            .push, .push_or_hint => switch (hint) {
                .replace => if (has_page) .replace else .push,
                .pop_to_root => .pop_to_root,
                else => .push,
            },
            .reload_current => .reload,
            .traverse => .traverse,
        };
    }
};

const RouteFailureSpec = struct {
    status_code: ?i32,
    message: []u8,
    is_offline: bool,

    fn deinit(self: *RouteFailureSpec, allocator: Allocator) void {
        freeOwnedStr(allocator, self.message);
        self.message = "";
    }

    fn clone(self: *const RouteFailureSpec, allocator: Allocator) Allocator.Error!RouteFailureSpec {
        return .{
            .status_code = self.status_code,
            .message = try dupeOwnedStr(allocator, self.message),
            .is_offline = self.is_offline,
        };
    }
};

const RegisteredStylesheet = struct {
    body: []u8,
    content_type: []u8,

    fn deinit(self: *RegisteredStylesheet, allocator: Allocator) void {
        freeOwnedStr(allocator, self.body);
        freeOwnedStr(allocator, self.content_type);
        self.body = "";
        self.content_type = "";
    }

    fn clone(self: *const RegisteredStylesheet, allocator: Allocator) Allocator.Error!RegisteredStylesheet {
        const b = try dupeOwnedStr(allocator, self.body);
        errdefer freeOwnedStr(allocator, b);
        const ct = try dupeOwnedStr(allocator, self.content_type);
        return .{ .body = b, .content_type = ct };
    }
};

const StylesheetFailureSpec = struct {
    status_code: ?i32,
    message: []u8,

    fn deinit(self: *StylesheetFailureSpec, allocator: Allocator) void {
        freeOwnedStr(allocator, self.message);
        self.message = "";
    }

    fn clone(self: *const StylesheetFailureSpec, allocator: Allocator) Allocator.Error!StylesheetFailureSpec {
        return .{
            .status_code = self.status_code,
            .message = try dupeOwnedStr(allocator, self.message),
        };
    }
};

const StylesheetSnapshot = struct {
    is_offline: bool,
    static_sheets: std.StringHashMapUnmanaged(RegisteredStylesheet) = .empty,
    offline_sheets: std.StringHashMapUnmanaged(RegisteredStylesheet) = .empty,
    failing_sheets: std.StringHashMapUnmanaged(StylesheetFailureSpec) = .empty,

    fn deinit(self: *StylesheetSnapshot, allocator: Allocator) void {
        freeStringMap(RegisteredStylesheet, allocator, &self.static_sheets);
        freeStringMap(RegisteredStylesheet, allocator, &self.offline_sheets);
        freeStringMap(StylesheetFailureSpec, allocator, &self.failing_sheets);
    }

    const LookupResult = union(enum) {
        loaded: RegisteredStylesheet,
        failed: struct { status_code: ?i32, message: []const u8 },
        offline_miss,
        unregistered,
    };

    fn lookup(self: *const StylesheetSnapshot, keys: []const []const u8) LookupResult {
        if (self.is_offline) {
            for (keys) |k| {
                if (self.offline_sheets.get(k)) |sheet| return .{ .loaded = sheet };
            }
            return .offline_miss;
        }
        for (keys) |k| {
            if (self.failing_sheets.get(k)) |f| {
                return .{ .failed = .{ .status_code = f.status_code, .message = f.message } };
            }
            if (self.static_sheets.get(k)) |sheet| return .{ .loaded = sheet };
        }
        for (keys) |k| {
            if (self.offline_sheets.get(k)) |sheet| return .{ .loaded = sheet };
        }
        return .unregistered;
    }
};

const RecordedInput = struct {
    tab_id: types.TabID,
    event: types.InputEvent,

    fn deinit(self: *RecordedInput, allocator: Allocator) void {
        self.event.deinit(allocator);
    }
};

/// Bounded O(1) FIFO ring buffer for `recorded_inputs` (capped at `MAX_RECORDED_INPUTS` = 4,096).
const BoundedInputRing = struct {
    storage: []?RecordedInput = &.{},
    head: usize = 0,
    count: usize = 0,

    fn deinit(self: *BoundedInputRing, allocator: Allocator) void {
        if (self.storage.len == 0) return;
        for (0..self.count) |i| {
            const idx = (self.head + i) % self.storage.len;
            if (self.storage[idx]) |*item| {
                item.deinit(allocator);
                self.storage[idx] = null;
            }
        }
        allocator.free(self.storage);
        self.* = .{};
    }

    fn len(self: *const BoundedInputRing) usize {
        return self.count;
    }

    fn getPtr(self: *BoundedInputRing, offset: usize) *RecordedInput {
        const idx = (self.head + offset) % self.storage.len;
        return &(self.storage[idx].?);
    }

    fn push(self: *BoundedInputRing, allocator: Allocator, item: RecordedInput) Allocator.Error!void {
        if (self.count == MAX_RECORDED_INPUTS) {
            // Ring is at max cap: evict oldest entry in O(1).
            if (self.storage[self.head]) |*old| {
                old.deinit(allocator);
            }
            self.storage[self.head] = item;
            self.head = (self.head + 1) % self.storage.len;
            return;
        }
        if (self.count == self.storage.len) {
            const next_cap: usize = if (self.storage.len == 0)
                16
            else
                @min(self.storage.len * 2, MAX_RECORDED_INPUTS);
            const next = try allocator.alloc(?RecordedInput, next_cap);
            @memset(next, null);
            for (0..self.count) |i| {
                const src = (self.head + i) % self.storage.len;
                next[i] = self.storage[src];
                self.storage[src] = null;
            }
            if (self.storage.len > 0) allocator.free(self.storage);
            self.storage = next;
            self.head = 0;
        }
        const tail = (self.head + self.count) % self.storage.len;
        self.storage[tail] = item;
        self.count += 1;
    }
};

const RecordedNavAction = union(enum(u8)) {
    navigate: struct { url: []u8, hint: types.PresentationHint } = 0,
    reload = 1,
    go_history: i64 = 2,
    /// Whether the user has asked for it
    retry: bool = 3,
    /// Whether a page can ask first
    close_tab: bool = 4,
    return_to_entry: struct { key: []const u8, url: []const u8, left: []const []const u8 } = 5,
    forget_entry: []u8 = 6,
    stop = 7,
    restore: struct { saved: []const u8, key: []const u8 } = 8,

    fn deinit(self: *RecordedNavAction, allocator: Allocator) void {
        switch (self.*) {
            .navigate => |address| freeOwnedStr(allocator, address.url),
            .forget_entry => |key| freeOwnedStr(allocator, key),
            .return_to_entry => |entry| {
                freeOwnedStr(allocator, entry.key);
                freeOwnedStr(allocator, entry.url);
                types.freeStringSlice(allocator, entry.left);
            },
            .restore => |tab| for ([_][]const u8{ tab.saved, tab.key }) |bytes| allocator.free(bytes),
            .reload, .go_history, .retry, .close_tab, .stop => {},
        }
    }
};

const RecordedNavigation = struct {
    tab_id: types.TabID,
    action: RecordedNavAction,

    fn deinit(self: *RecordedNavigation, allocator: Allocator) void {
        self.action.deinit(allocator);
    }
};

const RecordedDialog = struct {
    request_id: u64,
    response: types.DialogResponse,

    fn deinit(self: *RecordedDialog, allocator: Allocator) void {
        self.response.deinit(allocator);
    }
};

/// What `reset_document` says about a page, besides its nodes.
const DocumentInfo = struct {
    url: []const u8 = "",
    title: ?[]const u8 = null,
    is_from_cache: bool = false,
    clears_saved_templates: bool = false,
    templates: []types.LifecycleTemplate = &.{},

    /// Copies what the last `reset_document` of `ops` says, or returns null if there is none.
    fn ofLastReset(allocator: Allocator, ops: []const types.RenderOp) Allocator.Error!?DocumentInfo {
        var i = ops.len;
        while (i > 0) {
            i -= 1;
            if (ops[i] != .reset_document) continue;
            const document = &ops[i].reset_document;
            const info = DocumentInfo{
                .url = document.url,
                .title = document.title,
                .is_from_cache = document.is_from_cache,
                .clears_saved_templates = document.clears_saved_templates,
                .templates = document.templates,
            };
            return try info.clone(allocator);
        }
        return null;
    }

    fn withRoot(self: *const DocumentInfo, root: types.SubtreeNode) types.Document {
        return .{
            .url = self.url,
            .title = self.title,
            .is_from_cache = self.is_from_cache,
            .clears_saved_templates = self.clears_saved_templates,
            .templates = self.templates,
            .root = root,
        };
    }

    fn clone(self: *const DocumentInfo, allocator: Allocator) Allocator.Error!DocumentInfo {
        const url = try dupeOwnedStr(allocator, self.url);
        errdefer freeOwnedStr(allocator, url);
        const title: ?[]u8 = if (self.title) |t| try dupeOwnedStr(allocator, t) else null;
        errdefer if (title) |t| freeOwnedStr(allocator, t);
        return .{
            .url = url,
            .title = title,
            .is_from_cache = self.is_from_cache,
            .clears_saved_templates = self.clears_saved_templates,
            .templates = try types.dupeLifecycleTemplates(allocator, self.templates),
        };
    }

    fn deinit(self: *DocumentInfo, allocator: Allocator) void {
        freeOwnedStr(allocator, self.url);
        if (self.title) |t| freeOwnedStr(allocator, t);
        types.freeLifecycleTemplates(allocator, self.templates);
        self.* = .{};
    }
};

const RecordedProfile = struct {
    tab_id: types.TabID,
    profile: types.ClientProfile,

    fn deinit(self: *RecordedProfile, allocator: Allocator) void {
        self.profile.deinit(allocator);
    }
};

const NodeIDScan = struct {
    max_finite_id: ?types.NodeID = null,
    saw_max_value: bool = false,
};

/// The `<vml>` element around the `<body>` of a page. It never changes, so everybody shares one.
const PageShell = struct {
    refcount: std.atomic.Value(usize) = .init(1),
    vml: types.SubtreeNode,

    fn retain(self: *PageShell) void {
        _ = self.refcount.fetchAdd(1, .monotonic);
    }

    fn release(self: *PageShell, allocator: Allocator) void {
        if (self.refcount.fetchSub(1, .acq_rel) != 1) return;
        self.vml.deinit(allocator);
        allocator.destroy(self);
    }
};

/// Something that the client has to answer
pub const PendingRequest = struct { kind: types.RequestKind, id: u64 };

/// Everything that belongs to one page.
pub const Page = struct {
    /// The entries of the history with this number show it.
    number: u64 = 0,
    /// What a script does when it hears `beforeunload`. Null if no script listens.
    unload_listener: ?leaving.Listener = null,
    /// The page has not heard `load` yet, or a script is still busy with it.
    is_loading: bool = false,
    /// The user has tapped, typed or pressed a key here.
    is_touched: bool = false,
    /// The page has cancelled `beforeunload` the last time.
    has_cancelled: bool = false,
    /// The user has chosen to stay, and has done nothing on the page since then.
    has_refused: bool = false,
    /// From now on, `autofocus` does nothing here.
    is_autofocus_over: bool = false,
    tree: MutableTree = .{},
    document: DocumentInfo = .{},
    is_vss_active: bool = false,
    vss_uses_empty_pseudo: bool = false,
    /// A rule depends on whether a value is right.
    vss_uses_validity: bool = false,
    /// What the client knows about the page. It starts with false after every `reset_document`.
    is_hover_wanted: bool = false,
    /// True if the page was loaded without a network. Its stylesheets keep coming from there.
    vss_loaded_offline: bool = false,
    stylesheets: []types.StylesheetElement = &.{},
    shell: ?*PageShell = null,
    /// The fonts of the stylesheets that the client knows, as hashes.
    emitted_font_faces: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// The font of each `<FontFace>`, as the client knows it.
    fonts: std.AutoArrayHashMapUnmanaged(types.NodeID, ElementFont) = .empty,
    /// The values that the engine could not read, so that it reports each one once.
    wrong_values: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// The same for the problems with its styles
    style_messages: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// The scroll views that still have to go back to where they were.
    scrolls: scroll_positions.Restoration = .{},
    /// What the page came from, with the parts of its address that the client must not see. Null if a test has given it.
    request: ?*Request = null,
    /// The controls that the client has been told about as wrong. The user can still see the message for one of them.
    reported_controls: std.ArrayList(types.NodeID) = .empty,
    /// The dialogs and calls that wait for an answer
    pending_requests: std.AutoArrayHashMapUnmanaged(PendingRequest, void) = .empty,
    /// The answers to its calls that have come while another page covers it
    waiting_answers: std.ArrayList(CallAnswer) = .empty,
    /// What the user has pressed here, if a script is not done with that yet
    clicks: std.ArrayList(types.NodeID) = .empty,
    /// Where the user has pulled the page down, until its scripts are done with that
    refreshes: Refreshes = .{},
    /// The user has tapped a link, and a script of the page has stopped that. So it makes the entry itself, now or later.
    awaited: ?links.Awaited = null,
    /// What a script says about the entries that it makes
    transitions: Transitions = .{},
    /// What the console knows of the files that the page may not load (`resources.check`), as hashes
    refusals: std.AutoHashMapUnmanaged(u64, void) = .empty,

    const CallAnswer = struct { call_id: u64, response_wire: []u8 };

    /// The whole address of the page
    pub fn address(self: *const Page) []const u8 {
        return if (self.request) |request| request.content.url else self.document.url;
    }

    /// False until the tab has shown its first page
    pub fn isThere(self: *const Page) bool {
        return self.tree.root_id != null;
    }

    /// Also for a font in the `<head>`
    pub fn hasElement(self: *const Page, node_id: types.NodeID) bool {
        return self.tree.nodes.contains(node_id) or self.fonts.contains(node_id);
    }

    /// Takes over `awaited`. Only the last link counts.
    pub fn awaitEntry(self: *Page, allocator: Allocator, awaited: ?links.Awaited) void {
        if (self.awaited) |old| old.deinit(allocator);
        self.awaited = awaited;
    }

    /// A script can have given another address to each entry of a page.
    fn takeAddress(self: *Page, allocator: Allocator, entry: *const HistoryEntry) Allocator.Error!void {
        const url = try dupeOwnedStr(allocator, entry.url);
        freeOwnedStr(allocator, self.document.url);
        self.document.url = url;
        if (self.request) |old| old.release();
        self.request = entry.request.retain();
    }

    pub fn deinit(self: *Page, allocator: Allocator) void {
        if (self.request) |request| request.release();
        self.reported_controls.deinit(allocator);
        self.pending_requests.deinit(allocator);
        for (self.waiting_answers.items) |answer| allocator.free(answer.response_wire);
        self.waiting_answers.deinit(allocator);
        self.clicks.deinit(allocator);
        self.refreshes.deinit(allocator);
        self.awaitEntry(allocator, null);
        self.transitions.deinit(allocator);
        self.refusals.deinit(allocator);
        self.tree.deinit(allocator);
        self.document.deinit(allocator);
        self.clearEnvelopeMetadata(allocator);
        self.emitted_font_faces.deinit(allocator);
        for (self.fonts.values()) |*font| font.face.deinit(allocator);
        self.fonts.deinit(allocator);
        self.wrong_values.deinit(allocator);
        self.style_messages.deinit(allocator);
        self.scrolls.deinit(allocator);
        self.* = .{};
    }

    fn clearEnvelopeMetadata(self: *Page, allocator: Allocator) void {
        types.freeStylesheetElements(allocator, self.stylesheets);
        self.stylesheets = &.{};
        if (self.shell) |shell| shell.release(allocator);
        self.shell = null;
        // The fonts of the <head> go with the next commit.
        for (self.fonts.values()) |*font| font.is_in_head = false;
    }

    /// After a commit with a new page, nothing in the <head> of the old one counts any more. The client starts anew, too.
    fn forgetHead(self: *Page, allocator: Allocator) void {
        self.clearEnvelopeMetadata(allocator);
        self.emitted_font_faces.clearRetainingCapacity();
        self.is_hover_wanted = false;
    }

    /// A test has emitted a new page. It has no address but the one that it says.
    fn becomeAnother(self: *Page, allocator: Allocator) void {
        self.forgetHead(allocator);
        self.wrong_values.clearRetainingCapacity();
        self.style_messages.clearRetainingCapacity();
        self.reported_controls.clearRetainingCapacity();
        if (self.request) |request| request.release();
        self.request = null;
        self.unload_listener = null;
        self.is_touched = false;
        self.has_cancelled = false;
        self.has_refused = false;
        self.is_autofocus_over = false;
        self.transitions.deinit(allocator);
        self.refusals.clearRetainingCapacity();
    }

    /// What goes into the console, or null if it is there already. The styles are resolved after each change, but nobody wants to read the
    /// same each time.
    fn newsOf(self: *Page, allocator: Allocator, message: []const u8) ?[]const u8 {
        const count = self.style_messages.count();
        if (count > MAX_STYLE_MESSAGES) return null;
        const known = self.style_messages.getOrPut(allocator, std.hash.Wyhash.hash(0, message)) catch return message;
        if (known.found_existing) return null;
        return if (count < MAX_STYLE_MESSAGES) message else "This page has more problems with its styles.";
    }

    /// Returns false if the client knows this font already.
    fn rememberFontFace(self: *Page, allocator: Allocator, ff: *const types.FontFacePayload) Allocator.Error!bool {
        const known = try self.emitted_font_faces.getOrPut(allocator, hashOfFontFace(ff));
        return !known.found_existing;
    }

    /// Keeps only `faces`, which are all that the stylesheets have now. A script can write a new rule again and again.
    /// Without memory, the old ones stay until the next change.
    fn forgetOldFontFaces(self: *Page, allocator: Allocator, faces: []const types.FontFacePayload) void {
        if (self.emitted_font_faces.count() <= faces.len) return;
        var left: @TypeOf(self.emitted_font_faces) = .empty;
        left.ensureTotalCapacity(allocator, @intCast(faces.len)) catch return;
        for (faces) |*face| {
            const hash = hashOfFontFace(face);
            if (self.emitted_font_faces.contains(hash)) left.putAssumeCapacity(hash, {});
        }
        self.emitted_font_faces.deinit(allocator);
        self.emitted_font_faces = left;
    }

    /// Takes over the fonts that the parser has found.
    fn takeFonts(self: *Page, allocator: Allocator, faces: *[]types.FontFacePayload) Allocator.Error!void {
        try self.fonts.ensureTotalCapacity(allocator, faces.len);
        for (faces.*) |face| {
            const node = self.tree.nodes.getPtr(face.node_id);
            self.fonts.putAssumeCapacity(face.node_id, .{
                .face = face,
                .written = if (node) |known| hashOfFont(known.attributes) else 0,
                .is_in_head = node == null,
            });
        }
        allocator.free(faces.*);
        faces.* = &.{};
    }

    /// Reads the font of an element after a commit. Returns null if the client knows it already.
    fn updateFont(self: *Page, allocator: Allocator, node: *const MutableNode) Allocator.Error!?*const types.FontFacePayload {
        const written = hashOfFont(node.attributes);
        const old = self.fonts.getPtr(node.id);
        if (if (old) |font| font.written == written else self.tree.isInTemplate(node.id)) return null;

        var face = try vml_parser.extractFontFace(allocator, node.id, node.attributes);
        errdefer face.deinit(allocator);
        try resolveFontAddress(allocator, &face, self.document.url);
        const font = try self.fonts.getOrPut(allocator, node.id);
        if (font.found_existing) font.value_ptr.face.deinit(allocator);
        font.value_ptr.* = .{ .face = face, .written = written, .is_in_head = false };
        return &font.value_ptr.face;
    }

    /// Without memory, they stay until the next commit.
    fn forgetFontsOfMissingElements(self: *Page, allocator: Allocator) void {
        const is_missing = for (self.fonts.keys(), self.fonts.values()) |id, *font| {
            if (!font.is_in_head and !self.tree.nodes.contains(id)) break true;
        } else false;
        if (!is_missing) return;
        var left: @TypeOf(self.fonts) = .empty;
        left.ensureTotalCapacity(allocator, self.fonts.count()) catch return;
        for (self.fonts.keys(), self.fonts.values()) |id, *font| {
            if (font.is_in_head or self.tree.nodes.contains(id)) left.putAssumeCapacity(id, font.*) else font.face.deinit(allocator);
        }
        self.fonts.deinit(allocator);
        self.fonts = left;
    }

    /// Adds a message for each value of a control that cannot be read and that the page has not reported yet.
    fn findWrongValues(
        self: *Page,
        allocator: Allocator,
        elements: ?*const ElementRegistry,
        node_id: types.NodeID,
        tag_name: []const u8,
        attrs: anytype,
        patterns: *Patterns,
        messages: *std.ArrayList(vss_parser.Diagnostic),
    ) Allocator.Error!void {
        const spec = lookUp(elements, tag_name) orelse return;
        var buffer: [control_values.MAX_WRONG_VALUES]control_values.WrongValue = undefined;
        for (try control_values.findWrongValues(allocator, spec, attrs, self.tree.clock, patterns, &buffer)) |wrong| {
            var hash = std.hash.Wyhash.init(@intFromEnum(wrong.problem));
            std.hash.autoHash(&hash, node_id);
            for ([_]types.KeyValue{ wrong.attribute, wrong.other orelse .{ .key = "", .value = "" } }) |attribute| {
                hash.update(attribute.key);
                hash.update("=");
                hash.update(attribute.value);
                hash.update("\x00");
            }
            const count = self.wrong_values.count();
            if (count > MAX_WRONG_VALUES or self.wrong_values.contains(hash.final())) continue;
            if (self.tree.isInTemplate(node_id)) return;

            try self.wrong_values.put(allocator, hash.final(), {});
            const message = if (count < MAX_WRONG_VALUES)
                try control_values.describe(allocator, spec, attrs, self.tree.clock, wrong)
            else
                try allocator.dupe(u8, "This page has more values that cannot be read.");
            errdefer allocator.free(message);
            try messages.append(allocator, .{ .severity = .warning, .message = message });
        }
    }

    /// The same for each element in `root`.
    fn findWrongValuesIn(
        self: *Page,
        allocator: Allocator,
        elements: ?*const ElementRegistry,
        root: *const types.SubtreeNode,
        messages: *std.ArrayList(vss_parser.Diagnostic),
    ) Allocator.Error!void {
        var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, root);
        var patterns = Patterns.init(allocator);
        defer patterns.deinit();
        while (stack.pop()) |node| {
            if (node.kind == .template) continue;
            try self.findWrongValues(allocator, elements, node.id, node.tag_name, vml_parser.Attributes{ .items = node.attributes }, &patterns, messages);
            var i = node.children.len;
            while (i > 0) {
                i -= 1;
                try stack.append(allocator, &node.children[i]);
            }
        }
    }
};

const ElementFont = struct {
    face: types.FontFacePayload,
    /// What the page has written into the attributes, as a hash
    written: u64,
    /// The client does not have this element, so nothing changes or removes it.
    is_in_head: bool,
};

fn hashOfFont(attributes: anytype) u64 {
    var hash = std.hash.Wyhash.init(0);
    for (vml_parser.font_attributes) |name| {
        const value = attributes.get(name) orelse continue;
        hash.update(name);
        hash.update("=");
        hash.update(value);
        hash.update("\x00");
    }
    return hash.final();
}

/// A page that waits in the history until the user comes back. Nothing in it changes.
pub const KeptPage = struct {
    page: Page,
    left_at_ns: u64,
    /// The entry at which it was. A page can have several.
    entry_id: u64,

    fn destroy(self: *KeptPage, allocator: Allocator) void {
        self.page.deinit(allocator);
        allocator.destroy(self);
    }
};

/// A navigation that has failed, so that `retry` can do it again.
const FailedNavigation = union(enum) {
    open: struct { request: *Request, presentation_hint: types.PresentationHint, source: ?types.NodeID = null },
    reload,
    traverse: leaving.Step,
    /// A form whose files could not be read, so nothing has been sent yet
    unsent: *Submission,

    pub fn deinit(self: *FailedNavigation) void {
        switch (self.*) {
            .open => |open| open.request.release(),
            .unsent => |submission| submission.destroy(),
            .reload, .traverse => {},
        }
    }
};

pub fn freeKeptPages(allocator: Allocator, pages: *std.ArrayList(*KeptPage)) void {
    for (pages.items) |kept| kept.destroy(allocator);
    pages.deinit(allocator);
}

pub const TabState = struct {
    next_sequence: u64 = 1,
    next_node_id: types.NodeID = 1,
    history: std.ArrayList(HistoryEntry) = .empty,
    /// What the history has lost, although a stack of the client still shows it (client-spec 9.1). No script knows of these.
    outside: std.ArrayList(HistoryEntry) = .empty,
    history_base_index: i64 = 0,
    current_index: i64 = -1,
    /// The page that the tab loads, or that is just coming back. Null if the tab stays where it is.
    navigation: ?navigations.Navigation = null,
    /// The number of the last one
    last_navigation: u64 = 0,
    /// The newest step that somebody asks for or carries out right now, and how many calls do that. Once all of them are over,
    /// `departure` or `navigation` has it, or it has ended.
    counted: ?struct { step: leaving.Step, calls: usize = 1 } = null,
    /// The number of the last step
    last_step: u64 = 0,
    /// The number of the newest one of the user that has got as far as the page in front
    taken_step: u64 = 0,
    page: Page,
    /// The pages that others cover, by their numbers
    kept_pages: std.AutoArrayHashMapUnmanaged(u64, *KeptPage) = .empty,
    /// Those that a step has taken from there to bring them back. Without the lock, it only changes their styles and the states of their
    /// elements, but neither the elements, what is typed in them nor what waits for an answer. Both have room for all of them, so that no
    /// page gets lost.
    taken_pages: std.AutoArrayHashMapUnmanaged(u64, *KeptPage) = .empty,
    last_page_number: u64 = 0,
    tree_version: u64 = 0,
    is_visible: bool = true,
    viewport: types.ViewportMetrics = .{},
    has_explicit_viewport: bool = false,
    css_env: types.CSSEnv = .{},
    initial_url: ?[]u8 = null,
    last_request_accept_header: ?[]u8 = null,
    profile: types.ClientProfile,
    profile_version: u64 = 0,
    vss_generation: u64 = 0,
    /// When the user has last tapped, typed or pressed a key. Null if that has never happened, or if it is used up.
    last_user_input_ns: ?u64 = null,
    /// How often that has happened, and the number of the last tap that is used up
    tap_count: u64 = 0,
    used_tap: u64 = 0,
    /// The files that the server is still sending
    files: std.ArrayList(*files.File) = .empty,
    /// The images, fonts, 3D models and videos that are on their way
    resources: std.ArrayList(*resources.Load) = .empty,
    /// The last navigation, if it has failed.
    failed: ?FailedNavigation = null,
    /// How many threads are in an event or in a script of the page. What the scripts have planned happens when the last one is done.
    running_tasks: usize = 0,
    /// What they have planned until then, at most one for each form
    planned: std.ArrayList(form_submission.Plan) = .empty,
    /// The form whose files the client is reading for the engine
    upload: ?*form_submission.Upload = null,
    /// What happens when the user agrees to send a form again
    question: ?Question = null,
    /// Something leads out of the page, but the page or the user still has to agree.
    departure: ?leaving.Departure = null,
    /// What the client knows about the pages that can ask (CRANE_EVENT_BEFOREUNLOAD)
    sent_entry_that_can_ask: i32 = -1,
    /// A script can close this tab with `window.close()`.
    is_script_closable: bool = false,
    /// Where the client reports the positions of this tab.
    geometry: ?*GeometrySnapshot = null,
    session_storage: SessionStorage = .{},

    const Question = struct {
        id: u64,
        about: union(enum) {
            reload: Cause,
            retry,
            traverse: leaving.Step,
            /// The number of a file that has broken off
            file: u64,
        },
    };

    fn deinit(self: *TabState, allocator: Allocator) void {
        self.forgetForms(allocator, false);
        if (self.departure) |*departure| departure.deinit(allocator);
        for (self.files.items) |file| file.destroy(allocator);
        self.files.deinit(allocator);
        for (self.resources.items) |load| load.destroy(allocator);
        self.resources.deinit(allocator);
        self.planned.deinit(allocator);
        for (self.allEntries()) |entries| for (entries) |*entry| entry.deinit(allocator);
        self.history.deinit(allocator);
        self.outside.deinit(allocator);
        for (self.kept_pages.values()) |kept| kept.destroy(allocator);
        self.kept_pages.deinit(allocator);
        self.taken_pages.deinit(allocator);
        self.page.deinit(allocator);
        if (self.initial_url) |u| freeOwnedStr(allocator, u);
        if (self.last_request_accept_header) |h| freeOwnedStr(allocator, h);
        self.profile.deinit(allocator);
        if (self.failed) |*failed| failed.deinit();
        navigations.arriveLocked(self);
        if (self.geometry) |geometry| geometry.release();
        self.session_storage.deinit(allocator);
    }

    /// Those in the history, and those outside of it
    pub fn allEntries(self: *const TabState) [2][]HistoryEntry {
        return .{ self.history.items, self.outside.items };
    }

    pub fn entryWithID(self: *const TabState, id: u64) ?*HistoryEntry {
        for (self.allEntries()) |entries| for (entries) |*entry| if (entry.id == id) return entry;
        return null;
    }

    fn entryWithKey(self: *const TabState, key: []const u8) ?*HistoryEntry {
        for (self.allEntries()) |entries| for (entries) |*entry| if (std.mem.eql(u8, entry.key, key)) return entry;
        return null;
    }

    /// Its place in the history. Null if it is outside.
    fn indexOf(self: *const TabState, id: u64) ?usize {
        return for (self.history.items, 0..) |*entry, i| {
            if (entry.id == id) break i;
        } else null;
    }

    /// The first entry in the history that shows this page, without those that the user has left
    pub fn firstEntryOf(self: *const TabState, page_number: u64) ?usize {
        return for (self.history.items, 0..) |*entry, i| {
            if (entry.page_number == page_number and !entry.is_left) break i;
        } else null;
    }

    /// The entry of the page in front, if it has one
    pub fn currentEntry(self: *const TabState) ?usize {
        return if (self.current_index >= 0 and self.current_index < self.history.items.len) @intCast(self.current_index) else null;
    }

    pub fn isInFront(self: *const TabState, entry: *const HistoryEntry) bool {
        return self.currentEntry() != null and entry.page_number == self.page.number;
    }

    /// The entry in front, also if its page still has to come. After a restart, a tab has a history before it has a page.
    pub fn entryInFront(self: *const TabState) ?usize {
        if (self.currentEntry()) |current| return current;
        const failed = if (self.failed) |known| if (known == .traverse) known.traverse.to else null else null;
        return self.indexOf(self.pendingEntry() orelse failed orelse return null);
    }

    /// How many entries there are with this page, also those that the user has left
    fn countEntriesOf(self: *const TabState, page_number: u64) usize {
        var count: usize = 0;
        for (self.allEntries()) |entries| for (entries) |*entry| {
            count += @intFromBool(entry.page_number == page_number);
        };
        return count;
    }

    /// Whether the engine still has a page that another one covers
    fn hasKept(self: *const TabState, page_number: u64) bool {
        return self.kept_pages.contains(page_number) or self.taken_pages.contains(page_number);
    }

    /// Whether the user can still come back to a page
    fn isShown(self: *const TabState, page_number: u64) bool {
        for (self.allEntries()) |entries| for (entries) |*entry| {
            if (entry.page_number == page_number and !entry.is_left) return true;
        };
        return false;
    }

    /// Whether the user would lose something of a covered page without a question
    pub fn canAsk(self: *const TabState, kept: *const KeptPage) bool {
        return kept.page.has_cancelled and kept.page.is_touched and self.isShown(kept.page.number);
    }

    /// One tap is only good for one file, one website or one window. Returns false if there has been one already.
    pub fn useUp(self: *TabState, tap: u64) bool {
        if (self.tap_count == tap) self.last_user_input_ns = null;
        defer self.used_tap = @max(self.used_tap, tap);
        return tap > self.used_tap;
    }

    /// The number of an entry for the client. It stays the same when the oldest entries go.
    pub fn clientIndex(self: *const TabState, entry: usize) i32 {
        return @intCast(std.math.clamp(self.history_base_index + @as(i64, @intCast(entry)), 0, std.math.maxInt(i32)));
    }

    /// Whether a script of the page has made this call, and not the engine to read a file of a form
    fn isCallOfPage(self: *const TabState, request: PendingRequest) bool {
        return request.kind == .call and (self.upload == null or self.upload.?.call_id != request.id);
    }

    /// Whether a script of the page is not done yet, or waits for the answer to its dialog. The engine asks some questions by itself.
    fn isBusy(self: *const TabState) bool {
        if (self.running_tasks > 0) return true;
        const question = if (self.question) |question| question.id else null;
        const departure = if (self.departure) |departure| if (departure.state == .asked) departure.state.asked else null else null;
        return for (self.page.pending_requests.keys()) |request| {
            if (request.kind == .dialog and request.id != question and request.id != departure) break true;
        } else false;
    }

    /// Whether the user leaves an entry with this step
    pub fn isLeftBy(self: *const TabState, step: leaving.Step, entry: *const HistoryEntry) bool {
        if (entry.id == step.to) return false;
        if (step.named_for) |number| return entry.named_for == number;
        // As for a script, everything that the step goes back over
        const from = self.currentEntry() orelse return false;
        const to = self.indexOf(step.to) orelse return false;
        const place = self.indexOf(entry.id) orelse return false;
        return to < place and place <= from;
    }

    /// Where in the history the entry of a step will be. One from outside comes after the last one that the user does not leave. So
    /// `history.back()` never leads to a page that was just left.
    fn placeAfter(self: *const TabState, step: leaving.Step) usize {
        if (self.indexOf(step.to)) |place| return place;
        var place = self.lengthUpToCurrent();
        while (place > 0) : (place -= 1) {
            const entry = &self.history.items[place - 1];
            if (!entry.is_left and !self.isLeftBy(step, entry)) break;
        }
        return place;
    }

    fn lengthUpToCurrent(self: *const TabState) usize {
        return if (self.currentEntry()) |current| current + 1 else self.history.items.len;
    }

    /// Where the part of the history begins and ends that a script sees. If the user has gone back further than that, it begins
    /// with the entry in front.
    pub fn partForScripts(self: *const TabState) struct { usize, usize } {
        const first = @min(self.history.items.len -| MAX_ENTRIES_FOR_SCRIPTS, self.entryInFront() orelse 0);
        return .{ first, @min(first + MAX_ENTRIES_FOR_SCRIPTS, self.history.items.len) };
    }

    /// The step has led to its entry. What nobody needs any more goes into `evicted`. The caller has made room.
    fn arrive(self: *TabState, allocator: Allocator, step: leaving.Step, evicted: *std.ArrayList(HistoryEntry)) void {
        const place = self.placeAfter(step);
        for (self.allEntries()) |entries| for (entries) |*entry| {
            if (self.isLeftBy(step, entry)) entry.is_left = true;
        };
        if (self.takeFromOutside(step.to)) |entry| self.putEntry(allocator, place, entry, evicted) else self.current_index = @intCast(place);
        var i: usize = 0;
        while (i < self.outside.items.len) {
            if (self.outside.items[i].is_left) evict(allocator, self.outside.orderedRemove(i), evicted) else i += 1;
        }
        // What is below it in its stack is there again, too.
        for (self.history.items[0..self.lengthUpToCurrent()]) |*entry| entry.is_left = false;
    }

    fn takeFromOutside(self: *TabState, id: u64) ?HistoryEntry {
        return for (self.outside.items, 0..) |*entry, i| {
            if (entry.id == id) break self.outside.orderedRemove(i);
        } else null;
    }

    /// Whether the tab still waits for the page of this navigation
    pub fn isUnderWay(self: *const TabState, navigation: u64) bool {
        return self.navigation != null and self.navigation.?.number == navigation;
    }

    /// The entry of a step whose page is not there yet
    fn pendingEntry(self: *const TabState) ?u64 {
        const navigation = self.navigation orelse return null;
        return if (navigation.beginning.step) |step| step.to else null;
    }

    /// Null if there is no page, or if a step leads to another one.
    fn entryToReload(self: *const TabState) ?*HistoryEntry {
        const current = self.currentEntry() orelse return null;
        return if (self.pendingEntry() == null) &self.history.items[current] else null;
    }

    pub fn keepForRetry(self: *TabState, navigation: FailedNavigation) void {
        if (self.failed) |*old| old.deinit();
        self.failed = navigation;
    }

    /// Nothing of a page goes out after the user has left it. But after a step through the history, the next one still counts.
    pub fn forgetForms(self: *TabState, allocator: Allocator, is_step: bool) void {
        form_submission.forget(allocator, &self.planned, self.planned.items.len, .everything);
        if (!is_step) self.planned.clearRetainingCapacity();
        if (self.upload) |upload| upload.destroy(allocator);
        self.upload = null;
        self.question = null;
        self.page.tree.endRunning(allocator);
    }

    /// The user can send a form again after "back". But if there is too much data, the oldest one goes. Then the engine only
    /// asks for the address.
    pub fn limitSentData(self: *TabState, allocator: Allocator, most_bytes: usize) void {
        var total: usize = 0;
        for (self.allEntries(), [_]bool{ true, false }) |entries, is_history| {
            var i = entries.len;
            while (i > 0) {
                i -= 1;
                const request = &entries[i].request;
                const content = request.*.content;
                total += content.body.len;
                const is_newest = is_history and i == entries.len - 1;
                if (total <= most_bytes or content.body.len == 0 or is_newest) continue;
                const address = Request.create(allocator, .{ .url = content.url, .has_secret_query = content.has_secret_query }) catch return;
                request.*.release();
                request.* = address;
            }
        }
    }

    fn effectiveViewport(self: *const TabState) ?types.ViewportMetrics {
        if (self.has_explicit_viewport) return self.viewport;
        if (self.viewport.width > 0 or self.viewport.height > 0) return self.viewport;
        return null;
    }

    fn peekNextSequence(self: *const TabState) u64 {
        return if (self.next_sequence == 0) 1 else self.next_sequence;
    }

    fn allocateSequence(self: *TabState) u64 {
        const seq: u64 = self.peekNextSequence();
        self.next_sequence = if (seq == std.math.maxInt(u64)) 1 else seq +% 1;
        return seq;
    }

    fn advanceNextSequence(self: *TabState, after_seq: u64) void {
        if (after_seq == std.math.maxInt(u64)) {
            self.next_sequence = 1;
        } else {
            const next = after_seq +% 1;
            if (next > self.next_sequence) {
                self.next_sequence = next;
            }
        }
        if (self.next_sequence == 0) self.next_sequence = 1;
    }

    fn canCommit(self: *const TabState, mode: HistoryMode) bool {
        if (mode.navigation()) |number| if (!self.isUnderWay(number)) return false;
        return switch (mode) {
            .push, .push_or_hint => true,
            // A script can have changed the entry since. The page then comes there, as in Chrome.
            .reload_current => self.currentEntry() != null,
            .traverse => |traversal| self.entryWithID(traversal.step.to) != null,
        };
    }

    /// Notes a step, so that the next one counts from there. Whoever counts has to do both under the same lock, and calls
    /// `letGoOfStep` at the end.
    pub fn noteStep(self: *TabState, to: u64, is_named: bool) leaving.Step {
        self.last_step += 1;
        const step = leaving.Step{ .to = to, .named_for = if (is_named) self.last_step else null, .number = self.last_step };
        self.counted = .{ .step = step };
        return step;
    }

    /// The step that a script plans, or null if it leads nowhere. The tab notes it in `planned`, until `startStep`.
    pub fn countStep(self: *TabState, delta: i64, cause: Cause) ?leaving.Step {
        const to = self.entryInDistance(delta, true) orelse return null;
        self.last_step += 1;
        return .{ .to = to, .number = self.last_step, .cause = cause };
    }

    /// Somebody carries out a step that a script has planned, and calls `letGoOfStep` at the end.
    pub fn startStep(self: *TabState, step: leaving.Step) void {
        const is_newest = if (self.counted) |newest| (newest.step.number orelse 0) < step.number.? else true;
        if (is_newest) self.counted = .{ .step = step };
    }

    /// Where a script gets to with a step
    pub fn placeOf(self: *const TabState, step: leaving.Step) enum { nowhere, this_page, another_page } {
        const place = self.indexOf(step.to) orelse return .nowhere;
        return if (self.isInFront(&self.history.items[place])) .this_page else .another_page;
    }

    /// Somebody carries out a step now. If it has waited in `departure`, the call that has asked for it can be over. Needs
    /// `letGoOfStep` at the end, too.
    pub fn holdStep(self: *TabState, step: leaving.Step) void {
        if (self.counted) |*newest| {
            if (newest.step.number == step.number) newest.calls += 1;
        } else self.counted = .{ .step = step };
    }

    /// Whether a newer step of the user has already got as far as this one
    pub fn isOvertaken(self: *const TabState, step: leaving.Step) bool {
        return if (step.number) |number| number < self.taken_step else false;
    }

    pub fn takeOver(self: *TabState, step: leaving.Step) void {
        self.taken_step = step.number orelse self.taken_step;
    }

    /// The entry to which the newest step leads that has not ended yet. Null if the tab stays where it is.
    fn destination(self: *const TabState) ?u64 {
        var newest = if (self.counted) |known| known.step else null;
        for (self.planned.items) |one| {
            if (one == .step and (newest == null or one.step.number.? > newest.?.number orelse 0)) newest = one.step;
        }
        if (newest) |step| return step.to;
        // While the user is asked, no other step counts.
        if (self.departure) |departure| if (departure.state == .heard and departure.next == .step) return departure.next.step.to;
        return self.pendingEntry();
    }

    /// The entry to which a step of this length leads. It counts from the one to which the tab is on its way. If the step is too
    /// long, a script goes nowhere, as in a browser, and a client as far as it can. Null if that is nowhere, too.
    fn entryInDistance(self: *const TabState, delta: i64, is_from_page: bool) ?u64 {
        const here = self.entryInFront() orelse return null;
        const from = if (self.destination()) |id| self.indexOf(id) orelse here else here;
        const first, const end = if (is_from_page) self.partForScripts() else .{ 0, self.history.items.len };
        const wanted = @as(i64, @intCast(from)) +| delta;
        const place: usize = @intCast(std.math.clamp(wanted, @as(i64, @intCast(first)), @as(i64, @intCast(end - 1))));
        if (place == from or is_from_page and place != wanted) return null;
        return self.history.items[place].id;
    }

    /// So that nothing can fail when an entry comes and others go
    fn makeRoom(self: *TabState, allocator: Allocator) Allocator.Error!void {
        try self.history.ensureUnusedCapacity(allocator, 1);
        try self.outside.ensureUnusedCapacity(allocator, self.history.items.len + 1);
    }

    /// Puts an entry at this place of the history, and drops everything behind it. The caller has made room.
    fn putEntry(self: *TabState, allocator: Allocator, place: usize, entry: HistoryEntry, evicted: *std.ArrayList(HistoryEntry)) void {
        for (self.history.items[place..]) |old| self.dropFromHistory(allocator, old, evicted);
        self.history.shrinkRetainingCapacity(place);
        self.history.appendAssumeCapacity(entry);
        if (self.history.items.len > MAX_HISTORY_ENTRIES) {
            self.dropFromHistory(allocator, self.history.orderedRemove(0), evicted);
            self.history_base_index = @min(self.history_base_index + 1, std.math.maxInt(i32) - @as(i64, MAX_HISTORY_ENTRIES));
        }
        self.current_index = @intCast(self.history.items.len - 1);
    }

    /// An entry that the user has not left stays outside of the history. If there are too many, the oldest one of the page with
    /// the most goes. So a page that makes many of them only loses its own.
    fn dropFromHistory(self: *TabState, allocator: Allocator, entry: HistoryEntry, evicted: *std.ArrayList(HistoryEntry)) void {
        if (entry.is_left) return evict(allocator, entry, evicted);
        self.outside.appendAssumeCapacity(entry);
        if (self.outside.items.len <= MAX_ENTRIES_OUTSIDE) return;
        var oldest: usize = 0;
        var most: usize = 0;
        for (self.outside.items, 0..) |*one, i| {
            var count: usize = 0;
            for (self.outside.items) |*other| count += @intFromBool(other.page_number == one.page_number);
            if (count > most) oldest, most = .{ i, count };
        }
        evict(allocator, self.outside.orderedRemove(oldest), evicted);
    }

    /// The user leaves everything else, so this is the only entry now.
    fn startAnew(self: *TabState, allocator: Allocator, entry: HistoryEntry, evicted: *std.ArrayList(HistoryEntry)) void {
        for (self.allEntries()) |entries| for (entries) |old| evict(allocator, old, evicted);
        self.history.clearRetainingCapacity();
        self.outside.clearRetainingCapacity();
        self.history.appendAssumeCapacity(entry);
        self.history.items[0].presentation_hint = .none;
        self.history_base_index = 0;
        self.current_index = 0;
    }

    /// The caller frees it without the lock. Without memory, that happens here.
    fn evict(allocator: Allocator, entry: HistoryEntry, evicted: *std.ArrayList(HistoryEntry)) void {
        evicted.append(allocator, entry) catch {
            var old = entry;
            old.deinit(allocator);
        };
    }
};

// ============================================================================
// MockHost (LocalVML + Programmatic Unified Engine)
// ============================================================================

pub const MockHost = struct {
    allocator: Allocator,
    mutex: lock.Mutex = .{},
    mode: HostMode,
    dialect: []u8,

    delegate_box: ?*EventBox = null,
    input_hook_box: ?*InputHookBox = null,
    event_hook_box: ?*EventHookBox = null,
    dialog_hook_box: ?*DialogHookBox = null,
    call_hook_box: ?*CallHookBox = null,
    profile_hook_box: ?*ProfileHookBox = null,

    is_started: bool = false,
    is_shutdown: bool = false,
    next_tab_id: types.TabID = 1,
    last_entry_id: u64 = 0,

    tabs: std.AutoHashMapUnmanaged(types.TabID, TabState) = .empty,
    open_tabs_order: std.ArrayList(types.TabID) = .empty,

    // Routes
    static_routes: std.StringHashMapUnmanaged([]u8) = .empty,
    dynamic_routes: std.StringHashMapUnmanaged(*DynamicRouteBox) = .empty,
    static_offline_cached_routes: std.StringHashMapUnmanaged([]u8) = .empty,
    dynamic_offline_cached_routes: std.StringHashMapUnmanaged(*DynamicRouteBox) = .empty,
    failing_routes: std.StringHashMapUnmanaged(RouteFailureSpec) = .empty,

    // Stylesheets
    static_stylesheets: std.StringHashMapUnmanaged(RegisteredStylesheet) = .empty,
    offline_cached_stylesheets: std.StringHashMapUnmanaged(RegisteredStylesheet) = .empty,
    failing_stylesheets: std.StringHashMapUnmanaged(StylesheetFailureSpec) = .empty,

    is_simulated_offline: bool = false,
    /// How far a test has moved the clock.
    clock_offset_ns: u64 = 0,
    last_departure: u64 = 0,
    /// How many requests the routes have got
    last_request_number: u64 = 0,
    /// How much room a test has left on the disk
    disk_space: ?u64 = null,
    /// What a test has set as the time, in seconds since 1970. The clock of the computer counts without it.
    set_time: ?i64 = null,
    /// When a test has done that. Since then, the time only passes with `advanceClock`.
    stopped_at_ns: ?u64 = null,
    last_request_id: u64 = 1 << 32,
    /// The patterns of all pages
    patterns: Patterns,
    /// Each time zone that a window has had. Null if the system does not know it.
    time_zones: std.StringHashMapUnmanaged(?*TimeZone) = .empty,

    /// The origins that may load into a tab. Null until the client has sent a list: then everything loads.
    sites: ?[]const []const u8 = null,

    // Environment & Capabilities
    dialect_capabilities: ?types.DialectCapabilities = null,
    dialect_registry: ?*RegistryBox = null,
    probe_box: ?*ProbeBox = null,
    capabilities_version: u64 = 0,
    supports_cache: vss_engine.SupportsCache = vss_engine.SupportsCache.init(),
    ast_cache: vss_engine.StylesheetAstCache = vss_engine.StylesheetAstCache.init(),
    /// For tabs that are opened without a profile.
    default_profile: types.ClientProfile = .{},
    devtools_info: types.DevToolsInfo = .{},

    // Recordings & Maintenance
    recorded_inputs: BoundedInputRing = .{},
    recorded_navs: std.ArrayList(RecordedNavigation) = .empty,
    recorded_dialogs: std.ArrayList(RecordedDialog) = .empty,
    recorded_files: std.ArrayList(files.Recorded) = .empty,
    recorded_resources: std.ArrayList(resources.Recorded) = .empty,
    recorded_profiles: std.ArrayList(RecordedProfile) = .empty,
    recorded_reachability: std.ArrayList(types.ReachabilityState) = .empty,
    recorded_memory: std.ArrayList(u8) = .empty,
    capability_ids: std.StringHashMapUnmanaged(void) = .empty,
    layout_update_count: u64 = 0,
    flush_storage_count: u64 = 0,
    resync_request_count: u64 = 0,

    // FIFO delivery queue & quiescence tracking
    pending_deliveries: DeliveryQueue = .{},
    is_delivering: bool = false,
    delivering_thread_id: ?std.Thread.Id = null,
    active_hook_calls: usize = 0,

    pub fn create(
        allocator: Allocator,
        mode: HostMode,
        dialect: []const u8,
        delegate: EventCallback,
    ) Allocator.Error!*MockHost {
        const eff_dialect = if (dialect.len > 0) dialect else "swiftui";
        const host = try allocator.create(MockHost);
        errdefer allocator.destroy(host);

        const owned_dialect = try allocator.dupe(u8, eff_dialect);
        errdefer allocator.free(owned_dialect);

        const prof_dialect = try allocator.dupe(u8, eff_dialect);
        errdefer allocator.free(prof_dialect);
        const prof_media = try std.fmt.allocPrint(allocator, "text/{s}+vml", .{eff_dialect});
        errdefer allocator.free(prof_media);

        const dbox = try makeEventBox(allocator, delegate);
        errdefer if (dbox) |b| b.release(allocator);

        host.* = .{
            .allocator = allocator,
            .patterns = .init(allocator),
            .mode = mode,
            .dialect = owned_dialect,
            .delegate_box = dbox,
            .default_profile = .{
                .dialect = prof_dialect,
                .media_type = prof_media,
                .params = &.{},
            },
        };
        return host;
    }

    pub fn destroy(self: *MockHost) void {
        const allocator = self.allocator;
        const my_tid = std.Thread.getCurrentId();

        // Phase 1: Prevent any new deliveries/callbacks, extract all callback boxes,
        // and drain/quiesce any concurrent delivery or hook invocation on another thread
        // BEFORE tearing down host memory.
        self.mutex.lock();
        self.is_started = false;
        self.is_shutdown = true;

        const dbox = self.delegate_box;
        self.delegate_box = null;
        const ibox = self.input_hook_box;
        self.input_hook_box = null;
        const page_event_box = self.event_hook_box;
        self.event_hook_box = null;
        const dlgbox = self.dialog_hook_box;
        self.dialog_hook_box = null;
        const pbox = self.profile_hook_box;
        self.profile_hook_box = null;
        const cbox = self.call_hook_box;
        self.call_hook_box = null;
        const regbox = self.dialect_registry;
        self.dialect_registry = null;
        const prbox = self.probe_box;
        self.probe_box = null;
        var evicted_deliveries = self.pending_deliveries.removeAllReturningEvicted();

        while ((self.is_delivering and self.delivering_thread_id != my_tid) or self.active_hook_calls > 0) {
            self.mutex.unlock();
            std.Thread.yield() catch {};
            self.mutex.lock();
            // Evict any deliveries enqueued before shutdown was observed.
            var extra = self.pending_deliveries.removeAllReturningEvicted();
            if (extra.storage.len > 0) {
                self.mutex.unlock();
                extra.deinit(allocator);
                self.mutex.lock();
            }
        }

        var dyn_boxes: std.ArrayList(*DynamicRouteBox) = .empty;
        {
            var it = self.dynamic_routes.iterator();
            while (it.next()) |e| {
                freeOwnedStr(allocator, e.key_ptr.*);
                dyn_boxes.append(allocator, e.value_ptr.*) catch {
                    e.value_ptr.*.release(allocator);
                };
            }
            self.dynamic_routes.deinit(allocator);
        }
        {
            var it = self.dynamic_offline_cached_routes.iterator();
            while (it.next()) |e| {
                freeOwnedStr(allocator, e.key_ptr.*);
                dyn_boxes.append(allocator, e.value_ptr.*) catch {
                    e.value_ptr.*.release(allocator);
                };
            }
            self.dynamic_offline_cached_routes.deinit(allocator);
        }

        // Free tabs and non-callback maps while exclusive after quiescence.
        {
            var tit = self.tabs.valueIterator();
            while (tit.next()) |t| t.deinit(allocator);
            self.tabs.deinit(allocator);
        }
        self.open_tabs_order.deinit(allocator);

        freeOwnedStrMap(allocator, &self.static_routes);
        freeOwnedStrMap(allocator, &self.static_offline_cached_routes);
        freeStringMap(RouteFailureSpec, allocator, &self.failing_routes);
        freeStringMap(RegisteredStylesheet, allocator, &self.static_stylesheets);
        freeStringMap(RegisteredStylesheet, allocator, &self.offline_cached_stylesheets);
        freeStringMap(StylesheetFailureSpec, allocator, &self.failing_stylesheets);

        if (self.dialect_capabilities) |*caps| caps.deinit(allocator);
        self.dialect_capabilities = null;
        self.supports_cache.deinit(allocator);
        self.ast_cache.deinit(allocator);
        self.default_profile.deinit(allocator);
        if (self.sites) |list| types.freeStringSlice(allocator, list);
        self.devtools_info.deinit(allocator);

        self.recorded_inputs.deinit(allocator);
        for (self.recorded_navs.items) |*item| item.deinit(allocator);
        self.recorded_navs.deinit(allocator);
        var zones = self.time_zones.iterator();
        while (zones.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            const zone = entry.value_ptr.* orelse continue;
            zone.deinit(allocator);
            allocator.destroy(zone);
        }
        self.time_zones.deinit(allocator);
        self.patterns.deinit();
        for (self.recorded_dialogs.items) |*item| item.deinit(allocator);
        self.recorded_dialogs.deinit(allocator);
        for (self.recorded_files.items) |*item| item.response.deinit(allocator);
        self.recorded_files.deinit(allocator);
        for (self.recorded_resources.items) |*item| item.deinit(allocator);
        self.recorded_resources.deinit(allocator);
        for (self.recorded_profiles.items) |*item| item.deinit(allocator);
        self.recorded_profiles.deinit(allocator);
        for (self.recorded_reachability.items) |*item| item.deinit(allocator);
        self.recorded_reachability.deinit(allocator);
        self.recorded_memory.deinit(allocator);

        {
            var cit = self.capability_ids.keyIterator();
            while (cit.next()) |k| freeOwnedStr(allocator, k.*);
            self.capability_ids.deinit(allocator);
        }

        freeOwnedStr(allocator, self.dialect);
        self.mutex.unlock();

        // Release all callback boxes and evicted deliveries outside the lock!
        evicted_deliveries.deinit(allocator);
        if (dbox) |b| b.release(allocator);
        if (ibox) |b| b.release(allocator);
        if (page_event_box) |b| b.release(allocator);
        if (dlgbox) |b| b.release(allocator);
        if (pbox) |b| b.release(allocator);
        if (cbox) |b| b.release(allocator);
        if (regbox) |b| b.release(allocator);
        if (prbox) |b| b.release(allocator);
        for (dyn_boxes.items) |b| b.release(allocator);
        dyn_boxes.deinit(allocator);

        allocator.destroy(self);
    }

    // ========================================================================
    // Lifecycle & Delegate
    // ========================================================================

    pub fn setDelegate(self: *MockHost, delegate: EventCallback) Allocator.Error!void {
        const new_box = makeEventBox(self.allocator, delegate) catch |err| {
            // Never silently leave a dangling old delegate box on OOM!
            // Detach and release the previous delegate box before returning error.
            self.mutex.lock();
            const old_box = self.delegate_box;
            self.delegate_box = null;
            self.mutex.unlock();
            if (old_box) |b| b.release(self.allocator);
            return err;
        };
        self.mutex.lock();
        if (self.is_shutdown) {
            const old_box = self.delegate_box;
            self.delegate_box = null;
            self.mutex.unlock();
            if (old_box) |b| b.release(self.allocator);
            if (new_box) |b| b.release(self.allocator);
            return;
        }
        const old_box = self.delegate_box;
        self.delegate_box = new_box;
        self.mutex.unlock();
        if (old_box) |b| b.release(self.allocator);
    }

    pub fn start(self: *MockHost) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.is_started = true;
        self.is_shutdown = false;
    }

    pub fn shutdown(self: *MockHost) void {
        self.mutex.lock();
        self.is_started = false;
        self.is_shutdown = true;

        var old_tabs = self.tabs;
        self.tabs = .empty;
        self.open_tabs_order.clearRetainingCapacity();

        const old_input_hook = self.input_hook_box;
        self.input_hook_box = null;
        const old_event_hook = self.event_hook_box;
        self.event_hook_box = null;
        const old_dialog_hook = self.dialog_hook_box;
        self.dialog_hook_box = null;
        const old_profile_hook = self.profile_hook_box;
        self.profile_hook_box = null;
        const old_call_hook = self.call_hook_box;
        self.call_hook_box = null;
        const old_reg_box = self.dialect_registry;
        self.dialect_registry = null;
        const old_probe_box = self.probe_box;
        self.probe_box = null;

        var old_caps = self.dialect_capabilities;
        self.dialect_capabilities = null;
        self.supports_cache.clear(self.allocator);
        self.ast_cache.clear(self.allocator);

        var old_devtools = self.devtools_info;
        self.devtools_info = .{};

        var old_cap_ids = self.capability_ids;
        self.capability_ids = .empty;

        var evicted_deliveries = self.pending_deliveries.removeAllReturningEvicted();
        self.mutex.unlock();

        // Free all evicted resources & invoke destructors completely outside mutex.
        evicted_deliveries.deinit(self.allocator);
        {
            var tit = old_tabs.valueIterator();
            while (tit.next()) |t| t.deinit(self.allocator);
            old_tabs.deinit(self.allocator);
        }
        if (old_caps) |*c| c.deinit(self.allocator);
        old_devtools.deinit(self.allocator);
        {
            var cit = old_cap_ids.keyIterator();
            while (cit.next()) |k| freeOwnedStr(self.allocator, k.*);
            old_cap_ids.deinit(self.allocator);
        }
        if (old_input_hook) |b| b.release(self.allocator);
        if (old_event_hook) |b| b.release(self.allocator);
        if (old_dialog_hook) |b| b.release(self.allocator);
        if (old_profile_hook) |b| b.release(self.allocator);
        if (old_call_hook) |b| b.release(self.allocator);
        if (old_reg_box) |b| b.release(self.allocator);
        if (old_probe_box) |b| b.release(self.allocator);
    }

    // ========================================================================
    // Route & Stylesheet Registration
    // ========================================================================

    // This is what the server answers. It stays across a shutdown, so it can also change while the engine is shut down.

    pub fn registerRoute(self: *MockHost, path_or_url: []const u8, vml: []const u8, offline_cached: bool) HostError!void {
        const key_copy = try dupeOwnedStr(self.allocator, path_or_url);
        errdefer freeOwnedStr(self.allocator, key_copy);
        const vml_copy = try dupeOwnedStr(self.allocator, vml);
        errdefer freeOwnedStr(self.allocator, vml_copy);

        var evicted_dyn: ?*DynamicRouteBox = null;
        self.mutex.lock();
        if (offline_cached) {
            putOwnedStrMap(self.allocator, &self.static_offline_cached_routes, key_copy, vml_copy) catch |err| {
                self.mutex.unlock();
                return err;
            };
            if (self.dynamic_offline_cached_routes.fetchRemove(path_or_url)) |kv| {
                freeOwnedStr(self.allocator, kv.key);
                evicted_dyn = kv.value;
            }
        } else {
            putOwnedStrMap(self.allocator, &self.static_routes, key_copy, vml_copy) catch |err| {
                self.mutex.unlock();
                return err;
            };
            if (self.failing_routes.fetchRemove(path_or_url)) |kv| {
                freeOwnedStr(self.allocator, kv.key);
                var f = kv.value;
                f.deinit(self.allocator);
            }
            if (self.dynamic_routes.fetchRemove(path_or_url)) |kv| {
                freeOwnedStr(self.allocator, kv.key);
                evicted_dyn = kv.value;
            }
        }
        self.mutex.unlock();

        if (evicted_dyn) |b| b.release(self.allocator);
    }

    pub fn registerDynamicRoute(
        self: *MockHost,
        path_or_url: []const u8,
        callback: DynamicRouteCallback,
        offline_cached: bool,
    ) HostError!void {
        const box = switch (callback) {
            .zig => |z| try DynamicRouteBox.create(self.allocator, .{ .zig = z.func }, z.ctx, z.destroy_ctx),
            .c => |c| try DynamicRouteBox.create(self.allocator, .{ .c = c.func }, c.ctx, c.destroy_ctx),
        };
        var box_stored = false;
        defer if (!box_stored) box.release(self.allocator);

        const key_copy = try dupeOwnedStr(self.allocator, path_or_url);
        var key_stored = false;
        defer if (!key_stored) freeOwnedStr(self.allocator, key_copy);

        var evicted_dyn: ?*DynamicRouteBox = null;
        self.mutex.lock();
        if (offline_cached) {
            const gop = self.dynamic_offline_cached_routes.getOrPut(self.allocator, key_copy) catch |err| {
                self.mutex.unlock();
                return err;
            };
            if (gop.found_existing) {
                evicted_dyn = gop.value_ptr.*;
            } else {
                key_stored = true;
            }
            gop.value_ptr.* = box;
            box_stored = true;

            if (self.static_offline_cached_routes.fetchRemove(path_or_url)) |kv| {
                freeOwnedStr(self.allocator, kv.key);
                freeOwnedStr(self.allocator, kv.value);
            }
        } else {
            const gop = self.dynamic_routes.getOrPut(self.allocator, key_copy) catch |err| {
                self.mutex.unlock();
                return err;
            };
            if (gop.found_existing) {
                evicted_dyn = gop.value_ptr.*;
            } else {
                key_stored = true;
            }
            gop.value_ptr.* = box;
            box_stored = true;

            if (self.static_routes.fetchRemove(path_or_url)) |kv| {
                freeOwnedStr(self.allocator, kv.key);
                freeOwnedStr(self.allocator, kv.value);
            }
            if (self.failing_routes.fetchRemove(path_or_url)) |kv| {
                freeOwnedStr(self.allocator, kv.key);
                var f = kv.value;
                f.deinit(self.allocator);
            }
        }
        self.mutex.unlock();

        if (evicted_dyn) |b| b.release(self.allocator);
    }

    pub fn registerFailingRoute(
        self: *MockHost,
        path_or_url: []const u8,
        status_code: ?i32,
        message: []const u8,
        is_offline: bool,
    ) HostError!void {
        const key_copy = try dupeOwnedStr(self.allocator, path_or_url);
        var key_stored = false;
        defer if (!key_stored) freeOwnedStr(self.allocator, key_copy);

        const msg_copy = try dupeOwnedStr(self.allocator, message);
        var msg_stored = false;
        defer if (!msg_stored) freeOwnedStr(self.allocator, msg_copy);

        var evicted_dyn: ?*DynamicRouteBox = null;
        self.mutex.lock();
        const gop = self.failing_routes.getOrPut(self.allocator, key_copy) catch |err| {
            self.mutex.unlock();
            return err;
        };
        if (gop.found_existing) {
            gop.value_ptr.deinit(self.allocator);
        } else {
            key_stored = true;
        }
        gop.value_ptr.* = .{
            .status_code = status_code,
            .message = msg_copy,
            .is_offline = is_offline,
        };
        msg_stored = true;

        if (self.static_routes.fetchRemove(path_or_url)) |kv| {
            freeOwnedStr(self.allocator, kv.key);
            freeOwnedStr(self.allocator, kv.value);
        }
        if (self.dynamic_routes.fetchRemove(path_or_url)) |kv| {
            freeOwnedStr(self.allocator, kv.key);
            evicted_dyn = kv.value;
        }
        self.mutex.unlock();

        if (evicted_dyn) |b| b.release(self.allocator);
    }

    pub fn registerStylesheet(
        self: *MockHost,
        path_or_url: []const u8,
        content_type: []const u8,
        body: []const u8,
        offline_cached: bool,
    ) HostError!void {
        const eff_ct = if (content_type.len > 0) content_type else "text/vss";
        const key_copy = try dupeOwnedStr(self.allocator, path_or_url);
        var key_stored = false;
        defer if (!key_stored) freeOwnedStr(self.allocator, key_copy);

        var sheet = RegisteredStylesheet{
            .body = try dupeOwnedStr(self.allocator, body),
            .content_type = try dupeOwnedStr(self.allocator, eff_ct),
        };
        var sheet_stored = false;
        defer if (!sheet_stored) sheet.deinit(self.allocator);

        self.mutex.lock();
        defer self.mutex.unlock();

        if (offline_cached) {
            const gop = try self.offline_cached_stylesheets.getOrPut(self.allocator, key_copy);
            if (gop.found_existing) {
                gop.value_ptr.deinit(self.allocator);
            } else {
                key_stored = true;
            }
            gop.value_ptr.* = sheet;
            sheet_stored = true;
        } else {
            const gop = try self.static_stylesheets.getOrPut(self.allocator, key_copy);
            if (gop.found_existing) {
                gop.value_ptr.deinit(self.allocator);
            } else {
                key_stored = true;
            }
            gop.value_ptr.* = sheet;
            sheet_stored = true;

            if (self.failing_stylesheets.fetchRemove(path_or_url)) |kv| {
                freeOwnedStr(self.allocator, kv.key);
                var f = kv.value;
                f.deinit(self.allocator);
            }
        }
    }

    pub fn registerFailingStylesheet(
        self: *MockHost,
        path_or_url: []const u8,
        status_code: ?i32,
        message: []const u8,
    ) HostError!void {
        const key_copy = try dupeOwnedStr(self.allocator, path_or_url);
        var key_stored = false;
        defer if (!key_stored) freeOwnedStr(self.allocator, key_copy);

        const msg_copy = try dupeOwnedStr(self.allocator, message);
        var msg_stored = false;
        defer if (!msg_stored) freeOwnedStr(self.allocator, msg_copy);

        self.mutex.lock();
        defer self.mutex.unlock();

        const gop = try self.failing_stylesheets.getOrPut(self.allocator, key_copy);
        if (gop.found_existing) {
            gop.value_ptr.deinit(self.allocator);
        } else {
            key_stored = true;
        }
        gop.value_ptr.* = .{
            .status_code = status_code,
            .message = msg_copy,
        };
        msg_stored = true;

        if (self.static_stylesheets.fetchRemove(path_or_url)) |kv| {
            freeOwnedStr(self.allocator, kv.key);
            var s = kv.value;
            s.deinit(self.allocator);
        }
    }

    pub fn unregisterStylesheet(self: *MockHost, path_or_url: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.static_stylesheets.fetchRemove(path_or_url)) |kv| {
            freeOwnedStr(self.allocator, kv.key);
            var s = kv.value;
            s.deinit(self.allocator);
        }
        if (self.offline_cached_stylesheets.fetchRemove(path_or_url)) |kv| {
            freeOwnedStr(self.allocator, kv.key);
            var s = kv.value;
            s.deinit(self.allocator);
        }
        if (self.failing_stylesheets.fetchRemove(path_or_url)) |kv| {
            freeOwnedStr(self.allocator, kv.key);
            var f = kv.value;
            f.deinit(self.allocator);
        }
    }

    // ========================================================================
    // Hooks
    // ========================================================================

    pub fn setInputHook(self: *MockHost, hook: InputHookCallback) Allocator.Error!void {
        const new_box: ?*InputHookBox = switch (hook) {
            .none => null,
            .zig => |z| try InputHookBox.create(self.allocator, .{ .zig = z.func }, z.ctx, z.destroy_ctx),
            .c => |c| try InputHookBox.create(self.allocator, .{ .c = c.func }, c.ctx, c.destroy_ctx),
        };
        self.mutex.lock();
        if (self.is_shutdown) {
            self.mutex.unlock();
            if (new_box) |b| b.release(self.allocator);
            return;
        }
        const old_box = self.input_hook_box;
        self.input_hook_box = new_box;
        self.mutex.unlock();
        if (old_box) |b| b.release(self.allocator);
    }

    pub fn setEventHook(self: *MockHost, hook: EventHookCallback) Allocator.Error!void {
        const new_box: ?*EventHookBox = switch (hook) {
            .none => null,
            .zig => |z| try EventHookBox.create(self.allocator, .{ .zig = z.func }, z.ctx, z.destroy_ctx),
            .c => |c| try EventHookBox.create(self.allocator, .{ .c = c.func }, c.ctx, c.destroy_ctx),
        };
        self.mutex.lock();
        if (self.is_shutdown) {
            self.mutex.unlock();
            if (new_box) |b| b.release(self.allocator);
            return;
        }
        const old_box = self.event_hook_box;
        self.event_hook_box = new_box;
        self.mutex.unlock();
        if (old_box) |b| b.release(self.allocator);
    }

    /// Lets the page hear an event. Returns true if a script cancels it. A test stands in for the scripts, and it can call
    /// every function of the host meanwhile, so the mutex must not be locked.
    pub fn fireEvent(self: *MockHost, tab_id: types.TabID, event: *const types.PageEvent) bool {
        self.mutex.lock();
        const tab = if (self.is_shutdown) null else self.tabs.getPtr(tab_id);
        // The client can still talk about an element that is gone.
        const is_there = tab != null and (event.node_id == 0 or tab.?.page.tree.nodes.contains(event.node_id));
        const hook_box = if (is_there) self.event_hook_box else null;
        if (hook_box) |b| {
            b.retain();
            self.active_hook_calls += 1;
        }
        self.mutex.unlock();
        const box = hook_box orelse return false;
        defer {
            box.release(self.allocator);
            self.mutex.lock();
            self.active_hook_calls -= 1;
            self.mutex.unlock();
        }
        var enc = wire.Encoder.init(self.allocator);
        defer enc.deinit();
        enc.writePageEvent(event) catch return false;
        return switch (box.payload) {
            .zig => |f| f(box.ctx, tab_id, enc.buf.items),
            .c => |f| f(box.ctx, tab_id, CBytes.fromSlice(enc.buf.items)),
        };
    }

    pub fn setDialogHook(self: *MockHost, hook: DialogHookCallback) Allocator.Error!void {
        const new_box: ?*DialogHookBox = switch (hook) {
            .none => null,
            .zig => |z| try DialogHookBox.create(self.allocator, .{ .zig = z.func }, z.ctx, z.destroy_ctx),
            .c => |c| try DialogHookBox.create(self.allocator, .{ .c = c.func }, c.ctx, c.destroy_ctx),
        };
        self.mutex.lock();
        if (self.is_shutdown) {
            self.mutex.unlock();
            if (new_box) |b| b.release(self.allocator);
            return;
        }
        const old_box = self.dialog_hook_box;
        self.dialog_hook_box = new_box;
        self.mutex.unlock();
        if (old_box) |b| b.release(self.allocator);
    }

    pub fn setProfileHook(self: *MockHost, hook: ProfileHookCallback) Allocator.Error!void {
        const new_box: ?*ProfileHookBox = switch (hook) {
            .none => null,
            .zig => |z| try ProfileHookBox.create(self.allocator, .{ .zig = z.func }, z.ctx, z.destroy_ctx),
            .c => |c| try ProfileHookBox.create(self.allocator, .{ .c = c.func }, c.ctx, c.destroy_ctx),
        };
        self.mutex.lock();
        if (self.is_shutdown) {
            self.mutex.unlock();
            if (new_box) |b| b.release(self.allocator);
            return;
        }
        const old_box = self.profile_hook_box;
        self.profile_hook_box = new_box;
        self.mutex.unlock();
        if (old_box) |b| b.release(self.allocator);
    }

    pub fn setCallHook(self: *MockHost, hook: CallHookCallback) Allocator.Error!void {
        const new_box: ?*CallHookBox = switch (hook) {
            .none => null,
            .zig => |z| try CallHookBox.create(self.allocator, .{ .zig = z.func }, z.ctx, z.destroy_ctx),
            .c => |c| try CallHookBox.create(self.allocator, .{ .c = c.func }, c.ctx, c.destroy_ctx),
        };
        self.mutex.lock();
        if (self.is_shutdown) {
            self.mutex.unlock();
            if (new_box) |b| b.release(self.allocator);
            return;
        }
        const old_box = self.call_hook_box;
        self.call_hook_box = new_box;
        self.mutex.unlock();
        if (old_box) |b| b.release(self.allocator);
    }

    // ========================================================================
    // Dialect Manifest Registration & DevTools / MCP Lifecycle
    // ========================================================================

    pub fn registerDialectManifestWire(self: *MockHost, manifest_wire: []const u8) HostError!void {
        var dec = wire.Decoder.init(manifest_wire);
        var manifest = dec.readDialectManifest(self.allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ParseFailed,
        };
        defer manifest.deinit(self.allocator);
        try self.registerDialectManifest(&manifest);
    }

    pub fn registerDialectManifest(self: *MockHost, manifest: *const types.DialectManifest) HostError!void {
        var registry = ElementRegistry.fromManifest(self.allocator, manifest) catch |err| switch (err) {
            error.InvalidArgument => return error.InvalidArgument,
            error.OutOfMemory => return error.OutOfMemory,
        };
        var reg_transferred = false;
        errdefer if (!reg_transferred) registry.deinit(self.allocator);

        const new_reg_box = try RegistryBox.create(self.allocator, registry);
        reg_transferred = true;
        var box_transferred = false;
        errdefer if (!box_transferred) new_reg_box.release(self.allocator);

        var active_tabs: std.ArrayList(types.TabID) = .empty;
        defer active_tabs.deinit(self.allocator);

        self.mutex.lock();
        if (self.is_shutdown) {
            self.mutex.unlock();
            return error.HostShutdown;
        }

        // Sync capability_ids from manifest into host's registered capability IDs (merge).
        for (new_reg_box.registry.manifest.capability_ids) |cid| {
            if (cid.len == 0) continue;
            if (!self.capability_ids.contains(cid)) {
                const cid_copy = dupeOwnedStr(self.allocator, cid) catch |err| {
                    self.mutex.unlock();
                    return err;
                };
                self.capability_ids.put(self.allocator, cid_copy, {}) catch |err| {
                    freeOwnedStr(self.allocator, cid_copy);
                    self.mutex.unlock();
                    return err;
                };
            }
        }

        const old_dialect: []const u8 = if (self.dialect_capabilities) |oc|
            oc.dialect
        else if (self.dialect_registry) |old_r|
            old_r.registry.manifest.dialect
        else
            self.dialect;
        const dialect_changed = !std.ascii.eqlIgnoreCase(old_dialect, new_reg_box.registry.manifest.dialect);

        const old_reg_box = self.dialect_registry;
        self.dialect_registry = new_reg_box;
        box_transferred = true;
        self.capabilities_version +%= 1;
        self.supports_cache.clear(self.allocator);

        if (self.mode == .local_vml) {
            var it = self.tabs.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.page.is_vss_active) {
                    active_tabs.append(self.allocator, e.key_ptr.*) catch {};
                }
            }
            std.mem.sort(types.TabID, active_tabs.items, {}, struct {
                fn lt(_: void, a: types.TabID, b: types.TabID) bool {
                    return a < b;
                }
            }.lt);
        }
        self.mutex.unlock();

        if (old_reg_box) |b| b.release(self.allocator);

        for (active_tabs.items) |tid| {
            self.recomputeStylesIfNeeded(tid, dialect_changed);
        }
    }

    pub fn startDevToolsWire(self: *MockHost, result_allocator: Allocator, options_wire: []const u8) HostError![]u8 {
        var dec = wire.Decoder.init(options_wire);
        var opts = dec.readDevToolsOptions(self.allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ParseFailed,
        };
        defer opts.deinit(self.allocator);
        dec.expectEnd() catch return error.ParseFailed;
        return self.startDevTools(result_allocator, &opts);
    }

    pub fn startDevTools(self: *MockHost, result_allocator: Allocator, options: *const types.DevToolsOptions) HostError![]u8 {
        const allocator = self.allocator;
        var next_info: types.DevToolsInfo = .{};
        var info_transferred = false;
        errdefer if (!info_transferred) next_info.deinit(allocator);

        if (options.enabled) {
            const place = loopbackPlace(options.host) orelse return error.InvalidArgument;
            const port: u16 = if (options.port != 0) options.port else 9222;
            const mcp_port: u16 = if (options.mcp_port != 0) options.mcp_port else 9223;

            next_info.active = true;
            next_info.port = port;
            next_info.inspector_url = try std.fmt.allocPrint(allocator, "ws://{s}:{d}/devtools/page/1", .{ place, port });
            next_info.frontend_url = try std.fmt.allocPrint(allocator, "http://{s}:{d}/", .{ place, port });
            if (options.enable_mcp) {
                next_info.mcp_url = try std.fmt.allocPrint(allocator, "http://{s}:{d}/mcp", .{ place, mcp_port });
                next_info.bearer_token = try makeBearerToken(allocator);
            }
        }

        var enc = wire.Encoder.init(result_allocator);
        errdefer enc.deinit();
        try enc.writeDevToolsInfo(&next_info);
        const out_bytes = try enc.toOwnedSlice();
        errdefer result_allocator.free(out_bytes);

        self.mutex.lock();
        if (self.is_shutdown) {
            self.mutex.unlock();
            return error.HostShutdown;
        }
        var old_info = self.devtools_info;
        self.devtools_info = next_info;
        info_transferred = true;
        self.mutex.unlock();

        old_info.deinit(allocator);
        return out_bytes;
    }

    /// How an address names this computer. Null for every other host, because others could reach a server there (client-spec 11.3).
    fn loopbackPlace(host: []const u8) ?[]const u8 {
        const name = std.mem.trim(u8, host, " \t\r\n");
        if (name.len == 0 or std.mem.eql(u8, name, "127.0.0.1")) return "127.0.0.1";
        if (std.mem.eql(u8, name, "::1") or std.mem.eql(u8, name, "[::1]")) return "[::1]";
        return if (std.ascii.eqlIgnoreCase(name, "localhost")) "localhost" else null;
    }

    /// 256 random bits in hex, as from Crane. This engine has no server that asks for them, but the client shows them to the developer.
    fn makeBearerToken(allocator: Allocator) Allocator.Error![]u8 {
        var bits: [32]u8 = undefined;
        // `std.Io.Threaded` of Zig 0.16 does not compile for arm64_32, the processor of older Apple Watches.
        if (builtin.os.tag.isDarwin()) std.c.arc4random_buf(&bits, bits.len) else std.Io.Threaded.global_single_threaded.io().random(&bits);
        return allocator.dupe(u8, &std.fmt.bytesToHex(bits, .lower));
    }

    pub fn stopDevTools(self: *MockHost) void {
        self.mutex.lock();
        var old_info = self.devtools_info;
        self.devtools_info = .{};
        self.mutex.unlock();
        old_info.deinit(self.allocator);
    }

    // ========================================================================
    // Tabs & Navigation
    // ========================================================================

    pub fn setSitesWire(self: *MockHost, sites_wire: []const u8) void {
        var dec = wire.Decoder.init(sites_wire);
        const sites = dec.readStrListOwned(self.allocator) catch return;
        dec.expectEnd() catch return types.freeStringSlice(self.allocator, sites);
        self.mutex.lock();
        const old = self.sites;
        self.sites = sites;
        self.mutex.unlock();
        if (old) |list| types.freeStringSlice(self.allocator, list);
    }

    /// The engine has no timers, so everything that waits for a time goes on here.
    pub fn advanceClock(self: *MockHost, milliseconds: u64) void {
        self.mutex.lock();
        self.clock_offset_ns +|= milliseconds *| std.time.ns_per_ms;
        self.mutex.unlock();
        leaving.checkClock(self);
        files.checkClock(self);
    }

    /// From then on, the time only passes with `advanceClock`.
    pub fn setTime(self: *MockHost, seconds: i64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.stopped_at_ns == null) self.stopped_at_ns = clock.now();
        self.set_time = seconds -| @as(i64, @intCast(self.clock_offset_ns / std.time.ns_per_s));
    }

    /// The time zone comes from the profile of the window.
    fn clockLocked(self: *MockHost, tab: *const TabState) Allocator.Error!Clock {
        return .{
            .zone = try self.timeZoneLocked(tab.profile.getParam("tz") orelse ""),
            .now = (self.set_time orelse clock.wall()) +| @as(i64, @intCast(self.clock_offset_ns / std.time.ns_per_s)),
        };
    }

    fn timeZoneLocked(self: *MockHost, name: []const u8) Allocator.Error!?*const TimeZone {
        if (name.len == 0) return null;
        if (self.time_zones.get(name)) |zone| return zone;
        try self.time_zones.ensureUnusedCapacity(self.allocator, 1);
        const key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key);
        const zone: ?*TimeZone = if (try TimeZone.load(self.allocator, name)) |loaded| blk: {
            errdefer loaded.deinit(self.allocator);
            const box = try self.allocator.create(TimeZone);
            box.* = loaded;
            break :blk box;
        } else null;
        self.time_zones.putAssumeCapacityNoClobber(key, zone);
        return zone;
    }

    pub fn nowLocked(self: *const MockHost) u64 {
        return (self.stopped_at_ns orelse clock.now()) +| self.clock_offset_ns;
    }

    /// Something that a script does right now. It can also react to a tap.
    pub fn causeOfPageLocked(self: *const MockHost, tab: *const TabState) Cause {
        var cause = Cause{ .is_from_page = true, .moment = tab.page.transitions.now };
        if (tab.last_user_input_ns) |last| {
            if (self.nowLocked() -| last <= USER_ACTIVATION_NS) cause.tap = tab.tap_count;
        }
        return cause;
    }

    /// Whether the user has just tapped. After that, the tap is used up.
    fn takeTapLocked(self: *MockHost, tab_id: types.TabID) bool {
        const tab = self.tabs.getPtr(tab_id) orelse return false;
        return tab.useUp(self.causeOfPageLocked(tab).tap orelse return false);
    }

    /// Call it with the mutex locked. If `url` is on another website, it asks the client
    /// to open the browser, unlocks the mutex and returns true. Without memory, nothing happens at all.
    fn refuseForeignAddress(self: *MockHost, tab_id: types.TabID, url: []const u8) bool {
        const sites = self.sites orelse return false;
        var should_drain = false;
        const is_own = isOwnAddress(self.allocator, sites, url) catch {
            self.mutex.unlock();
            return true;
        };
        if (is_own) return false;

        const open = types.OpenURL{ .tab_id = tab_id, .url = url, .target = .browser, .has_user_activation = self.takeTapLocked(tab_id) };
        if (encodeOpenURL(self.allocator, &open)) |payload| {
            var kept = false;
            should_drain = self.enqueueDeliveryLocked(.{ .kind = .open_url, .tab_id = tab_id, .payload = payload }, &kept);
            if (!kept) self.allocator.free(payload);
        } else |_| {}
        self.mutex.unlock();
        if (should_drain) self.drainDeliveriesLoop();
        return true;
    }

    /// Without a profile, the tab gets the default one. A script can close it with `window.close()` if it `is_script_closable`.
    pub fn createTabWire(self: *MockHost, initial_url: ?[]const u8, profile_wire: []const u8, is_script_closable: bool) HostError!types.TabID {
        if (profile_wire.len == 0) return self.createTabWith(initial_url, null, is_script_closable);
        var dec = wire.Decoder.init(profile_wire);
        var prof = dec.readClientProfile(self.allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ParseFailed,
        };
        defer prof.deinit(self.allocator);
        dec.expectEnd() catch return error.ParseFailed;
        return self.createTabWith(initial_url, &prof, is_script_closable);
    }

    pub fn createTab(self: *MockHost, initial_url: ?[]const u8, prof: ?*const types.ClientProfile) HostError!types.TabID {
        return self.createTabWith(initial_url, prof, false);
    }

    fn createTabWith(self: *MockHost, initial_url: ?[]const u8, prof: ?*const types.ClientProfile, is_script_closable: bool) HostError!types.TabID {
        const owned_init_url: ?[]u8 = if (initial_url) |u|
            (if (u.len > 0) try dupeOwnedStr(self.allocator, u) else null)
        else
            null;
        var init_url_stored = false;
        defer if (!init_url_stored) {
            if (owned_init_url) |u| freeOwnedStr(self.allocator, u);
        };

        const default_doc_url = try dupeOwnedStr(self.allocator, FALLBACK_URL);
        var doc_url_stored = false;
        defer if (!doc_url_stored) freeOwnedStr(self.allocator, default_doc_url);

        self.mutex.lock();
        if (self.is_shutdown) {
            self.mutex.unlock();
            return error.HostShutdown;
        }
        var candidate: types.TabID = if (self.next_tab_id == 0) 1 else self.next_tab_id;
        while (self.tabs.contains(candidate)) {
            candidate = if (candidate == std.math.maxInt(u64)) 1 else candidate +% 1;
        }
        self.next_tab_id = if (candidate == std.math.maxInt(u64)) 1 else candidate +% 1;

        var tab_profile = (prof orelse &self.default_profile).clone(self.allocator) catch |err| {
            self.mutex.unlock();
            return err;
        };
        const tab = TabState{
            .initial_url = owned_init_url,
            .page = .{ .document = .{ .url = default_doc_url } },
            .profile = tab_profile,
            .is_script_closable = is_script_closable,
        };
        self.tabs.put(self.allocator, candidate, tab) catch |err| {
            tab_profile.deinit(self.allocator);
            self.mutex.unlock();
            return err;
        };
        init_url_stored = true;
        doc_url_stored = true;

        self.open_tabs_order.append(self.allocator, candidate) catch |err| {
            if (self.tabs.fetchRemove(candidate)) |kv| {
                var removed = kv.value;
                removed.deinit(self.allocator);
            }
            self.mutex.unlock();
            return err;
        };
        const mode = self.mode;
        self.mutex.unlock();

        if (prof) |p| self.recordProfile(candidate, p, null);
        if (mode == .local_vml) {
            if (initial_url) |u| {
                if (u.len > 0) {
                    self.navigate(candidate, u, .none);
                }
            }
        }
        return candidate;
    }

    /// With `prompt_unload`, a page can ask the user first (client-spec 9.5).
    pub fn closeTab(self: *MockHost, tab_id: types.TabID, prompt_unload: bool) void {
        if (self.mode == .local_vml and prompt_unload) return leaving.leave(self, tab_id, .close, false);
        _ = self.recordNavigation(tab_id, .{ .close_tab = prompt_unload });
        self.closeNow(tab_id, .not_asked);
    }

    /// Closes the tab, whatever its pages say.
    pub fn closeNow(self: *MockHost, tab_id: types.TabID, why: enum { agreed, not_asked }) void {
        var purged: std.ArrayList(DeliveryEvent) = .empty;
        var removed_tab: ?TabState = null;

        self.mutex.lock();
        if (self.tabs.fetchRemove(tab_id)) |kv| {
            removed_tab = kv.value;
        }
        var i: usize = 0;
        while (i < self.open_tabs_order.items.len) {
            if (self.open_tabs_order.items[i] == tab_id) {
                _ = self.open_tabs_order.orderedRemove(i);
            } else {
                i += 1;
            }
        }
        self.pending_deliveries.purgeForTab(self.allocator, tab_id, &purged);
        var should_drain = false;
        if (removed_tab) |*tab| {
            // The client has not heard of these.
            for (purged.items) |event| {
                const kind: types.RequestKind = switch (event.kind) {
                    .dialog_request => .dialog,
                    .call => .call,
                    else => continue,
                };
                // Both start with their ID, unless a test has sent broken bytes.
                if (event.payload.len < 8) continue;
                _ = tab.page.pending_requests.orderedRemove(.{ .kind = kind, .id = std.mem.readInt(u64, event.payload[0..8], .little) });
            }
            self.cancelRequestsLocked(tab_id, &tab.page, &should_drain);
            for (tab.kept_pages.values()) |kept| {
                self.cancelRequestsLocked(tab_id, &kept.page, &should_drain);
                const wanted_to_ask = kept.page.has_cancelled and tab.isShown(kept.page.number);
                if (why == .not_asked and wanted_to_ask) leaving.warnAboutLocked(self, tab_id, &kept.page, .client_does_not_ask, &should_drain);
            }
            // Nothing comes after it.
            self.sendLocked(tab_id, .tab_destroyed, encodeTabDestroyed(self.allocator, tab_id), &should_drain) catch {};
        }
        self.mutex.unlock();
        if (should_drain) self.drainDeliveriesLoop();

        // Free evicted tab & purged deliveries outside the mutex!
        if (removed_tab) |*t| t.deinit(self.allocator);
        for (purged.items) |*ev| ev.deinit(self.allocator);
        purged.deinit(self.allocator);
    }

    pub fn navigate(self: *MockHost, tab_id: types.TabID, url: []const u8, hint: types.PresentationHint) void {
        if (self.recordNavigation(tab_id, .{ .navigate = .{ .url = dupeOwnedStr(self.allocator, url) catch return, .hint = hint } })) return;
        self.follow(tab_id, url, if (hint == .replace) .always else .if_same, .{ .hint = hint }) catch {};
    }

    /// Goes to an address, as a link, the app or a script does (HTML, "navigate"). With the address of the page itself, the new
    /// page takes the place of the old one in the history. If it names a place on the page, the page stays and scrolls there.
    pub fn follow(self: *MockHost, tab_id: types.TabID, url: []const u8, replaces: enum { if_same, always }, cause: Cause) Allocator.Error!void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const page_url: ?[]const u8 = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            const tab = self.tabs.getPtr(tab_id) orelse return;
            break :blk if (tab.currentEntry() == null) null else try arena.dupe(u8, tab.page.address());
        };
        const relation: AddressRelation = if (page_url) |here| try compareAddresses(arena, url, here) else .another;
        switch (relation) {
            .same_page, .same_place => {
                const is_push = relation == .same_page and replaces == .if_same;
                const place = url[std.mem.indexOfScalar(u8, url, '#').?..];
                const entry_id = try self.changeAddress(tab_id, place, if (is_push) .push else .replace, cause) orelse return;
                return self.arriveWithinPage(tab_id, entry_id, .jump, relation == .same_page);
            },
            .another, .same => {},
        }
        // A page of a test can be known by its path only. Then the next one is, too.
        const full = if (isRelative(url)) try addresses.resolve(arena, url, page_url orelse "") else null;
        const address = if (relation == .same) page_url.? else if (full) |found| try found.write(arena) else url;
        // The client sees the address of a link, and one that leads to another website, so it refuses these itself.
        if (cause.is_from_page and self.isOwn(address) and try addresses.hasCredentials(arena, address)) {
            return self.emitConsole(tab_id, .@"error", "Nothing opens, because the address has a user name or a password.");
        }
        const request = try Request.create(self.allocator, .{ .url = address });
        defer request.release();
        if (replaces == .always) return self.openPage(tab_id, request, .replace, cause);
        const shown = try self.showAs(tab_id, cause, address);
        const hint = shown.hint orelse .none;
        const is_same_page = relation == .same and (hint == .none or hint == .push);
        self.openPage(tab_id, request, if (is_same_page) .replace else hint, shown);
    }

    /// Says how the client shows a new entry with this address. If a script makes it, a link can have waited for it.
    fn showAs(self: *MockHost, tab_id: types.TabID, cause: Cause, url: []const u8) Allocator.Error!Cause {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.showAsLocked(self.tabs.getPtr(tab_id) orelse return cause, cause, url);
    }

    fn showAsLocked(self: *MockHost, tab: *TabState, cause: Cause, url: []const u8) Allocator.Error!Cause {
        var shown = cause;
        if (cause.hint == null) if (tab.page.awaited) |awaited| if (try awaited.isFor(self.allocator, url)) {
            tab.page.awaitEntry(self.allocator, null);
            shown.hint = awaited.hint;
            shown.source = awaited.source;
        };
        // What a script says for this one entry counts more than the link. Another website makes no entry.
        if (!cause.isFromClient() and self.isOwnLocked(url)) {
            const transitions = &tab.page.transitions;
            if (transitions.take(.{ .new = cause.moment orelse transitions.now })) |hint| shown.hint = hint;
        }
        return shown;
    }

    /// Gives the page another address and leaves everything else as it is, as `pushState()` and `replaceState()` do. The address
    /// counts from the page. Returns the entry of the page, or null if the address is not valid, or on another site.
    pub fn changeAddress(self: *MockHost, tab_id: types.TabID, url: []const u8, how: How, cause: Cause) Allocator.Error!?u64 {
        return self.changeEntry(tab_id, url, null, how, cause);
    }

    const How = enum { push, replace };

    /// The same with the state that a script gives to the entry, as JSON
    pub fn changeEntry(self: *MockHost, tab_id: types.TabID, url: []const u8, state: ?[]const u8, how: How, cause: Cause) Allocator.Error!?u64 {
        const allocator = self.allocator;
        var evicted: std.ArrayList(HistoryEntry) = .empty;
        defer {
            for (evicted.items) |*entry| entry.deinit(allocator);
            evicted.deinit(allocator);
        }
        var dropped_pages: std.ArrayList(*KeptPage) = .empty;
        defer freeKeptPages(allocator, &dropped_pages);
        var should_drain = false;
        var entry_id: u64 = 0;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            const tab = if (self.is_shutdown) return null else self.tabs.getPtr(tab_id) orelse return null;
            const current = tab.currentEntry() orelse return null;
            const request = try tab.history.items[current].request.moved(url) orelse return null;
            defer request.release();
            const old_url = tab.history.items[current].request.content.url;
            if (try addresses.hasCredentials(allocator, request.content.url) and !try addresses.hasCredentials(allocator, old_url)) return null;
            const old_origin = try originOf(allocator, old_url);
            defer allocator.free(old_origin);
            const new_origin = try originOf(allocator, request.content.url);
            defer allocator.free(new_origin);
            if (!std.mem.eql(u8, old_origin, new_origin)) return null;
            // Nobody opens a page for another place on this one.
            const is_there = blk: {
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                break :blk switch (try compareAddresses(arena.allocator(), request.content.url, old_url)) {
                    .same_page, .same_place => try self.placeLocked(arena.allocator(), tab, request.content.url) != .nowhere,
                    .same, .another => false,
                };
            };

            const public_url = try request.publicURL(allocator);
            defer allocator.free(public_url);
            var document = DocumentInfo{ .url = public_url, .title = tab.page.document.title };
            // Another fragment does not change what the server has sent.
            const is_same_source = std.mem.eql(u8, requests.withoutFragment(old_url), requests.withoutFragment(request.content.url));
            const hint = preservedModalHint(tab.history.items[current].presentation_hint);
            var entry: ?HistoryEntry = try HistoryEntry.init(allocator, &document, request, if (is_same_source) tab.history.items[current].vml else "", hint);
            defer if (entry) |*left| left.deinit(allocator);
            if (state) |json| entry.?.state = try allocator.dupe(u8, json);
            entry.?.page_number = tab.page.number;
            entry.?.scroll_restoration = tab.history.items[current].scroll_restoration;
            // If the user is about to leave the page, that goes for this entry, too.
            entry.?.named_for = tab.history.items[current].named_for;
            if (how == .push) {
                try self.nameEntryLocked(tab, &entry.?);
                try tab.makeRoom(allocator);
            } else {
                entry.?.id = tab.history.items[current].id;
                entry.?.key = try dupeOwnedStr(allocator, tab.history.items[current].key);
            }
            const shown = if (how == .push) try self.showAsLocked(tab, cause, request.content.url) else cause;
            const asked: types.PresentationHint = if (how == .replace or is_there) .none else shown.hint orelse .none;
            if (preservedModalHint(asked) != .none) entry.?.presentation_hint = asked;
            try tab.page.takeAddress(allocator, &entry.?);

            // From here on, nothing can fail.
            entry_id = entry.?.id;
            tab.tree_version +%= 1;
            if (how == .push) {
                self.keepScrollsLocked(tab, current);
                if (asked == .pop_to_root) tab.startAnew(allocator, entry.?, &evicted) else tab.putEntry(allocator, current + 1, entry.?, &evicted);
                // The next step counts from the new entry.
                tab.counted = null;
                entry = null;
                tab.page.transitions.fresh_entry = if (cause.is_from_page and asked == .none and !is_there) entry_id else null;
                const reason: leaving.Reason = if (asked == .pop_to_root) .script_leaves_all else .too_many_entries;
                self.dropPagesWithoutEntryLocked(tab_id, tab, evicted.items, reason, &dropped_pages, &should_drain);
            } else {
                std.mem.swap([]scroll_positions.SavedScroll, &entry.?.scrolls, &tab.history.items[current].scrolls);
                std.mem.swap(HistoryEntry, &entry.?, &tab.history.items[current]);
            }
            const kind: types.NavigationKind = if (how == .push) .same_document_push else .same_document_replace;
            self.sendNewEntryLocked(tab_id, tab, kind, asked, shown.source, &should_drain) catch {};
            leaving.updateLocked(self, tab_id, tab, &should_drain);
        }
        if (should_drain) self.drainDeliveriesLoop();
        return entry_id;
    }

    /// Gives a new entry a key that no other one of the tab has, also not one that the client has named.
    fn nameEntryLocked(self: *MockHost, tab: *const TabState, entry: *HistoryEntry) Allocator.Error!void {
        while (true) {
            self.last_entry_id += 1;
            const key = try std.fmt.allocPrint(self.allocator, "entry-{d}", .{self.last_entry_id});
            if (tab.entryWithKey(key) == null) {
                entry.id = self.last_entry_id;
                entry.key = key;
                return;
            }
            self.allocator.free(key);
        }
    }

    /// The step leads to an entry of the page that is in front already.
    fn moveWithinPage(self: *MockHost, tab_id: types.TabID, step: leaving.Step) Allocator.Error!void {
        const allocator = self.allocator;
        var evicted: std.ArrayList(HistoryEntry) = .empty;
        defer {
            for (evicted.items) |*entry| entry.deinit(allocator);
            evicted.deinit(allocator);
        }
        var dropped_pages: std.ArrayList(*KeptPage) = .empty;
        defer freeKeptPages(allocator, &dropped_pages);
        var should_drain = false;
        var is_same_entry = false;
        var is_other_place = false;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            const tab = if (self.is_shutdown) return else self.tabs.getPtr(tab_id) orelse return;
            const current = tab.currentEntry() orelse return;
            if (tab.isOvertaken(step)) return;
            try tab.makeRoom(allocator);
            const entry = tab.entryWithID(step.to) orelse return;
            if (!tab.isInFront(entry)) return;
            const has_older_step = tab.pendingEntry() != null;
            if (step.cause.is_from_page and has_older_step and !navigations.canPageEnd(tab)) return;
            is_same_entry = tab.history.items[current].id == step.to;
            const is_new_there = tab.indexOf(step.to) == null;
            if (!is_same_entry) {
                is_other_place = !requests.haveSameFragment(tab.page.address(), entry.url);
                try tab.page.takeAddress(allocator, entry);
                self.keepScrollsLocked(tab, current);
                tab.page.scrolls.stop(allocator);
                tab.tree_version +%= 1;
            }
            // As in most browsers, a step of the user ends whatever the tab loads, but one of a script only ends an older step.
            if (has_older_step or !step.cause.is_from_page) navigations.supersedeLocked(self, tab_id, tab, .step, &should_drain);
            tab.arrive(allocator, step, &evicted);
            tab.page.awaitEntry(allocator, null);
            tab.page.transitions.forgetFront();
            self.sendEntryLocked(tab_id, tab, if (is_new_there) .same_document_push else .same_document_traverse, &should_drain) catch {};
            self.dropPagesWithoutEntryLocked(tab_id, tab, evicted.items, .too_many_entries, &dropped_pages, &should_drain);
            leaving.updateLocked(self, tab_id, tab, &should_drain);
        }
        if (should_drain) self.drainDeliveriesLoop();
        if (!is_same_entry) try self.arriveWithinPage(tab_id, step.to, .step, is_other_place);
    }

    /// How the user has come to an entry: with a step through the history, or with a link to the place that its address names. With
    /// `other`, the page is where it belongs already.
    const Arrival = enum { step, jump, other };

    /// The page is now at another of its entries, or at another place. Its scripts hear that before it scrolls.
    fn arriveWithinPage(self: *MockHost, tab_id: types.TabID, entry_id: u64, how: Arrival, is_other_place: bool) Allocator.Error!void {
        const state = try self.copyState(tab_id, entry_id);
        defer if (state) |json| self.allocator.free(json);
        _ = self.fireEvent(tab_id, &.{ .name = "popstate", .node_id = 0, .detail_json = state });
        const is_still_there = try self.scrollToEntry(tab_id, entry_id, how);
        if (is_still_there and is_other_place) _ = self.fireEvent(tab_id, &.{ .name = "hashchange", .node_id = 0 });
    }

    /// What a script has kept for this entry. The caller owns the copy.
    fn copyState(self: *MockHost, tab_id: types.TabID, entry_id: u64) Allocator.Error!?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const tab = self.tabs.getPtr(tab_id) orelse return null;
        const entry = tab.entryWithID(entry_id) orelse return null;
        return if (entry.state) |state| try self.allocator.dupe(u8, state) else null;
    }

    /// After a step, the scroll views go back to where they were at this entry. A jump leads to the element that the address names,
    /// and moves the focus there (HTML, "scroll to the fragment"). `:target` finds this element from then on. Returns false if a
    /// script has gone elsewhere in the meantime.
    fn scrollToEntry(self: *MockHost, tab_id: types.TabID, entry_id: u64, how: Arrival) Allocator.Error!bool {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        var commands: std.ArrayList(types.RenderOp) = .empty;
        defer commands.deinit(self.allocator);
        var place: places.Place = undefined;
        var has_other_target = false;
        var should_drain = false;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            const tab = if (self.is_shutdown) return false else self.tabs.getPtr(tab_id) orelse return false;
            const entry = &tab.history.items[tab.currentEntry() orelse return false];
            if (entry.id != entry_id) return false;
            const tree, const scrolls = .{ &tab.page.tree, &tab.page.scrolls };
            place = try self.placeLocked(arena_state.allocator(), tab, tab.page.address());
            const target_id = if (place == .element) place.element.id else null;
            has_other_target = tree.target_id != target_id;
            if (has_other_target) tab.tree_version +%= 1;
            tree.target_id = target_id;

            if (how == .step and entry.scroll_restoration == .auto) {
                const restoration = try scroll_positions.Restoration.init(self.allocator, entry.scrolls);
                scrolls.deinit(self.allocator);
                scrolls.* = restoration;
                if (tab.geometry) |geometry| scrolls.last_report = geometry.scrollReports();
                try scrolls.find(self.allocator, tree, &commands);
            } else if (how == .jump) switch (place) {
                .nowhere => {},
                .top => try commands.append(self.allocator, .{ .scroll_to = .{ .node_id = tree.root_id orelse return true, .x = 0, .y = 0, .animated = false } }),
                .element => |target| try commands.appendSlice(self.allocator, &.{
                    .{ .scroll_into_view = .{ .node_id = target.id, .anchor = .top, .animated = false } },
                    .{ .set_focus = target.id },
                }),
            };
            if (how == .jump and commands.items.len > 0) scrolls.stop(self.allocator);
            should_drain = try self.sendCommandsLocked(tab_id, tab, commands.items);
        }
        if (should_drain) self.drainDeliveriesLoop();
        // The client moves the cursor of a screen reader to every element, but only one that can have the keyboard gets the focus.
        if (how == .jump and place == .element) self.applyFocus(tab_id, if (place.element.takes_focus) place.element.id else null);
        if (has_other_target) self.recomputeStylesIfNeeded(tab_id, false);
        return true;
    }

    /// Everything on a new page has come at once. A script has heard `load` by now, and can have focused something else.
    fn autofocusNewPage(self: *MockHost, tab_id: types.TabID, page_number: u64) Allocator.Error!void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var should_drain = false;
        // Also if there is no memory after the commands have been sent. Otherwise, nobody would ever send anything again.
        defer if (should_drain) self.drainDeliveriesLoop();
        const has_changed = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            const tab = if (self.is_shutdown) return else self.tabs.getPtr(tab_id) orelse return;
            if (tab.page.number != page_number) return;
            const page = forms.Page{ .arena = arena, .tree = &tab.page.tree, .elements = self.elementsLocked() };
            var added: std.ArrayList(types.NodeID) = .empty;
            var walk = try forms.Walk.start(&page);
            while (try walk.next()) |place| if (wantsFocus(place.node)) try added.append(arena, place.node.id);
            // What a script has added since comes last, wherever it is.
            std.mem.sort(types.NodeID, added.items, {}, std.sort.asc(types.NodeID));
            break :blk try self.autofocusLocked(tab_id, tab, added.items, &should_drain);
        };
        if (has_changed) self.recomputeStylesIfNeeded(tab_id, false);
    }

    /// Of these elements with `autofocus`, the first one that can have the focus gets it (HTML, "flush autofocus candidates"), and the
    /// page scrolls until it is in sight, as in browsers. That only happens once on a page, and never if something has the focus already,
    /// or if the address names a place on the page.
    fn autofocusLocked(self: *MockHost, tab_id: types.TabID, tab: *TabState, added: []const types.NodeID, should_drain: *bool) Allocator.Error!bool {
        const tree = &tab.page.tree;
        if (added.len == 0 or tab.page.is_autofocus_over) return false;
        if (tree.focused_node_ids.count() > 0 or tree.target_id != null) {
            tab.page.is_autofocus_over = true;
            return false;
        }
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const page = forms.Page{ .arena = arena.allocator(), .tree = tree, .elements = self.elementsLocked() };
        for (added) |id| if (try page.takesFocus(tree.nodes.getPtr(id) orelse continue)) {
            var commands = [_]types.RenderOp{
                .{ .scroll_into_view = .{ .node_id = id, .anchor = .nearest, .animated = false } },
                .{ .set_focus = id },
            };
            if (try self.sendCommandsLocked(tab_id, tab, &commands)) should_drain.* = true;
            tab.page.is_autofocus_over = true;
            tab.page.scrolls.stopAround(self.allocator, tree, id);
            _ = try tree.setFocusTarget(self.allocator, id);
            tab.tree_version +%= 1;
            return true;
        };
        return false;
    }

    /// A script has made the entry in front in place, and only now says how it opens (`Transitions`). The client has to hear that before
    /// anything on the page changes, or at the latest when `update` is over.
    pub fn presentFront(self: *MockHost, tab_id: types.TabID, when: enum { before_a_change, at_the_end }) void {
        const allocator = self.allocator;
        var evicted: std.ArrayList(HistoryEntry) = .empty;
        defer {
            for (evicted.items) |*entry| entry.deinit(allocator);
            evicted.deinit(allocator);
        }
        var dropped_pages: std.ArrayList(*KeptPage) = .empty;
        defer freeKeptPages(allocator, &dropped_pages);
        var should_drain = false;
        defer if (should_drain) self.drainDeliveriesLoop();
        self.mutex.lock();
        defer self.mutex.unlock();
        const tab = if (self.is_shutdown) return else self.tabs.getPtr(tab_id) orelse return;
        const transitions = &tab.page.transitions;
        // An address that a script has planned can still make a new entry.
        if (transitions.list.items.len == 0 or (when == .at_the_end and tab.planned.items.len > 0)) return;
        defer if (when == .before_a_change) transitions.noteChange() else transitions.forgetEnded();
        const current = tab.currentEntry() orelse return;
        const id = tab.history.items[current].id;
        const hint = transitions.take(if (when == .before_a_change) .{ .front = id } else .{ .front_at_the_end = id }) orelse return;
        if (hint == .pop_to_root) {
            tab.startAnew(allocator, tab.history.orderedRemove(current), &evicted);
            tab.counted = null;
            self.dropPagesWithoutEntryLocked(tab_id, tab, evicted.items, .script_leaves_all, &dropped_pages, &should_drain);
        } else if (preservedModalHint(hint) != .none) tab.history.items[current].presentation_hint = hint;
        tab.tree_version +%= 1;
        self.sendNewEntryLocked(tab_id, tab, .same_document_replace, hint, null, &should_drain) catch {};
        leaving.updateLocked(self, tab_id, tab, &should_drain);
    }

    /// What the fragment of this address names on the page
    fn placeLocked(self: *const MockHost, arena: Allocator, tab: *const TabState, url: []const u8) Allocator.Error!places.Place {
        return places.find(&.{ .arena = arena, .tree = &tab.page.tree, .elements = self.elementsLocked() }, requests.fragmentOf(url));
    }

    /// Writes into an entry where the scroll views of the page are now.
    fn keepScrollsLocked(self: *MockHost, tab: *TabState, entry: usize) void {
        const scrolls = self.saveScrollsLocked(tab) catch return;
        scroll_positions.freeSaved(self.allocator, tab.history.items[entry].scrolls);
        tab.history.items[entry].scrolls = scrolls;
    }

    /// Tells the client which entry of the history the page in front has, without a commit.
    pub fn sendEntryLocked(self: *MockHost, tab_id: types.TabID, tab: *TabState, kind: types.NavigationKind, should_drain: *bool) Allocator.Error!void {
        const current = tab.currentEntry() orelse return;
        return self.sendNewEntryLocked(tab_id, tab, kind, preservedModalHint(tab.history.items[current].presentation_hint), null, should_drain);
    }

    fn sendNewEntryLocked(
        self: *MockHost,
        tab_id: types.TabID,
        tab: *TabState,
        kind: types.NavigationKind,
        hint: types.PresentationHint,
        source: ?types.NodeID,
        should_drain: *bool,
    ) Allocator.Error!void {
        const current = tab.currentEntry() orelse return;
        const entry = &tab.history.items[current];
        tab.page.tree.new_values.clearRetainingCapacity();
        const event = types.NavigationEvent{
            .tab_id = tab_id,
            .kind = kind,
            .url = entry.url,
            .title = entry.title,
            .entry_index = tab.clientIndex(current),
            .entry_key = entry.key,
            .presentation_hint = hint,
            .source_node_id = source,
        };
        try self.sendLocked(tab_id, .navigation, encodeNavEvent(self.allocator, &event), should_drain);
    }

    /// In programmatic mode, a test looks at what the client has asked for, and nothing else happens. Returns false in the
    /// other mode.
    fn recordNavigation(self: *MockHost, tab_id: types.TabID, action: RecordedNavAction) bool {
        var recorded = action;
        self.mutex.lock();
        defer self.mutex.unlock();
        const is_recorded = self.mode == .programmatic and !self.is_shutdown and self.tabs.contains(tab_id);
        if (is_recorded) {
            if (self.recorded_navs.append(self.allocator, .{ .tab_id = tab_id, .action = recorded })) return true else |_| {}
        }
        recorded.deinit(self.allocator);
        return self.mode == .programmatic;
    }

    /// The same for `saved_tabs.restore`
    pub fn recordRestore(self: *MockHost, tab_id: types.TabID, saved: []const u8, key: []const u8) Allocator.Error!bool {
        const own_key = try self.allocator.dupe(u8, key);
        const own_bytes = self.allocator.dupe(u8, saved) catch |err| {
            self.allocator.free(own_key);
            return err;
        };
        return self.recordNavigation(tab_id, .{ .restore = .{ .saved = own_bytes, .key = own_key } });
    }

    /// Opens a page, once the one in front agrees to be left. Another website opens in the browser. Then nothing in the tab
    /// changes, and the page hears nothing.
    pub fn openPage(self: *MockHost, tab_id: types.TabID, request: *Request, presentation_hint: types.PresentationHint, cause: Cause) void {
        const is_outside = request.content.method == .get and !self.isOwn(request.content.url);
        if (is_outside) return self.openOutside(tab_id, request.content.url, .browser, null, cause.is_from_page);
        const opening = leaving.Opening{ .request = request.retain(), .hint = presentation_hint, .cause = cause };
        leaving.leave(self, tab_id, .{ .open = opening }, cause.is_from_page);
    }

    /// Everybody has agreed, so the tab loads the page.
    pub fn loadPage(self: *MockHost, tab_id: types.TabID, request: *Request, presentation_hint: types.PresentationHint, cause: Cause) void {
        const url = request.publicURL(self.allocator) catch return;
        defer self.allocator.free(url);
        const number = navigations.begin(self, tab_id, url, .{ .request = request, .hint = presentation_hint, .cause = cause }) orelse return;
        self.show(tab_id, request, presentation_hint, .{ .push = .{ .navigation = number, .source = cause.source } }, cause);
    }

    /// Asks the server, and shows the answer. Whatever comes, the navigation of `history_mode` ends with it, unless the user has to answer
    /// first whether to leave the page. The answer can come later, on any thread.
    pub fn show(
        self: *MockHost,
        tab_id: types.TabID,
        request: *Request,
        presentation_hint: types.PresentationHint,
        history_mode: HistoryMode,
        cause: Cause,
    ) void {
        const loading = navigations.Loading.create(self.allocator, request, presentation_hint, history_mode, cause) catch
            return navigations.end(self, tab_id, history_mode.navigation().?, .no_page);
        self.askForPage(tab_id, loading);
    }

    /// Asks one server after the other, until one sends something that is no redirect. Only a page of the app's own sites is shown. The
    /// data of a form can go to another website, but then only a redirect or a file in its answer counts. Takes over `first`.
    fn askForPage(self: *MockHost, tab_id: types.TabID, first: *Loading) void {
        var loading = first;
        while (true) {
            const request = loading.request.retain();
            defer request.release();
            const is_own = self.isOwn(request.content.url);
            if (!is_own and request.content.method == .get) {
                var outcome = if (self.allocator.dupe(u8, request.content.url)) |url| Outcome{ .outside = url } else |_| Outcome.nothing;
                return self.finish(tab_id, loading, &outcome);
            }
            var question = navigations.prepare(self, tab_id, loading, is_own) orelse return;
            defer question.deinit(self);
            var resolution = self.ask(tab_id, &question, request, .{}) catch RouteResolution.not_found;
            defer resolution.deinit(self.allocator);
            if (resolution == .later) return;
            // Something newer can have come meanwhile.
            loading = (navigations.take(self, question.number) orelse return).loading;
            if (!self.receive(tab_id, loading, &resolution)) return;
        }
    }

    /// What a server has answered. Returns true if it leads to another address. Otherwise it is over with `loading`.
    fn receive(self: *MockHost, tab_id: types.TabID, loading: *Loading, resolution: *RouteResolution) bool {
        var outcome = self.outcomeOf(tab_id, loading, resolution) catch Outcome.nothing;
        if (outcome == .redirect) {
            loading.request.release();
            loading.request = outcome.redirect;
            loading.redirects += 1;
            return true;
        }
        self.finish(tab_id, loading, &outcome);
        return false;
    }

    /// Takes over both.
    fn finish(self: *MockHost, tab_id: types.TabID, loading: *Loading, outcome: *Outcome) void {
        defer loading.destroy();
        defer outcome.deinit(self.allocator);
        const number = loading.history_mode.navigation().?;
        const hint = loading.presentation_hint;
        const reason: types.AbortReason = switch (outcome.*) {
            .page => |*page| blk: {
                var mode = loading.history_mode;
                // After a redirect, nothing that was typed comes back, as in browsers.
                if (mode == .traverse and !std.mem.eql(u8, page.request.content.url, loading.first.content.url)) mode.traverse.values = null;
                const answer = leaving.Answer.create(self.allocator, .{
                    .vml = page.vml,
                    .is_from_cache = page.is_from_cache,
                    .request = page.request,
                    .presentation_hint = hint,
                    .history_mode = mode,
                }) catch break :blk .no_page;
                page.vml = "";
                if (leaving.hold(self, tab_id, answer)) return;
                defer answer.destroy(self.allocator);
                return self.showAnswer(tab_id, answer);
            },
            .failure => |*failure| blk: {
                self.failNavigation(failure, loading.history_mode, loading.first, hint, null) catch {};
                break :blk .failure;
            },
            .outside => |url| blk: {
                self.leadOutside(tab_id, number, url);
                break :blk .other_website;
            },
            .file => |*file| switch (files.offer(self, tab_id, number, file, loading.cause) catch .is_known) {
                .is_known => .file,
                .is_one_too_many => blk: {
                    const url = file.request.publicURL(self.allocator) catch break :blk .failure;
                    defer self.allocator.free(url);
                    const failure = types.NavigationFailure{ .tab_id = tab_id, .url = url, .message = "This tab loads too many files at the same time." };
                    self.failNavigation(&failure, loading.history_mode, loading.first, hint, null) catch {};
                    break :blk .failure;
                },
            },
            .nothing => .no_page,
            .redirect => unreachable,
        };
        navigations.end(self, tab_id, number, reason);
    }

    /// Shows a page that a server has sent.
    pub fn showAnswer(self: *MockHost, tab_id: types.TabID, page: *const leaving.Answer) void {
        if (self.commitVML(page.vml, page.is_from_cache, tab_id, page.request, page.presentation_hint, page.history_mode, false)) |commit_wire| {
            if (commit_wire) |bytes| self.allocator.free(bytes);
        } else |_| {}
        // This only counts if there was no memory for the page, or if its entry is gone.
        if (page.history_mode.navigation()) |number| navigations.end(self, tab_id, number, .no_page);
    }

    /// Whether a page of the tab has to agree before this one is shown. If it cannot be read, the page in front stays, so it
    /// hears nothing.
    fn canAnybodyObject(self: *MockHost, tab_id: types.TabID, vml: []const u8) bool {
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            const tab = self.tabs.getPtr(tab_id) orelse return false;
            tab.page.has_cancelled = false;
            if (!leaving.isAnybodyInterested(self, tab)) return false;
        }
        var node_id: types.NodeID = 1;
        var envelope = vml_parser.parseEnvelopeEx(self.allocator, vml, null, .{}, &node_id, null) catch return false;
        envelope.deinit(self.allocator);
        return true;
    }

    /// A test gives a page as if a server had sent it. If another page has to be asked first, the commit comes later, and nobody
    /// gets it here.
    fn showVML(
        self: *MockHost,
        tab_id: types.TabID,
        request: *Request,
        vml: []const u8,
        is_from_cache: bool,
        presentation_hint: types.PresentationHint,
        want_commit_wire: bool,
    ) HostError!?[]u8 {
        if (!self.canAnybodyObject(tab_id, vml)) return self.commitVML(vml, is_from_cache, tab_id, request, presentation_hint, .push_or_hint, want_commit_wire);
        const copy = try self.allocator.dupe(u8, vml);
        const page = leaving.Answer.create(self.allocator, .{
            .vml = copy,
            .is_from_cache = is_from_cache,
            .request = request,
            .presentation_hint = presentation_hint,
            .history_mode = .push_or_hint,
        }) catch |err| {
            self.allocator.free(copy);
            return err;
        };
        const next = leaving.prepare(self, tab_id, .{ .show = page }, false) orelse return null;
        if (next != .show) {
            leaving.goOn(self, tab_id, next);
            return null;
        }
        defer next.show.destroy(self.allocator);
        return self.commitVML(next.show.vml, next.show.is_from_cache, tab_id, next.show.request, next.show.presentation_hint, next.show.history_mode, want_commit_wire);
    }

    /// Where a navigation ends, or goes on
    const Outcome = union(enum) {
        /// The request is the last one, after all redirects.
        page: struct { vml: []const u8, is_from_cache: bool, request: *Request },
        /// Nothing on the screen changes.
        nothing,
        file: files.Answer,
        failure: types.NavigationFailure,
        /// The address of another website, for the browser
        outside: []const u8,
        redirect: *Request,

        fn deinit(self: *Outcome, allocator: Allocator) void {
            switch (self.*) {
                .page => |page| {
                    allocator.free(page.vml);
                    page.request.release();
                },
                .nothing => {},
                .file => |*file| file.deinit(allocator),
                .failure => |*failure| failure.deinit(allocator),
                .outside => |url| allocator.free(url),
                .redirect => |request| request.release(),
            }
        }
    };

    /// What the answer to the request of `loading` means
    fn outcomeOf(self: *MockHost, tab_id: types.TabID, loading: *const Loading, resolution: *RouteResolution) Allocator.Error!Outcome {
        const request = loading.request;
        const is_own = self.isOwn(request.content.url);
        const response = switch (resolution.*) {
            .answer => |*answer| answer,
            .failure => |failure| {
                // Another website has answered, so nothing changes.
                if (!is_own and failure.status != null) return self.ignoreAnswer(tab_id, request);
                const url = try request.publicURL(self.allocator);
                errdefer self.allocator.free(url);
                const message = try dupeOwnedStr(self.allocator, failure.message);
                return .{ .failure = .{ .tab_id = tab_id, .url = url, .message = message, .status_code = failure.status, .is_offline = failure.has_no_network } };
            },
            .not_found => return self.failureOf(tab_id, request, null, "No VML route registered for {s}"),
            .later => unreachable,
        };
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        switch (try requests.meaningOf(arena, response, try self.dialectOf(arena, tab_id))) {
            .nothing => return .nothing,
            .redirect => {
                const next = try request.redirected(response.status, response.location.?) orelse
                    return self.failureOf(tab_id, request, response.status, "The answer redirects to an address that is not valid: {s}");
                var is_followed = false;
                defer if (!is_followed) next.release();
                if (try self.refusalOf(arena, next)) |reason| return switch (reason) {
                    .credentials => self.failureOf(tab_id, request, response.status, "The answer redirects to an address with a user name or a password: {s}"),
                    .policy => self.failureOf(tab_id, request, response.status, "The answer redirects to an address that the page with the form does not allow: {s}"),
                };
                if (loading.redirects == MAX_REDIRECTS) return self.failureOf(tab_id, next, null, "Too many redirects, the last one to {s}");
                is_followed = true;
                return .{ .redirect = next };
            },
            .file => |file| {
                const name = try self.allocator.dupe(u8, try file_names.nameOf(arena, file.disposition, request.content.url));
                errdefer self.allocator.free(name);
                const media_type = try self.allocator.dupe(u8, file.media_type);
                defer resolution.* = .not_found;
                return .{ .file = .{
                    .request = request.retain(),
                    .request_number = loading.request_number,
                    .response = response.*,
                    .name = name,
                    .media_type = media_type,
                    .is_attachment = file.disposition.is_attachment,
                } };
            },
            .page, .failure => |_, meaning| {
                if (!is_own) return self.ignoreAnswer(tab_id, request);
                if (meaning == .failure) return self.failureOf(tab_id, request, response.status, "The answer has no VML page: {s}");
                // Only a file can come in pieces.
                if (response.ending != .complete) return self.failureOf(tab_id, request, null, "The connection has broken off: {s}");
                const vml = try self.allocator.dupe(u8, response.body);
                errdefer self.allocator.free(vml);
                const answered = try request.answered(try requests.policyOf(arena, response), requests.referrerPolicyOf(response));
                return .{ .page = .{ .vml = vml, .is_from_cache = loading.is_from_cache, .request = answered } };
            },
        }
    }

    /// Why a redirect must not lead there. Null if it can.
    fn refusalOf(self: *MockHost, arena: Allocator, next: *const Request) Allocator.Error!?enum { credentials, policy } {
        // The client refuses the address of another website itself, but it never hears where data goes.
        const is_seen = next.content.method == .get and !self.isOwn(next.content.url);
        if (!is_seen and try addresses.hasCredentials(self.allocator, next.content.url)) return .credentials;
        const sender = next.content.sender orelse return null;
        const page = try addresses.resolveOnPage(arena, sender.url, sender.url) orelse return null;
        const url = try addresses.resolveOnPage(arena, next.content.url, sender.url) orelse return null;
        return if (try content_policy.findRefusal(arena, sender.policy, .form, page, url, true) == null) null else .policy;
    }

    fn ignoreAnswer(self: *MockHost, tab_id: types.TabID, request: *const Request) Allocator.Error!Outcome {
        const url = try request.publicURL(self.allocator);
        defer self.allocator.free(url);
        const message = try std.fmt.allocPrint(self.allocator, "The answer of another website is not shown: {s}", .{url});
        defer self.allocator.free(message);
        self.emitConsole(tab_id, .@"error", message);
        return .nothing;
    }

    /// `format` has a place for the address.
    fn failureOf(self: *MockHost, tab_id: types.TabID, request: *Request, status: ?i32, comptime format: []const u8) Allocator.Error!Outcome {
        const url = try request.publicURL(self.allocator);
        errdefer self.allocator.free(url);
        const message = try std.fmt.allocPrint(self.allocator, format, .{url});
        return .{ .failure = .{ .tab_id = tab_id, .url = url, .message = message, .status_code = status } };
    }

    /// Somebody opens an address outside of this tab. In most browsers, such a link ends what the tab loads, for example a link to a
    /// mail, but not one for a new window.
    pub fn openOutside(self: *MockHost, tab_id: types.TabID, url: []const u8, target: types.OpenTarget, window_name: ?[]const u8, is_from_page: bool) void {
        self.mutex.lock();
        var should_drain = false;
        const known_tab = if (self.is_shutdown) null else self.tabs.getPtr(tab_id);
        if (known_tab) |tab| {
            const can_end = !is_from_page or navigations.canPageEnd(tab);
            if (target == .browser and can_end) navigations.supersedeLocked(self, tab_id, tab, .new_page, &should_drain);
            self.sendAddressLocked(&.{ .tab_id = tab_id, .url = url, .target = target, .has_user_activation = self.takeTapLocked(tab_id), .window_name = window_name }, &should_drain);
        }
        self.mutex.unlock();
        if (should_drain) self.drainDeliveriesLoop();
    }

    /// The server leads this navigation out of the app.
    fn leadOutside(self: *MockHost, tab_id: types.TabID, number: u64, url: []const u8) void {
        self.mutex.lock();
        var should_drain = false;
        const known_tab = if (self.is_shutdown) null else self.tabs.getPtr(tab_id);
        if (known_tab) |tab| if (tab.isUnderWay(number)) {
            const navigation = &tab.navigation.?;
            const has_tapped = navigation.beginning.cause.is_retry_of_user or if (navigation.tap) |tap| tab.useUp(tap) else false;
            self.sendAddressLocked(&.{ .tab_id = tab_id, .url = url, .target = .browser, .has_user_activation = has_tapped }, &should_drain);
        };
        self.mutex.unlock();
        if (should_drain) self.drainDeliveriesLoop();
    }

    /// `window.open()`. Returns false if the address is not valid. `target` is the name of the window, and the app decides what `features`
    /// means. What this tab loads goes on.
    pub fn openWindow(self: *MockHost, tab_id: types.TabID, address: []const u8, target: []const u8, features: []const u8) Allocator.Error!bool {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var should_drain = false;
        defer if (should_drain) self.drainDeliveriesLoop();
        self.mutex.lock();
        defer self.mutex.unlock();
        const tab = self.tabs.getPtr(tab_id) orelse return true;
        const url = try (try addresses.resolveOnPage(arena, address, tab.page.address()) orelse return false).write(arena);
        const is_own = self.isOwnLocked(url);
        const is_named = target.len > 0 and !std.ascii.eqlIgnoreCase(target, "_blank");
        self.sendAddressLocked(&.{
            .tab_id = tab_id,
            .url = url,
            .target = if (is_own) .new_window else .browser,
            .has_user_activation = self.takeTapLocked(tab_id),
            .window_name = if (is_own and is_named) target else null,
            .window_features = features,
        }, &should_drain);
        return true;
    }

    /// Asks the client to open an address in the browser, or in another window of the app.
    fn sendAddressLocked(self: *MockHost, message: *const types.OpenURL, should_drain: *bool) void {
        self.sendLocked(message.tab_id, .open_url, encodeOpenURL(self.allocator, message), should_drain) catch {};
    }

    pub fn isOwnLocked(self: *const MockHost, url: []const u8) bool {
        return isOwnAddress(self.allocator, self.sites orelse return true, url) catch false;
    }

    fn isOwn(self: *MockHost, url: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.isOwnLocked(url);
    }

    /// Repeats the last navigation that has failed, or loads the page again if none has.
    pub fn retry(self: *MockHost, tab_id: types.TabID, is_from_user: bool) void {
        if (self.recordNavigation(tab_id, .{ .retry = is_from_user })) return;
        const consent: Consent = if (is_from_user) .ask else .never_ask;
        self.mutex.lock();
        const tab = self.tabs.getPtr(tab_id) orelse return self.mutex.unlock();
        switch (tab.failed orelse .reload) {
            .reload => {
                self.mutex.unlock();
                self.reloadPage(tab_id, consent, .{ .is_retry_of_user = is_from_user });
            },
            .traverse => |step| {
                self.mutex.unlock();
                self.takeStep(tab_id, .{ .to = step.to, .named_for = step.named_for, .consent = consent, .cause = .{ .is_retry_of_user = is_from_user } });
            },
            .open => |failed| {
                if (failed.request.content.method == .post) return self.askAndUnlock(tab_id, tab, .retry, consent);
                const cause = Cause{ .source = failed.source, .is_retry_of_user = is_from_user };
                const opening = leaving.Opening{ .request = failed.request.retain(), .hint = failed.presentation_hint, .cause = cause, .is_without_user = !is_from_user };
                self.mutex.unlock();
                leaving.leave(self, tab_id, .{ .open = opening }, false);
            },
            .unsent => |submission| {
                if (is_from_user) tab.failed = null;
                self.mutex.unlock();
                if (!is_from_user) return;
                submission.cause = .{ .source = submission.cause.source, .hint = submission.cause.hint, .is_retry_of_user = true };
                form_submission.send(self, tab_id, submission) catch {};
            },
        }
    }

    /// Asks whether to send a form a second time, because an order could then happen twice. Call it with the mutex locked.
    fn askAndUnlock(self: *MockHost, tab_id: types.TabID, tab: *TabState, about: @FieldType(TabState.Question, "about"), consent: Consent) void {
        var should_drain = false;
        if (consent == .ask) self.askLocked(tab_id, tab, about, &should_drain) catch {};
        self.mutex.unlock();
        if (should_drain) self.drainDeliveriesLoop();
    }

    pub fn askLocked(self: *MockHost, tab_id: types.TabID, tab: *TabState, about: @FieldType(TabState.Question, "about"), should_drain: *bool) Allocator.Error!void {
        if (tab.question) |question| {
            if (std.meta.eql(question.about, about)) return;
            self.cancelRequestLocked(tab_id, tab, .{ .kind = .dialog, .id = question.id }, should_drain);
        }
        const id = self.nextRequestIDLocked();
        const origin = try originOf(self.allocator, tab.page.document.url);
        defer self.allocator.free(origin);
        const dialog = types.DialogRequest{ .id = id, .tab_id = tab_id, .kind = .send_again, .origin = origin, .message = "", .default_text = "" };
        try tab.page.pending_requests.put(self.allocator, .{ .kind = .dialog, .id = id }, {});
        tab.question = .{ .id = id, .about = about };
        try self.sendLocked(tab_id, .dialog_request, encodeDialogRequest(self.allocator, &dialog), should_drain);
    }

    /// The user has answered.
    fn answerQuestion(self: *MockHost, tab_id: types.TabID, question: TabState.Question, is_accepted: bool) void {
        switch (question.about) {
            .reload => |cause| if (is_accepted) self.loadAgain(tab_id, .{ .consent = .given, .cause = cause }),
            .retry => if (is_accepted) {
                self.mutex.lock();
                const tab = self.tabs.getPtr(tab_id) orelse return self.mutex.unlock();
                const request, const hint, const source = switch (tab.failed orelse return self.mutex.unlock()) {
                    .open => |failed| .{ failed.request.retain(), failed.presentation_hint, failed.source },
                    .reload, .traverse, .unsent => return self.mutex.unlock(),
                };
                self.mutex.unlock();
                defer request.release();
                self.openPage(tab_id, request, hint, .{ .source = source, .is_retry_of_user = true });
            },
            .traverse => |step| {
                if (is_accepted) return self.traverse(tab_id, .{ .to = step.to, .named_for = step.named_for, .consent = .given, .cause = step.cause });
                self.sayThatPageStays(tab_id);
            },
            .file => |id| if (is_accepted) files.loadAgain(self, id),
        }
    }

    /// A step through the history ends where it has begun. The client can have gone back already.
    fn sayThatPageStays(self: *MockHost, tab_id: types.TabID) void {
        self.mutex.lock();
        var should_drain = false;
        if (self.tabs.getPtr(tab_id)) |tab| self.sendEntryLocked(tab_id, tab, .same_document_traverse, &should_drain) catch {};
        self.mutex.unlock();
        if (should_drain) self.drainDeliveriesLoop();
    }

    pub fn reload(self: *MockHost, tab_id: types.TabID) void {
        if (!self.recordNavigation(tab_id, .reload)) self.reloadPage(tab_id, .ask, .{});
    }

    /// Ends what the tab loads. The page in front stays.
    pub fn stop(self: *MockHost, tab_id: types.TabID) void {
        if (!self.recordNavigation(tab_id, .stop)) navigations.stop(self, tab_id, .client);
    }

    /// The page hears `beforeunload` first, if it can be loaded again at all.
    pub fn reloadPage(self: *MockHost, tab_id: types.TabID, consent: Consent, cause: Cause) void {
        self.mutex.lock();
        const entry = (if (self.tabs.getPtr(tab_id)) |tab| tab.entryToReload() else null) orelse return self.mutex.unlock();
        if (self.refuseForeignAddress(tab_id, entry.url)) return;
        const is_silent = entry.request.content.method == .post and consent == .never_ask;
        self.mutex.unlock();
        if (!is_silent) leaving.leave(self, tab_id, .{ .reload = .{ .consent = consent, .cause = cause } }, cause.is_from_page);
    }

    /// Everybody has agreed. Only the server can still send another page, or none.
    pub fn loadAgain(self: *MockHost, tab_id: types.TabID, reloading: leaving.Reload) void {
        self.mutex.lock();
        const tab_ptr = if (self.is_shutdown) null else self.tabs.getPtr(tab_id);
        const tab = tab_ptr orelse return self.mutex.unlock();
        const entry = tab.entryToReload() orelse return self.mutex.unlock();
        const is_post = entry.request.content.method == .post;
        if (is_post and reloading.consent != .given) return self.askAndUnlock(tab_id, tab, .{ .reload = reloading.cause }, reloading.consent);
        var target_entry = entry.clone(self.allocator) catch return self.mutex.unlock();
        defer target_entry.deinit(self.allocator);
        const hint = preservedModalHint(target_entry.presentation_hint);
        const beginning = navigations.Beginning{ .request = target_entry.request, .hint = hint, .cause = reloading.cause };
        const number = self.beginEntryAndUnlock(tab_id, tab, &target_entry, beginning, true);

        const mode = HistoryMode{ .reload_current = .{ .navigation = number } };
        if (is_post or target_entry.vml.len == 0 or self.hasRoute(tab_id, target_entry.request)) return self.show(tab_id, target_entry.request, hint, mode, reloading.cause);
        // A test has given the page without a route.
        self.showSource(tab_id, &target_entry, false, hint, mode);
    }

    /// The tab goes to an entry that is there already. Call it with the mutex locked.
    fn beginEntryAndUnlock(self: *MockHost, tab_id: types.TabID, tab: *TabState, entry: *const HistoryEntry, beginning: navigations.Beginning, is_loading: bool) u64 {
        var should_drain = false;
        const number = navigations.beginLocked(self, tab_id, tab, beginning, &should_drain);
        const started = types.NavigationStarted{ .tab_id = tab_id, .url = entry.url, .entry_key = entry.key, .presentation_hint = beginning.hint };
        if (is_loading) navigations.tellLocked(self, tab_id, tab, &started, &should_drain);
        self.mutex.unlock();
        if (should_drain) self.drainDeliveriesLoop();
        return number;
    }

    /// Builds the page of an entry again from what the server has sent the last time.
    fn showSource(self: *MockHost, tab_id: types.TabID, entry: *const HistoryEntry, is_from_cache: bool, hint: types.PresentationHint, mode: HistoryMode) void {
        self.showAnswer(tab_id, &.{ .vml = entry.vml, .is_from_cache = is_from_cache, .request = entry.request, .presentation_hint = hint, .history_mode = mode });
    }

    /// The user leaves everything that a step back goes over.
    pub fn goHistory(self: *MockHost, tab_id: types.TabID, delta: i64) void {
        const steps = std.math.clamp(delta, -MAX_HISTORY_DELTA, MAX_HISTORY_DELTA);
        if (steps == 0 or self.recordNavigation(tab_id, .{ .go_history = steps })) return;
        self.mutex.lock();
        const tab = self.tabs.getPtr(tab_id) orelse return self.mutex.unlock();
        const here = if (tab.currentEntry()) |current| tab.history.items[current].id else null;
        const is_on_its_way = tab.destination() != null and tab.destination() != here;
        const step = if (tab.entryInDistance(steps, false)) |id| tab.noteStep(id, false) else null;
        self.mutex.unlock();
        if (step) |counted| return self.takeCountedStep(tab_id, counted);
        // The client can have gone back already.
        if (!is_on_its_way) self.sayThatPageStays(tab_id);
    }

    pub fn takeCountedStep(self: *MockHost, tab_id: types.TabID, step: leaving.Step) void {
        defer self.letGoOfStep(tab_id, step);
        self.takeStep(tab_id, step);
    }

    /// This call does nothing more for the step.
    pub fn letGoOfStep(self: *MockHost, tab_id: types.TabID, step: leaving.Step) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const tab = self.tabs.getPtr(tab_id) orelse return;
        const newest = if (tab.counted) |*known| known else return;
        if (newest.step.number != step.number) return;
        newest.calls -= 1;
        if (newest.calls == 0) tab.counted = null;
    }

    /// The user goes to an entry that a stack of the client shows. It can be outside of the history. `left` has the keys of the
    /// entries that the user goes back from, so that no stack shows them any more (client-spec 9.1).
    pub fn returnToEntry(self: *MockHost, tab_id: types.TabID, key: []const u8, url: []const u8, left: []const []const u8) void {
        const step = self.planReturn(tab_id, key, url, left) catch return;
        if (step) |known| self.takeCountedStep(tab_id, known);
    }

    fn planReturn(self: *MockHost, tab_id: types.TabID, key: []const u8, url: []const u8, left: []const []const u8) Allocator.Error!?leaving.Step {
        const allocator = self.allocator;
        if (self.mode == .programmatic) {
            var action = RecordedNavAction{ .return_to_entry = .{ .key = try dupeOwnedStr(allocator, key), .url = "", .left = &.{} } };
            errdefer action.deinit(allocator);
            action.return_to_entry.url = try dupeOwnedStr(allocator, url);
            action.return_to_entry.left = try types.dupeStringSlice(allocator, left);
            _ = self.recordNavigation(tab_id, action);
            return null;
        }
        var evicted: std.ArrayList(HistoryEntry) = .empty;
        defer {
            for (evicted.items) |*entry| entry.deinit(allocator);
            evicted.deinit(allocator);
        }
        self.mutex.lock();
        defer self.mutex.unlock();
        const tab = if (self.is_shutdown) return null else self.tabs.getPtr(tab_id) orelse return null;
        const id = if (tab.entryWithKey(key)) |known| known.id else blk: {
            // The engine does not have it any more, so it makes a new one, and then asks the server.
            const request = try Request.create(allocator, .{ .url = url });
            defer request.release();
            var entry = try HistoryEntry.init(allocator, &.{ .url = url }, request, "", .none);
            errdefer entry.deinit(allocator);
            try self.nameEntryLocked(tab, &entry);
            if (key.len > 0) {
                const own_key = try dupeOwnedStr(allocator, key);
                freeOwnedStr(allocator, entry.key);
                entry.key = own_key;
            }
            try tab.makeRoom(allocator);
            tab.last_page_number += 1;
            entry.page_number = tab.last_page_number;
            tab.dropFromHistory(allocator, entry, &evicted);
            break :blk entry.id;
        };
        const step = tab.noteStep(id, true);
        const asked_about = if (tab.departure) |*departure| departure.stepInQuestion() else null;
        for (left) |one| if (tab.entryWithKey(one)) |entry| {
            if (asked_about == null or entry.named_for != asked_about.?) entry.named_for = step.named_for.?;
        };
        return step;
    }

    /// No stack of the client shows this entry any more, although the user has not gone back from it.
    pub fn forgetEntry(self: *MockHost, tab_id: types.TabID, key: []const u8) void {
        if (self.recordNavigation(tab_id, .{ .forget_entry = dupeOwnedStr(self.allocator, key) catch return })) return;
        var forgotten: ?HistoryEntry = null;
        defer if (forgotten) |*entry| entry.deinit(self.allocator);
        var dropped_pages: std.ArrayList(*KeptPage) = .empty;
        defer freeKeptPages(self.allocator, &dropped_pages);
        var should_drain = false;
        defer if (should_drain) self.drainDeliveriesLoop();
        self.mutex.lock();
        defer self.mutex.unlock();
        const tab = if (self.is_shutdown) return else self.tabs.getPtr(tab_id) orelse return;
        const current = tab.currentEntry() orelse return;
        const entry = tab.entryWithKey(key) orelse return;
        if (entry.is_left or entry.id == tab.history.items[current].id or entry.id == tab.pendingEntry()) return;
        const page_number = entry.page_number;
        entry.is_left = true;
        forgotten = tab.takeFromOutside(entry.id);
        if (tab.kept_pages.get(page_number)) |kept| {
            if (kept.page.has_cancelled and !tab.isShown(page_number)) leaving.warnAboutLocked(self, tab_id, &kept.page, .client_has_forgotten, &should_drain);
        }
        self.dropPagesWithoutEntryLocked(tab_id, tab, &.{}, .client_has_forgotten, &dropped_pages, &should_drain);
        leaving.updateLocked(self, tab_id, tab, &should_drain);
    }

    /// The page in front hears `beforeunload` first, if the step leads to another one.
    pub fn takeStep(self: *MockHost, tab_id: types.TabID, step: leaving.Step) void {
        self.mutex.lock();
        const tab_ptr = if (self.is_shutdown) null else self.tabs.getPtr(tab_id);
        const tab = tab_ptr orelse return self.mutex.unlock();
        if (tab.isOvertaken(step)) return self.mutex.unlock();
        const entry = tab.entryWithID(step.to) orelse {
            self.mutex.unlock();
            return self.sayThatPageStays(tab_id);
        };
        if (tab.isInFront(entry)) {
            const has_to_ask = leaving.losesCoveredPage(tab, step);
            var should_drain = false;
            if (!has_to_ask and !step.cause.is_from_page) leaving.stayOnPageLocked(self, tab_id, tab, step, &should_drain);
            self.mutex.unlock();
            if (should_drain) self.drainDeliveriesLoop();
            if (!has_to_ask) return self.moveWithinPage(tab_id, step) catch {};
        } else {
            if (self.refuseForeignAddress(tab_id, entry.url)) return self.sayThatPageStays(tab_id);
            const is_silent = entry.request.content.method == .post and step.consent == .never_ask and !tab.hasKept(entry.page_number);
            self.mutex.unlock();
            if (is_silent) return;
        }
        leaving.leave(self, tab_id, .{ .step = step }, step.cause.is_from_page);
    }

    /// Everybody has agreed. Only the server can still send another page, or none.
    pub fn traverse(self: *MockHost, tab_id: types.TabID, step: leaving.Step) void {
        self.dropOldPages();
        var next: ?Unfinished = .{ .step = step };
        while (next) |one| next = self.goToEntry(tab_id, one);
    }

    /// A step that still has to be carried out, and the navigation in which it is. Null if that has not begun yet.
    const Unfinished = struct { step: leaving.Step, navigation: ?u64 = null };

    /// Returns what still has to happen, because this step could not show a page that the engine has kept.
    fn goToEntry(self: *MockHost, tab_id: types.TabID, unfinished: Unfinished) ?Unfinished {
        const step = unfinished.step;
        self.mutex.lock();
        const tab_ptr = if (self.is_shutdown) null else self.tabs.getPtr(tab_id);
        const tab = tab_ptr orelse {
            self.mutex.unlock();
            return null;
        };
        const is_over = if (unfinished.navigation) |number| !tab.isUnderWay(number) else tab.isOvertaken(step);
        if (is_over) {
            self.mutex.unlock();
            return null;
        }
        // It begins anew. The client has not heard of it.
        if (unfinished.navigation != null) navigations.arriveLocked(tab);
        const target = tab.entryWithID(step.to) orelse {
            self.mutex.unlock();
            self.sayThatPageStays(tab_id);
            return null;
        };
        if (tab.isInFront(target)) {
            self.mutex.unlock();
            self.moveWithinPage(tab_id, step) catch {};
            return null;
        }
        if (target.request.content.method == .post and !tab.hasKept(target.page_number) and step.consent != .given) {
            var asked = step;
            asked.number = null;
            self.askAndUnlock(tab_id, tab, .{ .traverse = asked }, step.consent);
            return null;
        }
        var entry = target.clone(self.allocator) catch {
            self.mutex.unlock();
            self.sayThatPageStays(tab_id);
            return null;
        };
        defer entry.deinit(self.allocator);
        // From now on, nobody else changes or frees it.
        const kept = tab.kept_pages.get(entry.page_number);
        const is_taken = tab.taken_pages.contains(entry.page_number);
        if (kept) |box| {
            _ = tab.kept_pages.orderedRemove(entry.page_number);
            tab.taken_pages.putAssumeCapacity(entry.page_number, box);
        }
        const hint = preservedModalHint(entry.presentation_hint);
        const beginning = navigations.Beginning{ .request = entry.request, .hint = hint, .step = step, .cause = step.cause };
        // If the engine has kept the page, nothing has to be loaded.
        const number = self.beginEntryAndUnlock(tab_id, tab, &entry, beginning, kept == null and !is_taken);
        // An older step has the page right now. When it lets go of it, it carries this one out.
        if (is_taken) return null;

        var history_mode = HistoryMode{ .traverse = .{ .step = step, .navigation = number, .scrolls = entry.scrolls, .values = entry.values } };
        if (kept) |box| {
            const is_other_entry = box.entry_id != step.to;
            const is_other_place = !requests.haveSameFragment(box.page.address(), entry.url);
            // Without a request, a test has emitted it.
            if (box.page.request != null) box.page.takeAddress(self.allocator, &entry) catch {};
            // At another entry, it only scrolls after its scripts have heard of the step.
            const is_shown = self.restorePage(tab_id, box, hint, history_mode, if (is_other_entry) &.{} else entry.scrolls) catch false;
            if (!is_shown) return self.letGoOfPage(tab_id, box, number);
            box.destroy(self.allocator);
            if (is_other_entry) self.arriveWithinPage(tab_id, step.to, .step, is_other_place) catch {};
            self.deliverWaitingAnswers(tab_id);
            return null;
        }
        if (entry.scroll_restoration == .manual) history_mode.traverse.scrolls = &.{};
        // The engine does not have the page any more, so it builds it again, or the server sends it again.
        if (entry.vml.len > 0) self.showSource(tab_id, &entry, true, hint, history_mode) else self.show(tab_id, entry.request, hint, history_mode, step.cause);
        return null;
    }

    /// The step in `navigation` could not show a page. If something newer has come first, the page waits on, as the user has left it. Returns
    /// the newest step to this page, which has waited for it. If there was no memory for the page, it goes, and the same step has to load it.
    fn letGoOfPage(self: *MockHost, tab_id: types.TabID, kept: *KeptPage, navigation: u64) ?Unfinished {
        var dropped_pages: std.ArrayList(*KeptPage) = .empty;
        defer freeKeptPages(self.allocator, &dropped_pages);
        var should_drain = false;
        defer if (should_drain) self.drainDeliveriesLoop();
        self.mutex.lock();
        defer self.mutex.unlock();
        const tab = self.tabs.getPtr(tab_id) orelse {
            dropped_pages.append(self.allocator, kept) catch kept.destroy(self.allocator);
            return null;
        };
        const page_number = kept.page.number;
        _ = tab.taken_pages.swapRemove(page_number);
        const has_failed = tab.isUnderWay(navigation);
        if (has_failed or tab.countEntriesOf(page_number) == 0) {
            self.dropPageLocked(tab_id, tab, kept, if (tab.canAsk(kept)) .memory else null, &dropped_pages, &should_drain);
        } else {
            if (kept.page.request != null) if (tab.entryWithID(kept.entry_id)) |entry| kept.page.takeAddress(self.allocator, entry) catch {};
            tab.kept_pages.putAssumeCapacity(page_number, kept);
        }
        leaving.updateLocked(self, tab_id, tab, &should_drain);

        const newest = tab.navigation orelse return null;
        const step = newest.beginning.step orelse return null;
        const has_waited = if (tab.entryWithID(step.to)) |entry| entry.page_number == page_number else false;
        return if (has_failed or has_waited) .{ .step = step, .navigation = newest.number } else null;
    }

    pub fn requestResync(self: *MockHost, tab_id: types.TabID) void {
        self.mutex.lock();
        if (self.is_shutdown or !self.tabs.contains(tab_id)) {
            self.mutex.unlock();
            return;
        }
        self.resync_request_count += 1;
        if (self.mode == .programmatic) {
            self.mutex.unlock();
            return;
        }
        self.mutex.unlock();

        // Retry loop prevents stale/overtaken snapshots while keeping tree encoding outside the lock.
        // On the final attempt under extreme contention, hold the lock across materialize+encode.
        var attempt: usize = 0;
        while (attempt < 4) : (attempt += 1) {
            const hold_lock = (attempt == 3);
            self.mutex.lock();
            if (self.is_shutdown) {
                self.mutex.unlock();
                return;
            }
            const tab_ptr = self.tabs.getPtr(tab_id) orelse {
                self.mutex.unlock();
                return;
            };
            const snap_tree_ver = tab_ptr.tree_version;
            var root = (tab_ptr.page.tree.materialize(self.allocator) catch null) orelse {
                self.mutex.unlock();
                return;
            };
            defer root.deinit(self.allocator);
            var document = tab_ptr.page.document.clone(self.allocator) catch {
                self.mutex.unlock();
                return;
            };
            defer document.deinit(self.allocator);
            const reset_op = types.RenderOp{ .reset_document = document.withRoot(root) };
            var scrolls: std.ArrayList(types.RenderOp) = .empty;
            defer scrolls.deinit(self.allocator);
            tab_ptr.page.scrolls.repeat(self.allocator, &tab_ptr.page.tree, &scrolls) catch {};
            const ops = tab_ptr.page.tree.copyWithAnswers(self.allocator, reset_op, scrolls.items) catch {
                self.mutex.unlock();
                return;
            };
            defer MutableTree.freeCopyWithAnswers(self.allocator, ops);
            if (!hold_lock) {
                self.mutex.unlock();
            }

            // Stage & encode with placeholder sequence=0; patch exact sequence atomically under lock.
            const commit = types.RenderCommit{
                .tab_id = tab_id,
                .sequence = 0,
                .ops = ops,
            };
            const payload = encodeRenderCommit(self.allocator, &commit) catch {
                if (hold_lock) self.mutex.unlock();
                return;
            };

            if (!hold_lock) {
                self.mutex.lock();
            }
            if (self.is_shutdown) {
                self.mutex.unlock();
                self.allocator.free(payload);
                return;
            }
            const cur_tab = self.tabs.getPtr(tab_id) orelse {
                self.mutex.unlock();
                self.allocator.free(payload);
                return;
            };
            if (!hold_lock and cur_tab.tree_version != snap_tree_ver) {
                self.mutex.unlock();
                self.allocator.free(payload);
                continue;
            }

            // Ensure delivery capacity BEFORE allocating sequence (transactional).
            if (self.delegate_box != null) {
                self.pending_deliveries.ensureUnusedCapacity(self.allocator, 1) catch {
                    self.mutex.unlock();
                    self.allocator.free(payload);
                    return;
                };
            }
            const seq = cur_tab.allocateSequence();
            // Patch `sequence` field at wire offset 12..20 (after magic:u32 + tab_id:u64).
            std.mem.writeInt(u64, payload[12..20], seq, .little);

            var kept = false;
            var should_drain = self.enqueueDeliveryLocked(.{
                .kind = .render_commit,
                .tab_id = tab_id,
                .payload = payload,
            }, &kept);
            if (self.repeatHoverLocked(tab_id, cur_tab)) should_drain = true;
            self.mutex.unlock();
            if (!kept) self.allocator.free(payload);
            if (should_drain) self.drainDeliveriesLoop();
            return;
        }
    }

    // ========================================================================
    // Input, Dialogs & Direct VML / Programmatic Emissions
    // ========================================================================

    pub fn dispatchInputWire(self: *MockHost, tab_id: types.TabID, input_wire: []const u8) void {
        var dec = wire.Decoder.init(input_wire);
        var event = dec.readInputEvent(self.allocator) catch return;
        defer event.deinit(self.allocator);
        dec.expectEnd() catch return;
        self.dispatchInput(tab_id, &event, input_wire);
    }

    pub fn dispatchInput(self: *MockHost, tab_id: types.TabID, event: *const types.InputEvent, raw_wire_opt: ?[]const u8) void {
        self.mutex.lock();
        const input_tab = if (self.is_shutdown) null else self.tabs.getPtr(tab_id);
        if (input_tab == null) {
            self.mutex.unlock();
            return;
        }
        const is_user_activation = switch (event.*) {
            .activate, .key => true,
            .edit_control => |edit| edit.is_from_user,
            .custom_event => |custom| custom.is_from_user,
            .ime, .focus, .hover, .set_validity => false,
        };
        var should_drain = false;
        if (is_user_activation) {
            input_tab.?.last_user_input_ns = self.nowLocked();
            input_tab.?.tap_count += 1;
            self.touchPageLocked(tab_id, input_tab.?, event, &should_drain);
        }
        const page_number = input_tab.?.page.number;
        if (event.clone(self.allocator)) |cloned_ev| {
            self.recorded_inputs.push(self.allocator, .{ .tab_id = tab_id, .event = cloned_ev }) catch {
                var tmp = cloned_ev;
                tmp.deinit(self.allocator);
            };
        } else |_| {}
        const mode = self.mode;
        self.mutex.unlock();
        if (should_drain) self.drainDeliveriesLoop();
        if (mode != .local_vml) return self.callInputHook(tab_id, event, raw_wire_opt);

        self.beginTask(tab_id);
        defer if (event.* == .activate) self.finishClick(tab_id, page_number, event.activate);
        defer self.endTask(tab_id);
        switch (event.*) {
            .activate => |node_id| {
                // Nobody can press a button that is disabled.
                if (!self.isEnabled(tab_id, node_id)) return self.callInputHook(tab_id, event, raw_wire_opt);
                const link = links.begin(self, tab_id, node_id) catch null;
                defer if (link) |known| known.deinit(self.allocator);
                const is_canceled = self.fireEvent(tab_id, &.{ .name = "click", .node_id = node_id });
                self.callInputHook(tab_id, event, raw_wire_opt);
                if (is_canceled) return;
                if (link) |known| return links.follow(self, tab_id, node_id, known, .user) catch {};
                form_submission.activate(self, tab_id, node_id) catch {};
            },
            .edit_control => |edit| {
                const has_changed = self.applyEdit(tab_id, edit.node_id, edit.state, edit.edit_revision, edit.is_final, edit.is_from_user);
                if (has_changed) |is_new| if (edit.is_from_user) {
                    if (is_new) _ = self.fireEvent(tab_id, &.{ .name = "input", .node_id = edit.node_id });
                    if (edit.is_final) _ = self.fireEvent(tab_id, &.{ .name = "change", .node_id = edit.node_id });
                };
                self.callInputHook(tab_id, event, raw_wire_opt);
            },
            .key => |key| {
                const detail = std.json.Stringify.valueAlloc(self.allocator, .{ .key = key.key, .code = key.code }, .{}) catch return;
                defer self.allocator.free(detail);
                const is_canceled = self.fireEvent(tab_id, &.{ .name = if (key.is_down) "keydown" else "keyup", .node_id = key.node_id orelse 0, .detail_json = detail });
                if (key.is_down and std.mem.eql(u8, key.key, "Enter")) self.rememberReturn(tab_id, key.node_id orelse 0, is_canceled);
                self.callInputHook(tab_id, event, raw_wire_opt);
            },
            .custom_event => |custom| {
                self.callInputHook(tab_id, event, raw_wire_opt);
                const detail = custom.detail_json orelse "";
                if (std.mem.eql(u8, custom.name, "submit")) return form_submission.pressReturn(self, tab_id, custom.node_id) catch {};
                if (std.mem.eql(u8, custom.name, "selectionchange")) self.rememberSelection(tab_id, custom.node_id, detail);
                if (std.mem.eql(u8, custom.name, "refresh")) self.beginRefresh(tab_id, custom.node_id);
                const has_files = form_submission.takeFiles(self, tab_id, custom.node_id, detail) catch false;
                // As in a browser. After that comes the event of a modifier, if it has a name of its own.
                if (has_files) _ = self.fireEvent(tab_id, &.{ .name = "input", .node_id = custom.node_id });
                if (has_files and !std.mem.eql(u8, custom.name, "change")) _ = self.fireEvent(tab_id, &.{ .name = "change", .node_id = custom.node_id });
                _ = self.fireEvent(tab_id, &.{ .name = custom.name, .node_id = custom.node_id, .detail_json = custom.detail_json });
            },
            .focus => |target_id| {
                self.applyFocus(tab_id, target_id);
                self.callInputHook(tab_id, event, raw_wire_opt);
            },
            .hover => |hover| {
                self.applyHover(tab_id, hover.node_id, hover.is_hovering);
                self.callInputHook(tab_id, event, raw_wire_opt);
            },
            .ime => self.callInputHook(tab_id, event, raw_wire_opt),
            .set_validity => |own| {
                form_submission.setOwnValidity(self, tab_id, own.node_id, own.message orelse "") catch {};
                self.callInputHook(tab_id, event, raw_wire_opt);
            },
        }
    }

    /// From now on, the user can lose something on this page. The client can still talk about the one before it.
    fn touchPageLocked(self: *MockHost, tab_id: types.TabID, tab: *TabState, event: *const types.InputEvent, should_drain: *bool) void {
        const node_id: ?types.NodeID = switch (event.*) {
            .activate => |id| id,
            .edit_control => |edit| edit.node_id,
            .key => |key| key.node_id,
            .custom_event => |custom| custom.node_id,
            .ime, .focus, .hover, .set_validity => return,
        };
        if (node_id) |id| if (!tab.page.tree.nodes.contains(id)) return;
        if (event.* != .key) {
            if (tab.page.awaited) |*awaited| awaited.has_moved_on = true;
            tab.page.transitions.forgetFront();
        }
        tab.page.is_touched = true;
        tab.page.has_refused = false;
        leaving.updateLocked(self, tab_id, tab, should_drain);
    }

    /// Everything that a script of a page or an input does belongs to a task. What it has planned happens at the end.
    pub fn beginTask(self: *MockHost, tab_id: types.TabID) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.tabs.getPtr(tab_id)) |tab| tab.running_tasks += 1;
    }

    pub fn endTask(self: *MockHost, tab_id: types.TabID) void {
        while (true) {
            self.mutex.lock();
            const tab = self.tabs.getPtr(tab_id) orelse return self.mutex.unlock();
            const next = if (tab.running_tasks > 1) null else form_submission.takeNext(self.allocator, tab);
            const is_over = next == null or next.?.leadsElsewhere();
            // Scripts hear of a step within the page and can plan more. But if a server has to answer first, no script is busy.
            const waits = !is_over and next.? == .step and tab.placeOf(next.?.step) == .another_page;
            if (is_over or waits) tab.running_tasks -|= 1;
            self.mutex.unlock();
            if (next) |plan| form_submission.carryOut(self, tab_id, plan) catch {};
            if (is_over) break;
            if (waits) self.beginTask(tab_id);
        }
        self.presentFront(tab_id, .at_the_end);
        self.sendWhatIsOver(tab_id);
    }

    /// Everything that the click itself has caused is over, so the client hears of it (client-spec 4.2). But if a script of its page is
    /// still busy, the click has to wait.
    fn finishClick(self: *MockHost, tab_id: types.TabID, page_number: u64, node_id: types.NodeID) void {
        self.mutex.lock();
        var should_drain = false;
        if (self.tabs.getPtr(tab_id)) |tab| {
            if (tab.page.number == page_number and tab.isBusy()) {
                tab.page.clicks.append(self.allocator, node_id) catch {};
            } else self.sendLocked(tab_id, .activated, encodeActivated(self.allocator, tab_id, node_id), &should_drain) catch {};
        }
        self.mutex.unlock();
        if (should_drain) self.drainDeliveriesLoop();
    }

    /// From now on, a script can call `waitUntil`.
    fn beginRefresh(self: *MockHost, tab_id: types.TabID, node_id: types.NodeID) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.tabs.getPtr(tab_id)) |tab| tab.page.refreshes.begin(self.allocator, node_id) catch {};
    }

    /// No script of the page is busy any more. So the client hears of the clicks that have waited for that, and of each `refresh` without
    /// a promise that still runs.
    fn sendWhatIsOver(self: *MockHost, tab_id: types.TabID) void {
        self.mutex.lock();
        var should_drain = false;
        if (self.tabs.getPtr(tab_id)) |tab| if (!tab.isBusy()) {
            for (tab.page.clicks.items) |node_id| {
                self.sendLocked(tab_id, .activated, encodeActivated(self.allocator, tab_id, node_id), &should_drain) catch {};
            }
            tab.page.clicks.clearRetainingCapacity();
            while (tab.page.refreshes.takeNext(self.allocator)) |refresh| {
                self.sendLocked(tab_id, .refreshed, encodeRefreshed(self.allocator, tab_id, refresh.node_id, refresh.has_waited), &should_drain) catch {};
            }
        };
        self.mutex.unlock();
        if (should_drain) self.drainDeliveriesLoop();
    }

    fn isEnabled(self: *MockHost, tab_id: types.TabID, node_id: types.NodeID) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const tab = self.tabs.getPtr(tab_id) orelse return false;
        const page = forms.Page{ .arena = self.allocator, .tree = &tab.page.tree, .elements = self.elementsLocked() };
        return !page.isDisabled(tab.page.tree.nodes.getPtr(node_id) orelse return false);
    }

    /// Takes over what the user has done, and answers. Returns null if the control is gone, and otherwise whether its value is
    /// another one now.
    fn applyEdit(self: *MockHost, tab_id: types.TabID, node_id: types.NodeID, state: types.ControlState, revision: u64, is_final: bool, is_from_user: bool) ?bool {
        self.mutex.lock();
        var is_refused = false;
        var author: MutableNode.Author = .user;
        const old_state = blk: {
            defer self.mutex.unlock();
            const tab = self.tabs.getPtr(tab_id) orelse return null;
            // The user can still type while the page goes away.
            const node = tab.page.tree.nodes.getPtr(node_id) orelse return null;
            if (is_final and is_from_user) node.has_user_validity = true;
            // What the page has said in the meantime counts more than what the client has kept from the page before.
            is_refused = !is_from_user and tab.page.tree.new_values.contains(node_id);
            if (is_refused) author = node.changed_by;
            // The client takes its message away by itself.
            const reported = &tab.page.reported_controls;
            if (std.mem.indexOfScalar(types.NodeID, reported.items, node_id)) |i| _ = reported.orderedRemove(i);
            break :blk node.control_state.clone(self.allocator) catch return null;
        };
        defer old_state.deinit(self.allocator);
        const next_state = if (is_refused) old_state else state;
        const op = types.RenderOp{ .set_control_state = .{ .node_id = node_id, .state = next_state, .acknowledged_edit_revision = revision } };
        const commit_wire = self.emitOpsSlice(tab_id, &.{op}, null, null, false) catch null;
        if (commit_wire) |bytes| self.allocator.free(bytes);

        self.mutex.lock();
        defer self.mutex.unlock();
        const tab = self.tabs.getPtr(tab_id) orelse return null;
        const node = tab.page.tree.nodes.getPtr(node_id) orelse return null;
        if (is_refused) node.changed_by = author;
        return !old_state.hasSameValue(node.control_state);
    }

    fn rememberReturn(self: *MockHost, tab_id: types.TabID, node_id: types.NodeID, is_canceled: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const tab = self.tabs.getPtr(tab_id) orelse return;
        const node = tab.page.tree.nodes.getPtr(node_id) orelse return;
        node.return_key = if (is_canceled) .canceled else .pressed;
    }

    fn applyHover(self: *MockHost, tab_id: types.TabID, node_id: types.NodeID, is_hovering: bool) void {
        self.mutex.lock();
        var should_recompute = false;
        if (!self.is_shutdown) {
            if (self.tabs.getPtr(tab_id)) |tab| {
                if (tab.page.tree.setHoverState(node_id, is_hovering)) {
                    tab.tree_version +%= 1;
                    should_recompute = tab.page.is_vss_active;
                }
            }
        }
        self.mutex.unlock();
        if (should_recompute) {
            const dirty = [_]types.NodeID{node_id};
            self.recomputeStylesIfNeededWithDirty(tab_id, false, &dirty, null);
        }
    }

    fn applyFocus(self: *MockHost, tab_id: types.TabID, target_id: ?types.NodeID) void {
        var dirty_ids: std.ArrayList(types.NodeID) = .empty;
        defer dirty_ids.deinit(self.allocator);

        self.mutex.lock();
        var should_recompute = false;
        if (!self.is_shutdown) {
            if (self.tabs.getPtr(tab_id)) |tab| {
                var fit = tab.page.tree.focused_node_ids.keyIterator();
                while (fit.next()) |fid| {
                    dirty_ids.append(self.allocator, fid.*) catch {};
                }
                if (target_id) |tid| {
                    dirty_ids.append(self.allocator, tid) catch {};
                }
                if (tab.page.tree.setFocusTarget(self.allocator, target_id) catch false) {
                    tab.tree_version +%= 1;
                    should_recompute = tab.page.is_vss_active;
                }
            }
        }
        self.mutex.unlock();
        if (should_recompute) {
            const hint: ?[]const types.NodeID = if (dirty_ids.items.len > 0) dirty_ids.items else null;
            self.recomputeStylesIfNeededWithDirty(tab_id, false, hint, null);
        }
    }

    /// A test sees every input here as the client has sent it. It can change the page before the engine goes on.
    fn callInputHook(self: *MockHost, tab_id: types.TabID, event: *const types.InputEvent, raw_wire_opt: ?[]const u8) void {
        self.mutex.lock();
        const hook_box: ?*InputHookBox = if (!self.is_shutdown and self.tabs.contains(tab_id)) blk: {
            if (self.input_hook_box) |b| {
                b.retain();
                self.active_hook_calls += 1;
                break :blk b;
            }
            break :blk null;
        } else null;
        self.mutex.unlock();

        if (hook_box) |box| {
            defer {
                box.release(self.allocator);
                self.mutex.lock();
                self.active_hook_calls -= 1;
                self.mutex.unlock();
            }
            var owned_wire: ?[]u8 = null;
            defer if (owned_wire) |w| self.allocator.free(w);

            const bytes: []const u8 = if (raw_wire_opt) |rw| rw else blk: {
                var enc = wire.Encoder.init(self.allocator);
                errdefer enc.deinit();
                enc.writeInputEvent(event) catch return;
                owned_wire = enc.toOwnedSlice() catch return;
                break :blk owned_wire.?;
            };

            switch (box.payload) {
                .zig => |f| f(box.ctx, tab_id, bytes),
                .c => |f| f(box.ctx, tab_id, CBytes.fromSlice(bytes)),
            }
        }
    }

    /// Sends the states of the controls that the engine has changed by itself, and the styles that follow from them.
    pub fn sendTouchedControls(self: *MockHost, tab_id: types.TabID) void {
        self.mutex.lock();
        var should_drain = false;
        if (self.tabs.getPtr(tab_id)) |tab| {
            self.sendTouchedLocked(tab_id, tab, &should_drain) catch {};
            tab.page.tree.forgetSentControlStates(self.allocator);
            tab.tree_version +%= 1;
            form_submission.withdrawMessageLocked(self, tab_id, tab, &should_drain) catch {};
        }
        self.mutex.unlock();
        if (should_drain) self.drainDeliveriesLoop();
        self.recomputeStylesIfNeeded(tab_id, false);
    }

    fn sendTouchedLocked(self: *MockHost, tab_id: types.TabID, tab: *TabState, should_drain: *bool) Allocator.Error!void {
        var ops: std.ArrayList(types.RenderOp) = .empty;
        // The states belong to the nodes.
        defer ops.deinit(self.allocator);
        const touched = tab.page.tree.touched_controls.items;
        for (touched, 1..) |id, count| {
            if (tab.page.tree.nodes.getPtr(id)) |node| if (node.sent_control_state) |sent| {
                if (!sent.eql(node.control_state)) try ops.append(self.allocator, .{ .set_control_state = .{ .node_id = id, .state = node.control_state } });
            };
            if (ops.items.len < wire.MAX_COMMIT_OPS and count < touched.len) continue;
            if (ops.items.len == 0) return;
            const commit = types.RenderCommit{ .tab_id = tab_id, .sequence = tab.allocateSequence(), .ops = ops.items };
            try self.sendLocked(tab_id, .render_commit, encodeRenderCommit(self.allocator, &commit), should_drain);
            ops.clearRetainingCapacity();
        }
    }

    /// Whether a value is right or wrong can change without a change of the page, for example when the user tries to send a form.
    pub fn updateValidityStyles(self: *MockHost, tab_id: types.TabID) void {
        self.mutex.lock();
        const is_needed = if (self.tabs.getPtr(tab_id)) |tab| tab.page.vss_uses_validity else false;
        if (is_needed) self.tabs.getPtr(tab_id).?.tree_version +%= 1;
        self.mutex.unlock();
        if (is_needed) self.recomputeStylesIfNeeded(tab_id, false);
    }

    /// The files of a form could not be read. `retry` can do it again.
    pub fn failForm(self: *MockHost, tab_id: types.TabID, navigation: ?u64, submission: *Submission, message: []const u8) void {
        self.mutex.lock();
        var should_drain = false;
        const known_tab = self.tabs.getPtr(tab_id);
        const is_over = known_tab == null or if (navigation) |number| !known_tab.?.isUnderWay(number) else false;
        if (is_over) submission.destroy() else {
            const failure = types.NavigationFailure{ .tab_id = tab_id, .url = submission.url, .message = message };
            self.sendLocked(tab_id, .navigation_failure, encodeNavFailure(self.allocator, &failure), &should_drain) catch {};
            if (navigation != null) navigations.endLocked(self, tab_id, known_tab.?, .failure, &should_drain);
            known_tab.?.keepForRetry(.{ .unsent = submission });
        }
        self.mutex.unlock();
        if (should_drain) self.drainDeliveriesLoop();
    }

    /// The client shows the cursor there already, so it needs no answer. The next full copy of the page has it.
    fn rememberSelection(self: *MockHost, tab_id: types.TabID, node_id: types.NodeID, detail_json: []const u8) void {
        const Selection = struct { selectionStart: i32, selectionEnd: i32 };
        const selection = std.json.parseFromSlice(Selection, self.allocator, detail_json, .{ .ignore_unknown_fields = true }) catch return;
        defer selection.deinit();
        self.mutex.lock();
        defer self.mutex.unlock();
        const tab = self.tabs.getPtr(tab_id) orelse return;
        const node = tab.page.tree.nodes.getPtr(node_id) orelse return;
        if (node.control_state != .text) return;
        node.control_state = control_values.withSelection(node.control_state.text.value, selection.value.selectionStart, selection.value.selectionEnd);
        tab.tree_version +%= 1;
    }

    pub fn respondDialogWire(self: *MockHost, request_id: u64, response_wire: []const u8) void {
        var dec = wire.Decoder.init(response_wire);
        var resp = dec.readDialogResponse(self.allocator) catch return;
        defer resp.deinit(self.allocator);
        dec.expectEnd() catch return;
        self.respondDialog(request_id, &resp, response_wire);
    }

    /// Hands the answer to a dialog to the page. Only the first answer counts, and only while the page is there.
    pub fn respondDialog(self: *MockHost, request_id: u64, response: *const types.DialogResponse, raw_wire_opt: ?[]const u8) void {
        self.mutex.lock();
        const asker = (if (self.is_shutdown) null else self.takeRequestLocked(.{ .kind = .dialog, .id = request_id })) orelse {
            self.mutex.unlock();
            return;
        };
        const tab_id = asker.tab_id;
        const tab = self.tabs.getPtr(tab_id).?;
        const question = if (tab.question) |question| (if (question.id == request_id) question else null) else null;
        if (question != null) tab.question = null;
        defer if (question) |known| self.answerQuestion(tab_id, known, response.accepted) else {
            _ = leaving.takeAnswer(self, tab_id, request_id, response.accepted);
        };
        const cloned_text: ?[]const u8 = if (response.text) |t| (self.allocator.dupe(u8, t) catch null) else null;
        self.recorded_dialogs.append(self.allocator, .{
            .request_id = request_id,
            .response = .{ .accepted = response.accepted, .text = cloned_text },
        }) catch {
            if (cloned_text) |t| self.allocator.free(t);
        };
        const hook_box: ?*DialogHookBox = if (self.dialog_hook_box) |b| blk: {
            b.retain();
            self.active_hook_calls += 1;
            break :blk b;
        } else null;
        // The script goes on.
        tab.running_tasks += 1;
        defer self.endTask(tab_id);
        self.mutex.unlock();

        if (hook_box) |box| {
            defer {
                box.release(self.allocator);
                self.mutex.lock();
                self.active_hook_calls -= 1;
                self.mutex.unlock();
            }
            var owned_wire: ?[]u8 = null;
            defer if (owned_wire) |w| self.allocator.free(w);

            const bytes: []const u8 = if (raw_wire_opt) |rw| rw else blk: {
                var enc = wire.Encoder.init(self.allocator);
                errdefer enc.deinit();
                enc.writeDialogResponse(response) catch return;
                owned_wire = enc.toOwnedSlice() catch return;
                break :blk owned_wire.?;
            };

            switch (box.payload) {
                .zig => |f| f(box.ctx, request_id, bytes),
                .c => |f| f(box.ctx, request_id, CBytes.fromSlice(bytes)),
            }
        }
    }

    /// The page that waits for this answer, or null if there is none
    fn takeRequestLocked(self: *MockHost, request: PendingRequest) ?struct { tab_id: types.TabID, page: *Page, is_covered: bool } {
        var tabs = self.tabs.iterator();
        while (tabs.next()) |entry| {
            const tab = entry.value_ptr;
            if (tab.page.pending_requests.orderedRemove(request)) return .{ .tab_id = entry.key_ptr.*, .page = &tab.page, .is_covered = false };
            for ([_][]*KeptPage{ tab.kept_pages.values(), tab.taken_pages.values() }) |pages| for (pages) |kept| {
                if (kept.page.pending_requests.orderedRemove(request)) return .{ .tab_id = entry.key_ptr.*, .page = &kept.page, .is_covered = true };
            };
        }
        return null;
    }

    /// A test chooses the numbers of its own dialogs and calls, so those of the engine are far away from them.
    pub fn nextRequestIDLocked(self: *MockHost) u64 {
        self.last_request_id +%= 1;
        return self.last_request_id;
    }

    /// Nobody waits for this answer any more.
    pub fn cancelRequestLocked(self: *MockHost, tab_id: types.TabID, tab: *TabState, request: PendingRequest, should_drain: *bool) void {
        if (tab.page.pending_requests.orderedRemove(request)) {
            self.sendLocked(tab_id, .request_cancelled, encodeCancellation(self.allocator, tab_id, request), should_drain) catch {};
        }
    }

    /// The page is gone, so nobody waits for any of its answers.
    fn cancelRequestsLocked(self: *MockHost, tab_id: types.TabID, page: *Page, should_drain: *bool) void {
        for (page.pending_requests.keys()) |request| {
            self.sendLocked(tab_id, .request_cancelled, encodeCancellation(self.allocator, tab_id, request), should_drain) catch {};
        }
        page.pending_requests.clearRetainingCapacity();
    }

    /// The page in front is about to go, and no other one takes its place yet.
    pub fn endPageLocked(self: *MockHost, tab_id: types.TabID, tab: *TabState, should_drain: *bool) void {
        self.cancelRequestsLocked(tab_id, &tab.page, should_drain);
        for (tab.page.clicks.items) |node_id| self.sendLocked(tab_id, .activated, encodeActivated(self.allocator, tab_id, node_id), should_drain) catch {};
        tab.page.clicks.clearRetainingCapacity();
    }

    /// A new navigation ends the one before it.
    pub fn cancelUploadLocked(self: *MockHost, tab_id: types.TabID, tab: *TabState, should_drain: *bool) void {
        const upload = tab.upload orelse return;
        tab.upload = null;
        self.cancelRequestLocked(tab_id, tab, .{ .kind = .call, .id = upload.call_id }, should_drain);
        upload.destroy(self.allocator);
    }

    pub fn respondFileWire(self: *MockHost, id: u64, response_wire: []const u8) void {
        var dec = wire.Decoder.init(response_wire);
        var response = dec.readFileResponse(self.allocator) catch return;
        defer response.deinit(self.allocator);
        dec.expectEnd() catch return;
        files.respond(self, id, response.path);
    }

    /// The client wants a file for a page, such as an image. What becomes of it comes with CRANE_EVENT_RESOURCE.
    pub fn loadResourceWire(self: *MockHost, tab_id: types.TabID, request_wire: []const u8) HostError!void {
        var dec = wire.Decoder.init(request_wire);
        var request = dec.readResourceRequest(self.allocator) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidArgument;
        defer request.deinit(self.allocator);
        dec.expectEnd() catch return error.InvalidArgument;
        try resources.load(self, tab_id, &request);
    }

    /// From now on, the disk has only room for this many bytes.
    pub fn setDiskSpace(self: *MockHost, bytes: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.disk_space = bytes;
    }

    /// Hands the answer to a call to the page. Only the first answer counts, and only while the page is there. While another
    /// page covers it, no script of it runs, so the answer waits.
    pub fn respondCallWire(self: *MockHost, call_id: u64, response_wire: []const u8) void {
        var dec = wire.Decoder.init(response_wire);
        var resp = dec.readCallResponse(self.allocator) catch return;
        defer resp.deinit(self.allocator);
        dec.expectEnd() catch return;

        self.mutex.lock();
        const caller = self.takeRequestLocked(.{ .kind = .call, .id = call_id }) orelse return self.mutex.unlock();
        if (caller.is_covered) {
            defer self.mutex.unlock();
            const answer = self.allocator.dupe(u8, response_wire) catch return;
            caller.page.waiting_answers.append(self.allocator, .{ .call_id = call_id, .response_wire = answer }) catch self.allocator.free(answer);
            return;
        }
        // The engine itself has read a file of a form.
        const tab = self.tabs.getPtr(caller.tab_id).?;
        if (tab.upload) |upload| if (upload.call_id == call_id) {
            tab.upload = null;
            self.mutex.unlock();
            return upload.receive(self, caller.tab_id, &resp) catch {};
        };
        self.mutex.unlock();
        self.answerCall(call_id, response_wire);
    }

    /// The page is in front again, and hears the answers that have come meanwhile.
    fn deliverWaitingAnswers(self: *MockHost, tab_id: types.TabID) void {
        self.mutex.lock();
        var answers: std.ArrayList(Page.CallAnswer) = .empty;
        if (self.tabs.getPtr(tab_id)) |tab| std.mem.swap(std.ArrayList(Page.CallAnswer), &answers, &tab.page.waiting_answers);
        self.mutex.unlock();
        defer answers.deinit(self.allocator);
        for (answers.items) |answer| {
            defer self.allocator.free(answer.response_wire);
            self.answerCall(answer.call_id, answer.response_wire);
        }
    }

    fn answerCall(self: *MockHost, call_id: u64, response_wire: []const u8) void {
        self.mutex.lock();
        const hook_box: ?*CallHookBox = if (self.is_shutdown) null else self.call_hook_box;
        if (hook_box) |b| {
            b.retain();
            self.active_hook_calls += 1;
        }
        self.mutex.unlock();

        const box = hook_box orelse return;
        defer {
            box.release(self.allocator);
            self.mutex.lock();
            self.active_hook_calls -= 1;
            self.mutex.unlock();
        }
        switch (box.payload) {
            .zig => |f| f(box.ctx, call_id, response_wire),
            .c => |f| f(box.ctx, call_id, CBytes.fromSlice(response_wire)),
        }
    }

    /// Parses `vml`, records history, resolves VSS, emits `reset_document` + `NavigationEvent`.
    /// Returns serialized `RenderCommit` wire bytes (caller owns) when `want_commit_wire` is true.
    pub fn loadVML(
        self: *MockHost,
        tab_id: types.TabID,
        url: []const u8,
        vml: []const u8,
        want_commit_wire: bool,
    ) HostError!?[]u8 {
        return self.loadVMLWithHint(tab_id, url, vml, .none, want_commit_wire);
    }

    /// Variant of `loadVML` accepting an explicit `types.PresentationHint` (`.push`, `.replace`,
    /// `.sheet`, `.full_screen_cover`, `.pop_to_root`, or `.none`).
    pub fn loadVMLWithHint(
        self: *MockHost,
        tab_id: types.TabID,
        url: []const u8,
        vml: []const u8,
        presentation_hint: types.PresentationHint,
        want_commit_wire: bool,
    ) HostError!?[]u8 {
        const target_url = if (url.len > 0) url else FALLBACK_URL;

        self.mutex.lock();
        if (self.is_shutdown) {
            self.mutex.unlock();
            return error.HostShutdown;
        }
        if (!self.tabs.contains(tab_id)) {
            self.mutex.unlock();
            return error.NoSuchTab;
        }
        if (self.refuseForeignAddress(tab_id, target_url)) return error.NavigationFailed;
        const is_offline = self.is_simulated_offline;
        self.mutex.unlock();
        const request = try Request.create(self.allocator, .{ .url = target_url });
        defer request.release();

        if (is_offline) {
            if (try self.resolveOfflineCachedRoute(request, tab_id)) |cached_vml| {
                defer self.allocator.free(cached_vml);
                return self.showVML(tab_id, request, cached_vml, true, presentation_hint, want_commit_wire);
            }
            const fail = types.NavigationFailure{
                .tab_id = tab_id,
                .url = target_url,
                .message = OFFLINE_ERROR_MESSAGE,
                .status_code = null,
                .is_offline = true,
            };
            const payload = try encodeNavFailure(self.allocator, &fail);
            self.mutex.lock();
            var should_drain = false;
            var kept = false;
            if (!self.is_shutdown and self.tabs.contains(tab_id)) {
                should_drain = self.enqueueDeliveryLocked(.{
                    .kind = .navigation_failure,
                    .tab_id = tab_id,
                    .payload = payload,
                }, &kept);
            }
            self.mutex.unlock();
            if (!kept) self.allocator.free(payload);
            if (should_drain) self.drainDeliveriesLoop();
            return error.NavigationFailed;
        }

        return self.showVML(tab_id, request, vml, false, presentation_hint, want_commit_wire);
    }

    /// Reserves `count` contiguous non-zero node IDs from `tab_id`'s monotonic node ID cursor.
    pub fn allocateNodeIDs(
        self: *MockHost,
        tab_id: types.TabID,
        count: u64,
    ) HostError!types.NodeID {
        if (count == 0) return error.InvalidArgument;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.is_shutdown) return error.HostShutdown;
        const tab = self.tabs.getPtr(tab_id) orelse return error.NoSuchTab;
        return reserveNodeIDRange(&tab.next_node_id, count);
    }

    /// Decodes `ops_wire` (`u32 op_count` + `RenderOp[op_count]`) and emits a commit.
    /// An empty `animation` means none.
    pub fn emitOpsWire(
        self: *MockHost,
        tab_id: types.TabID,
        ops_wire: []const u8,
        animation: []const u8,
        explicit_sequence: ?u64,
        want_commit_wire: bool,
    ) HostError!?[]u8 {
        var dec = wire.Decoder.init(ops_wire);
        const count = dec.readU32() catch return error.InvalidArgument;
        dec.checkListPrealloc(count, wire.MAX_COMMIT_OPS, 2) catch return error.InvalidArgument;

        const ops: []types.RenderOp = if (count == 0)
            &.{}
        else
            try self.allocator.alloc(types.RenderOp, count);
        var built: usize = 0;
        defer {
            for (ops[0..built]) |*op| op.deinit(self.allocator);
            if (count > 0) self.allocator.free(ops);
        }
        for (0..count) |i| {
            ops[i] = dec.readRenderOp(self.allocator) catch return error.InvalidArgument;
            built = i + 1;
        }
        dec.expectEnd() catch return error.InvalidArgument;
        if (!std.unicode.utf8ValidateSlice(animation)) return error.InvalidArgument;

        const animation_opt: ?[]const u8 = if (animation.len > 0) animation else null;
        return self.emitOpsSlice(tab_id, ops, animation_opt, explicit_sequence, want_commit_wire);
    }

    /// DOM: a name has a character or more, and no white space, U+0000, `/`, `=` or `>`.
    fn isSettableName(name: []const u8) bool {
        return name.len > 0 and std.mem.indexOfAny(u8, name, "\t\n\x0c\r \x00/=>") == null;
    }

    pub fn emitOpsSlice(
        self: *MockHost,
        tab_id: types.TabID,
        ops: []const types.RenderOp,
        animation: ?[]const u8,
        explicit_sequence: ?u64,
        want_commit_wire: bool,
    ) HostError!?[]u8 {
        // A name that `setAttribute` of a browser refuses could not be read again from the page.
        for (ops) |op| if (op == .set_attribute and !isSettableName(op.set_attribute.name)) return error.InvalidArgument;
        if (self.mode == .local_vml) self.presentFront(tab_id, .before_a_change);
        const node_id_scan = try scanNodeIDs(self.allocator, ops);
        const should_check_vss = opsRequireVSSRecompute(ops);
        const pre_subtree_ss = should_check_vss and (try opsSubtreesContainStylesheetElement(self.allocator, ops));
        const pre_inline_vss = should_check_vss and (try opsIntroduceInlineVSS(self.allocator, ops));

        // Check if ops are strictly text-only (`.set_text` + non-style ops) or targeted existing-node updates.
        var is_text_only = true;
        var has_structural_op = false;
        var dirty_ids: std.ArrayList(types.NodeID) = .empty;
        defer dirty_ids.deinit(self.allocator);

        for (ops) |op| {
            switch (op) {
                .reset_document => {
                    is_text_only = false;
                    has_structural_op = true;
                },
                .insert_subtree, .remove_node => {
                    is_text_only = false;
                    has_structural_op = true;
                },
                .set_text => |t| {
                    try dirty_ids.append(self.allocator, t.node_id);
                },
                .set_attribute => |a| {
                    is_text_only = false;
                    if (canMoveControls(a.name)) has_structural_op = true;
                    try dirty_ids.append(self.allocator, a.node_id);
                },
                .remove_attribute => |a| {
                    is_text_only = false;
                    if (canMoveControls(a.name)) has_structural_op = true;
                    try dirty_ids.append(self.allocator, a.node_id);
                },
                .set_control_state => |c| {
                    is_text_only = false;
                    try dirty_ids.append(self.allocator, c.node_id);
                },
                .set_focus => |target_opt| {
                    is_text_only = false;
                    if (target_opt) |tid| try dirty_ids.append(self.allocator, tid);
                },
                .set_interaction_states => |s| {
                    is_text_only = false;
                    try dirty_ids.append(self.allocator, s.node_id);
                },
                .scroll_to, .scroll_into_view, .set_resolved_styles, .set_interned_styles, .set_prepared_modifiers => {},
            }
        }

        // After the commit, this is the document that the tab had before.
        var document = try DocumentInfo.ofLastReset(self.allocator, ops);
        defer if (document) |*d| d.deinit(self.allocator);

        // Stage & encode commit with placeholder sequence=0 outside lock (transactional).
        const staged_commit = types.RenderCommit{
            .tab_id = tab_id,
            .sequence = 0,
            .animation = animation,
            .ops = @constCast(ops),
        };
        var payload = try encodeRenderCommit(self.allocator, &staged_commit);
        var payload_transferred = false;
        defer if (!payload_transferred) self.allocator.free(payload);

        var out_copy: ?[]u8 = null;
        errdefer if (out_copy) |b| self.allocator.free(b);
        if (want_commit_wire) {
            out_copy = try self.allocator.dupe(u8, payload);
        }

        self.mutex.lock();
        if (self.is_shutdown) {
            self.mutex.unlock();
            return error.HostShutdown;
        }
        const tab = self.tabs.getPtr(tab_id) orelse {
            self.mutex.unlock();
            return error.NoSuchTab;
        };

        // Reserve delivery queue capacity BEFORE mutating state or sequence (transactional).
        if (self.delegate_box != null) {
            self.pending_deliveries.ensureUnusedCapacity(self.allocator, 1) catch |err| {
                self.mutex.unlock();
                return err;
            };
        }

        var should_recompute_vss = false;
        var needs_recompile = false;

        if (self.mode == .local_vml) {
            const pre_touched = should_check_vss and (pre_subtree_ss or opsMutateExistingStylesheetNode(ops, &tab.page.tree));

            // For text-only commits, check if any text node actually changed emptiness (`""` <-> non-empty)
            // and capture parent element IDs if `:empty` is in use.
            var text_emptiness_changed = false;
            if (is_text_only and !pre_touched and tab.page.vss_uses_empty_pseudo) {
                for (ops) |op| {
                    if (op == .set_text) {
                        const t = op.set_text;
                        if (tab.page.tree.nodes.get(t.node_id)) |tn| {
                            if ((tn.text_value.len == 0) != (t.text.len == 0)) {
                                text_emptiness_changed = true;
                                if (tn.parent_id) |pid| {
                                    dirty_ids.append(self.allocator, pid) catch {};
                                }
                            }
                        }
                    }
                }
            }

            // Capture previously focused nodes for dirty hint if any `.set_focus` op is present.
            if (!has_structural_op) {
                for (ops) |op| {
                    if (op == .set_focus) {
                        var fit = tab.page.tree.focused_node_ids.keyIterator();
                        while (fit.next()) |fid| {
                            dirty_ids.append(self.allocator, fid.*) catch {};
                        }
                        break;
                    }
                }
            }

            // The control states below go into the same commit, which has a limit.
            if (ops.len > wire.MAX_COMMIT_OPS / 2) {
                const added = tab.page.tree.countControlsToAdd(self.allocator, ops) catch |err| {
                    self.mutex.unlock();
                    return err;
                };
                if (ops.len + added > wire.MAX_COMMIT_OPS) {
                    self.mutex.unlock();
                    return error.InvalidArgument;
                }
            }

            const old_root_id = tab.page.tree.root_id;
            tab.page.tree.clock = self.clockLocked(tab) catch |err| {
                self.mutex.unlock();
                return err;
            };
            tab.page.tree.apply(self.allocator, self.elementsLocked(), ops, &.{}) catch |err| {
                self.mutex.unlock();
                return err;
            };
            // A row without a value can be the empty choice of the control around it.
            dirty_ids.appendSlice(self.allocator, tab.page.tree.touched_controls.items) catch {};
            var scrolls: std.ArrayList(types.RenderOp) = .empty;
            defer scrolls.deinit(self.allocator);
            self.continueScrollsLocked(tab, old_root_id, ops, &scrolls) catch {};
            addControlStates(self.allocator, &tab.page.tree, &staged_commit, scrolls.items, &payload, &out_copy) catch {
                // The tree has changed already, so the commit goes out without them.
            };
            advanceNextNodeID(&tab.next_node_id, node_id_scan);
            tab.tree_version +%= 1;
            if (document) |*d| std.mem.swap(DocumentInfo, &tab.page.document, d);
            // With the same root, it is a copy of the same page.
            if (tab.page.tree.root_id != old_root_id) tab.page.becomeAnother(self.allocator);
            const post_touched = should_check_vss and !pre_touched and opsMutateExistingStylesheetNode(ops, &tab.page.tree);
            const touched_ss = pre_touched or post_touched;
            if (pre_inline_vss and !tab.page.is_vss_active) {
                tab.page.is_vss_active = true;
            }

            // Text-only fast path: skip style diff entirely when commit only changes text
            // content with no `:empty` rules (or no emptiness transition) and no `<style>` mutation!
            if (is_text_only and !touched_ss and (!tab.page.vss_uses_empty_pseudo or !text_emptiness_changed)) {
                should_recompute_vss = false;
                needs_recompile = false;
            } else {
                should_recompute_vss = should_check_vss and (tab.page.is_vss_active or touched_ss);
                needs_recompile = touched_ss;
            }
        }

        // Advance sequence & patch staged wire payloads atomically (infallible from here!).
        const seq: u64 = if (explicit_sequence) |es| blk: {
            tab.advanceNextSequence(es);
            break :blk es;
        } else tab.allocateSequence();

        std.mem.writeInt(u64, payload[12..20], seq, .little);
        if (out_copy) |oc| {
            std.mem.writeInt(u64, oc[12..20], seq, .little);
        }

        var kept = false;
        var should_drain = self.enqueueDeliveryLocked(.{
            .kind = .render_commit,
            .tab_id = tab_id,
            .payload = payload,
        }, &kept);
        payload_transferred = kept;
        if (document != null and self.repeatHoverLocked(tab_id, tab)) should_drain = true;
        if (self.mode == .local_vml) {
            self.followUpLocked(tab_id, tab, ops, &should_drain) catch {};
            form_submission.withdrawMessageLocked(self, tab_id, tab, &should_drain) catch {};
            if (document != null) leaving.updateLocked(self, tab_id, tab, &should_drain);
        }
        self.mutex.unlock();

        if (should_drain) self.drainDeliveriesLoop();
        if (should_recompute_vss) {
            const dirty_hint: ?[]const types.NodeID = if (!needs_recompile and !has_structural_op and dirty_ids.items.len > 0)
                dirty_ids.items
            else
                null;
            self.recomputeStylesIfNeededWithDirty(tab_id, needs_recompile, dirty_hint, animation);
        }
        return out_copy;
    }

    pub fn emitCommitWire(self: *MockHost, commit_wire: []const u8) void {
        var dec = wire.Decoder.init(commit_wire);
        var commit = dec.readRenderCommit(self.allocator) catch return;
        defer commit.deinit(self.allocator);

        const node_id_scan = scanNodeIDs(self.allocator, commit.ops) catch NodeIDScan{};
        var document = DocumentInfo.ofLastReset(self.allocator, commit.ops) catch return;
        defer if (document) |*d| d.deinit(self.allocator);
        const payload = self.allocator.dupe(u8, commit_wire) catch return;
        if (self.mode == .local_vml) self.presentFront(commit.tab_id, .before_a_change);

        self.mutex.lock();
        var should_drain = false;
        var kept = false;
        if (!self.is_shutdown) {
            if (self.tabs.getPtr(commit.tab_id)) |tab| {
                tab.advanceNextSequence(commit.sequence);
                if (self.mode == .local_vml) {
                    advanceNextNodeID(&tab.next_node_id, node_id_scan);
                    const old_root_id = tab.page.tree.root_id;
                    if (self.clockLocked(tab)) |time| {
                        tab.page.tree.clock = time;
                    } else |_| {}
                    tab.page.tree.apply(self.allocator, self.elementsLocked(), commit.ops, commit.style_table) catch {};
                    // The bytes go out as they are.
                    tab.page.tree.forgetSentControlStates(self.allocator);
                    // The bytes go out as they are, so these commands come with the next position from the client.
                    var scrolls: std.ArrayList(types.RenderOp) = .empty;
                    defer scrolls.deinit(self.allocator);
                    self.continueScrollsLocked(tab, old_root_id, commit.ops, &scrolls) catch {};
                    if (document) |*d| std.mem.swap(DocumentInfo, &tab.page.document, d);
                    // With the same root, it is a copy of the same page.
                    if (tab.page.tree.root_id != old_root_id) tab.page.becomeAnother(self.allocator);
                    tab.tree_version +%= 1;
                }
                should_drain = self.enqueueDeliveryLocked(.{
                    .kind = .render_commit,
                    .tab_id = commit.tab_id,
                    .payload = payload,
                }, &kept);
                if (document != null and self.repeatHoverLocked(commit.tab_id, tab)) should_drain = true;
                if (self.mode == .local_vml) {
                    self.followUpLocked(commit.tab_id, tab, commit.ops, &should_drain) catch {};
                    if (document != null) leaving.updateLocked(self, commit.tab_id, tab, &should_drain);
                }
            }
        }
        self.mutex.unlock();
        if (!kept) self.allocator.free(payload);
        if (should_drain) self.drainDeliveriesLoop();
    }

    /// Sends `payload` as it is, also if it is broken.
    pub fn emitEvent(self: *MockHost, kind: EventKind, tab_id: types.TabID, payload: []const u8) void {
        const copy = self.allocator.dupe(u8, payload) catch return;
        self.mutex.lock();
        var kept = false;
        const should_drain = !self.is_shutdown and
            self.enqueueDeliveryLocked(.{ .kind = kind, .tab_id = tab_id, .payload = copy }, &kept);
        self.mutex.unlock();
        if (!kept) self.allocator.free(copy);
        if (should_drain) self.drainDeliveriesLoop();
    }

    pub fn emitNavigationWire(self: *MockHost, nav_wire: []const u8) void {
        var dec = wire.Decoder.init(nav_wire);
        var nav = dec.readNavigationEvent(self.allocator) catch return;
        defer nav.deinit(self.allocator);
        dec.expectEnd() catch return;
        self.sendToTab(.navigation, nav.tab_id, self.allocator.dupe(u8, nav_wire) catch return);
    }

    pub fn emitNavigationFailureWire(self: *MockHost, tab_id: types.TabID, failure_wire: []const u8) void {
        var dec = wire.Decoder.init(failure_wire);
        var fail = dec.readNavigationFailure(self.allocator) catch return;
        defer fail.deinit(self.allocator);
        dec.expectEnd() catch return;
        fail.tab_id = tab_id;
        self.sendToTab(.navigation_failure, tab_id, encodeNavFailure(self.allocator, &fail) catch return);
    }

    pub fn emitDialogWire(self: *MockHost, dialog_wire: []const u8) void {
        var dec = wire.Decoder.init(dialog_wire);
        var req = dec.readDialogRequest(self.allocator) catch return;
        defer req.deinit(self.allocator);
        dec.expectEnd() catch return;
        self.sendRequest(req.tab_id, .{ .kind = .dialog, .id = req.id }, dialog_wire);
    }

    pub fn emitCallWire(self: *MockHost, call_wire: []const u8) void {
        var dec = wire.Decoder.init(call_wire);
        var call = dec.readCall(self.allocator) catch return;
        defer call.deinit(self.allocator);
        dec.expectEnd() catch return;
        self.sendRequest(call.tab_id, .{ .kind = .call, .id = call.id }, call_wire);
    }

    /// Sends a dialog or a call, and remembers that it needs an answer.
    fn sendRequest(self: *MockHost, tab_id: types.TabID, request: PendingRequest, request_wire: []const u8) void {
        const payload = self.allocator.dupe(u8, request_wire) catch return;
        self.mutex.lock();
        var should_drain = false;
        var kept = false;
        if (self.tabs.getPtr(tab_id)) |tab| {
            if (tab.page.pending_requests.put(self.allocator, request, {})) {
                should_drain = self.enqueueDeliveryLocked(.{
                    .kind = switch (request.kind) {
                        .dialog => .dialog_request,
                        .call => .call,
                    },
                    .tab_id = tab_id,
                    .payload = payload,
                }, &kept);
            } else |_| {}
        }
        self.mutex.unlock();
        if (!kept) self.allocator.free(payload);
        if (should_drain) self.drainDeliveriesLoop();
    }

    pub fn emitOpenURLWire(self: *MockHost, open_wire: []const u8) void {
        var dec = wire.Decoder.init(open_wire);
        var open = dec.readOpenURL(self.allocator) catch return;
        defer open.deinit(self.allocator);
        dec.expectEnd() catch return;
        self.sendToTab(.open_url, open.tab_id, self.allocator.dupe(u8, open_wire) catch return);
    }

    pub fn emitMeasure(self: *MockHost, tab_id: types.TabID, mode: types.MeasureMode) void {
        var enc = wire.Encoder.init(self.allocator);
        defer enc.deinit();
        enc.writeMeasure(&.{ .tab_id = tab_id, .mode = mode }) catch return;
        self.sendToTab(.measure, tab_id, enc.toOwnedSlice() catch return);
    }

    pub fn emitHover(self: *MockHost, tab_id: types.TabID, is_wanted: bool) void {
        self.sendToTab(.hover, tab_id, encodeHover(self.allocator, tab_id, is_wanted) catch return);
    }

    /// Takes `payload`, and sends it if the tab is open.
    fn sendToTab(self: *MockHost, kind: EventKind, tab_id: types.TabID, payload: []u8) void {
        self.mutex.lock();
        var should_drain = false;
        var kept = false;
        if (!self.is_shutdown and self.tabs.contains(tab_id)) {
            should_drain = self.enqueueDeliveryLocked(.{
                .kind = kind,
                .tab_id = tab_id,
                .payload = payload,
            }, &kept);
        }
        self.mutex.unlock();
        if (!kept) self.allocator.free(payload);
        if (should_drain) self.drainDeliveriesLoop();
    }

    /// `tab_id` is 0 if no page has caused the message. It reaches the console without the user names and passwords of addresses.
    pub fn emitConsole(self: *MockHost, tab_id: types.TabID, level: types.ConsoleLevel, message: []const u8) void {
        self.deliverConsole(tab_id, encodeConsole(self.allocator, tab_id, level, message) catch return);
    }

    /// The same for what a script or the client writes, which stays as it is
    pub fn emitPageConsole(self: *MockHost, tab_id: types.TabID, level: types.ConsoleLevel, message: []const u8) void {
        self.deliverConsole(tab_id, encodeConsoleAsWritten(self.allocator, tab_id, level, message) catch return);
    }

    fn deliverConsole(self: *MockHost, tab_id: types.TabID, payload: []u8) void {
        self.mutex.lock();
        var should_drain = false;
        var kept = false;
        if (!self.is_shutdown) {
            should_drain = self.enqueueDeliveryLocked(.{
                .kind = .console,
                .tab_id = tab_id,
                .payload = payload,
            }, &kept);
        }
        self.mutex.unlock();
        if (!kept) self.allocator.free(payload);
        if (should_drain) self.drainDeliveriesLoop();
    }

    pub fn emitFontFaceWire(self: *MockHost, font_face_wire: []const u8) void {
        var dec = wire.Decoder.init(font_face_wire);
        var ff = dec.readFontFacePayload(self.allocator) catch return;
        defer ff.deinit(self.allocator);
        dec.expectEnd() catch return;
        self.sendToTab(.font_face, ff.tab_id, self.allocator.dupe(u8, font_face_wire) catch return);
    }

    pub fn simulateConnectionStateWire(self: *MockHost, tab_id: types.TabID, state_wire: []const u8) void {
        var dec = wire.Decoder.init(state_wire);
        var st = dec.readConnectionState(self.allocator) catch return;
        defer st.deinit(self.allocator);
        dec.expectEnd() catch return;
        self.sendToTab(.connection_state, tab_id, self.allocator.dupe(u8, state_wire) catch return);
    }

    // ========================================================================
    // Environment, Capabilities, Offline & Maintenance
    // ========================================================================

    pub fn setClientProfileWire(self: *MockHost, tab_id: types.TabID, profile_wire: []const u8) void {
        var dec = wire.Decoder.init(profile_wire);
        var prof = dec.readClientProfile(self.allocator) catch return;
        defer prof.deinit(self.allocator);
        dec.expectEnd() catch return;
        self.setClientProfile(tab_id, &prof, profile_wire);
    }

    /// Says what the window of a tab looks like. Tab 0 is the default for tabs that are opened later.
    pub fn setClientProfile(self: *MockHost, tab_id: types.TabID, prof: *const types.ClientProfile, raw_wire_opt: ?[]const u8) void {
        self.mutex.lock();
        const tab_opt = self.tabs.getPtr(tab_id);
        const current = if (tab_opt) |tab| &tab.profile else &self.default_profile;
        if (self.is_shutdown or
            (tab_opt == null and tab_id != 0) or
            (self.mode == .local_vml and clientProfileEql(current, prof)))
        {
            self.mutex.unlock();
            return;
        }
        // After the swap, this is the old profile.
        var next = prof.clone(self.allocator) catch {
            self.mutex.unlock();
            return;
        };
        defer next.deinit(self.allocator);
        std.mem.swap(types.ClientProfile, current, &next);
        var should_recompute = false;
        if (tab_opt) |tab| {
            tab.profile_version +%= 1;
            should_recompute = self.mode == .local_vml and tab.page.is_vss_active;
        }
        self.mutex.unlock();

        if (should_recompute) self.recomputeStylesIfNeeded(tab_id, false);
        self.recordProfile(tab_id, prof, raw_wire_opt);
    }

    fn recordProfile(self: *MockHost, tab_id: types.TabID, prof: *const types.ClientProfile, raw_wire_opt: ?[]const u8) void {
        self.mutex.lock();
        if (self.is_shutdown) {
            self.mutex.unlock();
            return;
        }
        if (prof.clone(self.allocator)) |copy| {
            var recorded = RecordedProfile{ .tab_id = tab_id, .profile = copy };
            self.recorded_profiles.append(self.allocator, recorded) catch recorded.deinit(self.allocator);
        } else |_| {}
        const hook_box: ?*ProfileHookBox = if (self.profile_hook_box) |b| blk: {
            b.retain();
            self.active_hook_calls += 1;
            break :blk b;
        } else null;
        self.mutex.unlock();

        const box = hook_box orelse return;
        defer {
            box.release(self.allocator);
            self.mutex.lock();
            self.active_hook_calls -= 1;
            self.mutex.unlock();
        }
        var enc = wire.Encoder.init(self.allocator);
        defer enc.deinit();
        const bytes = raw_wire_opt orelse blk: {
            enc.writeClientProfile(prof) catch return;
            break :blk enc.buf.items;
        };
        switch (box.payload) {
            .zig => |f| f(box.ctx, tab_id, bytes),
            .c => |f| f(box.ctx, tab_id, CBytes.fromSlice(bytes)),
        }
    }

    pub fn setDialectCapabilitiesWire(self: *MockHost, caps_wire: []const u8, probe: ProbeCallback) void {
        var dec = wire.Decoder.init(caps_wire);
        var caps = dec.readDialectCapabilities(self.allocator) catch return releaseProbe(probe);
        defer caps.deinit(self.allocator);
        dec.expectEnd() catch return releaseProbe(probe);
        self.setDialectCapabilities(&caps, probe);
    }

    fn releaseProbe(probe: ProbeCallback) void {
        switch (probe) {
            .none => {},
            .zig => |z| if (z.destroy_ctx) |d| d(z.ctx),
            .c => |c| if (c.destroy_ctx) |d| d(c.ctx),
        }
    }

    pub fn setDialectCapabilities(self: *MockHost, caps: *const types.DialectCapabilities, probe: ProbeCallback) void {
        const new_probe_box: ?*ProbeBox = switch (probe) {
            .none => null,
            .zig => |z| ProbeBox.create(self.allocator, .{ .zig = z.func }, z.ctx, z.destroy_ctx) catch null,
            .c => |c| ProbeBox.create(self.allocator, .{ .c = c.func }, c.ctx, c.destroy_ctx) catch null,
        };
        const cloned_caps = cloneDialectCapabilities(self.allocator, caps) catch {
            if (new_probe_box) |b| b.release(self.allocator);
            return;
        };

        var active_tabs: std.ArrayList(types.TabID) = .empty;
        defer active_tabs.deinit(self.allocator);

        self.mutex.lock();
        if (self.is_shutdown) {
            self.mutex.unlock();
            var tmp_c = cloned_caps;
            tmp_c.deinit(self.allocator);
            if (new_probe_box) |b| b.release(self.allocator);
            return;
        }
        var old_caps = self.dialect_capabilities;
        const old_probe_box = self.probe_box;

        const old_dialect = if (old_caps) |oc| oc.dialect else self.dialect;
        const dialect_changed = !std.ascii.eqlIgnoreCase(old_dialect, cloned_caps.dialect);

        self.dialect_capabilities = cloned_caps;
        self.probe_box = new_probe_box;
        self.capabilities_version +%= 1;
        self.supports_cache.clear(self.allocator);

        if (self.mode == .local_vml) {
            var it = self.tabs.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.page.is_vss_active) {
                    active_tabs.append(self.allocator, e.key_ptr.*) catch {};
                }
            }
            std.mem.sort(types.TabID, active_tabs.items, {}, struct {
                fn lt(_: void, a: types.TabID, b: types.TabID) bool {
                    return a < b;
                }
            }.lt);
        }
        self.mutex.unlock();

        if (old_caps) |*oc| oc.deinit(self.allocator);
        if (old_probe_box) |b| b.release(self.allocator);

        for (active_tabs.items) |tid| {
            self.recomputeStylesIfNeeded(tid, dialect_changed);
        }
    }

    pub fn setSimulatedOffline(self: *MockHost, offline: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.is_shutdown) return;
        self.is_simulated_offline = offline;
    }

    pub fn isSimulatedOffline(self: *MockHost) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.is_simulated_offline;
    }

    pub fn setNetworkReachabilityWire(self: *MockHost, reachability_wire: []const u8) void {
        var dec = wire.Decoder.init(reachability_wire);
        var state = dec.readReachability(self.allocator) catch return;
        dec.expectEnd() catch {
            state.deinit(self.allocator);
            return;
        };
        self.mutex.lock();
        if (self.is_shutdown) {
            self.mutex.unlock();
            state.deinit(self.allocator);
            return;
        }
        self.recorded_reachability.append(self.allocator, state) catch {
            state.deinit(self.allocator);
        };
        self.mutex.unlock();
    }

    pub fn setVisibility(self: *MockHost, tab_id: types.TabID, visible: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.is_shutdown) return;
        if (self.tabs.getPtr(tab_id)) |tab| {
            tab.is_visible = visible;
        }
    }

    pub fn setViewport(self: *MockHost, tab_id: types.TabID, metrics: types.ViewportMetrics) void {
        self.mutex.lock();
        var should_recompute = false;
        if (!self.is_shutdown) {
            if (self.tabs.getPtr(tab_id)) |tab| {
                const changed = !tab.has_explicit_viewport or !viewportEql(tab.viewport, metrics);
                tab.viewport = metrics;
                tab.has_explicit_viewport = true;
                should_recompute = self.mode == .local_vml and changed and tab.page.is_vss_active;
            }
        }
        self.mutex.unlock();
        if (should_recompute) {
            self.recomputeStylesIfNeeded(tab_id, false);
        }
    }

    pub fn setCSSEnvWire(self: *MockHost, tab_id: types.TabID, css_env_wire: []const u8) void {
        var dec = wire.Decoder.init(css_env_wire);
        const env = dec.readCSSEnv() catch return;
        dec.expectEnd() catch return;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.is_shutdown) return;
        if (self.tabs.getPtr(tab_id)) |tab| {
            tab.css_env = env;
        }
    }

    /// Says where the client reports the positions of a tab. The tab becomes one more owner.
    pub fn setGeometry(self: *MockHost, tab_id: types.TabID, geometry: ?*GeometrySnapshot) HostError!void {
        const replaced = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.is_shutdown) return error.HostShutdown;
            const tab = self.tabs.getPtr(tab_id) orelse return error.NoSuchTab;
            if (geometry) |new| new.retain();
            const old = tab.geometry;
            tab.geometry = geometry;
            break :blk old;
        };
        if (replaced) |old| old.release();
    }

    pub fn notifyLayoutUpdated(self: *MockHost, tab_id: types.TabID) void {
        const should_drain = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.is_shutdown) return;
            const tab = self.tabs.getPtr(tab_id) orelse return;
            self.layout_update_count += 1;
            break :blk self.repeatScrollsLocked(tab_id, tab) catch false;
        };
        if (should_drain) self.drainDeliveriesLoop();
    }

    pub fn notifyMemoryPressure(self: *MockHost, level: u8) void {
        var dropped_pages: std.ArrayList(*KeptPage) = .empty;
        defer freeKeptPages(self.allocator, &dropped_pages);
        var should_drain = false;
        defer if (should_drain) self.drainDeliveriesLoop();
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.is_shutdown) return;
        self.recorded_memory.append(self.allocator, level) catch {};
        self.ast_cache.clear(self.allocator);
        self.dropKeptPagesLocked(if (level == 0) MAX_KEPT_PAGES_WHEN_MEMORY_IS_SHORT else 0, &dropped_pages, &should_drain);
    }

    pub fn flushStorage(self: *MockHost) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.is_shutdown) return;
        self.flush_storage_count += 1;
    }

    pub fn registerCapabilityId(self: *MockHost, capability_id: []const u8) void {
        const key_copy = dupeOwnedStr(self.allocator, capability_id) catch return;
        self.mutex.lock();
        if (self.is_shutdown) {
            self.mutex.unlock();
            freeOwnedStr(self.allocator, key_copy);
            return;
        }
        const gop = self.capability_ids.getOrPut(self.allocator, key_copy) catch {
            self.mutex.unlock();
            freeOwnedStr(self.allocator, key_copy);
            return;
        };
        if (gop.found_existing) {
            freeOwnedStr(self.allocator, key_copy);
        }
        self.mutex.unlock();
    }

    pub fn unregisterCapabilityId(self: *MockHost, capability_id: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.is_shutdown) return;
        if (self.capability_ids.fetchRemove(capability_id)) |kv| {
            freeOwnedStr(self.allocator, kv.key);
        }
    }

    // ========================================================================
    // State Introspection Queries (CRANE_QUERY_* Kinds)
    // ========================================================================

    pub fn query(
        self: *MockHost,
        allocator: Allocator,
        kind: QueryKind,
        tab_id: types.TabID,
    ) HostError![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        var enc = wire.Encoder.init(allocator);
        errdefer enc.deinit();

        switch (kind) {
            .summary => {
                try enc.writeU32(wire.WIRE_MAGIC);
                try enc.writeBool(self.is_started);
                try enc.writeBool(self.is_shutdown);
                try enc.writeBool(self.is_simulated_offline);
                try enc.writeU32(@intCast(self.tabs.count()));
                try enc.writeU32(@intCast(self.recorded_inputs.len()));
                try enc.writeU32(@intCast(self.recorded_navs.items.len));
                try enc.writeU32(@intCast(self.recorded_dialogs.items.len));
                try enc.writeU32(@intCast(self.recorded_profiles.items.len));
                try enc.writeU32(@intCast(self.recorded_reachability.items.len));
                try enc.writeU32(@intCast(self.recorded_memory.items.len));
                try enc.writeU32(@intCast(self.capability_ids.count()));
                try enc.writeU64(self.layout_update_count);
                try enc.writeU64(self.flush_storage_count);
                try enc.writeU64(self.resync_request_count);
            },
            .open_tabs => {
                try enc.writeU32(@intCast(self.open_tabs_order.items.len));
                for (self.open_tabs_order.items) |tid| {
                    try enc.writeU64(tid);
                }
            },
            .tab_tree => {
                const tab = self.tabs.getPtr(tab_id) orelse return error.NoSuchTab;
                var maybe_root = try tab.page.tree.materialize(allocator);
                if (maybe_root) |*root| {
                    defer root.deinit(allocator);
                    try enc.writeSubtreeNode(root);
                }
            },
            .tab_history => {
                const tab = self.tabs.getPtr(tab_id) orelse return error.NoSuchTab;
                const first, const end = tab.partForScripts();
                try enc.writeI32(if (tab.entryInFront()) |front| @intCast(front - first) else -1);
                try enc.writeI32(tab.clientIndex(first));
                try enc.writeU32(@intCast(end - first));
                for (tab.history.items[first..end]) |entry| try enc.writeStr(entry.url);
            },
            .last_accept_header => {
                const tab = self.tabs.getPtr(tab_id) orelse return error.NoSuchTab;
                if (tab.last_request_accept_header) |hdr| {
                    return try allocator.dupe(u8, hdr);
                }
                return &.{};
            },
            .recorded_inputs => {
                const count = self.recorded_inputs.len();
                try enc.writeU32(@intCast(count));
                for (0..count) |i| {
                    const item = self.recorded_inputs.getPtr(i);
                    try enc.writeU64(item.tab_id);
                    try enc.writeInputEvent(&item.event);
                }
            },
            .recorded_navs => {
                try enc.writeU32(@intCast(self.recorded_navs.items.len));
                for (self.recorded_navs.items) |item| {
                    try enc.writeU64(item.tab_id);
                    try enc.writeU8(@intFromEnum(item.action));
                    switch (item.action) {
                        .navigate => |address| {
                            try enc.writeStr(address.url);
                            try enc.writeU8(@intFromEnum(address.hint));
                        },
                        .reload, .stop => {},
                        .go_history => |delta| try enc.writeI64(delta),
                        .retry, .close_tab => |flag| try enc.writeBool(flag),
                        .return_to_entry => |entry| {
                            try enc.writeStr(entry.key);
                            try enc.writeStr(entry.url);
                            try enc.writeStrList(entry.left);
                        },
                        .forget_entry => |key| try enc.writeStr(key),
                        .restore => |saved| {
                            try enc.writeBytes(saved.saved);
                            try enc.writeStr(saved.key);
                        },
                    }
                }
            },
            .recorded_dialogs => {
                try enc.writeU32(@intCast(self.recorded_dialogs.items.len));
                for (self.recorded_dialogs.items) |*item| {
                    try enc.writeU64(item.request_id);
                    try enc.writeDialogResponse(&item.response);
                }
            },
            .recorded_profiles => {
                try enc.writeU32(@intCast(self.recorded_profiles.items.len));
                for (self.recorded_profiles.items) |*item| {
                    try enc.writeU64(item.tab_id);
                    try enc.writeClientProfile(&item.profile);
                }
            },
            .recorded_reachability => {
                try enc.writeU32(@intCast(self.recorded_reachability.items.len));
                for (self.recorded_reachability.items) |*item| {
                    try enc.writeReachability(item);
                }
            },
            .recorded_memory => {
                try enc.writeU32(@intCast(self.recorded_memory.items.len));
                for (self.recorded_memory.items) |lvl| {
                    try enc.writeU8(lvl);
                }
            },
            .capability_ids => {
                const count = self.capability_ids.count();
                const ids = try allocator.alloc([]const u8, count);
                defer allocator.free(ids);
                var idx: usize = 0;
                var it = self.capability_ids.keyIterator();
                while (it.next()) |k| : (idx += 1) {
                    ids[idx] = k.*;
                }
                std.mem.sort([]const u8, ids, {}, struct {
                    fn lt(_: void, a: []const u8, b: []const u8) bool {
                        return std.mem.order(u8, a, b) == .lt;
                    }
                }.lt);
                try enc.writeStrList(ids);
            },
            .dialect_manifest => {
                if (self.dialect_registry) |reg_box| {
                    try enc.writeDialectManifest(&reg_box.registry.manifest);
                } else {
                    const empty_manifest = types.DialectManifest{
                        .dialect = self.dialect,
                    };
                    try enc.writeDialectManifest(&empty_manifest);
                }
            },
            .devtools_info => {
                try enc.writeDevToolsInfo(&self.devtools_info);
            },
            .recorded_files => {
                try enc.writeU32(@intCast(self.recorded_files.items.len));
                for (self.recorded_files.items) |*item| {
                    try enc.writeU64(item.id);
                    try enc.writeBool(item.is_retry);
                    try enc.writeFileResponse(&item.response);
                }
            },
            .recorded_resources => {
                try enc.writeU32(@intCast(self.recorded_resources.items.len));
                for (self.recorded_resources.items) |*item| {
                    try enc.writeU8(@intFromEnum(item.*));
                    switch (item.*) {
                        .load => |*load| {
                            try enc.writeU64(load.tab_id);
                            try enc.writeResourceRequest(&load.wanted);
                        },
                        .cancel => |id| try enc.writeU64(id),
                    }
                }
            },
        }
        return enc.toOwnedSlice();
    }

    // ========================================================================
    // Internal Route Resolution
    // ========================================================================

    /// What comes back from a route. The texts belong to the question.
    pub const RouteResolution = union(enum) {
        answer: types.RouteResponse,
        /// The route answers with `sendAnswer`.
        later,
        failure: struct { message: []const u8, status: ?i32 = null, has_no_network: bool = false },
        not_found,

        pub const silence = RouteResolution{ .failure = .{ .message = "The server has not answered." } };

        pub fn deinit(self: *RouteResolution, allocator: Allocator) void {
            if (self.* == .answer) self.answer.deinit(allocator);
            self.* = .not_found;
        }
    };

    /// A request on its way to a route
    pub const Question = struct {
        /// With this number, a test sends what comes later.
        number: u64,
        route: ?Route = null,
        profile: types.ClientProfile,
        is_offline: bool,
        is_from_cache: bool = false,

        /// Call it without the mutex.
        pub fn deinit(self: *Question, host: *MockHost) void {
            if (self.route) |*route| host.releaseRoute(route);
            self.profile.deinit(host.allocator);
        }
    };

    /// What a request has besides its address and its data. A page has the `Accept` header of its tab.
    pub const Headers = struct { accept: ?[]const u8 = null, others: []const types.KeyValue = &.{} };

    /// Returns null if the route does not answer.
    fn invokeDynamicRouteBox(
        self: *MockHost,
        box: *DynamicRouteBox,
        request: *const Request,
        number: u64,
        accept_header: []const u8,
        other_headers: []const types.KeyValue,
        current_profile: *const types.ClientProfile,
    ) Allocator.Error!?types.RouteResponse {
        var parsed_opt = try profile_mod.parseAcceptHeader(self.allocator, accept_header, "");
        defer if (parsed_opt) |*p| p.deinit(self.allocator);

        var enc = wire.Encoder.init(self.allocator);
        defer enc.deinit();
        const content = &request.content;
        var range_buffer: [32]u8 = undefined;
        var headers: [3]types.KeyValue = undefined;
        if (content.range) |range| headers = .{
            .{ .key = "Range", .value = std.fmt.bufPrint(&range_buffer, "bytes={d}-", .{range.start}) catch unreachable },
            .{ .key = "If-Range", .value = range.validator },
            .{ .key = "Accept-Encoding", .value = "identity" },
        };
        try enc.writeRouteRequest(&.{
            .id = number,
            .method = request.methodName(),
            .url = content.url,
            .content_type = if (content.method == .post) content.content_type else null,
            .body = content.body,
            .accept = accept_header,
            .headers = if (content.range != null) &headers else @constCast(other_headers),
            .profile = (if (parsed_opt) |*p| p else current_profile).*,
        });
        switch (box.payload) {
            .zig => |f| {
                const answer = try f(box.ctx, self.allocator, enc.buf.items) orelse return null;
                defer self.allocator.free(answer);
                return readRouteResponse(self.allocator, answer);
            },
            .c => |f| {
                const answer = f(box.ctx, CBytes.fromSlice(enc.buf.items));
                const bytes = (answer.ptr orelse return null)[0..answer.len];
                defer if (bytes.len > 0) lock.global_allocator.free(bytes);
                return readRouteResponse(self.allocator, bytes);
            },
        }
    }

    fn profileOfTabLocked(self: *MockHost, tab_id: types.TabID) *const types.ClientProfile {
        return if (self.tabs.getPtr(tab_id)) |tab| &tab.profile else &self.default_profile;
    }

    /// What a route gives, before it is asked
    const Route = union(enum) {
        dynamic: *DynamicRouteBox,
        static: []const u8,
        failing: RouteFailureSpec,
    };

    /// The route of an address. `keys` are the ways to write it.
    fn findRouteLocked(self: *MockHost, keys: []const []const u8, where: enum { on_the_server, in_the_cache }) Allocator.Error!?Route {
        for (keys) |key| {
            if (where == .on_the_server) if (self.failing_routes.get(key)) |failing| return .{ .failing = try failing.clone(self.allocator) };
            const dynamic, const static = if (where == .on_the_server)
                .{ &self.dynamic_routes, &self.static_routes }
            else
                .{ &self.dynamic_offline_cached_routes, &self.static_offline_cached_routes };
            if (dynamic.get(key)) |box| {
                box.retain();
                self.active_hook_calls += 1;
                return .{ .dynamic = box };
            }
            if (static.get(key)) |vml| return .{ .static = try self.allocator.dupe(u8, vml) };
        }
        return null;
    }

    fn releaseRoute(self: *MockHost, route: *Route) void {
        switch (route.*) {
            .dynamic => |box| {
                box.release(self.allocator);
                self.mutex.lock();
                self.active_hook_calls -= 1;
                self.mutex.unlock();
            },
            .static => |vml| self.allocator.free(vml),
            .failing => |*failing| failing.deinit(self.allocator),
        }
    }

    fn resolveOfflineCachedRoute(self: *MockHost, request: *const Request, tab_id: types.TabID) Allocator.Error!?[]u8 {
        var keys = try candidateRouteKeys(self.allocator, request.content.url);
        defer freeCandidateKeys(self.allocator, &keys);
        self.mutex.lock();
        var profile = self.profileOfTabLocked(tab_id).clone(self.allocator) catch |err| {
            self.mutex.unlock();
            return err;
        };
        defer profile.deinit(self.allocator);
        const found = if (self.is_shutdown) null else self.findRouteLocked(keys.items, .in_the_cache);
        self.mutex.unlock();
        var route = (try found) orelse return null;
        defer self.releaseRoute(&route);

        const accept_header = try profile_mod.formatAcceptHeader(self.allocator, &profile);
        defer self.allocator.free(accept_header);
        self.updateLastAcceptHeader(tab_id, accept_header);
        switch (route) {
            .dynamic => |box| {
                var response = try self.invokeDynamicRouteBox(box, request, 0, accept_header, &.{}, &profile) orelse return null;
                defer response.deinit(self.allocator);
                return if (response.ending == .later) null else try self.allocator.dupe(u8, response.body);
            },
            .static => |vml| return try self.allocator.dupe(u8, vml),
            .failing => unreachable,
        }
    }

    /// Whether a page comes from a route, and not from a test with `load_vml`.
    fn hasRoute(self: *MockHost, tab_id: types.TabID, request: *const Request) bool {
        var keys = candidateRouteKeys(self.allocator, request.content.url) catch return true;
        defer freeCandidateKeys(self.allocator, &keys);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.is_simulated_offline or !self.tabs.contains(tab_id) or self.dynamic_routes.contains(EVERYTHING)) return true;
        return for (keys.items) |key| {
            if (self.failing_routes.contains(key) or self.dynamic_routes.contains(key) or self.static_routes.contains(key) or
                self.dynamic_offline_cached_routes.contains(key) or self.static_offline_cached_routes.contains(key)) break true;
        } else false;
    }

    /// The dialect that the window of a tab understands
    pub fn dialectLocked(self: *const MockHost, tab: *const TabState) []const u8 {
        return if (tab.profile.dialect.len > 0) tab.profile.dialect else self.dialect;
    }

    fn dialectOf(self: *MockHost, arena: Allocator, tab_id: types.TabID) Allocator.Error![]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return arena.dupe(u8, if (self.tabs.getPtr(tab_id)) |tab| self.dialectLocked(tab) else self.dialect);
    }

    /// Finds the route for a request. Another website only answers if a test has registered its whole address. The caller asks the route
    /// without the mutex, with `ask`.
    pub fn prepareLocked(self: *MockHost, tab_id: types.TabID, request: *const Request, is_own: bool) Allocator.Error!Question {
        const url = request.content.url;
        var keys = try candidateRouteKeys(self.allocator, url);
        defer freeCandidateKeys(self.allocator, &keys);
        // The first one is the address itself. After it comes the one without a fragment, if it has one.
        const known_keys = if (is_own) keys.items else keys.items[0 .. 1 + @as(usize, @intFromBool(requests.withoutFragment(url).len < url.len))];

        const is_offline = self.is_simulated_offline;
        var question = Question{ .number = self.last_request_number +% 1, .profile = try self.profileOfTabLocked(tab_id).clone(self.allocator), .is_offline = is_offline };
        errdefer question.profile.deinit(self.allocator);
        if (!self.is_shutdown) {
            if (!is_offline) question.route = try self.findRouteLocked(known_keys, .on_the_server);
            // A cache never answers to data.
            if (question.route == null and request.content.method == .get) {
                question.route = try self.findRouteLocked(known_keys, .in_the_cache);
                question.is_from_cache = question.route != null;
            }
            if (question.route == null and !is_offline) question.route = try self.findRouteLocked(&.{EVERYTHING}, .on_the_server);
        }
        self.last_request_number = question.number;
        return question;
    }

    /// What the server says. The texts in it belong to `question`.
    pub fn ask(self: *MockHost, tab_id: types.TabID, question: *const Question, request: *const Request, headers: Headers) Allocator.Error!RouteResolution {
        const page_types = if (headers.accept == null) try profile_mod.formatAcceptHeader(self.allocator, &question.profile) else null;
        defer if (page_types) |text| self.allocator.free(text);
        if (page_types) |text| self.updateLastAcceptHeader(tab_id, text);

        const route = question.route orelse
            return if (question.is_offline) .{ .failure = .{ .message = OFFLINE_ERROR_MESSAGE, .has_no_network = true } } else .not_found;
        switch (route) {
            .dynamic => |box| {
                var response = try self.invokeDynamicRouteBox(box, request, question.number, headers.accept orelse page_types.?, headers.others, &question.profile) orelse
                    return RouteResolution.silence;
                if (response.ending != .later) return .{ .answer = response };
                response.deinit(self.allocator);
                return .later;
            },
            .static => |vml| return .{ .answer = .{ .body = try self.allocator.dupe(u8, vml) } },
            .failing => |*failing| return .{ .failure = .{ .message = failing.message, .status = failing.status_code, .has_no_network = failing.is_offline } },
        }
    }

    /// The next bytes of an answer
    pub fn sendBody(self: *MockHost, number: u64, bytes: []const u8, ending: types.BodyEnding) files.Sent {
        if (ending == .later) return .closed;
        if (navigations.isWaitingFor(self, number)) return .later;
        const sent = files.send(self, number, bytes, ending);
        return if (sent == .closed) resources.send(self, number, bytes, ending) else sent;
    }

    /// The same for a response from outside. Nothing, or something that cannot be read, means that the server does not answer.
    pub fn sendAnswerWire(self: *MockHost, number: u64, response_wire: []const u8) files.Sent {
        return self.sendAnswer(number, readRouteResponse(self.allocator, response_wire) catch null);
    }

    /// A route that answers later has its answer now. Without a `response`, the server does not answer after all. Takes over the response.
    pub fn sendAnswer(self: *MockHost, number: u64, response: ?types.RouteResponse) files.Sent {
        var resolution = if (response) |known| RouteResolution{ .answer = known } else RouteResolution.silence;
        defer resolution.deinit(self.allocator);
        // It cannot wait a second time.
        if (response != null and response.?.ending == .later) {
            resolution.deinit(self.allocator);
            resolution = .silence;
        }
        if (navigations.take(self, number)) |found| {
            if (self.receive(found.tab_id, found.loading, &resolution)) self.askForPage(found.tab_id, found.loading);
            return .sent;
        }
        const sent = files.sendAnswer(self, number, &resolution);
        return if (sent == .closed) resources.sendAnswer(self, number, &resolution) else sent;
    }

    fn updateLastAcceptHeader(self: *MockHost, tab_id: types.TabID, accept_header: []const u8) void {
        const dup = dupeOwnedStr(self.allocator, accept_header) catch return;
        self.mutex.lock();
        if (!self.is_shutdown) {
            if (self.tabs.getPtr(tab_id)) |tab| {
                if (tab.last_request_accept_header) |old| freeOwnedStr(self.allocator, old);
                tab.last_request_accept_header = dup;
                self.mutex.unlock();
                return;
            }
        }
        self.mutex.unlock();
        freeOwnedStr(self.allocator, dup);
    }

    /// Tells the client that a navigation has failed, and keeps it for `retry`. `reason` goes into the console. If the tab is
    /// on its way to another page already, nobody needs to know.
    fn failNavigation(
        self: *MockHost,
        failure: *const types.NavigationFailure,
        history_mode: HistoryMode,
        request: *Request,
        presentation_hint: types.PresentationHint,
        reason: ?[]const u8,
    ) Allocator.Error!void {
        const allocator = self.allocator;
        const tab_id = failure.tab_id;
        var messages: std.ArrayList(DeliveryEvent) = .empty;
        defer {
            for (messages.items) |*message| message.deinit(allocator);
            messages.deinit(allocator);
        }
        if (reason) |text| try appendMessage(allocator, &messages, .console, tab_id, encodeConsole(allocator, tab_id, .@"error", text));
        try appendMessage(allocator, &messages, .navigation_failure, tab_id, encodeNavFailure(allocator, failure));
        // The old one, once this one has taken its place
        var failed: ?FailedNavigation = switch (history_mode) {
            .push => |push| .{ .open = .{ .request = request.retain(), .presentation_hint = presentation_hint, .source = push.source } },
            .push_or_hint => .{ .open = .{ .request = request.retain(), .presentation_hint = presentation_hint } },
            .reload_current => .reload,
            .traverse => |traversal| .{ .traverse = traversal.step },
        };
        defer if (failed) |*old| old.deinit();

        var should_drain = false;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.is_shutdown) return;
            const tab = self.tabs.getPtr(tab_id) orelse return;
            if (history_mode.navigation()) |number| if (!tab.isUnderWay(number)) return;
            std.mem.swap(?FailedNavigation, &tab.failed, &failed);
            for (messages.items) |*message| {
                var was_kept = false;
                if (self.enqueueDeliveryLocked(message.*, &was_kept)) should_drain = true;
                if (was_kept) message.payload = &.{};
            }
            if (history_mode != .push_or_hint) navigations.endLocked(self, tab_id, tab, .failure, &should_drain);
        }
        if (should_drain) self.drainDeliveriesLoop();
    }

    // ========================================================================
    // Internal VML Commit + Live VSS 1.0 Pipeline
    // ========================================================================

    /// What the styles of a page depend on, besides the page itself. It is a copy, because the styles are resolved
    /// without the lock.
    const StyleContext = struct {
        profile_version: u64,
        capabilities_version: u64,
        viewport: ?types.ViewportMetrics,
        profile: types.ClientProfile,
        capabilities: types.DialectCapabilities,
        sheets: StylesheetSnapshot,
        supports_cache: vss_engine.SupportsCache,
        probe_box: ?*ProbeBox,
        registry: ?*RegistryBox,

        fn initLocked(host: *const MockHost, tab: *const TabState) Allocator.Error!StyleContext {
            const allocator = host.allocator;
            var profile = try tab.profile.clone(allocator);
            errdefer profile.deinit(allocator);
            var capabilities = try host.cloneEffectiveCapabilitiesLocked();
            errdefer capabilities.deinit(allocator);
            var sheets = try host.snapshotStylesheetsLocked();
            errdefer sheets.deinit(allocator);
            const supports_cache = try host.cloneSupportsCacheLocked();
            if (host.probe_box) |box| box.retain();
            if (host.dialect_registry) |box| box.retain();
            return .{
                .profile_version = tab.profile_version,
                .capabilities_version = host.capabilities_version,
                .viewport = tab.effectiveViewport(),
                .profile = profile,
                .capabilities = capabilities,
                .sheets = sheets,
                .supports_cache = supports_cache,
                .probe_box = host.probe_box,
                .registry = host.dialect_registry,
            };
        }

        fn deinit(self: *StyleContext, allocator: Allocator) void {
            self.profile.deinit(allocator);
            self.capabilities.deinit(allocator);
            self.sheets.deinit(allocator);
            self.supports_cache.deinit(allocator);
            if (self.probe_box) |box| box.release(allocator);
            if (self.registry) |box| box.release(allocator);
        }

        fn isOutdatedLocked(self: *const StyleContext, host: *const MockHost, tab: *const TabState) bool {
            return tab.profile_version != self.profile_version or
                host.capabilities_version != self.capabilities_version or
                !optViewportEql(tab.effectiveViewport(), self.viewport);
        }

        fn elements(self: *const StyleContext) ?*const ElementRegistry {
            return if (self.registry) |box| &box.registry else null;
        }

        fn probeFn(self: *const StyleContext) ?vss_engine.ProbeFn {
            return if (self.probe_box != null) probeBoxAdapter else null;
        }

        fn probeContext(self: *const StyleContext) ?*anyopaque {
            return if (self.probe_box) |box| @ptrCast(box) else null;
        }
    };

    /// What a page needs, besides the styles of its elements.
    const PreparedVSS = struct {
        font_faces: std.ArrayList(types.FontFacePayload) = .empty,
        diagnostics: std.ArrayList(vss_parser.Diagnostic) = .empty,
        /// The values that the engine cannot read. These messages have a limit of their own.
        wrong_values: std.ArrayList(vss_parser.Diagnostic) = .empty,

        fn deinit(self: *PreparedVSS, allocator: Allocator) void {
            for (self.font_faces.items) |*ff| ff.deinit(allocator);
            self.font_faces.deinit(allocator);
            for ([_]*std.ArrayList(vss_parser.Diagnostic){ &self.diagnostics, &self.wrong_values }) |list| {
                for (list.items) |*d| d.deinit(allocator);
                list.deinit(allocator);
            }
        }
    };

    /// Builds a page from its source and shows it.
    fn commitVML(
        self: *MockHost,
        vml: []const u8,
        is_from_cache: bool,
        tab_id: types.TabID,
        request: *Request,
        presentation_hint: types.PresentationHint,
        history_mode: HistoryMode,
        want_commit_wire: bool,
    ) HostError!?[]u8 {
        const url = try request.publicURL(self.allocator);
        defer self.allocator.free(url);
        self.mutex.lock();
        const known_tab = if (self.is_shutdown) null else self.tabs.getPtr(tab_id);
        const can_commit = if (known_tab) |tab| tab.canCommit(history_mode) else false;
        const snap_registry: ?*RegistryBox = if (self.dialect_registry) |r| blk: {
            r.retain();
            break :blk r;
        } else null;
        const time = if (self.tabs.getPtr(tab_id)) |tab| self.clockLocked(tab) else Clock{};
        self.mutex.unlock();
        defer if (snap_registry) |r| r.release(self.allocator);
        if (!can_commit) return null;
        const user_clock = try time;
        const elements: ?*const ElementRegistry = if (snap_registry) |r| &r.registry else null;

        // 1. Parse full VML envelope outside mutex with 1-based relative IDs so <head>,
        //    <link media="...">, <style>, <FontFace> (with originating node_id), and
        //    lifecycle templates are extracted consistently with `crane_vml_parse`.
        var relative_cursor: types.NodeID = 1;
        var parsed_env = vml_parser.parseEnvelopeEx(self.allocator, vml, elements, user_clock, &relative_cursor, null) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const message = parseErrorMessage(err);
            try self.failNavigation(&.{ .tab_id = tab_id, .url = url, .message = message }, history_mode, request, presentation_hint, message);
            return error.ParseFailed;
        };
        defer parsed_env.deinit(self.allocator);

        // 2. Reserve ID range & snapshot VSS environment under mutex.
        const node_count: u64 = if (relative_cursor > 1) relative_cursor - 1 else 1;
        var base_id: types.NodeID = 1;
        var scrolls_before_reload: []scroll_positions.SavedScroll = &.{};
        defer scroll_positions.freeSaved(self.allocator, scrolls_before_reload);
        var context: StyleContext = undefined;
        {
            var should_drain = false;
            defer if (should_drain) self.drainDeliveriesLoop();
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.is_shutdown) return null;
            const tab = self.tabs.getPtr(tab_id) orelse return null;
            if (!tab.canCommit(history_mode)) return null;
            // The page of a test takes the place of what the tab loads.
            if (history_mode == .push_or_hint) navigations.supersedeLocked(self, tab_id, tab, .new_page, &should_drain);
            context = try StyleContext.initLocked(self, tab);
            base_id = reserveNodeIDRange(&tab.next_node_id, node_count);
            const goes_back = history_mode == .reload_current and tab.entryToReload().?.scroll_restoration == .auto;
            if (goes_back) scrolls_before_reload = self.saveScrollsLocked(tab) catch &.{};
        }
        defer context.deinit(self.allocator);

        // 3. Remap IDs across root, <FontFace> nodes, and lifecycle templates.
        try remapNodeIDsInPlace(self.allocator, &parsed_env.root, base_id);
        for (parsed_env.font_faces) |*ff| {
            ff.node_id = base_id +% (ff.node_id - 1);
            try resolveFontAddress(self.allocator, ff, url);
        }
        for (parsed_env.lifecycle_templates) |*tmpl| {
            try remapNodeIDsInPlace(self.allocator, &tmpl.node, base_id);
        }

        // 4. Build the page. It takes over the parts of the envelope.
        var page = Page{ .is_loading = true, .vss_loaded_offline = context.sheets.is_offline, .request = request.retain() };
        defer page.deinit(self.allocator);
        page.document = .{
            .url = try dupeOwnedStr(self.allocator, url),
            .title = parsed_env.title,
            .is_from_cache = is_from_cache,
            .clears_saved_templates = parsed_env.clears_saved_templates,
            .templates = parsed_env.lifecycle_templates,
        };
        parsed_env.title = null;
        parsed_env.lifecycle_templates = &.{};
        page.stylesheets = parsed_env.stylesheets;
        parsed_env.stylesheets = &.{};
        if (parsed_env.shell) |vml_node| {
            const box = try self.allocator.create(PageShell);
            box.* = .{ .vml = vml_node };
            parsed_env.shell = null;
            page.shell = box;
        }

        page.tree.clock = user_clock;
        if (!(try page.tree.reset(self.allocator, &parsed_env.root))) return null;
        // What the user has changed before comes back first, because the styles can depend on it.
        const kept_values = if (history_mode == .traverse) history_mode.traverse.values else null;
        if (kept_values) |values| if (try values.putInto(self.allocator, &page.tree, elements)) {
            const root = (try page.tree.materialize(self.allocator)).?;
            parsed_env.root.deinit(self.allocator);
            parsed_env.root = root;
        };
        var prepared_vss = try self.prepareVSSOutsideLock(&parsed_env.root, &page, &context);
        defer prepared_vss.deinit(self.allocator);
        if (parsed_env.not_shown) |text| {
            const message = try std.fmt.allocPrint(self.allocator, "Text directly in <{s}> is not shown: \"{s}\"", .{ text.in, text.first_words });
            errdefer self.allocator.free(message);
            try prepared_vss.wrong_values.append(self.allocator, .{ .message = message });
        }
        try page.tree.takeStyles(self.allocator, &parsed_env.root);
        try page.takeFonts(self.allocator, &parsed_env.font_faces);
        try page.findWrongValuesIn(self.allocator, elements, &parsed_env.root, &prepared_vss.wrong_values);
        for (page.document.templates) |*template| {
            try page.findWrongValuesIn(self.allocator, elements, &template.node, &prepared_vss.wrong_values);
        }

        // 5. Show it.
        const scrolls = if (history_mode == .traverse) history_mode.traverse.scrolls else scrolls_before_reload;
        var commit_wire: ?[]u8 = null;
        _ = try self.showPage(tab_id, &page, parsed_env.root, vml, scrolls, &prepared_vss, &context, presentation_hint, history_mode, if (want_commit_wire) &commit_wire else null);
        return commit_wire;
    }

    /// Shows a page again that has waited in the history. Returns false if it could not be shown.
    fn restorePage(
        self: *MockHost,
        tab_id: types.TabID,
        kept: *KeptPage,
        presentation_hint: types.PresentationHint,
        history_mode: HistoryMode,
        scrolls: []const scroll_positions.SavedScroll,
    ) Allocator.Error!bool {
        const page = &kept.page;
        var context: StyleContext = undefined;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.is_shutdown) return false;
            const tab = self.tabs.getPtr(tab_id) orelse return false;
            context = try StyleContext.initLocked(self, tab);
        }
        defer context.deinit(self.allocator);
        context.sheets.is_offline = page.vss_loaded_offline;

        page.document.is_from_cache = true;
        page.reported_controls.clearRetainingCapacity();
        page.tree.forgetStates(types.InteractionStates.hover | types.InteractionStates.active);
        // The user can have left it before it was complete. It does not go on loading.
        page.is_loading = false;
        // The client can have dropped the page, and its fonts with it. So it gets all of them again.
        page.emitted_font_faces.clearRetainingCapacity();
        var root = (try page.tree.materialize(self.allocator)) orelse return false;
        defer root.deinit(self.allocator);
        var prepared_vss = try self.prepareVSSOutsideLock(&root, page, &context);
        defer prepared_vss.deinit(self.allocator);
        try page.tree.takeStyles(self.allocator, &root);
        return self.showPage(tab_id, page, root, null, scrolls, &prepared_vss, &context, presentation_hint, history_mode, null);
    }

    /// Puts `page` into its tab and tells the client. `root` is a copy of its elements. `vml` is the source of a page that
    /// has just been built, or null for one that has waited in the history. `scrolls` are the positions of its scroll views.
    ///
    /// Returns false if the tab is gone or already on its way to another page. Then, and after an error, nothing has
    /// changed. Otherwise it takes over what is in `page`.
    fn showPage(
        self: *MockHost,
        tab_id: types.TabID,
        page: *Page,
        root: types.SubtreeNode,
        vml: ?[]const u8,
        scrolls: []const scroll_positions.SavedScroll,
        prepared_vss: *const PreparedVSS,
        context: *const StyleContext,
        presentation_hint: types.PresentationHint,
        history_mode: HistoryMode,
        out_commit_wire: ?*?[]u8,
    ) Allocator.Error!bool {
        const allocator = self.allocator;

        // 1. Encode every message that is known by now, in the order in which the client gets them.
        var messages: std.ArrayList(DeliveryEvent) = .empty;
        defer {
            for (messages.items) |*message| message.deinit(allocator);
            messages.deinit(allocator);
        }
        for (prepared_vss.diagnostics.items) |*d| {
            const news = page.newsOf(allocator, d.message) orelse continue;
            const level: types.ConsoleLevel = switch (d.severity) {
                .warning => .warning,
                .@"error" => .@"error",
            };
            try appendMessage(allocator, &messages, .console, tab_id, encodeConsole(allocator, tab_id, level, news));
        }
        for (prepared_vss.wrong_values.items) |*d| {
            try appendMessage(allocator, &messages, .console, tab_id, encodeConsole(allocator, tab_id, .warning, d.message));
        }
        const commit_payload = blk: {
            page.scrolls.deinit(allocator);
            page.scrolls = try scroll_positions.Restoration.init(allocator, scrolls);
            var commands: std.ArrayList(types.RenderOp) = .empty;
            defer commands.deinit(allocator);
            try page.scrolls.find(allocator, &page.tree, &commands);
            const ops = try page.tree.copyWithAnswers(allocator, .{ .reset_document = page.document.withRoot(root) }, commands.items);
            defer MutableTree.freeCopyWithAnswers(allocator, ops);
            const commit = types.RenderCommit{ .tab_id = tab_id, .sequence = 0, .ops = ops };
            try appendMessage(allocator, &messages, .render_commit, tab_id, encodeRenderCommit(allocator, &commit));
            break :blk messages.getLast().payload;
        };
        if (page.is_hover_wanted) try appendMessage(allocator, &messages, .hover, tab_id, encodeHover(allocator, tab_id, true));
        for (page.fonts.values()) |*font| {
            try appendMessage(allocator, &messages, .font_face, tab_id, encodeFontFace(allocator, tab_id, &font.face));
        }
        for (prepared_vss.font_faces.items) |*ff| {
            if (!(try page.rememberFontFace(allocator, ff))) continue;
            try appendMessage(allocator, &messages, .font_face, tab_id, encodeFontFace(allocator, tab_id, ff));
        }

        var commit_wire: ?[]u8 = if (out_commit_wire != null) try allocator.dupe(u8, commit_payload) else null;
        defer if (commit_wire) |bytes| allocator.free(bytes);

        var new_entry: ?HistoryEntry = if (vml) |source| try HistoryEntry.init(allocator, &page.document, page.request.?, source, presentation_hint) else null;
        defer if (new_entry) |*entry| entry.deinit(allocator);

        // 2. What is left over is freed at the end, without the lock.
        var old_page = Page{};
        defer old_page.deinit(allocator);
        var evicted_history: std.ArrayList(HistoryEntry) = .empty;
        defer {
            for (evicted_history.items) |*entry| entry.deinit(allocator);
            evicted_history.deinit(allocator);
        }
        var dropped_pages: std.ArrayList(*KeptPage) = .empty;
        defer freeKeptPages(allocator, &dropped_pages);
        var old_failure: ?FailedNavigation = null;
        defer if (old_failure) |*failure| failure.deinit();

        var should_drain = false;
        var is_outdated = false;
        var entry_id: u64 = 0;
        var page_number: u64 = 0;
        var arrival = Arrival.other;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.is_shutdown) return false;
            if (self.capabilities_version == context.capabilities_version) self.mergeSupportsCacheLocked(&context.supports_cache);
            const tab = self.tabs.getPtr(tab_id) orelse return false;
            if (!tab.canCommit(history_mode)) return false;

            // 3. Everything that needs memory comes before the first change.
            const current = tab.currentEntry();
            const change = history_mode.changeWith(presentation_hint, current != null);
            if (change == .push or change == .replace or change == .pop_to_root) try self.nameEntryLocked(tab, &new_entry.?);
            try tab.makeRoom(allocator);

            var navigation = types.NavigationEvent{
                .tab_id = tab_id,
                .kind = .committed,
                .url = page.document.url,
                .title = page.document.title,
                .presentation_hint = presentation_hint,
                .is_restored = vml == null,
                .source_node_id = if (history_mode == .push) history_mode.push.source else null,
            };
            var index: i64 = undefined;
            switch (change) {
                .push => {
                    index = tab.history_base_index + @as(i64, @intCast(tab.lengthUpToCurrent()));
                    navigation.entry_key = new_entry.?.key;
                },
                .replace => {
                    index = tab.history_base_index + tab.current_index;
                    navigation.entry_key = new_entry.?.key;
                },
                .pop_to_root => {
                    index = 0;
                    navigation.entry_key = new_entry.?.key;
                },
                .reload => {
                    index = tab.history_base_index + tab.current_index;
                    navigation.entry_key = tab.history.items[current.?].key;
                },
                .traverse => {
                    const step = history_mode.traverse.step;
                    index = tab.history_base_index + @as(i64, @intCast(tab.placeAfter(step)));
                    const entry = tab.entryWithID(step.to).?;
                    navigation.entry_key = entry.key;
                    if (entry.title) |title| navigation.title = title;
                },
            }
            navigation.entry_index = @intCast(std.math.clamp(index, 0, std.math.maxInt(i32)));
            try appendMessage(allocator, &messages, .navigation, tab_id, encodeNavEvent(allocator, &navigation));
            // No script of the old page does anything any more.
            for (tab.page.clicks.items) |node_id| try appendMessage(allocator, &messages, .activated, tab_id, encodeActivated(allocator, tab_id, node_id));
            for (tab.page.refreshes.list.items) |refresh| {
                try appendMessage(allocator, &messages, .refreshed, tab_id, encodeRefreshed(allocator, tab_id, refresh.node_id, refresh.has_waited));
            }

            // The page that the user leaves waits, unless another one takes its place in the history.
            const left_index: ?usize = switch (change) {
                .push, .traverse => current,
                .replace, .pop_to_root, .reload => null,
            };
            const left_scrolls: []scroll_positions.SavedScroll = if (left_index != null) self.saveScrollsLocked(tab) catch &.{} else &.{};
            errdefer scroll_positions.freeSaved(allocator, left_scrolls);
            // It can have another entry, whose address a script has changed.
            const has_other_entry = change == .replace and tab.countEntriesOf(tab.page.number) > 1;
            if (left_index != null or has_other_entry) {
                const most = tab.kept_pages.count() + tab.taken_pages.count() + 1;
                try tab.kept_pages.ensureTotalCapacity(allocator, most);
                try tab.taken_pages.ensureTotalCapacity(allocator, most);
            }
            const kept: ?*KeptPage = if ((left_index != null or has_other_entry) and tab.page.tree.root_id != null) try allocator.create(KeptPage) else null;
            errdefer if (kept) |box| allocator.destroy(box);

            // The calls of a page that stays go on. But nobody waits for the answers to its dialogs any more, and a navigation
            // ends the reading of files for a form.
            var cancelled_count: usize = 0;
            for (tab.page.pending_requests.keys()) |request| {
                if (kept != null and tab.isCallOfPage(request)) continue;
                const payload = try encodeCancellation(allocator, tab_id, request);
                errdefer allocator.free(payload);
                try messages.insert(allocator, cancelled_count, .{ .kind = .request_cancelled, .tab_id = tab_id, .payload = payload });
                cancelled_count += 1;
            }
            if (self.delegate_box != null) try self.pending_deliveries.ensureUnusedCapacity(allocator, messages.items.len);

            // 4. From here on, nothing can fail.
            if (left_index) |i| {
                scroll_positions.freeSaved(allocator, tab.history.items[i].scrolls);
                tab.history.items[i].scrolls = left_scrolls;
            }
            if (tab.geometry) |geometry| page.scrolls.last_report = geometry.scrollReports();
            var request_index = tab.page.pending_requests.count();
            while (request_index > 0) {
                request_index -= 1;
                if (!tab.isCallOfPage(tab.page.pending_requests.keys()[request_index])) tab.page.pending_requests.orderedRemoveAt(request_index);
            }
            tab.forgetForms(allocator, history_mode == .traverse);
            tab.page.clicks.clearRetainingCapacity();
            tab.page.refreshes.clear(allocator);
            tab.page.awaitEntry(allocator, null);
            tab.page.transitions.forgetFront();
            if (kept) |box| {
                // If the new page is in its place, the user has left it. So it asks no more until the user comes back.
                if (change == .push and presentation_hint == .none) tab.page.has_cancelled = false;
                tab.page.scrolls.deinit(allocator);
                box.* = .{ .page = tab.page, .left_at_ns = self.nowLocked(), .entry_id = tab.history.items[current.?].id };
                tab.kept_pages.putAssumeCapacity(tab.page.number, box);
            } else {
                old_page = tab.page;
            }
            tab.page = page.*;
            page.* = .{};
            tab.page.tree.new_values.clearRetainingCapacity();
            switch (change) {
                .push, .replace, .pop_to_root => {
                    tab.last_page_number += 1;
                    tab.page.number = tab.last_page_number;
                    new_entry.?.page_number = tab.page.number;
                },
                .reload => tab.page.number = tab.history.items[current.?].page_number,
                .traverse => {
                    tab.page.number = tab.entryWithID(history_mode.traverse.step.to).?.page_number;
                    _ = tab.taken_pages.swapRemove(tab.page.number);
                },
            }
            std.mem.swap(?FailedNavigation, &tab.failed, &old_failure);
            tab.tree_version +%= 1;
            tab.vss_generation +%= 1;

            switch (change) {
                .push => {
                    // It is in the sheet that is open. If the user comes back from outside, the sheet opens again.
                    if (presentation_hint == .none and current != null) new_entry.?.presentation_hint = preservedModalHint(tab.history.items[current.?].presentation_hint);
                    tab.putEntry(allocator, tab.lengthUpToCurrent(), new_entry.?, &evicted_history);
                    new_entry = null;
                },
                .replace => {
                    const entry = &tab.history.items[current.?];
                    const preserved = preservedModalHint(entry.presentation_hint);
                    if (preserved != .none) new_entry.?.presentation_hint = preserved;
                    std.mem.swap(HistoryEntry, entry, &new_entry.?);
                },
                .pop_to_root => {
                    tab.startAnew(allocator, new_entry.?, &evicted_history);
                    new_entry = null;
                },
                .reload => {
                    const entry = &tab.history.items[current.?];
                    // The server can have led to another address.
                    std.mem.swap([]u8, &entry.url, &new_entry.?.url);
                    std.mem.swap(*Request, &entry.request, &new_entry.?.request);
                    std.mem.swap([]u8, &entry.vml, &new_entry.?.vml);
                    std.mem.swap(?[]u8, &entry.title, &new_entry.?.title);
                },
                .traverse => {
                    const step = history_mode.traverse.step;
                    const entry = tab.entryWithID(step.to).?;
                    if (new_entry) |*answer| if (entry.vml.len == 0) {
                        // The server has sent it now.
                        inline for (.{ "url", "request", "vml", "title" }) |field| {
                            std.mem.swap(@FieldType(HistoryEntry, field), &@field(entry, field), &@field(answer, field));
                        }
                    };
                    tab.arrive(allocator, step, &evicted_history);
                },
            }
            if (history_mode != .push_or_hint) navigations.arriveLocked(tab);
            // The next step counts from the new page.
            if (change != .traverse and change != .reload) tab.counted = null;
            tab.limitSentData(allocator, MAX_SENT_BYTES);

            const sequence = tab.allocateSequence();
            std.mem.writeInt(u64, commit_payload[12..20], sequence, .little);
            if (commit_wire) |bytes| std.mem.writeInt(u64, bytes[12..20], sequence, .little);

            for (messages.items) |*message| {
                var was_kept = false;
                if (self.enqueueDeliveryLocked(message.*, &was_kept)) should_drain = true;
                if (was_kept) message.payload = &.{};
            }
            self.dropPagesWithoutEntryLocked(tab_id, tab, if (change == .pop_to_root) &.{} else evicted_history.items, .too_many_entries, &dropped_pages, &should_drain);
            self.dropKeptPagesLocked(MAX_KEPT_PAGES, &dropped_pages, &should_drain);
            leaving.updateLocked(self, tab_id, tab, &should_drain);
            is_outdated = tab.page.is_vss_active and context.isOutdatedLocked(self, tab);
            const entry = &tab.history.items[tab.currentEntry().?];
            entry_id = entry.id;
            page_number = tab.page.number;
            if (scrolls.len == 0 and entry.scroll_restoration == .auto) arrival = .jump;
        }

        if (out_commit_wire) |out| {
            out.* = commit_wire;
            commit_wire = null;
        }
        if (should_drain) self.drainDeliveriesLoop();
        if (is_outdated) self.recomputeStylesIfNeeded(tab_id, false);
        // A new page opens at the place that its address names, unless the user comes back to a position. It is there when it hears
        // `load`.
        if (vml != null) _ = self.scrollToEntry(tab_id, entry_id, arrival) catch false;
        if (vml != null) self.finishLoading(tab_id);
        if (vml != null) self.autofocusNewPage(tab_id, page_number) catch {};
        return true;
    }

    /// A new page hears `load`. What its scripts open or send until then takes its place in the history. A page that has waited in
    /// the history does not load again.
    fn finishLoading(self: *MockHost, tab_id: types.TabID) void {
        self.beginTask(tab_id);
        defer self.endTask(tab_id);
        const number = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            break :blk (self.tabs.getPtr(tab_id) orelse return).page.number;
        };
        _ = self.fireEvent(tab_id, &.{ .name = "load", .node_id = 0 });
        self.mutex.lock();
        defer self.mutex.unlock();
        const tab = self.tabs.getPtr(tab_id) orelse return;
        if (tab.page.number == number) tab.page.is_loading = false;
    }

    /// Where the scroll views of the current page are now. The caller owns the result.
    pub fn saveScrollsLocked(self: *MockHost, tab: *const TabState) Allocator.Error![]scroll_positions.SavedScroll {
        var reports: scroll_positions.Scrolls = if (tab.geometry) |geometry| try geometry.allScrolls(self.allocator) else .empty;
        defer reports.deinit(self.allocator);
        return tab.page.scrolls.save(self.allocator, &tab.page.tree, &reports);
    }

    /// After `ops` have been applied, adds a command for each scroll view that can go back to its place now.
    fn continueScrollsLocked(
        self: *MockHost,
        tab: *TabState,
        old_root_id: ?types.NodeID,
        ops: []const types.RenderOp,
        commands: *std.ArrayList(types.RenderOp),
    ) Allocator.Error!void {
        const scrolls = &tab.page.scrolls;
        if (scrolls.pending.items.len == 0) return;
        // Another page
        if (tab.page.tree.root_id != old_root_id) return scrolls.stop(self.allocator);
        var has_new_elements = false;
        for (ops) |op| switch (op) {
            // The page scrolls by itself.
            .scroll_to, .scroll_into_view => return scrolls.stop(self.allocator),
            .reset_document, .insert_subtree => has_new_elements = true,
            .set_attribute => |a| has_new_elements = has_new_elements or std.mem.eql(u8, a.name, "id"),
            else => {},
        };
        if (!has_new_elements) return;
        if (tab.geometry) |geometry| {
            var reports = try geometry.allScrolls(self.allocator);
            defer reports.deinit(self.allocator);
            if (scrolls.isStoppedByUser(&tab.page.tree, &reports)) return scrolls.stop(self.allocator);
        }
        try scrolls.find(self.allocator, &tab.page.tree, commands);
    }

    /// Sends a command for each scroll view whose content has got longer, and that is still not at its place. Returns true if
    /// caller must run `drainDeliveriesLoop`.
    fn repeatScrollsLocked(self: *MockHost, tab_id: types.TabID, tab: *TabState) Allocator.Error!bool {
        const geometry = tab.geometry orelse return false;
        if (tab.page.scrolls.pending.items.len == 0) return false;
        var reports = try geometry.allScrolls(self.allocator);
        defer reports.deinit(self.allocator);
        var commands: std.ArrayList(types.RenderOp) = .empty;
        defer commands.deinit(self.allocator);
        try tab.page.scrolls.check(self.allocator, &tab.page.tree, &reports, &commands);
        return self.sendCommandsLocked(tab_id, tab, commands.items);
    }

    /// Returns true if the caller must run `drainDeliveriesLoop`.
    fn sendCommandsLocked(self: *MockHost, tab_id: types.TabID, tab: *TabState, commands: []types.RenderOp) Allocator.Error!bool {
        if (commands.len == 0) return false;
        const commit = types.RenderCommit{ .tab_id = tab_id, .sequence = tab.peekNextSequence(), .ops = commands };
        const payload = try encodeRenderCommit(self.allocator, &commit);
        var kept = false;
        defer if (!kept) self.allocator.free(payload);
        if (self.delegate_box != null) try self.pending_deliveries.ensureUnusedCapacity(self.allocator, 1);
        _ = tab.allocateSequence();
        return self.enqueueDeliveryLocked(.{ .kind = .render_commit, .tab_id = tab_id, .payload = payload }, &kept);
    }

    /// A page goes with its last entry. `evicted` has those that are gone since the last time. If the user has not left them,
    /// there were too many.
    pub fn dropPagesWithoutEntryLocked(
        self: *MockHost,
        tab_id: types.TabID,
        tab: *TabState,
        evicted: []const HistoryEntry,
        reason: leaving.Reason,
        dropped: *std.ArrayList(*KeptPage),
        should_drain: *bool,
    ) void {
        var i: usize = 0;
        while (i < tab.kept_pages.count()) {
            const kept = tab.kept_pages.values()[i];
            if (tab.countEntriesOf(kept.page.number) > 0) {
                i += 1;
                continue;
            }
            const is_lost = for (evicted) |*entry| {
                if (entry.page_number == kept.page.number and !entry.is_left) break kept.page.has_cancelled and kept.page.is_touched;
            } else false;
            self.dropPageLocked(tab_id, tab, kept, if (is_lost) reason else null, dropped, should_drain);
        }
    }

    /// Takes away the pages that have waited for too long.
    fn dropOldPages(self: *MockHost) void {
        var dropped_pages: std.ArrayList(*KeptPage) = .empty;
        defer freeKeptPages(self.allocator, &dropped_pages);
        var should_drain = false;
        self.mutex.lock();
        self.dropKeptPagesLocked(MAX_KEPT_PAGES, &dropped_pages, &should_drain);
        self.mutex.unlock();
        if (should_drain) self.drainDeliveriesLoop();
    }

    /// The entries of a page keep what the user has changed on it. If the user has to agree before the page comes again, because it is
    /// the answer to a form, it starts anew, as in a browser.
    fn keepValuesLocked(self: *MockHost, tab: *TabState, page: *const Page) void {
        if (tab.countEntriesOf(page.number) == 0) return;
        const values = KeptValues.of(self.allocator, &page.tree, self.elementsLocked()) catch return;
        defer if (values) |known| known.release();
        for (tab.allEntries()) |entries| for (entries) |*entry| {
            if (entry.page_number == page.number and entry.request.content.method == .get) entry.keepValues(values);
        };
    }

    /// `lost_because` says why the user loses something without a question. The caller frees `dropped` without the lock.
    fn dropPageLocked(
        self: *MockHost,
        tab_id: types.TabID,
        tab: *TabState,
        kept: *KeptPage,
        lost_because: ?leaving.Reason,
        dropped: *std.ArrayList(*KeptPage),
        should_drain: *bool,
    ) void {
        _ = tab.kept_pages.orderedRemove(kept.page.number);
        self.keepValuesLocked(tab, &kept.page);
        self.cancelRequestsLocked(tab_id, &kept.page, should_drain);
        if (lost_because) |reason| leaving.warnAboutLocked(self, tab_id, &kept.page, reason, should_drain);
        dropped.append(self.allocator, kept) catch kept.destroy(self.allocator);
    }

    /// Takes away the pages that have waited for too long, and then the oldest ones until only `most` are left. One that can ask
    /// stays until there is no memory at all, because the user would lose something.
    fn dropKeptPagesLocked(self: *MockHost, most: usize, dropped: *std.ArrayList(*KeptPage), should_drain: *bool) void {
        const now = self.nowLocked();
        while (true) {
            var count: usize = 0;
            var oldest: ?*KeptPage = null;
            var tab_of_oldest: @TypeOf(self.tabs).Entry = undefined;
            var tabs = self.tabs.iterator();
            while (tabs.next()) |tab| for (tab.value_ptr.kept_pages.values()) |kept| {
                if (most > 0 and tab.value_ptr.canAsk(kept)) continue;
                count += 1;
                if (oldest != null and oldest.?.left_at_ns <= kept.left_at_ns) continue;
                oldest = kept;
                tab_of_oldest = tab;
            };
            const kept = oldest orelse return;
            if (count <= most and now -| kept.left_at_ns <= KEPT_PAGE_LIFE_NS) return;
            const tab_id, const tab = .{ tab_of_oldest.key_ptr.*, tab_of_oldest.value_ptr };
            self.dropPageLocked(tab_id, tab, kept, if (tab.canAsk(kept)) .memory else null, dropped, should_drain);
            leaving.updateLocked(self, tab_id, tab, should_drain);
        }
    }

    const PageStylesheets = struct {
        active: std.ArrayList(vss_engine.StylesheetSource) = .empty,
        /// Their `media` does not match now, so they style nothing and report nothing.
        dormant: std.ArrayList(vss_engine.StylesheetSource) = .empty,

        fn deinit(self: *PageStylesheets, allocator: Allocator) void {
            for ([_]*std.ArrayList(vss_engine.StylesheetSource){ &self.active, &self.dormant }) |list| {
                for (list.items) |*sheet| sheet.deinit(allocator);
                list.deinit(allocator);
            }
        }
    };

    /// Puts the styles into `root`, which has the elements of `page`, and into the offline screens of `page`.
    fn prepareVSSOutsideLock(
        self: *MockHost,
        root: *types.SubtreeNode,
        page: *Page,
        context: *StyleContext,
    ) Allocator.Error!PreparedVSS {
        var prepared = PreparedVSS{};
        errdefer prepared.deinit(self.allocator);

        var env = try mediaEnvironment(self.allocator, context.viewport, &context.profile);
        defer env.deinit(self.allocator);

        var sources = PageStylesheets{};
        defer sources.deinit(self.allocator);

        const policy = stylePolicyOf(page.request);
        var has_stylesheet = false;
        var has_inline_vss = false;
        try self.extractStylesheetSources(
            root,
            page.stylesheets,
            page.document.url,
            if (policy) |*known| known else null,
            context.capabilities.dialect,
            &env,
            &context.sheets,
            &sources,
            &prepared.diagnostics,
            &has_stylesheet,
            &has_inline_vss,
        );

        page.is_vss_active = has_stylesheet or has_inline_vss;
        page.vss_uses_empty_pseudo = false;
        page.vss_uses_validity = false;
        page.is_hover_wanted = false;
        const templates = page.document.templates;
        if (!page.is_vss_active and templates.len == 0) return prepared;

        var registry = try buildEngineRegistry(self.allocator, &context.sheets);
        defer freeEngineRegistry(self.allocator, &registry);

        // A lifecycle template gets its styles as if it were the only child of <body>.
        for (0..templates.len + 1) |i| {
            const is_page = i == 0;
            if (is_page and !page.is_vss_active) continue;
            const target = if (is_page) root else &templates[i - 1].node;

            var res = try vss_engine.resolveDocumentWithOptions(
                self.allocator,
                target,
                sources.active.items,
                &registry,
                &.{},
                &env,
                &context.capabilities,
                context.probeFn(),
                context.probeContext(),
                .{
                    .supports_cache = &context.supports_cache,
                    .ast_cache = &self.ast_cache,
                    .dormant_stylesheets = sources.dormant.items,
                    .elements = context.elements(),
                    .shell = if (page.shell) |shell| &shell.vml else null,
                    .body = if (is_page) null else root,
                    .policy = if (policy) |*known| known else null,
                },
            );
            defer res.deinit(self.allocator);
            try attachResolvedStylesIteratively(self.allocator, target, &res);

            // Every screen reports the mistakes of the stylesheets again.
            const known = prepared.diagnostics.items.len;
            for (res.diagnostics) |d| {
                if (!is_page and hasDiagnostic(prepared.diagnostics.items[0..known], d.message)) continue;
                var cloned_d = try d.clone(self.allocator);
                errdefer cloned_d.deinit(self.allocator);
                try prepared.diagnostics.append(self.allocator, cloned_d);
            }
            if (!is_page) continue;

            page.vss_uses_empty_pseudo = res.uses_empty_pseudo;
            page.vss_uses_validity = res.uses_validity;
            page.is_hover_wanted = res.uses_hover;
            for (res.font_faces) |ff| {
                var cloned_ff = try ff.clone(self.allocator);
                errdefer cloned_ff.deinit(self.allocator);
                try prepared.font_faces.append(self.allocator, cloned_ff);
            }
        }

        return prepared;
    }

    fn hasDiagnostic(diagnostics: []const vss_parser.Diagnostic, message: []const u8) bool {
        for (diagnostics) |d| {
            if (std.mem.eql(u8, d.message, message)) return true;
        }
        return false;
    }

    fn matchesMediaQuery(
        self: *MockHost,
        raw_media: ?[]const u8,
        media_env: *const vss_engine.MediaEnvironment,
    ) Allocator.Error!bool {
        const raw = raw_media orelse return true;
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return true;
        var mq_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer mq_arena.deinit();
        const mq_list = try vss_parser.parseMediaQueryList(mq_arena.allocator(), trimmed);
        return vss_engine.evaluateMediaQueryList(mq_list, media_env);
    }

    /// Null if the server of a page allows all styles
    fn stylePolicyOf(request: ?*const Request) ?content_policy.StylePolicy {
        const content = &(request orelse return null).content;
        return if (content.policy.len == 0) null else .{ .header = content.policy, .page = content.url };
    }

    /// The server of the page does not allow something. Takes over `message`.
    fn appendRefusal(self: *MockHost, out: *std.ArrayList(vss_parser.Diagnostic), message: []const u8) Allocator.Error!void {
        errdefer self.allocator.free(message);
        if (hasDiagnostic(out.items, message)) return self.allocator.free(message);
        try out.append(self.allocator, .{ .severity = .@"error", .message = message });
    }

    fn appendStylesheet(
        self: *MockHost,
        element: *const types.StylesheetElement,
        base_url_opt: ?[]const u8,
        policy: ?*const content_policy.StylePolicy,
        active_dialect: []const u8,
        media_env: *const vss_engine.MediaEnvironment,
        sheets_snap: *const StylesheetSnapshot,
        out_sources: *PageStylesheets,
        out_diags: *std.ArrayList(vss_parser.Diagnostic),
        out_has_stylesheet: *bool,
    ) Allocator.Error!void {
        if (!vss_engine.isContentTypeCompatible(element.media_type, active_dialect)) return;

        const is_dormant = !(try self.matchesMediaQuery(element.media_query, media_env));
        const out = if (is_dormant) &out_sources.dormant else &out_sources.active;

        const raw_href = switch (element.source) {
            .link => |address| address,
            .rules => |rules| {
                if (policy) |known| if (known.findRefusalOfOwn(.{ .rules = .{ .text = rules, .nonce = element.nonce } })) |refusal| {
                    var arena = std.heap.ArenaAllocator.init(self.allocator);
                    defer arena.deinit();
                    const reason = try refusal.describe(arena.allocator());
                    return self.appendRefusal(out_diags, try std.fmt.allocPrint(self.allocator, "A <style> does not count, because the server of the page does not allow it ({s}).", .{reason}));
                };
                const url = try dupeOwnedStr(self.allocator, base_url_opt orelse "");
                errdefer freeOwnedStr(self.allocator, url);
                const content_type: ?[]const u8 = if (element.media_type) |m| try self.allocator.dupe(u8, m) else null;
                errdefer if (content_type) |m| self.allocator.free(m);
                const body = try dupeOwnedStr(self.allocator, rules);
                errdefer freeOwnedStr(self.allocator, body);
                try out.append(self.allocator, .{ .url = url, .content_type = content_type, .body = body, .is_in_page = true });
                out_has_stylesheet.* = true;
                return;
            },
        };

        if (try addresses.resolveAllowed(self.allocator, raw_href, base_url_opt, false)) |resolved_url| {
            defer self.allocator.free(resolved_url);
            if (policy) |known| {
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                if (try known.findRefusalOfAddress(arena.allocator(), resolved_url, element.nonce)) |refusal| {
                    const message = try refusal.explainAddress(arena.allocator(), resolved_url);
                    return self.appendRefusal(out_diags, try self.allocator.dupe(u8, message));
                }
            }
            // Also while it does not match or has not answered: it can apply later.
            out_has_stylesheet.* = true;
            var keys = try candidateRouteKeys(self.allocator, resolved_url);
            defer freeCandidateKeys(self.allocator, &keys);
            var has_raw = false;
            for (keys.items) |k| {
                if (std.mem.eql(u8, k, raw_href)) {
                    has_raw = true;
                    break;
                }
            }
            if (!has_raw) {
                const raw_dup = try dupeOwnedStr(self.allocator, raw_href);
                errdefer freeOwnedStr(self.allocator, raw_dup);
                try keys.append(self.allocator, raw_dup);
            }

            switch (sheets_snap.lookup(keys.items)) {
                .loaded => |sheet| {
                    if (vss_engine.isContentTypeCompatible(sheet.content_type, active_dialect)) {
                        const u_dup = try dupeOwnedStr(self.allocator, resolved_url);
                        errdefer freeOwnedStr(self.allocator, u_dup);
                        const ct_dup = try dupeOwnedStr(self.allocator, sheet.content_type);
                        errdefer freeOwnedStr(self.allocator, ct_dup);
                        const b_dup = try dupeOwnedStr(self.allocator, sheet.body);
                        errdefer freeOwnedStr(self.allocator, b_dup);
                        try out.append(self.allocator, .{
                            .url = u_dup,
                            .content_type = ct_dup,
                            .body = b_dup,
                        });
                    } else if (!is_dormant) {
                        const msg = try std.fmt.allocPrint(
                            self.allocator,
                            "Skipped VSS stylesheet '{s}' with foreign dialect Content-Type '{s}'.",
                            .{ raw_href, sheet.content_type },
                        );
                        errdefer self.allocator.free(msg);
                        try out_diags.append(self.allocator, .{ .severity = .warning, .message = msg });
                    }
                },
                .failed => |f| if (!is_dormant) {
                    const msg = if (f.status_code) |sc|
                        try std.fmt.allocPrint(
                            self.allocator,
                            "Failed to load VSS stylesheet '{s}' (HTTP {d}): {s}",
                            .{ raw_href, sc, f.message },
                        )
                    else
                        try std.fmt.allocPrint(
                            self.allocator,
                            "Failed to load VSS stylesheet '{s}': {s}",
                            .{ raw_href, f.message },
                        );
                    errdefer self.allocator.free(msg);
                    try out_diags.append(self.allocator, .{ .severity = .warning, .message = msg });
                },
                .offline_miss => if (!is_dormant) {
                    const msg = try std.fmt.allocPrint(
                        self.allocator,
                        "Failed to load VSS stylesheet '{s}': {s}",
                        .{ raw_href, OFFLINE_ERROR_MESSAGE },
                    );
                    errdefer self.allocator.free(msg);
                    try out_diags.append(self.allocator, .{ .severity = .warning, .message = msg });
                },
                .unregistered => {},
            }
        } else if (!is_dormant) {
            const msg = try addresses.explainRefusal(self.allocator, "VSS stylesheet href", raw_href, base_url_opt);
            errdefer self.allocator.free(msg);
            try out_diags.append(self.allocator, .{ .severity = .warning, .message = msg });
        }
    }

    fn extractStylesheetSources(
        self: *MockHost,
        root: *const types.SubtreeNode,
        stylesheets: []const types.StylesheetElement,
        document_url: []const u8,
        policy: ?*const content_policy.StylePolicy,
        active_dialect: []const u8,
        media_env: *const vss_engine.MediaEnvironment,
        sheets_snap: *const StylesheetSnapshot,
        out_sources: *PageStylesheets,
        out_diags: *std.ArrayList(vss_parser.Diagnostic),
        out_has_stylesheet: *bool,
        out_has_inline_vss: *bool,
    ) Allocator.Error!void {
        const base_url_opt: ?[]const u8 = if (document_url.len >= 6 and std.ascii.eqlIgnoreCase(document_url[0..6], "about:"))
            null
        else if (document_url.len > 0)
            document_url
        else
            null;

        // 1. The stylesheets outside of the <body>.
        for (stylesheets) |*element| {
            if (element.is_in_body) continue;
            try self.appendStylesheet(element, base_url_opt, policy, active_dialect, media_env, sheets_snap, out_sources, out_diags, out_has_stylesheet);
        }

        // 2. Those in the <body>, as they are now, and whether there are `style` attributes.
        const WalkItem = struct {
            node: *const types.SubtreeNode,
            in_head: bool,
        };
        var stack: std.ArrayList(WalkItem) = .empty;
        defer stack.deinit(self.allocator);
        try stack.append(self.allocator, .{ .node = root, .in_head = false });

        while (stack.items.len > 0) {
            const item = stack.pop().?;
            const node = item.node;
            if (node.kind == .template) continue;

            // Exact lowercase reserved envelope tags (so PascalCase <Link>/<Title> are UI elements!).
            const is_head = node.kind == .element and std.mem.eql(u8, node.tag_name, "head");
            const next_in_head = item.in_head or is_head;

            if (node.kind == .element) {
                if (std.mem.eql(u8, node.tag_name, "link") or std.mem.eql(u8, node.tag_name, "style")) {
                    const element = try vml_parser.readStylesheet(self.allocator, node) orelse continue;
                    defer element.deinit(self.allocator);
                    try self.appendStylesheet(&element, base_url_opt, policy, active_dialect, media_env, sheets_snap, out_sources, out_diags, out_has_stylesheet);
                    continue;
                }

                const style = if (next_in_head) null else node.getAttribute("style");
                if (style) |text| {
                    if (if (policy) |known| known.findRefusalOfOwn(.{ .attribute = text }) else null) |refusal| {
                        var arena = std.heap.ArenaAllocator.init(self.allocator);
                        defer arena.deinit();
                        const reason = try refusal.describe(arena.allocator());
                        try self.appendRefusal(out_diags, try std.fmt.allocPrint(self.allocator, "A style attribute does not count, because the server of the page does not allow it ({s}). So its element has none of these modifiers.", .{reason}));
                    } else out_has_inline_vss.* = true;
                }
            }

            var i = node.children.len;
            while (i > 0) {
                i -= 1;
                try stack.append(self.allocator, .{ .node = &node.children[i], .in_head = next_in_head });
            }
        }
    }

    /// A copy of what the styles of the current page depend on.
    const PageCopy = struct {
        tree_version: u64,
        vss_generation: u64,
        document_url: []u8,
        request: ?*Request,
        stylesheets: []types.StylesheetElement,
        shell: ?*PageShell,
        root: types.SubtreeNode,
        sent_styles: std.AutoHashMapUnmanaged(types.NodeID, SentStyles),
        context: StyleContext,

        fn initLocked(host: *const MockHost, tab: *const TabState) Allocator.Error!?PageCopy {
            const allocator = host.allocator;
            const page = &tab.page;
            var root = (try page.tree.materialize(allocator)) orelse return null;
            errdefer root.deinit(allocator);
            const document_url = try dupeOwnedStr(allocator, page.document.url);
            errdefer freeOwnedStr(allocator, document_url);
            const stylesheets = try types.cloneStylesheetElements(allocator, page.stylesheets);
            errdefer types.freeStylesheetElements(allocator, stylesheets);
            var sent_styles = try page.tree.snapshotStyles(allocator);
            errdefer freeStyleSnapshot(allocator, &sent_styles);
            var context = try StyleContext.initLocked(host, tab);
            context.sheets.is_offline = page.vss_loaded_offline;
            if (page.shell) |shell| shell.retain();
            return .{
                .tree_version = tab.tree_version,
                .vss_generation = tab.vss_generation,
                .document_url = document_url,
                .request = if (page.request) |request| request.retain() else null,
                .stylesheets = stylesheets,
                .shell = page.shell,
                .root = root,
                .sent_styles = sent_styles,
                .context = context,
            };
        }

        fn deinit(self: *PageCopy, allocator: Allocator) void {
            freeOwnedStr(allocator, self.document_url);
            if (self.request) |request| request.release();
            types.freeStylesheetElements(allocator, self.stylesheets);
            if (self.shell) |shell| shell.release(allocator);
            self.root.deinit(allocator);
            freeStyleSnapshot(allocator, &self.sent_styles);
            self.context.deinit(allocator);
        }
    };

    fn recomputeStylesIfNeeded(self: *MockHost, tab_id: types.TabID, force_recompile: bool) void {
        self.recomputeStylesIfNeededWithDirty(tab_id, force_recompile, null, null);
    }

    fn recomputeStylesIfNeededWithDirty(
        self: *MockHost,
        tab_id: types.TabID,
        force_recompile: bool,
        dirty_node_ids: ?[]const types.NodeID,
        animation: ?[]const u8,
    ) void {
        var attempt: usize = 0;
        while (attempt < 3) : (attempt += 1) {
            var copy: PageCopy = undefined;
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.is_shutdown) return;
                const tab = self.tabs.getPtr(tab_id) orelse return;
                if (!tab.page.is_vss_active and !force_recompile) return;
                copy = (PageCopy.initLocked(self, tab) catch return) orelse return;
            }
            defer copy.deinit(self.allocator);
            const context = &copy.context;
            const policy = stylePolicyOf(copy.request);

            // Build MediaEnvironment first so `<link media="...">` uses the live viewport and profile!
            var env = mediaEnvironment(self.allocator, context.viewport, &context.profile) catch return;
            defer env.deinit(self.allocator);

            // Extract stylesheets & resolve completely outside mutex using persistent AST cache.
            var sources = PageStylesheets{};
            defer sources.deinit(self.allocator);
            var extra_diags: std.ArrayList(vss_parser.Diagnostic) = .empty;
            defer {
                for (extra_diags.items) |*d| d.deinit(self.allocator);
                extra_diags.deinit(self.allocator);
            }
            var has_stylesheet = false;
            var has_inline_vss = false;
            self.extractStylesheetSources(
                &copy.root,
                copy.stylesheets,
                copy.document_url,
                if (policy) |*known| known else null,
                context.capabilities.dialect,
                &env,
                &context.sheets,
                &sources,
                &extra_diags,
                &has_stylesheet,
                &has_inline_vss,
            ) catch return;

            var registry = buildEngineRegistry(self.allocator, &context.sheets) catch return;
            defer freeEngineRegistry(self.allocator, &registry);

            var res = vss_engine.resolveDocumentWithOptions(
                self.allocator,
                &copy.root,
                sources.active.items,
                &registry,
                &.{},
                &env,
                &context.capabilities,
                context.probeFn(),
                context.probeContext(),
                .{
                    .supports_cache = &context.supports_cache,
                    .ast_cache = &self.ast_cache,
                    .dirty_node_ids = if (!force_recompile) dirty_node_ids else null,
                    .dormant_stylesheets = sources.dormant.items,
                    .elements = context.elements(),
                    .shell = if (copy.shell) |shell| &shell.vml else null,
                    .policy = if (policy) |*known| known else null,
                },
            ) catch return;
            defer res.deinit(self.allocator);

            var diff = buildInternedStyleDiff(self.allocator, &copy.sent_styles, &res) catch return;
            defer diff.deinit(self.allocator);

            // Stage commit payload outside lock with placeholder sequence=0 (transactional!).
            var staged_commit_payload: ?[]u8 = null;
            defer if (staged_commit_payload) |p| self.allocator.free(p);
            if (diff.ops.len > 0) {
                const staged_commit = types.RenderCommit{
                    .tab_id = tab_id,
                    .sequence = 0,
                    .animation = animation,
                    .style_table = diff.style_table,
                    .ops = diff.ops,
                };
                staged_commit_payload = encodeRenderCommit(self.allocator, &staged_commit) catch return;
            }

            // Commit diff atomically under mutex if treeVersion & vssGeneration still match.
            self.mutex.lock();
            if (!self.is_shutdown and self.capabilities_version == context.capabilities_version) {
                self.mergeSupportsCacheLocked(&context.supports_cache);
            }
            if (self.is_shutdown) {
                self.mutex.unlock();
                return;
            }
            const cur_tab = self.tabs.getPtr(tab_id) orelse {
                self.mutex.unlock();
                return;
            };
            if (cur_tab.tree_version != copy.tree_version or cur_tab.vss_generation != copy.vss_generation) {
                self.mutex.unlock();
                continue;
            }

            cur_tab.page.vss_uses_empty_pseudo = res.uses_empty_pseudo;
            cur_tab.page.vss_uses_validity = res.uses_validity;
            cur_tab.page.is_vss_active = has_stylesheet or has_inline_vss;
            if (force_recompile) cur_tab.vss_generation +%= 1;

            var should_drain = false;
            for ([_][]const vss_parser.Diagnostic{ extra_diags.items, res.diagnostics }) |diagnostics| for (diagnostics) |*d| {
                const news = cur_tab.page.newsOf(self.allocator, d.message) orelse continue;
                const lvl: types.ConsoleLevel = if (d.severity == .warning) .warning else .@"error";
                if (encodeConsole(self.allocator, tab_id, lvl, news)) |p| {
                    var kept = false;
                    if (self.enqueueDeliveryLocked(.{ .kind = .console, .tab_id = tab_id, .payload = p }, &kept)) should_drain = true;
                    if (!kept) self.allocator.free(p);
                } else |_| {}
            };
            if (staged_commit_payload) |cp| {
                var can_deliver = true;
                if (self.delegate_box != null) {
                    self.pending_deliveries.ensureUnusedCapacity(self.allocator, 1) catch {
                        can_deliver = false;
                    };
                }
                if (can_deliver) {
                    if (cur_tab.page.tree.apply(self.allocator, null, diff.ops, diff.style_table)) |_| {
                        cur_tab.tree_version +%= 1;
                        const seq = cur_tab.allocateSequence();
                        std.mem.writeInt(u64, cp[12..20], seq, .little);
                        var kept = false;
                        if (self.enqueueDeliveryLocked(.{ .kind = .render_commit, .tab_id = tab_id, .payload = cp }, &kept)) {
                            should_drain = true;
                        }
                        if (kept) staged_commit_payload = null;
                    } else |_| {}
                }
            }
            if (self.enqueueHoverLocked(tab_id, cur_tab, res.uses_hover) catch false) should_drain = true;
            for (res.font_faces) |*ff| {
                if (self.enqueueFontFaceLocked(tab_id, cur_tab, ff) catch false) should_drain = true;
            }
            cur_tab.page.forgetOldFontFaces(self.allocator, res.font_faces);
            self.mutex.unlock();

            if (should_drain) self.drainDeliveriesLoop();
            return;
        }
    }

    // ========================================================================
    // Internal Locked Helpers & FIFO Delivery Loop
    // ========================================================================

    /// Says whether the page needs the pointer, if the client does not know it yet. Returns true if caller must run
    /// `drainDeliveriesLoop`.
    fn enqueueHoverLocked(self: *MockHost, tab_id: types.TabID, tab: *TabState, is_wanted: bool) Allocator.Error!bool {
        if (tab.page.is_hover_wanted == is_wanted) return false;
        // From now on, the client does not say when the pointer leaves an element.
        if (!is_wanted) tab.page.tree.forgetStates(types.InteractionStates.hover);
        const payload = try encodeHover(self.allocator, tab_id, is_wanted);
        var kept = false;
        defer if (!kept) self.allocator.free(payload);
        const should_drain = self.enqueueDeliveryLocked(.{ .kind = .hover, .tab_id = tab_id, .payload = payload }, &kept);
        if (kept or self.delegate_box == null) tab.page.is_hover_wanted = is_wanted;
        return should_drain;
    }

    /// The same after a full copy of the page, with which the client starts again.
    fn repeatHoverLocked(self: *MockHost, tab_id: types.TabID, tab: *TabState) bool {
        if (!tab.page.is_hover_wanted) return false;
        tab.page.is_hover_wanted = false;
        return self.enqueueHoverLocked(tab_id, tab, true) catch false;
    }

    /// Sends what follows from `ops`, after the tree has changed: the fonts of new and changed elements, and a message for each
    /// value that cannot be read. Sets `should_drain` if caller must run `drainDeliveriesLoop`, also if there is an error.
    fn followUpLocked(
        self: *MockHost,
        tab_id: types.TabID,
        tab: *TabState,
        ops: []const types.RenderOp,
        should_drain: *bool,
    ) Allocator.Error!void {
        self.patterns.refill();
        var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
        defer stack.deinit(self.allocator);
        var added: std.ArrayList(types.NodeID) = .empty;
        defer added.deinit(self.allocator);
        for (ops) |*op| {
            switch (op.*) {
                .set_attribute => |a| try self.checkElementLocked(tab_id, tab, a.node_id, should_drain),
                .remove_attribute => |a| try self.checkElementLocked(tab_id, tab, a.node_id, should_drain),
                .reset_document => |*document| try stack.append(self.allocator, &document.root),
                .insert_subtree => |*insert| try stack.append(self.allocator, &insert.node),
                else => {},
            }
            while (stack.pop()) |node| {
                if (node.kind == .template) continue;
                try self.checkElementLocked(tab_id, tab, node.id, should_drain);
                if (wantsFocus(node)) try added.append(self.allocator, node.id);
                var i = node.children.len;
                while (i > 0) {
                    i -= 1;
                    try stack.append(self.allocator, &node.children[i]);
                }
            }
        }
        if (!tab.page.is_loading) _ = try self.autofocusLocked(tab_id, tab, added.items, should_drain);
        for (ops) |op| switch (op) {
            .remove_node, .insert_subtree, .reset_document => return tab.page.forgetFontsOfMissingElements(self.allocator),
            else => {},
        };
    }

    fn checkElementLocked(self: *MockHost, tab_id: types.TabID, tab: *TabState, node_id: types.NodeID, should_drain: *bool) Allocator.Error!void {
        const node = tab.page.tree.nodes.getPtr(node_id) orelse return;
        if (node.kind != .element) return;
        if (std.mem.eql(u8, node.tag_name, "FontFace")) {
            const face = try tab.page.updateFont(self.allocator, node) orelse return;
            try self.sendLocked(tab_id, .font_face, encodeFontFace(self.allocator, tab_id, face), should_drain);
            return;
        }
        var messages: std.ArrayList(vss_parser.Diagnostic) = .empty;
        defer {
            for (messages.items) |*message| message.deinit(self.allocator);
            messages.deinit(self.allocator);
        }
        try tab.page.findWrongValues(self.allocator, self.elementsLocked(), node_id, node.tag_name, node.attributes, &self.patterns, &messages);
        for (messages.items) |message| {
            try self.sendLocked(tab_id, .console, encodeConsole(self.allocator, tab_id, .warning, message.message), should_drain);
        }
    }

    pub fn sendLocked(self: *MockHost, tab_id: types.TabID, kind: EventKind, encoded: Allocator.Error![]u8, should_drain: *bool) Allocator.Error!void {
        const payload = try encoded;
        var kept = false;
        if (self.enqueueDeliveryLocked(.{ .kind = kind, .tab_id = tab_id, .payload = payload }, &kept)) should_drain.* = true;
        if (!kept) self.allocator.free(payload);
    }

    /// Sends a font of a stylesheet that the client does not know yet. Returns true if caller must run `drainDeliveriesLoop`.
    fn enqueueFontFaceLocked(self: *MockHost, tab_id: types.TabID, tab: *TabState, ff: *const types.FontFacePayload) Allocator.Error!bool {
        const payload = try encodeFontFace(self.allocator, tab_id, ff);
        var kept = false;
        defer if (!kept) self.allocator.free(payload);
        if (!(try tab.page.rememberFontFace(self.allocator, ff))) return false;
        return self.enqueueDeliveryLocked(.{ .kind = .font_face, .tab_id = tab_id, .payload = payload }, &kept);
    }

    pub fn elementsLocked(self: *const MockHost) ?*const ElementRegistry {
        return if (self.dialect_registry) |r| &r.registry else null;
    }

    fn cloneEffectiveCapabilitiesLocked(self: *const MockHost) Allocator.Error!types.DialectCapabilities {
        const reg_box = self.dialect_registry orelse {
            if (self.dialect_capabilities) |*caps| {
                return cloneDialectCapabilities(self.allocator, caps);
            }
            return .{
                .dialect = try self.allocator.dupe(u8, self.dialect),
                .supported_elements = &.{},
                .supported_modifiers = &.{},
                .has_signature_probe = self.probe_box != null,
            };
        };

        const manifest = &reg_box.registry.manifest;
        const base_dialect: []const u8 = if (self.dialect_capabilities) |*caps|
            (if (caps.dialect.len > 0) caps.dialect else manifest.dialect)
        else
            manifest.dialect;
        const dialect_copy = try dupeOwnedStr(self.allocator, base_dialect);
        errdefer freeOwnedStr(self.allocator, dialect_copy);

        // Merge supported_elements (base capabilities + manifest elements, deduplicated).
        var elems_list: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (elems_list.items) |s| self.allocator.free(s);
            elems_list.deinit(self.allocator);
        }
        var elem_seen: std.StringHashMapUnmanaged(void) = .empty;
        defer elem_seen.deinit(self.allocator);

        if (self.dialect_capabilities) |*caps| {
            for (caps.supported_elements) |name| {
                if (!elem_seen.contains(name)) {
                    try elems_list.ensureUnusedCapacity(self.allocator, 1);
                    try elem_seen.ensureUnusedCapacity(self.allocator, 1);
                    const dup = try self.allocator.dupe(u8, name);
                    elems_list.appendAssumeCapacity(dup);
                    elem_seen.putAssumeCapacity(dup, {});
                }
            }
        }
        for (manifest.elements) |*el| {
            if (!elem_seen.contains(el.tag_name)) {
                try elems_list.ensureUnusedCapacity(self.allocator, 1);
                try elem_seen.ensureUnusedCapacity(self.allocator, 1);
                const dup = try self.allocator.dupe(u8, el.tag_name);
                elems_list.appendAssumeCapacity(dup);
                elem_seen.putAssumeCapacity(dup, {});
            }
        }
        const merged_elems = try elems_list.toOwnedSlice(self.allocator);
        errdefer types.freeStringSlice(self.allocator, merged_elems);

        // Merge supported_modifiers (base capabilities + manifest modifiers, deduplicated).
        var mods_list: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (mods_list.items) |s| self.allocator.free(s);
            mods_list.deinit(self.allocator);
        }
        var mod_seen: std.StringHashMapUnmanaged(void) = .empty;
        defer mod_seen.deinit(self.allocator);

        if (self.dialect_capabilities) |*caps| {
            for (caps.supported_modifiers) |name| {
                if (!mod_seen.contains(name)) {
                    try mods_list.ensureUnusedCapacity(self.allocator, 1);
                    try mod_seen.ensureUnusedCapacity(self.allocator, 1);
                    const dup = try self.allocator.dupe(u8, name);
                    mods_list.appendAssumeCapacity(dup);
                    mod_seen.putAssumeCapacity(dup, {});
                }
            }
        }
        for (manifest.modifiers) |name| {
            if (!mod_seen.contains(name)) {
                try mods_list.ensureUnusedCapacity(self.allocator, 1);
                try mod_seen.ensureUnusedCapacity(self.allocator, 1);
                const dup = try self.allocator.dupe(u8, name);
                mods_list.appendAssumeCapacity(dup);
                mod_seen.putAssumeCapacity(dup, {});
            }
        }
        const merged_mods = try mods_list.toOwnedSlice(self.allocator);

        const has_probe = (if (self.dialect_capabilities) |*caps| caps.has_signature_probe else false) or
            (self.probe_box != null);

        return .{
            .dialect = dialect_copy,
            .supported_elements = merged_elems,
            .supported_modifiers = merged_mods,
            .has_signature_probe = has_probe,
        };
    }

    fn snapshotStylesheetsLocked(self: *const MockHost) Allocator.Error!StylesheetSnapshot {
        var snap = StylesheetSnapshot{ .is_offline = self.is_simulated_offline };
        errdefer snap.deinit(self.allocator);

        {
            var it = self.static_stylesheets.iterator();
            while (it.next()) |e| {
                const k = try dupeOwnedStr(self.allocator, e.key_ptr.*);
                errdefer freeOwnedStr(self.allocator, k);
                var v = try e.value_ptr.clone(self.allocator);
                errdefer v.deinit(self.allocator);
                try snap.static_sheets.put(self.allocator, k, v);
            }
        }
        {
            var it = self.offline_cached_stylesheets.iterator();
            while (it.next()) |e| {
                const k = try dupeOwnedStr(self.allocator, e.key_ptr.*);
                errdefer freeOwnedStr(self.allocator, k);
                var v = try e.value_ptr.clone(self.allocator);
                errdefer v.deinit(self.allocator);
                try snap.offline_sheets.put(self.allocator, k, v);
            }
        }
        {
            var it = self.failing_stylesheets.iterator();
            while (it.next()) |e| {
                const k = try dupeOwnedStr(self.allocator, e.key_ptr.*);
                errdefer freeOwnedStr(self.allocator, k);
                var v = try e.value_ptr.clone(self.allocator);
                errdefer v.deinit(self.allocator);
                try snap.failing_sheets.put(self.allocator, k, v);
            }
        }
        return snap;
    }

    fn cloneSupportsCacheLocked(self: *const MockHost) Allocator.Error!vss_engine.SupportsCache {
        var cloned = vss_engine.SupportsCache.init();
        errdefer cloned.deinit(self.allocator);
        var it = self.supports_cache.entries.iterator();
        while (it.next()) |e| {
            const k = try self.allocator.dupe(u8, e.key_ptr.*);
            errdefer self.allocator.free(k);
            try cloned.entries.put(self.allocator, k, e.value_ptr.*);
        }
        return cloned;
    }

    fn mergeSupportsCacheLocked(self: *MockHost, local: *const vss_engine.SupportsCache) void {
        var it = local.entries.iterator();
        while (it.next()) |e| {
            if (!self.supports_cache.entries.contains(e.key_ptr.*)) {
                const k = self.allocator.dupe(u8, e.key_ptr.*) catch return;
                self.supports_cache.entries.put(self.allocator, k, e.value_ptr.*) catch {
                    self.allocator.free(k);
                    return;
                };
            }
        }
    }

    /// Must be called with `self.mutex` held. Sets `kept.* = true` if ownership of `event.payload`
    /// was transferred into `pending_deliveries`; returns `true` if caller must run `drainDeliveriesLoop`.
    fn enqueueDeliveryLocked(self: *MockHost, event: DeliveryEvent, kept: *bool) bool {
        kept.* = false;
        if (self.delegate_box == null) return false;
        self.pending_deliveries.enqueue(self.allocator, event) catch return false;
        kept.* = true;
        if (!self.is_delivering) {
            self.is_delivering = true;
            return true;
        }
        return false;
    }

    pub fn drainDeliveriesLoop(self: *MockHost) void {
        const my_tid = std.Thread.getCurrentId();
        while (true) {
            self.mutex.lock();
            self.delivering_thread_id = my_tid;
            const maybe_event = self.pending_deliveries.dequeue(self.allocator);
            if (maybe_event == null) {
                self.delivering_thread_id = null;
                self.is_delivering = false;
                self.mutex.unlock();
                return;
            }
            const event = maybe_event.?;
            const dbox = self.delegate_box;
            if (dbox) |b| b.retain();
            self.mutex.unlock();

            defer {
                event.deinit(self.allocator);
                if (dbox) |b| b.release(self.allocator);
            }

            if (dbox) |box| {
                const tid: types.TabID = event.tab_id orelse 0;
                switch (box.payload) {
                    .zig => |f| f(box.ctx, event.kind, tid, event.payload),
                    .c => |f| f(box.ctx, @intFromEnum(event.kind), tid, CBytes.fromSlice(event.payload)),
                }
            }
        }
    }
};

// ============================================================================
// Pure Utility & Wire Encoding Helpers
// ============================================================================

fn makeEventBox(allocator: Allocator, cb: EventCallback) Allocator.Error!?*EventBox {
    return switch (cb) {
        .none => null,
        .zig => |z| try EventBox.create(allocator, .{ .zig = z.func }, z.ctx, z.destroy_ctx),
        .c => |c| try EventBox.create(allocator, .{ .c = c.func }, c.ctx, c.destroy_ctx),
    };
}

fn dupeOwnedStr(allocator: Allocator, s: []const u8) Allocator.Error![]u8 {
    if (s.len == 0) return "";
    return allocator.dupe(u8, s);
}

fn freeOwnedStr(allocator: Allocator, s: []const u8) void {
    if (s.len > 0) allocator.free(s);
}

fn putOwnedStrMap(
    allocator: Allocator,
    map: *std.StringHashMapUnmanaged([]u8),
    key: []u8,
    value: []u8,
) Allocator.Error!void {
    const gop = try map.getOrPut(allocator, key);
    if (gop.found_existing) {
        freeOwnedStr(allocator, key);
        freeOwnedStr(allocator, gop.value_ptr.*);
    }
    gop.value_ptr.* = value;
}

fn freeOwnedStrMap(allocator: Allocator, map: *std.StringHashMapUnmanaged([]u8)) void {
    var it = map.iterator();
    while (it.next()) |e| {
        freeOwnedStr(allocator, e.key_ptr.*);
        freeOwnedStr(allocator, e.value_ptr.*);
    }
    map.deinit(allocator);
}

fn freeStringMap(comptime V: type, allocator: Allocator, map: *std.StringHashMapUnmanaged(V)) void {
    var it = map.iterator();
    while (it.next()) |e| {
        freeOwnedStr(allocator, e.key_ptr.*);
        e.value_ptr.deinit(allocator);
    }
    map.deinit(allocator);
}

fn cloneDialectCapabilities(allocator: Allocator, caps: *const types.DialectCapabilities) Allocator.Error!types.DialectCapabilities {
    const dialect = try dupeOwnedStr(allocator, caps.dialect);
    errdefer freeOwnedStr(allocator, dialect);
    const elems = try types.dupeStringSlice(allocator, caps.supported_elements);
    errdefer types.freeStringSlice(allocator, elems);
    const mods = try types.dupeStringSlice(allocator, caps.supported_modifiers);
    return .{
        .dialect = dialect,
        .supported_elements = elems,
        .supported_modifiers = mods,
        .has_signature_probe = caps.has_signature_probe,
    };
}

fn clientProfileEql(a: *const types.ClientProfile, b: *const types.ClientProfile) bool {
    if (!std.mem.eql(u8, a.dialect, b.dialect)) return false;
    if (!std.mem.eql(u8, a.media_type, b.media_type)) return false;
    if (a.params.len != b.params.len) return false;
    for (a.params, b.params) |ka, kb| {
        if (!std.mem.eql(u8, ka.key, kb.key) or !std.mem.eql(u8, ka.value, kb.value)) return false;
    }
    return true;
}

/// Media queries read the color scheme and all other settings from the profile.
fn mediaEnvironment(
    allocator: Allocator,
    viewport: ?types.ViewportMetrics,
    prof: *const types.ClientProfile,
) Allocator.Error!vss_engine.MediaEnvironment {
    var env = vss_engine.MediaEnvironment{ .color_scheme = .system, .profile = try prof.clone(allocator) };
    if (viewport) |v| {
        env.viewport_width = v.width;
        env.viewport_height = v.height;
        env.scale_factor = v.scale_factor;
    }
    return env;
}

fn viewportEql(a: types.ViewportMetrics, b: types.ViewportMetrics) bool {
    return types.floatBitEql(a.width, b.width) and
        types.floatBitEql(a.height, b.height) and
        types.floatBitEql(a.scale_factor, b.scale_factor) and
        types.floatBitEql(a.refresh_rate_hz, b.refresh_rate_hz);
}

fn optViewportEql(a: ?types.ViewportMetrics, b: ?types.ViewportMetrics) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return viewportEql(a.?, b.?);
}

fn preservedModalHint(hint: types.PresentationHint) types.PresentationHint {
    return switch (hint) {
        .sheet, .full_screen_cover => hint,
        else => .none,
    };
}

pub fn candidateRouteKeys(allocator: Allocator, url: []const u8) Allocator.Error!std.ArrayList([]u8) {
    var keys: std.ArrayList([]u8) = .empty;
    errdefer freeCandidateKeys(allocator, &keys);

    try keys.ensureUnusedCapacity(allocator, 4);
    keys.appendAssumeCapacity(try dupeOwnedStr(allocator, url));
    const asked_for = requests.withoutFragment(url);
    if (asked_for.len < url.len) keys.appendAssumeCapacity(try dupeOwnedStr(allocator, asked_for));

    const path: []const u8 = extractUrlPath(url);
    if (!std.mem.eql(u8, path, url)) {
        keys.appendAssumeCapacity(try dupeOwnedStr(allocator, path));
    }
    if (path.len > 1 and path[path.len - 1] == '/') {
        const trimmed_path = path[0 .. path.len - 1];
        var dup = false;
        for (keys.items) |k| {
            if (std.mem.eql(u8, k, trimmed_path)) {
                dup = true;
                break;
            }
        }
        if (!dup) {
            keys.appendAssumeCapacity(try dupeOwnedStr(allocator, trimmed_path));
        }
    }
    return keys;
}

fn freeCandidateKeys(allocator: Allocator, keys: *std.ArrayList([]u8)) void {
    for (keys.items) |k| freeOwnedStr(allocator, k);
    keys.deinit(allocator);
}

fn extractUrlPath(url: []const u8) []const u8 {
    // Strip query & fragment first for path extraction.
    const no_qf = blk: {
        var end = url.len;
        if (std.mem.indexOfScalar(u8, url, '#')) |h| end = @min(end, h);
        if (std.mem.indexOfScalar(u8, url, '?')) |q| end = @min(end, q);
        break :blk url[0..end];
    };
    if (std.mem.indexOf(u8, no_qf, "://")) |sep| {
        const after_scheme = sep + 3;
        if (std.mem.indexOfScalarPos(u8, no_qf, after_scheme, '/')) |slash| {
            return no_qf[slash..];
        }
        return "/";
    }
    return if (no_qf.len == 0) "/" else no_qf;
}

fn parseErrorMessage(err: vml_parser.ParseError) []const u8 {
    return switch (err) {
        error.EmptyDocument => "Empty VML document",
        error.MalformedVML => "Malformed VML document",
        error.SecurityViolation => "VML security violation: DTD/ENTITY declarations are forbidden",
        error.DuplicateNodeID => "Duplicate node ID in VML document",
        error.DepthLimitExceeded => "VML nesting depth limit exceeded",
        error.NodeLimitExceeded => "VML node count limit exceeded",
        error.OutOfMemory => "Out of memory parsing VML document",
    };
}

/// Puts the control states that attributes have changed into the encoded commit and its copy. If memory
/// runs out, both stay as they are, and the next attribute of the same control sends its state.
fn addControlStates(
    allocator: Allocator,
    tree: *MutableTree,
    commit: *const types.RenderCommit,
    scrolls: []const types.RenderOp,
    payload: *[]u8,
    copy: *?[]u8,
) Allocator.Error!void {
    if (try tree.encodeWithControlStates(allocator, commit, scrolls)) |full| {
        errdefer allocator.free(full);
        if (copy.*) |old| {
            copy.* = try allocator.dupe(u8, full);
            allocator.free(old);
        }
        allocator.free(payload.*);
        payload.* = full;
    }
    tree.forgetSentControlStates(allocator);
}

/// The node of an operation that sets or removes an attribute.
fn attributeNodeID(op: types.RenderOp) ?types.NodeID {
    return switch (op) {
        .set_attribute => |a| a.node_id,
        .remove_attribute => |a| a.node_id,
        else => null,
    };
}

fn encodeRenderCommit(allocator: Allocator, commit: *const types.RenderCommit) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeRenderCommit(commit);
    return enc.toOwnedSlice();
}

fn encodeNavEvent(allocator: Allocator, ev: *const types.NavigationEvent) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeNavigationEvent(ev);
    return enc.toOwnedSlice();
}

pub fn encodeNavigationStarted(allocator: Allocator, started: *const types.NavigationStarted) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeNavigationStarted(started);
    return enc.toOwnedSlice();
}

pub fn encodeNavigationAborted(allocator: Allocator, aborted: *const types.NavigationAborted) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeNavigationAborted(aborted);
    return enc.toOwnedSlice();
}

fn encodeNavFailure(allocator: Allocator, fail: *const types.NavigationFailure) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeNavigationFailure(fail);
    return enc.toOwnedSlice();
}

pub fn encodeInvalidControls(allocator: Allocator, invalid: *const types.InvalidControls) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeInvalidControls(invalid);
    return enc.toOwnedSlice();
}

pub fn encodeDismiss(allocator: Allocator, dismiss: *const types.Dismiss) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeDismiss(dismiss);
    return enc.toOwnedSlice();
}

pub fn encodeCall(allocator: Allocator, call: *const types.Call) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeCall(call);
    return enc.toOwnedSlice();
}

pub fn encodeDialogRequest(allocator: Allocator, dialog: *const types.DialogRequest) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeDialogRequest(dialog);
    return enc.toOwnedSlice();
}

/// What a dynamic route returns
pub fn encodeRouteResponse(allocator: Allocator, response: *const types.RouteResponse) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeRouteResponse(response);
    return enc.toOwnedSlice();
}

/// Returns null if a test has answered with something else.
fn readRouteResponse(allocator: Allocator, bytes: []const u8) Allocator.Error!?types.RouteResponse {
    var dec = wire.Decoder.init(bytes);
    var response = dec.readRouteResponse(allocator) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    dec.expectEnd() catch {
        response.deinit(allocator);
        return null;
    };
    return response;
}

const AddressRelation = enum {
    another,
    /// The page has exactly this address, without a fragment.
    same,
    /// The page has exactly this address, with a fragment.
    same_place,
    /// Only the fragment is another one.
    same_page,
};

/// `node` is one of the tree or of a message.
fn wantsFocus(node: anytype) bool {
    return vml_parser.readBool("autofocus", node.getAttribute("autofocus"));
}

/// Whether the address only counts from a page
pub fn isRelative(url: []const u8) bool {
    const end = std.mem.indexOfAny(u8, url, ":/?#") orelse return true;
    return url[end] != ':';
}

/// How an address on a page differs from the one of the page (HTML, "navigate", steps 14 and 16)
pub fn compareAddresses(arena: Allocator, url: []const u8, page_url: []const u8) Allocator.Error!AddressRelation {
    const here = try addresses.resolveOnPage(arena, page_url, page_url) orelse return .another;
    const target = try addresses.resolveOnPage(arena, url, page_url) orelse return .another;
    const old, const new = .{ try here.write(arena), try target.write(arena) };
    if (std.mem.eql(u8, old, new)) return if (target.fragment == null) .same else .same_place;
    if (target.fragment == null) return .another;
    return if (std.mem.eql(u8, requests.withoutFragment(old), requests.withoutFragment(new))) .same_page else .another;
}

/// The site of a page, such as `https://app.example`, or an empty text if only its path is known. The caller owns the result.
pub fn originOf(allocator: Allocator, url: []const u8) Allocator.Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const page = try addresses.resolve(arena.allocator(), url, "") orelse return allocator.dupe(u8, "");
    const host = page.host orelse return allocator.dupe(u8, "");
    if (page.port) |port| return std.fmt.allocPrint(allocator, "{s}://{s}:{d}", .{ page.scheme, host, port });
    return std.fmt.allocPrint(allocator, "{s}://{s}", .{ page.scheme, host });
}

fn encodeOpenURL(allocator: Allocator, open: *const types.OpenURL) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeOpenURL(open);
    return enc.toOwnedSlice();
}

fn encodeCancellation(allocator: Allocator, tab_id: types.TabID, request: PendingRequest) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeRequestCancelled(&.{ .tab_id = tab_id, .kind = request.kind, .id = request.id });
    return enc.toOwnedSlice();
}

fn appendMessage(
    allocator: Allocator,
    messages: *std.ArrayList(DeliveryEvent),
    kind: EventKind,
    tab_id: types.TabID,
    encoded: Allocator.Error![]u8,
) Allocator.Error!void {
    const payload = try encoded;
    errdefer allocator.free(payload);
    try messages.append(allocator, .{ .kind = kind, .tab_id = tab_id, .payload = payload });
}

fn encodeActivated(allocator: Allocator, tab_id: types.TabID, node_id: types.NodeID) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeActivated(&.{ .tab_id = tab_id, .node_id = node_id });
    return enc.toOwnedSlice();
}

fn encodeRefreshed(allocator: Allocator, tab_id: types.TabID, node_id: types.NodeID, has_waited: bool) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeRefreshed(&.{ .tab_id = tab_id, .node_id = node_id, .has_waited = has_waited });
    return enc.toOwnedSlice();
}

pub fn encodeBeforeUnload(allocator: Allocator, can_ask: *const types.BeforeUnload) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeBeforeUnload(can_ask);
    return enc.toOwnedSlice();
}

pub fn encodeFileOffer(allocator: Allocator, offer: *const types.FileOffer) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeFileOffer(offer);
    return enc.toOwnedSlice();
}

pub fn encodeResourceEvent(allocator: Allocator, event: *const types.ResourceEvent) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeResourceEvent(event);
    return enc.toOwnedSlice();
}

pub fn encodeFileProgress(allocator: Allocator, progress: *const types.FileProgress) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeFileProgress(progress);
    return enc.toOwnedSlice();
}

fn encodeTabDestroyed(allocator: Allocator, tab_id: types.TabID) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeTabDestroyed(&.{ .tab_id = tab_id });
    return enc.toOwnedSlice();
}

fn encodeHover(allocator: Allocator, tab_id: types.TabID, is_wanted: bool) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeHover(&.{ .tab_id = tab_id, .is_wanted = is_wanted });
    return enc.toOwnedSlice();
}

/// A message of the engine for the console, without the user names and passwords of addresses (client-spec 5.3)
pub fn encodeConsole(allocator: Allocator, tab_id: types.TabID, level: types.ConsoleLevel, message: []const u8) Allocator.Error![]u8 {
    const hidden = try addresses.hideUserInfo(allocator, message);
    defer if (hidden) |text| allocator.free(text);
    return encodeConsoleAsWritten(allocator, tab_id, level, hidden orelse message);
}

fn encodeConsoleAsWritten(allocator: Allocator, tab_id: types.TabID, level: types.ConsoleLevel, message: []const u8) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    try enc.writeU64(tab_id);
    try enc.writeU8(@intFromEnum(level));
    try enc.writeStr(message);
    return enc.toOwnedSlice();
}

fn encodeFontFace(allocator: Allocator, tab_id: types.TabID, ff: *const types.FontFacePayload) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();
    var face = ff.*;
    face.tab_id = tab_id;
    try enc.writeFontFacePayload(&face);
    return enc.toOwnedSlice();
}

/// Gives a `<FontFace>` its full address, or none if what the page has written is not valid.
fn resolveFontAddress(allocator: Allocator, ff: *types.FontFacePayload, page_url: []const u8) Allocator.Error!void {
    const written = ff.src_url orelse return;
    ff.src_url = try addresses.resolveFont(allocator, written, page_url);
    allocator.free(written);
}

fn hashOfFontFace(ff: *const types.FontFacePayload) u64 {
    var hash = std.hash.Wyhash.init(0);
    std.hash.autoHashStrat(&hash, .{ ff.family, ff.src_url, ff.weight, ff.style, ff.display }, .Deep);
    return hash.final();
}

fn countSubtreeNodesIter(allocator: Allocator, root: *const types.SubtreeNode) Allocator.Error!u64 {
    var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, root);
    var count: u64 = 0;
    while (stack.items.len > 0) {
        const cur = stack.pop().?;
        count += 1;
        for (cur.children) |*c| try stack.append(allocator, c);
    }
    return count;
}

fn reserveNodeIDRange(next_node_id: *types.NodeID, count: u64) types.NodeID {
    if (next_node_id.* == 0) next_node_id.* = 1;
    const sum = @addWithOverflow(next_node_id.*, count);
    if (sum[1] != 0 or sum[0] == 0) {
        const base: types.NodeID = 1;
        const wrapped = @addWithOverflow(base, count);
        next_node_id.* = if (wrapped[1] != 0 or wrapped[0] == 0) 1 else wrapped[0];
        return base;
    } else {
        const base = next_node_id.*;
        next_node_id.* = sum[0];
        return base;
    }
}

fn advanceNextNodeID(next_node_id: *types.NodeID, scan: NodeIDScan) void {
    if (scan.max_finite_id) |max_finite| {
        const candidate = max_finite +% 1;
        if (candidate > next_node_id.*) {
            next_node_id.* = candidate;
        }
    }
    if (scan.saw_max_value and (next_node_id.* == 0 or next_node_id.* == std.math.maxInt(u64))) {
        next_node_id.* = 1;
    }
    if (next_node_id.* == 0) {
        next_node_id.* = 1;
    }
}

fn scanNodeIDs(allocator: Allocator, ops: []const types.RenderOp) Allocator.Error!NodeIDScan {
    var scan = NodeIDScan{};
    var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
    defer stack.deinit(allocator);
    var seen: std.AutoHashMapUnmanaged(types.NodeID, void) = .empty;
    defer seen.deinit(allocator);

    for (ops) |*op| {
        stack.clearRetainingCapacity();
        seen.clearRetainingCapacity();
        switch (op.*) {
            .reset_document => |*document| try stack.append(allocator, &document.root),
            .insert_subtree => |*ins| try stack.append(allocator, &ins.node),
            else => continue,
        }
        var op_scan = NodeIDScan{};
        var has_dup = false;
        while (stack.items.len > 0) {
            const node = stack.pop().?;
            const gop = try seen.getOrPut(allocator, node.id);
            if (gop.found_existing) {
                has_dup = true;
                break;
            }
            if (node.id == std.math.maxInt(u64)) {
                op_scan.saw_max_value = true;
            } else if (op_scan.max_finite_id) |cur| {
                if (node.id > cur) op_scan.max_finite_id = node.id;
            } else {
                op_scan.max_finite_id = node.id;
            }
            for (node.children) |*c| try stack.append(allocator, c);
        }
        if (!has_dup) {
            if (op_scan.saw_max_value) scan.saw_max_value = true;
            if (op_scan.max_finite_id) |cand| {
                if (scan.max_finite_id) |cur| {
                    if (cand > cur) scan.max_finite_id = cand;
                } else {
                    scan.max_finite_id = cand;
                }
            }
        }
    }
    return scan;
}

/// Remaps 1-based relative IDs in `root` to `base_id + (id - 1)` iteratively in place.
fn remapNodeIDsInPlace(allocator: Allocator, root: *types.SubtreeNode, base_id: types.NodeID) Allocator.Error!void {
    if (base_id == 1) return;
    var stack: std.ArrayList(*types.SubtreeNode) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, root);
    while (stack.items.len > 0) {
        const node = stack.pop().?;
        const rel = if (node.id > 0) node.id - 1 else 0;
        node.id = base_id +% rel;
        for (node.children) |*c| try stack.append(allocator, c);
    }
}

fn extractTitle(allocator: Allocator, root: *const types.SubtreeNode) Allocator.Error!?[]u8 {
    var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, root);

    while (stack.items.len > 0) {
        const node = stack.pop().?;
        if (node.kind == .template) continue;
        if (node.kind == .element) {
            if (node.getAttribute("navigationTitle")) |nt| {
                if (nt.len > 0) return try allocator.dupe(u8, nt);
            }
            if (std.mem.eql(u8, node.tag_name, "title")) {
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(allocator);
                for (node.children) |c| {
                    if (c.kind == .text) try buf.appendSlice(allocator, c.text_value);
                }
                const trimmed = std.mem.trim(u8, buf.items, " \t\r\n");
                if (trimmed.len > 0) return try allocator.dupe(u8, trimmed);
            }
        }
        var i = node.children.len;
        while (i > 0) {
            i -= 1;
            try stack.append(allocator, &node.children[i]);
        }
    }
    return null;
}

fn opsRequireVSSRecompute(ops: []const types.RenderOp) bool {
    for (ops) |op| {
        switch (op) {
            .reset_document,
            .insert_subtree,
            .remove_node,
            .set_attribute,
            .remove_attribute,
            .set_text,
            .set_control_state,
            .set_focus,
            .set_interaction_states,
            => return true,
            .scroll_to, .scroll_into_view, .set_resolved_styles, .set_interned_styles, .set_prepared_modifiers => {},
        }
    }
    return false;
}

/// With one of these, a control can belong to another form.
fn canMoveControls(attribute: []const u8) bool {
    return std.mem.eql(u8, attribute, "id") or std.mem.eql(u8, attribute, "form");
}

fn opsSubtreesContainStylesheetElement(allocator: Allocator, ops: []const types.RenderOp) Allocator.Error!bool {
    var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
    defer stack.deinit(allocator);
    var seen: std.AutoHashMapUnmanaged(types.NodeID, void) = .empty;
    defer seen.deinit(allocator);

    for (ops) |*op| {
        stack.clearRetainingCapacity();
        seen.clearRetainingCapacity();
        switch (op.*) {
            .reset_document => |*document| try stack.append(allocator, &document.root),
            .insert_subtree => |*ins| try stack.append(allocator, &ins.node),
            else => continue,
        }
        while (stack.items.len > 0) {
            const cur = stack.pop().?;
            const gop = try seen.getOrPut(allocator, cur.id);
            if (gop.found_existing) break;
            if (cur.kind == .element and
                (std.mem.eql(u8, cur.tag_name, "style") or std.mem.eql(u8, cur.tag_name, "link")))
            {
                return true;
            }
            for (cur.children) |*c| try stack.append(allocator, c);
        }
    }
    return false;
}

fn opsMutateExistingStylesheetNode(ops: []const types.RenderOp, tree: *const MutableTree) bool {
    for (ops) |op| {
        const target_id: ?types.NodeID = switch (op) {
            .insert_subtree => |ins| ins.parent_id,
            .remove_node => |id| id,
            .set_attribute => |a| a.node_id,
            .remove_attribute => |a| a.node_id,
            .set_text => |t| t.node_id,
            else => null,
        };
        if (target_id) |id| {
            if (isStylesheetMutableNode(id, tree)) return true;
        }
    }
    return false;
}

fn isStylesheetMutableNode(id: types.NodeID, tree: *const MutableTree) bool {
    const node = tree.nodes.get(id) orelse return false;
    if (node.kind == .element) {
        return std.mem.eql(u8, node.tag_name, "style") or std.mem.eql(u8, node.tag_name, "link");
    }
    if (node.kind == .text) {
        if (node.parent_id) |pid| {
            if (tree.nodes.get(pid)) |parent| {
                return parent.kind == .element and std.mem.eql(u8, parent.tag_name, "style");
            }
        }
    }
    return false;
}

fn opsIntroduceInlineVSS(allocator: Allocator, ops: []const types.RenderOp) Allocator.Error!bool {
    var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
    defer stack.deinit(allocator);
    var seen: std.AutoHashMapUnmanaged(types.NodeID, void) = .empty;
    defer seen.deinit(allocator);

    for (ops) |*op| {
        switch (op.*) {
            .set_attribute => |a| {
                if (std.mem.eql(u8, a.name, "style")) {
                    return true;
                }
            },
            .reset_document => |*document| {
                stack.clearRetainingCapacity();
                seen.clearRetainingCapacity();
                try stack.append(allocator, &document.root);
                while (stack.items.len > 0) {
                    const cur = stack.pop().?;
                    const gop = try seen.getOrPut(allocator, cur.id);
                    if (gop.found_existing) break;
                    if (cur.kind == .template) continue;
                    if (cur.kind == .element) {
                        if (cur.getAttribute("style") != null) return true;
                    }
                    for (cur.children) |*c| try stack.append(allocator, c);
                }
            },
            .insert_subtree => |*ins| {
                stack.clearRetainingCapacity();
                seen.clearRetainingCapacity();
                try stack.append(allocator, &ins.node);
                while (stack.items.len > 0) {
                    const cur = stack.pop().?;
                    const gop = try seen.getOrPut(allocator, cur.id);
                    if (gop.found_existing) break;
                    if (cur.kind == .template) continue;
                    if (cur.kind == .element) {
                        if (cur.getAttribute("style") != null) return true;
                    }
                    for (cur.children) |*c| try stack.append(allocator, c);
                }
            },
            else => {},
        }
    }
    return false;
}

fn buildEngineRegistry(
    allocator: Allocator,
    snap: *const StylesheetSnapshot,
) Allocator.Error!std.StringHashMapUnmanaged(vss_engine.StylesheetSource) {
    var reg: std.StringHashMapUnmanaged(vss_engine.StylesheetSource) = .empty;
    errdefer freeEngineRegistry(allocator, &reg);

    if (snap.is_offline) {
        var it = snap.offline_sheets.iterator();
        while (it.next()) |e| {
            try putEngineRegistryEntry(allocator, &reg, e.key_ptr.*, e.value_ptr);
        }
    } else {
        // Offline-cached entries first so online entries override them.
        var oit = snap.offline_sheets.iterator();
        while (oit.next()) |e| {
            if (!snap.failing_sheets.contains(e.key_ptr.*)) {
                try putEngineRegistryEntry(allocator, &reg, e.key_ptr.*, e.value_ptr);
            }
        }
        var sit = snap.static_sheets.iterator();
        while (sit.next()) |e| {
            if (!snap.failing_sheets.contains(e.key_ptr.*)) {
                try putEngineRegistryEntry(allocator, &reg, e.key_ptr.*, e.value_ptr);
            }
        }
    }
    return reg;
}

fn putEngineRegistryEntry(
    allocator: Allocator,
    reg: *std.StringHashMapUnmanaged(vss_engine.StylesheetSource),
    key: []const u8,
    sheet: *const RegisteredStylesheet,
) Allocator.Error!void {
    const k_dup = try dupeOwnedStr(allocator, key);
    errdefer freeOwnedStr(allocator, k_dup);
    const u_dup = try dupeOwnedStr(allocator, key);
    errdefer freeOwnedStr(allocator, u_dup);
    const ct_dup = try dupeOwnedStr(allocator, sheet.content_type);
    errdefer freeOwnedStr(allocator, ct_dup);
    const b_dup = try dupeOwnedStr(allocator, sheet.body);
    errdefer freeOwnedStr(allocator, b_dup);

    const gop = try reg.getOrPut(allocator, k_dup);
    if (gop.found_existing) {
        freeOwnedStr(allocator, k_dup);
        gop.value_ptr.deinit(allocator);
    }
    gop.value_ptr.* = .{
        .url = u_dup,
        .content_type = ct_dup,
        .body = b_dup,
    };
}

fn freeEngineRegistry(allocator: Allocator, reg: *std.StringHashMapUnmanaged(vss_engine.StylesheetSource)) void {
    var it = reg.iterator();
    while (it.next()) |e| {
        freeOwnedStr(allocator, e.key_ptr.*);
        e.value_ptr.deinit(allocator);
    }
    reg.deinit(allocator);
}

fn attachResolvedStylesIteratively(
    allocator: Allocator,
    root: *types.SubtreeNode,
    res: *const vss_engine.ResolveResult,
) Allocator.Error!void {
    var stack: std.ArrayList(*types.SubtreeNode) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, root);

    while (stack.items.len > 0) {
        const node = stack.pop().?;
        if (res.node_style_indices.get(node.id)) |indices| {
            var stmts: []const []const u8 = &.{};
            if (indices.len > 0) {
                const buf = try allocator.alloc([]const u8, indices.len);
                var built: usize = 0;
                errdefer {
                    for (buf[0..built]) |s| allocator.free(s);
                    allocator.free(buf);
                }
                for (indices) |idx| {
                    if (idx < res.style_table.len) {
                        buf[built] = try allocator.dupe(u8, res.style_table[idx]);
                        built += 1;
                    }
                }
                if (built == indices.len) {
                    stmts = buf;
                } else {
                    const shrunk = try allocator.alloc([]const u8, built);
                    @memcpy(shrunk, buf[0..built]);
                    allocator.free(buf);
                    stmts = shrunk;
                }
            }
            if (node.resolved_style_statements) |old| types.freeStringSlice(allocator, old);
            node.resolved_style_statements = stmts;
        }
        node.prepared_modifiers = res.prepared_modifiers.get(node.id) orelse 0;
        for (node.children) |*c| try stack.append(allocator, c);
    }
}

const InternedStyleDiff = struct {
    style_table: []const []const u8 = &.{},
    ops: []types.RenderOp = &.{},

    fn deinit(self: *InternedStyleDiff, allocator: Allocator) void {
        types.freeStringSlice(allocator, self.style_table);
        for (self.ops) |*op| op.deinit(allocator);
        if (self.ops.len > 0) allocator.free(self.ops);
        self.style_table = &.{};
        self.ops = &.{};
    }
};

fn buildInternedStyleDiff(
    allocator: Allocator,
    previous: *const std.AutoHashMapUnmanaged(types.NodeID, SentStyles),
    current: *const vss_engine.ResolveResult,
) Allocator.Error!InternedStyleDiff {
    // Collect candidate node IDs (sorted ascending for deterministic output).
    // When `current.is_partial_dirty_result` is true, only nodes evaluated in the dirty
    // cascade are compared; untouched nodes keep their previous styles intact!
    var id_set: std.AutoHashMapUnmanaged(types.NodeID, void) = .empty;
    defer id_set.deinit(allocator);
    if (!current.is_partial_dirty_result) {
        var pit = previous.keyIterator();
        while (pit.next()) |k| try id_set.put(allocator, k.*, {});
    }
    {
        var cit = current.node_style_indices.keyIterator();
        while (cit.next()) |k| try id_set.put(allocator, k.*, {});
    }

    const sorted_ids = try allocator.alloc(types.NodeID, id_set.count());
    defer allocator.free(sorted_ids);
    {
        var idx: usize = 0;
        var it = id_set.keyIterator();
        while (it.next()) |k| : (idx += 1) sorted_ids[idx] = k.*;
        std.mem.sort(types.NodeID, sorted_ids, {}, struct {
            fn lt(_: void, a: types.NodeID, b: types.NodeID) bool {
                return a < b;
            }
        }.lt);
    }

    var diff_table: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (diff_table.items) |s| allocator.free(s);
        diff_table.deinit(allocator);
    }
    var table_lookup: std.StringHashMapUnmanaged(u32) = .empty;
    defer table_lookup.deinit(allocator);

    var ops: std.ArrayList(types.RenderOp) = .empty;
    errdefer {
        for (ops.items) |*o| o.deinit(allocator);
        ops.deinit(allocator);
    }

    var cur_stmts: std.ArrayList([]const u8) = .empty;
    defer cur_stmts.deinit(allocator);

    for (sorted_ids) |nid| {
        const prev = previous.get(nid) orelse SentStyles{};
        const prev_slice: []const []const u8 = prev.statements orelse &.{};
        const prepared_modifiers = current.prepared_modifiers.get(nid) orelse 0;
        if (prepared_modifiers != prev.prepared_modifiers) {
            try ops.append(allocator, .{ .set_prepared_modifiers = .{ .node_id = nid, .prepared_modifiers = prepared_modifiers } });
        }

        cur_stmts.clearRetainingCapacity();
        const cur_indices = current.node_style_indices.get(nid);
        if (cur_indices) |indices| {
            for (indices) |idx| {
                if (idx < current.style_table.len) {
                    try cur_stmts.append(allocator, current.style_table[idx]);
                }
            }
        }

        // Skip unchanged nodes (and nodes that were unstyled and remain unstyled).
        if (cur_indices == null and prev_slice.len == 0) continue;
        if (types.stringSliceEql(prev_slice, cur_stmts.items)) {
            if (prev.statements != null or cur_stmts.items.len == 0) continue;
        }

        const out_indices: []u32 = if (cur_stmts.items.len == 0)
            &.{}
        else
            try allocator.alloc(u32, cur_stmts.items.len);
        errdefer if (cur_stmts.items.len > 0) allocator.free(out_indices);

        for (cur_stmts.items, 0..) |stmt, i| {
            if (table_lookup.get(stmt)) |existing_idx| {
                out_indices[i] = existing_idx;
            } else {
                // Pre-reserve BOTH containers BEFORE duping `owned_stmt` so no OOM double-free is possible.
                try diff_table.ensureUnusedCapacity(allocator, 1);
                try table_lookup.ensureUnusedCapacity(allocator, 1);
                const owned_stmt = try allocator.dupe(u8, stmt);
                const new_idx: u32 = @intCast(diff_table.items.len);
                diff_table.appendAssumeCapacity(owned_stmt);
                table_lookup.putAssumeCapacity(owned_stmt, new_idx);
                out_indices[i] = new_idx;
            }
        }

        try ops.append(allocator, .{ .set_interned_styles = .{
            .node_id = nid,
            .indices = out_indices,
        } });
    }

    const owned_table = try diff_table.toOwnedSlice(allocator);
    errdefer types.freeStringSlice(allocator, owned_table);
    const owned_ops = try ops.toOwnedSlice(allocator);
    return .{
        .style_table = owned_table,
        .ops = owned_ops,
    };
}

fn freeStyleSnapshot(allocator: Allocator, map: *std.AutoHashMapUnmanaged(types.NodeID, SentStyles)) void {
    var it = map.valueIterator();
    while (it.next()) |styles| {
        if (styles.statements) |s| types.freeStringSlice(allocator, s);
    }
    map.deinit(allocator);
}

// ============================================================================
// Unit & Concurrency Tests
// ============================================================================

const TestApp = @import("test_app.zig").TestApp;

const TestEventRecorder = struct {
    allocator: Allocator,
    mutex: lock.Mutex = .{},
    events: std.ArrayList(Recorded) = .empty,

    const Recorded = struct {
        kind: EventKind,
        tab_id: types.TabID,
        payload: []u8,
    };

    fn deinit(self: *TestEventRecorder) void {
        for (self.events.items) |e| self.allocator.free(e.payload);
        self.events.deinit(self.allocator);
    }

    fn onEvent(ctx: ?*anyopaque, kind: EventKind, tab_id: types.TabID, payload: []const u8) void {
        const self: *TestEventRecorder = @ptrCast(@alignCast(ctx.?));
        const dup = self.allocator.dupe(u8, payload) catch return;
        self.mutex.lock();
        defer self.mutex.unlock();
        self.events.append(self.allocator, .{ .kind = kind, .tab_id = tab_id, .payload = dup }) catch {
            self.allocator.free(dup);
        };
    }

    fn countOf(self: *TestEventRecorder, kind: EventKind) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var n: usize = 0;
        for (self.events.items) |e| if (e.kind == kind) {
            n += 1;
        };
        return n;
    }
};

test "MutableTree frees an element only once if there is no memory for the elements in it" {
    var children: [30]types.SubtreeNode = undefined;
    for (&children, 3..) |*child, id| child.* = .{ .id = id, .kind = .element, .tag_name = "Text" };
    const list = types.SubtreeNode{ .id = 2, .kind = .element, .tag_name = "VStack", .children = &children };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: Allocator, node: *const types.SubtreeNode) !void {
            var tree = MutableTree{};
            defer tree.deinit(allocator);
            _ = try tree.reset(allocator, node);
            // Now it comes into a page that is there already.
            _ = try tree.reset(allocator, &.{ .id = 1, .kind = .document });
            try tree.apply(allocator, null, &.{.{ .insert_subtree = .{ .parent_id = 1, .previous_sibling_id = null, .node = node.* } }}, &.{});
        }
    }.run, .{&list});
}

test "MutableTree rejects duplicate IDs, preserves surviving insertion anchor, and syncs derived state" {
    const allocator = std.testing.allocator;
    var tree = MutableTree{};
    defer tree.deinit(allocator);

    var c1 = [_]types.SubtreeNode{
        .{ .id = 2, .kind = .element, .tag_name = "Text" },
        .{ .id = 3, .kind = .element, .tag_name = "Toggle", .control_state = .{ .checked = false } },
        .{ .id = 4, .kind = .element, .tag_name = "Text" },
    };
    const root = types.SubtreeNode{ .id = 1, .kind = .element, .tag_name = "VStack", .children = &c1 };
    try std.testing.expect(try tree.reset(allocator, &root));

    // Reject duplicate-ID reset without clobbering live tree.
    var dup_children = [_]types.SubtreeNode{
        .{ .id = 10, .kind = .element, .tag_name = "A" },
        .{ .id = 10, .kind = .element, .tag_name = "B" },
    };
    const dup_root = types.SubtreeNode{ .id = 9, .kind = .element, .tag_name = "Root", .children = &dup_children };
    try std.testing.expect(!(try tree.reset(allocator, &dup_root)));
    try std.testing.expectEqual(@as(?types.NodeID, 1), tree.root_id);

    // Insert subtree reusing conflicting previousSiblingID (3) -> survives after anchor (2)!
    const ins_node = types.SubtreeNode{ .id = 3, .kind = .element, .tag_name = "Toggle", .control_state = .{ .checked = false } };
    const ops = [_]types.RenderOp{
        .{ .insert_subtree = .{ .parent_id = 1, .previous_sibling_id = 3, .node = ins_node } },
        .{ .set_attribute = .{ .node_id = 3, .name = "isOn", .value = "true" } },
        .{ .set_attribute = .{ .node_id = 3, .name = "disabled", .value = "true" } },
        .{ .set_focus = 3 },
    };
    var elements = try ElementRegistry.fromManifest(allocator, &vml_custom_elements.test_manifest);
    defer elements.deinit(allocator);
    try tree.apply(allocator, &elements, &ops, &.{});

    var mat = (try tree.materialize(allocator)).?;
    defer mat.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), mat.children.len);
    try std.testing.expectEqual(@as(types.NodeID, 2), mat.children[0].id);
    try std.testing.expectEqual(@as(types.NodeID, 3), mat.children[1].id);
    try std.testing.expectEqual(@as(types.NodeID, 4), mat.children[2].id);
    try std.testing.expectEqual(types.ControlState{ .checked = true }, mat.children[1].control_state);
    try std.testing.expect((mat.children[1].interaction_states & types.InteractionStates.checked) != 0);
    try std.testing.expect((mat.children[1].interaction_states & types.InteractionStates.disabled) != 0);
    try std.testing.expect((mat.children[1].interaction_states & types.InteractionStates.focus) != 0);
}

test "MockHost LocalVML navigation, history, reload, offline PWA, and dynamic route negotiation" {
    const allocator = std.testing.allocator;
    var rec = TestEventRecorder{ .allocator = allocator };
    defer rec.deinit();

    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{
        .func = TestEventRecorder.onEvent,
        .ctx = &rec,
    } });
    defer host.destroy();
    host.start();

    try host.registerRoute("/home", "<VStack navigationTitle=\"Home\"><Text>Welcome</Text></VStack>", false);
    try host.registerRoute("/cached", "<VStack navigationTitle=\"Offline\"><Text>Cached</Text></VStack>", true);
    try host.registerFailingRoute("/500", 500, "Server Error", false);

    const DynCtx = struct {
        calls: usize = 0,
        fn handle(ctx: ?*anyopaque, alloc: Allocator, request_wire: []const u8) Allocator.Error!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            var dec = wire.Decoder.init(request_wire);
            var request = dec.readRouteRequest(alloc) catch return null;
            defer request.deinit(alloc);
            const page = try std.fmt.allocPrint(alloc, "<VStack><Text>{s} | {s}</Text></VStack>", .{ request.url, request.accept });
            defer alloc.free(page);
            return try encodeRouteResponse(alloc, &.{ .body = page });
        }
    };
    var dyn_ctx = DynCtx{};
    try host.registerDynamicRoute("/dyn", .{ .zig = .{ .func = DynCtx.handle, .ctx = &dyn_ctx } }, false);

    const tab_id = try host.createTab("https://fyre.local/home?x=1", null);
    try std.testing.expectEqual(@as(usize, 1), rec.countOf(.render_commit));
    try std.testing.expectEqual(@as(usize, 1), rec.countOf(.navigation));

    host.navigate(tab_id, "https://fyre.local/dyn", .none);
    try std.testing.expectEqual(@as(usize, 1), dyn_ctx.calls);
    try std.testing.expectEqual(@as(usize, 2), rec.countOf(.render_commit));

    // Back / Forward traversal.
    host.goHistory(tab_id, -1);
    try std.testing.expectEqual(@as(usize, 3), rec.countOf(.render_commit));
    host.goHistory(tab_id, 1);
    try std.testing.expectEqual(@as(usize, 4), rec.countOf(.render_commit));

    // Query history
    const hist_wire = try host.query(allocator, .tab_history, tab_id);
    defer allocator.free(hist_wire);
    var dec = wire.Decoder.init(hist_wire);
    try std.testing.expectEqual(@as(i32, 1), try dec.readI32()); // current_index
    try std.testing.expectEqual(@as(i32, 0), try dec.readI32()); // base_index
    try std.testing.expectEqual(@as(u32, 2), try dec.readU32()); // count

    // Failing route
    host.navigate(tab_id, "https://fyre.local/500", .none);
    try std.testing.expectEqual(@as(usize, 1), rec.countOf(.navigation_failure));

    // Offline mode: /cached succeeds, /home fails with is_offline = true
    host.setSimulatedOffline(true);
    try std.testing.expect(host.isSimulatedOffline());
    host.navigate(tab_id, "https://fyre.local/home", .none);
    try std.testing.expectEqual(@as(usize, 2), rec.countOf(.navigation_failure));
    host.navigate(tab_id, "https://fyre.local/cached", .none);
    try std.testing.expectEqual(@as(usize, 5), rec.countOf(.render_commit));

    // Shutdown -> restart recovery
    host.shutdown();
    try std.testing.expectError(error.HostShutdown, host.createTab(null, null));
    host.start();
    const tab2 = try host.createTab(null, null);
    try std.testing.expect(tab2 > 0);
}

test "MockHost repeats the last navigation that has failed" {
    const allocator = std.testing.allocator;
    var rec = TestEventRecorder{ .allocator = allocator };
    defer rec.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &rec } });
    defer host.destroy();
    host.start();
    try host.registerRoute("/a", "<Text>A</Text>", false);
    try host.registerRoute("/b", "<Text>B</Text>", false);

    const Check = struct {
        /// Each letter is a page, `!` a failure.
        fn events(recorder: *TestEventRecorder, expected: []const u8) !void {
            var found: std.ArrayList(u8) = .empty;
            defer found.deinit(std.testing.allocator);
            for (recorder.events.items) |event| {
                defer std.testing.allocator.free(event.payload);
                switch (event.kind) {
                    .navigation_failure => try found.append(std.testing.allocator, '!'),
                    .navigation => {
                        var dec = wire.Decoder.init(event.payload);
                        var navigation = try dec.readNavigationEvent(std.testing.allocator);
                        defer navigation.deinit(std.testing.allocator);
                        try found.append(std.testing.allocator, navigation.url[navigation.url.len - 1]);
                    },
                    else => {},
                }
            }
            recorder.events.clearRetainingCapacity();
            try std.testing.expectEqualStrings(expected, found.items);
        }
    };

    const tab_id = try host.createTab("/a", null);
    try Check.events(&rec, "a");
    host.setSimulatedOffline(true);
    host.navigate(tab_id, "/b", .none);
    try Check.events(&rec, "!");
    host.retry(tab_id, true);
    try Check.events(&rec, "!");
    host.setSimulatedOffline(false);
    host.retry(tab_id, false);
    try Check.events(&rec, "b");
    // Now none has failed, so the page loads again.
    host.retry(tab_id, true);
    try Check.events(&rec, "b");

    // A failed reload, and a page that has never been there
    host.setSimulatedOffline(true);
    host.reload(tab_id);
    try Check.events(&rec, "!");
    host.setSimulatedOffline(false);
    host.retry(tab_id, true);
    try Check.events(&rec, "b");
    host.navigate(tab_id, "/missing", .none);
    host.goHistory(tab_id, -1);
    try Check.events(&rec, "!a");
    // A page that is not VML
    try host.registerRoute("/missing", "<Text>", false);
    host.navigate(tab_id, "/missing", .none);
    try host.registerRoute("/missing", "<Text>c</Text>", false);
    host.retry(tab_id, true);
    try Check.events(&rec, "!g");

    // The first address of a tab
    host.setSimulatedOffline(true);
    const second = try host.createTab("/b", null);
    host.setSimulatedOffline(false);
    host.retry(second, false);
    try Check.events(&rec, "!b");
    host.retry(99, true);
}

test "MockHost lets a link to the page itself take the place of its entry" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.shows_history = true;
    app.host.navigate(app.tab_id, "https://app.example/next", .none);
    try app.expectLog("GET https://app.example/next \n> page https://app.example/next at 1 \n");
    // As a browser reads them, all of these are the same address.
    for ([_][]const u8{ "https://app.example/next", "HTTPS://App.Example:443/a/../next", "next" }) |url| {
        app.host.navigate(app.tab_id, url, .none);
        try std.testing.expect(std.mem.endsWith(u8, app.log.items, " at 1 replace\n"));
        app.log.clearRetainingCapacity();
        app.host.navigate(app.tab_id, "https://app.example/next", .none);
        app.log.clearRetainingCapacity();
    }
    app.host.navigate(app.tab_id, "https://app.example/next?page=2", .none);
    app.host.navigate(app.tab_id, "https://app.example/next", .none);
    app.host.goHistory(app.tab_id, -3);
    try app.expectLog("GET https://app.example/next?page=2 \n> page https://app.example/next?page=2 at 2 \n" ++
        "GET https://app.example/next \n> page https://app.example/next at 3 \n> page again https://app.example/ at 0 \n");

    // It fails, and the page stays. `retry` does the same again.
    try app.host.registerFailingRoute("/", 503, "Busy", false);
    app.host.navigate(app.tab_id, "https://app.example/", .none);
    try app.host.registerRoute("/", "<Text/>", false);
    app.host.retry(app.tab_id, true);
    app.host.goHistory(app.tab_id, 1);
    try app.expectLog("> failure 503 https://app.example/: Busy\n> page https://app.example/ at 0 replace\n> page again https://app.example/next at 1 \n");
}

test "MockHost gives an entry the address to which a reload leads" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.shows_history = true;
    app.go("/next");
    app.answers = &.{ .{ .status = 302, .location = "/done" }, .{ .body = "<Text/>" } };
    app.host.reload(app.tab_id);
    app.go("/send");
    app.log.clearRetainingCapacity();
    app.host.goHistory(app.tab_id, -1);
    app.host.reload(app.tab_id);
    try app.expectLog("> page again https://app.example/done at 1 \nGET https://app.example/done \n> page https://app.example/done at 1 \n");
    try app.expectEntries("/ [/done] /send");
}

/// Opens more pages, `/done?1` and so on.
fn openPages(app: *TestApp, count: usize) !void {
    var buffer: [32]u8 = undefined;
    for (1..count + 1) |number| app.go(try std.fmt.bufPrint(&buffer, "/done?{d}", .{number}));
    app.log.clearRetainingCapacity();
}

test "MockHost goes as far as it can if the step of a client is too long" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.shows_history = true;
    app.go("/next");
    app.go("/done");
    app.log.clearRetainingCapacity();
    // As in a browser, a script then goes nowhere.
    for ([_][]const u8{ "-3", "1" }) |delta| app.runOnWindow(.@"history.go", &.{delta});
    try app.expectLog("");
    for ([_]i64{ -5, -1, 5, 1 }) |delta| app.host.goHistory(app.tab_id, delta);
    try app.expectLog("> page again https://app.example/ at 0 \n> still the page https://app.example/ at 0 \n" ++
        "> page again https://app.example/done at 2 \n> still the page https://app.example/done at 2 \n");
    // The engine does not have the first three pages any more.
    try openPages(app, MAX_HISTORY_ENTRIES);
    app.host.goHistory(app.tab_id, -@as(i64, MAX_HISTORY_ENTRIES) - 2);
    try app.expectLog("> page https://app.example/done?1 at 3 \n");
}

test "MockHost goes back once if a client goes back twice while the first page loads" {
    const Server = struct {
        fn answer(ctx: ?*anyopaque, allocator: Allocator, request_wire: []const u8) Allocator.Error!?[]u8 {
            const app: *TestApp = @ptrCast(@alignCast(ctx.?));
            app.host.goHistory(app.tab_id, -1);
            return TestApp.onRequest(ctx, allocator, request_wire);
        }
    };
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.shows_history = true;
    try app.host.registerDynamicRoute("/send", .{ .zig = .{ .func = Server.answer, .ctx = app } }, false);
    // The engine has no source for an address that a script has made, so the server sends the page again.
    app.runOnWindow(.@"history.replaceState", &.{"/send"});
    app.go("/next");
    app.host.notifyMemoryPressure(1);
    app.log.clearRetainingCapacity();
    app.host.goHistory(app.tab_id, -1);
    try app.expectLog("GET https://app.example/send \n> page https://app.example/send at 0 \n");
}

test "MockHost also answers a step that comes as soon as the one before has ended" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.shows_history = true;
    app.runOnWindow(.@"history.pushState", &.{"/?page=2"});
    app.log.clearRetainingCapacity();
    app.on = "popstate";
    app.then = struct {
        fn run(self: *TestApp) void {
            self.host.goHistory(self.tab_id, -1);
        }
    }.run;
    app.host.goHistory(app.tab_id, -1);
    try app.expectLog("> still the page https://app.example/ at 0 \n> still the page https://app.example/ at 0 \n");
}

test "MockHost counts a step from a page that has come while the one before still loads" {
    const Server = struct {
        fn answer(ctx: ?*anyopaque, allocator: Allocator, request_wire: []const u8) Allocator.Error!?[]u8 {
            const app: *TestApp = @ptrCast(@alignCast(ctx.?));
            app.go("/done");
            app.host.goHistory(app.tab_id, -1);
            return TestApp.onRequest(ctx, allocator, request_wire);
        }
    };
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.shows_history = true;
    try app.host.registerDynamicRoute("/send", .{ .zig = .{ .func = Server.answer, .ctx = app } }, false);
    app.runOnWindow(.@"history.replaceState", &.{"/send"});
    app.go("/next");
    app.host.notifyMemoryPressure(1);
    app.log.clearRetainingCapacity();
    app.host.goHistory(app.tab_id, -1);
    // The next page takes the place of the step, and the client can have gone back already.
    try app.expectLog("> still the page https://app.example/next at 1 \n" ++
        "GET https://app.example/done \n> page https://app.example/done at 2 \n> page again https://app.example/next at 1 \nGET https://app.example/send \n");
    try app.expectEntries("/send [/next] /done");
}

/// Hears where the tab is. Several threads can cause that, but only one at a time tells it.
const LastPlace = struct {
    entry_index: i32 = -1,

    fn onEvent(ctx: ?*anyopaque, kind: EventKind, _: types.TabID, payload: []const u8) void {
        if (kind != .navigation) return;
        const self: *LastPlace = @ptrCast(@alignCast(ctx.?));
        var dec = wire.Decoder.init(payload);
        var event = dec.readNavigationEvent(std.testing.allocator) catch unreachable;
        defer event.deinit(std.testing.allocator);
        self.entry_index = event.entry_index;
    }

    fn onPageEvent(_: ?*anyopaque, _: types.TabID, _: []const u8) bool {
        return false;
    }
};

test "MockHost keeps what the user has typed if two threads go to different pages at the same time" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.page = "<TextField id=\"name\"/>";
    app.go("/next");
    app.typeInto("name", "Ada", true);
    app.runOnWindow(.addEventListener, &.{ "beforeunload", "preventDefault" });
    app.runOnWindow(.@"history.pushState", &.{"/next#a"});
    app.push("/done");
    const tab = app.host.tabs.getPtr(app.tab_id).?;
    const entries, const number = .{ tab.history.items, tab.history.items[1].page_number };
    for (0..200) |round| {
        errdefer std.debug.print("in round {d}\n", .{round});
        // To the first page, and to one of the two entries of the page with the text. Other stacks still show all of them.
        var waiting = std.atomic.Value(usize).init(2);
        var threads: [2]std.Thread = undefined;
        for (&threads, [_]usize{ 0, 1 + round % 2 }) |*thread, place| thread.* = try std.Thread.spawn(.{}, struct {
            fn run(host: *MockHost, tab_id: types.TabID, entry: *const HistoryEntry, others: *std.atomic.Value(usize)) void {
                _ = others.fetchSub(1, .acq_rel);
                while (others.load(.acquire) > 0) std.Thread.yield() catch {};
                host.returnToEntry(tab_id, entry.key, entry.url, &.{});
            }
        }.run, .{ app.host, app.tab_id, &entries[place], &waiting });
        for (threads) |thread| thread.join();
        // The newest step counts. If that is the one to the first page, the other one waits as the user has left it.
        if (tab.page.number != number) {
            const kept = tab.kept_pages.get(number).?;
            try std.testing.expect(kept.page.has_cancelled);
            try std.testing.expectEqualStrings(tab.entryWithID(kept.entry_id).?.url, kept.page.address());
            app.host.returnToEntry(app.tab_id, entries[1].key, entries[1].url, &.{});
        }
        try app.expectText("name", "Ada");
        app.host.returnToEntry(app.tab_id, entries[3].key, entries[3].url, &.{});
        try std.testing.expectEqual(3, tab.currentEntry());
    }
}

test "MockHost keeps what the user has typed, however many threads go to the page and away from it" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.page = "<TextField id=\"name\"/>";
    app.go("/next");
    app.typeInto("name", "Ada", true);
    app.runOnWindow(.@"history.pushState", &.{"/next#a"});
    app.push("/done");
    const tab = app.host.tabs.getPtr(app.tab_id).?;
    const entries = tab.history.items;
    // 1 and 2 are the entries of the page with the text.
    for ([_][]const usize{ &.{ 1, 1 }, &.{ 1, 0, 2 }, &.{ 1, 2, 0, 1 } }) |places_of_threads| for (0..200) |round| {
        errdefer std.debug.print("{any} in round {d}\n", .{ places_of_threads, round });
        var waiting = std.atomic.Value(usize).init(places_of_threads.len);
        var threads: [4]std.Thread = undefined;
        for (threads[0..places_of_threads.len], places_of_threads) |*thread, place| thread.* = try std.Thread.spawn(.{}, struct {
            fn run(host: *MockHost, tab_id: types.TabID, entry: *const HistoryEntry, others: *std.atomic.Value(usize)) void {
                _ = others.fetchSub(1, .acq_rel);
                while (others.load(.acquire) > 0) std.Thread.yield() catch {};
                host.returnToEntry(tab_id, entry.key, entry.url, &.{});
            }
        }.run, .{ app.host, app.tab_id, &entries[place], &waiting });
        for (threads[0..places_of_threads.len]) |thread| thread.join();
        try std.testing.expectEqual(null, tab.navigation);
        app.host.returnToEntry(app.tab_id, entries[1].key, entries[1].url, &.{});
        try app.expectText("name", "Ada");
        app.host.returnToEntry(app.tab_id, entries[3].key, entries[3].url, &.{});
        try std.testing.expectEqual(3, tab.currentEntry());
    };
}

test "MockHost keeps what the user has typed if the client goes back again while the engine brings the page" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.shows_history = true;
    app.shows_loading = true;
    app.page = "<TextField id=\"name\"/>";
    app.go("/next");
    app.typeInto("name", "Ada", true);
    app.go("/done");
    app.answers_later = true;
    app.go("/send");
    app.log.clearRetainingCapacity();
    // The client hears that `/send` does not come, and does not wait until the page is there.
    app.when_nothing_loads = struct {
        fn run(self: *TestApp) void {
            self.returnTo("/", &.{});
            self.returnTo("/next", &.{});
        }
    }.run;
    app.returnTo("/next", &.{});
    try app.expectLog("> loads nothing: superseded\n> page again https://app.example/ at 0 \n> page again https://app.example/next at 1 \n");
    try app.expectText("name", "Ada");
    try std.testing.expectEqual(null, app.host.tabs.getPtr(app.tab_id).?.navigation);
}

/// Memory that runs out exactly once
const MemoryWithGap = struct {
    /// How many more allocations work until then
    left: usize = std.math.maxInt(usize),
    has_failed: bool = false,

    const inner = std.testing.allocator;

    fn allocator(self: *MemoryWithGap) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, caller: usize) ?[*]u8 {
        const self: *MemoryWithGap = @ptrCast(@alignCast(ctx));
        defer self.left -|= 1;
        if (self.left > 0 or self.has_failed) return inner.rawAlloc(len, alignment, caller);
        self.has_failed = true;
        return null;
    }

    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, caller: usize) bool {
        return inner.rawResize(memory, alignment, len, caller);
    }

    fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, caller: usize) ?[*]u8 {
        return inner.rawRemap(memory, alignment, len, caller);
    }

    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, caller: usize) void {
        inner.rawFree(memory, alignment, caller);
    }
};

test "MockHost says so when a page has to load because there was no memory to bring it back" {
    for ([_]struct { path: []const u8, loads: []const u8 }{
        .{ .path = "/next", .loads = "> loads https://app.example/next again\n> page https://app.example/next at 1 \n" },
        // The server gets no form a second time without a question.
        .{ .path = "/send", .loads = "> question send_again from https://app.example\n" },
    }) |case| {
        const comes = "> page again https://app.example";
        var counts: std.enums.EnumArray(enum { stays, comes, loads }, usize) = .initFill(0);
        var place: usize = 0;
        while (true) : (place += 1) {
            errdefer std.debug.print("{s}, without memory for allocation {d}\n", .{ case.path, place });
            var memory = MemoryWithGap{};
            const app = try TestApp.openIn(memory.allocator(), &.{}, "<WebForm id=\"form\" method=\"post\" action=\"/send\"/>");
            defer app.close();
            app.shows_history = true;
            app.shows_loading = true;
            app.page = "<TextField id=\"name\"/>";
            if (std.mem.eql(u8, case.path, "/send")) app.run("form", .submit) else app.go(case.path);
            app.typeInto("name", "Ada", true);
            app.go("/done");
            app.log.clearRetainingCapacity();

            memory.left = place;
            app.host.goHistory(app.tab_id, -1);
            if (!memory.has_failed) break;
            const log = app.log.items;
            // The client can have gone back already.
            const stays = "> still the page https://app.example/done at 2 \n";
            const end: @TypeOf(counts).Key = if (std.mem.eql(u8, log, stays)) .stays else if (std.mem.startsWith(u8, log, comes)) .comes else .loads;
            counts.getPtr(end).* += 1;
            if (end == .loads) try app.expectLog(case.loads);
            if (app.host.tabs.getPtr(app.tab_id).?.currentEntry() == 1) try app.expectText("name", "Ada");
            try std.testing.expectEqual(null, app.host.tabs.getPtr(app.tab_id).?.navigation);
        }
        for (counts.values) |count| try std.testing.expect(count > 0);
    }
}

test "MockHost has no page twice, however many threads go to it" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.go("/next");
    app.runOnWindow(.@"history.pushState", &.{"/next#a"});
    app.push("/done");
    const tab = app.host.tabs.getPtr(app.tab_id).?;
    const entries = tab.history.items;
    for (0..300) |round| {
        errdefer std.debug.print("in round {d}\n", .{round});
        var waiting = std.atomic.Value(usize).init(4);
        var threads: [4]std.Thread = undefined;
        for (&threads, [_]usize{ 1, 0, 2, 1 }) |*thread, place| thread.* = try std.Thread.spawn(.{}, struct {
            fn run(host: *MockHost, tab_id: types.TabID, entry: *const HistoryEntry, others: *std.atomic.Value(usize)) void {
                _ = others.fetchSub(1, .acq_rel);
                while (others.load(.acquire) > 0) std.Thread.yield() catch {};
                host.returnToEntry(tab_id, entry.key, entry.url, &.{});
            }
        }.run, .{ app.host, app.tab_id, &entries[place], &waiting });
        for (threads) |thread| thread.join();
        try std.testing.expect(!tab.kept_pages.contains(tab.page.number));
        app.host.returnToEntry(app.tab_id, entries[3].key, entries[3].url, &.{});
        try std.testing.expectEqual(3, tab.currentEntry());
        try std.testing.expect(!tab.kept_pages.contains(tab.page.number));
    }
}

test "MockHost loses no step when several threads go back at the same time" {
    const steps_back = 3;
    // Only with a listener for events, a step waits until the page has heard `beforeunload`.
    for ([_]bool{ false, true }) |has_scripts| {
        var last = LastPlace{};
        const host = try MockHost.create(std.testing.allocator, .local_vml, "swiftui", .{ .zig = .{ .func = LastPlace.onEvent, .ctx = &last } });
        defer host.destroy();
        host.start();
        if (has_scripts) try host.setEventHook(.{ .zig = .{ .func = LastPlace.onPageEvent } });
        const tab_id = try host.createTab(null, null);
        for ([_][]const u8{ "/0", "/1", "/2", "/3", "/4" }) |url| _ = try host.loadVML(tab_id, url, "<Text/>", false);
        for (0..300) |round| {
            errdefer std.debug.print("in round {d}, with scripts: {any}\n", .{ round, has_scripts });
            var waiting = std.atomic.Value(usize).init(steps_back);
            var threads: [steps_back]std.Thread = undefined;
            for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, struct {
                fn run(app_host: *MockHost, id: types.TabID, others: *std.atomic.Value(usize)) void {
                    // All of them begin at the same moment.
                    _ = others.fetchSub(1, .acq_rel);
                    while (others.load(.acquire) > 0) std.Thread.yield() catch {};
                    app_host.goHistory(id, -1);
                }
            }.run, .{ host, tab_id, &waiting });
            for (threads) |thread| thread.join();
            const tab = host.tabs.getPtr(tab_id).?;
            try std.testing.expectEqual(1, tab.currentEntry());
            try std.testing.expectEqual(1, last.entry_index);
            try std.testing.expectEqual(null, tab.navigation);
            host.goHistory(tab_id, steps_back);
        }
    }
}

test "MockHost lets the user go back further than a script" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.shows_history = true;
    try openPages(app, 129);
    // There are 130 entries. A script sees 50 of them.
    const steps = [_]struct { is_script: bool, delta: []const u8, leads_to: ?usize }{
        .{ .is_script = true, .delta = "-50", .leads_to = null },
        .{ .is_script = true, .delta = "-49", .leads_to = 80 },
        .{ .is_script = true, .delta = "-1", .leads_to = null },
        .{ .is_script = false, .delta = "-1", .leads_to = 79 },
        .{ .is_script = false, .delta = "-78", .leads_to = 1 },
        .{ .is_script = true, .delta = "-1", .leads_to = null },
        .{ .is_script = true, .delta = "50", .leads_to = null },
        .{ .is_script = true, .delta = "49", .leads_to = 50 },
        .{ .is_script = false, .delta = "70", .leads_to = 120 },
    };
    for (steps) |step| {
        errdefer std.debug.print("{any} {s}\n", .{ step.is_script, step.delta });
        if (step.is_script) app.runOnWindow(.@"history.go", &.{step.delta}) else app.host.goHistory(app.tab_id, try std.fmt.parseInt(i64, step.delta, 10));
        const entry = step.leads_to orelse {
            try app.expectLog("");
            continue;
        };
        var buffer: [80]u8 = undefined;
        try app.expectLog(try std.fmt.bufPrint(&buffer, "> page https://app.example/done?{d} at {d} \n", .{ entry, entry }));
        const history = try app.host.query(std.testing.allocator, .tab_history, app.tab_id);
        defer std.testing.allocator.free(history);
        var dec = wire.Decoder.init(history);
        const first: usize = @min(entry, 80);
        for ([_]usize{ entry - first, first, 50 }) |expected| try std.testing.expectEqual(expected, try dec.readU32());
    }
}

test "MockHost shows the next page in the sheet that is open, and opens it again for a step from outside" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.shows_history = true;
    app.host.navigate(app.tab_id, "/next", .sheet);
    app.runOnWindow(.@"history.pushState", &.{"/next?page=2"});
    app.go("/done");
    try app.expectLog("GET https://app.example/next \n> page https://app.example/next at 1 sheet\n" ++
        "> the same page is now https://app.example/next?page=2 at 2 \n" ++
        "GET https://app.example/done \n> page https://app.example/done at 3 \n");
    for ([_]i64{ -3, 3, -1 }) |delta| app.host.goHistory(app.tab_id, delta);
    try app.expectLog("> page again https://app.example/ at 0 \n> page again https://app.example/done at 3 sheet\n" ++
        "> page again https://app.example/next?page=2 at 2 sheet\n");
    // Only the client knows whether a push goes into the stack of the sheet.
    app.push("/send");
    for ([_]i64{ -3, 3 }) |delta| app.host.goHistory(app.tab_id, delta);
    try app.expectLog("GET https://app.example/send \n> page https://app.example/send at 3 push\n" ++
        "> page again https://app.example/ at 0 \n> page again https://app.example/send at 3 \n");
}

test "MockHost gives a page several entries when only its address changes" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    app.shows_history = true;
    app.is_page_listening = true;
    app.host.navigate(app.tab_id, "https://app.example/next", .none);
    app.log.clearRetainingCapacity();
    const number = app.host.tabs.getPtr(app.tab_id).?.page.number;
    // A link to another place on the page, and a second time to the same place
    app.host.navigate(app.tab_id, "https://app.example/next#top", .none);
    app.host.navigate(app.tab_id, "#top", .none);
    app.runOnWindow(.@"history.pushState", &.{"/orders?page=2"});
    app.runOnWindow(.@"history.replaceState", &.{"/orders?page=3"});
    // Not on this site
    app.runOnWindow(.@"history.pushState", &.{"https://bank.example/"});
    try app.expectLog("> the same page is now https://app.example/next#top at 2 \npopstate window\nhashchange window\n" ++
        "> the same page is now https://app.example/next#top at 2 \npopstate window\n" ++
        "> the same page is now https://app.example/orders?page=2 at 3 \n> the same page is now https://app.example/orders?page=3 at 3 \n");
    app.host.goHistory(app.tab_id, -2);
    app.host.goHistory(app.tab_id, 2);
    try app.expectLog("> still the page https://app.example/next at 1 \npopstate window\n> still the page https://app.example/orders?page=3 at 3 \npopstate window\n");
    try std.testing.expectEqual(number, app.host.tabs.getPtr(app.tab_id).?.page.number);

    // It is one page for the memory, too, and it goes with its last entry.
    app.host.navigate(app.tab_id, "/done", .none);
    app.host.goHistory(app.tab_id, -3);
    try std.testing.expectEqual(2, app.host.tabs.getPtr(app.tab_id).?.kept_pages.count());
    try app.expectLog("beforeunload window\nGET https://app.example/done \n> page https://app.example/done at 4 \n" ++
        "beforeunload window\n> page again https://app.example/next at 1 \npopstate window\n");
    app.host.goHistory(app.tab_id, 1);
    app.host.navigate(app.tab_id, "/done", .none);
    app.host.goHistory(app.tab_id, -3);
    try std.testing.expectEqual(2, app.host.tabs.getPtr(app.tab_id).?.kept_pages.count());
    app.log.clearRetainingCapacity();
    app.host.navigate(app.tab_id, "/done", .none);
    try std.testing.expectEqual(1, app.host.tabs.getPtr(app.tab_id).?.kept_pages.count());
    try app.expectLog("beforeunload window\nGET https://app.example/done \n> page https://app.example/done at 1 \n");

    // Without the page, the server is asked for the address that a script has chosen.
    app.runOnWindow(.@"history.replaceState", &.{"/next"});
    app.host.navigate(app.tab_id, "/send", .none);
    app.host.notifyMemoryPressure(1);
    app.log.clearRetainingCapacity();
    app.host.goHistory(app.tab_id, -1);
    try app.expectLog("beforeunload window\nGET https://app.example/next \n> page https://app.example/next at 1 \n");
}

test "MockHost Live VSS 1.0 resolution + hover/viewport/profile/capabilities reactive style diffs" {
    const allocator = std.testing.allocator;
    var rec = TestEventRecorder{ .allocator = allocator };
    defer rec.deinit();

    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{
        .func = TestEventRecorder.onEvent,
        .ctx = &rec,
    } });
    defer host.destroy();
    host.start();

    try host.registerStylesheet(
        "/styles/app.vss",
        "text/swiftui+vss",
        \\@font-face { font-family: "Inter"; src: url("https://cdn.example.com/inter.woff2"); font-weight: 600; }
        \\Button { padding(12); }
        \\Button:hover { opacity(0.8); }
        \\@media (min-width: 600px) { Button { padding(24); } }
    ,
        false,
    );

    const tab_id = try host.createTab(null, null);
    const vml =
        \\<vml>
        \\  <head><link rel="stylesheet" href="/styles/app.vss" /></head>
        \\  <body><VStack><Button id="cta"><Text>Go</Text></Button></VStack></body>
        \\</vml>
    ;
    const commit_wire = (try host.loadVML(tab_id, "https://fyre.local/vss", vml, true)).?;
    defer allocator.free(commit_wire);

    // Font face emitted before initial commit + nav
    try std.testing.expectEqual(@as(usize, 1), rec.countOf(.font_face));
    try std.testing.expectEqual(@as(usize, 1), rec.countOf(.render_commit));

    // Locate Button node ID in materialized tree.
    const tree_wire = try host.query(allocator, .tab_tree, tab_id);
    defer allocator.free(tree_wire);
    var tdec = wire.Decoder.init(tree_wire);
    var root = try tdec.readSubtreeNode(allocator);
    defer root.deinit(allocator);

    // Find Button node iteratively
    var button_id: types.NodeID = 0;
    var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, &root);
    while (stack.items.len > 0) {
        const cur = stack.pop().?;
        if (cur.kind == .element and std.mem.eql(u8, cur.tag_name, "Button")) {
            button_id = cur.id;
            try std.testing.expect(cur.resolved_style_statements != null);
            try std.testing.expectEqual(@as(usize, 1), cur.resolved_style_statements.?.len);
            try std.testing.expectEqualStrings("padding(12)", cur.resolved_style_statements.?[0]);
            break;
        }
        for (cur.children) |*c| try stack.append(allocator, c);
    }
    try std.testing.expect(button_id > 0);

    // Trigger :hover via dispatchInput -> emits minimal set_interned_styles diff!
    const hover_ev = types.InputEvent{ .hover = .{ .node_id = button_id, .is_hovering = true } };
    host.dispatchInput(tab_id, &hover_ev, null);
    try std.testing.expectEqual(@as(usize, 2), rec.countOf(.render_commit));

    // Trigger @media (min-width: 600px) via setViewport -> emits another diff!
    host.setViewport(tab_id, .{ .width = 800, .height = 600, .scale_factor = 2, .refresh_rate_hz = 60 });
    try std.testing.expectEqual(@as(usize, 3), rec.countOf(.render_commit));

    // Verify last commit contains `padding(12)`, `padding(24)`, and `opacity(0.8)` in cascade order!
    const last_commit_wire = rec.events.items[rec.events.items.len - 1].payload;
    var cdec = wire.Decoder.init(last_commit_wire);
    var last_commit = try cdec.readRenderCommit(allocator);
    defer last_commit.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), last_commit.ops.len);
    try std.testing.expect(last_commit.ops[0] == .set_interned_styles);
    try std.testing.expectEqual(button_id, last_commit.ops[0].set_interned_styles.node_id);
    const idxs = last_commit.ops[0].set_interned_styles.indices;
    try std.testing.expectEqual(@as(usize, 3), idxs.len);
    try std.testing.expectEqualStrings("padding(12)", last_commit.style_table[idxs[0]]);
    try std.testing.expectEqualStrings("padding(24)", last_commit.style_table[idxs[1]]);
    try std.testing.expectEqualStrings("opacity(0.8)", last_commit.style_table[idxs[2]]);

    // Test dialect capabilities + memoized @supports probe callback outside lock!
    const ProbeCounter = struct {
        calls: usize = 0,
        fn probe(ctx: ?*anyopaque, stmt: []const u8) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.calls += 1;
            return std.mem.indexOf(u8, stmt, "glassEffect") != null;
        }
    };
    var probe_counter = ProbeCounter{};
    try host.registerStylesheet(
        "/styles/supports.vss",
        "text/swiftui+vss",
        \\@supports (glassEffect(.regular)) { Button { glassEffect(.regular); } }
        \\@media (prefers-color-scheme: dark) { Button { foregroundStyle(.white); } }
    ,
        false,
    );
    const caps = types.DialectCapabilities{
        .dialect = "swiftui",
        .supported_elements = &.{"Button"},
        .supported_modifiers = &.{ "padding", "opacity", "foregroundStyle", "glassEffect" },
        .has_signature_probe = true,
    };
    host.setDialectCapabilities(&caps, .{ .zig = .{ .func = ProbeCounter.probe, .ctx = &probe_counter } });

    const vml2 =
        \\<vml>
        \\  <head><link rel="stylesheet" href="/styles/supports.vss" /></head>
        \\  <body><VStack><Button><Text>Glass</Text></Button></VStack></body>
        \\</vml>
    ;
    const c2 = (try host.loadVML(tab_id, "https://fyre.local/glass", vml2, true)).?;
    defer allocator.free(c2);
    try std.testing.expectEqual(@as(usize, 1), probe_counter.calls);

    // Dark mode triggers reactive recompute using cached @supports result (no second probe call!)
    var dark_params = [_]types.KeyValue{.{ .key = "color-scheme", .value = "dark" }};
    host.setClientProfile(tab_id, &.{ .params = &dark_params }, null);
    try std.testing.expectEqual(@as(usize, 1), probe_counter.calls);

    const tree_wire2 = try host.query(allocator, .tab_tree, tab_id);
    defer allocator.free(tree_wire2);
    var tdec2 = wire.Decoder.init(tree_wire2);
    var root2 = try tdec2.readSubtreeNode(allocator);
    defer root2.deinit(allocator);
    var found_dark_glass = false;
    stack.clearRetainingCapacity();
    try stack.append(allocator, &root2);
    while (stack.items.len > 0) {
        const cur = stack.pop().?;
        if (cur.kind == .element and std.mem.eql(u8, cur.tag_name, "Button")) {
            if (cur.resolved_style_statements) |stmts| {
                if (stmts.len == 2 and
                    std.mem.eql(u8, stmts[0], "glassEffect(.regular)") and
                    std.mem.eql(u8, stmts[1], "foregroundStyle(.white)"))
                {
                    found_dark_glass = true;
                }
            }
        }
        for (cur.children) |*c| try stack.append(allocator, c);
    }
    try std.testing.expect(found_dark_glass);
}

test "MockHost shows a script the last 50 entries + multi-threaded concurrent emissions with zero leaks" {
    const allocator = std.testing.allocator;
    var rec = TestEventRecorder{ .allocator = allocator };
    defer rec.deinit();

    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{
        .func = TestEventRecorder.onEvent,
        .ctx = &rec,
    } });
    defer host.destroy();
    host.start();

    const tab_id = try host.createTab(null, null);
    // Load 115 pages. A script sees the last 50 of them.
    var url_buf: [64]u8 = undefined;
    for (0..115) |i| {
        const u = std.fmt.bufPrint(&url_buf, "https://fyre.local/page/{d}", .{i}) catch unreachable;
        const cb = (try host.loadVML(tab_id, u, "<VStack><Text>Page</Text></VStack>", true)).?;
        allocator.free(cb);
    }

    const hist_wire = try host.query(allocator, .tab_history, tab_id);
    defer allocator.free(hist_wire);
    var hdec = wire.Decoder.init(hist_wire);
    try std.testing.expectEqual(@as(i32, 49), try hdec.readI32()); // current_index
    try std.testing.expectEqual(@as(i32, 65), try hdec.readI32()); // history_base_index (115 - 50)
    try std.testing.expectEqual(@as(u32, 50), try hdec.readU32()); // capped at 50

    // Concurrent multi-threaded emitOps + resync + query stress test.
    const WorkerCtx = struct {
        host: *MockHost,
        tab_id: types.TabID,
        alloc: Allocator,

        fn run(ctx: @This()) void {
            for (0..40) |step| {
                const ops = [_]types.RenderOp{
                    .{ .set_attribute = .{ .node_id = 1, .name = "step", .value = "ok" } },
                };
                if (ctx.host.emitOpsSlice(ctx.tab_id, &ops, null, null, false) catch null) |b| {
                    ctx.alloc.free(b);
                }
                if (step % 10 == 0) {
                    ctx.host.requestResync(ctx.tab_id);
                }
                if (ctx.host.query(ctx.alloc, .summary, ctx.tab_id)) |q| {
                    ctx.alloc.free(q);
                } else |_| {}
            }
        }
    };

    var threads: [4]std.Thread = undefined;
    for (0..4) |t| {
        threads[t] = try std.Thread.spawn(.{}, WorkerCtx.run, .{WorkerCtx{
            .host = host,
            .tab_id = tab_id,
            .alloc = allocator,
        }});
    }
    for (&threads) |*th| th.join();

    host.closeTab(tab_id, false);
    try std.testing.expectError(error.NoSuchTab, host.query(allocator, .tab_history, tab_id));
}

test "MockHost Programmatic mode recording + queries + re-entrant FIFO + closeTab purge" {
    const allocator = std.testing.allocator;

    const ReentrantCtx = struct {
        host: *MockHost,
        tab_a: types.TabID = 0,
        tab_b: types.TabID = 0,
        seen: std.ArrayList(u64) = .empty,
        allocator: Allocator,

        fn onEvent(ctx: ?*anyopaque, kind: EventKind, tab_id: types.TabID, payload: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (kind != .render_commit) return;
            var dec = wire.Decoder.init(payload);
            var commit = dec.readRenderCommit(self.allocator) catch return;
            defer commit.deinit(self.allocator);
            self.seen.append(self.allocator, commit.sequence) catch {};

            // On first commit (seq 1), re-entrantly queue seq 2 (tab_b) and seq 3 (tab_a), then close tab_b!
            if (commit.sequence == 1 and tab_id == self.tab_a) {
                const c2 = self.host.emitOpsSlice(self.tab_b, &.{}, null, 2, false) catch null;
                if (c2) |b| self.allocator.free(b);
                const c3 = self.host.emitOpsSlice(self.tab_a, &.{}, null, 3, false) catch null;
                if (c3) |b| self.allocator.free(b);
                self.host.closeTab(self.tab_b, false); // Purges seq 2 while keeping seq 3!
            }
        }
    };

    const host = try MockHost.create(allocator, .programmatic, "jetpack", .none);
    defer host.destroy();
    host.start();

    const tab_a = try host.createTab("https://app.local/a", null);
    const tab_b = try host.createTab("https://app.local/b", null);

    var rctx = ReentrantCtx{ .host = host, .tab_a = tab_a, .tab_b = tab_b, .allocator = allocator };
    defer rctx.seen.deinit(allocator);
    try host.setDelegate(.{ .zig = .{ .func = ReentrantCtx.onEvent, .ctx = &rctx } });

    const c1 = (try host.emitOpsSlice(tab_a, &.{}, null, 1, true)).?;
    defer allocator.free(c1);

    // Seq 1 delivered, seq 2 purged by closeTab(tab_b), seq 3 delivered in FIFO order!
    try std.testing.expectEqual(@as(usize, 2), rctx.seen.items.len);
    try std.testing.expectEqual(@as(u64, 1), rctx.seen.items[0]);
    try std.testing.expectEqual(@as(u64, 3), rctx.seen.items[1]);

    // Test programmatic recordings & queries
    host.navigate(tab_a, "https://app.local/next", .none);
    host.reload(tab_a);
    host.goHistory(tab_a, -5000); // Clamped to -1024
    host.goHistory(tab_a, 0); // Ignored
    host.returnToEntry(tab_a, "entry-1", "https://app.local/a", &.{ "entry-2", "entry-3" });
    host.forgetEntry(tab_a, "entry-4");
    host.notifyLayoutUpdated(tab_a);
    host.flushStorage();
    host.notifyMemoryPressure(2);
    host.registerCapabilityId("camera");
    host.registerCapabilityId("haptics");
    host.unregisterCapabilityId("camera");

    const sum_wire = try host.query(allocator, .summary, 0);
    defer allocator.free(sum_wire);
    var sdec = wire.Decoder.init(sum_wire);
    try std.testing.expectEqual(wire.WIRE_MAGIC, try sdec.readU32());
    try std.testing.expect(try sdec.readBool()); // is_started
    try std.testing.expect(!(try sdec.readBool())); // is_shutdown
    try std.testing.expect(!(try sdec.readBool())); // is_offline
    try std.testing.expectEqual(@as(u32, 1), try sdec.readU32()); // open_tabs (only tab_a)
    try std.testing.expectEqual(@as(u32, 0), try sdec.readU32()); // inputs
    try std.testing.expectEqual(@as(u32, 6), try sdec.readU32()); // navs (close_tab, navigate, reload, go_history, return_to_entry, forget_entry)
    try std.testing.expectEqual(@as(u32, 0), try sdec.readU32()); // dialogs
    try std.testing.expectEqual(@as(u32, 0), try sdec.readU32()); // profiles
    try std.testing.expectEqual(@as(u32, 0), try sdec.readU32()); // reachability
    try std.testing.expectEqual(@as(u32, 1), try sdec.readU32()); // memory
    try std.testing.expectEqual(@as(u32, 1), try sdec.readU32()); // capability ids
    try std.testing.expectEqual(@as(u64, 1), try sdec.readU64()); // layout updates
    try std.testing.expectEqual(@as(u64, 1), try sdec.readU64()); // storage flushes
    try std.testing.expectEqual(@as(u64, 0), try sdec.readU64()); // resyncs
    try sdec.expectEnd();

    const navs_wire = try host.query(allocator, .recorded_navs, 0);
    defer allocator.free(navs_wire);
    var expected = wire.Encoder.init(allocator);
    defer expected.deinit();
    for ([_]struct { u8, i64 }{ .{ 2, -1024 }, .{ 5, 0 }, .{ 6, 0 } }) |action| {
        try expected.writeU64(tab_a);
        try expected.writeU8(action[0]);
        switch (action[0]) {
            2 => try expected.writeI64(action[1]),
            5 => {
                try expected.writeStr("entry-1");
                try expected.writeStr("https://app.local/a");
                try expected.writeStrList(&.{ "entry-2", "entry-3" });
            },
            else => try expected.writeStr("entry-4"),
        }
    }
    try std.testing.expect(std.mem.endsWith(u8, navs_wire, expected.buf.items));

    const caps_wire = try host.query(allocator, .capability_ids, 0);
    defer allocator.free(caps_wire);
    var cdec = wire.Decoder.init(caps_wire);
    const cap_ids = try cdec.readStrListOwned(allocator);
    defer types.freeStringSlice(allocator, cap_ids);
    try std.testing.expectEqual(@as(usize, 1), cap_ids.len);
    try std.testing.expectEqualStrings("haptics", cap_ids[0]);
}

test "MockHost CRANE_QUERY_DIALECT_MANIFEST returns empty manifest with host dialect before registration" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "ratatui", .none);
    defer host.destroy();
    host.start();

    const wire_bytes = try host.query(allocator, .dialect_manifest, 0);
    defer allocator.free(wire_bytes);
    var dec = wire.Decoder.init(wire_bytes);
    var decoded = try dec.readDialectManifest(allocator);
    defer decoded.deinit(allocator);

    try std.testing.expectEqualStrings("ratatui", decoded.dialect);
    try std.testing.expectEqualStrings("", decoded.content_type);
    try std.testing.expectEqualStrings("", decoded.vss_media_type);
    try std.testing.expectEqual(@as(usize, 0), decoded.elements.len);
    try std.testing.expectEqual(@as(usize, 0), decoded.modifiers.len);
    try std.testing.expectEqual(@as(usize, 0), decoded.native_functions.len);
    try std.testing.expectEqual(@as(usize, 0), decoded.capability_ids.len);
}

test "MockHost DialectManifest registration, atomic runtime replacement, and shutdown behavior" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();

    var elems1 = [_]types.ElementDefinitionSpec{
        .{ .tag_name = "VStack", .observed_attributes = &.{"spacing"} },
        .{ .tag_name = "Text" },
    };
    const m1 = types.DialectManifest{
        .dialect = "swiftui",
        .content_type = "text/swiftui+vml",
        .vss_media_type = "text/swiftui+vss",
        .elements = &elems1,
        .modifiers = &.{"padding"},
        .native_functions = &.{"share"},
        .capability_ids = &.{"camera"},
    };
    try host.registerDialectManifest(&m1);

    // Query v1
    {
        const bytes = try host.query(allocator, .dialect_manifest, 0);
        defer allocator.free(bytes);
        var dec = wire.Decoder.init(bytes);
        var decoded = try dec.readDialectManifest(allocator);
        defer decoded.deinit(allocator);
        try std.testing.expectEqualStrings("swiftui", decoded.dialect);
        try std.testing.expectEqualStrings("text/swiftui+vml", decoded.content_type);
        try std.testing.expectEqualStrings("text/swiftui+vss", decoded.vss_media_type);
        try std.testing.expectEqual(@as(usize, 2), decoded.elements.len);
        try std.testing.expectEqualStrings("VStack", decoded.elements[0].tag_name);
    }

    // Invalid manifest does not clobber existing v1
    var bad_elems = [_]types.ElementDefinitionSpec{.{ .tag_name = "script" }};
    try std.testing.expectError(
        error.InvalidArgument,
        host.registerDialectManifest(&.{ .dialect = "swiftui", .elements = &bad_elems }),
    );

    // Atomic replacement with v2 (simulating dynamic runtime registerView sync)
    var elems2 = [_]types.ElementDefinitionSpec{
        .{ .tag_name = "VStack" },
        .{ .tag_name = "Text" },
        .{ .tag_name = "MapCard", .default_aria_role = "region" },
    };
    const m2 = types.DialectManifest{
        .dialect = "swiftui",
        .content_type = "text/swiftui+vml",
        .vss_media_type = "text/swiftui+vss",
        .elements = &elems2,
        .modifiers = &.{ "padding", "glassEffect" },
        .native_functions = &.{ "share", "openMaps" },
        .capability_ids = &.{ "camera", "location" },
    };
    try host.registerDialectManifest(&m2);

    {
        const bytes = try host.query(allocator, .dialect_manifest, 0);
        defer allocator.free(bytes);
        var dec = wire.Decoder.init(bytes);
        var decoded = try dec.readDialectManifest(allocator);
        defer decoded.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 3), decoded.elements.len);
        try std.testing.expectEqualStrings("MapCard", decoded.elements[2].tag_name);
        try std.testing.expectEqual(@as(usize, 2), decoded.native_functions.len);
    }

    // Shutdown clears manifest and rejects further registrations
    host.shutdown();
    try std.testing.expectError(error.HostShutdown, host.registerDialectManifest(&m1));
    {
        const bytes = try host.query(allocator, .dialect_manifest, 0);
        defer allocator.free(bytes);
        var dec = wire.Decoder.init(bytes);
        var decoded = try dec.readDialectManifest(allocator);
        defer decoded.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), decoded.elements.len);
    }
}

test "MockHost DialectManifest syncs VSS @supports capabilities and capability_ids without clobbering probe" {
    const allocator = std.testing.allocator;
    var rec = TestEventRecorder{ .allocator = allocator };
    defer rec.deinit();

    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{
        .func = TestEventRecorder.onEvent,
        .ctx = &rec,
    } });
    defer host.destroy();
    host.start();

    const ProbeCtx = struct {
        calls: usize = 0,
        destroyed: bool = false,
        fn probe(ctx: ?*anyopaque, stmt: []const u8) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.calls += 1;
            return std.mem.indexOf(u8, stmt, "glassEffect") != null;
        }
        fn onDestroy(ctx: ?*anyopaque) callconv(.c) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.destroyed = true;
        }
    };
    var probe_ctx = ProbeCtx{};
    host.registerCapabilityId("manual_cap");
    host.setDialectCapabilities(
        &.{
            .dialect = "swiftui",
            .supported_elements = &.{"Button"},
            .supported_modifiers = &.{"padding"},
            .has_signature_probe = true,
        },
        .{ .zig = .{ .func = ProbeCtx.probe, .ctx = &probe_ctx, .destroy_ctx = ProbeCtx.onDestroy } },
    );

    // Register DialectManifest AFTER setDialectCapabilities — must merge without clobbering probe!
    var elems1 = [_]types.ElementDefinitionSpec{
        .{ .tag_name = "GlassCard" },
    };
    try host.registerDialectManifest(&.{
        .dialect = "swiftui",
        .content_type = "text/swiftui+vml",
        .vss_media_type = "text/swiftui+vss",
        .elements = &elems1,
        .modifiers = &.{"glassEffect"},
        .capability_ids = &.{"biometrics"},
    });
    try std.testing.expect(!probe_ctx.destroyed);

    // Verify capability_ids contains both manual_cap and manifest's biometrics
    {
        const cap_wire = try host.query(allocator, .capability_ids, 0);
        defer allocator.free(cap_wire);
        var cdec = wire.Decoder.init(cap_wire);
        const ids = try cdec.readStrListOwned(allocator);
        defer types.freeStringSlice(allocator, ids);
        try std.testing.expectEqual(@as(usize, 2), ids.len);
        try std.testing.expectEqualStrings("biometrics", ids[0]);
        try std.testing.expectEqualStrings("manual_cap", ids[1]);
    }

    // Load document using @supports for manifest element + manifest modifier (probed!) + dynamic element
    const tab_id = try host.createTab(null, null);
    const vml =
        \\<vml>
        \\  <head>
        \\    <style type="text/swiftui+vss">
        \\      @supports (glassEffect(.regular)) { GlassCard { glassEffect(.regular); } }
        \\      @supports (element(GlassCard)) { GlassCard { padding(16); } }
        \\      @supports (element(LiquidBadge)) { GlassCard { opacity(0.9); } }
        \\    </style>
        \\  </head>
        \\  <body><GlassCard><Text>Hi</Text></GlassCard></body>
        \\</vml>
    ;
    const c1 = (try host.loadVML(tab_id, "https://fyre.local/glass", vml, true)).?;
    defer allocator.free(c1);
    try std.testing.expectEqual(@as(usize, 1), probe_ctx.calls);

    // Initially GlassCard has glassEffect(.regular) + padding(16), NOT opacity(0.9)
    {
        const tw = try host.query(allocator, .tab_tree, tab_id);
        defer allocator.free(tw);
        var tdec = wire.Decoder.init(tw);
        var root = try tdec.readSubtreeNode(allocator);
        defer root.deinit(allocator);
        var found = false;
        var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, &root);
        while (stack.items.len > 0) {
            const cur = stack.pop().?;
            if (cur.kind == .element and std.mem.eql(u8, cur.tag_name, "GlassCard")) {
                const stmts = cur.resolved_style_statements.?;
                try std.testing.expectEqual(@as(usize, 2), stmts.len);
                try std.testing.expectEqualStrings("glassEffect(.regular)", stmts[0]);
                try std.testing.expectEqualStrings("padding(16)", stmts[1]);
                found = true;
            }
            for (cur.children) |*c| try stack.append(allocator, c);
        }
        try std.testing.expect(found);
    }

    // Re-register manifest adding LiquidBadge -> reactive VSS recompute adds opacity(0.9) and probe still works!
    var elems2 = [_]types.ElementDefinitionSpec{
        .{ .tag_name = "GlassCard" },
        .{ .tag_name = "LiquidBadge" },
    };
    try host.registerDialectManifest(&.{
        .dialect = "swiftui",
        .elements = &elems2,
        .modifiers = &.{ "glassEffect", "opacity" },
    });
    try std.testing.expect(!probe_ctx.destroyed);
    try std.testing.expectEqual(@as(usize, 2), probe_ctx.calls); // supports_cache cleared & probe re-invoked!

    {
        const tw = try host.query(allocator, .tab_tree, tab_id);
        defer allocator.free(tw);
        var tdec = wire.Decoder.init(tw);
        var root = try tdec.readSubtreeNode(allocator);
        defer root.deinit(allocator);
        var found = false;
        var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, &root);
        while (stack.items.len > 0) {
            const cur = stack.pop().?;
            if (cur.kind == .element and std.mem.eql(u8, cur.tag_name, "GlassCard")) {
                const stmts = cur.resolved_style_statements.?;
                try std.testing.expectEqual(@as(usize, 3), stmts.len);
                try std.testing.expectEqualStrings("opacity(0.9)", stmts[2]);
                found = true;
            }
            for (cur.children) |*c| try stack.append(allocator, c);
        }
        try std.testing.expect(found);
    }

    host.shutdown();
    try std.testing.expect(probe_ctx.destroyed);
}

test "MockHost reads values as the manifest says, also of elements that an app adds" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();

    var elems = [_]types.ElementDefinitionSpec{
        .{ .tag_name = "CustomText", .control_state_schema = .text, .value_attributes = &.{"content"}, .selection_start_attribute = "from", .selection_end_attribute = "to" },
        .{ .tag_name = "FancySwitch", .control_state_schema = .checked, .value_attributes = &.{"active"} },
        .{ .tag_name = "TagPicker", .control_state_schema = .selection, .value_attributes = &.{"tags"}, .state_attributes = &.{.{ .state = .multiple, .name = "several" }} },
        .{ .tag_name = "StarRating", .form_role = .control, .control_state_schema = .numeric, .value_alias = "stars", .min_attributes = &.{"from"}, .max_attributes = &.{"to"}, .step_attributes = &.{"by"} },
        .{ .tag_name = "BirthdayInput", .control_state_schema = .date, .value_attributes = &.{"day"} },
        .{ .tag_name = "RangeCalendar", .control_state_schema = .multi_date, .value_attributes = &.{"days"} },
        .{ .tag_name = "SwatchPicker", .control_state_schema = .color, .value_attributes = &.{"paint"} },
        .{ .tag_name = "Slider", .form_role = .control },
    };
    try host.registerDialectManifest(&.{
        .dialect = "swiftui",
        .elements = &elems,
        .modifiers = &.{"opacity"},
    });

    const tab_id = try host.createTab(null, null);
    const vml =
        \\<vml>
        \\  <head><style type="text/swiftui+vss">FancySwitch:checked { opacity(0.75); }</style></head>
        \\  <body>
        \\    <VStack>
        \\      <CustomText content="hello" from="1" to="4" />
        \\      <FancySwitch active="true" />
        \\      <TagPicker tags="a, b" several="true" />
        \\      <StarRating stars="4.5" from="0" to="5" by="0.5" />
        \\      <BirthdayInput day="2026-12-13" />
        \\      <RangeCalendar days="2026-12-01,2026-12-02" />
        \\      <SwatchPicker paint="#ff00aa" />
        \\      <Slider value="50" />
        \\      <Toggle isOn="true" />
        \\    </VStack>
        \\  </body>
        \\</vml>
    ;
    const commit = (try host.loadVML(tab_id, "https://fyre.local/controls", vml, true)).?;
    defer allocator.free(commit);

    const tw = try host.query(allocator, .tab_tree, tab_id);
    defer allocator.free(tw);
    var dec = wire.Decoder.init(tw);
    var root = try dec.readSubtreeNode(allocator);
    defer root.deinit(allocator);

    // Find VStack
    var vstack: ?*const types.SubtreeNode = null;
    var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, &root);
    while (stack.items.len > 0) {
        const cur = stack.pop().?;
        if (cur.kind == .element and std.mem.eql(u8, cur.tag_name, "VStack")) {
            vstack = cur;
            break;
        }
        for (cur.children) |*c| try stack.append(allocator, c);
    }
    const kids = vstack.?.children;
    try std.testing.expectEqual(@as(usize, 9), kids.len);

    // 0: CustomText -> .text
    try std.testing.expectEqualStrings("hello", kids[0].control_state.text.value);
    try std.testing.expectEqual(@as(?i32, 1), kids[0].control_state.text.selection_start);
    try std.testing.expectEqual(@as(?i32, 4), kids[0].control_state.text.selection_end);
    // 1: FancySwitch -> .checked(true) + InteractionStates.checked + VSS :checked match!
    try std.testing.expectEqual(true, kids[1].control_state.checked);
    try std.testing.expect((kids[1].interaction_states & types.InteractionStates.checked) != 0);
    try std.testing.expect(kids[1].resolved_style_statements != null);
    try std.testing.expectEqualStrings("opacity(0.75)", kids[1].resolved_style_statements.?[0]);
    // 2: TagPicker -> .selection
    try std.testing.expectEqual(@as(usize, 2), kids[2].control_state.selection.len);
    try std.testing.expectEqualStrings("a", kids[2].control_state.selection[0]);
    try std.testing.expectEqualStrings("b", kids[2].control_state.selection[1]);
    // 3: StarRating -> .numeric
    try std.testing.expectEqual(@as(f64, 4.5), kids[3].control_state.numeric.value);
    try std.testing.expectEqual(@as(?f64, 0.0), kids[3].control_state.numeric.min);
    try std.testing.expectEqual(@as(?f64, 5.0), kids[3].control_state.numeric.max);
    try std.testing.expectEqual(@as(?f64, 0.5), kids[3].control_state.numeric.step);
    // 4: BirthdayInput -> .date
    try std.testing.expectEqualStrings("2026-12-13T00:00", kids[4].control_state.date);
    // 5: RangeCalendar -> .multi_date
    try std.testing.expectEqual(@as(usize, 2), kids[5].control_state.multi_date.len);
    try std.testing.expectEqualStrings("2026-12-02", kids[5].control_state.multi_date[1]);
    // 6: SwatchPicker -> .color
    try std.testing.expectEqualStrings("#ff00aa", kids[6].control_state.color);
    // The manifest gives a value neither to this Slider nor to a Toggle.
    try std.testing.expect(kids[7].control_state == .none);
    try std.testing.expect(kids[8].control_state == .none);
}

const TestAnswers = struct {
    host: ?*MockHost = null,
    count: usize = 0,
    last_id: u64 = 0,
    last: [32]u8 = undefined,
    last_len: usize = 0,
    destroyed: usize = 0,
    next_call: ?types.Call = null,

    fn onAnswer(ctx: ?*anyopaque, call_id: u64, response_wire: []const u8) void {
        const self: *TestAnswers = @ptrCast(@alignCast(ctx.?));
        self.count += 1;
        self.last_id = call_id;
        self.last_len = @min(response_wire.len, self.last.len);
        @memcpy(self.last[0..self.last_len], response_wire[0..self.last_len]);
        if (self.next_call) |*call| {
            defer self.next_call = null;
            emitTestCall(self.host.?, call) catch {};
        }
    }

    fn onDestroy(ctx: ?*anyopaque) callconv(.c) void {
        const self: *TestAnswers = @ptrCast(@alignCast(ctx.?));
        self.destroyed += 1;
    }
};

fn emitTestCall(host: *MockHost, call: *const types.Call) Allocator.Error!void {
    var enc = wire.Encoder.init(host.allocator);
    defer enc.deinit();
    try enc.writeCall(call);
    host.emitCallWire(enc.buf.items);
}

/// `{"ok":true}` as the value of a promise.
const ok_answer = "\x00\x0b\x00\x00\x00{\"ok\":true}";

test "MockHost sends a call of a page to the client, and the first answer to the page" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    const tab_id = try host.createTab(null, null);

    var replaced = TestAnswers{};
    try host.setCallHook(.{ .zig = .{ .func = TestAnswers.onAnswer, .ctx = &replaced, .destroy_ctx = TestAnswers.onDestroy } });
    var answers = TestAnswers{};
    try host.setCallHook(.{ .zig = .{ .func = TestAnswers.onAnswer, .ctx = &answers, .destroy_ctx = TestAnswers.onDestroy } });
    try std.testing.expectEqual(@as(usize, 1), replaced.destroyed);

    try emitTestCall(host, &.{
        .id = 7,
        .tab_id = tab_id,
        .origin = "https://app.example",
        .has_user_activation = true,
        .target = "fyre.clipboard",
        .method = "read",
        .argument_json = "{}",
    });
    try std.testing.expectEqual(@as(usize, 1), recorder.countOf(.call));
    try std.testing.expectEqual(tab_id, recorder.events.items[0].tab_id);
    var dec = wire.Decoder.init(recorder.events.items[0].payload);
    var call = try dec.readCall(allocator);
    defer call.deinit(allocator);
    try std.testing.expectEqualStrings("fyre.clipboard", call.target);

    host.respondCallWire(8, ok_answer); // Nobody has asked.
    host.respondCallWire(7, "\x09"); // Not an answer.
    host.respondCallWire(7, ok_answer ++ "\x00"); // Bytes left over.
    try std.testing.expectEqual(@as(usize, 0), answers.count);

    host.respondCallWire(7, ok_answer);
    host.respondCallWire(7, ok_answer);
    try std.testing.expectEqual(@as(usize, 1), answers.count);
    try std.testing.expectEqual(@as(u64, 7), answers.last_id);
    try std.testing.expectEqualStrings(ok_answer, answers.last[0..answers.last_len]);

    // A page that does not exist cannot call.
    try emitTestCall(host, &.{ .id = 9, .tab_id = 999, .target = "deleteDraft" });
    try std.testing.expectEqual(@as(usize, 1), recorder.countOf(.call));

    host.shutdown();
    try std.testing.expectEqual(@as(usize, 1), answers.destroyed);
    try emitTestCall(host, &.{ .id = 10, .tab_id = tab_id, .target = "deleteDraft" });
    try std.testing.expectEqual(@as(usize, 1), recorder.countOf(.call));
}

test "MockHost gives a page the answers to its calls when it comes back" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    var answers = TestAnswers{};
    try host.setCallHook(.{ .zig = .{ .func = TestAnswers.onAnswer, .ctx = &answers } });
    const tab_id = try host.createTab(null, null);
    _ = try host.loadVML(tab_id, "https://app.example/", "<Text>One</Text>", false);
    for ([_]u64{ 1, 2, 3 }) |id| try emitTestCall(host, &.{ .id = id, .tab_id = tab_id, .target = "upload" });
    _ = try host.loadVML(tab_id, "https://app.example/two", "<Text>Two</Text>", false);
    host.respondCallWire(2, ok_answer);
    host.respondCallWire(1, ok_answer);
    host.respondCallWire(1, ok_answer);
    try std.testing.expectEqual(0, answers.count);
    host.goHistory(tab_id, -1);
    try std.testing.expectEqual(2, answers.count);
    host.respondCallWire(3, ok_answer);
    try std.testing.expectEqual(3, answers.count);

    // When the engine drops the page, it is gone.
    try emitTestCall(host, &.{ .id = 4, .tab_id = tab_id, .target = "upload" });
    try emitTestCall(host, &.{ .id = 5, .tab_id = tab_id, .target = "upload" });
    host.goHistory(tab_id, 1);
    host.respondCallWire(4, ok_answer);
    const start = recorder.events.items.len;
    host.notifyMemoryPressure(1);
    const heard = try requestsSince(&recorder, start, tab_id);
    defer allocator.free(heard);
    try std.testing.expectEqualStrings("C5", heard);
    host.goHistory(tab_id, -1);
    host.respondCallWire(5, ok_answer);
    try std.testing.expectEqual(3, answers.count);
}

test "MockHost keeps the answer to a call that comes while the engine brings the page back" {
    const app = try TestApp.open("<Text/>");
    defer app.close();
    var answers = TestAnswers{};
    try app.host.setCallHook(.{ .zig = .{ .func = TestAnswers.onAnswer, .ctx = &answers } });
    try emitTestCall(app.host, &.{ .id = 1, .tab_id = app.tab_id, .target = "upload" });
    app.go("/next");
    app.answers_later = true;
    app.go("/send");
    // The client hears that `/send` does not come. By then, the step has begun.
    app.when_nothing_loads = struct {
        fn run(self: *TestApp) void {
            self.host.respondCallWire(1, ok_answer);
        }
    }.run;
    app.host.goHistory(app.tab_id, -1);
    try std.testing.expectEqual(1, answers.count);
}

test "MockHost drops the answer to a call if the page is gone" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    var answers = TestAnswers{};
    try host.setCallHook(.{ .zig = .{ .func = TestAnswers.onAnswer, .ctx = &answers } });
    const tab_id = try host.createTab(null, null);
    const other_tab = try host.createTab(null, null);
    _ = try host.loadVML(tab_id, "https://app.example/", "<Text>One</Text>", false);

    try emitTestCall(host, &.{ .id = 1, .tab_id = tab_id, .target = "deleteDraft" });
    try emitTestCall(host, &.{ .id = 2, .tab_id = other_tab, .target = "deleteDraft" });
    _ = try host.loadVMLWithHint(tab_id, "https://app.example/two", "<Text>Two</Text>", .replace, false);
    host.respondCallWire(1, ok_answer);
    try std.testing.expectEqual(@as(usize, 0), answers.count);

    host.respondCallWire(2, ok_answer);
    try std.testing.expectEqual(@as(usize, 1), answers.count);

    try emitTestCall(host, &.{ .id = 3, .tab_id = tab_id, .target = "deleteDraft" });
    host.closeTab(tab_id, false);
    host.respondCallWire(3, ok_answer);
    try std.testing.expectEqual(@as(usize, 1), answers.count);
}

/// What `recorder` has heard of a tab since its event number `start`: `d` and `c` for a dialog and a call, `D` and `C`
/// if one is cancelled, each with its ID, and `r` for a commit.
fn requestsSince(recorder: *TestEventRecorder, start: usize, tab_id: types.TabID) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(recorder.allocator);
    for (recorder.events.items[start..]) |event| {
        if (event.tab_id != tab_id) continue;
        switch (event.kind) {
            .render_commit => try out.append(recorder.allocator, 'r'),
            .dialog_request, .call => {
                const id = std.mem.readInt(u64, event.payload[0..8], .little);
                try out.print(recorder.allocator, "{c}{d}", .{ @as(u8, if (event.kind == .call) 'c' else 'd'), id });
            },
            .request_cancelled => {
                var dec = wire.Decoder.init(event.payload);
                const cancelled = try dec.readRequestCancelled();
                try dec.expectEnd();
                try std.testing.expectEqual(tab_id, cancelled.tab_id);
                try out.print(recorder.allocator, "{c}{d}", .{ @as(u8, if (cancelled.kind == .call) 'C' else 'D'), cancelled.id });
            },
            else => {},
        }
    }
    return out.toOwnedSlice(recorder.allocator);
}

fn emitTestDialog(host: *MockHost, tab_id: types.TabID, id: u64) Allocator.Error!void {
    var enc = wire.Encoder.init(host.allocator);
    defer enc.deinit();
    try enc.writeDialogRequest(&.{ .id = id, .tab_id = tab_id, .kind = .confirm, .origin = "https://app.example", .message = "Sure?" });
    host.emitDialogWire(enc.buf.items);
}

test "MockHost cancels the calls and dialogs of a page that is gone" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    try host.registerRoute("/two", "<Text>Two</Text>", false);
    const tab_id = try host.createTab(null, null);
    const other_tab = try host.createTab(null, null);
    _ = try host.loadVML(tab_id, "/one", "<Text>One</Text>", false);

    const Leave = enum { navigate, reload, history, load, close, stay, fail };
    const cases = [_]struct { leave: Leave, expected: []const u8 }{
        .{ .leave = .stay, .expected = "c1d1d2c2r" },
        .{ .leave = .fail, .expected = "c1d1d2c2" },
        // The calls of a page that waits in the history go on.
        .{ .leave = .navigate, .expected = "c1d1d2c2D1r" },
        .{ .leave = .reload, .expected = "c1d1d2c2D1C2r" },
        .{ .leave = .history, .expected = "c1d1d2c2D1r" },
        .{ .leave = .load, .expected = "c1d1d2c2D1r" },
        .{ .leave = .close, .expected = "c1d1d2c2D1C2" },
    };
    var answered: usize = 0;
    for (cases) |case| {
        errdefer std.debug.print("{t}\n", .{case.leave});
        const start = recorder.events.items.len;
        try emitTestCall(host, &.{ .id = 1, .tab_id = tab_id, .target = "fyre.filePicker", .method = "pick" });
        try emitTestDialog(host, tab_id, 1);
        try emitTestDialog(host, tab_id, 2);
        try emitTestCall(host, &.{ .id = 2, .tab_id = tab_id, .target = "deleteDraft" });
        host.respondCallWire(1, ok_answer);
        host.respondDialog(2, &.{ .accepted = true }, null);
        host.respondDialog(2, &.{ .accepted = true }, null);
        answered += 1;

        switch (case.leave) {
            .stay => host.requestResync(tab_id),
            .fail => host.navigate(tab_id, "/missing", .none),
            .navigate => host.navigate(tab_id, "/two", .none),
            .reload => host.reload(tab_id),
            .history => host.goHistory(tab_id, -1),
            .load => _ = try host.loadVML(tab_id, "/three", "<Text>Three</Text>", false),
            .close => host.closeTab(tab_id, false),
        }
        const heard = try requestsSince(&recorder, start, tab_id);
        defer allocator.free(heard);
        try std.testing.expectEqualStrings(case.expected, heard);

        // Now an answer only counts if the page is still there.
        host.respondDialog(1, &.{ .accepted = true }, null);
        host.respondCallWire(2, ok_answer);
        if (case.leave == .stay or case.leave == .fail) answered += 1;
        try std.testing.expectEqual(answered, host.recorded_dialogs.items.len);
    }
    const others = try requestsSince(&recorder, 0, other_tab);
    defer allocator.free(others);
    try std.testing.expectEqualStrings("", others);
}

test "MockHost does not cancel a call that the client has not heard of" {
    const Client = struct {
        host: *MockHost,
        cancelled: std.ArrayList(u64) = .empty,

        fn onEvent(ctx: ?*anyopaque, kind: EventKind, tab_id: types.TabID, payload: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (kind) {
                .call => {
                    // The second one waits behind this one.
                    std.debug.assert(std.mem.readInt(u64, payload[0..8], .little) == 1);
                    emitTestCall(self.host, &.{ .id = 2, .tab_id = tab_id, .target = "deleteDraft" }) catch {};
                    self.host.emitEvent(.call, tab_id, "broken");
                    self.host.closeTab(tab_id, false);
                },
                .request_cancelled => self.cancelled.append(std.testing.allocator, std.mem.readInt(u64, payload[9..17], .little)) catch {},
                else => {},
            }
        }
    };
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    var client = Client{ .host = host };
    defer client.cancelled.deinit(allocator);
    try host.setDelegate(.{ .zig = .{ .func = Client.onEvent, .ctx = &client } });
    host.start();
    const tab_id = try host.createTab(null, null);
    try emitTestCall(host, &.{ .id = 1, .tab_id = tab_id, .target = "deleteDraft" });
    try std.testing.expectEqualSlices(u64, &.{1}, client.cancelled.items);
}

test "MockHost survives running out of memory while a page with a call goes away" {
    try expectSurvivesOutOfMemory(struct {
        fn run(host: *MockHost, tab_id: types.TabID) void {
            emitTestCall(host, &.{ .id = 1, .tab_id = tab_id, .target = "deleteDraft" }) catch {};
            emitTestDialog(host, tab_id, 2) catch {};
            _ = host.loadVML(tab_id, "/two", "<Text>Two</Text>", false) catch {};
            emitTestCall(host, &.{ .id = 3, .tab_id = tab_id, .target = "deleteDraft" }) catch {};
            host.closeTab(tab_id, false);
        }
    }.run);
}

test "MockHost lets a client answer at once, and a page call again when it hears the answer" {
    const allocator = std.testing.allocator;
    const Client = struct {
        host: ?*MockHost = null,

        fn onEvent(ctx: ?*anyopaque, kind: EventKind, _: types.TabID, payload: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (kind != .call) return;
            const call_id = std.mem.readInt(u64, payload[0..8], .little);
            self.host.?.respondCallWire(call_id, ok_answer);
        }
    };
    var client = Client{};
    const host = try MockHost.create(allocator, .programmatic, "swiftui", .{ .zig = .{ .func = Client.onEvent, .ctx = &client } });
    defer host.destroy();
    client.host = host;
    host.start();
    const tab_id = try host.createTab(null, null);

    var answers = TestAnswers{
        .host = host,
        .next_call = .{ .id = 2, .tab_id = tab_id, .target = "deleteDraft" },
    };
    try host.setCallHook(.{ .zig = .{ .func = TestAnswers.onAnswer, .ctx = &answers } });
    try emitTestCall(host, &.{ .id = 1, .tab_id = tab_id, .target = "deleteDraft" });
    try std.testing.expectEqual(@as(usize, 2), answers.count);
    try std.testing.expectEqual(@as(u64, 2), answers.last_id);
}

test "MockHost survives running out of memory during a call" {
    try expectSurvivesOutOfMemory(struct {
        fn run(host: *MockHost, tab_id: types.TabID) void {
            var answers = TestAnswers{};
            host.setCallHook(.{ .zig = .{ .func = TestAnswers.onAnswer, .ctx = &answers } }) catch {};
            emitTestCall(host, &.{ .id = 1, .tab_id = tab_id, .origin = "https://app.example", .target = "fyre.share", .method = "share" }) catch {};
            host.respondCallWire(1, "\x01\x0f\x00\x00\x00NotAllowedError\x06\x00\x00\x00No tap");
            host.setCallHook(.none) catch {};
        }
    }.run);
}

test "MockHost DevTools / MCP lifecycle defaults, custom ports, IPv6, stop, and shutdown auto-stop" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();

    // Initially inactive
    {
        const bytes = try host.query(allocator, .devtools_info, 0);
        defer allocator.free(bytes);
        var dec = wire.Decoder.init(bytes);
        var info = try dec.readDevToolsInfo(allocator);
        defer info.deinit(allocator);
        try std.testing.expect(!info.active);
        try std.testing.expectEqualStrings("", info.inspector_url);
        try std.testing.expectEqualStrings("", info.frontend_url);
        try std.testing.expectEqualStrings("", info.mcp_url);
        try std.testing.expectEqual(@as(u16, 0), info.port);
    }

    // Start with defaults (empty host -> 127.0.0.1, port 0 -> 9222, enable_mcp=false)
    {
        const bytes = try host.startDevTools(allocator, &.{ .enabled = true, .host = "", .port = 0, .enable_mcp = false, .mcp_port = 0 });
        defer allocator.free(bytes);
        var dec = wire.Decoder.init(bytes);
        var info = try dec.readDevToolsInfo(allocator);
        defer info.deinit(allocator);
        try std.testing.expect(info.active);
        try std.testing.expectEqualStrings("ws://127.0.0.1:9222/devtools/page/1", info.inspector_url);
        try std.testing.expectEqualStrings("http://127.0.0.1:9222/", info.frontend_url);
        try std.testing.expectEqualStrings("", info.mcp_url);
        try std.testing.expectEqual(@as(u16, 9222), info.port);
    }

    // Start with MCP enabled + default mcp_port -> 9223
    {
        const bytes = try host.startDevTools(allocator, &.{ .enabled = true, .host = "", .port = 0, .enable_mcp = true, .mcp_port = 0 });
        defer allocator.free(bytes);
        var dec = wire.Decoder.init(bytes);
        var info = try dec.readDevToolsInfo(allocator);
        defer info.deinit(allocator);
        try std.testing.expectEqualStrings("http://127.0.0.1:9223/mcp", info.mcp_url);
    }

    // Custom host + custom ports
    {
        const bytes = try host.startDevTools(allocator, &.{ .enabled = true, .host = "localhost", .port = 9333, .enable_mcp = true, .mcp_port = 9444 });
        defer allocator.free(bytes);
        var dec = wire.Decoder.init(bytes);
        var info = try dec.readDevToolsInfo(allocator);
        defer info.deinit(allocator);
        try std.testing.expectEqualStrings("ws://localhost:9333/devtools/page/1", info.inspector_url);
        try std.testing.expectEqualStrings("http://localhost:9333/", info.frontend_url);
        try std.testing.expectEqualStrings("http://localhost:9444/mcp", info.mcp_url);
        try std.testing.expectEqual(@as(u16, 9333), info.port);
    }

    // IPv6 host properly bracketed
    {
        const bytes = try host.startDevTools(allocator, &.{ .enabled = true, .host = "::1", .port = 9222, .enable_mcp = true, .mcp_port = 9223 });
        defer allocator.free(bytes);
        var dec = wire.Decoder.init(bytes);
        var info = try dec.readDevToolsInfo(allocator);
        defer info.deinit(allocator);
        try std.testing.expectEqualStrings("ws://[::1]:9222/devtools/page/1", info.inspector_url);
        try std.testing.expectEqualStrings("http://[::1]:9223/mcp", info.mcp_url);
    }

    // enabled=false deactivates cleanly
    {
        const bytes = try host.startDevTools(allocator, &.{ .enabled = false });
        defer allocator.free(bytes);
        var dec = wire.Decoder.init(bytes);
        var info = try dec.readDevToolsInfo(allocator);
        defer info.deinit(allocator);
        try std.testing.expect(!info.active);
        try std.testing.expectEqual(@as(u16, 0), info.port);
    }

    // Re-start then stopDevTools()
    {
        const bytes = try host.startDevTools(allocator, &.{ .enabled = true, .enable_mcp = true });
        allocator.free(bytes);
        host.stopDevTools();

        const qbytes = try host.query(allocator, .devtools_info, 0);
        defer allocator.free(qbytes);
        var dec = wire.Decoder.init(qbytes);
        var info = try dec.readDevToolsInfo(allocator);
        defer info.deinit(allocator);
        try std.testing.expect(!info.active);
        try std.testing.expectEqualStrings("", info.mcp_url);
    }

    // Re-start then shutdown() -> auto-stops DevTools and rejects startDevTools while shutdown
    {
        const bytes = try host.startDevTools(allocator, &.{ .enabled = true, .enable_mcp = true });
        allocator.free(bytes);
        host.shutdown();

        const qbytes = try host.query(allocator, .devtools_info, 0);
        defer allocator.free(qbytes);
        var dec = wire.Decoder.init(qbytes);
        var info = try dec.readDevToolsInfo(allocator);
        defer info.deinit(allocator);
        try std.testing.expect(!info.active);
        try std.testing.expectEqual(@as(u16, 0), info.port);

        try std.testing.expectError(error.HostShutdown, host.startDevTools(allocator, &.{ .enabled = true }));
    }
}

test "each start of the server for MCP has a new token, and without MCP there is none" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    const Token = struct {
        fn expect(bytes: []const u8, last: ?*[32]u8) !void {
            var dec = wire.Decoder.init(bytes);
            var info = try dec.readDevToolsInfo(allocator);
            defer info.deinit(allocator);
            const old = last orelse return std.testing.expectEqualStrings("", info.bearer_token);
            try std.testing.expectEqual(64, info.bearer_token.len);
            var token: [32]u8 = undefined;
            _ = try std.fmt.hexToBytes(&token, info.bearer_token);
            try std.testing.expect(!std.mem.eql(u8, old, &token));
            old.* = token;
        }
    };
    var last = std.mem.zeroes([32]u8);
    for ([_]bool{ true, true, false, true }) |has_mcp| {
        const started = try host.startDevTools(allocator, &.{ .enable_mcp = has_mcp });
        defer allocator.free(started);
        try Token.expect(started, if (has_mcp) &last else null);
        const asked = try host.query(allocator, .devtools_info, 0);
        defer allocator.free(asked);
        try std.testing.expectEqualSlices(u8, started, asked);
    }
    host.stopDevTools();
    const stopped = try host.query(allocator, .devtools_info, 0);
    defer allocator.free(stopped);
    try Token.expect(stopped, null);
}

test "only this computer can reach the servers of a debug build" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    const started = try host.startDevTools(allocator, &.{ .host = " [::1] ", .port = 9333 });
    defer allocator.free(started);
    var dec = wire.Decoder.init(started);
    var info = try dec.readDevToolsInfo(allocator);
    defer info.deinit(allocator);
    try std.testing.expectEqualStrings("http://[::1]:9333/", info.frontend_url);
    for ([_][]const u8{ "0.0.0.0", "::", "[::]", "192.168.1.20", "127.0.0.2", "app.example", "localhost.evil.example", "127.0.0.1.evil.example", "127.0.0.1:80", "[::1", "0" }) |address| {
        errdefer std.debug.print("with {s}\n", .{address});
        try std.testing.expectError(error.InvalidArgument, host.startDevTools(allocator, &.{ .host = address }));
    }
    // The servers from before still run.
    const asked = try host.query(allocator, .devtools_info, 0);
    defer allocator.free(asked);
    try std.testing.expectEqualSlices(u8, started, asked);
    // Whoever wants none can say anything.
    allocator.free(try host.startDevTools(allocator, &.{ .enabled = false, .host = "0.0.0.0" }));
}

test "the servers of a debug build survive running out of memory" {
    try expectSurvivesOutOfMemory(struct {
        fn run(host: *MockHost, _: types.TabID) void {
            const started = host.startDevTools(host.allocator, &.{ .enable_mcp = true }) catch return;
            host.allocator.free(started);
        }
    }.run);
}

test "MockHost multi-threaded concurrent manifest replacement, hooks, and DevTools toggles" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    const tab_id = try host.createTab(null, null);
    var answers = std.atomic.Value(usize).init(0);
    const Hooks = struct {
        fn onAnswer(ctx: ?*anyopaque, _: u64, _: []const u8) void {
            const count: *std.atomic.Value(usize) = @ptrCast(@alignCast(ctx.?));
            _ = count.fetchAdd(1, .monotonic);
        }
    };
    try host.setCallHook(.{ .zig = .{ .func = Hooks.onAnswer, .ctx = &answers } });
    // All workers answer these calls, and each call gets one answer.
    for (0..25) |i| try emitTestCall(host, &.{ .id = i, .tab_id = tab_id, .target = "ping" });

    const Worker = struct {
        host: *MockHost,
        tab_id: types.TabID,
        alloc: Allocator,
        id: usize,

        fn run(w: @This()) void {
            var elems = [_]types.ElementDefinitionSpec{
                .{ .tag_name = "ConcurrentControl", .form_role = .control, .control_state_schema = .numeric },
            };
            const m = types.DialectManifest{
                .dialect = "swiftui",
                .elements = &elems,
                .modifiers = &.{"padding"},
                .capability_ids = &.{"haptics"},
            };
            for (0..25) |i| {
                w.host.registerDialectManifest(&m) catch {};
                w.host.respondCallWire(i, ok_answer);
                emitTestCall(w.host, &.{ .id = 1000 * (w.id + 1) + i, .tab_id = w.tab_id, .target = "ping" }) catch {};
                if ((i + w.id) % 2 == 0) {
                    if (w.host.startDevTools(w.alloc, &.{ .enabled = true, .port = @intCast(9220 + w.id), .enable_mcp = true }) catch null) |b| {
                        w.alloc.free(b);
                    }
                } else {
                    w.host.stopDevTools();
                }
                if (w.host.query(w.alloc, .dialect_manifest, 0) catch null) |b| w.alloc.free(b);
                if (w.host.query(w.alloc, .devtools_info, 0) catch null) |b| w.alloc.free(b);
            }
        }
    };

    var threads: [4]std.Thread = undefined;
    for (0..4) |t| {
        threads[t] = try std.Thread.spawn(.{}, Worker.run, .{Worker{
            .host = host,
            .tab_id = tab_id,
            .alloc = allocator,
            .id = t,
        }});
    }
    for (&threads) |*th| th.join();
    try std.testing.expectEqual(@as(usize, 25), answers.load(.monotonic));
}

test "MockHost: parseEnvelope <FontFace> node_id, <link media>, edit_revision echo, UTF-16 clamping, AST cache, text fast-path, input ring cap, transactional OOM" {
    const allocator = std.testing.allocator;

    // 1. commitVML extracts <FontFace> with originating node_id, honors <link media="..."> reactively,
    //    caches VSS ASTs across hover/focus, and skips style diff on text-only edits without :empty!
    {
        var rec = TestEventRecorder{ .allocator = allocator };
        defer rec.deinit();

        const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{
            .func = TestEventRecorder.onEvent,
            .ctx = &rec,
        } });
        defer host.destroy();
        host.start();

        try host.registerStylesheet(
            "/styles/wide.vss",
            "text/swiftui+vss",
            "Button { padding(32); } Button:hover { opacity(0.7); }",
            false,
        );
        try host.registerStylesheet(
            "/styles/base.vss",
            "text/swiftui+vss",
            "Link { foregroundStyle(.blue); } Title { font(.title); }",
            false,
        );

        const tab_id = try host.createTab(null, null);
        // Start with narrow viewport so <link media="(min-width: 600px)"> does NOT match initially.
        host.setViewport(tab_id, .{ .width = 375, .height = 812, .scale_factor = 3, .refresh_rate_hz = 60 });

        const vml =
            \\<vml>
            \\  <head>
            \\    <title>Envelope Test</title>
            \\    <FontFace family="BrandSans" src="https://cdn.example.com/brand.woff2" weight="600" />
            \\    <link rel="stylesheet" href="/styles/base.vss" />
            \\    <link rel="stylesheet" href="/styles/wide.vss" media="(min-width: 600px)" />
            \\  </head>
            \\  <body>
            \\    <VStack>
            \\      <Title>Heading</Title>
            \\      <Link destination="/about">About</Link>
            \\      <Button><Text>Go</Text></Button>
            \\      <TextField value="hi 🔥" />
            \\    </VStack>
            \\  </body>
            \\</vml>
        ;
        const c1 = (try host.loadVML(tab_id, "https://fyre.local/env", vml, true)).?;
        defer allocator.free(c1);

        // Verify CRANE_EVENT_FONT_FACE emitted with originating <FontFace> node_id > 0!
        try std.testing.expectEqual(@as(usize, 1), rec.countOf(.font_face));
        var saw_ff = false;
        for (rec.events.items) |ev| {
            if (ev.kind == .font_face) {
                var dec = wire.Decoder.init(ev.payload);
                var ff = try dec.readFontFacePayload(allocator);
                defer ff.deinit(allocator);
                try std.testing.expectEqual(tab_id, ev.tab_id);
                try std.testing.expectEqual(tab_id, ff.tab_id);
                try std.testing.expect(ff.node_id > 0);
                try std.testing.expectEqualStrings("BrandSans", ff.family);
                try std.testing.expectEqualStrings("https://cdn.example.com/brand.woff2", ff.src_url.?);
                saw_ff = true;
            }
        }
        try std.testing.expect(saw_ff);

        // Inspect initial tree: <Title> and <Link> styled, <Button> NOT yet styled by wide.vss!
        var button_id: types.NodeID = 0;
        var text_node_id: types.NodeID = 0;
        var textfield_id: types.NodeID = 0;
        {
            const tw = try host.query(allocator, .tab_tree, tab_id);
            defer allocator.free(tw);
            var dec = wire.Decoder.init(tw);
            var body = try dec.readSubtreeNode(allocator);
            defer body.deinit(allocator);
            const root = &body.children[0];
            try std.testing.expectEqualStrings("VStack", root.tag_name);
            try std.testing.expectEqualStrings("Title", root.children[0].tag_name);
            try std.testing.expectEqualStrings("font(.title)", root.children[0].resolved_style_statements.?[0]);
            try std.testing.expectEqualStrings("Link", root.children[1].tag_name);
            try std.testing.expectEqualStrings("foregroundStyle(.blue)", root.children[1].resolved_style_statements.?[0]);
            button_id = root.children[2].id;
            text_node_id = root.children[2].children[0].children[0].id;
            textfield_id = root.children[3].id;
            try std.testing.expect(root.children[2].resolved_style_statements == null or root.children[2].resolved_style_statements.?.len == 0);
        }

        // Resize viewport to 800px -> <link media="(min-width: 600px)"> activates reactively!
        host.setViewport(tab_id, .{ .width = 800, .height = 600, .scale_factor = 2, .refresh_rate_hz = 60 });
        {
            const tw = try host.query(allocator, .tab_tree, tab_id);
            defer allocator.free(tw);
            var dec = wire.Decoder.init(tw);
            var root = try dec.readSubtreeNode(allocator);
            defer root.deinit(allocator);
            try std.testing.expectEqualStrings("padding(32)", root.children[0].children[2].resolved_style_statements.?[0]);
        }

        // Verify VSS AST cache hits on hover (zero re-parses: misses unchanged, hits strictly increases!)
        const misses_before_hover = host.ast_cache.misses.load(.monotonic);
        const hits_before_hover = host.ast_cache.hits.load(.monotonic);
        const hover_ev = types.InputEvent{ .hover = .{ .node_id = button_id, .is_hovering = true } };
        host.dispatchInput(tab_id, &hover_ev, null);
        try std.testing.expectEqual(misses_before_hover, host.ast_cache.misses.load(.monotonic));
        try std.testing.expect(host.ast_cache.hits.load(.monotonic) > hits_before_hover);

        // Text-only fast path: set_text without :empty rules emits ONLY the set_text commit (NO extra VSS diff commit!)
        const commits_before_text = rec.countOf(.render_commit);
        const text_ops = [_]types.RenderOp{.{ .set_text = .{ .node_id = text_node_id, .text = "Updated" } }};
        const tc = (try host.emitOpsSlice(tab_id, &text_ops, null, null, true)).?;
        defer allocator.free(tc);
        try std.testing.expectEqual(commits_before_text + 1, rec.countOf(.render_commit));

        // edit_control echoes edit_revision in set_control_state.acknowledged_edit_revision
        // AND UTF-16 clamping keeps selection_end=5 for "hi 🔥" (3 ASCII + 2 UTF-16 surrogates = 5)!
        const edit_ev = types.InputEvent{ .edit_control = .{
            .node_id = textfield_id,
            .state = .{ .text = .{ .value = "hi 🔥", .selection_start = 3, .selection_end = 99 } },
            .edit_revision = 42,
        } };
        host.dispatchInput(tab_id, &edit_ev, null);
        var saw_ack = false;
        for (rec.events.items) |ev| {
            if (ev.kind == .render_commit) {
                var cdec = wire.Decoder.init(ev.payload);
                var commit = try cdec.readRenderCommit(allocator);
                defer commit.deinit(allocator);
                for (commit.ops) |op| {
                    if (op == .set_control_state and op.set_control_state.node_id == textfield_id) {
                        try std.testing.expectEqual(@as(u64, 42), op.set_control_state.acknowledged_edit_revision);
                        try std.testing.expectEqual(@as(?i32, 3), op.set_control_state.state.text.selection_start);
                        try std.testing.expectEqual(@as(?i32, 5), op.set_control_state.state.text.selection_end);
                        saw_ack = true;
                    }
                }
            }
        }
        try std.testing.expect(saw_ack);
    }

    // 2. recorded_inputs bounded ring caps cleanly at MAX_RECORDED_INPUTS (4,096) with FIFO eviction!
    {
        const host = try MockHost.create(allocator, .programmatic, "swiftui", .none);
        defer host.destroy();
        host.start();
        const tab_id = try host.createTab(null, null);
        for (0..(MAX_RECORDED_INPUTS + 25)) |i| {
            const ev = types.InputEvent{ .activate = @as(types.NodeID, i + 1) };
            host.dispatchInput(tab_id, &ev, null);
        }
        const q = try host.query(allocator, .recorded_inputs, 0);
        defer allocator.free(q);
        var dec = wire.Decoder.init(q);
        const count = try dec.readU32();
        try std.testing.expectEqual(@as(u32, MAX_RECORDED_INPUTS), count);
        _ = try dec.readU64(); // tab_id of oldest surviving entry
        var first_ev = try dec.readInputEvent(allocator);
        defer first_ev.deinit(allocator);
        // First 25 entries evicted -> oldest surviving node_id is 26!
        try std.testing.expectEqual(@as(types.NodeID, 26), first_ev.activate);
    }

    // 3. Transactional commitVML & setDelegate OOM safety under FailingAllocator (0 leaks, 0 double-frees, prior state intact!)
    {
        var fail_idx: usize = 0;
        while (true) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(allocator, .{ .fail_index = std.math.maxInt(usize) });
            const host = try MockHost.create(fa.allocator(), .local_vml, "swiftui", .none);
            defer host.destroy();
            host.start();
            const tab_id = try host.createTab(null, null);
            const init_c = (try host.loadVML(tab_id, "https://fyre.local/init", "<VStack><Text>Initial</Text></VStack>", true)).?;
            fa.allocator().free(init_c);

            // Inject OOM at `fail_idx` relative to current allocation count during second commitVML!
            const base_allocs = fa.alloc_index;
            fa.fail_index = base_allocs + fail_idx;
            const res = host.loadVML(
                tab_id,
                "https://fyre.local/second",
                "<vml><head><style type=\"text/swiftui+vss\">Text { padding(8); }</style></head><body><VStack><Text>Second</Text></VStack></body></vml>",
                true,
            );
            // Restore allocator for verification and teardown.
            fa.fail_index = std.math.maxInt(usize);
            if (res) |maybe_wire| {
                if (maybe_wire) |w| fa.allocator().free(w);
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                // Prior tree and sequence MUST remain 100% untouched on OOM!
                const tw = try host.query(allocator, .tab_tree, tab_id);
                defer allocator.free(tw);
                var dec = wire.Decoder.init(tw);
                var root = try dec.readSubtreeNode(allocator);
                defer root.deinit(allocator);
                try std.testing.expectEqualStrings("Initial", root.children[0].children[0].children[0].text_value);

                host.mutex.lock();
                const seq_after_oom = host.tabs.getPtr(tab_id).?.peekNextSequence();
                host.mutex.unlock();
                try std.testing.expectEqual(@as(u64, 2), seq_after_oom);
            }
        }
        try std.testing.expect(fail_idx > 15);
    }
}

/// Compares the resolved statements of the first child of the first element of the page. Null stands for none at all.
fn expectFirstChildStyles(host: *MockHost, tab_id: types.TabID, expected: ?[]const []const u8) !void {
    const allocator = std.testing.allocator;
    const tree = try host.query(allocator, .tab_tree, tab_id);
    defer allocator.free(tree);
    var dec = wire.Decoder.init(tree);
    var root = try dec.readSubtreeNode(allocator);
    defer root.deinit(allocator);

    const statements = root.children[0].children[0].resolved_style_statements;
    try std.testing.expectEqual(expected == null, statements == null);
    if (expected) |list| {
        try std.testing.expectEqual(list.len, statements.?.len);
        for (list, statements.?) |a, b| try std.testing.expectEqualStrings(a, b);
    }
}

test "MockHost resolves style attributes on a page without a stylesheet" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    const tab_id = try host.createTab(null, null);
    const url = "https://app.example/";

    const body = "<VStack><Image style=\"frame(width: attr(w)).resizable()\" w=\"40\"/></VStack>";
    const expected = [_][]const u8{ "frame(width: 40)", "resizable()" };
    _ = try host.loadVML(tab_id, url, "<vml><head><style>Text { bold(); }</style></head><body>" ++ body ++ "</body></vml>", false);
    try expectFirstChildStyles(host, tab_id, &expected);
    _ = try host.loadVML(tab_id, url, body, false);
    try expectFirstChildStyles(host, tab_id, &expected);

    // The statements follow the attributes, also when the last style goes away and a new one comes.
    _ = try host.loadVML(tab_id, url, "<VStack><Text id=\"a\">A</Text></VStack>", false);
    try expectFirstChildStyles(host, tab_id, null);

    const tree = try host.query(allocator, .tab_tree, tab_id);
    defer allocator.free(tree);
    var dec = wire.Decoder.init(tree);
    var root = try dec.readSubtreeNode(allocator);
    defer root.deinit(allocator);
    const text_id = root.children[0].children[0].id;

    const set = types.RenderOp{ .set_attribute = .{ .node_id = text_id, .name = "style", .value = "bold()" } };
    const remove = types.RenderOp{ .remove_attribute = .{ .node_id = text_id, .name = "style" } };
    _ = try host.emitOpsSlice(tab_id, &.{set}, null, null, false);
    try expectFirstChildStyles(host, tab_id, &.{"bold()"});
    _ = try host.emitOpsSlice(tab_id, &.{remove}, null, null, false);
    try expectFirstChildStyles(host, tab_id, &.{});
    _ = try host.emitOpsSlice(tab_id, &.{set}, null, null, false);
    try expectFirstChildStyles(host, tab_id, &.{"bold()"});
}

test "MockHost takes away the styles that came from a value when its element is hidden" {
    const allocator = std.testing.allocator;
    // With :has(), the engine styles the whole page again, and otherwise only what depends on the element.
    for ([_][]const u8{ "", "Form:has([value^=s]) { form(); }" }) |has_rule| {
        var rec = TestEventRecorder{ .allocator = allocator };
        defer rec.deinit();
        const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &rec } });
        defer host.destroy();
        host.start();
        try host.registerDialectManifest(&vml_custom_elements.test_manifest);
        const tab_id = try host.createTab(null, null);
        const page = try std.fmt.allocPrint(allocator, "<vml><head><style>TextField[value^=s] {{ begins(); value(attr(value)); }}" ++
            "TextField[value] + Text {{ next(); }} {s}</style></head>" ++
            "<body><Form><TextField value=\"s3cret\"/><Text>A</Text></Form></body></vml>", .{has_rule});
        defer allocator.free(page);
        _ = try host.loadVML(tab_id, "https://app.example/", page, false);
        const field = try firstChildID(host, tab_id);

        const expectStyles = struct {
            fn run(h: *MockHost, tab: types.TabID, is_seen: bool, has_form_rule: bool) !void {
                var root = (try h.tabs.getPtr(tab).?.page.tree.materialize(std.testing.allocator)).?;
                defer root.deinit(std.testing.allocator);
                const form = &root.children[0];
                const expected = [_][]const []const u8{ &.{"form()"}, &.{ "begins()", "value(\"s3cret\")" }, &.{"next()"} };
                for ([_]*const types.SubtreeNode{ form, &form.children[0], &form.children[1] }, expected, 0..) |node, styles, i| {
                    const applies = is_seen and (i > 0 or has_form_rule);
                    try std.testing.expectEqualDeep(if (applies) styles else &.{}, node.resolved_style_statements.?);
                }
            }
        }.run;
        const has_form_rule = has_rule.len > 0;
        const set = struct {
            fn hidden(id: types.NodeID, value: []const u8) types.RenderOp {
                return .{ .set_attribute = .{ .node_id = id, .name = "hidden", .value = value } };
            }
        }.hidden;
        try expectStyles(host, tab_id, true, has_form_rule);
        _ = try host.emitOpsSlice(tab_id, &.{set(field, "")}, null, null, false);
        try expectStyles(host, tab_id, false, has_form_rule);
        _ = try host.emitOpsSlice(tab_id, &.{set(field, "false")}, null, null, false);
        try expectStyles(host, tab_id, true, has_form_rule);
        _ = try host.emitOpsSlice(tab_id, &.{set(field, "true")}, null, null, false);
        try expectStyles(host, tab_id, false, has_form_rule);
        _ = try host.emitOpsSlice(tab_id, &.{.{ .remove_attribute = .{ .node_id = field, .name = "hidden" } }}, null, null, false);
        try expectStyles(host, tab_id, true, has_form_rule);
        // The control itself keeps its value.
        try std.testing.expectEqualStrings("s3cret", host.tabs.getPtr(tab_id).?.page.tree.nodes.get(field).?.control_state.text.value);
    }
}

test "MockHost keeps the stylesheet of an open page when the network goes away" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    try host.registerStylesheet("/app.vss", "text/swiftui+vss", "Text { bold(); }", false);
    const tab_id = try host.createTab(null, null);
    _ = try host.loadVML(tab_id, "https://app.example/", "<vml><head><link rel=\"stylesheet\" href=\"/app.vss\"/></head>" ++
        "<body><VStack><Text style=\"padding(8)\">A</Text></VStack></body></vml>", false);

    host.setSimulatedOffline(true);
    var params = [_]types.KeyValue{.{ .key = "color-scheme", .value = "dark" }};
    host.setClientProfile(tab_id, &.{ .params = &params }, null);
    try expectFirstChildStyles(host, tab_id, &.{ "bold()", "padding(8)" });
}

test "MockHost applies a stylesheet that answers after its page" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    const tab_id = try host.createTab(null, null);
    _ = try host.loadVML(tab_id, "https://app.example/", "<vml><head><link rel=\"stylesheet\" href=\"/late.vss\"/></head>" ++
        "<body><VStack><Text>A</Text></VStack></body></vml>", false);
    try host.registerStylesheet("/late.vss", "text/vss", "Text { bold(); }", false);
    host.setViewport(tab_id, .{ .width = 400, .height = 800 });
    try expectFirstChildStyles(host, tab_id, &.{"bold()"});
}

test "MockHost applies a <style> only while its media query matches" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    const style = "<style type=\"text/swiftui+vss\" media=\"(prefers-color-scheme: dark)\">Text { foregroundStyle(.white); }</style>";
    const pages = [_][]const u8{
        "<vml><head>" ++ style ++ "</head><body><VStack><Text>A</Text></VStack></body></vml>",
        "<vml><body><VStack><Text>A</Text></VStack>" ++ style ++ "</body></vml>",
        style ++ "<VStack><Text>A</Text></VStack>",
    };
    for (pages) |page| {
        errdefer std.debug.print("{s}\n", .{page});
        const tab_id = try host.createTab(null, null);
        _ = try host.loadVML(tab_id, "https://app.example/", page, false);
        try expectFirstChildStyles(host, tab_id, &.{});
        for ([_][]const u8{ "dark", "light" }, [_][]const []const u8{ &.{"foregroundStyle(.white)"}, &.{} }) |scheme, expected| {
            var params = [_]types.KeyValue{.{ .key = "color-scheme", .value = scheme }};
            host.setClientProfile(tab_id, &.{ .params = &params }, null);
            try expectFirstChildStyles(host, tab_id, expected);
        }
    }
}

test "MockHost leaves out a stylesheet while its element is disabled" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    try host.registerStylesheet("/a.vss", "text/vss", "Text { a(); }", false);
    const tab_id = try host.createTab(null, null);

    const link = "<link rel=\"stylesheet\" href=\"/a.vss\"";
    const pages = [_]struct { head: []const u8 = "", body: []const u8 = "", applies: bool }{
        .{ .head = link ++ "/>", .applies = true },
        .{ .head = link ++ " disabled=\"\"/>", .applies = false },
        .{ .head = link ++ " disabled=\"false\"/>", .applies = true },
        .{ .head = "<style disabled=\"disabled\">Text { a(); }</style>", .applies = false },
        .{ .head = "<style disabled=\"0\">Text { a(); }</style>", .applies = true },
        .{ .body = link ++ " disabled=\"true\"/>", .applies = false },
        .{ .body = "<style disabled=\"\">Text { a(); }</style>", .applies = false },
        .{ .body = "<style>Text { a(); }</style>", .applies = true },
    };
    for (pages) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case.head, case.body });
        const page = try std.fmt.allocPrint(allocator, "<vml><head><style>Text {{ always(); }}</style>{s}</head>" ++
            "<body><VStack><Text>A</Text></VStack>{s}</body></vml>", .{ case.head, case.body });
        defer allocator.free(page);
        _ = try host.loadVML(tab_id, "https://app.example/", page, false);
        var root = (try host.tabs.getPtr(tab_id).?.page.tree.materialize(allocator)).?;
        defer root.deinit(allocator);
        const styles = root.children[0].children[0].resolved_style_statements.?;
        try std.testing.expectEqual(@as(usize, if (case.applies) 2 else 1), styles.len);
    }

    // A script switches between two themes. No old rule stays, whether the stylesheet came with the page or not.
    _ = try host.loadVML(tab_id, "https://app.example/", "<vml><body><VStack><Text>A</Text></VStack>" ++
        "<style>Text { light(); }</style><style disabled=\"\">Text { dark(); }</style></body></vml>", false);
    const body = host.tabs.getPtr(tab_id).?.page.tree.nodes.get(host.tabs.getPtr(tab_id).?.page.tree.root_id.?).?;
    const light = body.child_ids.items[1];
    const dark = body.child_ids.items[2];
    const steps = [_]struct { ops: []const types.RenderOp, expected: []const []const u8 }{
        .{ .ops = &.{}, .expected = &.{"light()"} },
        .{ .ops = &.{
            .{ .set_attribute = .{ .node_id = light, .name = "disabled", .value = "" } },
            .{ .remove_attribute = .{ .node_id = dark, .name = "disabled" } },
        }, .expected = &.{"dark()"} },
        .{ .ops = &.{.{ .set_attribute = .{ .node_id = light, .name = "disabled", .value = "false" } }}, .expected = &.{ "light()", "dark()" } },
        .{ .ops = &.{.{ .set_text = .{ .node_id = dark + 1, .text = "Text { night(); }" } }}, .expected = &.{ "light()", "night()" } },
        .{ .ops = &.{.{ .remove_node = light }}, .expected = &.{"night()"} },
    };
    for (steps, 0..) |step, i| {
        errdefer std.debug.print("step {d}\n", .{i});
        _ = try host.emitOpsSlice(tab_id, step.ops, null, null, false);
        try expectFirstChildStyles(host, tab_id, step.expected);
    }
}

/// What the client has heard about the last page that was shown.
const ShownPage = struct {
    commit: types.RenderCommit,
    navigation: types.NavigationEvent,

    fn deinit(self: *ShownPage) void {
        self.commit.deinit(std.testing.allocator);
        self.navigation.deinit(std.testing.allocator);
    }

    fn last(recorder: *TestEventRecorder) !ShownPage {
        const event = recorder.events.getLast();
        try std.testing.expectEqual(EventKind.navigation, event.kind);
        var dec = wire.Decoder.init(event.payload);
        var navigation = try dec.readNavigationEvent(std.testing.allocator);
        errdefer navigation.deinit(std.testing.allocator);
        try dec.expectEnd();
        return .{ .commit = try expectLastDocument(recorder), .navigation = navigation };
    }

    fn root(self: *const ShownPage) *const types.SubtreeNode {
        return &self.commit.ops[0].reset_document.root;
    }
};

/// Goes through the history, and says whether the page has waited there.
fn traverse(host: *MockHost, recorder: *TestEventRecorder, tab_id: types.TabID, delta: i64) !bool {
    const count = recorder.countOf(.navigation);
    host.goHistory(tab_id, delta);
    try std.testing.expectEqual(count + 1, recorder.countOf(.navigation));
    var shown = try ShownPage.last(recorder);
    defer shown.deinit();
    return shown.navigation.is_restored;
}

const form_page = "<vml><head><title>Form</title><style>TextField:focus { focused(); } TextField:hover { hovered(); }" ++
    "@media (prefers-color-scheme: dark) { TextField { dark(); } }</style></head>" ++
    "<body><VStack><TextField/><Toggle isOn=\"false\"/></VStack></body></vml>";

test "MockHost brings back the page that the user has left, with the same elements and what was typed" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    try host.registerDialectManifest(&vml_custom_elements.test_manifest);
    try host.registerRoute("/form", form_page, false);
    try host.registerRoute("/help", "<Text>Help</Text>", false);
    const tab_id = try host.createTab("https://app.example/form", null);
    var first = try ShownPage.last(&recorder);
    defer first.deinit();
    try std.testing.expect(!first.navigation.is_restored);
    const field = first.root().children[0].children[0].id;

    for (1..3) |revision| {
        host.dispatchInput(tab_id, &.{ .edit_control = .{ .node_id = field, .state = .{ .text = .{ .value = "tea" } }, .edit_revision = revision } }, null);
    }
    host.dispatchInput(tab_id, &.{ .focus = field }, null);
    host.dispatchInput(tab_id, &.{ .hover = .{ .node_id = field, .is_hovering = true } }, null);
    const states = types.InteractionStates;
    _ = try host.emitOpsSlice(tab_id, &.{
        .{ .set_interaction_states = .{ .node_id = field, .states = states.focus | states.hover | states.active } },
        .{ .insert_subtree = .{ .parent_id = first.root().id, .previous_sibling_id = null, .node = .{ .id = 500, .kind = .element, .tag_name = "Divider" } } },
    }, null, null, false);

    host.navigate(tab_id, "https://app.example/help", .none);
    // Nothing reaches the page while it waits, and the client hears nothing about it.
    const start = recorder.events.items.len;
    host.dispatchInput(tab_id, &.{ .edit_control = .{ .node_id = field, .state = .{ .text = .{ .value = "coffee" } }, .edit_revision = 3 } }, null);
    host.dispatchInput(tab_id, &.{ .focus = null }, null);
    host.dispatchInput(tab_id, &.{ .hover = .{ .node_id = field, .is_hovering = false } }, null);
    var dark = [_]types.KeyValue{.{ .key = "color-scheme", .value = "dark" }};
    host.setClientProfile(tab_id, &.{ .params = &dark }, null);
    try std.testing.expectEqual(start, recorder.events.items.len);

    // No route is asked, and no network is needed.
    try host.registerFailingRoute("/form", 500, "Gone", false);
    host.setSimulatedOffline(true);
    host.goHistory(tab_id, -1);
    var back = try ShownPage.last(&recorder);
    defer back.deinit();
    try std.testing.expect(back.navigation.is_restored);
    try std.testing.expectEqual(types.NavigationKind.committed, back.navigation.kind);
    try std.testing.expectEqual(@as(i32, 0), back.navigation.entry_index);
    try std.testing.expectEqualStrings(first.navigation.entry_key, back.navigation.entry_key);
    try std.testing.expectEqualStrings("https://app.example/form", back.navigation.url);
    try std.testing.expectEqualStrings("Form", back.navigation.title.?);

    const document = &back.commit.ops[0].reset_document;
    try std.testing.expectEqualStrings("https://app.example/form", document.url);
    try std.testing.expect(document.is_from_cache);
    try std.testing.expectEqual(first.root().id, back.root().id);
    try std.testing.expectEqual(@as(types.NodeID, 500), back.root().children[0].id);
    const restored = &back.root().children[1].children[0];
    try std.testing.expectEqual(field, restored.id);
    try std.testing.expectEqualStrings("tea", restored.control_state.text.value);
    // It still has the focus, but nobody points at it or presses it any more. Its styles fit the new profile.
    try std.testing.expectEqual(states.focus, restored.interaction_states);
    try std.testing.expectEqual(@as(usize, 2), restored.resolved_style_statements.?.len);
    try std.testing.expectEqualStrings("dark()", restored.resolved_style_statements.?[0]);
    try std.testing.expectEqualStrings("focused()", restored.resolved_style_statements.?[1]);
    try std.testing.expectEqual(@as(usize, 2), back.commit.ops.len);
    try std.testing.expectEqual(field, back.commit.ops[1].set_control_state.node_id);
    try std.testing.expectEqualStrings("tea", back.commit.ops[1].set_control_state.state.text.value);
    try std.testing.expectEqual(@as(u64, 2), back.commit.ops[1].set_control_state.acknowledged_edit_revision);

    // The page says again that it needs the pointer, and it goes on as before.
    var events = recorder.events.items.len - 1;
    while (recorder.events.items[events].kind != .render_commit) events -= 1;
    try std.testing.expectEqual(EventKind.hover, recorder.events.items[events + 1].kind);
    host.dispatchInput(tab_id, &.{ .edit_control = .{ .node_id = field, .state = .{ .text = .{ .value = "teapot" } }, .edit_revision = 3 } }, null);

    try std.testing.expect(try traverse(host, &recorder, tab_id, 1));
    try std.testing.expect(try traverse(host, &recorder, tab_id, -1));
    var again = try ShownPage.last(&recorder);
    defer again.deinit();
    try std.testing.expectEqualStrings("teapot", again.root().children[1].children[0].control_state.text.value);
}

fn keptPageCount(host: *MockHost) usize {
    var count: usize = 0;
    var tabs = host.tabs.valueIterator();
    while (tabs.next()) |tab| count += tab.kept_pages.count();
    return count;
}

/// The same address would only replace the page.
fn openPageNumber(host: *MockHost, tab_id: types.TabID, number: usize) void {
    var buffer: [64]u8 = undefined;
    host.navigate(tab_id, std.fmt.bufPrint(&buffer, "https://app.example/?{d}", .{number}) catch unreachable, .none);
}

test "MockHost keeps the last 8 pages of all tabs for ten minutes, and fewer when memory is short" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    try host.registerRoute("/", "<Text>Page</Text>", false);
    const url = "https://app.example/";
    const first = try host.createTab(url, null);
    const second = try host.createTab(url, null);
    for (0..5) |number| openPageNumber(host, first, number);
    for (0..4) |number| openPageNumber(host, second, number);

    // The oldest one had to go. It is built again.
    try std.testing.expectEqual(@as(usize, 8), keptPageCount(host));
    for (0..4) |_| try std.testing.expect(try traverse(host, &recorder, first, -1));
    try std.testing.expect(!(try traverse(host, &recorder, first, -1)));
    for (0..3) |_| try std.testing.expect(try traverse(host, &recorder, second, -1));
    try std.testing.expect(!(try traverse(host, &recorder, second, -1)));

    host.notifyMemoryPressure(0);
    try std.testing.expectEqual(@as(usize, 3), keptPageCount(host));
    try std.testing.expect(try traverse(host, &recorder, second, 1));
    host.notifyMemoryPressure(1);
    try std.testing.expectEqual(@as(usize, 0), keptPageCount(host));
    try std.testing.expect(!(try traverse(host, &recorder, second, -1)));

    // Nobody says that there is enough memory again, so the next pages are kept as before.
    host.advanceClock(1000);
    openPageNumber(host, second, 9);
    host.advanceClock(10 * 60 * 1000 - 1000);
    try std.testing.expect(try traverse(host, &recorder, second, -1));
    host.advanceClock(10 * 60 * 1000 + 1);
    try std.testing.expect(!(try traverse(host, &recorder, second, 1)));
}

test "MockHost keeps a page only as long as its entry in the history" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    const page = "<VStack><Text>Page</Text></VStack>";
    const url = "https://app.example/";
    try host.registerRoute("/", page, false);

    const Step = union(enum) { open, reload, hint: types.PresentationHint, back, forward, remove_root, close };
    const cases = [_]struct { steps: []const Step, kept: usize, back_is_restored: ?bool }{
        .{ .steps = &.{.open}, .kept = 1, .back_is_restored = true },
        // The pages ahead go when the user opens something else after "back".
        .{ .steps = &.{ .open, .open, .back, .back }, .kept = 2, .back_is_restored = null },
        .{ .steps = &.{ .open, .open, .back, .back, .open }, .kept = 1, .back_is_restored = true },
        .{ .steps = &.{ .open, .{ .hint = .replace } }, .kept = 1, .back_is_restored = true },
        .{ .steps = &.{ .open, .{ .hint = .pop_to_root } }, .kept = 0, .back_is_restored = null },
        .{ .steps = &.{ .open, .reload }, .kept = 1, .back_is_restored = true },
        .{ .steps = &.{ .open, .back, .reload, .forward }, .kept = 1, .back_is_restored = true },
        .{ .steps = &.{ .remove_root, .open }, .kept = 0, .back_is_restored = false },
        .{ .steps = &.{ .open, .close }, .kept = 0, .back_is_restored = null },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const tab_id = try host.createTab(url, null);
        for (case.steps, 0..) |step, number| {
            switch (step) {
                .open => openPageNumber(host, tab_id, number),
                .hint => |hint| _ = try host.loadVMLWithHint(tab_id, url, page, hint, false),
                .back => try std.testing.expect(try traverse(host, &recorder, tab_id, -1)),
                .forward => try std.testing.expect(try traverse(host, &recorder, tab_id, 1)),
                .remove_root => {
                    const root_id = host.tabs.getPtr(tab_id).?.page.tree.root_id.?;
                    _ = try host.emitOpsSlice(tab_id, &.{.{ .remove_node = root_id }}, null, null, false);
                },
                .close => host.closeTab(tab_id, false),
                .reload => {
                    const old_root = host.tabs.getPtr(tab_id).?.page.tree.root_id.?;
                    host.reload(tab_id);
                    var shown = try ShownPage.last(&recorder);
                    defer shown.deinit();
                    try std.testing.expect(!shown.navigation.is_restored);
                    try std.testing.expect(shown.root().id != old_root);
                },
            }
        }
        try std.testing.expectEqual(case.kept, keptPageCount(host));
        if (case.back_is_restored) |expected| try std.testing.expectEqual(expected, try traverse(host, &recorder, tab_id, -1));
        host.closeTab(tab_id, false);
        try std.testing.expectEqual(@as(usize, 0), keptPageCount(host));
    }

    // The entry goes when the history gets too long.
    const tab_id = try host.createTab(url, null);
    const oldest = host.tabs.getPtr(tab_id).?;
    for (0..MAX_HISTORY_ENTRIES + 2) |number| openPageNumber(host, tab_id, number);
    try std.testing.expectEqual(MAX_HISTORY_ENTRIES, oldest.history.items.len);
    try std.testing.expectEqual(MAX_KEPT_PAGES, keptPageCount(host));
}

test "MockHost survives running out of memory while it keeps pages and brings them back" {
    try expectSurvivesOutOfMemory(struct {
        fn run(host: *MockHost, tab_id: types.TabID) void {
            _ = host.loadVML(tab_id, "https://app.example/news", offline_page, false) catch {};
            _ = host.loadVML(tab_id, "https://app.example/form", form_page, false) catch {};
            const tab = host.tabs.getPtr(tab_id).?;
            for ([_]i64{ -1, 1 }) |delta| {
                host.goHistory(tab_id, delta);
                // The tab is either on its new page or still on the old one, and ready for the next step.
                std.debug.assert(tab.navigation == null);
                std.debug.assert(keptPageCount(host) < @max(1, tab.history.items.len));
            }
            host.notifyMemoryPressure(1);
        }
    }.run);
}

test "MockHost keeps pages while several threads go through the history" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    try host.registerRoute("/form", form_page, false);
    const url = "https://app.example/form";
    var tab_ids: [2]types.TabID = undefined;
    for (&tab_ids) |*tab_id| tab_id.* = try host.createTab(url, null);

    const Worker = struct {
        fn run(h: *MockHost, tabs: [2]types.TabID, seed: u64) void {
            var random = std.Random.DefaultPrng.init(seed);
            for (0..80) |_| {
                const tab_id = tabs[random.random().uintLessThan(usize, 2)];
                // Some of these entries are in the history, some outside of it, and some nowhere.
                var buffers: [2][16]u8 = undefined;
                var keys: [2][]const u8 = undefined;
                for (&keys, &buffers) |*key, *buffer| {
                    key.* = std.fmt.bufPrint(buffer, "entry-{d}", .{random.random().uintLessThan(u8, 100)}) catch unreachable;
                }
                switch (random.random().uintLessThan(u8, 12)) {
                    0, 1 => h.navigate(tab_id, "https://app.example/form", .none),
                    2, 3 => h.goHistory(tab_id, -1),
                    4 => h.goHistory(tab_id, 1),
                    5 => h.reload(tab_id),
                    6 => h.notifyMemoryPressure(random.random().uintLessThan(u8, 2)),
                    7, 8 => h.returnToEntry(tab_id, keys[0], "https://app.example/form", keys[1..]),
                    9 => h.forgetEntry(tab_id, keys[0]),
                    10 => _ = h.changeAddress(tab_id, "/form?page=2", .push, .{}) catch {},
                    else => h.setViewport(tab_id, .{ .width = random.random().float(f64) * 400, .height = 800 }),
                }
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, Worker.run, .{ host, tab_ids, i });
    for (&threads) |*thread| thread.join();

    try std.testing.expect(keptPageCount(host) <= MAX_KEPT_PAGES);
    for (tab_ids) |tab_id| {
        const tab = host.tabs.getPtr(tab_id).?;
        try std.testing.expectEqual(null, tab.navigation);
        try std.testing.expect(!tab.kept_pages.contains(tab.page.number));
        for (tab.kept_pages.keys()) |number| try std.testing.expect(tab.countEntriesOf(number) > 0);
        host.closeTab(tab_id, false);
    }
    try std.testing.expectEqual(@as(usize, 0), keptPageCount(host));
}

/// The scroll commands since event `start`, as `to NAME X Y` and `row NAME`, with a `page` in front for each document. The
/// name of an element is in its attribute `n`.
fn scrollsSince(recorder: *TestEventRecorder, host: *MockHost, tab_id: types.TabID, start: *usize) ![]u8 {
    const allocator = recorder.allocator;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const nodes = &host.tabs.getPtr(tab_id).?.page.tree.nodes;
    for (recorder.events.items[start.*..]) |event| {
        if (event.kind != .render_commit) continue;
        var dec = wire.Decoder.init(event.payload);
        var commit = try dec.readRenderCommit(allocator);
        defer commit.deinit(allocator);
        for (commit.ops) |op| switch (op) {
            .reset_document => try out.appendSlice(allocator, "page "),
            .scroll_to => |s| {
                try std.testing.expect(!s.animated);
                try out.print(allocator, "to {s} {d} {d} ", .{ nodes.get(s.node_id).?.attributes.get("n").?, s.x, s.y });
            },
            .scroll_into_view => |s| {
                try std.testing.expect(!s.animated and s.anchor == .top);
                try out.print(allocator, "row {s} ", .{nodes.get(s.node_id).?.attributes.get("n").?});
            },
            else => {},
        };
    }
    start.* = recorder.events.items.len;
    return out.toOwnedSlice(allocator);
}

/// The element with this name in its attribute `n`
fn named(host: *MockHost, tab_id: types.TabID, name: []const u8) types.NodeID {
    var nodes = host.tabs.getPtr(tab_id).?.page.tree.nodes.valueIterator();
    while (nodes.next()) |node| {
        if (node.attributes.get("n")) |n| if (std.mem.eql(u8, n, name)) return node.id;
    }
    return 0;
}

/// A scroll view, and a list whose rows have no `id`
fn scrollPage(allocator: Allocator, rows: usize) ![]u8 {
    var page: std.ArrayList(u8) = .empty;
    errdefer page.deinit(allocator);
    try page.appendSlice(allocator, "<VStack><ScrollView n=\"main\" id=\"main\"><Text n=\"text\">A</Text></ScrollView><List n=\"list\"><Section><Text>Header</Text>");
    for (0..rows) |i| try page.print(allocator, "<HStack n=\"{d}\"/>", .{i});
    try page.appendSlice(allocator, "</Section></List></VStack>");
    return page.toOwnedSlice(allocator);
}

test "MockHost scrolls every view back to where the user has left it" {
    const allocator = std.testing.allocator;
    const url = "https://app.example/orders";
    const Report = struct { view: []const u8, y: f64, end: f64 = 5000, by_user: bool = false, first_row: ?[]const u8 = null };
    const Action = union(enum) {
        report: Report,
        /// A layout without any news
        notify,
        /// The user opens another page and comes back. The engine still has the page, or it builds it again.
        leave_and_return: enum { kept, built_again },
        reload,
        add_rows: struct { usize, usize },
        remove: []const u8,
        page_scrolls: []const u8,
        resync,
    };
    const Step = struct { does: Action, expected: []const u8 = "" };
    const Case = struct { name: []const u8, rows: usize = 30, rows_after: ?usize = null, steps: []const Step };
    const left_at_row_20 = Step{ .does = .{ .report = .{ .view = "list", .y = 900, .by_user = true, .first_row = "20" } } };
    const left_at_300 = Step{ .does = .{ .report = .{ .view = "main", .y = 300, .by_user = true } } };
    const cases = [_]Case{
        .{ .name = "nothing was scrolled", .steps = &.{.{ .does = .{ .leave_and_return = .built_again }, .expected = "page " }} },
        // From the inside to the outside, so from the end of the page to its start
        .{ .name = "both kinds", .steps = &.{ left_at_300, left_at_row_20, .{ .does = .{ .leave_and_return = .built_again }, .expected = "page row 20 to main 0 300 " } } },
        .{ .name = "both kinds on the same page", .steps = &.{ left_at_300, left_at_row_20, .{ .does = .{ .leave_and_return = .kept }, .expected = "page row 20 to main 0 300 " } } },
        // A reload is no "back", but it leaves the page and builds it again, too.
        .{ .name = "a reload", .steps = &.{
            left_at_300,
            left_at_row_20,
            .{ .does = .reload, .expected = "page row 20 to main 0 300 " },
            .{ .does = .{ .report = .{ .view = "main", .y = 0, .end = 100 } } },
            .{ .does = .{ .report = .{ .view = "main", .y = 0, .end = 5000 } }, .expected = "to main 0 300 " },
            .{ .does = .{ .report = .{ .view = "main", .y = 40, .by_user = true } } },
            .{ .does = .reload, .expected = "page to main 0 40 " },
        } },
        .{ .name = "a reload before the row is there", .rows_after = 10, .steps = &.{
            left_at_row_20,
            .{ .does = .reload, .expected = "page " },
            .{ .does = .{ .report = .{ .view = "list", .y = 0, .end = 100 } } },
            .{ .does = .reload, .expected = "page " },
            .{ .does = .{ .add_rows = .{ 10, 30 } }, .expected = "row 20 " },
        } },
        .{ .name = "beyond the end and before the start", .steps = &.{
            .{ .does = .{ .report = .{ .view = "main", .y = 5080 } } },
            .{ .does = .{ .report = .{ .view = "list", .y = -60 } } },
            .{ .does = .{ .leave_and_return = .kept }, .expected = "page to list 0 0 to main 0 5000 " },
        } },
        // At the start of a list, there can be a header above the first row.
        .{ .name = "a list at its start", .steps = &.{
            .{ .does = .{ .report = .{ .view = "list", .y = 0, .first_row = "0" } } },
            .{ .does = .{ .leave_and_return = .built_again }, .expected = "page to list 0 0 " },
        } },
        .{ .name = "a row that is out of date or not in the list", .steps = &.{
            left_at_row_20,
            .{ .does = .{ .report = .{ .view = "list", .y = 700 } } },
            .{ .does = .{ .leave_and_return = .built_again }, .expected = "page to list 0 700 " },
            .{ .does = .{ .report = .{ .view = "list", .y = 800, .by_user = true, .first_row = "text" } } },
            .{ .does = .{ .leave_and_return = .built_again }, .expected = "page to list 0 800 " },
            .{ .does = .{ .report = .{ .view = "list", .y = 600, .by_user = true, .first_row = "nowhere" } } },
            .{ .does = .{ .leave_and_return = .built_again }, .expected = "page to list 0 600 " },
        } },
        .{
            .name = "the content is still too short",
            .steps = &.{
                left_at_300,
                .{ .does = .{ .leave_and_return = .built_again }, .expected = "page to main 0 300 " },
                .{ .does = .{ .report = .{ .view = "main", .y = 0, .end = 100 } } },
                .{ .does = .{ .report = .{ .view = "main", .y = 100, .end = 100 } } },
                .{ .does = .{ .report = .{ .view = "main", .y = 100, .end = 100.5 } } },
                .{ .does = .{ .report = .{ .view = "main", .y = 100, .end = 200 } }, .expected = "to main 0 300 " },
                .{ .does = .{ .report = .{ .view = "main", .y = 200, .end = 200 } } },
                .{ .does = .notify },
                .{ .does = .{ .report = .{ .view = "main", .y = 200, .end = 900 } }, .expected = "to main 0 300 " },
                .{ .does = .{ .report = .{ .view = "main", .y = 300, .end = 900 } } },
                // It is there. What happens now is up to the page and the user.
                .{ .does = .{ .report = .{ .view = "main", .y = 0, .end = 900 } } },
                .{ .does = .{ .report = .{ .view = "main", .y = 0, .end = 5000 } } },
            },
        },
        .{ .name = "a client that still has the views says nothing new", .steps = &.{
            left_at_300,
            .{ .does = .{ .leave_and_return = .kept }, .expected = "page to main 0 300 " },
            .{ .does = .notify },
            .{ .does = .{ .report = .{ .view = "main", .y = 0, .end = 100 } } },
            .{ .does = .{ .report = .{ .view = "main", .y = 0, .end = 5000 } }, .expected = "to main 0 300 " },
        } },
        .{ .name = "the row is missing", .rows_after = 10, .steps = &.{
            left_at_row_20,
            .{ .does = .{ .leave_and_return = .built_again }, .expected = "page " },
            .{ .does = .{ .report = .{ .view = "list", .y = 0, .end = 100 } } },
            .{ .does = .{ .add_rows = .{ 10, 20 } } },
            .{ .does = .{ .add_rows = .{ 20, 21 } }, .expected = "row 20 " },
            .{ .does = .{ .report = .{ .view = "list", .y = 100, .end = 100 } } },
            .{ .does = .{ .add_rows = .{ 21, 30 } } },
            .{ .does = .{ .report = .{ .view = "list", .y = 100, .end = 4000 } }, .expected = "row 20 " },
            .{ .does = .{ .report = .{ .view = "list", .y = 940, .end = 4000, .first_row = "20" } } },
            .{ .does = .{ .report = .{ .view = "list", .y = 940, .end = 5000 } } },
        } },
        .{ .name = "the user scrolls something else", .steps = &.{
            left_at_300,
            .{ .does = .{ .leave_and_return = .built_again }, .expected = "page to main 0 300 " },
            .{ .does = .{ .report = .{ .view = "main", .y = 0, .end = 100 } } },
            .{ .does = .{ .report = .{ .view = "list", .y = 10, .by_user = true } } },
            .{ .does = .{ .report = .{ .view = "main", .y = 0, .end = 5000 } } },
        } },
        .{ .name = "the user scrolls before the row is there", .rows_after = 10, .steps = &.{
            left_at_row_20,
            .{ .does = .{ .leave_and_return = .built_again }, .expected = "page " },
            .{ .does = .{ .report = .{ .view = "main", .y = 10, .by_user = true } } },
            .{ .does = .{ .add_rows = .{ 10, 30 } } },
        } },
        .{ .name = "the page scrolls by itself", .steps = &.{
            left_at_300,
            .{ .does = .{ .leave_and_return = .built_again }, .expected = "page to main 0 300 " },
            .{ .does = .{ .report = .{ .view = "main", .y = 0, .end = 100 } } },
            .{ .does = .{ .page_scrolls = "main" }, .expected = "to main 0 7 " },
            .{ .does = .{ .report = .{ .view = "main", .y = 7, .end = 5000 } } },
        } },
        .{ .name = "the user leaves again before the views are back", .rows_after = 10, .steps = &.{
            left_at_300,
            left_at_row_20,
            .{ .does = .{ .leave_and_return = .built_again }, .expected = "page to main 0 300 " },
            .{ .does = .{ .report = .{ .view = "main", .y = 0, .end = 100 } } },
            .{ .does = .{ .leave_and_return = .kept }, .expected = "page to main 0 300 " },
            .{ .does = .{ .add_rows = .{ 10, 30 } }, .expected = "row 20 " },
        } },
        .{ .name = "the client has missed the commands", .steps = &.{
            left_at_300,
            left_at_row_20,
            .{ .does = .{ .leave_and_return = .kept }, .expected = "page row 20 to main 0 300 " },
            .{ .does = .{ .report = .{ .view = "main", .y = 300 } } },
            .{ .does = .resync, .expected = "page row 20 " },
        } },
        .{ .name = "a script removes the view", .steps = &.{
            left_at_300,
            .{ .does = .{ .leave_and_return = .kept }, .expected = "page to main 0 300 " },
            .{ .does = .{ .report = .{ .view = "main", .y = 0, .end = 100 } } },
            .{ .does = .{ .remove = "main" } },
            .{ .does = .notify },
            .{ .does = .resync, .expected = "page " },
        } },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        var recorder = TestEventRecorder{ .allocator = allocator };
        defer recorder.deinit();
        const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
        defer host.destroy();
        host.start();
        const geometry = try GeometrySnapshot.create(allocator);
        defer geometry.release();
        const tab_id = try host.createTab(null, null);
        try host.setGeometry(tab_id, geometry);
        const page = try scrollPage(allocator, case.rows);
        defer allocator.free(page);
        _ = try host.loadVML(tab_id, url, page, false);
        const other_page = try scrollPage(allocator, case.rows_after orelse case.rows);
        defer allocator.free(other_page);
        try host.registerRoute("/orders", other_page, false);

        var start = recorder.events.items.len;
        for (case.steps, 0..) |step, i| {
            errdefer std.debug.print("step {d}\n", .{i});
            switch (step.does) {
                .report => |report| {
                    const view = named(host, tab_id, report.view);
                    try geometry.updateScroll(view, .{
                        .offset_y = report.y,
                        .content_height = report.end + 400,
                        .viewport_height = 400,
                    }, report.by_user);
                    if (report.first_row) |row| geometry.updateFirstRow(view, named(host, tab_id, row));
                    host.notifyLayoutUpdated(tab_id);
                },
                .notify => host.notifyLayoutUpdated(tab_id),
                .leave_and_return => |how| {
                    _ = try host.loadVML(tab_id, "https://app.example/help", "<Text>Help</Text>", false);
                    start = recorder.events.items.len;
                    if (how == .built_again) {
                        host.notifyMemoryPressure(1);
                        // The server has other rows now.
                        const entry = &host.tabs.getPtr(tab_id).?.history.items[0];
                        allocator.free(entry.vml);
                        entry.vml = try allocator.dupe(u8, other_page);
                    }
                    host.goHistory(tab_id, -1);
                },
                .reload => {
                    const old_root = host.tabs.getPtr(tab_id).?.page.tree.root_id.?;
                    host.reload(tab_id);
                    var shown = try ShownPage.last(&recorder);
                    defer shown.deinit();
                    try std.testing.expect(!shown.navigation.is_restored and shown.root().id != old_root);
                },
                .add_rows => |rows| {
                    const section = host.tabs.getPtr(tab_id).?.page.tree.nodes.get(named(host, tab_id, "0")).?.parent_id.?;
                    for (rows[0]..rows[1]) |row| {
                        var buf: [8]u8 = undefined;
                        const name = try std.fmt.bufPrint(&buf, "{d}", .{row});
                        var attributes = [_]types.KeyValue{.{ .key = "n", .value = name }};
                        const siblings = host.tabs.getPtr(tab_id).?.page.tree.nodes.get(section).?.child_ids.items;
                        _ = try host.emitOpsSlice(tab_id, &.{.{ .insert_subtree = .{
                            .parent_id = section,
                            .previous_sibling_id = siblings[siblings.len - 1],
                            .node = .{ .id = try host.allocateNodeIDs(tab_id, 1), .kind = .element, .tag_name = "HStack", .attributes = &attributes },
                        } }}, null, null, false);
                    }
                },
                .remove => |name| _ = try host.emitOpsSlice(tab_id, &.{.{ .remove_node = named(host, tab_id, name) }}, null, null, false),
                .page_scrolls => |name| {
                    const op = types.RenderOp{ .scroll_to = .{ .node_id = named(host, tab_id, name), .x = 0, .y = 7, .animated = false } };
                    _ = try host.emitOpsSlice(tab_id, &.{op}, null, null, false);
                },
                .resync => host.requestResync(tab_id),
            }
            const actual = try scrollsSince(&recorder, host, tab_id, &start);
            defer allocator.free(actual);
            try std.testing.expectEqualStrings(step.expected, actual);
        }
    }
}

test "MockHost scrolls a page back that comes from outside of the history" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    const geometry = try GeometrySnapshot.create(allocator);
    defer geometry.release();
    const tab_id = try host.createTab(null, null);
    try host.setGeometry(tab_id, geometry);
    const page = try scrollPage(allocator, 30);
    defer allocator.free(page);
    _ = try host.loadVML(tab_id, "https://app.example/inbox", "<Text/>", false);
    _ = try host.loadVML(tab_id, "https://app.example/orders", page, false);
    const main = named(host, tab_id, "main");
    try geometry.updateScroll(main, .{ .offset_y = 300, .content_height = 5400, .viewport_height = 400 }, true);
    const tab = host.tabs.getPtr(tab_id).?;
    const inbox = try allocator.dupe(u8, tab.history.items[0].key);
    defer allocator.free(inbox);
    const orders = try allocator.dupe(u8, tab.history.items[1].key);
    defer allocator.free(orders);

    // The engine still has the page, or it builds it again.
    for ([_]bool{ true, false }) |is_kept| {
        host.returnToEntry(tab_id, inbox, "https://app.example/inbox", &.{});
        _ = try host.loadVML(tab_id, "https://app.example/mail", "<Text/>", false);
        try std.testing.expectEqual(null, tab.indexOf(tab.entryWithKey(orders).?.id));
        if (!is_kept) host.notifyMemoryPressure(1);
        var start = recorder.events.items.len;
        host.returnToEntry(tab_id, orders, "https://app.example/orders", &.{});
        const actual = try scrollsSince(&recorder, host, tab_id, &start);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings("page to main 0 300 ", actual);
        try std.testing.expectEqual(is_kept, main == named(host, tab_id, "main"));
    }
}

test "MockHost shares the positions with the client until both are done" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    const geometry = try GeometrySnapshot.create(allocator);
    const first = try host.createTab("https://app.example/", null);
    const second = try host.createTab(null, null);
    try std.testing.expectError(error.NoSuchTab, host.setGeometry(999, geometry));
    try host.setGeometry(first, geometry);
    try host.setGeometry(first, geometry);
    try host.setGeometry(second, geometry);
    try std.testing.expectEqual(@as(usize, 3), geometry.refcount.load(.monotonic));
    try host.setGeometry(second, null);
    // The client is done first. The tab still has it, and frees it.
    geometry.release();
    host.notifyLayoutUpdated(first);
    _ = try host.loadVML(first, "https://app.example/help", "<Text/>", false);
    host.closeTab(first, false);
}

test "MockHost survives running out of memory while it remembers positions" {
    try expectSurvivesOutOfMemory(struct {
        fn run(host: *MockHost, tab_id: types.TabID) void {
            const geometry = GeometrySnapshot.create(std.testing.allocator) catch return;
            defer geometry.release();
            host.setGeometry(tab_id, geometry) catch return;
            const page = scrollPage(std.testing.allocator, 3) catch return;
            defer std.testing.allocator.free(page);
            _ = host.loadVML(tab_id, "https://app.example/orders", page, false) catch return;
            for ([_][]const u8{ "main", "list" }) |name| {
                const view = named(host, tab_id, name);
                geometry.updateScroll(view, .{ .offset_y = 90, .content_height = 900, .viewport_height = 400 }, true) catch return;
                geometry.updateFirstRow(view, named(host, tab_id, "2"));
            }
            _ = host.loadVML(tab_id, "https://app.example/help", "<Text/>", false) catch return;
            host.goHistory(tab_id, -1);
            _ = host.changeAddress(tab_id, "/orders?page=2", .push, .{}) catch return;
            host.goHistory(tab_id, -1);
            const main = named(host, tab_id, "main");
            for ([_]f64{ 410, 600 }) |height| {
                geometry.updateScroll(main, .{ .offset_y = 1, .content_height = height, .viewport_height = 400 }, false) catch return;
                host.notifyLayoutUpdated(tab_id);
            }
            host.requestResync(tab_id);
            host.reload(tab_id);
        }
    }.run);
}

test "MockHost knows the state of an element from the attributes that the manifest names" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    try host.registerDialectManifest(&vml_custom_elements.test_manifest);
    try host.registerStylesheet("/a.vss", "text/vss", ":disabled { disabled(); } :enabled { enabled(); } :checked { checked(); }" ++
        " :invalid { invalid(); } :placeholder-shown { placeholder(); }", false);
    const tab_id = try host.createTab(null, null);

    const disabled = types.InteractionStates.disabled;
    const checked = types.InteractionStates.checked;
    const Look = struct { styles: []const u8 = "enabled()", states: u32 = 0 };
    const cases = [_]struct { tag: []const u8, attribute: []const u8, value: []const u8, look: Look, without: Look = .{} }{
        // `disabled` counts for every element, and the manifest can name more.
        .{ .tag = "Unknown", .attribute = "disabled", .value = "", .look = .{ .styles = "disabled()", .states = disabled } },
        .{ .tag = "Button", .attribute = "disabled", .value = "true", .look = .{ .styles = "disabled()", .states = disabled } },
        .{ .tag = "Button", .attribute = "IsEnabled", .value = "False", .look = .{ .styles = "disabled()", .states = disabled } },
        .{ .tag = "Button", .attribute = "IsEnabled", .value = "false", .look = .{ .styles = "disabled()", .states = disabled } },
        .{ .tag = "Button", .attribute = "IsEnabled", .value = "True", .look = .{} },
        .{ .tag = "Unknown", .attribute = "IsEnabled", .value = "False", .look = .{} },
        // `aria-disabled` disables an element exactly as `disabled` does (client-spec 10.4).
        .{ .tag = "Unknown", .attribute = "aria-disabled", .value = "true", .look = .{ .styles = "disabled()", .states = disabled } },
        .{ .tag = "Button", .attribute = "aria-disabled", .value = "false", .look = .{} },
        .{ .tag = "Button", .attribute = "aria-disabled", .value = "", .look = .{} },
        .{ .tag = "Button disabled=\"false\" IsEnabled=\"True\"", .attribute = "aria-disabled", .value = "true", .look = .{ .styles = "disabled()", .states = disabled } },
        .{ .tag = "Button disabled=\"\"", .attribute = "aria-disabled", .value = "false", .look = .{ .styles = "disabled()", .states = disabled }, .without = .{ .styles = "disabled()", .states = disabled } },
        .{ .tag = "Tab", .attribute = "selected", .value = "selected", .look = .{ .styles = "enabled() checked()" } },
        .{ .tag = "Tab", .attribute = "selected", .value = "0", .look = .{} },
        .{ .tag = "Row", .attribute = "checked", .value = "True", .look = .{ .styles = "enabled() checked()", .states = checked } },
        .{ .tag = "Row", .attribute = "selected", .value = "", .look = .{} },
        .{ .tag = "Unknown", .attribute = "checked", .value = "", .look = .{} },
        // Without a value, a value of a control says true (VML 3.4).
        .{ .tag = "Toggle", .attribute = "isOn", .value = "", .look = .{ .styles = "enabled() checked()", .states = checked } },
        .{ .tag = "TextField", .attribute = "required", .value = "", .look = .{ .styles = "enabled() invalid()" } },
        .{ .tag = "TextField", .attribute = "required", .value = "false", .look = .{} },
        .{ .tag = "TextField", .attribute = "required", .value = "maybe", .look = .{} },
        .{ .tag = "TextField", .attribute = "aria-invalid", .value = "true", .look = .{} },
        // A placeholder is a text and not a boolean attribute.
        .{ .tag = "TextField", .attribute = "prompt", .value = "0", .look = .{ .styles = "enabled() placeholder()" } },
        .{ .tag = "TextBox", .attribute = "PlaceholderText", .value = "Name", .look = .{ .styles = "enabled() placeholder()" } },
        .{ .tag = "TextBox", .attribute = "PlaceholderText", .value = "", .look = .{} },
        .{ .tag = "TextBox", .attribute = "placeholder", .value = "Name", .look = .{} },
        // These mean the same for every control, but not for other elements.
        .{ .tag = "SecureField", .attribute = "required", .value = "true", .look = .{ .styles = "enabled() invalid()" } },
        .{ .tag = "Tab", .attribute = "required", .value = "true", .look = .{} },
        // Nobody can enter anything that is missing here.
        .{ .tag = "TextField required=\"\"", .attribute = "readonly", .value = "", .look = .{}, .without = .{ .styles = "enabled() invalid()" } },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} {s}={s}\n", .{ case.tag, case.attribute, case.value });
        const expectLook = struct {
            fn run(node: *const types.SubtreeNode, look: Look) !void {
                const styles = try std.mem.join(std.testing.allocator, " ", node.resolved_style_statements.?);
                defer std.testing.allocator.free(styles);
                try std.testing.expectEqualStrings(look.styles, styles);
                try std.testing.expectEqual(look.states, node.interaction_states);
            }
        }.run;
        const page = try std.fmt.allocPrint(allocator, "<vml><head><link rel=\"stylesheet\" href=\"/a.vss\"/></head>" ++
            "<body><{s} {s}=\"{s}\"/></body></vml>", .{ case.tag, case.attribute, case.value });
        defer allocator.free(page);
        _ = try host.loadVML(tab_id, "https://app.example/", page, false);
        // Right in the first frame, and also when a script changes the attribute.
        var first = try expectLastDocument(&recorder);
        defer first.deinit(allocator);
        const node = &first.ops[0].reset_document.root.children[0];
        try expectLook(node, case.look);
        const changes = [_]types.RenderOp{
            .{ .remove_attribute = .{ .node_id = node.id, .name = case.attribute } },
            .{ .set_attribute = .{ .node_id = node.id, .name = case.attribute, .value = case.value } },
        };
        for (changes, [_]Look{ case.without, case.look }) |change, look| {
            _ = try host.emitOpsSlice(tab_id, &.{change}, null, null, false);
            var root = (try host.tabs.getPtr(tab_id).?.page.tree.materialize(allocator)).?;
            defer root.deinit(allocator);
            try expectLook(&root.children[0], look);
        }
    }
}

test "MockHost applies the stylesheets of a page in the order of the document" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    try host.registerStylesheet("/2.vss", "text/vss", "Text { b(); }", false);
    const tab_id = try host.createTab(null, null);

    const first = "<style>Text { a(); }</style>";
    const link = "<link rel=\"stylesheet\" href=\"/2.vss\"/>";
    const last = "<style>Text { c(); }</style>";
    const text = "<VStack><Text>A</Text></VStack>";
    const cases = [_]struct { page: []const u8, expected: []const []const u8 }{
        .{ .page = "<vml><head>" ++ first ++ link ++ last ++ "</head><body>" ++ text ++ "</body></vml>", .expected = &.{ "a()", "b()", "c()" } },
        .{ .page = "<vml><head>" ++ link ++ last ++ first ++ "</head><body>" ++ text ++ "</body></vml>", .expected = &.{ "b()", "c()", "a()" } },
        .{ .page = "<vml><head>" ++ last ++ "</head><body>" ++ text ++ link ++ first ++ "</body></vml>", .expected = &.{ "c()", "b()", "a()" } },
        .{ .page = "<vml><body>" ++ text ++ first ++ link ++ last ++ "</body></vml>", .expected = &.{ "a()", "b()", "c()" } },
        .{ .page = first ++ link ++ text ++ last, .expected = &.{ "a()", "b()", "c()" } },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.page});
        _ = try host.loadVML(tab_id, "https://app.example/", case.page, false);
        try expectFirstChildStyles(host, tab_id, case.expected);
        // The same after a change
        host.setViewport(tab_id, .{ .width = 400, .height = 800 });
        host.setViewport(tab_id, .{ .width = 401, .height = 800 });
        try expectFirstChildStyles(host, tab_id, case.expected);
    }
}

test "MockHost says nothing about a boolean attribute that is not the value of a control" {
    const allocator = std.testing.allocator;
    var rec = TestEventRecorder{ .allocator = allocator };
    defer rec.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &rec } });
    defer host.destroy();
    host.start();
    try host.registerDialectManifest(&vml_custom_elements.test_manifest);
    const tab_id = try host.createTab(null, null);

    // The client reports it, unless it is the value of a control. Here, it counts as false.
    const page = "<vml><head><style>:enabled:not(:checked) { off(); }</style></head>" ++
        "<body><Form><Row checked=\"yes\" disabled=\"no\" required=\"maybe\"/></Form></body></vml>";
    _ = try host.loadVML(tab_id, "https://app.example/", page, false);
    try expectFirstChildStyles(host, tab_id, &.{"off()"});
    const row = try firstChildID(host, tab_id);
    _ = try host.emitOpsSlice(tab_id, &.{
        .{ .set_attribute = .{ .node_id = row, .name = "checked", .value = "TRUE" } },
        .{ .set_attribute = .{ .node_id = row, .name = "disabled", .value = "maybe" } },
    }, null, null, false);
    try expectFirstChildStyles(host, tab_id, &.{"off()"});
    try std.testing.expectEqual(@as(usize, 0), rec.countOf(.console));
}

test "MockHost says from which tab a message comes" {
    const allocator = std.testing.allocator;
    var rec = TestEventRecorder{ .allocator = allocator };
    defer rec.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &rec } });
    defer host.destroy();
    host.start();
    _ = try host.createTab(null, null);
    const tab_id = try host.createTab(null, null);
    _ = try host.loadVML(tab_id, "https://app.example/", "<Text style=\"broken(var(--missing))\"/>", false);
    try std.testing.expectError(error.ParseFailed, host.loadVML(tab_id, "https://app.example/", "<Text", false));
    try std.testing.expectEqual(@as(usize, 2), rec.countOf(.console));
    for (rec.events.items) |event| {
        if (event.kind != .console) continue;
        try std.testing.expectEqual(tab_id, event.tab_id);
        try std.testing.expectEqual(tab_id, std.mem.readInt(u64, event.payload[0..8], .little));
    }
}

test "MockHost checks the resolved address of a linked stylesheet" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    try host.registerStylesheet("/styles/a.vss", "text/vss", "@import \"../b.vss\"; Text { a(); }", false);
    try host.registerStylesheet("/b.vss", "text/vss", "Text { b(); }", false);

    const cases = [_]struct { url: []const u8, href: []const u8, is_allowed: bool }{
        .{ .url = "https://app.example/shop/", .href = "../styles/a.vss", .is_allowed = true },
        .{ .url = "https://app.example/shop/", .href = "//cdn.example/styles/a.vss", .is_allowed = true },
        .{ .url = "/shop/", .href = "../styles/a.vss", .is_allowed = true },
        .{ .url = "http://localhost:4000/", .href = "/styles/a.vss", .is_allowed = true },
        .{ .url = "http://app.example/", .href = "/styles/a.vss", .is_allowed = false },
        .{ .url = "https://app.example/", .href = "http://app.example/styles/a.vss", .is_allowed = false },
        .{ .url = "https://app.example/", .href = "file:///styles/a.vss", .is_allowed = false },
        .{ .url = "https://app.example/", .href = "https://ada:secret@app.example/styles/a.vss", .is_allowed = false },
    };
    for (cases) |case| {
        const page = try std.fmt.allocPrint(allocator, "<vml><head><link rel=\"stylesheet\" href=\"{s}\"/></head>" ++
            "<body><VStack><Text>A</Text></VStack></body></vml>", .{case.href});
        defer allocator.free(page);
        const tab_id = try host.createTab(null, null);
        _ = try host.loadVML(tab_id, case.url, page, false);
        errdefer std.debug.print("{s} on {s}\n", .{ case.href, case.url });
        try expectFirstChildStyles(host, tab_id, if (case.is_allowed) &.{ "b()", "a()" } else null);
    }
}

test "MockHost completes an address in a stylesheet, and leaves those in the page to the client" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    try host.registerStylesheet("https://cdn.example/css/app.vss", "text/vss", "@import \"more/import.vss\"; " ++
        "Text { --doc: URL(string: \"var\"); link(URL(string: \"/report.pdf\")); }", false);
    try host.registerStylesheet("https://cdn.example/css/more/import.vss", "text/vss", "Text { link(URL(string: \"import\")); }", false);
    try host.registerStylesheet("/css/local.vss", "text/vss", "Text { link(URL(string: \"local\")); }", false);

    const page = "<vml><head><link rel=\"stylesheet\" href=\"https://cdn.example/css/app.vss\"/><link rel=\"stylesheet\" href=\"/css/local.vss\"/>" ++
        "<style>@import \"https://cdn.example/css/more/import.vss\"; Text { link(URL(string: \"style\")); link(var(--doc)); }</style></head>" ++
        "<body><VStack><Text style=\"link(URL(string: 'attribute'))\">A</Text></VStack></body></vml>";
    const tab_id = try host.createTab(null, null);
    _ = try host.loadVML(tab_id, "https://app.example/shop/", page, false);
    const expected = [_][]const u8{
        "link(URL(string: \"https://cdn.example/css/more/import\"))",
        "link(URL(string: \"https://cdn.example/report.pdf\"))",
        "link(URL(string: \"https://app.example/css/local\"))",
        "link(URL(string: \"https://cdn.example/css/more/import\"))",
        "link(URL(string: \"style\"))",
        "link(URL(string: \"var\"))",
        "link(URL(string: 'attribute'))",
    };
    try expectFirstChildStyles(host, tab_id, &expected);

    // The engine only knows the path of this page.
    _ = try host.loadVML(tab_id, "/shop/", page, false);
    var on_a_path = expected;
    on_a_path[2] = "link(URL(string: \"/css/local\"))";
    try expectFirstChildStyles(host, tab_id, &on_a_path);
}

test "MockHost loads the examples of the VML specification, section 16" {
    const examples = [_][]const u8{
        \\<!doctype swiftui+vml>
        \\<vml>
        \\  <head>
        \\    <title>Sign In</title>
        \\    <link rel="manifest" href="/manifest.webmanifest"/>
        \\    <FontFace
        \\      family="BrandSans"
        \\      src="/fonts/BrandSans-Bold.ttf"
        \\      weight="bold"
        \\      display="swap"
        \\    />
        \\
        \\    <VStack template="disconnected" presentation="overlay" spacing="8"
        \\            style="padding(12).background(.regularMaterial, in: .rect(cornerRadius: 12, style: .continuous))">
        \\      <HStack spacing="8">
        \\        <Image systemName="wifi.slash" style="foregroundStyle(.orange)"/>
        \\        <Text style="font(.caption).bold()">Offline — check your connection</Text>
        \\        <Spacer/>
        \\        <Button action="retry" style="buttonStyle(.bordered)">Retry</Button>
        \\      </HStack>
        \\    </VStack>
        \\
        \\    <VStack template="error" presentation="replace" spacing="12" style="padding(24)">
        \\      <Image systemName="exclamationmark.triangle.fill" style="font(.largeTitle).foregroundStyle(.red)"/>
        \\      <Text style="font(.headline)">Unable to Load Sign In</Text>
        \\      <Text context="statusCode" style="font(.caption).monospaced().foregroundStyle(.secondary)">Error</Text>
        \\      <Text context="errorMessage" style="font(.subheadline).foregroundStyle(.secondary)">Please try again.</Text>
        \\      <HStack spacing="10">
        \\        <Button action="retry" style="buttonStyle(.borderedProminent)">Try Again</Button>
        \\        <Button action="back" style="buttonStyle(.bordered)">Back</Button>
        \\      </HStack>
        \\    </VStack>
        \\
        \\    <script type="module" src="/assets/liveview.js"></script>
        \\  </head>
        \\  <body>
        \\    <NavigationStack>
        \\      <!-- One-way read of showAlert; dismissing dispatches a `dismiss` event -->
        \\      <VStack id="login-root" spacing="20" showAlert="false"
        \\              style='padding(.top, 40).navigationTitle("Sign In").alert("Error", isPresented: attr(showAlert type(boolean), false), actions: :alertActions, message: :alertMessage)'>
        \\        <Image systemName="lock.circle.fill"
        \\               style="resizable().frame(width: 72, height: 72).foregroundStyle(.blue)"/>
        \\
        \\        <VStack spacing="14" style="padding(.horizontal)">
        \\          <TextField id="email" prompt="Email" value=""
        \\                     style="textFieldStyle(.roundedBorder).keyboardType(.emailAddress).textContentType(.emailAddress)"/>
        \\          <SecureField id="password" prompt="Password" value=""
        \\                       style="textFieldStyle(.roundedBorder).textContentType(.password)"/>
        \\          <Toggle id="remember" isOn="false">Remember me</Toggle>
        \\        </VStack>
        \\
        \\        <Button id="sign-in" style="buttonStyle(.borderedProminent).padding(.horizontal)">
        \\          <Text style="frame(maxWidth: .infinity)">Sign In</Text>
        \\        </Button>
        \\
        \\        <HStack style="padding(.horizontal)">
        \\          <NavigationLink destination="/forgot-password" style="font(.footnote)">Forgot Password?</NavigationLink>
        \\          <Spacer/>
        \\          <NavigationLink destination="/signup" style="font(.footnote)">Create Account</NavigationLink>
        \\        </HStack>
        \\
        \\        <Spacer/>
        \\
        \\        <Group template="alertActions">
        \\          <Button id="dismiss-alert">OK</Button>
        \\        </Group>
        \\        <Text template="alertMessage">Invalid email or password.</Text>
        \\      </VStack>
        \\    </NavigationStack>
        \\  </body>
        \\</vml>
        ,
        \\<!doctype swiftui+vml>
        \\<vml>
        \\  <head>
        \\    <title>Workspace</title>
        \\  </head>
        \\  <body>
        \\    <TabView selection="inbox" style="tabViewStyle(.sidebarAdaptable)">
        \\      <Tab title="Inbox" value="inbox" systemImage="tray.fill" badge="3">
        \\        <NavigationStack>
        \\          <GlassEffectContainer spacing="16">
        \\            <HStack spacing="12" style="padding(16)">
        \\              <Button id="compose" style="padding(.horizontal, 16).padding(.vertical, 10).glassEffect(.regular.tint(.blue).interactive(), in: .capsule)">
        \\                <Label systemImage="square.and.pencil"><Text>Compose</Text></Label>
        \\              </Button>
        \\              <Button id="filter" style="padding(.horizontal, 16).padding(.vertical, 10).glassEffect(.regular.interactive(), in: .capsule)">
        \\                <Label systemImage="line.3.horizontal.decrease"><Text>Filter</Text></Label>
        \\              </Button>
        \\            </HStack>
        \\          </GlassEffectContainer>
        \\        </NavigationStack>
        \\      </Tab>
        \\
        \\      <TabSection title="Notes">
        \\        <Tab title="Drafts" value="drafts" systemImage="doc.text">
        \\          <TextEditor id="note-editor" rich="true" format="markdown" value="# Draft Note" style="padding(16)"/>
        \\        </Tab>
        \\      </TabSection>
        \\
        \\      <Tab value="search" role="search">
        \\        <Text>Search results</Text>
        \\      </Tab>
        \\    </TabView>
        \\  </body>
        \\</vml>
        ,
    };
    const allocator = std.testing.allocator;
    for (examples) |example| {
        var rec = TestEventRecorder{ .allocator = allocator };
        defer rec.deinit();
        const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &rec } });
        defer host.destroy();
        host.start();
        const tab_id = try host.createTab(null, null);

        _ = try host.loadVML(tab_id, "https://app.example/", example, false);
        try std.testing.expectEqual(@as(usize, 1), rec.countOf(.render_commit));
        try std.testing.expectEqual(@as(usize, 0), rec.countOf(.console));
        try std.testing.expectEqual(@as(usize, 0), rec.countOf(.navigation_failure));
    }
}

const Scenario = *const fn (host: *MockHost, tab_id: types.TabID) void;

/// Runs `scenario` again and again, and lets one allocation after the other fail.
fn expectSurvivesOutOfMemory(scenario: Scenario) !void {
    return expectSurvivesOutOfMemoryAfter(&.{}, scenario);
}

/// The same after `steps`, in which nothing fails. A long scenario takes much less time in several parts.
pub fn expectSurvivesOutOfMemoryAfter(steps: []const Scenario, scenario: Scenario) !void {
    const allocator = std.testing.allocator;
    const Ignore = struct {
        fn onEvent(_: ?*anyopaque, _: EventKind, _: types.TabID, _: []const u8) void {}
    };
    var fail_offset: usize = 0;
    while (true) : (fail_offset += 1) {
        var failing = std.testing.FailingAllocator.init(allocator, .{});
        const host = try MockHost.create(failing.allocator(), .local_vml, "swiftui", .{ .zig = .{ .func = Ignore.onEvent } });
        defer host.destroy();
        host.start();
        const tab_id = try host.createTab(null, null);
        for (steps) |step| step(host, tab_id);

        failing.fail_index = failing.alloc_index + fail_offset;
        scenario(host, tab_id);
        failing.fail_index = std.math.maxInt(usize);
        // Somebody has not sent what was waiting. From then on, nothing would ever come, and `destroy` would wait for that.
        if (host.is_delivering) {
            host.drainDeliveriesLoop();
            return error.NobodySends;
        }
        if (!failing.has_induced_failure) break;
    }
    try std.testing.expect(fail_offset > 0);
}

/// The document in the last commit that `recorder` has seen.
fn expectLastDocument(recorder: *TestEventRecorder) !types.RenderCommit {
    var i = recorder.events.items.len;
    while (i > 0) {
        i -= 1;
        if (recorder.events.items[i].kind != .render_commit) continue;
        var dec = wire.Decoder.init(recorder.events.items[i].payload);
        const commit = try dec.readRenderCommit(recorder.allocator);
        try std.testing.expect(commit.ops[0] == .reset_document);
        return commit;
    }
    return error.TestUnexpectedResult;
}

const offline_page =
    \\<vml>
    \\  <head>
    \\    <title>News</title>
    \\    <style type="text/swiftui+vss">
    \\      :root { --accent: .red; }
    \\      Text { font(.title); }
    \\      #main Text { bold(); }
    \\      VStack > Text:first-child { foregroundStyle(var(--accent)); }
    \\      Text { broken(var(--missing)); }
    \\    </style>
    \\    <Group template="none"/>
    \\    <VStack template="disconnected" presentation="overlay" style="padding(8)"><Text>Offline</Text></VStack>
    \\    <Text template="error" presentation="replace">Failed</Text>
    \\  </head>
    \\  <body><VStack id="main"><Text>Hello</Text></VStack></body>
    \\</vml>
;

test "MockHost sends the address, the title and the styled offline screens of a page, also after a resync" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    const tab_id = try host.createTab(null, null);
    _ = try host.loadVML(tab_id, "https://app.example/news", offline_page, false);

    // The same broken rule for the page and both screens is one warning.
    try std.testing.expectEqual(@as(usize, 1), recorder.countOf(.console));

    for (0..2) |round| {
        if (round == 1) host.requestResync(tab_id);
        try std.testing.expectEqual(round + 1, recorder.countOf(.render_commit));
        var commit = try expectLastDocument(&recorder);
        defer commit.deinit(allocator);
        const document = commit.ops[0].reset_document;
        try std.testing.expectEqualStrings("https://app.example/news", document.url);
        try std.testing.expectEqualStrings("News", document.title.?);
        try std.testing.expect(document.clears_saved_templates);
        try std.testing.expectEqualStrings("main", document.root.children[0].getAttribute("id").?);

        try std.testing.expectEqual(@as(usize, 2), document.templates.len);
        const disconnected = document.templates[0];
        try std.testing.expectEqual(types.LifecycleKind.disconnected, disconnected.kind);
        try std.testing.expectEqual(types.LifecyclePresentation.overlay, disconnected.presentation);
        try std.testing.expectEqualDeep(
            @as([]const []const u8, &.{"padding(8)"}),
            disconnected.node.resolved_style_statements.?,
        );
        try std.testing.expectEqualDeep(
            @as([]const []const u8, &.{ "font(.title)", "foregroundStyle(.red)" }),
            disconnected.node.children[0].resolved_style_statements.?,
        );
        const failed = document.templates[1];
        try std.testing.expectEqual(types.LifecycleKind.@"error", failed.kind);
        try std.testing.expectEqualDeep(
            @as([]const []const u8, &.{"font(.title)"}),
            failed.node.resolved_style_statements.?,
        );
    }
}

/// Compares the commits, fonts and navigations since event `start`. A font is its family, whatever is not as usual, and its
/// address.
fn expectFonts(recorder: *TestEventRecorder, start: *usize, expected: []const u8) !void {
    const allocator = recorder.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (recorder.events.items[start.*..]) |event| switch (event.kind) {
        .render_commit => try out.appendSlice(allocator, "commit "),
        .navigation => try out.appendSlice(allocator, "navigation "),
        .font_face => {
            var dec = wire.Decoder.init(event.payload);
            var face = try dec.readFontFacePayload(allocator);
            defer face.deinit(allocator);
            try dec.expectEnd();
            try out.appendSlice(allocator, face.family);
            if (face.weight != 400) try out.print(allocator, "/{d}", .{face.weight});
            if (face.style != .normal) try out.print(allocator, "/{t}", .{face.style});
            if (face.display != .swap) try out.print(allocator, "/{t}", .{face.display});
            try out.print(allocator, "={s} ", .{face.src_url orelse "null"});
        },
        else => {},
    };
    start.* = recorder.events.items.len;
    try std.testing.expectEqualStrings(expected, out.items);
}

test "MockHost sends a font after its page, with its full address" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    try host.registerStylesheet("/styles/app.vss", "text/vss", "@font-face { font-family: \"Theme\"; src: url(\"theme.ttf\"); }" ++
        "@media (min-width: 600px) { @font-face { font-family: \"Wide\"; src: url(\"wide.ttf\"); } Text { bold(); } }", false);
    const tab_id = try host.createTab(null, null);
    host.setViewport(tab_id, .{ .width = 400, .height = 800 });

    var start: usize = 0;

    const cases = [_]struct { url: []const u8, src: []const u8, expected: []const u8 }{
        .{ .url = "https://app.example/a/", .src = "brand.woff2", .expected = "https://app.example/a/brand.woff2" },
        .{ .url = "https://app.example/a/", .src = "//cdn.example/../b.ttf", .expected = "https://cdn.example/b.ttf" },
        // The client says no to these.
        .{ .url = "https://app.example/a/", .src = "http://cdn.example/b.ttf", .expected = "http://cdn.example/b.ttf" },
        .{ .url = "https://app.example/a/", .src = "FILE:///b.ttf", .expected = "file:///b.ttf" },
        .{ .url = "https://app.example/a/", .src = "https://ada:secret@cdn.example/b.ttf", .expected = "https://ada:secret@cdn.example/b.ttf" },
        .{ .url = "https://app.example/a/", .src = "data:font/ttf;base64,AA==", .expected = "data:font/ttf;base64,AA==" },
        .{ .url = "https://app.example/a/", .src = "https://a b/", .expected = "null" },
        .{ .url = "/a/", .src = "brand.woff2", .expected = "/a/brand.woff2" },
        .{ .url = "about:blank", .src = "brand.woff2", .expected = "null" },
        .{ .url = "https://app.example/a/", .src = " ", .expected = "null" },
    };
    for (cases) |case| {
        const page = try std.fmt.allocPrint(allocator, "<vml><head><FontFace family=\"Brand\" src=\"{s}\"/></head><body><Text/></body></vml>", .{case.src});
        defer allocator.free(page);
        _ = try host.loadVML(tab_id, case.url, page, false);
        const expected = try std.fmt.allocPrint(allocator, "commit Brand={s} navigation ", .{case.expected});
        defer allocator.free(expected);
        try expectFonts(&recorder, &start, expected);
    }

    // Fonts of a stylesheet are relative to it. New ones come after the styles that they are for.
    _ = try host.loadVML(tab_id, "https://app.example/a/", "<vml><head><link rel=\"stylesheet\" href=\"/styles/app.vss\"/></head>" ++
        "<body><Text>A</Text></body></vml>", false);
    try expectFonts(&recorder, &start, "commit Theme=https://app.example/styles/theme.ttf navigation ");
    host.setViewport(tab_id, .{ .width = 800, .height = 800 });
    try expectFonts(&recorder, &start, "commit Wide=https://app.example/styles/wide.ttf ");

    // An element that comes later brings its font along.
    var attributes = [_]types.KeyValue{ .{ .key = "family", .value = "Late" }, .{ .key = "src", .value = "late.ttf" } };
    const face = types.SubtreeNode{ .id = 900, .kind = .element, .tag_name = "FontFace", .attributes = &attributes };
    const root_id = host.tabs.getPtr(tab_id).?.page.tree.root_id.?;
    const insert = types.RenderOp{ .insert_subtree = .{ .parent_id = root_id, .previous_sibling_id = null, .node = face } };
    _ = try host.emitOpsSlice(tab_id, &.{insert}, null, null, false);
    try expectFonts(&recorder, &start, "commit Late=https://app.example/a/late.ttf ");
}

test "MockHost sends the font of each <FontFace>, and sends it again when it changes" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    try host.registerStylesheet("/app.vss", "text/vss", "@font-face { font-family: \"Theme\"; src: url(\"theme.ttf\"); }", false);
    const tab_id = try host.createTab(null, null);
    const site = "https://app.example/";
    var start: usize = 0;
    _ = try host.loadVML(tab_id, site, "<vml><head><FontFace family=\"Head\"/></head><body><FontFace src=\"a.ttf\"/><FontFace/></body></vml>", false);
    try expectFonts(&recorder, &start, "commit Head=null =" ++ site ++ "a.ttf =null navigation ");

    _ = try host.loadVML(tab_id, site, "<vml><head><link rel=\"stylesheet\" href=\"/app.vss\"/><FontFace family=\"Head\" src=\"head.ttf\"/></head>" ++
        "<body><VStack><FontFace family=\"Brand\" src=\"old.ttf\"/><Text>A</Text></VStack></body></vml>", false);
    try expectFonts(&recorder, &start, "commit Head=" ++ site ++ "head.ttf Brand=" ++ site ++ "old.ttf Theme=" ++ site ++ "theme.ttf navigation ");

    const id = try firstChildID(host, tab_id);
    const tab = host.tabs.getPtr(tab_id).?;
    const stack = tab.page.tree.nodes.getPtr(id).?.parent_id.?;
    const set = struct {
        fn op(node_id: types.NodeID, name: []const u8, value: []const u8) types.RenderOp {
            return .{ .set_attribute = .{ .node_id = node_id, .name = name, .value = value } };
        }
    }.op;
    const insert = struct {
        fn op(parent_id: types.NodeID, node: types.SubtreeNode) types.RenderOp {
            return .{ .insert_subtree = .{ .parent_id = parent_id, .previous_sibling_id = null, .node = node } };
        }
    }.op;
    var attributes = [_]types.KeyValue{ .{ .key = "family", .value = "Brand" }, .{ .key = "src", .value = "new.ttf" } };
    const face = types.SubtreeNode{ .id = id, .kind = .element, .tag_name = "FontFace", .attributes = &attributes };
    var template_children = [_]types.SubtreeNode{.{ .id = 901, .kind = .element, .tag_name = "FontFace", .attributes = &attributes }};
    const template = types.SubtreeNode{ .id = 900, .kind = .template, .tag_name = "template", .children = &template_children };

    const steps = [_]struct { ops: []const types.RenderOp, expected: []const u8 = "commit " }{
        .{ .ops = &.{set(id, "src", "new.ttf")}, .expected = "commit Brand=" ++ site ++ "new.ttf " },
        .{ .ops = &.{set(id, "src", "old.ttf")}, .expected = "commit Brand=" ++ site ++ "old.ttf " },
        .{ .ops = &.{ set(id, "src", "old.ttf"), set(id, "id", "brand") } },
        // One event for everything that a commit changes
        .{ .ops = &.{ set(id, "family", "Big"), set(id, "weight", "bold"), set(id, "fontStyle", "italic"), set(id, "display", "block") }, .expected = "commit Big/700/italic/block=" ++ site ++ "old.ttf " },
        .{ .ops = &.{ set(id, "family", "Brand"), .{ .remove_attribute = .{ .node_id = id, .name = "weight" } }, .{ .remove_attribute = .{ .node_id = id, .name = "display" } }, .{ .remove_attribute = .{ .node_id = id, .name = "fontStyle" } } }, .expected = "commit Brand=" ++ site ++ "old.ttf " },
        // Each new address gets an answer, also a wrong one after another.
        .{ .ops = &.{set(id, "src", "https://a b/")}, .expected = "commit Brand=null " },
        .{ .ops = &.{set(id, "src", "https://c d/")}, .expected = "commit Brand=null " },
        .{ .ops = &.{.{ .remove_attribute = .{ .node_id = id, .name = "src" } }}, .expected = "commit Brand=null " },
        .{ .ops = &.{.{ .remove_attribute = .{ .node_id = id, .name = "family" } }}, .expected = "commit =null " },
        .{ .ops = &.{ set(id, "family", "Brand"), set(id, "src", "new.ttf") }, .expected = "commit Brand=" ++ site ++ "new.ttf " },
        // It has only been moved.
        .{ .ops = &.{ .{ .remove_node = id }, insert(stack, face) } },
        .{ .ops = &.{.{ .remove_node = id }} },
        .{ .ops = &.{insert(stack, face)}, .expected = "commit Brand=" ++ site ++ "new.ttf " },
        // Nothing in a <template> is part of the page yet.
        .{ .ops = &.{insert(stack, template)} },
        .{ .ops = &.{set(901, "src", "old.ttf")} },
        .{ .ops = &.{set(12345, "src", "old.ttf")} },
    };
    for (steps, 0..) |step, i| {
        errdefer std.debug.print("step {d}\n", .{i});
        _ = try host.emitOpsSlice(tab_id, step.ops, null, null, false);
        try expectFonts(&recorder, &start, step.expected);
    }

    // A full copy repeats nothing. But a client can have dropped a page that comes back, and its fonts with it.
    host.requestResync(tab_id);
    try expectFonts(&recorder, &start, "commit ");
    _ = try host.loadVML(tab_id, site ++ "help", "<Text/>", false);
    try expectFonts(&recorder, &start, "commit navigation ");
    host.goHistory(tab_id, -1);
    try expectFonts(&recorder, &start, "commit Head=" ++ site ++ "head.ttf Brand=" ++ site ++ "new.ttf Theme=" ++ site ++ "theme.ttf navigation ");
    _ = try host.emitOpsSlice(tab_id, &.{set(id, "src", "old.ttf")}, null, null, false);
    try expectFonts(&recorder, &start, "commit Brand=" ++ site ++ "old.ttf ");

    // A whole commit from a test goes the same way.
    var ops = [_]types.RenderOp{set(id, "src", "new.ttf")};
    var enc = wire.Encoder.init(allocator);
    defer enc.deinit();
    try enc.writeRenderCommit(&.{ .tab_id = tab_id, .sequence = 100, .ops = &ops });
    host.emitCommitWire(enc.buf.items);
    try expectFonts(&recorder, &start, "commit Brand=" ++ site ++ "new.ttf ");

    // The engine forgets the font of an element that is gone.
    try std.testing.expectEqual(@as(usize, 2), tab.page.fonts.count());
    _ = try host.emitOpsSlice(tab_id, &.{.{ .remove_node = stack }}, null, null, false);
    try std.testing.expectEqual(@as(usize, 1), tab.page.fonts.count());
    const root = types.SubtreeNode{ .id = 950, .kind = .element, .tag_name = "body" };
    _ = try host.emitOpsSlice(tab_id, &.{.{ .reset_document = .{ .url = site, .root = root } }}, null, null, false);
    try std.testing.expectEqual(@as(usize, 0), tab.page.fonts.count());
}

test "MockHost keeps the <head> when a commit has a copy of the same page, and drops it with a new one" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    const site = "https://app.example/";
    const fonts = "commit Head=" ++ site ++ "head.ttf Theme=" ++ site ++ "theme.ttf navigation ";
    const Case = struct { is_copy: bool, hover: []const u8, styles: []const []const u8, fonts: []const u8 };
    const cases = [_]Case{
        // With the same root, it is a copy of the same page, which keeps its <head>.
        .{ .is_copy = true, .hover = "page wanted ", .styles = &.{"bold()"}, .fonts = fonts },
        .{ .is_copy = false, .hover = "page ", .styles = &.{}, .fonts = "commit navigation " },
    };
    for (cases) |case| for ([_]bool{ false, true }) |as_ops| {
        errdefer std.debug.print("is_copy = {}, as_ops = {}\n", .{ case.is_copy, as_ops });
        const tab_id = try host.createTab(null, null);
        var start = recorder.events.items.len;
        _ = try host.loadVML(tab_id, site, "<vml><head><FontFace family=\"Head\" src=\"head.ttf\"/><style>Text { bold(); }" ++
            "Text:hover { italic(); } @font-face { font-family: \"Theme\"; src: url(\"theme.ttf\"); }</style></head>" ++
            "<body><VStack><Text>A</Text></VStack></body></vml>", false);
        try expectFonts(&recorder, &start, fonts);
        const root_id = host.tabs.getPtr(tab_id).?.page.tree.root_id.?;

        var texts = [_]types.SubtreeNode{.{ .id = 902, .kind = .element, .tag_name = "Text", .resolved_style_statements = &.{} }};
        var stacks = [_]types.SubtreeNode{.{ .id = 901, .kind = .element, .tag_name = "VStack", .children = &texts }};
        const root = types.SubtreeNode{ .id = if (case.is_copy) root_id else 900, .kind = .element, .tag_name = "body", .children = &stacks };
        var ops = [_]types.RenderOp{.{ .reset_document = .{ .url = site, .root = root } }};
        if (as_ops) {
            _ = try host.emitOpsSlice(tab_id, &ops, null, null, false);
        } else {
            var enc = wire.Encoder.init(allocator);
            defer enc.deinit();
            try enc.writeRenderCommit(&.{ .tab_id = tab_id, .sequence = 100, .ops = &ops });
            host.emitCommitWire(enc.buf.items);
        }
        const hover = try hoverEventsSince(&recorder, &start);
        defer allocator.free(hover);
        // Here the styles come at once, in a commit of their own.
        const expected = if (as_ops and case.is_copy) "page wanted commit " else case.hover;
        try std.testing.expectEqualStrings(expected, hover);

        // Otherwise the next change of the page brings them.
        _ = try host.emitOpsSlice(tab_id, &.{.{ .set_attribute = .{ .node_id = 902, .name = "class", .value = "a" } }}, null, null, false);
        try expectFirstChildStyles(host, tab_id, case.styles);

        _ = try host.loadVML(tab_id, site ++ "help", "<Text/>", false);
        start = recorder.events.items.len;
        host.goHistory(tab_id, -1);
        try expectFonts(&recorder, &start, case.fonts);
    };
}

test "MockHost forgets the fonts of rules that are gone" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    const tab_id = try host.createTab(null, null);
    host.setViewport(tab_id, .{ .width = 400, .height = 800 });
    const site = "https://app.example/";
    _ = try host.loadVML(tab_id, site, "<VStack><Text/></VStack>", false);
    const page = &host.tabs.getPtr(tab_id).?.page;
    var rules = [_]types.SubtreeNode{.{ .id = 901, .kind = .text }};
    const style = types.SubtreeNode{ .id = 900, .kind = .element, .tag_name = "style", .children = &rules };
    const insert = types.RenderOp{ .insert_subtree = .{ .parent_id = page.tree.root_id.?, .previous_sibling_id = null, .node = style } };
    _ = try host.emitOpsSlice(tab_id, &.{insert}, null, null, false);
    var start = recorder.events.items.len;

    const face = struct {
        fn rule(comptime name: []const u8) []const u8 {
            return "@font-face { font-family: \"Brand\"; src: url(\"" ++ name ++ ".ttf\"); }";
        }
    }.rule;
    const steps = comptime [_]struct { rules: []const u8, expected: []const u8, known: u32 }{
        .{ .rules = face("a"), .expected = "commit Brand=" ++ site ++ "a.ttf ", .known = 1 },
        // A script can do this as often as it wants.
        .{ .rules = face("b"), .expected = "commit Brand=" ++ site ++ "b.ttf ", .known = 1 },
        .{ .rules = face("c"), .expected = "commit Brand=" ++ site ++ "c.ttf ", .known = 1 },
        .{ .rules = face("c") ++ face("d"), .expected = "commit Brand=" ++ site ++ "d.ttf ", .known = 2 },
        .{ .rules = face("d") ++ "Text { bold(); }", .expected = "commit commit ", .known = 1 },
        // The client can have dropped the font of a rule that comes back.
        .{ .rules = face("d") ++ face("a") ++ "Text { bold(); }", .expected = "commit Brand=" ++ site ++ "a.ttf ", .known = 2 },
        .{ .rules = "", .expected = "commit commit ", .known = 0 },
        .{ .rules = "@media (min-width: 600px) { " ++ face("wide") ++ " }", .expected = "commit ", .known = 0 },
    };
    for (steps, 0..) |step, i| {
        errdefer std.debug.print("step {d}\n", .{i});
        _ = try host.emitOpsSlice(tab_id, &.{.{ .set_text = .{ .node_id = 901, .text = step.rules } }}, null, null, false);
        try expectFonts(&recorder, &start, step.expected);
        try std.testing.expectEqual(step.known, page.emitted_font_faces.count());
    }
    for (0..2) |_| {
        host.setViewport(tab_id, .{ .width = 800, .height = 800 });
        try expectFonts(&recorder, &start, "Brand=" ++ site ++ "wide.ttf ");
        host.setViewport(tab_id, .{ .width = 400, .height = 800 });
        try expectFonts(&recorder, &start, "");
        try std.testing.expectEqual(@as(u32, 0), page.emitted_font_faces.count());
    }
}

test "MockHost survives running out of memory while it sends fonts" {
    try expectSurvivesOutOfMemory(struct {
        fn run(host: *MockHost, tab_id: types.TabID) void {
            _ = host.loadVML(tab_id, "https://app.example/", "<Text>A</Text><FontFace family=\"A\" src=\"a.ttf\"/>", false) catch return;
            var attributes = [_]types.KeyValue{ .{ .key = "family", .value = "B" }, .{ .key = "src", .value = "b.ttf" } };
            const face = types.SubtreeNode{ .id = 900, .kind = .element, .tag_name = "FontFace", .attributes = &attributes };
            const insert = types.RenderOp{ .insert_subtree = .{ .parent_id = 2, .previous_sibling_id = null, .node = face } };
            _ = host.emitOpsSlice(tab_id, &.{insert}, null, null, false) catch return;
            const change = types.RenderOp{ .set_attribute = .{ .node_id = 900, .name = "src", .value = "c.ttf" } };
            _ = host.emitOpsSlice(tab_id, &.{change}, null, null, false) catch return;
            var rules = [_]types.SubtreeNode{.{ .id = 902, .kind = .text, .text_value = "@font-face { font-family: C; src: url(c.ttf); }" }};
            const style = types.SubtreeNode{ .id = 901, .kind = .element, .tag_name = "style", .children = &rules };
            const add = types.RenderOp{ .insert_subtree = .{ .parent_id = 2, .previous_sibling_id = null, .node = style } };
            _ = host.emitOpsSlice(tab_id, &.{add}, null, null, false) catch return;
            const rewrite = types.RenderOp{ .set_text = .{ .node_id = 902, .text = "@font-face { font-family: D; src: url(d.ttf); }" } };
            _ = host.emitOpsSlice(tab_id, &.{rewrite}, null, null, false) catch return;
            _ = host.loadVML(tab_id, "https://app.example/help", "<Text>Help</Text>", false) catch return;
            host.goHistory(tab_id, -1);
        }
    }.run);
}

test "MockHost says which pages come from a cache" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    const dynamic = struct {
        fn page(_: ?*anyopaque, alloc: Allocator, _: []const u8) Allocator.Error!?[]u8 {
            return try encodeRouteResponse(alloc, &.{ .body = "<Text>dynamic</Text>" });
        }
    }.page;
    for ([_]bool{ false, true }) |is_cached| {
        try host.registerRoute("/both", "<Text>both</Text>", is_cached);
        try host.registerDynamicRoute("/dynamic", .{ .zig = .{ .func = dynamic } }, is_cached);
    }
    try host.registerRoute("/cached", "<Text>cached</Text>", true);

    const tab_id = try host.createTab(null, null);
    const expectLast = struct {
        fn run(rec: *TestEventRecorder, is_from_cache: bool) !void {
            var commit = try expectLastDocument(rec);
            defer commit.deinit(std.testing.allocator);
            try std.testing.expectEqual(is_from_cache, commit.ops[0].reset_document.is_from_cache);
        }
    }.run;
    for ([_]bool{ false, true }) |is_offline| {
        host.setSimulatedOffline(is_offline);
        for ([_][]const u8{ "/both", "/dynamic", "/cached" }) |url| {
            errdefer std.debug.print("{s} {}\n", .{ url, is_offline });
            const is_from_cache = is_offline or std.mem.eql(u8, url, "/cached");
            const count = recorder.countOf(.render_commit);
            host.navigate(tab_id, url, .none);
            try expectLast(&recorder, is_from_cache);
            host.reload(tab_id);
            try expectLast(&recorder, is_from_cache);
            _ = try host.loadVML(tab_id, url, "<Text>server</Text>", false);
            try expectLast(&recorder, is_offline);
            try std.testing.expectEqual(count + 3, recorder.countOf(.render_commit));
        }
    }

    // The page before this one is still there. A copy says the same as the page itself.
    host.setSimulatedOffline(false);
    _ = try host.loadVML(tab_id, "/a", "<Text>a</Text>", false);
    host.reload(tab_id);
    try expectLast(&recorder, false);
    host.requestResync(tab_id);
    try expectLast(&recorder, false);
    host.goHistory(tab_id, -1);
    try expectLast(&recorder, true);
    host.requestResync(tab_id);
    try expectLast(&recorder, true);
}

test "MockHost styles an offline screen on a page without stylesheets" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    const tab_id = try host.createTab(null, null);
    _ = try host.loadVML(
        tab_id,
        "https://app.example/",
        "<vml><head><Text template=\"error\" name=\"x\" style=\"bold(); title(attr(name))\">Failed</Text></head><body><Text>Hi</Text></body></vml>",
        false,
    );
    var commit = try expectLastDocument(&recorder);
    defer commit.deinit(allocator);
    const document = commit.ops[0].reset_document;
    try std.testing.expectEqual(@as(?[]const u8, null), document.title);
    try std.testing.expect(!document.clears_saved_templates);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "bold()", "title(\"x\")" }),
        document.templates[0].node.resolved_style_statements.?,
    );
    try std.testing.expect(document.root.resolved_style_statements == null);
}

test "MockHost leaves attr() in the arguments that the manifest names, on the page and in offline screens" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    try host.registerDialectManifest(&.{
        .dialect = "swiftui",
        .modifiers = &.{"sheet"},
        .attribute_references = &.{"sheet.isPresented"},
    });
    const tab_id = try host.createTab(null, null);
    const bytes = (try host.loadVML(tab_id, "https://app.example/",
        \\<vml>
        \\  <head><VStack template="error" show="true" style="sheet(isPresented: attr(show))"/></head>
        \\  <body><VStack show="true" name="A" style="sheet(isPresented: attr(show), title: attr(name))"/></body>
        \\</vml>
    , true)).?;
    defer allocator.free(bytes);
    var dec = wire.Decoder.init(bytes);
    var commit = try dec.readRenderCommit(allocator);
    defer commit.deinit(allocator);
    const document = commit.ops[0].reset_document;
    try std.testing.expectEqualStrings("sheet(isPresented: attr(show))", document.templates[0].node.resolved_style_statements.?[0]);
    const page = document.root.children[0];
    try std.testing.expectEqualStrings("sheet(isPresented: attr(show), title: \"A\")", page.resolved_style_statements.?[0]);

    // The page is styled again when an attribute changes.
    var ops = [_]types.RenderOp{.{ .set_attribute = .{ .node_id = page.id, .name = "name", .value = "B" } }};
    _ = try host.emitOpsSlice(tab_id, &ops, null, null, false);
    const tree = try host.query(allocator, .tab_tree, tab_id);
    defer allocator.free(tree);
    var tree_dec = wire.Decoder.init(tree);
    var root = try tree_dec.readSubtreeNode(allocator);
    defer root.deinit(allocator);
    try std.testing.expectEqualStrings("sheet(isPresented: attr(show), title: \"B\")", root.children[0].resolved_style_statements.?[0]);
}

test "MockHost keeps a profile for each tab" {
    const allocator = std.testing.allocator;
    const Profiles = struct {
        tabs: [8]types.TabID = undefined,
        count: usize = 0,

        fn onProfile(ctx: ?*anyopaque, tab_id: types.TabID, profile_wire: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(profile_wire.len > 0);
            self.tabs[self.count] = tab_id;
            self.count += 1;
        }

        fn echoAccept(_: ?*anyopaque, alloc: Allocator, request_wire: []const u8) Allocator.Error!?[]u8 {
            var dec = wire.Decoder.init(request_wire);
            var request = dec.readRouteRequest(alloc) catch return null;
            defer request.deinit(alloc);
            const page = try std.fmt.allocPrint(
                alloc,
                "<vml><head><style type=\"text/swiftui+vss\">@media (prefers-color-scheme: dark) {{ Text {{ bold(); }} }}</style></head><body><Text>{s}</Text></body></vml>",
                .{request.profile.getParam("color-scheme") orelse "none"},
            );
            defer alloc.free(page);
            return try encodeRouteResponse(alloc, &.{ .body = page });
        }

        /// The text of a page made by `echoAccept`, and whether the dark style applies.
        fn expectPage(host: *MockHost, tab_id: types.TabID, text: []const u8, is_dark: bool) !void {
            const tree = try host.query(allocator, .tab_tree, tab_id);
            defer allocator.free(tree);
            var dec = wire.Decoder.init(tree);
            var root = try dec.readSubtreeNode(allocator);
            defer root.deinit(allocator);
            try std.testing.expectEqualStrings(text, root.children[0].children[0].text_value);
            try std.testing.expectEqual(is_dark, root.children[0].resolved_style_statements.?.len == 1);
        }
    };
    var profiles = Profiles{};
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    try host.setProfileHook(.{ .zig = .{ .func = Profiles.onProfile, .ctx = &profiles } });
    try host.registerDynamicRoute("/", .{ .zig = .{ .func = Profiles.echoAccept } }, false);

    var dark_params = [_]types.KeyValue{.{ .key = "color-scheme", .value = "dark" }};
    var light_params = [_]types.KeyValue{.{ .key = "color-scheme", .value = "light" }};
    const dark = types.ClientProfile{ .params = &dark_params };
    const light = types.ClientProfile{ .params = &light_params };

    const first = try host.createTab("https://app.example/", null);
    const second = try host.createTab("https://app.example/", &dark);
    try Profiles.expectPage(host, first, "none", false);
    try Profiles.expectPage(host, second, "dark", true);

    // The default reaches only the tabs that are opened later.
    host.setClientProfile(0, &light, null);
    const third = try host.createTab("https://app.example/", null);
    try Profiles.expectPage(host, first, "none", false);
    try Profiles.expectPage(host, second, "dark", true);
    try Profiles.expectPage(host, third, "light", false);

    // A tab gets new styles at once, and new pages with the next request.
    host.setClientProfile(first, &dark, null);
    try Profiles.expectPage(host, first, "none", true);
    try Profiles.expectPage(host, third, "light", false);
    host.reload(first);
    try Profiles.expectPage(host, first, "dark", true);

    host.setClientProfile(first, &dark, null); // Nothing new.
    host.setClientProfile(999, &dark, null); // No such tab.

    const accept = try host.query(allocator, .last_accept_header, third);
    defer allocator.free(accept);
    try std.testing.expectEqualStrings("text/swiftui+vml; color-scheme=light", accept);

    const expected_tabs = [_]types.TabID{ second, 0, first };
    try std.testing.expectEqualSlices(types.TabID, &expected_tabs, profiles.tabs[0..profiles.count]);
    const recorded = try host.query(allocator, .recorded_profiles, 0);
    defer allocator.free(recorded);
    var dec = wire.Decoder.init(recorded);
    try std.testing.expectEqual(@as(u32, 3), try dec.readU32());
    for (expected_tabs, [_][]const u8{ "dark", "light", "dark" }) |tab_id, scheme| {
        try std.testing.expectEqual(tab_id, try dec.readU64());
        var profile = try dec.readClientProfile(allocator);
        defer profile.deinit(allocator);
        try std.testing.expectEqualStrings(scheme, profile.getParam("color-scheme").?);
    }
    try dec.expectEnd();
}

test "MockHost survives running out of memory while profiles change" {
    try expectSurvivesOutOfMemory(struct {
        fn run(host: *MockHost, tab_id: types.TabID) void {
            var params = [_]types.KeyValue{.{ .key = "color-scheme", .value = "dark" }};
            const dark = types.ClientProfile{ .params = &params };
            host.setClientProfile(tab_id, &dark, null);
            host.setClientProfile(0, &dark, null);
            _ = host.createTab("https://app.example/", null) catch {};
            _ = host.createTab(null, &.{}) catch {};
        }
    }.run);
}

/// The addresses in the `open_url` events of a tab, one line each.
fn openedAddresses(recorder: *TestEventRecorder, tab_id: types.TabID) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(recorder.allocator);
    for (recorder.events.items) |event| {
        if (event.kind != .open_url) continue;
        try std.testing.expectEqual(tab_id, event.tab_id);
        var dec = wire.Decoder.init(event.payload);
        var open = try dec.readOpenURL(recorder.allocator);
        defer open.deinit(recorder.allocator);
        try std.testing.expectEqual(tab_id, open.tab_id);
        try std.testing.expectEqual(types.OpenTarget.browser, open.target);
        try std.testing.expect(!open.has_user_activation);
        try out.appendSlice(recorder.allocator, open.url);
        try out.append(recorder.allocator, '\n');
    }
    return out.toOwnedSlice(recorder.allocator);
}

fn setTestSites(host: *MockHost, sites: []const []const u8) !void {
    var enc = wire.Encoder.init(std.testing.allocator);
    defer enc.deinit();
    try enc.writeStrList(sites);
    host.setSitesWire(enc.buf.items);
}

test "MockHost loads only the sites of the app into a tab" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    try host.registerRoute("/", "<Text>Page</Text>", false);
    const tab_id = try host.createTab(null, null);

    // Without a list, everything loads.
    host.navigate(tab_id, "https://other.example/", .none);
    try setTestSites(host, &.{"https://app.example"});
    host.navigate(tab_id, "https://app.example/", .none);
    try std.testing.expectEqual(@as(usize, 2), recorder.countOf(.render_commit));
    try std.testing.expectEqual(@as(usize, 0), recorder.countOf(.open_url));

    const history = try host.query(allocator, .tab_history, tab_id);
    defer allocator.free(history);
    host.navigate(tab_id, "https://other.example/?navigate", .none);
    host.goHistory(tab_id, -1);
    try std.testing.expectError(
        error.NavigationFailed,
        host.loadVML(tab_id, "https://other.example/?load", "<Text>Page</Text>", true),
    );
    // A page of a site that has left the list is not loaded again.
    try setTestSites(host, &.{"https://new.example"});
    host.reload(tab_id);
    try std.testing.expectEqual(@as(usize, 2), recorder.countOf(.render_commit));
    try std.testing.expectEqual(@as(usize, 0), recorder.countOf(.navigation_failure));

    const opened = try openedAddresses(&recorder, tab_id);
    defer allocator.free(opened);
    try std.testing.expectEqualStrings(
        \\https://other.example/?navigate
        \\https://other.example/
        \\https://other.example/?load
        \\https://app.example/
        \\
    , opened);
    const history_after = try host.query(allocator, .tab_history, tab_id);
    defer allocator.free(history_after);
    try std.testing.expectEqualSlices(u8, history, history_after);

    // The history still works for the app's own pages.
    try setTestSites(host, &.{"https://other.example"});
    host.goHistory(tab_id, -1);
    try std.testing.expectEqual(@as(usize, 3), recorder.countOf(.render_commit));
}

test "MockHost knows a site by both forms of its name" {
    const allocator = std.testing.allocator;
    const names = [_][]const u8{ "https://münchen.example", "https://xn--mnchen-3ya.example" };
    for (names) |site| {
        var recorder = TestEventRecorder{ .allocator = allocator };
        defer recorder.deinit();
        const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
        defer host.destroy();
        host.start();
        try setTestSites(host, &.{site});
        try host.registerRoute("/tickets", "<Text>Tickets</Text>", false);
        const tab_id = try host.createTab(null, null);
        for (names) |name| {
            const address = try std.fmt.allocPrint(allocator, "{s}/tickets", .{name});
            defer allocator.free(address);
            host.navigate(tab_id, address, .none);
        }
        try std.testing.expectEqual(@as(usize, 2), recorder.countOf(.render_commit));
        try std.testing.expectEqual(@as(usize, 0), recorder.countOf(.open_url));
        host.navigate(tab_id, "https://munchen.example/tickets", .none);
        try std.testing.expectEqual(@as(usize, 1), recorder.countOf(.open_url));
    }
}

test "MockHost says whether a tap has led to another site" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    try setTestSites(host, &.{"https://app.example"});
    const foreign = "https://other.example/";

    const expectActivation = struct {
        fn run(h: *MockHost, rec: *TestEventRecorder, tab_id: types.TabID, expected: bool) !void {
            const count = rec.countOf(.open_url);
            h.navigate(tab_id, foreign, .none);
            try std.testing.expectEqual(count + 1, rec.countOf(.open_url));
            const last = rec.events.items[rec.events.items.len - 1];
            try std.testing.expectEqual(tab_id, last.tab_id);
            var dec = wire.Decoder.init(last.payload);
            var open = try dec.readOpenURL(rec.allocator);
            defer open.deinit(rec.allocator);
            try std.testing.expectEqual(expected, open.has_user_activation);
        }
    }.run;

    // Nobody can have tapped before the first address of a tab.
    const other_tab = try host.createTab(foreign, null);
    try expectActivation(host, &recorder, other_tab, false);

    const custom = struct {
        fn event(is_from_user: bool) types.InputEvent {
            return .{ .custom_event = .{ .node_id = 1, .name = "submit", .detail_json = null, .is_from_user = is_from_user } };
        }
    }.event;
    const cases = [_]struct { input: types.InputEvent, counts: bool }{
        .{ .input = .{ .activate = 1 }, .counts = true },
        .{ .input = .{ .edit_control = .{ .node_id = 1, .state = .{ .checked = true }, .edit_revision = 1 } }, .counts = true },
        .{ .input = .{ .edit_control = .{ .node_id = 1, .state = .{ .checked = true }, .edit_revision = 1, .is_from_user = false } }, .counts = false },
        .{ .input = .{ .key = .{ .key = "a", .code = "KeyA", .is_down = true, .modifiers = 0, .node_id = null } }, .counts = true },
        .{ .input = custom(true), .counts = true },
        .{ .input = custom(false), .counts = false },
        .{ .input = .{ .focus = 1 }, .counts = false },
        .{ .input = .{ .hover = .{ .node_id = 1, .is_hovering = true } }, .counts = false },
        .{ .input = .{ .ime = .{ .node_id = 1, .phase = .start, .text = "a" } }, .counts = false },
    };
    const tab_id = try host.createTab(null, null);
    for (cases) |case| {
        errdefer std.debug.print("{t}\n", .{case.input});
        try expectActivation(host, &recorder, tab_id, false);
        host.dispatchInput(tab_id, &case.input, null);
        host.advanceClock(1000);
        try expectActivation(host, &recorder, tab_id, case.counts);
        // That has used it up.
        try expectActivation(host, &recorder, tab_id, false);
        host.dispatchInput(tab_id, &case.input, null);
        host.advanceClock(5001);
        try expectActivation(host, &recorder, tab_id, false);
    }
    try expectActivation(host, &recorder, other_tab, false);

    host.dispatchInput(tab_id, &.{ .activate = 1 }, null);
    host.advanceClock(std.math.maxInt(u64));
    try expectActivation(host, &recorder, tab_id, false);
}

test "MockHost opens a tab without a page if its first address is on another site" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    try host.registerRoute("/", "<Text>Page</Text>", false);
    try setTestSites(host, &.{"https://app.example"});
    host.setSitesWire("\x01"); // Not a list, so the old one stays.
    const tab_id = try host.createTab("https://other.example/", null);

    try std.testing.expectEqual(@as(usize, 0), recorder.countOf(.render_commit));
    const opened = try openedAddresses(&recorder, tab_id);
    defer allocator.free(opened);
    try std.testing.expectEqualStrings("https://other.example/\n", opened);
    host.navigate(tab_id, "https://app.example/", .none);
    try std.testing.expectEqual(@as(usize, 1), recorder.countOf(.render_commit));
}

test "MockHost survives running out of memory while it refuses an address" {
    try expectSurvivesOutOfMemory(struct {
        fn run(host: *MockHost, tab_id: types.TabID) void {
            _ = host.loadVML(tab_id, "https://other.example/", "<Text>One</Text>", false) catch {};
            _ = host.loadVML(tab_id, "https://app.example/", "<Text>Two</Text>", false) catch {};
            host.setSitesWire("\x01\x00\x00\x00\x13\x00\x00\x00https://app.example");
            host.setSitesWire("\x01\x00\x00\x00\x13\x00\x00\x00https://app.example");
            host.navigate(tab_id, "https://other.example/", .none);
            host.goHistory(tab_id, -1);
        }
    }.run);
}

test "MockHost emits ops in an animation, together with the styles that follow from them" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    const tab_id = try host.createTab(null, null);
    const first = (try host.loadVML(
        tab_id,
        "https://app.example/",
        "<vml><head><style type=\"text/swiftui+vss\">.big { font(.title); }</style></head><body><Text>Hi</Text></body></vml>",
        true,
    )).?;
    defer allocator.free(first);
    var dec = wire.Decoder.init(first);
    var page = try dec.readRenderCommit(allocator);
    defer page.deinit(allocator);
    try std.testing.expectEqual(@as(?[]const u8, null), page.animation);
    const text_id = page.ops[0].reset_document.root.id;

    var ops = wire.Encoder.init(allocator);
    defer ops.deinit();
    try ops.writeU32(1);
    try ops.writeRenderOp(&.{ .set_attribute = .{ .node_id = text_id, .name = "class", .value = "big" } });

    for ([_][]const u8{ ".bouncy", "" }, [_][]const u8{ "big", "" }) |animation, class| {
        ops.buf.clearRetainingCapacity();
        try ops.writeU32(1);
        try ops.writeRenderOp(&.{ .set_attribute = .{ .node_id = text_id, .name = "class", .value = class } });
        const before = recorder.events.items.len;
        const bytes = (try host.emitOpsWire(tab_id, ops.buf.items, animation, null, true)).?;
        defer allocator.free(bytes);

        // The change of the class, and the styles that it leads to.
        const events = recorder.events.items[before..];
        try std.testing.expectEqual(@as(usize, 2), events.len);
        try std.testing.expectEqualSlices(u8, bytes, events[0].payload);
        for (events) |event| {
            var commit_dec = wire.Decoder.init(event.payload);
            var commit = try commit_dec.readRenderCommit(allocator);
            defer commit.deinit(allocator);
            try std.testing.expectEqualStrings(animation, commit.animation orelse "");
            try std.testing.expectEqual(animation.len == 0, commit.animation == null);
        }
    }
    try std.testing.expectError(error.InvalidArgument, host.emitOpsWire(tab_id, ops.buf.items, "\xff", null, true));
}

test "MockHost emits open_url and measure events for open tabs" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .programmatic, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    const tab_id = try host.createTab(null, null);

    for ([_]types.TabID{ tab_id, 999 }) |target| {
        var enc = wire.Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeOpenURL(&.{ .tab_id = target, .url = "https://other.example/", .target = .new_window, .has_user_activation = false });
        host.emitOpenURLWire(enc.buf.items);
        if (target == tab_id) try std.testing.expectEqualSlices(u8, enc.buf.items, recorder.events.items[0].payload);
        try enc.writeU8(0);
        host.emitOpenURLWire(enc.buf.items);

        host.emitMeasure(target, .once);
        host.emitMeasure(target, .until_stopped);
        host.emitMeasure(target, .stop);
    }
    try std.testing.expectEqual(@as(usize, 1), recorder.countOf(.open_url));
    try std.testing.expectEqual(@as(usize, 3), recorder.countOf(.measure));
    for (recorder.events.items[1..], [_]types.MeasureMode{ .once, .until_stopped, .stop }) |event, mode| {
        try std.testing.expectEqual(tab_id, event.tab_id);
        var dec = wire.Decoder.init(event.payload);
        try std.testing.expectEqual(types.Measure{ .tab_id = tab_id, .mode = mode }, try dec.readMeasure());
    }
}

/// The commits and what the pointer events since event `start` say.
fn hoverEventsSince(recorder: *TestEventRecorder, start: *usize) ![]u8 {
    const allocator = recorder.allocator;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (recorder.events.items[start.*..]) |event| switch (event.kind) {
        .render_commit => {
            var dec = wire.Decoder.init(event.payload);
            var commit = try dec.readRenderCommit(allocator);
            defer commit.deinit(allocator);
            try out.appendSlice(allocator, if (commit.ops.len > 0 and commit.ops[0] == .reset_document) "page " else "commit ");
        },
        .hover => {
            var dec = wire.Decoder.init(event.payload);
            const hover = try dec.readHover();
            try dec.expectEnd();
            try std.testing.expectEqual(event.tab_id, hover.tab_id);
            try out.appendSlice(allocator, if (hover.is_wanted) "wanted " else "unwanted ");
        },
        else => {},
    };
    start.* = recorder.events.items.len;
    return out.toOwnedSlice(allocator);
}

test "MockHost says which rules need the pointer" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    try host.registerStylesheet("/hover.vss", "text/vss", ".row:hover { bold(); }", false);
    const tab_id = try host.createTab(null, null);
    host.setViewport(tab_id, .{ .width = 400, .height = 800 });

    const cases = [_]struct { head: []const u8, is_wanted: bool }{
        .{ .head = "", .is_wanted = false },
        .{ .head = "<style>.row { bold(); } .row:active, .row[title=':hover'] { italic(); }</style>", .is_wanted = false },
        .{ .head = "<style>.row:hover { bold(); }</style>", .is_wanted = true },
        .{ .head = "<style>.nowhere:HOVER > .row { bold(); }</style>", .is_wanted = true },
        .{ .head = "<style>.row:not(:hover) { bold(); }</style>", .is_wanted = true },
        .{ .head = "<style>.row:is(.a, .b:where(:hover)) { bold(); }</style>", .is_wanted = true },
        .{ .head = "<style>VStack:has(> .row:hover) { bold(); }</style>", .is_wanted = true },
        .{ .head = "<style>.row:nth-child(1 of :hover) { bold(); }</style>", .is_wanted = true },
        .{ .head = "<style>.row { italic(); &amp;:hover { bold(); } }</style>", .is_wanted = true },
        .{ .head = "<style>.row:hover { --accent: .red; }</style>", .is_wanted = true },
        .{ .head = "<style>@layer a { @media (min-width: 9000px) { .row:hover { bold(); } } }</style>", .is_wanted = true },
        .{ .head = "<style>@supports (nothing) { .row:hover { bold(); } }</style>", .is_wanted = true },
        .{ .head = "<style type=\"text/gtk+vss\">.row:hover { bold(); }</style>", .is_wanted = false },
        .{ .head = "<link rel=\"stylesheet\" href=\"/hover.vss\"/>", .is_wanted = true },
        .{ .head = "<link rel=\"stylesheet\" href=\"/hover.vss\" media=\"(min-width: 9000px)\"/>", .is_wanted = true },
        .{ .head = "<link rel=\"stylesheet\" href=\"/nowhere.vss\" media=\"(min-width: 9000px)\"/>", .is_wanted = false },
        .{ .head = "<style>@import \"/hover.vss\" (min-width: 9000px);</style>", .is_wanted = true },
        .{ .head = "<style disabled=\"\">.row:hover { bold(); }</style>", .is_wanted = false },
        .{ .head = "<link rel=\"stylesheet\" href=\"/hover.vss\" disabled=\"\"/>", .is_wanted = false },
    };
    var start: usize = 0;
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.head});
        const page = try std.fmt.allocPrint(allocator, "<vml><head>{s}</head><body><Text class=\"row\">A</Text></body></vml>", .{case.head});
        defer allocator.free(page);
        _ = try host.loadVML(tab_id, "https://app.example/", page, false);
        // Every page starts with "not wanted", also after one that needed it.
        const events = try hoverEventsSince(&recorder, &start);
        defer allocator.free(events);
        try std.testing.expectEqualStrings(if (case.is_wanted) "page wanted " else "page ", events);
    }
}

test "MockHost says when a page starts and stops to need the pointer" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    try host.registerStylesheet("/late.vss", "text/vss", "Text { italic(); }", false);
    const tab_id = try host.createTab(null, null);
    _ = try host.loadVML(tab_id, "https://app.example/", "<vml><head><link rel=\"stylesheet\" href=\"/late.vss\"/></head>" ++
        "<body><Text class=\"row\">A</Text></body></vml>", false);
    const root_id = host.tabs.getPtr(tab_id).?.page.tree.root_id.?;

    var rules = [_]types.SubtreeNode{.{ .id = 901, .kind = .text, .text_value = ".row:hover { bold(); }" }};
    const style = types.SubtreeNode{ .id = 900, .kind = .element, .tag_name = "style", .children = &rules };
    const add = types.RenderOp{ .insert_subtree = .{ .parent_id = root_id, .previous_sibling_id = null, .node = style } };
    const Step = union(enum) { emit: types.RenderOp, resize: f64, hover: bool, late: []const u8, resync, copy };
    const steps = [_]struct { does: Step, expected: []const u8 }{
        .{ .does = .{ .emit = add }, .expected = "commit wanted " },
        .{ .does = .{ .hover = true }, .expected = "commit " },
        .{ .does = .{ .emit = .{ .set_text = .{ .node_id = 901, .text = "@media (min-width: 9000px) { .row:hover { bold(); } }" } } }, .expected = "commit commit " },
        .{ .does = .{ .resize = 10_000 }, .expected = "commit " },
        .{ .does = .{ .resize = 400 }, .expected = "commit " },
        // Without the rule, nobody says when the pointer leaves the row. So it is not there any more.
        .{ .does = .{ .emit = .{ .set_text = .{ .node_id = 901, .text = "" } } }, .expected = "commit unwanted " },
        .{ .does = .{ .emit = .{ .set_text = .{ .node_id = 901, .text = ".row:hover { bold(); }" } } }, .expected = "commit wanted " },
        // A full copy of the page starts again, too.
        .{ .does = .resync, .expected = "page wanted " },
        .{ .does = .copy, .expected = "page wanted " },
        .{ .does = .{ .emit = .{ .set_text = .{ .node_id = 901, .text = "" } } }, .expected = "commit unwanted " },
        .{ .does = .resync, .expected = "page " },
        .{ .does = .{ .emit = .{ .set_text = .{ .node_id = 901, .text = ".row:not(:hover) { bold(); }" } } }, .expected = "commit commit wanted " },
        .{ .does = .{ .emit = .{ .set_attribute = .{ .node_id = 900, .name = "disabled", .value = "" } } }, .expected = "commit commit unwanted " },
        .{ .does = .{ .emit = .{ .remove_attribute = .{ .node_id = 900, .name = "disabled" } } }, .expected = "commit commit wanted " },
        .{ .does = .{ .emit = .{ .remove_node = 900 } }, .expected = "commit commit unwanted " },
        // A stylesheet can arrive when the page is there already.
        .{ .does = .{ .late = "Text { italic(); } Text:hover { underline(); }" }, .expected = "commit wanted " },
    };
    var start = recorder.events.items.len;
    for (steps, 0..) |step, i| {
        errdefer std.debug.print("step {d}\n", .{i});
        switch (step.does) {
            .emit => |op| _ = try host.emitOpsSlice(tab_id, &.{op}, null, null, false),
            .resize => |width| host.setViewport(tab_id, .{ .width = width, .height = 800 }),
            .hover => |is_hovering| host.dispatchInput(tab_id, &.{ .hover = .{ .node_id = root_id + 1, .is_hovering = is_hovering } }, null),
            .late => |body| {
                try host.registerStylesheet("/late.vss", "text/vss", body, false);
                const op = types.RenderOp{ .set_attribute = .{ .node_id = root_id, .name = "title", .value = "B" } };
                _ = try host.emitOpsSlice(tab_id, &.{op}, null, null, false);
            },
            .resync => host.requestResync(tab_id),
            .copy => {
                var last = recorder.events.items.len;
                while (recorder.events.items[last - 1].kind != .render_commit) last -= 1;
                const copy = try allocator.dupe(u8, recorder.events.items[last - 1].payload);
                defer allocator.free(copy);
                host.emitCommitWire(copy);
            },
        }
        const events = try hoverEventsSince(&recorder, &start);
        defer allocator.free(events);
        try std.testing.expectEqualStrings(step.expected, events);
    }

    // For the scripts that this engine does not run.
    host.emitHover(tab_id, true);
    host.emitHover(tab_id, false);
    host.emitHover(999, true);
    const events = try hoverEventsSince(&recorder, &start);
    defer allocator.free(events);
    try std.testing.expectEqualStrings("wanted unwanted ", events);
}

/// The operations since event `start` that change what an element can get, as `id=modifiers`, with a `page` in front
/// for each document. Other operations only show that there was a commit.
fn preparationsSince(recorder: *TestEventRecorder, start: *usize) ![]u8 {
    const allocator = recorder.allocator;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (recorder.events.items[start.*..]) |event| {
        if (event.kind != .render_commit) continue;
        var dec = wire.Decoder.init(event.payload);
        var commit = try dec.readRenderCommit(allocator);
        defer commit.deinit(allocator);
        try out.appendSlice(allocator, "commit ");
        for (commit.ops) |*op| switch (op.*) {
            .reset_document => |*document| {
                try out.appendSlice(allocator, "page ");
                var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
                defer stack.deinit(allocator);
                for (document.templates) |*template| try stack.append(allocator, &template.node);
                try stack.append(allocator, &document.root);
                while (stack.pop()) |node| {
                    if (node.prepared_modifiers != 0) try out.print(allocator, "{s}={d} ", .{ node.tag_name, node.prepared_modifiers });
                    for (node.children) |*child| try stack.append(allocator, child);
                }
            },
            .set_prepared_modifiers => |s| try out.print(allocator, "{d}={d} ", .{ s.node_id, s.prepared_modifiers }),
            else => {},
        };
    }
    start.* = recorder.events.items.len;
    return out.toOwnedSlice(allocator);
}

test "MockHost says which modifiers an element can get, and when that changes" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    try host.registerDialectManifest(&.{ .dialect = "swiftui", .prepared_modifiers = &.{ "scaleEffect", "rotationEffect" } });
    try host.registerStylesheet("/wide.vss", "text/vss", "Text { rotationEffect(.degrees(2)); }", false);
    const tab_id = try host.createTab(null, null);
    host.setViewport(tab_id, .{ .width = 400, .height = 800 });
    var start = recorder.events.items.len;

    _ = try host.loadVML(tab_id, "https://app.example/", "<vml><head>" ++
        "<style>.card:hover .photo { scaleEffect(1.05); } Label:hover { rotationEffect(.degrees(2)); }</style>" ++
        "<link rel=\"stylesheet\" href=\"/wide.vss\" media=\"(min-width: 9000px)\"/>" ++
        "<Label template=\"disconnected\"/></head>" ++
        "<body><VStack class=\"card\"><Image class=\"photo\"/><Text>A</Text></VStack><Button/></body></vml>", false);
    const first = try preparationsSince(&recorder, &start);
    defer allocator.free(first);
    try std.testing.expectEqualStrings("commit page Text=2 Image=1 Label=2 ", first);

    const tree = &host.tabs.getPtr(tab_id).?.page.tree;
    const body = tree.nodes.getPtr(tree.root_id.?).?;
    const card = body.child_ids.items[0];
    const button = body.child_ids.items[1];
    const image = tree.nodes.getPtr(card).?.child_ids.items[0];
    const text = tree.nodes.getPtr(card).?.child_ids.items[1];

    var rules = [_]types.SubtreeNode{.{ .id = 901, .kind = .text, .text_value = ".card.open > *:active { scaleEffect(2); }" }};
    var media = [_]types.KeyValue{.{ .key = "media", .value = "(min-width: 9000px)" }};
    const style = types.SubtreeNode{ .id = 900, .kind = .element, .tag_name = "style", .attributes = &media, .children = &rules };
    var classes = [_]types.KeyValue{.{ .key = "class", .value = "photo" }};
    const photo = types.SubtreeNode{ .id = 902, .kind = .element, .tag_name = "Image", .attributes = &classes };

    const Step = union(enum) { emit: types.RenderOp, resize: f64, hover: bool, resync };
    const Expected = union(enum) { commits: usize, changes: []const struct { types.NodeID, u8 }, page: []const u8 };
    const steps = [_]struct { does: Step, expected: Expected }{
        // The state changes, but not what is possible.
        .{ .does = .{ .hover = true }, .expected = .{ .commits = 1 } },
        .{ .does = .{ .hover = false }, .expected = .{ .commits = 1 } },
        .{ .does = .{ .resize = 10_000 }, .expected = .{ .commits = 1 } },
        .{ .does = .{ .resize = 400 }, .expected = .{ .commits = 1 } },
        // A class
        .{ .does = .{ .emit = .{ .set_attribute = .{ .node_id = card, .name = "class", .value = "" } } }, .expected = .{ .changes = &.{.{ image, 0 }} } },
        .{ .does = .{ .emit = .{ .set_attribute = .{ .node_id = card, .name = "class", .value = "card open" } } }, .expected = .{ .changes = &.{.{ image, 1 }} } },
        // A stylesheet
        .{ .does = .{ .emit = .{ .insert_subtree = .{ .parent_id = button, .previous_sibling_id = null, .node = style } } }, .expected = .{ .changes = &.{.{ text, 3 }} } },
        .{ .does = .{ .emit = .{ .set_attribute = .{ .node_id = card, .name = "class", .value = "open" } } }, .expected = .{ .changes = &.{ .{ image, 0 }, .{ text, 2 } } } },
        .{ .does = .{ .emit = .{ .set_attribute = .{ .node_id = card, .name = "class", .value = "card" } } }, .expected = .{ .changes = &.{.{ image, 1 }} } },
        .{ .does = .{ .emit = .{ .set_text = .{ .node_id = 901, .text = "Button:active { scaleEffect(2); }" } } }, .expected = .{ .changes = &.{.{ button, 1 }} } },
        .{ .does = .{ .emit = .{ .set_attribute = .{ .node_id = 900, .name = "disabled", .value = "" } } }, .expected = .{ .changes = &.{.{ button, 0 }} } },
        .{ .does = .{ .emit = .{ .remove_attribute = .{ .node_id = 900, .name = "disabled" } } }, .expected = .{ .changes = &.{.{ button, 1 }} } },
        .{ .does = .{ .emit = .{ .remove_node = 900 } }, .expected = .{ .changes = &.{.{ button, 0 }} } },
        // A style attribute, and an element that comes later
        .{ .does = .{ .emit = .{ .set_attribute = .{ .node_id = button, .name = "style", .value = "scaleEffect(2)" } } }, .expected = .{ .changes = &.{.{ button, 1 }} } },
        .{ .does = .{ .emit = .{ .insert_subtree = .{ .parent_id = card, .previous_sibling_id = null, .node = photo } } }, .expected = .{ .changes = &.{.{ 902, 1 }} } },
        .{ .does = .resync, .expected = .{ .page = "commit page Button=1 Text=2 Image=1 Image=1 Label=2 " } },
    };
    for (steps, 0..) |step, i| {
        errdefer std.debug.print("step {d}\n", .{i});
        switch (step.does) {
            .emit => |op| _ = try host.emitOpsSlice(tab_id, &.{op}, null, null, false),
            .resize => |width| host.setViewport(tab_id, .{ .width = width, .height = 800 }),
            .hover => |is_hovering| host.dispatchInput(tab_id, &.{ .hover = .{ .node_id = card, .is_hovering = is_hovering } }, null),
            .resync => host.requestResync(tab_id),
        }
        const actual = try preparationsSince(&recorder, &start);
        defer allocator.free(actual);
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(allocator);
        switch (step.expected) {
            .commits => |count| for (0..count) |_| try expected.appendSlice(allocator, "commit "),
            .changes => |changes| {
                try expected.appendSlice(allocator, "commit commit ");
                for (changes) |change| try expected.print(allocator, "{d}={d} ", .{ change[0], change[1] });
            },
            .page => |page| try expected.appendSlice(allocator, page),
        }
        try std.testing.expectEqualStrings(expected.items, actual);
    }
}

test "MockHost sends the bytes of any event as they are" {
    const allocator = std.testing.allocator;
    for ([_]HostMode{ .local_vml, .programmatic }) |mode| {
        var recorder = TestEventRecorder{ .allocator = allocator };
        defer recorder.deinit();
        const host = try MockHost.create(allocator, mode, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
        defer host.destroy();
        host.start();
        const tab_id = try host.createTab(null, null);

        const cases = [_]struct { kind: u32, tab_id: types.TabID, payload: []const u8 }{
            .{ .kind = 1, .tab_id = tab_id, .payload = "\x02RYF and then nothing that makes sense" },
            .{ .kind = 1, .tab_id = tab_id, .payload = "" },
            .{ .kind = 11, .tab_id = tab_id, .payload = "\xff" },
            .{ .kind = 9, .tab_id = 999, .payload = "a tab that is not there" },
            .{ .kind = 4000, .tab_id = 0, .payload = "an event that nobody knows" },
        };
        for (cases, 0..) |case, i| {
            host.emitEvent(@enumFromInt(case.kind), case.tab_id, case.payload);
            try std.testing.expectEqual(i + 1, recorder.events.items.len);
            const event = recorder.events.items[i];
            try std.testing.expectEqual(case.kind, @intFromEnum(event.kind));
            try std.testing.expectEqual(case.tab_id, event.tab_id);
            try std.testing.expectEqualStrings(case.payload, event.payload);
        }
        // The engine has not read any of it.
        try std.testing.expectEqual(@as(u64, 1), host.tabs.getPtr(tab_id).?.peekNextSequence());

        host.shutdown();
        host.emitEvent(.console, tab_id, "a");
        try std.testing.expectEqual(cases.len, recorder.events.items.len);
    }
}

test "MockHost survives running out of memory while it emits" {
    try expectSurvivesOutOfMemory(struct {
        fn run(host: *MockHost, tab_id: types.TabID) void {
            host.registerDialectManifest(&.{ .dialect = "swiftui", .prepared_modifiers = &.{"scaleEffect"} }) catch {};
            _ = host.loadVML(tab_id, "https://app.example/", "<vml><head><style>:hover[name='B'] { --a: scaleEffect(2); var(--a); }</style></head>" ++
                "<body><Text name=\"A\" style=\"title(attr(name))\"/></body></vml>", false) catch {};
            const ops = [_]types.RenderOp{.{ .set_attribute = .{ .node_id = 6, .name = "name", .value = "B" } }};
            _ = host.emitOpsSlice(tab_id, &ops, ".bouncy", null, false) catch {};
            host.emitMeasure(tab_id, .once);
            host.emitHover(tab_id, true);
            host.emitOpenURLWire(&[_]u8{ 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, '/', 1, 1, 1, 1, 0, 0, 0, 'a' });
        }
    }.run);
}

test "MockHost repeats the document of an emitted reset_document after a resync" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    const tab_id = try host.createTab(null, null);
    _ = try host.loadVML(tab_id, "https://app.example/news", offline_page, false);

    var templates = [_]types.LifecycleTemplate{.{
        .kind = .launch,
        .presentation = .automatic,
        .node = .{ .id = 50, .kind = .element, .tag_name = "Spinner" },
    }};
    var ops = [_]types.RenderOp{.{ .reset_document = .{
        .url = "https://app.example/emitted",
        .title = "Emitted",
        .templates = &templates,
        .root = .{ .id = 40, .kind = .element, .tag_name = "VStack" },
    } }};

    _ = try host.emitOpsSlice(tab_id, &ops, null, null, false);
    host.requestResync(tab_id);
    {
        var commit = try expectLastDocument(&recorder);
        defer commit.deinit(allocator);
        const document = commit.ops[0].reset_document;
        try std.testing.expectEqualStrings("https://app.example/emitted", document.url);
        try std.testing.expectEqualStrings("Emitted", document.title.?);
        try std.testing.expect(!document.clears_saved_templates);
        try std.testing.expectEqual(@as(usize, 1), document.templates.len);
        try std.testing.expectEqualStrings("Spinner", document.templates[0].node.tag_name);
    }

    ops[0].reset_document.url = "https://app.example/commit";
    ops[0].reset_document.title = null;
    var enc = wire.Encoder.init(allocator);
    defer enc.deinit();
    try enc.writeRenderCommit(&.{ .tab_id = tab_id, .sequence = 9, .ops = &ops });
    host.emitCommitWire(enc.buf.items);
    host.requestResync(tab_id);
    {
        var commit = try expectLastDocument(&recorder);
        defer commit.deinit(allocator);
        try std.testing.expectEqual(@as(u64, 10), commit.sequence);
        const document = commit.ops[0].reset_document;
        try std.testing.expectEqualStrings("https://app.example/commit", document.url);
        try std.testing.expectEqual(@as(?[]const u8, null), document.title);
        try std.testing.expectEqual(@as(usize, 1), document.templates.len);
    }
}

test "MockHost survives running out of memory while it sends documents" {
    try expectSurvivesOutOfMemory(struct {
        fn run(host: *MockHost, tab_id: types.TabID) void {
            _ = host.loadVML(tab_id, "https://app.example/news", offline_page, false) catch {};
            host.requestResync(tab_id);
        }
    }.run);
    try expectSurvivesOutOfMemory(struct {
        fn run(host: *MockHost, tab_id: types.TabID) void {
            var templates = [_]types.LifecycleTemplate{.{
                .kind = .launch,
                .presentation = .automatic,
                .node = .{ .id = 50, .kind = .element, .tag_name = "Spinner" },
            }};
            var ops = [_]types.RenderOp{.{ .reset_document = .{
                .url = "https://app.example/",
                .title = "Emitted",
                .templates = &templates,
                .root = .{ .id = 40, .kind = .element, .tag_name = "VStack" },
            } }};
            _ = host.emitOpsSlice(tab_id, &ops, null, null, false) catch {};
            host.requestResync(tab_id);
        }
    }.run);
}

test "MockHost drops a record with bytes left over" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .programmatic, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    const tab_id = try host.createTab(null, null);

    // Each record is sent twice: as it is, and with one more byte.
    for ([_][]const u8{ "", "\x00" }) |extra| {
        var enc = wire.Encoder.init(allocator);
        defer enc.deinit();

        try enc.writeInputEvent(&.{ .activate = 1 });
        try enc.buf.appendSlice(allocator, extra);
        host.dispatchInputWire(tab_id, enc.buf.items);

        enc.buf.clearRetainingCapacity();
        try enc.writeClientProfile(&.{});
        try enc.buf.appendSlice(allocator, extra);
        host.setClientProfileWire(tab_id, enc.buf.items);

        enc.buf.clearRetainingCapacity();
        try enc.writeReachability(&.{});
        try enc.buf.appendSlice(allocator, extra);
        host.setNetworkReachabilityWire(enc.buf.items);

        enc.buf.clearRetainingCapacity();
        try enc.writeDialogRequest(&.{ .id = 1, .tab_id = tab_id, .kind = .alert, .origin = "https://app.example", .message = "Hi" });
        try enc.buf.appendSlice(allocator, extra);
        host.emitDialogWire(enc.buf.items);

        // Each time, somebody waits for the answer.
        try emitTestDialog(host, tab_id, 2);
        enc.buf.clearRetainingCapacity();
        try enc.writeDialogResponse(&.{ .accepted = true });
        try enc.buf.appendSlice(allocator, extra);
        host.respondDialogWire(2, enc.buf.items);

        enc.buf.clearRetainingCapacity();
        try enc.writeNavigationEvent(&.{ .tab_id = tab_id, .kind = .committed, .url = "https://app.example/" });
        try enc.buf.appendSlice(allocator, extra);
        host.emitNavigationWire(enc.buf.items);

        enc.buf.clearRetainingCapacity();
        try enc.writeNavigationFailure(&.{ .tab_id = tab_id, .url = "https://app.example/", .message = "Gone" });
        try enc.buf.appendSlice(allocator, extra);
        host.emitNavigationFailureWire(tab_id, enc.buf.items);

        enc.buf.clearRetainingCapacity();
        try enc.writeConnectionState(&.connecting);
        try enc.buf.appendSlice(allocator, extra);
        host.simulateConnectionStateWire(tab_id, enc.buf.items);

        enc.buf.clearRetainingCapacity();
        try enc.writeFontFacePayload(&.{ .tab_id = tab_id, .family = "Inter" });
        try enc.buf.appendSlice(allocator, extra);
        host.emitFontFaceWire(enc.buf.items);

        enc.buf.clearRetainingCapacity();
        try enc.writeU32(0);
        try enc.buf.appendSlice(allocator, extra);
        if (host.emitOpsWire(tab_id, enc.buf.items, "", null, false)) |_| {
            try std.testing.expectEqualStrings("", extra);
        } else |err| {
            try std.testing.expectEqual(error.InvalidArgument, err);
        }
    }

    try std.testing.expectEqual(@as(usize, 1), host.recorded_inputs.len());
    try std.testing.expectEqual(@as(usize, 1), host.recorded_dialogs.items.len);
    try std.testing.expectEqual(@as(usize, 1), host.recorded_profiles.items.len);
    try std.testing.expectEqual(@as(usize, 1), host.recorded_reachability.items.len);
    try std.testing.expectEqual(@as(usize, 1 + 2), recorder.countOf(.dialog_request));
    for ([_]EventKind{ .navigation, .navigation_failure, .connection_state, .font_face, .render_commit }) |kind| {
        try std.testing.expectEqual(@as(usize, 1), recorder.countOf(kind));
    }
}

test "MockHost sends the control state that an attribute changes" {
    const allocator = std.testing.allocator;
    const text = struct {
        fn state(value: []const u8, start: ?i32, end: ?i32) types.ControlState {
            return .{ .text = .{ .value = value, .selection_start = start, .selection_end = end } };
        }
    }.state;
    const Case = struct {
        control: []const u8,
        name: []const u8,
        /// Null removes the attribute.
        value: ?[]const u8,
        /// Null if nothing changes.
        expected: ?types.ControlState,
    };
    const cases = [_]Case{
        .{ .control = "<TextField value=\"a\"/>", .name = "value", .value = "b", .expected = text("b", null, null) },
        .{ .control = "<TextField value=\"a\"/>", .name = "value", .value = "a", .expected = null },
        .{ .control = "<TextField value=\"a\"/>", .name = "value", .value = null, .expected = text("", null, null) },
        .{ .control = "<TextField value=\"abcd\" selectionStart=\"2\" selectionEnd=\"3\"/>", .name = "value", .value = "A new name", .expected = text("A new name", null, null) },
        .{ .control = "<TextField value=\"abcd\" selectionStart=\"2\" selectionEnd=\"3\"/>", .name = "value", .value = "abcd", .expected = null },
        .{ .control = "<TextField value=\"a\"/>", .name = "prompt", .value = "Name", .expected = null },
        .{ .control = "<TextField value=\"abc\"/>", .name = "selectionStart", .value = "2", .expected = text("abc", 2, null) },
        .{ .control = "<Toggle isOn=\"false\"/>", .name = "isOn", .value = "true", .expected = .{ .checked = true } },
        .{ .control = "<Toggle isOn=\"true\"/>", .name = "isOn", .value = null, .expected = .{ .checked = false } },
        .{ .control = "<Toggle isOn=\"true\"/>", .name = "isOn", .value = "maybe", .expected = .{ .checked = false } },
        .{ .control = "<Toggle isOn=\"false\"/>", .name = "isOn", .value = "maybe", .expected = null },
        .{ .control = "<Toggle/>", .name = "disabled", .value = "true", .expected = null },
        .{ .control = "<DisclosureGroup/>", .name = "isExpanded", .value = "true", .expected = .{ .checked = true } },
        // Without the attribute, or if it cannot be read, the default counts.
        .{ .control = "<Section/>", .name = "isExpanded", .value = "false", .expected = .{ .checked = false } },
        .{ .control = "<Section isExpanded=\"false\"/>", .name = "isExpanded", .value = null, .expected = .{ .checked = true } },
        .{ .control = "<Section isExpanded=\"false\"/>", .name = "isExpanded", .value = "maybe", .expected = .{ .checked = true } },
        .{ .control = "<Volume value=\"7\"/>", .name = "value", .value = null, .expected = .{ .numeric = .{ .value = 5 } } },
        .{ .control = "<Volume value=\"7\"/>", .name = "value", .value = "loud", .expected = .{ .numeric = .{ .value = 5 } } },
        .{ .control = "<Volume/>", .name = "min", .value = "1", .expected = .{ .numeric = .{ .value = 5, .min = 1 } } },
        .{ .control = "<Slider value=\"5\" min=\"1\"/>", .name = "value", .value = "7", .expected = .{ .numeric = .{ .value = 7, .min = 1 } } },
        .{ .control = "<Slider value=\"5\" min=\"1\"/>", .name = "value", .value = "5.0", .expected = null },
        .{ .control = "<Slider value=\"5\" min=\"1\"/>", .name = "value", .value = "x", .expected = .{ .numeric = .{ .value = 1, .min = 1 } } },
        .{ .control = "<Slider/>", .name = "min", .value = "3", .expected = .{ .numeric = .{ .value = 3, .min = 3 } } },
        .{ .control = "<Slider min=\"3\"/>", .name = "min", .value = "NaN", .expected = .{ .numeric = .{ .value = 0 } } },
        .{ .control = "<Slider value=\"5\" min=\"1\"/>", .name = "value", .value = null, .expected = .{ .numeric = .{ .value = 1, .min = 1 } } },
        .{ .control = "<Slider value=\"5\" min=\"1\"/>", .name = "min", .value = null, .expected = .{ .numeric = .{ .value = 5 } } },
        .{ .control = "<Slider value=\"5\"/>", .name = "max", .value = "9", .expected = .{ .numeric = .{ .value = 5, .max = 9 } } },
        .{ .control = "<Slider value=\"5\"/>", .name = "step", .value = "0.5", .expected = .{ .numeric = .{ .value = 5, .step = 0.5 } } },
        .{ .control = "<Picker selection=\"a\"/>", .name = "selection", .value = "b", .expected = .{ .selection = &.{"b"} } },
        .{ .control = "<Picker selection=\"a\"/>", .name = "selection", .value = "[\"a\",\"b\"]", .expected = .{ .selection = &.{ "a", "b" } } },
        .{ .control = "<Picker selection=\"a,b\"/>", .name = "multiple", .value = "true", .expected = null },
        .{ .control = "<Picker selection=\"a\"/>", .name = "selection", .value = null, .expected = .{ .selection = &.{} } },
        .{ .control = "<ListView SelectedItems=\"a,b\"/>", .name = "SelectionMode", .value = "Multiple", .expected = .{ .selection = &.{ "a", "b" } } },
        .{ .control = "<ListView SelectedItems=\"a,b\" SelectionMode=\"extended\"/>", .name = "SelectionMode", .value = "Single", .expected = .{ .selection = &.{"a,b"} } },
        .{ .control = "<ListView SelectedItems=\"a,b\"/>", .name = "multiple", .value = "true", .expected = null },
        .{ .control = "<DatePicker selection=\"2026-12-22\"/>", .name = "selection", .value = "2026-12-24", .expected = .{ .date = "2026-12-24T00:00" } },
        // The moment when the page came
        .{ .control = "<DatePicker selection=\"2026-12-22\"/>", .name = "selection", .value = null, .expected = .{ .date = "2026-12-24T17:30" } },
        .{ .control = "<DatePicker selection=\"2026-12-22\"/>", .name = "selection", .value = "tomorrow", .expected = .{ .date = "2026-12-24T17:30" } },
        .{ .control = "<DatePicker selection=\"2026-12-22T12:00\"/>", .name = "displayedComponents", .value = "hourAndMinute", .expected = .{ .date = "12:00" } },
        .{ .control = "<DatePicker selection=\"2026-12-22T12:00:07\"/>", .name = "displayedComponents", .value = "hourMinuteAndSecond", .expected = .{ .date = "12:00:07" } },
        .{ .control = "<DatePicker selection=\"2026-12-22\"/>", .name = "min", .value = "2027-01-01", .expected = .{ .date = "2027-01-01T00:00" } },
        .{ .control = "<ColorPicker selection=\"red\"/>", .name = "selection", .value = "reddish", .expected = .{ .color = "#000000" } },
        .{ .control = "<ColorPicker selection=\"#ff800066\"/>", .name = "supportsOpacity", .value = "false", .expected = .{ .color = "#ff8000" } },
        .{ .control = "<MultiDatePicker selection=\"2026-12-24, 2026-12-31\"/>", .name = "max", .value = "2026-12-24", .expected = .{ .multi_date = &.{"2026-12-24"} } },
        // The range moves the value, and the attribute counts again when it is gone.
        .{ .control = "<Slider value=\"7\"/>", .name = "max", .value = "5", .expected = .{ .numeric = .{ .value = 5, .max = 5 } } },
        .{ .control = "<Slider value=\"7\" max=\"5\"/>", .name = "max", .value = null, .expected = .{ .numeric = .{ .value = 7 } } },
        // What a field with one line or of a `type` cannot have
        .{ .control = "<TextField value=\" a@b.c \"/>", .name = "type", .value = "email", .expected = text("a@b.c", null, null) },
        .{ .control = "<TextField value=\"1,5\"/>", .name = "type", .value = "number", .expected = text("", null, null) },
        .{ .control = "<TextField value=\"a&#10;b\" axis=\"vertical\"/>", .name = "axis", .value = "horizontal", .expected = text("ab", null, null) },
        .{ .control = "<MultiDatePicker/>", .name = "selection", .value = "2026-12-24", .expected = .{ .multi_date = &.{"2026-12-24"} } },
        .{ .control = "<MultiDatePicker selection=\"2026-12-24\"/>", .name = "selection", .value = null, .expected = .{ .multi_date = &.{} } },
        .{ .control = "<ColorPicker selection=\"red\"/>", .name = "selection", .value = "blue", .expected = .{ .color = "#0000ff" } },
        .{ .control = "<ColorPicker selection=\"red\"/>", .name = "selection", .value = null, .expected = .{ .color = "#000000" } },
        .{ .control = "<Text>a</Text>", .name = "value", .value = "b", .expected = null },
        // The attribute of the toolkit counts before its alias `value`.
        .{ .control = "<TextField value=\"a\"/>", .name = "text", .value = "b", .expected = text("b", null, null) },
        .{ .control = "<TextField text=\"a\"/>", .name = "value", .value = "b", .expected = null },
        .{ .control = "<TextField text=\"a\" value=\"b\"/>", .name = "value", .value = "c", .expected = null },
        .{ .control = "<TextField text=\"a\" value=\"b\"/>", .name = "value", .value = null, .expected = null },
        .{ .control = "<TextField text=\"a\" value=\"b\"/>", .name = "text", .value = null, .expected = text("b", null, null) },
        // Other dialects, and an element of an app.
        .{ .control = "<TextBox Text=\"Ada\"/>", .name = "Text", .value = "Bob", .expected = text("Bob", null, null) },
        .{ .control = "<TextBox Text=\"Ada\"/>", .name = "value", .value = "Bob", .expected = null },
        .{ .control = "<TextBox value=\"Ada\"/>", .name = "value", .value = "Bob", .expected = text("Bob", null, null) },
        .{ .control = "<TextBox Text=\"Ada\"/>", .name = "SelectionStart", .value = "2", .expected = text("Ada", 2, null) },
        .{ .control = "<TextBox Text=\"Ada\"/>", .name = "SelectionLength", .value = "2", .expected = null },
        .{ .control = "<TextBox Text=\"Ada\"/>", .name = "selectionStart", .value = "2", .expected = null },
        .{ .control = "<PasswordBox/>", .name = "Password", .value = "a", .expected = text("a", null, null) },
        .{ .control = "<CheckBox IsChecked=\"False\"/>", .name = "IsChecked", .value = "True", .expected = .{ .checked = true } },
        .{ .control = "<RatingControl Value=\"4\"/>", .name = "Value", .value = "5", .expected = .{ .numeric = .{ .value = 5 } } },
        .{ .control = "<RatingControl Value=\"4\"/>", .name = "value", .value = "5", .expected = null },
        .{ .control = "<RatingControl Value=\"4\"/>", .name = "max", .value = "5", .expected = null },
        .{ .control = "<NumberBox Value=\"4\"/>", .name = "Minimum", .value = "1", .expected = .{ .numeric = .{ .value = 4, .min = 1 } } },
        .{ .control = "<NumberBox Value=\"4\" Maximum=\"9\"/>", .name = "Maximum", .value = null, .expected = .{ .numeric = .{ .value = 4 } } },
        .{ .control = "<NumberBox Value=\"4\"/>", .name = "SmallChange", .value = "2", .expected = .{ .numeric = .{ .value = 4, .step = 2 } } },
        .{ .control = "<NumberBox Value=\"4\" Minimum=\"1\"/>", .name = "min", .value = "2", .expected = null },
        .{ .control = "<Slider value=\"5\" Minimum=\"1\"/>", .name = "min", .value = "2", .expected = .{ .numeric = .{ .value = 5, .min = 2 } } },
        .{ .control = "<Slider value=\"5\" min=\"2\"/>", .name = "Minimum", .value = "1", .expected = null },
        .{ .control = "<Slider value=\"5\" min=\"2\" Minimum=\"1\"/>", .name = "min", .value = null, .expected = .{ .numeric = .{ .value = 5, .min = 1 } } },
        .{ .control = "<Gauge value=\"1\"/>", .name = "value", .value = "2", .expected = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} {s}={?s}\n", .{ case.control, case.name, case.value });
        var rec = TestEventRecorder{ .allocator = allocator };
        defer rec.deinit();
        const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &rec } });
        defer host.destroy();
        host.start();
        try host.registerDialectManifest(&vml_custom_elements.test_manifest);
        // 24 December 2026, 17:30:15
        host.setTime(1798133415);
        const tab_id = try host.createTab(null, null);
        const page = try std.fmt.allocPrint(allocator, "<VStack>{s}</VStack>", .{case.control});
        defer allocator.free(page);
        _ = try host.loadVML(tab_id, "https://app.example/", page, false);
        const id = try firstChildID(host, tab_id);

        const op: types.RenderOp = if (case.value) |value|
            .{ .set_attribute = .{ .node_id = id, .name = case.name, .value = value } }
        else
            .{ .remove_attribute = .{ .node_id = id, .name = case.name } };
        const sent = (try host.emitOpsSlice(tab_id, &.{op}, ".bouncy", null, true)).?;
        defer allocator.free(sent);
        try std.testing.expectEqual(@as(usize, 2), rec.countOf(.render_commit));

        var dec = wire.Decoder.init(sent);
        var commit = try dec.readRenderCommit(allocator);
        defer commit.deinit(allocator);
        try std.testing.expectEqual(@as(u64, 2), commit.sequence);
        try std.testing.expectEqualStrings(".bouncy", commit.animation.?);
        try std.testing.expectEqual(@as(usize, if (case.expected == null) 1 else 2), commit.ops.len);
        try std.testing.expect(commit.ops[0] == std.meta.activeTag(op));
        if (case.expected) |expected| {
            const added = commit.ops[1].set_control_state;
            try std.testing.expectEqual(id, added.node_id);
            try std.testing.expectEqual(@as(u64, 0), added.acknowledged_edit_revision);
            try std.testing.expect(expected.eql(added.state));
        }

        // The client gets the same bytes.
        var last: []const u8 = "";
        for (rec.events.items) |event| if (event.kind == .render_commit) {
            last = event.payload;
        };
        try std.testing.expectEqualSlices(u8, sent, last);

        // The change is sent once.
        const again = (try host.emitOpsSlice(tab_id, &.{op}, null, null, true)).?;
        defer allocator.free(again);
        try expectAddedStates(again, 1, &.{});
    }
}

fn firstChildID(host: *MockHost, tab_id: types.TabID) !types.NodeID {
    const allocator = std.testing.allocator;
    const tree = try host.query(allocator, .tab_tree, tab_id);
    defer allocator.free(tree);
    var dec = wire.Decoder.init(tree);
    var root = try dec.readSubtreeNode(allocator);
    defer root.deinit(allocator);
    return root.children[0].children[0].id;
}

/// Compares the control states that the engine added after the first `own_count` operations.
fn expectAddedStates(commit_wire: []const u8, own_count: usize, expected: []const types.ControlState) !void {
    var dec = wire.Decoder.init(commit_wire);
    var commit = try dec.readRenderCommit(std.testing.allocator);
    defer commit.deinit(std.testing.allocator);
    try std.testing.expectEqual(own_count + expected.len, commit.ops.len);
    for (commit.ops[own_count..], expected) |op, state| try std.testing.expect(state.eql(op.set_control_state.state));
}

test "MockHost selects the row with an empty tag, as long as nothing else is selected" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    try host.registerDialectManifest(&vml_custom_elements.test_manifest);
    const tab_id = try host.createTab(null, null);
    // The IDs are 1 for the document, 2 for the <VStack>, 3 for the <Picker>, 4 and 5.
    _ = try host.loadVML(tab_id, "https://app.example/", "<VStack><Picker><Text tag=\"a\"/><Picker selection=\"b\"/></Picker></VStack>", false);
    const picker = try firstChildID(host, tab_id);
    const row = picker + 1;
    const inner = picker + 2;

    var empty_tag = [_]types.KeyValue{.{ .key = "tag", .value = "" }};
    var new_rows = [_]types.SubtreeNode{.{ .id = 21, .kind = .element, .tag_name = "Text", .attributes = &empty_tag }};
    const group = types.SubtreeNode{ .id = 20, .kind = .element, .tag_name = "Group", .children = &new_rows };
    const none = types.ControlState{ .selection = &.{} };
    const empty = types.ControlState{ .selection = &.{""} };
    const steps = [_]struct { types.RenderOp, []const types.ControlState }{
        .{ .{ .insert_subtree = .{ .parent_id = picker, .previous_sibling_id = null, .node = group } }, &.{empty} },
        .{ .{ .set_attribute = .{ .node_id = row, .name = "tag", .value = "" } }, &.{} },
        .{ .{ .remove_node = 20 }, &.{} },
        .{ .{ .set_attribute = .{ .node_id = row, .name = "tag", .value = "a" } }, &.{none} },
        .{ .{ .insert_subtree = .{ .parent_id = picker, .previous_sibling_id = null, .node = group } }, &.{empty} },
        .{ .{ .remove_node = 21 }, &.{none} },
        // The rows of the inner control are not those of the outer one.
        .{ .{ .insert_subtree = .{ .parent_id = inner, .previous_sibling_id = null, .node = new_rows[0] } }, &.{} },
        .{ .{ .remove_attribute = .{ .node_id = inner, .name = "selection" } }, &.{empty} },
        .{ .{ .set_attribute = .{ .node_id = row, .name = "tag", .value = "" } }, &.{empty} },
        .{ .{ .set_attribute = .{ .node_id = picker, .name = "selection", .value = "[]" } }, &.{none} },
        .{ .{ .set_attribute = .{ .node_id = picker, .name = "selection", .value = "" } }, &.{empty} },
        // What the user or a script has selected stays.
        .{ .{ .set_control_state = .{ .node_id = picker, .state = none } }, &.{} },
        .{ .{ .set_attribute = .{ .node_id = row, .name = "tag", .value = "a" } }, &.{} },
        .{ .{ .set_attribute = .{ .node_id = row, .name = "tag", .value = "" } }, &.{} },
    };
    for (steps, 0..) |step, i| {
        errdefer std.debug.print("step {d}\n", .{i});
        const sent = (try host.emitOpsSlice(tab_id, &.{step[0]}, null, null, true)).?;
        defer allocator.free(sent);
        try expectAddedStates(sent, 1, step[1]);
    }
}

test "MockHost writes the value of a script and of the user as it writes every other one" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    try host.registerDialectManifest(&vml_custom_elements.test_manifest);
    host.setTime(1798133415);
    var zone = [_]types.KeyValue{.{ .key = "tz", .value = "Europe/Berlin" }};
    const tab_id = try host.createTab(null, &.{ .params = &zone });
    const cases = [_]struct { control: []const u8, state: types.ControlState, script: types.ControlState, user: ?types.ControlState = null }{
        .{ .control = "<ColorPicker selection=\"red\"/>", .state = .{ .color = "rgb(26 43 60)" }, .script = .{ .color = "#1a2b3c" } },
        .{ .control = "<ColorPicker selection=\"red\"/>", .state = .{ .color = "reddish" }, .script = .{ .color = "#000000" }, .user = .{ .color = "#ff0000" } },
        .{ .control = "<DatePicker selection=\"2026-01-01\"/>", .state = .{ .date = "2026-12-24T17:30:00Z" }, .script = .{ .date = "2026-12-24T18:30" } },
        .{ .control = "<DatePicker selection=\"2026-01-01\"/>", .state = .{ .date = "" }, .script = .{ .date = "2026-12-24T18:30" }, .user = .{ .date = "2026-01-01T00:00" } },
        .{ .control = "<Slider value=\"1\" max=\"5\"/>", .state = .{ .numeric = .{ .value = 9 } }, .script = .{ .numeric = .{ .value = 5, .max = 5 } } },
        .{ .control = "<TextField type=\"email\"/>", .state = .{ .text = .{ .value = " a " } }, .script = .{ .text = .{ .value = "a" } }, .user = .{ .text = .{ .value = " a " } } },
        .{ .control = "<Toggle isOn=\"true\"/>", .state = .{ .text = .{ .value = "a" } }, .script = .{ .checked = false }, .user = .{ .checked = true } },
        // The manifest says nothing about this one.
        .{ .control = "<Unknown/>", .state = .{ .color = "reddish" }, .script = .{ .color = "reddish" } },
    };
    for (cases) |case| for ([_]u64{ 0, 1 }) |revision| {
        errdefer std.debug.print("{s}, revision {d}\n", .{ case.control, revision });
        const page = try std.fmt.allocPrint(allocator, "<VStack>{s}</VStack>", .{case.control});
        defer allocator.free(page);
        _ = try host.loadVML(tab_id, "https://app.example/", page, false);
        const id = try firstChildID(host, tab_id);
        const op = types.RenderOp{ .set_control_state = .{ .node_id = id, .state = case.state, .acknowledged_edit_revision = revision } };
        const sent = (try host.emitOpsSlice(tab_id, &.{op}, null, null, true)).?;
        defer allocator.free(sent);
        var dec = wire.Decoder.init(sent);
        var commit = try dec.readRenderCommit(allocator);
        defer commit.deinit(allocator);
        try std.testing.expectEqual(1, commit.ops.len);
        const answer = commit.ops[0].set_control_state;
        try std.testing.expectEqual(revision, answer.acknowledged_edit_revision);
        const expected = if (revision == 0) case.script else case.user orelse case.script;
        try std.testing.expect(expected.eql(answer.state));
        try std.testing.expect(expected.eql(host.tabs.getPtr(tab_id).?.page.tree.nodes.get(id).?.control_state));
    };
}

test "MockHost adds one control state for each node, and none that the client has already" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    try host.registerDialectManifest(&vml_custom_elements.test_manifest);
    const tab_id = try host.createTab(null, null);
    _ = try host.loadVML(tab_id, "https://app.example/", "<VStack><Slider value=\"5\"/></VStack>", false);
    const id = try firstChildID(host, tab_id);
    const set = struct {
        fn op(node_id: types.NodeID, name: []const u8, value: []const u8) types.RenderOp {
            return .{ .set_attribute = .{ .node_id = node_id, .name = name, .value = value } };
        }
    }.op;
    const slider = types.ControlState{ .numeric = .{ .value = 7 } };
    const send = types.RenderOp{ .set_control_state = .{ .node_id = id, .state = slider } };
    const toggle = types.RenderOp{ .insert_subtree = .{ .parent_id = id, .previous_sibling_id = null, .node = .{
        .id = 900,
        .kind = .element,
        .tag_name = "Toggle",
        .control_state = .{ .checked = false },
    } } };

    const cases = [_]struct { ops: []const types.RenderOp, added: []const types.ControlState }{
        .{ .ops = &.{ set(id, "value", "6"), set(id, "max", "9"), set(id, "value", "8") }, .added = &.{.{ .numeric = .{ .value = 8, .max = 9 } }} },
        .{ .ops = &.{ set(id, "value", "1"), set(id, "value", "8") }, .added = &.{} },
        .{ .ops = &.{ set(id, "value", "7"), send }, .added = &.{} },
        .{ .ops = &.{ send, set(id, "value", "6") }, .added = &.{} },
        .{ .ops = &.{toggle}, .added = &.{} },
        .{ .ops = &.{ toggle, set(900, "isOn", "true") }, .added = &.{.{ .checked = true }} },
        .{ .ops = &.{ set(900, "isOn", "false"), .{ .remove_node = 900 } }, .added = &.{} },
        .{ .ops = &.{set(12345, "value", "1")}, .added = &.{} },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const sent = (try host.emitOpsSlice(tab_id, case.ops, null, null, true)).?;
        defer allocator.free(sent);
        try expectAddedStates(sent, case.ops.len, case.added);
    }

    // What the user has typed since then counts, too.
    _ = try host.loadVML(tab_id, "https://app.example/", "<VStack><TextField value=\"\"/></VStack>", false);
    const field = try firstChildID(host, tab_id);
    host.dispatchInput(tab_id, &.{ .edit_control = .{ .node_id = field, .state = .{ .text = .{ .value = "tea" } }, .edit_revision = 1 } }, null);
    const cleared = (try host.emitOpsSlice(tab_id, &.{set(field, "value", "")}, null, null, true)).?;
    defer allocator.free(cleared);
    try expectAddedStates(cleared, 1, &.{.{ .text = .{ .value = "" } }});

    // It stays if the page changes an attribute that does not count, or removes one that is not there.
    _ = try host.loadVML(tab_id, "https://app.example/", "<VStack><TextField text=\"a\"/></VStack>", false);
    const kept = try firstChildID(host, tab_id);
    host.dispatchInput(tab_id, &.{ .edit_control = .{ .node_id = kept, .state = .{ .text = .{ .value = "tea" } }, .edit_revision = 1 } }, null);
    const others = [_]types.RenderOp{ .{ .remove_attribute = .{ .node_id = kept, .name = "value" } }, set(kept, "value", "b") };
    const unchanged = (try host.emitOpsSlice(tab_id, &others, null, null, true)).?;
    defer allocator.free(unchanged);
    try expectAddedStates(unchanged, others.len, &.{});
    try std.testing.expectEqualStrings("tea", host.tabs.getPtr(tab_id).?.page.tree.nodes.get(kept).?.control_state.text.value);
}

test "MockHost goes back to the default when a page takes the value away, unless somebody has set another one" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    try host.registerDialectManifest(&vml_custom_elements.test_manifest);
    const tab_id = try host.createTab(null, null);

    const Step = union(enum) {
        user: types.ControlState,
        /// The property of the element, which is no attribute
        script: types.ControlState,
        set: types.KeyValue,
        remove: []const u8,
    };
    const typed = types.ControlState{ .text = .{ .value = "tea" } };
    const closed = types.ControlState{ .checked = false };
    const open = types.ControlState{ .checked = true };
    const cases = [_]struct { control: []const u8, steps: []const Step, expected: types.ControlState }{
        // As with `value` and `defaultValue` in a browser
        .{ .control = "<TextField value=\"a\"/>", .steps = &.{ .{ .user = typed }, .{ .remove = "value" } }, .expected = typed },
        .{ .control = "<TextField value=\"a\"/>", .steps = &.{ .{ .script = typed }, .{ .remove = "value" } }, .expected = typed },
        .{ .control = "<TextField text=\"a\" value=\"b\"/>", .steps = &.{ .{ .user = typed }, .{ .remove = "text" } }, .expected = typed },
        .{ .control = "<Section isExpanded=\"true\"/>", .steps = &.{ .{ .user = closed }, .{ .remove = "isExpanded" } }, .expected = closed },
        .{ .control = "<Section/>", .steps = &.{ .{ .user = closed }, .{ .remove = "isExpanded" } }, .expected = closed },
        // What the page sets always counts, and then nobody has set another one since.
        .{ .control = "<Section/>", .steps = &.{ .{ .user = closed }, .{ .set = .{ .key = "isExpanded", .value = "false" } }, .{ .remove = "isExpanded" } }, .expected = open },
        .{ .control = "<TextField value=\"a\"/>", .steps = &.{ .{ .user = typed }, .{ .set = .{ .key = "value", .value = "" } }, .{ .remove = "value" } }, .expected = .{ .text = .{ .value = "" } } },
        .{ .control = "<TextField text=\"a\"/>", .steps = &.{ .{ .user = typed }, .{ .set = .{ .key = "value", .value = "b" } }, .{ .remove = "text" } }, .expected = typed },
        // Other attributes do not take the value away either.
        .{ .control = "<Picker selection=\"a,b\"/>", .steps = &.{ .{ .user = .{ .selection = &.{"c"} } }, .{ .set = .{ .key = "multiple", .value = "" } } }, .expected = .{ .selection = &.{"c"} } },
        .{ .control = "<Slider/>", .steps = &.{ .{ .user = .{ .numeric = .{ .value = 7 } } }, .{ .set = .{ .key = "min", .value = "3" } } }, .expected = .{ .numeric = .{ .value = 7, .min = 3 } } },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const page = try std.fmt.allocPrint(allocator, "<VStack>{s}</VStack>", .{case.control});
        defer allocator.free(page);
        _ = try host.loadVML(tab_id, "https://app.example/", page, false);
        const id = try firstChildID(host, tab_id);
        for (case.steps, 1..) |step, revision| {
            const op: types.RenderOp = switch (step) {
                .user => |state| {
                    host.dispatchInput(tab_id, &.{ .edit_control = .{ .node_id = id, .state = state, .edit_revision = revision } }, null);
                    continue;
                },
                .script => |state| .{ .set_control_state = .{ .node_id = id, .state = state } },
                .set => |attribute| .{ .set_attribute = .{ .node_id = id, .name = attribute.key, .value = attribute.value } },
                .remove => |name| .{ .remove_attribute = .{ .node_id = id, .name = name } },
            };
            _ = try host.emitOpsSlice(tab_id, &.{op}, null, null, false);
        }
        const node = host.tabs.getPtr(tab_id).?.page.tree.nodes.getPtr(id).?;
        try std.testing.expect(case.expected.eql(node.control_state));
        const is_checked = node.interaction_states & types.InteractionStates.checked != 0;
        try std.testing.expectEqual(case.expected == .checked and case.expected.checked, is_checked);
    }
}

/// Compares the messages in the console since event `start`, one in each line.
fn expectMessages(recorder: *TestEventRecorder, start: *usize, expected: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(recorder.allocator);
    for (recorder.events.items[start.*..]) |event| {
        if (event.kind != .console) continue;
        var dec = wire.Decoder.init(event.payload);
        _ = try dec.readU64();
        try std.testing.expectEqual(@intFromEnum(types.ConsoleLevel.warning), try dec.readU8());
        if (out.items.len > 0) try out.append(recorder.allocator, '\n');
        try out.appendSlice(recorder.allocator, try dec.readStrBorrowed());
        try dec.expectEnd();
    }
    start.* = recorder.events.items.len;
    try std.testing.expectEqualStrings(expected, out.items);
}

test "MockHost says which value of a control it cannot read, and what counts instead" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    try host.registerDialectManifest(&vml_custom_elements.test_manifest);
    host.setTime(1798133415);
    const tab_id = try host.createTab(null, null);
    var start: usize = 0;

    const cases = [_]struct { control: []const u8, expected: []const u8 = "" }{
        .{ .control = "<Toggle id=\"wifi\" isOn=\"yes\"/>", .expected = "<Toggle id=\"wifi\">: isOn=\"yes\" is neither true nor false, so it counts as false." },
        .{ .control = "<Toggle value=\"maybe\"/>", .expected = "<Toggle>: value=\"maybe\" is neither true nor false, so it counts as false." },
        .{ .control = "<Section isExpanded=\"no\"/>", .expected = "<Section>: isExpanded=\"no\" is neither true nor false, so it counts as true." },
        .{ .control = "<Slider value=\"loud\" min=\"1\"/>", .expected = "<Slider>: value=\"loud\" is not a number, so it counts as 1." },
        .{ .control = "<Volume value=\"NaN\"/>", .expected = "<Volume>: value=\"NaN\" is not a number, so it counts as 5." },
        .{ .control = "<Slider value=\"2.5\" min=\"NaN\" max=\"0x10\" step=\"a\"/>", .expected = "<Slider>: min=\"NaN\" is not a number, so it is ignored.\n" ++
            "<Slider>: max=\"0x10\" is not a number, so it is ignored.\n<Slider>: step=\"a\" is not a number, so it is ignored." },
        .{ .control = "<DatePicker selection=\"2026-02-29\"/>", .expected = "<DatePicker>: selection=\"2026-02-29\" is not a date, so it counts as 2026-12-24T17:30." },
        .{ .control = "<MultiDatePicker selection=\"2026-12-24, tomorrow\"/>", .expected = "<MultiDatePicker>: selection=\"2026-12-24, tomorrow\" has an item that is not a date, so only the others count." },
        .{ .control = "<MultiDatePicker selection=\"tomorrow\"/>", .expected = "<MultiDatePicker>: selection=\"tomorrow\" has no date, so it counts as empty." },
        .{ .control = "<ColorPicker selection=\"reddish\"/>", .expected = "<ColorPicker>: selection=\"reddish\" is not a color, so it counts as #000000." },
        .{ .control = "<Slider min=\"5\" max=\"1\"/>", .expected = "<Slider>: min=\"5\" and max=\"1\" have the lowest value above the highest one, so the two are swapped." },
        .{ .control = "<Form template=\"footer\"><Toggle isOn=\"on\"/></Form>", .expected = "<Toggle>: isOn=\"on\" is neither true nor false, so it counts as false." },
        // Only the first attribute counts. An empty one, as an attribute without a value has it, is true for a boolean and
        // says for everything else that there is no value.
        .{ .control = "<Toggle isOn=\"False\" value=\"maybe\"/>" },
        .{ .control = "<Toggle isOn/>" },
        .{ .control = "<Toggle isOn=\"\" value=\"maybe\"/>" },
        .{ .control = "<Slider value=\"\" min=\" \"/>" },
        .{ .control = "<DatePicker selection=\"\"/>" },
        .{ .control = "<MultiDatePicker selection=\"\"/>" },
        .{ .control = "<ColorPicker selection=\"\"/>" },
        // Everything can be a text.
        .{ .control = "<TextField value=\"NaN\" selectionStart=\"a\"/>" },
        .{ .control = "<Picker selection=\"[1, 2]\"/>" },
        // The client knows what these mean, and reports them.
        .{ .control = "<Toggle disabled=\"maybe\" required=\"maybe\"/>" },
        .{ .control = "<Unknown isOn=\"yes\"/>" },
        // Nothing in a <template> is part of the page yet.
        .{ .control = "<template><Toggle isOn=\"yes\"/></template>" },
        // A secret is never in a message.
        .{ .control = "<PinField id=\"pin\" value=\"12a4\" min=\"5o\"/>", .expected = "<PinField id=\"pin\">: value=\"•••\" is not a number, so it counts as 0.\n" ++
            "<PinField id=\"pin\">: min=\"•••\" is not a number, so it is ignored." },
        .{ .control = "<Toggle hidden=\"\" isOn=\"t0ken\"/>", .expected = "<Toggle>: isOn=\"•••\" is neither true nor false, so it counts as false." },
        .{ .control = "<MultiDatePicker hidden=\"true\" selection=\"2026-12-24, t0ken\"/>", .expected = "<MultiDatePicker>: selection=\"•••\" has an item that is not a date, so only the others count." },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.control});
        const page = try std.fmt.allocPrint(allocator, "<vml><head><VStack template=\"error\"/></head><body>{s}</body></vml>", .{case.control});
        defer allocator.free(page);
        _ = try host.loadVML(tab_id, "https://app.example/", page, false);
        try expectMessages(&recorder, &start, case.expected);
        // Once, and not again for a full copy, or when the page comes back.
        host.requestResync(tab_id);
        _ = try host.loadVML(tab_id, "https://app.example/other", "<Text/>", false);
        host.goHistory(tab_id, -1);
        try expectMessages(&recorder, &start, "");
        // A page that is built again says it again.
        host.reload(tab_id);
        try expectMessages(&recorder, &start, case.expected);
    }

    // Also in a screen for the time without a network
    _ = try host.loadVML(tab_id, "https://app.example/", "<vml><head><Form template=\"error\"><Toggle isOn=\"on\"/></Form></head><body/></vml>", false);
    try expectMessages(&recorder, &start, "<Toggle>: isOn=\"on\" is neither true nor false, so it counts as false.");
}

test "MockHost says it once for each value that a script sets" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    try host.registerDialectManifest(&vml_custom_elements.test_manifest);
    const tab_id = try host.createTab(null, null);
    _ = try host.loadVML(tab_id, "https://app.example/", "<VStack><Toggle/></VStack>", false);
    const parent = host.tabs.getPtr(tab_id).?.page.tree.nodes.getPtr(try firstChildID(host, tab_id)).?.parent_id.?;
    const toggle = try firstChildID(host, tab_id);
    const set = struct {
        fn op(node_id: types.NodeID, name: []const u8, value: []const u8) types.RenderOp {
            return .{ .set_attribute = .{ .node_id = node_id, .name = name, .value = value } };
        }
    }.op;
    var wrong = [_]types.KeyValue{.{ .key = "isOn", .value = "yes" }};
    var later = [_]types.KeyValue{.{ .key = "value", .value = "t0ken" }};
    const insert = struct {
        fn op(parent_id: types.NodeID, id: types.NodeID, tag_name: []const u8, attributes: []types.KeyValue) types.RenderOp {
            return .{ .insert_subtree = .{ .parent_id = parent_id, .previous_sibling_id = null, .node = .{
                .id = id,
                .kind = .element,
                .tag_name = tag_name,
                .attributes = attributes,
            } } };
        }
    }.op;

    const yes = "<Toggle>: isOn=\"yes\" is neither true nor false, so it counts as false.";
    const steps = [_]struct { ops: []const types.RenderOp, expected: []const u8 = "" }{
        .{ .ops = &.{set(toggle, "isOn", "yes")}, .expected = yes },
        .{ .ops = &.{ set(toggle, "isOn", "yes"), set(toggle, "style", "bold()") } },
        .{ .ops = &.{set(toggle, "isOn", "true")} },
        .{ .ops = &.{set(toggle, "isOn", "yes")} },
        .{ .ops = &.{set(toggle, "isOn", "no")}, .expected = "<Toggle>: isOn=\"no\" is neither true nor false, so it counts as false." },
        // Only what is there after the commit counts.
        .{ .ops = &.{ set(toggle, "isOn", "on"), set(toggle, "isOn", "1") } },
        // `isOn` counts before its alias, so `value` is no mistake while `isOn` is there.
        .{ .ops = &.{ set(toggle, "isOn", "true"), set(toggle, "value", "off") } },
        .{ .ops = &.{.{ .remove_attribute = .{ .node_id = toggle, .name = "isOn" } }}, .expected = "<Toggle>: value=\"off\" is neither true nor false, so it counts as false." },
        // An element that comes later, and one that is only moved
        .{ .ops = &.{insert(parent, 900, "Toggle", &wrong)}, .expected = yes },
        .{ .ops = &.{ .{ .remove_node = 900 }, insert(parent, 900, "Toggle", &wrong) } },
        // An element that has a secret at the end of the commit
        .{ .ops = &.{ insert(parent, 901, "Slider", &later), set(901, "hidden", "") }, .expected = "<Slider>: value=\"•••\" is not a number, so it counts as 0." },
        .{ .ops = &.{set(12345, "isOn", "yes")} },
    };
    var start = recorder.events.items.len;
    for (steps, 0..) |step, i| {
        errdefer std.debug.print("step {d}\n", .{i});
        _ = try host.emitOpsSlice(tab_id, step.ops, null, null, false);
        try expectMessages(&recorder, &start, step.expected);
    }

    // A whole commit from a test goes the same way.
    var ops = [_]types.RenderOp{set(toggle, "value", "perhaps")};
    var enc = wire.Encoder.init(allocator);
    defer enc.deinit();
    try enc.writeRenderCommit(&.{ .tab_id = tab_id, .sequence = 100, .ops = &ops });
    host.emitCommitWire(enc.buf.items);
    try expectMessages(&recorder, &start, "<Toggle>: value=\"perhaps\" is neither true nor false, so it counts as false.");
}

test "MockHost shortens long values, and stops after a hundred on one page" {
    const allocator = std.testing.allocator;
    var recorder = TestEventRecorder{ .allocator = allocator };
    defer recorder.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &recorder } });
    defer host.destroy();
    host.start();
    try host.registerDialectManifest(&vml_custom_elements.test_manifest);
    const tab_id = try host.createTab(null, null);
    var start: usize = 0;

    // It is cut between two characters.
    const long = "a" ++ "ü" ** 40_000;
    const short = "a" ++ "ü" ** 49 ++ "…";
    _ = try host.loadVML(tab_id, "https://app.example/", "<Form><Toggle id=\"" ++ long ++ "\" isOn=\"" ++ long ++ "\"/></Form>", false);
    try expectMessages(&recorder, &start, "<Toggle id=\"" ++ short ++ "\">: isOn=\"" ++ short ++ "\" is neither true nor false, so it counts as false.");

    var page: std.ArrayList(u8) = .empty;
    defer page.deinit(allocator);
    try page.appendSlice(allocator, "<Form>");
    for (0..MAX_WRONG_VALUES + 50) |i| try page.print(allocator, "<Toggle isOn=\"{d}\"/>", .{i + 2});
    try page.appendSlice(allocator, "</Form>");
    for (0..2) |_| {
        _ = try host.loadVML(tab_id, "https://app.example/", page.items, false);
        try std.testing.expectEqual(MAX_WRONG_VALUES + 1, recorder.countOf(.console) - 1);
        const last = blk: {
            var i = recorder.events.items.len - 1;
            while (recorder.events.items[i].kind != .console) i -= 1;
            break :blk recorder.events.items[i].payload;
        };
        try std.testing.expectStringEndsWith(last, "This page has more values that cannot be read.");
        // From then on, the page can do what it wants.
        const toggle = try firstChildID(host, tab_id);
        for ([_][]const u8{ "a", "b" }) |value| {
            _ = try host.emitOpsSlice(tab_id, &.{.{ .set_attribute = .{ .node_id = toggle, .name = "isOn", .value = value } }}, null, null, false);
        }
        try std.testing.expectEqual(MAX_WRONG_VALUES + 1, recorder.countOf(.console) - 1);
        // The next page starts again.
        for (recorder.events.items) |event| allocator.free(event.payload);
        recorder.events.clearRetainingCapacity();
        _ = try host.loadVML(tab_id, "https://app.example/", "<Form><Toggle isOn=\"yes\"/></Form>", false);
        try std.testing.expectEqual(@as(usize, 1), recorder.countOf(.console));
    }

    // The problems with its styles have a limit of their own.
    page.clearRetainingCapacity();
    try page.appendSlice(allocator, "<Form>");
    for (0..150) |i| try page.print(allocator, "<Toggle isOn=\"{d}\" style=\"font(var(--a{d}))\"/>", .{ i + 2, i });
    try page.appendSlice(allocator, "</Form>");
    _ = try host.loadVML(tab_id, "https://app.example/", page.items, false);
    try std.testing.expectEqual(1 + 2 * (100 + 1), recorder.countOf(.console));
    for ([_][]const u8{ "This page has more problems with its styles.", "This page has more values that cannot be read." }) |last| {
        var count: usize = 0;
        for (recorder.events.items) |event| count += @intFromBool(event.kind == .console and std.mem.endsWith(u8, event.payload, last));
        try std.testing.expectEqual(1, count);
    }
}

test "the console shows no user name and no password of an address" {
    const app = try @import("test_app.zig").TestApp.open("<Text/>");
    defer app.close();
    // More than a message shows of a value, so it ends in the middle of the password.
    const long = "secret" ** 30;
    const style = "<vml><head><style type=\"text/swiftui+vss\">";
    const text = "</style></head><body><Text id=\"a\"/></body></vml>";
    for ([_][2][]const u8{
        .{
            "<Text style=\"link('https://me:secret@app.example/'\"/>",
            "Unbalanced tokens in inline style statement 'link('https://…@app.example/''; skipping.",
        },
        .{
            style ++ "Text { link('https://me:secret@app.example/' }" ++ text,
            "Unbalanced tokens in modifier statement 'link('https://…@app.example/''; skipping.",
        },
        .{
            style ++ "@import https://me:secret@app.example/a.vss;" ++ text,
            "Invalid @import URL in 'https://…@app.example/a.vss'.",
        },
        .{
            "<vml><head><link rel=\"stylesheet\" type=\"text/swiftui+vss\" href=\"https://me:secret@app.example:x/a.vss\"/></head><body/></vml>",
            "Rejected unsafe or invalid VSS stylesheet href 'https://…@app.example:x/a.vss'.",
        },
        .{
            style ++ "Text { image(url(\"https://me:secret@app.example/\" attr(id))); }" ++ text,
            "attr() must not be part of an address in 'image(url(\"https://…@app.example/\" attr(id)))'; skipping statement.",
        },
        .{ "<Toggle isOn=\"https://me:" ++ long ++ "@app.example/\"/>", "isOn=\"https://…\"" },
    }) |case| {
        errdefer std.debug.print("{s}\n{s}\n", .{ case[0], app.log.items });
        app.page = case[0];
        app.go("/next");
        try std.testing.expect(std.mem.indexOf(u8, app.log.items, case[1]) != null);
        try std.testing.expect(std.mem.indexOf(u8, app.log.items, "secret") == null);
        app.log.clearRetainingCapacity();
    }
    // What a script writes stays as it is.
    const capi = @import("capi.zig");
    capi.crane_mock_host_emit_console(app.host, app.tab_id, @intFromEnum(types.ConsoleLevel.log), capi.CBytes.fromSlice("https://me:secret@app.example/"));
    try app.expectLog("> console: https://me:secret@app.example/\n");
}

test "the console says each problem with the styles of a page once" {
    const app = try @import("test_app.zig").TestApp.open("<Text/>");
    defer app.close();
    app.page = "<vml><head><link rel=\"stylesheet\" type=\"text/swiftui+vss\" href=\"http://cdn.example/a.vss\"/>" ++
        "<style type=\"text/swiftui+vss\">Text { font(var(--missing)); }</style></head><body><Text id=\"text\"/></body></vml>";
    const at_first = "GET https://app.example/next \n> console: Rejected unsafe or invalid VSS stylesheet href 'http://cdn.example/a.vss'.\n" ++
        "> console: Unresolved custom property 'var(--missing)' without fallback; skipping statement.\n> page https://app.example/next\n";
    app.go("/next");
    try app.expectLog(at_first);
    for ([_][]const u8{ "a", "b" }) |name| try app.setAttribute("text", "class", name);
    try app.expectLog("");
    // What is new still comes, and the next page begins anew.
    try app.setAttribute("text", "style", "font(var(--other))");
    try app.expectLog("> console: Unresolved custom property 'var(--other)' without fallback; skipping statement.\n");
    app.go("/next");
    try app.expectLog(at_first);

    // No page can fill the console.
    for (0..150) |i| {
        var style: [32]u8 = undefined;
        try app.setAttribute("text", "style", try std.fmt.bufPrint(&style, "font(var(--a{d}))", .{i}));
    }
    try std.testing.expectEqual(100 - 2 + 1, std.mem.count(u8, app.log.items, "> console: "));
    try std.testing.expectStringEndsWith(app.log.items, "> console: This page has more problems with its styles.\n");
}

test "MockHost survives running out of memory while it reads wrong values" {
    try expectSurvivesOutOfMemory(struct {
        fn run(host: *MockHost, tab_id: types.TabID) void {
            host.registerDialectManifest(&vml_custom_elements.test_manifest) catch return;
            _ = host.loadVML(tab_id, "https://app.example/", "<Form><Toggle isOn=\"yes\"/><MultiDatePicker selection='[\"a\"]'/></Form>", false) catch return;
            const op = types.RenderOp{ .set_attribute = .{ .node_id = 3, .name = "selection", .value = "2026-12-24, b" } };
            _ = host.emitOpsSlice(tab_id, &.{op}, null, null, false) catch return;
        }
    }.run);
}

test "MockHost refuses operations that do not fit into a commit with their control states" {
    const allocator = std.testing.allocator;
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();
    host.start();
    try host.registerDialectManifest(&vml_custom_elements.test_manifest);
    const tab_id = try host.createTab(null, null);
    _ = try host.loadVML(tab_id, "https://app.example/", "<VStack><Toggle/></VStack>", false);
    const id = try firstChildID(host, tab_id);

    const ops = try allocator.alloc(types.RenderOp, wire.MAX_COMMIT_OPS);
    defer allocator.free(ops);
    @memset(ops, .{ .set_attribute = .{ .node_id = id, .name = "isOn", .value = "true" } });
    try std.testing.expectError(error.InvalidArgument, host.emitOpsSlice(tab_id, ops, null, null, false));
    const sent = (try host.emitOpsSlice(tab_id, ops[1..], null, null, true)).?;
    defer allocator.free(sent);
    try expectAddedStates(sent, ops.len - 1, &.{.{ .checked = true }});
}

test "MockHost sends control states without leaks when memory runs out" {
    try expectSurvivesOutOfMemory(struct {
        fn run(host: *MockHost, tab_id: types.TabID) void {
            host.registerDialectManifest(&vml_custom_elements.test_manifest) catch return;
            _ = host.loadVML(tab_id, "https://app.example/", "<VStack><TextField value=\"a\"/></VStack>", false) catch return;
            const op = types.RenderOp{ .set_attribute = .{ .node_id = 2, .name = "value", .value = "b" } };
            const sent = host.emitOpsSlice(tab_id, &.{op}, null, null, true) catch return;
            if (sent) |bytes| host.allocator.free(bytes);
        }
    }.run);
}

test "MockHost matches selectors against <vml>, <head> and <body>, and styles only the page" {
    const allocator = std.testing.allocator;
    var rec = TestEventRecorder{ .allocator = allocator };
    defer rec.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &rec } });
    defer host.destroy();
    host.start();
    const tab_id = try host.createTab(null, null);
    const page =
        \\<vml lang="en">
        \\  <head>
        \\    <meta name="csrf-token" content="s3cret"/>
        \\    <style>
        \\      vml { --look: vml(); }
        \\      * { all(); }
        \\      :root:has(meta[name="csrf-token"]) Text { var(--look); }
        \\      vml[lang="en"] > body.big > Text { path(); }
        \\      :root:has(meta[content^="s"]) Text { secret(); }
        \\      :root[data-on]:has(meta) { on(); }
        \\      :root { root(); }
        \\      body.big { --gap: gap(); body(); }
        \\      body > Text { var(--gap); }
        \\      body:empty, head + body > Text:not(:only-child) { never(); }
        \\    </style>
        \\    <Text template="error">E</Text>
        \\  </head>
        \\  <body class="big" style="own()"><Text>A</Text></body>
        \\</vml>
    ;
    _ = try host.loadVML(tab_id, "https://app.example/", page, false);
    const text_styles = [_][]const u8{ "all()", "gap()", "vml()", "path()" };
    try expectRootStyles(host, tab_id, &.{ "all()", "root()", "body()", "own()" }, &text_styles);
    {
        var commit = try expectLastDocument(&rec);
        defer commit.deinit(allocator);
        const document = commit.ops[0].reset_document;
        try std.testing.expectEqualStrings("body", document.root.tag_name);
        try std.testing.expectEqualStrings("big", document.root.getAttribute("class").?);
        // An offline screen is styled as the only child of <body>.
        try std.testing.expectEqualDeep(
            @as([]const []const u8, &.{ "all()", "gap()", "root()", "vml()", "path()" }),
            document.templates[0].node.resolved_style_statements.?,
        );
    }

    // Later commits name only nodes of the page, because the client does not know the others.
    const id = blk: {
        const tree = try host.query(allocator, .tab_tree, tab_id);
        defer allocator.free(tree);
        var dec = wire.Decoder.init(tree);
        var root = try dec.readSubtreeNode(allocator);
        defer root.deinit(allocator);
        break :blk root.id;
    };
    _ = try host.emitOpsSlice(tab_id, &.{.{ .set_attribute = .{ .node_id = id, .name = "style", .value = "new()" } }}, null, null, false);
    try expectRootStyles(host, tab_id, &.{ "all()", "root()", "body()", "new()" }, &text_styles);
    var dark = [_]types.KeyValue{.{ .key = "color-scheme", .value = "dark" }};
    host.setClientProfile(tab_id, &.{ .params = &dark }, null);
    for (rec.events.items) |event| {
        if (event.kind != .render_commit) continue;
        var dec = wire.Decoder.init(event.payload);
        var commit = try dec.readRenderCommit(allocator);
        defer commit.deinit(allocator);
        for (commit.ops) |op| if (op == .set_interned_styles) try std.testing.expectEqual(id, op.set_interned_styles.node_id);
    }

    // A page that comes in an operation has no <head>.
    _ = try host.emitOpsSlice(tab_id, &.{.{ .reset_document = .{ .root = .{ .id = 700, .kind = .element, .tag_name = "Text" } } }}, null, null, false);
    try expectRootStyles(host, tab_id, null, null);
}

/// Compares the resolved statements of the root and of its first child. Null stands for none at all.
fn expectRootStyles(
    host: *MockHost,
    tab_id: types.TabID,
    expected: ?[]const []const u8,
    of_first_child: ?[]const []const u8,
) !void {
    const allocator = std.testing.allocator;
    const tree = try host.query(allocator, .tab_tree, tab_id);
    defer allocator.free(tree);
    var dec = wire.Decoder.init(tree);
    var root = try dec.readSubtreeNode(allocator);
    defer root.deinit(allocator);
    try std.testing.expectEqualDeep(expected, root.resolved_style_statements);
    if (of_first_child != null) try std.testing.expectEqualDeep(of_first_child, root.children[0].resolved_style_statements);
}

test "MockHost answers the edits of the user again with a copy of the page" {
    const allocator = std.testing.allocator;
    var rec = TestEventRecorder{ .allocator = allocator };
    defer rec.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &rec } });
    defer host.destroy();
    host.start();
    try host.registerDialectManifest(&vml_custom_elements.test_manifest);
    const tab_id = try host.createTab(null, null);
    const page = "<VStack><TextField value=\"\"/><Toggle/><Toggle/></VStack>";
    _ = try host.loadVML(tab_id, "https://app.example/", page, false);
    const field = try firstChildID(host, tab_id);
    const toggle = blk: {
        const tree = try host.query(allocator, .tab_tree, tab_id);
        defer allocator.free(tree);
        var dec = wire.Decoder.init(tree);
        var root = try dec.readSubtreeNode(allocator);
        defer root.deinit(allocator);
        break :blk root.children[0].children[1].id;
    };

    const edit = struct {
        fn send(h: *MockHost, tab: types.TabID, id: types.NodeID, state: types.ControlState, revision: u64) void {
            h.dispatchInput(tab, &.{ .edit_control = .{ .node_id = id, .state = state, .edit_revision = revision } }, null);
        }
    }.send;
    edit(host, tab_id, toggle, .{ .checked = true }, 1);
    edit(host, tab_id, field, .{ .text = .{ .value = "te" } }, 2);
    edit(host, tab_id, field, .{ .text = .{ .value = "tea" } }, 3);
    host.requestResync(tab_id);
    try expectCopyWithAnswers(&rec, &.{
        .{ .node_id = field, .state = .{ .text = .{ .value = "tea" } }, .acknowledged_edit_revision = 3 },
        .{ .node_id = toggle, .state = .{ .checked = true }, .acknowledged_edit_revision = 1 },
    });

    // What the page has set since then is the current value, and it does not change the number.
    _ = try host.emitOpsSlice(tab_id, &.{
        .{ .set_attribute = .{ .node_id = field, .name = "value", .value = "" } },
        .{ .remove_node = toggle },
    }, null, null, false);
    host.requestResync(tab_id);
    try expectCopyWithAnswers(&rec, &.{
        .{ .node_id = field, .state = .{ .text = .{ .value = "" } }, .acknowledged_edit_revision = 3 },
    });

    _ = try host.loadVML(tab_id, "https://app.example/", page, false);
    host.requestResync(tab_id);
    try expectCopyWithAnswers(&rec, &.{});
}

/// Compares what follows after `reset_document` in the last commit.
fn expectCopyWithAnswers(recorder: *TestEventRecorder, expected: []const @FieldType(types.RenderOp, "set_control_state")) !void {
    var commit = try expectLastDocument(recorder);
    defer commit.deinit(recorder.allocator);
    try std.testing.expectEqual(expected.len + 1, commit.ops.len);
    for (expected, commit.ops[1..]) |answer, op| {
        try std.testing.expectEqual(answer.node_id, op.set_control_state.node_id);
        try std.testing.expectEqual(answer.acknowledged_edit_revision, op.set_control_state.acknowledged_edit_revision);
        try std.testing.expect(answer.state.eql(op.set_control_state.state));
    }
}

test "MockHost remembers where the user has put the cursor" {
    const allocator = std.testing.allocator;
    var rec = TestEventRecorder{ .allocator = allocator };
    defer rec.deinit();
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .{ .zig = .{ .func = TestEventRecorder.onEvent, .ctx = &rec } });
    defer host.destroy();
    host.start();
    try host.registerDialectManifest(&vml_custom_elements.test_manifest);
    try host.registerRoute("/a", "<VStack><TextField value=\"Ada Lovelace\"/><Toggle/></VStack>", false);
    try host.registerRoute("/b", "<Text>B</Text>", false);
    const tab_id = try host.createTab("/a", null);
    const field = try firstChildID(host, tab_id);

    const Check = struct {
        /// The selection in the last full copy that the client has got
        fn selection(recorder: *TestEventRecorder, expected: [2]?i32) !void {
            var i = recorder.events.items.len;
            while (i > 0) {
                i -= 1;
                if (recorder.events.items[i].kind != .render_commit) continue;
                var dec = wire.Decoder.init(recorder.events.items[i].payload);
                var commit = try dec.readRenderCommit(std.testing.allocator);
                defer commit.deinit(std.testing.allocator);
                const text = commit.ops[0].reset_document.root.children[0].children[0].control_state.text;
                try std.testing.expectEqualStrings("Ada Lovelace", text.value);
                return std.testing.expectEqual(expected, .{ text.selection_start, text.selection_end });
            }
            return error.NoCommit;
        }
    };
    const cases = [_]struct { types.NodeID, ?[]const u8, [2]?i32 }{
        .{ field, "{\"selectionStart\":3,\"selectionEnd\":3}", .{ 3, 3 } },
        .{ field, "{\"selectionStart\":4,\"selectionEnd\":99,\"direction\":\"none\"}", .{ 4, 12 } },
        .{ field, "{\"selectionStart\":-1,\"selectionEnd\":2}", .{ 0, 2 } },
        // What cannot be read changes nothing.
        .{ field, "{\"selectionStart\":1}", .{ 0, 2 } },
        .{ field, "[1, 2", .{ 0, 2 } },
        .{ field, null, .{ 0, 2 } },
        .{ field + 1, "{\"selectionStart\":1,\"selectionEnd\":1}", .{ 0, 2 } },
        .{ 999, "{\"selectionStart\":1,\"selectionEnd\":1}", .{ 0, 2 } },
        .{ field, "{\"selectionStart\":3,\"selectionEnd\":7}", .{ 3, 7 } },
    };
    for (cases) |case| {
        const count = rec.countOf(.render_commit);
        host.dispatchInput(tab_id, &.{ .custom_event = .{ .node_id = case[0], .name = "selectionchange", .detail_json = case[1], .is_from_user = false } }, null);
        try std.testing.expectEqual(count, rec.countOf(.render_commit));
        host.requestResync(tab_id);
        try Check.selection(&rec, case[2]);
    }
    host.navigate(tab_id, "/b", .none);
    host.goHistory(tab_id, -1);
    try Check.selection(&rec, .{ 3, 7 });
}

test "MockHost sends a copy with answers without leaks when memory runs out" {
    try expectSurvivesOutOfMemory(struct {
        fn run(host: *MockHost, tab_id: types.TabID) void {
            host.registerDialectManifest(&vml_custom_elements.test_manifest) catch return;
            _ = host.loadVML(tab_id, "https://app.example/", "<VStack><TextField value=\"\"/></VStack>", false) catch return;
            host.dispatchInput(tab_id, &.{ .edit_control = .{ .node_id = 2, .state = .{ .text = .{ .value = "tea" } }, .edit_revision = 3 } }, null);
            host.requestResync(tab_id);
        }
    }.run);
}

test "a script writes and removes an attribute with any name" {
    const app = try TestApp.open("<VStack><Button id=\"go\" @click=\"a\" #item/></VStack>");
    defer app.close();
    try app.setAttribute("go", "@keyup.enter", "b");
    try app.change(&.{.{ .remove_attribute = .{ .node_id = app.find("go").id, .name = "@click" } }});
    const attributes = &app.find("go").attributes;
    try std.testing.expectEqualStrings("b", attributes.get("@keyup.enter").?);
    try std.testing.expectEqualStrings("", attributes.get("#item").?);
    try std.testing.expect(attributes.get("@click") == null);
}

test "an engine that starts again is like a new one, and keeps what its server answers (fyre-project/crane-mock#110)" {
    const allocator = std.testing.allocator;
    const Server = struct {
        fn answer(_: ?*anyopaque, gpa: Allocator, _: []const u8) Allocator.Error!?[]u8 {
            _ = gpa;
            return null;
        }
    };
    const host = try MockHost.create(allocator, .local_vml, "swiftui", .none);
    defer host.destroy();

    // The first round is the one of a new engine. Before each other one, the engine has shut down.
    for ([_]struct { []const u8, []const u8 }{ .{ "one", "padding(1)" }, .{ "two", "padding(2)" }, .{ "three", "padding(3)" } }) |round| {
        const page = try std.fmt.allocPrint(allocator, "<vml><head><link rel=\"stylesheet\" href=\"/a.vss\"/></head>" ++
            "<body><Text id=\"t\">{s}</Text></body></vml>", .{round[0]});
        defer allocator.free(page);
        const sheet = try std.fmt.allocPrint(allocator, "Text {{ {s}; }}", .{round[1]});
        defer allocator.free(sheet);
        try host.registerRoute("/page", page, false);
        try host.registerStylesheet("/a.vss", "text/swiftui+vss", sheet, false);

        host.start();
        try host.registerDialectManifest(&vml_custom_elements.test_manifest);
        try std.testing.expectEqual(@as(usize, 0), host.tabs.count());
        const tab_id = try host.createTab("https://fyre.local/page", null);
        const tree = &host.tabs.getPtr(tab_id).?.page.tree;
        var nodes = tree.nodes.valueIterator();
        const text = while (nodes.next()) |node| {
            if (std.mem.eql(u8, node.getAttribute("id") orelse continue, "t")) break node;
        } else return error.NoText;
        try std.testing.expectEqualStrings(round[0], tree.nodes.getPtr(text.child_ids.items[0]).?.text_value);
        try std.testing.expectEqualStrings(round[1], text.resolved_style_statements.?[0]);
        host.shutdown();
    }

    // All that says what the server answers can be registered while the engine is shut down.
    try host.registerDynamicRoute("/dynamic", .{ .zig = .{ .func = Server.answer } }, false);
    try host.registerFailingRoute("/broken", 500, "Broken", false);
    try host.registerFailingStylesheet("/broken.vss", 404, "Not found");
    host.unregisterStylesheet("/a.vss");
    try std.testing.expectEqual(@as(usize, 0), host.static_stylesheets.count());
}

test "the console says so if a page has text directly in <vml> or <head> (fyre-project/vml-spec#3)" {
    const app = try TestApp.open("<VStack/>");
    defer app.close();
    app.answers = &.{.{ .body = "<vml>Sales of the week<body><Text id=\"t\">After</Text></body></vml>" }};
    app.go("/next");
    try app.expectLog("GET https://app.example/next \n" ++
        "> console: Text directly in <vml> is not shown: \"Sales of the week\"\n" ++
        "> page https://app.example/next\n");
}

test "no operation sets an attribute with a name that setAttribute() of a browser refuses" {
    const app = try TestApp.open("<VStack><Text id=\"t\"/></VStack>");
    defer app.close();
    for ([_][]const u8{ "", "a b", "a\tb", "a\nb", "a\rb", "a\x0cb", "a\x00b", "a/b", "a=b", "a>b" }) |name| {
        errdefer std.debug.print("{f}\n", .{std.zig.fmtString(name)});
        try std.testing.expectError(error.InvalidArgument, app.setAttribute("t", name, "1"));
    }
    // Nothing of a commit with such an operation happens.
    const id = app.find("t").id;
    try std.testing.expectError(error.InvalidArgument, app.change(&.{
        .{ .set_attribute = .{ .node_id = id, .name = "title", .value = "New" } },
        .{ .set_attribute = .{ .node_id = id, .name = "a b", .value = "1" } },
    }));
    try std.testing.expectEqual(@as(usize, 1), app.find("t").attributes.count());
    // What a browser takes, the engine takes too.
    for ([_][]const u8{ "@click", "#item", "a\"b", "a'b", "a<b" }) |name| try app.setAttribute("t", name, "1");
}
