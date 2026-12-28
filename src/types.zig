const std = @import("std");
const Allocator = std.mem.Allocator;

pub const TabID = u64;
pub const NodeID = u64;

pub const NodeKind = enum(u8) {
    document = 0,
    element = 1,
    text = 2,
    comment = 3,
    document_type = 4,
    document_fragment = 5,
    template = 6,
};

pub const InteractionStates = struct {
    pub const hover: u32 = 1 << 0;
    pub const active: u32 = 1 << 1;
    pub const focus: u32 = 1 << 2;
    pub const focus_visible: u32 = 1 << 3;
    pub const disabled: u32 = 1 << 4;
    pub const checked: u32 = 1 << 5;
};

/// What the engine knows about an element and does not send. The selectors need it.
pub const ControlMarks = packed struct(u8) {
    /// The user has typed the text, and not the page or a script.
    is_typed: bool = false,
    /// The user has changed the value, or has tried to send it.
    has_user_validity: bool = false,
    /// A script has called `setCustomValidity()`.
    has_custom_error: bool = false,
    has_files: bool = false,
    /// The address of the page names it.
    is_target: bool = false,
    _: u3 = 0,
};

pub const ControlState = union(enum(u8)) {
    none = 0,
    text: struct {
        value: []const u8,
        selection_start: ?i32 = null,
        selection_end: ?i32 = null,
    } = 1,
    checked: bool = 2,
    selection: []const []const u8 = 3,
    numeric: struct {
        value: f64,
        min: ?f64 = null,
        max: ?f64 = null,
        step: ?f64 = null,
    } = 4,
    date: []const u8 = 5,
    multi_date: []const []const u8 = 6,
    color: []const u8 = 7,
    /// The ids of the files of a control with which the user chooses files
    files: []const []const u8 = 8,
    /// JSON, written in one way. Empty without a value.
    json: []const u8 = 9,

    pub fn deinit(self: *const ControlState, allocator: Allocator) void {
        switch (self.*) {
            .none, .checked, .numeric => {},
            .text => |t| allocator.free(t.value),
            .date => |s| allocator.free(s),
            .color => |s| allocator.free(s),
            .json => |s| allocator.free(s),
            .selection => |items| {
                for (items) |s| allocator.free(s);
                allocator.free(items);
            },
            .multi_date => |items| {
                for (items) |s| allocator.free(s);
                allocator.free(items);
            },
            .files => |ids| {
                for (ids) |s| allocator.free(s);
                allocator.free(ids);
            },
        }
    }

    pub fn clone(self: ControlState, allocator: Allocator) Allocator.Error!ControlState {
        return switch (self) {
            .none => .none,
            .checked => |b| .{ .checked = b },
            .numeric => |n| .{ .numeric = n },
            .text => |t| .{ .text = .{
                .value = try allocator.dupe(u8, t.value),
                .selection_start = t.selection_start,
                .selection_end = t.selection_end,
            } },
            .date => |s| .{ .date = try allocator.dupe(u8, s) },
            .color => |s| .{ .color = try allocator.dupe(u8, s) },
            .json => |s| .{ .json = try allocator.dupe(u8, s) },
            .selection => |items| .{ .selection = try dupeStringSlice(allocator, items) },
            .multi_date => |items| .{ .multi_date = try dupeStringSlice(allocator, items) },
            .files => |ids| .{ .files = try dupeStringSlice(allocator, ids) },
        };
    }

    /// Without the selection of a text and the range of a number
    pub fn hasSameValue(a: ControlState, b: ControlState) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .text => |text| std.mem.eql(u8, text.value, b.text.value),
            .numeric => |number| number.value == b.numeric.value,
            else => a.eql(b),
        };
    }

    pub fn eql(a: ControlState, b: ControlState) bool {
        const tag_a = std.meta.activeTag(a);
        if (tag_a != std.meta.activeTag(b)) return false;
        return switch (a) {
            .none => true,
            .checked => |v| v == b.checked,
            .text => |t| std.mem.eql(u8, t.value, b.text.value) and
                t.selection_start == b.text.selection_start and
                t.selection_end == b.text.selection_end,
            .numeric => |n| floatBitEql(n.value, b.numeric.value) and
                optFloatBitEql(n.min, b.numeric.min) and
                optFloatBitEql(n.max, b.numeric.max) and
                optFloatBitEql(n.step, b.numeric.step),
            .date => |s| std.mem.eql(u8, s, b.date),
            .color => |s| std.mem.eql(u8, s, b.color),
            .json => |s| std.mem.eql(u8, s, b.json),
            .selection => |items| stringSliceEql(items, b.selection),
            .multi_date => |items| stringSliceEql(items, b.multi_date),
            .files => |ids| stringSliceEql(ids, b.files),
        };
    }
};

pub fn floatBitEql(a: f64, b: f64) bool {
    return @as(u64, @bitCast(a)) == @as(u64, @bitCast(b));
}

pub fn optFloatBitEql(a: ?f64, b: ?f64) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return floatBitEql(a.?, b.?);
}

pub fn containsString(items: []const []const u8, text: []const u8) bool {
    return for (items) |item| {
        if (std.mem.eql(u8, item, text)) break true;
    } else false;
}

pub fn stringSliceEql(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |sa, sb| {
        if (!std.mem.eql(u8, sa, sb)) return false;
    }
    return true;
}

pub fn dupeStringSlice(allocator: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    if (items.len == 0) return &.{};
    const out = try allocator.alloc([]const u8, items.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |s| allocator.free(s);
        allocator.free(out);
    }
    for (items, 0..) |s, i| {
        out[i] = try allocator.dupe(u8, s);
        built = i + 1;
    }
    return out;
}

pub fn freeStringSlice(allocator: Allocator, items: []const []const u8) void {
    if (items.len == 0) return;
    for (items) |s| allocator.free(s);
    allocator.free(items);
}

pub const KeyValue = struct {
    key: []const u8,
    value: []const u8,
};

pub fn dupeKVSlice(allocator: Allocator, items: []const KeyValue) Allocator.Error![]KeyValue {
    if (items.len == 0) return &.{};
    const out = try allocator.alloc(KeyValue, items.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |kv| {
            allocator.free(kv.key);
            allocator.free(kv.value);
        }
        allocator.free(out);
    }
    for (items, 0..) |kv, i| {
        const k = try allocator.dupe(u8, kv.key);
        errdefer allocator.free(k);
        const v = try allocator.dupe(u8, kv.value);
        out[i] = .{ .key = k, .value = v };
        built = i + 1;
    }
    return out;
}

pub fn freeKVSlice(allocator: Allocator, items: []const KeyValue) void {
    if (items.len == 0) return;
    for (items) |kv| {
        allocator.free(kv.key);
        allocator.free(kv.value);
    }
    allocator.free(items);
}

