const std = @import("std");
const Allocator = std.mem.Allocator;
const lock = @import("lock.zig");
const types = @import("types.zig");
const wire = @import("wire.zig");
const vml_parser = @import("vml_parser.zig");
const vml_custom_elements = @import("vml_custom_elements.zig");
const ElementRegistry = vml_custom_elements.DialectCustomElementRegistry;
const vss_parser = @import("vss_parser.zig");
const addresses = @import("addresses.zig");
const StylePolicy = @import("content_policy.zig").StylePolicy;
const control_values = @import("control_values.zig");
const form_checks = @import("form_checks.zig");
const Patterns = @import("pattern.zig").Patterns;

/// Maximum cumulative bytes explored across all `var()`/`attr()` expansions (including failed fallbacks).
pub const MAX_VAR_TOTAL_BUDGET_BYTES: usize = 64 * 1024;
/// Maximum cumulative `var()`/`attr()` expansion steps per statement (kills $2^{28}$ CPU bomb).
pub const MAX_VAR_TOTAL_STEPS: usize = 256;
/// Maximum cached parsed VSS stylesheet ASTs per `StylesheetAstCache`.
pub const MAX_AST_CACHE_ENTRIES: usize = 128;

// ============================================================================
// Public Types
// ============================================================================

pub const StylesheetSource = struct {
    url: []const u8,
    content_type: ?[]const u8 = null,
    body: []const u8,
    /// A `<style>`. Then `url` is the address of the page, and the client reads the addresses in it (§6.2).
    is_in_page: bool = false,

    pub fn deinit(self: *StylesheetSource, allocator: Allocator) void {
        if (self.url.len > 0) allocator.free(self.url);
        if (self.content_type) |ct| allocator.free(ct);
        if (self.body.len > 0) allocator.free(self.body);
        self.url = "";
        self.content_type = null;
        self.body = "";
    }
};

pub const MediaEnvironment = struct {
    viewport_width: f64 = 0,
    viewport_height: f64 = 0,
    scale_factor: f64 = 1,
    color_scheme: types.ColorScheme = .light,
    reduced_motion: bool = false,
    high_contrast: bool = false,
    profile: ?types.ClientProfile = null,

    pub fn deinit(self: *MediaEnvironment, allocator: Allocator) void {
        if (self.profile) |*p| p.deinit(allocator);
        self.profile = null;
    }
};

/// Signature-level `@supports (...)` probe callback.
/// Note: Uses Zig calling convention because Zig 0.16 forbids slices in `callconv(.c)`.
/// C ABI layers (`capi.zig`) wrap `crane_supports_probe_fn` through a small adapter.
pub const ProbeFn = *const fn (ctx: ?*anyopaque, stmt: []const u8) bool;

pub const ResolveResult = struct {
    style_table: []const []const u8 = &.{},
    node_style_indices: std.AutoHashMapUnmanaged(types.NodeID, []u32) = .empty,
    font_faces: []types.FontFacePayload = &.{},
    diagnostics: []vss_parser.Diagnostic = &.{},
    uses_empty_pseudo: bool = false,
    /// A rule has `:hover`, also one that does not apply now.
    uses_hover: bool = false,
    /// A rule asks whether a value is right.
    uses_validity: bool = false,
    /// `SubtreeNode.prepared_modifiers` of the elements that have any.
    prepared_modifiers: std.AutoHashMapUnmanaged(types.NodeID, u8) = .empty,
    is_partial_dirty_result: bool = false,

    pub fn deinit(self: *ResolveResult, allocator: Allocator) void {
        types.freeStringSlice(allocator, self.style_table);
        var it = self.node_style_indices.valueIterator();
        while (it.next()) |slice_ptr| {
            if (slice_ptr.*.len > 0) allocator.free(slice_ptr.*);
        }
        self.node_style_indices.deinit(allocator);
        self.prepared_modifiers.deinit(allocator);
        for (self.font_faces) |*ff| ff.deinit(allocator);
        if (self.font_faces.len > 0) allocator.free(self.font_faces);
        for (self.diagnostics) |*d| d.deinit(allocator);
        if (self.diagnostics.len > 0) allocator.free(self.diagnostics);
        self.style_table = &.{};
        self.font_faces = &.{};
        self.diagnostics = &.{};
        self.uses_empty_pseudo = false;
        self.uses_hover = false;
        self.uses_validity = false;
        self.is_partial_dirty_result = false;
    }
};

// ============================================================================
// Thread-Safe Ref-Counted VSS Stylesheet AST Cache
// ============================================================================

pub const CachedStylesheet = struct {
    refcount: std.atomic.Value(usize) = std.atomic.Value(usize).init(1),
    allocator: Allocator,
    url: []u8,
    content_hash_a: u64,
    content_hash_b: u64,
    body_len: usize,
    parsed: vss_parser.ParsedStylesheet,

    pub fn retain(self: *CachedStylesheet) void {
        _ = self.refcount.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *CachedStylesheet) void {
        if (self.refcount.fetchSub(1, .acq_rel) == 1) {
            const alloc = self.allocator;
            if (self.url.len > 0) alloc.free(self.url);
            self.parsed.deinit();
            alloc.destroy(self);
        }
    }
};

/// Bounded thread-safe cache of immutable parsed `vss_parser.ParsedStylesheet` ASTs
/// keyed by `(stylesheet_url_or_inline_hash, content_hash, body_len)`.
pub const StylesheetAstCache = struct {
    mutex: lock.Mutex = .{},
    entries: std.ArrayList(*CachedStylesheet) = .empty,
    hits: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    misses: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn init() StylesheetAstCache {
        return .{};
    }

    pub fn clear(self: *StylesheetAstCache, allocator: Allocator) void {
        var old: std.ArrayList(*CachedStylesheet) = .empty;
        self.mutex.lock();
        old = self.entries;
        self.entries = .empty;
        self.mutex.unlock();
        for (old.items) |entry| entry.release();
        old.deinit(allocator);
    }

    pub fn deinit(self: *StylesheetAstCache, allocator: Allocator) void {
        self.clear(allocator);
    }

    pub fn hitCount(self: *const StylesheetAstCache) u64 {
        return self.hits.load(.monotonic);
    }

    pub fn missCount(self: *const StylesheetAstCache) u64 {
        return self.misses.load(.monotonic);
    }

    pub fn getOrParse(
        self: *StylesheetAstCache,
        allocator: Allocator,
        url_opt: ?[]const u8,
        body: []const u8,
    ) Allocator.Error!*CachedStylesheet {
        const url_key = url_opt orelse "";
        const h_a = std.hash.Wyhash.hash(0x243f6a8885a308d3, body);
        const h_b = std.hash.Wyhash.hash(0x9e3779b97f4a7c15, body);

        self.mutex.lock();
        for (self.entries.items) |entry| {
            if (entry.content_hash_a == h_a and
                entry.content_hash_b == h_b and
                entry.body_len == body.len and
                std.mem.eql(u8, entry.url, url_key))
            {
                entry.retain();
                self.mutex.unlock();
                _ = self.hits.fetchAdd(1, .monotonic);
                return entry;
            }
        }
        self.mutex.unlock();

        _ = self.misses.fetchAdd(1, .monotonic);

        // Parse completely outside cache mutex.
        var parsed = try vss_parser.parseStylesheet(allocator, body, url_opt);
        errdefer parsed.deinit();

        const url_copy: []u8 = if (url_key.len > 0) try allocator.dupe(u8, url_key) else "";
        errdefer if (url_copy.len > 0) allocator.free(url_copy);

        const box = try allocator.create(CachedStylesheet);
        box.* = .{
            .allocator = allocator,
            .url = url_copy,
            .content_hash_a = h_a,
            .content_hash_b = h_b,
            .body_len = body.len,
            .parsed = parsed,
        };

        var evicted: ?*CachedStylesheet = null;
        self.mutex.lock();
        // Check again in case another thread raced and populated the exact same key.
        for (self.entries.items) |existing| {
            if (existing.content_hash_a == h_a and
                existing.content_hash_b == h_b and
                existing.body_len == body.len and
                std.mem.eql(u8, existing.url, url_key))
            {
                existing.retain();
                self.mutex.unlock();
                box.release();
                return existing;
            }
        }
        if (self.entries.items.len >= MAX_AST_CACHE_ENTRIES) {
            evicted = self.entries.orderedRemove(0);
        }
        box.retain(); // cache's own reference
        self.entries.append(allocator, box) catch {
            // Best-effort cache insert; still return caller's reference.
            box.release();
        };
        self.mutex.unlock();

        if (evicted) |e| e.release();
        return box;
    }
};

pub const ResolveOptions = struct {
    supports_cache: ?*SupportsCache = null,
    ast_cache: ?*StylesheetAstCache = null,
    dirty_node_ids: ?[]const types.NodeID = null,
    /// Stylesheets with a `media` that does not match now. They style nothing.
    dormant_stylesheets: []const StylesheetSource = &.{},
    /// The manifest: which attributes are secret, and which arguments of a modifier take the name of an attribute.
    elements: ?*const ElementRegistry = null,
    /// The `<vml>` element that `root` was taken out of. Selectors see it, but it gets no styles.
    shell: ?*const types.SubtreeNode = null,
    /// For a lifecycle template: the `<body>` that `root` is styled in, as its only child. It gets no styles either.
    body: ?*const types.SubtreeNode = null,
    /// What the server of the page allows. It counts for each `@import` and each `style` attribute. The caller has already left out the
    /// other styles that do not count.
    policy: ?*const StylePolicy = null,
};

pub const ResolveRequest = struct {
    root: types.SubtreeNode,
    stylesheets: []StylesheetSource = &.{},
    registry: std.StringHashMapUnmanaged(StylesheetSource) = .empty,
    inline_blocks: []types.InlineStyleBlock = &.{},
    env: MediaEnvironment = .{},
    capabilities: types.DialectCapabilities = .{},

    pub fn deinit(self: *ResolveRequest, allocator: Allocator) void {
        self.root.deinit(allocator);
        for (self.stylesheets) |*s| s.deinit(allocator);
        if (self.stylesheets.len > 0) allocator.free(self.stylesheets);
        var it = self.registry.iterator();
        while (it.next()) |entry| {
            if (entry.key_ptr.*.len > 0) allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(allocator);
        }
        self.registry.deinit(allocator);
        for (self.inline_blocks) |*b| b.deinit(allocator);
        if (self.inline_blocks.len > 0) allocator.free(self.inline_blocks);
        self.env.deinit(allocator);
        self.capabilities.deinit(allocator);
        self.stylesheets = &.{};
        self.inline_blocks = &.{};
    }
};

// ============================================================================
// Memoized @supports Capability Cache (§9.3)
// ============================================================================

pub const SupportsCache = struct {
    entries: std.StringHashMapUnmanaged(bool) = .empty,

    pub fn init() SupportsCache {
        return .{};
    }

    pub fn clear(self: *SupportsCache, allocator: Allocator) void {
        var it = self.entries.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        self.entries.clearRetainingCapacity();
    }

    pub fn deinit(self: *SupportsCache, allocator: Allocator) void {
        var it = self.entries.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        self.entries.deinit(allocator);
    }

    pub fn evaluate(
        self: *SupportsCache,
        allocator: Allocator,
        condition: vss_parser.SupportsCondition,
        caps: *const types.DialectCapabilities,
        probe_fn: ?ProbeFn,
        probe_ctx: ?*anyopaque,
    ) Allocator.Error!bool {
        switch (condition) {
            .invalid => return false,
            .not => |inner| {
                if (inner.* == .invalid) return false;
                return !(try self.evaluate(allocator, inner.*, caps, probe_fn, probe_ctx));
            },
            .and_list => |items| {
                if (items.len == 0) return false;
                for (items) |item| {
                    if (!(try self.evaluate(allocator, item, caps, probe_fn, probe_ctx))) return false;
                }
                return true;
            },
            .or_list => |items| {
                if (items.len == 0) return false;
                for (items) |item| {
                    if (try self.evaluate(allocator, item, caps, probe_fn, probe_ctx)) return true;
                }
                return false;
            },
            .element => |tag_name| {
                const key = try std.fmt.allocPrint(allocator, "element:{s}", .{tag_name});
                if (self.entries.get(key)) |cached| {
                    allocator.free(key);
                    return cached;
                }
                const supported = caps.supportsElement(tag_name);
                errdefer allocator.free(key);
                try self.entries.put(allocator, key, supported);
                return supported;
            },
            .modifier => |m| {
                if (!m.has_parens) {
                    // Bare modifier-name existence check: `@supports (bg_color)` / `@supports (modifier(bg_color))`.
                    const key = try std.fmt.allocPrint(allocator, "mod:{s}", .{m.name});
                    if (self.entries.get(key)) |cached| {
                        allocator.free(key);
                        return cached;
                    }
                    const supported = caps.supportsModifier(m.name);
                    errdefer allocator.free(key);
                    try self.entries.put(allocator, key, supported);
                    return supported;
                } else {
                    // Call query (`@supports (bg_color())` or `@supports (bg_color(.red))`):
                    // ALWAYS invoke native signature probe callback when provided!
                    const key = try std.fmt.allocPrint(allocator, "sig:{s}", .{m.normalized_query});
                    if (self.entries.get(key)) |cached| {
                        allocator.free(key);
                        return cached;
                    }
                    const supported = if (probe_fn) |pf|
                        pf(probe_ctx, m.normalized_query)
                    else
                        caps.supportsModifier(m.name);
                    errdefer allocator.free(key);
                    try self.entries.put(allocator, key, supported);
                    return supported;
                }
            },
        }
    }
};

// ============================================================================
// Content-Type Dialect Filtering (§3.1, §3.2)
// ============================================================================

/// Returns true if `raw_content_type` is omitted, empty, `text/vss`,
/// `text/<dialect>+vss`, or legacy `application/<dialect>+vss` matching `active_dialect`.
pub fn isContentTypeCompatible(raw_content_type: ?[]const u8, active_dialect: []const u8) bool {
    const raw = raw_content_type orelse return true;
    const before_semi = if (std.mem.indexOfScalar(u8, raw, ';')) |semi| raw[0..semi] else raw;
    const media_type = vss_parser.trimAscii(before_semi);
    if (media_type.len == 0) return true;
    if (std.ascii.eqlIgnoreCase(media_type, "text/vss")) return true;

    const suffix = "+vss";
    if (media_type.len <= suffix.len) return false;
    if (!std.ascii.eqlIgnoreCase(media_type[media_type.len - suffix.len ..], suffix)) return false;

    const without_suffix = media_type[0 .. media_type.len - suffix.len];
    if (without_suffix.len > 5 and std.ascii.eqlIgnoreCase(without_suffix[0..5], "text/")) {
        return std.ascii.eqlIgnoreCase(without_suffix[5..], active_dialect);
    }
    if (without_suffix.len > 12 and std.ascii.eqlIgnoreCase(without_suffix[0..12], "application/")) {
        return std.ascii.eqlIgnoreCase(without_suffix[12..], active_dialect);
    }
    return false;
}

// ============================================================================
// Media Query Evaluator (§9.2)
// ============================================================================

const KleeneBool = enum {
    yes,
    no,
    unknown,

    fn negated(self: KleeneBool) KleeneBool {
        return switch (self) {
            .yes => .no,
            .no => .yes,
            .unknown => .unknown,
        };
    }

    fn kAnd(lhs: KleeneBool, rhs: KleeneBool) KleeneBool {
        if (lhs == .no or rhs == .no) return .no;
        if (lhs == .yes and rhs == .yes) return .yes;
        return .unknown;
    }

    fn kOr(lhs: KleeneBool, rhs: KleeneBool) KleeneBool {
        if (lhs == .yes or rhs == .yes) return .yes;
        if (lhs == .no and rhs == .no) return .no;
        return .unknown;
    }
};

pub fn evaluateMediaQueryList(query_list: vss_parser.MediaQueryList, env: *const MediaEnvironment) bool {
    for (query_list.queries) |q| {
        if (evaluateSingleMediaQuery(q, env)) return true;
    }
    return false;
}

fn evaluateSingleMediaQuery(query: vss_parser.MediaQuery, env: *const MediaEnvironment) bool {
    if (query.is_invalid) return false;

    var result: KleeneBool = .yes;
    if (query.media_type) |mt| {
        result = switch (mt) {
            .all, .screen => .yes,
            .print, .speech, .other => .no,
        };
    }
    if (query.condition) |cond| {
        result = KleeneBool.kAnd(result, evaluateMediaCondition(cond, env));
    }
    if (query.negated) {
        result = result.negated();
    }
    return result == .yes;
}

fn evaluateMediaCondition(cond: vss_parser.MediaCondition, env: *const MediaEnvironment) KleeneBool {
    return switch (cond) {
        .invalid => .unknown,
        .not => |inner| evaluateMediaCondition(inner.*, env).negated(),
        .and_list => |items| blk: {
            var acc: KleeneBool = .yes;
            for (items) |item| {
                acc = KleeneBool.kAnd(acc, evaluateMediaCondition(item, env));
                if (acc == .no) break :blk .no;
            }
            break :blk acc;
        },
        .or_list => |items| blk: {
            var acc: KleeneBool = .no;
            for (items) |item| {
                acc = KleeneBool.kOr(acc, evaluateMediaCondition(item, env));
                if (acc == .yes) break :blk .yes;
            }
            break :blk acc;
        },
        .feature => |feat| evaluateMediaFeature(feat, env),
    };
}

fn evaluateMediaFeature(feat: vss_parser.MediaFeature, env: *const MediaEnvironment) KleeneBool {
    return switch (feat) {
        .boolean => |name| evaluateBooleanFeature(name, env),
        .exact => |ex| evaluateExactFeature(ex.name, ex.value, env),
        .range => |rng| evaluateRangeFeature(rng.name, rng.comparisons, env),
    };
}

fn getProfileParam(env: *const MediaEnvironment, key: []const u8) ?[]const u8 {
    if (env.profile) |*p| return p.getParam(key);
    return null;
}

/// The parameters of the client profile (VML 4.2). Each of them is a media feature.
const profile_params = [_][]const u8{
    "target",      "os",             "input",                "spatial",   "orientation",  "h-size", "v-size",
    "scale",       "gamut",          "color-scheme",         "contrast",  "dynamic-type", "locale", "dir",
    "tz",          "reduced-motion", "reduced-transparency", "bold-text", "calendar",     "theme",  "measure",
    "hour-cycle",  "compositor",     "tiling",               "cols",      "rows",         "mouse",  "unicode",
    "color-depth",
};

/// The result for a feature that the client did not send: false, or unknown if there is no such feature.
fn absentFeature(name: []const u8) KleeneBool {
    const is_limit = std.mem.startsWith(u8, name, "min-") or std.mem.startsWith(u8, name, "max-");
    const param = if (is_limit) name[4..] else name;
    for (profile_params) |known| {
        if (std.mem.eql(u8, param, known)) return .no;
    }
    return .unknown;
}

fn unquoted(value: []const u8) []const u8 {
    const is_string = value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0];
    return if (is_string) value[1 .. value.len - 1] else value;
}

fn hasValue(actual: ?[]const u8, value: []const u8) KleeneBool {
    return if (std.ascii.eqlIgnoreCase(actual orelse return .no, value)) .yes else .no;
}

fn colorScheme(env: *const MediaEnvironment) ?[]const u8 {
    if (env.color_scheme == .dark) return "dark";
    if (getProfileParam(env, "color-scheme")) |sent| return sent;
    return if (env.color_scheme == .light) "light" else null;
}

fn orientation(env: *const MediaEnvironment) ?[]const u8 {
    if (env.viewport_width > 0 and env.viewport_height > 0) {
        return if (env.viewport_width > env.viewport_height) "landscape" else "portrait";
    }
    return getProfileParam(env, "orientation");
}

fn isReducedMotion(env: *const MediaEnvironment) bool {
    if (env.reduced_motion) return true;
    if (getProfileParam(env, "reduced-motion")) |v| {
        if (std.ascii.eqlIgnoreCase(v, "true") or std.ascii.eqlIgnoreCase(v, "reduce") or std.mem.eql(u8, v, "1")) return true;
    }
    return false;
}

fn isHighContrast(env: *const MediaEnvironment) bool {
    if (env.high_contrast) return true;
    if (getProfileParam(env, "contrast")) |v| {
        if (std.ascii.eqlIgnoreCase(v, "increased") or std.ascii.eqlIgnoreCase(v, "more") or std.ascii.eqlIgnoreCase(v, "high")) return true;
    }
    return false;
}

fn isReducedTransparency(env: *const MediaEnvironment) bool {
    if (getProfileParam(env, "reduced-transparency")) |v| {
        return std.ascii.eqlIgnoreCase(v, "true") or std.ascii.eqlIgnoreCase(v, "reduce") or std.mem.eql(u8, v, "1");
    }
    return false;
}

fn derivedHover(env: *const MediaEnvironment) ?[]const u8 {
    if (getProfileParam(env, "hover")) |h| return h;
    const input = getProfileParam(env, "input") orelse return null;
    if (std.ascii.eqlIgnoreCase(input, "pointer") or std.ascii.eqlIgnoreCase(input, "gaze")) return "hover";
    return "none";
}

fn derivedPointer(env: *const MediaEnvironment) ?[]const u8 {
    if (getProfileParam(env, "pointer")) |p| return p;
    const input = getProfileParam(env, "input") orelse return null;
    if (std.ascii.eqlIgnoreCase(input, "pointer")) return "fine";
    if (std.ascii.eqlIgnoreCase(input, "focus") or std.ascii.eqlIgnoreCase(input, "keyboard")) return "none";
    return "coarse";
}

fn hasViewport(env: *const MediaEnvironment) bool {
    return (env.viewport_width > 0 or env.viewport_height > 0) and
        std.math.isFinite(env.viewport_width) and std.math.isFinite(env.viewport_height);
}

fn evaluateBooleanFeature(name: []const u8, env: *const MediaEnvironment) KleeneBool {
    if (std.mem.eql(u8, name, "prefers-color-scheme")) return if (colorScheme(env) != null) .yes else .no;
    if (std.mem.eql(u8, name, "prefers-reduced-motion")) return if (isReducedMotion(env)) .yes else .no;
    if (std.mem.eql(u8, name, "prefers-contrast")) return if (isHighContrast(env)) .yes else .no;
    if (std.mem.eql(u8, name, "prefers-reduced-transparency")) return if (isReducedTransparency(env)) .yes else .no;
    if (std.mem.eql(u8, name, "hover")) return hasValue(derivedHover(env), "hover");
    if (std.mem.eql(u8, name, "pointer")) {
        const actual = derivedPointer(env) orelse return .no;
        return hasValue(actual, "none").negated();
    }
    if (std.mem.eql(u8, name, "spatial")) {
        if (getProfileParam(env, "spatial")) |sp| {
            return if (sp.len > 0 and !std.ascii.eqlIgnoreCase(sp, "none")) .yes else .no;
        }
        return .no;
    }
    if (std.mem.eql(u8, name, "width")) {
        if (!hasViewport(env)) return .no;
        return if (env.viewport_width > 0) .yes else .no;
    }
    if (std.mem.eql(u8, name, "height")) {
        if (!hasViewport(env)) return .no;
        return if (env.viewport_height > 0) .yes else .no;
    }
    if (std.mem.eql(u8, name, "color-gamut")) return if (getProfileParam(env, "gamut") != null) .yes else .no;
    if (std.mem.eql(u8, name, "orientation")) return if (orientation(env) != null) .yes else .no;

    // Generic / platform profile parameters (target, input, h-size, v-size, dir, os, compositor, theme, tiling, cols, rows, color-depth, unicode, mouse, ...)
    if (getProfileParam(env, name)) |val| {
        const t = vss_parser.trimAscii(val);
        if (t.len == 0 or
            std.ascii.eqlIgnoreCase(t, "false") or
            std.ascii.eqlIgnoreCase(t, "none") or
            std.mem.eql(u8, t, "0"))
        {
            return .no;
        }
        return .yes;
    }
    return absentFeature(name);
}

fn evaluateExactFeature(name: []const u8, raw_value: []const u8, env: *const MediaEnvironment) KleeneBool {
    const val = unquoted(vss_parser.trimAscii(raw_value));

    if (std.mem.eql(u8, name, "prefers-color-scheme")) {
        return hasValue(colorScheme(env), val);
    }
    if (std.mem.eql(u8, name, "prefers-reduced-motion")) {
        if (std.ascii.eqlIgnoreCase(val, "reduce")) return if (isReducedMotion(env)) .yes else .no;
        if (std.ascii.eqlIgnoreCase(val, "no-preference")) return if (!isReducedMotion(env)) .yes else .no;
        return .no;
    }
    if (std.mem.eql(u8, name, "prefers-contrast")) {
        if (std.ascii.eqlIgnoreCase(val, "more")) return if (isHighContrast(env)) .yes else .no;
        if (std.ascii.eqlIgnoreCase(val, "no-preference")) return if (!isHighContrast(env)) .yes else .no;
        return .no;
    }
    if (std.mem.eql(u8, name, "prefers-reduced-transparency")) {
        if (std.ascii.eqlIgnoreCase(val, "reduce")) return if (isReducedTransparency(env)) .yes else .no;
        if (std.ascii.eqlIgnoreCase(val, "no-preference")) return if (!isReducedTransparency(env)) .yes else .no;
        return .no;
    }
    if (std.mem.eql(u8, name, "orientation")) {
        return hasValue(orientation(env), val);
    }
    if (std.mem.eql(u8, name, "width")) {
        return compareDimension(if (hasViewport(env)) env.viewport_width else null, .equal, val);
    }
    if (std.mem.eql(u8, name, "min-width")) {
        return compareDimension(if (hasViewport(env)) env.viewport_width else null, .greater_than_or_equal, val);
    }
    if (std.mem.eql(u8, name, "max-width")) {
        return compareDimension(if (hasViewport(env)) env.viewport_width else null, .less_than_or_equal, val);
    }
    if (std.mem.eql(u8, name, "height")) {
        return compareDimension(if (hasViewport(env)) env.viewport_height else null, .equal, val);
    }
    if (std.mem.eql(u8, name, "min-height")) {
        return compareDimension(if (hasViewport(env)) env.viewport_height else null, .greater_than_or_equal, val);
    }
    if (std.mem.eql(u8, name, "max-height")) {
        return compareDimension(if (hasViewport(env)) env.viewport_height else null, .less_than_or_equal, val);
    }
    if (std.mem.eql(u8, name, "color-gamut")) {
        const gamut = getProfileParam(env, "gamut") orelse return .no;
        if (std.ascii.eqlIgnoreCase(val, "srgb")) return .yes;
        if (std.ascii.eqlIgnoreCase(val, "p3")) return if (std.ascii.eqlIgnoreCase(gamut, "p3") or std.ascii.eqlIgnoreCase(gamut, "rec2020")) .yes else .no;
        if (std.ascii.eqlIgnoreCase(val, "rec2020")) return if (std.ascii.eqlIgnoreCase(gamut, "rec2020")) .yes else .no;
        return .no;
    }
    if (std.mem.eql(u8, name, "hover")) {
        if (!std.ascii.eqlIgnoreCase(val, "hover") and !std.ascii.eqlIgnoreCase(val, "none")) return .no;
        return hasValue(derivedHover(env), val);
    }
    if (std.mem.eql(u8, name, "pointer")) {
        if (!std.ascii.eqlIgnoreCase(val, "fine") and !std.ascii.eqlIgnoreCase(val, "coarse") and !std.ascii.eqlIgnoreCase(val, "none")) return .no;
        return hasValue(derivedPointer(env), val);
    }
    if (std.mem.eql(u8, name, "spatial")) {
        return hasValue(getProfileParam(env, "spatial") orelse "none", val);
    }
    if (std.mem.eql(u8, name, "os")) {
        const actual = getProfileParam(env, "os") orelse return .no;
        return compareOsVersion(actual, .equal, val);
    }
    if (std.mem.eql(u8, name, "min-os")) {
        const actual = getProfileParam(env, "os") orelse return .no;
        return compareOsVersion(actual, .greater_than_or_equal, val);
    }
    if (std.mem.eql(u8, name, "max-os")) {
        const actual = getProfileParam(env, "os") orelse return .no;
        return compareOsVersion(actual, .less_than_or_equal, val);
    }

    // Generic `min-<param>` / `max-<param>` for numeric profile params (e.g. min-cols, max-rows, min-color-depth).
    if (name.len > 4 and std.mem.startsWith(u8, name, "min-")) {
        const base = name[4..];
        if (getProfileParam(env, base)) |actual_str| {
            const actual_num = parseMediaLengthPoints(actual_str) orelse return .unknown;
            return compareDimension(actual_num, .greater_than_or_equal, val);
        }
    }
    if (name.len > 4 and std.mem.startsWith(u8, name, "max-")) {
        const base = name[4..];
        if (getProfileParam(env, base)) |actual_str| {
            const actual_num = parseMediaLengthPoints(actual_str) orelse return .unknown;
            return compareDimension(actual_num, .less_than_or_equal, val);
        }
    }

    // Every other parameter of the profile, also one that only a custom dialect has.
    if (getProfileParam(env, name)) |actual| {
        if (parseFiniteDecimal(actual)) |number| {
            if (parseFiniteDecimal(val)) |wanted| return if (number == wanted) .yes else .no;
        }
        return hasValue(vss_parser.trimAscii(actual), val);
    }
    return absentFeature(name);
}

fn evaluateRangeFeature(
    name: []const u8,
    comparisons: []const vss_parser.MediaRangeComparison,
    env: *const MediaEnvironment,
) KleeneBool {
    if (comparisons.len == 0) return .unknown;

    if (std.mem.eql(u8, name, "width")) {
        const actual: ?f64 = if (hasViewport(env)) env.viewport_width else null;
        for (comparisons) |cmp| {
            const r = compareDimension(actual, cmp.op, cmp.value);
            if (r != .yes) return r;
        }
        return .yes;
    }
    if (std.mem.eql(u8, name, "height")) {
        const actual: ?f64 = if (hasViewport(env)) env.viewport_height else null;
        for (comparisons) |cmp| {
            const r = compareDimension(actual, cmp.op, cmp.value);
            if (r != .yes) return r;
        }
        return .yes;
    }
    if (std.mem.eql(u8, name, "os")) {
        const actual = getProfileParam(env, "os") orelse return .no;
        for (comparisons) |cmp| {
            const r = compareOsVersion(actual, cmp.op, cmp.value);
            if (r != .yes) return r;
        }
        return .yes;
    }

    // Generic numeric profile param range (cols >= 120, rows >= 24, color-depth >= 256, etc.).
    if (getProfileParam(env, name)) |actual_str| {
        const actual_num = parseMediaLengthPoints(actual_str) orelse return .unknown;
        for (comparisons) |cmp| {
            const r = compareDimension(actual_num, cmp.op, cmp.value);
            if (r != .yes) return r;
        }
        return .yes;
    }
    return absentFeature(name);
}

fn compareDimension(actual_opt: ?f64, op: vss_parser.ComparisonOp, raw_target: []const u8) KleeneBool {
    const target = parseMediaLengthPoints(raw_target) orelse return .unknown;
    const actual = actual_opt orelse return .no;
    if (!std.math.isFinite(actual)) return .no;
    const matched = switch (op) {
        .less_than => actual < target,
        .less_than_or_equal => actual <= target,
        .greater_than => actual > target,
        .greater_than_or_equal => actual >= target,
        .equal => @abs(actual - target) < 0.0001,
    };
    return if (matched) .yes else .no;
}

fn parseMediaLengthPoints(raw: []const u8) ?f64 {
    const s = vss_parser.trimAscii(raw);
    if (s.len == 0) return null;

    const Unit = struct { suffix: []const u8, mult: f64 };
    const units = [_]Unit{
        .{ .suffix = "px", .mult = 1.0 },
        .{ .suffix = "pt", .mult = 1.0 },
        .{ .suffix = "dp", .mult = 1.0 },
        .{ .suffix = "rem", .mult = 16.0 },
        .{ .suffix = "em", .mult = 16.0 },
    };
    for (units) |u| {
        if (s.len > u.suffix.len and std.ascii.eqlIgnoreCase(s[s.len - u.suffix.len ..], u.suffix)) {
            const num_part = s[0 .. s.len - u.suffix.len];
            const v = parseFiniteDecimal(num_part) orelse return null;
            return v * u.mult;
        }
    }
    return parseFiniteDecimal(s);
}

fn compareOsVersion(actual_raw: []const u8, op: vss_parser.ComparisonOp, raw_target: []const u8) KleeneBool {
    var actual_buf: [8]u64 = undefined;
    var target_buf: [8]u64 = undefined;
    const actual = parseVersionComponents(actual_raw, &actual_buf) orelse return .unknown;
    const target = parseVersionComponents(raw_target, &target_buf) orelse return .unknown;

    const count = @max(actual.len, target.len);
    var cmp: i8 = 0;
    for (0..count) |i| {
        const a = if (i < actual.len) actual[i] else 0;
        const b = if (i < target.len) target[i] else 0;
        if (a < b) {
            cmp = -1;
            break;
        }
        if (a > b) {
            cmp = 1;
            break;
        }
    }

    const matched = switch (op) {
        .less_than => cmp < 0,
        .less_than_or_equal => cmp <= 0,
        .greater_than => cmp > 0,
        .greater_than_or_equal => cmp >= 0,
        .equal => cmp == 0,
    };
    return if (matched) .yes else .no;
}

fn parseVersionComponents(raw: []const u8, buf: []u64) ?[]const u64 {
    const trimmed = vss_parser.trimAscii(raw);
    if (trimmed.len == 0) return null;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, trimmed, '.');
    while (it.next()) |part| {
        if (part.len == 0 or count >= buf.len) return null;
        for (part) |c| if (c < '0' or c > '9') return null;
        buf[count] = std.fmt.parseInt(u64, part, 10) catch return null;
        count += 1;
    }
    if (count == 0) return null;
    return buf[0..count];
}

pub fn parseFiniteDecimal(raw: []const u8) ?f64 {
    const trimmed = vss_parser.trimAscii(raw);
    if (trimmed.len == 0) return null;
    const unsigned = if (trimmed[0] == '+' or trimmed[0] == '-') trimmed[1..] else trimmed;
    if (unsigned.len == 0) return null;
    if (unsigned.len >= 2 and unsigned[0] == '0' and (unsigned[1] == 'x' or unsigned[1] == 'X')) return null;
    if (!((unsigned[0] >= '0' and unsigned[0] <= '9') or unsigned[0] == '.')) return null;
    for (unsigned) |c| {
        const ok = (c >= '0' and c <= '9') or c == '.' or c == 'e' or c == 'E' or c == '+' or c == '-';
        if (!ok) return null;
    }
    const v = std.fmt.parseFloat(f64, trimmed) catch return null;
    if (!std.math.isFinite(v)) return null;
    return v;
}

