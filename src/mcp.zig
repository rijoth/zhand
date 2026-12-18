//! MCP servers configured under "mcp_servers" in $FREEHAND_HOME/config.json.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const env = @import("env.zig");
const fsutil = @import("fsutil.zig");

pub const PROTOCOL = "2025-06-18";
pub const TIMEOUT_S: f64 = 120.0;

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
    return "tokencode";
}

pub fn contextNote(io: Io, a: Allocator, cwd: []const u8) ?[]const u8 {
    _ = cwd;
    const home = env.freehandHome(a) catch return null;
    const path = std.fs.path.join(a, &.{ home, "config.json" }) catch return null;
    const cfg_j = fsutil.readJson(io, a, path) orelse return null;
    const found = servers(a, cfg_j) catch return null;
    if (found.len == 0) return null;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(a);
    for (found) |s| names.append(a, s.name) catch return null;
    const cmd = std.fmt.allocPrint(a, "{s} mcp", .{ownCommand(a)}) catch return null;
    return note(a, names.items, cmd) catch null;
}

// ---- MCP client ----------------------------------------------------------------------------------------------- //

const core = @import("core.zig");
const settings = @import("settings.zig");
const http = @import("providers/http.zig");
const sse = @import("providers/sse.zig");
const providers = @import("providers.zig");

