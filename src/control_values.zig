//! The value of a control: how the engine reads it from the attributes and writes it, and what it says about an attribute
//! that it cannot read (client-spec 3.4). `attrs` has a function `get(name) ?[]const u8` everywhere here.
const std = @import("std");
const findUserInfo = @import("addresses.zig").findUserInfo;
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const vml_parser = @import("vml_parser.zig");
const dates = @import("dates.zig");
const numbers = @import("numbers.zig");
const Patterns = @import("pattern.zig").Patterns;
const host_names = @import("host_names.zig");
const Color = @import("colors.zig").Color;
const Clock = dates.Clock;
const Spec = types.ElementDefinitionSpec;
const hasState = vml_parser.hasState;
const trimASCII = vml_parser.trimASCII;

/// How many bytes of a value or an `id` a message shows.
const MAX_SHOWN_BYTES: usize = 100;

// ============================================================================
// Reading and Writing
// ============================================================================

/// Reads the state of a control from its attributes. One that cannot be read counts as missing.
pub fn readControlState(allocator: Allocator, spec: *const Spec, attrs: anytype, clock: Clock) Allocator.Error!types.ControlState {
    var state = try readValue(allocator, spec, attrs, clock);
    if (state == .text) {
        state.text.selection_start = vml_parser.readTextOffset(attrs, spec.selection_start_attribute);
        state.text.selection_end = vml_parser.readTextOffset(attrs, spec.selection_end_attribute);
    }
    return state;
}

/// The first of its value attributes that the element has holds the value. Without it, the default counts.
fn readValue(allocator: Allocator, spec: *const Spec, attrs: anytype, clock: Clock) Allocator.Error!types.ControlState {
    if (vml_parser.firstAttribute(spec.valueNames(), attrs)) |attribute| {
        if (try parseValue(allocator, spec, attrs, clock, attribute)) |state| return state;
    }
    return readDefault(allocator, spec, attrs, clock);
}

/// The value of a control when no attribute has one
pub fn readDefault(allocator: Allocator, spec: *const Spec, attrs: anytype, clock: Clock) Allocator.Error!types.ControlState {
    if (spec.default_value) |value| if (spec.valueNames().len > 0) {
        if (spec.control_state_schema == .date and std.mem.eql(u8, value, "now")) {
            const reader = DateReader.of(spec, attrs, clock);
            const now = Range(DateReader).of(reader, spec, attrs).clamp(reader, dates.Moment.at(clock));
            return .{ .date = try now.write(allocator, reader.parts) };
        }
        const attribute = types.KeyValue{ .key = spec.valueNames()[0], .value = value };
        if (try parseValue(allocator, spec, attrs, clock, attribute)) |state| return state;
    };
    return switch (spec.control_state_schema) {
        .none => .none,
        .text => .{ .text = .{ .value = "" } },
        .checked => .{ .checked = false },
        .selection => .{ .selection = &.{} },
        .numeric => .{ .numeric = numberInRange(spec, attrs, null) },
        .date => .{ .date = "" },
        .multi_date => .{ .multi_date = &.{} },
        .color => .{ .color = "" },
        .json => .{ .json = "" },
        .files => .{ .files = &.{} },
    };
}

/// Returns null if the value cannot be read.
pub fn parseValue(
    allocator: Allocator,
    spec: *const Spec,
    attrs: anytype,
    clock: Clock,
    attribute: types.KeyValue,
) Allocator.Error!?types.ControlState {
    const text = attribute.value;
    const state: types.ControlState = switch (spec.control_state_schema) {
        .none => .none,
        .files => return null,
        .text => .{ .text = .{ .value = text } },
        .checked => .{ .checked = checkedValue(spec, attribute) orelse return null },
        .selection => return .{ .selection = try readSelection(allocator, text, hasState(spec, attrs, .multiple)) },
        .numeric => .{ .numeric = .{ .value = vml_parser.parseFiniteDecimalDouble(text) orelse return null } },
        .date => .{ .date = text },
        .multi_date => {
            const items = try vml_parser.parseStringList(allocator, text);
            defer types.freeStringSlice(allocator, items);
            return normalize(allocator, spec, attrs, clock, .{ .multi_date = items }, .page);
        },
        .color => .{ .color = text },
        .json => .{ .json = text },
    };
    return normalize(allocator, spec, attrs, clock, state, .page);
}