pub const SubtreeNode = struct {
    id: NodeID,
    kind: NodeKind,
    tag_name: []const u8 = "",
    text_value: []const u8 = "",
    attributes: []KeyValue = &.{},
    control_state: ControlState = .none,
    interaction_states: u32 = 0,
    resolved_style_statements: ?[]const []const u8 = null,
    /// Bit n is set if a rule can apply the modifier with index n in `DialectManifest.prepared_modifiers`.
    prepared_modifiers: u8 = 0,
    marks: ControlMarks = .{},
    children: []SubtreeNode = &.{},

    pub fn getAttribute(self: *const SubtreeNode, name: []const u8) ?[]const u8 {
        for (self.attributes) |kv| {
            if (std.mem.eql(u8, kv.key, name)) return kv.value;
        }
        return null;
    }

    /// Allocation-free O(1)-stack intrusive pointer-reversal teardown —
    /// safe for arbitrarily deep trees (2,000+ levels) even under total OOM.
    pub fn deinit(self: *SubtreeNode, allocator: Allocator) void {
        self.freeOwnFields(allocator);
        if (self.children.len == 0) return;

        var cur_slice: []SubtreeNode = self.children;
        self.children = &.{};
        var cur_idx: usize = 0;
        var parent_slot: ?*SubtreeNode = null;

        while (true) {
            if (cur_idx < cur_slice.len) {
                const node = &cur_slice[cur_idx];
                node.freeOwnFields(allocator);
                if (node.children.len > 0) {
                    const next_slice = node.children;
                    // Park parent frame inside `node`'s now-dead fields (O(1) stack, zero alloc).
                    node.children = cur_slice;
                    node.id = if (parent_slot) |ps| @as(u64, @intFromPtr(ps)) else 0;
                    parent_slot = node;
                    cur_slice = next_slice;
                    cur_idx = 0;
                } else {
                    cur_idx += 1;
                }
            } else {
                allocator.free(cur_slice);
                if (parent_slot) |p| {
                    const restored_slice = p.children;
                    const prev_parent: ?*SubtreeNode = if (p.id == 0)
                        null
                    else
                        @ptrFromInt(@as(usize, @intCast(p.id)));
                    const p_idx = (@intFromPtr(p) - @intFromPtr(restored_slice.ptr)) / @sizeOf(SubtreeNode);
                    p.children = &.{};
                    p.id = 0;
                    cur_slice = restored_slice;
                    cur_idx = p_idx + 1;
                    parent_slot = prev_parent;
                } else {
                    break;
                }
            }
        }
    }

    fn freeOwnFields(self: *SubtreeNode, allocator: Allocator) void {
        if (self.tag_name.len > 0) allocator.free(self.tag_name);
        if (self.text_value.len > 0) allocator.free(self.text_value);
        freeKVSlice(allocator, self.attributes);
        self.control_state.deinit(allocator);
        if (self.resolved_style_statements) |stmts| {
            freeStringSlice(allocator, stmts);
        }
        self.tag_name = "";
        self.text_value = "";
        self.attributes = &.{};
        self.control_state = .none;
        self.resolved_style_statements = null;
    }

    /// Iterative deep clone — safe for deeply nested trees.
    pub fn clone(self: *const SubtreeNode, allocator: Allocator) Allocator.Error!SubtreeNode {
        const Frame = struct {
            src: *const SubtreeNode,
            dst: *SubtreeNode,
        };
        var root = try cloneShallow(self, allocator);
        errdefer root.deinit(allocator);

        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(allocator);
        if (self.children.len > 0) {
            try stack.append(allocator, .{ .src = self, .dst = &root });
        }

        while (stack.items.len > 0) {
            const frame = stack.pop().?;
            const count = frame.src.children.len;
            const dst_children = try allocator.alloc(SubtreeNode, count);
            var initialized: usize = 0;
            errdefer {
                for (dst_children[0..initialized]) |*c| c.deinit(allocator);
                allocator.free(dst_children);
            }
            try stack.ensureUnusedCapacity(allocator, count);
            for (frame.src.children, 0..) |*src_child, i| {
                dst_children[i] = try cloneShallow(src_child, allocator);
                initialized = i + 1;
            }
            frame.dst.children = dst_children;
            for (frame.src.children, 0..) |*src_child, i| {
                if (src_child.children.len > 0) {
                    stack.appendAssumeCapacity(.{ .src = src_child, .dst = &frame.dst.children[i] });
                }
            }
        }
        return root;
    }

    fn cloneShallow(src: *const SubtreeNode, allocator: Allocator) Allocator.Error!SubtreeNode {
        const tag = if (src.tag_name.len > 0) try allocator.dupe(u8, src.tag_name) else "";
        errdefer if (tag.len > 0) allocator.free(tag);
        const text = if (src.text_value.len > 0) try allocator.dupe(u8, src.text_value) else "";
        errdefer if (text.len > 0) allocator.free(text);
        const attrs = try dupeKVSlice(allocator, src.attributes);
        errdefer freeKVSlice(allocator, attrs);
        const cs = try src.control_state.clone(allocator);
        errdefer cs.deinit(allocator);
        const stmts: ?[]const []const u8 = if (src.resolved_style_statements) |s|
            try dupeStringSlice(allocator, s)
        else
            null;
        return .{
            .id = src.id,
            .kind = src.kind,
            .tag_name = tag,
            .text_value = text,
            .attributes = attrs,
            .control_state = cs,
            .interaction_states = src.interaction_states,
            .resolved_style_statements = stmts,
            .prepared_modifiers = src.prepared_modifiers,
            .marks = src.marks,
            .children = &.{},
        };
    }
};

pub const ScrollAnchor = enum(u8) {
    top = 0,
    center = 1,
    bottom = 2,
    leading = 3,
    trailing = 4,
    nearest = 5,
};

/// A full copy of a page, as `reset_document` sends it.
pub const Document = struct {
    url: []const u8 = "",
    title: ?[]const u8 = null,
    /// The page did not come from the server just now.
    is_from_cache: bool = false,
    /// The `<head>` has an element with `template="none"`.
    clears_saved_templates: bool = false,
    templates: []LifecycleTemplate = &.{},
    root: SubtreeNode,

    pub fn deinit(self: *Document, allocator: Allocator) void {
        if (self.url.len > 0) allocator.free(self.url);
        if (self.title) |t| allocator.free(t);
        freeLifecycleTemplates(allocator, self.templates);
        self.root.deinit(allocator);
        self.url = "";
        self.title = null;
        self.templates = &.{};
    }
};

pub const RenderOp = union(enum(u8)) {
    reset_document: Document = 0,
    insert_subtree: struct {
        parent_id: NodeID,
        previous_sibling_id: ?NodeID,
        node: SubtreeNode,
    } = 1,
    remove_node: NodeID = 2,
    set_attribute: struct {
        node_id: NodeID,
        name: []const u8,
        value: []const u8,
    } = 3,
    remove_attribute: struct {
        node_id: NodeID,
        name: []const u8,
    } = 4,
    set_text: struct {
        node_id: NodeID,
        text: []const u8,
    } = 5,
    set_control_state: struct {
        node_id: NodeID,
        state: ControlState,
        acknowledged_edit_revision: u64 = 0,
    } = 6,
    set_focus: ?NodeID = 7,
    set_interaction_states: struct {
        node_id: NodeID,
        states: u32,
    } = 8,
    scroll_to: struct {
        node_id: NodeID,
        x: f64,
        y: f64,
        animated: bool,
    } = 9,
    scroll_into_view: struct {
        node_id: NodeID,
        anchor: ScrollAnchor,
        animated: bool,
    } = 10,
    set_resolved_styles: struct {
        node_id: NodeID,
        statements: ?[]const []const u8,
    } = 11,
    set_interned_styles: struct {
        node_id: NodeID,
        indices: []const u32,
    } = 12,
    set_prepared_modifiers: struct {
        node_id: NodeID,
        prepared_modifiers: u8,
    } = 13,

    pub fn deinit(self: *RenderOp, allocator: Allocator) void {
        switch (self.*) {
            .reset_document => |*d| d.deinit(allocator),
            .insert_subtree => |*ins| ins.node.deinit(allocator),
            .remove_node, .set_focus, .set_interaction_states, .scroll_to, .scroll_into_view, .set_prepared_modifiers => {},
            .set_attribute => |a| {
                allocator.free(a.name);
                allocator.free(a.value);
            },
            .remove_attribute => |a| allocator.free(a.name),
            .set_text => |t| allocator.free(t.text),
            .set_control_state => |c| c.state.deinit(allocator),
            .set_resolved_styles => |s| {
                if (s.statements) |list| freeStringSlice(allocator, list);
            },
            .set_interned_styles => |s| {
                if (s.indices.len > 0) allocator.free(s.indices);
            },
        }
    }
};

pub const RenderCommit = struct {
    tab_id: TabID,
    sequence: u64,
    timestamp_ns: u64 = 0,
    animation: ?[]const u8 = null,
    style_table: []const []const u8 = &.{},
    ops: []RenderOp = &.{},

    pub fn deinit(self: *RenderCommit, allocator: Allocator) void {
        if (self.animation) |a| allocator.free(a);
        freeStringSlice(allocator, self.style_table);
        for (self.ops) |*op| op.deinit(allocator);
        if (self.ops.len > 0) allocator.free(self.ops);
        self.animation = null;
        self.style_table = &.{};
        self.ops = &.{};
    }
};

