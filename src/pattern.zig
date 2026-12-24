//! The attribute `pattern`: a regular expression of JavaScript with the flag `v`, which has to fit the whole text.
//!
//! The matcher reads the text once and follows every way through the pattern at the same time. So no pattern can take
//! exponential time, and a limit for the steps ends the others. It does not know `\1`, `(?<=…)`, `\q{…}`, flags in a group,
//! and properties other than the general category. A real engine has all of them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const unicode = @import("unicode.zig");

const MAX_INSTRUCTIONS: usize = 20_000;
const MAX_NESTING: usize = 100;
const MAX_SOURCE_BYTES: usize = 50_000;
/// `{1,1000000000}` is a valid repetition, but nobody can keep a copy for each time.
const MAX_REPETITIONS: u32 = 1000;

pub const Error = Allocator.Error || error{
    /// The page has made a mistake, or this engine does not know it.
    Unreadable,
    TooLong,
};

const Range = struct { first: u21, last: u21 };

/// Every jump is relative to its own place, so that a repetition can copy what it repeats.
const Instruction = union(enum) {
    /// One character in one of these ranges, which are in order
    character: []const Range,
    jump: i32,
    /// Goes on at both places.
    split: [2]i32,
    text_start,
    text_end,
    word_edge,
    no_word_edge,
    /// `(?=…)` or `(?!…)`. What it looks for comes next and has this length.
    look: struct { length: u32, is_negative: bool },
    found,
};

pub const Pattern = struct {
    instructions: []const Instruction,

    /// `arena` keeps everything that belongs to the pattern. `steps` counts down, and is 0 if there were not enough.
    pub fn compile(arena: Allocator, source: []const u8, steps: *usize) Error!Pattern {
        if (source.len > MAX_SOURCE_BYTES) return error.TooLong;
        var parser = Parser{ .arena = arena, .source = try decode(arena, source), .steps = steps };
        try parser.alternatives();
        if (parser.pos < parser.source.len) return error.Unreadable;
        try parser.emit(.found);
        return .{ .instructions = parser.program.items };
    }

    /// `steps` counts down. An error says that it has reached 0.
    pub fn matches(self: Pattern, allocator: Allocator, text: []const u8, steps: *usize) (Allocator.Error || error{TooManySteps})!bool {
        if (text.len > steps.*) return error.TooManySteps;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var matcher = Matcher{
            .arena = arena.allocator(),
            .instructions = self.instructions,
            .text = try decode(arena.allocator(), text),
            .steps = steps,
        };
        return matcher.run(0, 0, true);
    }
};

/// The patterns of a page. Each one is read only once, because many controls can have the same.
pub const Patterns = struct {
    arena: std.heap.ArenaAllocator,
    /// Null if it cannot be read
    known: std.StringHashMapUnmanaged(?Pattern) = .empty,
    /// For all controls together, so that a page with thousands of them stays fast.
    steps: usize = MAX_STEPS,

    const MAX_STEPS: usize = 20_000_000;
    const MAX_STEPS_FOR_ONE: usize = 1_000_000;
    const MAX_KNOWN: u32 = 200;
    const MAX_BYTES: usize = 8 * 1024 * 1024;

    const CheckError = Allocator.Error || error{TooManySteps};

    pub fn init(allocator: Allocator) Patterns {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *Patterns) void {
        self.arena.deinit();
    }

    /// Before the next checks
    pub fn refill(self: *Patterns) void {
        self.steps = MAX_STEPS;
    }

    pub fn isReadable(self: *Patterns, source: []const u8) Allocator.Error!bool {
        const pattern = self.get(source) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Nobody knows, because the others have needed all steps.
            error.TooManySteps => return true,
        };
        return pattern != null;
    }

    /// Whether the pattern fits the whole text. One that cannot be read counts as missing.
    pub fn fits(self: *Patterns, source: []const u8, text: []const u8) CheckError!bool {
        const pattern = try self.get(source) orelse return true;
        const allowed: usize = @min(self.steps, MAX_STEPS_FOR_ONE);
        var left = allowed;
        defer self.steps -= allowed - left;
        return pattern.matches(self.arena.child_allocator, text, &left);
    }

    fn get(self: *Patterns, source: []const u8) CheckError!?Pattern {
        if (source.len > MAX_SOURCE_BYTES) return null;
        if (self.known.get(source)) |pattern| return pattern;
        if (self.known.count() == MAX_KNOWN or self.arena.queryCapacity() > MAX_BYTES) {
            self.known = .empty;
            _ = self.arena.reset(.free_all);
        }
        const allocator = self.arena.allocator();
        const allowed: usize = @min(self.steps, MAX_STEPS_FOR_ONE);
        var left = allowed;
        defer self.steps -= allowed - left;
        const pattern: ?Pattern = Pattern.compile(allocator, source, &left) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unreadable, error.TooLong => null,
        };
        if (left == 0 and allowed < MAX_STEPS_FOR_ONE) return error.TooManySteps;
        try self.known.put(allocator, try allocator.dupe(u8, source), pattern);
        return pattern;
    }
};

