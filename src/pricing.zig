//! USD per token: built-in standard rates, long-context rates, models.json cache, and session overrides.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const JS = @import("json.zig");
const J = JS.J;
const config = @import("config.zig");
const home = @import("fsutil.zig");
const env = @import("env.zig");

const LONG_CONTEXT_ABOVE: f64 = 272_000.0;

const Rates = struct { input: f64, cached: f64, write: f64, output: f64 };
const Long = struct { rates: Rates, above: ?f64 };
const Entry = struct { name: []const u8, rates: Rates, long: ?Long };

const T: [62]Entry = .{
    .{ .name = "gpt-6.2-astra", .rates = .{ .input = 8.0, .cached = 0.40, .write = 10.0, .output = 40.0 }, .long = .{ .rates = .{ .input = 16.0, .cached = 0.80, .write = 20.0, .output = 60.0 }, .above = null } },
    .{ .name = "gpt-6.2-sol", .rates = .{ .input = 2.0, .cached = 0.10, .write = 2.50, .output = 10.0 }, .long = .{ .rates = .{ .input = 4.0, .cached = 0.20, .write = 5.0, .output = 15.0 }, .above = null } },
    .{ .name = "gpt-6.1-sol", .rates = .{ .input = 2.0, .cached = 0.10, .write = 2.50, .output = 10.0 }, .long = .{ .rates = .{ .input = 4.0, .cached = 0.20, .write = 5.0, .output = 15.0 }, .above = null } },
    .{ .name = "gpt-6.1-terra", .rates = .{ .input = 1.0, .cached = 0.05, .write = 1.25, .output = 5.0 }, .long = .{ .rates = .{ .input = 2.0, .cached = 0.10, .write = 2.50, .output = 7.50 }, .above = null } },
    .{ .name = "gpt-6-astra", .rates = .{ .input = 10.0, .cached = 1.0, .write = 12.50, .output = 50.0 }, .long = .{ .rates = .{ .input = 20.0, .cached = 2.0, .write = 25.0, .output = 75.0 }, .above = null } },
    .{ .name = "gpt-6-sol", .rates = .{ .input = 2.0, .cached = 0.20, .write = 2.50, .output = 10.0 }, .long = .{ .rates = .{ .input = 4.0, .cached = 0.40, .write = 5.0, .output = 15.0 }, .above = null } },
    .{ .name = "gpt-6-luna", .rates = .{ .input = 0.10, .cached = 0.01, .write = 0.125, .output = 0.50 }, .long = .{ .rates = .{ .input = 0.20, .cached = 0.02, .write = 0.25, .output = 0.75 }, .above = null } },
    .{ .name = "gpt-5.6-sol", .rates = .{ .input = 4.0, .cached = 0.40, .write = 5.0, .output = 20.0 }, .long = .{ .rates = .{ .input = 8.0, .cached = 0.80, .write = 10.0, .output = 30.0 }, .above = null } },
    .{ .name = "gpt-5.6-terra", .rates = .{ .input = 2.0, .cached = 0.20, .write = 2.50, .output = 12.0 }, .long = .{ .rates = .{ .input = 4.0, .cached = 0.40, .write = 5.0, .output = 18.0 }, .above = null } },
    .{ .name = "gpt-5.6-luna", .rates = .{ .input = 0.20, .cached = 0.02, .write = 0.25, .output = 1.20 }, .long = .{ .rates = .{ .input = 0.40, .cached = 0.04, .write = 0.50, .output = 1.80 }, .above = null } },
    .{ .name = "claude-fable-5-2", .rates = .{ .input = 8.0, .cached = 0.20, .write = 10.0, .output = 40.0 }, .long = null },
    .{ .name = "claude-fable-5-1", .rates = .{ .input = 10.0, .cached = 0.25, .write = 12.50, .output = 50.0 }, .long = null },
    .{ .name = "claude-fable-5", .rates = .{ .input = 10.0, .cached = 1.0, .write = 12.50, .output = 50.0 }, .long = null },
    .{ .name = "claude-opus-5-5", .rates = .{ .input = 4.0, .cached = 0.20, .write = 5.0, .output = 20.0 }, .long = null },
    .{ .name = "claude-opus-5", .rates = .{ .input = 5.0, .cached = 0.50, .write = 6.25, .output = 25.0 }, .long = null },
    .{ .name = "claude-opus-4-8", .rates = .{ .input = 5.0, .cached = 0.50, .write = 6.25, .output = 25.0 }, .long = null },
    .{ .name = "claude-opus-4-7", .rates = .{ .input = 5.0, .cached = 0.50, .write = 6.25, .output = 25.0 }, .long = null },
    .{ .name = "claude-opus-4-6", .rates = .{ .input = 5.0, .cached = 0.50, .write = 6.25, .output = 25.0 }, .long = null },
    .{ .name = "claude-sonnet-4-6", .rates = .{ .input = 3.0, .cached = 0.30, .write = 3.75, .output = 15.0 }, .long = null },
    .{ .name = "claude-sonnet-5-5", .rates = .{ .input = 2.0, .cached = 0.20, .write = 2.50, .output = 10.0 }, .long = null },
    .{ .name = "claude-sonnet-5", .rates = .{ .input = 2.0, .cached = 0.20, .write = 2.50, .output = 10.0 }, .long = null },
    .{ .name = "claude-haiku-5-5", .rates = .{ .input = 0.10, .cached = 0.01, .write = 0.125, .output = 0.50 }, .long = .{ .rates = .{ .input = 0.50, .cached = 0.05, .write = 0.625, .output = 2.50 }, .above = 100_000.0 } },
    .{ .name = "claude-haiku-4-5", .rates = .{ .input = 1.0, .cached = 0.10, .write = 1.25, .output = 5.0 }, .long = null },
    .{ .name = "claude-sonnet-4-5", .rates = .{ .input = 3.0, .cached = 0.30, .write = 3.75, .output = 15.0 }, .long = null },
    .{ .name = "claude-opus-4-5", .rates = .{ .input = 5.0, .cached = 0.50, .write = 6.25, .output = 25.0 }, .long = null },
    .{ .name = "gemini-4-neon", .rates = .{ .input = 3.00, .cached = 0.15, .write = 3.00, .output = 15.00 }, .long = null },
    .{ .name = "gemini-4-hydrogen", .rates = .{ .input = 1.50, .cached = 0.075, .write = 1.50, .output = 7.50 }, .long = null },
    .{ .name = "gemini-4-carbon", .rates = .{ .input = 2.00, .cached = 0.10, .write = 2.00, .output = 10.00 }, .long = null },
    .{ .name = "gemini-4-argon", .rates = .{ .input = 2.00, .cached = 0.10, .write = 2.00, .output = 10.00 }, .long = null },
    .{ .name = "gemini-2.5-pro", .rates = .{ .input = 1.25, .cached = 0.125, .write = 1.25, .output = 10.0 }, .long = .{ .rates = .{ .input = 2.50, .cached = 0.25, .write = 2.50, .output = 15.0 }, .above = 200_000.0 } },
    .{ .name = "gemini-2.5-flash", .rates = .{ .input = 0.30, .cached = 0.03, .write = 0.30, .output = 2.50 }, .long = null },
    .{ .name = "gemini-2.5-flash-lite", .rates = .{ .input = 0.10, .cached = 0.01, .write = 0.10, .output = 0.40 }, .long = null },
    .{ .name = "deepseek-v4-pro", .rates = .{ .input = 0.66, .cached = 0.022, .write = 0.66, .output = 1.98 }, .long = null },
    .{ .name = "deepseek-v4.1-flash", .rates = .{ .input = 0.15, .cached = 0.003, .write = 0.15, .output = 0.60 }, .long = null },
    .{ .name = "deepseek-v4-flash", .rates = .{ .input = 0.15, .cached = 0.003, .write = 0.15, .output = 0.60 }, .long = null },
    .{ .name = "deepseek-chat", .rates = .{ .input = 0.28, .cached = 0.028, .write = 0.28, .output = 0.42 }, .long = null },
    .{ .name = "deepseek-reasoner", .rates = .{ .input = 0.28, .cached = 0.028, .write = 0.28, .output = 0.42 }, .long = null },
    .{ .name = "kimi-k3.1-pro", .rates = .{ .input = 2.00, .cached = 0.20, .write = 2.00, .output = 10.00 }, .long = null },
    .{ .name = "kimi-k3", .rates = .{ .input = 2.00, .cached = 0.20, .write = 3.00, .output = 10.00 }, .long = null },
    .{ .name = "kimi-k2.7-code", .rates = .{ .input = 0.60, .cached = 0.10, .write = 0.60, .output = 3.50 }, .long = null },
    .{ .name = "kimi-k2.6", .rates = .{ .input = 0.60, .cached = 0.10, .write = 0.60, .output = 3.00 }, .long = null },
    .{ .name = "qwen3.8-max", .rates = .{ .input = 2.00, .cached = 0.25, .write = 2.50, .output = 6.00 }, .long = null },
    .{ .name = "qwen3.8-flash", .rates = .{ .input = 0.15, .cached = 0.016, .write = 0.20, .output = 0.47 }, .long = null },
    .{ .name = "glm-5.3", .rates = .{ .input = 1.40, .cached = 0.26, .write = 1.40, .output = 4.40 }, .long = null },
    .{ .name = "glm-5", .rates = .{ .input = 1.00, .cached = 0.20, .write = 1.00, .output = 3.20 }, .long = null },
    .{ .name = "glm-4.7", .rates = .{ .input = 0.60, .cached = 0.11, .write = 0.60, .output = 2.20 }, .long = null },
    .{ .name = "minimax-m3", .rates = .{ .input = 0.30, .cached = 0.06, .write = 0.30, .output = 1.20 }, .long = .{ .rates = .{ .input = 0.60, .cached = 0.12, .write = 0.60, .output = 2.40 }, .above = 512_000.0 } },
    .{ .name = "minimax-m3.1-flash", .rates = .{ .input = 0.15, .cached = 0.015, .write = 0.15, .output = 0.60 }, .long = null },
    .{ .name = "mistral-large-4", .rates = .{ .input = 0.70, .cached = 0.07, .write = 0.70, .output = 2.10 }, .long = null },
    .{ .name = "gpt-oss-120b", .rates = .{ .input = 0.15, .cached = 0.075, .write = 0.15, .output = 0.60 }, .long = null },
    .{ .name = "grok-4.7", .rates = .{ .input = 2.00, .cached = 0.50, .write = 2.00, .output = 6.00 }, .long = .{ .rates = .{ .input = 4.00, .cached = 1.00, .write = 4.00, .output = 12.00 }, .above = 200_000.0 } },
    .{ .name = "grok-4", .rates = .{ .input = 3.00, .cached = 0.75, .write = 3.00, .output = 15.00 }, .long = null },
    // The table has 52 entries; pad handled below by slicing FINITE length.
    .{ .name = "", .rates = .{ .input = 0, .cached = 0, .write = 0, .output = 0 }, .long = null },
    .{ .name = "", .rates = .{ .input = 0, .cached = 0, .write = 0, .output = 0 }, .long = null },
    .{ .name = "", .rates = .{ .input = 0, .cached = 0, .write = 0, .output = 0 }, .long = null },
    .{ .name = "", .rates = .{ .input = 0, .cached = 0, .write = 0, .output = 0 }, .long = null },
    .{ .name = "", .rates = .{ .input = 0, .cached = 0, .write = 0, .output = 0 }, .long = null },
    .{ .name = "", .rates = .{ .input = 0, .cached = 0, .write = 0, .output = 0 }, .long = null },
    .{ .name = "", .rates = .{ .input = 0, .cached = 0, .write = 0, .output = 0 }, .long = null },
    .{ .name = "", .rates = .{ .input = 0, .cached = 0, .write = 0, .output = 0 }, .long = null },
    .{ .name = "", .rates = .{ .input = 0, .cached = 0, .write = 0, .output = 0 }, .long = null },
    .{ .name = "", .rates = .{ .input = 0, .cached = 0, .write = 0, .output = 0 }, .long = null },
};
const PRICING = T[0..52];

