//! Crash-injection checks: damaged/truncated journals remain inspectable, stale advisory locks
//! recover, and interrupted multi-agent/workflow/race work is never auto-executed.
const std = @import("std");
const Io = std.Io;
const tk = @import("tokencode");
const JS = tk.json;
const J = JS.J;

fn tempRoot(a: std.mem.Allocator, io: Io, label: []const u8) ![]u8 {
    const rnd = tk.core.randomHex(io, a, 6) catch "000000";
    const root = try std.fmt.allocPrint(a, "/tmp/tokencode-crash-{s}-{s}", .{ label, rnd });
    tk.fsutil.removeTree(io, root);
    tk.fsutil.makePath(io, root);
    return root;
}

test "crash injection: session journal tail, stale lock, and last-good transcript evidence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const root = try tempRoot(a, io, "session");
    defer tk.fsutil.removeTree(io, root);
    const sid = try std.fs.path.join(a, &.{ root, "sessions", "20261218-000000-crash" });
    const log_dir = try std.fs.path.join(a, &.{ sid, "log" });
    const state_dir = try std.fs.path.join(a, &.{ sid, ".state" });
    tk.fsutil.makePath(io, log_dir);
    tk.fsutil.makePath(io, state_dir);

    // An abrupt stop can leave a partial final JSON line; complete events stay readable and the
    // damaged bytes remain on disk for inspection.
    const journal_path = try std.fs.path.join(a, &.{ log_dir, "journal.jsonl" });
    try tk.fsutil.writeFile(io, a, journal_path,
        \\{"ts":1,"kind":"user","text":"first"}
        \\{"ts":2,"kind":"assistant","text":"reply"}
        \\{"ts":3,"kind":"tool_call","args":"{\"command\":\"tru
    , null);
    const events = tk.export_mod.journal(io, a, sid);
    try std.testing.expectEqual(@as(usize, 2), events.len);
    try std.testing.expectEqualStrings("user", JS.string(events[0], "kind").?);
    const raw_journal = tk.fsutil.readFileNoLimit(io, a, journal_path).?;
    try std.testing.expect(std.mem.indexOf(u8, raw_journal, "{\"ts\":3") != null);

    // A stale lock file left by a dead process is not held; a live holder still blocks, and
    // releasing the lock recovers it.
    const lock_path = try std.fs.path.join(a, &.{ state_dir, "session.lock" });
    var first = (try tk.fsutil.acquireLock(io, lock_path, false)).?;
    try std.testing.expect((try tk.fsutil.acquireLock(io, lock_path, false)) == null);
    first.release();
    try std.testing.expect(tk.fsutil.exists(io, lock_path));
    var recovered = (try tk.fsutil.acquireLock(io, lock_path, false)).?;
    recovered.release();

    // A damaged transcript falls back to last_good, preserves the damaged bytes as evidence, and
    // never rewrites the evidence even after a healthy transcript is saved.
    const good_path = try std.fs.path.join(a, &.{ state_dir, "transcript.last_good.json" });
    try tk.fsutil.writeFile(io, a, good_path, "{\"items\":[{\"role\":\"user\",\"content\":\"saved\"}]}\n", 0o600);
    const transcript_path = try std.fs.path.join(a, &.{ sid, "transcript.json" });
    const damaged = "{\"items\":[{\"role\":\"user\",\"content\":\"lost";
    try tk.fsutil.writeFile(io, a, transcript_path, damaged, 0o600);
    const meta_path = try std.fs.path.join(a, &.{ state_dir, "meta.json" });
    try tk.fsutil.writeFile(io, a, meta_path, "{\"turn\":2,\"status\":\"running\",\"crashes\":0}\n", 0o600);
    var agent = try tk.agent.Agent.init(io, a, sid);
    const started = agent.start();
    try std.testing.expect(started == .ok and started.ok);
    try std.testing.expectEqual(@as(usize, 1), agent.items.array.items.len);
    try std.testing.expectEqualStrings("saved", JS.string(agent.items.array.items[0], "content").?);
    const corrupt_copy = try std.fs.path.join(a, &.{ sid, "transcript.json.corrupt" });
    try std.testing.expectEqualStrings(damaged, tk.fsutil.readFileNoLimit(io, a, corrupt_copy) orelse "");
    agent.saveTranscript(false);
    try std.testing.expectEqualStrings(damaged, tk.fsutil.readFileNoLimit(io, a, corrupt_copy) orelse "");
    try std.testing.expect(JS.parseMaybe(a, tk.fsutil.readFileNoLimit(io, a, transcript_path) orelse "") != null);

    // A corrupt meta file is also preserved instead of being silently lost on the next save.
    try tk.fsutil.writeFile(io, a, meta_path, "{broken", 0o600);
    var agent2 = try tk.agent.Agent.init(io, a, sid);
    try std.testing.expect(!agent2.loadState());
    const meta_corrupt = try std.fs.path.join(a, &.{ state_dir, "meta.json.corrupt" });
    try std.testing.expectEqualStrings("{broken", tk.fsutil.readFileNoLimit(io, a, meta_corrupt) orelse "");
}

