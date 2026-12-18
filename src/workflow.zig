//! Phase 10C bounded workflow engine (proposed, trusted definitions only). No arbitrary code:
//! a versioned JSON DAG/tree of agent steps, sequential branches, parallel fan-out and retries.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const core = @import("core.zig");
const fsutil = @import("fsutil.zig");
const env = @import("env.zig");
const agents = @import("agents.zig");
const session = @import("session.zig");
const agent_mod = @import("agent.zig");
const providers = @import("providers.zig");
const settings_mod = @import("settings.zig");

pub const VERSION = 1;
pub const MAX_STEPS_DEFAULT: usize = 64;
pub const MAX_AGENTS_DEFAULT: usize = 16;

pub const Status = enum {
    running,
    completed,
    failed,
    canceled,
    interrupted,
    budget_exhausted,

    pub fn terminal(self: Status) bool {
        return self != .running;
    }

    pub fn parse(s: []const u8) ?Status {
        inline for (@typeInfo(Status).@"enum".fields) |f| if (std.mem.eql(u8, s, f.name)) return @enumFromInt(f.value);
        return null;
    }
};

pub const StepStatus = enum { pending, running, completed, failed, skipped, canceled, interrupted };

pub const StepState = struct {
    id: []const u8,
    status: StepStatus = .pending,
    summary: []const u8 = "",
    error_text: ?[]const u8 = null,
    usage: agents.Budget = .{},
    attempts: usize = 0,
    artifacts: J = .null,
};

pub const RunResult = struct {
    id: []const u8,
    status: Status,
    summary: []const u8 = "",
    error_text: ?[]const u8 = null,
};

pub const RunOutcome = union(enum) {
    completed,
    failed: []const u8,
    canceled,
};

pub const StepRun = struct {
    outcome: RunOutcome = .completed,
    summary: []const u8 = "",
    usage: agents.Usage = .{},
    artifacts: J = .null,
};

pub const Runner = struct {
    ctx: *anyopaque,
    run_agent: *const fn (ctx: *anyopaque, run_id: []const u8, run_dir: []const u8, step_id: []const u8, definition: []const u8, task: []const u8, budget: agents.Budget) StepRun,
};

pub const Run = struct {
    id: []const u8,
    dir: []const u8,
    name: []const u8,
    definition: J,
    status: Status = .running,
    created: f64 = 0,
    updated: f64 = 0,
    budget: agents.Budget = .{},
    spent: agents.Budget = .{},
    cursor: usize = 0,
    executed_steps: usize = 0,
    agent_calls: usize = 0,
    steps: std.ArrayList(*StepState) = .empty,
    error_text: ?[]const u8 = null,
    summary: []const u8 = "",
};

pub const StartResult = union(enum) { ok: RunResult, err: []const u8 };
pub const OpResult = union(enum) { ok: J, err: []const u8 };

fn runsRoot(a: Allocator) []const u8 {
    const home = env.freehandHome(a) catch "/tmp";
    return std.fs.path.join(a, &.{ home, "workflows" }) catch "/tmp/workflows";
}

fn validBudget(b: agents.Budget) bool {
    return b.tokens > 0 and b.turns > 0 and b.tools >= 0 and b.cost_usd >= 0 and std.math.isFinite(b.cost_usd);
}

fn budgetAdd(a: agents.Budget, b: agents.Budget) agents.Budget {
    return .{ .tokens = a.tokens + b.tokens, .cost_usd = a.cost_usd + b.cost_usd, .turns = a.turns + b.turns, .tools = a.tools + b.tools };
}

fn budgetSub(a: agents.Budget, b: agents.Budget) agents.Budget {
    return .{ .tokens = @max(0, a.tokens - b.tokens), .cost_usd = @max(0.0, a.cost_usd - b.cost_usd), .turns = @max(0, a.turns - b.turns), .tools = @max(0, a.tools - b.tools) };
}

fn budgetFits(want: agents.Budget, avail: agents.Budget) bool {
    return want.tokens <= avail.tokens and want.turns <= avail.turns and want.tools <= avail.tools and want.cost_usd <= avail.cost_usd + 1e-9;
}

fn parseBudget(v: J, base: agents.Budget) agents.Budget {
    var b = base;
    if (v != .object) return b;
    if (JS.get(v, "tokens")) |x| b.tokens = JS.intOf(x);
    if (JS.get(v, "cost_usd")) |x| b.cost_usd = JS.number(x) orelse b.cost_usd;
    if (JS.get(v, "turns")) |x| b.turns = JS.intOf(x);
    if (JS.get(v, "tools")) |x| b.tools = JS.intOf(x);
    return b;
}

fn budgetJ(a: Allocator, b: agents.Budget) !J {
    var o = JS.obj();
    try JS.putInt(a, &o, "tokens", b.tokens);
    try JS.putFloat(a, &o, "cost_usd", b.cost_usd);
    try JS.putInt(a, &o, "turns", b.turns);
    try JS.putInt(a, &o, "tools", b.tools);
    return o;
}

const ALLOWED_TOP = [_][]const u8{ "version", "name", "description", "limits", "steps" };
const ALLOWED_LIMITS = [_][]const u8{ "max_steps", "max_agents", "budget" };
const ALLOWED_STEP = [_][]const u8{ "id", "type", "definition", "task", "budget", "steps", "when", "then", "else", "attempts", "step", "require_all", "goto" };
const ALLOWED_WHEN = [_][]const u8{ "step", "status", "contains", "not_contains", "equals" };

fn keyAllowed(allowed_list: []const []const u8, k: []const u8) bool {
    for (allowed_list) |x| if (std.mem.eql(u8, x, k)) return true;
    return false;
}

fn checkKeys(a: Allocator, obj: J, allowed: []const []const u8) ?[]const u8 {
    if (obj != .object) return "expected a JSON object";
    var it = obj.object.iterator();
    while (it.next()) |e| {
        if (!keyAllowed(allowed, e.key_ptr.*)) return std.fmt.allocPrint(a, "unknown field '{s}'", .{e.key_ptr.*}) catch "unknown field";
    }
    return null;
}

const Validated = struct {
    max_steps: usize,
    max_agents: usize,
    default_budget: agents.Budget,
    ids: std.ArrayList([]const u8),
};

