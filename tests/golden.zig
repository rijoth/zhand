//! Reference-fixture conformance: every legacy session's Markdown export and the stats reports
//! must match the golden output generated from the reference fixtures.
const std = @import("std");
const Io = std.Io;
const tk = @import("tokencode");
const exe_path = @import("build_options").exe_path;
const source_root = @import("build_options").source_root;

fn writeFile(io: Io, a: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    try tk.fsutil.writeFile(io, a, path, data, null);
}

fn substituteHome(io: Io, a: std.mem.Allocator, dir: []const u8, home: []const u8) !void {
    var d0 = try Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer d0.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(a);
    var it = d0.iterate();
    while (try it.next(io)) |e| try names.append(a, try a.dupe(u8, e.name));
    for (names.items) |name| {
        const p = try std.fs.path.join(a, &.{ dir, name });
        if (tk.fsutil.isDir(io, p)) {
            try substituteHome(io, a, p, home);
        } else {
            const raw = tk.fsutil.readFileNoLimit(io, a, p) orelse continue;
            if (!std.unicode.utf8ValidateSlice(raw)) continue;
            if (std.mem.indexOf(u8, raw, "@HOME@") == null) continue;
            const replaced = try std.mem.replaceOwned(u8, a, raw, "@HOME@", home);
            try writeFile(io, a, p, replaced);
        }
    }
}

fn normalize(a: std.mem.Allocator, text: []const u8, home: []const u8) ![]u8 {
    var out = try std.mem.replaceOwned(u8, a, text, home, "@HOME@");
    if (std.mem.indexOf(u8, out, "Exported from ")) |at| {
        if (std.mem.indexOfPos(u8, out, at, " ·")) |end| {
            out = try std.fmt.allocPrint(a, "{s}Exported from X on T{s}", .{ out[0..at], out[end..] });
        }
    }
    return out;
}

const Out = struct { rc: u8, text: []const u8 };

fn runCli(a: std.mem.Allocator, io: Io, home: []const u8, work: []const u8, args: []const []const u8) !Out {
    var env_map = try std.process.Environ.createMap(std.testing.environ, a);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    try env_map.put("FREEHAND_HOME", home);
    try env_map.put("TZ", "UTC");
    // Legacy fixtures exercise flags-off behavior.
    for (tk.features.ALL) |feature| try env_map.put(feature.envName(), "0");
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.append(a, exe_path);
    try argv.appendSlice(a, args);
    const res = try std.process.run(a, io, .{
        .argv = argv.items,
        .cwd = .{ .path = work },
        .environ_map = &env_map,
        .stdout_limit = .limited(8_000_000),
        .stderr_limit = .limited(1_000_000),
    });
    const rc: u8 = if (res.term == .exited) res.term.exited else 1;
    const combined = try std.fmt.allocPrint(a, "{s}{s}", .{ res.stdout, res.stderr });
    return .{ .rc = rc, .text = combined };
}

fn goldenPath(a: std.mem.Allocator, name: []const u8) ![]u8 {
    return std.fs.path.join(a, &.{ source_root, "Orig", "tests", "golden", name });
}

test "all legacy Markdown exports and stats reports match reference goldens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const rnd = tk.core.randomHex(io, a, 6) catch "000000";
    const home = try std.fmt.allocPrint(a, "/tmp/tokencode-golden-home-{s}", .{rnd});
    const work = try std.fmt.allocPrint(a, "/tmp/tokencode-golden-work-{s}", .{rnd});
    defer tk.fsutil.removeTree(io, home);
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    const fixture_home = try std.fs.path.join(a, &.{ source_root, "Orig", "tests", "fixtures", "home" });
    try tk.fsutil.copyTree(io, a, fixture_home, home);
    try substituteHome(io, a, try std.fs.path.join(a, &.{ home, "sessions" }), home);

    // Every fixture session must export Markdown byte-for-byte like the reference.
    const sessions_dir = try std.fs.path.join(a, &.{ home, "sessions" });
    var sd0 = try Io.Dir.cwd().openDir(io, sessions_dir, .{ .iterate = true });
    defer sd0.close(io);
    var ids: std.ArrayList([]const u8) = .empty;
    var it = sd0.iterate();
    while (try it.next(io)) |e| {
        if (e.kind == .directory) try ids.append(a, try a.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, ids.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    try std.testing.expect(ids.items.len > 0);
    for (ids.items) |id| {
        const out = try runCli(a, io, home, work, &.{ "sessions", "export", id });
        try std.testing.expectEqual(@as(u8, 0), out.rc);
        const got = try normalize(a, out.text, home);
        const want_name = try std.fmt.allocPrint(a, "export-md-{s}.txt", .{id});
        const want = (tk.fsutil.readFileNoLimit(io, a, try goldenPath(a, want_name)) orelse return error.TestUnexpectedResult);
        if (!std.mem.eql(u8, got, want)) {
            std.debug.print("golden mismatch for {s}\nGOT:\n{s}\nWANT:\n{s}\n", .{ id, got, want });
            return error.TestUnexpectedResult;
        }
    }

    // Stats, including the legacy/small FreeHand shapes in the fixture home.
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "stats.txt", &.{ "stats", "--days", "100000" } },
        .{ "stats-by-model.txt", &.{ "stats", "--days", "100000", "--by-model" } },
    }) |case| {
        const out = try runCli(a, io, home, work, case[1]);
        try std.testing.expectEqual(@as(u8, 0), out.rc);
        const got = try normalize(a, out.text, home);
        const want = (tk.fsutil.readFileNoLimit(io, a, try goldenPath(a, case[0])) orelse return error.TestUnexpectedResult);
        if (!std.mem.eql(u8, got, want)) {
            std.debug.print("golden mismatch for {s}\nGOT:\n{s}\nWANT:\n{s}\n", .{ case[0], got, want });
            return error.TestUnexpectedResult;
        }
    }
}

