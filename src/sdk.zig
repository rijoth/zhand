//! Phase 10C public Zig SDK and newline-delimited JSON-RPC 2.0 facade. Stable external surface
//! over sessions/tools/agents/race/workflows; no runtime internals leak through the protocol.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const core = @import("core.zig");
const env = @import("env.zig");
const fsutil = @import("fsutil.zig");
const settings = @import("settings.zig");
const features = @import("features.zig");
const session = @import("session.zig");
const agent_mod = @import("agent.zig");
const providers = @import("providers.zig");
const export_mod = @import("export.zig");
const tools_mod = @import("tools.zig");
const agents = @import("agents.zig");
const race = @import("race.zig");
const workflow = @import("workflow.zig");
const config_mod = @import("config.zig");
const sandbox = @import("sandbox.zig");
const permissions = @import("permissions.zig");

pub const VERSION = "0.1.1";
pub const PROTOCOL_VERSION = "1.0";
pub const MAX_LINE: usize = 1024 * 1024;

pub const RpcError = struct {
    code: i64,
    message: []const u8,
    data: J = .null,
};

pub const CallResult = union(enum) {
    ok: J,
    err: RpcError,
};

fn ok(v: J) CallResult {
    return .{ .ok = v };
}

fn errFmt(a: Allocator, code: i64, comptime fmt: []const u8, args: anytype) CallResult {
    return .{ .err = .{ .code = code, .message = std.fmt.allocPrint(a, fmt, args) catch "error" } };
}

fn featureOn(st: J, f: features.Feature) bool {
    return features.enabledJ(st, f);
}

fn parseParams(a: Allocator, params: J) J {
    _ = a;
    return if (params == .object) params else (if (params == .null) JS.obj() else params);
}

pub fn capabilitiesJ(a: Allocator) !J {
    const st = settings.loadSettings(coreIo(), a);
    var o = JS.obj();
    try JS.putStr(a, &o, "server", "tokencode");
    try JS.putStr(a, &o, "version", VERSION);
    try JS.putStr(a, &o, "rpc_version", PROTOCOL_VERSION);
    try JS.putStr(a, &o, "api_v1", "optional");
    try JS.put(a, &o, "features", try features.snapshotJ(a, st));
    try JS.put(a, &o, "sandbox", try sandbox.reportJ(a, sandbox.parse(JS.get(st, "sandbox_profile") orelse .null)));
    try JS.put(a, &o, "permissions", permissions.diagnosticsJ(coreIo(), a, permissions.globalConfigView(a, st), "default", .{}));
    return o;
}

var sdk_io: Io = undefined;
var sdk_notify_enabled: bool = false;
fn coreIo() Io {
    return sdk_io;
}

fn emitRpcNotification(method: []const u8, params: J) void {
    if (!sdk_notify_enabled) return;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var o = JS.obj();
    JS.putStr(a, &o, "jsonrpc", "2.0") catch return;
    JS.putStr(a, &o, "method", method) catch return;
    JS.put(a, &o, "params", params) catch return;
    const line = JS.compact(a, o) catch return;
    const io = sdk_io;
    Io.File.stdout().writeStreamingAll(io, line) catch return;
    Io.File.stdout().writeStreamingAll(io, "\n") catch {};
}

fn sdkObserver(_: *anyopaque, kind: []const u8, data: J) void {
    if (std.mem.eql(u8, kind, "approval_request")) {
        emitRpcNotification("approval.requested", data);
    } else if (std.mem.eql(u8, kind, "approval_resolved")) {
        emitRpcNotification("approval.resolved", data);
    }
}

fn resolveSession(io: Io, a: Allocator, id: []const u8) ?[]const u8 {
    if (id.len == 0 or std.mem.indexOfAny(u8, id, "/\\") != null or std.mem.eql(u8, id, "..")) return null;
    const base = session.sessionsDir(a) catch return null;
    const direct = std.fs.path.join(a, &.{ base, id }) catch return null;
    if (fsutil.isDir(io, direct)) return direct;
    return session.find(io, a, id) catch null;
}

fn sessionInfoJ(io: Io, a: Allocator, dir: []const u8) J {
    const info = session.info(io, a, dir) catch null;
    const meta = fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, ".state", "meta.json" }) catch "") orelse JS.obj();
    var o = JS.obj();
    JS.putStr(a, &o, "id", std.fs.path.basename(dir)) catch {};
    if (info) |i| {
        JS.putStr(a, &o, "title", i.title) catch {};
        JS.put(a, &o, "cwd", if (i.cwd()) |c| JS.str(c) else .null) catch {};
        JS.putStr(a, &o, "created", JS.string(i.data, "created") orelse "") catch {};
        JS.putBool(a, &o, "interactive", i.interactive()) catch {};
    }
    JS.put(a, &o, "status", JS.get(meta, "status") orelse JS.str("unknown")) catch {};
    JS.putInt(a, &o, "turns", JS.intField(meta, "turn")) catch {};
    JS.putInt(a, &o, "input_tokens", JS.intField(meta, "input_tokens")) catch {};
    JS.putInt(a, &o, "output_tokens", JS.intField(meta, "output_tokens")) catch {};
    JS.putFloat(a, &o, "cost_usd", JS.numberField(meta, "cost_usd") orelse 0.0) catch {};
    return o;
}