/// How the client shows a new entry of the history
pub const PresentationHint = enum(u8) {
    /// In place: without a transition, and without a native page of its own
    none = 0,
    push = 1,
    /// It takes the place of the entry in front, too.
    replace = 2,
    sheet = 3,
    full_screen_cover = 4,
    pop_to_root = 5,
};

pub const NavigationKind = enum(u8) {
    committed = 0,
    same_document_push = 1,
    same_document_replace = 2,
    same_document_traverse = 3,
};

pub const NavigationEvent = struct {
    tab_id: TabID,
    kind: NavigationKind,
    url: []const u8,
    title: ?[]const u8 = null,
    entry_index: i32 = 0,
    entry_key: []const u8 = "",
    presentation_hint: PresentationHint = .none,
    /// The page has waited since the user left it, and comes back with the same elements.
    is_restored: bool = false,
    /// The link or the button of a form that has led to this new entry, also if a script has made it later. It belongs to the page
    /// before. Null if a script or the app has done it alone.
    source_node_id: ?NodeID = null,

    pub fn deinit(self: *NavigationEvent, allocator: Allocator) void {
        if (self.url.len > 0) allocator.free(self.url);
        if (self.title) |t| allocator.free(t);
        if (self.entry_key.len > 0) allocator.free(self.entry_key);
    }
};

pub const NavigationFailure = struct {
    tab_id: TabID,
    url: []const u8,
    message: []const u8,
    status_code: ?i32 = null,
    is_offline: bool = false,

    pub fn deinit(self: *NavigationFailure, allocator: Allocator) void {
        if (self.url.len > 0) allocator.free(self.url);
        if (self.message.len > 0) allocator.free(self.message);
    }
};

/// A tab begins to load another page (client-spec 4.2).
pub const NavigationStarted = struct {
    tab_id: TabID,
    url: []const u8,
    /// The entry of a step through the history, or that of a page that is loaded again. Null for a new page.
    entry_key: ?[]const u8 = null,
    presentation_hint: PresentationHint = .none,
    /// The link or the button of a form that has led to a new page. It belongs to the page in front.
    source_node_id: ?NodeID = null,

    pub fn deinit(self: *NavigationStarted, allocator: Allocator) void {
        if (self.url.len > 0) allocator.free(self.url);
        if (self.entry_key) |key| allocator.free(key);
    }
};

/// Why a page that a tab has begun to load does not come
pub const AbortReason = enum(u8) {
    /// Something newer has taken its place.
    superseded = 0,
    /// By the client, or by `window.stop()`
    stopped = 1,
    /// The server has sent nothing to show, such as `204`.
    no_page = 2,
    file = 3,
    failure = 4,
    /// A redirect leads out of the app.
    other_website = 5,
};

pub const NavigationAborted = struct {
    tab_id: TabID,
    reason: AbortReason,
};

pub const ConnectionState = union(enum(u8)) {
    launch = 0,
    connecting = 1,
    connected = 2,
    disconnected: ?[]const u8 = 3,
    @"error": NavigationFailure = 4,

    pub fn deinit(self: *ConnectionState, allocator: Allocator) void {
        switch (self.*) {
            .launch, .connecting, .connected => {},
            .disconnected => |r| if (r) |s| allocator.free(s),
            .@"error" => |*f| f.deinit(allocator),
        }
    }
};

pub const DialogKind = enum(u8) {
    alert = 0,
    confirm = 1,
    prompt = 2,
    before_unload = 3,
    /// Whether to send a form a second time. The client has the words for it.
    send_again = 4,
};

pub const DialogRequest = struct {
    id: u64,
    tab_id: TabID,
    kind: DialogKind,
    origin: []const u8,
    message: []const u8,
    default_text: []const u8 = "",

    pub fn deinit(self: *DialogRequest, allocator: Allocator) void {
        if (self.origin.len > 0) allocator.free(self.origin);
        if (self.message.len > 0) allocator.free(self.message);
        if (self.default_text.len > 0) allocator.free(self.default_text);
    }
};

pub const DialogResponse = struct {
    accepted: bool,
    text: ?[]const u8 = null,

    pub fn deinit(self: *DialogResponse, allocator: Allocator) void {
        if (self.text) |t| allocator.free(t);
    }
};

pub const OpenTarget = enum(u8) {
    browser = 0,
    new_window = 1,
};

pub const OpenURL = struct {
    tab_id: TabID,
    url: []const u8,
    target: OpenTarget,
    has_user_activation: bool,
    /// Every address with the same name comes into the same window. Null for `_blank`, which is a new one each time.
    window_name: ?[]const u8 = null,
    /// The third argument of `window.open()`, as the script has written it. Empty if there was none.
    window_features: []const u8 = "",

    pub fn deinit(self: *OpenURL, allocator: Allocator) void {
        if (self.url.len > 0) allocator.free(self.url);
        self.url = "";
        if (self.window_name) |name| allocator.free(name);
        self.window_name = null;
        if (self.window_features.len > 0) allocator.free(self.window_features);
        self.window_features = "";
    }
};

/// A page calls a native function (`method` is empty) or a method of a capability.
pub const Call = struct {
    id: u64,
    tab_id: TabID,
    node_id: NodeID = 0,
    origin: []const u8 = "",
    url: []const u8 = "",
    has_user_activation: bool = false,
    target: []const u8,
    method: []const u8 = "",
    argument_json: []const u8 = "",

    pub fn deinit(self: *Call, allocator: Allocator) void {
        inline for (.{ &self.origin, &self.url, &self.target, &self.method, &self.argument_json }) |field| {
            if (field.len > 0) allocator.free(field.*);
            field.* = "";
        }
    }
};

pub const CallResponse = union(enum(u8)) {
    /// The JSON value that the promise gets.
    value: []const u8 = 0,
    /// The `DOMException` that the promise gets.
    @"error": struct {
        name: []const u8,
        message: []const u8,
    } = 1,
    /// An `ArrayBuffer`.
    bytes: []const u8 = 2,

    pub fn deinit(self: *CallResponse, allocator: Allocator) void {
        switch (self.*) {
            .value, .bytes => |b| allocator.free(b),
            .@"error" => |e| {
                allocator.free(e.name);
                allocator.free(e.message);
            },
        }
    }
};

/// What waits for an answer of the client.
pub const RequestKind = enum(u8) {
    dialog = 0,
    call = 1,
};

/// Nobody waits for the answer to a dialog or a call any more.
pub const RequestCancelled = struct {
    tab_id: TabID,
    kind: RequestKind,
    id: u64,
};

pub const MeasureMode = enum(u8) {
    stop = 0,
    once = 1,
    until_stopped = 2,
};

pub const Measure = struct {
    tab_id: TabID,
    mode: MeasureMode,
};

/// The controls with a wrong value, in the order of the page. Without any, the message on the screen goes.
pub const InvalidControls = struct {
    tab_id: TabID,
    controls: []const InvalidControl = &.{},

    pub fn deinit(self: *InvalidControls, allocator: Allocator) void {
        for (self.controls) |*control| control.deinit(allocator);
        if (self.controls.len > 0) allocator.free(self.controls);
        self.controls = &.{};
    }
};

pub const InvalidControl = struct {
    node_id: NodeID,
    /// What to say about it
    message: []const u8,

    pub fn deinit(self: *const InvalidControl, allocator: Allocator) void {
        if (self.message.len > 0) allocator.free(self.message);
    }
};

/// A form closes the sheet or the dialog around it.
pub const Dismiss = struct {
    tab_id: TabID,
    /// The form
    node_id: NodeID,
    /// The `value` of the submit button, if it has one
    return_value: ?[]const u8 = null,

    pub fn deinit(self: *Dismiss, allocator: Allocator) void {
        if (self.return_value) |value| allocator.free(value);
        self.return_value = null;
    }
};

/// The click of an `activate` is over (client-spec 4.2).
pub const Activated = struct {
    tab_id: TabID,
    /// What the user has pressed
    node_id: NodeID,
};

