const std = @import("std");
const zhand = @import("zhand");
const Io = std.Io;
const JS = zhand.json;
const J = JS.J;

const ServerCtx = struct {
    io: Io,
    srv: *Io.net.Server,
    responses: []const []const u8,
    requests: std.ArrayList([]u8),
    alloc: std.mem.Allocator,

    fn run(ctx: *ServerCtx) void {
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
            const head_text = head[0..n];
            var content_length: usize = 0;
            var lines = std.mem.splitSequence(u8, head_text, "\r\n");
            while (lines.next()) |line| {
                if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                    const v = std.mem.trim(u8, line["content-length:".len..], " \t");
                    content_length = std.fmt.parseInt(usize, v, 10) catch 0;
                } else if (std.ascii.startsWithIgnoreCase(line, "transfer-encoding:") and std.mem.indexOf(u8, line, "chunked") != null) {
                    content_length = 0;
                }
            }
            var body_buf: std.ArrayList(u8) = .empty;
            var tmp: [4096]u8 = undefined;
            var left = content_length;
            while (left > 0) {
                const want = @min(left, tmp.len);
                const got = r.interface.readSliceShort(tmp[0..want]) catch break;
                if (got == 0) break;
                body_buf.appendSlice(ctx.alloc, tmp[0..got]) catch break;
                left -= got;
            }
            ctx.requests.append(ctx.alloc, body_buf.toOwnedSlice(ctx.alloc) catch &.{}) catch {};
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(ctx.io, &wbuf);
            w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{sse.len}) catch continue;
            w.interface.writeAll(sse) catch continue;
            w.interface.flush() catch {};
        }
    }
};

fn sseToolCall(a: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc1\",\"call_id\":\"call_1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo hello\\\",\\\"description\\\":\\\"Say hello\\\"}\"}}\n\n");
    try out.appendSlice(a, "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"model\":\"fake-model\",\"usage\":{\"input_tokens\":12,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":5,\"output_tokens_details\":{\"reasoning_tokens\":0}},\"output\":[]}}\n\n");
    return out.toOwnedSlice(a);
}

fn sseReply(a: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"");
    try out.appendSlice(a, text);
    try out.appendSlice(a, "\"}]}}\n\n");
    try out.appendSlice(a, "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"model\":\"fake-model\",\"usage\":{\"input_tokens\":20,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":8,\"output_tokens_details\":{\"reasoning_tokens\":0}},\"output\":[]}}\n\n");
    return out.toOwnedSlice(a);
}

fn sseBashCall(a: std.mem.Allocator, command: []const u8) ![]u8 {
    var args = JS.obj();
    try JS.putStr(a, &args, "command", command);
    try JS.putStr(a, &args, "description", "Run a command");
    var item = JS.obj();
    try JS.putStr(a, &item, "type", "function_call");
    try JS.putStr(a, &item, "id", "fc1");
    try JS.putStr(a, &item, "call_id", "call_1");
    try JS.putStr(a, &item, "name", "bash");
    try JS.putStr(a, &item, "arguments", try JS.compact(a, args));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":");
    try out.appendSlice(a, try JS.compact(a, item));
    try out.appendSlice(a, "}\n\n");
    try out.appendSlice(a, "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"model\":\"fake-model\",\"usage\":{\"input_tokens\":12,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":5,\"output_tokens_details\":{\"reasoning_tokens\":0}},\"output\":[]}}\n\n");
    return out.toOwnedSlice(a);
}

