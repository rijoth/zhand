//! Claude through the Messages API, spoken directly over HTTP with SDK-style stream accumulation.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("../json.zig");
const J = JS.J;
const providers = @import("../providers.zig");
const http = @import("http.zig");
const sse = @import("sse.zig");
const config = @import("../config.zig");
const core = @import("../core.zig");

const MAX_TOKENS: i64 = 128000;
const CACHE_BREAKPOINTS: usize = 4;
const VERSION = "2023-06-01";
const SYSTEM_MESSAGES = [_][]const u8{ "claude-opus-5-5", "claude-opus-5", "claude-opus-4-8", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-fable-5-2", "claude-fable-5-1", "claude-fable-5", "claude-mythos" };
const NO_ADAPTIVE_THINKING = [_][]const u8{ "claude-haiku-4-5", "claude-sonnet-4-5", "claude-opus-4-5", "claude-opus-4-1", "claude-opus-4-0", "claude-sonnet-4-0", "claude-3" };

pub fn claudeName(model: []const u8) []const u8 {
    if (std.mem.indexOf(u8, model, "claude-")) |i| return model[i..];
    return model;
}

pub fn takesSystem(a: Allocator, model: []const u8) !bool {
    const name = try std.ascii.allocLowerString(a, claudeName(model));
    for (SYSTEM_MESSAGES) |p| {
        if (std.mem.startsWith(u8, name, p)) return true;
    }
    for ([_][]const u8{ "claude-opus-", "claude-sonnet-", "claude-haiku-", "claude-fable-" }) |family| {
        if (std.mem.startsWith(u8, name, family)) {
            const rest = name[family.len..];
            var digits: usize = 0;
            while (digits < rest.len and std.ascii.isDigit(rest[digits])) digits += 1;
            const first = rest[0];
            return digits >= 2 or (std.ascii.isDigit(first) and first >= '6');
        }
    }
    return false;
}

fn isOldModel(model: []const u8) bool {
    const name = claudeName(model);
    for (NO_ADAPTIVE_THINKING) |p| {
        if (std.mem.startsWith(u8, name, p)) return true;
    }
    return false;
}

pub fn user(a: Allocator, parts: []const J) !J {
    var content = JS.arr(a);
    for (parts) |p| {
        const t = JS.string(p, "type") orelse "";
        var block = JS.obj();
        if (std.mem.eql(u8, t, "input_image")) {
            const url = JS.string(p, "image_url") orelse "";
            if (providers.dataUrl(url)) |du| {
                try JS.putStr(a, &block, "type", "image");
                var src = JS.obj();
                try JS.putStr(a, &src, "type", "base64");
                try JS.putStr(a, &src, "media_type", du.media);
                try JS.putStr(a, &src, "data", du.data);
                try JS.put(a, &block, "source", src);
                try content.array.append(block);
                continue;
            }
        }
        try JS.putStr(a, &block, "type", "text");
        try JS.putStr(a, &block, "text", JS.string(p, "text") orelse "");
        try content.array.append(block);
    }
    var o = JS.obj();
    try JS.putStr(a, &o, "role", "user");
    try JS.put(a, &o, "content", content);
    return o;
}

pub fn addNote(a: Allocator, items: *J, model: []const u8, text: []const u8) !void {
    const system = try takesSystem(a, model);
    const last: J = if (items.array.items.len > 0) items.array.items[items.array.items.len - 1] else .null;
    const last_role = JS.string(last, "role") orelse "";
    if (system and std.mem.eql(u8, last_role, "system") and JS.get(last, "content") != null and JS.get(last, "content").? == .string) {
        const before = JS.string(last, "content").?;
        const merged = try std.fmt.allocPrint(a, "{s}\n{s}", .{ before, text });
        const last_ptr = &items.array.items[items.array.items.len - 1];
        try last_ptr.object.put(a, "content", JS.str(merged));
    } else if (system and std.mem.eql(u8, last_role, "user")) {
        var o = JS.obj();
        try JS.putStr(a, &o, "role", "system");
        try JS.putStr(a, &o, "content", text);
        try items.array.append(o);
    } else {
        var parts = JS.arr(a);
        var p = JS.obj();
        try JS.putStr(a, &p, "type", "text");
        try JS.putStr(a, &p, "text", text);
        try parts.array.append(p);
        var o = JS.obj();
        try JS.putStr(a, &o, "role", "user");
        try JS.put(a, &o, "content", parts);
        try items.array.append(o);
    }
}

pub fn openCalls(a: Allocator, items: []const J) ![]J {
    var answered: std.StringHashMapUnmanaged(void) = .empty;
    defer answered.deinit(a);
    for (items) |it| {
        if (JS.string(it, "role")) |r| {
            if (std.mem.eql(u8, r, "user")) {
                if (JS.get(it, "content")) |content| {
                    if (content == .array) {
                        for (content.array.items) |b| {
                            if (JS.string(b, "type")) |t| {
                                if (std.mem.eql(u8, t, "tool_result")) {
                                    try answered.put(a, try providers.idKeyPub(a, JS.get(b, "tool_use_id") orelse .null), {});
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    var out: std.ArrayList(J) = .empty;
    defer out.deinit(a);
    for (items) |it| {
        if (JS.string(it, "role")) |r| {
            if (std.mem.eql(u8, r, "assistant")) {
                if (JS.get(it, "content")) |content| {
                    if (content == .array) {
                        for (content.array.items) |b| {
                            if (JS.string(b, "type")) |t| {
                                if (std.mem.eql(u8, t, "tool_use")) {
                                    const cid = JS.get(b, "id") orelse .null;
                                    if (!answered.contains(try providers.idKeyPub(a, cid))) try out.append(a, cid);
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    return out.toOwnedSlice(a);
}

pub fn pairCalls(a: Allocator, items: *J, text: []const u8) !usize {
    if (items.* != .array) return 0;
    const missing = try openCalls(a, items.array.items);
    defer a.free(missing);
    var missing_set: std.StringHashMapUnmanaged(void) = .empty;
    defer missing_set.deinit(a);
    for (missing) |m| try missing_set.put(a, try providers.idKeyPub(a, m), {});
    var out = std.ArrayList(J).empty;
    defer out.deinit(a);
    var added: usize = 0;
    var i: usize = 0;
    while (i < items.array.items.len) : (i += 1) {
        const it = items.array.items[i];
        try out.append(a, it);
        if (JS.string(it, "role")) |r| {
            if (std.mem.eql(u8, r, "assistant")) {
                if (JS.get(it, "content")) |content| {
                    if (content == .array) {
                        var blocks = std.ArrayList(J).empty;
                        defer blocks.deinit(a);
                        for (content.array.items) |b| {
                            if (JS.string(b, "type")) |t| {
                                if (std.mem.eql(u8, t, "tool_use")) {
                                    const id = JS.get(b, "id") orelse .null;
                                    if (missing_set.contains(try providers.idKeyPub(a, id))) {
                                        var tb = JS.obj();
                                        try JS.putStr(a, &tb, "type", "tool_result");
                                        try JS.put(a, &tb, "tool_use_id", id);
                                        try JS.putStr(a, &tb, "content", text);
                                        try JS.putBool(a, &tb, "is_error", true);
                                        try blocks.append(a, tb);
                                    }
                                }
                            }
                        }
                        if (blocks.items.len != 0) {
                            added += blocks.items.len;
                            var arr = JS.arr(a);
                            for (blocks.items) |b| try arr.array.append(b);
                            var msg = JS.obj();
                            try JS.putStr(a, &msg, "role", "user");
                            try JS.put(a, &msg, "content", arr);
                            try out.append(a, msg);
                        }
                    }
                }
            }
        }
    }
    var new_items = JS.arr(a);
    for (out.items) |it| new_items.array.append(it) catch {};
    items.* = new_items;
    return added;
}

fn cacheable(m: J) bool {
    if (m != .object) return false;
    const role = JS.string(m, "role") orelse return false;
    if (!std.mem.eql(u8, role, "user") and !std.mem.eql(u8, role, "assistant")) return false;
    const c = JS.get(m, "content") orelse return false;
    if (c != .array or c.array.items.len == 0) return false;
    const last = c.array.items[c.array.items.len - 1];
    if (last != .object) return false;
    const t = JS.string(last, "type") orelse "";
    if (std.mem.eql(u8, t, "thinking") or std.mem.eql(u8, t, "redacted_thinking")) return false;
    if (std.mem.eql(u8, t, "text") and !JS.truthy(JS.get(last, "text") orelse .null)) return false;
    if (JS.get(last, "cache_control") != null) return false;
    return true;
}

pub fn cachePoints(a: Allocator, ends: []const usize, messages: []const J) ![]usize {
    var used: i64 = 0;
    for (messages) |m| {
        if (JS.get(m, "content")) |c| if (c == .array) {
            for (c.array.items) |b| {
                if (b == .object and JS.get(b, "cache_control") != null) used += 1;
            }
        };
    }
    var unique = std.ArrayList(usize).empty;
    defer unique.deinit(a);
    for (ends) |e| {
        if (std.mem.indexOfScalar(usize, unique.items, e) == null) try unique.append(a, e);
    }
    std.mem.sort(usize, unique.items, {}, struct {
        fn less(_: void, x: usize, y: usize) bool {
            return x > y;
        }
    }.less);
    var points: std.ArrayList(usize) = .empty;
    defer points.deinit(a);
    for (unique.items) |end| {
        const limit: i64 = @as(i64, CACHE_BREAKPOINTS) - 1 - used;
        if (@as(i64, @intCast(points.items.len)) >= limit) break;
        if (messages.len == 0) break;
        var i: i64 = @min(@as(i64, @intCast(end)) - 1, @as(i64, @intCast(messages.len)) - 2);
        while (i >= 0 and !cacheable(messages[@intCast(i)])) i -= 1;
        if (i >= 0) {
            const idx: usize = @intCast(i);
            if (std.mem.indexOfScalar(usize, points.items, idx) == null) try points.append(a, idx);
        }
    }
    std.mem.sort(usize, points.items, {}, struct {
        fn less(_: void, x: usize, y: usize) bool {
            return x < y;
        }
    }.less);
    return points.toOwnedSlice(a);
}

fn cleanBlock(a: Allocator, block: J) !J {
    if (block != .object) return block;
    var out = JS.obj();
    var it = block.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* == .null) continue;
        try out.object.put(a, e.key_ptr.*, e.value_ptr.*);
    }
    return out;
}

pub fn digest(a: Allocator, resp: J, keep_reasoning: bool) !providers.Digest {
    var blocks = std.ArrayList(J).empty;
    defer blocks.deinit(a);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(a);
    const output = JS.get(resp, "output") orelse .null;
    if (output == .array) {
        for (output.array.items) |b| {
            const t = JS.string(b, "type") orelse "";
            if (!keep_reasoning and (std.mem.eql(u8, t, "thinking") or std.mem.eql(u8, t, "redacted_thinking"))) continue;
            const cleaned = try cleanBlock(a, b);
            try blocks.append(a, cleaned);
            if (std.mem.eql(u8, t, "text")) {
                if (JS.string(cleaned, "text")) |s| try text_buf.appendSlice(a, s);
            }
        }
    }
    const stop = JS.string(resp, "stop_reason") orelse "";
    const cut = std.mem.eql(u8, stop, "max_tokens") or std.mem.eql(u8, stop, "refusal");
    var calls = std.ArrayList(providers.ToolCall).empty;
    defer calls.deinit(a);
    for (blocks.items) |b| {
        if (JS.string(b, "type")) |t| {
            if (std.mem.eql(u8, t, "tool_use")) {
                try calls.append(a, .{
                    .call_id = JS.get(b, "id") orelse .null,
                    .name = JS.get(b, "name") orelse .null,
                    .arguments = try JS.default(a, JS.get(b, "input") orelse JS.obj()),
                    .invalid = if (cut) "the response was cut off before this call was complete; it was not run" else null,
                });
            }
        }
    }
    var items: []J = &.{};
    if (blocks.items.len != 0) {
        var content = JS.arr(a);
        for (blocks.items) |b| try content.array.append(b);
        var msg = JS.obj();
        try JS.putStr(a, &msg, "role", "assistant");
        try JS.put(a, &msg, "content", content);
        const arr = try a.alloc(J, 1);
        arr[0] = msg;
        items = arr;
    }
    return .{ .items = items, .calls = try calls.toOwnedSlice(a), .text = try text_buf.toOwnedSlice(a) };
}

fn stripImageBlocks(a: Allocator, content: []const J, removed: *usize) ![]J {
    var out: std.ArrayList(J) = .empty;
    defer out.deinit(a);
    for (content) |b| {
        const t = JS.string(b, "type") orelse "";
        if (std.mem.eql(u8, t, "image")) {
            removed.* += 1;
            var o = JS.obj();
            try JS.putStr(a, &o, "type", "text");
            try JS.putStr(a, &o, "text", providers.IMAGE_REMOVED);
            try out.append(a, o);
        } else if (std.mem.eql(u8, t, "tool_result")) {
            if (JS.get(b, "content")) |rc| if (rc == .array) {
                var copy = try JS.clone(a, b);
                const sub = try stripImageBlocks(a, rc.array.items, removed);
                var arr = JS.arr(a);
                for (sub) |x| try arr.array.append(x);
                try copy.object.put(a, "content", arr);
                try out.append(a, copy);
                continue;
            };
            try out.append(a, b);
        } else {
            try out.append(a, b);
        }
    }
    return out.toOwnedSlice(a);
}

pub fn stripImages(a: Allocator, items: *J) usize {
    var removed: usize = 0;
    for (items.array.items) |*it| {
        const content = JS.get(it.*, "content") orelse continue;
        if (content == .array) {
            const sub = stripImageBlocks(a, content.array.items, &removed) catch continue;
            var arr = JS.arr(a);
            for (sub) |x| arr.array.append(x) catch {};
            it.object.put(a, "content", arr) catch {};
        }
    }
    return removed;
}

pub fn stripReasoning(a: Allocator, items: *J) usize {
    var removed: usize = 0;
    for (items.array.items) |*it| {
        if (!std.mem.eql(u8, JS.string(it.*, "role") orelse "", "assistant")) continue;
        const content = JS.get(it.*, "content") orelse continue;
        if (content != .array) continue;
        var kept: std.ArrayList(J) = .empty;
        defer kept.deinit(a);
        for (content.array.items) |b| {
            const t = JS.string(b, "type") orelse "";
            if (std.mem.eql(u8, t, "thinking") or std.mem.eql(u8, t, "redacted_thinking")) {
                removed += 1;
            } else {
                kept.append(a, b) catch {};
            }
        }
        var arr = JS.arr(a);
        for (kept.items) |b| arr.array.append(b) catch {};
        it.object.put(a, "content", arr) catch {};
    }
    return removed;
}

fn blockOk(b: J) bool {
    if (b != .object) return true;
    const t = JS.string(b, "type") orelse return true;
    if (std.mem.eql(u8, t, "thinking")) return JS.truthy(JS.get(b, "signature") orelse .null);
    if (std.mem.eql(u8, t, "redacted_thinking")) return JS.truthy(JS.get(b, "data") orelse .null);
    if (std.mem.eql(u8, t, "text")) return JS.truthy(JS.get(b, "text") orelse .null);
    return true;
}

fn sendable(a: Allocator, items: []const J) ![]J {
    var out: std.ArrayList(J) = .empty;
    defer out.deinit(a);
    for (items) |m| {
        const content = JS.get(m, "content") orelse .null;
        if (content == .array) {
            var kept = std.ArrayList(J).empty;
            defer kept.deinit(a);
            for (content.array.items) |b| {
                if (blockOk(b)) try kept.append(a, b);
            }
            if (kept.items.len == 0) continue;
            if (kept.items.len == content.array.items.len) {
                try out.append(a, m);
            } else {
                var copy = try JS.clone(a, m);
                var arr = JS.arr(a);
                for (kept.items) |b| try arr.array.append(b);
                try copy.object.put(a, "content", arr);
                try out.append(a, copy);
            }
        } else if (!JS.truthy(content)) {
            continue;
        } else {
            try out.append(a, m);
        }
    }
    return out.toOwnedSlice(a);
}

pub fn tools(a: Allocator, specs: J) !J {
    var out = JS.arr(a);
    if (specs == .array) {
        for (specs.array.items) |t| {
            var o = JS.obj();
            try JS.put(a, &o, "name", JS.get(t, "name") orelse .null);
            try JS.put(a, &o, "description", JS.get(t, "description") orelse .null);
            try JS.put(a, &o, "input_schema", JS.get(t, "parameters") orelse .null);
            try JS.putBool(a, &o, "eager_input_streaming", true);
            try out.array.append(o);
        }
    }
    return out;
}

pub fn params(a: Allocator, req: providers.Request) !J {
    const cfg = req.cfg;
    const model = cfg.model();
    const old = isOldModel(model);
    const max_tokens: i64 = if (cfg.number("max_output_tokens")) |n| @intFromFloat(n) else if (old) 64000 else MAX_TOKENS;
    const raw_messages = try sendable(a, req.items);
    defer a.free(raw_messages);
    const system = try takesSystem(a, model);
    var messages = JS.arr(a);
    for (raw_messages, 0..) |m, i| {
        const stays = system and (i + 1 == raw_messages.len or std.mem.eql(u8, JS.string(raw_messages[i + 1], "role") orelse "", "assistant"));
        if (std.mem.eql(u8, JS.string(m, "role") orelse "", "system") and !stays) {
            var copy = try JS.clone(a, m);
            try copy.object.put(a, "role", JS.str("user"));
            try messages.array.append(copy);
        } else {
            try messages.array.append(m);
        }
    }
    var p = JS.obj();
    try JS.putStr(a, &p, "model", try providers.deployment(a, model, cfg.get("accounts")));
    try JS.putInt(a, &p, "max_tokens", max_tokens);
    try JS.putStr(a, &p, "system", req.prompt);
    try JS.put(a, &p, "messages", messages);
    try JS.put(a, &p, "tools", try tools(a, req.tools));
    var cc = JS.obj();
    try JS.putStr(a, &cc, "type", "ephemeral");
    try JS.put(a, &p, "cache_control", cc);
    if (!old) {
        var thinking = JS.obj();
        try JS.putStr(a, &thinking, "type", "adaptive");
        if (cfg.isSet("reasoning_summary")) try JS.putStr(a, &thinking, "display", "summarized");
        try JS.put(a, &p, "thinking", thinking);
        var oc = JS.obj();
        try JS.putStr(a, &oc, "effort", try cfg.textOr(a, "reasoning_effort", "medium"));
        try JS.put(a, &p, "output_config", oc);
    }
    if (!cfg.flag("parallel_tool_calls", true)) {
        var tc = JS.obj();
        try JS.putStr(a, &tc, "type", "auto");
        try JS.putBool(a, &tc, "disable_parallel_tool_use", true);
        try JS.put(a, &p, "tool_choice", tc);
    }
    return p;
}

fn sdkBody(a: Allocator, body: []const u8) []const u8 {
    const parsed = JS.parseMaybe(a, body) orelse return body;
    if (parsed == .object or parsed == .array) return JS.default(a, parsed) catch body;
    return body;
}

fn parseToolInput(a: Allocator, buf: []const u8) J {
    return JS.parseMaybe(a, buf) orelse JS.obj();
}

fn appendField(a: Allocator, obj: *J, key: []const u8, piece: []const u8) !void {
    if (obj.* != .object) return;
    const cur = if (obj.object.get(key)) |v| (if (v == .string) v.string else "") else "";
    const merged = try std.fmt.allocPrint(a, "{s}{s}", .{ cur, piece });
    try obj.object.put(a, key, JS.str(merged));
}

const Snapshot = struct {
    message: J,
    json_bufs: std.AutoHashMapUnmanaged(usize, std.ArrayList(u8)) = .empty,

    fn deinit(self: *Snapshot, a: Allocator) void {
        var it = self.json_bufs.valueIterator();
        while (it.next()) |v| v.deinit(a);
        self.json_bufs.deinit(a);
    }

    fn apply(self: *Snapshot, a: Allocator, event: J) !void {
        const etype = JS.string(event, "type") orelse "";
        if (std.mem.eql(u8, etype, "content_block_start")) {
            if (self.message.object.getPtr("content")) |cp| {
                if (cp.* == .array) try cp.array.append(JS.get(event, "content_block") orelse .null);
            }
            const cb = JS.get(event, "content_block") orelse .null;
            if (std.mem.eql(u8, JS.string(cb, "type") orelse "", "fallback")) {
                if (JS.getPath(cb, &.{ "to", "model" })) |m| try self.message.object.put(a, "model", m);
            }
        } else if (std.mem.eql(u8, etype, "content_block_delta")) {
            const index: usize = @intCast(@max(JS.intField(event, "index"), 0));
            const delta = JS.get(event, "delta") orelse .null;
            const content = self.message.object.getPtr("content") orelse return;
            if (content.* != .array or index >= content.array.items.len) return;
            const block = &content.array.items[index];
            if (block.* != .object) return;
            const dtype = JS.string(delta, "type") orelse "";
            const btype = JS.string(block.*, "type") orelse "";
            if (std.mem.eql(u8, dtype, "text_delta") and std.mem.eql(u8, btype, "text")) {
                try appendField(a, block, "text", JS.string(delta, "text") orelse "");
            } else if (std.mem.eql(u8, dtype, "input_json_delta")) {
                const gop = try self.json_bufs.getOrPut(a, index);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.appendSlice(a, JS.string(delta, "partial_json") orelse "");
                if (gop.value_ptr.items.len != 0) {
                    try block.object.put(a, "input", parseToolInput(a, gop.value_ptr.items));
                }
            } else if (std.mem.eql(u8, dtype, "citations_delta") and std.mem.eql(u8, btype, "text")) {
                const citation = JS.get(delta, "citation") orelse .null;
                if (block.object.getPtr("citations")) |cs| {
                    if (cs.* == .array) try cs.array.append(citation);
                } else {
                    var cs = JS.arr(a);
                    try cs.array.append(citation);
                    try block.object.put(a, "citations", cs);
                }
            } else if (std.mem.eql(u8, dtype, "thinking_delta") and std.mem.eql(u8, btype, "thinking")) {
                try appendField(a, block, "thinking", JS.string(delta, "thinking") orelse "");
            } else if (std.mem.eql(u8, dtype, "signature_delta") and std.mem.eql(u8, btype, "thinking")) {
                try block.object.put(a, "signature", JS.get(delta, "signature") orelse .null);
            } else if (std.mem.eql(u8, dtype, "compaction_delta") and std.mem.eql(u8, btype, "compaction")) {
                try block.object.put(a, "content", JS.get(delta, "content") orelse .null);
                try block.object.put(a, "encrypted_content", JS.get(delta, "encrypted_content") orelse .null);
            }
        } else if (std.mem.eql(u8, etype, "message_delta")) {
            const d = JS.get(event, "delta") orelse .null;
            try self.message.object.put(a, "stop_reason", JS.get(d, "stop_reason") orelse .null);
            try self.message.object.put(a, "stop_sequence", JS.get(d, "stop_sequence") orelse .null);
            try self.message.object.put(a, "stop_details", JS.get(d, "stop_details") orelse .null);
            if (JS.get(d, "container")) |cv| {
                if (cv != .null) try self.message.object.put(a, "container", cv);
            }
            if (self.message.object.getPtr("usage") == null) try self.message.object.put(a, "usage", JS.obj());
            const uptr = self.message.object.getPtr("usage").?;
            const usage = JS.get(event, "usage") orelse .null;
            try uptr.object.put(a, "output_tokens", JS.get(usage, "output_tokens") orelse .null);
            if (JS.get(event, "context_management")) |v| {
                if (v != .null) try self.message.object.put(a, "context_management", v);
            }
            if (JS.get(event, "input_transformations")) |v| {
                if (v != .null) try self.message.object.put(a, "input_transformations", v);
            }
            const keys = [_][]const u8{ "input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "server_tool_use", "output_tokens_details", "iterations", "fallback_credit" };
            for (keys) |key| {
                if (JS.get(usage, key)) |v| {
                    if (v != .null) try uptr.object.put(a, key, v);
                }
            }
        }
    }
};

fn relay(a: Allocator, ex: providers.Exchange, event: J, kinds: *std.AutoHashMapUnmanaged(i64, []const u8)) ?providers.SendError {
    const index = JS.intField(event, "index");
    const etype = JS.string(event, "type") orelse "";
    if (std.mem.eql(u8, etype, "content_block_start")) {
        const cb = JS.get(event, "content_block") orelse .null;
        const kind = JS.string(cb, "type") orelse "";
        if (std.mem.eql(u8, kind, "thinking")) {
            if (ex.onStream(a, "response.reasoning_summary_part.added", JS.obj())) |e| return e;
        }
        kinds.put(a, index, kind) catch {};
    } else if (std.mem.eql(u8, etype, "content_block_delta")) {
        const delta = JS.get(event, "delta") orelse .null;
        const dtype = JS.string(delta, "type") orelse "";
        if (std.mem.eql(u8, dtype, "text_delta")) {
            var d = JS.obj();
            JS.put(a, &d, "delta", JS.get(delta, "text") orelse .null) catch {};
            if (ex.onStream(a, "response.output_text.delta", d)) |e| return e;
        } else if (std.mem.eql(u8, dtype, "thinking_delta")) {
            var d = JS.obj();
            JS.put(a, &d, "delta", JS.get(delta, "thinking") orelse .null) catch {};
            if (ex.onStream(a, "response.reasoning_summary_text.delta", d)) |e| return e;
        }
    } else if (std.mem.eql(u8, etype, "content_block_stop")) {
        const kind = kinds.get(index) orelse "";
        const name = if (std.mem.eql(u8, kind, "thinking")) "response.reasoning_summary_part.done" else "response.output_item.done";
        if (ex.onStream(a, name, JS.obj())) |e| return e;
    } else if (std.mem.eql(u8, etype, "message_stop")) {
        if (ex.onStream(a, "response.completed", JS.obj())) |e| return e;
    }
    if (ex.cancelled()) return .cancelled;
    return null;
}

fn sortedFields(a: Allocator, value: J) !J {
    if (value != .object) return value;
    const keys = try a.alloc([]const u8, value.object.count());
    defer a.free(keys);
    var it = value.object.iterator();
    var i: usize = 0;
    while (it.next()) |e| : (i += 1) keys[i] = e.key_ptr.*;
    std.mem.sort([]const u8, keys, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    var out = JS.obj();
    for (keys) |k| try out.object.put(a, k, value.object.get(k).?);
    return out;
}

const StreamCtx = struct {
    a: Allocator,
    ex: providers.Exchange,
    snapshot: ?Snapshot = null,
    kinds: std.AutoHashMapUnmanaged(i64, []const u8) = .empty,
    err: ?providers.SendError = null,

    fn deinit(self: *StreamCtx) void {
        if (self.snapshot) |*s| s.deinit(self.a);
        self.kinds.deinit(self.a);
    }

    fn onEvent(ctx: *StreamCtx, event: ?[]const u8, data: []const u8) anyerror!bool {
        if (event == null or (event != null and std.mem.eql(u8, event.?, "ping"))) return false;
        if (std.mem.eql(u8, event.?, "error")) {
            ctx.err = .{ .status = .{ .status = 200, .body = sdkBody(ctx.a, data), .retry_after = null } };
            return true;
        }
        if (data.len == 0) return false;
        const parsed = JS.parse(ctx.a, data) catch |e| {
            ctx.err = .{ .interrupted = try std.fmt.allocPrint(ctx.a, "an event could not be read ({s})", .{@errorName(e)}) };
            return true;
        };
        if (ctx.snapshot == null) {
            if (!std.mem.eql(u8, JS.string(parsed, "type") orelse "", "message_start")) {
                ctx.err = .{ .interrupted = try std.fmt.allocPrint(ctx.a, "unexpected event order, got {s} before \"message_start\"", .{JS.string(parsed, "type") orelse "?"}) };
                return true;
            }
            var message = JS.get(parsed, "message") orelse JS.obj();
            if (message != .object) message = JS.obj();
            if (JS.get(message, "content") == null or JS.get(message, "content").? != .array) {
                const content = JS.arr(ctx.a);
                try message.object.put(ctx.a, "content", content);
            }
            ctx.snapshot = .{ .message = message };
        } else {
            try ctx.snapshot.?.apply(ctx.a, parsed);
        }
        if (relay(ctx.a, ctx.ex, parsed, &ctx.kinds)) |e| {
            ctx.err = e;
            return true;
        }
        return false;
    }
};

pub fn readStream(a: Allocator, reader: *Io.Reader, ex: providers.Exchange) !providers.Result {
    var ctx = StreamCtx{ .a = a, .ex = ex };
    defer ctx.deinit();
    sse.forEach(a, reader, &ctx, StreamCtx.onEvent) catch |e| {
        if (core.requested()) return .{ .err = .cancelled };
        if (std.mem.eql(u8, @errorName(e), "StreamTooLong")) return .{ .err = .{ .interrupted = try a.dupe(u8, "an event was too large") } };
        const net = http.classifyErr(a, e);
        return .{ .err = .{ .interrupted = try net.problem(a) } };
    };
    if (core.requested()) return .{ .err = .cancelled };
    if (ctx.err) |e| return .{ .err = e };
    if (ctx.snapshot == null) return .{ .err = .{ .interrupted = try a.dupe(u8, "the stream ended before message_start") } };
    var message = ctx.snapshot.?.message;
    if (message.object.getPtr("content")) |cp| {
        if (cp.* == .array) {
            for (cp.array.items) |*block| block.* = try sortedFields(a, block.*);
        }
    }
    if (message.object.get("stop_details")) |sd| try message.object.put(a, "stop_details", try sortedFields(a, sd));
    return .{ .ok = message };
}

fn markCachePoints(a: Allocator, messages: J, points: []const usize) !J {
    var out = try JS.clone(a, messages);
    if (out != .array) return out;
    for (points) |idx| {
        if (idx >= out.array.items.len) continue;
        const m = &out.array.items[idx];
        if (m.* != .object) continue;
        const c = m.object.getPtr("content") orelse continue;
        if (c.* != .array or c.array.items.len == 0) continue;
        const last = &c.array.items[c.array.items.len - 1];
        if (last.* != .object) continue;
        if (last.object.get("cache_control") != null) continue;
        var cc = JS.obj();
        try JS.putStr(a, &cc, "type", "ephemeral");
        try last.object.put(a, "cache_control", cc);
    }
    return out;
}

pub fn send(io: Io, a: Allocator, req: providers.Request, ex: providers.Exchange) !providers.Result {
    const cfg = req.cfg;
    const token = req.token orelse {
        const env = try cfg.textOr(a, "api_key_env", "ANTHROPIC_API_KEY");
        var err = JS.obj();
        var inner = JS.obj();
        try JS.putStr(a, &inner, "type", "authentication_error");
        try JS.putStr(a, &inner, "message", try std.fmt.allocPrint(a, "set {s}", .{env}));
        try JS.put(a, &err, "error", inner);
        return .{ .err = .{ .status = .{ .status = 401, .body = try JS.default(a, err), .retry_after = null } } };
    };
    const p = try params(a, req);
    const messages = JS.get(p, "messages") orelse JS.arr(a);
    const points = try cachePoints(a, req.request_ends.items, messages.array.items);
    defer a.free(points);
    ex.sending(a, p, "messages", if (points.len == 0) null else points);
    var wire = try JS.clone(a, p);
    try wire.object.put(a, "messages", try markCachePoints(a, messages, points));
    try wire.object.put(a, "stream", JS.boolean(true));
    const base_raw = try cfg.textOr(a, "api_base", "https://api.anthropic.com");
    const base = std.mem.trimEnd(u8, base_raw, "/");
    const url = try std.fmt.allocPrint(a, "{s}/v1/messages?beta=true", .{base});
    const headers = [_]std.http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "x-api-key", .value = token },
        .{ .name = "anthropic-version", .value = VERSION },
    };
    const pe = try http.post(io, a, url, &headers, try JS.default(a, wire));
    var resp = switch (pe) {
        .response => |r| r,
        .status => |s| return .{ .err = .{ .status = .{ .status = s.status, .body = sdkBody(a, s.body), .retry_after = s.retry_after } } },
        else => return .{ .err = providers.mapPostError(a, pe) },
    };
    defer resp.deinit();
    const out = try readStream(a, resp.reader(), ex);
    if (out == .err) return out;
    const data = out.ok;
    if (!JS.truthy(JS.get(data, "stop_reason") orelse .null)) {
        return .{ .err = .{ .interrupted = try a.dupe(u8, "the stream ended before message_stop (no stop_reason)") } };
    }
    try req.request_ends.append(a, messages.array.items.len);
    if (req.request_ends.items.len > 3) {
        const excess = req.request_ends.items.len - 3;
        var k: usize = 0;
        while (k < excess) : (k += 1) _ = req.request_ends.orderedRemove(0);
    }
    const u = JS.get(data, "usage") orelse JS.obj();
    const read = JS.intField(u, "cache_read_input_tokens");
    const written = JS.intField(u, "cache_creation_input_tokens");
    const stop = JS.string(data, "stop_reason") orelse "";
    const incomplete_stop = std.mem.eql(u8, stop, "max_tokens") or std.mem.eql(u8, stop, "model_context_window_exceeded");
    var details = JS.obj();
    try JS.putStr(a, &details, "reason", stop);
    const stop_details = JS.get(data, "stop_details") orelse .null;
    if (JS.truthy(stop_details)) try JS.put(a, &details, "stop_details", stop_details);
    var refusal: J = .null;
    if (std.mem.eql(u8, stop, "refusal")) {
        if (JS.truthy(stop_details)) refusal = stop_details else {
            var rf = JS.obj();
            try JS.putStr(a, &rf, "type", "refusal");
            refusal = rf;
        }
    }
    var usage = JS.obj();
    try JS.putInt(a, &usage, "input_tokens", JS.intField(u, "input_tokens") + read + written);
    var itd = JS.obj();
    try JS.putInt(a, &itd, "cached_tokens", read);
    try JS.putInt(a, &itd, "cache_write_tokens", written);
    try JS.put(a, &usage, "input_tokens_details", itd);
    try JS.putInt(a, &usage, "output_tokens", JS.intField(u, "output_tokens"));
    var otd = JS.obj();
    try JS.putInt(a, &otd, "reasoning_tokens", 0);
    try JS.put(a, &usage, "output_tokens_details", otd);

    var result = JS.obj();
    const content = JS.get(data, "content") orelse .null;
    try JS.put(a, &result, "output", if (JS.truthy(content)) content else JS.arr(a));
    try JS.put(a, &result, "model", JS.get(data, "model") orelse .null);
    try JS.putStr(a, &result, "stop_reason", stop);
    try JS.putStr(a, &result, "status", if (incomplete_stop) "incomplete" else "completed");
    try JS.put(a, &result, "incomplete_details", if (std.mem.eql(u8, stop, "max_tokens") or std.mem.eql(u8, stop, "refusal") or std.mem.eql(u8, stop, "model_context_window_exceeded")) details else .null);
    try JS.put(a, &result, "refusal", refusal);
    try JS.put(a, &result, "input_transformations", JS.get(data, "input_transformations") orelse .null);
    try JS.put(a, &result, "usage", usage);
    return .{ .ok = result };
}
