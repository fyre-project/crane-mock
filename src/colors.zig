//! Colors, as a control holds them (client-spec 3.4): `#1a2b3c`, or `color(srgb 1 0.501961 0 / 0.4)` if they are translucent.
const std = @import("std");
const Allocator = std.mem.Allocator;
const numbers = @import("numbers.zig");

const whitespace = " \t\r\n\x0c";

/// A color of the screen, with 8 bits for each part
pub const Color = struct {
    red: u8,
    green: u8,
    blue: u8,
    alpha: u8 = 255,

    /// Reads a color as CSS writes it. What no screen can show is moved to the nearest end of each part. A few colors have no
    /// value here, because they depend on where they are, such as `currentcolor`, or on other colors, such as `color-mix()`.
    pub fn read(text: []const u8) ?Color {
        const trimmed = std.mem.trim(u8, text, whitespace);
        if (std.mem.startsWith(u8, trimmed, "#")) return readHex(trimmed[1..]);
        if (std.mem.indexOfScalar(u8, trimmed, '(')) |open| {
            if (!std.mem.endsWith(u8, trimmed, ")")) return null;
            return readFunction(trimmed[0..open], trimmed[open + 1 .. trimmed.len - 1]);
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "transparent")) return .{ .red = 0, .green = 0, .blue = 0, .alpha = 0 };
        var buffer: [names.max_len]u8 = undefined;
        if (trimmed.len > buffer.len) return null;
        return fromNumber(names.get(std.ascii.lowerString(&buffer, trimmed)) orelse return null);
    }

    pub fn write(self: Color, allocator: Allocator) Allocator.Error![]u8 {
        if (self.alpha == 255) return std.fmt.allocPrint(allocator, "#{x:0>2}{x:0>2}{x:0>2}", .{ self.red, self.green, self.blue });
        return std.fmt.allocPrint(allocator, "color(srgb {d} {d} {d} / {d})", .{
            fraction(self.red), fraction(self.green), fraction(self.blue), fraction(self.alpha),
        });
    }

    /// With six digits after the point
    fn fraction(part: u8) f64 {
        return @round(@as(f64, @floatFromInt(part)) / 255 * 1e6) / 1e6;
    }

    fn fromNumber(number: u24) Color {
        return .{ .red = @intCast(number >> 16), .green = @truncate(number >> 8), .blue = @truncate(number) };
    }

    /// Each part goes from 0 to 1.
    fn fromFractions(rgb: Vector, alpha: f64) Color {
        return .{ .red = toByte(rgb[0]), .green = toByte(rgb[1]), .blue = toByte(rgb[2]), .alpha = toByte(alpha) };
    }

    fn toByte(part: f64) u8 {
        return @intFromFloat(@round(std.math.clamp(part, 0, 1) * 255));
    }

    fn fromLinear(rgb: Vector, alpha: f64) Color {
        return fromFractions(.{ encodeGamma(rgb[0]), encodeGamma(rgb[1]), encodeGamma(rgb[2]) }, alpha);
    }

    fn encodeGamma(part: f64) f64 {
        return if (part <= 0.0031308) 12.92 * part else 1.055 * std.math.pow(f64, part, 1.0 / 2.4) - 0.055;
    }
};

fn readHex(digits: []const u8) ?Color {
    var parts = [4]u8{ 0, 0, 0, 255 };
    switch (digits.len) {
        3, 4 => for (digits, 0..) |digit, i| {
            parts[i] = 17 * (std.fmt.charToDigit(digit, 16) catch return null);
        },
        6, 8 => for (0..digits.len / 2) |i| {
            parts[i] = 16 * (std.fmt.charToDigit(digits[2 * i], 16) catch return null) + (std.fmt.charToDigit(digits[2 * i + 1], 16) catch return null);
        },
        else => return null,
    }
    return .{ .red = parts[0], .green = parts[1], .blue = parts[2], .alpha = parts[3] };
}

const Vector = @Vector(3, f64);
const Matrix = [3]Vector;