/// Text that is no UTF-8 cannot come here, because every page and every message is checked.
fn decode(arena: Allocator, text: []const u8) Allocator.Error![]const u21 {
    var characters: std.ArrayList(u21) = try .initCapacity(arena, text.len);
    var view = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (view.nextCodepoint()) |character| characters.appendAssumeCapacity(character);
    return characters.items;
}

// ============================================================================
// Matching
// ============================================================================

const Matcher = struct {
    arena: Allocator,
    instructions: []const Instruction,
    text: []const u21,
    steps: *usize,
    /// What a `(?=…)` has found at a place in the text, so that it looks there only once
    looks: std.AutoHashMapUnmanaged([2]usize, bool) = .empty,

    const RunError = Allocator.Error || error{TooManySteps};

    /// All places in the pattern that a part of the text can lead to
    const Places = struct {
        list: std.ArrayList(u32) = .empty,
        /// The number of the last step in which a place was added
        added: []usize,
        /// Whether one of them is the end of the pattern
        is_found: bool = false,
    };

    fn run(self: *Matcher, start: usize, start_pos: usize, is_whole_text: bool) RunError!bool {
        // Also a limit for the memory, because a `(?=…)` can run at every place of the text.
        try self.spend(self.instructions.len);
        var now = Places{ .added = try self.arena.alloc(usize, self.instructions.len) };
        var next = Places{ .added = try self.arena.alloc(usize, self.instructions.len) };
        @memset(now.added, std.math.maxInt(usize));
        @memset(next.added, std.math.maxInt(usize));
        try self.follow(&now, start, start_pos);
        var pos = start_pos;
        while (true) : (pos += 1) {
            if (now.is_found and (!is_whole_text or pos == self.text.len)) return true;
            if (pos == self.text.len or now.list.items.len == 0) return false;
            next.list.clearRetainingCapacity();
            next.is_found = false;
            for (now.list.items) |place| {
                try self.spend(1);
                if (contains(self.instructions[place].character, self.text[pos])) try self.follow(&next, place + 1, pos + 1);
            }
            std.mem.swap(Places, &now, &next);
        }
    }

    fn spend(self: *Matcher, steps: usize) error{TooManySteps}!void {
        self.steps.* -|= steps;
        if (self.steps.* == 0) return error.TooManySteps;
    }

    /// Adds each place that needs a character next, if the pattern can get from `start` to there without one.
    fn follow(self: *Matcher, places: *Places, start: usize, pos: usize) RunError!void {
        var stack: std.ArrayList(usize) = .empty;
        defer stack.deinit(self.arena);
        try stack.append(self.arena, start);
        while (stack.pop()) |place| {
            if (places.added[place] == pos) continue;
            places.added[place] = pos;
            try self.spend(1);
            switch (self.instructions[place]) {
                .character => try places.list.append(self.arena, @intCast(place)),
                .jump => |distance| try stack.append(self.arena, target(place, distance)),
                .split => |distances| for (distances) |distance| try stack.append(self.arena, target(place, distance)),
                .text_start => if (pos == 0) try stack.append(self.arena, place + 1),
                .text_end => if (pos == self.text.len) try stack.append(self.arena, place + 1),
                .word_edge => if (self.isWordEdge(pos)) try stack.append(self.arena, place + 1),
                .no_word_edge => if (!self.isWordEdge(pos)) try stack.append(self.arena, place + 1),
                .look => |look| {
                    const key = .{ place, pos };
                    const is_there = self.looks.get(key) orelse blk: {
                        const answer = try self.run(place + 1, pos, false);
                        try self.looks.put(self.arena, key, answer);
                        break :blk answer;
                    };
                    if (is_there != look.is_negative) try stack.append(self.arena, place + 1 + look.length);
                },
                .found => places.is_found = true,
            }
        }
    }

    fn target(place: usize, distance: i32) usize {
        return @intCast(@as(i64, @intCast(place)) + distance);
    }

    fn isWordEdge(self: *const Matcher, pos: usize) bool {
        const before = pos > 0 and contains(word, self.text[pos - 1]);
        const after = pos < self.text.len and contains(word, self.text[pos]);
        return before != after;
    }
};

fn contains(ranges: []const Range, character: u21) bool {
    const next = std.sort.partitionPoint(Range, ranges, character, struct {
        fn endsBefore(wanted: u21, range: Range) bool {
            return range.last < wanted;
        }
    }.endsBefore);
    return next < ranges.len and ranges[next].first <= character;
}

// ============================================================================
// Reading
// ============================================================================

