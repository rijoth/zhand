//! A session's history from its journal: Markdown and HTML exports.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const fsutil = @import("fsutil.zig");
const core = @import("core.zig");
const session = @import("session.zig");
const markdown = @import("markdown.zig");
const tracecmd = @import("tracecmd.zig");

const MAX_OUTPUT_LINES: usize = 400;
const OLD_TEXT_CUT: usize = 4000;
const OLD_ARGS_CUT: usize = 3000;
const CSS = @embedFile("export.css");

pub fn splitlines(a: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        var step: usize = 1;
        var is_break = c == '\n' or c == '\r' or c == 0x0b or c == 0x0c or c == 0x1c or c == 0x1d or c == 0x1e;
        if (!is_break and i + 1 < text.len and c == 0xc2 and text[i + 1] == 0x85) {
            is_break = true;
            step = 2;
        } else if (!is_break and i + 2 < text.len and c == 0xe2 and text[i + 1] == 0x80 and (text[i + 2] == 0xa8 or text[i + 2] == 0xa9)) {
            is_break = true;
            step = 3;
        }
        if (is_break) {
            try out.append(a, text[start..i]);
            if (c == '\r' and i + 1 < text.len and text[i + 1] == '\n') step = 2;
            i += step;
            start = i;
            continue;
        }
        i += 1;
    }
    if (start < text.len) try out.append(a, text[start..]);
    return out.toOwnedSlice(a);
}

/// Rust's `String::from_utf8_lossy`: invalid byte sequences become U+FFFD so old or damaged
/// journals can still be exported without ever aborting the export.
pub fn lossyDup(a: Allocator, bytes: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return a.dupe(u8, bytes);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var i: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            try out.appendSlice(a, "\xef\xbf\xbd");
            i += 1;
            continue;
        };
        if (i + n > bytes.len) {
            try out.appendSlice(a, "\xef\xbf\xbd");
            i += 1;
            continue;
        }
        if (std.unicode.utf8Decode(bytes[i .. i + n])) |_| {
            try out.appendSlice(a, bytes[i .. i + n]);
            i += n;
        } else |_| {
            try out.appendSlice(a, "\xef\xbf\xbd");
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

fn readLossy(io: Io, a: Allocator, path: []const u8) ?[]u8 {
    const raw = fsutil.readFileNoLimit(io, a, path) orelse return null;
    defer a.free(raw);
    return lossyDup(a, raw) catch null;
}

pub fn pystr(a: Allocator, v: J) ![]const u8 {
    return switch (v) {
        .null => "None",
        .bool => |b| if (b) "True" else "False",
        .string => |s| s,
        .integer, .float, .number_string => JS.default(a, v),
        else => JS.default(a, v),
    };
}

fn pystrOrEmpty(a: Allocator, v: J) ![]const u8 {
    return if (JS.truthy(v)) pystr(a, v) else "";
}

fn pystrOrNone(a: Allocator, v: J) ![]const u8 {
    return if (v == .null) "" else pystr(a, v);
}

pub fn journal(io: Io, a: Allocator, dir: []const u8) []J {
    const raw = readLossy(io, a, std.fs.path.join(a, &.{ dir, "log", "journal.jsonl" }) catch return &.{}) orelse return &.{};
    var out: std.ArrayList(J) = .empty;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (JS.parseMaybe(a, trimmed)) |v| out.append(a, v) catch {};
    }
    return out.toOwnedSlice(a) catch &.{};
}

fn charPrefix(text: []const u8, n: usize) []const u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len and count < n) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        i = @min(i + len, text.len);
        count += 1;
    }
    return text[0..i];
}

pub fn callArgs(a: Allocator, raw: []const u8, known: *const std.StringHashMapUnmanaged(J)) !J {
    const source = if (raw.len == 0) "{}" else raw;
    if (JS.parseMaybe(a, source)) |parsed| {
        return if (parsed == .object) parsed else JS.obj();
    }
    if (known.get(raw)) |args| {
        return if (args == .object) try JS.clone(a, args) else JS.obj();
    }
    if (std.mem.startsWith(u8, raw, "{\"")) {
        const rest = raw[2..];
        var name_len: usize = 0;
        while (name_len < rest.len and (std.ascii.isAlphanumeric(rest[name_len]) or rest[name_len] == '_')) name_len += 1;
        if (name_len > 0 and std.mem.startsWith(u8, rest[name_len..], "\": \"")) {
            const body = rest[name_len + 4 ..];
            const total_chars = std.unicode.utf8CountCodepoints(body) catch body.len;
            var cut: usize = 0;
            while (cut < 8) : (cut += 1) {
                if (total_chars < cut) break;
                const keep = total_chars - cut;
                const prefix = charPrefix(body, keep);
                const quoted = try std.fmt.allocPrint(a, "\"{s}\"", .{prefix});
                if (JS.parseMaybe(a, quoted)) |parsed| {
                    var args = JS.obj();
                    try JS.putStr(a, &args, rest[0..name_len], JS.strOf(parsed) orelse prefix);
                    try JS.putBool(a, &args, "_partial", true);
                    return args;
                }
            }
        }
    }
    var args = JS.obj();
    try JS.putStr(a, &args, "_truncated", raw);
    return args;
}

pub fn userText(a: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, text, "<context>")) {
        const after = text["<context>".len..];
        if (std.mem.indexOf(u8, after, "</context>")) |i| return a.dupe(u8, std.mem.trim(u8, after[i + "</context>".len ..], " \t\r\n"));
        return "";
    }
    return a.dupe(u8, std.mem.trim(u8, text, " \t\r\n"));
}

