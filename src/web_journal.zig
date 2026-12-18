//! Durable bounded web state: SSE event journal, structured audit log, and per-principal rate limiter.
//! Journal and audit files live under `$FREEHAND_HOME/web/`, are written mode 0600, and never include
//! request bodies, headers, tokens, or query strings.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const fsutil = @import("fsutil.zig");
const core = @import("core.zig");

pub const MAX_EVENT_BYTES: usize = 256 * 1024;
pub const DEFAULT_MAX_EVENTS: usize = 500;
pub const MAX_EVENTS: usize = 5000;
pub const DEFAULT_JOURNAL_BYTES: usize = 4 * 1024 * 1024;
pub const DEFAULT_AUDIT_ENTRIES: usize = 2000;
pub const DEFAULT_AUDIT_BYTES: usize = 4 * 1024 * 1024;

pub const Event = struct {
    seq: u64,
    session: ?[]const u8,
    line: []const u8,
};

fn privateAppend(io: Io, path: []const u8, line: []const u8) void {
    fsutil.ensureParent(io, path) catch return;
    const file = Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false }) catch return;
    defer file.close(io);
    _ = std.c.fchmod(file.handle, @intCast(0o600));
    const st = file.stat(io) catch return;
    var offset = st.size;
    if (offset > 0) {
        var last: [1]u8 = undefined;
        _ = file.readPositionalAll(io, &last, offset - 1) catch 0;
        if (last[0] != '\n') {
            file.writePositionalAll(io, "\n", offset) catch return;
            offset += 1;
        }
    }
    file.writePositionalAll(io, line, offset) catch return;
    file.writePositionalAll(io, "\n", offset + line.len) catch return;
    file.sync(io) catch {};
}

fn recordJson(a: Allocator, seq: u64, session: ?[]const u8, line: []const u8) ![]u8 {
    var o = JS.obj();
    try JS.putInt(a, &o, "seq", @intCast(seq));
    if (session) |s| try JS.putStr(a, &o, "session", s) else try JS.putNull(a, &o, "session");
    try JS.putStr(a, &o, "line", line);
    return JS.compact(a, o);
}

