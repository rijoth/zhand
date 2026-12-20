const std = @import("std");
const Io = std.Io;
const JS = @import("zhand").json;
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
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-web-home-{s}", .{@import("zhand").core.randomHex(io, a, 6) catch "000000"});
    defer @import("zhand").fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-web-work-{s}", .{@import("zhand").core.randomHex(io, a, 6) catch "000000"});
    defer @import("zhand").fsutil.removeTree(io, work);
    @import("zhand").fsutil.makePath(io, home);
    @import("zhand").fsutil.makePath(io, work);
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
    try std.testing.expect(std.mem.indexOf(u8, r.body, "<title>zhand</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "TokenCode") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.headers, "default-src 'self'") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.headers, "Cache-Control: no-store") != null);
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/app.js", .{base}), &.{.{ .name = "Cookie", .value = cookie }}, null);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.headers, "Cache-Control: no-store") != null);
    try std.testing.expect(r.body.len > 1000);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "classList.toggle(\"queued\"") != null);
    // The composer border carries state: idle gray, focus accent, running amber and queued green.
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/zhand.css", .{base}), &.{.{ .name = "Cookie", .value = cookie }}, null);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "#composer:focus-within") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "#composer.busy { border-color: var(--amber); }") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "#composer.queued { border-color: var(--ok); }") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "color-mix(in srgb, var(--faint) 45%, var(--hair))") != null);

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

    // Turn-end notification setting: bell/system/off validate, persist and clear; the default is unset (bell).
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/settings", .{base}), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(JS.get(JS.get(JS.parseMaybe(a, r.body).?, "values").?, "notify").? == .null);
    for ([_][]const u8{ "bell", "system", "off" }) |mode| {
        r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/settings", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"key\":\"notify\",\"value\":\"{s}\"}}", .{mode}));
        try std.testing.expectEqual(@as(u16, 200), r.status);
        r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/settings", .{base}), cookie);
        try std.testing.expectEqualStrings(mode, JS.string(JS.get(JS.parseMaybe(a, r.body).?, "values").?, "notify").?);
    }
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/settings", .{base}), cookie, base, "{\"key\":\"notify\",\"value\":\"loud\"}");
    try std.testing.expectEqual(@as(u16, 400), r.status);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/settings", .{base}), cookie, base, "{\"key\":\"notify\",\"value\":null}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/settings", .{base}), cookie);
    try std.testing.expect(JS.get(JS.get(JS.parseMaybe(a, r.body).?, "values").?, "notify").? == .null);

    // Unknown session and unknown paths are 404, POST with malformed JSON is 400.
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/api/sessions/nope", .{base}), &.{.{ .name = "Cookie", .value = cookie }}, null);
    try std.testing.expectEqual(@as(u16, 404), r.status);
    r = try httpRequest(a, io, .POST, sess_url, &post_headers, "{not json");
    try std.testing.expectEqual(@as(u16, 400), r.status);
    r = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/no/such/path", .{base}), &.{.{ .name = "Cookie", .value = cookie }}, null);
    try std.testing.expectEqual(@as(u16, 404), r.status);
}

fn getReq(a: std.mem.Allocator, io: Io, url: []const u8, cookie: []const u8) !HttpResult {
    return httpRequest(a, io, .GET, url, &.{.{ .name = "Cookie", .value = cookie }}, null);
}

fn postReq(a: std.mem.Allocator, io: Io, url: []const u8, cookie: []const u8, base: []const u8, body: []const u8) !HttpResult {
    return httpRequest(a, io, .POST, url, &.{
        .{ .name = "Cookie", .value = cookie },
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Origin", .value = base },
    }, body);
}

fn runGitTest(a: std.mem.Allocator, io: Io, cwd: []const u8, args: []const []const u8) ![]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.append(a, "git");
    try argv.appendSlice(a, args);
    const res = try std.process.run(a, io, .{ .argv = argv.items, .cwd = .{ .path = cwd }, .stdout_limit = .limited(65536), .stderr_limit = .limited(65536) });
    if (res.term != .exited or res.term.exited != 0) return error.GitTestFailed;
    return res.stdout;
}