pub fn knownCalls(io: Io, a: Allocator, dir: []const u8) std.StringHashMapUnmanaged(J) {
    var out: std.StringHashMapUnmanaged(J) = .empty;
    const data = fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, "transcript.json" }) catch return out) orelse return out;
    const items: J = if (data == .object) (JS.get(data, "items") orelse return out) else data;
    if (items != .array) return out;
    for (items.array.items) |item| {
        if (std.mem.eql(u8, JS.string(item, "role") orelse "", "assistant")) {
            if (JS.get(item, "content")) |content| if (content == .array) {
                var text: std.ArrayList(u8) = .empty;
                defer text.deinit(a);
                for (content.array.items) |c| {
                    if (c == .object) {
                        const part = pystrOrEmpty(a, JS.get(c, "text") orelse .null) catch continue;
                        text.appendSlice(a, part) catch {};
                    }
                }
                if (compactionLen(text.items) > OLD_TEXT_CUT) {
                    const key = std.fmt.allocPrint(a, "text:{s}", .{charPrefix(text.items, OLD_TEXT_CUT)}) catch continue;
                    out.put(a, key, JS.str(text.items)) catch {};
                }
            };
        }
        if (JS.string(item, "arguments")) |raw| {
            const parsed = JS.parseMaybe(a, raw);
            if (parsed != null and parsed.? == .object) {
                const def = JS.default(a, parsed.?) catch continue;
                const key = a.dupe(u8, charPrefix(def, OLD_ARGS_CUT)) catch continue;
                out.put(a, key, parsed.?) catch {};
            }
        }
    }
    return out;
}