test "HTML export uses zero defaults and escapes active Markdown content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const rnd = tk.core.randomHex(io, a, 6) catch "000000";
    const home = try std.fmt.allocPrint(a, "/tmp/tokencode-golden-html-{s}", .{rnd});
    const work = try std.fmt.allocPrint(a, "/tmp/tokencode-golden-html-work-{s}", .{rnd});
    defer tk.fsutil.removeTree(io, home);
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    try tk.fsutil.copyTree(io, a, try std.fs.path.join(a, &.{ source_root, "Orig", "tests", "fixtures", "home" }), home);
    try substituteHome(io, a, try std.fs.path.join(a, &.{ home, "sessions" }), home);
    const out = try runCli(a, io, home, work, &.{ "sessions", "export", "20261130-000000-t1", "--html" });
    try std.testing.expectEqual(@as(u8, 0), out.rc);
    try std.testing.expect(std.mem.indexOf(u8, out.text, "<b>0</b>Tool calls") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.text, "<b>None</b>") == null);
    const danger = try runCli(a, io, home, work, &.{ "sessions", "export", "20261202-000000-mdtest", "--html" });
    try std.testing.expectEqual(@as(u8, 0), danger.rc);
    // The safe renderer must never pass raw script through.
    try std.testing.expect(std.mem.indexOf(u8, danger.text, "<script>alert(1)</script>") == null);
}

test "legacy Codex and Claude Code stats shapes match the reference layout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const rnd = tk.core.randomHex(io, a, 6) catch "000000";
    const home = try std.fmt.allocPrint(a, "/tmp/tokencode-stats-home-{s}", .{rnd});
    const work = try std.fmt.allocPrint(a, "/tmp/tokencode-stats-work-{s}", .{rnd});
    defer tk.fsutil.removeTree(io, home);
    defer tk.fsutil.removeTree(io, work);
    tk.fsutil.makePath(io, home);
    tk.fsutil.makePath(io, work);
    const codex_dir = try std.fs.path.join(a, &.{ home, ".codex", "sessions", "2025", "12" });
    tk.fsutil.makePath(io, codex_dir);
    try writeFile(io, a, try std.fs.path.join(a, &.{ codex_dir, "rollout-2025-12-01-legacy.jsonl" }),
        \\{"type":"turn_context","payload":{"model":"legacy-codex-model"}}
        \\{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":400000,"cached_input_tokens":100000,"cache_write_input_tokens":50000,"output_tokens":400}}}}
        \\{"type":"event_msg","payload":{"type":"token_count","info":null}}
        \\{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000000,"cached_input_tokens":500000,"cache_write_input_tokens":100000,"output_tokens":2000}}}}
        \\
    );
    const claude_dir = try std.fs.path.join(a, &.{ home, ".claude", "projects", "proj-a" });
    tk.fsutil.makePath(io, claude_dir);
    try writeFile(io, a, try std.fs.path.join(a, &.{ claude_dir, "session-a.jsonl" }),
        \\{"type":"assistant","requestId":"req1","message":{"id":"msg1","model":"legacy-claude-model","usage":{"input_tokens":1000,"cache_read_input_tokens":200000,"cache_creation_input_tokens":50000,"output_tokens":100}}}
        \\{"type":"assistant","requestId":"req1","message":{"id":"msg1","model":"legacy-claude-model","usage":{"input_tokens":1000,"cache_read_input_tokens":200000,"cache_creation_input_tokens":50000,"output_tokens":100}}}
        \\{"type":"user","message":{"role":"user","content":"hi"}}
        \\{"type":"assistant","requestId":"req2","message":{"id":"msg2","model":"legacy-claude-model","usage":{"input_tokens":2000,"cache_read_input_tokens":100000,"cache_creation_input_tokens":0,"output_tokens":50}}}
        \\
    );
    const expected = "Token use in the last 7 days (Freehand sessions; Codex and Claude Code from their local logs)\n" ++
        "             sessions   calls     input  cached    output  est. cost at API prices\n" ++
        "Codex               1       2     1.00M     50%    0.002M  $0.00 + unpriced\n" ++
        "Claude Code         1       2     0.35M     85%    0.000M  $0.00 + unpriced\n";
    const out = try runCli(a, io, home, work, &.{ "stats", "--days", "7" });
    try std.testing.expectEqual(@as(u8, 0), out.rc);
    try std.testing.expectEqualStrings(expected, out.text);
    const expected_by_model = "Token use in the last 7 days (Freehand sessions; Codex and Claude Code from their local logs)\n" ++
        "                                   sessions   calls     input  cached    output  est. cost at API prices\n" ++
        "Codex · legacy-codex-model                1       2     1.00M     50%    0.002M  $0.00 + unpriced\n" ++
        "Claude Code · legacy-claude-model         1       2     0.35M     85%    0.000M  $0.00 + unpriced\n";
    const out_model = try runCli(a, io, home, work, &.{ "stats", "--days", "7", "--by-model" });
    try std.testing.expectEqual(@as(u8, 0), out_model.rc);
    try std.testing.expectEqualStrings(expected_by_model, out_model.text);
}
