//! `tokencode trace`: what each model call of a session was sent and got back, rebuilt from its call trace.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const fsutil = @import("fsutil.zig");
const trace_mod = @import("trace.zig");
const session = @import("session.zig");
const env = @import("env.zig");
const cliargs = @import("cliargs.zig");

pub fn thousands(a: Allocator, n: i64) ![]u8 {
    const digits = try std.fmt.allocPrint(a, "{d}", .{if (n < 0) -n else n});
    defer a.free(digits);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    if (n < 0) try out.append(a, '-');
    for (digits, 0..) |c, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) try out.append(a, ',');
        try out.append(a, c);
    }
    return out.toOwnedSlice(a);
}

fn eprint(io: Io, bytes: []const u8) void {
    Io.File.stderr().writeStreamingAll(io, bytes) catch {};
}

fn stdout(io: Io, bytes: []const u8) void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

fn count(v: J) usize {
    return if (v == .array) v.array.items.len else 0;
}

pub fn run(io: Io, a: Allocator, args: []const []const u8) i32 {
    const parsed = switch (cliargs.parse(a, "trace", args, &.{ "--request", "--output|-o" }, &.{"--verify"}) catch return 2) {
        .ok => |p| p,
        .code => |c| return c,
    };
    var request_n: ?i64 = null;
    if (parsed.value("--request")) |text| {
        request_n = std.fmt.parseInt(i64, text, 10) catch {
            eprint(io, std.fmt.allocPrint(a, "tokencode trace: error: argument --request: invalid int value: '{s}'\n", .{text}) catch "");
            return 2;
        };
    }
    const id: ?[]const u8 = if (parsed.positional.items.len > 0 and parsed.positional.items[0].len != 0) parsed.positional.items[0] else null;
    var dir_opt: ?[]const u8 = null;
    if (id) |sid| {
        dir_opt = session.find(io, a, sid) catch null;
    } else {
        const cwd = std.process.currentPathAlloc(io, a) catch ".";
        const list = session.forCwd(io, a, cwd, false) catch &.{};
        if (list.len > 0) dir_opt = list[0].path;
    }
    const dir = dir_opt orelse {
        if (id) |sid| {
            const quoted = JS.pyRepr(a, sid) catch sid;
            eprint(io, std.fmt.allocPrint(a, "No single session matches {s} (see `tokencode sessions`).\n", .{quoted}) catch "");
        } else eprint(io, "No session here yet (pass a session ID).\n");
        return 1;
    };
    const name = std.fs.path.basename(dir);
    const trace_dir = trace_mod.traceDir(a, dir) catch return 1;
    const reader = trace_mod.Reader.open(io, a, trace_dir) catch {
        eprint(io, std.fmt.allocPrint(a, "{s} has no call trace: sessions record one from this version of Freehand on.\n", .{name}) catch "");
        return 1;
    };
    if (reader.requests.items.len == 0) {
        eprint(io, std.fmt.allocPrint(a, "{s} has no call trace: sessions record one from this version of Freehand on.\n", .{name}) catch "");
        return 1;
    }
    if (request_n) |n| {
        if (reader.request(n) == null) {
            var largest: i64 = 0;
            for (reader.requests.items) |r| largest = @max(largest, r.n);
            eprint(io, std.fmt.allocPrint(a, "No request {d}; this session has 1 to {d}.\n", .{ n, largest }) catch "");
            return 1;
        }
        const body_res = reader.body(n) catch |e| trace_mod.BodyResult{ .err = @errorName(e) };
        const body_text = switch (body_res) {
            .ok => |b| blk: {
                const ind = JS.indented(a, b) catch break :blk "";
                break :blk std.fmt.allocPrint(a, "{s}\n", .{ind}) catch "";
            },
            .err => |m| {
                eprint(io, std.fmt.allocPrint(a, "{s}\n", .{m}) catch "");
                return 1;
            },
        };
        if (parsed.value("--output")) |path| {
            fsutil.writeFile(io, a, path, body_text, null) catch |e| {
                eprint(io, std.fmt.allocPrint(a, "cannot write {s}: {s}\n", .{ path, @errorName(e) }) catch "");
                return 1;
            };
            const note = if (reader.check(n)) "" else " (it does NOT match the recorded hash)";
            stdout(io, std.fmt.allocPrint(a, "Request {d} written to {s}{s}\n", .{ n, path, note }) catch "");
        } else stdout(io, body_text);
        return 0;
    }
    if (parsed.flag("--verify")) {
        var bad: std.ArrayList([]const u8) = .empty;
        for (reader.requests.items) |r| {
            if (!reader.check(r.n)) bad.append(a, std.fmt.allocPrint(a, "{d}", .{r.n}) catch "") catch {};
        }
        var tail: std.ArrayList(u8) = .empty;
        defer tail.deinit(a);
        if (bad.items.len > 0) {
            try_tail: {
                tail.appendSlice(a, "; these do not: ") catch break :try_tail;
                for (bad.items, 0..) |b, i| {
                    if (i > 0) tail.appendSlice(a, ", ") catch break :try_tail;
                    tail.appendSlice(a, b) catch break :try_tail;
                }
            }
        }
        stdout(io, std.fmt.allocPrint(a, "{d} of {d} requests rebuild exactly as sent{s}\n", .{ reader.requests.items.len - bad.items.len, reader.requests.items.len, tail.items }) catch "");
        return if (bad.items.len == 0) 0 else 1;
    }
    var edits: std.ArrayList(struct { turn: i64, evs: std.ArrayList(J) }) = .empty;
    defer edits.deinit(a);
    for (reader.edits.items) |ev| {
        const t = JS.intField(ev, "turn");
        var found = false;
        for (edits.items) |*e| {
            if (e.turn == t) {
                e.evs.append(a, ev) catch {};
                found = true;
                break;
            }
        }
        if (!found) {
            var list: std.ArrayList(J) = .empty;
            list.append(a, ev) catch {};
            edits.append(a, .{ .turn = t, .evs = list }) catch {};
        }
    }
    var edit_count: usize = 0;
    for (edits.items) |e| edit_count += e.evs.items.len;
    var size: u64 = 0;
    if (Io.Dir.cwd().openDir(io, trace_dir, .{ .iterate = true })) |d0| {
        var d = d0;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |entry| {
            const p = std.fs.path.join(a, &.{ trace_dir, entry.name }) catch continue;
            if (Io.Dir.cwd().statFile(io, p, .{})) |st| size += st.size else |_| {}
        }
    } else |_| {}
    var failed: usize = 0;
    var rit = reader.responses.valueIterator();
    while (rit.next()) |outs| {
        for (outs.items) |rec| {
            if (!JS.truthy(JS.get(rec, "ok") orelse .null)) failed += 1;
        }
    }
    stdout(io, std.fmt.allocPrint(a, "{s} · {d} requests ({d} failed) · {d} context edits · trace {d:.1} MB\n", .{ name, reader.requests.items.len, failed, edit_count, @as(f64, @floatFromInt(size)) / 1e6 }) catch "");
    stdout(io, "   #  turn  items   new  outcome\n");
    for (reader.requests.items) |rec| {
        var found_edit: ?usize = null;
        for (edits.items, 0..) |e, idx| if (e.turn == rec.turn - 1) {
            found_edit = idx;
        };
        if (found_edit) |idx| {
            const e = edits.orderedRemove(idx);
            for (e.evs.items) |ev| {
                stdout(io, std.fmt.allocPrint(a, "      edit ({s}): {d} items removed, {d} written, {d} in the transcript after it\n", .{
                    JS.string(ev, "when") orelse "", count(JS.get(ev, "removed") orelse .null), count(JS.get(ev, "added") orelse .null), count(JS.get(ev, "after") orelse .null),
                }) catch "");
            }
        }
        const outcomes = reader.responses.get(rec.n);
        const outcome: ?J = if (outcomes != null and outcomes.?.items.len > 0) outcomes.?.items[outcomes.?.items.len - 1] else null;
        const what = if (outcome) |o| blk: {
            if (JS.truthy(JS.get(o, "ok") orelse .null)) {
                const u = JS.get(o, "usage") orelse JS.obj();
                break :blk std.fmt.allocPrint(a, "ok · {s} in, {s} out", .{ thousands(a, JS.intField(u, "input_tokens")) catch "?", thousands(a, JS.intField(u, "output_tokens")) catch "?" }) catch "";
            }
            const reason: []const u8 = blk2: {
                if (JS.truthy(JS.get(o, "status") orelse .null)) break :blk2 JS.string(o, "status") orelse "no answer";
                if (JS.truthy(JS.get(o, "error_type") orelse .null)) break :blk2 JS.string(o, "error_type") orelse "no answer";
                break :blk2 "no answer";
            };
            break :blk std.fmt.allocPrint(a, "failed: {s}", .{reason}) catch "";
        } else "no outcome (cut short)";
        stdout(io, std.fmt.allocPrint(a, "{d:>4}  {d:>4}  {d:>5}  {d:>4}  {s}\n", .{ @as(u64, @intCast(@max(rec.n, 0))), @as(u64, @intCast(@max(rec.turn, 0))), @as(u64, @intCast(@max(rec.items, 0))), rec.added, what }) catch "");
    }
    stdout(io, "tokencode trace ID --request N prints a request exactly as sent; --verify checks them all.\n");
    return 0;
}
