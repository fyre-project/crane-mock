const std = @import("std");
const Allocator = std.mem.Allocator;
const lock = @import("lock.zig");
const types = @import("types.zig");
const wire = @import("wire.zig");
const profile_mod = @import("profile.zig");
const vml_parser = @import("vml_parser.zig");
const vml_serializer = @import("vml_serializer.zig");
const geometry = @import("geometry.zig");
const vss_parser = @import("vss_parser.zig");
const addresses = @import("addresses.zig");
const vss_engine = @import("vss_engine.zig");
const vml_custom_elements = @import("vml_custom_elements.zig");
const ElementRegistry = vml_custom_elements.DialectCustomElementRegistry;
const Clock = @import("dates.zig").Clock;
const mock_host = @import("mock_host.zig");
const clock = @import("clock.zig");
const page_scripts = @import("page_scripts.zig");
const files = @import("files.zig");
const web_frames = @import("web_frames.zig");
const resources = @import("resources.zig");
const saved_tabs = @import("saved_tabs.zig");

pub const CBytes = mock_host.CBytes;
pub const COwnedBytes = mock_host.COwnedBytes;

pub const Status = enum(c_int) {
    ok = 0,
    invalid_argument = 1,
    no_such_tab = 2,
    out_of_memory = 3,
    parse_failed = 4,
    navigation_failed = 5,
    shutdown = 6,
    internal = 7,
};

pub const MockHostOptions = extern struct {
    struct_size: u32,
    mode: u32,
    dialect: CBytes,
    on_event: ?mock_host.CEventFn,
    event_ctx: ?*anyopaque,
};

fn ownedFromSlice(slice: []u8) COwnedBytes {
    if (slice.len == 0) return .{ .ptr = null, .len = 0 };
    return .{ .ptr = slice.ptr, .len = slice.len };
}

fn mapHostError(err: mock_host.HostError) Status {
    return switch (err) {
        error.HostShutdown => .shutdown,
        error.NoSuchTab => .no_such_tab,
        error.InvalidArgument => .invalid_argument,
        error.ParseFailed => .parse_failed,
        error.NavigationFailed => .navigation_failed,
        error.OutOfMemory => .out_of_memory,
    };
}

fn mapWireError(err: wire.WireError) Status {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.UnexpectedEof,
        error.InvalidMagic,
        error.InvalidTag,
        error.LimitExceeded,
        error.InvalidUtf8,
        error.TrailingBytes,
        => .parse_failed,
    };
}

// ============================================================================
// Memory & Version
// ============================================================================

pub export fn crane_alloc_bytes(len: usize) callconv(.c) COwnedBytes {
    if (len == 0) return .{ .ptr = null, .len = 0 };
    const buf = lock.global_allocator.alloc(u8, len) catch return .{ .ptr = null, .len = 0 };
    return .{ .ptr = buf.ptr, .len = buf.len };
}

pub export fn crane_bytes_free(bytes: COwnedBytes) callconv(.c) void {
    if (bytes.ptr) |p| {
        if (bytes.len > 0) {
            lock.global_allocator.free(p[0..bytes.len]);
        }
    }
}

// ============================================================================
// Stateless VML 2.0, VSS 1.0, RFC 9110 Accept & Wire Helpers
// ============================================================================

/// Reads the manifest that a client passes along. Without one, no element has a value.
fn readManifest(manifest_wire: CBytes) error{ InvalidArgument, OutOfMemory }!?ElementRegistry {
    const slice = manifest_wire.toSlice() orelse return error.InvalidArgument;
    if (slice.len == 0) return null;
    var dec = wire.Decoder.init(slice);
    var manifest = dec.readDialectManifest(lock.global_allocator) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidArgument,
    };
    defer manifest.deinit(lock.global_allocator);
    return try ElementRegistry.fromManifest(lock.global_allocator, &manifest);
}

pub export fn crane_vml_parse(
    vml: CBytes,
    manifest_wire: CBytes,
    io_next_node_id: ?*types.NodeID,
    extract_envelope: bool,
    out_wire: ?*COwnedBytes,
    out_err: ?*COwnedBytes,
) callconv(.c) Status {
    return crane_vml_parse_ex(vml, manifest_wire, io_next_node_id, extract_envelope, out_wire, out_err, null, null);
}

pub export fn crane_vml_parse_ex(
    vml: CBytes,
    manifest_wire: CBytes,
    io_next_node_id: ?*types.NodeID,
    extract_envelope: bool,
    out_wire: ?*COwnedBytes,
    out_err: ?*COwnedBytes,
    out_err_line: ?*u32,
    out_err_col: ?*u32,
) callconv(.c) Status {
    if (out_wire) |ow| ow.* = .{ .ptr = null, .len = 0 };
    if (out_err) |oe| oe.* = .{ .ptr = null, .len = 0 };
    if (out_err_line) |ol| ol.* = 0;
    if (out_err_col) |oc| oc.* = 0;
    const out_ptr = out_wire orelse return .invalid_argument;
    const vml_slice = vml.toSlice() orelse return .invalid_argument;

    const alloc = lock.global_allocator;
    var registry = readManifest(manifest_wire) catch |err| return mapHostError(err);
    defer if (registry) |*r| r.deinit(alloc);
    const elements: ?*const ElementRegistry = if (registry) |*r| r else null;
    var next_id: types.NodeID = if (io_next_node_id) |p| p.* else 1;
    var loc: vml_parser.ParseLocation = .{};
    // There is no user here, and so no time zone.
    const time = Clock{ .now = clock.wall() };

    if (extract_envelope) {
        var env = vml_parser.parseEnvelopeEx(alloc, vml_slice, elements, time, &next_id, &loc) catch |err| {
            if (out_err_line) |ol| ol.* = loc.line;
            if (out_err_col) |oc| oc.* = loc.col;
            return handleVmlParseError(alloc, err, loc, out_err);
        };
        defer env.deinit(alloc);
        const encoded = vml_parser.encodeEnvelopeResult(alloc, &env) catch return .out_of_memory;
        if (io_next_node_id) |p| p.* = next_id;
        out_ptr.* = ownedFromSlice(encoded);
        return .ok;
    } else {
        var root = vml_parser.parseRawEx(alloc, vml_slice, elements, time, &next_id, &loc) catch |err| {
            if (out_err_line) |ol| ol.* = loc.line;
            if (out_err_col) |oc| oc.* = loc.col;
            return handleVmlParseError(alloc, err, loc, out_err);
        };
        defer root.deinit(alloc);
        var enc = wire.Encoder.init(alloc);
        defer enc.deinit();
        enc.writeSubtreeNode(&root) catch return .out_of_memory;
        const encoded = enc.toOwnedSlice() catch return .out_of_memory;
        if (io_next_node_id) |p| p.* = next_id;
        out_ptr.* = ownedFromSlice(encoded);
        return .ok;
    }
}

fn handleVmlParseError(
    alloc: Allocator,
    err: vml_parser.ParseError,
    loc: vml_parser.ParseLocation,
    out_err: ?*COwnedBytes,
) Status {
    if (err == error.OutOfMemory) return .out_of_memory;
    if (out_err) |oe| {
        const msg: []const u8 = switch (err) {
            error.EmptyDocument => "Empty VML document",
            error.MalformedVML => "Malformed VML document",
            error.SecurityViolation => "VML security violation: DTD/ENTITY declarations are forbidden",
            error.DuplicateNodeID => "Duplicate node ID in VML document",
            error.DepthLimitExceeded => "VML nesting depth limit exceeded",
            error.NodeLimitExceeded => "VML node count limit exceeded",
            error.OutOfMemory => "Out of memory",
        };
        if (std.fmt.allocPrint(alloc, "{d}:{d}: {s}", .{ loc.line, loc.col, msg })) |formatted| {
            oe.* = ownedFromSlice(formatted);
        } else |_| {}
    }
    return .parse_failed;
}

pub export fn crane_vml_serialize(
    node_wire: CBytes,
    out_vml: ?*COwnedBytes,
) callconv(.c) Status {
    if (out_vml) |ov| ov.* = .{ .ptr = null, .len = 0 };
    const out_ptr = out_vml orelse return .invalid_argument;
    const wire_slice = node_wire.toSlice() orelse return .invalid_argument;

    const alloc = lock.global_allocator;
    var dec = wire.Decoder.init(wire_slice);
    var node = dec.readSubtreeNode(alloc) catch |err| return mapWireError(err);
    defer node.deinit(alloc);

    const serialized = vml_serializer.serialize(alloc, &node) catch return .out_of_memory;
    out_ptr.* = ownedFromSlice(serialized);
    return .ok;
}

pub export fn crane_vss_strip_comments(
    css: CBytes,
    out_clean: ?*COwnedBytes,
) callconv(.c) Status {
    if (out_clean) |oc| oc.* = .{ .ptr = null, .len = 0 };
    const out_ptr = out_clean orelse return .invalid_argument;
    const css_slice = css.toSlice() orelse return .invalid_argument;

    const cleaned = vss_parser.stripBomAndComments(lock.global_allocator, css_slice) catch return .out_of_memory;
    out_ptr.* = ownedFromSlice(cleaned);
    return .ok;
}

pub export fn crane_resolve_url(
    address: CBytes,
    base: CBytes,
    out_wire: ?*COwnedBytes,
) callconv(.c) Status {
    if (out_wire) |ow| ow.* = .{ .ptr = null, .len = 0 };
    const out_ptr = out_wire orelse return .invalid_argument;
    const address_slice = address.toSlice() orelse return .invalid_argument;
    const base_slice = base.toSlice() orelse return .invalid_argument;

    const alloc = lock.global_allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const url = (addresses.resolve(arena.allocator(), address_slice, base_slice) catch return .out_of_memory) orelse
        return .parse_failed;

    var enc = wire.Encoder.init(alloc);
    defer enc.deinit();
    writeAddress(&enc, arena.allocator(), url) catch return .out_of_memory;
    out_ptr.* = ownedFromSlice(enc.toOwnedSlice() catch return .out_of_memory);
    return .ok;
}

fn writeAddress(enc: *wire.Encoder, arena: Allocator, url: addresses.Url) Allocator.Error!void {
    try enc.writeStr(try url.write(arena));
    try enc.writeStr(url.scheme);
    try enc.writeStr(url.host orelse "");
    try enc.writeOptI32(if (url.port) |port| port else null);
    try enc.writeBool(url.credentials.len > 0);
}

pub export fn crane_vss_resolve_url(
    raw_url: CBytes,
    base_url: CBytes,
    out_resolved: ?*COwnedBytes,
) callconv(.c) Status {
    return crane_vss_resolve_url_ex(raw_url, base_url, false, out_resolved);
}

pub export fn crane_vss_resolve_url_ex(
    raw_url: CBytes,
    base_url: CBytes,
    allow_data_scheme: bool,
    out_resolved: ?*COwnedBytes,
) callconv(.c) Status {
    if (out_resolved) |orv| orv.* = .{ .ptr = null, .len = 0 };
    const out_ptr = out_resolved orelse return .invalid_argument;
    const raw_slice = raw_url.toSlice() orelse return .invalid_argument;
    const base_slice = base_url.toSlice() orelse return .invalid_argument;

    const base_opt: ?[]const u8 = if (base_slice.len > 0) base_slice else null;
    const maybe_url = addresses.resolveAllowed(
        lock.global_allocator,
        raw_slice,
        base_opt,
        allow_data_scheme,
    ) catch return .out_of_memory;
    if (maybe_url) |resolved| {
        out_ptr.* = ownedFromSlice(resolved);
        return .ok;
    }
    return .invalid_argument;
}

pub export fn crane_vss_parse(
    css: CBytes,
    base_url: CBytes,
    out_wire: ?*COwnedBytes,
) callconv(.c) Status {
    if (out_wire) |ow| ow.* = .{ .ptr = null, .len = 0 };
    const out_ptr = out_wire orelse return .invalid_argument;
    const css_slice = css.toSlice() orelse return .invalid_argument;
    const base_slice = base_url.toSlice() orelse return .invalid_argument;

    const alloc = lock.global_allocator;
    const base_opt: ?[]const u8 = if (base_slice.len > 0) base_slice else null;
    var sheet = vss_parser.parseStylesheet(alloc, css_slice, base_opt) catch return .out_of_memory;
    defer sheet.deinit();

    const encoded = vss_parser.encodeParsedStylesheet(alloc, &sheet) catch return .out_of_memory;
    out_ptr.* = ownedFromSlice(encoded);
    return .ok;
}

pub export fn crane_vss_parse_inline_style(
    style_text: CBytes,
    out_wire: ?*COwnedBytes,
) callconv(.c) Status {
    if (out_wire) |ow| ow.* = .{ .ptr = null, .len = 0 };
    const out_ptr = out_wire orelse return .invalid_argument;
    const style_slice = style_text.toSlice() orelse return .invalid_argument;

    const alloc = lock.global_allocator;
    var parsed = vss_parser.parseInlineStyle(alloc, style_slice) catch return .out_of_memory;
    defer parsed.deinit(alloc);

    const encoded = vss_parser.encodeInlineStyleResult(alloc, &parsed) catch return .out_of_memory;
    out_ptr.* = ownedFromSlice(encoded);
    return .ok;
}

const CProbeAdapterCtx = struct {
    probe_fn: mock_host.CSupportsProbeFn,
    probe_ctx: ?*anyopaque,

    fn invoke(ctx: ?*anyopaque, stmt: []const u8) bool {
        const self: *const CProbeAdapterCtx = @ptrCast(@alignCast(ctx orelse return false));
        return self.probe_fn(self.probe_ctx, CBytes.fromSlice(stmt));
    }
};

pub export fn crane_vss_resolve(
    request_wire: CBytes,
    manifest_wire: CBytes,
    probe_fn: ?mock_host.CSupportsProbeFn,
    probe_ctx: ?*anyopaque,
    out_wire: ?*COwnedBytes,
) callconv(.c) Status {
    if (out_wire) |ow| ow.* = .{ .ptr = null, .len = 0 };
    const out_ptr = out_wire orelse return .invalid_argument;
    const req_slice = request_wire.toSlice() orelse return .invalid_argument;

    const alloc = lock.global_allocator;
    var req = vss_engine.decodeResolveRequest(alloc, req_slice) catch |err| return mapWireError(err);
    defer req.deinit(alloc);

    var registry = readManifest(manifest_wire) catch |err| return mapHostError(err);
    defer if (registry) |*r| r.deinit(alloc);

    var adapter_ctx: CProbeAdapterCtx = undefined;
    var zig_probe_fn: ?vss_engine.ProbeFn = null;
    var zig_probe_ctx: ?*anyopaque = null;
    if (probe_fn) |pf| {
        adapter_ctx = .{ .probe_fn = pf, .probe_ctx = probe_ctx };
        zig_probe_fn = CProbeAdapterCtx.invoke;
        zig_probe_ctx = @ptrCast(&adapter_ctx);
    }

    var res = vss_engine.resolveDocumentWithOptions(
        alloc,
        &req.root,
        req.stylesheets,
        &req.registry,
        req.inline_blocks,
        &req.env,
        &req.capabilities,
        zig_probe_fn,
        zig_probe_ctx,
        .{ .elements = if (registry) |*r| r else null },
    ) catch return .out_of_memory;
    defer res.deinit(alloc);

    const encoded = vss_engine.encodeResolveResult(alloc, &res) catch return .out_of_memory;
    out_ptr.* = ownedFromSlice(encoded);
    return .ok;
}

pub export fn crane_accept_parse(
    header: CBytes,
    dialect_filter: CBytes,
    out_profile_wire: ?*COwnedBytes,
) callconv(.c) Status {
    return crane_accept_parse_detailed(header, dialect_filter, out_profile_wire, null);
}

pub export fn crane_accept_parse_detailed(
    header: CBytes,
    dialect_filter: CBytes,
    out_profile_wire: ?*COwnedBytes,
    out_quality: ?*f64,
) callconv(.c) Status {
    if (out_profile_wire) |op| op.* = .{ .ptr = null, .len = 0 };
    if (out_quality) |oq| oq.* = 0.0;
    const out_ptr = out_profile_wire orelse return .invalid_argument;
    const hdr_slice = header.toSlice() orelse return .invalid_argument;
    const filter_slice = dialect_filter.toSlice() orelse return .invalid_argument;

    const alloc = lock.global_allocator;
    var maybe_parsed = profile_mod.parseAcceptHeaderDetailed(alloc, hdr_slice, filter_slice) catch return .out_of_memory;
    if (maybe_parsed) |*parsed| {
        defer parsed.deinit(alloc);
        var enc = wire.Encoder.init(alloc);
        defer enc.deinit();
        enc.writeClientProfile(&parsed.profile) catch return .out_of_memory;
        const encoded = enc.toOwnedSlice() catch return .out_of_memory;
        out_ptr.* = ownedFromSlice(encoded);
        if (out_quality) |oq| oq.* = parsed.quality;
        return .ok;
    }
    return .parse_failed;
}

