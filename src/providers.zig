//! Model providers: how the transcript is sent to an API and how the reply is added back to it.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const config = @import("config.zig");
const core = @import("core.zig");
pub const http = @import("providers/http.zig");
pub const responses = @import("providers/responses.zig");
pub const anthropic = @import("providers/anthropic.zig");
pub const chat = @import("providers/chat.zig");
pub const convert = @import("providers/convert.zig");
pub const sse = @import("providers/sse.zig");

pub const IMAGE_REMOVED = "[harness] an attached image was removed because the API rejected it as invalid image data]";

pub const Kind = enum {
    responses,
    anthropic,
    chat,

    pub fn parse(s: ?[]const u8) !Kind {
        const n = s orelse "";
        if (n.len == 0 or std.mem.eql(u8, n, "openai-responses")) return .responses;
        if (std.mem.eql(u8, n, "anthropic")) return .anthropic;
        if (std.mem.eql(u8, n, "openai-chat")) return .chat;
        return error.UnknownProvider;
    }

    pub fn of(cfg: *const config.Config) !Kind {
        const v = cfg.get("provider");
        return switch (v) {
            .null => .responses,
            .string => |s| parse(s),
            else => .responses,
        };
    }

    pub fn name(self: Kind) []const u8 {
        return switch (self) {
            .responses => "openai-responses",
            .anthropic => "anthropic",
            .chat => "openai-chat",
        };
    }

    pub fn apiBase(self: Kind) []const u8 {
        return switch (self) {
            .responses => "https://api.openai.com/v1",
            .anthropic => "https://api.anthropic.com",
            .chat => "",
        };
    }

    pub fn apiKeyEnv(self: Kind) []const u8 {
        return switch (self) {
            .anthropic => "ANTHROPIC_API_KEY",
            else => "OPENAI_API_KEY",
        };
    }

    pub fn imagePart(self: Kind) []const u8 {
        return switch (self) {
            .responses => "an input_image part",
            .anthropic => "an image block",
            .chat => "an image_url part",
        };
    }
};

pub const NAMES = [_][]const u8{ "openai-responses", "anthropic", "openai-chat" };

pub const ToolCall = struct {
    call_id: J,
    name: J,
    arguments: []const u8,
    invalid: ?[]const u8 = null,

    pub fn nameStr(self: ToolCall) []const u8 {
        return switch (self.name) {
            .string => |s| s,
            .null => "None",
            else => "",
        };
    }
};

pub const Digest = struct {
    items: []J,
    calls: []ToolCall,
    text: []const u8,
};

pub const StatusErr = struct {
    status: u16,
    body: []const u8,
    retry_after: ?f64 = null,
};

pub const StreamErr = struct {
    code: ?[]const u8,
    body: []const u8,
    retry_after: ?f64 = null,
};

pub const SendError = union(enum) {
    status: StatusErr,
    stream_failure: StreamErr,
    interrupted: []const u8,
    network: http.NetError,
    unparseable: []const u8,
    fatal: []const u8,
    cancelled,

    pub fn retryAfterMs(a: Allocator, body: []const u8) ?f64 {
        if (body.len == 0) return null;
        const data = JS.parseMaybe(a, body) orelse return null;
        const err = if (JS.get(data, "error")) |e| (if (JS.truthy(e)) e else data) else data;
        if (JS.get(err, "retry_after_ms")) |v| {
            if (JS.number(v)) |ms| return @max(ms / 1000.0, 0.0);
        }
        return null;
    }
};

pub const Result = union(enum) {
    ok: J,
    err: SendError,
};

pub fn streamFailure(a: Allocator, code: ?[]const u8, body: []const u8) SendError {
    return .{ .stream_failure = .{ .code = code, .body = body, .retry_after = SendError.retryAfterMs(a, body) } };
}