fn listSessions(io: Io, a: Allocator, params: J) J {
    const limit_i = JS.intField(params, "limit");
    const limit: usize = if (limit_i > 0) @intCast(@min(limit_i, 200)) else 50;
    const cursor: usize = blk: {
        if (JS.string(params, "cursor")) |c| break :blk std.fmt.parseInt(usize, c, 10) catch 0;
        break :blk 0;
    };
    const all = session.allSessions(io, a) catch &.{};
    var arr = JS.arr(a);
    var i = cursor;
    var count: usize = 0;
    while (i < all.len and count < limit) : (i += 1) {
        const d = all[i].path;
        arr.array.append(sessionInfoJ(io, a, d)) catch {};
        count += 1;
    }
    var o = JS.obj();
    JS.put(a, &o, "sessions", arr) catch {};
    if (i < all.len) JS.putStr(a, &o, "next_cursor", std.fmt.allocPrint(a, "{d}", .{i}) catch "") catch {} else JS.putNull(a, &o, "next_cursor") catch {};
    return o;
}

fn sessionSend(io: Io, a: Allocator, params: J) CallResult {
    const id = JS.string(params, "id") orelse return errFmt(a, -32602, "session.send needs id", .{});
    const text = std.mem.trim(u8, JS.string(params, "text") orelse "", " \t\r\n");
    if (text.len == 0) return errFmt(a, -32602, "session.send needs non-empty text", .{});
    const dir = resolveSession(io, a, id) orelse return errFmt(a, -32004, "session not found", .{});
    var ag = agent_mod.Agent.init(io, a, dir) catch |e| return errFmt(a, -32603, "cannot open session: {s}", .{@errorName(e)});
    ag.log_to_stderr = false;
    var notify_ctx: u8 = 0;
    ag.setObserver(.{ .ctx = @ptrCast(&notify_ctx), .cb = sdkObserver });
    switch (ag.start()) {
        .err => |m| return errFmt(a, -32004, "{s}", .{m}),
        .ok => {},
    }
    if (JS.string(params, "model")) |m| ag.cfg.set("model", JS.str(m)) catch {};
    if (JS.string(params, "reasoning_effort")) |m| ag.cfg.set("reasoning_effort", JS.str(m)) catch {};
    var status: []const u8 = "error";
    var summary: []const u8 = "";
    switch (ag.submit(text)) {
        .ok => |o| {
            status = o.status;
            summary = o.summary;
        },
        .stop => |st| switch (st) {
            .cancelled => {
                status = "interrupted";
                summary = "interrupted";
            },
            .need_login => |m| {
                status = "need_login";
                summary = m;
            },
            .model => |me| {
                status = "error";
                summary = providers.utf8Take(me.body, 2000);
            },
        },
    }
    ag.finish(status, summary);
    var o = JS.obj();
    JS.putStr(a, &o, "session", std.fs.path.basename(dir)) catch {};
    JS.putStr(a, &o, "status", status) catch {};
    JS.putStr(a, &o, "summary", summary) catch {};
    var usage = JS.obj();
    JS.putInt(a, &usage, "input_tokens", JS.intField(ag.meta, "input_tokens")) catch {};
    JS.putInt(a, &usage, "output_tokens", JS.intField(ag.meta, "output_tokens")) catch {};
    JS.putFloat(a, &usage, "cost_usd", JS.numberField(ag.meta, "cost_usd") orelse 0.0) catch {};
    JS.put(a, &o, "usage", usage) catch {};
    return ok(o);
}

fn sessionEvents(io: Io, a: Allocator, params: J) CallResult {
    const id = JS.string(params, "id") orelse return errFmt(a, -32602, "session.events needs id", .{});
    const dir = resolveSession(io, a, id) orelse return errFmt(a, -32004, "session not found", .{});
    const after: usize = blk: {
        if (JS.string(params, "after")) |c| break :blk std.fmt.parseInt(usize, c, 10) catch 0;
        if (JS.get(params, "after")) |x| break :blk @intCast(@max(0, JS.intOf(x)));
        break :blk 0;
    };
    const limit: usize = blk: {
        const n = JS.intField(params, "limit");
        break :blk if (n > 0) @intCast(@min(n, 500)) else 200;
    };
    const raw = fsutil.readFile(io, a, std.fs.path.join(a, &.{ dir, "log", "journal.jsonl" }) catch "", 8 * 1024 * 1024) orelse "";
    var events = JS.arr(a);
    var cursor: usize = 0;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r\n");
        if (t.len == 0) continue;
        if (cursor >= after and events.array.items.len < limit) {
            const parsed = JS.parseMaybe(a, t) orelse blk: {
                var w = JS.obj();
                JS.putStr(a, &w, "raw", t) catch {};
                break :blk w;
            };
            events.array.append(parsed) catch {};
        }
        cursor += 1;
    }
    var o = JS.obj();
    JS.put(a, &o, "events", events) catch {};
    JS.putStr(a, &o, "next_cursor", std.fmt.allocPrint(a, "{d}", .{cursor}) catch "0") catch {};
    return ok(o);
}

