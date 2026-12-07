//! Theme-aware ANSI styling and UTF-8 display-width helpers for `zpi-render`.
const std = @import("std");

pub const ColorMode = enum {
    none,
    ansi16,
    ansi256,
    truecolor,

    pub fn parse(raw: []const u8) ColorMode {
        if (std.mem.eql(u8, raw, "truecolor")) return .truecolor;
        if (std.mem.eql(u8, raw, "ansi256")) return .ansi256;
        if (std.mem.eql(u8, raw, "ansi16")) return .ansi16;
        return .none;
    }
};

pub const ThemePreset = enum {
    amber,
    default,
    nord,
    catppuccin,

    pub fn parse(raw: []const u8) ThemePreset {
        if (std.mem.eql(u8, raw, "default")) return .default;
        if (std.mem.eql(u8, raw, "nord")) return .nord;
        if (std.mem.eql(u8, raw, "catppuccin")) return .catppuccin;
        return .amber;
    }
};

pub const Rgb = struct { r: u8, g: u8, b: u8 };

pub const Style = struct {
    ansi16: u8,
    ansi256: u8,
    rgb: Rgb,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
};

pub const Palette = struct {
    mode: ColorMode,
    accent: Style,
    secondary: Style,
    border: Style,
    muted: Style,
    text: Style,
    keyword: Style,
    type_name: Style,
    string: Style,
    number: Style,
    comment: Style,
    func: Style,
    decorator: Style,
    ok: Style,
    warn: Style,
    err: Style,

    pub fn init(mode: ColorMode, preset: ThemePreset) Palette {
        return switch (preset) {
            .amber => .{
                .mode = mode,
                .accent = .{ .ansi16 = 33, .ansi256 = 214, .rgb = .{ .r = 247, .g = 164, .b = 29 }, .bold = true },
                .secondary = .{ .ansi16 = 36, .ansi256 = 117, .rgb = .{ .r = 122, .g = 190, .b = 242 } },
                .border = .{ .ansi16 = 90, .ansi256 = 240, .rgb = .{ .r = 88, .g = 94, .b = 108 }, .dim = true },
                .muted = .{ .ansi16 = 90, .ansi256 = 245, .rgb = .{ .r = 148, .g = 154, .b = 166 }, .dim = true },
                .text = .{ .ansi16 = 37, .ansi256 = 252, .rgb = .{ .r = 224, .g = 227, .b = 232 } },
                .keyword = .{ .ansi16 = 35, .ansi256 = 176, .rgb = .{ .r = 198, .g = 120, .b = 221 } },
                .type_name = .{ .ansi16 = 33, .ansi256 = 180, .rgb = .{ .r = 240, .g = 198, .b = 116 } },
                .string = .{ .ansi16 = 32, .ansi256 = 114, .rgb = .{ .r = 152, .g = 195, .b = 121 } },
                .number = .{ .ansi16 = 33, .ansi256 = 173, .rgb = .{ .r = 209, .g = 154, .b = 102 } },
                .comment = .{ .ansi16 = 90, .ansi256 = 243, .rgb = .{ .r = 127, .g = 132, .b = 142 }, .dim = true, .italic = true },
                .func = .{ .ansi16 = 36, .ansi256 = 75, .rgb = .{ .r = 97, .g = 175, .b = 239 } },
                .decorator = .{ .ansi16 = 33, .ansi256 = 215, .rgb = .{ .r = 247, .g = 164, .b = 29 } },
                .ok = .{ .ansi16 = 32, .ansi256 = 114, .rgb = .{ .r = 152, .g = 195, .b = 121 } },
                .warn = .{ .ansi16 = 33, .ansi256 = 214, .rgb = .{ .r = 229, .g = 192, .b = 123 } },
                .err = .{ .ansi16 = 31, .ansi256 = 203, .rgb = .{ .r = 224, .g = 108, .b = 117 } },
            },
            .nord => .{
                .mode = mode,
                .accent = .{ .ansi16 = 36, .ansi256 = 110, .rgb = .{ .r = 136, .g = 192, .b = 208 }, .bold = true },
                .secondary = .{ .ansi16 = 34, .ansi256 = 109, .rgb = .{ .r = 129, .g = 161, .b = 193 } },
                .border = .{ .ansi16 = 90, .ansi256 = 240, .rgb = .{ .r = 76, .g = 86, .b = 106 }, .dim = true },
                .muted = .{ .ansi16 = 90, .ansi256 = 245, .rgb = .{ .r = 140, .g = 152, .b = 172 }, .dim = true },
                .text = .{ .ansi16 = 37, .ansi256 = 253, .rgb = .{ .r = 229, .g = 233, .b = 240 } },
                .keyword = .{ .ansi16 = 34, .ansi256 = 110, .rgb = .{ .r = 129, .g = 161, .b = 193 } },
                .type_name = .{ .ansi16 = 36, .ansi256 = 109, .rgb = .{ .r = 143, .g = 188, .b = 187 } },
                .string = .{ .ansi16 = 32, .ansi256 = 150, .rgb = .{ .r = 163, .g = 190, .b = 140 } },
                .number = .{ .ansi16 = 35, .ansi256 = 139, .rgb = .{ .r = 180, .g = 142, .b = 173 } },
                .comment = .{ .ansi16 = 90, .ansi256 = 242, .rgb = .{ .r = 97, .g = 110, .b = 136 }, .dim = true, .italic = true },
                .func = .{ .ansi16 = 36, .ansi256 = 110, .rgb = .{ .r = 136, .g = 192, .b = 208 } },
                .decorator = .{ .ansi16 = 33, .ansi256 = 222, .rgb = .{ .r = 235, .g = 203, .b = 139 } },
                .ok = .{ .ansi16 = 32, .ansi256 = 150, .rgb = .{ .r = 163, .g = 190, .b = 140 } },
                .warn = .{ .ansi16 = 33, .ansi256 = 222, .rgb = .{ .r = 235, .g = 203, .b = 139 } },
                .err = .{ .ansi16 = 31, .ansi256 = 131, .rgb = .{ .r = 191, .g = 97, .b = 106 } },
            },
            .catppuccin => .{
                .mode = mode,
                .accent = .{ .ansi16 = 35, .ansi256 = 183, .rgb = .{ .r = 203, .g = 166, .b = 247 }, .bold = true },
                .secondary = .{ .ansi16 = 36, .ansi256 = 117, .rgb = .{ .r = 137, .g = 180, .b = 250 } },
                .border = .{ .ansi16 = 90, .ansi256 = 240, .rgb = .{ .r = 88, .g = 91, .b = 112 }, .dim = true },
                .muted = .{ .ansi16 = 90, .ansi256 = 246, .rgb = .{ .r = 166, .g = 173, .b = 200 }, .dim = true },
                .text = .{ .ansi16 = 37, .ansi256 = 253, .rgb = .{ .r = 205, .g = 214, .b = 244 } },
                .keyword = .{ .ansi16 = 35, .ansi256 = 183, .rgb = .{ .r = 203, .g = 166, .b = 247 } },
                .type_name = .{ .ansi16 = 33, .ansi256 = 223, .rgb = .{ .r = 249, .g = 226, .b = 175 } },
                .string = .{ .ansi16 = 32, .ansi256 = 151, .rgb = .{ .r = 166, .g = 227, .b = 161 } },
                .number = .{ .ansi16 = 33, .ansi256 = 216, .rgb = .{ .r = 250, .g = 179, .b = 135 } },
                .comment = .{ .ansi16 = 90, .ansi256 = 243, .rgb = .{ .r = 108, .g = 112, .b = 134 }, .dim = true, .italic = true },
                .func = .{ .ansi16 = 36, .ansi256 = 111, .rgb = .{ .r = 137, .g = 180, .b = 250 } },
                .decorator = .{ .ansi16 = 35, .ansi256 = 218, .rgb = .{ .r = 245, .g = 194, .b = 231 } },
                .ok = .{ .ansi16 = 32, .ansi256 = 151, .rgb = .{ .r = 166, .g = 227, .b = 161 } },
                .warn = .{ .ansi16 = 33, .ansi256 = 223, .rgb = .{ .r = 249, .g = 226, .b = 175 } },
                .err = .{ .ansi16 = 31, .ansi256 = 211, .rgb = .{ .r = 243, .g = 139, .b = 168 } },
            },
            .default => .{
                .mode = mode,
                .accent = .{ .ansi16 = 36, .ansi256 = 81, .rgb = .{ .r = 103, .g = 212, .b = 242 }, .bold = true },
                .secondary = .{ .ansi16 = 34, .ansi256 = 75, .rgb = .{ .r = 97, .g = 175, .b = 239 } },
                .border = .{ .ansi16 = 90, .ansi256 = 240, .rgb = .{ .r = 88, .g = 96, .b = 110 }, .dim = true },
                .muted = .{ .ansi16 = 90, .ansi256 = 245, .rgb = .{ .r = 148, .g = 154, .b = 166 }, .dim = true },
                .text = .{ .ansi16 = 37, .ansi256 = 252, .rgb = .{ .r = 220, .g = 223, .b = 228 } },
                .keyword = .{ .ansi16 = 35, .ansi256 = 176, .rgb = .{ .r = 198, .g = 120, .b = 221 } },
                .type_name = .{ .ansi16 = 33, .ansi256 = 180, .rgb = .{ .r = 229, .g = 192, .b = 123 } },
                .string = .{ .ansi16 = 32, .ansi256 = 114, .rgb = .{ .r = 152, .g = 195, .b = 121 } },
                .number = .{ .ansi16 = 33, .ansi256 = 173, .rgb = .{ .r = 209, .g = 154, .b = 102 } },
                .comment = .{ .ansi16 = 90, .ansi256 = 243, .rgb = .{ .r = 127, .g = 132, .b = 142 }, .dim = true, .italic = true },
                .func = .{ .ansi16 = 36, .ansi256 = 75, .rgb = .{ .r = 97, .g = 175, .b = 239 } },
                .decorator = .{ .ansi16 = 33, .ansi256 = 180, .rgb = .{ .r = 229, .g = 192, .b = 123 } },
                .ok = .{ .ansi16 = 32, .ansi256 = 114, .rgb = .{ .r = 152, .g = 195, .b = 121 } },
                .warn = .{ .ansi16 = 33, .ansi256 = 214, .rgb = .{ .r = 229, .g = 192, .b = 123 } },
                .err = .{ .ansi16 = 31, .ansi256 = 203, .rgb = .{ .r = 224, .g = 108, .b = 117 } },
            },
        };
    }

    pub fn open(self: Palette, out: *std.ArrayList(u8), a: std.mem.Allocator, style: Style) !void {
        if (self.mode == .none) return;
        try out.appendSlice(a, "\x1b[");
        var need_semi = false;
        if (style.bold) {
            try out.append(a, '1');
            need_semi = true;
        }
        if (style.dim) {
            if (need_semi) try out.append(a, ';');
            try out.append(a, '2');
            need_semi = true;
        }
        if (style.italic) {
            if (need_semi) try out.append(a, ';');
            try out.append(a, '3');
            need_semi = true;
        }
        if (need_semi) try out.append(a, ';');
        switch (self.mode) {
            .none => {},
            .ansi16 => try out.print(a, "{d}m", .{style.ansi16}),
            .ansi256 => try out.print(a, "38;5;{d}m", .{style.ansi256}),
            .truecolor => try out.print(a, "38;2;{d};{d};{d}m", .{ style.rgb.r, style.rgb.g, style.rgb.b }),
        }
    }

    pub fn close(self: Palette, out: *std.ArrayList(u8), a: std.mem.Allocator) !void {
        if (self.mode == .none) return;
        try out.appendSlice(a, "\x1b[0m");
    }

    pub fn paint(self: Palette, out: *std.ArrayList(u8), a: std.mem.Allocator, style: Style, text: []const u8) !void {
        if (text.len == 0) return;
        if (self.mode == .none) {
            try out.appendSlice(a, text);
            return;
        }
        try self.open(out, a, style);
        try out.appendSlice(a, text);
        try self.close(out, a);
    }
};