pub const USAGE =
    \\usage: tokencode mcp [list]
    \\       tokencode mcp add NAME [--url URL] [--header NAME=VALUE]... [--env NAME=VALUE]... [--persistent] [-- COMMAND [ARGS...]]
    \\       tokencode mcp remove NAME
    \\       tokencode mcp tools NAME [TOOL] [--json] [--timeout SECONDS]
    \\       tokencode mcp call NAME TOOL ['{"key": "value"}' | -] [--timeout SECONDS]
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
        const err_path = std.fmt.allocPrint(a, "/tmp/tokencode-mcp-err-{s}", .{rnd}) catch return .{ .err = "out of memory" };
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
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return "";
        const tail = if (trimmed.len > 2000) trimmed[trimmed.len - 2000 ..] else trimmed;
        return std.fmt.allocPrint(self.a, "; it said:\n{s}", .{tail}) catch "";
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

    fn readLine(self: *Stdio, timeout_s: f64) union(enum) { line: []const u8, eof, timeout } {
        const deadline = core.now() + timeout_s;
        while (true) {
            if (std.mem.indexOfScalar(u8, self.pending.items, '\n')) |nl| {
                var line = self.pending.items[0..nl];
                if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
                const copy = self.a.dupe(u8, line) catch return .eof;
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

const HttpTransport = struct {
    io: Io,
    a: Allocator,
    url: []const u8,
    headers: []const HttpHeader,
    session: ?[]const u8 = null,
    version: ?[]const u8 = null,
    inbox: std.ArrayList(J) = .empty,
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
        var headers_buf: std.ArrayList(std.http.Header) = .empty;
        defer headers_buf.deinit(self.a);
        headers_buf.append(self.a, .{ .name = "Content-Type", .value = "application/json" }) catch {};
        headers_buf.append(self.a, .{ .name = "Accept", .value = "application/json, text/event-stream" }) catch {};
        headers_buf.append(self.a, .{ .name = "User-Agent", .value = "tokencode/0.1.1" }) catch {};
        for (self.headers) |h| headers_buf.append(self.a, .{ .name = h.name, .value = h.value }) catch {};
        if (self.session) |s| headers_buf.append(self.a, .{ .name = "Mcp-Session-Id", .value = s }) catch {};
        if (self.version) |v| headers_buf.append(self.a, .{ .name = "MCP-Protocol-Version", .value = v }) catch {};
        const body = JS.unicode(self.a, message) catch return "out of memory";
        const se = http.requestSimple(self.io, self.a, .POST, self.url, headers_buf.items, body) catch |e| {
            return std.fmt.allocPrint(self.a, "could not reach {s} ({s})", .{ self.url, @errorName(e) }) catch "request failed";
        };
        switch (se) {
            .cancelled => return "cancelled",
            .failed => |m| return std.fmt.allocPrint(self.a, "could not reach {s} ({s})", .{ self.url, m }) catch "request failed",
            .response => |sr| {
                if (sr.status >= 400) {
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
        const parsed = JS.parseMaybe(self.a, text) orelse return;
        if (parsed == .array) {
            for (parsed.array.items) |x| if (x == .object) self.inbox.append(self.a, x) catch {};
        } else if (parsed == .object) {
            self.inbox.append(self.a, parsed) catch {};
        }
    }

    fn receive(self: *HttpTransport, timeout_s: f64) JsonResult {
        _ = timeout_s;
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
        JS.putStr(self.a, &ci, "name", "tokencode") catch {};
        JS.putStr(self.a, &ci, "version", "0.1.1") catch {};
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
        if (self.send(message)) |m| return .{ .err = m };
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
                    if (t == .object and JS.truthy(JS.get(t, "name") orelse .null)) found.append(self.a, t) catch {};
                }
            };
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
    var view = std.unicode.Utf8View.initUnchecked(name);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (count >= 20) break;
        if (cp < 128 and (std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_' or cp == '.' or cp == '-')) {
            try short.append(a, @intCast(cp));
        } else {
            try short.append(a, '_');
        }
        count += 1;
    }
    const path = try std.fmt.allocPrint(a, "{s}/{s}-{s}.sock", .{ root, short.items, short_sig });
    if (path.len > SOCKET_PATH_LIMIT) {
        const uid = std.c.getuid();
        return std.fmt.allocPrint(a, "/tmp/tokencode-mcp-{d}-{s}.sock", .{ uid, short_sig });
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

const PersistentSession = struct {
    io: Io,
    a: Allocator,
    socket: []const u8,
    timeout_s: f64,

    fn open(io: Io, a: Allocator, name: []const u8, spec: J, timeout_s: f64) union(enum) { ok: PersistentSession, err: []const u8 } {
        const socket = socketPath(io, a, name, spec) catch return .{ .err = "out of memory" };
        const ps = PersistentSession{ .io = io, .a = a, .socket = socket, .timeout_s = timeout_s };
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

    fn tools(self: PersistentSession) ToolsResult {
        var payload = JS.obj();
        JS.putStr(self.a, &payload, "op", "tools") catch {};
        const reply = switch (sockCall(self.io, self.a, self.socket, payload, self.timeout_s)) {
            .ok => |v| v,
            .err => |m| return .{ .err = m },
        };
        if (JS.get(reply, "tools")) |ts| if (ts == .array) return .{ .ok = ts.array.items };
        return .{ .ok = &.{} };
    }

    fn call(self: PersistentSession, tool: []const u8, arguments: J) JsonResult {
        var payload = JS.obj();
        JS.putStr(self.a, &payload, "op", "call") catch {};
        JS.putStr(self.a, &payload, "tool", tool) catch {};
        JS.put(self.a, &payload, "arguments", arguments) catch {};
        const reply = switch (sockCall(self.io, self.a, self.socket, payload, self.timeout_s)) {
            .ok => |v| v,
            .err => |m| return .{ .err = m },
        };
        const result = JS.get(reply, "result") orelse JS.obj();
        return .{ .ok = if (result == .object) result else JS.obj() };
    }
};

const Session = union(enum) {
    fresh: Client,
    persistent: PersistentSession,

    fn tools(self: *Session) ToolsResult {
        return switch (self.*) {
            .fresh => |*c| c.tools(),
            .persistent => |p| p.tools(),
        };
    }

    fn call(self: *Session, tool: []const u8, arguments: J) JsonResult {
        return switch (self.*) {
            .fresh => |*c| c.call(tool, arguments),
            .persistent => |p| p.call(tool, arguments),
        };
    }

    fn close(self: *Session) void {
        switch (self.*) {
            .fresh => |*c| c.close(),
            else => {},
        }
    }
};

fn openSession(io: Io, a: Allocator, name: []const u8, spec: J, timeout_s: f64) union(enum) { ok: Session, err: []const u8 } {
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

fn serveDaemon(io: Io, a: Allocator, name: []const u8, spec: J, idle_s: f64) i32 {
    const socket = socketPath(io, a, name, spec) catch return 1;
    fsutil.removeFile(io, socket);
    const ua = Io.net.UnixAddress.init(socket) catch return 1;
    var listener = ua.listen(io, .{}) catch return 1;
    defer listener.deinit(io);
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
            switch (client_mut.tools()) {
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
            switch (client_mut.call(JS.string(request, "tool") orelse "", arguments)) {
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

// ---- results and the note ---------------------------------------------------------------------------------- //

fn base64Decode(a: Allocator, text: []const u8) []u8 {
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
            out.append(a, @truncate(bits >> @intCast(count))) catch break;
            bits &= (@as(u32, 1) << @intCast(count)) - 1;
        }
    }
    return out.toOwnedSlice(a) catch &.{};
}

fn freshTempDir(io: Io, a: Allocator) []const u8 {
    const rnd = core.randomHex(io, a, 6) catch "000000";
    const dir = std.fmt.allocPrint(a, "/tmp/tokencode-mcp-{s}", .{rnd}) catch "/tmp";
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
pub fn resultText(io: Io, a: Allocator, result: J, save_dir: ?[]const u8) []const u8 {
    var out_parts: std.ArrayList([]const u8) = .empty;
    defer out_parts.deinit(a);
    if (JS.get(result, "content")) |content| if (content == .array) {
        for (content.array.items) |part| {
            if (part != .object) continue;
            const kind = JS.string(part, "type") orelse "";
            if (std.mem.eql(u8, kind, "text")) {
                const has_text = JS.get(part, "text") != null;
                const t = if (has_text) (JS.pyStr(a, JS.get(part, "text").?) catch "") else "";
                out_parts.append(a, t) catch {};
            } else if ((std.mem.eql(u8, kind, "image") or std.mem.eql(u8, kind, "audio")) and JS.truthy(JS.get(part, "data") orelse .null)) {
                const mime = if (JS.truthy(JS.get(part, "mimeType") orelse .null))
                    (JS.pyStr(a, JS.get(part, "mimeType").?) catch "application/octet-stream")
                else
                    "application/octet-stream";
                const folder = save_dir orelse freshTempDir(io, a);
                const ext = safeExtension(a, mime);
                const path = std.fmt.allocPrint(a, "{s}/{s}-{d}.{s}", .{ folder, kind, out_parts.items.len + 1, ext }) catch continue;
                const bytes = base64Decode(a, JS.pyStr(a, JS.get(part, "data").?) catch "");
                if (fsutil.writeFile(io, a, path, bytes, null)) |_| {
                    out_parts.append(a, std.fmt.allocPrint(a, "[{s} ({s}) saved to {s}]", .{ kind, mime, path }) catch "") catch {};
                } else |e| {
                    out_parts.append(a, std.fmt.allocPrint(a, "[{s} ({s}) could not be saved: {s}]", .{ kind, mime, @errorName(e) }) catch "") catch {};
                }
            } else if (std.mem.eql(u8, kind, "resource") and JS.get(part, "resource") != null and JS.get(part, "resource").? == .object) {
                const res = JS.get(part, "resource").?;
                if (JS.get(res, "text") == null or JS.get(res, "text").? == .null) {
                    out_parts.append(a, std.fmt.allocPrint(a, "[resource {s}]", .{JS.pyStr(a, JS.get(res, "uri") orelse JS.str("")) catch ""}) catch "") catch {};
                } else {
                    out_parts.append(a, JS.pyStr(a, JS.get(res, "text").?) catch "") catch {};
                }
            } else if (std.mem.eql(u8, kind, "resource_link")) {
                out_parts.append(a, std.fmt.allocPrint(a, "[resource {s}]", .{JS.pyStr(a, JS.get(part, "uri") orelse JS.str("")) catch ""}) catch "") catch {};
            } else {
                out_parts.append(a, JS.unicode(a, part) catch "") catch {};
            }
        }
    };
    if (out_parts.items.len == 0) {
        if (JS.get(result, "structuredContent")) |sc| if (sc != .null) {
            out_parts.append(a, JS.indented(a, sc) catch "") catch {};
        };
    }
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(a);
    for (out_parts.items, 0..) |p, i| {
        if (i > 0) joined.append(a, '\n') catch {};
        joined.appendSlice(a, p) catch {};
    }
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
    const actions = [_][]const u8{ "list", "add", "remove", "tools", "call", "_daemon" };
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

    if (std.mem.eql(u8, action, "list")) {
        for (known) |srv| {
            const desc = describe(a, srv.spec) catch "";
            const tag: []const u8 = if (isPersistentStdio(srv.spec)) " (persistent)" else "";
            writeStdoutLn(io, std.fmt.allocPrint(a, "{s}  {s}{s}", .{ srv.name, desc, tag }) catch "");
        }
        if (known.len == 0) writeStdoutLn(io, "No MCP servers. Add one with `tokencode mcp add NAME -- COMMAND [ARGS...]` or `tokencode mcp add NAME --url URL`.");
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
        writeStdoutLn(io, std.fmt.allocPrint(a, "Added {s}: {s}\nNew sessions are told about it; `tokencode mcp tools {s}` checks that it answers.", .{ name, describe(a, spec) catch "", name }) catch "");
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
            writeStderrLn(io, std.fmt.allocPrint(a, "No MCP server is called '{s}'; none is set up (`tokencode mcp add`).", .{name}) catch "");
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
        var session = switch (openSession(io, a, name, spec, timeout_s)) {
            .ok => |s| s,
            .err => |m| {
                writeStderrLn(io, std.fmt.allocPrint(a, "{s}: {s}", .{ name, m }) catch "");
                return 1;
            },
        };
        defer session.close();
        switch (session.call(tool, arguments)) {
            .ok => |result| {
                writeStdoutLn(io, resultText(io, a, result, null));
                return if (JS.truthy(JS.get(result, "isError") orelse .null)) 1 else 0;
            },
            .err => |m| {
                writeStderrLn(io, std.fmt.allocPrint(a, "{s}: {s}", .{ name, m }) catch "");
                return 1;
            },
        }
    }
    // tools
    var session = switch (openSession(io, a, name, spec, timeout_s)) {
        .ok => |s| s,
        .err => |m| {
            writeStderrLn(io, std.fmt.allocPrint(a, "{s}: {s}", .{ name, m }) catch "");
            return 1;
        },
    };
    defer session.close();
    const tool_list = switch (session.tools()) {
        .ok => |ts| ts,
        .err => |m| {
            writeStderrLn(io, std.fmt.allocPrint(a, "{s}: {s}", .{ name, m }) catch "");
            return 1;
        },
    };
    if (parsed.json) {
        var arr = JS.arr(a);
        for (tool_list) |t| arr.array.append(t) catch {};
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
        const description = if (JS.truthy(JS.get(f, "description") orelse .null)) (JS.pyStr(a, JS.get(f, "description").?) catch "") else "";
        const schema: J = blk: {
            if (JS.truthy(JS.get(f, "inputSchema") orelse .null)) break :blk JS.get(f, "inputSchema").?;
            break :blk JS.obj();
        };
        const desc_trim = std.mem.trim(u8, description, " \t\r\n");
        writeStdoutLn(io, std.fmt.allocPrint(a, "{s}\n{s}\n\nInput schema:\n{s}", .{ JS.pyStr(a, JS.get(f, "name") orelse JS.str("")) catch "", desc_trim, JS.indented(a, schema) catch "{}" }) catch "");
    } else {
        for (tool_list) |t| {
            const description = if (JS.truthy(JS.get(t, "description") orelse .null)) (JS.pyStr(a, JS.get(t, "description").?) catch "") else "";
            var first: []const u8 = "";
            var lit = std.mem.splitScalar(u8, std.mem.trim(u8, description, " \t\r\n"), '\n');
            if (lit.next()) |line_v| first = @import("compaction.zig").utf8Take(line_v, 160);
            writeStdoutLn(io, std.fmt.allocPrint(a, "{s}  {s}", .{ JS.pyStr(a, JS.get(t, "name") orelse JS.str("")) catch "", first }) catch "");
        }
        if (tool_list.len == 0) writeStdoutLn(io, std.fmt.allocPrint(a, "{s} offers no tools.", .{name}) catch "");
    }
    return 0;
}

fn js_obj_clone(a: Allocator, v: J) ?J {
    if (v != .object) return null;
    return JS.clone(a, v) catch null;
}