/// Writes a value in the one form that the client and a server get, and moves it into the range of the control. Returns null
/// if it is no value of this control.
pub fn normalize(
    allocator: Allocator,
    spec: *const Spec,
    attrs: anytype,
    clock: Clock,
    state: types.ControlState,
    written_by: enum { page, user },
) Allocator.Error!?types.ControlState {
    if (!std.mem.eql(u8, @tagName(state), @tagName(spec.control_state_schema))) return null;
    switch (state) {
        // Only a choice of the user or a script gives a control its files.
        .files => return null,
        .none, .checked, .selection => return try state.clone(allocator),
        .text => |text| {
            const kind = TextKind.of(spec, attrs);
            const value = switch (written_by) {
                .page => try kind.sanitize(allocator, text.value, hasState(spec, attrs, .multiple)),
                // Letters would vanish while the user types, so only the line breaks go.
                .user => try kind.withoutLineBreaks(allocator, text.value),
            };
            return withSelection(value, text.selection_start, text.selection_end);
        },
        .numeric => |number| {
            if (!std.math.isFinite(number.value)) return null;
            return .{ .numeric = numberInRange(spec, attrs, number.value) };
        },
        .date => |text| {
            if (isEmpty(text)) return if (spec.default_value == null) .{ .date = "" } else null;
            const reader = DateReader.of(spec, attrs, clock);
            const moment = reader.read(text) orelse return null;
            return .{ .date = try Range(DateReader).of(reader, spec, attrs).clamp(reader, moment).write(allocator, reader.parts) };
        },
        .multi_date => |items| {
            const reader = DateReader.of(spec, attrs, clock);
            const range = Range(DateReader).of(reader, spec, attrs);
            var days: std.ArrayList(i32) = .empty;
            defer days.deinit(allocator);
            var is_any_date = items.len == 0;
            for (items) |item| {
                const date = reader.read(item) orelse continue;
                is_any_date = true;
                if (range.contains(reader, date)) try days.append(allocator, date.day);
            }
            if (!is_any_date) return null;
            std.mem.sort(i32, days.items, {}, std.sort.asc(i32));

            var texts: std.ArrayList([]const u8) = .empty;
            errdefer {
                for (texts.items) |text| allocator.free(text);
                texts.deinit(allocator);
            }
            for (days.items, 0..) |day, i| {
                if (i > 0 and day == days.items[i - 1]) continue;
                try texts.ensureUnusedCapacity(allocator, 1);
                texts.appendAssumeCapacity(try (dates.Moment{ .day = day }).write(allocator, .day));
            }
            return .{ .multi_date = try texts.toOwnedSlice(allocator) };
        },
        .color => |text| {
            if (isEmpty(text)) return if (spec.default_value == null) .{ .color = "" } else null;
            var color = Color.read(text) orelse return null;
            if (hasState(spec, attrs, .@"opaque")) color.alpha = 255;
            return .{ .color = try color.write(allocator) };
        },
        .json => |text| {
            const written = try writeJSON(allocator, text) orelse return null;
            // As for a date, the page's empty value stands for the default. The user can always take the value away.
            if (written.len > 0 or written_by == .user or spec.default_value == null) return .{ .json = written };
            allocator.free(written);
            return null;
        },
    }
}

/// How deeply the JSON of a value can be nested
const MAX_JSON_DEPTH = 64;

/// The one way to write a value of the type `json`: without spaces, with its members in their order and its numbers as they are written. Empty for no value, which is an empty text or `null`. Null if the text is no JSON.
pub fn writeJSON(allocator: Allocator, text: []const u8) Allocator.Error!?[]u8 {
    const written = trimASCII(text);
    if (written.len == 0) return try allocator.dupe(u8, "");
    var parsed = try parseJSON(allocator, written) orelse return null;
    defer parsed.deinit();
    if (parsed.value == .null) return try allocator.dupe(u8, "");
    return try std.json.Stringify.valueAlloc(allocator, parsed.value, .{});
}

/// Numbers stay texts. Null if it is no JSON, or nested too deeply.
pub fn parseJSON(allocator: Allocator, text: []const u8) Allocator.Error!?std.json.Parsed(std.json.Value) {
    var depth: usize = 0;
    var is_in_string = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (is_in_string) {
            if (text[i] == '\\') i += 1 else if (text[i] == '"') is_in_string = false;
        } else switch (text[i]) {
            '"' => is_in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > MAX_JSON_DEPTH) return null;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    const options = std.json.ParseOptions{ .parse_numbers = false, .duplicate_field_behavior = .use_last, .allocate = .alloc_always };
    return std.json.parseFromSlice(std.json.Value, allocator, text, options) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// Whether two values that `writeJSON` has written say the same, whatever the order of their members is
pub fn isSameJSON(allocator: Allocator, a: []const u8, b: []const u8) Allocator.Error!bool {
    if (std.mem.eql(u8, a, b)) return true;
    var first = try parseJSON(allocator, a) orelse return false;
    defer first.deinit();
    var second = try parseJSON(allocator, b) orelse return false;
    defer second.deinit();
    return saysTheSame(first.value, second.value);
}

fn saysTheSame(a: std.json.Value, b: std.json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |value| value == b.bool,
        .string => |value| std.mem.eql(u8, value, b.string),
        .number_string => |value| isSameNumber(value, b.number_string),
        .integer, .float => unreachable, // `parseJSON` keeps numbers as texts.
        .array => |list| list.items.len == b.array.items.len and for (list.items, b.array.items) |one, other| {
            if (!saysTheSame(one, other)) break false;
        } else true,
        .object => |map| map.count() == b.object.count() and for (map.keys(), map.values()) |key, one| {
            if (!saysTheSame(one, b.object.get(key) orelse break false)) break false;
        } else true,
    };
}

/// `30` and `30.0` are one number. Two long whole numbers are not, also if a float cannot tell them apart.
fn isSameNumber(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    if (std.mem.indexOfAny(u8, a, ".eE") == null and std.mem.indexOfAny(u8, b, ".eE") == null) return false;
    return (std.fmt.parseFloat(f64, a) catch return false) == (std.fmt.parseFloat(f64, b) catch return false);
}

/// Whether a script and a server get the same for both texts. A server writes some of them in its own way when it repeats them.
pub fn haveSameValue(allocator: Allocator, spec: *const Spec, attrs: anytype, a: types.ControlState, b: types.ControlState) Allocator.Error!bool {
    if (a != .text or b != .text) return a.hasSameValue(b);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const kind, const is_multiple = .{ TextKind.of(spec, attrs), hasState(spec, attrs, .multiple) };
    const value = try kind.valueOf(arena.allocator(), a.text.value, is_multiple);
    return std.mem.eql(u8, value, try kind.valueOf(arena.allocator(), b.text.value, is_multiple));
}

/// Keeps the selection of a text inside of it.
pub fn withSelection(text: []const u8, start: ?i32, end: ?i32) types.ControlState {
    const length: i32 = @intCast(@min(utf16Length(text), std.math.maxInt(i32)));
    return .{ .text = .{
        .value = text,
        .selection_start = if (start) |position| std.math.clamp(position, 0, length) else null,
        .selection_end = if (end) |position| std.math.clamp(position, 0, length) else null,
    } };
}

