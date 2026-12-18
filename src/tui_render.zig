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

/// Approximate terminal cell width (wcwidth): combining/control marks are zero, East Asian and
/// emoji ranges are two cells, everything else is one.
pub fn cellWidth(cp_in: u21) usize {
    const cp: u21 = cp_in;
    if (cp == 0) return 0;
    if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return 0;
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

fn appendCodeFenceLabel(out: *std.ArrayList(u8), a: Allocator, line: []const u8) !void {
    var label = std.mem.trim(u8, line, " \t");
    var n: usize = 0;
    while (n < label.len and (label[n] == '`' or label[n] == '~')) n += 1;
    label = std.mem.trim(u8, label[n..], " \t");
    try out.appendSlice(a, "\x1b[2m──");
    if (label.len != 0) {
        const clean_label = try sanitize(a, label, 64);
        defer a.free(clean_label);
        const safe = try truncateCells(a, clean_label, 40, true);
        defer a.free(safe);
        try out.append(a, ' ');
        try out.appendSlice(a, safe);
    }
    try out.appendSlice(a, "──\x1b[0m\n");
}

fn parseLink(line: []const u8, start: usize) ?struct { label: []const u8, url: []const u8, end: usize } {
    if (start >= line.len or line[start] != '[') return null;
    const close = std.mem.indexOfScalarPos(u8, line, start + 1, ']') orelse return null;
    if (close + 1 >= line.len or line[close + 1] != '(') return null;
    const end = std.mem.indexOfScalarPos(u8, line, close + 2, ')') orelse return null;
    return .{ .label = line[start + 1 .. close], .url = std.mem.trim(u8, line[close + 2 .. end], " \t"), .end = end + 1 };
}

fn safeLinkUrl(url: []const u8) bool {
    if (url.len == 0) return false;
    if (std.ascii.startsWithIgnoreCase(url, "http://") or std.ascii.startsWithIgnoreCase(url, "https://") or std.ascii.startsWithIgnoreCase(url, "mailto:")) return true;
    return false;
}

fn appendInline(out: *std.ArrayList(u8), a: Allocator, line: []const u8, depth: usize) !void {
    if (depth > 4) {
        try out.appendSlice(a, line);
        return;
    }
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        if (c == '\\' and i + 1 < line.len and std.mem.indexOfScalar(u8, "\\`*_{}[]()#+-.!~|>", line[i + 1]) != null) {
            try out.append(a, line[i + 1]);
            i += 2;
            continue;
        }
        if (c == '`') {
            if (std.mem.indexOfScalarPos(u8, line, i + 1, '`')) |end| {
                try out.appendSlice(a, "\x1b[36m");
                try out.appendSlice(a, line[i + 1 .. end]);
                try out.appendSlice(a, "\x1b[0m");
                i = end + 1;
                continue;
            }
        }
        if (c == '!' and i + 1 < line.len and line[i + 1] == '[') {
            if (parseLink(line, i + 1)) |l| {
                try out.appendSlice(a, "\x1b[2m[image: ");
                try appendInline(out, a, l.label, depth + 1);
                try out.appendSlice(a, "]\x1b[0m");
                i = l.end;
                continue;
            }
        }
        if (c == '[') {
            if (parseLink(line, i)) |l| {
                try appendInline(out, a, l.label, depth + 1);
                if (safeLinkUrl(l.url)) {
                    const shown = try truncateCells(a, l.url, 60, true);
                    defer a.free(shown);
                    try out.appendSlice(a, "\x1b[2m (");
                    try out.appendSlice(a, shown);
                    try out.appendSlice(a, ")\x1b[0m");
                }
                i = l.end;
                continue;
            }
        }
        if (c == '~' and i + 1 < line.len and line[i + 1] == '~') {
            if (std.mem.indexOfPos(u8, line, i + 2, "~~")) |end| {
                try out.appendSlice(a, "\x1b[9m");
                try appendInline(out, a, line[i + 2 .. end], depth + 1);
                try out.appendSlice(a, "\x1b[0m");
                i = end + 2;
                continue;
            }
        }
        if ((c == '*' and i + 1 < line.len and line[i + 1] == '*') or (c == '_' and i + 1 < line.len and line[i + 1] == '_')) {
            const marker = line[i .. i + 2];
            if (std.mem.indexOfPos(u8, line, i + 2, marker)) |end| {
                try out.appendSlice(a, "\x1b[1m");
                try appendInline(out, a, line[i + 2 .. end], depth + 1);
                try out.appendSlice(a, "\x1b[0m");
                i = end + 2;
                continue;
            }
        }
        if ((c == '*' or c == '_') and i + 1 < line.len and line[i + 1] != ' ' and (i == 0 or line[i - 1] != ' ')) {
            const marker = line[i .. i + 1];
            if (std.mem.indexOfPos(u8, line, i + 1, marker)) |end| {
                try out.appendSlice(a, "\x1b[3m");
                try appendInline(out, a, line[i + 1 .. end], depth + 1);
                try out.appendSlice(a, "\x1b[0m");
                i = end + 1;
                continue;
            }
        }
        if (c == '\\') {
            try out.append(a, c);
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
        const n = @min(len, line.len - i);
        try out.appendSlice(a, line[i .. i + n]);
        i += n;
    }
}

fn leadingHashes(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and line[n] == '#' and n < 6) n += 1;
    if (n > 0 and n < line.len and (line[n] == ' ' or line[n] == '\t')) return n;
    return 0;
}

