const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const vml_parser = @import("vml_parser.zig");

const Frame = union(enum) {
    visit: *const types.SubtreeNode,
    close_tag: []const u8,
};

/// Strictly iterative, deterministic XML/VML serializer for `types.SubtreeNode` trees.
///
/// Uses an explicit heap stack (zero recursion) so trees of depth 2,000+ serialize safely
/// without call-stack overflow. Escapes XML entities in text and attribute values, but not in the
/// raw text of `<style>` and `<script>`, sorts attribute keys lexicographically for canonical
/// diffs, skips `.comment` and `.document_type` nodes, unwraps `.document` / `.document_fragment`,
/// and self-closes elements that have no serializable children.
pub fn serialize(allocator: Allocator, root: *const types.SubtreeNode) Allocator.Error![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);

    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);

    var attr_indices: std.ArrayList(usize) = .empty;
    defer attr_indices.deinit(allocator);

    try stack.append(allocator, .{ .visit = root });

    while (stack.items.len > 0) {
        const frame = stack.pop().?;
        switch (frame) {
            .close_tag => |tag_name| {
                try output.appendSlice(allocator, "</");
                try output.appendSlice(allocator, tag_name);
                try output.append(allocator, '>');
            },
            .visit => |current| {
                switch (current.kind) {
                    .document, .document_fragment => {
                        var i = current.children.len;
                        while (i > 0) {
                            i -= 1;
                            try stack.append(allocator, .{ .visit = &current.children[i] });
                        }
                    },
                    .comment, .document_type => continue,
                    .text => {
                        try appendEscapedText(&output, allocator, current.text_value);
                    },
                    .element, .template => {
                        const tag_name: []const u8 = if (current.tag_name.len > 0)
                            current.tag_name
                        else if (current.kind == .template)
                            "template"
                        else
                            continue;

                        try output.append(allocator, '<');
                        try output.appendSlice(allocator, tag_name);

                        if (current.attributes.len > 0) {
                            attr_indices.clearRetainingCapacity();
                            try attr_indices.ensureTotalCapacity(allocator, current.attributes.len);
                            for (0..current.attributes.len) |idx| {
                                attr_indices.appendAssumeCapacity(idx);
                            }

                            const SortCtx = struct {
                                attrs: []const types.KeyValue,
                                fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                                    return std.mem.order(u8, ctx.attrs[a].key, ctx.attrs[b].key) == .lt;
                                }
                            };
                            std.mem.sort(usize, attr_indices.items, SortCtx{ .attrs = current.attributes }, SortCtx.lessThan);

                            for (attr_indices.items) |idx| {
                                const kv = current.attributes[idx];
                                try output.append(allocator, ' ');
                                try output.appendSlice(allocator, kv.key);
                                try output.appendSlice(allocator, "=\"");
                                try appendEscapedAttribute(&output, allocator, kv.value);
                                try output.append(allocator, '"');
                            }
                        }

                        if (vml_parser.isRawTextTag(tag_name)) {
                            try appendRawText(&output, allocator, current, tag_name);
                            continue;
                        }

                        const has_serializable_child = blk: {
                            for (current.children) |child| {
                                if (child.kind != .comment and child.kind != .document_type) {
                                    break :blk true;
                                }
                            }
                            break :blk false;
                        };

                        if (!has_serializable_child) {
                            try output.appendSlice(allocator, "/>");
                        } else {
                            try output.append(allocator, '>');
                            try stack.append(allocator, .{ .close_tag = tag_name });
                            var i = current.children.len;
                            while (i > 0) {
                                i -= 1;
                                try stack.append(allocator, .{ .visit = &current.children[i] });
                            }
                        }
                    },
                }
            },
        }
    }

    return output.toOwnedSlice(allocator);
}

