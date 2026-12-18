//! A lossless record of what the model was sent and what came back, in FreeHand's on-disk format.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const fsutil = @import("fsutil.zig");
const core = @import("core.zig");

const HOLE = "<items>";

pub fn traceDir(a: Allocator, root: []const u8) ![]u8 {
    const name = std.fs.path.basename(root);
    const parent = std.fs.path.dirname(root) orelse "/";
    if (std.mem.eql(u8, std.fs.path.basename(parent), "sessions")) {
        const grand = std.fs.path.dirname(parent) orelse "/";
        return std.fs.path.join(a, &.{ grand, "trace", name });
    }
    return std.fmt.allocPrint(a, "{s}/.{s}.trace", .{ parent, name });
}

pub fn markCachePoints(a: Allocator, items: []const J, points: []const usize) !J {
    var out = JS.arr(a);
    for (items) |it| try out.array.append(it);
    for (points) |i| {
        if (i >= out.array.items.len) continue;
        const it = &out.array.items[i];
        if (it.* != .object) continue;
        const cp = it.object.getPtr("content") orelse continue;
        if (cp.* != .array or cp.array.items.len == 0) continue;
        const last = &cp.array.items[cp.array.items.len - 1];
        if (last.* != .object) continue;
        var cc = JS.obj();
        try JS.putStr(a, &cc, "type", "ephemeral");
        try last.object.put(a, "cache_control", cc);
    }
    return out;
}

fn readLines(io: Io, a: Allocator, path: []const u8) []J {
    const raw = fsutil.readFileNoLimit(io, a, path) orelse return &.{};
    var out: std.ArrayList(J) = .empty;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (JS.parseMaybe(a, line)) |v| out.append(a, v) catch {};
    }
    return out.toOwnedSlice(a) catch &.{};
}

fn hashes(a: Allocator, v: J) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);
    if (v == .array) {
        for (v.array.items) |h| if (h == .string) try out.append(a, h.string);
    }
    return out.toOwnedSlice(a);
}

