const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");

pub const WIRE_MAGIC: u32 = 0x46595202; // "FYR\x02"
pub const MAX_TREE_NODES: usize = 500_000;
pub const MAX_COMMIT_OPS: usize = 100_000;
pub const MAX_LIST_ITEMS: usize = 500_000;
pub const MAX_STRING_BYTES: usize = 32 * 1024 * 1024;
pub const MAX_FRAME_BYTES: usize = 64 * 1024 * 1024;
/// Two ids, one string, a weight, two enums and two absent optionals.
pub const MIN_FONT_FACE_WIRE_BYTES: usize = 26;

pub const WireError = error{
    UnexpectedEof,
    InvalidMagic,
    InvalidTag,
    InvalidUtf8,
    TrailingBytes,
    LimitExceeded,
    OutOfMemory,
};

/// Aggregate decode budget shared across commit / manifest / multi-subtree decoding.
pub const DecodeBudget = struct {
    max_bytes: usize = MAX_FRAME_BYTES,
    max_nodes: usize = MAX_TREE_NODES,
    max_ops: usize = MAX_COMMIT_OPS,
    nodes_used: usize = 0,
    ops_used: usize = 0,

    pub fn consumeNode(self: *DecodeBudget) WireError!void {
        if (self.nodes_used >= self.max_nodes) return error.LimitExceeded;
        self.nodes_used += 1;
    }

    pub fn remainingNodes(self: *const DecodeBudget) usize {
        return self.max_nodes - self.nodes_used;
    }

    pub fn consumeOps(self: *DecodeBudget, count: usize) WireError!void {
        if (count > self.max_ops or self.ops_used > self.max_ops - count) {
            return error.LimitExceeded;
        }
        self.ops_used += count;
    }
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

    pub fn writeBytes(self: *Encoder, b: []const u8) Allocator.Error!void {
        try self.writeU32(@intCast(b.len));
        try self.buf.appendSlice(self.allocator, b);
    }

    pub fn writeOptStr(self: *Encoder, s: ?[]const u8) Allocator.Error!void {
        if (s) |val| {
            try self.writeU8(1);
            try self.writeStr(val);
        } else {
            try self.writeU8(0);
        }
    }

    pub fn writeOptBytes(self: *Encoder, b: ?[]const u8) Allocator.Error!void {
        if (b) |val| {
            try self.writeU8(1);
            try self.writeBytes(val);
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
            .files => |ids| try self.writeStrList(ids),
            .json => |s| try self.writeStr(s),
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
            try self.writeU8(node.prepared_modifiers);
            try self.writeU32(@intCast(node.children.len));

            var i = node.children.len;
            while (i > 0) {
                i -= 1;
                try stack.append(self.allocator, &node.children[i]);
            }
        }
    }

    pub fn writeLifecycleTemplates(self: *Encoder, templates: []const types.LifecycleTemplate) Allocator.Error!void {
        try self.writeU32(@intCast(templates.len));
        for (templates) |*template| {
            try self.writeU8(@intFromEnum(template.kind));
            try self.writeU8(@intFromEnum(template.presentation));
            try self.writeSubtreeNode(&template.node);
        }
    }

    pub fn writeRenderOp(self: *Encoder, op: *const types.RenderOp) Allocator.Error!void {
        try self.writeU8(@intFromEnum(op.*));
        switch (op.*) {
            .reset_document => |*document| {
                try self.writeStr(document.url);
                try self.writeOptStr(document.title);
                try self.writeBool(document.is_from_cache);
                try self.writeBool(document.clears_saved_templates);
                try self.writeLifecycleTemplates(document.templates);
                try self.writeSubtreeNode(&document.root);
            },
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
                try self.writeU64(c.acknowledged_edit_revision);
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
            .set_prepared_modifiers => |s| {
                try self.writeU64(s.node_id);
                try self.writeU8(s.prepared_modifiers);
            },
        }
    }

    pub fn writeRenderCommit(self: *Encoder, commit: *const types.RenderCommit) Allocator.Error!void {
        try self.writeU32(WIRE_MAGIC);
        try self.writeU64(commit.tab_id);
        try self.writeU64(commit.sequence);
        try self.writeU64(commit.timestamp_ns);
        try self.writeOptStr(commit.animation);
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
        try self.writeBool(ev.is_restored);
        try self.writeOptU64(ev.source_node_id);
    }

    pub fn writeNavigationFailure(self: *Encoder, f: *const types.NavigationFailure) Allocator.Error!void {
        try self.writeU64(f.tab_id);
        try self.writeStr(f.url);
        try self.writeStr(f.message);
        try self.writeOptI32(f.status_code);
        try self.writeBool(f.is_offline);
    }

    pub fn writeNavigationStarted(self: *Encoder, started: *const types.NavigationStarted) Allocator.Error!void {
        try self.writeU64(started.tab_id);
        try self.writeStr(started.url);
        try self.writeOptStr(started.entry_key);
        try self.writeU8(@intFromEnum(started.presentation_hint));
        try self.writeOptU64(started.source_node_id);
    }

    pub fn writeNavigationAborted(self: *Encoder, aborted: *const types.NavigationAborted) Allocator.Error!void {
        try self.writeU64(aborted.tab_id);
        try self.writeU8(@intFromEnum(aborted.reason));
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
        try self.writeStr(req.origin);
        try self.writeStr(req.message);
        try self.writeStr(req.default_text);
    }

    pub fn writeDialogResponse(self: *Encoder, resp: *const types.DialogResponse) Allocator.Error!void {
        try self.writeBool(resp.accepted);
        try self.writeOptStr(resp.text);
    }

    pub fn writeOpenURL(self: *Encoder, open: *const types.OpenURL) Allocator.Error!void {
        try self.writeU64(open.tab_id);
        try self.writeStr(open.url);
        try self.writeU8(@intFromEnum(open.target));
        try self.writeBool(open.has_user_activation);
        try self.writeOptStr(open.window_name);
        try self.writeStr(open.window_features);
    }

    pub fn writeCall(self: *Encoder, call: *const types.Call) Allocator.Error!void {
        try self.writeU64(call.id);
        try self.writeU64(call.tab_id);
        try self.writeU64(call.node_id);
        try self.writeStr(call.origin);
        try self.writeStr(call.url);
        try self.writeBool(call.has_user_activation);
        try self.writeStr(call.target);
        try self.writeStr(call.method);
        try self.writeStr(call.argument_json);
    }

    pub fn writeCallResponse(self: *Encoder, resp: *const types.CallResponse) Allocator.Error!void {
        try self.writeU8(@intFromEnum(resp.*));
        switch (resp.*) {
            .value => |json| try self.writeStr(json),
            .@"error" => |e| {
                try self.writeStr(e.name);
                try self.writeStr(e.message);
            },
            .bytes => |b| try self.writeBytes(b),
        }
    }

    pub fn writeMeasure(self: *Encoder, measure: *const types.Measure) Allocator.Error!void {
        try self.writeU64(measure.tab_id);
        try self.writeU8(@intFromEnum(measure.mode));
    }

    pub fn writeHover(self: *Encoder, hover: *const types.Hover) Allocator.Error!void {
        try self.writeU64(hover.tab_id);
        try self.writeBool(hover.is_wanted);
    }

    pub fn writeInvalidControls(self: *Encoder, invalid: *const types.InvalidControls) Allocator.Error!void {
        try self.writeU64(invalid.tab_id);
        try self.writeU32(@intCast(invalid.controls.len));
        for (invalid.controls) |control| {
            try self.writeU64(control.node_id);
            try self.writeStr(control.message);
        }
    }

    pub fn writeDismiss(self: *Encoder, dismiss: *const types.Dismiss) Allocator.Error!void {
        try self.writeU64(dismiss.tab_id);
        try self.writeU64(dismiss.node_id);
        try self.writeOptStr(dismiss.return_value);
    }

    pub fn writeActivated(self: *Encoder, activated: *const types.Activated) Allocator.Error!void {
        try self.writeU64(activated.tab_id);
        try self.writeU64(activated.node_id);
    }

    pub fn writeRefreshed(self: *Encoder, refreshed: *const types.Refreshed) Allocator.Error!void {
        try self.writeU64(refreshed.tab_id);
        try self.writeU64(refreshed.node_id);
        try self.writeBool(refreshed.has_waited);
    }

    pub fn writeBeforeUnload(self: *Encoder, can_ask: *const types.BeforeUnload) Allocator.Error!void {
        try self.writeU64(can_ask.tab_id);
        try self.writeI32(can_ask.entry_index);
    }

    pub fn writeTabDestroyed(self: *Encoder, destroyed: *const types.TabDestroyed) Allocator.Error!void {
        try self.writeU64(destroyed.tab_id);
    }

    pub fn writeFileOffer(self: *Encoder, offer: *const types.FileOffer) Allocator.Error!void {
        try self.writeU64(offer.id);
        try self.writeU64(offer.tab_id);
        try self.writeStr(offer.url);
        try self.writeStr(offer.name);
        try self.writeStr(offer.media_type);
        try self.writeOptU64(offer.size);
        try self.writeBool(offer.is_attachment);
        try self.writeBool(offer.has_user_activation);
    }

    pub fn writeFileProgress(self: *Encoder, progress: *const types.FileProgress) Allocator.Error!void {
        try self.writeU64(progress.id);
        try self.writeU64(progress.tab_id);
        try self.writeU64(progress.received);
        try self.writeU8(@intFromEnum(progress.state));
    }

    pub fn writeFileResponse(self: *Encoder, response: *const types.FileResponse) Allocator.Error!void {
        try self.writeOptStr(response.path);
    }

    pub fn writeWebFrame(self: *Encoder, frame: *const types.WebFrame) Allocator.Error!void {
        for ([_][]const u8{ frame.url, frame.policy, frame.referrer_policy }) |text| try self.writeStr(text);
    }

    pub fn writeResourceRequest(self: *Encoder, request: *const types.ResourceRequest) Allocator.Error!void {
        try self.writeU64(request.id);
        try self.writeU64(request.node_id);
        try self.writeU8(@intFromEnum(request.kind));
        try self.writeStr(request.url);
        try self.writeStr(request.accept);
        try self.writeOptU64(request.max_bytes);
        try self.writeOptStr(request.known_version);
        try self.writeBool(request.range != null);
        const range = request.range orelse return;
        try self.writeU64(range.offset);
        try self.writeOptU64(range.length);
    }

    pub fn writeResourceEvent(self: *Encoder, event: *const types.ResourceEvent) Allocator.Error!void {
        try self.writeU64(event.id);
        try self.writeU64(event.tab_id);
        try self.writeU8(@intFromEnum(event.part));
        switch (event.part) {
            .answer => |*answer| {
                try self.writeStr(answer.url);
                try self.writeU16(answer.status);
                try self.writeStr(answer.media_type);
                try self.writeOptU64(answer.size);
                try self.writeU64(answer.offset);
                try self.writeOptStr(answer.version);
                try self.writeBool(answer.can_be_kept);
            },
            .bytes => |bytes| try self.writeBytes(bytes),
            .end => {},
            .failure => |failure| try self.writeU8(@intFromEnum(failure)),
        }
    }

    pub fn writePageEvent(self: *Encoder, event: *const types.PageEvent) Allocator.Error!void {
        try self.writeStr(event.name);
        try self.writeU64(event.node_id);
        try self.writeOptU64(event.submitter);
        try self.writeOptStr(event.detail_json);
    }

    pub fn writeRouteRequest(self: *Encoder, request: *const types.RouteRequest) Allocator.Error!void {
        try self.writeU64(request.id);
        try self.writeStr(request.method);
        try self.writeStr(request.url);
        try self.writeOptStr(request.content_type);
        try self.writeBytes(request.body);
        try self.writeStr(request.accept);
        try self.writeKVList(request.headers);
        try self.writeClientProfile(&request.profile);
    }

    pub fn writeRouteResponse(self: *Encoder, response: *const types.RouteResponse) Allocator.Error!void {
        try self.writeU16(response.status);
        try self.writeOptStr(response.content_type);
        try self.writeOptStr(response.location);
        try self.writeKVList(response.headers);
        try self.writeBytes(response.body);
        try self.writeU8(@intFromEnum(response.ending));
    }

    pub fn writeRequestCancelled(self: *Encoder, cancelled: *const types.RequestCancelled) Allocator.Error!void {
        try self.writeU64(cancelled.tab_id);
        try self.writeU8(@intFromEnum(cancelled.kind));
        try self.writeU64(cancelled.id);
    }

    pub fn writeFontFacePayload(self: *Encoder, ff: *const types.FontFacePayload) Allocator.Error!void {
        try self.writeU64(ff.tab_id);
        try self.writeU64(ff.node_id);
        try self.writeStr(ff.family);
        try self.writeU16(ff.weight);
        try self.writeU8(@intFromEnum(ff.style));
        try self.writeU8(@intFromEnum(ff.display));
        try self.writeOptStr(ff.src_url);
        try self.writeOptBytes(ff.font_bytes);
    }

    pub fn writeInputEvent(self: *Encoder, ev: *const types.InputEvent) Allocator.Error!void {
        try self.writeU8(@intFromEnum(ev.*));
        switch (ev.*) {
            .activate => |id| try self.writeU64(id),
            .edit_control => |e| {
                try self.writeU64(e.node_id);
                try self.writeControlState(e.state);
                try self.writeU64(e.edit_revision);
                try self.writeBool(e.is_final);
                try self.writeBool(e.is_from_user);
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
                try self.writeBool(c.is_from_user);
            },
            .set_validity => |v| {
                try self.writeU64(v.node_id);
                try self.writeOptStr(v.message);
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
        try self.writeF64(env.safe_area_right);
        try self.writeF64(env.safe_area_bottom);
        try self.writeF64(env.safe_area_left);
        try self.writeF64(env.keyboard_height);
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
        try self.writeU8(@intFromEnum(spec.form_role));
        try self.writeStrList(spec.form_role_attributes);
        try self.writeU8(@intFromEnum(spec.control_state_schema));
        try self.writeStr(spec.value_alias);
        try self.writeStrList(spec.value_attributes);
        try self.writeStrList(spec.presence_attributes);
        try self.writeOptStr(spec.default_value);
        try self.writeBool(spec.value_is_secret);
        try self.writeBool(spec.sends_each_member);
        try self.writeStrList(spec.min_attributes);
        try self.writeStrList(spec.max_attributes);
        try self.writeStrList(spec.step_attributes);
        try self.writeOptStr(spec.default_min);
        try self.writeOptStr(spec.default_max);
        try self.writeU32(@intCast(spec.state_attributes.len));
        for (spec.state_attributes) |item| {
            try self.writeU8(@intFromEnum(item.state));
            try self.writeStr(item.name);
            try self.writeOptStr(item.value);
        }
        try self.writeStrList(spec.link_attributes);
        try self.writeU8(@intFromEnum(spec.link_opens));
        try self.writeStr(spec.selection_start_attribute);
        try self.writeStr(spec.selection_end_attribute);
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
        try self.writeStrList(manifest.attribute_references);
        try self.writeStrList(manifest.prepared_modifiers);
        try self.writeStrList(manifest.file_modifiers);
        try self.writeStrList(manifest.native_functions);
        try self.writeStrList(manifest.capability_ids);
        try self.writeKVList(manifest.validation_messages);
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
        try self.writeStr(info.bearer_token);
        try self.writeU16(info.port);
    }
};

pub const Decoder = struct {
    data: []const u8,
    pos: usize = 0,
    budget: DecodeBudget = .{},

    pub fn init(data: []const u8) Decoder {
        return .{ .data = data };
    }

    pub fn initWithBudget(data: []const u8, budget: DecodeBudget) Decoder {
        return .{ .data = data, .budget = budget };
    }

    pub fn remaining(self: *const Decoder) usize {
        return self.data.len - self.pos;
    }

    /// Fails unless the whole input has been read.
    pub fn expectEnd(self: *const Decoder) WireError!void {
        if (self.remaining() > 0) return error.TrailingBytes;
    }

    pub fn checkFrameBudget(self: *const Decoder) WireError!void {
        if (self.data.len > self.budget.max_bytes) return error.LimitExceeded;
    }

    pub fn checkListPrealloc(
        self: *const Decoder,
        count: usize,
        max_items: usize,
        min_item_wire_bytes: usize,
    ) WireError!void {
        if (count > max_items) return error.LimitExceeded;
        if (min_item_wire_bytes > 0) {
            const min_bytes = std.math.mul(usize, count, min_item_wire_bytes) catch return error.UnexpectedEof;
            if (min_bytes > self.remaining()) return error.UnexpectedEof;
        }
    }

    pub fn readU8(self: *Decoder) WireError!u8 {
        if (self.remaining() < 1) return error.UnexpectedEof;
        const v = self.data[self.pos];
        self.pos += 1;
        return v;
    }

    pub fn readBool(self: *Decoder) WireError!bool {
        return (try self.readU8()) != 0;
    }

    pub fn readU16(self: *Decoder) WireError!u16 {
        if (self.remaining() < 2) return error.UnexpectedEof;
        const v = std.mem.readInt(u16, self.data[self.pos..][0..2], .little);
        self.pos += 2;
        return v;
    }

    pub fn readU32(self: *Decoder) WireError!u32 {
        if (self.remaining() < 4) return error.UnexpectedEof;
        const v = std.mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    pub fn readI32(self: *Decoder) WireError!i32 {
        if (self.remaining() < 4) return error.UnexpectedEof;
        const v = std.mem.readInt(i32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    pub fn readU64(self: *Decoder) WireError!u64 {
        if (self.remaining() < 8) return error.UnexpectedEof;
        const v = std.mem.readInt(u64, self.data[self.pos..][0..8], .little);
        self.pos += 8;
        return v;
    }

    pub fn readF64(self: *Decoder) WireError!f64 {
        return @bitCast(try self.readU64());
    }

    /// Reads raw binary bytes (`u32 len + bytes`) without UTF-8 validation (e.g., font_bytes).
    pub fn readBytesBorrowed(self: *Decoder) WireError![]const u8 {
        const len = try self.readU32();
        if (len > MAX_STRING_BYTES) return error.LimitExceeded;
        if (len > self.remaining()) return error.UnexpectedEof;
        const s = self.data[self.pos .. self.pos + len];
        self.pos += len;
        return s;
    }

    pub fn readOptBytesOwned(self: *Decoder, allocator: Allocator) WireError!?[]const u8 {
        const present = try self.readU8();
        if (present == 0) return null;
        const b = try self.readBytesBorrowed();
        return try allocator.dupe(u8, b);
    }

    /// Reads a UTF-8 validated string (`u32 len + UTF-8 bytes`).
    pub fn readStrBorrowed(self: *Decoder) WireError![]const u8 {
        const s = try self.readBytesBorrowed();
        if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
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
        try self.checkListPrealloc(count, MAX_LIST_ITEMS, 4);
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
        try self.checkListPrealloc(count, MAX_LIST_ITEMS, 8);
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
            1 => blk: {
                const val = try allocator.dupe(u8, try self.readStrBorrowed());
                errdefer allocator.free(val);
                const sel_start = try self.readOptI32();
                const sel_end = try self.readOptI32();
                break :blk .{ .text = .{
                    .value = val,
                    .selection_start = sel_start,
                    .selection_end = sel_end,
                } };
            },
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
            8 => .{ .files = try self.readStrListOwned(allocator) },
            9 => .{ .json = try allocator.dupe(u8, try self.readStrBorrowed()) },
            else => error.InvalidTag,
        };
    }

    /// Minimum serialized wire byte size of a single SubtreeNode:
    /// u64(8) + u8(1) + str(4) + str(4) + kv(4) + cs(1) + u32(4) + opt_strlist(1) + u8(1) + u32(4) = 32 bytes.
    const MIN_SUBTREE_NODE_WIRE_BYTES: usize = 32;

    /// Iterative pre-order decoder — zero recursion, safe at 2,000+ depth,
    /// single-owner OOM-safe cleanup, and bounded by aggregate DecodeBudget.
    pub fn readSubtreeNode(self: *Decoder, allocator: Allocator) WireError!types.SubtreeNode {
        try self.checkFrameBudget();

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

        var pending_children: usize = 0;

        while (true) {
            if (stack.items.len > 0 and pending_children > 0) {
                pending_children -= 1;
            }
            try self.budget.consumeNode();

            const id = try self.readU64();
            const kind_raw = try self.readU8();
            const kind = std.enums.fromInt(types.NodeKind, kind_raw) orelse return error.InvalidTag;

            // Single owner for all decoded fields of this node — zero overlapping errdefers.
            var node = types.SubtreeNode{
                .id = id,
                .kind = kind,
            };
            errdefer node.deinit(allocator);

            node.tag_name = try self.readStrOwned(allocator);
            node.text_value = try self.readStrOwned(allocator);
            node.attributes = try self.readKVListOwned(allocator);
            node.control_state = try self.readControlState(allocator);
            node.interaction_states = try self.readU32();
            node.resolved_style_statements = try self.readOptStrListOwned(allocator);
            node.prepared_modifiers = try self.readU8();

            const child_count = try self.readU32();
            if (child_count > 0) {
                const next_pending = std.math.add(usize, pending_children, child_count) catch return error.LimitExceeded;
                try self.checkListPrealloc(next_pending, self.budget.remainingNodes(), MIN_SUBTREE_NODE_WIRE_BYTES);
                pending_children = next_pending;

                const cbuf = try allocator.alloc(types.SubtreeNode, child_count);
                errdefer allocator.free(cbuf);

                try stack.append(allocator, .{
                    .node = node,
                    .children_expected = child_count,
                    .children_buf = cbuf,
                    .children_filled = 0,
                });
                // Ownership of both `node` and `cbuf` has cleanly transferred to `stack`.
                continue;
            }

            // Leaf node completed — bubble up through any completed ancestors (infallible).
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

    pub fn readLifecycleTemplates(self: *Decoder, allocator: Allocator) WireError![]types.LifecycleTemplate {
        const count = try self.readU32();
        try self.checkListPrealloc(count, MAX_LIST_ITEMS, 2 + MIN_SUBTREE_NODE_WIRE_BYTES);
        if (count == 0) return &.{};
        const templates = try allocator.alloc(types.LifecycleTemplate, count);
        var built: usize = 0;
        errdefer {
            for (templates[0..built]) |*t| t.deinit(allocator);
            allocator.free(templates);
        }
        for (templates) |*template| {
            const kind = std.enums.fromInt(types.LifecycleKind, try self.readU8()) orelse return error.InvalidTag;
            const presentation = std.enums.fromInt(types.LifecyclePresentation, try self.readU8()) orelse return error.InvalidTag;
            template.* = .{ .kind = kind, .presentation = presentation, .node = try self.readSubtreeNode(allocator) };
            built += 1;
        }
        return templates;
    }

    fn readDocument(self: *Decoder, allocator: Allocator) WireError!types.Document {
        const url = try self.readStrOwned(allocator);
        errdefer if (url.len > 0) allocator.free(url);
        const title = try self.readOptStrOwned(allocator);
        errdefer if (title) |t| allocator.free(t);
        const is_from_cache = try self.readBool();
        const clears_saved_templates = try self.readBool();
        const templates = try self.readLifecycleTemplates(allocator);
        errdefer types.freeLifecycleTemplates(allocator, templates);
        const root = try self.readSubtreeNode(allocator);
        return .{
            .url = url,
            .title = title,
            .is_from_cache = is_from_cache,
            .clears_saved_templates = clears_saved_templates,
            .templates = templates,
            .root = root,
        };
    }

    pub fn readRenderOp(self: *Decoder, allocator: Allocator) WireError!types.RenderOp {
        const tag = try self.readU8();
        return switch (tag) {
            0 => .{ .reset_document = try self.readDocument(allocator) },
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
            6 => blk: {
                const nid = try self.readU64();
                const st = try self.readControlState(allocator);
                errdefer st.deinit(allocator);
                const ack_rev = try self.readU64();
                break :blk .{ .set_control_state = .{
                    .node_id = nid,
                    .state = st,
                    .acknowledged_edit_revision = ack_rev,
                } };
            },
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
                try self.checkListPrealloc(count, MAX_LIST_ITEMS, 4);
                const indices: []u32 = if (count == 0) &.{} else try allocator.alloc(u32, count);
                errdefer if (count > 0) allocator.free(indices);
                for (0..count) |i| indices[i] = try self.readU32();
                break :blk .{ .set_interned_styles = .{ .node_id = nid, .indices = indices } };
            },
            13 => .{ .set_prepared_modifiers = .{
                .node_id = try self.readU64(),
                .prepared_modifiers = try self.readU8(),
            } },
            else => error.InvalidTag,
        };
    }

    pub fn readRenderCommit(self: *Decoder, allocator: Allocator) WireError!types.RenderCommit {
        try self.checkFrameBudget();
        const magic = try self.readU32();
        if (magic != WIRE_MAGIC) return error.InvalidMagic;
        const tab_id = try self.readU64();
        const sequence = try self.readU64();
        const ts = try self.readU64();
        const animation = try self.readOptStrOwned(allocator);
        errdefer if (animation) |a| allocator.free(a);
        const style_table = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, style_table);
        const op_count = try self.readU32();
        try self.budget.consumeOps(op_count);
        try self.checkListPrealloc(op_count, self.budget.max_ops, 2);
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
        try self.expectEnd();
        return .{
            .tab_id = tab_id,
            .sequence = sequence,
            .timestamp_ns = ts,
            .animation = animation,
            .style_table = style_table,
            .ops = ops,
        };
    }

    pub fn readInputEvent(self: *Decoder, allocator: Allocator) WireError!types.InputEvent {
        const tag = try self.readU8();
        return switch (tag) {
            0 => .{ .activate = try self.readU64() },
            1 => blk: {
                const nid = try self.readU64();
                const st = try self.readControlState(allocator);
                errdefer st.deinit(allocator);
                break :blk .{ .edit_control = .{
                    .node_id = nid,
                    .state = st,
                    .edit_revision = try self.readU64(),
                    .is_final = try self.readBool(),
                    .is_from_user = try self.readBool(),
                } };
            },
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
                errdefer if (detail) |d| allocator.free(d);
                break :blk .{ .custom_event = .{
                    .node_id = nid,
                    .name = name,
                    .detail_json = detail,
                    .is_from_user = try self.readBool(),
                } };
            },
            7 => .{ .set_validity = .{ .node_id = try self.readU64(), .message = try self.readOptStrOwned(allocator) } },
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
        const is_restored = try self.readBool();
        const source_node_id = try self.readOptU64();
        return .{
            .tab_id = tab_id,
            .kind = kind,
            .url = url,
            .title = title,
            .entry_index = entry_index,
            .entry_key = entry_key,
            .presentation_hint = hint,
            .is_restored = is_restored,
            .source_node_id = source_node_id,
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

    pub fn readNavigationStarted(self: *Decoder, allocator: Allocator) WireError!types.NavigationStarted {
        var started = types.NavigationStarted{ .tab_id = try self.readU64(), .url = "" };
        errdefer started.deinit(allocator);
        started.url = try self.readStrOwned(allocator);
        started.entry_key = try self.readOptStrOwned(allocator);
        started.presentation_hint = std.enums.fromInt(types.PresentationHint, try self.readU8()) orelse return error.InvalidTag;
        started.source_node_id = try self.readOptU64();
        return started;
    }

    pub fn readNavigationAborted(self: *Decoder) WireError!types.NavigationAborted {
        return .{
            .tab_id = try self.readU64(),
            .reason = std.enums.fromInt(types.AbortReason, try self.readU8()) orelse return error.InvalidTag,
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
        const origin = try self.readStrOwned(allocator);
        errdefer if (origin.len > 0) allocator.free(origin);
        const msg = try self.readStrOwned(allocator);
        errdefer if (msg.len > 0) allocator.free(msg);
        const def = try self.readStrOwned(allocator);
        return .{ .id = id, .tab_id = tab_id, .kind = kind, .origin = origin, .message = msg, .default_text = def };
    }

    pub fn readDialogResponse(self: *Decoder, allocator: Allocator) WireError!types.DialogResponse {
        const accepted = try self.readBool();
        const text = try self.readOptStrOwned(allocator);
        return .{ .accepted = accepted, .text = text };
    }

    pub fn readOpenURL(self: *Decoder, allocator: Allocator) WireError!types.OpenURL {
        const tab_id = try self.readU64();
        const url = try self.readStrOwned(allocator);
        errdefer if (url.len > 0) allocator.free(url);
        const target = std.enums.fromInt(types.OpenTarget, try self.readU8()) orelse return error.InvalidTag;
        const has_user_activation = try self.readBool();
        const window_name = try self.readOptStrOwned(allocator);
        errdefer if (window_name) |name| allocator.free(name);
        return .{
            .tab_id = tab_id,
            .url = url,
            .target = target,
            .has_user_activation = has_user_activation,
            .window_name = window_name,
            .window_features = try self.readStrOwned(allocator),
        };
    }

    pub fn readCall(self: *Decoder, allocator: Allocator) WireError!types.Call {
        var call = types.Call{
            .id = try self.readU64(),
            .tab_id = try self.readU64(),
            .node_id = try self.readU64(),
            .target = "",
        };
        errdefer call.deinit(allocator);
        call.origin = try self.readStrOwned(allocator);
        call.url = try self.readStrOwned(allocator);
        call.has_user_activation = try self.readBool();
        call.target = try self.readStrOwned(allocator);
        call.method = try self.readStrOwned(allocator);
        call.argument_json = try self.readStrOwned(allocator);
        return call;
    }

    pub fn readCallResponse(self: *Decoder, allocator: Allocator) WireError!types.CallResponse {
        return switch (try self.readU8()) {
            0 => .{ .value = try self.readStrOwned(allocator) },
            1 => blk: {
                const name = try self.readStrOwned(allocator);
                errdefer allocator.free(name);
                const message = try self.readStrOwned(allocator);
                break :blk .{ .@"error" = .{ .name = name, .message = message } };
            },
            2 => .{ .bytes = try allocator.dupe(u8, try self.readBytesBorrowed()) },
            else => error.InvalidTag,
        };
    }

    pub fn readMeasure(self: *Decoder) WireError!types.Measure {
        const tab_id = try self.readU64();
        const mode = std.enums.fromInt(types.MeasureMode, try self.readU8()) orelse return error.InvalidTag;
        return .{ .tab_id = tab_id, .mode = mode };
    }

    pub fn readHover(self: *Decoder) WireError!types.Hover {
        return .{ .tab_id = try self.readU64(), .is_wanted = try self.readBool() };
    }

    pub fn readInvalidControls(self: *Decoder, allocator: Allocator) WireError!types.InvalidControls {
        const tab_id = try self.readU64();
        const count = try self.readU32();
        try self.checkListPrealloc(count, MAX_LIST_ITEMS, 12);
        var controls: std.ArrayList(types.InvalidControl) = .empty;
        errdefer {
            for (controls.items) |*control| control.deinit(allocator);
            controls.deinit(allocator);
        }
        try controls.ensureTotalCapacityPrecise(allocator, count);
        for (0..count) |_| {
            controls.appendAssumeCapacity(.{ .node_id = try self.readU64(), .message = try self.readStrOwned(allocator) });
        }
        return .{ .tab_id = tab_id, .controls = try controls.toOwnedSlice(allocator) };
    }

    pub fn readDismiss(self: *Decoder, allocator: Allocator) WireError!types.Dismiss {
        return .{ .tab_id = try self.readU64(), .node_id = try self.readU64(), .return_value = try self.readOptStrOwned(allocator) };
    }

    pub fn readActivated(self: *Decoder) WireError!types.Activated {
        return .{ .tab_id = try self.readU64(), .node_id = try self.readU64() };
    }

    pub fn readRefreshed(self: *Decoder) WireError!types.Refreshed {
        return .{ .tab_id = try self.readU64(), .node_id = try self.readU64(), .has_waited = try self.readBool() };
    }

    pub fn readBeforeUnload(self: *Decoder) WireError!types.BeforeUnload {
        return .{ .tab_id = try self.readU64(), .entry_index = try self.readI32() };
    }

    pub fn readTabDestroyed(self: *Decoder) WireError!types.TabDestroyed {
        return .{ .tab_id = try self.readU64() };
    }

    pub fn readFileOffer(self: *Decoder, allocator: Allocator) WireError!types.FileOffer {
        var offer = types.FileOffer{ .id = try self.readU64(), .tab_id = try self.readU64(), .url = "", .name = "", .media_type = "" };
        errdefer offer.deinit(allocator);
        offer.url = try self.readStrOwned(allocator);
        offer.name = try self.readStrOwned(allocator);
        offer.media_type = try self.readStrOwned(allocator);
        offer.size = try self.readOptU64();
        offer.is_attachment = try self.readBool();
        offer.has_user_activation = try self.readBool();
        return offer;
    }

    pub fn readFileProgress(self: *Decoder) WireError!types.FileProgress {
        return .{
            .id = try self.readU64(),
            .tab_id = try self.readU64(),
            .received = try self.readU64(),
            .state = std.enums.fromInt(types.FileState, try self.readU8()) orelse return error.InvalidTag,
        };
    }

    pub fn readFileResponse(self: *Decoder, allocator: Allocator) WireError!types.FileResponse {
        return .{ .path = try self.readOptStrOwned(allocator) };
    }

    pub fn readWebFrame(self: *Decoder, allocator: Allocator) WireError!types.WebFrame {
        const url = try self.readStrOwned(allocator);
        errdefer allocator.free(url);
        const policy = try self.readStrOwned(allocator);
        errdefer allocator.free(policy);
        return .{ .url = url, .policy = policy, .referrer_policy = try self.readStrOwned(allocator) };
    }

    pub fn readResourceRequest(self: *Decoder, allocator: Allocator) WireError!types.ResourceRequest {
        var request = types.ResourceRequest{
            .id = try self.readU64(),
            .node_id = try self.readU64(),
            .kind = std.enums.fromInt(types.ResourceKind, try self.readU8()) orelse return error.InvalidTag,
            .url = "",
        };
        errdefer request.deinit(allocator);
        request.url = try self.readStrOwned(allocator);
        request.accept = try self.readStrOwned(allocator);
        request.max_bytes = try self.readOptU64();
        request.known_version = try self.readOptStrOwned(allocator);
        if (try self.readBool()) request.range = .{ .offset = try self.readU64(), .length = try self.readOptU64() };
        return request;
    }

    pub fn readResourceEvent(self: *Decoder, allocator: Allocator) WireError!types.ResourceEvent {
        var event = types.ResourceEvent{ .id = try self.readU64(), .tab_id = try self.readU64(), .part = .end };
        errdefer event.deinit(allocator);
        const Part = std.meta.Tag(types.ResourceEvent.Part);
        switch (std.enums.fromInt(Part, try self.readU8()) orelse return error.InvalidTag) {
            .answer => {
                event.part = .{ .answer = .{ .url = "", .status = 0, .media_type = "" } };
                const answer = &event.part.answer;
                answer.url = try self.readStrOwned(allocator);
                answer.status = try self.readU16();
                answer.media_type = try self.readStrOwned(allocator);
                answer.size = try self.readOptU64();
                answer.offset = try self.readU64();
                answer.version = try self.readOptStrOwned(allocator);
                answer.can_be_kept = try self.readBool();
            },
            .bytes => {
                // Written into `event.part` at once, a failure would leave the tag there without the bytes.
                const bytes = try allocator.dupe(u8, try self.readBytesBorrowed());
                event.part = .{ .bytes = bytes };
            },
            .end => {},
            .failure => event.part = .{ .failure = std.enums.fromInt(types.ResourceFailure, try self.readU8()) orelse return error.InvalidTag },
        }
        return event;
    }

    pub fn readPageEvent(self: *Decoder, allocator: Allocator) WireError!types.PageEvent {
        const name = try self.readStrOwned(allocator);
        errdefer if (name.len > 0) allocator.free(name);
        return .{
            .name = name,
            .node_id = try self.readU64(),
            .submitter = try self.readOptU64(),
            .detail_json = try self.readOptStrOwned(allocator),
        };
    }

    pub fn readRouteRequest(self: *Decoder, allocator: Allocator) WireError!types.RouteRequest {
        var request = types.RouteRequest{ .id = try self.readU64(), .method = "", .url = "", .profile = .{ .dialect = "", .media_type = "" } };
        errdefer request.deinit(allocator);
        request.method = try self.readStrOwned(allocator);
        request.url = try self.readStrOwned(allocator);
        request.content_type = try self.readOptStrOwned(allocator);
        request.body = try allocator.dupe(u8, try self.readBytesBorrowed());
        request.accept = try self.readStrOwned(allocator);
        request.headers = try self.readKVListOwned(allocator);
        request.profile = try self.readClientProfile(allocator);
        return request;
    }

    pub fn readRouteResponse(self: *Decoder, allocator: Allocator) WireError!types.RouteResponse {
        var response = types.RouteResponse{ .status = try self.readU16() };
        errdefer response.deinit(allocator);
        response.content_type = try self.readOptStrOwned(allocator);
        response.location = try self.readOptStrOwned(allocator);
        response.headers = try self.readKVListOwned(allocator);
        response.body = try allocator.dupe(u8, try self.readBytesBorrowed());
        response.ending = std.enums.fromInt(types.BodyEnding, try self.readU8()) orelse return error.InvalidTag;
        return response;
    }

    pub fn readRequestCancelled(self: *Decoder) WireError!types.RequestCancelled {
        const tab_id = try self.readU64();
        const kind = std.enums.fromInt(types.RequestKind, try self.readU8()) orelse return error.InvalidTag;
        return .{ .tab_id = tab_id, .kind = kind, .id = try self.readU64() };
    }

    pub fn readFontFacePayload(self: *Decoder, allocator: Allocator) WireError!types.FontFacePayload {
        const tab_id = try self.readU64();
        const node_id = try self.readU64();
        const family = try self.readStrOwned(allocator);
        errdefer if (family.len > 0) allocator.free(family);
        const weight = try self.readU16();
        const style = std.enums.fromInt(types.FontStyle, try self.readU8()) orelse return error.InvalidTag;
        const display = std.enums.fromInt(types.FontDisplay, try self.readU8()) orelse return error.InvalidTag;
        const src_url = try self.readOptStrOwned(allocator);
        errdefer if (src_url) |u| allocator.free(u);
        const font_bytes = try self.readOptBytesOwned(allocator);
        return .{
            .tab_id = tab_id,
            .node_id = node_id,
            .family = family,
            .weight = weight,
            .style = style,
            .display = display,
            .src_url = src_url,
            .font_bytes = font_bytes,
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
            .safe_area_right = try self.readF64(),
            .safe_area_bottom = try self.readF64(),
            .safe_area_left = try self.readF64(),
            .keyboard_height = try self.readF64(),
        };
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

    fn readStateAttributes(self: *Decoder, allocator: Allocator) WireError![]const types.StateAttribute {
        const count = try self.readU32();
        // A state, a name and the byte that says whether there is a value
        try self.checkListPrealloc(count, MAX_LIST_ITEMS, 6);
        var items: std.ArrayList(types.StateAttribute) = .empty;
        errdefer {
            for (items.items) |*item| item.deinit(allocator);
            items.deinit(allocator);
        }
        try items.ensureTotalCapacityPrecise(allocator, count);
        for (0..count) |_| {
            const state = std.enums.fromInt(types.ElementState, try self.readU8()) orelse return error.InvalidTag;
            const name = try self.readStrOwned(allocator);
            errdefer if (name.len > 0) allocator.free(name);
            items.appendAssumeCapacity(.{ .state = state, .name = name, .value = try self.readOptStrOwned(allocator) });
        }
        return items.toOwnedSlice(allocator);
    }

    pub fn readElementDefinitionSpec(self: *Decoder, allocator: Allocator) WireError!types.ElementDefinitionSpec {
        const tag_name = try self.readStrOwned(allocator);
        errdefer if (tag_name.len > 0) allocator.free(tag_name);
        const obs = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, obs);
        const form_role = std.enums.fromInt(types.FormRole, try self.readU8()) orelse return error.InvalidTag;
        const form_role_attributes = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, form_role_attributes);
        const schema_raw = try self.readU8();
        const schema = std.enums.fromInt(types.ControlStateSchema, schema_raw) orelse return error.InvalidTag;
        const value_alias = try self.readStrOwned(allocator);
        errdefer if (value_alias.len > 0) allocator.free(value_alias);
        const value_attributes = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, value_attributes);
        const presence_attributes = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, presence_attributes);
        const default_value = try self.readOptStrOwned(allocator);
        errdefer if (default_value) |value| allocator.free(value);
        const value_is_secret = try self.readBool();
        const sends_each_member = try self.readBool();
        const min_attributes = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, min_attributes);
        const max_attributes = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, max_attributes);
        const step_attributes = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, step_attributes);
        const default_min = try self.readOptStrOwned(allocator);
        errdefer if (default_min) |value| allocator.free(value);
        const default_max = try self.readOptStrOwned(allocator);
        errdefer if (default_max) |value| allocator.free(value);
        const state_attributes = try self.readStateAttributes(allocator);
        errdefer types.freeStateAttributes(allocator, state_attributes);
        const link_attributes = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, link_attributes);
        const link_opens = std.enums.fromInt(types.LinkOpens, try self.readU8()) orelse return error.InvalidTag;
        const selection_start = try self.readStrOwned(allocator);
        errdefer if (selection_start.len > 0) allocator.free(selection_start);
        const selection_end = try self.readStrOwned(allocator);
        errdefer if (selection_end.len > 0) allocator.free(selection_end);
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
            .form_role = form_role,
            .form_role_attributes = form_role_attributes,
            .control_state_schema = schema,
            .value_alias = value_alias,
            .value_attributes = value_attributes,
            .presence_attributes = presence_attributes,
            .default_value = default_value,
            .value_is_secret = value_is_secret,
            .sends_each_member = sends_each_member,
            .min_attributes = min_attributes,
            .max_attributes = max_attributes,
            .step_attributes = step_attributes,
            .default_min = default_min,
            .default_max = default_max,
            .state_attributes = state_attributes,
            .link_attributes = link_attributes,
            .link_opens = link_opens,
            .selection_start_attribute = selection_start,
            .selection_end_attribute = selection_end,
            .default_aria_role = aria_role,
            .template_slots = slots,
            .context_specific_modifiers = ctx_mods,
            .js_properties = js_props,
            .js_methods = js_methods,
            .dispatched_events = events,
        };
    }

    pub fn readDialectManifest(self: *Decoder, allocator: Allocator) WireError!types.DialectManifest {
        try self.checkFrameBudget();
        const magic = try self.readU32();
        if (magic != WIRE_MAGIC) return error.InvalidMagic;
        const dialect = try self.readStrOwned(allocator);
        errdefer if (dialect.len > 0) allocator.free(dialect);
        const content_type = try self.readStrOwned(allocator);
        errdefer if (content_type.len > 0) allocator.free(content_type);
        const vss_media_type = try self.readStrOwned(allocator);
        errdefer if (vss_media_type.len > 0) allocator.free(vss_media_type);

        const elem_count = try self.readU32();
        // Minimum ElementDefinitionSpec wire size: 17 u32 list/str headers (68) + 8 u8/bools (8) = 76 bytes.
        try self.checkListPrealloc(elem_count, MAX_LIST_ITEMS, 76);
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
        const attribute_references = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, attribute_references);
        const prepared_modifiers = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, prepared_modifiers);
        const file_modifiers = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, file_modifiers);
        const native_functions = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, native_functions);
        const capability_ids = try self.readStrListOwned(allocator);
        errdefer types.freeStringSlice(allocator, capability_ids);
        const validation_messages = try self.readKVListOwned(allocator);
        errdefer types.freeKVSlice(allocator, validation_messages);

        try self.expectEnd();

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
        const bearer_token = try self.readStrOwned(allocator);
        errdefer if (bearer_token.len > 0) allocator.free(bearer_token);
        const port = try self.readU16();
        return .{
            .active = active,
            .inspector_url = inspector_url,
            .frontend_url = frontend_url,
            .mcp_url = mcp_url,
            .bearer_token = bearer_token,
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

fn appendJsonOptStr(out: *std.ArrayList(u8), allocator: Allocator, s: ?[]const u8) Allocator.Error!void {
    if (s) |value| {
        try appendJsonEscaped(out, allocator, value);
    } else {
        try out.appendSlice(allocator, "null");
    }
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
            try dec.expectEnd();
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
            try out.appendSlice(allocator, ",\"animation\":");
            try appendJsonOptStr(&out, allocator, commit.animation);
            try out.appendSlice(allocator, ",\"opCount\":");
            try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}", .{commit.ops.len}) catch unreachable);
            try out.appendSlice(allocator, ",\"styleTableCount\":");
            try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}", .{commit.style_table.len}) catch unreachable);
            try out.appendSlice(allocator, ",\"document\":");
            if (commit.ops.len > 0 and commit.ops[0] == .reset_document) {
                const document = &commit.ops[0].reset_document;
                try out.appendSlice(allocator, "{\"url\":");
                try appendJsonEscaped(&out, allocator, document.url);
                try out.appendSlice(allocator, ",\"title\":");
                try appendJsonOptStr(&out, allocator, document.title);
                try out.appendSlice(allocator, ",\"isFromCache\":");
                try out.appendSlice(allocator, if (document.is_from_cache) "true" else "false");
                try out.appendSlice(allocator, ",\"clearsSavedTemplates\":");
                try out.appendSlice(allocator, if (document.clears_saved_templates) "true" else "false");
                try out.appendSlice(allocator, ",\"templates\":[");
                for (document.templates, 0..) |template, i| {
                    if (i > 0) try out.append(allocator, ',');
                    try appendJsonEscaped(&out, allocator, @tagName(template.kind));
                }
                try out.appendSlice(allocator, "]}");
            } else {
                try out.appendSlice(allocator, "null");
            }
            try out.append(allocator, '}');
        },
        5 => { // ClientProfile
            var prof = try dec.readClientProfile(allocator);
            defer prof.deinit(allocator);
            try dec.expectEnd();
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
                try out.appendSlice(allocator, ",\"formRole\":");
                try appendJsonEscaped(&out, allocator, @tagName(el.form_role));
                try out.appendSlice(allocator, ",\"formRoleAttributes\":");
                try appendJsonStrList(&out, allocator, el.form_role_attributes);
                try out.appendSlice(allocator, ",\"controlStateSchema\":");
                try appendJsonEscaped(&out, allocator, @tagName(el.control_state_schema));
                try out.appendSlice(allocator, ",\"valueAlias\":");
                try appendJsonEscaped(&out, allocator, el.value_alias);
                try out.appendSlice(allocator, ",\"valueAttributes\":");
                try appendJsonStrList(&out, allocator, el.value_attributes);
                try out.appendSlice(allocator, ",\"presenceAttributes\":");
                try appendJsonStrList(&out, allocator, el.presence_attributes);
                try out.appendSlice(allocator, ",\"defaultValue\":");
                try appendJsonOptStr(&out, allocator, el.default_value);
                try out.appendSlice(allocator, ",\"valueIsSecret\":");
                try out.appendSlice(allocator, if (el.value_is_secret) "true" else "false");
                try out.appendSlice(allocator, ",\"sendsEachMember\":");
                try out.appendSlice(allocator, if (el.sends_each_member) "true" else "false");
                try out.appendSlice(allocator, ",\"minAttributes\":");
                try appendJsonStrList(&out, allocator, el.min_attributes);
                try out.appendSlice(allocator, ",\"maxAttributes\":");
                try appendJsonStrList(&out, allocator, el.max_attributes);
                try out.appendSlice(allocator, ",\"stepAttributes\":");
                try appendJsonStrList(&out, allocator, el.step_attributes);
                try out.appendSlice(allocator, ",\"defaultMin\":");
                try appendJsonOptStr(&out, allocator, el.default_min);
                try out.appendSlice(allocator, ",\"defaultMax\":");
                try appendJsonOptStr(&out, allocator, el.default_max);
                try out.appendSlice(allocator, ",\"stateAttributes\":[");
                for (el.state_attributes, 0..) |item, j| {
                    try out.appendSlice(allocator, if (j > 0) ",{\"state\":" else "{\"state\":");
                    try appendJsonEscaped(&out, allocator, @tagName(item.state));
                    try out.appendSlice(allocator, ",\"name\":");
                    try appendJsonEscaped(&out, allocator, item.name);
                    try out.appendSlice(allocator, ",\"value\":");
                    if (item.value) |value| try appendJsonEscaped(&out, allocator, value) else try out.appendSlice(allocator, "null");
                    try out.append(allocator, '}');
                }
                try out.appendSlice(allocator, "],\"linkAttributes\":");
                try appendJsonStrList(&out, allocator, el.link_attributes);
                try out.appendSlice(allocator, ",\"linkOpens\":");
                try appendJsonEscaped(&out, allocator, @tagName(el.link_opens));
                try out.appendSlice(allocator, ",\"selectionStartAttribute\":");
                try appendJsonEscaped(&out, allocator, el.selection_start_attribute);
                try out.appendSlice(allocator, ",\"selectionEndAttribute\":");
                try appendJsonEscaped(&out, allocator, el.selection_end_attribute);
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
            try out.appendSlice(allocator, ",\"attributeReferences\":");
            try appendJsonStrList(&out, allocator, manifest.attribute_references);
            try out.appendSlice(allocator, ",\"preparedModifiers\":");
            try appendJsonStrList(&out, allocator, manifest.prepared_modifiers);
            try out.appendSlice(allocator, ",\"fileModifiers\":");
            try appendJsonStrList(&out, allocator, manifest.file_modifiers);
            try out.appendSlice(allocator, ",\"nativeFunctions\":");
            try appendJsonStrList(&out, allocator, manifest.native_functions);
            try out.appendSlice(allocator, ",\"capabilityIds\":");
            try appendJsonStrList(&out, allocator, manifest.capability_ids);
            try out.appendSlice(allocator, ",\"validationMessages\":{");
            for (manifest.validation_messages, 0..) |text, i| {
                if (i > 0) try out.append(allocator, ',');
                try appendJsonEscaped(&out, allocator, text.key);
                try out.append(allocator, ':');
                try appendJsonEscaped(&out, allocator, text.value);
            }
            try out.appendSlice(allocator, "}}");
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
            .form_role = .control,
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

    try std.testing.expectEqualStrings("\x02RYF", enc.buf.items[0..4]);

    var dec = Decoder.init(enc.buf.items);
    var decoded = try dec.readDialectManifest(allocator);
    defer decoded.deinit(allocator);

    try std.testing.expectEqualStrings("swiftui", decoded.dialect);
    try std.testing.expectEqualStrings("text/swiftui+vml", decoded.content_type);
    try std.testing.expectEqualStrings("text/swiftui+vss", decoded.vss_media_type);
    try std.testing.expectEqual(@as(usize, 2), decoded.elements.len);
    try std.testing.expectEqualStrings("RatingSlider", decoded.elements[0].tag_name);
    try std.testing.expectEqual(types.FormRole.control, decoded.elements[0].form_role);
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
        .bearer_token = "0123456789abcdef" ** 4,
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
    try std.testing.expectEqualStrings(dt_info.bearer_token, decoded_info.bearer_token);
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
        try enc.writeU8(2);
        try enc.writeStrList(&.{});
        try enc.writeU8(99); // invalid ControlStateSchema!
        for (0..11) |_| try enc.writeStrList(&.{}); // As long as a whole definition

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

test "wire schema lock: InputEvent 0..7 + edit_revision, set_control_state ack, FontFace node_id + binary font_bytes, physical CSSEnv" {
    const allocator = std.testing.allocator;

    // 1. InputEvent tag 8 -> error.InvalidTag
    {
        var dec = Decoder.init(&[_]u8{8});
        try std.testing.expectError(error.InvalidTag, dec.readInputEvent(allocator));
    }

    // 2. InputEvent.edit_control keeps the text and its UTF-16 selection
    {
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        const ev = types.InputEvent{ .edit_control = .{
            .node_id = 42,
            .state = .{ .text = .{ .value = "hi 🔥", .selection_start = 3, .selection_end = 5 } },
            .edit_revision = 99,
            .is_final = true,
        } };
        try std.testing.expect(ev.edit_control.is_from_user);
        try enc.writeInputEvent(&ev);
        var dec = Decoder.init(enc.buf.items);
        var decoded = try dec.readInputEvent(allocator);
        defer decoded.deinit(allocator);
        try std.testing.expectEqual(@as(types.NodeID, 42), decoded.edit_control.node_id);
        try std.testing.expectEqual(@as(u64, 99), decoded.edit_control.edit_revision);
        try std.testing.expect(decoded.edit_control.is_final and decoded.edit_control.is_from_user);
        try std.testing.expectEqualStrings("hi 🔥", decoded.edit_control.state.text.value);
        try std.testing.expectEqual(@as(?i32, 3), decoded.edit_control.state.text.selection_start);
        try std.testing.expectEqual(@as(?i32, 5), decoded.edit_control.state.text.selection_end);
    }

    // 3. RenderOp.set_control_state carries acknowledged_edit_revision
    {
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        var ops = [_]types.RenderOp{.{ .set_control_state = .{
            .node_id = 42,
            .state = .{ .checked = true },
            .acknowledged_edit_revision = 777,
        } }};
        const commit = types.RenderCommit{ .tab_id = 1, .sequence = 5, .ops = &ops };
        try enc.writeRenderCommit(&commit);
        var dec = Decoder.init(enc.buf.items);
        var decoded = try dec.readRenderCommit(allocator);
        defer decoded.deinit(allocator);
        try std.testing.expectEqual(@as(u64, 777), decoded.ops[0].set_control_state.acknowledged_edit_revision);
    }

    // 4. FontFacePayload carries originating node_id + arbitrary non-UTF-8 binary font_bytes
    {
        const raw_woff2 = [_]u8{ 0x77, 0x4F, 0x46, 0x32, 0x00, 0xFF, 0xFE, 0x80, 0xC3, 0x28 };
        const ff = types.FontFacePayload{
            .node_id = 1234,
            .family = "Inter",
            .weight = 700,
            .style = .italic,
            .display = .fallback,
            .src_url = "https://cdn.example.com/inter.woff2",
            .font_bytes = &raw_woff2,
        };
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeFontFacePayload(&ff);
        var dec = Decoder.init(enc.buf.items);
        var decoded = try dec.readFontFacePayload(allocator);
        defer decoded.deinit(allocator);
        try std.testing.expectEqual(@as(types.NodeID, 1234), decoded.node_id);
        try std.testing.expectEqualStrings("Inter", decoded.family);
        try std.testing.expectEqual(@as(u16, 700), decoded.weight);
        try std.testing.expectEqual(types.FontStyle.italic, decoded.style);
        try std.testing.expectEqual(types.FontDisplay.fallback, decoded.display);
        try std.testing.expectEqualStrings("https://cdn.example.com/inter.woff2", decoded.src_url.?);
        try std.testing.expectEqualSlices(u8, &raw_woff2, decoded.font_bytes.?);
    }

    // 5. CSSEnv physical TRBL order + keyboard_height
    {
        const env = types.CSSEnv{
            .safe_area_top = 47.0,
            .safe_area_right = 12.0,
            .safe_area_bottom = 34.0,
            .safe_area_left = 16.0,
            .keyboard_height = 291.5,
        };
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeCSSEnv(&env);
        try std.testing.expectEqual(@as(usize, 40), enc.buf.items.len);
        // Verify exact wire order: top, right, bottom, left, keyboard_height
        var raw_dec = Decoder.init(enc.buf.items);
        try std.testing.expectEqual(@as(f64, 47.0), try raw_dec.readF64());
        try std.testing.expectEqual(@as(f64, 12.0), try raw_dec.readF64());
        try std.testing.expectEqual(@as(f64, 34.0), try raw_dec.readF64());
        try std.testing.expectEqual(@as(f64, 16.0), try raw_dec.readF64());
        try std.testing.expectEqual(@as(f64, 291.5), try raw_dec.readF64());

        var dec = Decoder.init(enc.buf.items);
        const decoded = try dec.readCSSEnv();
        try std.testing.expectEqual(env.safe_area_top, decoded.safe_area_top);
        try std.testing.expectEqual(env.safe_area_right, decoded.safe_area_right);
        try std.testing.expectEqual(env.safe_area_bottom, decoded.safe_area_bottom);
        try std.testing.expectEqual(env.safe_area_left, decoded.safe_area_left);
        try std.testing.expectEqual(env.keyboard_height, decoded.keyboard_height);
    }
}

test "wire security: 76GB pre-alloc bomb rejected immediately, UTF-8 validation, trailing bytes, OOM safety, and zero-alloc deep deinit" {
    const allocator = std.testing.allocator;

    // 1. 76 GB wire pre-alloc bomb: tiny 35-byte SubtreeNode claiming child_count = 500_000 (or 0xFFFFFFFF)
    {
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeU64(1); // id
        try enc.writeU8(@intFromEnum(types.NodeKind.element));
        try enc.writeStr("VStack");
        try enc.writeStr("");
        try enc.writeU32(0); // attrs
        try enc.writeU8(0); // control_state = none
        try enc.writeU32(0); // interaction_states
        try enc.writeU8(0); // resolved_style = none
        try enc.writeU8(0); // prepared_modifiers
        try enc.writeU32(500_000); // exceeds remaining node budget (499,999)!

        var dec = Decoder.init(enc.buf.items);
        try std.testing.expectError(error.LimitExceeded, dec.readSubtreeNode(allocator));

        // Within node budget (100,000 <= 499,999) but exceeds remaining wire bytes -> immediate UnexpectedEof!
        std.mem.writeInt(u32, enc.buf.items[enc.buf.items.len - 4 ..][0..4], 100_000, .little);
        var dec2 = Decoder.init(enc.buf.items);
        try std.testing.expectError(error.UnexpectedEof, dec2.readSubtreeNode(allocator));
    }

    // 2. Malicious RenderCommit claiming 100_000 ops in a 30-byte frame -> immediate UnexpectedEof
    {
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeU32(WIRE_MAGIC);
        try enc.writeU64(1); // tab_id
        try enc.writeU64(1); // sequence
        try enc.writeU32(0); // style_table len
        try enc.writeU32(100_000); // huge op_count!

        var dec = Decoder.init(enc.buf.items);
        try std.testing.expectError(error.UnexpectedEof, dec.readRenderCommit(allocator));
    }

    // 3. Invalid UTF-8 rejected on `str` fields -> error.InvalidUtf8
    {
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeU32(3);
        try enc.buf.appendSlice(allocator, &[_]u8{ 0xFF, 0xFE, 0x80 });
        var dec = Decoder.init(enc.buf.items);
        try std.testing.expectError(error.InvalidUtf8, dec.readStrBorrowed());
    }

    // 4. Exact buffer consumption on RenderCommit & DialectManifest -> trailing garbage rejected!
    {
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        const commit = types.RenderCommit{ .tab_id = 1, .sequence = 1 };
        try enc.writeRenderCommit(&commit);
        try enc.writeU8(0xAA); // trailing byte!
        var dec = Decoder.init(enc.buf.items);
        try std.testing.expectError(error.TrailingBytes, dec.readRenderCommit(allocator));
    }
    {
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        const m = types.DialectManifest{ .dialect = "swiftui" };
        try enc.writeDialectManifest(&m);
        try enc.writeU8(0xBB); // trailing byte!
        var dec = Decoder.init(enc.buf.items);
        try std.testing.expectError(error.TrailingBytes, dec.readDialectManifest(allocator));
    }

    // 5. Exhaustive FailingAllocator OOM safety sweep across readSubtreeNode (0 double-frees, 0 leaks!)
    {
        var child_attrs = [_]types.KeyValue{.{ .key = "id", .value = "btn" }};
        const child_styles = [_][]const u8{ "padding(12)", "opacity(0.9)" };
        var kids = [_]types.SubtreeNode{
            .{
                .id = 2,
                .kind = .element,
                .tag_name = "Button",
                .attributes = &child_attrs,
                .control_state = .{ .text = .{ .value = "hello", .selection_start = 0, .selection_end = 5 } },
                .resolved_style_statements = &child_styles,
            },
            .{ .id = 3, .kind = .text, .text_value = "World" },
        };
        const tree = types.SubtreeNode{
            .id = 1,
            .kind = .element,
            .tag_name = "VStack",
            .children = &kids,
        };
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeSubtreeNode(&tree);

        var fail_idx: usize = 0;
        while (true) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_idx });
            var dec = Decoder.init(enc.buf.items);
            if (dec.readSubtreeNode(fa.allocator())) |decoded| {
                var owned = decoded;
                owned.deinit(fa.allocator());
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        try std.testing.expect(fail_idx > 10);
    }

    // 6. SubtreeNode.deinit frees a 2,000-deep tree with ZERO heap allocations (even under 0-budget OOM!)
    {
        var cur = types.SubtreeNode{
            .id = 2001,
            .kind = .text,
            .text_value = try allocator.dupe(u8, "bottom"),
        };
        var d: usize = 0;
        while (d < 2000) : (d += 1) {
            const cbuf = try allocator.alloc(types.SubtreeNode, 1);
            cbuf[0] = cur;
            cur = .{
                .id = @as(u64, 2000 - d),
                .kind = .element,
                .tag_name = try allocator.dupe(u8, "Box"),
                .children = cbuf,
            };
        }
        // Pass a FailingAllocator with fail_index=0 so ANY allocation inside deinit would panic/fail!
        var zero_alloc = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
        cur.deinit(zero_alloc.allocator());
        try std.testing.expectEqual(@as(usize, 0), zero_alloc.alloc_index);
    }
}