// ============================================================================
// Stylesheet Compiler (@import, @layer, Guards)
// ============================================================================

const LayerTreeNode = struct {
    name: []const u8,
    child_indices: std.ArrayList(usize) = .empty,
    child_by_name: std.StringHashMapUnmanaged(usize) = .empty,
};

const CompiledRule = struct {
    selectors: []const vss_parser.ComplexSelector,
    custom_properties: []const vss_parser.CustomPropertyDeclaration,
    statements: []const vss_parser.RuleStatement,
    layer_node_index: usize,
    layer_rank: usize,
    source_order: usize,
    media_guards: []const vss_parser.MediaQueryList,
    supports_guards: []const vss_parser.SupportsCondition,
    /// The address of the stylesheet, or null if the rule is in the page.
    stylesheet: ?[]const u8,
    /// What the client has to prepare an element for that this rule can apply to (see `Preparation`).
    prepared_modifiers: u8 = 0,
};

const GuardedFontFace = struct {
    payload: types.FontFacePayload,
    media_guards: []const vss_parser.MediaQueryList,
    supports_guards: []const vss_parser.SupportsCondition,
};

const StylesheetCompiler = struct {
    aa: Allocator,
    backing_allocator: Allocator,
    active_dialect: []const u8,
    registry: *const std.StringHashMapUnmanaged(StylesheetSource),
    ast_cache: ?*StylesheetAstCache = null,
    policy: ?*const StylePolicy,
    parsed_sheets: std.ArrayList(vss_parser.ParsedStylesheet) = .empty,
    cached_sheets: std.ArrayList(*CachedStylesheet) = .empty,
    total_imports_processed: usize = 0,
    layer_nodes: std.ArrayList(LayerTreeNode) = .empty,
    next_anon_layer_id: usize = 1,
    next_source_order: usize = 0,
    rules: std.ArrayList(CompiledRule) = .empty,
    font_faces: std.ArrayList(GuardedFontFace) = .empty,
    diagnostics: std.ArrayList(vss_parser.Diagnostic) = .empty,

    fn init(
        aa: Allocator,
        backing_allocator: Allocator,
        active_dialect: []const u8,
        registry: *const std.StringHashMapUnmanaged(StylesheetSource),
        ast_cache: ?*StylesheetAstCache,
        policy: ?*const StylePolicy,
    ) Allocator.Error!StylesheetCompiler {
        var c = StylesheetCompiler{
            .aa = aa,
            .backing_allocator = backing_allocator,
            .active_dialect = active_dialect,
            .registry = registry,
            .ast_cache = ast_cache,
            .policy = policy,
        };
        // Node 0 is root (unlayered).
        try c.layer_nodes.append(aa, .{ .name = "" });
        return c;
    }

    fn deinitSheets(self: *StylesheetCompiler) void {
        for (self.parsed_sheets.items) |*s| s.deinit();
        for (self.cached_sheets.items) |cs| cs.release();
    }

    fn registerLayerPath(self: *StylesheetCompiler, path: []const []const u8, under_node: usize) Allocator.Error!usize {
        var current = under_node;
        for (path) |seg| {
            if (self.layer_nodes.items[current].child_by_name.get(seg)) |existing| {
                current = existing;
            } else {
                const new_idx = self.layer_nodes.items.len;
                try self.layer_nodes.append(self.aa, .{ .name = seg });
                try self.layer_nodes.items[current].child_by_name.put(self.aa, seg, new_idx);
                try self.layer_nodes.items[current].child_indices.append(self.aa, new_idx);
                current = new_idx;
            }
        }
        return current;
    }

    fn registerAnonymousLayer(self: *StylesheetCompiler, under_node: usize) Allocator.Error!usize {
        const unique_name = try std.fmt.allocPrint(self.aa, "$anon#{d}", .{self.next_anon_layer_id});
        self.next_anon_layer_id += 1;
        const new_idx = self.layer_nodes.items.len;
        try self.layer_nodes.append(self.aa, .{ .name = unique_name });
        try self.layer_nodes.items[under_node].child_by_name.put(self.aa, unique_name, new_idx);
        try self.layer_nodes.items[under_node].child_indices.append(self.aa, new_idx);
        return new_idx;
    }

    fn lookupRegistry(self: *const StylesheetCompiler, resolved_url: []const u8) ?StylesheetSource {
        if (self.registry.get(resolved_url)) |found| return found;
        // Fallback: if URL is `http(s)://host/path`, try looking up `/path`.
        if (std.mem.indexOf(u8, resolved_url, "://")) |sep| {
            const after = sep + 3;
            if (std.mem.indexOfScalarPos(u8, resolved_url, after, '/')) |slash| {
                const path_only = resolved_url[slash..];
                if (self.registry.get(path_only)) |found| return found;
            }
        }
        return null;
    }

    fn addStylesheet(self: *StylesheetCompiler, sheet: *const StylesheetSource) Allocator.Error!void {
        var import_stack: std.StringHashMapUnmanaged(void) = .empty;
        if (sheet.url.len > 0) {
            const norm_url = (try addresses.normalize(self.aa, sheet.url)) orelse sheet.url;
            try import_stack.put(self.aa, norm_url, {});
        }
        try self.processSource(
            sheet.body,
            if (sheet.url.len > 0) sheet.url else null,
            sheet.is_in_page,
            sheet.content_type,
            0,
            &.{},
            &.{},
            0,
            &import_stack,
        );
    }

    fn processSource(
        self: *StylesheetCompiler,
        body: []const u8,
        url: ?[]const u8,
        is_in_page: bool,
        content_type: ?[]const u8,
        layer_node_index: usize,
        media_guards: []const vss_parser.MediaQueryList,
        supports_guards: []const vss_parser.SupportsCondition,
        import_depth: usize,
        active_import_stack: *std.StringHashMapUnmanaged(void),
    ) Allocator.Error!void {
        if (!isContentTypeCompatible(content_type, self.active_dialect)) {
            const msg = try std.fmt.allocPrint(
                self.aa,
                "Skipped VSS stylesheet with foreign dialect Content-Type '{s}' (active dialect: '{s}').",
                .{ content_type orelse "", self.active_dialect },
            );
            try self.diagnostics.append(self.aa, .{ .severity = .warning, .message = msg });
            return;
        }

        const sheet: *const vss_parser.ParsedStylesheet = if (self.ast_cache) |cache| blk: {
            const cached = try cache.getOrParse(self.backing_allocator, url, body);
            errdefer cached.release();
            try self.cached_sheets.append(self.aa, cached);
            break :blk &cached.parsed;
        } else blk: {
            const parsed = try vss_parser.parseStylesheet(self.aa, body, url);
            try self.parsed_sheets.append(self.aa, parsed);
            break :blk &self.parsed_sheets.items[self.parsed_sheets.items.len - 1];
        };

        for (sheet.diagnostics) |d| {
            try self.diagnostics.append(self.aa, .{
                .severity = d.severity,
                .message = try self.aa.dupe(u8, d.message),
            });
        }

        try self.processItems(
            sheet.items,
            if (is_in_page) null else url,
            layer_node_index,
            media_guards,
            supports_guards,
            import_depth,
            active_import_stack,
        );
    }

    fn processItems(
        self: *StylesheetCompiler,
        root_items: []const vss_parser.StylesheetItem,
        stylesheet: ?[]const u8,
        root_layer: usize,
        root_media: []const vss_parser.MediaQueryList,
        root_supports: []const vss_parser.SupportsCondition,
        import_depth: usize,
        active_import_stack: *std.StringHashMapUnmanaged(void),
    ) Allocator.Error!void {
        const Frame = struct {
            items: []const vss_parser.StylesheetItem,
            cursor: usize,
            layer_node_index: usize,
            media_guards: []const vss_parser.MediaQueryList,
            supports_guards: []const vss_parser.SupportsCondition,
        };

        var stack: std.ArrayList(Frame) = .empty;
        try stack.append(self.aa, .{
            .items = root_items,
            .cursor = 0,
            .layer_node_index = root_layer,
            .media_guards = root_media,
            .supports_guards = root_supports,
        });

        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            if (top.cursor >= top.items.len) {
                _ = stack.pop();
                continue;
            }
            const item = top.items[top.cursor];
            top.cursor += 1;
            const cur_layer = top.layer_node_index;
            const cur_media = top.media_guards;
            const cur_supports = top.supports_guards;

            switch (item) {
                .layer_statement => |paths| {
                    for (paths) |p| {
                        _ = try self.registerLayerPath(p, cur_layer);
                    }
                },
                .layer_block => |lb| {
                    const child_layer = switch (lb.target) {
                        .named => |p| try self.registerLayerPath(p, cur_layer),
                        .anonymous => try self.registerAnonymousLayer(cur_layer),
                    };
                    try stack.append(self.aa, .{
                        .items = lb.items,
                        .cursor = 0,
                        .layer_node_index = child_layer,
                        .media_guards = cur_media,
                        .supports_guards = cur_supports,
                    });
                },
                .media_block => |mb| {
                    const next_media = try self.aa.alloc(vss_parser.MediaQueryList, cur_media.len + 1);
                    @memcpy(next_media[0..cur_media.len], cur_media);
                    next_media[cur_media.len] = mb.query;
                    try stack.append(self.aa, .{
                        .items = mb.items,
                        .cursor = 0,
                        .layer_node_index = cur_layer,
                        .media_guards = next_media,
                        .supports_guards = cur_supports,
                    });
                },
                .supports_block => |sb| {
                    const next_supports = try self.aa.alloc(vss_parser.SupportsCondition, cur_supports.len + 1);
                    @memcpy(next_supports[0..cur_supports.len], cur_supports);
                    next_supports[cur_supports.len] = sb.condition;
                    try stack.append(self.aa, .{
                        .items = sb.items,
                        .cursor = 0,
                        .layer_node_index = cur_layer,
                        .media_guards = cur_media,
                        .supports_guards = next_supports,
                    });
                },
                .font_face => |ff| {
                    try self.font_faces.append(self.aa, .{
                        .payload = ff,
                        .media_guards = cur_media,
                        .supports_guards = cur_supports,
                    });
                },
                .style_rule => |rule| {
                    const order = self.next_source_order;
                    self.next_source_order += 1;
                    try self.rules.append(self.aa, .{
                        .selectors = rule.selectors,
                        .custom_properties = rule.custom_properties,
                        .statements = rule.statements,
                        .layer_node_index = cur_layer,
                        .layer_rank = 0,
                        .source_order = order,
                        .media_guards = cur_media,
                        .supports_guards = cur_supports,
                        .stylesheet = stylesheet,
                    });
                },
                .import_rule => |imp| {
                    const resolved_url = imp.resolved_url orelse {
                        const msg = try std.fmt.allocPrint(self.aa, "Skipped @import with invalid URL '{s}'.", .{imp.raw_url});
                        try self.diagnostics.append(self.aa, .{ .severity = .warning, .message = msg });
                        continue;
                    };

                    // Register declared import layer upfront per CSS Cascade 5.
                    const import_layer_idx: usize = if (imp.layer) |layer_target| switch (layer_target) {
                        .named => |p| try self.registerLayerPath(p, cur_layer),
                        .anonymous => try self.registerAnonymousLayer(cur_layer),
                    } else cur_layer;

                    if (import_depth >= vss_parser.MAX_IMPORT_DEPTH) {
                        const msg = try std.fmt.allocPrint(
                            self.aa,
                            "Exceeded maximum @import depth ({d}) importing '{s}'.",
                            .{ vss_parser.MAX_IMPORT_DEPTH, resolved_url },
                        );
                        try self.diagnostics.append(self.aa, .{ .severity = .warning, .message = msg });
                        continue;
                    }

                    if (self.total_imports_processed >= vss_parser.MAX_TOTAL_IMPORTS) {
                        const msg = try std.fmt.allocPrint(
                            self.aa,
                            "Exceeded maximum total @import count ({d}) importing '{s}'.",
                            .{ vss_parser.MAX_TOTAL_IMPORTS, resolved_url },
                        );
                        try self.diagnostics.append(self.aa, .{ .severity = .warning, .message = msg });
                        continue;
                    }

                    if (active_import_stack.contains(resolved_url)) {
                        const msg = try std.fmt.allocPrint(
                            self.aa,
                            "Detected @import cycle involving '{s}'; skipping.",
                            .{resolved_url},
                        );
                        try self.diagnostics.append(self.aa, .{ .severity = .warning, .message = msg });
                        continue;
                    }

                    if (self.policy) |policy| if (try policy.findRefusalOfAddress(self.aa, resolved_url, null)) |refusal| {
                        const message = try refusal.explainAddress(self.aa, resolved_url);
                        try self.diagnostics.append(self.aa, .{ .severity = .@"error", .message = message });
                        continue;
                    };
                    const imported = self.lookupRegistry(resolved_url) orelse continue;
                    self.total_imports_processed += 1;

                    const next_media = if (imp.media_query) |mq| blk: {
                        const m = try self.aa.alloc(vss_parser.MediaQueryList, cur_media.len + 1);
                        @memcpy(m[0..cur_media.len], cur_media);
                        m[cur_media.len] = mq;
                        break :blk m;
                    } else cur_media;

                    const next_supports = if (imp.supports_condition) |sc| blk: {
                        const s = try self.aa.alloc(vss_parser.SupportsCondition, cur_supports.len + 1);
                        @memcpy(s[0..cur_supports.len], cur_supports);
                        s[cur_supports.len] = sc;
                        break :blk s;
                    } else cur_supports;

                    try active_import_stack.put(self.aa, resolved_url, {});
                    defer _ = active_import_stack.remove(resolved_url);

                    try self.processSource(
                        imported.body,
                        resolved_url,
                        false,
                        imported.content_type,
                        import_layer_idx,
                        next_media,
                        next_supports,
                        import_depth + 1,
                        active_import_stack,
                    );
                },
            }
        }
    }

    /// Iterative post-order traversal of layer tree assigns CSS Cascade 5 layer ranks:
    /// sublayers rank lower than parent layer, root (unlayered, index 0) ranks highest.
    fn assignLayerRanks(self: *StylesheetCompiler) Allocator.Error!void {
        const rank_by_node = try self.aa.alloc(usize, self.layer_nodes.items.len);
        @memset(rank_by_node, 0);

        const Entry = struct { node_idx: usize, expanded: bool };
        var stack: std.ArrayList(Entry) = .empty;
        try stack.append(self.aa, .{ .node_idx = 0, .expanded = false });
        var next_rank: usize = 0;

        while (stack.items.len > 0) {
            const e = stack.pop().?;
            if (e.expanded) {
                rank_by_node[e.node_idx] = next_rank;
                next_rank += 1;
            } else {
                try stack.append(self.aa, .{ .node_idx = e.node_idx, .expanded = true });
                const children = self.layer_nodes.items[e.node_idx].child_indices.items;
                var i = children.len;
                while (i > 0) {
                    i -= 1;
                    try stack.append(self.aa, .{ .node_idx = children[i], .expanded = false });
                }
            }
        }

        for (self.rules.items) |*r| {
            r.layer_rank = rank_by_node[r.layer_node_index];
        }
    }
};

// ============================================================================
// Iterative Flat DOM Arena & Selector Indexing
// ============================================================================

const FlatNode = struct {
    node: *const types.SubtreeNode,
    parent_index: ?usize,
    element_child_indices: std.ArrayList(usize) = .empty,
    prev_element_sibling: ?usize = null,
    next_element_sibling: ?usize = null,
    element_child_position: usize = 0,
    parent_element_child_count: usize = 0,
    class_tokens: []const []const u8 = &.{},
    id_attr: ?[]const u8 = null,
    slot_attr: ?[]const u8 = null,
    /// The `style` attribute, if the server of the page allows it
    style: ?[]const u8 = null,
    is_empty_element: bool = false,
    in_inert_subtree: bool = false,
    in_template: bool = false,
    is_shell: bool = false,
    has_focused_descendant: bool = false,
    /// What the manifest says about this element
    spec: ?*const types.ElementDefinitionSpec = null,
    /// What it is in a form
    kind: ?form_checks.Kind = null,
    disabled: enum { no, by_an_element_around, itself } = .no,
    /// The next three are only there if a rule asks for a right or a wrong value, or for the default button. This one is for forms
    /// and their controls.
    checks: ?*Checks = null,
    /// The form of a control
    form: ?usize = null,
    /// The controls of a form
    controls: std.ArrayList(usize) = .empty,
    /// The attributes with a password, or with the value of a hidden element. Stylesheets do not see them.
    secret_attributes: []const []const u8 = &.{},
    own_custom_props: std.StringHashMapUnmanaged(CustomProperty) = .empty,
    custom_prop_chain_prev: ?usize = null,
};

/// The attributes that no stylesheet may see (VSS 8.3).
fn secretAttributes(node: *const types.SubtreeNode, spec: *const types.ElementDefinitionSpec) []const []const u8 {
    return if (vml_parser.hasSecretValue(spec, NodeAttributes{ .node = node })) spec.valueNames() else &.{};
}

fn isMetadataTag(tag_name: []const u8) bool {
    // Strictly exact lowercase VML metadata/inert tags (NEVER eqlIgnoreCase, so PascalCase
    // UI components like <Link> and <Title> receive full VSS styles).
    return std.mem.eql(u8, tag_name, "head") or
        std.mem.eql(u8, tag_name, "link") or
        std.mem.eql(u8, tag_name, "meta") or
        std.mem.eql(u8, tag_name, "title") or
        std.mem.eql(u8, tag_name, "script") or
        std.mem.eql(u8, tag_name, "style") or
        std.mem.eql(u8, tag_name, "template");
}

/// Flattens `root` iteratively in document pre-order (parent index ALWAYS < child index).
/// Safe for 2,000+ deep DOM trees with zero recursion.
fn flattenTreeIteratively(
    aa: Allocator,
    root: *const types.SubtreeNode,
    opts: *const ResolveOptions,
) Allocator.Error![]FlatNode {
    var flat: std.ArrayList(FlatNode) = .empty;
    var seen_ids: std.AutoHashMapUnmanaged(types.NodeID, void) = .empty;

    const Frame = struct {
        node: *const types.SubtreeNode,
        parent_idx: ?usize,
        parent_inert: bool,
        in_template: bool = false,
        is_shell: bool = false,
    };
    var stack: std.ArrayList(Frame) = .empty;
    const outermost = opts.shell orelse opts.body orelse root;
    try stack.append(aa, .{ .node = outermost, .parent_idx = null, .parent_inert = false, .is_shell = outermost != root });

    while (stack.items.len > 0) {
        const frame = stack.pop().?;
        const node = frame.node;
        // A page can use the IDs of its shell again, because the client does not know them.
        if (!frame.is_shell) {
            const gop = try seen_ids.getOrPut(aa, node.id);
            if (gop.found_existing) continue;
        }

        // What was taken out of this node.
        const inner: ?*const types.SubtreeNode = if (node == opts.shell)
            opts.body orelse root
        else if (node == opts.body)
            root
        else
            null;
        const children = if (node == opts.body) &.{} else node.children;

        const my_idx = flat.items.len;
        const is_meta = (node.kind == .element and isMetadataTag(node.tag_name));
        const is_inert = frame.parent_inert or node.kind == .template or is_meta;

        // Parse class tokens
        var class_tokens: []const []const u8 = &.{};
        if (node.getAttribute("class")) |raw_class| {
            if (raw_class.len > 0) {
                var tok_list: std.ArrayList([]const u8) = .empty;
                var it = std.mem.tokenizeAny(u8, raw_class, " \t\n\r\x0C");
                while (it.next()) |tok| try tok_list.append(aa, tok);
                class_tokens = try tok_list.toOwnedSlice(aa);
            }
        }

        const id_attr: ?[]const u8 = if (node.getAttribute("id")) |v| (if (v.len > 0) v else null) else null;
        const slot_attr: ?[]const u8 = if (node.getAttribute("template")) |v| (if (v.len > 0) v else null) else null;
        const style = node.getAttribute("style");
        const is_allowed = style == null or opts.policy == null or opts.policy.?.findRefusalOfOwn(.{ .attribute = style.? }) == null;

        var is_empty = false;
        if (node.kind == .element) {
            is_empty = inner == null;
            for (children) |*child| {
                if (child.kind == .comment or (child.kind == .text and child.text_value.len == 0)) {
                    continue;
                }
                is_empty = false;
                break;
            }
        }

        const spec = if (opts.elements) |known| known.lookup(node.tag_name) else null;
        const attributes = NodeAttributes{ .node = node };
        const is_disabled = (node.interaction_states & types.InteractionStates.disabled) != 0 or vml_parser.isDisabled(spec, attributes);
        const is_in_disabled = if (frame.parent_idx) |parent| flat.items[parent].disabled != .no else false;
        try flat.append(aa, .{
            .node = node,
            .parent_index = frame.parent_idx,
            .class_tokens = class_tokens,
            .id_attr = id_attr,
            .slot_attr = slot_attr,
            .style = if (is_allowed) style else null,
            .is_empty_element = is_empty,
            .in_inert_subtree = is_inert,
            .in_template = frame.in_template,
            .is_shell = frame.is_shell,
            .spec = spec,
            .kind = if (node.kind == .element) try .of(aa, opts.elements, spec, attributes) else null,
            .disabled = if (is_disabled) .itself else if (is_in_disabled) .by_an_element_around else .no,
            .secret_attributes = if (spec) |known| secretAttributes(node, known) else &.{},
        });

        if (frame.parent_idx) |pidx| {
            if (node.kind == .element) {
                const siblings = &flat.items[pidx].element_child_indices;
                if (siblings.items.len > 0) {
                    const last_sib = siblings.items[siblings.items.len - 1];
                    flat.items[last_sib].next_element_sibling = my_idx;
                    flat.items[my_idx].prev_element_sibling = last_sib;
                }
                try siblings.append(aa, my_idx);
            }
        }

        if (inner) |taken| try stack.append(aa, .{ .node = taken, .parent_idx = my_idx, .parent_inert = is_inert, .is_shell = taken != root });
        var ci = children.len;
        while (ci > 0) {
            ci -= 1;
            try stack.append(aa, .{
                .node = &children[ci],
                .parent_idx = my_idx,
                .parent_inert = is_inert,
                .in_template = frame.in_template or node.kind == .template,
                .is_shell = frame.is_shell,
            });
        }
    }

    // Populate 1-based element child positions & counts.
    for (flat.items) |*fn_item| {
        if (fn_item.node.kind != .element or fn_item.element_child_indices.items.len == 0) continue;
        const total = fn_item.element_child_indices.items.len;
        for (fn_item.element_child_indices.items, 0..) |child_idx, offset| {
            flat.items[child_idx].element_child_position = offset + 1;
            flat.items[child_idx].parent_element_child_count = total;
        }
    }

    return flat.toOwnedSlice(aa);
}

/// Whether the values of the controls are right (§5.1). It is worked out when a selector needs it.
const Checks = struct {
    patterns: Patterns,
    /// For each node, or null as long as nobody has asked
    known: []?Validity,
};

const Validity = enum { never_checked, right, wrong };

/// Finds the controls of each form: those inside it, and those that name it with `form`.
fn connectForms(aa: Allocator, flat: []FlatNode, checks: *Checks) Allocator.Error!void {
    var first_with_id: std.StringHashMapUnmanaged(usize) = .empty;
    for (flat, 0..) |*fn_node, idx| {
        if (fn_node.node.kind != .element or fn_node.in_template or fn_node.is_shell) continue;
        if (fn_node.id_attr) |name| _ = try first_with_id.getOrPutValue(aa, name, idx);
    }
    const form_around = try aa.alloc(?usize, flat.len);
    for (flat, form_around, 0..) |*fn_node, *around, idx| {
        around.* = if (fn_node.parent_index) |parent| (if (flat[parent].kind == .form) parent else form_around[parent]) else null;
        if (fn_node.kind == null or fn_node.in_template) continue;
        fn_node.checks = checks;
        if (fn_node.kind == .form) continue;
        const form = (if (fn_node.node.getAttribute("form")) |name| first_with_id.get(name) else around.*) orelse continue;
        if (flat[form].kind != .form) continue;
        fn_node.form = form;
        try flat[form].controls.append(aa, idx);
    }
}

/// A form is wrong if one of its controls is.
fn validityOf(aa: Allocator, idx: usize, flat: []const FlatNode) Allocator.Error!Validity {
    const fn_node = &flat[idx];
    const checks = fn_node.checks orelse return .never_checked;
    if (checks.known[idx]) |validity| return validity;
    const validity: Validity = if (fn_node.kind != .form)
        try checkControl(aa, fn_node, checks)
    else for (fn_node.controls.items) |control| {
        if (try validityOf(aa, control, flat) == .wrong) break .wrong;
    } else .right;
    checks.known[idx] = validity;
    return validity;
}

fn checkedControl(fn_node: *const FlatNode) form_checks.Control {
    const node = fn_node.node;
    return .{
        .kind = fn_node.kind.?,
        .spec = fn_node.spec,
        .state = node.control_state,
        .is_disabled = isNodeDisabled(fn_node),
        .is_typed = node.marks.is_typed,
        .has_files = node.marks.has_files,
    };
}

fn checkControl(aa: Allocator, fn_node: *const FlatNode, checks: *Checks) Allocator.Error!Validity {
    const node = fn_node.node;
    const attributes = NodeAttributes{ .node = node };
    const control = checkedControl(fn_node);
    if (!form_checks.isChecked(control, attributes)) return .never_checked;
    if (node.marks.has_custom_error) return .wrong;
    const result = try form_checks.check(aa, control, attributes, &checks.patterns);
    return if (result.first() == null) .right else .wrong;
}

const IndexedSelectorRef = struct {
    rule_idx: usize,
    selector_idx: usize,
};

const IndexKey = union(enum) {
    id: []const u8,
    class_name: []const u8,
    tag: []const u8,
    slot: []const u8,
    universal,
};

const RuleIndex = struct {
    by_id: std.StringHashMapUnmanaged(std.ArrayList(IndexedSelectorRef)) = .empty,
    by_class: std.StringHashMapUnmanaged(std.ArrayList(IndexedSelectorRef)) = .empty,
    by_tag: std.StringHashMapUnmanaged(std.ArrayList(IndexedSelectorRef)) = .empty,
    by_slot: std.StringHashMapUnmanaged(std.ArrayList(IndexedSelectorRef)) = .empty,
    universal: std.ArrayList(IndexedSelectorRef) = .empty,

    fn build(aa: Allocator, rules: []const CompiledRule) Allocator.Error!RuleIndex {
        var idx = RuleIndex{};
        for (rules, 0..) |rule, r_idx| {
            for (rule.selectors, 0..) |sel, s_idx| {
                const ref = IndexedSelectorRef{ .rule_idx = r_idx, .selector_idx = s_idx };
                var keys: std.ArrayList(IndexKey) = .empty;
                try extractKeys(aa, sel.rightmostCompound(), 0, &keys);
                if (keys.items.len == 0) {
                    try idx.universal.append(aa, ref);
                } else {
                    for (keys.items) |k| {
                        switch (k) {
                            .id => |v| try appendBucket(aa, &idx.by_id, v, ref),
                            .class_name => |v| try appendBucket(aa, &idx.by_class, v, ref),
                            .tag => |v| try appendBucket(aa, &idx.by_tag, v, ref),
                            .slot => |v| try appendBucket(aa, &idx.by_slot, v, ref),
                            .universal => try idx.universal.append(aa, ref),
                        }
                    }
                }
            }
        }
        return idx;
    }

    fn appendBucket(
        aa: Allocator,
        map: *std.StringHashMapUnmanaged(std.ArrayList(IndexedSelectorRef)),
        key: []const u8,
        ref: IndexedSelectorRef,
    ) Allocator.Error!void {
        const gop = try map.getOrPut(aa, key);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(aa, ref);
    }

    fn extractKeys(
        aa: Allocator,
        compound: vss_parser.CompoundSelector,
        depth: usize,
        out: *std.ArrayList(IndexKey),
    ) Allocator.Error!void {
        if (compound.pseudo_element) |pe| {
            switch (pe) {
                .slot => |slot_name| {
                    try out.append(aa, .{ .slot = slot_name });
                    return;
                },
            }
        }
        for (compound.simples) |simple| {
            if (simple == .id) {
                try out.append(aa, .{ .id = simple.id });
                return;
            }
        }
        for (compound.simples) |simple| {
            if (simple == .class_name) {
                try out.append(aa, .{ .class_name = simple.class_name });
                return;
            }
        }
        for (compound.simples) |simple| {
            if (simple == .type_name) {
                try out.append(aa, .{ .tag = simple.type_name });
                return;
            }
        }
        if (depth < 4) {
            for (compound.simples) |simple| {
                if (simple == .pseudo_class) {
                    const list: ?[]const vss_parser.ComplexSelector = switch (simple.pseudo_class) {
                        .is_selectors => |l| l,
                        .where_selectors => |l| l,
                        else => null,
                    };
                    if (list) |branches| {
                        if (branches.len > 0) {
                            var collected: std.ArrayList(IndexKey) = .empty;
                            var all_specific = true;
                            for (branches) |branch| {
                                var b_keys: std.ArrayList(IndexKey) = .empty;
                                try extractKeys(aa, branch.rightmostCompound(), depth + 1, &b_keys);
                                if (b_keys.items.len == 0) {
                                    all_specific = false;
                                    break;
                                }
                                for (b_keys.items) |bk| {
                                    if (bk == .universal) {
                                        all_specific = false;
                                        break;
                                    }
                                    try collected.append(aa, bk);
                                }
                                if (!all_specific or collected.items.len > 16) {
                                    all_specific = false;
                                    break;
                                }
                            }
                            if (all_specific and collected.items.len > 0) {
                                try out.appendSlice(aa, collected.items);
                                return;
                            }
                        }
                    }
                }
            }
        }
        try out.append(aa, .universal);
    }
};

// ============================================================================
// Iterative Selector Matching (§5)
// ============================================================================

/// In which states of the page a selector has to match. The states are what the user can change without a script:
/// where the pointer and the focus are, and what the controls hold.
const When = enum {
    now,
    sometimes,
    always,

    /// For the selectors in `:not()`.
    fn negated(self: When) When {
        return switch (self) {
            .now => .now,
            .sometimes => .always,
            .always => .sometimes,
        };
    }

    fn holds(self: When, holds_now: bool) bool {
        return switch (self) {
            .now => holds_now,
            .sometimes => true,
            .always => false,
        };
    }
};

fn matchesComplexSelector(
    aa: Allocator,
    selector: vss_parser.ComplexSelector,
    target_idx: usize,
    flat: []const FlatNode,
    when: When,
) Allocator.Error!bool {
    const target = &flat[target_idx];
    if (target.node.kind != .element) return false;

    const rightmost = selector.rightmostCompound();
    var match_start_idx = target_idx;
    if (rightmost.pseudo_element) |pe| {
        switch (pe) {
            .slot => |slot_name| {
                const actual_slot = target.slot_attr orelse return false;
                if (!std.mem.eql(u8, actual_slot, slot_name)) return false;
                if (rightmost.simples.len == 0 and selector.tail.len == 0) return true;
                const host_idx = target.parent_index orelse return false;
                if (flat[host_idx].node.kind != .element) return false;
                match_start_idx = host_idx;
            },
        }
    }

    const part_count = selector.tail.len + 1;
    if (part_count == 1) {
        return matchesCompoundSimples(aa, selector.head.simples, match_start_idx, flat, when);
    }

    const last_compound = selector.tail[selector.tail.len - 1].compound;
    if (!(try matchesCompoundSimples(aa, last_compound.simples, match_start_idx, flat, when))) {
        return false;
    }

    // Iterative backtracking stack across combinators (zero DOM-depth recursion).
    const State = struct { node_idx: usize, part_idx: usize };
    var stack: std.ArrayList(State) = .empty;
    var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
    try stack.append(aa, .{ .node_idx = match_start_idx, .part_idx = part_count - 1 });

    while (stack.items.len > 0) {
        const cur = stack.pop().?;
        if (cur.part_idx == 0) return true;

        const prev_part_idx = cur.part_idx - 1;
        const prev_compound = if (prev_part_idx == 0) selector.head else selector.tail[prev_part_idx - 1].compound;
        const combinator = selector.tail[cur.part_idx - 1].combinator;

        switch (combinator) {
            .child => {
                if (flat[cur.node_idx].parent_index) |parent_idx| {
                    if (flat[parent_idx].node.kind == .element and
                        try matchesCompoundSimples(aa, prev_compound.simples, parent_idx, flat, when))
                    {
                        if (prev_part_idx == 0) return true;
                        const key = (@as(u64, parent_idx) << 16) | (@as(u64, prev_part_idx) & 0xFFFF);
                        const gop = try visited.getOrPut(aa, key);
                        if (!gop.found_existing) {
                            try stack.append(aa, .{ .node_idx = parent_idx, .part_idx = prev_part_idx });
                        }
                    }
                }
            },
            .descendant => {
                var anc = flat[cur.node_idx].parent_index;
                while (anc) |anc_idx| {
                    if (flat[anc_idx].node.kind == .element and
                        try matchesCompoundSimples(aa, prev_compound.simples, anc_idx, flat, when))
                    {
                        if (prev_part_idx == 0) return true;
                        const key = (@as(u64, anc_idx) << 16) | (@as(u64, prev_part_idx) & 0xFFFF);
                        const gop = try visited.getOrPut(aa, key);
                        if (!gop.found_existing) {
                            try stack.append(aa, .{ .node_idx = anc_idx, .part_idx = prev_part_idx });
                        }
                    }
                    anc = flat[anc_idx].parent_index;
                }
            },
            .next_sibling => {
                if (flat[cur.node_idx].prev_element_sibling) |prev_sib| {
                    if (try matchesCompoundSimples(aa, prev_compound.simples, prev_sib, flat, when)) {
                        if (prev_part_idx == 0) return true;
                        const key = (@as(u64, prev_sib) << 16) | (@as(u64, prev_part_idx) & 0xFFFF);
                        const gop = try visited.getOrPut(aa, key);
                        if (!gop.found_existing) {
                            try stack.append(aa, .{ .node_idx = prev_sib, .part_idx = prev_part_idx });
                        }
                    }
                }
            },
            .subsequent_sibling => {
                var sib = flat[cur.node_idx].prev_element_sibling;
                while (sib) |sib_idx| {
                    if (try matchesCompoundSimples(aa, prev_compound.simples, sib_idx, flat, when)) {
                        if (prev_part_idx == 0) return true;
                        const key = (@as(u64, sib_idx) << 16) | (@as(u64, prev_part_idx) & 0xFFFF);
                        const gop = try visited.getOrPut(aa, key);
                        if (!gop.found_existing) {
                            try stack.append(aa, .{ .node_idx = sib_idx, .part_idx = prev_part_idx });
                        }
                    }
                    sib = flat[sib_idx].prev_element_sibling;
                }
            },
        }
    }

    return false;
}

