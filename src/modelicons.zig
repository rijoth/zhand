//! Brand icons for model names in the browser interface: a model's family or maker before its name, using the
//! bundled index and SVG set (web/model-icons.json). No network access at run time.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;

const BUNDLED = @embedFile("web/model-icons.json");
var cache_mutex: Io.Mutex = .init;
var cached: ?J = null;

fn index(io: Io, a: Allocator) J {
    cache_mutex.lock(io) catch return JS.obj();
    defer cache_mutex.unlock(io);
    if (cached) |v| {
        _ = a;
        return v;
    }
    const parsed = JS.parseMaybe(std.heap.page_allocator, BUNDLED) orelse JS.obj();
    cached = parsed;
    return parsed;
}

fn norm(a: Allocator, name: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var dash = true;
    for (name) |raw| {
        const c = std.ascii.toLower(raw);
        const keep = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9');
        if (keep) {
            out.append(a, c) catch return "";
            dash = false;
        } else if (!dash) {
            out.append(a, '-') catch return "";
            dash = true;
        }
    }
    if (out.items.len > 0 and out.items[out.items.len - 1] == '-') _ = out.pop();
    return out.toOwnedSlice(a) catch "";
}

fn isDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn datedSuffixLen(s: []const u8) usize {
    const parts = [_][]const u8{ "-latest", "-preview", "-free", "-thinking", "-exp" };
    for (parts) |p| if (std.mem.endsWith(u8, s, p)) return p.len;
    if (s.len >= 5 and s[s.len - 5] == '-' and isDigits(s[s.len - 4 ..])) return 5;
    if (s.len >= 9 and s[s.len - 9] == '-' and isDigits(s[s.len - 8 ..])) return 9;
    if (s.len >= 11 and s[s.len - 11] == '-') {
        const tail = s[s.len - 10 ..];
        if (tail[4] == '-' and tail[7] == '-' and isDigits(tail[0..4]) and isDigits(tail[5..7]) and isDigits(tail[8..10])) return 11;
    }
    return 0;
}

/// A model's own name without the date, "latest" or ":free" suffix.
pub fn base(a: Allocator, name: []const u8) []const u8 {
    const last = if (std.mem.lastIndexOfScalar(u8, name, '/')) |i| name[i + 1 ..] else name;
    const colon = std.mem.indexOfScalar(u8, last, ':') orelse last.len;
    const mut = std.mem.trimStart(u8, last[0..colon], "~");
    var current = norm(a, mut);
    while (true) {
        const n = datedSuffixLen(current);
        if (n == 0) break;
        current = current[0 .. current.len - n];
    }
    return current;
}

fn withoutTrailingDigits(a: Allocator, word: []const u8) []const u8 {
    var end = word.len;
    while (end > 0 and std.ascii.isDigit(word[end - 1])) end -= 1;
    return a.dupe(u8, word[0..end]) catch word;
}

fn iconNamePresent(data: J, name: []const u8) bool {
    const icons = JS.get(data, "icons") orelse return false;
    if (icons != .array) return false;
    for (icons.array.items) |v| {
        if (v == .string and std.mem.eql(u8, v.string, name)) return true;
    }
    return false;
}

fn hasThreeLetters(s: []const u8) bool {
    var run: usize = 0;
    for (s) |c| {
        if (c >= 'a' and c <= 'z') {
            run += 1;
            if (run >= 3) return true;
        } else run = 0;
    }
    return false;
}

fn hasTwoLetters(s: []const u8) bool {
    var run: usize = 0;
    for (s) |c| {
        if (c >= 'a' and c <= 'z') {
            run += 1;
            if (run >= 2) return true;
        } else run = 0;
    }
    return false;
}

