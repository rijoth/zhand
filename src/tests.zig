//! Unit tests for the core primitives, codecs, compactions, tools, and session files.

const std = @import("std");
const Io = std.Io;
const JS = @import("json.zig");
const J = JS.J;
const core = @import("core.zig");
const config = @import("config.zig");
const compaction = @import("compaction.zig");
const pricing = @import("pricing.zig");
const providers = @import("providers.zig");
const failures = @import("failures.zig");
const shellenv = @import("shellenv.zig");
const transcript = @import("transcript.zig");
const progress = @import("progress.zig");
const skills = @import("skills.zig");
const trace = @import("trace.zig");
const session = @import("session.zig");
const fsutil = @import("fsutil.zig");
const export_mod = @import("export.zig");
const agent_mod = @import("agent.zig");
const env = @import("env.zig");
const settings = @import("settings.zig");
const mcp = @import("mcp.zig");
const connections = @import("connections.zig");
const snapshots = @import("snapshots.zig");

const io = std.testing.io;

fn tmpPath(a: std.mem.Allocator, name: []const u8) ![]u8 {
    const rnd = core.randomHex(io, a, 6) catch "000000";
    return std.fmt.allocPrint(a, "/tmp/tokencode-test-{s}-{s}", .{ name, rnd });
}

test "json python-compatible formatting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try JS.parse(a, "{\"a\":1,\"b\":[true,null,\"é\\n\"],\"c\":0.5}");
    try std.testing.expectEqualStrings("{\"a\": 1, \"b\": [true, null, \"\\u00e9\\n\"], \"c\": 0.5}", try JS.default(a, v));
    try std.testing.expectEqualStrings("{\"a\":1,\"b\":[true,null,\"é\\n\"],\"c\":0.5}", try JS.compact(a, v));
    try std.testing.expectEqualStrings("{\n \"a\": 1,\n \"b\": [\n  true,\n  null,\n  \"é\\n\"\n ],\n \"c\": 0.5\n}", try JS.indented(a, v));
    try std.testing.expectEqualStrings("{\"a\": 1, \"b\": [true, null, \"é\\n\"], \"c\": 0.5}", try JS.unicode(a, v));
    try std.testing.expectEqualStrings("{\n \"a\": 1,\n \"b\": [\n  true,\n  null,\n  \"\\u00e9\\n\"\n ],\n \"c\": 0.5\n}", try JS.indentedAscii(a, v));
    try std.testing.expectEqualStrings("1.5e+20", try JS.floatRepr(a, 1.5e20));
    try std.testing.expectEqualStrings("0.0001", try JS.floatRepr(a, 0.0001));
    try std.testing.expectEqualStrings("1.0", try JS.floatRepr(a, 1.0));
    try std.testing.expectEqualStrings("1e-05", try JS.floatRepr(a, 0.00001));
}

test "config defaults and overlay preserve unknown keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults = try config.defaultConfig(a);
    try std.testing.expectEqualStrings("gpt-6-astra", JS.string(defaults, "model").?);
    try std.testing.expectEqualStrings("https://api.openai.com/v1", JS.string(defaults, "api_base").?);
    try std.testing.expect(defaults.object.get("_doc") != null);
    try std.testing.expectEqual(@as(i64, 120), JS.intField(defaults, "bash_timeout_s"));
    const overlay = try JS.parse(a, "{\"model\":\"m\",\"custom\":{\"x\":1}}");
    const cfg = try config.Config.fromJson(a, overlay);
    try std.testing.expectEqualStrings("m", cfg.model());
    try std.testing.expectEqualStrings("https://api.openai.com/v1", cfg.text("api_base").?);
    try std.testing.expect(cfg.v.object.get("custom") != null);
    try std.testing.expectEqual(@as(i64, 1), JS.intField(JS.get(cfg.v, "custom").?, "x"));
}

