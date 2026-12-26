//! Lifecycle hooks configured only in $FREEHAND_HOME/config.json.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const fsutil = @import("fsutil.zig");
const env = @import("env.zig");
const core = @import("core.zig");
const process = @import("process.zig");

const DEFAULT_TIMEOUT_S: f64 = 15.0;
const MAX_TIMEOUT_S: f64 = 120.0;

pub const Hook = struct {
    command: []const u8,
    timeout_s: f64,
};

pub fn configured(io: Io, a: Allocator, event: []const u8) []Hook {
    const home = env.freehandHome(a) catch return &.{};
    const path = std.fs.path.join(a, &.{ home, "config.json" }) catch return &.{};
    const settings = fsutil.readJson(io, a, path) orelse return &.{};
    const hooks = JS.get(settings, "hooks") orelse return &.{};
    if (hooks != .object) return &.{};
    const entry = hooks.object.get(event) orelse return &.{};
    var entries: std.ArrayList(J) = .empty;
    defer entries.deinit(a);
    switch (entry) {
        .string, .object => entries.append(a, entry) catch return &.{},
        .array => |arr| for (arr.items) |x| entries.append(a, x) catch return &.{},
        else => return &.{},
    }
    var out: std.ArrayList(Hook) = .empty;
    for (entries.items) |item| {
        switch (item) {
            .string => |s| {
                const cmd = std.mem.trim(u8, s, " \t\r\n");
                if (cmd.len != 0) out.append(a, .{ .command = cmd, .timeout_s = DEFAULT_TIMEOUT_S }) catch {};
            },
            .object => |o| {
                const cs = JS.string(item, "command") orelse continue;
                const cmd = std.mem.trim(u8, cs, " \t\r\n");
                if (cmd.len == 0) continue;
                var timeout: f64 = DEFAULT_TIMEOUT_S;
                if (o.get("timeout_s")) |tv| {
                    if (JS.number(tv)) |n| timeout = std.math.clamp(n, 1.0, MAX_TIMEOUT_S);
                }
                out.append(a, .{ .command = cmd, .timeout_s = timeout }) catch {};
            },
            else => {},
        }
    }
    return out.toOwnedSlice(a) catch &.{};
}

const Outcome = union(enum) {
    exited: struct { code: i32, stdout: []const u8, stderr: []const u8 },
    timed_out,
    spawn_failed: []const u8,
};

fn readLimited(io: Io, a: Allocator, path: []const u8, limit: usize) []const u8 {
    const raw = fsutil.readFile(io, a, path, limit) orelse return "";
    return raw;
}

fn runHook(io: Io, a: Allocator, hook: Hook, body: []const u8, cwd: ?[]const u8) Outcome {
    const rnd = core.randomHex(io, a, 6) catch "000000";
    const out_path = std.fmt.allocPrint(a, "/tmp/zhand-hook-out-{s}", .{rnd}) catch return .{ .spawn_failed = "out of memory" };
    const err_path = std.fmt.allocPrint(a, "/tmp/zhand-hook-err-{s}", .{rnd}) catch return .{ .spawn_failed = "out of memory" };
    defer fsutil.removeFile(io, out_path);
    defer fsutil.removeFile(io, err_path);
    const out_file = Io.Dir.cwd().createFile(io, out_path, .{ .truncate = true }) catch return .{ .spawn_failed = "cannot create temp file" };
    const err_file = Io.Dir.cwd().createFile(io, err_path, .{ .truncate = true }) catch {
        out_file.close(io);
        return .{ .spawn_failed = "cannot create temp file" };
    };
    const cwd_opt: std.process.Child.Cwd = if (cwd != null and cwd.?.len != 0) blk: {
        if (fsutil.isDir(io, cwd.?)) break :blk .{ .path = cwd.? };
        break :blk .inherit;
    } else .inherit;
    var child = std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", hook.command },
        .cwd = cwd_opt,
        .stdin = .pipe,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = err_file },
        .pgid = 0,
    }) catch |e| {
        out_file.close(io);
        err_file.close(io);
        return .{ .spawn_failed = std.fmt.allocPrint(a, "{s}", .{@errorName(e)}) catch "spawn failed" };
    };
    out_file.close(io);
    err_file.close(io);
    if (child.stdin) |stdin_file| {
        stdin_file.writeStreamingAll(io, body) catch {};
        stdin_file.close(io);
        child.stdin = null;
    }
    const term = process.waitChild(io, &child, hook.timeout_s, false);
    if (term.timed_out) return .timed_out;
    const code: i32 = term.code orelse -(term.signal orelse 0);
    return .{ .exited = .{
        .code = code,
        .stdout = readLimited(io, a, out_path, 1_000_000),
        .stderr = readLimited(io, a, err_path, 1_000_000),
    } };
}

