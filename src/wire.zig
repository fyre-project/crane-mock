const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");

pub const WIRE_MAGIC: u32 = 0x46595201; // "FYR\x01"
pub const MAX_TREE_NODES: usize = 500_000;
pub const MAX_LIST_ITEMS: usize = 500_000;
pub const MAX_STRING_BYTES: usize = 32 * 1024 * 1024;

pub const WireError = error{
    UnexpectedEof,
    InvalidMagic,
    InvalidTag,
    LimitExceeded,
    OutOfMemory,
};

pub const Encoder = struct {
    allocator: Allocator,
    buf: std.ArrayList(u8) = .empty,

    pub fn init(allocator: Allocator) Encoder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Encoder) void {
        self.buf.deinit(self.allocator);
    }

    pub fn toOwnedSlice(self: *Encoder) Allocator.Error![]u8 {
        return self.buf.toOwnedSlice(self.allocator);
    }

    pub fn writeU8(self: *Encoder, v: u8) Allocator.Error!void {
        try self.buf.append(self.allocator, v);
    }

    pub fn writeBool(self: *Encoder, v: bool) Allocator.Error!void {
        try self.writeU8(if (v) 1 else 0);
    }

    pub fn writeU16(self: *Encoder, v: u16) Allocator.Error!void {
        var bytes: [2]u8 = undefined;
        std.mem.writeInt(u16, &bytes, v, .little);
        try self.buf.appendSlice(self.allocator, &bytes);
    }

    pub fn writeU32(self: *Encoder, v: u32) Allocator.Error!void {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, v, .little);
        try self.buf.appendSlice(self.allocator, &bytes);
    }

    pub fn writeI32(self: *Encoder, v: i32) Allocator.Error!void {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(i32, &bytes, v, .little);
        try self.buf.appendSlice(self.allocator, &bytes);
    }

    pub fn writeU64(self: *Encoder, v: u64) Allocator.Error!void {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, v, .little);
        try self.buf.appendSlice(self.allocator, &bytes);
    }

    pub fn writeI64(self: *Encoder, v: i64) Allocator.Error!void {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(i64, &bytes, v, .little);
        try self.buf.appendSlice(self.allocator, &bytes);
    }

    pub fn writeF64(self: *Encoder, v: f64) Allocator.Error!void {
        try self.writeU64(@bitCast(v));
    }

    pub fn writeStr(self: *Encoder, s: []const u8) Allocator.Error!void {
        try self.writeU32(@intCast(s.len));
        try self.buf.appendSlice(self.allocator, s);
    }

    pub fn writeOptStr(self: *Encoder, s: ?[]const u8) Allocator.Error!void {
        if (s) |val| {
            try self.writeU8(1);
            try self.writeStr(val);
        } else {
            try self.writeU8(0);
        }
    }

    pub fn writeOptU64(self: *Encoder, v: ?u64) Allocator.Error!void {
        if (v) |val| {
            try self.writeU8(1);
            try self.writeU64(val);
        } else {
            try self.writeU8(0);
        }
    }

    pub fn writeOptI32(self: *Encoder, v: ?i32) Allocator.Error!void {
        if (v) |val| {
            try self.writeU8(1);
            try self.writeI32(val);
        } else {
            try self.writeU8(0);
        }
    }

    pub fn writeOptF64(self: *Encoder, v: ?f64) Allocator.Error!void {
        if (v) |val| {
            try self.writeU8(1);
            try self.writeF64(val);
        } else {
            try self.writeU8(0);
        }
    }

    pub fn writeStrList(self: *Encoder, items: []const []const u8) Allocator.Error!void {
        try self.writeU32(@intCast(items.len));
        for (items) |s| try self.writeStr(s);
    }

    pub fn writeOptStrList(self: *Encoder, items: ?[]const []const u8) Allocator.Error!void {
        if (items) |list| {
            try self.writeU8(1);
            try self.writeStrList(list);
        } else {
            try self.writeU8(0);
        }
    }

    pub fn writeKVList(self: *Encoder, items: []const types.KeyValue) Allocator.Error!void {
        try self.writeU32(@intCast(items.len));
        for (items) |kv| {
            try self.writeStr(kv.key);
            try self.writeStr(kv.value);
        }
    }

    pub fn writeControlState(self: *Encoder, cs: types.ControlState) Allocator.Error!void {
        try self.writeU8(@intFromEnum(cs));
        switch (cs) {
            .none => {},
            .text => |t| {
                try self.writeStr(t.value);
                try self.writeOptI32(t.selection_start);
                try self.writeOptI32(t.selection_end);
            },
            .checked => |b| try self.writeBool(b),
            .selection => |items| try self.writeStrList(items),
            .numeric => |n| {
                try self.writeF64(n.value);
                try self.writeOptF64(n.min);
                try self.writeOptF64(n.max);
                try self.writeOptF64(n.step);
            },
            .date => |s| try self.writeStr(s),
            .multi_date => |items| try self.writeStrList(items),
            .color => |s| try self.writeStr(s),
        }
    }

    /// Iterative pre-order encoding — zero recursion, safe at 2,000+ depth.
    pub fn writeSubtreeNode(self: *Encoder, root: *const types.SubtreeNode) Allocator.Error!void {
        var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
        defer stack.deinit(self.allocator);
        try stack.append(self.allocator, root);

        while (stack.items.len > 0) {
            const node = stack.pop().?;
            try self.writeU64(node.id);
            try self.writeU8(@intFromEnum(node.kind));
            try self.writeStr(node.tag_name);
            try self.writeStr(node.text_value);
            try self.writeKVList(node.attributes);
            try self.writeControlState(node.control_state);
            try self.writeU32(node.interaction_states);
            try self.writeOptStrList(node.resolved_style_statements);
            try self.writeU32(@intCast(node.children.len));

            var i = node.children.len;
            while (i > 0) {
                i -= 1;
                try stack.append(self.allocator, &node.children[i]);
            }
        }
    }

    pub fn writeRenderOp(self: *Encoder, op: *const types.RenderOp) Allocator.Error!void {
        try self.writeU8(@intFromEnum(op.*));
        switch (op.*) {
            .reset_document => |*root| try self.writeSubtreeNode(root),
            .insert_subtree => |*ins| {
                try self.writeU64(ins.parent_id);
                try self.writeOptU64(ins.previous_sibling_id);
                try self.writeSubtreeNode(&ins.node);
            },
            .remove_node => |id| try self.writeU64(id),
            .set_attribute => |a| {
                try self.writeU64(a.node_id);
                try self.writeStr(a.name);
                try self.writeStr(a.value);
            },
            .remove_attribute => |a| {
                try self.writeU64(a.node_id);
                try self.writeStr(a.name);
            },
            .set_text => |t| {
                try self.writeU64(t.node_id);
                try self.writeStr(t.text);
            },
            .set_control_state => |c| {
                try self.writeU64(c.node_id);
                try self.writeControlState(c.state);
            },
            .set_focus => |id| try self.writeOptU64(id),
            .set_interaction_states => |s| {
                try self.writeU64(s.node_id);
                try self.writeU32(s.states);
            },
            .scroll_to => |s| {
                try self.writeU64(s.node_id);
                try self.writeF64(s.x);
                try self.writeF64(s.y);
                try self.writeBool(s.animated);
            },
            .scroll_into_view => |s| {
                try self.writeU64(s.node_id);
                try self.writeU8(@intFromEnum(s.anchor));
                try self.writeBool(s.animated);
            },
            .set_resolved_styles => |s| {
                try self.writeU64(s.node_id);
                try self.writeOptStrList(s.statements);
            },
            .set_interned_styles => |s| {
                try self.writeU64(s.node_id);
                try self.writeU32(@intCast(s.indices.len));
                for (s.indices) |idx| try self.writeU32(idx);
            },
        }
    }

    pub fn writeRenderCommit(self: *Encoder, commit: *const types.RenderCommit) Allocator.Error!void {
        try self.writeU32(WIRE_MAGIC);
        try self.writeU64(commit.tab_id);
        try self.writeU64(commit.sequence);
        try self.writeU64(commit.timestamp_ns);
        try self.writeStrList(commit.style_table);
        try self.writeU32(@intCast(commit.ops.len));
        for (commit.ops) |*op| try self.writeRenderOp(op);
    }

    pub fn writeNavigationEvent(self: *Encoder, ev: *const types.NavigationEvent) Allocator.Error!void {
        try self.writeU64(ev.tab_id);
        try self.writeU8(@intFromEnum(ev.kind));
        try self.writeStr(ev.url);
        try self.writeOptStr(ev.title);
        try self.writeI32(ev.entry_index);
        try self.writeStr(ev.entry_key);
        try self.writeU8(@intFromEnum(ev.presentation_hint));
    }

    pub fn writeNavigationFailure(self: *Encoder, f: *const types.NavigationFailure) Allocator.Error!void {
        try self.writeU64(f.tab_id);
        try self.writeStr(f.url);
        try self.writeStr(f.message);
        try self.writeOptI32(f.status_code);
        try self.writeBool(f.is_offline);
    }

    pub fn writeConnectionState(self: *Encoder, state: *const types.ConnectionState) Allocator.Error!void {
        try self.writeU8(@intFromEnum(state.*));
        switch (state.*) {
            .launch, .connecting, .connected => {},
            .disconnected => |r| try self.writeOptStr(r),
            .@"error" => |*f| try self.writeNavigationFailure(f),
        }
    }

    pub fn writeDialogRequest(self: *Encoder, req: *const types.DialogRequest) Allocator.Error!void {
        try self.writeU64(req.id);
        try self.writeU64(req.tab_id);
        try self.writeU8(@intFromEnum(req.kind));
        try self.writeStr(req.message);
        try self.writeStr(req.default_text);
    }

    pub fn writeDialogResponse(self: *Encoder, resp: *const types.DialogResponse) Allocator.Error!void {
        try self.writeBool(resp.accepted);
        try self.writeOptStr(resp.text);
    }

    pub fn writeFontFacePayload(self: *Encoder, ff: *const types.FontFacePayload) Allocator.Error!void {
        try self.writeStr(ff.family);
        try self.writeOptStr(ff.source_url);
        try self.writeU16(ff.weight);
        try self.writeU8(@intFromEnum(ff.style));
        try self.writeU8(@intFromEnum(ff.display));
        try self.writeOptStr(ff.data);
        try self.writeOptStr(ff.file_extension);
    }

    pub fn writeInputEvent(self: *Encoder, ev: *const types.InputEvent) Allocator.Error!void {
        try self.writeU8(@intFromEnum(ev.*));
        switch (ev.*) {
            .activate => |id| try self.writeU64(id),
            .edit_control => |e| {
                try self.writeU64(e.node_id);
                try self.writeControlState(e.state);
            },
            .key => |k| {
                try self.writeOptU64(k.node_id);
                try self.writeStr(k.key);
                try self.writeStr(k.code);
                try self.writeBool(k.is_down);
                try self.writeU32(k.modifiers);
            },
            .ime => |i| {
                try self.writeU64(i.node_id);
                try self.writeU8(@intFromEnum(i.phase));
                try self.writeStr(i.text);
            },
            .focus => |id| try self.writeOptU64(id),
            .hover => |h| {
                try self.writeU64(h.node_id);
                try self.writeBool(h.is_hovering);
            },
            .custom_event => |c| {
                try self.writeU64(c.node_id);
                try self.writeStr(c.name);
                try self.writeOptStr(c.detail_json);
            },
            .attribute_mutation => |m| {
                try self.writeU64(m.node_id);
                try self.writeStr(m.name);
                try self.writeOptStr(m.value);
                try self.writeStr(m.event_name);
                try self.writeOptStr(m.detail_json);
            },
        }
    }

    pub fn writeClientProfile(self: *Encoder, p: *const types.ClientProfile) Allocator.Error!void {
        try self.writeStr(p.dialect);
        try self.writeStr(p.media_type);
        try self.writeKVList(p.params);
    }

    pub fn writeDialectCapabilities(self: *Encoder, caps: *const types.DialectCapabilities) Allocator.Error!void {
        try self.writeStr(caps.dialect);
        try self.writeStrList(caps.supported_elements);
        try self.writeStrList(caps.supported_modifiers);
        try self.writeBool(caps.has_signature_probe);
    }

    pub fn writeCSSEnv(self: *Encoder, env: *const types.CSSEnv) Allocator.Error!void {
        try self.writeF64(env.safe_area_top);
        try self.writeF64(env.safe_area_bottom);
        try self.writeF64(env.safe_area_leading);
        try self.writeF64(env.safe_area_trailing);
        try self.writeF64(env.keyboard_inset_bottom);
        try self.writeF64(env.preferred_text_scale);
    }

    pub fn writeUserPreferences(self: *Encoder, prefs: *const types.UserPreferences) Allocator.Error!void {
        try self.writeU8(@intFromEnum(prefs.color_scheme));
        try self.writeBool(prefs.reduced_motion);
        try self.writeBool(prefs.high_contrast);
    }

    pub fn writeReachability(self: *Encoder, r: *const types.ReachabilityState) Allocator.Error!void {
        try self.writeBool(r.is_connected);
        try self.writeBool(r.is_expensive);
        try self.writeBool(r.is_constrained);
        try self.writeStr(r.interface_kind);
    }

    pub fn writeElementDefinitionSpec(self: *Encoder, spec: *const types.ElementDefinitionSpec) Allocator.Error!void {
        try self.writeStr(spec.tag_name);
        try self.writeStrList(spec.observed_attributes);
        try self.writeBool(spec.form_associated);
        try self.writeU8(@intFromEnum(spec.control_state_schema));
        try self.writeStr(spec.default_aria_role);
        try self.writeStrList(spec.template_slots);
        try self.writeBool(spec.context_specific_modifiers);
        try self.writeStrList(spec.js_properties);
        try self.writeStrList(spec.js_methods);
        try self.writeStrList(spec.dispatched_events);
    }

    pub fn writeDialectManifest(self: *Encoder, manifest: *const types.DialectManifest) Allocator.Error!void {
        try self.writeU32(WIRE_MAGIC);
        try self.writeStr(manifest.dialect);
        try self.writeStr(manifest.content_type);
        try self.writeStr(manifest.vss_media_type);
        try self.writeU32(@intCast(manifest.elements.len));
        for (manifest.elements) |*el| {
            try self.writeElementDefinitionSpec(el);
        }
        try self.writeStrList(manifest.modifiers);
        try self.writeStrList(manifest.native_functions);
        try self.writeStrList(manifest.capability_ids);
    }

    pub fn writeDevToolsOptions(self: *Encoder, opts: *const types.DevToolsOptions) Allocator.Error!void {
        try self.writeBool(opts.enabled);
        try self.writeStr(opts.host);
        try self.writeU16(opts.port);
        try self.writeBool(opts.enable_mcp);
        try self.writeU16(opts.mcp_port);
    }

    pub fn writeDevToolsInfo(self: *Encoder, info: *const types.DevToolsInfo) Allocator.Error!void {
        try self.writeBool(info.active);
        try self.writeStr(info.inspector_url);
        try self.writeStr(info.frontend_url);
        try self.writeStr(info.mcp_url);
        try self.writeU16(info.port);
    }
};