fn matchesCompoundSimples(
    aa: Allocator,
    simples: []const vss_parser.SimpleSelector,
    idx: usize,
    flat: []const FlatNode,
    when: When,
) Allocator.Error!bool {
    const fn_node = &flat[idx];
    if (fn_node.node.kind != .element) return false;

    for (simples) |simple| {
        switch (simple) {
            .universal => {},
            .nesting_parent => return false,
            .type_name => |tag| {
                if (!std.mem.eql(u8, fn_node.node.tag_name, tag)) return false;
            },
            .class_name => |cls| {
                var found = false;
                for (fn_node.class_tokens) |tok| {
                    if (std.mem.eql(u8, tok, cls)) {
                        found = true;
                        break;
                    }
                }
                if (!found) return false;
            },
            .id => |id_val| {
                const actual = fn_node.id_attr orelse return false;
                if (!std.mem.eql(u8, actual, id_val)) return false;
            },
            .attribute => |attr| {
                if (!matchesAttribute(fn_node, attr)) return false;
            },
            .pseudo_class => |pc| {
                if (!(try matchesPseudoClass(aa, pc, idx, flat, when))) return false;
            },
        }
    }
    return true;
}

fn strEqWithSensitivity(a: []const u8, b: []const u8, sens: vss_parser.AttributeCaseSensitivity) bool {
    return switch (sens) {
        .sensitive => std.mem.eql(u8, a, b),
        .insensitive => std.ascii.eqlIgnoreCase(a, b),
    };
}

fn startsWithSensitivity(haystack: []const u8, needle: []const u8, sens: vss_parser.AttributeCaseSensitivity) bool {
    if (needle.len > haystack.len) return false;
    return strEqWithSensitivity(haystack[0..needle.len], needle, sens);
}

fn endsWithSensitivity(haystack: []const u8, needle: []const u8, sens: vss_parser.AttributeCaseSensitivity) bool {
    if (needle.len > haystack.len) return false;
    return strEqWithSensitivity(haystack[haystack.len - needle.len ..], needle, sens);
}

fn containsSensitivity(haystack: []const u8, needle: []const u8, sens: vss_parser.AttributeCaseSensitivity) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    if (sens == .sensitive) return std.mem.indexOf(u8, haystack, needle) != null;
    const limit = haystack.len - needle.len + 1;
    for (0..limit) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// The attribute as a stylesheet sees it. Secrets do not exist for it (§8.3).
fn visibleAttribute(fn_node: *const FlatNode, name: []const u8) ?[]const u8 {
    const node = fn_node.node;
    if (std.mem.eql(u8, name, "nonce")) return null;
    if (std.mem.eql(u8, node.tag_name, "meta") and std.mem.eql(u8, name, "content")) return null;
    for (fn_node.secret_attributes) |secret| {
        if (std.mem.eql(u8, name, secret)) return null;
    }
    return node.getAttribute(name);
}

fn matchesAttribute(fn_node: *const FlatNode, attr: vss_parser.AttributeSelector) bool {
    // Exact case-sensitive attribute name lookup (§5.1).
    const raw_actual = visibleAttribute(fn_node, attr.name) orelse return false;
    if (attr.op == .exists) return true;
    const target = attr.value orelse return false;

    return switch (attr.op) {
        .exists => true,
        .equals => strEqWithSensitivity(raw_actual, target, attr.case_sensitivity),
        .includes => blk: {
            if (target.len == 0) break :blk false;
            for (target) |c| if (vss_parser.isAsciiWhitespace(c)) break :blk false;
            var it = std.mem.tokenizeAny(u8, raw_actual, " \t\n\r\x0C");
            while (it.next()) |tok| {
                if (strEqWithSensitivity(tok, target, attr.case_sensitivity)) break :blk true;
            }
            break :blk false;
        },
        .dash_match => blk: {
            if (strEqWithSensitivity(raw_actual, target, attr.case_sensitivity)) break :blk true;
            if (raw_actual.len > target.len and
                raw_actual[target.len] == '-' and
                startsWithSensitivity(raw_actual, target, attr.case_sensitivity))
            {
                break :blk true;
            }
            break :blk false;
        },
        .prefix => target.len > 0 and startsWithSensitivity(raw_actual, target, attr.case_sensitivity),
        .suffix => target.len > 0 and endsWithSensitivity(raw_actual, target, attr.case_sensitivity),
        .substring => target.len > 0 and containsSensitivity(raw_actual, target, attr.case_sensitivity),
    };
}

/// The attributes of a node, as the parser reads them.
const NodeAttributes = struct {
    node: *const types.SubtreeNode,

    pub fn get(self: NodeAttributes, name: []const u8) ?[]const u8 {
        return self.node.getAttribute(name);
    }
};

fn hasState(fn_node: *const FlatNode, state: types.ElementState) bool {
    return vml_parser.hasState(fn_node.spec, NodeAttributes{ .node = fn_node.node }, state);
}

/// Of all elements inside a disabled one, only the controls are disabled, too.
fn isNodeDisabled(fn_node: *const FlatNode) bool {
    return switch (fn_node.disabled) {
        .no => false,
        .by_an_element_around => fn_node.kind != null and fn_node.kind != .form,
        .itself => true,
    };
}

fn matchesAny(
    aa: Allocator,
    selectors: []const vss_parser.ComplexSelector,
    idx: usize,
    flat: []const FlatNode,
    when: When,
) Allocator.Error!bool {
    for (selectors) |s| {
        if (try matchesComplexSelector(aa, s, idx, flat, when)) return true;
    }
    return false;
}

const Direction = enum { from_start, from_end };

/// `:nth-child(An+B of S)` and `:nth-last-child(An+B of S)`.
fn matchesNthOf(
    aa: Allocator,
    expr: vss_parser.NthExpression,
    selectors: []const vss_parser.ComplexSelector,
    direction: Direction,
    idx: usize,
    flat: []const FlatNode,
    when: When,
) Allocator.Error!bool {
    const pidx = flat[idx].parent_index orelse return false;
    if (flat[pidx].node.kind != .element) return false;
    if (!(try matchesAny(aa, selectors, idx, flat, when))) return false;

    // In another state, other siblings count.
    const fewest = try countSiblings(aa, selectors, direction, idx, flat, if (when == .now) .now else .always);
    const most = if (when == .now) fewest else try countSiblings(aa, selectors, direction, idx, flat, .sometimes);
    for (fewest..most + 1) |count| {
        const matches = expr.matches(count + 1);
        if (matches != (when == .always)) return matches;
    }
    return when == .always;
}

/// How many of the siblings before (or after) this element match one of `selectors`.
fn countSiblings(
    aa: Allocator,
    selectors: []const vss_parser.ComplexSelector,
    direction: Direction,
    idx: usize,
    flat: []const FlatNode,
    when: When,
) Allocator.Error!usize {
    var count: usize = 0;
    var cur = idx;
    while (switch (direction) {
        .from_start => flat[cur].prev_element_sibling,
        .from_end => flat[cur].next_element_sibling,
    }) |sibling| : (cur = sibling) {
        if (try matchesAny(aa, selectors, sibling, flat, when)) count += 1;
    }
    return count;
}

fn matchesPseudoClass(
    aa: Allocator,
    pc: vss_parser.PseudoClass,
    idx: usize,
    flat: []const FlatNode,
    when: When,
) Allocator.Error!bool {
    const fn_node = &flat[idx];
    const node = fn_node.node;

    return switch (pc) {
        // Also the first element that the client gets, because it does not get <vml>.
        .root => if (fn_node.parent_index) |pidx|
            flat[pidx].node.kind == .document or (flat[pidx].is_shell and !fn_node.is_shell)
        else
            true,
        .first_child => fn_node.element_child_position == 1,
        .last_child => fn_node.element_child_position > 0 and fn_node.element_child_position == fn_node.parent_element_child_count,
        .only_child => fn_node.element_child_position == 1 and fn_node.parent_element_child_count == 1,
        .nth_child => |expr| if (expr.of_selectors) |of_list|
            try matchesNthOf(aa, expr, of_list, .from_start, idx, flat, when)
        else
            expr.matches(fn_node.element_child_position),
        .nth_last_child => |expr| if (expr.of_selectors) |of_list|
            try matchesNthOf(aa, expr, of_list, .from_end, idx, flat, when)
        else
            fn_node.element_child_position > 0 and
                expr.matches(fn_node.parent_element_child_count - fn_node.element_child_position + 1),
        .empty => fn_node.is_empty_element,
        .hover => when.holds((node.interaction_states & types.InteractionStates.hover) != 0),
        .active => when.holds((node.interaction_states & types.InteractionStates.active) != 0),
        .focus => when.holds((node.interaction_states & types.InteractionStates.focus) != 0),
        .focus_visible => when.holds((node.interaction_states & types.InteractionStates.focus_visible) != 0),
        .focus_within => when.holds((node.interaction_states & types.InteractionStates.focus) != 0 or fn_node.has_focused_descendant),
        .disabled => when.holds(isNodeDisabled(fn_node)),
        .enabled => when.holds(!isNodeDisabled(fn_node)),
        .checked => blk: {
            if (when != .now) break :blk when.holds(false);
            if ((node.interaction_states & types.InteractionStates.checked) != 0) break :blk true;
            if (node.control_state == .checked) break :blk node.control_state.checked;
            break :blk hasState(fn_node, .checked) or hasState(fn_node, .selected);
        },
        .placeholder_shown => blk: {
            if (node.control_state != .text or !hasState(fn_node, .placeholder)) break :blk false;
            break :blk when.holds(node.control_state.text.value.len == 0);
        },
        .target => when.holds(node.marks.is_target),
        .required, .optional => blk: {
            const kind = fn_node.kind orelse break :blk false;
            if (!form_checks.canBeRequired(kind, fn_node.spec)) break :blk false;
            break :blk form_checks.isRequired(kind, fn_node.spec, NodeAttributes{ .node = node }) == (pc == .required);
        },
        .valid, .invalid => blk: {
            const validity = try validityOf(aa, idx, flat);
            break :blk validity != .never_checked and when.holds((validity == .right) == (pc == .valid));
        },
        .user_valid, .user_invalid => blk: {
            // They are only for what the user can change.
            if (fn_node.kind == .form or fn_node.kind == .submit) break :blk false;
            const validity = try validityOf(aa, idx, flat);
            const matches = node.marks.has_user_validity and (validity == .right) == (pc == .user_valid);
            break :blk validity != .never_checked and when.holds(matches);
        },
        .read_only, .read_write => blk: {
            if (!form_checks.isEditable(fn_node.kind, fn_node.spec, NodeAttributes{ .node = node })) break :blk pc == .read_only;
            break :blk when.holds(isNodeDisabled(fn_node) == (pc == .read_only));
        },
        .in_range, .out_of_range => blk: {
            if (fn_node.kind == null) break :blk false;
            const is_in_range = form_checks.isInRange(checkedControl(fn_node), NodeAttributes{ .node = node }) orelse break :blk false;
            break :blk when.holds(is_in_range == (pc == .in_range));
        },
        .default => blk: {
            // The page has switched a toggle on, whatever the user has done with it since then.
            if (fn_node.kind == .checkbox) {
                const state = try control_values.readControlState(aa, fn_node.spec.?, NodeAttributes{ .node = node }, .{});
                break :blk state.checked;
            }
            // The first submit button of a form is the one that the Return key presses.
            if (fn_node.kind != .submit) break :blk false;
            break :blk for (flat[fn_node.form orelse break :blk false].controls.items) |control| {
                if (flat[control].kind == .submit) break control == idx;
            } else false;
        },
        .indeterminate, .autofill => false,
        .is_selectors, .where_selectors => |list| try matchesAny(aa, list, idx, flat, when),
        .not_selectors => |list| !(try matchesAny(aa, list, idx, flat, when.negated())),
        .has_selectors => |rel_list| blk: {
            for (rel_list) |rel| {
                if (try matchesHasRelativeSelector(aa, rel, idx, flat, when)) break :blk true;
            }
            break :blk false;
        },
    };
}

/// Evaluates `:has(<relative-selector>)` iteratively left-to-right from `anchor_idx` (zero recursion).
fn matchesHasRelativeSelector(
    aa: Allocator,
    relative: vss_parser.RelativeSelector,
    anchor_idx: usize,
    flat: []const FlatNode,
    when: When,
) Allocator.Error!bool {
    const Step = struct { combinator: vss_parser.Combinator, compound: vss_parser.CompoundSelector };
    const steps = try aa.alloc(Step, 1 + relative.selector.tail.len);
    steps[0] = .{ .combinator = relative.leading_combinator, .compound = relative.selector.head };
    for (relative.selector.tail, 0..) |seg, i| {
        steps[i + 1] = .{ .combinator = seg.combinator, .compound = seg.compound };
    }

    const State = struct { node_idx: usize, step_idx: usize };
    var worklist: std.ArrayList(State) = .empty;
    var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
    try worklist.append(aa, .{ .node_idx = anchor_idx, .step_idx = 0 });

    while (worklist.items.len > 0) {
        const cur = worklist.pop().?;
        const step = steps[cur.step_idx];
        const is_last = (cur.step_idx == steps.len - 1);

        switch (step.combinator) {
            .child => {
                for (flat[cur.node_idx].element_child_indices.items) |child_idx| {
                    if (try handleHasCandidate(aa, child_idx, step.compound, is_last, cur.step_idx, flat, when, &worklist, &visited)) {
                        return true;
                    }
                }
            },
            .descendant => {
                var desc_stack: std.ArrayList(usize) = .empty;
                try desc_stack.appendSlice(aa, flat[cur.node_idx].element_child_indices.items);
                while (desc_stack.items.len > 0) {
                    const desc_idx = desc_stack.pop().?;
                    if (try handleHasCandidate(aa, desc_idx, step.compound, is_last, cur.step_idx, flat, when, &worklist, &visited)) {
                        return true;
                    }
                    try desc_stack.appendSlice(aa, flat[desc_idx].element_child_indices.items);
                }
            },
            .next_sibling => {
                if (flat[cur.node_idx].next_element_sibling) |next_sib| {
                    if (try handleHasCandidate(aa, next_sib, step.compound, is_last, cur.step_idx, flat, when, &worklist, &visited)) {
                        return true;
                    }
                }
            },
            .subsequent_sibling => {
                var sib = flat[cur.node_idx].next_element_sibling;
                while (sib) |sib_idx| {
                    if (try handleHasCandidate(aa, sib_idx, step.compound, is_last, cur.step_idx, flat, when, &worklist, &visited)) {
                        return true;
                    }
                    sib = flat[sib_idx].next_element_sibling;
                }
            },
        }
    }

    return false;
}

fn handleHasCandidate(
    aa: Allocator,
    candidate_idx: usize,
    compound: vss_parser.CompoundSelector,
    is_last: bool,
    step_idx: usize,
    flat: []const FlatNode,
    when: When,
    worklist: anytype,
    visited: *std.AutoHashMapUnmanaged(u64, void),
) Allocator.Error!bool {
    if (flat[candidate_idx].node.kind != .element or flat[candidate_idx].in_template) return false;
    if (!(try matchesCompoundSimples(aa, compound.simples, candidate_idx, flat, when))) return false;
    if (compound.pseudo_element) |pe| {
        switch (pe) {
            .slot => |slot_name| {
                var has_slot = false;
                for (flat[candidate_idx].element_child_indices.items) |ch| {
                    if (flat[ch].slot_attr) |sa| {
                        if (std.mem.eql(u8, sa, slot_name)) {
                            has_slot = true;
                            break;
                        }
                    }
                }
                if (!has_slot) return false;
            },
        }
    }
    if (is_last) return true;
    const next_step = step_idx + 1;
    const key = (@as(u64, candidate_idx) << 16) | (@as(u64, next_step) & 0xFFFF);
    const gop = try visited.getOrPut(aa, key);
    if (!gop.found_existing) {
        try worklist.append(aa, .{ .node_idx = candidate_idx, .step_idx = next_step });
    }
    return false;
}

// ============================================================================
// Modifiers That a Client Prepares an Element For (client-spec 3.4)
// ============================================================================

/// Finds out which statements bring one of these modifiers along. In a set of them, bit n stands for the one with index n
/// in `DialectManifest.prepared_modifiers`.
const Preparation = struct {
    names: []const []const u8,
    /// Every rule of the page, also those that do not apply now.
    rule_lists: [2][]const CompiledRule,
    flat: []const FlatNode,
    /// What each custom property brings along, because it can hold whole modifiers. Null until a statement needs it.
    properties: ?std.StringHashMapUnmanaged(u8) = null,

    fn modifiersOf(self: *Preparation, aa: Allocator, statements: []const vss_parser.RuleStatement) Allocator.Error!u8 {
        if (self.names.len == 0) return 0;
        var modifiers: u8 = 0;
        for (statements) |statement| {
            if (statement != .modifier) continue;
            const name = vss_parser.readModifierName(statement.modifier) orelse continue;
            if (std.ascii.eqlIgnoreCase(name, "var")) {
                if (self.properties == null) try self.readProperties(aa);
                modifiers |= self.mentionedIn(statement.modifier);
            } else {
                modifiers |= self.find(name);
            }
        }
        return modifiers;
    }

    fn readProperties(self: *Preparation, aa: Allocator) Allocator.Error!void {
        self.properties = .empty;
        // Each round follows one more var() from a property to another one.
        for (0..vss_parser.MAX_VAR_EXPANSION_DEPTH) |_| {
            var has_changed = false;
            for (self.rule_lists) |rules| for (rules) |rule| {
                if (try self.addProperties(aa, rule.custom_properties)) has_changed = true;
            };
            for (self.flat) |fn_node| {
                const style = fn_node.style orelse continue;
                if (self.mentionedIn(style) == 0) continue;
                const parsed = try vss_parser.parseInlineStyle(aa, style);
                if (try self.addProperties(aa, parsed.custom_properties)) has_changed = true;
            }
            if (!has_changed) break;
        }
    }

    fn addProperties(self: *Preparation, aa: Allocator, declarations: []const vss_parser.CustomPropertyDeclaration) Allocator.Error!bool {
        var has_changed = false;
        for (declarations) |declaration| {
            const modifiers = self.mentionedIn(declaration.value);
            if (modifiers == 0) continue;
            const known = try self.properties.?.getOrPutValue(aa, declaration.name, 0);
            if (modifiers & ~known.value_ptr.* != 0) has_changed = true;
            known.value_ptr.* |= modifiers;
        }
        return has_changed;
    }

    /// The modifiers whose names stand anywhere in `text`, or in a custom property that it names.
    fn mentionedIn(self: *const Preparation, text: []const u8) u8 {
        var modifiers: u8 = 0;
        var i: usize = 0;
        while (i < text.len) {
            const name = vss_parser.readModifierName(text[i..]) orelse {
                i += 1;
                continue;
            };
            modifiers |= self.find(name) | (self.properties.?.get(name) orelse 0);
            i += name.len;
        }
        return modifiers;
    }

    fn find(self: *const Preparation, name: []const u8) u8 {
        for (self.names, 0..) |known, i| {
            if (std.mem.eql(u8, known, name)) return @as(u8, 1) << @intCast(i);
        }
        return 0;
    }
};

// ============================================================================
// Phase 2: var() and attr() Substitution (§8)
// ============================================================================

const Span = struct { start: usize, end: usize };

const Expanded = struct {
    text: []const u8,
    /// The parts of `text` that come from `attr()`.
    from_attr: []const Span = &.{},
};

const ExpansionOutcome = union(enum) {
    success: Expanded,
    invalid: []const u8,
    budget_exceeded: []const u8,
};

/// A custom property of the element that sets it
const CustomProperty = struct {
    /// As it is written
    raw: []const u8,
    /// Without `var()` and `attr()`. The elements inside of it inherit this. Null until a statement needs it.
    computed: ?ExpansionOutcome = null,
    /// It needs itself, directly or by way of others. Then it has no value.
    is_cyclic: bool = false,
};

/// The nearest element that sets the custom property
fn findCustomProperty(flat: []const FlatNode, node_idx: usize, name: []const u8) ?struct { set_by: usize, property: *CustomProperty } {
    var next: ?usize = node_idx;
    while (next) |idx| : (next = flat[idx].custom_prop_chain_prev) {
        if (flat[idx].own_custom_props.getPtr(name)) |property| return .{ .set_by = idx, .property = property };
    }
    return null;
}

fn mightContainSubstitution(s: []const u8) bool {
    if (s.len < 4) return false;
    for (0..s.len) |i| {
        const c = s[i];
        if ((c == 'v' or c == 'V') and i + 4 <= s.len and std.ascii.eqlIgnoreCase(s[i .. i + 4], "var(")) {
            return true;
        }
        if ((c == 'a' or c == 'A') and i + 5 <= s.len and std.ascii.eqlIgnoreCase(s[i .. i + 5], "attr(")) {
            return true;
        }
    }
    return false;
}

/// Which attr() calls stay as they are written, because the client needs the name of the attribute.
const AttrMode = union(enum) {
    /// The text is a whole statement. attr() stays in the arguments that this list names.
    in_arguments: []const []const u8,
    /// The text belongs to one argument.
    keep,
    replace,

    fn at(self: AttrMode, before: []const u8) AttrMode {
        return switch (self) {
            .in_arguments => |names| if (isNamedArgument(names, before)) .keep else .replace,
            .keep, .replace => self,
        };
    }
};

/// Whether `names` has the argument that a statement is in after the text `before`.
fn isNamedArgument(names: []const []const u8, before: []const u8) bool {
    if (names.len == 0) return false;
    var modifier: []const u8 = "";
    var argument_start: usize = 0;
    var argument_index: usize = 0;
    var depth: usize = 0;
    var active_quote: ?u8 = null;
    var i: usize = 0;
    while (i < before.len) : (i += 1) {
        const ch = before[i];
        if (active_quote) |q| {
            if (ch == '\\') i += 1;
            if (ch == q) active_quote = null;
            continue;
        }
        switch (ch) {
            '"', '\'' => active_quote = ch,
            '(', '[', '{' => {
                if (depth == 0) {
                    var name_start = i;
                    while (name_start > 0 and vss_parser.isIdentChar(before[name_start - 1])) name_start -= 1;
                    modifier = before[name_start..i];
                    argument_start = i + 1;
                    argument_index = 0;
                }
                depth += 1;
            },
            ')', ']', '}' => depth -|= 1,
            ',' => if (depth == 1) {
                argument_start = i + 1;
                argument_index += 1;
            },
            else => {},
        }
    }
    if (depth == 0) return false;

    const label = argumentLabel(vss_parser.trimAscii(before[argument_start..]));
    for (names) |name| {
        const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse continue;
        if (!std.mem.eql(u8, name[0..dot], modifier)) continue;
        const argument = name[dot + 1 ..];
        if (label) |l| {
            if (std.mem.eql(u8, argument, l)) return true;
        } else if (std.fmt.parseInt(usize, argument, 10)) |index| {
            if (index == argument_index) return true;
        } else |_| {}
    }
    return false;
}

/// The label of `label: value` or `label = value`.
fn argumentLabel(argument: []const u8) ?[]const u8 {
    var end: usize = 0;
    while (end < argument.len and vss_parser.isIdentChar(argument[end])) end += 1;
    if (end == 0) return null;
    const rest = vss_parser.trimAscii(argument[end..]);
    if (rest.len == 0 or (rest[0] != ':' and rest[0] != '=')) return null;
    if (rest.len > 1 and rest[1] == rest[0]) return null; // `==` or `::`
    return argument[0..end];
}

/// Adds the modifiers that `raw_statement` stands for. A custom property can hold a whole chain. `stylesheet` is null for a statement
/// in the page.
fn appendResolved(
    aa: Allocator,
    raw_statement: []const u8,
    stylesheet: ?[]const u8,
    attribute_references: []const []const u8,
    flat: []const FlatNode,
    node_idx: usize,
    dialect: []const u8,
    diagnostics: *std.ArrayList(vss_parser.Diagnostic),
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const expanded = (try expandStatement(aa, raw_statement, attribute_references, flat, node_idx, dialect, diagnostics)) orelse return;
    const statement = if (stylesheet) |url| try completeAddresses(aa, expanded, url) else expanded;
    if (statement.ptr == raw_statement.ptr) return out.append(aa, statement);
    if (statement.len > vss_parser.MAX_VAR_EXPANDED_BYTES) {
        return diagnostics.append(aa, .{ .severity = .warning, .message = try budgetBytesMsg(aa) });
    }

    var parts: std.ArrayList(vss_parser.RuleStatement) = .empty;
    try vss_parser.splitModifierChain(aa, statement, &parts);
    for (parts.items) |part| try out.append(aa, part.modifier);
}

fn expandStatement(
    aa: Allocator,
    raw_statement: []const u8,
    attribute_references: []const []const u8,
    flat: []const FlatNode,
    node_idx: usize,
    dialect: []const u8,
    diagnostics: *std.ArrayList(vss_parser.Diagnostic),
) Allocator.Error!?[]const u8 {
    if (!mightContainSubstitution(raw_statement)) {
        if (raw_statement.len > vss_parser.MAX_VAR_EXPANDED_BYTES) {
            const msg = try std.fmt.allocPrint(
                aa,
                "VSS modifier statement exceeded maximum length ({d} bytes); skipping.",
                .{vss_parser.MAX_VAR_EXPANDED_BYTES},
            );
            try diagnostics.append(aa, .{ .severity = .warning, .message = msg });
            return null;
        }
        return raw_statement;
    }

    var ctx = Expansion{ .aa = aa, .flat = flat, .node_idx = node_idx, .dialect = dialect };
    const reason = switch (try expandText(&ctx, raw_statement, .{ .in_arguments = attribute_references }, 0)) {
        .success => |expanded| blk: {
            if (expanded.text.len > vss_parser.MAX_VAR_EXPANDED_BYTES) break :blk try budgetBytesMsg(aa);
            if (attrIsInAddress(expanded)) {
                break :blk try std.fmt.allocPrint(aa, "attr() must not be part of an address in '{s}'; skipping statement.", .{raw_statement});
            }
            const trimmed = vss_parser.trimAscii(expanded.text);
            return if (trimmed.len == 0) null else trimmed;
        },
        .invalid, .budget_exceeded => |reason| reason,
    };
    try diagnostics.append(aa, .{ .severity = .warning, .message = reason });
    return null;
}

/// Finds each `url(...)` and `src(...)` of a statement (§6.2), also one inside of another, but none in a text.
const AddressCalls = struct {
    text: []const u8,
    index: usize = 0,
    active_quote: ?u8 = null,

    /// `inner` is part of the text of the statement, or null if there is no end.
    const Call = struct { span: Span, inner: ?[]const u8 };

    fn next(self: *AddressCalls) ?Call {
        const text = self.text;
        while (self.index < text.len) {
            const start = self.index;
            const c = text[start];
            self.index += 1;
            if (self.active_quote) |q| {
                if (c == '\\') self.index += 1 else if (c == q) self.active_quote = null;
                continue;
            }
            if (c == '"' or c == '\'') {
                self.active_quote = c;
                continue;
            }
            if (start > 0 and vss_parser.isIdentChar(text[start - 1])) continue;
            const is_address = std.ascii.startsWithIgnoreCase(text[start..], "url") or
                std.ascii.startsWithIgnoreCase(text[start..], "src");
            if (!is_address) continue;

            var open = start + 3;
            while (open < text.len and vss_parser.isAsciiWhitespace(text[open])) : (open += 1) {}
            if (open == text.len or text[open] != '(') continue;
            const call = extractBalancedParenSpan(text, open) orelse return .{ .span = .{ .start = start, .end = text.len }, .inner = null };
            return .{ .span = .{ .start = start, .end = call.next_index }, .inner = call.inner };
        }
        return null;
    }
};

/// True if a value from `attr()` is part of an address, or of the name `url` or `src` (§8.3).
fn attrIsInAddress(expanded: Expanded) bool {
    if (expanded.from_attr.len == 0) return false;
    var calls = AddressCalls{ .text = expanded.text };
    while (calls.next()) |call| {
        for (expanded.from_attr) |span| {
            if (span.start < call.span.end and span.end > call.span.start) return true;
        }
    }
    return false;
}

/// Completes the addresses in a statement of a stylesheet, because the client does not know where it comes from (§6.2). Without a relative
/// one, the result is `statement` itself.
fn completeAddresses(aa: Allocator, statement: []const u8, stylesheet: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var calls = AddressCalls{ .text = statement };
    while (calls.next()) |call| {
        const quoted = onlyText(call.inner orelse continue) orelse continue;
        const address = try completeAddress(aa, quoted, stylesheet) orelse continue;
        const start = @intFromPtr(quoted.ptr) - @intFromPtr(statement.ptr);
        try out.appendSlice(aa, statement[copied..start]);
        try out.appendSlice(aa, try quoteEscapedStringLiteral(aa, address));
        copied = start + quoted.len;
    }
    if (copied == 0) return statement;
    try out.appendSlice(aa, statement[copied..]);
    return out.items;
}

/// The whole address, or null if it stays as it is written.
fn completeAddress(aa: Allocator, quoted: []const u8, stylesheet: []const u8) Allocator.Error!?[]const u8 {
    const written = try unescaped(aa, quoted[1 .. quoted.len - 1]) orelse return null;
    // As in browsers, these do not mean the stylesheet.
    if (written.len == 0 or written[0] == '#') return null;
    const url = try addresses.resolveOnPage(aa, written, stylesheet) orelse return null;
    const complete = try url.write(aa);
    if (try addresses.resolveFrom(aa, written, null)) |alone| {
        if (std.mem.eql(u8, complete, try alone.write(aa))) return null;
    }
    return complete;
}

/// The quoted text of `"..."` or `label: "..."`, with its quotes, or null if there is anything else.
fn onlyText(arguments: []const u8) ?[]const u8 {
    var value = vss_parser.trimAscii(arguments);
    if (argumentLabel(value)) |label| {
        value = vss_parser.trimAscii(value[label.len..]);
        value = vss_parser.trimAscii(value[1..]);
    }
    if (value.len < 2 or (value[0] != '"' and value[0] != '\'')) return null;
    var i: usize = 1;
    while (i < value.len) : (i += 1) {
        if (value[i] == '\\') i += 1 else if (value[i] == value[0]) return if (i + 1 == value.len) value else null;
    }
    return null;
}

/// Without the backslashes before quotes and other backslashes. What any other one means, only the dialect knows. Then this is null.
fn unescaped(aa: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\\') == null) return text;
    var out: std.ArrayList(u8) = try .initCapacity(aa, text.len);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') {
            i += 1;
            if (i == text.len or std.mem.indexOfScalar(u8, "\"'\\", text[i]) == null) return null;
        }
        out.appendAssumeCapacity(text[i]);
    }
    return out.items;
}

/// The state of one statement while its `var()` and `attr()` are replaced.
/// The budget only shrinks — NEVER reset across fallback branches.
/// Kills exponential $2^{28}$ `var()` fallback CPU/memory bombs in O(1).
const Expansion = struct {
    aa: Allocator,
    flat: []const FlatNode,
    node_idx: usize,
    dialect: []const u8,
    /// The custom properties that are being computed, each one because the one before needs it
    active: std.ArrayList(*CustomProperty) = .empty,
    remaining_bytes: usize = MAX_VAR_TOTAL_BUDGET_BYTES,
    remaining_steps: usize = MAX_VAR_TOTAL_STEPS,

    fn consumeStep(self: *Expansion) bool {
        if (self.remaining_steps == 0) return false;
        self.remaining_steps -= 1;
        return true;
    }

    fn consumeBytes(self: *Expansion, n: usize) bool {
        if (n > self.remaining_bytes) return false;
        self.remaining_bytes -= n;
        return true;
    }
};

fn expandText(ctx: *Expansion, input: []const u8, attr_mode: AttrMode, depth: usize) Allocator.Error!ExpansionOutcome {
    const aa = ctx.aa;
    if (depth > vss_parser.MAX_VAR_EXPANSION_DEPTH) {
        const msg = try std.fmt.allocPrint(
            aa,
            "Exceeded maximum var()/attr() substitution depth ({d}); skipping statement.",
            .{vss_parser.MAX_VAR_EXPANSION_DEPTH},
        );
        return .{ .budget_exceeded = msg };
    }

    var out: std.ArrayList(u8) = .empty;
    var from_attr: std.ArrayList(Span) = .empty;
    var i: usize = 0;
    var active_quote: ?u8 = null;

    while (i < input.len) {
        const ch = input[i];
        if (active_quote) |q| {
            if (!ctx.consumeBytes(1) or out.items.len + 1 > vss_parser.MAX_VAR_EXPANDED_BYTES) {
                return .{ .budget_exceeded = try budgetBytesMsg(aa) };
            }
            try out.append(aa, ch);
            if (ch == '\\' and i + 1 < input.len) {
                i += 1;
                if (!ctx.consumeBytes(1) or out.items.len + 1 > vss_parser.MAX_VAR_EXPANDED_BYTES) {
                    return .{ .budget_exceeded = try budgetBytesMsg(aa) };
                }
                try out.append(aa, input[i]);
            } else if (ch == q) {
                active_quote = null;
            }
            i += 1;
            continue;
        }

        if (ch == '"' or ch == '\'') {
            active_quote = ch;
            if (!ctx.consumeBytes(1) or out.items.len + 1 > vss_parser.MAX_VAR_EXPANDED_BYTES) {
                return .{ .budget_exceeded = try budgetBytesMsg(aa) };
            }
            try out.append(aa, ch);
            i += 1;
            continue;
        }

        const prev_is_ident = (i > 0) and vss_parser.isIdentChar(input[i - 1]);
        const is_var = !prev_is_ident and std.ascii.startsWithIgnoreCase(input[i..], "var(");
        const is_attr = !prev_is_ident and std.ascii.startsWithIgnoreCase(input[i..], "attr(");
        const mode = if (is_var or is_attr) attr_mode.at(input[0..i]) else attr_mode;
        if (is_attr and mode == .keep) {
            // The client puts the value in here, so this is no place in an address either.
            try from_attr.append(aa, .{ .start = out.items.len, .end = out.items.len + 1 });
        } else if (is_var or is_attr) {
            const open = i + @as(usize, if (is_var) 3 else 4);
            const call = extractBalancedParenSpan(input, open) orelse {
                return .{ .invalid = if (is_var)
                    "Unclosed var(...) call in VSS modifier statement; skipping."
                else
                    "Unclosed attr(...) call in VSS modifier statement; skipping." };
            };
            const outcome = if (is_var)
                try resolveVarCall(ctx, call.inner, mode, depth + 1)
            else
                try resolveAttrCall(ctx, call.inner, depth + 1);
            const sub = switch (outcome) {
                .success => |sub| sub,
                .invalid, .budget_exceeded => return outcome,
            };
            const start = out.items.len;
            if (start + sub.text.len > vss_parser.MAX_VAR_EXPANDED_BYTES) {
                return .{ .budget_exceeded = try budgetBytesMsg(aa) };
            }
            try out.appendSlice(aa, sub.text);
            for (sub.from_attr) |span| {
                try from_attr.append(aa, .{ .start = start + span.start, .end = start + span.end });
            }
            i = call.next_index;
            continue;
        }

        if (!ctx.consumeBytes(1) or out.items.len + 1 > vss_parser.MAX_VAR_EXPANDED_BYTES) {
            return .{ .budget_exceeded = try budgetBytesMsg(aa) };
        }
        try out.append(aa, ch);
        i += 1;
    }

    return .{ .success = .{ .text = out.items, .from_attr = from_attr.items } };
}

