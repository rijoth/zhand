//! Experimental Phase 8-10 CLI commands: race, workflow, agents, and sdk/stdio JSON-RPC.
//! Each is gated by its trusted feature flag (config.json or TOKENCODE_* environment variable).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const env = @import("env.zig");
const fsutil = @import("fsutil.zig");
const settings = @import("settings.zig");
const features = @import("features.zig");
const session = @import("session.zig");
const agents = @import("agents.zig");
const race = @import("race.zig");
const workflow = @import("workflow.zig");
const sdk = @import("sdk.zig");
const permissions = @import("permissions.zig");

fn out(io: Io, bytes: []const u8) void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

fn errOut(io: Io, bytes: []const u8) void {
    Io.File.stderr().writeStreamingAll(io, bytes) catch {};
}

fn println(io: Io, a: Allocator, comptime fmt: []const u8, args: anytype) void {
    out(io, std.fmt.allocPrint(a, fmt ++ "\n", args) catch "");
}

fn requireFeature(io: Io, a: Allocator, st: J, f: features.Feature, label: []const u8) bool {
    if (features.enabledJ(st, f)) return true;
    errOut(io, std.fmt.allocPrint(a, "{s} is experimental and disabled. Enable `{s}` in {s} or set {s}=1.\n", .{ label, f.configKey(), settings.settingsPath(a) catch "config.json", f.envName() }) catch "");
    return false;
}

fn nextArg(args: []const []const u8, i: *usize) ?[]const u8 {
    if (i.* + 1 >= args.len) return null;
    i.* += 1;
    return args[i.*];
}

fn readAllStdin(io: Io, a: Allocator) []const u8 {
    const stdin = Io.File.stdin();
    var buf: [4096]u8 = undefined;
    var r = stdin.reader(io, &buf);
    var out_buf: std.ArrayList(u8) = .empty;
    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = r.interface.readSliceShort(&tmp) catch break;
        if (n == 0) break;
        out_buf.appendSlice(a, tmp[0..n]) catch break;
        if (out_buf.items.len > 2 * 1024 * 1024) break;
    }
    return out_buf.toOwnedSlice(a) catch "";
}

// ---- race command ------------------------------------------------------------------------------------------- //