pub export fn crane_accept_format(
    profile_wire: CBytes,
    out_header: ?*COwnedBytes,
) callconv(.c) Status {
    if (out_header) |oh| oh.* = .{ .ptr = null, .len = 0 };
    const out_ptr = out_header orelse return .invalid_argument;
    const wire_slice = profile_wire.toSlice() orelse return .invalid_argument;

    const alloc = lock.global_allocator;
    var dec = wire.Decoder.init(wire_slice);
    var prof = dec.readClientProfile(alloc) catch |err| return mapWireError(err);
    defer prof.deinit(alloc);

    const formatted = profile_mod.formatAcceptHeader(alloc, &prof) catch return .out_of_memory;
    out_ptr.* = ownedFromSlice(formatted);
    return .ok;
}

pub export fn crane_wire_to_json(
    kind: u32,
    wire_bytes: CBytes,
    out_json: ?*COwnedBytes,
) callconv(.c) Status {
    if (out_json) |oj| oj.* = .{ .ptr = null, .len = 0 };
    const out_ptr = out_json orelse return .invalid_argument;
    const slice = wire_bytes.toSlice() orelse return .invalid_argument;

    const alloc = lock.global_allocator;
    switch (kind) {
        1, 2, 5, 6 => {
            const json = wire.wireToJson(alloc, kind, slice) catch |err| return mapWireError(err);
            out_ptr.* = ownedFromSlice(json);
            return .ok;
        },
        3 => {
            var dec = wire.Decoder.init(slice);
            var ev = dec.readInputEvent(alloc) catch |err| return mapWireError(err);
            defer ev.deinit(alloc);
            dec.expectEnd() catch |err| return mapWireError(err);
            const json = formatInputEventJson(alloc, &ev) catch return .out_of_memory;
            out_ptr.* = ownedFromSlice(json);
            return .ok;
        },
        4 => {
            var dec = wire.Decoder.init(slice);
            var nav = dec.readNavigationEvent(alloc) catch |err| return mapWireError(err);
            defer nav.deinit(alloc);
            dec.expectEnd() catch |err| return mapWireError(err);
            const json = formatNavEventJson(alloc, &nav) catch return .out_of_memory;
            out_ptr.* = ownedFromSlice(json);
            return .ok;
        },
        else => return .invalid_argument,
    }
}

fn appendJsonStr(out: *std.ArrayList(u8), alloc: Allocator, s: []const u8) Allocator.Error!void {
    try out.append(alloc, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => {
                var hex: [6]u8 = undefined;
                const w = std.fmt.bufPrint(&hex, "\\u{x:0>4}", .{c}) catch unreachable;
                try out.appendSlice(alloc, w);
            },
            else => try out.append(alloc, c),
        }
    }
    try out.append(alloc, '"');
}

fn formatInputEventJson(alloc: Allocator, ev: *const types.InputEvent) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var num_buf: [64]u8 = undefined;
    try out.appendSlice(alloc, "{\"kind\":");
    try appendJsonStr(&out, alloc, @tagName(ev.*));
    switch (ev.*) {
        .activate => |id| {
            try out.appendSlice(alloc, ",\"nodeID\":");
            try out.appendSlice(alloc, std.fmt.bufPrint(&num_buf, "{d}", .{id}) catch unreachable);
        },
        .edit_control => |e| {
            try out.appendSlice(alloc, ",\"nodeID\":");
            try out.appendSlice(alloc, std.fmt.bufPrint(&num_buf, "{d}", .{e.node_id}) catch unreachable);
            try out.appendSlice(alloc, ",\"editRevision\":");
            try out.appendSlice(alloc, std.fmt.bufPrint(&num_buf, "{d}", .{e.edit_revision}) catch unreachable);
            try out.appendSlice(alloc, ",\"isFinal\":");
            try out.appendSlice(alloc, if (e.is_final) "true" else "false");
            try out.appendSlice(alloc, ",\"isFromUser\":");
            try out.appendSlice(alloc, if (e.is_from_user) "true" else "false");
        },
        .key => |k| {
            try out.appendSlice(alloc, ",\"key\":");
            try appendJsonStr(&out, alloc, k.key);
            try out.appendSlice(alloc, ",\"isDown\":");
            try out.appendSlice(alloc, if (k.is_down) "true" else "false");
        },
        .ime => |i| {
            try out.appendSlice(alloc, ",\"nodeID\":");
            try out.appendSlice(alloc, std.fmt.bufPrint(&num_buf, "{d}", .{i.node_id}) catch unreachable);
            try out.appendSlice(alloc, ",\"phase\":");
            try appendJsonStr(&out, alloc, @tagName(i.phase));
            try out.appendSlice(alloc, ",\"text\":");
            try appendJsonStr(&out, alloc, i.text);
        },
        .focus => |id_opt| {
            try out.appendSlice(alloc, ",\"nodeID\":");
            if (id_opt) |id| {
                try out.appendSlice(alloc, std.fmt.bufPrint(&num_buf, "{d}", .{id}) catch unreachable);
            } else {
                try out.appendSlice(alloc, "null");
            }
        },
        .hover => |h| {
            try out.appendSlice(alloc, ",\"nodeID\":");
            try out.appendSlice(alloc, std.fmt.bufPrint(&num_buf, "{d}", .{h.node_id}) catch unreachable);
            try out.appendSlice(alloc, ",\"isHovering\":");
            try out.appendSlice(alloc, if (h.is_hovering) "true" else "false");
        },
        .custom_event => |c| {
            try out.appendSlice(alloc, ",\"nodeID\":");
            try out.appendSlice(alloc, std.fmt.bufPrint(&num_buf, "{d}", .{c.node_id}) catch unreachable);
            try out.appendSlice(alloc, ",\"name\":");
            try appendJsonStr(&out, alloc, c.name);
            try out.appendSlice(alloc, ",\"isFromUser\":");
            try out.appendSlice(alloc, if (c.is_from_user) "true" else "false");
        },
        .set_validity => |v| {
            try out.appendSlice(alloc, ",\"nodeID\":");
            try out.appendSlice(alloc, std.fmt.bufPrint(&num_buf, "{d}", .{v.node_id}) catch unreachable);
            try out.appendSlice(alloc, ",\"message\":");
            if (v.message) |message| try appendJsonStr(&out, alloc, message) else try out.appendSlice(alloc, "null");
        },
    }
    try out.append(alloc, '}');
    return out.toOwnedSlice(alloc);
}

fn formatNavEventJson(alloc: Allocator, nav: *const types.NavigationEvent) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var num_buf: [64]u8 = undefined;
    try out.appendSlice(alloc, "{\"tabID\":");
    try out.appendSlice(alloc, std.fmt.bufPrint(&num_buf, "{d}", .{nav.tab_id}) catch unreachable);
    try out.appendSlice(alloc, ",\"kind\":");
    try appendJsonStr(&out, alloc, @tagName(nav.kind));
    try out.appendSlice(alloc, ",\"url\":");
    try appendJsonStr(&out, alloc, nav.url);
    try out.appendSlice(alloc, ",\"title\":");
    if (nav.title) |t| {
        try appendJsonStr(&out, alloc, t);
    } else {
        try out.appendSlice(alloc, "null");
    }
    try out.appendSlice(alloc, ",\"entryIndex\":");
    try out.appendSlice(alloc, std.fmt.bufPrint(&num_buf, "{d}", .{nav.entry_index}) catch unreachable);
    try out.appendSlice(alloc, ",\"entryKey\":");
    try appendJsonStr(&out, alloc, nav.entry_key);
    try out.appendSlice(alloc, ",\"presentationHint\":");
    try appendJsonStr(&out, alloc, @tagName(nav.presentation_hint));
    try out.appendSlice(alloc, if (nav.is_restored) ",\"isRestored\":true" else ",\"isRestored\":false");
    try out.appendSlice(alloc, ",\"sourceNodeID\":");
    try out.appendSlice(alloc, if (nav.source_node_id) |id| std.fmt.bufPrint(&num_buf, "{d}", .{id}) catch unreachable else "null");
    try out.append(alloc, '}');
    return out.toOwnedSlice(alloc);
}

// ============================================================================
// Thread-Safe GeometrySnapshot C ABI
// ============================================================================

pub export fn crane_geometry_create() callconv(.c) ?*geometry.GeometrySnapshot {
    return geometry.GeometrySnapshot.create(lock.global_allocator) catch null;
}

pub export fn crane_geometry_destroy(g: ?*geometry.GeometrySnapshot) callconv(.c) void {
    const ptr = g orelse return;
    ptr.release();
}

pub export fn crane_geometry_reset(g: ?*geometry.GeometrySnapshot) callconv(.c) void {
    const ptr = g orelse return;
    ptr.reset();
}

pub export fn crane_geometry_update_node(
    g: ?*geometry.GeometrySnapshot,
    node_id: types.NodeID,
    frame: types.Rect,
    is_rendered: bool,
    z_order: i64,
    has_scroll: bool,
    scroll: types.ScrollMetrics,
    has_rendered_text: bool,
    rendered_text: CBytes,
) callconv(.c) void {
    const ptr = g orelse return;
    const scroll_opt: ?types.ScrollMetrics = if (has_scroll) scroll else null;
    const text_opt: ?[]const u8 = if (has_rendered_text) (rendered_text.toSlice() orelse return) else null;
    ptr.updateNode(node_id, frame, is_rendered, z_order, scroll_opt, text_opt) catch {};
}

pub export fn crane_geometry_update_scroll(
    g: ?*geometry.GeometrySnapshot,
    node_id: types.NodeID,
    metrics: types.ScrollMetrics,
    is_from_user: bool,
) callconv(.c) void {
    const ptr = g orelse return;
    ptr.updateScroll(node_id, metrics, is_from_user) catch {};
}

pub export fn crane_geometry_update_first_row(
    g: ?*geometry.GeometrySnapshot,
    scroll_view: types.NodeID,
    row: types.NodeID,
) callconv(.c) void {
    const ptr = g orelse return;
    ptr.updateFirstRow(scroll_view, if (row == 0) null else row);
}

pub export fn crane_geometry_remove_node(
    g: ?*geometry.GeometrySnapshot,
    node_id: types.NodeID,
) callconv(.c) void {
    const ptr = g orelse return;
    ptr.removeNode(node_id);
}

pub export fn crane_geometry_update_viewport(
    g: ?*geometry.GeometrySnapshot,
    viewport: types.ViewportMetrics,
) callconv(.c) void {
    const ptr = g orelse return;
    ptr.updateViewport(viewport);
}

pub export fn crane_geometry_get_viewport(
    g: ?*geometry.GeometrySnapshot,
) callconv(.c) types.ViewportMetrics {
    const ptr = g orelse return .{};
    return ptr.viewport();
}

pub export fn crane_geometry_hit_test(
    g: ?*geometry.GeometrySnapshot,
    x: f64,
    y: f64,
    out_node_id: ?*types.NodeID,
) callconv(.c) bool {
    const ptr = g orelse return false;
    if (ptr.hitTest(x, y)) |hit_id| {
        if (out_node_id) |out| out.* = hit_id;
        return true;
    }
    return false;
}

pub export fn crane_geometry_get_layout_box(
    g: ?*geometry.GeometrySnapshot,
    node_id: types.NodeID,
    out_rect: ?*types.Rect,
) callconv(.c) bool {
    const ptr = g orelse return false;
    if (ptr.layoutBox(node_id)) |box| {
        if (out_rect) |out| out.* = box;
        return true;
    }
    return false;
}

pub export fn crane_geometry_is_rendered(
    g: ?*geometry.GeometrySnapshot,
    node_id: types.NodeID,
) callconv(.c) bool {
    const ptr = g orelse return false;
    return ptr.isRendered(node_id);
}

pub export fn crane_geometry_get_scroll(
    g: ?*geometry.GeometrySnapshot,
    node_id: types.NodeID,
    out_scroll: ?*types.ScrollMetrics,
) callconv(.c) bool {
    const ptr = g orelse return false;
    if (ptr.scrollPosition(node_id)) |sc| {
        if (out_scroll) |out| out.* = sc;
        return true;
    }
    return false;
}

pub export fn crane_geometry_get_rendered_text(
    g: ?*geometry.GeometrySnapshot,
    node_id: types.NodeID,
    out_text: ?*COwnedBytes,
) callconv(.c) bool {
    if (out_text) |ot| ot.* = .{ .ptr = null, .len = 0 };
    const ptr = g orelse return false;
    const maybe_txt = ptr.renderedText(lock.global_allocator, node_id) catch return false;
    if (maybe_txt) |txt| {
        if (out_text) |ot| {
            ot.* = ownedFromSlice(txt);
        } else {
            if (txt.len > 0) lock.global_allocator.free(txt);
        }
        return true;
    }
    return false;
}

pub export fn crane_geometry_tracked_count(
    g: ?*geometry.GeometrySnapshot,
) callconv(.c) usize {
    const ptr = g orelse return 0;
    return ptr.trackedNodeCount();
}

// ============================================================================
// Stateful Mock Host C ABI
// ============================================================================

pub export fn crane_mock_host_create(
    options: ?*const MockHostOptions,
) callconv(.c) ?*mock_host.MockHost {
    var mode: mock_host.HostMode = .local_vml;
    var dialect: []const u8 = "swiftui";
    var delegate: mock_host.EventCallback = .none;

    if (options) |opt| {
        // Forward-compatible struct_size check: callers passing a newer/larger struct (>= minimum) succeed.
        if (opt.struct_size < @sizeOf(MockHostOptions)) return null;
        mode = std.enums.fromInt(mock_host.HostMode, opt.mode) orelse return null;
        dialect = opt.dialect.toSlice() orelse return null;
        if (opt.on_event) |cb| {
            delegate = .{ .c = .{ .func = cb, .ctx = opt.event_ctx, .destroy_ctx = null } };
        }
    }
    return mock_host.MockHost.create(lock.global_allocator, mode, dialect, delegate) catch null;
}

pub export fn crane_mock_host_destroy(host: ?*mock_host.MockHost) callconv(.c) void {
    const h = host orelse return;
    h.destroy();
}

pub export fn crane_mock_host_set_delegate(
    host: ?*mock_host.MockHost,
    on_event: ?mock_host.CEventFn,
    event_ctx: ?*anyopaque,
) callconv(.c) void {
    const h = host orelse return;
    const cb: mock_host.EventCallback = if (on_event) |f|
        .{ .c = .{ .func = f, .ctx = event_ctx, .destroy_ctx = null } }
    else
        .none;
    h.setDelegate(cb) catch {};
}

pub export fn crane_mock_host_start(host: ?*mock_host.MockHost) callconv(.c) Status {
    const h = host orelse return .invalid_argument;
    h.start();
    return .ok;
}

pub export fn crane_mock_host_shutdown(host: ?*mock_host.MockHost) callconv(.c) void {
    const h = host orelse return;
    h.shutdown();
}

pub export fn crane_mock_host_register_route(
    host: ?*mock_host.MockHost,
    path_or_url: CBytes,
    vml: CBytes,
    offline_cached: bool,
) callconv(.c) Status {
    const h = host orelse return .invalid_argument;
    const p = path_or_url.toSlice() orelse return .invalid_argument;
    const v = vml.toSlice() orelse return .invalid_argument;
    h.registerRoute(p, v, offline_cached) catch |err| return mapHostError(err);
    return .ok;
}

pub export fn crane_mock_host_register_dynamic_route(
    host: ?*mock_host.MockHost,
    path_or_url: CBytes,
    handler: ?mock_host.CDynamicRouteFn,
    handler_ctx: ?*anyopaque,
    destroy_ctx: ?mock_host.DestroyCtxFn,
    offline_cached: bool,
) callconv(.c) Status {
    const h = host orelse {
        if (destroy_ctx) |d| d(handler_ctx);
        return .invalid_argument;
    };
    const p = path_or_url.toSlice() orelse {
        if (destroy_ctx) |d| d(handler_ctx);
        return .invalid_argument;
    };
    const func = handler orelse {
        if (destroy_ctx) |d| d(handler_ctx);
        return .invalid_argument;
    };
    h.registerDynamicRoute(
        p,
        .{ .c = .{ .func = func, .ctx = handler_ctx, .destroy_ctx = destroy_ctx } },
        offline_cached,
    ) catch |err| return mapHostError(err);
    return .ok;
}

pub export fn crane_mock_host_register_failing_route(
    host: ?*mock_host.MockHost,
    path_or_url: CBytes,
    has_status_code: bool,
    status_code: i32,
    message: CBytes,
    is_offline: bool,
) callconv(.c) Status {
    const h = host orelse return .invalid_argument;
    const p = path_or_url.toSlice() orelse return .invalid_argument;
    const msg = message.toSlice() orelse return .invalid_argument;
    const code_opt: ?i32 = if (has_status_code) status_code else null;
    h.registerFailingRoute(p, code_opt, msg, is_offline) catch |err| return mapHostError(err);
    return .ok;
}

