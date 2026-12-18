//! Phase 10C conditional team/webhook adapter primitive: HMAC-signed replay-protected webhooks.
//! No chat-vendor dependency; out-of-process integrations use signed JSON payloads.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const core = @import("core.zig");

pub const MAX_SKEW_S: f64 = 300.0;
pub const MAX_EVENTS: usize = 2000;

fn hmacHex(a: Allocator, secret: []const u8, payload: []const u8) ![]u8 {
    var mac: [std.crypto.auth.hmac.sha2.HmacSha256.mac_length]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, payload, secret);
    return std.fmt.allocPrint(a, "{x}", .{mac});
}

pub fn sign(secret: []const u8, timestamp: []const u8, body: []const u8, out: *[64]u8) []const u8 {
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "{s}.{s}", .{ timestamp, body }) catch return "";
    var mac: [std.crypto.auth.hmac.sha2.HmacSha256.mac_length]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, msg, secret);
    return std.fmt.bufPrint(out, "{x}", .{mac}) catch "";
}

pub fn verifySignature(secret: []const u8, timestamp: []const u8, body: []const u8, signature: []const u8) bool {
    var buf: [64]u8 = undefined;
    const expected = sign(secret, timestamp, body, &buf);
    if (expected.len == 0) return false;
    const sig = if (std.mem.startsWith(u8, signature, "sha256=")) signature["sha256=".len..] else signature;
    if (sig.len != expected.len) return false;
    var acc: u8 = 0;
    for (sig, expected) |x, y| acc |= x ^ y;
    return acc == 0;
}

pub fn timestampFresh(timestamp_s: []const u8, now_s: f64, skew_s: f64) bool {
    const ts = std.fmt.parseFloat(f64, timestamp_s) catch return false;
    if (!std.math.isFinite(ts)) return false;
    return @abs(now_s - ts) <= skew_s;
}

pub const Store = struct {
    io: Io,
    a: Allocator,
    mutex: Io.Mutex = .init,
    seen: std.StringHashMapUnmanaged(f64) = .empty,
    next_seq: u64 = 1,
    max_events: usize = MAX_EVENTS,

    pub fn init(io: Io, a: Allocator) Store {
        return .{ .io = io, .a = a };
    }

    fn pruneLocked(self: *Store, now: f64) void {
        if (self.seen.count() < self.max_events) return;
        var oldest_key: ?[]const u8 = null;
        var oldest: f64 = std.math.inf(f64);
        var it = self.seen.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* < oldest) {
                oldest = e.value_ptr.*;
                oldest_key = e.key_ptr.*;
            }
        }
        if (oldest_key) |k| _ = self.seen.remove(k);
        _ = now;
    }

    /// Returns false when the event id was already accepted (replay) or the store is full.
    pub fn accept(self: *Store, event_id: []const u8) bool {
        if (event_id.len == 0 or event_id.len > 200) return false;
        self.mutex.lock(self.io) catch return false;
        defer self.mutex.unlock(self.io);
        if (self.seen.contains(event_id)) return false;
        self.pruneLocked(core.now());
        if (self.seen.count() >= self.max_events) return false;
        const key = self.a.dupe(u8, event_id) catch return false;
        self.seen.put(self.a, key, core.now()) catch return false;
        return true;
    }

    pub fn verifyAndAccept(self: *Store, secret: []const u8, timestamp: []const u8, signature: []const u8, event_id: []const u8, body: []const u8, now: f64) union(enum) { ok: void, err: []const u8 } {
        if (secret.len == 0) return .{ .err = "webhook secret is not configured" };
        if (!timestampFresh(timestamp, now, MAX_SKEW_S)) return .{ .err = "webhook timestamp is outside the allowed window" };
        if (!verifySignature(secret, timestamp, body, signature)) return .{ .err = "invalid webhook signature" };
        if (!self.accept(event_id)) return .{ .err = "duplicate or replayed webhook event" };
        return .{ .ok = {} };
    }
};

/// Optional outbound team notification helper: signs and posts JSON to a trusted webhook URL.
pub fn postSigned(io: Io, a: Allocator, url: []const u8, secret: []const u8, event: J) union(enum) { ok: u16, err: []const u8 } {
    const http = @import("providers/http.zig");
    const ts = std.fmt.allocPrint(a, "{d}", .{@as(i64, @intFromFloat(core.now()))}) catch return .{ .err = "out of memory" };
    const body = JS.compact(a, event) catch return .{ .err = "out of memory" };
    var sigbuf: [64]u8 = undefined;
    const sig = sign(secret, ts, body, &sigbuf);
    const sig_header = std.fmt.allocPrint(a, "sha256={s}", .{sig}) catch return .{ .err = "out of memory" };
    const headers = [_]std.http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "X-TokenCode-Timestamp", .value = ts },
        .{ .name = "X-TokenCode-Signature", .value = sig_header },
    };
    switch (http.requestSimple(io, a, .POST, url, &headers, body) catch |e| return .{ .err = @errorName(e) }) {
        .response => |r| return .{ .ok = r.status },
        .failed => |m| return .{ .err = m },
        .cancelled => return .{ .err = "cancelled" },
    }
}

test "webhook HMAC verification, timestamp window and replay protection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const body = "{\"event\":\"ping\"}";
    const ts = "1700000000";
    var sigbuf: [64]u8 = undefined;
    const sig = sign("s3cret", ts, body, &sigbuf);
    try std.testing.expect(verifySignature("s3cret", ts, body, sig));
    try std.testing.expect(!verifySignature("wrong", ts, body, sig));
    try std.testing.expect(timestampFresh(ts, 1700000010, MAX_SKEW_S));
    try std.testing.expect(!timestampFresh(ts, 1700001000, MAX_SKEW_S));
    var store = Store.init(io, a);
    const sig_h = try std.fmt.allocPrint(a, "sha256={s}", .{sig});
    try std.testing.expect(store.verifyAndAccept("s3cret", ts, sig_h, "evt-1", body, 1700000010) == .ok);
    try std.testing.expect(store.verifyAndAccept("s3cret", ts, sig_h, "evt-1", body, 1700000010) == .err);
    try std.testing.expect(store.verifyAndAccept("s3cret", ts, sig_h, "evt-2", body, 1700000010) == .ok);
    try std.testing.expect(store.verifyAndAccept("s3cret", ts, "deadbeef", "evt-3", body, 1700000010) == .err);
}
