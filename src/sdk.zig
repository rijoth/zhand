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
const scheduler = @import("scheduler.zig");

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
var sdk_notify_enabled = std.atomic.Value(bool).init(false);
var sdk_stream_mutex: Io.Mutex = .init;
var sdk_stream_file: ?Io.File = null;
fn coreIo() Io {
    return sdk_io;
}

fn writeStreamLine(io: Io, file: Io.File, line: []const u8) void {
    sdk_stream_mutex.lockUncancelable(io);
    defer sdk_stream_mutex.unlock(io);
    file.writeStreamingAll(io, line) catch return;
    file.writeStreamingAll(io, "\n") catch {};
}

fn emitRpcNotification(method: []const u8, params: J) void {
    if (!sdk_notify_enabled.load(.acquire)) return;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var o = JS.obj();
    JS.putStr(a, &o, "jsonrpc", "2.0") catch return;
    JS.putStr(a, &o, "method", method) catch return;
    JS.put(a, &o, "params", params) catch return;
    const line = JS.compact(a, o) catch return;
    const io = sdk_io;
    const file = sdk_stream_file orelse Io.File.stdout();
    writeStreamLine(io, file, line);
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
        JS.putBool(a, &o, "pinned", JS.truthy(JS.get(i.data, "pinned") orelse .null)) catch {};
        JS.putBool(a, &o, "archived", JS.truthy(JS.get(i.data, "archived") orelse .null)) catch {};
    } else {
        JS.putStr(a, &o, "title", "") catch {};
        JS.putNull(a, &o, "cwd") catch {};
        JS.putStr(a, &o, "created", "") catch {};
        JS.putBool(a, &o, "interactive", false) catch {};
        JS.putBool(a, &o, "pinned", false) catch {};
        JS.putBool(a, &o, "archived", false) catch {};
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
    const q = std.mem.trim(u8, JS.string(params, "q") orelse JS.string(params, "search") orelse "", " \t\r\n");
    const cwd_filter = JS.string(params, "cwd") orelse "";
    const status_filter = JS.string(params, "status") orelse "";
    const pinned_filter: ?bool = if (JS.get(params, "pinned")) |v| (if (v == .bool) v.bool else null) else null;
    const archived_filter: ?bool = if (JS.get(params, "archived")) |v| (if (v == .bool) v.bool else null) else null;
    const dirs = session.sessionDirs(io, a) catch &.{};
    var matched: std.ArrayList(session.SessionInfo) = .empty;
    defer matched.deinit(a);
    for (dirs) |d| {
        const info = (session.info(io, a, d) catch continue) orelse continue;
        if (cwd_filter.len != 0 and !std.mem.eql(u8, info.cwd() orelse "", cwd_filter)) continue;
        if (status_filter.len != 0 and !std.mem.eql(u8, JS.string(info.meta, "status") orelse "unknown", status_filter)) continue;
        if (pinned_filter) |pf| if (JS.truthy(JS.get(info.data, "pinned") orelse .null) != pf) continue;
        if (archived_filter) |af| if (JS.truthy(JS.get(info.data, "archived") orelse .null) != af) continue;
        if (q.len != 0) {
            const hay_id = std.mem.indexOf(u8, std.ascii.allocLowerString(a, info.id) catch info.id, std.ascii.allocLowerString(a, q) catch q) != null;
            const ltitle = std.ascii.allocLowerString(a, info.title) catch info.title;
            const lq = std.ascii.allocLowerString(a, q) catch q;
            const hay_title = std.mem.indexOf(u8, ltitle, lq) != null;
            const lcwd = std.ascii.allocLowerString(a, info.cwd() orelse "") catch "";
            const hay_cwd = std.mem.indexOf(u8, lcwd, lq) != null;
            if (!(hay_id or hay_title or hay_cwd)) continue;
        }
        matched.append(a, info) catch {};
    }
    std.mem.sort(session.SessionInfo, matched.items, {}, struct {
        fn less(_: void, x: session.SessionInfo, y: session.SessionInfo) bool {
            if (x.updated != y.updated) return x.updated > y.updated;
            return std.mem.lessThan(u8, x.id, y.id);
        }
    }.less);
    const total = matched.items.len;
    const start = @min(cursor, total);
    const end = @min(start + limit, total);
    var arr = JS.arr(a);
    for (matched.items[start..end]) |si| arr.array.append(sessionInfoJ(io, a, si.path)) catch {};
    var o = JS.obj();
    JS.put(a, &o, "sessions", arr) catch {};
    JS.putInt(a, &o, "total", @intCast(total)) catch {};
    JS.putInt(a, &o, "limit", @intCast(limit)) catch {};
    if (end < total) JS.putStr(a, &o, "next_cursor", std.fmt.allocPrint(a, "{d}", .{end}) catch "") catch {} else JS.putNull(a, &o, "next_cursor") catch {};
    if (q.len != 0) JS.putStr(a, &o, "query", q) catch {};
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
    if (std.mem.eql(u8, method, "session.search")) {
        const q = std.mem.trim(u8, JS.string(params, "q") orelse JS.string(params, "search") orelse "", " \t\r\n");
        if (q.len == 0) return errFmt(a, -32602, "session.search needs q", .{});
        return ok(listSessions(io, a, params));
    }
    if (std.mem.eql(u8, method, "session.update")) {
        const id = JS.string(params, "id") orelse return errFmt(a, -32602, "session.update needs id", .{});
        const dir = resolveSession(io, a, id) orelse return errFmt(a, -32004, "session not found", .{});
        const path = std.fs.path.join(a, &.{ dir, "session.json" }) catch return errFmt(a, -32603, "out of memory", .{});
        var data = fsutil.readJson(io, a, path) orelse return errFmt(a, -32603, "session metadata is unreadable", .{});
        if (data != .object) return errFmt(a, -32603, "session metadata is not an object", .{});
        var changed = JS.arr(a);
        if (JS.get(params, "title")) |v| {
            if (v == .string) {
                const title = providers.utf8Take(std.mem.trim(u8, v.string, " \t\r\n"), 200);
                JS.putStr(a, &data, "title", title) catch {};
                changed.array.append(JS.str("title")) catch {};
            } else if (v == .null) {
                _ = data.object.orderedRemove("title");
                changed.array.append(JS.str("title")) catch {};
            } else return errFmt(a, -32602, "session.update title must be a string or null", .{});
        }
        for ([_][]const u8{ "pinned", "archived" }) |key| {
            if (JS.get(params, key)) |v| {
                if (v != .bool) return errFmt(a, -32602, "session.update {s} must be a boolean", .{key});
                JS.putBool(a, &data, key, v.bool) catch {};
                changed.array.append(JS.str(key)) catch {};
            }
        }
        if (JS.get(params, "config")) |cv| {
            if (cv != .object) return errFmt(a, -32602, "session.update config must be an object", .{});
            const cfg_path = std.fs.path.join(a, &.{ dir, "config.json" }) catch return errFmt(a, -32603, "out of memory", .{});
            var cfg_j = fsutil.readJson(io, a, cfg_path) orelse JS.obj();
            if (cfg_j != .object) cfg_j = JS.obj();
            const allowed_keys = [_][]const u8{ "model", "reasoning_effort", "max_turns", "compaction", "progress_updates", "extended_tools", "mcp_tools", "sandbox_profile", "workspace_read_only", "context_window", "max_output_tokens", "request_extra" };
            var touched = false;
            var cit = cv.object.iterator();
            while (cit.next()) |e| {
                var ok_key = false;
                for (allowed_keys) |k| if (std.mem.eql(u8, k, e.key_ptr.*)) {
                    ok_key = true;
                };
                if (!ok_key) return errFmt(a, -32602, "that config key cannot be changed through API v1", .{});
                if (e.value_ptr.* == .null) _ = cfg_j.object.orderedRemove(e.key_ptr.*) else JS.put(a, &cfg_j, e.key_ptr.*, e.value_ptr.*) catch {};
                touched = true;
            }
            if (touched) {
                fsutil.atomicWriteJson(io, a, cfg_path, cfg_j, null) catch return errFmt(a, -32603, "could not save session config", .{});
                changed.array.append(JS.str("config")) catch {};
            }
        }
        if (changed.array.items.len == 0) return errFmt(a, -32602, "session.update needs title, pinned, archived, or config", .{});
        fsutil.atomicWriteJson(io, a, path, data, null) catch return errFmt(a, -32603, "could not save session metadata", .{});
        const info = sessionInfoJ(io, a, dir);
        var out = JS.clone(a, info) catch JS.obj();
        JS.put(a, &out, "session", info) catch {};
        JS.put(a, &out, "updated_fields", changed) catch {};
        return ok(out);
    }
    if (std.mem.eql(u8, method, "session.delete")) {
        const id = JS.string(params, "id") orelse return errFmt(a, -32602, "session.delete needs id", .{});
        const dir = resolveSession(io, a, id) orelse return errFmt(a, -32004, "session not found", .{});
        const sid = std.fs.path.basename(dir);
        const trash = session.removeToTrash(io, a, dir, sid) catch |e| return errFmt(a, -32603, "could not delete session: {s}", .{@errorName(e)});
        var o = JS.obj();
        JS.putBool(a, &o, "deleted", true) catch {};
        JS.putStr(a, &o, "id", sid) catch {};
        JS.putStr(a, &o, "trash", trash) catch {};
        return ok(o);
    }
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
    if (std.mem.eql(u8, method, "agent.resume")) {
        const id = JS.string(params, "id") orelse return errFmt(a, -32602, "agent.resume needs id", .{});
        if (mgr.find(id) == null) return errFmt(a, -32004, "agent not found", .{});
        const p = JS.string(params, "policy") orelse "never";
        const policy = agents.ResumePolicy.parse(p) orelse return errFmt(a, -32602, "agent.resume policy must be never or retry_interrupted", .{});
        switch (mgr.resumeWithPolicy(id, policy)) {
            .ok => {},
            .err => |m| return errFmt(a, -32000, "{s}", .{m}),
        }
        mgr.save() catch {};
        return ok(mgr.recordJ(mgr.find(id).?));
    }
    if (std.mem.eql(u8, method, "agent.cleanup")) {
        if (JS.string(params, "id")) |id| {
            switch (mgr.cleanupRecord(id)) {
                .ok => |rec| return ok(rec),
                .err => |m| return errFmt(a, -32000, "{s}", .{m}),
            }
        }
        return ok(mgr.cleanupOrphans());
    }
    if (std.mem.eql(u8, method, "agent.gc")) {
        var policy = agents.GcPolicy{};
        if (JS.get(params, "retain_days")) |x| policy.retain_days = JS.number(x) orelse policy.retain_days;
        if (JS.get(params, "keep_latest")) |x| policy.keep_latest = @intCast(@max(0, JS.intOf(x)));
        if (JS.get(params, "max_bytes")) |x| policy.max_bytes = @intCast(@max(0, JS.intOf(x)));
        policy.dry_run = JS.flag(params, "dry_run", false);
        return ok(mgr.gc(policy));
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
    if (std.mem.eql(u8, method, "race.gc")) {
        var policy = race.GcPolicy{};
        if (JS.get(params, "retain_days")) |x| policy.retain_days = JS.number(x) orelse policy.retain_days;
        if (JS.get(params, "keep_latest")) |x| policy.keep_latest = @intCast(@max(0, JS.intOf(x)));
        if (JS.get(params, "max_bytes")) |x| policy.max_bytes = @intCast(@max(0, JS.intOf(x)));
        policy.dry_run = JS.flag(params, "dry_run", false);
        return switch (race.gc(io, a, policy)) {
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
        const limit_i = JS.intField(params, "limit");
        const limit: usize = if (limit_i > 0) @intCast(@min(limit_i, 200)) else 100;
        const cursor: usize = blk: {
            if (JS.string(params, "cursor")) |c| break :blk std.fmt.parseInt(usize, c, 10) catch 0;
            break :blk 0;
        };
        const total = list.len;
        const start = @min(cursor, total);
        const end = @min(start + limit, total);
        var o = JS.obj();
        JS.put(a, &o, "approvals", permissions.approvalsListJ(a, list[start..end])) catch {};
        JS.putInt(a, &o, "total", @intCast(total)) catch {};
        JS.putInt(a, &o, "limit", @intCast(limit)) catch {};
        if (end < total) JS.putStr(a, &o, "next_cursor", std.fmt.allocPrint(a, "{d}", .{end}) catch "") catch {} else JS.putNull(a, &o, "next_cursor") catch {};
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

pub const StdioHandlerFn = *const fn (ctx: ?*anyopaque, io: Io, a: Allocator, method: []const u8, params: J) CallResult;

pub const StdioOptions = struct {
    /// Optional file paths for hermetic tests; defaults are stdin/stdout.
    in_path: ?[]const u8 = null,
    out_path: ?[]const u8 = null,
    /// Bounded concurrent request handlers.
    max_in_flight: usize = 16,
    /// Bounded pending queue; the reader blocks (backpressure) when full.
    queue_capacity: usize = 64,
    /// Grace period for in-flight requests to drain after shutdown/EOF before cancellation.
    drain_timeout_ms: u64 = 5000,
    /// Test/embedding hook; null uses the built-in `dispatch`.
    handler: ?StdioHandlerFn = null,
    handler_ctx: ?*anyopaque = null,
};

const ServerHandler = struct {
    func: StdioHandlerFn,
    ctx: ?*anyopaque,
};

const ServerJob = struct {
    arena: std.heap.ArenaAllocator,
    method: []const u8,
    params: J,
    id: J,
    has_id: bool,
    key: []const u8 = "",
    cancel: std.atomic.Value(bool) = .init(false),
};

const ServerShared = struct {
    io: Io,
    out: Io.File,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    queue: std.ArrayList(*ServerJob) = .empty,
    active: std.StringHashMapUnmanaged(*ServerJob) = .empty,
    active_jobs: usize = 0,
    queue_cap: usize = 64,
    reader_done: bool = false,
    stopping: bool = false,
    drain_timeout_ms: u64 = 5000,
    handler: ?ServerHandler = null,

    fn sendLine(self: *ServerShared, line: []const u8) void {
        // Share the process-level stream lock with notification emission so protocol lines
        // can never interleave on stdout.
        writeStreamLine(self.io, self.out, line);
    }

    fn sendResponse(self: *ServerShared, a: Allocator, id: J, result: CallResult) void {
        const resp = rpcResponse(a, id, result);
        const line = JS.compact(a, resp) catch return;
        self.sendLine(line);
    }

    fn cancelByKey(self: *ServerShared, key: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        if (self.active.get(key)) |job| job.cancel.store(true, .release);
        self.mutex.unlock(self.io);
    }

    fn waitWorkers(self: *ServerShared) void {
        self.mutex.lockUncancelable(self.io);
        self.reader_done = true;
        self.cond.broadcast(self.io);
        const timeout_s = @as(f64, @floatFromInt(self.drain_timeout_ms)) / 1000.0;
        const deadline = core.now() + timeout_s;
        while (self.active_jobs > 0 and core.now() < deadline) {
            self.mutex.unlock(self.io);
            self.io.sleep(.fromMilliseconds(2), .awake) catch {};
            self.mutex.lockUncancelable(self.io);
        }
        if (self.active_jobs > 0) {
            // Grace period expired: request cancellation of every queued/running job and wait
            // for handlers to observe their per-request token and return cleanly.
            var it = self.active.iterator();
            while (it.next()) |e| e.value_ptr.*.cancel.store(true, .release);
            self.cond.broadcast(self.io);
            while (self.active_jobs > 0) {
                self.mutex.unlock(self.io);
                self.io.sleep(.fromMilliseconds(2), .awake) catch {};
                self.mutex.lockUncancelable(self.io);
            }
        }
        self.stopping = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }
};

fn serverWorker(shared: *ServerShared) void {
    const io = shared.io;
    while (true) {
        shared.mutex.lockUncancelable(io);
        while (shared.queue.items.len == 0 and !shared.reader_done and !shared.stopping) {
            shared.cond.waitUncancelable(io, &shared.mutex);
        }
        if (shared.queue.items.len == 0) {
            shared.mutex.unlock(io);
            return;
        }
        const job = shared.queue.orderedRemove(0);
        shared.mutex.unlock(io);
        const ja = job.arena.allocator();
        var res: CallResult = undefined;
        if (job.cancel.load(.acquire) or core.cancel_requested.load(.acquire)) {
            res = .{ .err = .{ .code = -32800, .message = "request cancelled" } };
        } else {
            core.setRequestCancel(&job.cancel);
            res = if (shared.handler) |h| h.func(h.ctx, io, ja, job.method, job.params) else dispatch(io, ja, job.method, job.params);
            core.setRequestCancel(null);
            if (job.cancel.load(.acquire) or core.cancel_requested.load(.acquire)) res = .{ .err = .{ .code = -32800, .message = "request cancelled" } };
        }
        if (job.has_id) shared.sendResponse(ja, job.id, res);
        shared.mutex.lockUncancelable(io);
        if (job.key.len != 0) _ = shared.active.remove(job.key);
        if (shared.active_jobs > 0) shared.active_jobs -= 1;
        shared.cond.broadcast(io);
        shared.mutex.unlock(io);
        job.arena.deinit();
        std.heap.c_allocator.destroy(job);
    }
}

const ShutdownRequest = struct {
    arena: std.heap.ArenaAllocator,
    has_id: bool,
    id: J,
};

fn destroyShutdown(req: *ShutdownRequest) void {
    req.arena.deinit();
}

fn serverReadFailure(shared: *ServerShared, msg: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    shared.sendResponse(a, .null, .{ .err = .{ .code = -32700, .message = msg } });
}

pub fn runStdioWith(io: Io, a: Allocator, options: StdioOptions) i32 {
    const in_file: Io.File = if (options.in_path) |p|
        Io.Dir.cwd().openFile(io, p, .{}) catch return 1
    else
        Io.File.stdin();
    defer if (options.in_path != null) in_file.close(io);
    const out_file: Io.File = if (options.out_path) |p|
        Io.Dir.cwd().createFile(io, p, .{ .truncate = true }) catch return 1
    else
        Io.File.stdout();
    defer if (options.out_path != null) out_file.close(io);

    var shared = ServerShared{
        .io = io,
        .out = out_file,
        .queue_cap = @max(1, options.queue_capacity),
        .drain_timeout_ms = options.drain_timeout_ms,
        .handler = if (options.handler) |h| .{ .func = h, .ctx = options.handler_ctx } else null,
    };
    sdk_io = io;
    sdk_notify_enabled.store(true, .release);
    sdk_stream_mutex.lockUncancelable(io);
    sdk_stream_file = out_file;
    sdk_stream_mutex.unlock(io);
    defer {
        sdk_notify_enabled.store(false, .release);
        sdk_stream_mutex.lockUncancelable(io);
        sdk_stream_file = null;
        sdk_stream_mutex.unlock(io);
        shared.queue.deinit(std.heap.c_allocator);
        shared.active.deinit(std.heap.c_allocator);
    }

    const worker_cap = 64;
    const n_workers = @min(@max(1, options.max_in_flight), worker_cap);
    var threads: [worker_cap]std.Thread = undefined;
    var spawned: usize = 0;
    for (0..n_workers) |_| {
        threads[spawned] = std.Thread.spawn(.{}, serverWorker, .{&shared}) catch break;
        spawned += 1;
    }
    if (spawned == 0) return 1;
    defer for (threads[0..spawned]) |t| t.join();

    const rbuf = a.alloc(u8, MAX_LINE + 2) catch return 1;
    defer a.free(rbuf);
    var reader = in_file.reader(io, rbuf);
    var shutdown: ?ShutdownRequest = null;
    defer if (shutdown) |*s| destroyShutdown(s);

    while (true) {
        const maybe_line = reader.interface.takeDelimiter('\n') catch |e| {
            if (e == error.StreamTooLong) serverReadFailure(&shared, "request line too long") else serverReadFailure(&shared, "read error");
            break;
        };
        const line = maybe_line orelse break;
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;

        var line_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        const ja = line_arena.allocator();
        const parsed = JS.parse(ja, trimmed) catch {
            shared.sendResponse(ja, .null, .{ .err = .{ .code = -32700, .message = "parse error" } });
            line_arena.deinit();
            continue;
        };
        if (parsed != .object) {
            shared.sendResponse(ja, .null, .{ .err = .{ .code = -32600, .message = "invalid request" } });
            line_arena.deinit();
            continue;
        }
        const has_id = JS.get(parsed, "id") != null;
        const id: J = JS.get(parsed, "id") orelse .null;
        const version_ok = std.mem.eql(u8, JS.string(parsed, "jsonrpc") orelse "", "2.0");
        const method_opt = JS.string(parsed, "method");
        if (!version_ok or method_opt == null) {
            if (has_id) shared.sendResponse(ja, id, .{ .err = .{ .code = -32600, .message = if (!version_ok) "jsonrpc must be \"2.0\"" else "missing method" } });
            line_arena.deinit();
            continue;
        }
        const method = method_opt.?;
        const params = JS.get(parsed, "params") orelse JS.obj();
        if (std.mem.eql(u8, method, "notifications/cancelled") or std.mem.eql(u8, method, "$/cancelRequest")) {
            const cancel_id = JS.get(params, "requestId") orelse JS.get(params, "id");
            if (cancel_id) |cid| {
                if (JS.compact(ja, cid)) |key| shared.cancelByKey(key) else |_| {}
            }
            line_arena.deinit();
            continue;
        }
        if (std.mem.eql(u8, method, "shutdown")) {
            shutdown = .{ .arena = line_arena, .has_id = has_id, .id = id };
            break;
        }
        const job = std.heap.c_allocator.create(ServerJob) catch {
            line_arena.deinit();
            return 1;
        };
        job.* = .{
            .arena = line_arena,
            .method = method,
            .params = params,
            .id = id,
            .has_id = has_id,
        };
        // Bounded pending queue: block the reader (transport backpressure) when full.
        shared.mutex.lockUncancelable(io);
        while (shared.queue.items.len >= shared.queue_cap and !shared.stopping) {
            shared.cond.waitUncancelable(io, &shared.mutex);
        }
        if (shared.stopping) {
            shared.mutex.unlock(io);
            job.arena.deinit();
            std.heap.c_allocator.destroy(job);
            break;
        }
        if (has_id) {
            job.key = JS.compact(job.arena.allocator(), id) catch "";
            if (job.key.len != 0) shared.active.put(std.heap.c_allocator, job.key, job) catch {};
        }
        shared.queue.append(std.heap.c_allocator, job) catch {
            if (job.key.len != 0) _ = shared.active.remove(job.key);
            shared.mutex.unlock(io);
            job.arena.deinit();
            std.heap.c_allocator.destroy(job);
            break;
        };
        shared.active_jobs += 1;
        shared.cond.signal(io);
        shared.mutex.unlock(io);
    }

    // Shutdown/EOF: drain bounded workers, then cancel anything still outstanding.
    shared.waitWorkers();
    for (threads[0..spawned]) |t| t.join();
    spawned = 0;
    if (shutdown) |*s| {
        var ok_obj = JS.obj();
        JS.putBool(s.arena.allocator(), &ok_obj, "ok", true) catch {};
        if (s.has_id) shared.sendResponse(s.arena.allocator(), s.id, .{ .ok = ok_obj });
    }
    return 0;
}

pub fn runStdio(io: Io, a: Allocator) i32 {
    return runStdioWith(io, a, .{});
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

test "stdio JSON-RPC handles concurrent requests, notifications/cancelled and ordered shutdown" {
    const io = std.testing.io;
    core.clear();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const in_path = "/tmp/tokencode-sdk-stdio-conc-in.jsonl";
    const out_path = "/tmp/tokencode-sdk-stdio-conc-out.jsonl";
    defer fsutil.removeFile(io, in_path);
    defer fsutil.removeFile(io, out_path);

    const Handler = struct {
        io: Io,
        mutex: Io.Mutex = .init,
        active: usize = 0,
        max_active: usize = 0,
        echos: std.atomic.Value(usize) = .init(0),
        fn handle(ctx: ?*anyopaque, io2: Io, alloc: Allocator, method: []const u8, params: J) CallResult {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, method, "test.wait")) {
                var spin: usize = 0;
                while (spin < 1000 and !core.requested()) : (spin += 1) {
                    io2.sleep(.fromMilliseconds(2), .awake) catch {};
                }
                return ok(JS.obj());
            }
            if (std.mem.eql(u8, method, "test.echo")) {
                _ = self.echos.fetchAdd(1, .acq_rel);
                self.mutex.lockUncancelable(io2);
                self.active += 1;
                if (self.active > self.max_active) self.max_active = self.active;
                // Barrier: both concurrent echo handlers must be active together before either
                // returns, proving real request concurrency deterministically.
                var spin: usize = 0;
                while (self.active < 2 and spin < 300) : (spin += 1) {
                    self.mutex.unlock(io2);
                    io2.sleep(.fromMilliseconds(1), .awake) catch {};
                    self.mutex.lockUncancelable(io2);
                }
                if (self.active > 0) self.active -= 1;
                self.mutex.unlock(io2);
                var o = JS.obj();
                JS.put(alloc, &o, "v", JS.get(params, "v") orelse .null) catch {};
                return ok(o);
            }
            return errFmt(alloc, -32601, "unknown test method", .{});
        }
    };
    var handler = Handler{ .io = io };
    const input =
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"test.wait\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"test.echo\",\"params\":{\"v\":\"hello\"}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"test.echo\",\"params\":{\"v\":\"world\"}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1,\"reason\":\"user\"}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":\"w2\",\"method\":\"test.wait\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":\"w2\"}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"shutdown\"}\n";
    fsutil.writeFile(io, a, in_path, input, null) catch return error.TestUnexpectedResult;
    const rc = runStdioWith(io, a, .{
        .in_path = in_path,
        .out_path = out_path,
        .max_in_flight = 2,
        .queue_capacity = 4,
        .drain_timeout_ms = 500,
        .handler = Handler.handle,
        .handler_ctx = @ptrCast(&handler),
    });
    try std.testing.expectEqual(@as(i32, 0), rc);
    try std.testing.expectEqual(@as(usize, 2), handler.echos.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), handler.max_active);
    const raw = fsutil.readFileNoLimit(io, a, out_path) orelse "";
    var seen_wait1 = false;
    var seen_wait2 = false;
    var seen_echo2 = false;
    var seen_echo3 = false;
    var seen_shutdown = false;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r\n");
        if (t.len == 0) continue;
        const msg = JS.parseMaybe(a, t) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("2.0", JS.string(msg, "jsonrpc").?);
        const idv = JS.get(msg, "id") orelse return error.TestUnexpectedResult;
        if (idv == .integer and idv.integer == 1) {
            const err = JS.get(msg, "error") orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(i64, -32800), JS.intField(err, "code"));
            seen_wait1 = true;
        } else if (idv == .string and std.mem.eql(u8, idv.string, "w2")) {
            const err = JS.get(msg, "error") orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(i64, -32800), JS.intField(err, "code"));
            seen_wait2 = true;
        } else if (idv == .integer and idv.integer == 2) {
            const res = JS.get(msg, "result") orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("hello", JS.string(res, "v").?);
            seen_echo2 = true;
        } else if (idv == .integer and idv.integer == 3) {
            const res = JS.get(msg, "result") orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("world", JS.string(res, "v").?);
            seen_echo3 = true;
        } else if (idv == .integer and idv.integer == 4) {
            try std.testing.expect(JS.truthy(JS.get(JS.get(msg, "result").?, "ok").?));
            seen_shutdown = true;
        }
    }
    try std.testing.expect(seen_wait1 and seen_wait2 and seen_echo2 and seen_echo3 and seen_shutdown);
}