pub export fn crane_mock_host_register_stylesheet(
    host: ?*mock_host.MockHost,
    path_or_url: CBytes,
    content_type: CBytes,
    body: CBytes,
    offline_cached: bool,
) callconv(.c) Status {
    const h = host orelse return .invalid_argument;
    const p = path_or_url.toSlice() orelse return .invalid_argument;
    const ct = content_type.toSlice() orelse return .invalid_argument;
    const b = body.toSlice() orelse return .invalid_argument;
    h.registerStylesheet(p, ct, b, offline_cached) catch |err| return mapHostError(err);
    return .ok;
}

pub export fn crane_mock_host_register_failing_stylesheet(
    host: ?*mock_host.MockHost,
    path_or_url: CBytes,
    status_code: i32,
    message: CBytes,
) callconv(.c) Status {
    const h = host orelse return .invalid_argument;
    const p = path_or_url.toSlice() orelse return .invalid_argument;
    const msg = message.toSlice() orelse return .invalid_argument;
    const code_opt: ?i32 = if (status_code > 0) status_code else null;
    h.registerFailingStylesheet(p, code_opt, msg) catch |err| return mapHostError(err);
    return .ok;
}

pub export fn crane_mock_host_unregister_stylesheet(
    host: ?*mock_host.MockHost,
    path_or_url: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const p = path_or_url.toSlice() orelse return;
    h.unregisterStylesheet(p);
}

pub export fn crane_mock_host_set_input_hook(
    host: ?*mock_host.MockHost,
    hook: ?mock_host.CInputHookFn,
    ctx: ?*anyopaque,
    destroy_ctx: ?mock_host.DestroyCtxFn,
) callconv(.c) void {
    const h = host orelse {
        if (destroy_ctx) |d| d(ctx);
        return;
    };
    if (hook) |f| {
        h.setInputHook(.{ .c = .{ .func = f, .ctx = ctx, .destroy_ctx = destroy_ctx } }) catch {
            if (destroy_ctx) |d| d(ctx);
        };
    } else {
        if (destroy_ctx) |d| d(ctx);
        h.setInputHook(.none) catch {};
    }
}

pub export fn crane_mock_host_set_event_hook(
    host: ?*mock_host.MockHost,
    hook: ?mock_host.CEventHookFn,
    ctx: ?*anyopaque,
    destroy_ctx: ?mock_host.DestroyCtxFn,
) callconv(.c) void {
    const h = host orelse {
        if (destroy_ctx) |d| d(ctx);
        return;
    };
    if (hook) |f| {
        h.setEventHook(.{ .c = .{ .func = f, .ctx = ctx, .destroy_ctx = destroy_ctx } }) catch {
            if (destroy_ctx) |d| d(ctx);
        };
    } else {
        if (destroy_ctx) |d| d(ctx);
        h.setEventHook(.none) catch {};
    }
}

pub export fn crane_mock_host_run_script(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    node_id: types.NodeID,
    name: CBytes,
    arguments_wire: CBytes,
    out_response_wire: ?*COwnedBytes,
) callconv(.c) Status {
    if (out_response_wire) |out| out.* = .{ .ptr = null, .len = 0 };
    const h = host orelse return .invalid_argument;
    const written = name.toSlice() orelse return .invalid_argument;
    const method = std.meta.stringToEnum(page_scripts.Name, written);
    const arguments: []const []const u8 = if (arguments_wire.len == 0) &.{} else blk: {
        var dec = wire.Decoder.init(arguments_wire.toSlice() orelse return .invalid_argument);
        break :blk dec.readStrListOwned(h.allocator) catch |err| return if (err == error.OutOfMemory) .out_of_memory else .parse_failed;
    };
    defer types.freeStringSlice(h.allocator, arguments);
    // Every other name can be the attribute that the `value` of a control is an alias of.
    var response = if (method) |known|
        page_scripts.run(h, tab_id, node_id, known, arguments) catch return .out_of_memory
    else
        (page_scripts.runProperty(h, tab_id, node_id, written, arguments) catch return .out_of_memory) orelse return .invalid_argument;
    defer response.deinit(h.allocator);
    const out = out_response_wire orelse return .ok;
    var enc = wire.Encoder.init(lock.global_allocator);
    defer enc.deinit();
    enc.writeCallResponse(&response) catch return .out_of_memory;
    out.* = ownedFromSlice(enc.toOwnedSlice() catch return .out_of_memory);
    return .ok;
}

pub export fn crane_mock_host_set_dialog_hook(
    host: ?*mock_host.MockHost,
    hook: ?mock_host.CDialogHookFn,
    ctx: ?*anyopaque,
    destroy_ctx: ?mock_host.DestroyCtxFn,
) callconv(.c) void {
    const h = host orelse {
        if (destroy_ctx) |d| d(ctx);
        return;
    };
    if (hook) |f| {
        h.setDialogHook(.{ .c = .{ .func = f, .ctx = ctx, .destroy_ctx = destroy_ctx } }) catch {
            if (destroy_ctx) |d| d(ctx);
        };
    } else {
        if (destroy_ctx) |d| d(ctx);
        h.setDialogHook(.none) catch {};
    }
}

pub export fn crane_mock_host_set_call_hook(
    host: ?*mock_host.MockHost,
    hook: ?mock_host.CCallHookFn,
    ctx: ?*anyopaque,
    destroy_ctx: ?mock_host.DestroyCtxFn,
) callconv(.c) void {
    const h = host orelse {
        if (destroy_ctx) |d| d(ctx);
        return;
    };
    if (hook) |f| {
        h.setCallHook(.{ .c = .{ .func = f, .ctx = ctx, .destroy_ctx = destroy_ctx } }) catch {
            if (destroy_ctx) |d| d(ctx);
        };
    } else {
        if (destroy_ctx) |d| d(ctx);
        h.setCallHook(.none) catch {};
    }
}

pub export fn crane_mock_host_set_profile_hook(
    host: ?*mock_host.MockHost,
    hook: ?mock_host.CProfileHookFn,
    ctx: ?*anyopaque,
    destroy_ctx: ?mock_host.DestroyCtxFn,
) callconv(.c) void {
    const h = host orelse {
        if (destroy_ctx) |d| d(ctx);
        return;
    };
    if (hook) |f| {
        h.setProfileHook(.{ .c = .{ .func = f, .ctx = ctx, .destroy_ctx = destroy_ctx } }) catch {
            if (destroy_ctx) |d| d(ctx);
        };
    } else {
        if (destroy_ctx) |d| d(ctx);
        h.setProfileHook(.none) catch {};
    }
}

pub export fn crane_mock_host_set_sites(
    host: ?*mock_host.MockHost,
    sites_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = sites_wire.toSlice() orelse return;
    h.setSitesWire(w);
}

pub export fn crane_mock_host_set_time(host: ?*mock_host.MockHost, seconds: i64) callconv(.c) void {
    const h = host orelse return;
    h.setTime(seconds);
}

pub export fn crane_mock_host_advance_clock(
    host: ?*mock_host.MockHost,
    milliseconds: u64,
) callconv(.c) void {
    const h = host orelse return;
    h.advanceClock(milliseconds);
}

pub export fn crane_mock_host_create_tab(
    host: ?*mock_host.MockHost,
    initial_url: CBytes,
    profile_wire: CBytes,
    is_script_closable: bool,
    out_tab_id: ?*types.TabID,
) callconv(.c) Status {
    const h = host orelse return .invalid_argument;
    const out_ptr = out_tab_id orelse return .invalid_argument;
    const url_slice = initial_url.toSlice() orelse return .invalid_argument;
    const url_opt: ?[]const u8 = if (url_slice.len > 0) url_slice else null;
    const profile_slice = profile_wire.toSlice() orelse return .invalid_argument;
    const tid = h.createTabWire(url_opt, profile_slice, is_script_closable) catch |err| return mapHostError(err);
    out_ptr.* = tid;
    return .ok;
}

pub export fn crane_mock_host_close_tab(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    prompt_unload: bool,
) callconv(.c) void {
    const h = host orelse return;
    h.closeTab(tab_id, prompt_unload);
}

pub export fn crane_mock_host_save_tab(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    max_bytes: usize,
    out_saved: ?*COwnedBytes,
) callconv(.c) Status {
    const out = out_saved orelse return .invalid_argument;
    out.* = .{};
    const h = host orelse return .invalid_argument;
    const saved = saved_tabs.save(h, lock.global_allocator, tab_id, max_bytes) catch |err| return mapHostError(err);
    out.* = ownedFromSlice(saved);
    return .ok;
}

pub export fn crane_mock_host_restore_tab(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    saved: CBytes,
    entry_key: CBytes,
) callconv(.c) Status {
    const h = host orelse return .invalid_argument;
    const bytes = saved.toSlice() orelse return .invalid_argument;
    const key = entry_key.toSlice() orelse return .invalid_argument;
    saved_tabs.restore(h, tab_id, bytes, key) catch |err| return mapHostError(err);
    return .ok;
}

pub export fn crane_mock_host_navigate(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    url: CBytes,
    presentation_hint: u8,
) callconv(.c) void {
    const h = host orelse return;
    const u = url.toSlice() orelse return;
    h.navigate(tab_id, u, std.enums.fromInt(types.PresentationHint, presentation_hint) orelse return);
}

pub export fn crane_mock_host_reload(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
) callconv(.c) void {
    const h = host orelse return;
    h.reload(tab_id);
}

pub export fn crane_mock_host_stop(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
) callconv(.c) void {
    const h = host orelse return;
    h.stop(tab_id);
}

pub export fn crane_mock_host_retry(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    is_from_user: bool,
) callconv(.c) void {
    const h = host orelse return;
    h.retry(tab_id, is_from_user);
}

pub export fn crane_mock_host_go_history(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    delta: i64,
) callconv(.c) void {
    const h = host orelse return;
    h.goHistory(tab_id, delta);
}

pub export fn crane_mock_host_return_to_entry(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    entry_key: CBytes,
    url: CBytes,
    left_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const key = entry_key.toSlice() orelse return;
    const address = url.toSlice() orelse return;
    const left: []const []const u8 = if (left_wire.len == 0) &.{} else blk: {
        var dec = wire.Decoder.init(left_wire.toSlice() orelse return);
        break :blk dec.readStrListOwned(h.allocator) catch return;
    };
    defer types.freeStringSlice(h.allocator, left);
    h.returnToEntry(tab_id, key, address, left);
}

pub export fn crane_mock_host_forget_entry(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    entry_key: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    h.forgetEntry(tab_id, entry_key.toSlice() orelse return);
}

pub export fn crane_mock_host_request_resync(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
) callconv(.c) void {
    const h = host orelse return;
    h.requestResync(tab_id);
}

pub export fn crane_mock_host_dispatch_input(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    input_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = input_wire.toSlice() orelse return;
    h.dispatchInputWire(tab_id, w);
}

pub export fn crane_mock_host_respond_dialog(
    host: ?*mock_host.MockHost,
    request_id: u64,
    response_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = response_wire.toSlice() orelse return;
    h.respondDialogWire(request_id, w);
}

pub export fn crane_mock_host_respond_call(
    host: ?*mock_host.MockHost,
    call_id: u64,
    response_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = response_wire.toSlice() orelse return;
    h.respondCallWire(call_id, w);
}

pub export fn crane_mock_host_respond_file(
    host: ?*mock_host.MockHost,
    file_id: u64,
    response_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = response_wire.toSlice() orelse return;
    h.respondFileWire(file_id, w);
}

pub export fn crane_mock_host_load_resource(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    request_wire: CBytes,
) callconv(.c) Status {
    const h = host orelse return .invalid_argument;
    const w = request_wire.toSlice() orelse return .invalid_argument;
    h.loadResourceWire(tab_id, w) catch |err| return mapHostError(err);
    return .ok;
}

pub export fn crane_mock_host_check_resources(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    node_id: types.NodeID,
    kind: u8,
    base_url: CBytes,
    urls_wire: CBytes,
    out_answers: ?*COwnedBytes,
) callconv(.c) Status {
    const out = out_answers orelse return .invalid_argument;
    out.* = .{};
    const h = host orelse return .invalid_argument;
    const known_kind = std.enums.fromInt(types.ResourceKind, kind) orelse return .invalid_argument;
    const base = base_url.toSlice() orelse return .invalid_argument;
    var dec = wire.Decoder.init(urls_wire.toSlice() orelse return .invalid_argument);
    const urls = dec.readStrListOwned(h.allocator) catch |err| return if (err == error.OutOfMemory) .out_of_memory else .invalid_argument;
    defer types.freeStringSlice(h.allocator, urls);
    dec.expectEnd() catch return .invalid_argument;
    const answers = resources.check(h, lock.global_allocator, tab_id, node_id, known_kind, base, urls) catch |err| return mapHostError(err);
    out.* = ownedFromSlice(answers);
    return .ok;
}

pub export fn crane_mock_host_web_frame(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    node_id: types.NodeID,
    url: CBytes,
    out_web_frame_wire: ?*COwnedBytes,
) callconv(.c) Status {
    const out = out_web_frame_wire orelse return .invalid_argument;
    out.* = .{};
    const h = host orelse return .invalid_argument;
    const written = url.toSlice() orelse return .invalid_argument;
    var frame = (web_frames.open(h, h.allocator, tab_id, node_id, written) catch |err| return mapHostError(err)) orelse return .ok;
    defer frame.deinit(h.allocator);
    var enc = wire.Encoder.init(lock.global_allocator);
    defer enc.deinit();
    enc.writeWebFrame(&frame) catch return .out_of_memory;
    out.* = ownedFromSlice(enc.toOwnedSlice() catch return .out_of_memory);
    return .ok;
}

pub export fn crane_mock_host_cancel_resource(host: ?*mock_host.MockHost, id: u64) callconv(.c) void {
    resources.cancel(host orelse return, id);
}

pub export fn crane_mock_host_retry_file(host: ?*mock_host.MockHost, file_id: u64) callconv(.c) void {
    files.retry(host orelse return, file_id);
}

pub export fn crane_mock_host_send_body(
    host: ?*mock_host.MockHost,
    request_id: u64,
    bytes: CBytes,
    ending: u8,
) callconv(.c) files.Sent {
    const h = host orelse return .closed;
    const b = bytes.toSlice() orelse return .closed;
    return h.sendBody(request_id, b, std.enums.fromInt(types.BodyEnding, ending) orelse return .closed);
}

pub export fn crane_mock_host_send_answer(
    host: ?*mock_host.MockHost,
    request_id: u64,
    response_wire: CBytes,
) callconv(.c) files.Sent {
    const h = host orelse return .closed;
    return h.sendAnswerWire(request_id, response_wire.toSlice() orelse return .closed);
}

pub export fn crane_mock_host_set_disk_space(
    host: ?*mock_host.MockHost,
    bytes: u64,
) callconv(.c) void {
    const h = host orelse return;
    h.setDiskSpace(bytes);
}

pub export fn crane_mock_host_load_vml(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    url: CBytes,
    vml: CBytes,
    out_commit_wire: ?*COwnedBytes,
) callconv(.c) Status {
    return crane_mock_host_load_vml_ex(host, tab_id, url, vml, 0, out_commit_wire);
}

pub export fn crane_mock_host_load_vml_ex(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    url: CBytes,
    vml: CBytes,
    presentation_hint: u8,
    out_commit_wire: ?*COwnedBytes,
) callconv(.c) Status {
    if (out_commit_wire) |oc| oc.* = .{ .ptr = null, .len = 0 };
    const h = host orelse return .invalid_argument;
    const u = url.toSlice() orelse return .invalid_argument;
    const v = vml.toSlice() orelse return .invalid_argument;
    const hint = std.enums.fromInt(types.PresentationHint, presentation_hint) orelse return .invalid_argument;

    const want = out_commit_wire != null;
    const maybe_wire = h.loadVMLWithHint(tab_id, u, v, hint, want) catch |err| return mapHostError(err);
    if (out_commit_wire) |oc| {
        if (maybe_wire) |w| oc.* = ownedFromSlice(w);
    } else if (maybe_wire) |w| {
        lock.global_allocator.free(w);
    }
    return .ok;
}

pub export fn crane_mock_host_allocate_node_ids(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    count: u64,
    out_base_id: ?*types.NodeID,
) callconv(.c) Status {
    if (out_base_id) |ob| ob.* = 0;
    const h = host orelse return .invalid_argument;
    const out_ptr = out_base_id orelse return .invalid_argument;
    const base = h.allocateNodeIDs(tab_id, count) catch |err| return mapHostError(err);
    out_ptr.* = base;
    return .ok;
}

