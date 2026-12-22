const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const wire = @import("wire.zig");

// ============================================================================
// VSS 1.0 Core Limits (§2.3)
// ============================================================================

/// Maximum byte budget per stylesheet source (UTF-8 bytes).
pub const MAX_STYLESHEET_BYTES: usize = 512_000;
/// Maximum nesting depth for rules, at-rules, and logical selector expressions.
pub const MAX_NESTING_DEPTH: usize = 64;
/// Maximum `@import` chain depth.
pub const MAX_IMPORT_DEPTH: usize = 8;
/// Maximum total `@import` expansions across an entire resolution pass (kills diamond $k^8$ blowup).
pub const MAX_TOTAL_IMPORTS: usize = 64;
/// Maximum expanded selector combinations per rule (kills `& &` CSS nesting exponential blowup).
pub const MAX_EXPANDED_SELECTORS_PER_RULE: usize = 128;
/// Maximum recursive substitution depth for `var()` / `attr()` fallbacks.
pub const MAX_VAR_EXPANSION_DEPTH: usize = 32;
/// Maximum expanded UTF-8 byte length for a single resolved modifier statement.
pub const MAX_VAR_EXPANDED_BYTES: usize = 4_096;

// ============================================================================
// Diagnostics & Specificity (§5.3, §13)
// ============================================================================

pub const Severity = enum(u8) {
    warning = 0,
    @"error" = 1,
};

pub const Diagnostic = struct {
    severity: Severity = .warning,
    message: []const u8,

    pub fn deinit(self: *Diagnostic, allocator: Allocator) void {
        if (self.message.len > 0) allocator.free(self.message);
        self.message = "";
    }

    pub fn clone(self: Diagnostic, allocator: Allocator) Allocator.Error!Diagnostic {
        return .{
            .severity = self.severity,
            .message = try allocator.dupe(u8, self.message),
        };
    }
};

/// CSS Selectors Level 4 specificity 3-tuple `(A, B, C)` (§5.3).
pub const Specificity = struct {
    a: u32 = 0,
    b: u32 = 0,
    c: u32 = 0,

    pub const zero: Specificity = .{ .a = 0, .b = 0, .c = 0 };

    pub fn add(self: Specificity, other: Specificity) Specificity {
        return .{
            .a = self.a +| other.a,
            .b = self.b +| other.b,
            .c = self.c +| other.c,
        };
    }

    pub fn order(self: Specificity, other: Specificity) std.math.Order {
        if (self.a != other.a) return std.math.order(self.a, other.a);
        if (self.b != other.b) return std.math.order(self.b, other.b);
        return std.math.order(self.c, other.c);
    }

    pub fn lessThan(self: Specificity, other: Specificity) bool {
        return self.order(other) == .lt;
    }

    pub fn greaterThanOrEqual(self: Specificity, other: Specificity) bool {
        return self.order(other) != .lt;
    }

    pub fn eql(self: Specificity, other: Specificity) bool {
        return self.a == other.a and self.b == other.b and self.c == other.c;
    }
};

// ============================================================================
// Selector AST (§5)
// ============================================================================

pub const AttributeOperator = enum(u8) {
    exists = 0,
    equals = 1,
    includes = 2,
    dash_match = 3,
    prefix = 4,
    suffix = 5,
    substring = 6,
};

pub const AttributeCaseSensitivity = enum(u8) {
    sensitive = 0,
    insensitive = 1,
};

pub const NthExpression = struct {
    a: i32,
    b: i32,
    of_selectors: ?[]const ComplexSelector = null,

    pub fn matches(self: NthExpression, one_based_index: usize) bool {
        if (one_based_index < 1) return false;
        const idx_i64: i64 = @intCast(one_based_index);
        if (self.a == 0) {
            return idx_i64 == @as(i64, self.b);
        }
        const a_i64: i64 = self.a;
        const diff: i64 = idx_i64 - @as(i64, self.b);
        if (@rem(diff, a_i64) != 0) return false;
        return @divTrunc(diff, a_i64) >= 0;
    }
};

pub const PseudoClass = union(enum) {
    root,
    first_child,
    last_child,
    only_child,
    nth_child: NthExpression,
    nth_last_child: NthExpression,
    empty,
    hover,
    active,
    focus,
    focus_visible,
    focus_within,
    disabled,
    enabled,
    checked,
    invalid,
    placeholder_shown,
    is_selectors: []const ComplexSelector,
    where_selectors: []const ComplexSelector,
    not_selectors: []const ComplexSelector,
    has_selectors: []const RelativeSelector,
};

pub const PseudoElement = union(enum) {
    slot: []const u8,
};

pub const AttributeSelector = struct {
    name: []const u8,
    op: AttributeOperator,
    value: ?[]const u8 = null,
    case_sensitivity: AttributeCaseSensitivity = .sensitive,
};

pub const SimpleSelector = union(enum) {
    type_name: []const u8,
    universal,
    class_name: []const u8,
    id: []const u8,
    attribute: AttributeSelector,
    pseudo_class: PseudoClass,
    nesting_parent,
};

pub const CompoundSelector = struct {
    simples: []const SimpleSelector,
    pseudo_element: ?PseudoElement = null,

    pub fn computeSpecificity(self: CompoundSelector) Specificity {
        var total = Specificity.zero;
        for (self.simples) |simple| {
            switch (simple) {
                .id => total = total.add(.{ .a = 1 }),
                .class_name, .attribute => total = total.add(.{ .b = 1 }),
                .type_name => total = total.add(.{ .c = 1 }),
                .universal, .nesting_parent => {},
                .pseudo_class => |pc| switch (pc) {
                    .where_selectors => {},
                    .is_selectors, .not_selectors => |list| {
                        var max_spec = Specificity.zero;
                        for (list) |sel| {
                            if (max_spec.lessThan(sel.specificity)) max_spec = sel.specificity;
                        }
                        total = total.add(max_spec);
                    },
                    .has_selectors => |list| {
                        var max_spec = Specificity.zero;
                        for (list) |rel| {
                            if (max_spec.lessThan(rel.specificity)) max_spec = rel.specificity;
                        }
                        total = total.add(max_spec);
                    },
                    .nth_child, .nth_last_child => |expr| {
                        total = total.add(.{ .b = 1 });
                        if (expr.of_selectors) |of_list| {
                            var max_spec = Specificity.zero;
                            for (of_list) |sel| {
                                if (max_spec.lessThan(sel.specificity)) max_spec = sel.specificity;
                            }
                            total = total.add(max_spec);
                        }
                    },
                    else => total = total.add(.{ .b = 1 }),
                },
            }
        }
        if (self.pseudo_element != null) {
            total = total.add(.{ .c = 1 });
        }
        return total;
    }
};

pub const Combinator = enum(u8) {
    descendant = 0,
    child = 1,
    next_sibling = 2,
    subsequent_sibling = 3,
};

pub const ComplexSelectorSegment = struct {
    combinator: Combinator,
    compound: CompoundSelector,
};

pub const ComplexSelector = struct {
    head: CompoundSelector,
    tail: []const ComplexSelectorSegment = &.{},
    specificity: Specificity,

    pub fn init(head: CompoundSelector, tail: []const ComplexSelectorSegment) ComplexSelector {
        var spec = head.computeSpecificity();
        for (tail) |seg| {
            spec = spec.add(seg.compound.computeSpecificity());
        }
        return .{
            .head = head,
            .tail = tail,
            .specificity = spec,
        };
    }

    pub fn rightmostCompound(self: ComplexSelector) CompoundSelector {
        if (self.tail.len > 0) return self.tail[self.tail.len - 1].compound;
        return self.head;
    }
};

pub const RelativeSelector = struct {
    leading_combinator: Combinator,
    selector: ComplexSelector,
    specificity: Specificity,

    pub fn init(leading_combinator: Combinator, selector: ComplexSelector) RelativeSelector {
        return .{
            .leading_combinator = leading_combinator,
            .selector = selector,
            .specificity = selector.specificity,
        };
    }
};

// ============================================================================
// Media Query AST (§9.2)
// ============================================================================

pub const ComparisonOp = enum(u8) {
    less_than = 0,
    less_than_or_equal = 1,
    greater_than = 2,
    greater_than_or_equal = 3,
    equal = 4,

    pub fn flipped(self: ComparisonOp) ComparisonOp {
        return switch (self) {
            .less_than => .greater_than,
            .less_than_or_equal => .greater_than_or_equal,
            .greater_than => .less_than,
            .greater_than_or_equal => .less_than_or_equal,
            .equal => .equal,
        };
    }

    pub fn parse(raw: []const u8) ?ComparisonOp {
        if (std.mem.eql(u8, raw, "<")) return .less_than;
        if (std.mem.eql(u8, raw, "<=")) return .less_than_or_equal;
        if (std.mem.eql(u8, raw, ">")) return .greater_than;
        if (std.mem.eql(u8, raw, ">=")) return .greater_than_or_equal;
        if (std.mem.eql(u8, raw, "=")) return .equal;
        return null;
    }
};

pub const MediaRangeComparison = struct {
    op: ComparisonOp,
    value: []const u8,
};

pub const MediaFeature = union(enum) {
    boolean: []const u8,
    exact: struct {
        name: []const u8,
        value: []const u8,
    },
    range: struct {
        name: []const u8,
        comparisons: []const MediaRangeComparison,
    },
};

pub const MediaCondition = union(enum) {
    feature: MediaFeature,
    not: *const MediaCondition,
    and_list: []const MediaCondition,
    or_list: []const MediaCondition,
    invalid,
};

pub const MediaType = union(enum) {
    all,
    screen,
    print,
    speech,
    other: []const u8,
};

pub const MediaQuery = struct {
    negated: bool = false,
    media_type: ?MediaType = null,
    condition: ?MediaCondition = null,
    is_invalid: bool = false,
};

pub const MediaQueryList = struct {
    queries: []const MediaQuery,
};

// ============================================================================
// Supports Condition AST (§9.3)
// ============================================================================

pub const SupportsCondition = union(enum) {
    element: []const u8,
    modifier: struct {
        name: []const u8,
        arguments: ?[]const u8,
        has_parens: bool = true,
        normalized_query: []const u8,
    },
    not: *const SupportsCondition,
    and_list: []const SupportsCondition,
    or_list: []const SupportsCondition,
    invalid,
};

// ============================================================================
// Stylesheet & Rule AST (§6, §9, §10)
// ============================================================================

pub const LayerTarget = union(enum) {
    named: []const []const u8,
    anonymous,
};

pub const ImportRule = struct {
    raw_url: []const u8,
    resolved_url: ?[]const u8 = null,
    layer: ?LayerTarget = null,
    supports_condition: ?SupportsCondition = null,
    media_query: ?MediaQueryList = null,
};

pub const CustomPropertyDeclaration = struct {
    name: []const u8,
    value: []const u8,
};

pub const RuleStatement = union(enum) {
    reset,
    modifier: []const u8,
};

pub const StyleRule = struct {
    selectors: []const ComplexSelector,
    custom_properties: []const CustomPropertyDeclaration = &.{},
    statements: []const RuleStatement = &.{},
};

pub const StylesheetItem = union(enum) {
    import_rule: ImportRule,
    layer_statement: []const []const []const u8,
    layer_block: struct {
        target: LayerTarget,
        items: []const StylesheetItem,
    },
    media_block: struct {
        query: MediaQueryList,
        items: []const StylesheetItem,
    },
    supports_block: struct {
        condition: SupportsCondition,
        items: []const StylesheetItem,
    },
    font_face: types.FontFacePayload,
    style_rule: StyleRule,
};

/// Arena-backed parsed VSS 1.0 stylesheet. Call `deinit()` to free all AST memory in O(1) blocks.
pub const ParsedStylesheet = struct {
    arena: std.heap.ArenaAllocator,
    items: []const StylesheetItem = &.{},
    font_faces: []const types.FontFacePayload = &.{},
    diagnostics: []const Diagnostic = &.{},

    pub fn deinit(self: *ParsedStylesheet) void {
        self.arena.deinit();
        self.items = &.{};
        self.font_faces = &.{};
        self.diagnostics = &.{};
    }
};

/// Result of parsing an inline `style="..."` attribute (§7.1).
pub const InlineStyleResult = struct {
    custom_properties: []CustomPropertyDeclaration = &.{},
    statements: []RuleStatement = &.{},
    diagnostics: []Diagnostic = &.{},

    pub fn deinit(self: *InlineStyleResult, allocator: Allocator) void {
        for (self.custom_properties) |cp| {
            allocator.free(cp.name);
            allocator.free(cp.value);
        }
        if (self.custom_properties.len > 0) allocator.free(self.custom_properties);
        for (self.statements) |stmt| {
            switch (stmt) {
                .reset => {},
                .modifier => |m| allocator.free(m),
            }
        }
        if (self.statements.len > 0) allocator.free(self.statements);
        for (self.diagnostics) |*d| d.deinit(allocator);
        if (self.diagnostics.len > 0) allocator.free(self.diagnostics);
        self.custom_properties = &.{};
        self.statements = &.{};
        self.diagnostics = &.{};
    }
};

// ============================================================================
// Public Entry Points
// ============================================================================

/// Strips an optional leading UTF-8 BOM (`\xEF\xBB\xBF`) and all `/* ... */` block comments
/// outside quoted strings (§4). Unclosed comments run safely to EOF. Line comments (`//`)
/// are NOT stripped so unquoted URLs (`https://...`) remain intact.
pub fn stripBomAndComments(allocator: Allocator, source: []const u8) Allocator.Error![]u8 {
    var input = source;
    if (input.len >= 3 and input[0] == 0xEF and input[1] == 0xBB and input[2] == 0xBF) {
        input = input[3..];
    }

    if (std.mem.indexOf(u8, input, "/*") == null) {
        return try allocator.dupe(u8, input);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);

    var i: usize = 0;
    var active_quote: ?u8 = null;

    while (i < input.len) {
        const ch = input[i];
        if (active_quote) |quote| {
            try out.append(allocator, ch);
            if (ch == '\\' and i + 1 < input.len) {
                i += 1;
                try out.append(allocator, input[i]);
            } else if (ch == quote) {
                active_quote = null;
            }
            i += 1;
            continue;
        }

        if (ch == '"' or ch == '\'') {
            active_quote = ch;
            try out.append(allocator, ch);
            i += 1;
            continue;
        }

        if (ch == '/' and i + 1 < input.len and input[i + 1] == '*') {
            i += 2;
            while (i < input.len) {
                if (input[i] == '*' and i + 1 < input.len and input[i + 1] == '/') {
                    i += 2;
                    break;
                }
                i += 1;
            }
            // Preserve token separation where a comment occurred.
            try out.append(allocator, ' ');
            continue;
        }

        try out.append(allocator, ch);
        i += 1;
    }

    return out.toOwnedSlice(allocator);
}

/// Resolves `raw_url` against `base_url` while enforcing VSS §2.3 URL scheme safety.
/// Rejects `javascript:`, `vbscript:`, control characters, `data:` (by default), and remote `file:` URLs.
pub fn resolveAndSanitizeUrl(
    allocator: Allocator,
    raw_url: []const u8,
    base_url: ?[]const u8,
) Allocator.Error!?[]u8 {
    return resolveAndSanitizeUrlEx(allocator, raw_url, base_url, false);
}

/// Extended URL resolution & sanitization allowing `data:image/*` and `data:font/*`
/// when `allow_data_scheme == true` (used by `@font-face` and `attr(... type(<url>))`).
/// Rejects `data:text/html`, >64-byte schemes, and relative URLs against non-http(s)/file bases.
pub fn resolveAndSanitizeUrlEx(
    allocator: Allocator,
    raw_url: []const u8,
    base_url: ?[]const u8,
    allow_data_scheme: bool,
) Allocator.Error!?[]u8 {
    const trimmed = trimAscii(raw_url);
    if (trimmed.len == 0) return null;

    // Reject ASCII control characters or embedded newlines in URLs.
    for (trimmed) |b| {
        if (b < 0x20 or b == 0x7F) return null;
    }

    // Detect an explicit leading scheme (RFC 3986); reject schemes > 64 bytes.
    var scheme_buf: [64]u8 = undefined;
    switch (extractExplicitScheme(trimmed, &scheme_buf)) {
        .too_long => return null,
        .scheme => |scheme| {
            if (std.mem.eql(u8, scheme, "javascript") or std.mem.eql(u8, scheme, "vbscript")) {
                return null;
            }
            if (std.mem.eql(u8, scheme, "http") or std.mem.eql(u8, scheme, "https")) {
                return try standardizeAbsoluteHttpUrl(allocator, trimmed);
            }
            if (std.mem.eql(u8, scheme, "data")) {
                if (!allow_data_scheme) return null;
                if (!isAllowedSafeDataUrl(trimmed)) return null;
                return try allocator.dupe(u8, trimmed);
            }
            if (std.mem.eql(u8, scheme, "file")) {
                // Only allow local `file:` URLs when base_url itself is a local `file:` URL.
                const base = base_url orelse return null;
                var base_scheme_buf: [64]u8 = undefined;
                const base_scheme = switch (extractExplicitScheme(trimAscii(base), &base_scheme_buf)) {
                    .scheme => |s| s,
                    .none, .too_long => return null,
                };
                if (!std.mem.eql(u8, base_scheme, "file")) return null;
                return try standardizeLocalFileUrl(allocator, trimmed);
            }
            return null;
        },
        .none => {},
    }

    // Protocol-relative URL (`//host/path`).
    if (std.mem.startsWith(u8, trimmed, "//")) {
        if (base_url) |base| {
            var base_scheme_buf: [64]u8 = undefined;
            switch (extractExplicitScheme(trimAscii(base), &base_scheme_buf)) {
                .scheme => |base_scheme| {
                    if (std.mem.eql(u8, base_scheme, "http") or std.mem.eql(u8, base_scheme, "https")) {
                        const combined = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ base_scheme, trimmed });
                        defer allocator.free(combined);
                        return try standardizeAbsoluteHttpUrl(allocator, combined);
                    }
                },
                .none, .too_long => {},
            }
        }
        return null;
    }

    // Relative URL resolution: allow http(s) base, local file base, or path-only base;
    // reject relative URLs against any other explicit scheme (e.g. `javascript:`, `data:`, >64-byte).
    var base_path: ?[]const u8 = null;
    if (base_url) |base_raw| {
        const base = trimAscii(base_raw);
        if (base.len > 0) {
            var base_scheme_buf: [64]u8 = undefined;
            switch (extractExplicitScheme(base, &base_scheme_buf)) {
                .too_long => return null,
                .scheme => |base_scheme| {
                    if (std.mem.eql(u8, base_scheme, "http") or std.mem.eql(u8, base_scheme, "https")) {
                        return try resolveRelativeAgainstHttpBase(allocator, trimmed, base);
                    }
                    if (std.mem.eql(u8, base_scheme, "file")) {
                        return try resolveRelativeAgainstFileBase(allocator, trimmed, base);
                    }
                    return null;
                },
                .none => {
                    const p = stripQueryAndFragment(base);
                    if (p.len > 0) base_path = p;
                },
            }
        }
    }

    return try resolveRelativePath(allocator, trimmed, base_path);
}

fn isAllowedSafeDataUrl(url: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, url, ':') orelse return false;
    const after_colon = url[colon + 1 ..];
    const comma = std.mem.indexOfScalar(u8, after_colon, ',') orelse return false;
    const meta = after_colon[0..comma];
    const semi = std.mem.indexOfScalar(u8, meta, ';') orelse meta.len;
    const mime = trimAscii(meta[0..semi]);
    if (mime.len == 0) return false;
    if (std.ascii.startsWithIgnoreCase(mime, "image/")) {
        const subtype = mime["image/".len..];
        if (subtype.len == 0) return false;
        // Reject SVG data URLs (can embed active script content).
        if (std.ascii.eqlIgnoreCase(subtype, "svg+xml")) return false;
        return true;
    }
    if (std.ascii.startsWithIgnoreCase(mime, "font/")) {
        return mime["font/".len..].len > 0;
    }
    return false;
}