/// Writes the rest of a `<style>` or `<script>` element: its text as it is, and the closing tag.
fn appendRawText(
    output: *std.ArrayList(u8),
    allocator: Allocator,
    node: *const types.SubtreeNode,
    tag_name: []const u8,
) Allocator.Error!void {
    const text = try vml_parser.collectDirectTextRaw(allocator, node);
    defer allocator.free(text);
    if (text.len == 0) return output.appendSlice(allocator, "/>");

    // The parser takes one CDATA section away, so text that is one gets another around it.
    const is_cdata = vml_parser.enclosingCdata(text) != null;
    try output.append(allocator, '>');
    if (is_cdata) try output.appendSlice(allocator, "<![CDATA[");

    // A parsed text never closes its element. `<\/` means the same in a string of a script or stylesheet.
    var written: usize = 0;
    while (std.mem.indexOfPos(u8, text, written, "</")) |close| {
        try output.appendSlice(allocator, text[written .. close + 1]);
        if (vml_parser.closesRawText(text, close, tag_name)) try output.append(allocator, '\\');
        try output.append(allocator, '/');
        written = close + 2;
    }
    try output.appendSlice(allocator, text[written..]);

    if (is_cdata) try output.appendSlice(allocator, "]]>");
    try output.print(allocator, "</{s}>", .{tag_name});
}

fn appendEscapedText(output: *std.ArrayList(u8), allocator: Allocator, text: []const u8) Allocator.Error!void {
    const is_pure_newline_ws = containsNewlineByte(text) and std.mem.trim(u8, text, " \t\r\n").len == 0;

    const needs_escaping = is_pure_newline_ws or blk: {
        for (text) |b| {
            if (b == '&' or b == '<' or b == '>' or b == '"' or b == '\'') break :blk true;
        }
        break :blk false;
    };

    if (!needs_escaping) {
        try output.appendSlice(allocator, text);
        return;
    }

    for (text) |b| {
        switch (b) {
            '&' => try output.appendSlice(allocator, "&amp;"),
            '<' => try output.appendSlice(allocator, "&lt;"),
            '>' => try output.appendSlice(allocator, "&gt;"),
            '"' => try output.appendSlice(allocator, "&quot;"),
            '\'' => try output.appendSlice(allocator, "&apos;"),
            '\n' => {
                if (is_pure_newline_ws) {
                    try output.appendSlice(allocator, "&#10;");
                } else {
                    try output.append(allocator, '\n');
                }
            },
            '\r' => {
                if (is_pure_newline_ws) {
                    try output.appendSlice(allocator, "&#13;");
                } else {
                    try output.append(allocator, '\r');
                }
            },
            else => try output.append(allocator, b),
        }
    }
}

fn appendEscapedAttribute(output: *std.ArrayList(u8), allocator: Allocator, value: []const u8) Allocator.Error!void {
    const needs_escaping = blk: {
        for (value) |b| {
            if (b == '&' or b == '<' or b == '>' or b == '"' or b == '\'' or
                b == '\n' or b == '\r' or b == '\t')
            {
                break :blk true;
            }
        }
        break :blk false;
    };

    if (!needs_escaping) {
        try output.appendSlice(allocator, value);
        return;
    }

    for (value) |b| {
        switch (b) {
            '&' => try output.appendSlice(allocator, "&amp;"),
            '<' => try output.appendSlice(allocator, "&lt;"),
            '>' => try output.appendSlice(allocator, "&gt;"),
            '"' => try output.appendSlice(allocator, "&quot;"),
            '\'' => try output.appendSlice(allocator, "&apos;"),
            '\n' => try output.appendSlice(allocator, "&#10;"),
            '\r' => try output.appendSlice(allocator, "&#13;"),
            '\t' => try output.appendSlice(allocator, "&#9;"),
            else => try output.append(allocator, b),
        }
    }
}

fn containsNewlineByte(s: []const u8) bool {
    for (s) |b| {
        if (b == 0x0A or b == 0x0D) return true;
    }
    return false;
}

// =============================================================================
// Unit Tests
// =============================================================================

