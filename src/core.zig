//! Core values used everywhere: time, IDs, hashing, randomness, cancellation.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const version = "0.2.2";

// ---- cancellation ------------------------------------------------------------------------------------------- //

pub var cancel_requested = std.atomic.Value(bool).init(false);
/// Optional per-thread request cancellation token set by concurrent transports (SDK JSON-RPC).
/// The process-wide flag above still cancels everything (SIGINT / TUI stop).
pub threadlocal var request_cancel: ?*std.atomic.Value(bool) = null;

/// Open sockets belonging to in-flight HTTP requests. A blocking network read cannot poll the
/// cancellation flag, so SIGINT/stop shuts these sockets down to unblock the reader promptly.
const SOCKET_SLOTS = 128;
var sockets_mutex: Io.Mutex = .init;
var active_sockets: [SOCKET_SLOTS]std.posix.fd_t = [_]std.posix.fd_t{-1} ** SOCKET_SLOTS;

pub fn registerSocket(io: Io, fd: std.posix.fd_t) void {
    if (fd < 0) return;
    sockets_mutex.lockUncancelable(io);
    defer sockets_mutex.unlock(io);
    for (active_sockets) |slot| {
        if (slot == fd) return;
    }
    for (&active_sockets) |*slot| {
        if (slot.* == -1) {
            slot.* = fd;
            return;
        }
    }
}

pub fn unregisterSocket(io: Io, fd: std.posix.fd_t) void {
    if (fd < 0) return;
    sockets_mutex.lockUncancelable(io);
    defer sockets_mutex.unlock(io);
    for (&active_sockets) |*slot| {
        if (slot.* == fd) slot.* = -1;
    }
}

/// Shut down every tracked socket so blocked reads/writes return immediately. Streams that
/// hit this are mapped to `cancelled` by callers checking `requested()`.
pub fn shutdownActiveSockets(io: Io) void {
    sockets_mutex.lockUncancelable(io);
    defer sockets_mutex.unlock(io);
    for (active_sockets) |fd| {
        if (fd >= 0) _ = std.c.shutdown(fd, std.c.SHUT.RDWR);
    }
}

pub fn requested() bool {
    if (cancel_requested.load(.acquire)) return true;
    if (request_cancel) |token| return token.load(.acquire);
    return false;
}

pub fn setRequestCancel(token: ?*std.atomic.Value(bool)) void {
    request_cancel = token;
}

pub fn request() void {
    cancel_requested.store(true, .release);
}

pub fn clear() void {
    cancel_requested.store(false, .release);
}

fn sigHandler(_: std.posix.SIG) callconv(.c) void {
    cancel_requested.store(true, .release);
}

var watcher_started = std.atomic.Value(bool).init(false);

fn cancelWatcher(io: Io) void {
    while (true) {
        io.sleep(.fromMilliseconds(20), .awake) catch {};
        if (cancel_requested.load(.acquire)) shutdownActiveSockets(io);
    }
}

pub fn installSigint(io: Io) void {
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = sigHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    if (watcher_started.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
    const watcher = std.Thread.spawn(.{}, cancelWatcher, .{io}) catch {
        watcher_started.store(false, .release);
        return;
    };
    watcher.detach();
}

/// Sleeps in short slices so Ctrl-C interrupts the wait. False when cancelled.
pub fn sleep(io: Io, seconds: f64) bool {
    if (seconds <= 0) return !requested();
    var left_ns: i64 = @intFromFloat(seconds * 1e9);
    while (left_ns > 0) {
        if (requested()) return false;
        const slice: i64 = @min(left_ns, 50 * std.time.ns_per_ms);
        io.sleep(.fromNanoseconds(slice), .awake) catch {
            if (requested()) return false;
        };
        left_ns -= slice;
    }
    return !requested();
}

// ---- time --------------------------------------------------------------------------------------------------- //

const timespec = extern struct { tv_sec: c_long, tv_nsec: c_long };
extern "c" fn clock_gettime(clk_id: c_int, tp: *timespec) c_int;

/// Seconds since the Unix epoch as a float (CLOCK_REALTIME).
pub fn now() f64 {
    var ts: timespec = undefined;
    if (clock_gettime(0, &ts) != 0) return 0;
    return @as(f64, @floatFromInt(ts.tv_sec)) + @as(f64, @floatFromInt(ts.tv_nsec)) / 1e9;
}

pub const Tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};