pub const Decoder = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn init(data: []const u8) Decoder {
        return .{ .data = data };
    }

    pub fn readU8(self: *Decoder) WireError!u8 {
        if (self.pos >= self.data.len) return error.UnexpectedEof;
        const v = self.data[self.pos];
        self.pos += 1;
        return v;
    }

    pub fn readBool(self: *Decoder) WireError!bool {
        return (try self.readU8()) != 0;
    }

    pub fn readU16(self: *Decoder) WireError!u16 {
        if (self.pos + 2 > self.data.len) return error.UnexpectedEof;
        const v = std.mem.readInt(u16, self.data[self.pos..][0..2], .little);
        self.pos += 2;
        return v;
    }

    pub fn readU32(self: *Decoder) WireError!u32 {
        if (self.pos + 4 > self.data.len) return error.UnexpectedEof;
        const v = std.mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    pub fn readI32(self: *Decoder) WireError!i32 {
        if (self.pos + 4 > self.data.len) return error.UnexpectedEof;
        const v = std.mem.readInt(i32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    pub fn readU64(self: *Decoder) WireError!u64 {
        if (self.pos + 8 > self.data.len) return error.UnexpectedEof;
        const v = std.mem.readInt(u64, self.data[self.pos..][0..8], .little);
        self.pos += 8;
        return v;
    }

    pub fn readF64(self: *Decoder) WireError!f64 {
        return @bitCast(try self.readU64());
    }

    pub fn readStrBorrowed(self: *Decoder) WireError![]const u8 {
        const len = try self.readU32();
        if (len > MAX_STRING_BYTES) return error.LimitExceeded;
        if (self.pos + len > self.data.len) return error.UnexpectedEof;
        const s = self.data[self.pos .. self.pos + len];
        self.pos += len;
        return s;
    }

    pub fn readStrOwned(self: *Decoder, allocator: Allocator) WireError![]const u8 {
        const s = try self.readStrBorrowed();
        if (s.len == 0) return "";
        return try allocator.dupe(u8, s);
    }

    pub fn readOptStrOwned(self: *Decoder, allocator: Allocator) WireError!?[]const u8 {
        const present = try self.readU8();
        if (present == 0) return null;
        const s = try self.readStrBorrowed();
        return try allocator.dupe(u8, s);
    }

    pub fn readOptU64(self: *Decoder) WireError!?u64 {
        const present = try self.readU8();
        if (present == 0) return null;
        return try self.readU64();
    }

    pub fn readOptI32(self: *Decoder) WireError!?i32 {
        const present = try self.readU8();
        if (present == 0) return null;
        return try self.readI32();
    }

    pub fn readOptF64(self: *Decoder) WireError!?f64 {
        const present = try self.readU8();
        if (present == 0) return null;
        return try self.readF64();
    }

    pub fn readStrListOwned(self: *Decoder, allocator: Allocator) WireError![]const []const u8 {
        const count = try self.readU32();
        if (count > MAX_LIST_ITEMS) return error.LimitExceeded;
        if (count == 0) return &.{};
        const out = try allocator.alloc([]const u8, count);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |s| allocator.free(s);
            allocator.free(out);
        }
        for (0..count) |i| {
            const s = try self.readStrBorrowed();
            out[i] = try allocator.dupe(u8, s);
            built = i + 1;
        }
        return out;
    }

    pub fn readOptStrListOwned(self: *Decoder, allocator: Allocator) WireError!?[]const []const u8 {
        const present = try self.readU8();
        if (present == 0) return null;
        return try self.readStrListOwned(allocator);
    }

    pub fn readKVListOwned(self: *Decoder, allocator: Allocator) WireError![]types.KeyValue {
        const count = try self.readU32();
        if (count > MAX_LIST_ITEMS) return error.LimitExceeded;
        if (count == 0) return &.{};
        const out = try allocator.alloc(types.KeyValue, count);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |kv| {
                allocator.free(kv.key);
                allocator.free(kv.value);
            }
            allocator.free(out);
        }
        for (0..count) |i| {
            const kb = try self.readStrBorrowed();
            const vb = try self.readStrBorrowed();
            const k = try allocator.dupe(u8, kb);
            errdefer allocator.free(k);
            const v = try allocator.dupe(u8, vb);
            out[i] = .{ .key = k, .value = v };
            built = i + 1;
        }
        return out;
    }

    pub fn readControlState(self: *Decoder, allocator: Allocator) WireError!types.ControlState {
        const tag = try self.readU8();
        return switch (tag) {
            0 => .none,
            1 => .{ .text = .{
                .value = try allocator.dupe(u8, try self.readStrBorrowed()),
                .selection_start = try self.readOptI32(),
                .selection_end = try self.readOptI32(),
            } },
            2 => .{ .checked = try self.readBool() },
            3 => .{ .selection = try self.readStrListOwned(allocator) },
            4 => .{ .numeric = .{
                .value = try self.readF64(),
                .min = try self.readOptF64(),
                .max = try self.readOptF64(),
                .step = try self.readOptF64(),
            } },
            5 => .{ .date = try allocator.dupe(u8, try self.readStrBorrowed()) },
            6 => .{ .multi_date = try self.readStrListOwned(allocator) },
            7 => .{ .color = try allocator.dupe(u8, try self.readStrBorrowed()) },
            else => error.InvalidTag,
        };
    }

    /// Iterative pre-order decoder — zero recursion, safe at 2,000+ depth.
    pub fn readSubtreeNode(self: *Decoder, allocator: Allocator) WireError!types.SubtreeNode {
        const Frame = struct {
            node: types.SubtreeNode,
            children_expected: usize,
            children_buf: []types.SubtreeNode,
            children_filled: usize,
        };

        var stack: std.ArrayList(Frame) = .empty;
        defer {
            for (stack.items) |*f| {
                f.node.deinit(allocator);
                for (f.children_buf[0..f.children_filled]) |*c| c.deinit(allocator);
                if (f.children_buf.len > 0) allocator.free(f.children_buf);
            }
            stack.deinit(allocator);
        }

        var nodes_read: usize = 0;

        while (true) {
            nodes_read += 1;
            if (nodes_read > MAX_TREE_NODES) return error.LimitExceeded;

            const id = try self.readU64();
            const kind_raw = try self.readU8();
            const kind = std.enums.fromInt(types.NodeKind, kind_raw) orelse return error.InvalidTag;
            const tag_name = try self.readStrOwned(allocator);
            errdefer if (tag_name.len > 0) allocator.free(tag_name);
            const text_value = try self.readStrOwned(allocator);
            errdefer if (text_value.len > 0) allocator.free(text_value);
            const attrs = try self.readKVListOwned(allocator);
            errdefer types.freeKVSlice(allocator, attrs);
            const cs = try self.readControlState(allocator);
            errdefer cs.deinit(allocator);
            const istates = try self.readU32();
            const resolved = try self.readOptStrListOwned(allocator);
            errdefer if (resolved) |r| types.freeStringSlice(allocator, r);
            const child_count = try self.readU32();
            if (child_count > MAX_LIST_ITEMS) return error.LimitExceeded;

            var node = types.SubtreeNode{
                .id = id,
                .kind = kind,
                .tag_name = tag_name,
                .text_value = text_value,
                .attributes = attrs,
                .control_state = cs,
                .interaction_states = istates,
                .resolved_style_statements = resolved,
                .children = &.{},
            };

            if (child_count > 0) {
                errdefer node.deinit(allocator);
                const cbuf = try allocator.alloc(types.SubtreeNode, child_count);
                try stack.append(allocator, .{
                    .node = node,
                    .children_expected = child_count,
                    .children_buf = cbuf,
                    .children_filled = 0,
                });
                continue;
            }

            // Leaf node completed — bubble up through any completed ancestors.
            var completed = node;
            while (stack.items.len > 0) {
                const top = &stack.items[stack.items.len - 1];
                top.children_buf[top.children_filled] = completed;
                top.children_filled += 1;
                if (top.children_filled < top.children_expected) {
                    break;
                }
                const finished = stack.pop().?;
                completed = finished.node;
                completed.children = finished.children_buf;
            } else {
                return completed;
            }
        }
    }

    pub fn readRenderOp(self: *Decoder, allocator: Allocator) WireError!types.RenderOp {
        const tag = try self.readU8();
        return switch (tag) {
            0 => .{ .reset_document = try self.readSubtreeNode(allocator) },
            1 => .{ .insert_subtree = .{
                .parent_id = try self.readU64(),
                .previous_sibling_id = try self.readOptU64(),
                .node = try self.readSubtreeNode(allocator),
            } },
            2 => .{ .remove_node = try self.readU64() },
            3 => blk: {
                const nid = try self.readU64();
                const name = try allocator.dupe(u8, try self.readStrBorrowed());
                errdefer allocator.free(name);
                const value = try allocator.dupe(u8, try self.readStrBorrowed());
                break :blk .{ .set_attribute = .{ .node_id = nid, .name = name, .value = value } };
            },
            4 => .{ .remove_attribute = .{
                .node_id = try self.readU64(),
                .name = try allocator.dupe(u8, try self.readStrBorrowed()),
            } },
            5 => .{ .set_text = .{
                .node_id = try self.readU64(),
                .text = try allocator.dupe(u8, try self.readStrBorrowed()),
            } },
            6 => .{ .set_control_state = .{
                .node_id = try self.readU64(),
                .state = try self.readControlState(allocator),
            } },
            7 => .{ .set_focus = try self.readOptU64() },
            8 => .{ .set_interaction_states = .{
                .node_id = try self.readU64(),
                .states = try self.readU32(),
            } },
            9 => .{ .scroll_to = .{
                .node_id = try self.readU64(),
                .x = try self.readF64(),
                .y = try self.readF64(),
                .animated = try self.readBool(),
            } },
            10 => blk: {
                const nid = try self.readU64();
                const anchor_raw = try self.readU8();
                const anchor = std.enums.fromInt(types.ScrollAnchor, anchor_raw) orelse return error.InvalidTag;
                const animated = try self.readBool();
                break :blk .{ .scroll_into_view = .{ .node_id = nid, .anchor = anchor, .animated = animated } };
            },
            11 => .{ .set_resolved_styles = .{
                .node_id = try self.readU64(),
                .statements = try self.readOptStrListOwned(allocator),
            } },
            12 => blk: {
                const nid = try self.readU64();
                const count = try self.readU32();
                if (count > MAX_LIST_ITEMS) return error.LimitExceeded;
                const indices: []u32 = if (count == 0) &.{} else try allocator.alloc(u32, count);
                errdefer if (count > 0) allocator.free(indices);
                for (0..count) |i| indices[i] = try self.readU32();
                break :blk .{ .set_interned_styles = .{ .node_id = nid, .indices = indices } };
            },
            else => error.InvalidTag,
        };
    }

    pub fn readRenderCommit(self: *Decoder, allocator: Allocator) WireError!types.RenderCommit {
        const magic = try self.readU32();
        if (magic != WIRE_MAGIC) return error.InvalidMagic;
        const tab_id = try self.readU64();
        const sequence = try self.readU64();
        const ts = try self.readU64();
        const style_table = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, style_table);
        const op_count = try self.readU32();
        if (op_count > MAX_LIST_ITEMS) return error.LimitExceeded;
        const ops: []types.RenderOp = if (op_count == 0) &.{} else try allocator.alloc(types.RenderOp, op_count);
        var built: usize = 0;
        errdefer {
            for (ops[0..built]) |*o| o.deinit(allocator);
            if (op_count > 0) allocator.free(ops);
        }
        for (0..op_count) |i| {
            ops[i] = try self.readRenderOp(allocator);
            built = i + 1;
        }
        return .{
            .tab_id = tab_id,
            .sequence = sequence,
            .timestamp_ns = ts,
            .style_table = style_table,
            .ops = ops,
        };
    }

    pub fn readInputEvent(self: *Decoder, allocator: Allocator) WireError!types.InputEvent {
        const tag = try self.readU8();
        return switch (tag) {
            0 => .{ .activate = try self.readU64() },
            1 => .{ .edit_control = .{
                .node_id = try self.readU64(),
                .state = try self.readControlState(allocator),
            } },
            2 => blk: {
                const nid = try self.readOptU64();
                const key = try allocator.dupe(u8, try self.readStrBorrowed());
                errdefer allocator.free(key);
                const code = try allocator.dupe(u8, try self.readStrBorrowed());
                errdefer allocator.free(code);
                const is_down = try self.readBool();
                const mods = try self.readU32();
                break :blk .{ .key = .{ .node_id = nid, .key = key, .code = code, .is_down = is_down, .modifiers = mods } };
            },
            3 => blk: {
                const nid = try self.readU64();
                const phase = std.enums.fromInt(types.IMEPhase, try self.readU8()) orelse return error.InvalidTag;
                const text = try allocator.dupe(u8, try self.readStrBorrowed());
                break :blk .{ .ime = .{ .node_id = nid, .phase = phase, .text = text } };
            },
            4 => .{ .focus = try self.readOptU64() },
            5 => .{ .hover = .{ .node_id = try self.readU64(), .is_hovering = try self.readBool() } },
            6 => blk: {
                const nid = try self.readU64();
                const name = try allocator.dupe(u8, try self.readStrBorrowed());
                errdefer allocator.free(name);
                const detail = try self.readOptStrOwned(allocator);
                break :blk .{ .custom_event = .{ .node_id = nid, .name = name, .detail_json = detail } };
            },
            7 => blk: {
                const nid = try self.readU64();
                const name = try allocator.dupe(u8, try self.readStrBorrowed());
                errdefer allocator.free(name);
                const value = try self.readOptStrOwned(allocator);
                errdefer if (value) |v| allocator.free(v);
                const event_name = try allocator.dupe(u8, try self.readStrBorrowed());
                errdefer allocator.free(event_name);
                const detail = try self.readOptStrOwned(allocator);
                break :blk .{ .attribute_mutation = .{
                    .node_id = nid,
                    .name = name,
                    .value = value,
                    .event_name = event_name,
                    .detail_json = detail,
                } };
            },
            else => error.InvalidTag,
        };
    }

    pub fn readNavigationEvent(self: *Decoder, allocator: Allocator) WireError!types.NavigationEvent {
        const tab_id = try self.readU64();
        const kind = std.enums.fromInt(types.NavigationKind, try self.readU8()) orelse return error.InvalidTag;
        const url = try self.readStrOwned(allocator);
        errdefer if (url.len > 0) allocator.free(url);
        const title = try self.readOptStrOwned(allocator);
        errdefer if (title) |t| allocator.free(t);
        const entry_index = try self.readI32();
        const entry_key = try self.readStrOwned(allocator);
        errdefer if (entry_key.len > 0) allocator.free(entry_key);
        const hint = std.enums.fromInt(types.PresentationHint, try self.readU8()) orelse return error.InvalidTag;
        return .{
            .tab_id = tab_id,
            .kind = kind,
            .url = url,
            .title = title,
            .entry_index = entry_index,
            .entry_key = entry_key,
            .presentation_hint = hint,
        };
    }

    pub fn readNavigationFailure(self: *Decoder, allocator: Allocator) WireError!types.NavigationFailure {
        const tab_id = try self.readU64();
        const url = try self.readStrOwned(allocator);
        errdefer if (url.len > 0) allocator.free(url);
        const msg = try self.readStrOwned(allocator);
        errdefer if (msg.len > 0) allocator.free(msg);
        const code = try self.readOptI32();
        const is_offline = try self.readBool();
        return .{
            .tab_id = tab_id,
            .url = url,
            .message = msg,
            .status_code = code,
            .is_offline = is_offline,
        };
    }

    pub fn readConnectionState(self: *Decoder, allocator: Allocator) WireError!types.ConnectionState {
        const tag = try self.readU8();
        return switch (tag) {
            0 => .launch,
            1 => .connecting,
            2 => .connected,
            3 => .{ .disconnected = try self.readOptStrOwned(allocator) },
            4 => .{ .@"error" = try self.readNavigationFailure(allocator) },
            else => error.InvalidTag,
        };
    }

    pub fn readDialogRequest(self: *Decoder, allocator: Allocator) WireError!types.DialogRequest {
        const id = try self.readU64();
        const tab_id = try self.readU64();
        const kind = std.enums.fromInt(types.DialogKind, try self.readU8()) orelse return error.InvalidTag;
        const msg = try self.readStrOwned(allocator);
        errdefer if (msg.len > 0) allocator.free(msg);
        const def = try self.readStrOwned(allocator);
        return .{ .id = id, .tab_id = tab_id, .kind = kind, .message = msg, .default_text = def };
    }

    pub fn readDialogResponse(self: *Decoder, allocator: Allocator) WireError!types.DialogResponse {
        const accepted = try self.readBool();
        const text = try self.readOptStrOwned(allocator);
        return .{ .accepted = accepted, .text = text };
    }

    pub fn readFontFacePayload(self: *Decoder, allocator: Allocator) WireError!types.FontFacePayload {
        const family = try self.readStrOwned(allocator);
        errdefer if (family.len > 0) allocator.free(family);
        const source_url = try self.readOptStrOwned(allocator);
        errdefer if (source_url) |u| allocator.free(u);
        const weight = try self.readU16();
        const style = std.enums.fromInt(types.FontStyle, try self.readU8()) orelse return error.InvalidTag;
        const display = std.enums.fromInt(types.FontDisplay, try self.readU8()) orelse return error.InvalidTag;
        const data = try self.readOptStrOwned(allocator);
        errdefer if (data) |d| allocator.free(d);
        const ext = try self.readOptStrOwned(allocator);
        return .{
            .family = family,
            .source_url = source_url,
            .weight = weight,
            .style = style,
            .display = display,
            .data = data,
            .file_extension = ext,
        };
    }

    pub fn readClientProfile(self: *Decoder, allocator: Allocator) WireError!types.ClientProfile {
        const dialect = try self.readStrOwned(allocator);
        errdefer if (dialect.len > 0) allocator.free(dialect);
        const media_type = try self.readStrOwned(allocator);
        errdefer if (media_type.len > 0) allocator.free(media_type);
        const params = try self.readKVListOwned(allocator);
        return .{ .dialect = dialect, .media_type = media_type, .params = params };
    }

    pub fn readDialectCapabilities(self: *Decoder, allocator: Allocator) WireError!types.DialectCapabilities {
        const dialect = try self.readStrOwned(allocator);
        errdefer if (dialect.len > 0) allocator.free(dialect);
        const elems = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, elems);
        const mods = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, mods);
        const has_probe = try self.readBool();
        return .{
            .dialect = dialect,
            .supported_elements = elems,
            .supported_modifiers = mods,
            .has_signature_probe = has_probe,
        };
    }

    pub fn readCSSEnv(self: *Decoder) WireError!types.CSSEnv {
        return .{
            .safe_area_top = try self.readF64(),
            .safe_area_bottom = try self.readF64(),
            .safe_area_leading = try self.readF64(),
            .safe_area_trailing = try self.readF64(),
            .keyboard_inset_bottom = try self.readF64(),
            .preferred_text_scale = try self.readF64(),
        };
    }

    pub fn readUserPreferences(self: *Decoder) WireError!types.UserPreferences {
        const cs = std.enums.fromInt(types.ColorScheme, try self.readU8()) orelse return error.InvalidTag;
        const rm = try self.readBool();
        const hc = try self.readBool();
        return .{ .color_scheme = cs, .reduced_motion = rm, .high_contrast = hc };
    }

    pub fn readReachability(self: *Decoder, allocator: Allocator) WireError!types.ReachabilityState {
        const conn = try self.readBool();
        const exp = try self.readBool();
        const cons = try self.readBool();
        const iface = try self.readStrOwned(allocator);
        return .{
            .is_connected = conn,
            .is_expensive = exp,
            .is_constrained = cons,
            .interface_kind = iface,
        };
    }

    pub fn readElementDefinitionSpec(self: *Decoder, allocator: Allocator) WireError!types.ElementDefinitionSpec {
        const tag_name = try self.readStrOwned(allocator);
        errdefer if (tag_name.len > 0) allocator.free(tag_name);
        const obs = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, obs);
        const form_assoc = try self.readBool();
        const schema_raw = try self.readU8();
        const schema = std.enums.fromInt(types.ControlStateSchema, schema_raw) orelse return error.InvalidTag;
        const aria_role = try self.readStrOwned(allocator);
        errdefer if (aria_role.len > 0) allocator.free(aria_role);
        const slots = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, slots);
        const ctx_mods = try self.readBool();
        const js_props = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, js_props);
        const js_methods = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, js_methods);
        const events = try self.readStrListOwned(allocator);
        return .{
            .tag_name = tag_name,
            .observed_attributes = obs,
            .form_associated = form_assoc,
            .control_state_schema = schema,
            .default_aria_role = aria_role,
            .template_slots = slots,
            .context_specific_modifiers = ctx_mods,
            .js_properties = js_props,
            .js_methods = js_methods,
            .dispatched_events = events,
        };
    }

    pub fn readDialectManifest(self: *Decoder, allocator: Allocator) WireError!types.DialectManifest {
        const magic = try self.readU32();
        if (magic != WIRE_MAGIC) return error.InvalidMagic;
        const dialect = try self.readStrOwned(allocator);
        errdefer if (dialect.len > 0) allocator.free(dialect);
        const content_type = try self.readStrOwned(allocator);
        errdefer if (content_type.len > 0) allocator.free(content_type);
        const vss_media_type = try self.readStrOwned(allocator);
        errdefer if (vss_media_type.len > 0) allocator.free(vss_media_type);

        const elem_count = try self.readU32();
        if (elem_count > MAX_LIST_ITEMS) return error.LimitExceeded;
        const elems: []types.ElementDefinitionSpec = if (elem_count == 0)
            &.{}
        else
            try allocator.alloc(types.ElementDefinitionSpec, elem_count);
        var built: usize = 0;
        errdefer {
            for (elems[0..built]) |*el| el.deinit(allocator);
            if (elem_count > 0) allocator.free(elems);
        }
        for (0..elem_count) |i| {
            elems[i] = try self.readElementDefinitionSpec(allocator);
            built = i + 1;
        }

        const modifiers = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, modifiers);
        const native_functions = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, native_functions);
        const capability_ids = try self.readStrListOwned(allocator);

        return .{
            .dialect = dialect,
            .content_type = content_type,
            .vss_media_type = vss_media_type,
            .elements = elems,
            .modifiers = modifiers,
            .native_functions = native_functions,
            .capability_ids = capability_ids,
        };
    }

    pub fn readDevToolsOptions(self: *Decoder, allocator: Allocator) WireError!types.DevToolsOptions {
        const enabled = try self.readBool();
        const host = try self.readStrOwned(allocator);
        errdefer if (host.len > 0) allocator.free(host);
        const port = try self.readU16();
        const enable_mcp = try self.readBool();
        const mcp_port = try self.readU16();
        return .{
            .enabled = enabled,
            .host = host,
            .port = port,
            .enable_mcp = enable_mcp,
            .mcp_port = mcp_port,
        };
    }

    pub fn readDevToolsInfo(self: *Decoder, allocator: Allocator) WireError!types.DevToolsInfo {
        const active = try self.readBool();
        const inspector_url = try self.readStrOwned(allocator);
        errdefer if (inspector_url.len > 0) allocator.free(inspector_url);
        const frontend_url = try self.readStrOwned(allocator);
        errdefer if (frontend_url.len > 0) allocator.free(frontend_url);
        const mcp_url = try self.readStrOwned(allocator);
        errdefer if (mcp_url.len > 0) allocator.free(mcp_url);
        const port = try self.readU16();
        return .{
            .active = active,
            .inspector_url = inspector_url,
            .frontend_url = frontend_url,
            .mcp_url = mcp_url,
            .port = port,
        };
    }
};

