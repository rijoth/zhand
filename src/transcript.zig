//! What the agent reads out of transcript items: images, sizes, and what an edit did.

const std = @import("std");
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const compaction = @import("compaction.zig");

const IMAGE_TOKENS_EST: i64 = 1500;
const IMAGE_TYPES = [_][]const u8{ "input_image", "image", "image_url" };
const VIEW_LABEL_CHARS: usize = 400;

fn isImageType(t: ?[]const u8) bool {
    const s = t orelse return false;
    for (IMAGE_TYPES) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

pub fn utf8Take(s: []const u8, n: usize) []const u8 {
    return compaction.utf8Take(s, n);
}

pub fn utf8Tail(s: []const u8, n: usize) []const u8 {
    const total = compaction.utf8Len(s);
    if (n >= total) return s;
    const skip = total - n;
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len and count < skip) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(i + len, s.len);
        count += 1;
    }
    return s[i..];
}

pub fn truncateMiddle(a: Allocator, text: []const u8, limit: usize, full_path: ?[]const u8) ![]u8 {
    const total = compaction.utf8Len(text);
    if (limit == 0 or total <= limit) return a.dupe(u8, text);
    const head = limit / 2;
    const tail = limit - head;
    const where = if (full_path) |p| try std.fmt.allocPrint(a, "; full output: {s}", .{p}) else try a.dupe(u8, "");
    defer a.free(where);
    const head_text = utf8Take(text, head);
    const tail_text = utf8Tail(text, tail);
    return std.fmt.allocPrint(a, "{s}\n…[{d} chars truncated{s}]…\n{s}", .{ head_text, total - head - tail, where, tail_text });
}

pub fn toolSpecs(a: Allocator, user: []const u8) !J {
    var specs = JS.arr(a);
    var tool = JS.obj();
    try JS.putStr(a, &tool, "type", "function");
    try JS.putStr(a, &tool, "name", "bash");
    const desc = try std.fmt.allocPrint(a, "Run a bash command (bash -lc) as {s} in the workdir from config.json. Returns combined stdout+stderr and the exit code; the process group is killed after timeout_s seconds (default from config.json). For a job that should keep running, start it detached and log to a file: nohup CMD > LOG 2>&1 &  then read LOG later.", .{user});
    try JS.putStr(a, &tool, "description", desc);
    var params = JS.obj();
    try JS.putStr(a, &params, "type", "object");
    var props = JS.obj();
    var cmd = JS.obj();
    try JS.putStr(a, &cmd, "type", "string");
    try JS.put(a, &props, "command", cmd);
    var to = JS.obj();
    try JS.putStr(a, &to, "type", "integer");
    try JS.putStr(a, &to, "description", "seconds before the command is killed");
    try JS.put(a, &props, "timeout_s", to);
    var d = JS.obj();
    try JS.putStr(a, &d, "type", "string");
    try JS.putStr(a, &d, "description", "Required: a clear, concise description of what this command does, in active voice and in the person's language. Never use words like 'complex' or 'risk'; just describe what it does. Use plain words, not internal reasoning. Do not echo the command's text, flags or file paths: the person often reads this description without seeing the command. For simple commands (git, npm, standard CLI tools), keep it brief (about 5–10 English words, or similarly concise in the person's language): ls → 'List files in current directory'; git status → 'Show working tree status'; npm install → 'Install package dependencies'. For commands harder to parse at a glance (pipes, obscure flags, etc.), add enough context to clarify what they do: find . -name '*.tmp' -delete → 'Find and delete temporary files recursively'; git reset --hard origin/main → 'Discard all local changes and match remote main'; curl -s url | jq '.data[]' → 'Fetch JSON from URL and extract data array elements'.");
    try JS.put(a, &props, "description", d);
    try JS.put(a, &params, "properties", props);
    var required = JS.arr(a);
    try required.array.append(JS.str("command"));
    try required.array.append(JS.str("description"));
    try JS.put(a, &params, "required", required);
    try JS.putBool(a, &params, "additionalProperties", false);
    try JS.put(a, &tool, "parameters", params);
    try specs.array.append(tool);
    return specs;
}

