const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");

/// Result of parsing an RFC 9110 `Accept` header, including the selected media range's quality weight.
pub const ParsedAccept = struct {
    profile: types.ClientProfile,
    quality: f64,

    pub fn deinit(self: *ParsedAccept, allocator: Allocator) void {
        self.profile.deinit(allocator);
    }
};

/// RFC 9110 §5.6.2 `tchar` byte check.
pub fn isRFC9110TokenByte(byte: u8) bool {
    return switch (byte) {
        '0'...'9',
        'A'...'Z',
        'a'...'z',
        '!',
        '#',
        '$',
        '%',
        '&',
        '\'',
        '*',
        '+',
        '-',
        '.',
        '^',
        '_',
        '`',
        '|',
        '~',
        => true,
        else => false,
    };
}

fn isForbiddenHeaderByte(byte: u8) bool {
    return byte == '\r' or byte == '\n' or byte == 0;
}

fn isValidParamKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |b| {
        if (isForbiddenHeaderByte(b) or !isRFC9110TokenByte(b)) return false;
    }
    return true;
}

/// Appends an RFC 9110 parameter value as a `token` when safe, or a `quoted-string`
/// with `\` and `"` backslash-escaped otherwise. Strips `\r`, `\n`, and NUL bytes to
/// prevent HTTP header / CRLF injection.
pub fn appendRFC9110ParamValue(out: *std.ArrayList(u8), allocator: Allocator, value: []const u8) Allocator.Error!void {
    var clean_len: usize = 0;
    var is_safe_token = true;
    for (value) |b| {
        if (isForbiddenHeaderByte(b)) continue;
        clean_len += 1;
        if (!isRFC9110TokenByte(b)) is_safe_token = false;
    }
    if (clean_len == 0) is_safe_token = false;

    if (is_safe_token) {
        for (value) |b| {
            if (isForbiddenHeaderByte(b)) continue;
            try out.append(allocator, b);
        }
        return;
    }

    try out.append(allocator, '"');
    for (value) |b| {
        if (isForbiddenHeaderByte(b)) continue;
        if (b == '\\' or b == '"') {
            try out.append(allocator, '\\');
        }
        try out.append(allocator, b);
    }
    try out.append(allocator, '"');
}

/// Formats a `ClientProfile` into a canonical RFC 9110 `Accept` header value:
/// ALWAYS emits canonical `text/<dialect>+vml; k1=v1; k2="v2"` (even if a legacy
/// `application/<dialect>+vml` media type was parsed in), strips `\r`/`\n`/NUL,
/// and rejects invalid parameter keys.
pub fn formatAcceptHeader(allocator: Allocator, profile: *const types.ClientProfile) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    // Derive canonical dialect token (rejecting CRLF / NUL / invalid token chars).
    const raw_dialect: []const u8 = blk: {
        if (profile.dialect.len > 0) break :blk profile.dialect;
        if (matchVMLMediaType(trimASCIIWhitespace(profile.media_type))) |m| break :blk m.dialect;
        break :blk "swiftui";
    };

    try out.appendSlice(allocator, "text/");
    var wrote_dialect = false;
    for (raw_dialect) |b| {
        if (isForbiddenHeaderByte(b)) continue;
        if (!isRFC9110TokenByte(b) or b == '+') continue;
        try out.append(allocator, std.ascii.toLower(b));
        wrote_dialect = true;
    }
    if (!wrote_dialect) {
        try out.appendSlice(allocator, "swiftui");
    }
    try out.appendSlice(allocator, "+vml");

    for (profile.params) |kv| {
        if (!isValidParamKey(kv.key)) continue;
        try out.appendSlice(allocator, "; ");
        try out.appendSlice(allocator, kv.key);
        try out.append(allocator, '=');
        try appendRFC9110ParamValue(&out, allocator, kv.value);
    }

    return out.toOwnedSlice(allocator);
}

