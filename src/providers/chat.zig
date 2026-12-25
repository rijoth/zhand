//! OpenAI-compatible Chat Completions (OpenRouter, Gemini, DeepSeek, Kimi, Qwen, vLLM, Ollama, ...).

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

const REASONING_KEYS = [_][]const u8{ "reasoning_content", "reasoning", "reasoning_details" };
const INTERLEAVED_HOSTS = [_][]const u8{ "deepseek.com", "moonshot.ai", "moonshot.cn", "kimi.ai", "kimi.com", "bigmodel.cn", "z.ai", "minimax.io", "minimax.cn", "minimaxi.com", "aliyuncs.com", "qwencloud.com" };
const MISTRAL_MODELS = [_][]const u8{ "mistral", "codestral", "devstral", "ministral", "pixtral" };

fn startsWithAny(s: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |p| if (std.mem.startsWith(u8, s, p)) return true;
    return false;
}

fn endsWithAny(s: []const u8, suffixes: []const []const u8) bool {
    for (suffixes) |p| if (std.mem.endsWith(u8, s, p)) return true;
    return false;
}

pub fn user(a: Allocator, parts: []const J) !J {
    var all_text = true;
    for (parts) |p| {
        if (!std.mem.eql(u8, JS.string(p, "type") orelse "", "input_text")) all_text = false;
    }
    if (all_text) {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a);
        for (parts) |p| try text.appendSlice(a, JS.string(p, "text") orelse "");
        var o = JS.obj();
        try JS.putStr(a, &o, "role", "user");
        try JS.putStr(a, &o, "content", try text.toOwnedSlice(a));
        return o;
    }
    var content = JS.arr(a);
    for (parts) |p| {
        var block = JS.obj();
        if (std.mem.eql(u8, JS.string(p, "type") orelse "", "input_image")) {
            try JS.putStr(a, &block, "type", "image_url");
            var iu = JS.obj();
            try JS.put(a, &iu, "url", JS.get(p, "image_url") orelse .null);
            try JS.put(a, &block, "image_url", iu);
        } else {
            try JS.putStr(a, &block, "type", "text");
            try JS.put(a, &block, "text", JS.get(p, "text") orelse JS.str(""));
        }
        try content.array.append(block);
    }
    var o = JS.obj();
    try JS.putStr(a, &o, "role", "user");
    try JS.put(a, &o, "content", content);
    return o;
}

pub fn openCalls(a: Allocator, items: []const J) ![]J {
    var answered: std.StringHashMapUnmanaged(void) = .empty;
    defer answered.deinit(a);
    for (items) |it| {
        if (std.mem.eql(u8, JS.string(it, "role") orelse "", "tool")) {
            try answered.put(a, try providers.idKeyPub(a, JS.get(it, "tool_call_id") orelse .null), {});
        }
    }
    var out: std.ArrayList(J) = .empty;
    defer out.deinit(a);
    for (items) |it| {
        if (std.mem.eql(u8, JS.string(it, "role") orelse "", "assistant")) {
            if (JS.get(it, "tool_calls")) |tcs| if (tcs == .array) {
                for (tcs.array.items) |tc| {
                    const id = JS.get(tc, "id") orelse .null;
                    if (!answered.contains(try providers.idKeyPub(a, id))) try out.append(a, id);
                }
            };
        }
    }
    return out.toOwnedSlice(a);
}

pub fn pairCalls(a: Allocator, items: *J, text: []const u8) !usize {
    if (items.* != .array) return 0;
    const missing_ids = try openCalls(a, items.array.items);
    defer a.free(missing_ids);
    var missing: std.StringHashMapUnmanaged(void) = .empty;
    defer missing.deinit(a);
    for (missing_ids) |m| try missing.put(a, try providers.idKeyPub(a, m), {});
    var out = std.ArrayList(J).empty;
    defer out.deinit(a);
    var added: usize = 0;
    for (items.array.items) |it| {
        try out.append(a, it);
        if (!std.mem.eql(u8, JS.string(it, "role") orelse "", "assistant")) continue;
        if (JS.get(it, "tool_calls")) |tcs| if (tcs == .array) {
            for (tcs.array.items) |tc| {
                const id = JS.get(tc, "id") orelse .null;
                if (missing.contains(try providers.idKeyPub(a, id))) {
                    var m = JS.obj();
                    try JS.putStr(a, &m, "role", "tool");
                    try JS.put(a, &m, "tool_call_id", id);
                    try JS.putStr(a, &m, "content", text);
                    try out.append(a, m);
                    added += 1;
                }
            }
        };
    }
    var new_items = JS.arr(a);
    for (out.items) |it| new_items.array.append(it) catch {};
    items.* = new_items;
    return added;
}