pub fn invalidArguments(a: Allocator, name: []const u8, args: J) !?[]u8 {
    if (args != .object) return try std.fmt.allocPrint(a, "{s}: arguments must be a JSON object; nothing was run", .{name});
    if (std.mem.eql(u8, name, "bash")) {
        const cmd = JS.get(args, "command");
        if (cmd == null or cmd.? != .string) {
            const received = try JS.default(a, args);
            return try std.fmt.allocPrint(a, "{s}: missing or invalid argument(s) command; nothing was run. Received: {s}", .{ name, utf8Take(received, 500) });
        }
        if (JS.get(args, "timeout_s")) |tv| {
            const ok = switch (tv) {
                .null, .integer, .float, .number_string, .bool => true,
                .string => |s| blk: {
                    const t = std.mem.trim(u8, s, " \t\r\n");
                    if (t.len == 0) break :blk false;
                    for (t) |c| if (!std.ascii.isDigit(c)) break :blk false;
                    break :blk true;
                },
                else => false,
            };
            if (!ok) return try a.dupe(u8, "bash: timeout_s must be a number of seconds; nothing was run");
        }
    }
    return null;
}

fn stripImagesCount(a: Allocator, v: J, images: *i64) !J {
    switch (v) {
        .object => |o| {
            if (JS.string(v, "type")) |t| {
                if (isImageType(t)) {
                    images.* += 1;
                    var out = JS.obj();
                    try JS.putStr(a, &out, "type", t);
                    return out;
                }
            }
            var out = JS.obj();
            var it = o.iterator();
            while (it.next()) |e| try out.object.put(a, e.key_ptr.*, try stripImagesCount(a, e.value_ptr.*, images));
            return out;
        },
        .array => |items| {
            var out = JS.arr(a);
            for (items.items) |x| try out.array.append(try stripImagesCount(a, x, images));
            return out;
        },
        else => return v,
    }
}

pub fn textSize(a: Allocator, items: []const J) !struct { chars: usize, images: i64 } {
    var images: i64 = 0;
    var arr = JS.arr(a);
    for (items) |it| try arr.array.append(try stripImagesCount(a, it, &images));
    const text = try JS.unicode(a, arr);
    return .{ .chars = compaction.utf8Len(text), .images = images };
}

fn roundHalfEven(x: f64) i64 {
    const r = @round(x);
    const frac = @abs(x - @trunc(x));
    if (frac == 0.5 and @mod(r, 2) != 0) {
        return @intFromFloat(r - std.math.sign(x));
    }
    return @intFromFloat(r);
}

pub fn estimateTokens(a: Allocator, t0: i64, before: []const J, after: []const J) !struct { est: ?i64, images_before: i64, images_after: i64 } {
    const b = try textSize(a, before);
    const aft = try textSize(a, after);
    if (t0 == 0 or b.chars == 0) return .{ .est = null, .images_before = b.images, .images_after = aft.images };
    const text: f64 = @floatFromInt(@max(t0 - b.images * IMAGE_TOKENS_EST, 0));
    const est = text * @as(f64, @floatFromInt(aft.chars)) / @as(f64, @floatFromInt(b.chars)) + @as(f64, @floatFromInt(aft.images * IMAGE_TOKENS_EST));
    return .{ .est = roundHalfEven(est), .images_before = b.images, .images_after = aft.images };
}

fn textValue(a: Allocator, v: J) ![]const u8 {
    return switch (v) {
        .string => |s| s,
        else => if (!JS.truthy(v)) "" else try JS.default(a, v),
    };
}

