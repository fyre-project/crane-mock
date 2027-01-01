const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const wire = @import("wire.zig");
const vml_custom_elements = @import("vml_custom_elements.zig");
const control_values = @import("control_values.zig");
const unicode = @import("unicode.zig");
const Clock = @import("dates.zig").Clock;
const ElementRegistry = vml_custom_elements.DialectCustomElementRegistry;

/// Maximum permitted element nesting depth (comfortably handles 2,000+ deep trees iteratively).
pub const MAX_PARSE_DEPTH: usize = 4096;

/// Maximum permitted total nodes in a parsed VML document (aligned with `wire.MAX_TREE_NODES`).
pub const MAX_PARSE_NODES: usize = wire.MAX_TREE_NODES;

pub const ParseError = error{
    EmptyDocument,
    MalformedVML,
    SecurityViolation,
    DuplicateNodeID,
    DepthLimitExceeded,
    NodeLimitExceeded,
    OutOfMemory,
};

pub const NotShownText = struct {
    /// `vml` or `head`
    in: []const u8,
    first_words: []u8,
};

pub const EnvelopeResult = struct {
    /// The `<body>` of the page, also if the page has written none.
    root: types.SubtreeNode,
    /// The `<vml>` element that `root` was taken out of, with its `<head>`.
    shell: ?types.SubtreeNode = null,
    title: ?[]const u8 = null,
    /// In the order of the document
    stylesheets: []types.StylesheetElement = &.{},
    lifecycle_templates: []types.LifecycleTemplate = &.{},
    /// A direct child of `<head>` has `template="none"`.
    clears_saved_templates: bool = false,
    /// The first text that stands directly in `<vml>` or `<head>`. A page does not show it.
    not_shown: ?NotShownText = null,

    pub fn deinit(self: *EnvelopeResult, allocator: Allocator) void {
        self.root.deinit(allocator);
        if (self.shell) |*s| s.deinit(allocator);
        self.shell = null;
        if (self.title) |t| allocator.free(t);
        if (self.not_shown) |text| allocator.free(text.first_words);
        self.not_shown = null;
        types.freeStylesheetElements(allocator, self.stylesheets);
        types.freeLifecycleTemplates(allocator, self.lifecycle_templates);
        self.title = null;
        self.stylesheets = &.{};
        self.lifecycle_templates = &.{};
    }
};

/// The value of a boolean attribute that only has to be there, such as `disabled` (VML 3.4), or null if it is not a known one.
pub fn presenceBoolValue(name: []const u8, raw: []const u8) ?bool {
    if (std.mem.eql(u8, raw, name)) return true;
    return explicitBoolValue(name, raw);
}

/// The same for one that has to say it, such as `isOn`. An empty value, which an attribute without one has, means true. But an
/// `aria-` attribute has its default then, as WAI-ARIA says, and this returns null.
pub fn explicitBoolValue(name: []const u8, raw: []const u8) ?bool {
    if (raw.len == 0) return if (std.mem.startsWith(u8, name, "aria-")) null else true;
    if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "1")) return true;
    if (std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "0")) return false;
    return null;
}

/// Reads a boolean attribute that only has to be there. An unknown value counts as false, too.
pub fn readBool(name: []const u8, raw: ?[]const u8) bool {
    return presenceBoolValue(name, raw orelse return false) orelse false;
}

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

/// Strict case-sensitive VML parser (VML 9), matching `LocalVMLParser.parse`.
///
/// `elements` says which elements have a value (client-spec 3.4). Without it, none has one.
/// Returns a `.document` root `SubtreeNode`. A part of a page can have several elements, and no text beside them.
/// On error, `*next_node_id` is left unchanged.
/// Handles `u64.max` wraparound cleanly (wraps `u64.max -> 1`, never assigns `0`).
/// Strictly iterative — handles 2,000+ nested elements without call-stack recursion.
pub fn parseRaw(
    allocator: Allocator,
    vml: []const u8,
    elements: ?*const ElementRegistry,
    next_node_id: *types.NodeID,
) ParseError!types.SubtreeNode {
    return parseRawEx(allocator, vml, elements, .{}, next_node_id, null);
}

/// `clock` is for the dates in the page, here and below.
pub fn parseRawEx(
    allocator: Allocator,
    vml: []const u8,
    elements: ?*const ElementRegistry,
    clock: Clock,
    next_node_id: *types.NodeID,
    out_err_loc: ?*ParseLocation,
) ParseError!types.SubtreeNode {
    var local_next_id = next_node_id.*;
    var err_pos: usize = 0;
    const root = parseInternal(allocator, vml, elements, clock, &local_next_id, &err_pos) catch |err| {
        if (out_err_loc) |loc| loc.* = computeLineCol(vml, err_pos);
        return err;
    };
    next_node_id.* = local_next_id;
    return root;
}

pub fn parseEnvelope(
    allocator: Allocator,
    vml: []const u8,
    elements: ?*const ElementRegistry,
    next_node_id: *types.NodeID,
) ParseError!EnvelopeResult {
    return parseEnvelopeEx(allocator, vml, elements, .{}, next_node_id, null);
}

pub fn parseEnvelopeEx(
    allocator: Allocator,
    vml: []const u8,
    elements: ?*const ElementRegistry,
    clock: Clock,
    next_node_id: *types.NodeID,
    out_err_loc: ?*ParseLocation,
) ParseError!EnvelopeResult {
    var local_next_id = next_node_id.*;
    var err_pos: usize = 0;
    var doc = parseInternal(allocator, vml, elements, clock, &local_next_id, &err_pos) catch |err| {
        if (out_err_loc) |loc| loc.* = computeLineCol(vml, err_pos);
        return err;
    };
    defer doc.deinit(allocator);

    var title: ?[]const u8 = null;
    errdefer if (title) |t| allocator.free(t);

    var stylesheets: std.ArrayList(types.StylesheetElement) = .empty;
    errdefer {
        for (stylesheets.items) |*s| s.deinit(allocator);
        stylesheets.deinit(allocator);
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

    const not_shown = try findNotShownText(allocator, vml_el orelse &doc);
    errdefer if (not_shown) |text| allocator.free(text.first_words);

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
    //    to extract <title>/navigationTitle, <link rel="stylesheet">, and <style>.
    const page = vml_el orelse &doc;
    const body_el = findDirectElement(page, "body");
    {
        const WalkItem = struct {
            node: *const types.SubtreeNode,
            parent_is_head: bool,
            is_in_body: bool = false,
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

                if (std.mem.eql(u8, node.tag_name, "link") or std.mem.eql(u8, node.tag_name, "style")) {
                    var stylesheet = try readStylesheet(allocator, node) orelse continue;
                    errdefer stylesheet.deinit(allocator);
                    stylesheet.is_in_body = item.is_in_body;
                    try stylesheets.append(allocator, stylesheet);
                    continue;
                }
            }

            const is_head = node.kind == .element and std.mem.eql(u8, node.tag_name, "head");
            var idx = node.children.len;
            while (idx > 0) {
                idx -= 1;
                const child = &node.children[idx];
                const starts_body = if (body_el) |body| child == body else node == page and canBeDrawn(child);
                try walk_stack.append(allocator, .{
                    .node = child,
                    .parent_is_head = is_head,
                    .is_in_body = item.is_in_body or starts_body,
                });
            }
        }
    }

    // 3. Take the <body> out of the page.
    const body_root = try takeBody(allocator, page, &local_next_id);
    errdefer {
        var r = body_root;
        r.deinit(allocator);
    }

    const owned_stylesheets = try stylesheets.toOwnedSlice(allocator);
    errdefer types.freeStylesheetElements(allocator, owned_stylesheets);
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
        .stylesheets = owned_stylesheets,
        .lifecycle_templates = owned_templates,
        .clears_saved_templates = clears_saved_templates,
        .not_shown = not_shown,
    };
}