fn toolsList(io: Io, a: Allocator, params: J) J {
    _ = io;
    var o = JS.obj();
    var arr = JS.arr(a);
    var bash = JS.obj();
    JS.putStr(a, &bash, "name", "bash") catch {};
    JS.putStr(a, &bash, "description", "Run a bash command in the workspace.") catch {};
    arr.array.append(bash) catch {};
    const ext = JS.flag(params, "extended", false) or features.enabledJ(null, .extended_tools);
    if (ext) {
        for ([_][]const u8{ "read", "write", "edit", "ls", "glob", "grep", "git_status", "git_diff", "git_commit" }) |n| {
            var t = JS.obj();
            JS.putStr(a, &t, "name", n) catch {};
            JS.putStr(a, &t, "description", "Typed workspace tool (requires extended_tools).") catch {};
            arr.array.append(t) catch {};
        }
    }
    JS.put(a, &o, "tools", arr) catch {};
    return o;
}

fn parseAgentBudget(v: J, base: agents.Budget) agents.Budget {
    var b = base;
    if (v != .object) return b;
    if (JS.get(v, "tokens")) |x| b.tokens = JS.intOf(x);
    if (JS.get(v, "cost_usd")) |x| b.cost_usd = JS.number(x) orelse b.cost_usd;
    if (JS.get(v, "turns")) |x| b.turns = JS.intOf(x);
    if (JS.get(v, "tools")) |x| b.tools = JS.intOf(x);
    return b;
}

fn agentManager(io: Io, a: Allocator, st: J, cwd: []const u8) !agents.Manager {
    const reg = agents.DefinitionRegistry.load(a, st) catch try agents.DefinitionRegistry.builtin(a);
    const home = try env.freehandHome(a);
    const state_dir = try std.fs.path.join(a, &.{ home, "agents" });
    const root_budget = agents.Budget{ .tokens = 2_000_000, .cost_usd = 200.0, .turns = 500, .tools = 5000 };
    return agents.Manager.open(io, a, state_dir, cwd, reg, .{}, root_budget, false);
}

fn dispatchSession(io: Io, a: Allocator, method: []const u8, params: J) CallResult {
    if (std.mem.eql(u8, method, "session.create")) {
        const cwd = JS.string(params, "cwd") orelse (std.process.currentPathAlloc(io, a) catch ".");
        const overrides = if (JS.get(params, "overrides")) |o| (if (o == .object) o else JS.obj()) else JS.obj();
        const interactive = JS.flag(params, "interactive", true);
        const project = JS.flag(params, "project", false);
        const created = session.create(io, a, cwd, interactive, overrides, project) catch |e| return errFmt(a, -32603, "session create failed: {s}", .{@errorName(e)});
        switch (created) {
            .ok => |dir| {
                var o = JS.obj();
                const id = std.fs.path.basename(dir);
                JS.putStr(a, &o, "id", id) catch {};
                JS.putStr(a, &o, "path", dir) catch {};
                JS.putStr(a, &o, "cwd", cwd) catch {};
                return ok(o);
            },
            .err => |m| return errFmt(a, -32000, "{s}", .{m}),
        }
    }
    if (std.mem.eql(u8, method, "session.list")) return ok(listSessions(io, a, params));
    if (std.mem.eql(u8, method, "session.get")) {
        const id = JS.string(params, "id") orelse return errFmt(a, -32602, "session.get needs id", .{});
        const dir = resolveSession(io, a, id) orelse return errFmt(a, -32004, "session not found", .{});
        return ok(sessionInfoJ(io, a, dir));
    }
    if (std.mem.eql(u8, method, "session.send")) return sessionSend(io, a, params);
    if (std.mem.eql(u8, method, "session.events")) return sessionEvents(io, a, params);
    if (std.mem.eql(u8, method, "session.fork")) {
        const id = JS.string(params, "id") orelse return errFmt(a, -32602, "session.fork needs id", .{});
        const dir = resolveSession(io, a, id) orelse return errFmt(a, -32004, "session not found", .{});
        const created = session.fork(io, a, dir) catch |e| return errFmt(a, -32603, "fork failed: {s}", .{@errorName(e)});
        switch (created) {
            .ok => |d| {
                var o = JS.obj();
                JS.putStr(a, &o, "id", std.fs.path.basename(d)) catch {};
                return ok(o);
            },
            .err => |m| return errFmt(a, -32000, "{s}", .{m}),
        }
    }
    if (std.mem.eql(u8, method, "session.title")) {
        const id = JS.string(params, "id") orelse return errFmt(a, -32602, "session.title needs id", .{});
        const dir = resolveSession(io, a, id) orelse return errFmt(a, -32004, "session not found", .{});
        const title = std.mem.trim(u8, JS.string(params, "title") orelse "", " \t\r\n");
        session.setTitle(io, a, dir, title) catch return errFmt(a, -32603, "could not save title", .{});
        var o = JS.obj();
        JS.putStr(a, &o, "title", title) catch {};
        return ok(o);
    }
    if (std.mem.eql(u8, method, "session.export")) {
        const id = JS.string(params, "id") orelse return errFmt(a, -32602, "session.export needs id", .{});
        const dir = resolveSession(io, a, id) orelse return errFmt(a, -32004, "session not found", .{});
        const want_md = std.mem.eql(u8, JS.string(params, "format") orelse "md", "md");
        const body = if (want_md) (export_mod.exportMarkdown(io, a, dir) catch "") else (export_mod.exportHtml(io, a, dir) catch "");
        var o = JS.obj();
        JS.putStr(a, &o, "format", if (want_md) "md" else "html") catch {};
        JS.putStr(a, &o, "content", body) catch {};
        return ok(o);
    }
    return errFmt(a, -32601, "method not found", .{});
}

