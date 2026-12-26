const std = @import("std");
const Io = std.Io;
const JS = @import("zhand").json;
const J = JS.J;
const exe_path = @import("build_options").exe_path;

const FakeServer = struct {
    io: Io,
    a: std.mem.Allocator,
    responses: []const []const u8,
    requests: std.ArrayList([]u8),
    srv: Io.net.Server,

    fn run(ctx: *FakeServer) void {
        for (ctx.responses) |sse| {
            const stream = ctx.srv.accept(ctx.io) catch return;
            defer stream.close(ctx.io);
            var rbuf: [4096]u8 = undefined;
            var r = stream.reader(ctx.io, &rbuf);
            var head: [8192]u8 = undefined;
            var n: usize = 0;
            while (n < head.len) {
                const b = r.interface.takeByte() catch break;
                head[n] = b;
                n += 1;
                if (n >= 4 and std.mem.eql(u8, head[n - 4 .. n], "\r\n\r\n")) break;
            }
            var content_length: usize = 0;
            var lines = std.mem.splitSequence(u8, head[0..n], "\r\n");
            while (lines.next()) |line| {
                if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                    content_length = std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \t"), 10) catch 0;
                }
            }
            var body: std.ArrayList(u8) = .empty;
            var tmp: [4096]u8 = undefined;
            var left = content_length;
            while (left > 0) {
                const want = @min(left, tmp.len);
                const got = r.interface.readSliceShort(tmp[0..want]) catch break;
                if (got == 0) break;
                body.appendSlice(ctx.a, tmp[0..got]) catch break;
                left -= got;
            }
            ctx.requests.append(ctx.a, body.toOwnedSlice(ctx.a) catch &.{}) catch {};
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(ctx.io, &wbuf);
            w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{sse.len}) catch continue;
            w.interface.writeAll(sse) catch continue;
            w.interface.flush() catch {};
        }
    }
};

const FakeChatServer = struct {
    io: Io,
    a: std.mem.Allocator,
    replies: []const []const u8,
    requests: std.ArrayList([]u8),
    srv: Io.net.Server,
    content_type: []const u8 = "text/event-stream",
    content_encoding: []const u8 = "",

    fn run(ctx: *FakeChatServer) void {
        for (ctx.replies) |body| {
            const stream = ctx.srv.accept(ctx.io) catch return;
            defer stream.close(ctx.io);
            var rbuf: [4096]u8 = undefined;
            var r = stream.reader(ctx.io, &rbuf);
            var head: [8192]u8 = undefined;
            var n: usize = 0;
            while (n < head.len) {
                const b = r.interface.takeByte() catch break;
                head[n] = b;
                n += 1;
                if (n >= 4 and std.mem.eql(u8, head[n - 4 .. n], "\r\n\r\n")) break;
            }
            var content_length: usize = 0;
            var lines = std.mem.splitSequence(u8, head[0..n], "\r\n");
            while (lines.next()) |line| {
                if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                    content_length = std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \t"), 10) catch 0;
                }
            }
            var raw: std.ArrayList(u8) = .empty;
            defer raw.deinit(ctx.a);
            raw.appendSlice(ctx.a, head[0..n]) catch {};
            var tmp: [4096]u8 = undefined;
            var left = content_length;
            while (left > 0) {
                const want = @min(left, tmp.len);
                const got = r.interface.readSliceShort(tmp[0..want]) catch break;
                if (got == 0) break;
                raw.appendSlice(ctx.a, tmp[0..got]) catch break;
                left -= got;
            }
            ctx.requests.append(ctx.a, raw.toOwnedSlice(ctx.a) catch &.{}) catch {};
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(ctx.io, &wbuf);
            w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n", .{ ctx.content_type, body.len }) catch continue;
            if (ctx.content_encoding.len != 0) w.interface.print("Content-Encoding: {s}\r\n", .{ctx.content_encoding}) catch continue;
            w.interface.writeAll("\r\n") catch continue;
            w.interface.writeAll(body) catch continue;
            w.interface.flush() catch {};
        }
    }
};

const SlowSseServer = struct {
    io: Io,
    a: std.mem.Allocator,
    chunks: []const []const u8,
    delay_ms: u64,
    requests: std.ArrayList([]u8),
    srv: Io.net.Server,

    fn run(ctx: *SlowSseServer) void {
        const stream = ctx.srv.accept(ctx.io) catch return;
        defer stream.close(ctx.io);
        var rbuf: [4096]u8 = undefined;
        var r = stream.reader(ctx.io, &rbuf);
        var head: [8192]u8 = undefined;
        var n: usize = 0;
        while (n < head.len) {
            const b = r.interface.takeByte() catch break;
            head[n] = b;
            n += 1;
            if (n >= 4 and std.mem.eql(u8, head[n - 4 .. n], "\r\n\r\n")) break;
        }
        var content_length: usize = 0;
        var lines = std.mem.splitSequence(u8, head[0..n], "\r\n");
        while (lines.next()) |line| {
            if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                content_length = std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \t"), 10) catch 0;
            }
        }
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(ctx.a);
        var tmp: [4096]u8 = undefined;
        var left = content_length;
        while (left > 0) {
            const want = @min(left, tmp.len);
            const got = r.interface.readSliceShort(tmp[0..want]) catch break;
            if (got == 0) break;
            body.appendSlice(ctx.a, tmp[0..got]) catch break;
            left -= got;
        }
        ctx.requests.append(ctx.a, body.toOwnedSlice(ctx.a) catch &.{}) catch {};
        var total: usize = 0;
        for (ctx.chunks) |chunk| total += chunk.len;
        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(ctx.io, &wbuf);
        w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{total}) catch return;
        for (ctx.chunks, 0..) |chunk, i| {
            w.interface.writeAll(chunk) catch return;
            w.interface.flush() catch {};
            if (i + 1 < ctx.chunks.len) ctx.io.sleep(.fromMilliseconds(@intCast(ctx.delay_ms)), .awake) catch {};
        }
    }
};

const PacedReply = struct { chunks: []const []const u8 };

/// A multi-request fake Responses server whose first reply holds after its first chunk until
/// the test releases it, so PTY tests can type into the live composer deterministically.
const PacedServer = struct {
    io: Io,
    a: std.mem.Allocator,
    replies: []const PacedReply,
    release: ?*std.atomic.Value(bool) = null,
    requests: std.ArrayList([]u8),
    srv: Io.net.Server,

    fn run(ctx: *PacedServer) void {
        for (ctx.replies) |reply| {
            const stream = ctx.srv.accept(ctx.io) catch return;
            defer stream.close(ctx.io);
            var rbuf: [4096]u8 = undefined;
            var r = stream.reader(ctx.io, &rbuf);
            var head: [8192]u8 = undefined;
            var n: usize = 0;
            while (n < head.len) {
                const b = r.interface.takeByte() catch break;
                head[n] = b;
                n += 1;
                if (n >= 4 and std.mem.eql(u8, head[n - 4 .. n], "\r\n\r\n")) break;
            }
            var content_length: usize = 0;
            var lines = std.mem.splitSequence(u8, head[0..n], "\r\n");
            while (lines.next()) |line| {
                if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                    content_length = std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \t"), 10) catch 0;
                }
            }
            var body: std.ArrayList(u8) = .empty;
            var tmp: [4096]u8 = undefined;
            var left = content_length;
            while (left > 0) {
                const want = @min(left, tmp.len);
                const got = r.interface.readSliceShort(tmp[0..want]) catch break;
                if (got == 0) break;
                body.appendSlice(ctx.a, tmp[0..got]) catch break;
                left -= got;
            }
            ctx.requests.append(ctx.a, body.toOwnedSlice(ctx.a) catch &.{}) catch {};
            var total: usize = 0;
            for (reply.chunks) |chunk| total += chunk.len;
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(ctx.io, &wbuf);
            w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{total}) catch continue;
            for (reply.chunks, 0..) |chunk, i| {
                w.interface.writeAll(chunk) catch return;
                w.interface.flush() catch {};
                if (i + 1 < reply.chunks.len) {
                    if (ctx.release) |rel| {
                        var waited: usize = 0;
                        while (!rel.load(.acquire) and waited < 2000) : (waited += 1) {
                            ctx.io.sleep(.fromMilliseconds(5), .awake) catch {};
                        }
                    }
                }
            }
        }
    }
};

fn sseDeltaEvent(a: std.mem.Allocator, text: []const u8) ![]u8 {
    var delta = JS.obj();
    try JS.putStr(a, &delta, "type", "response.output_text.delta");
    try JS.putStr(a, &delta, "delta", text);
    return std.fmt.allocPrint(a, "data: {s}\n\n", .{JS.compact(a, delta) catch ""});
}

fn sseFinishEventsWithUsage(a: std.mem.Allocator, full_text: []const u8, input_tokens: i64, cached_tokens: i64, output_tokens: i64) ![]u8 {
    var part = JS.obj();
    try JS.putStr(a, &part, "type", "output_text");
    try JS.putStr(a, &part, "text", full_text);
    var content = JS.arr(a);
    try content.array.append(part);
    var msg = JS.obj();
    try JS.putStr(a, &msg, "type", "message");
    try JS.putStr(a, &msg, "id", "m1");
    try JS.putStr(a, &msg, "role", "assistant");
    try JS.put(a, &msg, "content", content);
    var item_done = JS.obj();
    try JS.putStr(a, &item_done, "type", "response.output_item.done");
    try JS.putInt(a, &item_done, "output_index", 0);
    try JS.put(a, &item_done, "item", msg);
    var done = JS.obj();
    try JS.putStr(a, &done, "type", "response.completed");
    var response = JS.obj();
    try JS.putStr(a, &response, "status", "completed");
    try JS.putStr(a, &response, "model", "fake-model");
    var usage = JS.obj();
    try JS.putInt(a, &usage, "input_tokens", input_tokens);
    var det = JS.obj();
    try JS.putInt(a, &det, "cached_tokens", cached_tokens);
    try JS.put(a, &usage, "input_tokens_details", det);
    try JS.putInt(a, &usage, "output_tokens", output_tokens);
    var odet = JS.obj();
    try JS.putInt(a, &odet, "reasoning_tokens", 0);
    try JS.put(a, &usage, "output_tokens_details", odet);
    try JS.put(a, &response, "usage", usage);
    try JS.put(a, &response, "output", JS.arr(a));
    try JS.put(a, &done, "response", response);
    return std.fmt.allocPrint(a, "data: {s}\n\ndata: {s}\n\n", .{ JS.compact(a, item_done) catch "{}", JS.compact(a, done) catch "{}" });
}

fn sseFinishEvents(a: std.mem.Allocator, full_text: []const u8) ![]u8 {
    return sseFinishEventsWithUsage(a, full_text, 7, 2, 3);
}

fn replySse(a: std.mem.Allocator, text: []const u8) ![]u8 {
    var delta = JS.obj();
    try JS.putStr(a, &delta, "type", "response.output_text.delta");
    try JS.putStr(a, &delta, "delta", text);
    var part = JS.obj();
    try JS.putStr(a, &part, "type", "output_text");
    try JS.putStr(a, &part, "text", text);
    var content = JS.arr(a);
    try content.array.append(part);
    var msg = JS.obj();
    try JS.putStr(a, &msg, "type", "message");
    try JS.putStr(a, &msg, "id", "m1");
    try JS.putStr(a, &msg, "role", "assistant");
    try JS.put(a, &msg, "content", content);
    var item_done = JS.obj();
    try JS.putStr(a, &item_done, "type", "response.output_item.done");
    try JS.putInt(a, &item_done, "output_index", 0);
    try JS.put(a, &item_done, "item", msg);
    var done = JS.obj();
    try JS.putStr(a, &done, "type", "response.completed");
    var response = JS.obj();
    try JS.putStr(a, &response, "status", "completed");
    try JS.putStr(a, &response, "model", "fake-model");
    var usage = JS.obj();
    try JS.putInt(a, &usage, "input_tokens", 7);
    var det = JS.obj();
    try JS.putInt(a, &det, "cached_tokens", 2);
    try JS.put(a, &usage, "input_tokens_details", det);
    try JS.putInt(a, &usage, "output_tokens", 3);
    var odet = JS.obj();
    try JS.putInt(a, &odet, "reasoning_tokens", 0);
    try JS.put(a, &usage, "output_tokens_details", odet);
    try JS.put(a, &response, "usage", usage);
    try JS.put(a, &response, "output", JS.arr(a));
    try JS.put(a, &done, "response", response);
    return std.fmt.allocPrint(a, "data: {s}\n\ndata: {s}\n\ndata: {s}\n\n", .{ JS.compact(a, delta) catch "", JS.compact(a, item_done) catch "", JS.compact(a, done) catch "" });
}

fn reasoningReplySse(a: std.mem.Allocator, reasoning: []const u8, text: []const u8) ![]u8 {
    var added = JS.obj();
    try JS.putStr(a, &added, "type", "response.reasoning_summary_part.added");
    var delta = JS.obj();
    try JS.putStr(a, &delta, "type", "response.reasoning_summary_text.delta");
    try JS.putStr(a, &delta, "delta", reasoning);
    var part_done = JS.obj();
    try JS.putStr(a, &part_done, "type", "response.reasoning_summary_part.done");
    const tail = try replySse(a, text);
    return std.fmt.allocPrint(a, "data: {s}\n\ndata: {s}\n\ndata: {s}\n\n{s}", .{
        JS.compact(a, added) catch "",
        JS.compact(a, delta) catch "",
        JS.compact(a, part_done) catch "",
        tail,
    });
}

fn callSse(a: std.mem.Allocator, name: []const u8, args_json: []const u8, call_id: []const u8) ![]u8 {
    var item = JS.obj();
    try JS.putStr(a, &item, "type", "function_call");
    try JS.putStr(a, &item, "id", "fc1");
    try JS.putStr(a, &item, "call_id", call_id);
    try JS.putStr(a, &item, "name", name);
    try JS.putStr(a, &item, "arguments", args_json);
    var ev = JS.obj();
    try JS.putStr(a, &ev, "type", "response.output_item.done");
    try JS.putInt(a, &ev, "output_index", 0);
    try JS.put(a, &ev, "item", item);
    var done = JS.obj();
    try JS.putStr(a, &done, "type", "response.completed");
    var resp = JS.obj();
    try JS.putStr(a, &resp, "status", "completed");
    try JS.putStr(a, &resp, "model", "fake-model");
    var usage = JS.obj();
    try JS.putInt(a, &usage, "input_tokens", 12);
    var det = JS.obj();
    try JS.putInt(a, &det, "cached_tokens", 0);
    try JS.put(a, &usage, "input_tokens_details", det);
    try JS.putInt(a, &usage, "output_tokens", 5);
    var odet = JS.obj();
    try JS.putInt(a, &odet, "reasoning_tokens", 0);
    try JS.put(a, &usage, "output_tokens_details", odet);
    try JS.put(a, &resp, "usage", usage);
    try JS.put(a, &resp, "output", JS.arr(a));
    try JS.put(a, &done, "response", resp);
    return std.fmt.allocPrint(a, "data: {s}\n\ndata: {s}\n\n", .{ JS.compact(a, ev) catch "{}", JS.compact(a, done) catch "{}" });
}

const c = std.c;
const winsize_c = extern struct { ws_row: u16, ws_col: u16, ws_xpixel: u16, ws_ypixel: u16 };
const TIOCSWINSZ: c_int = 0x5414;
const TIOCSCTTY: c_int = 0x540E;
extern "c" fn openpty(amaster: *c_int, aslave: *c_int, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const winsize_c) c_int;

fn ptySend(fd: c_int, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n <= 0) break;
        off += @intCast(n);
    }
}

fn ptyExpect(fd: c_int, buf: *std.ArrayList(u8), a: std.mem.Allocator, needle: []const u8, from: usize, timeout_ms: i32) !void {
    var waited: i32 = 0;
    while (waited <= timeout_ms) {
        if (std.mem.indexOf(u8, buf.items[from..], needle) != null) return;
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = @intCast(std.posix.POLL.IN), .revents = 0 }};
        const ready = std.posix.poll(&fds, 20) catch 0;
        if (ready > 0) {
            if ((fds[0].revents & std.posix.POLL.IN) != 0) {
                var tmp: [4096]u8 = undefined;
                const n = c.read(fd, tmp[0..].ptr, tmp.len);
                if (n > 0) try buf.appendSlice(a, tmp[0..@intCast(n)]);
            } else if ((fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) break;
        }
        waited += 20;
    }
    if (std.mem.indexOf(u8, buf.items[from..], needle) != null) return;
    const tail_from = if (buf.items.len > 1200) buf.items.len - 1200 else 0;
    std.debug.print("PTY output did not contain {s}; tail:\n{s}\n", .{ needle, buf.items[tail_from..] });
    return error.TestUnexpectedResult;
}

/// The last complete frame written by the TUI in buffer[from..].
fn lastFrame(a: std.mem.Allocator, bytes: []const u8, from: usize) ![]const u8 {
    const region = bytes[from..];
    var best: ?usize = null;
    if (std.mem.lastIndexOf(u8, region, "\r\x1b[?25l\x1b[J")) |i| best = i;
    if (std.mem.lastIndexOf(u8, region, "\x1b[?2026h")) |i| {
        if (best == null or i > best.?) best = i;
    }
    if (best) |i| return a.dupe(u8, region[i..]);
    return a.dupe(u8, region);
}