fn appendJsonEscaped(out: *std.ArrayList(u8), allocator: Allocator, s: []const u8) Allocator.Error!void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => {
                var hex: [6]u8 = undefined;
                const written = std.fmt.bufPrint(&hex, "\\u{x:0>4}", .{c}) catch unreachable;
                try out.appendSlice(allocator, written);
            },
            else => try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}

fn appendJsonStrList(out: *std.ArrayList(u8), allocator: Allocator, items: []const []const u8) Allocator.Error!void {
    try out.append(allocator, '[');
    for (items, 0..) |s, i| {
        if (i > 0) try out.append(allocator, ',');
        try appendJsonEscaped(out, allocator, s);
    }
    try out.append(allocator, ']');
}

/// Debug JSON serializer for `crane_wire_to_json`.
pub fn wireToJson(allocator: Allocator, kind: u32, wire_bytes: []const u8) WireError![]u8 {
    var dec = Decoder.init(wire_bytes);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    switch (kind) {
        1 => { // SubtreeNode
            var node = try dec.readSubtreeNode(allocator);
            defer node.deinit(allocator);
            var buf: [64]u8 = undefined;
            try out.appendSlice(allocator, "{\"id\":");
            try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}", .{node.id}) catch unreachable);
            try out.appendSlice(allocator, ",\"tag\":");
            try appendJsonEscaped(&out, allocator, node.tag_name);
            try out.appendSlice(allocator, ",\"children\":");
            try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}", .{node.children.len}) catch unreachable);
            try out.append(allocator, '}');
        },
        2 => { // RenderCommit
            var commit = try dec.readRenderCommit(allocator);
            defer commit.deinit(allocator);
            var buf: [64]u8 = undefined;
            try out.appendSlice(allocator, "{\"tabID\":");
            try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}", .{commit.tab_id}) catch unreachable);
            try out.appendSlice(allocator, ",\"sequence\":");
            try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}", .{commit.sequence}) catch unreachable);
            try out.appendSlice(allocator, ",\"opCount\":");
            try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}", .{commit.ops.len}) catch unreachable);
            try out.appendSlice(allocator, ",\"styleTableCount\":");
            try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}", .{commit.style_table.len}) catch unreachable);
            try out.append(allocator, '}');
        },
        5 => { // ClientProfile
            var prof = try dec.readClientProfile(allocator);
            defer prof.deinit(allocator);
            try out.appendSlice(allocator, "{\"dialect\":");
            try appendJsonEscaped(&out, allocator, prof.dialect);
            try out.appendSlice(allocator, ",\"mediaType\":");
            try appendJsonEscaped(&out, allocator, prof.media_type);
            try out.appendSlice(allocator, ",\"params\":{");
            for (prof.params, 0..) |kv, i| {
                if (i > 0) try out.append(allocator, ',');
                try appendJsonEscaped(&out, allocator, kv.key);
                try out.append(allocator, ':');
                try appendJsonEscaped(&out, allocator, kv.value);
            }
            try out.appendSlice(allocator, "}}");
        },
        6 => { // DialectManifest
            var manifest = try dec.readDialectManifest(allocator);
            defer manifest.deinit(allocator);
            try out.appendSlice(allocator, "{\"dialect\":");
            try appendJsonEscaped(&out, allocator, manifest.dialect);
            try out.appendSlice(allocator, ",\"contentType\":");
            try appendJsonEscaped(&out, allocator, manifest.content_type);
            try out.appendSlice(allocator, ",\"vssMediaType\":");
            try appendJsonEscaped(&out, allocator, manifest.vss_media_type);
            try out.appendSlice(allocator, ",\"elements\":[");
            for (manifest.elements, 0..) |*el, i| {
                if (i > 0) try out.append(allocator, ',');
                try out.appendSlice(allocator, "{\"tagName\":");
                try appendJsonEscaped(&out, allocator, el.tag_name);
                try out.appendSlice(allocator, ",\"observedAttributes\":");
                try appendJsonStrList(&out, allocator, el.observed_attributes);
                try out.appendSlice(allocator, ",\"formAssociated\":");
                try out.appendSlice(allocator, if (el.form_associated) "true" else "false");
                try out.appendSlice(allocator, ",\"controlStateSchema\":");
                try appendJsonEscaped(&out, allocator, @tagName(el.control_state_schema));
                try out.appendSlice(allocator, ",\"defaultAriaRole\":");
                try appendJsonEscaped(&out, allocator, el.default_aria_role);
                try out.appendSlice(allocator, ",\"templateSlots\":");
                try appendJsonStrList(&out, allocator, el.template_slots);
                try out.appendSlice(allocator, ",\"contextSpecificModifiers\":");
                try out.appendSlice(allocator, if (el.context_specific_modifiers) "true" else "false");
                try out.appendSlice(allocator, ",\"jsProperties\":");
                try appendJsonStrList(&out, allocator, el.js_properties);
                try out.appendSlice(allocator, ",\"jsMethods\":");
                try appendJsonStrList(&out, allocator, el.js_methods);
                try out.appendSlice(allocator, ",\"dispatchedEvents\":");
                try appendJsonStrList(&out, allocator, el.dispatched_events);
                try out.append(allocator, '}');
            }
            try out.appendSlice(allocator, "],\"modifiers\":");
            try appendJsonStrList(&out, allocator, manifest.modifiers);
            try out.appendSlice(allocator, ",\"nativeFunctions\":");
            try appendJsonStrList(&out, allocator, manifest.native_functions);
            try out.appendSlice(allocator, ",\"capabilityIds\":");
            try appendJsonStrList(&out, allocator, manifest.capability_ids);
            try out.append(allocator, '}');
        },
        else => return error.InvalidTag,
    }
    return out.toOwnedSlice(allocator);
}

