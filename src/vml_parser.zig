const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const wire = @import("wire.zig");

/// Maximum permitted XML element nesting depth (comfortably handles 2,000+ deep trees iteratively).
pub const MAX_PARSE_DEPTH: usize = 4096;

/// Maximum permitted total nodes in a parsed VML document (aligned with `wire.MAX_TREE_NODES`).
pub const MAX_PARSE_NODES: usize = wire.MAX_TREE_NODES;

pub const ParseError = error{
    EmptyDocument,
    MalformedXML,
    SecurityViolation,
    DuplicateNodeID,
    DepthLimitExceeded,
    NodeLimitExceeded,
    OutOfMemory,
};

pub const EnvelopeResult = struct {
    root: types.SubtreeNode,
    /// The `<vml>` element that `root` was taken out of, with its `<head>` and its `<body>`.
    shell: ?types.SubtreeNode = null,
    title: ?[]const u8 = null,
    stylesheet_links: []types.StylesheetLink = &.{},
    inline_styles: []types.InlineStyleBlock = &.{},
    font_faces: []types.FontFacePayload = &.{},
    lifecycle_templates: []types.LifecycleTemplate = &.{},
    /// A direct child of `<head>` has `template="none"`.
    clears_saved_templates: bool = false,

    pub fn deinit(self: *EnvelopeResult, allocator: Allocator) void {
        self.root.deinit(allocator);
        if (self.shell) |*s| s.deinit(allocator);
        self.shell = null;
        if (self.title) |t| allocator.free(t);
        for (self.stylesheet_links) |*l| l.deinit(allocator);
        if (self.stylesheet_links.len > 0) allocator.free(self.stylesheet_links);
        for (self.inline_styles) |*s| s.deinit(allocator);
        if (self.inline_styles.len > 0) allocator.free(self.inline_styles);
        for (self.font_faces) |*f| f.deinit(allocator);
        if (self.font_faces.len > 0) allocator.free(self.font_faces);
        types.freeLifecycleTemplates(allocator, self.lifecycle_templates);
        self.title = null;
        self.stylesheet_links = &.{};
        self.inline_styles = &.{};
        self.font_faces = &.{};
        self.lifecycle_templates = &.{};
    }
};

/// The boolean attributes that need `true`, `1`, `false` or `0`. For all others, being there is enough.
const explicit_booleans = [_][]const u8{
    "isOn",        "isChecked",     "isPresented",   "isExpanded",    "animate", "showsIndicators",
    "aria-hidden", "aria-disabled", "aria-selected", "aria-expanded",
};

/// The value of a boolean attribute (VML 3.4), or null if it is not a known one.
pub fn boolValue(name: []const u8, raw: []const u8) ?bool {
    for (explicit_booleans) |explicit| {
        if (std.mem.eql(u8, name, explicit)) return explicitBoolValue(raw);
    }
    return presenceBoolValue(name, raw);
}

pub fn presenceBoolValue(name: []const u8, raw: []const u8) ?bool {
    if (raw.len == 0 or std.mem.eql(u8, raw, name)) return true;
    return explicitBoolValue(raw);
}

fn explicitBoolValue(raw: []const u8) ?bool {
    if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "1")) return true;
    if (std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "0")) return false;
    return null;
}

/// Reads a boolean attribute that is false by default. An unknown value counts as false, too.
pub fn readBool(name: []const u8, raw: ?[]const u8) bool {
    return boolValue(name, raw orelse return false) orelse false;
}

/// Reads the first of `names` that `attrs` has.
fn readFirstBool(attrs: []const types.KeyValue, names: []const []const u8) bool {
    for (names) |name| {
        if (findAttr(attrs, name)) |raw| return readBool(name, raw);
    }
    return false;
}

/// True if the engine reads `name` as a boolean attribute and does not know the value `raw`.
/// `selected` is left out, because it names an item on some elements.
pub fn isUnknownBool(name: []const u8, raw: []const u8) bool {
    for ([_][]const u8{ "disabled", "checked", "required", "multiple", "invalid", "isOn", "isChecked", "isExpanded" }) |known| {
        if (std.mem.eql(u8, name, known)) return boolValue(name, raw) == null;
    }
    return false;
}

/// Strict XML 1.0 case-sensitive VML parser matching `LocalVMLParser.parse`.
///
/// Returns a `.document` root `SubtreeNode`. On error, `*next_node_id` is left unchanged.
/// Handles `u64.max` wraparound cleanly (wraps `u64.max -> 1`, never assigns `0`).
/// Strictly iterative — handles 2,000+ nested elements without call-stack recursion.
pub const ParseLocation = struct {
    line: u32 = 1,
    col: u32 = 1,
};

pub fn computeLineCol(source: []const u8, byte_offset: usize) ParseLocation {
    const limit = @min(byte_offset, source.len);
    var line: u32 = 1;
    var col: u32 = 1;
    var i: usize = 0;
    while (i < limit) : (i += 1) {
        if (source[i] == '\n') {
            line +|= 1;
            col = 1;
        } else if (source[i] == '\r') {
            line +|= 1;
            col = 1;
            if (i + 1 < limit and source[i + 1] == '\n') {
                i += 1;
            }
        } else {
            col +|= 1;
        }
    }
    return .{ .line = line, .col = col };
}

pub fn parseRaw(
    allocator: Allocator,
    vml: []const u8,
    next_node_id: *types.NodeID,
) ParseError!types.SubtreeNode {
    return parseRawEx(allocator, vml, next_node_id, null);
}

pub fn parseRawEx(
    allocator: Allocator,
    vml: []const u8,
    next_node_id: *types.NodeID,
    out_err_loc: ?*ParseLocation,
) ParseError!types.SubtreeNode {
    var local_next_id = next_node_id.*;
    var err_pos: usize = 0;
    const root = parseInternal(allocator, vml, &local_next_id, false, &err_pos) catch |err| {
        if (out_err_loc) |loc| loc.* = computeLineCol(vml, err_pos);
        return err;
    };
    next_node_id.* = local_next_id;
    return root;
}

pub fn parseEnvelope(
    allocator: Allocator,
    vml: []const u8,
    next_node_id: *types.NodeID,
) ParseError!EnvelopeResult {
    return parseEnvelopeEx(allocator, vml, next_node_id, null);
}

pub fn parseEnvelopeEx(
    allocator: Allocator,
    vml: []const u8,
    next_node_id: *types.NodeID,
    out_err_loc: ?*ParseLocation,
) ParseError!EnvelopeResult {
    var local_next_id = next_node_id.*;
    var err_pos: usize = 0;
    var doc = parseInternal(allocator, vml, &local_next_id, true, &err_pos) catch |err| {
        if (out_err_loc) |loc| loc.* = computeLineCol(vml, err_pos);
        return err;
    };
    defer doc.deinit(allocator);

    var title: ?[]const u8 = null;
    errdefer if (title) |t| allocator.free(t);

    var links: std.ArrayList(types.StylesheetLink) = .empty;
    errdefer {
        for (links.items) |*l| l.deinit(allocator);
        links.deinit(allocator);
    }

    var styles: std.ArrayList(types.InlineStyleBlock) = .empty;
    errdefer {
        for (styles.items) |*s| s.deinit(allocator);
        styles.deinit(allocator);
    }

    var fonts: std.ArrayList(types.FontFacePayload) = .empty;
    errdefer {
        for (fonts.items) |*f| f.deinit(allocator);
        fonts.deinit(allocator);
    }

    var templates: std.ArrayList(types.LifecycleTemplate) = .empty;
    errdefer {
        for (templates.items) |*t| t.deinit(allocator);
        templates.deinit(allocator);
    }

    // Locate optional <vml> and <head> elements at the document envelope level.
    const vml_el = findDirectElement(&doc, "vml");
    const head_el: ?*types.SubtreeNode = findDirectElement(&doc, "head") orelse
        (if (vml_el) |v| findDirectElement(v, "head") else null);

    // 1. Extract lifecycle templates (strictly direct children of <head>, or top-level elements
    //    when neither <head> nor <vml> is present for standalone bundled fragments).
    const tmpl_candidates: []types.SubtreeNode = if (head_el) |h|
        h.children
    else if (vml_el == null)
        doc.children
    else
        &.{};

    var clears_saved_templates = false;
    for (tmpl_candidates) |*cand| {
        const raw_kind = cand.getAttribute("template") orelse continue;
        if (head_el != null and std.mem.eql(u8, trimASCII(raw_kind), "none")) clears_saved_templates = true;
        if (cand.kind != .element) continue;
        const kind = parseLifecycleKind(raw_kind) orelse continue;
        const pres = parseLifecyclePresentation(cand.getAttribute("presentation"));

        var cloned = try cloneNodeStrippingAttr(allocator, cand, "template");
        errdefer cloned.deinit(allocator);

        var replaced = false;
        for (templates.items) |*existing| {
            if (existing.kind == kind) {
                existing.deinit(allocator);
                existing.* = .{
                    .kind = kind,
                    .presentation = pres,
                    .node = cloned,
                };
                replaced = true;
                break;
            }
        }
        if (!replaced) {
            try templates.append(allocator, .{
                .kind = kind,
                .presentation = pres,
                .node = cloned,
            });
        }
    }

    // 2. Iteratively walk document in pre-order (skipping <template> and lifecycle template subtrees)
    //    to extract <title>/navigationTitle, <link rel="stylesheet">, <style>, and <FontFace>.
    {
        const WalkItem = struct {
            node: *const types.SubtreeNode,
            parent_is_head: bool,
        };
        var walk_stack: std.ArrayList(WalkItem) = .empty;
        defer walk_stack.deinit(allocator);
        try walk_stack.append(allocator, .{ .node = &doc, .parent_is_head = false });

        while (walk_stack.items.len > 0) {
            const item = walk_stack.pop().?;
            const node = item.node;

            if (node.kind == .template) continue;

            // Skip lifecycle template subtrees inside <head> (or standalone top-level lifecycle fragments).
            if (node.kind == .element and (item.parent_is_head or (head_el == null and vml_el == null and isDirectChildOf(&doc, node)))) {
                if (node.getAttribute("template")) |raw_kind| {
                    if (parseLifecycleKind(raw_kind) != null) continue;
                }
            }

            if (node.kind == .element) {
                if (title == null) {
                    if (node.getAttribute("navigationTitle")) |nav_title| {
                        if (nav_title.len > 0) {
                            title = try allocator.dupe(u8, nav_title);
                        }
                    }
                }

                if (title == null and std.mem.eql(u8, node.tag_name, "title")) {
                    const text = try collectDirectTextTrimmed(allocator, node);
                    if (text) |t| {
                        title = t;
                    }
                }

                if (std.mem.eql(u8, node.tag_name, "link")) {
                    if (isStylesheetLink(node)) {
                        if (node.getAttribute("href")) |raw_href| {
                            const href = trimASCII(raw_href);
                            if (href.len > 0) {
                                const owned_href = try allocator.dupe(u8, href);
                                errdefer allocator.free(owned_href);

                                const media_type: ?[]const u8 = if (node.getAttribute("type")) |raw_t| blk: {
                                    const t = trimASCII(raw_t);
                                    break :blk if (t.len > 0) try allocator.dupe(u8, t) else null;
                                } else null;
                                errdefer if (media_type) |m| allocator.free(m);

                                const media_query: ?[]const u8 = if (node.getAttribute("media")) |raw_m| blk: {
                                    const m = trimASCII(raw_m);
                                    break :blk if (m.len > 0) try allocator.dupe(u8, m) else null;
                                } else null;
                                errdefer if (media_query) |q| allocator.free(q);

                                try links.append(allocator, .{
                                    .href = owned_href,
                                    .media_type = media_type,
                                    .media_query = media_query,
                                });
                            }
                        }
                    }
                    continue;
                }

                if (std.mem.eql(u8, node.tag_name, "style")) {
                    const body = try collectDirectTextRaw(allocator, node);
                    errdefer allocator.free(body);

                    const media_type: ?[]const u8 = if (node.getAttribute("type")) |raw_t| blk: {
                        const t = trimASCII(raw_t);
                        break :blk if (t.len > 0) try allocator.dupe(u8, t) else null;
                    } else null;
                    errdefer if (media_type) |m| allocator.free(m);

                    try styles.append(allocator, .{
                        .media_type = media_type,
                        .body = body,
                    });
                    continue;
                }

                if (std.mem.eql(u8, node.tag_name, "FontFace")) {
                    if (try extractFontFace(allocator, node)) |ff| {
                        var owned_ff = ff;
                        errdefer owned_ff.deinit(allocator);
                        try fonts.append(allocator, owned_ff);
                    }
                    continue;
                }
            }

            const is_head = node.kind == .element and std.mem.eql(u8, node.tag_name, "head");
            var idx = node.children.len;
            while (idx > 0) {
                idx -= 1;
                try walk_stack.append(allocator, .{
                    .node = &node.children[idx],
                    .parent_is_head = is_head,
                });
            }
        }
    }

    // 3. Extract the renderable body subtree (or synthetic <Group> root).
    const body_root = try extractBodySubtree(allocator, &doc, vml_el, &local_next_id);
    errdefer {
        var r = body_root;
        r.deinit(allocator);
    }

    const owned_links = try links.toOwnedSlice(allocator);
    errdefer {
        for (owned_links) |*l| l.deinit(allocator);
        if (owned_links.len > 0) allocator.free(owned_links);
    }
    const owned_styles = try styles.toOwnedSlice(allocator);
    errdefer {
        for (owned_styles) |*s| s.deinit(allocator);
        if (owned_styles.len > 0) allocator.free(owned_styles);
    }
    const owned_fonts = try fonts.toOwnedSlice(allocator);
    errdefer {
        for (owned_fonts) |*f| f.deinit(allocator);
        if (owned_fonts.len > 0) allocator.free(owned_fonts);
    }
    const owned_templates = try templates.toOwnedSlice(allocator);

    var shell: ?types.SubtreeNode = null;
    if (vml_el) |vml_node| {
        shell = vml_node.*;
        vml_node.* = .{ .id = 0, .kind = .comment };
    }

    next_node_id.* = local_next_id;
    return .{
        .root = body_root,
        .shell = shell,
        .title = title,
        .stylesheet_links = owned_links,
        .inline_styles = owned_styles,
        .font_faces = owned_fonts,
        .lifecycle_templates = owned_templates,
        .clears_saved_templates = clears_saved_templates,
    };
}