fn multiply(matrix: Matrix, vector: Vector) Vector {
    return .{ @reduce(.Add, matrix[0] * vector), @reduce(.Add, matrix[1] * vector), @reduce(.Add, matrix[2] * vector) };
}

fn readFunction(name: []const u8, text: []const u8) ?Color {
    const Function = enum { rgb, rgba, hsl, hsla, hwb, lab, lch, oklab, oklch, color };
    var buffer: [5]u8 = undefined;
    if (name.len > buffer.len) return null;
    const function = std.meta.stringToEnum(Function, std.ascii.lowerString(&buffer, name)) orelse return null;
    if (function == .color) {
        const trimmed = std.mem.trimStart(u8, text, whitespace);
        const end = std.mem.indexOfAny(u8, trimmed, whitespace) orelse return null;
        return readInSpace(trimmed[0..end], Arguments.read(trimmed[end..], false) orelse return null);
    }

    const can_have_commas = switch (function) {
        .rgb, .rgba, .hsl, .hsla => true,
        else => false,
    };
    const args = Arguments.read(text, can_have_commas) orelse return null;
    const alpha = args.alpha;
    switch (function) {
        .rgb, .rgba => {
            const rgb = args.scaled(.{ 255, 255, 255 }) orelse return null;
            return .fromFractions(rgb / @as(Vector, @splat(255)), alpha);
        },
        .hsl, .hsla, .hwb => {
            const hue = args.parts[0].degrees() orelse return null;
            const first = std.math.clamp((args.parts[1].scaled(100) orelse return null) / 100, 0, 1);
            const second = std.math.clamp((args.parts[2].scaled(100) orelse return null) / 100, 0, 1);
            return .fromFractions(if (function == .hwb) fromHWB(hue, first, second) else fromHSL(hue, first, second), alpha);
        },
        .lab, .lch => {
            const is_polar = function == .lch;
            const lab = args.polar(is_polar, .{ 100, if (is_polar) 150 else 125, 125 }) orelse return null;
            return .fromLinear(multiply(from_xyz_d50, fromLab(.{ std.math.clamp(lab[0], 0, 100), lab[1], lab[2] })), alpha);
        },
        .oklab, .oklch => {
            const lab = args.polar(function == .oklch, .{ 1, 0.4, 0.4 }) orelse return null;
            return .fromLinear(fromOklab(.{ std.math.clamp(lab[0], 0, 1), lab[1], lab[2] }), alpha);
        },
        .color => unreachable,
    }
}

fn readInSpace(name: []const u8, args: Arguments) ?Color {
    const Space = enum { srgb, @"srgb-linear", @"display-p3", @"a98-rgb", @"prophoto-rgb", rec2020, xyz, @"xyz-d50", @"xyz-d65" };
    var buffer: [12]u8 = undefined;
    if (name.len > buffer.len) return null;
    const space = std.meta.stringToEnum(Space, std.ascii.lowerString(&buffer, name)) orelse return null;
    const parts = args.scaled(.{ 1, 1, 1 }) orelse return null;
    return switch (space) {
        .srgb => .fromFractions(parts, args.alpha),
        .@"srgb-linear" => .fromLinear(parts, args.alpha),
        .@"display-p3" => .fromLinear(multiply(from_display_p3, decode(parts, decodeSRGB)), args.alpha),
        .@"a98-rgb" => .fromLinear(multiply(from_a98, decode(parts, decodeA98)), args.alpha),
        .@"prophoto-rgb" => .fromLinear(multiply(from_prophoto, decode(parts, decodeProPhoto)), args.alpha),
        .rec2020 => .fromLinear(multiply(from_rec2020, decode(parts, decodeRec2020)), args.alpha),
        .xyz, .@"xyz-d65" => .fromLinear(multiply(from_xyz_d65, parts), args.alpha),
        .@"xyz-d50" => .fromLinear(multiply(from_xyz_d50, parts), args.alpha),
    };
}