test "wire round-trip SubtreeNode including UInt64.max and deep tree" {
    const allocator = std.testing.allocator;
    // Build a 1,500-deep chain iteratively
    var current = types.SubtreeNode{
        .id = std.math.maxInt(u64),
        .kind = .text,
        .text_value = try allocator.dupe(u8, "deep-leaf"),
    };
    var depth: usize = 0;
    while (depth < 1500) : (depth += 1) {
        const children = try allocator.alloc(types.SubtreeNode, 1);
        children[0] = current;
        current = .{
            .id = @as(u64, depth) + 1,
            .kind = .element,
            .tag_name = try allocator.dupe(u8, "VStack"),
            .children = children,
        };
    }
    defer current.deinit(allocator);

    var enc = Encoder.init(allocator);
    defer enc.deinit();
    try enc.writeSubtreeNode(&current);

    var dec = Decoder.init(enc.buf.items);
    var decoded = try dec.readSubtreeNode(allocator);
    defer decoded.deinit(allocator);

    var cursor: *const types.SubtreeNode = &decoded;
    var steps: usize = 0;
    while (cursor.children.len > 0) : (steps += 1) {
        cursor = &cursor.children[0];
    }
    try std.testing.expectEqual(@as(usize, 1500), steps);
    try std.testing.expectEqual(std.math.maxInt(u64), cursor.id);
    try std.testing.expectEqualStrings("deep-leaf", cursor.text_value);
}

