//! Safe terminal rendering for the inline TUI: cell-width text layout, ANSI/control sanitizing,
//! bounded tool-result folding and a streaming Markdown-to-ANSI renderer.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const MAX_LINE_BYTES: usize = 8192;
pub const MAX_PREVIEW_SCAN: usize = 65536;
pub const MAX_TOOL_PREVIEW_COLS: usize = 160;

fn inRanges(cp: u21, ranges: []const [2]u21) bool {
    for (ranges) |r| if (cp >= r[0] and cp <= r[1]) return true;
    return false;
}

/// Thinking/activity diamonds are East Asian Ambiguous; pin them to one cell so the transcript
/// grid and status-line width budget stay aligned in CJK-locale terminals.
const SINGLE_CELL_GLYPHS = [_][2]u21{
    .{ 0x25c6, 0x25c8 }, // ◆ ◇ ◈
};

/// Approximate terminal cell width (wcwidth): combining/control marks are zero, East Asian and
/// emoji ranges are two cells, everything else is one.
pub fn cellWidth(cp_in: u21) usize {
    const cp: u21 = cp_in;
    if (cp == 0) return 0;
    if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return 0;
    if (inRanges(cp, &SINGLE_CELL_GLYPHS)) return 1;
    const combining = [_][2]u21{
        .{ 0x0300, 0x036f },   .{ 0x0483, 0x0489 }, .{ 0x0591, 0x05bd }, .{ 0x05bf, 0x05bf },
        .{ 0x05c1, 0x05c2 },   .{ 0x05c4, 0x05c5 }, .{ 0x05c7, 0x05c7 }, .{ 0x0610, 0x061a },
        .{ 0x064b, 0x065f },   .{ 0x0670, 0x0670 }, .{ 0x06d6, 0x06dc }, .{ 0x06df, 0x06e4 },
        .{ 0x06e7, 0x06e8 },   .{ 0x06ea, 0x06ed }, .{ 0x0711, 0x0711 }, .{ 0x0730, 0x074a },
        .{ 0x07a6, 0x07b0 },   .{ 0x07eb, 0x07f3 }, .{ 0x0816, 0x0819 }, .{ 0x081b, 0x0823 },
        .{ 0x0825, 0x0827 },   .{ 0x0829, 0x082d }, .{ 0x0859, 0x085b }, .{ 0x08d3, 0x0902 },
        .{ 0x093a, 0x093a },   .{ 0x093c, 0x093c }, .{ 0x0941, 0x0948 }, .{ 0x094d, 0x094d },
        .{ 0x0951, 0x0957 },   .{ 0x0962, 0x0963 }, .{ 0x0981, 0x0981 }, .{ 0x09bc, 0x09bc },
        .{ 0x09c1, 0x09c4 },   .{ 0x09cd, 0x09cd }, .{ 0x09e2, 0x09e3 }, .{ 0x0a01, 0x0a02 },
        .{ 0x0a3c, 0x0a3c },   .{ 0x0a41, 0x0a42 }, .{ 0x0a47, 0x0a48 }, .{ 0x0a4b, 0x0a4d },
        .{ 0x0a51, 0x0a51 },   .{ 0x0a70, 0x0a71 }, .{ 0x0a75, 0x0a75 }, .{ 0x0a81, 0x0a82 },
        .{ 0x0abc, 0x0abc },   .{ 0x0ac1, 0x0ac5 }, .{ 0x0ac7, 0x0ac8 }, .{ 0x0acd, 0x0acd },
        .{ 0x0ae2, 0x0ae3 },   .{ 0x0b01, 0x0b01 }, .{ 0x0b3c, 0x0b3c }, .{ 0x0b3f, 0x0b3f },
        .{ 0x0b41, 0x0b44 },   .{ 0x0b4d, 0x0b4d }, .{ 0x0b56, 0x0b56 }, .{ 0x0b62, 0x0b63 },
        .{ 0x0b82, 0x0b82 },   .{ 0x0bc0, 0x0bc0 }, .{ 0x0bcd, 0x0bcd }, .{ 0x0c00, 0x0c00 },
        .{ 0x0c3e, 0x0c40 },   .{ 0x0c46, 0x0c48 }, .{ 0x0c4a, 0x0c4d }, .{ 0x0c55, 0x0c56 },
        .{ 0x0c62, 0x0c63 },   .{ 0x0c81, 0x0c81 }, .{ 0x0cbc, 0x0cbc }, .{ 0x0cbf, 0x0cbf },
        .{ 0x0cc6, 0x0cc6 },   .{ 0x0ccc, 0x0ccd }, .{ 0x0ce2, 0x0ce3 }, .{ 0x0d00, 0x0d01 },
        .{ 0x0d3b, 0x0d3c },   .{ 0x0d41, 0x0d44 }, .{ 0x0d4d, 0x0d4d }, .{ 0x0d62, 0x0d63 },
        .{ 0x0dca, 0x0dca },   .{ 0x0dd2, 0x0dd4 }, .{ 0x0dd6, 0x0dd6 }, .{ 0x0e31, 0x0e31 },
        .{ 0x0e34, 0x0e3a },   .{ 0x0e47, 0x0e4e }, .{ 0x0eb1, 0x0eb1 }, .{ 0x0eb4, 0x0ebc },
        .{ 0x0ec8, 0x0ecd },   .{ 0x0f18, 0x0f19 }, .{ 0x0f35, 0x0f35 }, .{ 0x0f37, 0x0f37 },
        .{ 0x0f39, 0x0f39 },   .{ 0x0f71, 0x0f7e }, .{ 0x0f80, 0x0f84 }, .{ 0x0f86, 0x0f87 },
        .{ 0x0f8d, 0x0f97 },   .{ 0x0f99, 0x0fbc }, .{ 0x0fc6, 0x0fc6 }, .{ 0x102d, 0x1030 },
        .{ 0x1032, 0x1037 },   .{ 0x1039, 0x103a }, .{ 0x103d, 0x103e }, .{ 0x1058, 0x1059 },
        .{ 0x105e, 0x1060 },   .{ 0x1071, 0x1074 }, .{ 0x1082, 0x1082 }, .{ 0x1085, 0x1086 },
        .{ 0x108d, 0x108d },   .{ 0x109d, 0x109d }, .{ 0x135d, 0x135f }, .{ 0x1712, 0x1714 },
        .{ 0x1732, 0x1734 },   .{ 0x1752, 0x1753 }, .{ 0x1772, 0x1773 }, .{ 0x17b4, 0x17b5 },
        .{ 0x17b7, 0x17bd },   .{ 0x17c6, 0x17c6 }, .{ 0x17c9, 0x17d3 }, .{ 0x17dd, 0x17dd },
        .{ 0x180b, 0x180d },   .{ 0x1885, 0x1886 }, .{ 0x18a9, 0x18a9 }, .{ 0x1920, 0x1922 },
        .{ 0x1927, 0x1928 },   .{ 0x1932, 0x1932 }, .{ 0x1939, 0x193b }, .{ 0x1a17, 0x1a18 },
        .{ 0x1a1b, 0x1a1b },   .{ 0x1a56, 0x1a56 }, .{ 0x1a58, 0x1a5e }, .{ 0x1a60, 0x1a60 },
        .{ 0x1a62, 0x1a62 },   .{ 0x1a65, 0x1a6c }, .{ 0x1a73, 0x1a7c }, .{ 0x1a7f, 0x1a7f },
        .{ 0x1ab0, 0x1abe },   .{ 0x1b00, 0x1b03 }, .{ 0x1b34, 0x1b34 }, .{ 0x1b36, 0x1b3a },
        .{ 0x1b3c, 0x1b3c },   .{ 0x1b42, 0x1b42 }, .{ 0x1b6b, 0x1b73 }, .{ 0x1b80, 0x1b81 },
        .{ 0x1ba2, 0x1ba5 },   .{ 0x1ba8, 0x1ba9 }, .{ 0x1bab, 0x1bad }, .{ 0x1be6, 0x1be6 },
        .{ 0x1be8, 0x1be9 },   .{ 0x1bed, 0x1bed }, .{ 0x1bef, 0x1bf1 }, .{ 0x1c2c, 0x1c33 },
        .{ 0x1c36, 0x1c37 },   .{ 0x1cd0, 0x1cd2 }, .{ 0x1cd4, 0x1ce0 }, .{ 0x1ce2, 0x1ce8 },
        .{ 0x1ced, 0x1ced },   .{ 0x1cf4, 0x1cf4 }, .{ 0x1cf8, 0x1cf9 }, .{ 0x1dc0, 0x1df9 },
        .{ 0x1dfb, 0x1dff },   .{ 0x200b, 0x200f }, .{ 0x202a, 0x202e }, .{ 0x2060, 0x206f },
        .{ 0x20d0, 0x20f0 },   .{ 0x2cef, 0x2cf1 }, .{ 0x2d7f, 0x2d7f }, .{ 0x2de0, 0x2dff },
        .{ 0x302a, 0x302d },   .{ 0x3099, 0x309a }, .{ 0xa66f, 0xa672 }, .{ 0xa674, 0xa67d },
        .{ 0xa69e, 0xa69f },   .{ 0xa6f0, 0xa6f1 }, .{ 0xa802, 0xa802 }, .{ 0xa806, 0xa806 },
        .{ 0xa80b, 0xa80b },   .{ 0xa825, 0xa826 }, .{ 0xa8c4, 0xa8c5 }, .{ 0xa8e0, 0xa8f1 },
        .{ 0xa926, 0xa92d },   .{ 0xa947, 0xa951 }, .{ 0xa980, 0xa982 }, .{ 0xa9b3, 0xa9b3 },
        .{ 0xa9b6, 0xa9b9 },   .{ 0xa9bc, 0xa9bd }, .{ 0xa9e5, 0xa9e5 }, .{ 0xaa29, 0xaa2e },
        .{ 0xaa31, 0xaa32 },   .{ 0xaa35, 0xaa36 }, .{ 0xaa43, 0xaa43 }, .{ 0xaa4c, 0xaa4c },
        .{ 0xaa7c, 0xaa7c },   .{ 0xaab0, 0xaab0 }, .{ 0xaab2, 0xaab4 }, .{ 0xaab7, 0xaab8 },
        .{ 0xaabe, 0xaabf },   .{ 0xaac1, 0xaac1 }, .{ 0xaaec, 0xaaed }, .{ 0xaaf6, 0xaaf6 },
        .{ 0xabe5, 0xabe5 },   .{ 0xabe8, 0xabe8 }, .{ 0xabed, 0xabed }, .{ 0xfb1e, 0xfb1e },
        .{ 0xfe00, 0xfe0f },   .{ 0xfe20, 0xfe2f }, .{ 0xfeff, 0xfeff }, .{ 0x1f3fb, 0x1f3ff },
        .{ 0xe0100, 0xe01ef },
    };
    if (inRanges(cp, &combining)) return 0;
    const wide = [_][2]u21{
        .{ 0x1100, 0x115f },   .{ 0x231a, 0x231b },   .{ 0x2329, 0x232a },   .{ 0x23e9, 0x23ec },
        .{ 0x23f0, 0x23f0 },   .{ 0x23f3, 0x23f3 },   .{ 0x25fd, 0x25fe },   .{ 0x2614, 0x2615 },
        .{ 0x2648, 0x2653 },   .{ 0x267f, 0x267f },   .{ 0x2693, 0x2693 },   .{ 0x26a1, 0x26a1 },
        .{ 0x26aa, 0x26ab },   .{ 0x26bd, 0x26be },   .{ 0x26c4, 0x26c5 },   .{ 0x26ce, 0x26ce },
        .{ 0x26d4, 0x26d4 },   .{ 0x26ea, 0x26ea },   .{ 0x26f2, 0x26f3 },   .{ 0x26f5, 0x26f5 },
        .{ 0x26fa, 0x26fa },   .{ 0x26fd, 0x26fd },   .{ 0x2705, 0x2705 },   .{ 0x270a, 0x270b },
        .{ 0x2728, 0x2728 },   .{ 0x274c, 0x274c },   .{ 0x274e, 0x274e },   .{ 0x2753, 0x2755 },
        .{ 0x2757, 0x2757 },   .{ 0x2795, 0x2797 },   .{ 0x27b0, 0x27b0 },   .{ 0x27bf, 0x27bf },
        .{ 0x2b1b, 0x2b1c },   .{ 0x2b50, 0x2b50 },   .{ 0x2b55, 0x2b55 },   .{ 0x2e80, 0x303e },
        .{ 0x3041, 0xa4cf },   .{ 0xa960, 0xa97f },   .{ 0xac00, 0xd7a3 },   .{ 0xf900, 0xfaff },
        .{ 0xfe10, 0xfe19 },   .{ 0xfe30, 0xfe6f },   .{ 0xff00, 0xff60 },   .{ 0xffe0, 0xffe6 },
        .{ 0x16fe0, 0x16fe4 }, .{ 0x17000, 0x187f7 }, .{ 0x18800, 0x18cd5 }, .{ 0x1b000, 0x1b2fb },
        .{ 0x1f004, 0x1f004 }, .{ 0x1f0cf, 0x1f0cf }, .{ 0x1f18e, 0x1f18e }, .{ 0x1f191, 0x1f19a },
        .{ 0x1f200, 0x1f251 }, .{ 0x1f300, 0x1f64f }, .{ 0x1f680, 0x1f6ff }, .{ 0x1f900, 0x1f9ff },
        .{ 0x1fa70, 0x1faff }, .{ 0x20000, 0x3fffd },
    };
    if (inRanges(cp, &wide)) return 2;
    return 1;
}

pub fn displayWidth(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            i += 1;
            continue;
        };
        if (i + len > s.len) break;
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch {
            i += 1;
            continue;
        };
        w += cellWidth(cp);
        i += len;
    }
    return w;
}

fn skipEscape(text: []const u8, start: usize) usize {
    var i = start + 1;
    if (i >= text.len) return i;
    const kind = text[i];
    if (kind == '[') {
        i += 1;
        while (i < text.len and !(text[i] >= 0x40 and text[i] <= 0x7e)) i += 1;
        if (i < text.len) i += 1;
        return i;
    }
    if (kind == ']' or kind == 'P' or kind == 'X' or kind == '^' or kind == '_') {
        i += 1;
        while (i < text.len) {
            if (text[i] == 0x07) return i + 1;
            if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') return i + 2;
            i += 1;
        }
        return i;
    }
    // Two-byte escape; UTF-8 continuation bytes belong to the escape's payload and are skipped.
    return @min(i + 1, text.len);
}

/// Removes terminal escape sequences and unsafe control characters, preserving UTF-8 and newlines.
pub fn sanitize(a: Allocator, text: []const u8, max_bytes: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < text.len and out.items.len < max_bytes) {
        const b = text[i];
        if (b == 0x1b) {
            i = skipEscape(text, i);
            continue;
        }
        if (b == '\r') {
            if (i + 1 < text.len and text[i + 1] == '\n') i += 1 else try out.append(a, '\n');
            i += 1;
            continue;
        }
        if (b == '\n') {
            try out.append(a, '\n');
            i += 1;
            continue;
        }
        if (b == '\t') {
            var n: usize = 0;
            while (n < 4 and out.items.len < max_bytes) : (n += 1) try out.append(a, ' ');
            i += 1;
            continue;
        }
        if (b < 0x20 or b == 0x7f or (b >= 0x80 and b < 0xa0)) {
            i += 1;
            continue;
        }
        if (b < 0x80) {
            try out.append(a, b);
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(b) catch {
            i += 1;
            continue;
        };
        if (i + len > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + len]) catch {
            i += 1;
            continue;
        };
        if (cp < 0xa0 or cp == 0x2028 or cp == 0x2029) {
            if (cp == 0x2028 or cp == 0x2029) {
                if (out.items.len < max_bytes) try out.append(a, ' ');
            }
            i += len;
            continue;
        }
        if (out.items.len + len > max_bytes) break;
        try out.appendSlice(a, text[i .. i + len]);
        i += len;
    }
    return out.toOwnedSlice(a);
}

/// Flattens sanitized text to a single line (newlines/tabs become spaces) and truncates it to a
/// cell budget. Used for picker labels, tool cards and other one-line previews.
pub fn oneLine(a: Allocator, text: []const u8, max_cells: usize) ![]u8 {
    const scan = @min(text.len, max_cells * 8 + 1024);
    const clean = try sanitize(a, text[0..scan], scan);
    defer a.free(clean);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var prev_space = true;
    var i: usize = 0;
    while (i < clean.len) {
        const b = clean[i];
        if (b == '\n' or b == '\r' or b == '\t') {
            if (!prev_space) try buf.append(a, ' ');
            prev_space = true;
            i += 1;
            continue;
        }
        if (b < 0x80) {
            try buf.append(a, b);
            prev_space = b == ' ';
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(b) catch 1;
        const n = @min(len, clean.len - i);
        try buf.appendSlice(a, clean[i .. i + n]);
        prev_space = false;
        i += n;
    }
    const trimmed = std.mem.trim(u8, buf.items, " ");
    return truncateCells(a, trimmed, max_cells, true);
}

/// Truncates to a cell budget at UTF-8 boundaries; optionally appends a single-cell ellipsis.
pub fn truncateCells(a: Allocator, text: []const u8, max_cells: usize, ellipsis: bool) ![]u8 {
    if (max_cells == 0) return a.dupe(u8, "");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var used: usize = 0;
    var i: usize = 0;
    var clipped = false;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            i += 1;
            continue;
        };
        if (i + len > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + len]) catch {
            i += 1;
            continue;
        };
        const w = cellWidth(cp);
        const limit = if (ellipsis) max_cells -| 1 else max_cells;
        if (used + w > limit) {
            clipped = true;
            break;
        }
        try out.appendSlice(a, text[i .. i + len]);
        used += w;
        i += len;
    }
    if (clipped and ellipsis and max_cells > 0) try out.appendSlice(a, "…");
    return out.toOwnedSlice(a);
}

// ---- reference-compatible terminal palette and style engine ---------------------------------------------------- //

pub const StyleMode = enum { none, basic, indexed, true_color };
pub const Role = enum { accent, assistant, dim, faint, border, link, ok, err, warn, code, add, del };
pub const Rgb = struct { r: u8, g: u8, b: u8 };
pub const Color = union(enum) { role: Role, rgb: Rgb };
pub const Style = struct {
    fg: ?Color = null,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,
    reverse: bool = false,
};
pub const Theme = struct {
    mode: StyleMode = .true_color,
    dark: bool = true,
    /// Select the single ASCII glyph fallback table (for terminals that cannot render the
    /// transcript glyphs). Set via config `ascii_glyphs` or `ZHAND_ASCII_GLYPHS`.
    ascii_glyphs: bool = false,
};

/// Single ASCII-fallback table for the message-stream glyphs. Lookups go through `glyph()` so
/// enabling the fallback never changes layout logic elsewhere.
pub const AsciiFallback = struct { glyph: []const u8, ascii: []const u8 };
pub const ASCII_FALLBACK = [_]AsciiFallback{
    .{ .glyph = "⎿", .ascii = "|_" },
    .{ .glyph = "●", .ascii = "*" },
    .{ .glyph = "◇", .ascii = "o" },
    .{ .glyph = "◈", .ascii = "O" },
    .{ .glyph = "◆", .ascii = "@" },
};

