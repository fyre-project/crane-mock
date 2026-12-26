//! A font from the web is taken apart and written anew before the client gets it (client-spec 10.1). It consists of tables that point to
//! each other, and a broken one is a well-known way into the program that reads it.
//!
//! The rules are those of the OpenType Sanitizer (https://github.com/khaledhosny/ots), which Chrome and Firefox use. What every program
//! needs is checked here. The tables for layout, variations and color go on as they are, as in Chrome, and nobody gets any others.
const std = @import("std");
const Allocator = std.mem.Allocator;
const font_outlines = @import("font_outlines.zig");

pub const Tag = [4]u8;
pub const Table = struct { tag: Tag, data: []const u8 };
pub const Damaged = error{Damaged};
pub const Error = Damaged || Allocator.Error;

pub const Result = union(enum) {
    /// An SFNT file. The caller frees it.
    font: []u8,
    /// The table that is broken, or null if the file as a whole is no font
    damaged: ?Tag,
    /// Larger than `max_bytes` when it is unpacked
    too_large,
    /// The same font, but packed with Brotli. Only the real engine can unpack it.
    woff2,
};

/// These go on without a check. A client whose own code reads one of them takes it out.
const for_layout_and_color = [_]*const Tag{
    "BASE", "CBDT", "CBLC", "CFF2", "COLR", "CPAL", "GDEF", "GPOS", "GSUB", "HVAR", "MVAR", "STAT", "VVAR", "avar", "cvar", "fvar", "gvar", "sbix",
};

pub fn rewrite(allocator: Allocator, file: []const u8, max_bytes: usize) Allocator.Error!Result {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (std.mem.startsWith(u8, file, "wOF2")) return .woff2;
    var face = Face{ .arena = arena, .old = &.{} };
    face.old = readFile(arena, file, max_bytes, &face.current) catch |err| return switch (err) {
        error.Damaged => .{ .damaged = face.current },
        error.TooLarge => .too_large,
        error.OutOfMemory => error.OutOfMemory,
    };
    const flavor = rewriteTables(&face) catch |err| return if (err == error.Damaged) .{ .damaged = face.current } else error.OutOfMemory;
    const font = try write(allocator, flavor, face.new.items);
    if (font.len <= max_bytes) return .{ .font = font };
    allocator.free(font);
    return .too_large;
}

// ============================================================================
// Numbers, which begin with the highest byte
// ============================================================================

/// Reads one after the other.
pub const Reader = struct {
    data: []const u8,
    at: usize = 0,

    pub fn from(data: []const u8, at: usize) Damaged!Reader {
        return if (at > data.len) error.Damaged else .{ .data = data, .at = at };
    }

    pub fn take(self: *Reader, count: usize) Damaged![]const u8 {
        // A table can be shorter than the place where its first number should be.
        if (self.at > self.data.len or count > self.data.len - self.at) return error.Damaged;
        defer self.at += count;
        return self.data[self.at..][0..count];
    }

    pub fn int(self: *Reader, comptime T: type) Damaged!T {
        return get(T, try self.take(sizeOf(T)), 0);
    }
};

fn sizeOf(comptime T: type) usize {
    return @divExact(@bitSizeOf(T), 8);
}

/// The caller knows that the number is there.
pub fn get(comptime T: type, data: []const u8, at: usize) T {
    return std.mem.readInt(T, data[at..][0..comptime sizeOf(T)], .big);
}

pub fn put(comptime T: type, data: []u8, at: usize, value: T) void {
    std.mem.writeInt(T, data[at..][0..comptime sizeOf(T)], value, .big);
}

pub fn append(comptime T: type, arena: Allocator, out: *std.ArrayList(u8), value: T) Allocator.Error!void {
    put(T, try out.addManyAsSlice(arena, sizeOf(T)), 0, value);
}

// ============================================================================
// The file
// ============================================================================

const Record = struct {
    tag: Tag,
    offset: u32,
    length: u32,
    /// How large the table is when it is unpacked
    size: u32,

    fn isBefore(_: void, a: Record, b: Record) bool {
        return a.offset < b.offset;
    }
};

/// If a table is not in its place, `broken` is the name of it.
fn readFile(arena: Allocator, file: []const u8, max_bytes: usize, broken: *?Tag) (Error || error{TooLarge})![]const Table {
    var reader = Reader{ .data = file };
    const start = try reader.take(4);
    if (std.mem.eql(u8, start, "wOFF")) return readPackedFile(arena, file, max_bytes, broken);
    if (std.mem.eql(u8, start, "ttcf")) {
        // Of several fonts in one file, the first one counts, as in Chrome and WebKit. Firefox does not read such files.
        const version = try reader.int(u16);
        _ = try reader.take(2);
        if ((version != 1 and version != 2) or try reader.int(u32) == 0) return error.Damaged;
        reader = try .from(file, try reader.int(u32));
        if (!isFlavor(try reader.take(4))) return error.Damaged;
    } else if (!isFlavor(start)) return error.Damaged;

    const count = try reader.int(u16);
    // These three numbers only say again how many tables there are.
    _ = try reader.take(6);
    if (count == 0 or count >= 4096) return error.Damaged;
    const records = try arena.alloc(Record, count);
    for (records) |*record| {
        record.tag = (try reader.take(4))[0..4].*;
        _ = try reader.take(4);
        record.offset, record.length = .{ try reader.int(u32), try reader.int(u32) };
        record.size = record.length;
    }
    try checkPlaces(records, reader.at, file.len, broken);
    const tables = try arena.alloc(Table, count);
    for (tables, records) |*table, record| table.* = .{ .tag = record.tag, .data = file[record.offset..][0..record.length] };
    return tables;
}

fn isFlavor(flavor: []const u8) bool {
    return for ([_]*const Tag{ "\x00\x01\x00\x00", "OTTO", "true" }) |known| {
        if (std.mem.eql(u8, flavor, known)) break true;
    } else false;
}

/// Each table has a place of its own in the file.
fn checkPlaces(records: []Record, first: usize, file_size: usize, broken: *?Tag) Damaged!void {
    std.mem.sort(Record, records, {}, Record.isBefore);
    var free = first;
    for (records) |record| {
        broken.* = record.tag;
        if (record.offset < free or record.offset % 4 != 0 or record.length == 0) return error.Damaged;
        free = @as(usize, record.offset) + record.length;
        if (free > file_size) return error.Damaged;
    }
    broken.* = null;
}

/// WOFF 1.0 (https://www.w3.org/TR/WOFF/): the same tables, each packed with zlib
fn readPackedFile(arena: Allocator, file: []const u8, max_bytes: usize, broken: *?Tag) (Error || error{TooLarge})![]const Table {
    var reader = Reader{ .data = file, .at = 4 };
    if (!isFlavor(try reader.take(4)) or try reader.int(u32) != file.len) return error.Damaged;
    const count = try reader.int(u16);
    // What is left out here says how large everything is, or is not for programs.
    _ = try reader.take(30);
    if (count == 0 or count >= 4096) return error.Damaged;
    const records = try arena.alloc(Record, count);
    var size: u64 = 0;
    for (records) |*record| {
        record.tag = (try reader.take(4))[0..4].*;
        record.offset, record.length, record.size = .{ try reader.int(u32), try reader.int(u32), try reader.int(u32) };
        _ = try reader.take(4);
        if (record.size < record.length) return error.Damaged;
        size += record.size;
    }
    if (size > max_bytes) return error.TooLarge;
    try checkPlaces(records, reader.at, file.len, broken);
    const tables = try arena.alloc(Table, count);
    for (tables, records) |*table, record| {
        broken.* = record.tag;
        const data = file[record.offset..][0..record.length];
        table.* = .{ .tag = record.tag, .data = if (record.size == record.length) data else try unpack(arena, data, record.size) };
    }
    return tables;
}

fn unpack(arena: Allocator, data: []const u8, size: usize) Error![]const u8 {
    // The first two bytes have a sum of their own (https://www.rfc-editor.org/rfc/rfc1950#section-2.2).
    if (data.len < 2 or get(u16, data, 0) % 31 != 0) return error.Damaged;
    const table = try arena.alloc(u8, size);
    var input = std.Io.Reader.fixed(data);
    var output = std.Io.Writer.fixed(table);
    var zlib = std.compress.flate.Decompress.init(&input, .zlib, &.{});
    const count = zlib.reader.streamRemaining(&output) catch return error.Damaged;
    if (count != size or zlib.container_metadata.zlib.adler != std.hash.Adler32.hash(table)) return error.Damaged;
    return table;
}

fn write(allocator: Allocator, flavor: *const Tag, tables: []Table) Allocator.Error![]u8 {
    std.mem.sort(Table, tables, {}, struct {
        fn isBefore(_: void, a: Table, b: Table) bool {
            return std.mem.order(u8, &a.tag, &b.tag) == .lt;
        }
    }.isBefore);
    const file = try allocator.alloc(u8, sizeOfFile(tables));
    @memset(file, 0);
    fill(file, flavor, tables);
    return file;
}

fn sizeOfFile(tables: []const Table) usize {
    var size = 12 + 16 * tables.len;
    for (tables) |table| size += roundUp(table.data.len);
    return size;
}

/// `file` has nothing but zeros so far, and the tables are in the order of their names.
fn fill(file: []u8, flavor: *const Tag, tables: []const Table) void {
    const count: u16 = @intCast(tables.len);
    const exponent = std.math.log2_int(u16, count);
    file[0..4].* = flavor.*;
    for ([_]u16{ count, @as(u16, 16) << exponent, exponent, 16 * count - (@as(u16, 16) << exponent) }, 0..) |number, i| put(u16, file, 4 + 2 * i, number);
    var at = 12 + 16 * tables.len;
    var head_at: usize = 0;
    for (tables, 0..) |table, i| {
        const record = file[12 + 16 * i ..][0..16];
        record[0..4].* = table.tag;
        @memcpy(file[at..][0..table.data.len], table.data);
        put(u32, record, 4, sumOf(file[at..][0..roundUp(table.data.len)]));
        put(u32, record, 8, @intCast(at));
        put(u32, record, 12, @intCast(table.data.len));
        if (std.mem.eql(u8, &table.tag, "head")) head_at = at;
        at += roundUp(table.data.len);
    }
    // With this number, the sum of the whole file is always the same.
    put(u32, file, head_at + 8, 0xB1B0AFBA -% sumOf(file));
}