/// Whether a page selects nothing. Then the element inside with `tag=""` is selected, if there is one. `[]` really is nothing.
pub fn hasEmptySelection(spec: *const Spec, attrs: anytype) bool {
    if (spec.control_state_schema != .selection) return false;
    const attribute = vml_parser.firstAttribute(spec.valueNames(), attrs);
    return isEmpty(if (attribute) |found| found.value else spec.default_value orelse "");
}

/// Whether the attribute `name` can change the value of a control.
pub fn dependsOn(spec: *const Spec, name: []const u8) bool {
    for ([_][]const []const u8{ spec.valueNames(), spec.min_attributes, spec.max_attributes, spec.step_attributes }) |names| {
        if (types.containsString(names, name)) return true;
    }
    for (spec.state_attributes) |item| switch (item.state) {
        .multiline, .multiple, .day_only, .time_only, .seconds, .@"opaque" => if (std.mem.eql(u8, item.name, name)) return true,
        else => {},
    };
    // As in HTML, these two change what an e-mail field takes.
    if (spec.form_role != .control or spec.control_state_schema != .text) return false;
    return std.mem.eql(u8, name, "multiple") or std.mem.eql(u8, name, "type");
}

fn isEmpty(text: []const u8) bool {
    return trimASCII(text).len == 0;
}

pub fn utf16Length(text: []const u8) usize {
    return std.unicode.calcUtf16LeLen(text) catch text.len;
}

/// Whether an attribute that holds the value says true or false. The manifest says which ones only have to be there.
fn checkedValue(spec: *const Spec, attribute: types.KeyValue) ?bool {
    if (vml_parser.xamlBoolValue(attribute.value)) |is_checked| return is_checked;
    for (spec.presence_attributes) |name| {
        if (std.mem.eql(u8, name, attribute.key)) return vml_parser.presenceBoolValue(name, attribute.value);
    }
    return vml_parser.explicitBoolValue(attribute.key, attribute.value);
}

fn readSelection(allocator: Allocator, raw: []const u8, is_multiple: bool) Allocator.Error![]const []const u8 {
    if (try vml_parser.parseJsonList(allocator, raw)) |items| return items;
    if (is_multiple) return vml_parser.parseCommaSeparatedList(allocator, raw);
    return if (raw.len == 0) &.{} else types.dupeStringSlice(allocator, &.{raw});
}

// ============================================================================
// Texts
// ============================================================================

/// What kind of text a control has: the `type` of an `<input>`, or a `<textarea>`.
pub const TextKind = enum {
    text,
    search,
    tel,
    url,
    email,
    number,
    password,
    multiline,

    pub fn of(spec: *const Spec, attrs: anytype) TextKind {
        if (hasState(spec, attrs, .multiline)) return .multiline;
        if (spec.value_is_secret) return .password;
        const written = attrs.get("type") orelse return .text;
        for ([_]TextKind{ .search, .tel, .url, .email, .number }) |kind| {
            if (std.ascii.eqlIgnoreCase(written, @tagName(kind))) return kind;
        }
        return .text;
    }

    pub fn takesPattern(self: TextKind) bool {
        return self != .number and self != .multiline;
    }

    /// The value sanitization algorithm of HTML
    pub fn sanitize(self: TextKind, allocator: Allocator, text: []const u8, is_multiple: bool) Allocator.Error![]const u8 {
        switch (self) {
            .number => return if (numbers.read(text) == null) "" else allocator.dupe(u8, text),
            .url, .email => {},
            else => return self.withoutLineBreaks(allocator, text),
        }
        const line = try self.withoutLineBreaks(allocator, text);
        defer allocator.free(line);
        if (self == .url or !is_multiple) return allocator.dupe(u8, trimSpaces(line));
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var addresses = std.mem.splitScalar(u8, line, ',');
        try out.appendSlice(allocator, trimSpaces(addresses.first()));
        while (addresses.next()) |address| try out.print(allocator, ",{s}", .{trimSpaces(address)});
        return out.toOwnedSlice(allocator);
    }

    /// The value that a script and a server get while `text` stands in the field. It belongs to `arena`.
    pub fn valueOf(self: TextKind, arena: Allocator, text: []const u8, is_multiple: bool) Allocator.Error![]const u8 {
        const value = try self.sanitize(arena, text, is_multiple);
        switch (self) {
            .multiline => {
                const lines = try std.mem.replaceOwned(u8, arena, value, "\r\n", "\n");
                std.mem.replaceScalar(u8, lines, '\r', '\n');
                return lines;
            },
            .email => {
                // The host is written as DNS knows it: `xn--mnchen-3ya.example`.
                if (std.mem.indexOfNone(u8, value, &ascii_signs) == null) return value;
                var out: std.ArrayList(u8) = .empty;
                var addresses = std.mem.splitScalar(u8, value, ',');
                while (addresses.next()) |address| {
                    if (out.items.len > 0) try out.append(arena, ',');
                    const at = std.mem.lastIndexOfScalar(u8, address, '@') orelse {
                        try out.appendSlice(arena, address);
                        continue;
                    };
                    const host = try host_names.toAscii(arena, address[at + 1 ..]) orelse address[at + 1 ..];
                    try out.print(arena, "{s}@{s}", .{ address[0..at], host });
                }
                return out.items;
            },
            else => return value,
        }
    }

    const ascii_signs = blk: {
        var signs: [128]u8 = undefined;
        for (&signs, 0..) |*sign, i| sign.* = i;
        break :blk signs;
    };

    fn withoutLineBreaks(self: TextKind, allocator: Allocator, text: []const u8) Allocator.Error![]const u8 {
        const copy = try allocator.dupe(u8, text);
        if (self == .multiline or std.mem.indexOfAny(u8, text, "\r\n") == null) return copy;
        defer allocator.free(copy);
        var length: usize = 0;
        for (text) |sign| if (sign != '\r' and sign != '\n') {
            copy[length] = sign;
            length += 1;
        };
        return allocator.dupe(u8, copy[0..length]);
    }
};