test "compaction validation, threshold, prepare, and overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(compaction.validate(try JS.parse(a, "{\"enabled\": true, \"threshold_tokens\": 100}")) == null);
    try std.testing.expectEqualStrings("compaction.enabled must be true or false", compaction.validate(try JS.parse(a, "{\"enabled\": 1}")).?);
    try std.testing.expectEqualStrings("unknown compaction setting", compaction.validate(try JS.parse(a, "{\"bogus\": 1}")).?);
    try std.testing.expect(compaction.validate(try JS.parse(a, "{\"model_overrides\": {\"nokey\": {}}}")) != null);

    var cfg = try config.Config.defaults(a);
    try cfg.set("context_window", JS.int(100_000));
    try std.testing.expectEqual(@as(?i64, 100_000 - 16384), compaction.threshold(&cfg, compaction.settings(&cfg)));
    try cfg.set("compaction", try JS.parse(a, "{\"threshold_tokens\": 5000}"));
    try std.testing.expectEqual(@as(?i64, 5000), compaction.threshold(&cfg, compaction.settings(&cfg)));

    const long = try std.fmt.allocPrint(a, "{s}", .{"x" ** 400});
    const user = struct {
        fn f(al: std.mem.Allocator, t: []const u8) !J {
            var parts = JS.arr(al);
            var p = JS.obj();
            try JS.putStr(al, &p, "type", "input_text");
            try JS.putStr(al, &p, "text", t);
            try parts.array.append(p);
            var m = JS.obj();
            try JS.putStr(al, &m, "type", "message");
            try JS.putStr(al, &m, "role", "user");
            try JS.put(al, &m, "content", parts);
            return m;
        }
    }.f;
    const reply = struct {
        fn f(al: std.mem.Allocator, t: []const u8) !J {
            var parts = JS.arr(al);
            var p = JS.obj();
            try JS.putStr(al, &p, "type", "output_text");
            try JS.putStr(al, &p, "text", t);
            try parts.array.append(p);
            var m = JS.obj();
            try JS.putStr(al, &m, "type", "message");
            try JS.putStr(al, &m, "role", "assistant");
            try JS.put(al, &m, "content", parts);
            return m;
        }
    }.f;
    var items: std.ArrayList(J) = .empty;
    try items.append(a, try user(a, "first"));
    try items.append(a, try reply(a, long));
    try items.append(a, try user(a, "second"));
    try items.append(a, try reply(a, long));
    try items.append(a, try user(a, "third"));
    try items.append(a, try reply(a, "ok"));
    const prepared = (try compaction.prepare(a, items.items, 50)).?;
    try std.testing.expect(std.mem.indexOf(u8, items.items[3].object.get("content").?.array.items[0].object.get("text").?.string, "xxxx") != null);
    try std.testing.expect(prepared.kept.len == 3);
    try std.testing.expect(prepared.history.len == 2);
    try std.testing.expect(prepared.prefix.len == 1);
    // Unanswered calls refuse compaction.
    var left: std.ArrayList(J) = .empty;
    try left.append(a, try user(a, "a"));
    var fc = JS.obj();
    try JS.putStr(a, &fc, "type", "function_call");
    try JS.putStr(a, &fc, "call_id", "c");
    try left.append(a, fc);
    try std.testing.expect((try compaction.prepare(a, left.items, 1)) == null);
    try std.testing.expect(compaction.overflow(400, null, "This model's maximum context length is 8192 tokens"));
    try std.testing.expect(compaction.overflow(413, null, ""));
    try std.testing.expect(!compaction.overflow(429, null, "rate limit: maximum context"));
}

test "pricing builtin, long context, and base model" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try pricing.builtin(a, "gpt-6-astra")).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.01), pricing.cost(p, 1000, 0, 0, 0), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 6.0), pricing.cost(p, 300_000, 0, 0, 0), 1e-9);
    try std.testing.expectEqualStrings("gpt-6-astra", try pricing.baseModel(a, "gw-gpt-6-astra"));
    try std.testing.expectEqualStrings("deepseek-reasoner", try pricing.baseModel(a, "deepseek/deepseek-reasoner"));
    try std.testing.expectEqualStrings("claude-opus-5-5", try pricing.baseModel(a, "my-gateway-claude-opus-5-5"));
    try std.testing.expectEqualStrings("gpt-6-astra", try pricing.baseModel(a, "gw/gpt-6-astra@team"));
}