extern "c" fn localtime_r(timep: *const c_long, result: *Tm) ?*Tm;
extern "c" fn gmtime_r(timep: *const c_long, result: *Tm) ?*Tm;

pub const LocalTime = struct {
    year: i32,
    month: u32,
    day: u32,
    hour: u32,
    minute: u32,
    second: u32,
    gmtoff: i64,

    pub fn compact(self: LocalTime, a: Allocator) ![]u8 {
        return std.fmt.allocPrint(a, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{ @as(u32, @intCast(@max(self.year, 0))), self.month, self.day, self.hour, self.minute, self.second });
    }

    pub fn date(self: LocalTime, a: Allocator) ![]u8 {
        return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(@max(self.year, 0))), self.month, self.day });
    }

    pub fn minutes(self: LocalTime, a: Allocator) ![]u8 {
        return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ @as(u32, @intCast(@max(self.year, 0))), self.month, self.day, self.hour, self.minute });
    }

    pub fn clock(self: LocalTime, a: Allocator) ![]u8 {
        return std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}:{d:0>2}", .{ self.hour, self.minute, self.second });
    }

    pub fn iso(self: LocalTime, a: Allocator) ![]u8 {
        const off_abs: u32 = @intCast(if (self.gmtoff < 0) -self.gmtoff else self.gmtoff);
        const h = off_abs / 3600;
        const m = (off_abs % 3600) / 60;
        return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}{c}{d:0>2}{d:0>2}", .{
            @as(u32, @intCast(@max(self.year, 0))),              self.month, self.day, self.hour, self.minute, self.second,
            if (self.gmtoff < 0) @as(u8, '-') else @as(u8, '+'), h,          m,
        });
    }
};

pub fn localTime(seconds: f64) LocalTime {
    const secs: c_long = @intFromFloat(@floor(seconds));
    var tm: Tm = std.mem.zeroes(Tm);
    _ = localtime_r(&secs, &tm);
    return .{
        .year = tm.tm_year + 1900,
        .month = @intCast(tm.tm_mon + 1),
        .day = @intCast(tm.tm_mday),
        .hour = @intCast(tm.tm_hour),
        .minute = @intCast(tm.tm_min),
        .second = @intCast(tm.tm_sec),
        .gmtoff = @intCast(tm.tm_gmtoff),
    };
}

pub fn isoUtc(a: Allocator, seconds: f64) ![]u8 {
    const secs: c_long = @intFromFloat(@floor(seconds));
    var tm: Tm = std.mem.zeroes(Tm);
    _ = gmtime_r(&secs, &tm);
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        @as(u32, @intCast(tm.tm_year + 1900)), @as(u32, @intCast(tm.tm_mon + 1)), @as(u32, @intCast(tm.tm_mday)),
        @as(u32, @intCast(tm.tm_hour)),        @as(u32, @intCast(tm.tm_min)),     @as(u32, @intCast(tm.tm_sec)),
    });
}

// ---- hashing & random --------------------------------------------------------------------------------------- //

pub fn sha256Hex(a: Allocator, data: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.allocPrint(a, "{x}", .{digest});
}

pub fn randomBytes(io: Io, buf: []u8) void {
    io.random(buf);
}

pub fn randomHex(io: Io, a: Allocator, n: usize) ![]u8 {
    const bytes = try a.alloc(u8, n);
    defer a.free(bytes);
    io.random(bytes);
    return std.fmt.allocPrint(a, "{x}", .{bytes});
}

pub fn uuid4Hex(io: Io, a: Allocator) ![]u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    return std.fmt.allocPrint(a, "{x}", .{bytes});
}

pub fn dashedUuid(a: Allocator, hex: []const u8) ![]u8 {
    if (hex.len != 32) return a.dupe(u8, hex);
    return std.fmt.allocPrint(a, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] });
}

// ---- UTF-8 -------------------------------------------------------------------------------------------------- //