/// The page is done with a `refresh` (client-spec 4.2).
pub const Refreshed = struct {
    tab_id: TabID,
    /// What the user has pulled down
    node_id: NodeID,
    /// A script has called `waitUntil`, and all of its promises have ended.
    has_waited: bool,
};

/// Which page can ask before the user leaves it (client-spec 9.5)
pub const BeforeUnload = struct {
    tab_id: TabID,
    /// Its first entry in the history, or -1 if no page can ask
    entry_index: i32,
};

pub const TabDestroyed = struct {
    tab_id: TabID,
};

/// A server has answered with a file (client-spec 9.6).
pub const FileOffer = struct {
    id: u64,
    tab_id: TabID,
    url: []const u8,
    name: []const u8,
    media_type: []const u8,
    size: ?u64 = null,
    /// The server wants the user to save it.
    is_attachment: bool = false,
    has_user_activation: bool = false,

    pub fn deinit(self: *FileOffer, allocator: Allocator) void {
        for ([_][]const u8{ self.url, self.name, self.media_type }) |text| if (text.len > 0) allocator.free(text);
    }
};

pub const FileState = enum(u8) {
    loading = 0,
    complete = 1,
    broken_off = 2,
    cannot_be_written = 3,
};

pub const FileProgress = struct {
    id: u64,
    tab_id: TabID,
    /// How many bytes are in the file
    received: u64,
    state: FileState,
};

/// Where the engine writes a file, or null if the client does not want it
pub const FileResponse = struct {
    path: ?[]const u8 = null,

    pub fn deinit(self: *FileResponse, allocator: Allocator) void {
        if (self.path) |path| allocator.free(path);
    }
};

/// What a client needs to show a website inside of a page (`crane_mock_host_web_frame`).
pub const WebFrame = struct {
    /// The full address
    url: []const u8,
    /// What the server of the page says about websites inside of it, as in the header `Content-Security-Policy`
    policy: []const u8 = "",
    /// As in the header `Referrer-Policy`. Empty if the server of the page has said nothing that is known.
    referrer_policy: []const u8 = "",

    pub fn deinit(self: *WebFrame, allocator: Allocator) void {
        for ([_][]const u8{ self.url, self.policy, self.referrer_policy }) |text| allocator.free(text);
    }

    pub fn clone(self: *const WebFrame, allocator: Allocator) Allocator.Error!WebFrame {
        const url = try allocator.dupe(u8, self.url);
        errdefer allocator.free(url);
        const policy = try allocator.dupe(u8, self.policy);
        errdefer allocator.free(policy);
        return .{ .url = url, .policy = policy, .referrer_policy = try allocator.dupe(u8, self.referrer_policy) };
    }
};

/// What a page shows besides its elements
pub const ResourceKind = enum(u8) {
    image = 0,
    font = 1,
    model = 2,
    /// Also the playlist of a stream (HLS)
    video = 3,
    /// What the playlist names: a part, its start, a key or another playlist
    part = 4,
};

pub const ByteRange = struct {
    offset: u64,
    /// Null for everything from `offset` on
    length: ?u64 = null,
};

/// The client wants a file for a page (`crane_mock_host_load_resource`).
pub const ResourceRequest = struct {
    /// The client chooses it.
    id: u64,
    /// The element that shows the file, or 0 for a screen of the app
    node_id: NodeID = 0,
    kind: ResourceKind,
    url: []const u8,
    /// What the client can use, as in the header `Accept`. Empty for everything
    accept: []const u8 = "",
    max_bytes: ?u64 = null,
    /// The one that the client still has
    known_version: ?[]const u8 = null,
    range: ?ByteRange = null,

    pub fn deinit(self: *ResourceRequest, allocator: Allocator) void {
        for ([_][]const u8{ self.url, self.accept }) |text| if (text.len > 0) allocator.free(text);
        if (self.known_version) |version| allocator.free(version);
    }

    pub fn clone(self: *const ResourceRequest, allocator: Allocator) Allocator.Error!ResourceRequest {
        var copy = self.*;
        copy.url = try dupeText(allocator, self.url);
        errdefer if (copy.url.len > 0) allocator.free(copy.url);
        copy.accept = try dupeText(allocator, self.accept);
        errdefer if (copy.accept.len > 0) allocator.free(copy.accept);
        if (self.known_version) |version| copy.known_version = try allocator.dupe(u8, version);
        return copy;
    }

    fn dupeText(allocator: Allocator, text: []const u8) Allocator.Error![]const u8 {
        return if (text.len == 0) "" else try allocator.dupe(u8, text);
    }
};

/// What a server says about a file before it sends the bytes
pub const ResourceAnswer = struct {
    /// After all redirects
    url: []const u8,
    status: u16,
    media_type: []const u8,
    /// The size of the whole file, if the server says it
    size: ?u64 = null,
    /// The first byte that comes
    offset: u64 = 0,
    /// Null if nobody can ask the server whether it still has this file
    version: ?[]const u8 = null,
    /// False if the file is only for this page (`Cache-Control: no-store`)
    can_be_kept: bool = true,
};

pub const ResourceFailure = enum(u8) {
    /// Nobody has answered, or the connection has broken.
    no_answer = 0,
    not_allowed = 1,
    too_large = 2,
    /// A font that does not pass the check of the engine
    damaged = 3,
};

pub const ResourceEvent = struct {
    id: u64,
    tab_id: TabID,
    part: Part,

    pub const Part = union(enum(u8)) {
        answer: ResourceAnswer = 0,
        bytes: []const u8 = 1,
        end = 2,
        failure: ResourceFailure = 3,
    };

    pub fn deinit(self: *ResourceEvent, allocator: Allocator) void {
        switch (self.part) {
            .answer => |answer| {
                for ([_][]const u8{ answer.url, answer.media_type }) |text| if (text.len > 0) allocator.free(text);
                if (answer.version) |version| allocator.free(version);
            },
            .bytes => |bytes| allocator.free(bytes),
            .end, .failure => {},
        }
    }
};

/// What the scripts of a page hear. A client never gets it, only a test that stands in for the scripts.
pub const PageEvent = struct {
    name: []const u8,
    node_id: NodeID,
    /// The button that sends the form, for `submit`
    submitter: ?NodeID = null,
    detail_json: ?[]const u8 = null,

    pub fn deinit(self: *PageEvent, allocator: Allocator) void {
        if (self.name.len > 0) allocator.free(self.name);
        if (self.detail_json) |detail| allocator.free(detail);
    }
};

/// What the engine asks a route of a test for.
pub const RouteRequest = struct {
    /// For the parts of the answer that come later
    id: u64 = 0,
    method: []const u8,
    url: []const u8,
    content_type: ?[]const u8 = null,
    body: []const u8 = "",
    accept: []const u8 = "",
    /// All other headers, such as `Range`
    headers: []KeyValue = &.{},
    profile: ClientProfile = .{},

    pub fn deinit(self: *RouteRequest, allocator: Allocator) void {
        for ([_][]const u8{ self.method, self.url, self.accept }) |text| if (text.len > 0) allocator.free(text);
        if (self.content_type) |text| allocator.free(text);
        allocator.free(self.body);
        freeKVSlice(allocator, self.headers);
        self.profile.deinit(allocator);
    }

    pub fn header(self: *const RouteRequest, name: []const u8) ?[]const u8 {
        return findHeader(self.headers, name);
    }
};

/// Whether something comes after these bytes of an answer
pub const BodyEnding = enum(u8) {
    complete = 0,
    more_follows = 1,
    /// The connection breaks.
    broken = 2,
    /// Not even the status is there yet. Everything comes later.
    later = 3,
};

/// The first header with this name
fn findHeader(headers: []const KeyValue, name: []const u8) ?[]const u8 {
    return for (headers) |item| {
        if (std.ascii.eqlIgnoreCase(item.key, name)) break item.value;
    } else null;
}