pub fn digest(a: Allocator, resp: J, keep_reasoning: bool) !providers.Digest {
    var msg: J = blk: {
        const o = JS.get(resp, "output") orelse .null;
        if (o == .object and o.object.count() != 0) break :blk try JS.clone(a, o);
        var m = JS.obj();
        try JS.putStr(a, &m, "role", "assistant");
        try JS.putStr(a, &m, "content", "");
        break :blk m;
    };
    if (!keep_reasoning) {
        for (REASONING_KEYS) |k| _ = msg.object.orderedRemove(k);
    }
    var calls = std.ArrayList(providers.ToolCall).empty;
    defer calls.deinit(a);
    if (JS.get(msg, "tool_calls")) |tcs| if (tcs == .array) {
        for (tcs.array.items) |tc| {
            const fnv = JS.get(tc, "function") orelse .null;
            const args = JS.string(fnv, "arguments") orelse "";
            try calls.append(a, .{
                .call_id = JS.get(tc, "id") orelse .null,
                .name = JS.get(fnv, "name") orelse .null,
                .arguments = if (args.len == 0) "{}" else args,
            });
        }
    };
    const text = try providers.textOf(a, JS.get(msg, "content") orelse .null);
    const items = try a.alloc(J, 1);
    items[0] = msg;
    return .{ .items = items, .calls = try calls.toOwnedSlice(a), .text = text };
}

pub fn stripReasoning(a: Allocator, items: *J) usize {
    _ = a;
    var removed: usize = 0;
    for (items.array.items) |*it| {
        if (it.* != .object) continue;
        for (REASONING_KEYS) |k| {
            if (it.object.orderedRemove(k)) removed += 1;
        }
    }
    return removed;
}

pub fn tools(a: Allocator, specs: J) !J {
    var out = JS.arr(a);
    if (specs == .array) {
        for (specs.array.items) |t| {
            var fnv = JS.obj();
            try JS.put(a, &fnv, "name", JS.get(t, "name") orelse .null);
            try JS.put(a, &fnv, "description", JS.get(t, "description") orelse .null);
            try JS.put(a, &fnv, "parameters", JS.get(t, "parameters") orelse .null);
            var o = JS.obj();
            try JS.putStr(a, &o, "type", "function");
            try JS.put(a, &o, "function", fnv);
            try out.array.append(o);
        }
    }
    return out;
}

const Target = struct { host: []const u8, raw: []const u8, slug: []const u8 };

fn target(a: Allocator, api_base: []const u8, model: []const u8) !Target {
    const raw = try std.ascii.allocLowerString(a, model);
    const after_slash = if (std.mem.lastIndexOfScalar(u8, raw, '/')) |i| raw[i + 1 ..] else raw;
    const slug = if (std.mem.indexOfScalar(u8, after_slash, '@')) |i| after_slash[0..i] else after_slash;
    return .{ .host = try http.hostLower(a, api_base), .raw = raw, .slug = slug };
}

fn digitAfter(s: []const u8, lo: u8) bool {
    return s.len > 0 and std.ascii.isDigit(s[0]) and s[0] >= lo;
}

fn interleavedModel(slug: []const u8) bool {
    if (std.mem.startsWith(u8, slug, "deepseek-")) {
        const rest = slug["deepseek-".len..];
        if (std.mem.startsWith(u8, rest, "reasoner")) return true;
        if (std.mem.startsWith(u8, rest, "r") and digitAfter(rest[1..], '0')) return true;
        if (std.mem.startsWith(u8, rest, "v3.2")) return true;
        if (std.mem.startsWith(u8, rest, "v") and digitAfter(rest[1..], '4')) return true;
        if (std.mem.startsWith(u8, rest, "flash")) return true;
    }
    if (std.mem.startsWith(u8, slug, "kimi-k") and digitAfter(slug["kimi-k".len..], '2')) return true;
    if (std.mem.startsWith(u8, slug, "glm-")) {
        const rest = slug["glm-".len..];
        if (std.mem.startsWith(u8, rest, "4.") and digitAfter(rest["4.".len..], '5')) return true;
        if (digitAfter(rest, '5')) return true;
    }
    if (std.mem.startsWith(u8, slug, "minimax-m") and digitAfter(slug["minimax-m".len..], '2')) return true;
    if (std.mem.startsWith(u8, slug, "qwen") and digitAfter(slug["qwen".len..], '3')) return true;
    return std.mem.startsWith(u8, slug, "qwq");
}

fn fillsEmptyModel(slug: []const u8) bool {
    if (std.mem.startsWith(u8, slug, "deepseek-")) {
        const rest = slug["deepseek-".len..];
        if (std.mem.startsWith(u8, rest, "reasoner")) return true;
        if (std.mem.startsWith(u8, rest, "r") and digitAfter(rest[1..], '0')) return true;
        if (std.mem.startsWith(u8, rest, "v") and digitAfter(rest[1..], '4')) return true;
    }
    if (std.mem.startsWith(u8, slug, "kimi-k") and digitAfter(slug["kimi-k".len..], '2')) return true;
    return std.mem.startsWith(u8, slug, "glm-");
}

const ReasoningPlan = struct { send: bool, fill: bool };

fn sendsReasoning(setting: J, host: []const u8, slug: []const u8, items: []const J) ReasoningPlan {
    var interleaved = false;
    for (INTERLEAVED_HOSTS) |h| if (std.mem.endsWith(u8, host, h)) {
        interleaved = true;
    };
    if (interleavedModel(slug)) interleaved = true;
    for (items) |i| if (JS.truthy(JS.get(i, "reasoning_details") orelse .null)) {
        interleaved = true;
    };
    const fill_empty = endsWithAny(host, &.{ "deepseek.com", "moonshot.ai", "moonshot.cn", "kimi.ai", "kimi.com", "bigmodel.cn", "z.ai" }) or fillsEmptyModel(slug);
    switch (setting) {
        .bool => |b| return .{ .send = b, .fill = if (b) fill_empty else false },
        .string => |s| {
            if (std.mem.eql(u8, s, "on") or std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "always")) return .{ .send = true, .fill = fill_empty };
            if (std.mem.eql(u8, s, "off") or std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "never")) return .{ .send = false, .fill = false };
        },
        else => {},
    }
    return .{ .send = interleaved or std.mem.indexOf(u8, host, "openrouter.ai") != null, .fill = fill_empty };
}