pub fn runRace(io: Io, a: Allocator, args: []const []const u8) i32 {
    const st = settings.loadSettings(io, a);
    if (!requireFeature(io, a, st, .race, "race")) return 2;
    if (args.len == 0 or std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) {
        out(io,
            \\usage: tokencode race start --task TEXT [--repo DIR] [--racers N] [--validation CMD]... [--judge-model M]
            \\                            [--judges N] [--tie-policy needs_human|highest_confidence|lowest_label]
            \\                            [--judge-agreement 0.67] [--objective-weight 0] [--json]
            \\       tokencode race status ID [--json] | list [--json]
            \\       tokencode race apply ID --yes | cancel ID | cleanup ID | recover
            \\       tokencode race gc [--dry-run] [--days N] [--keep N] [--max-bytes N] [--json]
            \\Experimental Phase 9: each racer runs in an isolated Git worktree (or bounded copy for non-Git folders),
            \\is validated, and judged blind. The target is modified only by an explicit `race apply ID --yes`.
            \\
        );
        return 0;
    }
    const sub = args[0];
    if (std.mem.eql(u8, sub, "start")) {
        var task: []const u8 = "";
        var repo: []const u8 = ".";
        var count: usize = 2;
        var judge_model: []const u8 = "";
        var model: []const u8 = "";
        var rubric: []const u8 = "";
        var keep = false;
        var as_json = false;
        var judge_count: usize = 1;
        var tie_policy: race.TiePolicy = .needs_human;
        var judge_agreement: f64 = 0.67;
        var objective_weight: f64 = 0.0;
        var checks: std.ArrayList(race.Check) = .empty;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--task")) task = nextArg(args, &i) orelse return usageErr(io, a, "race start: --task needs a value");
            if (std.mem.eql(u8, arg, "--repo")) repo = nextArg(args, &i) orelse return usageErr(io, a, "race start: --repo needs a value");
            if (std.mem.eql(u8, arg, "--racers")) {
                const v = nextArg(args, &i) orelse return usageErr(io, a, "race start: --racers needs a number");
                count = std.fmt.parseInt(usize, v, 10) catch return usageErr(io, a, "race start: --racers must be an integer");
            }
            if (std.mem.eql(u8, arg, "--model")) model = nextArg(args, &i) orelse return usageErr(io, a, "race start: --model needs a value");
            if (std.mem.eql(u8, arg, "--judge-model")) judge_model = nextArg(args, &i) orelse return usageErr(io, a, "race start: --judge-model needs a value");
            if (std.mem.eql(u8, arg, "--rubric")) rubric = nextArg(args, &i) orelse return usageErr(io, a, "race start: --rubric needs a value");
            if (std.mem.eql(u8, arg, "--validation")) {
                const cmd = nextArg(args, &i) orelse return usageErr(io, a, "race start: --validation needs a shell command");
                const name = std.fmt.allocPrint(a, "check-{d}", .{checks.items.len + 1}) catch "check";
                checks.append(a, .{ .name = name, .command = cmd, .required = true, .timeout_s = 60.0 }) catch {};
            }
            if (std.mem.eql(u8, arg, "--judges")) {
                const v = nextArg(args, &i) orelse return usageErr(io, a, "race start: --judges needs a number");
                judge_count = std.fmt.parseInt(usize, v, 10) catch return usageErr(io, a, "race start: --judges must be an integer");
            }
            if (std.mem.eql(u8, arg, "--tie-policy")) {
                const v = nextArg(args, &i) orelse return usageErr(io, a, "race start: --tie-policy needs a value");
                tie_policy = race.TiePolicy.parse(v) orelse return usageErr(io, a, "race start: --tie-policy must be needs_human, highest_confidence or lowest_label");
            }
            if (std.mem.eql(u8, arg, "--judge-agreement")) {
                const v = nextArg(args, &i) orelse return usageErr(io, a, "race start: --judge-agreement needs a number");
                judge_agreement = std.fmt.parseFloat(f64, v) catch return usageErr(io, a, "race start: --judge-agreement must be a number");
            }
            if (std.mem.eql(u8, arg, "--objective-weight")) {
                const v = nextArg(args, &i) orelse return usageErr(io, a, "race start: --objective-weight needs a number");
                objective_weight = std.fmt.parseFloat(f64, v) catch return usageErr(io, a, "race start: --objective-weight must be a number");
            }
            if (std.mem.eql(u8, arg, "--keep-worktrees")) keep = true;
            if (std.mem.eql(u8, arg, "--json")) as_json = true;
        }
        const req = race.Request{
            .task = task,
            .repo = repo,
            .racer_count = count,
            .model = model,
            .judge_model = judge_model,
            .rubric = if (rubric.len != 0) rubric else "Prefer the correct, complete, minimal patch that satisfies the task and passes objective checks.",
            .validation = checks.items,
            .keep_worktrees = keep,
            .judge_count = judge_count,
            .tie_policy = tie_policy,
            .judge_agreement = judge_agreement,
            .objective_weight = objective_weight,
        };
        const backend = race.realBackend(io, a, st);
        switch (race.start(io, a, req, backend)) {
            .ok => |id| {
                switch (race.status(io, a, id)) {
                    .ok => |v| {
                        printRaceResult(io, a, v, as_json);
                        const status_s = JS.string(v, "status") orelse "failed";
                        return if (std.mem.eql(u8, status_s, "awaiting_apply") or std.mem.eql(u8, status_s, "applied")) 0 else 1;
                    },
                    .err => |m| return fail(io, a, m),
                }
            },
            .err => |m| return fail(io, a, m),
        }
    }
    if (std.mem.eql(u8, sub, "list")) {
        const as_json = args.len > 1 and std.mem.eql(u8, args[1], "--json");
        switch (race.list(io, a)) {
            .ok => |v| {
                if (as_json) {
                    println(io, a, "{s}", .{JS.unicode(a, v) catch "[]"});
                } else if (v == .array) {
                    for (v.array.items) |r| println(io, a, "{s}\t{s}\t{s}", .{ JS.string(r, "id") orelse "?", JS.string(r, "status") orelse "?", JS.string(r, "task") orelse "" });
                }
                return 0;
            },
            .err => |m| return fail(io, a, m),
        }
    }
    const id = if (args.len > 1) args[1] else "";
    if (std.mem.eql(u8, sub, "status")) {
        if (id.len == 0) return usageErr(io, a, "race status needs an id");
        const as_json = args.len > 2 and std.mem.eql(u8, args[2], "--json");
        switch (race.status(io, a, id)) {
            .ok => |v| {
                printRaceResult(io, a, v, as_json);
                return 0;
            },
            .err => |m| return fail(io, a, m),
        }
    }
    if (std.mem.eql(u8, sub, "apply")) {
        if (id.len == 0) return usageErr(io, a, "race apply needs an id");
        var yes = false;
        var as_json = false;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--yes")) yes = true;
            if (std.mem.eql(u8, args[i], "--json")) as_json = true;
        }
        switch (race.apply(io, a, id, yes)) {
            .ok => |v| {
                if (as_json) println(io, a, "{s}", .{JS.unicode(a, v) catch "{}"}) else println(io, a, "race {s}: applied (idempotent={s})", .{ id, if (JS.truthy(JS.get(v, "already_applied") orelse .null)) "true" else "false" });
                return 0;
            },
            .err => |m| return fail(io, a, m),
        }
    }
    if (std.mem.eql(u8, sub, "cancel")) {
        if (id.len == 0) return usageErr(io, a, "race cancel needs an id");
        switch (race.cancel(io, a, id)) {
            .ok => |v| {
                printRaceResult(io, a, v, false);
                return 0;
            },
            .err => |m| return fail(io, a, m),
        }
    }
    if (std.mem.eql(u8, sub, "cleanup")) {
        if (id.len == 0) return usageErr(io, a, "race cleanup needs an id");
        switch (race.cleanup(io, a, id)) {
            .ok => |v| {
                printRaceResult(io, a, v, false);
                return 0;
            },
            .err => |m| return fail(io, a, m),
        }
    }
    if (std.mem.eql(u8, sub, "gc")) {
        var policy = race.GcPolicy{};
        var as_json = false;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--dry-run")) policy.dry_run = true;
            if (std.mem.eql(u8, args[i], "--json")) as_json = true;
            if (std.mem.eql(u8, args[i], "--days")) {
                const v = nextArg(args, &i) orelse return usageErr(io, a, "race gc: --days needs a number");
                policy.retain_days = std.fmt.parseFloat(f64, v) catch return usageErr(io, a, "race gc: --days must be a number");
                if (policy.retain_days < 0 or !std.math.isFinite(policy.retain_days)) return usageErr(io, a, "race gc: --days must be finite and non-negative");
            }
            if (std.mem.eql(u8, args[i], "--keep")) {
                const v = nextArg(args, &i) orelse return usageErr(io, a, "race gc: --keep needs a number");
                policy.keep_latest = std.fmt.parseInt(usize, v, 10) catch return usageErr(io, a, "race gc: --keep must be an integer");
            }
            if (std.mem.eql(u8, args[i], "--max-bytes")) {
                const v = nextArg(args, &i) orelse return usageErr(io, a, "race gc: --max-bytes needs a number");
                policy.max_bytes = std.fmt.parseInt(u64, v, 10) catch return usageErr(io, a, "race gc: --max-bytes must be an integer");
            }
        }
        switch (race.gc(io, a, policy)) {
            .ok => |v| {
                if (as_json) println(io, a, "{s}", .{JS.unicode(a, v) catch "{}"}) else println(io, a, "race gc: pruned {d}, bytes_freed={d}, unknown_directories={d}, dry_run={s}", .{ if (JS.get(v, "pruned")) |x| x.array.items.len else 0, JS.intField(v, "bytes_freed"), if (JS.get(v, "unknown_directories")) |x| x.array.items.len else 0, if (JS.truthy(JS.get(v, "dry_run") orelse .null)) "true" else "false" });
                return 0;
            },
            .err => |m| return fail(io, a, m),
        }
    }
    if (std.mem.eql(u8, sub, "recover")) {
        switch (race.recover(io, a)) {
            .ok => |v| {
                println(io, a, "{s}", .{JS.unicode(a, v) catch "[]"});
                return 0;
            },
            .err => |m| return fail(io, a, m),
        }
    }
    return usageErr(io, a, "unknown race subcommand");
}