/// Decodes `bytes` cut off after each byte, with each byte damaged, and with each allocation failing.
fn expectSafeDecoder(
    comptime T: type,
    comptime read: fn (*Decoder, Allocator) WireError!T,
    bytes: []const u8,
) !void {
    const allocator = std.testing.allocator;
    for (0..bytes.len) |len| {
        var dec = Decoder.init(bytes[0..len]);
        try std.testing.expectError(error.UnexpectedEof, read(&dec, allocator));
    }

    const damaged = try allocator.dupe(u8, bytes);
    defer allocator.free(damaged);
    for (damaged, bytes) |*byte, original| {
        for ([_]u8{ 0x00, 0x01, 0x7f, 0xff }) |wrong| {
            byte.* = wrong;
            var dec = Decoder.init(damaged);
            var value = read(&dec, allocator) catch continue;
            value.deinit(allocator);
        }
        byte.* = original;
    }

    const Check = struct {
        fn run(failing: Allocator, input: []const u8) !void {
            var dec = Decoder.init(input);
            var value = try read(&dec, failing);
            defer value.deinit(failing);
            try dec.expectEnd();
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Check.run, .{bytes});
}

test "RenderCommit carries an animation, and reset_document an address, a title and lifecycle templates" {
    const allocator = std.testing.allocator;

    // The layout of client-spec §4.2, field by field.
    var expected = Encoder.init(allocator);
    defer expected.deinit();
    try expected.buf.appendSlice(allocator, "\x02RYF");
    try expected.writeU64(7); // tab_id
    try expected.writeU64(3); // sequence
    try expected.writeU64(11); // timestamp_ns
    try expected.writeOptStr(".bouncy");
    try expected.writeStrList(&.{"padding(8)"});
    try expected.writeU32(1); // op_count
    try expected.writeU8(0); // reset_document
    try expected.writeStr("https://app.example/news");
    try expected.writeOptStr("News");
    try expected.writeBool(true); // is_from_cache
    try expected.writeBool(false); // clears_saved_templates
    try expected.writeU32(1); // template_count
    try expected.writeU8(3); // error
    try expected.writeU8(2); // replace
    const template_text = types.SubtreeNode{ .id = 5, .kind = .text, .text_value = "Offline" };
    var template_children = [_]types.SubtreeNode{template_text};
    const template_root = types.SubtreeNode{
        .id = 4,
        .kind = .element,
        .tag_name = "Text",
        .resolved_style_statements = &.{"font(.title)"},
        .children = &template_children,
    };
    try expected.writeSubtreeNode(&template_root);
    const root = types.SubtreeNode{ .id = 1, .kind = .element, .tag_name = "VStack" };
    try expected.writeSubtreeNode(&root);

    var templates = [_]types.LifecycleTemplate{
        .{ .kind = .@"error", .presentation = .replace, .node = template_root },
    };
    var ops = [_]types.RenderOp{.{ .reset_document = .{
        .url = "https://app.example/news",
        .title = "News",
        .is_from_cache = true,
        .templates = &templates,
        .root = root,
    } }};
    const commit = types.RenderCommit{
        .tab_id = 7,
        .sequence = 3,
        .timestamp_ns = 11,
        .animation = ".bouncy",
        .style_table = &.{"padding(8)"},
        .ops = &ops,
    };
    var enc = Encoder.init(allocator);
    defer enc.deinit();
    try enc.writeRenderCommit(&commit);
    try std.testing.expectEqualSlices(u8, expected.buf.items, enc.buf.items);

    var dec = Decoder.init(enc.buf.items);
    var decoded = try dec.readRenderCommit(allocator);
    defer decoded.deinit(allocator);
    try std.testing.expectEqualStrings(".bouncy", decoded.animation.?);
    const document = decoded.ops[0].reset_document;
    try std.testing.expectEqualStrings("https://app.example/news", document.url);
    try std.testing.expectEqualStrings("News", document.title.?);
    try std.testing.expect(document.is_from_cache);
    try std.testing.expect(!document.clears_saved_templates);
    try std.testing.expectEqual(@as(usize, 1), document.templates.len);
    try std.testing.expectEqual(types.LifecycleKind.@"error", document.templates[0].kind);
    try std.testing.expectEqual(types.LifecyclePresentation.replace, document.templates[0].presentation);
    try std.testing.expectEqualStrings("font(.title)", document.templates[0].node.resolved_style_statements.?[0]);
    try std.testing.expectEqualStrings("Offline", document.templates[0].node.children[0].text_value);
    try std.testing.expectEqualStrings("VStack", document.root.tag_name);

    try expectSafeDecoder(types.RenderCommit, Decoder.readRenderCommit, enc.buf.items);

    // Lifecycle templates count towards the node limit of the commit.
    var small = Decoder.initWithBudget(enc.buf.items, .{ .max_nodes = 2 });
    try std.testing.expectError(error.LimitExceeded, small.readRenderCommit(allocator));

    const json = try wireToJson(allocator, 2, enc.buf.items);
    defer allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"tabID\":7,\"sequence\":3,\"animation\":\".bouncy\",\"opCount\":1,\"styleTableCount\":1," ++
            "\"document\":{\"url\":\"https://app.example/news\",\"title\":\"News\",\"isFromCache\":true,\"clearsSavedTemplates\":false,\"templates\":[\"error\"]}}",
        json,
    );

    var empty_enc = Encoder.init(allocator);
    defer empty_enc.deinit();
    try empty_enc.writeRenderCommit(&.{ .tab_id = 1, .sequence = 2 });
    const empty_json = try wireToJson(allocator, 2, empty_enc.buf.items);
    defer allocator.free(empty_json);
    try std.testing.expectEqualStrings(
        "{\"tabID\":1,\"sequence\":2,\"animation\":null,\"opCount\":0,\"styleTableCount\":0,\"document\":null}",
        empty_json,
    );
}