/// Encodes an `EnvelopeResult` into the `FYRE_WIRE_V2` deterministic binary format using `wire.Encoder`.
pub fn encodeEnvelopeResult(allocator: Allocator, res: *const EnvelopeResult) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    defer enc.deinit();

    try enc.writeSubtreeNode(&res.root);
    try enc.writeOptStr(res.title);

    try enc.writeU32(@intCast(res.stylesheets.len));
    for (res.stylesheets) |*stylesheet| {
        try enc.writeU8(@intFromEnum(stylesheet.source));
        try enc.writeStr(stylesheet.source.text());
        try enc.writeOptStr(stylesheet.media_type);
        try enc.writeOptStr(stylesheet.media_query);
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

    const stylesheet_count = try dec.readU32();
    try dec.checkListPrealloc(stylesheet_count, wire.MAX_LIST_ITEMS, 7);
    const stylesheets: []types.StylesheetElement = if (stylesheet_count == 0) &.{} else try allocator.alloc(types.StylesheetElement, stylesheet_count);
    var stylesheets_built: usize = 0;
    errdefer {
        for (stylesheets[0..stylesheets_built]) |*s| s.deinit(allocator);
        if (stylesheet_count > 0) allocator.free(stylesheets);
    }
    for (stylesheets) |*stylesheet| {
        const kind = try dec.readU8();
        if (kind > 1) return error.InvalidTag;
        const text = try dec.readStrOwned(allocator);
        errdefer if (text.len > 0) allocator.free(text);
        const mt = try dec.readOptStrOwned(allocator);
        errdefer if (mt) |m| allocator.free(m);
        const mq = try dec.readOptStrOwned(allocator);
        stylesheet.* = .{ .source = if (kind == 0) .{ .link = text } else .{ .rules = text }, .media_type = mt, .media_query = mq };
        stylesheets_built += 1;
    }

    const templates = try dec.readLifecycleTemplates(allocator);
    errdefer types.freeLifecycleTemplates(allocator, templates);
    try dec.expectEnd();

    return .{
        .root = root,
        .title = title,
        .stylesheets = stylesheets,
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

/// The first text that stands directly in `<vml>` or `<head>` of `page` (VML 9).
fn findNotShownText(allocator: Allocator, page: *const types.SubtreeNode) Allocator.Error!?NotShownText {
    for (page.children) |*child| {
        if (child.kind == .text and trimASCII(child.text_value).len > 0) {
            return .{ .in = "vml", .first_words = try firstWords(allocator, child.text_value) };
        }
        if (child.kind != .element or !std.mem.eql(u8, child.tag_name, "head")) continue;
        for (child.children) |*inner| {
            if (inner.kind == .text and trimASCII(inner.text_value).len > 0) {
                return .{ .in = "head", .first_words = try firstWords(allocator, inner.text_value) };
            }
        }
    }
    return null;
}

/// At most six words and 60 bytes of `text`, with one space between two words, and "…" if there is more.
fn firstWords(allocator: Allocator, text: []const u8) Allocator.Error![]u8 {
    const max_words = 6;
    const max_bytes = 60;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    var count: usize = 0;
    while (words.next()) |word| : (count += 1) {
        const space: usize = @intFromBool(count > 0);
        var end = @min(word.len, max_bytes -| (out.items.len + space));
        // Not in the middle of a character
        while (end > 0 and end < word.len and word[end] & 0xC0 == 0x80) end -= 1;
        const fits = count < max_words and end == word.len;
        if (count < max_words and end > 0) {
            if (space == 1) try out.append(allocator, ' ');
            try out.appendSlice(allocator, word[0..end]);
        }
        if (!fits) {
            try out.appendSlice(allocator, "…");
            break;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn isNonVisualEnvelopeTag(tag_name: []const u8) bool {
    return std.mem.eql(u8, tag_name, "head") or
        std.mem.eql(u8, tag_name, "link") or
        std.mem.eql(u8, tag_name, "meta") or
        std.mem.eql(u8, tag_name, "title") or
        std.mem.eql(u8, tag_name, "script") or
        std.mem.eql(u8, tag_name, "style");
}

/// Takes the `<body>` out of `page`. If it has none, everything on it that can be drawn gets one.
fn takeBody(allocator: Allocator, page: *types.SubtreeNode, next_node_id: *types.NodeID) ParseError!types.SubtreeNode {
    if (findDirectElement(page, "body")) |body| {
        const taken = body.*;
        body.* = .{ .id = 0, .kind = .comment };
        return taken;
    }

    var count: usize = 0;
    for (page.children) |*child| {
        if (canBeDrawn(child)) count += 1;
    }
    const tag_name = try allocator.dupe(u8, "body");
    errdefer allocator.free(tag_name);
    const children: []types.SubtreeNode = if (count == 0) &.{} else try allocator.alloc(types.SubtreeNode, count);
    var built: usize = 0;
    for (page.children) |*child| {
        if (!canBeDrawn(child)) continue;
        children[built] = child.*;
        child.* = .{ .id = 0, .kind = .comment };
        built += 1;
    }
    return .{ .id = allocateNodeId(next_node_id), .kind = .element, .tag_name = tag_name, .children = children };
}

fn canBeDrawn(node: *const types.SubtreeNode) bool {
    return switch (node.kind) {
        .comment, .document_type => false,
        .element => !isNonVisualEnvelopeTag(node.tag_name),
        // Text directly in `<vml>` is not shown. White space is no text.
        .text => trimASCII(node.text_value).len == 0,
        .template, .document_fragment, .document => true,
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

/// Reads a `<link>` or a `<style>`. Returns null if it is no stylesheet, or if it is disabled.
pub fn readStylesheet(allocator: Allocator, node: *const types.SubtreeNode) Allocator.Error!?types.StylesheetElement {
    if (readBool("disabled", node.getAttribute("disabled"))) return null;
    const source: types.StylesheetElement.Source = if (std.mem.eql(u8, node.tag_name, "link")) blk: {
        if (!isStylesheetLink(node)) return null;
        break :blk .{ .link = try dupeTrimmedAttribute(allocator, node, "href") orelse return null };
    } else .{ .rules = try collectDirectTextRaw(allocator, node) };
    errdefer allocator.free(source.text());
    const media_type = try dupeTrimmedAttribute(allocator, node, "type");
    errdefer if (media_type) |m| allocator.free(m);
    const media_query = try dupeTrimmedAttribute(allocator, node, "media");
    errdefer if (media_query) |m| allocator.free(m);
    const nonce: ?[]const u8 = if (node.getAttribute("nonce")) |text| try allocator.dupe(u8, text) else null;
    return .{ .source = source, .media_type = media_type, .media_query = media_query, .nonce = nonce };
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

/// The value of an attribute without the spaces around it, or null if nothing is left.
fn dupeTrimmedAttribute(allocator: Allocator, node: *const types.SubtreeNode, name: []const u8) Allocator.Error!?[]const u8 {
    const value = trimASCII(node.getAttribute(name) orelse return null);
    return if (value.len > 0) try allocator.dupe(u8, value) else null;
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

// =============================================================================
// Core Strict Iterative VML Parser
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
    elements: ?*const ElementRegistry,
    clock: Clock,
    next_node_id: *types.NodeID,
    err_pos: ?*usize,
) ParseError!types.SubtreeNode {
    if (!std.unicode.utf8ValidateSlice(vml)) {
        if (err_pos) |ep| ep.* = 0;
        return error.MalformedVML;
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

    var has_element = false;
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
                const close_idx = std.mem.indexOfPos(u8, vml, pos + 2, "?>") orelse return error.MalformedVML;
                pos = close_idx + 2;
                continue;
            }

            // Comment `<!-- ... -->`
            if (startsWithAt(vml, pos, "<!--")) {
                if (stack.items.len > 0) {
                    try flushPendingText(allocator, &stack.items[stack.items.len - 1], &local_next_id, &node_count);
                }
                const body_start = pos + 4;
                const end_idx = std.mem.indexOfPos(u8, vml, body_start, "-->") orelse return error.MalformedVML;
                const raw_comment = vml[body_start..end_idx];
                // A comment has no `--` inside, and no `-` before `-->` (VML 9).
                if (std.mem.indexOf(u8, raw_comment, "--") != null or
                    (raw_comment.len > 0 and raw_comment[raw_comment.len - 1] == '-'))
                {
                    return error.MalformedVML;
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
                if (stack.items.len == 0) return error.MalformedVML;
                const body_start = pos + 9;
                const end_idx = std.mem.indexOfPos(u8, vml, body_start, "]]>") orelse return error.MalformedVML;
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
                const close_name = readName(vml, &pos) orelse return error.MalformedVML;
                skipASCIIWhitespace(vml, &pos);
                if (pos >= n or vml[pos] != '>') return error.MalformedVML;
                pos += 1;

                if (stack.items.len == 0) return error.MalformedVML;
                try flushPendingText(allocator, &stack.items[stack.items.len - 1], &local_next_id, &node_count);

                var finished = stack.pop().?;
                if (!std.mem.eql(u8, finished.tag_name, close_name)) {
                    finished.deinitAbort(allocator);
                    return error.MalformedVML;
                }

                var node = finished.finish(allocator) catch |err| {
                    finished.deinitAbort(allocator);
                    return err;
                };
                errdefer node.deinit(allocator);
                if (elements) |known| try selectEmptyTag(allocator, known, &node);

                if (stack.items.len > 0) {
                    try stack.items[stack.items.len - 1].children.append(allocator, node);
                } else {
                    try top_level_nodes.append(allocator, node);
                }
                continue;
            }

            // Opening or self-closing element tag `<Name ...>`
            if (stack.items.len == 0) {
                has_element = true;
            } else {
                try flushPendingText(allocator, &stack.items[stack.items.len - 1], &local_next_id, &node_count);
            }

            if (stack.items.len + 1 > MAX_PARSE_DEPTH) {
                return error.DepthLimitExceeded;
            }

            pos += 1;
            const raw_tag_name = readName(vml, &pos) orelse return error.MalformedVML;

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

                if (pos >= n) return error.MalformedVML;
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
                    return error.MalformedVML;
                }
                if (!had_ws) return error.MalformedVML;

                const raw_attr_name = readAttributeName(vml, &pos) orelse return error.MalformedVML;
                // No attribute is there twice (VML 9). Names are case-sensitive.
                for (attrs.items) |existing| {
                    if (std.mem.eql(u8, existing.key, raw_attr_name)) {
                        return error.MalformedVML;
                    }
                }

                // Without `=`, the attribute has no value. The white space after its name stays for the next one.
                var equals = pos;
                skipASCIIWhitespace(vml, &equals);
                const attr_val = if (equals < n and vml[equals] == '=') blk: {
                    pos = equals + 1;
                    skipASCIIWhitespace(vml, &pos);
                    if (pos >= n or (vml[pos] != '"' and vml[pos] != '\'')) return error.MalformedVML;
                    const quote = vml[pos];
                    pos += 1;
                    break :blk try parseAttributeValue(allocator, vml, &pos, quote, std.mem.eql(u8, raw_attr_name, "style"));
                } else try allocator.dupe(u8, "");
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

            const spec = if (elements) |known| known.lookup(owned_tag) else null;
            const control_state: types.ControlState = if (spec) |known|
                try control_values.readControlState(allocator, known, Attributes{ .items = owned_attrs }, clock)
            else
                .none;
            errdefer control_state.deinit(allocator);
            const interaction_states = inferInteractionStates(spec, Attributes{ .items = owned_attrs }, control_state);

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
                return error.MalformedVML;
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
                // Text does not contain `]]>` (VML 9).
                return error.MalformedVML;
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

    if (stack.items.len != 0) return error.MalformedVML;
    if (!has_element) return error.MalformedVML;

    const owned_top = try top_level_nodes.toOwnedSlice(allocator);
    succeeded = true;
    next_node_id.* = local_next_id;
    return .{
        .id = document_id,
        .kind = .document,
        .children = owned_top,
    };
}

/// An empty selection selects the element inside with `tag=""`, if there is one (client-spec 3.4). A control inside has
/// elements of its own.
fn selectEmptyTag(allocator: Allocator, elements: *const ElementRegistry, node: *types.SubtreeNode) Allocator.Error!void {
    const spec = elements.lookup(node.tag_name) orelse return;
    if (!control_values.hasEmptySelection(spec, Attributes{ .items = node.attributes })) return;
    var stack: std.ArrayList(*const types.SubtreeNode) = .empty;
    defer stack.deinit(allocator);
    for (node.children) |*child| try stack.append(allocator, child);
    while (stack.pop()) |inner| {
        if (inner.getAttribute("tag")) |tag| if (tag.len == 0) {
            const selection = try types.dupeStringSlice(allocator, &.{""});
            node.control_state.deinit(allocator);
            node.control_state = .{ .selection = selection };
            return;
        };
        if (elements.lookup(inner.tag_name)) |known| if (known.control_state_schema == .selection) continue;
        for (inner.children) |*child| try stack.append(allocator, child);
    }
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
    const end = findRawTextEnd(vml, start, tag_name) orelse return error.MalformedVML;
    pos.* = end + 2 + tag_name.len;
    skipASCIIWhitespace(vml, pos);
    if (pos.* >= vml.len or vml[pos.*] != '>') return error.MalformedVML;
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

    // Reject raw control characters anywhere in the buffer.
    for (vml[start_offset..]) |b| {
        if (b < 0x20 and b != 0x09 and b != 0x0A and b != 0x0D) {
            return error.MalformedVML;
        }
    }

    var i = start_offset;
    var in_prolog = true;
    var saw_safe_doctype = false;
    var safe_doctype_range: ?ByteRange = null;

    while (i < count) {
        if (vml[i] == '<') {
            // 1. Processing instructions (`<? ... ?>`) MUST be scanned before `<!--` and `<![CDATA[`
            //    so constructs like `<?pi <!-- ?><!DOCTYPE ...>` cannot desync scanning.
            if (i + 1 < count and vml[i + 1] == '?') {
                const close_idx = std.mem.indexOfPos(u8, vml, i + 2, "?>") orelse return error.MalformedVML;
                const pi_content = vml[i + 2 .. close_idx];

                // An instruction starts with a name (VML 9).
                var target_pos: usize = 0;
                if (readName(pi_content, &target_pos) == null) return error.MalformedVML;
                if (target_pos < pi_content.len and !isASCIIWhitespace(pi_content[target_pos])) {
                    return error.MalformedVML;
                }

                // Reject DTD/markup bypass directives hidden inside processing instructions.
                if (containsDisallowedMarkupDirective(pi_content)) {
                    return error.SecurityViolation;
                }

                i = close_idx + 2;
                continue;
            }

            // 2. Comments (`<!-- ... -->`)
            if (startsWithAt(vml, i, "<!--")) {
                const close_idx = std.mem.indexOfPos(u8, vml, i + 4, "-->") orelse return error.MalformedVML;
                i = close_idx + 3;
                continue;
            }

            // 3. CDATA (`<![CDATA[ ... ]]>`)
            if (startsWithAt(vml, i, "<![CDATA[")) {
                in_prolog = false;
                const close_idx = std.mem.indexOfPos(u8, vml, i + 9, "]]>") orelse return error.MalformedVML;
                i = close_idx + 3;
                continue;
            }

            // 4. Any remaining `<!` outside comments, CDATA, and PIs is a DTD/markup declaration.
            //    Only a single leading safe `<!doctype vml>` / `<!doctype <dialect>+vml>` is permitted.
            if (i + 1 < count and vml[i + 1] == '!') {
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

            // 5. Nothing in raw text is markup.
            if (rawTextStart(vml, i)) |raw| {
                i = findRawTextEnd(vml, raw.start, raw.tag_name) orelse return error.MalformedVML;
                continue;
            }
        } else if (!isASCIIWhitespace(vml[i])) {
            in_prolog = false;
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
        if (startsWithAt(vml, pos, name) and std.mem.eql(u8, readName(vml, &pos).?, name)) break name;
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

/// Permits ONLY a subset-free `<!doctype vml>` or `<!doctype <dialect>+vml>` (case-insensitive)
/// with no `[...]`, no `SYSTEM`/`PUBLIC`, no quotes, and no extra tokens.
pub fn matchSafeLeadingDoctype(vml: []const u8, start_idx: usize) ?ByteRange {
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
// Entity Decoding, Attribute Parsing & Names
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
    const semi = std.mem.indexOfScalarPos(u8, vml, pos.* + 1, ';') orelse return error.MalformedVML;
    const body = vml[pos.* + 1 .. semi];
    if (body.len == 0) return error.MalformedVML;

    var res = DecodedEntity{};

    if (body[0] == '#') {
        var cp: u32 = 0;
        if (body.len >= 2 and body[1] == 'x') {
            const digits = body[2..];
            if (digits.len == 0) return error.MalformedVML;
            for (digits) |d| {
                const nib: u32 = switch (d) {
                    '0'...'9' => d - '0',
                    'a'...'f' => d - 'a' + 10,
                    'A'...'F' => d - 'A' + 10,
                    else => return error.MalformedVML,
                };
                if (cp > 0x10FFFF) return error.MalformedVML;
                cp = (cp << 4) | nib;
            }
        } else {
            const digits = body[1..];
            if (digits.len == 0) return error.MalformedVML;
            for (digits) |d| {
                if (d < '0' or d > '9') return error.MalformedVML;
                if (cp > 0x10FFFF) return error.MalformedVML;
                cp = cp * 10 + (d - '0');
            }
        }

        if (!isCharacter(cp)) return error.MalformedVML;
        const encoded_len = std.unicode.utf8Encode(@intCast(cp), &res.buf) catch return error.MalformedVML;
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
        return error.MalformedVML;
    }

    pos.* = semi + 1;
    return res;
}

fn isCharacter(cp: u32) bool {
    return cp == 0x09 or cp == 0x0A or cp == 0x0D or
        (cp >= 0x20 and cp <= 0xD7FF) or
        (cp >= 0xE000 and cp <= 0xFFFD) or
        (cp >= 0x10000 and cp <= 0x10FFFF);
}

/// A value keeps its line breaks and tabs (VML 3.3). In a `style` they are white space like any other (VML 11.1), and
/// a client would take a line break there for the end of a modifier. So they are read as spaces.
fn parseAttributeValue(allocator: Allocator, vml: []const u8, pos: *usize, quote: u8, is_style: bool) ParseError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    while (pos.* < vml.len) {
        const b = vml[pos.*];
        if (b == quote) {
            pos.* += 1;
            return out.toOwnedSlice(allocator);
        }
        if (b == '<') return error.MalformedVML;
        if (b == '&') {
            const decoded = try decodeEntityRef(vml, pos);
            try out.appendSlice(allocator, decoded.slice());
        } else if (b == '\r') {
            if (pos.* + 1 < vml.len and vml[pos.* + 1] == '\n') {
                pos.* += 2;
            } else {
                pos.* += 1;
            }
            try out.append(allocator, if (is_style) ' ' else '\n');
        } else if (is_style and (b == '\n' or b == '\t')) {
            pos.* += 1;
            try out.append(allocator, ' ');
        } else {
            try out.append(allocator, b);
            pos.* += 1;
        }
    }

    return error.MalformedVML;
}

/// The name of an attribute has every character except those that end it: white space, control characters, `"`, `'`,
/// `<`, `>`, `/` and `=` (VML 9). So `@click`, `#item`, `:key` and `[title]` are names.
fn readAttributeName(s: []const u8, pos: *usize) ?[]const u8 {
    const start = pos.*;
    while (pos.* < s.len) : (pos.* += 1) {
        switch (s[pos.*]) {
            0...' ', '"', '\'', '<', '>', '/', '=', 0x7F => break,
            // The control characters from U+0080 to U+009F
            0xC2 => if (pos.* + 1 < s.len and s[pos.* + 1] <= 0x9F) break,
            else => {},
        }
    }
    return if (pos.* > start) s[start..pos.*] else null;
}

fn readName(s: []const u8, pos: *usize) ?[]const u8 {
    const start = pos.*;
    if (pos.* >= s.len) return null;

    const first_len = std.unicode.utf8ByteSequenceLength(s[pos.*]) catch return null;
    if (pos.* + first_len > s.len) return null;
    const first_cp = std.unicode.utf8Decode(s[pos.* .. pos.* + first_len]) catch return null;
    if (!isNameStartChar(first_cp)) return null;
    pos.* += first_len;

    while (pos.* < s.len) {
        const step = std.unicode.utf8ByteSequenceLength(s[pos.*]) catch break;
        if (pos.* + step > s.len) break;
        const cp = std.unicode.utf8Decode(s[pos.* .. pos.* + step]) catch break;
        if (!isNameChar(cp)) break;
        pos.* += step;
    }

    return s[start..pos.*];
}

/// The first character of a name: a letter of any language, `_` or `:` (VML 9).
fn isNameStartChar(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isAlphabetic(@intCast(cp)) or cp == '_' or cp == ':';
    return unicode.isLetter(cp);
}

/// Each one after it can also be a mark, a number, `.` or `-`.
fn isNameChar(cp: u21) bool {
    if (cp < 0x80) return isNameStartChar(cp) or std.ascii.isDigit(@intCast(cp)) or cp == '.' or cp == '-';
    return switch (unicode.categoryOf(cp)) {
        .Lu, .Ll, .Lt, .Lm, .Lo, .Mn, .Mc, .Me, .Nd, .Nl, .No => true,
        else => false,
    };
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

/// The attributes of a parsed element.
pub const Attributes = struct {
    items: []const types.KeyValue,

    pub fn get(self: Attributes, name: []const u8) ?[]const u8 {
        return findAttr(self.items, name);
    }
};

/// The first of `names` that an element has. `attrs` has a function `get(name) ?[]const u8`, here and below.
pub fn firstAttribute(names: []const []const u8, attrs: anytype) ?types.KeyValue {
    for (names) |name| {
        if (attrs.get(name)) |value| return .{ .key = name, .value = value };
    }
    return null;
}

/// XAML writes `True` and `False`.
pub fn xamlBoolValue(raw: []const u8) ?bool {
    if (std.mem.eql(u8, raw, "True")) return true;
    return if (std.mem.eql(u8, raw, "False")) false else null;
}

pub fn readTextOffset(attrs: anytype, name: []const u8) ?i32 {
    if (name.len == 0) return null;
    return std.fmt.parseInt(i32, attrs.get(name) orelse return null, 10) catch null;
}

/// Whether no style and no message may show the value of a control (VSS 8.3): a password, and that of a hidden element,
/// because pages keep tokens in hidden fields.
pub fn hasSecretValue(spec: *const types.ElementDefinitionSpec, attrs: anytype) bool {
    return spec.value_is_secret or readBool("hidden", attrs.get("hidden"));
}

/// Whether an attribute says that its element is in `state`, as the manifest describes it (client-spec 3.4).
pub fn hasState(spec: ?*const types.ElementDefinitionSpec, attrs: anytype, state: types.ElementState) bool {
    const known = spec orelse return false;
    // A selection says by itself whether it has several values, in the form of a list.
    if (state != .multiple or known.control_state_schema != .selection) {
        if (known.formRoleOf(attrs) == .control) if (controlAttribute(state)) |name| if (readBool(name, attrs.get(name))) return true;
    }
    for (known.state_attributes) |item| {
        if (item.state != state) continue;
        if (item.name.len == 0) return true;
        const raw = attrs.get(item.name) orelse continue;
        const applies = if (item.value) |value|
            std.ascii.eqlIgnoreCase(raw, value) or (raw.len == 0 and saysTrueWithoutValue(item.name, value))
        else if (state == .placeholder)
            // This attribute has the text itself.
            raw.len > 0
        else
            xamlBoolValue(raw) orelse readBool(item.name, raw);
        if (applies) return true;
    }
    return false;
}

/// Whether `value` stands for true, and an attribute `name` without a value says true (VML 3.4).
fn saysTrueWithoutValue(name: []const u8, value: []const u8) bool {
    if (!(explicitBoolValue(name, "") orelse false)) return false;
    return xamlBoolValue(value) orelse explicitBoolValue(name, value) orelse false;
}

/// These mean the same for every control (VML 6.5), apart from `multiple` for a selection. A dialect can have more names.
fn controlAttribute(state: types.ElementState) ?[]const u8 {
    return switch (state) {
        .required => "required",
        .read_only => "readonly",
        .multiple => "multiple",
        else => null,
    };
}

/// These disable every element (client-spec 10.4). A dialect can have more names.
pub const disabling_attributes = [_][]const u8{ "disabled", "aria-disabled" };

pub fn isDisabled(spec: ?*const types.ElementDefinitionSpec, attrs: anytype) bool {
    if (readBool("disabled", attrs.get("disabled"))) return true;
    if (explicitBoolValue("aria-disabled", attrs.get("aria-disabled") orelse "") orelse false) return true;
    return hasState(spec, attrs, .disabled);
}

fn inferInteractionStates(
    spec: ?*const types.ElementDefinitionSpec,
    attrs: anytype,
    control_state: types.ControlState,
) u32 {
    var states: u32 = 0;
    if (isDisabled(spec, attrs)) states |= types.InteractionStates.disabled;
    const is_checked = if (control_state == .checked) control_state.checked else hasState(spec, attrs, .checked);
    if (is_checked) states |= types.InteractionStates.checked;
    return states;
}

pub fn parseFiniteDecimalDouble(raw: []const u8) ?f64 {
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

pub fn parseCommaSeparatedList(allocator: Allocator, raw: []const u8) Allocator.Error![]const []const u8 {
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
        // A client refuses a longer list.
        if (list.items.len == wire.MAX_LIST_ITEMS) break;
        const item = try allocator.dupe(u8, trimmed);
        errdefer allocator.free(item);
        try list.append(allocator, item);
    }
    return list.toOwnedSlice(allocator);
}

/// Reads a JSON list of texts, such as `["a", "b"]`. Returns null if this is something else.
pub fn parseJsonList(allocator: Allocator, raw: []const u8) Allocator.Error!?[]const []const u8 {
    const trimmed = trimASCII(raw);
    if (trimmed.len == 0 or trimmed[0] != '[') return null;
    const parsed = std.json.parseFromSlice([]const []const u8, allocator, trimmed, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    defer parsed.deinit();
    return try types.dupeStringSlice(allocator, parsed.value[0..@min(parsed.value.len, wire.MAX_LIST_ITEMS)]);
}

pub fn parseStringList(allocator: Allocator, raw: []const u8) Allocator.Error![]const []const u8 {
    return try parseJsonList(allocator, raw) orelse parseCommaSeparatedList(allocator, raw);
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

pub fn trimASCII(s: []const u8) []const u8 {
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
    var doc = try parseRaw(allocator, vml, null, &next_id);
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
    var doc = try parseRaw(allocator, vml, null, &next_id);
    defer doc.deinit(allocator);

    const vstack = &doc.children[0];
    try std.testing.expectEqual(@as(usize, 3), vstack.children.len);
    try std.testing.expectEqualStrings("\n", vstack.children[0].children[0].text_value);
    try std.testing.expectEqualStrings("\n", vstack.children[1].children[0].text_value);
    try std.testing.expectEqualStrings("\r", vstack.children[2].children[0].text_value);
}

test "parseRaw drops only the white space of the grammar" {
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
    var doc = try parseRaw(allocator, vml, null, &next_id);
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
        "<?print wide?>\n<!doctype swiftui+vml>\n<VStack><Text>Instruction</Text></VStack>",
        "<!-- <!doctype swiftui+vml> -->\n<!doctype swiftui+vml>\n<VStack><Text>CommentPlusReal</Text></VStack>",
        "<?print wide?><!-- <!DOCTYPE fake> --><VStack><Text><![CDATA[<!DOCTYPE literal>]]></Text></VStack>",
    };

    for (accepted) |vml| {
        var cursor: types.NodeID = 1;
        var doc = try parseRaw(allocator, vml, null, &cursor);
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
        try std.testing.expectError(error.SecurityViolation, parseRaw(allocator, payload, null, &cursor));
        try std.testing.expectEqual(@as(types.NodeID, 77), cursor);
    }

    // Invalid PIs and malformed documents leave the cursor untouched.
    var cursor: types.NodeID = 55;
    try std.testing.expectError(error.EmptyDocument, parseRaw(allocator, "   \r\n\t ", null, &cursor));
    try std.testing.expectEqual(@as(types.NodeID, 55), cursor);
    try std.testing.expectError(error.MalformedVML, parseRaw(allocator, "<?pi unterminated <VStack/>", null, &cursor));
    try std.testing.expectEqual(@as(types.NodeID, 55), cursor);
    try std.testing.expectError(error.MalformedVML, parseRaw(allocator, "<VStack><Text>Mismatch</VStack>", null, &cursor));
    try std.testing.expectEqual(@as(types.NodeID, 55), cursor);
    try std.testing.expectError(error.MalformedVML, parseRaw(allocator, "<!doctype swiftui+vml>", null, &cursor));
    try std.testing.expectEqual(@as(types.NodeID, 55), cursor);
}

test "u64.max next_node_id wraparound never assigns 0 and restores cursor on error" {
    const allocator = std.testing.allocator;
    var max_cursor: types.NodeID = std.math.maxInt(u64);
    var doc = try parseRaw(allocator, "<VStack><Text>Hi</Text></VStack>", null, &max_cursor);
    defer doc.deinit(allocator);

    try std.testing.expectEqual(std.math.maxInt(u64), doc.id);
    try std.testing.expectEqual(@as(types.NodeID, 1), doc.children[0].id);
    try std.testing.expectEqual(@as(types.NodeID, 2), doc.children[0].children[0].id);
    try std.testing.expectEqual(@as(types.NodeID, 3), doc.children[0].children[0].children[0].id);
    try std.testing.expectEqual(@as(types.NodeID, 4), max_cursor);

    // Starting at 0 also never assigns 0.
    var zero_cursor: types.NodeID = 0;
    var doc2 = try parseRaw(allocator, "<VStack/>", null, &zero_cursor);
    defer doc2.deinit(allocator);
    try std.testing.expectEqual(@as(types.NodeID, 1), doc2.id);
    try std.testing.expectEqual(@as(types.NodeID, 2), doc2.children[0].id);
    try std.testing.expectEqual(@as(types.NodeID, 3), zero_cursor);
}

test "the manifest says where the value of an element is (client-spec 3.4)" {
    const allocator = std.testing.allocator;
    var elements = try ElementRegistry.fromManifest(allocator, &vml_custom_elements.test_manifest);
    defer elements.deinit(allocator);

    const text = struct {
        fn state(value: []const u8, start: ?i32, end: ?i32) types.ControlState {
            return .{ .text = .{ .value = value, .selection_start = start, .selection_end = end } };
        }
    }.state;
    const cases = [_]struct { element: []const u8, expected: types.ControlState }{
        .{ .element = "<TextField value=\"hello\" selectionStart=\"1\" selectionEnd=\"5\"/>", .expected = text("hello", 1, 5) },
        // The first attribute that the element has counts, also if it is empty.
        .{ .element = "<TextField value=\"b\" text=\"a\"/>", .expected = text("a", null, null) },
        .{ .element = "<TextField value=\"b\" text=\"\"/>", .expected = text("", null, null) },
        .{ .element = "<TextField value=\"a\"/>", .expected = text("a", null, null) },
        .{ .element = "<SecureField text=\"s3cr3t\"/>", .expected = text("s3cr3t", null, null) },
        .{ .element = "<TextField/>", .expected = text("", null, null) },
        .{ .element = "<Toggle isOn=\"true\"/>", .expected = .{ .checked = true } },
        .{ .element = "<Toggle value=\"true\" isOn=\"false\"/>", .expected = .{ .checked = false } },
        .{ .element = "<Toggle isOn=\"TRUE\"/>", .expected = .{ .checked = false } },
        // Without a value, a boolean is true (VML 3.4). An attribute that only has to be there also takes its own name.
        .{ .element = "<Toggle isOn=\"\" value=\"false\"/>", .expected = .{ .checked = true } },
        .{ .element = "<Toggle value=\"1\"/>", .expected = .{ .checked = true } },
        .{ .element = "<Toggle value=\"monday\"/>", .expected = .{ .checked = false } },
        .{ .element = "<Toggle checked=\"\"/>", .expected = .{ .checked = false } },
        .{ .element = "<Expander open=\"\"/>", .expected = .{ .checked = true } },
        .{ .element = "<Expander open=\"open\"/>", .expected = .{ .checked = true } },
        .{ .element = "<Expander open=\"maybe\"/>", .expected = .{ .checked = false } },
        .{ .element = "<Toggle isOn=\"isOn\"/>", .expected = .{ .checked = false } },
        .{ .element = "<CheckBox IsChecked=\"\"/>", .expected = .{ .checked = true } },
        .{ .element = "<CheckBox IsChecked=\"IsChecked\"/>", .expected = .{ .checked = false } },
        .{ .element = "<DisclosureGroup isExpanded=\"1\"/>", .expected = .{ .checked = true } },
        // Without a value, the default counts, and also instead of one that cannot be read.
        .{ .element = "<DisclosureGroup/>", .expected = .{ .checked = false } },
        .{ .element = "<Section/>", .expected = .{ .checked = true } },
        .{ .element = "<Section isExpanded=\"false\"/>", .expected = .{ .checked = false } },
        .{ .element = "<Section isExpanded=\"False\"/>", .expected = .{ .checked = false } },
        .{ .element = "<Section isExpanded=\"\"/>", .expected = .{ .checked = true } },
        .{ .element = "<Section isExpanded=\"no\"/>", .expected = .{ .checked = true } },
        .{ .element = "<Volume/>", .expected = .{ .numeric = .{ .value = 5 } } },
        .{ .element = "<Volume value=\"\" min=\"1\"/>", .expected = .{ .numeric = .{ .value = 5, .min = 1 } } },
        .{ .element = "<Volume value=\"loud\"/>", .expected = .{ .numeric = .{ .value = 5 } } },
        .{ .element = "<Volume value=\"0\"/>", .expected = .{ .numeric = .{ .value = 0 } } },
        // Without a default, a number is the lowest one.
        .{ .element = "<Slider/>", .expected = .{ .numeric = .{ .value = 0 } } },
        .{ .element = "<Slider value=\"x\" min=\"-2\"/>", .expected = .{ .numeric = .{ .value = -2, .min = -2 } } },
        .{ .element = "<Slider value=\"42.5\" min=\"0\" max=\"100\" step=\"0.5\"/>", .expected = .{ .numeric = .{ .value = 42.5, .min = 0, .max = 100, .step = 0.5 } } },
        .{ .element = "<Slider value=\"0X10\" Minimum=\"NaN\" Maximum=\"Infinity\" step=\"-0x1.5p1\"/>", .expected = .{ .numeric = .{ .value = 0 } } },
        .{ .element = "<Slider value=\"1\" Minimum=\"1\" Maximum=\"2\"/>", .expected = .{ .numeric = .{ .value = 1, .min = 1, .max = 2 } } },
        // Here, too, the first one that the element has counts, even if it is no number.
        .{ .element = "<Slider Minimum=\"1\" min=\"2\" max=\"\" Maximum=\"3\"/>", .expected = .{ .numeric = .{ .value = 2, .min = 2 } } },
        .{ .element = "<Picker value=\"swift\"/>", .expected = .{ .selection = &.{"swift"} } },
        .{ .element = "<Picker selection=\"a, b\"/>", .expected = .{ .selection = &.{"a, b"} } },
        // `multiple` says nothing about a selection. Only a dialect can name it for one.
        .{ .element = "<Picker selection=\"a, b\" multiple=\"true\"/>", .expected = .{ .selection = &.{"a, b"} } },
        .{ .element = "<ListView SelectionMode=\"Multiple\" SelectedItems=\"a, b\"/>", .expected = .{ .selection = &.{ "a", "b" } } },
        .{ .element = "<ListView SelectionMode=\"Single\" SelectedItems=\"a, b\"/>", .expected = .{ .selection = &.{"a, b"} } },
        .{ .element = "<Picker value=\"b\" selection=\"\"/>", .expected = .{ .selection = &.{} } },
        // A JSON list of texts is a list, also without `multiple`. Everything else is one text.
        .{ .element = "<Picker selection=' [\"a\", \"b, c\"] '/>", .expected = .{ .selection = &.{ "a", "b, c" } } },
        .{ .element = "<Picker selection='[\"a, b\"]' multiple=\"\"/>", .expected = .{ .selection = &.{"a, b"} } },
        .{ .element = "<Picker selection=\"[]\"/>", .expected = .{ .selection = &.{} } },
        .{ .element = "<Picker selection=\"[1, 2]\"/>", .expected = .{ .selection = &.{"[1, 2]"} } },
        .{ .element = "<Picker selection='[\"a\"'/>", .expected = .{ .selection = &.{"[\"a\""} } },
        .{ .element = "<Picker selection=\"[draft]\"/>", .expected = .{ .selection = &.{"[draft]"} } },
        .{ .element = "<Picker selection=\"\"><Text tag=\"\">None</Text></Picker>", .expected = .{ .selection = &.{""} } },
        .{ .element = "<Picker selection=\" \" multiple=\"\"><Group><Text tag=\"a\"/><Text tag=\"\"/></Group></Picker>", .expected = .{ .selection = &.{""} } },
        .{ .element = "<Picker><Text tag=\"\">None</Text></Picker>", .expected = .{ .selection = &.{""} } },
        .{ .element = "<Picker selection=\"[]\"><Text tag=\"\">None</Text></Picker>", .expected = .{ .selection = &.{} } },
        .{ .element = "<Picker selection=\"a\"><Text tag=\"\">None</Text></Picker>", .expected = .{ .selection = &.{"a"} } },
        // Another control has choices of its own.
        .{ .element = "<Picker selection=\"\"><Picker selection=\"a\"><Text tag=\"\"/></Picker></Picker>", .expected = .{ .selection = &.{} } },
        .{ .element = "<DatePicker selection=\"2026-12-09T10:30:00Z\"/>", .expected = .{ .date = "2026-12-09T10:30" } },
        .{ .element = "<MultiDatePicker selection=\"2026-12-09, 2026-12-10\"/>", .expected = .{ .multi_date = &.{ "2026-12-09", "2026-12-10" } } },
        .{ .element = "<MultiDatePicker selection='[\"2026-12-09\", \"2026-12-10\"]'/>", .expected = .{ .multi_date = &.{ "2026-12-09", "2026-12-10" } } },
        .{ .element = "<ColorPicker value=\"#ff5500\"/>", .expected = .{ .color = "#ff5500" } },
        // What is no date or no color
        .{ .element = "<DatePicker selection=\" 2026-12-24 \"/>", .expected = .{ .date = "2026-12-24T00:00" } },
        .{ .element = "<DatePicker selection=\"tomorrow\"/>", .expected = .{ .date = "1970-01-01T00:00" } },
        .{ .element = "<CalendarDatePicker Date=\"tomorrow\"/>", .expected = .{ .date = "" } },
        .{ .element = "<MultiDatePicker selection=\"2026-12-09, tomorrow, 2026-12-10\"/>", .expected = .{ .multi_date = &.{ "2026-12-09", "2026-12-10" } } },
        .{ .element = "<MultiDatePicker selection=\"tomorrow\"/>", .expected = .{ .multi_date = &.{} } },
        .{ .element = "<MultiDatePicker selection=\"[1]\"/>", .expected = .{ .multi_date = &.{} } },
        .{ .element = "<ColorPicker value=\" Red \"/>", .expected = .{ .color = "#ff0000" } },
        .{ .element = "<ColorPicker value=\"reddish\"/>", .expected = .{ .color = "#000000" } },
        // Another dialect, and an element of an app.
        .{ .element = "<TextBox value=\"b\" Text=\"Ada\"/>", .expected = text("Ada", null, null) },
        .{ .element = "<CheckBox IsChecked=\"True\"/>", .expected = .{ .checked = true } },
        .{ .element = "<CheckBox IsChecked=\"true\"/>", .expected = .{ .checked = true } },
        .{ .element = "<CheckBox IsChecked=\"False\"/>", .expected = .{ .checked = false } },
        .{ .element = "<NumberBox Value=\"4\" Minimum=\"0\" Maximum=\"10\" SmallChange=\"2\" min=\"3\"/>", .expected = .{ .numeric = .{ .value = 4, .min = 0, .max = 10, .step = 2 } } },
        .{ .element = "<RatingControl Value=\"4\" min=\"1\" max=\"5\" step=\"1\"/>", .expected = .{ .numeric = .{ .value = 4 } } },
        // The manifest does not know these.
        .{ .element = "<textField value=\"a\"/>", .expected = .none },
        .{ .element = "<Gauge value=\"75\"/>", .expected = .none },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.element});
        for ([_]?*const ElementRegistry{ &elements, null }) |known| {
            var next_id: types.NodeID = 1;
            var doc = try parseRaw(allocator, case.element, known, &next_id);
            defer doc.deinit(allocator);
            const node = &doc.children[0];
            const expected: types.ControlState = if (known == null) .none else case.expected;
            try std.testing.expect(expected.eql(node.control_state));
            const is_checked = expected == .checked and expected.checked;
            try std.testing.expectEqual(is_checked, node.interaction_states & types.InteractionStates.checked != 0);
        }
    }
}

test "values do not leak when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: Allocator) !void {
            var elements = try ElementRegistry.fromManifest(allocator, &vml_custom_elements.test_manifest);
            defer elements.deinit(allocator);
            var next_id: types.NodeID = 1;
            var doc = try parseRaw(allocator, "<Form><TextField value=\"a\"/><Picker selection=\"a\"/>" ++
                "<Picker selection=\"a,b\" multiple=\"\"/><Picker selection='[\"a\",\"b\"]'/><MultiDatePicker selection='[\"2026-12-24\",\"a\"]'/>" ++
                "<DatePicker selection=\"2026-12-24\"/><DatePicker selection=\"a\"/><ColorPicker value=\"red\"/></Form>", &elements, &next_id);
            defer doc.deinit(allocator);
        }
    }.run, .{});
}

test "parseEnvelope extracts head metadata, stylesheets, lifecycle templates, and encodes wire" {
    const allocator = std.testing.allocator;
    const vml =
        \\<!doctype swiftui+vml>
        \\<vml>
        \\  <head>
        \\    <title>Fyre Store</title>
        \\    <link rel="stylesheet" href="/styles/theme.vss" type="text/swiftui+vss" media="(prefers-color-scheme: dark)"/>
        \\    <link rel="alternate stylesheet" href="/styles/ignored.vss"/>
        \\    <style type="text/swiftui+vss" media=" print ">Text { font(.title); }</style>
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
    var env = try parseEnvelope(allocator, vml, null, &next_id);
    defer env.deinit(allocator);

    try std.testing.expectEqualStrings("Fyre Store", env.title.?);
    try std.testing.expectEqualDeep(@as([]const types.StylesheetElement, &.{
        .{ .source = .{ .link = "/styles/theme.vss" }, .media_type = "text/swiftui+vss", .media_query = "(prefers-color-scheme: dark)" },
        .{ .source = .{ .rules = "Text { font(.title); }" }, .media_type = "text/swiftui+vss", .media_query = "print" },
    }), env.stylesheets);

    try std.testing.expectEqual(@as(usize, 2), env.lifecycle_templates.len);
    try std.testing.expectEqual(types.LifecycleKind.disconnected, env.lifecycle_templates[0].kind);
    try std.testing.expectEqual(types.LifecyclePresentation.overlay, env.lifecycle_templates[0].presentation);
    try std.testing.expect(env.lifecycle_templates[0].node.getAttribute("template") == null);
    try std.testing.expectEqual(types.LifecycleKind.@"error", env.lifecycle_templates[1].kind);
    try std.testing.expectEqual(types.LifecyclePresentation.replace, env.lifecycle_templates[1].presentation);

    try std.testing.expectEqualStrings("main", env.root.children[0].getAttribute("id").?);

    // Wire round-trip via encodeEnvelopeResult / decodeEnvelopeResult.
    const wire_bytes = try encodeEnvelopeResult(allocator, &env);
    defer allocator.free(wire_bytes);

    var decoded = try decodeEnvelopeResult(allocator, wire_bytes);
    defer decoded.deinit(allocator);
    try std.testing.expectEqualStrings("Fyre Store", decoded.title.?);
    try std.testing.expectEqualDeep(env.stylesheets, decoded.stylesheets);
    try std.testing.expectEqual(@as(usize, 2), decoded.lifecycle_templates.len);
    try std.testing.expectEqualStrings("body", decoded.root.tag_name);
}

test "parseEnvelope treats <FontFace> as an ordinary unknown element" {
    const allocator = std.testing.allocator;

    // 1. Inside <head>, <FontFace> stays untouched in <head> and encodes identically to an ordinary unknown element.
    var ff_head_id: types.NodeID = 1;
    var ff_head = try parseEnvelope(
        allocator,
        "<vml><head><FontFace family=\"Brand\" src=\"a.ttf\" weight=\"bold\" fontStyle=\"italic\"/></head><body><Text>Hi</Text></body></vml>",
        null,
        &ff_head_id,
    );
    defer ff_head.deinit(allocator);

    var unknown_head_id: types.NodeID = 1;
    var unknown_head = try parseEnvelope(
        allocator,
        "<vml><head><UnknownElement family=\"Brand\" src=\"a.ttf\" weight=\"bold\" fontStyle=\"italic\"/></head><body><Text>Hi</Text></body></vml>",
        null,
        &unknown_head_id,
    );
    defer unknown_head.deinit(allocator);

    const ff_head_wire = try encodeEnvelopeResult(allocator, &ff_head);
    defer allocator.free(ff_head_wire);
    const unknown_head_wire = try encodeEnvelopeResult(allocator, &unknown_head);
    defer allocator.free(unknown_head_wire);
    try std.testing.expectEqualSlices(u8, unknown_head_wire, ff_head_wire);

    const shell = ff_head.shell orelse return error.TestUnexpectedResult;
    const unknown_shell = unknown_head.shell orelse return error.TestUnexpectedResult;
    try std.testing.expect(shell.children.len >= 1);
    try std.testing.expectEqual(unknown_shell.children.len, shell.children.len);
    const head_el = &shell.children[0];
    const unknown_head_el = &unknown_shell.children[0];
    try std.testing.expectEqualStrings("head", head_el.tag_name);
    try std.testing.expectEqual(@as(usize, 1), head_el.children.len);
    try std.testing.expectEqual(unknown_head_el.children.len, head_el.children.len);
    try std.testing.expectEqualStrings("FontFace", head_el.children[0].tag_name);
    try std.testing.expectEqual(unknown_head_el.children[0].id, head_el.children[0].id);
    try std.testing.expectEqual(unknown_head_el.children[0].attributes.len, head_el.children[0].attributes.len);
    try std.testing.expectEqualDeep(unknown_head_el.children[0].attributes, head_el.children[0].attributes);
    try std.testing.expectEqualStrings("Brand", head_el.children[0].getAttribute("family") orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("a.ttf", head_el.children[0].getAttribute("src") orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(usize, 0), ff_head.stylesheets.len);
    try std.testing.expectEqual(unknown_head.clears_saved_templates, ff_head.clears_saved_templates);
    try std.testing.expectEqualDeep(unknown_head.not_shown, ff_head.not_shown);
    try std.testing.expect(ff_head.not_shown == null);

    // 2. In a bodyless fragment, <FontFace> stays in the synthesized <body> just like any ordinary unknown element.
    var frag_id: types.NodeID = 1;
    var frag = try parseEnvelope(
        allocator,
        "<FontFace family=\"Brand\" src=\"a.ttf\"/><Text>Hi</Text>",
        null,
        &frag_id,
    );
    defer frag.deinit(allocator);
    try std.testing.expectEqualStrings("body", frag.root.tag_name);
    try std.testing.expectEqual(@as(usize, 2), frag.root.children.len);
    try std.testing.expectEqualStrings("FontFace", frag.root.children[0].tag_name);
    try std.testing.expectEqualStrings("Brand", frag.root.children[0].getAttribute("family") orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("a.ttf", frag.root.children[0].getAttribute("src") orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("Text", frag.root.children[1].tag_name);
    try std.testing.expectEqual(@as(usize, 0), frag.stylesheets.len);

    var unknown_frag_id: types.NodeID = 1;
    var unknown_frag = try parseEnvelope(
        allocator,
        "<UnknownElement family=\"Brand\" src=\"a.ttf\"/><Text>Hi</Text>",
        null,
        &unknown_frag_id,
    );
    defer unknown_frag.deinit(allocator);
    try std.testing.expectEqual(unknown_frag.root.children.len, frag.root.children.len);
    try std.testing.expectEqual(unknown_frag.root.children[0].id, frag.root.children[0].id);
    try std.testing.expectEqual(unknown_frag.root.children[0].attributes.len, frag.root.children[0].attributes.len);
    try std.testing.expectEqualDeep(unknown_frag.root.children[0].attributes, frag.root.children[0].attributes);
    try std.testing.expectEqual(unknown_frag.stylesheets.len, frag.stylesheets.len);
    try std.testing.expectEqual(unknown_frag.lifecycle_templates.len, frag.lifecycle_templates.len);
    try std.testing.expectEqual(unknown_frag.clears_saved_templates, frag.clears_saved_templates);
    try std.testing.expectEqualDeep(unknown_frag.not_shown, frag.not_shown);
    try std.testing.expect(frag.not_shown == null);
    try std.testing.expect(frag.shell == null);
    try std.testing.expect(unknown_frag.shell == null);

    // 3. Inside <head> and <body>, <FontFace>'s subtree is walked like any ordinary unknown element.
    var body_id: types.NodeID = 1;
    var body_env = try parseEnvelope(
        allocator,
        "<vml><head><FontFace family=\"Head\" src=\"head.ttf\"><title>Nested Title</title></FontFace></head>" ++
            "<body><FontFace family=\"Body\" src=\"b.ttf\"><style>Text { font(.title); }</style></FontFace></body></vml>",
        null,
        &body_id,
    );
    defer body_env.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), body_env.root.children.len);
    try std.testing.expectEqualStrings("FontFace", body_env.root.children[0].tag_name);
    try std.testing.expectEqualStrings("Body", body_env.root.children[0].getAttribute("family") orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("b.ttf", body_env.root.children[0].getAttribute("src") orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("Nested Title", body_env.title orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(usize, 1), body_env.stylesheets.len);
    try std.testing.expect(body_env.stylesheets[0].is_in_body);
    try std.testing.expectEqualStrings("Text { font(.title); }", body_env.stylesheets[0].source.text());

    var unknown_body_id: types.NodeID = 1;
    var unknown_body_env = try parseEnvelope(
        allocator,
        "<vml><head><UnknownElement family=\"Head\" src=\"head.ttf\"><title>Nested Title</title></UnknownElement></head>" ++
            "<body><UnknownElement family=\"Body\" src=\"b.ttf\"><style>Text { font(.title); }</style></UnknownElement></body></vml>",
        null,
        &unknown_body_id,
    );
    defer unknown_body_env.deinit(allocator);
    try std.testing.expectEqual(unknown_body_env.root.children[0].id, body_env.root.children[0].id);
    try std.testing.expectEqualDeep(unknown_body_env.root.children[0].attributes, body_env.root.children[0].attributes);
    try std.testing.expectEqualStrings(unknown_body_env.title orelse return error.TestUnexpectedResult, body_env.title orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualDeep(unknown_body_env.stylesheets, body_env.stylesheets);
    try std.testing.expectEqual(unknown_body_env.lifecycle_templates.len, body_env.lifecycle_templates.len);
    try std.testing.expectEqual(unknown_body_env.clears_saved_templates, body_env.clears_saved_templates);
    try std.testing.expectEqualDeep(unknown_body_env.not_shown, body_env.not_shown);
    try std.testing.expect(!body_env.clears_saved_templates);
    try std.testing.expect(body_env.not_shown == null);

    // 4. EnvelopeResult has only its known fields (no extra or dedicated font-face output field).
    const expected_fields: []const []const u8 = &.{
        "root",
        "shell",
        "title",
        "stylesheets",
        "lifecycle_templates",
        "clears_saved_templates",
        "not_shown",
    };
    const actual_fields: []const []const u8 = comptime blk: {
        var names: []const []const u8 = &.{};
        for (@typeInfo(EnvelopeResult).@"struct".fields) |field| {
            names = names ++ .{@as([]const u8, field.name)};
        }
        break :blk names;
    };
    try std.testing.expectEqual(expected_fields.len, actual_fields.len);
    for (expected_fields, 0..) |expected_name, i| {
        try std.testing.expectEqualStrings(expected_name, actual_fields[i]);
    }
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
        var env = try parseEnvelope(allocator, case.vml, null, &cursor);
        defer env.deinit(allocator);
        try std.testing.expectEqual(case.clears, env.clears_saved_templates);
        try std.testing.expectEqual(case.templates, env.lifecycle_templates.len);
    }
}

test "the root of a page is always its <body>" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { page: []const u8, attributes: usize = 0, children: []const []const u8 }{
        .{ .page = "<vml><head><title>A</title></head><body class=\"big\" style=\"padding(8)\"><Text/></body></vml>", .attributes = 2, .children = &.{"Text"} },
        .{ .page = "<vml><body><Text/><Image/></body></vml>", .children = &.{ "Text", "Image" } },
        .{ .page = "<vml><body/></vml>", .children = &.{} },
        .{ .page = "<body id=\"b\"><Text/></body>", .attributes = 1, .children = &.{"Text"} },
        // Without one, the page gets one. What belongs into a <head> is not in it.
        .{ .page = "<vml><head/><Text/><FontFace family=\"A\" src=\"/a.ttf\"/></vml>", .children = &.{ "Text", "FontFace" } },
        .{ .page = "<vml><head/></vml>", .children = &.{} },
        .{ .page = "<VStack/>", .children = &.{"VStack"} },
        .{ .page = "<!-- a --><link rel=\"stylesheet\" href=\"/a.vss\"/><Text/><style>a {}</style><Group/>", .children = &.{ "Text", "Group" } },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.page});
        var cursor: types.NodeID = 1;
        var page = try parseEnvelope(allocator, case.page, null, &cursor);
        defer page.deinit(allocator);
        try std.testing.expectEqualStrings("body", page.root.tag_name);
        try std.testing.expect(page.root.id > 0 and page.root.id < cursor);
        try std.testing.expectEqual(case.attributes, page.root.attributes.len);
        try std.testing.expectEqual(case.children.len, page.root.children.len);
        for (case.children, page.root.children) |tag_name, child| try std.testing.expectEqualStrings(tag_name, child.tag_name);
    }

    try std.testing.checkAllAllocationFailures(allocator, struct {
        fn run(failing: Allocator) !void {
            for ([_][]const u8{ "<vml><body class=\"a\"><Text/></body></vml>", "<Text/><style>a {}</style><Text/>" }) |text| {
                var cursor: types.NodeID = 1;
                var page = try parseEnvelope(failing, text, null, &cursor);
                page.deinit(failing);
            }
        }
    }.run, .{});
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
    var doc = try parseRaw(allocator, buf.items, null, &cursor);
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
    try std.testing.expectError(error.DepthLimitExceeded, parseRaw(allocator, deep_buf.items, null, &saved_cursor));
    try std.testing.expectEqual(@as(types.NodeID, 123), saved_cursor);
}

test "what the grammar refuses, and titles inside templates" {
    const allocator = std.testing.allocator;

    // Each one is refused and leaves the cursor untouched.
    const malformed = [_][]const u8{
        "<VStack a=\"1\" a=\"2\"/>", // duplicate attribute
        "<VStack a=\"1\"b=\"2\"/>", // missing whitespace between attributes
        "<VStack a=\"x<y\"/>", // raw '<' in attribute value
        "<Text>bad ]]> sequence</Text>", // literal ']]>' in character data
        "<VStack><!-- bad -- comment --></VStack>", // '--' inside comment
        "<Text>&unknownEntity;</Text>", // unknown named entity
        "<Text>&#0;</Text>", // NUL char reference
        "<Text>&#xD800;</Text>", // surrogate char reference
        "\xFF\xFE<VStack/>", // invalid UTF-8
    };
    for (malformed) |bad| {
        var cursor: types.NodeID = 88;
        try std.testing.expectError(error.MalformedVML, parseRaw(allocator, bad, null, &cursor));
        try std.testing.expectEqual(@as(types.NodeID, 88), cursor);
    }

    // parseEnvelope skips <template> titles and lifecycle template titles.
    var env_cursor: types.NodeID = 1;
    var env = try parseEnvelope(
        allocator,
        "<VStack><template><title>Hidden</title><VStack navigationTitle=\"HiddenNav\"/></template><title>Visible</title></VStack>",
        null,
        &env_cursor,
    );
    defer env.deinit(allocator);
    try std.testing.expectEqualStrings("Visible", env.title.?);

    var env2 = try parseEnvelope(
        allocator,
        "<VStack><template><title>OnlyInTemplate</title></template><Text>Body</Text></VStack>",
        null,
        &env_cursor,
    );
    defer env2.deinit(allocator);
    try std.testing.expect(env2.title == null);
}

test "spec fixes: disabled=\"0\" is false and PascalCase <Link>/<Title> are UI elements, not metadata" {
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
        null,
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
        null,
        &env_cursor,
    );
    defer env.deinit(allocator);
    try std.testing.expectEqualStrings("Real Page Title", env.title.?);
    try std.testing.expectEqual(@as(usize, 0), env.stylesheets.len);
    const card = &env.root.children[0];
    try std.testing.expectEqualStrings("VStack", card.tag_name);
    try std.testing.expectEqual(@as(usize, 2), card.children.len);
    try std.testing.expectEqualStrings("Title", card.children[0].tag_name);
    try std.testing.expectEqualStrings("Link", card.children[1].tag_name);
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
        var doc = try parseRaw(allocator, page, null, &next_id);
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
        try std.testing.expectError(error.MalformedVML, parseRaw(allocator, page, null, &next_id));
        try std.testing.expectEqual(@as(types.NodeID, 9), next_id);
    }
}

test "raw text does not leak when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: Allocator) !void {
            var next_id: types.NodeID = 1;
            var env = try parseEnvelope(allocator, "<vml><head><style> <![CDATA[a < b]]></style></head><body><Text>x</Text></body></vml>", null, &next_id);
            defer env.deinit(allocator);
            try std.testing.expectEqualStrings(" a < b", env.stylesheets[0].source.rules);
        }
    }.run, .{});
}

test "boolean attributes are strict (VML 3.4)" {
    const cases = [_]struct { value: []const u8, presence: ?bool, explicit: ?bool }{
        .{ .value = "", .presence = true, .explicit = null },
        .{ .value = "disabled", .presence = true, .explicit = null },
        .{ .value = "true", .presence = true, .explicit = true },
        .{ .value = "1", .presence = true, .explicit = true },
        .{ .value = "false", .presence = false, .explicit = false },
        .{ .value = "0", .presence = false, .explicit = false },
        .{ .value = "checked", .presence = null, .explicit = null },
        .{ .value = "yes", .presence = null, .explicit = null },
        .{ .value = "TRUE", .presence = null, .explicit = null },
        .{ .value = " true ", .presence = null, .explicit = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.value});
        try std.testing.expectEqual(case.presence, presenceBoolValue("disabled", case.value));
        try std.testing.expectEqual(case.presence orelse false, readBool("disabled", case.value));
        try std.testing.expectEqual(case.explicit orelse if (case.value.len == 0) true else null, explicitBoolValue("isOn", case.value));
        try std.testing.expectEqual(case.explicit, explicitBoolValue("aria-hidden", case.value));
        const attrs = Attributes{ .items = &.{.{ .key = "aria-disabled", .value = case.value }} };
        try std.testing.expectEqual(case.explicit orelse false, isDisabled(null, attrs));
    }
    try std.testing.expect(!readBool("disabled", null));
}

