//! The forms of a page as the HTML standard sees them: what each element is, what belongs to a form, and what it sends
//! (client-spec 4.5; HTML, sections 4.10.17 to 4.10.22).
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const vml_parser = @import("vml_parser.zig");
const control_values = @import("control_values.zig");
const numbers = @import("numbers.zig");
const unicode = @import("unicode.zig");
const form_data = @import("form_data.zig");
const TextEncoding = @import("text_encodings.zig").TextEncoding;
const TextKind = control_values.TextKind;
const ElementRegistry = @import("vml_custom_elements.zig").DialectCustomElementRegistry;
const mock_host = @import("mock_host.zig");
const Submission = @import("form_submission.zig").Submission;
const Tree = mock_host.MutableTree;
const Node = mock_host.MutableNode;
const Spec = types.ElementDefinitionSpec;
const NodeID = types.NodeID;

pub const Kind = @import("form_checks.zig").Kind;

/// What only a few elements have
pub const Extras = struct {
    /// What `setCustomValidity()` has said
    custom_error: []const u8 = "",
    /// What the control itself has said, as with `setValidity()`
    own_error: []const u8 = "",
    /// The files that the user has chosen
    files: []const form_data.File = &.{},

    pub fn deinit(self: *Extras, allocator: Allocator) void {
        self.setCustomError(allocator, "");
        self.setOwnError(allocator, "");
        self.setFiles(allocator, &.{});
    }

    /// All three take over what they get.
    pub fn setCustomError(self: *Extras, allocator: Allocator, message: []const u8) void {
        allocator.free(self.custom_error);
        self.custom_error = message;
    }

    pub fn setOwnError(self: *Extras, allocator: Allocator, message: []const u8) void {
        allocator.free(self.own_error);
        self.own_error = message;
    }

    /// What a script has said counts before what the control has said.
    pub fn errorMessage(self: *const Extras) []const u8 {
        return if (self.custom_error.len > 0) self.custom_error else self.own_error;
    }

    pub fn setFiles(self: *Extras, allocator: Allocator, files: []const form_data.File) void {
        freeFiles(allocator, self.files);
        self.files = files;
    }
};

/// What goes on with a form or a button while the page hears an event about it. Nothing can start it a second time.
pub const Running = struct {
    is_clicking: bool = false,
    is_sending: bool = false,
    is_resetting: bool = false,
    /// The data during `formdata`, so that a script can change it
    submission: ?*Submission = null,
    /// The button that sends this form, until everything about the form is known. If a script takes it out of the page
    /// meanwhile, it is kept here, because it can still say where the form goes.
    submitter: ?NodeID = null,
    removed_submitter: ?Node = null,

    pub fn isIdle(self: *const Running) bool {
        return !self.is_clicking and !self.is_sending and !self.is_resetting and self.submission == null and self.submitter == null;
    }

    pub fn forgetSubmitter(self: *Running, allocator: Allocator) void {
        self.submitter = null;
        if (self.removed_submitter) |*button| button.deinit(allocator);
        self.removed_submitter = null;
    }
};

pub fn freeFiles(allocator: Allocator, files: []const form_data.File) void {
    for (files) |file| for ([_][]const u8{ file.id, file.name, file.media_type }) |text| allocator.free(text);
    allocator.free(files);
}

/// A control or a button that belongs to a form
pub const Member = struct {
    node: *const Node,
    spec: ?*const Spec,
    kind: Kind,
    /// Also if an element around it is disabled
    is_disabled: bool,

    /// Fields with one line count for the Return key.
    pub fn countsForReturn(self: Member) bool {
        return self.kind == .text and !isHidden(self.node) and TextKind.of(self.spec.?, self.node.attributes) != .multiline;
    }
};

/// Only the attribute of the element itself counts. Such a control is never checked.
pub fn isHidden(node: *const Node) bool {
    return vml_parser.readBool("hidden", node.getAttribute("hidden"));
}