/// The ASCII whitespace of HTML
pub fn trimSpaces(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\n\r\x0c");
}

// ============================================================================
// Ranges
// ============================================================================

/// The lowest and the highest value of a control. An end that no attribute says is missing.
pub fn Range(comptime Reader: type) type {
    const Value = Reader.Value;
    return struct {
        const Self = @This();
        min: ?Value,
        max: ?Value,

        pub fn of(reader: Reader, spec: *const Spec, attrs: anytype) Self {
            const range = written(reader, spec, attrs);
            return if (range.isInverted(reader)) .{ .min = range.max, .max = range.min } else range;
        }

        /// As the page has written it, also the wrong way round
        fn written(reader: Reader, spec: *const Spec, attrs: anytype) Self {
            return .{ .min = readEnd(reader, spec, attrs, .low), .max = readEnd(reader, spec, attrs, .high) };
        }

        fn isInverted(self: Self, reader: Reader) bool {
            return reader.order(self.min orelse return false, self.max orelse return false) == .gt;
        }

        fn clamp(self: Self, reader: Reader, value: Value) Value {
            if (self.min) |min| if (reader.order(value, min) == .lt) return min;
            if (self.max) |max| if (reader.order(value, max) == .gt) return max;
            return value;
        }

        fn contains(self: Self, reader: Reader, value: Value) bool {
            return reader.order(self.clamp(reader, value), value) == .eq;
        }
    };
}

pub const NumberReader = struct {
    pub const Value = f64;

    fn read(_: NumberReader, text: []const u8) ?f64 {
        return vml_parser.parseFiniteDecimalDouble(text);
    }

    fn order(_: NumberReader, a: f64, b: f64) std.math.Order {
        return std.math.order(a, b);
    }
};

const DateReader = struct {
    pub const Value = dates.Moment;
    parts: dates.Parts,
    clock: Clock,

    fn of(spec: *const Spec, attrs: anytype, clock: Clock) DateReader {
        const parts: dates.Parts = if (spec.control_state_schema == .multi_date or hasState(spec, attrs, .day_only))
            .day
        else if (!hasState(spec, attrs, .time_only))
            .day_and_time
        else if (hasState(spec, attrs, .seconds)) .time_with_seconds else .time;
        return .{ .parts = parts, .clock = clock };
    }

    fn read(self: DateReader, text: []const u8) ?dates.Moment {
        return dates.read(trimASCII(text), self.parts, self.clock.zone);
    }

    fn order(self: DateReader, a: dates.Moment, b: dates.Moment) std.math.Order {
        return a.order(b, self.parts);
    }
};

/// Whether something limits the dates of a control.
pub fn hasDateRange(spec: *const Spec, attrs: anytype) bool {
    const reader = DateReader.of(spec, attrs, .{});
    const range = Range(DateReader).of(reader, spec, attrs);
    return range.min != null or range.max != null;
}

/// The value and the range of a number. Without a value, the lowest one counts, because 0 can be outside.
fn numberInRange(spec: *const Spec, attrs: anytype, value: ?f64) @FieldType(types.ControlState, "numeric") {
    const range = Range(NumberReader).of(.{}, spec, attrs);
    return .{
        .value = range.clamp(.{}, value orelse range.min orelse 0),
        .min = range.min,
        .max = range.max,
        .step = if (vml_parser.firstAttribute(spec.step_attributes, attrs)) |step| vml_parser.parseFiniteDecimalDouble(step.value) else null,
    };
}

const End = enum { low, high };

fn readEnd(reader: anytype, spec: *const Spec, attrs: anytype, end: End) ?@TypeOf(reader).Value {
    const attribute = vml_parser.firstAttribute(if (end == .low) spec.min_attributes else spec.max_attributes, attrs);
    if (attribute) |found| if (reader.read(found.value)) |value| return value;
    return reader.read((if (end == .low) spec.default_min else spec.default_max) orelse return null);
}

// ============================================================================
// Values That Cannot Be Read
// ============================================================================

/// An attribute that the engine cannot read, or two that contradict each other
pub const WrongValue = struct {
    attribute: types.KeyValue,
    problem: Problem,
    other: ?types.KeyValue = null,

    const Problem = enum { no_boolean, no_number, no_date, no_dates, some_dates, no_color, no_json, no_end, inverted_range, no_pattern };
};

/// The value, both ends of the range, the step, and a range that is the wrong way round
pub const MAX_WRONG_VALUES = 5;