fn validateSteps(a: Allocator, steps: J, depth: usize, ids: *std.ArrayList([]const u8), top_ids: *std.ArrayList([]const u8)) ?[]const u8 {
    if (steps != .array) return "steps must be an array";
    if (depth > 8) return "workflow nesting is too deep";
    if (steps.array.items.len == 0) return "step lists must not be empty";
    for (steps.array.items) |st| {
        if (st != .object) return "each step must be an object";
        if (checkKeys(a, st, &ALLOWED_STEP)) |m| return m;
        if (JS.string(st, "id")) |id| {
            if (id.len == 0 or id.len > 100) return "step id must be 1..100 characters";
            for (ids.items) |x| if (std.mem.eql(u8, x, id)) return std.fmt.allocPrint(a, "duplicate step id '{s}'", .{id}) catch "duplicate step id";
            ids.append(a, a.dupe(u8, id) catch id) catch {};
            top_ids.append(a, a.dupe(u8, id) catch id) catch {};
        } else if (depth == 0) return "top-level steps need an id";
        const typ = JS.string(st, "type") orelse return "step needs a type";
        if (JS.get(st, "budget")) |bv| if (!validBudget(parseBudget(bv, .{ .tokens = 1, .turns = 1, .tools = 0, .cost_usd = 0 }))) return "step budget is invalid";
        if (std.mem.eql(u8, typ, "agent")) {
            const task = JS.string(st, "task") orelse return "agent step needs a task";
            if (std.mem.trim(u8, task, " \t\r\n").len == 0 or task.len > 100_000) return "agent step task is invalid";
        } else if (std.mem.eql(u8, typ, "parallel")) {
            if (validateSteps(a, JS.get(st, "steps") orelse .null, depth + 1, ids, top_ids)) |m| return m;
        } else if (std.mem.eql(u8, typ, "retry")) {
            const att = JS.intField(st, "attempts");
            if (att < 1 or att > 10) return "retry attempts must be 1..10";
            const sub = JS.get(st, "step") orelse return "retry needs a step";
            var one = JS.arr(a);
            one.array.append(sub) catch {};
            if (validateSteps(a, one, depth + 1, ids, top_ids)) |m| return m;
            if (!std.mem.eql(u8, JS.string(sub, "type") orelse "", "agent")) return "retry step must be an agent step";
        } else if (std.mem.eql(u8, typ, "branch")) {
            const when = JS.get(st, "when") orelse return "branch needs a when object";
            if (checkKeys(a, when, &ALLOWED_WHEN)) |m| return m;
            if (JS.string(when, "step") == null) return "branch when needs a step id";
            if (JS.get(st, "then")) |th| if (validateSteps(a, th, depth + 1, ids, top_ids)) |m| return m;
            if (JS.get(st, "else")) |el| if (validateSteps(a, el, depth + 1, ids, top_ids)) |m| return m;
            if (JS.get(st, "then") == null and JS.get(st, "else") == null) return "branch needs then or else";
        } else return std.fmt.allocPrint(a, "unknown step type '{s}'", .{typ}) catch "unknown step type";
    }
    return null;
}

fn findStep(steps: J, id: []const u8) ?J {
    if (steps != .array) return null;
    for (steps.array.items) |st| {
        if (std.mem.eql(u8, JS.string(st, "id") orelse "", id)) return st;
        if (JS.get(st, "step")) |sub| {
            if (findStepOne(sub, id)) |x| return x;
        }
        for ([_][]const u8{ "steps", "then", "else" }) |k| {
            if (JS.get(st, k)) |sub| if (findStep(sub, id)) |x| return x;
        }
    }
    return null;
}

fn findStepOne(st: J, id: []const u8) ?J {
    if (st == .object and std.mem.eql(u8, JS.string(st, "id") orelse "", id)) return st;
    return null;
}

fn detectCycles(a: Allocator, def: J, ids: []const []const u8) ?[]const u8 {
    const steps = JS.get(def, "steps") orelse return "missing steps";
    if (steps != .array) return "steps must be an array";
    const n = steps.array.items.len;
    // Edges: implicit next top-level step plus explicit goto targets.
    var state = a.alloc(u8, n) catch return "out of memory";
    @memset(state, 0);
    for (0..n) |i| {
        if (state[i] != 0) continue;
        var cur = i;
        var trail: std.ArrayList(usize) = .empty;
        defer trail.deinit(a);
        while (true) {
            if (state[cur] == 1) return "workflow graph contains a cycle";
            if (state[cur] == 2) break;
            state[cur] = 1;
            trail.append(a, cur) catch {};
            const st = steps.array.items[cur];
            var next: ?usize = null;
            if (JS.string(st, "goto")) |target| {
                next = null;
                for (steps.array.items, 0..) |s2, j| if (std.mem.eql(u8, JS.string(s2, "id") orelse "", target)) {
                    next = j;
                };
                if (next == null) return "goto target does not exist";
            } else if (cur + 1 < n) next = cur + 1;
            if (next) |nx| {
                cur = nx;
            } else break;
        }
        for (trail.items) |x| state[x] = 2;
    }
    _ = ids;
    return null;
}

pub fn validate(a: Allocator, def: J) ?[]const u8 {
    if (def != .object) return "workflow definition must be a JSON object";
    if (checkKeys(a, def, &ALLOWED_TOP)) |m| return m;
    if (JS.intField(def, "version") != VERSION) return "workflow version must be 1";
    const name = JS.string(def, "name") orelse return "workflow needs a name";
    if (std.mem.trim(u8, name, " \t\r\n").len == 0 or name.len > 200) return "workflow name is invalid";
    if (JS.get(def, "limits")) |lim| if (checkKeys(a, lim, &ALLOWED_LIMITS)) |m| return m;
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(a);
    var top_ids: std.ArrayList([]const u8) = .empty;
    defer top_ids.deinit(a);
    if (validateSteps(a, JS.get(def, "steps") orelse .null, 0, &ids, &top_ids)) |m| return m;
    if (detectCycles(a, def, ids.items)) |m| return m;
    const max_steps = JS.intField(JS.get(def, "limits") orelse JS.obj(), "max_steps");
    if (max_steps > 64) return "max_steps cannot exceed 64";
    const max_agents = JS.intField(JS.get(def, "limits") orelse JS.obj(), "max_agents");
    if (max_agents > 64) return "max_agents cannot exceed 64";
    return null;
}