pub fn glyph(text: []const u8, theme: Theme) []const u8 {
    if (!theme.ascii_glyphs) return text;
    for (ASCII_FALLBACK) |entry| {
        if (std.mem.eql(u8, entry.glyph, text)) return entry.ascii;
    }
    return text;
}

/// Live activity pulse frames (`◇` is reserved for thinking); one frame every 250 ms.
pub const STATUS_PULSE_FRAMES = [_][]const u8{ "◇", "◈", "◆", "◈" };
pub const STATUS_PULSE_FRAME_S: f64 = 0.25;

/// Frame index for the live activity glyph at `elapsed_s` since the turn began.
pub fn statusPulseFrame(elapsed_s: f64) usize {
    if (!(elapsed_s > 0) or !std.math.isFinite(elapsed_s)) return 0;
    const cycle_s = STATUS_PULSE_FRAME_S * @as(f64, @floatFromInt(STATUS_PULSE_FRAMES.len));
    const phase = @mod(elapsed_s, cycle_s);
    const step: usize = @intFromFloat(@floor(phase / STATUS_PULSE_FRAME_S));
    return step % STATUS_PULSE_FRAMES.len;
}

/// Glyph for the live activity line: static `◇` when `pulse` is off, otherwise the pulse frame
/// for `elapsed_s`. Routes through `glyph()` so ASCII fallback maps `◇ ◈ ◆` to `o O @`.
pub fn statusGlyph(elapsed_s: f64, pulse: bool, theme: Theme) []const u8 {
    if (!pulse) return glyph(STATUS_PULSE_FRAMES[0], theme);
    return glyph(STATUS_PULSE_FRAMES[statusPulseFrame(elapsed_s)], theme);
}

fn rolePair(role: Role) [2]Rgb {
    return switch (role) {
        .accent => .{ .{ .r = 0x4e, .g = 0x6e, .b = 0xf2 }, .{ .r = 0x6e, .g = 0x8b, .b = 0xff } },
        .assistant => .{ .{ .r = 0x7c, .g = 0x3a, .b = 0xed }, .{ .r = 0xa7, .g = 0x8b, .b = 0xfa } },
        .dim => .{ .{ .r = 0x55, .g = 0x5b, .b = 0x65 }, .{ .r = 0xa2, .g = 0xa7, .b = 0xaf } },
        .faint => .{ .{ .r = 0x67, .g = 0x6d, .b = 0x77 }, .{ .r = 0x8e, .g = 0x93, .b = 0x9b } },
        .border => .{ .{ .r = 0xc9, .g = 0xcd, .b = 0xd4 }, .{ .r = 0x44, .g = 0x47, .b = 0x4e } },
        .link, .code => .{ .{ .r = 0x3d, .g = 0x5c, .b = 0xe0 }, .{ .r = 0x8f, .g = 0xa5, .b = 0xff } },
        .ok, .add => .{ .{ .r = 0x12, .g = 0x80, .b = 0x5c }, .{ .r = 0x4c, .g = 0xc3, .b = 0x8a } },
        .err, .del => .{ .{ .r = 0xd9, .g = 0x2d, .b = 0x20 }, .{ .r = 0xff, .g = 0x6b, .b = 0x5e } },
        .warn => .{ .{ .r = 0xa1, .g = 0x5c, .b = 0x07 }, .{ .r = 0xe5, .g = 0xa4, .b = 0x43 } },
    };
}

fn roleRgb(role: Role, dark: bool) Rgb {
    const p = rolePair(role);
    return if (dark) p[1] else p[0];
}

fn basicRoleCode(role: Role) usize {
    return switch (role) {
        .accent => 94,
        .assistant => 95,
        .dim, .faint, .border => 90,
        .link, .code => 34,
        .ok, .add => 32,
        .err, .del => 31,
        .warn => 33,
    };
}

fn cube(v: u8) u8 {
    if (v < 48) return 0;
    if (v < 115) return 1;
    return (v - 35) / 40;
}

fn indexedRgb(c: Rgb) usize {
    return 16 + 36 * @as(usize, cube(c.r)) + 6 * @as(usize, cube(c.g)) + @as(usize, cube(c.b));
}

fn basicRgbCode(c: Rgb) usize {
    if (c.b > 200 and c.r > 0x68) return 95;
    if (c.b > 200) return 94;
    if (c.r > c.g and c.r > c.b) return 31;
    if (c.g > c.r and c.g > c.b) return 32;
    return 90;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var same = true;
        for (needle, 0..) |ch, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(ch)) {
                same = false;
                break;
            }
        }
        if (same) return true;
    }
    return false;
}

fn envTruthy(value: []const u8) bool {
    const v = std.mem.trim(u8, value, " \t\r\n");
    if (v.len == 0) return false;
    return !(std.ascii.eqlIgnoreCase(v, "0") or std.ascii.eqlIgnoreCase(v, "false") or
        std.ascii.eqlIgnoreCase(v, "no") or std.ascii.eqlIgnoreCase(v, "off") or
        std.ascii.eqlIgnoreCase(v, "none"));
}

/// Detects the terminal palette the way reference does: NO_COLOR/dumb, COLORTERM, TERM, and the
/// `theme` setting / COLORFGBG background when known.
pub fn detectTheme(theme_setting: ?[]const u8) Theme {
    return detectThemeWith(theme_setting, false);
}

/// `detectTheme` plus the config-controlled ASCII glyph fallback (`ascii_glyphs`); the
/// `ZHAND_ASCII_GLYPHS` (or `ZHAND_ASCII`) environment variable also enables the same table.
pub fn detectThemeWith(theme_setting: ?[]const u8, ascii_cfg: bool) Theme {
    const env_mod = @import("env.zig");
    const ascii_glyphs = ascii_cfg or
        (if (env_mod.get("ZHAND_ASCII_GLYPHS")) |v| envTruthy(v) else false) or
        (if (env_mod.get("ZHAND_ASCII")) |v| envTruthy(v) else false);
    const no_color = env_mod.get("NO_COLOR") orelse "";
    const term = env_mod.get("TERM") orelse "";
    var mode: StyleMode = .basic;
    if (no_color.len != 0 or std.mem.eql(u8, term, "dumb")) {
        mode = .none;
    } else {
        const colorterm = env_mod.get("COLORTERM") orelse "";
        if (containsIgnoreCase(colorterm, "truecolor") or containsIgnoreCase(colorterm, "24bit")) {
            mode = .true_color;
        } else if (std.mem.indexOf(u8, term, "256") != null) {
            mode = .indexed;
        }
    }
    var dark = true;
    var use_bg = true;
    if (theme_setting) |setting| {
        if (std.mem.eql(u8, setting, "light")) {
            dark = false;
            use_bg = false;
        } else if (std.mem.eql(u8, setting, "dark")) {
            dark = true;
            use_bg = false;
        }
    }
    if (use_bg) {
        if (env_mod.get("COLORFGBG")) |fgbg| {
            var last = fgbg;
            if (std.mem.lastIndexOfScalar(u8, fgbg, ';')) |i| last = fgbg[i + 1 ..];
            if (std.fmt.parseInt(u8, std.mem.trim(u8, last, " \t"), 10)) |bg| {
                dark = !(bg == 7 or bg == 15);
            } else |_| {}
        }
    }
    return .{ .mode = mode, .dark = dark, .ascii_glyphs = ascii_glyphs };
}

fn isPlainStyle(style: Style) bool {
    return style.fg == null and !style.bold and !style.dim and !style.italic and !style.underline and !style.strike and !style.reverse;
}

fn colorEql(a: ?Color, b: ?Color) bool {
    if (a == null or b == null) return a == null and b == null;
    return switch (a.?) {
        .role => |ar| switch (b.?) {
            .role => |br| ar == br,
            .rgb => false,
        },
        .rgb => |ac| switch (b.?) {
            .rgb => |bc| ac.r == bc.r and ac.g == bc.g and ac.b == bc.b,
            .role => false,
        },
    };
}

fn styleEql(a: Style, b: Style) bool {
    return colorEql(a.fg, b.fg) and a.bold == b.bold and a.dim == b.dim and a.italic == b.italic and
        a.underline == b.underline and a.strike == b.strike and a.reverse == b.reverse;
}

fn addCode(buf: []u8, pos: *usize, text: []const u8) void {
    if (text.len == 0) return;
    if (pos.* > 0) {
        if (pos.* >= buf.len) return;
        buf[pos.*] = ';';
        pos.* += 1;
    }
    if (pos.* + text.len > buf.len) return;
    @memcpy(buf[pos.* .. pos.* + text.len], text);
    pos.* += text.len;
}

fn addCodeNum(buf: []u8, pos: *usize, value: usize) void {
    var tmp: [24]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{d}", .{value}) catch return;
    addCode(buf, pos, s);
}

/// Writes the SGR escape for `style`; returns true when any code was emitted.
fn appendSgr(a: Allocator, out: *std.ArrayList(u8), style: Style, theme: Theme) !bool {
    var codes: [160]u8 = undefined;
    var n: usize = 0;
    if (style.bold) addCode(&codes, &n, "1");
    if (style.dim) addCode(&codes, &n, "2");
    if (style.italic) addCode(&codes, &n, "3");
    if (style.underline) addCode(&codes, &n, "4");
    if (style.reverse) addCode(&codes, &n, "7");
    if (style.strike) addCode(&codes, &n, "9");
    if (style.fg) |color| {
        switch (color) {
            .role => |role| switch (theme.mode) {
                .none => {},
                .basic => addCodeNum(&codes, &n, basicRoleCode(role)),
                .indexed => {
                    var tmp: [32]u8 = undefined;
                    const s = std.fmt.bufPrint(&tmp, "38;5;{d}", .{indexedRgb(roleRgb(role, theme.dark))}) catch "";
                    addCode(&codes, &n, s);
                },
                .true_color => {
                    const c = roleRgb(role, theme.dark);
                    var tmp: [40]u8 = undefined;
                    const s = std.fmt.bufPrint(&tmp, "38;2;{d};{d};{d}", .{ c.r, c.g, c.b }) catch "";
                    addCode(&codes, &n, s);
                },
            },
            .rgb => |c| switch (theme.mode) {
                .none => {},
                .basic => addCodeNum(&codes, &n, basicRgbCode(c)),
                .indexed => {
                    var tmp: [32]u8 = undefined;
                    const s = std.fmt.bufPrint(&tmp, "38;5;{d}", .{indexedRgb(c)}) catch "";
                    addCode(&codes, &n, s);
                },
                .true_color => {
                    var tmp: [40]u8 = undefined;
                    const s = std.fmt.bufPrint(&tmp, "38;2;{d};{d};{d}", .{ c.r, c.g, c.b }) catch "";
                    addCode(&codes, &n, s);
                },
            },
        }
    }
    if (theme.mode == .none and !style.dim) {
        if (style.fg) |color| switch (color) {
            .role => |role| if (role == .dim or role == .faint or role == .border) addCode(&codes, &n, "2"),
            .rgb => {},
        };
    }
    if (n == 0) return false;
    try out.appendSlice(a, "\x1b[");
    try out.appendSlice(a, codes[0..n]);
    try out.append(a, 'm');
    return true;
}

const RenderSpan = struct { text: []const u8, style: Style = .{} };
const RenderLine = struct {
    spans: std.ArrayList(RenderSpan) = .empty,

    fn push(self: *RenderLine, a: Allocator, text: []const u8, style: Style) !void {
        if (text.len == 0) return;
        try self.spans.append(a, .{ .text = text, .style = style });
    }

    fn width(self: *const RenderLine) usize {
        var w: usize = 0;
        for (self.spans.items) |s| w += displayWidth(s.text);
        return w;
    }

    fn clone(self: *const RenderLine, a: Allocator) !RenderLine {
        var out = RenderLine{};
        try out.spans.appendSlice(a, self.spans.items);
        return out;
    }
};

fn trimEndLine(line: *RenderLine) void {
    while (line.spans.items.len > 0) {
        const idx = line.spans.items.len - 1;
        const trimmed = std.mem.trimEnd(u8, line.spans.items[idx].text, " ");
        if (trimmed.len == 0) {
            _ = line.spans.pop();
            continue;
        }
        line.spans.items[idx].text = trimmed;
        break;
    }
}

fn spacesLine(a: Allocator, n: usize, style: Style) !RenderLine {
    var line = RenderLine{};
    if (n > 0) {
        const buf = try a.alloc(u8, n);
        @memset(buf, ' ');
        try line.push(a, buf, style);
    }
    return line;
}

const CLOSING_PUNCT = "，。、；：！？）」』】》〉〕］｝”’…—·％,.;:!?)";

fn pieces(a: Allocator, spans: []const RenderSpan) ![]RenderSpan {
    var out: std.ArrayList(RenderSpan) = .empty;
    for (spans) |span| {
        const text = span.text;
        var i: usize = 0;
        var start: usize = 0;
        var open = false;
        var kind: u8 = 0;
        while (i < text.len) {
            const char_start = i;
            const b = text[i];
            const blen = std.unicode.utf8ByteSequenceLength(b) catch 1;
            const n = @min(blen, text.len - i);
            const cp: u21 = if (n == blen) (std.unicode.utf8Decode(text[i .. i + n]) catch @as(u21, b)) else @as(u21, b);
            i += n;
            const cw = cellWidth(cp);
            const k: u8 = if (cp == ' ') 1 else if (cw == 2) 2 else 3;
            const closing = std.mem.indexOf(u8, CLOSING_PUNCT, text[char_start..i]) != null;
            if (open and (k != kind or k == 2) and !(closing and kind != 1)) {
                try out.append(a, .{ .text = text[start..char_start], .style = span.style });
                start = char_start;
                open = false;
            }
            if (!open) {
                start = char_start;
                open = true;
            }
            if (!closing or kind == 0) kind = k;
        }
        if (open) try out.append(a, .{ .text = text[start..], .style = span.style });
    }
    return out.toOwnedSlice(a);
}

fn wrapSpans(a: Allocator, spans: []const RenderSpan, cells_in: usize, first: *const RenderLine, rest: *const RenderLine) ![]RenderLine {
    const cells = @max(cells_in, 1);
    const ps = try pieces(a, spans);
    var lines: std.ArrayList(RenderLine) = .empty;
    var line = try first.clone(a);
    var room = cells -| line.width();
    if (room == 0) room = 1;
    var used: usize = 0;
    var fresh = true;
    for (ps) |piece| {
        if (std.mem.indexOfScalar(u8, piece.text, '\n') != null) {
            try lines.append(a, line);
            line = try rest.clone(a);
            room = cells -| line.width();
            if (room == 0) room = 1;
            used = 0;
            fresh = true;
            continue;
        }
        const w = displayWidth(piece.text);
        const space = piece.text.len > 0 and piece.text[0] == ' ';
        if (space and fresh) continue;
        if (used + w > room and used > 0) {
            trimEndLine(&line);
            try lines.append(a, line);
            line = try rest.clone(a);
            room = cells -| line.width();
            if (room == 0) room = 1;
            used = 0;
            if (space) {
                fresh = true;
                continue;
            }
        }
        if (w > room) {
            var j: usize = 0;
            while (j < piece.text.len) {
                const blen = std.unicode.utf8ByteSequenceLength(piece.text[j]) catch 1;
                const n = @min(blen, piece.text.len - j);
                const cp: u21 = if (n == blen) (std.unicode.utf8Decode(piece.text[j .. j + n]) catch @as(u21, piece.text[j])) else @as(u21, piece.text[j]);
                const cw = cellWidth(cp);
                if (used + cw > room and used > 0) {
                    trimEndLine(&line);
                    try lines.append(a, line);
                    line = try rest.clone(a);
                    room = cells -| line.width();
                    if (room == 0) room = 1;
                    used = 0;
                }
                try line.push(a, piece.text[j .. j + n], piece.style);
                used += cw;
                j += n;
            }
        } else {
            try line.push(a, piece.text, piece.style);
            used += w;
        }
        fresh = false;
    }
    trimEndLine(&line);
    try lines.append(a, line);
    return lines.toOwnedSlice(a);
}

const MdLink = struct { label: []const u8, url: []const u8, end: usize };

fn parseMdLink(text: []const u8, start: usize) ?MdLink {
    if (start >= text.len or text[start] != '[') return null;
    var close: usize = start + 1;
    while (close < text.len) : (close += 1) {
        if (text[close] == ']' and (close == start + 1 or text[close - 1] != '\\')) break;
    }
    if (close >= text.len or close + 1 >= text.len or text[close + 1] != '(') return null;
    const pclose = std.mem.indexOfScalarPos(u8, text, close + 2, ')') orelse return null;
    var inner = std.mem.trim(u8, text[close + 2 .. pclose], " \t");
    if (std.mem.indexOfAny(u8, inner, " \t")) |sp| inner = inner[0..sp];
    if (inner.len >= 2 and ((inner[0] == '<' and inner[inner.len - 1] == '>') or (inner[0] == '"' and inner[inner.len - 1] == '"'))) inner = inner[1 .. inner.len - 1];
    return .{ .label = text[start + 1 .. close], .url = inner, .end = pclose + 1 };
}

fn inlineStyle(base: Style, fg: ?Color, bold: bool, italic: bool, underline: bool, strike: bool) Style {
    var s = base;
    if (fg) |c| s.fg = c;
    if (bold) s.bold = true;
    if (italic) s.italic = true;
    if (underline) s.underline = true;
    if (strike) s.strike = true;
    return s;
}

fn inlinePush(out: *std.ArrayList(RenderSpan), a: Allocator, text: []const u8, style: Style) !void {
    if (text.len == 0) return;
    try out.append(a, .{ .text = text, .style = style });
}

