//! What the glyphs of a font look like: `glyf` with `loca` of TrueType, or `CFF`. See fonts.zig.
const std = @import("std");
const Allocator = std.mem.Allocator;
const fonts = @import("fonts.zig");
const Reader = fonts.Reader;
const Damaged = fonts.Damaged;
const Error = fonts.Error;
const get = fonts.get;
const put = fonts.put;

// ============================================================================
// TrueType
// ============================================================================

/// A program that draws a glyph goes down one level for each glyph in another one. This is the limit of HarfBuzz.
const MAX_LEVELS = 64;
/// How many points and parts a glyph can have together with all glyphs in it. Otherwise a small file could keep a program busy for hours.
const MAX_PARTS = 0xFFFF;

const has_long_arguments = 0x1;
const has_scale = 0x8;
const has_more = 0x20;
const has_two_scales = 0x40;
const has_matrix = 0x80;
const has_instructions = 0x100;

pub const Glyphs = struct {
    glyf: []const u8,
    /// Where each glyph begins. The last number is the end of the last one.
    places: []const u32,

    /// What `rewrite` finds out about the font as a whole. The table `maxp` says the same, but often wrongly.
    const Totals = struct { points: u32 = 0, contours: u32 = 0, parts: u32 = 0, levels: u32 = 0 };

    pub fn read(arena: Allocator, glyf: []const u8, loca: []const u8, glyph_count: u16, is_long: bool) Error!Glyphs {
        var reader = Reader{ .data = loca };
        const places = try arena.alloc(u32, @as(usize, glyph_count) + 1);
        var last: u32 = 0;
        for (places) |*place| {
            place.* = if (is_long) try reader.int(u32) else 2 * @as(u32, try reader.int(u16));
            if (place.* < last) return error.Damaged;
            last = place.*;
        }
        return .{ .glyf = glyf, .places = places };
    }

    fn of(self: *const Glyphs, glyph: usize) Damaged![]const u8 {
        const start, const end = .{ self.places[glyph], self.places[glyph + 1] };
        if (start == end) return "";
        if (end > self.glyf.len or end - start < 10) return error.Damaged;
        return self.glyf[start..end];
    }

    /// Changes the limits in `maxp` if they are too low, and in `hmtx` where a glyph begins if its box was wrong.
    pub fn rewrite(self: *const Glyphs, arena: Allocator, maxp: []u8, metrics: struct { table: []u8, count: usize }) Error!struct { glyf: []const u8, loca: []const u8, is_long: bool } {
        var out: std.ArrayList(u8) = .empty;
        const places = try arena.alloc(u32, self.places.len);
        const totals = try arena.alloc(?Totals, self.places.len - 1);
        @memset(totals, null);
        for (totals, 0..) |_, i| {
            places[i] = @intCast(out.items.len);
            const glyph = try self.of(i);
            if (glyph.len == 0) continue;
            const contours = get(i16, glyph, 0);
            const start = out.items.len;
            var box = [4]i16{ get(i16, glyph, 2), get(i16, glyph, 4), get(i16, glyph, 6), get(i16, glyph, 8) };
            // Some fonts have this for a glyph without a box.
            if (std.mem.eql(i16, &box, &.{ 32767, 32767, -32767, -32767 })) box = @splat(0);
            if (contours < -1 or box[0] > box[2] or box[1] > box[3]) return error.Damaged;
            if (contours == 0) continue;
            const left = box[0];
            var length: usize = 0;
            if (contours > 0) {
                length = try readOutline(glyph, &box, maxp);
            } else {
                length = try self.readParts(arena, glyph, null, maxp);
                const all = try self.totalsOf(arena, totals, @intCast(i));
                raise(maxp, 10, all.points);
                raise(maxp, 12, all.contours);
                raise(maxp, 30, all.levels);
            }
            try out.appendSlice(arena, glyph[0..length]);
            for (box, 0..) |edge, j| put(i16, out.items, start + 2 + 2 * j, edge);
            try out.appendNTimes(arena, 0, std.mem.alignForward(usize, length, 4) - length);
            if (box[0] != left) {
                // A program puts the glyph where this number says that its box begins.
                const at = if (i < metrics.count) 4 * i + 2 else 4 * metrics.count + 2 * (i - metrics.count);
                put(i16, metrics.table, at, std.math.lossyCast(i16, @as(i32, get(i16, metrics.table, at)) + box[0] - left));
            }
        }
        places[totals.len] = @intCast(out.items.len);
        // Some programs do not like an empty table.
        if (out.items.len == 0) try out.append(arena, 0);

        var loca: std.ArrayList(u8) = .empty;
        const is_long = places[totals.len] > 2 * 0xFFFF;
        for (places) |place| if (is_long) try fonts.append(u32, arena, &loca, place) else try fonts.append(u16, arena, &loca, @intCast(place / 2));
        return .{ .glyf = out.items, .loca = loca.items, .is_long = is_long };
    }

    /// Adds up a glyph that consists of others. `totals` has what is known already.
    fn totalsOf(self: *const Glyphs, arena: Allocator, totals: []?Totals, glyph: u16) Error!Totals {
        const Level = struct { glyph: u16, parts: []const u16, sum: Totals = .{ .levels = 1 } };
        var levels: std.ArrayList(Level) = .empty;
        defer levels.deinit(arena);
        var next = glyph;
        while (true) {
            // Goes down to a glyph that is not known yet.
            const data = try self.of(next);
            const contours = if (data.len == 0) 0 else get(i16, data, 0);
            if (contours < 0) {
                // This also stops at a glyph that is in itself.
                if (levels.items.len == MAX_LEVELS) return error.Damaged;
                var parts: std.ArrayList(u16) = .empty;
                _ = try self.readParts(arena, data, &parts, null);
                try levels.append(arena, .{ .glyph = next, .parts = parts.items });
            } else {
                var points: u32 = 0;
                if (contours > 0) {
                    var ends = Reader{ .data = data, .at = 10 };
                    _ = try ends.take(2 * @as(usize, @intCast(contours - 1)));
                    points = @as(u32, try ends.int(u16)) + 1;
                }
                totals[next] = .{ .points = points, .contours = @intCast(contours) };
            }
            // Goes up from every glyph whose parts are all known.
            next = while (levels.items.len > 0) {
                const level = &levels.items[levels.items.len - 1];
                if (level.parts.len == 0) {
                    totals[level.glyph] = level.sum;
                    _ = levels.pop();
                    continue;
                }
                const part = totals[level.parts[0]] orelse break level.parts[0];
                level.parts = level.parts[1..];
                const sum = &level.sum;
                sum.* = .{ .points = sum.points + part.points, .contours = sum.contours + part.contours, .parts = sum.parts + part.parts + 1, .levels = @max(sum.levels, part.levels + 1) };
                if (sum.points > MAX_PARTS or sum.contours > MAX_PARTS or sum.parts > MAX_PARTS or sum.levels > MAX_LEVELS) return error.Damaged;
            } else return totals[glyph].?;
        }
    }

    /// A glyph that consists of others. Returns how many of the bytes belong to it.
    fn readParts(self: *const Glyphs, arena: Allocator, glyph: []const u8, parts: ?*std.ArrayList(u16), maxp: ?[]u8) Error!usize {
        var reader = Reader{ .data = glyph, .at = 10 };
        var has_program = false;
        var count: usize = 0;
        while (true) {
            const flags = try reader.int(u16);
            const part = try reader.int(u16);
            if (part >= self.places.len - 1) return error.Damaged;
            if (parts) |list| try list.append(arena, part);
            count += 1;
            if (count > MAX_PARTS) return error.Damaged;
            const scales: usize = if (flags & has_scale != 0) 2 else if (flags & has_two_scales != 0) 4 else if (flags & has_matrix != 0) 8 else 0;
            _ = try reader.take(scales + if (flags & has_long_arguments != 0) @as(usize, 4) else 2);
            if (flags & has_instructions != 0) has_program = true;
            if (flags & has_more == 0) break;
        }
        const instructions = if (has_program) try reader.int(u16) else 0;
        _ = try reader.take(instructions);
        if (maxp) |limits| {
            raise(limits, 26, instructions);
            raise(limits, 28, count);
        }
        return reader.at;
    }
};