fn printRaceResult(io: Io, a: Allocator, v: J, as_json: bool) void {
    if (as_json) {
        println(io, a, "{s}", .{JS.unicode(a, v) catch "{}"});
        return;
    }
    const id = JS.string(v, "id") orelse "?";
    const status_s = JS.string(v, "status") orelse "?";
    println(io, a, "race {s}: {s}", .{ id, status_s });
    if (JS.string(v, "error")) |e| println(io, a, "  error: {s}", .{e});
    if (JS.string(v, "winner_label")) |wl| {
        println(io, a, "  winner: {s} (index {d}, score {d:.2}, confidence {d:.2})", .{ wl, JS.intField(v, "winner_index"), JS.numberField(v, "score") orelse 0, JS.numberField(v, "confidence") orelse 0 });
    }
    if (JS.get(v, "racers")) |rs| if (rs == .array) {
        for (rs.array.items) |r| {
            const val = JS.get(r, "validations") orelse .null;
            var vp: usize = 0;
            var vn: usize = 0;
            if (val == .array) for (val.array.items) |x| {
                vn += 1;
                if (JS.truthy(JS.get(x, "passed") orelse .null)) vp += 1;
            };
            println(io, a, "  racer {d} [{s}]: {s}, eligible={s}, checks {d}/{d}, score={d:.2}, patch={s}", .{
                JS.intField(r, "index"), JS.string(r, "label") orelse "?", JS.string(r, "status") orelse "?", if (JS.truthy(JS.get(r, "eligible") orelse .null)) "yes" else "no", vp, vn, JS.numberField(r, "score") orelse 0.0, JS.string(r, "patch_path") orelse "",
            });
            if (JS.string(r, "error")) |e| println(io, a, "    error: {s}", .{e});
        }
    };
    if (JS.get(v, "decision")) |d| if (d == .object) {
        println(io, a, "  decision digest: {s}", .{JS.string(d, "decision_digest") orelse ""});
        println(io, a, "  rationale: {s}", .{JS.string(d, "rationale") orelse ""});
    };
}

