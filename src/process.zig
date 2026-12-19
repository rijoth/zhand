//! Child-process helpers: polling waits with timeouts/cancellation, process-group kills,
//! subreaper-based process-tree cleanup, and cleanup-uncertainty reporting.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const core = @import("core.zig");

const c = std.c;
const W = std.posix.W;
const linux = std.os.linux;

pub const CleanupInfo = struct {
    supported: bool = false,
    descendants_seen: usize = 0,
    descendants_killed: usize = 0,
    daemonized: usize = 0,
    uncertain: bool = false,
    detail: []const u8 = "",
};

pub const TermInfo = struct {
    code: ?i32 = null,
    signal: ?i32 = null,
    timed_out: bool = false,
    cancelled: bool = false,
    cleanup: CleanupInfo = .{},
};

const ProcEntry = struct {
    pid: i32,
    ppid: i32,
    pgrp: i32,
    session: i32,
    start: u64,
    zombie: bool,
};

const PidRef = struct { pid: i32 = 0, start: u64 = 0 };

const MAX_SCAN = 1024;
const MAX_REFS = 512;
const MAX_ROOTS = 64;

var roots_mutex: Io.Mutex = .init;
var active_roots: [MAX_ROOTS]i32 = [_]i32{0} ** MAX_ROOTS;

fn registerRoot(io: Io, pid: i32) void {
    roots_mutex.lockUncancelable(io);
    defer roots_mutex.unlock(io);
    for (&active_roots) |*slot| {
        if (slot.* == 0) {
            slot.* = pid;
            return;
        }
    }
}

fn unregisterRoot(io: Io, pid: i32) void {
    roots_mutex.lockUncancelable(io);
    defer roots_mutex.unlock(io);
    for (&active_roots) |*slot| {
        if (slot.* == pid) {
            slot.* = 0;
            return;
        }
    }
}

fn isActiveRoot(io: Io, pid: i32) bool {
    roots_mutex.lockUncancelable(io);
    defer roots_mutex.unlock(io);
    for (active_roots) |slot| if (slot == pid) return true;
    return false;
}

fn setSubreaper() bool {
    if (builtin.os.tag != .linux) return false;
    // PR_SET_CHILD_SUBREAPER = 36. Orphaned descendants reparent to us instead of PID 1.
    const r = linux.syscall5(.prctl, 36, 1, 0, 0, 0);
    return @as(isize, @bitCast(r)) == 0;
}

/// Install process-wide subreaper state early so a just-spawned child that daemonizes before
/// `waitChild` is entered still reparents to this process rather than PID 1.
pub fn init() void {
    _ = setSubreaper();
}

pub fn cleanupSummary(info: CleanupInfo, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "descendants seen={d} killed={d} daemonized={d} uncertain={s}{s}{s}", .{
        info.descendants_seen,
        info.descendants_killed,
        info.daemonized,
        if (info.uncertain) "yes" else "no",
        if (info.detail.len != 0) " detail=" else "",
        info.detail,
    }) catch "cleanup status unavailable";
}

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
        if (r == -1) return status;
    }
}

fn readProcStat(pid: i32) ?ProcEntry {
    if (pid <= 0) return null;
    var path_buf: [64:0]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/stat", .{pid}) catch return null;
    // Use the raw libc read: a process can exit between listing /proc and reading its stat,
    // which returns ESRCH; std.Io's reader treats ESRCH as an unexpected errno (debug trace).
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var content: [2048]u8 = undefined;
    var n: usize = 0;
    while (n < content.len) {
        const got = std.c.read(fd, content[n..].ptr, content.len - n);
        if (got <= 0) break;
        n += @intCast(got);
    }
    const raw = content[0..n];
    const close = std.mem.lastIndexOfScalar(u8, raw, ')') orelse return null;
    const rest = raw[close + 1 ..];
    var it = std.mem.tokenizeAny(u8, rest, " \t\r\n");
    var state: u8 = 0;
    var ppid: i32 = 0;
    var pgrp: i32 = 0;
    var session: i32 = 0;
    var start: u64 = 0;
    var idx: usize = 0;
    while (it.next()) |tok| : (idx += 1) {
        switch (idx) {
            0 => if (tok.len != 0) {
                state = tok[0];
            },
            1 => ppid = std.fmt.parseInt(i32, tok, 10) catch return null,
            2 => pgrp = std.fmt.parseInt(i32, tok, 10) catch return null,
            3 => session = std.fmt.parseInt(i32, tok, 10) catch return null,
            19 => {
                start = std.fmt.parseInt(u64, tok, 10) catch return null;
                break;
            },
            else => {},
        }
    }
    if (idx < 19) return null;
    return .{ .pid = pid, .ppid = ppid, .pgrp = pgrp, .session = session, .start = start, .zombie = state == 'Z' };
}

