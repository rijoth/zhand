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

/// Spawns the tokencode binary on a fresh PTY with a 100-column terminal.
fn spawnPtyTui(a: std.mem.Allocator, home: []const u8, work: []const u8, extra_args: []const []const u8) !PtyProc {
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

test "interactive TUI history, Ctrl-R, bracketed paste, CJK, images, secret login and branch" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("tokencode");
    const home = try std.fmt.allocPrint(a, "/tmp/tokencode-conf-tui2-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/tokencode-conf-tui2-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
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
    try ptyExpect(pty.master, &buf, a, "(reverse-i-search)`stat", mark, 3000);
    try ptyExpect(pty.master, &buf, a, "/status", mark, 3000);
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

test "interactive TUI safe Markdown, folded tool output, diff/undo and Esc-Esc rewind" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const tk = @import("tokencode");
    const home = try std.fmt.allocPrint(a, "/tmp/tokencode-conf-tui3-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/tokencode-conf-tui3-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    const png = "\x89PNG\r\n\x1a\n" ++ "ptytest-image";
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, "shot.png" }), png, null);

    var cmd1_obj = JS.obj();
    try JS.putStr(a, &cmd1_obj, "command", "printf '\\033[31mred\\033[0m\\nsecond\\nthird\\n'; printf 'changed\\n' > change.txt");
    try JS.putStr(a, &cmd1_obj, "description", "Print colored lines");
    const sse1 = try callSse(a, "bash", try JS.compact(a, cmd1_obj), "call_1");
    const sse2 = try replySse(a, "# Result\n\n**done**");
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
    ptySend(pty.master, "run the tool\r");
    try ptyExpect(pty.master, &buf, a, "Print colored lines", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "red … (+3 lines)", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "\x1b[1;36mResult\x1b[0m", mark, 10000);
    try ptyExpect(pty.master, &buf, a, "\x1b[1mdone\x1b[0m", mark, 10000);
    // Tool ANSI output was folded/sanitized: no red SGR from the command reaches the terminal.
    try std.testing.expect(std.mem.indexOf(u8, buf.items[mark..], "\x1b[31m") == null);
    const change_path = try std.fs.path.join(a, &.{ work, "change.txt" });
    try std.testing.expect(tk.fsutil.exists(io, change_path));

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
    const tk = @import("tokencode");
    const home = try std.fmt.allocPrint(a, "/tmp/tokencode-conf-tui4-home-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
    defer tk.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/tokencode-conf-tui4-work-{s}", .{tk.core.randomHex(io, a, 6) catch "000000"});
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