test "a template count that the input cannot hold is refused before anything is allocated" {
    var enc = Encoder.init(std.testing.allocator);
    defer enc.deinit();
    try enc.writeU8(0); // reset_document
    try enc.writeStr("");
    try enc.writeOptStr(null);
    try enc.writeBool(false);
    try enc.writeBool(false);
    try enc.writeU32(400_000);
    var dec = Decoder.init(enc.buf.items);
    try std.testing.expectError(error.UnexpectedEof, dec.readRenderOp(std.testing.failing_allocator));
}

test "edit_control ends with is_final and is_from_user, and an IME composition can be canceled" {
    const allocator = std.testing.allocator;

    var enc = Encoder.init(allocator);
    defer enc.deinit();
    try enc.writeInputEvent(&.{ .edit_control = .{
        .node_id = 9,
        .state = .{ .checked = true },
        .edit_revision = 4,
        .is_final = true,
        .is_from_user = false,
    } });
    var expected = Encoder.init(allocator);
    defer expected.deinit();
    try expected.writeU8(1); // edit_control
    try expected.writeU64(9);
    try expected.writeU8(2); // checked
    try expected.writeBool(true);
    try expected.writeU64(4);
    try expected.writeBool(true);
    try expected.writeBool(false);
    try std.testing.expectEqualSlices(u8, expected.buf.items, enc.buf.items);
    try expectSafeDecoder(types.InputEvent, Decoder.readInputEvent, enc.buf.items);

    var ime_enc = Encoder.init(allocator);
    defer ime_enc.deinit();
    try ime_enc.writeInputEvent(&.{ .ime = .{ .node_id = 9, .phase = .cancel, .text = "" } });
    try std.testing.expectEqual(@as(u8, 3), ime_enc.buf.items[9]);
    var dec = Decoder.init(ime_enc.buf.items);
    var decoded = try dec.readInputEvent(allocator);
    defer decoded.deinit(allocator);
    try std.testing.expectEqual(types.IMEPhase.cancel, decoded.ime.phase);
}

