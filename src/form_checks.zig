//! What the elements of a form are, which values are wrong, and what to say about them (client-spec 4.5; HTML, sections
//! 4.10.5.3 and 4.10.20).
//! `attrs` has a function `get(name) ?[]const u8` everywhere here.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const vml_parser = @import("vml_parser.zig");
const vss_parser = @import("vss_parser.zig");
const control_values = @import("control_values.zig");
const addresses = @import("addresses.zig");
const numbers = @import("numbers.zig");
const Decimal = numbers.Decimal;
const Patterns = @import("pattern.zig").Patterns;
const ElementRegistry = @import("vml_custom_elements.zig").DialectCustomElementRegistry;
const TextKind = control_values.TextKind;

/// What an element is for the algorithms of HTML
pub const Kind = enum {
    form,
    submit,
    reset,
    /// A button that only sends `click`
    button,
    text,
    checkbox,
    range,
    /// A selection, or several days
    select,
    date,
    color,
    file,
    /// A value of the control's own, written as JSON
    json,

    /// Null if it has nothing to do with forms. `arena` is only for reading a `style` attribute.
    pub fn of(arena: Allocator, elements: ?*const ElementRegistry, spec: ?*const types.ElementDefinitionSpec, attrs: anytype) Allocator.Error!?Kind {
        switch (if (spec) |known| known.formRoleOf(attrs) else .none) {
            .form => return .form,
            .control => return switch (spec.?.control_state_schema) {
                .none => null,
                .text => .text,
                .checked => .checkbox,
                .numeric => .range,
                .selection, .multi_date => .select,
                .date => .date,
                .color => .color,
                .files => .file,
                .json => .json,
            },
            .button => {
                const written = attrs.get("type") orelse "";
                if (std.ascii.eqlIgnoreCase(written, "submit")) return .submit;
                if (std.ascii.eqlIgnoreCase(written, "reset")) return .reset;
                return if (try isFileField(arena, elements, attrs)) .file else .button;
            },
            .none => return if (try isFileField(arena, elements, attrs)) .file else null,
        }
    }

    /// Whether the user can choose files for this element with a modifier in its `style` attribute.
    fn isFileField(arena: Allocator, elements: ?*const ElementRegistry, attrs: anytype) Allocator.Error!bool {
        const modifiers = if (elements) |known| known.manifest.file_modifiers else return false;
        const style = attrs.get("style") orelse return false;
        const name = attrs.get("name") orelse return false;
        if (modifiers.len == 0 or name.len == 0) return false;
        const parsed = try vss_parser.parseInlineStyle(arena, style);
        return for (parsed.statements) |statement| {
            if (statement != .modifier) continue;
            if (types.containsString(modifiers, vss_parser.readModifierName(statement.modifier) orelse continue)) break true;
        } else false;
    }
};

/// Named as in `ValidityState`. If a control has several, the first one counts.
pub const Mistake = enum {
    customError,
    badInput,
    valueMissing,
    typeMismatch,
    patternMismatch,
    tooLong,
    tooShort,
    rangeUnderflow,
    rangeOverflow,
    stepMismatch,
};

/// A control as the page and the user have left it
pub const Control = struct {
    kind: Kind,
    spec: ?*const types.ElementDefinitionSpec,
    state: types.ControlState,
    /// Also if an element around it is disabled
    is_disabled: bool,
    /// The user has typed the text, and not the page or a script. Only then its length counts.
    is_typed: bool = false,
    has_files: bool = false,
    custom_error: []const u8 = "",
};

pub const Result = struct {
    mistakes: std.EnumSet(Mistake) = .initEmpty(),
    /// The text as a script gets it
    value: []const u8 = "",
    /// The pattern takes too many steps, so it does not count.
    is_pattern_too_slow: bool = false,

    pub fn first(self: *const Result) ?Mistake {
        var iterator = self.mistakes.iterator();
        return iterator.next();
    }
};