pub const Utf8Step = struct {
    /// Decoded codepoint, or null when the bytes are invalid and become one U+FFFD.
    cp: ?u21,
    /// Bytes consumed: the validated sequence, or the Unicode maximal invalid subpart.
    len: usize,
};

/// Decodes one UTF-8 sequence the way Rust's `String::from_utf8_lossy` does: an invalid sequence
/// reports `cp == null` and consumes its maximal subpart, so raw process/file bytes can never
/// trap a later JSON write or text routine.
pub fn utf8Step(bytes: []const u8) Utf8Step {
    if (bytes.len == 0) return .{ .cp = null, .len = 0 };
    const b0 = bytes[0];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    if (b0 == 0xc0 or b0 == 0xc1 or b0 >= 0xf5) return .{ .cp = null, .len = 1 };
    const want: usize = std.unicode.utf8ByteSequenceLength(b0) catch return .{ .cp = null, .len = 1 };
    if (bytes.len < 2) return .{ .cp = null, .len = 1 };
    const b1 = bytes[1];
    const b1_ok = switch (b0) {
        0xe0 => b1 >= 0xa0 and b1 <= 0xbf,
        0xed => b1 >= 0x80 and b1 <= 0x9f,
        0xf0 => b1 >= 0x90 and b1 <= 0xbf,
        0xf4 => b1 >= 0x80 and b1 <= 0x8f,
        else => b1 >= 0x80 and b1 <= 0xbf,
    };
    if (!b1_ok) return .{ .cp = null, .len = 1 };
    if (want == 2) {
        const cp: u21 = (@as(u21, b0 & 0x1f) << 6) | @as(u21, b1 & 0x3f);
        return .{ .cp = cp, .len = 2 };
    }
    if (bytes.len < 3) return .{ .cp = null, .len = 2 };
    const b2 = bytes[2];
    if (b2 & 0xc0 != 0x80) return .{ .cp = null, .len = 2 };
    if (want == 3) {
        const cp: u21 = (@as(u21, b0 & 0x0f) << 12) | (@as(u21, b1 & 0x3f) << 6) | @as(u21, b2 & 0x3f);
        return .{ .cp = cp, .len = 3 };
    }
    if (bytes.len < 4) return .{ .cp = null, .len = 3 };
    const b3 = bytes[3];
    if (b3 & 0xc0 != 0x80) return .{ .cp = null, .len = 3 };
    const cp: u21 = (@as(u21, b0 & 0x07) << 18) | (@as(u21, b1 & 0x3f) << 12) | (@as(u21, b2 & 0x3f) << 6) | @as(u21, b3 & 0x3f);
    return .{ .cp = cp, .len = 4 };
}

/// Rust's `String::from_utf8_lossy`: invalid byte sequences become U+FFFD so raw command/file
/// bytes remain safe to store in JSON and the transcript.
pub fn lossyUtf8(a: Allocator, bytes: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return a.dupe(u8, bytes);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, bytes.len);
    var i: usize = 0;
    while (i < bytes.len) {
        const step = utf8Step(bytes[i..]);
        if (step.cp == null) {
            try out.appendSlice(a, "\xef\xbf\xbd");
        } else {
            try out.appendSlice(a, bytes[i .. i + step.len]);
        }
        i += step.len;
    }
    return out.toOwnedSlice(a);
}

/// Returns `bytes` unchanged when valid UTF-8, otherwise its lossy decoding (or the original
/// slice when the allocator fails). For text boundaries that must never trap.
pub fn lossyUtf8OrSelf(a: Allocator, bytes: []const u8) []const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    return lossyUtf8(a, bytes) catch bytes;
}

pub fn int(n: anytype) i64 {
    return @intCast(n);
}

pub fn addInt(meta: *std.json.Value, a: Allocator, key: []const u8, n: i64) !void {
    const cur = if (meta.object.get(key)) |v| @import("json.zig").intOf(v) else 0;
    try meta.object.put(a, key, .{ .integer = cur + n });
}

pub fn addFloat(meta: *std.json.Value, a: Allocator, key: []const u8, x: f64) !void {
    const cur = if (meta.object.get(key)) |v| (@import("json.zig").number(v) orelse 0.0) else 0.0;
    try meta.object.put(a, key, .{ .float = cur + x });
}
