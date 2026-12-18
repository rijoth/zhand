//! $FREEHAND_HOME/models.json: model metadata cached from the provider's /models API and an external catalog.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const env = @import("env.zig");
const fsutil = @import("fsutil.zig");
const settings = @import("settings.zig");
const providers = @import("providers.zig");
const http = @import("providers/http.zig");
const auth = @import("auth.zig");
const core = @import("core.zig");

pub const DEFAULT_CATALOG_URL = "https://models.dev/api.json";
const ANTHROPIC_VERSION = "2026-10-21";

fn modelsPath(a: Allocator) ![]u8 {
    const home = try env.freehandHome(a);
    return std.fs.path.join(a, &.{ home, "models.json" });
}

const Fetch = union(enum) { ok: J, err: []const u8 };

fn fetchJson(io: Io, a: Allocator, url: []const u8, headers: []const std.http.Header) !Fetch {
    const se = http.requestSimple(io, a, .GET, url, headers, null) catch |e| return .{ .err = std.fmt.allocPrint(a, "{s}", .{@errorName(e)}) catch "request failed" };
    switch (se) {
        .cancelled => return .{ .err = try a.dupe(u8, "cancelled") },
        .failed => |m| return .{ .err = m },
        .response => |sr| {
            if (sr.status >= 400) return .{ .err = try std.fmt.allocPrint(a, "HTTP Error {d}", .{sr.status}) };
            const parsed = JS.parse(a, sr.body) catch return .{ .err = try a.dupe(u8, "Expecting value: line 1 column 1 (char 0)") };
            return .{ .ok = parsed };
        },
    }
}

fn anthropicModels(io: Io, a: Allocator, key: []const u8, base: []const u8) !union(enum) { ok: []J, err: []const u8 } {
    var models: std.ArrayList(J) = .empty;
    defer models.deinit(a);
    var after: ?[]const u8 = null;
    while (true) {
        const url = if (after) |id|
            try std.fmt.allocPrint(a, "{s}/v1/models?after_id={s}", .{ std.mem.trimEnd(u8, base, "/"), id })
        else
            try std.fmt.allocPrint(a, "{s}/v1/models", .{std.mem.trimEnd(u8, base, "/")});
        const headers = [_]std.http.Header{
            .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{key}) },
            .{ .name = "anthropic-version", .value = ANTHROPIC_VERSION },
        };
        const fetched = switch (try fetchJson(io, a, url, &headers)) {
            .ok => |pg| pg,
            .err => |m| return .{ .err = m },
        };
        if (JS.get(fetched, "data")) |data| if (data == .array) {
            for (data.array.items) |m| {
                var o = JS.obj();
                try JS.put(a, &o, "slug", JS.get(m, "id") orelse .null);
                try JS.put(a, &o, "display_name", JS.get(m, "display_name") orelse .null);
                try JS.put(a, &o, "context_window", JS.get(m, "max_input_tokens") orelse .null);
                try JS.putStr(a, &o, "visibility", "list");
                try models.append(a, o);
            }
        };
        if (JS.get(fetched, "has_more") != null and JS.get(fetched, "has_more").? == .bool and JS.get(fetched, "has_more").?.bool) {
            if (JS.string(fetched, "last_id")) |last| {
                after = last;
                continue;
            }
        }
        break;
    }
    return .{ .ok = try models.toOwnedSlice(a) };
}

fn knownModels(a: Allocator, cache: J) J {
    const m = JS.get(cache, "models") orelse return JS.obj();
    return if (m == .object) JS.clone(a, m) catch JS.obj() else JS.obj();
}

fn mergeEntry(a: Allocator, prev: ?J, update: J) !J {
    var merged = if (prev) |p| (if (p == .object) try JS.clone(a, p) else JS.obj()) else JS.obj();
    if (update == .object) {
        var it = update.object.iterator();
        while (it.next()) |e| try merged.object.put(a, e.key_ptr.*, e.value_ptr.*);
    }
    return merged;
}

fn writeCache(io: Io, a: Allocator, data: J) !void {
    try fsutil.atomicWriteJson(io, a, try modelsPath(a), data, null);
}