pub const Exchange = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        sending: *const fn (ctx: *anyopaque, a: Allocator, body: J, key: []const u8, cache_points: ?[]const usize) void,
        on_stream: *const fn (ctx: *anyopaque, a: Allocator, kind: []const u8, data: J) ?SendError,
        cancelled: *const fn (ctx: *anyopaque) bool,
    };

    pub fn sending(self: Exchange, a: Allocator, body: J, key: []const u8, cache_points: ?[]const usize) void {
        self.vtable.sending(self.ctx, a, body, key, cache_points);
    }

    pub fn onStream(self: Exchange, a: Allocator, kind: []const u8, data: J) ?SendError {
        return self.vtable.on_stream(self.ctx, a, kind, data);
    }

    pub fn cancelled(self: Exchange) bool {
        return self.vtable.cancelled(self.ctx);
    }
};

pub const Request = struct {
    cfg: *const config.Config,
    prompt: []const u8,
    items: []const J,
    tools: J,
    session_id: []const u8,
    request_ends: *std.ArrayList(usize),
    no_stream_options: *bool,
    token: ?[]const u8,
    chatgpt: bool,
};

pub fn send(io: Io, a: Allocator, kind: Kind, req: Request, ex: Exchange) !Result {
    return switch (kind) {
        .responses => responses.send(io, a, req, ex),
        .anthropic => anthropic.send(io, a, req, ex),
        .chat => chat.send(io, a, req, ex),
    };
}

pub fn user(a: Allocator, kind: Kind, parts: []const J) !J {
    switch (kind) {
        .responses => {
            var content = JS.arr(a);
            for (parts) |p| try content.array.append(p);
            var o = JS.obj();
            try JS.putStr(a, &o, "type", "message");
            try JS.putStr(a, &o, "role", "user");
            try JS.put(a, &o, "content", content);
            return o;
        },
        .anthropic => return anthropic.user(a, parts),
        .chat => return chat.user(a, parts),
    }
}

pub fn userText(a: Allocator, kind: Kind, text: []const u8) !J {
    var parts = JS.arr(a);
    var p = JS.obj();
    try JS.putStr(a, &p, "type", "input_text");
    try JS.putStr(a, &p, "text", text);
    try parts.array.append(p);
    return user(a, kind, parts.array.items);
}

pub fn note(a: Allocator, kind: Kind, text: []const u8) !J {
    switch (kind) {
        .responses => {
            var parts = JS.arr(a);
            var p = JS.obj();
            try JS.putStr(a, &p, "type", "input_text");
            try JS.putStr(a, &p, "text", text);
            try parts.array.append(p);
            var o = JS.obj();
            try JS.putStr(a, &o, "type", "message");
            try JS.putStr(a, &o, "role", "developer");
            try JS.put(a, &o, "content", parts);
            return o;
        },
        .anthropic => {
            var parts = JS.arr(a);
            var p = JS.obj();
            try JS.putStr(a, &p, "type", "text");
            try JS.putStr(a, &p, "text", text);
            try parts.array.append(p);
            var o = JS.obj();
            try JS.putStr(a, &o, "role", "user");
            try JS.put(a, &o, "content", parts);
            return o;
        },
        .chat => {
            var o = JS.obj();
            try JS.putStr(a, &o, "role", "user");
            try JS.putStr(a, &o, "content", text);
            return o;
        },
    }
}

pub fn addNote(a: Allocator, kind: Kind, items: *J, model: []const u8, text: []const u8) !void {
    if (kind == .anthropic) return anthropic.addNote(a, items, model, text);
    try items.array.append(try note(a, kind, text));
}

pub fn toolResult(a: Allocator, kind: Kind, call_id: J, output: []const u8) !J {
    switch (kind) {
        .responses => {
            var o = JS.obj();
            try JS.putStr(a, &o, "type", "function_call_output");
            try JS.put(a, &o, "call_id", call_id);
            try JS.putStr(a, &o, "output", output);
            return o;
        },
        .anthropic => {
            var block = JS.obj();
            try JS.putStr(a, &block, "type", "tool_result");
            try JS.put(a, &block, "tool_use_id", call_id);
            try JS.putStr(a, &block, "content", output);
            var blocks = JS.arr(a);
            try blocks.array.append(block);
            var o = JS.obj();
            try JS.putStr(a, &o, "role", "user");
            try JS.put(a, &o, "content", blocks);
            return o;
        },
        .chat => {
            var o = JS.obj();
            try JS.putStr(a, &o, "role", "tool");
            try JS.put(a, &o, "tool_call_id", call_id);
            try JS.putStr(a, &o, "content", output);
            return o;
        },
    }
}