/// What the route answers.
pub const RouteResponse = struct {
    status: u16 = 200,
    /// Null for VML, and empty if the server sends none
    content_type: ?[]const u8 = null,
    /// Where a redirect leads
    location: ?[]const u8 = null,
    /// All other headers, such as `Content-Disposition`
    headers: []KeyValue = &.{},
    body: []const u8 = "",
    ending: BodyEnding = .complete,

    pub fn deinit(self: *RouteResponse, allocator: Allocator) void {
        if (self.content_type) |text| allocator.free(text);
        if (self.location) |text| allocator.free(text);
        freeKVSlice(allocator, self.headers);
        allocator.free(self.body);
    }

    pub fn header(self: *const RouteResponse, name: []const u8) ?[]const u8 {
        return findHeader(self.headers, name);
    }
};

/// Whether a page needs to know where the pointer is.
pub const Hover = struct {
    tab_id: TabID,
    is_wanted: bool,
};

pub const ConsoleLevel = enum(u8) {
    debug = 0,
    log = 1,
    info = 2,
    warning = 3,
    @"error" = 4,
};

pub const IMEPhase = enum(u8) {
    start = 0,
    update = 1,
    end = 2,
    cancel = 3,
};

pub const InputEvent = union(enum(u8)) {
    activate: NodeID = 0,
    edit_control: struct {
        node_id: NodeID,
        state: ControlState,
        edit_revision: u64 = 0,
        is_final: bool = false,
        /// Without the user, the client only says what the control shows already. The page hears nothing of that.
        is_from_user: bool = true,
    } = 1,
    key: struct {
        node_id: ?NodeID,
        key: []const u8,
        code: []const u8,
        is_down: bool,
        modifiers: u32,
    } = 2,
    ime: struct {
        node_id: NodeID,
        phase: IMEPhase,
        text: []const u8,
    } = 3,
    focus: ?NodeID = 4,
    hover: struct {
        node_id: NodeID,
        is_hovering: bool,
    } = 5,
    custom_event: struct {
        node_id: NodeID,
        name: []const u8,
        detail_json: ?[]const u8,
        is_from_user: bool = false,
    } = 6,
    /// A control says itself that what the user has entered is wrong, as with `setValidity()`. Null takes that back.
    set_validity: struct {
        node_id: NodeID,
        message: ?[]const u8,
    } = 7,

    pub fn deinit(self: *InputEvent, allocator: Allocator) void {
        switch (self.*) {
            .activate, .focus, .hover => {},
            .edit_control => |e| e.state.deinit(allocator),
            .key => |k| {
                allocator.free(k.key);
                allocator.free(k.code);
            },
            .ime => |i| allocator.free(i.text),
            .custom_event => |c| {
                allocator.free(c.name);
                if (c.detail_json) |d| allocator.free(d);
            },
            .set_validity => |v| if (v.message) |message| allocator.free(message),
        }
    }

    pub fn clone(self: InputEvent, allocator: Allocator) Allocator.Error!InputEvent {
        return switch (self) {
            .activate => |id| .{ .activate = id },
            .focus => |id| .{ .focus = id },
            .hover => |h| .{ .hover = h },
            .edit_control => |e| .{ .edit_control = .{
                .node_id = e.node_id,
                .state = try e.state.clone(allocator),
                .edit_revision = e.edit_revision,
                .is_final = e.is_final,
                .is_from_user = e.is_from_user,
            } },
            .key => |k| blk: {
                const k_dup = try allocator.dupe(u8, k.key);
                errdefer allocator.free(k_dup);
                const c_dup = try allocator.dupe(u8, k.code);
                break :blk .{ .key = .{
                    .node_id = k.node_id,
                    .key = k_dup,
                    .code = c_dup,
                    .is_down = k.is_down,
                    .modifiers = k.modifiers,
                } };
            },
            .ime => |i| .{ .ime = .{
                .node_id = i.node_id,
                .phase = i.phase,
                .text = try allocator.dupe(u8, i.text),
            } },
            .custom_event => |c| blk: {
                const n_dup = try allocator.dupe(u8, c.name);
                errdefer allocator.free(n_dup);
                const d_dup = if (c.detail_json) |d| try allocator.dupe(u8, d) else null;
                break :blk .{ .custom_event = .{
                    .node_id = c.node_id,
                    .name = n_dup,
                    .detail_json = d_dup,
                    .is_from_user = c.is_from_user,
                } };
            },
            .set_validity => |v| .{ .set_validity = .{
                .node_id = v.node_id,
                .message = if (v.message) |message| try allocator.dupe(u8, message) else null,
            } },
        };
    }
};

pub const FontStyle = enum(u8) {
    normal = 0,
    italic = 1,
    oblique = 2,
};

pub const FontDisplay = enum(u8) {
    auto = 0,
    block = 1,
    swap = 2,
    fallback = 3,
    optional = 4,
};

pub const FontFacePayload = struct {
    /// 0 in the results of the parsers, which know no tab.
    tab_id: TabID = 0,
    node_id: NodeID = 0,
    family: []const u8,
    weight: u16 = 400,
    style: FontStyle = .normal,
    display: FontDisplay = .swap,
    src_url: ?[]const u8 = null,
    font_bytes: ?[]const u8 = null,

    pub fn deinit(self: *FontFacePayload, allocator: Allocator) void {
        if (self.family.len > 0) allocator.free(self.family);
        if (self.src_url) |u| allocator.free(u);
        if (self.font_bytes) |d| allocator.free(d);
        self.node_id = 0;
        self.family = "";
        self.src_url = null;
        self.font_bytes = null;
    }

    pub fn clone(self: FontFacePayload, allocator: Allocator) Allocator.Error!FontFacePayload {
        const fam = if (self.family.len > 0) try allocator.dupe(u8, self.family) else "";
        errdefer if (fam.len > 0) allocator.free(fam);
        const url = if (self.src_url) |u| try allocator.dupe(u8, u) else null;
        errdefer if (url) |u| allocator.free(u);
        const bytes = if (self.font_bytes) |d| try allocator.dupe(u8, d) else null;
        return .{
            .tab_id = self.tab_id,
            .node_id = self.node_id,
            .family = fam,
            .weight = self.weight,
            .style = self.style,
            .display = self.display,
            .src_url = url,
            .font_bytes = bytes,
        };
    }
};

pub const LifecycleKind = enum(u8) {
    launch = 0,
    connecting = 1,
    disconnected = 2,
    @"error" = 3,
};

pub const LifecyclePresentation = enum(u8) {
    automatic = 0,
    overlay = 1,
    replace = 2,
};

pub const LifecycleTemplate = struct {
    kind: LifecycleKind,
    presentation: LifecyclePresentation,
    node: SubtreeNode,

    pub fn deinit(self: *LifecycleTemplate, allocator: Allocator) void {
        self.node.deinit(allocator);
    }
};

pub fn dupeLifecycleTemplates(allocator: Allocator, templates: []const LifecycleTemplate) Allocator.Error![]LifecycleTemplate {
    if (templates.len == 0) return &.{};
    const out = try allocator.alloc(LifecycleTemplate, templates.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |*t| t.deinit(allocator);
        allocator.free(out);
    }
    for (templates, out) |*src, *dst| {
        dst.* = .{ .kind = src.kind, .presentation = src.presentation, .node = try src.node.clone(allocator) };
        built += 1;
    }
    return out;
}

pub fn freeLifecycleTemplates(allocator: Allocator, templates: []LifecycleTemplate) void {
    for (templates) |*t| t.deinit(allocator);
    if (templates.len > 0) allocator.free(templates);
}