test "workbench advanced panels: git flow, connections, trash/workspaces, previews, search, rewind, suggestions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-web-home-{s}", .{@import("zhand").core.randomHex(io, a, 6) catch "000000"});
    defer @import("zhand").fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-web-work-{s}", .{@import("zhand").core.randomHex(io, a, 6) catch "000000"});
    defer @import("zhand").fsutil.removeTree(io, work);
    @import("zhand").fsutil.makePath(io, home);
    @import("zhand").fsutil.makePath(io, work);
    _ = try runGitTest(a, io, work, &.{ "init", "-q", "-b", "main" });
    _ = try runGitTest(a, io, work, &.{ "config", "user.name", "Test" });
    _ = try runGitTest(a, io, work, &.{ "config", "user.email", "test@example.invalid" });
    try @import("zhand").fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, "a.txt" }), "one\n", null);
    _ = try runGitTest(a, io, work, &.{ "add", "." });
    _ = try runGitTest(a, io, work, &.{ "commit", "-qm", "initial" });

    var stdout_file: Io.File = undefined;
    const started = try startServer(a, io, home, work, &stdout_file);
    defer {
        std.posix.kill(-started.child.id.?, .INT) catch {};
        var status: c_int = 0;
        _ = std.c.waitpid(started.child.id.?, &status, 0);
    }
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{started.port});
    const cookie = try cookieFor(a, started.port, started.token);

    // Create a session in the starting folder.
    var r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"cwd\":\"{s}\"}}", .{work}));
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const sid = try a.dupe(u8, JS.string(JS.parseMaybe(a, r.body).?, "id").?);
    const qsession = try std.fmt.allocPrint(a, "session={s}", .{sid});

    // Git status/diff/stage/commit, worktrees and merge-back.
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/git?{s}", .{ base, qsession }), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const g0 = JS.parseMaybe(a, r.body).?;
    try std.testing.expectEqualStrings("main", JS.string(g0, "branch").?);
    try @import("zhand").fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, "new.txt" }), "hello\n", null);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/git?{s}", .{ base, qsession }), cookie);
    const g1 = JS.parseMaybe(a, r.body).?;
    try std.testing.expectEqual(@as(usize, 1), JS.get(g1, "files").?.array.items.len);
    try std.testing.expectEqualStrings("?", JS.string(JS.get(g1, "files").?.array.items[0], "index").?);
    // Traversal in git-diff is rejected.
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/git-diff?{s}&path=../outside", .{ base, qsession }), cookie);
    try std.testing.expectEqual(@as(u16, 400), r.status);
    // Untracked diff content.
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/git-diff?{s}&path=new.txt&untracked=1", .{ base, qsession }), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "+hello") != null);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/git", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"session\":\"{s}\",\"action\":\"stage\",\"paths\":[\"new.txt\"]}}", .{sid}));
    try std.testing.expectEqual(@as(u16, 200), r.status);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/git", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"session\":\"{s}\",\"action\":\"commit\",\"message\":\"add new\"}}", .{sid}));
    try std.testing.expectEqual(@as(u16, 200), r.status);
    // Worktree add, duplicate rejection, remove.
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/git", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"session\":\"{s}\",\"action\":\"worktree-add\",\"branch\":\"fh/task\"}}", .{sid}));
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const wt_path = try a.dupe(u8, JS.string(JS.parseMaybe(a, r.body).?, "path").?);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/git", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"session\":\"{s}\",\"action\":\"worktree-add\",\"branch\":\"fh/task\"}}", .{sid}));
    try std.testing.expectEqual(@as(u16, 409), r.status);
    // Dirty worktree refuses merge-back; commit then merge into main.
    try @import("zhand").fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ wt_path, "a.txt" }), "merged\n", null);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/git", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"session\":\"{s}\",\"cwd\":\"{s}\",\"action\":\"merge-back\",\"confirm\":true}}", .{ sid, wt_path }));
    try std.testing.expectEqual(@as(u16, 409), r.status);
    _ = try runGitTest(a, io, wt_path, &.{ "add", "." });
    _ = try runGitTest(a, io, wt_path, &.{ "commit", "-qm", "worktree" });
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/git", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"session\":\"{s}\",\"cwd\":\"{s}\",\"action\":\"merge-back\",\"confirm\":true}}", .{ sid, wt_path }));
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "into") != null);
    try std.testing.expectEqualStrings("merged\n", @import("zhand").fsutil.readFile(io, a, try std.fs.path.join(a, &.{ work, "a.txt" }), 4096).?);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/git", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"session\":\"{s}\",\"action\":\"worktree-remove\",\"path\":\"{s}\",\"confirm\":true}}", .{ sid, wt_path }));
    try std.testing.expectEqual(@as(u16, 200), r.status);

    // Session creation in a worktree attaches metadata and a lease protects removal.
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"cwd\":\"{s}\",\"worktree\":{{\"branch\":\"fh/wt\",\"base\":\"main\"}}}}", .{work}));
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const wt_sid = try a.dupe(u8, JS.string(JS.parseMaybe(a, r.body).?, "id").?);
    const wt_sess_path = try std.fs.path.join(a, &.{ home, "sessions", wt_sid, "session.json" });
    const wt_info = @import("zhand").fsutil.readJson(io, a, wt_sess_path).?;
    const wt2_path = try a.dupe(u8, JS.string(wt_info, "cwd").?);
    try std.testing.expect(JS.get(wt_info, "worktree") != null);
    try std.testing.expectEqualStrings(work, JS.string(wt_info, "project").?);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/git", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"session\":\"{s}\",\"action\":\"worktree-remove\",\"path\":\"{s}\",\"confirm\":true}}", .{ sid, wt2_path }));
    try std.testing.expectEqual(@as(u16, 409), r.status);
    // Moving the session to Trash releases the active-conversation lease.
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}/delete", .{ base, wt_sid }), cookie, base, "{}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/git", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"session\":\"{s}\",\"action\":\"worktree-remove\",\"path\":\"{s}\",\"confirm\":true}}", .{ sid, wt2_path }));
    try std.testing.expectEqual(@as(u16, 200), r.status);

    // Trash listing, restore and purge with exact confirmation.
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/trash", .{base}), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.body, wt_sid) != null);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/restore", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{wt_sid}));
    try std.testing.expectEqual(@as(u16, 200), r.status);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}", .{ base, wt_sid }), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}/delete", .{ base, wt_sid }), cookie, base, "{}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/purge", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"confirm\":\"wrong\"}}", .{wt_sid}));
    try std.testing.expectEqual(@as(u16, 400), r.status);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/purge", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"confirm\":\"{s}\"}}", .{ wt_sid, wt_sid }));
    try std.testing.expectEqual(@as(u16, 200), r.status);

    // Workspaces inventory and guarded cleanup.
    const ws_root = try std.fs.path.join(a, &.{ home, "workspaces", "ws-one" });
    @import("zhand").fsutil.makePath(io, ws_root);
    try @import("zhand").fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ ws_root, "x.txt" }), "12345", null);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/workspaces", .{base}), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const ws_data = JS.parseMaybe(a, r.body).?;
    var saw_ws = false;
    for (JS.get(ws_data, "items").?.array.items) |w| {
        if (std.mem.eql(u8, JS.string(w, "id") orelse "", "ws-one")) {
            saw_ws = true;
            try std.testing.expectEqual(@as(i64, 5), JS.intField(w, "bytes"));
        }
    }
    try std.testing.expect(saw_ws);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/cleanup", .{base}), cookie, base, "{\"id\":\"ws-one\",\"confirm\":\"no\"}");
    try std.testing.expectEqual(@as(u16, 400), r.status);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/cleanup", .{base}), cookie, base, "{\"id\":\"ws-one\",\"confirm\":\"ws-one\"}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(!@import("zhand").fsutil.exists(io, ws_root));

    // Advanced settings validation and persistence.
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/advanced", .{base}), cookie, base, "{\"values\":{\"bash_timeout_s\":30,\"unbounded_connection_retries\":false}}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/advanced", .{base}), cookie);
    const adv = JS.parseMaybe(a, r.body).?;
    try std.testing.expectEqual(@as(i64, 30), JS.intField(JS.get(adv, "values").?, "bash_timeout_s"));
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/advanced", .{base}), cookie, base, "{\"values\":{\"api_base\":\"http://public.example/v1\"}}");
    try std.testing.expectEqual(@as(u16, 400), r.status);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/advanced", .{base}), cookie, base, "{\"values\":{\"unknown_key\":1}}");
    try std.testing.expectEqual(@as(u16, 400), r.status);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/endpoint-key", .{base}), cookie, base, "{\"name\":\"lowercase_bad\",\"key\":\"secret\"}");
    try std.testing.expectEqual(@as(u16, 400), r.status);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/endpoint-key", .{base}), cookie, base, "{\"name\":\"CUSTOM_API_KEY\",\"key\":\"secret\"}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(std.mem.indexOf(u8, @import("zhand").fsutil.readFile(io, a, try std.fs.path.join(a, &.{ home, "auth.json" }), 65536).?, "\"CUSTOM_API_KEY\"") != null);

    // Connection profile CRUD and validation.
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/connections", .{base}), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const conns0 = JS.parseMaybe(a, r.body).?;
    try std.testing.expect(JS.get(conns0, "presets").?.array.items.len >= 10);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/connection", .{base}), cookie, base, "{\"name\":\"Local\",\"config\":{\"provider\":\"openai-chat\",\"api_base\":\"http://127.0.0.1:9/v1\",\"auth\":\"none\",\"model\":\"local-model\"},\"key\":null,\"default\":true}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const conn_created = JS.parseMaybe(a, r.body).?;
    const conn_id = try a.dupe(u8, JS.string(conn_created, "id").?);
    try std.testing.expect(conn_id.len == 12);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/connections", .{base}), cookie);
    const conns1 = JS.parseMaybe(a, r.body).?;
    try std.testing.expectEqualStrings(conn_id, JS.string(conns1, "active").?);
    var found_conn = false;
    for (JS.get(conns1, "items").?.array.items) |it| {
        if (std.mem.eql(u8, JS.string(it, "id") orelse "", conn_id)) {
            found_conn = true;
            try std.testing.expectEqualStrings("none", JS.string(JS.get(it, "credential").?, "source").?);
        }
    }
    try std.testing.expect(found_conn);
    // Named provider preset connection: materialized to the protocol kind plus resolved defaults.
    var saw_vllm_preset = false;
    for (JS.get(conns0, "presets").?.array.items) |pr| {
        if (std.mem.eql(u8, JS.string(pr, "id") orelse "", "vllm")) saw_vllm_preset = true;
    }
    try std.testing.expect(saw_vllm_preset);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/connection", .{base}), cookie, base, "{\"name\":\"Gemini\",\"config\":{\"provider\":\"gemini\"},\"key\":null,\"default\":false}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const gem_id = try a.dupe(u8, JS.string(JS.parseMaybe(a, r.body).?, "id").?);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/connections", .{base}), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const conns_gem = JS.parseMaybe(a, r.body).?;
    var found_gem = false;
    for (JS.get(conns_gem, "items").?.array.items) |it| {
        if (!std.mem.eql(u8, JS.string(it, "id") orelse "", gem_id)) continue;
        found_gem = true;
        const gcfg = JS.get(it, "config").?;
        try std.testing.expectEqualStrings("openai-chat", JS.string(gcfg, "provider").?);
        try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta/openai", JS.string(gcfg, "api_base").?);
        try std.testing.expectEqualStrings("GEMINI_API_KEY", JS.string(gcfg, "api_key_env").?);
        try std.testing.expectEqualStrings("gemini-4-neon", JS.string(gcfg, "model").?);
        try std.testing.expectEqualStrings("GEMINI_API_KEY", JS.string(JS.get(it, "credential").?, "variable").?);
    }
    try std.testing.expect(found_gem);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/connection", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"operation\":\"delete\",\"id\":\"{s}\",\"confirm\":true}}", .{gem_id}));
    try std.testing.expectEqual(@as(u16, 200), r.status);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/connection", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"operation\":\"delete\",\"id\":\"{s}\",\"confirm\":true}}", .{conn_id}));
    try std.testing.expectEqual(@as(u16, 409), r.status);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/connection-models", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{conn_id}));
    try std.testing.expectEqual(@as(u16, 502), r.status);

    // File previews: CSV, PDF, traversal rejection, and no-inline types.
    const csv = "\xef\xbb\xbfname,note\nAlice,\"a,b\"\nBob,\"say \"\"hi\"\"\"\n";
    try @import("zhand").fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, "data.csv" }), csv, null);
    try @import("zhand").fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, "doc.pdf" }), "%PDF-1.4\nbody\n", null);
    try @import("zhand").fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, "fake.pdf" }), "not a pdf", null);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/file?{s}&path=data.csv", .{ base, qsession }), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const csvj = JS.parseMaybe(a, r.body).?;
    try std.testing.expectEqualStrings("csv", JS.string(csvj, "kind").?);
    try std.testing.expectEqual(@as(usize, 3), JS.get(csvj, "rows").?.array.items.len);
    try std.testing.expectEqualStrings("a,b", JS.get(csvj, "rows").?.array.items[1].array.items[1].string);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/csv?{s}&path=data.csv", .{ base, qsession }), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(std.mem.endsWith(u8, JS.string(JS.parseMaybe(a, r.body).?, "path").?, "data.csv"));
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}/file-preview?path=data.csv", .{ base, sid }), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const sp = JS.parseMaybe(a, r.body).?;
    try std.testing.expectEqualStrings("csv", JS.string(sp, "kind").?);
    try std.testing.expect(JS.get(sp, "can_open").?.bool);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}/file-preview?path=../../etc/passwd", .{ base, sid }), cookie);
    try std.testing.expectEqual(@as(u16, 404), r.status);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}/pdf?path=doc.pdf", .{ base, sid }), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expectEqualStrings("application/pdf", try contentHeader(a, r.headers));
    try std.testing.expect(std.mem.startsWith(u8, r.body, "%PDF-"));
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}/pdf?path=fake.pdf", .{ base, sid }), cookie);
    try std.testing.expectEqual(@as(u16, 415), r.status);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}/file-info?path=a.txt", .{ base, sid }), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(JS.get(JS.parseMaybe(a, r.body).?, "can_open").?.bool);

    // Model icons: lookup, SVG, and slug/path safety.
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/model-icons", .{base}), cookie, base, "{\"models\":[\"claude-opus-4-5\",\"gpt-6.1-codex\",\"unknown-x\"]}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const icons = JS.get(JS.parseMaybe(a, r.body).?, "icons").?;
    try std.testing.expectEqualStrings("claude-color", JS.string(icons, "claude-opus-4-5").?);
    try std.testing.expectEqualStrings("openai", JS.string(icons, "gpt-6.1-codex").?);
    try std.testing.expectEqualStrings("", JS.string(icons, "unknown-x").?);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/model-icons/claude-color.svg", .{base}), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(std.mem.startsWith(u8, r.body, "<svg"));
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/model-icons/Claude-color.svg", .{base}), cookie);
    try std.testing.expectEqual(@as(u16, 404), r.status);

    // Project search, file mentions, and search highlighting.
    const journal_dir = try std.fs.path.join(a, &.{ home, "sessions", sid, "log" });
    @import("zhand").fsutil.makePath(io, journal_dir);
    try @import("zhand").fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ journal_dir, "journal.jsonl" }), "{\"kind\":\"user\",\"text\":\"find the needle phrase\"}\n", null);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/search?q=needle", .{base}), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.body, sid) != null);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "needle") != null);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/files?cwd={s}&q=data.csv", .{ base, work }), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "\"data.csv\"") != null);

    // Rewind preview and both-file/conversation rewind.
    const sd = try std.fmt.allocPrint(a, "{s}/sessions/{s}", .{ home, sid });
    const old_home = @import("zhand").env.test_home_override;
    @import("zhand").env.test_home_override = home;
    var snaps = @import("zhand").snapshots.Snapshots.create(io, a, sd, work);
    const cid = snaps.checkpoint("change a") orelse return error.TestUnexpectedResult;
    const endid = switch (snaps.commit("after")) {
        .ok => |c| c,
        .err => return error.TestUnexpectedResult,
    };
    snaps.finish(cid, endid);
    @import("zhand").env.test_home_override = old_home;
    try @import("zhand").fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, "a.txt" }), "changed\n", null);
    var msgs = JS.arr(a);
    var rec = JS.obj();
    JS.putInt(a, &rec, "items", 0) catch {};
    JS.putStr(a, &rec, "commit", cid) catch {};
    JS.putStr(a, &rec, "text", "please change a") catch {};
    msgs.array.append(rec) catch {};
    if (@import("zhand").fsutil.writeJson(io, a, try std.fs.path.join(a, &.{ sd, "messages.json" }), msgs)) |_| {} else |_| {}
    var tr = JS.arr(a);
    var um = JS.obj();
    JS.putStr(a, &um, "role", "user") catch {};
    var parts = JS.arr(a);
    var p0 = JS.obj();
    JS.putStr(a, &p0, "type", "input_text") catch {};
    JS.putStr(a, &p0, "text", "please change a") catch {};
    parts.array.append(p0) catch {};
    JS.put(a, &um, "content", parts) catch {};
    tr.array.append(um) catch {};
    var tdoc = JS.obj();
    JS.put(a, &tdoc, "items", tr) catch {};
    if (@import("zhand").fsutil.writeJson(io, a, try std.fs.path.join(a, &.{ sd, "transcript.json" }), tdoc)) |_| {} else |_| {}
    try @import("zhand").fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ sd, "log", "journal.jsonl" }), "{\"kind\":\"user\",\"text\":\"please change a\"}\n", null);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}/rewind-preview?n=0", .{ base, sid }), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const rp = JS.parseMaybe(a, r.body).?;
    try std.testing.expectEqual(@as(usize, 1), JS.get(rp, "files").?.array.items.len);
    try std.testing.expectEqualStrings("a.txt", JS.string(JS.get(rp, "files").?.array.items[0], "path").?);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}/rewind", .{ base, sid }), cookie, base, "{\"n\":0,\"what\":\"both\"}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(JS.get(JS.parseMaybe(a, r.body).?, "conversation").?.bool);
    try std.testing.expectEqualStrings("merged\n", @import("zhand").fsutil.readFile(io, a, try std.fs.path.join(a, &.{ work, "a.txt" }), 4096).?);

    // Suggestion route is opt-in, stale-safe, and caches/cancels by turn.
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}/config", .{ base, sid }), cookie, base, "{\"key\":\"next_question\",\"value\":true}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const marker_path = try std.fs.path.join(a, &.{ sd, ".state", "workbench.json" });
    try @import("zhand").fsutil.writeFile(io, a, marker_path, "{\"outcome\":\"replied\",\"turn_id\":\"turn-1\",\"time\":1,\"summary\":\"\"}\n", null);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}", .{ base, sid }), cookie);
    const stj = JS.get(JS.parseMaybe(a, r.body).?, "state").?;
    try std.testing.expectEqualStrings("turn-1", JS.string(stj, "suggestion_turn").?);
    try std.testing.expect(JS.get(stj, "next_question").?.bool);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}/suggestion", .{ base, sid }), cookie, base, "{\"turn\":\"wrong\"}");
    try std.testing.expectEqualStrings("stale", JS.string(JS.parseMaybe(a, r.body).?, "status").?);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}/suggestion", .{ base, sid }), cookie, base, "{\"turn\":\"turn-1\"}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expectEqualStrings("pending", JS.string(JS.parseMaybe(a, r.body).?, "status").?);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}/suggestion", .{ base, sid }), cookie, base, "{\"turn\":\"turn-1\",\"cancel\":true}");
    try std.testing.expectEqualStrings("cancelled", JS.string(JS.parseMaybe(a, r.body).?, "status").?);

    // Bootstrap serves escaped saved UI state.
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/state", .{base}), cookie, base, "{\"changes\":{\"freehand.drafts\":\"{\\\"a\\\":\\\"<script>\\\"}\"},\"client\":\"c1\",\"seq\":1}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    r = try getReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/bootstrap.js", .{base}), cookie);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "\\u003cscript>") != null);
}

