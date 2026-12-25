//! OpenAI Responses API (also the ChatGPT sign-in route). The transcript is the `input` item list.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("../json.zig");
const J = JS.J;
const providers = @import("../providers.zig");
const http = @import("http.zig");
const sse = @import("sse.zig");
const config = @import("../config.zig");

fn pick(a: Allocator, item: J, keys: []const []const u8) !J {
    var kept = JS.obj();
    for (keys) |key| {
        if (JS.get(item, key)) |v| try kept.object.put(a, key, v);
    }
    return kept;
}

pub fn digest(a: Allocator, resp: J, keep_reasoning: bool) !providers.Digest {
    var kept = std.ArrayList(J).empty;
    defer kept.deinit(a);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(a);
    const output = JS.get(resp, "output") orelse .null;
    if (output == .array) {
        for (output.array.items) |it| {
            const t = JS.string(it, "type") orelse "";
            if (std.mem.eql(u8, t, "reasoning")) {
                if (keep_reasoning and JS.truthy(JS.get(it, "encrypted_content") orelse .null)) {
                    try kept.append(a, try pick(a, it, &.{ "type", "id", "summary", "encrypted_content", "content" }));
                }
            } else if (std.mem.eql(u8, t, "message") and std.mem.eql(u8, JS.string(it, "role") orelse "", "user")) {
                try kept.append(a, it);
            } else if (std.mem.eql(u8, t, "message")) {
                var o = JS.obj();
                try JS.putStr(a, &o, "type", "message");
                try JS.put(a, &o, "role", if (JS.get(it, "role")) |r| (if (r == .null) JS.str("assistant") else r) else JS.str("assistant"));
                try JS.put(a, &o, "id", JS.get(it, "id") orelse .null);
                try JS.put(a, &o, "content", JS.get(it, "content") orelse JS.arr(a));
                try kept.append(a, o);
                const part_text = try providers.textOf(a, JS.get(it, "content") orelse .null);
                try text_buf.appendSlice(a, part_text);
            } else if (std.mem.eql(u8, t, "function_call")) {
                try kept.append(a, try pick(a, it, &.{ "type", "id", "call_id", "name", "arguments" }));
            } else {
                try kept.append(a, it);
            }
        }
    }
    var calls = std.ArrayList(providers.ToolCall).empty;
    defer calls.deinit(a);
    if (output == .array) {
        for (output.array.items) |it| {
            if (JS.string(it, "type")) |t| {
                if (std.mem.eql(u8, t, "function_call")) {
                    const args = JS.string(it, "arguments") orelse "";
                    try calls.append(a, .{
                        .call_id = JS.get(it, "call_id") orelse .null,
                        .name = JS.get(it, "name") orelse .null,
                        .arguments = if (args.len == 0) "{}" else args,
                    });
                }
            }
        }
    }
    return .{
        .items = try kept.toOwnedSlice(a),
        .calls = try calls.toOwnedSlice(a),
        .text = try text_buf.toOwnedSlice(a),
    };
}

pub fn openCalls(a: Allocator, items: []const J) ![]J {
    var answered: std.StringHashMapUnmanaged(void) = .empty;
    defer answered.deinit(a);
    for (items) |it| {
        if (JS.string(it, "type")) |t| {
            if (std.mem.eql(u8, t, "function_call_output")) {
                const key = try providers.idKeyPub(a, JS.get(it, "call_id") orelse .null);
                try answered.put(a, key, {});
            }
        }
    }
    var out: std.ArrayList(J) = .empty;
    defer out.deinit(a);
    for (items) |it| {
        if (JS.string(it, "type")) |t| {
            if (std.mem.eql(u8, t, "function_call")) {
                const cid = JS.get(it, "call_id") orelse .null;
                const key = try providers.idKeyPub(a, cid);
                if (!answered.contains(key)) try out.append(a, cid);
            }
        }
    }
    return out.toOwnedSlice(a);
}

pub fn pairCalls(a: Allocator, items: *J, text: []const u8) !usize {
    if (items.* != .array) return 0;
    var have: std.StringHashMapUnmanaged(void) = .empty;
    defer have.deinit(a);
    for (items.array.items) |it| {
        if (JS.string(it, "type")) |t| {
            if (std.mem.eql(u8, t, "function_call_output")) {
                try have.put(a, try providers.idKeyPub(a, JS.get(it, "call_id") orelse .null), {});
            }
        }
    }
    var out = std.ArrayList(J).empty;
    defer out.deinit(a);
    var pending: std.ArrayList(J) = .empty;
    defer pending.deinit(a);
    var added: usize = 0;

    for (items.array.items) |it| {
        const kind = JS.string(it, "type") orelse "";
        if (pending.items.len != 0 and !std.mem.eql(u8, kind, "function_call") and !std.mem.eql(u8, kind, "function_call_output")) {
            added += pending.items.len;
            for (pending.items) |c| {
                var o = JS.obj();
                try JS.putStr(a, &o, "type", "function_call_output");
                try JS.put(a, &o, "call_id", c);
                try JS.putStr(a, &o, "output", text);
                try out.append(a, o);
            }
            pending.clearRetainingCapacity();
        }
        if (std.mem.eql(u8, kind, "function_call")) {
            const cid = JS.get(it, "call_id") orelse .null;
            const key = try providers.idKeyPub(a, cid);
            if (!have.contains(key)) try pending.append(a, cid);
        }
        try out.append(a, it);
    }
    if (pending.items.len != 0) {
        added += pending.items.len;
        for (pending.items) |c| {
            var o = JS.obj();
            try JS.putStr(a, &o, "type", "function_call_output");
            try JS.put(a, &o, "call_id", c);
            try JS.putStr(a, &o, "output", text);
            try out.append(a, o);
        }
    }
    var new_items = JS.arr(a);
    for (out.items) |it| new_items.array.append(it) catch {};
    items.* = new_items;
    return added;
}