fn dispatchAgents(io: Io, a: Allocator, method: []const u8, params: J, st: J) CallResult {
    if (!features.enabledJ(st, .agents)) return errFmt(a, -32001, "agents feature is disabled (enable agents_enabled or TOKENCODE_AGENTS)", .{});
    const cwd = JS.string(params, "cwd") orelse (std.process.currentPathAlloc(io, a) catch ".");
    var mgr = agentManager(io, a, st, cwd) catch |e| return errFmt(a, -32603, "cannot open agent manager: {s}", .{@errorName(e)});
    if (std.mem.eql(u8, method, "agent.spawn")) {
        const def = JS.string(params, "definition") orelse "default";
        const task = JS.string(params, "task") orelse return errFmt(a, -32602, "agent.spawn needs task", .{});
        const parent_id = JS.string(params, "parent_id");
        var opts = agents.SpawnOptions{ .keep_workspace = JS.flag(params, "keep_workspace", false) };
        if (JS.get(params, "budget")) |bv| opts.budget = parseAgentBudget(bv, .{ .tokens = 60_000, .cost_usd = 1.0, .turns = 4, .tools = 40 });
        switch (mgr.spawn(parent_id, def, task, opts)) {
            .ok => |id| {
                mgr.save() catch {};
                const rec = mgr.find(id).?;
                return ok(mgr.recordJ(rec));
            },
            .err => |m| return errFmt(a, -32000, "{s}", .{m}),
        }
    }
    if (std.mem.eql(u8, method, "agent.run")) {
        const id = JS.string(params, "id") orelse return errFmt(a, -32602, "agent.run needs id", .{});
        const ex = agents.realExecutor(&mgr);
        _ = mgr.runToCompletion(id, ex, 50);
        mgr.save() catch {};
        if (mgr.find(id)) |rec| return ok(mgr.recordJ(rec));
        return errFmt(a, -32004, "agent not found", .{});
    }
    if (std.mem.eql(u8, method, "agent.list")) {
        var o = JS.obj();
        JS.put(a, &o, "agents", mgr.listJ()) catch {};
        return ok(o);
    }
    if (std.mem.eql(u8, method, "agent.status")) {
        const id = JS.string(params, "id") orelse return errFmt(a, -32602, "agent.status needs id", .{});
        const rec = mgr.find(id) orelse return errFmt(a, -32004, "agent not found", .{});
        return ok(mgr.recordJ(rec));
    }
    if (std.mem.eql(u8, method, "agent.cancel")) {
        const id = JS.string(params, "id") orelse return errFmt(a, -32602, "agent.cancel needs id", .{});
        if (mgr.find(id) == null) return errFmt(a, -32004, "agent not found", .{});
        _ = mgr.cancel(id);
        mgr.save() catch {};
        return ok(mgr.recordJ(mgr.find(id).?));
    }
    return errFmt(a, -32601, "method not found", .{});
}

fn dispatchRace(io: Io, a: Allocator, method: []const u8, params: J, st: J) CallResult {
    if (!features.enabledJ(st, .race)) return errFmt(a, -32001, "race feature is disabled (enable race_enabled or TOKENCODE_RACE)", .{});
    if (std.mem.eql(u8, method, "race.start")) {
        const req = switch (race.parseRequestJ(a, params)) {
            .ok => |r| r,
            .err => |m| return errFmt(a, -32602, "{s}", .{m}),
        };
        const backend = race.realBackend(io, a, st);
        switch (race.start(io, a, req, backend)) {
            .ok => |id| switch (race.status(io, a, id)) {
                .ok => |v| return ok(v),
                .err => |m| return errFmt(a, -32000, "{s}", .{m}),
            },
            .err => |m| return errFmt(a, -32000, "{s}", .{m}),
        }
    }
    if (std.mem.eql(u8, method, "race.list")) return switch (race.list(io, a)) {
        .ok => |v| ok(v),
        .err => |m| errFmt(a, -32000, "{s}", .{m}),
    };
    if (std.mem.eql(u8, method, "race.status") or std.mem.eql(u8, method, "race.cancel") or std.mem.eql(u8, method, "race.cleanup") or std.mem.eql(u8, method, "race.apply")) {
        const id = JS.string(params, "id") orelse return errFmt(a, -32602, "race method needs id", .{});
        const res = if (std.mem.eql(u8, method, "race.status"))
            race.status(io, a, id)
        else if (std.mem.eql(u8, method, "race.cancel"))
            race.cancel(io, a, id)
        else if (std.mem.eql(u8, method, "race.cleanup"))
            race.cleanup(io, a, id)
        else
            race.apply(io, a, id, JS.flag(params, "authorize", false));
        return switch (res) {
            .ok => |v| ok(v),
            .err => |m| errFmt(a, -32000, "{s}", .{m}),
        };
    }
    if (std.mem.eql(u8, method, "race.recover")) return switch (race.recover(io, a)) {
        .ok => |v| ok(v),
        .err => |m| errFmt(a, -32000, "{s}", .{m}),
    };
    return errFmt(a, -32601, "method not found", .{});
}

