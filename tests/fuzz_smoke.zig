//! Deterministic fuzz-smoke and parser property suite. Every case is derived from fixed seeds so
//! failures reproduce exactly; inputs are bounded and allocator-backed arenas reset per case.
const std = @import("std");
const Io = std.Io;
const tk = @import("tokencode");
const JS = tk.json;
const J = JS.J;

const MAX_CASE: usize = 512;

const Gen = struct {
    prng: std.Random.DefaultPrng,
    rnd: std.Random,

    fn init(seed: u64) Gen {
        var g = Gen{ .prng = std.Random.DefaultPrng.init(seed), .rnd = undefined };
        g.rnd = g.prng.random();
        return g;
    }

    fn make(self: *Gen, a: std.mem.Allocator, seeds: []const []const u8, max_len: usize) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        if (self.rnd.boolean()) {
            const n = self.rnd.uintLessThan(usize, max_len + 1);
            try out.resize(a, n);
            self.rnd.bytes(out.items);
            return out.toOwnedSlice(a);
        }
        const seed = seeds[self.rnd.uintLessThan(usize, seeds.len)];
        try out.appendSlice(a, seed[0..@min(seed.len, max_len)]);
        const ops = 1 + self.rnd.uintLessThan(usize, 7);
        for (0..ops) |_| {
            switch (self.rnd.uintLessThan(u8, 6)) {
                0 => if (out.items.len != 0) {
                    out.items[self.rnd.uintLessThan(usize, out.items.len)] = self.rnd.int(u8);
                },
                1 => if (out.items.len != 0) out.shrinkRetainingCapacity(self.rnd.uintLessThan(usize, out.items.len)),
                2 => if (out.items.len < max_len) {
                    const b = self.rnd.int(u8);
                    out.insert(a, self.rnd.uintLessThan(usize, out.items.len + 1), b) catch {};
                },
                3 => if (out.items.len < max_len) {
                    const src = seeds[self.rnd.uintLessThan(usize, seeds.len)];
                    if (src.len != 0) {
                        const n = @min(src.len, max_len - out.items.len);
                        try out.appendSlice(a, src[0..n]);
                    }
                },
                4 => if (out.items.len != 0 and out.items.len < max_len) {
                    const s = self.rnd.uintLessThan(usize, out.items.len);
                    const n = @min(self.rnd.uintLessThan(usize, out.items.len - s + 1), max_len - out.items.len);
                    const copy = try a.dupe(u8, out.items[s .. s + n]);
                    defer a.free(copy);
                    try out.appendSlice(a, copy);
                },
                else => if (out.items.len != 0) {
                    const bit: u3 = @intCast(self.rnd.uintLessThan(u4, 8));
                    out.items[self.rnd.uintLessThan(usize, out.items.len)] ^= @as(u8, 1) << bit;
                },
            }
            if (out.items.len > max_len) out.shrinkRetainingCapacity(max_len);
        }
        return out.toOwnedSlice(a);
    }
};

const json_seeds = [_][]const u8{
    "{}",
    "[]",
    "{\"a\":1,\"b\":[true,null,\"é\\n\"],\"c\":0.5}",
    "{\"items\":[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"hello\"}]}]}",
    "{\"version\":1,\"name\":\"wf\",\"steps\":[{\"id\":\"a\",\"type\":\"agent\",\"task\":\"x\"}]}",
    "{\"content\":[{\"type\":\"text\",\"text\":\"ok\"},{\"type\":\"image\",\"data\":\"iVBORw0KGgo=\",\"mimeType\":\"image/png\"}]}",
    "{\"message\":{\"role\":\"user\",\"parts\":[{\"type\":\"text\",\"text\":\"hello\"}]}}",
};

test "fuzz smoke json parser and formatter properties" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var gen = Gen.init(0x4a534f4e5f1102);
    for (0..256) |_| {
        _ = backing.reset(.retain_capacity);
        const a = backing.allocator();
        const input = try gen.make(a, &json_seeds, MAX_CASE);
        if (JS.parseMaybe(a, input)) |value| {
            _ = JS.truthy(value);
            _ = try JS.clone(a, value);
            for ([_]JS.Style{ .default, .compact, .indented, .unicode, .indented_ascii }) |style| {
                const text = try JS.dumps(a, value, style);
                _ = JS.parseMaybe(a, text);
            }
            _ = try JS.pyStr(a, value);
        }
    }
}