fn appendInlineSpans(a: Allocator, out: *std.ArrayList(RenderSpan), text: []const u8, base: Style, depth: usize) !void {
    if (depth > 8) {
        try inlinePush(out, a, text, base);
        return;
    }
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (std.mem.indexOfScalar(u8, "\\`![~*_", c) == null) {
            var j = i + 1;
            while (j < text.len and std.mem.indexOfScalar(u8, "\\`![~*_", text[j]) == null) j += 1;
            try inlinePush(out, a, text[i..j], base);
            i = j;
            continue;
        }
        if (c == '\\' and i + 1 < text.len and std.mem.indexOfScalar(u8, "\\`*_{}[]()#+-.!~|>", text[i + 1]) != null) {
            try inlinePush(out, a, text[i + 1 .. i + 2], base);
            i += 2;
            continue;
        }
        if (c == '`') {
            var n: usize = 0;
            while (i + n < text.len and text[i + n] == '`') n += 1;
            if (std.mem.indexOfPos(u8, text, i + n, text[i .. i + n])) |end| {
                try inlinePush(out, a, text[i + n .. end], inlineStyle(base, .{ .role = .code }, false, false, false, false));
                i = end + n;
                continue;
            }
        }
        if (c == '!' and i + 1 < text.len and text[i + 1] == '[') {
            if (parseMdLink(text, i + 1)) |l| {
                const dim = inlineStyle(base, .{ .role = .dim }, false, false, false, false);
                try inlinePush(out, a, "[image: ", dim);
                try appendInlineSpans(a, out, l.label, dim, depth + 1);
                try inlinePush(out, a, "]", dim);
                i = l.end;
                continue;
            }
        }
        if (c == '[') {
            if (parseMdLink(text, i)) |l| {
                const link_style = inlineStyle(base, .{ .role = .link }, false, false, true, false);
                try appendInlineSpans(a, out, l.label, link_style, depth + 1);
                if (l.url.len != 0 and !std.mem.eql(u8, l.label, l.url) and l.url[0] != '#') {
                    const dim = Style{ .fg = .{ .role = .dim } };
                    try inlinePush(out, a, " (", dim);
                    try inlinePush(out, a, l.url, dim);
                    try inlinePush(out, a, ")", dim);
                }
                i = l.end;
                continue;
            }
        }
        if (c == '~' and i + 1 < text.len and text[i + 1] == '~') {
            const marker = "~~";
            if (std.mem.indexOfPos(u8, text, i + 2, marker)) |end| {
                try appendInlineSpans(a, out, text[i + 2 .. end], inlineStyle(base, null, false, false, false, true), depth + 1);
                i = end + 2;
                continue;
            }
        }
        if (((c == '*' and i + 1 < text.len and text[i + 1] == '*') or (c == '_' and i + 1 < text.len and text[i + 1] == '_'))) {
            const marker = text[i .. i + 2];
            if (std.mem.indexOfPos(u8, text, i + 2, marker)) |end| {
                if (end > i + 2) {
                    try appendInlineSpans(a, out, text[i + 2 .. end], inlineStyle(base, null, true, false, false, false), depth + 1);
                    i = end + 2;
                    continue;
                }
            }
        }
        if ((c == '*' or c == '_') and i + 1 < text.len and text[i + 1] != ' ' and (i == 0 or text[i - 1] == ' ' or text[i - 1] == '(' or text[i - 1] == '[')) {
            const marker = text[i .. i + 1];
            if (std.mem.indexOfPos(u8, text, i + 1, marker)) |end| {
                if (end > i + 1 and text[end - 1] != ' ') {
                    try appendInlineSpans(a, out, text[i + 1 .. end], inlineStyle(base, null, false, true, false, false), depth + 1);
                    i = end + 1;
                    continue;
                }
            }
        }
        const blen = std.unicode.utf8ByteSequenceLength(c) catch 1;
        const n = @min(blen, text.len - i);
        try inlinePush(out, a, text[i .. i + n], base);
        i += n;
    }
}

fn inlineLine(a: Allocator, text: []const u8, base: Style) !RenderLine {
    var spans: std.ArrayList(RenderSpan) = .empty;
    try appendInlineSpans(a, &spans, text, base, 0);
    var line = RenderLine{};
    try line.spans.appendSlice(a, spans.items);
    return line;
}

const FenceInfo = struct { ch: u8, len: usize, info: []const u8 };

fn fenceInfo(line: []const u8) ?FenceInfo {
    const t = std.mem.trimStart(u8, line, " \t");
    if (t.len < 3 or (t[0] != '`' and t[0] != '~')) return null;
    const ch = t[0];
    var n: usize = 0;
    while (n < t.len and t[n] == ch) n += 1;
    if (n < 3) return null;
    const rest = std.mem.trim(u8, t[n..], " \t");
    var info_end: usize = 0;
    while (info_end < rest.len and rest[info_end] != ' ' and rest[info_end] != '\t') info_end += 1;
    return .{ .ch = ch, .len = n, .info = rest[0..info_end] };
}

fn isFenceClose(line: []const u8, ch: u8) bool {
    const t = std.mem.trim(u8, line, " \t");
    if (t.len < 3 or t[0] != ch) return false;
    var n: usize = 0;
    while (n < t.len and t[n] == ch) n += 1;
    if (n < 3) return false;
    return std.mem.trim(u8, t[n..], " \t").len == 0;
}

const HeadingInfo = struct { level: u8, content: []const u8 };

fn headingInfo(line: []const u8) ?HeadingInfo {
    const t = std.mem.trimStart(u8, line, " \t");
    var n: usize = 0;
    while (n < t.len and t[n] == '#' and n < 6) n += 1;
    if (n == 0) return null;
    if (n < t.len and t[n] != ' ' and t[n] != '\t') return null;
    return .{ .level = @intCast(n), .content = std.mem.trim(u8, t[n..], " \t") };
}

fn isRuleLine(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " \t");
    if (t.len < 3) return false;
    var marker: u8 = 0;
    var count: usize = 0;
    for (t) |c| {
        if (c == ' ' or c == '\t') continue;
        if (c != '-' and c != '*' and c != '_') return false;
        if (marker == 0) marker = c else if (marker != c) return false;
        count += 1;
    }
    return count >= 3;
}

const ListItemInfo = struct { depth: usize, ordered: bool, number: usize, content: []const u8 };

fn leadingSpaces(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and line[n] == ' ') n += 1;
    return n;
}

fn parseListItem(line: []const u8) ?ListItemInfo {
    const lead = leadingSpaces(line);
    if (lead >= line.len) return null;
    const depth = lead / 2;
    const rest = line[lead..];
    if ((rest[0] == '-' or rest[0] == '*' or rest[0] == '+') and (rest.len == 1 or rest[1] == ' ' or rest[1] == '\t')) {
        const content = if (rest.len > 1) std.mem.trimStart(u8, rest[2..], " \t") else "";
        return .{ .depth = depth, .ordered = false, .number = 0, .content = content };
    }
    var d: usize = 0;
    while (d < rest.len and std.ascii.isDigit(rest[d])) d += 1;
    if (d > 0 and d + 1 < rest.len and (rest[d] == '.' or rest[d] == ')') and (rest[d + 1] == ' ' or rest[d + 1] == '\t')) {
        const num = std.fmt.parseInt(usize, rest[0..d], 10) catch 1;
        return .{ .depth = depth, .ordered = true, .number = num, .content = std.mem.trimStart(u8, rest[d + 2 ..], " \t") };
    }
    return null;
}

const TableSep = struct { valid: bool };

fn splitTableRow(a: Allocator, line: []const u8) ![][]const u8 {
    var cells: std.ArrayList([]const u8) = .empty;
    var s = std.mem.trim(u8, line, " \t");
    if (s.len > 0 and s[0] == '|') s = s[1..];
    if (s.len > 0 and s[s.len - 1] == '|') s = s[0 .. s.len - 1];
    var it = std.mem.splitScalar(u8, s, '|');
    while (it.next()) |cell| try cells.append(a, std.mem.trim(u8, cell, " \t"));
    return cells.toOwnedSlice(a);
}

fn isTableSeparator(cells: []const []const u8) bool {
    if (cells.len == 0) return false;
    for (cells) |cell| {
        if (cell.len == 0) return false;
        var dashes: usize = 0;
        for (cell) |c| {
            if (c == '-') {
                dashes += 1;
            } else if (c != ':' and c != ' ') {
                return false;
            }
        }
        if (dashes == 0) return false;
    }
    return true;
}

fn isTableStart(a: Allocator, lines: []const []const u8, idx: usize) bool {
    if (idx + 1 >= lines.len) return false;
    if (std.mem.indexOfScalar(u8, lines[idx], '|') == null) return false;
    if (std.mem.indexOfScalar(u8, lines[idx + 1], '|') == null and std.mem.indexOfScalar(u8, lines[idx + 1], '-') == null) return false;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const sep = splitTableRow(ar, lines[idx + 1]) catch return false;
    return isTableSeparator(sep);
}

fn appendTruncatedSpan(a: Allocator, line: *RenderLine, text: []const u8, style: Style, room: usize) !void {
    if (room == 0) return;
    const total = displayWidth(text);
    if (total <= room) {
        try line.push(a, text, style);
        return;
    }
    var used: usize = 0;
    var i: usize = 0;
    var cut: usize = 0;
    while (i < text.len) {
        const blen = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const n = @min(blen, text.len - i);
        const cp: u21 = if (n == blen) (std.unicode.utf8Decode(text[i .. i + n]) catch @as(u21, text[i])) else @as(u21, text[i]);
        const cw = cellWidth(cp);
        if (used + cw + 1 > room) break;
        used += cw;
        i += n;
        cut = i;
    }
    if (cut > 0) try line.push(a, text[0..cut], style);
    try line.push(a, "…", style);
}

fn fitLine(a: Allocator, line: *const RenderLine, cells: usize) !RenderLine {
    var out = RenderLine{};
    if (line.width() <= cells) return line.clone(a);
    var used: usize = 0;
    for (line.spans.items) |span| {
        const w = displayWidth(span.text);
        if (used + w <= cells) {
            try out.spans.append(a, span);
            used += w;
            continue;
        }
        const room = cells - used;
        try appendTruncatedSpan(a, &out, span.text, span.style, room);
        break;
    }
    return out;
}

const Renderer = struct {
    ar: Allocator,
    cells: usize,
    theme: Theme,
    out: std.ArrayList(RenderLine) = .empty,

    fn blank(self: *Renderer) !void {
        try self.out.append(self.ar, RenderLine{});
    }

    fn appendWrapped(self: *Renderer, spans: []const RenderSpan, first: *const RenderLine, rest: *const RenderLine) !void {
        const lines = try wrapSpans(self.ar, spans, self.cells, first, rest);
        for (lines) |line| try self.out.append(self.ar, line);
    }

    fn paragraph(self: *Renderer, raw_lines: []const []const u8, base: Style, first: *const RenderLine, rest: *const RenderLine) !void {
        var spans: std.ArrayList(RenderSpan) = .empty;
        for (raw_lines, 0..) |raw, idx| {
            var line = raw;
            var hard = false;
            if (std.mem.endsWith(u8, line, "  ")) hard = true;
            line = std.mem.trim(u8, line, " \t");
            if (!hard and line.len > 0 and line[line.len - 1] == '\\') {
                hard = true;
                line = line[0 .. line.len - 1];
            }
            try appendInlineSpans(self.ar, &spans, line, base, 0);
            if (idx + 1 < raw_lines.len) {
                try spans.append(self.ar, .{ .text = if (hard) "\n" else " ", .style = .{} });
            }
        }
        try self.appendWrapped(spans.items, first, rest);
        try self.blank();
    }

    fn heading(self: *Renderer, info: HeadingInfo) !void {
        var base = Style{ .bold = true };
        if (info.level == 1) base.underline = true;
        var spans: std.ArrayList(RenderSpan) = .empty;
        try appendInlineSpans(self.ar, &spans, info.content, base, 0);
        const empty = RenderLine{};
        try self.appendWrapped(spans.items, &empty, &empty);
        try self.blank();
    }

    fn rule(self: *Renderer) !void {
        const n = @min(self.cells, 40);
        var line = RenderLine{};
        if (n > 0) {
            var buf: std.ArrayList(u8) = .empty;
            for (0..n) |_| try buf.appendSlice(self.ar, "─");
            try line.push(self.ar, buf.items, Style{ .fg = .{ .role = .faint } });
        }
        try self.out.append(self.ar, line);
        try self.blank();
    }

    fn codeBlock(self: *Renderer, lang: []const u8, body: []const []const u8) !void {
        if (lang.len > 0) {
            var label = RenderLine{};
            try label.push(self.ar, lang, Style{ .fg = .{ .role = .faint } });
            try self.out.append(self.ar, label);
        }
        const code_style = Style{ .fg = .{ .role = .code } };
        const prefix = try spacesLine(self.ar, 2, Style{});
        if (body.len == 0) {
            try self.out.append(self.ar, prefix);
        } else {
            for (body) |raw| {
                var line = try prefix.clone(self.ar);
                const room = self.cells -| line.width();
                if (room == 0 or raw.len == 0) {
                    try self.out.append(self.ar, line);
                    continue;
                }
                var used: usize = 0;
                var i: usize = 0;
                while (i < raw.len) {
                    const blen = std.unicode.utf8ByteSequenceLength(raw[i]) catch 1;
                    const n = @min(blen, raw.len - i);
                    const cp: u21 = if (n == blen) (std.unicode.utf8Decode(raw[i .. i + n]) catch @as(u21, raw[i])) else @as(u21, raw[i]);
                    const cw = cellWidth(cp);
                    if (used + cw > room and used > 0) {
                        try self.out.append(self.ar, line);
                        line = try prefix.clone(self.ar);
                        used = 0;
                    }
                    try line.push(self.ar, raw[i .. i + n], code_style);
                    used += cw;
                    i += n;
                }
                try self.out.append(self.ar, line);
            }
        }
        try self.blank();
    }

    fn quoteLine(self: *Renderer, depth: usize, content: []const u8) !void {
        var prefix = RenderLine{};
        const faint = Style{ .fg = .{ .role = .faint } };
        var d: usize = 0;
        while (d < depth) : (d += 1) try prefix.push(self.ar, "│ ", faint);
        const base = Style{ .fg = .{ .role = .dim }, .italic = true };
        var spans: std.ArrayList(RenderSpan) = .empty;
        try appendInlineSpans(self.ar, &spans, content, base, 0);
        try self.appendWrapped(spans.items, &prefix, &prefix);
    }

    fn listItem(self: *Renderer, item: ListItemInfo, spans: []const RenderSpan) !void {
        const base_indent = item.depth * 2;
        var first = try spacesLine(self.ar, base_indent, Style{});
        if (item.ordered) {
            const marker = try std.fmt.allocPrint(self.ar, "{d}.", .{item.number});
            try first.push(self.ar, marker, Style{ .fg = .{ .role = .dim } });
            try first.push(self.ar, " ", Style{});
        } else {
            try first.push(self.ar, "- ", Style{ .fg = .{ .role = .dim } });
        }
        const prefix_w = first.width();
        const rest_w = @max(base_indent + 2, prefix_w);
        const rest = try spacesLine(self.ar, rest_w, Style{});
        try self.appendWrapped(spans, &first, &rest);
    }

    fn tableRow(self: *Renderer, cells: []const RenderLine, widths: []const usize, header: bool) !void {
        var row = RenderLine{};
        const faint = Style{ .fg = .{ .role = .faint } };
        for (widths, 0..) |w, i| {
            if (i > 0) try row.push(self.ar, " │ ", faint);
            var cell_line = RenderLine{};
            if (i < cells.len) cell_line = try fitLine(self.ar, &cells[i], w);
            const before = row.width();
            for (cell_line.spans.items) |span| {
                var st = span.style;
                if (header) st.bold = true;
                try row.push(self.ar, span.text, st);
            }
            const added = row.width() - before;
            if (added < w) {
                const pad = try self.ar.alloc(u8, w - added);
                @memset(pad, ' ');
                try row.push(self.ar, pad, Style{});
            }
        }
        trimEndLine(&row);
        try self.out.append(self.ar, row);
    }

    fn table(self: *Renderer, lines: []const []const u8, idx: *usize) !void {
        const start = idx.*;
        var rows: std.ArrayList([]RenderLine) = .empty;
        var j = start;
        while (j < lines.len) {
            const t = std.mem.trim(u8, lines[j], " \t");
            if (t.len == 0) break;
            if (std.mem.indexOfScalar(u8, lines[j], '|') == null) break;
            const raw_cells = try splitTableRow(self.ar, lines[j]);
            if (j == start + 1 and isTableSeparator(raw_cells)) {
                j += 1;
                continue;
            }
            var rendered = try self.ar.alloc(RenderLine, raw_cells.len);
            for (raw_cells, 0..) |cell, ci| rendered[ci] = try inlineLine(self.ar, cell, Style{});
            try rows.append(self.ar, rendered);
            j += 1;
        }
        idx.* = j;
        if (rows.items.len == 0) return;
        var cols: usize = 0;
        for (rows.items) |r| cols = @max(cols, r.len);
        const widths = try self.ar.alloc(usize, cols);
        for (0..cols) |c| {
            var maxw: usize = 0;
            for (rows.items) |r| {
                if (c < r.len) maxw = @max(maxw, r[c].width());
            }
            widths[c] = maxw;
        }
        const total = struct {
            fn f(ws: []const usize) usize {
                var sum: usize = 0;
                for (ws) |w| sum += w;
                if (ws.len > 0) sum += 3 * (ws.len - 1);
                return sum;
            }
        }.f;
        while (total(widths) > self.cells) {
            var pick: ?usize = null;
            var maxw: usize = 6;
            for (widths, 0..) |w, c| {
                if (w > maxw) {
                    maxw = w;
                    pick = c;
                }
            }
            if (pick == null) break;
            widths[pick.?] -= 1;
        }
        const head_rows: usize = 1;
        for (rows.items, 0..) |row_cells, ri| {
            try self.tableRow(row_cells, widths, ri < head_rows);
            if (ri + 1 == head_rows) {
                var sep: std.ArrayList(u8) = .empty;
                for (widths, 0..) |w, c| {
                    if (c > 0) try sep.appendSlice(self.ar, "─┼─");
                    for (0..w) |_| try sep.appendSlice(self.ar, "─");
                }
                var line = RenderLine{};
                try line.push(self.ar, sep.items, Style{ .fg = .{ .role = .faint } });
                try self.out.append(self.ar, line);
            }
        }
        try self.blank();
    }
};

fn renderMarkdownInternal(ar: Allocator, clean: []const u8, cells: usize, theme: Theme) ![]RenderLine {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, clean, '\n');
    while (it.next()) |line| try list.append(ar, line);
    const lines = list.items;
    var r = Renderer{ .ar = ar, .cells = @max(cells, 1), .theme = theme };
    var i: usize = 0;
    while (i < lines.len) {
        const line = lines[i];
        const t = std.mem.trim(u8, line, " \t");
        if (t.len == 0) {
            i += 1;
            continue;
        }
        if (fenceInfo(line)) |fi| {
            i += 1;
            var body: std.ArrayList([]const u8) = .empty;
            while (i < lines.len) {
                if (isFenceClose(lines[i], fi.ch)) {
                    i += 1;
                    break;
                }
                try body.append(ar, lines[i]);
                i += 1;
            }
            try r.codeBlock(fi.info, body.items);
            continue;
        }
        if (headingInfo(line)) |hi| {
            try r.heading(hi);
            i += 1;
            continue;
        }
        if (isRuleLine(t)) {
            try r.rule();
            i += 1;
            continue;
        }
        if (t[0] == '>') {
            while (i < lines.len) {
                const qt = std.mem.trimStart(u8, lines[i], " \t");
                if (qt.len == 0 or qt[0] != '>') break;
                var rest = qt;
                var depth: usize = 0;
                while (rest.len > 0 and rest[0] == '>') {
                    depth += 1;
                    rest = rest[1..];
                    if (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
                }
                try r.quoteLine(depth, std.mem.trimEnd(u8, rest, " \t"));
                i += 1;
            }
            try r.blank();
            continue;
        }
        if (parseListItem(line) != null) {
            while (i < lines.len) {
                const item = parseListItem(lines[i]) orelse break;
                i += 1;
                var spans: std.ArrayList(RenderSpan) = .empty;
                try appendInlineSpans(ar, &spans, item.content, Style{}, 0);
                while (i < lines.len) {
                    const nxt = lines[i];
                    if (std.mem.trim(u8, nxt, " \t").len == 0) break;
                    if (parseListItem(nxt) != null) break;
                    const lead = leadingSpaces(nxt);
                    if (lead <= item.depth * 2) break;
                    if (fenceInfo(nxt) != null or headingInfo(nxt) != null or isRuleLine(nxt)) break;
                    try spans.append(ar, .{ .text = " ", .style = .{} });
                    try appendInlineSpans(ar, &spans, std.mem.trim(u8, nxt, " \t"), Style{}, 0);
                    i += 1;
                }
                try r.listItem(item, spans.items);
            }
            try r.blank();
            continue;
        }
        if (isTableStart(ar, lines, i)) {
            try r.table(lines, &i);
            continue;
        }
        var j = i + 1;
        while (j < lines.len) {
            const nj = lines[j];
            const nt = std.mem.trim(u8, nj, " \t");
            if (nt.len == 0) break;
            if (fenceInfo(nj) != null or headingInfo(nj) != null or isRuleLine(nt) or nt[0] == '>' or parseListItem(nj) != null or isTableStart(ar, lines, j)) break;
            j += 1;
        }
        const empty_first = RenderLine{};
        const empty_rest = RenderLine{};
        try r.paragraph(lines[i..j], Style{}, &empty_first, &empty_rest);
        i = j;
    }
    while (r.out.items.len > 0 and r.out.items[r.out.items.len - 1].width() == 0) _ = r.out.pop();
    return r.out.toOwnedSlice(ar);
}