fn effortFields(a: Allocator, effort: J, host: []const u8, slug: []const u8) !J {
    if (!JS.truthy(effort)) return JS.obj();
    const eff: []const u8 = switch (effort) {
        .string => |s| s,
        else => try JS.default(a, effort),
    };
    const off = std.mem.eql(u8, eff, "none") or std.mem.eql(u8, eff, "off");
    var out = JS.obj();
    if (std.mem.indexOf(u8, host, "openrouter.ai") != null) {
        var r = JS.obj();
        try JS.putStr(a, &r, "effort", if (off) "none" else eff);
        try JS.put(a, &out, "reasoning", r);
        return out;
    }
    if (std.mem.endsWith(u8, host, "deepseek.com") or startsWithAny(slug, &.{ "deepseek-reasoner", "deepseek-v3.2", "deepseek-v4" })) {
        var t = JS.obj();
        try JS.putStr(a, &t, "type", if (off) "disabled" else "enabled");
        try JS.put(a, &out, "thinking", t);
        if (!off and startsWithAny(slug, &.{ "deepseek-v4", "deepseek-flash" })) try JS.putStr(a, &out, "reasoning_effort", eff);
        return out;
    }
    if (endsWithAny(host, &.{ "moonshot.ai", "moonshot.cn", "kimi.ai", "kimi.com" }) or startsWithAny(slug, &.{ "kimi-k2", "kimi-k3" })) {
        if (std.mem.startsWith(u8, slug, "kimi-k3")) {
            if (!off) try JS.putStr(a, &out, "reasoning_effort", eff);
            return out;
        }
        if (std.mem.startsWith(u8, slug, "kimi-k2.7")) {
            var t = JS.obj();
            try JS.putStr(a, &t, "type", "enabled");
            try JS.put(a, &out, "thinking", t);
            return out;
        }
        if (startsWithAny(slug, &.{ "kimi-k2.5", "kimi-k2.6" })) {
            var t = JS.obj();
            try JS.putStr(a, &t, "type", if (off) "disabled" else "enabled");
            try JS.put(a, &out, "thinking", t);
            return out;
        }
        return out;
    }
    if (endsWithAny(host, &.{ "bigmodel.cn", "z.ai" }) or startsWithAny(slug, &.{ "glm-4.5", "glm-4.6", "glm-4.7", "glm-5" })) {
        var t = JS.obj();
        try JS.putStr(a, &t, "type", if (off and !std.mem.startsWith(u8, slug, "glm-5.3")) "disabled" else "enabled");
        try JS.put(a, &out, "thinking", t);
        if (!off and std.mem.startsWith(u8, slug, "glm-5.3")) try JS.putStr(a, &out, "reasoning_effort", eff);
        return out;
    }
    if (endsWithAny(host, &.{ "minimax.io", "minimax.cn", "minimaxi.com" }) or startsWithAny(slug, &.{ "minimax-m2", "minimax-m3" })) {
        if (std.mem.startsWith(u8, slug, "minimax-m3.1")) return out;
        if (std.mem.startsWith(u8, slug, "minimax-m3")) {
            var t = JS.obj();
            try JS.putStr(a, &t, "type", if (off) "disabled" else "adaptive");
            try JS.put(a, &out, "thinking", t);
        }
        return out;
    }
    if (endsWithAny(host, &.{ "aliyuncs.com", "qwencloud.com" })) {
        if (off) {
            try JS.putBool(a, &out, "enable_thinking", false);
        } else {
            try JS.putBool(a, &out, "enable_thinking", true);
            if (startsWithAny(slug, &.{ "qwen3.8", "qwen4" })) try JS.putStr(a, &out, "reasoning_effort", eff);
        }
        return out;
    }
    if (std.mem.endsWith(u8, host, "mistral.ai") or startsWithAny(slug, &.{ "mistral-large-4", "mistral-medium-26", "mistral-medium-3" })) {
        if (std.mem.startsWith(u8, slug, "mistral-large-4")) {
            if (!off) try JS.putStr(a, &out, "reasoning_effort", eff);
            return out;
        }
        if (startsWithAny(slug, &.{ "mistral-medium-26", "mistral-medium-3" })) try JS.putStr(a, &out, "reasoning_effort", if (off) "none" else eff);
        return out;
    }
    if (std.mem.endsWith(u8, host, "groq.com") and startsWithAny(slug, &.{ "gpt-oss", "qwen3" })) {
        if (off) {
            if (std.mem.startsWith(u8, slug, "qwen3")) try JS.putStr(a, &out, "reasoning_effort", "none");
        } else try JS.putStr(a, &out, "reasoning_effort", eff);
        return out;
    }
    const google = std.mem.indexOf(u8, host, "generativelanguage.googleapis.com") != null;
    if (google or startsWithAny(slug, &.{ "gemini-2.5", "gemini-3", "gemini-4", "o1", "o3", "o4", "gpt-5", "gpt-6", "grok-3-mini", "grok-4", "qwen3", "qwen4" })) {
        if (!(off and google)) try JS.putStr(a, &out, "reasoning_effort", eff);
        return out;
    }
    return out;
}