test "crash injection: agent manager journals quarantine corrupt state and never auto-run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const root = try tempRoot(a, io, "agents");
    defer tk.fsutil.removeTree(io, root);
    const state_dir = try std.fs.path.join(a, &.{ root, "state" });
    const ws_base = try std.fs.path.join(a, &.{ root, "workspace" });
    tk.fsutil.makePath(io, ws_base);
    try tk.fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ ws_base, "keep.txt" }), "evidence\n", 0o600);
    const registry = try tk.agents.DefinitionRegistry.builtin(a);
    const budget = tk.agents.Budget{ .tokens = 1000, .cost_usd = 1.0, .turns = 4, .tools = 10 };
    var mgr = try tk.agents.Manager.init(io, a, state_dir, ws_base, registry, .{}, budget);
    const def = tk.agents.Definition{
        .name = "recover-test",
        .workspace_mode = .shared_read_only,
        .permission = .read_only,
        .budget = .{ .tokens = 100, .cost_usd = 0.1, .turns = 2, .tools = 2 },
    };
    const id = switch (mgr.spawnCustom(null, def, "recover me", .{})) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try mgr.save();
    const agents_path = try std.fs.path.join(a, &.{ state_dir, "agents.json" });
    var doc = tk.fsutil.readJson(io, a, agents_path).?;
    doc.object.getPtr("records").?.array.items[0].object.put(a, "status", JS.str("running")) catch return error.TestUnexpectedResult;
    _ = try tk.fsutil.writeJson(io, a, agents_path, doc);
    const events_path = try std.fs.path.join(a, &.{ state_dir, "events.jsonl" });
    try tk.fsutil.writeFile(io, a, events_path, "{\"seq\":99,\"kind\":\"crash-tail\"", null);

    const CountExec = struct {
        calls: usize = 0,
        fn run(ctx: *anyopaque, _: *tk.agents.Manager, _: []const u8) tk.agents.ExecResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return .{ .outcome = .completed };
        }
    };
    var counter = CountExec{};
    const exec = tk.agents.Executor{ .ctx = @ptrCast(&counter), .run = CountExec.run };
    var reopened = try tk.agents.Manager.open(io, a, state_dir, ws_base, registry, .{}, budget, true);
    const rec = reopened.find(id) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(tk.agents.Status.interrupted, rec.status);
    try std.testing.expectEqual(@as(usize, 0), reopened.activeCount());
    try std.testing.expect(tk.fsutil.exists(io, try std.fs.path.join(a, &.{ ws_base, "keep.txt" })));
    _ = reopened.drain(exec, 5);
    try std.testing.expectEqual(@as(usize, 0), counter.calls);
    try std.testing.expect(reopened.resumeWithPolicy(id, .never) == .err);
    const events_after = tk.fsutil.readFileNoLimit(io, a, events_path) orelse "";
    try std.testing.expect(std.mem.indexOf(u8, events_after, "crash-tail") != null);
    try std.testing.expect(std.mem.indexOf(u8, events_after, "agent_interrupted_recovery") != null);
    try std.testing.expect(reopened.resumeWithPolicy(id, .retry_interrupted) == .ok);
    try std.testing.expectEqual(@as(usize, 0), counter.calls);
    _ = reopened.drain(exec, 2);
    try std.testing.expectEqual(@as(usize, 1), counter.calls);

    // A corrupt agents.json is quarantined as evidence; reopening starts empty and a later save
    // cannot destroy the only copy of the damaged state.
    const bad_state = try std.fs.path.join(a, &.{ root, "bad-state" });
    tk.fsutil.makePath(io, bad_state);
    const bad_path = try std.fs.path.join(a, &.{ bad_state, "agents.json" });
    const corrupt = "{\"records\":[{\"id\":\"cut";
    try tk.fsutil.writeFile(io, a, bad_path, corrupt, 0o600);
    var empty = try tk.agents.Manager.open(io, a, bad_state, ws_base, registry, .{}, budget, true);
    try std.testing.expectEqual(@as(usize, 0), empty.activeCount());
    try empty.save();
    const saved_bad = try std.fs.path.join(a, &.{ bad_state, "agents.json.corrupt" });
    try std.testing.expectEqualStrings(corrupt, tk.fsutil.readFileNoLimit(io, a, saved_bad) orelse "");
    try std.testing.expect(JS.parseMaybe(a, tk.fsutil.readFileNoLimit(io, a, bad_path) orelse "") != null);
}

test "crash injection: append-only web journal does not swallow the event after a partial tail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const root = try tempRoot(a, io, "webjournal");
    defer tk.fsutil.removeTree(io, root);
    const path = try std.fs.path.join(a, &.{ root, "events.jsonl" });
    try tk.fsutil.writeFile(io, a, path,
        \\{"seq":1,"session":"s","line":"{\"type\":\"first\"}"}
        \\{"seq":2,"session":"s","line":"cut
    , 0o600);
    var journal = tk.web_journal.EventJournal.init(io, std.testing.allocator, path, 16, 64 * 1024);
    defer journal.deinit();
    journal.load();
    try std.testing.expectEqual(@as(usize, 1), journal.events.items.len);
    _ = journal.appendLocked("s", "{\"type\":\"after\"}");
    const raw = tk.fsutil.readFileNoLimit(io, a, path) orelse "";
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"line\":\"cut\n") != null);
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var valid_after = false;
    while (lines.next()) |line| {
        const parsed = JS.parseMaybe(a, line) orelse continue;
        if (JS.intField(parsed, "seq") == 2 and std.mem.eql(u8, JS.string(parsed, "line") orelse "", "{\"type\":\"after\"}")) valid_after = true;
    }
    try std.testing.expect(valid_after);
}