/// The limit at this place of `maxp` is at least this high.
fn raise(maxp: []u8, at: usize, value: usize) void {
    put(u16, maxp, at, @max(get(u16, maxp, at), @as(u16, @intCast(value))));
}

/// A glyph with an outline of its own. Returns how many of the bytes belong to it, and makes `box` larger until all points are in it.
fn readOutline(glyph: []const u8, box: *[4]i16, maxp: []u8) Damaged!usize {
    var reader = Reader{ .data = glyph };
    const contours = try reader.int(u16);
    _ = try reader.take(8);
    var points: usize = 0;
    for (0..contours) |i| {
        const last = try reader.int(u16);
        if (last == 0xFFFF or (i > 0 and last < points)) return error.Damaged;
        points = @as(usize, last) + 1;
    }
    const instructions = try reader.int(u16);
    _ = try reader.take(instructions);
    raise(maxp, 6, points);
    raise(maxp, 8, contours);
    raise(maxp, 26, instructions);

    const flags_at = reader.at;
    var known: usize = 0;
    while (known < points) {
        const flag = try reader.int(u8);
        if (flag & 0x80 != 0 or (flag & 0x40 != 0 and known > 0)) return error.Damaged;
        const repeats = if (flag & 0x8 != 0) try reader.int(u8) else 0;
        if (flag & 0x8 != 0 and repeats == 0) return error.Damaged;
        known += 1 + @as(usize, repeats);
    }
    if (known > points) return error.Damaged;
    // First all steps to the right, then all steps up
    for ([_]u8{ 0x2, 0x4 }, [_]u8{ 0x10, 0x20 }, 0..) |is_short, is_same, axis| {
        var flags = Reader{ .data = glyph, .at = flags_at };
        var flag: u8 = 0;
        var repeats: u8 = 0;
        var value: i16 = 0;
        for (0..points) |_| {
            if (repeats > 0) repeats -= 1 else {
                flag = try flags.int(u8);
                if (flag & 0x8 != 0) repeats = try flags.int(u8);
            }
            if (flag & is_short != 0) {
                const step: i16 = try reader.int(u8);
                value = if (flag & is_same != 0) value +% step else value -% step;
            } else if (flag & is_same == 0) value +%= try reader.int(i16);
            box[axis] = @min(box[axis], value);
            box[axis + 2] = @max(box[axis + 2], value);
        }
    }
    return reader.at;
}

