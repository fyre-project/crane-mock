const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");

pub const RegistryError = error{
    InvalidArgument,
    OutOfMemory,
};

pub const RESERVED_ENVELOPE_TAGS = [_][]const u8{
    "vml",
    "head",
    "body",
    "title",
    "meta",
    "link",
    "script",
    "style",
    "template",
};

pub fn isReservedEnvelopeTag(tag_name: []const u8) bool {
    for (RESERVED_ENVELOPE_TAGS) |reserved| {
        if (std.mem.eql(u8, tag_name, reserved)) return true;
    }
    return false;
}

pub fn isValidTagName(tag_name: []const u8) bool {
    if (tag_name.len == 0) return false;
    if (tag_name[0] >= '0' and tag_name[0] <= '9') return false;
    for (tag_name) |c| {
        if (c <= 0x20 or c == 0x7f) return false;
    }
    if (isReservedEnvelopeTag(tag_name)) return false;
    return true;
}

/// What a manifest says about a value that no app and no client may say
pub const Refusal = struct {
    tag_name: []const u8,
    reason: enum { value_attributes, value_is_alias, alias_without_control, members_without_json },

    /// The words are those of Swift, because the author of an app reads them. The caller owns them.
    pub fn write(self: Refusal, allocator: Allocator) Allocator.Error![]u8 {
        return switch (self.reason) {
            .value_attributes => std.fmt.allocPrint(allocator, "<{s}> is a form control, so it declares no value attributes. " ++
                "Name the attribute that `value` is an alias of with `valueAlias:`, or pass nil.", .{self.tag_name}),
            .value_is_alias => std.fmt.allocPrint(allocator, "<{s}>: `valueAlias:` names the attribute that `value` is an alias of, not `value` itself. Pass nil.", .{self.tag_name}),
            .alias_without_control => std.fmt.allocPrint(allocator, "<{s}> is no form control, so it has no `valueAlias:`. " ++
                "Register it with registerFormControl, or name its attribute with `valueAttributes:`.", .{self.tag_name}),
            .members_without_json => std.fmt.allocPrint(allocator, "<{s}>: `sendsEachMember:` is only for a control of the type `.json`.", .{self.tag_name}),
        };
    }
};

/// The first element that says something wrong about its value
pub fn refusalOf(manifest: *const types.DialectManifest) ?Refusal {
    for (manifest.elements) |*el| {
        const reason: @FieldType(Refusal, "reason") = if (el.sends_each_member and (el.form_role != .control or el.control_state_schema != .json))
            .members_without_json
        else if (el.form_role != .control)
            (if (el.value_alias.len > 0) .alias_without_control else continue)
        else if (el.value_attributes.len > 0 or el.presence_attributes.len > 0)
            .value_attributes
        else if (std.mem.eql(u8, el.value_alias, "value"))
            .value_is_alias
        else
            continue;
        return .{ .tag_name = el.tag_name, .reason = reason };
    }
    return null;
}

pub fn validateManifest(manifest: *const types.DialectManifest) bool {
    if (std.mem.trim(u8, manifest.dialect, " \t\r\n").len == 0) return false;
    for (manifest.dialect) |c| {
        if (c < 0x20 or c == 0x7f) return false;
    }
    for (manifest.elements) |*el| {
        if (!isValidTagName(el.tag_name)) return false;
    }
    return refusalOf(manifest) == null and manifest.prepared_modifiers.len <= types.MAX_PREPARED_MODIFIERS;
}

/// A form control has its value in the attribute that `value` is an alias of, and then in `value`.
fn nameValue(allocator: Allocator, element: *types.ElementDefinitionSpec) Allocator.Error!void {
    if (element.form_role != .control) return;
    const names: []const []const u8 = if (element.value_alias.len > 0) &.{ element.value_alias, "value" } else &.{"value"};
    const owned = try types.dupeStringSlice(allocator, names);
    types.freeStringSlice(allocator, element.value_names);
    element.value_names = owned;
}