fn contentHeader(a: std.mem.Allocator, headers: []const u8) ![]const u8 {
    _ = a;
    var it = std.mem.splitSequence(u8, headers, "\r\n");
    while (it.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "content-type:")) return std.mem.trim(u8, line["content-type:".len..], " \t");
    }
    return "";
}

const FakeReply = struct { content_type: []const u8, body: []const u8 };

const FakeHttp = struct {
    io: Io,
    replies: []const FakeReply,
    srv: Io.net.Server,

    fn run(ctx: *FakeHttp) void {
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
            var tmp: [4096]u8 = undefined;
            var left = content_length;
            while (left > 0) {
                const want = @min(left, tmp.len);
                const got = r.interface.readSliceShort(tmp[0..want]) catch break;
                if (got == 0) break;
                left -= got;
            }
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(ctx.io, &wbuf);
            w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ reply.content_type, reply.body.len }) catch continue;
            w.interface.writeAll(reply.body) catch continue;
            w.interface.flush() catch {};
        }
    }
};

test "suggestion worker returns a ready cached prediction and connection-models discovers ids" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const rnd = @import("zhand").core.randomHex(io, a, 6) catch "000000";
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-web-home2-{s}", .{rnd});
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-web-work2-{s}", .{rnd});
    defer @import("zhand").fsutil.removeTree(io, home);
    defer @import("zhand").fsutil.removeTree(io, work);
    @import("zhand").fsutil.makePath(io, home);
    @import("zhand").fsutil.makePath(io, work);
    try @import("zhand").fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "auth.json" }), "{\"active\":null,\"accounts\":{},\"api_keys\":{\"OPENAI_API_KEY\":\"test-key\"}}\n", null);

    // Fake provider: one SSE response for the suggestion's /responses call.
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();
    const sse =
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Run the tests\"}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Run the tests\"}]}}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"model\":\"fake-model\",\"usage\":{\"input_tokens\":7,\"input_tokens_details\":{\"cached_tokens\":2},\"output_tokens\":3,\"output_tokens_details\":{\"reasoning_tokens\":0}},\"output\":[]}}\n\n";
    const replies = [_]FakeReply{.{ .content_type = "text/event-stream", .body = sse }};
    var fake = FakeHttp{ .io = io, .replies = &replies, .srv = srv };
    var group: Io.Group = .init;
    try group.concurrent(io, FakeHttp.run, .{&fake});

    var stdout_file: Io.File = undefined;
    const started = try startServer(a, io, home, work, &stdout_file);
    defer {
        std.posix.kill(-started.child.id.?, .INT) catch {};
        var status: c_int = 0;
        _ = std.c.waitpid(started.child.id.?, &status, 0);
    }
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{started.port});
    const cookie = try cookieFor(a, started.port, started.token);
    var r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"cwd\":\"{s}\"}}", .{work}));
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const sid = try a.dupe(u8, JS.string(JS.parseMaybe(a, r.body).?, "id").?);
    const sd = try std.fmt.allocPrint(a, "{s}/sessions/{s}", .{ home, sid });
    const cfg_path = try std.fs.path.join(a, &.{ sd, "config.json" });
    var cfg = @import("zhand").fsutil.readJson(io, a, cfg_path).?;
    try JS.putStr(a, &cfg, "model", "fake-model");
    try JS.putStr(a, &cfg, "provider", "openai-responses");
    try JS.putStr(a, &cfg, "api_base", try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{port}));
    try JS.putStr(a, &cfg, "api_key_env", "OPENAI_API_KEY");
    try JS.putStr(a, &cfg, "auth", "api_key");
    try JS.putBool(a, &cfg, "next_question", true);
    try JS.putBool(a, &cfg, "stream", true);
    if (@import("zhand").fsutil.writeJson(io, a, cfg_path, cfg)) |_| {} else |_| {}
    try @import("zhand").fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ sd, ".state", "workbench.json" }), "{\"outcome\":\"replied\",\"turn_id\":\"turn-ready\",\"time\":1,\"summary\":\"\"}\n", null);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}/suggestion", .{ base, sid }), cookie, base, "{\"turn\":\"turn-ready\"}");
    try std.testing.expectEqual(@as(u16, 200), r.status);
    var last = JS.parseMaybe(a, r.body).?;
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        const st = JS.string(last, "status") orelse "";
        if (!std.mem.eql(u8, st, "pending")) break;
        io.sleep(.fromMilliseconds(50), .awake) catch {};
        r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/sessions/{s}/suggestion", .{ base, sid }), cookie, base, "{\"turn\":\"turn-ready\"}");
        try std.testing.expectEqual(@as(u16, 200), r.status);
        last = JS.parseMaybe(a, r.body).?;
    }
    try std.testing.expectEqualStrings("ready", JS.string(last, "status").?);
    try std.testing.expectEqualStrings("Run the tests", JS.string(last, "text").?);
    try group.await(io);

    // Fake provider for connection-models discovery.
    var addr2 = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv2 = try addr2.listen(io, .{});
    defer srv2.deinit(io);
    const port2 = srv2.socket.address.getPort();
    const models_json = "{\"data\":[{\"id\":\"m-one\"},{\"id\":\"m-two\"}]}";
    const replies2 = [_]FakeReply{.{ .content_type = "application/json", .body = models_json }};
    var fake2 = FakeHttp{ .io = io, .replies = &replies2, .srv = srv2 };
    var group2: Io.Group = .init;
    try group2.concurrent(io, FakeHttp.run, .{&fake2});
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/connection", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"name\":\"Fake\",\"config\":{{\"provider\":\"openai-chat\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"auth\":\"none\",\"model\":\"m-one\"}},\"key\":null,\"default\":false}}", .{port2}));
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const cid = try a.dupe(u8, JS.string(JS.parseMaybe(a, r.body).?, "id").?);
    r = try postReq(a, io, try std.fmt.allocPrint(a, "{s}/api/workbench/connection-models", .{base}), cookie, base, try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{cid}));
    try std.testing.expectEqual(@as(u16, 200), r.status);
    const got = JS.parseMaybe(a, r.body).?;
    try std.testing.expectEqual(@as(usize, 2), JS.get(got, "models").?.array.items.len);
    try std.testing.expectEqualStrings("m-one", JS.get(got, "models").?.array.items[0].string);
    try group2.await(io);
}