fn budgetBytesMsg(aa: Allocator) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(
        aa,
        "Exceeded maximum expanded modifier length ({d} bytes); skipping statement.",
        .{vss_parser.MAX_VAR_EXPANDED_BYTES},
    );
}

fn budgetStepsMsg(aa: Allocator) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(
        aa,
        "Exceeded maximum var()/attr() expansion step budget ({d}); skipping statement.",
        .{MAX_VAR_TOTAL_STEPS},
    );
}

fn resolveVarCall(ctx: *Expansion, inner: []const u8, attr_mode: AttrMode, depth: usize) Allocator.Error!ExpansionOutcome {
    const aa = ctx.aa;
    if (!ctx.consumeStep()) {
        return .{ .budget_exceeded = try budgetStepsMsg(aa) };
    }
    if (depth > vss_parser.MAX_VAR_EXPANSION_DEPTH) {
        const msg = try std.fmt.allocPrint(
            aa,
            "Exceeded maximum var() substitution depth ({d}); skipping statement.",
            .{vss_parser.MAX_VAR_EXPANSION_DEPTH},
        );
        return .{ .budget_exceeded = msg };
    }

    const parts = splitFirstTopLevelComma(inner);
    const prop_name = vss_parser.trimAscii(parts.head);
    if (!isValidCustomPropertyName(prop_name)) {
        const msg = try std.fmt.allocPrint(aa, "Invalid custom property name '{s}' in var(); skipping statement.", .{prop_name});
        return .{ .invalid = msg };
    }

    var reason: ?[]const u8 = null;
    if (findCustomProperty(ctx.flat, ctx.node_idx, prop_name)) |found| {
        switch (try computeProperty(ctx, prop_name, found.property, found.set_by, attr_mode, depth)) {
            .success => |value| return if (ctx.consumeBytes(value.text.len)) .{ .success = value } else .{ .budget_exceeded = try budgetBytesMsg(aa) },
            .budget_exceeded => |message| return .{ .budget_exceeded = message },
            .invalid => |message| reason = message,
        }
    }
    // NEVER reset budget across fallback branches!
    if (parts.tail) |fallback| return expandText(ctx, vss_parser.trimAscii(fallback), attr_mode, depth);
    if (reason) |message| return .{ .invalid = message };
    const msg = try std.fmt.allocPrint(aa, "Unresolved custom property 'var({s})' without fallback; skipping statement.", .{prop_name});
    return .{ .invalid = msg };
}

/// As in CSS, `var()` and `attr()` in a custom property count on the element that sets it. So a property can only need itself by way of
/// others on the same element, and then none of them has a value.
fn computeProperty(ctx: *Expansion, name: []const u8, property: *CustomProperty, set_by: usize, attr_mode: AttrMode, depth: usize) Allocator.Error!ExpansionOutcome {
    // The client only reads the attributes of the element itself, so only there the name of one helps.
    const mode: AttrMode = if (attr_mode == .keep and set_by == ctx.node_idx) .keep else .replace;
    if (mode == .replace) if (property.computed) |known| return known;
    if (std.mem.indexOfScalar(*CustomProperty, ctx.active.items, property)) |first| {
        for (ctx.active.items[first..]) |needed| needed.is_cyclic = true;
    }
    const user = ctx.node_idx;
    var outcome: ExpansionOutcome = undefined;
    if (!property.is_cyclic) {
        try ctx.active.append(ctx.aa, property);
        ctx.node_idx = set_by;
        defer {
            ctx.node_idx = user;
            _ = ctx.active.pop();
        }
        outcome = try expandText(ctx, property.raw, mode, depth);
    }
    if (property.is_cyclic) {
        outcome = .{ .invalid = try std.fmt.allocPrint(ctx.aa, "Detected cyclic custom property reference 'var({s})' without fallback; skipping statement.", .{name}) };
    }
    // Another statement can have more budget left.
    if (mode == .replace and outcome != .budget_exceeded) property.computed = outcome;
    return outcome;
}

const AttrType = enum {
    /// `attr(name)`: a number, `true` or `false` stays what it is, and anything else is a text.
    untyped,
    string,
    number,
    integer,
    length,
    angle,
    color,
    boolean,
    ident,

    /// Reads `number` or `<number>`. There is no type for any tokens, because an attribute holds data and no code of a dialect.
    fn parse(raw: []const u8) ?AttrType {
        const in_brackets = raw.len > 2 and raw[0] == '<' and raw[raw.len - 1] == '>';
        const name = if (in_brackets) raw[1 .. raw.len - 1] else raw;
        for ([_]AttrType{ .string, .number, .integer, .length, .angle, .color, .boolean, .ident }) |attr_type| {
            if (std.ascii.eqlIgnoreCase(name, @tagName(attr_type))) return attr_type;
        }
        return null;
    }
};

fn resolveAttrCall(ctx: *Expansion, inner: []const u8, depth: usize) Allocator.Error!ExpansionOutcome {
    const aa = ctx.aa;
    if (!ctx.consumeStep()) {
        return .{ .budget_exceeded = try budgetStepsMsg(aa) };
    }
    if (depth > vss_parser.MAX_VAR_EXPANSION_DEPTH) {
        const msg = try std.fmt.allocPrint(
            aa,
            "Exceeded maximum attr() substitution depth ({d}); skipping statement.",
            .{vss_parser.MAX_VAR_EXPANSION_DEPTH},
        );
        return .{ .budget_exceeded = msg };
    }

    const parts = splitFirstTopLevelComma(inner);
    const trimmed_head = vss_parser.trimAscii(parts.head);
    const header = parseAttrHeader(trimmed_head) orelse {
        const msg = if (isAttrName(trimmed_head[0..attrNameLength(trimmed_head)]))
            try std.fmt.allocPrint(aa, "Invalid attr({s}) syntax; skipping statement.", .{trimmed_head})
        else
            try std.fmt.allocPrint(aa, "attr({s}) cannot name this attribute, because attr() takes a name with " ++
                "letters, digits, '-', '_' and ':' only; skipping statement.", .{trimmed_head});
        return .{ .invalid = msg };
    };

    if (visibleAttribute(&ctx.flat[ctx.node_idx], header.name)) |raw_val| {
        if (try validateAndSerializeAttrValue(ctx, header.name, raw_val, header.attr_type)) |serialized| {
            if (!ctx.consumeBytes(serialized.len) or serialized.len > vss_parser.MAX_VAR_EXPANDED_BYTES) {
                return .{ .budget_exceeded = try budgetBytesMsg(aa) };
            }
            return .{ .success = try attrValue(aa, serialized) };
        }
    }

    if (parts.tail) |fb| {
        const outcome = try expandText(ctx, vss_parser.trimAscii(fb), .replace, depth);
        return if (outcome == .success) .{ .success = try attrValue(aa, outcome.success.text) } else outcome;
    }

    const msg = try std.fmt.allocPrint(
        aa,
        "Missing or invalid DOM attribute '{s}' for attr() without fallback; skipping statement.",
        .{header.name},
    );
    return .{ .invalid = msg };
}

/// A text that comes from `attr()` as a whole. That includes the fallback, so whether a statement is
/// valid does not depend on the page.
fn attrValue(aa: Allocator, text: []const u8) Allocator.Error!Expanded {
    return .{ .text = text, .from_attr = try aa.dupe(Span, &.{.{ .start = 0, .end = text.len }}) };
}

/// How long the name at the start of the first argument of `attr()` is.
fn attrNameLength(head: []const u8) usize {
    var i: usize = 0;
    while (i < head.len and !vss_parser.isAsciiWhitespace(head[i]) and head[i] != '(' and head[i] != ')') : (i += 1) {}
    return i;
}

/// An attribute can have more signs in its name than `attr()` takes (VML 9).
fn isAttrName(name: []const u8) bool {
    for (name) |c| {
        if (!vss_parser.isIdentChar(c) and c != ':') return false;
    }
    return true;
}

fn parseAttrHeader(head: []const u8) ?struct { name: []const u8, attr_type: AttrType } {
    var i = attrNameLength(head);
    if (i == 0 or !isAttrName(head[0..i])) return null;
    const attr_name = head[0..i];

    while (i < head.len and vss_parser.isAsciiWhitespace(head[i])) : (i += 1) {}
    if (i == head.len) {
        return .{ .name = attr_name, .attr_type = .untyped };
    }

    const rem = head[i..];
    if (rem.len < 7 or !std.ascii.eqlIgnoreCase(rem[0..5], "type(") or rem[rem.len - 1] != ')') {
        return null;
    }
    const inner = vss_parser.trimAscii(rem[5 .. rem.len - 1]);
    const attr_type = AttrType.parse(inner) orelse return null;
    return .{ .name = attr_name, .attr_type = attr_type };
}

/// Writes a CSS number without an exponent and with a digit before the point, because not every dialect
/// reads the short forms (§8.3). Returns null if `text` is not a finite number.
fn writeNumber(aa: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    const unsigned = skipSign(text);
    const sign = text[0 .. text.len - unsigned.len];
    const exponent_at = std.mem.indexOfAny(u8, unsigned, "eE") orelse unsigned.len;
    const point = std.mem.indexOfScalar(u8, unsigned[0..exponent_at], '.') orelse exponent_at;
    const whole = unsigned[0..point];
    const fraction = unsigned[@min(point + 1, exponent_at)..exponent_at];

    if (whole.len > 0 and !isDigits(whole)) return null;
    if (point < exponent_at or whole.len == 0) if (!isDigits(fraction)) return null;
    const has_exponent = exponent_at < unsigned.len;
    if (has_exponent and !isDigits(skipSign(unsigned[exponent_at + 1 ..]))) return null;

    const value = std.fmt.parseFloat(f64, text) catch return null;
    if (!std.math.isFinite(value)) return null;
    if (!has_exponent) {
        return if (whole.len > 0) text else try std.fmt.allocPrint(aa, "{s}0{s}", .{ sign, unsigned });
    }
    // Also a number that is too small. Its exponent could ask for any number of zeros.
    if (value == 0) return try std.fmt.allocPrint(aa, "{s}0", .{sign});

    // The exponent moves the point. The number is finite, so it cannot go far beyond the digits.
    const exponent = std.fmt.parseInt(i32, unsigned[exponent_at + 1 ..], 10) catch return null;
    const digits = try std.mem.concat(aa, u8, &.{ whole, fraction });
    const new_point = @as(i64, @intCast(whole.len)) + exponent;
    const before: usize = @intCast(std.math.clamp(new_point, 0, @as(i64, @intCast(digits.len))));

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(aa, sign);
    const start = out.items.len;
    try out.appendSlice(aa, std.mem.trimStart(u8, digits[0..before], "0"));
    if (new_point > digits.len) {
        try out.appendNTimes(aa, '0', @intCast(new_point - @as(i64, @intCast(digits.len))));
    }
    if (out.items.len == start) try out.append(aa, '0');
    if (before < digits.len) {
        try out.append(aa, '.');
        if (new_point < 0) try out.appendNTimes(aa, '0', @intCast(-new_point));
        try out.appendSlice(aa, digits[before..]);
    }
    return out.items;
}

fn isDigits(text: []const u8) bool {
    return text.len > 0 and std.mem.indexOfNone(u8, text, "0123456789") == null;
}

fn skipSign(text: []const u8) []const u8 {
    return if (text.len > 0 and (text[0] == '+' or text[0] == '-')) text[1..] else text;
}

/// A length for `dialect`: a number, alone or with a unit. `px` stands for the unit of the dialect and is left out.
fn lengthForDialect(aa: Allocator, raw: []const u8, dialect: []const u8) Allocator.Error!?[]const u8 {
    const text = vss_parser.trimAscii(raw);
    if (try writeNumber(aa, text)) |number| return number;
    if (text.len <= 2) return null;

    const number = text[0 .. text.len - 2];
    const unit = text[text.len - 2 ..];
    if (std.ascii.eqlIgnoreCase(unit, "px")) return writeNumber(aa, number);

    if (!std.ascii.eqlIgnoreCase(dialect, "jetpack")) return null;
    for ([_][]const u8{ "dp", "sp", "em" }) |known| {
        if (!std.mem.eql(u8, unit, known)) continue;
        const digits = if (std.mem.endsWith(u8, number, ".")) number[0 .. number.len - 1] else number;
        const written = (try writeNumber(aa, digits)) orelse return null;
        return try std.mem.concat(aa, u8, &.{ written, text[digits.len..] });
    }
    return null;
}

/// The value of the attribute `name` as `attr()` inserts it, or null if it does not fit the type.
fn validateAndSerializeAttrValue(
    ctx: *const Expansion,
    name: []const u8,
    raw: []const u8,
    attr_type: AttrType,
) Allocator.Error!?[]const u8 {
    const aa = ctx.aa;
    switch (attr_type) {
        .untyped => {
            if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "false")) return raw;
            return (try writeNumber(aa, raw)) orelse try quoteEscapedStringLiteral(aa, raw);
        },
        .string => return try quoteEscapedStringLiteral(aa, raw),
        .number => return writeNumber(aa, vss_parser.trimAscii(raw)),
        .integer => {
            const t = vss_parser.trimAscii(raw);
            if (t.len == 0) return null;
            const digits = if (t[0] == '+' or t[0] == '-') t[1..] else t;
            if (digits.len == 0) return null;
            for (digits) |c| if (c < '0' or c > '9') return null;
            _ = std.fmt.parseInt(i64, t, 10) catch return null;
            return t;
        },
        .length => return lengthForDialect(aa, raw, ctx.dialect),
        .angle => {
            const t = vss_parser.trimAscii(raw);
            // A number alone is one of degrees, as in every attribute that holds an angle.
            if (try writeNumber(aa, t)) |number| return try std.mem.concat(aa, u8, &.{ number, "deg" });
            const units = [_][]const u8{ "grad", "turn", "deg", "rad" };
            for (units) |u| {
                if (t.len > u.len and std.ascii.eqlIgnoreCase(t[t.len - u.len ..], u)) {
                    const number = (try writeNumber(aa, t[0 .. t.len - u.len])) orelse return null;
                    return try std.mem.concat(aa, u8, &.{ number, t[t.len - u.len ..] });
                }
            }
            return null;
        },
        .color => {
            const t = vss_parser.trimAscii(raw);
            return if (isCssColor(t)) t else null;
        },
        .boolean => {
            const value = vml_parser.presenceBoolValue(name, raw) orelse return null;
            return if (value) "true" else "false";
        },
        .ident => {
            const t = vss_parser.trimAscii(raw);
            if (!isValidSingleIdent(t)) return null;
            // A word stands for a value of the dialect with this name. SwiftUI writes that with a dot.
            return if (std.ascii.eqlIgnoreCase(ctx.dialect, "swiftui")) try std.mem.concat(aa, u8, &.{ ".", t }) else t;
        },
    }
}

fn quoteEscapedStringLiteral(aa: Allocator, value: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(aa, value.len + 2);
    try out.append(aa, '"');
    for (value) |ch| {
        switch (ch) {
            '\\' => try out.appendSlice(aa, "\\\\"),
            '"' => try out.appendSlice(aa, "\\\""),
            '\n' => try out.appendSlice(aa, "\\n"),
            '\r' => try out.appendSlice(aa, "\\r"),
            '\t' => try out.appendSlice(aa, "\\t"),
            else => try out.append(aa, ch),
        }
    }
    try out.append(aa, '"');
    return out.toOwnedSlice(aa);
}

/// Whether `s` is a color as CSS writes it. It does not look at the arguments of a function.
pub fn isCssColor(s: []const u8) bool {
    if (s.len == 0 or !isBalancedInjectionSafeTokenSequence(s)) return false;

    // 1. Hex color: #RGB, #RGBA, #RRGGBB, #RRGGBBAA
    if (s[0] == '#') {
        const hex = s[1..];
        if (hex.len != 3 and hex.len != 4 and hex.len != 6 and hex.len != 8) return false;
        for (hex) |c| {
            const is_hex = (c >= '0' and c <= '9') or (c >= 'A' and c <= 'F') or (c >= 'a' and c <= 'f');
            if (!is_hex) return false;
        }
        return true;
    }

    // 2. CSS color function
    const color_fns = [_][]const u8{
        "rgb(", "rgba(",  "hsl(",   "hsla(",  "hwb(",       "lab(",
        "lch(", "oklab(", "oklch(", "color(", "color-mix(", "light-dark(",
    };
    for (color_fns) |fn_prefix| {
        if (s.len > fn_prefix.len + 1 and
            std.ascii.eqlIgnoreCase(s[0..fn_prefix.len], fn_prefix) and
            s[s.len - 1] == ')')
        {
            return true;
        }
    }

    // 3. CSS Color 4 named colors + semantic keywords
    return isCssNamedColor(s);
}

const css_named_colors = [_][]const u8{
    "aliceblue",       "antiquewhite",      "aqua",                 "aquamarine",
    "azure",           "beige",             "bisque",               "black",
    "blanchedalmond",  "blue",              "blueviolet",           "brown",
    "burlywood",       "cadetblue",         "chartreuse",           "chocolate",
    "coral",           "cornflowerblue",    "cornsilk",             "crimson",
    "cyan",            "darkblue",          "darkcyan",             "darkgoldenrod",
    "darkgray",        "darkgreen",         "darkgrey",             "darkkhaki",
    "darkmagenta",     "darkolivegreen",    "darkorange",           "darkorchid",
    "darkred",         "darksalmon",        "darkseagreen",         "darkslateblue",
    "darkslategray",   "darkslategrey",     "darkturquoise",        "darkviolet",
    "deeppink",        "deepskyblue",       "dimgray",              "dimgrey",
    "dodgerblue",      "firebrick",         "floralwhite",          "forestgreen",
    "fuchsia",         "gainsboro",         "ghostwhite",           "gold",
    "goldenrod",       "gray",              "green",                "greenyellow",
    "grey",            "honeydew",          "hotpink",              "indianred",
    "indigo",          "ivory",             "khaki",                "lavender",
    "lavenderblush",   "lawngreen",         "lemonchiffon",         "lightblue",
    "lightcoral",      "lightcyan",         "lightgoldenrodyellow", "lightgray",
    "lightgreen",      "lightgrey",         "lightpink",            "lightsalmon",
    "lightseagreen",   "lightskyblue",      "lightslategray",       "lightslategrey",
    "lightsteelblue",  "lightyellow",       "lime",                 "limegreen",
    "linen",           "magenta",           "maroon",               "mediumaquamarine",
    "mediumblue",      "mediumorchid",      "mediumpurple",         "mediumseagreen",
    "mediumslateblue", "mediumspringgreen", "mediumturquoise",      "mediumvioletred",
    "midnightblue",    "mintcream",         "mistyrose",            "moccasin",
    "navajowhite",     "navy",              "oldlace",              "olive",
    "olivedrab",       "orange",            "orangered",            "orchid",
    "palegoldenrod",   "palegreen",         "paleturquoise",        "palevioletred",
    "papayawhip",      "peachpuff",         "peru",                 "pink",
    "plum",            "powderblue",        "purple",               "rebeccapurple",
    "red",             "rosybrown",         "royalblue",            "saddlebrown",
    "salmon",          "sandybrown",        "seagreen",             "seashell",
    "sienna",          "silver",            "skyblue",              "slateblue",
    "slategray",       "slategrey",         "snow",                 "springgreen",
    "steelblue",       "tan",               "teal",                 "thistle",
    "tomato",          "turquoise",         "violet",               "wheat",
    "white",           "whitesmoke",        "yellow",               "yellowgreen",
    "transparent",     "currentcolor",      "clear",                "mint",
    "primary",         "secondary",         "accentcolor",
};

fn isCssNamedColor(s: []const u8) bool {
    for (css_named_colors) |c| {
        if (std.ascii.eqlIgnoreCase(s, c)) return true;
    }
    return false;
}

fn isValidSingleIdent(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    if (s[0] == '-') {
        if (s.len < 2) return false;
        i = 1;
    }
    if (!vss_parser.isIdentStart(s[i])) return false;
    i += 1;
    while (i < s.len) : (i += 1) {
        if (!vss_parser.isIdentChar(s[i])) return false;
    }
    return true;
}

fn isBalancedInjectionSafeTokenSequence(s: []const u8) bool {
    var paren_depth: usize = 0;
    var bracket_depth: usize = 0;
    var brace_depth: usize = 0;
    var active_quote: ?u8 = null;
    var i: usize = 0;

    while (i < s.len) {
        const c = s[i];
        if (active_quote) |q| {
            if (c == '\\' and i + 1 < s.len) {
                i += 2;
                continue;
            }
            if (c == q) active_quote = null;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            active_quote = c;
            i += 1;
            continue;
        }
        if (c == '(') {
            paren_depth += 1;
        } else if (c == ')') {
            if (paren_depth == 0) return false;
            paren_depth -= 1;
        } else if (c == '[') {
            bracket_depth += 1;
        } else if (c == ']') {
            if (bracket_depth == 0) return false;
            bracket_depth -= 1;
        } else if (c == '{') {
            brace_depth += 1;
        } else if (c == '}') {
            if (brace_depth == 0) return false;
            brace_depth -= 1;
        } else if (c == ';' and paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
            return false;
        }
        i += 1;
    }

    return paren_depth == 0 and bracket_depth == 0 and brace_depth == 0 and active_quote == null;
}

fn isValidCustomPropertyName(name: []const u8) bool {
    if (name.len < 3 or name[0] != '-' or name[1] != '-') return false;
    for (name[2..]) |c| if (!vss_parser.isIdentChar(c)) return false;
    return true;
}

fn extractBalancedParenSpan(input: []const u8, open_paren_idx: usize) ?struct { inner: []const u8, next_index: usize } {
    if (open_paren_idx >= input.len or input[open_paren_idx] != '(') return null;
    var i = open_paren_idx + 1;
    const start = i;
    var depth: usize = 1;
    var active_quote: ?u8 = null;

    while (i < input.len and depth > 0) {
        const c = input[i];
        if (active_quote) |q| {
            if (c == '\\' and i + 1 < input.len) {
                i += 2;
                continue;
            }
            if (c == q) active_quote = null;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            active_quote = c;
            i += 1;
            continue;
        }
        if (c == '(') {
            depth += 1;
        } else if (c == ')') {
            depth -= 1;
            if (depth == 0) {
                return .{ .inner = input[start..i], .next_index = i + 1 };
            }
        }
        i += 1;
    }
    return null;
}

fn splitFirstTopLevelComma(input: []const u8) struct { head: []const u8, tail: ?[]const u8 } {
    var paren_depth: usize = 0;
    var bracket_depth: usize = 0;
    var brace_depth: usize = 0;
    var active_quote: ?u8 = null;
    var i: usize = 0;

    while (i < input.len) {
        const c = input[i];
        if (active_quote) |q| {
            if (c == '\\' and i + 1 < input.len) {
                i += 2;
                continue;
            }
            if (c == q) active_quote = null;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            active_quote = c;
            i += 1;
            continue;
        }
        if (c == '(') {
            paren_depth += 1;
        } else if (c == ')' and paren_depth > 0) {
            paren_depth -= 1;
        } else if (c == '[') {
            bracket_depth += 1;
        } else if (c == ']' and bracket_depth > 0) {
            bracket_depth -= 1;
        } else if (c == '{') {
            brace_depth += 1;
        } else if (c == '}' and brace_depth > 0) {
            brace_depth -= 1;
        } else if (c == ',' and paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
            return .{ .head = input[0..i], .tail = input[i + 1 ..] };
        }
        i += 1;
    }
    return .{ .head = input, .tail = null };
}

// ============================================================================
// Main Document Resolution Entry Points
// ============================================================================

/// Runs the complete VSS 1.0 Core pipeline (dialect filtering, `@import` resolution,
/// `@layer` ordering, `@media`/`@supports` evaluation, iterative 2-pass cascade, `var()`/`attr()`,
/// `reset;`, inline `style="..."` folding, and `style_table` interning).
pub fn resolveDocument(
    allocator: Allocator,
    root: *const types.SubtreeNode,
    stylesheets: []const StylesheetSource,
    registry: *const std.StringHashMapUnmanaged(StylesheetSource),
    inline_blocks: []const types.InlineStyleBlock,
    env: *const MediaEnvironment,
    caps: *const types.DialectCapabilities,
    probe_fn: ?ProbeFn,
    probe_ctx: ?*anyopaque,
) Allocator.Error!ResolveResult {
    var local_cache = SupportsCache.init();
    defer local_cache.deinit(allocator);
    return resolveDocumentWithCache(
        allocator,
        root,
        stylesheets,
        registry,
        inline_blocks,
        env,
        caps,
        probe_fn,
        probe_ctx,
        &local_cache,
    );
}

const RuleDependencyFlags = struct {
    uses_empty_pseudo: bool = false,
    has_has_pseudo: bool = false,
    has_sibling_combinator: bool = false,
    has_nth_of_selector: bool = false,
    has_focus_within: bool = false,
    has_hover: bool = false,
    has_default: bool = false,
    uses_validity: bool = false,
    /// Those with `:valid` or `:invalid`, which can also match a form
    validity_selectors: std.ArrayList([]const vss_parser.SimpleSelector) = .empty,
};

fn scanSelectorFlags(aa: Allocator, rule: CompiledRule, flags: *RuleDependencyFlags) Allocator.Error!void {
    for (rule.selectors) |sel| try scanSelectorFlagsComplex(aa, sel, flags);
}

fn scanSelectorFlagsComplex(aa: Allocator, sel: vss_parser.ComplexSelector, flags: *RuleDependencyFlags) Allocator.Error!void {
    try scanSelectorFlagsCompound(aa, sel.head, flags);
    for (sel.tail) |seg| {
        if (seg.combinator == .next_sibling or seg.combinator == .subsequent_sibling) {
            flags.has_sibling_combinator = true;
        }
        try scanSelectorFlagsCompound(aa, seg.compound, flags);
    }
}

fn scanSelectorFlagsCompound(aa: Allocator, compound: vss_parser.CompoundSelector, flags: *RuleDependencyFlags) Allocator.Error!void {
    for (compound.simples) |simple| {
        switch (simple) {
            .pseudo_class => |pc| switch (pc) {
                .empty => flags.uses_empty_pseudo = true,
                .focus_within => flags.has_focus_within = true,
                .hover => flags.has_hover = true,
                .valid, .invalid => {
                    flags.uses_validity = true;
                    try flags.validity_selectors.append(aa, compound.simples);
                },
                .user_valid, .user_invalid => flags.uses_validity = true,
                .default => flags.has_default = true,
                .has_selectors => |list| {
                    flags.has_has_pseudo = true;
                    for (list) |r| try scanSelectorFlagsComplex(aa, r.selector, flags);
                },
                .is_selectors, .where_selectors, .not_selectors => |list| {
                    for (list) |s| try scanSelectorFlagsComplex(aa, s, flags);
                },
                .nth_child, .nth_last_child => |expr| {
                    if (expr.of_selectors) |of_list| {
                        flags.has_nth_of_selector = true;
                        for (of_list) |s| try scanSelectorFlagsComplex(aa, s, flags);
                    }
                },
                else => {},
            },
            else => {},
        }
    }
}

/// Same as `resolveDocument` but reuses a caller-managed `SupportsCache` across multiple resolves.
pub fn resolveDocumentWithCache(
    allocator: Allocator,
    root: *const types.SubtreeNode,
    stylesheets: []const StylesheetSource,
    registry: *const std.StringHashMapUnmanaged(StylesheetSource),
    inline_blocks: []const types.InlineStyleBlock,
    env: *const MediaEnvironment,
    caps: *const types.DialectCapabilities,
    probe_fn: ?ProbeFn,
    probe_ctx: ?*anyopaque,
    supports_cache: *SupportsCache,
) Allocator.Error!ResolveResult {
    return resolveDocumentWithOptions(
        allocator,
        root,
        stylesheets,
        registry,
        inline_blocks,
        env,
        caps,
        probe_fn,
        probe_ctx,
        .{ .supports_cache = supports_cache },
    );
}

