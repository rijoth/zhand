//! A transcript in one API's format written in another's. Earlier reasoning is left out.

const std = @import("std");
const Allocator = std.mem.Allocator;
const JS = @import("../json.zig");
const J = JS.J;
const providers = @import("../providers.zig");
const chat = @import("chat.zig");
const core = @import("../core.zig");

const OTHER_URL_IMAGE = "[harness] an image that was not inline data was left out when the transcript changed format";

fn validAnthropicId(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

fn pyStr(a: Allocator, v: J) ![]const u8 {
    return switch (v) {
        .string => |s| s,
        else => if (!JS.truthy(v)) "" else try JS.default(a, v),
    };
}

fn anthropicId(a: Allocator, raw: J, mapping: *std.StringHashMapUnmanaged([]const u8)) ![]const u8 {
    const s = try pyStr(a, raw);
    if (mapping.get(s)) |id| return id;
    if (validAnthropicId(s)) {
        var used = false;
        var it = mapping.valueIterator();
        while (it.next()) |v| if (std.mem.eql(u8, v.*, s)) {
            used = true;
        };
        if (!used) {
            try mapping.put(a, s, s);
            return s;
        }
    }
    var cleaned: std.ArrayList(u8) = .empty;
    defer cleaned.deinit(a);
    for (s) |c| {
        try cleaned.append(a, if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') c else '_');
    }
    const pretake = cleaned.items[0..@min(cleaned.items.len, 48)];
    const trimmed = std.mem.trim(u8, pretake, "_");
    const stem = if (trimmed.len == 0) "call" else trimmed;
    const hash = try core.sha256Hex(a, s);
    const joined = try std.fmt.allocPrint(a, "{s}_{s}", .{ stem, hash[0..12] });
    const cand = try a.dupe(u8, joined[0..@min(joined.len, 64)]);
    try mapping.put(a, s, cand);
    return cand;
}

fn plain(a: Allocator, content: J) ![]u8 {
    switch (content) {
        .string => |s| return a.dupe(u8, s),
        .array => |parts| {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a);
            for (parts.items) |p| {
                if (p != .object) continue;
                const t = JS.string(p, "type") orelse continue;
                if (std.mem.eql(u8, t, "text") or std.mem.eql(u8, t, "input_text") or std.mem.eql(u8, t, "output_text")) {
                    try out.appendSlice(a, try pyStr(a, JS.get(p, "text") orelse .null));
                }
            }
            return out.toOwnedSlice(a);
        },
        else => return a.dupe(u8, ""),
    }
}

fn imageUrl(a: Allocator, p: J) ![]const u8 {
    const raw = JS.get(p, "image_url") orelse .null;
    const url = if (raw == .object) (JS.get(raw, "url") orelse .null) else raw;
    return pyStr(a, url);
}

fn anthropicParts(a: Allocator, content: J) ![]J {
    var out: std.ArrayList(J) = .empty;
    defer out.deinit(a);
    if (content == .string) {
        if (content.string.len != 0) {
            var b = JS.obj();
            try JS.putStr(a, &b, "type", "text");
            try JS.putStr(a, &b, "text", content.string);
            try out.append(a, b);
        }
        return out.toOwnedSlice(a);
    }
    if (content == .array) {
        for (content.array.items) |p| {
            const t = JS.string(p, "type") orelse continue;
            if (std.mem.eql(u8, t, "input_text") or std.mem.eql(u8, t, "output_text") or std.mem.eql(u8, t, "text")) {
                if (JS.truthy(JS.get(p, "text") orelse .null)) {
                    var b = JS.obj();
                    try JS.putStr(a, &b, "type", "text");
                    try JS.put(a, &b, "text", JS.get(p, "text").?);
                    try out.append(a, b);
                }
            } else if (std.mem.eql(u8, t, "refusal") and JS.truthy(JS.get(p, "refusal") orelse .null)) {
                var b = JS.obj();
                try JS.putStr(a, &b, "type", "text");
                try JS.put(a, &b, "text", JS.get(p, "refusal").?);
                try out.append(a, b);
            } else if (std.mem.eql(u8, t, "input_image") or std.mem.eql(u8, t, "image_url")) {
                const url = try imageUrl(a, p);
                if (providers.dataUrl(url)) |du| {
                    var b = JS.obj();
                    try JS.putStr(a, &b, "type", "image");
                    var src = JS.obj();
                    try JS.putStr(a, &src, "type", "base64");
                    try JS.putStr(a, &src, "media_type", du.media);
                    try JS.putStr(a, &src, "data", du.data);
                    try JS.put(a, &b, "source", src);
                    try out.append(a, b);
                } else {
                    var b = JS.obj();
                    try JS.putStr(a, &b, "type", "text");
                    try JS.putStr(a, &b, "text", OTHER_URL_IMAGE);
                    try out.append(a, b);
                }
            }
        }
    }
    return out.toOwnedSlice(a);
}

fn pushBlocks(a: Allocator, out: *std.ArrayList(J), role: []const u8, blocks: []J) !void {
    if (blocks.len == 0) return;
    if (std.mem.eql(u8, role, "assistant") and out.items.len > 0 and std.mem.eql(u8, JS.string(out.items[out.items.len - 1], "role") orelse "", "assistant")) {
        const last = &out.items[out.items.len - 1];
        if (last.object.getPtr("content")) |cp| if (cp.* == .array) {
            for (blocks) |b| try cp.array.append(b);
            return;
        };
    }
    var arr = JS.arr(a);
    for (blocks) |b| try arr.array.append(b);
    var m = JS.obj();
    try JS.putStr(a, &m, "role", role);
    try JS.put(a, &m, "content", arr);
    try out.append(a, m);
}

pub fn toAnthropic(a: Allocator, items: []const J) ![]J {
    var out: std.ArrayList(J) = .empty;
    defer out.deinit(a);
    var ids: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer ids.deinit(a);
    for (items) |it| {
        const t = JS.string(it, "type");
        const role = JS.string(it, "role");
        if (t != null and std.mem.eql(u8, t.?, "function_call")) {
            const args = JS.string(it, "arguments") orelse "{}";
            const raw_args = if (args.len == 0) "{}" else args;
            const parsed = JS.parseMaybe(a, raw_args);
            const input: J = if (parsed != null and parsed.? == .object) parsed.? else JS.obj();
            const id = try anthropicId(a, JS.get(it, "call_id") orelse .null, &ids);
            var block = JS.obj();
            try JS.putStr(a, &block, "type", "tool_use");
            try JS.putStr(a, &block, "id", id);
            try JS.put(a, &block, "name", JS.get(it, "name") orelse .null);
            try JS.put(a, &block, "input", input);
            var blocks_arr = try a.alloc(J, 1);
            blocks_arr[0] = block;
            try pushBlocks(a, &out, "assistant", blocks_arr);
        } else if (t != null and std.mem.eql(u8, t.?, "function_call_output")) {
            const o = JS.get(it, "output") orelse .null;
            var content: J = JS.str("");
            if (o == .string) {
                content = o;
            } else {
                const parts = try anthropicParts(a, o);
                defer a.free(parts);
                if (parts.len == 0) {
                    content = JS.str("");
                } else {
                    var arr = JS.arr(a);
                    for (parts) |p| try arr.array.append(p);
                    content = arr;
                }
            }
            const id = try anthropicId(a, JS.get(it, "call_id") orelse .null, &ids);
            var block = JS.obj();
            try JS.putStr(a, &block, "type", "tool_result");
            try JS.putStr(a, &block, "tool_use_id", id);
            try JS.put(a, &block, "content", content);
            const blocks_arr = try a.alloc(J, 1);
            blocks_arr[0] = block;
            try pushBlocks(a, &out, "user", blocks_arr);
        } else if (t != null and std.mem.eql(u8, t.?, "reasoning")) {
            continue;
        } else if (role != null and (std.mem.eql(u8, role.?, "developer") or std.mem.eql(u8, role.?, "system"))) {
            var m = JS.obj();
            try JS.putStr(a, &m, "role", "system");
            try JS.putStr(a, &m, "content", try plain(a, JS.get(it, "content") orelse .null));
            try out.append(a, m);
        } else if (role != null and (std.mem.eql(u8, role.?, "user") or std.mem.eql(u8, role.?, "assistant"))) {
            const blocks = try anthropicParts(a, JS.get(it, "content") orelse .null);
            defer a.free(blocks);
            try pushBlocks(a, &out, role.?, blocks);
        }
    }
    return out.toOwnedSlice(a);
}

fn pyNone(a: Allocator, v: J) ![]const u8 {
    return switch (v) {
        .null => "None",
        .string => |s| s,
        else => try JS.default(a, v),
    };
}

fn responsesParts(a: Allocator, blocks: []const J) ![]J {
    var out: std.ArrayList(J) = .empty;
    defer out.deinit(a);
    for (blocks) |b| {
        const t = JS.string(b, "type") orelse continue;
        if (std.mem.eql(u8, t, "text") or std.mem.eql(u8, t, "input_text") or std.mem.eql(u8, t, "output_text")) {
            if (JS.truthy(JS.get(b, "text") orelse .null)) {
                var p = JS.obj();
                try JS.putStr(a, &p, "type", "input_text");
                try JS.put(a, &p, "text", JS.get(b, "text").?);
                try out.append(a, p);
            }
        } else if (std.mem.eql(u8, t, "image")) {
            const src = JS.get(b, "source") orelse .null;
            if (std.mem.eql(u8, JS.string(src, "type") orelse "", "base64")) {
                const url = try std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ try pyNone(a, JS.get(src, "media_type") orelse .null), try pyNone(a, JS.get(src, "data") orelse .null) });
                var p = JS.obj();
                try JS.putStr(a, &p, "type", "input_image");
                try JS.putStr(a, &p, "image_url", url);
                try out.append(a, p);
            } else {
                var p = JS.obj();
                try JS.putStr(a, &p, "type", "input_text");
                try JS.putStr(a, &p, "text", OTHER_URL_IMAGE);
                try out.append(a, p);
            }
        } else if (std.mem.eql(u8, t, "image_url")) {
            const url = try imageUrl(a, b);
            if (url.len != 0) {
                var p = JS.obj();
                try JS.putStr(a, &p, "type", "input_image");
                try JS.putStr(a, &p, "image_url", url);
                try out.append(a, p);
            }
        } else if (std.mem.eql(u8, t, "input_image")) {
            if (JS.truthy(JS.get(b, "image_url") orelse .null)) {
                var p = JS.obj();
                try JS.putStr(a, &p, "type", "input_image");
                try JS.putStr(a, &p, "image_url", try pyStr(a, JS.get(b, "image_url").?));
                try out.append(a, p);
            }
        }
    }
    return out.toOwnedSlice(a);
}