fn compactionLen(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

pub const ToolEntry = struct {
    kind: []const u8,
    args: J,
    result: ?J = null,
};

pub const Entry = union(enum) {
    user: struct { text: []const u8, queued: bool, images: usize },
    shared: []const u8,
    assistant: []const u8,
    tool: ToolEntry,
    finish: struct { summary: []const u8, partial: bool },
    edit: J,
    compaction: J,
    interrupt,
    refusal,
};

fn isUserStart(e: Entry) bool {
    return e == .user and !e.user.queued;
}

const Raw = union(enum) { entry: Entry, rewind: usize };

pub fn timeline(io: Io, a: Allocator, dir: []const u8) []Entry {
    const known = knownCalls(io, a, dir);
    var raw: std.ArrayList(Raw) = .empty;
    defer raw.deinit(a);
    var pending: ?ToolEntry = null;
    for (journal(io, a, dir)) |ev| {
        const kind = JS.string(ev, "kind") orelse "";
        if (std.mem.eql(u8, kind, "user") or std.mem.eql(u8, kind, "interrupt") or std.mem.eql(u8, kind, "assistant") or std.mem.eql(u8, kind, "rewind")) {
            if (pending) |p| {
                raw.append(a, .{ .entry = .{ .tool = p } }) catch {};
                pending = null;
            }
        }
        if (std.mem.eql(u8, kind, "user")) {
            const text_v = JS.get(ev, "text") orelse .null;
            const text = if (text_v == .null) "" else (pystr(a, text_v) catch "");
            if (JS.truthy(JS.get(ev, "context_only") orelse .null)) {
                raw.append(a, .{ .entry = .{ .shared = text } }) catch {};
            } else {
                raw.append(a, .{ .entry = .{ .user = .{
                    .text = userText(a, text) catch text,
                    .queued = JS.truthy(JS.get(ev, "queued") orelse .null),
                    .images = @intCast(@max(JS.intField(ev, "images"), 0)),
                } } }) catch {};
            }
        } else if (std.mem.eql(u8, kind, "assistant")) {
            const text_v = JS.get(ev, "text") orelse .null;
            var text: []const u8 = if (text_v == .null) "" else (pystr(a, text_v) catch "");
            if (compactionLen(text) == OLD_TEXT_CUT) {
                const key = std.fmt.allocPrint(a, "text:{s}", .{text}) catch "";
                if (known.get(key)) |kv| if (kv == .string) {
                    text = kv.string;
                };
            }
            raw.append(a, .{ .entry = .{ .assistant = text } }) catch {};
        } else if (std.mem.eql(u8, kind, "tool_call")) {
            const args = callArgs(a, JS.string(ev, "args") orelse "", &known) catch JS.obj();
            if (pending) |p| {
                raw.append(a, .{ .entry = .{ .tool = p } }) catch {};
                pending = null;
            }
            if (JS.string(ev, "tool")) |tool| {
                if (std.mem.eql(u8, tool, "finish")) {
                    const summary = if (JS.get(args, "summary")) |s| (pystr(a, s) catch "") else "";
                    raw.append(a, .{ .entry = .{ .finish = .{ .summary = summary, .partial = JS.truthy(JS.get(args, "_partial") orelse .null) } } }) catch {};
                } else {
                    pending = .{ .kind = tool, .args = args, .result = null };
                }
            }
        } else if (std.mem.eql(u8, kind, "tool_result")) {
            if (pending) |*p| {
                if (JS.string(ev, "tool") != null and std.mem.eql(u8, p.kind, JS.string(ev, "tool").?)) {
                    p.result = ev;
                    raw.append(a, .{ .entry = .{ .tool = p.* } }) catch {};
                    pending = null;
                }
            }
        } else if (std.mem.eql(u8, kind, "transcript_edit")) {
            var o = JS.obj();
            JS.putBool(a, &o, "you", JS.string(ev, "when") != null and std.mem.eql(u8, JS.string(ev, "when").?, "between turns")) catch {};
            JS.put(a, &o, "before", JS.get(ev, "items_before") orelse .null) catch {};
            JS.put(a, &o, "after", JS.get(ev, "items_after") orelse .null) catch {};
            JS.put(a, &o, "tokens_before", JS.get(ev, "tokens_before") orelse .null) catch {};
            JS.put(a, &o, "tokens_after_est", JS.get(ev, "tokens_after_est") orelse .null) catch {};
            JS.put(a, &o, "images_before", JS.get(ev, "images_before") orelse .null) catch {};
            JS.put(a, &o, "images_after", JS.get(ev, "images_after") orelse .null) catch {};
            JS.put(a, &o, "viewed", JS.get(ev, "viewed") orelse .null) catch {};
            raw.append(a, .{ .entry = .{ .edit = o } }) catch {};
        } else if (std.mem.eql(u8, kind, "compaction") or std.mem.eql(u8, kind, "compaction_failed")) {
            var o = JS.obj();
            JS.put(a, &o, "tokens_before", JS.get(ev, "tokens_before") orelse .null) catch {};
            JS.put(a, &o, "estimated_tokens_after", JS.get(ev, "estimated_tokens_after") orelse .null) catch {};
            JS.put(a, &o, "error", JS.get(ev, "error") orelse .null) catch {};
            raw.append(a, .{ .entry = .{ .compaction = o } }) catch {};
        } else if (std.mem.eql(u8, kind, "interrupt")) {
            raw.append(a, .{ .entry = .interrupt }) catch {};
        } else if (std.mem.eql(u8, kind, "rewind")) {
            raw.append(a, .{ .rewind = @intCast(@max(JS.intField(ev, "users"), 0)) }) catch {};
        } else if (std.mem.eql(u8, kind, "refusal")) {
            raw.append(a, .{ .entry = .refusal }) catch {};
        }
    }
    if (pending) |p| raw.append(a, .{ .entry = .{ .tool = p } }) catch {};
    var out: std.ArrayList(Entry) = .empty;
    defer out.deinit(a);
    for (raw.items) |item| {
        switch (item) {
            .entry => |e| out.append(a, e) catch {},
            .rewind => |n| {
                var starts: std.ArrayList(usize) = .empty;
                defer starts.deinit(a);
                for (out.items, 0..) |e, i| if (isUserStart(e)) starts.append(a, i) catch {};
                if (n < starts.items.len) out.shrinkRetainingCapacity(starts.items[n]) else out.clearRetainingCapacity();
            },
        }
    }
    return out.toOwnedSlice(a) catch &.{};
}

pub fn bashOutput(io: Io, a: Allocator, entry: *const ToolEntry) []const u8 {
    const result = entry.result orelse return "";
    const path = pystr(a, JS.get(result, "output") orelse .null) catch return "";
    const text = readLossy(io, a, path) orelse return "";
    if (JS.string(entry.args, "command")) |cmd| {
        const prefix = std.fmt.allocPrint(a, "$ {s}\n", .{cmd}) catch "";
        if (std.mem.startsWith(u8, text, prefix)) return text[prefix.len..];
    }
    if (std.mem.indexOfScalar(u8, text, '\n')) |i| return text[i + 1 ..];
    return text;
}

fn storedImages(io: Io, a: Allocator, dir: []const u8) [][]const u8 {
    const images_dir = std.fs.path.join(a, &.{ dir, "images" }) catch return &.{};
    var d = Io.Dir.cwd().openDir(io, images_dir, .{ .iterate = true }) catch return &.{};
    defer d.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .directory) continue;
        out.append(a, std.fs.path.join(a, &.{ images_dir, entry.name }) catch continue) catch {};
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return out.toOwnedSlice(a) catch &.{};
}

pub fn imageMime(data: []const u8) []const u8 {
    if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (std.mem.startsWith(u8, data, "\xff\xd8\xff")) return "image/jpeg";
    if (std.mem.startsWith(u8, data, "GIF87a") or std.mem.startsWith(u8, data, "GIF89a")) return "image/gif";
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) return "image/webp";
    return "";
}

fn esc(a: Allocator, text: []const u8) ![]u8 {
    const e = try markdown.escape(a, text);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    for (e) |c| {
        if (c == '\'') try out.appendSlice(a, "&#x27;") else try out.append(a, c);
    }
    return out.toOwnedSlice(a);
}

fn imgTag(io: Io, a: Allocator, path: []const u8) []const u8 {
    const data = fsutil.readFileNoLimit(io, a, path) orelse return "";
    const mime = imageMime(data);
    if (mime.len == 0 or data.len > 8_000_000) return "";
    const b64_size = std.base64.standard.Encoder.calcSize(data.len);
    const b64 = a.alloc(u8, b64_size) catch return "";
    _ = std.base64.standard.Encoder.encode(b64, data);
    return std.fmt.allocPrint(a, "<img class=\"att\" alt=\"{s}\" src=\"data:{s};base64,{s}\">", .{ esc(a, std.fs.path.basename(path)) catch "", mime, b64 }) catch "";
}

fn toolBlock(a: Allocator, class: []const u8, name: []const u8, arg: []const u8, side: []const u8, body: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<details class=\"tool {s}\"><summary><span class=\"dot\">●</span><span class=\"name\">{s}</span><span class=\"arg\">{s}</span><span class=\"side\">{s}</span></summary><div class=\"body\">{s}</div></details>", .{ class, try esc(a, name), try esc(a, arg), try esc(a, side), body });
}