/// Full-featured VSS 1.0 resolver supporting persistent `SupportsCache`, persistent
/// `StylesheetAstCache`, and targeted dirty-subtree cascade resolution.
pub fn resolveDocumentWithOptions(
    allocator: Allocator,
    root: *const types.SubtreeNode,
    stylesheets: []const StylesheetSource,
    registry: *const std.StringHashMapUnmanaged(StylesheetSource),
    inline_blocks: []const types.InlineStyleBlock,
    env: *const MediaEnvironment,
    caps: *const types.DialectCapabilities,
    probe_fn: ?ProbeFn,
    probe_ctx: ?*anyopaque,
    opts: ResolveOptions,
) Allocator.Error!ResolveResult {
    var owned_supports_cache = SupportsCache.init();
    defer owned_supports_cache.deinit(allocator);
    const supports_cache: *SupportsCache = opts.supports_cache orelse &owned_supports_cache;

    var work_arena = std.heap.ArenaAllocator.init(allocator);
    defer work_arena.deinit();
    const aa = work_arena.allocator();

    // 1. Compile all stylesheets + inline <style> blocks with @import, @layer, and AST caching.
    var compiler = try StylesheetCompiler.init(aa, allocator, caps.dialect, registry, opts.ast_cache, opts.policy);
    defer compiler.deinitSheets();

    for (stylesheets) |*sheet| try compiler.addStylesheet(sheet);

    for (inline_blocks) |blk| {
        var import_stack: std.StringHashMapUnmanaged(void) = .empty;
        try compiler.processSource(
            blk.body,
            null,
            true,
            blk.media_type,
            0,
            &.{},
            &.{},
            0,
            &import_stack,
        );
    }

    try compiler.assignLayerRanks();

    var dormant = try StylesheetCompiler.init(aa, allocator, caps.dialect, registry, opts.ast_cache, opts.policy);
    defer dormant.deinitSheets();
    for (opts.dormant_stylesheets) |*sheet| try dormant.addStylesheet(sheet);

    // 2. Flatten DOM iteratively (zero recursion, 2,000+ depth safe).
    const flat = try flattenTreeIteratively(aa, root, &opts);

    // 3. Evaluate @media and @supports guards once per rule and per @font-face.
    var preparation = Preparation{
        .names = if (opts.elements) |known| known.manifest.prepared_modifiers else &.{},
        .rule_lists = .{ compiler.rules.items, dormant.rules.items },
        .flat = flat,
    };
    var rule_flags = RuleDependencyFlags{};
    var idle_rule_flags = RuleDependencyFlags{};
    var rules: std.ArrayList(CompiledRule) = .empty;
    // They only say what the client has to prepare for.
    var idle_rules: std.ArrayList(CompiledRule) = .empty;
    for (preparation.rule_lists, [_]bool{ false, true }) |list, is_dormant| for (list) |compiled| {
        var rule = compiled;
        var active = !is_dormant;
        for (rule.media_guards) |mq| {
            if (!active) break;
            active = evaluateMediaQueryList(mq, env);
        }
        for (rule.supports_guards) |sc| {
            if (!active) break;
            active = try supports_cache.evaluate(allocator, sc, caps, probe_fn, probe_ctx);
        }
        rule.prepared_modifiers = try preparation.modifiersOf(aa, rule.statements);
        const is_used = active or rule.prepared_modifiers != 0;
        try scanSelectorFlags(aa, rule, if (is_used) &rule_flags else &idle_rule_flags);
        if (is_used) try (if (active) &rules else &idle_rules).append(aa, rule);
    };
    const active_count = rules.items.len;
    try rules.appendSlice(aa, idle_rules.items);

    // The patterns of a page can need a lot of memory for a moment, so they do not get it from the arena.
    var checks = Checks{ .patterns = .init(allocator), .known = &.{} };
    defer checks.patterns.deinit();
    if (rule_flags.uses_validity or rule_flags.has_default) {
        checks.known = try aa.alloc(?Validity, flat.len);
        @memset(checks.known, null);
        try connectForms(aa, flat, &checks);
    }

    var out_font_faces: std.ArrayList(types.FontFacePayload) = .empty;
    errdefer {
        for (out_font_faces.items) |*ff| ff.deinit(allocator);
        out_font_faces.deinit(allocator);
    }
    var seen_fonts: std.StringHashMapUnmanaged(void) = .empty;

    for (compiler.font_faces.items) |gff| {
        var active = true;
        for (gff.media_guards) |mq| {
            if (!evaluateMediaQueryList(mq, env)) {
                active = false;
                break;
            }
        }
        if (!active) continue;
        for (gff.supports_guards) |sc| {
            if (!(try supports_cache.evaluate(allocator, sc, caps, probe_fn, probe_ctx))) {
                active = false;
                break;
            }
        }
        if (!active) continue;

        const dedup_key = try std.fmt.allocPrint(
            aa,
            "{d}\x00{s}\x00{s}\x00{d}\x00{d}\x00{d}",
            .{
                gff.payload.node_id,
                gff.payload.family,
                gff.payload.src_url orelse "",
                gff.payload.weight,
                @intFromEnum(gff.payload.style),
                @intFromEnum(gff.payload.display),
            },
        );
        const gop = try seen_fonts.getOrPut(aa, dedup_key);
        if (!gop.found_existing) {
            var cloned_ff = try gff.payload.clone(allocator);
            errdefer cloned_ff.deinit(allocator);
            try out_font_faces.append(allocator, cloned_ff);
        }
    }

    // 4. Build rightmost-selector index over the rules.
    const rule_index = try RuleIndex.build(aa, rules.items);

    // 5. Bottom-up pass: propagate `:focus-within` (`has_focused_descendant`) in O(N).
    var rev_i = flat.len;
    while (rev_i > 0) {
        rev_i -= 1;
        if (flat[rev_i].in_inert_subtree) continue;
        if ((flat[rev_i].node.interaction_states & types.InteractionStates.focus) != 0 or flat[rev_i].has_focused_descendant) {
            if (flat[rev_i].parent_index) |pidx| {
                flat[pidx].has_focused_descendant = true;
            }
        }
    }

    // 5b. Compute dirty-subtree mask when targeted dirty_node_ids are provided and no `:has()` rules exist.
    var use_dirty_filter = false;
    var is_dirty: []bool = &.{};
    var is_ancestor_of_dirty: []bool = &.{};
    if (opts.dirty_node_ids) |dirty_ids| {
        if (dirty_ids.len > 0 and !rule_flags.has_has_pseudo) {
            use_dirty_filter = true;
            is_dirty = try aa.alloc(bool, flat.len);
            @memset(is_dirty, false);
            const focus_anc_dirty = try aa.alloc(bool, flat.len);
            @memset(focus_anc_dirty, false);
            is_ancestor_of_dirty = try aa.alloc(bool, flat.len);
            @memset(is_ancestor_of_dirty, false);

            var dirty_id_set: std.AutoHashMapUnmanaged(types.NodeID, void) = .empty;
            try dirty_id_set.ensureTotalCapacity(aa, @intCast(dirty_ids.len));
            for (dirty_ids) |did| dirty_id_set.putAssumeCapacity(did, {});

            for (flat, 0..) |*fn_node, idx| {
                // Another button can be the first one now.
                const is_button = rule_flags.has_default and fn_node.kind == .submit;
                if (is_button or (!fn_node.is_shell and dirty_id_set.contains(fn_node.node.id))) markDirty(flat, &rule_flags, is_dirty, idx);
            }
            markDescendantsDirty(flat, is_dirty);

            // A form can become right or wrong with its controls.
            if (rule_flags.validity_selectors.items.len > 0) {
                for (flat, 0..) |*fn_node, idx| {
                    const form = fn_node.form orelse continue;
                    if (!is_dirty[idx] or is_dirty[form]) continue;
                    for (rule_flags.validity_selectors.items) |simples| {
                        if (!try matchesCompoundSimples(aa, simples, form, flat, .sometimes)) continue;
                        markDirty(flat, &rule_flags, is_dirty, form);
                        break;
                    }
                }
                markDescendantsDirty(flat, is_dirty);
            }

            // Upward pass for `:focus-within` ancestors (without dirtying unrelated sibling subtrees).
            if (rule_flags.has_focus_within) {
                var r_i = flat.len;
                while (r_i > 0) {
                    r_i -= 1;
                    if (is_dirty[r_i] or focus_anc_dirty[r_i]) {
                        if (flat[r_i].parent_index) |pidx| {
                            focus_anc_dirty[pidx] = true;
                        }
                    }
                }
                for (0..flat.len) |idx| {
                    if (focus_anc_dirty[idx]) is_dirty[idx] = true;
                }
            }

            // Upward pass: mark ancestors of dirty nodes so inherited `--custom-props` are computed.
            var a_i = flat.len;
            while (a_i > 0) {
                a_i -= 1;
                if (is_dirty[a_i] or is_ancestor_of_dirty[a_i]) {
                    if (flat[a_i].parent_index) |pidx| {
                        is_ancestor_of_dirty[pidx] = true;
                    }
                }
            }
        }
    }

    // 6. Top-down 2-pass cascade + style_table interning.
    const attribute_references = if (opts.elements) |known| known.manifest.attribute_references else &.{};
    var style_table: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (style_table.items) |s| allocator.free(s);
        style_table.deinit(allocator);
    }
    var index_by_stmt: std.StringHashMapUnmanaged(u32) = .empty;
    defer index_by_stmt.deinit(allocator);

    var node_style_indices: std.AutoHashMapUnmanaged(types.NodeID, []u32) = .empty;
    errdefer {
        var it = node_style_indices.valueIterator();
        while (it.next()) |sl| if (sl.*.len > 0) allocator.free(sl.*);
        node_style_indices.deinit(allocator);
    }
    var prepared_modifiers: std.AutoHashMapUnmanaged(types.NodeID, u8) = .empty;
    errdefer prepared_modifiers.deinit(allocator);

    var all_diags: std.ArrayList(vss_parser.Diagnostic) = .empty;
    for (compiler.diagnostics.items) |d| try all_diags.append(aa, d);

    const MatchedRule = struct { rule_idx: usize, specificity: vss_parser.Specificity };
    const SortCtx = struct {
        rules: []const CompiledRule,
        fn lessThan(ctx: @This(), lhs: MatchedRule, rhs: MatchedRule) bool {
            const r1 = ctx.rules[lhs.rule_idx];
            const r2 = ctx.rules[rhs.rule_idx];
            if (r1.layer_rank != r2.layer_rank) return r1.layer_rank < r2.layer_rank;
            if (!lhs.specificity.eql(rhs.specificity)) return lhs.specificity.lessThan(rhs.specificity);
            return r1.source_order < r2.source_order;
        }
    };

    var matcher = RuleMatcher{ .aa = aa, .rules = rules.items, .active_count = active_count, .flat = flat };
    var matched_order: std.ArrayList(MatchedRule) = .empty;

    for (0..flat.len) |idx| {
        // Maintain O(1) parent-linked custom property inheritance chain.
        if (flat[idx].parent_index) |pidx| {
            flat[idx].custom_prop_chain_prev = if (flat[pidx].own_custom_props.count() > 0)
                pidx
            else
                flat[pidx].custom_prop_chain_prev;
        }

        if (flat[idx].node.kind != .element or flat[idx].in_inert_subtree) {
            continue;
        }
        if (use_dirty_filter and !is_dirty[idx] and !is_ancestor_of_dirty[idx]) {
            continue;
        }
        const need_phase2 = !use_dirty_filter or is_dirty[idx];

        matcher.matched.clearRetainingCapacity();
        matcher.prepared_modifiers = 0;
        matched_order.clearRetainingCapacity();

        // Candidate collection via rightmost-selector index.
        if (flat[idx].id_attr) |id_val| {
            if (rule_index.by_id.get(id_val)) |bucket| try matcher.consider(bucket.items, idx);
        }
        for (flat[idx].class_tokens) |cls| {
            if (rule_index.by_class.get(cls)) |bucket| try matcher.consider(bucket.items, idx);
        }
        if (rule_index.by_tag.get(flat[idx].node.tag_name)) |bucket| try matcher.consider(bucket.items, idx);
        if (flat[idx].slot_attr) |slot_val| {
            if (rule_index.by_slot.get(slot_val)) |bucket| try matcher.consider(bucket.items, idx);
        }
        try matcher.consider(rule_index.universal.items, idx);

        if (matcher.matched.count() > 0) {
            var it = matcher.matched.iterator();
            while (it.next()) |e| {
                try matched_order.append(aa, .{ .rule_idx = e.key_ptr.*, .specificity = e.value_ptr.* });
            }
            std.mem.sort(MatchedRule, matched_order.items, SortCtx{ .rules = rules.items }, SortCtx.lessThan);
        }

        // Parse inline `style="..."` into work arena so its custom props survive for descendants!
        var inline_parsed: ?vss_parser.InlineStyleResult = null;
        if (flat[idx].style) |raw_style| {
            if (raw_style.len > 0) {
                const parsed_inline = try vss_parser.parseInlineStyle(aa, raw_style);
                for (parsed_inline.diagnostics) |d| try all_diags.append(aa, d);
                inline_parsed = parsed_inline;
            }
        }

        // Phase 1: Custom properties (ascending cascade order, inline last, last-writer-wins).
        for (matched_order.items) |m| {
            for (rules.items[m.rule_idx].custom_properties) |decl| {
                try flat[idx].own_custom_props.put(aa, decl.name, .{ .raw = decl.value });
            }
        }
        if (inline_parsed) |ip| {
            for (ip.custom_properties) |decl| {
                try flat[idx].own_custom_props.put(aa, decl.name, .{ .raw = decl.value });
            }
        }

        // Phase 2: Ordered modifier statements + `reset;` + `var()`/`attr()` + inline folding.
        if (!need_phase2 or flat[idx].is_shell) continue;

        var resolved_mods: std.ArrayList([]const u8) = .empty;
        for (matched_order.items) |m| {
            const rule = &rules.items[m.rule_idx];
            for (rule.statements) |stmt| {
                switch (stmt) {
                    .reset => resolved_mods.clearRetainingCapacity(),
                    .modifier => |raw_stmt| {
                        try appendResolved(aa, raw_stmt, rule.stylesheet, attribute_references, flat, idx, caps.dialect, &all_diags, &resolved_mods);
                    },
                }
            }
        }
        if (inline_parsed) |ip| {
            for (ip.statements) |stmt| {
                switch (stmt) {
                    .reset => resolved_mods.clearRetainingCapacity(),
                    .modifier => |raw_stmt| {
                        try appendResolved(aa, raw_stmt, null, attribute_references, flat, idx, caps.dialect, &all_diags, &resolved_mods);
                    },
                }
            }
        }

        var prepared = matcher.prepared_modifiers;
        if (inline_parsed) |ip| prepared |= try preparation.modifiersOf(aa, ip.statements);
        if (prepared != 0) try prepared_modifiers.put(allocator, flat[idx].node.id, prepared);

        // Intern resolved statements into style_table & attach index slice for this node.
        if (resolved_mods.items.len == 0) {
            try node_style_indices.put(allocator, flat[idx].node.id, &.{});
        } else {
            const indices = try allocator.alloc(u32, resolved_mods.items.len);
            errdefer allocator.free(indices);
            for (resolved_mods.items, 0..) |stmt, si| {
                if (index_by_stmt.get(stmt)) |existing_idx| {
                    indices[si] = existing_idx;
                } else {
                    // Reserve capacity in both structures BEFORE allocating `owned_stmt`
                    // so `style_table` and `index_by_stmt` commit atomically with zero double-free!
                    try style_table.ensureUnusedCapacity(allocator, 1);
                    try index_by_stmt.ensureUnusedCapacity(allocator, 1);
                    const owned_stmt = try allocator.dupe(u8, stmt);
                    const new_idx: u32 = @intCast(style_table.items.len);
                    style_table.appendAssumeCapacity(owned_stmt);
                    index_by_stmt.putAssumeCapacity(owned_stmt, new_idx);
                    indices[si] = new_idx;
                }
            }
            try node_style_indices.put(allocator, flat[idx].node.id, indices);
        }
    }

    // Clone accumulated diagnostics onto caller's allocator.
    var out_diags: std.ArrayList(vss_parser.Diagnostic) = .empty;
    errdefer {
        for (out_diags.items) |*d| d.deinit(allocator);
        out_diags.deinit(allocator);
    }
    for (all_diags.items) |d| {
        var cloned_d = try d.clone(allocator);
        errdefer cloned_d.deinit(allocator);
        try out_diags.append(allocator, cloned_d);
    }

    const owned_style_table = try style_table.toOwnedSlice(allocator);
    errdefer types.freeStringSlice(allocator, owned_style_table);
    const owned_font_faces = try out_font_faces.toOwnedSlice(allocator);
    errdefer {
        for (owned_font_faces) |*ff| ff.deinit(allocator);
        if (owned_font_faces.len > 0) allocator.free(owned_font_faces);
    }
    const owned_diags = try out_diags.toOwnedSlice(allocator);

    return .{
        .style_table = owned_style_table,
        .node_style_indices = node_style_indices,
        .font_faces = owned_font_faces,
        .diagnostics = owned_diags,
        .uses_empty_pseudo = rule_flags.uses_empty_pseudo,
        .prepared_modifiers = prepared_modifiers,
        .uses_hover = rule_flags.has_hover or idle_rule_flags.has_hover,
        .uses_validity = rule_flags.uses_validity,
        .is_partial_dirty_result = use_dirty_filter,
    };
}

/// Marks a changed node, and its siblings if a rule can see from them what has changed.
fn markDirty(flat: []const FlatNode, flags: *const RuleDependencyFlags, is_dirty: []bool, idx: usize) void {
    is_dirty[idx] = true;
    if (flags.has_sibling_combinator) {
        var sibling = flat[idx].next_element_sibling;
        while (sibling) |next| : (sibling = flat[next].next_element_sibling) is_dirty[next] = true;
    }
    if (flags.has_nth_of_selector) if (flat[idx].parent_index) |parent| {
        for (flat[parent].element_child_indices.items) |child| is_dirty[child] = true;
    };
}

/// A parent always comes before its children.
fn markDescendantsDirty(flat: []const FlatNode, is_dirty: []bool) void {
    for (flat, 0..) |*fn_node, idx| if (fn_node.parent_index) |parent| {
        if (is_dirty[parent]) is_dirty[idx] = true;
    };
}

/// Finds the rules that match one element after the other.
const RuleMatcher = struct {
    aa: Allocator,
    rules: []const CompiledRule,
    /// The rules from here on do not apply now. They only say what the client has to prepare for.
    active_count: usize,
    flat: []const FlatNode,
    matched: std.AutoHashMapUnmanaged(usize, vss_parser.Specificity) = .empty,
    /// What a rule can apply to this element without a change of the page (see `Preparation`).
    prepared_modifiers: u8 = 0,

    fn consider(self: *RuleMatcher, bucket: []const IndexedSelectorRef, idx: usize) Allocator.Error!void {
        for (bucket) |ref| {
            const rule = &self.rules[ref.rule_idx];
            const sel = rule.selectors[ref.selector_idx];
            if (rule.prepared_modifiers & ~self.prepared_modifiers != 0) {
                if (try matchesComplexSelector(self.aa, sel, idx, self.flat, .sometimes)) {
                    self.prepared_modifiers |= rule.prepared_modifiers;
                }
            }
            if (ref.rule_idx >= self.active_count) continue;
            if (self.matched.get(ref.rule_idx)) |existing| {
                if (existing.greaterThanOrEqual(sel.specificity)) continue;
            }
            if (try matchesComplexSelector(self.aa, sel, idx, self.flat, .now)) {
                try self.matched.put(self.aa, ref.rule_idx, sel.specificity);
            }
        }
    }
};

// ============================================================================
// Wire Encode / Decode Helpers (`crane_vss_resolve`)
// ============================================================================

pub fn encodeResolveRequest(allocator: Allocator, req: *const ResolveRequest) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();

    try enc.writeU32(wire.WIRE_MAGIC);
    try enc.writeSubtreeNode(&req.root);

    try enc.writeU32(@intCast(req.stylesheets.len));
    for (req.stylesheets) |s| {
        try enc.writeStr(s.url);
        try enc.writeOptStr(s.content_type);
        try enc.writeStr(s.body);
    }

    try enc.writeU32(@intCast(req.registry.count()));
    var reg_it = req.registry.iterator();
    while (reg_it.next()) |e| {
        try enc.writeStr(e.key_ptr.*);
        try enc.writeStr(e.value_ptr.url);
        try enc.writeOptStr(e.value_ptr.content_type);
        try enc.writeStr(e.value_ptr.body);
    }

    try enc.writeU32(@intCast(req.inline_blocks.len));
    for (req.inline_blocks) |blk| {
        try enc.writeOptStr(blk.media_type);
        try enc.writeStr(blk.body);
    }

    try enc.writeF64(req.env.viewport_width);
    try enc.writeF64(req.env.viewport_height);
    try enc.writeF64(req.env.scale_factor);
    try enc.writeU8(@intFromEnum(req.env.color_scheme));
    try enc.writeBool(req.env.reduced_motion);
    try enc.writeBool(req.env.high_contrast);
    if (req.env.profile) |*p| {
        try enc.writeU8(1);
        try enc.writeClientProfile(p);
    } else {
        try enc.writeU8(0);
    }

    try enc.writeDialectCapabilities(&req.capabilities);
    return enc.toOwnedSlice();
}

pub fn decodeResolveRequest(allocator: Allocator, data: []const u8) wire.WireError!ResolveRequest {
    var dec = wire.Decoder.init(data);
    const magic = try dec.readU32();
    if (magic != wire.WIRE_MAGIC) return error.InvalidMagic;

    var root = try dec.readSubtreeNode(allocator);
    errdefer root.deinit(allocator);

    const sheet_count = try dec.readU32();
    try dec.checkListPrealloc(sheet_count, wire.MAX_LIST_ITEMS, 9);
    const sheets: []StylesheetSource = if (sheet_count == 0) &.{} else try allocator.alloc(StylesheetSource, sheet_count);
    var sheets_built: usize = 0;
    errdefer {
        for (sheets[0..sheets_built]) |*s| s.deinit(allocator);
        if (sheet_count > 0) allocator.free(sheets);
    }
    for (0..sheet_count) |i| {
        const u = try dec.readStrOwned(allocator);
        errdefer if (u.len > 0) allocator.free(u);
        const ct = try dec.readOptStrOwned(allocator);
        errdefer if (ct) |c| allocator.free(c);
        const body = try dec.readStrOwned(allocator);
        sheets[i] = .{ .url = u, .content_type = ct, .body = body };
        sheets_built = i + 1;
    }

    const reg_count = try dec.readU32();
    try dec.checkListPrealloc(reg_count, wire.MAX_LIST_ITEMS, 13);
    var registry: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
    errdefer {
        var it = registry.iterator();
        while (it.next()) |e| {
            if (e.key_ptr.*.len > 0) allocator.free(e.key_ptr.*);
            e.value_ptr.deinit(allocator);
        }
        registry.deinit(allocator);
    }
    for (0..reg_count) |_| {
        const key = try dec.readStrOwned(allocator);
        errdefer if (key.len > 0) allocator.free(key);
        const u = try dec.readStrOwned(allocator);
        errdefer if (u.len > 0) allocator.free(u);
        const ct = try dec.readOptStrOwned(allocator);
        errdefer if (ct) |c| allocator.free(c);
        const body = try dec.readStrOwned(allocator);
        errdefer if (body.len > 0) allocator.free(body);

        const gop = try registry.getOrPut(allocator, key);
        if (gop.found_existing) {
            if (key.len > 0) allocator.free(key);
            gop.value_ptr.deinit(allocator);
        }
        gop.value_ptr.* = .{ .url = u, .content_type = ct, .body = body };
    }

    const inline_count = try dec.readU32();
    try dec.checkListPrealloc(inline_count, wire.MAX_LIST_ITEMS, 5);
    const inline_blocks: []types.InlineStyleBlock = if (inline_count == 0) &.{} else try allocator.alloc(types.InlineStyleBlock, inline_count);
    var inlines_built: usize = 0;
    errdefer {
        for (inline_blocks[0..inlines_built]) |*b| b.deinit(allocator);
        if (inline_count > 0) allocator.free(inline_blocks);
    }
    for (0..inline_count) |i| {
        const mt = try dec.readOptStrOwned(allocator);
        errdefer if (mt) |m| allocator.free(m);
        const body = try allocator.dupe(u8, try dec.readStrBorrowed());
        inline_blocks[i] = .{ .media_type = mt, .body = body };
        inlines_built = i + 1;
    }

    const vw = try dec.readF64();
    const vh = try dec.readF64();
    const sf = try dec.readF64();
    const cs = std.enums.fromInt(types.ColorScheme, try dec.readU8()) orelse return error.InvalidTag;
    const rm = try dec.readBool();
    const hc = try dec.readBool();
    const has_prof = try dec.readU8();
    var prof: ?types.ClientProfile = if (has_prof != 0) try dec.readClientProfile(allocator) else null;
    errdefer if (prof) |*p| p.deinit(allocator);

    var caps = try dec.readDialectCapabilities(allocator);
    errdefer caps.deinit(allocator);

    return .{
        .root = root,
        .stylesheets = sheets,
        .registry = registry,
        .inline_blocks = inline_blocks,
        .env = .{
            .viewport_width = vw,
            .viewport_height = vh,
            .scale_factor = sf,
            .color_scheme = cs,
            .reduced_motion = rm,
            .high_contrast = hc,
            .profile = prof,
        },
        .capabilities = caps,
    };
}

pub fn encodeResolveResult(allocator: Allocator, res: *const ResolveResult) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();

    try enc.writeU32(wire.WIRE_MAGIC);
    try enc.writeStrList(res.style_table);

    // Sort node IDs ascending for deterministic wire output.
    const count = res.node_style_indices.count();
    const sorted_ids = try allocator.alloc(types.NodeID, count);
    defer allocator.free(sorted_ids);
    var k_it = res.node_style_indices.keyIterator();
    var k_i: usize = 0;
    while (k_it.next()) |kp| : (k_i += 1) {
        sorted_ids[k_i] = kp.*;
    }
    std.mem.sort(types.NodeID, sorted_ids, {}, struct {
        fn lt(_: void, a: types.NodeID, b: types.NodeID) bool {
            return a < b;
        }
    }.lt);

    try enc.writeU32(@intCast(count));
    for (sorted_ids) |nid| {
        const indices = res.node_style_indices.get(nid).?;
        try enc.writeU64(nid);
        try enc.writeU32(@intCast(indices.len));
        for (indices) |idx| try enc.writeU32(idx);
    }

    try enc.writeU32(@intCast(res.font_faces.len));
    for (res.font_faces) |*ff| try enc.writeFontFacePayload(ff);

    try enc.writeU32(@intCast(res.diagnostics.len));
    for (res.diagnostics) |d| {
        try enc.writeU8(@intFromEnum(d.severity));
        try enc.writeStr(d.message);
    }

    return enc.toOwnedSlice();
}

pub fn decodeResolveResult(allocator: Allocator, data: []const u8) wire.WireError!ResolveResult {
    var dec = wire.Decoder.init(data);
    const magic = try dec.readU32();
    if (magic != wire.WIRE_MAGIC) return error.InvalidMagic;

    const style_table = try dec.readStrListOwned(allocator);
    errdefer types.freeStringSlice(allocator, style_table);

    const map_count = try dec.readU32();
    try dec.checkListPrealloc(map_count, wire.MAX_LIST_ITEMS, 12);
    var node_map: std.AutoHashMapUnmanaged(types.NodeID, []u32) = .empty;
    errdefer {
        var it = node_map.valueIterator();
        while (it.next()) |sl| if (sl.*.len > 0) allocator.free(sl.*);
        node_map.deinit(allocator);
    }
    for (0..map_count) |_| {
        const nid = try dec.readU64();
        const idx_count = try dec.readU32();
        try dec.checkListPrealloc(idx_count, wire.MAX_LIST_ITEMS, 4);
        const indices: []u32 = if (idx_count == 0) &.{} else try allocator.alloc(u32, idx_count);
        errdefer if (idx_count > 0) allocator.free(indices);
        for (0..idx_count) |j| indices[j] = try dec.readU32();
        const gop = try node_map.getOrPut(allocator, nid);
        if (gop.found_existing and gop.value_ptr.*.len > 0) allocator.free(gop.value_ptr.*);
        gop.value_ptr.* = indices;
    }

    const ff_count = try dec.readU32();
    try dec.checkListPrealloc(ff_count, wire.MAX_LIST_ITEMS, wire.MIN_FONT_FACE_WIRE_BYTES);
    const font_faces: []types.FontFacePayload = if (ff_count == 0) &.{} else try allocator.alloc(types.FontFacePayload, ff_count);
    var ff_built: usize = 0;
    errdefer {
        for (font_faces[0..ff_built]) |*ff| ff.deinit(allocator);
        if (ff_count > 0) allocator.free(font_faces);
    }
    for (0..ff_count) |i| {
        font_faces[i] = try dec.readFontFacePayload(allocator);
        ff_built = i + 1;
    }

    const diag_count = try dec.readU32();
    try dec.checkListPrealloc(diag_count, wire.MAX_LIST_ITEMS, 5);
    const diags: []vss_parser.Diagnostic = if (diag_count == 0) &.{} else try allocator.alloc(vss_parser.Diagnostic, diag_count);
    var d_built: usize = 0;
    errdefer {
        for (diags[0..d_built]) |*d| d.deinit(allocator);
        if (diag_count > 0) allocator.free(diags);
    }
    for (0..diag_count) |i| {
        const sev = std.enums.fromInt(vss_parser.Severity, try dec.readU8()) orelse return error.InvalidTag;
        const msg = try dec.readStrOwned(allocator);
        diags[i] = .{ .severity = sev, .message = msg };
        d_built = i + 1;
    }

    return .{
        .style_table = style_table,
        .node_style_indices = node_map,
        .font_faces = font_faces,
        .diagnostics = diags,
    };
}

// ============================================================================
// Comprehensive Conformance & Stress Tests
// ============================================================================

fn expectNodeMods(res: *const ResolveResult, node_id: types.NodeID, expected: []const []const u8) !void {
    const indices = res.node_style_indices.get(node_id) orelse {
        return error.TestExpectedEqual;
    };
    try std.testing.expectEqual(expected.len, indices.len);
    for (expected, indices) |exp, idx| {
        try std.testing.expectEqualStrings(exp, res.style_table[idx]);
    }
}

test "@layer ordering, nested sublayers, anonymous layers, and unlayered highest priority" {
    const allocator = std.testing.allocator;
    var attrs = [_]types.KeyValue{
        .{ .key = "id", .value = "b" },
        .{ .key = "class", .value = "btn util" },
    };
    const btn = types.SubtreeNode{ .id = 2, .kind = .element, .tag_name = "Button", .attributes = &attrs };
    var children = [_]types.SubtreeNode{btn};
    const doc = types.SubtreeNode{ .id = 1, .kind = .document, .children = &children };

    const vss =
        \\@layer tokens, base, components, utilities;
        \\Button { m("unlayered-first-in-source"); }
        \\@layer utilities { .util { m("utilities"); } }
        \\@layer { .btn { m("anon-after-declared"); } }
        \\@layer components {
        \\  .btn { m("components-parent"); }
        \\  @layer buttons { #b { m("components.buttons-nested"); } }
        \\}
        \\@layer components.buttons { .btn { m("components.buttons-dotted"); } }
        \\@layer base { #b { m("base-id"); } }
    ;

    const sheets = [_]StylesheetSource{.{ .url = "https://app.example.com/app.vss", .content_type = "text/swiftui+vss", .body = vss }};
    var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
    const env = MediaEnvironment{};
    const caps = types.DialectCapabilities{ .dialect = "swiftui" };

    var res = try resolveDocument(allocator, &doc, &sheets, &reg, &.{}, &env, &caps, null, null);
    defer res.deinit(allocator);

    try expectNodeMods(&res, 2, &.{
        "m(\"base-id\")",
        "m(\"components.buttons-dotted\")",
        "m(\"components.buttons-nested\")",
        "m(\"components-parent\")",
        "m(\"utilities\")",
        "m(\"anon-after-declared\")",
        "m(\"unlayered-first-in-source\")",
    });
}

test "@import with layer, supports, media, relative URLs, depth cap 8, and cycle detection" {
    const allocator = std.testing.allocator;
    var attrs = [_]types.KeyValue{
        .{ .key = "id", .value = "btn" },
        .{ .key = "class", .value = "btn" },
    };
    const btn = types.SubtreeNode{ .id = 2, .kind = .element, .tag_name = "Button", .attributes = &attrs };
    var children = [_]types.SubtreeNode{btn};
    const doc = types.SubtreeNode{ .id = 1, .kind = .document, .children = &children };

    var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
    defer reg.deinit(allocator);
    try reg.put(allocator, "https://app.example.com/styles/tokens.vss", .{
        .url = "https://app.example.com/styles/tokens.vss",
        .content_type = "text/swiftui+vss",
        .body = ":root { --accent: #38bdf8; } .btn { m(\"from-tokens\"); }",
    });
    try reg.put(allocator, "https://app.example.com/shared/dark-buttons.vss", .{
        .url = "https://app.example.com/shared/dark-buttons.vss",
        .content_type = "text/swiftui+vss",
        .body = ".btn { m(\"from-dark-supported\"); tint(var(--accent)); }",
    });
    try reg.put(allocator, "https://app.example.com/styles/late.vss", .{
        .url = "https://app.example.com/styles/late.vss",
        .content_type = "text/swiftui+vss",
        .body = ".btn { m(\"from-late-MUST-NOT-APPLY\"); }",
    });

    const main_vss =
        \\@charset "utf-8";
        \\@layer tokens, components, utilities;
        \\@import url("./tokens.vss") layer(tokens);
        \\@import "../shared/dark-buttons.vss" layer(components.buttons) supports(padding()) (prefers-color-scheme: dark);
        \\@layer utilities { .btn { m("from-utilities"); } }
        \\@import url("./late.vss");
    ;
    const sheets = [_]StylesheetSource{.{
        .url = "https://app.example.com/styles/main.vss",
        .content_type = "text/swiftui+vss",
        .body = main_vss,
    }};
    const mods = [_][]const u8{"padding"};
    const caps = types.DialectCapabilities{ .dialect = "swiftui", .supported_modifiers = &mods };

    const dark_env = MediaEnvironment{ .color_scheme = .dark };
    var dark_res = try resolveDocument(allocator, &doc, &sheets, &reg, &.{}, &dark_env, &caps, null, null);
    defer dark_res.deinit(allocator);

    try expectNodeMods(&dark_res, 2, &.{
        "m(\"from-tokens\")",
        "m(\"from-dark-supported\")",
        "tint(#38bdf8)",
        "m(\"from-utilities\")",
    });

    const light_env = MediaEnvironment{ .color_scheme = .light };
    var light_res = try resolveDocument(allocator, &doc, &sheets, &reg, &.{}, &light_env, &caps, null, null);
    defer light_res.deinit(allocator);
    try expectNodeMods(&light_res, 2, &.{
        "m(\"from-tokens\")",
        "m(\"from-utilities\")",
    });

    // Cycle detection: a.vss -> b.vss -> a.vss
    var cyc_reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
    defer cyc_reg.deinit(allocator);
    try cyc_reg.put(allocator, "https://app.example.com/a.vss", .{
        .url = "https://app.example.com/a.vss",
        .content_type = "text/swiftui+vss",
        .body = "@import \"./b.vss\"; .btn { m(\"a\"); }",
    });
    try cyc_reg.put(allocator, "https://app.example.com/b.vss", .{
        .url = "https://app.example.com/b.vss",
        .content_type = "text/swiftui+vss",
        .body = "@import \"./a.vss\"; .btn { m(\"b\"); }",
    });
    const cyc_sheets = [_]StylesheetSource{cyc_reg.get("https://app.example.com/a.vss").?};
    var cyc_res = try resolveDocument(allocator, &doc, &cyc_sheets, &cyc_reg, &.{}, &light_env, &caps, null, null);
    defer cyc_res.deinit(allocator);
    try expectNodeMods(&cyc_res, 2, &.{ "m(\"b\")", "m(\"a\")" });
    var found_cycle_diag = false;
    for (cyc_res.diagnostics) |d| if (std.mem.indexOf(u8, d.message, "cycle") != null) {
        found_cycle_diag = true;
    };
    try std.testing.expect(found_cycle_diag);

    // Depth cap 8: s0 -> s1 -> ... -> s9 (s8 applies, s9 blocked)
    var depth_reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
    defer depth_reg.deinit(allocator);
    var url_bufs: [10][]u8 = undefined;
    var body_bufs: [10][]u8 = undefined;
    defer for (0..10) |i| {
        allocator.free(url_bufs[i]);
        allocator.free(body_bufs[i]);
    };
    for (0..10) |i| {
        url_bufs[i] = try std.fmt.allocPrint(allocator, "https://app.example.com/s{d}.vss", .{i});
        if (i < 9) {
            body_bufs[i] = try std.fmt.allocPrint(allocator, "@import \"./s{d}.vss\"; .btn {{ m(\"s{d}\"); }}", .{ i + 1, i });
        } else {
            body_bufs[i] = try allocator.dupe(u8, ".btn { m(\"s9-blocked\"); }");
        }
        try depth_reg.put(allocator, url_bufs[i], .{
            .url = url_bufs[i],
            .content_type = "text/swiftui+vss",
            .body = body_bufs[i],
        });
    }
    const d_sheets = [_]StylesheetSource{depth_reg.get(url_bufs[0]).?};
    var d_res = try resolveDocument(allocator, &doc, &d_sheets, &depth_reg, &.{}, &light_env, &caps, null, null);
    defer d_res.deinit(allocator);
    var found_s8 = false;
    var found_s9 = false;
    for (d_res.node_style_indices.get(2).?) |idx| {
        if (std.mem.eql(u8, d_res.style_table[idx], "m(\"s8\")")) found_s8 = true;
        if (std.mem.eql(u8, d_res.style_table[idx], "m(\"s9-blocked\")")) found_s9 = true;
    }
    try std.testing.expect(found_s8);
    try std.testing.expect(!found_s9);
}

test "@media evaluates standard, Apple/SwiftUI, Qt/Linux, TUI, range, OS version, and generic profile params" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var params = [_]types.KeyValue{
        .{ .key = "target", .value = "visionos" },
        .{ .key = "os", .value = "26.1" },
        .{ .key = "input", .value = "gaze" },
        .{ .key = "spatial", .value = "immersive" },
        .{ .key = "h-size", .value = "regular" },
        .{ .key = "v-size", .value = "compact" },
        .{ .key = "gamut", .value = "p3" },
        .{ .key = "dir", .value = "rtl" },
        .{ .key = "compositor", .value = "wayland" },
        .{ .key = "theme", .value = "adwaita" },
        .{ .key = "tiling", .value = "true" },
        .{ .key = "cols", .value = "120" },
        .{ .key = "rows", .value = "40" },
        .{ .key = "color-depth", .value = "256" },
        .{ .key = "unicode", .value = "true" },
        .{ .key = "mouse", .value = "sgr" },
        .{ .key = "custom-feature", .value = "ultra" },
    };
    const env = MediaEnvironment{
        .viewport_width = 900,
        .viewport_height = 600,
        .color_scheme = .dark,
        .reduced_motion = true,
        .high_contrast = true,
        .profile = .{ .dialect = "swiftui", .media_type = "text/swiftui+vml", .params = &params },
    };

    const true_queries = [_][]const u8{
        "(prefers-color-scheme: dark)",
        "(prefers-reduced-motion: reduce)",
        "(prefers-contrast: more)",
        "(orientation: landscape)",
        "(width >= 768px)",
        "(600px <= width <= 1024px)",
        "(height = 600px)",
        "(min-width: 768px)",
        "(target: visionos)",
        "(os >= 26.0)",
        "(18.0 <= os <= 26.1)",
        "(input: gaze)",
        "(hover: hover) and (pointer: coarse)",
        "(spatial: immersive)",
        "(spatial)",
        "(h-size: regular) and (v-size: compact)",
        "(dir: rtl)",
        "(compositor: wayland)",
        "(theme: adwaita)",
        "(tiling)",
        "(cols >= 80) and (rows >= 24)",
        "(min-cols: 100)",
        "(color-depth >= 256)",
        "(unicode: true) and (mouse: sgr)",
        "(custom-feature: ultra)",
        "not print",
        "(target: watchos), (target: visionos)",
    };
    for (true_queries) |q| {
        const ql = try vss_parser.parseMediaQueryList(aa, q);
        try std.testing.expect(evaluateMediaQueryList(ql, &env));
    }

    const false_queries = [_][]const u8{
        "(prefers-color-scheme: light)",
        "(max-width: 768px)",
        "(600px <= width <= 800px)",
        "(os >= 26.2)",
        "(target: ios)",
        "(cols >= 200)",
        "print",
    };
    for (false_queries) |q| {
        const ql = try vss_parser.parseMediaQueryList(aa, q);
        try std.testing.expect(!evaluateMediaQueryList(ql, &env));
    }
}

test "@supports evaluates element(), modifier(name), bare mod, zero-arg mod(), signature probe with memoization" {
    const allocator = std.testing.allocator;
    const ProbeState = struct {
        calls: usize = 0,
        fn probe(ctx: ?*anyopaque, stmt: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            return std.mem.eql(u8, stmt, "tabViewStyle(.sidebarAdaptable)") or
                std.mem.eql(u8, stmt, "padding()");
        }
    };

    var pstate = ProbeState{};
    const elems = [_][]const u8{ "VStack", "GlassEffectContainer" };
    const mods = [_][]const u8{ "padding", "glassEffect", "tabViewStyle" };
    const caps = types.DialectCapabilities{
        .dialect = "swiftui",
        .supported_elements = &elems,
        .supported_modifiers = &mods,
        .has_signature_probe = true,
    };

    var attrs = [_]types.KeyValue{.{ .key = "class", .value = "x" }};
    const node = types.SubtreeNode{ .id = 2, .kind = .element, .tag_name = "VStack", .attributes = &attrs };
    var ch = [_]types.SubtreeNode{node};
    const doc = types.SubtreeNode{ .id = 1, .kind = .document, .children = &ch };

    const vss =
        \\@supports (element(GlassEffectContainer)) { .x { m("el-hit"); } }
        \\@supports (element(glasseffectcontainer)) { .x { m("el-wrong-case"); } }
        \\@supports (glassEffect) { .x { m("bare-mod"); } }
        \\@supports (modifier(padding)) { .x { m("modifier-fn"); } }
        \\@supports not (unknownModifier) { .x { m("not-unknown"); } }
        \\@supports (padding()) and (tabViewStyle(.sidebarAdaptable)) { .x { m("sig-1"); } }
        \\@supports (tabViewStyle(   .sidebarAdaptable   )) or (unknownModifier) { .x { m("sig-2-cached"); } }
        \\@supports (tabViewStyle(.unsupportedStyle)) { .x { m("sig-false"); } }
        \\@supports not (not-valid-syntax???) { .x { m("not-malformed-false"); } }
    ;

    const sheets = [_]StylesheetSource{.{ .url = "/s.vss", .content_type = "text/swiftui+vss", .body = vss }};
    var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
    const env = MediaEnvironment{};

    var cache = SupportsCache.init();
    defer cache.deinit(allocator);

    var res1 = try resolveDocumentWithCache(allocator, &doc, &sheets, &reg, &.{}, &env, &caps, ProbeState.probe, &pstate, &cache);
    defer res1.deinit(allocator);

    try expectNodeMods(&res1, 2, &.{
        "m(\"el-hit\")",
        "m(\"bare-mod\")",
        "m(\"modifier-fn\")",
        "m(\"not-unknown\")",
        "m(\"sig-1\")",
        "m(\"sig-2-cached\")",
    });
    // 3 distinct call probes: padding(), tabViewStyle(.sidebarAdaptable), tabViewStyle(.unsupportedStyle).
    // Bare modifier names (glassEffect, modifier(padding), unknownModifier) did NOT invoke signature probe!
    try std.testing.expectEqual(@as(usize, 3), pstate.calls);

    // Second resolve with same cache triggers 0 additional probe calls!
    var res2 = try resolveDocumentWithCache(allocator, &doc, &sheets, &reg, &.{}, &env, &caps, ProbeState.probe, &pstate, &cache);
    defer res2.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), pstate.calls);
}