pub const EventJournal = struct {
    io: Io,
    a: Allocator,
    path: []const u8,
    meta_path: []const u8,
    meta_owned: bool = false,
    events: std.ArrayListUnmanaged(Event) = .empty,
    next_seq: u64 = 1,
    session_seq: std.StringHashMapUnmanaged(u64) = .empty,
    max_events: usize = DEFAULT_MAX_EVENTS,
    max_bytes: usize = DEFAULT_JOURNAL_BYTES,
    approx_bytes: usize = 0,
    disk_bytes: usize = 0,
    pending: usize = 0,
    trimmed_pending: usize = 0,
    loaded: bool = false,

    pub fn init(io: Io, a: Allocator, path: []const u8, max_events: usize, max_bytes: usize) EventJournal {
        const me = std.math.clamp(max_events, 1, MAX_EVENTS);
        const mb = std.math.clamp(max_bytes, 64 * 1024, 64 * 1024 * 1024);
        const meta = std.fmt.allocPrint(a, "{s}.meta.json", .{path}) catch path;
        return .{
            .io = io,
            .a = a,
            .path = path,
            .meta_path = meta,
            .meta_owned = meta.ptr != path.ptr,
            .max_events = me,
            .max_bytes = mb,
        };
    }

    pub fn deinit(self: *EventJournal) void {
        for (self.events.items) |ev| {
            if (ev.session) |s| self.a.free(s);
            self.a.free(ev.line);
        }
        self.events.deinit(self.a);
        var it = self.session_seq.iterator();
        while (it.next()) |e| self.a.free(e.key_ptr.*);
        self.session_seq.deinit(self.a);
        if (self.meta_owned) self.a.free(self.meta_path);
    }

    fn eventSize(ev: Event) usize {
        return ev.line.len + (if (ev.session) |s| s.len else 0) + 64;
    }

    fn dropOldestLocked(self: *EventJournal) void {
        if (self.events.items.len == 0) return;
        const ev = self.events.orderedRemove(0);
        self.approx_bytes -|= eventSize(ev);
        if (ev.session) |s| self.a.free(s);
        self.a.free(ev.line);
    }

    fn trimLocked(self: *EventJournal) void {
        while (self.events.items.len > self.max_events) self.dropOldestLocked();
        if (self.events.items.len > 1) {
            while (self.approx_bytes > self.max_bytes and self.events.items.len > 1) self.dropOldestLocked();
        }
    }

    fn appendLoadedLocked(self: *EventJournal, seq: u64, session: ?[]const u8, line: []const u8) void {
        const lc = self.a.dupe(u8, line) catch return;
        const sc: ?[]const u8 = if (session) |s| (self.a.dupe(u8, s) catch {
            self.a.free(lc);
            return;
        }) else null;
        self.events.append(self.a, .{ .seq = seq, .session = sc, .line = lc }) catch {
            if (sc) |s| self.a.free(s);
            self.a.free(lc);
            return;
        };
        self.approx_bytes += eventSize(self.events.items[self.events.items.len - 1]);
        if (session) |s| {
            if (!self.session_seq.contains(s)) {
                const k = self.a.dupe(u8, s) catch return;
                self.session_seq.put(self.a, k, seq) catch {
                    self.a.free(k);
                    return;
                };
            } else if (self.session_seq.getPtr(s)) |ptr| {
                if (seq > ptr.*) ptr.* = seq;
            }
        }
    }

    fn writeMetaLocked(self: *EventJournal) void {
        var tmp = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer tmp.deinit();
        const ta = tmp.allocator();
        var o = JS.obj();
        JS.putInt(ta, &o, "next_seq", @intCast(self.next_seq)) catch return;
        var ss = JS.obj();
        var it = self.session_seq.iterator();
        while (it.next()) |e| JS.putInt(ta, &ss, e.key_ptr.*, @intCast(e.value_ptr.*)) catch {};
        JS.put(ta, &o, "session_seq", ss) catch return;
        const raw = JS.indentedAscii(ta, o) catch return;
        const with_nl = std.fmt.allocPrint(ta, "{s}\n", .{raw}) catch return;
        fsutil.atomicWrite(self.io, ta, self.meta_path, with_nl, 0o600) catch {};
    }

    pub fn compactLocked(self: *EventJournal) void {
        var tmp = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer tmp.deinit();
        const ta = tmp.allocator();
        var out: std.ArrayList(u8) = .empty;
        for (self.events.items) |ev| {
            const rec = recordJson(ta, ev.seq, ev.session, ev.line) catch continue;
            out.appendSlice(ta, rec) catch continue;
            out.append(ta, '\n') catch continue;
        }
        fsutil.atomicWrite(self.io, ta, self.path, out.items, 0o600) catch return;
        self.disk_bytes = out.items.len;
        self.pending = 0;
        self.trimmed_pending = 0;
        self.writeMetaLocked();
    }

    pub fn load(self: *EventJournal) void {
        self.loaded = true;
        var tmp = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer tmp.deinit();
        const ta = tmp.allocator();
        if (fsutil.readJson(self.io, ta, self.meta_path)) |m| {
            const ns = JS.intField(m, "next_seq");
            if (ns > 0) self.next_seq = @max(self.next_seq, @as(u64, @intCast(ns)));
            if (JS.get(m, "session_seq")) |ss| if (ss == .object) {
                var it = ss.object.iterator();
                while (it.next()) |e| {
                    if (e.value_ptr.* != .integer or e.value_ptr.integer <= 0) continue;
                    const k = self.a.dupe(u8, e.key_ptr.*) catch continue;
                    self.session_seq.put(self.a, k, @intCast(e.value_ptr.integer)) catch self.a.free(k);
                }
            };
        }
        const cap = self.max_bytes +| (MAX_EVENT_BYTES * 4);
        const raw = fsutil.readFile(self.io, self.a, self.path, cap) orelse return;
        defer self.a.free(raw);
        var max_seq: u64 = 0;
        var trimmed = false;
        var it = std.mem.splitScalar(u8, raw, '\n');
        while (it.next()) |line| {
            const trimmed_line = std.mem.trim(u8, line, " \t\r");
            if (trimmed_line.len == 0) continue;
            const parsed = JS.parseMaybe(ta, trimmed_line) orelse continue;
            if (parsed != .object) continue;
            const seq_i = JS.intField(parsed, "seq");
            if (seq_i <= 0) continue;
            const seq: u64 = @intCast(seq_i);
            if (seq > max_seq) max_seq = seq;
            const session: ?[]const u8 = if (JS.string(parsed, "session")) |s| (if (s.len > 0) s else null) else null;
            const payload = JS.string(parsed, "line") orelse continue;
            self.appendLoadedLocked(seq, session, payload);
            if (self.events.items.len > self.max_events or self.approx_bytes > self.max_bytes) {
                self.trimLocked();
                trimmed = true;
            }
        }
        if (max_seq + 1 > self.next_seq) self.next_seq = max_seq + 1;
        if (trimmed or raw.len > self.max_bytes +| MAX_EVENT_BYTES) self.compactLocked();
        self.disk_bytes = @min(raw.len, cap);
    }

    /// Append one bounded JSON SSE payload. Returns the assigned event or null on allocation failure.
    pub fn appendLocked(self: *EventJournal, sid: ?[]const u8, line_in: []const u8) ?Event {
        var line_owned: ?[]const u8 = null;
        var line = line_in;
        if (line.len > MAX_EVENT_BYTES) {
            line_owned = std.fmt.allocPrint(self.a, "{{\"type\":\"truncated\",\"bytes\":{d}}}", .{line.len}) catch return null;
            line = line_owned.?;
        }
        const lc = self.a.dupe(u8, line) catch {
            if (line_owned) |o| self.a.free(o);
            return null;
        };
        if (line_owned) |o| self.a.free(o);
        const sc: ?[]const u8 = if (sid) |s| (self.a.dupe(u8, s) catch {
            self.a.free(lc);
            return null;
        }) else null;
        const seq = self.next_seq;
        self.next_seq += 1;
        self.events.append(self.a, .{ .seq = seq, .session = sc, .line = lc }) catch {
            if (sc) |s| self.a.free(s);
            self.a.free(lc);
            return null;
        };
        self.approx_bytes += eventSize(self.events.items[self.events.items.len - 1]);
        if (sid) |s| {
            if (self.session_seq.getPtr(s)) |ptr| {
                if (seq > ptr.*) ptr.* = seq;
            } else {
                const k = self.a.dupe(u8, s) catch null;
                if (k) |kk| self.session_seq.put(self.a, kk, seq) catch self.a.free(kk);
            }
        }
        const exceeded = self.events.items.len > self.max_events or self.approx_bytes > self.max_bytes;
        if (exceeded) self.trimmed_pending += 1;
        self.trimLocked();

        var tmp = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer tmp.deinit();
        const ta = tmp.allocator();
        if (recordJson(ta, seq, sid, lc)) |rec| {
            privateAppend(self.io, self.path, rec);
            self.disk_bytes +|= rec.len + 1;
            self.pending += 1;
        } else |_| {}
        const trim_stride = @min(@max(@as(usize, 1), self.max_events / 4), 64);
        if (self.trimmed_pending >= trim_stride or self.pending >= @max(@as(usize, 32), self.max_events / 4) or self.disk_bytes > self.max_bytes) self.compactLocked();
        return .{ .seq = seq, .session = sc, .line = lc };
    }

    pub fn lastSeqFor(self: *const EventJournal, sid: []const u8) u64 {
        return self.session_seq.get(sid) orelse 0;
    }

    pub fn oldestFor(self: *const EventJournal, sid: []const u8) ?u64 {
        for (self.events.items) |ev| {
            if (ev.session) |es| if (std.mem.eql(u8, es, sid)) return ev.seq;
        }
        return null;
    }
};