/// Parses a complete VSS 1.0 stylesheet source.
pub fn parseStylesheet(
    allocator: Allocator,
    source: []const u8,
    base_url: ?[]const u8,
) Allocator.Error!ParsedStylesheet {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const aa = arena.allocator();

    if (source.len > MAX_STYLESHEET_BYTES) {
        const msg = try std.fmt.allocPrint(
            aa,
            "VSS stylesheet exceeded maximum size limit of {d} bytes ({d} bytes).",
            .{ MAX_STYLESHEET_BYTES, source.len },
        );
        const diags = try aa.alloc(Diagnostic, 1);
        diags[0] = .{ .severity = .warning, .message = msg };
        return .{
            .arena = arena,
            .items = &.{},
            .font_faces = &.{},
            .diagnostics = diags,
        };
    }

    const cleaned = try stripBomAndComments(aa, source);
    const base_copy: ?[]const u8 = if (base_url) |b| try aa.dupe(u8, b) else null;

    var scanner = Scanner.init(aa, cleaned, base_copy);
    const items = try scanner.parseStylesheetBody(false, true, 0);

    return .{
        .arena = arena,
        .items = items,
        .font_faces = try scanner.font_faces.toOwnedSlice(aa),
        .diagnostics = try scanner.diagnostics.toOwnedSlice(aa),
    };
}

/// Parses an inline `style="..."` string into custom property declarations, `reset;`
/// directives, and ordered balanced modifier statements. Statements are separated by `;`, and a
/// chain gives one statement for each modifier in it.
pub fn parseInlineStyle(allocator: Allocator, style_text: []const u8) Allocator.Error!InlineStyleResult {
    var tmp_arena = std.heap.ArenaAllocator.init(allocator);
    defer tmp_arena.deinit();
    const aa = tmp_arena.allocator();

    const cleaned = try stripBomAndComments(aa, style_text);
    var scanner = Scanner.init(aa, cleaned, null);
    const parsed = try scanner.parseInlineDeclarations();

    // Clone results onto caller's allocator so InlineStyleResult can be freed normally.
    var custom_props: std.ArrayList(CustomPropertyDeclaration) = .empty;
    errdefer {
        for (custom_props.items) |cp| {
            allocator.free(cp.name);
            allocator.free(cp.value);
        }
        custom_props.deinit(allocator);
    }
    for (parsed.custom_properties) |cp| {
        const name = try allocator.dupe(u8, cp.name);
        errdefer allocator.free(name);
        const val = try allocator.dupe(u8, cp.value);
        errdefer allocator.free(val);
        try custom_props.append(allocator, .{ .name = name, .value = val });
    }

    var stmts: std.ArrayList(RuleStatement) = .empty;
    errdefer {
        for (stmts.items) |st| {
            switch (st) {
                .reset => {},
                .modifier => |m| allocator.free(m),
            }
        }
        stmts.deinit(allocator);
    }
    for (parsed.statements) |st| {
        switch (st) {
            .reset => try stmts.append(allocator, .reset),
            .modifier => |m| {
                const m_dup = try allocator.dupe(u8, m);
                errdefer allocator.free(m_dup);
                try stmts.append(allocator, .{ .modifier = m_dup });
            },
        }
    }

    var diags: std.ArrayList(Diagnostic) = .empty;
    errdefer {
        for (diags.items) |*d| d.deinit(allocator);
        diags.deinit(allocator);
    }
    for (parsed.diagnostics) |d| {
        var d_clone = try d.clone(allocator);
        errdefer d_clone.deinit(allocator);
        try diags.append(allocator, d_clone);
    }

    const owned_props = try custom_props.toOwnedSlice(allocator);
    errdefer {
        for (owned_props) |cp| {
            allocator.free(cp.name);
            allocator.free(cp.value);
        }
        allocator.free(owned_props);
    }
    const owned_stmts = try stmts.toOwnedSlice(allocator);
    errdefer {
        for (owned_stmts) |st| {
            switch (st) {
                .reset => {},
                .modifier => |m| allocator.free(m),
            }
        }
        allocator.free(owned_stmts);
    }
    const owned_diags = try diags.toOwnedSlice(allocator);

    return .{
        .custom_properties = owned_props,
        .statements = owned_stmts,
        .diagnostics = owned_diags,
    };
}

/// Parses a comma-separated CSS selector list (exact case-sensitive matching) using `allocator`.
pub fn parseSelectorList(
    allocator: Allocator,
    source: []const u8,
    allow_nesting: bool,
) Allocator.Error!?[]const ComplexSelector {
    var parser = SelectorParser.init(allocator, source, allow_nesting, true, 0);
    return parser.parseComplexSelectorList(false);
}

/// Parses a CSS Media Queries Level 4/5 query list using `allocator`.
pub fn parseMediaQueryList(allocator: Allocator, source: []const u8) Allocator.Error!MediaQueryList {
    return MediaQueryParser.parseList(allocator, source);
}

/// Parses a VSS `@supports` condition expression (§9.3) using `allocator`.
pub fn parseSupportsCondition(
    allocator: Allocator,
    source: []const u8,
    allow_bare_query: bool,
) Allocator.Error!SupportsCondition {
    return SupportsParser.parse(allocator, source, allow_bare_query, 0);
}

/// Encodes a `ParsedStylesheet` summary (magic, top-level item count, total rule count,
/// font faces, diagnostics) in `FYRE_WIRE_V1` format for C ABI transport.
pub fn encodeParsedStylesheet(allocator: Allocator, sheet: *const ParsedStylesheet) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();

    // Iteratively count total style rules across nested blocks.
    var total_rules: u32 = 0;
    var stack: std.ArrayList([]const StylesheetItem) = .empty;
    defer stack.deinit(allocator);
    if (sheet.items.len > 0) {
        try stack.append(allocator, sheet.items);
    }
    while (stack.items.len > 0) {
        const slice = stack.pop().?;
        for (slice) |item| {
            switch (item) {
                .style_rule => total_rules += 1,
                .layer_block => |lb| if (lb.items.len > 0) try stack.append(allocator, lb.items),
                .media_block => |mb| if (mb.items.len > 0) try stack.append(allocator, mb.items),
                .supports_block => |sb| if (sb.items.len > 0) try stack.append(allocator, sb.items),
                .import_rule, .layer_statement, .font_face => {},
            }
        }
    }

    try enc.writeU32(wire.WIRE_MAGIC);
    try enc.writeU32(@intCast(sheet.items.len));
    try enc.writeU32(total_rules);
    try enc.writeU32(@intCast(sheet.font_faces.len));
    for (sheet.font_faces) |*ff| {
        try enc.writeFontFacePayload(ff);
    }
    try enc.writeU32(@intCast(sheet.diagnostics.len));
    for (sheet.diagnostics) |d| {
        try enc.writeU8(@intFromEnum(d.severity));
        try enc.writeStr(d.message);
    }
    return enc.toOwnedSlice();
}

/// Encodes an `InlineStyleResult` in `FYRE_WIRE_V1` format for C ABI transport.
pub fn encodeInlineStyleResult(allocator: Allocator, res: *const InlineStyleResult) Allocator.Error![]u8 {
    var enc = wire.Encoder.init(allocator);
    errdefer enc.deinit();

    try enc.writeU32(wire.WIRE_MAGIC);
    try enc.writeU32(@intCast(res.custom_properties.len));
    for (res.custom_properties) |cp| {
        try enc.writeStr(cp.name);
        try enc.writeStr(cp.value);
    }
    try enc.writeU32(@intCast(res.statements.len));
    for (res.statements) |stmt| {
        switch (stmt) {
            .reset => try enc.writeU8(0),
            .modifier => |m| {
                try enc.writeU8(1);
                try enc.writeStr(m);
            },
        }
    }
    try enc.writeU32(@intCast(res.diagnostics.len));
    for (res.diagnostics) |d| {
        try enc.writeU8(@intFromEnum(d.severity));
        try enc.writeStr(d.message);
    }
    return enc.toOwnedSlice();
}

// ============================================================================
// URL Helpers (§2.3)
// ============================================================================

pub fn isAsciiWhitespace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 0x0C;
}

pub fn trimAscii(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len and isAsciiWhitespace(s[start])) : (start += 1) {}
    var end: usize = s.len;
    while (end > start and isAsciiWhitespace(s[end - 1])) : (end -= 1) {}
    return s[start..end];
}