test "shellenv filtering and fnmatch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(shellenv.fnmatch("AB1", "A[A-C][0-9]"));
    try std.testing.expect(!shellenv.fnmatch("AD1", "A[A-C][0-9]"));
    try std.testing.expect(shellenv.fnmatch("X", "[!Y]"));
    var src = std.process.Environ.Map.init(a);
    try src.put("PATH", "/bin");
    try src.put("OPENAI_API_KEY", "k");
    try src.put("MY_TOKEN", "t");
    try src.put("HOME", "/h");
    try src.put("X", "x");
    const pol = try JS.parse(a, "{\"ignore_default_excludes\": false}");
    var out = try shellenv.filterEnv(a, &src, pol);
    try std.testing.expect(out.get("PATH") != null and out.get("X") != null);
    try std.testing.expect(out.get("OPENAI_API_KEY") == null and out.get("MY_TOKEN") == null);
    const pol2 = try JS.parse(a, "{\"inherit\": \"core\", \"include_only\": [\"p*\"], \"set\": {\"A\": 1, \"B\": null}}");
    var out2 = try shellenv.filterEnv(a, &src, pol2);
    try std.testing.expect(out2.get("A") != null and out2.get("B") == null);
    try std.testing.expect(out2.get("PATH") != null);
    try std.testing.expect(out2.get("X") == null);
}

test "transcript truncate, argument validation, image size, and viewed images" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try transcript.truncateMiddle(a, "abcdefghij", 6, null);
    try std.testing.expect(std.mem.startsWith(u8, t, "abc"));
    try std.testing.expect(std.mem.endsWith(u8, t, "hij"));
    try std.testing.expect(std.mem.indexOf(u8, t, "4 chars truncated") != null);
    try std.testing.expect((try transcript.invalidArguments(a, "bash", try JS.parse(a, "[]"))) != null);
    try std.testing.expect((try transcript.invalidArguments(a, "bash", try JS.parse(a, "{\"command\": 1}"))) != null);
    try std.testing.expect((try transcript.invalidArguments(a, "bash", try JS.parse(a, "{\"command\": \"ls\", \"timeout_s\": \"x\"}"))) != null);
    try std.testing.expect((try transcript.invalidArguments(a, "bash", try JS.parse(a, "{\"command\": \"ls\", \"timeout_s\": \"30\"}"))) == null);
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x02\x08\x02\x00\x00\x00";
    const b64_buf = try a.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    const b64 = std.base64.standard.Encoder.encode(b64_buf, png);
    const url = try std.fmt.allocPrint(a, "data:image/png;base64,{s}", .{b64});
    const size = try transcript.imageSize(a, url);
    try std.testing.expectEqual(@as(i64, 1), JS.intField(size, "w"));
    try std.testing.expectEqual(@as(i64, 2), JS.intField(size, "h"));
    const msg = try JS.parse(a, "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"hi\"}]}");
    const img_msg = try JS.parse(a, "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,iVBORw0KGgo=\"},{\"type\":\"input_text\",\"text\":\"[shot]\"}]}");
    const before = [_]J{msg};
    const after = [_]J{ msg, img_msg };
    const viewed = (try transcript.viewedImages(a, &before, &after)).?;
    try std.testing.expectEqual(@as(usize, 1), viewed.len);
    const edited = try JS.parse(a, "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"bye\"}]}");
    const after2 = [_]J{edited};
    try std.testing.expect((try transcript.viewedImages(a, &before, &after2)) == null);
}

test "progress reminders fire after five silent replies at most three times" {
    const clock = struct {
        var tick: f64 = 0;
        fn f() f64 {
            return tick;
        }
    };
    clock.tick = 0;
    var r = progress.Reminder.withClock(clock.f);
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        r.observe("");
        try std.testing.expect(r.note() == null);
    }
    r.observe("");
    try std.testing.expect(r.note() != null);
    i = 0;
    while (i < 2) : (i += 1) {
        var k: usize = 0;
        while (k < 5) : (k += 1) r.observe("");
        try std.testing.expect(r.note() != null);
    }
    var k: usize = 0;
    while (k < 5) : (k += 1) r.observe("");
    try std.testing.expect(r.note() == null);
    r.observe("an update");
    try std.testing.expectEqual(@as(u32, 0), r.sent);
    var r2 = progress.Reminder.withClock(clock.f);
    clock.tick = 61.0;
    r2.observe("");
    try std.testing.expect(r2.note() != null);
}