test "wire round-trip DialectManifest, DevToolsOptions, DevToolsInfo and DialectManifest JSON" {
    const allocator = std.testing.allocator;

    var elems = [_]types.ElementDefinitionSpec{
        .{
            .tag_name = "RatingSlider",
            .observed_attributes = &.{ "value", "min", "max", "step" },
            .form_associated = true,
            .control_state_schema = .numeric,
            .default_aria_role = "slider",
            .template_slots = &.{ "thumb", "track" },
            .context_specific_modifiers = true,
            .js_properties = &.{ "value", "disabled" },
            .js_methods = &.{"reset"},
            .dispatched_events = &.{ "input", "change" },
        },
        .{
            .tag_name = "VStack",
            .observed_attributes = &.{ "spacing", "alignment" },
            .form_associated = false,
            .control_state_schema = .none,
            .default_aria_role = "group",
        },
    };
    const manifest = types.DialectManifest{
        .dialect = "swiftui",
        .content_type = "text/swiftui+vml",
        .vss_media_type = "text/swiftui+vss",
        .elements = &elems,
        .modifiers = &.{ "padding", "foregroundStyle", "glassEffect" },
        .native_functions = &.{ "shareSheet", "hapticFeedback" },
        .capability_ids = &.{ "camera", "haptics" },
    };

    var enc = Encoder.init(allocator);
    defer enc.deinit();
    try enc.writeDialectManifest(&manifest);

    // First 4 bytes must be WIRE_MAGIC (little-endian 0x46595201)
    try std.testing.expectEqual(WIRE_MAGIC, std.mem.readInt(u32, enc.buf.items[0..4], .little));

    var dec = Decoder.init(enc.buf.items);
    var decoded = try dec.readDialectManifest(allocator);
    defer decoded.deinit(allocator);

    try std.testing.expectEqualStrings("swiftui", decoded.dialect);
    try std.testing.expectEqualStrings("text/swiftui+vml", decoded.content_type);
    try std.testing.expectEqualStrings("text/swiftui+vss", decoded.vss_media_type);
    try std.testing.expectEqual(@as(usize, 2), decoded.elements.len);
    try std.testing.expectEqualStrings("RatingSlider", decoded.elements[0].tag_name);
    try std.testing.expect(decoded.elements[0].form_associated);
    try std.testing.expectEqual(types.ControlStateSchema.numeric, decoded.elements[0].control_state_schema);
    try std.testing.expectEqualStrings("slider", decoded.elements[0].default_aria_role);
    try std.testing.expectEqual(@as(usize, 2), decoded.elements[0].template_slots.len);
    try std.testing.expect(decoded.elements[0].context_specific_modifiers);
    try std.testing.expectEqual(@as(usize, 2), decoded.elements[0].js_properties.len);
    try std.testing.expectEqual(@as(usize, 1), decoded.elements[0].js_methods.len);
    try std.testing.expectEqual(@as(usize, 2), decoded.elements[0].dispatched_events.len);
    try std.testing.expectEqual(@as(usize, 3), decoded.modifiers.len);
    try std.testing.expectEqual(@as(usize, 2), decoded.native_functions.len);
    try std.testing.expectEqual(@as(usize, 2), decoded.capability_ids.len);

    // Invalid magic rejected
    var bad_buf = try allocator.dupe(u8, enc.buf.items);
    defer allocator.free(bad_buf);
    bad_buf[0] ^= 0xff;
    var bad_dec = Decoder.init(bad_buf);
    try std.testing.expectError(error.InvalidMagic, bad_dec.readDialectManifest(allocator));

    // wireToJson kind=6
    const json = try wireToJson(allocator, 6, enc.buf.items);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"dialect\":\"swiftui\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"tagName\":\"RatingSlider\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"controlStateSchema\":\"numeric\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"capabilityIds\":[\"camera\",\"haptics\"]") != null);

    // DevToolsOptions round-trip
    var opt_enc = Encoder.init(allocator);
    defer opt_enc.deinit();
    const dt_opts = types.DevToolsOptions{
        .enabled = true,
        .host = "127.0.0.1",
        .port = 9222,
        .enable_mcp = true,
        .mcp_port = 9223,
    };
    try opt_enc.writeDevToolsOptions(&dt_opts);
    var opt_dec = Decoder.init(opt_enc.buf.items);
    var decoded_opts = try opt_dec.readDevToolsOptions(allocator);
    defer decoded_opts.deinit(allocator);
    try std.testing.expect(decoded_opts.enabled);
    try std.testing.expectEqualStrings("127.0.0.1", decoded_opts.host);
    try std.testing.expectEqual(@as(u16, 9222), decoded_opts.port);
    try std.testing.expect(decoded_opts.enable_mcp);
    try std.testing.expectEqual(@as(u16, 9223), decoded_opts.mcp_port);

    // DevToolsInfo round-trip
    var info_enc = Encoder.init(allocator);
    defer info_enc.deinit();
    const dt_info = types.DevToolsInfo{
        .active = true,
        .inspector_url = "ws://127.0.0.1:9222/devtools/page/1",
        .frontend_url = "http://127.0.0.1:9222/",
        .mcp_url = "http://127.0.0.1:9223/mcp",
        .port = 9222,
    };
    try info_enc.writeDevToolsInfo(&dt_info);
    var info_dec = Decoder.init(info_enc.buf.items);
    var decoded_info = try info_dec.readDevToolsInfo(allocator);
    defer decoded_info.deinit(allocator);
    try std.testing.expect(decoded_info.active);
    try std.testing.expectEqualStrings("ws://127.0.0.1:9222/devtools/page/1", decoded_info.inspector_url);
    try std.testing.expectEqualStrings("http://127.0.0.1:9222/", decoded_info.frontend_url);
    try std.testing.expectEqualStrings("http://127.0.0.1:9223/mcp", decoded_info.mcp_url);
    try std.testing.expectEqual(@as(u16, 9222), decoded_info.port);
}