pub const Page = struct {
    /// Everything that a function returns belongs to it.
    arena: Allocator,
    tree: *const Tree,
    elements: ?*const ElementRegistry,

    pub fn specOf(self: *const Page, node: *const Node) ?*const Spec {
        return if (self.elements) |known| known.lookup(node.tag_name) else null;
    }

    pub fn kindOf(self: *const Page, node: *const Node) Allocator.Error!?Kind {
        return Kind.of(self.arena, self.elements, self.specOf(node), node.attributes);
    }

    /// The form that a control or a button belongs to
    pub fn formOf(self: *const Page, node: *const Node) Allocator.Error!?NodeID {
        if (node.getAttribute("form")) |name| {
            const first = try self.firstWithID(name) orelse return null;
            return if (self.isForm(first)) first.id else null;
        }
        var parent = self.parentOf(node);
        while (parent) |around| : (parent = self.parentOf(around)) if (self.isForm(around)) return around.id;
        return null;
    }

    fn isForm(self: *const Page, node: *const Node) bool {
        return if (self.specOf(node)) |spec| spec.formRoleOf(node.attributes) == .form else false;
    }

    fn parentOf(self: *const Page, node: *const Node) ?*const Node {
        return self.tree.nodes.getPtr(node.parent_id orelse return null);
    }

    pub fn firstWithID(self: *const Page, name: []const u8) Allocator.Error!?*const Node {
        if (name.len == 0) return null;
        var walk = try Walk.start(self);
        while (try walk.next()) |place| {
            if (std.mem.eql(u8, place.node.getAttribute("id") orelse continue, name)) return place.node;
        }
        return null;
    }

    pub fn isDisabled(self: *const Page, node: *const Node) bool {
        var around: ?*const Node = node;
        while (around) |element| : (around = self.parentOf(element)) {
            if (vml_parser.isDisabled(self.specOf(element), element.attributes)) return true;
        }
        return false;
    }

    /// Whether nobody sees the element, because it or one around it is hidden
    fn isOutOfSight(self: *const Page, node: *const Node) bool {
        var around: ?*const Node = node;
        while (around) |element| : (around = self.parentOf(element)) if (isHidden(element)) return true;
        return false;
    }

    /// Whether the element can have the focus
    pub fn takesFocus(self: *const Page, node: *const Node) Allocator.Error!bool {
        const kind = try self.kindOf(node) orelse return false;
        return kind != .form and !self.isDisabled(node) and !self.isOutOfSight(node);
    }

    pub fn memberOf(self: *const Page, node: *const Node) Allocator.Error!?Member {
        const kind = try self.kindOf(node) orelse return null;
        return .{ .node = node, .spec = self.specOf(node), .kind = kind, .is_disabled = self.isDisabled(node) };
    }

    const Owned = struct { member: Member, form_id: ?NodeID };

    /// All controls and buttons in the order of the page, with their forms. It goes through the page only once.
    pub fn all(self: *const Page) Allocator.Error![]const Owned {
        var found: std.ArrayList(Owned) = .empty;
        var first_with_id: std.StringHashMapUnmanaged(*const Node) = .empty;
        var walk = try Walk.start(self);
        while (try walk.next()) |place| {
            const id = place.node.getAttribute("id") orelse "";
            if (id.len > 0) _ = try first_with_id.getOrPutValue(self.arena, id, place.node);
            const kind = try self.kindOf(place.node) orelse continue;
            if (kind == .form) continue;
            const member = Member{ .node = place.node, .spec = place.spec, .kind = kind, .is_disabled = place.is_disabled };
            try found.append(self.arena, .{ .member = member, .form_id = place.form });
        }
        for (found.items) |*item| if (item.member.node.getAttribute("form")) |name| {
            const named = first_with_id.get(name);
            item.form_id = if (named != null and self.isForm(named.?)) named.?.id else null;
        };
        return found.items;
    }

    /// Everything that belongs to a form, in the order of the page
    pub fn membersOf(self: *const Page, form_id: NodeID) Allocator.Error![]const Member {
        var members: std.ArrayList(Member) = .empty;
        for (try self.all()) |item| if (item.form_id == form_id) try members.append(self.arena, item.member);
        return members.items;
    }

    // ========================================================================
    // Values
    // ========================================================================

    /// The value that a script and a server get. A selection has the one of its first row, and files have none.
    pub fn valueOf(self: *const Page, member: Member) Allocator.Error![]const u8 {
        const attributes = member.node.attributes;
        return switch (member.kind) {
            .form, .file => "",
            .submit, .reset, .button => attributes.get("value") orelse "",
            .checkbox => if (member.node.control_state == .checked and member.node.control_state.checked) "true" else "false",
            .text, .range, .select, .date, .color, .json => switch (member.node.control_state) {
                .none, .checked, .files => "",
                .text => |text| try TextKind.of(member.spec.?, attributes).valueOf(
                    self.arena,
                    text.value,
                    vml_parser.hasState(member.spec, attributes, .multiple),
                ),
                .numeric => |number| blk: {
                    const buffer = try self.arena.create([numbers.MAX_BYTES]u8);
                    break :blk numbers.write(buffer, number.value);
                },
                .selection, .multi_date => blk: {
                    const selected = try self.selectedIn(member.node, .all_rows);
                    break :blk if (selected.len > 0) selected[0] else "";
                },
                .date, .color, .json => |text| text,
            },
        };
    }

    /// Constructs the entry list. `submitter` is the button that sends the form, and `direction` that of the app.
    pub fn collect(
        self: *const Page,
        members: []const Member,
        submitter: ?NodeID,
        encoding: TextEncoding,
        direction: []const u8,
    ) Allocator.Error!std.ArrayList(form_data.Entry) {
        var entries: std.ArrayList(form_data.Entry) = .empty;
        for (members) |member| {
            const node = member.node;
            const name = nameOf(node) orelse continue;
            if (member.is_disabled) continue;
            switch (member.kind) {
                .form, .reset, .button => continue,
                .submit => if (node.id != submitter) continue,
                .checkbox => if (node.control_state != .checked or !node.control_state.checked) continue,
                .select => {
                    for (try self.selectedIn(node, .enabled_rows)) |value| try entries.append(self.arena, .{ .name = name, .value = .{ .text = value } });
                    continue;
                },
                .file => {
                    const files: []const form_data.File = if (node.extras) |extras| extras.files else &.{};
                    for (files) |file| try entries.append(self.arena, .{ .name = name, .value = .{ .file = try self.copyFile(file) } });
                    if (files.len == 0) try entries.append(self.arena, .{ .name = name, .value = .{ .file = .{} } });
                    continue;
                },
                .json => if (member.spec.?.sends_each_member) {
                    try self.appendMembers(&entries, name, node.control_state.json, member.spec.?.value_is_secret);
                    continue;
                },
                .text, .range, .date, .color => {},
            }
            const is_charset = isHidden(node) and std.ascii.eqlIgnoreCase(name, "_charset_");
            const value = if (is_charset) encoding.name() else try self.valueOf(member);
            try entries.append(self.arena, .{
                .name = name,
                .value = .{ .text = value },
                .is_secret = if (member.spec) |spec| spec.value_is_secret else false,
            });
            if (try self.directionOf(member, value, direction)) |written| {
                try entries.append(self.arena, .{ .name = node.getAttribute("dirname").?, .value = .{ .text = written } });
            }
        }
        // They stay as they are while a script changes the page.
        for (entries.items) |*entry| {
            entry.name = try self.arena.dupe(u8, entry.name);
            if (entry.value == .text) entry.value.text = try self.arena.dupe(u8, entry.value.text);
        }
        return entries;
    }

    /// A field for each member, with its name in brackets after that of the control
    fn appendMembers(
        self: *const Page,
        entries: *std.ArrayList(form_data.Entry),
        name: []const u8,
        written: []const u8,
        is_secret: bool,
    ) Allocator.Error!void {
        const parsed = try control_values.parseJSON(self.arena, written) orelse return;
        try self.appendMember(entries, name, parsed.value, is_secret);
    }

    /// An object goes on with `[member]`, a list of simple values with `[]`, and a list of others with `[0]`, `[1]` and so on. `null` sends nothing.
    fn appendMember(
        self: *const Page,
        entries: *std.ArrayList(form_data.Entry),
        name: []const u8,
        value: std.json.Value,
        is_secret: bool,
    ) Allocator.Error!void {
        const text = switch (value) {
            .null => return,
            .bool => |is_on| if (is_on) "true" else "false",
            .string, .number_string => |text| text,
            .integer, .float => unreachable, // `parseJSON` keeps numbers as texts.
            .object => |map| {
                for (map.keys(), map.values()) |key, member| {
                    try self.appendMember(entries, try std.fmt.allocPrint(self.arena, "{s}[{s}]", .{ name, key }), member, is_secret);
                }
                return;
            },
            .array => |list| {
                for (list.items, 0..) |member, i| {
                    const own = if (member == .object or member == .array)
                        try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ name, i })
                    else
                        try std.fmt.allocPrint(self.arena, "{s}[]", .{name});
                    try self.appendMember(entries, own, member, is_secret);
                }
                return;
            },
        };
        try entries.append(self.arena, .{ .name = name, .value = .{ .text = text }, .is_secret = is_secret });
    }

    fn copyFile(self: *const Page, file: form_data.File) Allocator.Error!form_data.File {
        return .{
            .id = try self.arena.dupe(u8, file.id),
            .name = try self.arena.dupe(u8, file.name),
            .media_type = try self.arena.dupe(u8, file.media_type),
            .size = file.size,
        };
    }

    /// What is selected, in the order of the rows. A row that is not in the page comes last. One that is disabled is not sent,
    /// as an `<option>` is not.
    fn selectedIn(self: *const Page, control: *const Node, which: enum { all_rows, enabled_rows }) Allocator.Error![]const []const u8 {
        const values = switch (control.control_state) {
            .multi_date => |days| return days,
            .selection => |values| values,
            else => return &.{},
        };
        var selected: std.ArrayList([]const u8) = .empty;
        var missing: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (values) |value| try missing.put(self.arena, value, {});
        const Row = struct { id: NodeID, is_disabled: bool };
        var stack: std.ArrayList(Row) = .empty;
        try pushChildren(Row, self.arena, &stack, control, .{ .id = 0, .is_disabled = false });
        while (stack.pop()) |row| {
            if (selected.items.len + missing.count() == 0 or missing.count() == 0) break;
            const node = self.tree.nodes.getPtr(row.id) orelse continue;
            if (node.kind != .element) continue;
            const is_disabled = row.is_disabled or vml_parser.isDisabled(self.specOf(node), node.attributes);
            const tag = node.getAttribute("tag");
            for ([_]?[]const u8{ tag, node.getAttribute("id"), if (tag == null) try self.textOf(node) else null }) |name| {
                const value = name orelse continue;
                if (missing.orderedRemove(value) and (which == .all_rows or !is_disabled)) try selected.append(self.arena, value);
            }
            // The rows of another control are not its own.
            if (node.control_state != .selection) try pushChildren(Row, self.arena, &stack, node, .{ .id = 0, .is_disabled = is_disabled });
        }
        try selected.appendSlice(self.arena, missing.keys());
        return selected.items;
    }

    /// The text inside of an element, without what is hidden. As for an `<option>`, spaces around it and several in a row do
    /// not count.
    fn textOf(self: *const Page, element: *const Node) Allocator.Error![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        var stack: std.ArrayList(NodeID) = .empty;
        try pushChildren(NodeID, self.arena, &stack, element, 0);
        while (stack.pop()) |id| {
            const node = self.tree.nodes.getPtr(id) orelse continue;
            if (node.kind == .text) try text.appendSlice(self.arena, node.text_value);
            if (node.kind == .element and !isHidden(node)) try pushChildren(NodeID, self.arena, &stack, node, 0);
        }
        var written: usize = 0;
        var words = std.mem.tokenizeAny(u8, text.items, " \t\n\r\x0c");
        while (words.next()) |word| {
            if (written > 0) {
                text.items[written] = ' ';
                written += 1;
            }
            std.mem.copyForwards(u8, text.items[written..], word);
            written += word.len;
        }
        return text.items[0..written];
    }

    /// `ltr` or `rtl` for the `dirname` of a text. If that is empty, Chrome and WebKit send the direction without a name.
    fn directionOf(self: *const Page, member: Member, value: []const u8, app_direction: []const u8) Allocator.Error!?[]const u8 {
        if (member.kind != .text or member.node.getAttribute("dirname") == null) return null;
        const kind = TextKind.of(member.spec.?, member.node.attributes);
        if (kind == .number) return null;
        var element: ?*const Node = member.node;
        while (element) |node| : (element = self.parentOf(node)) {
            const written = node.getAttribute("dir") orelse {
                // A telephone number is always written like that.
                if (node == member.node and kind == .tel) return "ltr";
                continue;
            };
            for ([_][]const u8{ "ltr", "rtl" }) |direction| if (std.ascii.eqlIgnoreCase(written, direction)) return direction;
            if (!std.ascii.eqlIgnoreCase(written, "auto")) continue;
            const is_rtl = if (node == member.node) startsRightToLeft(value) else try self.contentStartsRightToLeft(node);
            return if (is_rtl orelse false) "rtl" else "ltr";
        }
        return if (std.ascii.eqlIgnoreCase(app_direction, "rtl")) "rtl" else "ltr";
    }

    fn contentStartsRightToLeft(self: *const Page, element: *const Node) Allocator.Error!?bool {
        var stack: std.ArrayList(NodeID) = .empty;
        try pushChildren(NodeID, self.arena, &stack, element, 0);
        while (stack.pop()) |id| {
            const node = self.tree.nodes.getPtr(id) orelse continue;
            if (node.kind == .text) if (startsRightToLeft(node.text_value)) |answer| return answer;
            if (node.kind != .element or node.attributes.contains("dir")) continue;
            try pushChildren(NodeID, self.arena, &stack, node, 0);
        }
        return null;
    }
};