fn renderLineAnsi(a: Allocator, line: *const RenderLine, theme: Theme) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var active = false;
    var current = Style{};
    for (line.spans.items, 0..) |span, idx| {
        if (idx == 0 or !styleEql(current, span.style)) {
            if (active) {
                try out.appendSlice(a, "\x1b[0m");
                active = false;
            }
            active = try appendSgr(a, &out, span.style, theme);
            current = span.style;
        }
        try out.appendSlice(a, span.text);
    }
    if (active) try out.appendSlice(a, "\x1b[0m");
    return out.toOwnedSlice(a);
}

fn renderLinesToAnsi(a: Allocator, lines: []const RenderLine, theme: Theme) ![][]u8 {
    var result: std.ArrayList([]u8) = .empty;
    errdefer {
        for (result.items) |l| a.free(l);
        result.deinit(a);
    }
    for (lines) |*line| {
        try result.append(a, try renderLineAnsi(a, line, theme));
    }
    return result.toOwnedSlice(a);
}

pub fn freeAnsiLines(a: Allocator, lines: [][]u8) void {
    for (lines) |l| a.free(l);
    a.free(lines);
}

/// Renders a Markdown reply as styled terminal lines (without a trailing newline in each line).
/// `cells` is the content width; callers add their own message prefix.
pub fn renderMarkdownLines(a: Allocator, source: []const u8, cells: usize, theme: Theme, max_bytes: usize) ![][]u8 {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const cap: usize = if (max_bytes == 0) 1_048_576 else @min(source.len, @max(max_bytes * 16, 65_536));
    const clean = try sanitize(ar, source[0..@min(source.len, cap)], cap);
    const rendered = try renderMarkdownInternal(ar, clean, cells, theme);
    return renderLinesToAnsi(a, rendered, theme);
}

fn clipAnsiLine(a: Allocator, bytes: []const u8, max_bytes: usize) ![]u8 {
    if (bytes.len <= max_bytes) return a.dupe(u8, bytes);
    if (max_bytes == 0) return a.dupe(u8, "");
    const reserve: usize = if (max_bytes > 6) 5 else 0;
    const budget = max_bytes - reserve;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < bytes.len and out.items.len < budget) {
        if (bytes[i] == 0x1b) {
            const end = skipEscape(bytes, i);
            if (end > i and out.items.len + (end - i) <= budget) {
                try out.appendSlice(a, bytes[i..end]);
                i = end;
                continue;
            }
            break;
        }
        const blen = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        const n = @min(blen, bytes.len - i);
        if (out.items.len + n > budget) break;
        try out.appendSlice(a, bytes[i .. i + n]);
        i += n;
    }
    if (reserve != 0) try out.appendSlice(a, "\x1b[0m\n");
    return out.toOwnedSlice(a);
}

/// Renders a bounded safe Markdown subset to ANSI text (trailing newline when non-empty).
pub fn renderMarkdown(a: Allocator, source: []const u8, max_bytes: usize) ![]u8 {
    const lines = try renderMarkdownLines(a, source, 80, .{}, max_bytes);
    defer freeAnsiLines(a, lines);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for (lines) |line| {
        try out.appendSlice(a, line);
        try out.append(a, '\n');
    }
    if (out.items.len <= max_bytes) return a.dupe(u8, out.items);
    return clipAnsiLine(a, out.items, max_bytes);
}

const IRREGULAR_ING = [_]struct { []const u8, []const u8 }{
    .{ "being", "was" },                .{ "building", "built" },   .{ "choosing", "chose" },
    .{ "doing", "did" },                .{ "finding", "found" },    .{ "getting", "got" },
    .{ "giving", "gave" },              .{ "going", "went" },       .{ "having", "had" },
    .{ "keeping", "kept" },             .{ "making", "made" },      .{ "putting", "put" },
    .{ "reading", "read" },             .{ "running", "ran" },      .{ "seeing", "saw" },
    .{ "setting", "set" },              .{ "taking", "took" },      .{ "thinking", "thought" },
    .{ "understanding", "understood" }, .{ "writing", "wrote" },    .{ "splitting", "split" },
    .{ "cutting", "cut" },              .{ "bringing", "brought" },
};
const NOT_VERBS = [_][]const u8{ "anything", "nothing", "something", "everything", "thing", "things", "string", "morning", "evening", "pricing", "billing" };

fn isVowel(c: u8) bool {
    return c == 'a' or c == 'e' or c == 'i' or c == 'o' or c == 'u';
}

/// Turns "Clarifying the task" into "Clarified the task" once the step is over.
pub fn pastTense(a: Allocator, title: []const u8) ![]u8 {
    var end: usize = 0;
    while (end < title.len and title[end] != ' ') end += 1;
    const word = title[0..end];
    const rest = title[end..];
    if (word.len < 5 or !std.mem.endsWith(u8, word, "ing") or word.len > 64) return a.dupe(u8, title);
    for (word) |c| if (!std.ascii.isAlphabetic(c)) return a.dupe(u8, title);
    var low_buf: [64]u8 = undefined;
    for (word, 0..) |c, i| low_buf[i] = std.ascii.toLower(c);
    const low = low_buf[0..word.len];
    for (NOT_VERBS) |nv| if (std.mem.eql(u8, low, nv)) return a.dupe(u8, title);
    var done_buf: [128]u8 = undefined;
    var done_len: usize = 0;
    var found_irregular = false;
    for (IRREGULAR_ING) |pair| {
        if (std.mem.eql(u8, low, pair[0])) {
            @memcpy(done_buf[0..pair[1].len], pair[1]);
            done_len = pair[1].len;
            found_irregular = true;
            break;
        }
    }
    if (!found_irregular) {
        const stem = low[0 .. low.len - 3];
        if (stem.len >= 2 and stem[stem.len - 1] == 'y' and !isVowel(stem[stem.len - 2])) {
            @memcpy(done_buf[0 .. stem.len - 1], stem[0 .. stem.len - 1]);
            @memcpy(done_buf[stem.len - 1 .. stem.len + 2], "ied");
            done_len = stem.len + 2;
        } else if (stem.len > 0 and stem[stem.len - 1] == 'e') {
            @memcpy(done_buf[0..stem.len], stem);
            done_buf[stem.len] = 'd';
            done_len = stem.len + 1;
        } else {
            @memcpy(done_buf[0..stem.len], stem);
            @memcpy(done_buf[stem.len .. stem.len + 2], "ed");
            done_len = stem.len + 2;
        }
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    if (word[0] >= 'A' and word[0] <= 'Z' and done_len > 0) {
        try out.append(a, std.ascii.toUpper(done_buf[0]));
        try out.appendSlice(a, done_buf[1..done_len]);
    } else {
        try out.appendSlice(a, done_buf[0..done_len]);
    }
    try out.appendSlice(a, rest);
    return out.toOwnedSlice(a);
}

/// Renders the collapsible reasoning block. Collapsed: one dim italic line `◇ Thinking
/// (ctrl+o to expand)`. Expanded: the header plus the reasoning body in dim text, indented to
/// column 2 with no connector. Widths use display cells and reserve the grid's right margin.
pub fn renderThinkingLines(a: Allocator, title_in: []const u8, body_in: []const u8, show_body: bool, finished: bool, hint: []const u8, cols: usize, theme: Theme, max_bytes: usize) ![][]u8 {
    _ = title_in;
    _ = finished;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const cap: usize = if (max_bytes == 0) 262_144 else @min(@max(max_bytes, 4096), 262_144);
    const hint_clean = try sanitize(ar, hint[0..@min(hint.len, 256)], 256);
    const total_cells = @max(cols, 20) -| RIGHT_MARGIN_CELLS;
    const header_style = Style{ .fg = .{ .role = .dim }, .italic = true };
    const body_style = Style{ .fg = .{ .role = .dim } };
    var rendered: std.ArrayList(RenderLine) = .empty;

    var first = RenderLine{};
    try first.push(ar, try std.fmt.allocPrint(ar, "{s} ", .{glyph("◇", theme)}), header_style);
    const rest = try spacesLine(ar, GUTTER_CELLS, Style{});
    var spans: std.ArrayList(RenderSpan) = .empty;
    try spans.append(ar, .{ .text = "Thinking", .style = header_style });
    const hint_trim = std.mem.trim(u8, hint_clean, " \t\r\n");
    const hint_show: []const u8 = if (hint_trim.len > 0) hint_trim else if (!show_body) "ctrl+o to expand" else "";
    if (hint_show.len > 0) {
        const suffix = try std.fmt.allocPrint(ar, " ({s})", .{hint_show});
        try spans.append(ar, .{ .text = suffix, .style = header_style });
    }
    const wrapped = try wrapSpans(ar, spans.items, total_cells, &first, &rest);
    for (wrapped) |line| try rendered.append(ar, line);

    if (show_body) {
        const body_clean = try sanitize(ar, body_in[0..@min(body_in.len, cap)], cap);
        var it = std.mem.splitScalar(u8, body_clean, '\n');
        while (it.next()) |line_in| {
            if (std.mem.trim(u8, line_in, " \t\r").len == 0) continue;
            const prefix = try spacesLine(ar, GUTTER_CELLS, Style{});
            const bspans = [_]RenderSpan{.{ .text = line_in, .style = body_style }};
            const body_lines = try wrapSpans(ar, &bspans, total_cells, &prefix, &prefix);
            for (body_lines) |line| try rendered.append(ar, line);
        }
    }
    return renderLinesToAnsi(a, rendered.items, theme);
}

/// Clips already-rendered ANSI lines to at most `max_rows`, keeping the first rows and adding a
/// faint continuation marker when content is dropped. The result lives in `a` (callers normally
/// pass an arena allocator).
pub fn clipLinesWithOverflow(a: Allocator, lines: []const []const u8, max_rows: usize, theme: Theme) ![]const []const u8 {
    if (max_rows == 0 or lines.len == 0) return &.{};
    if (lines.len <= max_rows) return lines;
    const keep = if (max_rows > 1) max_rows - 1 else 0;
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    for (lines[0..keep]) |line| try out.append(a, line);
    var marker: std.ArrayList(u8) = .empty;
    defer marker.deinit(a);
    try appendStyled(a, &marker, GUTTER_INDENT, .{ .fg = .{ .role = .faint } }, theme);
    const suffix = try std.fmt.allocPrint(a, "… (+{d} lines)", .{lines.len - keep});
    defer a.free(suffix);
    try appendStyled(a, &marker, suffix, .{ .fg = .{ .role = .dim } }, theme);
    try out.append(a, try marker.toOwnedSlice(a));
    return out.toOwnedSlice(a);
}

/// Folds tool output into one sanitized bounded line: first non-empty text line, an ellipsis when
/// Folds tool output into one sanitized bounded line: first non-empty text line, an ellipsis when
/// truncated, and the number of remaining lines for multi-line output.
pub fn foldToolPreview(a: Allocator, result: []const u8, max_cells_in: usize) ![]u8 {
    const max_cells = @max(8, @min(max_cells_in, MAX_TOOL_PREVIEW_COLS));
    const scan_len = @min(result.len, MAX_PREVIEW_SCAN);
    const clean = try sanitize(a, result[0..scan_len], MAX_PREVIEW_SCAN);
    defer a.free(clean);
    const trimmed = std.mem.trim(u8, clean, " \t\r\n");
    if (trimmed.len == 0) return a.dupe(u8, "(no output)");
    var lines: usize = 1;
    for (trimmed) |c| if (c == '\n') {
        lines += 1;
    };
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    var first: []const u8 = "";
    while (it.next()) |ln| {
        const row = std.mem.trim(u8, ln, " \t\r");
        if (row.len != 0) {
            first = row;
            break;
        }
    }
    if (first.len == 0) first = trimmed;
    const clipped_bytes = result.len > scan_len;
    const suffix_len: usize = if (lines > 1 or clipped_bytes) 48 else 2;
    const text_budget = max_cells -| suffix_len;
    const preview = try truncateCells(a, first, @max(text_budget, 4), true);
    defer a.free(preview);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, preview);
    if (lines > 1) {
        const suffix = try std.fmt.allocPrint(a, " … (+{d} lines, ctrl+o to expand)", .{lines - 1});
        defer a.free(suffix);
        try out.appendSlice(a, suffix);
    } else if (clipped_bytes) {
        try out.appendSlice(a, " … (+more, ctrl+o to expand)");
    }
    const full = try out.toOwnedSlice(a);
    if (displayWidth(full) <= max_cells) return full;
    defer a.free(full);
    return truncateCells(a, full, max_cells, true);
}

/// Extracts the last `limit` non-empty lines of a running command's output for the live region:
/// CRLF normalized, bare-CR progress redraws keep only their final segment, blank lines skipped,
/// terminal escapes and control characters removed, and each line bounded.
pub fn liveTailLines(a: Allocator, text: []const u8, limit: usize) ![][]u8 {
    const line_bytes: usize = 4096;
    if (limit == 0 or text.len == 0) return a.alloc([]u8, 0);
    var spans: std.ArrayList([]const u8) = .empty;
    defer spans.deinit(a);
    var start: usize = 0;
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        if (i != text.len and text[i] != '\n') continue;
        var seg = text[start..i];
        if (seg.len > 0 and seg[seg.len - 1] == '\r') seg = seg[0 .. seg.len - 1];
        if (std.mem.lastIndexOfScalar(u8, seg, '\r')) |cr| seg = seg[cr + 1 ..];
        if (std.mem.trim(u8, seg, " \t\r").len != 0) try spans.append(a, seg);
        start = i + 1;
    }
    const keep = @min(limit, spans.items.len);
    const out = try a.alloc([]u8, keep);
    var made: usize = 0;
    errdefer {
        for (out[0..made]) |line| a.free(line);
        a.free(out);
    }
    for (spans.items[spans.items.len - keep ..]) |seg| {
        out[made] = try sanitize(a, seg, line_bytes);
        made += 1;
    }
    return out;
}

/// Keeps the trailing `max_cells` cells of `text` at UTF-8 boundaries.
fn tailCells(a: Allocator, text: []const u8, max_cells: usize) ![]u8 {
    if (max_cells == 0) return a.dupe(u8, "");
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(a);
    var i: usize = 0;
    while (i < text.len) {
        try starts.append(a, i);
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        i += @min(len, text.len - i);
    }
    var k = starts.items.len;
    var used: usize = 0;
    while (k > 0) {
        const st = starts.items[k - 1];
        const len = std.unicode.utf8ByteSequenceLength(text[st]) catch 1;
        if (st + len > text.len) break;
        const cp = std.unicode.utf8Decode(text[st .. st + len]) catch break;
        const w = cellWidth(cp);
        if (used + w > max_cells) break;
        used += w;
        k -= 1;
    }
    if (k == starts.items.len) return a.dupe(u8, "");
    return a.dupe(u8, text[starts.items[k]..]);
}

/// Fits a filesystem path into `max_cells`: the full path when it fits, otherwise an abbreviated
/// trailing suffix such as `…/Active_Projects/goHand`, keeping the basename's tail at tiny widths.
pub fn fitPath(a: Allocator, path_in: []const u8, max_cells: usize) ![]u8 {
    if (max_cells == 0) return a.dupe(u8, "");
    var path = path_in;
    while (path.len > 1 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
    if (path.len == 0) path = "/";
    if (displayWidth(path) <= max_cells) return a.dupe(u8, path);
    if (max_cells <= 2) return a.dupe(u8, "…");
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(a);
    if (path[0] != '/') try starts.append(a, 0);
    for (path, 0..) |ch, i| {
        if (ch == '/' and i + 1 < path.len and path[i + 1] != '/') try starts.append(a, i + 1);
    }
    var best: ?usize = null;
    var k = starts.items.len;
    while (k > 0) {
        k -= 1;
        const suffix = path[starts.items[k]..];
        if (2 + displayWidth(suffix) <= max_cells) {
            best = starts.items[k];
        } else break;
    }
    if (best) |st| return std.fmt.allocPrint(a, "…/{s}", .{path[st..]});
    const base = if (starts.items.len > 0) path[starts.items[starts.items.len - 1]..] else path;
    const tail = try tailCells(a, base, max_cells - 2);
    defer a.free(tail);
    return std.fmt.allocPrint(a, "…/{s}", .{tail});
}

/// Appends `text` wrapped in the SGR style for `style` (with a reset when themed).
pub fn appendStyled(a: Allocator, out: *std.ArrayList(u8), text: []const u8, style: Style, theme: Theme) !void {
    if (text.len == 0) return;
    if (isPlainStyle(style)) {
        try out.appendSlice(a, text);
        return;
    }
    const active = try appendSgr(a, out, style, theme);
    try out.appendSlice(a, text);
    if (active) try out.appendSlice(a, "\x1b[0m");
}

/// Width of a stream block's left gutter: the bullet/glyph sits at column 0 and text starts
/// at column 2.
pub const GUTTER_CELLS: usize = 2;
/// Indent for every wrapped/continuation line of a block (column 2).
pub const GUTTER_INDENT: []const u8 = "  ";
/// Leftmost column of a result connector glyph.
pub const RESULT_INDENT_CELLS: usize = 2;
/// Leftmost column of result text (two-space indent + connector + two spaces).
pub const RESULT_TEXT_COL: usize = 5;
/// Keep the rightmost terminal cell free so wrapped text never touches the edge.
pub const RIGHT_MARGIN_CELLS: usize = 1;

pub fn resultPrefixCells(theme: Theme) usize {
    return RESULT_INDENT_CELLS + displayWidth(glyph("⎿", theme)) + 2;
}

/// Transcript block kinds, each with its own column-0 glyph. User/assistant text stays in the
/// normal foreground; reasoning and notices are dim.
pub const TranscriptKind = enum { user, assistant, tool, thinking, notice };

/// Foreground style for a transcript block marker (color is the only status cue; NO_COLOR
/// relies on glyphs instead).
pub fn transcriptStyle(kind: TranscriptKind) Style {
    return switch (kind) {
        .user, .assistant => .{},
        .tool => .{ .fg = .{ .role = .warn } },
        .thinking, .notice => .{ .fg = .{ .role = .dim } },
    };
}

/// Appends the 2-cell stream prefix for a block's first line: glyph at column 0, space at
/// column 1, so all block text starts at column 2. No colored left rail is drawn.
pub fn appendGutter(a: Allocator, out: *std.ArrayList(u8), kind: TranscriptKind, theme: Theme) !void {
    const style = transcriptStyle(kind);
    const mark: []const u8 = switch (kind) {
        .user => ">",
        .assistant => glyph("●", theme),
        .tool => "$",
        .thinking => glyph("◇", theme),
        .notice => "·",
    };
    try appendStyled(a, out, mark, style, theme);
    try out.appendSlice(a, " ");
}

/// Plain-text word wrap using display cells (same breaks as reference width::wrap).
pub fn wrapPlain(a: Allocator, text: []const u8, cells_in: usize) ![][]u8 {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const spans = [_]RenderSpan{.{ .text = text, .style = .{} }};
    var first = RenderLine{};
    var rest = RenderLine{};
    const lines = try wrapSpans(ar, &spans, cells_in, &first, &rest);
    return renderLinesToPlain(a, lines);
}

fn renderLinesToPlain(a: Allocator, lines: []const RenderLine) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |l| a.free(l);
        out.deinit(a);
    }
    for (lines) |line| {
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(a);
        for (line.spans.items) |sp| try bytes.appendSlice(a, sp.text);
        try out.append(a, try bytes.toOwnedSlice(a));
    }
    return out.toOwnedSlice(a);
}