fn diffBlock(a: Allocator, patch: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    try out.appendSlice(a, "<div class=\"diff\">");
    for (try splitlines(a, patch)) |line| {
        if (std.mem.eql(u8, line, "*** Begin Patch") or std.mem.eql(u8, line, "*** End Patch")) continue;
        const class: []const u8 = if (std.mem.startsWith(u8, line, "***") or std.mem.startsWith(u8, line, "@@")) "f" else if (std.mem.startsWith(u8, line, "+")) "a" else if (std.mem.startsWith(u8, line, "-")) "d" else "";
        const text = try esc(a, line);
        try out.appendSlice(a, try std.fmt.allocPrint(a, "<div class=\"{s}\">{s}</div>", .{ class, if (text.len == 0) " " else text }));
    }
    try out.appendSlice(a, "</div>");
    return out.toOwnedSlice(a);
}

pub fn kfmt(a: Allocator, n: f64) ![]const u8 {
    if (n >= 1e6) return std.fmt.allocPrint(a, "{d:.1}M", .{n / 1e6});
    if (n >= 1e3) return std.fmt.allocPrint(a, "{d:.1}K", .{n / 1e3});
    return std.fmt.allocPrint(a, "{d}", .{@as(i64, @intFromFloat(n))});
}

pub fn editNote(a: Allocator, d: J) ![]const u8 {
    const t0 = JS.intField(d, "tokens_before");
    var note: []const u8 = undefined;
    const after_v = JS.get(d, "tokens_after_est") orelse .null;
    if (t0 != 0 and after_v != .null) {
        const t1 = JS.number(after_v) orelse 0.0;
        const pct = 100.0 * (t1 - @as(f64, @floatFromInt(t0))) / @as(f64, @floatFromInt(t0));
        note = try std.fmt.allocPrint(a, "{s} → ≈{s} tokens ({s}{d:.0}%)", .{ try kfmt(a, @floatFromInt(t0)), try kfmt(a, t1), if (pct < 0) "-" else "+", @abs(pct) });
    } else {
        note = try std.fmt.allocPrint(a, "{s} → {s} items", .{ try pystr(a, JS.get(d, "before") orelse .null), try pystr(a, JS.get(d, "after") orelse .null) });
    }
    const images = JS.intField(d, "images_after") - JS.intField(d, "images_before");
    if (images != 0) {
        note = try std.fmt.allocPrint(a, "{s} · {s}{d} image{s}", .{ note, if (images < 0) "-" else "+", if (images < 0) -images else images, if (images != 1 and images != -1) "s" else "" });
    }
    return note;
}

pub fn viewedNote(a: Allocator, viewed: J) ![]const u8 {
    var sizes: std.ArrayList([]const u8) = .empty;
    defer sizes.deinit(a);
    if (viewed == .array) {
        for (viewed.array.items) |v| {
            if (JS.truthy(JS.get(v, "w") orelse .null)) {
                try sizes.append(a, try std.fmt.allocPrint(a, "{s}×{s}", .{ try pystr(a, JS.get(v, "w") orelse .null), try pystr(a, JS.get(v, "h") orelse .null) }));
            } else {
                const kb = if (JS.get(v, "kb") == null or JS.get(v, "kb").? == .null) "0" else try pystr(a, JS.get(v, "kb").?);
                try sizes.append(a, try std.fmt.allocPrint(a, "{s} KB", .{kb}));
            }
        }
    }
    var shown: std.ArrayList(u8) = .empty;
    defer shown.deinit(a);
    for (sizes.items, 0..) |s, i| {
        if (i >= 3) break;
        if (i > 0) try shown.appendSlice(a, ", ");
        try shown.appendSlice(a, s);
    }
    if (sizes.items.len > 3) try shown.appendSlice(a, try std.fmt.allocPrint(a, ", +{d}", .{sizes.items.len - 3}));
    return std.fmt.allocPrint(a, "{d} image{s} · {s}", .{ sizes.items.len, if (sizes.items.len != 1) "s" else "", shown.items });
}

pub fn compactionNote(a: Allocator, d: J) ![]const u8 {
    if (JS.truthy(JS.get(d, "error") orelse .null)) {
        return std.fmt.allocPrint(a, "Context compaction skipped: {s}", .{try pystr(a, JS.get(d, "error").?)});
    }
    return std.fmt.allocPrint(a, "Context compacted: {s} → ~{s} tokens; original transcript archived", .{ try tracecmd.thousands(a, JS.intField(d, "tokens_before")), try tracecmd.thousands(a, JS.intField(d, "estimated_tokens_after")) });
}

fn relative(a: Allocator, path: []const u8, cwd: []const u8) ![]const u8 {
    if (!std.fs.path.isAbsolute(path)) return path;
    const base = std.mem.trimEnd(u8, cwd, "/");
    if (base.len == 0) {
        const rest = std.mem.trimStart(u8, path, "/");
        return if (rest.len == 0) "." else try a.dupe(u8, rest);
    }
    if (std.mem.eql(u8, path, base) or std.mem.eql(u8, path, cwd)) return ".";
    if (std.mem.startsWith(u8, path, base) and path.len > base.len and path[base.len] == '/') return try a.dupe(u8, path[base.len + 1 ..]);
    return path;
}