fn roundUp(size: usize) usize {
    return std.mem.alignForward(usize, size, 4);
}

fn sumOf(data: []const u8) u32 {
    var sum: u32 = 0;
    var at: usize = 0;
    while (at < data.len) : (at += 4) sum +%= get(u32, data, at);
    return sum;
}

// ============================================================================
// The tables
// ============================================================================

const Face = struct {
    arena: Allocator,
    old: []const Table,
    new: std.ArrayList(Table) = .empty,
    /// The table that is just read. If it is broken, the console names it.
    current: ?Tag = null,

    /// If several tables have this name, the last one counts.
    fn find(self: *Face, name: *const Tag) ?[]const u8 {
        self.current = name.*;
        var i = self.old.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, &self.old[i].tag, name)) return self.old[i].data;
        }
        return null;
    }

    fn need(self: *Face, name: *const Tag) Damaged![]const u8 {
        return self.find(name) orelse error.Damaged;
    }

    /// The beginning of a table that always looks the same
    fn copy(self: *Face, name: *const Tag, size: usize) Error![]u8 {
        const table = try self.need(name);
        return if (table.len < size) error.Damaged else self.arena.dupe(u8, table[0..size]);
    }

    fn add(self: *Face, name: *const Tag, data: []const u8) Allocator.Error!void {
        try self.new.append(self.arena, .{ .tag = name.*, .data = data });
    }
};

/// Returns how the new file begins.
fn rewriteTables(face: *Face) Error!*const Tag {
    const arena = face.arena;
    const maxp = try readMaxp(face);
    const glyph_count = get(u16, maxp, 4);
    const head = try readHead(face);
    try face.add("OS/2", try readOs2(face, head));
    try face.add("cmap", try readCmap(arena, try face.need("cmap"), glyph_count));
    const hhea = try readMetricsHeader(face, "hhea", glyph_count);
    const hmtx = try readMetrics(face, "hmtx", hhea, glyph_count);
    try face.add("name", try readNames(arena, try face.need("name")));
    if (face.find("vmtx") != null) {
        const vhea = try readMetricsHeader(face, "vhea", glyph_count);
        try face.add("vmtx", try readMetrics(face, "vmtx", vhea, glyph_count));
        try face.add("vhea", vhea);
    }

    // What the glyphs look like is in one of these. The others go.
    const outlines: enum { truetype, cff, cff2, pixels } = if (face.find("glyf") != null and face.find("loca") != null)
        .truetype
    else if (face.find("CFF ") != null)
        .cff
    else if (face.find("CFF2") != null)
        .cff2
    else if (face.find("CBDT") != null and face.find("CBLC") != null)
        .pixels
    else {
        face.current = null;
        return error.Damaged;
    };
    switch (outlines) {
        .truetype => {
            face.current = "maxp".*;
            if (maxp.len < 32) return error.Damaged;
            const old = try font_outlines.Glyphs.read(arena, try face.need("glyf"), try face.need("loca"), glyph_count, get(u16, head, 50) == 1);
            face.current = "glyf".*;
            const new = try old.rewrite(arena, maxp, .{ .table = hmtx, .count = get(u16, hhea, 34) });
            try face.add("glyf", new.glyf);
            try face.add("loca", new.loca);
            put(u16, head, 50, @intFromBool(new.is_long));
            try addHints(face);
            if (face.find("kern")) |table| if (try readKerning(arena, table)) |kern| try face.add("kern", kern);
        },
        .cff => {
            const table = try face.need("CFF ");
            try font_outlines.checkCff(arena, table, glyph_count);
            try face.add("CFF ", table);
        },
        .cff2, .pixels => {},
    }
    const is_cff = outlines == .cff or outlines == .cff2;
    try face.add("post", try readPost(face, glyph_count, is_cff));
    try face.add("head", head);
    try face.add("hhea", hhea);
    try face.add("hmtx", hmtx);
    if (is_cff) put(u32, maxp, 0, 0x5000);
    try face.add("maxp", if (is_cff) maxp[0..6] else maxp);
    for (for_layout_and_color) |name| {
        if (outlines != .cff2 and std.mem.eql(u8, name, "CFF2")) continue;
        if (face.find(name)) |table| try face.add(name, table);
    }
    return if (is_cff) "OTTO" else "\x00\x01\x00\x00";
}

/// How many glyphs there are. For outlines of TrueType, it also says how much memory they need.
fn readMaxp(face: *Face) Error![]u8 {
    const maxp = try face.copy("maxp", 6);
    const version = get(u32, maxp, 0);
    if (version >> 16 > 1 or get(u16, maxp, 4) == 0) return error.Damaged;
    if (version == 0x5000 or (try face.need("maxp")).len < 32) {
        put(u32, maxp, 0, 0x5000);
        return maxp;
    }
    const whole = try face.copy("maxp", 32);
    put(u32, whole, 0, 0x10000);
    put(u16, whole, 14, std.math.clamp(get(u16, whole, 14), 1, 2));
    return whole;
}

fn readHead(face: *Face) Error![]u8 {
    const head = try face.copy("head", 54);
    if (get(u16, head, 0) != 1 or get(u32, head, 12) != 0x5F0F3CF5) return error.Damaged;
    const units = get(u16, head, 18);
    if (units < 16 or units > 16384 or get(u16, head, 50) > 1 or get(u16, head, 52) != 0) return error.Damaged;
    if (get(i16, head, 36) > get(i16, head, 40) or get(i16, head, 38) > get(i16, head, 42)) return error.Damaged;
    put(u32, head, 0, 0x10000);
    // `write` knows the sum.
    put(u32, head, 8, 0);
    // Only these bits mean something.
    put(u16, head, 16, get(u16, head, 16) & 0x381F);
    put(u16, head, 44, get(u16, head, 44) & 0x7F);
    put(u16, head, 48, 2);
    return head;
}

/// Also changes the style in `head`, so that both say the same.
fn readOs2(face: *Face, head: []u8) Error![]u8 {
    const table = try face.need("OS/2");
    var reader = Reader{ .data = table };
    var version = try reader.int(u16);
    if (version > 5) return error.Damaged;
    // Some fonts have an older one than they say. These are the numbers of the sanitizer.
    if (table.len < 96) version = @min(version, 1);
    if (table.len < 84) version = 0;
    const lengths = [_]usize{ 78, 86, 96, 96, 96, 100 };
    const os2 = try face.copy("OS/2", lengths[version]);
    put(u16, os2, 0, version);
    put(u16, os2, 4, std.math.clamp(get(u16, os2, 4), 1, 1000));
    put(u16, os2, 6, std.math.clamp(get(u16, os2, 6), 1, 9));
    // Of the bits 1, 2 and 3, only one can be there.
    const rights = get(u16, os2, 8);
    const one: u16 = if (rights & 2 != 0) 0xFFF3 else if (rights & 4 != 0) 0xFFF5 else 0xFFFF;
    put(u16, os2, 8, rights & one & 0x30F);
    // None of these is negative.
    for ([_]usize{ 10, 12, 18, 20, 26, 72 }) |at| put(i16, os2, at, @max(get(i16, os2, at), 0));
    if (version >= 2) for ([_]usize{ 86, 88 }) |at| put(i16, os2, at, @max(get(i16, os2, at), 0));
    if (get(u16, os2, 64) > get(u16, os2, 66)) put(u16, os2, 64, get(u16, os2, 66));

    // A regular font is neither bold nor italic.
    var style = get(u16, os2, 62) & 0x3FF;
    if (style & 0x40 != 0) style &= ~@as(u16, 0x21);
    put(u16, os2, 62, style);
    var old_style = get(u16, head, 44);
    if (style & 1 != 0) old_style |= 2;
    if (style & 2 != 0) old_style |= 4;
    if (style & 0x40 != 0) old_style &= ~@as(u16, 3);
    put(u16, head, 44, old_style);
    return os2;
}

/// `hhea` for lines from left to right, and `vhea` for those from top to bottom
fn readMetricsHeader(face: *Face, name: *const Tag, glyph_count: u16) Error![]u8 {
    const header = try face.copy(name, 36);
    const minor, const count = .{ get(u16, header, 2), get(u16, header, 34) };
    if (get(u16, header, 0) != 1 or get(u16, header, 32) != 0 or count == 0 or count > glyph_count) return error.Damaged;
    // There are two versions of `vhea`, 1.0 and 1.1. In `hhea`, browsers take any number here.
    if (std.mem.eql(u8, name, "vhea") and minor != 0 and minor != 0x1000) return error.Damaged;
    for ([_]usize{ 4, 8 }) |at| put(i16, header, at, @max(get(i16, header, at), 0));
    @memset(header[24..32], 0);
    return header;
}

/// How wide each glyph is, and where it begins. The last ones share one width.
fn readMetrics(face: *Face, name: *const Tag, header: []const u8, glyph_count: u16) Error![]u8 {
    const count: usize = get(u16, header, 34);
    return face.copy(name, 4 * count + 2 * (glyph_count - count));
}