test "fuzz smoke sse parser and provider stream readers" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var gen = Gen.init(0x5353455f5f1102);
    const seeds = [_][]const u8{
        "event: a\ndata: 1\ndata: 2\n\n: comment\ndata:3\n\n",
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[]}}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[]}}\n\n",
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}\n\n",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n",
        "data: tail",
    };
    const Ctx = struct {
        seen: usize = 0,
        total: usize = 0,
        fn cb(ctx: *@This(), _: ?[]const u8, data: []const u8) !bool {
            ctx.seen +%= 1;
            ctx.total +|= data.len;
            if (data.len > tk.providers.sse.MaxFrame) return error.TestUnexpectedResult;
            return ctx.seen > 100_000;
        }
    };
    for (0..192) |_| {
        _ = backing.reset(.retain_capacity);
        const a = backing.allocator();
        const input = try gen.make(a, &seeds, MAX_CASE);
        var ctx = Ctx{};
        var reader = Io.Reader.fixed(input);
        tk.providers.sse.forEach(a, &reader, &ctx, Ctx.cb) catch {};
        const ex = tk.providers.QuietExchange.make();
        inline for (.{ tk.providers.responses, tk.providers.anthropic, tk.providers.chat }) |mod| {
            var r = Io.Reader.fixed(input);
            _ = mod.readStream(a, &r, ex) catch {};
        }
    }
}

test "fuzz smoke mcp schema, expansion, and result codecs" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var gen = Gen.init(0x4d43505f5f1102);
    const seeds = [_][]const u8{
        "{\"name\":\"read_file\",\"description\":\"Read a file\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}}",
        "{\"content\":[{\"type\":\"text\",\"text\":\"hello\"},{\"type\":\"image\",\"data\":\"iVBORw0KGgo=\",\"mimeType\":\"image/png\"},{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///x\",\"text\":\"abc\"}},{\"type\":\"resource_link\",\"uri\":\"https://example.test/x\"}],\"structuredContent\":{\"ok\":true}}",
        "{\"type\":\"object\",\"properties\":{\"a\":{\"$ref\":\"#/defs/x\"}},\"additionalProperties\":false}",
    };
    const media = "/tmp/tokencode-fuzz-mcp-media";
    tk.fsutil.removeTree(std.testing.io, media);
    defer tk.fsutil.removeTree(std.testing.io, media);
    for (0..160) |_| {
        _ = backing.reset(.retain_capacity);
        const a = backing.allocator();
        const input = try gen.make(a, &seeds, MAX_CASE);
        if (JS.parseMaybe(a, input)) |value| {
            _ = tk.tools.projectMcpTool(a, "srv", value);
            const text = tk.mcp.resultText(std.testing.io, a, value, media);
            if (text.len > tk.mcp.MAX_RESULT_CHARS) return error.TestUnexpectedResult;
            _ = tk.mcp.serverRevision(a, "s", value) catch {};
        }
        _ = tk.mcp.expand(a, JS.str(input)) catch {};
        _ = tk.mcp.expand(a, .null) catch {};
    }
}

test "fuzz smoke a2a message, tenant, and artifact parsers" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var gen = Gen.init(0xa2a0_1102);
    const seeds = [_][]const u8{
        "{\"message\":{\"role\":\"user\",\"messageId\":\"m1\",\"contextId\":\"c1\",\"parts\":[{\"type\":\"text\",\"text\":\"hello\"}]}}",
        "{\"message\":{\"role\":\"user\",\"parts\":[{\"type\":\"file\",\"file\":{\"name\":\"a.txt\",\"mimeType\":\"text/plain\",\"bytes\":\"aGVsbG8=\"}}]}}",
        "{\"tenants\":{\"t1\":{\"token\":\"secret\",\"max_tasks\":2,\"max_file_bytes\":64,\"rate_limit\":3},\"t2\":\"token2\"}}",
        "{\"message\":{\"role\":\"assistant\",\"parts\":[]}}",
    };
    for (0..160) |_| {
        _ = backing.reset(.retain_capacity);
        const a = backing.allocator();
        const input = try gen.make(a, &seeds, MAX_CASE);
        if (JS.parseMaybe(a, input)) |value| {
            switch (tk.a2a.extractMessage(a, value)) {
                .ok => |m| if (m.text.len > tk.a2a.MAX_TEXT) return error.TestUnexpectedResult,
                .err => {},
            }
            _ = tk.a2a.TenantRegistry.load(a, value, "local-token", input);
            _ = tk.a2a.extractMessage(a, JS.get(value, "message") orelse value);
        }
        _ = tk.a2a.mimeAllowed(input, tk.a2a.DEFAULT_MIME_TYPES);
        _ = tk.a2a.mimeForName(input);
        _ = tk.a2a.agentCard(a, input) catch {};
    }
}