pub const AuditEntry = struct {
    seq: u64,
    line: []const u8,
};

pub const AuditPage = struct {
    entries: []const AuditEntry,
    next_after: ?u64 = null,
};

/// Bounded structured audit JSONL log. Callers provide only fixed/safe fields; never headers,
/// tokens, query strings, or bodies.
pub const AuditLog = struct {
    io: Io,
    a: Allocator,
    path: []const u8,
    mutex: Io.Mutex = .init,
    entries: std.ArrayListUnmanaged(AuditEntry) = .empty,
    next_seq: u64 = 1,
    max_entries: usize = DEFAULT_AUDIT_ENTRIES,
    max_bytes: usize = DEFAULT_AUDIT_BYTES,
    approx_bytes: usize = 0,
    disk_bytes: usize = 0,
    pending: usize = 0,

    pub fn init(io: Io, a: Allocator, path: []const u8, max_entries: usize, max_bytes: usize) AuditLog {
        var l = AuditLog{ .io = io, .a = a, .path = path };
        l.max_entries = std.math.clamp(max_entries, 32, 10000);
        l.max_bytes = std.math.clamp(max_bytes, 64 * 1024, 64 * 1024 * 1024);
        l.loadLocked();
        return l;
    }

    fn dropOldestLocked(self: *AuditLog) void {
        if (self.entries.items.len == 0) return;
        const e = self.entries.orderedRemove(0);
        self.approx_bytes -|= e.line.len + 32;
        self.a.free(e.line);
    }

    fn trimLocked(self: *AuditLog) void {
        while (self.entries.items.len > self.max_entries) self.dropOldestLocked();
        while (self.approx_bytes > self.max_bytes and self.entries.items.len > 1) self.dropOldestLocked();
    }

    fn compactLocked(self: *AuditLog) void {
        var tmp = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer tmp.deinit();
        const ta = tmp.allocator();
        var out: std.ArrayList(u8) = .empty;
        for (self.entries.items) |e| {
            out.appendSlice(ta, e.line) catch return;
            out.append(ta, '\n') catch return;
        }
        fsutil.atomicWrite(self.io, ta, self.path, out.items, 0o600) catch return;
        self.disk_bytes = out.items.len;
        self.pending = 0;
    }

    fn loadLocked(self: *AuditLog) void {
        const cap = self.max_bytes +| (128 * 1024);
        const raw = fsutil.readFile(self.io, self.a, self.path, cap) orelse return;
        defer self.a.free(raw);
        self.disk_bytes = raw.len;
        var max_seq: u64 = 0;
        var tmp = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer tmp.deinit();
        const ta = tmp.allocator();
        var it = std.mem.splitScalar(u8, raw, '\n');
        while (it.next()) |line| {
            const t = std.mem.trim(u8, line, " \t\r");
            if (t.len == 0) continue;
            const parsed = JS.parseMaybe(ta, t);
            var seq: u64 = 0;
            if (parsed) |p| {
                const si = JS.intField(p, "seq");
                if (si > 0) seq = @intCast(si);
            }
            if (seq == 0) seq = self.next_seq;
            if (seq >= self.next_seq) self.next_seq = seq + 1;
            if (seq > max_seq) max_seq = seq;
            const copy = self.a.dupe(u8, t) catch continue;
            self.entries.append(self.a, .{ .seq = seq, .line = copy }) catch {
                self.a.free(copy);
                continue;
            };
            self.approx_bytes += t.len + 32;
            self.trimLocked();
        }
        if (self.next_seq <= max_seq) self.next_seq = max_seq + 1;
        if (raw.len > self.max_bytes or self.entries.items.len >= self.max_entries) self.compactLocked();
    }

    pub fn append(self: *AuditLog, value: J) void {
        var tmp = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer tmp.deinit();
        const ta = tmp.allocator();
        var o = JS.obj();
        JS.putInt(ta, &o, "seq", 0) catch return;
        if (value == .object) {
            var it = value.object.iterator();
            while (it.next()) |e| {
                if (std.mem.eql(u8, e.key_ptr.*, "seq")) continue;
                JS.put(ta, &o, e.key_ptr.*, e.value_ptr.*) catch return;
            }
        }
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        const seq = self.next_seq;
        self.next_seq += 1;
        JS.putInt(ta, &o, "seq", @intCast(seq)) catch return;
        const raw = JS.compact(ta, o) catch return;
        const line = self.a.dupe(u8, raw) catch return;
        self.entries.append(self.a, .{ .seq = seq, .line = line }) catch {
            self.a.free(line);
            return;
        };
        self.approx_bytes += line.len + 32;
        self.trimLocked();
        privateAppend(self.io, self.path, line);
        self.disk_bytes +|= line.len + 1;
        self.pending += 1;
        if (self.pending >= 64 or self.disk_bytes > self.max_bytes) self.compactLocked();
    }

    pub fn deinit(self: *AuditLog) void {
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        for (self.entries.items) |e| self.a.free(e.line);
        self.entries.deinit(self.a);
    }

    pub fn page(self: *AuditLog, a: Allocator, after_seq: u64, limit_in: usize) AuditPage {
        const limit = std.math.clamp(limit_in, 1, 500);
        self.mutex.lock(self.io) catch return .{ .entries = &.{} };
        defer self.mutex.unlock(self.io);
        var out: std.ArrayList(AuditEntry) = .empty;
        defer out.deinit(a);
        var has_more = false;
        for (self.entries.items) |e| {
            if (e.seq <= after_seq) continue;
            if (out.items.len >= limit) {
                has_more = true;
                break;
            }
            const copy = a.dupe(u8, e.line) catch break;
            out.append(a, .{ .seq = e.seq, .line = copy }) catch break;
        }
        const next_after: ?u64 = if (has_more and out.items.len > 0) out.items[out.items.len - 1].seq else null;
        return .{ .entries = out.toOwnedSlice(a) catch &.{}, .next_after = next_after };
    }
};