fn dispatchWorkflow(io: Io, a: Allocator, method: []const u8, params: J, st: J) CallResult {
    if (!features.enabledJ(st, .workflows)) return errFmt(a, -32001, "workflows feature is disabled (enable workflows_enabled or TOKENCODE_WORKFLOWS)", .{});
    if (std.mem.eql(u8, method, "workflow.validate")) {
        const def = JS.get(params, "definition") orelse return errFmt(a, -32602, "workflow.validate needs definition", .{});
        var o = JS.obj();
        if (workflow.validate(a, def)) |m| {
            JS.putBool(a, &o, "valid", false) catch {};
            JS.putStr(a, &o, "error", m) catch {};
        } else JS.putBool(a, &o, "valid", true) catch {};
        return ok(o);
    }
    if (std.mem.eql(u8, method, "workflow.run")) {
        const def = JS.get(params, "definition") orelse return errFmt(a, -32602, "workflow.run needs definition", .{});
        const runner = workflow.realRunner(io, a, st);
        switch (workflow.runDefinition(io, a, def, null, runner)) {
            .ok => |r| {
                var o = JS.obj();
                JS.putStr(a, &o, "id", r.id) catch {};
                JS.putStr(a, &o, "status", @tagName(r.status)) catch {};
                JS.putStr(a, &o, "summary", r.summary) catch {};
                if (r.error_text) |e| JS.putStr(a, &o, "error", e) catch {};
                return switch (workflow.status(io, a, r.id)) {
                    .ok => |v| ok(v),
                    .err => ok(o),
                };
            },
            .err => |m| return errFmt(a, -32000, "{s}", .{m}),
        }
    }
    if (std.mem.eql(u8, method, "workflow.list")) return switch (workflow.list(io, a)) {
        .ok => |v| ok(v),
        .err => |m| errFmt(a, -32000, "{s}", .{m}),
    };
    if (std.mem.eql(u8, method, "workflow.status") or std.mem.eql(u8, method, "workflow.cancel") or std.mem.eql(u8, method, "workflow.resume")) {
        const id = JS.string(params, "id") orelse return errFmt(a, -32602, "workflow method needs id", .{});
        if (std.mem.eql(u8, method, "workflow.status")) return switch (workflow.status(io, a, id)) {
            .ok => |v| ok(v),
            .err => |m| errFmt(a, -32000, "{s}", .{m}),
        };
        if (std.mem.eql(u8, method, "workflow.cancel")) return switch (workflow.cancel(io, a, id)) {
            .ok => |v| ok(v),
            .err => |m| errFmt(a, -32000, "{s}", .{m}),
        };
        const runner = workflow.realRunner(io, a, st);
        return switch (workflow.resumeRun(io, a, id, runner)) {
            .ok => |r| {
                var o = JS.obj();
                JS.putStr(a, &o, "id", r.id) catch {};
                JS.putStr(a, &o, "status", @tagName(r.status)) catch {};
                JS.putStr(a, &o, "summary", r.summary) catch {};
                if (r.error_text) |e| JS.putStr(a, &o, "error", e) catch {};
                return ok(o);
            },
            .err => |m| errFmt(a, -32000, "{s}", .{m}),
        };
    }
    if (std.mem.eql(u8, method, "workflow.recover")) return switch (workflow.recover(io, a)) {
        .ok => |v| ok(v),
        .err => |m| errFmt(a, -32000, "{s}", .{m}),
    };
    return errFmt(a, -32601, "method not found", .{});
}

fn approvalDecisionFromString(s: []const u8) ?permissions.ApprovalState {
    if (std.mem.eql(u8, s, "approve") or std.mem.eql(u8, s, "approved") or std.mem.eql(u8, s, "allow")) return .approved;
    if (std.mem.eql(u8, s, "deny") or std.mem.eql(u8, s, "denied")) return .denied;
    if (std.mem.eql(u8, s, "cancel") or std.mem.eql(u8, s, "canceled") or std.mem.eql(u8, s, "cancelled")) return .canceled;
    return null;
}