fn usageErr(io: Io, a: Allocator, msg: []const u8) i32 {
    errOut(io, std.fmt.allocPrint(a, "tokencode: error: {s}\n", .{msg}) catch "error\n");
    return 2;
}

fn fail(io: Io, a: Allocator, msg: []const u8) i32 {
    errOut(io, std.fmt.allocPrint(a, "error: {s}\n", .{msg}) catch "error\n");
    return 1;
}

// ---- workflow command --------------------------------------------------------------------------------------- //

fn readJsonArg(io: Io, a: Allocator, path: []const u8) union(enum) { ok: J, err: []const u8 } {
    const raw = if (std.mem.eql(u8, path, "-")) readAllStdin(io, a) else (fsutil.readFile(io, a, path, 2 * 1024 * 1024) orelse return .{ .err = "cannot read workflow definition" });
    const def = JS.parse(a, raw) catch return .{ .err = "workflow definition is not valid JSON" };
    return .{ .ok = def };
}

pub fn runWorkflow(io: Io, a: Allocator, args: []const []const u8) i32 {
    const st = settings.loadSettings(io, a);
    if (!requireFeature(io, a, st, .workflows, "workflows")) return 2;
    if (args.len == 0 or std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) {
        out(io,
            \\usage: tokencode workflow validate FILE|-
            \\       tokencode workflow run FILE|- [--json]
            \\       tokencode workflow status ID | list | cancel ID | resume ID | recover
            \\Trusted versioned JSON definitions only (version 1); no arbitrary code.
            \\
        );
        return 0;
    }
    const sub = args[0];
    if (std.mem.eql(u8, sub, "validate")) {
        if (args.len < 2) return usageErr(io, a, "workflow validate needs a file or -");
        const def = switch (readJsonArg(io, a, args[1])) {
            .ok => |d| d,
            .err => |m| return fail(io, a, m),
        };
        if (workflow.validate(a, def)) |m| {
            println(io, a, "invalid: {s}", .{m});
            return 1;
        }
        println(io, a, "valid", .{});
        return 0;
    }
    if (std.mem.eql(u8, sub, "run")) {
        if (args.len < 2) return usageErr(io, a, "workflow run needs a file or -");
        const as_json = args.len > 2 and std.mem.eql(u8, args[2], "--json");
        const def = switch (readJsonArg(io, a, args[1])) {
            .ok => |d| d,
            .err => |m| return fail(io, a, m),
        };
        const runner = workflow.realRunner(io, a, st);
        switch (workflow.runDefinition(io, a, def, null, runner)) {
            .ok => |r| {
                if (as_json) {
                    switch (workflow.status(io, a, r.id)) {
                        .ok => |v| println(io, a, "{s}", .{JS.unicode(a, v) catch "{}"}),
                        .err => {},
                    }
                } else {
                    println(io, a, "workflow {s}: {s}{s}{s}", .{ r.id, @tagName(r.status), if (r.summary.len != 0) " — " else "", r.summary });
                    if (r.error_text) |e| errOut(io, std.fmt.allocPrint(a, "error: {s}\n", .{e}) catch "");
                }
                return if (r.status == .completed) 0 else 1;
            },
            .err => |m| return fail(io, a, m),
        }
    }
    if (std.mem.eql(u8, sub, "list")) {
        switch (workflow.list(io, a)) {
            .ok => |v| {
                println(io, a, "{s}", .{JS.unicode(a, v) catch "[]"});
                return 0;
            },
            .err => |m| return fail(io, a, m),
        }
    }
    if (std.mem.eql(u8, sub, "recover")) {
        switch (workflow.recover(io, a)) {
            .ok => |v| {
                println(io, a, "{s}", .{JS.unicode(a, v) catch "[]"});
                return 0;
            },
            .err => |m| return fail(io, a, m),
        }
    }
    if (args.len < 2) return usageErr(io, a, "workflow subcommand needs a run id");
    const id = args[1];
    if (std.mem.eql(u8, sub, "status")) {
        switch (workflow.status(io, a, id)) {
            .ok => |v| {
                println(io, a, "{s}", .{JS.unicode(a, v) catch "{}"});
                return 0;
            },
            .err => |m| return fail(io, a, m),
        }
    }
    if (std.mem.eql(u8, sub, "cancel")) {
        switch (workflow.cancel(io, a, id)) {
            .ok => |v| {
                println(io, a, "{s}", .{JS.unicode(a, v) catch "{}"});
                return 0;
            },
            .err => |m| return fail(io, a, m),
        }
    }
    if (std.mem.eql(u8, sub, "resume")) {
        const runner = workflow.realRunner(io, a, st);
        switch (workflow.resumeRun(io, a, id, runner)) {
            .ok => |r| {
                println(io, a, "workflow {s}: {s}{s}{s}", .{ r.id, @tagName(r.status), if (r.summary.len != 0) " — " else "", r.summary });
                if (r.error_text) |e| errOut(io, std.fmt.allocPrint(a, "error: {s}\n", .{e}) catch "");
                return if (r.status == .completed) 0 else 1;
            },
            .err => |m| return fail(io, a, m),
        }
    }
    return usageErr(io, a, "unknown workflow subcommand");
}