fn sendable(a: Allocator, items: []const J) !J {
    var out = JS.arr(a);
    for (items) |it| {
        const t = JS.string(it, "type") orelse "";
        if (std.mem.eql(u8, t, "reasoning") and !JS.truthy(JS.get(it, "encrypted_content") orelse .null)) continue;
        var copy = try JS.clone(a, it);
        if (copy == .object and (std.mem.eql(u8, t, "message") or std.mem.eql(u8, t, "reasoning") or std.mem.eql(u8, t, "function_call"))) {
            _ = copy.object.orderedRemove("id");
        }
        try out.array.append(copy);
    }
    return out;
}

pub fn body(a: Allocator, req: providers.Request, plan: bool) !J {
    const cfg = req.cfg;
    const effort = try cfg.textOr(a, "reasoning_effort", "medium");
    var req_body = JS.obj();
    try JS.putStr(a, &req_body, "model", try providers.deployment(a, cfg.model(), cfg.get("accounts")));
    try JS.putStr(a, &req_body, "instructions", req.prompt);
    try JS.put(a, &req_body, "input", try sendable(a, req.items));
    try JS.put(a, &req_body, "tools", req.tools);
    try JS.putBool(a, &req_body, "parallel_tool_calls", cfg.flag("parallel_tool_calls", true));
    var reasoning = JS.obj();
    try JS.putStr(a, &reasoning, "effort", effort);
    if (cfg.isSet("reasoning_summary")) try JS.put(a, &reasoning, "summary", cfg.get("reasoning_summary"));
    try JS.put(a, &req_body, "reasoning", reasoning);
    try JS.putBool(a, &req_body, "store", false);
    var include = JS.arr(a);
    try include.array.append(JS.str("reasoning.encrypted_content"));
    try JS.put(a, &req_body, "include", include);
    try JS.putBool(a, &req_body, "stream", cfg.flag("stream", true) or plan);
    if (cfg.flag("prompt_cache_key", true)) try JS.putStr(a, &req_body, "prompt_cache_key", req.session_id);
    if (!plan) {
        if (cfg.number("max_output_tokens")) |n| try JS.putInt(a, &req_body, "max_output_tokens", @intFromFloat(n));
    }
    return req_body;
}

const StreamCtx = struct {
    a: Allocator,
    ex: providers.Exchange,
    items: std.ArrayList(IndexedItem) = .empty,
    result: ?J = null,
    err: ?providers.SendError = null,

    const IndexedItem = struct { index: i64, item: J };

    fn onEvent(ctx: *StreamCtx, event: ?[]const u8, data: []const u8) anyerror!bool {
        const a = ctx.a;
        if (std.mem.eql(u8, std.mem.trim(u8, data, " \t\r\n"), "[DONE]")) return true;
        const d = JS.parse(a, data) catch return false;
        var kind: []const u8 = "";
        if (JS.string(d, "type")) |t| {
            if (t.len != 0) kind = t;
        }
        if (kind.len == 0) kind = event orelse "";
        if (ctx.ex.onStream(a, kind, d)) |e| {
            ctx.err = e;
            return true;
        }
        if (std.mem.eql(u8, kind, "response.output_item.done")) {
            if (JS.get(d, "item")) |item| {
                if (item == .object) {
                    const idx = if (JS.get(d, "output_index")) |v| JS.intOf(v) else @as(i64, @intCast(ctx.items.items.len));
                    try ctx.items.append(a, .{ .index = idx, .item = item });
                }
            }
        } else if (std.mem.eql(u8, kind, "response.completed") or std.mem.eql(u8, kind, "response.incomplete")) {
            var fin: J = if (JS.get(d, "response")) |r| (if (r == .object) r else JS.obj()) else JS.obj();
            if (ctx.items.items.len != 0) {
                std.mem.sort(IndexedItem, ctx.items.items, {}, struct {
                    fn less(_: void, x: IndexedItem, y: IndexedItem) bool {
                        return x.index < y.index;
                    }
                }.less);
                var out = JS.arr(a);
                for (ctx.items.items) |x| try out.array.append(x.item);
                try fin.object.put(a, "output", out);
            }
            ctx.result = fin;
            return true;
        } else if (std.mem.eql(u8, kind, "response.failed")) {
            var err = JS.getPath(d, &.{ "response", "error" }) orelse JS.obj();
            if (err == .null or !JS.truthy(err)) err = JS.obj();
            var code: ?[]const u8 = null;
            if (JS.string(err, "code")) |c| code = c;
            var wrapped = JS.obj();
            try JS.put(a, &wrapped, "error", err);
            ctx.err = providers.streamFailure(a, code, try JS.default(a, wrapped));
            return true;
        } else if (std.mem.eql(u8, kind, "error")) {
            var code: ?[]const u8 = JS.string(d, "code");
            if (code == null or code.?.len == 0) code = JS.string(JS.get(d, "error") orelse .null, "code");
            ctx.err = providers.streamFailure(a, code, data);
            return true;
        }
        return false;
    }
};