fn ptyWaitExit(pid: c.pid_t, fd: c_int, buf: *std.ArrayList(u8), a: std.mem.Allocator, timeout_ms: i32) !u8 {
    var waited: i32 = 0;
    while (waited <= timeout_ms) {
        var status: c_int = 0;
        const r = c.waitpid(pid, &status, std.posix.W.NOHANG);
        if (r == pid) {
            const s: u32 = @bitCast(status);
            if (std.posix.W.IFEXITED(s)) return std.posix.W.EXITSTATUS(s);
            return 1;
        }
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = @intCast(std.posix.POLL.IN), .revents = 0 }};
        const ready = std.posix.poll(&fds, 20) catch 0;
        if (ready > 0 and (fds[0].revents & std.posix.POLL.IN) != 0) {
            var tmp: [4096]u8 = undefined;
            const n = c.read(fd, tmp[0..].ptr, tmp.len);
            if (n > 0) try buf.appendSlice(a, tmp[0..@intCast(n)]);
        }
        waited += 20;
    }
    return error.TestUnexpectedResult;
}

const PtyProc = struct {
    master: c_int,
    pid: c.pid_t,
    reaped: bool = false,

    fn cleanup(self: *PtyProc) void {
        if (self.master >= 0) {
            _ = c.close(self.master);
            self.master = -1;
        }
        if (!self.reaped) {
            std.posix.kill(self.pid, .KILL) catch {};
            var st: c_int = 0;
            _ = c.waitpid(self.pid, &st, 0);
            self.reaped = true;
        }
    }
};

/// Spawns the zhand binary on a fresh PTY with a 100-column terminal.
fn spawnPtyTui(a: std.mem.Allocator, home: []const u8, work: []const u8, extra_args: []const []const u8) !PtyProc {
    return spawnPtyTuiEnv(a, home, work, extra_args, &.{});
}

/// Spawns with trust pre-seeded so legacy interaction tests bypass the first-run prompt.
fn spawnPtyTuiEnv(a: std.mem.Allocator, home: []const u8, work: []const u8, extra_args: []const []const u8, extra_env: []const [2][]const u8) !PtyProc {
    const tk = @import("zhand");
    const old = tk.env.test_home_override;
    tk.env.test_home_override = home;
    defer tk.env.test_home_override = old;
    try tk.settings.setTrust(std.testing.io, a, work, true);
    return spawnPtyTuiRawEnv(a, home, work, extra_args, extra_env);
}

/// Spawns without pre-seeding trust (for first-run prompt tests).
fn spawnPtyTuiUnseeded(a: std.mem.Allocator, home: []const u8, work: []const u8, extra_args: []const []const u8) !PtyProc {
    return spawnPtyTuiRawEnv(a, home, work, extra_args, &.{});
}

fn spawnPtyTuiRawEnv(a: std.mem.Allocator, home: []const u8, work: []const u8, extra_args: []const []const u8, extra_env: []const [2][]const u8) !PtyProc {
    var master: c_int = 0;
    var slave: c_int = 0;
    if (openpty(&master, &slave, null, null, null) != 0) return error.SkipZigTest;
    var ws = winsize_c{ .ws_row = 24, .ws_col = 100, .ws_xpixel = 0, .ws_ypixel = 0 };
    _ = c.ioctl(slave, TIOCSWINSZ, &ws);

    const exe_z = try a.dupeZ(u8, exe_path);
    const cwd_z = try a.dupeZ(u8, work);
    var argv_list: std.ArrayList(?[*:0]const u8) = .empty;
    try argv_list.append(a, exe_z.ptr);
    for (extra_args) |arg| try argv_list.append(a, (try a.dupeZ(u8, arg)).ptr);
    try argv_list.append(a, null);
    var env_map = try std.process.Environ.createMap(std.testing.environ, a);
    try env_map.put("HOME", home);
    try env_map.put("FREEHAND_HOME", home);
    try env_map.put("TERM", "xterm-256color");
    for (extra_env) |kv| try env_map.put(kv[0], kv[1]);
    var envp_list: std.ArrayList(?[*:0]const u8) = .empty;
    for (env_map.keys(), env_map.values()) |k, v| {
        const line = try a.dupeZ(u8, try std.fmt.allocPrint(a, "{s}={s}", .{ k, v }));
        try envp_list.append(a, line.ptr);
    }
    try envp_list.append(a, null);
    const envp: [*:null]const ?[*:0]const u8 = @ptrCast(envp_list.items.ptr);

    const pid = c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        _ = c.close(master);
        _ = c.setsid();
        _ = c.dup2(slave, 0);
        _ = c.dup2(slave, 1);
        _ = c.dup2(slave, 2);
        if (slave > 2) _ = c.close(slave);
        _ = c.ioctl(0, TIOCSCTTY, @as(c_int, 0));
        _ = c.chdir(cwd_z.ptr);
        _ = c.execve(exe_z.ptr, @ptrCast(argv_list.items.ptr), envp);
        c._exit(127);
    }
    _ = c.close(slave);
    return .{ .master = master, .pid = pid };
}

fn listSessionNames(a: std.mem.Allocator, io: Io, home: []const u8, out: *std.ArrayList([]const u8)) !void {
    out.clearRetainingCapacity();
    const base = try std.fs.path.join(a, &.{ home, "sessions" });
    var dir = Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        try out.append(a, try a.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
}

fn findSessionForCwd(a: std.mem.Allocator, io: Io, home: []const u8, cwd: []const u8) !?[]const u8 {
    const tk = @import("zhand");
    const base = try std.fs.path.join(a, &.{ home, "sessions" });
    var dir = Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const path = try std.fs.path.join(a, &.{ base, entry.name });
        const data = tk.fsutil.readJson(io, a, try std.fs.path.join(a, &.{ path, "session.json" })) orelse continue;
        if (std.mem.eql(u8, JS.string(data, "cwd") orelse "", cwd)) return path;
    }
    return null;
}

fn makeSession(io: Io, a: std.mem.Allocator, work: []const u8, title: []const u8, asked: i64, turns: i64) ![]const u8 {
    const tk = @import("zhand");
    const created = try tk.session.create(io, a, work, true, JS.obj(), true);
    const dir = switch (created) {
        .ok => |p| p,
        .err => return error.TestUnexpectedResult,
    };
    try tk.session.setTitle(io, a, dir, title);
    tk.fsutil.makePath(io, try std.fs.path.join(a, &.{ dir, ".state" }));
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ dir, ".state", "meta.json" }), try std.fmt.allocPrint(a, "{{\"turn\": {d}}}\n", .{turns}), null);
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ dir, "messages.json" }), try std.fmt.allocPrint(a, "[{{\"time\": {d}}}]\n", .{asked}), null);
    return dir;
}

fn writeJournal(io: Io, a: std.mem.Allocator, dir: []const u8, journal: []const u8) !void {
    const tk = @import("zhand");
    const log_dir = try std.fs.path.join(a, &.{ dir, "log" });
    tk.fsutil.makePath(io, log_dir);
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ dir, "log", "journal.jsonl" }), journal, null);
}

const RunOut = struct { rc: u8, stdout: []const u8, stderr: []const u8 };

fn runCli(a: std.mem.Allocator, io: Io, home: []const u8, work: []const u8, args: []const []const u8) !RunOut {
    return runCliEnv(a, io, home, work, args, &[_][2][]const u8{});
}

fn runCliEnv(a: std.mem.Allocator, io: Io, home: []const u8, work: []const u8, args: []const []const u8, extra_env: []const [2][]const u8) !RunOut {
    var env_map = try std.process.Environ.createMap(std.testing.environ, a);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    try env_map.put("FREEHAND_HOME", home);
    for (extra_env) |kv| try env_map.put(kv[0], kv[1]);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.append(a, exe_path);
    try argv.appendSlice(a, args);
    const res = try std.process.run(a, io, .{
        .argv = argv.items,
        .cwd = .{ .path = work },
        .environ_map = &env_map,
        .stdout_limit = .limited(4_000_000),
        .stderr_limit = .limited(1_000_000),
    });
    const code: u8 = if (res.term == .exited) res.term.exited else 1;
    return .{ .rc = code, .stdout = res.stdout, .stderr = res.stderr };
}

test "headless text mode prints only the reply on stdout and activity on stderr" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-home-{s}", .{@import("zhand").core.randomHex(io, a, 6) catch "000000"});
    defer @import("zhand").fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-work-{s}", .{@import("zhand").core.randomHex(io, a, 6) catch "000000"});
    defer @import("zhand").fsutil.removeTree(io, work);
    @import("zhand").fsutil.makePath(io, home);
    @import("zhand").fsutil.makePath(io, work);
    const sse = try replySse(a, "hello there");
    const responses = [_][]const u8{sse};
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var ctx = FakeServer{ .io = io, .a = std.testing.allocator, .responses = &responses, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, FakeServer.run, .{&ctx});
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    const out = try runCli(a, io, home, work, &.{ "-p", "say hi", "--api-base", api, "--model", "fake-model" });
    try group.await(io);
    try std.testing.expectEqual(@as(u8, 0), out.rc);
    try std.testing.expectEqualStrings("hello there\n", out.stdout);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "fake-model") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "session in") != null);
    try std.testing.expectEqual(@as(usize, 1), ctx.requests.items.len);
}

test "headless --json emits schema 1 events with a final result object" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-home2-{s}", .{@import("zhand").core.randomHex(io, a, 6) catch "000000"});
    defer @import("zhand").fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-work2-{s}", .{@import("zhand").core.randomHex(io, a, 6) catch "000000"});
    defer @import("zhand").fsutil.removeTree(io, work);
    @import("zhand").fsutil.makePath(io, home);
    @import("zhand").fsutil.makePath(io, work);
    const sse = try replySse(a, "json reply");
    const responses = [_][]const u8{sse};
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var ctx = FakeServer{ .io = io, .a = std.testing.allocator, .responses = &responses, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, FakeServer.run, .{&ctx});
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    const out = try runCli(a, io, home, work, &.{ "-p", "say hi", "--json", "--api-base", api, "--model", "fake-model" });
    try group.await(io);
    try std.testing.expectEqual(@as(u8, 0), out.rc);
    var saw_session = false;
    var saw_model_call = false;
    var saw_text = false;
    var saw_result = false;
    var it = std.mem.splitScalar(u8, out.stdout, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const ev = JS.parseMaybe(a, line) orelse return error.TestUnexpectedResult;
        const t = JS.string(ev, "type") orelse return error.TestUnexpectedResult;
        if (std.mem.eql(u8, t, "session")) {
            saw_session = true;
            try std.testing.expectEqual(@as(i64, 1), JS.intField(ev, "schema"));
            try std.testing.expect(JS.string(ev, "id") != null and JS.string(ev, "path") != null);
        } else if (std.mem.eql(u8, t, "model_call")) {
            saw_model_call = true;
        } else if (std.mem.eql(u8, t, "text")) {
            saw_text = true;
            try std.testing.expectEqualStrings("json reply", JS.string(ev, "delta").?);
        } else if (std.mem.eql(u8, t, "result")) {
            saw_result = true;
            try std.testing.expectEqualStrings("done", JS.string(ev, "status").?);
            try std.testing.expectEqualStrings("json reply", JS.string(ev, "summary").?);
            const usage = JS.get(ev, "usage").?;
            try std.testing.expectEqual(@as(i64, 7), JS.intField(usage, "input_tokens"));
            try std.testing.expectEqual(@as(i64, 2), JS.intField(usage, "cached_tokens"));
            try std.testing.expectEqual(@as(i64, 3), JS.intField(usage, "output_tokens"));
            try std.testing.expectEqual(@as(i64, 1), JS.intField(usage, "model_calls"));
        }
    }
    try std.testing.expect(saw_session and saw_model_call and saw_text and saw_result);
}

test "CLI validation errors exit 2 with actionable text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-home3-{s}", .{@import("zhand").core.randomHex(io, a, 6) catch "000000"});
    defer @import("zhand").fsutil.removeTree(io, home);
    @import("zhand").fsutil.makePath(io, home);
    var out = try runCli(a, io, home, "/tmp", &.{ "--effort", "huge", "-p", "x" });
    try std.testing.expectEqual(@as(u8, 2), out.rc);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "invalid choice") != null);
    out = try runCli(a, io, home, "/tmp", &.{ "-p", "x", "--provider", "openai-chat" });
    try std.testing.expectEqual(@as(u8, 2), out.rc);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "needs --api-base and --model") != null);
    out = try runCli(a, io, home, "/tmp", &.{ "-p", "x", "--provider", "ollama" });
    try std.testing.expectEqual(@as(u8, 2), out.rc);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "needs --model") != null);
    out = try runCli(a, io, home, "/tmp", &.{ "-p", "x", "--provider", "custom" });
    try std.testing.expectEqual(@as(u8, 2), out.rc);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "needs --api-base and --model") != null);
    out = try runCli(a, io, home, "/tmp", &.{ "-p", "x", "--provider", "not-a-provider" });
    try std.testing.expectEqual(@as(u8, 2), out.rc);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "invalid choice") != null);
    out = try runCli(a, io, home, "/tmp", &.{"--no-such-flag"});
    try std.testing.expectEqual(@as(u8, 2), out.rc);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "unrecognized arguments") != null);
    out = try runCli(a, io, home, "/tmp", &.{ "-p", "  " });
    try std.testing.expectEqual(@as(u8, 2), out.rc);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "No task") != null);
    out = try runCli(a, io, home, "/tmp", &.{"--version"});
    try std.testing.expectEqual(@as(u8, 0), out.rc);
    try std.testing.expect(std.mem.startsWith(u8, out.stdout, "zhand "));
}