/// One argument of a function
const Argument = struct {
    value: f64,
    unit: enum { number, percent, degrees } = .number,

    fn read(text: []const u8) ?Argument {
        if (std.ascii.eqlIgnoreCase(text, "none")) return .{ .value = 0 };
        const units = .{ .{ "%", 1.0 }, .{ "deg", 1.0 }, .{ "grad", 0.9 }, .{ "rad", 180.0 / std.math.pi }, .{ "turn", 360.0 } };
        inline for (units, 0..) |unit, i| {
            if (std.ascii.endsWithIgnoreCase(text, unit[0])) {
                const value = readNumber(text[0 .. text.len - unit[0].len]) orelse return null;
                return .{ .value = value * unit[1], .unit = if (i == 0) .percent else .degrees };
            }
        }
        return .{ .value = readNumber(text) orelse return null };
    }

    fn readNumber(text: []const u8) ?f64 {
        return numbers.read(if (std.mem.startsWith(u8, text, "+")) text[1..] else text);
    }

    /// `whole` is what 100 % stands for.
    fn scaled(self: Argument, whole: f64) ?f64 {
        return switch (self.unit) {
            .number => self.value,
            .percent => self.value / 100 * whole,
            .degrees => null,
        };
    }

    fn degrees(self: Argument) ?f64 {
        return if (self.unit == .percent) null else self.value;
    }
};

const Arguments = struct {
    parts: [3]Argument,
    alpha: f64 = 1,

    /// `1 2 3 / 50%`, or `1, 2, 3, 50%` in the older functions
    fn read(text: []const u8, can_have_commas: bool) ?Arguments {
        var result: Arguments = .{ .parts = undefined };
        var count: usize = 0;
        if (can_have_commas and std.mem.indexOfScalar(u8, text, ',') != null) {
            var items = std.mem.splitScalar(u8, text, ',');
            while (items.next()) |item| : (count += 1) {
                const argument = Argument.read(std.mem.trim(u8, item, whitespace)) orelse return null;
                if (count < 3) result.parts[count] = argument else result.alpha = argument.scaled(1) orelse return null;
            }
            return if (count == 3 or count == 4) result else null;
        }
        const slash = std.mem.indexOfScalar(u8, text, '/');
        if (slash) |i| {
            const alpha = Argument.read(std.mem.trim(u8, text[i + 1 ..], whitespace)) orelse return null;
            result.alpha = alpha.scaled(1) orelse return null;
        }
        var items = std.mem.tokenizeAny(u8, text[0 .. slash orelse text.len], whitespace);
        while (items.next()) |item| : (count += 1) {
            if (count == 3) return null;
            result.parts[count] = Argument.read(item) orelse return null;
        }
        return if (count == 3) result else null;
    }

    fn scaled(self: Arguments, whole: Vector) ?Vector {
        var result: [3]f64 = undefined;
        for (&result, self.parts, 0..) |*value, part, i| value.* = part.scaled(@as([3]f64, whole)[i]) orelse return null;
        return result;
    }

    /// With `is_polar`, the last two are a distance and an angle.
    fn polar(self: Arguments, is_polar: bool, whole: Vector) ?Vector {
        if (!is_polar) return self.scaled(whole);
        const distance = @max(0, self.parts[1].scaled(whole[1]) orelse return null);
        const angle = std.math.degreesToRadians(self.parts[2].degrees() orelse return null);
        return .{ self.parts[0].scaled(whole[0]) orelse return null, distance * @cos(angle), distance * @sin(angle) };
    }
};

fn fromHSL(hue: f64, saturation: f64, lightness: f64) Vector {
    const strength = saturation * @min(lightness, 1 - lightness);
    var result: [3]f64 = undefined;
    for (&result, [_]f64{ 0, 8, 4 }) |*part, offset| {
        const k = @mod(offset + hue / 30, 12);
        part.* = lightness - strength * @max(-1, @min(k - 3, 9 - k, 1));
    }
    return result;
}

