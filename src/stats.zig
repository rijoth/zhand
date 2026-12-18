//! `tokencode stats`: token use over a period, from Freehand sessions and Codex and Claude Code logs.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const env = @import("env.zig");
const fsutil = @import("fsutil.zig");
const core = @import("core.zig");
const pricing = @import("pricing.zig");
const session = @import("session.zig");
const cliargs = @import("cliargs.zig");

pub const Totals = struct {
    sessions: std.StringHashMapUnmanaged(void) = .empty,
    calls: i64 = 0,
    input: i64 = 0,
    cached: i64 = 0,
    written: i64 = 0,
    output: i64 = 0,
    cost: f64 = 0,
    unpriced: i64 = 0,

    pub fn deinit(self: *Totals, a: Allocator) void {
        self.sessions.deinit(a);
    }
};

const Usage = struct {
    session: []const u8,
    model: []const u8,
    calls: i64,
    input: i64,
    cached: i64,
    written: i64,
    output: i64,
    cost: ?f64,
};

fn addUsage(a: Allocator, io: Io, t: *Totals, u: Usage) void {
    t.sessions.put(a, u.session, {}) catch {};
    t.calls += u.calls;
    t.input += u.input;
    t.cached += u.cached;
    t.written += u.written;
    t.output += u.output;
    const cost_opt: ?f64 = if (u.cost) |c| c else (pricing.estimate(io, a, u.model, u.input, u.cached, u.written, u.output) catch null);
    if (cost_opt) |c| t.cost += c else t.unpriced += u.input;
}

pub const Group = struct { name: []const u8, totals: Totals };
pub const ByKey = struct { groups: std.ArrayList(Group) = .empty };

fn getEntry(a: Allocator, by: *ByKey, key: []const u8) *Totals {
    for (by.groups.items) |*g| if (std.mem.eql(u8, g.name, key)) return &g.totals;
    by.groups.append(a, .{ .name = key, .totals = .{} }) catch {};
    return &by.groups.items[by.groups.items.len - 1].totals;
}

fn modelName(a: Allocator, v: J) []const u8 {
    return switch (v) {
        .null => "None",
        .string => |s| s,
        else => JS.compact(a, v) catch "",
    };
}

fn freehand(io: Io, a: Allocator, since: f64, by: *ByKey) void {
    const all = session.allSessions(io, a) catch &.{};
    for (all) |s| {
        if (s.updated < since) continue;
        const meta = s.meta;
        const cfg = fsutil.readJson(io, a, std.fs.path.join(a, &.{ s.path, "config.json" }) catch continue) orelse JS.obj();
        const model = JS.get(cfg, "model") orelse .null;
        const cost_known = if (JS.get(meta, "cost_known") != null) JS.truthy(JS.get(meta, "cost_known").?) else true;
        const cost: ?f64 = if (cost_known) (JS.numberField(meta, "cost_usd") orelse 0.0) else null;
        const name = modelName(a, model);
        const key = std.fmt.allocPrint(a, "Freehand|{s}", .{name}) catch continue;
        addUsage(a, io, getEntry(a, by, key), .{
            .session = s.id,
            .model = if (model == .null) "" else name,
            .calls = JS.intField(meta, "model_calls"),
            .input = JS.intField(meta, "input_tokens"),
            .cached = JS.intField(meta, "cached_tokens"),
            .written = JS.intField(meta, "cache_write_tokens"),
            .output = JS.intField(meta, "output_tokens"),
            .cost = cost,
        });
    }
}

fn walk(io: Io, a: Allocator, dir: []const u8, found: *std.ArrayList([]const u8), match_fn: *const fn ([]const u8) bool) void {
    const d0 = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    var d = d0;
    defer d.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(a);
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        names.append(a, a.dupe(u8, entry.name) catch continue) catch {};
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    for (names.items) |name| {
        const p = std.fs.path.join(a, &.{ dir, name }) catch continue;
        if (fsutil.isDir(io, p)) {
            walk(io, a, p, found, match_fn);
        } else if (match_fn(name)) {
            found.append(a, p) catch {};
        }
    }
}

fn isRollout(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "rollout-") and std.mem.endsWith(u8, name, ".jsonl");
}