test "wire error handling for truncated DialectManifest, invalid schema tag, and DevTools payloads" {
    const allocator = std.testing.allocator;

    // Empty manifest round-trip
    {
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        const empty_m = types.DialectManifest{ .dialect = "qt" };
        try enc.writeDialectManifest(&empty_m);

        var dec = Decoder.init(enc.buf.items);
        var decoded = try dec.readDialectManifest(allocator);
        defer decoded.deinit(allocator);
        try std.testing.expectEqualStrings("qt", decoded.dialect);
        try std.testing.expectEqualStrings("", decoded.content_type);
        try std.testing.expectEqualStrings("", decoded.vss_media_type);
        try std.testing.expectEqual(@as(usize, 0), decoded.elements.len);
        try std.testing.expectEqual(@as(usize, 0), decoded.modifiers.len);
        try std.testing.expectEqual(@as(usize, 0), decoded.native_functions.len);
        try std.testing.expectEqual(@as(usize, 0), decoded.capability_ids.len);
    }

    // Invalid ControlStateSchema tag (99) inside ElementDefinitionSpec -> error.InvalidTag (zero leaks)
    {
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeU32(WIRE_MAGIC);
        try enc.writeStr("swiftui");
        try enc.writeStr("text/swiftui+vml");
        try enc.writeStr("text/swiftui+vss");
        try enc.writeU32(1); // 1 element
        try enc.writeStr("BadControl");
        try enc.writeStrList(&.{"value"});
        try enc.writeBool(true);
        try enc.writeU8(99); // invalid ControlStateSchema!
        try enc.writeStr("textbox");

        var dec = Decoder.init(enc.buf.items);
        try std.testing.expectError(error.InvalidTag, dec.readDialectManifest(allocator));
    }

    // Truncated DialectManifest -> error.UnexpectedEof (zero leaks)
    {
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeU32(WIRE_MAGIC);
        try enc.writeStr("swiftui");
        var dec = Decoder.init(enc.buf.items);
        try std.testing.expectError(error.UnexpectedEof, dec.readDialectManifest(allocator));
    }

    // Truncated DevToolsOptions / DevToolsInfo -> error.UnexpectedEof
    {
        var dec1 = Decoder.init(&[_]u8{ 1, 0, 0 });
        try std.testing.expectError(error.UnexpectedEof, dec1.readDevToolsOptions(allocator));
        var dec2 = Decoder.init(&[_]u8{1});
        try std.testing.expectError(error.UnexpectedEof, dec2.readDevToolsInfo(allocator));
    }
}
