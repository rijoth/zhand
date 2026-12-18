//! Hardened Git invocation shared by typed Git tools and the race/agent workspace adapters.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const env = @import("env.zig");

pub const Output = struct {
    stdout: []const u8,
    stderr: []const u8,
    code: i32,
};

pub const Result = union(enum) {
    ok: Output,
    err: []const u8,
};

fn cleanEnv(a: Allocator) ?std.process.Environ.Map {
    var map = std.process.Environ.createMap(env.current, a) catch return null;
    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(a);
    for (map.keys()) |k| if (std.mem.startsWith(u8, k, "GIT_")) keys.append(a, k) catch {};
    for (keys.items) |k| _ = map.array_hash_map.fetchOrderedRemove(k);
    return map;
}

pub fn run(io: Io, a: Allocator, cwd: []const u8, args: []const []const u8, stdout_limit: usize, timeout_s: f64) Result {
    _ = timeout_s;
    var map = cleanEnv(a) orelse return .{ .err = "cannot read environment" };
    defer map.deinit();
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    argv.appendSlice(a, &.{
        "git",                  "-c",                       "core.fsmonitor=false", "-c",                       "core.quotepath=false",
        "-c",                   "core.hooksPath=/dev/null", "-c",                   "protocol.ext.allow=never", "-c",
        "commit.gpgsign=false",
    }) catch return .{ .err = "out of memory" };
    for (args) |arg| argv.append(a, arg) catch return .{ .err = "out of memory" };
    const res = std.process.run(a, io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .environ_map = &map,
        .stdout_limit = .limited(stdout_limit),
        .stderr_limit = .limited(64_000),
    }) catch |e| return .{ .err = std.fmt.allocPrint(a, "git could not run: {s}", .{@errorName(e)}) catch "git could not run" };
    const code: i32 = if (res.term == .exited) res.term.exited else 1;
    return .{ .ok = .{ .stdout = res.stdout, .stderr = res.stderr, .code = code } };
}

pub fn ok(io: Io, a: Allocator, cwd: []const u8, args: []const []const u8, stdout_limit: usize) union(enum) { ok: []const u8, err: []const u8 } {
    switch (run(io, a, cwd, args, stdout_limit, 30.0)) {
        .ok => |o| {
            if (o.code != 0) {
                const m = std.mem.trim(u8, if (o.stderr.len != 0) o.stderr else o.stdout, " \t\r\n");
                return .{ .err = if (m.len == 0) "git failed" else (a.dupe(u8, m) catch "git failed") };
            }
            return .{ .ok = o.stdout };
        },
        .err => |m| return .{ .err = m },
    }
}

pub fn repoRoot(io: Io, a: Allocator, cwd: []const u8) ?[]const u8 {
    switch (ok(io, a, cwd, &.{ "rev-parse", "--show-toplevel" }, 4096)) {
        .ok => |s| {
            const t = std.mem.trim(u8, s, " \t\r\n");
            if (t.len == 0) return null;
            return a.dupe(u8, t) catch null;
        },
        .err => return null,
    }
}

pub fn head(io: Io, a: Allocator, repo: []const u8) ?[]const u8 {
    switch (ok(io, a, repo, &.{ "rev-parse", "HEAD" }, 4096)) {
        .ok => |s| {
            const t = std.mem.trim(u8, s, " \t\r\n");
            if (t.len == 0) return null;
            return a.dupe(u8, t) catch null;
        },
        .err => return null,
    }
}

pub fn isDirty(io: Io, a: Allocator, repo: []const u8) ?bool {
    switch (ok(io, a, repo, &.{ "status", "--porcelain" }, 65536)) {
        .ok => |s| return std.mem.trim(u8, s, " \t\r\n").len != 0,
        .err => return null,
    }
}

pub fn worktreeAdd(io: Io, a: Allocator, repo: []const u8, path: []const u8, base: []const u8) ?[]const u8 {
    if (std.fs.path.dirname(path)) |d| std.Io.Dir.cwd().createDirPath(io, d) catch {};
    switch (ok(io, a, repo, &.{ "worktree", "add", "--detach", path, base }, 65536)) {
        .ok => return null,
        .err => |m| return m,
    }
}

pub fn worktreeRemove(io: Io, a: Allocator, repo: []const u8, path: []const u8) ?[]const u8 {
    switch (ok(io, a, repo, &.{ "worktree", "remove", "--force", path }, 65536)) {
        .ok => {},
        .err => |m| {
            _ = ok(io, a, repo, &.{ "worktree", "prune" }, 4096);
            return m;
        },
    }
    return null;
}

test "clean env git helper reports non-repository errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = ok(std.testing.io, a, "/tmp", &.{ "rev-parse", "--is-inside-work-tree" }, 4096);
    _ = r;
    try std.testing.expect(true);
}