pub export fn crane_mock_host_emit_ops(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    ops_wire: CBytes,
    animation: CBytes,
    has_explicit_sequence: bool,
    explicit_sequence: u64,
    out_commit_wire: ?*COwnedBytes,
) callconv(.c) Status {
    if (out_commit_wire) |oc| oc.* = .{ .ptr = null, .len = 0 };
    const h = host orelse return .invalid_argument;
    const w = ops_wire.toSlice() orelse return .invalid_argument;
    const a = animation.toSlice() orelse return .invalid_argument;

    const seq_opt: ?u64 = if (has_explicit_sequence) explicit_sequence else null;
    const want = out_commit_wire != null;
    const maybe_wire = h.emitOpsWire(tab_id, w, a, seq_opt, want) catch |err| return mapHostError(err);
    if (out_commit_wire) |oc| {
        if (maybe_wire) |bytes| oc.* = ownedFromSlice(bytes);
    } else if (maybe_wire) |bytes| {
        lock.global_allocator.free(bytes);
    }
    return .ok;
}

pub export fn crane_mock_host_emit_commit(
    host: ?*mock_host.MockHost,
    commit_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = commit_wire.toSlice() orelse return;
    h.emitCommitWire(w);
}

pub export fn crane_mock_host_emit_event(
    host: ?*mock_host.MockHost,
    kind: u32,
    tab_id: types.TabID,
    payload: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = payload.toSlice() orelse return;
    h.emitEvent(@enumFromInt(kind), tab_id, w);
}

pub export fn crane_mock_host_emit_navigation(
    host: ?*mock_host.MockHost,
    nav_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = nav_wire.toSlice() orelse return;
    h.emitNavigationWire(w);
}

pub export fn crane_mock_host_emit_navigation_failure(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    failure_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = failure_wire.toSlice() orelse return;
    h.emitNavigationFailureWire(tab_id, w);
}

pub export fn crane_mock_host_emit_dialog(
    host: ?*mock_host.MockHost,
    dialog_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = dialog_wire.toSlice() orelse return;
    h.emitDialogWire(w);
}

pub export fn crane_mock_host_emit_call(
    host: ?*mock_host.MockHost,
    call_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = call_wire.toSlice() orelse return;
    h.emitCallWire(w);
}

pub export fn crane_mock_host_emit_open_url(
    host: ?*mock_host.MockHost,
    open_url_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = open_url_wire.toSlice() orelse return;
    h.emitOpenURLWire(w);
}

pub export fn crane_mock_host_emit_measure(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    mode: u8,
) callconv(.c) void {
    const h = host orelse return;
    h.emitMeasure(tab_id, std.enums.fromInt(types.MeasureMode, mode) orelse return);
}

pub export fn crane_mock_host_emit_hover(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    is_wanted: bool,
) callconv(.c) void {
    const h = host orelse return;
    h.emitHover(tab_id, is_wanted);
}

pub export fn crane_mock_host_emit_console(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    level: u8,
    message: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const msg = message.toSlice() orelse return;
    const lvl = std.enums.fromInt(types.ConsoleLevel, level) orelse .log;
    h.emitPageConsole(tab_id, lvl, msg);
}

pub export fn crane_mock_host_emit_font_face(
    host: ?*mock_host.MockHost,
    font_face_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = font_face_wire.toSlice() orelse return;
    h.emitFontFaceWire(w);
}

pub export fn crane_mock_host_simulate_connection_state(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    state_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = state_wire.toSlice() orelse return;
    h.simulateConnectionStateWire(tab_id, w);
}

pub export fn crane_mock_host_set_client_profile(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    profile_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = profile_wire.toSlice() orelse return;
    h.setClientProfileWire(tab_id, w);
}

pub export fn crane_mock_host_set_dialect_capabilities(
    host: ?*mock_host.MockHost,
    capabilities_wire: CBytes,
    probe_fn: ?mock_host.CSupportsProbeFn,
    probe_ctx: ?*anyopaque,
    destroy_ctx: ?mock_host.DestroyCtxFn,
) callconv(.c) void {
    const h = host orelse {
        if (destroy_ctx) |d| d(probe_ctx);
        return;
    };
    const w = capabilities_wire.toSlice() orelse {
        if (destroy_ctx) |d| d(probe_ctx);
        return;
    };
    const probe: mock_host.ProbeCallback = if (probe_fn) |pf|
        .{ .c = .{ .func = pf, .ctx = probe_ctx, .destroy_ctx = destroy_ctx } }
    else blk: {
        if (destroy_ctx) |d| d(probe_ctx);
        break :blk .none;
    };
    h.setDialectCapabilitiesWire(w, probe);
}

pub export fn crane_mock_host_register_dialect_manifest(
    host: ?*mock_host.MockHost,
    manifest_wire: CBytes,
    out_err: ?*COwnedBytes,
) callconv(.c) Status {
    if (out_err) |out| out.* = .{ .ptr = null, .len = 0 };
    const h = host orelse return .invalid_argument;
    const w = manifest_wire.toSlice() orelse return .invalid_argument;
    h.registerDialectManifestWire(w) catch |err| {
        if (out_err) |out| if (err == error.InvalidArgument) {
            if (refusalMessage(w) catch return .out_of_memory) |message| out.* = ownedFromSlice(message);
        };
        return mapHostError(err);
    };
    return .ok;
}

/// Why the engine does not take this manifest. Null if it cannot be read, or if nothing more can be said.
fn refusalMessage(manifest_wire: []const u8) Allocator.Error!?[]u8 {
    var dec = wire.Decoder.init(manifest_wire);
    var manifest = dec.readDialectManifest(lock.global_allocator) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    defer manifest.deinit(lock.global_allocator);
    const refusal = vml_custom_elements.refusalOf(&manifest) orelse return null;
    return try refusal.write(lock.global_allocator);
}

pub export fn crane_mock_host_start_devtools(
    host: ?*mock_host.MockHost,
    options_wire: CBytes,
    out_info_wire: ?*COwnedBytes,
) callconv(.c) Status {
    if (out_info_wire) |out| out.* = .{ .ptr = null, .len = 0 };
    const h = host orelse return .invalid_argument;
    const w = options_wire.toSlice() orelse return .invalid_argument;

    const bytes = h.startDevToolsWire(lock.global_allocator, w) catch |err| return mapHostError(err);
    if (out_info_wire) |out| {
        out.* = ownedFromSlice(bytes);
    } else if (bytes.len > 0) {
        lock.global_allocator.free(bytes);
    }
    return .ok;
}

pub export fn crane_mock_host_stop_devtools(
    host: ?*mock_host.MockHost,
) callconv(.c) void {
    const h = host orelse return;
    h.stopDevTools();
}

pub export fn crane_mock_host_set_simulated_offline(
    host: ?*mock_host.MockHost,
    offline: bool,
) callconv(.c) void {
    const h = host orelse return;
    h.setSimulatedOffline(offline);
}

pub export fn crane_mock_host_is_simulated_offline(
    host: ?*mock_host.MockHost,
) callconv(.c) bool {
    const h = host orelse return false;
    return h.isSimulatedOffline();
}

pub export fn crane_mock_host_set_network_reachability(
    host: ?*mock_host.MockHost,
    reachability_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = reachability_wire.toSlice() orelse return;
    h.setNetworkReachabilityWire(w);
}

pub export fn crane_mock_host_set_visibility(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    visible: bool,
) callconv(.c) void {
    const h = host orelse return;
    h.setVisibility(tab_id, visible);
}

pub export fn crane_mock_host_set_viewport(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    metrics: types.ViewportMetrics,
) callconv(.c) void {
    const h = host orelse return;
    h.setViewport(tab_id, metrics);
}

pub export fn crane_mock_host_set_css_env(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    css_env_wire: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const w = css_env_wire.toSlice() orelse return;
    h.setCSSEnvWire(tab_id, w);
}

pub export fn crane_mock_host_set_geometry(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
    g: ?*geometry.GeometrySnapshot,
) callconv(.c) Status {
    const h = host orelse return .invalid_argument;
    h.setGeometry(tab_id, g) catch |err| return mapHostError(err);
    return .ok;
}

pub export fn crane_mock_host_notify_layout_updated(
    host: ?*mock_host.MockHost,
    tab_id: types.TabID,
) callconv(.c) void {
    const h = host orelse return;
    h.notifyLayoutUpdated(tab_id);
}

pub export fn crane_mock_host_notify_memory_pressure(
    host: ?*mock_host.MockHost,
    level: u8,
) callconv(.c) void {
    const h = host orelse return;
    h.notifyMemoryPressure(level);
}

pub export fn crane_mock_host_flush_storage(
    host: ?*mock_host.MockHost,
) callconv(.c) void {
    const h = host orelse return;
    h.flushStorage();
}

pub export fn crane_mock_host_register_capability_id(
    host: ?*mock_host.MockHost,
    capability_id: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const cid = capability_id.toSlice() orelse return;
    h.registerCapabilityId(cid);
}

pub export fn crane_mock_host_unregister_capability_id(
    host: ?*mock_host.MockHost,
    capability_id: CBytes,
) callconv(.c) void {
    const h = host orelse return;
    const cid = capability_id.toSlice() orelse return;
    h.unregisterCapabilityId(cid);
}

pub export fn crane_mock_host_query(
    host: ?*mock_host.MockHost,
    query_kind: u32,
    tab_id: types.TabID,
    out_wire: ?*COwnedBytes,
) callconv(.c) Status {
    if (out_wire) |ow| ow.* = .{ .ptr = null, .len = 0 };
    const h = host orelse return .invalid_argument;
    const out_ptr = out_wire orelse return .invalid_argument;
    const kind = std.enums.fromInt(mock_host.QueryKind, query_kind) orelse return .invalid_argument;

    const bytes = h.query(lock.global_allocator, kind, tab_id) catch |err| return mapHostError(err);
    out_ptr.* = ownedFromSlice(bytes);
    return .ok;
}

// ============================================================================
// C ABI Unit Tests
// ============================================================================

test "C ABI end-to-end: VML parse/serialize, VSS strip/resolve, Accept, Geometry, and MockHost" {

    // Invalid argument / null guards
    try std.testing.expectEqual(Status.invalid_argument, crane_vml_parse(.{}, .{}, null, false, null, null));
    try std.testing.expect(crane_mock_host_create(&.{
        .struct_size = 4, // too small
        .mode = 0,
        .dialect = .{},
        .on_event = null,
        .event_ctx = null,
    }) == null);

    // VML parse -> serialize round-trip
    var next_id: types.NodeID = 1;
    var wire_out: COwnedBytes = .{};
    var err_out: COwnedBytes = .{};
    const vml_src = "<VStack spacing=\"8\"><Text>Hello C ABI</Text></VStack>";
    try std.testing.expectEqual(Status.ok, crane_vml_parse(CBytes.fromSlice(vml_src), .{}, &next_id, false, &wire_out, &err_out));
    defer crane_bytes_free(wire_out);
    defer crane_bytes_free(err_out);
    try std.testing.expect(wire_out.len > 0);
    try std.testing.expect(next_id > 1);

    var ser_out: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_vml_serialize(.{ .ptr = wire_out.ptr, .len = wire_out.len }, &ser_out));
    defer crane_bytes_free(ser_out);
    try std.testing.expectEqualStrings(vml_src, ser_out.ptr.?[0..ser_out.len]);

    // Wire-to-JSON
    var json_out: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_wire_to_json(1, .{ .ptr = wire_out.ptr, .len = wire_out.len }, &json_out));
    defer crane_bytes_free(json_out);
    try std.testing.expect(std.mem.indexOf(u8, json_out.ptr.?[0..json_out.len], "\"id\":1") != null);

    // Accept parse & format
    var prof_wire: COwnedBytes = .{};
    try std.testing.expectEqual(
        Status.ok,
        crane_accept_parse(CBytes.fromSlice("text/jetpack+vml; target=android; api=35"), CBytes.fromSlice("jetpack"), &prof_wire),
    );
    defer crane_bytes_free(prof_wire);

    var hdr_out: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_accept_format(.{ .ptr = prof_wire.ptr, .len = prof_wire.len }, &hdr_out));
    defer crane_bytes_free(hdr_out);
    try std.testing.expect(std.mem.indexOf(u8, hdr_out.ptr.?[0..hdr_out.len], "text/jetpack+vml") != null);

    // VSS strip & URL safety
    var clean_css: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_vss_strip_comments(CBytes.fromSlice("\xEF\xBB\xBF/* c */Text { font(.title); }"), &clean_css));
    defer crane_bytes_free(clean_css);
    try std.testing.expect(std.mem.indexOf(u8, clean_css.ptr.?[0..clean_css.len], "Text { font(.title); }") != null);

    var bad_url: COwnedBytes = .{};
    try std.testing.expectEqual(
        Status.invalid_argument,
        crane_vss_resolve_url(CBytes.fromSlice("javascript:alert(1)"), CBytes.fromSlice("https://fyre.local/"), &bad_url),
    );

    // Geometry C ABI
    const g = crane_geometry_create().?;
    defer crane_geometry_destroy(g);
    crane_geometry_update_node(
        g,
        42,
        .{ .x = 0, .y = 0, .width = 100, .height = 50 },
        true,
        10,
        false,
        .{},
        true,
        CBytes.fromSlice("Tap Me"),
    );
    var hit_id: types.NodeID = 0;
    try std.testing.expect(crane_geometry_hit_test(g, 50, 25, &hit_id));
    try std.testing.expectEqual(@as(types.NodeID, 42), hit_id);
    var txt_out: COwnedBytes = .{};
    try std.testing.expect(crane_geometry_get_rendered_text(g, 42, &txt_out));
    defer crane_bytes_free(txt_out);
    try std.testing.expectEqualStrings("Tap Me", txt_out.ptr.?[0..txt_out.len]);

    // MockHost C ABI with C dynamic route + destroy_ctx
    const Ctx = struct {
        events: usize = 0,
        destroyed: bool = false,
        fn onEvent(ctx: ?*anyopaque, _: u32, _: u64, _: CBytes) callconv(.c) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.events += 1;
        }
        fn onRoute(_: ?*anyopaque, _: CBytes) callconv(.c) COwnedBytes {
            return ownedFromSlice(mock_host.encodeRouteResponse(lock.global_allocator, &.{ .body = "<VStack><Text>Dynamic C</Text></VStack>" }) catch return .{});
        }
        fn onDestroy(ctx: ?*anyopaque) callconv(.c) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.destroyed = true;
        }
    };
    var ctx = Ctx{};
    const opts = MockHostOptions{
        .struct_size = @sizeOf(MockHostOptions),
        .mode = 0,
        .dialect = CBytes.fromSlice("swiftui"),
        .on_event = Ctx.onEvent,
        .event_ctx = &ctx,
    };
    const host = crane_mock_host_create(&opts).?;
    try std.testing.expectEqual(Status.ok, crane_mock_host_start(host));
    try std.testing.expectEqual(
        Status.ok,
        crane_mock_host_register_dynamic_route(host, CBytes.fromSlice("/c-dyn"), Ctx.onRoute, &ctx, Ctx.onDestroy, false),
    );
    var tab_id: types.TabID = 0;
    try std.testing.expectEqual(Status.ok, crane_mock_host_create_tab(host, CBytes.fromSlice("https://fyre.local/c-dyn"), .{}, false, &tab_id));
    try std.testing.expect(tab_id > 0);
    try std.testing.expectEqual(@as(usize, 3), ctx.events); // the page loads, its commit, and its place in the history

    // Query last Accept header & open tabs
    var accept_out: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_mock_host_query(host, 5, tab_id, &accept_out));
    defer crane_bytes_free(accept_out);
    try std.testing.expect(std.mem.indexOf(u8, accept_out.ptr.?[0..accept_out.len], "text/swiftui+vml") != null);

    // Test crane_vss_resolve with C probe callback
    var req = vss_engine.ResolveRequest{
        .root = .{
            .id = 1,
            .kind = .element,
            .tag_name = "Button",
        },
        .inline_blocks = @constCast(&[_]types.InlineStyleBlock{
            .{ .body = "@supports (glassEffect(.regular)) { Button { glassEffect(.regular); } }" },
        }),
        .capabilities = .{
            .dialect = "swiftui",
            .supported_elements = &.{"Button"},
            .supported_modifiers = &.{"glassEffect"},
            .has_signature_probe = true,
        },
    };
    const req_bytes = try vss_engine.encodeResolveRequest(std.testing.allocator, &req);
    defer std.testing.allocator.free(req_bytes);

    const ProbeCtx = struct {
        called: bool = false,
        fn probe(c: ?*anyopaque, stmt: CBytes) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(c.?));
            self.called = true;
            const s = stmt.toSlice() orelse return false;
            return std.mem.indexOf(u8, s, "glassEffect") != null;
        }
    };
    var pctx = ProbeCtx{};
    var res_wire: COwnedBytes = .{};
    try std.testing.expectEqual(
        Status.ok,
        crane_vss_resolve(CBytes.fromSlice(req_bytes), .{}, ProbeCtx.probe, &pctx, &res_wire),
    );
    defer crane_bytes_free(res_wire);
    try std.testing.expect(pctx.called);
    var decoded_res = try vss_engine.decodeResolveResult(std.testing.allocator, res_wire.ptr.?[0..res_wire.len]);
    defer decoded_res.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), decoded_res.style_table.len);
    try std.testing.expectEqualStrings("glassEffect(.regular)", decoded_res.style_table[0]);

    // Test crane_wire_to_json for InputEvent (3) and NavigationEvent (4)
    var ev_enc = wire.Encoder.init(std.testing.allocator);
    defer ev_enc.deinit();
    const inp = types.InputEvent{ .hover = .{ .node_id = 7, .is_hovering = true } };
    try ev_enc.writeInputEvent(&inp);
    var ev_json: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_wire_to_json(3, CBytes.fromSlice(ev_enc.buf.items), &ev_json));
    defer crane_bytes_free(ev_json);
    try std.testing.expect(std.mem.indexOf(u8, ev_json.ptr.?[0..ev_json.len], "\"hover\"") != null);

    ev_enc.buf.clearRetainingCapacity();
    try ev_enc.writeInputEvent(&.{ .edit_control = .{ .node_id = 7, .state = .none, .edit_revision = 2, .is_final = true } });
    var edit_json: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_wire_to_json(3, CBytes.fromSlice(ev_enc.buf.items), &edit_json));
    defer crane_bytes_free(edit_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"edit_control\",\"nodeID\":7,\"editRevision\":2,\"isFinal\":true,\"isFromUser\":true}",
        edit_json.ptr.?[0..edit_json.len],
    );

    ev_enc.buf.clearRetainingCapacity();
    try ev_enc.writeInputEvent(&.{ .ime = .{ .node_id = 7, .phase = .cancel, .text = "" } });
    var ime_json: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_wire_to_json(3, CBytes.fromSlice(ev_enc.buf.items), &ime_json));
    defer crane_bytes_free(ime_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"ime\",\"nodeID\":7,\"phase\":\"cancel\",\"text\":\"\"}",
        ime_json.ptr.?[0..ime_json.len],
    );
    ev_enc.buf.clearRetainingCapacity();
    try ev_enc.writeInputEvent(&.{ .custom_event = .{ .node_id = 7, .name = "refresh", .detail_json = null, .is_from_user = true } });
    var custom_json: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_wire_to_json(3, CBytes.fromSlice(ev_enc.buf.items), &custom_json));
    defer crane_bytes_free(custom_json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"custom_event\",\"nodeID\":7,\"name\":\"refresh\",\"isFromUser\":true}",
        custom_json.ptr.?[0..custom_json.len],
    );
    try ev_enc.writeU8(0);
    var trailing_json: COwnedBytes = .{};
    try std.testing.expectEqual(Status.parse_failed, crane_wire_to_json(3, CBytes.fromSlice(ev_enc.buf.items), &trailing_json));

    var nav_enc = wire.Encoder.init(std.testing.allocator);
    defer nav_enc.deinit();
    const nav = types.NavigationEvent{ .tab_id = 1, .kind = .committed, .url = "https://fyre.local/home", .title = "Home", .presentation_hint = .push, .source_node_id = 12 };
    try nav_enc.writeNavigationEvent(&nav);
    var nav_json: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_wire_to_json(4, CBytes.fromSlice(nav_enc.buf.items), &nav_json));
    defer crane_bytes_free(nav_json);
    try std.testing.expectEqualStrings("{\"tabID\":1,\"kind\":\"committed\",\"url\":\"https://fyre.local/home\",\"title\":\"Home\",\"entryIndex\":0,\"entryKey\":\"\"," ++
        "\"presentationHint\":\"push\",\"isRestored\":false,\"sourceNodeID\":12}", nav_json.ptr.?[0..nav_json.len]);

    crane_mock_host_destroy(host);
    try std.testing.expect(ctx.destroyed);
}

