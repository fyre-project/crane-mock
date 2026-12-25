//! Which words are allowed in the `autocomplete` of a control (HTML, section 4.10.19.7.2).
const std = @import("std");

/// Whether a control says `off`. Null if it says nothing, or something that is not valid. Then its form decides.
pub fn isOff(text: []const u8) ?bool {
    var words = std.mem.tokenizeAny(u8, text, " \t\n\r\x0c");
    var word = words.next() orelse return null;
    if (isOneOf(&.{ "off", "on", "webauthn" }, word)) return if (words.peek() == null) isOneOf(&.{"off"}, word) else null;
    if (std.ascii.startsWithIgnoreCase(word, "section-")) word = words.next() orelse return null;
    if (isOneOf(&.{ "shipping", "billing" }, word)) word = words.next() orelse return null;
    const is_contact = isOneOf(&.{ "home", "work", "mobile", "fax", "pager" }, word);
    if (is_contact) word = words.next() orelse return null;
    if (!isOneOf(&contact_fields, word) and (is_contact or !isOneOf(&fields, word))) return null;
    const last = words.next() orelse return false;
    return if (isOneOf(&.{"webauthn"}, last) and words.next() == null) false else null;
}

fn isOneOf(known: []const []const u8, word: []const u8) bool {
    return for (known) |name| {
        if (std.ascii.eqlIgnoreCase(name, word)) break true;
    } else false;
}

const fields = [_][]const u8{
    "name",           "honorific-prefix",   "given-name",         "additional-name", "family-name",          "honorific-suffix",
    "nickname",       "organization-title", "username",           "new-password",    "current-password",     "one-time-code",
    "organization",   "street-address",     "address-line1",      "address-line2",   "address-line3",        "address-level4",
    "address-level3", "address-level2",     "address-level1",     "country",         "country-name",         "postal-code",
    "cc-name",        "cc-given-name",      "cc-additional-name", "cc-family-name",  "cc-number",            "cc-exp",
    "cc-exp-month",   "cc-exp-year",        "cc-csc",             "cc-type",         "transaction-currency", "transaction-amount",
    "language",       "bday",               "bday-day",           "bday-month",      "bday-year",            "sex",
    "url",            "photo",
};
/// Only these can say whether they are for example at home.
const contact_fields = [_][]const u8{
    "tel",   "tel-country-code", "tel-national", "tel-area-code", "tel-local", "tel-local-prefix", "tel-local-suffix", "tel-extension",
    "email", "impp",
};

test "which words an autocomplete can have, and in which order" {
    for ([_]struct { []const u8, ?bool }{
        .{ "off", true },
        .{ " OFF\n", true },
        .{ "on", false },
        .{ "name", false },
        .{ "Street-Address", false },
        .{ "tel", false },
        .{ "home tel", false },
        .{ "shipping name", false },
        .{ "Section-gift billing\tFAX\x0ctel-local webauthn", false },
        .{ "section- photo", false },
        .{ "webauthn", false },
        .{ "new-password webauthn", false },
        // As if there were none
        .{ "", null },
        .{ " \r\n", null },
        .{ "nope", null },
        .{ "false", null },
        .{ "off off", null },
        .{ "on name", null },
        .{ "section-a off", null },
        .{ "off webauthn", null },
        .{ "webauthn name", null },
        .{ "webauthn webauthn", null },
        .{ "name name", null },
        .{ "name webauthn webauthn", null },
        .{ "home name", null },
        .{ "tel home", null },
        .{ "home shipping tel", null },
        .{ "shipping billing name", null },
        .{ "shipping section-a name", null },
        .{ "section-a section-b name", null },
        .{ "section-a", null },
        .{ "section-a webauthn", null },
        .{ "shipping", null },
        .{ "home", null },
        .{ "name,tel", null },
        .{ "name\u{A0}", null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqual(case[1], isOff(case[0]));
    }
}
