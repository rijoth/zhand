//! Dynamic JSON helpers plus Python-compatible JSON formatting for FreeHand files and wire bodies.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("core.zig");

pub const J = std.json.Value;
pub const Obj = std.json.ObjectMap;
pub const Arr = std.json.Array;

pub const Style = enum {
    /// `json.dumps(v)`: `", "` and `": "`, non-ASCII escaped.
    default,
    /// `json.dumps(v, ensure_ascii=False, separators=(",", ":"))`.
    compact,
    /// `json.dumps(v, indent=1, ensure_ascii=False)`.
    indented,
    /// `json.dumps(v, ensure_ascii=False)`.
    unicode,
    /// `json.dumps(v, indent=1)`.
    indented_ascii,
};

pub const null_j: J = .null;

pub fn obj() J {
    return .{ .object = .empty };
}

pub fn arr(a: Allocator) J {
    return .{ .array = Arr.init(a) };
}

pub fn str(s: []const u8) J {
    return .{ .string = s };
}

pub fn int(i: i64) J {
    return .{ .integer = i };
}

pub fn float(f: f64) J {
    return .{ .float = f };
}

pub fn boolean(b: bool) J {
    return .{ .bool = b };
}

pub fn parse(a: Allocator, text: []const u8) !J {
    return std.json.parseFromSliceLeaky(J, a, text, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .use_last,
    });
}

pub fn parseMaybe(a: Allocator, text: []const u8) ?J {
    return parse(a, text) catch null;
}

pub fn get(v: J, key: []const u8) ?J {
    return switch (v) {
        .object => |o| o.get(key),
        else => null,
    };
}

pub fn getPath(v: J, keys: []const []const u8) ?J {
    var cur = v;
    for (keys) |k| {
        cur = get(cur, k) orelse return null;
    }
    return cur;
}

pub fn isObject(v: J) bool {
    return v == .object;
}

pub fn isArray(v: J) bool {
    return v == .array;
}

pub fn isNull(v: J) bool {
    return v == .null;
}

pub fn strOf(v: J) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

pub fn string(v: J, key: []const u8) ?[]const u8 {
    const x = get(v, key) orelse return null;
    return strOf(x);
}

pub fn number(v: J) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        .string => |s| std.fmt.parseFloat(f64, std.mem.trim(u8, s, " \t\r\n")) catch null,
        .bool => |b| if (b) 1.0 else 0.0,
        else => null,
    };
}

pub fn intOf(v: J) i64 {
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        .number_string => |s| std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\r\n"), 10) catch 0,
        .string => |s| std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\r\n"), 10) catch 0,
        .bool => |b| if (b) 1 else 0,
        else => 0,
    };
}

pub fn numberField(v: J, key: []const u8) ?f64 {
    const x = get(v, key) orelse return null;
    return number(x);
}

pub fn intField(v: J, key: []const u8) i64 {
    const x = get(v, key) orelse return 0;
    return intOf(x);
}

pub fn truthy(v: J) bool {
    return switch (v) {
        .null => false,
        .bool => |b| b,
        .integer => |i| i != 0,
        .float => |f| f != 0,
        .number_string => |s| (std.fmt.parseFloat(f64, s) catch 0) != 0,
        .string => |s| s.len != 0,
        .array => |x| x.items.len != 0,
        .object => |o| o.count() != 0,
    };
}

pub fn flag(v: J, key: []const u8, def: bool) bool {
    const x = get(v, key) orelse return def;
    return truthy(x);
}

pub fn put(a: Allocator, target: *J, key: []const u8, value: J) !void {
    if (target.* != .object) target.* = obj();
    try target.object.put(a, key, value);
}

pub fn putStr(a: Allocator, target: *J, key: []const u8, value: []const u8) !void {
    try put(a, target, key, str(value));
}

pub fn putInt(a: Allocator, target: *J, key: []const u8, value: i64) !void {
    try put(a, target, key, int(value));
}

pub fn putFloat(a: Allocator, target: *J, key: []const u8, value: f64) !void {
    try put(a, target, key, float(value));
}

pub fn putBool(a: Allocator, target: *J, key: []const u8, value: bool) !void {
    try put(a, target, key, boolean(value));
}

pub fn putNull(a: Allocator, target: *J, key: []const u8) !void {
    try put(a, target, key, null_j);
}

pub fn remove(target: *J, key: []const u8) bool {
    if (target.* != .object) return false;
    return target.object.orderedRemove(key);
}