/// Encodes an `EnvelopeResult` into the `FYRE_WIRE_V2` deterministic binary format using `wire.Encoder`.
pub fn encodeEnvelopeResult(allocator: Allocator, res: *const EnvelopeResult) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    defer enc.deinit();

    try enc.writeSubtreeNode(&res.root);
    try enc.writeOptStr(res.title);

    try enc.writeU32(@intCast(res.stylesheet_links.len));
    for (res.stylesheet_links) |link| {
        try enc.writeStr(link.href);
        try enc.writeOptStr(link.media_type);
        try enc.writeOptStr(link.media_query);
    }

    try enc.writeU32(@intCast(res.inline_styles.len));
    for (res.inline_styles) |block| {
        try enc.writeOptStr(block.media_type);
        try enc.writeStr(block.body);
    }

    try enc.writeU32(@intCast(res.font_faces.len));
    for (res.font_faces) |*ff| {
        try enc.writeFontFacePayload(ff);
    }

    try enc.writeLifecycleTemplates(res.lifecycle_templates);

    return enc.toOwnedSlice();
}

/// Decodes a `FYRE_WIRE_V2` `EnvelopeResult` produced by `encodeEnvelopeResult`.
pub fn decodeEnvelopeResult(allocator: Allocator, data: []const u8) wire.WireError!EnvelopeResult {
    var dec = wire.Decoder.init(data);

    var root = try dec.readSubtreeNode(allocator);
    errdefer root.deinit(allocator);

    const title = try dec.readOptStrOwned(allocator);
    errdefer if (title) |t| allocator.free(t);

    const link_count = try dec.readU32();
    try dec.checkListPrealloc(link_count, wire.MAX_LIST_ITEMS, 6);
    const links: []types.StylesheetLink = if (link_count == 0) &.{} else try allocator.alloc(types.StylesheetLink, link_count);
    var links_built: usize = 0;
    errdefer {
        for (links[0..links_built]) |*l| l.deinit(allocator);
        if (link_count > 0) allocator.free(links);
    }
    for (0..link_count) |i| {
        const href = try dec.readStrOwned(allocator);
        errdefer if (href.len > 0) allocator.free(href);
        const mt = try dec.readOptStrOwned(allocator);
        errdefer if (mt) |m| allocator.free(m);
        const mq = try dec.readOptStrOwned(allocator);
        links[i] = .{ .href = href, .media_type = mt, .media_query = mq };
        links_built = i + 1;
    }

    const style_count = try dec.readU32();
    try dec.checkListPrealloc(style_count, wire.MAX_LIST_ITEMS, 5);
    const styles: []types.InlineStyleBlock = if (style_count == 0) &.{} else try allocator.alloc(types.InlineStyleBlock, style_count);
    var styles_built: usize = 0;
    errdefer {
        for (styles[0..styles_built]) |*s| s.deinit(allocator);
        if (style_count > 0) allocator.free(styles);
    }
    for (0..style_count) |i| {
        const mt = try dec.readOptStrOwned(allocator);
        errdefer if (mt) |m| allocator.free(m);
        const body = try dec.readStrOwned(allocator);
        styles[i] = .{ .media_type = mt, .body = body };
        styles_built = i + 1;
    }

    const ff_count = try dec.readU32();
    try dec.checkListPrealloc(ff_count, wire.MAX_LIST_ITEMS, wire.MIN_FONT_FACE_WIRE_BYTES);
    const fonts: []types.FontFacePayload = if (ff_count == 0) &.{} else try allocator.alloc(types.FontFacePayload, ff_count);
    var ff_built: usize = 0;
    errdefer {
        for (fonts[0..ff_built]) |*f| f.deinit(allocator);
        if (ff_count > 0) allocator.free(fonts);
    }
    for (0..ff_count) |i| {
        fonts[i] = try dec.readFontFacePayload(allocator);
        ff_built = i + 1;
    }

    const templates = try dec.readLifecycleTemplates(allocator);
    errdefer types.freeLifecycleTemplates(allocator, templates);
    try dec.expectEnd();

    return .{
        .root = root,
        .title = title,
        .stylesheet_links = links,
        .inline_styles = styles,
        .font_faces = fonts,
        .lifecycle_templates = templates,
    };
}

// =============================================================================
// Envelope Extraction Helpers
// =============================================================================

fn findDirectElement(parent: *types.SubtreeNode, tag_name: []const u8) ?*types.SubtreeNode {
    for (parent.children) |*child| {
        if (child.kind == .element and std.mem.eql(u8, child.tag_name, tag_name)) {
            return child;
        }
    }
    return null;
}

fn isDirectChildOf(parent: *const types.SubtreeNode, target: *const types.SubtreeNode) bool {
    for (parent.children) |*child| {
        if (child == target) return true;
    }
    return false;
}

fn isNonVisualEnvelopeTag(tag_name: []const u8) bool {
    return std.mem.eql(u8, tag_name, "head") or
        std.mem.eql(u8, tag_name, "link") or
        std.mem.eql(u8, tag_name, "meta") or
        std.mem.eql(u8, tag_name, "title") or
        std.mem.eql(u8, tag_name, "script") or
        std.mem.eql(u8, tag_name, "style") or
        std.mem.eql(u8, tag_name, "FontFace");
}

fn extractBodySubtree(
    allocator: Allocator,
    doc: *types.SubtreeNode,
    vml_el: ?*types.SubtreeNode,
    next_node_id: *types.NodeID,
) ParseError!types.SubtreeNode {
    // Source slice from which we take renderable body children.
    var source_children: []types.SubtreeNode = undefined;
    var filter_non_visual = false;

    if (vml_el) |vml| {
        if (findDirectElement(vml, "body")) |body| {
            source_children = body.children;
            filter_non_visual = false;
        } else {
            source_children = vml.children;
            filter_non_visual = true;
        }
    } else if (findDirectElement(doc, "body")) |body| {
        source_children = body.children;
        filter_non_visual = false;
    } else {
        source_children = doc.children;
        filter_non_visual = true;
    }

    // Collect indices of renderable children (ignoring comments & document_type, and optionally head-like tags).
    var picked_indices: std.ArrayList(usize) = .empty;
    defer picked_indices.deinit(allocator);

    for (source_children, 0..) |*child, idx| {
        switch (child.kind) {
            .comment, .document_type => continue,
            .element => {
                if (filter_non_visual and isNonVisualEnvelopeTag(child.tag_name)) continue;
                try picked_indices.append(allocator, idx);
            },
            .text, .template, .document_fragment, .document => {
                try picked_indices.append(allocator, idx);
            },
        }
    }

    if (picked_indices.items.len == 1) {
        const only_idx = picked_indices.items[0];
        if (source_children[only_idx].kind == .element) {
            const moved = source_children[only_idx];
            source_children[only_idx] = .{ .id = 0, .kind = .comment };
            return moved;
        }
    }

    // Synthesize a <Group> fragment container for 0, non-element, or multiple body children.
    const group_id = allocateNodeId(next_node_id);
    const group_tag = try allocator.dupe(u8, "Group");
    errdefer allocator.free(group_tag);

    if (picked_indices.items.len == 0) {
        return .{
            .id = group_id,
            .kind = .element,
            .tag_name = group_tag,
            .children = &.{},
        };
    }

    const children = try allocator.alloc(types.SubtreeNode, picked_indices.items.len);
    for (picked_indices.items, 0..) |src_idx, dst_idx| {
        children[dst_idx] = source_children[src_idx];
        source_children[src_idx] = .{ .id = 0, .kind = .comment };
    }

    return .{
        .id = group_id,
        .kind = .element,
        .tag_name = group_tag,
        .children = children,
    };
}

fn cloneNodeStrippingAttr(
    allocator: Allocator,
    src: *const types.SubtreeNode,
    strip_attr: []const u8,
) Allocator.Error!types.SubtreeNode {
    var cloned = try src.clone(allocator);
    errdefer cloned.deinit(allocator);

    var keep_count: usize = 0;
    for (cloned.attributes) |kv| {
        if (!std.mem.eql(u8, kv.key, strip_attr)) keep_count += 1;
    }
    if (keep_count == cloned.attributes.len) return cloned;

    if (keep_count == 0) {
        types.freeKVSlice(allocator, cloned.attributes);
        cloned.attributes = &.{};
        return cloned;
    }

    const filtered = try allocator.alloc(types.KeyValue, keep_count);
    var out_idx: usize = 0;
    for (cloned.attributes) |kv| {
        if (std.mem.eql(u8, kv.key, strip_attr)) {
            allocator.free(kv.key);
            allocator.free(kv.value);
        } else {
            filtered[out_idx] = kv;
            out_idx += 1;
        }
    }
    allocator.free(cloned.attributes);
    cloned.attributes = filtered;
    return cloned;
}

fn parseLifecycleKind(raw: []const u8) ?types.LifecycleKind {
    const trimmed = trimASCII(raw);
    if (std.mem.eql(u8, trimmed, "launch")) return .launch;
    if (std.mem.eql(u8, trimmed, "connecting")) return .connecting;
    if (std.mem.eql(u8, trimmed, "disconnected")) return .disconnected;
    if (std.mem.eql(u8, trimmed, "error")) return .@"error";
    return null;
}

fn parseLifecyclePresentation(raw: ?[]const u8) types.LifecyclePresentation {
    const val = raw orelse return .automatic;
    const trimmed = trimASCII(val);
    if (std.ascii.eqlIgnoreCase(trimmed, "overlay")) return .overlay;
    if (std.ascii.eqlIgnoreCase(trimmed, "replace")) return .replace;
    return .automatic;
}

fn isStylesheetLink(node: *const types.SubtreeNode) bool {
    const rel = node.getAttribute("rel") orelse return false;
    var has_stylesheet = false;
    var has_alternate = false;
    var it = std.mem.tokenizeAny(u8, rel, " \t\r\n");
    while (it.next()) |tok| {
        if (std.ascii.eqlIgnoreCase(tok, "stylesheet")) has_stylesheet = true;
        if (std.ascii.eqlIgnoreCase(tok, "alternate")) has_alternate = true;
    }
    return has_stylesheet and !has_alternate;
}

pub fn collectDirectTextRaw(allocator: Allocator, node: *const types.SubtreeNode) Allocator.Error![]u8 {
    var total: usize = 0;
    for (node.children) |child| {
        if (child.kind == .text) total += child.text_value.len;
    }
    if (total == 0) return allocator.dupe(u8, "");
    const out = try allocator.alloc(u8, total);
    var offset: usize = 0;
    for (node.children) |child| {
        if (child.kind == .text) {
            @memcpy(out[offset .. offset + child.text_value.len], child.text_value);
            offset += child.text_value.len;
        }
    }
    return out;
}

fn collectDirectTextTrimmed(allocator: Allocator, node: *const types.SubtreeNode) Allocator.Error!?[]u8 {
    const raw = try collectDirectTextRaw(allocator, node);
    defer allocator.free(raw);
    const trimmed = trimASCII(raw);
    if (trimmed.len == 0) return null;
    return try allocator.dupe(u8, trimmed);
}

fn extractFontFace(allocator: Allocator, node: *const types.SubtreeNode) Allocator.Error!?types.FontFacePayload {
    const raw_family = node.getAttribute("family") orelse return null;
    const family = trimASCII(raw_family);
    if (family.len == 0) return null;

    const raw_src = node.getAttribute("src");
    const src_trimmed = if (raw_src) |s| trimASCII(s) else "";
    if (src_trimmed.len == 0) return null;

    const owned_family = try allocator.dupe(u8, family);
    errdefer allocator.free(owned_family);
    const owned_src = try allocator.dupe(u8, src_trimmed);
    errdefer allocator.free(owned_src);

    const weight = if (node.getAttribute("weight")) |w| parseFontWeight(w) else 400;
    const style_attr = node.getAttribute("fontStyle") orelse node.getAttribute("font-style");
    const style = if (style_attr) |s| parseFontStyle(s) else .normal;
    const display = if (node.getAttribute("display")) |d| parseFontDisplay(d) else .swap;

    return .{
        .node_id = node.id,
        .family = owned_family,
        .weight = weight,
        .style = style,
        .display = display,
        .src_url = owned_src,
        .font_bytes = null,
    };
}