fn brand(a: Allocator, word_in: []const u8, data: J, loose: bool) []const u8 {
    const word = norm(a, word_in);
    if (word.len == 0) return "";
    var tries: std.ArrayList([]const u8) = .empty;
    tries.append(a, word) catch return "";
    tries.append(a, withoutTrailingDigits(a, word)) catch {};
    var joined: std.ArrayList(u8) = .empty;
    for (word) |c| if (c != '-') joined.append(a, c) catch {};
    tries.append(a, joined.items) catch {};
    if (std.mem.indexOfScalar(u8, word, '-')) |i| tries.append(a, word[0..i]) catch {};
    const initial_len = tries.items.len;
    for (tries.items[0..initial_len]) |t| {
        if (std.mem.endsWith(u8, t, "ai") and t.len > 4) tries.append(a, t[0 .. t.len - 2]) catch {};
    }
    for (tries.items, 0..) |t, i| {
        if (t.len == 0) continue;
        var seen = false;
        for (tries.items[0..i]) |prev| if (std.mem.eql(u8, prev, t)) {
            seen = true;
            break;
        };
        if (seen) continue;
        const color = std.fmt.allocPrint(a, "{s}-color", .{t}) catch continue;
        if (iconNamePresent(data, color)) return color;
        if (iconNamePresent(data, t)) return t;
    }
    if (loose and word.len >= 4) {
        var prefix: std.ArrayList(u8) = .empty;
        for (word) |c| if (c != '-') prefix.append(a, c) catch {};
        const icons = JS.get(data, "icons") orelse return "";
        if (icons != .array) return "";
        var first: []const u8 = "";
        for (icons.array.items) |v| {
            if (v != .string or v.string.len < prefix.items.len) continue;
            if (!std.mem.startsWith(u8, v.string, prefix.items)) continue;
            if (std.mem.endsWith(u8, v.string, "-color")) return v.string;
            if (first.len == 0 or std.mem.lessThan(u8, v.string, first)) first = v.string;
        }
        return first;
    }
    return "";
}

fn joinWords(a: Allocator, words: []const []const u8, start: usize, end: usize) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (words[start..end], 0..) |w, i| {
        if (i > 0) out.append(a, '-') catch {};
        out.appendSlice(a, w) catch {};
    }
    return out.toOwnedSlice(a) catch "";
}

/// The icon's name for a model's name, or "" when neither the catalog nor the icon set knows it.
pub fn iconFor(a: Allocator, model: []const u8, data_in: J) []const u8 {
    if (model.len == 0 or data_in != .object) return "";
    const icons = JS.get(data_in, "icons") orelse return "";
    if (icons != .array or icons.array.items.len == 0) return "";
    const empty = JS.obj();
    const models = switch (JS.get(data_in, "models") orelse empty) {
        .object => |o| o,
        else => empty.object,
    };
    const families = switch (JS.get(data_in, "families") orelse empty) {
        .object => |o| o,
        else => empty.object,
    };
    const family_of = switch (JS.get(data_in, "family_of") orelse empty) {
        .object => |o| o,
        else => empty.object,
    };
    const heads = switch (JS.get(data_in, "heads") orelse empty) {
        .array => |arr| arr,
        else => JS.Arr.init(a),
    };
    // Gateway prefixes before the model name are hints when the catalog does not know the name.
    var hints: std.ArrayList([]const u8) = .empty;
    var segs = std.mem.splitScalar(u8, model, '/');
    var prev: ?[]const u8 = null;
    while (segs.next()) |seg| {
        if (prev) |p| hints.append(a, norm(a, p)) catch {};
        prev = seg;
    }
    const based = base(a, model);
    var words: std.ArrayList([]const u8) = .empty;
    var wit = std.mem.splitScalar(u8, based, '-');
    while (wit.next()) |w| if (w.len != 0) words.append(a, w) catch {};
    var found_at: ?usize = null;
    var maker: []const u8 = "";
    var family: []const u8 = "";
    var i: usize = 0;
    while (i < words.items.len) : (i += 1) {
        const tail = joinWords(a, words.items, i, words.items.len);
        if (models.get(tail)) |mv| if (mv == .string) {
            found_at = i;
            maker = mv.string;
            family = if (family_of.get(tail)) |fv| (if (fv == .string) fv.string else "") else "";
            break;
        };
        var found_family = false;
        var j: usize = @min(words.items.len, i + 3);
        while (j > i) : (j -= 1) {
            const cand = joinWords(a, words.items, i, j);
            if (families.get(cand) != null) {
                found_at = i;
                maker = if (families.get(cand)) |fv| (if (fv == .string) fv.string else "") else "";
                family = cand;
                found_family = true;
                break;
            }
        }
        if (found_family) break;
    }
    var named: std.ArrayList([]const u8) = .empty;
    for (words.items) |w| {
        const tw = withoutTrailingDigits(a, w);
        var hit = false;
        for (heads.items) |hv| if (hv == .string and std.mem.eql(u8, hv.string, tw)) {
            hit = true;
            break;
        };
        if (hit) named.append(a, w) catch {};
    }
    if (found_at == null) {
        for (named.items) |w| if (hasThreeLetters(w)) {
            const got = brand(a, w, data_in, false);
            if (got.len != 0) return got;
        };
        for (words.items) |w| if (hasThreeLetters(w)) {
            const got = brand(a, w, data_in, false);
            if (got.len != 0) return got;
        };
        for (hints.items) |h| {
            const got = brand(a, h, data_in, false);
            if (got.len != 0) return got;
        }
        return "";
    }
    const at = found_at.?;
    const family_head = if (std.mem.indexOfScalar(u8, family, '-')) |ci| family[0..ci] else family;
    const family_maker = if (families.get(family)) |fv| (if (fv == .string) fv.string else "") else "";
    const candidates = [_]struct { word: []const u8, loose: bool }{
        .{ .word = if (at < words.items.len) words.items[at] else "", .loose = false },
    };
    var cands: std.ArrayList(struct { word: []const u8, loose: bool }) = .empty;
    cands.append(a, .{ .word = if (at < words.items.len) words.items[at] else "", .loose = false }) catch {};
    for (named.items) |w| cands.append(a, .{ .word = w, .loose = false }) catch {};
    cands.append(a, .{ .word = family_head, .loose = false }) catch {};
    cands.append(a, .{ .word = family_maker, .loose = true }) catch {};
    cands.append(a, .{ .word = maker, .loose = true }) catch {};
    for (hints.items) |h| cands.append(a, .{ .word = h, .loose = true }) catch {};
    _ = candidates;
    for (cands.items) |cand| {
        if (cand.word.len != 0 and hasTwoLetters(cand.word)) {
            const got = brand(a, cand.word, data_in, cand.loose);
            if (got.len != 0) return got;
        }
    }
    return "";
}