test "skills front matter folds and quotes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const meta = try skills.frontMatter(a, "---\nname: \"deploy\"\n# note: skipped\ndescription: >\n  ship it\n  to prod\nother: 'x'\n---\nbody: not read");
    try std.testing.expectEqualStrings("deploy", meta.get("name").?);
    try std.testing.expectEqualStrings("ship it to prod", meta.get("description").?);
    try std.testing.expectEqualStrings("x", meta.get("other").?);
    try std.testing.expect(meta.get("body") == null);
    try std.testing.expect((try skills.frontMatter(a, "no front matter\nname: x")).count() == 0);
}

test "sse parser handles split reads, comments, multi-data, and EOF tails" {
    const sse = @import("providers/sse.zig");
    const Ctx = struct {
        seen: std.ArrayList([]const u8) = .empty,
        fn cb(ctx: *@This(), event: ?[]const u8, data: []const u8) !bool {
            ctx.seen.append(std.testing.allocator, try std.fmt.allocPrint(std.testing.allocator, "{s}|{s}", .{ event orelse "-", data })) catch {};
            return false;
        }
    };
    var ctx: Ctx = .{};
    defer {
        for (ctx.seen.items) |s| std.testing.allocator.free(s);
        ctx.seen.deinit(std.testing.allocator);
    }
    var reader = Io.Reader.fixed("event: a\ndata: 1\ndata: 2\n\n: comment\ndata:3\n\ndata: tail");
    try sse.forEach(std.testing.allocator, &reader, &ctx, Ctx.cb);
    try std.testing.expectEqual(@as(usize, 3), ctx.seen.items.len);
    try std.testing.expectEqualStrings("a|1\n2", ctx.seen.items[0]);
    try std.testing.expectEqualStrings("-|3", ctx.seen.items[1]);
    try std.testing.expectEqualStrings("-|tail", ctx.seen.items[2]);
}

test "responses stream assembles indexed output and reports failures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ex = providers.QuietExchange.make();
    var reader = Io.Reader.fixed("data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"b\"}}\n\ndata: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"a\"}}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[]}}\n\n");
    const res = try providers.responses.readStream(a, &reader, ex);
    try std.testing.expect(res == .ok);
    const out = JS.get(res.ok, "output").?;
    try std.testing.expectEqualStrings("a", JS.string(out.array.items[0], "type").?);
    try std.testing.expectEqualStrings("b", JS.string(out.array.items[1], "type").?);
    var reader2 = Io.Reader.fixed("data: {\"type\":\"response.created\"}\n\n");
    const res2 = try providers.responses.readStream(a, &reader2, ex);
    try std.testing.expect(res2 == .err and res2.err == .interrupted);
    var reader3 = Io.Reader.fixed("data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\"}}}\n\n");
    const res3 = try providers.responses.readStream(a, &reader3, ex);
    try std.testing.expect(res3 == .err and res3.err == .stream_failure and std.mem.eql(u8, res3.err.stream_failure.code.?, "server_error"));
}

test "anthropic stream accumulates tools and chat stream merges deltas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ex = providers.QuietExchange.make();
    var reader = Io.Reader.fixed("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"content\":[],\"usage\":{\"input_tokens\":1}}}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"bash\",\"input\":{}}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\": \"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"ls\\\"}\"}}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":7}}\n\nevent: message_stop\ndata: {\"type\":\"message_stop\"}\n\n");
    const res = try providers.anthropic.readStream(a, &reader, ex);
    try std.testing.expect(res == .ok);
    const content = JS.get(res.ok, "content").?;
    try std.testing.expectEqualStrings("ls", JS.string(JS.get(content.array.items[0], "input").?, "command").?);
    try std.testing.expectEqual(@as(i64, 7), JS.intField(JS.get(res.ok, "usage").?, "output_tokens"));

    var reader2 = Io.Reader.fixed("data: {\"id\":\"x\",\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi \"},\"finish_reason\":null}]}\n\ndata: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"there\",\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":4}}\n\ndata: [DONE]\n\n");
    const res2 = try providers.chat.readStream(a, &reader2, ex);
    try std.testing.expect(res2 == .ok);
    const out = JS.get(res2.ok, "output").?;
    try std.testing.expectEqualStrings("hi there", JS.string(out, "content").?);
    const tcs = JS.get(out, "tool_calls").?;
    try std.testing.expectEqualStrings("bash", JS.string(JS.get(tcs.array.items[0], "function").?, "name").?);
    try std.testing.expectEqualStrings("{\"command\":", JS.string(JS.get(tcs.array.items[0], "function").?, "arguments").?);
}