pub fn imagePayload(a: Allocator, part: J) ![]const u8 {
    if (part != .object) return "";
    if (std.mem.eql(u8, JS.string(part, "type") orelse "", "image")) {
        const src = JS.get(part, "source") orelse .null;
        if (JS.get(src, "data") != null and JS.truthy(JS.get(src, "data").?)) return textValue(a, JS.get(src, "data").?);
        return textValue(a, JS.get(src, "url") orelse .null);
    }
    const url = JS.get(part, "image_url") orelse .null;
    if (url == .object) return textValue(a, JS.get(url, "url") orelse .null);
    return textValue(a, url);
}

pub fn imageSize(a: Allocator, payload: []const u8) !J {
    const b64 = if (std.mem.startsWith(u8, payload, "data:")) blk: {
        if (std.mem.indexOf(u8, payload, "base64,")) |i| break :blk payload[i + 7 ..];
        break :blk payload;
    } else payload;
    var out = JS.obj();
    try JS.putInt(a, &out, "kb", @intCast(b64.len * 3 / 4 / 1024));
    const head_len = @min(b64.len, 87_384);
    var padded: std.ArrayList(u8) = .empty;
    defer padded.deinit(a);
    try padded.appendSlice(a, b64[0..head_len]);
    while (padded.items.len % 4 != 0) try padded.append(a, '=');
    const decoded_len = (padded.items.len / 4) * 3;
    const head = try a.alloc(u8, decoded_len);
    defer a.free(head);
    const n = std.base64.standard.Decoder.calcSizeForSlice(padded.items) catch return out;
    _ = n;
    std.base64.standard.Decoder.decode(head, padded.items) catch return out;
    const be = struct {
        fn f(s: []const u8) u64 {
            var acc: u64 = 0;
            for (s) |b| acc = (acc << 8) | b;
            return acc;
        }
    }.f;
    const le = struct {
        fn f(s: []const u8) u64 {
            var acc: u64 = 0;
            var i: usize = s.len;
            while (i > 0) {
                i -= 1;
                acc = (acc << 8) | s[i];
            }
            return acc;
        }
    }.f;
    if (head.len >= 24 and std.mem.eql(u8, head[0..8], "\x89PNG\r\n\x1a\n")) {
        try JS.putInt(a, &out, "w", @intCast(be(head[16..20])));
        try JS.putInt(a, &out, "h", @intCast(be(head[20..24])));
    } else if (head.len >= 10 and (std.mem.eql(u8, head[0..6], "GIF87a") or std.mem.eql(u8, head[0..6], "GIF89a"))) {
        try JS.putInt(a, &out, "w", @intCast(le(head[6..8])));
        try JS.putInt(a, &out, "h", @intCast(le(head[8..10])));
    } else if (head.len >= 3 and head[0] == 0xff and head[1] == 0xd8 and head[2] == 0xff) {
        var i: usize = 2;
        while (i + 9 < head.len and head[i] == 0xff) {
            const marker = head[i + 1];
            const length = @as(usize, @intCast(be(head[i + 2 .. i + 4])));
            if (marker >= 0xC0 and marker <= 0xCF and marker != 0xC4 and marker != 0xC8 and marker != 0xCC) {
                try JS.putInt(a, &out, "h", @intCast(be(head[i + 5 .. i + 7])));
                try JS.putInt(a, &out, "w", @intCast(be(head[i + 7 .. i + 9])));
                break;
            }
            i += 2 + length;
            if (length == 0) break;
        }
    }
    return out;
}

const Token = union(enum) {
    text: []const u8,
    image: []const u8,
    user_fields: []const u8,
    other: []const u8,
};

fn tokEq(x: Token, y: Token) bool {
    return switch (x) {
        .text => |a| y == .text and std.mem.eql(u8, a, y.text),
        .image => |a| y == .image and std.mem.eql(u8, a, y.image),
        .user_fields => |a| y == .user_fields and std.mem.eql(u8, a, y.user_fields),
        .other => |a| y == .other and std.mem.eql(u8, a, y.other),
    };
}