test "an attribute can have no value, and then it is an empty text (VML 3.4, 9)" {
    const allocator = std.testing.allocator;
    const vml_serializer = @import("vml_serializer.zig");

    // The element, and how the engine writes it again
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "<A b c=\"1\"/>", "<A b=\"\" c=\"1\"/>" },
        .{ "<A b/>", "<A b=\"\"/>" },
        .{ "<A b></A>", "<A b=\"\"/>" },
        .{ "<A b >x</A >", "<A b=\"\">x</A>" },
        .{ "<A c='1' b/>", "<A b=\"\" c=\"1\"/>" },
        .{ "<A\n\tb\r\n\tc =\t'2'\n\td\n/>", "<A b=\"\" c=\"2\" d=\"\"/>" },
        .{ "<A b aria-hidden data:x.y-z></A>", "<A aria-hidden=\"\" b=\"\" data:x.y-z=\"\"/>" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var next_id: types.NodeID = 1;
        var doc = try parseRaw(allocator, case[0], null, &next_id);
        defer doc.deinit(allocator);
        const written = try vml_serializer.serialize(allocator, &doc);
        defer allocator.free(written);
        try std.testing.expectEqualStrings(case[1], written);
    }

    const malformed = [_][]const u8{
        // A name is there once, also if one of the two has no value.
        "<A b b/>",
        "<A b b=\"\"/>",
        "<A b=\"\" b/>",
        // A value is in quotes.
        "<A b=c/>",
        "<A b=c></A>",
        "<A b=/>",
        "<A b= ></A>",
        "<A b=",
        // White space stands before each attribute.
        "<A b\"c\"/>",
        "<A b'c'/>",
        "<A b=\"1\"c/>",
        "<A /b>",
        "<A b</A>",
        "<A b/ >",
        "<A b",
    };
    for (malformed) |bad| {
        errdefer std.debug.print("{s}\n", .{bad});
        var next_id: types.NodeID = 9;
        try std.testing.expectError(error.MalformedVML, parseRaw(allocator, bad, null, &next_id));
        try std.testing.expectEqual(@as(types.NodeID, 9), next_id);
    }
}

