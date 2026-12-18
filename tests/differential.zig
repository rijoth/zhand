//! Live differential conformance against the Rust reference in Orig/ for legacy single-agent
//! flags-off behavior. Both binaries run the same container session against the same fake
//! Responses server; volatile ids/timestamps/version stamps are normalized, everything else must
//! match byte-for-byte.
const std = @import("std");
const Io = std.Io;
const tk = @import("tokencode");
const JS = tk.json;
const J = JS.J;
const exe_path = @import("build_options").exe_path;
const ref_bin = @import("build_options").ref_bin;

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

const Snapshot = struct {
    rc: u8,
    stdout: []const u8,
    stderr: []const u8,
    transcript: []const u8,
    meta: []const u8,
    journal: []const u8,
};

fn removeEnvPrefixes(a: std.mem.Allocator, map: anytype) void {
    var doomed: std.ArrayList([]const u8) = .empty;
    defer doomed.deinit(a);
    for (map.keys()) |k| {
        if (std.mem.startsWith(u8, k, "FREEHAND_") or std.mem.startsWith(u8, k, "OPENAI_") or std.mem.startsWith(u8, k, "ANTHROPIC_") or std.mem.startsWith(u8, k, "TOKENCODE_")) doomed.append(a, k) catch {};
    }
    for (doomed.items) |k| _ = map.array_hash_map.fetchOrderedRemove(k);
}

fn runOne(io: Io, a: std.mem.Allocator, root: []const u8, binary: []const u8, api_base: []const u8) !Snapshot {
    tk.fsutil.removeTree(io, root);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    const work = try std.fs.path.join(a, &.{ root, "home", "work" });
    const empty = try std.fs.path.join(a, &.{ root, "empty" });
    const session = try std.fs.path.join(a, &.{ root, "session" });
    tk.fsutil.makePath(io, work);
    tk.fsutil.makePath(io, empty);
    tk.fsutil.makePath(io, session);
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ session, "prompt.md" }), tk.session.PROMPT, null);
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ session, "task.md" }), "say hi\n", null);
    const cfg = try std.fmt.allocPrint(a, "{{\"api_base\":\"{s}\",\"model\":\"fake-model\",\"workdir\":\"{s}\",\"provider\":\"openai-responses\",\"api_key_env\":\"DIFF_KEY\",\"auth\":\"api_key\",\"bash_timeout_s\":20}}\n", .{ api_base, work });
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ session, "config.json" }), cfg, null);

    var env_map = try std.process.Environ.createMap(std.testing.environ, a);
    defer env_map.deinit();
    removeEnvPrefixes(a, &env_map);
    try env_map.put("HOME", empty);
    try env_map.put("FREEHAND_HOME", home);
    try env_map.put("FREEHAND_SESSION", session);
    try env_map.put("DIFF_KEY", "sk-test");
    try env_map.put("TZ", "UTC");
    try env_map.put("LANG", "C.UTF-8");
    const res = try std.process.run(a, io, .{
        .argv = &.{ binary, "runtime" },
        .cwd = .{ .path = work },
        .environ_map = &env_map,
        .stdout_limit = .limited(2_000_000),
        .stderr_limit = .limited(2_000_000),
    });
    const rc: u8 = if (res.term == .exited) res.term.exited else 1;
    return .{
        .rc = rc,
        .stdout = res.stdout,
        .stderr = res.stderr,
        .transcript = tk.fsutil.readFileNoLimit(io, a, try std.fs.path.join(a, &.{ session, "transcript.json" })) orelse "",
        .meta = tk.fsutil.readFileNoLimit(io, a, try std.fs.path.join(a, &.{ session, ".state", "meta.json" })) orelse "",
        .journal = tk.fsutil.readFileNoLimit(io, a, try std.fs.path.join(a, &.{ session, "log", "journal.jsonl" })) orelse "",
    };
}