pub const RateDecision = struct {
    allowed: bool = true,
    limit: u32 = 0,
    remaining: u32 = 0,
    retry_after_s: u32 = 0,
};

const Bucket = struct {
    window_start: f64 = 0,
    count: u32 = 0,
};

pub const RateLimiter = struct {
    io: Io,
    a: Allocator,
    mutex: Io.Mutex = .init,
    buckets: std.StringHashMapUnmanaged(Bucket) = .empty,
    window_s: f64 = 60.0,
    max_buckets: usize = 1024,

    pub fn init(io: Io, a: Allocator) RateLimiter {
        return .{ .io = io, .a = a };
    }

    pub fn deinit(self: *RateLimiter) void {
        var it = self.buckets.iterator();
        while (it.next()) |e| self.a.free(e.key_ptr.*);
        self.buckets.deinit(self.a);
    }

    pub fn check(self: *RateLimiter, key: []const u8, limit_in: u32, now: f64) RateDecision {
        if (limit_in == 0) return .{ .allowed = true, .limit = 0 };
        self.mutex.lock(self.io) catch return .{ .allowed = false, .limit = limit_in, .retry_after_s = 1 };
        defer self.mutex.unlock(self.io);
        if (self.buckets.count() >= self.max_buckets and !self.buckets.contains(key)) {
            // Drop one expired window first; a bounded table keeps stale principals from growing memory.
            var victim: ?[]const u8 = null;
            var it = self.buckets.iterator();
            while (it.next()) |e| {
                if (now - e.value_ptr.window_start >= self.window_s * 2.0) {
                    victim = e.key_ptr.*;
                    break;
                }
            }
            if (victim) |vk| {
                _ = self.buckets.remove(vk);
                self.a.free(vk);
            }
            if (self.buckets.count() >= self.max_buckets) return .{ .allowed = false, .limit = limit_in, .retry_after_s = 1 };
        }
        if (self.buckets.getPtr(key)) |b| {
            if (now - b.window_start >= self.window_s or now < b.window_start) {
                b.window_start = now;
                b.count = 0;
            }
            if (b.count >= limit_in) {
                const wait = std.math.clamp(self.window_s - (now - b.window_start), 1.0, self.window_s);
                return .{ .allowed = false, .limit = limit_in, .remaining = 0, .retry_after_s = @intFromFloat(@ceil(wait)) };
            }
            b.count += 1;
            return .{ .allowed = true, .limit = limit_in, .remaining = limit_in - b.count };
        }
        const k = self.a.dupe(u8, key) catch return .{ .allowed = false, .limit = limit_in, .retry_after_s = 1 };
        self.buckets.put(self.a, k, .{ .window_start = now, .count = 1 }) catch {
            self.a.free(k);
            return .{ .allowed = false, .limit = limit_in, .retry_after_s = 1 };
        };
        return .{ .allowed = true, .limit = limit_in, .remaining = limit_in - 1 };
    }
};

