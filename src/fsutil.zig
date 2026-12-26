//! Filesystem helpers over std.Io: atomic writes, FreeHand-compatible JSON files, line appends and advisory locks.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;

const c = std.c;

pub fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

pub fn isDir(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

pub fn readFile(io: Io, a: Allocator, path: []const u8, max: usize) ?[]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max)) catch null;
}

pub fn readFileNoLimit(io: Io, a: Allocator, path: []const u8) ?[]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch null;
}

pub fn readJson(io: Io, a: Allocator, path: []const u8) ?J {
    const raw = readFileNoLimit(io, a, path) orelse return null;
    return JS.parseMaybe(a, raw);
}

pub fn parentDir(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse ".";
}

pub fn ensureParent(io: Io, path: []const u8) !void {
    const parent = parentDir(path);
    if (parent.len == 0 or std.mem.eql(u8, parent, ".")) return;
    Io.Dir.cwd().createDirPath(io, parent) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return e,
    };
}

fn setModeFd(fd: c.fd_t, mode: u32) void {
    _ = c.fchmod(fd, @intCast(mode));
}

fn setModePath(a: Allocator, path: []const u8, mode: u32) void {
    const z = a.dupeZ(u8, path) catch return;
    defer a.free(z);
    _ = c.chmod(z.ptr, @intCast(mode));
}

pub fn writeFile(io: Io, a: Allocator, path: []const u8, data: []const u8, mode: ?u32) !void {
    _ = a;
    try ensureParent(io, path);
    var file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    if (mode) |m| setModeFd(file.handle, m);
    var buf: [8192]u8 = undefined;
    var w = file.writer(io, &buf);
    w.interface.writeAll(data) catch |e| return e;
    w.interface.flush() catch |e| return e;
    if (mode) |m| {
        file.sync(io) catch {};
        setModeFd(file.handle, m);
    }
}

/// Replaces `path` through a uniquely named temporary file beside it (mode forced when given).
pub fn atomicWrite(io: Io, a: Allocator, path: []const u8, text: []const u8, mode: ?u32) !void {
    try ensureParent(io, path);
    const name = std.fs.path.basename(path);
    const rnd = try @import("core.zig").randomHex(io, a, 3);
    const tmp = try std.fmt.allocPrint(a, "{s}/.{s}.{d}.{s}.tmp", .{ parentDir(path), name, std.os.linux.getpid(), rnd });
    errdefer Io.Dir.cwd().deleteFile(io, tmp) catch {};
    try writeFile(io, a, tmp, text, mode);
    if (mode) |m| setModePath(a, tmp, m);
    try Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), path, io);
}

pub fn atomicWriteJson(io: Io, a: Allocator, path: []const u8, value: J, mode: ?u32) !void {
    const text = try JS.indentedAscii(a, value);
    const with_nl = try std.fmt.allocPrint(a, "{s}\n", .{text});
    try atomicWrite(io, a, path, with_nl, mode);
}

/// FreeHand's `home::write_json`: indented (ensure_ascii=False) plus a newline, through a temp file.
/// Copies a damaged state file beside itself (never overwriting earlier evidence) so a crash
/// inspection can still recover what was on disk before a later healthy save replaces it.
pub fn preserveEvidenceCopy(io: Io, a: Allocator, path: []const u8, suffix: []const u8) ?[]const u8 {
    const data = readFileNoLimit(io, a, path) orelse return null;
    defer a.free(data);
    var n: usize = 0;
    while (n < 100) : (n += 1) {
        const target = if (n == 0)
            std.fmt.allocPrint(a, "{s}{s}", .{ path, suffix }) catch return null
        else
            std.fmt.allocPrint(a, "{s}{s}.{d}", .{ path, suffix, n }) catch return null;
        if (exists(io, target)) continue;
        writeFile(io, a, target, data, 0o600) catch return null;
        return target;
    }
    return null;
}

pub fn writeJson(io: Io, a: Allocator, path: []const u8, value: J) ![]u8 {
    const text = try JS.indented(a, value);
    const raw = try std.fmt.allocPrint(a, "{s}\n", .{text});
    const tmp = try std.fmt.allocPrint(a, "{s}.tmp", .{path});
    try ensureParent(io, path);
    try writeFile(io, a, tmp, raw, null);
    try Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), path, io);
    return raw;
}

/// Appends raw bytes (creating parents and the file) with POSIX `O_APPEND` so concurrent
/// processes don't overwrite each other's writes.
pub fn appendBytes(io: Io, a: Allocator, path: []const u8, bytes: []const u8) void {
    _ = a;
    ensureParent(io, path) catch return;
    if (@import("builtin").os.tag == .windows) {
        const file = Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false }) catch return;
        defer file.close(io);
        const st = file.stat(io) catch return;
        file.writePositionalAll(io, bytes, st.size) catch {};
        return;
    }
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o666) catch return;
    defer _ = std.c.close(fd);
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n <= 0) return;
        off += @intCast(n);
    }
}

pub fn appendLine(io: Io, a: Allocator, path: []const u8, line: []const u8) void {
    _ = a;
    ensureParent(io, path) catch return;
    const file = Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false }) catch return;
    defer file.close(io);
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
    file.writePositionalAll(io, line, offset) catch {};
    file.writePositionalAll(io, "\n", offset + line.len) catch {};
}

pub const FileLock = struct {
    file: Io.File,
    io: Io,

    pub fn release(self: *FileLock) void {
        self.file.close(self.io);
        self.* = undefined;
    }
};

pub fn acquireLock(io: Io, path: []const u8, wait: bool) !?FileLock {
    try ensureParent(io, path);
    const file = Io.Dir.cwd().createFile(io, path, .{
        .read = true,
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = !wait,
    }) catch |e| switch (e) {
        error.WouldBlock => return null,
        else => return e,
    };
    return .{ .file = file, .io = io };
}

pub fn mtime(io: Io, path: []const u8) ?f64 {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return timestampSeconds(st.mtime);
}

pub fn timestampSeconds(ts: Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(ts.nanoseconds)) / 1e9;
}

pub fn copyTree(io: Io, a: Allocator, from: []const u8, to: []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, to);
    var dir = try Io.Dir.cwd().openDir(io, from, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const src = try std.fs.path.join(a, &.{ from, entry.name });
        const dst = try std.fs.path.join(a, &.{ to, entry.name });
        switch (entry.kind) {
            .directory => try copyTree(io, a, src, dst),
            else => {
                const data = readFileNoLimit(io, a, src) orelse continue;
                try writeFile(io, a, dst, data, null);
            },
        }
    }
}

pub fn removeTree(io: Io, path: []const u8) void {
    Io.Dir.cwd().deleteTree(io, path) catch {};
}

pub fn removeFile(io: Io, path: []const u8) void {
    Io.Dir.cwd().deleteFile(io, path) catch {};
}

pub fn makePath(io: Io, path: []const u8) void {
    Io.Dir.cwd().createDirPath(io, path) catch {};
}

pub fn canonicalize(io: Io, a: Allocator, path: []const u8) []const u8 {
    const resolved = Io.Dir.cwd().realPathFileAlloc(io, path, a) catch return a.dupe(u8, path) catch path;
    return resolved;
}