const Parser = struct {
    arena: Allocator,
    source: []const u21,
    pos: usize = 0,
    program: std.ArrayList(Instruction) = .empty,
    nesting: usize = 0,
    steps: *usize,

    /// Each copy counts, because a short pattern can ask for very many of them.
    fn spend(self: *Parser, steps: usize) Error!void {
        self.steps.* -|= steps;
        if (self.steps.* == 0) return error.TooLong;
    }

    fn emit(self: *Parser, instruction: Instruction) Error!void {
        try self.spend(1);
        if (self.program.items.len == MAX_INSTRUCTIONS) return error.TooLong;
        try self.program.append(self.arena, instruction);
    }

    fn peek(self: *const Parser) ?u21 {
        return if (self.pos < self.source.len) self.source[self.pos] else null;
    }

    fn next(self: *Parser) Error!u21 {
        const character = self.peek() orelse return error.Unreadable;
        self.pos += 1;
        return character;
    }

    /// Skips `text` if it comes next.
    fn skip(self: *Parser, text: []const u8) bool {
        if (self.source.len - self.pos < text.len) return false;
        for (text, self.source[self.pos..][0..text.len]) |wanted, found| if (wanted != found) return false;
        self.pos += text.len;
        return true;
    }

    fn enter(self: *Parser) Error!void {
        self.nesting += 1;
        if (self.nesting > MAX_NESTING) return error.TooLong;
    }

    /// `a|b|c`
    fn alternatives(self: *Parser) Error!void {
        try self.enter();
        defer self.nesting -= 1;
        // The place of each jump from the end of an alternative to the end of all
        var ends: std.ArrayList(usize) = .empty;
        var start = self.program.items.len;
        try self.sequence();
        while (self.skip("|")) {
            // The first one has to begin with a split, so it moves.
            const alternative = try self.take(start);
            try self.emit(.{ .split = .{ 1, @intCast(alternative.len + 2) } });
            try self.append(alternative);
            try ends.append(self.arena, self.program.items.len);
            try self.emit(.{ .jump = 0 });
            start = self.program.items.len;
            try self.sequence();
        }
        for (ends.items) |place| self.program.items[place].jump = @intCast(self.program.items.len - place);
    }

    /// Cuts off everything from `start` on, to put it somewhere else.
    fn take(self: *Parser, start: usize) Error![]const Instruction {
        try self.spend(self.program.items.len - start);
        const instructions = try self.arena.dupe(Instruction, self.program.items[start..]);
        self.program.shrinkRetainingCapacity(start);
        return instructions;
    }

    fn append(self: *Parser, instructions: []const Instruction) Error!void {
        try self.spend(instructions.len);
        if (self.program.items.len + instructions.len > MAX_INSTRUCTIONS) return error.TooLong;
        try self.program.appendSlice(self.arena, instructions);
    }

    fn sequence(self: *Parser) Error!void {
        while (self.peek()) |character| {
            if (character == '|' or character == ')') return;
            const start = self.program.items.len;
            const can_repeat = try self.term();
            const repetition = try self.quantifier() orelse continue;
            if (!can_repeat) return error.Unreadable;
            try self.repeat(try self.take(start), repetition);
        }
    }

    /// Returns false for what cannot be repeated, such as `^`.
    fn term(self: *Parser) Error!bool {
        const character = try self.next();
        switch (character) {
            '^' => try self.emit(.text_start),
            '$' => try self.emit(.text_end),
            '(' => return self.group(),
            '[' => try self.emit(.{ .character = try self.class() }),
            '.' => try self.emit(.{ .character = try self.inverted(line_ends) }),
            '\\' => switch (self.peek() orelse return error.Unreadable) {
                'b', 'B' => {
                    self.pos += 1;
                    try self.emit(if (self.source[self.pos - 1] == 'b') .word_edge else .no_word_edge);
                    return false;
                },
                else => try self.emit(.{ .character = try self.escape() }),
            },
            '*', '+', '?', '{', '}', ']', ')', '|' => return error.Unreadable,
            else => try self.emit(.{ .character = try self.one(character) }),
        }
        return character != '^' and character != '$';
    }

    fn group(self: *Parser) Error!bool {
        var look: ?bool = null;
        if (self.skip("?")) {
            if (self.skip("=")) {
                look = false;
            } else if (self.skip("!")) {
                look = true;
            } else if (self.skip("<")) {
                // `(?<name>…)`, but not `(?<=…)`
                const start = self.pos;
                while (try self.next() != '>') if (!contains(word, self.source[self.pos - 1])) return error.Unreadable;
                if (self.pos - start < 2) return error.Unreadable;
            } else if (!self.skip(":")) return error.Unreadable;
        }
        const place = self.program.items.len;
        if (look) |is_negative| try self.emit(.{ .look = .{ .length = 0, .is_negative = is_negative } });
        try self.alternatives();
        if (!self.skip(")")) return error.Unreadable;
        if (look == null) return true;
        try self.emit(.found);
        self.program.items[place].look.length = @intCast(self.program.items.len - place - 1);
        return false;
    }

    const Repetition = struct { least: u32, most: ?u32 };

    fn quantifier(self: *Parser) Error!?Repetition {
        const repetition: Repetition = switch (self.peek() orelse return null) {
            '*' => .{ .least = 0, .most = null },
            '+' => .{ .least = 1, .most = null },
            '?' => .{ .least = 0, .most = 1 },
            '{' => blk: {
                self.pos += 1;
                const least = try self.number();
                const most: ?u32 = if (!self.skip(",")) least else if (self.peek() == '}') null else try self.number();
                if (self.peek() != '}' or least > most orelse least) return error.Unreadable;
                break :blk .{ .least = least, .most = most };
            },
            else => return null,
        };
        self.pos += 1;
        // `*?` prefers a shorter part of the text. That makes no difference here.
        _ = self.skip("?");
        return repetition;
    }

    fn number(self: *Parser) Error!u32 {
        const start = self.pos;
        var result: u32 = 0;
        while (self.peek()) |digit| : (self.pos += 1) {
            if (digit < '0' or digit > '9') break;
            result = result *| 10 +| (digit - '0');
        }
        return if (self.pos > start) result else error.Unreadable;
    }

    fn repeat(self: *Parser, part: []const Instruction, repetition: Repetition) Error!void {
        if (@max(repetition.least, repetition.most orelse 0) > MAX_REPETITIONS and part.len > 0) return error.TooLong;
        const length: i32 = @intCast(part.len);
        for (0..@min(repetition.least, MAX_REPETITIONS)) |_| try self.append(part);
        const most = repetition.most orelse {
            try self.emit(.{ .split = .{ 1, length + 2 } });
            try self.append(part);
            return self.emit(.{ .jump = -(length + 1) });
        };
        // `a{0,3}` is `(a(a(a)?)?)?`.
        const optional: i32 = @intCast(@min(most, MAX_REPETITIONS) - @min(repetition.least, MAX_REPETITIONS));
        for (0..@intCast(optional)) |i| {
            try self.emit(.{ .split = .{ 1, (optional - @as(i32, @intCast(i))) * (length + 1) } });
            try self.append(part);
        }
    }

    // --- Characters

    fn one(self: *Parser, character: u21) Error![]const Range {
        return self.arena.dupe(Range, &.{.{ .first = character, .last = character }});
    }

    /// What comes after a `\`, inside of `[…]` and outside
    fn escape(self: *Parser) Error![]const Range {
        const character = try self.next();
        return switch (character) {
            'd' => digits,
            'D' => self.inverted(digits),
            'w' => word,
            'W' => self.inverted(word),
            's' => self.spaces(),
            'S' => self.inverted(try self.spaces()),
            'p' => self.property(),
            'P' => self.inverted(try self.property()),
            else => self.one(try self.escapedCharacter(character)),
        };
    }

    fn escapedCharacter(self: *Parser, character: u21) Error!u21 {
        return switch (character) {
            'f' => 0x0C,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'v' => 0x0B,
            '0' => if (self.peek()) |digit| (if (digit >= '0' and digit <= '9') error.Unreadable else 0) else 0,
            'c' => switch (try self.next()) {
                'a'...'z', 'A'...'Z' => self.source[self.pos - 1] % 32,
                else => error.Unreadable,
            },
            'x' => self.hex(2),
            'u' => {
                if (self.skip("{")) {
                    var result: u21 = 0;
                    const start = self.pos;
                    while (!self.skip("}")) result = std.math.cast(u21, @as(u32, result) * 16 + try self.hex(1)) orelse return error.Unreadable;
                    return if (self.pos - start < 2 or result > 0x10FFFF) error.Unreadable else result;
                }
                const first = try self.hex(4);
                const end = self.pos;
                if (first >= 0xD800 and first <= 0xDBFF and self.skip("\\u")) {
                    const second = self.hex(4) catch 0;
                    if (second >= 0xDC00 and second <= 0xDFFF) return 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00);
                    self.pos = end;
                }
                return first;
            },
            '^', '$', '\\', '.', '*', '+', '?', '(', ')', '[', ']', '{', '}', '|', '/' => character,
            else => error.Unreadable,
        };
    }

    fn hex(self: *Parser, count: usize) Error!u21 {
        var result: u21 = 0;
        for (0..count) |_| {
            const digit = std.math.cast(u8, try self.next()) orelse return error.Unreadable;
            result = result * 16 + (std.fmt.charToDigit(digit, 16) catch return error.Unreadable);
        }
        return result;
    }

    /// `\p{Lu}`, `\p{Letter}` or `\p{gc=L}`
    fn property(self: *Parser) Error![]const Range {
        if (!self.skip("{")) return error.Unreadable;
        var buffer: [48]u8 = undefined;
        var length: usize = 0;
        while (!self.skip("}")) : (length += 1) {
            if (length == buffer.len) return error.Unreadable;
            buffer[length] = std.math.cast(u8, try self.next()) orelse return error.Unreadable;
        }
        var name: []const u8 = buffer[0..length];
        for ([_][]const u8{ "gc=", "General_Category=" }) |start| {
            if (std.mem.startsWith(u8, name, start)) name = name[start.len..];
        }
        if (name.len == length) {
            if (std.mem.eql(u8, name, "Any")) return self.inverted(&.{});
            if (std.mem.eql(u8, name, "ASCII")) return self.arena.dupe(Range, &.{.{ .first = 0, .last = 0x7F }});
        }
        for (category_names) |entry| if (std.mem.eql(u8, name, entry[1])) {
            name = entry[0];
        };

        try self.spend(unicode.run_count);
        var ranges: std.ArrayList(Range) = .empty;
        for (0..unicode.run_count) |i| {
            const run = unicode.run(i);
            const category = @tagName(run.category);
            const fits = std.mem.eql(u8, category, name) or (name.len == 1 and category[0] == name[0]) or
                (std.mem.eql(u8, name, "LC") and @intFromEnum(run.category) <= @intFromEnum(unicode.Category.Lt));
            if (fits) try ranges.append(self.arena, .{ .first = run.first, .last = run.last });
        }
        return if (ranges.items.len > 0) ranges.items else error.Unreadable;
    }

    fn spaces(self: *Parser) Error![]const Range {
        return self.arena.dupe(Range, &.{
            .{ .first = 0x09, .last = 0x0D },     .{ .first = ' ', .last = ' ' },       .{ .first = 0xA0, .last = 0xA0 },
            .{ .first = 0x1680, .last = 0x1680 }, .{ .first = 0x2000, .last = 0x200A }, .{ .first = 0x2028, .last = 0x2029 },
            .{ .first = 0x202F, .last = 0x202F }, .{ .first = 0x205F, .last = 0x205F }, .{ .first = 0x3000, .last = 0x3000 },
            .{ .first = 0xFEFF, .last = 0xFEFF },
        });
    }

    // --- Classes

    /// `[…]`, after the first bracket
    fn class(self: *Parser) Error![]const Range {
        try self.enter();
        defer self.nesting -= 1;
        const is_inverted = self.skip("^");
        const ranges = try self.classContent();
        return if (is_inverted) self.inverted(ranges) else ranges;
    }

    fn classContent(self: *Parser) Error![]const Range {
        if (self.skip("]")) return &.{};
        const first = try self.classPart();
        var all: std.ArrayList(Range) = .empty;
        try all.appendSlice(self.arena, first.ranges);
        var is_first = true;
        while (!self.skip("]")) : (is_first = false) {
            const is_common = self.skip("&&");
            if (is_common or self.skip("--")) {
                // These two cannot stand next to anything else.
                if (!is_first or first.is_range) return error.Unreadable;
                var ranges = first.ranges;
                while (true) {
                    const other = try self.classPart();
                    if (other.is_range) return error.Unreadable;
                    ranges = try self.inCommon(ranges, if (is_common) other.ranges else try self.inverted(other.ranges));
                    if (self.skip("]")) return ranges;
                    if (!self.skip(if (is_common) "&&" else "--")) return error.Unreadable;
                }
            }
            const part = try self.classPart();
            try all.appendSlice(self.arena, part.ranges);
        }
        return self.inOrder(all.items);
    }

    /// One character, a range such as `a-z`, or a class of its own
    fn classPart(self: *Parser) Error!struct { ranges: []const Range, is_range: bool } {
        if (self.skip("[")) return .{ .ranges = try self.class(), .is_range = false };
        if (self.peek() == '\\' and self.pos + 1 < self.source.len) switch (self.source[self.pos + 1]) {
            'd', 'D', 'w', 'W', 's', 'S', 'p', 'P' => {
                self.pos += 1;
                return .{ .ranges = try self.escape(), .is_range = false };
            },
            else => {},
        };
        const first = try self.classCharacter();
        if (self.peek() != '-' or (self.pos + 1 < self.source.len and self.source[self.pos + 1] == '-')) {
            return .{ .ranges = try self.one(first), .is_range = false };
        }
        self.pos += 1;
        const last = try self.classCharacter();
        if (last < first) return error.Unreadable;
        return .{ .ranges = try self.arena.dupe(Range, &.{.{ .first = first, .last = last }}), .is_range = true };
    }

    fn classCharacter(self: *Parser) Error!u21 {
        const character = try self.next();
        switch (character) {
            '\\' => {
                const escaped = try self.next();
                return switch (escaped) {
                    'b' => 0x08,
                    '&', '-', '!', '#', '%', ',', ':', ';', '<', '=', '>', '@', '`', '~' => escaped,
                    else => self.escapedCharacter(escaped),
                };
            },
            '(', ')', '[', ']', '{', '}', '/', '-', '|' => return error.Unreadable,
            // `v` keeps these for later when they come twice.
            '&', '!', '#', '$', '%', '*', '+', ',', '.', ':', ';', '<', '=', '>', '?', '@', '^', '`', '~' => {
                if (self.peek() == character) return error.Unreadable;
                return character;
            },
            else => return character,
        }
    }

    /// Also joins those that touch each other.
    fn inOrder(self: *Parser, ranges: []Range) Error![]const Range {
        try self.spend(ranges.len);
        std.mem.sort(Range, ranges, {}, struct {
            fn isBefore(_: void, x: Range, y: Range) bool {
                return x.first < y.first;
            }
        }.isBefore);
        var count: usize = 0;
        for (ranges) |range| {
            if (count > 0 and range.first <= @as(u32, ranges[count - 1].last) + 1) {
                ranges[count - 1].last = @max(ranges[count - 1].last, range.last);
                continue;
            }
            ranges[count] = range;
            count += 1;
        }
        return ranges[0..count];
    }

    fn inverted(self: *Parser, ranges: []const Range) Error![]const Range {
        try self.spend(ranges.len + 1);
        var result: std.ArrayList(Range) = .empty;
        var first: u32 = 0;
        for (ranges) |range| {
            if (range.first > first) try result.append(self.arena, .{ .first = @intCast(first), .last = range.first - 1 });
            first = @as(u32, range.last) + 1;
        }
        if (first <= 0x10FFFF) try result.append(self.arena, .{ .first = @intCast(first), .last = 0x10FFFF });
        return result.items;
    }

    fn inCommon(self: *Parser, a: []const Range, b: []const Range) Error![]const Range {
        const neither = try std.mem.concat(self.arena, Range, &.{ try self.inverted(a), try self.inverted(b) });
        return self.inverted(try self.inOrder(neither));
    }
};