/// Replaces wall-clock tool durations such as `[exit 0, 0.1s]`; the two processes cannot share
/// the same millisecond timing while everything else about the output must match.
fn normalizeTiming(a: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, "[exit ")) |start| {
        try out.appendSlice(a, text[i..start]);
        const close = std.mem.indexOfScalarPos(u8, text, start, ']') orelse {
            try out.appendSlice(a, text[start..]);
            return out.toOwnedSlice(a);
        };
        const inner = text[start..close];
        if (std.mem.indexOf(u8, inner, "s]") != null or std.mem.indexOfScalar(u8, inner, ',') != null) {
            if (std.mem.indexOfScalar(u8, inner, ',')) |comma| {
                try out.appendSlice(a, inner[0 .. comma + 2]);
                try out.appendSlice(a, "<time>s]");
            } else try out.appendSlice(a, text[start .. close + 1]);
        } else try out.appendSlice(a, text[start .. close + 1]);
        i = close + 1;
    }
    try out.appendSlice(a, text[i..]);
    return out.toOwnedSlice(a);
}

fn normalizeBody(a: std.mem.Allocator, body: []const u8) ![]u8 {
    const timed = try normalizeTiming(a, body);
    const needle = "\"prompt_cache_key\": \"";
    if (std.mem.indexOf(u8, timed, needle)) |at| {
        const start = at + needle.len;
        if (std.mem.indexOfScalarPos(u8, timed, start, '"')) |end| {
            return std.fmt.allocPrint(a, "{s}<session>{s}", .{ timed[0..start], timed[end..] });
        }
    }
    return timed;
}

fn normalizeStderr(a: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try out.append(a, '\n');
        first = false;
        if (line.len >= 9 and line[2] == ':' and line[5] == ':' and line[8] == ' ') {
            try out.appendSlice(a, "TIME ");
            try out.appendSlice(a, line[9..]);
        } else try out.appendSlice(a, line);
    }
    return out.toOwnedSlice(a);
}

fn normalizeMeta(a: std.mem.Allocator, raw: []const u8) ![]u8 {
    return normalizeMetaOpts(a, raw, false);
}

fn normalizeMetaOpts(a: std.mem.Allocator, raw: []const u8, placeholder_sha: bool) ![]u8 {
    const value = JS.parseMaybe(a, raw) orelse return a.dupe(u8, raw);
    if (value != .object) return a.dupe(u8, raw);
    var it = value.object.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        if (std.mem.eql(u8, key, "t0") or std.mem.eql(u8, key, "elapsed_s") or std.mem.eql(u8, key, "model_latency_s")) {
            e.value_ptr.* = JS.float(0.0);
        } else if (std.mem.eql(u8, key, "session_id")) {
            e.value_ptr.* = JS.str("SESSION");
        } else if (std.mem.eql(u8, key, "src_hash")) {
            e.value_ptr.* = JS.str("tokencode");
        } else if (placeholder_sha and std.mem.eql(u8, key, "transcript_sha")) {
            e.value_ptr.* = JS.str("SHA");
        }
    }
    return JS.default(a, value);
}