// ============================================================================
// CFF (https://adobe-type-tools.github.io/font-tech-notes/pdfs/5176.CFF.pdf)
// ============================================================================

/// How many numbers and commands a glyph can have, each time that they are needed. This is the limit of HarfBuzz.
const MAX_STEPS = 200_000;
/// The same for all glyphs of a font together. Large fonts for Chinese need a third of it.
const MAX_STEPS_OF_ALL = 1 << 27;
/// These have names already, before the first one of the font itself.
const STANDARD_STRINGS = 391;

/// A list of pieces, one after the other
const Index = struct {
    table: []const u8 = "",
    count: usize = 0,
    /// How many bytes each offset has, and where the first one is
    width: usize = 1,
    offsets_at: usize = 0,
    /// What comes after the list
    end: usize = 0,

    fn read(table: []const u8, at: usize) Damaged!Index {
        var reader = try Reader.from(table, at);
        var self = Index{ .table = table, .count = try reader.int(u16), .end = at + 2 };
        if (self.count == 0) return self;
        self.width = try reader.int(u8);
        self.offsets_at = reader.at;
        if (self.width < 1 or self.width > 4) return error.Damaged;
        _ = try reader.take((self.count + 1) * self.width);
        var last = reader.at;
        for (0..self.count + 1) |i| {
            const place = self.placeOf(i);
            if (place < last or place > table.len or (i == 0 and place != last)) return error.Damaged;
            last = place;
        }
        self.end = last;
        return self;
    }

    fn placeOf(self: *const Index, i: usize) usize {
        const offset = std.mem.readVarInt(u32, self.table[self.offsets_at + i * self.width ..][0..self.width], .big);
        // The first piece has the offset 1.
        return self.offsets_at + (self.count + 1) * self.width + offset - 1;
    }

    fn of(self: *const Index, i: usize) []const u8 {
        return self.table[self.placeOf(i)..self.placeOf(i + 1)];
    }
};

/// Entries, each with its numbers first
const Dictionary = struct {
    reader: Reader,
    /// Null stands for a number with a fraction.
    numbers: [48]?i32 = undefined,
    count: usize = 0,

    fn next(self: *Dictionary) Damaged!?u16 {
        self.count = 0;
        while (self.reader.at < self.reader.data.len) {
            const first = try self.reader.int(u8);
            switch (first) {
                0...11, 13...24 => return first,
                12 => return @as(u16, 12) << 8 | try self.reader.int(u8),
                else => {},
            }
            if (self.count == self.numbers.len) return error.Damaged;
            self.numbers[self.count] = switch (first) {
                28 => try self.reader.int(i16),
                29 => try self.reader.int(i32),
                30 => blk: {
                    try skipFraction(&self.reader);
                    break :blk null;
                },
                else => try smallNumber(&self.reader, first),
            };
            self.count += 1;
        }
        return null;
    }

    /// The only number, if it is a whole one from 0 to `last`
    fn one(self: *const Dictionary, last: usize) Damaged!usize {
        if (self.count != 1) return error.Damaged;
        return whole(self.numbers[0], last);
    }
};

/// A number with a fraction. Each half of a byte is a digit or a sign: 10 is the point, 11 and 12 begin the exponent, 14 is a minus, and 15
/// is the end. If one was in the wrong place, programs could look for the end of the number at different places.
fn skipFraction(reader: *Reader) Damaged!void {
    var is_first = true;
    var has_point = false;
    var has_exponent = false;
    while (true) {
        const pair = try reader.int(u8);
        for ([_]u8{ pair >> 4, pair & 15 }) |sign| {
            const is_right = switch (sign) {
                0...9 => true,
                10 => !has_point and !has_exponent,
                11, 12 => !has_exponent,
                14 => is_first,
                15 => return if (pair & 15 == 15) {} else error.Damaged,
                else => false,
            };
            if (!is_right) return error.Damaged;
            is_first = false;
            has_point = has_point or sign == 10;
            has_exponent = has_exponent or sign == 11 or sign == 12;
        }
    }
}

fn whole(number: ?i32, last: usize) Damaged!usize {
    const known = number orelse return error.Damaged;
    return if (known < 0 or known > last) error.Damaged else @intCast(known);
}

/// A dictionary and a program write small numbers in the same way.
fn smallNumber(reader: *Reader, first: u8) Damaged!i32 {
    return switch (first) {
        32...246 => @as(i32, first) - 139,
        247...250 => (@as(i32, first) - 247) * 256 + try reader.int(u8) + 108,
        251...254 => (251 - @as(i32, first)) * 256 - try reader.int(u8) - 108,
        else => error.Damaged,
    };
}