test "capi extended exports & cross-client VSS parity fixes" {
    // 1. crane_vml_parse_ex reports exact 1-based line numbers across single- and multi-line doctypes
    {
        var next_id: types.NodeID = 42;
        var out_wire: COwnedBytes = .{};
        var out_err: COwnedBytes = .{};
        var err_line: u32 = 0;
        var err_col: u32 = 0;
        const bad1 = "<!doctype swiftui+vml>\n<VStack>\n  <Text>Mismatch</VStack>";
        const st1 = crane_vml_parse_ex(CBytes.fromSlice(bad1), .{}, &next_id, false, &out_wire, &out_err, &err_line, &err_col);
        defer crane_bytes_free(out_err);
        try std.testing.expectEqual(Status.parse_failed, st1);
        try std.testing.expectEqual(@as(types.NodeID, 42), next_id);
        try std.testing.expectEqual(@as(u32, 3), err_line);

        const bad2 = "<!doctype\n  swiftui+vml\n>\n<VStack>\n  <Text>Broken</VStack>";
        var out_err2: COwnedBytes = .{};
        const st2 = crane_vml_parse_ex(CBytes.fromSlice(bad2), .{}, &next_id, false, &out_wire, &out_err2, &err_line, &err_col);
        defer crane_bytes_free(out_err2);
        try std.testing.expectEqual(Status.parse_failed, st2);
        try std.testing.expectEqual(@as(types.NodeID, 42), next_id);
        try std.testing.expectEqual(@as(u32, 5), err_line);
    }

    // 2. crane_accept_parse_detailed returns exact parsed quality q
    {
        const hdr = "text/html; q=0.5, application/swiftui+vml; target=ios; q=0.7, text/swiftui+vml; target=ipados; orientation=portrait; dir=rtl; tz=\"America/New_York\"; q=0.95";
        var prof_wire: COwnedBytes = .{};
        var quality: f64 = 0.0;
        try std.testing.expectEqual(
            Status.ok,
            crane_accept_parse_detailed(CBytes.fromSlice(hdr), CBytes.fromSlice("swiftui"), &prof_wire, &quality),
        );
        defer crane_bytes_free(prof_wire);
        try std.testing.expectApproxEqAbs(@as(f64, 0.95), quality, 1e-9);
    }

    // 3. crane_vss_resolve_url_ex allows data: scheme when allow_data_scheme == true
    {
        const data_url = "data:font/ttf;base64,AAAA";
        const base = "https://example.com/styles/app.vss";
        var out_denied: COwnedBytes = .{};
        try std.testing.expectEqual(
            Status.invalid_argument,
            crane_vss_resolve_url_ex(CBytes.fromSlice(data_url), CBytes.fromSlice(base), false, &out_denied),
        );
        var out_allowed: COwnedBytes = .{};
        try std.testing.expectEqual(
            Status.ok,
            crane_vss_resolve_url_ex(CBytes.fromSlice(data_url), CBytes.fromSlice(base), true, &out_allowed),
        );
        defer crane_bytes_free(out_allowed);
        try std.testing.expectEqualStrings(data_url, out_allowed.ptr.?[0..out_allowed.len]);
    }

    // 4. crane_mock_host_load_vml_ex + crane_mock_host_allocate_node_ids
    {
        var opts = MockHostOptions{
            .struct_size = @sizeOf(MockHostOptions),
            .mode = 0,
            .dialect = CBytes.fromSlice("swiftui"),
            .on_event = null,
            .event_ctx = null,
        };
        const host = crane_mock_host_create(&opts).?;
        defer crane_mock_host_destroy(host);
        try std.testing.expectEqual(Status.ok, crane_mock_host_start(host));
        var tab: types.TabID = 0;
        try std.testing.expectEqual(Status.ok, crane_mock_host_create_tab(host, CBytes.fromSlice(""), .{}, false, &tab));

        var base_id: types.NodeID = 0;
        try std.testing.expectEqual(Status.invalid_argument, crane_mock_host_allocate_node_ids(host, tab, 0, &base_id));
        try std.testing.expectEqual(Status.ok, crane_mock_host_allocate_node_ids(host, tab, 5, &base_id));
        try std.testing.expectEqual(@as(types.NodeID, 1), base_id);
        var next_base: types.NodeID = 0;
        try std.testing.expectEqual(Status.ok, crane_mock_host_allocate_node_ids(host, tab, 2, &next_base));
        try std.testing.expectEqual(@as(types.NodeID, 6), next_base);

        var commit_wire: COwnedBytes = .{};
        try std.testing.expectEqual(
            Status.ok,
            crane_mock_host_load_vml_ex(
                host,
                tab,
                CBytes.fromSlice("https://fyre.local/sheet"),
                CBytes.fromSlice("<Text>Sheet</Text>"),
                @intFromEnum(types.PresentationHint.sheet),
                &commit_wire,
            ),
        );
        defer crane_bytes_free(commit_wire);
        try std.testing.expect(commit_wire.len > 0);
    }

    // 5. VSS parity: text/css rejected; :checked respects control_state=.checked(false) and Compose Color.Red
    {
        try std.testing.expect(!vss_engine.isContentTypeCompatible("text/css", "jetpack"));
        var attrs = [_]types.KeyValue{
            .{ .key = "checked", .value = "true" },
            .{ .key = "data-composecolor", .value = "red" },
        };
        const req = vss_engine.ResolveRequest{
            .root = .{
                .id = 1,
                .kind = .element,
                .tag_name = "Switch",
                .attributes = &attrs,
                .control_state = .{ .checked = false },
                .interaction_states = 0,
            },
            .stylesheets = @constCast(&[_]vss_engine.StylesheetSource{
                .{
                    .url = "https://fyre.local/base.vss",
                    .content_type = "text/jetpack+vss",
                    .body = "Switch { alpha(0.5f); fgCompose(attr(data-composecolor type(<color>))); } Switch:checked { alpha(1.0f); }",
                },
            }),
            .capabilities = .{ .dialect = "jetpack" },
        };
        const req_bytes = try vss_engine.encodeResolveRequest(std.testing.allocator, &req);
        defer std.testing.allocator.free(req_bytes);
        var res_wire: COwnedBytes = .{};
        try std.testing.expectEqual(Status.ok, crane_vss_resolve(CBytes.fromSlice(req_bytes), .{}, null, null, &res_wire));
        defer crane_bytes_free(res_wire);
        var decoded = try vss_engine.decodeResolveResult(std.testing.allocator, res_wire.ptr.?[0..res_wire.len]);
        defer decoded.deinit(std.testing.allocator);
        const indices = decoded.node_style_indices.get(1).?;
        try std.testing.expectEqual(@as(usize, 2), indices.len);
        try std.testing.expectEqualStrings("alpha(0.5f)", decoded.style_table[indices[0]]);
        try std.testing.expectEqualStrings("fgCompose(red)", decoded.style_table[indices[1]]);
    }
}

/// What `crane_resolve_url` returns.
const Resolved = struct {
    url: []const u8,
    scheme: []const u8,
    host: []const u8,
    port: ?i32 = null,
    has_credentials: bool = false,

    fn read(arena: Allocator, address: []const u8, base: []const u8) !?Resolved {
        var out: COwnedBytes = .{};
        const status = crane_resolve_url(CBytes.fromSlice(address), CBytes.fromSlice(base), &out);
        if (status == .parse_failed) {
            try std.testing.expectEqual(@as(usize, 0), out.len);
            return null;
        }
        try std.testing.expectEqual(Status.ok, status);
        defer crane_bytes_free(out);
        var dec = wire.Decoder.init(out.ptr.?[0..out.len]);
        const resolved = Resolved{
            .url = try dec.readStrOwned(arena),
            .scheme = try dec.readStrOwned(arena),
            .host = try dec.readStrOwned(arena),
            .port = try dec.readOptI32(),
            .has_credentials = try dec.readBool(),
        };
        try dec.expectEnd();
        return resolved;
    }
};

test "C ABI: crane_resolve_url reads an address as a browser does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const page = "https://app.example/shop/orders?page=2#top";
    const cases = [_]struct { address: []const u8, base: []const u8 = page, expected: ?Resolved }{
        .{ .address = "../logo.png", .expected = .{ .url = "https://app.example/logo.png", .scheme = "https", .host = "app.example" } },
        .{ .address = "", .expected = .{ .url = "https://app.example/shop/orders?page=2", .scheme = "https", .host = "app.example" } },
        .{ .address = "//CDN.example:8443/a b", .expected = .{ .url = "https://cdn.example:8443/a%20b", .scheme = "https", .host = "cdn.example", .port = 8443 } },
        .{ .address = "http://0x7f.1:80/", .expected = .{ .url = "http://127.0.0.1/", .scheme = "http", .host = "127.0.0.1" } },
        .{ .address = "https://[::0:1]:65535/", .expected = .{ .url = "https://[::1]:65535/", .scheme = "https", .host = "[::1]", .port = 65535 } },
        .{ .address = "https://München.example/", .expected = .{ .url = "https://xn--mnchen-3ya.example/", .scheme = "https", .host = "xn--mnchen-3ya.example" } },
        .{ .address = "https://bank.example@evil.example/", .expected = .{ .url = "https://bank.example@evil.example/", .scheme = "https", .host = "evil.example", .has_credentials = true } },
        .{ .address = "https://:secret@app.example/", .expected = .{ .url = "https://:secret@app.example/", .scheme = "https", .host = "app.example", .has_credentials = true } },
        .{ .address = "MAILTO:Ada@app.example?subject=\"Hi\"", .expected = .{ .url = "mailto:Ada@app.example?subject=%22Hi%22", .scheme = "mailto", .host = "" } },
        .{ .address = "exampleapp://orders/../5", .expected = .{ .url = "exampleapp://orders/5", .scheme = "exampleapp", .host = "orders" } },
        .{ .address = "exampleapp:///orders", .expected = .{ .url = "exampleapp:///orders", .scheme = "exampleapp", .host = "" } },
        .{ .address = "exampleapp:/a/..//b", .expected = .{ .url = "exampleapp:/.//b", .scheme = "exampleapp", .host = "" } },
        .{ .address = "data:image/png;base64,AA==", .expected = .{ .url = "data:image/png;base64,AA==", .scheme = "data", .host = "" } },
        .{ .address = "file:///etc/../a", .expected = .{ .url = "file:///a", .scheme = "file", .host = "" } },
        .{ .address = "file://LOCALHOST/a", .expected = .{ .url = "file:///a", .scheme = "file", .host = "" } },
        // Without a base that is an address, only a full one has a result.
        .{ .address = "https://news.example", .base = "", .expected = .{ .url = "https://news.example/", .scheme = "https", .host = "news.example" } },
        .{ .address = "https://news.example", .base = "/shop", .expected = .{ .url = "https://news.example/", .scheme = "https", .host = "news.example" } },
        .{ .address = "https://news.example", .base = "about:blank", .expected = .{ .url = "https://news.example/", .scheme = "https", .host = "news.example" } },
        .{ .address = "#a", .base = "about:blank", .expected = .{ .url = "about:blank#a", .scheme = "about", .host = "" } },
        .{ .address = "/orders", .base = "", .expected = null },
        .{ .address = "/orders", .base = "/shop", .expected = null },
        .{ .address = "orders", .base = "about:blank", .expected = null },
        .{ .address = "https://", .expected = null },
        .{ .address = "https://a b/", .expected = null },
        .{ .address = "https://app.example%2F.evil.example/", .expected = null },
        .{ .address = "https://app.example／.evil.example/", .expected = null },
        .{ .address = "exampleapp://a b/", .expected = null },
        .{ .address = "exampleapp://:80/", .expected = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} on {s}\n", .{ case.address, case.base });
        const actual = try Resolved.read(arena.allocator(), case.address, case.base);
        try std.testing.expectEqualDeep(case.expected, actual);
        // The normal form of an address is the address itself.
        if (actual) |resolved| try std.testing.expectEqualDeep(actual, try Resolved.read(arena.allocator(), resolved.url, ""));
    }

    var out: COwnedBytes = .{};
    try std.testing.expectEqual(Status.invalid_argument, crane_resolve_url(.{ .ptr = null, .len = 1 }, .{}, &out));
    try std.testing.expectEqual(Status.invalid_argument, crane_resolve_url(.{}, .{}, null));
}