fn ownFields(a: Allocator, obj: J, out: *std.ArrayList(Token)) anyerror!void {
    var own = JS.obj();
    var it = obj.object.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, "content")) continue;
        try own.object.put(a, e.key_ptr.*, e.value_ptr.*);
    }
    const sorted = try compaction.sortedKeys(a, own);
    const text = try JS.unicode(a, sorted);
    const message = (JS.get(own, "type") == null or JS.get(own, "type").? == .null or std.mem.eql(u8, JS.string(own, "type") orelse "", "message"));
    const user = std.mem.eql(u8, JS.string(own, "role") orelse "", "user") and message;
    try out.append(a, if (user) .{ .user_fields = text } else .{ .other = text });
    try editTokens(a, JS.get(obj, "content") orelse .null, out);
}

fn editTokens(a: Allocator, value: J, out: *std.ArrayList(Token)) anyerror!void {
    switch (value) {
        .string => |s| try out.append(a, .{ .text = s }),
        .array => |items| {
            for (items.items) |v| try editTokens(a, v, out);
        },
        .object => |obj| {
            const kind = JS.get(value, "type");
            const kind_str: ?[]const u8 = if (kind != null) JS.strOf(kind.?) else null;
            if (isImageType(kind_str)) {
                try out.append(a, .{ .image = try imagePayload(a, value) });
            } else if (kind == null or kind.? == .null or (kind_str != null and (std.mem.eql(u8, kind_str.?, "text") or std.mem.eql(u8, kind_str.?, "input_text") or std.mem.eql(u8, kind_str.?, "output_text")))) {
                if (JS.get(value, "text") != null and JS.get(value, "text").? == .string and obj.get("content") == null) {
                    try out.append(a, .{ .text = JS.string(value, "text").? });
                    return;
                }
                try ownFields(a, value, out);
            } else {
                try ownFields(a, value, out);
            }
        },
        .null => {},
        else => try out.append(a, .{ .other = try JS.default(a, value) }),
    }
}

pub fn viewedImages(a: Allocator, before: []const J, after: []const J) !?[]J {
    var ta: std.ArrayList(Token) = .empty;
    defer ta.deinit(a);
    var tb: std.ArrayList(Token) = .empty;
    defer tb.deinit(a);
    var av = JS.arr(a);
    for (before) |it| try av.array.append(it);
    var bv = JS.arr(a);
    for (after) |it| try bv.array.append(it);
    try editTokens(a, av, &ta);
    try editTokens(a, bv, &tb);
    var had: std.StringHashMapUnmanaged(void) = .empty;
    defer had.deinit(a);
    for (ta.items) |t| if (t == .image) try had.put(a, t.image, {});
    var added: std.ArrayList([]const u8) = .empty;
    defer added.deinit(a);
    for (tb.items) |t| if (t == .image and !had.contains(t.image)) try added.append(a, t.image);
    if (added.items.len == 0) return null;
    var fa: std.ArrayList(Token) = .empty;
    defer fa.deinit(a);
    var fb: std.ArrayList(Token) = .empty;
    defer fb.deinit(a);
    for (ta.items) |t| if (t != .image) try fa.append(a, t);
    for (tb.items) |t| if (t != .image) try fb.append(a, t);
    var i: usize = 0;
    var label: usize = 0;
    for (fb.items) |t| {
        if (i < fa.items.len and tokEq(t, fa.items[i])) {
            i += 1;
        } else if (t == .text) {
            label += compaction.utf8Len(t.text);
        } else if (t != .user_fields) {
            return null;
        }
    }
    if (i < fa.items.len or label > VIEW_LABEL_CHARS) return null;
    var out: std.ArrayList(J) = .empty;
    defer out.deinit(a);
    for (added.items) |d| try out.append(a, try imageSize(a, d));
    return try out.toOwnedSlice(a);
}