pub fn isIdentStart(ch: u8) bool {
    if (ch == '_') return true;
    if ((ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z')) return true;
    return ch >= 0x80;
}

pub fn isIdentChar(ch: u8) bool {
    if (ch == '_' or ch == '-') return true;
    if ((ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9')) return true;
    return ch >= 0x80;
}

fn isHexDigit(ch: u8) bool {
    return (ch >= '0' and ch <= '9') or (ch >= 'A' and ch <= 'F') or (ch >= 'a' and ch <= 'f');
}

fn asciiLowerByte(ch: u8) u8 {
    if (ch >= 'A' and ch <= 'Z') return ch + 0x20;
    return ch;
}

pub fn asciiLowerAlloc(allocator: Allocator, s: []const u8) Allocator.Error![]u8 {
    const out = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = asciiLowerByte(c);
    return out;
}

const SchemeExtract = union(enum) {
    none,
    scheme: []const u8,
    too_long,
};

fn extractExplicitScheme(value: []const u8, buf: []u8) SchemeExtract {
    const colon_idx = std.mem.indexOfScalar(u8, value, ':') orelse return .none;
    if (colon_idx == 0) return .none;
    const prefix = value[0..colon_idx];
    for (prefix) |ch| {
        if (ch == '/' or ch == '?' or ch == '#') return .none;
    }
    var out_len: usize = 0;
    for (prefix) |ch| {
        if (ch == ' ' or ch == '\t') continue;
        const is_alpha = (ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z');
        const is_digit = (ch >= '0' and ch <= '9');
        const is_extra = ch == '+' or ch == '-' or ch == '.';
        if (out_len == 0) {
            if (!is_alpha) return .none;
        } else {
            if (!is_alpha and !is_digit and !is_extra) return .none;
        }
        if (out_len >= buf.len) return .too_long;
        buf[out_len] = asciiLowerByte(ch);
        out_len += 1;
    }
    if (out_len == 0) return .none;
    return .{ .scheme = buf[0..out_len] };
}

fn stripQueryAndFragment(s: []const u8) []const u8 {
    for (s, 0..) |c, i| {
        if (c == '?' or c == '#') return s[0..i];
    }
    return s;
}

fn splitQueryFragment(raw: []const u8) struct { path: []const u8, suffix: []const u8 } {
    for (raw, 0..) |c, i| {
        if (c == '?' or c == '#') {
            return .{ .path = raw[0..i], .suffix = raw[i..] };
        }
    }
    return .{ .path = raw, .suffix = "" };
}

fn normalizePathSegments(allocator: Allocator, combined: []const u8) Allocator.Error![]u8 {
    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(allocator);

    const had_leading_slash = combined.len > 0 and combined[0] == '/';
    const had_trailing_slash = combined.len > 1 and combined[combined.len - 1] == '/';

    var it = std.mem.splitScalar(u8, combined, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) {
            continue;
        } else if (std.mem.eql(u8, part, "..")) {
            if (segments.items.len > 0) {
                _ = segments.pop();
            }
        } else {
            try segments.append(allocator, part);
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (had_leading_slash) try out.append(allocator, '/');
    for (segments.items, 0..) |seg, idx| {
        if (idx > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, seg);
    }
    if (out.items.len == 0) {
        try out.append(allocator, '/');
    } else if (had_trailing_slash and out.items[out.items.len - 1] != '/') {
        try out.append(allocator, '/');
    }
    return out.toOwnedSlice(allocator);
}

fn resolveRelativePath(allocator: Allocator, raw: []const u8, base_path: ?[]const u8) Allocator.Error![]u8 {
    const parts = splitQueryFragment(raw);
    const path_part = parts.path;
    const suffix = parts.suffix;

    var combined: std.ArrayList(u8) = .empty;
    defer combined.deinit(allocator);

    if (path_part.len > 0 and path_part[0] == '/') {
        try combined.appendSlice(allocator, path_part);
    } else if (base_path) |bp| {
        if (std.mem.lastIndexOfScalar(u8, bp, '/')) |last_slash| {
            try combined.appendSlice(allocator, bp[0 .. last_slash + 1]);
            try combined.appendSlice(allocator, path_part);
        } else {
            try combined.append(allocator, '/');
            try combined.appendSlice(allocator, path_part);
        }
    } else {
        try combined.append(allocator, '/');
        try combined.appendSlice(allocator, path_part);
    }

    const norm = try normalizePathSegments(allocator, combined.items);
    defer allocator.free(norm);

    if (suffix.len == 0) return try allocator.dupe(u8, norm);
    return try std.fmt.allocPrint(allocator, "{s}{s}", .{ norm, suffix });
}

fn standardizeAbsoluteHttpUrl(allocator: Allocator, url: []const u8) Allocator.Error!?[]u8 {
    const scheme_sep = std.mem.indexOf(u8, url, "://") orelse return null;
    const after_sep = scheme_sep + 3;
    if (after_sep >= url.len) return null;

    var scheme_lower_buf: [16]u8 = undefined;
    if (scheme_sep > scheme_lower_buf.len) return null;
    for (url[0..scheme_sep], 0..) |c, i| scheme_lower_buf[i] = asciiLowerByte(c);
    const scheme_lower = scheme_lower_buf[0..scheme_sep];

    // Find end of authority (first '/', '?', or '#').
    var auth_end: usize = after_sep;
    while (auth_end < url.len and url[auth_end] != '/' and url[auth_end] != '?' and url[auth_end] != '#') : (auth_end += 1) {}
    const authority = url[after_sep..auth_end];
    if (authority.len == 0) return null;

    const rest = url[auth_end..];
    if (rest.len == 0) {
        return try std.fmt.allocPrint(allocator, "{s}://{s}", .{ scheme_lower, authority });
    }
    const parts = splitQueryFragment(rest);
    if (parts.path.len == 0) {
        return try std.fmt.allocPrint(allocator, "{s}://{s}{s}", .{ scheme_lower, authority, parts.suffix });
    }
    const norm_path = try normalizePathSegments(allocator, parts.path);
    defer allocator.free(norm_path);
    return try std.fmt.allocPrint(allocator, "{s}://{s}{s}{s}", .{ scheme_lower, authority, norm_path, parts.suffix });
}

fn standardizeLocalFileUrl(allocator: Allocator, url: []const u8) Allocator.Error!?[]u8 {
    const scheme_sep = std.mem.indexOf(u8, url, "://") orelse return null;
    const after_sep = scheme_sep + 3;
    if (after_sep > url.len) return null;

    // Extract authority (host) before first '/'.
    var slash_idx: usize = after_sep;
    while (slash_idx < url.len and url[slash_idx] != '/' and url[slash_idx] != '?' and url[slash_idx] != '#') : (slash_idx += 1) {}
    const host = url[after_sep..slash_idx];
    if (host.len > 0 and !std.ascii.eqlIgnoreCase(host, "localhost")) {
        return null;
    }

    const rest = url[slash_idx..];
    const parts = splitQueryFragment(rest);
    const norm_path = try normalizePathSegments(allocator, if (parts.path.len > 0) parts.path else "/");
    defer allocator.free(norm_path);
    return try std.fmt.allocPrint(allocator, "file://{s}{s}{s}", .{ host, norm_path, parts.suffix });
}

fn resolveRelativeAgainstHttpBase(
    allocator: Allocator,
    rel: []const u8,
    base: []const u8,
) Allocator.Error!?[]u8 {
    const scheme_sep = std.mem.indexOf(u8, base, "://") orelse return null;
    const after_sep = scheme_sep + 3;
    var auth_end: usize = after_sep;
    while (auth_end < base.len and base[auth_end] != '/' and base[auth_end] != '?' and base[auth_end] != '#') : (auth_end += 1) {}
    const authority = base[after_sep..auth_end];
    if (authority.len == 0) return null;

    var scheme_buf: [16]u8 = undefined;
    if (scheme_sep > scheme_buf.len) return null;
    for (base[0..scheme_sep], 0..) |c, i| scheme_buf[i] = asciiLowerByte(c);
    const scheme_lower = scheme_buf[0..scheme_sep];

    const base_rest = base[auth_end..];
    const base_parts = splitQueryFragment(base_rest);
    const base_path = if (base_parts.path.len > 0) base_parts.path else "/";

    if (rel[0] == '?') {
        const norm_base = try normalizePathSegments(allocator, base_path);
        defer allocator.free(norm_base);
        return try std.fmt.allocPrint(allocator, "{s}://{s}{s}{s}", .{ scheme_lower, authority, norm_base, rel });
    }
    if (rel[0] == '#') {
        const base_no_frag = if (std.mem.indexOfScalar(u8, base, '#')) |h| base[0..h] else base;
        return try std.fmt.allocPrint(allocator, "{s}{s}", .{ base_no_frag, rel });
    }

    const resolved_path = try resolveRelativePath(allocator, rel, base_path);
    defer allocator.free(resolved_path);
    return try std.fmt.allocPrint(allocator, "{s}://{s}{s}", .{ scheme_lower, authority, resolved_path });
}

fn resolveRelativeAgainstFileBase(
    allocator: Allocator,
    rel: []const u8,
    base: []const u8,
) Allocator.Error!?[]u8 {
    const scheme_sep = std.mem.indexOf(u8, base, "://") orelse return null;
    const after_sep = scheme_sep + 3;
    var slash_idx: usize = after_sep;
    while (slash_idx < base.len and base[slash_idx] != '/' and base[slash_idx] != '?' and base[slash_idx] != '#') : (slash_idx += 1) {}
    const host = base[after_sep..slash_idx];
    if (host.len > 0 and !std.ascii.eqlIgnoreCase(host, "localhost")) return null;

    const base_rest = base[slash_idx..];
    const base_parts = splitQueryFragment(base_rest);
    const base_path = if (base_parts.path.len > 0) base_parts.path else "/";
    const resolved_path = try resolveRelativePath(allocator, rel, base_path);
    defer allocator.free(resolved_path);
    return try std.fmt.allocPrint(allocator, "file://{s}{s}", .{ host, resolved_path });
}

// ============================================================================
// Shared String / Token Utilities
// ============================================================================

fn splitTopLevel(allocator: Allocator, input: []const u8, separator: u8) Allocator.Error![][]const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    errdefer result.deinit(allocator);

    var start: usize = 0;
    var paren_depth: usize = 0;
    var bracket_depth: usize = 0;
    var brace_depth: usize = 0;
    var active_quote: ?u8 = null;
    var i: usize = 0;

    while (i < input.len) {
        const ch = input[i];
        if (active_quote) |q| {
            if (ch == '\\' and i + 1 < input.len) {
                i += 2;
                continue;
            }
            if (ch == q) active_quote = null;
            i += 1;
            continue;
        }
        if (ch == '"' or ch == '\'') {
            active_quote = ch;
            i += 1;
            continue;
        }
        if (ch == '(') {
            paren_depth += 1;
        } else if (ch == ')' and paren_depth > 0) {
            paren_depth -= 1;
        } else if (ch == '[') {
            bracket_depth += 1;
        } else if (ch == ']' and bracket_depth > 0) {
            bracket_depth -= 1;
        } else if (ch == '{') {
            brace_depth += 1;
        } else if (ch == '}' and brace_depth > 0) {
            brace_depth -= 1;
        } else if (ch == separator and paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
            try result.append(allocator, input[start..i]);
            start = i + 1;
        }
        i += 1;
    }
    try result.append(allocator, input[start..input.len]);
    return result.toOwnedSlice(allocator);
}

fn unquoteCssString(allocator: Allocator, raw: []const u8) Allocator.Error![]u8 {
    const trimmed = trimAscii(raw);
    if (trimmed.len < 2 or (trimmed[0] != '"' and trimmed[0] != '\'') or trimmed[0] != trimmed[trimmed.len - 1]) {
        return try allocator.dupe(u8, trimmed);
    }
    const inner = trimmed[1 .. trimmed.len - 1];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, inner.len);
    var i: usize = 0;
    while (i < inner.len) {
        if (inner[i] == '\\' and i + 1 < inner.len) {
            i += 1;
            try out.append(allocator, inner[i]);
        } else {
            try out.append(allocator, inner[i]);
        }
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

// ============================================================================
// MiniScanner
// ============================================================================

const MiniScanner = struct {
    src: []const u8,
    index: usize = 0,

    fn init(source: []const u8) MiniScanner {
        return .{ .src = source, .index = 0 };
    }

    fn isAtEnd(self: MiniScanner) bool {
        return self.index >= self.src.len;
    }

    fn peek(self: MiniScanner, offset: usize) ?u8 {
        const pos = self.index + offset;
        if (pos >= self.src.len) return null;
        return self.src[pos];
    }

    fn skipWhitespace(self: *MiniScanner) void {
        while (self.index < self.src.len and isAsciiWhitespace(self.src[self.index])) {
            self.index += 1;
        }
    }

    fn remaining(self: MiniScanner) []const u8 {
        if (self.index >= self.src.len) return "";
        return self.src[self.index..];
    }

    fn peekKeywordCaseInsensitive(self: MiniScanner, keyword: []const u8) bool {
        if (self.index + keyword.len > self.src.len) return false;
        for (keyword, 0..) |kc, k| {
            if (asciiLowerByte(self.src[self.index + k]) != asciiLowerByte(kc)) return false;
        }
        const after = self.index + keyword.len;
        if (after < self.src.len and isIdentChar(self.src[after])) return false;
        return true;
    }

    fn consumeKeywordCaseInsensitive(self: *MiniScanner, keyword: []const u8) bool {
        if (!self.peekKeywordCaseInsensitive(keyword)) return false;
        self.index += keyword.len;
        return true;
    }

    fn readQuotedString(self: *MiniScanner, allocator: Allocator) Allocator.Error!?[]u8 {
        const quote = self.peek(0) orelse return null;
        if (quote != '"' and quote != '\'') return null;
        self.index += 1;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        while (self.index < self.src.len) {
            const c = self.src[self.index];
            if (c == '\\' and self.index + 1 < self.src.len) {
                self.index += 1;
                try out.append(allocator, self.src[self.index]);
                self.index += 1;
                continue;
            }
            if (c == quote) {
                self.index += 1;
                return try out.toOwnedSlice(allocator);
            }
            try out.append(allocator, c);
            self.index += 1;
        }
        out.deinit(allocator);
        return null;
    }

    fn readParenthesizedContent(self: *MiniScanner) ?[]const u8 {
        if (self.peek(0) != '(') return null;
        self.index += 1;
        const start = self.index;
        var depth: usize = 1;
        var active_quote: ?u8 = null;

        while (self.index < self.src.len and depth > 0) {
            const c = self.src[self.index];
            if (active_quote) |q| {
                if (c == '\\' and self.index + 1 < self.src.len) {
                    self.index += 2;
                    continue;
                }
                if (c == q) active_quote = null;
                self.index += 1;
                continue;
            }
            if (c == '"' or c == '\'') {
                active_quote = c;
                self.index += 1;
                continue;
            }
            if (c == '(') {
                depth += 1;
            } else if (c == ')') {
                depth -= 1;
                if (depth == 0) {
                    const content = self.src[start..self.index];
                    self.index += 1;
                    return content;
                }
            }
            self.index += 1;
        }
        return null;
    }

    fn readUrlFunction(self: *MiniScanner, allocator: Allocator) Allocator.Error!?[]u8 {
        const saved = self.index;
        if (!self.consumeKeywordCaseInsensitive("url") or self.peek(0) != '(') {
            self.index = saved;
            return null;
        }
        const inner = self.readParenthesizedContent() orelse {
            self.index = saved;
            return null;
        };
        const trimmed = trimAscii(inner);
        if (trimmed.len == 0) {
            self.index = saved;
            return null;
        }
        if (trimmed[0] == '"' or trimmed[0] == '\'') {
            var inner_scan = MiniScanner.init(trimmed);
            const unquoted = (try inner_scan.readQuotedString(allocator)) orelse {
                self.index = saved;
                return null;
            };
            inner_scan.skipWhitespace();
            if (!inner_scan.isAtEnd()) {
                allocator.free(unquoted);
                self.index = saved;
                return null;
            }
            return unquoted;
        }
        for (trimmed) |ch| {
            if (isAsciiWhitespace(ch) or ch == '"' or ch == '\'' or ch == '(' or ch == ')') {
                self.index = saved;
                return null;
            }
        }
        return try allocator.dupe(u8, trimmed);
    }

    fn readStringOrUrlFunction(self: *MiniScanner, allocator: Allocator) Allocator.Error!?[]u8 {
        if (try self.readQuotedString(allocator)) |q| return q;
        return self.readUrlFunction(allocator);
    }
};

// ============================================================================
// Core Stylesheet & Rule Body Scanner
// ============================================================================

/// Splits a chain such as `.padding(12).background(.blue.opacity(0.5))` into one statement for
/// each modifier (§7.1). The chain `.blue.opacity(0.5)` inside of an argument stays as it is.
pub fn splitModifierChain(
    allocator: Allocator,
    text: []const u8,
    out: *std.ArrayList(RuleStatement),
) Allocator.Error!void {
    var cur = text;
    // Strip leading `.` when followed by an identifier (e.g., `.padding(12)`).
    if (cur.len >= 2 and cur[0] == '.' and isIdentStart(cur[1])) {
        cur = cur[1..];
    }

    var seg_start: usize = 0;
    var paren_depth: usize = 0;
    var bracket_depth: usize = 0;
    var brace_depth: usize = 0;
    var active_quote: ?u8 = null;
    var last_non_ws_was_rparen = false;
    var i: usize = 0;

    while (i < cur.len) {
        const c = cur[i];
        if (active_quote) |q| {
            if (c == '\\' and i + 1 < cur.len) {
                i += 2;
                continue;
            }
            if (c == q) active_quote = null;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            active_quote = c;
            last_non_ws_was_rparen = false;
            i += 1;
            continue;
        }
        if (c == '(') {
            paren_depth += 1;
            last_non_ws_was_rparen = false;
            i += 1;
            continue;
        }
        if (c == '[') {
            bracket_depth += 1;
            last_non_ws_was_rparen = false;
            i += 1;
            continue;
        }
        if (c == '{') {
            brace_depth += 1;
            last_non_ws_was_rparen = false;
            i += 1;
            continue;
        }
        if (c == ')') {
            if (paren_depth > 0) paren_depth -= 1;
            last_non_ws_was_rparen = (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0);
            i += 1;
            continue;
        }
        if (c == ']') {
            if (bracket_depth > 0) bracket_depth -= 1;
            last_non_ws_was_rparen = false;
            i += 1;
            continue;
        }
        if (c == '}') {
            if (brace_depth > 0) brace_depth -= 1;
            last_non_ws_was_rparen = false;
            i += 1;
            continue;
        }

        if (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
            if (isAsciiWhitespace(c)) {
                i += 1;
                continue;
            }
            if (c == '.' and last_non_ws_was_rparen and startsWithIdent(trimAscii(cur[i + 1 ..]))) {
                const piece = trimAscii(cur[seg_start..i]);
                if (piece.len > 0) {
                    try out.append(allocator, .{ .modifier = piece });
                }
                seg_start = i + 1;
                last_non_ws_was_rparen = false;
                i += 1;
                continue;
            }
            last_non_ws_was_rparen = false;
        }

        i += 1;
    }

    const tail = trimAscii(cur[seg_start..]);
    if (tail.len > 0) {
        try out.append(allocator, .{ .modifier = tail });
    }
}

fn startsWithIdent(text: []const u8) bool {
    return text.len > 0 and isIdentStart(text[0]);
}

const Scanner = struct {
    allocator: Allocator,
    src: []const u8,
    index: usize = 0,
    base_url: ?[]const u8,
    font_faces: std.ArrayList(types.FontFacePayload) = .empty,
    diagnostics: std.ArrayList(Diagnostic) = .empty,

    fn init(allocator: Allocator, source: []const u8, base_url: ?[]const u8) Scanner {
        return .{
            .allocator = allocator,
            .src = source,
            .index = 0,
            .base_url = base_url,
        };
    }

    fn isAtEnd(self: Scanner) bool {
        return self.index >= self.src.len;
    }

    fn peek(self: Scanner, offset: usize) ?u8 {
        const pos = self.index + offset;
        if (pos >= self.src.len) return null;
        return self.src[pos];
    }

    fn skipWhitespace(self: *Scanner) void {
        while (self.index < self.src.len and isAsciiWhitespace(self.src[self.index])) {
            self.index += 1;
        }
    }

    fn addWarning(self: *Scanner, msg: []const u8) Allocator.Error!void {
        try self.diagnostics.append(self.allocator, .{
            .severity = .warning,
            .message = msg,
        });
    }

    fn addWarningFmt(self: *Scanner, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        const msg = try std.fmt.allocPrint(self.allocator, fmt, args);
        try self.addWarning(msg);
    }

    fn parseStylesheetBody(
        self: *Scanner,
        stop_at_closing_brace: bool,
        allow_import: bool,
        depth: usize,
    ) Allocator.Error![]const StylesheetItem {
        var items: std.ArrayList(StylesheetItem) = .empty;
        var can_accept_import = allow_import;

        while (!self.isAtEnd()) {
            self.skipWhitespace();
            const ch = self.peek(0) orelse break;

            if (ch == '}') {
                if (stop_at_closing_brace) {
                    self.index += 1;
                    break;
                } else {
                    try self.addWarning("Unexpected '}' at stylesheet top level.");
                    self.index += 1;
                    continue;
                }
            }

            if (ch == ';') {
                self.index += 1;
                continue;
            }

            if (ch == '@') {
                if (try self.parseAtRule(null, &can_accept_import, depth)) |parsed| {
                    try items.append(self.allocator, parsed);
                }
                continue;
            }

            can_accept_import = false;
            if (try self.parseQualifiedRule(depth)) |rule_items| {
                try items.appendSlice(self.allocator, rule_items);
            }
        }

        return items.toOwnedSlice(self.allocator);
    }

    fn parseAtRule(
        self: *Scanner,
        parent_selectors: ?[]const ComplexSelector,
        can_accept_import: *bool,
        depth: usize,
    ) Allocator.Error!?StylesheetItem {
        if (self.peek(0) != '@') return null;
        self.index += 1;

        const name_start = self.index;
        while (self.index < self.src.len and isIdentChar(self.src[self.index])) {
            self.index += 1;
        }
        const at_name = try asciiLowerAlloc(self.allocator, self.src[name_start..self.index]);

        if (std.mem.eql(u8, at_name, "charset")) {
            self.skipUntilStatementEnd();
            return null;
        }

        if (std.mem.eql(u8, at_name, "import")) {
            const prelude = self.readBalancedUntil(true, true);
            const ended_with_brace = (self.peek(0) == '{');
            if (ended_with_brace) {
                self.skipBalancedBlock();
                try self.addWarning("@import rule cannot contain a block; skipping.");
                return null;
            }
            if (self.peek(0) == ';') self.index += 1;
            if (parent_selectors != null) {
                try self.addWarning("@import is not allowed inside a style rule; ignoring.");
                return null;
            }
            if (!can_accept_import.*) {
                try self.addWarning("@import must precede all rules except @charset and empty @layer statements; ignoring.");
                return null;
            }
            return try self.parseImportPrelude(prelude);
        }

        if (std.mem.eql(u8, at_name, "layer")) {
            const prelude = self.readBalancedUntil(true, true);
            const trimmed_prelude = trimAscii(prelude);

            if (self.peek(0) == ';') {
                self.index += 1;
                if (trimmed_prelude.len == 0) {
                    try self.addWarning("Empty @layer statement missing layer name.");
                    return null;
                }
                const names = try self.parseLayerNameList(trimmed_prelude);
                if (names.len == 0) {
                    try self.addWarningFmt("Invalid layer name list in '@layer {s};'.", .{trimmed_prelude});
                    return null;
                }
                return .{ .layer_statement = names };
            }

            if (self.peek(0) == '{') {
                can_accept_import.* = false;
                if (depth >= MAX_NESTING_DEPTH) {
                    try self.addWarningFmt("Maximum VSS nesting depth ({d}) exceeded in @layer.", .{MAX_NESTING_DEPTH});
                    self.skipBalancedBlock();
                    return null;
                }
                const target: LayerTarget = if (trimmed_prelude.len == 0)
                    .anonymous
                else if (try self.parseSingleLayerName(trimmed_prelude)) |path|
                    .{ .named = path }
                else {
                    try self.addWarningFmt("Invalid @layer block name '{s}'.", .{trimmed_prelude});
                    self.skipBalancedBlock();
                    return null;
                };
                self.index += 1; // consume '{'
                const body_items = if (parent_selectors) |ps|
                    try self.parseRuleBody(ps, depth + 1)
                else
                    try self.parseStylesheetBody(true, false, depth + 1);
                return .{ .layer_block = .{ .target = target, .items = body_items } };
            }

            try self.addWarning("Unterminated @layer rule.");
            return null;
        }

        if (std.mem.eql(u8, at_name, "media")) {
            can_accept_import.* = false;
            const prelude = self.readBalancedUntil(true, true);
            if (self.peek(0) != '{') {
                if (self.peek(0) == ';') self.index += 1;
                try self.addWarning("@media rule missing block.");
                return null;
            }
            if (depth >= MAX_NESTING_DEPTH) {
                try self.addWarningFmt("Maximum VSS nesting depth ({d}) exceeded in @media.", .{MAX_NESTING_DEPTH});
                self.skipBalancedBlock();
                return null;
            }
            const query_list = try MediaQueryParser.parseList(self.allocator, prelude);
            self.index += 1; // consume '{'
            const body_items = if (parent_selectors) |ps|
                try self.parseRuleBody(ps, depth + 1)
            else
                try self.parseStylesheetBody(true, false, depth + 1);
            return .{ .media_block = .{ .query = query_list, .items = body_items } };
        }

        if (std.mem.eql(u8, at_name, "supports")) {
            can_accept_import.* = false;
            const prelude = self.readBalancedUntil(true, true);
            if (self.peek(0) != '{') {
                if (self.peek(0) == ';') self.index += 1;
                try self.addWarning("@supports rule missing block.");
                return null;
            }
            if (depth >= MAX_NESTING_DEPTH) {
                try self.addWarningFmt("Maximum VSS nesting depth ({d}) exceeded in @supports.", .{MAX_NESTING_DEPTH});
                self.skipBalancedBlock();
                return null;
            }
            const cond = try SupportsParser.parse(self.allocator, prelude, false, 0);
            self.index += 1; // consume '{'
            const body_items = if (parent_selectors) |ps|
                try self.parseRuleBody(ps, depth + 1)
            else
                try self.parseStylesheetBody(true, false, depth + 1);
            return .{ .supports_block = .{ .condition = cond, .items = body_items } };
        }

        if (std.mem.eql(u8, at_name, "font-face")) {
            can_accept_import.* = false;
            _ = self.readBalancedUntil(true, true);
            if (self.peek(0) != '{') {
                if (self.peek(0) == ';') self.index += 1;
                try self.addWarning("@font-face rule missing block.");
                return null;
            }
            const block_content = self.readBalancedBlockContent();
            if (try self.parseFontFaceBlock(block_content)) |payload| {
                try self.font_faces.append(self.allocator, payload);
                return .{ .font_face = payload };
            }
            return null;
        }

        // Unknown @at-rule (§13.4): skip cleanly to matching `;` or `{ ... }`.
        can_accept_import.* = false;
        _ = self.readBalancedUntil(true, true);
        if (self.peek(0) == '{') {
            self.skipBalancedBlock();
        } else if (self.peek(0) == ';') {
            self.index += 1;
        }
        return null;
    }

    fn parseQualifiedRule(self: *Scanner, depth: usize) Allocator.Error!?[]const StylesheetItem {
        const prelude = self.readSelectorPrelude();
        if (self.peek(0) != '{') {
            if (self.peek(0) == ';') self.index += 1;
            const trimmed = trimAscii(prelude);
            if (trimmed.len > 0) {
                try self.addWarningFmt("Expected '{{' after selector prelude '{s}'.", .{trimmed});
            }
            return null;
        }

        if (depth >= MAX_NESTING_DEPTH) {
            try self.addWarningFmt("Maximum VSS nesting depth ({d}) exceeded.", .{MAX_NESTING_DEPTH});
            self.skipBalancedBlock();
            return null;
        }

        var sel_parser = SelectorParser.init(self.allocator, prelude, false, true, 0);
        const selectors = (try sel_parser.parseComplexSelectorList(false)) orelse {
            const trimmed = trimAscii(prelude);
            try self.addWarningFmt("Invalid selector list '{s}'; skipping rule block.", .{trimmed});
            self.skipBalancedBlock();
            return null;
        };
        if (selectors.len == 0) {
            const trimmed = trimAscii(prelude);
            try self.addWarningFmt("Invalid selector list '{s}'; skipping rule block.", .{trimmed});
            self.skipBalancedBlock();
            return null;
        }

        self.index += 1; // consume '{'
        return try self.parseRuleBody(selectors, depth + 1);
    }

    fn readSelectorPrelude(self: *Scanner) []const u8 {
        const start = self.index;
        var paren_depth: usize = 0;
        var bracket_depth: usize = 0;
        var active_quote: ?u8 = null;

        while (self.index < self.src.len) {
            const c = self.src[self.index];
            if (active_quote) |q| {
                if (c == '\\' and self.index + 1 < self.src.len) {
                    self.index += 2;
                    continue;
                }
                if (c == q) active_quote = null;
                self.index += 1;
                continue;
            }
            if (c == '"' or c == '\'') {
                active_quote = c;
                self.index += 1;
                continue;
            }
            if (c == '{') break;
            if (c == '(') {
                paren_depth += 1;
                self.index += 1;
                continue;
            }
            if (c == '[') {
                bracket_depth += 1;
                self.index += 1;
                continue;
            }
            if (c == ')') {
                if (paren_depth > 0) paren_depth -= 1;
                self.index += 1;
                continue;
            }
            if (c == ']') {
                if (bracket_depth > 0) bracket_depth -= 1;
                self.index += 1;
                continue;
            }
            if (paren_depth == 0 and bracket_depth == 0 and (c == ';' or c == '}')) {
                break;
            }
            self.index += 1;
        }

        return self.src[start..self.index];
    }

    fn flushRulePending(
        allocator: Allocator,
        emitted: *std.ArrayList(StylesheetItem),
        parent_selectors: []const ComplexSelector,
        pending_custom: *std.ArrayList(CustomPropertyDeclaration),
        pending_stmts: *std.ArrayList(RuleStatement),
    ) Allocator.Error!void {
        if (pending_custom.items.len == 0 and pending_stmts.items.len == 0) return;
        const cps = try pending_custom.toOwnedSlice(allocator);
        const stmts = try pending_stmts.toOwnedSlice(allocator);
        try emitted.append(allocator, .{
            .style_rule = .{
                .selectors = parent_selectors,
                .custom_properties = cps,
                .statements = stmts,
            },
        });
    }

    fn parseRuleBody(
        self: *Scanner,
        parent_selectors: []const ComplexSelector,
        depth: usize,
    ) Allocator.Error![]const StylesheetItem {
        var emitted: std.ArrayList(StylesheetItem) = .empty;
        var pending_custom: std.ArrayList(CustomPropertyDeclaration) = .empty;
        var pending_stmts: std.ArrayList(RuleStatement) = .empty;
        var dummy_allow_import = false;

        while (!self.isAtEnd()) {
            self.skipWhitespace();
            const ch = self.peek(0) orelse break;

            if (ch == '}') {
                self.index += 1;
                break;
            }
            if (ch == ';') {
                self.index += 1;
                continue;
            }

            // 1. Nested at-rule (`@media`, `@supports`, `@layer`, or unknown skipped).
            if (ch == '@') {
                try flushRulePending(self.allocator, &emitted, parent_selectors, &pending_custom, &pending_stmts);
                if (try self.parseAtRule(parent_selectors, &dummy_allow_import, depth)) |nested_at| {
                    try emitted.append(self.allocator, nested_at);
                }
                continue;
            }

            // 2. Custom property declaration (`--<ident> : <balanced-value>`).
            if (self.tryParseCustomPropertyDeclaration()) |cp| {
                try pending_custom.append(self.allocator, cp);
                continue;
            }

            // 3. Reset directive (`reset;` or `reset}`).
            if (self.tryParseResetDirective()) {
                try pending_stmts.append(self.allocator, .reset);
                continue;
            }

            // 4. Scan forward to top-level `;`, `{`, or `}` (§6.1 brace disambiguation).
            const scan_res = self.scanRuleBodyItem();
            const trimmed = trimAscii(scan_res.text);

            switch (scan_res.terminator) {
                .open_brace => {
                    try flushRulePending(self.allocator, &emitted, parent_selectors, &pending_custom, &pending_stmts);
                    if (depth >= MAX_NESTING_DEPTH) {
                        try self.addWarningFmt("Maximum VSS nesting depth ({d}) exceeded.", .{MAX_NESTING_DEPTH});
                        self.skipBalancedBlock();
                        continue;
                    }
                    const desugared = (try self.parseAndDesugarNestedSelectors(trimmed, parent_selectors)) orelse {
                        try self.addWarningFmt("Invalid nested selector '{s}'; skipping block.", .{trimmed});
                        self.skipBalancedBlock();
                        continue;
                    };
                    self.index += 1; // consume '{'
                    const nested_items = try self.parseRuleBody(desugared, depth + 1);
                    try emitted.appendSlice(self.allocator, nested_items);
                },
                .semicolon => {
                    self.index += 1; // consume ';'
                    if (trimmed.len > 0) {
                        if (scan_res.is_balanced) {
                            try splitModifierChain(self.allocator, trimmed, &pending_stmts);
                        } else {
                            try self.addWarningFmt("Unbalanced tokens in modifier statement '{s}'; skipping.", .{trimmed});
                        }
                    }
                },
                .close_brace, .eof => {
                    if (trimmed.len > 0) {
                        if (scan_res.is_balanced) {
                            try splitModifierChain(self.allocator, trimmed, &pending_stmts);
                        } else {
                            try self.addWarningFmt("Unbalanced tokens in modifier statement '{s}'; skipping.", .{trimmed});
                        }
                    }
                    if (scan_res.terminator == .close_brace) {
                        self.index += 1; // consume '}'
                    }
                    try flushRulePending(self.allocator, &emitted, parent_selectors, &pending_custom, &pending_stmts);
                    return emitted.toOwnedSlice(self.allocator);
                },
            }
        }

        try flushRulePending(self.allocator, &emitted, parent_selectors, &pending_custom, &pending_stmts);
        return emitted.toOwnedSlice(self.allocator);
    }

    const InlineDeclOutput = struct {
        custom_properties: []const CustomPropertyDeclaration,
        statements: []const RuleStatement,
        diagnostics: []const Diagnostic,
    };

    fn parseInlineDeclarations(self: *Scanner) Allocator.Error!InlineDeclOutput {
        var custom_props: std.ArrayList(CustomPropertyDeclaration) = .empty;
        var stmts: std.ArrayList(RuleStatement) = .empty;

        while (!self.isAtEnd()) {
            self.skipWhitespace();
            const ch = self.peek(0) orelse break;

            if (ch == ';') {
                self.index += 1;
                continue;
            }

            if (self.tryParseCustomPropertyDeclaration()) |cp| {
                try custom_props.append(self.allocator, cp);
                continue;
            }

            if (self.tryParseResetDirective()) {
                try stmts.append(self.allocator, .reset);
                continue;
            }

            // Scan balanced statement up to top-level `;` or EOF.
            const start = self.index;
            var paren_depth: usize = 0;
            var bracket_depth: usize = 0;
            var brace_depth: usize = 0;
            var active_quote: ?u8 = null;
            var balanced = true;

            while (self.index < self.src.len) {
                const c = self.src[self.index];
                if (active_quote) |q| {
                    if (c == '\\' and self.index + 1 < self.src.len) {
                        self.index += 2;
                        continue;
                    }
                    if (c == q) active_quote = null;
                    self.index += 1;
                    continue;
                }
                if (c == '"' or c == '\'') {
                    active_quote = c;
                    self.index += 1;
                    continue;
                }
                if (c == '(') {
                    paren_depth += 1;
                    self.index += 1;
                    continue;
                }
                if (c == '[') {
                    bracket_depth += 1;
                    self.index += 1;
                    continue;
                }
                if (c == '{') {
                    brace_depth += 1;
                    self.index += 1;
                    continue;
                }
                if (c == ')') {
                    if (paren_depth == 0) balanced = false else paren_depth -= 1;
                    self.index += 1;
                    continue;
                }
                if (c == ']') {
                    if (bracket_depth == 0) balanced = false else bracket_depth -= 1;
                    self.index += 1;
                    continue;
                }
                if (c == '}') {
                    if (brace_depth == 0) balanced = false else brace_depth -= 1;
                    self.index += 1;
                    continue;
                }
                if (c == ';' and paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
                    break;
                }
                self.index += 1;
            }

            if (paren_depth != 0 or bracket_depth != 0 or brace_depth != 0 or active_quote != null) {
                balanced = false;
            }

            const text = trimAscii(self.src[start..self.index]);
            if (self.peek(0) == ';') self.index += 1;

            if (text.len > 0) {
                if (balanced) {
                    try splitModifierChain(self.allocator, text, &stmts);
                } else {
                    try self.addWarningFmt("Unbalanced tokens in inline style statement '{s}'; skipping.", .{text});
                }
            }
        }

        return .{
            .custom_properties = try custom_props.toOwnedSlice(self.allocator),
            .statements = try stmts.toOwnedSlice(self.allocator),
            .diagnostics = try self.diagnostics.toOwnedSlice(self.allocator),
        };
    }

    const RuleBodyTerminator = enum {
        semicolon,
        open_brace,
        close_brace,
        eof,
    };

    const RuleBodyScanResult = struct {
        text: []const u8,
        terminator: RuleBodyTerminator,
        is_balanced: bool,
    };

    fn scanRuleBodyItem(self: *Scanner) RuleBodyScanResult {
        const start = self.index;
        var paren_depth: usize = 0;
        var bracket_depth: usize = 0;
        var inner_brace_depth: usize = 0;
        var active_quote: ?u8 = null;
        var balanced = true;

        while (self.index < self.src.len) {
            const c = self.src[self.index];
            if (active_quote) |q| {
                if (c == '\\' and self.index + 1 < self.src.len) {
                    self.index += 2;
                    continue;
                }
                if (c == q) active_quote = null;
                self.index += 1;
                continue;
            }
            if (c == '"' or c == '\'') {
                active_quote = c;
                self.index += 1;
                continue;
            }
            if (c == '(') {
                paren_depth += 1;
                self.index += 1;
                continue;
            }
            if (c == '[') {
                bracket_depth += 1;
                self.index += 1;
                continue;
            }
            if (c == ')') {
                if (paren_depth == 0) balanced = false else paren_depth -= 1;
                self.index += 1;
                continue;
            }
            if (c == ']') {
                if (bracket_depth == 0) balanced = false else bracket_depth -= 1;
                self.index += 1;
                continue;
            }

            if (paren_depth == 0 and bracket_depth == 0 and inner_brace_depth == 0) {
                if (c == '{') {
                    return .{ .text = self.src[start..self.index], .terminator = .open_brace, .is_balanced = balanced };
                }
                if (c == ';') {
                    return .{ .text = self.src[start..self.index], .terminator = .semicolon, .is_balanced = balanced };
                }
                if (c == '}') {
                    return .{ .text = self.src[start..self.index], .terminator = .close_brace, .is_balanced = balanced };
                }
            } else {
                // Inside `(...)` or `[...]`, `{ ... }` is balanced as part of the statement (§6.1).
                if (c == '{') {
                    inner_brace_depth += 1;
                    self.index += 1;
                    continue;
                }
                if (c == '}') {
                    if (inner_brace_depth > 0) {
                        inner_brace_depth -= 1;
                        self.index += 1;
                        continue;
                    } else {
                        return .{
                            .text = self.src[start..self.index],
                            .terminator = .close_brace,
                            .is_balanced = false,
                        };
                    }
                }
            }

            self.index += 1;
        }

        if (paren_depth != 0 or bracket_depth != 0 or inner_brace_depth != 0 or active_quote != null) {
            balanced = false;
        }
        return .{ .text = self.src[start..self.index], .terminator = .eof, .is_balanced = balanced };
    }

    fn tryParseCustomPropertyDeclaration(self: *Scanner) ?CustomPropertyDeclaration {
        if (self.index + 2 >= self.src.len) return null;
        if (self.src[self.index] != '-' or self.src[self.index + 1] != '-') return null;
        var j = self.index + 2;
        while (j < self.src.len and isIdentChar(self.src[j])) : (j += 1) {}
        if (j <= self.index + 2) return null;
        const prop_name = self.src[self.index..j];
        while (j < self.src.len and isAsciiWhitespace(self.src[j])) : (j += 1) {}
        if (j >= self.src.len or self.src[j] != ':') return null;

        // Committed to custom property declaration!
        self.index = j + 1;
        const val_start = self.index;
        var paren_depth: usize = 0;
        var bracket_depth: usize = 0;
        var brace_depth: usize = 0;
        var active_quote: ?u8 = null;

        while (self.index < self.src.len) {
            const c = self.src[self.index];
            if (active_quote) |q| {
                if (c == '\\' and self.index + 1 < self.src.len) {
                    self.index += 2;
                    continue;
                }
                if (c == q) active_quote = null;
                self.index += 1;
                continue;
            }
            if (c == '"' or c == '\'') {
                active_quote = c;
                self.index += 1;
                continue;
            }
            if (c == '(') {
                paren_depth += 1;
                self.index += 1;
                continue;
            }
            if (c == '[') {
                bracket_depth += 1;
                self.index += 1;
                continue;
            }
            if (c == '{') {
                brace_depth += 1;
                self.index += 1;
                continue;
            }
            if (c == ')') {
                if (paren_depth > 0) paren_depth -= 1;
                self.index += 1;
                continue;
            }
            if (c == ']') {
                if (bracket_depth > 0) bracket_depth -= 1;
                self.index += 1;
                continue;
            }
            if (c == '}') {
                if (brace_depth > 0) {
                    brace_depth -= 1;
                    self.index += 1;
                    continue;
                } else if (paren_depth == 0 and bracket_depth == 0) {
                    break;
                }
            }
            if (c == ';' and paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
                break;
            }
            self.index += 1;
        }

        const raw_val = trimAscii(self.src[val_start..self.index]);
        if (self.peek(0) == ';') self.index += 1;
        return .{ .name = prop_name, .value = raw_val };
    }

    fn tryParseResetDirective(self: *Scanner) bool {
        const kw = "reset";
        if (self.index + kw.len > self.src.len) return false;
        if (!std.mem.eql(u8, self.src[self.index .. self.index + kw.len], kw)) return false;
        var j = self.index + kw.len;
        while (j < self.src.len and isAsciiWhitespace(self.src[j])) : (j += 1) {}
        if (j == self.src.len or self.src[j] == ';' or self.src[j] == '}') {
            self.index = j;
            if (self.peek(0) == ';') self.index += 1;
            return true;
        }
        return false;
    }

    fn readBalancedUntil(self: *Scanner, stop_on_semicolon: bool, stop_on_open_brace: bool) []const u8 {
        const start = self.index;
        var paren_depth: usize = 0;
        var bracket_depth: usize = 0;
        var active_quote: ?u8 = null;

        while (self.index < self.src.len) {
            const c = self.src[self.index];
            if (active_quote) |q| {
                if (c == '\\' and self.index + 1 < self.src.len) {
                    self.index += 2;
                    continue;
                }
                if (c == q) active_quote = null;
                self.index += 1;
                continue;
            }
            if (c == '"' or c == '\'') {
                active_quote = c;
                self.index += 1;
                continue;
            }
            if (c == '(') {
                paren_depth += 1;
                self.index += 1;
                continue;
            }
            if (c == '[') {
                bracket_depth += 1;
                self.index += 1;
                continue;
            }
            if (c == ')') {
                if (paren_depth > 0) paren_depth -= 1;
                self.index += 1;
                continue;
            }
            if (c == ']') {
                if (bracket_depth > 0) bracket_depth -= 1;
                self.index += 1;
                continue;
            }
            if (paren_depth == 0 and bracket_depth == 0) {
                if (stop_on_semicolon and c == ';') break;
                if (stop_on_open_brace and c == '{') break;
                if (c == '}') break;
            }
            self.index += 1;
        }
        return self.src[start..self.index];
    }

    fn skipUntilStatementEnd(self: *Scanner) void {
        _ = self.readBalancedUntil(true, true);
        if (self.peek(0) == '{') {
            self.skipBalancedBlock();
        } else if (self.peek(0) == ';') {
            self.index += 1;
        }
    }

    fn skipBalancedBlock(self: *Scanner) void {
        if (self.peek(0) != '{') return;
        self.index += 1;
        var brace_depth: usize = 1;
        var active_quote: ?u8 = null;

        while (self.index < self.src.len and brace_depth > 0) {
            const c = self.src[self.index];
            if (active_quote) |q| {
                if (c == '\\' and self.index + 1 < self.src.len) {
                    self.index += 2;
                    continue;
                }
                if (c == q) active_quote = null;
                self.index += 1;
                continue;
            }
            if (c == '"' or c == '\'') {
                active_quote = c;
                self.index += 1;
                continue;
            }
            if (c == '{') {
                brace_depth += 1;
            } else if (c == '}') {
                brace_depth -= 1;
            }
            self.index += 1;
        }
    }

    fn readBalancedBlockContent(self: *Scanner) []const u8 {
        if (self.peek(0) != '{') return "";
        self.index += 1;
        const start = self.index;
        var brace_depth: usize = 1;
        var active_quote: ?u8 = null;

        while (self.index < self.src.len and brace_depth > 0) {
            const c = self.src[self.index];
            if (active_quote) |q| {
                if (c == '\\' and self.index + 1 < self.src.len) {
                    self.index += 2;
                    continue;
                }
                if (c == q) active_quote = null;
                self.index += 1;
                continue;
            }
            if (c == '"' or c == '\'') {
                active_quote = c;
                self.index += 1;
                continue;
            }
            if (c == '{') {
                brace_depth += 1;
            } else if (c == '}') {
                brace_depth -= 1;
                if (brace_depth == 0) {
                    const content = self.src[start..self.index];
                    self.index += 1;
                    return content;
                }
            }
            self.index += 1;
        }
        return self.src[start..self.index];
    }

    // ---- @import Parsing (§9.5) ----

    fn parseImportPrelude(self: *Scanner, raw_prelude: []const u8) Allocator.Error!?StylesheetItem {
        var p = MiniScanner.init(raw_prelude);
        p.skipWhitespace();

        const raw_url = (try p.readStringOrUrlFunction(self.allocator)) orelse {
            try self.addWarningFmt("Invalid @import URL in '{s}'.", .{trimAscii(raw_prelude)});
            return null;
        };

        const resolved_url = (try resolveAndSanitizeUrlEx(self.allocator, raw_url, self.base_url, false)) orelse {
            try self.addWarningFmt("Rejected unsafe or invalid @import URL '{s}'.", .{raw_url});
            return null;
        };

        var layer_target: ?LayerTarget = null;
        var supports_cond: ?SupportsCondition = null;
        var media_query: ?MediaQueryList = null;

        p.skipWhitespace();
        if (p.consumeKeywordCaseInsensitive("layer")) {
            if (p.peek(0) == '(') {
                const inner = p.readParenthesizedContent() orelse {
                    try self.addWarning("Malformed layer(...) clause in @import.");
                    return null;
                };
                const trimmed_layer = trimAscii(inner);
                const path = (try self.parseSingleLayerName(trimmed_layer)) orelse {
                    try self.addWarningFmt("Invalid layer name '{s}' in @import.", .{trimmed_layer});
                    return null;
                };
                layer_target = .{ .named = path };
            } else if (p.isAtEnd() or isAsciiWhitespace(p.peek(0) orelse ' ')) {
                layer_target = .anonymous;
            } else {
                try self.addWarning("Invalid layer clause in @import.");
                return null;
            }
        }

        p.skipWhitespace();
        if (p.consumeKeywordCaseInsensitive("supports")) {
            if (p.peek(0) != '(') {
                try self.addWarning("Malformed supports(...) clause in @import.");
                return null;
            }
            const inner = p.readParenthesizedContent() orelse {
                try self.addWarning("Malformed supports(...) clause in @import.");
                return null;
            };
            supports_cond = try SupportsParser.parse(self.allocator, inner, true, 0);
        }

        p.skipWhitespace();
        const rem = trimAscii(p.remaining());
        if (rem.len > 0) {
            media_query = try MediaQueryParser.parseList(self.allocator, rem);
        }

        return .{
            .import_rule = .{
                .raw_url = raw_url,
                .resolved_url = resolved_url,
                .layer = layer_target,
                .supports_condition = supports_cond,
                .media_query = media_query,
            },
        };
    }

    // ---- @layer Name Parsing (§9.1) ----

    fn parseLayerNameList(self: *Scanner, raw: []const u8) Allocator.Error![]const []const []const u8 {
        var result: std.ArrayList([]const []const u8) = .empty;
        var it = std.mem.splitScalar(u8, raw, ',');
        while (it.next()) |part| {
            const trimmed = trimAscii(part);
            const path = (try self.parseSingleLayerName(trimmed)) orelse return &.{};
            try result.append(self.allocator, path);
        }
        return result.toOwnedSlice(self.allocator);
    }

    fn parseSingleLayerName(self: *Scanner, raw: []const u8) Allocator.Error!?[]const []const u8 {
        if (raw.len == 0) return null;
        var result: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, raw, '.');
        while (it.next()) |part| {
            if (part.len == 0) return null;
            for (part, 0..) |ch, idx| {
                if (idx == 0) {
                    if (!isIdentStart(ch) and ch != '-') return null;
                } else {
                    if (!isIdentChar(ch)) return null;
                }
            }
            try result.append(self.allocator, part);
        }
        if (result.items.len == 0) return null;
        return try result.toOwnedSlice(self.allocator);
    }

    // ---- @font-face Parsing (§9.4) ----

    fn parseFontFaceBlock(self: *Scanner, content: []const u8) Allocator.Error!?types.FontFacePayload {
        const decls = try splitTopLevel(self.allocator, content, ';');
        var descriptors: std.StringHashMapUnmanaged([]const u8) = .empty;

        for (decls) |raw_decl| {
            const trimmed = trimAscii(raw_decl);
            if (trimmed.len == 0) continue;
            const colon_idx = std.mem.indexOfScalar(u8, trimmed, ':') orelse continue;
            const name = try asciiLowerAlloc(self.allocator, trimAscii(trimmed[0..colon_idx]));
            const value = trimAscii(trimmed[colon_idx + 1 ..]);
            if (name.len > 0 and value.len > 0) {
                try descriptors.put(self.allocator, name, value);
            }
        }

        const raw_family = descriptors.get("font-family") orelse {
            try self.addWarning("@font-face missing required 'font-family' descriptor.");
            return null;
        };
        const unquoted_family = try unquoteCssString(self.allocator, raw_family);
        const family = trimAscii(unquoted_family);
        if (family.len == 0) {
            try self.addWarning("@font-face has empty 'font-family' descriptor.");
            return null;
        }

        const raw_src = descriptors.get("src") orelse {
            try self.addWarningFmt("@font-face '{s}' missing required 'src' descriptor.", .{family});
            return null;
        };

        const chosen = (try self.selectBestFontSource(raw_src)) orelse {
            try self.addWarningFmt("@font-face '{s}' had no valid or safe 'src' URL.", .{family});
            return null;
        };

        const weight = parseFontWeight(descriptors.get("font-weight")) orelse 400;
        const style = parseFontStyle(descriptors.get("font-style")) orelse .normal;
        const display = parseFontDisplay(descriptors.get("font-display")) orelse .swap;

        return types.FontFacePayload{
            .node_id = 0,
            .family = family,
            .weight = weight,
            .style = style,
            .display = display,
            .src_url = chosen.url,
            .font_bytes = null,
        };
    }

    const ParsedFontSource = struct {
        url: []const u8,
        file_extension: ?[]const u8,
        is_native_sfnt: bool,
    };

    fn selectBestFontSource(self: *Scanner, raw_src: []const u8) Allocator.Error!?ParsedFontSource {
        const entries = try splitTopLevel(self.allocator, raw_src, ',');
        var best_native: ?ParsedFontSource = null;
        var best_fallback: ?ParsedFontSource = null;

        for (entries) |entry| {
            var mini = MiniScanner.init(entry);
            mini.skipWhitespace();
            const raw_url = (try mini.readUrlFunction(self.allocator)) orelse continue;

            const resolved = (try resolveAndSanitizeUrlEx(self.allocator, raw_url, self.base_url, true)) orelse {
                try self.addWarningFmt("Rejected unsafe @font-face src URL '{s}'.", .{raw_url});
                continue;
            };

            var format_hint: ?[]const u8 = null;
            mini.skipWhitespace();
            if (mini.consumeKeywordCaseInsensitive("format") and mini.peek(0) == '(') {
                if (mini.readParenthesizedContent()) |inner| {
                    const unq = try unquoteCssString(self.allocator, inner);
                    format_hint = try asciiLowerAlloc(self.allocator, trimAscii(unq));
                }
            }

            const url_ext = extractPathExtension(resolved);
            var ext: ?[]const u8 = null;
            if (url_ext.len > 0) {
                ext = try asciiLowerAlloc(self.allocator, url_ext);
            } else if (format_hint) |fh| {
                if (std.mem.eql(u8, fh, "truetype") or std.mem.eql(u8, fh, "truetype-variations")) {
                    ext = "ttf";
                } else if (std.mem.eql(u8, fh, "opentype") or std.mem.eql(u8, fh, "opentype-variations")) {
                    ext = "otf";
                } else if (std.mem.eql(u8, fh, "collection")) {
                    ext = "ttc";
                } else if (std.mem.eql(u8, fh, "woff2")) {
                    ext = "woff2";
                } else if (std.mem.eql(u8, fh, "woff")) {
                    ext = "woff";
                }
            }

            const is_native: bool = blk: {
                if (format_hint) |fh| {
                    if (std.mem.eql(u8, fh, "truetype") or
                        std.mem.eql(u8, fh, "opentype") or
                        std.mem.eql(u8, fh, "collection") or
                        std.mem.eql(u8, fh, "truetype-variations") or
                        std.mem.eql(u8, fh, "opentype-variations"))
                    {
                        break :blk true;
                    }
                    if (std.mem.eql(u8, fh, "woff2") or std.mem.eql(u8, fh, "woff")) {
                        break :blk false;
                    }
                }
                if (ext) |e| {
                    break :blk std.mem.eql(u8, e, "ttf") or std.mem.eql(u8, e, "otf") or std.mem.eql(u8, e, "ttc");
                }
                break :blk false;
            };

            const candidate = ParsedFontSource{
                .url = resolved,
                .file_extension = ext,
                .is_native_sfnt = is_native,
            };
            if (is_native) {
                if (best_native == null) best_native = candidate;
            } else if (best_fallback == null) {
                best_fallback = candidate;
            }
        }

        return best_native orelse best_fallback;
    }

    fn extractPathExtension(url: []const u8) []const u8 {
        if (std.mem.startsWith(u8, url, "data:")) return "";
        const no_qf = stripQueryAndFragment(url);
        const last_slash = std.mem.lastIndexOfScalar(u8, no_qf, '/');
        const filename = if (last_slash) |s| no_qf[s + 1 ..] else no_qf;
        const last_dot = std.mem.lastIndexOfScalar(u8, filename, '.') orelse return "";
        if (last_dot == 0 or last_dot + 1 >= filename.len) return "";
        return filename[last_dot + 1 ..];
    }

    fn parseSingleFontWeight(raw: []const u8) ?u16 {
        const trimmed = trimAscii(raw);
        if (trimmed.len == 0) return null;

        // Check numeric integer weight (100..900 snapped to nearest 100).
        var all_digits = true;
        for (trimmed) |c| {
            if (c < '0' or c > '9') {
                all_digits = false;
                break;
            }
        }
        if (all_digits) {
            const parsed = std.fmt.parseInt(i64, trimmed, 10) catch return null;
            const clamped: i64 = @min(@max(parsed, 100), 900);
            const snapped: i64 = @divTrunc(clamped + 50, 100) * 100;
            return @intCast(@min(@max(snapped, 100), 900));
        }

        if (std.ascii.eqlIgnoreCase(trimmed, "ultralight") or
            std.ascii.eqlIgnoreCase(trimmed, "ultra-light") or
            std.ascii.eqlIgnoreCase(trimmed, "extralight") or
            std.ascii.eqlIgnoreCase(trimmed, "extra-light")) return 100;
        if (std.ascii.eqlIgnoreCase(trimmed, "thin")) return 200;
        if (std.ascii.eqlIgnoreCase(trimmed, "light")) return 300;
        if (std.ascii.eqlIgnoreCase(trimmed, "normal") or
            std.ascii.eqlIgnoreCase(trimmed, "regular") or
            std.ascii.eqlIgnoreCase(trimmed, "book")) return 400;
        if (std.ascii.eqlIgnoreCase(trimmed, "medium")) return 500;
        if (std.ascii.eqlIgnoreCase(trimmed, "semibold") or
            std.ascii.eqlIgnoreCase(trimmed, "semi-bold") or
            std.ascii.eqlIgnoreCase(trimmed, "demibold") or
            std.ascii.eqlIgnoreCase(trimmed, "demi-bold")) return 600;
        if (std.ascii.eqlIgnoreCase(trimmed, "bold")) return 700;
        if (std.ascii.eqlIgnoreCase(trimmed, "heavy") or
            std.ascii.eqlIgnoreCase(trimmed, "extrabold") or
            std.ascii.eqlIgnoreCase(trimmed, "extra-bold")) return 800;
        if (std.ascii.eqlIgnoreCase(trimmed, "black") or
            std.ascii.eqlIgnoreCase(trimmed, "ultrabold") or
            std.ascii.eqlIgnoreCase(trimmed, "ultra-bold")) return 900;
        return null;
    }

    fn parseFontWeight(raw_opt: ?[]const u8) ?u16 {
        const raw = raw_opt orelse return null;
        var tokens: [3][]const u8 = undefined;
        var count: usize = 0;
        var it = std.mem.tokenizeAny(u8, raw, " \t\n\r\x0C");
        while (it.next()) |tok| {
            if (count >= 3) return null;
            tokens[count] = tok;
            count += 1;
        }
        if (count == 1) {
            return parseSingleFontWeight(tokens[0]);
        }
        if (count == 2) {
            const first = parseSingleFontWeight(tokens[0]) orelse return null;
            const second = parseSingleFontWeight(tokens[1]) orelse return null;
            const lo = @min(first, second);
            const hi = @max(first, second);
            if (lo <= 400 and 400 <= hi) return 400;
            return lo;
        }
        return null;
    }

    fn parseFontStyle(raw_opt: ?[]const u8) ?types.FontStyle {
        const raw = raw_opt orelse return null;
        const trimmed = trimAscii(raw);
        if (std.ascii.eqlIgnoreCase(trimmed, "normal") or std.ascii.eqlIgnoreCase(trimmed, "upright")) return .normal;
        if (std.ascii.eqlIgnoreCase(trimmed, "italic")) return .italic;
        if (std.ascii.eqlIgnoreCase(trimmed, "oblique")) return .oblique;
        if (trimmed.len > 8 and std.ascii.eqlIgnoreCase(trimmed[0..7], "oblique") and isAsciiWhitespace(trimmed[7])) {
            return .oblique;
        }
        return null;
    }

    fn parseFontDisplay(raw_opt: ?[]const u8) ?types.FontDisplay {
        const raw = raw_opt orelse return null;
        const trimmed = trimAscii(raw);
        if (std.ascii.eqlIgnoreCase(trimmed, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(trimmed, "block")) return .block;
        if (std.ascii.eqlIgnoreCase(trimmed, "swap")) return .swap;
        if (std.ascii.eqlIgnoreCase(trimmed, "fallback")) return .fallback;
        if (std.ascii.eqlIgnoreCase(trimmed, "optional")) return .optional;
        return null;
    }

    // ---- CSS Nesting Level 1 Desugaring (§10) ----

    fn parseAndDesugarNestedSelectors(
        self: *Scanner,
        raw: []const u8,
        parent_selectors: []const ComplexSelector,
    ) Allocator.Error!?[]const ComplexSelector {
        var parser = SelectorParser.init(self.allocator, raw, true, true, 0);
        const parsed = (try parser.parseNestedSelectorList()) orelse return null;
        if (parsed.len == 0) return null;
        if (parsed.len > MAX_EXPANDED_SELECTORS_PER_RULE) {
            try self.addWarningFmt(
                "Exceeded maximum expanded selector combinations ({d}) in nested VSS rule; skipping.",
                .{MAX_EXPANDED_SELECTORS_PER_RULE},
            );
            return null;
        }

        const parent_weight = selectorListWeight(parent_selectors, MAX_EXPANDED_SELECTORS_PER_RULE);
        if (parent_weight > MAX_EXPANDED_SELECTORS_PER_RULE) {
            try self.addWarningFmt(
                "Exceeded maximum expanded selector combinations ({d}) in nested VSS rule; skipping.",
                .{MAX_EXPANDED_SELECTORS_PER_RULE},
            );
            return null;
        }

        // Pre-check total expanded selector combinations before building AST / computing specificity
        // to eliminate exponential `& &` DAG blowup.
        var total_expanded: usize = 0;
        for (parsed) |item| {
            const amp_count = countNestingParentComplex(item.selector);
            const refs_to_parent: usize = if (item.leading_combinator != null)
                amp_count + 1
            else if (amp_count > 0)
                amp_count
            else
                1;
            const item_weight = std.math.mul(usize, refs_to_parent, parent_weight) catch (MAX_EXPANDED_SELECTORS_PER_RULE + 1);
            total_expanded = std.math.add(usize, total_expanded, item_weight) catch (MAX_EXPANDED_SELECTORS_PER_RULE + 1);
            if (total_expanded > MAX_EXPANDED_SELECTORS_PER_RULE) {
                try self.addWarningFmt(
                    "Exceeded maximum expanded selector combinations ({d}) in nested VSS rule; skipping.",
                    .{MAX_EXPANDED_SELECTORS_PER_RULE},
                );
                return null;
            }
        }

        var output: std.ArrayList(ComplexSelector) = .empty;
        try output.ensureTotalCapacity(self.allocator, parsed.len);

        for (parsed) |item| {
            if (item.leading_combinator) |leading_comb| {
                const parent_simples = try self.allocator.alloc(SimpleSelector, 1);
                parent_simples[0] = .{ .pseudo_class = .{ .is_selectors = parent_selectors } };
                const parent_compound = CompoundSelector{ .simples = parent_simples };

                const replaced = try replaceNestingParentComplex(self.allocator, item.selector, parent_selectors);
                const tail = try self.allocator.alloc(ComplexSelectorSegment, 1 + replaced.tail.len);
                tail[0] = .{ .combinator = leading_comb, .compound = replaced.head };
                @memcpy(tail[1..], replaced.tail);
                try output.append(self.allocator, ComplexSelector.init(parent_compound, tail));
            } else if (containsNestingParentComplex(item.selector)) {
                const replaced = try replaceNestingParentComplex(self.allocator, item.selector, parent_selectors);
                try output.append(self.allocator, replaced);
            } else {
                const parent_simples = try self.allocator.alloc(SimpleSelector, 1);
                parent_simples[0] = .{ .pseudo_class = .{ .is_selectors = parent_selectors } };
                const parent_compound = CompoundSelector{ .simples = parent_simples };

                const tail = try self.allocator.alloc(ComplexSelectorSegment, 1 + item.selector.tail.len);
                tail[0] = .{ .combinator = .descendant, .compound = item.selector.head };
                @memcpy(tail[1..], item.selector.tail);
                try output.append(self.allocator, ComplexSelector.init(parent_compound, tail));
            }
        }

        return try output.toOwnedSlice(self.allocator);
    }

    fn selectorListWeight(list: []const ComplexSelector, cap: usize) usize {
        var total: usize = 0;
        for (list) |sel| {
            total += selectorWeightComplex(sel, cap -| total);
            if (total > cap) return cap + 1;
        }
        return @max(total, 1);
    }

    fn selectorWeightComplex(sel: ComplexSelector, cap: usize) usize {
        var total: usize = selectorWeightCompound(sel.head, cap);
        if (total > cap) return cap + 1;
        for (sel.tail) |seg| {
            const w = selectorWeightCompound(seg.compound, cap -| total);
            total = std.math.add(usize, total, w) catch return cap + 1;
            if (total > cap) return cap + 1;
        }
        return @max(total, 1);
    }

    fn selectorWeightCompound(compound: CompoundSelector, cap: usize) usize {
        var total: usize = 0;
        for (compound.simples) |simple| {
            switch (simple) {
                .pseudo_class => |pc| switch (pc) {
                    .is_selectors, .where_selectors, .not_selectors => |list| {
                        const w = selectorListWeight(list, cap -| total);
                        total = std.math.add(usize, total, w) catch return cap + 1;
                        if (total > cap) return cap + 1;
                    },
                    .has_selectors => |list| {
                        for (list) |r| {
                            const w = selectorWeightComplex(r.selector, cap -| total);
                            total = std.math.add(usize, total, w) catch return cap + 1;
                            if (total > cap) return cap + 1;
                        }
                    },
                    else => {},
                },
                else => {},
            }
        }
        return total;
    }

    fn countNestingParentComplex(sel: ComplexSelector) usize {
        var count: usize = countNestingParentCompound(sel.head);
        for (sel.tail) |seg| {
            count +|= countNestingParentCompound(seg.compound);
        }
        return count;
    }

    fn countNestingParentCompound(compound: CompoundSelector) usize {
        var count: usize = 0;
        for (compound.simples) |simple| {
            switch (simple) {
                .nesting_parent => count +|= 1,
                .pseudo_class => |pc| switch (pc) {
                    .is_selectors, .where_selectors, .not_selectors => |list| {
                        for (list) |s| count +|= countNestingParentComplex(s);
                    },
                    .has_selectors => |list| {
                        for (list) |r| count +|= countNestingParentComplex(r.selector);
                    },
                    else => {},
                },
                else => {},
            }
        }
        return count;
    }

    fn containsNestingParentComplex(sel: ComplexSelector) bool {
        if (containsNestingParentCompound(sel.head)) return true;
        for (sel.tail) |seg| {
            if (containsNestingParentCompound(seg.compound)) return true;
        }
        return false;
    }

    fn containsNestingParentCompound(compound: CompoundSelector) bool {
        for (compound.simples) |simple| {
            switch (simple) {
                .nesting_parent => return true,
                .pseudo_class => |pc| switch (pc) {
                    .is_selectors, .where_selectors, .not_selectors => |list| {
                        for (list) |s| if (containsNestingParentComplex(s)) return true;
                    },
                    .has_selectors => |list| {
                        for (list) |r| if (containsNestingParentComplex(r.selector)) return true;
                    },
                    else => {},
                },
                else => {},
            }
        }
        return false;
    }

    fn replaceNestingParentComplex(
        allocator: Allocator,
        sel: ComplexSelector,
        parent_selectors: []const ComplexSelector,
    ) Allocator.Error!ComplexSelector {
        const new_head = try replaceNestingParentCompound(allocator, sel.head, parent_selectors);
        const new_tail = try allocator.alloc(ComplexSelectorSegment, sel.tail.len);
        for (sel.tail, 0..) |seg, idx| {
            new_tail[idx] = .{
                .combinator = seg.combinator,
                .compound = try replaceNestingParentCompound(allocator, seg.compound, parent_selectors),
            };
        }
        return ComplexSelector.init(new_head, new_tail);
    }

    fn replaceNestingParentCompound(
        allocator: Allocator,
        compound: CompoundSelector,
        parent_selectors: []const ComplexSelector,
    ) Allocator.Error!CompoundSelector {
        const new_simples = try allocator.alloc(SimpleSelector, compound.simples.len);
        for (compound.simples, 0..) |simple, idx| {
            new_simples[idx] = switch (simple) {
                .nesting_parent => .{ .pseudo_class = .{ .is_selectors = parent_selectors } },
                .pseudo_class => |pc| switch (pc) {
                    .is_selectors => |list| blk: {
                        const mapped = try allocator.alloc(ComplexSelector, list.len);
                        for (list, 0..) |s, j| mapped[j] = try replaceNestingParentComplex(allocator, s, parent_selectors);
                        break :blk .{ .pseudo_class = .{ .is_selectors = mapped } };
                    },
                    .where_selectors => |list| blk: {
                        const mapped = try allocator.alloc(ComplexSelector, list.len);
                        for (list, 0..) |s, j| mapped[j] = try replaceNestingParentComplex(allocator, s, parent_selectors);
                        break :blk .{ .pseudo_class = .{ .where_selectors = mapped } };
                    },
                    .not_selectors => |list| blk: {
                        const mapped = try allocator.alloc(ComplexSelector, list.len);
                        for (list, 0..) |s, j| mapped[j] = try replaceNestingParentComplex(allocator, s, parent_selectors);
                        break :blk .{ .pseudo_class = .{ .not_selectors = mapped } };
                    },
                    .has_selectors => |list| blk: {
                        const mapped = try allocator.alloc(RelativeSelector, list.len);
                        for (list, 0..) |r, j| {
                            mapped[j] = RelativeSelector.init(
                                r.leading_combinator,
                                try replaceNestingParentComplex(allocator, r.selector, parent_selectors),
                            );
                        }
                        break :blk .{ .pseudo_class = .{ .has_selectors = mapped } };
                    },
                    else => simple,
                },
                else => simple,
            };
        }
        return .{ .simples = new_simples, .pseudo_element = compound.pseudo_element };
    }
};

// ============================================================================
// Selector Parser (§5)
// ============================================================================

const ParsedNestedSelector = struct {
    leading_combinator: ?Combinator,
    selector: ComplexSelector,
};

const SelectorParser = struct {
    allocator: Allocator,
    src: []const u8,
    index: usize = 0,
    allow_nesting: bool,
    allow_has: bool,
    depth: usize,

    fn init(allocator: Allocator, source: []const u8, allow_nesting: bool, allow_has: bool, depth: usize) SelectorParser {
        return .{
            .allocator = allocator,
            .src = source,
            .index = 0,
            .allow_nesting = allow_nesting,
            .allow_has = allow_has,
            .depth = depth,
        };
    }

    fn isAtEnd(self: SelectorParser) bool {
        return self.index >= self.src.len;
    }

    fn peek(self: SelectorParser, offset: usize) ?u8 {
        const pos = self.index + offset;
        if (pos >= self.src.len) return null;
        return self.src[pos];
    }

    fn skipWhitespace(self: *SelectorParser) bool {
        const start = self.index;
        while (self.index < self.src.len and isAsciiWhitespace(self.src[self.index])) {
            self.index += 1;
        }
        return self.index > start;
    }

    fn parseComplexSelectorList(self: *SelectorParser, forgiving: bool) Allocator.Error!?[]const ComplexSelector {
        if (self.depth > MAX_NESTING_DEPTH) return null;
        const raw_items = try splitTopLevel(self.allocator, self.src, ',');
        if (raw_items.len > MAX_EXPANDED_SELECTORS_PER_RULE) return null;
        var selectors: std.ArrayList(ComplexSelector) = .empty;

        for (raw_items) |raw| {
            const trimmed = trimAscii(raw);
            if (trimmed.len == 0) {
                if (forgiving) continue;
                return null;
            }
            var sub = SelectorParser.init(self.allocator, trimmed, self.allow_nesting, self.allow_has, self.depth);
            if (try sub.parseSingleComplexSelector()) |parsed| {
                if (sub.isAtEnd()) {
                    try selectors.append(self.allocator, parsed);
                    continue;
                }
            }
            if (!forgiving) return null;
        }

        if (!forgiving and selectors.items.len == 0) return null;
        return try selectors.toOwnedSlice(self.allocator);
    }

    fn parseNestedSelectorList(self: *SelectorParser) Allocator.Error!?[]const ParsedNestedSelector {
        if (self.depth > MAX_NESTING_DEPTH) return null;
        const raw_items = try splitTopLevel(self.allocator, self.src, ',');
        if (raw_items.len > MAX_EXPANDED_SELECTORS_PER_RULE) return null;
        var results: std.ArrayList(ParsedNestedSelector) = .empty;

        for (raw_items) |raw| {
            const trimmed = trimAscii(raw);
            if (trimmed.len == 0) return null;
            var sub = SelectorParser.init(self.allocator, trimmed, true, self.allow_has, self.depth);
            _ = sub.skipWhitespace();
            var leading: ?Combinator = null;
            if (sub.peek(0)) |c| {
                if (c == '>' or c == '+' or c == '~') {
                    sub.index += 1;
                    _ = sub.skipWhitespace();
                    leading = switch (c) {
                        '>' => .child,
                        '+' => .next_sibling,
                        else => .subsequent_sibling,
                    };
                }
            }
            const complex = (try sub.parseSingleComplexSelector()) orelse return null;
            if (!sub.isAtEnd()) return null;
            try results.append(self.allocator, .{ .leading_combinator = leading, .selector = complex });
        }

        if (results.items.len == 0) return null;
        return try results.toOwnedSlice(self.allocator);
    }

    fn parseRelativeSelectorList(self: *SelectorParser) Allocator.Error!?[]const RelativeSelector {
        if (self.depth > MAX_NESTING_DEPTH) return null;
        const raw_items = try splitTopLevel(self.allocator, self.src, ',');
        var results: std.ArrayList(RelativeSelector) = .empty;

        for (raw_items) |raw| {
            const trimmed = trimAscii(raw);
            if (trimmed.len == 0) return null;
            var sub = SelectorParser.init(self.allocator, trimmed, self.allow_nesting, false, self.depth);
            _ = sub.skipWhitespace();
            var leading: Combinator = .descendant;
            if (sub.peek(0)) |c| {
                if (c == '>' or c == '+' or c == '~') {
                    sub.index += 1;
                    _ = sub.skipWhitespace();
                    leading = switch (c) {
                        '>' => .child,
                        '+' => .next_sibling,
                        else => .subsequent_sibling,
                    };
                }
            }
            const complex = (try sub.parseSingleComplexSelector()) orelse return null;
            if (!sub.isAtEnd()) return null;
            try results.append(self.allocator, RelativeSelector.init(leading, complex));
        }

        if (results.items.len == 0) return null;
        return try results.toOwnedSlice(self.allocator);
    }

    fn parseSingleComplexSelector(self: *SelectorParser) Allocator.Error!?ComplexSelector {
        _ = self.skipWhitespace();
        const head = (try self.parseCompoundSelector()) orelse return null;

        var tail: std.ArrayList(ComplexSelectorSegment) = .empty;

        while (!self.isAtEnd()) {
            const had_ws = self.skipWhitespace();
            const next = self.peek(0) orelse break;

            const combinator: Combinator = if (next == '>') blk: {
                self.index += 1;
                _ = self.skipWhitespace();
                break :blk .child;
            } else if (next == '+') blk: {
                self.index += 1;
                _ = self.skipWhitespace();
                break :blk .next_sibling;
            } else if (next == '~') blk: {
                self.index += 1;
                _ = self.skipWhitespace();
                break :blk .subsequent_sibling;
            } else if (had_ws)
                .descendant
            else
                return null;

            // Pseudo-elements are only allowed on the rightmost compound selector.
            const prev_compound = if (tail.items.len > 0) tail.items[tail.items.len - 1].compound else head;
            if (prev_compound.pseudo_element != null) return null;

            const compound = (try self.parseCompoundSelector()) orelse return null;
            try tail.append(self.allocator, .{ .combinator = combinator, .compound = compound });
        }

        return ComplexSelector.init(head, try tail.toOwnedSlice(self.allocator));
    }

    fn parseCompoundSelector(self: *SelectorParser) Allocator.Error!?CompoundSelector {
        var simples: std.ArrayList(SimpleSelector) = .empty;
        var pseudo_element: ?PseudoElement = null;

        if (self.peek(0)) |ch| {
            if (ch == '*') {
                self.index += 1;
                try simples.append(self.allocator, .universal);
            } else if (ch == '&' and self.allow_nesting) {
                self.index += 1;
                try simples.append(self.allocator, .nesting_parent);
            } else if (canStartTypeSelector(self.src, self.index)) {
                const tag = (try self.readCssIdentifier()) orelse return null;
                try simples.append(self.allocator, .{ .type_name = tag });
            }
        }

        while (self.peek(0)) |ch| {
            if (ch == '.') {
                self.index += 1;
                const cls = (try self.readCssIdentifier()) orelse return null;
                try simples.append(self.allocator, .{ .class_name = cls });
            } else if (ch == '#') {
                self.index += 1;
                const id_name = (try self.readCssIdentifier()) orelse return null;
                try simples.append(self.allocator, .{ .id = id_name });
            } else if (ch == '[') {
                const attr = (try self.parseAttributeSelector()) orelse return null;
                try simples.append(self.allocator, attr);
            } else if (ch == '&' and self.allow_nesting) {
                self.index += 1;
                try simples.append(self.allocator, .nesting_parent);
            } else if (ch == ':') {
                if (self.peek(1) == ':') {
                    if (pseudo_element != null) return null;
                    self.index += 2;
                    const pe = (try self.parsePseudoElement()) orelse return null;
                    pseudo_element = pe;
                    break;
                } else {
                    self.index += 1;
                    const pc = (try self.parsePseudoClass()) orelse return null;
                    try simples.append(self.allocator, .{ .pseudo_class = pc });
                }
            } else {
                break;
            }
        }

        if (simples.items.len == 0 and pseudo_element == null) return null;
        return .{
            .simples = try simples.toOwnedSlice(self.allocator),
            .pseudo_element = pseudo_element,
        };
    }

    fn canStartTypeSelector(src: []const u8, index: usize) bool {
        if (index >= src.len) return false;
        const ch = src[index];
        if (ch == '\\' or isIdentStart(ch)) return true;
        if (ch == '-' and index + 1 < src.len) {
            const next = src[index + 1];
            return isIdentStart(next) or next == '-' or next == '\\';
        }
        return false;
    }

    fn readCssIdentifier(self: *SelectorParser) Allocator.Error!?[]const u8 {
        if (self.index >= self.src.len) return null;
        var out: std.ArrayList(u8) = .empty;

        if (self.src[self.index] == '-') {
            try out.append(self.allocator, '-');
            self.index += 1;
            if (self.index >= self.src.len) return null;
            if (self.src[self.index] == '-') {
                try out.append(self.allocator, '-');
                self.index += 1;
            } else if (self.src[self.index] == '\\') {
                if (!try self.appendCssEscape(&out)) return null;
            } else if (isIdentStart(self.src[self.index])) {
                try out.append(self.allocator, self.src[self.index]);
                self.index += 1;
            } else {
                return null;
            }
        } else if (self.src[self.index] == '\\') {
            if (!try self.appendCssEscape(&out)) return null;
        } else if (isIdentStart(self.src[self.index])) {
            try out.append(self.allocator, self.src[self.index]);
            self.index += 1;
        } else {
            return null;
        }

        while (self.index < self.src.len) {
            const c = self.src[self.index];
            if (c == '\\') {
                if (!try self.appendCssEscape(&out)) return null;
            } else if (isIdentChar(c)) {
                try out.append(self.allocator, c);
                self.index += 1;
            } else {
                break;
            }
        }

        if (out.items.len == 0) return null;
        return try out.toOwnedSlice(self.allocator);
    }

    fn appendCssEscape(self: *SelectorParser, out: *std.ArrayList(u8)) Allocator.Error!bool {
        if (self.peek(0) != '\\') return false;
        self.index += 1;
        if (self.index >= self.src.len) return false;
        const first = self.src[self.index];
        if (isHexDigit(first)) {
            var hex: [6]u8 = undefined;
            var hex_len: usize = 0;
            while (self.index < self.src.len and hex_len < 6 and isHexDigit(self.src[self.index])) {
                hex[hex_len] = self.src[self.index];
                self.index += 1;
                hex_len += 1;
            }
            if (self.index < self.src.len and isAsciiWhitespace(self.src[self.index])) {
                self.index += 1;
            }
            const cp_u32 = std.fmt.parseInt(u32, hex[0..hex_len], 16) catch 0xFFFD;
            const valid_cp: u21 = if (cp_u32 <= 0x10FFFF and !(cp_u32 >= 0xD800 and cp_u32 <= 0xDFFF))
                @intCast(cp_u32)
            else
                0xFFFD;
            var utf8_buf: [4]u8 = undefined;
            const enc_len = std.unicode.utf8Encode(valid_cp, &utf8_buf) catch {
                try out.appendSlice(self.allocator, "\xEF\xBF\xBD");
                return true;
            };
            try out.appendSlice(self.allocator, utf8_buf[0..enc_len]);
            return true;
        }
        // Copy full UTF-8 codepoint after backslash.
        const seq_len = std.unicode.utf8ByteSequenceLength(first) catch 1;
        const end = @min(self.index + seq_len, self.src.len);
        try out.appendSlice(self.allocator, self.src[self.index..end]);
        self.index = end;
        return true;
    }

    fn parseAttributeSelector(self: *SelectorParser) Allocator.Error!?SimpleSelector {
        if (self.peek(0) != '[') return null;
        self.index += 1;
        _ = self.skipWhitespace();

        const attr_name = (try self.readCssIdentifier()) orelse return null;
        _ = self.skipWhitespace();

        if (self.peek(0) == ']') {
            self.index += 1;
            return .{ .attribute = .{
                .name = attr_name,
                .op = .exists,
                .value = null,
                .case_sensitivity = .sensitive,
            } };
        }

        const c = self.peek(0) orelse return null;
        const op: AttributeOperator = if (c == '=') blk: {
            self.index += 1;
            break :blk .equals;
        } else if (self.peek(1) == '=') blk: {
            const mapped: AttributeOperator = switch (c) {
                '~' => .includes,
                '|' => .dash_match,
                '^' => .prefix,
                '$' => .suffix,
                '*' => .substring,
                else => return null,
            };
            self.index += 2;
            break :blk mapped;
        } else return null;

        _ = self.skipWhitespace();

        const val: []const u8 = if (self.peek(0) == '"' or self.peek(0) == '\'')
            (try self.readQuotedString()) orelse return null
        else
            (try self.readCssIdentifier()) orelse return null;

        _ = self.skipWhitespace();

        var sensitivity: AttributeCaseSensitivity = .sensitive;
        if (self.peek(0)) |flag| {
            if (flag == 'i' or flag == 'I' or flag == 's' or flag == 'S') {
                self.index += 1;
                sensitivity = if (flag == 'i' or flag == 'I') .insensitive else .sensitive;
                _ = self.skipWhitespace();
            }
        }

        if (self.peek(0) != ']') return null;
        self.index += 1;
        return .{ .attribute = .{
            .name = attr_name,
            .op = op,
            .value = val,
            .case_sensitivity = sensitivity,
        } };
    }

    fn readQuotedString(self: *SelectorParser) Allocator.Error!?[]const u8 {
        const quote = self.peek(0) orelse return null;
        if (quote != '"' and quote != '\'') return null;
        self.index += 1;
        var out: std.ArrayList(u8) = .empty;
        while (self.index < self.src.len) {
            const c = self.src[self.index];
            if (c == '\\') {
                if (!try self.appendCssEscape(&out)) return null;
                continue;
            }
            if (c == quote) {
                self.index += 1;
                return try out.toOwnedSlice(self.allocator);
            }
            try out.append(self.allocator, c);
            self.index += 1;
        }
        return null;
    }

    fn readBalancedParenArgument(self: *SelectorParser) ?[]const u8 {
        if (self.peek(0) != '(') return null;
        self.index += 1;
        const start = self.index;
        var paren_depth: usize = 1;
        var active_quote: ?u8 = null;

        while (self.index < self.src.len and paren_depth > 0) {
            const c = self.src[self.index];
            if (active_quote) |q| {
                if (c == '\\' and self.index + 1 < self.src.len) {
                    self.index += 2;
                    continue;
                }
                if (c == q) active_quote = null;
                self.index += 1;
                continue;
            }
            if (c == '"' or c == '\'') {
                active_quote = c;
                self.index += 1;
                continue;
            }
            if (c == '(') {
                paren_depth += 1;
            } else if (c == ')') {
                paren_depth -= 1;
                if (paren_depth == 0) {
                    const content = self.src[start..self.index];
                    self.index += 1;
                    return content;
                }
            }
            self.index += 1;
        }
        return null;
    }

    fn parsePseudoElement(self: *SelectorParser) Allocator.Error!?PseudoElement {
        const raw_name = (try self.readCssIdentifier()) orelse return null;
        if (!std.ascii.eqlIgnoreCase(raw_name, "slot")) return null;
        if (self.peek(0) != '(') return null;
        const arg = self.readBalancedParenArgument() orelse return null;
        const trimmed = trimAscii(arg);
        if (trimmed.len == 0) return null;
        var slot_scan = SelectorParser.init(self.allocator, trimmed, false, false, self.depth + 1);
        const slot_name = (try slot_scan.readCssIdentifier()) orelse return null;
        if (!slot_scan.isAtEnd()) return null;
        return .{ .slot = slot_name };
    }

    fn parsePseudoClass(self: *SelectorParser) Allocator.Error!?PseudoClass {
        const raw_name = (try self.readCssIdentifier()) orelse return null;

        if (self.peek(0) == '(') {
            const arg = self.readBalancedParenArgument() orelse return null;
            if (self.depth >= MAX_NESTING_DEPTH) return null;

            if (std.ascii.eqlIgnoreCase(raw_name, "is")) {
                var inner = SelectorParser.init(self.allocator, arg, self.allow_nesting, self.allow_has, self.depth + 1);
                const list = (try inner.parseComplexSelectorList(true)) orelse return null;
                return .{ .is_selectors = list };
            }
            if (std.ascii.eqlIgnoreCase(raw_name, "where")) {
                var inner = SelectorParser.init(self.allocator, arg, self.allow_nesting, self.allow_has, self.depth + 1);
                const list = (try inner.parseComplexSelectorList(true)) orelse return null;
                return .{ .where_selectors = list };
            }
            if (std.ascii.eqlIgnoreCase(raw_name, "not")) {
                var inner = SelectorParser.init(self.allocator, arg, self.allow_nesting, self.allow_has, self.depth + 1);
                const list = (try inner.parseComplexSelectorList(false)) orelse return null;
                if (list.len == 0) return null;
                return .{ .not_selectors = list };
            }
            if (std.ascii.eqlIgnoreCase(raw_name, "has")) {
                if (!self.allow_has) return null;
                var inner = SelectorParser.init(self.allocator, arg, self.allow_nesting, false, self.depth + 1);
                const list = (try inner.parseRelativeSelectorList()) orelse return null;
                if (list.len == 0) return null;
                return .{ .has_selectors = list };
            }
            if (std.ascii.eqlIgnoreCase(raw_name, "nth-child")) {
                const expr = (try self.parseNthExpression(arg)) orelse return null;
                return .{ .nth_child = expr };
            }
            if (std.ascii.eqlIgnoreCase(raw_name, "nth-last-child")) {
                const expr = (try self.parseNthExpression(arg)) orelse return null;
                return .{ .nth_last_child = expr };
            }
            return null;
        }

        if (std.ascii.eqlIgnoreCase(raw_name, "root")) return .root;
        if (std.ascii.eqlIgnoreCase(raw_name, "first-child")) return .first_child;
        if (std.ascii.eqlIgnoreCase(raw_name, "last-child")) return .last_child;
        if (std.ascii.eqlIgnoreCase(raw_name, "only-child")) return .only_child;
        if (std.ascii.eqlIgnoreCase(raw_name, "empty")) return .empty;
        if (std.ascii.eqlIgnoreCase(raw_name, "hover")) return .hover;
        if (std.ascii.eqlIgnoreCase(raw_name, "active")) return .active;
        if (std.ascii.eqlIgnoreCase(raw_name, "focus")) return .focus;
        if (std.ascii.eqlIgnoreCase(raw_name, "focus-visible")) return .focus_visible;
        if (std.ascii.eqlIgnoreCase(raw_name, "focus-within")) return .focus_within;
        if (std.ascii.eqlIgnoreCase(raw_name, "disabled")) return .disabled;
        if (std.ascii.eqlIgnoreCase(raw_name, "enabled")) return .enabled;
        if (std.ascii.eqlIgnoreCase(raw_name, "checked")) return .checked;
        if (std.ascii.eqlIgnoreCase(raw_name, "invalid")) return .invalid;
        if (std.ascii.eqlIgnoreCase(raw_name, "placeholder-shown")) return .placeholder_shown;
        return null;
    }

    fn parseNthExpression(self: *SelectorParser, raw: []const u8) Allocator.Error!?NthExpression {
        const trimmed = trimAscii(raw);
        if (trimmed.len == 0) return null;

        var anb_part: []const u8 = trimmed;
        var of_selectors: ?[]const ComplexSelector = null;

        if (findTopLevelOfClause(trimmed)) |of_span| {
            anb_part = trimAscii(trimmed[0..of_span.start]);
            const sel_part = trimAscii(trimmed[of_span.end..]);
            var sub = SelectorParser.init(self.allocator, sel_part, self.allow_nesting, self.allow_has, self.depth + 1);
            const parsed_of = (try sub.parseComplexSelectorList(false)) orelse return null;
            if (parsed_of.len == 0) return null;
            of_selectors = parsed_of;
        }

        if (std.ascii.eqlIgnoreCase(anb_part, "odd")) {
            return .{ .a = 2, .b = 1, .of_selectors = of_selectors };
        }
        if (std.ascii.eqlIgnoreCase(anb_part, "even")) {
            return .{ .a = 2, .b = 0, .of_selectors = of_selectors };
        }

        const n_pos = blk: {
            for (anb_part, 0..) |c, i| {
                if (c == 'n' or c == 'N') break :blk i;
            }
            break :blk null;
        };

        if (n_pos == null) {
            const b = parseStrictSignedInt(anb_part) orelse return null;
            return .{ .a = 0, .b = b, .of_selectors = of_selectors };
        }

        const n_idx = n_pos.?;
        const a_raw = anb_part[0..n_idx];
        const after_n = trimAscii(anb_part[n_idx + 1 ..]);

        const a: i32 = if (a_raw.len == 0 or std.mem.eql(u8, a_raw, "+"))
            1
        else if (std.mem.eql(u8, a_raw, "-"))
            -1
        else
            parseStrictSignedInt(a_raw) orelse return null;

        if (after_n.len == 0) {
            return .{ .a = a, .b = 0, .of_selectors = of_selectors };
        }

        const sign_char = after_n[0];
        if (sign_char != '+' and sign_char != '-') return null;
        const b_digits = trimAscii(after_n[1..]);
        if (b_digits.len == 0) return null;
        for (b_digits) |c| {
            if (c < '0' or c > '9') return null;
        }
        const mag = std.fmt.parseInt(i32, b_digits, 10) catch return null;
        const b: i32 = if (sign_char == '-') -mag else mag;
        return .{ .a = a, .b = b, .of_selectors = of_selectors };
    }

    fn parseStrictSignedInt(raw: []const u8) ?i32 {
        if (raw.len == 0) return null;
        const digits = if (raw[0] == '+' or raw[0] == '-') raw[1..] else raw;
        if (digits.len == 0) return null;
        for (digits) |c| {
            if (c < '0' or c > '9') return null;
        }
        return std.fmt.parseInt(i32, raw, 10) catch null;
    }

    const Span = struct { start: usize, end: usize };

    fn findTopLevelOfClause(input: []const u8) ?Span {
        var i: usize = 0;
        var paren_depth: usize = 0;
        var bracket_depth: usize = 0;
        var active_quote: ?u8 = null;

        while (i < input.len) {
            const ch = input[i];
            if (active_quote) |q| {
                if (ch == '\\' and i + 1 < input.len) {
                    i += 2;
                    continue;
                }
                if (ch == q) active_quote = null;
                i += 1;
                continue;
            }
            if (ch == '"' or ch == '\'') {
                active_quote = ch;
                i += 1;
                continue;
            }
            if (ch == '(') {
                paren_depth += 1;
                i += 1;
                continue;
            }
            if (ch == ')' and paren_depth > 0) {
                paren_depth -= 1;
                i += 1;
                continue;
            }
            if (ch == '[') {
                bracket_depth += 1;
                i += 1;
                continue;
            }
            if (ch == ']' and bracket_depth > 0) {
                bracket_depth -= 1;
                i += 1;
                continue;
            }

            if (paren_depth == 0 and bracket_depth == 0 and (ch == 'o' or ch == 'O')) {
                const prev_ok = i > 0 and isAsciiWhitespace(input[i - 1]);
                if (prev_ok and i + 2 < input.len and
                    (input[i + 1] == 'f' or input[i + 1] == 'F') and
                    isAsciiWhitespace(input[i + 2]))
                {
                    return .{ .start = i, .end = i + 2 };
                }
            }
            i += 1;
        }
        return null;
    }
};

// ============================================================================
// Media Query Parser (§9.2)
// ============================================================================

const MediaQueryParser = struct {
    fn parseList(allocator: Allocator, source: []const u8) Allocator.Error!MediaQueryList {
        const parts = try splitTopLevel(allocator, source, ',');
        var queries: std.ArrayList(MediaQuery) = .empty;
        for (parts) |part| {
            const trimmed = trimAscii(part);
            if (trimmed.len == 0) {
                try queries.append(allocator, .{ .is_invalid = true });
            } else {
                try queries.append(allocator, try parseSingleQuery(allocator, trimmed));
            }
        }
        if (queries.items.len == 0) {
            try queries.append(allocator, .{ .media_type = .all });
        }
        return .{ .queries = try queries.toOwnedSlice(allocator) };
    }

    fn parseSingleQuery(allocator: Allocator, raw: []const u8) Allocator.Error!MediaQuery {
        var scan = MiniScanner.init(raw);
        scan.skipWhitespace();
        if (scan.isAtEnd()) return .{ .is_invalid = true };

        if (scan.peek(0) == '(') {
            const cond = try parseCondition(allocator, raw, 0);
            return .{
                .negated = false,
                .media_type = null,
                .condition = cond,
                .is_invalid = cond == .invalid,
            };
        }

        var leading_not = false;
        if (scan.consumeKeywordCaseInsensitive("not")) {
            leading_not = true;
        } else if (scan.consumeKeywordCaseInsensitive("only")) {
            // `only` is an optional no-op modifier in Media Queries 4.
        }

        scan.skipWhitespace();
        if (leading_not and scan.peek(0) == '(') {
            const cond = try parseCondition(allocator, raw, 0);
            return .{
                .negated = false,
                .media_type = null,
                .condition = cond,
                .is_invalid = cond == .invalid,
            };
        }

        const type_start = scan.index;
        while (scan.index < scan.src.len and isIdentChar(scan.src[scan.index])) {
            scan.index += 1;
        }
        const type_name = try asciiLowerAlloc(allocator, scan.src[type_start..scan.index]);
        if (type_name.len == 0 or
            std.mem.eql(u8, type_name, "and") or
            std.mem.eql(u8, type_name, "or") or
            std.mem.eql(u8, type_name, "not") or
            std.mem.eql(u8, type_name, "only"))
        {
            return .{ .is_invalid = true };
        }

        const media_type: MediaType = if (std.mem.eql(u8, type_name, "all"))
            .all
        else if (std.mem.eql(u8, type_name, "screen"))
            .screen
        else if (std.mem.eql(u8, type_name, "print"))
            .print
        else if (std.mem.eql(u8, type_name, "speech"))
            .speech
        else
            .{ .other = type_name };

        scan.skipWhitespace();
        if (scan.isAtEnd()) {
            return .{
                .negated = leading_not,
                .media_type = media_type,
                .condition = null,
                .is_invalid = false,
            };
        }

        if (!scan.consumeKeywordCaseInsensitive("and")) {
            return .{ .is_invalid = true };
        }
        scan.skipWhitespace();
        const rest = scan.remaining();
        const cond = try parseCondition(allocator, rest, 0);
        return .{
            .negated = leading_not,
            .media_type = media_type,
            .condition = cond,
            .is_invalid = cond == .invalid,
        };
    }

    fn parseCondition(allocator: Allocator, raw: []const u8, depth: usize) Allocator.Error!MediaCondition {
        if (depth > MAX_NESTING_DEPTH) return .invalid;
        var scan = MiniScanner.init(raw);
        scan.skipWhitespace();
        if (scan.isAtEnd()) return .invalid;

        if (scan.consumeKeywordCaseInsensitive("not")) {
            scan.skipWhitespace();
            if (scan.peek(0) != '(') return .invalid;
            const inner = scan.readParenthesizedContent() orelse return .invalid;
            scan.skipWhitespace();
            if (!scan.isAtEnd()) return .invalid;
            const child = try parseInParens(allocator, inner, depth + 1);
            if (child == .invalid) return .invalid;
            const ptr = try allocator.create(MediaCondition);
            ptr.* = child;
            return .{ .not = ptr };
        }

        if (scan.peek(0) != '(') return .invalid;
        const first_inner = scan.readParenthesizedContent() orelse return .invalid;
        const first = try parseInParens(allocator, first_inner, depth + 1);
        var items: std.ArrayList(MediaCondition) = .empty;
        try items.append(allocator, first);

        var combinator: ?enum { @"and", @"or" } = null;

        while (true) {
            scan.skipWhitespace();
            if (scan.isAtEnd()) break;

            const op: @TypeOf(combinator.?) = if (scan.consumeKeywordCaseInsensitive("and"))
                .@"and"
            else if (scan.consumeKeywordCaseInsensitive("or"))
                .@"or"
            else
                return .invalid;

            if (combinator) |existing| {
                if (existing != op) return .invalid;
            }
            combinator = op;

            scan.skipWhitespace();
            if (scan.peek(0) != '(') return .invalid;
            const next_inner = scan.readParenthesizedContent() orelse return .invalid;
            try items.append(allocator, try parseInParens(allocator, next_inner, depth + 1));
        }

        if (items.items.len == 1) return items.items[0];
        if (combinator == .@"or") return .{ .or_list = try items.toOwnedSlice(allocator) };
        return .{ .and_list = try items.toOwnedSlice(allocator) };
    }

    fn parseInParens(allocator: Allocator, inner: []const u8, depth: usize) Allocator.Error!MediaCondition {
        if (depth > MAX_NESTING_DEPTH) return .invalid;
        const trimmed = trimAscii(inner);
        if (trimmed.len == 0) return .invalid;

        if (trimmed[0] == '(') {
            return parseCondition(allocator, trimmed, depth + 1);
        }
        var check_not = MiniScanner.init(trimmed);
        if (check_not.consumeKeywordCaseInsensitive("not")) {
            check_not.skipWhitespace();
            if (check_not.peek(0) == '(') {
                return parseCondition(allocator, trimmed, depth + 1);
            }
        }

        const feat = (try parseMediaFeature(allocator, trimmed)) orelse return .invalid;
        return .{ .feature = feat };
    }

    fn parseMediaFeature(allocator: Allocator, raw: []const u8) Allocator.Error!?MediaFeature {
        // 1. Colon syntax: `<name> : <value>`
        if (std.mem.indexOfScalar(u8, raw, ':')) |colon_idx| {
            const name = try asciiLowerAlloc(allocator, trimAscii(raw[0..colon_idx]));
            const value = trimAscii(raw[colon_idx + 1 ..]);
            if (!isSimpleFeatureName(name) or value.len == 0) return null;
            return .{ .exact = .{ .name = name, .value = value } };
        }

        // 2. Range syntax: split around `<`, `<=`, `>`, `>=`, `=`.
        const tokens = try splitRangeTokens(allocator, raw);
        if (tokens.len == 1) {
            const name = try asciiLowerAlloc(allocator, trimAscii(tokens[0]));
            if (!isSimpleFeatureName(name)) return null;
            return .{ .boolean = name };
        }

        if (tokens.len == 3) {
            const op = ComparisonOp.parse(tokens[1]) orelse return null;
            const left = trimAscii(tokens[0]);
            const right = trimAscii(tokens[2]);
            if (left.len == 0 or right.len == 0) return null;

            const left_lower = try asciiLowerAlloc(allocator, left);
            if (isSimpleFeatureName(left_lower)) {
                const cmps = try allocator.alloc(MediaRangeComparison, 1);
                cmps[0] = .{ .op = op, .value = right };
                return .{ .range = .{ .name = left_lower, .comparisons = cmps } };
            }
            const right_lower = try asciiLowerAlloc(allocator, right);
            if (isSimpleFeatureName(right_lower)) {
                const cmps = try allocator.alloc(MediaRangeComparison, 1);
                cmps[0] = .{ .op = op.flipped(), .value = left };
                return .{ .range = .{ .name = right_lower, .comparisons = cmps } };
            }
            return null;
        }

        if (tokens.len == 5) {
            const op1 = ComparisonOp.parse(tokens[1]) orelse return null;
            const op2 = ComparisonOp.parse(tokens[3]) orelse return null;
            const v1 = trimAscii(tokens[0]);
            const mid = try asciiLowerAlloc(allocator, trimAscii(tokens[2]));
            const v2 = trimAscii(tokens[4]);
            if (v1.len == 0 or v2.len == 0 or !isSimpleFeatureName(mid)) return null;

            const both_asc = (op1 == .less_than or op1 == .less_than_or_equal) and
                (op2 == .less_than or op2 == .less_than_or_equal);
            const both_desc = (op1 == .greater_than or op1 == .greater_than_or_equal) and
                (op2 == .greater_than or op2 == .greater_than_or_equal);
            if (!both_asc and !both_desc) return null;

            const cmps = try allocator.alloc(MediaRangeComparison, 2);
            cmps[0] = .{ .op = op1.flipped(), .value = v1 };
            cmps[1] = .{ .op = op2, .value = v2 };
            return .{ .range = .{ .name = mid, .comparisons = cmps } };
        }

        return null;
    }

    fn isSimpleFeatureName(raw: []const u8) bool {
        if (raw.len == 0) return false;
        for (raw, 0..) |ch, i| {
            if (i == 0) {
                if (!((ch >= 'a' and ch <= 'z') or ch == '-')) return false;
            } else {
                if (!((ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '-')) return false;
            }
        }
        return true;
    }

    fn splitRangeTokens(allocator: Allocator, raw: []const u8) Allocator.Error![][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var seg_start: usize = 0;
        var i: usize = 0;

        while (i < raw.len) {
            const c = raw[i];
            if (c == '<' or c == '>' or c == '=') {
                if (i > seg_start) {
                    try out.append(allocator, raw[seg_start..i]);
                }
                if ((c == '<' or c == '>') and i + 1 < raw.len and raw[i + 1] == '=') {
                    try out.append(allocator, raw[i .. i + 2]);
                    i += 2;
                } else {
                    try out.append(allocator, raw[i .. i + 1]);
                    i += 1;
                }
                seg_start = i;
                continue;
            }
            i += 1;
        }
        if (seg_start < raw.len) {
            try out.append(allocator, raw[seg_start..]);
        }
        return out.toOwnedSlice(allocator);
    }
};

// ============================================================================
// Supports Condition Parser (§9.3)
// ============================================================================

const SupportsParser = struct {
    fn parse(allocator: Allocator, raw: []const u8, allow_bare_query: bool, depth: usize) Allocator.Error!SupportsCondition {
        if (depth > MAX_NESTING_DEPTH) return .invalid;
        const trimmed = trimAscii(raw);
        if (trimmed.len == 0) return .invalid;

        var scan = MiniScanner.init(trimmed);
        scan.skipWhitespace();

        if (scan.consumeKeywordCaseInsensitive("not")) {
            scan.skipWhitespace();
            if (scan.peek(0) != '(') return .invalid;
            const inner = scan.readParenthesizedContent() orelse return .invalid;
            scan.skipWhitespace();
            if (!scan.isAtEnd()) return .invalid;
            const child = try parseInParens(allocator, inner, depth + 1);
            if (child == .invalid) return .invalid;
            const ptr = try allocator.create(SupportsCondition);
            ptr.* = child;
            return .{ .not = ptr };
        }

        if (scan.peek(0) == '(') {
            const first_inner = scan.readParenthesizedContent() orelse return .invalid;
            const first = try parseInParens(allocator, first_inner, depth + 1);
            var items: std.ArrayList(SupportsCondition) = .empty;
            try items.append(allocator, first);
            var combinator: ?enum { @"and", @"or" } = null;

            while (true) {
                scan.skipWhitespace();
                if (scan.isAtEnd()) break;

                const op: @TypeOf(combinator.?) = if (scan.consumeKeywordCaseInsensitive("and"))
                    .@"and"
                else if (scan.consumeKeywordCaseInsensitive("or"))
                    .@"or"
                else
                    return .invalid;

                if (combinator) |existing| {
                    if (existing != op) return .invalid;
                }
                combinator = op;

                scan.skipWhitespace();
                if (scan.peek(0) != '(') return .invalid;
                const next_inner = scan.readParenthesizedContent() orelse return .invalid;
                try items.append(allocator, try parseInParens(allocator, next_inner, depth + 1));
            }

            if (items.items.len == 1) return items.items[0];
            if (combinator == .@"or") return .{ .or_list = try items.toOwnedSlice(allocator) };
            return .{ .and_list = try items.toOwnedSlice(allocator) };
        }

        if (allow_bare_query) {
            return parseLeafQuery(allocator, trimmed, depth + 1);
        }
        return .invalid;
    }

    fn parseInParens(allocator: Allocator, inner: []const u8, depth: usize) Allocator.Error!SupportsCondition {
        if (depth > MAX_NESTING_DEPTH) return .invalid;
        const trimmed = trimAscii(inner);
        if (trimmed.len == 0) return .invalid;

        if (trimmed[0] == '(') {
            return parse(allocator, trimmed, false, depth + 1);
        }
        var check_not = MiniScanner.init(trimmed);
        if (check_not.consumeKeywordCaseInsensitive("not")) {
            check_not.skipWhitespace();
            if (check_not.peek(0) == '(') {
                return parse(allocator, trimmed, false, depth + 1);
            }
        }
        return parseLeafQuery(allocator, trimmed, depth + 1);
    }

    fn parseLeafQuery(allocator: Allocator, trimmed: []const u8, depth: usize) Allocator.Error!SupportsCondition {
        if (depth > MAX_NESTING_DEPTH) return .invalid;
        var scan = MiniScanner.init(trimmed);
        scan.skipWhitespace();

        const name_start = scan.index;
        while (scan.index < scan.src.len and isIdentChar(scan.src[scan.index])) {
            scan.index += 1;
        }
        if (scan.index == name_start) return .invalid;
        const ident = scan.src[name_start..scan.index];

        scan.skipWhitespace();
        // Bare modifier name query: `@supports (bg_color)` -> has_parens = false
        if (scan.isAtEnd()) {
            return .{ .modifier = .{
                .name = ident,
                .arguments = null,
                .has_parens = false,
                .normalized_query = ident,
            } };
        }

        if (scan.peek(0) != '(') return .invalid;
        const raw_args = scan.readParenthesizedContent() orelse return .invalid;
        scan.skipWhitespace();
        if (!scan.isAtEnd()) return .invalid;

        if (std.ascii.eqlIgnoreCase(ident, "element")) {
            const tag_name = trimAscii(raw_args);
            if (tag_name.len == 0) return .invalid;
            for (tag_name) |c| if (!isIdentChar(c)) return .invalid;
            return .{ .element = tag_name };
        }

        const trimmed_args = trimAscii(raw_args);

        // Support `modifier(name)` (bare name check, has_parens = false) or
        // `modifier(mod(...))` (signature call check, has_parens = true) with bounded recursion depth.
        if (std.ascii.eqlIgnoreCase(ident, "modifier") and trimmed_args.len > 0) {
            var all_ident = true;
            for (trimmed_args) |c| {
                if (!isIdentChar(c)) {
                    all_ident = false;
                    break;
                }
            }
            if (all_ident) {
                return .{ .modifier = .{
                    .name = trimmed_args,
                    .arguments = null,
                    .has_parens = false,
                    .normalized_query = trimmed_args,
                } };
            }
            if (std.mem.indexOfScalar(u8, trimmed_args, '(') != null) {
                return parseLeafQuery(allocator, trimmed_args, depth + 1);
            }
        }

        // Zero-arg call: `@supports (bg_color())` -> has_parens = true (invokes native signature probe!)
        if (trimmed_args.len == 0) {
            const norm = try std.fmt.allocPrint(allocator, "{s}()", .{ident});
            return .{ .modifier = .{
                .name = ident,
                .arguments = null,
                .has_parens = true,
                .normalized_query = norm,
            } };
        }

        const norm_args = try normalizeModifierArguments(allocator, trimmed_args);
        const norm = try std.fmt.allocPrint(allocator, "{s}({s})", .{ ident, norm_args });
        return .{ .modifier = .{
            .name = ident,
            .arguments = norm_args,
            .has_parens = true,
            .normalized_query = norm,
        } };
    }

    fn normalizeModifierArguments(allocator: Allocator, raw: []const u8) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.ensureTotalCapacity(allocator, raw.len);
        var i: usize = 0;
        var active_quote: ?u8 = null;
        var last_was_space = false;

        while (i < raw.len) {
            const ch = raw[i];
            if (active_quote) |q| {
                try out.append(allocator, ch);
                if (ch == '\\' and i + 1 < raw.len) {
                    i += 1;
                    try out.append(allocator, raw[i]);
                } else if (ch == q) {
                    active_quote = null;
                }
                last_was_space = false;
                i += 1;
                continue;
            }
            if (ch == '"' or ch == '\'') {
                active_quote = ch;
                try out.append(allocator, ch);
                last_was_space = false;
                i += 1;
                continue;
            }
            if (isAsciiWhitespace(ch)) {
                if (!last_was_space) {
                    try out.append(allocator, ' ');
                    last_was_space = true;
                }
                i += 1;
                continue;
            }
            try out.append(allocator, ch);
            last_was_space = false;
            i += 1;
        }

        const trimmed = trimAscii(out.items);
        return try allocator.dupe(u8, trimmed);
    }
};

// ============================================================================
// Unit & Conformance Tests
// ============================================================================

test "stripBomAndComments preserves URLs and quoted comment markers and handles unclosed comments" {
    const allocator = std.testing.allocator;
    const src = "\xEF\xBB\xBF" ++
        \\/* Leading */
        \\@import url(https://cdn.example.com/tokens.vss);
        \\.banner {
        \\  accessibilityLabel("/* keep double */");
        \\  accessibilityHint('/* keep single */');
        \\  padding(/* mid */ 16);
        \\}
        \\/* Unclosed trailing comment
        \\.ignored { opacity(0); }
    ;

    var parsed = try parseStylesheet(allocator, src, "https://app.example.com/styles/main.vss");
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 2), parsed.items.len);
    try std.testing.expect(parsed.items[0] == .import_rule);
    try std.testing.expectEqualStrings("https://cdn.example.com/tokens.vss", parsed.items[0].import_rule.raw_url);
    try std.testing.expectEqualStrings("https://cdn.example.com/tokens.vss", parsed.items[0].import_rule.resolved_url.?);

    try std.testing.expect(parsed.items[1] == .style_rule);
    const rule = parsed.items[1].style_rule;
    try std.testing.expectEqual(@as(usize, 3), rule.statements.len);
    try std.testing.expectEqualStrings("accessibilityLabel(\"/* keep double */\")", rule.statements[0].modifier);
    try std.testing.expectEqualStrings("accessibilityHint('/* keep single */')", rule.statements[1].modifier);
    try std.testing.expectEqualStrings("padding(  16)", rule.statements[2].modifier);
}

test "oversized stylesheet exceeding 512 KB is rejected with warning" {
    const allocator = std.testing.allocator;
    const oversized = try allocator.alloc(u8, MAX_STYLESHEET_BYTES + 32);
    defer allocator.free(oversized);
    @memset(oversized, ' ');

    var parsed = try parseStylesheet(allocator, oversized, null);
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 0), parsed.items.len);
    try std.testing.expectEqual(@as(usize, 1), parsed.diagnostics.len);
    try std.testing.expectEqual(Severity.warning, parsed.diagnostics[0].severity);
    try std.testing.expect(std.mem.indexOf(u8, parsed.diagnostics[0].message, "512000") != null);
}

test "nesting depth cap 64 enforced cleanly for rules and @media" {
    const allocator = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    const deep = MAX_NESTING_DEPTH + 4;
    for (0..deep) |i| {
        const s = try std.fmt.allocPrint(allocator, ".n{d} {{ ", .{i});
        defer allocator.free(s);
        try buf.appendSlice(allocator, s);
    }
    try buf.appendSlice(allocator, "padding(4);");
    for (0..deep) |_| try buf.appendSlice(allocator, " }");
    try buf.appendSlice(allocator, "\n.after { opacity(1); }");

    var parsed = try parseStylesheet(allocator, buf.items, null);
    defer parsed.deinit();

    var has_depth_warn = false;
    for (parsed.diagnostics) |d| {
        if (std.mem.indexOf(u8, d.message, "nesting depth") != null) has_depth_warn = true;
    }
    try std.testing.expect(has_depth_warn);

    var has_after = false;
    for (parsed.items) |it| {
        if (it == .style_rule and it.style_rule.statements.len == 1 and
            it.style_rule.statements[0] == .modifier and
            std.mem.eql(u8, it.style_rule.statements[0].modifier, "opacity(1)"))
        {
            has_after = true;
        }
    }
    try std.testing.expect(has_after);
}

test "resolveAndSanitizeUrl enforces scheme safety and resolves relative paths" {
    const allocator = std.testing.allocator;
    const https_base = "https://app.example.com/styles/app.vss";
    const file_base = "file:///tmp/fyre/styles/app.vss";

    try std.testing.expect((try resolveAndSanitizeUrl(allocator, "javascript:alert(1)", https_base)) == null);
    try std.testing.expect((try resolveAndSanitizeUrl(allocator, "JaVa\tScRiPt:alert(1)", https_base)) == null);
    try std.testing.expect((try resolveAndSanitizeUrl(allocator, "vbscript:msgbox(1)", https_base)) == null);
    try std.testing.expect((try resolveAndSanitizeUrl(allocator, "https://example.com/a\nb.vss", https_base)) == null);
    try std.testing.expect((try resolveAndSanitizeUrl(allocator, "file:///etc/passwd", https_base)) == null);
    try std.testing.expect((try resolveAndSanitizeUrl(allocator, "file:///etc/passwd", null)) == null);
    try std.testing.expect((try resolveAndSanitizeUrl(allocator, "file://evil.example/share/a.vss", file_base)) == null);
    try std.testing.expect((try resolveAndSanitizeUrl(allocator, "data:text/vss;base64,LmEge30=", https_base)) == null);

    const data_ok = (try resolveAndSanitizeUrlEx(allocator, "data:font/ttf;base64,AAAA", https_base, true)).?;
    defer allocator.free(data_ok);
    try std.testing.expectEqualStrings("data:font/ttf;base64,AAAA", data_ok);

    const file_ok = (try resolveAndSanitizeUrl(allocator, "file:///tmp/fyre/styles/tokens.vss", file_base)).?;
    defer allocator.free(file_ok);
    try std.testing.expectEqualStrings("file:///tmp/fyre/styles/tokens.vss", file_ok);

    const rel_dot = (try resolveAndSanitizeUrl(allocator, "./tokens.vss", https_base)).?;
    defer allocator.free(rel_dot);
    try std.testing.expectEqualStrings("https://app.example.com/styles/tokens.vss", rel_dot);

    const rel_up = (try resolveAndSanitizeUrl(allocator, "../shared/base.vss", https_base)).?;
    defer allocator.free(rel_up);
    try std.testing.expectEqualStrings("https://app.example.com/shared/base.vss", rel_up);
}

test "selector specificity matches CSS Selectors Level 4" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const cases = [_]struct { sel: []const u8, a: u32, b: u32, c: u32 }{
        .{ .sel = "*", .a = 0, .b = 0, .c = 0 },
        .{ .sel = ":where(#Main.card[role='x'])", .a = 0, .b = 0, .c = 0 },
        .{ .sel = "VStack", .a = 0, .b = 0, .c = 1 },
        .{ .sel = "Section::slot(header)", .a = 0, .b = 0, .c = 2 },
        .{ .sel = ".card", .a = 0, .b = 1, .c = 0 },
        .{ .sel = "Button.primary[role='cta']:hover", .a = 0, .b = 3, .c = 1 },
        .{ .sel = "#Main", .a = 1, .b = 0, .c = 0 },
        .{ .sel = ":is(#Main, .card)", .a = 1, .b = 0, .c = 0 },
        .{ .sel = ":not(.muted, #special)", .a = 1, .b = 0, .c = 0 },
        .{ .sel = ":nth-child(2n of .item.active)", .a = 0, .b = 3, .c = 0 },
    };

    for (cases) |tc| {
        const list = (try parseSelectorList(aa, tc.sel, false)).?;
        try std.testing.expectEqual(Specificity{ .a = tc.a, .b = tc.b, .c = tc.c }, list[0].specificity);
    }
}

test "parseInlineStyle supports semicolons, reset, custom props, and dot-chained modifiers" {
    const allocator = std.testing.allocator;

    var res1 = try parseInlineStyle(allocator, "--accent: #10b981; reset; .padding(12).background(.blue.opacity(0.5)).cornerRadius(8);");
    defer res1.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 0), res1.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 1), res1.custom_properties.len);
    try std.testing.expectEqualStrings("--accent", res1.custom_properties[0].name);
    try std.testing.expectEqualStrings("#10b981", res1.custom_properties[0].value);

    try std.testing.expectEqual(@as(usize, 4), res1.statements.len);
    try std.testing.expect(res1.statements[0] == .reset);
    try std.testing.expectEqualStrings("padding(12)", res1.statements[1].modifier);
    try std.testing.expectEqualStrings("background(.blue.opacity(0.5))", res1.statements[2].modifier);
    try std.testing.expectEqualStrings("cornerRadius(8)", res1.statements[3].modifier);

    const encoded = try encodeInlineStyleResult(allocator, &res1);
    defer allocator.free(encoded);
    var dec = wire.Decoder.init(encoded);
    try std.testing.expectEqual(wire.WIRE_MAGIC, try dec.readU32());
    try std.testing.expectEqual(@as(u32, 1), try dec.readU32());
}