const Cff = struct {
    arena: Allocator,
    table: []const u8,
    glyph_count: usize,
    last_string: usize = 0,
    /// Pieces of programs that every glyph can use
    shared: Index = .{},
    programs: Index = .{},
    /// Pieces for the font as a whole, or for each part of a font for Chinese, Japanese or Korean, where the glyphs have numbers and no names
    own: ?Index = null,
    is_cid: bool = false,
    parts: std.ArrayList(Index) = .empty,
    /// The part of each glyph
    part_of: ?[]const u8 = null,

    fn readTop(self: *Cff, data: []const u8) Error!void {
        var top = Dictionary{ .reader = .{ .data = data } };
        const table = self.table;
        var charset: usize = 0;
        var is_first = true;
        while (try top.next()) |name| : (is_first = false) switch (name) {
            // CharStrings
            17 => {
                if (self.programs.count > 0) return error.Damaged;
                self.programs = try Index.read(table, try top.one(table.len));
            },
            // Private
            18 => try self.readPrivate(&top, &self.own),
            // FDArray, with a dictionary for each part
            12 << 8 | 36 => {
                if (self.parts.items.len > 0) return error.Damaged;
                const parts = try Index.read(table, try top.one(table.len));
                // A glyph names its part with one byte.
                if (parts.count > 256) return error.Damaged;
                for (0..parts.count) |i| {
                    var part = Dictionary{ .reader = .{ .data = parts.of(i) } };
                    var own: ?Index = null;
                    while (try part.next()) |entry| if (entry == 18) try self.readPrivate(&part, &own) else try self.checkEntry(&part, entry);
                    try self.parts.append(self.arena, own orelse return error.Damaged);
                }
            },
            // FDSelect
            12 << 8 | 37 => {
                if (self.part_of != null) return error.Damaged;
                self.part_of = try self.readPartOf(try top.one(table.len));
            },
            // charset, where 0 to 2 stand for known ones
            15 => {
                if (charset > 2) return error.Damaged;
                charset = try top.one(table.len);
            },
            // Encoding, which only counts outside of an OpenType font. 0 and 1 stand for known ones.
            16 => {
                const at = try top.one(table.len);
                if (at <= 1) continue;
                var reader = try Reader.from(table, at);
                const format = try reader.int(u8);
                if (format > 1) return error.Damaged;
                // A list of codes, or of ranges with two numbers each
                const count = try reader.int(u8);
                _ = try reader.take((1 + @as(usize, format)) * count);
            },
            // ROS, which is always the first entry
            12 << 8 | 30 => {
                if (!is_first or top.count != 3) return error.Damaged;
                for (top.numbers[0..2]) |string| _ = try whole(string, self.last_string);
                self.is_cid = true;
            },
            // CIDFontVersion, CIDFontRevision, CIDFontType, CIDCount and UIDBase
            12 << 8 | 31, 12 << 8 | 32, 12 << 8 | 33, 12 << 8 | 34, 12 << 8 | 35 => if (top.count != 1 or !self.is_cid) return error.Damaged,
            else => try self.checkEntry(&top, name),
        };
        if (charset > 2) try self.checkCharset(charset);
        if (self.is_cid != (self.parts.items.len > 0) or self.is_cid != (self.part_of != null)) return error.Damaged;
    }

    /// What a font and a part of it can both have, and what does not lead to another place in the table
    fn checkEntry(self: *const Cff, dictionary: *const Dictionary, name: u16) Damaged!void {
        switch (name) {
            // Texts
            0...4, 12 << 8, 12 << 8 | 21, 12 << 8 | 22, 12 << 8 | 38 => _ = try dictionary.one(self.last_string),
            // Several numbers
            5, 14, 12 << 8 | 7, 12 << 8 | 23 => if (dictionary.count == 0) return error.Damaged,
            // isFixedPitch
            12 << 8 | 1 => _ = try dictionary.one(1),
            // CharstringType
            12 << 8 | 6 => if (try dictionary.one(2) != 2) return error.Damaged,
            13, 12 << 8 | 2, 12 << 8 | 3, 12 << 8 | 4, 12 << 8 | 5, 12 << 8 | 8, 12 << 8 | 20 => if (dictionary.count != 1) return error.Damaged,
            else => return error.Damaged,
        }
    }

    /// What a program needs to know about the font, or about its part of it. Nobody could say which one counts if it was there twice.
    fn readPrivate(self: *const Cff, entry: *const Dictionary, own: *?Index) Damaged!void {
        if (entry.count != 2 or own.* != null) return error.Damaged;
        const length, const at = .{ try whole(entry.numbers[0], self.table.len), try whole(entry.numbers[1], self.table.len) };
        var start = try Reader.from(self.table, at);
        var private = Dictionary{ .reader = .{ .data = try start.take(length) } };
        var pieces: ?Index = null;
        while (try private.next()) |name| switch (name) {
            // Subrs, from the beginning of this dictionary on
            19 => {
                if (pieces != null) return error.Damaged;
                pieces = try Index.read(self.table, at + try private.one(self.table.len));
            },
            6...9 => if (private.count % 2 != 0) return error.Damaged,
            10, 11, 20, 21, 12 << 8 | 9, 12 << 8 | 10, 12 << 8 | 11, 12 << 8 | 17, 12 << 8 | 18, 12 << 8 | 19 => if (private.count != 1) return error.Damaged,
            12 << 8 | 12, 12 << 8 | 13 => if (private.count == 0) return error.Damaged,
            // ForceBold
            12 << 8 | 14 => _ = try private.one(1),
            else => return error.Damaged,
        };
        own.* = pieces orelse .{};
    }

    fn readPartOf(self: *const Cff, at: usize) Error![]const u8 {
        var reader = try Reader.from(self.table, at);
        const format = try reader.int(u8);
        if (format == 0) return reader.take(self.glyph_count);
        if (format != 3) return error.Damaged;
        const parts = try self.arena.alloc(u8, self.glyph_count);
        const ranges = try reader.int(u16);
        var first: usize = try reader.int(u16);
        if (first != 0 or ranges == 0) return error.Damaged;
        for (0..ranges) |_| {
            const part = try reader.int(u8);
            const next = try reader.int(u16);
            if (next <= first or next > parts.len) return error.Damaged;
            @memset(parts[first..next], part);
            first = next;
        }
        return if (first == parts.len) parts else error.Damaged;
    }

    /// The names of the glyphs, or their numbers in a font for Chinese, Japanese or Korean
    fn checkCharset(self: *const Cff, at: usize) Damaged!void {
        var reader = try Reader.from(self.table, at);
        const format = try reader.int(u8);
        if (format > 2) return error.Damaged;
        var known: usize = 1;
        while (known < self.glyph_count) {
            const string = try reader.int(u16);
            const more: usize = if (format == 0) 0 else if (format == 1) try reader.int(u8) else try reader.int(u16);
            if (!self.is_cid and string > self.last_string) return error.Damaged;
            known += 1 + more;
        }
    }
};