test "full agent turn: bash tool, spool file, journal, meta, and trace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-it-home-{s}", .{zhand.core.randomHex(io, a, 6) catch "000000"});
    defer zhand.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-it-work-{s}", .{zhand.core.randomHex(io, a, 6) catch "000000"});
    defer zhand.fsutil.removeTree(io, work);
    zhand.fsutil.makePath(io, work);
    zhand.env.test_home_override = home;
    defer zhand.env.test_home_override = null;

    const sse1 = try sseToolCall(a);
    const sse2 = try sseReply(a, "Done: hello");
    const sse3 = try sseReply(a, "Again done");
    const responses = [_][]const u8{ sse1, sse2, sse3 };

    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();
    var ctx = ServerCtx{ .io = io, .srv = &srv, .responses = &responses, .requests = .empty, .alloc = std.heap.c_allocator };
    defer {
        for (ctx.requests.items) |r| std.heap.c_allocator.free(r);
        ctx.requests.deinit(std.heap.c_allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, ServerCtx.run, .{&ctx});

    const api_base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{port});
    var overrides = JS.obj();
    try JS.putStr(a, &overrides, "api_base", api_base);
    try JS.putStr(a, &overrides, "model", "fake-model");
    try JS.putStr(a, &overrides, "workdir", work);
    try JS.putInt(a, &overrides, "bash_timeout_s", 10);
    const created = try zhand.session.create(io, a, work, false, overrides, true);
    const dir = switch (created) {
        .ok => |p| p,
        .err => |m| {
            std.debug.print("create failed: {s}\n", .{m});
            return error.TestUnexpectedResult;
        },
    };
    zhand.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ dir, "task.md" }), "say hello\n", null) catch {};
    var agent = try zhand.agent.Agent.init(io, a, dir);
    agent.log_to_stderr = false;
    switch (agent.run()) {
        .rc => |rc| try std.testing.expectEqual(@as(i32, 0), rc),
        .stop => |st| {
            _ = st;
            return error.TestUnexpectedResult;
        },
    }
    try std.testing.expectEqual(@as(usize, 2), ctx.requests.items.len);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[0], "\"stream\": true") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[1], "hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[1], "function_call_output") != null);
    try std.testing.expectEqualStrings("Done: hello", JS.string(agent.meta, "finish_summary").?);
    try std.testing.expectEqualStrings("done", JS.string(agent.meta, "status").?);
    try std.testing.expectEqual(@as(i64, 2), JS.intField(agent.meta, "model_calls"));
    try std.testing.expectEqual(@as(i64, 1), JS.intField(agent.meta, "tool_calls"));
    try std.testing.expectEqual(@as(i64, 1), JS.intField(agent.meta, "bash_calls"));
    try std.testing.expect(JS.truthy(JS.get(agent.meta, "transcript_sha").?));

    // Transcript contains the call, its result (with output), and the reply.
    const transcript = zhand.fsutil.readJson(io, a, try std.fs.path.join(a, &.{ dir, "transcript.json" })) orelse return error.TestUnexpectedResult;
    const items = JS.get(transcript, "items").?;
    var saw_output = false;
    var saw_reply = false;
    for (items.array.items) |it| {
        if (JS.string(it, "type")) |t| {
            if (std.mem.eql(u8, t, "function_call_output")) {
                const out = JS.string(it, "output").?;
                try std.testing.expect(std.mem.indexOf(u8, out, "hello") != null);
                try std.testing.expect(std.mem.indexOf(u8, out, "[exit 0") != null);
                saw_output = true;
            }
        }
        if (JS.string(it, "role")) |r| {
            if (std.mem.eql(u8, r, "assistant")) {
                const content = JS.get(it, "content").?;
                if (std.mem.indexOf(u8, JS.string(content.array.items[0], "text") orelse "", "Done: hello") != null) saw_reply = true;
            }
        }
    }
    try std.testing.expect(saw_output and saw_reply);
    const spool = try std.fs.path.join(a, &.{ dir, "log", "outputs", "t001_c1.txt" });
    const spool_text = zhand.fsutil.readFileNoLimit(io, a, spool) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, spool_text, "$ echo hello\n"));
    try std.testing.expect(std.mem.indexOf(u8, spool_text, "hello") != null);
    const journal = zhand.fsutil.readFileNoLimit(io, a, try std.fs.path.join(a, &.{ dir, "log", "journal.jsonl" })) orelse "";
    try std.testing.expect(std.mem.indexOf(u8, journal, "\"kind\": \"tool_call\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, journal, "\"kind\": \"tool_result\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, journal, "\"kind\": \"assistant\"") != null);

    // Trace rebuilds both requests exactly.
    const tdir = try zhand.trace.traceDir(a, dir);
    const reader = try zhand.trace.Reader.open(io, a, tdir);
    try std.testing.expectEqual(@as(usize, 2), reader.requests.items.len);
    try std.testing.expect(reader.check(1) and reader.check(2));
    // A second turn on the same session sees the earlier transcript.
    agent.log_to_stderr = false;
    const submit = agent.submit("again");
    switch (submit) {
        .ok => |o| {
            try std.testing.expect(std.mem.eql(u8, o.status, "replied") or std.mem.eql(u8, o.status, "done"));
            try std.testing.expectEqualStrings("Again done", o.summary);
        },
        .stop => return error.TestUnexpectedResult,
    }
    try group.await(io);
    try std.testing.expectEqual(@as(usize, 3), ctx.requests.items.len);
    try std.testing.expectEqualStrings("idle", JS.string(agent.meta, "status") orelse "");
}