fn dispatchApproval(io: Io, a: Allocator, method: []const u8, params: J) CallResult {
    if (std.mem.eql(u8, method, "approval.list")) {
        const list = permissions.listApprovals(io, a, JS.string(params, "session") orelse "", JS.string(params, "status") orelse "");
        var o = JS.obj();
        JS.put(a, &o, "approvals", permissions.approvalsListJ(a, list)) catch {};
        return ok(o);
    }
    if (std.mem.eql(u8, method, "approval.get")) {
        const id = JS.string(params, "id") orelse return errFmt(a, -32602, "approval.get needs id", .{});
        const ap = permissions.getApproval(io, a, id) orelse return errFmt(a, -32004, "approval not found", .{});
        // getApproval returns slices allocated from a; build DTO through the list helper.
        const one = [_]permissions.Approval{ap};
        const arr = permissions.approvalsListJ(a, &one);
        return ok(if (arr.array.items.len > 0) arr.array.items[0] else JS.obj());
    }
    if (std.mem.eql(u8, method, "approval.decide") or std.mem.eql(u8, method, "approval.resolve") or std.mem.eql(u8, method, "approval.cancel")) {
        const id = JS.string(params, "id") orelse return errFmt(a, -32602, "approval.decide needs id", .{});
        var target: permissions.ApprovalState = .canceled;
        if (std.mem.eql(u8, method, "approval.cancel")) {
            target = .canceled;
        } else {
            const ds = JS.string(params, "decision") orelse return errFmt(a, -32602, "approval.decide needs decision", .{});
            target = approvalDecisionFromString(ds) orelse return errFmt(a, -32602, "decision must be approve, deny, or cancel", .{});
        }
        const actor = JS.string(params, "actor") orelse "sdk";
        const reason = JS.string(params, "reason") orelse "";
        switch (permissions.decideApproval(io, a, id, target, actor, reason)) {
            .ok => |ap| {
                var o = JS.obj();
                JS.putBool(a, &o, "ok", true) catch {};
                const one = [_]permissions.Approval{ap};
                const arr = permissions.approvalsListJ(a, &one);
                JS.put(a, &o, "approval", if (arr.array.items.len > 0) arr.array.items[0] else JS.obj()) catch {};
                return ok(o);
            },
            .err => |m| {
                const code: i64 = if (std.mem.indexOf(u8, m, "not found") != null) -32004 else -32009;
                return errFmt(a, code, "{s}", .{m});
            },
        }
    }
    return errFmt(a, -32601, "method not found: {s}", .{method});
}

pub fn dispatch(io: Io, a: Allocator, method: []const u8, params_in: J) CallResult {
    sdk_io = io;
    const params = parseParams(a, params_in);
    const st = settings.loadSettings(io, a);
    if (std.mem.eql(u8, method, "initialize")) {
        var o = JS.obj();
        JS.putStr(a, &o, "protocolVersion", PROTOCOL_VERSION) catch {};
        var info = JS.obj();
        JS.putStr(a, &info, "name", "tokencode") catch {};
        JS.putStr(a, &info, "version", VERSION) catch {};
        JS.put(a, &o, "serverInfo", info) catch {};
        JS.put(a, &o, "capabilities", capabilitiesJ(a) catch JS.obj()) catch {};
        return ok(o);
    }
    if (std.mem.eql(u8, method, "ping")) {
        var o = JS.obj();
        JS.putBool(a, &o, "ok", true) catch {};
        JS.putFloat(a, &o, "time", core.now()) catch {};
        return ok(o);
    }
    if (std.mem.eql(u8, method, "capabilities") or std.mem.eql(u8, method, "rpc.discover")) return ok(capabilitiesJ(a) catch JS.obj());
    if (std.mem.eql(u8, method, "shutdown")) {
        var o = JS.obj();
        JS.putBool(a, &o, "ok", true) catch {};
        return ok(o);
    }
    if (std.mem.startsWith(u8, method, "approval.")) return dispatchApproval(io, a, method, params);
    if (std.mem.eql(u8, method, "permissions.effective")) {
        const agent_name = JS.string(params, "agent") orelse "default";
        return ok(permissions.diagnosticsJ(io, a, permissions.globalConfigView(a, st), agent_name, .{}));
    }
    if (std.mem.startsWith(u8, method, "session.")) return dispatchSession(io, a, method, params);
    if (std.mem.eql(u8, method, "tools.list")) return ok(toolsList(io, a, params));
    if (std.mem.eql(u8, method, "models.list")) {
        const cache = settings.modelsCache(io, a);
        var arr = JS.arr(a);
        if (JS.get(cache, "models")) |ms| if (ms == .object) {
            var it = ms.object.iterator();
            while (it.next()) |e| arr.array.append(JS.str(e.key_ptr.*)) catch {};
        };
        if (arr.array.items.len == 0) for ([_][]const u8{ "gpt-6-astra", "gpt-6-sol", "claude-opus-5-5", "claude-sonnet-5" }) |m| arr.array.append(JS.str(m)) catch {};
        var o = JS.obj();
        JS.put(a, &o, "models", arr) catch {};
        return ok(o);
    }
    if (std.mem.eql(u8, method, "config.features")) return ok(features.snapshotJ(a, st) catch JS.obj());
    if (std.mem.eql(u8, method, "sandbox.report")) return ok(sandbox.reportJ(a, sandbox.parse(JS.get(st, "sandbox_profile") orelse .null)) catch JS.obj());
    if (std.mem.startsWith(u8, method, "agent.")) return dispatchAgents(io, a, method, params, st);
    if (std.mem.startsWith(u8, method, "race.")) return dispatchRace(io, a, method, params, st);
    if (std.mem.startsWith(u8, method, "workflow.")) return dispatchWorkflow(io, a, method, params, st);
    return errFmt(a, -32601, "method not found: {s}", .{method});
}