const digits: []const Range = &.{.{ .first = '0', .last = '9' }};
const word: []const Range = &.{ .{ .first = '0', .last = '9' }, .{ .first = 'A', .last = 'Z' }, .{ .first = '_', .last = '_' }, .{ .first = 'a', .last = 'z' } };
const line_ends: []const Range = &.{ .{ .first = '\n', .last = '\n' }, .{ .first = '\r', .last = '\r' }, .{ .first = 0x2028, .last = 0x2029 } };

const category_names = [_][2][]const u8{
    .{ "L", "Letter" },                 .{ "Lu", "Uppercase_Letter" },  .{ "Ll", "Lowercase_Letter" },  .{ "Lt", "Titlecase_Letter" },
    .{ "LC", "Cased_Letter" },          .{ "Lm", "Modifier_Letter" },   .{ "Lo", "Other_Letter" },      .{ "M", "Mark" },
    .{ "Mn", "Nonspacing_Mark" },       .{ "Mc", "Spacing_Mark" },      .{ "Me", "Enclosing_Mark" },    .{ "N", "Number" },
    .{ "Nd", "Decimal_Number" },        .{ "Nl", "Letter_Number" },     .{ "No", "Other_Number" },      .{ "P", "Punctuation" },
    .{ "Pc", "Connector_Punctuation" }, .{ "Pd", "Dash_Punctuation" },  .{ "Ps", "Open_Punctuation" },  .{ "Pe", "Close_Punctuation" },
    .{ "Pi", "Initial_Punctuation" },   .{ "Pf", "Final_Punctuation" }, .{ "Po", "Other_Punctuation" }, .{ "S", "Symbol" },
    .{ "Sm", "Math_Symbol" },           .{ "Sc", "Currency_Symbol" },   .{ "Sk", "Modifier_Symbol" },   .{ "So", "Other_Symbol" },
    .{ "Z", "Separator" },              .{ "Zs", "Space_Separator" },   .{ "Zl", "Line_Separator" },    .{ "Zp", "Paragraph_Separator" },
    .{ "C", "Other" },                  .{ "Cc", "Control" },           .{ "Cf", "Format" },            .{ "Cs", "Surrogate" },
    .{ "Co", "Private_Use" },           .{ "Cn", "Unassigned" },
};

