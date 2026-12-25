//! MCP servers configured under "mcp_servers" in $FREEHAND_HOME/config.json.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const env = @import("env.zig");
const fsutil = @import("fsutil.zig");
const core = @import("core.zig");
const compaction = @import("compaction.zig");

pub const PROTOCOL = "2025-06-18";
pub const TIMEOUT_S: f64 = 120.0;
pub const MAX_RPC_LINE_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_RESULT_CHARS: usize = 60_000;
pub const MAX_IMAGE_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_RESULT_PARTS: usize = 128;
pub const MAX_RESOURCE_BYTES: usize = 60_000;
pub const MAX_RESULT_MEDIA_BYTES: usize = 16 * 1024 * 1024;
pub const MAX_TOOL_DESCRIPTORS: usize = 1024;
pub const BACKOFF_BASE_S: f64 = 1.0;
pub const BACKOFF_MAX_S: f64 = 60.0;

pub fn expand(a: Allocator, value: J) ![]u8 {
    const text = switch (value) {
        .string => |s| s,
        else => try JS.pyStr(a, value),
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var rest = text;
    while (std.mem.indexOf(u8, rest, "${")) |start| {
        try out.appendSlice(a, rest[0..start]);
        const after = rest[start + 2 ..];
        var n: usize = 0;
        while (n < after.len) : (n += 1) {
            const c = after[n];
            if (std.ascii.isAlphabetic(c) or c == '_' or (n > 0 and std.ascii.isDigit(c))) continue;
            break;
        }
        if (n > 0 and n < after.len and after[n] == '}') {
            const name = after[0..n];
            if (env.get(name)) |v| try out.appendSlice(a, v);
            rest = after[n + 1 ..];
        } else {
            try out.appendSlice(a, rest[0 .. start + 2]);
            rest = after;
        }
    }
    try out.appendSlice(a, rest);
    return out.toOwnedSlice(a);
}

pub const Server = struct { name: []const u8, spec: J };

// ---- health and reporting ------------------------------------------------------------------------------------- //

pub const ServerState = enum { unchecked, ready, disabled, backoff, failed, invalid };

pub const ServerReport = struct {
    name: []const u8,
    state: ServerState,
    revision: []const u8,
    tools: usize = 0,
    failures: u32 = 0,
    error_text: ?[]const u8 = null,
    retry_at: ?f64 = null,
    persistent: bool = false,
};

pub const ServerHealth = struct {
    failures: u32 = 0,
    tools: usize = 0,
    error_text: ?[]const u8 = null,
    retry_at: f64 = 0,
    last_ok: f64 = 0,
};

const HealthEntry = struct {
    failures: u32 = 0,
    tools: usize = 0,
    error_text: ?[]u8 = null,
    retry_at: f64 = 0,
    last_ok: f64 = 0,
};

var health_mutex: Io.Mutex = .init;
var health_map: std.StringHashMapUnmanaged(HealthEntry) = .empty;

pub fn backoffDelay(failures_in: u32) f64 {
    const failures = @max(failures_in, 1);
    const shift: u5 = @intCast(@min(failures - 1, 6));
    const scaled = BACKOFF_BASE_S * @as(f64, @floatFromInt(@as(u32, 1) << shift));
    return @min(scaled, BACKOFF_MAX_S);
}

fn healthKey(a: Allocator, name: []const u8, revision: []const u8) ?[]u8 {
    return std.fmt.allocPrint(a, "{s}\x1f{s}", .{ name, revision }) catch null;
}

fn clearHealthMaps() void {
    var it = health_map.iterator();
    while (it.next()) |e| {
        std.heap.c_allocator.free(e.key_ptr.*);
        if (e.value_ptr.error_text) |m| std.heap.c_allocator.free(m);
    }
    health_map.clearRetainingCapacity();
}

pub fn healthSnapshot(io: Io, a: Allocator, name: []const u8, revision: []const u8) ?ServerHealth {
    const key = healthKey(a, name, revision) orelse return null;
    defer a.free(key);
    health_mutex.lockUncancelable(io);
    defer health_mutex.unlock(io);
    const e = health_map.get(key) orelse return null;
    return .{
        .failures = e.failures,
        .tools = e.tools,
        .error_text = if (e.error_text) |m| (a.dupe(u8, m) catch null) else null,
        .retry_at = e.retry_at,
        .last_ok = e.last_ok,
    };
}

/// Remaining seconds before a failed server is eligible for automatic discovery retry.
pub fn backoffRemaining(io: Io, name: []const u8, revision: []const u8) f64 {
    var buf: [512]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{s}\x1f{s}", .{ name, revision }) catch return 0.0;
    health_mutex.lockUncancelable(io);
    defer health_mutex.unlock(io);
    const e = health_map.get(key) orelse return 0.0;
    if (e.failures == 0) return 0.0;
    return @max(e.retry_at - core.now(), 0.0);
}

pub fn noteServerReady(io: Io, name: []const u8, revision: []const u8, tool_count: usize) void {
    const key = std.fmt.allocPrint(std.heap.c_allocator, "{s}\x1f{s}", .{ name, revision }) catch return;
    health_mutex.lockUncancelable(io);
    defer health_mutex.unlock(io);
    if (health_map.count() > 512) clearHealthMaps();
    const gop = health_map.getOrPut(std.heap.c_allocator, key) catch {
        std.heap.c_allocator.free(key);
        return;
    };
    if (!gop.found_existing) gop.value_ptr.* = .{};
    if (gop.value_ptr.error_text) |m| {
        std.heap.c_allocator.free(m);
        gop.value_ptr.error_text = null;
    }
    gop.value_ptr.failures = 0;
    gop.value_ptr.tools = tool_count;
    gop.value_ptr.retry_at = 0;
    gop.value_ptr.last_ok = core.now();
}

pub fn noteServerFailure(io: Io, a: Allocator, name: []const u8, revision: []const u8, message: []const u8) []const u8 {
    const key = std.fmt.allocPrint(std.heap.c_allocator, "{s}\x1f{s}", .{ name, revision }) catch return a.dupe(u8, "") catch "";
    const bounded = compaction.utf8Take(message, 2000);
    health_mutex.lockUncancelable(io);
    defer health_mutex.unlock(io);
    if (health_map.count() > 512) clearHealthMaps();
    const gop = health_map.getOrPut(std.heap.c_allocator, key) catch {
        std.heap.c_allocator.free(key);
        return a.dupe(u8, bounded) catch "";
    };
    if (!gop.found_existing) gop.value_ptr.* = .{};
    if (gop.value_ptr.error_text) |m| std.heap.c_allocator.free(m);
    gop.value_ptr.failures +|= 1;
    gop.value_ptr.tools = 0;
    gop.value_ptr.error_text = std.heap.c_allocator.dupe(u8, bounded) catch null;
    gop.value_ptr.retry_at = core.now() + backoffDelay(gop.value_ptr.failures);
    const delay = backoffDelay(gop.value_ptr.failures);
    return std.fmt.allocPrint(a, "retrying after {s}s", .{formatSeconds(a, delay)}) catch "";
}

fn reportLess(_: void, x: ServerReport, y: ServerReport) bool {
    return std.mem.lessThan(u8, x.name, y.name);
}

/// Snapshot of configured servers without doing network I/O.
pub fn reports(io: Io, a: Allocator, settings_j: ?J) []ServerReport {
    const st = settings_j orelse return &.{};
    const raw = JS.get(st, "mcp_servers") orelse return &.{};
    if (raw != .object) return &.{};
    var out: std.ArrayList(ServerReport) = .empty;
    var it = raw.object.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        const spec = e.value_ptr.*;
        if (spec != .object) {
            out.append(a, .{ .name = name, .state = .invalid, .revision = "", .error_text = "entry is not an object" }) catch {};
            continue;
        }
        const revision = serverRevision(a, name, spec) catch "";
        const valid = JS.truthy(JS.get(spec, "command") orelse .null) or JS.truthy(JS.get(spec, "url") orelse .null);
        if (!valid and !isDisabled(spec)) {
            out.append(a, .{ .name = name, .state = .invalid, .revision = revision, .error_text = "missing command or url" }) catch {};
            continue;
        }
        if (isDisabled(spec)) {
            out.append(a, .{ .name = name, .state = .disabled, .revision = revision, .persistent = isPersistentStdio(spec) }) catch {};
            continue;
        }
        var state: ServerState = .unchecked;
        var tools: usize = 0;
        var failures: u32 = 0;
        var err_text: ?[]const u8 = null;
        var retry_at: ?f64 = null;
        if (healthSnapshot(io, a, name, revision)) |h| {
            tools = h.tools;
            failures = h.failures;
            if (h.failures > 0) {
                err_text = h.error_text;
                if (h.retry_at > core.now()) {
                    state = .backoff;
                    retry_at = h.retry_at;
                } else state = .failed;
            } else state = .ready;
        }
        out.append(a, .{
            .name = name,
            .state = state,
            .revision = revision,
            .tools = tools,
            .failures = failures,
            .error_text = err_text,
            .retry_at = retry_at,
            .persistent = isPersistentStdio(spec),
        }) catch {};
    }
    std.mem.sort(ServerReport, out.items, {}, reportLess);
    return out.toOwnedSlice(a) catch &.{};
}

pub fn reportsJson(io: Io, a: Allocator, settings_j: ?J) J {
    var arr = JS.arr(a);
    for (reports(io, a, settings_j)) |r| {
        var o = JS.obj();
        JS.putStr(a, &o, "name", r.name) catch {};
        JS.putStr(a, &o, "state", @tagName(r.state)) catch {};
        JS.putStr(a, &o, "revision", r.revision) catch {};
        JS.putInt(a, &o, "tools", @intCast(r.tools)) catch {};
        JS.putInt(a, &o, "failures", @intCast(r.failures)) catch {};
        JS.putBool(a, &o, "persistent", r.persistent) catch {};
        if (r.error_text) |m| JS.putStr(a, &o, "error", m) catch {} else JS.putNull(a, &o, "error") catch {};
        if (r.retry_at) |t| JS.putFloat(a, &o, "retry_at", JS.round(t, 3)) catch {} else JS.putNull(a, &o, "retry_at") catch {};
        arr.array.append(o) catch {};
    }
    return arr;
}

pub fn isDisabled(spec: J) bool {
    return JS.flag(spec, "disabled", false);
}

pub fn servers(a: Allocator, cfg_j: J) ![]Server {
    var out: std.ArrayList(Server) = .empty;
    defer out.deinit(a);
    const found = JS.get(cfg_j, "mcp_servers") orelse return &.{};
    if (found != .object) return &.{};
    var it = found.object.iterator();
    while (it.next()) |e| {
        const spec = e.value_ptr.*;
        if (spec != .object) continue;
        if (JS.truthy(JS.get(spec, "command") orelse .null) or JS.truthy(JS.get(spec, "url") orelse .null)) {
            try out.append(a, .{ .name = e.key_ptr.*, .spec = spec });
        }
    }
    return out.toOwnedSlice(a);
}

pub fn enabledServers(a: Allocator, cfg_j: J) ![]Server {
    const all = try servers(a, cfg_j);
    var out: std.ArrayList(Server) = .empty;
    defer out.deinit(a);
    for (all) |srv| if (!isDisabled(srv.spec)) try out.append(a, srv);
    return out.toOwnedSlice(a);
}

/// Stable revision of one server's trusted configuration (hash only; never contains secrets).
pub fn serverRevision(a: Allocator, name: []const u8, spec: J) ![]u8 {
    var wrapped = JS.obj();
    try JS.putStr(a, &wrapped, "name", name);
    try JS.put(a, &wrapped, "spec", spec);
    const full = try compaction.fingerprint(a, wrapped);
    return a.dupe(u8, full[0..@min(16, full.len)]);
}

/// Stable revision of the configured MCP registry. Any server config change yields a new value.
pub fn registryRevision(a: Allocator, settings_j: ?J) ![]u8 {
    const st = settings_j orelse return a.dupe(u8, "none");
    const raw = JS.get(st, "mcp_servers") orelse .null;
    var wrapped = JS.obj();
    try JS.put(a, &wrapped, "mcp_servers", if (raw == .object) raw else JS.obj());
    const full = try compaction.fingerprint(a, wrapped);
    return a.dupe(u8, full[0..@min(16, full.len)]);
}