fn parseFontWeight(raw: []const u8) u16 {
    const token = trimASCII(raw);
    if (std.fmt.parseInt(i32, token, 10)) |num| {
        const clamped = std.math.clamp(num, 100, 900);
        const snapped = @divTrunc(clamped + 50, 100) * 100;
        return @intCast(std.math.clamp(snapped, 100, 900));
    } else |_| {}

    if (std.ascii.eqlIgnoreCase(token, "ultralight") or
        std.ascii.eqlIgnoreCase(token, "ultra-light") or
        std.ascii.eqlIgnoreCase(token, "extralight") or
        std.ascii.eqlIgnoreCase(token, "extra-light"))
    {
        return 100;
    }
    if (std.ascii.eqlIgnoreCase(token, "thin")) return 200;
    if (std.ascii.eqlIgnoreCase(token, "light")) return 300;
    if (std.ascii.eqlIgnoreCase(token, "normal") or
        std.ascii.eqlIgnoreCase(token, "regular") or
        std.ascii.eqlIgnoreCase(token, "book"))
    {
        return 400;
    }
    if (std.ascii.eqlIgnoreCase(token, "medium")) return 500;
    if (std.ascii.eqlIgnoreCase(token, "semibold") or
        std.ascii.eqlIgnoreCase(token, "semi-bold") or
        std.ascii.eqlIgnoreCase(token, "demibold") or
        std.ascii.eqlIgnoreCase(token, "demi-bold"))
    {
        return 600;
    }
    if (std.ascii.eqlIgnoreCase(token, "bold")) return 700;
    if (std.ascii.eqlIgnoreCase(token, "heavy") or
        std.ascii.eqlIgnoreCase(token, "extrabold") or
        std.ascii.eqlIgnoreCase(token, "extra-bold"))
    {
        return 800;
    }
    if (std.ascii.eqlIgnoreCase(token, "black") or
        std.ascii.eqlIgnoreCase(token, "ultrabold") or
        std.ascii.eqlIgnoreCase(token, "ultra-bold"))
    {
        return 900;
    }
    return 400;
}

fn parseFontStyle(raw: []const u8) types.FontStyle {
    const token = trimASCII(raw);
    if (std.ascii.eqlIgnoreCase(token, "italic")) return .italic;
    if (std.ascii.eqlIgnoreCase(token, "oblique")) return .oblique;
    return .normal;
}

fn parseFontDisplay(raw: []const u8) types.FontDisplay {
    const token = trimASCII(raw);
    if (std.ascii.eqlIgnoreCase(token, "auto")) return .auto;
    if (std.ascii.eqlIgnoreCase(token, "block")) return .block;
    if (std.ascii.eqlIgnoreCase(token, "swap")) return .swap;
    if (std.ascii.eqlIgnoreCase(token, "fallback")) return .fallback;
    if (std.ascii.eqlIgnoreCase(token, "optional")) return .optional;
    return .swap;
}

// =============================================================================
// Core Strict Iterative XML 1.0 Parser
// =============================================================================

const ByteRange = struct {
    start: usize,
    end: usize,
};

const PrologScanResult = struct {
    start_offset: usize,
    safe_doctype_range: ?ByteRange,
};

const ElementBuilder = struct {
    id: types.NodeID,
    kind: types.NodeKind,
    tag_name: []const u8,
    attributes: []types.KeyValue,
    control_state: types.ControlState,
    interaction_states: u32,
    children: std.ArrayList(types.SubtreeNode) = .empty,
    pending_text: std.ArrayList(u8) = .empty,
    pending_text_preserve_whitespace: bool = false,

    fn deinitAbort(self: *ElementBuilder, allocator: Allocator) void {
        if (self.tag_name.len > 0) allocator.free(self.tag_name);
        types.freeKVSlice(allocator, self.attributes);
        self.control_state.deinit(allocator);
        for (self.children.items) |*c| c.deinit(allocator);
        self.children.deinit(allocator);
        self.pending_text.deinit(allocator);
    }

    fn finish(self: *ElementBuilder, allocator: Allocator) Allocator.Error!types.SubtreeNode {
        self.pending_text.deinit(allocator);
        self.pending_text = .empty;
        const owned_children = try self.children.toOwnedSlice(allocator);
        return .{
            .id = self.id,
            .kind = self.kind,
            .tag_name = self.tag_name,
            .text_value = "",
            .attributes = self.attributes,
            .control_state = self.control_state,
            .interaction_states = self.interaction_states,
            .children = owned_children,
        };
    }
};

fn allocateNodeId(cursor: *types.NodeID) types.NodeID {
    const id: types.NodeID = if (cursor.* == 0) 1 else cursor.*;
    cursor.* = if (id == std.math.maxInt(u64)) 1 else id +% 1;
    return id;
}

fn parseInternal(
    allocator: Allocator,
    vml: []const u8,
    next_node_id: *types.NodeID,
    allow_multiple_roots: bool,
    err_pos: ?*usize,
) ParseError!types.SubtreeNode {
    if (!std.unicode.utf8ValidateSlice(vml)) {
        if (err_pos) |ep| ep.* = 0;
        return error.MalformedXML;
    }

    const prolog = inspectPrologAndSecurity(vml) catch |err| {
        if (err_pos) |ep| ep.* = 0;
        return err;
    };

    var local_next_id = next_node_id.*;
    var node_count: usize = 1;
    const document_id = allocateNodeId(&local_next_id);

    var stack: std.ArrayList(ElementBuilder) = .empty;
    var top_level_nodes: std.ArrayList(types.SubtreeNode) = .empty;
    var succeeded = false;

    var top_level_element_count: usize = 0;
    var pos: usize = prolog.start_offset;
    const n = vml.len;

    defer {
        if (!succeeded) {
            if (err_pos) |ep| ep.* = pos;
            for (stack.items) |*builder| builder.deinitAbort(allocator);
            for (top_level_nodes.items) |*node| node.deinit(allocator);
        }
        stack.deinit(allocator);
        top_level_nodes.deinit(allocator);
    }

    while (pos < n) {
        if (prolog.safe_doctype_range) |dt| {
            if (pos == dt.start) {
                pos = dt.end;
                continue;
            }
        }

        if (vml[pos] == '<') {
            // Processing instruction `<? ... ?>` (already security-validated).
            if (pos + 1 < n and vml[pos + 1] == '?') {
                const close_idx = std.mem.indexOfPos(u8, vml, pos + 2, "?>") orelse return error.MalformedXML;
                pos = close_idx + 2;
                continue;
            }

            // Comment `<!-- ... -->`
            if (startsWithAt(vml, pos, "<!--")) {
                if (stack.items.len > 0) {
                    try flushPendingText(allocator, &stack.items[stack.items.len - 1], &local_next_id, &node_count);
                }
                const body_start = pos + 4;
                const end_idx = std.mem.indexOfPos(u8, vml, body_start, "-->") orelse return error.MalformedXML;
                const raw_comment = vml[body_start..end_idx];
                // XML 1.0 §2.5 forbids `--` inside comments and trailing `-` before `-->`.
                if (std.mem.indexOf(u8, raw_comment, "--") != null or
                    (raw_comment.len > 0 and raw_comment[raw_comment.len - 1] == '-'))
                {
                    return error.MalformedXML;
                }
                const normalized = try normalizeLineEndings(allocator, raw_comment);
                errdefer if (normalized.len > 0) allocator.free(normalized);

                node_count += 1;
                if (node_count > MAX_PARSE_NODES) return error.NodeLimitExceeded;
                const comment_node = types.SubtreeNode{
                    .id = allocateNodeId(&local_next_id),
                    .kind = .comment,
                    .text_value = normalized,
                };
                if (stack.items.len > 0) {
                    try stack.items[stack.items.len - 1].children.append(allocator, comment_node);
                } else {
                    try top_level_nodes.append(allocator, comment_node);
                }
                pos = end_idx + 3;
                continue;
            }

            // CDATA section `<![CDATA[ ... ]]>`
            if (startsWithAt(vml, pos, "<![CDATA[")) {
                if (stack.items.len == 0) return error.MalformedXML;
                const body_start = pos + 9;
                const end_idx = std.mem.indexOfPos(u8, vml, body_start, "]]>") orelse return error.MalformedXML;
                const raw_cdata = vml[body_start..end_idx];
                if (raw_cdata.len > 0) {
                    const current = &stack.items[stack.items.len - 1];
                    try appendNormalizedLineEndings(&current.pending_text, allocator, raw_cdata);
                    current.pending_text_preserve_whitespace = true;
                }
                pos = end_idx + 3;
                continue;
            }

            // Closing tag `</Name>`
            if (pos + 1 < n and vml[pos + 1] == '/') {
                pos += 2;
                const close_name = readXMLName(vml, &pos) orelse return error.MalformedXML;
                skipASCIIWhitespace(vml, &pos);
                if (pos >= n or vml[pos] != '>') return error.MalformedXML;
                pos += 1;

                if (stack.items.len == 0) return error.MalformedXML;
                try flushPendingText(allocator, &stack.items[stack.items.len - 1], &local_next_id, &node_count);

                var finished = stack.pop().?;
                if (!std.mem.eql(u8, finished.tag_name, close_name)) {
                    finished.deinitAbort(allocator);
                    return error.MalformedXML;
                }

                var node = finished.finish(allocator) catch |err| {
                    finished.deinitAbort(allocator);
                    return err;
                };
                errdefer node.deinit(allocator);

                if (stack.items.len > 0) {
                    try stack.items[stack.items.len - 1].children.append(allocator, node);
                } else {
                    try top_level_nodes.append(allocator, node);
                }
                continue;
            }

            // Opening or self-closing element tag `<Name ...>`
            if (stack.items.len == 0) {
                top_level_element_count += 1;
                if (!allow_multiple_roots and top_level_element_count > 1) {
                    return error.MalformedXML;
                }
            } else {
                try flushPendingText(allocator, &stack.items[stack.items.len - 1], &local_next_id, &node_count);
            }

            if (stack.items.len + 1 > MAX_PARSE_DEPTH) {
                return error.DepthLimitExceeded;
            }

            pos += 1;
            const raw_tag_name = readXMLName(vml, &pos) orelse return error.MalformedXML;

            var attrs: std.ArrayList(types.KeyValue) = .empty;
            errdefer {
                for (attrs.items) |kv| {
                    allocator.free(kv.key);
                    allocator.free(kv.value);
                }
                attrs.deinit(allocator);
            }

            var self_closing = false;
            while (true) {
                const ws_start = pos;
                skipASCIIWhitespace(vml, &pos);
                const had_ws = pos > ws_start;

                if (pos >= n) return error.MalformedXML;
                if (vml[pos] == '>') {
                    pos += 1;
                    break;
                }
                if (vml[pos] == '/') {
                    if (pos + 1 < n and vml[pos + 1] == '>') {
                        self_closing = true;
                        pos += 2;
                        break;
                    }
                    return error.MalformedXML;
                }
                if (!had_ws) return error.MalformedXML;

                const raw_attr_name = readXMLName(vml, &pos) orelse return error.MalformedXML;
                // XML 1.0 WFC: Unique Att Spec (case-sensitive).
                for (attrs.items) |existing| {
                    if (std.mem.eql(u8, existing.key, raw_attr_name)) {
                        return error.MalformedXML;
                    }
                }

                skipASCIIWhitespace(vml, &pos);
                if (pos >= n or vml[pos] != '=') return error.MalformedXML;
                pos += 1;
                skipASCIIWhitespace(vml, &pos);
                if (pos >= n or (vml[pos] != '"' and vml[pos] != '\'')) return error.MalformedXML;
                const quote = vml[pos];
                pos += 1;

                const attr_val = try parseAttributeValue(allocator, vml, &pos, quote);
                errdefer allocator.free(attr_val);
                const attr_key = try allocator.dupe(u8, raw_attr_name);
                errdefer allocator.free(attr_key);

                try attrs.append(allocator, .{ .key = attr_key, .value = attr_val });
            }

            node_count += 1;
            if (node_count > MAX_PARSE_NODES) return error.NodeLimitExceeded;

            const elem_id = allocateNodeId(&local_next_id);
            const elem_kind: types.NodeKind = if (std.mem.eql(u8, raw_tag_name, "template")) .template else .element;
            const owned_tag = try allocator.dupe(u8, raw_tag_name);
            errdefer allocator.free(owned_tag);

            const owned_attrs = try attrs.toOwnedSlice(allocator);
            errdefer types.freeKVSlice(allocator, owned_attrs);

            const control_state = try inferControlState(allocator, owned_tag, owned_attrs);
            errdefer control_state.deinit(allocator);
            const interaction_states = inferInteractionStates(owned_attrs, control_state);

            const is_raw_text = isRawTextTag(owned_tag);
            const children: []types.SubtreeNode = if (is_raw_text and !self_closing)
                try parseRawText(allocator, vml, &pos, owned_tag, &local_next_id, &node_count)
            else
                &.{};
            errdefer freeNodes(allocator, children);

            if (self_closing or is_raw_text) {
                const leaf = types.SubtreeNode{
                    .id = elem_id,
                    .kind = elem_kind,
                    .tag_name = owned_tag,
                    .text_value = "",
                    .attributes = owned_attrs,
                    .control_state = control_state,
                    .interaction_states = interaction_states,
                    .children = children,
                };
                if (stack.items.len > 0) {
                    try stack.items[stack.items.len - 1].children.append(allocator, leaf);
                } else {
                    try top_level_nodes.append(allocator, leaf);
                }
            } else {
                try stack.append(allocator, .{
                    .id = elem_id,
                    .kind = elem_kind,
                    .tag_name = owned_tag,
                    .attributes = owned_attrs,
                    .control_state = control_state,
                    .interaction_states = interaction_states,
                });
            }
            continue;
        }

        // Character data outside `<...>`
        if (stack.items.len == 0) {
            if (!isASCIIWhitespace(vml[pos])) {
                return error.MalformedXML;
            }
            pos += 1;
            continue;
        }

        const current = &stack.items[stack.items.len - 1];
        while (pos < n and vml[pos] != '<') {
            const b = vml[pos];
            if (b == '&') {
                const decoded = try decodeEntityRef(vml, &pos);
                try current.pending_text.appendSlice(allocator, decoded.slice());
                if (decoded.is_numeric_newline) {
                    current.pending_text_preserve_whitespace = true;
                }
            } else if (b == ']' and startsWithAt(vml, pos, "]]>")) {
                // XML 1.0 §2.4 forbids literal `]]>` in character data.
                return error.MalformedXML;
            } else if (b == '\r') {
                if (pos + 1 < n and vml[pos + 1] == '\n') {
                    pos += 2;
                } else {
                    pos += 1;
                }
                try current.pending_text.append(allocator, '\n');
            } else {
                try current.pending_text.append(allocator, b);
                pos += 1;
            }
        }
    }

    if (stack.items.len != 0) return error.MalformedXML;
    if (top_level_element_count == 0) return error.MalformedXML;

    const owned_top = try top_level_nodes.toOwnedSlice(allocator);
    succeeded = true;
    next_node_id.* = local_next_id;
    return .{
        .id = document_id,
        .kind = .document,
        .children = owned_top,
    };
}