fn find(name: []const u8) ?Entry {
    for (PRICING) |e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}

fn ratesJson(a: Allocator, r: Rates) !J {
    var o = JS.obj();
    try JS.putFloat(a, &o, "input", r.input / 1e6);
    try JS.putFloat(a, &o, "cached_input", r.cached / 1e6);
    try JS.putFloat(a, &o, "cache_write", r.write / 1e6);
    try JS.putFloat(a, &o, "output", r.output / 1e6);
    return o;
}

pub fn builtin(a: Allocator, model: []const u8) !?J {
    const e = find(model) orelse return null;
    var entry = try ratesJson(a, e.rates);
    if (e.long) |l| {
        try entry.object.put(a, "long", try ratesJson(a, l.rates));
        if (l.above) |above| try JS.putInt(a, &entry, "long_above", @intFromFloat(above));
    }
    return entry;
}

pub fn baseModel(a: Allocator, model: []const u8) ![]u8 {
    const name = if (std.mem.indexOfScalar(u8, model, '@')) |i| model[0..i] else model;
    const after_slash = if (std.mem.lastIndexOfScalar(u8, name, '/')) |i| name[i + 1 ..] else name;
    const slug = if (std.mem.indexOfScalar(u8, after_slash, ':')) |i| after_slash[0..i] else after_slash;
    const low = try std.ascii.allocLowerString(a, slug);
    if (find(low) != null) return low;
    const families = [_][]const u8{ "claude-", "gemini-", "deepseek-", "kimi-", "qwen", "glm-", "minimax-", "grok-" };
    for (families) |fam| {
        if (std.mem.indexOf(u8, low, fam)) |i| return a.dupe(u8, low[i..]);
    }
    var best: ?[]const u8 = null;
    for (PRICING) |e| {
        if (e.name.len == 0) continue;
        if (low.len > e.name.len + 1 and std.mem.endsWith(u8, low, e.name)) {
            const idx = low.len - e.name.len;
            if (low[idx - 1] == '-') {
                if (best == null or e.name.len > best.?.len) best = e.name;
            }
        }
    }
    if (best) |b| return a.dupe(u8, b);
    return a.dupe(u8, slug);
}