fn testDir(a: Allocator) ![]u8 {
    return std.fmt.allocPrint(a, "/tmp/tokencode-web-journal-{s}", .{core.randomHex(std.testing.io, a, 6) catch "000000"});
}

test "event journal persists bounded cursor state across reopen" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const dir = try testDir(a);
    defer fsutil.removeTree(io, dir);
    fsutil.makePath(io, dir);
    const path = try std.fs.path.join(a, &.{ dir, "events.jsonl" });

    var j = EventJournal.init(io, std.testing.allocator, path, 16, 64 * 1024);
    defer j.deinit();
    j.load();
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        const sid: ?[]const u8 = if (i % 2 == 0) "sess-a" else "sess-b";
        const line = try std.fmt.allocPrint(a, "{{\"type\":\"tick\",\"i\":{d}}}", .{i});
        _ = j.appendLocked(sid, line);
    }
    // Bounded memory keeps the latest 16, but the cursor watermark still remembers both sessions.
    try std.testing.expectEqual(@as(usize, 16), j.events.items.len);
    try std.testing.expectEqual(@as(u64, 20), j.next_seq - 1);
    try std.testing.expectEqual(@as(u64, 19), j.lastSeqFor("sess-a"));
    try std.testing.expectEqual(@as(u64, 20), j.lastSeqFor("sess-b"));
    try std.testing.expectEqual(@as(u64, 5), j.oldestFor("sess-a").?);

    var j2 = EventJournal.init(io, std.testing.allocator, path, 16, 64 * 1024);
    defer j2.deinit();
    j2.load();
    try std.testing.expectEqual(@as(usize, 16), j2.events.items.len);
    try std.testing.expectEqual(@as(u64, 21), j2.next_seq);
    try std.testing.expectEqual(@as(u64, 19), j2.lastSeqFor("sess-a"));
    try std.testing.expectEqual(@as(u64, 5), j2.events.items[0].seq);
    const one = j2.appendLocked("sess-a", "{\"type\":\"after-restart\"}").?;
    try std.testing.expectEqual(@as(u64, 21), one.seq);
    // Oversize payloads are replaced with a bounded truncation marker.
    const huge = try a.alloc(u8, MAX_EVENT_BYTES + 10);
    @memset(huge, 'x');
    const truncated = j2.appendLocked("sess-a", huge).?;
    try std.testing.expect(std.mem.indexOf(u8, truncated.line, "truncated") != null);
    try std.testing.expect(truncated.line.len < 128);
    j2.compactLocked();
    const stat = try Io.Dir.cwd().statFile(io, path, .{});
    try std.testing.expect(stat.size <= 64 * 1024);
}