fn readPost(face: *Face, glyph_count: u16, is_cff: bool) Error![]u8 {
    const header = try face.copy("post", 32);
    var version = get(u32, header, 0);
    if (version != 0x10000 and version != 0x20000 and version != 0x30000) return error.Damaged;
    if (get(i16, header, 10) < 0) put(i16, header, 10, 1);
    @memset(header[16..32], 0);
    if (version == 0x20000) {
        const table = try face.arena.dupe(u8, face.find("post").?);
        @memcpy(table[0..32], header);
        if (try hasNames(table, glyph_count) and !is_cff) return table;
        version = 0x10000;
    }
    // There are 258 standard names. Without this, a program could look for more. In a font with CFF, the names are there.
    if (is_cff or (version == 0x10000 and glyph_count > 258)) version = 0x30000;
    put(u32, header, 0, version);
    return header;
}

/// Whether each glyph has a name in this table. If it has none at all, the standard ones count.
fn hasNames(table: []const u8, glyph_count: u16) Damaged!bool {
    var reader = Reader{ .data = table, .at = 32 };
    const count = try reader.int(u16);
    if (count == 0) return if (glyph_count > 258) error.Damaged else false;
    if (count != glyph_count) return error.Damaged;
    var names = Reader{ .data = table, .at = reader.at };
    _ = try names.take(2 * @as(usize, count));
    var own: usize = 0;
    while (names.at < table.len) : (own += 1) {
        const name = try names.take(try names.int(u8));
        if (std.mem.indexOfScalar(u8, name, 0) != null) return error.Damaged;
    }
    for (0..count) |_| if (try reader.int(u16) >= 258 + own) return error.Damaged;
    return true;
}

// ============================================================================
// Names
// ============================================================================

const Name = struct {
    platform: u16,
    encoding: u16,
    language: u16,
    id: u16,
    text: []const u8,

    fn isBefore(_: void, a: Name, b: Name) bool {
        inline for (.{ "platform", "encoding", "language", "id" }) |field| {
            if (@field(a, field) != @field(b, field)) return @field(a, field) < @field(b, field);
        }
        return false;
    }
};

/// Names that nobody can read go. If one is missing that every font needs, it gets one.
fn readNames(arena: Allocator, table: []const u8) Error![]u8 {
    var reader = Reader{ .data = table };
    const format, const count, const texts_at = .{ try reader.int(u16), try reader.int(u16), try reader.int(u16) };
    if (format > 1) return error.Damaged;
    var texts = try Reader.from(table, texts_at);
    var names: std.ArrayList(Name) = .empty;
    for (0..count) |_| {
        var name = Name{ .platform = try reader.int(u16), .encoding = try reader.int(u16), .language = try reader.int(u16), .id = try reader.int(u16), .text = "" };
        const length, const at = .{ try reader.int(u16), try reader.int(u16) };
        const is_known = switch (name.platform) {
            0 => name.encoding <= 6,
            1 => name.encoding <= 32,
            3 => name.encoding <= 6 or name.encoding == 10,
            else => false,
        };
        if (!is_known) continue;
        var text = Reader.from(texts.data[texts.at..], at) catch continue;
        name.text = text.take(length) catch continue;
        if (name.id == 6) name.text = try readPostScriptName(arena, name.text, name.platform != 1) orelse continue;
        try names.append(arena, name);
    }
    // Languages by their names, for the numbers from 0x8000 on
    var languages: std.ArrayList([]const u8) = .empty;
    if (format == 1) for (0..try reader.int(u16)) |_| {
        const length, const at = .{ try reader.int(u16), try reader.int(u16) };
        var text = try Reader.from(texts.data[texts.at..], at);
        if (length > 200) return error.Damaged;
        try languages.append(arena, try text.take(length));
    };
    if (reader.at > texts_at) return error.Damaged;

    for ([_]struct { u16, []const u8 }{ .{ 1, "Web font" }, .{ 2, "Regular" }, .{ 4, "Web font" }, .{ 5, "Version 1.000" }, .{ 6, "WebFont" } }) |needed| {
        const id, const text = needed;
        const has_one = for (names.items) |name| {
            if (name.id == id and name.platform != 0) break true;
        } else false;
        if (has_one) continue;
        const wide = try arena.alloc(u8, 2 * text.len);
        for (text, 0..) |letter, i| put(u16, wide, 2 * i, letter);
        try names.append(arena, .{ .platform = 3, .encoding = 1, .language = 0x409, .id = id, .text = wide });
    }
    std.mem.sort(Name, names.items, {}, Name.isBefore);

    var out: std.ArrayList(u8) = .empty;
    const start = 6 + 12 * names.items.len + if (languages.items.len > 0) 2 + 4 * languages.items.len else 0;
    var places = Places{ .arena = arena };
    for ([_]usize{ @intFromBool(languages.items.len > 0), names.items.len, start }) |number| try append(u16, arena, &out, std.math.cast(u16, number) orelse return error.Damaged);
    for (names.items) |name| {
        for ([_]u16{ name.platform, name.encoding, name.language, name.id, @intCast(name.text.len), try places.of(name.text) }) |number| try append(u16, arena, &out, number);
    }
    if (languages.items.len > 0) {
        try append(u16, arena, &out, @intCast(languages.items.len));
        for (languages.items) |language| for ([_]u16{ @intCast(language.len), try places.of(language) }) |number| try append(u16, arena, &out, number);
    }
    try out.appendSlice(arena, places.texts.items);
    return out.items;
}

/// Where each text begins. The same text is there only once.
const Places = struct {
    arena: Allocator,
    texts: std.ArrayList(u8) = .empty,
    known: std.StringHashMapUnmanaged(u16) = .empty,

    fn of(self: *Places, text: []const u8) Error!u16 {
        const place = try self.known.getOrPut(self.arena, text);
        if (!place.found_existing) {
            place.value_ptr.* = std.math.cast(u16, self.texts.items.len) orelse return error.Damaged;
            try self.texts.appendSlice(self.arena, text);
        }
        return place.value_ptr.*;
    }
};

/// Systems look for a font by this name, so it only has letters that are safe everywhere. Null if it is none.
fn readPostScriptName(arena: Allocator, text: []const u8, is_wide: bool) Allocator.Error!?[]const u8 {
    const width: usize = if (is_wide) 2 else 1;
    if (text.len % width != 0 or text.len > 63 * width) return null;
    const name = try arena.dupe(u8, text);
    var at: usize = 0;
    while (at < name.len) : (at += width) {
        if (is_wide and name[at] != 0) return null;
        const letter = &name[at + width - 1];
        if (!std.ascii.isAlphanumeric(letter.*) and std.mem.indexOfScalar(u8, "-._~", letter.*) == null) letter.* = '_';
    }
    return name;
}

// ============================================================================
// Which glyph stands for a letter
// ============================================================================

/// No font has so many lists of letters. In each of them, a few bytes can stand for all 65536 letters.
const MAX_LISTS = 100;

/// The kinds of lists that programs use, by platform, encoding and format
const Kind = enum { unicode, variations, mac, symbols, letters, all_letters, fallback };

fn readCmap(arena: Allocator, table: []const u8, glyph_count: u16) Error![]u8 {
    var reader = Reader{ .data = table };
    if (try reader.int(u16) != 0) return error.Damaged;
    const count = try reader.int(u16);
    const Place = struct { platform: u16, encoding: u16, at: u32 };
    if (count == 0 or count > (table.len - reader.at) / 8) return error.Damaged;
    const places = try arena.alloc(Place, count);
    for (places) |*place| place.* = .{ .platform = try reader.int(u16), .encoding = try reader.int(u16), .at = try reader.int(u32) };

    var found = std.EnumArray(Kind, ?[]const u8).initFill(null);
    var seen: std.AutoHashMapUnmanaged(struct { Kind, u32 }, void) = .empty;
    for (places) |place| {
        if (place.at < reader.at) return error.Damaged;
        var start = try Reader.from(table, place.at);
        const format = try start.int(u16);
        const kind: Kind = switch (place.platform) {
            0 => switch (place.encoding) {
                0, 1 => if (format == 4) .letters else continue,
                3 => if (format == 4) .unicode else if (format == 12) .all_letters else continue,
                4 => if (format == 12) .all_letters else continue,
                5 => if (format == 14) .variations else continue,
                else => continue,
            },
            1 => if (place.encoding == 0 and format == 0) .mac else continue,
            3 => switch (place.encoding) {
                0 => if (format == 4) .symbols else continue,
                1 => if (format == 4) .letters else continue,
                10 => if (format == 12) .all_letters else if (format == 13) .fallback else continue,
                else => continue,
            },
            else => continue,
        };
        // Thousands of entries can lead to the same list.
        if ((try seen.getOrPut(arena, .{ kind, place.at })).found_existing) continue;
        if (seen.count() > MAX_LISTS) return error.Damaged;
        const length: usize = switch (format) {
            0, 4 => try start.int(u16),
            14 => try start.int(u32),
            else => blk: {
                _ = try start.int(u16);
                break :blk try start.int(u32);
            },
        };
        start.at = place.at;
        const data = try arena.dupe(u8, try start.take(length));
        switch (format) {
            0 => try checkBytes(data, glyph_count),
            4 => try checkSegments(data, glyph_count),
            12, 13 => try checkGroups(data, glyph_count, format == 12),
            else => try checkVariations(data, glyph_count),
        }
        // The ones for Windows count more than the same ones for Unicode, which come first.
        found.set(kind, data);
    }
    // A font for symbols has no list for letters.
    if (found.get(.symbols) != null) found.set(.letters, null);
    const has_letters = for ([_]Kind{ .unicode, .symbols, .letters, .all_letters, .fallback }) |kind| {
        if (found.get(kind) != null) break true;
    } else false;
    if (!has_letters) return error.Damaged;

    // First where each list is, and then the lists
    var count_of_new: u16 = 0;
    for (found.values) |list| count_of_new += @intFromBool(list != null);
    var out: std.ArrayList(u8) = .empty;
    try append(u16, arena, &out, 0);
    try append(u16, arena, &out, count_of_new);
    var at = 4 + 8 * @as(usize, count_of_new);
    for (std.enums.values(Kind)) |kind| {
        const list = found.get(kind) orelse continue;
        const platform: u16, const encoding: u16 = switch (kind) {
            .unicode => .{ 0, 3 },
            .variations => .{ 0, 5 },
            .mac => .{ 1, 0 },
            .symbols => .{ 3, 0 },
            .letters => .{ 3, 1 },
            .all_letters, .fallback => .{ 3, 10 },
        };
        try append(u16, arena, &out, platform);
        try append(u16, arena, &out, encoding);
        try append(u32, arena, &out, @intCast(at));
        at += list.len;
    }
    for (found.values) |list| if (list) |data| try out.appendSlice(arena, data);
    return out.items;
}