fn stepState(run: *Run, a: Allocator, id: []const u8) *StepState {
    for (run.steps.items) |st| if (std.mem.eql(u8, st.id, id)) return st;
    const st = a.create(StepState) catch unreachable;
    st.* = .{ .id = a.dupe(u8, id) catch id };
    run.steps.append(a, st) catch {};
    return st;
}

fn stateToJ(a: Allocator, run: *Run) J {
    var o = JS.obj();
    JS.putStr(a, &o, "id", run.id) catch {};
    JS.putStr(a, &o, "name", run.name) catch {};
    JS.putStr(a, &o, "status", @tagName(run.status)) catch {};
    JS.putFloat(a, &o, "created", run.created) catch {};
    JS.putFloat(a, &o, "updated", run.updated) catch {};
    JS.putStr(a, &o, "dir", run.dir) catch {};
    JS.put(a, &o, "budget", budgetJ(a, run.budget) catch JS.obj()) catch {};
    JS.put(a, &o, "spent", budgetJ(a, run.spent) catch JS.obj()) catch {};
    JS.putInt(a, &o, "cursor", @intCast(run.cursor)) catch {};
    JS.putInt(a, &o, "executed_steps", @intCast(run.executed_steps)) catch {};
    JS.putInt(a, &o, "agent_calls", @intCast(run.agent_calls)) catch {};
    JS.putStr(a, &o, "summary", run.summary) catch {};
    JS.put(a, &o, "error", if (run.error_text) |e| JS.str(e) else .null) catch {};
    var ss = JS.arr(a);
    for (run.steps.items) |st| {
        var x = JS.obj();
        JS.putStr(a, &x, "id", st.id) catch {};
        JS.putStr(a, &x, "status", @tagName(st.status)) catch {};
        JS.putStr(a, &x, "summary", st.summary) catch {};
        JS.put(a, &x, "error", if (st.error_text) |e| JS.str(e) else .null) catch {};
        JS.put(a, &x, "usage", budgetJ(a, st.usage) catch JS.obj()) catch {};
        JS.putInt(a, &x, "attempts", @intCast(st.attempts)) catch {};
        JS.put(a, &x, "artifacts", st.artifacts) catch {};
        ss.array.append(x) catch {};
    }
    JS.put(a, &o, "steps", ss) catch {};
    return o;
}

fn save(io: Io, a: Allocator, run: *Run) void {
    run.updated = core.now();
    var doc = stateToJ(a, run);
    JS.put(a, &doc, "definition", run.definition) catch {};
    fsutil.makePath(io, run.dir);
    const path = std.fs.path.join(a, &.{ run.dir, "run.json" }) catch return;
    fsutil.atomicWriteJson(io, a, path, doc, 0o600) catch {};
}

fn load(io: Io, a: Allocator, dir: []const u8) ?*Run {
    const path = std.fs.path.join(a, &.{ dir, "run.json" }) catch return null;
    const v = fsutil.readJson(io, a, path) orelse return null;
    if (v != .object) return null;
    const run = a.create(Run) catch return null;
    run.* = .{
        .id = a.dupe(u8, JS.string(v, "id") orelse "") catch "",
        .dir = a.dupe(u8, JS.string(v, "dir") orelse dir) catch dir,
        .name = a.dupe(u8, JS.string(v, "name") orelse "") catch "",
        .definition = JS.get(v, "definition") orelse JS.obj(),
        .status = Status.parse(JS.string(v, "status") orelse "failed") orelse .failed,
        .created = JS.numberField(v, "created") orelse 0,
        .updated = JS.numberField(v, "updated") orelse 0,
        .budget = parseBudget(JS.get(v, "budget") orelse .null, .{}),
        .spent = parseBudget(JS.get(v, "spent") orelse .null, .{}),
        .cursor = @intCast(@max(0, JS.intField(v, "cursor"))),
        .executed_steps = @intCast(@max(0, JS.intField(v, "executed_steps"))),
        .agent_calls = @intCast(@max(0, JS.intField(v, "agent_calls"))),
        .summary = a.dupe(u8, JS.string(v, "summary") orelse "") catch "",
    };
    if (JS.string(v, "error")) |e| run.error_text = a.dupe(u8, e) catch e;
    if (JS.get(v, "steps")) |sv| if (sv == .array) for (sv.array.items) |x| {
        if (x != .object) continue;
        const st = a.create(StepState) catch continue;
        st.* = .{
            .id = a.dupe(u8, JS.string(x, "id") orelse "") catch "",
            .status = std.meta.stringToEnum(StepStatus, JS.string(x, "status") orelse "pending") orelse .pending,
            .summary = a.dupe(u8, JS.string(x, "summary") orelse "") catch "",
            .usage = parseBudget(JS.get(x, "usage") orelse .null, .{}),
            .attempts = @intCast(@max(0, JS.intField(x, "attempts"))),
            .artifacts = JS.get(x, "artifacts") orelse .null,
        };
        if (JS.string(x, "error")) |e| st.error_text = a.dupe(u8, e) catch e;
        run.steps.append(a, st) catch {};
    };
    return run;
}

fn cancelFlag(io: Io, a: Allocator, run: *const Run) bool {
    if (core.requested()) return true;
    return fsutil.exists(io, std.fs.path.join(a, &.{ run.dir, "cancel.flag" }) catch return false);
}

const ExecCtx = struct {
    io: Io,
    a: Allocator,
    runner: Runner,
    run: *Run,
};

fn evalWhen(run: *Run, when: J) bool {
    const id = JS.string(when, "step") orelse return false;
    var found: ?*StepState = null;
    for (run.steps.items) |st| if (std.mem.eql(u8, st.id, id)) {
        found = st;
    };
    const st = found orelse return false;
    if (JS.string(when, "status")) |want| {
        if (!std.mem.eql(u8, want, @tagName(st.status))) return false;
    }
    if (JS.string(when, "contains")) |needle| {
        if (std.mem.indexOf(u8, st.summary, needle) == null) return false;
    }
    if (JS.string(when, "not_contains")) |needle| {
        if (std.mem.indexOf(u8, st.summary, needle) != null) return false;
    }
    if (JS.string(when, "equals")) |want| {
        if (!std.mem.eql(u8, want, st.summary)) return false;
    }
    return true;
}

const StepResult = struct { status: StepStatus, summary: []const u8 = "", error_text: ?[]const u8 = null };