pub const Trace = struct {
    io: Io,
    a: Allocator,
    dir: []const u8,
    blobs: []const u8,
    requests: []const u8,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    n: i64 = 0,
    last: std.ArrayList([]const u8) = .empty,

    pub fn open(io: Io, a: Allocator, dir: []const u8) !Trace {
        try Io.Dir.cwd().createDirPath(io, dir);
        const blobs = try std.fs.path.join(a, &.{ dir, "blobs.jsonl" });
        const requests = try std.fs.path.join(a, &.{ dir, "requests.jsonl" });
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        if (fsutil.readFileNoLimit(io, a, blobs)) |raw| {
            var it = std.mem.splitScalar(u8, raw, '\n');
            while (it.next()) |line| {
                if (std.mem.startsWith(u8, line, "{\"h\":\"") and line.len >= 70) {
                    try seen.put(a, line[6..70], {});
                }
            }
        }
        var n: i64 = 0;
        var last: std.ArrayList([]const u8) = .empty;
        for (readLines(io, a, requests)) |rec| {
            if (JS.string(rec, "kind")) |k| {
                if (std.mem.eql(u8, k, "request")) {
                    n = JS.intField(rec, "n");
                    const keep = @min(@as(usize, @intCast(@max(JS.intField(rec, "keep"), 0))), last.items.len);
                    last.shrinkRetainingCapacity(keep);
                    const add = try hashes(a, JS.get(rec, "add") orelse .null);
                    for (add) |h| try last.append(a, h);
                }
            }
        }
        return .{ .io = io, .a = a, .dir = dir, .blobs = blobs, .requests = requests, .seen = seen, .n = n, .last = last };
    }

    pub fn put(self: *Trace, value: J) ![]const u8 {
        const text = try JS.compact(self.a, value);
        const h = try core.sha256Hex(self.a, text);
        const gop = try self.seen.getOrPut(self.a, h);
        if (!gop.found_existing) {
            const line = try std.fmt.allocPrint(self.a, "{{\"h\":\"{s}\",\"v\":{s}}}", .{ h, text });
            fsutil.appendLine(self.io, self.a, self.blobs, line);
        }
        return h;
    }

    pub fn request(self: *Trace, body: J, key: []const u8, turn: i64, cache_points: ?[]const usize) !i64 {
        const items_j = JS.get(body, key) orelse JS.arr(self.a);
        var hs: std.ArrayList([]const u8) = .empty;
        defer hs.deinit(self.a);
        if (items_j == .array) {
            for (items_j.array.items) |it| try hs.append(self.a, try self.put(it));
        }
        var keep: usize = 0;
        while (keep < hs.items.len and keep < self.last.items.len and std.mem.eql(u8, hs.items[keep], self.last.items[keep])) keep += 1;
        var raw: []const u8 = undefined;
        if (cache_points != null and cache_points.?.len != 0) {
            var sent = try JS.clone(self.a, body);
            try sent.object.put(self.a, key, try markCachePoints(self.a, if (items_j == .array) items_j.array.items else &.{}, cache_points.?));
            raw = try JS.default(self.a, sent);
        } else {
            raw = try JS.default(self.a, body);
        }
        var frame = try JS.clone(self.a, body);
        try frame.object.put(self.a, key, JS.str(HOLE));
        self.n += 1;
        var rec = JS.obj();
        try JS.putInt(self.a, &rec, "n", self.n);
        try JS.putStr(self.a, &rec, "kind", "request");
        try JS.putFloat(self.a, &rec, "ts", JS.round(core.now(), 3));
        try JS.putInt(self.a, &rec, "turn", turn);
        try JS.putStr(self.a, &rec, "frame", try self.put(frame));
        try JS.putStr(self.a, &rec, "key", key);
        try JS.putInt(self.a, &rec, "keep", @intCast(keep));
        var add = JS.arr(self.a);
        for (hs.items[keep..]) |h| try add.array.append(JS.str(h));
        try JS.put(self.a, &rec, "add", add);
        try JS.putInt(self.a, &rec, "items", @intCast(hs.items.len));
        try JS.putStr(self.a, &rec, "sha", try core.sha256Hex(self.a, raw));
        try JS.putInt(self.a, &rec, "bytes", @intCast(raw.len));
        if (cache_points != null and cache_points.?.len != 0) {
            var cp = JS.arr(self.a);
            for (cache_points.?) |p| try cp.array.append(.{ .integer = @intCast(p) });
            try JS.put(self.a, &rec, "cache_points", cp);
        }
        self.write(rec);
        self.last.clearRetainingCapacity();
        for (hs.items) |h| try self.last.append(self.a, h);
        return self.n;
    }

    pub fn response(self: *Trace, n: i64, ok: bool, fields_in: J) !void {
        var fields = try JS.clone(self.a, fields_in);
        if (JS.get(fields, "output")) |output| if (output == .array) {
            var hs = JS.arr(self.a);
            for (output.array.items) |it| try hs.array.append(JS.str(try self.put(it)));
            try fields.object.put(self.a, "output", hs);
        };
        var rec = JS.obj();
        try JS.putInt(self.a, &rec, "n", n);
        try JS.putStr(self.a, &rec, "kind", "response");
        try JS.putFloat(self.a, &rec, "ts", JS.round(core.now(), 3));
        try JS.putBool(self.a, &rec, "ok", ok);
        if (fields == .object) {
            var it = fields.object.iterator();
            while (it.next()) |e| try rec.object.put(self.a, e.key_ptr.*, e.value_ptr.*);
        }
        self.write(rec);
    }

    pub fn note(self: *Trace, n: ?i64, kind: []const u8, fields: J) !void {
        var rec = JS.obj();
        try JS.put(self.a, &rec, "n", if (n) |x| .{ .integer = x } else .null);
        try JS.putStr(self.a, &rec, "kind", kind);
        try JS.putFloat(self.a, &rec, "ts", JS.round(core.now(), 3));
        if (fields == .object) {
            var it = fields.object.iterator();
            while (it.next()) |e| try rec.object.put(self.a, e.key_ptr.*, e.value_ptr.*);
        }
        self.write(rec);
    }

    pub fn edit(self: *Trace, turn: i64, when: []const u8, old: []const J, new: []const J) !void {
        var before = std.ArrayList([]const u8).empty;
        defer before.deinit(self.a);
        for (old) |it| try before.append(self.a, try self.put(it));
        var after = std.ArrayList([]const u8).empty;
        defer after.deinit(self.a);
        for (new) |it| try after.append(self.a, try self.put(it));
        var rec = JS.obj();
        try JS.putStr(self.a, &rec, "kind", "edit");
        try JS.putFloat(self.a, &rec, "ts", JS.round(core.now(), 3));
        try JS.putInt(self.a, &rec, "turn", turn);
        try JS.putStr(self.a, &rec, "when", when);
        var removed = JS.arr(self.a);
        for (before.items) |h| {
            var in_after = false;
            for (after.items) |x| if (std.mem.eql(u8, x, h)) {
                in_after = true;
                break;
            };
            if (!in_after) try removed.array.append(JS.str(h));
        }
        var added = JS.arr(self.a);
        for (after.items) |h| {
            var in_before = false;
            for (before.items) |x| if (std.mem.eql(u8, x, h)) {
                in_before = true;
                break;
            };
            if (!in_before) try added.array.append(JS.str(h));
        }
        try JS.put(self.a, &rec, "removed", removed);
        try JS.put(self.a, &rec, "added", added);
        var after_j = JS.arr(self.a);
        for (after.items) |h| try after_j.array.append(JS.str(h));
        try JS.put(self.a, &rec, "after", after_j);
        self.write(rec);
    }

    fn write(self: *Trace, rec: J) void {
        const line = JS.compact(self.a, rec) catch return;
        fsutil.appendLine(self.io, self.a, self.requests, line);
    }
};