/// Parses an RFC 9110 `Accept` header string, selecting the highest-priority VML media range
/// (`text/<dialect>+vml` or legacy alias `application/<dialect>+vml`).
///
/// - Multiple comma-separated media ranges are supported.
/// - Quality weights `q=0.0..1.0` determine priority (highest non-zero `q` wins; `q=0` ignored).
/// - On equal `q`, primary `text/<d>+vml` takes precedence over legacy `application/<d>+vml`.
/// - Parameter names are lowercased (case-insensitive per RFC 9110).
/// - Quoted parameter values support backslash escapes and may contain commas/semicolons.
/// - If `dialect_filter` is non-empty, only media ranges matching that dialect (case-insensitively)
///   are considered; if empty, any `text/<d>+vml` or `application/<d>+vml` range matches.
pub fn parseAcceptHeader(
    allocator: Allocator,
    header: []const u8,
    dialect_filter: []const u8,
) Allocator.Error!?types.ClientProfile {
    const detailed = try parseAcceptHeaderDetailed(allocator, header, dialect_filter);
    if (detailed) |d| {
        return d.profile;
    }
    return null;
}

/// Variant of `parseAcceptHeader` that also returns the selected media range's quality weight.
pub fn parseAcceptHeaderDetailed(
    allocator: Allocator,
    header: []const u8,
    dialect_filter: []const u8,
) Allocator.Error!?ParsedAccept {
    const filter_trimmed = trimASCIIWhitespace(dialect_filter);

    var best: ?ParsedAccept = null;
    var best_is_primary_text: bool = false;
    errdefer if (best) |*b| b.deinit(allocator);

    var range_iter = QuoteAwareSplitter{ .input = header, .separator = ',' };
    while (range_iter.next()) |raw_range| {
        const trimmed_range = trimASCIIWhitespace(raw_range);
        if (trimmed_range.len == 0) continue;

        var part_iter = QuoteAwareSplitter{ .input = trimmed_range, .separator = ';' };
        const first_part = part_iter.next() orelse continue;
        const raw_media = trimASCIIWhitespace(first_part);
        if (raw_media.len == 0) continue;

        const parsed_media = matchVMLMediaType(raw_media) orelse continue;
        if (filter_trimmed.len > 0 and !std.ascii.eqlIgnoreCase(parsed_media.dialect, filter_trimmed)) {
            continue;
        }

        var params: std.ArrayList(types.KeyValue) = .empty;
        errdefer {
            for (params.items) |kv| {
                allocator.free(kv.key);
                allocator.free(kv.value);
            }
            params.deinit(allocator);
        }

        var quality: f64 = 1.0;

        while (part_iter.next()) |raw_param| {
            const eq_idx = std.mem.indexOfScalar(u8, raw_param, '=') orelse continue;
            const raw_key = trimASCIIWhitespace(raw_param[0..eq_idx]);
            if (!isValidParamKey(raw_key)) continue;
            const raw_val = trimASCIIWhitespace(raw_param[eq_idx + 1 ..]);

            const decoded_val = try decodeRFC9110ParamValue(allocator, raw_val);
            errdefer allocator.free(decoded_val);

            if (std.ascii.eqlIgnoreCase(raw_key, "q")) {
                if (parseFiniteQuality(decoded_val)) |q| {
                    quality = std.math.clamp(q, 0.0, 1.0);
                }
                allocator.free(decoded_val);
            } else {
                const lower_key = try allocASCIILower(allocator, raw_key);
                errdefer allocator.free(lower_key);

                // Replace existing key if duplicated in the same media range.
                var replaced = false;
                for (params.items) |*existing| {
                    if (std.mem.eql(u8, existing.key, lower_key)) {
                        allocator.free(existing.value);
                        allocator.free(lower_key);
                        existing.value = decoded_val;
                        replaced = true;
                        break;
                    }
                }
                if (!replaced) {
                    try params.append(allocator, .{ .key = lower_key, .value = decoded_val });
                }
            }
        }

        if (quality <= 0.0) {
            for (params.items) |kv| {
                allocator.free(kv.key);
                allocator.free(kv.value);
            }
            params.deinit(allocator);
            continue;
        }

        const should_replace = if (best) |current_best|
            (quality > current_best.quality) or
                (quality == current_best.quality and parsed_media.is_primary_text and !best_is_primary_text)
        else
            true;

        if (!should_replace) {
            for (params.items) |kv| {
                allocator.free(kv.key);
                allocator.free(kv.value);
            }
            params.deinit(allocator);
            continue;
        }

        const owned_dialect = try allocASCIILower(allocator, parsed_media.dialect);
        errdefer allocator.free(owned_dialect);
        const owned_media_type = try allocASCIILower(allocator, raw_media);
        errdefer allocator.free(owned_media_type);
        const owned_params = try params.toOwnedSlice(allocator);

        if (best) |*prev| prev.deinit(allocator);
        best = .{
            .profile = .{
                .dialect = owned_dialect,
                .media_type = owned_media_type,
                .params = owned_params,
            },
            .quality = quality,
        };
        best_is_primary_text = parsed_media.is_primary_text;
    }

    return best;
}