/// Format 0: one glyph for each of the 256 letters. If there is no such glyph, only this letter loses it, because browsers show the font.
fn checkBytes(data: []u8, glyph_count: u16) Damaged!void {
    if (data.len < 262) return error.Damaged;
    for (data[6..262]) |*glyph| {
        if (glyph.* >= glyph_count) glyph.* = 0;
    }
}

/// Format 4: segments of letters up to U+FFFF. Each one has a number to add, or its own part of a list of glyphs.
fn checkSegments(data: []u8, glyph_count: u16) Damaged!void {
    var reader = Reader{ .data = data, .at = 4 };
    // The language, which only the lists of old programs for the Mac have
    if (try reader.int(u16) != 0) return error.Damaged;
    const double = try reader.int(u16);
    const count = double / 2;
    if (double % 2 != 0 or count == 0) return error.Damaged;
    // Programs use these three numbers to search.
    const exponent = std.math.log2_int(u16, count);
    const search_range = @as(u32, 2) << exponent;
    if (try reader.int(u16) != search_range or try reader.int(u16) != exponent or try reader.int(u16) != double - search_range) return error.Damaged;
    const lasts = try reader.take(double);
    if (try reader.int(u16) != 0) return error.Damaged;
    const firsts, const deltas = .{ try reader.take(double), try reader.take(double) };
    const offsets_at = reader.at;
    const offsets = try reader.take(double);
    if (get(u16, firsts, double - 2) != 0xFFFF or get(u16, lasts, double - 2) != 0xFFFF) return error.Damaged;
    for (0..count) |i| {
        const first, const last = .{ get(u16, firsts, 2 * i), get(u16, lasts, 2 * i) };
        if (i > 0) {
            const first_before, const last_before = .{ get(u16, firsts, 2 * i - 2), get(u16, lasts, 2 * i - 2) };
            // Some fonts have the last segment twice.
            const is_repeated = i == count - 1 and first_before == 0xFFFF and last_before == 0xFFFF;
            if (!is_repeated and @min(first, last) <= last_before) return error.Damaged;
        }
        if (get(u16, offsets, 2 * i) % 2 != 0) {
            // In the last segment, some fonts have a wrong number here.
            if (i != count - 1) return error.Damaged;
            put(u16, data, offsets_at + 2 * i, 0);
        }
        const offset, const delta = .{ get(u16, offsets, 2 * i), get(u16, deltas, 2 * i) };
        // If a segment begins behind its end, no letter is in it.
        for (first..@max(first, @as(u32, last) + 1)) |letter| {
            if (offset == 0) {
                if (@as(u16, @intCast(letter)) +% delta >= glyph_count) return error.Damaged;
                continue;
            }
            const at = offsets_at + 2 * i + offset + 2 * (letter - first);
            var place = try Reader.from(data, at);
            const glyph = try place.int(u16);
            if (glyph >= glyph_count) return error.Damaged;
            // The sanitizer only checks the number in the list, but programs add another one to it. If there is no such glyph, the letter has
            // none, and the client can take another font for it. This place can also be the offset of a later segment, which comes next.
            if (glyph != 0 and glyph +% delta >= glyph_count) put(u16, data, at, 0);
        }
    }
}

/// Formats 12 and 13: groups of letters. In 12, each letter has the next glyph, and in 13, all of them have the same one.
fn checkGroups(data: []const u8, glyph_count: u16, has_next_glyphs: bool) Damaged!void {
    var reader = Reader{ .data = data, .at = 8 };
    const language, const count = .{ try reader.int(u32), try reader.int(u32) };
    if (language != 0) return error.Damaged;
    if (count == 0 or count > (data.len - reader.at) / 12) return error.Damaged;
    var next: u32 = 0;
    for (0..count) |_| {
        const first, const last, const glyph = .{ try reader.int(u32), try reader.int(u32), try reader.int(u32) };
        if (first < next or last < first or last > 0x10FFFF) return error.Damaged;
        if (glyph >= glyph_count or (has_next_glyphs and last - first >= glyph_count - glyph)) return error.Damaged;
        next = last + 1;
    }
}

/// Format 14: which glyph a letter has together with a variation selector
fn checkVariations(data: []const u8, glyph_count: u16) Damaged!void {
    var reader = Reader{ .data = data, .at = 6 };
    const count = try reader.int(u32);
    if (count == 0 or count > 259) return error.Damaged;
    var next: u32 = 0;
    var end: usize = 0;
    for (0..count) |_| {
        const selector, const ranges_at, const glyphs_at = .{ try reader.int(u24), try reader.int(u32), try reader.int(u32) };
        const is_known = switch (selector) {
            0x180B...0x180D, 0xFE00...0xFE0F, 0xE0100...0xE01EF => true,
            else => false,
        };
        if (!is_known or selector < next or (ranges_at == 0 and glyphs_at == 0)) return error.Damaged;
        next = @as(u32, selector) + 1;
        for ([_]u32{ ranges_at, glyphs_at }, [_]bool{ false, true }) |at, has_glyph| if (at != 0) {
            var list = try Reader.from(data, at);
            const length = try list.int(u32);
            if (length == 0 or length > data.len) return error.Damaged;
            var after: u32 = 1;
            for (0..length) |_| {
                const letter: u32 = try list.int(u24);
                const last = if (has_glyph) letter else letter + try list.int(u8);
                if (letter < after or last > 0x10FFFF) return error.Damaged;
                after = last + 1;
                if (!has_glyph) continue;
                const glyph = try list.int(u16);
                if (glyph == 0 or glyph >= glyph_count) return error.Damaged;
            }
            end = list.at;
        };
    }
    if (end != data.len) return error.Damaged;
}

// ============================================================================
// Hints for small screens, and pairs of letters that are closer to each other
// ============================================================================

/// Nobody can say beforehand what these programs do, so only their size is checked, as in Chrome and Firefox.
fn addHints(face: *Face) Error!void {
    for ([_]*const Tag{ "cvt ", "fpgm", "prep" }) |name| if (face.find(name)) |table| {
        if (table.len >= 128 * 1024 or (std.mem.eql(u8, name, "cvt ") and table.len % 2 != 0)) return error.Damaged;
        try face.add(name, table);
    };
    const gasp = face.find("gasp") orelse return;
    var reader = Reader{ .data = gasp };
    const version, const count = .{ try reader.int(u16), try reader.int(u16) };
    var last: ?u16 = null;
    for (0..count) |_| {
        const size = try reader.int(u16);
        if (last != null and size <= last.?) return;
        last = size;
        _ = try reader.int(u16);
    }
    if (version <= 1 and last == 0xFFFF) try face.add("gasp", gasp[0..reader.at]);
}

/// Only the kind of list that all programs know. Null if there is none, or if nobody could read it.
fn readKerning(arena: Allocator, table: []const u8) Error!?[]u8 {
    var reader = Reader{ .data = table };
    if (try reader.int(u16) != 0) return null;
    const count = try reader.int(u16);
    var out: std.ArrayList(u8) = .empty;
    try append(u32, arena, &out, 0);
    var kept: u16 = 0;
    for (0..count) |_| {
        const at = reader.at;
        const version, const length, const coverage = .{ try reader.int(u16), try reader.int(u16), try reader.int(u16) };
        if (version != 0 or coverage & 1 == 0 or coverage >> 8 != 0) {
            if (length < 6) return null;
            reader = Reader.from(table, at + length) catch return null;
            continue;
        }
        if (at + length > table.len) return error.Damaged;
        const pairs = try reader.int(u16);
        // More do not fit into its length, which some fonts have all the same.
        if (coverage & 0xF0 != 0 or pairs == 0 or pairs > 10920) return null;
        // Three numbers for a search. As in browsers, the first and the last one can be wrong, and are put right.
        const exponent = std.math.log2_int(u16, pairs);
        const search_range = @as(u16, 6) << exponent;
        _ = try reader.int(u16);
        if (try reader.int(u16) != exponent) return error.Damaged;
        _ = try reader.int(u16);
        const list = try reader.take(6 * @as(usize, pairs));
        for (1..pairs) |i| if (get(u32, list, 6 * i) <= get(u32, list, 6 * i - 6)) return null;
        for ([_]u16{ 0, @intCast(14 + list.len), coverage, pairs, search_range, exponent, 6 * pairs - search_range }) |number| try append(u16, arena, &out, number);
        try out.appendSlice(arena, list);
        kept += 1;
    }
    if (kept == 0) return null;
    put(u16, out.items, 2, kept);
    return out.items;
}

// ============================================================================
// Tests
// ============================================================================

/// Numbers of two bytes, as they stand in a font
pub inline fn words(comptime numbers: []const i32) *const [2 * numbers.len]u8 {
    comptime {
        var bytes: [2 * numbers.len]u8 = undefined;
        for (numbers, 0..) |number, i| put(u16, &bytes, 2 * i, @truncate(@as(u32, @bitCast(number))));
        const all = bytes;
        return &all;
    }
}