fn metaCount(a: Allocator, meta: J, key: []const u8) ![]const u8 {
    const v = JS.get(meta, key) orelse return "0";
    if (v == .null) return "0";
    return pystr(a, v);
}

pub fn exportHtml(io: Io, a: Allocator, dir: []const u8) ![]u8 {
    const info = try session.info(io, a, dir);
    const dir_name = std.fs.path.basename(dir);
    var title: []const u8 = dir_name;
    var meta: J = JS.obj();
    var cwd_text: []const u8 = "";
    var created: []const u8 = "";
    if (info) |s| {
        if (s.title.len != 0) title = s.title;
        meta = s.meta;
        cwd_text = s.cwd() orelse "";
        if (JS.get(s.data, "created")) |c| created = pystr(a, c) catch "";
    }
    const rel_cwd: []const u8 = if (cwd_text.len == 0) "/" else cwd_text;
    const cfg = fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, "config.json" }) catch "") orelse JS.obj();
    const imgs = storedImages(io, a, dir);
    var img_i: usize = 0;
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);
    for (timeline(io, a, dir)) |entry| {
        switch (entry) {
            .user => |u| {
                var pics: std.ArrayList(u8) = .empty;
                defer pics.deinit(a);
                var n: usize = 0;
                while (n < u.images and img_i < imgs.len) : (n += 1) {
                    try pics.appendSlice(a, imgTag(io, a, imgs[img_i]));
                    img_i += 1;
                }
                const label = if (u.queued) "You · sent while the model worked" else "You";
                try out.append(a, try std.fmt.allocPrint(a, "<div class=\"entry\"><div class=\"label\">{s}</div><div class=\"you\">{s}</div>{s}</div>", .{ label, try esc(a, u.text), pics.items }));
            },
            .shared => |text| try out.append(a, try std.fmt.allocPrint(a, "<div class=\"entry\"><div class=\"label\">You · shared output</div><pre class=\"out\">{s}</pre></div>", .{try esc(a, text)})),
            .assistant => |text| try out.append(a, try std.fmt.allocPrint(a, "<div class=\"entry reply\">{s}</div>", .{try markdown.render(a, text)})),
            .tool => |e| {
                const r: J = e.result orelse .null;
                if (std.mem.eql(u8, e.kind, "bash")) {
                    const command = if (JS.truthy(JS.get(e.args, "command") orelse .null))
                        (pystr(a, JS.get(e.args, "command").?) catch "")
                    else if (JS.truthy(JS.get(e.args, "_truncated") orelse .null))
                        (pystr(a, JS.get(e.args, "_truncated").?) catch "")
                    else
                        "";
                    const ok = (JS.get(r, "exit_code") != null and JS.intField(r, "exit_code") == 0) and !JS.truthy(JS.get(r, "killed") orelse .null);
                    const side: []const u8 = if (e.result == null) "interrupted" else blk: {
                        const head: []const u8 = if (JS.truthy(JS.get(r, "killed") orelse .null)) "killed (timeout)" else try std.fmt.allocPrint(a, "exit {s}", .{try pystr(a, JS.get(r, "exit_code") orelse .null)});
                        if (JS.get(r, "duration_s") == null or JS.get(r, "duration_s").? == .null) break :blk head;
                        break :blk try std.fmt.allocPrint(a, "{s} · {s}s", .{ head, try pystr(a, JS.get(r, "duration_s").?) });
                    };
                    const output = bashOutput(io, a, &e);
                    const all_lines = try splitlines(a, std.mem.trimEnd(u8, output, "\n"));
                    var lines: std.ArrayList([]const u8) = .empty;
                    defer lines.deinit(a);
                    if (all_lines.len > MAX_OUTPUT_LINES) {
                        const half = MAX_OUTPUT_LINES / 2;
                        for (all_lines[0..half]) |l| try lines.append(a, l);
                        try lines.append(a, try std.fmt.allocPrint(a, "… {d} lines …", .{all_lines.len - MAX_OUTPUT_LINES}));
                        for (all_lines[all_lines.len - half ..]) |l| try lines.append(a, l);
                    } else for (all_lines) |l| try lines.append(a, l);
                    var joined: std.ArrayList(u8) = .empty;
                    defer joined.deinit(a);
                    for (lines.items, 0..) |l, i| {
                        if (i > 0) try joined.append(a, '\n');
                        try joined.appendSlice(a, l);
                    }
                    const shown = if (lines.items.len == 0) "" else try std.fmt.allocPrint(a, "<pre class=\"out\">{s}</pre>", .{try esc(a, joined.items)});
                    const body = try std.fmt.allocPrint(a, "<pre class=\"out\"><code>$ {s}</code></pre>{s}", .{ try esc(a, command), shown });
                    const first_lines = try splitlines(a, command);
                    const first = if (first_lines.len > 0) first_lines[0] else "";
                    try out.append(a, try std.fmt.allocPrint(a, "<div class=\"entry\">{s}</div>", .{try toolBlock(a, if (ok) "" else "bad", "Bash", first, side, body)}));
                } else if (std.mem.eql(u8, e.kind, "apply_patch")) {
                    const patch = if (JS.truthy(JS.get(e.args, "patch") orelse .null))
                        (pystr(a, JS.get(e.args, "patch").?) catch "")
                    else if (JS.truthy(JS.get(e.args, "_truncated") orelse .null))
                        (pystr(a, JS.get(e.args, "_truncated").?) catch "")
                    else
                        "";
                    var files: std.ArrayList([]const u8) = .empty;
                    defer files.deinit(a);
                    if (JS.get(r, "files")) |fv| if (fv == .array and fv.array.items.len != 0) {
                        for (fv.array.items) |f| try files.append(a, pystr(a, f) catch "");
                    };
                    if (files.items.len == 0) {
                        for (try splitlines(a, patch)) |line| {
                            for ([_][]const u8{ "*** Update File:", "*** Add File:", "*** Delete File:" }) |prefix| {
                                if (std.mem.startsWith(u8, line, prefix)) {
                                    const sep = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                                    try files.append(a, std.mem.trim(u8, line[sep + 1 ..], " \t"));
                                    break;
                                }
                            }
                        }
                    }
                    var adds: usize = 0;
                    var dels: usize = 0;
                    for (try splitlines(a, patch)) |line| {
                        if (std.mem.startsWith(u8, line, "+")) adds += 1;
                        if (std.mem.startsWith(u8, line, "-")) dels += 1;
                    }
                    const ok = !(JS.get(r, "ok") != null and JS.get(r, "ok").? == .bool and !JS.get(r, "ok").?.bool);
                    const failure = if (ok) "" else try std.fmt.allocPrint(a, "<pre class=\"out\">{s}</pre>", .{try esc(a, pystrOrEmpty(a, JS.get(r, "error") orelse .null) catch "")});
                    var names: std.ArrayList(u8) = .empty;
                    defer names.deinit(a);
                    for (files.items, 0..) |f, i| {
                        if (i > 0) try names.appendSlice(a, ", ");
                        try names.appendSlice(a, try relative(a, f, rel_cwd));
                    }
                    const body = try std.fmt.allocPrint(a, "{s}{s}", .{ try diffBlock(a, patch), failure });
                    try out.append(a, try std.fmt.allocPrint(a, "<div class=\"entry\">{s}</div>", .{try toolBlock(a, if (ok) "" else "bad", "Edit", names.items, try std.fmt.allocPrint(a, "+{d} −{d}", .{ adds, dels }), body)}));
                } else if (std.mem.eql(u8, e.kind, "view_image")) {
                    var given: []const u8 = "";
                    if (JS.truthy(JS.get(r, "path") orelse .null)) {
                        given = pystr(a, JS.get(r, "path").?) catch "";
                    } else if (JS.truthy(JS.get(e.args, "path") orelse .null)) {
                        given = pystr(a, JS.get(e.args, "path").?) catch "";
                    }
                    const path = if (given.len == 0) "." else given;
                    const ok = !(JS.get(r, "ok") != null and JS.get(r, "ok").? == .bool and !JS.get(r, "ok").?.bool);
                    const body = if (ok) imgTag(io, a, path) else "";
                    try out.append(a, try std.fmt.allocPrint(a, "<div class=\"entry\">{s}</div>", .{try toolBlock(a, if (ok) "" else "bad", "View", try relative(a, path, rel_cwd), "", body)}));
                }
            },
            .finish => |f| {
                const cut = if (f.partial) "<p class=\"note\">… the rest of this reply was not kept in the log</p>" else "";
                try out.append(a, try std.fmt.allocPrint(a, "<div class=\"entry done reply\">{s}{s}</div>", .{ try markdown.render(a, f.summary), cut }));
            },
            .edit => |e| {
                const viewed = JS.get(e, "viewed") orelse .null;
                if (viewed == .array and viewed.array.items.len != 0) {
                    try out.append(a, try std.fmt.allocPrint(a, "<div class=\"entry\">{s}</div>", .{try toolBlock(a, "", "View", try viewedNote(a, viewed), "", "")}));
                } else {
                    const who = if (JS.get(e, "you") != null and JS.get(e, "you").? == .bool and JS.get(e, "you").?.bool) "You edited the context" else "The model edited its context";
                    try out.append(a, try std.fmt.allocPrint(a, "<div class=\"note\">✂ {s}: {s}</div>", .{ who, try esc(a, try editNote(a, e)) }));
                }
            },
            .compaction => |e| try out.append(a, try std.fmt.allocPrint(a, "<div class=\"note\">{s}</div>", .{try esc(a, try compactionNote(a, e))})),
            .interrupt => try out.append(a, "<div class=\"note\">Interrupted</div>"),
            .refusal => try out.append(a, "<div class=\"note\">The model declined to continue</div>"),
        }
    }
    var stats_html: std.ArrayList(u8) = .empty;
    defer stats_html.deinit(a);
    if (meta == .object and meta.object.count() != 0) {
        const input = JS.intField(meta, "input_tokens");
        const cached = if (input != 0) try std.fmt.allocPrint(a, "{d:.0}%", .{100.0 * @as(f64, @floatFromInt(JS.intField(meta, "cached_tokens"))) / @as(f64, @floatFromInt(input))}) else "–";
        const chatgpt = JS.string(meta, "auth") != null and std.mem.eql(u8, JS.string(meta, "auth").?, "chatgpt");
        const cost_known = if (JS.get(meta, "cost_known") != null) JS.truthy(JS.get(meta, "cost_known").?) else true;
        const cost = if (cost_known) try std.fmt.allocPrint(a, "{s}${d:.2}", .{ if (chatgpt) "≈" else "", JS.numberField(meta, "cost_usd") orelse 0.0 }) else "unknown";
        const stat_pairs = [_]struct { []const u8, []const u8 }{
            .{ try metaCount(a, meta, "model_calls"), "Model calls" },
            .{ try metaCount(a, meta, "tool_calls"), "Tool calls" },
            .{ try tracecmd.thousands(a, input), "Input tokens" },
            .{ cached, "Cached" },
            .{ try tracecmd.thousands(a, JS.intField(meta, "output_tokens")), "Output tokens" },
            .{ cost, if (chatgpt) "Cost at API prices" else "Cost" },
            .{ try metaCount(a, meta, "transcript_edits"), "Context edits" },
        };
        for (stat_pairs) |p| try stats_html.appendSlice(a, try std.fmt.allocPrint(a, "<div class=\"stat\"><b>{s}</b>{s}</div>", .{ try esc(a, p[0]), try esc(a, p[1]) }));
    }
    const started_full = std.mem.replaceOwned(u8, a, created, "T", " ") catch created;
    const started = charTake(a, started_full, 16);
    const cfgText = struct {
        fn f(al: Allocator, c: J, k: []const u8) []const u8 {
            const v = JS.get(c, k) orelse return "";
            if (v == .null) return "";
            return pystr(al, v) catch "";
        }
    }.f;
    const head = try std.fmt.allocPrint(a, "<header><h1>{s}</h1><div class=\"meta\">{s} · {s} · {s} · started {s}</div></header><div class=\"stats\">{s}</div>", .{
        try esc(a, title),    try esc(a, cfgText(a, cfg, "model")), try esc(a, cfgText(a, cfg, "reasoning_effort")),
        try esc(a, cwd_text), try esc(a, started),                  stats_html.items,
    });
    var body_joined: std.ArrayList(u8) = .empty;
    defer body_joined.deinit(a);
    for (out.items, 0..) |o, i| {
        if (i > 0) try body_joined.append(a, '\n');
        try body_joined.appendSlice(a, o);
    }
    const minutes = try core.localTime(core.now()).minutes(a);
    return std.fmt.allocPrint(a, "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"><title>{s} · Freehand</title><style>{s}</style></head><body><main>{s}{s}<footer>Exported from tokencode 0.1.1 on {s} · session {s}</footer></main></body></html>\n", .{
        try esc(a, title), CSS, head, body_joined.items, try esc(a, minutes), try esc(a, dir_name),
    });
}