test "provider helpers: deployment, data url, pairing, strip images" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const accounts = try JS.parse(a, "{\"gw-\":\"team-a\"}");
    try std.testing.expectEqualStrings("gw/gpt-6-astra@team-a", try providers.deployment(a, "gw-gpt-6-astra", accounts));
    try std.testing.expectEqualStrings("gpt-6-astra", try providers.deployment(a, "gpt-6-astra", accounts));
    const du = providers.dataUrl("data:image/png;base64,AAAA").?;
    try std.testing.expectEqualStrings("image/png", du.media);
    try std.testing.expectEqualStrings("AAAA", du.data);
    var items = try JS.parse(a, "[{\"type\":\"function_call\",\"call_id\":\"a\"},{\"type\":\"function_call\",\"call_id\":\"b\"},{\"type\":\"function_call_output\",\"call_id\":\"a\",\"output\":\"x\"},{\"type\":\"message\",\"role\":\"user\"}]");
    try std.testing.expectEqual(@as(usize, 1), try providers.pairCalls(a, .responses, &items, "lost"));
    try std.testing.expectEqualStrings("function_call_output", JS.string(items.array.items[3], "type").?);
    try std.testing.expectEqualStrings("b", JS.string(items.array.items[3], "call_id").?);
    var imgs = try JS.parse(a, "[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"x\"}]}]");
    try std.testing.expectEqual(@as(usize, 1), providers.stripImages(a, .responses, &imgs));
    try std.testing.expectEqualStrings(providers.IMAGE_REMOVED, JS.string(imgs.array.items[0].object.get("content").?.array.items[0], "text").?);
}

test "failure recognizers and error detail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(failures.unpaired("No tool output found for function call call_1."));
    try std.testing.expect(failures.imageInputError("invalid_image_format"));
    try std.testing.expect(failures.contextFull("prompt is too long: 300000 tokens"));
    try std.testing.expect(failures.localAddress(a, "http://127.0.0.1:9/v1"));
    try std.testing.expect(!failures.localAddress(a, "https://api.openai.com/v1"));
    try std.testing.expectEqualStrings("bad key", try failures.errorDetail(a, "{\"error\": {\"message\": \"bad key\"}}"));
    try std.testing.expectEqualStrings("Bad Gateway", try failures.errorDetail(a, "<html><title> Bad Gateway </title></html>"));
    try std.testing.expectEqualStrings("You have exceeded your monthly quota", try failures.errorDetail(a, "{\"error\": {\"message\": \"litellm.APIError: {\\\"error\\\": {\\\"message\\\": \\\"You have exceeded your monthly quota\\\"}} model group failed\"}}"));
    const err = failures.ModelError.make(a, 401, "{\"error\": {\"message\": \"Incorrect API key\"}}");
    try std.testing.expectEqualStrings("api.openai.com did not accept the API key (HTTP 401): Incorrect API key. Check the key in $OPENAI_API_KEY, or save a new one with `freehand login`.", try failures.failureText(a, err, "https://api.openai.com/v1", "m", false, "OPENAI_API_KEY", "`freehand login`"));
}