const MatchedMediaType = struct {
    dialect: []const u8,
    is_primary_text: bool,
};

fn matchVMLMediaType(raw_media: []const u8) ?MatchedMediaType {
    const suffix = "+vml";
    if (raw_media.len <= suffix.len) return null;
    if (!std.ascii.eqlIgnoreCase(raw_media[raw_media.len - suffix.len ..], suffix)) return null;

    var dialect: []const u8 = "";
    var is_primary_text = false;

    if (raw_media.len > "text/".len + suffix.len and
        std.ascii.eqlIgnoreCase(raw_media[0.."text/".len], "text/"))
    {
        dialect = raw_media["text/".len .. raw_media.len - suffix.len];
        is_primary_text = true;
    } else if (raw_media.len > "application/".len + suffix.len and
        std.ascii.eqlIgnoreCase(raw_media[0.."application/".len], "application/"))
    {
        dialect = raw_media["application/".len .. raw_media.len - suffix.len];
        is_primary_text = false;
    } else {
        return null;
    }

    if (dialect.len == 0) return null;
    for (dialect) |b| {
        if (!isRFC9110TokenByte(b) or b == '+') return null;
    }

    return .{ .dialect = dialect, .is_primary_text = is_primary_text };
}

fn parseFiniteQuality(raw: []const u8) ?f64 {
    const trimmed = trimASCIIWhitespace(raw);
    if (trimmed.len == 0) return null;
    // Reject hex floats and non-decimal prefixes for strict RFC 9110 qvalue parsing.
    const unsigned = if (trimmed[0] == '+' or trimmed[0] == '-') trimmed[1..] else trimmed;
    if (unsigned.len >= 2 and unsigned[0] == '0' and (unsigned[1] == 'x' or unsigned[1] == 'X')) {
        return null;
    }
    const val = std.fmt.parseFloat(f64, trimmed) catch return null;
    if (!std.math.isFinite(val)) return null;
    return val;
}

fn decodeRFC9110ParamValue(allocator: Allocator, raw: []const u8) Allocator.Error![]u8 {
    if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') {
        const inner = raw[1 .. raw.len - 1];
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.ensureTotalCapacity(allocator, inner.len);

        var escaped = false;
        for (inner) |b| {
            if (isForbiddenHeaderByte(b)) {
                escaped = false;
                continue;
            }
            if (escaped) {
                try out.append(allocator, b);
                escaped = false;
            } else if (b == '\\') {
                escaped = true;
            } else {
                try out.append(allocator, b);
            }
        }
        return out.toOwnedSlice(allocator);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, raw.len);
    for (raw) |b| {
        if (isForbiddenHeaderByte(b)) continue;
        try out.append(allocator, b);
    }
    return out.toOwnedSlice(allocator);
}