test "custom_event says whether the user has caused it" {
    const allocator = std.testing.allocator;
    var enc = Encoder.init(allocator);
    defer enc.deinit();
    try enc.writeInputEvent(&.{ .custom_event = .{
        .node_id = 9,
        .name = "refresh",
        .detail_json = "{}",
        .is_from_user = true,
    } });
    var expected = Encoder.init(allocator);
    defer expected.deinit();
    try expected.writeU8(6);
    try expected.writeU64(9);
    try expected.writeStr("refresh");
    try expected.writeOptStr("{}");
    try expected.writeBool(true);
    try std.testing.expectEqualSlices(u8, expected.buf.items, enc.buf.items);

    var dec = Decoder.init(enc.buf.items);
    var decoded = try dec.readInputEvent(allocator);
    defer decoded.deinit(allocator);
    try std.testing.expect(decoded.custom_event.is_from_user);
    var cloned = try decoded.clone(allocator);
    defer cloned.deinit(allocator);
    try std.testing.expect(cloned.custom_event.is_from_user);
    try expectSafeDecoder(types.InputEvent, Decoder.readInputEvent, enc.buf.items);
}

test "DialectManifest lists the arguments that take the name of an attribute, and the modifiers to prepare for" {
    const allocator = std.testing.allocator;
    var enc = Encoder.init(allocator);
    defer enc.deinit();
    try enc.writeDialectManifest(&.{
        .dialect = "swiftui",
        .modifiers = &.{"sheet"},
        .attribute_references = &.{"sheet.isPresented"},
        .prepared_modifiers = &.{ "scaleEffect", "rotationEffect" },
        .file_modifiers = &.{"fileImporter"},
        .native_functions = &.{"deleteDraft"},
        .capability_ids = &.{"fyre.share"},
        .validation_messages = &.{ .{ .key = "badInput", .value = "\"No\" number" }, .{ .key = "valueMissing", .value = "" } },
    });
    var expected = Encoder.init(allocator);
    defer expected.deinit();
    try expected.buf.appendSlice(allocator, "\x02RYF");
    try expected.writeStr("swiftui");
    try expected.writeStr("");
    try expected.writeStr("");
    try expected.writeU32(0);
    try expected.writeStrList(&.{"sheet"});
    try expected.writeStrList(&.{"sheet.isPresented"});
    try expected.writeStrList(&.{ "scaleEffect", "rotationEffect" });
    try expected.writeStrList(&.{"fileImporter"});
    try expected.writeStrList(&.{"deleteDraft"});
    try expected.writeStrList(&.{"fyre.share"});
    try expected.writeU32(2);
    for ([_][]const u8{ "badInput", "\"No\" number", "valueMissing", "" }) |text| try expected.writeStr(text);
    try std.testing.expectEqualSlices(u8, expected.buf.items, enc.buf.items);

    var dec = Decoder.init(enc.buf.items);
    var decoded = try dec.readDialectManifest(allocator);
    defer decoded.deinit(allocator);
    var cloned = try decoded.clone(allocator);
    defer cloned.deinit(allocator);
    try std.testing.expectEqualStrings("sheet.isPresented", cloned.attribute_references[0]);
    try std.testing.expect(types.stringSliceEql(&.{ "scaleEffect", "rotationEffect" }, cloned.prepared_modifiers));
    try std.testing.expectEqualStrings("fileImporter", cloned.file_modifiers[0]);
    try std.testing.expectEqualStrings("valueMissing", cloned.validation_messages[1].key);
    try expectSafeDecoder(types.DialectManifest, Decoder.readDialectManifest, enc.buf.items);

    const json = try wireToJson(allocator, 6, enc.buf.items);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"attributeReferences\":[\"sheet.isPresented\"]," ++
        "\"preparedModifiers\":[\"scaleEffect\",\"rotationEffect\"],\"fileModifiers\":[\"fileImporter\"]") != null);
    try std.testing.expect(std.mem.endsWith(u8, json, ",\"validationMessages\":{\"badInput\":\"\\\"No\\\" number\",\"valueMissing\":\"\"}}"));
}