fn jsonLines(io: Io, a: Allocator, path: []const u8) []J {
    const raw = fsutil.readFileNoLimit(io, a, path) orelse return &.{};
    var out: std.ArrayList(J) = .empty;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (JS.parseMaybe(a, line)) |v| out.append(a, v) catch {};
    }
    return out.toOwnedSlice(a) catch &.{};
}

fn stem(path: []const u8) []const u8 {
    return std.fs.path.stem(path);
}

fn codex(io: Io, a: Allocator, since: f64, by: *ByKey, root: []const u8) void {
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(a);
    walk(io, a, root, &paths, &isRollout);
    for (paths.items) |path| {
        if ((fsutil.mtime(io, path) orelse 0.0) < since) continue;
        var model: J = .null;
        var total: ?J = null;
        var calls: i64 = 0;
        for (jsonLines(io, a, path)) |ev| {
            const payload = JS.get(ev, "payload") orelse .null;
            const etype = JS.string(ev, "type") orelse "";
            if (std.mem.eql(u8, etype, "turn_context") and JS.truthy(JS.get(payload, "model") orelse .null)) {
                model = JS.get(payload, "model").?;
            } else if (std.mem.eql(u8, etype, "event_msg") and std.mem.eql(u8, JS.string(payload, "type") orelse "", "token_count") and JS.truthy(JS.get(payload, "info") orelse .null)) {
                calls += 1;
                if (JS.truthy(JS.get(payload, "info").?)) {
                    if (JS.getPath(payload, &.{ "info", "total_token_usage" })) |tt| {
                        if (JS.truthy(tt)) total = tt;
                    }
                }
            }
        }
        if (total) |t| {
            const name = modelName(a, model);
            const key = std.fmt.allocPrint(a, "Codex|{s}", .{name}) catch continue;
            addUsage(a, io, getEntry(a, by, key), .{
                .session = stem(path),
                .model = name,
                .calls = calls,
                .input = JS.intField(t, "input_tokens"),
                .cached = JS.intField(t, "cached_input_tokens"),
                .written = JS.intField(t, "cache_write_input_tokens"),
                .output = JS.intField(t, "output_tokens"),
                .cost = null,
            });
        }
    }
}

fn claudeCode(io: Io, a: Allocator, since: f64, by: *ByKey, root: []const u8) void {
    const d0 = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    var d = d0;
    defer d.close(io);
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(a);
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        dirs.append(a, a.dupe(u8, entry.name) catch continue) catch {};
    }
    std.mem.sort([]const u8, dirs.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    for (dirs.items) |dname| {
        const full = std.fs.path.join(a, &.{ root, dname }) catch continue;
        const fd0 = Io.Dir.cwd().openDir(io, full, .{ .iterate = true }) catch continue;
        var fd = fd0;
        defer fd.close(io);
        var files: std.ArrayList([]const u8) = .empty;
        defer files.deinit(a);
        var fit = fd.iterate();
        while (fit.next(io) catch null) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
            files.append(a, std.fs.path.join(a, &.{ full, entry.name }) catch continue) catch {};
        }
        std.mem.sort([]const u8, files.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        for (files.items) |path| {
            if ((fsutil.mtime(io, path) orelse 0.0) < since) continue;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer seen.deinit(a);
            for (jsonLines(io, a, path)) |ev| {
                const usage = JS.getPath(ev, &.{ "message", "usage" }) orelse .null;
                if (!std.mem.eql(u8, JS.string(ev, "type") orelse "", "assistant") or !JS.truthy(usage)) continue;
                const msg = JS.get(ev, "message") orelse JS.obj();
                const seen_key = std.fmt.allocPrint(a, "{s}|{s}", .{ JS.compact(a, JS.get(msg, "id") orelse .null) catch "", JS.compact(a, JS.get(ev, "requestId") orelse .null) catch "" }) catch "";
                if (seen.contains(seen_key)) continue;
                seen.put(a, seen_key, {}) catch {};
                const read = JS.intField(usage, "cache_read_input_tokens");
                const written = JS.intField(usage, "cache_creation_input_tokens");
                const name = modelName(a, JS.get(msg, "model") orelse .null);
                const key = std.fmt.allocPrint(a, "Claude Code|{s}", .{name}) catch continue;
                addUsage(a, io, getEntry(a, by, key), .{
                    .session = stem(path),
                    .model = name,
                    .calls = 1,
                    .input = JS.intField(usage, "input_tokens") + read + written,
                    .cached = read,
                    .written = written,
                    .output = JS.intField(usage, "output_tokens"),
                    .cost = null,
                });
            }
        }
    }
}