pub fn toResponses(a: Allocator, items: []const J) ![]J {
    var out: std.ArrayList(J) = .empty;
    defer out.deinit(a);
    for (items) |it| {
        const role = JS.string(it, "role") orelse "";
        const c = JS.get(it, "content") orelse .null;
        if (std.mem.eql(u8, role, "system")) {
            var parts = JS.arr(a);
            var p = JS.obj();
            try JS.putStr(a, &p, "type", "input_text");
            try JS.putStr(a, &p, "text", try plain(a, c));
            try parts.array.append(p);
            var m = JS.obj();
            try JS.putStr(a, &m, "type", "message");
            try JS.putStr(a, &m, "role", "developer");
            try JS.put(a, &m, "content", parts);
            try out.append(a, m);
            continue;
        }
        var blocks: std.ArrayList(J) = .empty;
        defer blocks.deinit(a);
        if (c == .string) {
            var b = JS.obj();
            try JS.putStr(a, &b, "type", "text");
            try JS.putStr(a, &b, "text", c.string);
            try blocks.append(a, b);
        } else if (c == .array) {
            for (c.array.items) |b| if (b == .object) try blocks.append(a, b);
        }
        if (std.mem.eql(u8, role, "assistant")) {
            var texts = std.ArrayList(J).empty;
            defer texts.deinit(a);
            for (blocks.items) |b| {
                const bt = JS.string(b, "type") orelse "";
                if (std.mem.eql(u8, bt, "text") and JS.truthy(JS.get(b, "text") orelse .null)) {
                    var t = JS.obj();
                    try JS.putStr(a, &t, "type", "output_text");
                    try JS.put(a, &t, "text", JS.get(b, "text").?);
                    try texts.append(a, t);
                } else if (std.mem.eql(u8, bt, "tool_use")) {
                    if (texts.items.len != 0) {
                        var content = JS.arr(a);
                        for (texts.items) |t| try content.array.append(t);
                        texts.clearRetainingCapacity();
                        var m = JS.obj();
                        try JS.putStr(a, &m, "type", "message");
                        try JS.putStr(a, &m, "role", "assistant");
                        try JS.put(a, &m, "content", content);
                        try out.append(a, m);
                    }
                    const input = if (JS.truthy(JS.get(b, "input") orelse .null)) JS.get(b, "input").? else JS.obj();
                    var fc = JS.obj();
                    try JS.putStr(a, &fc, "type", "function_call");
                    try JS.put(a, &fc, "call_id", JS.get(b, "id") orelse .null);
                    try JS.put(a, &fc, "name", JS.get(b, "name") orelse .null);
                    try JS.putStr(a, &fc, "arguments", try JS.default(a, input));
                    try out.append(a, fc);
                }
            }
            if (texts.items.len != 0) {
                var content = JS.arr(a);
                for (texts.items) |t| try content.array.append(t);
                var m = JS.obj();
                try JS.putStr(a, &m, "type", "message");
                try JS.putStr(a, &m, "role", "assistant");
                try JS.put(a, &m, "content", content);
                try out.append(a, m);
            }
        } else if (std.mem.eql(u8, role, "user")) {
            var parts = std.ArrayList(J).empty;
            defer parts.deinit(a);
            for (blocks.items) |b| {
                const bt = JS.string(b, "type") orelse "";
                if (std.mem.eql(u8, bt, "tool_result")) {
                    const rc = JS.get(b, "content") orelse .null;
                    var sub: []J = &.{};
                    var text: []const u8 = "";
                    if (rc == .array) {
                        sub = try responsesParts(a, rc.array.items);
                        text = try plain(a, rc);
                    } else {
                        text = try pyStr(a, rc);
                    }
                    var fco = JS.obj();
                    try JS.putStr(a, &fco, "type", "function_call_output");
                    try JS.put(a, &fco, "call_id", JS.get(b, "tool_use_id") orelse .null);
                    try JS.putStr(a, &fco, "output", text);
                    try out.append(a, fco);
                    var images = std.ArrayList(J).empty;
                    defer images.deinit(a);
                    for (sub) |p| if (std.mem.eql(u8, JS.string(p, "type") orelse "", "input_image")) try images.append(a, p);
                    if (images.items.len != 0) {
                        var arr = JS.arr(a);
                        for (images.items) |im| try arr.array.append(im);
                        var m = JS.obj();
                        try JS.putStr(a, &m, "type", "message");
                        try JS.putStr(a, &m, "role", "user");
                        try JS.put(a, &m, "content", arr);
                        try out.append(a, m);
                    }
                } else {
                    const sub = try responsesParts(a, &.{b});
                    defer a.free(sub);
                    for (sub) |p| try parts.append(a, p);
                }
            }
            if (parts.items.len != 0) {
                var arr = JS.arr(a);
                for (parts.items) |p| try arr.array.append(p);
                var m = JS.obj();
                try JS.putStr(a, &m, "type", "message");
                try JS.putStr(a, &m, "role", "user");
                try JS.put(a, &m, "content", arr);
                try out.append(a, m);
            }
        }
    }
    return out.toOwnedSlice(a);
}