test "a value keeps its line breaks and tabs, and a style reads them as white space (VML 3.3, 11.1)" {
    const allocator = std.testing.allocator;
    const vml_serializer = @import("vml_serializer.zig");

    // The element, and the value of its attribute
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "<A b=\"one\ntwo\tthree\"/>", "b", "one\ntwo\tthree" },
        // Line breaks are written in one way, as in text.
        .{ "<A b=\"one\r\ntwo\rthree\r\"/>", "b", "one\ntwo\nthree\n" },
        .{ "<A b='\n\t x \t\n'/>", "b", "\n\t x \t\n" },
        .{ "<A b=\"&#13;&#10;&#9;\"/>", "b", "\r\n\t" },
        // A line break alone does not separate two modifiers, and none does harm inside of one.
        .{ "<A style=\"bold()\nitalic()\"/>", "style", "bold() italic()" },
        .{ "<A style=\"\r\n\tpadding\n(\n.horizontal,\r12\t)\n\"/>", "style", "  padding ( .horizontal, 12 ) " },
    };
    for (cases) |case| {
        errdefer std.debug.print("{f}\n", .{std.zig.fmtString(case[0])});
        var next_id: types.NodeID = 1;
        var doc = try parseRaw(allocator, case[0], null, &next_id);
        defer doc.deinit(allocator);
        try std.testing.expectEqualStrings(case[2], doc.children[0].getAttribute(case[1]).?);

        // What the engine writes again says the same.
        const written = try vml_serializer.serialize(allocator, &doc);
        defer allocator.free(written);
        var again = try parseRaw(allocator, written, null, &next_id);
        defer again.deinit(allocator);
        try std.testing.expectEqualStrings(case[2], again.children[0].getAttribute(case[1]).?);
    }
}