fn charTake(a: Allocator, text: []const u8, n: usize) []const u8 {
    _ = a;
    return charPrefix(text, n);
}

pub fn exportMarkdown(io: Io, a: Allocator, dir: []const u8) ![]u8 {
    const max_output_lines: usize = 60;
    const info = try session.info(io, a, dir);
    const dir_name = std.fs.path.basename(dir);
    var meta: J = JS.obj();
    var title: []const u8 = dir_name;
    if (info) |s| {
        meta = s.meta;
        if (s.title.len != 0) title = s.title;
    }
    const cfg = fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, "config.json" }) catch "") orelse JS.obj();
    const dataValue = struct {
        fn f(al: Allocator, inf: ?session.SessionInfo, key: []const u8) []const u8 {
            if (inf) |s| {
                if (JS.get(s.data, key)) |v| return pystr(al, v) catch "None";
            }
            return "None";
        }
    }.f;
    const provider = if (JS.get(cfg, "provider") == null or JS.get(cfg, "provider").? == .null) "openai-responses" else (pystr(a, JS.get(cfg, "provider").?) catch "openai-responses");
    const model_name = if (JS.get(cfg, "model") == null or JS.get(cfg, "model").? == .null) "None" else (pystr(a, JS.get(cfg, "model").?) catch "None");
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);
    try out.append(a, try std.fmt.allocPrint(a, "# {s}", .{title}));
    try out.append(a, "");
    try out.append(a, try std.fmt.allocPrint(a, "Freehand session `{s}` · {s} · {s} {s} · started {s}", .{ dir_name, dataValue(a, info, "cwd"), provider, model_name, dataValue(a, info, "created") }));
    try out.append(a, "");
    const fence = "````";
    const known = knownCalls(io, a, dir);
    for (journal(io, a, dir)) |ev| {
        const kind = JS.string(ev, "kind") orelse "";
        if (std.mem.eql(u8, kind, "user") and !JS.truthy(JS.get(ev, "context_only") orelse .null)) {
            const queued = if (JS.truthy(JS.get(ev, "queued") orelse .null)) " (queued while the model worked)" else "";
            try out.append(a, try std.fmt.allocPrint(a, "## You{s}", .{queued}));
            try out.append(a, "");
            try out.append(a, try userText(a, pystrOrNone(a, JS.get(ev, "text") orelse .null) catch ""));
            try out.append(a, "");
        } else if (std.mem.eql(u8, kind, "user")) {
            try out.append(a, "## You (shared)");
            try out.append(a, "");
            try out.append(a, try std.fmt.allocPrint(a, "{s}text", .{fence}));
            try out.append(a, try pystrOrNone(a, JS.get(ev, "text") orelse .null));
            try out.append(a, fence);
            try out.append(a, "");
        } else if (std.mem.eql(u8, kind, "assistant") and JS.truthy(JS.get(ev, "text") orelse .null)) {
            try out.append(a, "## Model");
            try out.append(a, "");
            try out.append(a, try pystr(a, JS.get(ev, "text").?));
            try out.append(a, "");
        } else if (std.mem.eql(u8, kind, "tool_call")) {
            const args = callArgs(a, JS.string(ev, "args") orelse "", &known) catch JS.obj();
            const tool = JS.string(ev, "tool") orelse "";
            if (std.mem.eql(u8, tool, "bash")) {
                try out.append(a, try std.fmt.allocPrint(a, "{s}console", .{fence}));
                try out.append(a, try std.fmt.allocPrint(a, "$ {s}", .{if (JS.get(args, "command")) |c| (pystr(a, c) catch "") else ""}));
            } else if (std.mem.eql(u8, tool, "apply_patch")) {
                try out.append(a, try std.fmt.allocPrint(a, "{s}diff", .{fence}));
                const patch = if (JS.get(args, "patch")) |p| (pystr(a, p) catch "") else "";
                try out.append(a, std.mem.trim(u8, patch, " \t\r\n"));
                try out.append(a, fence);
                try out.append(a, "");
            } else if (std.mem.eql(u8, tool, "finish")) {
                try out.append(a, try std.fmt.allocPrint(a, "**Finished:** {s}", .{if (JS.get(args, "summary")) |s| (pystr(a, s) catch "") else ""}));
                try out.append(a, "");
            } else {
                const tool_name = try pystr(a, JS.get(ev, "tool") orelse .null);
                try out.append(a, try std.fmt.allocPrint(a, "`{s}` {s}", .{ tool_name, JS.default(a, args) catch "{}" }));
                try out.append(a, "");
            }
        } else if (std.mem.eql(u8, kind, "tool_result") and std.mem.eql(u8, JS.string(ev, "tool") orelse "", "bash")) {
            const output_path = pystr(a, JS.get(ev, "output") orelse .null) catch "";
            const raw = readLossy(io, a, output_path) orelse "";
            const text = if (std.mem.indexOfScalar(u8, raw, '\n')) |i| raw[i + 1 ..] else raw;
            const all = try splitlines(a, std.mem.trimEnd(u8, text, "\n"));
            if (all.len > max_output_lines) {
                const half = max_output_lines / 2;
                for (all[0..half]) |l| try out.append(a, l);
                try out.append(a, try std.fmt.allocPrint(a, "… {d} lines …", .{all.len - max_output_lines}));
                for (all[all.len - half ..]) |l| try out.append(a, l);
            } else for (all) |l| try out.append(a, l);
            const status = if (JS.truthy(JS.get(ev, "killed") orelse .null)) "killed (timeout)" else try std.fmt.allocPrint(a, "exit {s}", .{try pystr(a, JS.get(ev, "exit_code") orelse .null)});
            try out.append(a, try std.fmt.allocPrint(a, "[{s}, {s}s]", .{ status, try pystr(a, JS.get(ev, "duration_s") orelse .null) }));
            try out.append(a, fence);
            try out.append(a, "");
        } else if (std.mem.eql(u8, kind, "transcript_edit")) {
            const viewed = JS.get(ev, "viewed") orelse .null;
            if (viewed == .array and viewed.array.items.len != 0) {
                try out.append(a, try std.fmt.allocPrint(a, "> ◉ The model viewed {s}", .{try viewedNote(a, viewed)}));
                try out.append(a, "");
            } else {
                const who = if (JS.string(ev, "when")) |w| (if (std.mem.eql(u8, w, "between turns")) "You edited" else "The model edited") else "The model edited";
                var d = JS.obj();
                JS.put(a, &d, "tokens_before", JS.get(ev, "tokens_before") orelse .null) catch {};
                JS.put(a, &d, "tokens_after_est", JS.get(ev, "tokens_after_est") orelse .null) catch {};
                JS.put(a, &d, "images_before", JS.get(ev, "images_before") orelse .null) catch {};
                JS.put(a, &d, "images_after", JS.get(ev, "images_after") orelse .null) catch {};
                JS.put(a, &d, "before", JS.get(ev, "items_before") orelse .null) catch {};
                JS.put(a, &d, "after", JS.get(ev, "items_after") orelse .null) catch {};
                try out.append(a, try std.fmt.allocPrint(a, "> ↺ {s} the context: {s}", .{ who, try editNote(a, d) }));
                try out.append(a, "");
            }
        } else if (std.mem.eql(u8, kind, "interrupt")) {
            try out.append(a, "> ⏹ interrupted");
            try out.append(a, "");
        }
    }
    if (meta == .object and meta.object.count() != 0) {
        const input = JS.intField(meta, "input_tokens");
        const cached = if (input != 0) 100.0 * @as(f64, @floatFromInt(JS.intField(meta, "cached_tokens"))) / @as(f64, @floatFromInt(input)) else 0.0;
        const cost_known = if (JS.get(meta, "cost_known") != null) JS.truthy(JS.get(meta, "cost_known").?) else true;
        const cost = if (cost_known) try std.fmt.allocPrint(a, "${d:.2} at API prices", .{JS.numberField(meta, "cost_usd") orelse 0.0}) else "cost unknown";
        try out.append(a, "---");
        try out.append(a, "");
        try out.append(a, try std.fmt.allocPrint(a, "{s} model calls · {s} tool calls · input {s} tokens ({d:.0}% cached) · output {s} · {s}", .{
            try metaCount(a, meta, "model_calls"),                         try metaCount(a, meta, "tool_calls"),
            try tracecmd.thousands(a, input),                              cached,
            try tracecmd.thousands(a, JS.intField(meta, "output_tokens")), cost,
        }));
        try out.append(a, "");
    }
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(a);
    for (out.items, 0..) |line, i| {
        if (i > 0) try joined.append(a, '\n');
        try joined.appendSlice(a, line);
    }
    return joined.toOwnedSlice(a);
}