pub fn responsesToChat(a: Allocator, items: []const J) ![]J {
    var out: std.ArrayList(J) = .empty;
    defer out.deinit(a);
    for (items) |it| {
        const role = JS.string(it, "role") orelse "";
        const t = JS.string(it, "type");
        if (t != null and std.mem.eql(u8, t.?, "reasoning")) continue;
        if (t != null and std.mem.eql(u8, t.?, "function_call")) {
            const args = JS.string(it, "arguments") orelse "{}";
            var fnv = JS.obj();
            try JS.put(a, &fnv, "name", if (JS.truthy(JS.get(it, "name") orelse .null)) JS.get(it, "name").? else JS.str(""));
            try JS.putStr(a, &fnv, "arguments", if (args.len == 0) "{}" else args);
            var call = JS.obj();
            try JS.put(a, &call, "id", JS.get(it, "call_id") orelse .null);
            try JS.putStr(a, &call, "type", "function");
            try JS.put(a, &call, "function", fnv);
            if (out.items.len > 0 and std.mem.eql(u8, JS.string(out.items[out.items.len - 1], "role") orelse "", "assistant")) {
                const last = &out.items[out.items.len - 1];
                if (last.object.getPtr("tool_calls")) |tcs| {
                    if (tcs.* == .array) try tcs.array.append(call) else {
                        var arr = JS.arr(a);
                        try arr.array.append(call);
                        try last.object.put(a, "tool_calls", arr);
                    }
                } else {
                    var arr = JS.arr(a);
                    try arr.array.append(call);
                    try last.object.put(a, "tool_calls", arr);
                }
            } else {
                var arr = JS.arr(a);
                try arr.array.append(call);
                var m = JS.obj();
                try JS.putStr(a, &m, "role", "assistant");
                try JS.putStr(a, &m, "content", "");
                try JS.put(a, &m, "tool_calls", arr);
                try out.append(a, m);
            }
            continue;
        }
        if (t != null and std.mem.eql(u8, t.?, "function_call_output")) {
            const o = JS.get(it, "output") orelse .null;
            var m = JS.obj();
            try JS.putStr(a, &m, "role", "tool");
            try JS.put(a, &m, "tool_call_id", JS.get(it, "call_id") orelse .null);
            try JS.putStr(a, &m, "content", if (o == .string) o.string else try plain(a, o));
            try out.append(a, m);
            continue;
        }
        if (std.mem.eql(u8, role, "developer") or std.mem.eql(u8, role, "system")) {
            var m = JS.obj();
            try JS.putStr(a, &m, "role", "user");
            try JS.putStr(a, &m, "content", try plain(a, JS.get(it, "content") orelse .null));
            try out.append(a, m);
        } else if (std.mem.eql(u8, role, "user")) {
            const c = JS.get(it, "content") orelse .null;
            if (c == .string) {
                var m = JS.obj();
                try JS.putStr(a, &m, "role", "user");
                try JS.put(a, &m, "content", c);
                try out.append(a, m);
            } else {
                const parts = if (c == .array) try responsesParts(a, c.array.items) else &.{};
                const arr = JS.arr(a);
                var arrv = arr;
                for (parts) |p| try arrv.array.append(p);
                try out.append(a, try chat.user(a, arrv.array.items));
            }
        } else if (std.mem.eql(u8, role, "assistant")) {
            const text = try plain(a, JS.get(it, "content") orelse .null);
            if (text.len != 0) {
                if (out.items.len > 0 and std.mem.eql(u8, JS.string(out.items[out.items.len - 1], "role") orelse "", "assistant") and !JS.truthy(JS.get(out.items[out.items.len - 1], "tool_calls") orelse .null)) {
                    const last = &out.items[out.items.len - 1];
                    const before = try pyStr(a, JS.get(last.*, "content") orelse .null);
                    try last.object.put(a, "content", JS.str(try std.fmt.allocPrint(a, "{s}{s}", .{ before, text })));
                } else {
                    var m = JS.obj();
                    try JS.putStr(a, &m, "role", "assistant");
                    try JS.putStr(a, &m, "content", text);
                    try out.append(a, m);
                }
            }
        }
    }
    return out.toOwnedSlice(a);
}