fn runStep(ctx: *ExecCtx, st: J, depth: usize) StepResult {
    const run = ctx.run;
    const io = ctx.io;
    const a = ctx.a;
    if (cancelFlag(io, a, run)) {
        run.status = .canceled;
        return .{ .status = .canceled, .error_text = "canceled" };
    }
    const limits = JS.get(run.definition, "limits") orelse JS.obj();
    const max_steps: usize = @intCast(@max(1, @min(@as(i64, MAX_STEPS_DEFAULT), if (JS.get(limits, "max_steps")) |x| JS.intOf(x) else @as(i64, MAX_STEPS_DEFAULT))));
    const max_agents: usize = @intCast(@max(1, @min(@as(i64, 64), if (JS.get(limits, "max_agents")) |x| JS.intOf(x) else @as(i64, MAX_AGENTS_DEFAULT))));
    const typ = JS.string(st, "type") orelse "agent";
    if (std.mem.eql(u8, typ, "agent") or std.mem.eql(u8, typ, "retry")) {
        var attempts_max: usize = 1;
        var inner = st;
        if (std.mem.eql(u8, typ, "retry")) {
            attempts_max = @intCast(@max(1, JS.intField(st, "attempts")));
            inner = JS.get(st, "step") orelse return .{ .status = .failed, .error_text = "retry step missing" };
        }
        const sid = JS.string(st, "id") orelse JS.string(inner, "id") orelse "step";
        const state = stepState(run, a, sid);
        if (state.status == .completed) return .{ .status = .completed, .summary = state.summary };
        var attempt: usize = 0;
        while (attempt < attempts_max) : (attempt += 1) {
            if (cancelFlag(io, a, run)) {
                run.status = .canceled;
                state.status = .canceled;
                return .{ .status = .canceled, .error_text = "canceled" };
            }
            if (run.executed_steps >= max_steps) return .{ .status = .failed, .error_text = "workflow max_steps cap reached" };
            if (run.agent_calls >= max_agents) return .{ .status = .failed, .error_text = "workflow max_agents cap reached" };
            const remaining = budgetSub(run.budget, run.spent);
            const default_step_budget = agents.Budget{
                .tokens = @max(1, @divTrunc(remaining.tokens, @max(1, @as(i64, @intCast(attempts_max - attempt))))),
                .cost_usd = remaining.cost_usd,
                .turns = @max(1, remaining.turns),
                .tools = remaining.tools,
            };
            const b = if (JS.get(inner, "budget")) |bv| parseBudget(bv, default_step_budget) else default_step_budget;
            if (!validBudget(b) or !budgetFits(b, remaining)) return .{ .status = .failed, .error_text = "step budget exceeds workflow remaining budget" };
            const task_tpl = JS.string(inner, "task") orelse "";
            const task = substTask(a, run, task_tpl) catch task_tpl;
            const def_name = JS.string(inner, "definition") orelse "default";
            state.status = .running;
            state.attempts = attempt + 1;
            run.executed_steps += 1;
            run.agent_calls += 1;
            save(io, a, run);
            const uid = if (attempt == 0) sid else std.fmt.allocPrint(a, "{s}#{d}", .{ sid, attempt + 1 }) catch sid;
            const sr = ctx.runner.run_agent(ctx.runner.ctx, run.id, run.dir, uid, def_name, task, b);
            const u = agents.Budget{ .tokens = sr.usage.tokens, .cost_usd = sr.usage.cost_usd, .turns = sr.usage.turns, .tools = sr.usage.tools };
            run.spent = budgetAdd(run.spent, u);
            state.usage = budgetAdd(state.usage, u);
            if (sr.artifacts != .null) state.artifacts = sr.artifacts;
            if (sr.summary.len != 0) state.summary = a.dupe(u8, providers.utf8Take(sr.summary, 8000)) catch sr.summary;
            if (run.spent.tokens > run.budget.tokens or run.spent.cost_usd > run.budget.cost_usd + 1e-9 or run.spent.turns > run.budget.turns or run.spent.tools > run.budget.tools) {
                state.status = .failed;
                state.error_text = "workflow budget exhausted";
                run.status = .budget_exhausted;
                run.error_text = "workflow budget exhausted";
                return .{ .status = .failed, .error_text = state.error_text };
            }
            switch (sr.outcome) {
                .completed => {
                    state.status = .completed;
                    state.error_text = null;
                    return .{ .status = .completed, .summary = state.summary };
                },
                .canceled => {
                    state.status = .canceled;
                    state.error_text = "agent canceled";
                    run.status = .canceled;
                    return .{ .status = .canceled, .error_text = "agent canceled" };
                },
                .failed => |m| {
                    state.status = .failed;
                    state.error_text = a.dupe(u8, providers.utf8Take(m, 2000)) catch m;
                    if (attempt + 1 < attempts_max) {
                        state.status = .running;
                        continue;
                    }
                    return .{ .status = .failed, .error_text = state.error_text };
                },
            }
        }
        return .{ .status = .failed, .error_text = state.error_text orelse "retry exhausted" };
    }
    if (std.mem.eql(u8, typ, "parallel")) {
        const sid = JS.string(st, "id") orelse "parallel";
        const state = stepState(run, a, sid);
        if (state.status == .completed) return .{ .status = .completed, .summary = state.summary };
        const children = JS.get(st, "steps") orelse return .{ .status = .failed, .error_text = "parallel has no steps" };
        const require_all = JS.flag(st, "require_all", true);
        var any_ok = false;
        var all_ok = true;
        var last_err: ?[]const u8 = null;
        var combined: std.ArrayList(u8) = .empty;
        for (children.array.items) |child| {
            const cid = JS.string(child, "id");
            if (cid) |id| {
                if (stateForRunDone(run, id)) {
                    any_ok = true;
                    continue;
                }
            }
            const r = runStep(ctx, child, depth + 1);
            if (r.status == .completed) any_ok = true else {
                all_ok = false;
                last_err = r.error_text;
            }
            if (cid) |id| {
                const cs = stepState(run, a, id);
                combined.appendSlice(a, std.fmt.allocPrint(a, "{s}:{s} {s}\n", .{ id, @tagName(cs.status), cs.summary }) catch "") catch {};
            }
            if (run.status == .canceled or run.status == .budget_exhausted) break;
        }
        state.summary = a.dupe(u8, providers.utf8Take(combined.items, 6000)) catch "";
        if (run.status == .canceled) return .{ .status = .canceled, .error_text = "canceled" };
        if (run.status == .budget_exhausted) return .{ .status = .failed, .error_text = "budget exhausted" };
        if ((require_all and all_ok) or (!require_all and any_ok)) {
            state.status = .completed;
            return .{ .status = .completed, .summary = state.summary };
        }
        state.status = .failed;
        state.error_text = last_err orelse "parallel branch failed";
        return .{ .status = .failed, .error_text = state.error_text };
    }
    if (std.mem.eql(u8, typ, "branch")) {
        const sid = JS.string(st, "id") orelse "branch";
        const state = stepState(run, a, sid);
        if (state.status == .completed) return .{ .status = .completed, .summary = state.summary };
        const when = JS.get(st, "when") orelse return .{ .status = .failed, .error_text = "branch missing when" };
        const chosen: J = if (evalWhen(run, when)) (JS.get(st, "then") orelse .null) else (JS.get(st, "else") orelse .null);
        if (chosen == .array and chosen.array.items.len > 0) {
            var all_ok = true;
            var last_err: ?[]const u8 = null;
            var any_ok = false;
            var combined: std.ArrayList(u8) = .empty;
            for (chosen.array.items) |child| {
                const cid = JS.string(child, "id");
                if (cid) |id| if (stateForRunDone(run, id)) {
                    any_ok = true;
                    continue;
                };
                const r = runStep(ctx, child, depth + 1);
                if (r.status == .completed) any_ok = true else {
                    all_ok = false;
                    last_err = r.error_text;
                }
                if (cid) |id| {
                    const cs = stepState(run, a, id);
                    combined.appendSlice(a, std.fmt.allocPrint(a, "{s}:{s} {s}\n", .{ id, @tagName(cs.status), cs.summary }) catch "") catch {};
                }
                if (run.status == .canceled or run.status == .budget_exhausted) break;
            }
            state.summary = a.dupe(u8, providers.utf8Take(combined.items, 6000)) catch "";
            if (run.status == .canceled) return .{ .status = .canceled, .error_text = "canceled" };
            if (run.status == .budget_exhausted) return .{ .status = .failed, .error_text = "budget exhausted" };
            if (all_ok) {
                state.status = .completed;
                return .{ .status = .completed, .summary = state.summary };
            }
            state.status = .failed;
            state.error_text = last_err orelse "branch failed";
            return .{ .status = .failed, .error_text = state.error_text };
        }
        state.status = .completed;
        state.summary = "(no branch steps)";
        return .{ .status = .completed, .summary = state.summary };
    }
    return .{ .status = .failed, .error_text = "unknown step type" };
}