fn isRuleLine(trimmed: []const u8) bool {
    if (trimmed.len < 3) return false;
    var marker: u8 = 0;
    var count: usize = 0;
    for (trimmed) |c| {
        if (c == ' ' or c == '\t') continue;
        if (c != '-' and c != '*' and c != '_') return false;
        if (marker == 0) marker = c else if (marker != c) return false;
        count += 1;
    }
    return count >= 3;
}

fn appendRenderedLine(out: *std.ArrayList(u8), a: Allocator, raw_line: []const u8, in_code: *bool, truncated: bool) !void {
    const line = std.mem.trimEnd(u8, raw_line, " \t");
    const t = std.mem.trim(u8, line, " \t");
    if (std.mem.startsWith(u8, t, "```") or std.mem.startsWith(u8, t, "~~~")) {
        try appendCodeFenceLabel(out, a, t);
        in_code.* = !in_code.*;
        return;
    }
    if (in_code.*) {
        try out.appendSlice(a, "  \x1b[36m");
        try out.appendSlice(a, line);
        if (truncated) try out.appendSlice(a, " …");
        try out.appendSlice(a, "\x1b[0m\n");
        return;
    }
    if (isRuleLine(t)) {
        const n: usize = @min(displayWidth(t), 40);
        try out.appendSlice(a, "\x1b[2m");
        var i: usize = 0;
        while (i < n) : (i += 1) try out.appendSlice(a, "─");
        try out.appendSlice(a, "\x1b[0m\n");
        return;
    }
    const heading = leadingHashes(line);
    if (heading > 0) {
        try out.appendSlice(a, "\x1b[1;36m");
        const content = std.mem.trim(u8, line[heading..], " \t");
        try appendInline(out, a, content, 0);
        if (truncated) try out.appendSlice(a, " …");
        try out.appendSlice(a, "\x1b[0m\n");
        return;
    }
    if (t.len > 0 and t[0] == '>') {
        var rest = t;
        var depth: usize = 0;
        while (rest.len > 0 and rest[0] == '>') : (depth += 1) {
            rest = std.mem.trimStart(u8, rest[1..], " \t");
        }
        try out.appendSlice(a, "\x1b[2m");
        var d: usize = 0;
        while (d < depth) : (d += 1) try out.appendSlice(a, "│ ");
        try out.appendSlice(a, "\x1b[0m");
        try appendInline(out, a, rest, 0);
        if (truncated) try out.appendSlice(a, " …");
        try out.append(a, '\n');
        return;
    }
    if (line.len >= 2 and (line[0] == '-' or line[0] == '*' or line[0] == '+') and (line[1] == ' ' or line[1] == '\t')) {
        try out.appendSlice(a, "• ");
        try appendInline(out, a, std.mem.trimStart(u8, line[2..], " \t"), 0);
        if (truncated) try out.appendSlice(a, " …");
        try out.append(a, '\n');
        return;
    }
    // Ordered list item: digits followed by '.' or ')' and a space.
    var digit_end: usize = 0;
    while (digit_end < line.len and std.ascii.isDigit(line[digit_end])) digit_end += 1;
    if (digit_end > 0 and digit_end + 1 < line.len and (line[digit_end] == '.' or line[digit_end] == ')') and (line[digit_end + 1] == ' ' or line[digit_end + 1] == '\t')) {
        try out.appendSlice(a, "\x1b[1m");
        try out.appendSlice(a, line[0 .. digit_end + 1]);
        try out.appendSlice(a, "\x1b[0m ");
        try appendInline(out, a, std.mem.trimStart(u8, line[digit_end + 2 ..], " \t"), 0);
        if (truncated) try out.appendSlice(a, " …");
        try out.append(a, '\n');
        return;
    }
    try appendInline(out, a, line, 0);
    if (truncated) try out.appendSlice(a, " …");
    try out.append(a, '\n');
}