pub fn cachedPricing(io: Io, a: Allocator, model: []const u8) !?J {
    const h = try env.freehandHome(a);
    const path = try std.fs.path.join(a, &.{ h, "models.json" });
    const data = home.readJson(io, a, path) orelse return null;
    const models = JS.get(data, "models") orelse return null;
    if (models != .object) return null;
    const bm = try baseModel(a, model);
    const low = try std.ascii.allocLowerString(a, bm);
    const keys = [_][]const u8{ model, bm, low };
    for (keys) |key| {
        if (models.object.get(key)) |entry| {
            if (JS.get(entry, "pricing")) |p| {
                if (p == .object) return p;
            }
        }
    }
    return null;
}

pub fn ratesFor(io: Io, a: Allocator, cfg: *const config.Config) !?J {
    const configured = cfg.get("pricing_per_token");
    if (JS.truthy(configured)) return configured;
    const model = cfg.model();
    const bm = try baseModel(a, model);
    if (try builtin(a, bm)) |b| return b;
    return cachedPricing(io, a, model);
}

fn rateOf(jo: ?J, key: []const u8, a: Allocator) f64 {
    _ = a;
    const v = jo orelse return 0.0;
    const x = JS.get(v, key) orelse return 0.0;
    return JS.number(x) orelse 0.0;
}