pub fn describe(a: Allocator, spec: J) ![]u8 {
    if (JS.truthy(JS.get(spec, "url") orelse .null)) return JS.pyStr(a, JS.get(spec, "url").?);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, try JS.pyStr(a, JS.get(spec, "command") orelse JS.str("")));
    if (JS.get(spec, "args")) |args| if (args == .array) {
        for (args.array.items) |x| {
            try out.append(a, ' ');
            try out.appendSlice(a, try JS.pyStr(a, x));
        }
    };
    return out.toOwnedSlice(a);
}

pub fn isPersistentStdio(spec: J) bool {
    return JS.truthy(JS.get(spec, "persistent") orelse .null) and !JS.truthy(JS.get(spec, "url") orelse .null);
}

pub fn note(a: Allocator, names: []const []const u8, command: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(a);
    for (names, 0..) |n, i| {
        if (i > 0) try list.append(a, '\n');
        try list.appendSlice(a, try std.fmt.allocPrint(a, "- {s}", .{n}));
    }
    return std.fmt.allocPrint(a, "<mcp_servers>\nMCP servers the person has set up, reached from bash: `{s} tools <server>` lists a server's tools, `{s} tools <server> <tool>` shows one with its input schema, and `{s} call <server> <tool> '{{\"arguments\"}}'` calls it.\n{s}\n</mcp_servers>", .{ command, command, command, list.items });
}

pub fn ownCommand(a: Allocator) []const u8 {
    _ = a;
    return "zhand";
}

pub fn contextNote(io: Io, a: Allocator, cwd: []const u8) ?[]const u8 {
    _ = cwd;
    const home = env.freehandHome(a) catch return null;
    const path = std.fs.path.join(a, &.{ home, "config.json" }) catch return null;
    const cfg_j = fsutil.readJson(io, a, path) orelse return null;
    const enabled = enabledServers(a, cfg_j) catch return null;
    if (enabled.len == 0) return null;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(a);
    for (enabled) |s| names.append(a, s.name) catch return null;
    const cmd = std.fmt.allocPrint(a, "{s} mcp", .{ownCommand(a)}) catch return null;
    return note(a, names.items, cmd) catch null;
}

// ---- MCP client ----------------------------------------------------------------------------------------------- //

const settings = @import("settings.zig");
const http = @import("providers/http.zig");
const sse = @import("providers/sse.zig");
const providers = @import("providers.zig");

pub const USAGE =
    \\usage: zhand mcp [list]
    \\       zhand mcp add NAME [--url URL] [--header NAME=VALUE]... [--env NAME=VALUE]... [--persistent] [-- COMMAND [ARGS...]]
    \\       zhand mcp remove NAME
    \\       zhand mcp status [--json]
    \\       zhand mcp tools NAME [TOOL] [--json] [--timeout SECONDS]
    \\       zhand mcp call NAME TOOL ['{"key": "value"}' | -] [--timeout SECONDS]
    \\
;
pub const DAEMON_IDLE_S: f64 = 300.0;
const SOCKET_PATH_LIMIT: usize = 96;
const STDERR_LINES: usize = 40;

fn writeStdout(io: Io, bytes: []const u8) void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}
fn writeStdoutLn(io: Io, bytes: []const u8) void {
    writeStdout(io, bytes);
    writeStdout(io, "\n");
}
fn writeStderrLn(io: Io, bytes: []const u8) void {
    Io.File.stderr().writeStreamingAll(io, bytes) catch {};
    Io.File.stderr().writeStreamingAll(io, "\n") catch {};
}

fn formatSeconds(a: Allocator, seconds: f64) []const u8 {
    if (seconds == @trunc(seconds)) return std.fmt.allocPrint(a, "{d}", .{@as(i64, @intFromFloat(seconds))}) catch "";
    return std.fmt.allocPrint(a, "{d}", .{seconds}) catch "";
}

fn quotedArgv(a: Allocator, command: []const u8, args: []const []const u8) ![]u8 {
    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(a);
    try out_buf.appendSlice(a, command);
    for (args) |arg| {
        try out_buf.append(a, ' ');
        try out_buf.appendSlice(a, arg);
    }
    return out_buf.toOwnedSlice(a);
}

pub const JsonResult = union(enum) { ok: J, err: []const u8 };
pub const ToolsResult = union(enum) { ok: []J, err: []const u8 };
const HttpHeader = struct { name: []const u8, value: []const u8 };