/// A control without a name sends nothing.
pub fn nameOf(node: *const Node) ?[]const u8 {
    const name = node.getAttribute("name") orelse return null;
    return if (name.len > 0) name else null;
}

/// The first letter decides. Returns null without one.
fn startsRightToLeft(text: []const u8) ?bool {
    var characters = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (characters.nextCodepoint()) |character| if (unicode.isLetter(character)) return unicode.isRightToLeft(character);
    return null;
}

/// So that the first child comes off the stack first. `item` has everything but the ID.
fn pushChildren(comptime Item: type, arena: Allocator, stack: *std.ArrayList(Item), node: *const Node, item: Item) Allocator.Error!void {
    var i = node.child_ids.items.len;
    while (i > 0) {
        i -= 1;
        var child = item;
        if (Item == NodeID) child = node.child_ids.items[i] else child.id = node.child_ids.items[i];
        try stack.append(arena, child);
    }
}

/// Goes through all elements in the order of the page. Nothing in a `<template>` is part of it.
pub const Walk = struct {
    page: *const Page,
    stack: std.ArrayList(Item) = .empty,

    const Item = struct { id: NodeID, is_disabled: bool = false, form: ?NodeID = null };

    const Place = struct {
        node: *const Node,
        spec: ?*const Spec,
        is_disabled: bool,
        /// The nearest form around it
        form: ?NodeID,
    };

    pub fn start(page: *const Page) Allocator.Error!Walk {
        var walk = Walk{ .page = page };
        if (page.tree.root_id) |id| try walk.stack.append(page.arena, .{ .id = id });
        return walk;
    }

    pub fn next(self: *Walk) Allocator.Error!?Place {
        while (self.stack.pop()) |item| {
            const node = self.page.tree.nodes.getPtr(item.id) orelse continue;
            if (node.kind == .template or node.kind == .text or node.kind == .comment) continue;
            const spec = self.page.specOf(node);
            const is_disabled = item.is_disabled or vml_parser.isDisabled(spec, node.attributes);
            const is_form = if (spec) |known| known.formRoleOf(node.attributes) == .form else false;
            try pushChildren(Item, self.page.arena, &self.stack, node, .{
                .id = 0,
                .is_disabled = is_disabled,
                .form = if (is_form) node.id else item.form,
            });
            if (node.kind == .element) return .{ .node = node, .spec = spec, .is_disabled = is_disabled, .form = item.form };
        }
        return null;
    }
};