test "a chain is one statement for each modifier, in a rule and in a style attribute" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { text: []const u8, expected: []const []const u8 }{
        .{ .text = "padding(8).bold()", .expected = &.{ "padding(8)", "bold()" } },
        .{ .text = ".padding(8)\n  .bold() . italic(); tint(.blue.opacity(0.5))", .expected = &.{ "padding(8)", "bold()", "italic()", "tint(.blue.opacity(0.5))" } },
        // A line break alone separates nothing.
        .{ .text = "font(.title)\nbold()", .expected = &.{"font(.title)\nbold()"} },
    };
    for (cases) |case| {
        var parsed = try parseInlineStyle(allocator, case.text);
        defer parsed.deinit(allocator);
        const css = try std.fmt.allocPrint(allocator, "Text {{ {s} }}", .{case.text});
        defer allocator.free(css);
        var sheet = try parseStylesheet(allocator, css, null);
        defer sheet.deinit();

        for ([_][]const RuleStatement{ parsed.statements, sheet.items[0].style_rule.statements }) |statements| {
            try std.testing.expectEqual(case.expected.len, statements.len);
            for (case.expected, statements) |expected, statement| {
                try std.testing.expectEqualStrings(expected, statement.modifier);
            }
        }
    }
}

test "font-face parsing prefers native SFNT over woff2 and encodes cleanly" {
    const allocator = std.testing.allocator;
    const css =
        \\@font-face {
        \\  font-family: "BrandDisplay";
        \\  src: local("BrandDisplay"),
        \\       url("../fonts/BrandDisplay-Bold.woff2") format("woff2"),
        \\       url("../fonts/BrandDisplay-Bold.ttf") format("truetype");
        \\  font-weight: 700;
        \\  font-style: italic;
        \\  font-display: block;
        \\}
    ;
    var parsed = try parseStylesheet(allocator, css, "https://app.example.com/styles/fonts.vss");
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 1), parsed.font_faces.len);
    const ff = parsed.font_faces[0];
    try std.testing.expectEqual(@as(types.NodeID, 0), ff.node_id);
    try std.testing.expectEqualStrings("BrandDisplay", ff.family);
    try std.testing.expectEqualStrings("https://app.example.com/fonts/BrandDisplay-Bold.ttf", ff.src_url.?);
    try std.testing.expect(ff.font_bytes == null);
    try std.testing.expectEqual(@as(u16, 700), ff.weight);
    try std.testing.expectEqual(types.FontStyle.italic, ff.style);
    try std.testing.expectEqual(types.FontDisplay.block, ff.display);

    const encoded = try encodeParsedStylesheet(allocator, &parsed);
    defer allocator.free(encoded);
    var dec = wire.Decoder.init(encoded);
    try std.testing.expectEqual(wire.WIRE_MAGIC, try dec.readU32());
    try std.testing.expectEqual(@as(u32, 1), try dec.readU32()); // items
    try std.testing.expectEqual(@as(u32, 0), try dec.readU32()); // rules
    try std.testing.expectEqual(@as(u32, 1), try dec.readU32()); // font_faces
    var decoded_ff = try dec.readFontFacePayload(allocator);
    defer decoded_ff.deinit(allocator);
    try std.testing.expectEqualStrings("BrandDisplay", decoded_ff.family);
}