test "DialectManifest says where the value, the range and the states of an element are" {
    const allocator = std.testing.allocator;
    var elements = [_]types.ElementDefinitionSpec{.{
        .tag_name = "PasswordBox",
        .observed_attributes = &.{"Password"},
        .form_role = .control,
        .form_role_attributes = &.{ "Password", "Header" },
        .control_state_schema = .text,
        .value_alias = "Text",
        .value_attributes = &.{ "Password", "Text" },
        .presence_attributes = &.{"Text"},
        .default_value = "1234",
        .value_is_secret = true,
        .min_attributes = &.{ "Minimum", "min" },
        .max_attributes = &.{"Maximum"},
        .step_attributes = &.{"StepFrequency"},
        .default_min = "0",
        .default_max = "100",
        .state_attributes = &.{ .{ .state = .disabled, .name = "IsEnabled", .value = "False" }, .{ .state = .read_only, .name = "IsReadOnly" } },
        .link_attributes = &.{ "NavigateUri", "href" },
        .link_opens = .in_browser,
        .selection_start_attribute = "SelectionStart",
        .selection_end_attribute = "SelectionEnd",
        .default_aria_role = "textbox",
    }};
    var enc = Encoder.init(allocator);
    defer enc.deinit();
    try enc.writeElementDefinitionSpec(&elements[0]);
    var expected = Encoder.init(allocator);
    defer expected.deinit();
    try expected.writeStr("PasswordBox");
    try expected.writeStrList(&.{"Password"});
    try expected.writeU8(2);
    try expected.writeStrList(&.{ "Password", "Header" });
    try expected.writeU8(1);
    try expected.writeStr("Text");
    try expected.writeStrList(&.{ "Password", "Text" });
    try expected.writeStrList(&.{"Text"});
    try expected.writeOptStr("1234");
    try expected.writeBool(true);
    try expected.writeBool(false);
    try expected.writeStrList(&.{ "Minimum", "min" });
    try expected.writeStrList(&.{"Maximum"});
    try expected.writeStrList(&.{"StepFrequency"});
    try expected.writeOptStr("0");
    try expected.writeOptStr("100");
    try expected.writeU32(2);
    try expected.writeU8(0);
    try expected.writeStr("IsEnabled");
    try expected.writeOptStr("False");
    try expected.writeU8(6);
    try expected.writeStr("IsReadOnly");
    try expected.writeOptStr(null);
    try expected.writeStrList(&.{ "NavigateUri", "href" });
    try expected.writeU8(2);
    try expected.writeStr("SelectionStart");
    try expected.writeStr("SelectionEnd");
    try expected.writeStr("textbox");
    try expected.writeStrList(&.{});
    try expected.writeBool(false);
    for (0..3) |_| try expected.writeStrList(&.{});
    try std.testing.expectEqualSlices(u8, expected.buf.items, enc.buf.items);

    enc.buf.clearRetainingCapacity();
    try enc.writeDialectManifest(&.{ .dialect = "winui3", .elements = &elements });
    var dec = Decoder.init(enc.buf.items);
    var decoded = try dec.readDialectManifest(allocator);
    defer decoded.deinit(allocator);
    var cloned = try decoded.clone(allocator);
    defer cloned.deinit(allocator);
    try std.testing.expect(types.stringSliceEql(&.{ "Password", "Header" }, cloned.elements[0].form_role_attributes));
    try std.testing.expect(types.stringSliceEql(&.{ "Password", "Text" }, cloned.elements[0].value_attributes));
    try std.testing.expect(types.stringSliceEql(&.{"Text"}, cloned.elements[0].presence_attributes));
    try std.testing.expectEqualStrings("1234", cloned.elements[0].default_value.?);
    try std.testing.expect(cloned.elements[0].value_is_secret);
    try std.testing.expectEqualStrings("Text", cloned.elements[0].value_alias);
    try std.testing.expect(!cloned.elements[0].sends_each_member);
    try std.testing.expect(types.stringSliceEql(&.{ "Minimum", "min" }, cloned.elements[0].min_attributes));
    try std.testing.expect(types.stringSliceEql(&.{"Maximum"}, cloned.elements[0].max_attributes));
    try std.testing.expect(types.stringSliceEql(&.{"StepFrequency"}, cloned.elements[0].step_attributes));
    try std.testing.expectEqualStrings("0", cloned.elements[0].default_min.?);
    try std.testing.expectEqualStrings("100", cloned.elements[0].default_max.?);
    try std.testing.expectEqualDeep(elements[0].state_attributes, cloned.elements[0].state_attributes);
    try std.testing.expect(types.stringSliceEql(&.{ "NavigateUri", "href" }, cloned.elements[0].link_attributes));
    try std.testing.expectEqual(.in_browser, cloned.elements[0].link_opens);
    try std.testing.expectEqualStrings("SelectionStart", cloned.elements[0].selection_start_attribute);
    try std.testing.expectEqualStrings("SelectionEnd", cloned.elements[0].selection_end_attribute);
    try expectSafeDecoder(types.DialectManifest, Decoder.readDialectManifest, enc.buf.items);

    const json = try wireToJson(allocator, 6, enc.buf.items);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"formRoleAttributes\":[\"Password\",\"Header\"],\"controlStateSchema\":\"text\"," ++
        "\"valueAlias\":\"Text\",\"valueAttributes\":[\"Password\",\"Text\"]," ++
        "\"presenceAttributes\":[\"Text\"],\"defaultValue\":\"1234\",\"valueIsSecret\":true,\"sendsEachMember\":false," ++
        "\"minAttributes\":[\"Minimum\",\"min\"],\"maxAttributes\":[\"Maximum\"],\"stepAttributes\":[\"StepFrequency\"],\"defaultMin\":\"0\",\"defaultMax\":\"100\"," ++
        "\"stateAttributes\":[{\"state\":\"disabled\",\"name\":\"IsEnabled\",\"value\":\"False\"},{\"state\":\"read_only\",\"name\":\"IsReadOnly\",\"value\":null}]," ++
        "\"linkAttributes\":[\"NavigateUri\",\"href\"],\"linkOpens\":\"in_browser\"," ++
        "\"selectionStartAttribute\":\"SelectionStart\",\"selectionEndAttribute\":\"SelectionEnd\"") != null);
}