/// Snapshot /proc into a fixed stack buffer. Returns null when /proc cannot be scanned or the
/// process table exceeds the audit capacity, which forces cleanup uncertainty reporting.
fn scanProcs(io: Io, buf: []ProcEntry) ?usize {
    if (builtin.os.tag != .linux) return null;
    var dir = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (true) {
        const ent = it.next(io) catch return null;
        if (ent == null) break;
        const name = ent.?.name;
        var numeric = name.len > 0;
        for (name) |ch| if (ch < '0' or ch > '9') {
            numeric = false;
            break;
        };
        if (!numeric) continue;
        const pid = std.fmt.parseInt(i32, name, 10) catch continue;
        const st = readProcStat(pid) orelse continue;
        if (n >= buf.len) return null;
        buf[n] = st;
        n += 1;
    }
    return n;
}

fn refsContainExact(refs: []const PidRef, pid: i32, start: u64) bool {
    for (refs) |r| if (r.pid == pid and r.start == start) return true;
    return false;
}

fn addRef(refs: []PidRef, count: *usize, pid: i32, start: u64) bool {
    if (refsContainExact(refs[0..count.*], pid, start)) return false;
    if (count.* >= refs.len) return false;
    refs[count.*] = .{ .pid = pid, .start = start };
    count.* += 1;
    return true;
}

fn baselineDirectChildren(io: Io, self_pid: i32, refs: []PidRef) ?usize {
    var entries: [MAX_SCAN]ProcEntry = undefined;
    const n = scanProcs(io, &entries) orelse return null;
    var count: usize = 0;
    for (entries[0..n]) |e| {
        if (e.ppid == self_pid) _ = addRef(refs, &count, e.pid, e.start);
    }
    return count;
}

fn reapNonBlocking(pid: i32) void {
    var status: c_int = 0;
    _ = c.waitpid(pid, &status, W.NOHANG);
}