/// Whether a control takes part in the checks at all. The user could not correct any other one.
pub fn isChecked(control: Control, attrs: anytype) bool {
    if (control.is_disabled or vml_parser.readBool("hidden", attrs.get("hidden"))) return false;
    return switch (control.kind) {
        .form, .reset, .button => false,
        // In HTML, these are a `<button>` and a `<select>`, which have no `readonly`.
        .submit, .select => true,
        .text, .checkbox, .range, .date, .color, .file, .json => !isReadOnly(control, attrs),
    };
}

/// HTML says this about every `<input>`, also where the user can still change the value.
fn isReadOnly(control: Control, attrs: anytype) bool {
    // With a modifier for files, an element is no control for the manifest.
    return vml_parser.hasState(control.spec, attrs, .read_only) or
        (control.kind == .file and vml_parser.readBool("readonly", attrs.get("readonly")));
}

/// Whether the user can change a text or a date, apart from `disabled` (`:read-write`). HTML has `readonly` only for these.
pub fn isEditable(kind: ?Kind, spec: ?*const types.ElementDefinitionSpec, attrs: anytype) bool {
    if (kind != .text and kind != .date) return false;
    return !vml_parser.readBool("hidden", attrs.get("hidden")) and !vml_parser.hasState(spec, attrs, .read_only);
}

/// Whether a value is in its range (`:in-range`). Null if it has none, or if nobody checks the control.
pub fn isInRange(control: Control, attrs: anytype) ?bool {
    if (!isChecked(control, attrs)) return null;
    switch (control.state) {
        .text => |text| {
            if (TextKind.of(control.spec.?, attrs) != .number) return null;
            const min, const max = .{ readLimit(attrs, "min"), readLimit(attrs, "max") };
            if (min == null and max == null) return null;
            const number = numbers.read(text.value) orelse return true;
            return number >= min orelse number and number <= max orelse number;
        },
        // The engine never lets these out of their range.
        .numeric => |number| return if (number.min != null or number.max != null) true else null,
        .date => return if (control_values.hasDateRange(control.spec.?, attrs)) true else null,
        .none, .checked, .selection, .multi_date, .color, .files, .json => return null,
    }
}

/// Whether the control can be empty, so that `required` means something for it (VML 6.5).
pub fn canBeRequired(kind: Kind, spec: ?*const types.ElementDefinitionSpec) bool {
    return switch (kind) {
        .text, .checkbox, .select, .file, .json => true,
        // With a default, there is always a date or a color.
        .date, .color => if (spec) |known| known.default_value == null else false,
        // A number is never empty.
        .form, .submit, .reset, .button, .range => false,
    };
}

pub fn isRequired(kind: Kind, spec: ?*const types.ElementDefinitionSpec, attrs: anytype) bool {
    // With a modifier for files, an element is no control for the manifest.
    if (kind == .file and vml_parser.readBool("required", attrs.get("required"))) return true;
    return canBeRequired(kind, spec) and vml_parser.hasState(spec, attrs, .required);
}

/// Finds everything that is wrong with a control, also if it is not `isChecked`. The result belongs to `arena`.
pub fn check(arena: Allocator, control: Control, attrs: anytype, patterns: *Patterns) Allocator.Error!Result {
    var result = Result{};
    if (control.custom_error.len > 0) result.mistakes.insert(.customError);
    // As with `type="hidden"` in HTML
    if (vml_parser.readBool("hidden", attrs.get("hidden"))) return result;
    if (control.kind == .text and control.state == .text) {
        try checkText(arena, control, attrs, patterns, &result);
    } else if (isRequired(control.kind, control.spec, attrs)) {
        const is_missing = switch (control.state) {
            .checked => |is_checked| !is_checked,
            // One empty value stands for "Please choose".
            .selection => |values| values.len == 0 or (values.len == 1 and values[0].len == 0),
            .multi_date => |days| days.len == 0,
            .date, .color, .json => |text| text.len == 0,
            else => control.kind == .file and !control.has_files,
        };
        if (is_missing) result.mistakes.insert(.valueMissing);
    }
    return result;
}