pub fn collect(io: Io, a: Allocator, days: f64) ByKey {
    const since = core.now() - days * 86_400.0;
    var by = ByKey{};
    freehand(io, a, since, &by);
    const home = env.getOr("HOME", "/root");
    codex(io, a, since, &by, std.fs.path.join(a, &.{ home, ".codex", "sessions" }) catch "");
    claudeCode(io, a, since, &by, std.fs.path.join(a, &.{ home, ".claude", "projects" }) catch "");
    return by;
}

fn dollars(a: Allocator, x: f64) ![]u8 {
    const fixed = try std.fmt.allocPrint(a, "{d:.2}", .{x});
    const dot = std.mem.indexOfScalar(u8, fixed, '.') orelse fixed.len;
    const whole = fixed[0..dot];
    const frac = if (dot < fixed.len) fixed[dot + 1 ..] else "00";
    const neg = whole.len > 0 and whole[0] == '-';
    const digits = if (neg) whole[1..] else whole;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    if (neg) try out.append(a, '-');
    for (digits, 0..) |c, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) try out.append(a, ',');
        try out.append(a, c);
    }
    try out.append(a, '.');
    try out.appendSlice(a, frac);
    return out.toOwnedSlice(a);
}

pub fn report(a: Allocator, by: *ByKey, by_model: bool) ![]const []const u8 {
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(a);
    for (by.groups.items) |*g| {
        const key = g.name;
        const bar = std.mem.indexOfScalar(u8, key, '|') orelse continue;
        const tool = key[0..bar];
        const model = key[bar + 1 ..];
        const name = if (by_model) try std.fmt.allocPrint(a, "{s} · {s}", .{ tool, model }) else tool;
        var at: ?usize = null;
        for (groups.items, 0..) |*existing, idx| if (std.mem.eql(u8, existing.name, name)) {
            at = idx;
        };
        if (at == null) {
            try groups.append(a, .{ .name = name, .totals = .{} });
            at = groups.items.len - 1;
        }
        const dst = &groups.items[at.?].totals;
        const it = g.totals.sessions.keyIterator();
        _ = it;
        var sit = g.totals.sessions.keyIterator();
        while (sit.next()) |k| try dst.sessions.put(a, k.*, {});
        dst.calls += g.totals.calls;
        dst.input += g.totals.input;
        dst.cached += g.totals.cached;
        dst.written += g.totals.written;
        dst.output += g.totals.output;
        dst.cost += g.totals.cost;
        dst.unpriced += g.totals.unpriced;
    }
    var width: usize = 8;
    for (groups.items) |g| width = @max(width, std.unicode.utf8CountCodepoints(g.name) catch g.name.len);
    var rows: std.ArrayList([]const u8) = .empty;
    defer rows.deinit(a);
    var header: std.ArrayList(u8) = .empty;
    defer header.deinit(a);
    try header.appendNTimes(a, ' ', width);
    try header.appendSlice(a, "  sessions   calls     input  cached    output  est. cost at API prices");
    try rows.append(a, try header.toOwnedSlice(a));
    // Stable sort by input descending (equal totals retain first-seen order, like Rust's sort_by_key).
    const Indexed = struct { group: Group, index: usize };
    var sorted: std.ArrayList(Indexed) = .empty;
    defer sorted.deinit(a);
    for (groups.items, 0..) |g, i| try sorted.append(a, .{ .group = g, .index = i });
    std.mem.sort(Indexed, sorted.items, {}, struct {
        fn less(_: void, x: Indexed, y: Indexed) bool {
            if (x.group.totals.input != y.group.totals.input) return x.group.totals.input > y.group.totals.input;
            return x.index < y.index;
        }
    }.less);
    for (sorted.items) |it| {
        const g = it.group;
        const cached = if (g.totals.input != 0) try std.fmt.allocPrint(a, "{d:.0}%", .{100.0 * @as(f64, @floatFromInt(g.totals.cached)) / @as(f64, @floatFromInt(g.totals.input))}) else "-";
        const cost_s = try std.fmt.allocPrint(a, "${s}{s}", .{ try dollars(a, g.totals.cost), if (g.totals.unpriced != 0) " + unpriced" else "" });
        const pad = width - (std.unicode.utf8CountCodepoints(g.name) catch g.name.len);
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(a);
        try row.appendSlice(a, g.name);
        try row.appendNTimes(a, ' ', pad);
        try row.appendSlice(a, try std.fmt.allocPrint(a, "  {d:>8}  {d:>6}  {d:>7.2}M  {s:>6}  {d:>7.3}M  {s}", .{
            g.totals.sessions.count(), @as(u64, @intCast(@max(g.totals.calls, 0))),    @as(f64, @floatFromInt(g.totals.input)) / 1e6,
            cached,                    @as(f64, @floatFromInt(g.totals.output)) / 1e6, cost_s,
        }));
        try rows.append(a, try row.toOwnedSlice(a));
    }
    return rows.toOwnedSlice(a);
}