/// A `<link rel="stylesheet">` or a `<style>` of a page.
pub const StylesheetElement = struct {
    source: Source,
    media_type: ?[]const u8 = null,
    media_query: ?[]const u8 = null,
    /// It is an element of the tree, where a script can change it. The wire format does not say this.
    is_in_body: bool = false,
    /// For `Content-Security-Policy`. The wire format does not have it, because a client has no use for it.
    nonce: ?[]const u8 = null,

    pub const Source = union(enum(u8)) {
        /// The address, as the page has written it
        link: []const u8 = 0,
        rules: []const u8 = 1,

        pub fn text(self: Source) []const u8 {
            return switch (self) {
                inline else => |bytes| bytes,
            };
        }
    };

    pub fn clone(self: *const StylesheetElement, allocator: Allocator) Allocator.Error!StylesheetElement {
        const source: Source = switch (self.source) {
            .link => |address| .{ .link = try allocator.dupe(u8, address) },
            .rules => |rules| .{ .rules = try allocator.dupe(u8, rules) },
        };
        errdefer allocator.free(source.text());
        const media_type: ?[]const u8 = if (self.media_type) |m| try allocator.dupe(u8, m) else null;
        errdefer if (media_type) |m| allocator.free(m);
        const media_query: ?[]const u8 = if (self.media_query) |q| try allocator.dupe(u8, q) else null;
        errdefer if (media_query) |q| allocator.free(q);
        const nonce: ?[]const u8 = if (self.nonce) |text| try allocator.dupe(u8, text) else null;
        return .{ .source = source, .media_type = media_type, .media_query = media_query, .is_in_body = self.is_in_body, .nonce = nonce };
    }

    pub fn deinit(self: *const StylesheetElement, allocator: Allocator) void {
        allocator.free(self.source.text());
        if (self.media_type) |m| allocator.free(m);
        if (self.media_query) |q| allocator.free(q);
        if (self.nonce) |text| allocator.free(text);
    }
};

pub fn cloneStylesheetElements(allocator: Allocator, items: []const StylesheetElement) Allocator.Error![]StylesheetElement {
    if (items.len == 0) return &.{};
    const out = try allocator.alloc(StylesheetElement, items.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |*item| item.deinit(allocator);
        allocator.free(out);
    }
    for (items, out) |*item, *copy| {
        copy.* = try item.clone(allocator);
        built += 1;
    }
    return out;
}

pub fn freeStylesheetElements(allocator: Allocator, items: []StylesheetElement) void {
    for (items) |*item| item.deinit(allocator);
    if (items.len > 0) allocator.free(items);
}

pub const InlineStyleBlock = struct {
    media_type: ?[]const u8 = null,
    body: []const u8,

    pub fn deinit(self: *InlineStyleBlock, allocator: Allocator) void {
        if (self.media_type) |m| allocator.free(m);
        allocator.free(self.body);
    }
};

pub const ClientProfile = struct {
    dialect: []const u8 = "swiftui",
    media_type: []const u8 = "text/swiftui+vml",
    params: []KeyValue = &.{},

    pub fn getParam(self: *const ClientProfile, key: []const u8) ?[]const u8 {
        for (self.params) |kv| {
            if (std.ascii.eqlIgnoreCase(kv.key, key)) return kv.value;
        }
        return null;
    }

    pub fn deinit(self: *ClientProfile, allocator: Allocator) void {
        if (self.dialect.len > 0) allocator.free(self.dialect);
        if (self.media_type.len > 0) allocator.free(self.media_type);
        freeKVSlice(allocator, self.params);
        self.dialect = "";
        self.media_type = "";
        self.params = &.{};
    }

    pub fn clone(self: *const ClientProfile, allocator: Allocator) Allocator.Error!ClientProfile {
        const d = if (self.dialect.len > 0) try allocator.dupe(u8, self.dialect) else "";
        errdefer if (d.len > 0) allocator.free(d);
        const mt = if (self.media_type.len > 0) try allocator.dupe(u8, self.media_type) else "";
        errdefer if (mt.len > 0) allocator.free(mt);
        const p = try dupeKVSlice(allocator, self.params);
        return .{
            .dialect = d,
            .media_type = mt,
            .params = p,
        };
    }
};

pub const DialectCapabilities = struct {
    dialect: []const u8 = "swiftui",
    supported_elements: []const []const u8 = &.{},
    supported_modifiers: []const []const u8 = &.{},
    has_signature_probe: bool = false,

    pub fn deinit(self: *DialectCapabilities, allocator: Allocator) void {
        if (self.dialect.len > 0) allocator.free(self.dialect);
        freeStringSlice(allocator, self.supported_elements);
        freeStringSlice(allocator, self.supported_modifiers);
    }

    pub fn supportsElement(self: *const DialectCapabilities, name: []const u8) bool {
        for (self.supported_elements) |e| {
            if (std.mem.eql(u8, e, name)) return true;
        }
        return false;
    }

    pub fn supportsModifier(self: *const DialectCapabilities, name: []const u8) bool {
        for (self.supported_modifiers) |m| {
            if (std.mem.eql(u8, m, name)) return true;
        }
        return false;
    }
};

pub const Rect = extern struct {
    x: f64 = 0,
    y: f64 = 0,
    width: f64 = 0,
    height: f64 = 0,

    pub fn contains(self: Rect, px: f64, py: f64) bool {
        if (!std.math.isFinite(self.x) or !std.math.isFinite(self.y) or
            !std.math.isFinite(self.width) or !std.math.isFinite(self.height) or
            !std.math.isFinite(px) or !std.math.isFinite(py))
        {
            return false;
        }
        if (self.width <= 0 or self.height <= 0) return false;
        return px >= self.x and (px - self.x) < self.width and
            py >= self.y and (py - self.y) < self.height;
    }
};

pub const ScrollMetrics = extern struct {
    offset_x: f64 = 0,
    offset_y: f64 = 0,
    content_width: f64 = 0,
    content_height: f64 = 0,
    viewport_width: f64 = 0,
    viewport_height: f64 = 0,
};

pub const ViewportMetrics = extern struct {
    width: f64 = 0,
    height: f64 = 0,
    scale_factor: f64 = 1,
    refresh_rate_hz: f64 = 60,
};

pub const CSSEnv = struct {
    safe_area_top: f64 = 0,
    safe_area_right: f64 = 0,
    safe_area_bottom: f64 = 0,
    safe_area_left: f64 = 0,
    keyboard_height: f64 = 0,
};

pub const ColorScheme = enum(u8) {
    light = 0,
    dark = 1,
    system = 2,
};

pub const ReachabilityState = struct {
    is_connected: bool = true,
    is_expensive: bool = false,
    is_constrained: bool = false,
    interface_kind: []const u8 = "other",

    pub fn deinit(self: *ReachabilityState, allocator: Allocator) void {
        if (self.interface_kind.len > 0) allocator.free(self.interface_kind);
    }

    pub fn clone(self: ReachabilityState, allocator: Allocator) Allocator.Error!ReachabilityState {
        return .{
            .is_connected = self.is_connected,
            .is_expensive = self.is_expensive,
            .is_constrained = self.is_constrained,
            .interface_kind = try allocator.dupe(u8, self.interface_kind),
        };
    }
};

pub const ControlStateSchema = enum(u8) {
    none = 0,
    text = 1,
    checked = 2,
    selection = 3,
    numeric = 4,
    date = 5,
    multi_date = 6,
    color = 7,
    /// The user chooses files with it. Its `ControlState` lists their ids.
    files = 8,
    /// A value of the control's own, such as `{"low": 20, "high": 80}`
    json = 9,
};

/// What an element is in a form (client-spec 3.4).
pub const FormRole = enum(u8) {
    none = 0,
    form = 1,
    control = 2,
    button = 3,
};

/// What an attribute can say about its element (client-spec 3.4).
pub const ElementState = enum(u8) {
    disabled = 0,
    required = 1,
    /// A text can have several lines.
    multiline = 2,
    checked = 3,
    selected = 4,
    multiple = 5,
    read_only = 6,
    placeholder = 7,
    /// A date without a time
    day_only = 8,
    /// A time without a day
    time_only = 9,
    /// A color that is never translucent
    @"opaque" = 10,
    /// A time that also has seconds. It only counts together with `time_only`.
    seconds = 11,
};

/// An attribute that says that its element is in a state.
pub const StateAttribute = struct {
    state: ElementState,
    /// Empty if the element is always in this state.
    name: []const u8,
    /// The value that means it, in upper or lower case. Without one, it is a boolean attribute.
    value: ?[]const u8 = null,

    pub fn deinit(self: *const StateAttribute, allocator: Allocator) void {
        if (self.name.len > 0) allocator.free(self.name);
        if (self.value) |value| allocator.free(value);
    }
};