// ============================================================================
// Tests
// ============================================================================

fn compileForTest(arena: Allocator, source: []const u8) Error!Pattern {
    var steps: usize = Patterns.MAX_STEPS_FOR_ONE;
    return Pattern.compile(arena, source, &steps);
}

test "a pattern has to fit the whole text" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { []const u8, []const []const u8, []const []const u8 }{
        .{ "", &.{""}, &.{"a"} },
        .{ "cat", &.{"cat"}, &.{ "", "cats", "a cat", "Cat" } },
        .{ "cat|dog", &.{ "cat", "dog" }, &.{ "catdog", "cats", "ca" } },
        .{ "a||b", &.{ "a", "", "b" }, &.{"ab"} },
        .{ "[0-9]{4}", &.{"1234"}, &.{ "123", "12345", "12a4" } },
        .{ "\\d{2,3}", &.{ "12", "123" }, &.{ "1", "1234" } },
        .{ "a{2,}", &.{ "aa", "aaaaa" }, &.{"a"} },
        .{ "a{0}b", &.{"b"}, &.{"ab"} },
        .{ "a*b+c?", &.{ "b", "aabbc" }, &.{ "a", "ac", "abcc" } },
        .{ "a*?b+?c??", &.{ "b", "aabbc" }, &.{"ac"} },
        .{ "(ab)+", &.{ "ab", "abab" }, &.{ "", "aba" } },
        .{ "(?:a|b(?<rest>c|d))*", &.{ "", "abcbd" }, &.{ "b", "acd" } },
        .{ "(a*)*", &.{ "", "aaa" }, &.{"b"} },
        .{ "(a|b){2}", &.{ "ab", "bb" }, &.{ "a", "aba" } },
        .{ "^a$", &.{"a"}, &.{"^a$"} },
        .{ "a$b|^", &.{""}, &.{"ab"} },
        .{ ".+@example\\.com", &.{"ada@example.com"}, &.{ "@example.com", "ada@exampleXcom" } },
        .{ ".", &.{ "a", "é", "\u{1F600}" }, &.{ "", "\n", "\u{2028}", "ab" } },
        // A password with a digit, a small letter and no space
        .{ "(?=.*\\d)(?=.*[a-z])(?!.* ).{8,}", &.{"passw0rd"}, &.{ "password", "12345678", "pa ssw0rd", "passw0r" } },
        .{ "(?!cat).*", &.{ "dog", "a cat", "" }, &.{ "cat", "cats" } },
        .{ "a(?=b)", &.{}, &.{ "a", "ab" } },
        .{ "\\bcat\\b.*", &.{ "cat", "cat s" }, &.{"cats"} },
        .{ "a\\Bb", &.{"ab"}, &.{"a b"} },
        .{ "[a-c\\-_]+", &.{ "abc", "a-b_" }, &.{ "d", "" } },
        .{ "[^a-c]", &.{ "d", "ü" }, &.{ "a", "" } },
        .{ "[]", &.{}, &.{ "", "a" } },
        .{ "[^]", &.{ "a", "\n" }, &.{""} },
        .{ "[\\w.+]+", &.{"a_1.+"}, &.{ "ä", "-" } },
        .{ "[a-z--[aeiou]]+", &.{}, &.{} },
        .{ "[[a-z]--[aeiou]]+", &.{"xyz"}, &.{ "xaz", "X" } },
        .{ "[\\w&&\\d&&[1-5]]+", &.{"15"}, &.{ "16", "a" } },
        .{ "[\\p{L}--[a-c]]+", &.{ "dü", "Д" }, &.{ "a", "1" } },
        .{ "\\p{Lu}\\p{Ll}+", &.{ "Ada", "Ödön", "Женя" }, &.{ "ada", "ADA", "A1" } },
        .{ "\\p{Letter}\\p{gc=Nd}\\P{L}", &.{"a1!"}, &.{ "a1b", "11!" } },
        .{ "\\p{General_Category=Uppercase_Letter}\\p{ASCII}\\p{Any}\\p{LC}", &.{"Aa1b"}, &.{"Aä1b"} },
        .{ "\\s\\S", &.{ " a", "\u{A0}a" }, &.{ "aa", "  " } },
        .{ "\\x41\\u0042\\u{43}\\u{1F600}\\uD83D\\uDE00\\cJ\\0", &.{"ABC\u{1F600}\u{1F600}\n\x00"}, &.{} },
        .{ "\\/\\.\\(\\[\\{\\|", &.{"/.([{|"}, &.{} },
        .{ "[\\b\\]\\n]", &.{ "\x08", "]", "\n" }, &.{"b"} },
        .{ "a/b-c", &.{"a/b-c"}, &.{} },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        if (std.mem.eql(u8, case[0], "[a-z--[aeiou]]+")) {
            // A range cannot stand next to `--`.
            try std.testing.expectError(error.Unreadable, compileForTest(arena.allocator(), case[0]));
            continue;
        }
        const pattern = try compileForTest(arena.allocator(), case[0]);
        for ([_][]const []const u8{ case[1], case[2] }, [_]bool{ true, false }) |texts, expected| for (texts) |text| {
            errdefer std.debug.print("in \"{s}\"\n", .{text});
            var steps: usize = 100_000;
            try std.testing.expectEqual(expected, try pattern.matches(allocator, text, &steps));
        };
    }
}