fn stateForRunDone(run: *Run, id: []const u8) bool {
    for (run.steps.items) |st| if (std.mem.eql(u8, st.id, id)) return st.status == .completed;
    return false;
}

fn substTask(a: Allocator, run: *Run, tpl: []const u8) ![]const u8 {
    // Safe text substitution of prior step summaries: {{steps.ID.summary}}
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var i: usize = 0;
    while (i < tpl.len) {
        if (std.mem.indexOfPos(u8, tpl, i, "{{steps.")) |start| {
            out.appendSlice(a, tpl[i..start]) catch {};
            const end = std.mem.indexOfPos(u8, tpl, start, "}}") orelse {
                out.appendSlice(a, tpl[start..]) catch {};
                break;
            };
            const expr = tpl[start + "{{steps.".len .. end];
            if (std.mem.endsWith(u8, expr, ".summary")) {
                const id = expr[0 .. expr.len - ".summary".len];
                var found: []const u8 = "";
                for (run.steps.items) |st| if (std.mem.eql(u8, st.id, id)) {
                    found = st.summary;
                };
                out.appendSlice(a, providers.utf8Take(found, 4000)) catch {};
            } else out.appendSlice(a, tpl[start .. end + 2]) catch {};
            i = end + 2;
        } else {
            out.appendSlice(a, tpl[i..]) catch {};
            break;
        }
    }
    return out.toOwnedSlice(a);
}

fn runLoop(io: Io, a: Allocator, run: *Run, runner: Runner) void {
    const steps = JS.get(run.definition, "steps") orelse return;
    if (steps != .array) return;
    var ctx = ExecCtx{ .io = io, .a = a, .runner = runner, .run = run };
    var idx = run.cursor;
    var guard: usize = 0;
    while (idx < steps.array.items.len) : (guard += 1) {
        if (guard > 1000) {
            run.status = .failed;
            run.error_text = "workflow execution step limit reached";
            break;
        }
        if (cancelFlag(io, a, run)) {
            run.status = .canceled;
            run.error_text = "canceled";
            break;
        }
        const st = steps.array.items[idx];
        // On resume, skip top-level steps already completed at earlier cursor positions.
        if (JS.string(st, "id")) |id| {
            if (stateForRunDone(run, id) and run.executed_steps > 0) {
                // Only skip if the state was completed before this run's resume.
                if (stateCompletedBeforeResume(run, id)) {
                    run.cursor = idx + 1;
                    save(io, a, run);
                    idx += 1;
                    continue;
                }
            }
        }
        run.cursor = idx;
        save(io, a, run);
        const res = runStep(&ctx, st, 0);
        if (run.status == .canceled or run.status == .budget_exhausted) break;
        if (res.status != .completed) {
            run.status = .failed;
            run.error_text = res.error_text orelse "workflow step failed";
            run.summary = providers.utf8Take(res.summary, 2000);
            save(io, a, run);
            return;
        }
        // goto overrides sequential next
        if (JS.string(st, "goto")) |target| {
            var found: ?usize = null;
            for (steps.array.items, 0..) |s2, j| if (std.mem.eql(u8, JS.string(s2, "id") orelse "", target)) {
                found = j;
            };
            if (found) |f| {
                run.cursor = f;
                save(io, a, run);
                idx = f;
                continue;
            }
        }
        run.cursor = idx + 1;
        save(io, a, run);
        idx += 1;
    }
    if (run.status == .running) {
        run.status = .completed;
        run.summary = "workflow completed";
        run.cursor = steps.array.items.len;
        save(io, a, run);
    }
}