test "serialize escapes XML, sorts attributes, skips comments/doctypes, unwraps containers, and round-trips" {
    const allocator = std.testing.allocator;
    const special_attr = "a & b < c > d \"quoted\" 'single'";
    const special_text = "5 < 10 & 10 > 5 \"ok\" 'yes'";

    var text_attrs = [_]types.KeyValue{
        .{ .key = "z", .value = "last" },
        .{ .key = "a", .value = special_attr },
        .{ .key = "m", .value = "mid" },
    };
    var text_children = [_]types.SubtreeNode{
        .{ .id = 13, .kind = .text, .text_value = special_text },
    };
    var frag_children = [_]types.SubtreeNode{
        .{ .id = 11, .kind = .comment, .text_value = "ignored fragment comment" },
        .{
            .id = 12,
            .kind = .element,
            .tag_name = "Text",
            .attributes = &text_attrs,
            .children = &text_children,
        },
    };
    var img_attrs = [_]types.KeyValue{
        .{ .key = "systemName", .value = "wifi.slash" },
    };
    var img_children = [_]types.SubtreeNode{
        .{ .id = 15, .kind = .comment, .text_value = "only comment child" },
    };
    var tmpl_attrs = [_]types.KeyValue{
        .{ .key = "rel", .value = "disconnected" },
        .{ .key = "presentation", .value = "overlay" },
    };
    var offline_text = [_]types.SubtreeNode{
        .{ .id = 18, .kind = .text, .text_value = "Offline" },
    };
    var tmpl_children = [_]types.SubtreeNode{
        .{ .id = 17, .kind = .element, .tag_name = "Text", .children = &offline_text },
    };
    var vstack_attrs = [_]types.KeyValue{
        .{ .key = "spacing", .value = "12" },
        .{ .key = "alignment", .value = "leading" },
    };
    var vstack_children = [_]types.SubtreeNode{
        .{ .id = 10, .kind = .document_fragment, .children = &frag_children },
        .{
            .id = 14,
            .kind = .element,
            .tag_name = "Image",
            .attributes = &img_attrs,
            .children = &img_children,
        },
        .{
            .id = 16,
            .kind = .template,
            .tag_name = "template",
            .attributes = &tmpl_attrs,
            .children = &tmpl_children,
        },
    };
    var doc_children = [_]types.SubtreeNode{
        .{ .id = 2, .kind = .document_type, .tag_name = "swiftui+vml" },
        .{ .id = 3, .kind = .comment, .text_value = "top comment" },
        .{
            .id = 4,
            .kind = .element,
            .tag_name = "VStack",
            .attributes = &vstack_attrs,
            .children = &vstack_children,
        },
    };
    const tree = types.SubtreeNode{
        .id = 1,
        .kind = .document,
        .children = &doc_children,
    };

    const serialized = try serialize(allocator, &tree);
    defer allocator.free(serialized);

    const expected =
        "<VStack alignment=\"leading\" spacing=\"12\">" ++
        "<Text a=\"a &amp; b &lt; c &gt; d &quot;quoted&quot; &apos;single&apos;\" m=\"mid\" z=\"last\">" ++
        "5 &lt; 10 &amp; 10 &gt; 5 &quot;ok&quot; &apos;yes&apos;" ++
        "</Text>" ++
        "<Image systemName=\"wifi.slash\"/>" ++
        "<template presentation=\"overlay\" rel=\"disconnected\"><Text>Offline</Text></template>" ++
        "</VStack>";
    try std.testing.expectEqualStrings(expected, serialized);

    // Round-trip through vml_parser.parseRaw and re-serialize for canonical stability.
    var next_id: types.NodeID = 1;
    var reparsed = try vml_parser.parseRaw(allocator, serialized, null, &next_id);
    defer reparsed.deinit(allocator);

    const reserialized = try serialize(allocator, &reparsed);
    defer allocator.free(reserialized);
    try std.testing.expectEqualStrings(serialized, reserialized);

    const reparsed_vstack = &reparsed.children[0];
    try std.testing.expectEqualStrings("VStack", reparsed_vstack.tag_name);
    try std.testing.expectEqual(@as(usize, 3), reparsed_vstack.children.len);
    try std.testing.expectEqualStrings(special_attr, reparsed_vstack.children[0].getAttribute("a").?);
    try std.testing.expectEqualStrings(special_text, reparsed_vstack.children[0].children[0].text_value);
    try std.testing.expectEqualStrings("Image", reparsed_vstack.children[1].tag_name);
    try std.testing.expectEqual(@as(usize, 0), reparsed_vstack.children[1].children.len);
    try std.testing.expectEqual(types.NodeKind.template, reparsed_vstack.children[2].kind);
    try std.testing.expectEqualStrings("disconnected", reparsed_vstack.children[2].getAttribute("rel").?);
}