pub fn append(target: *J, value: J) !void {
    if (target.* != .array) return error.NotArray;
    try target.array.append(value);
}

pub fn clone(a: Allocator, v: J) Allocator.Error!J {
    return switch (v) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .number_string => |s| .{ .number_string = try a.dupe(u8, s) },
        .string => |s| .{ .string = try a.dupe(u8, s) },
        .array => |xs| blk: {
            var out = arr(a);
            for (xs.items) |x| try out.array.append(try clone(a, x));
            break :blk out;
        },
        .object => |o| blk: {
            var out = obj();
            var it = o.iterator();
            while (it.next()) |e| {
                try out.object.put(a, try a.dupe(u8, e.key_ptr.*), try clone(a, e.value_ptr.*));
            }
            break :blk out;
        },
    };
}

// ---- Python-compatible formatting --------------------------------------------------------------------------- //

pub fn dumps(a: Allocator, v: J, style: Style) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    try writeValue(&aw.writer, v, style, 0);
    return a.dupe(u8, aw.written());
}

pub fn default(a: Allocator, v: J) ![]u8 {
    return dumps(a, v, .default);
}

pub fn compact(a: Allocator, v: J) ![]u8 {
    return dumps(a, v, .compact);
}

pub fn indented(a: Allocator, v: J) ![]u8 {
    return dumps(a, v, .indented);
}

pub fn indentedAscii(a: Allocator, v: J) ![]u8 {
    return dumps(a, v, .indented_ascii);
}

pub fn unicode(a: Allocator, v: J) ![]u8 {
    return dumps(a, v, .unicode);
}

fn asciiOnly(style: Style) bool {
    return style == .default or style == .indented_ascii;
}

fn indents(style: Style) bool {
    return style == .indented or style == .indented_ascii;
}

fn itemSeparator(style: Style) []const u8 {
    return switch (style) {
        .default, .unicode => ", ",
        .compact, .indented, .indented_ascii => ",",
    };
}

fn newline(w: *std.Io.Writer, style: Style, depth: usize) !void {
    if (!indents(style)) return;
    try w.writeByte('\n');
    var i: usize = 0;
    while (i < depth) : (i += 1) try w.writeByte(' ');
}

fn writeValue(w: *std.Io.Writer, v: J, style: Style, depth: usize) !void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| try writeFloat(w, f),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try writeString(w, s, asciiOnly(style)),
        .array => |items| {
            if (items.items.len == 0) {
                try w.writeAll("[]");
                return;
            }
            try w.writeByte('[');
            for (items.items, 0..) |item, i| {
                if (i > 0) try w.writeAll(itemSeparator(style));
                try newline(w, style, depth + 1);
                try writeValue(w, item, style, depth + 1);
            }
            try newline(w, style, depth);
            try w.writeByte(']');
        },
        .object => |o| {
            if (o.count() == 0) {
                try w.writeAll("{}");
                return;
            }
            try w.writeByte('{');
            var it = o.iterator();
            var i: usize = 0;
            while (it.next()) |e| : (i += 1) {
                if (i > 0) try w.writeAll(itemSeparator(style));
                try newline(w, style, depth + 1);
                try writeString(w, e.key_ptr.*, asciiOnly(style));
                try w.writeAll(if (style == .compact) ":" else ": ");
                try writeValue(w, e.value_ptr.*, style, depth + 1);
            }
            try newline(w, style, depth);
            try w.writeByte('}');
        },
    }
}

fn writeString(w: *std.Io.Writer, s: []const u8, ascii: bool) !void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < s.len) {
        const step = core.utf8Step(s[i..]);
        const c: u21 = step.cp orelse 0xfffd;
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            else => {
                if (c < 0x20) {
                    try w.print("\\u{x:0>4}", .{c});
                } else if (ascii and !(c >= 0x20 and c <= 0x7e)) {
                    if (c <= 0xffff) {
                        try w.print("\\u{x:0>4}", .{c});
                    } else {
                        const cp = c - 0x10000;
                        const hi: u16 = @intCast(0xD800 + (cp >> 10));
                        const lo: u16 = @intCast(0xDC00 + (cp & 0x3FF));
                        try w.print("\\u{x:0>4}\\u{x:0>4}", .{ hi, lo });
                    }
                } else {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(c, &buf) catch 0;
                    try w.writeAll(buf[0..n]);
                }
            },
        }
        i += step.len;
    }
    try w.writeByte('"');
}