test "supports parser handles element(), modifier(name), bare mod(), signature mod(args), and combinators" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const c1 = try parseSupportsCondition(aa, "(element(GlassEffectContainer))", false);
    try std.testing.expect(c1 == .element);
    try std.testing.expectEqualStrings("GlassEffectContainer", c1.element);

    const c2 = try parseSupportsCondition(aa, "(modifier(glassEffect))", false);
    try std.testing.expect(c2 == .modifier);
    try std.testing.expectEqualStrings("glassEffect", c2.modifier.name);
    try std.testing.expect(c2.modifier.arguments == null);

    const c3 = try parseSupportsCondition(aa, "(tabViewStyle(   .sidebarAdaptable  ))", false);
    try std.testing.expect(c3 == .modifier);
    try std.testing.expectEqualStrings("tabViewStyle(.sidebarAdaptable)", c3.modifier.normalized_query);

    const c4 = try parseSupportsCondition(aa, "not (unknown())", false);
    try std.testing.expect(c4 == .not);
    try std.testing.expect(c4.not.* == .modifier);
}

test "nested @media exceeding depth 64 preserves trailing survivor rule" {
    const allocator = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    const deep = MAX_NESTING_DEPTH + 4;
    for (0..deep) |_| try buf.appendSlice(allocator, "@media screen { ");
    try buf.appendSlice(allocator, ".deep { padding(2); }");
    for (0..deep) |_| try buf.appendSlice(allocator, " }");
    try buf.appendSlice(allocator, "\n.survivor { padding(12); }");

    var parsed = try parseStylesheet(allocator, buf.items, null);
    defer parsed.deinit();

    var has_depth_warn = false;
    for (parsed.diagnostics) |d| {
        if (std.mem.indexOf(u8, d.message, "nesting depth") != null) has_depth_warn = true;
    }
    try std.testing.expect(has_depth_warn);

    var has_survivor = false;
    for (parsed.items) |it| {
        if (it == .style_rule and it.style_rule.statements.len == 1 and
            it.style_rule.statements[0] == .modifier and
            std.mem.eql(u8, it.style_rule.statements[0].modifier, "padding(12)"))
        {
            has_survivor = true;
        }
    }
    try std.testing.expect(has_survivor);
}