test "agent transcript save survives bash output with invalid UTF-8" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-it-utf8-home-{s}", .{zhand.core.randomHex(io, a, 6) catch "000000"});
    defer zhand.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-it-utf8-work-{s}", .{zhand.core.randomHex(io, a, 6) catch "000000"});
    defer zhand.fsutil.removeTree(io, work);
    zhand.fsutil.makePath(io, work);
    zhand.env.test_home_override = home;
    defer zhand.env.test_home_override = null;

    const sse1 = try sseBashCall(a, "printf 'a\\377b\\n'");
    const sse2 = try sseReply(a, "Handled bytes");
    const responses = [_][]const u8{ sse1, sse2 };

    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();
    var ctx = ServerCtx{ .io = io, .srv = &srv, .responses = &responses, .requests = .empty, .alloc = std.heap.c_allocator };
    defer {
        for (ctx.requests.items) |r| std.heap.c_allocator.free(r);
        ctx.requests.deinit(std.heap.c_allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, ServerCtx.run, .{&ctx});

    var overrides = JS.obj();
    try JS.putStr(a, &overrides, "api_base", try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{port}));
    try JS.putStr(a, &overrides, "model", "fake-model");
    try JS.putStr(a, &overrides, "workdir", work);
    try JS.putInt(a, &overrides, "bash_timeout_s", 10);
    const created = try zhand.session.create(io, a, work, false, overrides, true);
    const dir = switch (created) {
        .ok => |p| p,
        .err => return error.TestUnexpectedResult,
    };
    zhand.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ dir, "task.md" }), "emit a raw byte\n", null) catch {};
    var agent = try zhand.agent.Agent.init(io, a, dir);
    agent.log_to_stderr = false;
    switch (agent.run()) {
        .rc => |rc| try std.testing.expectEqual(@as(i32, 0), rc),
        .stop => return error.TestUnexpectedResult,
    }
    try group.await(io);
    try std.testing.expectEqual(@as(usize, 2), ctx.requests.items.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(ctx.requests.items[1]));
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[1], "a\\ufffdb") != null);

    const tpath = try std.fs.path.join(a, &.{ dir, "transcript.json" });
    const raw_transcript = zhand.fsutil.readFileNoLimit(io, a, tpath) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.unicode.utf8ValidateSlice(raw_transcript));
    try std.testing.expect(std.mem.indexOf(u8, raw_transcript, "a\xef\xbf\xbdb") != null);
    const transcript = try JS.parse(a, raw_transcript);
    var saw_output = false;
    for (JS.get(transcript, "items").?.array.items) |it| {
        if (std.mem.eql(u8, JS.string(it, "type") orelse "", "function_call_output")) {
            const out = JS.string(it, "output").?;
            try std.testing.expect(std.unicode.utf8ValidateSlice(out));
            try std.testing.expect(std.mem.indexOf(u8, out, "a\xef\xbf\xbdb") != null);
            saw_output = true;
        }
    }
    try std.testing.expect(saw_output);
}

test "agent recovers from an edited transcript" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-it-home2-{s}", .{zhand.core.randomHex(io, a, 6) catch "000000"});
    defer zhand.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-it-work2-{s}", .{zhand.core.randomHex(io, a, 6) catch "000000"});
    defer zhand.fsutil.removeTree(io, work);
    zhand.fsutil.makePath(io, work);
    zhand.env.test_home_override = home;
    defer zhand.env.test_home_override = null;
    const d = try std.fmt.allocPrint(a, "/tmp/zhand-it-agent2-{s}", .{zhand.core.randomHex(io, a, 6) catch "000000"});
    defer zhand.fsutil.removeTree(io, d);
    var agent = try zhand.agent.Agent.init(io, a, d);
    agent.log_to_stderr = false;
    agent.items.array.append(try zhand.providers.userText(a, .responses, "one")) catch {};
    agent.saveTranscript(true);
    // Edit the file externally: shrink to one assistant note.
    var edited = JS.obj();
    var items = JS.arr(a);
    items.array.append(try JS.parse(a, "[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"edited\"}]}]")) catch {};
    const parsed_edit = try JS.parse(a, "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"edited\"}]}");
    items.array.clearRetainingCapacity();
    try items.array.append(parsed_edit);
    try JS.put(a, &edited, "items", items);
    _ = try zhand.fsutil.writeJson(io, a, try std.fs.path.join(a, &.{ d, "transcript.json" }), edited);
    agent.loadTranscriptIfEdited("between turns");
    try std.testing.expectEqual(@as(usize, 1), agent.items.array.items.len);
    try std.testing.expectEqualStrings("edited", agent.items.array.items[0].object.get("content").?.array.items[0].object.get("text").?.string);
    try std.testing.expect(agent.edited_pending);
    try std.testing.expectEqual(@as(i64, 1), JS.intField(agent.meta, "transcript_edits"));
}