pub const Client = struct {
    io: Io,
    a: Allocator,

    pub fn call(self: Client, method: []const u8, params: J) CallResult {
        return dispatch(self.io, self.a, method, params);
    }

    pub fn callOk(self: Client, method: []const u8, params: J) !J {
        return switch (self.call(method, params)) {
            .ok => |v| v,
            .err => error.RpcFailed,
        };
    }
};

pub const StdioState = struct {
    shutdown: bool = false,
};

fn rpcResponse(a: Allocator, id: J, result: CallResult) J {
    var o = JS.obj();
    JS.putStr(a, &o, "jsonrpc", "2.0") catch {};
    JS.put(a, &o, "id", id) catch {};
    switch (result) {
        .ok => |v| JS.put(a, &o, "result", v) catch {},
        .err => |e| {
            var er = JS.obj();
            JS.putInt(a, &er, "code", e.code) catch {};
            JS.putStr(a, &er, "message", e.message) catch {};
            JS.put(a, &o, "error", er) catch {};
        },
    }
    return o;
}

fn rpcError(a: Allocator, id: J, code: i64, message: []const u8) J {
    return rpcResponse(a, id, .{ .err = .{ .code = code, .message = message } });
}

/// Handle one JSON-RPC request line. Returns a response JSON value, or null for notifications.
pub fn handleLine(io: Io, a: Allocator, line: []const u8, state: *StdioState) ?J {
    const t = std.mem.trim(u8, line, " \t\r\n");
    if (t.len == 0) return null;
    const parsed = JS.parse(a, t) catch return rpcError(a, .null, -32700, "parse error");
    if (parsed != .object) return rpcError(a, .null, -32600, "invalid request");
    const has_id = JS.get(parsed, "id") != null;
    const id: J = JS.get(parsed, "id") orelse .null;
    if (!std.mem.eql(u8, JS.string(parsed, "jsonrpc") orelse "", "2.0")) return if (has_id) rpcError(a, id, -32600, "jsonrpc must be \"2.0\"") else null;
    const method = JS.string(parsed, "method") orelse return if (has_id) rpcError(a, id, -32600, "missing method") else null;
    if (std.mem.eql(u8, method, "notifications/cancelled")) return null;
    const params = JS.get(parsed, "params") orelse JS.obj();
    if (std.mem.eql(u8, method, "shutdown")) {
        state.shutdown = true;
        if (!has_id) return null;
        var o = JS.obj();
        JS.putBool(a, &o, "ok", true) catch {};
        return rpcResponse(a, id, .{ .ok = o });
    }
    const res = dispatch(io, a, method, params);
    if (!has_id) return null;
    return rpcResponse(a, id, res);
}

pub fn runStdio(io: Io, a: Allocator) i32 {
    sdk_io = io;
    sdk_notify_enabled = true;
    defer sdk_notify_enabled = false;
    var state = StdioState{};
    const stdin = Io.File.stdin();
    const rbuf = a.alloc(u8, MAX_LINE + 2) catch return 1;
    defer a.free(rbuf);
    var reader = stdin.reader(io, rbuf);
    var stdout = Io.File.stdout();
    while (true) {
        const maybe_line = reader.interface.takeDelimiter('\n') catch |e| {
            const resp = if (e == error.StreamTooLong) rpcError(a, .null, -32700, "request line too long") else rpcError(a, .null, -32700, "read error");
            const out = JS.compact(a, resp) catch "{}";
            stdout.writeStreamingAll(io, out) catch {};
            stdout.writeStreamingAll(io, "\n") catch {};
            break;
        };
        const line = maybe_line orelse break;
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len != 0) {
            if (handleLine(io, a, line, &state)) |resp| {
                const out = JS.compact(a, resp) catch "{}";
                stdout.writeStreamingAll(io, out) catch {};
                stdout.writeStreamingAll(io, "\n") catch {};
            }
        }
        if (state.shutdown) return 0;
    }
    return 0;
}

pub fn callJson(io: Io, a: Allocator, method: []const u8, params_json: []const u8) ![]u8 {
    const params = if (std.mem.trim(u8, params_json, " \t\r\n").len == 0) JS.obj() else JS.parse(a, params_json) catch JS.obj();
    var o = JS.obj();
    switch (dispatch(io, a, method, params)) {
        .ok => |v| {
            try JS.putBool(a, &o, "ok", true);
            try JS.put(a, &o, "result", v);
        },
        .err => |e| {
            try JS.putBool(a, &o, "ok", false);
            var er = JS.obj();
            try JS.putInt(a, &er, "code", e.code);
            try JS.putStr(a, &er, "message", e.message);
            try JS.put(a, &o, "error", er);
        },
    }
    return JS.compact(a, o);
}