/// True for the elements whose content is raw text (VML 2.2).
pub fn isRawTextTag(tag_name: []const u8) bool {
    return std.mem.eql(u8, tag_name, "style") or std.mem.eql(u8, tag_name, "script");
}

/// Finds the closing tag that ends the raw text of a `tag_name` element.
fn findRawTextEnd(vml: []const u8, start: usize, tag_name: []const u8) ?usize {
    var from = start;
    while (std.mem.indexOfPos(u8, vml, from, "</")) |close| {
        if (closesRawText(vml, close, tag_name)) return close;
        from = close + 2;
    }
    return null;
}

/// True if the `</` at `close` ends the raw text of a `tag_name` element.
pub fn closesRawText(text: []const u8, close: usize, tag_name: []const u8) bool {
    const name = text[close + 2 ..];
    return name.len > tag_name.len and
        std.mem.startsWith(u8, name, tag_name) and
        (isASCIIWhitespace(name[tag_name.len]) or name[tag_name.len] == '>');
}

const cdata_open = "<![CDATA[";
const cdata_close = "]]>";

/// The CDATA section that encloses all of `raw`, apart from white space around it.
pub fn enclosingCdata(raw: []const u8) ?ByteRange {
    const section = trimASCII(raw);
    if (section.len < cdata_open.len + cdata_close.len) return null;
    if (!std.mem.startsWith(u8, section, cdata_open) or !std.mem.endsWith(u8, section, cdata_close)) return null;
    const start = section.ptr - raw.ptr;
    return .{ .start = start, .end = start + section.len };
}

/// Reads the raw text and the closing tag of a `tag_name` element, whose opening tag ends at `pos`.
fn parseRawText(
    allocator: Allocator,
    vml: []const u8,
    pos: *usize,
    tag_name: []const u8,
    next_node_id: *types.NodeID,
    node_count: *usize,
) ParseError![]types.SubtreeNode {
    const start = pos.*;
    const end = findRawTextEnd(vml, start, tag_name) orelse return error.MalformedXML;
    pos.* = end + 2 + tag_name.len;
    skipASCIIWhitespace(vml, pos);
    if (pos.* >= vml.len or vml[pos.*] != '>') return error.MalformedXML;
    pos.* += 1;

    const raw = vml[start..end];
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    if (enclosingCdata(raw)) |section| {
        try appendNormalizedLineEndings(&text, allocator, raw[0..section.start]);
        try appendNormalizedLineEndings(&text, allocator, raw[section.start + cdata_open.len .. section.end - cdata_close.len]);
        try appendNormalizedLineEndings(&text, allocator, raw[section.end..]);
    } else {
        try appendNormalizedLineEndings(&text, allocator, raw);
    }
    if (text.items.len == 0) return &.{};

    node_count.* += 1;
    if (node_count.* > MAX_PARSE_NODES) return error.NodeLimitExceeded;
    const children = try allocator.alloc(types.SubtreeNode, 1);
    errdefer allocator.free(children);
    children[0] = .{ .id = allocateNodeId(next_node_id), .kind = .text, .text_value = try text.toOwnedSlice(allocator) };
    return children;
}

fn freeNodes(allocator: Allocator, nodes: []types.SubtreeNode) void {
    for (nodes) |*node| node.deinit(allocator);
    if (nodes.len > 0) allocator.free(nodes);
}

fn flushPendingText(
    allocator: Allocator,
    current: *ElementBuilder,
    next_node_id: *types.NodeID,
    node_count: *usize,
) ParseError!void {
    if (current.pending_text.items.len == 0) return;

    const preserve = current.pending_text_preserve_whitespace;
    current.pending_text_preserve_whitespace = false;

    if (!preserve and trimASCII(current.pending_text.items).len == 0) {
        if (containsNewlineByte(current.pending_text.items)) {
            current.pending_text.clearRetainingCapacity();
            return;
        }
    }

    node_count.* += 1;
    if (node_count.* > MAX_PARSE_NODES) return error.NodeLimitExceeded;

    const owned_text = try current.pending_text.toOwnedSlice(allocator);
    errdefer allocator.free(owned_text);

    try current.children.append(allocator, .{
        .id = allocateNodeId(next_node_id),
        .kind = .text,
        .text_value = owned_text,
    });
}

// =============================================================================
// Prolog & DTD Security Scanner (100% Parity with Swift + PI DTD Bypass Guard)
// =============================================================================

fn inspectPrologAndSecurity(vml: []const u8) ParseError!PrologScanResult {
    const count = vml.len;
    var start_offset: usize = 0;

    // Skip optional leading UTF-8 BOM (EF BB BF).
    if (count >= 3 and vml[0] == 0xEF and vml[1] == 0xBB and vml[2] == 0xBF) {
        start_offset = 3;
    }

    // Reject empty or whitespace-only input before scanning.
    if (start_offset >= count or trimASCII(vml[start_offset..]).len == 0) {
        return error.EmptyDocument;
    }

    // Reject disallowed XML 1.0 raw control characters anywhere in the buffer.
    for (vml[start_offset..]) |b| {
        if (b < 0x20 and b != 0x09 and b != 0x0A and b != 0x0D) {
            return error.MalformedXML;
        }
    }

    var i = start_offset;
    var in_prolog = true;
    var at_doc_start = true;
    var saw_safe_doctype = false;
    var safe_doctype_range: ?ByteRange = null;

    while (i < count) {
        if (vml[i] == '<') {
            // 1. Processing instructions (`<? ... ?>`) MUST be scanned before `<!--` and `<![CDATA[`
            //    so constructs like `<?pi <!-- ?><!DOCTYPE ...>` cannot desync scanning.
            if (i + 1 < count and vml[i + 1] == '?') {
                const close_idx = std.mem.indexOfPos(u8, vml, i + 2, "?>") orelse return error.MalformedXML;
                const pi_content = vml[i + 2 .. close_idx];

                // Validate PI target is a legal XML Name.
                var target_pos: usize = 0;
                const target = readXMLName(pi_content, &target_pos) orelse return error.MalformedXML;
                if (target_pos < pi_content.len and !isASCIIWhitespace(pi_content[target_pos])) {
                    return error.MalformedXML;
                }

                // Reject DTD/markup bypass directives hidden inside processing instructions.
                if (containsDisallowedMarkupDirective(pi_content)) {
                    return error.SecurityViolation;
                }

                // XML declaration (`<?xml ...?>`) is only valid in exact lowercase at document start.
                if (std.ascii.eqlIgnoreCase(target, "xml")) {
                    if (!at_doc_start or !std.mem.eql(u8, target, "xml")) {
                        return error.MalformedXML;
                    }
                    if (!isValidXMLDeclarationBody(pi_content[target_pos..])) {
                        return error.MalformedXML;
                    }
                }

                at_doc_start = false;
                i = close_idx + 2;
                continue;
            }

            // 2. Comments (`<!-- ... -->`)
            if (startsWithAt(vml, i, "<!--")) {
                const close_idx = std.mem.indexOfPos(u8, vml, i + 4, "-->") orelse return error.MalformedXML;
                at_doc_start = false;
                i = close_idx + 3;
                continue;
            }

            // 3. CDATA (`<![CDATA[ ... ]]>`)
            if (startsWithAt(vml, i, "<![CDATA[")) {
                in_prolog = false;
                at_doc_start = false;
                const close_idx = std.mem.indexOfPos(u8, vml, i + 9, "]]>") orelse return error.MalformedXML;
                i = close_idx + 3;
                continue;
            }

            // 4. Any remaining `<!` outside comments, CDATA, and PIs is a DTD/markup declaration.
            //    Only a single leading safe `<!doctype vml>` / `<!doctype <dialect>+vml>` is permitted.
            if (i + 1 < count and vml[i + 1] == '!') {
                at_doc_start = false;
                if (in_prolog and !saw_safe_doctype) {
                    if (matchSafeLeadingDoctype(vml, i)) |range| {
                        safe_doctype_range = range;
                        saw_safe_doctype = true;
                        i = range.end;
                        continue;
                    }
                }
                return error.SecurityViolation;
            }

            // Opening/closing element tag ends the prolog.
            in_prolog = false;
            at_doc_start = false;

            // 5. Nothing in raw text is markup.
            if (rawTextStart(vml, i)) |raw| {
                i = findRawTextEnd(vml, raw.start, raw.tag_name) orelse return error.MalformedXML;
                continue;
            }
        } else if (!isASCIIWhitespace(vml[i])) {
            in_prolog = false;
            at_doc_start = false;
        } else {
            at_doc_start = false;
        }

        i += 1;
    }

    return .{
        .start_offset = start_offset,
        .safe_doctype_range = safe_doctype_range,
    };
}

/// The start of the raw text, if a `<style>` or `<script>` element opens at `open`.
fn rawTextStart(vml: []const u8, open: usize) ?struct { tag_name: []const u8, start: usize } {
    const tag_name = for ([_][]const u8{ "style", "script" }) |name| {
        var pos = open + 1;
        if (startsWithAt(vml, pos, name) and std.mem.eql(u8, readXMLName(vml, &pos).?, name)) break name;
    } else return null;

    var quote: ?u8 = null;
    for (vml[open..], open..) |b, i| {
        if (quote) |q| {
            if (b == q) quote = null;
        } else if (b == '"' or b == '\'') {
            quote = b;
        } else if (b == '>') {
            return if (vml[i - 1] == '/') null else .{ .tag_name = tag_name, .start = i + 1 };
        }
    }
    return null;
}

fn containsDisallowedMarkupDirective(s: []const u8) bool {
    const forbidden = [_][]const u8{
        "<!doctype",
        "<!entity",
        "<!attlist",
        "<!element",
        "<!notation",
    };
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '<') continue;
        for (forbidden) |kw| {
            if (i + kw.len <= s.len and std.ascii.eqlIgnoreCase(s[i .. i + kw.len], kw)) {
                return true;
            }
        }
    }
    return false;
}

fn isValidXMLDeclarationBody(body: []const u8) bool {
    var pos: usize = 0;
    skipASCIIWhitespace(body, &pos);
    var saw_version = false;

    while (pos < body.len) {
        const name = readXMLName(body, &pos) orelse return false;
        skipASCIIWhitespace(body, &pos);
        if (pos >= body.len or body[pos] != '=') return false;
        pos += 1;
        skipASCIIWhitespace(body, &pos);
        if (pos >= body.len or (body[pos] != '"' and body[pos] != '\'')) return false;
        const quote = body[pos];
        pos += 1;
        const val_start = pos;
        while (pos < body.len and body[pos] != quote) : (pos += 1) {}
        if (pos >= body.len) return false;
        const val = body[val_start..pos];
        pos += 1;

        if (std.mem.eql(u8, name, "version")) {
            if (val.len == 0) return false;
            saw_version = true;
        } else if (!std.mem.eql(u8, name, "encoding") and !std.mem.eql(u8, name, "standalone")) {
            return false;
        }

        const ws_start = pos;
        skipASCIIWhitespace(body, &pos);
        if (pos < body.len and pos == ws_start) return false;
    }

    return saw_version;
}