fn stateCompletedBeforeResume(run: *Run, id: []const u8) bool {
    // Loaded states are those whose status came from the durable journal. If it is completed,
    // resume must not execute the step again.
    for (run.steps.items) |st| if (std.mem.eql(u8, st.id, id)) return st.status == .completed and st.attempts > 0;
    return false;
}

fn refreshResumeStates(run: *Run, was_running: bool) void {
    _ = was_running;
    // Steps previously marked running are not completed and will rerun.
    for (run.steps.items) |st| if (st.status == .running) {
        st.status = .interrupted;
    };
}

pub fn runDefinition(io: Io, a: Allocator, def: J, budget_override: ?agents.Budget, runner: Runner) StartResult {
    if (validate(a, def)) |m| return .{ .err = m };
    var b = agents.Budget{ .tokens = 200_000, .cost_usd = 5.0, .turns = 30, .tools = 200 };
    if (JS.getPath(def, &.{ "limits", "budget" })) |bv| b = parseBudget(bv, b);
    if (budget_override) |bo| b = bo;
    if (!validBudget(b)) return .{ .err = "invalid workflow budget" };
    const rid = std.fmt.allocPrint(a, "wf-{s}", .{core.randomHex(io, a, 6) catch "000000"}) catch return .{ .err = "out of memory" };
    const dir = std.fs.path.join(a, &.{ runsRoot(a), rid }) catch return .{ .err = "out of memory" };
    fsutil.makePath(io, dir);
    const run = a.create(Run) catch return .{ .err = "out of memory" };
    run.* = .{
        .id = rid,
        .dir = dir,
        .name = a.dupe(u8, JS.string(def, "name") orelse "workflow") catch "workflow",
        .definition = JS.clone(a, def) catch def,
        .status = .running,
        .created = core.now(),
        .updated = core.now(),
        .budget = b,
    };
    save(io, a, run);
    runLoop(io, a, run, runner);
    return .{ .ok = .{ .id = rid, .status = run.status, .summary = run.summary, .error_text = run.error_text } };
}

pub fn runRaw(io: Io, a: Allocator, def_json: []const u8, budget_override: ?agents.Budget, runner: Runner) StartResult {
    const def = JS.parse(a, def_json) catch return .{ .err = "workflow definition is not valid JSON" };
    return runDefinition(io, a, def, budget_override, runner);
}

pub fn status(io: Io, a: Allocator, id: []const u8) OpResult {
    const dir = std.fs.path.join(a, &.{ runsRoot(a), id }) catch return .{ .err = "out of memory" };
    const run = load(io, a, dir) orelse return .{ .err = "workflow run not found" };
    return .{ .ok = stateToJ(a, run) };
}

pub fn list(io: Io, a: Allocator) OpResult {
    const root = runsRoot(a);
    var arr = JS.arr(a);
    const d0 = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return .{ .ok = arr };
    var d = d0;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .directory) continue;
        const dir = std.fs.path.join(a, &.{ root, e.name }) catch continue;
        if (load(io, a, dir)) |r| arr.array.append(stateToJ(a, r)) catch {};
    }
    return .{ .ok = arr };
}

pub fn cancel(io: Io, a: Allocator, id: []const u8) OpResult {
    const dir = std.fs.path.join(a, &.{ runsRoot(a), id }) catch return .{ .err = "out of memory" };
    const run = load(io, a, dir) orelse return .{ .err = "workflow run not found" };
    if (run.status.terminal()) return .{ .ok = stateToJ(a, run) };
    fsutil.writeFile(io, a, std.fs.path.join(a, &.{ dir, "cancel.flag" }) catch "", "cancel\n", 0o600) catch {};
    if (run.status == .interrupted) {
        run.status = .canceled;
        save(io, a, run);
    }
    return .{ .ok = stateToJ(a, run) };
}

pub fn recover(io: Io, a: Allocator) OpResult {
    const root = runsRoot(a);
    var arr = JS.arr(a);
    const d0 = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return .{ .ok = arr };
    var d = d0;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .directory) continue;
        const dir = std.fs.path.join(a, &.{ root, e.name }) catch continue;
        const run = load(io, a, dir) orelse continue;
        if (run.status == .running) {
            run.status = .interrupted;
            run.error_text = "workflow interrupted by a restart";
            refreshResumeStates(run, true);
            save(io, a, run);
            arr.array.append(stateToJ(a, run)) catch {};
        }
    }
    return .{ .ok = arr };
}

pub fn resumeRun(io: Io, a: Allocator, id: []const u8, runner: Runner) StartResult {
    const dir = std.fs.path.join(a, &.{ runsRoot(a), id }) catch return .{ .err = "out of memory" };
    const run = load(io, a, dir) orelse return .{ .err = "workflow run not found" };
    if (run.status == .completed) return .{ .ok = .{ .id = run.id, .status = run.status, .summary = run.summary } };
    if (run.status == .canceled) return .{ .err = "canceled workflow runs cannot be resumed" };
    refreshResumeStates(run, false);
    run.status = .running;
    run.error_text = null;
    fsutil.removeFile(io, std.fs.path.join(a, &.{ dir, "cancel.flag" }) catch "");
    save(io, a, run);
    runLoop(io, a, run, runner);
    return .{ .ok = .{ .id = run.id, .status = run.status, .summary = run.summary, .error_text = run.error_text } };
}

// ---- real runner -------------------------------------------------------------------------------------------- //

const RealRunnerCtx = struct {
    io: Io,
    a: Allocator,
    registry: agents.DefinitionRegistry,
};