test "named provider presets route Chat Completions with built-in endpoint, model and key env" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-presets-{s}", .{@import("zhand").core.randomHex(io, a, 6) catch "000000"});
    defer @import("zhand").fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-presets-work-{s}", .{@import("zhand").core.randomHex(io, a, 6) catch "000000"});
    defer @import("zhand").fsutil.removeTree(io, work);
    @import("zhand").fsutil.makePath(io, home);
    @import("zhand").fsutil.makePath(io, work);
    const sse1 = "data: {\"id\":\"c1\",\"model\":\"gemini-4-neon\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"gemini says hi\"}}]}\n\ndata: {\"id\":\"c1\",\"model\":\"gemini-4-neon\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2,\"total_tokens\":7}}\n\ndata: [DONE]\n\n";
    const sse2 = "data: {\"id\":\"c2\",\"model\":\"openrouter-model\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"router says hi\"}}]}\n\ndata: {\"id\":\"c2\",\"model\":\"openrouter-model\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2,\"total_tokens\":7}}\n\ndata: [DONE]\n\n";
    const sse3 = "data: {\"id\":\"c3\",\"model\":\"deepseek-v4-pro\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"opencode says hi\"}}]}\n\ndata: {\"id\":\"c3\",\"model\":\"deepseek-v4-pro\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2,\"total_tokens\":7}}\n\ndata: [DONE]\n\n";
    const sse4 = "data: {\"id\":\"c4\",\"model\":\"deepseek-v4.1-flash\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"opencode go says hi\"}}]}\n\ndata: {\"id\":\"c4\",\"model\":\"deepseek-v4.1-flash\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2,\"total_tokens\":7}}\n\ndata: [DONE]\n\n";
    const replies = [_][]const u8{ sse1, sse2, sse3, sse4 };
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var ctx = FakeChatServer{ .io = io, .a = std.testing.allocator, .replies = &replies, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, FakeChatServer.run, .{&ctx});
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    const extra = [_][2][]const u8{
        .{ "GEMINI_API_KEY", "gemini-secret-value" },
        .{ "OPENROUTER_API_KEY", "openrouter-secret-value" },
        .{ "OPENCODE_API_KEY", "opencode-secret-value" },
    };
    // Gemini preset: endpoint from --api-base, default model + GEMINI_API_KEY env picked up automatically.
    var out = try runCliEnv(a, io, home, work, &.{ "-p", "say hi", "--provider", "gemini", "--api-base", api }, &extra);
    try std.testing.expectEqual(@as(u8, 0), out.rc);
    try std.testing.expectEqualStrings("gemini says hi\n", out.stdout);
    // OpenRouter preset with an explicit model override.
    out = try runCliEnv(a, io, home, work, &.{ "-p", "say hi", "--provider", "openrouter", "--api-base", api, "--model", "openrouter-model" }, &extra);
    try std.testing.expectEqual(@as(u8, 0), out.rc);
    try std.testing.expectEqualStrings("router says hi\n", out.stdout);
    // OpenCode and OpenCode Go presets: default models + OPENCODE_API_KEY env + OpenCode session header.
    out = try runCliEnv(a, io, home, work, &.{ "-p", "say hi", "--provider", "opencode", "--api-base", api }, &extra);
    try std.testing.expectEqual(@as(u8, 0), out.rc);
    try std.testing.expectEqualStrings("opencode says hi\n", out.stdout);
    out = try runCliEnv(a, io, home, work, &.{ "-p", "say hi", "--provider", "opencode-go", "--api-base", api }, &extra);
    try std.testing.expectEqual(@as(u8, 0), out.rc);
    try std.testing.expectEqualStrings("opencode go says hi\n", out.stdout);
    try group.await(io);
    try std.testing.expectEqual(@as(usize, 4), ctx.requests.items.len);
    const first = ctx.requests.items[0];
    try std.testing.expect(std.mem.indexOf(u8, first, "POST /v1/chat/completions HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "gemini-secret-value") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "gemini-4-neon") != null);
    const second = ctx.requests.items[1];
    try std.testing.expect(std.mem.indexOf(u8, second, "POST /v1/chat/completions HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "openrouter-secret-value") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "openrouter-model") != null);
    const third = ctx.requests.items[2];
    try std.testing.expect(std.mem.indexOf(u8, third, "POST /v1/chat/completions HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, third, "opencode-secret-value") != null);
    try std.testing.expect(std.mem.indexOf(u8, third, "deepseek-v4-pro") != null);
    const fourth = ctx.requests.items[3];
    try std.testing.expect(std.mem.indexOf(u8, fourth, "POST /v1/chat/completions HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, fourth, "opencode-secret-value") != null);
    try std.testing.expect(std.mem.indexOf(u8, fourth, "deepseek-v4.1-flash") != null);
    // OpenCode hosts get the stable session header and an identifying user agent.
    var saw_session_header = false;
    var saw_user_agent = false;
    var req_lines = std.mem.splitSequence(u8, third, "\r\n");
    while (req_lines.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "x-opencode-session:")) saw_session_header = true;
        if (std.ascii.startsWithIgnoreCase(line, "user-agent: zhand")) saw_user_agent = true;
    }
    try std.testing.expect(saw_session_header and saw_user_agent);
    // Sessions were materialized with the canonical protocol kind and resolved preset fields.
    const sessions_dir = try std.fs.path.join(a, &.{ home, "sessions" });
    var dir = try Io.Dir.cwd().openDir(io, sessions_dir, .{ .iterate = true });
    defer dir.close(io);
    var count_configs: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const cfg_path = try std.fs.path.join(a, &.{ sessions_dir, entry.name, "config.json" });
        const cfg = @import("zhand").fsutil.readJson(io, a, cfg_path) orelse continue;
        count_configs += 1;
        try std.testing.expectEqualStrings("openai-chat", JS.string(cfg, "provider").?);
        const model = JS.string(cfg, "model").?;
        if (std.mem.eql(u8, model, "gemini-4-neon")) {
            try std.testing.expectEqualStrings("GEMINI_API_KEY", JS.string(cfg, "api_key_env").?);
            try std.testing.expectEqualStrings(api, JS.string(cfg, "api_base").?);
        } else if (std.mem.eql(u8, model, "openrouter-model")) {
            try std.testing.expectEqualStrings("OPENROUTER_API_KEY", JS.string(cfg, "api_key_env").?);
            try std.testing.expectEqualStrings(api, JS.string(cfg, "api_base").?);
        } else if (std.mem.eql(u8, model, "deepseek-v4-pro") or std.mem.eql(u8, model, "deepseek-v4.1-flash")) {
            try std.testing.expectEqualStrings("OPENCODE_API_KEY", JS.string(cfg, "api_key_env").?);
            try std.testing.expectEqualStrings(api, JS.string(cfg, "api_base").?);
        } else return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, 4), count_configs);
}

test "models decompresses gzip responses from provider endpoints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-gzip-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-gzip-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    const gzip_json = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xab\x56\xca\x4f\xca\x4a\x4d\x2e\x51\xb2\x52\xca\xc9\x2c\x2e\x51\xd2\x51\x4a\x49\x2c\x49\x54\xb2\x8a\xae\x56\xca\x4c\x01\x0a\xa6\x57\x65\x16\xe8\xe6\xe6\xa7\xa4\xe6\x00\xa5\xf2\x12\x73\x53\x81\x62\xee\x40\x31\x05\x5f\xb0\x58\x6d\x6c\x2d\x00\x37\x40\xb9\x7b\x42\x00\x00\x00";
    const replies = [_][]const u8{gzip_json};
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var ctx = FakeChatServer{ .io = io, .a = std.testing.allocator, .replies = &replies, .requests = .empty, .srv = srv, .content_type = "application/json", .content_encoding = "gzip" };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, FakeChatServer.run, .{&ctx});
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    const cfg = try std.fmt.allocPrint(a, "{{\"provider\":\"opencode-go\",\"api_base\":\"{s}\"}}\n", .{api});
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg, null);
    const extra = [_][2][]const u8{.{ "OPENCODE_GO_API_KEY", "gzip-secret" }};
    const out = try runCliEnv(a, io, home, work, &.{"models"}, &extra);
    try std.testing.expectEqual(@as(u8, 0), out.rc);
    try std.testing.expect(std.mem.indexOf(u8, out.stdout, "gzip-model") != null);
    try group.await(io);
    try std.testing.expectEqual(@as(usize, 1), ctx.requests.items.len);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[0], "GET /v1/models HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[0], "accept-encoding: gzip") != null);
}

test "login --default reuses an already configured key and makes the provider default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-login-default-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-login-default-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "env" }), "export OPENCODE_GO_API_KEY=go-secret\n", 0o600);
    const out = try runCliEnv(a, io, home, work, &.{ "login", "opencode-go", "--default" }, &.{});
    try std.testing.expectEqual(@as(u8, 0), out.rc);
    try std.testing.expect(std.mem.indexOf(u8, out.stdout, "New sessions use OpenCode Go") != null);
    const cfg = tk.fsutil.readJson(io, a, try std.fs.path.join(a, &.{ home, "config.json" })) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("openai-chat", JS.string(cfg, "provider").?);
    try std.testing.expectEqualStrings("https://opencode.ai/zen/go/v1", JS.string(cfg, "api_base").?);
    try std.testing.expectEqualStrings("OPENCODE_API_KEY", JS.string(cfg, "api_key_env").?);
    try std.testing.expectEqualStrings("deepseek-v4.1-flash", JS.string(cfg, "model").?);
}

test "interactive TUI model picker refreshes the live provider list and keeps every model" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-live-models-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-live-models-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);

    var listed: std.ArrayList(u8) = .empty;
    listed.appendSlice(a, "{\"object\":\"list\",\"data\":[") catch return error.TestUnexpectedResult;
    var i: usize = 0;
    while (i < 120) : (i += 1) {
        if (i > 0) listed.append(a, ',') catch return error.TestUnexpectedResult;
        listed.appendSlice(a, try std.fmt.allocPrint(a, "{{\"id\":\"go-model-{d:0>3}\",\"name\":\"OpenCode Go Model {d}\"}}", .{ i, i })) catch return error.TestUnexpectedResult;
    }
    listed.appendSlice(a, "]}") catch return error.TestUnexpectedResult;
    const replies = [_][]const u8{listed.items};
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var ctx = FakeChatServer{ .io = io, .a = std.testing.allocator, .replies = &replies, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, FakeChatServer.run, .{&ctx});
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    const cfg = try std.fmt.allocPrint(a, "{{\"provider\":\"opencode-go\",\"model\":\"go-default\",\"api_base\":\"{s}\"}}\n", .{api});
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg, null);
    // The OpenCode Go key comes from $FREEHAND_HOME/env under its OPENCODE_GO_API_KEY name.
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "env" }), "# credentials\nexport OPENCODE_GO_API_KEY=\"go-secret\"\n", 0o600);

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    // Opening /model refreshes the provider list into models.json; the final entry past 100 is selectable.
    mark = buf.items.len;
    ptySend(pty.master, "/model \r");
    try ptyExpect(pty.master, &buf, a, "Choose a model", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "1 of 129", mark, 5000);
    mark = buf.items.len;
    ptySend(pty.master, "go-model-119");
    try ptyExpect(pty.master, &buf, a, "filter: go-model-119", mark, 3000);
    const frame = try lastFrame(a, buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, frame, "go-model-119") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "OpenCode Go Model 119") != null);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b");
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", mark, 3000);
    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
    try group.await(io);
    try std.testing.expectEqual(@as(usize, 1), ctx.requests.items.len);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[0], "GET /v1/models HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[0], "go-secret") != null);
    const cache = tk.fsutil.readJson(io, a, try std.fs.path.join(a, &.{ home, "models.json" })) orelse return error.TestUnexpectedResult;
    try std.testing.expect(JS.getPath(cache, &.{ "models", "go-model-119" }) != null);
}

