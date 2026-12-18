const std = @import("std");
const Io = std.Io;
const JS = @import("tokencode").json;
const J = JS.J;

const exe_path = @import("build_options").exe_path;

const HttpResult = struct { status: u16, body: []const u8, headers: []const u8 };

fn httpRequest(a: std.mem.Allocator, io: Io, method: std.http.Method, url: []const u8, headers: []const std.http.Header, body: ?[]const u8) !HttpResult {
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();
    var req = try client.request(method, try std.Uri.parse(url), .{ .redirect_behavior = .unhandled, .keep_alive = false, .extra_headers = headers });
    defer req.deinit();
    if (body) |b| {
        req.transfer_encoding = .{ .content_length = b.len };
        var bw = try req.sendBodyUnflushed(&.{});
        try bw.writer.writeAll(b);
        try bw.end();
        try req.connection.?.flush();
    } else {
        try req.sendBodiless();
    }
    var resp = try req.receiveHead(&.{});
    const status: u16 = @intFromEnum(resp.head.status);
    const raw_headers = try a.dupe(u8, resp.head.bytes);
    var tbuf: [64]u8 = undefined;
    const rdr = resp.reader(&tbuf);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = rdr.readSliceShort(&buf) catch break;
        if (n == 0) break;
        try out.appendSlice(a, buf[0..n]);
    }
    return .{ .status = status, .body = try out.toOwnedSlice(a), .headers = raw_headers };
}

fn startServer(a: std.mem.Allocator, io: Io, home: []const u8, work: []const u8, stdout_file: *Io.File) !struct { child: std.process.Child, port: u16, token: []const u8 } {
    var env_map = try std.process.Environ.createMap(std.testing.environ, a);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    try env_map.put("FREEHAND_HOME", home);
    const child = try std.process.spawn(io, .{
        .argv = &.{ exe_path, "web", "--port", "0", "--no-open", "--json" },
        .cwd = .{ .path = work },
        .environ_map = &env_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    });
    stdout_file.* = child.stdout.?;
    // Read the first line: {"url": "http://127.0.0.1:PORT/?token=..."}
    var buf: [2048]u8 = undefined;
    var r = stdout_file.reader(io, &buf);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);
    while (line.items.len < 2000) {
        const b = r.interface.takeByte() catch break;
        if (b == '\n') break;
        try line.append(a, b);
    }
    const data = JS.parseMaybe(a, line.items) orelse return error.ServerStartFailed;
    const url = JS.string(data, "url") orelse return error.ServerStartFailed;
    const scheme_end = (std.mem.indexOf(u8, url, "://") orelse return error.ServerStartFailed) + 3;
    const rest = url[scheme_end..];
    const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return error.ServerStartFailed;
    const slash = std.mem.indexOfScalarPos(u8, rest, colon, '/') orelse rest.len;
    const port = try std.fmt.parseInt(u16, rest[colon + 1 .. slash], 10);
    const tok_start = (std.mem.indexOf(u8, url, "token=") orelse return error.ServerStartFailed) + "token=".len;
    return .{ .child = child, .port = port, .token = try a.dupe(u8, url[tok_start..]) };
}

fn cookieFor(a: std.mem.Allocator, port: u16, token: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "freehand_token_{d}={s}", .{ port, token });
}