/// Python's repr(float): shortest round-tripping digits, positional or exponent notation.
pub fn writeFloat(w: *std.Io.Writer, f: f64) !void {
    if (std.math.isNan(f)) return w.writeAll("NaN");
    if (std.math.isInf(f)) return w.writeAll(if (f < 0) "-Infinity" else "Infinity");
    if (f == 0) return w.writeAll(if (std.math.signbit(f)) "-0.0" else "0.0");
    const neg = f < 0;
    const x = @abs(f);
    var buf: [64]u8 = undefined;
    // Shortest round-trip scientific form, then convert to Python's rules.
    const sci = std.fmt.bufPrint(&buf, "{e}", .{x}) catch return w.writeAll("0.0");
    // Parse mantissa and exponent.
    const exp_i = std.mem.indexOfScalar(u8, sci, 'e') orelse return w.writeAll(sci);
    const mant = sci[0..exp_i];
    const exp = std.fmt.parseInt(i32, sci[exp_i + 1 ..], 10) catch 0;
    // Digits of the mantissa without the decimal point.
    var digits_buf: [64]u8 = undefined;
    var dlen: usize = 0;
    for (mant) |c| {
        if (c >= '0' and c <= '9') {
            digits_buf[dlen] = c;
            dlen += 1;
        }
    }
    while (dlen > 1 and digits_buf[dlen - 1] == '0') dlen -= 1;
    const digits = digits_buf[0..dlen];
    if (neg) try w.writeByte('-');
    // Python uses scientific notation when exp < -4 or exp >= 16.
    if (exp < -4 or exp >= 16) {
        try w.writeByte(digits[0]);
        if (dlen > 1) {
            try w.writeByte('.');
            try w.writeAll(digits[1..]);
        }
        try w.print("e{c}{d:0>2}", .{ if (exp < 0) @as(u8, '-') else @as(u8, '+'), @as(u32, @intCast(if (exp < 0) -exp else exp)) });
    } else if (exp < 0) {
        try w.writeAll("0.");
        var z: i32 = -1;
        while (z > exp) : (z -= 1) try w.writeByte('0');
        try w.writeAll(digits);
    } else {
        const int_digits: usize = @intCast(exp + 1);
        if (int_digits >= dlen) {
            try w.writeAll(digits);
            var z: usize = dlen;
            while (z < int_digits) : (z += 1) try w.writeByte('0');
            try w.writeAll(".0");
        } else {
            try w.writeAll(digits[0..int_digits]);
            try w.writeByte('.');
            try w.writeAll(digits[int_digits..]);
        }
    }
}

pub fn floatRepr(a: Allocator, f: f64) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    try writeFloat(&aw.writer, f);
    return a.dupe(u8, aw.written());
}

/// Python's `fmt_g` used in a few human-facing messages.
pub fn fmtG(a: Allocator, x: f64) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    const ax = @abs(x);
    if (ax != 0 and (ax < 0.0001 or ax >= 1_000_000)) {
        var buf: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{e}", .{x}) catch "0";
        try aw.writer.writeAll(s);
    } else {
        const text = try dumps(a, float(x), .unicode);
        defer a.free(text);
        const trimmed = if (std.mem.endsWith(u8, text, ".0")) text[0 .. text.len - 2] else text;
        try aw.writer.writeAll(trimmed);
    }
    return a.dupe(u8, aw.written());
}

/// Python `round(x, n)` for floats.
pub fn round(x: f64, n: u8) f64 {
    const p = std.math.pow(f64, 10, @floatFromInt(n));
    return @round(x * p) / p;
}

/// Python `str()` of a scalar read from a config file.
pub fn pyStr(a: Allocator, v: J) ![]u8 {
    return switch (v) {
        .string => |s| a.dupe(u8, s),
        .null => a.dupe(u8, "None"),
        .bool => |b| a.dupe(u8, if (b) "True" else "False"),
        else => dumps(a, v, .default),
    };
}

pub fn pyRepr(a: Allocator, s: []const u8) ![]u8 {
    const quote: u8 = if (std.mem.indexOfScalar(u8, s, '\'') != null and std.mem.indexOfScalar(u8, s, '"') == null) '"' else '\'';
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeByte(quote);
    for (s) |c| {
        switch (c) {
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (c == quote) {
                    try w.writeByte('\\');
                    try w.writeByte(c);
                } else if (c < 0x20 or c == 0x7f) {
                    try w.print("\\x{x:0>2}", .{c});
                } else {
                    try w.writeByte(c);
                }
            },
        }
    }
    try w.writeByte(quote);
    return a.dupe(u8, aw.written());
}