const AsciiCaseInsensitiveContext = struct {
    pub fn hash(_: @This(), s: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        for (s) |c| {
            const b = [1]u8{std.ascii.toLower(c)};
            h.update(&b);
        }
        return h.final();
    }

    pub fn eql(_: @This(), a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

const LowerIndexMap = std.HashMapUnmanaged(
    []const u8,
    usize,
    AsciiCaseInsensitiveContext,
    std.hash_map.default_max_load_percentage,
);

/// Boot-time (and runtime-replaceable) dialect custom element registry.
///
/// Stores an owned deep copy of a validated `DialectManifest` and provides:
///  - O(1) exact case-preserving `lookup(tag_name)` -> `?*const ElementDefinitionSpec`
///  - O(1) ASCII case-insensitive `suggest(tag_name)` -> `?[]const u8` (canonical casing)
pub const DialectCustomElementRegistry = struct {
    manifest: types.DialectManifest = .{},
    exact_index: std.StringHashMapUnmanaged(usize) = .empty,
    lower_index: LowerIndexMap = .empty,

    pub fn fromManifest(allocator: Allocator, src: *const types.DialectManifest) RegistryError!DialectCustomElementRegistry {
        if (!validateManifest(src)) return error.InvalidArgument;

        var cloned = try src.clone(allocator);
        errdefer cloned.deinit(allocator);
        for (cloned.elements) |*element| try nameValue(allocator, element);

        var exact_index: std.StringHashMapUnmanaged(usize) = .empty;
        errdefer exact_index.deinit(allocator);

        var lower_index: LowerIndexMap = .empty;
        errdefer lower_index.deinit(allocator);

        if (cloned.elements.len > 0) {
            try exact_index.ensureTotalCapacity(allocator, @intCast(cloned.elements.len));
            try lower_index.ensureTotalCapacity(allocator, @intCast(cloned.elements.len));
            for (cloned.elements, 0..) |*el, i| {
                // Exact index: latest definition wins if duplicate exact tag name appears.
                try exact_index.put(allocator, el.tag_name, i);
                // Lower index: keep first canonical casing if distinct-cased variants exist.
                const gop = try lower_index.getOrPut(allocator, el.tag_name);
                if (!gop.found_existing) {
                    gop.value_ptr.* = i;
                }
            }
        }

        return .{
            .manifest = cloned,
            .exact_index = exact_index,
            .lower_index = lower_index,
        };
    }

    pub fn deinit(self: *DialectCustomElementRegistry, allocator: Allocator) void {
        self.exact_index.deinit(allocator);
        self.lower_index.deinit(allocator);
        self.manifest.deinit(allocator);
    }

    /// Exact case-preserving lookup by `tag_name`.
    pub fn lookup(self: *const DialectCustomElementRegistry, name: []const u8) ?*const types.ElementDefinitionSpec {
        const idx = self.exact_index.get(name) orelse return null;
        return &self.manifest.elements[idx];
    }

    /// O(1) case-insensitive lookup returning the registered canonical `tag_name` casing.
    pub fn suggest(self: *const DialectCustomElementRegistry, name: []const u8) ?[]const u8 {
        const idx = self.lower_index.get(name) orelse return null;
        return self.manifest.elements[idx].tag_name;
    }

    pub fn elementCount(self: *const DialectCustomElementRegistry) usize {
        return self.manifest.elements.len;
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

const text_field_states = [_]types.StateAttribute{
    .{ .state = .multiline, .name = "axis", .value = "vertical" },
    .{ .state = .placeholder, .name = "placeholder" },
    .{ .state = .placeholder, .name = "prompt" },
};
/// XAML says the opposite of `disabled`.
const is_not_enabled = types.StateAttribute{ .state = .disabled, .name = "IsEnabled", .value = "False" };

/// The elements that the tests use, from several dialects and from an app.
pub const test_controls = [_]types.ElementDefinitionSpec{
    .{ .tag_name = "WebForm", .form_role = .form },
    .{
        .tag_name = "TextField",
        .form_role = .control,
        .control_state_schema = .text,
        .value_alias = "text",
        .state_attributes = &text_field_states,
        .selection_start_attribute = "selectionStart",
        .selection_end_attribute = "selectionEnd",
    },
    .{ .tag_name = "SecureField", .form_role = .control, .control_state_schema = .text, .value_alias = "text", .value_is_secret = true },
    .{ .tag_name = "TextEditor", .form_role = .control, .control_state_schema = .text, .value_alias = "text", .state_attributes = &.{.{ .state = .multiline, .name = "" }} },
    .{ .tag_name = "Toggle", .form_role = .control, .control_state_schema = .checked, .value_alias = "isOn" },
    .{ .tag_name = "DisclosureGroup", .control_state_schema = .checked, .value_attributes = &.{"isExpanded"} },
    // Of an app: its attribute only has to be there.
    .{ .tag_name = "Expander", .control_state_schema = .checked, .value_attributes = &.{"open"}, .presence_attributes = &.{"open"} },
    .{ .tag_name = "Section", .control_state_schema = .checked, .value_attributes = &.{"isExpanded"}, .default_value = "true" },
    .{ .tag_name = "TabView", .control_state_schema = .selection, .value_attributes = &.{"selection"} },
    .{
        .tag_name = "Slider",
        .form_role = .control,
        .control_state_schema = .numeric,
        .min_attributes = &.{ "min", "Minimum" },
        .max_attributes = &.{ "max", "Maximum" },
        .step_attributes = &.{"step"},
    },
    .{
        .tag_name = "Picker",
        .form_role = .control,
        .control_state_schema = .selection,
        .value_alias = "selection",
    },
    // Without one of these attributes, it only arranges its rows.
    .{
        .tag_name = "Table",
        .form_role = .control,
        .form_role_attributes = &.{ "value", "selection" },
        .control_state_schema = .selection,
        .value_alias = "selection",
    },
    .{ .tag_name = "Tab", .state_attributes = &.{.{ .state = .selected, .name = "selected" }} },
    .{ .tag_name = "Row", .state_attributes = &.{.{ .state = .checked, .name = "checked" }} },
    .{
        .tag_name = "DatePicker",
        .form_role = .control,
        .control_state_schema = .date,
        .value_alias = "selection",
        .default_value = "now",
        .min_attributes = &.{"min"},
        .max_attributes = &.{"max"},
        .state_attributes = &.{
            .{ .state = .day_only, .name = "displayedComponents", .value = "date" },
            .{ .state = .time_only, .name = "displayedComponents", .value = "hourAndMinute" },
            .{ .state = .time_only, .name = "displayedComponents", .value = "hourMinuteAndSecond" },
            .{ .state = .seconds, .name = "displayedComponents", .value = "hourMinuteAndSecond" },
        },
    },
    .{
        .tag_name = "MultiDatePicker",
        .form_role = .control,
        .control_state_schema = .multi_date,
        .value_alias = "selection",
        .min_attributes = &.{"min"},
        .max_attributes = &.{"max"},
    },
    .{
        .tag_name = "ColorPicker",
        .form_role = .control,
        .control_state_schema = .color,
        .value_alias = "selection",
        .default_value = "#000000",
        .state_attributes = &.{.{ .state = .@"opaque", .name = "supportsOpacity", .value = "false" }},
    },
    .{ .tag_name = "PhotosPicker", .form_role = .control, .control_state_schema = .files },
    // Controls of an app
    .{ .tag_name = "PriceRange", .form_role = .control, .control_state_schema = .json, .sends_each_member = true },
    .{ .tag_name = "Drawing", .form_role = .control, .control_state_schema = .json },
    .{ .tag_name = "Appointment", .form_role = .control, .control_state_schema = .date },
    .{ .tag_name = "Swatch", .form_role = .control, .control_state_schema = .color },
    .{ .tag_name = "Button", .form_role = .button, .state_attributes = &.{is_not_enabled} },
    .{ .tag_name = "NavigationLink", .link_attributes = &.{"destination"}, .link_opens = .push },
    .{ .tag_name = "Link", .link_attributes = &.{"destination"}, .link_opens = .in_browser },
    // A link of an app with two names for its address.
    .{ .tag_name = "Anchor", .link_attributes = &.{ "to", "href" }, .link_opens = .in_browser },
    .{ .tag_name = "HyperlinkButton", .link_attributes = &.{"NavigateUri"}, .state_attributes = &.{is_not_enabled} },
    .{
        .tag_name = "TextBox",
        .form_role = .control,
        .control_state_schema = .text,
        .value_alias = "Text",
        .state_attributes = &.{ is_not_enabled, .{ .state = .read_only, .name = "IsReadOnly" }, .{ .state = .placeholder, .name = "PlaceholderText" } },
        .selection_start_attribute = "SelectionStart",
    },
    .{
        .tag_name = "ListView",
        .control_state_schema = .selection,
        .value_attributes = &.{"SelectedItems"},
        .state_attributes = &.{
            .{ .state = .multiple, .name = "SelectionMode", .value = "Multiple" },
            .{ .state = .multiple, .name = "SelectionMode", .value = "Extended" },
        },
    },
    .{ .tag_name = "PasswordBox", .control_state_schema = .text, .value_attributes = &.{"Password"}, .value_is_secret = true },
    .{ .tag_name = "CheckBox", .control_state_schema = .checked, .value_attributes = &.{"IsChecked"} },
    .{ .tag_name = "CalendarDatePicker", .control_state_schema = .date, .value_attributes = &.{"Date"} },
    // Without a range of its own, it goes from 0 to 10.
    .{ .tag_name = "Dial", .control_state_schema = .numeric, .value_attributes = &.{"value"}, .min_attributes = &.{"min"}, .max_attributes = &.{"max"}, .default_min = "0", .default_max = "10" },
    .{
        .tag_name = "NumberBox",
        .control_state_schema = .numeric,
        .value_attributes = &.{"Value"},
        .min_attributes = &.{"Minimum"},
        .max_attributes = &.{"Maximum"},
        .step_attributes = &.{"SmallChange"},
    },
    .{ .tag_name = "RatingControl", .control_state_schema = .numeric, .value_attributes = &.{"Value"} },
    .{ .tag_name = "Volume", .control_state_schema = .numeric, .value_attributes = &.{"value"}, .default_value = "5", .min_attributes = &.{"min"} },
    .{ .tag_name = "PinField", .control_state_schema = .numeric, .value_attributes = &.{"value"}, .value_is_secret = true, .min_attributes = &.{"min"} },
};

pub const test_manifest = types.DialectManifest{ .dialect = "swiftui", .elements = @constCast(&test_controls) };

test "DialectCustomElementRegistry exact lookup and O(1) case-insensitive suggest" {
    const allocator = std.testing.allocator;
    var elems = [_]types.ElementDefinitionSpec{
        .{
            .tag_name = "VStack",
            .observed_attributes = &.{ "spacing", "alignment" },
            .default_aria_role = "group",
        },
        .{
            .tag_name = "RatingSlider",
            .observed_attributes = &.{ "value", "min", "max" },
            .form_role = .control,
            .control_state_schema = .numeric,
            .default_aria_role = "slider",
            .template_slots = &.{"thumb"},
            .context_specific_modifiers = true,
            .js_properties = &.{"value"},
            .js_methods = &.{"reset"},
            .dispatched_events = &.{ "input", "change" },
        },
        .{
            .tag_name = "H1Card",
        },
    };
    const manifest = types.DialectManifest{
        .dialect = "swiftui",
        .content_type = "text/swiftui+vml",
        .vss_media_type = "text/swiftui+vss",
        .elements = &elems,
        .modifiers = &.{ "padding", "foregroundStyle" },
        .native_functions = &.{"share"},
        .capability_ids = &.{"haptics"},
    };

    var reg = try DialectCustomElementRegistry.fromManifest(allocator, &manifest);
    defer reg.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 3), reg.elementCount());

    // Exact case-preserving lookup succeeds only for exact casing.
    const slider = reg.lookup("RatingSlider").?;
    try std.testing.expectEqual(types.FormRole.control, slider.form_role);
    try std.testing.expectEqual(types.ControlStateSchema.numeric, slider.control_state_schema);
    try std.testing.expectEqualStrings("slider", slider.default_aria_role);
    try std.testing.expect(reg.lookup("ratingslider") == null);
    try std.testing.expect(reg.lookup("RATINGSLIDER") == null);
    try std.testing.expect(reg.lookup("vstack") == null);
    try std.testing.expect(reg.lookup("H1Card") != null);

    // O(1) case-insensitive suggestion returns canonical PascalCase tag name.
    try std.testing.expectEqualStrings("VStack", reg.suggest("vstack").?);
    try std.testing.expectEqualStrings("VStack", reg.suggest("VSTACK").?);
    try std.testing.expectEqualStrings("RatingSlider", reg.suggest("rAtInGsLiDeR").?);
    try std.testing.expectEqualStrings("H1Card", reg.suggest("h1card").?);
    try std.testing.expect(reg.suggest("NonExistent") == null);
}

test "DialectCustomElementRegistry strict validation rejects invalid dialect, tag names, and reserved tags" {
    const allocator = std.testing.allocator;

    // Empty / whitespace dialect
    try std.testing.expectError(error.InvalidArgument, DialectCustomElementRegistry.fromManifest(allocator, &.{ .dialect = "" }));
    try std.testing.expectError(error.InvalidArgument, DialectCustomElementRegistry.fromManifest(allocator, &.{ .dialect = "   \t\n" }));
    try std.testing.expectError(error.InvalidArgument, DialectCustomElementRegistry.fromManifest(allocator, &.{ .dialect = "swift\x00ui" }));

    // More modifiers to prepare for than a node has bits
    const too_many = [_][]const u8{"scaleEffect"} ** 9;
    try std.testing.expectError(error.InvalidArgument, DialectCustomElementRegistry.fromManifest(allocator, &.{ .dialect = "swiftui", .prepared_modifiers = &too_many }));

    // Empty, digit-leading, whitespace, and control-char tag names
    const bad_tags = [_][]const u8{
        "",
        "0Card",
        "1Button",
        "9",
        "V Stack",
        " Text",
        "Text\t",
        "Text\n",
        "Text\r",
        "Text\x00",
        "Text\x1f",
        "Text\x7f",
    };
    for (bad_tags) |bad| {
        var elems = [_]types.ElementDefinitionSpec{.{ .tag_name = bad }};
        try std.testing.expectError(
            error.InvalidArgument,
            DialectCustomElementRegistry.fromManifest(allocator, &.{ .dialect = "swiftui", .elements = &elems }),
        );
    }

    // All 8 exact lowercase VML envelope tags rejected (names are case-sensitive, VML 3.2)
    for (RESERVED_ENVELOPE_TAGS) |tag| {
        var elems = [_]types.ElementDefinitionSpec{.{ .tag_name = tag }};
        try std.testing.expectError(
            error.InvalidArgument,
            DialectCustomElementRegistry.fromManifest(allocator, &.{ .dialect = "swiftui", .elements = &elems }),
        );
    }

    // PascalCase UI views such as "Link" (and "Title", "Body", etc.) MUST be accepted
    var allowed_elems = [_]types.ElementDefinitionSpec{
        .{ .tag_name = "Link", .observed_attributes = &.{"href"}, .default_aria_role = "link" },
        .{ .tag_name = "Title" },
    };
    var ok_reg = try DialectCustomElementRegistry.fromManifest(allocator, &.{
        .dialect = "swiftui",
        .elements = &allowed_elems,
    });
    defer ok_reg.deinit(allocator);
    try std.testing.expect(ok_reg.lookup("Link") != null);
    try std.testing.expect(ok_reg.lookup("link") == null);
    try std.testing.expectEqualStrings("Link", ok_reg.suggest("link").?);
    try std.testing.expect(ok_reg.lookup("Title") != null);
}

test "DialectCustomElementRegistry handles duplicate tags, distinct-cased tags, and valid custom names" {
    const allocator = std.testing.allocator;
    var elems = [_]types.ElementDefinitionSpec{
        .{ .tag_name = "my-widget", .default_aria_role = "region" },
        .{ .tag_name = "My_Widget", .default_aria_role = "group" },
        .{ .tag_name = "CustomInput" },
        .{ .tag_name = "CustomInput", .form_role = .control, .control_state_schema = .text },
        .{ .tag_name = "custominput" },
    };
    const manifest = types.DialectManifest{
        .dialect = "qt-quick",
        .elements = &elems,
    };
    var reg = try DialectCustomElementRegistry.fromManifest(allocator, &manifest);
    defer reg.deinit(allocator);

    try std.testing.expectEqualStrings("region", reg.lookup("my-widget").?.default_aria_role);
    try std.testing.expectEqualStrings("group", reg.lookup("My_Widget").?.default_aria_role);
    // Latest exact definition wins for "CustomInput"
    try std.testing.expectEqual(types.FormRole.control, reg.lookup("CustomInput").?.form_role);
    try std.testing.expectEqual(types.ControlStateSchema.text, reg.lookup("CustomInput").?.control_state_schema);
    // Distinct casing "custominput" has its own exact entry
    try std.testing.expectEqual(types.FormRole.none, reg.lookup("custominput").?.form_role);
    // First canonical casing wins in O(1) case-insensitive suggest
    try std.testing.expectEqualStrings("CustomInput", reg.suggest("CUSTOMINPUT").?);
}

test "a manifest says how a control takes another value than `value`, and nothing else" {
    const allocator = std.testing.allocator;
    const Case = struct { spec: types.ElementDefinitionSpec, message: []const u8 };
    for ([_]Case{
        .{
            .spec = .{ .tag_name = "StarRating", .form_role = .control, .control_state_schema = .numeric, .value_attributes = &.{"stars"} },
            .message = "<StarRating> is a form control, so it declares no value attributes. Name the attribute that `value` is an alias of with `valueAlias:`, or pass nil.",
        },
        .{
            .spec = .{ .tag_name = "Switch", .form_role = .control, .control_state_schema = .checked, .presence_attributes = &.{"on"} },
            .message = "<Switch> is a form control, so it declares no value attributes. Name the attribute that `value` is an alias of with `valueAlias:`, or pass nil.",
        },
        .{
            .spec = .{ .tag_name = "StarRating", .form_role = .control, .control_state_schema = .numeric, .value_alias = "value" },
            .message = "<StarRating>: `valueAlias:` names the attribute that `value` is an alias of, not `value` itself. Pass nil.",
        },
        .{
            .spec = .{ .tag_name = "Panel", .control_state_schema = .checked, .value_alias = "open" },
            .message = "<Panel> is no form control, so it has no `valueAlias:`. Register it with registerFormControl, or name its attribute with `valueAttributes:`.",
        },
        .{
            .spec = .{ .tag_name = "StarRating", .form_role = .control, .control_state_schema = .numeric, .sends_each_member = true },
            .message = "<StarRating>: `sendsEachMember:` is only for a control of the type `.json`.",
        },
    }) |case| {
        var elements = [_]types.ElementDefinitionSpec{case.spec};
        const manifest = types.DialectManifest{ .dialect = "swiftui", .elements = &elements };
        try std.testing.expect(!validateManifest(&manifest));
        const message = try refusalOf(&manifest).?.write(allocator);
        defer allocator.free(message);
        try std.testing.expectEqualStrings(case.message, message);
    }
    try std.testing.expectEqual(null, refusalOf(&test_manifest));
}