fn dupeStateAttributes(allocator: Allocator, items: []const StateAttribute) Allocator.Error![]const StateAttribute {
    if (items.len == 0) return &.{};
    const out = try allocator.alloc(StateAttribute, items.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |*item| item.deinit(allocator);
        allocator.free(out);
    }
    for (items, out) |item, *copy| {
        const name = if (item.name.len > 0) try allocator.dupe(u8, item.name) else "";
        errdefer if (name.len > 0) allocator.free(name);
        copy.* = .{ .state = item.state, .name = name, .value = if (item.value) |value| try allocator.dupe(u8, value) else null };
        built += 1;
    }
    return out;
}

pub fn freeStateAttributes(allocator: Allocator, items: []const StateAttribute) void {
    for (items) |*item| item.deinit(allocator);
    if (items.len > 0) allocator.free(items);
}

/// How the client shows what a link leads to
pub const LinkOpens = enum(u8) { in_place = 0, push = 1, in_browser = 2 };

pub const ElementDefinitionSpec = struct {
    tag_name: []const u8,
    observed_attributes: []const []const u8 = &.{},
    form_role: FormRole = .none,
    /// The element only has this role if it has one of these attributes. So a list without a `selection`, which only arranges
    /// its rows, is no control. Empty if the element always has the role.
    form_role_attributes: []const []const u8 = &.{},
    control_state_schema: ControlStateSchema = .none,
    /// The attribute of a form control that `value` is an alias of, such as `isOn`. Empty if it is `value` itself.
    value_alias: []const u8 = "",
    /// The attributes that hold the value of an element that has a state and is no form control. The first one that the element has counts.
    value_attributes: []const []const u8 = &.{},
    /// That attribute and `value` of a form control, as the registry has put them together. Empty for every other element.
    value_names: []const []const u8 = &.{},
    /// Those of them that only have to be there to mean true. All others have to say `true` or `false` (VML 3.4).
    presence_attributes: []const []const u8 = &.{},
    /// The value of an element that has none of them, as the first one would write it. For a date, `now` is the moment when
    /// the element came into the page.
    default_value: ?[]const u8 = null,
    /// The value is a password.
    value_is_secret: bool = false,
    /// A form sends a field for each member of the value, not one with the whole JSON.
    sends_each_member: bool = false,
    /// The attributes that hold the range of a number or a date. The first one that the element has counts, too.
    min_attributes: []const []const u8 = &.{},
    max_attributes: []const []const u8 = &.{},
    step_attributes: []const []const u8 = &.{},
    /// The ends of the range without such an attribute, as it would write them.
    default_min: ?[]const u8 = null,
    default_max: ?[]const u8 = null,
    /// The attributes that say whether it is disabled, required and so on. One of them is enough.
    state_attributes: []const StateAttribute = &.{},
    /// The attributes that hold the address of a link. The first one that is not blank counts.
    link_attributes: []const []const u8 = &.{},
    /// It also counts for a link without an address. Then only a script knows where it leads.
    link_opens: LinkOpens = .in_place,
    /// The attributes that hold where the selection of a text starts and ends. Empty if there is none.
    selection_start_attribute: []const u8 = "",
    selection_end_attribute: []const u8 = "",
    default_aria_role: []const u8 = "",
    template_slots: []const []const u8 = &.{},
    context_specific_modifiers: bool = false,
    js_properties: []const []const u8 = &.{},
    js_methods: []const []const u8 = &.{},
    dispatched_events: []const []const u8 = &.{},

    /// The attributes that hold the value, in the order in which they count.
    pub fn valueNames(self: *const ElementDefinitionSpec) []const []const u8 {
        return if (self.value_names.len > 0) self.value_names else self.value_attributes;
    }

    /// What an element with these attributes is in a form. `attrs` has a function `get(name) ?[]const u8`.
    pub fn formRoleOf(self: *const ElementDefinitionSpec, attrs: anytype) FormRole {
        if (self.form_role_attributes.len == 0) return self.form_role;
        return for (self.form_role_attributes) |name| {
            if (attrs.get(name) != null) break self.form_role;
        } else .none;
    }

    pub fn isLink(self: *const ElementDefinitionSpec) bool {
        return self.link_attributes.len > 0 or self.link_opens != .in_place;
    }

    pub fn deinit(self: *ElementDefinitionSpec, allocator: Allocator) void {
        if (self.tag_name.len > 0) allocator.free(self.tag_name);
        freeStringSlice(allocator, self.observed_attributes);
        freeStringSlice(allocator, self.form_role_attributes);
        if (self.value_alias.len > 0) allocator.free(self.value_alias);
        freeStringSlice(allocator, self.value_attributes);
        freeStringSlice(allocator, self.value_names);
        freeStringSlice(allocator, self.presence_attributes);
        if (self.default_value) |value| allocator.free(value);
        freeStringSlice(allocator, self.min_attributes);
        freeStringSlice(allocator, self.max_attributes);
        freeStringSlice(allocator, self.step_attributes);
        if (self.default_min) |value| allocator.free(value);
        if (self.default_max) |value| allocator.free(value);
        freeStateAttributes(allocator, self.state_attributes);
        freeStringSlice(allocator, self.link_attributes);
        if (self.selection_start_attribute.len > 0) allocator.free(self.selection_start_attribute);
        if (self.selection_end_attribute.len > 0) allocator.free(self.selection_end_attribute);
        if (self.default_aria_role.len > 0) allocator.free(self.default_aria_role);
        freeStringSlice(allocator, self.template_slots);
        freeStringSlice(allocator, self.js_properties);
        freeStringSlice(allocator, self.js_methods);
        freeStringSlice(allocator, self.dispatched_events);
        self.tag_name = "";
        self.observed_attributes = &.{};
        self.form_role_attributes = &.{};
        self.value_alias = "";
        self.value_attributes = &.{};
        self.value_names = &.{};
        self.presence_attributes = &.{};
        self.default_value = null;
        self.min_attributes = &.{};
        self.max_attributes = &.{};
        self.step_attributes = &.{};
        self.default_min = null;
        self.default_max = null;
        self.state_attributes = &.{};
        self.link_attributes = &.{};
        self.selection_start_attribute = "";
        self.selection_end_attribute = "";
        self.default_aria_role = "";
        self.template_slots = &.{};
        self.js_properties = &.{};
        self.js_methods = &.{};
        self.dispatched_events = &.{};
    }

    pub fn clone(self: *const ElementDefinitionSpec, allocator: Allocator) Allocator.Error!ElementDefinitionSpec {
        const tag = if (self.tag_name.len > 0) try allocator.dupe(u8, self.tag_name) else "";
        errdefer if (tag.len > 0) allocator.free(tag);
        const obs = try dupeStringSlice(allocator, self.observed_attributes);
        errdefer freeStringSlice(allocator, obs);
        const role_attributes = try dupeStringSlice(allocator, self.form_role_attributes);
        errdefer freeStringSlice(allocator, role_attributes);
        const alias = if (self.value_alias.len > 0) try allocator.dupe(u8, self.value_alias) else "";
        errdefer if (alias.len > 0) allocator.free(alias);
        const values = try dupeStringSlice(allocator, self.value_attributes);
        errdefer freeStringSlice(allocator, values);
        const value_names = try dupeStringSlice(allocator, self.value_names);
        errdefer freeStringSlice(allocator, value_names);
        const presence = try dupeStringSlice(allocator, self.presence_attributes);
        errdefer freeStringSlice(allocator, presence);
        const default_value = if (self.default_value) |value| try allocator.dupe(u8, value) else null;
        errdefer if (default_value) |value| allocator.free(value);
        const min = try dupeStringSlice(allocator, self.min_attributes);
        errdefer freeStringSlice(allocator, min);
        const max = try dupeStringSlice(allocator, self.max_attributes);
        errdefer freeStringSlice(allocator, max);
        const step = try dupeStringSlice(allocator, self.step_attributes);
        errdefer freeStringSlice(allocator, step);
        const default_min = if (self.default_min) |value| try allocator.dupe(u8, value) else null;
        errdefer if (default_min) |value| allocator.free(value);
        const default_max = if (self.default_max) |value| try allocator.dupe(u8, value) else null;
        errdefer if (default_max) |value| allocator.free(value);
        const states = try dupeStateAttributes(allocator, self.state_attributes);
        errdefer freeStateAttributes(allocator, states);
        const link_attributes = try dupeStringSlice(allocator, self.link_attributes);
        errdefer freeStringSlice(allocator, link_attributes);
        const selection_start = if (self.selection_start_attribute.len > 0) try allocator.dupe(u8, self.selection_start_attribute) else "";
        errdefer if (selection_start.len > 0) allocator.free(selection_start);
        const selection_end = if (self.selection_end_attribute.len > 0) try allocator.dupe(u8, self.selection_end_attribute) else "";
        errdefer if (selection_end.len > 0) allocator.free(selection_end);
        const role = if (self.default_aria_role.len > 0) try allocator.dupe(u8, self.default_aria_role) else "";
        errdefer if (role.len > 0) allocator.free(role);
        const slots = try dupeStringSlice(allocator, self.template_slots);
        errdefer freeStringSlice(allocator, slots);
        const props = try dupeStringSlice(allocator, self.js_properties);
        errdefer freeStringSlice(allocator, props);
        const methods = try dupeStringSlice(allocator, self.js_methods);
        errdefer freeStringSlice(allocator, methods);
        const events = try dupeStringSlice(allocator, self.dispatched_events);
        return .{
            .tag_name = tag,
            .observed_attributes = obs,
            .form_role = self.form_role,
            .form_role_attributes = role_attributes,
            .control_state_schema = self.control_state_schema,
            .value_alias = alias,
            .value_attributes = values,
            .value_names = value_names,
            .presence_attributes = presence,
            .default_value = default_value,
            .value_is_secret = self.value_is_secret,
            .sends_each_member = self.sends_each_member,
            .min_attributes = min,
            .max_attributes = max,
            .step_attributes = step,
            .default_min = default_min,
            .default_max = default_max,
            .state_attributes = states,
            .link_attributes = link_attributes,
            .link_opens = self.link_opens,
            .selection_start_attribute = selection_start,
            .selection_end_attribute = selection_end,
            .default_aria_role = role,
            .template_slots = slots,
            .context_specific_modifiers = self.context_specific_modifiers,
            .js_properties = props,
            .js_methods = methods,
            .dispatched_events = events,
        };
    }
};