pub fn codepointWidth(cp: u21) usize {
    if (cp == 0) return 0;
    // Combining diacritical marks
    if ((cp >= 0x0300 and cp <= 0x036F) or (cp >= 0x1AB0 and cp <= 0x1AFF) or
        (cp >= 0x1DC0 and cp <= 0x1DFF) or (cp >= 0x20D0 and cp <= 0x20FF) or
        (cp >= 0xFE20 and cp <= 0xFE2F)) return 0;
    // Wide CJK / fullwidth / emoji ranges
    if (cp >= 0x1100 and (cp <= 0x115F or
        cp == 0x2329 or cp == 0x232A or
        (cp >= 0x2E80 and cp <= 0x303E) or
        (cp >= 0x3040 and cp <= 0xA4CF) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE10 and cp <= 0xFE6F) or
        (cp >= 0xFF00 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        (cp >= 0x1F300 and cp <= 0x1FAFF) or
        (cp >= 0x20000 and cp <= 0x3FFFD))) return 2;
    return 1;
}

/// Visible terminal column width of a UTF-8 string, ignoring ANSI SGR codes.
pub fn visibleWidth(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\x1b' and i + 1 < s.len and s[i + 1] == '[') {
            i += 2;
            while (i < s.len and (s[i] < 0x40 or s[i] > 0x7e)) : (i += 1) {}
            if (i < s.len) i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            w += 1;
            i += 1;
            continue;
        };
        if (i + n > s.len) {
            w += 1;
            break;
        }
        const cp = std.unicode.utf8Decode(s[i .. i + n]) catch {
            w += 1;
            i += 1;
            continue;
        };
        w += codepointWidth(cp);
        i += n;
    }
    return w;
}

pub fn repeatStr(out: *std.ArrayList(u8), a: std.mem.Allocator, unit: []const u8, count: usize) !void {
    for (0..count) |_| try out.appendSlice(a, unit);
}