const triangle = words(&.{ 1, 0, 0, 500, 700, 2, 0 }) ++ "\x01\x01\x01" ++ words(&.{ 0, 500, -250, 0, 0, 700 });
const two_triangles = words(&.{ -1, 0, 0, 1000, 700, 0x23, 1, 0, 0, 0x03, 1, 500, 0 });
const letters = words(&.{ 4, 40, 0, 6, 4, 1, 2, ' ', 'B', 0xFFFF, 0, ' ', 'A', 0xFFFF, 3 - ' ', 1 - 'A', 1, 0, 0, 0 });

/// The tables of a small font. It has four glyphs: nothing, a triangle for "A", two of them for "B", and a space.
const small_font = [_]Table{
    .{ .tag = "OS/2".*, .data = words(&.{ 4, 600, 400, 5, 0, 650, 600, 0, 75, 650, 600, 0, 350, 50, 300, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0x4142, 0x4344, 0x40, ' ', 'B', 800, -200, 0, 800, 200, 1, 0, 500, 700, 0, ' ', 0, 0, 0 }) },
    .{ .tag = "cmap".*, .data = words(&.{ 0, 1, 3, 1, 0, 12 }) ++ letters },
    .{ .tag = "glyf".*, .data = triangle ++ "\x00\x00\x00" ++ two_triangles ++ "\x00\x00" },
    .{ .tag = "head".*, .data = words(&.{ 1, 0, 1, 0, 0, 0, 0x5F0F, 0x3CF5, 3, 1000, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1000, 700, 0, 8, 2, 0, 0 }) },
    .{ .tag = "hhea".*, .data = words(&.{ 1, 0, 800, -200, 0, 1100, 0, 0, 1000, 1, 0, 0, 0, 0, 0, 0, 0, 3 }) },
    .{ .tag = "hmtx".*, .data = words(&.{ 300, 0, 600, 0, 1100, 0, 0 }) },
    .{ .tag = "loca".*, .data = words(&.{ 0, 0, 16, 30, 30 }) },
    .{ .tag = "maxp".*, .data = words(&.{ 1, 0, 4, 3, 1, 6, 2, 1, 0, 0, 0, 0, 0, 0, 2, 1 }) },
    .{ .tag = "name".*, .data = words(&.{ 0, 5, 66, 3, 1, 0x409, 1, 10, 0, 3, 1, 0x409, 2, 14, 10, 3, 1, 0x409, 4, 10, 0, 3, 1, 0x409, 5, 2, 24, 3, 1, 0x409, 6, 10, 0, 'S', 'm', 'a', 'l', 'l', 'R', 'e', 'g', 'u', 'l', 'a', 'r', '1' }) },
    .{ .tag = "post".*, .data = words(&.{ 3, 0, 0, 0, -100, 50, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }) },
};

/// The engine finds nothing to change in this one.
pub const small_file: []const u8 = blk: {
    @setEvalBranchQuota(20_000);
    var file: [sizeOfFile(&small_font)]u8 = @splat(0);
    fill(&file, "\x00\x01\x00\x00", &small_font);
    const all = file;
    break :blk &all;
};

/// A test puts a font together from tables, and gets the tables of the new one.
pub const TestFont = struct {
    arena_state: std.heap.ArenaAllocator,
    tables: std.ArrayList(Table) = .empty,

    pub fn start() TestFont {
        var self = TestFont{ .arena_state = .init(std.testing.allocator) };
        self.tables.appendSlice(self.arena_state.allocator(), &small_font) catch @panic("out of memory");
        return self;
    }

    pub fn end(self: *TestFont) void {
        self.arena_state.deinit();
    }

    /// Without `data`, the font has no such table.
    pub fn set(self: *TestFont, name: *const Tag, data: ?[]const u8) !void {
        for (self.tables.items, 0..) |*table, i| if (std.mem.eql(u8, &table.tag, name)) {
            if (data) |new| table.data = new else _ = self.tables.orderedRemove(i);
            return;
        };
        try self.tables.append(self.arena_state.allocator(), .{ .tag = name.*, .data = data orelse return });
    }

    /// A copy of the table that the test can change
    pub fn open(self: *TestFont, name: *const Tag) ![]u8 {
        for (self.tables.items) |*table| if (std.mem.eql(u8, &table.tag, name)) {
            const copy = try self.arena_state.allocator().dupe(u8, table.data);
            table.data = copy;
            return copy;
        };
        return error.NoSuchTable;
    }

    /// The new ones have nothing to draw.
    pub fn setGlyphCount(self: *TestFont, count: u16) !void {
        const arena = self.arena_state.allocator();
        put(u16, try self.open("maxp"), 4, count);
        var hmtx: std.ArrayList(u8) = .empty;
        try hmtx.appendSlice(arena, small_font[5].data);
        try hmtx.appendNTimes(arena, 0, 2 * (@as(usize, count) - 4));
        try self.set("hmtx", hmtx.items);
        var loca: std.ArrayList(u8) = .empty;
        try loca.appendSlice(arena, small_font[6].data);
        for (4..count) |_| try append(u16, arena, &loca, 30);
        try self.set("loca", loca.items);
    }

    pub fn file(self: *TestFont) ![]u8 {
        return write(self.arena_state.allocator(), "\x00\x01\x00\x00", self.tables.items);
    }

    /// What `rewrite` makes of it. It never changes anything a second time.
    pub fn rewritten(self: *TestFont) !Face {
        const arena = self.arena_state.allocator();
        const first = try rewrite(arena, try self.file(), 1 << 20);
        if (first != .font) return error.Damaged;
        const second = try rewrite(arena, first.font, 1 << 20);
        try std.testing.expectEqualSlices(u8, first.font, second.font);
        try std.testing.expectEqual(0xB1B0AFBA, sumOf(first.font));
        var broken: ?Tag = null;
        return .{ .arena = arena, .old = try readFile(arena, first.font, 1 << 20, &broken) };
    }

    pub fn expectTable(self: *TestFont, name: *const Tag, expected: ?[]const u8) !void {
        errdefer std.debug.print("in {s}\n", .{name});
        var new = try self.rewritten();
        if (expected) |data| try std.testing.expectEqualSlices(u8, data, new.find(name) orelse return error.NoSuchTable) else try std.testing.expectEqual(null, new.find(name));
    }

    pub fn expectDamaged(self: *TestFont, name: ?*const Tag) !void {
        const result = try rewrite(self.arena_state.allocator(), try self.file(), 1 << 20);
        if (result != .damaged) return error.NobodySeesTheDamage;
        if (name) |tag| try std.testing.expectEqualStrings(tag, &(result.damaged orelse return error.TheWholeFile)) else try std.testing.expectEqual(null, result.damaged);
    }
};

test "a good font stays as it is, and only the known tables go on" {
    const same = (try rewrite(std.testing.allocator, small_file, small_file.len)).font;
    defer std.testing.allocator.free(same);
    try std.testing.expectEqualSlices(u8, small_file, same);

    var font = TestFont.start();
    defer font.end();
    // Every glyph begins at a place that all programs like.
    try font.set("glyf", triangle ++ "\x00" ++ two_triangles);
    try font.set("loca", words(&.{ 0, 0, 15, 28, 28 }));
    try font.expectTable("glyf", small_font[2].data);
    try font.expectTable("loca", small_font[6].data);
    // The tables for layout and color are for the client to check. The ones for another kind of outlines go.
    for ([_]*const Tag{ "GPOS", "COLR", "gvar", "FFTM", "CFF ", "CFF2" }, [_]bool{ true, true, true, false, false, false }) |name, goes_on| {
        try font.set(name, "broken");
        try font.expectTable(name, if (goes_on) "broken" else null);
    }
}

test "a font with a broken table never reaches the client" {
    const Case = struct { *const Tag, usize, i32, ?*const Tag };
    for ([_]Case{
        // Which kind of table it is
        .{ "maxp", 0, 2, null },
        .{ "head", 0, 2, null },
        .{ "hhea", 0, 2, null },
        .{ "OS/2", 0, 6, null },
        .{ "cmap", 0, 1, null },
        .{ "name", 0, 2, null },
        .{ "post", 0, 4, null },
        .{ "head", 14, 0, null },
        .{ "head", 52, 1, null },
        .{ "hhea", 32, 1, null },
        // Numbers that cannot be
        .{ "maxp", 4, 0, null },
        .{ "hhea", 34, 0, null },
        .{ "hhea", 34, 5, null },
        .{ "vhea", 2, 1, null },
        .{ "head", 18, 15, null },
        .{ "head", 18, 16385, null },
        .{ "head", 36, 1001, null },
        .{ "head", 50, 2, null },
        // Places outside of the table, or before the one before
        .{ "loca", 8, 100, "glyf" },
        .{ "loca", 4, 29, "glyf" },
        .{ "loca", 8, 29, null },
        .{ "cmap", 10, 60, null },
        .{ "cmap", 10, 4, null },
        .{ "name", 4, 65, null },
        // The box of a glyph, its lines, its flags, and the glyph in another one
        .{ "glyf", 2, 501, null },
        .{ "glyf", 0, -2, null },
        // Also if it has no lines at all
        .{ "loca", 4, 17, "glyf" },
        .{ "glyf", 10, 0xFFFF, null },
        .{ "glyf", 12, 100, null },
        .{ "glyf", 14, 0x8101, null },
        .{ "glyf", 14, 0x0900, null },
        .{ "glyf", 44, 4, null },
        .{ "glyf", 44, 2, null },
        // Letters: the numbers for a search, their order, and glyphs that do not exist
        .{ "cmap", 20, 2, null },
        .{ "cmap", 22, 2, null },
        .{ "cmap", 28, ' ', null },
        .{ "cmap", 42, 4 - 'A', null },
        .{ "cmap", 48, 3, null },
        .{ "cmap", 48, 200, null },
    }) |case| {
        errdefer std.debug.print("{s} at {d}: {d}\n", .{ case[0], case[1], case[2] });
        var font = TestFont.start();
        defer font.end();
        if (std.mem.eql(u8, case[0], "vhea")) {
            try font.set("vhea", small_font[4].data);
            try font.set("vmtx", small_font[5].data);
        }
        put(u16, try font.open(case[0]), case[1], @truncate(@as(u32, @bitCast(case[2]))));
        try font.expectDamaged(case[3] orelse case[0]);
    }
    // Every table is needed, and has to be whole.
    for (small_font) |table| {
        errdefer std.debug.print("{s}\n", .{&table.tag});
        var font = TestFont.start();
        defer font.end();
        try font.set(&table.tag, table.data[0 .. table.data.len / 2]);
        try font.expectDamaged(&table.tag);
        try font.set(&table.tag, null);
        const has_outlines = std.mem.eql(u8, &table.tag, "glyf") or std.mem.eql(u8, &table.tag, "loca");
        try font.expectDamaged(if (has_outlines) null else &table.tag);
    }
}