/// Permits ONLY a subset-free `<!doctype vml>` or `<!doctype <dialect>+vml>` (case-insensitive)
/// with no `[...]`, no `SYSTEM`/`PUBLIC`, no quotes, and no extra tokens.
fn matchSafeLeadingDoctype(vml: []const u8, start_idx: usize) ?ByteRange {
    const prefix = "<!doctype";
    if (start_idx + prefix.len >= vml.len) return null;
    if (!std.ascii.eqlIgnoreCase(vml[start_idx .. start_idx + prefix.len], prefix)) return null;

    var j = start_idx + prefix.len;
    if (j >= vml.len or !isASCIIWhitespace(vml[j])) return null;
    while (j < vml.len and isASCIIWhitespace(vml[j])) : (j += 1) {}

    const name_start = j;
    if (j >= vml.len or !std.ascii.isAlphabetic(vml[j])) return null;
    j += 1;
    while (j < vml.len and isSafeDoctypeNameChar(vml[j])) : (j += 1) {}
    const name = vml[name_start..j];

    const is_valid_vml_name = blk: {
        if (std.ascii.eqlIgnoreCase(name, "vml")) break :blk true;
        if (name.len > 4 and std.ascii.eqlIgnoreCase(name[name.len - 4 ..], "+vml")) {
            const dialect = name[0 .. name.len - 4];
            if (dialect.len == 0 or !std.ascii.isAlphabetic(dialect[0])) break :blk false;
            for (dialect) |b| {
                if (b == '+') break :blk false;
            }
            break :blk true;
        }
        break :blk false;
    };
    if (!is_valid_vml_name) return null;

    while (j < vml.len and isASCIIWhitespace(vml[j])) : (j += 1) {}
    if (j >= vml.len or vml[j] != '>') return null;
    return .{ .start = start_idx, .end = j + 1 };
}

fn isSafeDoctypeNameChar(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '+' or b == '-';
}

// =============================================================================
// Entity Decoding, Attribute Parsing & XML Name Utilities
// =============================================================================

const DecodedEntity = struct {
    buf: [4]u8 = undefined,
    len: u3 = 0,
    is_numeric_newline: bool = false,

    fn slice(self: *const DecodedEntity) []const u8 {
        return self.buf[0..self.len];
    }
};

fn decodeEntityRef(vml: []const u8, pos: *usize) ParseError!DecodedEntity {
    std.debug.assert(vml[pos.*] == '&');
    const semi = std.mem.indexOfScalarPos(u8, vml, pos.* + 1, ';') orelse return error.MalformedXML;
    const body = vml[pos.* + 1 .. semi];
    if (body.len == 0) return error.MalformedXML;

    var res = DecodedEntity{};

    if (body[0] == '#') {
        var cp: u32 = 0;
        if (body.len >= 2 and body[1] == 'x') {
            const digits = body[2..];
            if (digits.len == 0) return error.MalformedXML;
            for (digits) |d| {
                const nib: u32 = switch (d) {
                    '0'...'9' => d - '0',
                    'a'...'f' => d - 'a' + 10,
                    'A'...'F' => d - 'A' + 10,
                    else => return error.MalformedXML,
                };
                if (cp > 0x10FFFF) return error.MalformedXML;
                cp = (cp << 4) | nib;
            }
        } else {
            const digits = body[1..];
            if (digits.len == 0) return error.MalformedXML;
            for (digits) |d| {
                if (d < '0' or d > '9') return error.MalformedXML;
                if (cp > 0x10FFFF) return error.MalformedXML;
                cp = cp * 10 + (d - '0');
            }
        }

        if (!isValidXMLChar(cp)) return error.MalformedXML;
        const encoded_len = std.unicode.utf8Encode(@intCast(cp), &res.buf) catch return error.MalformedXML;
        res.len = @intCast(encoded_len);
        res.is_numeric_newline = (cp == 0x0A or cp == 0x0D);
    } else if (std.mem.eql(u8, body, "amp")) {
        res.buf[0] = '&';
        res.len = 1;
    } else if (std.mem.eql(u8, body, "lt")) {
        res.buf[0] = '<';
        res.len = 1;
    } else if (std.mem.eql(u8, body, "gt")) {
        res.buf[0] = '>';
        res.len = 1;
    } else if (std.mem.eql(u8, body, "quot")) {
        res.buf[0] = '"';
        res.len = 1;
    } else if (std.mem.eql(u8, body, "apos")) {
        res.buf[0] = '\'';
        res.len = 1;
    } else {
        return error.MalformedXML;
    }

    pos.* = semi + 1;
    return res;
}

fn isValidXMLChar(cp: u32) bool {
    return cp == 0x09 or cp == 0x0A or cp == 0x0D or
        (cp >= 0x20 and cp <= 0xD7FF) or
        (cp >= 0xE000 and cp <= 0xFFFD) or
        (cp >= 0x10000 and cp <= 0x10FFFF);
}

fn parseAttributeValue(allocator: Allocator, vml: []const u8, pos: *usize, quote: u8) ParseError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    while (pos.* < vml.len) {
        const b = vml[pos.*];
        if (b == quote) {
            pos.* += 1;
            return out.toOwnedSlice(allocator);
        }
        if (b == '<') return error.MalformedXML;
        if (b == '&') {
            const decoded = try decodeEntityRef(vml, pos);
            try out.appendSlice(allocator, decoded.slice());
        } else if (b == '\r') {
            if (pos.* + 1 < vml.len and vml[pos.* + 1] == '\n') {
                pos.* += 2;
            } else {
                pos.* += 1;
            }
            try out.append(allocator, ' ');
        } else if (b == '\n' or b == '\t') {
            pos.* += 1;
            try out.append(allocator, ' ');
        } else {
            try out.append(allocator, b);
            pos.* += 1;
        }
    }

    return error.MalformedXML;
}

fn readXMLName(s: []const u8, pos: *usize) ?[]const u8 {
    const start = pos.*;
    if (pos.* >= s.len) return null;

    const first_len = std.unicode.utf8ByteSequenceLength(s[pos.*]) catch return null;
    if (pos.* + first_len > s.len) return null;
    const first_cp = std.unicode.utf8Decode(s[pos.* .. pos.* + first_len]) catch return null;
    if (!isXMLNameStartChar(first_cp)) return null;
    pos.* += first_len;

    while (pos.* < s.len) {
        const step = std.unicode.utf8ByteSequenceLength(s[pos.*]) catch break;
        if (pos.* + step > s.len) break;
        const cp = std.unicode.utf8Decode(s[pos.* .. pos.* + step]) catch break;
        if (!isXMLNameChar(cp)) break;
        pos.* += step;
    }

    return s[start..pos.*];
}

fn isXMLNameStartChar(cp: u21) bool {
    return cp == ':' or
        (cp >= 'A' and cp <= 'Z') or
        cp == '_' or
        (cp >= 'a' and cp <= 'z') or
        (cp >= 0xC0 and cp <= 0xD6) or
        (cp >= 0xD8 and cp <= 0xF6) or
        (cp >= 0xF8 and cp <= 0x2FF) or
        (cp >= 0x370 and cp <= 0x37D) or
        (cp >= 0x37F and cp <= 0x1FFF) or
        (cp >= 0x200C and cp <= 0x200D) or
        (cp >= 0x2070 and cp <= 0x218F) or
        (cp >= 0x2C00 and cp <= 0x2FEF) or
        (cp >= 0x3001 and cp <= 0xD7FF) or
        (cp >= 0xF900 and cp <= 0xFDCF) or
        (cp >= 0xFDF0 and cp <= 0xFFFD) or
        (cp >= 0x10000 and cp <= 0xEFFFF);
}

fn isXMLNameChar(cp: u21) bool {
    return isXMLNameStartChar(cp) or
        cp == '-' or
        cp == '.' or
        (cp >= '0' and cp <= '9') or
        cp == 0xB7 or
        (cp >= 0x0300 and cp <= 0x036F) or
        (cp >= 0x203F and cp <= 0x2040);
}

// =============================================================================
// Control State & Interaction States Inference
// =============================================================================

fn findAttr(attrs: []const types.KeyValue, name: []const u8) ?[]const u8 {
    for (attrs) |kv| {
        if (std.mem.eql(u8, kv.key, name)) return kv.value;
    }
    return null;
}

fn inferControlState(
    allocator: Allocator,
    tag_name: []const u8,
    attrs: []const types.KeyValue,
) Allocator.Error!types.ControlState {
    // Text controls (SwiftUI, Jetpack Compose, Qt Quick, TUI)
    if (std.mem.eql(u8, tag_name, "TextField") or
        std.mem.eql(u8, tag_name, "SecureField") or
        std.mem.eql(u8, tag_name, "TextEditor") or
        std.mem.eql(u8, tag_name, "OutlinedTextField") or
        std.mem.eql(u8, tag_name, "TextInput"))
    {
        const raw_val = findAttr(attrs, "value") orelse findAttr(attrs, "text") orelse "";
        const sel_start: ?i32 = if (findAttr(attrs, "selectionStart")) |s|
            std.fmt.parseInt(i32, s, 10) catch null
        else
            null;
        const sel_end: ?i32 = if (findAttr(attrs, "selectionEnd")) |s|
            std.fmt.parseInt(i32, s, 10) catch null
        else
            null;
        return .{ .text = .{
            .value = try allocator.dupe(u8, raw_val),
            .selection_start = sel_start,
            .selection_end = sel_end,
        } };
    }

    // Boolean toggle controls
    if (std.mem.eql(u8, tag_name, "Toggle") or
        std.mem.eql(u8, tag_name, "Switch") or
        std.mem.eql(u8, tag_name, "Checkbox"))
    {
        return .{ .checked = readFirstBool(attrs, &.{ "isOn", "checked", "isChecked" }) };
    }

    if (std.mem.eql(u8, tag_name, "DisclosureGroup")) {
        return .{ .checked = readFirstBool(attrs, &.{"isExpanded"}) };
    }

    // Numeric range controls
    if (std.mem.eql(u8, tag_name, "Slider") or
        std.mem.eql(u8, tag_name, "Stepper") or
        std.mem.eql(u8, tag_name, "Gauge"))
    {
        const val = if (findAttr(attrs, "value")) |v| parseFiniteDecimalDouble(v) orelse 0.0 else 0.0;
        const min_val = if (findAttr(attrs, "min") orelse findAttr(attrs, "lowerBound")) |v|
            parseFiniteDecimalDouble(v)
        else
            null;
        const max_val = if (findAttr(attrs, "max") orelse findAttr(attrs, "upperBound")) |v|
            parseFiniteDecimalDouble(v)
        else
            null;
        const step_val = if (findAttr(attrs, "step")) |v| parseFiniteDecimalDouble(v) else null;
        return .{ .numeric = .{
            .value = val,
            .min = min_val,
            .max = max_val,
            .step = step_val,
        } };
    }

    // Selection controls
    if (std.mem.eql(u8, tag_name, "Picker") or std.mem.eql(u8, tag_name, "TabView")) {
        if (findAttr(attrs, "values")) |raw_values| {
            return .{ .selection = try parseCommaSeparatedList(allocator, raw_values) };
        }
        if (findAttr(attrs, "selection") orelse findAttr(attrs, "value")) |single| {
            if (single.len == 0) {
                return .{ .selection = &.{} };
            }
            if (readFirstBool(attrs, &.{"multiple"})) {
                return .{ .selection = try parseCommaSeparatedList(allocator, single) };
            }
            const items = try allocator.alloc([]const u8, 1);
            errdefer allocator.free(items);
            items[0] = try allocator.dupe(u8, single);
            return .{ .selection = items };
        }
        return .{ .selection = &.{} };
    }

    if (std.mem.eql(u8, tag_name, "DatePicker")) {
        const iso = findAttr(attrs, "selection") orelse findAttr(attrs, "value") orelse findAttr(attrs, "date") orelse "";
        return .{ .date = try allocator.dupe(u8, iso) };
    }

    if (std.mem.eql(u8, tag_name, "MultiDatePicker")) {
        const raw = findAttr(attrs, "selection") orelse
            findAttr(attrs, "values") orelse
            findAttr(attrs, "value") orelse
            findAttr(attrs, "dates") orelse
            "";
        return .{ .multi_date = try parseStringList(allocator, raw) };
    }

    if (std.mem.eql(u8, tag_name, "ColorPicker")) {
        const css = findAttr(attrs, "selection") orelse findAttr(attrs, "value") orelse findAttr(attrs, "color") orelse "";
        return .{ .color = try allocator.dupe(u8, css) };
    }

    return .none;
}