test "interactive TUI shows, filters and completes the slash command menu" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tui-home-{s}", .{@import("zhand").core.randomHex(io, a, 6) catch "000000"});
    defer @import("zhand").fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tui-work-{s}", .{@import("zhand").core.randomHex(io, a, 6) catch "000000"});
    defer @import("zhand").fsutil.removeTree(io, work);
    @import("zhand").fsutil.makePath(io, home);
    @import("zhand").fsutil.makePath(io, work);
    {
        const tk = @import("zhand");
        const old = tk.env.test_home_override;
        tk.env.test_home_override = home;
        defer tk.env.test_home_override = old;
        try tk.settings.setTrust(io, a, work, true);
    }

    var master: c_int = 0;
    var slave: c_int = 0;
    if (openpty(&master, &slave, null, null, null) != 0) return error.SkipZigTest;
    var ws = winsize_c{ .ws_row = 24, .ws_col = 100, .ws_xpixel = 0, .ws_ypixel = 0 };
    _ = c.ioctl(slave, TIOCSWINSZ, &ws);

    const exe_z = try a.dupeZ(u8, exe_path);
    const cwd_z = try a.dupeZ(u8, work);
    var argv_list = [_]?[*:0]const u8{ exe_z.ptr, null };
    var env_map = try std.process.Environ.createMap(std.testing.environ, a);
    try env_map.put("HOME", home);
    try env_map.put("FREEHAND_HOME", home);
    try env_map.put("TERM", "xterm-256color");
    var envp_list: std.ArrayList(?[*:0]const u8) = .empty;
    for (env_map.keys(), env_map.values()) |k, v| {
        const line = try a.dupeZ(u8, try std.fmt.allocPrint(a, "{s}={s}", .{ k, v }));
        try envp_list.append(a, line.ptr);
    }
    try envp_list.append(a, null);
    const envp: [*:null]const ?[*:0]const u8 = @ptrCast(envp_list.items.ptr);

    const pid = c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        _ = c.close(master);
        _ = c.setsid();
        _ = c.dup2(slave, 0);
        _ = c.dup2(slave, 1);
        _ = c.dup2(slave, 2);
        if (slave > 2) _ = c.close(slave);
        _ = c.ioctl(0, TIOCSCTTY, @as(c_int, 0));
        _ = c.chdir(cwd_z.ptr);
        _ = c.execve(exe_z.ptr, @ptrCast(&argv_list), envp);
        c._exit(127);
    }
    _ = c.close(slave);
    var reaped = false;
    defer {
        _ = c.close(master);
        if (!reaped) {
            std.posix.kill(pid, .KILL) catch {};
            var st: c_int = 0;
            _ = c.waitpid(pid, &st, 0);
        }
    }

    var buf: std.ArrayList(u8) = .empty;
    var mark: usize = 0;
    try ptyExpect(master, &buf, a, "› ", mark, 5000);

    mark = buf.items.len;
    ptySend(master, "/");
    try ptyExpect(master, &buf, a, "/help", mark, 3000);
    try ptyExpect(master, &buf, a, "\x1b[?25h", mark, 3000);
    const menu_frame = try lastFrame(a, buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, menu_frame, "/status") != null);
    try std.testing.expect(std.mem.indexOf(u8, menu_frame, "↑↓ for more") != null);

    mark = buf.items.len;
    ptySend(master, "sta");
    try ptyExpect(master, &buf, a, "/status", mark, 3000);
    try ptyExpect(master, &buf, a, "\x1b[?25h", mark, 3000);
    const filtered = try lastFrame(a, buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, filtered, "/status") != null);
    try std.testing.expect(std.mem.indexOf(u8, filtered, "/model") == null);
    try std.testing.expect(std.mem.indexOf(u8, filtered, "/quit") == null);

    mark = buf.items.len;
    ptySend(master, "\t");
    try ptyExpect(master, &buf, a, "› /status", mark, 3000);
    try ptyExpect(master, &buf, a, "\x1b[?25h", mark, 3000);
    const completed = try lastFrame(a, buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, completed, "› /status") != null);
    try std.testing.expect(std.mem.indexOf(u8, completed, "❯") == null);

    mark = buf.items.len;
    ptySend(master, "\r");
    try ptyExpect(master, &buf, a, "[harness] turn 0", mark, 5000);

    ptySend(master, "/quit\r");
    const code = try ptyWaitExit(pid, master, &buf, a, 5000);
    reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "interactive TUI first-run trust prompt saves choices and cancels cleanly" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-trust-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    tk.env.test_home_override = home;
    defer tk.env.test_home_override = null;
    const work_cancel = try std.fmt.allocPrint(a, "/tmp/zhand-conf-trust-cancel-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work_cancel);
    const work_no = try std.fmt.allocPrint(a, "/tmp/zhand-conf-trust-no-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work_no);
    const work_yes = try std.fmt.allocPrint(a, "/tmp/zhand-conf-trust-yes-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work_yes);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work_cancel);
    tk.fsutil.makePath(io, work_no);
    tk.fsutil.makePath(io, work_yes);

    const prompt_title = "Do you trust the files in this folder?";
    const project_note = "commands run with your permissions: zhand has no sandbox by default";

    // Backing out with Esc exits cleanly without a session or a saved answer.
    {
        var pty = try spawnPtyTuiUnseeded(a, home, work_cancel, &.{});
        defer pty.cleanup();
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        const mark: usize = 0;
        try ptyExpect(pty.master, &buf, a, prompt_title, mark, 5000);
        try ptyExpect(pty.master, &buf, a, "Yes, I trust this folder", mark, 3000);
        try ptyExpect(pty.master, &buf, a, "its AGENTS.md and project skills are loaded", mark, 3000);
        try ptyExpect(pty.master, &buf, a, "its AGENTS.md and project skills are left out", mark, 3000);
        try ptyExpect(pty.master, &buf, a, work_cancel, mark, 3000);
        try ptyExpect(pty.master, &buf, a, project_note, mark, 3000);
        ptySend(pty.master, "\x1b");
        const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
        pty.reaped = true;
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(tk.settings.trust(io, a, work_cancel) == null);
        try std.testing.expect((try findSessionForCwd(a, io, home, work_cancel)) == null);
    }

    // Choosing No saves untrusted, creates the session with project instructions off, and
    // the stored answer suppresses the prompt on later runs.
    {
        var pty = try spawnPtyTuiUnseeded(a, home, work_no, &.{});
        defer pty.cleanup();
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        var mark: usize = 0;
        try ptyExpect(pty.master, &buf, a, prompt_title, mark, 5000);
        mark = buf.items.len;
        ptySend(pty.master, "\x1b[B\r");
        try ptyExpect(pty.master, &buf, a, "› ", mark, 10000);
        ptySend(pty.master, "/quit\r");
        const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
        pty.reaped = true;
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expectEqual(@as(?bool, false), tk.settings.trust(io, a, work_no));
        const dir_no = (try findSessionForCwd(a, io, home, work_no)) orelse return error.TestUnexpectedResult;
        const cfg_no = tk.fsutil.readJson(io, a, try std.fs.path.join(a, &.{ dir_no, "config.json" })) orelse return error.TestUnexpectedResult;
        const pi_no = JS.get(cfg_no, "project_instructions") orelse return error.TestUnexpectedResult;
        try std.testing.expect(pi_no == .bool and !pi_no.bool);

        var pty2 = try spawnPtyTuiUnseeded(a, home, work_no, &.{});
        defer pty2.cleanup();
        var buf2: std.ArrayList(u8) = .empty;
        defer buf2.deinit(a);
        const mark2: usize = 0;
        try ptyExpect(pty2.master, &buf2, a, "› ", mark2, 5000);
        try std.testing.expect(std.mem.indexOf(u8, buf2.items, prompt_title) == null);
        ptySend(pty2.master, "/quit\r");
        const code2 = try ptyWaitExit(pty2.pid, pty2.master, &buf2, a, 5000);
        pty2.reaped = true;
        try std.testing.expectEqual(@as(u8, 0), code2);
    }

    // Choosing the default Yes saves trusted and creates the session with project instructions on.
    {
        var pty = try spawnPtyTuiUnseeded(a, home, work_yes, &.{});
        defer pty.cleanup();
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        var mark: usize = 0;
        try ptyExpect(pty.master, &buf, a, prompt_title, mark, 5000);
        mark = buf.items.len;
        ptySend(pty.master, "\r");
        try ptyExpect(pty.master, &buf, a, "› ", mark, 10000);
        ptySend(pty.master, "/quit\r");
        const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
        pty.reaped = true;
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expectEqual(@as(?bool, true), tk.settings.trust(io, a, work_yes));
        const dir_yes = (try findSessionForCwd(a, io, home, work_yes)) orelse return error.TestUnexpectedResult;
        const cfg_yes = tk.fsutil.readJson(io, a, try std.fs.path.join(a, &.{ dir_yes, "config.json" })) orelse return error.TestUnexpectedResult;
        const pi_yes = JS.get(cfg_yes, "project_instructions") orelse return error.TestUnexpectedResult;
        try std.testing.expect(pi_yes == .bool and pi_yes.bool);
    }

    // Resuming an existing session in an untrusted folder does not prompt.
    {
        const work_resume = try std.fmt.allocPrint(a, "/tmp/zhand-conf-trust-resume-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
        defer tk.fsutil.removeTree(io, work_resume);
        tk.fsutil.makePath(io, work_resume);
        _ = try makeSession(io, a, work_resume, "Resumable", 100, 1);
        var pty = try spawnPtyTuiUnseeded(a, home, work_resume, &.{"-c"});
        defer pty.cleanup();
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        const mark: usize = 0;
        try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);
        try std.testing.expect(std.mem.indexOf(u8, buf.items, prompt_title) == null);
        ptySend(pty.master, "/quit\r");
        const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
        pty.reaped = true;
        try std.testing.expectEqual(@as(u8, 0), code);
    }
}

test "interactive TUI resizing the terminal resets the live region and redraws the composer" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-resize-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-resize-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    const mark = buf.items.len;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    // Narrow the PTY to 60 columns; the old 100-column live area reflows, so the TUI must
    // clear the viewport before drawing the new composer border.
    const resize_mark = buf.items.len;
    var ws = winsize_c{ .ws_row = 18, .ws_col = 60, .ws_xpixel = 0, .ws_ypixel = 0 };
    _ = c.ioctl(pty.master, TIOCSWINSZ, &ws);
    std.posix.kill(pty.pid, .WINCH) catch {};
    try ptyExpect(pty.master, &buf, a, "\x1b[2J\x1b[H", resize_mark, 3000);
    var narrow_border: std.ArrayList(u8) = .empty;
    for (0..56) |_| try narrow_border.appendSlice(a, "─");
    try ptyExpect(pty.master, &buf, a, narrow_border.items, resize_mark, 3000);
    var wide_border: std.ArrayList(u8) = .empty;
    for (0..96) |_| try wide_border.appendSlice(a, "─");
    const frame = try lastFrame(a, buf.items, resize_mark);
    try std.testing.expect(std.mem.indexOf(u8, frame, narrow_border.items) != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, wide_border.items) == null);

    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "interactive TUI history, Ctrl-R, bracketed paste, CJK, images, secret login and branch" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tui2-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tui2-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    const png = "\x89PNG\r\n\x1a\n" ++ "conformance-image";
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, "shot.png" }), png, null);

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    // History: submit /status, recall it with Up, clear, then Ctrl-R incremental search.
    mark = buf.items.len;
    ptySend(pty.master, "/status\r");
    try ptyExpect(pty.master, &buf, a, "[harness] turn 0", mark, 5000);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b[A");
    try ptyExpect(pty.master, &buf, a, "› /status", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "\x03\x12stat");
    try ptyExpect(pty.master, &buf, a, "Search what you sent", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "filter:", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "/status", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "\r");
    try ptyExpect(pty.master, &buf, a, "› /status", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "\r");
    try ptyExpect(pty.master, &buf, a, "[harness] turn 0", mark, 5000);

    // Bracketed pasted newlines are normalized and do not submit the line.
    mark = buf.items.len;
    ptySend(pty.master, "\x1b[200~alpha\r\nbeta\x1b[201~");
    try ptyExpect(pty.master, &buf, a, "› alpha beta", mark, 3000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "[harness]") == null);

    // UTF-8/CJK editing and backspace by codepoint.
    mark = buf.items.len;
    ptySend(pty.master, "\x03汉字");
    try ptyExpect(pty.master, &buf, a, "› 汉字", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "\x7f");
    try ptyExpect(pty.master, &buf, a, "› 汉", mark, 3000);
    ptySend(pty.master, "\x03");

    // Image attachment from a pasted/attached path and inline errors.
    mark = buf.items.len;
    ptySend(pty.master, "/attach shot.png\r");
    try ptyExpect(pty.master, &buf, a, "attached shot.png", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "[1 image]", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "/attach nope.png\r");
    try ptyExpect(pty.master, &buf, a, "attach: cannot open image file", mark, 3000);

    // In-session hidden API-key login/logout (the secret never reaches the terminal output).
    mark = buf.items.len;
    ptySend(pty.master, "/login --key-env TESTKEY\r");
    try ptyExpect(pty.master, &buf, a, "API key for TESTKEY", mark, 3000);
    ptySend(pty.master, "secret-value-123\r");
    try ptyExpect(pty.master, &buf, a, "Saved TESTKEY", mark, 3000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "secret-value-123") == null);
    const auth_path = try std.fs.path.join(a, &.{ home, "auth.json" });
    const auth_json = tk.fsutil.readJson(io, a, auth_path) orelse return error.TestUnexpectedResult;
    const key_val = JS.getPath(auth_json, &.{ "api_keys", "TESTKEY" }) orelse return error.TestUnexpectedResult;
    try std.testing.expect(key_val == .string and std.mem.eql(u8, key_val.string, "secret-value-123"));
    mark = buf.items.len;
    ptySend(pty.master, "/logout --key-env TESTKEY\r");
    try ptyExpect(pty.master, &buf, a, "Removed the saved TESTKEY API key.", mark, 3000);
    const auth_after = tk.fsutil.readJson(io, a, auth_path) orelse std.json.Value{ .object = .empty };
    if (JS.getPath(auth_after, &.{ "api_keys", "TESTKEY" })) |removed| {
        try std.testing.expect(removed == .null);
    }

    // Bare /login opens a picker with ChatGPT and every service, then saves the chosen service's key.
    mark = buf.items.len;
    ptySend(pty.master, "/login\r");
    try ptyExpect(pty.master, &buf, a, "Sign in with ChatGPT or save an API key", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "Google Gemini", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "DeepSeek", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "GEMINI_API_KEY", mark, 3000);
    const picker_total = try std.fmt.allocPrint(a, "1 of {d}", .{@import("zhand").connections.SERVICES.len + 1});
    try ptyExpect(pty.master, &buf, a, picker_total, mark, 3000);
    // Moving the selection redraws in place: 13 lines (title + 10 rows + count + footer), cursor up 12.
    mark = buf.items.len;
    ptySend(pty.master, "\x1b[B");
    try ptyExpect(pty.master, &buf, a, "\x1b[12A", mark, 3000);
    const picker_second = try std.fmt.allocPrint(a, "2 of {d}", .{@import("zhand").connections.SERVICES.len + 1});
    try ptyExpect(pty.master, &buf, a, picker_second, mark, 3000);
    // OpenAI -> Anthropic -> OpenRouter -> Gemini.
    ptySend(pty.master, "\x1b[B\x1b[B\x1b[B\r");
    try ptyExpect(pty.master, &buf, a, "API key for Google Gemini", mark, 3000);
    ptySend(pty.master, "gem-secret-456\r");
    try ptyExpect(pty.master, &buf, a, "Saved Google Gemini", mark, 3000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "gem-secret-456") == null);
    const auth_gem = tk.fsutil.readJson(io, a, auth_path) orelse return error.TestUnexpectedResult;
    const gem_val = JS.getPath(auth_gem, &.{ "api_keys", "GEMINI_API_KEY" }) orelse return error.TestUnexpectedResult;
    try std.testing.expect(gem_val == .string and std.mem.eql(u8, gem_val.string, "gem-secret-456"));
    mark = buf.items.len;
    ptySend(pty.master, "/logout gemini\r");
    try ptyExpect(pty.master, &buf, a, "Removed the saved Google Gemini API key.", mark, 3000);

    // Effort and model pickers open with the current choice selected and apply Enter.
    mark = buf.items.len;
    ptySend(pty.master, "/effort \r");
    try ptyExpect(pty.master, &buf, a, "Choose reasoning effort", mark, 3000);
    ptySend(pty.master, "\x1b[B\r");
    try ptyExpect(pty.master, &buf, a, "effort: xhigh", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "/model \r");
    try ptyExpect(pty.master, &buf, a, "Choose a model", mark, 3000);
    ptySend(pty.master, "\r");
    try ptyExpect(pty.master, &buf, a, "model: ", mark, 3000);

    // Session picker opens and Esc cancels; /branch creates and switches to a forked session.
    mark = buf.items.len;
    ptySend(pty.master, "/sessions\r");
    try ptyExpect(pty.master, &buf, a, "Switch session", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "(current)", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b");
    try ptyExpect(pty.master, &buf, a, "› ", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "/branch\r");
    try ptyExpect(pty.master, &buf, a, "Branched to", mark, 5000);

    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "interactive TUI context, export, rename, usage, theme, mcp, skills and fork commands" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tui4-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tui4-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    tk.fsutil.makePath(io, try std.fs.path.join(a, &.{ home, "skills", "demo" }));
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "skills", "demo", "SKILL.md" }),
        \\---
        \\name: demo
        \\description: Demo skill for slash listing
        \\---
        \\# Demo
        \\
    , null);
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }),
        \\{"mcp_servers":{"demo-server":{"command":"echo","args":["hello"]}}}
        \\
    , null);
    const editor = try std.fs.path.join(a, &.{ home, "edit-transcript.sh" });
    const editor_script = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\if [ ! -f "{s}/edited-once" ]; then
        \\  : > "{s}/edited-once"
        \\  printf ' ' >> "$1"
        \\fi
        \\
    , .{ home, home });
    try tk.fsutil.writeFile(io, a, editor, editor_script, 0o755);

    var pty = try spawnPtyTuiEnv(a, home, work, &.{}, &.{
        .{ "EDITOR", editor },
        .{ "VISUAL", editor },
    });
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 10000);

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(a);
    try listSessionNames(a, io, home, &names);
    try std.testing.expectEqual(@as(usize, 1), names.items.len);
    const sid = names.items[0];
    const session_dir = try std.fs.path.join(a, &.{ home, "sessions", sid });
    const transcript_path = try std.fs.path.join(a, &.{ session_dir, "transcript.json" });
    try tk.fsutil.writeFile(io, a, transcript_path, "{\"items\": []}\n", null);

    // /context invokes $EDITOR on the transcript, reports edits, then reports no change.
    mark = buf.items.len;
    ptySend(pty.master, "/context\r");
    try ptyExpect(pty.master, &buf, a, "Your edits are sent with the next message", mark, 10000);
    const edited = tk.fsutil.readFile(io, a, transcript_path, 4096) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!std.mem.eql(u8, edited, "{\"items\": []}\n"));
    try std.testing.expect(std.mem.endsWith(u8, edited, " "));
    mark = buf.items.len;
    ptySend(pty.master, "/context\r");
    try ptyExpect(pty.master, &buf, a, "The context is unchanged.", mark, 10000);

    // /usage prints the session token/cost summary.
    mark = buf.items.len;
    ptySend(pty.master, "/usage\r");
    try ptyExpect(pty.master, &buf, a, "This session: 0 model calls · in 0 · out 0", mark, 10000);

    // /rename updates session.json and confirms with the sanitized title.
    mark = buf.items.len;
    ptySend(pty.master, "/rename My renamed title\r");
    try ptyExpect(pty.master, &buf, a, "Renamed: My renamed title", mark, 10000);
    const sess_json = tk.fsutil.readJson(io, a, try std.fs.path.join(a, &.{ session_dir, "session.json" })) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("My renamed title", JS.string(sess_json, "title") orelse "");

    // /theme persists the shared setting and reports the active value.
    mark = buf.items.len;
    ptySend(pty.master, "/theme dark\r");
    try ptyExpect(pty.master, &buf, a, "Theme: dark", mark, 10000);
    const cfg_json = tk.fsutil.readJson(io, a, try std.fs.path.join(a, &.{ home, "config.json" })) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("dark", JS.string(cfg_json, "theme") orelse "");
    mark = buf.items.len;
    ptySend(pty.master, "/theme\r");
    try ptyExpect(pty.master, &buf, a, "Theme: dark · /theme light, /theme dark or /theme auto", mark, 10000);
    mark = buf.items.len;
    ptySend(pty.master, "/theme purple\r");
    try ptyExpect(pty.master, &buf, a, "/theme takes one of: auto, dark, light", mark, 10000);

    // /mcp lists configured servers and points at the CLI tools command.
    mark = buf.items.len;
    ptySend(pty.master, "/mcp\r");
    try ptyExpect(pty.master, &buf, a, "demo-server  echo hello", mark, 10000);
    mark = buf.items.len;
    ptySend(pty.master, "/mcp demo-server\r");
    try ptyExpect(pty.master, &buf, a, "`zhand mcp tools demo-server` lists a server's tools.", mark, 10000);

    // /skills lists discovered skills with descriptions.
    mark = buf.items.len;
    ptySend(pty.master, "/skills\r");
    try ptyExpect(pty.master, &buf, a, "demo", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "Demo skill for slash listing", mark, 10000);

    // /export writes HTML by default and Markdown for .md targets.
    mark = buf.items.len;
    ptySend(pty.master, "/export\r");
    try ptyExpect(pty.master, &buf, a, "Saved ", mark, 10000);
    const html_path = try std.fmt.allocPrint(a, "{s}/zhand-{s}.html", .{ work, sid });
    const html = tk.fsutil.readFile(io, a, html_path, 1_000_000) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, html, "<!doctype html>"));
    mark = buf.items.len;
    ptySend(pty.master, "/export notes.md\r");
    try ptyExpect(pty.master, &buf, a, "Saved ", mark, 10000);
    const md_path = try std.fs.path.join(a, &.{ work, "notes.md" });
    const md = tk.fsutil.readFile(io, a, md_path, 1_000_000) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, md, "# ") != null);

    // /fork aliases /branch and switches to the copied session.
    mark = buf.items.len;
    ptySend(pty.master, "/fork\r");
    try ptyExpect(pty.master, &buf, a, "Branched to ", mark, 10000);
    try listSessionNames(a, io, home, &names);
    try std.testing.expectEqual(@as(usize, 2), names.items.len);

    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 10000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "interactive TUI model picker filters models and supports typed names" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-model-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-model-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);

    const cfg = "{\"model\":\"gpt-6-astra\",\"api_base\":\"http://127.0.0.1:9/v1\",\"auth\":\"none\"}\n";
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg, null);
    const cache =
        \\{"models":{
        \\  "alpha-one":{"display_name":"Alpha One"},
        \\  "beta-two":{"display_name":"Beta Two"},
        \\  "claude-opus-5-5":{"display_name":"Claude Opus"},
        \\  "claude-sonnet-5-5":{"display_name":"Claude Sonnet"},
        \\  "delta-three":{"display_name":"Delta Three"},
        \\  "epsilon-four":{"display_name":"Epsilon Four"},
        \\  "eta-five":{"display_name":"Eta Five"},
        \\  "gemini-4-neon":{"display_name":"Gemini Neon"},
        \\  "iota-seven":{"display_name":"Iota Seven"},
        \\  "kappa-eight":{"display_name":"Kappa Eight"},
        \\  "theta-six":{"display_name":"Theta Six"},
        \\  "zeta-search-model":{"display_name":"Friendly Zeta"}
        \\}}
        \\
    ;
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "models.json" }), cache, null);

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    // /model opens a filterable model list with reference hint and full catalogue count.
    mark = buf.items.len;
    ptySend(pty.master, "/model \r");
    try ptyExpect(pty.master, &buf, a, "Choose a model", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "type a name the list does not have to use it", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "filter:", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "1 of ", mark, 3000);

    // Typing narrows the rows by label; Down moves within the filtered rows and Enter applies.
    mark = buf.items.len;
    ptySend(pty.master, "claude");
    try ptyExpect(pty.master, &buf, a, "filter: claude", mark, 3000);
    const filtered = try lastFrame(a, buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, filtered, "claude-opus-5-5") != null);
    try std.testing.expect(std.mem.indexOf(u8, filtered, "claude-sonnet-5-5") != null);
    try std.testing.expect(std.mem.indexOf(u8, filtered, "gpt-6-astra") == null);
    try std.testing.expect(std.mem.indexOf(u8, filtered, "gemini-4-neon") == null);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b[B\r");
    try ptyExpect(pty.master, &buf, a, "model: claude-sonnet-5-5", mark, 3000);

    // Alt-P opens the same picker; display names/details are searchable as well.
    mark = buf.items.len;
    ptySend(pty.master, "\x1bp");
    try ptyExpect(pty.master, &buf, a, "Choose a model", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "friendly");
    try ptyExpect(pty.master, &buf, a, "filter: friendly", mark, 3000);
    const by_detail = try lastFrame(a, buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, by_detail, "zeta-search-model") != null);
    try std.testing.expect(std.mem.indexOf(u8, by_detail, "claude-sonnet-5-5") == null);
    mark = buf.items.len;
    ptySend(pty.master, "\r");
    try ptyExpect(pty.master, &buf, a, "model: zeta-search-model", mark, 3000);

    // No match shows the typed-model affordance; Backspace edits it and Enter uses the name.
    mark = buf.items.len;
    ptySend(pty.master, "/model \r");
    try ptyExpect(pty.master, &buf, a, "Choose a model", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "custom-model-x");
    try ptyExpect(pty.master, &buf, a, "Use “custom-model-x”", mark, 3000);
    const no_match = try lastFrame(a, buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, no_match, "gpt-6-astra") == null);
    try std.testing.expect(std.mem.indexOf(u8, no_match, "nothing matches") == null);
    mark = buf.items.len;
    ptySend(pty.master, "\x7f");
    try ptyExpect(pty.master, &buf, a, "Use “custom-model-”", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "z\r");
    try ptyExpect(pty.master, &buf, a, "model: custom-model-z", mark, 3000);

    // Esc cancels a filtered picker without changing the model.
    mark = buf.items.len;
    ptySend(pty.master, "\x1bp");
    try ptyExpect(pty.master, &buf, a, "Choose a model", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "alpha");
    try ptyExpect(pty.master, &buf, a, "filter: alpha", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b");
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "custom-model-z", mark, 3000);

    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "interactive TUI shows reasoning as a collapsed dimmed block toggled by Ctrl-O" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-think-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-think-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);

    const sse1 = try reasoningReplySse(a, "**Inspecting hidden defaults**\n\nSecret default body.", "default answer");
    const sse2 = try reasoningReplySse(a, "**Checking titles mode**\n\nSecret titles body.", "titles answer");
    const sse3 = try reasoningReplySse(a, "**Checking off mode**\n\nSecret off body.", "off answer");
    const sse4 = try reasoningReplySse(a, "**Inspecting full mode**\n\nVisible full body.", "full answer");
    const responses = [_][]const u8{ sse1, sse2, sse3, sse4 };

    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var ctx = FakeServer{ .io = io, .a = std.testing.allocator, .responses = &responses, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, FakeServer.run, .{&ctx});
    var group_done = false;
    defer if (!group_done) {
        _ = group.cancel(io);
    };
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    const cfg = try std.fmt.allocPrint(a, "{{\"model\":\"fake-model\",\"api_base\":\"{s}\",\"auth\":\"none\"}}\n", .{api});
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg, null);

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    // Unset show_thinking defaults to collapsed `titles`: header visible, body hidden.
    mark = buf.items.len;
    ptySend(pty.master, "default run\r");
    try ptyExpect(pty.master, &buf, a, "default answer", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "◇ Thinking", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "ctrl+o to expand", mark, 5000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "Secret default body.") == null);
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", mark, 5000);

    // Ctrl-O expands the dimmed reasoning body above the idle composer; Ctrl-O collapses it again.
    mark = buf.items.len;
    ptySend(pty.master, "\x0f");
    try ptyExpect(pty.master, &buf, a, "Secret default body.", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "ctrl+o to collapse", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);
    mark = buf.items.len;
    ptySend(pty.master, "\x0f");
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", mark, 5000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "Secret default body.") == null);

    mark = buf.items.len;
    ptySend(pty.master, "/thinking titles\r");
    try ptyExpect(pty.master, &buf, a, "Reasoning summaries: titles", mark, 5000);
    mark = buf.items.len;
    ptySend(pty.master, "titles run\r");
    try ptyExpect(pty.master, &buf, a, "titles answer", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "◇ Thinking", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "ctrl+o to expand", mark, 5000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "Secret titles body.") == null);

    mark = buf.items.len;
    ptySend(pty.master, "/thinking off\r");
    try ptyExpect(pty.master, &buf, a, "Reasoning summaries: off", mark, 5000);
    mark = buf.items.len;
    ptySend(pty.master, "off run\r");
    try ptyExpect(pty.master, &buf, a, "off answer", mark, 10000);
    // `off` hides the thinking block; the live activity line still uses the thinking diamond.
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "◇ Thinking (") == null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "ctrl+o to expand") == null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "Secret off body.") == null);

    mark = buf.items.len;
    ptySend(pty.master, "/thinking full\r");
    try ptyExpect(pty.master, &buf, a, "Reasoning summaries: full", mark, 5000);
    mark = buf.items.len;
    ptySend(pty.master, "full run\r");
    try ptyExpect(pty.master, &buf, a, "full answer", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "◇ Thinking", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "Visible full body.", mark, 5000);

    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
    try group.await(io);
    group_done = true;
    try std.testing.expectEqual(@as(usize, 4), ctx.requests.items.len);
}