fn checkText(arena: Allocator, control: Control, attrs: anytype, patterns: *Patterns, result: *Result) Allocator.Error!void {
    const kind = TextKind.of(control.spec.?, attrs);
    const is_multiple = vml_parser.hasState(control.spec, attrs, .multiple);
    const text = control.state.text.value;
    const value = try kind.valueOf(arena, text, is_multiple);
    result.value = value;
    if (kind == .number and value.len == 0 and text.len > 0) result.mistakes.insert(.badInput);
    if (value.len == 0) {
        // A text that nobody can change is never missing.
        const is_locked = control.is_disabled or isReadOnly(control, attrs);
        if (!is_locked and isRequired(.text, control.spec, attrs)) result.mistakes.insert(.valueMissing);
        return;
    }

    if (kind == .number) return checkNumber(attrs, control.spec.?, value, result);
    const is_right = switch (kind) {
        .email => if (is_multiple) areEmailAddresses(value) else isEmailAddress(value),
        .url => try addresses.resolve(arena, value, "") != null,
        else => true,
    };
    if (!is_right) result.mistakes.insert(.typeMismatch);
    if (control.is_typed) {
        const length = control_values.utf16Length(value);
        if (readLength(attrs.get("maxlength"))) |most| if (length > most) result.mistakes.insert(.tooLong);
        if (readLength(attrs.get("minlength"))) |least| if (length < least) result.mistakes.insert(.tooShort);
    }
    if (!kind.takesPattern()) return;
    const pattern = attrs.get("pattern") orelse return;
    var addresses_or_text = std.mem.splitScalar(u8, value, if (kind == .email and is_multiple) ',' else 0);
    while (addresses_or_text.next()) |part| {
        const fits = patterns.fits(pattern, part) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManySteps => {
                result.is_pattern_too_slow = true;
                return;
            },
        };
        if (!fits) return result.mistakes.insert(.patternMismatch);
    }
}

fn checkNumber(attrs: anytype, spec: *const types.ElementDefinitionSpec, value: []const u8, result: *Result) void {
    const number = numbers.read(value).?;
    if (readLimit(attrs, "min")) |min| if (number < min) result.mistakes.insert(.rangeUnderflow);
    if (readLimit(attrs, "max")) |max| if (number > max) result.mistakes.insert(.rangeOverflow);
    const steps = stepsAround(attrs, spec, value) orelse return;
    if (!std.meta.eql(steps[0], steps[1])) result.mistakes.insert(.stepMismatch);
}

fn readLimit(attrs: anytype, name: []const u8) ?f64 {
    return numbers.read(attrs.get(name) orelse return null);
}

/// The right numbers below and above a text with `type="number"`. Null if every number is right.
fn stepsAround(attrs: anytype, spec: *const types.ElementDefinitionSpec, value: []const u8) ?[2]Decimal {
    const one = Decimal{ .digits = 1, .scale = 0 };
    const written = attrs.get("step") orelse "";
    if (std.ascii.eqlIgnoreCase(written, "any")) return null;
    const step = if (Decimal.read(written)) |step| (if (step.digits > 0) step else one) else one;
    const default = if (vml_parser.firstAttribute(spec.valueNames(), attrs)) |attribute| Decimal.read(attribute.value) else null;
    const base = Decimal.read(attrs.get("min") orelse "") orelse default orelse Decimal{ .digits = 0, .scale = 0 };
    return (Decimal.read(value) orelse return null).neighbors(base, step);
}

/// The rules for parsing non-negative integers. A wrong length counts as missing.
fn readLength(text: ?[]const u8) ?usize {
    const trimmed = std.mem.trimStart(u8, text orelse return null, " \t\n\r\x0c");
    const unsigned = if (std.mem.startsWith(u8, trimmed, "+")) trimmed[1..] else trimmed;
    const digits = unsigned[0 .. std.mem.indexOfNone(u8, unsigned, "0123456789") orelse unsigned.len];
    if (digits.len == 0) return if (std.mem.startsWith(u8, trimmed, "-0")) 0 else null;
    return std.fmt.parseInt(usize, digits, 10) catch std.math.maxInt(usize);
}

fn areEmailAddresses(text: []const u8) bool {
    var items = std.mem.splitScalar(u8, text, ',');
    while (items.next()) |item| if (!isEmailAddress(item)) return false;
    return true;
}