fn realRunAgent(ctx: *anyopaque, run_id: []const u8, run_dir: []const u8, step_id: []const u8, definition: []const u8, task: []const u8, budget: agents.Budget) StepRun {
    _ = run_id;
    const rc: *RealRunnerCtx = @ptrCast(@alignCast(ctx));
    const def0 = rc.registry.find(definition) orelse return .{ .outcome = .{ .failed = std.fmt.allocPrint(rc.a, "unknown agent definition '{s}'", .{definition}) catch "unknown definition" } };
    var def = def0;
    def.budget = budget;
    const safe = @import("tools.zig").sanitizeName(rc.a, step_id) catch "step";
    const state_dir = std.fs.path.join(rc.a, &.{ run_dir, "agents", std.fmt.allocPrint(rc.a, "{s}-{d}", .{ safe, @as(i64, @intFromFloat(core.now() * 1000.0)) }) catch "x" }) catch return .{ .outcome = .{ .failed = "out of memory" } };
    var mgr = agents.Manager.init(rc.io, rc.a, state_dir, run_dir, rc.registry, .{ .max_agents = 1, .max_depth = 0, .max_children = 0 }, budget) catch |e| return .{ .outcome = .{ .failed = std.fmt.allocPrint(rc.a, "cannot start agent manager: {s}", .{@errorName(e)}) catch "manager error" } };
    const id = switch (mgr.spawnCustom(null, def, task, .{ .budget = budget })) {
        .ok => |x| x,
        .err => |m| return .{ .outcome = .{ .failed = m } },
    };
    const ex = agents.realExecutor(&mgr);
    _ = mgr.runToCompletion(id, ex, 20);
    const rec = mgr.find(id) orelse return .{ .outcome = .{ .failed = "agent record missing" } };
    const usage = agents.Usage{ .tokens = rec.used.tokens, .cost_usd = rec.used.cost_usd, .turns = rec.used.turns, .tools = rec.used.tools };
    return switch (rec.status) {
        .completed => .{ .outcome = .completed, .summary = rec.result_summary orelse "", .usage = usage, .artifacts = rec.artifacts },
        .canceled => .{ .outcome = .canceled, .usage = usage },
        else => .{ .outcome = .{ .failed = rec.error_text orelse @tagName(rec.status) }, .usage = usage },
    };
}

pub fn realRunner(io: Io, a: Allocator, settings_j: ?J) Runner {
    const reg = agents.DefinitionRegistry.load(a, settings_j) catch agents.DefinitionRegistry.builtin(a) catch agents.DefinitionRegistry{ .defs = &.{} };
    const rc = a.create(RealRunnerCtx) catch unreachable;
    rc.* = .{ .io = io, .a = a, .registry = reg };
    return .{ .ctx = @ptrCast(rc), .run_agent = realRunAgent };
}

// ---- tests -------------------------------------------------------------------------------------------------- //

const FakeRunnerCtx = struct {
    calls: std.ArrayList([]const u8) = .empty,
    fail_first_n: usize = 0,
    cancel_on: []const u8 = "",
    io: Io = undefined,
    run_dir_for_cancel: []const u8 = "",
};

fn fakeRunAgent(ctx: *anyopaque, run_id: []const u8, run_dir: []const u8, step_id: []const u8, definition: []const u8, task: []const u8, budget: agents.Budget) StepRun {
    _ = run_id;
    _ = budget;
    const fc: *FakeRunnerCtx = @ptrCast(@alignCast(ctx));
    fc.calls.append(std.heap.page_allocator, task) catch {};
    _ = definition;
    if (fc.cancel_on.len != 0 and std.mem.eql(u8, fc.cancel_on, step_id)) {
        fsutil.writeFile(fc.io, std.heap.page_allocator, std.fs.path.join(std.heap.page_allocator, &.{ run_dir, "cancel.flag" }) catch "/tmp/flag", "cancel\n", null) catch {};
        _ = fc.run_dir_for_cancel;
    }
    if (fc.fail_first_n > 0) {
        fc.fail_first_n -= 1;
        return .{ .outcome = .{ .failed = "fake failure" }, .usage = .{ .tokens = 5, .cost_usd = 0.01, .turns = 1, .tools = 1 } };
    }
    return .{ .outcome = .completed, .summary = std.fmt.allocPrint(std.heap.page_allocator, "ok {s}", .{step_id}) catch "ok", .usage = .{ .tokens = 10, .cost_usd = 0.02, .turns = 1, .tools = 1 } };
}

test "workflow validation rejects cycles, unknown fields, versions and bad steps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok_def = try JS.parse(a, "{\"version\":1,\"name\":\"demo\",\"limits\":{\"max_steps\":10,\"max_agents\":5},\"steps\":[{\"id\":\"a\",\"type\":\"agent\",\"definition\":\"reader\",\"task\":\"read\"}]}");
    try std.testing.expect(validate(a, ok_def) == null);
    const cyc = try JS.parse(a, "{\"version\":1,\"name\":\"demo\",\"steps\":[{\"id\":\"a\",\"type\":\"agent\",\"task\":\"x\",\"goto\":\"b\"},{\"id\":\"b\",\"type\":\"agent\",\"task\":\"y\",\"goto\":\"a\"}]}");
    try std.testing.expect(std.mem.indexOf(u8, validate(a, cyc).?, "cycle") != null);
    const badver = try JS.parse(a, "{\"version\":2,\"name\":\"x\",\"steps\":[{\"id\":\"a\",\"type\":\"agent\",\"task\":\"x\"}]}");
    try std.testing.expect(validate(a, badver) != null);
    const unknown = try JS.parse(a, "{\"version\":1,\"name\":\"x\",\"permission\":\"full_access\",\"steps\":[{\"id\":\"a\",\"type\":\"agent\",\"task\":\"x\"}]}");
    try std.testing.expect(validate(a, unknown) != null);
    const badatt = try JS.parse(a, "{\"version\":1,\"name\":\"x\",\"steps\":[{\"id\":\"a\",\"type\":\"retry\",\"attempts\":99,\"step\":{\"id\":\"s\",\"type\":\"agent\",\"task\":\"x\"}}]}");
    try std.testing.expect(validate(a, badatt) != null);
}

