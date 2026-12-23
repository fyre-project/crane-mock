//! What a page has written into the attributes of a control and the engine cannot read (client-spec 3.4).
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const vml_parser = @import("vml_parser.zig");
pub const isColor = @import("vss_engine.zig").isCssColor;

/// How many bytes of a value or an `id` a message shows.
const MAX_SHOWN_BYTES: usize = 100;

/// Whether `text` is a day, or a day and a time, in the forms of ISO 8601 that HTML knows: `2026-12-24`, or
/// `2026-12-24T18:30:00.5+01:00`. The seconds and the time zone can be missing, and a space can stand for the `T`.
pub fn isDate(text: []const u8) bool {
    if (text.len < 10 or text[4] != '-' or text[7] != '-') return false;
    const year = readDigits(text[0..4]) orelse return false;
    const month = readDigits(text[5..7]) orelse return false;
    const day = readDigits(text[8..10]) orelse return false;
    if (month < 1 or month > 12) return false;
    if (day < 1 or day > std.time.epoch.getDaysInMonth(year, @enumFromInt(month))) return false;
    if (text.len == 10) return true;
    return std.mem.indexOfScalar(u8, "Tt ", text[10]) != null and isTime(text[11..]);
}

fn isTime(text: []const u8) bool {
    if (!isHourAndMinute(text[0..@min(text.len, 5)], ":")) return false;
    var rest = text[5..];
    if (rest.len > 0 and rest[0] == ':') {
        if (rest.len < 3 or (readDigits(rest[1..3]) orelse return false) > 59) return false;
        rest = rest[3..];
        if (rest.len > 0 and rest[0] == '.') {
            const digits = std.mem.indexOfNone(u8, rest[1..], "0123456789") orelse rest.len - 1;
            if (digits == 0) return false;
            rest = rest[1 + digits ..];
        }
    }
    if (rest.len == 0 or std.ascii.eqlIgnoreCase(rest, "Z")) return true;
    if (rest[0] != '+' and rest[0] != '-') return false;
    return isHourAndMinute(rest[1..], ":") or isHourAndMinute(rest[1..], "");
}

fn isHourAndMinute(text: []const u8, separator: []const u8) bool {
    if (text.len != 4 + separator.len or !std.mem.eql(u8, text[2 .. text.len - 2], separator)) return false;
    const hour = readDigits(text[0..2]) orelse return false;
    const minute = readDigits(text[text.len - 2 ..]) orelse return false;
    return hour <= 23 and minute <= 59;
}

fn readDigits(text: []const u8) ?u16 {
    if (std.mem.indexOfNone(u8, text, "0123456789") != null) return null;
    return std.fmt.parseInt(u16, text, 10) catch null;
}

pub const WrongValue = struct {
    attribute: types.KeyValue,
    problem: Problem,

    const Problem = enum { no_boolean, no_number, no_date, no_dates, some_dates, no_color, no_limit };
};

/// Finds the attributes that hold the value or the range of a control and cannot be read. `attrs` has a function
/// `get(name) ?[]const u8`, here and below.
pub fn findWrongValues(
    allocator: Allocator,
    spec: *const types.ElementDefinitionSpec,
    attrs: anytype,
    buffer: *[4]WrongValue,
) Allocator.Error![]const WrongValue {
    var found: std.ArrayList(WrongValue) = .initBuffer(buffer);
    if (vml_parser.firstAttribute(spec.value_attributes, attrs)) |attribute| {
        if (try problemOf(allocator, spec, attribute)) |problem| found.appendAssumeCapacity(.{ .attribute = attribute, .problem = problem });
    }
    if (spec.control_state_schema != .numeric) return found.items;
    for ([_][]const []const u8{ spec.min_attributes, spec.max_attributes, spec.step_attributes }) |names| {
        const attribute = vml_parser.firstAttribute(names, attrs) orelse continue;
        if (vml_parser.trimASCII(attribute.value).len == 0 or vml_parser.parseFiniteDecimalDouble(attribute.value) != null) continue;
        found.appendAssumeCapacity(.{ .attribute = attribute, .problem = .no_limit });
    }
    return found.items;
}