/// Word-wraps `text` to `cells_in` total cells (including the first/rest indents) and returns
/// lines with a hanging indent. This reuses `wrapSpans`; continuation lines start at
/// `rest_indent` cells and every line stays within `cells_in` display cells.
pub fn wrapHanging(a: Allocator, text: []const u8, cells_in: usize, first_indent: usize, rest_indent: usize) ![][]u8 {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const first = try spacesLine(ar, first_indent, Style{});
    const rest = try spacesLine(ar, rest_indent, Style{});
    const spans = [_]RenderSpan{.{ .text = text, .style = .{} }};
    const lines = try wrapSpans(ar, &spans, cells_in, &first, &rest);
    return renderLinesToPlain(a, lines);
}

pub fn freeLines(a: Allocator, lines: [][]u8) void {
    for (lines) |l| a.free(l);
    a.free(lines);
}

fn blankTextLine(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t\r\n").len == 0;
}

/// Joins rendered blocks with exactly one blank line between them. Leading/trailing blank
/// lines are dropped and internal runs of blanks collapse to one, so the result never starts
/// or ends with a blank line and never contains two blank lines in a row.
pub fn joinBlocks(a: Allocator, blocks: []const []const []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |l| a.free(l);
        out.deinit(a);
    }
    var emitted = false;
    for (blocks) |block| {
        var first: usize = 0;
        while (first < block.len and blankTextLine(block[first])) : (first += 1) {}
        if (first == block.len) continue;
        var last = block.len;
        while (last > first and blankTextLine(block[last - 1])) : (last -= 1) {}
        if (emitted) try out.append(a, try a.dupe(u8, ""));
        var prev_blank = false;
        for (block[first..last]) |line| {
            const blank = blankTextLine(line);
            if (blank and prev_blank) continue;
            try out.append(a, try a.dupe(u8, line));
            prev_blank = blank;
        }
        emitted = true;
    }
    return out.toOwnedSlice(a);
}

fn normalizeUserPrompt(a: Allocator, prompt: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, prompt, "›")) {
        const rest = std.mem.trimStart(u8, prompt["›".len..], " ");
        return std.fmt.allocPrint(a, "> {s}", .{rest});
    }
    if (std.mem.startsWith(u8, prompt, ">")) return a.dupe(u8, prompt);
    return a.dupe(u8, "> ");
}

/// Renders a user message block (`> text`) wrapped with a two-column hanging indent. All
/// output is plain foreground text; no colored rail is emitted.
pub fn renderUserBlockLines(a: Allocator, prompt_in: []const u8, text: []const u8, cols: usize, max_bytes: usize) ![][]u8 {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const cap: usize = if (max_bytes == 0) 1_048_576 else @max(max_bytes, 1);
    const clean = try sanitize(ar, text[0..@min(text.len, cap)], cap);
    const trimmed = std.mem.trimEnd(u8, clean, "\r\n");
    const prefix = try normalizeUserPrompt(ar, prompt_in);
    const total_cells = @max(cols, 20) -| RIGHT_MARGIN_CELLS;
    var rendered: std.ArrayList(RenderLine) = .empty;
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    var line_idx: usize = 0;
    while (it.next()) |raw_line| : (line_idx += 1) {
        var first = RenderLine{};
        if (line_idx == 0) try first.push(ar, prefix, Style{}) else try first.push(ar, GUTTER_INDENT, Style{});
        const rest = try spacesLine(ar, GUTTER_CELLS, Style{});
        if (std.mem.trim(u8, raw_line, " \t\r").len == 0) {
            try rendered.append(ar, first);
            continue;
        }
        const spans = [_]RenderSpan{.{ .text = raw_line, .style = Style{} }};
        const wrapped = try wrapSpans(ar, &spans, total_cells, &first, &rest);
        for (wrapped) |line| try rendered.append(ar, line);
    }
    return renderLinesToPlain(a, rendered.items);
}

/// Renders a complete assistant Markdown block: first line prefixed with `● `, all wrapped
/// continuations indented to column 2, default foreground styles preserved from Markdown.
pub fn renderAssistantBlockLines(a: Allocator, source: []const u8, cols: usize, theme: Theme, max_bytes: usize) ![][]u8 {
    const total_cells = @max(cols, 20) -| RIGHT_MARGIN_CELLS;
    const content_cells = @max(total_cells -| GUTTER_CELLS, 1);
    const md_lines = try renderMarkdownLines(a, source, content_cells, theme, max_bytes);
    defer freeAnsiLines(a, md_lines);
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |l| a.free(l);
        out.deinit(a);
    }
    const bullet = try std.fmt.allocPrint(a, "{s} ", .{glyph("●", theme)});
    defer a.free(bullet);
    var first = true;
    for (md_lines) |ansi| {
        if (blankTextLine(ansi)) {
            try out.append(a, try a.dupe(u8, ""));
            continue;
        }
        const prefix = if (first) bullet else GUTTER_INDENT;
        first = false;
        try out.append(a, try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, ansi }));
    }
    return out.toOwnedSlice(a);
}

/// Renders a muted system notice with the column-0 `·` glyph and column-2 text.
pub fn renderNoticeLine(a: Allocator, text: []const u8, theme: Theme) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try appendStyled(a, &out, "·", .{ .fg = .{ .role = .dim } }, theme);
    try out.appendSlice(a, " ");
    try appendStyled(a, &out, text, .{ .fg = .{ .role = .dim } }, theme);
    return out.toOwnedSlice(a);
}

/// Renders a wrapped transcript marker block: the first line starts with `mark + " "` in
/// `mark_style` and continuation lines indent two cells; the text wraps with `text_style`.
pub fn renderMarkedLines(a: Allocator, mark_in: []const u8, text_in: []const u8, mark_style: Style, text_style: Style, cols: usize, theme: Theme, max_bytes: usize) ![][]u8 {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const cap: usize = if (max_bytes == 0) 1_048_576 else @max(max_bytes, 1);
    const clean = try sanitize(ar, text_in[0..@min(text_in.len, cap)], cap);
    const total_cells = @max(cols, 20) -| RIGHT_MARGIN_CELLS;
    const mark = glyph(mark_in, theme);
    var rendered: std.ArrayList(RenderLine) = .empty;
    var it = std.mem.splitScalar(u8, clean, '\n');
    var first_logical = true;
    while (it.next()) |raw_line| {
        var first = RenderLine{};
        if (first_logical) {
            try first.push(ar, mark, mark_style);
            try first.push(ar, " ", Style{});
        } else {
            try first.push(ar, GUTTER_INDENT, Style{});
        }
        first_logical = false;
        const rest = try spacesLine(ar, GUTTER_CELLS, Style{});
        if (std.mem.trim(u8, raw_line, " \t\r").len == 0) {
            try rendered.append(ar, first);
            continue;
        }
        const spans = [_]RenderSpan{.{ .text = raw_line, .style = text_style }};
        const wrapped = try wrapSpans(ar, &spans, total_cells, &first, &rest);
        for (wrapped) |line| try rendered.append(ar, line);
    }
    return renderLinesToAnsi(a, rendered.items, theme);
}

/// Renders a wrapped notice block (`· text`, column-2 continuations) in a chosen style.
pub fn renderNoticeLines(a: Allocator, text: []const u8, style: Style, cols: usize, theme: Theme, max_bytes: usize) ![][]u8 {
    return renderMarkedLines(a, "·", text, style, style, cols, theme, max_bytes);
}

/// Renders a turn-end closure (`✓ Worked for 3s`, `■ Interrupted · …`, `✗ …`) with a colored
/// mark and wrapped text.
pub fn renderTurnStatusLines(a: Allocator, mark: []const u8, text: []const u8, mark_style: Style, text_style: Style, cols: usize, theme: Theme, max_bytes: usize) ![][]u8 {
    return renderMarkedLines(a, mark, text, mark_style, text_style, cols, theme, max_bytes);
}

/// Status color for a bash/tool call. NO_COLOR terminals turn off the color in `appendSgr`
/// and rely on the status glyph instead.
pub const ToolStatus = enum { running, ok, failed };

pub fn toolStatusStyle(status: ToolStatus) Style {
    return switch (status) {
        .running => .{ .fg = .{ .role = .warn } },
        .ok => .{ .fg = .{ .role = .ok } },
        .failed => .{ .fg = .{ .role = .err } },
    };
}

/// Colored terminals use the `$` bash prefix; NO_COLOR terminals swap in the status glyph
/// (`●` running, `✓` success, `✗` failure) because color is unavailable.
fn toolPrefixGlyph(status: ToolStatus, theme: Theme) []const u8 {
    if (theme.mode != .none) return "$";
    return switch (status) {
        .running => glyph("●", theme),
        .ok => glyph("✓", theme),
        .failed => glyph("✗", theme),
    };
}

pub const BashResultParts = struct { body: []const u8 = "", status: ToolStatus = .ok, exit_code: ?i32 = null };

/// Splits the harness status lines (`[exit N, ...]`, `[killed ...]`, `[cleanup: ...]`) off a
/// bash tool result so previews count only real command output. Non-bash results pass through
/// unchanged.
pub fn parseBashResult(result: []const u8) BashResultParts {
    var text = std.mem.trimEnd(u8, result, "\r\n");
    var status: ToolStatus = .ok;
    var exit_code: ?i32 = null;
    while (true) {
        const nl = std.mem.lastIndexOfScalar(u8, text, '\n');
        const tail_raw = if (nl) |i| text[i + 1 ..] else text;
        const tail = std.mem.trim(u8, tail_raw, " \t\r");
        if (tail.len < 3 or tail[0] != '[' or tail[tail.len - 1] != ']') break;
        if (std.mem.startsWith(u8, tail, "[exit ")) {
            const inner = std.mem.trim(u8, tail["[exit ".len .. tail.len - 1], " \t");
            const end = std.mem.indexOfAny(u8, inner, ",]") orelse inner.len;
            const num = std.mem.trim(u8, inner[0..end], " \t");
            if (std.fmt.parseInt(i32, num, 10)) |code| {
                exit_code = code;
                status = if (code == 0) .ok else .failed;
                text = if (nl) |i| text[0..i] else "";
                continue;
            } else |_| {}
            break;
        } else if (std.mem.startsWith(u8, tail, "[killed")) {
            status = .failed;
            text = if (nl) |i| text[0..i] else "";
            continue;
        } else if (std.mem.startsWith(u8, tail, "[cleanup:")) {
            text = if (nl) |i| text[0..i] else "";
            continue;
        }
        break;
    }
    return .{ .body = text, .status = status, .exit_code = exit_code };
}

/// Renders a tool call header: status-colored `$` (or status glyph under NO_COLOR), a bold
/// tool name, and a dim `(arg)` truncated to one line with `…` when it would overflow.
pub fn renderToolHeader(a: Allocator, name_in: []const u8, arg_in: []const u8, status: ToolStatus, cols: usize, theme: Theme, suffix_in: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const name_clean = try oneLine(ar, name_in[0..@min(name_in.len, 256)], 256);
    const arg_clean = try oneLine(ar, arg_in[0..@min(arg_in.len, 8192)], 8192);
    const suffix_clean = try oneLine(ar, suffix_in[0..@min(suffix_in.len, 256)], 256);
    const name: []const u8 = if (name_clean.len > 0) name_clean else "tool";
    const total = @max(cols, 20) -| RIGHT_MARGIN_CELLS;
    const lead_glyph = toolPrefixGlyph(status, theme);
    const lead_w = displayWidth(lead_glyph) + 1;
    const suffix_w: usize = if (suffix_clean.len > 0) displayWidth(suffix_clean) + 2 else 0;
    const avail = total -| (lead_w + suffix_w);
    const parens_w: usize = 2;
    const status_style = toolStatusStyle(status);
    var line = RenderLine{};
    try line.push(ar, lead_glyph, status_style);
    try line.push(ar, " ", Style{});
    if (avail <= parens_w + 1) {
        const whole = try std.fmt.allocPrint(ar, "{s}({s})", .{ name, arg_clean });
        const cut = try truncateCells(ar, whole, @max(avail, 1), true);
        try line.push(ar, cut, .{ .bold = true, .fg = status_style.fg });
    } else {
        const name_w = displayWidth(name);
        var name_fit: []const u8 = name;
        if (name_w + parens_w + 1 > avail) {
            name_fit = try truncateCells(ar, name, @max(avail -| (parens_w + 1), 1), true);
        }
        const room_for_arg = @max(avail -| displayWidth(name_fit) -| parens_w, 0);
        const arg_fit: []const u8 = if (room_for_arg > 0) try truncateCells(ar, arg_clean, room_for_arg, true) else "";
        try line.push(ar, name_fit, .{ .bold = true, .fg = status_style.fg });
        if (room_for_arg > 0) {
            const dim = Style{ .fg = .{ .role = .dim } };
            try line.push(ar, "(", dim);
            try line.push(ar, arg_fit, dim);
            try line.push(ar, ")", dim);
        }
    }
    if (suffix_clean.len > 0) {
        const suffix = try std.fmt.allocPrint(ar, "  {s}", .{suffix_clean});
        try line.push(ar, suffix, .{ .fg = .{ .role = .dim } });
    }
    return renderLineAnsi(a, &line, theme);
}

fn resultPrefixLine(a: Allocator, theme: Theme, style: Style) !RenderLine {
    var line = RenderLine{};
    try line.push(a, "  ", Style{});
    try line.push(a, glyph("⎿", theme), style);
    try line.push(a, "  ", Style{});
    return line;
}

fn looksLikeDiff(lines: []const []const u8) bool {
    for (lines) |line| {
        if (std.mem.startsWith(u8, line, "@@ ") or std.mem.startsWith(u8, line, "diff --git ") or std.mem.startsWith(u8, line, "+++ ")) return true;
    }
    return false;
}

/// Reference `Thread::diff_style`: bold headers, green additions, red deletions, accent hunks.
fn diffStyle(line: []const u8) Style {
    if (std.mem.startsWith(u8, line, "+++") or std.mem.startsWith(u8, line, "---") or std.mem.startsWith(u8, line, "diff ")) return .{ .bold = true };
    if (std.mem.startsWith(u8, line, "+")) return .{ .fg = .{ .role = .add } };
    if (std.mem.startsWith(u8, line, "-")) return .{ .fg = .{ .role = .del } };
    if (std.mem.startsWith(u8, line, "@@")) return .{ .fg = .{ .role = .accent } };
    return .{ .fg = .{ .role = .dim } };
}

fn toolOutputLineStyle(line: []const u8, is_diff: bool) Style {
    return if (is_diff) diffStyle(line) else .{ .fg = .{ .role = .dim } };
}

/// Renders a tool result block with the tree connector on the first line (`  ⎿  text`) and
/// continuation lines aligned at `RESULT_TEXT_COL` (five spaces). `all_lines = false` shows
/// only the first non-empty output line plus `… (+N lines, ctrl+o to expand)`; `true` expands
/// every line for Ctrl-O. Failures prepend `exit N` in red; git-style diffs color headers,
/// hunks, additions and deletions like the reference.
pub fn renderToolResultLines(a: Allocator, body_in: []const u8, status: ToolStatus, exit_code: ?i32, cols: usize, theme: Theme, max_bytes: usize, all_lines: bool) ![][]u8 {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const cap: usize = if (max_bytes == 0) 1_048_576 else @min(@max(max_bytes, 4096), 262_144);
    const clean = try sanitize(ar, body_in[0..@min(body_in.len, cap)], cap);
    var source_lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, clean, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        try source_lines.append(ar, line);
    }
    const is_diff = looksLikeDiff(source_lines.items);
    const total = @max(cols, 20) -| RIGHT_MARGIN_CELLS;
    const dim = Style{ .fg = .{ .role = .dim } };
    const err_style = Style{ .fg = .{ .role = .err } };
    const prefix = try resultPrefixLine(ar, theme, .{ .fg = .{ .role = .faint } });
    const continuation = try spacesLine(ar, resultPrefixCells(theme), Style{});
    var rendered: std.ArrayList(RenderLine) = .empty;

    const emit_exit = struct {
        fn f(ar_in: Allocator, spans: *std.ArrayList(RenderSpan), code: ?i32, st: Style) !bool {
            const c = code orelse return false;
            const text = try std.fmt.allocPrint(ar_in, "exit {d}", .{c});
            try spans.append(ar_in, .{ .text = text, .style = st });
            return true;
        }
    }.f;

    if (all_lines) {
        if (source_lines.items.len == 0) {
            var spans: std.ArrayList(RenderSpan) = .empty;
            const has_exit = if (status == .failed) try emit_exit(ar, &spans, exit_code, err_style) else false;
            if (has_exit) {
                try spans.append(ar, .{ .text = " (no output)", .style = dim });
            } else {
                try spans.append(ar, .{ .text = "(no output)", .style = dim });
            }
            const wrapped = try wrapSpans(ar, spans.items, total, &prefix, &continuation);
            for (wrapped) |line| try rendered.append(ar, line);
        } else {
            for (source_lines.items, 0..) |text, idx| {
                var spans: std.ArrayList(RenderSpan) = .empty;
                if (idx == 0 and status == .failed) {
                    if (try emit_exit(ar, &spans, exit_code, err_style)) try spans.append(ar, .{ .text = " ", .style = dim });
                }
                try spans.append(ar, .{ .text = text, .style = toolOutputLineStyle(text, is_diff) });
                const first_prefix: *const RenderLine = if (idx == 0) &prefix else &continuation;
                const wrapped = try wrapSpans(ar, spans.items, total, first_prefix, &continuation);
                for (wrapped) |line| try rendered.append(ar, line);
            }
        }
    } else {
        var spans: std.ArrayList(RenderSpan) = .empty;
        if (source_lines.items.len == 0) {
            const has_exit = if (status == .failed) try emit_exit(ar, &spans, exit_code, err_style) else false;
            if (!has_exit) try spans.append(ar, .{ .text = "(no output)", .style = dim });
        } else {
            if (status == .failed) {
                if (try emit_exit(ar, &spans, exit_code, err_style)) try spans.append(ar, .{ .text = " ", .style = dim });
            }
            try spans.append(ar, .{ .text = source_lines.items[0], .style = toolOutputLineStyle(source_lines.items[0], is_diff) });
            if (source_lines.items.len > 1) {
                const suffix = try std.fmt.allocPrint(ar, " … (+{d} lines, ctrl+o to expand)", .{source_lines.items.len - 1});
                try spans.append(ar, .{ .text = suffix, .style = dim });
            }
        }
        const wrapped = try wrapSpans(ar, spans.items, total, &prefix, &continuation);
        for (wrapped) |line| try rendered.append(ar, line);
    }
    return renderLinesToAnsi(a, rendered.items, theme);
}