test "numbers that are only wrong are put right" {
    const Case = struct { *const Tag, usize, i32, i32 };
    for ([_]Case{
        .{ "OS/2", 4, 0, 1 },          .{ "OS/2", 4, 2000, 1000 },    .{ "OS/2", 6, 12, 9 },     .{ "OS/2", 8, 0x100E, 2 },
        .{ "OS/2", 10, -1, 0 },        .{ "OS/2", 62, 0x1061, 0x40 }, .{ "OS/2", 64, 'Z', 'B' }, .{ "OS/2", 72, -1, 0 },
        .{ "OS/2", 86, -1, 0 },        .{ "hhea", 4, -1, 0 },         .{ "hhea", 24, 1, 0 },     .{ "head", 16, 0xFFFF, 0x381F },
        .{ "head", 44, 0xFFFF, 0x7C }, .{ "head", 48, 0, 2 },         .{ "post", 10, -5, 1 },    .{ "post", 16, 1, 0 },
        // How much memory the glyphs need
        .{ "maxp", 6, 1, 3 },          .{ "maxp", 8, 0, 1 },          .{ "maxp", 10, 5, 6 },     .{ "maxp", 12, 1, 2 },
        .{ "maxp", 14, 3, 2 },         .{ "maxp", 14, 0, 1 },         .{ "maxp", 28, 1, 2 },     .{ "maxp", 30, 0, 1 },
        // The box around a glyph
        .{ "glyf", 4, 10, 0 },         .{ "glyf", 6, 499, 500 },      .{ "glyf", 8, 1, 700 },
    }) |case| {
        errdefer std.debug.print("{s} at {d}: {d}\n", .{ case[0], case[1], case[2] });
        var font = TestFont.start();
        defer font.end();
        put(u16, try font.open(case[0]), case[1], @truncate(@as(u32, @bitCast(case[2]))));
        var new = try font.rewritten();
        try std.testing.expectEqual(@as(u16, @truncate(@as(u32, @bitCast(case[3])))), get(u16, try new.need(case[0]), case[1]));
    }
    // A program puts the glyph at the left edge of its box. So if that moves, the glyph has to stay.
    var font = TestFont.start();
    defer font.end();
    put(u16, try font.open("glyf"), 2, 100);
    try font.expectTable("hmtx", words(&.{ 300, 0, 600, -100, 1100, 0, 0 }));
    // Both say whether a font is italic.
    put(u16, try font.open("OS/2"), 62, 1);
    var new = try font.rewritten();
    try std.testing.expectEqual(2, get(u16, try new.need("head"), 44));
    // An older version has fewer numbers.
    for ([_]u16{ 5, 4, 2, 1, 0 }, [_]usize{ 100, 96, 96, 86, 78 }) |version, length| {
        try font.set("OS/2", small_font[0].data[0..78] ++ @as([22]u8, @splat(0)));
        put(u16, try font.open("OS/2"), 0, version);
        new = try font.rewritten();
        try std.testing.expectEqual(length, (try new.need("OS/2")).len);
    }
    // Some fonts have an old one, but say that it is newer. That is only fine if it ends where an older version does, or a bit later.
    for ([_]struct { usize, u16, ?u16 }{ .{ 95, 4, 1 }, .{ 86, 5, 1 }, .{ 83, 4, 0 }, .{ 78, 1, 0 }, .{ 85, 4, null }, .{ 96, 5, null }, .{ 77, 0, null } }) |case| {
        const length, const version, const expected = case;
        errdefer std.debug.print("version {d} with {d} bytes\n", .{ version, length });
        try font.set("OS/2", small_font[0].data[0..length]);
        put(u16, try font.open("OS/2"), 0, version);
        if (expected) |known| {
            new = try font.rewritten();
            try std.testing.expectEqual(known, get(u16, try new.need("OS/2"), 0));
        } else try font.expectDamaged("OS/2");
    }
}

test "the tables for lines from top to bottom go together" {
    var font = TestFont.start();
    defer font.end();
    try font.set("vhea", small_font[4].data);
    try font.expectTable("vhea", null);
    try font.set("vmtx", small_font[5].data);
    try font.expectTable("vhea", small_font[4].data);
    try font.expectTable("vmtx", small_font[5].data);
    try font.set("vhea", null);
    try font.expectDamaged("vhea");
}

test "a glyph can have hints, and others in it, but not itself" {
    var font = TestFont.start();
    defer font.end();
    // It has a program of two bytes. A flag can stand for several points, and a step can be short, or not there at all.
    const other_shape = words(&.{ 1, 0, 0, 500, 700, 3, 2 }) ++ "\xB0\x2D" ++ "\x01\x33\x09\x01" ++ words(&.{0}) ++ "\xFF" ++ words(&.{ 245, -250, 0, 0, 700 }) ++ "\x00\x00\x00";
    try font.set("glyf", other_shape ++ two_triangles ++ "\x00\x00");
    try font.set("loca", words(&.{ 0, 0, 18, 32, 32 }));
    var new = try font.rewritten();
    try std.testing.expectEqualSlices(u8, other_shape ++ two_triangles ++ "\x00\x00", try new.need("glyf"));
    for ([_]usize{ 6, 10, 26 }, [_]u16{ 4, 8, 2 }) |at, value| try std.testing.expectEqual(value, get(u16, try new.need("maxp"), at));

    // One in another one, and so on. With two of the one before in each glyph, a small file could stand for millions of points.
    const count = 66;
    const arena = font.arena_state.allocator();
    for ([_]struct { usize, usize, bool }{ .{ 64, 1, true }, .{ 65, 1, false }, .{ 14, 2, true }, .{ 15, 2, false } }) |case| {
        const levels, const parts, const fits = case;
        errdefer std.debug.print("with {d} levels of {d}\n", .{ levels, parts });
        var glyf: std.ArrayList(u8) = .empty;
        var loca: std.ArrayList(u8) = .empty;
        try append(u32, arena, &loca, 0);
        try glyf.appendSlice(arena, triangle ++ "\x00\x00\x00");
        for (1..levels + 1) |i| {
            try append(u16, arena, &loca, @intCast(glyf.items.len / 2));
            try glyf.appendSlice(arena, words(&.{ -1, 0, 0, 0, 0 }));
            for (0..parts) |part| for ([_]usize{ if (part + 1 < parts) 0x20 else 0, i, 0 }) |number| try append(u16, arena, &glyf, @intCast(number));
        }
        while (loca.items.len < 2 * (count + 2)) try append(u16, arena, &loca, @intCast(glyf.items.len / 2));
        try font.setGlyphCount(count + 1);
        try font.set("glyf", glyf.items);
        try font.set("loca", loca.items);
        if (fits) {
            new = try font.rewritten();
            // The font says 6 points itself, which is enough for one triangle.
            const points = @max(6, 3 * std.math.pow(usize, parts, levels));
            for ([_]usize{ 10, 30 }, [_]usize{ points, levels }) |at, value| try std.testing.expectEqual(value, get(u16, try new.need("maxp"), at));
        } else try font.expectDamaged("glyf");
    }
}