/// Finds the attributes that hold the value, the range or the pattern of a control and cannot be read.
pub fn findWrongValues(
    allocator: Allocator,
    spec: *const Spec,
    attrs: anytype,
    clock: Clock,
    patterns: *Patterns,
    buffer: *[MAX_WRONG_VALUES]WrongValue,
) Allocator.Error![]const WrongValue {
    var found: std.ArrayList(WrongValue) = .initBuffer(buffer);
    if (vml_parser.firstAttribute(spec.valueNames(), attrs)) |attribute| {
        if (try problemOf(allocator, spec, attrs, clock, attribute)) |problem| found.appendAssumeCapacity(.{ .attribute = attribute, .problem = problem });
    }
    switch (spec.control_state_schema) {
        .numeric => findWrongEnds(NumberReader{}, spec, attrs, &found),
        .date, .multi_date => findWrongEnds(DateReader.of(spec, attrs, clock), spec, attrs, &found),
        .text => if (spec.formRoleOf(attrs) == .control and TextKind.of(spec, attrs).takesPattern()) if (attrs.get("pattern")) |source| {
            if (!try patterns.isReadable(source)) {
                found.appendAssumeCapacity(.{ .attribute = .{ .key = "pattern", .value = source }, .problem = .no_pattern });
            }
        },
        else => return found.items,
    }
    if (spec.control_state_schema == .numeric) if (vml_parser.firstAttribute(spec.step_attributes, attrs)) |step| {
        if (!isEmpty(step.value) and vml_parser.parseFiniteDecimalDouble(step.value) == null) {
            found.appendAssumeCapacity(.{ .attribute = step, .problem = .no_end });
        }
    };
    return found.items;
}

fn problemOf(
    allocator: Allocator,
    spec: *const Spec,
    attrs: anytype,
    clock: Clock,
    attribute: types.KeyValue,
) Allocator.Error!?WrongValue.Problem {
    switch (spec.control_state_schema) {
        .none, .selection, .files => return null,
        // Without a value, an `aria-` attribute stands for the default, and that is no mistake.
        .checked => return if (attribute.value.len > 0 and checkedValue(spec, attribute) == null) .no_boolean else null,
        // An empty one says that there is no value.
        else => if (isEmpty(attribute.value)) return null,
    }
    switch (spec.control_state_schema) {
        .none, .selection, .files, .checked => unreachable,
        .text => return if (TextKind.of(spec, attrs) == .number and numbers.read(attribute.value) == null) .no_number else null,
        .numeric => return if (vml_parser.parseFiniteDecimalDouble(attribute.value) == null) .no_number else null,
        .color => return if (Color.read(attribute.value) == null) .no_color else null,
        .json => {
            const written = try writeJSON(allocator, attribute.value) orelse return .no_json;
            allocator.free(written);
            return null;
        },
        .date => return if (DateReader.of(spec, attrs, clock).read(attribute.value) == null) .no_date else null,
        .multi_date => {
            const items = try vml_parser.parseStringList(allocator, attribute.value);
            defer types.freeStringSlice(allocator, items);
            const reader = DateReader.of(spec, attrs, clock);
            var count: usize = 0;
            for (items) |item| count += @intFromBool(reader.read(item) != null);
            if (count == items.len) return null;
            return if (count == 0) .no_dates else .some_dates;
        },
    }
}

fn findWrongEnds(reader: anytype, spec: *const Spec, attrs: anytype, found: *std.ArrayList(WrongValue)) void {
    const low = vml_parser.firstAttribute(spec.min_attributes, attrs);
    const high = vml_parser.firstAttribute(spec.max_attributes, attrs);
    for ([_]?types.KeyValue{ low, high }) |end| {
        const attribute = end orelse continue;
        if (isEmpty(attribute.value) or reader.read(attribute.value) != null) continue;
        found.appendAssumeCapacity(.{ .attribute = attribute, .problem = .no_end });
    }
    if (low == null and high == null) return;
    if (!Range(@TypeOf(reader)).written(reader, spec, attrs).isInverted(reader)) return;
    // Without the other one, the default of the control is that end.
    found.appendAssumeCapacity(.{ .attribute = low orelse high.?, .problem = .inverted_range, .other = if (low == null) null else high });
}

/// Writes the message for the console: the element, what is wrong, and what counts instead. It never shows a secret.
pub fn describe(
    allocator: Allocator,
    spec: *const Spec,
    attrs: anytype,
    clock: Clock,
    wrong: WrongValue,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try writeElement(allocator, &out, spec.tag_name, attrs.get("id"));
    const is_secret = wrong.problem != .no_pattern and vml_parser.hasSecretValue(spec, attrs);
    try writeAttribute(allocator, &out, wrong.attribute, is_secret);
    if (wrong.other) |other| {
        try out.appendSlice(allocator, "and ");
        try writeAttribute(allocator, &out, other, is_secret);
    }
    const kind: []const u8 = if (spec.control_state_schema == .numeric) "a number" else "a date";
    switch (wrong.problem) {
        .no_boolean => try out.appendSlice(allocator, "is neither true nor false, so it counts as "),
        .no_number => try out.appendSlice(allocator, "is not a number, so it counts as "),
        .no_date => try out.appendSlice(allocator, "is not a date, so it counts as "),
        .no_dates => try out.appendSlice(allocator, "has no date, so it counts as "),
        .no_color => try out.appendSlice(allocator, "is not a color, so it counts as "),
        .no_json => try out.appendSlice(allocator, "is not JSON, so it counts as "),
        .some_dates => try out.appendSlice(allocator, "has an item that is not a date, so only the others count"),
        .no_end => try out.print(allocator, "is not {s}, so it is ignored", .{kind}),
        .inverted_range => try out.print(allocator, "{s} the lowest value above the highest one, so the two are swapped", .{
            if (wrong.other == null) "has" else "have",
        }),
        .no_pattern => try out.appendSlice(allocator, "is not a pattern that this engine can read, so it is ignored"),
    }
    switch (wrong.problem) {
        .no_boolean, .no_number, .no_date, .no_dates, .no_color, .no_json => {
            const state = try readControlState(allocator, spec, attrs, clock);
            defer state.deinit(allocator);
            try writeState(allocator, &out, state);
        },
        .some_dates, .no_end, .inverted_range, .no_pattern => {},
    }
    try out.append(allocator, '.');
    return out.toOwnedSlice(allocator);
}