test "audit log is bounded, cursor-paginated, and reloads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const dir = try testDir(a);
    defer fsutil.removeTree(io, dir);
    fsutil.makePath(io, dir);
    const path = try std.fs.path.join(a, &.{ dir, "audit.jsonl" });
    var log = AuditLog.init(io, std.testing.allocator, path, 32, 64 * 1024);
    defer log.deinit();
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        var o = JS.obj();
        try JS.putStr(a, &o, "method", "GET");
        try JS.putStr(a, &o, "path", "/api/v1/health");
        try JS.putInt(a, &o, "status", 200);
        try JS.putStr(a, &o, "tenant", "local");
        log.append(o);
    }
    try std.testing.expect(log.entries.items.len <= 32);
    try std.testing.expect(log.next_seq == 41);
    const p1 = log.page(a, 0, 10);
    try std.testing.expectEqual(@as(usize, 10), p1.entries.len);
    try std.testing.expect(p1.next_after != null);
    try std.testing.expect(std.mem.indexOf(u8, p1.entries[0].line, "\"method\":\"GET\"") != null);
    var log2 = AuditLog.init(io, std.testing.allocator, path, 32, 64 * 1024);
    defer log2.deinit();
    try std.testing.expect(log2.next_seq >= 40);
    try std.testing.expect(log2.entries.items.len > 0);
}

test "rate limiter enforces fixed-window limits and resets" {
    const io = std.testing.io;
    var rl = RateLimiter.init(io, std.testing.allocator);
    defer rl.deinit();
    try std.testing.expect(rl.check("local", 2, 100.0).allowed);
    try std.testing.expect(rl.check("local", 2, 100.1).allowed);
    const denied = rl.check("local", 2, 100.2);
    try std.testing.expect(!denied.allowed);
    try std.testing.expect(denied.retry_after_s >= 59);
    try std.testing.expect(rl.check("tenant-b", 1, 100.2).allowed);
    try std.testing.expect(rl.check("local", 2, 160.3).allowed);
    try std.testing.expect(rl.check("unlimited", 0, 100.0).allowed);
}