/// Runs every hook for `event`. When `blocking`, the first refusal is returned as the reason.
pub fn runEvent(io: Io, a: Allocator, event_name: []const u8, payload: J, cwd: ?[]const u8, blocking: bool) ?[]const u8 {
    const hooks = configured(io, a, event_name);
    if (hooks.len == 0) return null;
    var body_obj = JS.obj();
    JS.putStr(a, &body_obj, "event", event_name) catch {};
    if (payload == .object) {
        var it = payload.object.iterator();
        while (it.next()) |e| body_obj.object.put(a, e.key_ptr.*, e.value_ptr.*) catch {};
    }
    const body = std.fmt.allocPrint(a, "{s}\n", .{JS.unicode(a, body_obj) catch "{}"}) catch return null;
    for (hooks) |hook| {
        switch (runHook(io, a, hook, body, cwd)) {
            .timed_out => if (blocking) {
                return std.fmt.allocPrint(a, "hook timed out after {d}s", .{hook.timeout_s}) catch "hook timed out";
            },
            .spawn_failed => |msg| if (blocking) {
                return std.fmt.allocPrint(a, "hook could not run ({s})", .{msg}) catch "hook could not run";
            },
            .exited => |res| if (blocking and res.code != 0) {
                const raw = if (res.stderr.len != 0) res.stderr else res.stdout;
                const msg = std.mem.trim(u8, raw, " \t\r\n");
                if (msg.len == 0) return std.fmt.allocPrint(a, "hook exited with status {d}", .{res.code}) catch "hook failed";
                return a.dupe(u8, @import("providers.zig").utf8Take(msg, 1000)) catch "hook failed";
            },
        }
    }
    return null;
}

pub const SessionHooks = struct {
    session: []const u8,
    cwd: []const u8,
    io: Io,
    a: Allocator,

    pub fn attach(io: Io, a: Allocator, session_dir: []const u8, cwd: []const u8) SessionHooks {
        const hooks = SessionHooks{ .session = std.fs.path.basename(session_dir), .cwd = cwd, .io = io, .a = a };
        const start_payload = hooks.payload(&.{});
        _ = runEvent(io, a, "on_session_start", start_payload, cwd, false);
        return hooks;
    }

    pub const Item = struct { key: []const u8, value: J };

    fn payload(self: SessionHooks, extra: []const Item) J {
        var m = JS.obj();
        m.object.put(self.a, "session", JS.str(self.session)) catch {};
        m.object.put(self.a, "cwd", JS.str(self.cwd)) catch {};
        for (extra) |e| m.object.put(self.a, e.key, e.value) catch {};
        return m;
    }

    pub fn preBash(self: SessionHooks, command: []const u8) ?[]const u8 {
        return runEvent(self.io, self.a, "pre_bash", self.payload(&.{.{ .key = "command", .value = JS.str(command) }}), self.cwd, true);
    }

    pub fn postBash(self: SessionHooks, command: []const u8, exit_code: i32, duration_s: f64) void {
        const p = self.payload(&.{
            .{ .key = "command", .value = JS.str(command) },
            .{ .key = "exit_code", .value = .{ .integer = exit_code } },
            .{ .key = "duration_s", .value = .{ .float = JS.round(duration_s, 3) } },
        });
        _ = runEvent(self.io, self.a, "post_bash", p, self.cwd, false);
    }

    /// Observes a completed agent outcome (`replied`, `done`, `error`, a stop condition, or
    /// `context_full`). Interrupted/crashed turns are not reported here, matching reference.
    pub fn postTurn(self: SessionHooks, status: []const u8, elapsed_s: f64) void {
        const p = self.payload(&.{
            .{ .key = "status", .value = JS.str(status) },
            .{ .key = "elapsed_s", .value = .{ .float = JS.round(elapsed_s, 1) } },
        });
        _ = runEvent(self.io, self.a, "post_turn", p, self.cwd, false);
    }
};

const testing = std.testing;

test "post_turn hook receives session, cwd, status and rounded elapsed_s" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const old_home = env.test_home_override;
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-hooks-home-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    defer fsutil.removeTree(io, home);
    env.test_home_override = home;
    defer env.test_home_override = old_home;
    fsutil.makePath(io, home);
    const root = try std.fmt.allocPrint(a, "/tmp/zhand-hooks-work-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    defer fsutil.removeTree(io, root);
    fsutil.makePath(io, root);
    const log = try std.fmt.allocPrint(a, "{s}/turns.jsonl", .{root});

    var cfg = JS.obj();
    var hooks_j = JS.obj();
    var list = JS.arr(a);
    var hook_obj = JS.obj();
    try JS.putStr(a, &hook_obj, "command", try std.fmt.allocPrint(a, "cat >> '{s}'", .{log}));
    try JS.putInt(a, &hook_obj, "timeout_s", 5);
    try list.array.append(hook_obj);
    try JS.put(a, &hooks_j, "post_turn", list);
    try JS.put(a, &cfg, "hooks", hooks_j);
    _ = try fsutil.writeJson(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg);

    const session_dir = try std.fmt.allocPrint(a, "/tmp/zhand-hooks-sessions/sess-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    const sh = SessionHooks.attach(io, a, session_dir, root);
    sh.postTurn("replied", 1.26);

    const raw = fsutil.readFile(io, a, log, 8192) orelse return error.TestUnexpectedResult;
    const parsed = try JS.parse(a, std.mem.trim(u8, raw, " \t\r\n"));
    try testing.expectEqualStrings("post_turn", JS.string(parsed, "event") orelse "");
    try testing.expectEqualStrings(std.fs.path.basename(session_dir), JS.string(parsed, "session") orelse "");
    try testing.expectEqualStrings(root, JS.string(parsed, "cwd") orelse "");
    try testing.expectEqualStrings("replied", JS.string(parsed, "status") orelse "");
    try testing.expectEqual(@as(f64, 1.3), JS.numberField(parsed, "elapsed_s").?);
}