const Stdio = struct {
    io: Io,
    a: Allocator,
    child: std.process.Child,
    stdin_file: ?Io.File,
    stdout_file: Io.File,
    pending: std.ArrayList(u8) = .empty,
    err_path: []const u8,
    stopped_desc: []const u8 = "",

    fn start(io: Io, a: Allocator, spec: J) union(enum) { ok: Stdio, err: []const u8 } {
        const command = JS.pyStr(a, JS.get(spec, "command") orelse JS.str("")) catch "";
        var argv_list: std.ArrayList([]const u8) = .empty;
        defer argv_list.deinit(a);
        argv_list.append(a, command) catch return .{ .err = "out of memory" };
        var args_list: std.ArrayList([]const u8) = .empty;
        defer args_list.deinit(a);
        if (JS.get(spec, "args")) |args_j| if (args_j == .array) {
            for (args_j.array.items) |x| {
                const s = JS.pyStr(a, x) catch "";
                args_list.append(a, s) catch {};
                argv_list.append(a, s) catch {};
            }
        };
        var env_map = std.process.Environ.createMap(env.current, a) catch return .{ .err = "cannot read environment" };
        defer env_map.deinit();
        if (JS.get(spec, "env")) |env_j| if (env_j == .object) {
            var it = env_j.object.iterator();
            while (it.next()) |e| {
                const v = expand(a, e.value_ptr.*) catch "";
                env_map.put(e.key_ptr.*, v) catch {};
            }
        };
        var cwd_opt: std.process.Child.Cwd = .inherit;
        if (JS.truthy(JS.get(spec, "cwd") orelse .null)) {
            const cw = JS.pyStr(a, JS.get(spec, "cwd").?) catch "";
            if (cw.len != 0) cwd_opt = .{ .path = cw };
        }
        const rnd = core.randomHex(io, a, 6) catch "000000";
        const err_path = std.fmt.allocPrint(a, "/tmp/zhand-mcp-err-{s}", .{rnd}) catch return .{ .err = "out of memory" };
        const err_file = Io.Dir.cwd().createFile(io, err_path, .{ .truncate = true }) catch return .{ .err = "cannot create stderr file" };
        var child = std.process.spawn(io, .{
            .argv = argv_list.items,
            .cwd = cwd_opt,
            .environ_map = &env_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .{ .file = err_file },
            .pgid = 0,
        }) catch |e| {
            err_file.close(io);
            const joined = quotedArgv(a, command, args_list.items) catch command;
            return .{ .err = std.fmt.allocPrint(a, "could not start `{s}` ({s})", .{ joined, @errorName(e) }) catch "could not start server" };
        };
        err_file.close(io);
        const stdin_file = child.stdin;
        const stdout_file = child.stdout.?;
        child.stdin = null;
        child.stdout = null;
        child.stderr = null;
        return .{ .ok = .{ .io = io, .a = a, .child = child, .stdin_file = stdin_file, .stdout_file = stdout_file, .err_path = err_path } };
    }

    fn said(self: *Stdio) []const u8 {
        const raw = fsutil.readFileNoLimit(self.io, self.a, self.err_path) orelse return "";
        const trimmed = std.mem.trim(u8, core.lossyUtf8OrSelf(self.a, raw), " \t\r\n");
        if (trimmed.len == 0) return "";
        const tail = if (trimmed.len > 2000) trimmed[trimmed.len - 2000 ..] else trimmed;
        return std.fmt.allocPrint(self.a, "; it said:\n{s}", .{core.lossyUtf8OrSelf(self.a, tail)}) catch "";
    }

    fn send(self: *Stdio, message: J) ?[]const u8 {
        const stdin_file = self.stdin_file orelse {
            self.stopped_desc = self.stoppedDetail() catch "the server stopped";
            return self.stopped_desc;
        };
        const line = std.fmt.allocPrint(self.a, "{s}\n", .{JS.unicode(self.a, message) catch return "out of memory"}) catch return "out of memory";
        stdin_file.writeStreamingAll(self.io, line) catch {
            self.stopped_desc = self.stoppedDetail() catch "the server stopped";
            return self.stopped_desc;
        };
        return null;
    }

    fn stoppedDetail(self: *Stdio) ![]const u8 {
        const status = self.waitExit(5.0);
        return std.fmt.allocPrint(self.a, "the server stopped (exit status {s}){s}", .{ status, self.said() });
    }

    fn waitExit(self: *Stdio, limit_s: f64) []const u8 {
        const pid = self.child.id orelse return "unknown";
        const started_at = core.now();
        while (true) {
            var status: c_int = 0;
            const r = std.c.waitpid(pid, &status, std.posix.W.NOHANG);
            if (r == pid) {
                const s: u32 = @bitCast(status);
                const txt: []const u8 = if (std.posix.W.IFEXITED(s))
                    std.fmt.allocPrint(self.a, "{d}", .{std.posix.W.EXITSTATUS(s)}) catch "unknown"
                else if (std.posix.W.IFSIGNALED(s))
                    std.fmt.allocPrint(self.a, "-{d}", .{@intFromEnum(std.posix.W.TERMSIG(s))}) catch "unknown"
                else
                    "unknown";
                return txt;
            }
            if (r == -1) return "unknown";
            if (core.now() - started_at >= limit_s) return "unknown";
            self.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
    }

    fn readLine(self: *Stdio, timeout_s: f64) union(enum) { line: []const u8, eof, timeout, too_large } {
        const deadline = core.now() + timeout_s;
        while (true) {
            if (std.mem.indexOfScalar(u8, self.pending.items, '\n')) |nl| {
                if (nl > MAX_RPC_LINE_BYTES) {
                    self.pending.clearRetainingCapacity();
                    return .too_large;
                }
                var line = self.pending.items[0..nl];
                if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
                const copy = core.lossyUtf8(self.a, line) catch return .eof;
                // Remove the consumed line from pending, keeping the rest.
                const rest_len = self.pending.items.len - (nl + 1);
                if (rest_len > 0) std.mem.copyForwards(u8, self.pending.items[0..rest_len], self.pending.items[nl + 1 ..]);
                self.pending.shrinkRetainingCapacity(rest_len);
                return .{ .line = copy };
            }
            const remaining_ms: i32 = @intFromFloat(@max((deadline - core.now()) * 1000.0, 0));
            if (remaining_ms <= 0) return .timeout;
            var fds = [_]std.posix.pollfd{.{ .fd = self.stdout_file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, @min(remaining_ms, 250)) catch return .eof;
            if (ready == 0) continue;
            var tmp: [8192]u8 = undefined;
            const n = self.stdout_file.readStreaming(self.io, &.{&tmp}) catch return .eof;
            if (n == 0) return .eof;
            if (self.pending.items.len + n > MAX_RPC_LINE_BYTES) {
                self.pending.clearRetainingCapacity();
                return .too_large;
            }
            self.pending.appendSlice(self.a, tmp[0..n]) catch return .eof;
        }
    }

    fn receive(self: *Stdio, timeout_s: f64) JsonResult {
        const started_at = core.now();
        while (true) {
            const remaining = timeout_s - (core.now() - started_at);
            if (remaining <= 0) {
                return .{ .err = std.fmt.allocPrint(self.a, "no answer from the server in {s} seconds{s}", .{ formatSeconds(self.a, timeout_s), self.said() }) catch "timeout" };
            }
            switch (self.readLine(remaining)) {
                .timeout => continue,
                .too_large => return .{ .err = std.fmt.allocPrint(self.a, "the server answered with a message larger than {d} bytes", .{MAX_RPC_LINE_BYTES}) catch "the server answer was too large" },
                .eof => {
                    const status = self.waitExit(5.0);
                    return .{ .err = std.fmt.allocPrint(self.a, "the server stopped (exit status {s}){s}", .{ status, self.said() }) catch "server stopped" };
                },
                .line => |line| {
                    const trimmed = std.mem.trim(u8, line, " \t\r");
                    if (trimmed.len == 0) continue;
                    const parsed = JS.parseMaybe(self.a, trimmed);
                    if (parsed != null and parsed.? == .object) return .{ .ok = parsed.? };
                    continue;
                },
            }
        }
    }

    fn close(self: *Stdio) void {
        if (self.stdin_file) |f| {
            f.close(self.io);
            self.stdin_file = null;
        }
        _ = processWait(self.io, &self.child, 3.0);
        self.stdout_file.close(self.io);
        fsutil.removeFile(self.io, self.err_path);
    }
};

fn processWait(io: Io, child: *std.process.Child, timeout_s: f64) []const u8 {
    const pid = child.id orelse return "0";
    const started_at = core.now();
    while (true) {
        var status: c_int = 0;
        const r = std.c.waitpid(pid, &status, std.posix.W.NOHANG);
        if (r == pid) {
            child.id = null;
            return "0";
        }
        if (core.now() - started_at >= timeout_s) {
            std.posix.kill(-pid, .KILL) catch {};
            var st2: c_int = 0;
            _ = std.c.waitpid(pid, &st2, 0);
            child.id = null;
            return "killed";
        }
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
}

fn redactUrl(a: Allocator, url: []const u8) []const u8 {
    var end = url.len;
    if (std.mem.indexOfAny(u8, url, "?#")) |i| end = @min(end, i);
    var start: usize = 0;
    if (std.mem.indexOf(u8, url[0..end], "://")) |scheme| {
        const auth_start = scheme + 3;
        if (std.mem.indexOfScalarPos(u8, url[0..end], auth_start, '@')) |at| start = at + 1;
    }
    return a.dupe(u8, url[start..end]) catch url[0..end];
}

const HttpTransport = struct {
    io: Io,
    a: Allocator,
    url: []const u8,
    headers: []const HttpHeader,
    session: ?[]const u8 = null,
    version: ?[]const u8 = null,
    inbox: std.ArrayList(J) = .empty,
    expired: bool = false,
    pending_error: ?[]const u8 = null,
    timeout_s: f64,

    fn start(io: Io, a: Allocator, spec: J, timeout_s: f64) !HttpTransport {
        var headers: std.ArrayList(HttpHeader) = .empty;
        defer headers.deinit(a);
        if (JS.get(spec, "headers")) |h| if (h == .object) {
            var it = h.object.iterator();
            while (it.next()) |e| {
                try headers.append(a, .{ .name = e.key_ptr.*, .value = try expand(a, e.value_ptr.*) });
            }
        };
        return .{
            .io = io,
            .a = a,
            .url = try JS.pyStr(a, JS.get(spec, "url") orelse JS.str("")),
            .headers = try headers.toOwnedSlice(a),
            .timeout_s = timeout_s,
        };
    }

    fn send(self: *HttpTransport, message: J) ?[]const u8 {
        self.expired = false;
        self.pending_error = null;
        var headers_buf: std.ArrayList(std.http.Header) = .empty;
        defer headers_buf.deinit(self.a);
        headers_buf.append(self.a, .{ .name = "Content-Type", .value = "application/json" }) catch {};
        headers_buf.append(self.a, .{ .name = "Accept", .value = "application/json, text/event-stream" }) catch {};
        headers_buf.append(self.a, .{ .name = "User-Agent", .value = "zhand/0.2.3" }) catch {};
        for (self.headers) |h| headers_buf.append(self.a, .{ .name = h.name, .value = h.value }) catch {};
        if (self.session) |s| headers_buf.append(self.a, .{ .name = "Mcp-Session-Id", .value = s }) catch {};
        if (self.version) |v| headers_buf.append(self.a, .{ .name = "MCP-Protocol-Version", .value = v }) catch {};
        const body = JS.unicode(self.a, message) catch return "out of memory";
        const safe_url = redactUrl(self.a, self.url);
        const se = http.requestSimple(self.io, self.a, .POST, self.url, headers_buf.items, body) catch |e| {
            return std.fmt.allocPrint(self.a, "could not reach {s} ({s})", .{ safe_url, @errorName(e) }) catch "request failed";
        };
        switch (se) {
            .cancelled => return "cancelled",
            .failed => |m| return std.fmt.allocPrint(self.a, "could not reach {s} ({s})", .{ safe_url, m }) catch "request failed",
            .response => |sr| {
                if (sr.status >= 400) {
                    if (self.session != null and (sr.status == 404 or sr.status == 400)) self.expired = true;
                    const detail = providers.utf8Take(std.mem.trim(u8, sr.body, " \t\r\n"), 500);
                    if (detail.len == 0) return std.fmt.allocPrint(self.a, "the server answered HTTP {d}", .{sr.status}) catch "HTTP error";
                    return std.fmt.allocPrint(self.a, "the server answered HTTP {d}: {s}", .{ sr.status, detail }) catch "HTTP error";
                }
                if (sr.session_id) |sid| if (sid.len != 0) {
                    self.session = sid;
                };
                if (std.mem.indexOf(u8, sr.content_type, "text/event-stream") != null) {
                    // Parse buffered SSE payload.
                    var reader = Io.Reader.fixed(sr.body);
                    const Ctx = struct {
                        tr: *HttpTransport,
                        fn cb(ctx: *@This(), _: ?[]const u8, data: []const u8) anyerror!bool {
                            ctx.tr.take(data);
                            return false;
                        }
                    };
                    var ctx = Ctx{ .tr = self };
                    sse.forEach(self.a, &reader, &ctx, Ctx.cb) catch {};
                } else if (std.mem.trim(u8, sr.body, " \t\r\n").len != 0) {
                    self.take(sr.body);
                }
                return null;
            },
        }
    }

    fn take(self: *HttpTransport, text: []const u8) void {
        if (text.len > 16 * 1024 * 1024) {
            self.pending_error = "the server answered with a message that was too large";
            return;
        }
        const parsed = JS.parseMaybe(self.a, text) orelse return;
        if (parsed == .array) {
            for (parsed.array.items) |x| if (x == .object) {
                if (self.inbox.items.len >= 128) {
                    self.pending_error = "the server answered with too many queued messages";
                    return;
                }
                self.inbox.append(self.a, x) catch {};
            };
        } else if (parsed == .object) {
            if (self.inbox.items.len >= 128) {
                self.pending_error = "the server answered with too many queued messages";
                return;
            }
            self.inbox.append(self.a, parsed) catch {};
        }
    }

    fn receive(self: *HttpTransport, timeout_s: f64) JsonResult {
        _ = timeout_s;
        if (self.pending_error) |m| return .{ .err = m };
        if (self.inbox.items.len == 0) return .{ .err = "the server's answer did not hold the reply that was asked for" };
        return .{ .ok = self.inbox.orderedRemove(0) };
    }
};

const Transport = union(enum) {
    stdio: Stdio,
    http: HttpTransport,
};

pub const Client = struct {
    a: Allocator,
    transport: Transport,
    timeout_s: f64 = TIMEOUT_S,
    last_id: u64 = 0,
    reconnecting: bool = false,

    pub fn open(io: Io, a: Allocator, spec: J, timeout_s: f64) union(enum) { ok: Client, err: []const u8 } {
        var transport: Transport = undefined;
        if (JS.truthy(JS.get(spec, "url") orelse .null)) {
            transport = .{ .http = HttpTransport.start(io, a, spec, timeout_s) catch return .{ .err = "out of memory" } };
        } else {
            switch (Stdio.start(io, a, spec)) {
                .ok => |s| transport = .{ .stdio = s },
                .err => |m| return .{ .err = m },
            }
        }
        var client = Client{ .a = a, .transport = transport, .timeout_s = timeout_s };
        if (client.handshake()) |err_msg| {
            client.close();
            return .{ .err = err_msg };
        }
        return .{ .ok = client };
    }

    fn send(self: *Client, message: J) ?[]const u8 {
        return switch (self.transport) {
            .stdio => |*t| t.send(message),
            .http => |*t| t.send(message),
        };
    }

    fn receive(self: *Client) JsonResult {
        return switch (self.transport) {
            .stdio => |*t| t.receive(self.timeout_s),
            .http => |*t| t.receive(self.timeout_s),
        };
    }

    fn handshake(self: *Client) ?[]const u8 {
        var params = JS.obj();
        JS.putStr(self.a, &params, "protocolVersion", PROTOCOL) catch {};
        JS.put(self.a, &params, "capabilities", JS.obj()) catch {};
        var ci = JS.obj();
        JS.putStr(self.a, &ci, "name", "zhand") catch {};
        JS.putStr(self.a, &ci, "version", "0.2.3") catch {};
        JS.put(self.a, &params, "clientInfo", ci) catch {};
        const hello = switch (self.request("initialize", params)) {
            .ok => |v| v,
            .err => |m| return m,
        };
        switch (self.transport) {
            .http => |*t| {
                const pv = JS.string(hello, "protocolVersion") orelse "";
                t.version = if (pv.len != 0) pv else PROTOCOL;
            },
            else => {},
        }
        var notif = JS.obj();
        JS.putStr(self.a, &notif, "jsonrpc", "2.0") catch {};
        JS.putStr(self.a, &notif, "method", "notifications/initialized") catch {};
        if (self.send(notif)) |m| return m;
        return null;
    }

    pub fn request(self: *Client, method: []const u8, params: J) JsonResult {
        self.last_id += 1;
        const wanted = self.last_id;
        var message = JS.obj();
        JS.putStr(self.a, &message, "jsonrpc", "2.0") catch {};
        JS.putInt(self.a, &message, "id", @intCast(wanted)) catch {};
        JS.putStr(self.a, &message, "method", method) catch {};
        if (JS.truthy(params)) JS.put(self.a, &message, "params", params) catch {};
        var send_tries: u32 = 0;
        while (true) {
            const send_err = self.send(message);
            if (send_err == null) break;
            var retry = false;
            switch (self.transport) {
                .http => |*t| retry = t.expired and !self.reconnecting,
                else => {},
            }
            if (retry and send_tries == 0) {
                send_tries += 1;
                self.reconnecting = true;
                switch (self.transport) {
                    .http => |*t| {
                        t.session = null;
                        t.expired = false;
                        t.inbox.clearRetainingCapacity();
                        t.pending_error = null;
                    },
                    else => {},
                }
                const hs_err = self.handshake();
                self.reconnecting = false;
                if (hs_err) |he| return .{ .err = he };
                continue;
            }
            return .{ .err = send_err.? };
        }
        while (true) {
            const msg = switch (self.receive()) {
                .ok => |v| v,
                .err => |m| return .{ .err = m },
            };
            if (JS.get(msg, "method") != null) {
                if (JS.get(msg, "id")) |idv| {
                    const is_ping = std.mem.eql(u8, JS.string(msg, "method") orelse "", "ping");
                    var answer = JS.obj();
                    JS.putStr(self.a, &answer, "jsonrpc", "2.0") catch {};
                    JS.put(self.a, &answer, "id", idv) catch {};
                    if (is_ping) {
                        JS.put(self.a, &answer, "result", JS.obj()) catch {};
                    } else {
                        var er = JS.obj();
                        JS.putInt(self.a, &er, "code", -32601) catch {};
                        JS.putStr(self.a, &er, "message", "not supported by this client") catch {};
                        JS.put(self.a, &answer, "error", er) catch {};
                    }
                    if (self.send(answer)) |m| return .{ .err = m };
                }
                continue;
            }
            if (JS.get(msg, "id") == null or JS.intField(msg, "id") != @as(i64, @intCast(wanted))) continue;
            if (JS.truthy(JS.get(msg, "error") orelse .null)) {
                const er = JS.get(msg, "error").?;
                if (er == .object) {
                    const m = JS.get(er, "message") orelse JS.str("error");
                    return .{ .err = if (m == .string) m.string else (JS.pyStr(self.a, m) catch "error") };
                }
                return .{ .err = JS.pyStr(self.a, er) catch "error" };
            }
            const result = JS.get(msg, "result") orelse JS.obj();
            return .{ .ok = if (result == .object) result else JS.obj() };
        }
    }

    pub fn tools(self: *Client) ToolsResult {
        var found: std.ArrayList(J) = .empty;
        defer found.deinit(self.a);
        var cursor: J = .null;
        var page_i: usize = 0;
        while (page_i < 50) : (page_i += 1) {
            var params = JS.obj();
            if (JS.truthy(cursor)) JS.put(self.a, &params, "cursor", cursor) catch {};
            const page = switch (self.request("tools/list", params)) {
                .ok => |v| v,
                .err => |m| return .{ .err = m },
            };
            if (JS.get(page, "tools")) |ts| if (ts == .array) {
                for (ts.array.items) |t| {
                    if (found.items.len >= MAX_TOOL_DESCRIPTORS) break;
                    if (t == .object and JS.truthy(JS.get(t, "name") orelse .null)) found.append(self.a, t) catch {};
                }
            };
            if (found.items.len >= MAX_TOOL_DESCRIPTORS) break;
            cursor = JS.get(page, "nextCursor") orelse .null;
            if (!JS.truthy(cursor)) break;
        }
        return .{ .ok = found.toOwnedSlice(self.a) catch &.{} };
    }

    pub fn call(self: *Client, tool: []const u8, arguments: J) JsonResult {
        var params = JS.obj();
        JS.putStr(self.a, &params, "name", tool) catch {};
        JS.put(self.a, &params, "arguments", arguments) catch {};
        return self.request("tools/call", params);
    }

    pub fn close(self: *Client) void {
        switch (self.transport) {
            .stdio => |*t| t.close(),
            else => {},
        }
    }
};

// ---- persistent stdio daemon --------------------------------------------------------------------------------- //

fn fnv1a(bytes: []const u8) u64 {
    var hash: u64 = 0xcbf29ce484222325;
    for (bytes) |b| {
        hash ^= b;
        hash = hash *% 0x00000100000001b3;
    }
    return hash;
}

pub fn socketPath(io: Io, a: Allocator, name: []const u8, spec: J) ![]u8 {
    var sig_obj = JS.obj();
    const args_j: J = blk: {
        const av = JS.get(spec, "args") orelse .null;
        if (JS.truthy(av)) break :blk av;
        break :blk JS.arr(a);
    };
    try JS.put(a, &sig_obj, "args", args_j);
    try JS.put(a, &sig_obj, "command", JS.get(spec, "command") orelse .null);
    try JS.put(a, &sig_obj, "cwd", JS.get(spec, "cwd") orelse .null);
    var env_obj = JS.obj();
    if (JS.get(spec, "env")) |ev| if (ev == .object) {
        var it = ev.object.iterator();
        while (it.next()) |e| try env_obj.object.put(a, e.key_ptr.*, JS.str(try expand(a, e.value_ptr.*)));
    };
    try JS.put(a, &sig_obj, "env", env_obj);
    const sig_text = try JS.default(a, sig_obj);
    const hash = fnv1a(sig_text);
    const sig = try std.fmt.allocPrint(a, "{x:0>16}", .{hash});
    const short_sig = sig[0..12];
    const home = try env.freehandHome(a);
    const root = try std.fs.path.join(a, &.{ home, "mcp" });
    fsutil.makePath(io, root);
    if (a.dupeZ(u8, root)) |z| {
        _ = std.c.chmod(z.ptr, 0o700);
    } else |_| {}
    var short: std.ArrayList(u8) = .empty;
    defer short.deinit(a);
    var count: usize = 0;
    var i: usize = 0;
    while (i < name.len) {
        if (count >= 20) break;
        const step = core.utf8Step(name[i..]);
        const cp: u21 = step.cp orelse 0xfffd;
        if (cp < 128 and (std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_' or cp == '.' or cp == '-')) {
            try short.append(a, @intCast(cp));
        } else {
            try short.append(a, '_');
        }
        count += 1;
        i += step.len;
    }
    const path = try std.fmt.allocPrint(a, "{s}/{s}-{s}.sock", .{ root, short.items, short_sig });
    if (path.len > SOCKET_PATH_LIMIT) {
        const uid = std.c.getuid();
        return std.fmt.allocPrint(a, "/tmp/zhand-mcp-{d}-{s}.sock", .{ uid, short_sig });
    }
    return path;
}

fn connectSock(io: Io, path: []const u8) !Io.net.Stream {
    const ua = try Io.net.UnixAddress.init(path);
    return ua.connect(io);
}

fn sockCall(io: Io, a: Allocator, path: []const u8, payload: J, timeout_s: f64) JsonResult {
    const stream = connectSock(io, path) catch |e| return .{ .err = std.fmt.allocPrint(a, "could not reach the persistent MCP proxy ({s})", .{@errorName(e)}) catch "proxy unreachable" };
    var s = stream;
    defer s.close(io);
    const line = std.fmt.allocPrint(a, "{s}\n", .{JS.unicode(a, payload) catch return .{ .err = "out of memory" }}) catch return .{ .err = "out of memory" };
    var wbuf: [4096]u8 = undefined;
    var w = s.writer(io, &wbuf);
    w.interface.writeAll(line) catch |e| return .{ .err = std.fmt.allocPrint(a, "could not reach the persistent MCP proxy ({s})", .{@errorName(e)}) catch "proxy unreachable" };
    w.interface.flush() catch {};
    // Read until EOF with a deadline.
    var rbuf: [4096]u8 = undefined;
    var r = s.reader(io, &rbuf);
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(a);
    const deadline = core.now() + timeout_s;
    while (true) {
        const remaining: i32 = @intFromFloat(@max((deadline - core.now()) * 1000.0, 0));
        if (remaining <= 0) return .{ .err = a.dupe(u8, "the persistent MCP proxy did not answer in time") catch "timeout" };
        var fds = [_]std.posix.pollfd{.{ .fd = s.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, @min(remaining, 250)) catch 0;
        if (ready == 0) continue;
        var tmp: [8192]u8 = undefined;
        const n = r.interface.readSliceShort(&tmp) catch break;
        if (n == 0) break;
        if (raw.items.len + n > 8 * 1024 * 1024) return .{ .err = a.dupe(u8, "the persistent MCP proxy answered too much") catch "too much" };
        raw.appendSlice(a, tmp[0..n]) catch return .{ .err = a.dupe(u8, "out of memory") catch "out of memory" };
    }
    const text = std.mem.trim(u8, raw.items, " \t\r\n");
    if (text.len == 0) return .{ .err = a.dupe(u8, "the persistent MCP proxy closed without answering") catch "closed" };
    const data = JS.parseMaybe(a, text) orelse return .{ .err = a.dupe(u8, "the persistent MCP proxy answered something unreadable") catch "unreadable" };
    if (JS.truthy(JS.get(data, "error") orelse .null)) {
        return .{ .err = JS.pyStr(a, JS.get(data, "error").?) catch "proxy error" };
    }
    return .{ .ok = data };
}

pub const PersistentSession = struct {
    io: Io,
    a: Allocator,
    name: []const u8,
    socket: []const u8,
    timeout_s: f64,

    fn open(io: Io, a: Allocator, name: []const u8, spec: J, timeout_s: f64) union(enum) { ok: PersistentSession, err: []const u8 } {
        const socket = socketPath(io, a, name, spec) catch return .{ .err = "out of memory" };
        const ps = PersistentSession{ .io = io, .a = a, .name = name, .socket = socket, .timeout_s = timeout_s };
        if (ps.ensureRunning(name)) |err_msg| return .{ .err = err_msg };
        return .{ .ok = ps };
    }

    fn answersPing(self: PersistentSession) bool {
        const r = sockCall(self.io, self.a, self.socket, blk: {
            var o = JS.obj();
            JS.putStr(self.a, &o, "op", "ping") catch {};
            break :blk o;
        }, 2.0);
        return r == .ok;
    }

    fn ensureRunning(self: PersistentSession, name: []const u8) ?[]const u8 {
        if (fsutil.exists(self.io, self.socket)) {
            if (self.answersPing()) return null;
            fsutil.removeFile(self.io, self.socket);
        }
        const exe = Io.Dir.cwd().realPathFileAlloc(self.io, "/proc/self/exe", self.a) catch return self.a.dupe(u8, "cannot find this program") catch "cannot find this program";
        _ = std.process.spawn(self.io, .{
            .argv = &.{ exe, "mcp", "_daemon", name },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .pgid = 0,
        }) catch return self.a.dupe(u8, "could not start the persistent server") catch "could not start";
        const deadline = core.now() + @min(self.timeout_s, 15.0);
        while (core.now() < deadline) {
            if (fsutil.exists(self.io, self.socket) and self.answersPing()) return null;
            self.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        return self.a.dupe(u8, "the persistent server did not start in time") catch "did not start";
    }

    fn restart(self: PersistentSession) ?[]const u8 {
        fsutil.removeFile(self.io, self.socket);
        return self.ensureRunning(self.name);
    }

    fn tools(self: PersistentSession) ToolsResult {
        var payload = JS.obj();
        JS.putStr(self.a, &payload, "op", "tools") catch {};
        var tries: u32 = 0;
        while (true) {
            const reply = switch (sockCall(self.io, self.a, self.socket, payload, self.timeout_s)) {
                .ok => |v| v,
                .err => |m| {
                    if (tries == 0 and isProxyDisconnected(m)) {
                        tries += 1;
                        if (self.restart()) |reconnect_err| {
                            return .{ .err = std.fmt.allocPrint(self.a, "{s}; reconnect failed: {s}", .{ m, reconnect_err }) catch m };
                        }
                        continue;
                    }
                    return .{ .err = m };
                },
            };
            if (JS.get(reply, "tools")) |ts| if (ts == .array) return .{ .ok = ts.array.items };
            return .{ .ok = &.{} };
        }
    }

    fn call(self: PersistentSession, tool: []const u8, arguments: J) JsonResult {
        var payload = JS.obj();
        JS.putStr(self.a, &payload, "op", "call") catch {};
        JS.putStr(self.a, &payload, "tool", tool) catch {};
        JS.put(self.a, &payload, "arguments", arguments) catch {};
        var tries: u32 = 0;
        while (true) {
            const reply = switch (sockCall(self.io, self.a, self.socket, payload, self.timeout_s)) {
                .ok => |v| v,
                .err => |m| {
                    if (tries == 0 and isProxyDisconnected(m)) {
                        tries += 1;
                        if (self.restart()) |reconnect_err| {
                            return .{ .err = std.fmt.allocPrint(self.a, "{s}; reconnect failed: {s}", .{ m, reconnect_err }) catch m };
                        }
                        continue;
                    }
                    return .{ .err = m };
                },
            };
            const result = JS.get(reply, "result") orelse JS.obj();
            return .{ .ok = if (result == .object) result else JS.obj() };
        }
    }
};

fn isProxyDisconnected(message: []const u8) bool {
    return std.mem.startsWith(u8, message, "could not reach the persistent MCP proxy") or
        std.mem.indexOf(u8, message, "persistent MCP proxy closed without answering") != null or
        std.mem.indexOf(u8, message, "persistent MCP proxy answered something unreadable") != null;
}

pub fn isTransportFailure(message: []const u8) bool {
    const lower_hit = std.mem.indexOf(u8, message, "stopped (exit status") != null or
        std.mem.indexOf(u8, message, "did not answer") != null or
        std.mem.indexOf(u8, message, "no answer from the server") != null or
        std.mem.indexOf(u8, message, "could not reach") != null or
        std.mem.indexOf(u8, message, "closed without answering") != null or
        std.mem.indexOf(u8, message, "answered too much") != null or
        std.mem.indexOf(u8, message, "answer was too large") != null or
        std.mem.indexOf(u8, message, "ConnectionRefused") != null or
        std.mem.indexOf(u8, message, "BrokenPipe") != null or
        std.mem.indexOf(u8, message, "ConnectionReset") != null or
        std.mem.indexOf(u8, message, "EndOfStream") != null;
    return lower_hit;
}

pub const Session = union(enum) {
    fresh: Client,
    persistent: PersistentSession,

    pub fn tools(self: *Session) ToolsResult {
        return switch (self.*) {
            .fresh => |*c| c.tools(),
            .persistent => |p| p.tools(),
        };
    }

    pub fn call(self: *Session, tool: []const u8, arguments: J) JsonResult {
        return switch (self.*) {
            .fresh => |*c| c.call(tool, arguments),
            .persistent => |p| p.call(tool, arguments),
        };
    }

    pub fn close(self: *Session) void {
        switch (self.*) {
            .fresh => |*c| c.close(),
            else => {},
        }
    }
};

pub fn openSession(io: Io, a: Allocator, name: []const u8, spec: J, timeout_s: f64) union(enum) { ok: Session, err: []const u8 } {
    if (isDisabled(spec)) return .{ .err = std.fmt.allocPrint(a, "MCP server '{s}' is disabled", .{name}) catch "MCP server is disabled" };
    if (isPersistentStdio(spec)) {
        return switch (PersistentSession.open(io, a, name, spec, timeout_s)) {
            .ok => |p| .{ .ok = .{ .persistent = p } },
            .err => |m| .{ .err = m },
        };
    }
    return switch (Client.open(io, a, spec, timeout_s)) {
        .ok => |c| .{ .ok = .{ .fresh = c } },
        .err => |m| .{ .err = m },
    };
}

fn reopenBackend(io: Io, a: Allocator, client: *Client, spec: J) ?[]const u8 {
    io.sleep(.fromMilliseconds(25), .awake) catch {};
    const opened = switch (Client.open(io, a, spec, TIMEOUT_S)) {
        .ok => |c| c,
        .err => |m| return m,
    };
    client.close();
    client.* = opened;
    return null;
}

fn daemonTools(io: Io, a: Allocator, client: *Client, spec: J) ToolsResult {
    const first = client.tools();
    switch (first) {
        .ok => return first,
        .err => |m| {
            if (!isTransportFailure(m)) return first;
            if (reopenBackend(io, a, client, spec)) |re| {
                return .{ .err = std.fmt.allocPrint(a, "{s}; reconnect failed: {s}", .{ m, re }) catch m };
            }
            return client.tools();
        },
    }
}

fn daemonCall(io: Io, a: Allocator, client: *Client, spec: J, tool: []const u8, arguments: J) JsonResult {
    const first = client.call(tool, arguments);
    switch (first) {
        .ok => return first,
        .err => |m| {
            if (!isTransportFailure(m)) return first;
            if (reopenBackend(io, a, client, spec)) |re| {
                return .{ .err = std.fmt.allocPrint(a, "{s}; reconnect failed: {s}", .{ m, re }) catch m };
            }
            return client.call(tool, arguments);
        },
    }
}

fn serveDaemon(io: Io, a: Allocator, name: []const u8, spec: J, idle_s: f64) i32 {
    const socket = socketPath(io, a, name, spec) catch return 1;
    fsutil.removeFile(io, socket);
    const ua = Io.net.UnixAddress.init(socket) catch return 1;
    const old_umask = std.c.umask(0o077);
    const listen_result = ua.listen(io, .{});
    _ = std.c.umask(old_umask);
    var listener = listen_result catch return 1;
    defer listener.deinit(io);
    defer fsutil.removeFile(io, socket);
    if (a.dupeZ(u8, socket)) |z| {
        _ = std.c.chmod(z.ptr, 0o600);
    } else |_| {}
    var spec_open = JS.clone(a, spec) catch spec;
    if (spec_open == .object) JS.putBool(a, &spec_open, "persistent", false) catch {};
    const client_res = Client.open(io, a, spec_open, TIMEOUT_S);
    const client = switch (client_res) {
        .ok => |c| c,
        .err => {
            fsutil.removeFile(io, socket);
            return 1;
        },
    };
    var client_mut = client;
    defer {
        client_mut.close();
        fsutil.removeFile(io, socket);
    }
    var last_active = core.now();
    while (core.now() - last_active < idle_s) {
        const remaining_ms: i32 = @intFromFloat(@max((idle_s - (core.now() - last_active)) * 1000.0, 0));
        var fds = [_]std.posix.pollfd{.{ .fd = listener.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, @min(remaining_ms, 500)) catch 0;
        if (ready == 0) continue;
        const stream = listener.accept(io) catch {
            io.sleep(.fromMilliseconds(20), .awake) catch {};
            continue;
        };
        var s = stream;
        defer s.close(io);
        var rbuf: [4096]u8 = undefined;
        var r = s.reader(io, &rbuf);
        var req_buf: std.ArrayList(u8) = .empty;
        defer req_buf.deinit(a);
        while (req_buf.items.len < 4 * 1024 * 1024) {
            const b = r.interface.takeByte() catch break;
            req_buf.append(a, b) catch break;
            if (b == '\n') break;
        }
        const trimmed = std.mem.trim(u8, req_buf.items, " \t\r\n");
        const request = if (trimmed.len == 0) JS.obj() else (JS.parseMaybe(a, trimmed) orelse JS.obj());
        var reply = JS.obj();
        var do_stop = false;
        const op = JS.string(request, "op") orelse "";
        if (std.mem.eql(u8, op, "ping")) {
            JS.putBool(a, &reply, "ok", true) catch {};
        } else if (std.mem.eql(u8, op, "tools")) {
            switch (daemonTools(io, a, &client_mut, spec_open)) {
                .ok => |tools| {
                    var arr = JS.arr(a);
                    for (tools) |t| arr.array.append(t) catch {};
                    JS.put(a, &reply, "tools", arr) catch {};
                },
                .err => |m| JS.putStr(a, &reply, "error", m) catch {},
            }
        } else if (std.mem.eql(u8, op, "call")) {
            const arguments: J = blk: {
                const av = JS.get(request, "arguments") orelse .null;
                if (av == .object) break :blk av;
                break :blk JS.obj();
            };
            switch (daemonCall(io, a, &client_mut, spec_open, JS.string(request, "tool") orelse "", arguments)) {
                .ok => |result| JS.put(a, &reply, "result", result) catch {},
                .err => |m| JS.putStr(a, &reply, "error", m) catch {},
            }
        } else if (std.mem.eql(u8, op, "stop")) {
            JS.putBool(a, &reply, "ok", true) catch {};
            do_stop = true;
        } else {
            JS.putStr(a, &reply, "error", std.fmt.allocPrint(a, "unknown op {s}", .{JS.pyStr(a, JS.get(request, "op") orelse .null) catch ""}) catch "unknown op") catch {};
        }
        const line = std.fmt.allocPrint(a, "{s}\n", .{JS.unicode(a, reply) catch "{}"}) catch "{\"error\":\"out of memory\"}\n";
        var wbuf: [4096]u8 = undefined;
        var w = s.writer(io, &wbuf);
        w.interface.writeAll(line) catch {};
        w.interface.flush() catch {};
        if (do_stop) return 0;
        last_active = core.now();
    }
    return 0;
}

/// Ask a persistent daemon to stop and clean up its socket. Does not start one.
pub fn stopPersistent(io: Io, a: Allocator, name: []const u8, spec: J) bool {
    const socket = socketPath(io, a, name, spec) catch return false;
    if (!fsutil.exists(io, socket)) return false;
    var payload = JS.obj();
    JS.putStr(a, &payload, "op", "stop") catch return false;
    const r = sockCall(io, a, socket, payload, 3.0);
    const ok = r == .ok;
    const deadline = core.now() + 2.0;
    while (fsutil.exists(io, socket) and core.now() < deadline) {
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    fsutil.removeFile(io, socket);
    return ok;
}

// ---- results and the note ---------------------------------------------------------------------------------- //

fn base64DecodeBounded(a: Allocator, text: []const u8, max_bytes: usize) ?[]u8 {
    if (text.len > ((max_bytes + 2) / 3 + 1) * 4 + 16) return null;
    var out: std.ArrayList(u8) = .empty;
    var bits: u32 = 0;
    var count: u32 = 0;
    for (text) |c| {
        const v: u8 = switch (c) {
            'A'...'Z' => c - 'A',
            'a'...'z' => c - 'a' + 26,
            '0'...'9' => c - '0' + 52,
            '+', '-' => 62,
            '/', '_' => 63,
            else => continue,
        };
        bits = (bits << 6) | v;
        count += 6;
        if (count >= 8) {
            count -= 8;
            out.append(a, @truncate(bits >> @intCast(count))) catch return null;
            bits &= (@as(u32, 1) << @intCast(count)) - 1;
            if (out.items.len > max_bytes) return null;
        }
    }
    return out.toOwnedSlice(a) catch null;
}

fn freshTempDir(io: Io, a: Allocator) []const u8 {
    const rnd = core.randomHex(io, a, 6) catch "000000";
    const dir = std.fmt.allocPrint(a, "/tmp/zhand-mcp-{s}", .{rnd}) catch "/tmp";
    fsutil.makePath(io, dir);
    return dir;
}

fn safeExtension(a: Allocator, mime: []const u8) []const u8 {
    var subtype = if (std.mem.indexOfScalar(u8, mime, '/')) |i| mime[i + 1 ..] else mime;
    if (std.mem.indexOfScalar(u8, subtype, '+')) |i| subtype = subtype[0..i];
    if (std.mem.indexOfScalar(u8, subtype, ';')) |i| subtype = subtype[0..i];
    const trimmed = std.mem.trim(u8, subtype, " \t");
    if (trimmed.len == 0 or trimmed.len > 10) return "bin";
    var ok = true;
    for (trimmed) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c))) {
        ok = false;
    };
    if (!ok) return "bin";
    _ = a;
    return trimmed;
}

/// A tool's result as text: its text parts, and for anything else where it was saved or what it is.
/// Output, resource text, media parts, and decoded images are all bounded.
pub fn resultText(io: Io, a: Allocator, result: J, save_dir: ?[]const u8) []const u8 {
    const MAX_MEDIA_PARTS: usize = 16;
    var out_parts: std.ArrayList([]const u8) = .empty;
    defer out_parts.deinit(a);
    var folder: ?[]const u8 = save_dir;
    var media_count: usize = 0;
    var media_bytes: usize = 0;
    var part_count: usize = 0;
    if (JS.get(result, "content")) |content| if (content == .array) {
        for (content.array.items) |part| {
            if (out_parts.items.len >= MAX_RESULT_PARTS) break;
            if (part != .object) continue;
            part_count += 1;
            const kind = JS.string(part, "type") orelse "";
            if (std.mem.eql(u8, kind, "text")) {
                const has_text = JS.get(part, "text") != null;
                const t = if (has_text) (JS.pyStr(a, JS.get(part, "text").?) catch "") else "";
                out_parts.append(a, compaction.utf8Take(t, MAX_RESULT_CHARS)) catch {};
            } else if ((std.mem.eql(u8, kind, "image") or std.mem.eql(u8, kind, "audio")) and JS.truthy(JS.get(part, "data") orelse .null)) {
                if (media_count >= MAX_MEDIA_PARTS) {
                    out_parts.append(a, std.fmt.allocPrint(a, "[{s} omitted: media part limit reached]", .{kind}) catch "") catch {};
                    continue;
                }
                media_count += 1;
                const mime = if (JS.truthy(JS.get(part, "mimeType") orelse .null))
                    (JS.pyStr(a, JS.get(part, "mimeType").?) catch "application/octet-stream")
                else
                    "application/octet-stream";
                const data_text = JS.pyStr(a, JS.get(part, "data").?) catch "";
                if (data_text.len > ((MAX_IMAGE_BYTES + 2) / 3 + 1) * 4 + 16) {
                    out_parts.append(a, std.fmt.allocPrint(a, "[{s} ({s}) too large (over {d} bytes), not saved]", .{ kind, compaction.utf8Take(mime, 80), MAX_IMAGE_BYTES }) catch "") catch {};
                    continue;
                }
                const estimated_bytes = (data_text.len / 4) * 3;
                if (estimated_bytes + media_bytes > MAX_RESULT_MEDIA_BYTES) {
                    out_parts.append(a, std.fmt.allocPrint(a, "[{s} ({s}) omitted: total media budget exhausted]", .{ kind, compaction.utf8Take(mime, 80) }) catch "") catch {};
                    continue;
                }
                const bytes = base64DecodeBounded(a, data_text, MAX_IMAGE_BYTES) orelse {
                    out_parts.append(a, std.fmt.allocPrint(a, "[{s} ({s}) too large or invalid base64, not saved]", .{ kind, compaction.utf8Take(mime, 80) }) catch "") catch {};
                    continue;
                };
                media_bytes += bytes.len;
                const folder_path = folder orelse blk: {
                    const d = freshTempDir(io, a);
                    folder = d;
                    break :blk d;
                };
                const ext = safeExtension(a, mime);
                const path = std.fmt.allocPrint(a, "{s}/{s}-{d}.{s}", .{ folder_path, kind, out_parts.items.len + 1, ext }) catch continue;
                if (fsutil.writeFile(io, a, path, bytes, null)) |_| {
                    out_parts.append(a, std.fmt.allocPrint(a, "[{s} ({s}, {d} bytes) saved to {s}]", .{ kind, compaction.utf8Take(mime, 80), bytes.len, path }) catch "") catch {};
                } else |e| {
                    out_parts.append(a, std.fmt.allocPrint(a, "[{s} ({s}) could not be saved: {s}]", .{ kind, compaction.utf8Take(mime, 80), @errorName(e) }) catch "") catch {};
                }
            } else if (std.mem.eql(u8, kind, "resource") and JS.get(part, "resource") != null and JS.get(part, "resource").? == .object) {
                const res = JS.get(part, "resource").?;
                const uri = compaction.utf8Take(JS.pyStr(a, JS.get(res, "uri") orelse JS.str("")) catch "", 1024);
                if (JS.get(res, "text") == null or JS.get(res, "text").? == .null) {
                    out_parts.append(a, std.fmt.allocPrint(a, "[resource {s}]", .{uri}) catch "") catch {};
                } else {
                    out_parts.append(a, compaction.utf8Take(JS.pyStr(a, JS.get(res, "text").?) catch "", MAX_RESOURCE_BYTES)) catch {};
                }
            } else if (std.mem.eql(u8, kind, "resource_link")) {
                const uri = compaction.utf8Take(JS.pyStr(a, JS.get(part, "uri") orelse JS.str("")) catch "", 1024);
                out_parts.append(a, std.fmt.allocPrint(a, "[resource {s}]", .{uri}) catch "") catch {};
            } else {
                out_parts.append(a, compaction.utf8Take(JS.unicode(a, part) catch "", MAX_RESOURCE_BYTES)) catch {};
            }
            if (part_count >= MAX_RESULT_PARTS) {
                out_parts.append(a, "[more content omitted]") catch {};
                break;
            }
        }
    };
    if (out_parts.items.len == 0) {
        if (JS.get(result, "structuredContent")) |sc| if (sc != .null) {
            out_parts.append(a, compaction.utf8Take(JS.indented(a, sc) catch "", MAX_RESULT_CHARS)) catch {};
        };
    }
    const marker = "\n…[truncated]";
    var total: usize = 0;
    for (out_parts.items, 0..) |p, i| {
        if (i > 0) total += 1;
        total +|= p.len;
    }
    const will_truncate = total > MAX_RESULT_CHARS;
    const content_limit = if (will_truncate) MAX_RESULT_CHARS - marker.len else MAX_RESULT_CHARS;
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(a);
    var truncated = will_truncate;
    for (out_parts.items, 0..) |p, i| {
        if (joined.items.len >= content_limit) {
            truncated = true;
            break;
        }
        if (i > 0) {
            if (joined.items.len >= content_limit) {
                truncated = true;
                break;
            }
            joined.append(a, '\n') catch break;
        }
        const remaining = content_limit - joined.items.len;
        if (p.len > remaining) {
            joined.appendSlice(a, compaction.utf8Take(p, remaining)) catch {};
            truncated = true;
            break;
        }
        joined.appendSlice(a, p) catch break;
    }
    if (truncated and joined.items.len + marker.len <= MAX_RESULT_CHARS) joined.appendSlice(a, marker) catch {};
    return joined.toOwnedSlice(a) catch "";
}

// ---- command line ------------------------------------------------------------------------------------------ //

const CliParsed = struct {
    positionals: std.ArrayList([]const u8) = .empty,
    url: ?[]const u8 = null,
    headers: std.ArrayList([]const u8) = .empty,
    env_items: std.ArrayList([]const u8) = .empty,
    persistent: bool = false,
    json: bool = false,
    timeout: ?f64 = null,
    after_dashes: std.ArrayList([]const u8) = .empty,
};

pub const ParseOpts = union(enum) { ok: CliParsed, err: []const u8 };

fn parseOptions(a: Allocator, args: []const []const u8) !ParseOpts {
    var parsed = CliParsed{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            while (i < args.len) : (i += 1) try parsed.after_dashes.append(a, args[i]);
            break;
        }
        var flag = arg;
        var inline_val: ?[]const u8 = null;
        if (std.mem.startsWith(u8, arg, "--")) {
            if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
                flag = arg[0..eq];
                inline_val = arg[eq + 1 ..];
            }
        }
        const needs_value = std.mem.eql(u8, flag, "--url") or std.mem.eql(u8, flag, "--header") or std.mem.eql(u8, flag, "--env") or std.mem.eql(u8, flag, "--timeout");
        if (needs_value) {
            var v: []const u8 = undefined;
            if (inline_val) |x| {
                v = x;
            } else {
                i += 1;
                if (i >= args.len) return .{ .err = try std.fmt.allocPrint(a, "{s} needs a value", .{flag}) };
                v = args[i];
            }
            if (std.mem.eql(u8, flag, "--url")) {
                parsed.url = v;
            } else if (std.mem.eql(u8, flag, "--header")) {
                try parsed.headers.append(a, v);
            } else if (std.mem.eql(u8, flag, "--env")) {
                try parsed.env_items.append(a, v);
            } else {
                parsed.timeout = std.fmt.parseFloat(f64, v) catch return .{ .err = try std.fmt.allocPrint(a, "--timeout: invalid number \"{s}\"", .{v}) };
            }
        } else if (std.mem.eql(u8, flag, "--persistent")) {
            parsed.persistent = true;
        } else if (std.mem.eql(u8, flag, "--json")) {
            parsed.json = true;
        } else if (std.mem.eql(u8, arg, "-")) {
            try parsed.positionals.append(a, arg);
        } else if (arg.len > 0 and arg[0] == '-') {
            return .{ .err = try std.fmt.allocPrint(a, "unknown argument {s}", .{arg}) };
        } else {
            try parsed.positionals.append(a, arg);
        }
    }
    return .{ .ok = parsed };
}

fn usageError(io: Io, a: Allocator, message: []const u8) i32 {
    writeStderrLn(io, std.fmt.allocPrint(a, "{s}\nmini mcp: error: {s}", .{ USAGE, message }) catch "");
    return 2;
}

fn nameIsValid(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isAlphanumeric(name[0])) return false;
    for (name[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-')) return false;
    }
    return true;
}

pub const NameValueResult = union(enum) { ok: J, err: []const u8 };

fn nameValuePairs(a: Allocator, items: []const []const u8) !NameValueResult {
    var pairs = JS.obj();
    for (items) |item| {
        const eq = std.mem.indexOfScalar(u8, item, '=') orelse return .{ .err = try std.fmt.allocPrint(a, "'{s}' is not NAME=VALUE.", .{item}) };
        try pairs.object.put(a, item[0..eq], JS.str(item[eq + 1 ..]));
    }
    return .{ .ok = pairs };
}

fn readAllStdin(io: Io, a: Allocator) []const u8 {
    const f = Io.File.stdin();
    var rbuf: [4096]u8 = undefined;
    var r = f.reader(io, &rbuf);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = r.interface.readSliceShort(&tmp) catch break;
        if (n == 0) break;
        if (buf.items.len + n > 16 * 1024 * 1024) break;
        buf.appendSlice(a, tmp[0..n]) catch break;
    }
    return buf.toOwnedSlice(a) catch "";
}

pub fn runCli(io: Io, a: Allocator, args: []const []const u8) i32 {
    for (args) |arg| if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
        writeStdout(io, USAGE);
        return 0;
    };
    var action: []const u8 = "list";
    var rest: []const []const u8 = args;
    if (args.len > 0) {
        action = args[0];
        rest = args[1..];
    }
    const actions = [_][]const u8{ "list", "add", "remove", "status", "tools", "call", "_daemon" };
    var action_ok = false;
    for (actions) |x| if (std.mem.eql(u8, x, action)) {
        action_ok = true;
    };
    if (!action_ok) return usageError(io, a, std.fmt.allocPrint(a, "invalid choice: '{s}' (choose from list, add, remove, tools, call)", .{action}) catch "");
    const parsed = switch (parseOptions(a, rest) catch |e| ParseOpts{ .err = @errorName(e) }) {
        .ok => |p| p,
        .err => |m| return usageError(io, a, m),
    };
    const settings_j = settings.loadSettings(io, a);
    var raw: J = js_obj_clone(a, JS.get(settings_j, "mcp_servers") orelse .null) orelse JS.obj();
    const known = servers(a, settings_j) catch &.{};
    const positional = struct {
        fn get(p: *const CliParsed, n: usize) ?[]const u8 {
            if (n < p.positionals.items.len) return p.positionals.items[n];
            return null;
        }
    }.get;

    if (std.mem.eql(u8, action, "list") or std.mem.eql(u8, action, "status")) {
        const reports_list = reports(io, a, settings_j);
        if (parsed.json) {
            writeStdoutLn(io, JS.indented(a, reportsJson(io, a, settings_j)) catch "[]");
            return 0;
        }
        if (std.mem.eql(u8, action, "list")) {
            for (known) |srv| {
                const desc = describe(a, srv.spec) catch "";
                var tags: std.ArrayList(u8) = .empty;
                defer tags.deinit(a);
                if (isPersistentStdio(srv.spec)) tags.appendSlice(a, " (persistent)") catch {};
                if (isDisabled(srv.spec)) tags.appendSlice(a, " (disabled)") catch {};
                for (reports_list) |r| if (std.mem.eql(u8, r.name, srv.name)) {
                    if (r.state == .backoff) tags.appendSlice(a, " (backoff)") catch {};
                    if (r.state == .failed) tags.appendSlice(a, " (failed)") catch {};
                };
                writeStdoutLn(io, std.fmt.allocPrint(a, "{s}  {s}{s}", .{ srv.name, desc, tags.items }) catch "");
            }
            if (known.len == 0) writeStdoutLn(io, "No MCP servers. Add one with `zhand mcp add NAME -- COMMAND [ARGS...]` or `zhand mcp add NAME --url URL`.");
            return 0;
        }
        if (reports_list.len == 0) writeStdoutLn(io, "No MCP servers configured.");
        for (reports_list) |r| {
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(a);
            line.appendSlice(a, std.fmt.allocPrint(a, "{s}  {s}", .{ r.name, @tagName(r.state) }) catch "") catch {};
            if (r.persistent) line.appendSlice(a, " (persistent)") catch {};
            if (r.tools != 0) line.appendSlice(a, std.fmt.allocPrint(a, " tools={d}", .{r.tools}) catch "") catch {};
            if (r.failures != 0) line.appendSlice(a, std.fmt.allocPrint(a, " failures={d}", .{r.failures}) catch "") catch {};
            if (r.retry_at) |t| line.appendSlice(a, std.fmt.allocPrint(a, " retry_in={s}s", .{formatSeconds(a, @max(t - core.now(), 0.0))}) catch "") catch {};
            if (r.error_text) |m| line.appendSlice(a, std.fmt.allocPrint(a, " error={s}", .{compaction.utf8Take(m, 300)}) catch "") catch {};
            writeStdoutLn(io, line.items);
        }
        return 0;
    }
    if (std.mem.eql(u8, action, "add")) {
        const env_json = switch (nameValuePairs(a, parsed.env_items.items) catch |e| NameValueResult{ .err = @errorName(e) }) {
            .ok => |v| v,
            .err => |m| {
                writeStderrLn(io, m);
                return 2;
            },
        };
        const headers_json = switch (nameValuePairs(a, parsed.headers.items) catch |e| NameValueResult{ .err = @errorName(e) }) {
            .ok => |v| v,
            .err => |m| {
                writeStderrLn(io, m);
                return 2;
            },
        };
        const name = positional(&parsed, 0) orelse return usageError(io, a, "add needs a server name");
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        if (parsed.positionals.items.len > 1) argv.appendSlice(a, parsed.positionals.items[1..]) catch {};
        argv.appendSlice(a, parsed.after_dashes.items) catch {};
        if (!nameIsValid(name)) {
            writeStderrLn(io, "A server's name is letters, digits, `_`, `.` and `-`.");
            return 2;
        }
        if ((parsed.url != null) == (argv.items.len != 0)) {
            writeStderrLn(io, "Give either --url URL or, after `--`, the command that starts the server.");
            return 2;
        }
        var spec = JS.obj();
        if (parsed.url) |url| {
            JS.putStr(a, &spec, "url", url) catch {};
            if (headers_json.object.count() != 0) JS.put(a, &spec, "headers", headers_json) catch {};
        } else {
            JS.putStr(a, &spec, "command", argv.items[0]) catch {};
            var args_arr = JS.arr(a);
            for (argv.items[1..]) |x| args_arr.array.append(JS.str(x)) catch {};
            JS.put(a, &spec, "args", args_arr) catch {};
            if (env_json.object.count() != 0) JS.put(a, &spec, "env", env_json) catch {};
            if (parsed.persistent) JS.putBool(a, &spec, "persistent", true) catch {};
        }
        raw.object.put(a, name, spec) catch {};
        if (settings.saveSetting(io, a, "mcp_servers", raw) catch |e| @as(?[]const u8, @errorName(e))) |msg| {
            writeStderrLn(io, msg);
            return 2;
        }
        writeStdoutLn(io, std.fmt.allocPrint(a, "Added {s}: {s}\nNew sessions are told about it; `zhand mcp tools {s}` checks that it answers.", .{ name, describe(a, spec) catch "", name }) catch "");
        return 0;
    }
    if (std.mem.eql(u8, action, "remove")) {
        const name = positional(&parsed, 0) orelse return usageError(io, a, "remove needs a server name");
        if (!raw.object.orderedRemove(name)) {
            writeStderrLn(io, std.fmt.allocPrint(a, "No MCP server is called '{s}'.", .{name}) catch "");
            return 1;
        }
        if (settings.saveSetting(io, a, "mcp_servers", raw) catch |e| @as(?[]const u8, @errorName(e))) |msg| {
            writeStderrLn(io, msg);
            return 2;
        }
        writeStdoutLn(io, std.fmt.allocPrint(a, "Removed {s}.", .{name}) catch "");
        return 0;
    }
    // tools / call / _daemon need a known server.
    const name = positional(&parsed, 0) orelse return usageError(io, a, std.fmt.allocPrint(a, "{s} needs a server name", .{action}) catch "");
    var spec_opt: ?J = null;
    for (known) |srv| if (std.mem.eql(u8, srv.name, name)) {
        spec_opt = srv.spec;
    };
    const spec = spec_opt orelse {
        if (known.len == 0) {
            writeStderrLn(io, std.fmt.allocPrint(a, "No MCP server is called '{s}'; none is set up (`zhand mcp add`).", .{name}) catch "");
        } else {
            var names: std.ArrayList(u8) = .empty;
            defer names.deinit(a);
            for (known, 0..) |srv, idx| {
                if (idx > 0) names.appendSlice(a, ", ") catch {};
                names.appendSlice(a, srv.name) catch {};
            }
            writeStderrLn(io, std.fmt.allocPrint(a, "No MCP server is called '{s}'; there are: {s}.", .{ name, names.items }) catch "");
        }
        return 2;
    };
    const timeout_s = parsed.timeout orelse TIMEOUT_S;
    if (std.mem.eql(u8, action, "_daemon")) return serveDaemon(io, a, name, spec, DAEMON_IDLE_S);
    if (std.mem.eql(u8, action, "call")) {
        const tool = positional(&parsed, 1) orelse return usageError(io, a, "call needs a tool name");
        var text = positional(&parsed, 2) orelse "{}";
        if (std.mem.eql(u8, text, "-")) text = readAllStdin(io, a);
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        const arguments = JS.parseMaybe(a, if (trimmed.len == 0) "{}" else trimmed) orelse {
            writeStderrLn(io, "The arguments are not valid JSON (Expecting value: line 1 column 1 (char 0)).");
            return 2;
        };
        if (arguments != .object) {
            writeStderrLn(io, "The arguments must be a JSON object, e.g. '{\"path\": \"README.md\"}'.");
            return 2;
        }
        const rev = serverRevision(a, name, spec) catch "";
        var session = switch (openSession(io, a, name, spec, timeout_s)) {
            .ok => |s| s,
            .err => |m| {
                if (isDisabled(spec)) {
                    writeStderrLn(io, std.fmt.allocPrint(a, "{s}: {s}", .{ name, m }) catch "");
                    return 1;
                }
                _ = noteServerFailure(io, a, name, rev, m);
                writeStderrLn(io, std.fmt.allocPrint(a, "{s}: MCP server failed: {s}", .{ name, m }) catch "");
                return 1;
            },
        };
        defer session.close();
        switch (session.call(tool, arguments)) {
            .ok => |result| {
                noteServerReady(io, name, rev, 0);
                writeStdoutLn(io, resultText(io, a, result, null));
                return if (JS.truthy(JS.get(result, "isError") orelse .null)) 1 else 0;
            },
            .err => |m| {
                if (isTransportFailure(m)) _ = noteServerFailure(io, a, name, rev, m);
                writeStderrLn(io, std.fmt.allocPrint(a, "{s}: MCP tool failed: {s}", .{ name, m }) catch "");
                return 1;
            },
        }
    }
    // tools
    const tools_rev = serverRevision(a, name, spec) catch "";
    var session = switch (openSession(io, a, name, spec, timeout_s)) {
        .ok => |s| s,
        .err => |m| {
            if (isDisabled(spec)) {
                writeStderrLn(io, std.fmt.allocPrint(a, "{s}: {s}", .{ name, m }) catch "");
                return 1;
            }
            _ = noteServerFailure(io, a, name, tools_rev, m);
            writeStderrLn(io, std.fmt.allocPrint(a, "{s}: MCP server failed: {s}", .{ name, m }) catch "");
            return 1;
        },
    };
    defer session.close();
    const tool_list = switch (session.tools()) {
        .ok => |ts| ts,
        .err => |m| {
            _ = noteServerFailure(io, a, name, tools_rev, m);
            writeStderrLn(io, std.fmt.allocPrint(a, "{s}: MCP server failed: {s}", .{ name, m }) catch "");
            return 1;
        },
    };
    noteServerReady(io, name, tools_rev, tool_list.len);
    if (parsed.json) {
        var arr = JS.arr(a);
        for (tool_list) |t| arr.array.append(cliBoundedTool(a, t)) catch {};
        writeStdoutLn(io, JS.indented(a, arr) catch "[]");
    } else if (positional(&parsed, 1)) |wanted| {
        var found: ?J = null;
        for (tool_list) |t| if (std.mem.eql(u8, JS.string(t, "name") orelse "", wanted)) {
            found = t;
        };
        const f = found orelse {
            var names: std.ArrayList(u8) = .empty;
            defer names.deinit(a);
            for (tool_list, 0..) |t, idx| {
                if (idx > 0) names.appendSlice(a, ", ") catch {};
                names.appendSlice(a, JS.pyStr(a, JS.get(t, "name") orelse JS.str("")) catch "") catch {};
            }
            writeStderrLn(io, std.fmt.allocPrint(a, "{s} has no tool '{s}'; it has: {s}.", .{ name, wanted, names.items }) catch "");
            return 1;
        };
        const shown = cliBoundedTool(a, f);
        const shown_name = JS.string(shown, "name") orelse "";
        const shown_desc = JS.string(shown, "description") orelse "";
        const shown_schema = JS.get(shown, "inputSchema") orelse JS.obj();
        const desc_trim = std.mem.trim(u8, shown_desc, " \t\r\n");
        writeStdoutLn(io, std.fmt.allocPrint(a, "{s}\n{s}\n\nInput schema:\n{s}", .{ shown_name, desc_trim, JS.indented(a, shown_schema) catch "{}" }) catch "");
    } else {
        for (tool_list) |t| {
            const shown = cliBoundedTool(a, t);
            const shown_name = JS.string(shown, "name") orelse "";
            const description = JS.string(shown, "description") orelse "";
            var first: []const u8 = "";
            var lit = std.mem.splitScalar(u8, std.mem.trim(u8, description, " \t\r\n"), '\n');
            if (lit.next()) |line_v| first = compaction.utf8Take(line_v, 160);
            writeStdoutLn(io, std.fmt.allocPrint(a, "{s}  {s}", .{ shown_name, first }) catch "");
        }
        if (tool_list.len == 0) writeStdoutLn(io, std.fmt.allocPrint(a, "{s} offers no tools.", .{name}) catch "");
    }
    return 0;
}

fn cliBoundedText(a: Allocator, text: []const u8, max: usize) []const u8 {
    const bounded = compaction.utf8Take(text, max);
    const out = a.alloc(u8, bounded.len) catch return bounded;
    for (bounded, 0..) |c, i| {
        out[i] = if ((c < 0x20 and c != '\n' and c != '\t' and c != '\r') or c == 0x7f) ' ' else c;
    }
    return out;
}

fn cliBoundedTool(a: Allocator, t: J) J {
    const CLI_DESC_CHARS: usize = 4000;
    const CLI_SCHEMA_BYTES: usize = 32_000;
    var o = JS.obj();
    const raw_name = JS.string(t, "name") orelse "";
    JS.putStr(a, &o, "name", cliBoundedText(a, raw_name, 200)) catch {};
    const raw_desc = JS.string(t, "description") orelse "";
    JS.putStr(a, &o, "description", cliBoundedText(a, raw_desc, CLI_DESC_CHARS)) catch {};
    var schema: J = JS.get(t, "inputSchema") orelse JS.obj();
    if (schema != .object) schema = JS.obj();
    const compact_len = if (JS.compact(a, schema)) |c| c.len else |_| 0;
    if (compact_len > CLI_SCHEMA_BYTES) {
        var placeholder = JS.obj();
        JS.putStr(a, &placeholder, "type", "object") catch {};
        JS.putStr(a, &placeholder, "description", "[schema omitted: too large]") catch {};
        schema = placeholder;
    }
    JS.put(a, &o, "inputSchema", schema) catch {};
    return o;
}

fn js_obj_clone(a: Allocator, v: J) ?J {
    if (v != .object) return null;
    return JS.clone(a, v) catch null;
}

test "MCP registry revision, health backoff, and server reporting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const rnd = try core.randomHex(io, a, 4);

    var cfg = JS.obj();
    var server_map = JS.obj();
    var spec = JS.obj();
    try JS.putStr(a, &spec, "command", "python3");
    var args = JS.arr(a);
    try args.array.append(JS.str("one.py"));
    try JS.put(a, &spec, "args", args);
    try JS.put(a, &server_map, "alpha", spec);
    try JS.put(a, &cfg, "mcp_servers", server_map);
    const r1 = try registryRevision(a, cfg);
    const r1b = try registryRevision(a, cfg);
    try std.testing.expectEqualStrings(r1, r1b);
    var args2 = JS.arr(a);
    try args2.array.append(JS.str("two.py"));
    try JS.put(a, &spec, "args", args2);
    try JS.put(a, &server_map, "alpha", spec);
    const r2 = try registryRevision(a, cfg);
    try std.testing.expect(!std.mem.eql(u8, r1, r2));
    const srev = try serverRevision(a, "alpha", spec);
    try std.testing.expectEqualStrings(srev, try serverRevision(a, "alpha", spec));
    try std.testing.expect(!std.mem.eql(u8, srev, try serverRevision(a, "beta", spec)));

    try std.testing.expectEqual(@as(f64, 1.0), backoffDelay(1));
    try std.testing.expectEqual(@as(f64, 2.0), backoffDelay(2));
    try std.testing.expectEqual(@as(f64, 4.0), backoffDelay(3));
    try std.testing.expectEqual(BACKOFF_MAX_S, backoffDelay(50));

    const name = try std.fmt.allocPrint(a, "health-{s}", .{rnd});
    var healthy_spec = JS.obj();
    try JS.putStr(a, &healthy_spec, "command", "python3");
    var healthy_map = JS.obj();
    try JS.put(a, &healthy_map, name, healthy_spec);
    var healthy_cfg = JS.obj();
    try JS.put(a, &healthy_cfg, "mcp_servers", healthy_map);
    const key_rev = try serverRevision(a, name, healthy_spec);
    try std.testing.expect(backoffRemaining(io, name, key_rev) == 0.0);
    const retry_note = noteServerFailure(io, a, name, key_rev, "could not start server");
    try std.testing.expect(std.mem.indexOf(u8, retry_note, "retrying after") != null);
    try std.testing.expect(backoffRemaining(io, name, key_rev) > 0.0);
    const snap = healthSnapshot(io, a, name, key_rev).?;
    try std.testing.expectEqual(@as(u32, 1), snap.failures);
    try std.testing.expectEqualStrings("could not start server", snap.error_text.?);
    const backoff_reports = reports(io, a, healthy_cfg);
    try std.testing.expectEqual(@as(usize, 1), backoff_reports.len);
    try std.testing.expectEqual(ServerState.backoff, backoff_reports[0].state);
    try std.testing.expectEqual(@as(u32, 1), backoff_reports[0].failures);
    try std.testing.expect(backoff_reports[0].retry_at != null);
    noteServerReady(io, name, key_rev, 3);
    try std.testing.expect(backoffRemaining(io, name, key_rev) == 0.0);
    const ready_reports = reports(io, a, healthy_cfg);
    try std.testing.expectEqual(ServerState.ready, ready_reports[0].state);
    try std.testing.expectEqual(@as(usize, 3), ready_reports[0].tools);
    try std.testing.expect(ready_reports[0].error_text == null);

    var states = JS.obj();
    var off = JS.obj();
    try JS.putStr(a, &off, "command", "python3");
    try JS.putBool(a, &off, "disabled", true);
    try JS.put(a, &states, "off", off);
    try JS.put(a, &states, "bad", JS.obj());
    var states_cfg = JS.obj();
    try JS.put(a, &states_cfg, "mcp_servers", states);
    const state_reports = reports(io, a, states_cfg);
    try std.testing.expectEqual(@as(usize, 2), state_reports.len);
    var saw_disabled = false;
    var saw_invalid = false;
    for (state_reports) |sr| {
        if (std.mem.eql(u8, sr.name, "off") and sr.state == .disabled) saw_disabled = true;
        if (std.mem.eql(u8, sr.name, "bad") and sr.state == .invalid) saw_invalid = true;
    }
    try std.testing.expect(saw_disabled and saw_invalid);
}