/// Incremental line-oriented Markdown renderer. Complete lines emit immediately; an unterminated
/// final line flushes on `finish`. Output uses only renderer-controlled SGR escapes.
pub const MarkdownStream = struct {
    a: Allocator,
    pending: std.ArrayList(u8) = .empty,
    max_line: usize = MAX_LINE_BYTES,
    truncated: bool = false,
    in_code: bool = false,

    pub fn init(a: Allocator) MarkdownStream {
        return .{ .a = a };
    }

    pub fn deinit(self: *MarkdownStream) void {
        self.pending.deinit(self.a);
    }

    pub fn feed(self: *MarkdownStream, bytes: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.a);
        for (bytes) |b| {
            if (b == '\r') continue;
            if (b == '\n') {
                try self.flushLine(&out);
            } else if (self.pending.items.len < self.max_line) {
                try self.pending.append(self.a, b);
            } else {
                self.truncated = true;
            }
        }
        return out.toOwnedSlice(self.a);
    }

    fn flushLine(self: *MarkdownStream, out: *std.ArrayList(u8)) !void {
        const clean = try sanitize(self.a, self.pending.items, self.max_line);
        defer self.a.free(clean);
        try appendRenderedLine(out, self.a, clean, &self.in_code, self.truncated);
        self.pending.clearRetainingCapacity();
        self.truncated = false;
    }

    pub fn finish(self: *MarkdownStream) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.a);
        if (self.pending.items.len > 0 or self.truncated) try self.flushLine(&out);
        return out.toOwnedSlice(self.a);
    }
};

fn clipAnsi(a: Allocator, bytes: []const u8, max_bytes: usize) ![]u8 {
    if (bytes.len <= max_bytes) return a.dupe(u8, bytes);
    if (max_bytes == 0) return a.dupe(u8, "");
    const budget = if (max_bytes > 6) max_bytes - 6 else max_bytes;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < bytes.len and out.items.len < budget) {
        if (bytes[i] == 0x1b) {
            const end = skipEscape(bytes, i);
            if (out.items.len + (end - i) > budget) break;
            try out.appendSlice(a, bytes[i..end]);
            i = end;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        const n = @min(len, bytes.len - i);
        if (out.items.len + n > budget) break;
        try out.appendSlice(a, bytes[i .. i + n]);
        i += n;
    }
    if (max_bytes > 6) try out.appendSlice(a, "\x1b[0m\n");
    return out.toOwnedSlice(a);
}