test "an attribute can have every name that nothing ends, and an element not (VML 9)" {
    const allocator = std.testing.allocator;
    const vml_serializer = @import("vml_serializer.zig");

    const names = [_][]const u8{
        "@click",             "@keydown.enter.prevent", "#item",        ":key", "[title]", "(submit)", "{x}",   "v-bind:[name]",
        "x-on:click.prevent", "*if",                    "?open",        "!",    "&amp;",   "1st",      "-data", ".prop",
        "a;b",                "a$b%c",                  "a^b|c~d`e\\f",
        "é",
        "→",
    };
    for (names) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        const source = try std.fmt.allocPrint(allocator, "<A {s}=\"1\" {s}2 z/>", .{ name, name });
        defer allocator.free(source);
        const second = try std.fmt.allocPrint(allocator, "{s}2", .{name});
        defer allocator.free(second);
        var next_id: types.NodeID = 1;
        var doc = try parseRaw(allocator, source, null, &next_id);
        defer doc.deinit(allocator);
        try std.testing.expectEqualStrings("1", doc.children[0].getAttribute(name).?);
        try std.testing.expectEqualStrings("", doc.children[0].getAttribute(second).?);

        // The engine writes the name as it is.
        const written = try vml_serializer.serialize(allocator, &doc);
        defer allocator.free(written);
        var again = try parseRaw(allocator, written, null, &next_id);
        defer again.deinit(allocator);
        try std.testing.expectEqualStrings("1", again.children[0].getAttribute(name).?);
    }

    const malformed = [_][]const u8{
        // What ends a name is not a part of it.
        "<A a\"b/>",
        "<A a'b/>",
        "<A a<b/>",
        "<A a/b=\"1\"/>",
        "<A =\"1\"/>",
        "<A a=b=\"1\"/>",
        "<A a\x7Fb/>",
        "<A a\u{85}b/>",
        "<A a\x01b/>",
        "<A a>b=\"1\">",
        // Twice the same name
        "<A @click=\"1\" @click=\"2\"/>",
        "<A #item #item/>",
        // The name of an element is another thing.
        "<@a/>",
        "<#a></#a>",
        "<a@/>",
        "<a></a@>",
        "<a#></a#>",
    };
    for (malformed) |source| {
        errdefer std.debug.print("{f}\n", .{std.zig.fmtString(source)});
        var next_id: types.NodeID = 1;
        try std.testing.expectError(error.MalformedVML, parseRaw(allocator, source, null, &next_id));
    }
}