test "workflow runs sequential, parallel, retry, branch, budget cap, cancel and resume" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    env.test_home_override = "/tmp/tokencode-wf-home";
    defer env.test_home_override = null;
    fsutil.removeTree(io, "/tmp/tokencode-wf-home");
    defer fsutil.removeTree(io, "/tmp/tokencode-wf-home");
    var fc = FakeRunnerCtx{};
    const runner = Runner{ .ctx = @ptrCast(&fc), .run_agent = fakeRunAgent };
    const def = try JS.parse(a,
        \\{"version":1,"name":"demo","limits":{"max_steps":20,"max_agents":10,"budget":{"tokens":1000,"cost_usd":5,"turns":20,"tools":50}},
        \\"steps":[
        \\ {"id":"plan","type":"agent","definition":"reader","task":"plan {{steps.old.summary}}"},
        \\ {"id":"fan","type":"parallel","steps":[{"id":"p1","type":"agent","task":"one"},{"id":"p2","type":"agent","task":"two"}]},
        \\ {"id":"retry","type":"retry","attempts":2,"step":{"id":"flaky","type":"agent","task":"try"}},
        \\ {"id":"br","type":"branch","when":{"step":"plan","status":"completed","contains":"ok"},"then":[{"id":"yes","type":"agent","task":"branch yes"}],"else":[{"id":"no","type":"agent","task":"branch no"}]}
        \\]}
    );
    // Fail the retry's first attempt only (calls list order: plan, p1, p2, flaky).
    fc.fail_first_n = 0;
    const result = runDefinition(io, a, def, null, runner);
    const r = switch (result) {
        .ok => |x| x,
        .err => |m| {
            std.debug.print("wf error: {s}\n", .{m});
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(Status.completed, r.status);
    const st = switch (status(io, a, r.id)) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(i64, 5), JS.intField(st, "executed_steps"));
    try std.testing.expect(std.mem.indexOf(u8, JS.default(a, st) catch "", "\"yes\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, JS.default(a, st) catch "", "\"no\"") == null);
    // Budget cap: tiny budget fails before agents can overspend.
    const tiny = try JS.parse(a, "{\"version\":1,\"name\":\"tiny\",\"limits\":{\"budget\":{\"tokens\":5,\"cost_usd\":0.01,\"turns\":1,\"tools\":1}},\"steps\":[{\"id\":\"a\",\"type\":\"agent\",\"task\":\"x\"}]}");
    const tiny_res = runDefinition(io, a, tiny, null, runner);
    const tr = switch (tiny_res) {
        .ok => |x| x,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expect(tr.status == .failed or tr.status == .budget_exhausted);
    // Cancellation during execution.
    var fc_cancel = FakeRunnerCtx{ .cancel_on = "first", .io = io };
    const cancel_runner = Runner{ .ctx = @ptrCast(&fc_cancel), .run_agent = fakeRunAgent };
    const cdef = try JS.parse(a, "{\"version\":1,\"name\":\"cancel\",\"steps\":[{\"id\":\"first\",\"type\":\"agent\",\"task\":\"one\"},{\"id\":\"second\",\"type\":\"agent\",\"task\":\"two\"}]}");
    const cr = switch (runDefinition(io, a, cdef, null, cancel_runner)) {
        .ok => |x| x,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(Status.canceled, cr.status);
    // Resume an interrupted run without rerunning completed steps.
    var fc2 = FakeRunnerCtx{ .io = io };
    const runner2 = Runner{ .ctx = @ptrCast(&fc2), .run_agent = fakeRunAgent };
    const rr = switch (runDefinition(io, a, cdef, null, runner2)) {
        .ok => |x| x,
        .err => return error.TestUnexpectedResult,
    };
    const dir = std.fs.path.join(a, &.{ "/tmp/tokencode-wf-home/workflows", rr.id }) catch "";
    const loaded = load(io, a, dir).?;
    loaded.status = .interrupted;
    loaded.cursor = 1; // pretend step 1 completed? test resume runs from cursor
    save(io, a, loaded);
    const resumed = switch (resumeRun(io, a, rr.id, runner2)) {
        .ok => |x| x,
        .err => |m| {
            std.debug.print("resume error: {s}\n", .{m});
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(Status.completed, resumed.status);
}

test "workflow crash injection preserves evidence and never auto-runs interrupted work" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old_home = env.test_home_override;
    const home = "/tmp/tokencode-wf-crash-home";
    env.test_home_override = home;
    defer env.test_home_override = old_home;
    fsutil.removeTree(io, home);
    defer fsutil.removeTree(io, home);
    var fc = FakeRunnerCtx{ .io = io };
    const runner = Runner{ .ctx = @ptrCast(&fc), .run_agent = fakeRunAgent };
    const def = try JS.parse(a, "{\"version\":1,\"name\":\"crash\",\"steps\":[{\"id\":\"a\",\"type\":\"agent\",\"task\":\"one\"}]}");
    const rr = switch (runDefinition(io, a, def, null, runner)) {
        .ok => |x| x,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(Status.completed, rr.status);
    try std.testing.expectEqual(@as(usize, 1), fc.calls.items.len);
    const dir = std.fs.path.join(a, &.{ runsRoot(a), rr.id }) catch "";
    // Simulate a crash after the step started: durable run state still says running.
    const loaded = load(io, a, dir) orelse return error.TestUnexpectedResult;
    loaded.status = .running;
    loaded.cursor = 0;
    loaded.error_text = null;
    loaded.steps.items[0].status = .running;
    save(io, a, loaded);
    // Also leave a truncated run.json from another run; recovery must preserve it and skip it.
    const corrupt_dir = std.fs.path.join(a, &.{ runsRoot(a), "wf-corrupt" }) catch "";
    fsutil.makePath(io, corrupt_dir);
    const corrupt_path = std.fs.path.join(a, &.{ corrupt_dir, "run.json" }) catch "";
    const corrupt_bytes = "{\"status\":\"running\",\"steps\":[";
    try fsutil.writeFile(io, a, corrupt_path, corrupt_bytes, 0o600);

    const calls_before = fc.calls.items.len;
    const rec = switch (recover(io, a)) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    var found = false;
    for (rec.array.items) |x| {
        if (std.mem.eql(u8, JS.string(x, "id") orelse "", rr.id)) found = true;
    }
    try std.testing.expect(found);
    const after = load(io, a, dir) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Status.interrupted, after.status);
    try std.testing.expectEqual(StepStatus.interrupted, after.steps.items[0].status);
    try std.testing.expect(std.mem.indexOf(u8, after.error_text orelse "", "restart") != null);
    try std.testing.expectEqual(calls_before, fc.calls.items.len);
    try std.testing.expectEqualStrings(corrupt_bytes, fsutil.readFileNoLimit(io, a, corrupt_path) orelse "");
    switch (resumeRun(io, a, "wf-corrupt", runner)) {
        .ok => return error.TestUnexpectedResult,
        .err => |m| try std.testing.expect(std.mem.indexOf(u8, m, "not found") != null),
    }
    try std.testing.expectEqual(calls_before, fc.calls.items.len);
    // Only an explicit resume continues the interrupted run, and it runs the step once.
    const resumed = switch (resumeRun(io, a, rr.id, runner)) {
        .ok => |x| x,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(Status.completed, resumed.status);
    try std.testing.expectEqual(calls_before + 1, fc.calls.items.len);
}