test "compaction end-to-end archives originals and reduces transcript" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-it-home3-{s}", .{zhand.core.randomHex(io, a, 6) catch "000000"});
    defer zhand.fsutil.removeTree(io, home);
    const work = try std.fmt.allocPrint(a, "/tmp/zhand-it-work3-{s}", .{zhand.core.randomHex(io, a, 6) catch "000000"});
    defer zhand.fsutil.removeTree(io, work);
    zhand.fsutil.makePath(io, work);
    zhand.env.test_home_override = home;
    defer zhand.env.test_home_override = null;

    var s1_buf: std.ArrayList(u8) = .empty;
    defer s1_buf.deinit(a);
    try s1_buf.appendSlice(a, "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc1\",\"call_id\":\"call_1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"python3 -c 'print(\\\\\\\"x\\\\\\\"*100)'\\\",\\\"description\\\":\\\"Print x\\\"}\"}}\n\n");
    try s1_buf.appendSlice(a, "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"model\":\"fake-model\",\"usage\":{\"input_tokens\":10,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":5,\"output_tokens_details\":{\"reasoning_tokens\":0}},\"output\":[]}}\n\n");
    const sse1 = try s1_buf.toOwnedSlice(a);
    const long_reply = try a.alloc(u8, 2400);
    @memset(long_reply, 'y');
    const sse2 = try sseReply(a, long_reply);
    const sse3 = try sseReply(a, "short summary");
    const sse4 = try sseReply(a, "DONE");
    const responses = [_][]const u8{ sse1, sse2, sse3, sse4 };

    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();
    var ctx = ServerCtx{ .io = io, .srv = &srv, .responses = &responses, .requests = .empty, .alloc = std.heap.c_allocator };
    defer {
        for (ctx.requests.items) |r| std.heap.c_allocator.free(r);
        ctx.requests.deinit(std.heap.c_allocator);
    }
    var group: Io.Group = .init;
    try group.concurrent(io, ServerCtx.run, .{&ctx});

    var overrides = JS.obj();
    try JS.putStr(a, &overrides, "api_base", try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{port}));
    try JS.putStr(a, &overrides, "model", "fake-model");
    try JS.putStr(a, &overrides, "workdir", work);
    try JS.putInt(a, &overrides, "bash_timeout_s", 10);
    const compaction_cfg = try JS.parse(a, "{\"enabled\":true,\"threshold_tokens\":400,\"keep_recent_tokens\":1}");
    try JS.put(a, &overrides, "compaction", compaction_cfg);
    const created = try zhand.session.create(io, a, work, false, overrides, true);
    const dir = switch (created) {
        .ok => |p| p,
        .err => return error.TestUnexpectedResult,
    };
    zhand.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ dir, "task.md" }), "first turn\n", null) catch {};
    var agent = try zhand.agent.Agent.init(io, a, dir);
    agent.log_to_stderr = false;
    switch (agent.run()) {
        .rc => |rc| try std.testing.expectEqual(@as(i32, 0), rc),
        .stop => return error.TestUnexpectedResult,
    }
    // A second turn crosses the threshold and compacts the first turn's history.
    switch (agent.submit("again")) {
        .ok => |o| try std.testing.expectEqualStrings("DONE", o.summary),
        .stop => return error.TestUnexpectedResult,
    }
    try group.await(io);
    try std.testing.expectEqual(@as(usize, 4), ctx.requests.items.len);
    try std.testing.expect(std.mem.indexOf(u8, ctx.requests.items[2], "context summarization assistant") != null);
    const transcript = zhand.fsutil.readJson(io, a, try std.fs.path.join(a, &.{ dir, "transcript.json" })) orelse return error.TestUnexpectedResult;
    const items = JS.get(transcript, "items").?;
    const first_text = items.array.items[0].object.get("content").?.array.items[0].object.get("text").?.string;
    try std.testing.expect(std.mem.startsWith(u8, first_text, zhand.compaction.PREFIX));
    try std.testing.expect(std.mem.indexOf(u8, first_text, "short summary") != null);
    const journal = zhand.fsutil.readFileNoLimit(io, a, try std.fs.path.join(a, &.{ dir, "log", "journal.jsonl" })) orelse "";
    try std.testing.expect(std.mem.indexOf(u8, journal, "\"kind\": \"compaction\"") != null);
    var found_archive = false;
    const out_dir = try std.fs.path.join(a, &.{ dir, "log", "outputs" });
    if (Io.Dir.cwd().openDir(io, out_dir, .{ .iterate = true })) |d0| {
        var d = d0;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |entry| {
            if (std.mem.startsWith(u8, entry.name, "compaction-")) found_archive = true;
        }
    } else |_| {}
    try std.testing.expect(found_archive);
    try std.testing.expectEqualStrings("idle", JS.string(agent.meta, "status") orelse "");
}