pub fn iconsFor(io: Io, a: Allocator, names: []const []const u8) J {
    const idx = index(io, a);
    var out = JS.obj();
    const count = @min(names.len, 1000);
    for (names[0..count]) |n| {
        if (n.len == 0) continue;
        const icon = iconFor(a, n, idx);
        JS.putStr(a, &out, a.dupe(u8, n) catch continue, icon) catch {};
    }
    return out;
}

fn validSlug(s: []const u8) bool {
    if (s.len == 0 or s.len > 61) return false;
    if (!std.ascii.isLower(s[0]) and !std.ascii.isDigit(s[0])) return false;
    for (s[1..]) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

/// The bundled SVG for an icon slug, only for lowercase slug-shaped names.
pub fn svg(io: Io, a: Allocator, slug: []const u8) ?[]const u8 {
    if (!validSlug(slug)) return null;
    const idx = index(io, a);
    const svgs = JS.get(idx, "svg") orelse return null;
    if (svgs != .object) return null;
    const body = svgs.object.get(slug) orelse return null;
    if (body != .string) return null;
    if (!std.mem.startsWith(u8, body.string, "<svg")) return null;
    return body.string;
}

test "model icons map model names to family or maker and validate slugs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    try std.testing.expectEqualStrings("claude-opus-4-5", norm(a, "Claude_Opus-4.5"));
    try std.testing.expectEqualStrings("claude-sonnet-4-5", base(a, "openrouter/~anthropic/claude-sonnet-4-5-20250929-latest:free"));
    const names = [_][]const u8{ "claude-opus-4-5", "gpt-6.1-codex", "totally-unknown-model", "" };
    const got = iconsFor(io, a, &names);
    try std.testing.expectEqualStrings("claude-color", JS.string(got, "claude-opus-4-5").?);
    try std.testing.expectEqualStrings("openai", JS.string(got, "gpt-6.1-codex").?);
    try std.testing.expectEqualStrings("", JS.string(got, "totally-unknown-model").?);
    try std.testing.expect(svg(io, a, "claude-color") != null);
    try std.testing.expect(svg(io, a, "../auth") == null);
    try std.testing.expect(svg(io, a, "Claude-color") == null);
}