/// Renders a bounded safe Markdown subset to ANSI text.
pub fn renderMarkdown(a: Allocator, source: []const u8, max_bytes: usize) ![]u8 {
    var stream = MarkdownStream.init(a);
    defer stream.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const part = try stream.feed(source);
    defer a.free(part);
    try out.appendSlice(a, part);
    const tail = try stream.finish();
    defer a.free(tail);
    try out.appendSlice(a, tail);
    return clipAnsi(a, out.items, max_bytes);
}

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
    const suffix_len: usize = if (lines > 1 or clipped_bytes) 28 else 2;
    const text_budget = max_cells -| suffix_len;
    const preview = try truncateCells(a, first, @max(text_budget, 4), true);
    defer a.free(preview);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, preview);
    if (lines > 1) {
        const suffix = try std.fmt.allocPrint(a, " … (+{d} lines)", .{lines - 1});
        defer a.free(suffix);
        try out.appendSlice(a, suffix);
    } else if (clipped_bytes) {
        try out.appendSlice(a, " … (+more)");
    }
    const full = try out.toOwnedSlice(a);
    if (displayWidth(full) <= max_cells) return full;
    defer a.free(full);
    return truncateCells(a, full, max_cells, true);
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

test "sanitize strips ANSI and controls from tool output" {
    const raw = "\x1b[31mred\x1b[0m \x1b]0;title\x07ok\x1b[2J\x07\tend\n";
    const clean = try sanitize(testing.allocator, raw, 1024);
    defer testing.allocator.free(clean);
    try testing.expectEqualStrings("red ok    end\n", clean);
    try testing.expect(std.mem.indexOfScalar(u8, clean, 0x1b) == null);
}

test "markdown renderer applies safe styles and strips injected escapes" {
    const src = "# Title\n\n**bold** and `code` and [link](https://example.com)\n- item\n> quote\n```zig\nconst x = 1; // 中文\n```\n\x1b[31mEVIL\x1b[0m\n";
    const rendered = try renderMarkdown(testing.allocator, src, 4096);
    defer testing.allocator.free(rendered);
    try testing.expect(std.mem.indexOf(u8, rendered, "\x1b[1;36mTitle\x1b[0m") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "\x1b[1mbold\x1b[0m") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "\x1b[36mcode\x1b[0m") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "https://example.com") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "• item") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "│ ") != null and std.mem.indexOf(u8, rendered, "quote") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "EVIL") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "\x1b[31m") == null);
    // The only ESC bytes are SGR sequences introduced by the renderer.
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, rendered, i, 0x1b)) |p| {
        try testing.expect(p + 1 < rendered.len and rendered[p + 1] == '[');
        i = p + 2;
    }
}

test "markdown stream flushes partial lines and bounds output" {
    var stream = MarkdownStream.init(testing.allocator);
    defer stream.deinit();
    const first = try stream.feed("hello **wor");
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("", first);
    const second = try stream.feed("ld**\nnext");
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("hello \x1b[1mworld\x1b[0m\n", second);
    const tail = try stream.finish();
    defer testing.allocator.free(tail);
    try testing.expectEqualStrings("next\n", tail);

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
    try testing.expect(std.mem.indexOf(u8, out, "(+2 lines)") != null);
    try testing.expect(std.mem.indexOfScalar(u8, out, 0x1b) == null);
    const one = try foldToolPreview(testing.allocator, "done", 60);
    defer testing.allocator.free(one);
    try testing.expectEqualStrings("done", one);
    const tiny = try foldToolPreview(testing.allocator, "first\nsecond\nthird", 10);
    defer testing.allocator.free(tiny);
    try testing.expect(displayWidth(tiny) <= 10);
}