fn problemOf(
    allocator: Allocator,
    spec: *const types.ElementDefinitionSpec,
    attribute: types.KeyValue,
) Allocator.Error!?WrongValue.Problem {
    switch (spec.control_state_schema) {
        .none, .text, .selection => return null,
        .checked => {},
        // An empty one says that there is no value.
        .numeric, .date, .multi_date, .color => if (vml_parser.trimASCII(attribute.value).len == 0) return null,
    }
    const state = try vml_parser.parseValue(allocator, spec, attribute, false) orelse return switch (spec.control_state_schema) {
        .checked => .no_boolean,
        .numeric => .no_number,
        .date => .no_date,
        .multi_date => .no_dates,
        .color => .no_color,
        .none, .text, .selection => unreachable,
    };
    defer state.deinit(allocator);
    if (state != .multi_date) return null;
    const items = try vml_parser.parseStringList(allocator, attribute.value);
    defer types.freeStringSlice(allocator, items);
    return if (state.multi_date.len < items.len) .some_dates else null;
}

/// Writes the message for the console: the element, what is wrong, and what counts instead. It never shows a secret.
pub fn describe(
    allocator: Allocator,
    spec: *const types.ElementDefinitionSpec,
    attrs: anytype,
    wrong: WrongValue,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "<{s}", .{spec.tag_name});
    if (attrs.get("id")) |id| {
        const shown, const rest = shorten(id);
        try out.print(allocator, " id=\"{s}{s}\"", .{ shown, rest });
    }
    const value, const rest = if (vml_parser.hasSecretValue(spec, attrs)) .{ "•••", "" } else shorten(wrong.attribute.value);
    try out.print(allocator, ">: {s}=\"{s}{s}\" ", .{ wrong.attribute.key, value, rest });
    try out.appendSlice(allocator, switch (wrong.problem) {
        .no_boolean => "is neither true nor false, so it counts as ",
        .no_number => "is not a number, so it counts as ",
        .no_date => "is not a date, so it counts as ",
        .no_dates => "has no date, so it counts as ",
        .no_color => "is not a color, so it counts as ",
        .no_limit => "is not a number, so it is ignored",
        .some_dates => "has an item that is not a date, so only the others count",
    });
    if (wrong.problem != .no_limit and wrong.problem != .some_dates) {
        const state = try vml_parser.readControlState(allocator, spec, attrs);
        defer state.deinit(allocator);
        switch (state) {
            .checked => |is_checked| try out.print(allocator, "{}", .{is_checked}),
            .numeric => |number| try out.print(allocator, "{d}", .{number.value}),
            .date, .color => |text| try out.appendSlice(allocator, if (text.len > 0) text else "empty"),
            .multi_date => |items| {
                if (items.len == 0) try out.appendSlice(allocator, "empty");
                for (items, 0..) |item, i| try out.print(allocator, "{s}{s}", .{ if (i > 0) ", " else "", item });
            },
            .none, .text, .selection => unreachable,
        }
    }
    try out.append(allocator, '.');
    return out.toOwnedSlice(allocator);
}

/// Cuts a long text between two characters. The second part stands for what is missing.
fn shorten(text: []const u8) struct { []const u8, []const u8 } {
    if (text.len <= MAX_SHOWN_BYTES) return .{ text, "" };
    var end = MAX_SHOWN_BYTES;
    while (text[end] & 0xC0 == 0x80) end -= 1;
    return .{ text[0..end], "…" };
}

test "a date is a day, with or without a time" {
    const dates = [_][]const u8{
        "2026-12-24",
        "2024-02-29",
        "2000-02-29",
        "2026-12-24T18:30:00Z",
        "2026-12-24t18:30:00z",
        "2026-12-24 18:30:00",
        "2026-12-24T18:30",
        "2026-12-24T18:30:00.123456Z",
        "2026-12-24T18:30:00+01:00",
        "2026-12-24T18:30-0330",
        "2026-12-24T23:59:59.9",
    };
    for (dates) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expect(isDate(text));
    }
    const others = [_][]const u8{
        "",
        "tomorrow",
        "24.12.2026",
        "12/24/2026",
        "2026-12",
        "20261224",
        "2026-13-01",
        "2026-00-01",
        "2026-04-31",
        "2026-12-00",
        "2026-02-29",
        "1900-02-29",
        "2026-12-2",
        "+026-12-24",
        "2026-12-24T",
        "2026-12-24T18",
        "2026-12-24T18:3",
        "2026-12-24T24:00",
        "2026-12-24T18:60",
        "2026-12-24T18:30:60",
        "2026-12-24T18:30:0",
        "2026-12-24T18:30:00.",
        "2026-12-24T18:30:00Zulu",
        "2026-12-24T18:30:00+1",
        "2026-12-24T18:30:00+24:00",
        "2026-12-24T18:30:00+01:0",
        "2026-12-24T18:30:+1",
        "2026-12-24X18:30",
        "2026-12-24Z",
        "18:30",
        "1766534400",
    };
    for (others) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expect(!isDate(text));
    }
}
