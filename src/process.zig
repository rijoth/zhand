//! Child-process helpers: polling waits with timeouts/cancellation, process-group kills, cleanup.

const std = @import("std");
const Io = std.Io;
const core = @import("core.zig");

const c = std.c;
const W = std.posix.W;

pub const TermInfo = struct {
    code: ?i32 = null,
    signal: ?i32 = null,
    timed_out: bool = false,
    cancelled: bool = false,
};

fn closeChildFiles(child: *std.process.Child, io: Io) void {
    if (child.stdin) |f| f.close(io);
    if (child.stdout) |f| f.close(io);
    if (child.stderr) |f| f.close(io);
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
}

fn decodeStatus(status: c_int) struct { code: ?i32, signal: ?i32 } {
    const s: u32 = @bitCast(status);
    if (W.IFEXITED(s)) return .{ .code = @intCast(W.EXITSTATUS(s)), .signal = null };
    if (W.IFSIGNALED(s)) return .{ .code = null, .signal = @intCast(@intFromEnum(W.TERMSIG(s))) };
    return .{ .code = null, .signal = null };
}

fn reapBlocking(pid: std.posix.pid_t) c_int {
    var status: c_int = 0;
    while (true) {
        const r = c.waitpid(pid, &status, 0);
        if (r == pid) return status;
        if (r == -1) {
            // EINTR or already reaped; stop.
            return status;
        }
    }
}

/// Polls for child exit until the timeout or cancellation; on either, kills the child's process group.
pub fn waitChild(io: Io, child: *std.process.Child, timeout_s: ?f64, watch_cancel: bool) TermInfo {
    const pid = child.id orelse return .{};
    const start = core.now();
    var status: c_int = 0;
    while (true) {
        const r = c.waitpid(pid, &status, W.NOHANG);
        if (r == pid) {
            const d = decodeStatus(status);
            closeChildFiles(child, io);
            child.id = null;
            return .{ .code = d.code, .signal = d.signal };
        }
        if (r == -1) {
            closeChildFiles(child, io);
            child.id = null;
            return .{};
        }
        const cancelled = watch_cancel and core.requested();
        const timed_out = timeout_s != null and (core.now() - start) >= timeout_s.?;
        if (cancelled or timed_out) {
            std.posix.kill(-pid, .KILL) catch {};
            const st = reapBlocking(pid);
            const d = decodeStatus(st);
            closeChildFiles(child, io);
            child.id = null;
            return .{ .code = d.code, .signal = d.signal, .timed_out = timed_out and !cancelled, .cancelled = cancelled };
        }
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
}

pub fn killGroup(pid: std.posix.pid_t) void {
    std.posix.kill(-pid, .KILL) catch {};
}