test "end-to-end @import and @font-face unsafe URL rejection and font weight range parsing" {
    const allocator = std.testing.allocator;
    const css =
        \\@import url("javascript:alert(1)");
        \\@import url("vbscript:msgbox(1)");
        \\@import url("file:///etc/passwd");
        \\@import url("data:text/vss;base64,LmEge30=");
        \\@font-face { font-family: "EvilJS"; src: url("javascript:alert(1)"); }
        \\@font-face { font-family: "EvilVB"; src: url("vbscript:evil()"); }
        \\@font-face { font-family: "RemoteFile"; src: url("file:///etc/passwd"); }
        \\@font-face {
        \\  font-family: "SafeFont";
        \\  src: url("javascript:bad()"), url("../fonts/Safe.ttf") format("truetype");
        \\  font-weight: 600 800;
        \\  font-style: oblique 12deg;
        \\  font-display: optional;
        \\}
    ;
    var parsed = try parseStylesheet(allocator, css, "https://app.example.com/styles/app.vss");
    defer parsed.deinit();

    var import_count: usize = 0;
    for (parsed.items) |it| if (it == .import_rule) {
        import_count += 1;
    };
    try std.testing.expectEqual(@as(usize, 0), import_count);
    try std.testing.expectEqual(@as(usize, 1), parsed.font_faces.len);
    try std.testing.expectEqualStrings("SafeFont", parsed.font_faces[0].family);
    try std.testing.expectEqualStrings("https://app.example.com/fonts/Safe.ttf", parsed.font_faces[0].src_url.?);
    try std.testing.expectEqual(@as(u16, 600), parsed.font_faces[0].weight);
    try std.testing.expectEqual(types.FontStyle.oblique, parsed.font_faces[0].style);
    try std.testing.expectEqual(types.FontDisplay.optional, parsed.font_faces[0].display);
    try std.testing.expect(parsed.diagnostics.len >= 7);
}