/// Renders a complete tool block (header + folded result, no blank line between them).
pub fn renderToolBlockLines(a: Allocator, name: []const u8, arg: []const u8, body: []const u8, status: ToolStatus, exit_code: ?i32, cols: usize, theme: Theme, max_bytes: usize) ![][]u8 {
    const results = try renderToolResultLines(a, body, status, exit_code, cols, theme, max_bytes, false);
    defer a.free(results);
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |l| a.free(l);
        out.deinit(a);
    }
    const header = try renderToolHeader(a, name, arg, status, cols, theme, "");
    out.append(a, header) catch |e| {
        a.free(header);
        return e;
    };
    for (results, 0..) |line, i| {
        out.append(a, line) catch |e| {
            a.free(line);
            for (results[i + 1 ..]) |rest| a.free(rest);
            return e;
        };
    }
    return out.toOwnedSlice(a);
}

/// reference `Thread::pending`: the unfinished Markdown block as plain wrapped preview lines,
/// with `● ` on the first line and a two-column hanging indent on continuations, clipped to
/// the last `rows` rows, with a single leading blank line once something was printed.
pub fn pendingPreview(
    a: Allocator,
    block_lines: []const []const u8,
    partial: []const u8,
    partial_truncated: bool,
    in_reply: bool,
    printed: bool,
    cols: usize,
    rows: usize,
    theme: Theme,
) ![][]u8 {
    if (rows == 0) return a.alloc([]u8, 0);
    const has_partial = partial.len > 0 or partial_truncated;
    if (block_lines.len == 0 and !has_partial) return a.alloc([]u8, 0);
    const total_cells = @max(cols, 20) -| RIGHT_MARGIN_CELLS;
    const content = @max(total_cells -| GUTTER_CELLS, 1);
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const bullet = try std.fmt.allocPrint(ar, "{s} ", .{glyph("●", theme)});
    var rendered: std.ArrayList([]u8) = .empty;
    // Bound the history wrapped per frame; the preview keeps only the tail.
    const start_line = if (block_lines.len > 512) block_lines.len - 512 else 0;
    var src_i: usize = 0;
    for (block_lines[start_line..], 0..) |raw, rel| {
        const full_i = start_line + rel;
        const clean = try sanitize(ar, raw[0..@min(raw.len, MAX_LINE_BYTES)], MAX_LINE_BYTES);
        const wrapped = try wrapPlain(ar, clean, content);
        for (wrapped, 0..) |piece, k| {
            const lead: []const u8 = if (full_i == 0 and k == 0 and !in_reply) bullet else GUTTER_INDENT;
            const line = try std.fmt.allocPrint(ar, "{s}{s}", .{ lead, piece });
            if (displayWidth(line) > total_cells) {
                try rendered.append(ar, try truncateCells(ar, line, total_cells, false));
            } else {
                try rendered.append(ar, line);
            }
        }
        src_i = full_i + 1;
    }
    if (has_partial) {
        var raw_buf: std.ArrayList(u8) = .empty;
        try raw_buf.appendSlice(ar, partial);
        if (partial_truncated) try raw_buf.appendSlice(ar, " …");
        const clean = try sanitize(ar, raw_buf.items[0..@min(raw_buf.items.len, MAX_LINE_BYTES + 8)], MAX_LINE_BYTES + 8);
        const wrapped = try wrapPlain(ar, clean, content);
        for (wrapped, 0..) |piece, k| {
            const lead: []const u8 = if (src_i == 0 and k == 0 and !in_reply) bullet else GUTTER_INDENT;
            const line = try std.fmt.allocPrint(ar, "{s}{s}", .{ lead, piece });
            if (displayWidth(line) > total_cells) {
                try rendered.append(ar, try truncateCells(ar, line, total_cells, false));
            } else {
                try rendered.append(ar, line);
            }
        }
    }
    const keep = @min(rendered.items.len, rows);
    const start = rendered.items.len - keep;
    const blank = printed and keep > 0;
    const total = keep + @intFromBool(blank);
    const out = try a.alloc([]u8, total);
    var out_i: usize = 0;
    errdefer {
        for (out[0..out_i]) |l| a.free(l);
        a.free(out);
    }
    if (blank) {
        out[out_i] = try a.dupe(u8, "");
        out_i += 1;
    }
    for (rendered.items[start..]) |line| {
        out[out_i] = try a.dupe(u8, line);
        out_i += 1;
    }
    return out;
}

// ---- startup header ---------------------------------------------------------------------------------------- //

/// Metadata shown in the inline startup header above the conversation and composer.
pub const StartupHeaderInfo = struct {
    version: []const u8 = "",
    workspace: []const u8 = "",
    branch: []const u8 = "",
    dirty: ?bool = null,
    model: []const u8 = "",
    max_tokens: ?u64 = null,
};

/// Compact five-line thin line-art wordmark for `ZHAND` (24 cells wide).
const STARTUP_WORDMARK = [_][]const u8{
    "┌──┐ │  │ ┌──┐ │  │ ┌──┐",
    "   │ │  │ │  │ │╲ │ │  │",
    "┌──┘ ├──┤ ├──┤ │ ╲│ │  │",
    "│    │  │ │  │ │  │ │  │",
    "└─── │  │ └  ┘ │  │ └──┘",
};
const WORDMARK_CELLS: usize = 24;
const HEADER_SPLIT_GAP: usize = 4;
const HEADER_MIN_META_CELLS: usize = 22;

fn appendGroupedDigits(a: Allocator, out: *std.ArrayList(u8), n: u64) !void {
    var buf: [32]u8 = undefined;
    const digits = try std.fmt.bufPrint(&buf, "{d}", .{n});
    for (digits, 0..) |ch, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) try out.append(a, ',');
        try out.append(a, ch);
    }
}

fn tokenLimitText(a: Allocator, max_tokens: ?u64, max_cells: usize) ![]u8 {
    const count = max_tokens orelse return truncateCells(a, "max tokens —", max_cells, true);
    var grouped: std.ArrayList(u8) = .empty;
    defer grouped.deinit(a);
    try appendGroupedDigits(a, &grouped, count);
    const full = try std.fmt.allocPrint(a, "max {s} tokens", .{grouped.items});
    if (displayWidth(full) <= max_cells) return full;
    var compact_buf: [32]u8 = undefined;
    const compact_num = if (count >= 1_000_000_000) blk: {
        const v = @as(f64, @floatFromInt(count)) / 1_000_000_000.0;
        break :blk if (v >= 10.0) try std.fmt.bufPrint(&compact_buf, "{d:.0}B", .{v}) else try std.fmt.bufPrint(&compact_buf, "{d:.1}B", .{v});
    } else if (count >= 1_000_000) blk: {
        const v = @as(f64, @floatFromInt(count)) / 1_000_000.0;
        break :blk if (v >= 10.0) try std.fmt.bufPrint(&compact_buf, "{d:.0}M", .{v}) else try std.fmt.bufPrint(&compact_buf, "{d:.1}M", .{v});
    } else if (count >= 1_000) blk: {
        const v = @as(f64, @floatFromInt(count)) / 1_000.0;
        break :blk if (v >= 10.0) try std.fmt.bufPrint(&compact_buf, "{d:.0}k", .{v}) else try std.fmt.bufPrint(&compact_buf, "{d:.1}k", .{v});
    } else try std.fmt.bufPrint(&compact_buf, "{d}", .{count});
    const compact = try std.fmt.allocPrint(a, "max {s} tokens", .{compact_num});
    if (displayWidth(compact) <= max_cells) {
        a.free(full);
        return compact;
    }
    a.free(compact);
    defer a.free(full);
    return truncateCells(a, full, max_cells, true);
}

fn headerStyledLine(a: Allocator, text: []const u8, style: Style, theme: Theme) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try appendStyled(a, &out, text, style, theme);
    return out.toOwnedSlice(a);
}

fn pushHeaderMeta(
    arena: Allocator,
    meta: *std.ArrayList([]const u8),
    raw: []const u8,
    style: Style,
    theme: Theme,
    max_cells: usize,
) !void {
    const fitted = if (displayWidth(raw) > max_cells)
        try truncateCells(arena, raw, max_cells, true)
    else
        raw;
    try meta.append(arena, try headerStyledLine(arena, fitted, style, theme));
}

/// Renders the inline startup header as styled lines (no trailing newlines). Wide terminals get the
/// ASCII wordmark split beside a stacked metadata block; medium widths stack the wordmark above
/// the metadata; tiny widths collapse the wordmark to `zhand v…`. Paths abbreviate from the front
/// and every line stays within `width_in` cells. No outer borders or background fills are emitted.
pub fn renderStartupHeader(a: Allocator, width_in: usize, info: StartupHeaderInfo, theme: Theme) ![][]u8 {
    const width = @max(width_in, 20);
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const ar = arena_state.allocator();

    const version_clean = try oneLine(ar, info.version[0..@min(info.version.len, 256)], 256);
    const workspace_clean = try oneLine(ar, info.workspace[0..@min(info.workspace.len, 4096)], 4096);
    const branch_clean = try oneLine(ar, info.branch[0..@min(info.branch.len, 512)], 512);
    const model_clean = try oneLine(ar, info.model[0..@min(info.model.len, 512)], 512);

    const split = width >= WORDMARK_CELLS + HEADER_SPLIT_GAP + HEADER_MIN_META_CELLS;
    const compact = width < WORDMARK_CELLS;
    const meta_w = if (split) width - WORDMARK_CELLS - HEADER_SPLIT_GAP else width;
    var meta: std.ArrayList([]const u8) = .empty;
    defer meta.deinit(ar);

    const version_text = if (version_clean.len > 0)
        try std.fmt.allocPrint(ar, "v{s}", .{version_clean})
    else
        try ar.dupe(u8, "v?");
    if (!compact) try pushHeaderMeta(ar, &meta, version_text, .{ .bold = true }, theme, meta_w);

    const workspace_text = if (workspace_clean.len > 0) workspace_clean else "—";
    const workspace_fit = try fitPath(ar, workspace_text, meta_w);
    try pushHeaderMeta(ar, &meta, workspace_fit, .{}, theme, meta_w);

    if (branch_clean.len > 0) {
        if (info.dirty) |dirty| {
            const status = if (dirty) "dirty" else "clean";
            const suffix = try std.fmt.allocPrint(ar, " · {s}", .{status});
            const suffix_w = displayWidth(suffix);
            const line = if (meta_w > suffix_w + 1) blk: {
                const branch_fit = try truncateCells(ar, branch_clean, meta_w - suffix_w, true);
                break :blk try std.fmt.allocPrint(ar, "{s}{s}", .{ branch_fit, suffix });
            } else try truncateCells(ar, status, meta_w, true);
            const style = Style{ .fg = .{ .role = if (dirty) .warn else .ok } };
            try pushHeaderMeta(ar, &meta, line, style, theme, meta_w);
        } else {
            try pushHeaderMeta(ar, &meta, branch_clean, .{}, theme, meta_w);
        }
    }

    const model_text = if (model_clean.len > 0) model_clean else "no model";
    try pushHeaderMeta(ar, &meta, model_text, .{}, theme, meta_w);

    const tokens_text = try tokenLimitText(ar, info.max_tokens, meta_w);
    try pushHeaderMeta(ar, &meta, tokens_text, .{ .fg = .{ .role = .dim } }, theme, meta_w);

    const wordmark_style = Style{ .fg = .{ .role = .accent } };
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(ar);
    if (split) {
        const rows = @max(STARTUP_WORDMARK.len, meta.items.len);
        for (0..rows) |row| {
            var line: std.ArrayList(u8) = .empty;
            if (row < STARTUP_WORDMARK.len) {
                try appendStyled(ar, &line, STARTUP_WORDMARK[row], wordmark_style, theme);
                const pad = WORDMARK_CELLS + HEADER_SPLIT_GAP - displayWidth(STARTUP_WORDMARK[row]);
                try line.appendNTimes(ar, ' ', pad);
            } else {
                try line.appendNTimes(ar, ' ', WORDMARK_CELLS + HEADER_SPLIT_GAP);
            }
            if (row < meta.items.len) try line.appendSlice(ar, meta.items[row]);
            try lines.append(ar, try line.toOwnedSlice(ar));
        }
    } else if (!compact) {
        for (STARTUP_WORDMARK) |row| {
            try lines.append(ar, try headerStyledLine(ar, row, wordmark_style, theme));
        }
        try lines.appendSlice(ar, meta.items);
    } else {
        const compact_raw = if (version_clean.len > 0)
            try std.fmt.allocPrint(ar, "zhand v{s}", .{version_clean})
        else
            try ar.dupe(u8, "zhand");
        const compact_fit = try truncateCells(ar, compact_raw, width, true);
        try lines.append(ar, try headerStyledLine(ar, compact_fit, .{ .fg = .{ .role = .accent }, .bold = true }, theme));
        try lines.appendSlice(ar, meta.items);
    }

    const result = try a.alloc([]u8, lines.items.len);
    var filled: usize = 0;
    errdefer {
        for (result[0..filled]) |l| a.free(l);
        a.free(result);
    }
    for (lines.items) |l| {
        result[filled] = try a.dupe(u8, l);
        filled += 1;
    }
    return result;
}

// ---- tests -------------------------------------------------------------------------------------------------- //

const testing = std.testing;

test "cell widths distinguish CJK, combining marks and ASCII" {
    try testing.expectEqual(@as(usize, 1), cellWidth('a'));
    try testing.expectEqual(@as(usize, 2), cellWidth('汉'));
    try testing.expectEqual(@as(usize, 2), cellWidth('中'));
    try testing.expectEqual(@as(usize, 2), cellWidth(0x1f600));
    try testing.expectEqual(@as(usize, 0), cellWidth(0x0301));
    try testing.expectEqual(@as(usize, 6), displayWidth("a汉字b"));
    const clipped = try truncateCells(testing.allocator, "汉字abc", 5, true);
    defer testing.allocator.free(clipped);
    try testing.expectEqualStrings("汉字…", clipped);
}

test "thinking and status diamonds are single-width in all width calculations" {
    try testing.expectEqual(@as(usize, 1), cellWidth(0x25c6));
    try testing.expectEqual(@as(usize, 1), cellWidth(0x25c7));
    try testing.expectEqual(@as(usize, 1), cellWidth(0x25c8));
    try testing.expectEqual(@as(usize, 3), displayWidth("◆◇◈"));
    try testing.expectEqual(@as(usize, 5), displayWidth("◇ ◈ ◆"));
    try testing.expectEqual(GUTTER_CELLS, displayWidth("◇ "));
    try testing.expectEqual(GUTTER_CELLS, displayWidth("◈ "));
    try testing.expectEqual(GUTTER_CELLS, displayWidth("◆ "));
    const wrapped = try wrapPlain(testing.allocator, "◇ ◈ ◆", 5);
    defer freeLines(testing.allocator, wrapped);
    try testing.expectEqual(@as(usize, 1), wrapped.len);
    try testing.expectEqualStrings("◇ ◈ ◆", wrapped[0]);
}

test "status pulse glyph table covers Unicode, ASCII fallback and NO_COLOR" {
    const unicode_frames = [_][]const u8{ "◇", "◈", "◆", "◈" };
    const ascii_frames = [_][]const u8{ "o", "O", "@", "O" };
    const unicode_theme = Theme{ .mode = .true_color, .dark = true };
    const ascii_theme = Theme{ .mode = .none, .dark = true, .ascii_glyphs = true };
    const no_color_theme = Theme{ .mode = .none, .dark = true };
    try testing.expectEqual(unicode_frames.len, STATUS_PULSE_FRAMES.len);
    for (0..STATUS_PULSE_FRAMES.len) |i| {
        const elapsed = 0.125 + STATUS_PULSE_FRAME_S * @as(f64, @floatFromInt(i));
        try testing.expectEqual(i, statusPulseFrame(elapsed));
        try testing.expectEqualStrings(unicode_frames[i], STATUS_PULSE_FRAMES[i]);
        try testing.expectEqualStrings(unicode_frames[i], glyph(STATUS_PULSE_FRAMES[i], unicode_theme));
        try testing.expectEqualStrings(unicode_frames[i], statusGlyph(elapsed, true, unicode_theme));
        // NO_COLOR removes colour but keeps the glyph pulse.
        try testing.expectEqualStrings(unicode_frames[i], statusGlyph(elapsed, true, no_color_theme));
        // ASCII fallback maps ◇ ◈ ◆ to o O @ and still pulses.
        try testing.expectEqualStrings(ascii_frames[i], glyph(STATUS_PULSE_FRAMES[i], ascii_theme));
        try testing.expectEqualStrings(ascii_frames[i], statusGlyph(elapsed, true, ascii_theme));
    }
    // Pulse disabled: static ◇, still ASCII-fallback aware.
    try testing.expectEqualStrings("◇", statusGlyph(0.6, false, unicode_theme));
    try testing.expectEqualStrings("◇", statusGlyph(0.6, false, no_color_theme));
    try testing.expectEqualStrings("o", statusGlyph(0.6, false, ascii_theme));
    // Frame timing: 250 ms per frame and wrap after four frames.
    try testing.expectEqual(@as(usize, 0), statusPulseFrame(0));
    try testing.expectEqual(@as(usize, 0), statusPulseFrame(0.249));
    try testing.expectEqual(@as(usize, 1), statusPulseFrame(0.25));
    try testing.expectEqual(@as(usize, 2), statusPulseFrame(0.5));
    try testing.expectEqual(@as(usize, 3), statusPulseFrame(0.75));
    try testing.expectEqual(@as(usize, 0), statusPulseFrame(1.0));
    try testing.expectEqual(@as(usize, 0), statusPulseFrame(-1.0));
}

test "sanitize strips ANSI and controls from tool output" {
    const raw = "\x1b[31mred\x1b[0m \x1b]0;title\x07ok\x1b[2J\x07\tend\n";
    const clean = try sanitize(testing.allocator, raw, 1024);
    defer testing.allocator.free(clean);
    try testing.expectEqualStrings("red ok    end\n", clean);
    try testing.expect(std.mem.indexOfScalar(u8, clean, 0x1b) == null);
}