test "C ABI: the functions without a host take the manifest" {
    const allocator = std.testing.allocator;
    var elements = [_]types.ElementDefinitionSpec{
        .{ .tag_name = "TextBox", .control_state_schema = .text, .value_attributes = &.{"Text"} },
        .{ .tag_name = "PasswordBox", .control_state_schema = .text, .value_attributes = &.{"Password"}, .value_is_secret = true },
    };
    var enc = wire.Encoder.init(allocator);
    defer enc.deinit();
    try enc.writeDialectManifest(&.{ .dialect = "winui3", .elements = &elements, .attribute_references = &.{"show.0"} });
    const manifest = CBytes.fromSlice(enc.buf.items);
    const page = CBytes.fromSlice("<StackPanel><TextBox Text=\"Ada\"/><PasswordBox Password=\"secret\"/></StackPanel>");

    for ([_]CBytes{ manifest, .{} }) |given| {
        const is_known = given.len > 0;
        var parsed: COwnedBytes = .{};
        try std.testing.expectEqual(Status.ok, crane_vml_parse(page, given, null, false, &parsed, null));
        defer crane_bytes_free(parsed);
        var dec = wire.Decoder.init(parsed.ptr.?[0..parsed.len]);
        var doc = try dec.readSubtreeNode(allocator);
        defer doc.deinit(allocator);
        const kids = doc.children[0].children;
        try std.testing.expectEqual(is_known, kids[0].control_state == .text);
        if (is_known) try std.testing.expectEqualStrings("Ada", kids[0].control_state.text.value);

        const request = try vss_engine.encodeResolveRequest(allocator, &.{
            .root = doc,
            .stylesheets = @constCast(&[_]vss_engine.StylesheetSource{.{
                .url = "",
                .body = "PasswordBox { tag(attr(Password, 1)); show(attr(Password)); }",
            }}),
            .capabilities = .{ .dialect = "winui3" },
        });
        defer allocator.free(request);
        var resolved: COwnedBytes = .{};
        try std.testing.expectEqual(Status.ok, crane_vss_resolve(CBytes.fromSlice(request), given, null, null, &resolved));
        defer crane_bytes_free(resolved);
        var result = try vss_engine.decodeResolveResult(allocator, resolved.ptr.?[0..resolved.len]);
        defer result.deinit(allocator);
        const expected: []const []const u8 = if (is_known)
            &.{ "tag(1)", "show(attr(Password))" }
        else
            &.{ "tag(\"secret\")", "show(\"secret\")" };
        try std.testing.expect(types.stringSliceEql(expected, result.style_table));
    }

    const broken = [_]CBytes{
        CBytes.fromSlice("BAD!"),
        CBytes.fromSlice(enc.buf.items[0 .. enc.buf.items.len - 1]),
        .{ .ptr = null, .len = 1 },
    };
    for (broken) |given| {
        var out: COwnedBytes = .{};
        try std.testing.expectEqual(Status.invalid_argument, crane_vml_parse(page, given, null, false, &out, null));
        try std.testing.expectEqual(@as(usize, 0), out.len);
    }
}

test "C ABI: DialectManifest registration, query, JSON inspection, and error codes" {
    const allocator = std.testing.allocator;
    const opts = MockHostOptions{
        .struct_size = @sizeOf(MockHostOptions),
        .mode = 0,
        .dialect = CBytes.fromSlice("swiftui"),
        .on_event = null,
        .event_ctx = null,
    };
    const host = crane_mock_host_create(&opts).?;
    defer crane_mock_host_destroy(host);
    try std.testing.expectEqual(Status.ok, crane_mock_host_start(host));

    // Null host / bad wire magic
    try std.testing.expectEqual(Status.invalid_argument, crane_mock_host_register_dialect_manifest(null, .{}, null));
    try std.testing.expectEqual(Status.parse_failed, crane_mock_host_register_dialect_manifest(host, CBytes.fromSlice("BAD!"), null));

    // Invalid manifest (reserved lowercase envelope tags "vml" and "link") -> invalid_argument
    {
        var enc = wire.Encoder.init(allocator);
        defer enc.deinit();
        var bad_elems = [_]types.ElementDefinitionSpec{.{ .tag_name = "vml" }};
        const bad_m = types.DialectManifest{ .dialect = "swiftui", .elements = &bad_elems };
        try enc.writeDialectManifest(&bad_m);
        try std.testing.expectEqual(
            Status.invalid_argument,
            crane_mock_host_register_dialect_manifest(host, CBytes.fromSlice(enc.buf.items), null),
        );
    }
    {
        var enc = wire.Encoder.init(allocator);
        defer enc.deinit();
        var bad_elems = [_]types.ElementDefinitionSpec{.{ .tag_name = "link" }};
        const bad_m = types.DialectManifest{ .dialect = "swiftui", .elements = &bad_elems };
        try enc.writeDialectManifest(&bad_m);
        try std.testing.expectEqual(
            Status.invalid_argument,
            crane_mock_host_register_dialect_manifest(host, CBytes.fromSlice(enc.buf.items), null),
        );
    }

    // A form control that says its value in another way -> invalid_argument, and why
    {
        var enc = wire.Encoder.init(allocator);
        defer enc.deinit();
        var bad_elems = [_]types.ElementDefinitionSpec{.{
            .tag_name = "Rating",
            .form_role = .control,
            .control_state_schema = .numeric,
            .value_attributes = &.{"stars"},
        }};
        const bad_m = types.DialectManifest{ .dialect = "swiftui", .elements = &bad_elems };
        try enc.writeDialectManifest(&bad_m);
        var why: COwnedBytes = .{};
        try std.testing.expectEqual(
            Status.invalid_argument,
            crane_mock_host_register_dialect_manifest(host, CBytes.fromSlice(enc.buf.items), &why),
        );
        defer crane_bytes_free(why);
        const text = why.ptr.?[0..why.len];
        try std.testing.expect(std.mem.indexOf(u8, text, "<Rating>") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "`valueAlias:`") != null);
    }

    // Valid manifest including PascalCase "Link" -> register, query (14), and wire_to_json (6)
    var enc = wire.Encoder.init(allocator);
    defer enc.deinit();
    var elems = [_]types.ElementDefinitionSpec{
        .{
            .tag_name = "Link",
            .observed_attributes = &.{"href"},
            .default_aria_role = "link",
        },
        .{
            .tag_name = "RatingBar",
            .observed_attributes = &.{ "value", "max" },
            .form_role = .control,
            .control_state_schema = .numeric,
            .default_aria_role = "slider",
            .template_slots = &.{"star"},
            .context_specific_modifiers = false,
            .js_properties = &.{"value"},
            .js_methods = &.{"clear"},
            .dispatched_events = &.{"change"},
        },
    };
    const manifest = types.DialectManifest{
        .dialect = "swiftui",
        .content_type = "text/swiftui+vml",
        .vss_media_type = "text/swiftui+vss",
        .elements = &elems,
        .modifiers = &.{"padding"},
        .native_functions = &.{"openSettings"},
        .capability_ids = &.{"biometrics"},
    };
    try enc.writeDialectManifest(&manifest);
    try std.testing.expectEqual(
        Status.ok,
        crane_mock_host_register_dialect_manifest(host, CBytes.fromSlice(enc.buf.items), null),
    );

    var queried: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_mock_host_query(host, 14, 0, &queried));
    defer crane_bytes_free(queried);
    try std.testing.expect(queried.len > 0);

    var json_out: COwnedBytes = .{};
    try std.testing.expectEqual(
        Status.ok,
        crane_wire_to_json(6, .{ .ptr = queried.ptr, .len = queried.len }, &json_out),
    );
    defer crane_bytes_free(json_out);
    const json_slice = json_out.ptr.?[0..json_out.len];
    try std.testing.expect(std.mem.indexOf(u8, json_slice, "\"tagName\":\"RatingBar\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_slice, "\"biometrics\"") != null);
}

test "C ABI: create_tab takes a profile, and set_sites limits what loads" {
    const allocator = std.testing.allocator;
    const host = crane_mock_host_create(null).?;
    defer crane_mock_host_destroy(host);
    try std.testing.expectEqual(Status.ok, crane_mock_host_start(host));

    var tab_id: types.TabID = 0;
    try std.testing.expectEqual(
        Status.parse_failed,
        crane_mock_host_create_tab(host, .{}, CBytes.fromSlice("\x01"), false, &tab_id),
    );
    try std.testing.expectEqual(@as(types.TabID, 0), tab_id);

    var enc = wire.Encoder.init(allocator);
    defer enc.deinit();
    var params = [_]types.KeyValue{.{ .key = "target", .value = "ios" }};
    try enc.writeClientProfile(&.{ .params = &params });
    try std.testing.expectEqual(
        Status.ok,
        crane_mock_host_create_tab(host, CBytes.fromSlice("https://app.example/"), CBytes.fromSlice(enc.buf.items), false, &tab_id),
    );
    var accept: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_mock_host_query(host, 5, tab_id, &accept));
    defer crane_bytes_free(accept);
    try std.testing.expectEqualStrings("text/swiftui+vml; target=ios", accept.ptr.?[0..accept.len]);

    enc.buf.clearRetainingCapacity();
    try enc.writeStrList(&.{"https://app.example"});
    crane_mock_host_set_sites(null, CBytes.fromSlice(enc.buf.items));
    crane_mock_host_set_sites(host, CBytes.fromSlice(enc.buf.items));
    try std.testing.expectEqual(
        Status.navigation_failed,
        crane_mock_host_load_vml(host, tab_id, CBytes.fromSlice("https://other.example/"), CBytes.fromSlice("<Text/>"), null),
    );

    var recorded: COwnedBytes = .{};
    try std.testing.expectEqual(Status.invalid_argument, crane_mock_host_query(host, 11, 0, &recorded));
}

test "C ABI: a page that comes back scrolls to the first row that the client has reported" {
    const Client = struct {
        commands: usize = 0,

        fn onEvent(ctx: ?*anyopaque, kind: u32, _: u64, payload: CBytes) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (kind != 1) return;
            var dec = wire.Decoder.init(payload.toSlice().?);
            var commit = dec.readRenderCommit(std.testing.allocator) catch return;
            defer commit.deinit(std.testing.allocator);
            for (commit.ops) |op| if (op == .scroll_into_view or op == .scroll_to) {
                self.commands += 1;
            };
        }
    };
    var client = Client{};
    const host = crane_mock_host_create(&.{
        .struct_size = @sizeOf(MockHostOptions),
        .mode = 0,
        .dialect = .{},
        .on_event = Client.onEvent,
        .event_ctx = &client,
    }).?;
    defer crane_mock_host_destroy(host);
    try std.testing.expectEqual(Status.ok, crane_mock_host_start(host));
    var tab: types.TabID = 0;
    try std.testing.expectEqual(Status.ok, crane_mock_host_create_tab(host, .{}, .{}, false, &tab));

    const g = crane_geometry_create();
    try std.testing.expectEqual(Status.invalid_argument, crane_mock_host_set_geometry(null, tab, g));
    try std.testing.expectEqual(Status.no_such_tab, crane_mock_host_set_geometry(host, 99, g));
    try std.testing.expectEqual(Status.ok, crane_mock_host_set_geometry(host, tab, g));
    defer crane_geometry_destroy(g);

    const load = struct {
        fn run(h: ?*mock_host.MockHost, tab_id: types.TabID, page: []const u8) !void {
            try std.testing.expectEqual(Status.ok, crane_mock_host_load_vml(h, tab_id, CBytes.fromSlice("https://app.example/"), CBytes.fromSlice(page), null));
        }
    }.run;
    try load(host, tab, "<List><Text/><Text/></List>");
    const tree = &host.tabs.getPtr(tab).?.page.tree;
    const list = tree.nodes.get(tree.root_id.?).?.child_ids.items[0];
    const row = tree.nodes.get(list).?.child_ids.items[1];
    const metrics = types.ScrollMetrics{ .offset_y = 50, .content_height = 900, .viewport_height = 100 };
    crane_geometry_update_scroll(g, list, metrics, true);
    for ([_]types.NodeID{ row, 0 }, 1..) |first_row, visits| {
        crane_geometry_update_first_row(g, list, first_row);
        try std.testing.expectEqual(first_row != 0, g.?.scrollOf(list).?.first_row != null);
        try load(host, tab, "<Text/>");
        crane_mock_host_go_history(host, tab, -1);
        crane_geometry_update_scroll(g, list, metrics, false);
        crane_mock_host_notify_layout_updated(host, tab);
        try std.testing.expectEqual(visits, client.commands);
    }
    crane_geometry_update_scroll(null, list, metrics, true);
    crane_geometry_update_first_row(null, list, row);
}

test "C ABI: a page calls and the client answers, and tests emit every new event" {
    const Client = struct {
        call_events: usize = 0,
        open_events: usize = 0,
        measure_events: usize = 0,
        hover_events: usize = 0,
        broken_events: usize = 0,
        answers: usize = 0,
        destroyed: usize = 0,

        fn onEvent(ctx: ?*anyopaque, kind: u32, _: u64, payload: CBytes) callconv(.c) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (kind) {
                1 => if (std.mem.eql(u8, payload.toSlice().?, "BAD!")) {
                    s.broken_events += 1;
                },
                8 => s.open_events += 1,
                9 => s.call_events += 1,
                10 => s.measure_events += 1,
                12 => s.hover_events += 1,
                else => {},
            }
        }

        fn onAnswer(ctx: ?*anyopaque, call_id: u64, response: CBytes) callconv(.c) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            if (call_id == 5 and response.len == 9) s.answers += 1;
        }

        fn onDestroy(ctx: ?*anyopaque) callconv(.c) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.destroyed += 1;
        }
    };
    var client = Client{};
    const host = crane_mock_host_create(&.{
        .struct_size = @sizeOf(MockHostOptions),
        .mode = 1,
        .dialect = CBytes.fromSlice("swiftui"),
        .on_event = Client.onEvent,
        .event_ctx = &client,
    }).?;
    try std.testing.expectEqual(Status.ok, crane_mock_host_start(host));
    var tab_id: types.TabID = 0;
    try std.testing.expectEqual(Status.ok, crane_mock_host_create_tab(host, .{}, .{}, false, &tab_id));

    crane_mock_host_set_call_hook(null, Client.onAnswer, &client, Client.onDestroy);
    try std.testing.expectEqual(@as(usize, 1), client.destroyed);
    crane_mock_host_set_call_hook(host, Client.onAnswer, &client, Client.onDestroy);

    var enc = wire.Encoder.init(std.testing.allocator);
    defer enc.deinit();
    try enc.writeCall(&.{ .id = 5, .tab_id = tab_id, .target = "deleteDraft", .argument_json = "{}" });
    crane_mock_host_emit_call(host, CBytes.fromSlice(enc.buf.items));
    crane_mock_host_emit_call(null, CBytes.fromSlice(enc.buf.items));
    try std.testing.expectEqual(@as(usize, 1), client.call_events);

    const answer = CBytes.fromSlice("\x00\x04\x00\x00\x00null");
    crane_mock_host_respond_call(null, 5, answer);
    crane_mock_host_respond_call(host, 5, answer);
    crane_mock_host_respond_call(host, 5, answer);
    try std.testing.expectEqual(@as(usize, 1), client.answers);

    crane_mock_host_emit_measure(host, tab_id, 2);
    crane_mock_host_emit_measure(host, tab_id, 3); // No such mode.
    crane_mock_host_emit_measure(null, tab_id, 1);
    crane_mock_host_emit_hover(host, tab_id, true);
    crane_mock_host_emit_hover(null, tab_id, true);
    enc.buf.clearRetainingCapacity();
    try enc.writeOpenURL(&.{ .tab_id = tab_id, .url = "https://other.example/", .target = .browser, .has_user_activation = true });
    crane_mock_host_emit_open_url(host, CBytes.fromSlice(enc.buf.items));
    crane_mock_host_emit_open_url(null, CBytes.fromSlice(enc.buf.items));
    try std.testing.expectEqual(@as(usize, 1), client.measure_events);
    try std.testing.expectEqual(@as(usize, 1), client.hover_events);
    try std.testing.expectEqual(@as(usize, 1), client.open_events);

    crane_mock_host_emit_commit(host, CBytes.fromSlice("BAD!"));
    crane_mock_host_emit_event(null, 1, tab_id, CBytes.fromSlice("BAD!"));
    try std.testing.expectEqual(@as(usize, 0), client.broken_events);
    crane_mock_host_emit_event(host, 1, tab_id, CBytes.fromSlice("BAD!"));
    try std.testing.expectEqual(@as(usize, 1), client.broken_events);

    const no_ops = CBytes.fromSlice("\x00\x00\x00\x00");
    var commit_wire: COwnedBytes = .{};
    try std.testing.expectEqual(
        Status.ok,
        crane_mock_host_emit_ops(host, tab_id, no_ops, CBytes.fromSlice(".bouncy"), false, 0, &commit_wire),
    );
    defer crane_bytes_free(commit_wire);
    var json: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_wire_to_json(2, .{ .ptr = commit_wire.ptr, .len = commit_wire.len }, &json));
    defer crane_bytes_free(json);
    try std.testing.expect(std.mem.indexOf(u8, json.ptr.?[0..json.len], "\"animation\":\".bouncy\"") != null);

    crane_mock_host_set_call_hook(host, null, null, null);
    try std.testing.expectEqual(@as(usize, 2), client.destroyed);
    crane_mock_host_destroy(host);
}