test "trace records and rebuilds requests byte-exactly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmpPath(a, "trace");
    defer fsutil.removeTree(io, dir);
    var t = try trace.Trace.open(io, a, dir);
    const body_a = try JS.parse(a, "{\"model\":\"m\",\"input\":[{\"role\":\"user\",\"content\":\"é\"}],\"stream\":true}");
    const body_b = try JS.clone(a, body_a);
    try body_b.object.getPtr("input").?.array.append(try JS.parse(a, "{\"role\":\"assistant\",\"content\":\"ok\"}"));
    try std.testing.expectEqual(@as(i64, 1), try t.request(body_a, "input", 1, null));
    try std.testing.expectEqual(@as(i64, 2), try t.request(body_b, "input", 2, null));
    const reopened = try trace.Trace.open(io, a, dir);
    try std.testing.expectEqual(@as(i64, 2), reopened.n);
    const r = try trace.Reader.open(io, a, dir);
    try std.testing.expectEqual(@as(usize, 2), r.requests.items.len);
    const got = try r.body(2);
    try std.testing.expect(got == .ok);
    try std.testing.expectEqualStrings("ok", JS.string(JS.get(got.ok, "input").?.array.items[1], "content").?);
    try std.testing.expect(r.check(1) and r.check(2));
    try std.testing.expectEqual(@as(usize, 1), r.requests.items[0].added);
    try std.testing.expectEqual(@as(usize, 1), r.requests.items[1].added);
    try std.testing.expectEqualStrings("/h/trace/abc", try trace.traceDir(a, "/h/sessions/abc"));
    try std.testing.expectEqualStrings("/x/.run.trace", try trace.traceDir(a, "/x/run"));
}