/// The table itself does not change. Each glyph is a program, so this goes through all of them without drawing anything.
pub fn checkCff(arena: Allocator, table: []const u8, glyph_count: u16) Error!void {
    var reader = Reader{ .data = table };
    if (try reader.int(u16) != 0x100 or try reader.int(u8) != 4) return error.Damaged;
    const width = try reader.int(u8);
    const names = try Index.read(table, 4);
    const tops = try Index.read(table, names.end);
    const strings = try Index.read(table, tops.end);
    if (width < 1 or width > 4 or names.count != 1 or tops.count != 1 or strings.count >= 65000 - STANDARD_STRINGS) return error.Damaged;
    const name = names.of(0);
    if (name.len > 127) return error.Damaged;
    // Without its first letter, the name says that nobody uses the font any more. Browsers take it all the same.
    const is_old = name.len > 0 and name[0] == 0;
    for (name[@intFromBool(is_old)..]) |letter| if (letter <= ' ' or letter > '~' or std.mem.indexOfScalar(u8, "[](){}<>/%", letter) != null) return error.Damaged;

    var cff = Cff{ .arena = arena, .table = table, .glyph_count = glyph_count, .last_string = STANDARD_STRINGS - 1 + strings.count };
    cff.shared = try Index.read(table, strings.end);
    try cff.readTop(tops.of(0));
    if (cff.programs.count != glyph_count) return error.Damaged;
    var steps: usize = 0;
    for (0..glyph_count) |i| {
        var program = Program{ .shared = &cff.shared, .own = cff.own orelse .{} };
        if (cff.part_of) |part_of| {
            if (part_of[i] >= cff.parts.items.len) return error.Damaged;
            program.own = cff.parts.items[part_of[i]];
        }
        try program.run(cff.programs.of(i), 0);
        steps += program.steps;
        if (!program.has_ended or steps > MAX_STEPS_OF_ALL) return error.Damaged;
    }
}