/// Kill (and reap where possible) newly adopted children of this process. Adopted processes are
/// direct children not present in the pre-wait baseline and not other active wait roots.
fn cleanupAdopted(io: Io, self_pid: i32, root_start: u64, root_pgrp: i32, baseline: []const PidRef, seen: *[MAX_REFS]PidRef, seen_count: *usize, info: *CleanupInfo) void {
    var killed_refs: [MAX_REFS]PidRef = undefined;
    var killed_count: usize = 0;
    var pass: usize = 0;
    while (pass < 8) : (pass += 1) {
        var entries: [MAX_SCAN]ProcEntry = undefined;
        const n = scanProcs(io, &entries) orelse {
            info.uncertain = true;
            info.detail = "process table scan failed during cleanup";
            return;
        };
        var found: [256]ProcEntry = undefined;
        var found_count: usize = 0;
        for (entries[0..n]) |e| {
            if (e.ppid != self_pid) continue;
            if (refsContainExact(baseline, e.pid, e.start)) continue;
            if (isActiveRoot(io, e.pid)) continue;
            // A child that predates the target cannot be its descendant.
            if (e.start < root_start) continue;
            if (found_count < found.len) {
                found[found_count] = e;
                found_count += 1;
            } else {
                info.uncertain = true;
                info.detail = "too many descendants to audit";
            }
        }
        if (found_count == 0) break;
        var progress = false;
        var pending: [256]PidRef = undefined;
        var pending_count: usize = 0;
        for (found[0..found_count]) |e| {
            const first_seen = addRef(seen, seen_count, e.pid, e.start);
            if (first_seen) {
                info.descendants_seen += 1;
                if (e.pgrp != root_pgrp) info.daemonized += 1;
            }
            if (e.zombie) {
                reapNonBlocking(e.pid);
                progress = true;
                continue;
            }
            std.posix.kill(e.pid, .KILL) catch |err| switch (err) {
                error.ProcessNotFound => continue,
                error.PermissionDenied => {
                    info.uncertain = true;
                    info.detail = "permission denied killing a descendant";
                    continue;
                },
                else => {
                    info.uncertain = true;
                    info.detail = "failed to kill a descendant";
                    continue;
                },
            };
            pending[pending_count] = .{ .pid = e.pid, .start = e.start };
            pending_count += 1;
            progress = true;
        }
        // Reap and verify killed descendants. A process that survives SIGKILL (for example an
        // uninterruptible task) makes cleanup uncertainty explicit instead of being ignored.
        var still_alive = false;
        for (pending[0..pending_count]) |ref| {
            var tries: usize = 0;
            var gone = false;
            while (tries < 100) : (tries += 1) {
                const st = readProcStat(ref.pid);
                if (st == null) {
                    gone = true;
                    break;
                }
                if (st.?.start != ref.start) {
                    gone = true;
                    break;
                }
                if (st.?.zombie) {
                    reapNonBlocking(ref.pid);
                    gone = true;
                    break;
                }
                io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            if (gone) {
                if (addRef(&killed_refs, &killed_count, ref.pid, ref.start)) info.descendants_killed += 1;
            } else {
                still_alive = true;
                info.uncertain = true;
                info.detail = "descendant survived SIGKILL";
            }
        }
        if (still_alive) return;
        if (!progress) break;
    }
    // Final audit: if any new adopted child remains, report uncertainty rather than pretending.
    var entries: [MAX_SCAN]ProcEntry = undefined;
    if (scanProcs(io, &entries)) |n| {
        for (entries[0..n]) |e| {
            if (e.ppid == self_pid and !refsContainExact(baseline, e.pid, e.start) and !isActiveRoot(io, e.pid) and e.start >= root_start) {
                info.uncertain = true;
                info.detail = "descendant remained after cleanup";
                return;
            }
        }
    } else {
        info.uncertain = true;
        info.detail = "final process table scan failed";
    }
}

/// On timeout/cancel, descendants still parented under the live root are findable via /proc even
/// without a subreaper. Collect and kill them before the root is reaped (also catches setsid()).
fn killLiveDescendants(io: Io, root_pid: i32, root_start: u64, seen: *[MAX_REFS]PidRef, seen_count: *usize) void {
    var entries: [MAX_SCAN]ProcEntry = undefined;
    const n = scanProcs(io, &entries) orelse return;
    var selected: [MAX_SCAN]bool = [_]bool{false} ** MAX_SCAN;
    var changed = true;
    while (changed) {
        changed = false;
        for (entries[0..n], 0..) |e, i| {
            if (selected[i]) continue;
            if (e.start < root_start) continue;
            if (e.pid == root_pid) {
                selected[i] = true;
                changed = true;
                continue;
            }
            for (entries[0..n], 0..) |p, j| {
                if (!selected[j]) continue;
                if (e.ppid == p.pid) {
                    selected[i] = true;
                    changed = true;
                    break;
                }
            }
        }
    }
    for (entries[0..n], 0..) |e, i| {
        if (!selected[i] or e.pid == root_pid or e.zombie) continue;
        _ = addRef(seen, seen_count, e.pid, e.start);
        std.posix.kill(e.pid, .KILL) catch {};
    }
}

/// Polls for child exit until the timeout or cancellation; on either, kills the child's process
/// group. After exit (normal, timeout, or cancel) cleans up remaining/adopted descendants and
/// records whether that cleanup could be verified.
pub fn waitChild(io: Io, child: *std.process.Child, timeout_s: ?f64, watch_cancel: bool) TermInfo {
    const pid = child.id orelse return .{};
    const start = core.now();
    var status: c_int = 0;
    const self_pid: i32 = @intCast(c.getpid());
    const subreaper_ok = setSubreaper();
    registerRoot(io, pid);
    defer unregisterRoot(io, pid);
    var baseline: [MAX_REFS]PidRef = undefined;
    var baseline_count: usize = 0;
    var info = CleanupInfo{ .supported = builtin.os.tag == .linux };
    if (builtin.os.tag == .linux) {
        if (baselineDirectChildren(io, self_pid, &baseline)) |count| {
            baseline_count = count;
        } else {
            info.uncertain = true;
            info.detail = "baseline process table scan failed";
        }
    }
    const root_stat = readProcStat(pid);
    const root_start: u64 = if (root_stat) |st| st.start else 0;
    const root_pgrp: i32 = if (root_stat) |st| st.pgrp else pid;
    var seen: [MAX_REFS]PidRef = undefined;
    var seen_count: usize = 0;
    if (builtin.os.tag == .linux and !subreaper_ok) {
        info.uncertain = true;
        if (info.detail.len == 0) info.detail = "subreaper unavailable; daemonized descendants may escape";
    }
    while (true) {
        const r = c.waitpid(pid, &status, W.NOHANG);
        if (r == pid) {
            const d = decodeStatus(status);
            closeChildFiles(child, io);
            child.id = null;
            if (builtin.os.tag == .linux) {
                cleanupAdopted(io, self_pid, root_start, root_pgrp, baseline[0..baseline_count], &seen, &seen_count, &info);
            }
            return .{ .code = d.code, .signal = d.signal, .cleanup = info };
        }
        if (r == -1) {
            closeChildFiles(child, io);
            child.id = null;
            if (builtin.os.tag == .linux) {
                cleanupAdopted(io, self_pid, root_start, root_pgrp, baseline[0..baseline_count], &seen, &seen_count, &info);
            }
            return .{ .cleanup = info };
        }
        const cancelled = watch_cancel and core.requested();
        const timed_out = timeout_s != null and (core.now() - start) >= timeout_s.?;
        if (cancelled or timed_out) {
            // With a subreaper, escaped descendants reparent to us after the root is reaped and
            // the normal adopted-child audit handles them with accurate kill accounting. Only
            // fall back to pre-kill /proc enumeration when subreaper setup was unavailable.
            if (builtin.os.tag == .linux and !subreaper_ok) killLiveDescendants(io, pid, root_start, &seen, &seen_count);
            std.posix.kill(-pid, .KILL) catch {};
            const st = reapBlocking(pid);
            const d = decodeStatus(st);
            closeChildFiles(child, io);
            child.id = null;
            if (builtin.os.tag == .linux) {
                cleanupAdopted(io, self_pid, root_start, root_pgrp, baseline[0..baseline_count], &seen, &seen_count, &info);
            }
            return .{ .code = d.code, .signal = d.signal, .timed_out = timed_out and !cancelled, .cancelled = cancelled, .cleanup = info };
        }
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
}

pub fn killGroup(pid: std.posix.pid_t) void {
    std.posix.kill(-pid, .KILL) catch {};
}

test "waitChild kills daemonized descendants and reports cleanup" {
    const io = std.testing.io;
    init();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rnd = core.randomHex(io, a, 6) catch "000000";
    const dir = try std.fmt.allocPrint(a, "/tmp/zhand-proctree-{s}", .{rnd});
    defer fsutil_removeTree(io, dir);
    Io.Dir.cwd().createDirPath(io, dir) catch return error.TestUnexpectedResult;
    const pidfile = try std.fmt.allocPrint(a, "{s}/daemon.pid", .{dir});
    const cmd = try std.fmt.allocPrint(a, "/usr/bin/setsid /bin/sh -c 'echo $$ > {s}; exec sleep 60' >/dev/null 2>&1 & sleep 0.2", .{pidfile});
    var child = std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", cmd },
        .cwd = .{ .path = dir },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    }) catch return error.TestUnexpectedResult;
    const term = waitChild(io, &child, 5, false);
    try std.testing.expectEqual(@as(?i32, 0), term.code);
    try std.testing.expect(!term.timed_out and !term.cancelled);
    try std.testing.expect(term.cleanup.supported);
    try std.testing.expect(term.cleanup.descendants_seen >= 1);
    try std.testing.expect(term.cleanup.daemonized >= 1);
    try std.testing.expect(term.cleanup.descendants_killed >= 1);
    try std.testing.expect(!term.cleanup.uncertain);
    const raw = Io.Dir.cwd().readFileAlloc(io, pidfile, a, .limited(64)) catch return error.TestUnexpectedResult;
    const pid = std.fmt.parseInt(i32, std.mem.trim(u8, raw, " \t\r\n"), 10) catch return error.TestUnexpectedResult;
    try std.testing.expect(pid > 1);
    try std.testing.expect(!fsutil_exists(io, try std.fmt.allocPrint(a, "/proc/{d}", .{pid})));
}