test "session create, list, fork, and context block" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmpPath(a, "home");
    defer fsutil.removeTree(io, home);
    const work = try tmpPath(a, "work");
    defer fsutil.removeTree(io, work);
    fsutil.makePath(io, work);
    env.test_home_override = home;
    defer env.test_home_override = null;
    try fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, "AGENTS.md" }), "Be careful.\n", null);
    const created = try session.create(io, a, work, false, JS.obj(), true);
    const d = switch (created) {
        .ok => |p| p,
        .err => |m| {
            std.debug.print("create err {s}\n", .{m});
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expect(fsutil.exists(io, try std.fs.path.join(a, &.{ d, "config.json" })));
    try std.testing.expect(fsutil.exists(io, try std.fs.path.join(a, &.{ d, "prompt.md" })));
    const info = (try session.info(io, a, d)).?;
    try std.testing.expectEqualStrings(work, info.cwd().?);
    const for_cwd = try session.forCwd(io, a, work, false);
    try std.testing.expectEqual(@as(usize, 0), for_cwd.len); // no turns/messages yet
    const block_text = try session.contextBlock(io, a, work, true);
    try std.testing.expect(std.mem.indexOf(u8, block_text, "<environment>") != null);
    try std.testing.expect(std.mem.indexOf(u8, block_text, "Be careful.") != null);
    const forked = try session.fork(io, a, d);
    try std.testing.expect(forked == .ok);
    try std.testing.expect(!std.mem.eql(u8, forked.ok, d));
    env.test_home_override = null;
}

test "export timeline reconstructs user, tool, assistant, and edits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmpPath(a, "export");
    defer fsutil.removeTree(io, dir);
    fsutil.makePath(io, try std.fs.path.join(a, &.{ dir, "log", "outputs" }));
    const journal = "{\"ts\":1,\"turn\":0,\"kind\":\"user\",\"text\":\"<context>\\n<environment>\\nx\\n</environment>\\n</context>\\n\\nhello\"}\n{\"ts\":2,\"turn\":1,\"kind\":\"tool_call\",\"tool\":\"bash\",\"args\":\"{\\\"command\\\": \\\"echo hi\\\", \\\"description\\\": \\\"x\\\"}\"}\n{\"ts\":3,\"turn\":1,\"kind\":\"tool_result\",\"tool\":\"bash\",\"exit_code\":0,\"killed\":false,\"duration_s\":0.1,\"output\":\"OUT\"}\n{\"ts\":4,\"turn\":1,\"kind\":\"assistant\",\"text\":\"hi\"}\n{\"ts\":5,\"turn\":1,\"kind\":\"transcript_edit\",\"when\":\"between turns\",\"items_before\":2,\"items_after\":1}\n";
    try fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ dir, "log", "journal.jsonl" }), journal, null);
    const out_path = try std.fs.path.join(a, &.{ dir, "log", "outputs", "t001_c1.txt" });
    try fsutil.writeFile(io, a, out_path, "$ echo hi\nhi\n", null);
    _ = try fsutil.writeJson(io, a, try std.fs.path.join(a, &.{ dir, "session.json" }), try JS.parse(a, "{\"id\":\"s1\",\"cwd\":\"/w\",\"created\":\"2026-01-01T00:00:00+0000\",\"interactive\":true}"));
    const tl = export_mod.timeline(io, a, dir);
    try std.testing.expectEqual(@as(usize, 4), tl.len);
    try std.testing.expectEqualStrings("hello", tl[0].user.text);
    try std.testing.expectEqualStrings("bash", tl[1].tool.kind);
    try std.testing.expectEqualStrings("hi", tl[2].assistant);
    try std.testing.expect(tl[3] == .edit);
    const md = try export_mod.exportMarkdown(io, a, dir);
    try std.testing.expect(std.mem.indexOf(u8, md, "## You") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "````console") != null);
    const html = try export_mod.exportHtml(io, a, dir);
    try std.testing.expect(std.mem.indexOf(u8, html, "<!doctype html>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "Bash") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "hi") != null);
}

test "agent bash tool runs, times out groups, and truncates output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmpPath(a, "agenthome");
    defer fsutil.removeTree(io, home);
    const root = try tmpPath(a, "agent");
    defer fsutil.removeTree(io, root);
    env.test_home_override = home;
    defer env.test_home_override = null;
    var agent = try agent_mod.Agent.init(io, a, root);
    agent.log_to_stderr = false;
    const cfg_v = try JS.parse(a, "{\"workdir\":\"/tmp\",\"bash_timeout_s\":1,\"tool_output_max_chars\":20}");
    agent.cfg = try config.Config.fromJson(a, cfg_v);
    agent.provider = .responses;
    agent.loadPrompt();
    const args = try JS.parse(a, "{\"command\":\"echo hello\",\"description\":\"Say hi\"}");
    const res = agent.toolBashForTest(args, 1);
    try std.testing.expect(res == .ok);
    try std.testing.expect(std.mem.indexOf(u8, res.ok, "hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.ok, "[exit 0") != null);
    const files = try std.fs.path.join(a, &.{ root, "log", "outputs" });
    try std.testing.expect(fsutil.isDir(io, files));
    const journal_raw = fsutil.readFileNoLimit(io, a, try std.fs.path.join(a, &.{ root, "log", "journal.jsonl" })) orelse "";
    try std.testing.expect(std.mem.indexOf(u8, journal_raw, "\"tool_result\"") != null);
    // Legacy unsandboxed journals omit the sandbox field (reference-compatible).
    try std.testing.expect(std.mem.indexOf(u8, journal_raw, "\"sandbox\"") == null);
    // Timeout kills the process group.
    const targs = try JS.parse(a, "{\"command\":\"sleep 30\",\"description\":\"Sleep\",\"timeout_s\":1}");
    const start = core.now();
    const tres = agent.toolBashForTest(targs, 2);
    try std.testing.expect(core.now() - start < 5);
    try std.testing.expect(tres == .ok and std.mem.indexOf(u8, tres.ok, "killed after 1s timeout") != null);
    // Long output is truncated in the middle and saved whole.
    const largs = try JS.parse(a, "{\"command\":\"python3 -c 'print(\\\"x\\\"*100)'\",\"description\":\"Print\"}");
    const lres = agent.toolBashForTest(largs, 3);
    try std.testing.expect(lres == .ok and std.mem.indexOf(u8, lres.ok, "chars truncated") != null);
}

test "agent initializes bash tool schema with the current user" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmpPath(a, "userhome");
    defer fsutil.removeTree(io, home);
    const sessions = try std.fs.path.join(a, &.{ home, "sessions" });
    const root = try std.fs.path.join(a, &.{ sessions, "20261218-000000-user" });
    fsutil.makePath(io, root);
    const agent = try agent_mod.Agent.init(io, a, root);
    try std.testing.expect(agent.user.len > 0);
    const specs = try transcript.toolSpecs(a, agent.user);
    const desc = JS.string(specs.array.items[0], "description") orelse "";
    const expected = try std.fmt.allocPrint(a, "as {s} in the workdir from config.json", .{agent.user});
    try std.testing.expect(std.mem.indexOf(u8, desc, expected) != null);
    try std.testing.expect(std.mem.indexOf(u8, desc, "as  in") == null);
}

test "http simple request and fake streaming turn" {
    // The fake-server integration lives in tests/integration.zig; here we only check helper parsing.
    try std.testing.expectEqualStrings("127.0.0.1", @import("providers/http.zig").hostOf("http://127.0.0.1:4000/v1"));
    try std.testing.expectEqualStrings("API.openai.com", @import("providers/http.zig").hostOf("https://API.openai.com/v1"));
    try std.testing.expectEqualStrings("::1", @import("providers/http.zig").hostOf("http://[::1]:80/x"));
    try std.testing.expectEqual(@as(?f64, 2.5), @import("providers/http.zig").parseRetryAfter("2.5"));
    try std.testing.expectEqual(@as(?f64, 0.0), @import("providers/http.zig").parseRetryAfter("-3"));
}

test "connections identity and labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const openai = try JS.parse(a, "{\"provider\":\"openai-responses\",\"api_base\":\"https://api.openai.com/v1\",\"api_key_env\":\"OPENAI_API_KEY\"}");
    try std.testing.expect(connections.sameIdentity(a, openai, openai));
    try std.testing.expectEqualStrings("OpenAI", switch (try connections.label(a, openai)) {
        .ok => |l| l,
        .err => "?",
    });
}

test "mcp context note lists usable servers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmpPath(a, "mcphome");
    defer fsutil.removeTree(io, home);
    env.test_home_override = home;
    defer env.test_home_override = null;
    fsutil.makePath(io, home);
    const cfg_s = "{\"mcp_servers\": {\"files\": {\"command\": \"x\"}, \"docs\": {\"url\": \"http://y\"}, \"broken\": {}}}";
    try fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), cfg_s, null);
    const text = mcp.contextNote(io, a, "/tmp").?;
    try std.testing.expect(std.mem.indexOf(u8, text, "\n- files\n- docs\n</mcp_servers>") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "broken") == null);
    env.test_home_override = null;
}