test "selectors: :is, :where, :not, :has, :nth-child, :hover, :disabled, nesting &, and ::slot" {
    const allocator = std.testing.allocator;

    var icon_attrs = [_]types.KeyValue{.{ .key = "class", .value = "icon" }};
    var title_attrs = [_]types.KeyValue{ .{ .key = "id", .value = "title" }, .{ .key = "template", .value = "header" } };
    var card_children = [_]types.SubtreeNode{
        .{ .id = 3, .kind = .element, .tag_name = "Image", .attributes = &icon_attrs },
        .{ .id = 4, .kind = .element, .tag_name = "Text", .attributes = &title_attrs },
    };
    var card_attrs = [_]types.KeyValue{ .{ .key = "id", .value = "card" }, .{ .key = "class", .value = "card" } };
    var btn_attrs = [_]types.KeyValue{ .{ .key = "id", .value = "btn" }, .{ .key = "disabled", .value = "true" } };
    var root_children = [_]types.SubtreeNode{
        .{
            .id = 2,
            .kind = .element,
            .tag_name = "HStack",
            .attributes = &card_attrs,
            .interaction_states = types.InteractionStates.hover,
            .children = &card_children,
        },
        .{
            .id = 5,
            .kind = .element,
            .tag_name = "Button",
            .attributes = &btn_attrs,
            .interaction_states = types.InteractionStates.disabled,
        },
    };
    var root_el_children = [_]types.SubtreeNode{
        .{ .id = 10, .kind = .element, .tag_name = "VStack", .children = &root_children },
    };
    const doc = types.SubtreeNode{ .id = 1, .kind = .document, .children = &root_el_children };

    const vss =
        \\:where(#card, :bogus-ignored) { m("where-0"); }
        \\HStack { m("type-1"); }
        \\.card {
        \\  &:hover { m("nested-hover"); }
        \\  & > Text#title { m("nested-child-title"); }
        \\  &:has(> Image.icon) { m("has-icon"); }
        \\  &:not(.muted) { m("not-muted"); }
        \\}
        \\HStack::slot(header) { m("slot-hdr"); }
        \\:is(#card, Button:disabled) { m("is-hi"); }
        \\VStack > :nth-child(2) { m("second-child"); }
    ;

    const sheets = [_]StylesheetSource{.{ .url = "/s.vss", .content_type = "text/vss", .body = vss }};
    var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
    const env = MediaEnvironment{};
    const caps = types.DialectCapabilities{ .dialect = "swiftui" };

    var res = try resolveDocument(allocator, &doc, &sheets, &reg, &.{}, &env, &caps, null, null);
    defer res.deinit(allocator);

    try expectNodeMods(&res, 2, &.{
        "m(\"where-0\")",
        "m(\"type-1\")",
        "m(\"nested-hover\")",
        "m(\"not-muted\")",
        "m(\"has-icon\")",
        "m(\"is-hi\")",
    });
    try expectNodeMods(&res, 4, &.{
        "m(\"slot-hdr\")",
        "m(\"nested-child-title\")",
    });
    try expectNodeMods(&res, 5, &.{
        "m(\"second-child\")",
        "m(\"is-hi\")",
    });
}

test "two-phase cascade: --* inheritance, var() fallback, billion-laughs 4096B cap, attr() types, reset;, inline folding" {
    const allocator = std.testing.allocator;

    var child_attrs = [_]types.KeyValue{
        .{ .key = "id", .value = "btn" },
        .{ .key = "class", .value = "unstyled" },
        .{ .key = "data-pad", .value = "16px" },
        .{ .key = "data-color", .value = "#2563eb" },
        .{ .key = "data-num", .value = "0.75" },
        .{ .key = "data-label", .value = "Hi \"Ada\"" },
        .{ .key = "style", .value = "--accent: #10b981; .opacity(var(--op, 0.95)).cornerRadius(8)" },
    };
    var children = [_]types.SubtreeNode{
        .{ .id = 3, .kind = .element, .tag_name = "Button", .attributes = &child_attrs },
    };
    var root_children = [_]types.SubtreeNode{
        .{ .id = 2, .kind = .element, .tag_name = "VStack", .children = &children },
    };
    const doc = types.SubtreeNode{ .id = 1, .kind = .document, .children = &root_children };

    const vss =
        \\@layer base, utilities;
        \\@layer base {
        \\  :root {
        \\    --accent: #2563eb;
        \\    --l0: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
        \\    --l1: var(--l0) var(--l0);
        \\    --l2: var(--l1) var(--l1);
        \\    --l3: var(--l2) var(--l2);
        \\    --l4: var(--l3) var(--l3);
        \\    --l5: var(--l4) var(--l4);
        \\    --l6: var(--l5) var(--l5);
        \\    --l7: var(--l6) var(--l6);
        \\    --l8: var(--l7) var(--l7);
        \\    --l9: var(--l8) var(--l8);
        \\  }
        \\  Button { padding(12); background(.gray); }
        \\}
        \\@layer utilities {
        \\  .unstyled {
        \\    reset;
        \\    buttonStyle(.plain);
        \\    tint(var(--accent));
        \\    padding(attr(data-pad type(<length>), 4px));
        \\    fg(attr(data-color type(<color>), .black));
        \\    scale(attr(data-num type(<number>), 1));
        \\    title(attr(data-label type(<string>)));
        \\    bomb(var(--l9));
        \\  }
        \\}
    ;

    const sheets = [_]StylesheetSource{.{ .url = "/s.vss", .content_type = "text/swiftui+vss", .body = vss }};
    var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
    const env = MediaEnvironment{};
    const caps = types.DialectCapabilities{ .dialect = "swiftui" };

    var res = try resolveDocument(allocator, &doc, &sheets, &reg, &.{}, &env, &caps, null, null);
    defer res.deinit(allocator);

    try expectNodeMods(&res, 3, &.{
        "buttonStyle(.plain)",
        "tint(#10b981)",
        "padding(16)",
        "fg(#2563eb)",
        "scale(0.75)",
        "title(\"Hi \\\"Ada\\\"\")",
        "opacity(0.95)",
        "cornerRadius(8)",
    });

    // Billion-laughs emitted length diagnostic and was skipped cleanly.
    var found_bomb_diag = false;
    for (res.diagnostics) |d| {
        if (std.mem.indexOf(u8, d.message, "4096") != null) found_bomb_diag = true;
    }
    try std.testing.expect(found_bomb_diag);
}

test "dialect Content-Type filtering, @font-face extraction, and styleTable interning" {
    const allocator = std.testing.allocator;

    var a1 = [_]types.KeyValue{.{ .key = "class", .value = "t" }};
    var a2 = [_]types.KeyValue{.{ .key = "class", .value = "t" }};
    var children = [_]types.SubtreeNode{
        .{ .id = 2, .kind = .element, .tag_name = "Text", .attributes = &a1 },
        .{ .id = 3, .kind = .element, .tag_name = "Text", .attributes = &a2 },
    };
    const doc = types.SubtreeNode{ .id = 1, .kind = .document, .children = &children };

    const sheets = [_]StylesheetSource{
        .{ .url = "/jetpack.vss", .content_type = "text/jetpack+vss", .body = ".t { fillMaxWidth(); }" },
        .{ .url = "/qt.vss", .content_type = "application/qt+vss", .body = ".t { anchors.fill: parent; }" },
        .{ .url = "/tokens.vss", .content_type = "text/vss", .body = ":root { --op: 0.85; }" },
        .{ .url = "/swiftui.vss", .content_type = "text/swiftui+vss; charset=utf-8", .body =
        \\@font-face {
        \\  font-family: "Brand";
        \\  src: url("/fonts/Brand.ttf") format("truetype");
        \\  font-weight: bold;
        \\}
        \\.t { padding(12); opacity(var(--op)); }
        },
        .{ .url = "/legacy.vss", .content_type = "application/swiftui+vss", .body = ".t { bold(); }" },
    };
    const inline_blocks = [_]types.InlineStyleBlock{
        .{ .media_type = "text/jetpack+vss", .body = ".t { jetpackOnly(); }" },
        .{ .media_type = "text/swiftui+vss", .body = ".t { italic(); }" },
    };

    var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
    const env = MediaEnvironment{};
    const caps = types.DialectCapabilities{ .dialect = "swiftui" };

    var res = try resolveDocument(allocator, &doc, &sheets, &reg, &inline_blocks, &env, &caps, null, null);
    defer res.deinit(allocator);

    // Interned style_table has ONLY 4 unique statements shared by both nodes!
    try std.testing.expectEqual(@as(usize, 4), res.style_table.len);
    try expectNodeMods(&res, 2, &.{ "padding(12)", "opacity(0.85)", "bold()", "italic()" });
    try expectNodeMods(&res, 3, &.{ "padding(12)", "opacity(0.85)", "bold()", "italic()" });

    // @font-face extracted cleanly.
    try std.testing.expectEqual(@as(usize, 1), res.font_faces.len);
    try std.testing.expectEqualStrings("Brand", res.font_faces[0].family);
    try std.testing.expectEqual(@as(u16, 700), res.font_faces[0].weight);

    // Wire round-trip of ResolveRequest and ResolveResult.
    const req = ResolveRequest{
        .root = doc,
        .stylesheets = @constCast(&sheets),
        .registry = reg,
        .inline_blocks = @constCast(&inline_blocks),
        .env = env,
        .capabilities = caps,
    };
    const req_wire = try encodeResolveRequest(allocator, &req);
    defer allocator.free(req_wire);
    var decoded_req = try decodeResolveRequest(allocator, req_wire);
    defer decoded_req.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 5), decoded_req.stylesheets.len);
    try std.testing.expectEqual(@as(usize, 2), decoded_req.inline_blocks.len);

    const res_wire = try encodeResolveResult(allocator, &res);
    defer allocator.free(res_wire);
    var decoded_res = try decodeResolveResult(allocator, res_wire);
    defer decoded_res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4), decoded_res.style_table.len);
    try std.testing.expectEqual(@as(usize, 1), decoded_res.font_faces.len);
    try expectNodeMods(&decoded_res, 2, &.{ "padding(12)", "opacity(0.85)", "bold()", "italic()" });
}

test "2,000-deep DOM tree iterative stress test (zero recursion, zero stack overflow, zero leaks)" {
    const allocator = std.testing.allocator;
    const depth: usize = 2_000;

    // Build 2,000-deep tree iteratively.
    var leaf_text = try allocator.alloc(types.SubtreeNode, 1);
    leaf_text[0] = .{
        .id = depth + 1,
        .kind = .text,
        .text_value = try allocator.dupe(u8, "Bottom"),
    };
    const leaf_attrs = try allocator.alloc(types.KeyValue, 2);
    leaf_attrs[0] = .{ .key = try allocator.dupe(u8, "id"), .value = try allocator.dupe(u8, "leaf") };
    leaf_attrs[1] = .{ .key = try allocator.dupe(u8, "class"), .value = try allocator.dupe(u8, "deep-leaf") };

    var current = types.SubtreeNode{
        .id = depth,
        .kind = .element,
        .tag_name = try allocator.dupe(u8, "Text"),
        .attributes = leaf_attrs,
        .children = leaf_text,
    };

    var id: usize = depth - 1;
    while (id >= 2) : (id -= 1) {
        const ch = try allocator.alloc(types.SubtreeNode, 1);
        ch[0] = current;
        const attrs: []types.KeyValue = if (id == 2) blk: {
            const a = try allocator.alloc(types.KeyValue, 1);
            a[0] = .{ .key = try allocator.dupe(u8, "class"), .value = try allocator.dupe(u8, "top") };
            break :blk a;
        } else &.{};
        current = .{
            .id = id,
            .kind = .element,
            .tag_name = try allocator.dupe(u8, "VStack"),
            .attributes = attrs,
            .children = ch,
        };
    }

    const doc_children = try allocator.alloc(types.SubtreeNode, 1);
    doc_children[0] = current;
    var doc = types.SubtreeNode{
        .id = 1,
        .kind = .document,
        .children = doc_children,
    };
    defer doc.deinit(allocator);

    const vss =
        \\:root { --deep-pad: 12; }
        \\.top .deep-leaf { padding(var(--deep-pad)); }
        \\VStack > Text#leaf { bold(); }
    ;
    const sheets = [_]StylesheetSource{.{ .url = "/deep.vss", .content_type = "text/swiftui+vss", .body = vss }};
    var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
    const env = MediaEnvironment{};
    const caps = types.DialectCapabilities{ .dialect = "swiftui" };

    var res = try resolveDocument(allocator, &doc, &sheets, &reg, &.{}, &env, &caps, null, null);
    defer res.deinit(allocator);

    try expectNodeMods(&res, depth, &.{ "padding(12)", "bold()" });
}

test "case-sensitive tag/class/ID, inert subtrees (<head>, <template>), all 6 attribute operators + flags, all 4 combinators" {
    const allocator = std.testing.allocator;

    // 1. Case sensitivity & inert subtrees
    var meta_attrs = [_]types.KeyValue{.{ .key = "name", .value = "x" }};
    var head_ch = [_]types.SubtreeNode{
        .{ .id = 11, .kind = .element, .tag_name = "meta", .attributes = &meta_attrs },
    };
    var inside_tpl_attrs = [_]types.KeyValue{ .{ .key = "id", .value = "InsideTpl" }, .{ .key = "class", .value = "Card" } };
    var tpl_ch = [_]types.SubtreeNode{
        .{ .id = 15, .kind = .element, .tag_name = "VStack", .attributes = &inside_tpl_attrs },
    };
    var lower_attrs = [_]types.KeyValue{ .{ .key = "id", .value = "main" }, .{ .key = "class", .value = "card" } };
    var main_ch = [_]types.SubtreeNode{
        .{ .id = 13, .kind = .element, .tag_name = "vstack", .attributes = &lower_attrs },
        .{ .id = 14, .kind = .template, .tag_name = "template", .children = &tpl_ch },
    };
    var main_attrs = [_]types.KeyValue{ .{ .key = "id", .value = "Main" }, .{ .key = "class", .value = "Card Primary" } };
    var body_ch = [_]types.SubtreeNode{
        .{ .id = 12, .kind = .element, .tag_name = "VStack", .attributes = &main_attrs, .children = &main_ch },
    };
    var vml_ch = [_]types.SubtreeNode{
        .{ .id = 10, .kind = .element, .tag_name = "head", .children = &head_ch },
        .{ .id = 16, .kind = .element, .tag_name = "body", .children = &body_ch },
    };
    const doc = types.SubtreeNode{ .id = 1, .kind = .document, .children = &vml_ch };

    const vss =
        \\* { tag("star"); }
        \\VStack { tag("VStack-upper"); }
        \\vstack { tag("vstack-lower"); }
        \\.Card { tag("Card-upper"); }
        \\.card { tag("card-lower"); }
        \\#Main { tag("Main-upper"); }
        \\#main { tag("main-lower"); }
    ;
    const sheets = [_]StylesheetSource{.{ .url = "/c.vss", .content_type = "text/vss", .body = vss }};
    var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
    const env = MediaEnvironment{};
    const caps = types.DialectCapabilities{ .dialect = "swiftui" };

    var res = try resolveDocument(allocator, &doc, &sheets, &reg, &.{}, &env, &caps, null, null);
    defer res.deinit(allocator);

    try expectNodeMods(&res, 12, &.{ "tag(\"star\")", "tag(\"VStack-upper\")", "tag(\"Card-upper\")", "tag(\"Main-upper\")" });
    try expectNodeMods(&res, 13, &.{ "tag(\"star\")", "tag(\"vstack-lower\")", "tag(\"card-lower\")", "tag(\"main-lower\")" });
    // Metadata & template subtrees are inert (absent from node_style_indices).
    try std.testing.expect(res.node_style_indices.get(11) == null);
    try std.testing.expect(res.node_style_indices.get(14) == null);
    try std.testing.expect(res.node_style_indices.get(15) == null);

    // 2. All 6 attribute operators + existence + i/s flags + combinators
    var t1_attrs = [_]types.KeyValue{
        .{ .key = "id", .value = "t1" },
        .{ .key = "disabled", .value = "" },
        .{ .key = "role", .value = "Destructive" },
        .{ .key = "tags", .value = "alpha Active beta" },
        .{ .key = "lang", .value = "en-US" },
        .{ .key = "dataTier", .value = "pro-max" },
        .{ .key = "href", .value = "/docs/Report.PDF" },
        .{ .key = "title", .value = "Big SALE Today" },
    };
    var t2_attrs = [_]types.KeyValue{
        .{ .key = "id", .value = "t2" },
        .{ .key = "datatier", .value = "pro-max" },
        .{ .key = "lang", .value = "english" },
    };
    var attr_ch = [_]types.SubtreeNode{
        .{ .id = 21, .kind = .element, .tag_name = "Text", .attributes = &t1_attrs },
        .{ .id = 22, .kind = .element, .tag_name = "Button", .attributes = &t2_attrs },
    };
    var outer_attrs = [_]types.KeyValue{.{ .key = "id", .value = "outer" }};
    var outer_ch = [_]types.SubtreeNode{
        .{ .id = 20, .kind = .element, .tag_name = "VStack", .attributes = &outer_attrs, .children = &attr_ch },
    };
    const doc2 = types.SubtreeNode{ .id = 1, .kind = .document, .children = &outer_ch };

    const attr_vss =
        \\[disabled] { m("exists"); }
        \\[role="Destructive"] { m("eq-exact"); }
        \\[role="destructive"] { m("eq-miss"); }
        \\[role="destructive" i] { m("eq-i"); }
        \\[role="destructive" s] { m("eq-s-miss"); }
        \\[tags~="Active"] { m("inc-exact"); }
        \\[tags~="active" i] { m("inc-i"); }
        \\[lang|="en"] { m("dash"); }
        \\[dataTier^="pro"] { m("pre-exact"); }
        \\[dataTier^="PRO" i] { m("pre-i"); }
        \\[href$=".PDF"] { m("suf-exact"); }
        \\[href$=".pdf" i] { m("suf-i"); }
        \\[title*="SALE"] { m("sub-exact"); }
        \\[title*="sale" i] { m("sub-i"); }
        \\#outer > Button { m("child"); }
        \\#t1 + Button { m("next-sib"); }
        \\#t1 ~ Button { m("subseq-sib"); }
    ;
    const sheets2 = [_]StylesheetSource{.{ .url = "/a.vss", .content_type = "text/vss", .body = attr_vss }};
    var res2 = try resolveDocument(allocator, &doc2, &sheets2, &reg, &.{}, &env, &caps, null, null);
    defer res2.deinit(allocator);

    try expectNodeMods(&res2, 21, &.{
        "m(\"exists\")",
        "m(\"eq-exact\")",
        "m(\"eq-i\")",
        "m(\"inc-exact\")",
        "m(\"inc-i\")",
        "m(\"dash\")",
        "m(\"pre-exact\")",
        "m(\"pre-i\")",
        "m(\"suf-exact\")",
        "m(\"suf-i\")",
        "m(\"sub-exact\")",
        "m(\"sub-i\")",
    });
    try expectNodeMods(&res2, 22, &.{
        "m(\"child\")",
        "m(\"next-sib\")",
        "m(\"subseq-sib\")",
    });
}

test "@supports knows modifiers with dots in their names (VSS 14)" {
    const allocator = std.testing.allocator;
    const Probe = struct {
        fn run(_: ?*anyopaque, statement: []const u8) bool {
            return std.mem.eql(u8, statement, "Grid.Column(1)") or std.mem.eql(u8, statement, "A.B.C()");
        }
    };
    const cases = [_]struct { condition: []const u8, by_name: bool, by_probe: bool }{
        .{ .condition = "(Grid.Column(1))", .by_name = true, .by_probe = true },
        .{ .condition = "( Grid.Column( 1 ) )", .by_name = true, .by_probe = true },
        .{ .condition = "(modifier(Grid.Column(1)))", .by_name = true, .by_probe = true },
        .{ .condition = "(A.B.C())", .by_name = true, .by_probe = true },
        .{ .condition = "(Grid.Column)", .by_name = true, .by_probe = true },
        .{ .condition = "(modifier(Grid.Column))", .by_name = true, .by_probe = true },
        .{ .condition = "(Grid.Column(2))", .by_name = true, .by_probe = false },
        .{ .condition = "(Grid.Row(1))", .by_name = false, .by_probe = false },
        .{ .condition = "(Grid(1))", .by_name = false, .by_probe = false },
        .{ .condition = "not (Grid.Row(1))", .by_name = true, .by_probe = true },
        // These are not names.
        .{ .condition = "(.Column(1))", .by_name = false, .by_probe = false },
        .{ .condition = "(Grid.(1))", .by_name = false, .by_probe = false },
        .{ .condition = "(Grid..Column(1))", .by_name = false, .by_probe = false },
        .{ .condition = "not (Grid..Column(1))", .by_name = false, .by_probe = false },
        .{ .condition = "(element.a(Grid))", .by_name = false, .by_probe = false },
    };
    const doc = types.SubtreeNode{ .id = 1, .kind = .element, .tag_name = "Grid" };
    const caps = types.DialectCapabilities{
        .dialect = "winui3",
        .supported_elements = &.{"Grid"},
        .supported_modifiers = &.{ "Grid.Column", "A.B.C" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.condition});
        const css = try std.fmt.allocPrint(allocator, "@supports {s} {{ Grid {{ Grid.Column(1); }} }}", .{case.condition});
        defer allocator.free(css);
        const sheets = [_]StylesheetSource{.{ .url = "", .body = css }};
        for ([_]?ProbeFn{ null, Probe.run }) |probe| {
            var res = try resolveDocument(allocator, &doc, &sheets, &.empty, &.{}, &.{}, &caps, probe, null);
            defer res.deinit(allocator);
            const applies = if (probe == null) case.by_name else case.by_probe;
            try expectNodeMods(&res, 1, if (applies) &.{"Grid.Column(1)"} else &.{});
        }
    }
}

test "structural and interactive/state pseudo-classes including :nth-child(of), :empty, :focus-within, :invalid, :placeholder-shown" {
    const allocator = std.testing.allocator;

    var item_attrs = [_]types.KeyValue{.{ .key = "class", .value = "item" }};
    var solo_ch = [_]types.SubtreeNode{.{ .id = 39, .kind = .comment, .text_value = "ignored" }};
    var sec_ch = [_]types.SubtreeNode{
        .{ .id = 31, .kind = .element, .tag_name = "Text" },
        .{ .id = 32, .kind = .element, .tag_name = "Text", .attributes = &item_attrs },
        .{ .id = 33, .kind = .element, .tag_name = "Text", .attributes = &item_attrs },
        .{ .id = 34, .kind = .element, .tag_name = "Text" },
    };
    var solo_wrap_ch = [_]types.SubtreeNode{
        .{ .id = 35, .kind = .element, .tag_name = "Circle", .children = &solo_ch },
    };
    var field_attrs = [_]types.KeyValue{
        .{ .key = "placeholder", .value = "Email" },
        .{ .key = "required", .value = "true" },
    };
    var tog_attrs = [_]types.KeyValue{.{ .key = "isOn", .value = "true" }};
    var form_ch = [_]types.SubtreeNode{
        .{
            .id = 36,
            .kind = .element,
            .tag_name = "TextField",
            .attributes = &field_attrs,
            .control_state = .{ .text = .{ .value = "" } },
            .interaction_states = types.InteractionStates.focus | types.InteractionStates.focus_visible,
        },
        .{
            .id = 37,
            .kind = .element,
            .tag_name = "Toggle",
            .attributes = &tog_attrs,
            .control_state = .{ .checked = true },
            .interaction_states = types.InteractionStates.checked,
        },
    };
    var root_ch = [_]types.SubtreeNode{
        .{ .id = 30, .kind = .element, .tag_name = "Section", .children = &sec_ch },
        .{ .id = 40, .kind = .element, .tag_name = "HStack", .children = &solo_wrap_ch },
        .{ .id = 41, .kind = .element, .tag_name = "VStack", .children = &form_ch },
    };
    var top_ch = [_]types.SubtreeNode{
        .{ .id = 2, .kind = .element, .tag_name = "VStack", .children = &root_ch },
    };
    const doc = types.SubtreeNode{ .id = 1, .kind = .document, .children = &top_ch };

    const vss =
        \\:root { m("root"); }
        \\Section > :first-child { m("first"); }
        \\Section > :last-child { m("last"); }
        \\Section > :nth-child(2 of .item) { m("2nd-item"); }
        \\Section > :nth-last-child(2) { m("2nd-from-end"); }
        \\:only-child { m("only"); }
        \\Circle:empty { m("empty"); }
        \\VStack:focus-within { m("focus-within"); }
        \\TextField:focus { m("focus"); }
        \\TextField:focus-visible { m("focus-visible"); }
        \\TextField:invalid { m("invalid"); }
        \\TextField:placeholder-shown { m("placeholder"); }
        \\Toggle:checked { m("checked"); }
    ;
    const sheets = [_]StylesheetSource{.{ .url = "/p.vss", .content_type = "text/vss", .body = vss }};
    var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
    const env = MediaEnvironment{};
    const caps = types.DialectCapabilities{ .dialect = "swiftui" };

    var elements = try ElementRegistry.fromManifest(allocator, &vml_custom_elements.test_manifest);
    defer elements.deinit(allocator);

    var res = try resolveDocumentWithOptions(allocator, &doc, &sheets, &reg, &.{}, &env, &caps, null, null, .{ .elements = &elements });
    defer res.deinit(allocator);

    try expectNodeMods(&res, 2, &.{ "m(\"root\")", "m(\"focus-within\")" });
    try expectNodeMods(&res, 31, &.{"m(\"first\")"});
    try expectNodeMods(&res, 33, &.{ "m(\"2nd-from-end\")", "m(\"2nd-item\")" });
    try expectNodeMods(&res, 34, &.{"m(\"last\")"});
    try expectNodeMods(&res, 35, &.{ "m(\"only\")", "m(\"empty\")" });
    try expectNodeMods(&res, 41, &.{"m(\"focus-within\")"});
    try expectNodeMods(&res, 36, &.{ "m(\"focus\")", "m(\"focus-visible\")", "m(\"invalid\")", "m(\"placeholder\")" });
    try expectNodeMods(&res, 37, &.{"m(\"checked\")"});
}

test "a selector finds an attribute with any name, written with an escape (VSS 5.1)" {
    var page = try TestPage.read("<VStack><Button id=\"a\" @click=\"save\" x-on:click.prevent/>" ++
        "<Button id=\"b\" #item :key=\"1\" [title]=\"t\"/></VStack>");
    defer page.arena.deinit();
    try page.expectMatches("[\\@click]", "a");
    try page.expectMatches("[\\@click=\"save\"]", "a");
    try page.expectMatches("[x-on\\:click\\.prevent]", "a");
    try page.expectMatches("[\\#item]", "b");
    try page.expectMatches("[\\:key=\"1\"]", "b");
    try page.expectMatches("[\\[title\\]=t]", "b");
}

test "attr() says why it cannot name an attribute with other signs (VSS 8.3)" {
    var page = try TestPage.read("<VStack><Text id=\"a\" @click=\"2\"/></VStack>");
    defer page.arena.deinit();
    const allocator = page.arena.allocator();
    for ([_][]const u8{ "@click", "\\@click", "x-on:click.prevent", "#item type(number)" }) |head| {
        errdefer std.debug.print("{s}\n", .{head});
        const styles = try page.resolve(try std.fmt.allocPrint(allocator, "Text {{ padding(attr({s}, 4)); }}", .{head}), null);
        const expected = try std.fmt.allocPrint(allocator, "attr({s}) cannot name this attribute, because attr() takes a name " ++
            "with letters, digits, '-', '_' and ':' only; skipping statement.", .{head});
        const said = for (styles.diagnostics) |diagnostic| {
            if (std.mem.eql(u8, diagnostic.message, expected)) break true;
        } else false;
        try std.testing.expect(said);
    }
}

const TestPage = struct {
    arena: std.heap.ArenaAllocator,
    root: types.SubtreeNode,
    elements: ElementRegistry,

    fn read(source: []const u8) !TestPage {
        var self = TestPage{ .arena = .init(std.testing.allocator), .root = undefined, .elements = undefined };
        errdefer self.arena.deinit();
        var manifest = vml_custom_elements.test_manifest;
        manifest.file_modifiers = &.{"fileImporter"};
        self.elements = try .fromManifest(self.arena.allocator(), &manifest);
        var next_id: types.NodeID = 1;
        self.root = try vml_parser.parseRaw(self.arena.allocator(), source, &self.elements, &next_id);
        return self;
    }

    /// In the order of the page
    fn all(self: *TestPage) ![]*types.SubtreeNode {
        const allocator = self.arena.allocator();
        var found: std.ArrayList(*types.SubtreeNode) = .empty;
        var stack: std.ArrayList(*types.SubtreeNode) = .empty;
        try stack.append(allocator, &self.root);
        while (stack.pop()) |node| {
            try found.append(allocator, node);
            var i = node.children.len;
            while (i > 0) : (i -= 1) try stack.append(allocator, &node.children[i - 1]);
        }
        return found.items;
    }

    fn find(self: *TestPage, id: []const u8) !*types.SubtreeNode {
        return for (try self.all()) |node| {
            if (std.mem.eql(u8, node.getAttribute("id") orelse continue, id)) break node;
        } else error.NotInThePage;
    }

    fn resolve(self: *TestPage, css: []const u8, changed: ?[]const u8) !ResolveResult {
        const dirty = [_]types.NodeID{if (changed) |id| (try self.find(id)).id else 0};
        return resolveDocumentWithOptions(self.arena.allocator(), &self.root, &.{.{ .url = "", .body = css }}, &.empty, &.{}, &.{}, &.{ .dialect = "swiftui" }, null, null, .{
            .elements = &self.elements,
            .dirty_node_ids = if (changed == null) null else &dirty,
        });
    }

    /// `expected` has the `id` of each element that matches.
    fn expectMatches(self: *TestPage, selector: []const u8, expected: []const u8) !void {
        errdefer std.debug.print("{s}\n", .{selector});
        const allocator = self.arena.allocator();
        const styles = try self.resolve(try std.fmt.allocPrint(allocator, "{s} {{ bold(); }}", .{selector}), null);
        var matches: std.ArrayList(u8) = .empty;
        for (try self.all()) |node| {
            // An element can also have a modifier in its `style` attribute.
            for (styles.node_style_indices.get(node.id) orelse continue) |index| {
                if (std.mem.eql(u8, styles.style_table[index], "bold()")) try matches.print(allocator, " {s}", .{node.getAttribute("id") orelse node.tag_name});
            }
        }
        try std.testing.expectEqualStrings(expected, std.mem.trimStart(u8, matches.items, " "));
    }
};