pub fn cost(pricing: J, input: i64, cached: i64, written: i64, output: i64) f64 {
    const above_raw = JS.get(pricing, "long_above");
    var above: f64 = LONG_CONTEXT_ABOVE;
    if (above_raw) |x| {
        if (JS.number(x)) |n| {
            if (n != 0) above = n;
        }
    }
    const has_long = JS.truthy(JS.get(pricing, "long") orelse .null);
    const rate: J = if (has_long and @as(f64, @floatFromInt(input)) > @trunc(above)) JS.get(pricing, "long").? else pricing;
    const r = struct {
        fn f(v: J, key: []const u8) f64 {
            return JS.numberField(v, key) orelse 0.0;
        }
    }.f;
    const write_rate = JS.numberField(rate, "cache_write") orelse r(rate, "input");
    const plain: f64 = @floatFromInt(@max(input - cached - written, 0));
    return plain * r(rate, "input") + @as(f64, @floatFromInt(cached)) * r(rate, "cached_input") + @as(f64, @floatFromInt(written)) * write_rate + @as(f64, @floatFromInt(output)) * r(rate, "output");
}

pub fn estimate(io: Io, a: Allocator, model: []const u8, input: i64, cached: i64, written: i64, output: i64) !?f64 {
    var p = (try builtin(a, model)) orelse blk: {
        const bm = try baseModel(a, model);
        if (try builtin(a, bm)) |x| break :blk x;
        break :blk try cachedPricing(io, a, model);
    };
    if (p) |*pv| {
        if (pv.* == .object) _ = pv.object.orderedRemove("long");
        return cost(pv.*, input, cached, written, output);
    }
    return null;
}
