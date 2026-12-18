const std = @import("std");
const Io = std.Io;
const JS = @import("tokencode").json;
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

fn replySse(a: std.mem.Allocator, text: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "data: {{\"type\":\"response.output_text.delta\",\"delta\":\"{s}\"}}\n\ndata: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{{\"type\":\"output_text\",\"text\":\"{s}\"}}]}}}}\n\ndata: {{\"type\":\"response.completed\",\"response\":{{\"status\":\"completed\",\"model\":\"fake-model\",\"usage\":{{\"input_tokens\":7,\"input_tokens_details\":{{\"cached_tokens\":2}},\"output_tokens\":3,\"output_tokens_details\":{{\"reasoning_tokens\":0}}}},\"output\":[]}}}}\n\n", .{ text, text });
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
    if (std.mem.lastIndexOf(u8, region, "\r\x1b[?25l\x1b[J")) |i| return a.dupe(u8, region[i..]);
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

const RunOut = struct { rc: u8, stdout: []const u8, stderr: []const u8 };

fn runCli(a: std.mem.Allocator, io: Io, home: []const u8, work: []const u8, args: []const []const u8) !RunOut {
    var env_map = try std.process.Environ.createMap(std.testing.environ, a);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    try env_map.put("FREEHAND_HOME", home);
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
    const home = try std.fmt.allocPrint(a, "/tmp/tokencode-conf-home-{s}", .{@import("tokencode").core.randomHex(io, a, 6) catch "000000"});
    defer @import("tokencode").fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/tokencode-conf-work-{s}", .{@import("tokencode").core.randomHex(io, a, 6) catch "000000"});
    defer @import("tokencode").fsutil.removeTree(io, work);
    @import("tokencode").fsutil.makePath(io, home);
    @import("tokencode").fsutil.makePath(io, work);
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
    const home = try std.fmt.allocPrint(a, "/tmp/tokencode-conf-home2-{s}", .{@import("tokencode").core.randomHex(io, a, 6) catch "000000"});
    defer @import("tokencode").fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/tokencode-conf-work2-{s}", .{@import("tokencode").core.randomHex(io, a, 6) catch "000000"});
    defer @import("tokencode").fsutil.removeTree(io, work);
    @import("tokencode").fsutil.makePath(io, home);
    @import("tokencode").fsutil.makePath(io, work);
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
    const home = try std.fmt.allocPrint(a, "/tmp/tokencode-conf-home3-{s}", .{@import("tokencode").core.randomHex(io, a, 6) catch "000000"});
    defer @import("tokencode").fsutil.removeTree(io, home);
    @import("tokencode").fsutil.makePath(io, home);
    var out = try runCli(a, io, home, "/tmp", &.{ "--effort", "huge", "-p", "x" });
    try std.testing.expectEqual(@as(u8, 2), out.rc);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "invalid choice") != null);
    out = try runCli(a, io, home, "/tmp", &.{ "-p", "x", "--provider", "openai-chat" });
    try std.testing.expectEqual(@as(u8, 2), out.rc);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "needs --api-base and --model") != null);
    out = try runCli(a, io, home, "/tmp", &.{"--no-such-flag"});
    try std.testing.expectEqual(@as(u8, 2), out.rc);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "unrecognized arguments") != null);
    out = try runCli(a, io, home, "/tmp", &.{ "-p", "  " });
    try std.testing.expectEqual(@as(u8, 2), out.rc);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "No task") != null);
    out = try runCli(a, io, home, "/tmp", &.{"--version"});
    try std.testing.expectEqual(@as(u8, 0), out.rc);
    try std.testing.expect(std.mem.startsWith(u8, out.stdout, "tokencode "));
}

test "interactive TUI shows, filters and completes the slash command menu" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const home = try std.fmt.allocPrint(a, "/tmp/tokencode-conf-tui-home-{s}", .{@import("tokencode").core.randomHex(io, a, 6) catch "000000"});
    defer @import("tokencode").fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/tokencode-conf-tui-work-{s}", .{@import("tokencode").core.randomHex(io, a, 6) catch "000000"});
    defer @import("tokencode").fsutil.removeTree(io, work);
    @import("tokencode").fsutil.makePath(io, home);
    @import("tokencode").fsutil.makePath(io, work);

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