test "MCP resultText bounds text, resources, images, and part counts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const rnd = try core.randomHex(io, a, 4);
    const dir = try std.fmt.allocPrint(a, "/tmp/zhand-mcp-result-{s}", .{rnd});
    fsutil.makePath(io, dir);
    defer fsutil.removeTree(io, dir);

    const big = try a.alloc(u8, 100_000);
    @memset(big, 'x');
    var content = JS.arr(a);
    var text_part = JS.obj();
    try JS.putStr(a, &text_part, "type", "text");
    try JS.putStr(a, &text_part, "text", big);
    try content.array.append(text_part);
    var res_part = JS.obj();
    try JS.putStr(a, &res_part, "type", "resource");
    var res = JS.obj();
    try JS.putStr(a, &res, "uri", "file:///tmp/example");
    try JS.putStr(a, &res, "text", big);
    try JS.put(a, &res_part, "resource", res);
    try content.array.append(res_part);
    var result = JS.obj();
    try JS.put(a, &result, "content", content);
    const out = resultText(io, a, result, dir);
    try std.testing.expect(out.len <= MAX_RESULT_CHARS);
    try std.testing.expect(std.mem.indexOf(u8, out, "truncated") != null);

    const huge_b64 = try a.alloc(u8, 6 * 1024 * 1024);
    @memset(huge_b64, 'A');
    var img_content = JS.arr(a);
    var huge_img = JS.obj();
    try JS.putStr(a, &huge_img, "type", "image");
    try JS.putStr(a, &huge_img, "mimeType", "image/png");
    try JS.putStr(a, &huge_img, "data", huge_b64);
    try img_content.array.append(huge_img);
    var huge_result = JS.obj();
    try JS.put(a, &huge_result, "content", img_content);
    const huge_out = resultText(io, a, huge_result, dir);
    try std.testing.expect(std.mem.indexOf(u8, huge_out, "too large") != null);
    try std.testing.expect(!fsutil.exists(io, try std.fs.path.join(a, &.{ dir, "image-1.png" })));

    var good_content = JS.arr(a);
    var good_img = JS.obj();
    try JS.putStr(a, &good_img, "type", "image");
    try JS.putStr(a, &good_img, "mimeType", "image/png");
    try JS.putStr(a, &good_img, "data", "aGVsbG8=");
    try good_content.array.append(good_img);
    var good_result = JS.obj();
    try JS.put(a, &good_result, "content", good_content);
    const good_out = resultText(io, a, good_result, dir);
    try std.testing.expect(std.mem.indexOf(u8, good_out, "saved to") != null);
    const saved = try std.fs.path.join(a, &.{ dir, "image-1.png" });
    try std.testing.expectEqualStrings("hello", fsutil.readFileNoLimit(io, a, saved).?);

    var many_content = JS.arr(a);
    for (0..200) |_| {
        var p = JS.obj();
        try JS.putStr(a, &p, "type", "text");
        try JS.putStr(a, &p, "text", "part");
        try many_content.array.append(p);
    }
    var many_result = JS.obj();
    try JS.put(a, &many_result, "content", many_content);
    const many_out = resultText(io, a, many_result, dir);
    try std.testing.expect(many_out.len <= MAX_RESULT_CHARS);
    try std.testing.expect(std.mem.indexOf(u8, many_out, "omitted") != null);
}