test "DialogRequest names the site that asks, and FontFace the tab" {
    const allocator = std.testing.allocator;
    {
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeDialogRequest(&.{
            .id = 1,
            .tab_id = 2,
            .kind = .prompt,
            .origin = "https://app.example",
            .message = "Name?",
            .default_text = "Ada",
        });
        var expected = Encoder.init(allocator);
        defer expected.deinit();
        try expected.writeU64(1);
        try expected.writeU64(2);
        try expected.writeU8(2);
        try expected.writeStr("https://app.example");
        try expected.writeStr("Name?");
        try expected.writeStr("Ada");
        try std.testing.expectEqualSlices(u8, expected.buf.items, enc.buf.items);

        var dec = Decoder.init(enc.buf.items);
        var decoded = try dec.readDialogRequest(allocator);
        defer decoded.deinit(allocator);
        try std.testing.expectEqualStrings("https://app.example", decoded.origin);
        try expectSafeDecoder(types.DialogRequest, Decoder.readDialogRequest, enc.buf.items);
    }
    {
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeFontFacePayload(&.{
            .tab_id = 6,
            .node_id = 7,
            .family = "Inter",
            .src_url = "https://app.example/inter.ttf",
            .font_bytes = "\xff\x00",
        });
        var expected = Encoder.init(allocator);
        defer expected.deinit();
        try expected.writeU64(6);
        try expected.writeU64(7);
        try expected.writeStr("Inter");
        try expected.writeU16(400);
        try expected.writeU8(0);
        try expected.writeU8(2);
        try expected.writeOptStr("https://app.example/inter.ttf");
        try expected.writeOptBytes("\xff\x00");
        try std.testing.expectEqualSlices(u8, expected.buf.items, enc.buf.items);

        var dec = Decoder.init(enc.buf.items);
        var decoded = try dec.readFontFacePayload(allocator);
        defer decoded.deinit(allocator);
        try std.testing.expectEqual(@as(types.TabID, 6), decoded.tab_id);
        try expectSafeDecoder(types.FontFacePayload, Decoder.readFontFacePayload, enc.buf.items);
    }
}