/// A valid email address of HTML. That is a bit less than what mail servers know.
fn isEmailAddress(text: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, text, '@') orelse return false;
    if (at == 0) return false;
    for (text[0..at]) |sign| {
        if (!std.ascii.isAlphanumeric(sign) and std.mem.indexOfScalar(u8, ".!#$%&'*+/=?^_`{|}~-", sign) == null) return false;
    }
    var labels = std.mem.splitScalar(u8, text[at + 1 ..], '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |sign| if (!std.ascii.isAlphanumeric(sign) and sign != '-') return false;
    }
    return true;
}

// ============================================================================
// Texts
// ============================================================================

/// What to say about the first mistake, in the language of the user. `texts` come from the client, and `locale` says how
/// numbers are written.
pub fn describe(
    arena: Allocator,
    control: Control,
    attrs: anytype,
    result: *const Result,
    texts: []const types.KeyValue,
    locale: []const u8,
) Allocator.Error![]const u8 {
    const mistake = result.first() orelse return "";
    const title = attrs.get("title") orelse "";
    const key: []const u8 = switch (mistake) {
        .customError => return control.custom_error,
        .valueMissing => switch (control.kind) {
            .checkbox => "valueMissing.checked",
            .select => "valueMissing.selection",
            .file => "valueMissing.files",
            else => "valueMissing",
        },
        .typeMismatch => if (TextKind.of(control.spec.?, attrs) == .email) "typeMismatch.email" else "typeMismatch.url",
        .patternMismatch => if (title.len > 0) "patternMismatch.title" else "patternMismatch",
        else => @tagName(mistake),
    };
    // The client has to give all of them. This one shows what it has forgotten.
    const text = for (texts) |entry| {
        if (std.mem.eql(u8, entry.key, key)) break entry.value;
    } else key;

    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.indexOfScalar(u8, rest, '{')) |start| {
        const end = std.mem.indexOfScalarPos(u8, rest, start, '}') orelse break;
        try out.appendSlice(arena, rest[0..start]);
        const name = rest[start + 1 .. end];
        const value: ?f64 = if (std.mem.eql(u8, name, "min") or std.mem.eql(u8, name, "max"))
            readLimit(attrs, name)
        else if (std.mem.eql(u8, name, "minlength") or std.mem.eql(u8, name, "maxlength"))
            if (readLength(attrs.get(name))) |length| @floatFromInt(length) else null
        else if (std.mem.eql(u8, name, "length"))
            @floatFromInt(control_values.utf16Length(result.value))
        else if (std.mem.eql(u8, name, "nearest"))
            nearestStep(attrs, control.spec.?, result.value)
        else
            null;
        if (value) |number| {
            try numbers.writeForPeople(&out, arena, number, locale);
        } else if (std.mem.eql(u8, name, "title")) {
            try out.appendSlice(arena, title);
        } else {
            // It is no name, so it stays.
            try out.appendSlice(arena, rest[start .. end + 1]);
        }
        rest = rest[end + 1 ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

/// Between two numbers that are equally near, the higher one counts, as in HTML.
fn nearestStep(attrs: anytype, spec: *const types.ElementDefinitionSpec, value: []const u8) ?f64 {
    const number = numbers.read(value) orelse return null;
    const steps = stepsAround(attrs, spec, value) orelse return null;
    const below, const above = .{ steps[0].toFloat(), steps[1].toFloat() };
    if (readLimit(attrs, "max")) |max| if (above > max) return below;
    if (readLimit(attrs, "min")) |min| if (below < min) return above;
    return if (number - below < above - number) below else above;
}

// ============================================================================
// Tests
// ============================================================================

const TestAttributes = struct {
    items: []const types.KeyValue,

    pub fn get(self: TestAttributes, name: []const u8) ?[]const u8 {
        for (self.items) |item| if (std.mem.eql(u8, item.key, name)) return item.value;
        return null;
    }
};

test "each mistake has its text, with the numbers of the page" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vml_custom_elements = @import("vml_custom_elements.zig");
    var elements = try vml_custom_elements.DialectCustomElementRegistry.fromManifest(arena, &vml_custom_elements.test_manifest);
    const texts = [_]types.KeyValue{
        .{ .key = "badInput", .value = "No number" },
        .{ .key = "valueMissing", .value = "Empty" },
        .{ .key = "valueMissing.checked", .value = "Off" },
        .{ .key = "valueMissing.selection", .value = "Nothing" },
        .{ .key = "typeMismatch.email", .value = "No email" },
        .{ .key = "typeMismatch.url", .value = "No address" },
        .{ .key = "patternMismatch.title", .value = "Wrong: {title}" },
        .{ .key = "tooLong", .value = "{length} of {maxlength}" },
        .{ .key = "tooShort", .value = "{length} {of} {minlength" },
        .{ .key = "rangeUnderflow", .value = ">= {min}" },
        .{ .key = "rangeOverflow", .value = "<= {max}" },
        .{ .key = "stepMismatch", .value = "Nearest: {nearest}" },
    };
    // The attributes, what the user has typed instead of them, and the message
    const cases = [_]struct { []const u8, ?[]const u8, []const u8 }{
        .{ "<TextField required=\"\"/>", null, "Empty" },
        .{ "<TextField required=\"\" value=\" \"/>", null, "" },
        .{ "<TextField value=\"a\"/>", null, "" },
        .{ "<TextEditor required=\"\"/>", null, "Empty" },
        .{ "<SecureField required=\"\"/>", null, "Empty" },
        .{ "<Toggle required=\"\"/>", null, "Off" },
        .{ "<Toggle required=\"\" isOn=\"true\"/>", null, "" },
        .{ "<Picker required=\"\"/>", null, "Nothing" },
        .{ "<Picker required=\"\" selection='[\"\"]'/>", null, "Nothing" },
        .{ "<Picker required=\"\" selection='[\"\", \"\"]' multiple=\"\"/>", null, "" },
        .{ "<Picker required=\"\" selection=\"a\"/>", null, "" },
        .{ "<MultiDatePicker required=\"\"/>", null, "Nothing" },
        .{ "<Slider required=\"\"/>", null, "" },
        .{ "<DatePicker required=\"\"/>", null, "" },
        .{ "<TextField type=\"number\" required=\"\"/>", "-", "No number" },
        .{ "<TextField type=\"number\" value=\"many\"/>", null, "" },
        .{ "<TextField type=\"number\" value=\"1\" min=\"1000.5\"/>", null, ">= 1.000,5" },
        .{ "<TextField type=\"number\" value=\"3\" max=\"2\" step=\"any\"/>", null, "<= 2" },
        .{ "<TextField type=\"number\" value=\"3\" min=\"4\" max=\"2\" step=\"any\"/>", null, ">= 4" },
        .{ "<TextField type=\"number\" min=\"1\" step=\"2\"/>", "4", "Nearest: 5" },
        .{ "<TextField type=\"number\" min=\"1\" max=\"4\" step=\"2\"/>", "4", "Nearest: 3" },
        .{ "<TextField type=\"number\" min=\"0\" step=\"0.1\"/>", "0.32", "Nearest: 0,3" },
        .{ "<TextField type=\"number\" min=\"0\" step=\"0.1\"/>", "0.3", "" },
        // Without `min`, the steps start at the value that the page has written.
        .{ "<TextField type=\"number\" value=\"1.5\"/>", "2.5", "" },
        .{ "<TextField type=\"number\" step=\"-2\"/>", "1.5", "Nearest: 2" },
        .{ "<TextField type=\"email\" value=\"a\"/>", null, "No email" },
        .{ "<TextField type=\"email\" value=\"a@b,c\" multiple=\"\"/>", null, "No email" },
        .{ "<TextField type=\"email\" value=\"a@b, c@d\" multiple=\"\"/>", null, "" },
        .{ "<TextField type=\"email\" value=\"a@münchen.example\"/>", null, "" },
        .{ "<TextField type=\"url\" value=\"b.example\"/>", null, "No address" },
        .{ "<TextField type=\"url\" value=\"mailto:a\"/>", null, "" },
        // A text that the client has not given
        .{ "<TextField value=\"a\" pattern=\"b\"/>", null, "patternMismatch" },
        .{ "<TextField value=\"a\" pattern=\"b\" title=\"one b\"/>", null, "Wrong: one b" },
        .{ "<TextField value=\"\" pattern=\"b\"/>", null, "" },
        .{ "<TextField value=\"a\" pattern=\"(\"/>", null, "" },
        .{ "<TextEditor value=\"a\" pattern=\"b\"/>", null, "" },
        .{ "<TextField type=\"number\" value=\"1\" pattern=\"b\"/>", null, "" },
        .{ "<TextField type=\"email\" multiple=\"\" value=\"a@b,c@d\" pattern=\".@b\"/>", null, "patternMismatch" },
        // Only the length of what the user has typed counts.
        .{ "<TextField value=\"abc\" maxlength=\"2\"/>", null, "" },
        .{ "<TextField maxlength=\" 2x\"/>", "abc", "3 of 2" },
        .{ "<TextField minlength=\"3\"/>", "\u{1F600}", "2 {of} {minlength" },
        .{ "<TextField minlength=\"3\"/>", "", "" },
        .{ "<TextEditor minlength=\"4\"/>", "a\r\nb", "3 {of} {minlength" },
        .{ "<TextField maxlength=\"-1\" minlength=\"x\"/>", "abc", "" },
        .{ "<TextField maxlength=\"99999999999999999999\"/>", "abc", "" },
        // Several mistakes
        .{ "<TextField type=\"email\" minlength=\"9\" pattern=\"b\"/>", "a", "No email" },
    };
    var patterns = Patterns.init(std.testing.allocator);
    defer patterns.deinit();
    for (cases) |case| {
        errdefer std.debug.print("{s} {?s}\n", .{ case[0], case[1] });
        var next_id: types.NodeID = 1;
        const doc = try vml_parser.parseRaw(arena, case[0], &elements, &next_id);
        const node = &doc.children[0];
        const attrs = TestAttributes{ .items = node.attributes };
        const spec = elements.lookup(node.tag_name).?;
        const kind: Kind = switch (spec.control_state_schema) {
            .text => .text,
            .checked => .checkbox,
            .selection, .multi_date => .select,
            .numeric => .range,
            .date => .date,
            else => unreachable,
        };
        const control = Control{
            .kind = kind,
            .spec = spec,
            .state = if (case[1]) |text| .{ .text = .{ .value = text } } else node.control_state,
            .is_disabled = false,
            .is_typed = case[1] != null,
        };
        const result = try check(arena, control, attrs, &patterns);
        try std.testing.expectEqualStrings(case[2], try describe(arena, control, attrs, &result, &texts, "de"));
    }
}

test "a control has its mistakes whether somebody checks it or not" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var patterns = Patterns.init(allocator);
    defer patterns.deinit();
    const field = types.ElementDefinitionSpec{ .tag_name = "TextField", .form_role = .control, .control_state_schema = .text };
    const toggle = types.ElementDefinitionSpec{ .tag_name = "Toggle", .form_role = .control, .control_state_schema = .checked };
    const required = types.KeyValue{ .key = "required", .value = "true" };
    const email = types.KeyValue{ .key = "type", .value = "email" };
    const read_only = types.KeyValue{ .key = "readonly", .value = "true" };
    const hidden = types.KeyValue{ .key = "hidden", .value = "true" };
    const empty, const ada, const off = .{ types.ControlState{ .text = .{ .value = "" } }, types.ControlState{ .text = .{ .value = "ada" } }, types.ControlState{ .checked = false } };
    for ([_]struct { Kind, types.ControlState, []const types.KeyValue, bool, []const Mistake }{
        .{ .text, ada, &.{ required, email }, false, &.{.typeMismatch} },
        .{ .text, ada, &.{ required, email }, true, &.{.typeMismatch} },
        .{ .text, ada, &.{ email, read_only }, false, &.{.typeMismatch} },
        .{ .text, ada, &.{ email, hidden }, false, &.{} },
        // Only a text that somebody can change can be missing.
        .{ .text, empty, &.{required}, false, &.{.valueMissing} },
        .{ .text, empty, &.{required}, true, &.{} },
        .{ .text, empty, &.{ required, read_only }, false, &.{} },
        .{ .text, empty, &.{ required, hidden }, false, &.{} },
        .{ .checkbox, off, &.{required}, true, &.{.valueMissing} },
        .{ .checkbox, off, &.{ required, read_only }, false, &.{.valueMissing} },
        .{ .file, .none, &.{required}, true, &.{.valueMissing} },
        .{ .submit, .none, &.{required}, false, &.{} },
        .{ .button, .none, &.{required}, true, &.{} },
    }, 1..) |case, number| {
        errdefer std.debug.print("in case {d}\n", .{number});
        var control = Control{ .kind = case[0], .spec = if (case[0] == .text) &field else if (case[0] == .checkbox) &toggle else null, .state = case[1], .is_disabled = case[3] };
        const attrs = TestAttributes{ .items = case[2] };
        var expected = std.EnumSet(Mistake).initMany(case[4]);
        try std.testing.expect(expected.eql((try check(arena.allocator(), control, attrs, &patterns)).mistakes));
        // What the page itself says always counts.
        control.custom_error = "Taken";
        expected.insert(.customError);
        try std.testing.expect(expected.eql((try check(arena.allocator(), control, attrs, &patterns)).mistakes));
    }
}