fn fromHWB(hue: f64, white: f64, black: f64) Vector {
    if (white + black >= 1) return @splat(white / (white + black));
    return fromHSL(hue, 1, 0.5) * @as(Vector, @splat(1 - white - black)) + @as(Vector, @splat(white));
}

/// To XYZ with the white of D50
fn fromLab(lab: Vector) Vector {
    const y = (lab[0] + 16) / 116;
    const f = [3]f64{ lab[1] / 500 + y, y, y - lab[2] / 200 };
    const white = [3]f64{ 0.3457 / 0.3585, 1, (1.0 - 0.3457 - 0.3585) / 0.3585 };
    var result: [3]f64 = undefined;
    for (&result, f, white) |*part, value, scale| {
        const cube = value * value * value;
        part.* = scale * if (cube > 216.0 / 24389.0) cube else (116 * value - 16) / (24389.0 / 27.0);
    }
    return result;
}

/// To linear sRGB
fn fromOklab(lab: Vector) Vector {
    const roots = multiply(.{
        .{ 1, 0.3963377774, 0.2158037573 },
        .{ 1, -0.1055613458, -0.0638541728 },
        .{ 1, -0.0894841775, -1.2914855480 },
    }, lab);
    return multiply(.{
        .{ 4.0767416621, -3.3077115913, 0.2309699292 },
        .{ -1.2684380046, 2.6097574011, -0.3413193965 },
        .{ -0.0041960863, -0.7034186147, 1.7076147010 },
    }, roots * roots * roots);
}

fn decode(parts: Vector, comptime function: fn (f64) f64) Vector {
    var result: [3]f64 = parts;
    for (&result) |*part| part.* = std.math.copysign(function(@abs(part.*)), part.*);
    return result;
}

fn decodeSRGB(part: f64) f64 {
    return if (part <= 0.04045) part / 12.92 else std.math.pow(f64, (part + 0.055) / 1.055, 2.4);
}

fn decodeA98(part: f64) f64 {
    return std.math.pow(f64, part, 563.0 / 256.0);
}

fn decodeProPhoto(part: f64) f64 {
    return if (part <= 16.0 / 512.0) part / 16 else std.math.pow(f64, part, 1.8);
}

fn decodeRec2020(part: f64) f64 {
    const alpha = 1.09929682680944;
    return if (part < 0.018053968510807 * 4.5) part / 4.5 else std.math.pow(f64, (part + alpha - 1) / alpha, 1.0 / 0.45);
}

// From each space to linear sRGB, computed from the primaries in CSS Color 4
const from_display_p3 = Matrix{
    .{ 1.2249401763, -0.2249401763, 0 },
    .{ -0.0420569547, 1.0420569547, 0 },
    .{ -0.0196375546, -0.0786360456, 1.0982736001 },
};
const from_a98 = Matrix{
    .{ 1.398355744, -0.398355744, 0 },
    .{ 0, 1, 0 },
    .{ 0, -0.0429289893, 1.0429289893 },
};
const from_prophoto = Matrix{
    .{ 2.0343808495, -0.7276357899, -0.3067450596 },
    .{ -0.2288257316, 1.2317425412, -0.0029168096 },
    .{ -0.0085588288, -0.1532667021, 1.1618255309 },
};
const from_rec2020 = Matrix{
    .{ 1.6604910021, -0.5876411388, -0.0728498633 },
    .{ -0.1245504745, 1.1328998971, -0.0083494226 },
    .{ -0.0181507634, -0.100578898, 1.1187296614 },
};
const from_xyz_d65 = Matrix{
    .{ 3.2409699419, -1.5373831776, -0.4986107603 },
    .{ -0.9692436363, 1.8759675015, 0.0415550574 },
    .{ 0.0556300797, -0.2039769589, 1.0569715142 },
};
const from_xyz_d50 = Matrix{
    .{ 3.1341358529, -1.617385998, -0.4906622179 },
    .{ -0.9787954766, 1.9162543774, 0.0334428734 },
    .{ 0.0719553926, -0.2289767598, 1.4053860351 },
};