// ---- tests -------------------------------------------------------------------------------------------------- //

test "jsonrpc framing, errors and capability discovery" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    env.test_home_override = "/tmp/tokencode-sdk-home";
    defer env.test_home_override = null;
    fsutil.removeTree(io, "/tmp/tokencode-sdk-home");
    defer fsutil.removeTree(io, "/tmp/tokencode-sdk-home");
    fsutil.writeFile(io, a, "/tmp/tokencode-sdk-home/config.json", "{\"race_enabled\":true,\"workflows_enabled\":true,\"agents_enabled\":true}\n", null) catch {};
    var state = StdioState{};
    const ping = handleLine(io, a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", &state).?;
    try std.testing.expectEqual(@as(i64, 1), JS.intField(ping, "id"));
    try std.testing.expect(JS.truthy(JS.get(ping, "result").?));
    const bad = handleLine(io, a, "{not json", &state).?;
    try std.testing.expectEqual(@as(i64, -32700), JS.intField(JS.get(bad, "error").?, "code"));
    const missing = handleLine(io, a, "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"method\":\"nope\"}", &state).?;
    try std.testing.expectEqual(@as(i64, -32601), JS.intField(JS.get(missing, "error").?, "code"));
    try std.testing.expect(handleLine(io, a, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", &state) == null);
    const init = dispatch(io, a, "initialize", JS.obj());
    try std.testing.expect(init == .ok);
    try std.testing.expectEqualStrings("tokencode", JS.string(JS.get(init.ok, "serverInfo").?, "name").?);
    const caps = dispatch(io, a, "capabilities", JS.obj());
    try std.testing.expect(JS.truthy(JS.get(JS.get(caps.ok, "features").?, "race_enabled").?));
    const sd = handleLine(io, a, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\"}", &state).?;
    try std.testing.expect(JS.truthy(JS.get(sd, "result").?));
    try std.testing.expect(state.shutdown);
}

test "SDK session lifecycle, tools, feature gating and agent spawn" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    env.test_home_override = "/tmp/tokencode-sdk-home2";
    defer env.test_home_override = null;
    fsutil.removeTree(io, "/tmp/tokencode-sdk-home2");
    defer fsutil.removeTree(io, "/tmp/tokencode-sdk-home2");
    fsutil.makePath(io, "/tmp/tokencode-sdk-cwd");
    defer fsutil.removeTree(io, "/tmp/tokencode-sdk-cwd");
    fsutil.writeFile(io, a, "/tmp/tokencode-sdk-cwd/hello.txt", "hi", null) catch {};
    fsutil.writeFile(io, a, "/tmp/tokencode-sdk-home2/config.json", "{\"agents_enabled\":true,\"race_enabled\":false,\"workflows_enabled\":false}\n", null) catch {};
    var p = JS.obj();
    JS.putStr(a, &p, "cwd", "/tmp/tokencode-sdk-cwd") catch {};
    const created = dispatch(io, a, "session.create", p);
    try std.testing.expect(created == .ok);
    const sid = JS.string(created.ok, "id").?;
    var gp = JS.obj();
    JS.putStr(a, &gp, "id", sid) catch {};
    const got = dispatch(io, a, "session.get", gp);
    try std.testing.expect(got == .ok);
    try std.testing.expectEqualStrings(sid, JS.string(got.ok, "id").?);
    const tl = dispatch(io, a, "tools.list", JS.obj());
    try std.testing.expect(tl == .ok);
    try std.testing.expectEqual(@as(usize, 1), JS.get(tl.ok, "tools").?.array.items.len);
    var tp = JS.obj();
    JS.putBool(a, &tp, "extended", true) catch {};
    const tl2 = dispatch(io, a, "tools.list", tp);
    try std.testing.expect(JS.get(tl2.ok, "tools").?.array.items.len >= 9);
    // Race is disabled and must not be advertised/executed.
    var rp = JS.obj();
    JS.putStr(a, &rp, "task", "x") catch {};
    const rr = dispatch(io, a, "race.start", rp);
    try std.testing.expect(rr == .err and rr.err.code == -32001);
    // Agent spawn + status.
    var ap = JS.obj();
    JS.putStr(a, &ap, "definition", "reader") catch {};
    JS.putStr(a, &ap, "task", "inspect") catch {};
    JS.putStr(a, &ap, "cwd", "/tmp/tokencode-sdk-cwd") catch {};
    const sp = dispatch(io, a, "agent.spawn", ap);
    try std.testing.expect(sp == .ok);
    try std.testing.expectEqualStrings("admitted", JS.string(sp.ok, "status").?);
    const aid = JS.string(sp.ok, "id").?;
    var cp = JS.obj();
    JS.putStr(a, &cp, "id", aid) catch {};
    JS.putStr(a, &cp, "cwd", "/tmp/tokencode-sdk-cwd") catch {};
    const can = dispatch(io, a, "agent.cancel", cp);
    try std.testing.expect(can == .ok);
    try std.testing.expectEqualStrings("canceled", JS.string(can.ok, "status").?);
}