test "MCP socket path is inside a 0700 directory and disabled sessions are rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const rnd = try core.randomHex(io, a, 4);
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-mcp-sock-{s}", .{rnd});
    const old_home = env.test_home_override;
    defer env.test_home_override = old_home;
    defer fsutil.removeTree(io, home);
    fsutil.makePath(io, home);
    env.test_home_override = home;

    var spec = JS.obj();
    try JS.putStr(a, &spec, "command", "python3");
    try JS.putBool(a, &spec, "persistent", true);
    const path = try socketPath(io, a, "srv", spec);
    try std.testing.expect(std.mem.startsWith(u8, path, try std.fs.path.join(a, &.{ home, "mcp" })));
    const root = std.fs.path.dirname(path).?;
    const st = try Io.Dir.cwd().statFile(io, root, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), st.permissions.toMode() & 0o777);

    var disabled = JS.obj();
    try JS.putStr(a, &disabled, "command", "python3");
    try JS.putBool(a, &disabled, "disabled", true);
    switch (openSession(io, a, "srv", disabled, 0.2)) {
        .ok => return error.TestUnexpectedResult,
        .err => |m| try std.testing.expect(std.mem.indexOf(u8, m, "disabled") != null),
    }
}

const ReconnectHttpCtx = struct {
    io: Io,
    srv: Io.net.Server,
    requests: usize = 0,
    inits: usize = 0,
    error_text: ?[]const u8 = null,

    fn run(ctx: *ReconnectHttpCtx) void {
        const steps = 6;
        for (0..steps) |_| {
            const stream = ctx.srv.accept(ctx.io) catch {
                ctx.error_text = "accept failed";
                return;
            };
            defer stream.close(ctx.io);
            var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer arena.deinit();
            const ar = arena.allocator();
            var rbuf: [4096]u8 = undefined;
            var r = stream.reader(ctx.io, &rbuf);
            var head: std.ArrayList(u8) = .empty;
            while (head.items.len < 16384) {
                const b = r.interface.takeByte() catch {
                    ctx.error_text = "read head failed";
                    return;
                };
                head.append(ar, b) catch return;
                if (head.items.len >= 4 and std.mem.eql(u8, head.items[head.items.len - 4 ..], "\r\n\r\n")) break;
            }
            var content_length: usize = 0;
            var sess_header: ?[]const u8 = null;
            var lines = std.mem.splitSequence(u8, head.items, "\r\n");
            _ = lines.next();
            while (lines.next()) |line| {
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                    content_length = std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \t"), 10) catch 0;
                } else if (std.ascii.startsWithIgnoreCase(line, "mcp-session-id:")) {
                    sess_header = std.mem.trim(u8, line["mcp-session-id:".len..], " \t");
                }
            }
            const body = ar.alloc(u8, content_length) catch return;
            var got: usize = 0;
            while (got < body.len) {
                const n = r.interface.readSliceShort(body[got..]) catch break;
                if (n == 0) break;
                got += n;
            }
            const msg = JS.parseMaybe(ar, body[0..got]) orelse JS.obj();
            const method = JS.string(msg, "method") orelse "";
            var status_text: []const u8 = "200 OK";
            var reply_body: []const u8 = "";
            var reply_session: ?[]const u8 = null;
            if (std.mem.eql(u8, method, "initialize")) {
                ctx.inits += 1;
                reply_session = if (ctx.inits == 1) "sess1" else "sess2";
                var result = JS.obj();
                JS.putStr(ar, &result, "protocolVersion", PROTOCOL) catch {};
                JS.put(ar, &result, "capabilities", JS.obj()) catch {};
                var resp = JS.obj();
                JS.putStr(ar, &resp, "jsonrpc", "2.0") catch {};
                JS.put(ar, &resp, "id", JS.get(msg, "id") orelse .null) catch {};
                JS.put(ar, &resp, "result", result) catch {};
                reply_body = JS.unicode(ar, resp) catch "{}";
            } else if (std.mem.eql(u8, method, "notifications/initialized")) {
                status_text = "202 Accepted";
                reply_body = "";
            } else if (std.mem.eql(u8, method, "tools/list")) {
                if (sess_header != null and std.mem.eql(u8, sess_header.?, "sess1")) {
                    status_text = "404 Not Found";
                    reply_body = "{\"error\":\"session expired\"}";
                } else {
                    var tool = JS.obj();
                    JS.putStr(ar, &tool, "name", "echo") catch {};
                    JS.putStr(ar, &tool, "description", "Echo") catch {};
                    var schema = JS.obj();
                    JS.putStr(ar, &schema, "type", "object") catch {};
                    JS.put(ar, &tool, "inputSchema", schema) catch {};
                    var tools = JS.arr(ar);
                    tools.array.append(tool) catch {};
                    var result = JS.obj();
                    JS.put(ar, &result, "tools", tools) catch {};
                    var resp = JS.obj();
                    JS.putStr(ar, &resp, "jsonrpc", "2.0") catch {};
                    JS.put(ar, &resp, "id", JS.get(msg, "id") orelse .null) catch {};
                    JS.put(ar, &resp, "result", result) catch {};
                    reply_body = JS.unicode(ar, resp) catch "{}";
                }
            } else {
                status_text = "404 Not Found";
                reply_body = "{}";
            }
            var out: std.ArrayList(u8) = .empty;
            out.appendSlice(ar, "HTTP/1.1 ") catch return;
            out.appendSlice(ar, status_text) catch return;
            out.appendSlice(ar, "\r\nContent-Type: application/json\r\n") catch return;
            if (reply_session) |sid| {
                out.appendSlice(ar, "Mcp-Session-Id: ") catch return;
                out.appendSlice(ar, sid) catch return;
                out.appendSlice(ar, "\r\n") catch return;
            }
            out.appendSlice(ar, std.fmt.allocPrint(ar, "Content-Length: {d}\r\nConnection: close\r\n\r\n", .{reply_body.len}) catch return) catch return;
            out.appendSlice(ar, reply_body) catch return;
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(ctx.io, &wbuf);
            w.interface.writeAll(out.items) catch {
                ctx.error_text = "write failed";
                return;
            };
            w.interface.flush() catch {};
            ctx.requests += 1;
        }
    }
};

test "MCP HTTP session expiry reconnects, re-handshakes, and retries the request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();
    var ctx = ReconnectHttpCtx{ .io = io, .srv = srv };
    var group: Io.Group = .init;
    try group.concurrent(io, ReconnectHttpCtx.run, .{&ctx});
    var spec = JS.obj();
    try JS.putStr(a, &spec, "url", try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/mcp", .{port}));
    var client = switch (Client.open(io, a, spec, 5.0)) {
        .ok => |c| c,
        .err => |m| {
            _ = m;
            return error.TestUnexpectedResult;
        },
    };
    defer client.close();
    const tools_res = client.tools();
    try group.await(io);
    try std.testing.expect(ctx.error_text == null);
    try std.testing.expectEqual(@as(usize, 2), ctx.inits);
    try std.testing.expectEqual(@as(usize, 6), ctx.requests);
    switch (tools_res) {
        .ok => |tools| {
            try std.testing.expectEqual(@as(usize, 1), tools.len);
            try std.testing.expectEqualStrings("echo", JS.string(tools[0], "name").?);
        },
        .err => return error.TestUnexpectedResult,
    }
}