test "interactive TUI safe Markdown, folded tool output, diff/undo and Esc-Esc rewind" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tui3-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tui3-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    const png = "\x89PNG\r\n\x1a\n" ++ "ptytest-image";
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, "shot.png" }), png, null);

    var cmd1_obj = JS.obj();
    try JS.putStr(a, &cmd1_obj, "command", "printf '\\033[31mred\\033[0m\\nsecond\\nthird\\n'; printf 'changed\\n' > change.txt");
    try JS.putStr(a, &cmd1_obj, "description", "Print colored lines");
    const sse1 = try callSse(a, "bash", try JS.compact(a, cmd1_obj), "call_1");
    const sse2 = try reasoningReplySse(a, "**Inspecting the layout**\n\nChecking the Markdown path.", "# Result\n\n**done**");
    var cmd2_obj = JS.obj();
    try JS.putStr(a, &cmd2_obj, "command", "printf 'changed2\\n' > change2.txt");
    try JS.putStr(a, &cmd2_obj, "description", "Second command");
    const sse3 = try callSse(a, "bash", try JS.compact(a, cmd2_obj), "call_2");
    const sse4 = try replySse(a, "second done");
    const responses = [_][]const u8{ sse1, sse2, sse3, sse4 };

    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var ctx = FakeServer{ .io = io, .a = std.testing.allocator, .responses = &responses, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, FakeServer.run, .{&ctx});
    var group_done = false;
    defer if (!group_done) {
        _ = group.cancel(io);
    };
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    const cfg = try std.fmt.allocPrint(a, "{{\"model\":\"fake-model\",\"api_base\":\"{s}\",\"auth\":\"none\"}}\n", .{api});
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg, null);

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    mark = buf.items.len;
    ptySend(pty.master, "/thinking full\r");
    try ptyExpect(pty.master, &buf, a, "Reasoning summaries: full", mark, 5000);
    mark = buf.items.len;
    ptySend(pty.master, "run the tool\r");
    try ptyExpect(pty.master, &buf, a, "Print colored lines", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "red … (+2 lines, ctrl+o to expand)", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "◇ Thinking", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "Checking the Markdown path.", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "● ", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "\x1b[1;4mResult\x1b[0m", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "\x1b[1mdone\x1b[0m", mark, 10000);
    // Tool ANSI output was folded/sanitized: no red SGR from the command reaches the terminal.
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "\x1b[31m") == null);
    // Committed blocks use the column-0 bullet/prompt glyphs and the `$ Bash(arg)` header.
    const committed_plain = try stripSgr(a, buf.items[mark..]);
    try std.testing.expect(std.mem.indexOf(u8, committed_plain, "● ") != null);
    try std.testing.expect(std.mem.indexOf(u8, committed_plain, "$ Bash(Print colored lines)") != null);
    try std.testing.expect(std.mem.indexOf(u8, committed_plain, "  ⎿  ") != null);
    const change_path = try std.fs.path.join(a, &.{ work, "change.txt" });
    try std.testing.expect(tk.fsutil.exists(io, change_path));

    // Ctrl-O reprints the last tool's full output, not just the folded preview.
    mark = buf.items.len;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);
    mark = buf.items.len;
    ptySend(pty.master, "\x0f");
    try ptyExpect(pty.master, &buf, a, "second", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "third", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "› ", mark, 3000);

    mark = buf.items.len;
    ptySend(pty.master, "/diff\r");
    try ptyExpect(pty.master, &buf, a, "Changes since your last message (1 file)", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "A change.txt", mark, 5000);

    mark = buf.items.len;
    ptySend(pty.master, "/undo\r");
    try ptyExpect(pty.master, &buf, a, "Restored 1 file", mark, 5000);
    try std.testing.expect(!tk.fsutil.exists(io, change_path));

    mark = buf.items.len;
    ptySend(pty.master, "/attach shot.png\r");
    try ptyExpect(pty.master, &buf, a, "attached shot.png", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "[1 image]", mark, 3000);
    mark = buf.items.len;
    const turn2_mark = mark;
    ptySend(pty.master, "second turn\r");
    try ptyExpect(pty.master, &buf, a, "second done", mark, 10000);
    const change2_path = try std.fs.path.join(a, &.{ work, "change2.txt" });
    try std.testing.expect(tk.fsutil.exists(io, change2_path));

    mark = buf.items.len;
    ptySend(pty.master, "\x1b\x1b");
    try ptyExpect(pty.master, &buf, a, "↺ rewound", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "restored 1 file", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "› second turn", mark, 5000);
    try std.testing.expect(!tk.fsutil.exists(io, change2_path));

    // By the end of the second turn its submitted prompt had one blank separator before it
    // and the committed reply is a separate block with exactly one blank separator too.
    const turn2 = buf.items[turn2_mark..];
    try std.testing.expect(std.mem.indexOf(u8, turn2, "\x1b[?25h\x1b[J\r\n") != null);
    const turn2_plain = try stripSgr(a, turn2);
    try std.testing.expect(std.mem.indexOf(u8, turn2_plain, "> [1 image] second turn") != null);
    var committed_reply = false;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, turn2, pos, "● ")) |at| {
        if (std.mem.lastIndexOf(u8, turn2[0..at], "\x1b[J")) |clear| {
            const between = turn2[clear + 3 .. at];
            const line_end = std.mem.indexOfScalarPos(u8, turn2, at, '\n') orelse turn2.len;
            if (std.mem.trim(u8, between, "\r\n").len == 0 and
                std.mem.indexOf(u8, turn2[at..line_end], "second done") != null)
            {
                committed_reply = true;
                break;
            }
        }
        pos = at + 1;
    }
    try std.testing.expect(committed_reply);

    ptySend(pty.master, "\x03/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
    try group.await(io);
    group_done = true;
    try std.testing.expectEqual(@as(usize, 4), ctx.requests.items.len);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[2], "\"input_image\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[2], "data:image/png;base64,") != null);
}

test "interactive TUI /race picker shows a bounded review and defaults to not applying" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tui4-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tui4-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), "{\"race_enabled\":true}\n", null);
    const race_dir = try std.fs.path.join(a, &.{ home, "races", "race-demo" });
    tk.fsutil.makePath(io, race_dir);
    const race_json =
        \\{"id":"race-demo","dir":"/tmp/race-demo","task":"pick the winner \u001b[31mnow\u001b[0m","repo":"/tmp/repo",
        \\ "base_sha":"abc123","status":"awaiting_apply","created":1.0,"updated":2.0,"racer_count":1,
        \\ "racers":[{"index":0,"label":"A","worktree":"/tmp/wt-a","status":"completed","summary":"looks good",
        \\   "eligible":true,"score":1.0,"changed_files":["a.txt"],"patch_path":"/tmp/a.patch"}],
        \\ "winner_index":0,"winner_label":"A","decision":{}}
    ;
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ race_dir, "race.json" }), race_json, null);

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    mark = buf.items.len;
    ptySend(pty.master, "/race \r");
    try ptyExpect(pty.master, &buf, a, "Races (experimental)", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "race-demo", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "awaiting_apply", mark, 3000);
    ptySend(pty.master, "\r");
    try ptyExpect(pty.master, &buf, a, "Race race-demo [awaiting_apply]", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "A completed eligible score=1.00 files=1", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "Race is ready to apply. Apply the winner?", mark, 3000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "\x1b[31m") == null);
    mark = buf.items.len;
    ptySend(pty.master, "\r");
    try ptyExpect(pty.master, &buf, a, "› ", mark, 3000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "race applied") == null);
    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
}

fn stripSgr(a: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b and i + 1 < bytes.len and bytes[i + 1] == '[') {
            var j = i + 2;
            while (j < bytes.len and !(bytes[j] >= 0x40 and bytes[j] <= 0x7e)) : (j += 1) {}
            if (j < bytes.len) {
                i = j + 1;
                continue;
            }
        }
        try out.append(a, bytes[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

fn lastSyncFrame(bytes: []const u8, from: usize) []const u8 {
    const region = bytes[from..];
    const start = std.mem.lastIndexOf(u8, region, "\x1b[?2026h") orelse return "";
    return region[start..];
}

test "interactive TUI shows the in-place live pending preview above the input" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tui5-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tui5-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);

    const chunk1 = try sseDeltaEvent(a, "partial \x1b[31mpending");
    const chunk2 = try sseDeltaEvent(a, " words");
    const tail = try sseFinishEventsWithUsage(a, "partial pending words\n\nfinal **done**", 40_000, 0, 200);
    const final_chunk = try std.fmt.allocPrint(a, "{s}{s}", .{ try sseDeltaEvent(a, "\n\nfinal **done**"), tail });
    const chunks = [_][]const u8{ chunk1, chunk2, final_chunk };

    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var ctx = SlowSseServer{ .io = io, .a = std.testing.allocator, .chunks = &chunks, .delay_ms = 600, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, SlowSseServer.run, .{&ctx});
    var group_done = false;
    defer if (!group_done) {
        _ = group.cancel(io);
    };
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    const cfg = try std.fmt.allocPrint(a, "{{\"model\":\"gpt-6-astra\",\"api_base\":\"{s}\",\"auth\":\"none\",\"reasoning_effort\":\"max\",\"context_window\":100000}}\n", .{api});
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg, null);

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);
    // The stylized boxed input and footer are always present while waiting for input, not only
    // during a streaming turn.
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "╭") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "Ask anything · / commands · @ files") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "gpt-6-astra · max") != null);

    mark = buf.items.len;
    ptySend(pty.master, "go\r");
    // While the first delta is held open, the unfinished block is shown as a plain-text
    // pending preview inside the live region, above the boxed input and footer.
    try ptyExpect(pty.master, &buf, a, "partial pending", mark, 5000);
    const frame1 = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, frame1, "\x1b[?2026h") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame1, "\x1b[J") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame1, "\x1b[31m") == null);
    const pending_at = std.mem.indexOf(u8, frame1, "partial pending") orelse return error.TestUnexpectedResult;
    const input_at = std.mem.indexOf(u8, frame1, "› ") orelse return error.TestUnexpectedResult;
    try std.testing.expect(pending_at < input_at);
    try std.testing.expect(std.mem.indexOf(u8, frame1, "Writing") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame1, "╭") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame1, "gpt-6-astra · max") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame1, work) != null);
    // Before the first response reports usage there is no context bar or cost yet.
    try std.testing.expect(std.mem.indexOf(u8, frame1, "context ") == null);
    try std.testing.expect(std.mem.indexOf(u8, frame1, "$0.") == null);
    try std.testing.expect(std.mem.indexOf(u8, frame1, "partial pending words") == null);

    // The second delta repaints the same live region in place rather than appending a frame.
    try ptyExpect(pty.master, &buf, a, "partial pending words", mark, 5000);
    const frame2 = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, frame2, "\x1b[J") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame2, "● partial pending"));
    try std.testing.expect(std.mem.indexOf(u8, frame2, "● partial pending words") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame2, "partial pending words words") == null);

    // Finishing the block commits the rendered Markdown above the live area and clears it.
    try ptyExpect(pty.master, &buf, a, "\x1b[1mdone\x1b[0m", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "● partial pending words", mark, 5000);
    // After the turn the live region returns to the same stylized idle input, not a bare prompt.
    try ptyExpect(pty.master, &buf, a, "Ask anything · / commands · @ files", mark, 5000);
    const idle_again = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, idle_again, "╭") != null);
    try std.testing.expect(std.mem.indexOf(u8, idle_again, "› ") != null);
    // A blank spacer row above the box keeps the composer visually separate from scrollback.
    const clear_at = std.mem.indexOf(u8, idle_again, "\x1b[J") orelse return error.TestUnexpectedResult;
    const box_at = std.mem.indexOfPos(u8, idle_again, clear_at, "╭") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOfScalar(u8, idle_again[clear_at + 3 .. box_at], '\n') != null);
    try std.testing.expect(std.mem.indexOf(u8, idle_again, "gpt-6-astra · max") != null);
    try std.testing.expect(std.mem.indexOf(u8, idle_again, work) != null);
    // After the turn, the status bar reports 40k/100k = 40% context (6 of 16 cells filled) and
    // the $0.41 cost computed from gpt-6-astra's built-in rates.
    try std.testing.expect(std.mem.indexOf(u8, idle_again, "context ") != null);
    try std.testing.expect(std.mem.indexOf(u8, idle_again, "  40%") != null);
    try std.testing.expectEqual(@as(usize, 6), std.mem.count(u8, idle_again, "━"));
    try std.testing.expect(std.mem.indexOf(u8, idle_again, "$0.41") != null);
    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
    try group.await(io);
    group_done = true;
    try std.testing.expectEqual(@as(usize, 1), ctx.requests.items.len);
}