fn mistralId(a: Allocator, raw: J, mapping: *std.StringHashMapUnmanaged([]const u8)) ![]const u8 {
    const s: []const u8 = switch (raw) {
        .string => |x| x,
        else => if (JS.truthy(raw)) try JS.default(a, raw) else "",
    };
    if (mapping.get(s)) |id| return id;
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        const step = core.utf8Step(s[i..]);
        if (step.cp) |cp| {
            if (cp < 128 and std.ascii.isAlphanumeric(@intCast(cp))) try clean.append(a, @intCast(cp));
        }
        i += step.len;
    }
    const hash = try core.sha256Hex(a, s);
    var cand: []const u8 = undefined;
    if (clean.items.len >= 9) {
        cand = try a.dupe(u8, clean.items[0..9]);
    } else {
        const joined = try std.fmt.allocPrint(a, "{s}{s}", .{ clean.items, hash });
        cand = try a.dupe(u8, joined[0..9]);
    }
    if (cand.len == 0) cand = "call00001";
    while (true) {
        var used = false;
        var mit = mapping.valueIterator();
        while (mit.next()) |v| {
            if (std.mem.eql(u8, v.*, cand)) {
                used = true;
                break;
            }
        }
        if (!used) break;
        const next_src = try std.fmt.allocPrint(a, "{s}x", .{cand});
        const h = try core.sha256Hex(a, next_src);
        cand = try a.dupe(u8, h[0..9]);
    }
    try mapping.put(a, s, cand);
    return cand;
}

fn markAnthropicCache(a: Allocator, messages: *J) !void {
    if (messages.* != .array) return;
    const n = messages.array.items.len;
    const targets = [_]usize{ 0, if (n > 1) n - 1 else 0 };
    for (targets) |idx| {
        if (idx >= n) continue;
        const m = &messages.array.items[idx];
        if (m.* != .object) continue;
        const content = m.object.get("content") orelse continue;
        if (content == .string and content.string.len != 0) {
            var block = JS.obj();
            try JS.putStr(a, &block, "type", "text");
            try JS.putStr(a, &block, "text", content.string);
            var cc = JS.obj();
            try JS.putStr(a, &cc, "type", "ephemeral");
            try JS.put(a, &block, "cache_control", cc);
            var arr = JS.arr(a);
            try arr.array.append(block);
            try m.object.put(a, "content", arr);
        } else if (content == .array and content.array.items.len > 0) {
            const last = &m.object.getPtr("content").?.array.items[content.array.items.len - 1];
            if (last.* == .object and last.object.get("cache_control") == null) {
                var cc = JS.obj();
                try JS.putStr(a, &cc, "type", "ephemeral");
                try last.object.put(a, "cache_control", cc);
            }
        }
    }
}

fn mergeBody(a: Allocator, dst: *J, extra: J) !void {
    if (extra != .object or dst.* != .object) return;
    var it = extra.object.iterator();
    while (it.next()) |e| try dst.object.put(a, e.key_ptr.*, e.value_ptr.*);
}