test "attributes without a value in a whole page, and in the templates of its <head>" {
    const allocator = std.testing.allocator;
    var next_id: types.NodeID = 1;
    var env = try parseEnvelope(
        allocator,
        "<vml lang><head><style media disabled>a { b(); }</style><script async></script><script defer/>" ++
            "<VStack template=\"launch\" hidden><ProgressView/></VStack></head><body class><TextField required/></body></vml>",
        null,
        &next_id,
    );
    defer env.deinit(allocator);
    try std.testing.expectEqualStrings("", env.shell.?.getAttribute("lang").?);
    // `disabled` without a value turns the stylesheet off.
    try std.testing.expectEqual(@as(usize, 0), env.stylesheets.len);
    try std.testing.expectEqual(@as(usize, 1), env.lifecycle_templates.len);
    try std.testing.expectEqualStrings("", env.lifecycle_templates[0].node.getAttribute("hidden").?);
    try std.testing.expectEqualStrings("", env.root.getAttribute("class").?);
    try std.testing.expectEqualStrings("", env.root.children[0].getAttribute("required").?);
}

test "an attribute without a value does not leak when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: Allocator) !void {
            var next_id: types.NodeID = 1;
            var doc = try parseRaw(allocator, "<A b c=\"1\" d><B e/></A>", null, &next_id);
            defer doc.deinit(allocator);
        }
    }.run, .{});
}