test "snapshots checkpoint, diff, changes, and undo with real git" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmpPath(a, "snaphome");
    defer fsutil.removeTree(io, home);
    const work = try tmpPath(a, "snapwork");
    defer fsutil.removeTree(io, work);
    const sdir = try tmpPath(a, "snapsession");
    defer fsutil.removeTree(io, sdir);
    fsutil.makePath(io, work);
    fsutil.makePath(io, sdir);
    env.test_home_override = home;
    defer env.test_home_override = null;
    try fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, "a.txt" }), "one\n", null);
    var snaps = snapshots.Snapshots.create(io, a, sdir, work);
    try std.testing.expect(snaps.disabled == null);
    const commit_id = snaps.checkpoint("turn 1") orelse {
        std.debug.print("checkpoint failed: {s}\n", .{snaps.disabled orelse "?"});
        return error.TestUnexpectedResult;
    };
    try fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, "a.txt" }), "two\n", null);
    try fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ work, "b.txt" }), "new\n", null);
    const diff_res = snaps.diff(commit_id, null, 100000, "");
    try std.testing.expect(diff_res == .ok);
    try std.testing.expectEqual(@as(usize, 2), diff_res.ok.files.array.items.len);
    try std.testing.expect(std.mem.indexOf(u8, diff_res.ok.patch, "+two") != null);
    try std.testing.expect(std.mem.indexOf(u8, diff_res.ok.patch, "+new") != null);
    const cs = snaps.changesSince(commit_id);
    try std.testing.expect(cs == .ok and cs.ok.len == 2);
    const und = snaps.undo(false);
    try std.testing.expect(und == .ok and und.ok != null);
    try std.testing.expectEqual(@as(usize, 2), und.ok.?.changes.len);
    const restored = fsutil.readFile(io, a, try std.fs.path.join(a, &.{ work, "a.txt" }), 100).?;
    try std.testing.expectEqualStrings("one\n", restored);
    try std.testing.expect(!fsutil.exists(io, try std.fs.path.join(a, &.{ work, "b.txt" })));
    try std.testing.expectEqual(@as(usize, 0), snaps.readEntries().array.items.len);
    env.test_home_override = null;
}