test "interactive TUI streams the running bash tail dimmed under the active command" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tail-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tail-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);

    var cmd_obj = JS.obj();
    try JS.putStr(a, &cmd_obj, "command", "printf '%s-%s\\n' older one; printf '%s-%s\\n' older two; printf '%s-%s\\n' older three; sleep 0.4; printf '%s-%s\\n' live-tail one; printf '%s-%s\\n' live-tail two; sleep 1.2; printf '%s-%s\\n' last output");
    try JS.putStr(a, &cmd_obj, "description", "Long build");
    const tool_call = try callSse(a, "bash", try JS.compact(a, cmd_obj), "call_live");
    const final_reply = try replySse(a, "live tail done");
    const responses = [_][]const u8{ tool_call, final_reply };

    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var ctx = FakeServer{ .io = io, .a = std.testing.allocator, .responses = &responses, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, FakeServer.run, .{&ctx});
    var group_done = false;
    defer if (!group_done) {
        _ = group.cancel(io);
    };
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    const cfg = try std.fmt.allocPrint(a, "{{\"model\":\"fake-model\",\"api_base\":\"{s}\",\"auth\":\"none\"}}\n", .{api});
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg, null);

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    mark = buf.items.len;
    ptySend(pty.master, "run long build\r");
    try ptyExpect(pty.master, &buf, a, "Long build", mark, 10000);

    // While the command is still sleeping after printing its live lines, the periodic repaint
    // reads the output file and shows the last lines dimmed under the active `$` tool line.
    const live_mark = buf.items.len;
    try ptyExpect(pty.master, &buf, a, "live-tail-two", live_mark, 5000);
    const live_frame = lastSyncFrame(buf.items, live_mark);
    const plain_live = try stripSgr(a, live_frame);
    try std.testing.expect(std.mem.indexOf(u8, plain_live, "     older-two") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_live, "     older-three") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_live, "     live-tail-one") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_live, "     live-tail-two") != null);
    // Only the last four lines show: the oldest output is outside the live tail.
    try std.testing.expect(std.mem.indexOf(u8, plain_live, "older-one") == null);

    // Once the command exits, the live tail disappears and the folded result commits.
    try ptyExpect(pty.master, &buf, a, "live tail done", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "older-one … (+5 lines, ctrl+o to expand)", mark, 10000);
    const idle_mark = buf.items.len;
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", idle_mark, 5000);
    const idle_frame = lastSyncFrame(buf.items, idle_mark);
    try std.testing.expect(std.mem.indexOf(u8, idle_frame, "live-tail-two") == null);
    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
    try group.await(io);
    group_done = true;
    try std.testing.expectEqual(@as(usize, 2), ctx.requests.items.len);
}

test "interactive TUI queues live keyboard messages during a running turn" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-queue-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-queue-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);

    const first_chunk = try sseDeltaEvent(a, "working");
    const tool_call = try callSse(a, "bash", "{\"command\":\"printf tool-ran\",\"description\":\"run queued test tool\"}", "call_q");
    const final_reply = try replySse(a, "next step done");
    const replies = [_]PacedReply{
        .{ .chunks = &.{ first_chunk, tool_call } },
        .{ .chunks = &.{final_reply} },
    };
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var released = std.atomic.Value(bool).init(false);
    var ctx = PacedServer{ .io = io, .a = std.testing.allocator, .replies = &replies, .release = &released, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, PacedServer.run, .{&ctx});
    var group_done = false;
    defer if (!group_done) {
        _ = group.cancel(io);
    };
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    const cfg = try std.fmt.allocPrint(a, "{{\"model\":\"fake-model\",\"api_base\":\"{s}\",\"auth\":\"none\"}}\n", .{api});
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg, null);

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    mark = buf.items.len;
    ptySend(pty.master, "start live\r");
    // The busy composer stays editable and advertises queueing; bracketed paste marks the
    // input thread's raw mode as active.
    try ptyExpect(pty.master, &buf, a, "Write to the model; it reads this before its next step", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "enter queues a message", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "\x1b[?2004h", mark, 5000);

    mark = buf.items.len;
    ptySend(pty.master, "queued note");
    try ptyExpect(pty.master, &buf, a, "› queued note", mark, 5000);
    mark = buf.items.len;
    ptySend(pty.master, "\r");
    try ptyExpect(pty.master, &buf, a, "queued note", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "at the next step", mark, 5000);
    const queued_frame = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, queued_frame, "↳ ") != null);
    try std.testing.expect(std.mem.indexOf(u8, queued_frame, "↑ takes it back") != null);

    // Up on an empty composer takes the last queued message back; Enter queues it again.
    mark = buf.items.len;
    ptySend(pty.master, "\x1b[A");
    try ptyExpect(pty.master, &buf, a, "› queued note", mark, 5000);
    const retrieved = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, retrieved, "at the next step") == null);
    mark = buf.items.len;
    ptySend(pty.master, "\r");
    try ptyExpect(pty.master, &buf, a, "at the next step", mark, 5000);

    // Release the held first response; the queued message is delivered before the next model
    // step and committed as a user block, and the follow-up request carries it.
    mark = buf.items.len;
    released.store(true, .release);
    try ptyExpect(pty.master, &buf, a, "next step done", mark, 10000);
    const plain = try stripSgr(a, buf.items[mark..]);
    try std.testing.expect(std.mem.indexOf(u8, plain, "> queued note") != null);
    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
    try group.await(io);
    group_done = true;
    try std.testing.expectEqual(@as(usize, 2), ctx.requests.items.len);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[1], "queued note") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[1], "tool-ran") != null);
}

test "interactive TUI composer border color tracks idle, focus, running and queued states" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-border-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-border-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);

    const focused_border = "\x1b[38;2;110;139;255m ╭"; // accent
    const idle_border = "\x1b[38;2;68;71;78m ╭"; // dim gray
    const running_border = "\x1b[38;2;229;164;67m ╭"; // amber
    const queued_border = "\x1b[38;2;76;195;138m ╭"; // green, distinct from the other states

    const first_chunk = try sseDeltaEvent(a, "working");
    const tool_call = try callSse(a, "bash", "{\"command\":\"printf tool-ran\",\"description\":\"run border test tool\"}", "call_b");
    const final_reply = try replySse(a, "border done");
    const replies = [_]PacedReply{
        .{ .chunks = &.{ first_chunk, tool_call } },
        .{ .chunks = &.{final_reply} },
    };
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var released = std.atomic.Value(bool).init(false);
    var ctx = PacedServer{ .io = io, .a = std.testing.allocator, .replies = &replies, .release = &released, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, PacedServer.run, .{&ctx});
    var group_done = false;
    defer if (!group_done) {
        _ = group.cancel(io);
    };
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    const cfg = try std.fmt.allocPrint(a, "{{\"model\":\"fake-model\",\"api_base\":\"{s}\",\"auth\":\"none\"}}\n", .{api});
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg, null);

    var pty = try spawnPtyTuiEnv(a, home, work, &.{}, &[_][2][]const u8{
        .{ "COLORTERM", "truecolor" },
        .{ "NO_COLOR", "" },
        .{ "COLORFGBG", "15;0" },
    });
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    // The focused idle composer has the accent border and the prompt asks for focus reports.
    try ptyExpect(pty.master, &buf, a, focused_border, mark, 5000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "\x1b[?1004h") != null);

    // Leaving the terminal dims the border to gray; returning restores the accent.
    mark = buf.items.len;
    ptySend(pty.master, "\x1b[O");
    try ptyExpect(pty.master, &buf, a, idle_border, mark, 5000);
    const dim_frame = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, dim_frame, idle_border) != null);
    try std.testing.expect(std.mem.indexOf(u8, dim_frame, focused_border) == null);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b[I");
    try ptyExpect(pty.master, &buf, a, focused_border, mark, 5000);

    // A running turn paints the composer border amber.
    mark = buf.items.len;
    ptySend(pty.master, "start work\r");
    try ptyExpect(pty.master, &buf, a, running_border, mark, 5000);
    try ptyExpect(pty.master, &buf, a, "Write to the model; it reads this before its next step", mark, 5000);

    // Queueing a message turns the border to the distinct queued colour; taking it back
    // returns the running amber.
    mark = buf.items.len;
    ptySend(pty.master, "queued note\r");
    try ptyExpect(pty.master, &buf, a, "at the next step", mark, 5000);
    const queued_frame = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, queued_frame, queued_border) != null);
    try std.testing.expect(std.mem.indexOf(u8, queued_frame, running_border) == null);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b[A");
    try ptyExpect(pty.master, &buf, a, "› queued note", mark, 5000);
    const retrieved_frame = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, retrieved_frame, running_border) != null);
    try std.testing.expect(std.mem.indexOf(u8, retrieved_frame, queued_border) == null);
    // Queue it again (clearing the composer for the eventual /quit) before letting the turn end.
    mark = buf.items.len;
    ptySend(pty.master, "\r");
    try ptyExpect(pty.master, &buf, a, "at the next step", mark, 5000);

    // Finishing the turn returns the focused idle composer to the accent border; exiting
    // disables focus reporting.
    mark = buf.items.len;
    released.store(true, .release);
    try ptyExpect(pty.master, &buf, a, "border done", mark, 10000);
    const idle_mark = buf.items.len;
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", idle_mark, 5000);
    try ptyExpect(pty.master, &buf, a, focused_border, idle_mark, 5000);
    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "\x1b[?1004l") != null);
    try group.await(io);
    group_done = true;
}