test "C ABI: a form is sent, a server answers, and a test stands in for the scripts of the page" {
    const allocator = std.testing.allocator;
    const Site = struct {
        log: std.ArrayList(u8) = .empty,
        cancels: bool = true,
        destroyed: usize = 0,

        fn onRequest(ctx: ?*anyopaque, request_wire: CBytes) callconv(.c) COwnedBytes {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var dec = wire.Decoder.init(request_wire.toSlice().?);
            var request = dec.readRouteRequest(allocator) catch return .{};
            defer request.deinit(allocator);
            self.log.print(allocator, "{s} {s} {s} {s}\n", .{ request.method, request.url, request.content_type orelse "-", request.body }) catch return .{};
            const page: types.RouteResponse = if (request.body.len > 0)
                .{ .status = 422, .body = "<Text>Who are you?</Text>" }
            else
                .{ .body = "<WebForm method=\"post\"><TextField name=\"name\" text=\"Ada\"/><Button type=\"submit\" name=\"go\" value=\"1\"/></WebForm>" };
            return ownedFromSlice(mock_host.encodeRouteResponse(lock.global_allocator, &page) catch return .{});
        }

        fn onEvent(ctx: ?*anyopaque, _: types.TabID, event_wire: CBytes) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var dec = wire.Decoder.init(event_wire.toSlice().?);
            var event = dec.readPageEvent(allocator) catch return false;
            defer event.deinit(allocator);
            self.log.print(allocator, "{s} {?d}\n", .{ event.name, event.submitter }) catch {};
            return self.cancels and std.mem.eql(u8, event.name, "submit");
        }

        fn onDestroy(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.destroyed += 1;
        }

        fn run(host: ?*mock_host.MockHost, tab_id: types.TabID, node_id: types.NodeID, name: []const u8, arguments: []const []const u8) !types.CallResponse {
            var enc = wire.Encoder.init(allocator);
            defer enc.deinit();
            try enc.writeStrList(arguments);
            var out: COwnedBytes = .{};
            defer crane_bytes_free(out);
            try std.testing.expectEqual(Status.ok, crane_mock_host_run_script(host, tab_id, node_id, .fromSlice(name), .fromSlice(enc.buf.items), &out));
            var dec = wire.Decoder.init(out.ptr.?[0..out.len]);
            return dec.readCallResponse(allocator);
        }
    };
    var site = Site{};
    defer site.log.deinit(allocator);
    const host = crane_mock_host_create(&.{ .struct_size = @sizeOf(MockHostOptions), .mode = 0, .dialect = .fromSlice("swiftui"), .on_event = null, .event_ctx = null }).?;
    defer crane_mock_host_destroy(host);
    try std.testing.expectEqual(Status.ok, crane_mock_host_start(host));
    try host.registerDialectManifest(&vml_custom_elements.test_manifest);
    try std.testing.expectEqual(Status.ok, crane_mock_host_register_dynamic_route(host, .fromSlice("/hi"), Site.onRequest, &site, null, false));
    crane_mock_host_set_event_hook(null, Site.onEvent, &site, Site.onDestroy);
    try std.testing.expectEqual(1, site.destroyed);
    crane_mock_host_set_event_hook(host, Site.onEvent, &site, Site.onDestroy);
    var tab_id: types.TabID = 0;
    try std.testing.expectEqual(Status.ok, crane_mock_host_create_tab(host, .fromSlice("https://fyre.local/hi"), .{}, false, &tab_id));

    // The IDs follow the order of the page, and the first one is the document.
    const form, const field, const button = .{ 2, 3, 4 };
    var answer = try Site.run(host, tab_id, field, "value", &.{"Grace"});
    answer.deinit(allocator);
    answer = try Site.run(host, tab_id, field, "value", &.{});
    try std.testing.expectEqualStrings("\"Grace\"", answer.value);
    answer.deinit(allocator);
    answer = try Site.run(host, tab_id, form, "requestSubmit", &.{"999"});
    try std.testing.expectEqualStrings("TypeError", answer.@"error".name);
    answer.deinit(allocator);

    // The first time, a script cancels the event.
    for ([_]bool{ true, false }) |cancels| {
        site.cancels = cancels;
        try std.testing.expectEqual(Status.ok, crane_mock_host_run_script(host, tab_id, button, .fromSlice("click"), .{}, null));
    }
    try std.testing.expectEqualStrings(
        \\GET https://fyre.local/hi - 
        \\load null
        \\click null
        \\submit 4
        \\click null
        \\submit 4
        \\formdata null
        \\beforeunload null
        \\POST https://fyre.local/hi application/x-www-form-urlencoded name=Grace&go=1
        \\load null
        \\
    , site.log.items);
    var page: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_mock_host_query(host, 3, tab_id, &page));
    defer crane_bytes_free(page);
    try std.testing.expect(std.mem.indexOf(u8, page.ptr.?[0..page.len], "Who are you?") != null);

    try std.testing.expectEqual(Status.invalid_argument, crane_mock_host_run_script(null, tab_id, form, .fromSlice("reset"), .{}, null));
    try std.testing.expectEqual(Status.invalid_argument, crane_mock_host_run_script(host, tab_id, form, .fromSlice("focus"), .{}, null));
    try std.testing.expectEqual(Status.parse_failed, crane_mock_host_run_script(host, tab_id, form, .fromSlice("reset"), .fromSlice("BAD!"), null));
    crane_mock_host_set_event_hook(host, null, null, null);
    try std.testing.expectEqual(2, site.destroyed);
}

test "C ABI: a page asks before the user leaves it, and a script closes its window" {
    const Client = struct {
        question: u64 = 0,
        can_ask: i32 = -1,
        pages: usize = 0,
        is_gone: bool = false,

        fn onEvent(ctx: ?*anyopaque, kind: u32, _: u64, payload: CBytes) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var dec = wire.Decoder.init(payload.toSlice().?);
            switch (kind) {
                2 => self.pages += 1,
                3 => self.question = dec.readU64() catch 0,
                15 => self.can_ask = (dec.readBeforeUnload() catch unreachable).entry_index,
                16 => self.is_gone = true,
                else => {},
            }
        }
    };
    var client = Client{};
    const host = crane_mock_host_create(&.{ .struct_size = @sizeOf(MockHostOptions), .mode = 0, .dialect = CBytes.fromSlice("swiftui"), .on_event = Client.onEvent, .event_ctx = &client });
    defer crane_mock_host_destroy(host);
    _ = crane_mock_host_start(host);
    var tab_id: types.TabID = 0;
    try std.testing.expectEqual(Status.ok, crane_mock_host_create_tab(host, .{}, .{}, true, &tab_id));
    for ([_][]const u8{ "https://app.example/", "https://app.example/form" }) |url| {
        try std.testing.expectEqual(Status.ok, crane_mock_host_load_vml(host, tab_id, .fromSlice(url), .fromSlice("<Text/>"), null));
    }

    var enc = wire.Encoder.init(std.testing.allocator);
    defer enc.deinit();
    try enc.writeStrList(&.{ "beforeunload", "preventDefault" });
    try std.testing.expectEqual(Status.ok, crane_mock_host_run_script(host, tab_id, 0, .fromSlice("addEventListener"), .fromSlice(enc.buf.items), null));
    var key = wire.Encoder.init(std.testing.allocator);
    defer key.deinit();
    try key.writeInputEvent(&.{ .key = .{ .node_id = null, .key = "a", .code = "KeyA", .is_down = true, .modifiers = 0 } });
    crane_mock_host_dispatch_input(host, tab_id, .fromSlice(key.buf.items));
    try std.testing.expectEqual(1, client.can_ask);

    const answer = struct {
        fn run(h: ?*mock_host.MockHost, id: u64, comptime is_accepted: bool) void {
            crane_mock_host_respond_dialog(h, id, .fromSlice(if (is_accepted) "\x01\x00" else "\x00\x00"));
        }
    }.run;
    crane_mock_host_go_history(host, tab_id, -1);
    try std.testing.expect(client.question != 0);
    answer(host, client.question, false);
    // The two pages, and the one that stays
    try std.testing.expectEqual(3, client.pages);
    crane_mock_host_dispatch_input(host, tab_id, .fromSlice(key.buf.items));
    try std.testing.expectEqual(Status.ok, crane_mock_host_run_script(host, tab_id, 0, .fromSlice("window.close"), .{}, null));
    try std.testing.expect(!client.is_gone);
    answer(host, client.question, true);
    try std.testing.expect(client.is_gone);
    try std.testing.expectEqual(Status.no_such_tab, crane_mock_host_load_vml(host, tab_id, .fromSlice("/"), .fromSlice("<Text/>"), null));
}

test "C ABI: a client saves a tab, and opens it again in the next engine" {
    const Engine = struct {
        fn start(mode: u32) !struct { ?*mock_host.MockHost, types.TabID } {
            const host = crane_mock_host_create(&.{ .struct_size = @sizeOf(MockHostOptions), .mode = mode, .dialect = CBytes.fromSlice("swiftui"), .on_event = null, .event_ctx = null });
            _ = crane_mock_host_start(host);
            for ([_][]const u8{ "/one", "/two" }) |path| _ = crane_mock_host_register_route(host, .fromSlice(path), .fromSlice("<Text/>"), false);
            var tab_id: types.TabID = 0;
            try std.testing.expectEqual(Status.ok, crane_mock_host_create_tab(host, .{}, .{}, true, &tab_id));
            return .{ host, tab_id };
        }
        /// The place in front, the index of the first entry, and all addresses
        fn expectHistory(host: ?*mock_host.MockHost, tab_id: types.TabID, current: i32, first: i32, urls: []const []const u8) !void {
            var found: COwnedBytes = .{};
            try std.testing.expectEqual(Status.ok, crane_mock_host_query(host, 4, tab_id, &found));
            defer crane_bytes_free(found);
            var dec = wire.Decoder.init(found.ptr.?[0..found.len]);
            try std.testing.expectEqual(current, try dec.readI32());
            try std.testing.expectEqual(first, try dec.readI32());
            try std.testing.expectEqual(urls.len, try dec.readU32());
            for (urls) |url| try std.testing.expectEqualStrings(url, try dec.readStrBorrowed());
        }
    };
    const one, const two = .{ "https://app.example/one", "https://app.example/two" };
    const old, const old_tab = try Engine.start(0);
    defer crane_mock_host_destroy(old);
    var saved: COwnedBytes = undefined;
    // There is nothing to save yet.
    try std.testing.expectEqual(Status.ok, crane_mock_host_save_tab(old, old_tab, 65536, &saved));
    try std.testing.expectEqual(0, saved.len);
    for ([_][]const u8{ one, two }) |url| crane_mock_host_navigate(old, old_tab, .fromSlice(url), 1);
    try std.testing.expectEqual(Status.ok, crane_mock_host_save_tab(old, old_tab, 65536, &saved));
    defer crane_bytes_free(saved);
    const bytes = saved.ptr.?[0..saved.len];

    const new, const new_tab = try Engine.start(0);
    defer crane_mock_host_destroy(new);
    try std.testing.expectEqual(Status.ok, crane_mock_host_restore_tab(new, new_tab, .fromSlice(bytes), .{}));
    try Engine.expectHistory(new, new_tab, 1, 0, &.{ one, two });
    crane_mock_host_go_history(new, new_tab, -1);
    try Engine.expectHistory(new, new_tab, 0, 0, &.{ one, two });

    try std.testing.expectEqual(Status.parse_failed, crane_mock_host_restore_tab(new, new_tab, .fromSlice(bytes[1..]), .{}));
    try std.testing.expectEqual(Status.parse_failed, crane_mock_host_restore_tab(new, new_tab, .{}, .{}));
    try std.testing.expectEqual(Status.invalid_argument, crane_mock_host_restore_tab(new, new_tab, .fromSlice(bytes), .fromSlice("nowhere")));
    try std.testing.expectEqual(Status.no_such_tab, crane_mock_host_restore_tab(new, 99, .fromSlice(bytes), .{}));
    try std.testing.expectEqual(Status.invalid_argument, crane_mock_host_restore_tab(null, new_tab, .fromSlice(bytes), .{}));
    try Engine.expectHistory(new, new_tab, 0, 0, &.{ one, two });
    var nothing: COwnedBytes = undefined;
    for ([_]Status{
        crane_mock_host_save_tab(new, 99, 65536, &nothing),
        crane_mock_host_save_tab(null, new_tab, 65536, &nothing),
        crane_mock_host_save_tab(new, new_tab, 65536, null),
    }, [_]Status{ .no_such_tab, .invalid_argument, .invalid_argument }) |status, expected| try std.testing.expectEqual(expected, status);
    try std.testing.expectEqual(null, nothing.ptr);

    // In the programmatic mode, a test sees what the client has asked for.
    const other, const other_tab = try Engine.start(1);
    defer crane_mock_host_destroy(other);
    try std.testing.expectEqual(Status.ok, crane_mock_host_restore_tab(other, other_tab, .fromSlice("abc"), .fromSlice("entry-2")));
    var asked: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_mock_host_query(other, 7, 0, &asked));
    defer crane_bytes_free(asked);
    var dec = wire.Decoder.init(asked.ptr.?[0..asked.len]);
    try std.testing.expectEqual(1, try dec.readU32());
    try std.testing.expectEqual(other_tab, try dec.readU64());
    try std.testing.expectEqual(8, try dec.readU8());
    try std.testing.expectEqualStrings("abc", try dec.readBytesBorrowed());
    try std.testing.expectEqualStrings("entry-2", try dec.readStrBorrowed());
    try dec.expectEnd();
}

test "C ABI: a page comes back from outside of the history, and the client can forget it" {
    const host = crane_mock_host_create(&.{ .struct_size = @sizeOf(MockHostOptions), .mode = 0, .dialect = CBytes.fromSlice("swiftui"), .on_event = null, .event_ctx = null });
    defer crane_mock_host_destroy(host);
    _ = crane_mock_host_start(host);
    var tab_id: types.TabID = 0;
    try std.testing.expectEqual(Status.ok, crane_mock_host_create_tab(host, .{}, .{}, true, &tab_id));
    const inbox_url, const profile_url, const mail_url = .{ "https://app.example/inbox", "https://app.example/profile", "https://app.example/mail" };
    const open = struct {
        fn run(h: ?*mock_host.MockHost, id: types.TabID, url: []const u8) !void {
            try std.testing.expectEqual(Status.ok, crane_mock_host_load_vml(h, id, .fromSlice(url), .fromSlice("<Text/>"), null));
        }
    }.run;
    for ([_][]const u8{ inbox_url, profile_url, "https://app.example/password" }) |url| try open(host, tab_id, url);
    const tab = host.?.tabs.getPtr(tab_id).?;
    const inbox, const profile = .{ tab.history.items[0].key, tab.history.items[1].key };

    // The user goes back in the settings by one page, goes to the inbox, and opens a mail.
    var left = wire.Encoder.init(std.testing.allocator);
    defer left.deinit();
    try left.writeStrList(&.{tab.history.items[2].key});
    crane_mock_host_return_to_entry(host, tab_id, .fromSlice(profile), .fromSlice(profile_url), .fromSlice(left.buf.items));
    try std.testing.expectEqual(1, tab.currentEntry());
    crane_mock_host_return_to_entry(host, tab_id, .fromSlice(inbox), .fromSlice(inbox_url), .{});
    try open(host, tab_id, mail_url);
    try std.testing.expectEqual(1, tab.outside.items.len);
    crane_mock_host_return_to_entry(host, tab_id, .fromSlice(profile), .fromSlice(profile_url), .{});
    try std.testing.expectEqual(2, tab.currentEntry());
    try std.testing.expectEqualStrings(profile, tab.history.items[2].key);

    crane_mock_host_return_to_entry(host, tab_id, .fromSlice(inbox), .fromSlice(inbox_url), .{});
    crane_mock_host_forget_entry(host, tab_id, .fromSlice(profile));
    try open(host, tab_id, "https://app.example/other");
    // Without what they need, the functions do nothing.
    crane_mock_host_return_to_entry(host, tab_id, .fromSlice(inbox), .fromSlice(inbox_url), .fromSlice("wrong"));
    crane_mock_host_return_to_entry(null, tab_id, .fromSlice(inbox), .fromSlice(inbox_url), .{});
    crane_mock_host_forget_entry(host, tab_id, .{});
    crane_mock_host_forget_entry(null, tab_id, .fromSlice(inbox));
    try std.testing.expectEqual(1, tab.currentEntry());
    try std.testing.expectEqual(1, tab.outside.items.len);
    try std.testing.expectEqualStrings(mail_url, tab.outside.items[0].url);
}