fn readFailure(a: Allocator, err: anyerror) providers.SendError {
    if (@import("../core.zig").requested()) return .cancelled;
    if (std.mem.eql(u8, @errorName(err), "StreamTooLong")) return .{ .interrupted = a.dupe(u8, "an event was too large") catch "stream error" };
    const net = http.classifyErr(a, err);
    return .{ .interrupted = net.problem(a) catch "the connection failed" };
}

pub fn readStream(a: Allocator, reader: *Io.Reader, ex: providers.Exchange) !providers.Result {
    var ctx = StreamCtx{ .a = a, .ex = ex };
    defer ctx.items.deinit(a);
    sse.forEach(a, reader, &ctx, StreamCtx.onEvent) catch |e| {
        return .{ .err = readFailure(a, e) };
    };
    if (@import("../core.zig").requested()) return .{ .err = .cancelled };
    if (ctx.err) |e| return .{ .err = e };
    if (ctx.result) |r| return .{ .ok = r };
    return .{ .err = .{ .interrupted = try a.dupe(u8, "the stream ended before response.completed") } };
}

pub fn decodeError(a: Allocator, text: []const u8) []u8 {
    _ = text;
    return a.dupe(u8, "Expecting value: line 1 column 1 (char 0)") catch "";
}

pub fn readReply(a: Allocator, resp: *http.Response, streamed: bool, ex: providers.Exchange) !providers.Result {
    const is_sse = std.mem.indexOf(u8, resp.content_type, "event-stream") != null;
    const is_json = std.mem.indexOf(u8, resp.content_type, "json") != null;
    if (is_sse or (streamed and !is_json)) {
        var r = try readStream(a, resp.reader(), ex);
        if (r == .err and r.err == .stream_failure and r.err.stream_failure.retry_after == null) {
            r.err.stream_failure.retry_after = resp.retry_after;
        }
        return r;
    }
    const text = resp.readAll(a, 10_000_000) catch |e| return .{ .err = readFailure(a, e) };
    if (@import("../core.zig").requested()) return .{ .err = .cancelled };
    const data = JS.parse(a, text) catch return .{ .err = .{ .unparseable = decodeError(a, text) } };
    return .{ .ok = data };
}

pub fn send(io: Io, a: Allocator, req: providers.Request, ex: providers.Exchange) !providers.Result {
    const cfg = req.cfg;
    const req_body = try body(a, req, req.chatgpt);
    var headers_buf = std.ArrayList(std.http.Header).empty;
    defer headers_buf.deinit(a);
    try headers_buf.append(a, .{ .name = "Content-Type", .value = "application/json" });
    if (req.token) |token| {
        try headers_buf.append(a, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{token}) });
    }
    if (cfg.flag("prompt_cache_key", true)) {
        try headers_buf.append(a, .{ .name = "session_id", .value = try @import("../core.zig").dashedUuid(a, req.session_id) });
    }
    const base = std.mem.trimEnd(u8, try cfg.textOr(a, "api_base", ""), "/");
    const url = try std.fmt.allocPrint(a, "{s}/responses", .{base});
    ex.sending(a, req_body, "input", null);
    const body_bytes = try JS.default(a, req_body);
    const pe = try http.post(io, a, url, headers_buf.items, body_bytes);
    var resp = switch (pe) {
        .response => |r| r,
        else => return .{ .err = providers.mapPostError(a, pe) },
    };
    defer resp.deinit();
    const streamed = JS.truthy(JS.get(req_body, "stream") orelse .null);
    const out = try readReply(a, resp, streamed, ex);
    if (out == .err) return out;
    return providers.checkJsonReply(a, out.ok, struct {
        fn complete(d: J) bool {
            const status = JS.string(d, "status") orelse "";
            if (!std.mem.eql(u8, status, "completed") and !std.mem.eql(u8, status, "incomplete")) return false;
            if (JS.get(d, "output")) |o| {
                if (o != .array) return false;
            }
            return true;
        }
    }.complete);
}