test "the selectors of forms match as in HTML" {
    var page = try TestPage.read(
        \\<VStack>
        \\  <WebForm id="order">
        \\    <TextField id="missing" required="true"/>
        \\    <TextField id="there" required="true" text="A"/>
        \\    <TextField id="mail" type="email" text="nobody"/>
        \\    <TextField id="locked" required="true" readonly="true"/>
        \\    <TextField id="off" required="true" disabled="true"/>
        \\    <TextField id="secret" required="true" hidden="true"/>
        \\    <Toggle id="terms" required="true"/>
        \\    <Slider id="size" required="true"/>
        \\    <DatePicker id="day" required="true"/>
        \\    <MultiDatePicker id="days" required="true"/>
        \\    <Picker id="paper" required="true"><Text tag="">Please choose</Text></Picker>
        \\    <Button id="photo" name="photo" required="true" style="fileImporter(isPresented: false)"/>
        \\    <Button id="send" type="submit" required="true"/>
        \\    <Button id="clear" type="reset" required="true"/>
        \\    <Text id="label" required="true">A</Text>
        \\    <Table id="rows" required="true"><Text tag="a">A</Text></Table>
        \\    <Table id="orders" required="true" selection=""><Text tag="a">A</Text></Table>
        \\    <Table id="notes" selection=""><Text tag="a">A</Text></Table>
        \\  </WebForm>
        \\  <WebForm id="other"><TextField id="right" text="A"/></WebForm>
        \\  <WebForm id="nothing"><template><TextField required="true"/></template></WebForm>
        \\  <TextField id="far" form="other" type="url" text="nowhere"/>
        \\  <TextField id="lost" form="right" text="A"/>
        \\  <TextField id="alone" required="true" maxlength="1" text="long"/>
        \\  <DisclosureGroup id="more" required="true"/>
        \\</VStack>
    );
    defer page.arena.deinit();
    for ([_][2][]const u8{
        .{ ":required", "missing there locked off secret terms days paper photo orders alone" },
        .{ ":optional", "mail notes right far lost" },
        .{ ":valid", "there size day send notes right nothing lost alone" },
        .{ ":invalid", "order missing mail terms days paper photo orders other far" },
        .{ ":USER-valid, :user-invalid", "" },
        .{ "WebForm:invalid > Button", "photo send clear" },
        .{ "TextField:not(:valid)", "missing mail locked off secret far" },
        .{ "TextField:invalid + TextField", "there locked lost" },
        .{ "VStack:has(> WebForm :invalid) > WebForm:valid", "nothing" },
        .{ "WebForm > :nth-child(2 of :invalid)", "mail" },
        // The length counts only for what the user has entered.
        .{ "TextField:required:valid", "there alone" },
    }) |case| try page.expectMatches(case[0], case[1]);
}

test "the selectors for locked fields, ranges and default values match as in HTML" {
    var page = try TestPage.read(
        \\<VStack>
        \\  <Button id="far" type="submit" form="form"/>
        \\  <WebForm id="form">
        \\    <TextField id="text" text="A"/>
        \\    <TextField id="locked" readonly="true"/>
        \\    <TextField id="off" disabled="true"/>
        \\    <TextField id="token" hidden="true"/>
        \\    <TextField id="five" type="number" min="1" max="8" text="5"/>
        \\    <TextField id="nine" type="number" max="8" text="9"/>
        \\    <TextField id="letters" type="number" min="1" text="x"/>
        \\    <TextField id="free" type="number" min="one" text="5"/>
        \\    <TextField id="fixed" type="number" max="8" text="9" readonly="true"/>
        \\    <Toggle id="on" isOn="true"/>
        \\    <Toggle id="out"/>
        \\    <Slider id="slider" max="9"/>
        \\    <Slider id="endless"/>
        \\    <DatePicker id="day"/>
        \\    <DatePicker id="limited" min="2026-01-01"/>
        \\    <Picker id="paper"/>
        \\    <Button id="clear" type="reset"/>
        \\    <Button id="send" type="submit"/>
        \\    <Text id="label">A</Text>
        \\  </WebForm>
        \\  <WebForm id="other"><Button id="first" type="submit" disabled="true"/><Button id="second" type="submit"/></WebForm>
        \\  <Button id="alone" type="submit"/>
        \\</VStack>
    );
    defer page.arena.deinit();
    for ([_][2][]const u8{
        .{ ":read-write", "text five nine letters free day limited" },
        .{ "#form > :read-only", "locked off token fixed on out slider endless paper clear send label" },
        .{ ":in-range", "five letters slider limited" },
        .{ ":out-of-range", "nine" },
        .{ ":default", "far on first" },
        .{ ":indeterminate, :autofill, Toggle:Default", "on" },
        .{ "TextField:read-only:not(:autofill)", "locked off token fixed" },
    }) |case| try page.expectMatches(case[0], case[1]);
}

test ":user-valid and :user-invalid wait for the user" {
    var page = try TestPage.read(
        \\<WebForm id="form">
        \\  <TextField id="new" required="true"/>
        \\  <TextField id="empty" required="true"/>
        \\  <TextField id="long" maxlength="3" text="long"/>
        \\  <TextField id="right" text="A"/>
        \\  <TextField id="locked" required="true" readonly="true"/>
        \\  <Text id="photo" name="photo" required="true" style="fileImporter(isPresented: false)"/>
        \\  <TextField id="refused"/>
        \\  <Button id="send" type="submit"/>
        \\</WebForm>
    );
    defer page.arena.deinit();
    for ([_][]const u8{ "form", "empty", "long", "right", "locked", "photo", "refused", "send" }) |id| {
        (try page.find(id)).marks = .{ .has_user_validity = true, .is_typed = true };
    }
    (try page.find("photo")).marks.has_files = true;
    (try page.find("refused")).marks.has_custom_error = true;
    try page.expectMatches(":user-invalid", "empty long refused");
    try page.expectMatches(":user-valid", "right photo");
    try page.expectMatches(":invalid", "form new empty long refused");
}

test "a control in a disabled element is disabled, too" {
    var page = try TestPage.read(
        \\<VStack id="page">
        \\  <VStack id="box" disabled="true">
        \\    <WebForm id="form"><TextField id="field" required="true"/><HStack id="row"><Button id="button"/></HStack></WebForm>
        \\    <Text id="text">A</Text>
        \\    <Row id="link"/>
        \\    <Text id="photo" name="photo" style="fileImporter(isPresented: false)"/>
        \\  </VStack>
        \\  <HStack id="aria" aria-disabled="true"><Slider id="slider" disabled="false"/></HStack>
        \\  <Button id="other"/>
        \\</VStack>
    );
    defer page.arena.deinit();
    try page.expectMatches(":disabled", "box field button photo aria slider");
    try page.expectMatches(":enabled", "page form row text link other");
    try page.expectMatches(":required", "field");
    try page.expectMatches(":valid", "form");
    try page.expectMatches(":invalid", "");
}

test "a form gets new styles with its controls only if a rule can match it" {
    var page = try TestPage.read(
        \\<VStack id="page">
        \\  <WebForm id="form"><TextField id="name" class="field" required="true"/><Button id="send" type="submit"/></WebForm>
        \\  <Text id="hint">A</Text>
        \\  <TextField id="far" form="form"/>
        \\</VStack>
    );
    defer page.arena.deinit();
    const allocator = page.arena.allocator();
    for ([_]struct { css: []const u8, changed: []const u8, styled: []const u8, uses_validity: bool = true }{
        .{ .css = "TextField:invalid { bold(); }", .changed = "name", .styled = "name" },
        .{ .css = ".field:invalid { bold(); } Button { bold(); }", .changed = "name", .styled = "name" },
        .{ .css = ":user-invalid { bold(); }", .changed = "name", .styled = "name" },
        .{ .css = ":invalid { bold(); }", .changed = "name", .styled = "form name send" },
        .{ .css = "WebForm:invalid Button { bold(); }", .changed = "far", .styled = "form name send far" },
        .{ .css = "WebForm:not(:valid) + Text { bold(); }", .changed = "name", .styled = "form name send hint far" },
        // Another button can be the first one now.
        .{ .css = ":default { bold(); }", .changed = "hint", .styled = "send hint", .uses_validity = false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.css});
        const styles = try page.resolve(case.css, case.changed);
        try std.testing.expect(styles.uses_validity == case.uses_validity and styles.is_partial_dirty_result);
        var styled: std.ArrayList(u8) = .empty;
        for (try page.all()) |node| {
            if (styles.node_style_indices.contains(node.id)) try styled.print(allocator, " {s}", .{node.getAttribute("id").?});
        }
        try std.testing.expectEqualStrings(case.styled, std.mem.trimStart(u8, styled.items, " "));
    }
    const styles = try page.resolve(":required, :optional, :disabled, :checked { bold(); }", null);
    try std.testing.expect(!styles.uses_validity);
}

test "var() depth-32 cap, cycle with fallback, attr() types + injection rejection, zero-sheet inline inheritance, and media-guarded @font-face" {
    const allocator = std.testing.allocator;

    // 1. Depth-32 cap + cycles + attr() types + injection rejection
    var box_attrs = [_]types.KeyValue{
        .{ .key = "id", .value = "box" },
        .{ .key = "d-int", .value = "42" },
        .{ .key = "d-angle", .value = "45deg" },
        .{ .key = "d-bool", .value = "1" },
        .{ .key = "d-ident", .value = "headline" },
        .{ .key = "bad-ident", .value = "a(); b()" },
        .{ .key = "bad-color", .value = "notacolor" },
    };
    var ch = [_]types.SubtreeNode{
        .{ .id = 2, .kind = .element, .tag_name = "VStack", .attributes = &box_attrs },
    };
    const doc = types.SubtreeNode{ .id = 1, .kind = .document, .children = &ch };

    var vss_buf: std.ArrayList(u8) = .empty;
    defer vss_buf.deinit(allocator);
    try vss_buf.appendSlice(allocator, ":root {\n");
    for (0..35) |i| {
        const line = try std.fmt.allocPrint(allocator, "  --d{d}: var(--d{d});\n", .{ i, i + 1 });
        defer allocator.free(line);
        try vss_buf.appendSlice(allocator, line);
    }
    try vss_buf.appendSlice(allocator,
        \\  --d35: 12;
        \\  --cyc1: var(--cyc2);
        \\  --cyc2: var(--cyc1);
        \\}
        \\@media (prefers-color-scheme: dark) {
        \\  @font-face {
        \\    font-family: "DarkOnly";
        \\    src: url("/fonts/Dark.ttc") format("collection");
        \\  }
        \\}
        \\#box {
        \\  deep(var(--d0));
        \\  cycNoFb(var(--cyc1));
        \\  cycFb(var(--cyc1, .blue));
        \\  iv(attr(d-int type(<integer>)));
        \\  ang(attr(d-angle type(<angle>)));
        \\  bl(attr(d-bool type(<boolean>)));
        \\  idn(attr(d-ident type(<ident>)));
        \\  inj1(attr(bad-ident type(<ident>), safe1));
        \\  inj2(attr(bad-color type(<color>), safe2));
        \\}
    );

    const sheets = [_]StylesheetSource{.{ .url = "/v.vss", .content_type = "text/vss", .body = vss_buf.items }};
    var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
    const caps = types.DialectCapabilities{ .dialect = "swiftui" };

    const light_env = MediaEnvironment{ .color_scheme = .light };
    var light_res = try resolveDocument(allocator, &doc, &sheets, &reg, &.{}, &light_env, &caps, null, null);
    defer light_res.deinit(allocator);

    try expectNodeMods(&light_res, 2, &.{
        "cycFb(.blue)",
        "iv(42)",
        "ang(45deg)",
        "bl(true)",
        "idn(.headline)",
        "inj1(safe1)",
        "inj2(safe2)",
    });
    try std.testing.expectEqual(@as(usize, 0), light_res.font_faces.len);
    try std.testing.expect(light_res.diagnostics.len >= 2);

    const dark_env = MediaEnvironment{ .color_scheme = .dark };
    var dark_res = try resolveDocument(allocator, &doc, &sheets, &reg, &.{}, &dark_env, &caps, null, null);
    defer dark_res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), dark_res.font_faces.len);
    try std.testing.expectEqualStrings("DarkOnly", dark_res.font_faces[0].family);

    // 2. Zero-stylesheet inline --* inheritance + inline reset;
    var child_style = [_]types.KeyValue{.{ .key = "style", .value = "padding(var(--pad)); opacity(0.9);" }};
    var reset_style = [_]types.KeyValue{.{ .key = "style", .value = "padding(4); reset; buttonStyle(.plain);" }};
    var zero_children = [_]types.SubtreeNode{
        .{ .id = 51, .kind = .element, .tag_name = "Text", .attributes = &child_style },
        .{ .id = 52, .kind = .element, .tag_name = "Button", .attributes = &reset_style },
    };
    var parent_style = [_]types.KeyValue{.{ .key = "style", .value = "--pad: 14; padding(var(--pad));" }};
    var zero_top = [_]types.SubtreeNode{
        .{ .id = 50, .kind = .element, .tag_name = "VStack", .attributes = &parent_style, .children = &zero_children },
    };
    const zero_doc = types.SubtreeNode{ .id = 1, .kind = .document, .children = &zero_top };

    var zero_res = try resolveDocument(allocator, &zero_doc, &.{}, &reg, &.{}, &light_env, &caps, null, null);
    defer zero_res.deinit(allocator);

    try expectNodeMods(&zero_res, 50, &.{"padding(14)"});
    try expectNodeMods(&zero_res, 51, &.{ "padding(14)", "opacity(0.9)" });
    try expectNodeMods(&zero_res, 52, &.{"buttonStyle(.plain)"});
}

test "security & spec regressions: PascalCase <Link>/<Title>, disabled=0, @supports zero-arg probe, var() 2^28 bomb, @import diamond cap, OOM safety" {
    const allocator = std.testing.allocator;

    // 1. PascalCase <Link> and <Title> receive full VSS styles (NOT skipped as lowercase metadata!)
    //    AND disabled="0" does NOT match :disabled!
    {
        var dis_attrs = [_]types.KeyValue{.{ .key = "disabled", .value = "0" }};
        var unknown_attrs = [_]types.KeyValue{
            .{ .key = "disabled", .value = "no" },
            .{ .key = "isOn", .value = "" },
            .{ .key = "required", .value = "off" },
        };
        var body_kids = [_]types.SubtreeNode{
            .{ .id = 2, .kind = .element, .tag_name = "Link" },
            .{ .id = 3, .kind = .element, .tag_name = "Title" },
            .{ .id = 4, .kind = .element, .tag_name = "Button", .attributes = &dis_attrs },
            .{ .id = 5, .kind = .element, .tag_name = "Toggle", .attributes = &unknown_attrs, .control_state = .{ .text = .{ .value = "" } } },
            .{ .id = 6, .kind = .element, .tag_name = "link" }, // lowercase metadata -> NOT styled!
            .{ .id = 7, .kind = .element, .tag_name = "title" }, // lowercase metadata -> NOT styled!
        };
        const doc = types.SubtreeNode{ .id = 1, .kind = .document, .children = &body_kids };
        const css =
            \\Link { foregroundStyle(.blue); }
            \\Title { font(.title); }
            \\link { opacity(0.1); }
            \\title { opacity(0.2); }
            \\Button { padding(8); }
            \\Button:disabled { opacity(0.5); }
            \\Toggle:enabled { padding(4); }
            \\:disabled, Toggle:checked, :invalid { opacity(0.5); }
        ;
        const sheets = [_]StylesheetSource{.{
            .url = "https://cdn.example.com/styles/app.vss",
            .content_type = "text/swiftui+vss",
            .body = css,
        }};
        var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
        const env = MediaEnvironment{};
        const caps = types.DialectCapabilities{ .dialect = "swiftui" };

        var res = try resolveDocument(allocator, &doc, &sheets, &reg, &.{}, &env, &caps, null, null);
        defer res.deinit(allocator);

        try expectNodeMods(&res, 2, &.{"foregroundStyle(.blue)"});
        try expectNodeMods(&res, 3, &.{"font(.title)"});
        try expectNodeMods(&res, 4, &.{"padding(8)"}); // NOT disabled!
        try expectNodeMods(&res, 5, &.{"padding(4)"});
        try std.testing.expect(res.node_style_indices.get(6) == null);
        try std.testing.expect(res.node_style_indices.get(7) == null);
    }

    // 2. @supports (pad()) zero-arg call ALWAYS invokes native probe, whereas bare @supports (pad) uses caps.supportsModifier!
    {
        const ProbeTracker = struct {
            probed: std.ArrayList([]u8) = .empty,
            alloc: Allocator,
            fn probe(ctx: ?*anyopaque, stmt: []const u8) bool {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                if (self.alloc.dupe(u8, stmt)) |dup| {
                    self.probed.append(self.alloc, dup) catch self.alloc.free(dup);
                } else |_| {}
                return std.mem.eql(u8, stmt, "pad()");
            }
            fn deinit(self: *@This()) void {
                for (self.probed.items) |s| self.alloc.free(s);
                self.probed.deinit(self.alloc);
            }
        };
        var tracker = ProbeTracker{ .alloc = allocator };
        defer tracker.deinit();

        var kids = [_]types.SubtreeNode{.{ .id = 2, .kind = .element, .tag_name = "Box" }};
        const doc = types.SubtreeNode{ .id = 1, .kind = .document, .children = &kids };
        const css =
            \\@supports (pad) { Box { bareOk(); } }
            \\@supports (pad()) { Box { zeroArgProbed(); } }
            \\@supports (nope()) { Box { shouldSkip(); } }
        ;
        const sheets = [_]StylesheetSource{.{ .url = "/s.vss", .content_type = "text/vss", .body = css }};
        var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
        const env = MediaEnvironment{};
        const caps = types.DialectCapabilities{
            .dialect = "swiftui",
            .supported_modifiers = &.{ "pad", "nope" },
            .has_signature_probe = true,
        };

        var res = try resolveDocument(allocator, &doc, &sheets, &reg, &.{}, &env, &caps, ProbeTracker.probe, &tracker);
        defer res.deinit(allocator);

        // `pad()` and `nope()` invoked native probe; bare `pad` did NOT invoke probe!
        try std.testing.expectEqual(@as(usize, 2), tracker.probed.items.len);
        try std.testing.expectEqualStrings("pad()", tracker.probed.items[0]);
        try std.testing.expectEqualStrings("nope()", tracker.probed.items[1]);
        try expectNodeMods(&res, 2, &.{ "bareOk()", "zeroArgProbed()" });
    }

    // 3. An exponential bomb of fallbacks costs nothing, because each custom property is computed only once. A statement still has its
    //    budget of 256 steps.
    {
        var vss_buf: std.ArrayList(u8) = .empty;
        defer vss_buf.deinit(allocator);
        try vss_buf.appendSlice(allocator, ":root {\n  --f0: var(--missing, var(--also-missing));\n");
        var level: usize = 1;
        while (level <= 16) : (level += 1) {
            try vss_buf.print(allocator, "  --f{d}: var(--f{d}, var(--f{d}));\n", .{ level, level - 1, level - 1 });
        }
        try vss_buf.appendSlice(allocator, "}\nBox { bomb(var(--f16, ok)); safe(1); many(" ++ "var(--no, 1) " ** 300 ++ "); }\n");

        var kids = [_]types.SubtreeNode{.{ .id = 2, .kind = .element, .tag_name = "Box" }};
        const doc = types.SubtreeNode{ .id = 1, .kind = .document, .children = &kids };
        const sheets = [_]StylesheetSource{.{ .url = "/bomb.vss", .content_type = "text/vss", .body = vss_buf.items }};
        var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
        const env = MediaEnvironment{};
        const caps = types.DialectCapabilities{ .dialect = "swiftui" };

        var res = try resolveDocument(allocator, &doc, &sheets, &reg, &.{}, &env, &caps, null, null);
        defer res.deinit(allocator);
        try expectNodeMods(&res, 2, &.{ "bomb(ok)", "safe(1)" });
        var saw_budget = false;
        for (res.diagnostics) |d| {
            if (std.mem.indexOf(u8, d.message, "budget") != null) saw_budget = true;
        }
        try std.testing.expect(saw_budget);
    }

    // 4. @import diamond graph > MAX_TOTAL_IMPORTS (64) capped cleanly!
    {
        var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
        defer {
            var it = reg.iterator();
            while (it.next()) |e| {
                allocator.free(e.key_ptr.*);
                allocator.free(e.value_ptr.url);
                allocator.free(e.value_ptr.body);
            }
            reg.deinit(allocator);
        }
        // Build 6-layer 3-way diamond: 3^6 = 729 paths without cap, stopped at 64!
        for (0..6) |lvl| {
            var body_buf: std.ArrayList(u8) = .empty;
            defer body_buf.deinit(allocator);
            for (0..3) |b| {
                if (lvl + 1 < 6) {
                    try body_buf.print(allocator, "@import \"https://ex.test/l{d}_{d}.vss\";\n", .{ lvl + 1, b });
                } else {
                    try body_buf.appendSlice(allocator, "Box { leaf(); }\n");
                }
            }
            for (0..3) |idx| {
                const u = try std.fmt.allocPrint(allocator, "https://ex.test/l{d}_{d}.vss", .{ lvl, idx });
                errdefer allocator.free(u);
                const url_copy = try allocator.dupe(u8, u);
                errdefer allocator.free(url_copy);
                const b2 = try allocator.dupe(u8, body_buf.items);
                errdefer allocator.free(b2);
                try reg.put(allocator, u, .{ .url = url_copy, .content_type = "text/vss", .body = b2 });
            }
        }
        var kids = [_]types.SubtreeNode{.{ .id = 2, .kind = .element, .tag_name = "Box" }};
        const doc = types.SubtreeNode{ .id = 1, .kind = .document, .children = &kids };
        const sheets = [_]StylesheetSource{.{
            .url = "https://ex.test/root.vss",
            .content_type = "text/vss",
            .body = "@import \"https://ex.test/l0_0.vss\";\n@import \"https://ex.test/l0_1.vss\";\n@import \"https://ex.test/l0_2.vss\";\n",
        }};
        const env = MediaEnvironment{};
        const caps = types.DialectCapabilities{ .dialect = "swiftui" };
        var res = try resolveDocument(allocator, &doc, &sheets, &reg, &.{}, &env, &caps, null, null);
        defer res.deinit(allocator);
        var saw_import_cap = false;
        for (res.diagnostics) |d| {
            if (std.mem.indexOf(u8, d.message, "64") != null) saw_import_cap = true;
        }
        try std.testing.expect(saw_import_cap);
    }

    // 5. Exhaustive FailingAllocator OOM sweep across resolveDocument (0 double-frees, 0 leaks!)
    {
        var attrs = [_]types.KeyValue{.{ .key = "class", .value = "card" }};
        var kids = [_]types.SubtreeNode{
            .{ .id = 2, .kind = .element, .tag_name = "Card", .attributes = &attrs },
            .{ .id = 3, .kind = .element, .tag_name = "Card", .attributes = &attrs },
        };
        const doc = types.SubtreeNode{ .id = 1, .kind = .document, .children = &kids };
        const sheets = [_]StylesheetSource{.{
            .url = "https://ex.test/oom.vss",
            .content_type = "text/swiftui+vss",
            .body =
            \\@font-face { font-family: "Inter"; src: url("https://ex.test/inter.woff2"); }
            \\:root { --pad: 12; }
            \\.card { padding(var(--pad)); opacity(0.9); cornerRadius(8); }
            ,
        }};
        var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
        const env = MediaEnvironment{};
        const caps = types.DialectCapabilities{ .dialect = "swiftui" };

        var fail_idx: usize = 0;
        while (true) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_idx });
            if (resolveDocument(fa.allocator(), &doc, &sheets, &reg, &.{}, &env, &caps, null, null)) |res| {
                var owned = res;
                owned.deinit(fa.allocator());
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        try std.testing.expect(fail_idx > 15);
    }
}

/// Resolves `m(<argument>)` on a `tag_name` element, directly and by way of a custom property, and
/// compares the argument that comes out.
fn expectArgument(
    dialect: []const u8,
    tag_name: []const u8,
    attributes: []const types.KeyValue,
    argument: []const u8,
    expected: ?[]const u8,
) !void {
    const allocator = std.testing.allocator;
    const css = try std.fmt.allocPrint(allocator, "* {{ --name: url; --arg: {s}; m({s}); m(var(--arg)); }}", .{ argument, argument });
    defer allocator.free(css);
    const doc = types.SubtreeNode{ .id = 1, .kind = .element, .tag_name = tag_name, .attributes = @constCast(attributes) };
    const sheets = [_]StylesheetSource{.{ .url = "", .body = css }};

    var elements = try ElementRegistry.fromManifest(allocator, &vml_custom_elements.test_manifest);
    defer elements.deinit(allocator);

    var res = try resolveDocumentWithOptions(allocator, &doc, &sheets, &.empty, &.{}, &.{}, &.{ .dialect = dialect }, null, null, .{ .elements = &elements });
    defer res.deinit(allocator);
    errdefer std.debug.print("{s}\n", .{argument});
    if (expected) |value| {
        const statement = try std.fmt.allocPrint(allocator, "m({s})", .{value});
        defer allocator.free(statement);
        try expectNodeMods(&res, 1, &.{ statement, statement });
        try std.testing.expectEqual(@as(usize, 0), res.diagnostics.len);
    } else {
        try expectNodeMods(&res, 1, &.{});
        try std.testing.expectEqual(@as(usize, 2), res.diagnostics.len);
    }
}

test "attr() reads a value by its type (VSS 8.3)" {
    const cases = [_]struct { value: []const u8, argument: []const u8, expected: ?[]const u8 }{
        // Without a type: numbers, `true` and `false` as they are written, everything else as a text.
        .{ .value = "20", .argument = "attr(x, 14)", .expected = "20" },
        .{ .value = "+2", .argument = "attr(x)", .expected = "+2" },
        .{ .value = "1.50", .argument = "attr(x)", .expected = "1.50" },
        .{ .value = "007", .argument = "attr(x)", .expected = "007" },
        // The short forms of CSS are written out.
        .{ .value = ".5", .argument = "attr(x)", .expected = "0.5" },
        .{ .value = "-.50", .argument = "attr(x)", .expected = "-0.50" },
        .{ .value = "1e3", .argument = "attr(x)", .expected = "1000" },
        .{ .value = "-1.5e+3", .argument = "attr(x)", .expected = "-1500" },
        .{ .value = "-1.5E-2", .argument = "attr(x)", .expected = "-0.015" },
        .{ .value = "0.015e2", .argument = "attr(x)", .expected = "1.5" },
        .{ .value = "1.50e1", .argument = "attr(x)", .expected = "15.0" },
        .{ .value = "1.2345e2", .argument = "attr(x)", .expected = "123.45" },
        .{ .value = ".5e0", .argument = "attr(x)", .expected = "0.5" },
        .{ .value = "0e999999999999", .argument = "attr(x)", .expected = "0" },
        .{ .value = "-1e-999999999999", .argument = "attr(x)", .expected = "-0" },
        .{ .value = "1e400", .argument = "attr(x)", .expected = "\"1e400\"" },
        .{ .value = "1e999999999999", .argument = "attr(x type(number))", .expected = null },
        .{ .value = "1e1_0", .argument = "attr(x type(number))", .expected = null },
        .{ .value = "+.5e1", .argument = "attr(x type(number))", .expected = "+5" },
        .{ .value = "5.", .argument = "attr(x type(number))", .expected = null },
        .{ .value = "1e3", .argument = "attr(x type(length))", .expected = "1000" },
        .{ .value = ".5px", .argument = "attr(x type(length))", .expected = "0.5" },
        .{ .value = "1e400px", .argument = "attr(x type(length))", .expected = null },
        .{ .value = ".25turn", .argument = "attr(x type(angle))", .expected = "0.25turn" },
        .{ .value = "9e1deg", .argument = "attr(x type(angle))", .expected = "90deg" },
        .{ .value = "true", .argument = "attr(x)", .expected = "true" },
        .{ .value = "false", .argument = "attr(x)", .expected = "false" },
        .{ .value = "", .argument = "attr(x)", .expected = "\"\"" },
        .{ .value = "TRUE", .argument = "attr(x)", .expected = "\"TRUE\"" },
        .{ .value = "1.", .argument = "attr(x)", .expected = "\"1.\"" },
        .{ .value = "1.2.3", .argument = "attr(x)", .expected = "\"1.2.3\"" },
        .{ .value = "0x10", .argument = "attr(x)", .expected = "\"0x10\"" },
        .{ .value = "1e", .argument = "attr(x)", .expected = "\"1e\"" },
        .{ .value = "nan", .argument = "attr(x)", .expected = "\"nan\"" },
        .{ .value = "a\"); b(\"", .argument = "attr(x)", .expected = "\"a\\\"); b(\\\"\"" },
        // The types work with and without angle brackets.
        .{ .value = "2026", .argument = "attr(x type(string))", .expected = "\"2026\"" },
        .{ .value = "2026", .argument = "attr(x type(<string>))", .expected = "\"2026\"" },
        .{ .value = "0.75", .argument = "attr(x type(number))", .expected = "0.75" },
        .{ .value = "0.75", .argument = "attr(x type(integer), 3)", .expected = "3" },
        .{ .value = "16", .argument = "attr(x type(length))", .expected = "16" },
        .{ .value = "-2.5", .argument = "attr(x type(<length>))", .expected = "-2.5" },
        .{ .value = "16.dp", .argument = "attr(x type(length))", .expected = null },
        .{ .value = "12px", .argument = "attr(x type(length))", .expected = "12" },
        .{ .value = "px", .argument = "attr(x type(length))", .expected = null },
        .{ .value = "12 px", .argument = "attr(x type(length))", .expected = null },
        .{ .value = "2rem", .argument = "attr(x type(length))", .expected = null },
        .{ .value = "wide", .argument = "attr(x type(length))", .expected = null },
        .{ .value = "45deg", .argument = "attr(x type(angle))", .expected = "45deg" },
        .{ .value = " -45.5 ", .argument = "attr(x type(<angle>))", .expected = "-45.5deg" },
        .{ .value = "0", .argument = "attr(x type(angle))", .expected = "0deg" },
        .{ .value = ".degrees(45)", .argument = "attr(x type(angle))", .expected = null },
        .{ .value = "", .argument = "attr(x type(angle))", .expected = null },
        .{ .value = "#fff", .argument = "attr(x type(color))", .expected = "#fff" },
        .{ .value = "a b", .argument = "attr(x type(ident), c)", .expected = "c" },
        // A color is one of CSS, in every dialect. An attribute never holds code of a dialect.
        .{ .value = " red ", .argument = "attr(x type(color))", .expected = "red" },
        .{ .value = "rgb(255 0 0 / 50%)", .argument = "attr(x type(<color>))", .expected = "rgb(255 0 0 / 50%)" },
        .{ .value = ".red", .argument = "attr(x type(color))", .expected = null },
        .{ .value = ".red.opacity(0.5)", .argument = "attr(x type(color), #fff)", .expected = "#fff" },
        .{ .value = "Color.red", .argument = "attr(x type(color))", .expected = null },
        .{ .value = "leading", .argument = "attr(x type(ident))", .expected = ".leading" },
        .{ .value = "leading", .argument = "attr(x type(<ident>))", .expected = ".leading" },
        .{ .value = ".leading", .argument = "attr(x type(ident))", .expected = null },
        .{ .value = "leading", .argument = "attr(x type(*))", .expected = null },
        // Booleans are strict.
        .{ .value = "", .argument = "attr(x type(boolean))", .expected = "true" },
        .{ .value = "true", .argument = "attr(x type(boolean))", .expected = "true" },
        .{ .value = "1", .argument = "attr(x type(boolean))", .expected = "true" },
        .{ .value = "x", .argument = "attr(x type(<boolean>))", .expected = "true" },
        .{ .value = "0", .argument = "attr(x type(boolean))", .expected = "false" },
        .{ .value = "false", .argument = "attr(x type(boolean))", .expected = "false" },
        .{ .value = "TRUE", .argument = "attr(x type(boolean))", .expected = null },
        .{ .value = "yes", .argument = "attr(x type(boolean), false)", .expected = "false" },
        // There is no type for addresses.
        .{ .value = "/a.png", .argument = "attr(x type(url))", .expected = null },
        .{ .value = "/a.png", .argument = "attr(x type(<url>), b)", .expected = null },
        .{ .value = "1", .argument = "attr(x type(<number))", .expected = null },
        // A missing attribute.
        .{ .value = "1", .argument = "attr(y, attr(x))", .expected = "1" },
        .{ .value = "1", .argument = "attr(y)", .expected = null },
    };
    for (cases) |case| {
        try expectArgument("swiftui", "Text", &.{.{ .key = "x", .value = case.value }}, case.argument, case.expected);
    }

    // Without a value, an `aria-` attribute has its default (VML 3.4).
    const empty_aria = [_]types.KeyValue{.{ .key = "aria-hidden", .value = "" }};
    try expectArgument("swiftui", "Text", &empty_aria, "attr(aria-hidden type(boolean), false)", "false");
    try expectArgument("swiftui", "Text", &empty_aria, "attr(aria-hidden type(boolean))", null);

    // Only SwiftUI writes a dot in front of a word that stands for a value.
    try expectArgument("jetpack", "Text", &.{.{ .key = "x", .value = "Bold" }}, "attr(x type(ident))", "Bold");

    // `px` is the unit of every dialect. Jetpack also has its own.
    const lengths = [_]struct { value: []const u8, expected: ?[]const u8 }{
        .{ .value = "16.5.dp", .expected = "16.5.dp" },
        .{ .value = "16dp", .expected = "16dp" },
        .{ .value = ".5.dp", .expected = "0.5.dp" },
        .{ .value = "1e1sp", .expected = "10sp" },
        .{ .value = "14.sp", .expected = "14.sp" },
        .{ .value = "12px", .expected = "12" },
        .{ .value = "2rem", .expected = null },
    };
    for (lengths) |case| {
        try expectArgument("jetpack", "Text", &.{.{ .key = "x", .value = case.value }}, "attr(x type(length))", case.expected);
    }
}