const StalledServer = struct {
    io: Io,
    srv: Io.net.Server,
    accepted: std.atomic.Value(bool) = .init(false),
    hold: std.atomic.Value(bool) = .init(true),

    fn run(ctx: *StalledServer) void {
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
        ctx.accepted.store(true, .release);
        // Hold the response open until the test finishes (or 3s as a regression fallback so a
        // broken cancellation path fails on timing instead of hanging the suite).
        const start = zhand.core.now();
        while (ctx.hold.load(.acquire) and zhand.core.now() - start < 3.0) {
            ctx.io.sleep(.fromMilliseconds(10), .awake) catch break;
        }
        if (ctx.hold.load(.acquire)) {
            var wbuf: [512]u8 = undefined;
            var w = stream.writer(ctx.io, &wbuf);
            w.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}") catch {};
            w.interface.flush() catch {};
        }
    }
};

const StalledClient = struct {
    io: Io,
    url: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    elapsed_ms: std.atomic.Value(u64) = .init(0),

    fn run(ctx: *StalledClient) void {
        const start = zhand.core.now();
        const pe = zhand.providers.http.post(ctx.io, std.heap.c_allocator, ctx.url, &.{}, "{\"x\":1}") catch {
            ctx.done.store(true, .release);
            return;
        };
        switch (pe) {
            .response => |resp| resp.deinit(),
            .cancelled => ctx.cancelled.store(true, .release),
            else => {},
        }
        const ms: u64 = @intFromFloat(@max((zhand.core.now() - start) * 1000.0, 0.0));
        ctx.elapsed_ms.store(ms, .release);
        ctx.done.store(true, .release);
    }
};

test "cancelling a stalled model response unblocks promptly" {
    const io = std.testing.io;
    zhand.core.installSigint(io);
    defer zhand.core.clear();
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var sctx = StalledServer{ .io = io, .srv = srv };
    var srv_thread = try std.Thread.spawn(.{}, StalledServer.run, .{&sctx});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/chat/completions", .{srv.socket.address.getPort()});
    var cctx = StalledClient{ .io = io, .url = url };
    var client_thread = try std.Thread.spawn(.{}, StalledClient.run, .{&cctx});
    defer {
        sctx.hold.store(false, .release);
        srv_thread.join();
        client_thread.join();
    }
    const wait_start = zhand.core.now();
    while (!sctx.accepted.load(.acquire) and !cctx.done.load(.acquire) and zhand.core.now() - wait_start < 3.0) {
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(sctx.accepted.load(.acquire));
    const cancel_start = zhand.core.now();
    zhand.core.request();
    while (!cctx.done.load(.acquire) and zhand.core.now() - cancel_start < 2.0) {
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(cctx.done.load(.acquire));
    const cancel_ms: u64 = @intFromFloat(@max((zhand.core.now() - cancel_start) * 1000.0, 0.0));
    try std.testing.expect(cctx.cancelled.load(.acquire));
    try std.testing.expect(cancel_ms < 1000);
    try std.testing.expect(cctx.elapsed_ms.load(.acquire) < 1000);
}