test "a wrong pattern is refused, and so is one that is not known here" {
    const patterns = [_][]const u8{
        "(abc", "abc)",          "[abc",  "abc]",   "a{",          "a}",        "a{2",           "a{3,2}",  "{2}",     "*",      "+a",        "a**",               "^*",          "\\b+",  "(?=a)*", "[b-a]", "[a-\\d]",
        // Only the flag `v` refuses these.
        "[(]",  "[a-z0-9._-]",   "[&&]",  "[a||b]", "[+++]",       "[a&&b--c]", "[ab&&c]",       "\\-",     "\\e",     "\\_",    "\\u12",     "\\xg0",             "\\u{110000}", "\\u{}", "\\c1",   "\\01",  "\\",
        "[\\]", "\\p{Nonsense}", "\\p{}", "\\pL",   "\\p{gc=Any}",
        // Known in a real engine
        "(a)\\1",    "(?<a>.)\\k<a>", "(?<=a)b", "(?<!a)b", "(?i:a)", "[\\q{ab}]", "\\p{Script=Greek}", "(?<>a)",      "(?a)",
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (patterns) |source| {
        errdefer std.debug.print("{s}\n", .{source});
        try std.testing.expectError(error.Unreadable, compileForTest(arena.allocator(), source));
    }
    for ([_][]const u8{ "a{1001}", "((a{100}){100}){100}", "(" ** 200 ++ ")" ** 200, "[" ** 200 }) |source| {
        try std.testing.expectError(error.TooLong, compileForTest(arena.allocator(), source));
    }
    // Nothing is repeated.
    _ = try compileForTest(arena.allocator(), "(){1000000000}");
}

test "no pattern takes forever" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const text = "a" ** 5000 ++ "!";
    // These need 2^5000 steps in a matcher that tries one way after the other.
    for ([_][]const u8{ "(a+)+", "(a|a)*", "(a*)*b", "(a|aa)+", "(.*)(.*)(.*)x" }) |source| {
        const pattern = try compileForTest(arena.allocator(), source);
        var steps: usize = 1_000_000;
        try std.testing.expect(!(try pattern.matches(allocator, text, &steps)));
        try std.testing.expect(steps > 0);
    }
    const slow = try compileForTest(arena.allocator(), "((?=.*b)a|a)*");
    var steps: usize = 1_000_000;
    try std.testing.expectError(error.TooManySteps, slow.matches(allocator, text, &steps));
    try std.testing.expectEqual(0, steps);

    try std.testing.checkAllAllocationFailures(allocator, struct {
        fn run(failing: Allocator) !void {
            var own = std.heap.ArenaAllocator.init(failing);
            defer own.deinit();
            const pattern = try compileForTest(own.allocator(), "(?=.*\\p{Lu})([a-z]|[^\\d]){2,}");
            var left: usize = 1000;
            _ = try pattern.matches(failing, "Ada", &left);
        }
    }.run, .{});
}