/// The start of each message about an element: `<TextField id="name">: `
pub fn writeElement(allocator: Allocator, out: *std.ArrayList(u8), tag_name: []const u8, id: ?[]const u8) Allocator.Error!void {
    try out.print(allocator, "<{s}", .{tag_name});
    if (id) |name| {
        const shown, const rest = shorten(name);
        try out.print(allocator, " id=\"{s}{s}\"", .{ shown, rest });
    }
    try out.appendSlice(allocator, ">: ");
}

fn writeAttribute(allocator: Allocator, out: *std.ArrayList(u8), attribute: types.KeyValue, is_secret: bool) Allocator.Error!void {
    const value, const rest = if (is_secret) .{ "•••", "" } else shorten(attribute.value);
    try out.print(allocator, "{s}=\"{s}{s}\" ", .{ attribute.key, value, rest });
}

fn writeState(allocator: Allocator, out: *std.ArrayList(u8), state: types.ControlState) Allocator.Error!void {
    var buffer: [numbers.MAX_BYTES]u8 = undefined;
    const text = switch (state) {
        .checked => |is_checked| if (is_checked) "true" else "false",
        .numeric => |number| numbers.write(&buffer, number.value),
        .date, .color, .json => |text| text,
        // No date and no number can be read here.
        .multi_date, .text => "",
        .none, .selection, .files => unreachable,
    };
    try out.appendSlice(allocator, if (text.len > 0) text else "empty");
}

/// Cuts a long text between two characters. The second part stands for what is missing.
pub fn shorten(text: []const u8) struct { []const u8, []const u8 } {
    if (text.len <= MAX_SHOWN_BYTES) return .{ text, "" };
    var end = MAX_SHOWN_BYTES;
    while (text[end] & 0xC0 == 0x80) end -= 1;
    // A cut inside of the password of an address would leave a part of it, and nobody would see any more that it is one.
    var from: usize = 0;
    while (findUserInfo(text, from)) |found| : (from = found.at + 1) {
        if (found.start >= end) break;
        if (end <= found.at) {
            end = found.start;
            break;
        }
    }
    return .{ text[0..end], "…" };
}