fn stripEscapes(a: Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b) {
            i = skipEscape(bytes, i);
            continue;
        }
        try out.append(a, bytes[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

fn plainJoined(a: Allocator, lines: [][]u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (lines, 0..) |line, i| {
        if (i > 0) try out.append(a, '\n');
        const plain = try stripEscapes(a, line);
        defer a.free(plain);
        try out.appendSlice(a, plain);
    }
    return out.toOwnedSlice(a);
}

test "markdown renderer applies reference styles and strips injected escapes" {
    const src = "# Title\n\n**bold** and `code` and [link](https://example.com)\n- item\n> quote\n```zig\nconst x = 1; // 中文\n```\n\x1b[31mEVIL\x1b[0m\n";
    const theme = Theme{ .mode = .true_color, .dark = true };
    const lines = try renderMarkdownLines(testing.allocator, src, 40, theme, 4096);
    defer freeAnsiLines(testing.allocator, lines);
    const joined = try plainJoined(testing.allocator, lines);
    defer testing.allocator.free(joined);
    const rendered = try renderMarkdown(testing.allocator, src, 4096);
    defer testing.allocator.free(rendered);
    try testing.expect(std.mem.indexOf(u8, rendered, "\x1b[1;4mTitle\x1b[0m") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "\x1b[1mbold\x1b[0m") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "\x1b[38;2;143;165;255mcode\x1b[0m") != null);
    try testing.expect(std.mem.indexOf(u8, joined, "https://example.com") != null);
    try testing.expect(std.mem.indexOf(u8, joined, "- item") != null);
    try testing.expect(std.mem.indexOf(u8, joined, "│ quote") != null);
    try testing.expect(std.mem.indexOf(u8, joined, "EVIL") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "\x1b[31m") == null);
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, rendered, i, 0x1b)) |p| {
        try testing.expect(p + 1 < rendered.len and rendered[p + 1] == '[');
        i = p + 2;
    }
}

test "markdown blocks render like reference without markup" {
    const src = "# Title\n\nHere is **bold** and `code`.\n\n- one\n- two\n\n1. first\n2. second\n\n```python\nprint('hi')\n```\n";
    const lines = try renderMarkdownLines(testing.allocator, src, 40, .{}, 4096);
    defer freeAnsiLines(testing.allocator, lines);
    const joined = try plainJoined(testing.allocator, lines);
    defer testing.allocator.free(joined);
    try testing.expectEqualStrings(
        "Title\n\nHere is bold and code.\n\n- one\n- two\n\n1. first\n2. second\n\npython\n  print('hi')",
        joined,
    );
}

test "paragraphs wrap with list indent and CJK" {
    const lines = try renderMarkdownLines(testing.allocator, "- alpha beta gamma delta", 12, .{}, 4096);
    defer freeAnsiLines(testing.allocator, lines);
    const joined = try plainJoined(testing.allocator, lines);
    defer testing.allocator.free(joined);
    try testing.expectEqualStrings("- alpha beta\n  gamma\n  delta", joined);

    const cjk = try renderMarkdownLines(testing.allocator, "中文的段落需要换行显示", 10, .{}, 4096);
    defer freeAnsiLines(testing.allocator, cjk);
    const cjk_plain = try plainJoined(testing.allocator, cjk);
    defer testing.allocator.free(cjk_plain);
    try testing.expectEqualStrings("中文的段落\n需要换行显\n示", cjk_plain);
}

test "tables line up in columns and nested lists/quotes render" {
    const lines = try renderMarkdownLines(testing.allocator, "| a | bb |\n|---|---|\n| ccc | d |\n", 40, .{}, 4096);
    defer freeAnsiLines(testing.allocator, lines);
    const joined = try plainJoined(testing.allocator, lines);
    defer testing.allocator.free(joined);
    try testing.expectEqualStrings("a   │ bb\n────┼───\nccc │ d", joined);

    const nested = try renderMarkdownLines(testing.allocator, "- a\n  - b\n", 20, .{}, 4096);
    defer freeAnsiLines(testing.allocator, nested);
    const nested_plain = try plainJoined(testing.allocator, nested);
    defer testing.allocator.free(nested_plain);
    try testing.expectEqualStrings("- a\n  - b", nested_plain);

    const quote = try renderMarkdownLines(testing.allocator, "> quoted\n", 20, .{}, 4096);
    defer freeAnsiLines(testing.allocator, quote);
    const quote_plain = try plainJoined(testing.allocator, quote);
    defer testing.allocator.free(quote_plain);
    try testing.expectEqualStrings("│ quoted", quote_plain);
}

test "palette degrades across terminal colour modes like reference" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expect(try appendSgr(testing.allocator, &out, .{ .fg = .{ .role = .accent } }, .{ .mode = .true_color, .dark = false }));
    try testing.expectEqualStrings("\x1b[38;2;78;110;242m", out.items);
    out.clearRetainingCapacity();
    try testing.expect(try appendSgr(testing.allocator, &out, .{ .fg = .{ .role = .accent } }, .{ .mode = .indexed, .dark = false }));
    try testing.expect(std.mem.startsWith(u8, out.items, "\x1b[38;5;"));
    out.clearRetainingCapacity();
    try testing.expect(try appendSgr(testing.allocator, &out, .{ .fg = .{ .role = .accent } }, .{ .mode = .basic, .dark = false }));
    try testing.expectEqualStrings("\x1b[94m", out.items);
    out.clearRetainingCapacity();
    try testing.expect(!try appendSgr(testing.allocator, &out, .{ .fg = .{ .role = .accent } }, .{ .mode = .none, .dark = false }));
    try testing.expectEqualStrings("", out.items);
    try testing.expect(try appendSgr(testing.allocator, &out, .{ .fg = .{ .role = .dim } }, .{ .mode = .none, .dark = false }));
    try testing.expectEqualStrings("\x1b[2m", out.items);
}

test "thinking lines use a dim italic collapsed header and indented body" {
    const past = try pastTense(testing.allocator, "Clarifying the task");
    defer testing.allocator.free(past);
    try testing.expectEqualStrings("Clarified the task", past);
    const read = try pastTense(testing.allocator, "Reading files");
    defer testing.allocator.free(read);
    try testing.expectEqualStrings("Read files", read);

    const theme = Theme{ .mode = .true_color, .dark = true };
    const lines = try renderThinkingLines(testing.allocator, "Clarifying the task", "First line\n\nsecond line", true, true, "", 60, theme, 4096);
    defer freeAnsiLines(testing.allocator, lines);
    const joined = try plainJoined(testing.allocator, lines);
    defer testing.allocator.free(joined);
    try testing.expectEqualStrings("◇ Thinking\n  First line\n  second line", joined);
    try testing.expect(std.mem.indexOf(u8, lines[0], "\x1b[3;38;2;162;167;175m") != null);
    try testing.expect(std.mem.indexOf(u8, lines[1], "\x1b[38;2;162;167;175m") != null);
    try testing.expect(std.mem.indexOf(u8, lines[1], "\x1b[3;") == null);

    const collapsed = try renderThinkingLines(testing.allocator, "Clarifying the task", "First line\n\nsecond line", false, true, "ctrl+o to expand", 60, theme, 4096);
    defer freeAnsiLines(testing.allocator, collapsed);
    const collapsed_joined = try plainJoined(testing.allocator, collapsed);
    defer testing.allocator.free(collapsed_joined);
    try testing.expectEqualStrings("◇ Thinking (ctrl+o to expand)", collapsed_joined);
    try testing.expect(std.mem.indexOf(u8, collapsed[0], "\x1b[3;38;2;162;167;175m") != null);
    {
        var clip_arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer clip_arena.deinit();
        const clipped = try clipLinesWithOverflow(clip_arena.allocator(), lines, 2, theme);
        try testing.expectEqual(@as(usize, 2), clipped.len);
        const clipped_plain = try sanitize(testing.allocator, clipped[1], 4096);
        defer testing.allocator.free(clipped_plain);
        try testing.expect(std.mem.indexOf(u8, clipped_plain, "… (+2 lines)") != null);
        try testing.expect(std.mem.startsWith(u8, clipped_plain, "  "));
        const kept_plain = try sanitize(testing.allocator, clipped[0], 4096);
        defer testing.allocator.free(kept_plain);
        try testing.expect(std.mem.startsWith(u8, kept_plain, "◇ Thinking"));
    }
}

test "markdown rendering bounds output" {
    const huge = try testing.allocator.alloc(u8, 200);
    defer testing.allocator.free(huge);
    @memset(huge, 'x');
    huge[10] = '\n';
    const capped = try renderMarkdown(testing.allocator, huge, 64);
    defer testing.allocator.free(capped);
    try testing.expect(capped.len <= 64);
}

test "tool preview folds lines and never forwards escapes" {
    const out = try foldToolPreview(testing.allocator, "\x1b[31mfirst\x1b[0m\nsecond\nthird\n", 60);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "first") != null);
    try testing.expect(std.mem.indexOf(u8, out, "(+2 lines, ctrl+o to expand)") != null);
    try testing.expect(std.mem.indexOfScalar(u8, out, 0x1b) == null);
    const one = try foldToolPreview(testing.allocator, "done", 60);
    defer testing.allocator.free(one);
    try testing.expectEqualStrings("done", one);
    const tiny = try foldToolPreview(testing.allocator, "first\nsecond\nthird", 10);
    defer testing.allocator.free(tiny);
    try testing.expect(displayWidth(tiny) <= 10);
}

test "live tool tail keeps the last non-empty sanitized lines and CR progress" {
    const raw = "step one\n\x1b[32mstep two\x1b[0m\n\nprogress 10%\rprogress 50%\r\nok\ttab\nlast\n";
    const lines = try liveTailLines(testing.allocator, raw, 4);
    defer freeLines(testing.allocator, lines);
    try testing.expectEqual(@as(usize, 4), lines.len);
    try testing.expectEqualStrings("step two", lines[0]);
    try testing.expectEqualStrings("progress 50%", lines[1]);
    try testing.expectEqualStrings("ok    tab", lines[2]);
    try testing.expectEqualStrings("last", lines[3]);
    for (lines) |line| try testing.expect(std.mem.indexOfScalar(u8, line, 0x1b) == null);

    const none = try liveTailLines(testing.allocator, raw, 0);
    defer freeLines(testing.allocator, none);
    try testing.expectEqual(@as(usize, 0), none.len);
    const blank = try liveTailLines(testing.allocator, "\n \t\r\n", 3);
    defer freeLines(testing.allocator, blank);
    try testing.expectEqual(@as(usize, 0), blank.len);
}

test "transcript prefixes use column-0 glyphs, two-cell columns and palette roles" {
    const theme = Theme{ .mode = .true_color, .dark = true };
    const cases = [_]struct { TranscriptKind, []const u8 }{
        .{ .user, "> " },
        .{ .assistant, "● " },
        .{ .tool, "$ " },
        .{ .thinking, "◇ " },
        .{ .notice, "· " },
    };
    for (cases) |case| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        try appendGutter(testing.allocator, &out, case[0], theme);
        const plain = try sanitize(testing.allocator, out.items, 1024);
        defer testing.allocator.free(plain);
        try testing.expectEqualStrings(case[1], plain);
        try testing.expectEqual(GUTTER_CELLS, displayWidth(plain));
    }
    // Assistant text and user prompts stay in the default foreground; tool markers carry the
    // status palette and reasoning/notices are dim.
    var assistant: std.ArrayList(u8) = .empty;
    defer assistant.deinit(testing.allocator);
    try appendGutter(testing.allocator, &assistant, .assistant, theme);
    try testing.expectEqualStrings("● ", assistant.items);
    var tool: std.ArrayList(u8) = .empty;
    defer tool.deinit(testing.allocator);
    try appendGutter(testing.allocator, &tool, .tool, theme);
    try testing.expect(std.mem.indexOf(u8, tool.items, "38;2;229;164;67") != null);
    var bare: std.ArrayList(u8) = .empty;
    defer bare.deinit(testing.allocator);
    try appendGutter(testing.allocator, &bare, .tool, .{ .mode = .none, .dark = true });
    try testing.expectEqualStrings("$ ", bare.items);
    var basic: std.ArrayList(u8) = .empty;
    defer basic.deinit(testing.allocator);
    try appendGutter(testing.allocator, &basic, .tool, .{ .mode = .basic, .dark = true });
    try testing.expectEqualStrings("\x1b[33m$\x1b[0m ", basic.items);
}

test "pending preview wraps, clips, sanitizes and prefixes with the two-column grid" {
    const theme = Theme{};
    const plain = try pendingPreview(testing.allocator, &.{}, "partial wor", false, false, false, 40, 5, theme);
    defer freeLines(testing.allocator, plain);
    try testing.expectEqual(@as(usize, 1), plain.len);
    try testing.expectEqualStrings("● partial wor", plain[0]);

    const printed = try pendingPreview(testing.allocator, &.{}, "partial", false, false, true, 40, 5, theme);
    defer freeLines(testing.allocator, printed);
    try testing.expectEqual(@as(usize, 2), printed.len);
    try testing.expectEqualStrings("", printed[0]);
    try testing.expectEqualStrings("● partial", printed[1]);

    // Escapes from the model are stripped before wrapping.
    const escaped = try pendingPreview(testing.allocator, &.{}, "\x1b[31mred\x1b[0m", false, false, false, 40, 5, theme);
    defer freeLines(testing.allocator, escaped);
    try testing.expectEqualStrings("● red", escaped[0]);
    try testing.expect(std.mem.indexOfScalar(u8, escaped[0], 0x1b) == null);

    // Block lines wrap by cells with two-space continuation indentation; CJK counts double.
    const block = [_][]const u8{ "hello brave new world", "汉字汉字汉字" };
    const wrapped = try pendingPreview(testing.allocator, &block, "", false, false, false, 20, 10, theme);
    defer freeLines(testing.allocator, wrapped);
    // cols=20, margin=1, content=17: "hello brave new" + "world" continuation, CJK fits.
    try testing.expect(wrapped.len >= 3);
    try testing.expectEqualStrings("● hello brave new", wrapped[0]);
    try testing.expectEqualStrings("  world", wrapped[1]);
    for (wrapped) |line| try testing.expect(displayWidth(line) <= 19);

    // Once a reply block was committed, the preview is indented as a continuation.
    const cont = try pendingPreview(testing.allocator, &.{}, "again", false, true, false, 40, 5, theme);
    defer freeLines(testing.allocator, cont);
    try testing.expectEqualStrings("  again", cont[0]);

    // Clipped to the last rows; zero rows shows nothing.
    const many = [_][]const u8{ "one", "two", "three", "four" };
    const clipped = try pendingPreview(testing.allocator, &many, "", false, false, false, 40, 2, theme);
    defer freeLines(testing.allocator, clipped);
    try testing.expectEqual(@as(usize, 2), clipped.len);
    try testing.expectEqualStrings("  three", clipped[0]);
    try testing.expectEqualStrings("  four", clipped[1]);
    const none = try pendingPreview(testing.allocator, &many, "", false, false, false, 40, 0, theme);
    defer freeLines(testing.allocator, none);
    try testing.expectEqual(@as(usize, 0), none.len);

    const truncated = try pendingPreview(testing.allocator, &.{}, "partial", true, false, false, 40, 5, theme);
    defer freeLines(testing.allocator, truncated);
    try testing.expectEqualStrings("● partial …", truncated[0]);
}

test "hanging wrap handles long words, wide chars, combining marks and exact-width lines" {
    const long = try wrapHanging(testing.allocator, "abcdefghijkl", 10, 2, 2);
    defer freeLines(testing.allocator, long);
    try testing.expectEqual(@as(usize, 2), long.len);
    try testing.expectEqualStrings("  abcdefgh", long[0]);
    try testing.expectEqualStrings("  ijkl", long[1]);
    for (long) |line| try testing.expect(displayWidth(line) <= 10);

    const wide = try wrapHanging(testing.allocator, "汉字汉字汉字", 10, 2, 2);
    defer freeLines(testing.allocator, wide);
    try testing.expectEqual(@as(usize, 2), wide.len);
    try testing.expectEqualStrings("  汉字汉字", wide[0]);
    try testing.expectEqualStrings("  汉字", wide[1]);
    for (wide) |line| try testing.expect(displayWidth(line) <= 10);

    const emoji = try wrapHanging(testing.allocator, "😀😀😀😀😀", 10, 2, 2);
    defer freeLines(testing.allocator, emoji);
    try testing.expectEqual(@as(usize, 2), emoji.len);
    try testing.expectEqualStrings("  😀😀😀😀", emoji[0]);
    try testing.expectEqualStrings("  😀", emoji[1]);

    const combining = try wrapHanging(testing.allocator, "e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}", 10, 2, 2);
    defer freeLines(testing.allocator, combining);
    try testing.expect(combining.len >= 2);
    try testing.expectEqual(@as(usize, 8), displayWidth(combining[0]) - 2);
    for (combining) |line| try testing.expect(displayWidth(line) <= 10);

    // Exactly at the available content width stays on one line.
    const exact = try wrapHanging(testing.allocator, "abcd汉字", 10, 2, 2);
    defer freeLines(testing.allocator, exact);
    try testing.expectEqual(@as(usize, 1), exact.len);
    try testing.expectEqualStrings("  abcd汉字", exact[0]);
    try testing.expectEqual(@as(usize, 10), displayWidth(exact[0]));
}

test "message blocks align at 80 columns and wrap with hanging indent" {
    const text = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi omega";
    const user = try renderUserBlockLines(testing.allocator, "› ", text, 80, 4096);
    defer freeLines(testing.allocator, user);
    try testing.expect(user.len > 1);
    try testing.expect(std.mem.startsWith(u8, user[0], "> "));
    for (user[1..]) |line| try testing.expect(std.mem.startsWith(u8, line, "  "));
    for (user) |line| try testing.expect(displayWidth(line) <= 80 - RIGHT_MARGIN_CELLS);

    const assistant = try renderAssistantBlockLines(testing.allocator, text, 80, .{}, 4096);
    defer freeLines(testing.allocator, assistant);
    try testing.expect(assistant.len > 1);
    try testing.expect(std.mem.startsWith(u8, assistant[0], "● "));
    for (assistant[1..]) |line| try testing.expect(std.mem.startsWith(u8, line, "  "));
    for (assistant) |line| try testing.expect(displayWidth(line) <= 80 - RIGHT_MARGIN_CELLS);

    const wide_assistant = try renderAssistantBlockLines(testing.allocator, text, 160, .{}, 4096);
    defer freeLines(testing.allocator, wide_assistant);
    for (wide_assistant) |line| try testing.expect(displayWidth(line) <= 160 - RIGHT_MARGIN_CELLS);
}