test "RequestCancelled names a dialog or a call" {
    const allocator = std.testing.allocator;
    var enc = Encoder.init(allocator);
    defer enc.deinit();
    try enc.writeRequestCancelled(&.{ .tab_id = 7, .kind = .call, .id = 0x0102 });
    const bytes = "\x07\x00\x00\x00\x00\x00\x00\x00\x01\x02\x01\x00\x00\x00\x00\x00\x00";
    try std.testing.expectEqualStrings(bytes, enc.buf.items);

    var dec = Decoder.init(bytes);
    const cancelled = try dec.readRequestCancelled();
    try dec.expectEnd();
    try std.testing.expectEqual(types.RequestCancelled{ .tab_id = 7, .kind = .call, .id = 0x0102 }, cancelled);

    var cut = Decoder.init(bytes[0 .. bytes.len - 1]);
    try std.testing.expectError(error.UnexpectedEof, cut.readRequestCancelled());
    var wrong = Decoder.init(bytes[0..8] ++ "\x02" ++ bytes[9..]);
    try std.testing.expectError(error.InvalidTag, wrong.readRequestCancelled());
}

test "InvalidControls lists what to say about each control, and Dismiss names a form" {
    const allocator = std.testing.allocator;
    var enc = Encoder.init(allocator);
    defer enc.deinit();
    const controls = [_]types.InvalidControl{ .{ .node_id = 0x0102, .message = "Fill it" }, .{ .node_id = 3, .message = "" } };
    try enc.writeInvalidControls(&.{ .tab_id = 7, .controls = &controls });
    const zeros = "\x00\x00\x00\x00\x00\x00";
    const invalid = "\x07\x00" ++ zeros ++ "\x02\x00\x00\x00" ++ "\x02\x01" ++ zeros ++ "\x07\x00\x00\x00Fill it" ++ "\x03\x00" ++ zeros ++ "\x00\x00\x00\x00";
    try std.testing.expectEqualStrings(invalid, enc.buf.items);
    var dec = Decoder.init(invalid);
    var decoded = try dec.readInvalidControls(allocator);
    defer decoded.deinit(allocator);
    try std.testing.expectEqualDeep(@as([]const types.InvalidControl, &controls), decoded.controls);
    try expectSafeDecoder(types.InvalidControls, Decoder.readInvalidControls, invalid);

    for ([_]?[]const u8{ "yes", "", null }, [_][]const u8{ "\x01\x03\x00\x00\x00yes", "\x01\x00\x00\x00\x00", "\x00" }) |value, bytes| {
        enc.buf.clearRetainingCapacity();
        try enc.writeDismiss(&.{ .tab_id = 7, .node_id = 9, .return_value = value });
        const dismiss = try std.mem.concat(allocator, u8, &.{ "\x07\x00" ++ zeros ++ "\x09\x00" ++ zeros, bytes });
        defer allocator.free(dismiss);
        try std.testing.expectEqualStrings(dismiss, enc.buf.items);
        try expectSafeDecoder(types.Dismiss, Decoder.readDismiss, dismiss);
    }
}

test "BeforeUnload names the first entry of a page, and TabDestroyed a tab" {
    const allocator = std.testing.allocator;
    var enc = Encoder.init(allocator);
    defer enc.deinit();
    const zeros = "\x00\x00\x00\x00\x00\x00";
    for ([_]i32{ 258, -1 }, [_][]const u8{ "\x07\x00" ++ zeros ++ "\x02\x01\x00\x00", "\x07\x00" ++ zeros ++ "\xFF\xFF\xFF\xFF" }) |index, bytes| {
        enc.buf.clearRetainingCapacity();
        const can_ask = types.BeforeUnload{ .tab_id = 7, .entry_index = index };
        try enc.writeBeforeUnload(&can_ask);
        try std.testing.expectEqualStrings(bytes, enc.buf.items);
        var dec = Decoder.init(bytes);
        try std.testing.expectEqual(can_ask, try dec.readBeforeUnload());
        try dec.expectEnd();
        var cut = Decoder.init(bytes[0 .. bytes.len - 1]);
        try std.testing.expectError(error.UnexpectedEof, cut.readBeforeUnload());
    }
    enc.buf.clearRetainingCapacity();
    try enc.writeTabDestroyed(&.{ .tab_id = 7 });
    try std.testing.expectEqualStrings("\x07\x00" ++ zeros, enc.buf.items);
    var dec = Decoder.init(enc.buf.items);
    try std.testing.expectEqual(types.TabDestroyed{ .tab_id = 7 }, try dec.readTabDestroyed());
}

test "Activated names a tab and an element" {
    var enc = Encoder.init(std.testing.allocator);
    defer enc.deinit();
    const activated = types.Activated{ .tab_id = 7, .node_id = 0x0102 };
    try enc.writeActivated(&activated);
    const bytes = "\x07\x00\x00\x00\x00\x00\x00\x00\x02\x01\x00\x00\x00\x00\x00\x00";
    try std.testing.expectEqualStrings(bytes, enc.buf.items);
    var dec = Decoder.init(bytes);
    try std.testing.expectEqual(activated, try dec.readActivated());
    try dec.expectEnd();
    var cut = Decoder.init(bytes[0 .. bytes.len - 1]);
    try std.testing.expectError(error.UnexpectedEof, cut.readActivated());
}

test "Refreshed says whether a script has waited" {
    var enc = Encoder.init(std.testing.allocator);
    defer enc.deinit();
    const place = "\x07\x00\x00\x00\x00\x00\x00\x00\x02\x01\x00\x00\x00\x00\x00\x00";
    for ([_]bool{ false, true }, [_][]const u8{ place ++ "\x00", place ++ "\x01" }) |has_waited, bytes| {
        enc.buf.clearRetainingCapacity();
        const refreshed = types.Refreshed{ .tab_id = 7, .node_id = 0x0102, .has_waited = has_waited };
        try enc.writeRefreshed(&refreshed);
        try std.testing.expectEqualStrings(bytes, enc.buf.items);
        var dec = Decoder.init(bytes);
        try std.testing.expectEqual(refreshed, try dec.readRefreshed());
        try dec.expectEnd();
        var cut = Decoder.init(bytes[0 .. bytes.len - 1]);
        try std.testing.expectError(error.UnexpectedEof, cut.readRefreshed());
    }
}

test "NavigationStarted says which page a tab loads, and NavigationAborted why none has come" {
    const allocator = std.testing.allocator;
    var enc = Encoder.init(allocator);
    defer enc.deinit();
    const zeros = "\x00\x00\x00\x00\x00\x00";
    const new_page = types.NavigationStarted{ .tab_id = 7, .url = "/a", .presentation_hint = .push, .source_node_id = 9 };
    const step = types.NavigationStarted{ .tab_id = 7, .url = "/a", .entry_key = "b" };
    for ([_]types.NavigationStarted{ new_page, step }, [_][]const u8{
        "\x07\x00" ++ zeros ++ "\x02\x00\x00\x00/a\x00\x01\x01\x09\x00" ++ zeros,
        "\x07\x00" ++ zeros ++ "\x02\x00\x00\x00/a\x01\x01\x00\x00\x00b\x00\x00",
    }) |started, bytes| {
        enc.buf.clearRetainingCapacity();
        try enc.writeNavigationStarted(&started);
        try std.testing.expectEqualStrings(bytes, enc.buf.items);
        var dec = Decoder.init(bytes);
        var decoded = try dec.readNavigationStarted(allocator);
        defer decoded.deinit(allocator);
        try dec.expectEnd();
        try std.testing.expectEqualDeep(started, decoded);
        try expectSafeDecoder(types.NavigationStarted, Decoder.readNavigationStarted, bytes);
    }
    var wrong_hint = Decoder.init("\x07\x00" ++ zeros ++ "\x02\x00\x00\x00/a\x00\x06\x00");
    try std.testing.expectError(error.InvalidTag, wrong_hint.readNavigationStarted(allocator));

    enc.buf.clearRetainingCapacity();
    const aborted = types.NavigationAborted{ .tab_id = 7, .reason = .other_website };
    try enc.writeNavigationAborted(&aborted);
    try std.testing.expectEqualStrings("\x07\x00" ++ zeros ++ "\x05", enc.buf.items);
    var dec = Decoder.init(enc.buf.items);
    try std.testing.expectEqual(aborted, try dec.readNavigationAborted());
    try dec.expectEnd();
    var wrong_reason = Decoder.init("\x07\x00" ++ zeros ++ "\x06");
    try std.testing.expectError(error.InvalidTag, wrong_reason.readNavigationAborted());
}

test "FileOffer says what a server sends, FileResponse where it goes, and FileProgress how much is there" {
    const allocator = std.testing.allocator;
    var enc = Encoder.init(allocator);
    defer enc.deinit();
    const zeros = "\x00\x00\x00\x00\x00\x00";
    const offer = types.FileOffer{ .id = 0x0102, .tab_id = 7, .url = "/a", .name = "b.pdf", .media_type = "c/d", .size = 9, .is_attachment = true };
    try enc.writeFileOffer(&offer);
    const bytes = "\x02\x01" ++ zeros ++ "\x07\x00" ++ zeros ++ "\x02\x00\x00\x00/a\x05\x00\x00\x00b.pdf\x03\x00\x00\x00c/d\x01\x09\x00" ++ zeros ++ "\x01\x00";
    try std.testing.expectEqualStrings(bytes, enc.buf.items);
    var dec = Decoder.init(bytes);
    var decoded = try dec.readFileOffer(allocator);
    defer decoded.deinit(allocator);
    try dec.expectEnd();
    try std.testing.expectEqualDeep(offer, decoded);
    try expectSafeDecoder(types.FileOffer, Decoder.readFileOffer, bytes);

    enc.buf.clearRetainingCapacity();
    const progress = types.FileProgress{ .id = 0x0102, .tab_id = 7, .received = 9, .state = .broken_off };
    try enc.writeFileProgress(&progress);
    const progress_bytes = "\x02\x01" ++ zeros ++ "\x07\x00" ++ zeros ++ "\x09\x00" ++ zeros ++ "\x02";
    try std.testing.expectEqualStrings(progress_bytes, enc.buf.items);
    dec = Decoder.init(progress_bytes);
    try std.testing.expectEqual(progress, try dec.readFileProgress());
    var wrong = Decoder.init(progress_bytes[0 .. progress_bytes.len - 1] ++ "\x04");
    try std.testing.expectError(error.InvalidTag, wrong.readFileProgress());

    for ([_]?[]const u8{ "/tmp/a", null }, [_][]const u8{ "\x01\x06\x00\x00\x00/tmp/a", "\x00" }) |path, response| {
        enc.buf.clearRetainingCapacity();
        try enc.writeFileResponse(&.{ .path = path });
        try std.testing.expectEqualStrings(response, enc.buf.items);
        try expectSafeDecoder(types.FileResponse, Decoder.readFileResponse, response);
    }
}

test "WebFrame says how a client shows a website inside of a page" {
    const allocator = std.testing.allocator;
    var enc = Encoder.init(allocator);
    defer enc.deinit();
    const frame = types.WebFrame{ .url = "a:", .policy = "frame-src 'self'", .referrer_policy = "origin" };
    const bytes = "\x02\x00\x00\x00a:\x10\x00\x00\x00frame-src 'self'\x06\x00\x00\x00origin";
    try enc.writeWebFrame(&frame);
    try std.testing.expectEqualStrings(bytes, enc.buf.items);
    var dec = Decoder.init(bytes);
    var decoded = try dec.readWebFrame(allocator);
    defer decoded.deinit(allocator);
    try dec.expectEnd();
    try std.testing.expectEqualDeep(frame, decoded);
    try expectSafeDecoder(types.WebFrame, Decoder.readWebFrame, bytes);
}