/// Python/Rust `f"{x:g}"` for the reporting period (six significant digits).
fn general(a: Allocator, x: f64) ![]const u8 {
    if (x == 0.0) return a.dupe(u8, "0");
    if (!std.math.isFinite(x)) return std.fmt.allocPrint(a, "{d}", .{x});
    const sci = try std.fmt.allocPrint(a, "{e:.5}", .{x});
    defer a.free(sci);
    const e_at = std.mem.indexOfScalar(u8, sci, 'e') orelse sci.len;
    const mant = sci[0..e_at];
    const exp = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch 0;
    const trim = struct {
        fn f(s: []const u8) []const u8 {
            if (std.mem.indexOfScalar(u8, s, '.') == null) return s;
            return std.mem.trimEnd(u8, s, "0.");
        }
    }.f;
    if (exp >= -4 and exp < 6) {
        const precision: usize = @intCast(@max(5 - exp, 0));
        const fixed = switch (precision) {
            0 => try std.fmt.allocPrint(a, "{d:.0}", .{x}),
            1 => try std.fmt.allocPrint(a, "{d:.1}", .{x}),
            2 => try std.fmt.allocPrint(a, "{d:.2}", .{x}),
            3 => try std.fmt.allocPrint(a, "{d:.3}", .{x}),
            4 => try std.fmt.allocPrint(a, "{d:.4}", .{x}),
            5 => try std.fmt.allocPrint(a, "{d:.5}", .{x}),
            6 => try std.fmt.allocPrint(a, "{d:.6}", .{x}),
            7 => try std.fmt.allocPrint(a, "{d:.7}", .{x}),
            8 => try std.fmt.allocPrint(a, "{d:.8}", .{x}),
            else => try std.fmt.allocPrint(a, "{d:.9}", .{x}),
        };
        defer a.free(fixed);
        return a.dupe(u8, trim(fixed));
    }
    const m = trim(mant);
    return std.fmt.allocPrint(a, "{s}e{c}{d:0>2}", .{ m, if (exp < 0) @as(u8, '-') else @as(u8, '+'), @as(u32, @intCast(if (exp < 0) -exp else exp)) });
}

fn stdout(io: Io, bytes: []const u8) void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

pub fn run(io: Io, a: Allocator, args: []const []const u8) i32 {
    const parsed = switch (cliargs.parse(a, "stats", args, &.{"--days"}, &.{"--by-model"}) catch return 2) {
        .ok => |p| p,
        .code => |c| return c,
    };
    var days: f64 = 7.0;
    if (parsed.value("--days")) |text| {
        days = std.fmt.parseFloat(f64, text) catch {
            std.debug.print("tokencode stats: error: argument --days: invalid float value: '{s}'\n", .{text});
            return 2;
        };
    }
    var by = collect(io, a, days);
    defer {
        for (by.groups.items) |*g| g.totals.deinit(a);
        by.groups.deinit(a);
    }
    stdout(io, std.fmt.allocPrint(a, "Token use in the last {s} days (Freehand sessions; Codex and Claude Code from their local logs)\n", .{general(a, days) catch "7"}) catch "");
    const rows = report(a, &by, parsed.flag("--by-model")) catch return 1;
    for (rows) |line| stdout(io, std.fmt.allocPrint(a, "{s}\n", .{line}) catch "");
    if (by.groups.items.len == 0) stdout(io, "Nothing recorded in this period.\n");
    return 0;
}