test "web server auth matrix, static assets, sessions, workbench files, and path checks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const home = try std.fmt.allocPrint(a, "/tmp/tokencode-web-home-{s}", .{@import("tokencode").core.randomHex(io, a, 6) catch "000000"});
    defer @import("tokencode").fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/tokencode-web-work-{s}", .{@import("tokencode").core.randomHex(io, a, 6) catch "000000"});
    defer @import("tokencode").fsutil.removeTree(io, work);
    @import("tokencode").fsutil.makePath(io, home);
    @import("tokencode").fsutil.makePath(io, work);
    var stdout_file: Io.File = undefined;
    const started = try startServer(a, io, home, work, &stdout_file);
    defer {
        std.posix.kill(-started.child.id.?, .INT) catch {};
        var status: c_int = 0;
        _ = std.c.waitpid(started.child.id.?, &status, 0);
    }
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{started.port});
    const cookie = try cookieFor(a, started.port, started.token);

    // No token → 403; wrong token → 403.
    var r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/", .{base}), &.{}, null);
    try std.testing.expectEqual(@as(u16, 403), r.status);
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/?token=bad", .{base}), &.{}, null);
    try std.testing.expectEqual(@as(u16, 403), r.status);
    // Correct token → 303 + cookie.
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/?token={s}", .{ base, started.token }), &.{}, null);
    try std.testing.expectEqual(@as(u16, 303), r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.headers, "set-cookie:") != null or std.mem.indexOf(u8, r.headers, "Set-Cookie:") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.headers, "HttpOnly") != null);
    // Static index + app.js with cookie, CSP present; without cookie denied.
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/", .{base}), &.{}, null);
    try std.testing.expectEqual(@as(u16, 403), r.status);
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/", .{base}), &.{.{ .name = "Cookie", .value = cookie }}, null);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "<html") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.headers, "default-src 'self'") != null);
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/app.js", .{base}), &.{.{ .name = "Cookie", .value = cookie }}, null);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(r.body.len > 1000);

    // POST without JSON content type or with evil Origin → 403.
    const sess_url = try std.fmt.allocPrint(a, "{s}/api/sessions", .{base});
    const body = try std.fmt.allocPrint(a, "{{\"cwd\":\"{s}\"}}", .{work});
    r = try httpRequest(a, io, .POST, sess_url, &.{ .{ .name = "Cookie", .value = cookie }, .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" } }, body);
    try std.testing.expectEqual(@as(u16, 403), r.status);
    r = try httpRequest(a, io, .POST, sess_url, &.{ .{ .name = "Cookie", .value = cookie }, .{ .name = "Content-Type", .value = "application/json" }, .{ .name = "Origin", .value = "http://evil.example" } }, body);
    try std.testing.expectEqual(@as(u16, 403), r.status);
    r = try httpRequest(a, io, .POST, sess_url, &.{ .{ .name = "Cookie", .value = cookie }, .{ .name = "Content-Type", .value = "application/json" }, .{ .name = "Origin", .value = base } }, body);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const created = JS.parseMaybe(a, r.body).?;
    const sid = try a.dupe(u8, JS.string(created, "id").?);
    try std.testing.expect(sid.len > 5);

    // Session state and title persistence.
    const sess_one = try std.fmt.allocPrint(a, "{s}/api/sessions/{s}", .{ base, sid });
    const post_headers = [_]std.http.Header{ .{ .name = "Cookie", .value = cookie }, .{ .name = "Content-Type", .value = "application/json" }, .{ .name = "Origin", .value = base } };
    r = try httpRequest(a, io, .POST, try std.fmt.allocPrint(a, "{s}/title", .{sess_one}), &post_headers, "{\"title\":\"My web session\"}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    r = try httpRequest(a, io, .GET, sess_one, &.{.{ .name = "Cookie", .value = cookie }}, null);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const sess_after_title = JS.parseMaybe(a, r.body).?;
    try std.testing.expectEqualStrings("My web session", JS.string(JS.get(sess_after_title, "state").?, "title").?);

    // Bearer token works like the cookie; a foreign Host header is rejected.
    const bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{started.token});
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/api/ping", .{base}), &.{.{ .name = "Authorization", .value = bearer }}, null);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    {
        var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", started.port);
        const stream = try addr.connect(io, .{ .mode = .stream });
        var s = stream;
        defer s.close(io);
        const raw_req = try std.fmt.allocPrint(a, "GET /api/ping HTTP/1.1\r\nHost: evil.example\r\nCookie: {s}\r\nConnection: close\r\n\r\n", .{cookie});
        var wbuf: [4096]u8 = undefined;
        var w = s.writer(io, &wbuf);
        try w.interface.writeAll(raw_req);
        try w.interface.flush();
        var rbuf: [4096]u8 = undefined;
        var rd = s.reader(io, &rbuf);
        var resp_buf: [512]u8 = undefined;
        const n = try rd.interface.readSliceShort(&resp_buf);
        try std.testing.expect(std.mem.startsWith(u8, resp_buf[0..n], "HTTP/1.1 403"));
    }

    // State overview lists the session in its project.
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/api/state?cwd={s}", .{ base, work }), &.{.{ .name = "Cookie", .value = cookie }}, null);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const overview = JS.parseMaybe(a, r.body).?;
    try std.testing.expect(JS.get(overview, "projects") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "My web session") != null);

    // Workbench file write/read and traversal rejection.
    r = try httpRequest(a, io, .POST, try std.fmt.allocPrint(a, "{s}/api/workbench/file-write", .{base}), &post_headers, "{\"path\":\"hello.txt\",\"text\":\"hi there\"}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/api/workbench/file?path=hello.txt", .{base}), &.{.{ .name = "Cookie", .value = cookie }}, null);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const fjson = JS.parseMaybe(a, r.body).?;
    try std.testing.expectEqualStrings("hi there", JS.string(fjson, "text").?);
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/api/workbench/file?path=../etc/passwd", .{base}), &.{.{ .name = "Cookie", .value = cookie }}, null);
    try std.testing.expectEqual(@as(u16, 400), r.status);
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/api/workbench/file?path=/etc/passwd", .{base}), &.{.{ .name = "Cookie", .value = cookie }}, null);
    try std.testing.expectEqual(@as(u16, 400), r.status);
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/api/workbench/files", .{base}), &.{.{ .name = "Cookie", .value = cookie }}, null);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "hello.txt") != null);

    // Integrated terminal: start, type a command, read scrollback, close.
    r = try httpRequest(a, io, .POST, try std.fmt.allocPrint(a, "{s}/api/workbench/terminal", .{base}), &post_headers, try std.fmt.allocPrint(a, "{{\"session\":\"{s}\",\"action\":\"start\",\"name\":\"test\"}}", .{sid}));
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const started_term = JS.parseMaybe(a, r.body).?;
    const term_id = try a.dupe(u8, JS.string(started_term, "id").?);
    try std.testing.expect(term_id.len > 0);
    r = try httpRequest(a, io, .POST, try std.fmt.allocPrint(a, "{s}/api/workbench/terminal", .{base}), &post_headers, try std.fmt.allocPrint(a, "{{\"session\":\"{s}\",\"action\":\"input\",\"id\":\"{s}\",\"text\":\"echo PTY_TEST\\r\"}}", .{ sid, term_id }));
    try std.testing.expectEqual(@as(u16, 200), r.status);
    var saw_pty = false;
    var tries: usize = 0;
    while (tries < 40 and !saw_pty) : (tries += 1) {
        io.sleep(.fromMilliseconds(50), .awake) catch {};
        r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/api/workbench/terminals?session={s}&after=0", .{ base, sid }), &.{.{ .name = "Cookie", .value = cookie }}, null);
        try std.testing.expectEqual(@as(u16, 200), r.status);
        if (std.mem.indexOf(u8, r.body, "PTY_TEST") != null) saw_pty = true;
    }
    try std.testing.expect(saw_pty);
    r = try httpRequest(a, io, .POST, try std.fmt.allocPrint(a, "{s}/api/workbench/terminal", .{base}), &post_headers, try std.fmt.allocPrint(a, "{{\"session\":\"{s}\",\"action\":\"close\",\"id\":\"{s}\"}}", .{ sid, term_id }));
    try std.testing.expectEqual(@as(u16, 200), r.status);

    // Unknown session and unknown paths are 404, POST with malformed JSON is 400.
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/api/sessions/nope", .{base}), &.{.{ .name = "Cookie", .value = cookie }}, null);
    try std.testing.expectEqual(@as(u16, 404), r.status);
    r = try httpRequest(a, io, .POST, sess_url, &post_headers, "{not json");
    try std.testing.expectEqual(@as(u16, 400), r.status);
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/no/such/path", .{base}), &.{.{ .name = "Cookie", .value = cookie }}, null);
    try std.testing.expectEqual(@as(u16, 404), r.status);
}