test "stdio JSON-RPC bounds workers and cancels slow requests after shutdown grace" {
    const io = std.testing.io;
    core.clear();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const in_path = "/tmp/tokencode-sdk-stdio-drain-in.jsonl";
    const out_path = "/tmp/tokencode-sdk-stdio-drain-out.jsonl";
    defer fsutil.removeFile(io, in_path);
    defer fsutil.removeFile(io, out_path);

    const Handler = struct {
        io: Io,
        mutex: Io.Mutex = .init,
        active: usize = 0,
        max_active: usize = 0,
        quick: bool = false,
        total: std.atomic.Value(usize) = .init(0),
        fn handle(ctx: ?*anyopaque, io2: Io, alloc: Allocator, method: []const u8, params: J) CallResult {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = method;
            _ = self.io;
            _ = self.total.fetchAdd(1, .acq_rel);
            self.mutex.lockUncancelable(io2);
            self.active += 1;
            if (self.active > self.max_active) self.max_active = self.active;
            self.mutex.unlock(io2);
            if (self.quick) {
                io2.sleep(.fromMilliseconds(6), .awake) catch {};
            } else {
                var spin: usize = 0;
                while (spin < 500 and !core.requested()) : (spin += 1) {
                    io2.sleep(.fromMilliseconds(2), .awake) catch {};
                }
            }
            self.mutex.lockUncancelable(io2);
            if (self.active > 0) self.active -= 1;
            self.mutex.unlock(io2);
            var o = JS.obj();
            JS.put(alloc, &o, "n", JS.get(params, "n") orelse .null) catch {};
            return ok(o);
        }
    };

    // 8 quick requests with 2 workers and a 2-slot queue: all complete, no more than 2 at once.
    var quick = Handler{ .io = io, .quick = true };
    var qinput: std.ArrayList(u8) = .empty;
    defer qinput.deinit(std.testing.allocator);
    for (1..9) |i| {
        var req_o = JS.obj();
        JS.putStr(a, &req_o, "jsonrpc", "2.0") catch {};
        JS.putInt(a, &req_o, "id", @intCast(i)) catch {};
        JS.putStr(a, &req_o, "method", "test.slow") catch {};
        var req_p = JS.obj();
        JS.putInt(a, &req_p, "n", @intCast(i)) catch {};
        JS.put(a, &req_o, "params", req_p) catch {};
        const line = JS.compact(a, req_o) catch "";
        qinput.appendSlice(std.testing.allocator, line) catch {};
        qinput.append(std.testing.allocator, '\n') catch {};
    }
    qinput.appendSlice(std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"shutdown\"}\n") catch {};
    fsutil.writeFile(io, a, in_path, qinput.items, null) catch return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, 0), runStdioWith(io, a, .{
        .in_path = in_path,
        .out_path = out_path,
        .max_in_flight = 2,
        .queue_capacity = 2,
        .drain_timeout_ms = 500,
        .handler = Handler.handle,
        .handler_ctx = @ptrCast(&quick),
    }));
    try std.testing.expectEqual(@as(usize, 8), quick.total.load(.acquire));
    try std.testing.expect(quick.max_active <= 2);
    try std.testing.expectEqual(@as(usize, 2), quick.max_active);
    const qraw = fsutil.readFileNoLimit(io, a, out_path) orelse "";
    var qcount: usize = 0;
    var qit = std.mem.splitScalar(u8, qraw, '\n');
    while (qit.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r\n");
        if (t.len == 0) continue;
        const msg = JS.parseMaybe(a, t) orelse return error.TestUnexpectedResult;
        qcount += 1;
        if (JS.intField(msg, "id") == 9) {
            try std.testing.expect(JS.truthy(JS.get(JS.get(msg, "result").?, "ok").?));
        } else {
            const res = JS.get(msg, "result") orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(JS.intField(msg, "id"), JS.intField(res, "n"));
        }
    }
    try std.testing.expectEqual(@as(usize, 9), qcount);

    // Three slow requests + shutdown with a short grace: handlers observe their request token,
    // return, and all responses are written as clean JSON-RPC cancellation errors.
    var slow = Handler{ .io = io };
    fsutil.writeFile(io, a, in_path, "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"test.slow\"}\n{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"test.slow\"}\n{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"test.slow\"}\n{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"shutdown\"}\n", null) catch return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, 0), runStdioWith(io, a, .{
        .in_path = in_path,
        .out_path = out_path,
        .max_in_flight = 2,
        .queue_capacity = 8,
        .drain_timeout_ms = 15,
        .handler = Handler.handle,
        .handler_ctx = @ptrCast(&slow),
    }));
    // Two handlers were running; the third queued request is canceled before dispatch.
    try std.testing.expectEqual(@as(usize, 2), slow.total.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), slow.max_active);
    const sraw = fsutil.readFileNoLimit(io, a, out_path) orelse "";
    var canceled_count: usize = 0;
    var shutdown_seen = false;
    var sit = std.mem.splitScalar(u8, sraw, '\n');
    while (sit.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r\n");
        if (t.len == 0) continue;
        const msg = JS.parseMaybe(a, t) orelse return error.TestUnexpectedResult;
        if (JS.intField(msg, "id") == 14) {
            try std.testing.expect(JS.truthy(JS.get(JS.get(msg, "result").?, "ok").?));
            shutdown_seen = true;
        } else {
            const err = JS.get(msg, "error") orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(i64, -32800), JS.intField(err, "code"));
            canceled_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), canceled_count);
    try std.testing.expect(shutdown_seen);
}