pub fn body(a: Allocator, req: providers.Request) !J {
    const cfg = req.cfg;
    const t = try target(a, try cfg.textOr(a, "api_base", ""), try cfg.textOr(a, "model", ""));
    const setting = cfg.get("send_reasoning");
    const setting_val: J = if (setting == .null) JS.str("auto") else setting;
    const plan = sendsReasoning(setting_val, t.host, t.slug, req.items);
    const mistral = std.mem.endsWith(u8, t.host, "mistral.ai") or startsWithAny(t.slug, &MISTRAL_MODELS);
    var id_map: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer id_map.deinit(a);
    var messages = JS.arr(a);
    var sys = JS.obj();
    try JS.putStr(a, &sys, "role", "system");
    try JS.putStr(a, &sys, "content", req.prompt);
    try messages.array.append(sys);
    for (req.items) |it| {
        const role = JS.string(it, "role") orelse "";
        if (std.mem.eql(u8, role, "assistant")) {
            var m = try JS.clone(a, it);
            if (m != .object) m = JS.obj();
            if (!plan.send) {
                for (REASONING_KEYS) |k| _ = m.object.orderedRemove(k);
            }
            var has_reasoning = false;
            for (REASONING_KEYS) |k| {
                if (JS.truthy(m.object.get(k) orelse .null)) has_reasoning = true;
            }
            const has_content = JS.truthy(m.object.get("content") orelse .null);
            const has_calls = JS.truthy(m.object.get("tool_calls") orelse .null);
            if (!has_content and !has_calls and !(plan.send and has_reasoning)) continue;
            if (m.object.get("content") == null or m.object.get("content").? == .null) try m.object.put(a, "content", JS.str(""));
            if (plan.send and plan.fill and has_calls and m.object.get("reasoning_content") == null) {
                const r: []const u8 = switch (m.object.get("reasoning") orelse .null) {
                    .string => |s| s,
                    else => |v| if (JS.truthy(v)) try JS.default(a, v) else "",
                };
                try m.object.put(a, "reasoning_content", JS.str(try a.dupe(u8, r)));
            }
            if (mistral and has_calls) {
                if (m.object.getPtr("tool_calls")) |tcs| {
                    if (tcs.* == .array) {
                        for (tcs.array.items) |*tc| {
                            if (tc.* == .object) {
                                const id = try mistralId(a, tc.object.get("id") orelse .null, &id_map);
                                try tc.object.put(a, "id", JS.str(id));
                            }
                        }
                    }
                }
            }
            try messages.array.append(m);
        } else if (std.mem.eql(u8, role, "tool") and mistral) {
            var m = try JS.clone(a, it);
            const id = try mistralId(a, JS.get(m, "tool_call_id") orelse .null, &id_map);
            try m.object.put(a, "tool_call_id", JS.str(id));
            try messages.array.append(m);
        } else {
            if (mistral and std.mem.eql(u8, role, "user") and messages.array.items.len > 0 and std.mem.eql(u8, JS.string(messages.array.items[messages.array.items.len - 1], "role") orelse "", "tool")) {
                var done = JS.obj();
                try JS.putStr(a, &done, "role", "assistant");
                try JS.putStr(a, &done, "content", "Done.");
                try messages.array.append(done);
            }
            try messages.array.append(try JS.clone(a, it));
        }
    }
    if (std.mem.indexOf(u8, t.host, "openrouter.ai") != null and (std.mem.indexOf(u8, t.raw, "anthropic/") != null or std.mem.startsWith(u8, t.slug, "claude-"))) {
        try markAnthropicCache(a, &messages);
    }
    const stream = cfg.flag("stream", true);
    var out = JS.obj();
    try JS.putStr(a, &out, "model", try providers.deployment(a, cfg.model(), cfg.get("accounts")));
    try JS.put(a, &out, "messages", messages);
    try JS.put(a, &out, "tools", try tools(a, req.tools));
    try JS.putBool(a, &out, "stream", stream);
    if (stream and !req.no_stream_options.*) {
        var so = JS.obj();
        try JS.putBool(a, &so, "include_usage", true);
        try JS.put(a, &out, "stream_options", so);
    }
    if (cfg.number("max_output_tokens")) |n| {
        const key = if (startsWithAny(t.slug, &.{ "o1", "o3", "o4", "gpt-5", "gpt-6" })) "max_completion_tokens" else "max_tokens";
        try JS.putInt(a, &out, key, @intFromFloat(n));
    }
    try mergeBody(a, &out, try effortFields(a, cfg.get("reasoning_effort"), t.host, t.slug));
    try mergeBody(a, &out, cfg.get("request_extra"));
    return out;
}

fn usage(a: Allocator, u: J) !J {
    const details = JS.get(u, "prompt_tokens_details") orelse .null;
    const cached = if (JS.truthy(JS.get(details, "cached_tokens") orelse .null))
        JS.intField(details, "cached_tokens")
    else
        JS.intField(u, "prompt_cache_hit_tokens");
    var out = JS.obj();
    try JS.putInt(a, &out, "input_tokens", JS.intField(u, "prompt_tokens"));
    var itd = JS.obj();
    try JS.putInt(a, &itd, "cached_tokens", cached);
    try JS.putInt(a, &itd, "cache_write_tokens", JS.intField(details, "cache_write_tokens"));
    try JS.put(a, &out, "input_tokens_details", itd);
    try JS.putInt(a, &out, "output_tokens", JS.intField(u, "completion_tokens"));
    var otd = JS.obj();
    try JS.putInt(a, &otd, "reasoning_tokens", JS.intField(JS.get(u, "completion_tokens_details") orelse .null, "reasoning_tokens"));
    try JS.put(a, &out, "output_tokens_details", otd);
    if (JS.get(u, "cost")) |cv| {
        if (JS.number(cv)) |cost| try JS.putFloat(a, &out, "cost_usd", cost);
    }
    return out;
}

fn normalized(a: Allocator, msg: J, usage_raw: J, model: J, finish: ?[]const u8, refused: bool) !J {
    const length = finish != null and std.mem.eql(u8, finish.?, "length");
    var out = JS.obj();
    try JS.put(a, &out, "output", msg);
    try JS.put(a, &out, "usage", try usage(a, usage_raw));
    try JS.put(a, &out, "model", model);
    try JS.putStr(a, &out, "status", if (length) "incomplete" else "completed");
    if (refused or (finish != null and std.mem.eql(u8, finish.?, "content_filter"))) {
        var rf = JS.obj();
        try JS.putStr(a, &rf, "type", "refusal");
        try JS.put(a, &out, "refusal", rf);
    } else try JS.put(a, &out, "refusal", .null);
    if (length) {
        var det = JS.obj();
        try JS.putStr(a, &det, "reason", "length");
        try JS.put(a, &out, "incomplete_details", det);
    } else try JS.put(a, &out, "incomplete_details", .null);
    return out;
}