test "fuzz smoke webhook signature and replay parsers" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var gen = Gen.init(0x57454248_4f4f4b);
    const seeds = [_][]const u8{
        "{\"event\":\"ping\",\"delivery\":\"d1\"}",
        "1700000000",
        "sha256=0123456789abcdef",
        "",
    };
    var store = tk.adapters.Store.init(std.testing.io, std.testing.allocator);
    defer store.seen.deinit(std.testing.allocator);
    for (0..256) |_| {
        _ = backing.reset(.retain_capacity);
        const a = backing.allocator();
        const secret = try gen.make(a, &seeds, 96);
        const ts = try gen.make(a, &seeds, 32);
        const body = try gen.make(a, &seeds, MAX_CASE);
        const sig = try gen.make(a, &seeds, 96);
        const ev = try gen.make(a, &seeds, 64);
        var buf: [64]u8 = undefined;
        const made = tk.adapters.sign(secret, ts, body, &buf);
        _ = tk.adapters.verifySignature(secret, ts, body, made);
        _ = tk.adapters.verifySignature(secret, ts, body, sig);
        _ = tk.adapters.timestampFresh(ts, 1_700_000_000, tk.adapters.MAX_SKEW_S);
        _ = store.verifyAndAccept(secret, ts, sig, ev, body, 1_700_000_000);
        if (store.seen.count() > store.max_events) return error.TestUnexpectedResult;
    }
}

test "fuzz smoke compaction and archive codecs" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var gen = Gen.init(0x434f4d50_415243);
    const seeds = [_][]const u8{
        "{\"items\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"hello\"}]},{\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"world\"}]},{\"role\":\"user\",\"content\":\"again\"}]}",
        "[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]},{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"bash\",\"arguments\":\"{}\"},{\"type\":\"function_call_output\",\"call_id\":\"c1\",\"output\":\"done\"}]",
        "{\"enabled\":true,\"threshold_tokens\":1000,\"reserve_tokens\":0,\"keep_recent_tokens\":10}",
        "{\"items\":[],\"reason\":\"threshold\",\"estimated_tokens_after\":null}",
    };
    for (0..160) |_| {
        _ = backing.reset(.retain_capacity);
        const a = backing.allocator();
        const input = try gen.make(a, &seeds, MAX_CASE);
        if (JS.parseMaybe(a, input)) |value| {
            _ = tk.compaction.validate(value);
            _ = tk.compaction.estimate(value);
            if (value == .array) {
                const items: []const J = value.array.items;
                _ = tk.compaction.prepare(a, items, 32) catch {};
                for ([_]tk.providers.Kind{ .responses, .anthropic, .chat }) |kind| {
                    _ = tk.compaction.prompt(a, items, kind, "", false) catch {};
                }
            } else if (JS.get(value, "items")) |iv| if (iv == .array) {
                const items: []const J = iv.array.items;
                _ = tk.compaction.prepare(a, items, 32) catch {};
                _ = tk.compaction.usageCheckpoint(a, items, input) catch {};
            };
        }
    }
    // Export journal/lossy-text helpers are part of the legacy archive reader.
    const raw = "a\nb\r\nc\r\x0bd\x0ce\x1cf\x1dg\x1eh\xc2\x85i\xe2\x80\xa8j\xe2\x80\xa9k\xff\xfem";
    const lines = try tk.export_mod.splitlines(backing.allocator(), raw);
    if (lines.len < 10) return error.TestUnexpectedResult;
    const lossy = try tk.export_mod.lossyDup(backing.allocator(), raw);
    if (!std.unicode.utf8ValidateSlice(lossy)) return error.TestUnexpectedResult;
}