fn allocASCIILower(allocator: Allocator, s: []const u8) Allocator.Error![]u8 {
    const out = try allocator.alloc(u8, s.len);
    for (s, 0..) |b, i| {
        out[i] = std.ascii.toLower(b);
    }
    return out;
}

fn trimASCIIWhitespace(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

/// Splits `input` by `separator` while ignoring separators inside double-quoted strings
/// (including backslash-escaped quotes `\"` and `\\`).
const QuoteAwareSplitter = struct {
    input: []const u8,
    separator: u8,
    pos: usize = 0,
    done: bool = false,

    fn next(self: *QuoteAwareSplitter) ?[]const u8 {
        if (self.done) return null;
        const start = self.pos;
        var in_quotes = false;
        var escaped = false;

        while (self.pos < self.input.len) {
            const ch = self.input[self.pos];
            if (escaped) {
                escaped = false;
                self.pos += 1;
                continue;
            }
            if (ch == '\\' and in_quotes) {
                escaped = true;
                self.pos += 1;
                continue;
            }
            if (ch == '"') {
                in_quotes = !in_quotes;
                self.pos += 1;
                continue;
            }
            if (ch == self.separator and !in_quotes) {
                const slice = self.input[start..self.pos];
                self.pos += 1;
                return slice;
            }
            self.pos += 1;
        }

        self.done = true;
        return self.input[start..self.pos];
    }
};

// =============================================================================
// Unit Tests
// =============================================================================

test "round-trip format and parse SwiftUI profile with quoted timezone and visionOS params" {
    const allocator = std.testing.allocator;
    const params = [_]types.KeyValue{
        .{ .key = "target", .value = "visionos" },
        .{ .key = "os", .value = "27.0" },
        .{ .key = "input", .value = "gaze" },
        .{ .key = "spatial", .value = "volume" },
        .{ .key = "orientation", .value = "landscape" },
        .{ .key = "h-size", .value = "regular" },
        .{ .key = "v-size", .value = "regular" },
        .{ .key = "scale", .value = "2" },
        .{ .key = "gamut", .value = "p3" },
        .{ .key = "color-scheme", .value = "dark" },
        .{ .key = "contrast", .value = "increased" },
        .{ .key = "reduced-motion", .value = "true" },
        .{ .key = "reduced-transparency", .value = "false" },
        .{ .key = "dynamic-type", .value = "xLarge" },
        .{ .key = "bold-text", .value = "true" },
        .{ .key = "locale", .value = "ja-JP" },
        .{ .key = "dir", .value = "ltr" },
        .{ .key = "tz", .value = "Asia/Tokyo" },
        .{ .key = "calendar", .value = "japanese" },
        .{ .key = "measure", .value = "metric" },
        .{ .key = "hour-cycle", .value = "h23" },
    };

    const profile = types.ClientProfile{
        .dialect = "swiftui",
        .media_type = "text/swiftui+vml",
        .params = @constCast(&params),
    };

    const formatted = try formatAcceptHeader(allocator, &profile);
    defer allocator.free(formatted);

    try std.testing.expect(std.mem.startsWith(u8, formatted, "text/swiftui+vml; "));
    try std.testing.expect(std.mem.indexOf(u8, formatted, "target=visionos") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "spatial=volume") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "tz=\"Asia/Tokyo\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "color-scheme=dark") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "dynamic-type=xLarge") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "locale=ja-JP") != null);

    var parsed = (try parseAcceptHeaderDetailed(allocator, formatted, "swiftui")).?;
    defer parsed.deinit(allocator);

    try std.testing.expectEqualStrings("swiftui", parsed.profile.dialect);
    try std.testing.expectEqualStrings("text/swiftui+vml", parsed.profile.media_type);
    try std.testing.expectEqual(@as(f64, 1.0), parsed.quality);
    try std.testing.expectEqualStrings("visionos", parsed.profile.getParam("target").?);
    try std.testing.expectEqualStrings("Asia/Tokyo", parsed.profile.getParam("tz").?);
    try std.testing.expectEqualStrings("xLarge", parsed.profile.getParam("dynamic-type").?);
    try std.testing.expectEqualStrings("volume", parsed.profile.getParam("spatial").?);
}

test "multiple media ranges, q sorting, RTL/quoted values, backslash escapes, and legacy alias" {
    const allocator = std.testing.allocator;

    const multi =
        "text/html; q=0.5, " ++
        "application/swiftui+vml; target=ios; q=0.7, " ++
        "text/swiftui+vml; Target=ipados; ORIENTATION=portrait; dir=rtl; tz=\"America/New_York\"; note=\"a, b; \\\"c\\\" \\\\d\"; q=0.95";

    var parsed = (try parseAcceptHeaderDetailed(allocator, multi, "swiftui")).?;
    defer parsed.deinit(allocator);

    try std.testing.expectEqualStrings("text/swiftui+vml", parsed.profile.media_type);
    try std.testing.expectEqualStrings("swiftui", parsed.profile.dialect);
    try std.testing.expectApproxEqAbs(@as(f64, 0.95), parsed.quality, 1e-9);
    try std.testing.expectEqualStrings("ipados", parsed.profile.getParam("target").?);
    try std.testing.expectEqualStrings("portrait", parsed.profile.getParam("orientation").?);
    try std.testing.expectEqualStrings("rtl", parsed.profile.getParam("dir").?);
    try std.testing.expectEqualStrings("America/New_York", parsed.profile.getParam("tz").?);
    try std.testing.expectEqualStrings("a, b; \"c\" \\d", parsed.profile.getParam("note").?);
    try std.testing.expect(parsed.profile.getParam("q") == null);

    // Tie on equal q: primary text/<d>+vml wins over legacy application/<d>+vml regardless of order.
    const tie = "application/swiftui+vml; target=ios; q=0.8, text/swiftui+vml; target=macos; q=0.8";
    var tie_parsed = (try parseAcceptHeader(allocator, tie, "swiftui")).?;
    defer tie_parsed.deinit(allocator);
    try std.testing.expectEqualStrings("text/swiftui+vml", tie_parsed.media_type);
    try std.testing.expectEqualStrings("macos", tie_parsed.getParam("target").?);

    // Legacy application/swiftui+vml works when text/swiftui+vml is absent.
    const legacy = "application/swiftui+vml; target=macos; color-scheme=dark";
    var legacy_parsed = (try parseAcceptHeader(allocator, legacy, "swiftui")).?;
    defer legacy_parsed.deinit(allocator);
    try std.testing.expectEqualStrings("application/swiftui+vml", legacy_parsed.media_type);
    try std.testing.expectEqualStrings("macos", legacy_parsed.getParam("target").?);
    try std.testing.expectEqualStrings("dark", legacy_parsed.getParam("color-scheme").?);

    // Non-VML Accept headers and q=0 return null.
    try std.testing.expect((try parseAcceptHeader(allocator, "text/html, application/json; q=0.9", "")) == null);
    try std.testing.expect((try parseAcceptHeader(allocator, "text/swiftui+vml; q=0", "swiftui")) == null);
    try std.testing.expect((try parseAcceptHeader(allocator, "text/swiftui+vml; q=0.000", "")) == null);
    try std.testing.expect((try parseAcceptHeader(allocator, "text/+vml; target=ios", "")) == null);
}

test "multi-dialect negotiation for Jetpack Compose, Qt Quick, Ratatui, and Bubble Tea" {
    const allocator = std.testing.allocator;

    const multi_dialect =
        "text/jetpack+vml; target=android; api=35; density=3; theme=material3; tz=\"Europe/Berlin\"; q=0.85, " ++
        "application/qt+vml; target=linux; qml=6.8; dpi=144; q=0.6, " ++
        "text/ratatui+vml; target=tty; cols=120; rows=40; color=truecolor; q=0.9, " ++
        "text/bubbletea+vml; target=tty; cols=80; rows=24; profile=\"ansi256 / dark\"; q=0.75";

    // Empty filter picks highest-q across all VML dialects (ratatui at 0.9).
    var any_best = (try parseAcceptHeader(allocator, multi_dialect, "")).?;
    defer any_best.deinit(allocator);
    try std.testing.expectEqualStrings("ratatui", any_best.dialect);
    try std.testing.expectEqualStrings("120", any_best.getParam("cols").?);
    try std.testing.expectEqualStrings("truecolor", any_best.getParam("color").?);

    // Filtered to jetpack.
    var jetpack = (try parseAcceptHeader(allocator, multi_dialect, "jetpack")).?;
    defer jetpack.deinit(allocator);
    try std.testing.expectEqualStrings("jetpack", jetpack.dialect);
    try std.testing.expectEqualStrings("android", jetpack.getParam("target").?);
    try std.testing.expectEqualStrings("material3", jetpack.getParam("theme").?);
    try std.testing.expectEqualStrings("Europe/Berlin", jetpack.getParam("tz").?);

    // Filtered to qt (legacy application/qt+vml).
    var qt = (try parseAcceptHeader(allocator, multi_dialect, "QT")).?;
    defer qt.deinit(allocator);
    try std.testing.expectEqualStrings("qt", qt.dialect);
    try std.testing.expectEqualStrings("application/qt+vml", qt.media_type);
    try std.testing.expectEqualStrings("6.8", qt.getParam("qml").?);

    // Filtered to bubbletea (with quoted space/slash value).
    var bt = (try parseAcceptHeader(allocator, multi_dialect, "bubbletea")).?;
    defer bt.deinit(allocator);
    try std.testing.expectEqualStrings("bubbletea", bt.dialect);
    try std.testing.expectEqualStrings("ansi256 / dark", bt.getParam("profile").?);

    // Format back and re-parse quoted values with quotes, backslashes, spaces, colons, semicolons, commas.
    const special_params = [_]types.KeyValue{
        .{ .key = "empty", .value = "" },
        .{ .key = "tz", .value = "America/Los_Angeles" },
        .{ .key = "label", .value = "a:b, c; \"d\" \\e" },
        .{ .key = "plain", .value = "v1.2_beta-3" },
    };
    const special_prof = types.ClientProfile{
        .dialect = "bubbletea",
        .media_type = "",
        .params = @constCast(&special_params),
    };
    const formatted = try formatAcceptHeader(allocator, &special_prof);
    defer allocator.free(formatted);
    try std.testing.expectEqualStrings(
        "text/bubbletea+vml; empty=\"\"; tz=\"America/Los_Angeles\"; label=\"a:b, c; \\\"d\\\" \\\\e\"; plain=v1.2_beta-3",
        formatted,
    );

    var roundtrip = (try parseAcceptHeader(allocator, formatted, "bubbletea")).?;
    defer roundtrip.deinit(allocator);
    try std.testing.expectEqualStrings("", roundtrip.getParam("empty").?);
    try std.testing.expectEqualStrings("America/Los_Angeles", roundtrip.getParam("tz").?);
    try std.testing.expectEqualStrings("a:b, c; \"d\" \\e", roundtrip.getParam("label").?);
    try std.testing.expectEqualStrings("v1.2_beta-3", roundtrip.getParam("plain").?);
}

test "edge cases: duplicate keys, invalid q values, negative q, whitespace, unclosed quote" {
    const allocator = std.testing.allocator;

    // Duplicate keys (case-insensitive): last wins with no leak.
    var dup = (try parseAcceptHeader(allocator, "TEXT/SWIFTUI+VML; target=ios; TARGET=macos; Target=tvos", "swiftui")).?;
    defer dup.deinit(allocator);
    try std.testing.expectEqualStrings("swiftui", dup.dialect);
    try std.testing.expectEqualStrings("text/swiftui+vml", dup.media_type);
    try std.testing.expectEqualStrings("tvos", dup.getParam("target").?);
    try std.testing.expectEqual(@as(usize, 1), dup.params.len);

    // Invalid q values are ignored (retain default 1.0); q > 1 clamped to 1.0; negative q ignored.
    var clamped = (try parseAcceptHeaderDetailed(allocator, "text/swiftui+vml; target=ios; q=1.5", "")).?;
    defer clamped.deinit(allocator);
    try std.testing.expectEqual(@as(f64, 1.0), clamped.quality);

    var bad_q = (try parseAcceptHeaderDetailed(allocator, "text/swiftui+vml; target=ios; q=nan", "")).?;
    defer bad_q.deinit(allocator);
    try std.testing.expectEqual(@as(f64, 1.0), bad_q.quality);

    try std.testing.expect((try parseAcceptHeader(allocator, "text/swiftui+vml; target=ios; q=-0.5", "")) == null);
    try std.testing.expect((try parseAcceptHeader(allocator, "", "")) == null);
    try std.testing.expect((try parseAcceptHeader(allocator, "   \t\r\n  ", "")) == null);
    try std.testing.expect((try parseAcceptHeader(allocator, "text/jetpack+vml; target=android", "swiftui")) == null);

    // Unclosed quote does not crash or leak.
    var unclosed = (try parseAcceptHeader(allocator, "text/swiftui+vml; tz=\"America/New_York", "swiftui")).?;
    defer unclosed.deinit(allocator);
    try std.testing.expectEqualStrings("\"America/New_York", unclosed.getParam("tz").?);
}

test "v0.3.0 security: CRLF/NUL header injection stripping and canonical text/<dialect>+vml emission" {
    const allocator = std.testing.allocator;

    // 1. Parsing legacy application/<dialect>+vml and re-formatting ALWAYS emits canonical text/<dialect>+vml!
    var legacy = (try parseAcceptHeader(allocator, "application/swiftui+vml; target=ios", "swiftui")).?;
    defer legacy.deinit(allocator);
    const canonical = try formatAcceptHeader(allocator, &legacy);
    defer allocator.free(canonical);
    try std.testing.expect(std.mem.startsWith(u8, canonical, "text/swiftui+vml;"));
    try std.testing.expect(std.mem.indexOf(u8, canonical, "application/") == null);

    // 2. CRLF & NUL in param values are stripped, and keys with CR/LF/NUL are dropped!
    const evil_params = [_]types.KeyValue{
        .{ .key = "target", .value = "ios\r\nX-Injected: evil\x00tail" },
        .{ .key = "bad\r\nkey", .value = "dropped" },
        .{ .key = "tz", .value = "America/\rNew_\nYork\x00" },
    };
    const prof = types.ClientProfile{
        .dialect = "swiftui\r\nX-Evil: 1",
        .media_type = "application/swiftui+vml\r\nX-Hdr: bad",
        .params = @constCast(&evil_params),
    };
    const sanitized = try formatAcceptHeader(allocator, &prof);
    defer allocator.free(sanitized);
    try std.testing.expect(std.mem.indexOfAny(u8, sanitized, "\r\n\x00") == null);
    try std.testing.expect(std.mem.indexOf(u8, sanitized, "bad") == null);
    try std.testing.expect(std.mem.startsWith(u8, sanitized, "text/swiftuix-evil1+vml;"));

    // 3. Parsing an Accept header containing CR/LF/NUL strips them from values and rejects bad keys.
    var parsed_evil = (try parseAcceptHeader(
        allocator,
        "text/jetpack+vml; target=\"android\r\nX-Bad: 1\x00\"; bad\rkey=foo; api=35",
        "jetpack",
    )).?;
    defer parsed_evil.deinit(allocator);
    const t = parsed_evil.getParam("target").?;
    try std.testing.expect(std.mem.indexOfAny(u8, t, "\r\n\x00") == null);
    try std.testing.expectEqualStrings("35", parsed_evil.getParam("api").?);
}