test "every <?name ...?> is a processing instruction, whatever its name is (VML 9)" {
    const allocator = std.testing.allocator;

    const accepted = [_][]const u8{
        "<?print wide?><VStack/>",
        "<?print?><!doctype vml><VStack/>",
        "<VStack/><?print?>",
        // Also the name of a declaration, wherever it stands and whatever follows it
        "<!-- c --><?xml version=\"1.0\"?><VStack/>",
        "<VStack><?XML whatever this says?></VStack>",
    };
    for (accepted) |page| {
        errdefer std.debug.print("{s}\n", .{page});
        var next_id: types.NodeID = 1;
        var doc = try parseRaw(allocator, page, null, &next_id);
        defer doc.deinit(allocator);
    }

    const refused = [_]struct { []const u8, ParseError }{
        // What a declaration of a DTD says is refused in an instruction, too (VML 2.3).
        .{ "<?print <!DOCTYPE x []>?><VStack/>", error.SecurityViolation },
        .{ "<??><VStack/>", error.MalformedVML },
        .{ "<? print?><VStack/>", error.MalformedVML },
        .{ "<?print<VStack/>", error.MalformedVML },
    };
    for (refused) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var next_id: types.NodeID = 9;
        try std.testing.expectError(case[1], parseRaw(allocator, case[0], null, &next_id));
    }
}