/// As many as a node has bits for.
pub const MAX_PREPARED_MODIFIERS: usize = 8;

pub const DialectManifest = struct {
    dialect: []const u8 = "",
    content_type: []const u8 = "",
    vss_media_type: []const u8 = "",
    elements: []ElementDefinitionSpec = &.{},
    modifiers: []const []const u8 = &.{},
    /// Arguments that take the name of an attribute, such as `sheet.isPresented`.
    attribute_references: []const []const u8 = &.{},
    /// Modifiers that the client can only apply smoothly if it has prepared the element for them.
    prepared_modifiers: []const []const u8 = &.{},
    /// Modifiers with which the user chooses files for an element.
    file_modifiers: []const []const u8 = &.{},
    native_functions: []const []const u8 = &.{},
    capability_ids: []const []const u8 = &.{},
    /// What to say about a wrong value, in the language of the user (client-spec 4.5).
    validation_messages: []const KeyValue = &.{},

    pub fn deinit(self: *DialectManifest, allocator: Allocator) void {
        if (self.dialect.len > 0) allocator.free(self.dialect);
        if (self.content_type.len > 0) allocator.free(self.content_type);
        if (self.vss_media_type.len > 0) allocator.free(self.vss_media_type);
        for (self.elements) |*el| el.deinit(allocator);
        if (self.elements.len > 0) allocator.free(self.elements);
        freeStringSlice(allocator, self.modifiers);
        freeStringSlice(allocator, self.attribute_references);
        freeStringSlice(allocator, self.prepared_modifiers);
        freeStringSlice(allocator, self.file_modifiers);
        freeStringSlice(allocator, self.native_functions);
        freeStringSlice(allocator, self.capability_ids);
        freeKVSlice(allocator, self.validation_messages);
        self.dialect = "";
        self.content_type = "";
        self.vss_media_type = "";
        self.elements = &.{};
        self.modifiers = &.{};
        self.attribute_references = &.{};
        self.prepared_modifiers = &.{};
        self.file_modifiers = &.{};
        self.native_functions = &.{};
        self.capability_ids = &.{};
        self.validation_messages = &.{};
    }

    pub fn clone(self: *const DialectManifest, allocator: Allocator) Allocator.Error!DialectManifest {
        const dialect = if (self.dialect.len > 0) try allocator.dupe(u8, self.dialect) else "";
        errdefer if (dialect.len > 0) allocator.free(dialect);
        const content_type = if (self.content_type.len > 0) try allocator.dupe(u8, self.content_type) else "";
        errdefer if (content_type.len > 0) allocator.free(content_type);
        const vss_media_type = if (self.vss_media_type.len > 0) try allocator.dupe(u8, self.vss_media_type) else "";
        errdefer if (vss_media_type.len > 0) allocator.free(vss_media_type);

        var elems: []ElementDefinitionSpec = &.{};
        if (self.elements.len > 0) {
            elems = try allocator.alloc(ElementDefinitionSpec, self.elements.len);
            var built: usize = 0;
            errdefer {
                for (elems[0..built]) |*el| el.deinit(allocator);
                allocator.free(elems);
            }
            for (self.elements, 0..) |*el, i| {
                elems[i] = try el.clone(allocator);
                built = i + 1;
            }
        }
        errdefer {
            for (elems) |*el| el.deinit(allocator);
            if (elems.len > 0) allocator.free(elems);
        }

        const modifiers = try dupeStringSlice(allocator, self.modifiers);
        errdefer freeStringSlice(allocator, modifiers);
        const attribute_references = try dupeStringSlice(allocator, self.attribute_references);
        errdefer freeStringSlice(allocator, attribute_references);
        const prepared_modifiers = try dupeStringSlice(allocator, self.prepared_modifiers);
        errdefer freeStringSlice(allocator, prepared_modifiers);
        const file_modifiers = try dupeStringSlice(allocator, self.file_modifiers);
        errdefer freeStringSlice(allocator, file_modifiers);
        const native_functions = try dupeStringSlice(allocator, self.native_functions);
        errdefer freeStringSlice(allocator, native_functions);
        const capability_ids = try dupeStringSlice(allocator, self.capability_ids);
        errdefer freeStringSlice(allocator, capability_ids);
        const validation_messages = try dupeKVSlice(allocator, self.validation_messages);

        return .{
            .dialect = dialect,
            .content_type = content_type,
            .vss_media_type = vss_media_type,
            .elements = elems,
            .modifiers = modifiers,
            .attribute_references = attribute_references,
            .prepared_modifiers = prepared_modifiers,
            .file_modifiers = file_modifiers,
            .native_functions = native_functions,
            .capability_ids = capability_ids,
            .validation_messages = validation_messages,
        };
    }
};

pub const DevToolsOptions = struct {
    enabled: bool = true,
    host: []const u8 = "",
    port: u16 = 0,
    enable_mcp: bool = false,
    mcp_port: u16 = 0,

    pub fn deinit(self: *DevToolsOptions, allocator: Allocator) void {
        if (self.host.len > 0) allocator.free(self.host);
        self.host = "";
    }
};

pub const DevToolsInfo = struct {
    active: bool = false,
    inspector_url: []const u8 = "",
    frontend_url: []const u8 = "",
    mcp_url: []const u8 = "",
    /// Each request to `mcp_url` needs it. Empty without such a server
    bearer_token: []const u8 = "",
    port: u16 = 0,

    pub fn deinit(self: *DevToolsInfo, allocator: Allocator) void {
        if (self.inspector_url.len > 0) allocator.free(self.inspector_url);
        if (self.frontend_url.len > 0) allocator.free(self.frontend_url);
        if (self.mcp_url.len > 0) allocator.free(self.mcp_url);
        if (self.bearer_token.len > 0) allocator.free(self.bearer_token);
        self.* = .{};
    }
};