pub fn digest(a: Allocator, kind: Kind, resp: J, keep_reasoning: bool) !Digest {
    return switch (kind) {
        .responses => responses.digest(a, resp, keep_reasoning),
        .anthropic => anthropic.digest(a, resp, keep_reasoning),
        .chat => chat.digest(a, resp, keep_reasoning),
    };
}

pub fn openCalls(a: Allocator, kind: Kind, items: []const J) ![]J {
    return switch (kind) {
        .responses => responses.openCalls(a, items),
        .anthropic => anthropic.openCalls(a, items),
        .chat => chat.openCalls(a, items),
    };
}

pub fn pairCalls(a: Allocator, kind: Kind, items: *J, text: []const u8) !usize {
    return switch (kind) {
        .responses => responses.pairCalls(a, items, text),
        .anthropic => anthropic.pairCalls(a, items, text),
        .chat => chat.pairCalls(a, items, text),
    };
}

pub fn idKeyPub(a: Allocator, v: J) ![]u8 {
    return switch (v) {
        .string => |s| a.dupe(u8, s),
        else => JS.default(a, v),
    };
}

pub fn stripImages(a: Allocator, kind: Kind, items: *J) usize {
    return switch (kind) {
        .responses => stripParts(a, items, "input_image", "input_text"),
        .anthropic => anthropic.stripImages(a, items),
        .chat => stripParts(a, items, "image_url", "text"),
    };
}

fn stripParts(a: Allocator, items: *J, image_type: []const u8, text_type: []const u8) usize {
    var removed: usize = 0;
    for (items.array.items) |*it| {
        const content = JS.get(it.*, "content") orelse continue;
        if (content != .array) continue;
        var ci: usize = 0;
        while (ci < it.object.get("content").?.array.items.len) : (ci += 1) {
            const part_ptr = &it.object.get("content").?.array.items[ci];
            if (part_ptr.* == .object) {
                if (JS.string(part_ptr.*, "type")) |t| {
                    if (std.mem.eql(u8, t, image_type)) {
                        var p = JS.obj();
                        JS.putStr(a, &p, "type", text_type) catch {};
                        JS.putStr(a, &p, "text", IMAGE_REMOVED) catch {};
                        part_ptr.* = p;
                        removed += 1;
                    }
                }
            }
        }
    }
    return removed;
}

pub fn stripReasoning(a: Allocator, kind: Kind, items: *J) usize {
    return switch (kind) {
        .responses => blk: {
            var kept = std.ArrayList(J).empty;
            defer kept.deinit(a);
            for (items.array.items) |it| {
                const t = JS.string(it, "type") orelse "";
                if (!std.mem.eql(u8, t, "reasoning")) kept.append(a, it) catch {};
            }
            const removed = items.array.items.len - kept.items.len;
            items.array.clearRetainingCapacity();
            for (kept.items) |it| items.array.append(it) catch {};
            break :blk removed;
        },
        .anthropic => anthropic.stripReasoning(a, items),
        .chat => chat.stripReasoning(a, items),
    };
}

pub fn textOf(a: Allocator, parts: J) ![]u8 {
    switch (parts) {
        .string => |s| return a.dupe(u8, s),
        .array => |items| {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a);
            for (items.items) |p| {
                if (p != .object) continue;
                const t = JS.string(p, "type") orelse continue;
                if (std.mem.eql(u8, t, "text") or std.mem.eql(u8, t, "output_text")) {
                    if (JS.string(p, "text")) |s| try out.appendSlice(a, s);
                }
            }
            return out.toOwnedSlice(a);
        },
        else => return a.dupe(u8, ""),
    }
}

pub const DataUrl = struct { media: []const u8, data: []const u8 };