const names = std.StaticStringMap(u24).initComptime(.{
    .{ "aliceblue", 0xf0f8ff },       .{ "antiquewhite", 0xfaebd7 },      .{ "aqua", 0x00ffff },                 .{ "aquamarine", 0x7fffd4 },
    .{ "azure", 0xf0ffff },           .{ "beige", 0xf5f5dc },             .{ "bisque", 0xffe4c4 },               .{ "black", 0x000000 },
    .{ "blanchedalmond", 0xffebcd },  .{ "blue", 0x0000ff },              .{ "blueviolet", 0x8a2be2 },           .{ "brown", 0xa52a2a },
    .{ "burlywood", 0xdeb887 },       .{ "cadetblue", 0x5f9ea0 },         .{ "chartreuse", 0x7fff00 },           .{ "chocolate", 0xd2691e },
    .{ "coral", 0xff7f50 },           .{ "cornflowerblue", 0x6495ed },    .{ "cornsilk", 0xfff8dc },             .{ "crimson", 0xdc143c },
    .{ "cyan", 0x00ffff },            .{ "darkblue", 0x00008b },          .{ "darkcyan", 0x008b8b },             .{ "darkgoldenrod", 0xb8860b },
    .{ "darkgray", 0xa9a9a9 },        .{ "darkgreen", 0x006400 },         .{ "darkgrey", 0xa9a9a9 },             .{ "darkkhaki", 0xbdb76b },
    .{ "darkmagenta", 0x8b008b },     .{ "darkolivegreen", 0x556b2f },    .{ "darkorange", 0xff8c00 },           .{ "darkorchid", 0x9932cc },
    .{ "darkred", 0x8b0000 },         .{ "darksalmon", 0xe9967a },        .{ "darkseagreen", 0x8fbc8f },         .{ "darkslateblue", 0x483d8b },
    .{ "darkslategray", 0x2f4f4f },   .{ "darkslategrey", 0x2f4f4f },     .{ "darkturquoise", 0x00ced1 },        .{ "darkviolet", 0x9400d3 },
    .{ "deeppink", 0xff1493 },        .{ "deepskyblue", 0x00bfff },       .{ "dimgray", 0x696969 },              .{ "dimgrey", 0x696969 },
    .{ "dodgerblue", 0x1e90ff },      .{ "firebrick", 0xb22222 },         .{ "floralwhite", 0xfffaf0 },          .{ "forestgreen", 0x228b22 },
    .{ "fuchsia", 0xff00ff },         .{ "gainsboro", 0xdcdcdc },         .{ "ghostwhite", 0xf8f8ff },           .{ "gold", 0xffd700 },
    .{ "goldenrod", 0xdaa520 },       .{ "gray", 0x808080 },              .{ "green", 0x008000 },                .{ "greenyellow", 0xadff2f },
    .{ "grey", 0x808080 },            .{ "honeydew", 0xf0fff0 },          .{ "hotpink", 0xff69b4 },              .{ "indianred", 0xcd5c5c },
    .{ "indigo", 0x4b0082 },          .{ "ivory", 0xfffff0 },             .{ "khaki", 0xf0e68c },                .{ "lavender", 0xe6e6fa },
    .{ "lavenderblush", 0xfff0f5 },   .{ "lawngreen", 0x7cfc00 },         .{ "lemonchiffon", 0xfffacd },         .{ "lightblue", 0xadd8e6 },
    .{ "lightcoral", 0xf08080 },      .{ "lightcyan", 0xe0ffff },         .{ "lightgoldenrodyellow", 0xfafad2 }, .{ "lightgray", 0xd3d3d3 },
    .{ "lightgreen", 0x90ee90 },      .{ "lightgrey", 0xd3d3d3 },         .{ "lightpink", 0xffb6c1 },            .{ "lightsalmon", 0xffa07a },
    .{ "lightseagreen", 0x20b2aa },   .{ "lightskyblue", 0x87cefa },      .{ "lightslategray", 0x778899 },       .{ "lightslategrey", 0x778899 },
    .{ "lightsteelblue", 0xb0c4de },  .{ "lightyellow", 0xffffe0 },       .{ "lime", 0x00ff00 },                 .{ "limegreen", 0x32cd32 },
    .{ "linen", 0xfaf0e6 },           .{ "magenta", 0xff00ff },           .{ "maroon", 0x800000 },               .{ "mediumaquamarine", 0x66cdaa },
    .{ "mediumblue", 0x0000cd },      .{ "mediumorchid", 0xba55d3 },      .{ "mediumpurple", 0x9370db },         .{ "mediumseagreen", 0x3cb371 },
    .{ "mediumslateblue", 0x7b68ee }, .{ "mediumspringgreen", 0x00fa9a }, .{ "mediumturquoise", 0x48d1cc },      .{ "mediumvioletred", 0xc71585 },
    .{ "midnightblue", 0x191970 },    .{ "mintcream", 0xf5fffa },         .{ "mistyrose", 0xffe4e1 },            .{ "moccasin", 0xffe4b5 },
    .{ "navajowhite", 0xffdead },     .{ "navy", 0x000080 },              .{ "oldlace", 0xfdf5e6 },              .{ "olive", 0x808000 },
    .{ "olivedrab", 0x6b8e23 },       .{ "orange", 0xffa500 },            .{ "orangered", 0xff4500 },            .{ "orchid", 0xda70d6 },
    .{ "palegoldenrod", 0xeee8aa },   .{ "palegreen", 0x98fb98 },         .{ "paleturquoise", 0xafeeee },        .{ "palevioletred", 0xdb7093 },
    .{ "papayawhip", 0xffefd5 },      .{ "peachpuff", 0xffdab9 },         .{ "peru", 0xcd853f },                 .{ "pink", 0xffc0cb },
    .{ "plum", 0xdda0dd },            .{ "powderblue", 0xb0e0e6 },        .{ "purple", 0x800080 },               .{ "rebeccapurple", 0x663399 },
    .{ "red", 0xff0000 },             .{ "rosybrown", 0xbc8f8f },         .{ "royalblue", 0x4169e1 },            .{ "saddlebrown", 0x8b4513 },
    .{ "salmon", 0xfa8072 },          .{ "sandybrown", 0xf4a460 },        .{ "seagreen", 0x2e8b57 },             .{ "seashell", 0xfff5ee },
    .{ "sienna", 0xa0522d },          .{ "silver", 0xc0c0c0 },            .{ "skyblue", 0x87ceeb },              .{ "slateblue", 0x6a5acd },
    .{ "slategray", 0x708090 },       .{ "slategrey", 0x708090 },         .{ "snow", 0xfffafa },                 .{ "springgreen", 0x00ff7f },
    .{ "steelblue", 0x4682b4 },       .{ "tan", 0xd2b48c },               .{ "teal", 0x008080 },                 .{ "thistle", 0xd8bfd8 },
    .{ "tomato", 0xff6347 },          .{ "turquoise", 0x40e0d0 },         .{ "violet", 0xee82ee },               .{ "wheat", 0xf5deb3 },
    .{ "white", 0xffffff },           .{ "whitesmoke", 0xf5f5f5 },        .{ "yellow", 0xffff00 },               .{ "yellowgreen", 0x9acd32 },
});