// ---- agents command ----------------------------------------------------------------------------------------- //

fn openAgentMgr(io: Io, a: Allocator, st: J, cwd: []const u8, recover: bool) !agents.Manager {
    const reg = agents.DefinitionRegistry.load(a, st) catch try agents.DefinitionRegistry.builtin(a);
    const home = try env.freehandHome(a);
    const state_dir = try std.fs.path.join(a, &.{ home, "agents" });
    const root_budget = agents.Budget{ .tokens = 2_000_000, .cost_usd = 200.0, .turns = 500, .tools = 5000 };
    return agents.Manager.open(io, a, state_dir, cwd, reg, .{}, root_budget, recover);
}

fn parseAgentBudget(a: Allocator, v: J, base: agents.Budget) agents.Budget {
    _ = a;
    var b = base;
    if (v != .object) return b;
    if (JS.get(v, "tokens")) |x| b.tokens = JS.intOf(x);
    if (JS.get(v, "cost_usd")) |x| b.cost_usd = JS.number(x) orelse b.cost_usd;
    if (JS.get(v, "turns")) |x| b.turns = JS.intOf(x);
    if (JS.get(v, "tools")) |x| b.tools = JS.intOf(x);
    return b;
}

pub fn runAgents(io: Io, a: Allocator, args: []const []const u8) i32 {
    const st = settings.loadSettings(io, a);
    if (!requireFeature(io, a, st, .agents, "agents")) return 2;
    if (args.len == 0 or std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) {
        out(io,
            \\usage: tokencode agents list [--json]
            \\       tokencode agents spawn --definition NAME --task TEXT [--cwd DIR] [--keep-workspace] [--budget TOKENS]
            \\       tokencode agents run ID | status ID | cancel ID | recover
            \\       tokencode agents resume ID --policy retry-interrupted
            \\       tokencode agents cleanup [ID | --orphans] [--json]
            \\       tokencode agents gc [--dry-run] [--days N] [--keep N] [--max-bytes N] [--json]
            \\Experimental Phase 8/10: bounded logical agents with isolated workspaces and budgets.
            \\
        );
        return 0;
    }
    const cwd = std.process.currentPathAlloc(io, a) catch ".";
    const sub = args[0];
    if (std.mem.eql(u8, sub, "recover")) {
        var mgr = openAgentMgr(io, a, st, cwd, true) catch |e| return fail(io, a, @errorName(e));
        const rep = mgr.orphanReport();
        println(io, a, "{s}", .{JS.unicode(a, rep) catch "{}"});
        return 0;
    }
    var mgr = openAgentMgr(io, a, st, cwd, false) catch |e| return fail(io, a, @errorName(e));
    if (std.mem.eql(u8, sub, "list")) {
        const as_json = args.len > 1 and std.mem.eql(u8, args[1], "--json");
        if (as_json) {
            println(io, a, "{s}", .{JS.unicode(a, mgr.listJ()) catch "[]"});
        } else {
            for (mgr.records.items) |r| println(io, a, "{s}\t{s}\t{s}\t{s}", .{ r.id, @tagName(r.status), r.def.name, r.result_summary orelse r.error_text orelse r.task });
        }
        return 0;
    }
    if (std.mem.eql(u8, sub, "spawn")) {
        var def: []const u8 = "default";
        var task: []const u8 = "";
        var cwd_override: ?[]const u8 = null;
        var keep = false;
        var budget: ?agents.Budget = null;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--definition")) def = nextArg(args, &i) orelse return usageErr(io, a, "agents spawn: --definition needs a value");
            if (std.mem.eql(u8, args[i], "--task")) task = nextArg(args, &i) orelse return usageErr(io, a, "agents spawn: --task needs a value");
            if (std.mem.eql(u8, args[i], "--cwd")) cwd_override = nextArg(args, &i) orelse return usageErr(io, a, "agents spawn: --cwd needs a value");
            if (std.mem.eql(u8, args[i], "--keep-workspace")) keep = true;
            if (std.mem.eql(u8, args[i], "--budget")) {
                const v = nextArg(args, &i) orelse return usageErr(io, a, "agents spawn: --budget needs tokens");
                const tok = std.fmt.parseInt(i64, v, 10) catch return usageErr(io, a, "agents spawn: --budget must be an integer token count");
                budget = .{ .tokens = tok, .cost_usd = 2.0, .turns = 8, .tools = 100 };
            }
        }
        if (cwd_override) |c| {
            // Manager workspace base was fixed at open; allow explicit cwd by opening a manager there.
            mgr = openAgentMgr(io, a, st, c, false) catch |e| return fail(io, a, @errorName(e));
        }
        switch (mgr.spawn(null, def, task, .{ .keep_workspace = keep, .budget = budget })) {
            .ok => |id| {
                mgr.save() catch {};
                println(io, a, "{s}", .{JS.unicode(a, mgr.recordJ(mgr.find(id).?)) catch "{}"});
                return 0;
            },
            .err => |m| return fail(io, a, m),
        }
    }
    if (std.mem.eql(u8, sub, "resume")) {
        if (args.len < 2) return usageErr(io, a, "agents resume needs an id");
        var policy: agents.ResumePolicy = .never;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--policy")) {
                const v = nextArg(args, &i) orelse return usageErr(io, a, "agents resume: --policy needs a value");
                policy = agents.ResumePolicy.parse(v) orelse return usageErr(io, a, "agents resume: --policy must be never or retry_interrupted");
            }
        }
        switch (mgr.resumeWithPolicy(args[1], policy)) {
            .ok => {},
            .err => |m| return fail(io, a, m),
        }
        mgr.save() catch {};
        const rec = mgr.find(args[1]) orelse return fail(io, a, "agent not found");
        println(io, a, "{s}", .{JS.unicode(a, mgr.recordJ(rec)) catch "{}"});
        return 0;
    }
    if (std.mem.eql(u8, sub, "cleanup")) {
        var as_json = false;
        var orphans = false;
        var id: ?[]const u8 = null;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--json")) as_json = true;
            if (std.mem.eql(u8, args[i], "--orphans")) orphans = true;
            if (!std.mem.startsWith(u8, args[i], "--")) id = args[i];
        }
        if (orphans or id == null) {
            const rep = mgr.cleanupOrphans();
            println(io, a, "{s}", .{JS.unicode(a, rep) catch "{}"});
            return 0;
        }
        switch (mgr.cleanupRecord(id.?)) {
            .ok => |rec| {
                if (as_json) println(io, a, "{s}", .{JS.unicode(a, rec) catch "{}"}) else println(io, a, "agent {s}: workspace cleaned", .{id.?});
                return 0;
            },
            .err => |m| return fail(io, a, m),
        }
    }
    if (std.mem.eql(u8, sub, "gc")) {
        var policy = agents.GcPolicy{};
        var as_json = false;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--dry-run")) policy.dry_run = true;
            if (std.mem.eql(u8, args[i], "--json")) as_json = true;
            if (std.mem.eql(u8, args[i], "--days")) {
                const v = nextArg(args, &i) orelse return usageErr(io, a, "agents gc: --days needs a number");
                policy.retain_days = std.fmt.parseFloat(f64, v) catch return usageErr(io, a, "agents gc: --days must be a number");
                if (policy.retain_days < 0 or !std.math.isFinite(policy.retain_days)) return usageErr(io, a, "agents gc: --days must be finite and non-negative");
            }
            if (std.mem.eql(u8, args[i], "--keep")) {
                const v = nextArg(args, &i) orelse return usageErr(io, a, "agents gc: --keep needs a number");
                policy.keep_latest = std.fmt.parseInt(usize, v, 10) catch return usageErr(io, a, "agents gc: --keep must be an integer");
            }
            if (std.mem.eql(u8, args[i], "--max-bytes")) {
                const v = nextArg(args, &i) orelse return usageErr(io, a, "agents gc: --max-bytes needs a number");
                policy.max_bytes = std.fmt.parseInt(u64, v, 10) catch return usageErr(io, a, "agents gc: --max-bytes must be an integer");
            }
        }
        const rep = mgr.gc(policy);
        if (as_json) println(io, a, "{s}", .{JS.unicode(a, rep) catch "{}"}) else println(io, a, "agents gc: removed={d}, bytes_freed={d}, unknown_directories={d}, dry_run={s}", .{ if (JS.get(rep, "removed")) |x| x.array.items.len else 0, JS.intField(rep, "bytes_freed"), if (JS.get(rep, "unknown_directories")) |x| x.array.items.len else 0, if (JS.truthy(JS.get(rep, "dry_run") orelse .null)) "true" else "false" });
        return 0;
    }
    if (args.len < 2) return usageErr(io, a, "agents subcommand needs an id");
    const id = args[1];
    if (std.mem.eql(u8, sub, "status")) {
        const rec = mgr.find(id) orelse return fail(io, a, "agent not found");
        println(io, a, "{s}", .{JS.unicode(a, mgr.recordJ(rec)) catch "{}"});
        return 0;
    }
    if (std.mem.eql(u8, sub, "cancel")) {
        if (mgr.find(id) == null) return fail(io, a, "agent not found");
        _ = mgr.cancel(id);
        mgr.save() catch {};
        println(io, a, "{s}", .{JS.unicode(a, mgr.recordJ(mgr.find(id).?)) catch "{}"});
        return 0;
    }
    if (std.mem.eql(u8, sub, "run")) {
        if (mgr.find(id) == null) return fail(io, a, "agent not found");
        const ex = agents.realExecutor(&mgr);
        _ = mgr.runToCompletion(id, ex, 50);
        mgr.save() catch {};
        const rec = mgr.find(id) orelse return fail(io, a, "agent not found");
        println(io, a, "{s}", .{JS.unicode(a, mgr.recordJ(rec)) catch "{}"});
        return if (rec.status == .completed) 0 else 1;
    }
    return usageErr(io, a, "unknown agents subcommand");
}