/// Infers initial `ControlState` for any custom element given an explicit
/// `ControlStateSchema` declared in a registered `DialectManifest`.
pub fn inferControlStateForSchema(
    allocator: Allocator,
    schema: types.ControlStateSchema,
    attrs: []const types.KeyValue,
) Allocator.Error!types.ControlState {
    return switch (schema) {
        .none => .none,
        .text => blk: {
            const raw_val = findAttr(attrs, "value") orelse findAttr(attrs, "text") orelse "";
            const sel_start: ?i32 = if (findAttr(attrs, "selectionStart")) |s|
                std.fmt.parseInt(i32, s, 10) catch null
            else
                null;
            const sel_end: ?i32 = if (findAttr(attrs, "selectionEnd")) |s|
                std.fmt.parseInt(i32, s, 10) catch null
            else
                null;
            break :blk .{ .text = .{
                .value = try allocator.dupe(u8, raw_val),
                .selection_start = sel_start,
                .selection_end = sel_end,
            } };
        },
        .checked => .{ .checked = readFirstBool(attrs, &.{ "isOn", "checked", "isChecked", "isExpanded" }) },
        .selection => blk: {
            if (findAttr(attrs, "values")) |raw_values| {
                break :blk .{ .selection = try parseCommaSeparatedList(allocator, raw_values) };
            }
            if (findAttr(attrs, "selection") orelse findAttr(attrs, "value")) |single| {
                if (single.len == 0) {
                    break :blk .{ .selection = &.{} };
                }
                if (readFirstBool(attrs, &.{"multiple"})) {
                    break :blk .{ .selection = try parseCommaSeparatedList(allocator, single) };
                }
                const items = try allocator.alloc([]const u8, 1);
                errdefer allocator.free(items);
                items[0] = try allocator.dupe(u8, single);
                break :blk .{ .selection = items };
            }
            break :blk .{ .selection = &.{} };
        },
        .numeric => blk: {
            const val = if (findAttr(attrs, "value")) |v| parseFiniteDecimalDouble(v) orelse 0.0 else 0.0;
            const min_val = if (findAttr(attrs, "min") orelse findAttr(attrs, "lowerBound")) |v|
                parseFiniteDecimalDouble(v)
            else
                null;
            const max_val = if (findAttr(attrs, "max") orelse findAttr(attrs, "upperBound")) |v|
                parseFiniteDecimalDouble(v)
            else
                null;
            const step_val = if (findAttr(attrs, "step")) |v| parseFiniteDecimalDouble(v) else null;
            break :blk .{ .numeric = .{
                .value = val,
                .min = min_val,
                .max = max_val,
                .step = step_val,
            } };
        },
        .date => blk: {
            const iso = findAttr(attrs, "selection") orelse findAttr(attrs, "value") orelse findAttr(attrs, "date") orelse "";
            break :blk .{ .date = try allocator.dupe(u8, iso) };
        },
        .multi_date => blk: {
            const raw = findAttr(attrs, "selection") orelse
                findAttr(attrs, "values") orelse
                findAttr(attrs, "value") orelse
                findAttr(attrs, "dates") orelse
                "";
            break :blk .{ .multi_date = try parseStringList(allocator, raw) };
        },
        .color => blk: {
            const css = findAttr(attrs, "selection") orelse findAttr(attrs, "value") orelse findAttr(attrs, "color") orelse "";
            break :blk .{ .color = try allocator.dupe(u8, css) };
        },
    };
}

pub fn inferInteractionStates(attrs: []const types.KeyValue, control_state: types.ControlState) u32 {
    var states: u32 = 0;
    if (readFirstBool(attrs, &.{"disabled"})) {
        states |= types.InteractionStates.disabled;
    }
    switch (control_state) {
        .checked => |is_checked| {
            if (is_checked) states |= types.InteractionStates.checked;
        },
        else => {},
    }
    return states;
}

fn parseFiniteDecimalDouble(raw: []const u8) ?f64 {
    const trimmed = trimASCII(raw);
    if (trimmed.len == 0) return null;
    const unsigned = if (trimmed[0] == '+' or trimmed[0] == '-') trimmed[1..] else trimmed;
    if (unsigned.len >= 2 and unsigned[0] == '0' and (unsigned[1] == 'x' or unsigned[1] == 'X')) {
        return null;
    }
    if (std.mem.indexOfScalar(u8, trimmed, '_') != null) return null;
    const val = std.fmt.parseFloat(f64, trimmed) catch return null;
    if (!std.math.isFinite(val)) return null;
    return val;
}

fn parseCommaSeparatedList(allocator: Allocator, raw: []const u8) Allocator.Error![]const []const u8 {
    if (raw.len == 0) return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |s| allocator.free(s);
        list.deinit(allocator);
    }
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const trimmed = trimASCII(part);
        if (trimmed.len == 0) continue;
        try list.append(allocator, try allocator.dupe(u8, trimmed));
    }
    return list.toOwnedSlice(allocator);
}

fn parseStringList(allocator: Allocator, raw: []const u8) Allocator.Error![]const []const u8 {
    const trimmed = trimASCII(raw);
    if (trimmed.len == 0) return &.{};
    if (trimmed[0] == '[') {
        if (std.json.parseFromSlice([]const []const u8, allocator, trimmed, .{})) |parsed| {
            defer parsed.deinit();
            return try types.dupeStringSlice(allocator, parsed.value);
        } else |_| {}
    }
    return parseCommaSeparatedList(allocator, trimmed);
}

// =============================================================================
// Low-level String / Whitespace Helpers
// =============================================================================

fn isASCIIWhitespace(b: u8) bool {
    return b == 0x20 or b == 0x09 or b == 0x0A or b == 0x0D;
}

fn skipASCIIWhitespace(s: []const u8, pos: *usize) void {
    while (pos.* < s.len and isASCIIWhitespace(s[pos.*])) : (pos.* += 1) {}
}