test "without a value a boolean says true, and an aria- attribute has its default (VML 3.4)" {
    const row = types.ElementDefinitionSpec{ .tag_name = "Row", .state_attributes = &.{
        .{ .state = .selected, .name = "selected" },
        .{ .state = .multiple, .name = "allowsMultipleSelection", .value = "true" },
        .{ .state = .required, .name = "isNeeded", .value = "1" },
        .{ .state = .read_only, .name = "IsReadOnly", .value = "True" },
        .{ .state = .@"opaque", .name = "supportsOpacity", .value = "false" },
        .{ .state = .multiline, .name = "axis", .value = "vertical" },
        .{ .state = .checked, .name = "aria-checked" },
        .{ .state = .disabled, .name = "aria-busy", .value = "true" },
    } };
    const cases = [_]struct { []const u8, types.ElementState, bool }{
        .{ "selected", .selected, true },
        .{ "allowsMultipleSelection", .multiple, true },
        .{ "isNeeded", .required, true },
        .{ "IsReadOnly", .read_only, true },
        // These stand for something else than true.
        .{ "supportsOpacity", .@"opaque", false },
        .{ "axis", .multiline, false },
        // WAI-ARIA reads an empty value as the default.
        .{ "aria-checked", .checked, false },
        .{ "aria-busy", .disabled, false },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const attrs = Attributes{ .items = &.{.{ .key = case[0], .value = "" }} };
        try std.testing.expectEqual(case[2], hasState(&row, attrs, case[1]));
    }
    try std.testing.expect(!isDisabled(null, Attributes{ .items = &.{.{ .key = "aria-disabled", .value = "" }} }));
}

test "the name of an element has letters of every language, and no other signs (VML 9)" {
    const allocator = std.testing.allocator;
    const vml_serializer = @import("vml_serializer.zig");

    // Letters of every language, also with marks on them, and numbers after the first sign
    const names = [_][]const u8{ "Text", "_a.b-c:d9", ":a", "Übersicht", "Кнопка", "表示", "क्षेत्र", "A\u{0301}b", "AⅫ²", "ǅ" };
    for (names) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        const source = try std.fmt.allocPrint(allocator, "<{s}></{s}>", .{ name, name });
        defer allocator.free(source);
        var next_id: types.NodeID = 1;
        var doc = try parseRaw(allocator, source, null, &next_id);
        defer doc.deinit(allocator);
        try std.testing.expectEqualStrings(name, doc.children[0].tag_name);

        const written = try vml_serializer.serialize(allocator, &doc);
        defer allocator.free(written);
        var again = try parseRaw(allocator, written, null, &next_id);
        defer again.deinit(allocator);
        try std.testing.expectEqualStrings(name, again.children[0].tag_name);
    }

    const malformed = [_][]const u8{
        // Symbols and emoji
        "<A😀/>",
        "<😀/>",
        "<A→B/>",
        "<€/>",
        "<A×/>",
        "<A·b/>",
        // Signs that nobody sees
        "<A\u{200D}/>",
        "<\u{FEFF}A/>",
        "<A\u{2060}/>",
        "<A\u{E000}/>",
        // These can only come after a first sign.
        "<1a/>",
        "<-a/>",
        "<.a/>",
        "<\u{0301}a/>",
        "<²/>",
    };
    for (malformed) |source| {
        errdefer std.debug.print("{f}\n", .{std.zig.fmtString(source)});
        var next_id: types.NodeID = 1;
        try std.testing.expectError(error.MalformedVML, parseRaw(allocator, source, null, &next_id));
    }
}

test "a part of a page can have several elements (VML 9)" {
    const allocator = std.testing.allocator;
    var next_id: types.NodeID = 1;
    var doc = try parseRaw(allocator, "<?refresh?><!-- a -->\n<Text>One</Text>\n<Spacer/> <Text>Two</Text>\n", null, &next_id);
    defer doc.deinit(allocator);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(allocator);
    for (doc.children) |child| if (child.kind == .element) try names.print(allocator, "{s} ", .{child.tag_name});
    try std.testing.expectEqualStrings("Text Spacer Text ", names.items);

    // It has at least one, and no text beside them.
    for ([_][]const u8{ "<!-- a -->", "<?refresh?>", "<Text/>loose", "loose<Text/>", "<Text/><![CDATA[x]]><Text/>" }) |source| {
        errdefer std.debug.print("{s}\n", .{source});
        try std.testing.expectError(error.MalformedVML, parseRaw(allocator, source, null, &next_id));
    }
}

test "text directly in <vml> or <head> is not shown, and the page keeps its first words (VML 9)" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { page: []const u8, in: ?[]const u8 = null, words: []const u8 = "", body: []const []const u8 }{
        .{ .page = "<vml>Loose words<body><Text>After</Text></body></vml>", .in = "vml", .words = "Loose words", .body = &.{"Text"} },
        .{ .page = "<vml><body><Text/></body>\n  Left over\n</vml>", .in = "vml", .words = "Left over", .body = &.{"Text"} },
        .{ .page = "<vml><head>Left <title>A</title></head><body><Text/></body></vml>", .in = "head", .words = "Left", .body = &.{"Text"} },
        .{ .page = "<vml><head><![CDATA[x < y]]></head><body/></vml>", .in = "head", .words = "x < y", .body = &.{} },
        .{ .page = "<vml>Hello<Text/></vml>", .in = "vml", .words = "Hello", .body = &.{"Text"} },
        .{ .page = "<head>Left</head><Text/>", .in = "head", .words = "Left", .body = &.{"Text"} },
        // Only the first words of the first such text
        .{ .page = "<vml>one two\n\t three four five six seven<head>more</head></vml>", .in = "vml", .words = "one two three four five six…", .body = &.{} },
        .{ .page = "<vml>" ++ "a" ** 70 ++ "</vml>", .in = "vml", .words = "a" ** 60 ++ "…", .body = &.{} },
        .{ .page = "<vml>" ++ "ü" ** 40 ++ "</vml>", .in = "vml", .words = "ü" ** 30 ++ "…", .body = &.{} },
        // White space is no text, and the text of an element stays.
        .{ .page = "<vml> <head> </head> <body>Shown<Text/></body> </vml>", .body = &.{ "", "Text" } },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.page});
        var next_id: types.NodeID = 1;
        var page = try parseEnvelope(allocator, case.page, null, &next_id);
        defer page.deinit(allocator);
        try std.testing.expectEqual(case.body.len, page.root.children.len);
        for (case.body, page.root.children) |tag_name, child| try std.testing.expectEqualStrings(tag_name, child.tag_name);
        if (case.in) |in| {
            const not_shown = page.not_shown orelse return error.NothingIsNoted;
            try std.testing.expectEqualStrings(in, not_shown.in);
            try std.testing.expectEqualStrings(case.words, not_shown.first_words);
        } else try std.testing.expect(page.not_shown == null);
    }

    try std.testing.checkAllAllocationFailures(allocator, struct {
        fn run(failing: Allocator) !void {
            var next_id: types.NodeID = 1;
            var page = try parseEnvelope(failing, "<vml>one two<head>three</head><Text/></vml>", null, &next_id);
            page.deinit(failing);
        }
    }.run, .{});
}