// ---- sdk / stdio JSON-RPC ----------------------------------------------------------------------------------- //

pub fn runSdk(io: Io, a: Allocator, args: []const []const u8) i32 {
    if (args.len > 0 and (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h"))) {
        out(io,
            \\usage: tokencode sdk [--stdio]
            \\Reads newline-delimited JSON-RPC 2.0 requests on stdin and writes responses on stdout.
            \\Methods: initialize, capabilities, session.*, tools.list, models.list, agent.*, race.*, workflow.*, shutdown.
            \\
        );
        return 0;
    }
    return sdk.runStdio(io, a);
}

// ---- permissions / approvals ------------------------------------------------------------------------------- //

pub fn runPermissions(io: Io, a: Allocator, args: []const []const u8) i32 {
    if (args.len > 0 and (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h"))) {
        out(io,
            \\usage: tokencode permissions [--session DIR] [--agent NAME] [--tool TOOL] [--json]
            \\Show the effective permission profile, policy source, confinement, and optional tool decision.
            \\
        );
        return 0;
    }
    var session_dir: ?[]const u8 = null;
    var agent_name: []const u8 = "default";
    var tool: ?[]const u8 = null;
    var as_json = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--session")) {
            session_dir = nextArg(args, &i) orelse return usageErr(io, a, "permissions: --session needs a directory");
        } else if (std.mem.eql(u8, args[i], "--agent")) {
            agent_name = nextArg(args, &i) orelse return usageErr(io, a, "permissions: --agent needs a name");
        } else if (std.mem.eql(u8, args[i], "--tool")) {
            tool = nextArg(args, &i) orelse return usageErr(io, a, "permissions: --tool needs a name");
        } else if (std.mem.eql(u8, args[i], "--json")) {
            as_json = true;
        } else return usageErr(io, a, "permissions: unrecognized argument");
    }
    const st = settings.loadSettings(io, a);
    var cfg: J = permissions.globalConfigView(a, st);
    if (session_dir) |dir| {
        const p = std.fs.path.join(a, &.{ dir, "config.json" }) catch return fail(io, a, "out of memory");
        cfg = fsutil.readJson(io, a, p) orelse return fail(io, a, "cannot read session config.json");
    }
    var diag = permissions.diagnosticsJ(io, a, cfg, agent_name, .{});
    if (tool) |name| {
        const eff = permissions.loadEffective(io, a, cfg, agent_name, .{});
        JS.putStr(a, &diag, "tool", name) catch {};
        JS.putStr(a, &diag, "decision", eff.policy.evaluate(a, name).name()) catch {};
    }
    if (as_json) {
        println(io, a, "{s}", .{JS.unicode(a, diag) catch "{}"});
        return 0;
    }
    const counts = JS.get(diag, "rule_counts") orelse JS.obj();
    const conf = JS.get(diag, "confinement") orelse JS.obj();
    const appr = JS.get(diag, "approval") orelse JS.obj();
    println(io, a, "Profile: {s} (default={s})", .{ JS.string(diag, "profile") orelse "?", JS.string(diag, "default") orelse "?" });
    println(io, a, "Policy source: {s} (agent {s})", .{ JS.string(diag, "policy_source") orelse "?", JS.string(diag, "agent") orelse "?" });
    println(io, a, "Rules: allow={d} ask={d} deny={d} (valid={s})", .{ JS.intField(counts, "allow"), JS.intField(counts, "ask"), JS.intField(counts, "deny"), if (JS.truthy(JS.get(diag, "valid") orelse .null)) "yes" else "no" });
    println(io, a, "Approvals: broker={s} timeout={d}s", .{ JS.string(appr, "broker") orelse "?", JS.intField(appr, "timeout_s") });
    println(io, a, "Confinement: profile={s} confinement={s} available={s}", .{ JS.string(conf, "profile") orelse "?", JS.string(conf, "confinement") orelse "?", if (JS.truthy(JS.get(conf, "available") orelse .null)) "yes" else "no" });
    if (tool) |name| println(io, a, "Tool {s}: {s}", .{ name, JS.string(diag, "decision") orelse "?" });
    return 0;
}