fn fromJson(a: Allocator, data: J) !J {
    const choices = JS.get(data, "choices") orelse .null;
    const choice: J = if (choices == .array and choices.array.items.len > 0) choices.array.items[0] else JS.obj();
    const msg = JS.get(choice, "message") orelse .null;
    var out = JS.obj();
    try JS.putStr(a, &out, "role", "assistant");
    try JS.put(a, &out, "content", if (JS.truthy(JS.get(msg, "content") orelse .null)) JS.get(msg, "content").? else JS.str(""));
    if (JS.truthy(JS.get(msg, "tool_calls") orelse .null)) try JS.put(a, &out, "tool_calls", JS.get(msg, "tool_calls").?);
    const rc = JS.get(msg, "reasoning_content") orelse .null;
    const r = JS.get(msg, "reasoning") orelse .null;
    if (JS.truthy(rc) or JS.truthy(r)) {
        try JS.put(a, &out, "reasoning_content", if (JS.truthy(rc)) rc else r);
    }
    if (JS.truthy(JS.get(msg, "reasoning_details") orelse .null)) try JS.put(a, &out, "reasoning_details", JS.get(msg, "reasoning_details").?);
    const finish_opt: ?[]const u8 = JS.string(choice, "finish_reason");
    return normalized(a, out, JS.get(data, "usage") orelse JS.obj(), JS.get(data, "model") orelse .null, finish_opt, JS.truthy(JS.get(msg, "refusal") orelse .null));
}

fn mergeStreamList(a: Allocator, acc: *std.ArrayList(J), incoming: J) !void {
    if (incoming != .array) return;
    for (incoming.array.items) |item| {
        if (item != .object) continue;
        const idx_raw = JS.get(item, "index");
        var idx: ?usize = null;
        if (idx_raw) |iv| {
            const i = JS.intOf(iv);
            if (i >= 0 and @as(usize, @intCast(i)) < acc.items.len) idx = @intCast(i);
        }
        if (idx) |i| {
            if (acc.items[i] == .object and std.mem.eql(u8, JS.string(acc.items[i], "type") orelse "", JS.string(item, "type") orelse "")) {
                const cur = &acc.items[i];
                var it = item.object.iterator();
                while (it.next()) |e| {
                    const k = e.key_ptr.*;
                    const v = e.value_ptr.*;
                    if ((std.mem.eql(u8, k, "text") or std.mem.eql(u8, k, "summary") or std.mem.eql(u8, k, "data") or std.mem.eql(u8, k, "signature")) and v == .string) {
                        const before = JS.string(cur.*, k) orelse "";
                        try cur.object.put(a, k, JS.str(try std.fmt.allocPrint(a, "{s}{s}", .{ before, v.string })));
                    } else if (v != .null) {
                        try cur.object.put(a, k, v);
                    }
                }
                continue;
            }
        }
        try acc.append(a, item);
    }
}