test "interactive TUI footer keeps the workspace root across shell directory changes" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tuiws-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tuiws-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);
    const initial = lastSyncFrame(buf.items, 0);
    try std.testing.expect(std.mem.indexOf(u8, initial, work) != null);

    // A shell command that changes directory only affects its own sub-shell; the persistent footer
    // continues to report the configured session workspace afterwards.
    mark = buf.items.len;
    ptySend(pty.master, "!cd /tmp && pwd\r");
    try ptyExpect(pty.master, &buf, a, "  /tmp", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "Ask anything", mark, 5000);
    const after_shell = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, after_shell, work) != null);

    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "interactive TUI startup header shows wordmark, workspace, git state, model and token limit" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-hdr-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-hdr-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);

    switch (tk.gitutil.ok(io, a, work, &.{ "init", "-q", "-b", "main" }, 4096)) {
        .ok => {},
        .err => return error.SkipZigTest,
    }
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, "dirty.txt" }), "changed\n", null);
    const cfg = "{\"model\":\"header-model\",\"api_base\":\"http://127.0.0.1:9\",\"auth\":\"none\",\"reasoning_effort\":\"max\",\"context_window\":100000}\n";
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg, null);

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    const mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    // The header is printed once into scrollback before the live composer box.
    const header = buf.items;
    try std.testing.expect(std.mem.indexOf(u8, header, "┌──┐ │  │ ┌──┐ │  │ ┌──┐") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "v0.2.3") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, work) != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "main · dirty") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "header-model") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "max 100,000 tokens") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "╭") != null);
    const version_at = std.mem.indexOf(u8, header, "v0.2.3") orelse return error.TestUnexpectedResult;
    const box_at = std.mem.indexOf(u8, header, "╭") orelse return error.TestUnexpectedResult;
    try std.testing.expect(version_at < box_at);
    // No heavy outer border wraps the header.
    const above_box = header[0..box_at];
    try std.testing.expect(std.mem.indexOf(u8, above_box, "╔") == null);
    try std.testing.expect(std.mem.indexOf(u8, above_box, "║") == null);

    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "interactive TUI @ shows project file/folder completion drop-down" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tui6-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-tui6-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    for ([_][]const u8{
        "src/main.rs",       "src/tui/mod.rs", "README.md",
        "docs/读我.md",
        "node_modules/x.js", "build/out.txt",  ".hidden/secret.txt",
    }) |rel| {
        try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, rel }), "", null);
    }

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    mark = buf.items.len;
    ptySend(pty.master, "@");
    try ptyExpect(pty.master, &buf, a, "README.md", mark, 5000);
    const all_frame = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, all_frame, "src/") != null);
    try std.testing.expect(std.mem.indexOf(u8, all_frame, "src/main.rs") != null);
    try std.testing.expect(std.mem.indexOf(u8, all_frame, "docs/读我.md") != null);
    try std.testing.expect(std.mem.indexOf(u8, all_frame, "folder") != null);
    // Hidden, dependency and build trees are not offered.
    try std.testing.expect(std.mem.indexOf(u8, all_frame, "node_modules") == null);
    try std.testing.expect(std.mem.indexOf(u8, all_frame, "x.js") == null);
    try std.testing.expect(std.mem.indexOf(u8, all_frame, "build/") == null);
    try std.testing.expect(std.mem.indexOf(u8, all_frame, "secret.txt") == null);

    // Typing filters the dropdown as the query grows.
    mark = buf.items.len;
    ptySend(pty.master, "sr");
    try ptyExpect(pty.master, &buf, a, "src/main.rs", mark, 5000);
    const filtered_frame = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, filtered_frame, "src/main.rs") != null);
    try std.testing.expect(std.mem.indexOf(u8, filtered_frame, "src/tui/") != null);
    try std.testing.expect(std.mem.indexOf(u8, filtered_frame, "README.md") == null);

    // Tab accepts the folder, keeps the menu open and drills into its contents.
    mark = buf.items.len;
    ptySend(pty.master, "\t");
    try ptyExpect(pty.master, &buf, a, "src/tui/", mark, 5000);
    const folder_frame = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, folder_frame, "@src/") != null);
    try std.testing.expect(std.mem.indexOf(u8, folder_frame, "src/tui/mod.rs") != null);

    // Another folder Tab, then a file Tab inserts the path plus a space and closes the menu.
    mark = buf.items.len;
    ptySend(pty.master, "\t");
    try ptyExpect(pty.master, &buf, a, "src/tui/mod.rs", mark, 5000);
    const nested_frame = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, nested_frame, "@src/tui/") != null);

    mark = buf.items.len;
    ptySend(pty.master, "\t");
    try ptyExpect(pty.master, &buf, a, "› @src/tui/mod.rs ", mark, 5000);
    const done_frame = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, done_frame, "› @src/tui/mod.rs ") != null);
    try std.testing.expect(std.mem.indexOf(u8, done_frame, "❯") == null);
    try std.testing.expect(std.mem.indexOf(u8, done_frame, "╭") != null);

    // An @ inside another word does not open the file dropdown.
    ptySend(pty.master, "\x03");
    try ptyExpect(pty.master, &buf, a, "Ask anything · / commands · @ files", mark, 5000);
    mark = buf.items.len;
    ptySend(pty.master, "user@example.com");
    try ptyExpect(pty.master, &buf, a, "› user@example.com", mark, 5000);
    const email_frame = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, email_frame, "README.md") == null);
    try std.testing.expect(std.mem.indexOf(u8, email_frame, "❯") == null);

    ptySend(pty.master, "\x03");
    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "interactive TUI keyboard shortcuts match reference" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-keys-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-keys-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    const editor_script = try std.fs.path.join(a, &.{ home, "editor.sh" });
    try tk.fsutil.writeFile(io, a, editor_script, "#!/bin/sh\nprintf 'edited by editor\\n' > \"$1\"\n", 0o755);

    var pty = try spawnPtyTuiEnv(a, home, work, &.{}, &[_][2][]const u8{.{ "VISUAL", editor_script }});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    // Ctrl-R with nothing sent flashes instead of opening an empty picker.
    mark = buf.items.len;
    ptySend(pty.master, "\x12");
    try ptyExpect(pty.master, &buf, a, "Nothing sent yet", mark, 3000);

    // ? toggles the shortcut panel; Esc closes it without arming a clear.
    mark = buf.items.len;
    ptySend(pty.master, "?");
    try ptyExpect(pty.master, &buf, a, "alt+enter", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "new line", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "ctrl+o", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "ctrl+z", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "\\ enter", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b");
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", mark, 3000);

    // Alt-Enter and Ctrl-J insert new lines; Ctrl-C clears the multi-line draft.
    mark = buf.items.len;
    ptySend(pty.master, "alpha");
    try ptyExpect(pty.master, &buf, a, "alpha", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b\rbeta");
    try ptyExpect(pty.master, &buf, a, "beta", mark, 3000);
    {
        const frame = try lastFrame(a, buf.items, mark);
        try std.testing.expect(std.mem.indexOf(u8, frame, "alpha") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "beta") != null);
    }
    mark = buf.items.len;
    ptySend(pty.master, "\x0agamma");
    try ptyExpect(pty.master, &buf, a, "gamma", mark, 3000);
    {
        const frame = try lastFrame(a, buf.items, mark);
        try std.testing.expect(std.mem.indexOf(u8, frame, "beta") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "gamma") != null);
    }
    mark = buf.items.len;
    ptySend(pty.master, "\x03");
    try ptyExpect(pty.master, &buf, a, "Cleared · ↑ brings it back", mark, 3000);

    // A trailing backslash continues the line instead of submitting.
    mark = buf.items.len;
    ptySend(pty.master, "one\\");
    ptySend(pty.master, "\r");
    ptySend(pty.master, "two");
    try ptyExpect(pty.master, &buf, a, "two", mark, 3000);
    {
        const frame = try lastFrame(a, buf.items, mark);
        try std.testing.expect(std.mem.indexOf(u8, frame, "one") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "two") != null);
    }
    ptySend(pty.master, "\x03");

    // Ctrl-D deletes at the cursor; double Esc clears and history recalls the draft.
    mark = buf.items.len;
    ptySend(pty.master, "ab\x1b[D\x04");
    try ptyExpect(pty.master, &buf, a, "a", mark, 3000);
    ptySend(pty.master, "\x03");
    mark = buf.items.len;
    ptySend(pty.master, "draft text");
    try ptyExpect(pty.master, &buf, a, "draft text", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b");
    try ptyExpect(pty.master, &buf, a, "Esc again to clear the input", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b");
    try ptyExpect(pty.master, &buf, a, "Cleared · ↑ brings it back", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b[A");
    try ptyExpect(pty.master, &buf, a, "› draft text", mark, 3000);
    ptySend(pty.master, "\x03");

    // Ctrl-G edits the message in $VISUAL.
    mark = buf.items.len;
    ptySend(pty.master, "\x07");
    try ptyExpect(pty.master, &buf, a, "edited by editor", mark, 5000);
    ptySend(pty.master, "\x03");

    // Alt-P opens the model picker; Esc cancels back to the prompt.
    mark = buf.items.len;
    ptySend(pty.master, "\x1bp");
    try ptyExpect(pty.master, &buf, a, "Choose a model", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b");
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", mark, 3000);

    // Ctrl-L redraws the idle region.
    mark = buf.items.len;
    ptySend(pty.master, "\x0c");
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", mark, 3000);

    // ! runs a shell command and shares it; !! keeps the output private.
    mark = buf.items.len;
    ptySend(pty.master, "!printf 'shell-hello\\n'\r");
    try ptyExpect(pty.master, &buf, a, "shell-hello", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "The model will see this output with your next message", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", mark, 5000);
    mark = buf.items.len;
    ptySend(pty.master, "!!printf 'private-hello\\n'\r");
    try ptyExpect(pty.master, &buf, a, "private-hello", mark, 5000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "The model will see") == null);
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", mark, 5000);

    // Ctrl-C on an empty input asks for a second press, then quits.
    mark = buf.items.len;
    ptySend(pty.master, "\x03");
    try ptyExpect(pty.master, &buf, a, "Press Ctrl-C again to quit", mark, 3000);
    ptySend(pty.master, "\x03");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "interactive TUI /new and /resume switch project sessions with keyboard picker" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-newres-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    tk.env.test_home_override = home;
    defer tk.env.test_home_override = null;
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-newres-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    const other = try std.fmt.allocPrint(a, "/tmp/zhand-conf-newres-other-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, other);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    tk.fsutil.makePath(io, other);

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(a);
    var before: std.ArrayList([]const u8) = .empty;
    defer before.deinit(a);
    var before2: std.ArrayList([]const u8) = .empty;
    defer before2.deinit(a);

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    // No earlier sessions in this folder yet.
    mark = buf.items.len;
    ptySend(pty.master, "/resume\r");
    try ptyExpect(pty.master, &buf, a, "No earlier sessions in this folder", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "› ", mark, 3000);

    // /new creates a fresh session with a unique ID, clears the terminal and prints it.
    mark = buf.items.len;
    ptySend(pty.master, "/new\r");
    try ptyExpect(pty.master, &buf, a, "New session ", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "› ", mark, 3000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "\x1b[2J\x1b[3J\x1b[H") != null);
    try listSessionNames(a, io, home, &names);
    try std.testing.expectEqual(@as(usize, 2), names.items.len);
    var new_id: []const u8 = "";
    for (names.items) |n| {
        const b = tk.fsutil.readJson(io, a, try std.fs.path.join(a, &.{ home, "sessions", n, "session.json" })) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(n, JS.string(b, "id") orelse "");
        if (std.mem.indexOf(u8, buf.items[mark..], n) != null) new_id = n;
    }
    try std.testing.expect(new_id.len > 0);

    // /clear is the reference alias for /new.
    try before.appendSlice(a, names.items);
    mark = buf.items.len;
    ptySend(pty.master, "/clear\r");
    try ptyExpect(pty.master, &buf, a, "New session ", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "› ", mark, 3000);
    try listSessionNames(a, io, home, &names);
    try std.testing.expectEqual(@as(usize, 3), names.items.len);
    for (names.items) |n| {
        if (std.mem.indexOf(u8, buf.items[mark..], n) != null) try std.testing.expect(!std.mem.eql(u8, n, new_id));
    }

    // Seed two earlier sessions in this folder (newest second) and one in another folder.
    const s_first = try makeSession(io, a, work, "First session", 100, 1);
    const s_second = try makeSession(io, a, work, "Second session", 200, 704);
    _ = try makeSession(io, a, other, "Other project", 900, 3);
    try writeJournal(io, a, s_first, "{\"kind\":\"user\",\"text\":\"first restored prompt\"}\n{\"kind\":\"assistant\",\"text\":\"first restored reply\"}\n");
    try writeJournal(io, a, s_second, "{\"kind\":\"user\",\"text\":\"second restored prompt\"}\n{\"kind\":\"assistant\",\"text\":\"second restored reply\"}\n");

    // /resume lists only this folder's earlier sessions, newest first, with ID/age/calls details.
    mark = buf.items.len;
    ptySend(pty.master, "/resume\r");
    try ptyExpect(pty.master, &buf, a, "Resume a session", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "Second session", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "First session", mark, 3000);
    try ptyExpect(pty.master, &buf, a, std.fs.path.basename(s_second), mark, 3000);
    try ptyExpect(pty.master, &buf, a, "704 calls", mark, 3000);
    try ptyExpect(pty.master, &buf, a, std.fs.path.basename(s_first), mark, 3000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "Other project") == null);
    // Keyboard navigation: Down selects the second row, Enter switches to it.
    mark = buf.items.len;
    ptySend(pty.master, "\x1b[B\r");
    try ptyExpect(pty.master, &buf, a, "Resumed ", mark, 5000);
    const resumed_first = try std.fmt.allocPrint(a, "Resumed {s}", .{std.fs.path.basename(s_first)});
    try ptyExpect(pty.master, &buf, a, resumed_first, mark, 3000);
    try ptyExpect(pty.master, &buf, a, "first restored prompt", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "first restored reply", mark, 3000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "\x1b[2J\x1b[3J\x1b[H") != null);
    try ptyExpect(pty.master, &buf, a, "› ", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "/session\r");
    try ptyExpect(pty.master, &buf, a, s_first, mark, 3000);

    // The current session is excluded; Esc cancels, Enter resumes the remaining session.
    mark = buf.items.len;
    ptySend(pty.master, "/resume\r");
    try ptyExpect(pty.master, &buf, a, "Resume a session", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "Second session", mark, 3000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "First session") == null);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b");
    try ptyExpect(pty.master, &buf, a, "› ", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "/resume\r");
    try ptyExpect(pty.master, &buf, a, "Resume a session", mark, 3000);
    ptySend(pty.master, "\r");
    const resumed_second = try std.fmt.allocPrint(a, "Resumed {s}", .{std.fs.path.basename(s_second)});
    try ptyExpect(pty.master, &buf, a, resumed_second, mark, 5000);
    try ptyExpect(pty.master, &buf, a, "second restored prompt", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "second restored reply", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "› ", mark, 3000);

    mark = buf.items.len;
    ptySend(pty.master, "/quit\r");
    const saved_second = try std.fmt.allocPrint(a, "Session saved · zhand -c resumes it here (or --resume {s})", .{std.fs.path.basename(s_second)});
    try ptyExpect(pty.master, &buf, a, saved_second, mark, 3000);
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "interactive TUI --resume ID and -c open the selected project session" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-clires-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    tk.env.test_home_override = home;
    defer tk.env.test_home_override = null;
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-clires-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    const other = try std.fmt.allocPrint(a, "/tmp/zhand-conf-clires-other-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, other);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    tk.fsutil.makePath(io, other);
    const s_old = try makeSession(io, a, work, "Old session", 100, 1);
    const s_new = try makeSession(io, a, work, "New session", 200, 2);
    _ = try makeSession(io, a, other, "Other project", 900, 3);
    try writeJournal(io, a, s_old, "{\"kind\":\"user\",\"text\":\"old restored prompt\"}\n{\"kind\":\"assistant\",\"text\":\"old restored reply\"}\n");
    try writeJournal(io, a, s_new, "{\"kind\":\"user\",\"text\":\"new restored prompt\"}\n{\"kind\":\"assistant\",\"text\":\"new restored reply\"}\n");

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);

    // --resume <session_id> opens that exact session even though another one is newer,
    // and replays its history above the prompt.
    var pty = try spawnPtyTui(a, home, work, &.{ "--resume", std.fs.path.basename(s_old) });
    defer pty.cleanup();
    try ptyExpect(pty.master, &buf, a, "› ", 0, 5000);
    try ptyExpect(pty.master, &buf, a, "old restored prompt", 0, 3000);
    try ptyExpect(pty.master, &buf, a, "old restored reply", 0, 3000);
    var mark: usize = buf.items.len;
    ptySend(pty.master, "/session\r");
    try ptyExpect(pty.master, &buf, a, s_old, mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "/quit\r");
    const saved_old = try std.fmt.allocPrint(a, "Session saved · zhand -c resumes it here (or --resume {s})", .{std.fs.path.basename(s_old)});
    try ptyExpect(pty.master, &buf, a, saved_old, mark, 3000);
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);

    // -c opens the most recently active session in this folder (Other project is elsewhere),
    // replaying that session's history.
    var pty2 = try spawnPtyTui(a, home, work, &.{"-c"});
    defer pty2.cleanup();
    try ptyExpect(pty2.master, &buf, a, "› ", mark, 5000);
    try ptyExpect(pty2.master, &buf, a, "new restored prompt", mark, 3000);
    try ptyExpect(pty2.master, &buf, a, "new restored reply", mark, 3000);
    mark = buf.items.len;
    ptySend(pty2.master, "/session\r");
    try ptyExpect(pty2.master, &buf, a, s_new, mark, 3000);
    mark = buf.items.len;
    ptySend(pty2.master, "/quit\r");
    const saved_new = try std.fmt.allocPrint(a, "Session saved · zhand -c resumes it here (or --resume {s})", .{std.fs.path.basename(s_new)});
    try ptyExpect(pty2.master, &buf, a, saved_new, mark, 3000);
    const code2 = try ptyWaitExit(pty2.pid, pty2.master, &buf, a, 5000);
    pty2.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code2);
}

test "interactive TUI /resume ID restores history immediately and reports unknown IDs" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-resid-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    tk.env.test_home_override = home;
    defer tk.env.test_home_override = null;
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-resid-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    const s_first = try makeSession(io, a, work, "Alpha session", 100, 1);
    _ = try makeSession(io, a, work, "Beta session", 200, 2);
    try writeJournal(io, a, s_first, "{\"kind\":\"user\",\"text\":\"direct-resume-question\"}\n{\"kind\":\"assistant\",\"text\":\"direct-resume-answer\"}\n");

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try ptyExpect(pty.master, &buf, a, "› ", 0, 5000);

    // /resume <session_id> switches directly (no picker), clears the screen and replays history.
    var mark = buf.items.len;
    const cmd = try std.fmt.allocPrint(a, "/resume {s}\r", .{std.fs.path.basename(s_first)});
    ptySend(pty.master, cmd);
    const resumed = try std.fmt.allocPrint(a, "Resumed {s}", .{std.fs.path.basename(s_first)});
    try ptyExpect(pty.master, &buf, a, resumed, mark, 5000);
    try ptyExpect(pty.master, &buf, a, "direct-resume-question", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "direct-resume-answer", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "› ", mark, 3000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "\x1b[2J\x1b[3J\x1b[H") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "Resume a session") == null);

    // Unknown or ambiguous IDs report an error and keep the composer ready.
    mark = buf.items.len;
    ptySend(pty.master, "/resume no-such-session-id\r");
    try ptyExpect(pty.master, &buf, a, "No single session matches", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "› ", mark, 3000);

    // /new clears the screen and starts an empty session without replaying old history.
    mark = buf.items.len;
    ptySend(pty.master, "/new\r");
    try ptyExpect(pty.master, &buf, a, "New session ", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "› ", mark, 3000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "\x1b[2J\x1b[3J\x1b[H") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "direct-resume-question") == null);

    mark = buf.items.len;
    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "headless -c and --resume continue the selected session and invalid IDs fail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-headres-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    tk.env.test_home_override = home;
    defer tk.env.test_home_override = null;
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-headres-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);

    const sse1 = try replySse(a, "hello there");
    const sse2 = try replySse(a, "second reply");
    const sse3 = try replySse(a, "third reply");
    const responses = [_][]const u8{ sse1, sse2, sse3 };
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var ctx = FakeServer{ .io = io, .a = std.testing.allocator, .responses = &responses, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, FakeServer.run, .{&ctx});
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});

    // First turn creates a session in work and configures its endpoint/model.
    const first = try runCli(a, io, home, work, &.{ "-p", "say hi", "--api-base", api, "--model", "fake-model" });
    try std.testing.expectEqual(@as(u8, 0), first.rc);
    try std.testing.expectEqualStrings("hello there\n", first.stdout);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(a);
    try listSessionNames(a, io, home, &names);
    try std.testing.expectEqual(@as(usize, 1), names.items.len);
    const sid = names.items[0];

    // -c continues the most recent session in this directory with its prior transcript.
    const second = try runCli(a, io, home, work, &.{ "-c", "-p", "again" });
    try std.testing.expectEqual(@as(u8, 0), second.rc);
    try std.testing.expectEqualStrings("second reply\n", second.stdout);

    // --resume <session_id> selects the session directly.
    const third = try runCli(a, io, home, work, &.{ "--resume", sid, "-p", "third" });
    try std.testing.expectEqual(@as(u8, 0), third.rc);
    try std.testing.expectEqualStrings("third reply\n", third.stdout);
    try group.await(io);
    try std.testing.expectEqual(@as(usize, 3), ctx.requests.items.len);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[0], "say hi") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[1], "hello there") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[1], "again") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[2], "second reply") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[2], "third") != null);

    const bad = try runCli(a, io, home, work, &.{ "--resume", "no-such-session", "-p", "hi" });
    try std.testing.expectEqual(@as(u8, 2), bad.rc);
    try std.testing.expect(std.mem.indexOf(u8, bad.stderr, "No single session matches 'no-such-session'") != null);
}

test "interactive TUI pastes clipboard images and copies replies and images" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-clip-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-clip-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    const bin = try std.fmt.allocPrint(a, "/tmp/zhand-conf-clip-bin-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, bin);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    tk.fsutil.makePath(io, bin);

    const png = "\x89PNG\r\n\x1a\nclipboard-pty-image";
    const img_path = try std.fs.path.join(a, &.{ work, "source.png" });
    try tk.fsutil.writeFile(io, a, img_path, png, 0o600);
    const other_png = "\x89PNG\r\n\x1a\nother-pty-image";
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, "other.png" }), other_png, 0o600);
    const copyout = try std.fs.path.join(a, &.{ home, "clipboard.out" });

    const paste_script = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\if [ "$1" = "--list-types" ]; then printf 'image/png\n'; exit 0; fi
        \\if [ "$1" = "--type" ] && [ "$2" = "image/png" ]; then /bin/cat '{s}'; exit 0; fi
        \\exit 1
    , .{img_path});
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ bin, "wl-paste" }), paste_script, 0o755);
    const copy_script = try std.fmt.allocPrint(a, "#!/bin/sh\n/bin/cat > '{s}'\n", .{copyout});
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ bin, "wl-copy" }), copy_script, 0o755);

    const sse = try replySse(a, "clipboard reply");
    const responses = [_][]const u8{sse};
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var ctx = FakeServer{ .io = io, .a = std.testing.allocator, .responses = &responses, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, FakeServer.run, .{&ctx});
    var group_done = false;
    defer if (!group_done) {
        _ = group.cancel(io);
    };
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    const cfg = try std.fmt.allocPrint(a, "{{\"model\":\"fake-model\",\"api_base\":\"{s}\",\"auth\":\"none\"}}\n", .{api});
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg, null);

    var pty = try spawnPtyTuiEnv(a, home, work, &.{}, &[_][2][]const u8{
        .{ "PATH", bin },
        .{ "WAYLAND_DISPLAY", "wayland-test" },
        .{ "SSH_CONNECTION", "" },
    });
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    // Ctrl-V reads image/png from the clipboard and inserts an [Image #N] placeholder.
    mark = buf.items.len;
    ptySend(pty.master, "\x16");
    try ptyExpect(pty.master, &buf, a, "[Image #1]", mark, 5000);
    ptySend(pty.master, "\x03");
    try ptyExpect(pty.master, &buf, a, "Cleared", mark, 3000);

    // /copy image copies the pending image through wl-copy.
    tk.fsutil.removeFile(io, copyout);
    mark = buf.items.len;
    ptySend(pty.master, "/copy image\r");
    try ptyExpect(pty.master, &buf, a, "Copied the image to the clipboard.", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "[1 image]", mark, 3000);
    {
        const copied = tk.fsutil.readFileNoLimit(io, a, copyout) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(png, copied);
    }

    // Sending the placeholder attaches the image part; the stored history drops the token.
    mark = buf.items.len;
    ptySend(pty.master, "[Image #1] look\r");
    try ptyExpect(pty.master, &buf, a, "clipboard reply", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", mark, 10000);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b[A");
    try ptyExpect(pty.master, &buf, a, "› look", mark, 3000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "[Image #1]") == null);
    ptySend(pty.master, "\x03");
    try ptyExpect(pty.master, &buf, a, "Cleared", mark, 3000);

    // /copy copies the model's last reply text.
    tk.fsutil.removeFile(io, copyout);
    mark = buf.items.len;
    ptySend(pty.master, "/copy\r");
    try ptyExpect(pty.master, &buf, a, "Copied the model's last reply", mark, 5000);
    {
        const copied = tk.fsutil.readFileNoLimit(io, a, copyout) orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, copied, "clipboard reply") != null);
    }

    // With no pending attachment, /copy image takes the latest transcript image.
    tk.fsutil.removeFile(io, copyout);
    mark = buf.items.len;
    ptySend(pty.master, "/copy image\r");
    try ptyExpect(pty.master, &buf, a, "Copied the image to the clipboard.", mark, 5000);
    {
        const copied = tk.fsutil.readFileNoLimit(io, a, copyout) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(png, copied);
    }

    // /copy image PATH copies a named file.
    tk.fsutil.removeFile(io, copyout);
    mark = buf.items.len;
    ptySend(pty.master, "/copy image other.png\r");
    try ptyExpect(pty.master, &buf, a, "Copied the image to the clipboard.", mark, 5000);
    {
        const copied = tk.fsutil.readFileNoLimit(io, a, copyout) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(other_png, copied);
    }

    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
    try group.await(io);
    group_done = true;
    try std.testing.expectEqual(@as(usize, 1), ctx.requests.items.len);
    const req = ctx.requests.items[0];
    try std.testing.expect(std.mem.indexOf(u8, req, "input_image") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "data:image/png;base64,") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "look") != null);

    // No image on the clipboard (only text) flashes a message and inserts nothing.
    const bin2 = try std.fmt.allocPrint(a, "/tmp/zhand-conf-clip-bin2-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, bin2);
    tk.fsutil.makePath(io, bin2);
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ bin2, "wl-paste" }), "#!/bin/sh\nif [ \"$1\" = \"--list-types\" ]; then printf 'text/plain\\n'; exit 0; fi\nexit 1\n", 0o755);
    var pty2 = try spawnPtyTuiEnv(a, home, work, &.{}, &[_][2][]const u8{
        .{ "PATH", bin2 },
        .{ "WAYLAND_DISPLAY", "wayland-test" },
    });
    defer pty2.cleanup();
    var buf2: std.ArrayList(u8) = .empty;
    defer buf2.deinit(a);
    var mark2: usize = 0;
    try ptyExpect(pty2.master, &buf2, a, "› ", mark2, 5000);
    mark2 = buf2.items.len;
    ptySend(pty2.master, "\x16");
    try ptyExpect(pty2.master, &buf2, a, "No image on the clipboard", mark2, 5000);
    try std.testing.expect(std.mem.indexOf(u8, buf2.items[mark2..], "[Image #") == null);
    ptySend(pty2.master, "/quit\r");
    const code2 = try ptyWaitExit(pty2.pid, pty2.master, &buf2, a, 5000);
    pty2.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code2);
}