pub fn dataUrl(url: []const u8) ?DataUrl {
    if (!std.mem.startsWith(u8, url, "data:")) return null;
    const rest = url[5..];
    const idx = std.mem.indexOf(u8, rest, ";base64,") orelse return null;
    return .{ .media = rest[0..idx], .data = rest[idx + ";base64,".len ..] };
}

pub fn deployment(a: Allocator, model: []const u8, accounts: J) ![]u8 {
    if (accounts == .object) {
        var it = accounts.object.iterator();
        while (it.next()) |e| {
            const prefix = e.key_ptr.*;
            const account: []const u8 = switch (e.value_ptr.*) {
                .string => |s| s,
                else => |v| if (JS.truthy(v)) try JS.default(a, v) else continue,
            };
            if (prefix.len != 0 and std.mem.startsWith(u8, model, prefix) and model.len > prefix.len) {
                const trimmed = std.mem.trimEnd(u8, prefix, "-");
                return std.fmt.allocPrint(a, "{s}/{s}@{s}", .{ trimmed, model[prefix.len..], account });
            }
        }
    }
    return a.dupe(u8, model);
}

pub fn responseTimeout(cfg: *const config.Config) f64 {
    const v = cfg.get("stream_idle_timeout_ms");
    const ms = if (v == .null) 300000.0 else (JS.number(v) orelse 300000.0);
    return @max(ms / 1000.0, 0.001);
}

pub fn checkJsonReply(a: Allocator, data: J, complete: anytype) !Result {
    if (data != .object) {
        const kind_name: []const u8 = switch (data) {
            .array => "list",
            .string => "str",
            .float => "float",
            .integer => "int",
            .bool => "bool",
            else => "NoneType",
        };
        return .{ .err = .{ .interrupted = try std.fmt.allocPrint(a, "the API returned {s} instead of a response object", .{kind_name}) } };
    }
    if (JS.get(data, "error")) |errv| {
        if (JS.truthy(errv)) {
            const err = if (errv == .object) errv else blk: {
                var e = JS.obj();
                try JS.putStr(a, &e, "message", if (errv == .string) errv.string else try JS.default(a, errv));
                break :blk e;
            };
            var code: ?[]const u8 = null;
            if (JS.string(err, "code")) |c| {
                if (c.len != 0) code = c;
            } else if (JS.string(err, "type")) |c| {
                if (c.len != 0) code = c;
            }
            var wrapped = JS.obj();
            try JS.put(a, &wrapped, "error", err);
            const body = try JS.default(a, wrapped);
            return .{ .err = streamFailure(a, code, body) };
        }
    }
    if (!complete(data)) {
        const shown = try JS.default(a, data);
        return .{ .err = .{ .interrupted = try std.fmt.allocPrint(a, "the API returned an unfinished response: {s}", .{utf8Take(shown, 500)}) } };
    }
    return .{ .ok = data };
}

pub fn utf8Take(s: []const u8, n: usize) []const u8 {
    if (n == 0) return s[0..0];
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len and count < n) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(i + len, s.len);
        count += 1;
    }
    return s[0..i];
}

pub fn mapPostError(a: Allocator, pe: http.PostError) SendError {
    return switch (pe) {
        .cancelled => .cancelled,
        .fatal => |m| .{ .fatal = m },
        .network => |n| .{ .network = n },
        .status => |s| .{ .status = .{ .status = s.status, .body = s.body, .retry_after = s.retry_after } },
        .response => |r| blk: {
            r.deinit();
            break :blk .{ .fatal = a.dupe(u8, "unexpected response") catch "unexpected response" };
        },
    };
}

pub const QuietExchange = struct {
    pub fn make() Exchange {
        return .{ .ctx = undefined, .vtable = &.{
            .sending = struct {
                fn f(_: *anyopaque, _: Allocator, _: J, _: []const u8, _: ?[]const usize) void {}
            }.f,
            .on_stream = struct {
                fn f(_: *anyopaque, _: Allocator, _: []const u8, _: J) ?SendError {
                    return null;
                }
            }.f,
            .cancelled = struct {
                fn f(_: *anyopaque) bool {
                    return core.requested();
                }
            }.f,
        } };
    }
};