test "of the lists of letters, only the known ones go on" {
    var font = TestFont.start();
    defer font.end();
    const groups = words(&.{ 12, 0, 0, 28, 0, 0, 0, 1, 1, 0xF600, 1, 0xF601, 0, 1 });
    const one_glyph = words(&.{ 13, 0, 0, 28, 0, 0, 0, 1, 0, 0, 0, 0xFFFF, 0, 1 });
    const variations = words(&.{ 14, 0, 38, 0, 1 }) ++ "\x00\xFE\x0F" ++ words(&.{ 0, 21, 0, 29 }) ++ words(&.{ 0, 1 }) ++ "\x00\x00\x41\x01" ++ words(&.{ 0, 1 }) ++ "\x00\x00\x42" ++ words(&.{3});
    const bytes = words(&.{ 0, 262, 0 }) ++ @as([256]u8, @splat(3));
    const Entry = struct { [2]u16, []const u8 };
    const arena = font.arena_state.allocator();
    for ([_]struct { []const Entry, []const Entry }{
        .{ &.{ .{ .{ 0, 3 }, letters }, .{ .{ 3, 1 }, letters } }, &.{ .{ .{ 0, 3 }, letters }, .{ .{ 3, 1 }, letters } } },
        // The older numbers for the same thing become the usual ones.
        .{ &.{.{ .{ 0, 1 }, letters }}, &.{.{ .{ 3, 1 }, letters }} },
        .{ &.{ .{ .{ 0, 4 }, groups }, .{ .{ 1, 0 }, bytes } }, &.{ .{ .{ 1, 0 }, bytes }, .{ .{ 3, 10 }, groups } } },
        .{ &.{ .{ .{ 0, 5 }, variations }, .{ .{ 3, 10 }, one_glyph } }, &.{ .{ .{ 0, 5 }, variations }, .{ .{ 3, 10 }, one_glyph } } },
        .{ &.{ .{ .{ 1, 7 }, "\x00\x06" }, .{ .{ 3, 0 }, letters }, .{ .{ 3, 1 }, letters } }, &.{.{ .{ 3, 0 }, letters }} },
        .{ &.{.{ .{ 1, 0 }, bytes }}, &.{} },
        .{ &.{.{ .{ 3, 4 }, letters }}, &.{} },
    }, 0..) |case, number| {
        errdefer std.debug.print("in case {d}\n", .{number});
        var tables: [2][]const u8 = undefined;
        for (&tables, [_][]const Entry{ case[0], case[1] }) |*table, entries| {
            var out: std.ArrayList(u8) = .empty;
            try append(u32, arena, &out, @intCast(entries.len));
            var at = 4 + 8 * entries.len;
            for (entries) |entry| {
                for (entry[0]) |part| try append(u16, arena, &out, part);
                try append(u32, arena, &out, @intCast(at));
                at += entry[1].len;
            }
            for (entries) |entry| try out.appendSlice(arena, entry[1]);
            table.* = out.items;
        }
        try font.set("cmap", tables[0]);
        if (case[1].len > 0) try font.expectTable("cmap", tables[1]) else try font.expectDamaged("cmap");
    }
    // The good list for letters comes first, so that only the other one can be wrong.
    const start = words(&.{ 0, 2, 3, 1, 0, 20 });
    const expectBroken = struct {
        fn expectBroken(a_font: *TestFont, list: []const u8) !void {
            const place = switch (list[1]) {
                0 => words(&.{ 1, 0, 0, 20 + letters.len }),
                4 => words(&.{ 3, 1, 0, 20 + letters.len }),
                14 => words(&.{ 0, 5, 0, 20 + letters.len }),
                else => words(&.{ 3, 10, 0, 20 + letters.len }),
            };
            try a_font.set("cmap", try std.mem.concat(a_font.arena_state.allocator(), u8, &.{ start, place, letters, list }));
            try a_font.expectDamaged("cmap");
        }
    }.expectBroken;
    for ([_]struct { []const u8, usize, u8 }{
        // Groups that go back, or to a glyph that does not exist
        .{ groups, 21, 0xF7 },  .{ groups, 27, 3 },     .{ groups, 15, 2 },     .{ one_glyph, 27, 4 },
        // Selectors and letters with their glyphs
        .{ variations, 9, 0 },  .{ variations, 24, 2 }, .{ variations, 37, 4 }, .{ variations, 16, 0xFF },
        .{ variations, 11, 0 }, .{ variations, 27, 0 }, .{ variations, 37, 0 }, .{ variations, 5, 39 },
        // Only old programs have a language here.
        .{ letters, 5, 1 },     .{ groups, 11, 1 },     .{ one_glyph, 11, 1 },
    }, 0..) |case, number| {
        errdefer std.debug.print("in broken case {d}\n", .{number});
        const list = try std.mem.concat(arena, u8, &.{ case[0], "\x00" });
        list[case[1]] = case[2];
        try expectBroken(&font, list);
    }
    // Every one of them can say that it ends even before its own first numbers do.
    for ([_][]const u8{ bytes, letters, groups, one_glyph, variations }) |whole| for (0..16) |length| {
        errdefer std.debug.print("in format {d} with {d} bytes\n", .{ whole[1], length });
        const list = try arena.dupe(u8, whole);
        list[if (whole[1] == 12 or whole[1] == 13) 7 else if (whole[1] == 14) 5 else 3] = @intCast(length);
        if (whole[1] == 0) list[2] = 0;
        try expectBroken(&font, list);
    };
}

test "a letter leads to a glyph, however it is written" {
    var font = TestFont.start();
    defer font.end();
    const arena = font.arena_state.allocator();
    // "A" and "B" have a list of their own, and a program adds a number to what is in there. The font has four glyphs.
    for ([_]struct { i32, [2]i32, ?[2]i32 }{
        .{ 0, .{ 1, 2 }, .{ 1, 2 } },
        .{ 1, .{ 1, 2 }, .{ 1, 2 } },
        .{ -1, .{ 1, 2 }, .{ 1, 2 } },
        // Here, "B" would get the fifth one. Browsers show the rest of the font, so only this letter loses its glyph.
        .{ 2, .{ 1, 2 }, .{ 1, 0 } },
        // Nothing is added to a zero, because it stands for no glyph.
        .{ 1000, .{ 0, 2 }, .{ 0, 0 } },
        .{ -1, .{ 1, 4 }, null },
    }, 0..) |case, number| {
        errdefer std.debug.print("in case {d}\n", .{number});
        const cmapOf = struct {
            fn cmapOf(an_arena: Allocator, added: i32, glyphs: [2]i32) ![]u8 {
                const cmap = try an_arena.dupe(u8, words(&.{ 0, 1, 3, 1, 0, 12, 4, 36, 0, 4, 4, 1, 0, 'B', 0xFFFF, 0, 'A', 0xFFFF, 0, 1, 4, 0, 0, 0 }));
                for ([_]i32{ added, glyphs[0], glyphs[1] }, [_]usize{ 36, 44, 46 }) |value, at| put(u16, cmap, at, @truncate(@as(u32, @bitCast(value))));
                return cmap;
            }
        }.cmapOf;
        try font.set("cmap", try cmapOf(arena, case[0], case[1]));
        if (case[2]) |glyphs| try font.expectTable("cmap", try cmapOf(arena, case[0], glyphs)) else try font.expectDamaged("cmap");
    }
    // The old list for the Mac has one byte for each letter. This one says that "B" has the fifth glyph.
    const old_list = try std.mem.concat(arena, u8, &.{ words(&.{ 0, 2, 1, 0, 0, 20, 3, 1, 0, 282, 0, 262, 0 }), &@as([256]u8, @splat(3)), letters });
    old_list[26 + 'B'] = 4;
    try font.set("cmap", old_list);
    const without_the_wrong_one = try arena.dupe(u8, old_list);
    without_the_wrong_one[26 + 'B'] = 0;
    try font.expectTable("cmap", without_the_wrong_one);
    // No letter is in a segment that begins behind its end. The rest of the font is fine, also in browsers.
    const without_b = try arena.dupe(u8, small_font[1].data);
    put(u16, without_b, 36, 'C');
    try font.set("cmap", without_b);
    try font.expectTable("cmap", without_b);
}

test "nobody has to go through thousands of lists of letters" {
    var font = TestFont.start();
    defer font.end();
    const arena = font.arena_state.allocator();
    // Each of these lists is short, but it takes a while to look at all 65536 letters in it.
    const all_letters = words(&.{ 4, 32, 0, 4, 4, 1, 0, 0xFFFE, 0xFFFF, 0, 0, 0xFFFF, 0, 1, 0, 0 });
    for ([_]usize{ 3, 101 }) |count| {
        var cmap: std.ArrayList(u8) = .empty;
        try append(u32, arena, &cmap, @intCast(count));
        for (0..count) |i| {
            try cmap.appendSlice(arena, words(&.{ 3, 1 }));
            try append(u32, arena, &cmap, @intCast(4 + 8 * count + all_letters.len * i));
        }
        for (0..count) |_| try cmap.appendSlice(arena, all_letters);
        try font.set("cmap", cmap.items);
        try font.setGlyphCount(0xFFFF);
        if (count == 3) _ = try font.rewritten() else try font.expectDamaged("cmap");
    }
}

test "names that nobody can read go, and the ones that every font needs are there" {
    var font = TestFont.start();
    defer font.end();
    // The first text is there twice, one is outside of the table, and one is of a system that does not exist any more.
    const texts = "\x00A\x00b" ++ "Ab c";
    try font.set("name", words(&.{ 0, 7, 90, 3, 1, 0x409, 1, 4, 0, 1, 0, 0, 1, 4, 4, 1, 0, 0, 6, 4, 4, 3, 1, 0x409, 4, 4, 0, 3, 1, 0x409, 5, 4, 5, 2, 1, 0, 2, 4, 4, 3, 1, 0x409, 300, 4, 0 }) ++ texts);
    try font.expectTable("name", words(&.{ 0, 7, 90, 1, 0, 0, 1, 4, 0, 1, 0, 0, 6, 4, 4, 3, 1, 0x409, 1, 4, 8, 3, 1, 0x409, 2, 14, 12, 3, 1, 0x409, 4, 4, 8, 3, 1, 0x409, 5, 26, 26, 3, 1, 0x409, 300, 4, 8 }) ++
        "Ab c" ++ "Ab_c" ++ "\x00A\x00b" ++ "\x00R\x00e\x00g\x00u\x00l\x00a\x00r" ++ "\x00V\x00e\x00r\x00s\x00i\x00o\x00n\x00 \x001\x00.\x000\x000\x000");
}