const StreamCtx = struct {
    a: Allocator,
    ex: providers.Exchange,
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    model: J = .null,
    finish: ?[]const u8 = null,
    finish_owned: bool = false,
    reasoning_details: std.ArrayList(J) = .empty,
    call_indexes: std.ArrayList(i64) = .empty,
    calls: std.AutoHashMapUnmanaged(i64, J) = .empty,
    usage_raw: J = .null,
    done: bool = false,
    started_reasoning: bool = false,
    refused: bool = false,
    err: ?providers.SendError = null,

    fn deinit(self: *StreamCtx, a: Allocator) void {
        self.content.deinit(a);
        self.reasoning.deinit(a);
        self.reasoning_details.deinit(a);
        self.call_indexes.deinit(a);
        self.calls.deinit(a);
    }

    fn onEvent(ctx: *StreamCtx, _: ?[]const u8, data: []const u8) anyerror!bool {
        const a = ctx.a;
        if (std.mem.eql(u8, std.mem.trim(u8, data, " \t\r\n"), "[DONE]")) {
            ctx.done = true;
            return true;
        }
        const chunk = JS.parse(a, data) catch return false;
        if (JS.get(chunk, "error")) |errv| {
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
                ctx.err = providers.streamFailure(a, code, try JS.default(a, wrapped));
                return true;
            }
        }
        if (JS.truthy(JS.get(chunk, "model") orelse .null)) ctx.model = JS.get(chunk, "model").?;
        if (JS.truthy(JS.get(chunk, "usage") orelse .null)) ctx.usage_raw = JS.get(chunk, "usage").?;
        if (JS.get(chunk, "choices")) |choices| if (choices == .array) {
            for (choices.array.items) |choice| {
                const delta = JS.get(choice, "delta") orelse .null;
                if (JS.truthy(JS.get(delta, "refusal") orelse .null)) ctx.refused = true;
                if (JS.truthy(JS.get(delta, "reasoning_details") orelse .null)) {
                    try mergeStreamList(a, &ctx.reasoning_details, JS.get(delta, "reasoning_details").?);
                }
                const rc = JS.get(delta, "reasoning_content") orelse .null;
                const rr = JS.get(delta, "reasoning") orelse .null;
                const piece_j = if (JS.truthy(rc)) rc else rr;
                if (piece_j == .string and piece_j.string.len != 0) {
                    if (!ctx.started_reasoning) {
                        ctx.started_reasoning = true;
                        if (ctx.ex.onStream(a, "response.reasoning_summary_part.added", JS.obj())) |e| {
                            ctx.err = e;
                            return true;
                        }
                    }
                    try ctx.reasoning.appendSlice(a, piece_j.string);
                    var d = JS.obj();
                    try JS.putStr(a, &d, "delta", piece_j.string);
                    if (ctx.ex.onStream(a, "response.reasoning_summary_text.delta", d)) |e| {
                        ctx.err = e;
                        return true;
                    }
                }
                if (JS.get(delta, "content")) |c| if (c == .string and c.string.len != 0) {
                    try ctx.content.appendSlice(a, c.string);
                    var d = JS.obj();
                    try JS.putStr(a, &d, "delta", c.string);
                    if (ctx.ex.onStream(a, "response.output_text.delta", d)) |e| {
                        ctx.err = e;
                        return true;
                    }
                };
                if (JS.get(delta, "tool_calls")) |tcs| if (tcs == .array) {
                    for (tcs.array.items) |tc| {
                        const idx = if (JS.get(tc, "index")) |iv| JS.intOf(iv) else @as(i64, @intCast(ctx.calls.count()));
                        const gop = try ctx.calls.getOrPut(a, idx);
                        if (!gop.found_existing) {
                            var slot = JS.obj();
                            try JS.put(a, &slot, "id", .null);
                            try JS.putStr(a, &slot, "type", "function");
                            var fnv = JS.obj();
                            try JS.putStr(a, &fnv, "name", "");
                            try JS.putStr(a, &fnv, "arguments", "");
                            try JS.put(a, &slot, "function", fnv);
                            gop.value_ptr.* = slot;
                            try ctx.call_indexes.append(a, idx);
                        }
                        const slot = gop.value_ptr;
                        if (JS.truthy(JS.get(tc, "id") orelse .null)) try slot.object.put(a, "id", JS.get(tc, "id").?);
                        const fn_in = JS.get(tc, "function") orelse .null;
                        for ([_][]const u8{ "name", "arguments" }) |key| {
                            if (JS.string(fn_in, key)) |piece| {
                                const fn_ptr = slot.object.getPtr("function").?;
                                const before = JS.string(fn_ptr.*, key) orelse "";
                                try fn_ptr.object.put(a, key, JS.str(try std.fmt.allocPrint(a, "{s}{s}", .{ before, piece })));
                            }
                        }
                        if (tc == .object) {
                            var it = tc.object.iterator();
                            while (it.next()) |e| {
                                const k = e.key_ptr.*;
                                const v = e.value_ptr.*;
                                if (std.mem.eql(u8, k, "index") or std.mem.eql(u8, k, "id") or std.mem.eql(u8, k, "type") or std.mem.eql(u8, k, "function") or v == .null) continue;
                                if (v == .object and slot.object.get(k) != null and slot.object.get(k).? == .object) {
                                    const old = slot.object.get(k).?;
                                    var merged = try JS.clone(a, old);
                                    var nit = v.object.iterator();
                                    while (nit.next()) |ne| try merged.object.put(a, ne.key_ptr.*, ne.value_ptr.*);
                                    try slot.object.put(a, k, merged);
                                } else {
                                    try slot.object.put(a, k, v);
                                }
                            }
                        }
                    }
                };
                if (JS.string(choice, "finish_reason")) |f| {
                    if (f.len != 0) ctx.finish = f;
                }
            }
        };
        return false;
    }
};

pub fn readStream(a: Allocator, reader: *Io.Reader, ex: providers.Exchange) !providers.Result {
    var ctx = StreamCtx{ .a = a, .ex = ex };
    defer ctx.deinit(a);
    sse.forEach(a, reader, &ctx, StreamCtx.onEvent) catch |e| {
        if (core.requested()) return .{ .err = .cancelled };
        if (std.mem.eql(u8, @errorName(e), "StreamTooLong")) return .{ .err = .{ .interrupted = try a.dupe(u8, "an event was too large") } };
        const net = http.classifyErr(a, e);
        return .{ .err = .{ .interrupted = try net.problem(a) } };
    };
    if (core.requested()) return .{ .err = .cancelled };
    if (ctx.err) |e| return .{ .err = e };
    if (!ctx.done and ctx.finish == null) return .{ .err = .{ .interrupted = try a.dupe(u8, "the stream ended before its final chunk") } };
    if (ctx.started_reasoning) if (ex.onStream(a, "response.reasoning_summary_part.done", JS.obj())) |e| return .{ .err = e };
    if (ex.onStream(a, "response.output_item.done", JS.obj())) |e| return .{ .err = e };
    if (ex.onStream(a, "response.completed", JS.obj())) |e| return .{ .err = e };
    var msg = JS.obj();
    try JS.putStr(a, &msg, "role", "assistant");
    if (ctx.content.items.len != 0) {
        try JS.putStr(a, &msg, "content", try a.dupe(u8, ctx.content.items));
    } else if (ctx.calls.count() == 0) {
        try JS.put(a, &msg, "content", .null);
    } else {
        try JS.putStr(a, &msg, "content", "");
    }
    if (ctx.calls.count() != 0) {
        std.mem.sort(i64, ctx.call_indexes.items, {}, struct {
            fn less(_: void, x: i64, y: i64) bool {
                return x < y;
            }
        }.less);
        var list = JS.arr(a);
        for (ctx.call_indexes.items, 0..) |idx, n| {
            var c = try JS.clone(a, ctx.calls.get(idx).?);
            if (!JS.truthy(JS.get(c, "id") orelse .null)) {
                try c.object.put(a, "id", JS.str(try std.fmt.allocPrint(a, "call_{d}", .{n})));
            }
            try list.array.append(c);
        }
        try JS.put(a, &msg, "tool_calls", list);
    }
    if (ctx.reasoning.items.len != 0) try JS.putStr(a, &msg, "reasoning_content", try a.dupe(u8, ctx.reasoning.items));
    if (ctx.reasoning_details.items.len != 0) {
        var rd = JS.arr(a);
        for (ctx.reasoning_details.items) |x| try rd.array.append(x);
        try JS.put(a, &msg, "reasoning_details", rd);
    }
    return .{ .ok = try normalized(a, msg, if (ctx.usage_raw == .null) JS.obj() else ctx.usage_raw, ctx.model, ctx.finish, ctx.refused) };
}