pub fn refreshModels(io: Io, a: Allocator, token: []const u8, api_base: []const u8, provider_name: []const u8) !union(enum) { ok: []J, err: []const u8 } {
    var models: []J = &.{};
    if (std.mem.eql(u8, provider_name, providers.Kind.anthropic.name())) {
        switch (try anthropicModels(io, a, token, api_base)) {
            .ok => |m| models = m,
            .err => |e| return .{ .err = e },
        }
    } else {
        const url = try std.fmt.allocPrint(a, "{s}/models", .{std.mem.trimEnd(u8, api_base, "/")});
        var headers: std.ArrayList(std.http.Header) = .empty;
        defer headers.deinit(a);
        if (token.len != 0) try headers.append(a, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{token}) });
        const data = switch (try fetchJson(io, a, url, headers.items)) {
            .ok => |d| d,
            .err => |m| return .{ .err = m },
        };
        if (JS.get(data, "models")) |ms| {
            if (ms == .array and ms.array.items.len != 0) models = ms.array.items;
        }
        if (models.len == 0) {
            var out: std.ArrayList(J) = .empty;
            if (JS.get(data, "data")) |list| if (list == .array) {
                for (list.array.items) |m| {
                    if (m != .object) continue;
                    var o = JS.obj();
                    try JS.put(a, &o, "slug", JS.get(m, "id") orelse .null);
                    const display: J = blk: {
                        if (JS.get(m, "name")) |v| if (JS.truthy(v)) break :blk v;
                        if (JS.get(m, "display_name")) |v| if (JS.truthy(v)) break :blk v;
                        break :blk .null;
                    };
                    try JS.put(a, &o, "display_name", display);
                    const ctx: J = blk: {
                        for ([_][]const u8{ "context_window", "context_length", "max_model_len", "input_token_limit" }) |k| {
                            if (JS.get(m, k)) |v| if (JS.truthy(v)) break :blk v;
                        }
                        if (JS.getPath(m, &.{ "top_provider", "context_length" })) |v| if (JS.truthy(v)) break :blk v;
                        break :blk .null;
                    };
                    try JS.put(a, &o, "context_window", ctx);
                    try out.append(a, o);
                }
            };
            models = try out.toOwnedSlice(a);
        }
    }
    var lock_guard = (try settings.lock(io, a)) orelse return .{ .err = try a.dupe(u8, "config.lock is held") };
    defer lock_guard.release();
    var known = knownModels(a, settings.modelsCache(io, a));
    for (models) |m| {
        const slug = JS.string(m, "slug") orelse continue;
        if (slug.len == 0) continue;
        var update = JS.obj();
        for ([_][]const u8{ "display_name", "context_window", "visibility", "input_modalities" }) |k| {
            if (JS.get(m, k)) |v| if (v != .null) try update.object.put(a, k, v);
        }
        const merged = try mergeEntry(a, known.object.get(slug), update);
        try known.object.put(a, slug, merged);
    }
    var cache = JS.obj();
    try JS.putFloat(a, &cache, "fetched", core.now());
    try JS.put(a, &cache, "models", known);
    try writeCache(io, a, cache);
    return .{ .ok = models };
}

fn numberField(v: J) ?f64 {
    if (v == .integer) return @floatFromInt(v.integer);
    if (v == .float) return v.float;
    return null;
}

/// Syncs context windows and prices from an external catalog into models.json.
pub fn syncCatalog(io: Io, a: Allocator, url: ?[]const u8) !union(enum) { ok: usize, err: []const u8 } {
    const settings_j = settings.loadSettings(io, a);
    var target: []const u8 = DEFAULT_CATALOG_URL;
    if (url) |u| {
        target = u;
    } else {
        if (JS.get(settings_j, "model_catalog_url")) |v| {
            if (!JS.truthy(v)) return .{ .ok = 0 };
            target = JS.string(settings_j, "model_catalog_url") orelse return .{ .ok = 0 };
        }
    }
    if (target.len == 0) return .{ .ok = 0 };
    const raw = switch (try fetchJson(io, a, target, &.{})) {
        .ok => |d| d,
        .err => |m| return .{ .err = m },
    };
    if (raw != .object) return .{ .ok = 0 };
    var updates = JS.obj();
    var pit = raw.object.iterator();
    while (pit.next()) |pe| {
        const ms = JS.get(pe.value_ptr.*, "models") orelse continue;
        if (ms != .object) continue;
        var mit = ms.object.iterator();
        while (mit.next()) |me| {
            const info = me.value_ptr.*;
            if (info != .object) continue;
            var entry = JS.obj();
            if (JS.get(info, "name")) |nv| if (JS.truthy(nv)) try JS.putStr(a, &entry, "display_name", if (nv == .string) nv.string else try JS.default(a, nv));
            if (JS.getPath(info, &.{ "limit", "context" })) |cv| {
                if (numberField(cv)) |c| if (c > 0) try JS.putInt(a, &entry, "context_window", @intFromFloat(c));
            }
            if (JS.get(info, "cost")) |cost| if (cost == .object) {
                const inp = if (JS.get(cost, "input")) |v| numberField(v) else null;
                const outp = if (JS.get(cost, "output")) |v| numberField(v) else null;
                if (inp != null and outp != null) {
                    const input = inp.? / 1e6;
                    const output = outp.? / 1e6;
                    const cr = (if (JS.get(cost, "cache_read")) |v| numberField(v) orelse 0.0 else 0.0) / 1e6;
                    const cw = if (JS.get(cost, "cache_write")) |v| (if (numberField(v)) |w| w / 1e6 else input) else input;
                    var pr = JS.obj();
                    try JS.putFloat(a, &pr, "input", input);
                    try JS.putFloat(a, &pr, "cached_input", cr);
                    try JS.putFloat(a, &pr, "cache_write", cw);
                    try JS.putFloat(a, &pr, "output", output);
                    try JS.put(a, &entry, "pricing", pr);
                }
            };
            if (entry.object.count() != 0) {
                const slug = me.key_ptr.*;
                const short = if (std.mem.lastIndexOfScalar(u8, slug, '/')) |i| slug[i + 1 ..] else slug;
                try updates.object.put(a, slug, entry);
                try updates.object.put(a, short, entry);
            }
        }
    }
    if (updates.object.count() == 0) return .{ .ok = 0 };
    var lock_guard = (try settings.lock(io, a)) orelse return .{ .err = try a.dupe(u8, "config.lock is held") };
    defer lock_guard.release();
    var known = knownModels(a, settings.modelsCache(io, a));
    var uit = updates.object.iterator();
    while (uit.next()) |e| {
        const merged = try mergeEntry(a, known.object.get(e.key_ptr.*), e.value_ptr.*);
        try known.object.put(a, e.key_ptr.*, merged);
    }
    const now_v = core.now();
    var cache = JS.obj();
    try JS.putFloat(a, &cache, "fetched", now_v);
    try JS.putFloat(a, &cache, "catalog_synced", now_v);
    try JS.put(a, &cache, "models", known);
    try writeCache(io, a, cache);
    return .{ .ok = updates.object.count() };
}