test "ResourceRequest says which file a page shows, and ResourceEvent what comes of it" {
    const allocator = std.testing.allocator;
    var enc = Encoder.init(allocator);
    defer enc.deinit();
    const zeros = "\x00\x00\x00\x00\x00\x00";
    const image = types.ResourceRequest{ .id = 0x0102, .node_id = 7, .kind = .image, .url = "/a" };
    const part = types.ResourceRequest{ .id = 0x0102, .kind = .video, .url = "/a", .accept = "b/c", .max_bytes = 9, .known_version = "d", .range = .{ .offset = 5, .length = 6 } };
    const rest = types.ResourceRequest{ .id = 0x0102, .kind = .part, .url = "/a", .range = .{ .offset = 5 } };
    const no_id = "\x02\x01" ++ zeros ++ "\x00\x00" ++ zeros;
    for ([_]types.ResourceRequest{ image, part, rest }, [_][]const u8{
        "\x02\x01" ++ zeros ++ "\x07\x00" ++ zeros ++ "\x00\x02\x00\x00\x00/a\x00\x00\x00\x00\x00\x00\x00",
        no_id ++ "\x03\x02\x00\x00\x00/a\x03\x00\x00\x00b/c\x01\x09\x00" ++ zeros ++ "\x01\x01\x00\x00\x00d\x01\x05\x00" ++ zeros ++ "\x01\x06\x00" ++ zeros,
        no_id ++ "\x04\x02\x00\x00\x00/a\x00\x00\x00\x00\x00\x00\x01\x05\x00" ++ zeros ++ "\x00",
    }) |request, bytes| {
        enc.buf.clearRetainingCapacity();
        try enc.writeResourceRequest(&request);
        try std.testing.expectEqualStrings(bytes, enc.buf.items);
        var dec = Decoder.init(bytes);
        var decoded = try dec.readResourceRequest(allocator);
        defer decoded.deinit(allocator);
        try dec.expectEnd();
        try std.testing.expectEqualDeep(request, decoded);
        var copy = try decoded.clone(allocator);
        defer copy.deinit(allocator);
        try std.testing.expectEqualDeep(request, copy);
        try expectSafeDecoder(types.ResourceRequest, Decoder.readResourceRequest, bytes);
    }
    var wrong_kind = Decoder.init(no_id ++ "\x05\x02\x00\x00\x00/a\x00\x00\x00\x00\x00\x00\x00");
    try std.testing.expectError(error.InvalidTag, wrong_kind.readResourceRequest(allocator));

    const event_start = "\x02\x01" ++ zeros ++ "\x07\x00" ++ zeros;
    const answer = types.ResourceAnswer{ .url = "/b", .status = 206, .media_type = "c/d", .size = 9, .offset = 5, .version = "e", .can_be_kept = false };
    for ([_]types.ResourceEvent.Part{ .{ .answer = answer }, .{ .bytes = "\xFF\x00" }, .end, .{ .failure = .too_large } }, [_][]const u8{
        "\x00\x02\x00\x00\x00/b\xCE\x00\x03\x00\x00\x00c/d\x01\x09\x00" ++ zeros ++ "\x05\x00" ++ zeros ++ "\x01\x01\x00\x00\x00e\x00",
        "\x01\x02\x00\x00\x00\xFF\x00",
        "\x02",
        "\x03\x02",
    }) |event_part, rest_bytes| {
        const event = types.ResourceEvent{ .id = 0x0102, .tab_id = 7, .part = event_part };
        const bytes = try std.mem.concat(allocator, u8, &.{ event_start, rest_bytes });
        defer allocator.free(bytes);
        enc.buf.clearRetainingCapacity();
        try enc.writeResourceEvent(&event);
        try std.testing.expectEqualStrings(bytes, enc.buf.items);
        var dec = Decoder.init(bytes);
        var decoded = try dec.readResourceEvent(allocator);
        defer decoded.deinit(allocator);
        try dec.expectEnd();
        try std.testing.expectEqualDeep(event, decoded);
        try expectSafeDecoder(types.ResourceEvent, Decoder.readResourceEvent, bytes);
    }
    for ([_][]const u8{ event_start ++ "\x04", event_start ++ "\x03\x04" }) |wrong| {
        var dec = Decoder.init(wrong);
        try std.testing.expectError(error.InvalidTag, dec.readResourceEvent(allocator));
    }
}

test "a route of a test gets a whole request, and a script of a test the events of a page" {
    const allocator = std.testing.allocator;
    var enc = Encoder.init(allocator);
    defer enc.deinit();
    var params = [_]types.KeyValue{.{ .key = "tz", .value = "UTC" }};
    // The body can have any encoding.
    var headers = [_]types.KeyValue{.{ .key = "Range", .value = "bytes=5-" }};
    const request = types.RouteRequest{ .id = 5, .method = "POST", .url = "/send", .content_type = "text/plain", .body = "a=\xE9", .accept = "text/swiftui+vml", .headers = &headers, .profile = .{ .params = &params } };
    try enc.writeRouteRequest(&request);
    var dec = Decoder.init(enc.buf.items);
    var asked = try dec.readRouteRequest(allocator);
    defer asked.deinit(allocator);
    try dec.expectEnd();
    try std.testing.expectEqualDeep(request, asked);
    try expectSafeDecoder(types.RouteRequest, Decoder.readRouteRequest, enc.buf.items);

    enc.buf.clearRetainingCapacity();
    const response = types.RouteResponse{ .status = 303, .content_type = "text/html", .location = "/thanks", .headers = &headers, .body = "\xFF", .ending = .broken };
    try std.testing.expectEqualStrings("bytes=5-", response.header("range").?);
    try enc.writeRouteResponse(&response);
    dec = Decoder.init(enc.buf.items);
    var answered = try dec.readRouteResponse(allocator);
    defer answered.deinit(allocator);
    try dec.expectEnd();
    try std.testing.expectEqualDeep(response, answered);
    try expectSafeDecoder(types.RouteResponse, Decoder.readRouteResponse, enc.buf.items);

    enc.buf.clearRetainingCapacity();
    const event = types.PageEvent{ .name = "submit", .node_id = 3, .submitter = 9, .detail_json = "{}" };
    try enc.writePageEvent(&event);
    dec = Decoder.init(enc.buf.items);
    var heard = try dec.readPageEvent(allocator);
    defer heard.deinit(allocator);
    try dec.expectEnd();
    try std.testing.expectEqualDeep(event, heard);
    try expectSafeDecoder(types.PageEvent, Decoder.readPageEvent, enc.buf.items);
}

test "Hover names a tab and says whether it needs the pointer" {
    var enc = Encoder.init(std.testing.allocator);
    defer enc.deinit();
    try enc.writeHover(&.{ .tab_id = 7, .is_wanted = true });
    const bytes = "\x07\x00\x00\x00\x00\x00\x00\x00\x01";
    try std.testing.expectEqualStrings(bytes, enc.buf.items);

    var dec = Decoder.init(bytes);
    try std.testing.expectEqual(types.Hover{ .tab_id = 7, .is_wanted = true }, try dec.readHover());
    try dec.expectEnd();
    var cut = Decoder.init(bytes[0 .. bytes.len - 1]);
    try std.testing.expectError(error.UnexpectedEof, cut.readHover());
}

test "a node has one byte for the modifiers to prepare for, and set_prepared_modifiers changes it" {
    const allocator = std.testing.allocator;
    var enc = Encoder.init(allocator);
    defer enc.deinit();
    try enc.writeSubtreeNode(&.{ .id = 4, .kind = .text, .prepared_modifiers = 2 });
    const node = "\x04\x00\x00\x00\x00\x00\x00\x00\x02" ++ "\x00\x00\x00\x00" ** 3 ++ "\x00" ++ "\x00" ** 4 ++ "\x00" ++ "\x02" ++ "\x00" ** 4;
    try std.testing.expectEqualSlices(u8, node, enc.buf.items);
    var dec = Decoder.init(node);
    const decoded = try dec.readSubtreeNode(allocator);
    try dec.expectEnd();
    try std.testing.expectEqual(@as(u8, 2), decoded.prepared_modifiers);

    enc.buf.clearRetainingCapacity();
    const op = types.RenderOp{ .set_prepared_modifiers = .{ .node_id = 4, .prepared_modifiers = 3 } };
    try enc.writeRenderOp(&op);
    const bytes = "\x0d\x04\x00\x00\x00\x00\x00\x00\x00\x03";
    try std.testing.expectEqualSlices(u8, bytes, enc.buf.items);
    var op_dec = Decoder.init(bytes);
    try std.testing.expectEqual(op, try op_dec.readRenderOp(allocator));
    try op_dec.expectEnd();
}

test "OpenURL, Call, CallResponse and Measure" {
    const allocator = std.testing.allocator;
    {
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeOpenURL(&.{
            .tab_id = 1,
            .url = "https://other.example/",
            .target = .new_window,
            .has_user_activation = true,
            .window_name = "print",
            .window_features = "width=400,height=600",
        });
        var expected = Encoder.init(allocator);
        defer expected.deinit();
        try expected.writeU64(1);
        try expected.writeStr("https://other.example/");
        const target_at = expected.buf.items.len;
        try expected.writeU8(1);
        try expected.writeBool(true);
        try expected.writeOptStr("print");
        try expected.writeStr("width=400,height=600");
        try std.testing.expectEqualSlices(u8, expected.buf.items, enc.buf.items);

        var dec = Decoder.init(enc.buf.items);
        var decoded = try dec.readOpenURL(allocator);
        defer decoded.deinit(allocator);
        try std.testing.expectEqualStrings("https://other.example/", decoded.url);
        try std.testing.expectEqual(types.OpenTarget.new_window, decoded.target);
        try std.testing.expect(decoded.has_user_activation);
        try std.testing.expectEqualStrings("print", decoded.window_name.?);
        try std.testing.expectEqualStrings("width=400,height=600", decoded.window_features);
        try expectSafeDecoder(types.OpenURL, Decoder.readOpenURL, enc.buf.items);

        enc.buf.items[target_at] = 2;
        var bad = Decoder.init(enc.buf.items);
        try std.testing.expectError(error.InvalidTag, bad.readOpenURL(allocator));
    }
    {
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeCall(&.{
            .id = 1,
            .tab_id = 2,
            .node_id = 3,
            .origin = "https://app.example",
            .url = "https://app.example/news",
            .has_user_activation = true,
            .target = "fyre.clipboard",
            .method = "write",
            .argument_json = "{\"text\":\"hi\"}",
        });
        var expected = Encoder.init(allocator);
        defer expected.deinit();
        try expected.writeU64(1);
        try expected.writeU64(2);
        try expected.writeU64(3);
        try expected.writeStr("https://app.example");
        try expected.writeStr("https://app.example/news");
        try expected.writeBool(true);
        try expected.writeStr("fyre.clipboard");
        try expected.writeStr("write");
        try expected.writeStr("{\"text\":\"hi\"}");
        try std.testing.expectEqualSlices(u8, expected.buf.items, enc.buf.items);

        var dec = Decoder.init(enc.buf.items);
        var decoded = try dec.readCall(allocator);
        defer decoded.deinit(allocator);
        try std.testing.expectEqual(@as(types.NodeID, 3), decoded.node_id);
        try std.testing.expectEqualStrings("fyre.clipboard", decoded.target);
        try std.testing.expectEqualStrings("write", decoded.method);
        try std.testing.expectEqualStrings("{\"text\":\"hi\"}", decoded.argument_json);
        try expectSafeDecoder(types.Call, Decoder.readCall, enc.buf.items);
    }
    {
        const responses = [_]types.CallResponse{
            .{ .value = "{\"ok\":true}" },
            .{ .@"error" = .{ .name = "NotAllowedError", .message = "No tap" } },
            .{ .bytes = "\xff\x00\x80" },
        };
        const expected = [_][]const u8{
            "\x00\x0b\x00\x00\x00{\"ok\":true}",
            "\x01\x0f\x00\x00\x00NotAllowedError\x06\x00\x00\x00No tap",
            "\x02\x03\x00\x00\x00\xff\x00\x80",
        };
        for (&responses, expected) |*response, bytes| {
            var enc = Encoder.init(allocator);
            defer enc.deinit();
            try enc.writeCallResponse(response);
            try std.testing.expectEqualSlices(u8, bytes, enc.buf.items);

            var dec = Decoder.init(bytes);
            var decoded = try dec.readCallResponse(allocator);
            defer decoded.deinit(allocator);
            try std.testing.expectEqualDeep(response.*, decoded);
            try expectSafeDecoder(types.CallResponse, Decoder.readCallResponse, bytes);
        }
        var bad = Decoder.init(&.{3});
        try std.testing.expectError(error.InvalidTag, bad.readCallResponse(allocator));
    }
    {
        var enc = Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeMeasure(&.{ .tab_id = 5, .mode = .until_stopped });
        try std.testing.expectEqualSlices(u8, "\x05\x00\x00\x00\x00\x00\x00\x00\x02", enc.buf.items);
        var dec = Decoder.init(enc.buf.items);
        try std.testing.expectEqual(types.Measure{ .tab_id = 5, .mode = .until_stopped }, try dec.readMeasure());
        enc.buf.items[8] = 3;
        var bad = Decoder.init(enc.buf.items);
        try std.testing.expectError(error.InvalidTag, bad.readMeasure());
    }
}