pub fn runApprovals(io: Io, a: Allocator, args: []const []const u8) i32 {
    if (args.len == 0 or std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) {
        out(io,
            \\usage: tokencode approvals list [--session ID] [--status STATE] [--json]
            \\       tokencode approvals show ID [--json]
            \\       tokencode approvals approve ID [--reason TEXT]
            \\       tokencode approvals deny ID [--reason TEXT]
            \\       tokencode approvals cancel ID [--reason TEXT]
            \\List and resolve pending permission approvals (file broker).
            \\
        );
        return 0;
    }
    const sub = args[0];
    if (std.mem.eql(u8, sub, "list")) {
        var sess: []const u8 = "";
        var status: []const u8 = "";
        var as_json = false;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--session")) sess = nextArg(args, &i) orelse return usageErr(io, a, "approvals list: --session needs a value") else if (std.mem.eql(u8, args[i], "--status")) status = nextArg(args, &i) orelse return usageErr(io, a, "approvals list: --status needs a value") else if (std.mem.eql(u8, args[i], "--json")) as_json = true else return usageErr(io, a, "approvals list: unrecognized argument");
        }
        const list = permissions.listApprovals(io, a, sess, status);
        if (as_json) {
            var o = JS.obj();
            JS.put(a, &o, "approvals", permissions.approvalsListJ(a, list)) catch {};
            println(io, a, "{s}", .{JS.unicode(a, o) catch "{}"});
            return 0;
        }
        if (list.len == 0) {
            println(io, a, "No approvals.", .{});
            return 0;
        }
        for (list) |ap| println(io, a, "{s}\t{s}\t{s}\t{s}\t{s}\t{s}", .{ ap.id, ap.state.name(), ap.session, ap.agent, ap.tool, ap.preview });
        return 0;
    }
    if (args.len < 2) return usageErr(io, a, "approvals subcommand needs an id");
    const id = args[1];
    if (std.mem.eql(u8, sub, "show")) {
        const ap = permissions.getApproval(io, a, id) orelse return fail(io, a, "approval not found");
        const one = [_]permissions.Approval{ap};
        const arr = permissions.approvalsListJ(a, &one);
        const dto = if (arr.array.items.len > 0) arr.array.items[0] else JS.obj();
        if (args.len > 2 and std.mem.eql(u8, args[2], "--json")) println(io, a, "{s}", .{JS.unicode(a, dto) catch "{}"}) else println(io, a, "{s}", .{JS.unicode(a, dto) catch "{}"});
        return 0;
    }
    var target: permissions.ApprovalState = .canceled;
    if (std.mem.eql(u8, sub, "approve")) target = .approved else if (std.mem.eql(u8, sub, "deny")) target = .denied else if (std.mem.eql(u8, sub, "cancel")) target = .canceled else return usageErr(io, a, "unknown approvals subcommand");
    var reason: []const u8 = "";
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--reason")) reason = nextArg(args, &i) orelse return usageErr(io, a, "approvals: --reason needs text") else return usageErr(io, a, "approvals: unrecognized argument");
    }
    switch (permissions.decideApproval(io, a, id, target, "cli", reason)) {
        .ok => |ap| {
            println(io, a, "{s}\t{s}\t{s}", .{ ap.id, ap.state.name(), ap.tool });
            return 0;
        },
        .err => |m| return fail(io, a, m),
    }
}