test "error recovery and §6.1 brace disambiguation preserve valid subsequent rules" {
    const allocator = std.testing.allocator;
    const css =
        \\@unknown-statement foo bar;
        \\@keyframes pulse { 0% { opacity(0); } 100% { opacity(1); } }
        \\[unclosed-selector { padding(999); }
        \\VStack >> Text { opacity(0); }
        \\.unclosed { padding((16); }
        \\.ok {
        \\  padding(16));
        \\  customData({alpha: 1, nested: [2, {beta: 3}]});
        \\  tag([{key: "v"}]);
        \\  padding(12);
        \\}
    ;
    var parsed = try parseStylesheet(allocator, css, null);
    defer parsed.deinit();

    try std.testing.expect(parsed.diagnostics.len >= 4);
    try std.testing.expectEqual(@as(usize, 1), parsed.items.len);
    const rule = parsed.items[0].style_rule;
    try std.testing.expectEqual(@as(usize, 3), rule.statements.len);
    try std.testing.expectEqualStrings("customData({alpha: 1, nested: [2, {beta: 3}]})", rule.statements[0].modifier);
    try std.testing.expectEqualStrings("tag([{key: \"v\"}])", rule.statements[1].modifier);
    try std.testing.expectEqualStrings("padding(12)", rule.statements[2].modifier);
}

test "v0.3.0 DoS & URL hardening: SupportsParser depth cap, & nesting selector cap, and data:/scheme/base URL checks" {
    const allocator = std.testing.allocator;

    // 1. SupportsParser deep parenthesis & modifier(...) nesting (>64) rejected cleanly without stack overflow
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var deep_parens: std.ArrayList(u8) = .empty;
        defer deep_parens.deinit(allocator);
        for (0..80) |_| try deep_parens.append(allocator, '(');
        try deep_parens.appendSlice(allocator, "padding(12)");
        for (0..80) |_| try deep_parens.append(allocator, ')');
        const cond1 = try parseSupportsCondition(arena.allocator(), deep_parens.items, false);
        try std.testing.expect(cond1 == .invalid);

        var deep_mod: std.ArrayList(u8) = .empty;
        defer deep_mod.deinit(allocator);
        for (0..80) |_| try deep_mod.appendSlice(allocator, "modifier(");
        try deep_mod.appendSlice(allocator, "padding");
        for (0..80) |_| try deep_mod.append(allocator, ')');
        const cond2 = try parseSupportsCondition(arena.allocator(), deep_mod.items, false);
        try std.testing.expect(cond2 == .invalid);
    }

    // 2. `& &` CSS nesting blowup capped cleanly at MAX_EXPANDED_SELECTORS_PER_RULE (128)
    {
        // 4 comma parents with 8 nested `& &` levels -> 4 * 2^8 = 1024 > 128 -> skipped with diagnostic!
        const bomb_css =
            \\A, B, C, D {
            \\  & & { & & { & & { & & { & & { & & { & & { & & { padding(1); } } } } } } } }
            \\  Text { padding(8); }
            \\}
        ;
        var parsed = try parseStylesheet(allocator, bomb_css, null);
        defer parsed.deinit();
        var saw_cap_diag = false;
        for (parsed.diagnostics) |d| {
            if (std.mem.indexOf(u8, d.message, "128") != null) saw_cap_diag = true;
        }
        try std.testing.expect(saw_cap_diag);
    }

    // 3. URL hardening: reject data:text/html & data:image/svg+xml, allow data:image/png & data:font/woff2,
    //    reject relative URL against non-http(s) base (javascript:), reject >64-byte schemes!
    {
        try std.testing.expect((try resolveAndSanitizeUrlEx(allocator, "data:text/html,<script>alert(1)</script>", null, true)) == null);
        try std.testing.expect((try resolveAndSanitizeUrlEx(allocator, "data:image/svg+xml,<svg/>", null, true)) == null);

        const ok_png = (try resolveAndSanitizeUrlEx(allocator, "data:image/png;base64,iVBOR", null, true)).?;
        defer allocator.free(ok_png);
        try std.testing.expectEqualStrings("data:image/png;base64,iVBOR", ok_png);

        const ok_font = (try resolveAndSanitizeUrlEx(allocator, "data:font/woff2;base64,AAAA", null, true)).?;
        defer allocator.free(ok_font);
        try std.testing.expectEqualStrings("data:font/woff2;base64,AAAA", ok_font);

        // Relative URL against non-http(s) base (javascript:) rejected!
        try std.testing.expect((try resolveAndSanitizeUrlEx(allocator, "styles/app.vss", "javascript:alert(1)", false)) == null);

        // >64-byte scheme rejected!
        const long_scheme = "a" ** 70 ++ ":payload";
        try std.testing.expect((try resolveAndSanitizeUrlEx(allocator, long_scheme, null, false)) == null);
    }
}