fn fsutil_removeTree(io: Io, path: []const u8) void {
    Io.Dir.cwd().deleteTree(io, path) catch {};
}

fn fsutil_exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

test "waitChild timeout kills daemonized descendants without changing timeout semantics" {
    const io = std.testing.io;
    init();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rnd = core.randomHex(io, a, 6) catch "000000";
    const dir = try std.fmt.allocPrint(a, "/tmp/zhand-proctree-timeout-{s}", .{rnd});
    defer fsutil_removeTree(io, dir);
    Io.Dir.cwd().createDirPath(io, dir) catch return error.TestUnexpectedResult;
    const pidfile = try std.fmt.allocPrint(a, "{s}/daemon.pid", .{dir});
    const cmd = try std.fmt.allocPrint(a, "/usr/bin/setsid /bin/sh -c 'echo $$ > {s}; exec sleep 60' >/dev/null 2>&1 & sleep 60", .{pidfile});
    var child = std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", cmd },
        .cwd = .{ .path = dir },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    }) catch return error.TestUnexpectedResult;
    const t0 = core.now();
    const term = waitChild(io, &child, 0.25, false);
    try std.testing.expect(core.now() - t0 < 5);
    try std.testing.expect(term.timed_out);
    try std.testing.expect(!term.cancelled);
    try std.testing.expect(term.cleanup.descendants_seen >= 1);
    try std.testing.expect(term.cleanup.daemonized >= 1);
    try std.testing.expect(term.cleanup.descendants_killed >= 1);
    try std.testing.expect(!term.cleanup.uncertain);
    const raw = Io.Dir.cwd().readFileAlloc(io, pidfile, a, .limited(64)) catch return error.TestUnexpectedResult;
    const pid = std.fmt.parseInt(i32, std.mem.trim(u8, raw, " \t\r\n"), 10) catch return error.TestUnexpectedResult;
    try std.testing.expect(!fsutil_exists(io, try std.fmt.allocPrint(a, "/proc/{d}", .{pid})));
    var buf: [256]u8 = undefined;
    const synthetic = cleanupSummary(.{ .uncertain = true, .descendants_seen = 2, .descendants_killed = 1, .detail = "scan failed" }, &buf);
    try std.testing.expect(std.mem.indexOf(u8, synthetic, "uncertain=yes") != null);
    try std.testing.expect(std.mem.indexOf(u8, synthetic, "detail=scan failed") != null);
}

test "readProcStat reads live process stats and ignores missing pids" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const self_pid: i32 = @intCast(std.os.linux.getpid());
    const st = readProcStat(self_pid) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(self_pid, st.pid);
    try std.testing.expect(!st.zombie);
    try std.testing.expect(readProcStat(0) == null);
    try std.testing.expect(readProcStat(-1) == null);
    try std.testing.expect(readProcStat(0x7fffffff) == null);
}