/// The program of one glyph (https://adobe-type-tools.github.io/font-tech-notes/pdfs/5177.Type2.pdf). It must never ask for a number that
/// is not there, or for a piece that does not exist, and it must come to its end.
const Program = struct {
    shared: *const Index,
    own: Index,
    steps: usize = 0,
    /// Null stands for a number that only the program itself knows.
    numbers: [48]?i32 = undefined,
    count: usize = 0,
    hints: usize = 0,
    order: Order = .across,
    /// The first command can have one more number, for the width of the glyph.
    can_have_width: bool = true,
    has_ended: bool = false,

    /// Hints for lines that go across come first, then those for lines that go up, and then what uses them.
    const Order = enum { across, up, counters, drawing };

    fn run(self: *Program, code: []const u8, level: usize) Damaged!void {
        if (level > 10 or code.len > 0xFFFF) return error.Damaged;
        var reader = Reader{ .data = code };
        while (!self.has_ended) {
            self.steps += 1;
            if (self.steps > MAX_STEPS) return error.Damaged;
            const first = try reader.int(u8);
            if (first >= 32 or first == 28) {
                const number: ?i32 = switch (first) {
                    28 => try reader.int(i16),
                    255 => blk: {
                        _ = try reader.take(4);
                        break :blk null;
                    },
                    else => try smallNumber(&reader, first),
                };
                try self.push(number);
                continue;
            }
            const count = self.count;
            switch (first) {
                // return
                11 => return,
                // endchar
                14 => self.has_ended = true,
                // callsubr and callgsubr
                10, 29 => {
                    const pieces = if (first == 10) &self.own else self.shared;
                    const middle: i32 = if (pieces.count < 1240) 107 else if (pieces.count < 33900) 1131 else 32768;
                    const number = (try self.pop() orelse return error.Damaged) + middle;
                    if (number < 0 or number >= pieces.count) return error.Damaged;
                    try self.run(pieces.of(@intCast(number)), level + 1);
                },
                // hstem, hstemhm, vstem and vstemhm
                1, 18, 3, 23 => {
                    if (first == 3 or first == 23) try self.goOnTo(.up) else if (self.order != .across) return error.Damaged;
                    if (count < 2) return error.Damaged;
                    try self.addHints();
                    try self.begin(count % 2 == 0, true);
                },
                // hintmask and cntrmask, with a bit for each hint
                19, 20 => {
                    try self.addHints();
                    if (self.hints == 0) return error.Damaged;
                    if (first == 19) self.order = .drawing else try self.goOnTo(.counters);
                    try self.begin(count % 2 == 0, true);
                    _ = try reader.take((self.hints + 7) / 8);
                },
                // rmoveto, hmoveto and vmoveto begin a line.
                21, 22, 4 => {
                    const needed: usize = if (first == 21) 2 else 1;
                    self.order = .drawing;
                    try self.begin(count == needed, count == needed + 1);
                },
                5 => try self.line(count >= 2 and count % 2 == 0),
                6, 7 => try self.line(count >= 1),
                8 => try self.line(count >= 6 and count % 6 == 0),
                24 => try self.line(count >= 8 and count % 6 == 2),
                25 => try self.line(count >= 8 and count % 2 == 0),
                26, 27, 30, 31 => try self.line(count >= 4 and count % 4 <= 1),
                12 => switch (try reader.int(u8)) {
                    // dotsection
                    0 => if (count != 0) return error.Damaged,
                    // Each of them takes some numbers and gives back others.
                    3, 4, 10, 11, 12, 15, 24 => try self.replace(2, 1),
                    5, 9, 14, 26 => try self.replace(1, 1),
                    18 => try self.replace(1, 0),
                    22 => try self.replace(4, 1),
                    27 => try self.replace(1, 2),
                    28 => try self.replace(2, 2),
                    // The four kinds of flex
                    34 => try self.line(count == 7),
                    35 => try self.line(count == 13),
                    36 => try self.line(count == 9),
                    37 => try self.line(count == 11),
                    // Nobody can say beforehand what random, put, get, index and roll do. Fonts do not need them.
                    else => return error.Damaged,
                },
                else => return error.Damaged,
            }
        }
    }

    fn push(self: *Program, number: ?i32) Damaged!void {
        if (self.count == self.numbers.len) return error.Damaged;
        self.numbers[self.count] = number;
        self.count += 1;
    }

    fn pop(self: *Program) Damaged!?i32 {
        if (self.count == 0) return error.Damaged;
        self.count -= 1;
        return self.numbers[self.count];
    }

    fn replace(self: *Program, takes: usize, gives: usize) Damaged!void {
        for (0..takes) |_| _ = try self.pop();
        for (0..gives) |_| try self.push(null);
    }

    fn goOnTo(self: *Program, order: Order) Damaged!void {
        if (@intFromEnum(self.order) > @intFromEnum(order)) return error.Damaged;
        self.order = order;
    }

    fn addHints(self: *Program) Damaged!void {
        self.hints += self.count / 2;
        if (self.hints > 96) return error.Damaged;
    }

    /// A command that can be the first one, and have the width of the glyph then. It uses up all numbers.
    fn begin(self: *Program, fits: bool, fits_with_width: bool) Damaged!void {
        if (!fits and !(self.can_have_width and fits_with_width)) return error.Damaged;
        self.can_have_width = false;
        self.count = 0;
    }

    /// A command that needs a point to begin at. It uses up all numbers.
    fn line(self: *Program, fits: bool) Damaged!void {
        if (!fits or self.can_have_width) return error.Damaged;
        self.count = 0;
    }
};

// ============================================================================
// Tests
// ============================================================================

fn appendIndex(arena: Allocator, out: *std.ArrayList(u8), pieces: []const []const u8) !void {
    try fonts.append(u16, arena, out, @intCast(pieces.len));
    if (pieces.len == 0) return;
    try out.append(arena, 2);
    var at: u16 = 1;
    try fonts.append(u16, arena, out, at);
    for (pieces) |piece| {
        at += @intCast(piece.len);
        try fonts.append(u16, arena, out, at);
    }
    for (pieces) |piece| try out.appendSlice(arena, piece);
}

/// A font with two glyphs. The first one is empty, and `program` is the other one.
const TestCff = struct {
    name: []const u8 = "Font",
    program: []const u8 = "\x0E",
    shared: []const []const u8 = &.{},
    own: []const []const u8 = &.{},
    /// Come before and after everything else in the dictionary of the font
    top: []const u8 = "",
    last: []const u8 = "",
    private: []const u8 = "",
    /// The part of each glyph. Then there are two parts, and only the second one has the own pieces.
    part_of: ?[]const u8 = null,
    first_part: []const u8 = "\x8B\x8B\x12",

    fn write(self: *const TestCff, arena: Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "\x01\x00\x04\x02");
        try appendIndex(arena, &out, &.{self.name});
        // Each number for a place has five bytes, so that everything else is known before.
        const entries = if (self.part_of == null) "\x1D....\x11\x1D....\x1D....\x12" else "\x1D....\x11\x1D....\x0C\x24\x1D....\x0C\x25";
        try appendIndex(arena, &out, &.{try std.mem.concat(arena, u8, &.{ self.top, entries, self.last })});
        const entries_at = out.items.len - self.last.len - entries.len;
        try appendIndex(arena, &out, &.{});
        try appendIndex(arena, &out, self.shared);
        put(u32, out.items, entries_at + 1, @intCast(out.items.len));
        try appendIndex(arena, &out, &.{ "\x0E", self.program });
        // The own pieces come right after the dictionary that names them.
        const private = if (self.own.len == 0) self.private else try std.mem.concat(arena, u8, &.{ self.private, &.{ @intCast(139 + self.private.len + 2), 19 } });
        var place: [10]u8 = undefined;
        put(u32, &place, 1, @intCast(private.len));
        put(u32, &place, 6, @intCast(out.items.len));
        place[0], place[5] = .{ 29, 29 };
        try out.appendSlice(arena, private);
        if (self.own.len > 0) try appendIndex(arena, &out, self.own);
        const part_of = self.part_of orelse {
            out.items[entries_at + 6 ..][0..10].* = place;
            return out.items;
        };
        put(u32, out.items, entries_at + 7, @intCast(out.items.len));
        try appendIndex(arena, &out, &.{ self.first_part, try std.mem.concat(arena, u8, &.{ &place, "\x12" }) });
        put(u32, out.items, entries_at + 14, @intCast(out.items.len));
        try out.appendSlice(arena, part_of);
        return out.items;
    }
};