fn trimASCII(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn startsWithAt(s: []const u8, pos: usize, prefix: []const u8) bool {
    return pos + prefix.len <= s.len and std.mem.eql(u8, s[pos .. pos + prefix.len], prefix);
}

fn containsNewlineByte(s: []const u8) bool {
    for (s) |b| {
        if (b == 0x0A or b == 0x0D) return true;
    }
    return false;
}

fn normalizeLineEndings(allocator: Allocator, raw: []const u8) Allocator.Error![]u8 {
    if (raw.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendNormalizedLineEndings(&out, allocator, raw);
    return out.toOwnedSlice(allocator);
}

fn appendNormalizedLineEndings(out: *std.ArrayList(u8), allocator: Allocator, raw: []const u8) Allocator.Error!void {
    try out.ensureUnusedCapacity(allocator, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\r') {
            if (i + 1 < raw.len and raw[i + 1] == '\n') {
                i += 2;
            } else {
                i += 1;
            }
            out.appendAssumeCapacity('\n');
        } else {
            out.appendAssumeCapacity(raw[i]);
            i += 1;
        }
    }
}

// =============================================================================
// Unit Tests
// =============================================================================

fn findElementByTag(root: *const types.SubtreeNode, tag: []const u8) ?*const types.SubtreeNode {
    var stack: [64]*const types.SubtreeNode = undefined;
    var top: usize = 0;
    stack[0] = root;
    top = 1;
    while (top > 0) {
        top -= 1;
        const cur = stack[top];
        if (cur.kind == .element and std.mem.eql(u8, cur.tag_name, tag)) return cur;
        var i = cur.children.len;
        while (i > 0) {
            i -= 1;
            if (top < stack.len) {
                stack[top] = &cur.children[i];
                top += 1;
            }
        }
    }
    return null;
}

test "parseRaw preserves exact case, entities, numeric UTF-8 refs, CDATA, inline spaces, and template kind" {
    const allocator = std.testing.allocator;
    const vml =
        \\<VStack spacing="12" style="padding: 16px;">
        \\  <Button action="saveItem">
        \\    <Label template="label">
        \\      <Image template="icon" systemName="star.fill" />
        \\      <Text template="title">Save &amp; Go &#x1F525; &#65;</Text>
        \\    </Label>
        \\  </Button>
        \\  <HStack><Text>A</Text> <Text>B</Text></HStack>
        \\  <Text id="cdata"><![CDATA[
        \\]]></Text>
        \\  <Text id="commentSpace">   <!-- c --></Text>
        \\  <template id="rowTemplate"><HStack><Text>Row</Text></HStack></template>
        \\</VStack>
    ;

    var next_id: types.NodeID = 1;
    var doc = try parseRaw(allocator, vml, &next_id);
    defer doc.deinit(allocator);

    try std.testing.expectEqual(@as(types.NodeID, 1), doc.id);
    try std.testing.expectEqual(types.NodeKind.document, doc.kind);
    try std.testing.expectEqual(@as(usize, 1), doc.children.len);
    try std.testing.expect(next_id > 1);

    const vstack = &doc.children[0];
    try std.testing.expectEqualStrings("VStack", vstack.tag_name);
    try std.testing.expectEqualStrings("12", vstack.getAttribute("spacing").?);
    try std.testing.expectEqual(@as(usize, 5), vstack.children.len);

    // Button -> Label -> Text with &amp; + hex fire emoji + decimal 'A'
    const label = &vstack.children[0].children[0];
    try std.testing.expectEqualStrings("Label", label.tag_name);
    const title_text = &label.children[1].children[0];
    try std.testing.expectEqual(types.NodeKind.text, title_text.kind);
    try std.testing.expectEqualStrings("Save & Go \u{1F525} A", title_text.text_value);

    // Inline space between sibling <Text> elements is preserved.
    const hstack = &vstack.children[1];
    try std.testing.expectEqual(@as(usize, 3), hstack.children.len);
    try std.testing.expectEqualStrings(" ", hstack.children[1].text_value);

    // CDATA newline is never stripped.
    try std.testing.expectEqualStrings("\n", vstack.children[2].children[0].text_value);

    // Inline spaces before comment are preserved.
    try std.testing.expectEqual(@as(usize, 2), vstack.children[3].children.len);
    try std.testing.expectEqualStrings("   ", vstack.children[3].children[0].text_value);
    try std.testing.expectEqual(types.NodeKind.comment, vstack.children[3].children[1].kind);

    // <template> gets NodeKind.template.
    try std.testing.expectEqual(types.NodeKind.template, vstack.children[4].kind);
    try std.testing.expectEqualStrings("rowTemplate", vstack.children[4].getAttribute("id").?);
}

test "parseRaw preserves numeric newline entities &#10; and &#x0A; while stripping literal indentation" {
    const allocator = std.testing.allocator;
    const vml =
        \\<VStack>
        \\  <Text id="lf">&#10;</Text>
        \\  <Text id="hex">&#x0A;</Text>
        \\  <Text id="cr">&#13;</Text>
        \\</VStack>
    ;

    var next_id: types.NodeID = 1;
    var doc = try parseRaw(allocator, vml, &next_id);
    defer doc.deinit(allocator);

    const vstack = &doc.children[0];
    try std.testing.expectEqual(@as(usize, 3), vstack.children.len);
    try std.testing.expectEqualStrings("\n", vstack.children[0].children[0].text_value);
    try std.testing.expectEqualStrings("\n", vstack.children[1].children[0].text_value);
    try std.testing.expectEqualStrings("\r", vstack.children[2].children[0].text_value);
}

test "parseRaw drops only the white space of XML" {
    const allocator = std.testing.allocator;
    const vml =
        \\<VStack>
        \\  <Text>
        \\  </Text>
        \\  <Text>
        \\    &#160;
        \\  </Text>
        \\</VStack>
    ;

    var next_id: types.NodeID = 1;
    var doc = try parseRaw(allocator, vml, &next_id);
    defer doc.deinit(allocator);

    const vstack = &doc.children[0];
    try std.testing.expectEqual(@as(usize, 0), vstack.children[0].children.len);
    try std.testing.expectEqual(@as(usize, 1), vstack.children[1].children.len);
    try std.testing.expectEqualStrings("\n    \u{A0}\n  ", vstack.children[1].children[0].text_value);
}

test "DTD, ENTITY, ATTLIST, ELEMENT, NOTATION, PI bypass rejection and safe doctype acceptance" {
    const allocator = std.testing.allocator;

    const accepted = [_][]const u8{
        "<!doctype swiftui+vml><VStack><Text>One</Text></VStack>",
        "<!DOCTYPE swiftui+vml>\n<VStack><Text>Two</Text></VStack>",
        "<!DocType   SwiftUI+VML   >\n<VStack><Text>Three</Text></VStack>",
        "<!doctype vml><VStack><Text>Four</Text></VStack>",
        "<!doctype jetpack+vml><VStack><Text>Compose</Text></VStack>",
        "\xEF\xBB\xBF<!doctype swiftui+vml>\n<VStack><Text>BOM</Text></VStack>",
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!doctype swiftui+vml>\n<VStack><Text>XMLDecl</Text></VStack>",
        "<!-- <!doctype swiftui+vml> -->\n<!doctype swiftui+vml>\n<VStack><Text>CommentPlusReal</Text></VStack>",
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?><!-- <!DOCTYPE fake> --><VStack><Text><![CDATA[<!DOCTYPE literal>]]></Text></VStack>",
    };

    for (accepted) |vml| {
        var cursor: types.NodeID = 1;
        var doc = try parseRaw(allocator, vml, &cursor);
        defer doc.deinit(allocator);
        try std.testing.expect(cursor > 1);
    }

    const security_rejected = [_][]const u8{
        "<!DOCTYPE foo [<!ENTITY lol \"lol\">]><VStack><Text>&lol;</Text></VStack>",
        "<!DOCTYPE swiftui+vml [<!ENTITY xxe \"boom\">]><VStack/>",
        "<!DOCTYPE swiftui+vml []><VStack/>",
        "<!DOCTYPE swiftui+vml SYSTEM \"http://example.com/vml.dtd\"><VStack/>",
        "<!DOCTYPE swiftui+vml PUBLIC \"-//W3C//DTD VML//EN\" \"http://example.com/vml.dtd\"><VStack/>",
        "<!DOCTYPE vml \"quoted\"><VStack/>",
        "<!DOCTYPE swiftui+vml extra><VStack/>",
        "<!DOCTYPE html><VStack/>",
        "<!DOCTYPE vml2><VStack/>",
        "<!DOCTYPE swift_ui+vml><VStack/>",
        "<!DOCTYPE +vml><VStack/>",
        "<!doctype swiftui+vml/><VStack/>",
        "<!ENTITY x \"y\"><VStack/>",
        "<!ATTLIST VStack evil CDATA \"x\"><VStack/>",
        "<!ELEMENT VStack ANY><VStack/>",
        "<!NOTATION gif SYSTEM \"image/gif\"><VStack/>",
        "<!doctype swiftui+vml><!doctype swiftui+vml><VStack/>",
        "<VStack><!doctype swiftui+vml></VStack>",
        "stray<!doctype swiftui+vml><VStack/>",
        "<?pi <!-- ?><!DOCTYPE root [<!ATTLIST VStack evil CDATA \"injected\">]><VStack/>",
        "<?pi <![CDATA[ ?><!DOCTYPE root [<!ENTITY xxe SYSTEM \"file:///etc/passwd\">]><VStack/>",
        "<?pi <!DOCTYPE root [<!ENTITY x \"y\">]> ?><VStack/>",
    };

    for (security_rejected) |payload| {
        var cursor: types.NodeID = 77;
        try std.testing.expectError(error.SecurityViolation, parseRaw(allocator, payload, &cursor));
        try std.testing.expectEqual(@as(types.NodeID, 77), cursor);
    }

    // Invalid PIs and malformed XML leave cursor untouched.
    var cursor: types.NodeID = 55;
    try std.testing.expectError(error.EmptyDocument, parseRaw(allocator, "   \r\n\t ", &cursor));
    try std.testing.expectEqual(@as(types.NodeID, 55), cursor);
    try std.testing.expectError(error.MalformedXML, parseRaw(allocator, "<?pi unterminated <VStack/>", &cursor));
    try std.testing.expectEqual(@as(types.NodeID, 55), cursor);
    try std.testing.expectError(error.MalformedXML, parseRaw(allocator, "<VStack><Text>Mismatch</VStack>", &cursor));
    try std.testing.expectEqual(@as(types.NodeID, 55), cursor);
    try std.testing.expectError(error.MalformedXML, parseRaw(allocator, "<!doctype swiftui+vml>", &cursor));
    try std.testing.expectEqual(@as(types.NodeID, 55), cursor);
}

test "u64.max next_node_id wraparound never assigns 0 and restores cursor on error" {
    const allocator = std.testing.allocator;
    var max_cursor: types.NodeID = std.math.maxInt(u64);
    var doc = try parseRaw(allocator, "<VStack><Text>Hi</Text></VStack>", &max_cursor);
    defer doc.deinit(allocator);

    try std.testing.expectEqual(std.math.maxInt(u64), doc.id);
    try std.testing.expectEqual(@as(types.NodeID, 1), doc.children[0].id);
    try std.testing.expectEqual(@as(types.NodeID, 2), doc.children[0].children[0].id);
    try std.testing.expectEqual(@as(types.NodeID, 3), doc.children[0].children[0].children[0].id);
    try std.testing.expectEqual(@as(types.NodeID, 4), max_cursor);

    // Starting at 0 also never assigns 0.
    var zero_cursor: types.NodeID = 0;
    var doc2 = try parseRaw(allocator, "<VStack/>", &zero_cursor);
    defer doc2.deinit(allocator);
    try std.testing.expectEqual(@as(types.NodeID, 1), doc2.id);
    try std.testing.expectEqual(@as(types.NodeID, 2), doc2.children[0].id);
    try std.testing.expectEqual(@as(types.NodeID, 3), zero_cursor);
}

test "control-state inference and unified boolAttribute rules across dialects" {
    const allocator = std.testing.allocator;
    const vml =
        \\<Form>
        \\  <TextField value="hello" selectionStart="1" selectionEnd="5" />
        \\  <SecureField text="s3cr3t" />
        \\  <TextEditor />
        \\  <OutlinedTextField value="compose" />
        \\  <TextInput value="tui" />
        \\  <Toggle isOn="true" />
        \\  <Toggle id="tog-false" isOn="false" checked="true" />
        \\  <Toggle id="tog-upper" isOn="FALSE" />
        \\  <Switch checked="true" />
        \\  <Checkbox isChecked="1" />
        \\  <DisclosureGroup isExpanded="true" />
        \\  <Slider value="42.5" min="0" max="100" step="0.5" />
        \\  <Stepper value="0X10" lowerBound="NaN" upperBound="Infinity" step="-0x1.5p1" />
        \\  <Gauge value="75" min="0" max="100" />
        \\  <Picker selection="swift" />
        \\  <TabView values="home, search, profile" />
        \\  <DatePicker selection="2026-12-09T10:30:00Z" />
        \\  <MultiDatePicker values="2026-12-09, 2026-12-10" />
        \\  <ColorPicker value="#ff5500" />
        \\  <Button disabled="">Disabled</Button>
        \\</Form>
    ;

    var next_id: types.NodeID = 100;
    var doc = try parseRaw(allocator, vml, &next_id);
    defer doc.deinit(allocator);
    const form = &doc.children[0];

    try std.testing.expectEqualStrings("hello", form.children[0].control_state.text.value);
    try std.testing.expectEqual(@as(?i32, 1), form.children[0].control_state.text.selection_start);
    try std.testing.expectEqual(@as(?i32, 5), form.children[0].control_state.text.selection_end);
    try std.testing.expectEqualStrings("s3cr3t", form.children[1].control_state.text.value);
    try std.testing.expectEqualStrings("", form.children[2].control_state.text.value);
    try std.testing.expectEqualStrings("compose", form.children[3].control_state.text.value);
    try std.testing.expectEqualStrings("tui", form.children[4].control_state.text.value);

    // Toggle isOn="true"
    try std.testing.expectEqual(true, form.children[5].control_state.checked);
    try std.testing.expect((form.children[5].interaction_states & types.InteractionStates.checked) != 0);

    // Toggle isOn="false" is NOT overridden by checked="true"
    try std.testing.expectEqual(false, form.children[6].control_state.checked);
    try std.testing.expect((form.children[6].interaction_states & types.InteractionStates.checked) == 0);

    // "FALSE" is not a known value, so the toggle has its default.
    try std.testing.expectEqual(false, form.children[7].control_state.checked);
    try std.testing.expectEqual(true, form.children[8].control_state.checked);
    try std.testing.expectEqual(true, form.children[9].control_state.checked);
    try std.testing.expectEqual(true, form.children[10].control_state.checked);

    // Slider & Stepper (hex/NaN/Infinity rejected) & Gauge
    try std.testing.expectEqual(@as(f64, 42.5), form.children[11].control_state.numeric.value);
    try std.testing.expectEqual(@as(?f64, 0.0), form.children[11].control_state.numeric.min);
    try std.testing.expectEqual(@as(?f64, 100.0), form.children[11].control_state.numeric.max);
    try std.testing.expectEqual(@as(?f64, 0.5), form.children[11].control_state.numeric.step);

    try std.testing.expectEqual(@as(f64, 0.0), form.children[12].control_state.numeric.value);
    try std.testing.expectEqual(@as(?f64, null), form.children[12].control_state.numeric.min);
    try std.testing.expectEqual(@as(?f64, null), form.children[12].control_state.numeric.max);
    try std.testing.expectEqual(@as(?f64, null), form.children[12].control_state.numeric.step);

    try std.testing.expectEqual(@as(f64, 75.0), form.children[13].control_state.numeric.value);

    // Picker, TabView, DatePicker, MultiDatePicker, ColorPicker
    try std.testing.expectEqual(@as(usize, 1), form.children[14].control_state.selection.len);
    try std.testing.expectEqualStrings("swift", form.children[14].control_state.selection[0]);
    try std.testing.expectEqual(@as(usize, 3), form.children[15].control_state.selection.len);
    try std.testing.expectEqualStrings("search", form.children[15].control_state.selection[1]);
    try std.testing.expectEqualStrings("2026-12-09T10:30:00Z", form.children[16].control_state.date);
    try std.testing.expectEqual(@as(usize, 2), form.children[17].control_state.multi_date.len);
    try std.testing.expectEqualStrings("#ff5500", form.children[18].control_state.color);

    // Button disabled="" -> InteractionStates.disabled
    try std.testing.expect((form.children[19].interaction_states & types.InteractionStates.disabled) != 0);
}

test "parseEnvelope extracts head metadata, FontFace, stylesheets, lifecycle templates, and encodes wire" {
    const allocator = std.testing.allocator;
    const vml =
        \\<!doctype swiftui+vml>
        \\<vml>
        \\  <head>
        \\    <title>Fyre Store</title>
        \\    <link rel="stylesheet" href="/styles/theme.vss" type="text/swiftui+vss" media="(prefers-color-scheme: dark)"/>
        \\    <link rel="alternate stylesheet" href="/styles/ignored.vss"/>
        \\    <style type="text/swiftui+vss">Text { font(.title); }</style>
        \\    <FontFace family="BrandSans" src="https://cdn.example.com/Brand.ttf" weight="semibold" fontStyle="italic" display="swap"/>
        \\    <VStack template="disconnected" presentation="overlay"><Text>Offline</Text></VStack>
        \\    <VStack template="error" presentation="replace"><Text>Boom</Text></VStack>
        \\  </head>
        \\  <body>
        \\    <VStack id="main">
        \\      <Text>Hello World</Text>
        \\      <VStack template="error"><Text>Body slot is NOT lifecycle</Text></VStack>
        \\    </VStack>
        \\  </body>
        \\</vml>
    ;

    var next_id: types.NodeID = 1;
    var env = try parseEnvelope(allocator, vml, &next_id);
    defer env.deinit(allocator);

    try std.testing.expectEqualStrings("Fyre Store", env.title.?);
    try std.testing.expectEqual(@as(usize, 1), env.stylesheet_links.len);
    try std.testing.expectEqualStrings("/styles/theme.vss", env.stylesheet_links[0].href);
    try std.testing.expectEqualStrings("text/swiftui+vss", env.stylesheet_links[0].media_type.?);
    try std.testing.expectEqualStrings("(prefers-color-scheme: dark)", env.stylesheet_links[0].media_query.?);

    try std.testing.expectEqual(@as(usize, 1), env.inline_styles.len);
    try std.testing.expectEqualStrings("text/swiftui+vss", env.inline_styles[0].media_type.?);
    try std.testing.expectEqualStrings("Text { font(.title); }", env.inline_styles[0].body);

    try std.testing.expectEqual(@as(usize, 1), env.font_faces.len);
    try std.testing.expect(env.font_faces[0].node_id > 0);
    try std.testing.expectEqualStrings("BrandSans", env.font_faces[0].family);
    try std.testing.expectEqualStrings("https://cdn.example.com/Brand.ttf", env.font_faces[0].src_url.?);
    try std.testing.expectEqual(@as(u16, 600), env.font_faces[0].weight);
    try std.testing.expectEqual(types.FontStyle.italic, env.font_faces[0].style);
    try std.testing.expectEqual(types.FontDisplay.swap, env.font_faces[0].display);

    try std.testing.expectEqual(@as(usize, 2), env.lifecycle_templates.len);
    try std.testing.expectEqual(types.LifecycleKind.disconnected, env.lifecycle_templates[0].kind);
    try std.testing.expectEqual(types.LifecyclePresentation.overlay, env.lifecycle_templates[0].presentation);
    try std.testing.expect(env.lifecycle_templates[0].node.getAttribute("template") == null);
    try std.testing.expectEqual(types.LifecycleKind.@"error", env.lifecycle_templates[1].kind);
    try std.testing.expectEqual(types.LifecyclePresentation.replace, env.lifecycle_templates[1].presentation);

    // Body subtree is unwrapped cleanly.
    try std.testing.expectEqualStrings("VStack", env.root.tag_name);
    try std.testing.expectEqualStrings("main", env.root.getAttribute("id").?);

    // Wire round-trip via encodeEnvelopeResult / decodeEnvelopeResult.
    const wire_bytes = try encodeEnvelopeResult(allocator, &env);
    defer allocator.free(wire_bytes);

    var decoded = try decodeEnvelopeResult(allocator, wire_bytes);
    defer decoded.deinit(allocator);
    try std.testing.expectEqualStrings("Fyre Store", decoded.title.?);
    try std.testing.expectEqual(@as(usize, 1), decoded.stylesheet_links.len);
    try std.testing.expectEqual(@as(usize, 1), decoded.inline_styles.len);
    try std.testing.expectEqual(@as(usize, 1), decoded.font_faces.len);
    try std.testing.expectEqual(@as(usize, 2), decoded.lifecycle_templates.len);
    try std.testing.expectEqualStrings("VStack", decoded.root.tag_name);
}

test "parseEnvelope finds template=none only on a direct child of <head>" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { vml: []const u8, clears: bool, templates: usize }{
        .{ .vml = "<vml><head><Group template=\"none\"/></head><body><Text>A</Text></body></vml>", .clears = true, .templates = 0 },
        .{ .vml = "<vml><head><Group template=\" none \"/><Text template=\"error\">B</Text></head><body/></vml>", .clears = true, .templates = 1 },
        .{ .vml = "<vml><head><template template=\"none\"/></head><body/></vml>", .clears = true, .templates = 0 },
        .{ .vml = "<vml><head><Text template=\"error\">B</Text></head><body/></vml>", .clears = false, .templates = 1 },
        .{ .vml = "<vml><head><Group><Text template=\"none\"/></Group></head><body/></vml>", .clears = false, .templates = 0 },
        .{ .vml = "<vml><body><Text template=\"none\"/></body></vml>", .clears = false, .templates = 0 },
        .{ .vml = "<Text template=\"none\"/>", .clears = false, .templates = 0 },
    };
    for (cases) |case| {
        var cursor: types.NodeID = 1;
        var env = try parseEnvelope(allocator, case.vml, &cursor);
        defer env.deinit(allocator);
        try std.testing.expectEqual(case.clears, env.clears_saved_templates);
        try std.testing.expectEqual(case.templates, env.lifecycle_templates.len);
    }
}