test "a value is written in one way and stays in its range, and a warning names what cannot be read" {
    const allocator = std.testing.allocator;
    const vml_custom_elements = @import("vml_custom_elements.zig");
    var elements = try vml_custom_elements.DialectCustomElementRegistry.fromManifest(allocator, &vml_custom_elements.test_manifest);
    defer elements.deinit(allocator);
    // 24 December 2026, 18:30:15 in Berlin
    const zone = try @import("time_zones.zig").TimeZone.load(allocator, "Europe/Berlin") orelse return error.SkipZigTest;
    defer zone.deinit(allocator);
    const clock = Clock{ .zone = &zone, .now = 1798133415 };

    const text = struct {
        fn state(value: []const u8) types.ControlState {
            return .{ .text = .{ .value = value } };
        }
    }.state;
    const number = struct {
        fn state(value: f64, min: ?f64, max: ?f64) types.ControlState {
            return .{ .numeric = .{ .value = value, .min = min, .max = max } };
        }
    }.state;
    var patterns = Patterns.init(allocator);
    defer patterns.deinit();
    const Case = struct { []const u8, types.ControlState, []const u8 };
    const cases = [_]Case{
        // Numbers in their range
        .{ "<Slider value=\"12\" min=\"0\" max=\"10\"/>", number(10, 0, 10), "" },
        .{ "<Slider value=\"-1\" Minimum=\"0\" Maximum=\"10\"/>", number(0, 0, 10), "" },
        .{ "<Slider min=\"2\" max=\"5\"/>", number(2, 2, 5), "" },
        .{ "<Slider max=\"-5\"/>", number(-5, null, -5), "" },
        // No attribute holds a whole range, because that would be code of a language.
        .{ "<Slider value=\"7\" in=\"0...5\"/>", number(7, null, null), "" },
        .{ "<Slider value=\"7\" max=\"0...5\"/>", number(7, null, null), "<Slider>: max=\"0...5\" is not a number, so it is ignored." },
        .{ "<Dial/>", number(0, 0, 10), "" },
        .{ "<Dial value=\"50\"/>", number(10, 0, 10), "" },
        .{ "<Dial value=\"50\" max=\"\"/>", number(10, 0, 10), "" },
        .{ "<Dial value=\"50\" max=\"100\"/>", number(50, 0, 100), "" },
        .{ "<Dial value=\"50\" max=\"loud\"/>", number(10, 0, 10), "<Dial>: max=\"loud\" is not a number, so it is ignored." },
        .{ "<Slider value=\"12\" min=\"10\" max=\"0\"/>", number(10, 0, 10), "<Slider>: min=\"10\" and max=\"0\" have the lowest value above the highest one, so the two are swapped." },
        // Dates in the time zone of the user
        .{ "<DatePicker/>", .{ .date = "2026-12-24T18:30" }, "" },
        .{ "<DatePicker selection=\"\" displayedComponents=\"date\"/>", .{ .date = "2026-12-24" }, "" },
        .{ "<DatePicker displayedComponents=\"hourAndMinute\"/>", .{ .date = "18:30" }, "" },
        .{ "<DatePicker displayedComponents=\"hourMinuteAndSecond\"/>", .{ .date = "18:30:15" }, "" },
        .{ "<DatePicker selection=\"18:30\" displayedComponents=\"hourMinuteAndSecond\"/>", .{ .date = "18:30:00" }, "" },
        .{ "<DatePicker selection=\"2026-07-01T17:30:05Z\" displayedComponents=\"hourMinuteAndSecond\"/>", .{ .date = "19:30:05" }, "" },
        .{ "<DatePicker selection=\"18:30:40\" max=\"18:30:20\" displayedComponents=\"hourMinuteAndSecond\"/>", .{ .date = "18:30:20" }, "" },
        .{ "<DatePicker selection=\"soon\" displayedComponents=\"hourMinuteAndSecond\"/>", .{ .date = "18:30:15" }, "<DatePicker>: selection=\"soon\" is not a date, so it counts as 18:30:15." },
        .{ "<DatePicker selection=\"2026-07-01T17:30:00Z\"/>", .{ .date = "2026-07-01T19:30" }, "" },
        .{ "<DatePicker selection=\"2026-12-24T23:30:00Z\" displayedComponents=\"date\"/>", .{ .date = "2026-12-25" }, "" },
        .{ "<DatePicker selection=\"18:30\"/>", .{ .date = "2026-12-24T18:30" }, "<DatePicker>: selection=\"18:30\" is not a date, so it counts as 2026-12-24T18:30." },
        .{ "<DatePicker min=\"2027-01-01\"/>", .{ .date = "2027-01-01T00:00" }, "" },
        .{ "<DatePicker selection=\"2027-01-02\" min=\"2026-01-01\" max=\"2027-01-01\" displayedComponents=\"date\"/>", .{ .date = "2027-01-01" }, "" },
        .{ "<DatePicker selection=\"07:00\" min=\"20:00\" max=\"08:00\" displayedComponents=\"hourAndMinute\"/>", .{ .date = "08:00" }, "<DatePicker>: min=\"20:00\" and max=\"08:00\" have the lowest value above the highest one, so the two are swapped." },
        .{ "<DatePicker selection=\"2026-12-24\" max=\"soon\"/>", .{ .date = "2026-12-24T00:00" }, "<DatePicker>: max=\"soon\" is not a date, so it is ignored." },
        .{ "<MultiDatePicker selection='[\"2026-12-31\", \"2026-12-24T23:30:00Z\", \"2026-12-31T12:00\"]'/>", .{ .multi_date = &.{ "2026-12-25", "2026-12-31" } }, "" },
        .{ "<MultiDatePicker selection=\"2026-12-10, 2026-12-20, 2026-12-30\" min=\"2026-12-20\" max=\"2026-12-20\"/>", .{ .multi_date = &.{"2026-12-20"} }, "" },
        .{ "<MultiDatePicker selection=\"2026-12-10\" min=\"2026-12-20\"/>", .{ .multi_date = &.{} }, "" },
        .{ "<MultiDatePicker selection=\"2026-12-10, soon\"/>", .{ .multi_date = &.{"2026-12-10"} }, "<MultiDatePicker>: selection=\"2026-12-10, soon\" has an item that is not a date, so only the others count." },
        .{ "<MultiDatePicker id=\"days\" selection=\"soon\"/>", .{ .multi_date = &.{} }, "<MultiDatePicker id=\"days\">: selection=\"soon\" has no date, so it counts as empty." },
        // Colors
        .{ "<ColorPicker/>", .{ .color = "#000000" }, "" },
        .{ "<ColorPicker selection=\"#ff800066\"/>", .{ .color = "color(srgb 1 0.501961 0 / 0.4)" }, "" },
        .{ "<ColorPicker selection=\"#ff800066\" supportsOpacity=\"false\"/>", .{ .color = "#ff8000" }, "" },
        .{ "<ColorPicker selection=\"reddish\"/>", .{ .color = "#000000" }, "<ColorPicker>: selection=\"reddish\" is not a color, so it counts as #000000." },
        // Without a value, a boolean is true, also one that otherwise has to say it (VML 3.4).
        .{ "<Toggle isOn/>", .{ .checked = true }, "" },
        .{ "<Toggle isOn=\"\"/>", .{ .checked = true }, "" },
        .{ "<Toggle value/>", .{ .checked = true }, "" },
        // `checked` is what a script reads, and no attribute of the value.
        .{ "<Toggle checked/>", .{ .checked = false }, "" },
        .{ "<CheckBox IsChecked/>", .{ .checked = true }, "" },
        .{ "<DisclosureGroup isExpanded/>", .{ .checked = true }, "" },
        .{ "<Toggle isOn=\"yes\"/>", .{ .checked = false }, "<Toggle>: isOn=\"yes\" is neither true nor false, so it counts as false." },
        // Texts as a field of this type has them
        .{ "<TextField value=\"a&#10;b&#13;c \"/>", text("abc "), "" },
        .{ "<TextField value=\"a&#10;b\" axis=\"vertical\"/>", text("a\nb"), "" },
        .{ "<TextEditor value=\" a&#13;&#10;b \"/>", text(" a\r\nb "), "" },
        // A line break and a tab in the page stay in the value (VML 3.3).
        .{ "<TextEditor value=\"Milk\nBread\r\n\tEggs\rTea\"/>", text("Milk\nBread\n\tEggs\nTea"), "" },
        .{ "<TextField value=\"Milk\nBread\"/>", text("MilkBread"), "" },
        // A slider takes a number with white space around it, also with line breaks.
        .{ "<Slider value=\"\n5\t\" max=\"\n10\n\"/>", number(5, null, 10), "" },
        .{ "<TextField type=\"EMAIL\" value=\" ada@example.com&#10; \"/>", text("ada@example.com"), "" },
        .{ "<TextField type=\"email\" value=\" a@b.c , ,d@e.f\"/>", text("a@b.c , ,d@e.f"), "" },
        .{ "<TextField type=\"email\" value=\" a@b.c , ,d@e.f\" multiple=\"true\"/>", text("a@b.c,,d@e.f"), "" },
        .{ "<TextField type=\"url\" value=\" https://example.com \"/>", text("https://example.com"), "" },
        .{ "<TextField type=\"password\" value=\" 1 \"/>", text(" 1 "), "" },
        .{ "<SecureField type=\"number\" value=\" 1 \"/>", text(" 1 "), "" },
        .{ "<TextField type=\"number\" value=\"1.50\"/>", text("1.50"), "" },
        .{ "<TextField type=\"number\" value=\"1,5\"/>", text(""), "<TextField>: value=\"1,5\" is not a number, so it counts as empty." },
        .{ "<SecureField value=\"1234\"/>", text("1234"), "" },
        .{ "<TextField pattern=\"[0-9]{5}\"/>", text(""), "" },
        .{ "<TextField pattern=\"[0-9\"/>", text(""), "<TextField>: pattern=\"[0-9\" is not a pattern that this engine can read, so it is ignored." },
        .{ "<SecureField value=\"1\" pattern=\"(\"/>", text("1"), "<SecureField>: pattern=\"(\" is not a pattern that this engine can read, so it is ignored." },
        // It does not apply to these.
        .{ "<TextField type=\"number\" pattern=\"(\"/>", text(""), "" },
        .{ "<TextEditor pattern=\"(\"/>", text(""), "" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var next_id: types.NodeID = 1;
        var doc = try vml_parser.parseRawEx(allocator, case[0], &elements, clock, &next_id, null);
        defer doc.deinit(allocator);
        const node = &doc.children[0];
        errdefer std.debug.print("found {f}\n", .{std.json.fmt(node.control_state, .{})});
        try std.testing.expect(case[1].eql(node.control_state));

        const spec = elements.lookup(node.tag_name).?;
        const attrs = vml_parser.Attributes{ .items = node.attributes };
        var buffer: [MAX_WRONG_VALUES]WrongValue = undefined;
        const wrong = try findWrongValues(allocator, spec, attrs, clock, &patterns, &buffer);
        try std.testing.expectEqual(@intFromBool(case[2].len > 0), wrong.len);
        if (wrong.len == 0) continue;
        const message = try describe(allocator, spec, attrs, clock, wrong[0]);
        defer allocator.free(message);
        try std.testing.expectEqualStrings(case[2], message);
    }
}

test "an edit of the user stays as it was typed, but is written like every other value" {
    const allocator = std.testing.allocator;
    const Attributes = struct {
        name: []const u8,
        value: []const u8,

        pub fn get(self: @This(), name: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, name, self.name)) self.value else null;
        }
    };
    const field = Spec{ .tag_name = "TextField", .form_role = .control, .control_state_schema = .text, .value_attributes = &.{"value"} };
    const slider = Spec{ .tag_name = "Slider", .control_state_schema = .numeric, .value_attributes = &.{"value"}, .max_attributes = &.{"max"} };
    const color = Spec{ .tag_name = "ColorPicker", .control_state_schema = .color, .value_attributes = &.{"value"}, .default_value = "#000000" };
    const cases = [_]struct { Spec, Attributes, types.ControlState, ?types.ControlState }{
        .{ field, .{ .name = "type", .value = "email" }, .{ .text = .{ .value = " ada ", .selection_start = 5, .selection_end = 9 } }, .{ .text = .{ .value = " ada ", .selection_start = 5, .selection_end = 5 } } },
        .{ field, .{ .name = "type", .value = "number" }, .{ .text = .{ .value = "-" } }, .{ .text = .{ .value = "-" } } },
        .{ field, .{ .name = "", .value = "" }, .{ .text = .{ .value = "a\r\nb" } }, .{ .text = .{ .value = "ab" } } },
        // The range comes from the page.
        .{ slider, .{ .name = "max", .value = "5" }, .{ .numeric = .{ .value = 9, .max = 10 } }, .{ .numeric = .{ .value = 5, .max = 5 } } },
        .{ slider, .{ .name = "max", .value = "5" }, .{ .numeric = .{ .value = std.math.nan(f64) } }, null },
        .{ color, .{ .name = "", .value = "" }, .{ .color = "rgb(26 43 60)" }, .{ .color = "#1a2b3c" } },
        .{ color, .{ .name = "", .value = "" }, .{ .color = "" }, null },
        .{ color, .{ .name = "", .value = "" }, .{ .text = .{ .value = "#1a2b3c" } }, null },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} {s}={s} {f}\n", .{ case[0].tag_name, case[1].name, case[1].value, std.json.fmt(case[2], .{}) });
        const state = try normalize(allocator, &case[0], case[1], .{}, case[2], .user) orelse {
            try std.testing.expectEqual(null, case[3]);
            continue;
        };
        defer state.deinit(allocator);
        try std.testing.expect(state.eql(case[3].?));
    }
}

test "an aria- attribute without a value leaves the default of the control, and nobody hears of it (VML 3.4)" {
    const allocator = std.testing.allocator;
    var patterns = Patterns.init(allocator);
    defer patterns.deinit();
    for ([_]?[]const u8{ null, "true" }) |default_value| {
        const spec = Spec{ .tag_name = "Check", .control_state_schema = .checked, .value_attributes = &.{"aria-checked"}, .default_value = default_value };
        const attrs = vml_parser.Attributes{ .items = &.{.{ .key = "aria-checked", .value = "" }} };
        const state = try readControlState(allocator, &spec, attrs, .{});
        defer state.deinit(allocator);
        try std.testing.expectEqual(default_value != null, state.checked);
        var buffer: [MAX_WRONG_VALUES]WrongValue = undefined;
        const wrong = try findWrongValues(allocator, &spec, attrs, .{}, &patterns, &buffer);
        try std.testing.expectEqual(@as(usize, 0), wrong.len);
    }
}