pub const Req = struct {
    n: i64,
    turn: i64,
    items: i64,
    added: usize,
    frame: []const u8,
    key: []const u8,
    list: []const []const u8,
    cache_points: []const usize,
    sha: []const u8,
};

pub const BodyResult = union(enum) { ok: J, err: []const u8 };

pub const Reader = struct {
    a: Allocator,
    blobs: std.StringHashMapUnmanaged(J) = .empty,
    requests: std.ArrayList(Req) = .empty,
    responses: std.AutoHashMapUnmanaged(i64, std.ArrayList(J)) = .empty,
    edits: std.ArrayList(J) = .empty,

    pub fn open(io: Io, a: Allocator, dir: []const u8) !Reader {
        var r = Reader{ .a = a };
        const blobs_path = try std.fs.path.join(a, &.{ dir, "blobs.jsonl" });
        for (readLines(io, a, blobs_path)) |rec| {
            if (JS.string(rec, "h")) |h| {
                if (JS.get(rec, "v")) |v| try r.blobs.put(a, h, v);
            }
        }
        var last: std.ArrayList([]const u8) = .empty;
        const req_path = try std.fs.path.join(a, &.{ dir, "requests.jsonl" });
        for (readLines(io, a, req_path)) |rec| {
            const kind = JS.string(rec, "kind") orelse continue;
            if (std.mem.eql(u8, kind, "request")) {
                const keep = @min(@as(usize, @intCast(@max(JS.intField(rec, "keep"), 0))), last.items.len);
                last.shrinkRetainingCapacity(keep);
                const add = try hashes(a, JS.get(rec, "add") orelse .null);
                for (add) |h| try last.append(a, h);
                const list_copy = try a.dupe([]const u8, last.items);
                var cp: std.ArrayList(usize) = .empty;
                if (JS.get(rec, "cache_points")) |cps| if (cps == .array) {
                    for (cps.array.items) |x| try cp.append(a, @intCast(@max(JS.intOf(x), 0)));
                };
                const req = Req{
                    .n = JS.intField(rec, "n"),
                    .turn = JS.intField(rec, "turn"),
                    .items = JS.intField(rec, "items"),
                    .added = add.len,
                    .frame = JS.string(rec, "frame") orelse "",
                    .key = JS.string(rec, "key") orelse "",
                    .list = list_copy,
                    .cache_points = try cp.toOwnedSlice(a),
                    .sha = JS.string(rec, "sha") orelse "",
                };
                var found = false;
                for (r.requests.items) |*existing| {
                    if (existing.n == req.n) {
                        existing.* = req;
                        found = true;
                        break;
                    }
                }
                if (!found) try r.requests.append(a, req);
            } else if (std.mem.eql(u8, kind, "edit")) {
                try r.edits.append(a, rec);
            } else if (std.mem.eql(u8, kind, "response")) {
                const n = JS.intField(rec, "n");
                const gop = try r.responses.getOrPut(a, n);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(a, rec);
            }
        }
        return r;
    }

    pub fn request(self: Reader, n: i64) ?Req {
        for (self.requests.items) |r| if (r.n == n) return r;
        return null;
    }

    pub fn body(self: Reader, n: i64) !BodyResult {
        const rec = self.request(n) orelse return .{ .err = try std.fmt.allocPrint(self.a, "no request {d}", .{n}) };
        const frame_blob = self.blobs.get(rec.frame) orelse return .{ .err = try std.fmt.allocPrint(self.a, "request {d} needs blob {s}, which the trace does not hold", .{ n, rec.frame }) };
        if (frame_blob != .object) return .{ .err = try self.a.dupe(u8, "a request frame is not an object") };
        var frame = try JS.clone(self.a, frame_blob);
        var items = std.ArrayList(J).empty;
        defer items.deinit(self.a);
        for (rec.list) |h| {
            const b = self.blobs.get(h) orelse return .{ .err = try std.fmt.allocPrint(self.a, "request {d} needs blob {s}, which the trace does not hold", .{ n, h }) };
            try items.append(self.a, b);
        }
        const marked = try markCachePoints(self.a, items.items, rec.cache_points);
        try frame.object.put(self.a, rec.key, marked);
        return .{ .ok = frame };
    }

    pub fn check(self: Reader, n: i64) bool {
        const b = self.body(n) catch return false;
        if (b == .err) return false;
        const rec = self.request(n) orelse return false;
        const raw = JS.default(self.a, b.ok) catch return false;
        const h = core.sha256Hex(self.a, raw) catch return false;
        return std.mem.eql(u8, h, rec.sha);
    }
};