test "reading patterns takes little time and memory" {
    const allocator = std.testing.allocator;
    // All signs that a name can have in Japan, and more
    var kanji: std.ArrayList(u8) = .empty;
    defer kanji.deinit(allocator);
    try kanji.append(allocator, '[');
    for (0..4000) |i| {
        var buffer: [4]u8 = undefined;
        try kanji.appendSlice(allocator, buffer[0..try std.unicode.utf8Encode(@intCast(0x4E00 + 2 * i), &buffer)]);
    }
    try kanji.appendSlice(allocator, "]+");
    const nested = "(" ** 90 ++ "(a{1000}){19}" ++ "){1}" ** 90;
    for ([_][]const u8{ kanji.items, "(([a-z0-9]{1,63}\\.){1,8}[a-z]{2,63};?){1,2}" }) |source| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        _ = try compileForTest(arena.allocator(), source);
        try std.testing.expect(arena.queryCapacity() < 2 * 1024 * 1024);
    }

    var patterns = Patterns.init(allocator);
    defer patterns.deinit();
    try std.testing.expect(try patterns.fits(kanji.items, "\u{4E00}\u{4E02}") and !try patterns.fits(kanji.items, "\u{4E01}"));
    try std.testing.expect(try patterns.isReadable("a") and !try patterns.isReadable("("));
    // Each of these is another one.
    for (0..15) |i| {
        var source: [nested.len + 1]u8 = undefined;
        try std.testing.expect(!try patterns.isReadable(try std.fmt.bufPrint(&source, "{s}{c}", .{ nested, @as(u8, @intCast('a' + i)) })));
        try std.testing.expect(patterns.arena.queryCapacity() < Patterns.MAX_BYTES + 24 * Patterns.MAX_STEPS_FOR_ONE);
    }
    // When all steps are gone, nobody knows anything about a new one.
    patterns.steps = 3;
    try std.testing.expect(try patterns.isReadable("(abc"));
    try std.testing.expectError(error.TooManySteps, patterns.fits("abcd", "abcd"));
    patterns.refill();
    try std.testing.expect(!try patterns.isReadable("(abc"));
    for (0..500) |i| {
        var source: [3]u8 = undefined;
        try std.testing.expect(try patterns.fits(try std.fmt.bufPrint(&source, "{d}", .{i}), "x") == false);
    }
    try std.testing.expect(patterns.known.count() <= Patterns.MAX_KNOWN);
}