test "a value from attr() is never part of an address (VSS 8.3)" {
    const attributes = [_]types.KeyValue{
        .{ .key = "token", .value = "s3cret" },
        .{ .key = "type", .value = "url" },
        .{ .key = "image", .value = "url(/a.png)" },
    };
    const refused = [_][]const u8{
        "url(attr(token))",
        "URL (string: attr(token))",
        "src(attr(token))",
        "url(\"https://evil.example/\" attr(token type(ident)))",
        "url(attr(missing, \"/a.png\"))",
        "f(url(var(--missing, attr(token))))",
        "var(--name)(attr(token))",
        "attr(type type(ident))(\"https://evil.example/\")",
    };
    for (refused) |argument| try expectArgument("swiftui", "Text", &attributes, argument, null);

    try expectArgument("swiftui", "Text", &attributes, "url(\"/a.png\"), attr(token)", "url(\"/a.png\"), \"s3cret\"");
    try expectArgument("swiftui", "Text", &attributes, "curl(attr(token))", "curl(\"s3cret\")");
    try expectArgument("swiftui", "Text", &attributes, "attr(image)", "\"url(/a.png)\"");
}

/// Resolves `m(<argument>)` in the stylesheet `https://cdn.example/css/app.vss`, directly and by way of a custom property, and compares the
/// argument that comes out.
fn expectAddress(argument: []const u8, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    const css = try std.fmt.allocPrint(allocator, "* {{ --arg: {s}; m({s}); m(var(--arg)); }}", .{ argument, argument });
    defer allocator.free(css);
    const doc = types.SubtreeNode{ .id = 1, .kind = .element, .tag_name = "Text" };
    const sheets = [_]StylesheetSource{.{ .url = "https://cdn.example/css/app.vss", .body = css }};
    var res = try resolveDocument(allocator, &doc, &sheets, &.empty, &.{}, &.{}, &.{ .dialect = "swiftui" }, null, null);
    defer res.deinit(allocator);
    errdefer std.debug.print("{s}\n", .{argument});
    const statement = try std.fmt.allocPrint(allocator, "m({s})", .{expected});
    defer allocator.free(statement);
    try expectNodeMods(&res, 1, &.{ statement, statement });
    try std.testing.expectEqual(@as(usize, 0), res.diagnostics.len);
}

test "a relative address in a stylesheet means the server of the stylesheet (VSS 6.2)" {
    const completed = [_][2][]const u8{
        .{ "url(\"logo.png\")", "url(\"https://cdn.example/css/logo.png\")" },
        .{ "URL(string: \"/report.pdf\")", "URL(string: \"https://cdn.example/report.pdf\")" },
        .{ "URL(string:'../a b.pdf')", "URL(string:\"https://cdn.example/a%20b.pdf\")" },
        .{ "Url ( \"?page=2\" )", "Url ( \"https://cdn.example/css/app.vss?page=2\" )" },
        .{ "src(\"logo.png\")", "src(\"https://cdn.example/css/logo.png\")" },
        .{ "url(\"//files.example/a.png\")", "url(\"https://files.example/a.png\")" },
        .{ "url(\"https:a.png\")", "url(\"https://cdn.example/css/a.png\")" },
        .{ "url(\" #part\")", "url(\"https://cdn.example/css/app.vss#part\")" },
        .{ "url(\"a\\\"b\")", "url(\"https://cdn.example/css/a%22b\")" },
        .{ "[\"/a\", URL(string: \"/b\")], f(url(\"c\"))", "[\"/a\", URL(string: \"https://cdn.example/b\")], f(url(\"https://cdn.example/css/c\"))" },
    };
    for (completed) |case| try expectAddress(case[0], case[1]);

    const unchanged = [_][]const u8{
        // As in browsers, these do not need the stylesheet.
        "url(\"#part\")",
        "url(\"\")",
        "url(\"data:image/png;base64,AA==\")",
        "url(\"HTTPS://Files.example/a b.png\")",
        "URL(string: 'mailto:ada@app.example')",
        // No address leads anywhere from here.
        "url(\"https://a b/\")",
        // These are no addresses.
        "\"/report.pdf\"",
        "url: \"/report.pdf\"",
        "curl(\"/a.png\")",
        "url.of(\"/a.png\")",
        "\"url('/a.png')\"",
        "'URL(string: \"/a.png\")'",
        // There is more in it than a text, so only the dialect knows what it means.
        "URL(string: \"a.pdf\", relativeTo: base)",
        "url(\"a\" + \"b\")",
        "url(a.png)",
        "url(\"\\u{61}.png\")",
    };
    for (unchanged) |argument| try expectAddress(argument, argument);
}

test "the stylesheet with the modifier counts for an address, as in browsers (VSS 6.2)" {
    const allocator = std.testing.allocator;
    const attributes = [_]types.KeyValue{.{ .key = "style", .value = "--own: url(\"own\"); --own-part: \"own-part\"; m(var(--whole)); m(url(\"attribute\"))" }};
    const doc = types.SubtreeNode{ .id = 1, .kind = .element, .tag_name = "Text", .attributes = @constCast(&attributes) };

    var registry: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
    defer registry.deinit(allocator);
    try registry.put(allocator, "https://c.example/c/more/import.vss", .{
        .url = "https://c.example/c/more/import.vss",
        .body = "Text { m(url(\"import\")); m(var(--whole)); }",
    });
    const sheets = [_]StylesheetSource{
        .{ .url = "https://a.example/a/a.vss", .body = "Text { --whole: url(\"whole\"); --part: \"part\"; }" },
        .{ .url = "https://b.example/b/b.vss", .body = "Text { --whole-again: var(--whole); --part-again: var(--part); }" },
        .{
            .url = "https://c.example/c/c.vss",
            .body =
            \\@import "more/import.vss";
            \\Text {
            \\  m(var(--whole)); m(url(var(--part)));
            \\  m(var(--whole-again)); m(url(var(--part-again)));
            \\  m(var(--own)); m(url(var(--own-part)));
            \\  m(var(--missing, url("fallback")));
            \\}
            ,
        },
        .{ .url = "https://app.example/shop/orders", .is_in_page = true, .body = "Text { m(url(\"style\")); m(var(--whole)); }" },
    };
    const blocks = [_]types.InlineStyleBlock{.{ .body = @constCast("Text { m(url(\"block\")); }") }};
    var res = try resolveDocument(allocator, &doc, &sheets, &registry, &blocks, &.{}, &.{ .dialect = "swiftui" }, null, null);
    defer res.deinit(allocator);
    try expectNodeMods(&res, 1, &.{
        "m(url(\"https://c.example/c/more/import\"))",
        "m(url(\"https://c.example/c/more/whole\"))",
        "m(url(\"https://c.example/c/whole\"))",
        "m(url(\"https://c.example/c/part\"))",
        "m(url(\"https://c.example/c/whole\"))",
        "m(url(\"https://c.example/c/part\"))",
        "m(url(\"https://c.example/c/own\"))",
        "m(url(\"https://c.example/c/own-part\"))",
        "m(url(\"https://c.example/c/fallback\"))",
        // These are in the page, so the client reads them like the addresses in its attributes.
        "m(url(\"style\"))",
        "m(url(\"whole\"))",
        "m(url(\"block\"))",
        "m(url(\"whole\"))",
        "m(url(\"attribute\"))",
    });
}

test "a statement does not grow beyond its limit with the address of its stylesheet" {
    const allocator = std.testing.allocator;
    const doc = types.SubtreeNode{ .id = 1, .kind = .element, .tag_name = "Text" };
    const url = "https://cdn.example/" ++ "a" ** 500 ++ "/app.vss";
    const css = "Text { m(" ++ "url(\"b\"), " ** 7 ++ "1); m(" ++ "url(\"b\"), " ** 8 ++ "1); bold(); }";
    var res = try resolveDocument(allocator, &doc, &.{.{ .url = url, .body = css }}, &.empty, &.{}, &.{}, &.{ .dialect = "swiftui" }, null, null);
    defer res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), res.style_table.len);
    try std.testing.expect(res.style_table[0].len > 3500 and res.style_table[0].len <= vss_parser.MAX_VAR_EXPANDED_BYTES);
    try std.testing.expectEqualStrings("bold()", res.style_table[1]);
    try std.testing.expectEqual(@as(usize, 1), res.diagnostics.len);
}

test "attr() and attribute selectors do not see secrets (VSS 8.3)" {
    const allocator = std.testing.allocator;
    const secret = [_]types.KeyValue{
        .{ .key = "value", .value = "s3cret" },
        .{ .key = "text", .value = "s3cret" },
        .{ .key = "nonce", .value = "s3cret" },
        .{ .key = "content", .value = "s3cret" },
    };
    try expectArgument("swiftui", "SecureField", &secret, "attr(value, 1), attr(text, 1), attr(nonce, 1)", "1, 1, 1");
    try expectArgument("swiftui", "SecureField", &secret, "attr(content)", "\"s3cret\"");
    try expectArgument("swiftui", "TextField", &secret, "attr(value), attr(nonce, 1)", "\"s3cret\", 1");
    try expectArgument("winui3", "PasswordBox", &.{.{ .key = "Password", .value = "s3cret" }}, "attr(Password, 1)", "1");
    try expectArgument("winui3", "TextBox", &.{.{ .key = "Text", .value = "Ada" }}, "attr(Text, 1)", "\"Ada\"");

    var kids = [_]types.SubtreeNode{
        .{ .id = 2, .kind = .element, .tag_name = "meta", .attributes = @constCast(&secret) },
        .{ .id = 3, .kind = .element, .tag_name = "SecureField", .attributes = @constCast(&secret) },
        .{ .id = 4, .kind = .element, .tag_name = "TextField", .attributes = @constCast(&secret) },
        .{ .id = 5, .kind = .element, .tag_name = "PasswordBox", .attributes = @constCast(&[_]types.KeyValue{
            .{ .key = "Password", .value = "s3cret" },
            .{ .key = "value", .value = "shown" },
        }) },
    };
    const doc = types.SubtreeNode{ .id = 1, .kind = .element, .tag_name = "VStack", .children = &kids };
    const sheets = [_]StylesheetSource{.{ .url = "", .body =
        \\[value^="s"] { value(); }
        \\[nonce] { nonce(); }
        \\meta[content] ~ TextField { meta(); }
        \\TextField:not([nonce]) { hidden(); }
        \\PasswordBox[Password^="s"] { password(); }
        \\PasswordBox:not([Password]) { hidden(); }
    }};
    var elements = try ElementRegistry.fromManifest(allocator, &vml_custom_elements.test_manifest);
    defer elements.deinit(allocator);
    var res = try resolveDocumentWithOptions(allocator, &doc, &sheets, &.empty, &.{}, &.{}, &.{ .dialect = "swiftui" }, null, null, .{ .elements = &elements });
    defer res.deinit(allocator);
    try expectNodeMods(&res, 3, &.{});
    try expectNodeMods(&res, 4, &.{ "value()", "hidden()" });
    try expectNodeMods(&res, 5, &.{ "value()", "hidden()" });
}

test "the value of a hidden element is a secret (VSS 8.3)" {
    const allocator = std.testing.allocator;
    var elements = try ElementRegistry.fromManifest(allocator, &vml_custom_elements.test_manifest);
    defer elements.deinit(allocator);

    // `hidden` is read like every other boolean attribute.
    const cases = [_]struct { hidden: ?[]const u8, is_secret: bool }{
        .{ .hidden = null, .is_secret = false },
        .{ .hidden = "", .is_secret = true },
        .{ .hidden = "true", .is_secret = true },
        .{ .hidden = "1", .is_secret = true },
        .{ .hidden = "hidden", .is_secret = true },
        .{ .hidden = "false", .is_secret = false },
        .{ .hidden = "0", .is_secret = false },
        .{ .hidden = "yes", .is_secret = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("hidden={?s}\n", .{case.hidden});
        const attributes = [_]types.KeyValue{
            .{ .key = "value", .value = "s3cret" },
            .{ .key = "text", .value = "s3cret" },
            .{ .key = "name", .value = "token" },
            .{ .key = "hidden", .value = case.hidden orelse "" },
        };
        const given = @constCast(attributes[0 .. attributes.len - @intFromBool(case.hidden == null)]);
        var kids = [_]types.SubtreeNode{
            .{ .id = 2, .kind = .element, .tag_name = "TextField", .attributes = given },
            .{ .id = 3, .kind = .element, .tag_name = "Text" },
            // The manifest gives it no value.
            .{ .id = 4, .kind = .element, .tag_name = "Label", .attributes = given },
        };
        const doc = types.SubtreeNode{ .id = 1, .kind = .element, .tag_name = "Form", .children = &kids };
        const sheets = [_]StylesheetSource{.{ .url = "", .body =
            \\TextField[value^="s"] { begins(); }
            \\TextField[text] { has(); }
            \\TextField[name="token"] { name(attr(name)); }
            \\TextField { value(attr(value, 1)); }
            \\TextField[value] + Text { next(); }
            \\Form:has([value^="s3"]:not(Label)) { form(); }
            \\Label[value] { label(); }
        }};
        var res = try resolveDocumentWithOptions(allocator, &doc, &sheets, &.empty, &.{}, &.{}, &.{ .dialect = "swiftui" }, null, null, .{ .elements = &elements });
        defer res.deinit(allocator);
        if (case.is_secret) {
            try expectNodeMods(&res, 1, &.{});
            try expectNodeMods(&res, 2, &.{ "value(1)", "name(\"token\")" });
            try expectNodeMods(&res, 3, &.{});
        } else {
            try expectNodeMods(&res, 1, &.{"form()"});
            try expectNodeMods(&res, 2, &.{ "value(\"s3cret\")", "begins()", "has()", "name(\"token\")" });
            try expectNodeMods(&res, 3, &.{"next()"});
        }
        try expectNodeMods(&res, 4, &.{"label()"});
    }
}

test "a chain in a custom property gives one statement for each modifier" {
    const allocator = std.testing.allocator;
    const doc = types.SubtreeNode{ .id = 1, .kind = .element, .tag_name = "Text", .attributes = @constCast(&[_]types.KeyValue{
        .{ .key = "style", .value = "--look: padding(8).bold(); var(--look).italic()" },
    }) };
    var res = try resolveDocument(allocator, &doc, &.{}, &.empty, &.{}, &.{}, &.{ .dialect = "swiftui" }, null, null);
    defer res.deinit(allocator);
    try expectNodeMods(&res, 1, &.{ "padding(8)", "bold()", "italic()" });
}

test "a custom property has its value on the element that sets it, and the elements inside of it inherit that" {
    var page = try TestPage.read(
        \\<VStack>
        \\  <Button id="outside"/>
        \\  <VStack class="promo"><Button id="inside"/></VStack>
        \\  <VStack class="one"><VStack class="two"><VStack class="three"><Text id="deep"/></VStack></VStack></VStack>
        \\  <VStack id="list" pad="8"><Text id="row" pad="1"/></VStack>
        \\  <VStack class="circle"><Text id="from a"/></VStack>
        \\  <VStack class="circle"><Text id="from b"/></VStack>
        \\</VStack>
    );
    defer page.arena.deinit();
    const css =
        \\:root { --brand: red; --button: var(--brand); --self: 1; }
        \\.promo { --brand: blue; }
        \\Button { tint(var(--button)); background(var(--brand)); }
        \\.one { --foo: 10; }
        \\.two { --bar: var(--foo); }
        \\.three { --foo: var(--bar); }
        \\#deep { padding(var(--foo)); }
        \\#list { --pad: attr(pad); --missing: attr(nothing, attr(pad)); --none: attr(nothing); }
        \\#list, #row { padding(var(--pad)); opacity(var(--missing)); bold(var(--none, false)); italic(var(--none)); image(url(var(--pad))); }
        \\.circle { --a: var(--b, 1); --b: var(--a, 2); --c: var(--a, 3); --self: var(--self, 4); }
        \\[id="from a"] { a(var(--a, 5)); b(var(--b)); c(var(--c)); d(var(--self, 6)); }
        \\[id="from b"] { b(var(--b, 7)); a(var(--a, 5)); c(var(--c)); }
    ;
    const styles = try page.resolve(css, null);
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "outside", &.{ "tint(red)", "background(red)" } },
        .{ "inside", &.{ "tint(red)", "background(blue)" } },
        // This is no circle, because each of them is on another element.
        .{ "deep", &.{"padding(10)"} },
        .{ "list", &.{ "padding(8)", "opacity(8)", "bold(false)" } },
        .{ "row", &.{ "padding(8)", "opacity(8)", "bold(false)" } },
        // In a circle, none has a value, wherever somebody begins.
        .{ "from a", &.{ "a(5)", "c(3)", "d(6)" } },
        .{ "from b", &.{ "b(7)", "a(5)", "c(3)" } },
    }) |case| {
        errdefer std.debug.print("in {s}\n", .{case[0]});
        try expectNodeMods(&styles, (try page.find(case[0])).id, case[1]);
    }

    // If the attribute changes, the elements inside get another value, too.
    const list = try page.find("list");
    for (list.attributes) |*attribute| if (std.mem.eql(u8, attribute.key, "pad")) {
        attribute.value = "9";
    };
    const later = try page.resolve(css, "list");
    try expectNodeMods(&later, (try page.find("row")).id, &.{ "padding(9)", "opacity(9)", "bold(false)" });
}

test "attr() stays as it is written in an argument that takes the name of an attribute" {
    const allocator = std.testing.allocator;
    var attrs = [_]types.KeyValue{
        .{ .key = "showSheet", .value = "true" },
        .{ .key = "query", .value = "cats" },
        .{ .key = "angle", .value = "3" },
        .{ .key = "pad", .value = "8" },
        .{ .key = "style", .value = "sheet(isPresented: attr(showSheet), title: attr(query)); padding(attr(pad type(<number>)))" },
    };
    // The name only helps on the element with the attribute. The elements inside of it inherit the value.
    var inside = [_]types.KeyValue{.{ .key = "style", .value = "sheet(isPresented: var(--shown))" }};
    var children = [_]types.SubtreeNode{.{ .id = 2, .kind = .element, .tag_name = "Text", .attributes = &inside }};
    const root = types.SubtreeNode{ .id = 1, .kind = .element, .tag_name = "VStack", .attributes = &attrs, .children = &children };
    const css =
        \\VStack {
        \\  --shown: attr(showSheet);
        \\  --step: 2;
        \\  searchable(text: attr(query), prompt: attr(query));
        \\  searchable(text : attr(query type(<string>), "a, b"), tokens: [attr(query), "text:"]);
        \\  digitalCrownRotation(attr(angle type(<number>), 0), from: attr(angle type(<number>)));
        \\  digitalCrownRotation(from: 1, attr(angle type(<number>)));
        \\  sheet(isPresented: var(--shown), content: :details);
        \\  sheet(isPresented: attr(missing, var(--step)));
        \\  sheet(isPresented = attr(showSheet));
        \\  sheet(title: "isPresented: (", item: attr(query));
        \\  sheet(isPresented: url(attr(query)));
        \\  overlay(sheet(isPresented: attr(showSheet)));
        \\  padding(1).searchable(text: attr(query)).title(attr(query));
        \\}
    ;
    const sheets = [_]StylesheetSource{.{ .url = "https://app.example/app.vss", .content_type = "text/swiftui+vss", .body = css }};
    var reg: std.StringHashMapUnmanaged(StylesheetSource) = .empty;
    const env = MediaEnvironment{};
    const caps = types.DialectCapabilities{ .dialect = "swiftui" };

    var elements = try ElementRegistry.fromManifest(allocator, &.{
        .dialect = "swiftui",
        .attribute_references = &.{ "sheet.isPresented", "searchable.text", "digitalCrownRotation.0" },
    });
    defer elements.deinit(allocator);
    var res = try resolveDocumentWithOptions(allocator, &root, &sheets, &reg, &.{}, &env, &caps, null, null, .{
        .elements = &elements,
    });
    defer res.deinit(allocator);
    try expectNodeMods(&res, 1, &.{
        "searchable(text: attr(query), prompt: \"cats\")",
        "searchable(text : attr(query type(<string>), \"a, b\"), tokens: [\"cats\", \"text:\"])",
        "digitalCrownRotation(attr(angle type(<number>), 0), from: 3)",
        "digitalCrownRotation(from: 1, 3)",
        "sheet(isPresented: attr(showSheet), content: :details)",
        "sheet(isPresented: attr(missing, 2))",
        "sheet(isPresented = attr(showSheet))",
        "sheet(title: \"isPresented: (\", item: \"cats\")",
        "overlay(sheet(isPresented: true))",
        "padding(1)",
        "searchable(text: attr(query))",
        "title(\"cats\")",
        "sheet(isPresented: attr(showSheet), title: \"cats\")",
        "padding(8)",
    });
    try expectNodeMods(&res, 2, &.{"sheet(isPresented: true)"});

    // Without the list, every value is put in.
    var plain = try resolveDocument(allocator, &root, &.{}, &reg, &.{}, &env, &caps, null, null);
    defer plain.deinit(allocator);
    try expectNodeMods(&plain, 1, &.{ "sheet(isPresented: true, title: \"cats\")", "padding(8)" });
}

test "every parameter of the client profile is a media feature (VSS 9.2)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const Case = struct { query: []const u8, matches: bool };
    const expectCases = struct {
        fn run(allocator: Allocator, env: *const MediaEnvironment, cases: []const Case) !void {
            for (cases) |case| {
                errdefer std.debug.print("{s}\n", .{case.query});
                const list = try vss_parser.parseMediaQueryList(allocator, case.query);
                try std.testing.expectEqual(case.matches, evaluateMediaQueryList(list, env));
            }
        }
    }.run;

    var params = [_]types.KeyValue{
        .{ .key = "scale", .value = "2" },
        .{ .key = "contrast", .value = "increased" },
        .{ .key = "color-scheme", .value = "dark" },
        .{ .key = "gamut", .value = "p3" },
        .{ .key = "dynamic-type", .value = "accessibility3" },
        .{ .key = "locale", .value = "ar-SA" },
        .{ .key = "bold-text", .value = "false" },
        .{ .key = "rows", .value = "30" },
        .{ .key = "input", .value = "keyboard" },
        .{ .key = "tz", .value = "America/New_York" },
    };
    const sent = MediaEnvironment{ .color_scheme = .system, .profile = .{ .params = &params } };
    try expectCases(aa, &sent, &.{
        .{ .query = "(scale: 2.0) and (scale >= 1.5)", .matches = true },
        .{ .query = "(contrast: increased) and (prefers-contrast: more)", .matches = true },
        .{ .query = "(prefers-contrast: no-preference)", .matches = false },
        .{ .query = "(prefers-contrast: less)", .matches = false },
        .{ .query = "(prefers-contrast: increased)", .matches = false },
        .{ .query = "(color-scheme: dark) and (prefers-color-scheme: dark)", .matches = true },
        .{ .query = "(gamut: p3) and (color-gamut: srgb) and (color-gamut: p3)", .matches = true },
        .{ .query = "(gamut: srgb)", .matches = false },
        .{ .query = "(dynamic-type: accessibility3) and (locale: ar-SA)", .matches = true },
        .{ .query = "(bold-text: false) and (min-rows: 30)", .matches = true },
        .{ .query = "(bold-text)", .matches = false },
        .{ .query = "(max-rows: 29)", .matches = false },
        .{ .query = "(hover: none) and (pointer: none)", .matches = true },
        .{ .query = "(tz: \"America/New_York\")", .matches = true },
        .{ .query = "(tz: 'Europe/Berlin')", .matches = false },
        .{ .query = "(spatial: none)", .matches = true },
        .{ .query = "(spatial)", .matches = false },
        .{ .query = "not (spatial: none)", .matches = false },
    });

    const window = MediaEnvironment{ .viewport_width = 700, .viewport_height = 500, .profile = .{ .params = @constCast(&[_]types.KeyValue{
        .{ .key = "os", .value = "26.1.2" },
    }) } };
    try expectCases(aa, &window, &.{
        .{ .query = "all", .matches = true },
        .{ .query = "only all", .matches = true },
        .{ .query = "not all", .matches = false },
        .{ .query = "screen", .matches = true },
        .{ .query = "only screen and (600px <= width)", .matches = true },
        .{ .query = "print", .matches = false },
        .{ .query = "only print", .matches = false },
        .{ .query = "print and (width >= 600px)", .matches = false },
        .{ .query = "not print", .matches = true },
        .{ .query = "not screen and (width >= 800px)", .matches = true },
        .{ .query = "not screen and (width >= 600px)", .matches = false },
        .{ .query = "(600px <= width)", .matches = true },
        .{ .query = "(800px <= width)", .matches = false },
        .{ .query = "(700px > width)", .matches = false },
        .{ .query = "(os >= 26.1.2)", .matches = true },
        .{ .query = "(os >= 26.1.3)", .matches = false },
        .{ .query = "(26.1.1 < os)", .matches = true },
        .{ .query = "(os: 26.1.2)", .matches = true },
    });

    // Nothing is known here, so every feature is false.
    const silent = MediaEnvironment{ .color_scheme = .system, .profile = .{} };
    try expectCases(aa, &silent, &.{
        .{ .query = "(target)", .matches = false },
        .{ .query = "(os)", .matches = false },
        .{ .query = "(os >= 1.0)", .matches = false },
        .{ .query = "(cols >= 1)", .matches = false },
        .{ .query = "not (cols >= 90)", .matches = true },
        .{ .query = "not (min-cols: 90)", .matches = true },
        .{ .query = "not (dynamic-type: large)", .matches = true },
        .{ .query = "(prefers-color-scheme: light)", .matches = false },
        .{ .query = "(prefers-color-scheme)", .matches = false },
        .{ .query = "(color-gamut: srgb)", .matches = false },
        .{ .query = "(color-gamut)", .matches = false },
        .{ .query = "(orientation: portrait)", .matches = false },
        .{ .query = "(orientation)", .matches = false },
        .{ .query = "(hover: none)", .matches = false },
        .{ .query = "(pointer: coarse)", .matches = false },
        .{ .query = "(spatial: none)", .matches = true },
        .{ .query = "not (nonsense: 1)", .matches = false },
    });
}

test ":has() looks into <head>, but not into a <template> or a secret" {
    const allocator = std.testing.allocator;
    var next_id: types.NodeID = 1;
    var doc = try vml_parser.parseRaw(allocator, "<vml><head><meta name=\"csrf-token\" content=\"s3cret\"/><script nonce=\"s3cret\"/></head>" ++
        "<body><Text>A</Text><template><Image/></template></body></vml>", null, &next_id);
    defer doc.deinit(allocator);
    const text = &doc.children[0].children[1].children[0];
    const sheets = [_]StylesheetSource{.{ .url = "", .body =
        \\:root:has(meta) Text { meta(); }
        \\:root:has(> head > meta[name="csrf-token"]) Text { name(); }
        \\:root:has(meta[content]) Text { secret(); }
        \\:root:has(meta[content^="s"]) Text { secret(); }
        \\:root:has(script[nonce]) Text { secret(); }
        \\:root:has(Image) Text { template(); }
    }};
    var res = try resolveDocument(allocator, &doc, &sheets, &.empty, &.{}, &.{}, &.{ .dialect = "swiftui" }, null, null);
    defer res.deinit(allocator);
    try expectNodeMods(&res, text.id, &.{ "meta()", "name()" });
}

/// What the stylesheet `css` says about the outermost element of `page`, and then about its children.
fn expectPrepared(page: []const u8, css: []const u8, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    errdefer std.debug.print("{s}\n", .{css});
    var manifest = vml_custom_elements.test_manifest;
    manifest.prepared_modifiers = &.{ "scaleEffect", "rotationEffect", "Canvas.Left" };
    var elements = try ElementRegistry.fromManifest(allocator, &manifest);
    defer elements.deinit(allocator);
    var next_id: types.NodeID = 1;
    var doc = try vml_parser.parseRaw(allocator, page, &elements, &next_id);
    defer doc.deinit(allocator);
    const root = &doc.children[0];

    const sheets = [_]StylesheetSource{.{ .url = "", .body = css }};
    var res = try resolveDocumentWithOptions(allocator, &doc, &sheets, &.empty, &.{}, &.{}, &.{ .dialect = "swiftui" }, null, null, .{ .elements = &elements });
    defer res.deinit(allocator);

    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(allocator);
    try actual.append(allocator, res.prepared_modifiers.get(root.id) orelse 0);
    for (root.children) |child| try actual.append(allocator, res.prepared_modifiers.get(child.id) orelse 0);
    try std.testing.expectEqualSlices(u8, expected, actual.items);
}

test "finds the elements that a rule can scale or rotate without a change of the page" {
    const page = "<VStack class=\"card\"><Image class=\"photo\"/><Text class=\"title\">A</Text>" ++
        "<TextField class=\"name\" prompt=\"Name\" required=\"true\"/></VStack>";
    // The card, the photo, the title and the name.
    const cases = [_]struct { []const u8, [4]u8 }{
        .{ "", .{ 0, 0, 0, 0 } },
        .{ ".photo { scaleEffect(2); }", .{ 0, 1, 0, 0 } },
        .{ ".photo:hover { bold(); rotationEffect(.degrees(3)).scaleEffect(2); }", .{ 0, 3, 0, 0 } },
        .{ ".photo:hover { Canvas.Left(2); }", .{ 0, 4, 0, 0 } },
        .{ ".photo:hover { bold(); overlay(.scaleEffect(2)); scaleEffects(2); Canvas(2); ScaleEffect(2); }", .{ 0, 0, 0, 0 } },
        // Another element of the selector has the state.
        .{ ".card:hover .photo { scaleEffect(2); }", .{ 0, 1, 0, 0 } },
        .{ ".card:hover > * { scaleEffect(2); }", .{ 0, 1, 1, 1 } },
        .{ ".photo:active ~ .name { scaleEffect(2); }", .{ 0, 0, 0, 1 } },
        .{ ".photo:hover + .title:not(:hover) { scaleEffect(2); }", .{ 0, 0, 1, 0 } },
        .{ ".card:has(.photo:hover) { scaleEffect(2); }", .{ 1, 0, 0, 0 } },
        .{ ".card:not(:has(:focus)) .title { scaleEffect(2); }", .{ 0, 0, 1, 0 } },
        .{ ".card:has(.nowhere:hover) { scaleEffect(2); }", .{ 0, 0, 0, 0 } },
        // Every state, and what is inside of :not() and :is().
        .{ ".photo:active { scaleEffect(2); }", .{ 0, 1, 0, 0 } },
        .{ ".photo:focus { scaleEffect(2); }", .{ 0, 1, 0, 0 } },
        .{ ".photo:focus-visible { scaleEffect(2); }", .{ 0, 1, 0, 0 } },
        .{ ".card:focus-within { scaleEffect(2); }", .{ 1, 0, 0, 0 } },
        .{ ".photo:disabled { scaleEffect(2); }", .{ 0, 1, 0, 0 } },
        .{ ".photo:enabled { scaleEffect(2); }", .{ 0, 1, 0, 0 } },
        .{ ".photo:checked { scaleEffect(2); }", .{ 0, 1, 0, 0 } },
        .{ ".card > :invalid { scaleEffect(2); }", .{ 0, 0, 0, 1 } },
        .{ ".card > :not(:invalid) { scaleEffect(2); }", .{ 0, 1, 1, 1 } },
        .{ ".card > :placeholder-shown { scaleEffect(2); }", .{ 0, 0, 0, 1 } },
        .{ ".photo:not(:hover) { scaleEffect(2); }", .{ 0, 1, 0, 0 } },
        .{ ".photo:not(.photo:hover) { scaleEffect(2); }", .{ 0, 1, 0, 0 } },
        .{ ".photo:not(:not(:hover)) { scaleEffect(2); }", .{ 0, 1, 0, 0 } },
        .{ ".photo:not(.photo, :hover) { scaleEffect(2); }", .{ 0, 0, 0, 0 } },
        .{ ":is(.photo:hover, .title):active { scaleEffect(2); }", .{ 0, 1, 1, 0 } },
        .{ ".card:where(:hover, .open) .title { scaleEffect(2); }", .{ 0, 0, 1, 0 } },
        .{ ".card > :nth-child(1 of :hover) { scaleEffect(2); }", .{ 0, 1, 1, 1 } },
        .{ ".card > :nth-child(3 of :hover) { scaleEffect(2); }", .{ 0, 0, 0, 1 } },
        .{ ".card > :nth-last-child(2 of :not(:hover)) { scaleEffect(2); }", .{ 0, 1, 1, 0 } },
        .{ ".card > :not(:nth-child(1 of :hover)) { scaleEffect(2); }", .{ 0, 1, 1, 1 } },
        .{ ".card > :not(:nth-child(n of :not(.x))) { scaleEffect(2); }", .{ 0, 0, 0, 0 } },
        // It needs another class, attribute, element or place. Only a script can change that.
        .{ ".card.open .photo:hover { scaleEffect(2); }", .{ 0, 0, 0, 0 } },
        .{ ".photo[open]:hover, .card > Button:hover, .title:first-child:hover, .title:empty:hover { scaleEffect(2); }", .{ 0, 0, 0, 0 } },
        .{ ".photo:first-child:empty:hover { scaleEffect(2); }", .{ 0, 1, 0, 0 } },
        // The window or the client can change.
        .{ "@media (min-width: 9000px) { .photo { scaleEffect(2); } }", .{ 0, 1, 0, 0 } },
        .{ "@media (max-width: 9000px) { @layer a { .photo { scaleEffect(2); } } }", .{ 0, 1, 0, 0 } },
        .{ "@supports (nothing) { .title:hover { scaleEffect(2); } }", .{ 0, 0, 1, 0 } },
        // A custom property can hold whole modifiers.
        .{ ".card { --press: scaleEffect(2).bold(); } .photo:active { var(--press); }", .{ 0, 1, 0, 0 } },
        .{ ".card { --b: VAR(--a, bold()); } .title { var( --b ); } .card:hover { --a: rotationEffect(2); }", .{ 0, 0, 2, 0 } },
        .{ ".photo:active { var(--nothing, scaleEffect(2)); }", .{ 0, 1, 0, 0 } },
        .{ ".card { --press: scaleEffect(2); --press-more: bold(); } .photo { background(var(--press)); } .title { var(--press-more); }", .{ 0, 0, 0, 0 } },
        .{ ".card { --a: var(--b); --b: var(--a); } .photo { var(--a); }", .{ 0, 0, 0, 0 } },
    };
    for (cases) |case| try expectPrepared(page, case[0], &case[1]);
}

test "finds the modifiers in a style attribute, too" {
    const page = "<VStack style=\"--press: scaleEffect(2); padding(2)\"><Image style=\"rotationEffect(1)\"/>" ++
        "<Text style=\"var(--press)\">A</Text><Button/></VStack>";
    try expectPrepared(page, "", &.{ 0, 2, 1, 0 });
    try expectPrepared(page, "Button:active { var(--press); } Image:hover { scaleEffect(2); }", &.{ 0, 3, 1, 1 });
    try expectPrepared("<Text style=\"--a: var(--b); var(--a)\"/>", ":root:hover { --b: scaleEffect(2); }", &.{1});
}