test "C ABI: a server sends a file in pieces, and the client says where it goes" {
    const allocator = std.testing.allocator;
    const App = struct {
        request: u64 = 0,
        file: u64 = 0,
        received: u64 = 0,
        state: types.FileState = .loading,

        fn onRequest(ctx: ?*anyopaque, request_wire: CBytes) callconv(.c) COwnedBytes {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var dec = wire.Decoder.init(request_wire.toSlice().?);
            self.request = dec.readU64() catch return .{};
            const answer = types.RouteResponse{ .content_type = "text/csv", .body = "a,", .ending = .more_follows };
            return ownedFromSlice(mock_host.encodeRouteResponse(lock.global_allocator, &answer) catch return .{});
        }

        fn onEvent(ctx: ?*anyopaque, kind: u32, _: u64, payload: CBytes) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var dec = wire.Decoder.init(payload.toSlice().?);
            switch (kind) {
                17 => self.file = dec.readU64() catch 0,
                18 => {
                    const progress = dec.readFileProgress() catch return;
                    self.received = progress.received;
                    self.state = progress.state;
                },
                else => {},
            }
        }

        fn respond(host: ?*mock_host.MockHost, id: u64, path: ?[]const u8) !void {
            var enc = wire.Encoder.init(allocator);
            defer enc.deinit();
            try enc.writeFileResponse(&.{ .path = path });
            crane_mock_host_respond_file(host, id, .fromSlice(enc.buf.items));
        }
    };
    var folder = std.testing.tmpDir(.{});
    defer folder.cleanup();
    const root = try folder.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const path = try std.fs.path.join(allocator, &.{ root, "1" });
    defer allocator.free(path);

    var app = App{};
    const host = crane_mock_host_create(&.{ .struct_size = @sizeOf(MockHostOptions), .mode = 0, .dialect = .fromSlice("swiftui"), .on_event = App.onEvent, .event_ctx = &app });
    defer crane_mock_host_destroy(host);
    _ = crane_mock_host_start(host);
    try std.testing.expectEqual(Status.ok, crane_mock_host_register_dynamic_route(host, .fromSlice("/list"), App.onRequest, &app, null, false));
    var tab_id: types.TabID = 0;
    try std.testing.expectEqual(Status.ok, crane_mock_host_create_tab(host, .fromSlice("https://app.example/list"), .{}, false, &tab_id));
    try std.testing.expectEqual(.later, crane_mock_host_send_body(host, app.request, .fromSlice("b"), 1));
    crane_mock_host_respond_file(host, app.file, .fromSlice("BAD!"));
    try App.respond(host, app.file, path);
    try std.testing.expectEqual(2, app.received);
    try std.testing.expectEqual(.closed, crane_mock_host_send_body(host, app.request, .fromSlice("b"), 3));
    try std.testing.expectEqual(.sent, crane_mock_host_send_body(host, app.request, .fromSlice("x"), 2));
    try std.testing.expectEqual(.broken_off, app.state);
    crane_mock_host_retry_file(host, app.file);
    try std.testing.expectEqual(.sent, crane_mock_host_send_body(host, app.request, .fromSlice("b"), 0));
    try std.testing.expectEqual(.complete, app.state);
    try std.testing.expectEqual(.closed, crane_mock_host_send_body(host, app.request, .fromSlice("c"), 0));
    const content = try folder.dir.readFileAlloc(std.testing.io, "1", allocator, .unlimited);
    defer allocator.free(content);
    try std.testing.expectEqualStrings("a,b", content);

    // The next one finds a full disk, and another one is not wanted.
    crane_mock_host_set_disk_space(host, 1);
    crane_mock_host_navigate(host, tab_id, .fromSlice("https://app.example/list"), 0);
    try App.respond(host, app.file, "/");
    try std.testing.expectEqual(.cannot_be_written, app.state);
    crane_mock_host_navigate(host, tab_id, .fromSlice("https://app.example/list"), 0);
    try App.respond(host, app.file, null);
    var answers: COwnedBytes = .{};
    try std.testing.expectEqual(Status.ok, crane_mock_host_query(host, 16, 0, &answers));
    defer crane_bytes_free(answers);
    var dec = wire.Decoder.init(answers.ptr.?[0..answers.len]);
    try std.testing.expectEqual(4, try dec.readU32());
    for ([_]?[]const u8{ path, null, "/", null }, [_]bool{ false, true, false, false }) |expected, is_retry| {
        _ = try dec.readU64();
        try std.testing.expectEqual(is_retry, try dec.readBool());
        var response = try dec.readFileResponse(allocator);
        defer response.deinit(allocator);
        try std.testing.expectEqualDeep(expected, response.path);
    }
}

test "C ABI: a page gets its files, also from a server that answers later" {
    const allocator = std.testing.allocator;
    const App = struct {
        request: u64 = 0,
        image: std.ArrayList(u8) = .empty,
        is_complete: bool = false,

        fn onRequest(ctx: ?*anyopaque, request_wire: CBytes) callconv(.c) COwnedBytes {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var dec = wire.Decoder.init(request_wire.toSlice().?);
            self.request = dec.readU64() catch return .{};
            return ownedFromSlice(mock_host.encodeRouteResponse(lock.global_allocator, &.{ .ending = .later }) catch return .{});
        }

        fn onEvent(ctx: ?*anyopaque, kind: u32, _: u64, payload: CBytes) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (kind != 21) return;
            var dec = wire.Decoder.init(payload.toSlice().?);
            var event = dec.readResourceEvent(allocator) catch return;
            defer event.deinit(allocator);
            switch (event.part) {
                .bytes => |bytes| self.image.appendSlice(allocator, bytes) catch {},
                .end => self.is_complete = event.id == 7,
                else => {},
            }
        }

        fn answer(host: ?*mock_host.MockHost, number: u64, response: types.RouteResponse) !@import("files.zig").Sent {
            const bytes = try mock_host.encodeRouteResponse(allocator, &response);
            defer allocator.free(bytes);
            return crane_mock_host_send_answer(host, number, .fromSlice(bytes));
        }
    };
    var app = App{};
    defer app.image.deinit(allocator);
    const host = crane_mock_host_create(&.{ .struct_size = @sizeOf(MockHostOptions), .mode = 0, .dialect = .fromSlice("swiftui"), .on_event = App.onEvent, .event_ctx = &app });
    defer crane_mock_host_destroy(host);
    _ = crane_mock_host_start(host);
    try std.testing.expectEqual(Status.ok, crane_mock_host_register_dynamic_route(host, .fromSlice("*"), App.onRequest, &app, null, false));
    var tab_id: types.TabID = 0;
    try std.testing.expectEqual(Status.ok, crane_mock_host_create_tab(host, .fromSlice("https://app.example/"), .{}, false, &tab_id));
    try std.testing.expectEqual(.sent, try App.answer(host, app.request, .{ .body = "<AsyncImage/>" }));

    var enc = wire.Encoder.init(allocator);
    defer enc.deinit();
    try enc.writeResourceRequest(&.{ .id = 7, .node_id = 2, .kind = .image, .url = "logo.png" });
    const wanted = CBytes.fromSlice(enc.buf.items);
    try std.testing.expectEqual(Status.ok, crane_mock_host_load_resource(host, tab_id, wanted));
    try std.testing.expectEqual(Status.invalid_argument, crane_mock_host_load_resource(host, tab_id, wanted));
    try std.testing.expectEqual(.sent, try App.answer(host, app.request, .{ .content_type = "image/png", .body = "p", .ending = .more_follows }));
    try std.testing.expectEqual(.closed, try App.answer(host, app.request, .{}));
    try std.testing.expectEqual(.sent, crane_mock_host_send_body(host, app.request, .fromSlice("ng"), 0));
    try std.testing.expectEqualStrings("png", app.image.items);
    try std.testing.expect(app.is_complete);

    try std.testing.expectEqual(Status.ok, crane_mock_host_load_resource(host, tab_id, wanted));
    crane_mock_host_cancel_resource(host, 7);
    try std.testing.expectEqual(.closed, crane_mock_host_send_answer(host, app.request, .{}));
    var urls = wire.Encoder.init(allocator);
    defer urls.deinit();
    try urls.writeStrList(&.{ "1.png", "http://cdn.example/2.png" });
    const list = CBytes.fromSlice(urls.buf.items);
    var answers: COwnedBytes = undefined;
    try std.testing.expectEqual(Status.ok, crane_mock_host_check_resources(host, tab_id, 2, 0, .fromSlice("https://cdn.example/images/"), list, &answers));
    try std.testing.expectEqualSlices(u8, &.{ 1, 0 }, answers.ptr.?[0..answers.len]);
    crane_bytes_free(answers);
    // After an error, there is no answer.
    for ([_]Status{
        crane_mock_host_check_resources(host, 99, 2, 0, .{}, list, &answers),
        crane_mock_host_check_resources(null, tab_id, 2, 0, .{}, list, &answers),
        crane_mock_host_check_resources(host, tab_id, 2, 5, .{}, list, &answers),
        crane_mock_host_check_resources(host, tab_id, 2, 0, .{}, .fromSlice("BAD!"), &answers),
        crane_mock_host_check_resources(host, tab_id, 2, 0, .{}, list, null),
    }, 0..) |status, i| try std.testing.expectEqual(if (i == 0) Status.no_such_tab else Status.invalid_argument, status);
    try std.testing.expectEqual(null, answers.ptr);
    var frame: COwnedBytes = undefined;
    try std.testing.expectEqual(Status.ok, crane_mock_host_web_frame(host, tab_id, 2, .fromSlice("/help"), &frame));
    try std.testing.expectEqualStrings("\x18\x00\x00\x00https://app.example/help\x00\x00\x00\x00\x00\x00\x00\x00", frame.ptr.?[0..frame.len]);
    crane_bytes_free(frame);
    try std.testing.expectEqual(Status.ok, crane_mock_host_web_frame(host, tab_id, 2, .fromSlice("http://parcels.example/"), &frame));
    try std.testing.expectEqual(null, frame.ptr);
    try std.testing.expectEqual(Status.no_such_tab, crane_mock_host_web_frame(host, 99, 2, .fromSlice("/help"), &frame));
    try std.testing.expectEqual(Status.invalid_argument, crane_mock_host_web_frame(null, tab_id, 2, .fromSlice("/help"), &frame));
    try std.testing.expectEqual(Status.invalid_argument, crane_mock_host_web_frame(host, tab_id, 2, .fromSlice("/help"), null));
    // Without what they need, the functions do nothing.
    crane_mock_host_cancel_resource(null, 7);
    try std.testing.expectEqual(.closed, crane_mock_host_send_answer(null, 1, .{}));
    try std.testing.expectEqual(Status.no_such_tab, crane_mock_host_load_resource(host, 99, wanted));
    try std.testing.expectEqual(Status.invalid_argument, crane_mock_host_load_resource(null, tab_id, wanted));
    const trailing = try std.mem.concat(allocator, u8, &.{ enc.buf.items, "\x00" });
    defer allocator.free(trailing);
    for ([_][]const u8{ "", "BAD!", trailing }) |wrong| {
        try std.testing.expectEqual(Status.invalid_argument, crane_mock_host_load_resource(host, tab_id, .fromSlice(wrong)));
    }
    crane_mock_host_shutdown(host);
    try std.testing.expectEqual(Status.shutdown, crane_mock_host_load_resource(host, tab_id, wanted));
}

test "C ABI: DevTools & MCP start/stop, CRANE_QUERY_DEVTOOLS_INFO, and shutdown auto-stop" {
    const allocator = std.testing.allocator;
    const opts = MockHostOptions{
        .struct_size = @sizeOf(MockHostOptions),
        .mode = 0,
        .dialect = CBytes.fromSlice("swiftui"),
        .on_event = null,
        .event_ctx = null,
    };
    const host = crane_mock_host_create(&opts).?;
    defer crane_mock_host_destroy(host);
    try std.testing.expectEqual(Status.ok, crane_mock_host_start(host));

    // Truncated options wire -> parse_failed
    var info_wire: COwnedBytes = .{};
    try std.testing.expectEqual(
        Status.parse_failed,
        crane_mock_host_start_devtools(host, CBytes.fromSlice(&[_]u8{1}), &info_wire),
    );

    // Start with MCP enabled
    var opt_enc = wire.Encoder.init(allocator);
    defer opt_enc.deinit();
    const dt_opts = types.DevToolsOptions{
        .enabled = true,
        .host = "127.0.0.1",
        .port = 9222,
        .enable_mcp = true,
        .mcp_port = 9223,
    };
    try opt_enc.writeDevToolsOptions(&dt_opts);

    try std.testing.expectEqual(
        Status.ok,
        crane_mock_host_start_devtools(host, CBytes.fromSlice(opt_enc.buf.items), &info_wire),
    );
    defer crane_bytes_free(info_wire);

    {
        var dec = wire.Decoder.init(info_wire.ptr.?[0..info_wire.len]);
        var info = try dec.readDevToolsInfo(allocator);
        defer info.deinit(allocator);
        try std.testing.expect(info.active);
        try std.testing.expectEqualStrings("ws://127.0.0.1:9222/devtools/page/1", info.inspector_url);
        try std.testing.expectEqualStrings("http://127.0.0.1:9222/", info.frontend_url);
        try std.testing.expectEqualStrings("http://127.0.0.1:9223/mcp", info.mcp_url);
        try std.testing.expectEqual(@as(u16, 9222), info.port);
    }

    // Query CRANE_QUERY_DEVTOOLS_INFO (15)
    {
        var q_out: COwnedBytes = .{};
        try std.testing.expectEqual(Status.ok, crane_mock_host_query(host, 15, 0, &q_out));
        defer crane_bytes_free(q_out);
        var dec = wire.Decoder.init(q_out.ptr.?[0..q_out.len]);
        var info = try dec.readDevToolsInfo(allocator);
        defer info.deinit(allocator);
        try std.testing.expect(info.active);
    }

    // Stop explicitly
    crane_mock_host_stop_devtools(host);
    {
        var q_out: COwnedBytes = .{};
        try std.testing.expectEqual(Status.ok, crane_mock_host_query(host, 15, 0, &q_out));
        defer crane_bytes_free(q_out);
        var dec = wire.Decoder.init(q_out.ptr.?[0..q_out.len]);
        var info = try dec.readDevToolsInfo(allocator);
        defer info.deinit(allocator);
        try std.testing.expect(!info.active);
    }

    // Start with NULL out_info_wire then shutdown -> auto-stopped & start returns shutdown
    try std.testing.expectEqual(
        Status.ok,
        crane_mock_host_start_devtools(host, CBytes.fromSlice(opt_enc.buf.items), null),
    );
    crane_mock_host_shutdown(host);
    {
        var q_out: COwnedBytes = .{};
        try std.testing.expectEqual(Status.ok, crane_mock_host_query(host, 15, 0, &q_out));
        defer crane_bytes_free(q_out);
        var dec = wire.Decoder.init(q_out.ptr.?[0..q_out.len]);
        var info = try dec.readDevToolsInfo(allocator);
        defer info.deinit(allocator);
        try std.testing.expect(!info.active);
    }
    try std.testing.expectEqual(
        Status.shutdown,
        crane_mock_host_start_devtools(host, CBytes.fromSlice(opt_enc.buf.items), null),
    );
}

test "C ABI: MockHostOptions forward-compatible struct_size >= minimum succeeds" {
    const FutureOpts = extern struct {
        base: MockHostOptions,
        future_flags: u64 = 0,
        future_reserved: u64 = 0,
    };
    const future = FutureOpts{
        .base = .{
            .struct_size = @sizeOf(FutureOpts),
            .mode = 0,
            .dialect = CBytes.fromSlice("swiftui"),
            .on_event = null,
            .event_ctx = null,
        },
    };
    const host = crane_mock_host_create(&future.base);
    try std.testing.expect(host != null);
    crane_mock_host_destroy(host);
}

test "the C header declares every exported function, with the same parameters" {
    @setEvalBranchQuota(200_000);
    const header = @import("crane_mock_header");
    const capi = @This();
    inline for (@typeInfo(capi).@"struct".decls) |decl| {
        if (comptime !std.mem.startsWith(u8, decl.name, "crane_")) continue;
        errdefer std.debug.print("{s}\n", .{decl.name});
        try std.testing.expect(@hasDecl(header, decl.name));
        const exported = @typeInfo(@TypeOf(@field(capi, decl.name))).@"fn";
        const declared = @typeInfo(@TypeOf(@field(header, decl.name))).@"fn";
        try std.testing.expectEqual(exported.params.len, declared.params.len);
        try expectSameLayout(exported.return_type.?, declared.return_type.?);
        inline for (exported.params, declared.params) |a, b| try expectSameLayout(a.type.?, b.type.?);
    }
}

fn expectSameLayout(comptime A: type, comptime B: type) !void {
    try std.testing.expectEqual(@sizeOf(A), @sizeOf(B));
    try std.testing.expectEqual(@alignOf(A), @alignOf(B));
}

test "crane_vml_parse says why it refuses a page" {
    for ([_]struct { []const u8, []const u8 }{
        .{ "<A", "Malformed VML document" },
        .{ "<A b=c/>", "Malformed VML document" },
        .{ "<!DOCTYPE html><A/>", "VML security violation: DTD/ENTITY declarations are forbidden" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var out_wire: COwnedBytes = .{};
        var out_err: COwnedBytes = .{};
        try std.testing.expectEqual(Status.parse_failed, crane_vml_parse(CBytes.fromSlice(case[0]), .{}, null, false, &out_wire, &out_err));
        defer crane_bytes_free(out_err);
        const message = out_err.ptr.?[0..out_err.len];
        try std.testing.expect(std.mem.endsWith(u8, message, case[1]));
    }
}