test "every color of CSS is written in one form" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "red", "#ff0000" },
        .{ " RebeccaPurple ", "#663399" },
        .{ "lightgoldenrodyellow", "#fafad2" },
        .{ "transparent", "color(srgb 0 0 0 / 0)" },
        .{ "#1A2B3C", "#1a2b3c" },
        .{ "#abc", "#aabbcc" },
        .{ "#abcf", "#aabbcc" },
        .{ "#ff800066", "color(srgb 1 0.501961 0 / 0.4)" },
        .{ "#f806", "color(srgb 1 0.533333 0 / 0.4)" },
        .{ "rgb(26, 43, 60)", "#1a2b3c" },
        .{ "RGB(26 43 60)", "#1a2b3c" },
        .{ "rgba(26,43,60,0.5)", "color(srgb 0.101961 0.168627 0.235294 / 0.501961)" },
        .{ "rgb(255 51 102 / 60%)", "color(srgb 1 0.2 0.4 / 0.6)" },
        .{ "rgb(255 51 102/.6)", "color(srgb 1 0.2 0.4 / 0.6)" },
        .{ "rgb(100% 0% 50%)", "#ff0080" },
        .{ "rgb(300 -20 none / 2)", "#ff0000" },
        .{ "rgb(25.5 25.4 +1e1)", "#1a190a" },
        .{ "hsl(120, 100%, 25%)", "#008000" },
        .{ "hsl(0.5turn 100% 50%)", "#00ffff" },
        .{ "hsl(-120deg 100 50 / 0)", "color(srgb 0 0 1 / 0)" },
        .{ "hwb(200grad 20% 40%)", "#339999" },
        .{ "hwb(0 80% 80%)", "#808080" },
        .{ "lab(100 0 0)", "#ffffff" },
        .{ "lab(29.2345% 39.3825 20.0664)", "#7d2329" },
        .{ "lch(52.2345% 72.2 56.2)", "#c65d06" },
        .{ "oklab(0.59686 0.1009 0.1192)", "#c65d07" },
        .{ "oklch(59.686% 0.15619 49.7694)", "#c65d06" },
        .{ "color(srgb 1 50% 0)", "#ff8000" },
        .{ "color(srgb 1 0.501961 0 / 0.4)", "color(srgb 1 0.501961 0 / 0.4)" },
        .{ "color(srgb-linear 0.5 0.5 0.5)", "#bcbcbc" },
        .{ "color(display-p3 0 1 0)", "#00ff00" },
        .{ "color(display-p3 0.4 0.4 0.4)", "#666666" },
        .{ "color(display-p3 0.4 0.5 0.3)", "#5f8046" },
        .{ "color(a98-rgb 0.4 0.5 0.3)", "#598148" },
        .{ "color(prophoto-rgb 0.4 0.5 0.3)", "#6b9753" },
        .{ "color(rec2020 0.4 0.5 0.3)", "#648e54" },
        .{ "color(xyz 0.3 0.3 0.2)", "#ac9072" },
        .{ "color(xyz-d50 0.3 0.3 0.2)", "#a19285" },
        .{ "", null },
        .{ "reddish", null },
        .{ ".blue", null },
        .{ "currentcolor", null },
        .{ "CanvasText", null },
        .{ "#12", null },
        .{ "#12345", null },
        .{ "#ggg", null },
        .{ "rgb(1 2)", null },
        .{ "rgb(1 2 3 4)", null },
        .{ "rgb(1, 2 3)", null },
        .{ "rgb(1, 2, 3, 4, 5)", null },
        .{ "rgb(1 2 3 / )", null },
        .{ "rgb(1 2 3 / 1 2)", null },
        .{ "rgb(1px 2 3)", null },
        .{ "rgb(1 2 3", null },
        .{ "rgb 1 2 3)", null },
        .{ "lab(1, 2, 3)", null },
        .{ "hsl(10% 1% 1%)", null },
        .{ "hsl(1 1deg 1%)", null },
        .{ "color(1 2 3)", null },
        .{ "color(srgb)", null },
        .{ "color-mix(in srgb, red, blue)", null },
        .{ "light-dark(red, blue)", null },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const color = Color.read(case[0]) orelse {
            try std.testing.expectEqual(null, case[1]);
            continue;
        };
        const written = try color.write(allocator);
        defer allocator.free(written);
        try std.testing.expectEqualStrings(case[1] orelse "nothing", written);
        // It stays the same when it is read again.
        try std.testing.expectEqual(color, Color.read(written).?);
    }
}