pub fn chatToResponses(a: Allocator, items: []const J) ![]J {
    var out: std.ArrayList(J) = .empty;
    defer out.deinit(a);
    for (items) |it| {
        const c = JS.get(it, "content") orelse .null;
        const role = JS.string(it, "role") orelse "";
        if (std.mem.eql(u8, role, "system") or std.mem.eql(u8, role, "developer")) {
            var parts = JS.arr(a);
            var p = JS.obj();
            try JS.putStr(a, &p, "type", "input_text");
            try JS.putStr(a, &p, "text", try plain(a, c));
            try parts.array.append(p);
            var m = JS.obj();
            try JS.putStr(a, &m, "type", "message");
            try JS.putStr(a, &m, "role", "developer");
            try JS.put(a, &m, "content", parts);
            try out.append(a, m);
        } else if (std.mem.eql(u8, role, "user")) {
            var parts = std.ArrayList(J).empty;
            defer parts.deinit(a);
            if (c == .string) {
                var p = JS.obj();
                try JS.putStr(a, &p, "type", "input_text");
                try JS.putStr(a, &p, "text", c.string);
                try parts.append(a, p);
            } else if (c == .array) {
                const sub = try responsesParts(a, c.array.items);
                defer a.free(sub);
                for (sub) |p| try parts.append(a, p);
            }
            if (parts.items.len != 0) {
                var arr = JS.arr(a);
                for (parts.items) |p| try arr.array.append(p);
                var m = JS.obj();
                try JS.putStr(a, &m, "type", "message");
                try JS.putStr(a, &m, "role", "user");
                try JS.put(a, &m, "content", arr);
                try out.append(a, m);
            }
        } else if (std.mem.eql(u8, role, "assistant")) {
            const text = try plain(a, c);
            if (text.len != 0) {
                var parts = JS.arr(a);
                var p = JS.obj();
                try JS.putStr(a, &p, "type", "output_text");
                try JS.putStr(a, &p, "text", text);
                try parts.array.append(p);
                var m = JS.obj();
                try JS.putStr(a, &m, "type", "message");
                try JS.putStr(a, &m, "role", "assistant");
                try JS.put(a, &m, "content", parts);
                try out.append(a, m);
            }
            if (JS.get(it, "tool_calls")) |tcs| if (tcs == .array) {
                for (tcs.array.items) |tc| {
                    const fnv = JS.get(tc, "function") orelse .null;
                    const args = JS.string(fnv, "arguments") orelse "{}";
                    var fc = JS.obj();
                    try JS.putStr(a, &fc, "type", "function_call");
                    try JS.put(a, &fc, "call_id", JS.get(tc, "id") orelse .null);
                    try JS.put(a, &fc, "name", JS.get(fnv, "name") orelse .null);
                    try JS.putStr(a, &fc, "arguments", if (args.len == 0) "{}" else args);
                    try out.append(a, fc);
                }
            };
        } else if (std.mem.eql(u8, role, "tool")) {
            var fco = JS.obj();
            try JS.putStr(a, &fco, "type", "function_call_output");
            try JS.put(a, &fco, "call_id", JS.get(it, "tool_call_id") orelse .null);
            try JS.putStr(a, &fco, "output", if (c == .string) c.string else try plain(a, c));
            try out.append(a, fco);
        }
    }
    return out.toOwnedSlice(a);
}

pub fn convert(a: Allocator, items: []const J, src: providers.Kind, dst: providers.Kind) ![]J {
    if (src == dst) {
        const out = try a.alloc(J, items.len);
        for (items, 0..) |it, i| out[i] = it;
        return out;
    }
    const responses = switch (src) {
        .responses => try convert(a, items, .responses, .responses),
        .anthropic => try toResponses(a, items),
        .chat => try chatToResponses(a, items),
    };
    return switch (dst) {
        .responses => responses,
        .anthropic => toAnthropic(a, responses),
        .chat => responsesToChat(a, responses),
    };
}