const PostOutcome = struct { out: J, assembled: bool };

fn postOnce(io: Io, a: Allocator, req: providers.Request, url: []const u8, headers: []const std.http.Header, ex: providers.Exchange) !providers.Result {
    const req_body = try body(a, req);
    ex.sending(a, req_body, "messages", null);
    const pe = try http.post(io, a, url, headers, try JS.default(a, req_body));
    var resp = switch (pe) {
        .response => |r| r,
        else => return .{ .err = providers.mapPostError(a, pe) },
    };
    defer resp.deinit();
    const streamed = JS.truthy(JS.get(req_body, "stream") orelse .null);
    const is_sse = std.mem.indexOf(u8, resp.content_type, "event-stream") != null;
    const is_json = std.mem.indexOf(u8, resp.content_type, "json") != null;
    var assembled = false;
    if (is_sse or (streamed and !is_json)) {
        assembled = true;
        var r = try readStream(a, resp.reader(), ex);
        if (r == .err and r.err == .stream_failure and r.err.stream_failure.retry_after == null) {
            r.err.stream_failure.retry_after = resp.retry_after;
        }
        return r;
    }
    const text = resp.readAll(a, 10_000_000) catch |e| {
        if (core.requested()) return .{ .err = .cancelled };
        const net = http.classifyErr(a, e);
        return .{ .err = .{ .interrupted = try net.problem(a) } };
    };
    if (core.requested()) return .{ .err = .cancelled };
    const data = JS.parse(a, text) catch return .{ .err = .{ .unparseable = @import("responses.zig").decodeError(a, text) } };
    return .{ .ok = data };
}

pub fn send(io: Io, a: Allocator, req: providers.Request, ex: providers.Exchange) !providers.Result {
    const cfg = req.cfg;
    const api_base = cfg.text("api_base") orelse {
        var err = JS.obj();
        var inner = JS.obj();
        try JS.putStr(a, &inner, "message", "openai-chat needs api_base, e.g. https://openrouter.ai/api/v1");
        try JS.put(a, &err, "error", inner);
        return .{ .err = .{ .status = .{ .status = 400, .body = try JS.default(a, err), .retry_after = null } } };
    };
    var headers_buf = std.ArrayList(std.http.Header).empty;
    defer headers_buf.deinit(a);
    try headers_buf.append(a, .{ .name = "Content-Type", .value = "application/json" });
    if (req.token) |token| try headers_buf.append(a, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{token}) });
    const host = try http.hostLower(a, api_base);
    if (std.mem.indexOf(u8, host, "openrouter.ai") != null) {
        try headers_buf.append(a, .{ .name = "x-session-id", .value = try core.dashedUuid(a, req.session_id) });
    }
    if (std.mem.eql(u8, host, "opencode.ai") or std.mem.endsWith(u8, host, ".opencode.ai") or
        std.mem.eql(u8, cfg.text("api_key_env") orelse "", "OPENCODE_API_KEY"))
    {
        try headers_buf.append(a, .{ .name = "x-opencode-session", .value = try core.dashedUuid(a, req.session_id) });
        try headers_buf.append(a, .{ .name = "User-Agent", .value = "zhand" });
    }
    const base = std.mem.trimEnd(u8, api_base, "/");
    const url = try std.fmt.allocPrint(a, "{s}/chat/completions", .{base});
    var res = try postOnce(io, a, req, url, headers_buf.items, ex);
    if (res == .err and res.err == .status and res.err.status.status == 400 and std.mem.indexOf(u8, res.err.status.body, "stream_options") != null and !req.no_stream_options.* and cfg.flag("stream", true)) {
        req.no_stream_options.* = true;
        res = try postOnce(io, a, req, url, headers_buf.items, ex);
    }
    if (res == .err) return res;
    // When the body streamed, `send` already normalized it; a non-streamed JSON reply needs from_json.
    // postOnce cannot tell us; detect via presence of normalized status.
    if (JS.get(res.ok, "status") != null) return res;
    const checked = try providers.checkJsonReply(a, res.ok, struct {
        fn complete(d: J) bool {
            const choices = JS.get(d, "choices") orelse return false;
            if (!JS.truthy(choices) or choices != .array or choices.array.items.len == 0) return false;
            const choice = choices.array.items[0];
            const msg = JS.get(choice, "message") orelse return false;
            if (msg != .object) return false;
            if (JS.get(choice, "finish_reason")) |f| if (f == .null) return false;
            return true;
        }
    }.complete);
    if (checked == .err) return checked;
    return .{ .ok = try fromJson(a, checked.ok) };
}