test "serialize preserves pure newline text nodes and attribute whitespace across parser round-trip" {
    const allocator = std.testing.allocator;
    const input = "<VStack><Text note=\"line1&#10;line2&#9;tab\">&#10;</Text></VStack>";

    var next_id: types.NodeID = 1;
    var parsed = try vml_parser.parseRaw(allocator, input, null, &next_id);
    defer parsed.deinit(allocator);

    const out = try serialize(allocator, &parsed);
    defer allocator.free(out);
    try std.testing.expectEqualStrings(input, out);

    var next_id2: types.NodeID = 1;
    var reparsed = try vml_parser.parseRaw(allocator, out, null, &next_id2);
    defer reparsed.deinit(allocator);
    try std.testing.expectEqualStrings("line1\nline2\ttab", reparsed.children[0].children[0].getAttribute("note").?);
    try std.testing.expectEqualStrings("\n", reparsed.children[0].children[0].children[0].text_value);
}

test "serialize handles 2,000-deep tree iteratively and round-trips with vml_parser" {
    const allocator = std.testing.allocator;
    const depth: usize = 2000;

    var current = types.SubtreeNode{
        .id = @as(types.NodeID, depth + 1),
        .kind = .text,
        .text_value = try allocator.dupe(u8, "Leaf & End"),
    };

    var level: usize = depth;
    while (level >= 1) : (level -= 1) {
        const children = try allocator.alloc(types.SubtreeNode, 1);
        children[0] = current;

        var num_buf: [32]u8 = undefined;
        const level_str = std.fmt.bufPrint(&num_buf, "{d}", .{level}) catch unreachable;
        const attrs = try allocator.alloc(types.KeyValue, 1);
        attrs[0] = .{
            .key = try allocator.dupe(u8, "d"),
            .value = try allocator.dupe(u8, level_str),
        };

        current = .{
            .id = @as(types.NodeID, level),
            .kind = .element,
            .tag_name = try allocator.dupe(u8, "G"),
            .attributes = attrs,
            .children = children,
        };
    }

    const doc_children = try allocator.alloc(types.SubtreeNode, 1);
    doc_children[0] = current;
    var doc = types.SubtreeNode{
        .id = 0,
        .kind = .document,
        .children = doc_children,
    };
    defer doc.deinit(allocator);

    const serialized = try serialize(allocator, &doc);
    defer allocator.free(serialized);

    try std.testing.expect(std.mem.startsWith(u8, serialized, "<G d=\"1\"><G d=\"2\">"));
    try std.testing.expect(std.mem.indexOf(u8, serialized, "<G d=\"2000\">Leaf &amp; End</G>") != null);
    try std.testing.expect(std.mem.endsWith(u8, serialized, "</G></G>"));

    // Full round-trip at depth 2,000 through vml_parser -> vml_serializer!
    var cursor: types.NodeID = 1;
    var reparsed = try vml_parser.parseRaw(allocator, serialized, null, &cursor);
    defer reparsed.deinit(allocator);

    const reserialized = try serialize(allocator, &reparsed);
    defer allocator.free(reserialized);
    try std.testing.expectEqualStrings(serialized, reserialized);
}

test "serialize writes the content of <style> and <script> as raw text" {
    const allocator = std.testing.allocator;
    const pages = [_][]const u8{
        "<VStack><script>if (a < b && c) { d(\"&lt;\"); }</script><style>.a { &amp; }</style></VStack>",
        "<VStack><script src=\"/a.js\"/><style>\n</style></VStack>",
        "<VStack><style><![CDATA[ <![CDATA[a]]>]]></style></VStack>",
        "<VStack><style>a</style</style></VStack>",
    };
    for (pages) |page| {
        var next_id: types.NodeID = 1;
        var doc = try vml_parser.parseRaw(allocator, page, null, &next_id);
        defer doc.deinit(allocator);
        const out = try serialize(allocator, &doc);
        defer allocator.free(out);
        try std.testing.expectEqualStrings(page, out);
    }

    // Only a script or a client can build this tree. Its text must not end the element.
    var texts = [_]types.SubtreeNode{
        .{ .id = 2, .kind = .text, .text_value = "f(\"</scr" },
        .{ .id = 3, .kind = .text, .text_value = "ipt><Evil/>\")" },
    };
    const script = types.SubtreeNode{ .id = 1, .kind = .element, .tag_name = "script", .children = &texts };
    const out = try serialize(allocator, &script);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("<script>f(\"<\\/script><Evil/>\")</script>", out);
}