test "the program of a glyph in CFF is only fine if it cannot go wrong" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The byte 139 is the number 0, 239 is 100, and 32 is -107, which stands for the first piece.
    const move = "\x8B\x8B\x15";
    const go = "\x8B\x20\x05";
    const with_numbers = "\x8B\x8B\x8B\x0C\x1E";
    for ([_]struct { TestCff, bool }{
        .{ .{ .program = "\x0E" }, true },
        .{ .{ .program = move ++ "\xEF\xEF\x05\x0E" }, true },
        // The width of the glyph can come first.
        .{ .{ .program = "\xEF" ++ move ++ "\xEF\x06\x0E" }, true },
        .{ .{ .program = move ++ "\xEF" ++ move ++ "\x0E" }, false },
        // It does not end, or ends too early.
        .{ .{ .program = "" }, false },
        .{ .{ .program = move }, false },
        .{ .{ .program = move ++ "\x0B" }, false },
        .{ .{ .program = "\x1C\x00" }, false },
        // A line needs a point to begin at, and enough numbers.
        .{ .{ .program = "\xEF\xEF\x05\x0E" }, false },
        .{ .{ .program = move ++ "\xEF\x05\x0E" }, false },
        .{ .{ .program = move ++ "\x05\x0E" }, false },
        .{ .{ .program = move ++ ("\x8B" ** 48) ++ "\x08\x0E" }, true },
        .{ .{ .program = move ++ ("\x8B" ** 49) ++ "\x08\x0E" }, false },
        // Curves, and a flex
        .{ .{ .program = move ++ ("\x8B" ** 8) ++ "\x18" ++ ("\x8B" ** 8) ++ "\x19" ++ ("\x8B" ** 5) ++ "\x1A" ++ ("\x8B" ** 4) ++ "\x1F" ++ ("\x8B" ** 13) ++ "\x0C\x23\x0E" }, true },
        .{ .{ .program = move ++ ("\x8B" ** 6) ++ "\x1F\x0E" }, false },
        // Hints: across, then up, then a mask with a bit for each of them
        .{ .{ .program = "\x8B\x8B\x12\x8B\x8B\x17\x13\xC0" ++ move ++ "\x0E" }, true },
        .{ .{ .program = "\x8B\x8B\x12\x8B\x8B\x14\xC0" ++ move ++ "\x0E" }, true },
        .{ .{ .program = "\x8B\x8B\x17\x8B\x8B\x12\x0E" }, false },
        .{ .{ .program = "\x13\xC0\x0E" }, false },
        .{ .{ .program = "\x8B\x8B\x12\x13" }, false },
        .{ .{ .program = ("\x8B" ** 48) ++ "\x01" ++ ("\x8B" ** 48) ++ "\x01" ++ ("\x8B" ** 48) ++ "\x01" ++ ("\x8B" ** 48) ++ "\x01\x0E" }, true },
        .{ .{ .program = ("\x8B" ** 48) ++ "\x01" ++ ("\x8B" ** 48) ++ "\x01" ++ ("\x8B" ** 48) ++ "\x01" ++ ("\x8B" ** 48) ++ "\x01\x8B\x8B\x01\x0E" }, false },
        // Pieces
        .{ .{ .program = "\x20\x1D", .shared = &.{move ++ go ++ "\x0E"} }, true },
        .{ .{ .program = move ++ "\x20\x0A\x0E", .own = &.{go ++ "\x0B"} }, true },
        .{ .{ .program = move ++ "\x20\x0A\x0E", .own = &.{go} }, false },
        .{ .{ .program = "\x20\x1D" }, false },
        .{ .{ .program = "\x21\x1D", .shared = &.{"\x0E"} }, false },
        .{ .{ .program = "\x1C\xFF\x00\x1D", .shared = &.{"\x0E"} }, false },
        .{ .{ .program = "\x1D", .shared = &.{"\x0E"} }, false },
        // A piece that uses itself, and a number that only the program knows
        .{ .{ .program = "\x20\x1D", .shared = &.{"\x20\x1D"} }, false },
        .{ .{ .program = "\x20\x8B\x0C\x0A\x1D", .shared = &.{"\x0E"} }, false },
        .{ .{ .program = "\xFF\xFF\x95\x00\x00\x1D", .shared = &.{"\x0E"} }, false },
        // It can add numbers, but not pick one, or make one up.
        .{ .{ .program = "\x8B\x8B\x8B\x0C\x0A\x15\x0E" }, true },
        .{ .{ .program = "\x8B\x8B\x0C\x16\x15\x0E" }, false },
        .{ .{ .program = "\x8B\x0C\x17\x15\x0E" }, false },
        .{ .{ .program = "\x02\x0E" }, false },
        // Dictionaries: a real number, a text that does not exist, and entries that nobody knows
        .{ .{ .top = "\x1E\xE2\xA2\x5F\x0C\x02", .private = "\x8B\x14" }, true },
        .{ .{ .top = "\x1E\xD2\xFF\x0C\x02" }, false },
        // Everybody has to find the end of such a number at the same place. This is 1.5E-3. The others have two points, a minus inside, two
        // exponents, a point in the exponent, and something after their end.
        .{ .{ .top = "\x1E\x1A\x5C\x3F\x0C\x02" }, true },
        .{ .{ .top = "\x1E\x1A\x5A\x3F\x0C\x02" }, false },
        .{ .{ .top = "\x1E\x1E\x5F\x0C\x02" }, false },
        .{ .{ .top = "\x1E\x1B\x5C\x3F\x0C\x02" }, false },
        .{ .{ .top = "\x1E\x1C\x5A\x3F\x0C\x02" }, false },
        .{ .{ .top = "\x1E\x15\xF3\xFF\x0C\x02" }, false },
        // Old programs look here for the letters. Such a list begins at the byte 5, but not at the byte 3.
        .{ .{ .last = "\x90\x10" }, true },
        .{ .{ .last = "\x8E\x10" }, false },
        .{ .{ .top = "\x1C\x01\x87\x00" }, false },
        .{ .{ .top = "\x8B\x19" }, false },
        .{ .{ .private = "\x8B\x03" }, false },
        // Some signs in its name stand for something else. Without the first letter, it says that nobody uses the font any more.
        .{ .{ .name = "\x00ont" }, true },
        .{ .{ .name = "F\x00nt" }, false },
        .{ .{ .name = "F(nt" }, false },
        // Nobody knows which one a program uses if something is there twice.
        .{ .{ .last = "\x8B\x8B\x12" }, false },
        .{ .{ .last = "\x8E\x0F" }, true },
        .{ .{ .last = "\x8E\x0F\x8B\x0F" }, false },
        .{ .{ .own = &.{"\x0B"}, .private = "\x8F\x13" }, false },
        // The glyphs of a font for Chinese, Japanese or Korean belong to its parts, and use only the pieces of their own part.
        .{ .{ .top = with_numbers, .part_of = "\x00\x00\x01", .own = &.{go ++ "\x0B"}, .program = move ++ "\x20\x0A\x0E" }, true },
        .{ .{ .top = with_numbers, .part_of = "\x03\x00\x02\x00\x00\x00\x00\x01\x01\x00\x02", .own = &.{go ++ "\x0B"}, .program = move ++ "\x20\x0A\x0E" }, true },
        .{ .{ .top = with_numbers, .part_of = "\x00\x01\x00", .own = &.{go ++ "\x0B"}, .program = move ++ "\x20\x0A\x0E" }, false },
        .{ .{ .top = with_numbers, .part_of = "\x00\x00\x02" }, false },
        .{ .{ .top = with_numbers, .part_of = "\x03\x00\x01\x00\x00\x00\x00\x01" }, false },
        .{ .{ .top = with_numbers, .part_of = "\x03\x00\x01\x00\x00\x00\x00\x03" }, false },
        .{ .{ .part_of = "\x00\x00\x00" }, false },
        .{ .{ .top = with_numbers }, false },
        // A part needs a dictionary for its programs, and says nothing about the font as a whole, such as how many numbers it has.
        .{ .{ .top = with_numbers ++ "\x8B\x0C\x22", .part_of = "\x00\x00\x01" }, true },
        .{ .{ .top = with_numbers, .part_of = "\x00\x00\x01", .first_part = "" }, false },
        .{ .{ .top = with_numbers, .part_of = "\x00\x00\x01", .first_part = "\x8B\x0C\x22\x8B\x8B\x12" }, false },
    }, 0..) |case, number| {
        errdefer std.debug.print("in case {d}\n", .{number});
        const table = try case[0].write(arena);
        try std.testing.expectEqual(if (case[1]) {} else error.Damaged, checkCff(arena, table, 2));
        // There are as many programs as glyphs.
        try std.testing.expectError(error.Damaged, checkCff(arena, table, 3));
    }
    // Each piece uses the next one ten times. Nobody waits until all of that is done.
    var pieces: [9][21]u8 = @splat(@splat(0x0B));
    var shared: [10][]const u8 = @splat("\x0B");
    for (&pieces, shared[0..9], 1..) |*piece, *place, i| {
        for (0..10) |j| piece[2 * j ..][0..2].* = .{ @intCast(32 + i), 0x1D };
        place.* = piece;
    }
    const slow = try (TestCff{ .program = "\x20\x1D\x0E", .shared = &shared }).write(arena);
    try std.testing.expectError(error.Damaged, checkCff(arena, slow, 2));
    const quick = try (TestCff{ .program = "\x25\x1D\x0E", .shared = &shared }).write(arena);
    try checkCff(arena, quick, 2);
}