test "every glyph has a name, or none of them has one" {
    var font = TestFont.start();
    defer font.end();
    const arena = font.arena_state.allocator();
    const header = try arena.dupe(u8, small_font[9].data);
    header[1] = 2;
    const good = words(&.{ 4, 0, 36, 258, 259 }) ++ "\x03one" ++ "\x03two";
    try font.set("post", try std.mem.concat(arena, u8, &.{ header, good }));
    try font.expectTable("post", try std.mem.concat(arena, u8, &.{ header, good }));
    for ([_][]const u8{
        // For three glyphs only, a name that is not there, one that is longer than the table, and one with a zero in it
        words(&.{ 3, 0, 36, 258 }) ++ "\x03one",
        words(&.{ 4, 0, 36, 258, 260 }) ++ "\x03one" ++ "\x03two",
        words(&.{ 4, 0, 36, 258, 259 }) ++ "\x03one" ++ "\x04two",
        words(&.{ 4, 0, 36, 258, 259 }) ++ "\x03o\x00e" ++ "\x03two",
    }, 0..) |names, number| {
        errdefer std.debug.print("in case {d}\n", .{number});
        try font.set("post", try std.mem.concat(arena, u8, &.{ header, names }));
        try font.expectDamaged("post");
    }
    // Without any, the standard ones count. There are only 258 of them.
    const without_names = small_font[9].data;
    const standard = try arena.dupe(u8, header);
    standard[1] = 1;
    try font.set("post", try std.mem.concat(arena, u8, &.{ header, "\x00\x00" }));
    try font.expectTable("post", standard);
    try font.setGlyphCount(259);
    try font.expectDamaged("post");
    try font.set("post", standard);
    try font.expectTable("post", without_names);
    try font.setGlyphCount(258);
    try font.expectTable("post", standard);

    // A font with the other kind of outlines has the names there. Those in `post` go, but have to be fine all the same.
    var other = TestFont.start();
    defer other.end();
    try other.set("glyf", null);
    try other.set("loca", null);
    try other.set("CFF2", "outlines");
    try other.set("post", try std.mem.concat(arena, u8, &.{ header, good }));
    try other.expectTable("post", without_names);
    try other.set("post", header);
    try other.expectDamaged("post");
}

test "pairs of letters and hints go on if programs can read them" {
    var font = TestFont.start();
    defer font.end();
    const pairs = words(&.{ 1, 2, -50, 2, 1, -40, 2, 2, 10 });
    const kern = words(&.{ 0, 1, 0, 32, 1, 3, 12, 1, 6 }) ++ pairs;
    try font.set("kern", words(&.{ 0, 2, 0, 8, 0, 0, 0, 32, 1, 3, 9, 1, 9 }) ++ pairs);
    try font.expectTable("kern", kern);
    // Nobody can search in a list without an order, and nobody can find what comes after a list that is too short to be one. The font is
    // fine without them.
    for ([_][]const u8{ words(&.{ 0, 1, 0, 32, 1, 3, 12, 1, 6, 1, 2, -50, 1, 1, -40, 2, 2, 10 }), words(&.{ 0, 2, 0, 5, 0, 0, 0, 32, 1, 3, 12, 1, 6 }) ++ pairs }) |table| {
        try font.set("kern", table);
        try font.expectTable("kern", null);
    }
    for ([_][]const u8{ kern[0 .. kern.len - 1], words(&.{ 0, 1, 0, 33, 1, 3, 12, 1, 6 }) ++ pairs, words(&.{ 0, 1, 0, 32, 1, 3, 12, 2, 6 }) ++ pairs }) |table| {
        try font.set("kern", table);
        try font.expectDamaged("kern");
    }
    try font.set("kern", null);

    const gasp = words(&.{ 1, 2, 8, 2, 0xFFFF, 15 });
    for ([_]*const Tag{ "cvt ", "fpgm", "prep", "gasp" }, [_][]const u8{ "\x00\x01", "\x2D", "\xB0\x01\x2D", gasp }) |name, table| {
        try font.set(name, table);
        try font.expectTable(name, table);
    }
    try font.set("gasp", gasp[0..8] ++ words(&.{ 7, 15 }));
    try font.expectTable("gasp", null);
    try font.set("cvt ", "\x00\x01\x02");
    try font.expectDamaged("cvt ");
}

test "a font can come packed, or with others in one file" {
    var font = TestFont.start();
    defer font.end();
    const arena = font.arena_state.allocator();
    const plain = small_file;
    const expected = small_file;

    var packed_file: std.ArrayList(u8) = .empty;
    try packed_file.appendSlice(arena, "wOFF\x00\x01\x00\x00" ++ words(&.{ 0, 0, small_font.len }) ++ @as([30 + 20 * small_font.len]u8, @splat(0)));
    for (small_font, 0..) |table, i| {
        const data = if (std.mem.eql(u8, &table.tag, "post")) "\x78\xDA\x63\x60\x66\x00\x83\xFF\x73\x18\x8C\x18\xB0\x00\x00\x2A\x83\x01\xD1" else table.data;
        const record = packed_file.items[44 + 20 * i ..][0..20];
        record[0..4].* = table.tag;
        for ([_]usize{ packed_file.items.len, data.len, table.data.len }, 1..) |number, j| put(u32, record, 4 * j, @intCast(number));
        try packed_file.appendSlice(arena, data);
        try packed_file.appendNTimes(arena, 0, roundUp(data.len) - data.len);
    }
    put(u32, packed_file.items, 8, @intCast(packed_file.items.len));
    try std.testing.expectEqualSlices(u8, expected, (try rewrite(arena, packed_file.items, 1 << 20)).font);
    try std.testing.expectEqual(.too_large, try rewrite(arena, packed_file.items, 200));
    // The last number of a packed table is a sum, which says whether everything has come as it was.
    const post = packed_file.items[44 + 20 * (small_font.len - 1) ..][0..20];
    const sum_at = get(u32, post, 4) + get(u32, post, 8) - 1;
    packed_file.items[sum_at] ^= 1;
    try std.testing.expectEqualDeep(Result{ .damaged = "post".* }, try rewrite(arena, packed_file.items, 1 << 20));
    packed_file.items[sum_at] ^= 1;
    // The two bytes at its beginning have one, too.
    const post_at = get(u32, post, 4);
    packed_file.items[post_at + 1] ^= 1;
    try std.testing.expectEqualDeep(Result{ .damaged = "post".* }, try rewrite(arena, packed_file.items, 1 << 20));
    packed_file.items[post_at + 1] ^= 1;
    // Nobody makes room for a table only because it says that it is large.
    put(u32, post, 12, 0x7FFFFFFF);
    try std.testing.expectEqual(.too_large, try rewrite(arena, packed_file.items, 1 << 20));

    const start = "ttcf" ++ words(&.{ 1, 0, 0, 2, 0, 20, 0, 0 });
    const collection = try std.mem.concat(arena, u8, &.{ start, plain });
    for (0..small_font.len) |i| put(u32, collection, start.len + 12 + 16 * i + 8, @intCast(get(u32, plain, 12 + 16 * i + 8) + start.len));
    try std.testing.expectEqualSlices(u8, expected, (try rewrite(arena, collection, 1 << 20)).font);

    try std.testing.expectEqual(.woff2, try rewrite(arena, "wOF2\x00\x01\x00\x00", 1 << 20));
    try std.testing.expectEqual(.too_large, try rewrite(arena, plain, expected.len - 1));
    for ([_][]const u8{ "", "OTT", "<!doctype html>", plain[0..100], "ttcf" ++ words(&.{ 1, 0, 0, 0 }), "wOFF\x00\x01\x00\x00" ++ words(&.{ 0, 9 }) }) |file| {
        try std.testing.expectEqualDeep(Result{ .damaged = null }, try rewrite(arena, file, 1 << 20));
    }
}

test "every table has a place of its own in the file" {
    var font = TestFont.start();
    defer font.end();
    // Both have the same content. So if they are in one place, nothing else is wrong.
    try font.set("fpgm", "\x2D");
    try font.set("prep", "\x2D");
    const plain = try font.file();
    const recordOf = struct {
        fn recordOf(file: []u8, name: *const Tag) []u8 {
            return file[std.mem.indexOf(u8, file, name).?..][0..16];
        }
    }.recordOf;
    const place_of_fpgm = get(u32, recordOf(plain, "fpgm"), 8);
    for ([_]struct { *const Tag, usize, u32 }{
        .{ "prep", 8, place_of_fpgm },
        // Behind the end of the file
        .{ "glyf", 8, 0x7FFFFFFC },
        .{ "glyf", 12, 0x7FFFFFFC },
        .{ "glyf", 12, 0 },
        // In the list of tables, and between two places
        .{ "glyf", 8, 16 },
        .{ "fpgm", 8, place_of_fpgm + 2 },
    }) |case| {
        errdefer std.debug.print("{s} at {d}: {d}\n", .{ case[0], case[1], case[2] });
        const file = try font.arena_state.allocator().dupe(u8, plain);
        put(u32, recordOf(file, case[0]), case[1], case[2]);
        try std.testing.expectEqualDeep(Result{ .damaged = case[0].* }, try rewrite(font.arena_state.allocator(), file, 1 << 20));
    }
}

test "whatever is broken in a font, the client gets one that is not" {
    var font = TestFont.start();
    defer font.end();
    try font.set("kern", words(&.{ 0, 1, 0, 20, 1, 1, 6, 0, 0, 1, 2, -50 }));
    try font.set("vhea", small_font[4].data);
    try font.set("vmtx", small_font[5].data);
    const plain = try font.file();
    var generator = std.Random.DefaultPrng.init(94);
    const random = generator.random();
    var good: usize = 0;
    for (0..1000) |_| {
        const file = try std.testing.allocator.dupe(u8, plain);
        defer std.testing.allocator.free(file);
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| file[random.uintLessThan(usize, file.len)] = if (random.boolean()) random.int(u8) else 0xFF;
        const first = try rewrite(std.testing.allocator, file, 1 << 16);
        if (first != .font) continue;
        defer std.testing.allocator.free(first.font);
        // It passes the same check again, and nothing in it changes any more.
        const second = try rewrite(std.testing.allocator, first.font, 1 << 16);
        defer std.testing.allocator.free(second.font);
        try std.testing.expectEqualSlices(u8, first.font, second.font);
        good += 1;
    }
    try std.testing.expect(good > 100 and good < 900);
}

test "reading a font survives running out of memory" {
    var font = TestFont.start();
    defer font.end();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: Allocator, file: []const u8) !void {
            allocator.free((try rewrite(allocator, file, 1 << 16)).font);
        }
    }.run, .{try font.file()});
}