test "interactive TUI holds clipboard images pasted while busy until the next message" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-clipq-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-clipq-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    const bin = try std.fmt.allocPrint(a, "/tmp/zhand-conf-clipq-bin-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, bin);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    tk.fsutil.makePath(io, bin);

    const png = "\x89PNG\r\n\x1a\nbusy-clip-image";
    const img_path = try std.fs.path.join(a, &.{ work, "busy.png" });
    try tk.fsutil.writeFile(io, a, img_path, png, 0o600);
    const paste_script = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\if [ "$1" = "--list-types" ]; then printf 'image/png\n'; exit 0; fi
        \\if [ "$1" = "--type" ] && [ "$2" = "image/png" ]; then /bin/cat '{s}'; exit 0; fi
        \\exit 1
    , .{img_path});
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ bin, "wl-paste" }), paste_script, 0o755);

    const first_chunk = try sseDeltaEvent(a, "working");
    const first_reply = try replySse(a, "first done");
    const second_reply = try replySse(a, "second done");
    const replies = [_]PacedReply{
        .{ .chunks = &.{ first_chunk, first_reply } },
        .{ .chunks = &.{second_reply} },
    };
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var released = std.atomic.Value(bool).init(false);
    var ctx = PacedServer{ .io = io, .a = std.testing.allocator, .replies = &replies, .release = &released, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, PacedServer.run, .{&ctx});
    var group_done = false;
    defer if (!group_done) {
        _ = group.cancel(io);
    };
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    const cfg = try std.fmt.allocPrint(a, "{{\"model\":\"fake-model\",\"api_base\":\"{s}\",\"auth\":\"none\"}}\n", .{api});
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg, null);

    var pty = try spawnPtyTuiEnv(a, home, work, &.{}, &[_][2][]const u8{
        .{ "PATH", bin },
        .{ "WAYLAND_DISPLAY", "wayland-test" },
    });
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    mark = buf.items.len;
    ptySend(pty.master, "start\r");
    try ptyExpect(pty.master, &buf, a, "Write to the model; it reads this before its next step", mark, 5000);

    // Ctrl-V works in the live composer; Enter refuses to queue an image message and keeps it.
    mark = buf.items.len;
    ptySend(pty.master, "\x16");
    try ptyExpect(pty.master, &buf, a, "[Image #1]", mark, 5000);
    mark = buf.items.len;
    ptySend(pty.master, "\r");
    try ptyExpect(pty.master, &buf, a, "Images go with a new message", mark, 3000);
    const held_frame = lastSyncFrame(buf.items, mark);
    try std.testing.expect(std.mem.indexOf(u8, held_frame, "[Image #1]") != null);

    // When the turn ends the draft (and its image) returns to the idle prompt.
    mark = buf.items.len;
    released.store(true, .release);
    try ptyExpect(pty.master, &buf, a, "first done", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "[Image #1]", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", mark, 5000);

    // Enter sends the held image with the next message.
    mark = buf.items.len;
    ptySend(pty.master, "\r");
    try ptyExpect(pty.master, &buf, a, "second done", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", mark, 5000);
    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
    try group.await(io);
    group_done = true;
    try std.testing.expectEqual(@as(usize, 2), ctx.requests.items.len);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[1], "input_image") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[1], "data:image/png;base64,") != null);
}

test "interactive TUI persists and shares prompt history across folders" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-hist-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work_a = try std.fmt.allocPrint(a, "/tmp/zhand-conf-hist-a-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work_a);
    const work_b = try std.fmt.allocPrint(a, "/tmp/zhand-conf-hist-b-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work_b);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work_a);
    tk.fsutil.makePath(io, work_b);
    const cwd_a = tk.fsutil.canonicalize(io, a, work_a);
    const cwd_b = tk.fsutil.canonicalize(io, a, work_b);
    const history_path = try std.fs.path.join(a, &.{ home, "history" });
    const seeded = try std.fmt.allocPrint(a, "\n# 2026-01-02 03:04:05.000000 · /other/folder\n+shared elsewhere\n\n# 2026-01-02 03:04:06.000000 · {s}\n+from folder b\n", .{cwd_b});
    try tk.fsutil.writeFile(io, a, history_path, seeded, null);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;

    var pty = try spawnPtyTui(a, home, work_a, &.{});
    defer pty.cleanup();
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);
    mark = buf.items.len;
    ptySend(pty.master, "\x1b[A");
    try ptyExpect(pty.master, &buf, a, "› from folder b", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "\x03");
    try ptyExpect(pty.master, &buf, a, "Cleared", mark, 3000);
    mark = buf.items.len;
    ptySend(pty.master, "/status\r");
    try ptyExpect(pty.master, &buf, a, "[harness] turn 0", mark, 5000);
    ptySend(pty.master, "\x04");
    var code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);

    const written = tk.fsutil.readFileNoLimit(io, a, history_path) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, written, seeded));
    const appended = written[seeded.len..];
    try std.testing.expect(std.mem.startsWith(u8, appended, "\n# 20"));
    const status_tail = try std.fmt.allocPrint(a, " · {s}\n+/status\n", .{cwd_a});
    try std.testing.expect(std.mem.endsWith(u8, appended, status_tail));

    // A second process in another folder loads the shared file with that folder's entries last.
    var pty2 = try spawnPtyTui(a, home, work_b, &.{});
    defer pty2.cleanup();
    mark = buf.items.len;
    try ptyExpect(pty2.master, &buf, a, "› ", mark, 5000);
    mark = buf.items.len;
    ptySend(pty2.master, "\x1b[A");
    try ptyExpect(pty2.master, &buf, a, "› from folder b", mark, 3000);
    mark = buf.items.len;
    ptySend(pty2.master, "\x1b[A");
    try ptyExpect(pty2.master, &buf, a, "› /status", mark, 3000);
    ptySend(pty2.master, "\x03\x04");
    code = try ptyWaitExit(pty2.pid, pty2.master, &buf, a, 5000);
    pty2.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "interactive TUI uses paste placeholders and colors diff tool output" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-diffpaste-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-diffpaste-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);

    var cmd_obj = JS.obj();
    try JS.putStr(a, &cmd_obj, "command", "printf '%s\\n' 'diff --git a/x b/x' '--- a/x' '+++ b/x' '@@ -1 +1 @@' '-old' '+new' ' context'");
    try JS.putStr(a, &cmd_obj, "description", "Print a diff");
    const tool_call = try callSse(a, "bash", try JS.compact(a, cmd_obj), "call_diff");
    const final_reply = try replySse(a, "diff shown");
    const responses = [_][]const u8{ tool_call, final_reply };

    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var ctx = FakeServer{ .io = io, .a = std.testing.allocator, .responses = &responses, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, FakeServer.run, .{&ctx});
    var group_done = false;
    defer if (!group_done) {
        _ = group.cancel(io);
    };
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    const cfg = try std.fmt.allocPrint(a, "{{\"model\":\"fake-model\",\"api_base\":\"{s}\",\"auth\":\"none\"}}\n", .{api});
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg, null);

    var pty = try spawnPtyTuiEnv(a, home, work, &.{}, &[_][2][]const u8{
        .{ "COLORTERM", "truecolor" },
        .{ "NO_COLOR", "" },
    });
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    var paste_body: std.ArrayList(u8) = .empty;
    defer paste_body.deinit(a);
    for (0..21) |i| try paste_body.appendSlice(a, try std.fmt.allocPrint(a, "paste-line-{d:0>2}\n", .{i}));

    // A 21-line bracketed paste collapses to a placeholder; Backspace twice removes the token
    // whole (trailing space first), and a new paste gets the next number.
    mark = buf.items.len;
    ptySend(pty.master, "\x1b[200~");
    ptySend(pty.master, paste_body.items);
    ptySend(pty.master, "\x1b[201~");
    try ptyExpect(pty.master, &buf, a, "[Pasted text #1 +21 lines] ", mark, 5000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "paste-line-20") == null);
    mark = buf.items.len;
    ptySend(pty.master, "\x7f\x7f");
    ptySend(pty.master, "\x1b[200~");
    ptySend(pty.master, paste_body.items);
    ptySend(pty.master, "\x1b[201~");
    try ptyExpect(pty.master, &buf, a, "[Pasted text #2 +21 lines]", mark, 5000);
    mark = buf.items.len;
    ptySend(pty.master, "\r");
    try ptyExpect(pty.master, &buf, a, "Print a diff", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "diff shown", mark, 10000);

    // The model receives the expanded paste, never the placeholder token.
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[0], "[Pasted text #") == null);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[0], "paste-line-00") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[0], "paste-line-20") != null);
    const history_path = try std.fs.path.join(a, &.{ home, "history" });
    const history_text = tk.fsutil.readFile(io, a, history_path, 65536) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, history_text, "+paste-line-20\n") != null);

    // Ctrl-O expands the folded diff with header, hunk, addition and deletion colors.
    mark = buf.items.len;
    ptySend(pty.master, "\x0f");
    try ptyExpect(pty.master, &buf, a, "\x1b[1mdiff --git a/x b/x", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "\x1b[38;2;110;139;255m@@ -1 +1 @@", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "\x1b[38;2;255;107;94m-old", mark, 5000);
    try ptyExpect(pty.master, &buf, a, "\x1b[38;2;76;195;138m+new", mark, 5000);

    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
    try group.await(io);
    group_done = true;
    try std.testing.expectEqual(@as(usize, 2), ctx.requests.items.len);
}

test "interactive TUI turn-end shows worked closure, 85% context warning and post_turn hook" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-turnend-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-turnend-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    const hook_log = try std.fs.path.join(a, &.{ work, "post_turn.jsonl" });

    const sse = try std.fmt.allocPrint(a, "{s}{s}", .{
        try sseDeltaEvent(a, "status reply"),
        try sseFinishEventsWithUsage(a, "status reply", 90000, 0, 5),
    });
    const responses = [_][]const u8{sse};
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var ctx = FakeServer{ .io = io, .a = std.testing.allocator, .responses = &responses, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, FakeServer.run, .{&ctx});
    var group_done = false;
    defer if (!group_done) {
        _ = group.cancel(io);
    };
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    var cfg = JS.obj();
    try JS.putStr(a, &cfg, "model", "fake-model");
    try JS.putStr(a, &cfg, "api_base", api);
    try JS.putStr(a, &cfg, "auth", "none");
    try JS.putInt(a, &cfg, "context_window", 100000);
    var hooks_j = JS.obj();
    var list = JS.arr(a);
    var hook_obj = JS.obj();
    try JS.putStr(a, &hook_obj, "command", try std.fmt.allocPrint(a, "cat >> '{s}'", .{hook_log}));
    try JS.putInt(a, &hook_obj, "timeout_s", 5);
    try list.array.append(hook_obj);
    try JS.put(a, &hooks_j, "post_turn", list);
    try JS.put(a, &cfg, "hooks", hooks_j);
    _ = try tk.fsutil.writeJson(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg);

    var pty = try spawnPtyTuiEnv(a, home, work, &.{}, &[_][2][]const u8{
        .{ "COLORTERM", "truecolor" },
        .{ "NO_COLOR", "" },
    });
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);

    mark = buf.items.len;
    ptySend(pty.master, "status turn\r");
    try ptyExpect(pty.master, &buf, a, "status reply", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "Worked for", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "The context is 90% full.", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "/context lets you", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "do it.", mark, 10000);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "38;2;76;195;138") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "38;2;229;164;67") != null);
    const turn_plain = try stripSgr(a, buf.items[mark..]);
    try std.testing.expect(std.mem.indexOf(u8, turn_plain, "✓ Worked for") != null);

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(a);
    try listSessionNames(a, io, home, &names);
    try std.testing.expectEqual(@as(usize, 1), names.items.len);
    const hook_raw = tk.fsutil.readFile(io, a, hook_log, 8192) orelse return error.TestUnexpectedResult;
    const hook_nl = std.mem.indexOfScalar(u8, hook_raw, '\n') orelse hook_raw.len;
    const hook_line = std.mem.trim(u8, hook_raw[0..hook_nl], " \t\r");
    const hook_ev = try JS.parse(a, hook_line);
    try std.testing.expectEqualStrings("post_turn", JS.string(hook_ev, "event") orelse "");
    try std.testing.expectEqualStrings(names.items[0], JS.string(hook_ev, "session") orelse "");
    try std.testing.expectEqualStrings(work, JS.string(hook_ev, "cwd") orelse "");
    try std.testing.expectEqualStrings("replied", JS.string(hook_ev, "status") orelse "");
    try std.testing.expect(JS.numberField(hook_ev, "elapsed_s") != null);

    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
    try group.await(io);
    group_done = true;
    try std.testing.expectEqual(@as(usize, 1), ctx.requests.items.len);
}

test "interactive TUI interrupted turn shows the reference closure" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("zhand");
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-conf-interrupt-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-conf-interrupt-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);

    const chunks = [_][]const u8{
        try sseDeltaEvent(a, "partial"),
        try sseDeltaEvent(a, " later"),
    };
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var ctx = SlowSseServer{ .io = io, .a = std.testing.allocator, .chunks = &chunks, .delay_ms = 600, .requests = .empty, .srv = srv };
    defer {
        for (ctx.requests.items) |r| std.testing.allocator.free(r);
        ctx.requests.deinit(std.testing.allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, SlowSseServer.run, .{&ctx});
    var group_done = false;
    defer if (!group_done) {
        _ = group.cancel(io);
    };
    const api = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    const cfg = try std.fmt.allocPrint(a, "{{\"model\":\"fake-model\",\"api_base\":\"{s}\",\"auth\":\"none\"}}\n", .{api});
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg, null);

    var pty = try spawnPtyTui(a, home, work, &.{});
    defer pty.cleanup();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var mark: usize = 0;
    try ptyExpect(pty.master, &buf, a, "› ", mark, 5000);
    mark = buf.items.len;
    ptySend(pty.master, "go\r");
    try ptyExpect(pty.master, &buf, a, "partial", mark, 10000);
    ptySend(pty.master, "\x1b");
    try ptyExpect(pty.master, &buf, a, "Interrupted · tell the model what to do instead", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "? for shortcuts", mark, 5000);
    const interrupted_plain = try stripSgr(a, buf.items[mark..]);
    try std.testing.expect(std.mem.indexOf(u8, interrupted_plain, "■ Interrupted · tell the model what to do instead") != null);

    ptySend(pty.master, "/quit\r");
    const code = try ptyWaitExit(pty.pid, pty.master, &buf, a, 5000);
    pty.reaped = true;
    try std.testing.expectEqual(@as(u8, 0), code);
    _ = group.cancel(io);
    group_done = true;
}