test "parseEnvelope wraps multiple body children and bare fragments in synthetic Group" {
    const allocator = std.testing.allocator;

    var cursor: types.NodeID = 1;
    var multi_body = try parseEnvelope(
        allocator,
        "<vml><body><Text>One</Text><Text>Two</Text></body></vml>",
        &cursor,
    );
    defer multi_body.deinit(allocator);
    try std.testing.expectEqualStrings("Group", multi_body.root.tag_name);
    try std.testing.expectEqual(@as(usize, 2), multi_body.root.children.len);

    var bare_frag = try parseEnvelope(allocator, "<Text>A</Text><Text>B</Text>", &cursor);
    defer bare_frag.deinit(allocator);
    try std.testing.expectEqualStrings("Group", bare_frag.root.tag_name);
    try std.testing.expectEqual(@as(usize, 2), bare_frag.root.children.len);
}

test "parseRaw handles 2,000-deep nested tree iteratively without call-stack recursion" {
    const allocator = std.testing.allocator;
    const depth: usize = 2000;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    for (0..depth) |_| {
        try buf.appendSlice(allocator, "<G>");
    }
    try buf.appendSlice(allocator, "Leaf");
    for (0..depth) |_| {
        try buf.appendSlice(allocator, "</G>");
    }

    var cursor: types.NodeID = 1;
    var doc = try parseRaw(allocator, buf.items, &cursor);
    defer doc.deinit(allocator);

    var cur: *const types.SubtreeNode = &doc.children[0];
    var steps: usize = 1;
    while (cur.children.len > 0 and cur.children[0].kind == .element) : (steps += 1) {
        cur = &cur.children[0];
    }
    try std.testing.expectEqual(depth, steps);
    try std.testing.expectEqualStrings("Leaf", cur.children[0].text_value);

    // Exceeding MAX_PARSE_DEPTH returns DepthLimitExceeded cleanly with zero leaks.
    var deep_buf: std.ArrayList(u8) = .empty;
    defer deep_buf.deinit(allocator);
    for (0..(MAX_PARSE_DEPTH + 5)) |_| try deep_buf.appendSlice(allocator, "<G>");
    for (0..(MAX_PARSE_DEPTH + 5)) |_| try deep_buf.appendSlice(allocator, "</G>");
    var saved_cursor: types.NodeID = 123;
    try std.testing.expectError(error.DepthLimitExceeded, parseRaw(allocator, deep_buf.items, &saved_cursor));
    try std.testing.expectEqual(@as(types.NodeID, 123), saved_cursor);
}

test "strict XML 1.0 validation edge cases, JSON MultiDatePicker, Picker multiple, and template title isolation" {
    const allocator = std.testing.allocator;

    // Strict XML 1.0 rejections leaving cursor untouched.
    const malformed = [_][]const u8{
        "<VStack a=\"1\" a=\"2\"/>", // duplicate attribute
        "<VStack a=\"1\"b=\"2\"/>", // missing whitespace between attributes
        "<VStack a=\"x<y\"/>", // raw '<' in attribute value
        "<Text>bad ]]> sequence</Text>", // literal ']]>' in character data
        "<VStack><!-- bad -- comment --></VStack>", // '--' inside comment
        "<Text>&unknownEntity;</Text>", // unknown named entity
        "<Text>&#0;</Text>", // NUL char reference
        "<Text>&#xD800;</Text>", // surrogate char reference
        "<Text>A</Text><Text>B</Text>", // multiple roots in parseRaw
        "<?XML version=\"1.0\"?><VStack/>", // uppercase XML decl
        "<!-- c --><?xml version=\"1.0\"?><VStack/>", // XML decl not at doc start
        "<?xml encoding=\"UTF-8\"?><VStack/>", // XML decl missing version
        "\xFF\xFE<VStack/>", // invalid UTF-8
    };
    for (malformed) |bad| {
        var cursor: types.NodeID = 88;
        try std.testing.expectError(error.MalformedXML, parseRaw(allocator, bad, &cursor));
        try std.testing.expectEqual(@as(types.NodeID, 88), cursor);
    }

    // JSON array MultiDatePicker, single-quoted attributes, Picker multiple vs single.
    var cursor: types.NodeID = 1;
    var doc = try parseRaw(
        allocator,
        "<Form>" ++
            "<MultiDatePicker values='[\"2026-12-09\", \"2026-12-10\"]'/>" ++
            "<Picker selection='a, b' multiple='true'/>" ++
            "<Picker selection='a, b'/>" ++
            "</Form>",
        &cursor,
    );
    defer doc.deinit(allocator);
    const form = &doc.children[0];
    try std.testing.expectEqual(@as(usize, 2), form.children[0].control_state.multi_date.len);
    try std.testing.expectEqualStrings("2026-12-09", form.children[0].control_state.multi_date[0]);
    try std.testing.expectEqualStrings("2026-12-10", form.children[0].control_state.multi_date[1]);
    try std.testing.expectEqual(@as(usize, 2), form.children[1].control_state.selection.len);
    try std.testing.expectEqualStrings("b", form.children[1].control_state.selection[1]);
    try std.testing.expectEqual(@as(usize, 1), form.children[2].control_state.selection.len);
    try std.testing.expectEqualStrings("a, b", form.children[2].control_state.selection[0]);

    // parseEnvelope skips <template> titles and lifecycle template titles.
    var env_cursor: types.NodeID = 1;
    var env = try parseEnvelope(
        allocator,
        "<VStack><template><title>Hidden</title><VStack navigationTitle=\"HiddenNav\"/></template><title>Visible</title></VStack>",
        &env_cursor,
    );
    defer env.deinit(allocator);
    try std.testing.expectEqualStrings("Visible", env.title.?);

    var env2 = try parseEnvelope(
        allocator,
        "<VStack><template><title>OnlyInTemplate</title></template><Text>Body</Text></VStack>",
        &env_cursor,
    );
    defer env2.deinit(allocator);
    try std.testing.expect(env2.title == null);
}

test "v0.3.0 spec fixes: disabled=\"0\" is false and PascalCase <Link>/<Title> are UI elements, not metadata" {
    const allocator = std.testing.allocator;

    // 1. disabled="0" and disabled="false" => false; disabled="1", disabled="", disabled="disabled" => true
    var cursor: types.NodeID = 1;
    var doc = try parseRaw(
        allocator,
        "<VStack>" ++
            "<Button disabled=\"0\"/>" ++
            "<Button disabled=\"false\"/>" ++
            "<Button disabled=\"1\"/>" ++
            "<Button disabled=\"\"/>" ++
            "<Button disabled=\"disabled\"/>" ++
            "</VStack>",
        &cursor,
    );
    defer doc.deinit(allocator);
    const vstack = &doc.children[0];
    try std.testing.expect((vstack.children[0].interaction_states & types.InteractionStates.disabled) == 0);
    try std.testing.expect((vstack.children[1].interaction_states & types.InteractionStates.disabled) == 0);
    try std.testing.expect((vstack.children[2].interaction_states & types.InteractionStates.disabled) != 0);
    try std.testing.expect((vstack.children[3].interaction_states & types.InteractionStates.disabled) != 0);
    try std.testing.expect((vstack.children[4].interaction_states & types.InteractionStates.disabled) != 0);

    // 2. Exact lowercase envelope tags: <Link> and <Title> are NOT extracted as <link>/<title> metadata!
    var env_cursor: types.NodeID = 1;
    var env = try parseEnvelope(
        allocator,
        "<vml><head><title>Real Page Title</title></head>" ++
            "<body><VStack><Title>Card Heading</Title><Link rel=\"stylesheet\" href=\"/docs\">Read Docs</Link></VStack></body></vml>",
        &env_cursor,
    );
    defer env.deinit(allocator);
    try std.testing.expectEqualStrings("Real Page Title", env.title.?);
    try std.testing.expectEqual(@as(usize, 0), env.stylesheet_links.len);
    try std.testing.expectEqualStrings("VStack", env.root.tag_name);
    try std.testing.expectEqual(@as(usize, 2), env.root.children.len);
    try std.testing.expectEqualStrings("Title", env.root.children[0].tag_name);
    try std.testing.expectEqualStrings("Link", env.root.children[1].tag_name);
}

test "the content of <style> and <script> is raw text" {
    const allocator = std.testing.allocator;

    const cases = [_]struct { element: []const u8, text: []const u8 }{
        .{ .element = "<style>.a { &:hover { opacity(0.5); } }</style>", .text = ".a { &:hover { opacity(0.5); } }" },
        .{ .element = "<script>if (a < b && c > d) { e(\"&lt;\"); }</script>", .text = "if (a < b && c > d) { e(\"&lt;\"); }" },
        .{ .element = "<style type=\"a>b\">\r\n/* <!DOCTYPE x> <b> </styles> */</style>", .text = "\n/* <!DOCTYPE x> <b> </styles> */" },
        .{ .element = "<script>x</style></SCRIPT></script/></script\n>", .text = "x</style></SCRIPT></script/>" },
        .{ .element = "<style>\n<![CDATA[ a < b ]]>\n</style>", .text = "\n a < b \n" },
        .{ .element = "<style>a <![CDATA[ b ]]></style>", .text = "a <![CDATA[ b ]]>" },
        .{ .element = "<style></style>", .text = "" },
        .{ .element = "<script src=\"/a.js\"/>", .text = "" },
    };
    for (cases) |case| {
        const page = try std.fmt.allocPrint(allocator, "<VStack>{s}<Text>after</Text></VStack>", .{case.element});
        defer allocator.free(page);
        var next_id: types.NodeID = 1;
        var doc = try parseRaw(allocator, page, &next_id);
        defer doc.deinit(allocator);
        const kids = doc.children[0].children;
        try std.testing.expectEqual(@as(usize, 2), kids.len);
        try std.testing.expectEqual(@as(usize, if (case.text.len > 0) 1 else 0), kids[0].children.len);
        if (case.text.len > 0) try std.testing.expectEqualStrings(case.text, kids[0].children[0].text_value);
        try std.testing.expectEqualStrings("after", kids[1].children[0].text_value);
    }

    // `<Style>` is an ordinary element, and a missing closing tag is an error.
    const malformed = [_][]const u8{
        "<VStack><Style>a < b</Style></VStack>",
        "<VStack><style>a</VStack>",
        "<VStack><script>a</scripts></VStack>",
        "<VStack><script>a</script b></script></VStack>",
        "<style",
    };
    for (malformed) |page| {
        var next_id: types.NodeID = 9;
        try std.testing.expectError(error.MalformedXML, parseRaw(allocator, page, &next_id));
        try std.testing.expectEqual(@as(types.NodeID, 9), next_id);
    }
}

test "raw text does not leak when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: Allocator) !void {
            var next_id: types.NodeID = 1;
            var env = try parseEnvelope(allocator, "<vml><head><style> <![CDATA[a < b]]></style></head><body><Text>x</Text></body></vml>", &next_id);
            defer env.deinit(allocator);
            try std.testing.expectEqualStrings(" a < b", env.inline_styles[0].body);
        }
    }.run, .{});
}

test "boolean attributes are strict (VML 3.4)" {
    const cases = [_]struct { name: []const u8, value: []const u8, expected: ?bool }{
        .{ .name = "disabled", .value = "", .expected = true },
        .{ .name = "disabled", .value = "true", .expected = true },
        .{ .name = "disabled", .value = "1", .expected = true },
        .{ .name = "disabled", .value = "disabled", .expected = true },
        .{ .name = "disabled", .value = "false", .expected = false },
        .{ .name = "disabled", .value = "0", .expected = false },
        .{ .name = "disabled", .value = "checked", .expected = null },
        .{ .name = "disabled", .value = "TRUE", .expected = null },
        .{ .name = "disabled", .value = " true ", .expected = null },
        .{ .name = "isOn", .value = "true", .expected = true },
        .{ .name = "isOn", .value = "1", .expected = true },
        .{ .name = "isOn", .value = "false", .expected = false },
        .{ .name = "isOn", .value = "0", .expected = false },
        .{ .name = "isOn", .value = "", .expected = null },
        .{ .name = "isOn", .value = "isOn", .expected = null },
        .{ .name = "isExpanded", .value = "yes", .expected = null },
        .{ .name = "aria-hidden", .value = "", .expected = null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, boolValue(case.name, case.value));
        try std.testing.expectEqual(case.expected orelse false, readBool(case.name, case.value));
    }
    try std.testing.expect(!readBool("disabled", null));

    var next_id: types.NodeID = 1;
    var doc = try parseRaw(std.testing.allocator, "<Form><Toggle isOn=\"\" checked=\"true\" disabled=\"no\"/>" ++
        "<Checkbox checked=\"\"/><Picker multiple=\"yes\" selection=\"a,b\"/></Form>", &next_id);
    defer doc.deinit(std.testing.allocator);
    const form = doc.children[0].children;
    try std.testing.expect(!form[0].control_state.checked);
    try std.testing.expectEqual(@as(u32, 0), form[0].interaction_states);
    try std.testing.expect(form[1].control_state.checked);
    try std.testing.expectEqual(@as(usize, 1), form[2].control_state.selection.len);
}