fn normalizeJournal(a: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (JS.parseMaybe(a, line)) |parsed| {
            var value = parsed;
            if (value == .object) {
                var oit = value.object.iterator();
                while (oit.next()) |e| {
                    if (std.mem.eql(u8, e.key_ptr.*, "ts") or std.mem.eql(u8, e.key_ptr.*, "latency_s") or std.mem.eql(u8, e.key_ptr.*, "duration_s")) {
                        e.value_ptr.* = JS.float(0.0);
                    }
                }
                try out.appendSlice(a, try JS.default(a, value));
            } else try out.appendSlice(a, line);
        } else try out.appendSlice(a, line);
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

test "legacy flags-off runtime is prompt, request, transcript and state compatible with Orig" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rnd = tk.core.randomHex(io, a, 6) catch "000000";
    const root = try std.fmt.allocPrint(a, "/tmp/tokencode-diff-{s}", .{rnd});
    defer tk.fsutil.removeTree(io, root);
    const sse = try replySse(a, "hello there");
    const responses = [_][]const u8{ sse, sse };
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
    const api_base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});

    const zig = try runOne(io, a, root, exe_path, api_base);
    const orig = try runOne(io, a, root, ref_bin, api_base);
    try group.await(io);
    try std.testing.expectEqual(@as(usize, 2), ctx.requests.items.len);
    try std.testing.expectEqual(orig.rc, zig.rc);
    try std.testing.expectEqual(@as(u8, 0), zig.rc);
    try std.testing.expectEqualStrings(orig.stdout, zig.stdout);
    try std.testing.expectEqualStrings(try normalizeStderr(a, orig.stderr), try normalizeStderr(a, zig.stderr));
    try std.testing.expectEqualStrings(orig.transcript, zig.transcript);
    try std.testing.expectEqualStrings(try normalizeMeta(a, orig.meta), try normalizeMeta(a, zig.meta));
    try std.testing.expectEqualStrings(try normalizeJournal(a, orig.journal), try normalizeJournal(a, zig.journal));
    const orig_body = try normalizeBody(a, ctx.requests.items[0]);
    const zig_body = try normalizeBody(a, ctx.requests.items[1]);
    try std.testing.expectEqualStrings(orig_body, zig_body);
    // Flags-off legacy behavior must expose only the bash tool and no Phase 8-10 surfaces.
    const req = JS.parseMaybe(a, zig_body) orelse return error.TestUnexpectedResult;
    const tools = JS.get(req, "tools") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), tools.array.items.len);
    try std.testing.expectEqualStrings("bash", JS.string(tools.array.items[0], "name") orelse "");
}

test "legacy flags-off bash tool turn matches Orig request, transcript and journal" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rnd = tk.core.randomHex(io, a, 6) catch "000000";
    const root = try std.fmt.allocPrint(a, "/tmp/tokencode-diff-tool-{s}", .{rnd});
    defer tk.fsutil.removeTree(io, root);
    const args_json = "{\"command\":\"echo hello\",\"description\":\"Print greeting\"}";
    const call = try callSse(a, "bash", args_json, "call_1");
    const reply = try replySse(a, "done");
    const responses = [_][]const u8{ call, reply, call, reply };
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
    const api_base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});

    const zig = try runOne(io, a, root, exe_path, api_base);
    const orig = try runOne(io, a, root, ref_bin, api_base);
    try group.await(io);
    try std.testing.expectEqual(@as(usize, 4), ctx.requests.items.len);
    try std.testing.expectEqual(@as(u8, 0), orig.rc);
    try std.testing.expectEqual(orig.rc, zig.rc);
    try std.testing.expectEqualStrings(orig.stdout, zig.stdout);
    try std.testing.expectEqualStrings(try normalizeStderr(a, orig.stderr), try normalizeStderr(a, zig.stderr));
    try std.testing.expectEqualStrings(try normalizeTiming(a, orig.transcript), try normalizeTiming(a, zig.transcript));
    try std.testing.expectEqualStrings(try normalizeMetaOpts(a, orig.meta, true), try normalizeMetaOpts(a, zig.meta, true));
    try std.testing.expectEqualStrings(try normalizeJournal(a, orig.journal), try normalizeJournal(a, zig.journal));
    for (0..2) |round| {
        const orig_body = try normalizeBody(a, ctx.requests.items[round]);
        const zig_body = try normalizeBody(a, ctx.requests.items[round + 2]);
        try std.testing.expectEqualStrings(orig_body, zig_body);
    }
    // The follow-up request must include the actual tool output and status line identically.
    const follow = try normalizeBody(a, ctx.requests.items[3]);
    try std.testing.expect(std.mem.indexOf(u8, follow, "function_call_output") != null);
    try std.testing.expect(std.mem.indexOf(u8, follow, "hello\\n[exit 0, <time>s]") != null);
}