test "block spacing uses exactly one blank line with no leading, trailing or doubled blanks" {
    const blocks = [_][]const []const u8{
        &.{ "", "> user message", "" },
        &.{ "● assistant", "  continuation" },
        &.{ "", "", "  ⎿  result", "", "" },
    };
    const joined = try joinBlocks(testing.allocator, &blocks);
    defer freeLines(testing.allocator, joined);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);
    for (joined, 0..) |line, i| {
        if (i > 0) try bytes.append(testing.allocator, '\n');
        try bytes.appendSlice(testing.allocator, line);
    }
    try testing.expectEqualStrings("> user message\n\n● assistant\n  continuation\n\n  ⎿  result", bytes.items);
    try testing.expect(!std.mem.startsWith(u8, bytes.items, "\n"));
    try testing.expect(!std.mem.endsWith(u8, bytes.items, "\n"));
    try testing.expect(std.mem.indexOf(u8, bytes.items, "\n\n\n") == null);

    const internal = [_][]const []const u8{&.{ "a", "", "", "b" }};
    const collapsed = try joinBlocks(testing.allocator, &internal);
    defer freeLines(testing.allocator, collapsed);
    try testing.expectEqual(@as(usize, 3), collapsed.len);
    try testing.expectEqualStrings("", collapsed[1]);

    const empty_blocks = [_][]const []const u8{ &.{}, &.{ "", "" }, &.{} };
    const none = try joinBlocks(testing.allocator, &empty_blocks);
    defer freeLines(testing.allocator, none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "tool headers and result connectors show status, glyph fallback and exit N" {
    const theme = Theme{ .mode = .true_color, .dark = true };
    const ok_head = try renderToolHeader(testing.allocator, "Bash", "Review pending changes before committing", .ok, 80, theme, "");
    defer testing.allocator.free(ok_head);
    const ok_plain = try sanitize(testing.allocator, ok_head, 512);
    defer testing.allocator.free(ok_plain);
    try testing.expectEqualStrings("$ Bash(Review pending changes before committing)", ok_plain);
    try testing.expect(displayWidth(ok_plain) <= 80 - RIGHT_MARGIN_CELLS);
    try testing.expect(std.mem.indexOf(u8, ok_head, "38;2;76;195;138") != null);
    try testing.expect(std.mem.indexOf(u8, ok_head, "\x1b[1;38;2;76;195;138mBash") != null);
    try testing.expect(std.mem.indexOf(u8, ok_head, "38;2;162;167;175m(") != null);

    const run_head = try renderToolHeader(testing.allocator, "Bash", "Sleeping", .running, 80, theme, "");
    defer testing.allocator.free(run_head);
    try testing.expect(std.mem.indexOf(u8, run_head, "38;2;229;164;67") != null);
    const fail_head = try renderToolHeader(testing.allocator, "Bash", "Failing", .failed, 80, theme, "");
    defer testing.allocator.free(fail_head);
    try testing.expect(std.mem.indexOf(u8, fail_head, "38;2;255;107;94") != null);

    const long_head = try renderToolHeader(testing.allocator, "Bash", "a very long description that must be truncated to fit one line", .ok, 30, theme, "");
    defer testing.allocator.free(long_head);
    const long_plain = try sanitize(testing.allocator, long_head, 512);
    defer testing.allocator.free(long_plain);
    try testing.expect(displayWidth(long_plain) <= 30 - RIGHT_MARGIN_CELLS);
    try testing.expect(std.mem.indexOf(u8, long_plain, "…") != null);

    // NO_COLOR loses color, so the prefix itself carries the status glyph.
    const mono = Theme{ .mode = .none, .dark = true };
    const ok_mono = try renderToolHeader(testing.allocator, "Bash", "Done", .ok, 80, mono, "");
    defer testing.allocator.free(ok_mono);
    const ok_mono_plain = try sanitize(testing.allocator, ok_mono, 512);
    defer testing.allocator.free(ok_mono_plain);
    try testing.expectEqualStrings("✓ Bash(Done)", ok_mono_plain);
    try testing.expect(std.mem.indexOf(u8, ok_mono, "38;") == null);
    const fail_mono = try renderToolHeader(testing.allocator, "Bash", "Bad", .failed, 80, mono, "");
    defer testing.allocator.free(fail_mono);
    const fail_mono_plain = try sanitize(testing.allocator, fail_mono, 512);
    defer testing.allocator.free(fail_mono_plain);
    try testing.expectEqualStrings("✗ Bash(Bad)", fail_mono_plain);
    const run_mono = try renderToolHeader(testing.allocator, "Bash", "Wait", .running, 80, mono, "");
    defer testing.allocator.free(run_mono);
    const run_mono_plain = try sanitize(testing.allocator, run_mono, 512);
    defer testing.allocator.free(run_mono_plain);
    try testing.expectEqualStrings("● Bash(Wait)", run_mono_plain);

    // Single ASCII-fallback table covers connector, assistant bullet and thinking/status diamonds.
    try testing.expectEqualStrings("|_", glyph("⎿", .{ .ascii_glyphs = true }));
    try testing.expectEqualStrings("*", glyph("●", .{ .ascii_glyphs = true }));
    try testing.expectEqualStrings("o", glyph("◇", .{ .ascii_glyphs = true }));
    try testing.expectEqualStrings("O", glyph("◈", .{ .ascii_glyphs = true }));
    try testing.expectEqualStrings("@", glyph("◆", .{ .ascii_glyphs = true }));
    const ascii = Theme{ .mode = .none, .dark = true, .ascii_glyphs = true };
    const ascii_head = try renderToolHeader(testing.allocator, "Bash", "Wait", .running, 80, ascii, "");
    defer testing.allocator.free(ascii_head);
    const ascii_head_plain = try sanitize(testing.allocator, ascii_head, 512);
    defer testing.allocator.free(ascii_head_plain);
    try testing.expectEqualStrings("* Bash(Wait)", ascii_head_plain);
    try testing.expect(std.mem.indexOf(u8, ascii_head, "38;") == null);

    const result = try renderToolResultLines(testing.allocator, "red\nsecond\nthird", .ok, null, 80, theme, 4096, false);
    defer freeLines(testing.allocator, result);
    const result_plain = try plainJoined(testing.allocator, result);
    defer testing.allocator.free(result_plain);
    try testing.expectEqualStrings("  ⎿  red … (+2 lines, ctrl+o to expand)", result_plain);
    try testing.expect(std.mem.indexOf(u8, result[0], "38;2;162;167;175m") != null);
    for (result) |line| {
        const clean = try sanitize(testing.allocator, line, 512);
        defer testing.allocator.free(clean);
        try testing.expect(displayWidth(clean) <= 80 - RIGHT_MARGIN_CELLS);
    }

    const failed = try renderToolResultLines(testing.allocator, "oops\nmore", .failed, 2, 80, theme, 4096, false);
    defer freeLines(testing.allocator, failed);
    const failed_plain = try plainJoined(testing.allocator, failed);
    defer testing.allocator.free(failed_plain);
    try testing.expectEqualStrings("  ⎿  exit 2 oops … (+1 lines, ctrl+o to expand)", failed_plain);
    try testing.expect(std.mem.indexOf(u8, failed[0], "38;2;255;107;94mexit 2") != null);

    const expanded = try renderToolResultLines(testing.allocator, "oops\nmore", .failed, 2, 80, theme, 4096, true);
    defer freeLines(testing.allocator, expanded);
    const expanded_plain = try plainJoined(testing.allocator, expanded);
    defer testing.allocator.free(expanded_plain);
    try testing.expectEqualStrings("  ⎿  exit 2 oops\n     more", expanded_plain);

    // Result continuations wrap under the result text (column 5) and stay within 80 columns.
    const long_result = try renderToolResultLines(testing.allocator, "firstlineisverylongsecond segment wraps here", .ok, null, 20, theme, 4096, false);
    defer freeLines(testing.allocator, long_result);
    try testing.expect(long_result.len > 1);
    const first_plain = try sanitize(testing.allocator, long_result[0], 512);
    defer testing.allocator.free(first_plain);
    try testing.expect(std.mem.startsWith(u8, first_plain, "  ⎿  "));
    for (long_result[1..]) |line| {
        const clean = try sanitize(testing.allocator, line, 512);
        defer testing.allocator.free(clean);
        try testing.expect(std.mem.startsWith(u8, clean, "     "));
        try testing.expect(displayWidth(clean) <= 19);
    }

    // The ASCII connector `|_` keeps its continuation aligned under the result text.
    const ascii_result = try renderToolResultLines(testing.allocator, "first line wraps onto the next row here", .ok, null, 20, ascii, 4096, false);
    defer freeLines(testing.allocator, ascii_result);
    const ascii_first = try sanitize(testing.allocator, ascii_result[0], 512);
    defer testing.allocator.free(ascii_first);
    try testing.expect(std.mem.startsWith(u8, ascii_first, "  |_  "));
    if (ascii_result.len > 1) {
        const ascii_cont = try sanitize(testing.allocator, ascii_result[1], 512);
        defer testing.allocator.free(ascii_cont);
        try testing.expect(std.mem.startsWith(u8, ascii_cont, "      "));
    }
}

test "tool output colors diff headers, hunks, additions and deletions" {
    const theme = Theme{ .mode = .true_color, .dark = true };
    const diff_body = "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-old\n+new\n context";
    const lines = try renderToolResultLines(testing.allocator, diff_body, .ok, null, 100, theme, 4096, true);
    defer freeLines(testing.allocator, lines);
    try testing.expectEqual(@as(usize, 7), lines.len);
    try testing.expect(std.mem.indexOf(u8, lines[0], "\x1b[1mdiff --git") != null);
    try testing.expect(std.mem.indexOf(u8, lines[1], "\x1b[1m--- a/a.txt") != null);
    try testing.expect(std.mem.indexOf(u8, lines[2], "\x1b[1m+++ b/a.txt") != null);
    try testing.expect(std.mem.indexOf(u8, lines[3], "\x1b[38;2;110;139;255m@@") != null);
    try testing.expect(std.mem.indexOf(u8, lines[4], "\x1b[38;2;255;107;94m-old") != null);
    try testing.expect(std.mem.indexOf(u8, lines[5], "\x1b[38;2;76;195;138m+new") != null);
    try testing.expect(std.mem.indexOf(u8, lines[6], "\x1b[38;2;162;167;175mcontext") != null);

    // Folded output keeps the first hunk styled with an accent line and a dim suffix.
    const folded = try renderToolResultLines(testing.allocator, "@@ -1 +1 @@\n-old\n+new", .ok, null, 100, theme, 4096, false);
    defer freeLines(testing.allocator, folded);
    try testing.expect(std.mem.indexOf(u8, folded[0], "\x1b[38;2;110;139;255m@@") != null);
    try testing.expect(std.mem.indexOf(u8, folded[0], "(+2 lines, ctrl+o to expand)") != null);

    // NO_COLOR keeps bold headers but drops add/del colors.
    const mono = Theme{ .mode = .none, .dark = true };
    const mono_lines = try renderToolResultLines(testing.allocator, diff_body, .ok, null, 100, mono, 4096, true);
    defer freeLines(testing.allocator, mono_lines);
    try testing.expect(std.mem.indexOf(u8, mono_lines[0], "\x1b[1mdiff --git") != null);
    try testing.expect(std.mem.indexOf(u8, mono_lines[5], "+new") != null);
    try testing.expect(std.mem.indexOf(u8, mono_lines[5], "38;") == null);
}

test "startup header renders split wordmark and metadata responsively" {
    const theme = Theme{ .mode = .true_color, .dark = true };
    const info = StartupHeaderInfo{
        .version = "0.2.3",
        .workspace = "/run/media/rijo/rijoSD/Projects/Active_Projects/goHand",
        .branch = "main",
        .dirty = true,
        .model = "gpt-6-astra",
        .max_tokens = 100_000,
    };

    const wide = try renderStartupHeader(testing.allocator, 100, info, theme);
    defer freeLines(testing.allocator, wide);
    try testing.expectEqual(@as(usize, 5), wide.len);
    const wide_plain = try plainJoined(testing.allocator, wide);
    defer testing.allocator.free(wide_plain);
    // The thin line-art ZHAND wordmark and right metadata share the same first row.
    try testing.expect(std.mem.startsWith(u8, wide_plain, "┌──┐ │  │ ┌──┐ │  │ ┌──┐"));
    for (wide) |line| {
        const clean = try stripEscapes(testing.allocator, line);
        defer testing.allocator.free(clean);
        try testing.expect(displayWidth(clean) <= 100);
    }
    var it = std.mem.splitScalar(u8, wide_plain, '\n');
    const r0 = it.next().?;
    const r1 = it.next().?;
    const r2 = it.next().?;
    const r3 = it.next().?;
    const r4 = it.next().?;
    const version_col = std.mem.indexOf(u8, r0, "v0.2.3") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 28), displayWidth(r0[0..version_col]));
    // The full path fits at 100 columns; 24 wordmark + 4 gap leaves 72 cells.
    try testing.expect(std.mem.indexOf(u8, r1, "/run/media/rijo/rijoSD/Projects/Active_Projects/goHand") != null);
    try testing.expect(std.mem.indexOf(u8, r2, "main · dirty") != null);
    try testing.expect(std.mem.indexOf(u8, r3, "gpt-6-astra") != null);
    try testing.expect(std.mem.indexOf(u8, r4, "max 100,000 tokens") != null);
    // No heavy borders or background fills, just the line-art wordmark and plain metadata columns.
    try testing.expect(std.mem.indexOf(u8, wide_plain, "╔") == null);
    try testing.expect(std.mem.indexOf(u8, wide_plain, "║") == null);

    // Medium widths stack the wordmark above the metadata and abbreviate the path.
    const stacked = try renderStartupHeader(testing.allocator, 34, info, theme);
    defer freeLines(testing.allocator, stacked);
    try testing.expectEqual(@as(usize, 10), stacked.len);
    const stacked_plain = try plainJoined(testing.allocator, stacked);
    defer testing.allocator.free(stacked_plain);
    try testing.expect(std.mem.indexOf(u8, stacked_plain, "…/") != null);
    try testing.expect(std.mem.indexOf(u8, stacked_plain, "Active_Projects/goHand") != null);
    try testing.expect(std.mem.indexOf(u8, stacked_plain, "v0.2.3") != null);
    try testing.expect(std.mem.indexOf(u8, stacked_plain, "main · dirty") != null);
    try testing.expect(std.mem.indexOf(u8, stacked_plain, "max 100,000 tokens") != null);
    for (stacked) |line| {
        const clean = try stripEscapes(testing.allocator, line);
        defer testing.allocator.free(clean);
        try testing.expect(displayWidth(clean) <= 34);
    }

    // Tiny widths collapse the wordmark to one compact line and truncate every segment.
    const tiny = try renderStartupHeader(testing.allocator, 20, info, theme);
    defer freeLines(testing.allocator, tiny);
    try testing.expectEqual(@as(usize, 5), tiny.len);
    const tiny_plain = try plainJoined(testing.allocator, tiny);
    defer testing.allocator.free(tiny_plain);
    var tiny_it = std.mem.splitScalar(u8, tiny_plain, '\n');
    try testing.expectEqualStrings("zhand v0.2.3", tiny_it.next().?);
    try testing.expect(std.mem.indexOf(u8, tiny_plain, "…/") != null);
    for (tiny) |line| {
        const clean = try stripEscapes(testing.allocator, line);
        defer testing.allocator.free(clean);
        try testing.expect(displayWidth(clean) <= 20);
    }
}

test "startup header handles clean git, missing git and sanitized metadata" {
    const theme = Theme{ .mode = .true_color, .dark = true };
    const clean = StartupHeaderInfo{
        .version = "0.2.3",
        .workspace = "/work/project/",
        .branch = "feature",
        .dirty = false,
        .model = "bad\x1b[31mmodel",
        .max_tokens = 1_500_000,
    };
    const lines = try renderStartupHeader(testing.allocator, 80, clean, theme);
    defer freeLines(testing.allocator, lines);
    const plain = try plainJoined(testing.allocator, lines);
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "/work/project\n") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "feature · clean") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "badmodel") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "31m") == null);
    try testing.expect(std.mem.indexOf(u8, plain, "max 1,500,000 tokens") != null);

    const no_git = StartupHeaderInfo{
        .version = "0.2.3",
        .workspace = "/tmp/demo",
        .model = "m",
        .max_tokens = null,
    };
    const bare = try renderStartupHeader(testing.allocator, 80, no_git, theme);
    defer freeLines(testing.allocator, bare);
    // Five wordmark rows stay, with four metadata lines beside them.
    try testing.expectEqual(@as(usize, 5), bare.len);
    const bare_plain = try plainJoined(testing.allocator, bare);
    defer testing.allocator.free(bare_plain);
    try testing.expect(std.mem.indexOf(u8, bare_plain, "clean") == null);
    try testing.expect(std.mem.indexOf(u8, bare_plain, "dirty") == null);
    try testing.expect(std.mem.indexOf(u8, bare_plain, "max tokens —") != null);

    const long = try renderStartupHeader(testing.allocator, 30, .{
        .version = "0.2.3",
        .workspace = "/a/very/long/path/that/does/not/fit/anywhere/project",
        .branch = "a-very-long-branch-name-that-needs-truncation",
        .dirty = true,
        .model = "a-very-long-model-name",
        .max_tokens = 200_000,
    }, theme);
    defer freeLines(testing.allocator, long);
    const long_plain = try plainJoined(testing.allocator, long);
    defer testing.allocator.free(long_plain);
    try testing.expect(std.mem.indexOf(u8, long_plain, "dirty") != null);
    try testing.expect(std.mem.indexOf(u8, long_plain, "…") != null);
}

test "turn-end status lines style marks and wrap with column-2 continuations" {
    const theme = Theme{ .mode = .true_color, .dark = true };
    const ok = Style{ .fg = .{ .role = .ok } };
    const err = Style{ .fg = .{ .role = .err } };
    const dim = Style{ .fg = .{ .role = .dim } };
    const warn = Style{ .fg = .{ .role = .warn } };
    const ok_lines = try renderTurnStatusLines(testing.allocator, "✓", "Worked for 12s", ok, dim, 80, theme, 4096);
    defer freeLines(testing.allocator, ok_lines);
    try testing.expectEqual(@as(usize, 1), ok_lines.len);
    try testing.expect(std.mem.indexOf(u8, ok_lines[0], "38;2;76;195;138") != null);
    try testing.expect(std.mem.indexOf(u8, ok_lines[0], "38;2;162;167;175") != null);
    const ok_plain = try plainJoined(testing.allocator, ok_lines);
    defer testing.allocator.free(ok_plain);
    try testing.expectEqualStrings("✓ Worked for 12s", ok_plain);

    const err_lines = try renderTurnStatusLines(testing.allocator, "✗", "The conversation no longer fits: a very long summary that must wrap across several lines so the continuation stays under the marker", err, err, 40, theme, 4096);
    defer freeLines(testing.allocator, err_lines);
    try testing.expect(err_lines.len > 1);
    for (err_lines) |line| {
        try testing.expect(std.mem.indexOf(u8, line, "38;2;255;107;94") != null);
        const clean = try sanitize(testing.allocator, line, 4096);
        defer testing.allocator.free(clean);
        try testing.expect(displayWidth(clean) <= 40);
    }
    const err_plain = try plainJoined(testing.allocator, err_lines);
    defer testing.allocator.free(err_plain);
    try testing.expect(std.mem.startsWith(u8, err_plain, "✗ The conversation"));
    var cont = std.mem.splitScalar(u8, err_plain, '\n');
    _ = cont.next();
    try testing.expect(std.mem.startsWith(u8, cont.next().?, "  "));

    // NO_COLOR drops the colored marks and keeps wrapped plain text; notices use the warn style.
    const mono = Theme{ .mode = .none, .dark = true };
    const notice_lines = try renderNoticeLines(testing.allocator, "The context is 85% full", warn, 40, mono, 4096);
    defer freeLines(testing.allocator, notice_lines);
    const notice_plain = try plainJoined(testing.allocator, notice_lines);
    defer testing.allocator.free(notice_plain);
    try testing.expectEqualStrings("· The context is 85% full", notice_plain);
    try testing.expect(std.mem.indexOf(u8, notice_lines[0], "\x1b[") == null);
}