test "what the user cannot correct is not checked" {
    const allocator = std.testing.allocator;
    const field = types.ElementDefinitionSpec{ .tag_name = "TextField", .form_role = .control, .control_state_schema = .text };
    const text = types.ControlState{ .text = .{ .value = "" } };
    const cases = [_]struct { Kind, []const types.KeyValue, bool, bool }{
        .{ .text, &.{}, false, true },
        .{ .text, &.{}, true, false },
        .{ .text, &.{.{ .key = "readonly", .value = "true" }}, false, false },
        .{ .text, &.{.{ .key = "hidden", .value = "true" }}, false, false },
        .{ .text, &.{.{ .key = "hidden", .value = "false" }}, false, true },
        .{ .checkbox, &.{}, false, true },
        .{ .checkbox, &.{.{ .key = "readonly", .value = "true" }}, false, false },
        .{ .range, &.{.{ .key = "readonly", .value = "true" }}, false, false },
        .{ .color, &.{.{ .key = "readonly", .value = "true" }}, false, false },
        .{ .file, &.{.{ .key = "readonly", .value = "true" }}, false, false },
        .{ .select, &.{.{ .key = "readonly", .value = "true" }}, false, true },
        .{ .submit, &.{.{ .key = "readonly", .value = "true" }}, false, true },
        .{ .submit, &.{}, false, true },
        .{ .button, &.{}, false, false },
        .{ .file, &.{}, false, true },
    };
    for (cases) |case| {
        const control = Control{ .kind = case[0], .spec = &field, .state = text, .is_disabled = case[2] };
        try std.testing.expectEqual(case[3], isChecked(control, TestAttributes{ .items = case[1] }));
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var patterns = Patterns.init(allocator);
    defer patterns.deinit();
    const custom = Control{ .kind = .text, .spec = &field, .state = text, .is_disabled = false, .custom_error = "Taken" };
    const required = TestAttributes{ .items = &.{.{ .key = "required", .value = "" }} };
    const result = try check(arena.allocator(), custom, required, &patterns);
    try std.testing.expect(result.mistakes.contains(.customError) and result.mistakes.contains(.valueMissing));
    try std.testing.expectEqualStrings("Taken", try describe(arena.allocator(), custom, required, &result, &.{}, ""));
    const file = Control{ .kind = .file, .spec = null, .state = .none, .is_disabled = false };
    try std.testing.expectEqual(.valueMissing, (try check(arena.allocator(), file, required, &patterns)).first());

    // A pattern that takes too long counts as missing, and all of them share their time.
    const slow = TestAttributes{ .items = &.{.{ .key = "pattern", .value = "((?=.*b)a|a)*" }} };
    const long = Control{ .kind = .text, .spec = &field, .state = .{ .text = .{ .value = "a" ** 5000 ++ "!" } }, .is_disabled = false };
    for (0..25) |_| {
        const outcome = try check(arena.allocator(), long, slow, &patterns);
        try std.testing.expect(outcome.is_pattern_too_slow and outcome.first() == null);
    }
    try std.testing.expectEqual(0, patterns.steps);
}
