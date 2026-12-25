//! The runtime: one loop that sends the conversation to the model, runs the tools it calls, and appends the
//! results; the model decides everything else, including what stays in its context.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const config = @import("config.zig");
const providers = @import("providers.zig");
const failures = @import("failures.zig");
const transcript = @import("transcript.zig");
const compaction = @import("compaction.zig");
const pricing = @import("pricing.zig");
const shellenv = @import("shellenv.zig");
const hooks = @import("hooks.zig");
const trace_mod = @import("trace.zig");
const auth = @import("auth.zig");
const progress = @import("progress.zig");
const core = @import("core.zig");
const env = @import("env.zig");
const fsutil = @import("fsutil.zig");
const process = @import("process.zig");
const session = @import("session.zig");
const tools_mod = @import("tools.zig");
const network_mod = @import("network.zig");
const mcp_mod = @import("mcp.zig");
const features = @import("features.zig");
const settings_mod = @import("settings.zig");
const sandbox = @import("sandbox.zig");
const permissions = @import("permissions.zig");
const scheduler = @import("scheduler.zig");
const skills_mod = @import("skills.zig");

pub const VERSION = "0.2.3";
const RETRY_DELAY_S: f64 = 0.2;
const CONNECTION_RETRY_DELAY_S: f64 = 5.0;
const LOCAL_REFUSED_TRIES: u32 = 3;
const WHOLE_OUTPUT_BYTES: u64 = 4_000_000;
pub const NO_RESULT = "[harness] this tool call has no result: the agent process stopped before it returned";

pub const Stop = union(enum) {
    cancelled,
    model: failures.ModelError,
    need_login: []const u8,
};

pub const Outcome = struct {
    status: []const u8,
    summary: []const u8,
};

pub const Observer = struct {
    ctx: *anyopaque,
    cb: *const fn (ctx: *anyopaque, kind: []const u8, data: J) void,
};

pub const Queued = struct { text: []const u8, images: J };

/// Frees a JSON value allocated from `a` by `JS.clone`.
fn freeJAllocated(a: Allocator, v: J) void {
    switch (v) {
        .string => |s| a.free(s),
        .number_string => |s| a.free(s),
        .array => |arr| {
            var copy = arr;
            for (copy.items) |item| freeJAllocated(a, item);
            copy.deinit();
        },
        .object => |obj| {
            var copy = obj;
            var it = copy.iterator();
            while (it.next()) |entry| {
                a.free(entry.key_ptr.*);
                freeJAllocated(a, entry.value_ptr.*);
            }
            copy.deinit(a);
        },
        else => {},
    }
}

fn freeQueuedC(q: Queued) void {
    const ca = std.heap.c_allocator;
    ca.free(q.text);
    freeJAllocated(ca, q.images);
}

const SummaryRequest = struct {
    prompt: []const u8,
    cfg: config.Config,
    items: []J,
    request_ends: std.ArrayList(usize) = .empty,
};

const SendOutcome = union(enum) {
    ok: J,
    err: providers.SendError,
};

const SummaryFailure = union(enum) {
    ok: []const u8,
    stop: Stop,
    unusable: []const u8,
};

const BashResult = union(enum) {
    ok: []const u8,
    cancelled,
    io_error: []const u8,
};

fn user_name(a: Allocator) []const u8 {
    for ([_][]const u8{ "LOGNAME", "USER", "LNAME", "USERNAME" }) |var_name| {
        if (env.get(var_name)) |v| {
            if (v.len != 0) return a.dupe(u8, v) catch "user";
        }
    }
    if (std.c.getpwuid(std.c.getuid())) |pw| {
        if (pw.name) |name| return a.dupe(u8, std.mem.span(name)) catch "the current user";
    }
    return "the current user";
}

fn retryDelay(io: Io, a: Allocator, attempt: u32) f64 {
    var bytes: [2]u8 = undefined;
    io.random(&bytes);
    const r = (@as(u32, bytes[0]) << 8 | bytes[1]);
    const jitter = 0.9 + 0.2 * (@as(f64, @floatFromInt(r)) / 65535.0);
    _ = a;
    return RETRY_DELAY_S * std.math.pow(f64, 2.0, @floatFromInt(@min(attempt, 32))) * jitter;
}

fn interruptedProblem() []const u8 {
    return "the connection was cut before the reply was finished";
}

fn exchangeSending(ctx: *anyopaque, a: Allocator, body: J, key: []const u8, cache_points: ?[]const usize) void {
    const ag: *Agent = @ptrCast(@alignCast(ctx));
    ag.req = ag.trace.request(body, key, ag.turn(), cache_points) catch null;
    _ = a;
}

fn exchangeOnStream(ctx: *anyopaque, a: Allocator, kind: []const u8, data: J) ?providers.SendError {
    const ag: *Agent = @ptrCast(@alignCast(ctx));
    if (core.requested()) return .cancelled;
    if (ag.compacting) return null;
    if (std.mem.eql(u8, kind, "response.reasoning_summary_text.delta")) {
        const delta = JS.string(data, "delta") orelse "";
        ag.summary_buf.appendSlice(a, delta) catch {};
    } else if (std.mem.eql(u8, kind, "response.reasoning_summary_part.done") and ag.summary_buf.items.len != 0) {
        const summary = ag.a.dupe(u8, ag.summary_buf.items) catch "";
        ag.summary_buf.clearRetainingCapacity();
        var fields = JS.obj();
        JS.putStr(ag.a, &fields, "text", summary) catch {};
        if (ag.req) |n| ag.trace.note(n, "summary", fields) catch {};
        ag.pending_summaries.append(ag.a, ag.a.dupe(u8, providers.utf8Take(summary, 20000)) catch "") catch {};
    }
    var out = JS.obj();
    JS.putStr(ag.a, &out, "event", kind) catch {};
    JS.put(ag.a, &out, "data", data) catch {};
    ag.observe("stream", out);
    return null;
}

fn exchangeCancelled(ctx: *anyopaque) bool {
    _ = ctx;
    return core.requested();
}

const agent_exchange_vtable: providers.Exchange.VTable = .{
    .sending = exchangeSending,
    .on_stream = exchangeOnStream,
    .cancelled = exchangeCancelled,
};

pub const Agent = struct {
    io: Io,
    a: Allocator,
    h: []const u8,
    log_dir: []const u8,
    state_dir: []const u8,
    out_dir: []const u8,
    cfg: config.Config = undefined,
    prompt: []const u8 = "",
    items: J,
    transcript_sha: []const u8 = "",
    saved_len: usize = 0,
    saved_bytes: usize = 0,
    edited_pending: bool = false,
    context_est: ?i64 = null,
    notes: std.ArrayList([]const u8) = .empty,
    inbox: std.ArrayList(Queued) = .empty,
    inbox_mutex: Io.Mutex = .init,
    meta: J,
    trace: trace_mod.Trace = undefined,
    req: ?i64 = null,
    summary_buf: std.ArrayList(u8) = .empty,
    pending_summaries: std.ArrayList([]const u8) = .empty,
    compacting: bool = false,
    observer: ?Observer = null,
    summary_request: ?SummaryRequest = null,
    request_ends: std.ArrayList(usize) = .empty,
    no_stream_options: bool = false,
    retry_waited: f64 = 0,
    hooks_obj: ?hooks.SessionHooks = null,
    log_to_stderr: bool = true,
    login_hint: []const u8 = "`zhand login`",
    user: []const u8 = "",
    provider: providers.Kind = .responses,
    mcp_cache: []tools_mod.McpTool = &.{},
    mcp_cache_at: f64 = 0,
    mcp_cache_loaded: bool = false,
    mcp_cache_revision: []const u8 = "",
    mcp_registry_revision: []const u8 = "",
    delegate_ctx: ?*anyopaque = null,
    delegate_fn: ?*const fn (ctx: *anyopaque, definition: []const u8, task: []const u8) ?[]const u8 = null,
    permission_agent_name: []const u8 = "default",
    permission_extra: permissions.Policy = .{},
    approval_prompt: ?permissions.Prompt = null,
    tool_gate_ctx: ?*anyopaque = null,
    tool_gate_acquire: ?*const fn (ctx: *anyopaque) bool = null,
    tool_gate_release: ?*const fn (ctx: *anyopaque) void = null,
    skill_policies: std.ArrayList(permissions.Policy) = .empty,
    skill_names: std.ArrayList([]const u8) = .empty,

    pub fn init(io: Io, a: Allocator, root: []const u8) !Agent {
        const log_dir = try std.fs.path.join(a, &.{ root, "log" });
        const state_dir = try std.fs.path.join(a, &.{ root, ".state" });
        const out_dir = try std.fs.path.join(a, &.{ log_dir, "outputs" });
        for ([_][]const u8{ log_dir, state_dir, out_dir }) |d| fsutil.makePath(io, d);
        var meta = JS.obj();
        try JS.putInt(a, &meta, "turn", 0);
        try JS.putFloat(a, &meta, "t0", core.now());
        try JS.putStr(a, &meta, "status", "running");
        try JS.putNull(a, &meta, "finish_summary");
        try JS.putInt(a, &meta, "model_calls", 0);
        try JS.putInt(a, &meta, "input_tokens", 0);
        try JS.putInt(a, &meta, "cached_tokens", 0);
        try JS.putInt(a, &meta, "cache_write_tokens", 0);
        try JS.putInt(a, &meta, "output_tokens", 0);
        try JS.putInt(a, &meta, "reasoning_tokens", 0);
        try JS.putFloat(a, &meta, "cost_usd", 0.0);
        try JS.putInt(a, &meta, "last_context_tokens", 0);
        try JS.putFloat(a, &meta, "model_latency_s", 0.0);
        try JS.putInt(a, &meta, "throttle_waits", 0);
        try JS.putFloat(a, &meta, "throttle_wait_s", 0.0);
        try JS.putInt(a, &meta, "tool_calls", 0);
        try JS.putInt(a, &meta, "bash_calls", 0);
        try JS.putInt(a, &meta, "patches", 0);
        try JS.putInt(a, &meta, "images", 0);
        try JS.putInt(a, &meta, "restarts", 0);
        try JS.putInt(a, &meta, "crashes", 0);
        try JS.putInt(a, &meta, "transcript_edits", 0);
        try JS.putInt(a, &meta, "config_reloads", 0);
        try JS.putInt(a, &meta, "prompt_reloads", 0);
        try JS.putStr(a, &meta, "src_hash", "");
        try JS.putStr(a, &meta, "transcript_sha", "");
        try JS.putStr(a, &meta, "version", VERSION);
        try JS.putBool(a, &meta, "cost_known", true);
        try JS.putStr(a, &meta, "session_id", try core.uuid4Hex(io, a));
        try JS.putNull(a, &meta, "auth");
        const tdir = try trace_mod.traceDir(a, root);
        const tr = try trace_mod.Trace.open(io, a, tdir);
        return .{
            .io = io,
            .a = a,
            .h = root,
            .log_dir = log_dir,
            .state_dir = state_dir,
            .out_dir = out_dir,
            .cfg = try config.Config.defaults(a),
            .items = JS.arr(a),
            .meta = meta,
            .trace = tr,
            .user = user_name(a),
        };
    }

    pub fn setObserver(self: *Agent, observer: Observer) void {
        self.observer = observer;
    }

    fn mcpEnabled(self: *Agent) bool {
        return features.enabledConfig(self.cfg, .mcp_tools);
    }

    fn refreshMcpTools(self: *Agent) []const tools_mod.McpTool {
        if (!self.mcpEnabled()) {
            self.mcp_registry_revision = "";
            JS.putStr(self.a, &self.meta, "mcp_registry_revision", "") catch {};
            return &.{};
        }
        const now = core.now();
        const settings_j = settings_mod.loadSettings(self.io, self.a);
        const revision = mcp_mod.registryRevision(self.a, settings_j) catch "";
        const changed = !std.mem.eql(u8, revision, self.mcp_cache_revision);
        if (self.mcp_cache_loaded and !changed and now - self.mcp_cache_at < 10.0) return self.mcp_cache;
        const was_loaded = self.mcp_cache_loaded;
        self.mcp_registry_revision = revision;
        self.mcp_cache_revision = revision;
        self.mcp_cache = tools_mod.listMcpTools(self.io, self.a, settings_j, 8.0);
        self.mcp_cache_at = now;
        self.mcp_cache_loaded = true;
        JS.putStr(self.a, &self.meta, "mcp_registry_revision", revision) catch {};
        JS.putInt(self.a, &self.meta, "mcp_registry_tools", @intCast(self.mcp_cache.len)) catch {};
        if (changed or !was_loaded) {
            var rf = JS.obj();
            JS.putStr(self.a, &rf, "revision", revision) catch {};
            JS.putInt(self.a, &rf, "tools", @intCast(self.mcp_cache.len)) catch {};
            JS.putBool(self.a, &rf, "config_changed", was_loaded) catch {};
            self.journal("mcp_registry", rf);
            self.observe("mcp_registry", rf);
        }
        return self.mcp_cache;
    }

    pub fn mcpRegistryRevision(self: *Agent) []const u8 {
        _ = self.tools() catch {};
        return self.mcp_registry_revision;
    }

    fn allowlistConfigured(self: *Agent) bool {
        const v = JS.get(self.cfg.v, "tool_allowlist") orelse return false;
        return v == .array and v.array.items.len > 0;
    }

    pub fn toolNameAllowed(self: *Agent, name: []const u8) bool {
        const v = JS.get(self.cfg.v, "tool_allowlist") orelse return true;
        if (v != .array) return true;
        if (v.array.items.len == 0) return true;
        for (v.array.items) |it| {
            const s = JS.strOf(it) orelse continue;
            if (std.mem.eql(u8, s, "*") or std.mem.eql(u8, s, name)) return true;
        }
        return false;
    }

    pub fn tools(self: *Agent) !J {
        const ext = features.enabledConfig(self.cfg, .extended_tools);
        const mcp_on = self.mcpEnabled();
        const net_on = features.enabledConfig(self.cfg, .network_tools);
        const allowlist = self.allowlistConfigured();
        const can_spawn = self.delegate_fn != null and self.cfg.flag("allow_spawn_agent", false);
        const skill_on = self.skillToolsEnabled();
        if (!ext and !mcp_on and !net_on and !allowlist and !can_spawn and !skill_on) return transcript.toolSpecs(self.a, self.user);
        var specs = try transcript.toolSpecs(self.a, self.user);
        const root = self.cfg.textOr(self.a, "workdir", "/tmp") catch "/tmp";
        const mcp_list = self.refreshMcpTools();
        const extra = try tools_mod.schemas(self.a, self.user, ext, mcp_list, root);
        for (extra.array.items) |spec| try specs.array.append(spec);
        if (net_on) {
            var net_specs = try tools_mod.networkSchemas(self.a);
            defer net_specs.deinit(self.a);
            for (net_specs.items) |spec| try specs.array.append(spec);
        }
        if (skill_on) {
            var sp = JS.obj();
            try JS.putStr(self.a, &sp, "type", "function");
            try JS.putStr(self.a, &sp, "name", "invoke_skill");
            try JS.putStr(self.a, &sp, "description", "Load a named skill's instructions and activate its restrictions for the rest of this turn. Use when the task matches a skill listed in the context; pass the skill's declared arguments in args.");
            var params = JS.obj();
            try JS.putStr(self.a, &params, "type", "object");
            var props = JS.obj();
            var n = JS.obj();
            try JS.putStr(self.a, &n, "type", "string");
            try JS.putStr(self.a, &n, "description", "Skill name as listed in the skills context block.");
            try JS.put(self.a, &props, "name", n);
            var ar = JS.obj();
            try JS.putStr(self.a, &ar, "type", "object");
            try JS.putStr(self.a, &ar, "description", "Named arguments declared by the skill.");
            try JS.put(self.a, &props, "args", ar);
            try JS.put(self.a, &params, "properties", props);
            var req = JS.arr(self.a);
            try req.array.append(JS.str("name"));
            try JS.put(self.a, &params, "required", req);
            try JS.putBool(self.a, &params, "additionalProperties", false);
            try JS.put(self.a, &sp, "parameters", params);
            try specs.array.append(sp);
        }
        if (can_spawn) {
            var sp = JS.obj();
            try JS.putStr(self.a, &sp, "type", "function");
            try JS.putStr(self.a, &sp, "name", "spawn_agent");
            try JS.putStr(self.a, &sp, "description", "Delegate a self-contained task to a bounded child agent with an isolated workspace/conversation and return a concise summary. Use only when the task truly benefits from delegation.");
            var params = JS.obj();
            try JS.putStr(self.a, &params, "type", "object");
            var props = JS.obj();
            var d = JS.obj();
            try JS.putStr(self.a, &d, "type", "string");
            try JS.putStr(self.a, &d, "description", "Trusted definition name, for example reader or default.");
            try JS.put(self.a, &props, "definition", d);
            var t = JS.obj();
            try JS.putStr(self.a, &t, "type", "string");
            try JS.putStr(self.a, &t, "description", "Self-contained task for the child agent.");
            try JS.put(self.a, &props, "task", t);
            try JS.put(self.a, &params, "properties", props);
            var req = JS.arr(self.a);
            try req.array.append(JS.str("task"));
            try JS.put(self.a, &params, "required", req);
            try JS.putBool(self.a, &params, "additionalProperties", false);
            try JS.put(self.a, &sp, "parameters", params);
            try specs.array.append(sp);
        }
        if (!allowlist) return specs;
        var filtered = JS.arr(self.a);
        for (specs.array.items) |spec| {
            const n = JS.string(spec, "name") orelse continue;
            if (self.toolNameAllowed(n)) try filtered.array.append(spec);
        }
        return filtered;
    }

    fn turn(self: *Agent) i64 {
        return JS.intField(self.meta, "turn");
    }

    fn setTurn(self: *Agent, t: i64) !void {
        try JS.putInt(self.a, &self.meta, "turn", t);
    }

    fn metaInt(self: *Agent, key: []const u8) i64 {
        return JS.intField(self.meta, key);
    }

    fn metaAddInt(self: *Agent, key: []const u8, n: i64) !void {
        try core.addInt(&self.meta, self.a, key, n);
    }

    fn metaAddFloat(self: *Agent, key: []const u8, x: f64) !void {
        try core.addFloat(&self.meta, self.a, key, x);
    }

    fn eprint(self: *Agent, bytes: []const u8) void {
        Io.File.stderr().writeStreamingAll(self.io, bytes) catch {};
    }

    pub fn log(self: *Agent, msg: []const u8) void {
        const clock = core.localTime(core.now()).clock(self.a) catch "00:00:00";
        const line = std.fmt.allocPrint(self.a, "{s} {s}", .{ clock, msg }) catch return;
        fsutil.appendLine(self.io, self.a, std.fs.path.join(self.a, &.{ self.log_dir, "harness.log" }) catch return, line);
        if (self.log_to_stderr) self.eprint(std.fmt.allocPrint(self.a, "{s}\n", .{line}) catch return);
        var data = JS.obj();
        JS.putStr(self.a, &data, "message", msg) catch {};
        self.observe("log", data);
    }

    pub fn observe(self: *Agent, kind: []const u8, data: J) void {
        if (self.observer) |o| o.cb(o.ctx, kind, data);
    }

    fn sessionId(self: *Agent) []const u8 {
        const trimmed = std.mem.trimEnd(u8, self.h, "/");
        const base = std.fs.path.basename(trimmed);
        return if (base.len != 0) base else "session";
    }

    fn approvalVerdict(self: *Agent, ap: permissions.Approval, state_in: permissions.ApprovalState, opts: permissions.OpenOptions) permissions.ApprovalVerdict {
        var state = state_in;
        if (state == .approved) {
            const cur = permissions.getApproval(self.io, self.a, ap.id);
            if (cur == null or !permissions.matchesApproval(self.a, cur.?, opts.session, opts.agent, opts.tool, opts.args)) state = .denied;
        }
        const detail = std.fmt.allocPrint(self.a, "approval resolved: {s} ({s})", .{ state.name(), ap.tool }) catch "approval resolved";
        self.log(detail);
        var jf = JS.obj();
        JS.putStr(self.a, &jf, "id", ap.id) catch {};
        JS.putStr(self.a, &jf, "session", ap.session) catch {};
        JS.putStr(self.a, &jf, "agent", ap.agent) catch {};
        JS.putStr(self.a, &jf, "tool", ap.tool) catch {};
        JS.putStr(self.a, &jf, "state", state.name()) catch {};
        self.journal("approval_resolved", jf);
        self.observe("approval_resolved", jf);
        return switch (state) {
            .approved => .allowed,
            .denied => .{ .rejected = std.fmt.allocPrint(self.a, "{s}: tool call was denied by the approval broker", .{ap.tool}) catch "tool call denied" },
            .timed_out => .{ .rejected = std.fmt.allocPrint(self.a, "{s}: tool call was not approved before the approval expired", .{ap.tool}) catch "approval expired" },
            .canceled => if (core.requested()) .cancelled else .{ .rejected = std.fmt.allocPrint(self.a, "{s}: approval was canceled", .{ap.tool}) catch "approval canceled" },
            .pending => .{ .rejected = std.fmt.allocPrint(self.a, "{s}: approval is still pending", .{ap.tool}) catch "approval pending" },
        };
    }

    fn approveTool(self: *Agent, name: []const u8, args: J) permissions.ApprovalVerdict {
        const opts = permissions.OpenOptions{
            .session = self.sessionId(),
            .agent = self.permission_agent_name,
            .tool = name,
            .args = args,
            .timeout_s = permissions.approvalTimeout(self.cfg.v),
        };
        const ap = switch (permissions.openApproval(self.io, self.a, opts)) {
            .ok => |a| a,
            .err => |m| return .{ .rejected = std.fmt.allocPrint(self.a, "{s}: approval could not be requested ({s}); the call was not run", .{ name, m }) catch "approval unavailable" },
        };
        var jf = JS.obj();
        JS.putStr(self.a, &jf, "id", ap.id) catch {};
        JS.putStr(self.a, &jf, "session", ap.session) catch {};
        JS.putStr(self.a, &jf, "agent", ap.agent) catch {};
        JS.putStr(self.a, &jf, "tool", ap.tool) catch {};
        JS.putStr(self.a, &jf, "digest", ap.digest) catch {};
        JS.putStr(self.a, &jf, "preview", ap.preview) catch {};
        JS.putFloat(self.a, &jf, "expires_at", ap.expires_at) catch {};
        self.journal("approval_request", jf);
        var note = permissions.requestToJ(self.a, ap);
        JS.put(self.a, &note, "session", JS.str(ap.session)) catch {};
        self.observe("approval_request", note);
        self.log(std.fmt.allocPrint(self.a, "approval requested for {s} (id {s})", .{ ap.tool, ap.id }) catch "approval requested");
        if (self.approval_prompt) |p| {
            const pd = p.ask(p.ctx, self.a, ap);
            if (pd != .unavailable) {
                const target: permissions.ApprovalState = switch (pd) {
                    .approved => .approved,
                    .denied => .denied,
                    .canceled => .canceled,
                    .unavailable => unreachable,
                };
                _ = permissions.decideApproval(self.io, self.a, ap.id, target, "interactive", "answer from the interactive prompt");
                const state = if (permissions.getApproval(self.io, self.a, ap.id)) |cur| cur.state else permissions.ApprovalState.canceled;
                return self.approvalVerdict(ap, state, opts);
            }
        }
        const state = permissions.waitApproval(self.io, self.a, ap.id, opts);
        return self.approvalVerdict(ap, state, opts);
    }

    fn skillToolsEnabled(self: *Agent) bool {
        return features.enabledConfig(self.cfg, .skill_tools);
    }

    fn activeSkillDecision(self: *Agent, tool: []const u8) permissions.Decision {
        var d: permissions.Decision = .allow;
        for (self.skill_policies.items) |p| d = permissions.Decision.restrict(d, p.evaluate(self.a, tool));
        return d;
    }

    fn invokeSkillTool(self: *Agent, args: J) []const u8 {
        const name = JS.string(args, "name") orelse return "invoke_skill: missing or invalid argument(s) name; nothing was run";
        if (std.mem.trim(u8, name, " \t\r\n").len == 0) return "invoke_skill: missing skill name";
        var sk_args: J = .null;
        if (JS.get(args, "args")) |av| {
            if (av != .null) {
                if (av != .object) return "invoke_skill: args must be a JSON object";
                sk_args = av;
            }
        }
        const workdir = self.cfg.textOr(self.a, "workdir", "/tmp") catch "/tmp";
        const trusted = (settings_mod.trust(self.io, self.a, workdir) orelse false) == true;
        const res = skills_mod.invoke(self.io, self.a, workdir, trusted, name, sk_args);
        const ok = switch (res) {
            .ok => |o| o,
            .err => |m| return std.fmt.allocPrint(self.a, "invoke_skill: {s}", .{m}) catch "invoke_skill failed",
        };
        self.skill_policies.append(self.a, ok.policy) catch {};
        self.skill_names.append(self.a, ok.name) catch {};
        var jf = JS.obj();
        JS.putStr(self.a, &jf, "name", ok.name) catch {};
        JS.putStr(self.a, &jf, "path", ok.path) catch {};
        var argnames = JS.arr(self.a);
        if (sk_args == .object) {
            var it = sk_args.object.iterator();
            while (it.next()) |e| argnames.array.append(JS.str(e.key_ptr.*)) catch {};
        }
        JS.put(self.a, &jf, "args", argnames) catch {};
        var allow: usize = 0;
        var ask: usize = 0;
        var deny: usize = 0;
        ok.policy.diagnosticsCount(&allow, &ask, &deny);
        var counts = JS.obj();
        JS.putInt(self.a, &counts, "allow", @intCast(allow)) catch {};
        JS.putInt(self.a, &counts, "ask", @intCast(ask)) catch {};
        JS.putInt(self.a, &counts, "deny", @intCast(deny)) catch {};
        JS.put(self.a, &jf, "rules", counts) catch {};
        self.journal("skill_invoked", jf);
        self.observe("skill_invoked", jf);
        return std.fmt.allocPrint(self.a, "<skill>\nname: {s}\nThe skill instructions below are active for this task. Its permission restrictions apply to tool calls in this turn.\n\n{s}\n</skill>", .{ ok.name, ok.text }) catch ok.text;
    }

    fn permissionGate(self: *Agent, name: []const u8, args: J) permissions.ApprovalVerdict {
        const eff = permissions.loadEffective(self.io, self.a, self.cfg.v, self.permission_agent_name, self.permission_extra);
        var decision = eff.policy.evaluate(self.a, name);
        decision = permissions.Decision.restrict(decision, self.activeSkillDecision(name));
        if (decision == .allow) return .allowed;
        var pf = JS.obj();
        JS.putStr(self.a, &pf, "tool", name) catch {};
        JS.putStr(self.a, &pf, "decision", decision.name()) catch {};
        JS.putStr(self.a, &pf, "policy_source", eff.source) catch {};
        JS.putStr(self.a, &pf, "profile", permissions.profileName(eff)) catch {};
        if (self.skill_names.items.len != 0) {
            var names = JS.arr(self.a);
            for (self.skill_names.items) |sn| names.array.append(JS.str(sn)) catch {};
            JS.put(self.a, &pf, "skills", names) catch {};
        }
        self.journal("permission_decision", pf);
        if (decision == .deny) {
            const why: []const u8 = if (eff.invalid != null) "invalid permission policy (fail closed)" else eff.source;
            return .{ .rejected = std.fmt.allocPrint(self.a, "{s}: denied by permission policy ({s})", .{ name, why }) catch "denied by permission policy" };
        }
        return self.approveTool(name, args);
    }

    pub fn journal(self: *Agent, kind: []const u8, fields: J) void {
        var rec = JS.obj();
        JS.putFloat(self.a, &rec, "ts", JS.round(core.now(), 3)) catch {};
        JS.putInt(self.a, &rec, "turn", self.turn()) catch {};
        JS.putStr(self.a, &rec, "kind", kind) catch {};
        if (fields == .object) {
            var it = fields.object.iterator();
            while (it.next()) |e| rec.object.put(self.a, e.key_ptr.*, e.value_ptr.*) catch {};
        }
        const line = JS.unicode(self.a, rec) catch return;
        fsutil.appendLine(self.io, self.a, std.fs.path.join(self.a, &.{ self.log_dir, "journal.jsonl" }) catch return, line);
    }

    pub fn loadConfig(self: *Agent) void {
        const p = std.fs.path.join(self.a, &.{ self.h, "config.json" }) catch return;
        var raw = fsutil.readFileNoLimit(self.io, self.a, p);
        if (raw == null) {
            const defaults = config.defaultConfig(self.a) catch return;
            _ = fsutil.writeJson(self.io, self.a, p, defaults) catch {};
            raw = fsutil.readFileNoLimit(self.io, self.a, p);
        }
        const text = raw orelse return;
        var parsed = JS.parse(self.a, text) catch |e| {
            self.notes.append(self.a, std.fmt.allocPrint(self.a, "[harness] config.json is not valid JSON ({s}); the previous settings stay in effect.", .{@errorName(e)}) catch return) catch {};
            return;
        };
        if (parsed != .object) {
            self.notes.append(self.a, "[harness] config.json is not valid JSON (config.json must be a JSON object); the previous settings stay in effect.") catch {};
            return;
        }
        if (compaction.validate(JS.get(parsed, "compaction") orelse .null)) |msg| {
            self.notes.append(self.a, std.fmt.allocPrint(self.a, "[harness] config.json is not valid JSON ({s}); the previous settings stay in effect.", .{msg}) catch return) catch {};
            return;
        }
        if (JS.get(parsed, "progress_updates")) |pv| {
            if (pv != .bool) {
                self.notes.append(self.a, "[harness] config.json is not valid JSON (progress_updates must be true or false); the previous settings stay in effect.") catch {};
                return;
            }
        }
        providers.canonicalizeConfig(self.a, &parsed) catch return;
        self.cfg = config.Config.fromJson(self.a, parsed) catch return;
    }

    pub fn loadPrompt(self: *Agent) void {
        const p = std.fs.path.join(self.a, &.{ self.h, "prompt.md" }) catch return;
        var raw = fsutil.readFileNoLimit(self.io, self.a, p) orelse blk: {
            const def = "You are a coding agent.\n";
            fsutil.writeFile(self.io, self.a, p, def, null) catch {};
            break :blk self.a.dupe(u8, def) catch def;
        };
        const transcript_path = std.fs.path.join(self.a, &.{ self.h, "transcript.json" }) catch "";
        const replaced1 = replaceAll(self.a, raw, "{transcript_path}", transcript_path) catch raw;
        const replaced2 = replaceAll(self.a, replaced1, "{image_part}", self.provider.imagePart()) catch replaced1;
        raw = replaced2;
        if (JS.get(self.cfg.v, "progress_updates")) |pv| {
            if (pv == .bool and pv.bool) {
                self.prompt = std.fmt.allocPrint(self.a, "{s}{s}", .{ raw, progress.PROMPT }) catch raw;
                return;
            }
        }
        self.prompt = raw;
    }

    pub fn appendNote(self: *Agent, text: []const u8) void {
        providers.addNote(self.a, self.provider, &self.items, self.cfg.model(), text) catch {};
    }

    fn flushNotes(self: *Agent) void {
        if (self.notes.items.len == 0) return;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.a);
        for (self.notes.items, 0..) |n, i| {
            if (i > 0) buf.append(self.a, '\n') catch {};
            buf.appendSlice(self.a, n) catch {};
        }
        self.notes.clearRetainingCapacity();
        self.appendNote(buf.items);
    }

    pub fn repairToolPairs(self: *Agent) usize {
        const added = providers.pairCalls(self.a, self.provider, &self.items, NO_RESULT) catch return 0;
        if (added > 0) {
            self.notes.append(self.a, std.fmt.allocPrint(self.a, "[harness] {d} tool call(s) had no result because the agent process stopped before they returned; each got an error result. Re-run them if still needed.", .{added}) catch return added) catch {};
            var fields = JS.obj();
            JS.putInt(self.a, &fields, "added", @intCast(added)) catch {};
            self.journal("tool_result_repair", fields);
            self.saveTranscript(true);
            self.saveMeta();
        }
        return added;
    }

    fn handleRefusal(self: *Agent, resp: J) ?[]const u8 {
        var details: ?J = null;
        if (JS.get(resp, "refusal")) |r| {
            if (r != .null) details = r;
        }
        if (details == null) {
            if (JS.get(resp, "output")) |output| if (output == .array) {
                for (output.array.items) |item| {
                    if (std.mem.eql(u8, JS.string(item, "type") orelse "", "message")) {
                        if (JS.get(item, "content")) |content| if (content == .array) {
                            for (content.array.items) |p| {
                                if (std.mem.eql(u8, JS.string(p, "type") orelse "", "refusal")) details = JS.obj();
                            }
                        };
                    }
                }
            };
        }
        const det = details orelse return null;
        const category: ?J = if (JS.get(det, "category")) |c| (if (JS.truthy(c)) c else null) else null;
        const blocks: i64 = blk: {
            if (JS.get(resp, "output")) |o| if (o == .array) break :blk @intCast(o.array.items.len);
            break :blk 0;
        };
        var jf = JS.obj();
        JS.put(self.a, &jf, "details", det) catch {};
        JS.putInt(self.a, &jf, "discarded_blocks", blocks) catch {};
        self.journal("refusal", jf);
        var fields = JS.obj();
        JS.put(self.a, &fields, "category", category orelse .null) catch {};
        JS.putInt(self.a, &fields, "discarded_blocks", blocks) catch {};
        if (self.req) |n| self.trace.note(n, "refusal", fields) catch {};
        const cat_s: []const u8 = if (category) |c| (if (c == .string) c.string else JS.default(self.a, c) catch "") else "unknown";
        self.log(std.fmt.allocPrint(self.a, "classifier refusal [{s}] on {s}: stopped", .{ cat_s, self.cfg.model() }) catch "");
        if (category) |c| {
            const shown = if (c == .string) c.string else JS.default(self.a, c) catch "";
            return std.fmt.allocPrint(self.a, "the model's safety classifier declined this turn ({s}); nothing from that response was kept or run", .{shown}) catch "";
        }
        return self.a.dupe(u8, "the model's safety classifier declined this turn; nothing from that response was kept or run") catch "";
    }

    pub fn saveTranscript(self: *Agent, good: bool) void {
        JS.putBool(self.a, &self.meta, "transcript_edit_pending", self.edited_pending) catch {};
        const path = std.fs.path.join(self.a, &.{ self.h, "transcript.json" }) catch return;
        var doc = JS.obj();
        JS.put(self.a, &doc, "items", self.items) catch return;
        const raw = fsutil.writeJson(self.io, self.a, path, doc) catch return;
        self.saved_bytes = raw.len;
        self.transcript_sha = core.sha256Hex(self.a, raw) catch "";
        self.saved_len = self.items.array.items.len;
        JS.putStr(self.a, &self.meta, "transcript_sha", self.transcript_sha) catch {};
        if (good and !self.edited_pending) {
            const good_path = std.fs.path.join(self.a, &.{ self.state_dir, "transcript.last_good.json" }) catch return;
            fsutil.writeFile(self.io, self.a, good_path, raw, null) catch {};
        }
    }

    pub fn loadTranscriptIfEdited(self: *Agent, when: []const u8) void {
        const path = std.fs.path.join(self.a, &.{ self.h, "transcript.json" }) catch return;
        const raw = fsutil.readFileNoLimit(self.io, self.a, path) orelse return;
        const sha = core.sha256Hex(self.a, raw) catch return;
        if (std.mem.eql(u8, sha, self.transcript_sha)) return;
        const tail_count = if (self.items.array.items.len > self.saved_len) self.items.array.items.len - self.saved_len else 0;
        const tail = self.items.array.items[self.items.array.items.len - tail_count ..];
        const parsed = JS.parse(self.a, raw) catch {
            self.notes.append(self.a, "[harness] transcript.json was edited but could not be loaded (invalid JSON); the previous transcript is used.") catch {};
            self.transcript_sha = sha;
            return;
        };
        var items_j: J = .null;
        if (parsed == .object) {
            items_j = JS.get(parsed, "items") orelse {
                self.notes.append(self.a, "[harness] transcript.json was edited but could not be loaded ('items'); the previous transcript is used.") catch {};
                self.transcript_sha = sha;
                return;
            };
        } else items_j = parsed;
        if (items_j != .array) {
            self.notes.append(self.a, "[harness] transcript.json was edited but could not be loaded (expected {\"items\": [ {...}, ... ]}); the previous transcript is used.") catch {};
            self.transcript_sha = sha;
            return;
        }
        for (items_j.array.items) |it| if (it != .object) {
            self.notes.append(self.a, "[harness] transcript.json was edited but could not be loaded (expected {\"items\": [ {...}, ... ]}); the previous transcript is used.") catch {};
            self.transcript_sha = sha;
            return;
        };
        const before = @min(self.saved_len, self.items.array.items.len);
        const old = self.a.dupe(J, self.items.array.items[0..before]) catch return;
        self.trace.edit(self.turn(), when, old, items_j.array.items) catch {};
        const after_len = items_j.array.items.len;
        var new_items = JS.arr(self.a);
        for (items_j.array.items) |it| new_items.array.append(it) catch {};
        for (tail) |it| new_items.array.append(it) catch {};
        self.items = new_items;
        self.transcript_sha = sha;
        self.edited_pending = true;
        self.metaAddInt("transcript_edits", 1) catch {};
        if (tail_count > 0) {
            self.notes.append(self.a, std.fmt.allocPrint(self.a, "[harness] loaded your edited transcript.json ({d} -> {d} items; the {d} items of the current turn were appended after them).", .{ before, after_len, tail_count }) catch "") catch {};
        } else {
            self.notes.append(self.a, std.fmt.allocPrint(self.a, "[harness] loaded your edited transcript.json ({d} -> {d} items).", .{ before, after_len }) catch "") catch {};
        }
        const t0: i64 = self.context_est orelse (if (JS.get(self.meta, "last_context_tokens") != null) self.metaInt("last_context_tokens") else 0);
        const est = transcript.estimateTokens(self.a, if (t0 != 0) t0 else 0, old, items_j.array.items) catch return;
        self.context_est = est.est;
        var viewed: J = .null;
        if (!std.mem.eql(u8, when, "between turns")) {
            if (transcript.viewedImages(self.a, old, items_j.array.items) catch null) |vlist| {
                var varr = JS.arr(self.a);
                for (vlist) |v| varr.array.append(v) catch {};
                viewed = varr;
            }
        }
        var jf = JS.obj();
        JS.putStr(self.a, &jf, "when", when) catch {};
        JS.putInt(self.a, &jf, "items_before", @intCast(before)) catch {};
        JS.putInt(self.a, &jf, "items_after", @intCast(after_len)) catch {};
        JS.putInt(self.a, &jf, "tail", @intCast(tail_count)) catch {};
        JS.putInt(self.a, &jf, "bytes_before", @intCast(self.saved_bytes)) catch {};
        JS.putInt(self.a, &jf, "bytes_after", @intCast(raw.len)) catch {};
        JS.put(self.a, &jf, "tokens_before", if (t0 != 0) .{ .integer = t0 } else .null) catch {};
        JS.put(self.a, &jf, "tokens_after_est", if (est.est) |e| .{ .integer = e } else .null) catch {};
        JS.putInt(self.a, &jf, "images_before", est.images_before) catch {};
        JS.putInt(self.a, &jf, "images_after", est.images_after) catch {};
        JS.put(self.a, &jf, "viewed", viewed) catch {};
        self.journal("transcript_edit", jf);
        self.observe("transcript_edit", jf);
    }

    pub fn saveMeta(self: *Agent) void {
        const t0 = JS.numberField(self.meta, "t0") orelse core.now();
        JS.putFloat(self.a, &self.meta, "elapsed_s", JS.round(core.now() - t0, 1)) catch {};
        _ = fsutil.writeJson(self.io, self.a, std.fs.path.join(self.a, &.{ self.state_dir, "meta.json" }) catch return, self.meta) catch {};
    }

    pub fn loadState(self: *Agent) bool {
        const meta_path = std.fs.path.join(self.a, &.{ self.state_dir, "meta.json" }) catch return false;
        const meta_opt = fsutil.readJson(self.io, self.a, meta_path);
        const meta_invalid = meta_opt == null or meta_opt.? != .object;
        if (meta_invalid or meta_opt.?.object.count() == 0) {
            if (meta_invalid and fsutil.exists(self.io, meta_path)) {
                _ = fsutil.preserveEvidenceCopy(self.io, self.a, meta_path, ".corrupt");
            }
            return false;
        }
        const meta_raw = meta_opt.?;
        var it = meta_raw.object.iterator();
        while (it.next()) |e| self.meta.object.put(self.a, e.key_ptr.*, e.value_ptr.*) catch {};
        self.edited_pending = JS.truthy(JS.get(self.meta, "transcript_edit_pending") orelse .null);
        const p = std.fs.path.join(self.a, &.{ self.h, "transcript.json" }) catch return true;
        if (fsutil.readFileNoLimit(self.io, self.a, p)) |raw| {
            const parsed = JS.parseMaybe(self.a, raw);
            var loaded = false;
            if (parsed) |doc| {
                if (JS.get(doc, "items")) |items_j| {
                    if (items_j == .array) {
                        self.items = items_j;
                        self.transcript_sha = core.sha256Hex(self.a, raw) catch "";
                        loaded = true;
                    }
                }
            }
            if (!loaded) {
                // Keep the damaged transcript as evidence before a later save can replace it.
                _ = fsutil.preserveEvidenceCopy(self.io, self.a, p, ".corrupt");
                const good = fsutil.readJson(self.io, self.a, std.fs.path.join(self.a, &.{ self.state_dir, "transcript.last_good.json" }) catch "");
                var new_items = JS.arr(self.a);
                if (good) |g| {
                    if (JS.get(g, "items")) |items_j| if (items_j == .array) {
                        for (items_j.array.items) |x| new_items.array.append(x) catch {};
                    };
                }
                self.items = new_items;
                self.transcript_sha = "";
            }
            self.saved_len = self.items.array.items.len;
        }
        return true;
    }

    fn effectiveAuth(self: *Agent) []const u8 {
        const configured = self.cfg.textOr(self.a, "auth", "auto") catch "auto";
        return providers.effectiveAuth(&self.cfg, configured);
    }

    fn effectiveKeyEnv(self: *Agent) []const u8 {
        return self.cfg.text("api_key_env") orelse providers.defaultApiKeyEnv(&self.cfg);
    }

    fn planSigns(self: *Agent) bool {
        if (self.provider != .responses) return false;
        const mode = self.effectiveAuth();
        if (!std.mem.eql(u8, mode, "auto")) return std.mem.eql(u8, mode, "chatgpt");
        if (auth.sessionKeyOverride() != null) return false;
        const default = providers.Kind.responses;
        const base = std.mem.trimEnd(u8, self.cfg.textOr(self.a, "api_base", providers.defaultApiBase(&self.cfg)) catch return false, "/");
        if (!std.mem.eql(u8, base, default.apiBase())) return false;
        if (self.cfg.text("api_key_env")) |env_name| {
            if (!std.mem.eql(u8, env_name, providers.defaultApiKeyEnv(&self.cfg)) and auth.apiKey(self.io, self.a, env_name) != null) return false;
        }
        return auth.Store.hasLogin(self.io, self.a);
    }

    const Credentials = union(enum) {
        ok: struct { token: ?[]const u8, kind: []const u8 },
        err: auth.AuthError,
    };

    fn credentials(self: *Agent, force_refresh: bool) Credentials {
        if (self.planSigns()) {
            const store = auth.Store.init(self.io, self.a) catch return .{ .err = .{ .failed = self.a.dupe(u8, "cannot read auth store") catch "auth" } };
            switch (store.accessToken(force_refresh) catch return .{ .err = .{ .failed = self.a.dupe(u8, "cannot refresh sign-in") catch "auth" } }) {
                .ok => |t| return .{ .ok = .{ .token = t, .kind = "chatgpt" } },
                .err => |e| return .{ .err = e },
            }
        }
        const mode = self.effectiveAuth();
        if (std.mem.eql(u8, mode, "auto") or std.mem.eql(u8, mode, "api_key")) {
            const env_name = self.effectiveKeyEnv();
            if (auth.sessionKey(self.io, self.a, env_name)) |key| {
                return .{ .ok = .{ .token = key, .kind = "api_key" } };
            }
        }
        return .{ .ok = .{ .token = null, .kind = "none" } };
    }

    fn retryLimit(self: *Agent, key: []const u8, default: u32) u32 {
        const v = JS.get(self.cfg.v, key) orelse return default;
        if (v == .null) return default;
        const n = JS.number(v) orelse return default;
        const trunc = @trunc(n);
        if (trunc <= 0) return 0;
        if (trunc >= 100) return 100;
        return @intFromFloat(trunc);
    }

    const Backoff = union(enum) { ok: bool, stop: Stop };

    fn backoff(self: *Agent, wait: f64, reason: []const u8, attempt: u32, status: ?u16, detail: []const u8, layer: []const u8, max_retries: ?u32) Backoff {
        const budget_v = JS.get(self.cfg.v, "retry_budget_s") orelse .null;
        if (budget_v != .null) {
            if (JS.number(budget_v)) |budget| {
                if (self.retry_waited + wait > budget) return .{ .ok = false };
            }
        }
        self.log(std.fmt.allocPrint(self.a, "model call failed ({s}); retrying in {s}s ({s} retry {d})", .{ reason, JS.fmtG(self.a, wait) catch "", layer, attempt + 1 }) catch "");
        const detail_cut = providers.utf8Take(detail, 2000);
        var data = JS.obj();
        JS.putStr(self.a, &data, "reason", reason) catch {};
        JS.put(self.a, &data, "status", if (status) |s| .{ .integer = @intCast(s) } else .null) catch {};
        JS.putFloat(self.a, &data, "wait_s", wait) catch {};
        JS.putInt(self.a, &data, "attempt", @intCast(attempt + 1)) catch {};
        JS.putStr(self.a, &data, "detail", detail_cut) catch {};
        JS.putStr(self.a, &data, "layer", layer) catch {};
        JS.put(self.a, &data, "max_retries", if (max_retries) |m| .{ .integer = @intCast(m) } else .null) catch {};
        JS.putFloat(self.a, &data, "retry_at", core.now() + wait) catch {};
        JS.putBool(self.a, &data, "waiting_for_network", std.mem.eql(u8, layer, "connection")) catch {};
        self.observe("retry", data);
        if (!core.sleep(self.io, wait)) return .{ .stop = .cancelled };
        self.retry_waited += wait;
        if (status) |s| if (s == 429 or s >= 500) {
            self.metaAddInt("throttle_waits", 1) catch {};
            self.metaAddFloat("throttle_wait_s", wait) catch {};
        };
        return .{ .ok = true };
    }

    fn outcomeRecord(self: *Agent, ok: bool, fields: J) void {
        if (self.req) |n| self.trace.response(n, ok, fields) catch {};
    }

    fn exchangeFor(self: *Agent) providers.Exchange {
        return .{ .ctx = @ptrCast(self), .vtable = &agent_exchange_vtable };
    }

    fn sendOnce(self: *Agent, token: ?[]const u8, chatgpt: bool) SendOutcome {
        const t1 = core.now();
        self.req = null;
        self.summary_buf.clearRetainingCapacity();
        self.pending_summaries.clearRetainingCapacity();
        const tools_j = self.tools() catch JS.arr(self.a);
        const session_id = JS.string(self.meta, "session_id") orelse "";
        const ex = self.exchangeFor();
        const result: providers.Result = blk: {
            if (self.summary_request != null) {
                const s = &self.summary_request.?;
                const req = providers.Request{
                    .cfg = &s.cfg,
                    .prompt = s.prompt,
                    .items = s.items,
                    .tools = JS.arr(self.a),
                    .session_id = session_id,
                    .request_ends = &s.request_ends,
                    .no_stream_options = &self.no_stream_options,
                    .token = token,
                    .chatgpt = chatgpt,
                };
                break :blk providers.send(self.io, self.a, self.provider, req, ex) catch |e| .{ .err = .{ .fatal = std.fmt.allocPrint(self.a, "{s}", .{@errorName(e)}) catch "send failed" } };
            } else {
                const req = providers.Request{
                    .cfg = &self.cfg,
                    .prompt = self.prompt,
                    .items = self.items.array.items,
                    .tools = tools_j,
                    .session_id = session_id,
                    .request_ends = &self.request_ends,
                    .no_stream_options = &self.no_stream_options,
                    .token = token,
                    .chatgpt = chatgpt,
                };
                break :blk providers.send(self.io, self.a, self.provider, req, ex) catch |e| .{ .err = .{ .fatal = std.fmt.allocPrint(self.a, "{s}", .{@errorName(e)}) catch "send failed" } };
            }
        };
        const latency = JS.round(core.now() - t1, 3);
        switch (result) {
            .err => |err| {
                var fields = JS.obj();
                JS.putFloat(self.a, &fields, "latency_s", latency) catch {};
                switch (err) {
                    .status => |s| {
                        JS.putStr(self.a, &fields, "error_type", "HTTPStatusError") catch {};
                        JS.putInt(self.a, &fields, "status", s.status) catch {};
                        JS.putNull(self.a, &fields, "code") catch {};
                        JS.putStr(self.a, &fields, "error", s.body) catch {};
                    },
                    .stream_failure => |s| {
                        JS.putStr(self.a, &fields, "error_type", "StreamFailure") catch {};
                        JS.putNull(self.a, &fields, "status") catch {};
                        JS.put(self.a, &fields, "code", if (s.code) |c| JS.str(c) else .null) catch {};
                        JS.putStr(self.a, &fields, "error", s.body) catch {};
                    },
                    .interrupted => |m| {
                        JS.putStr(self.a, &fields, "error_type", "StreamInterrupted") catch {};
                        JS.putNull(self.a, &fields, "status") catch {};
                        JS.putNull(self.a, &fields, "code") catch {};
                        JS.putStr(self.a, &fields, "error", m) catch {};
                    },
                    .network => |n| {
                        JS.putStr(self.a, &fields, "error_type", "URLError") catch {};
                        JS.putNull(self.a, &fields, "status") catch {};
                        JS.putNull(self.a, &fields, "code") catch {};
                        JS.putStr(self.a, &fields, "error", n.detail) catch {};
                    },
                    .unparseable => |m| {
                        JS.putStr(self.a, &fields, "error_type", "JSONDecodeError") catch {};
                        JS.putNull(self.a, &fields, "status") catch {};
                        JS.putNull(self.a, &fields, "code") catch {};
                        JS.putStr(self.a, &fields, "error", m) catch {};
                    },
                    .fatal => |m| {
                        JS.putStr(self.a, &fields, "error_type", "URLError") catch {};
                        JS.putNull(self.a, &fields, "status") catch {};
                        JS.putNull(self.a, &fields, "code") catch {};
                        JS.putStr(self.a, &fields, "error", m) catch {};
                    },
                    .cancelled => {
                        JS.putStr(self.a, &fields, "error_type", "Cancelled") catch {};
                        JS.putNull(self.a, &fields, "status") catch {};
                        JS.putNull(self.a, &fields, "code") catch {};
                        JS.putStr(self.a, &fields, "error", "") catch {};
                    },
                }
                self.outcomeRecord(false, fields);
                return .{ .err = err };
            },
            .ok => |out_in| {
                const latency_s = core.now() - t1;
                var out = tryCloneObj(self.a, out_in) orelse out_in;
                JS.putFloat(self.a, &out, "_latency_s", latency_s) catch {};
                var fields = JS.obj();
                JS.putFloat(self.a, &fields, "latency_s", JS.round(latency_s, 3)) catch {};
                JS.put(self.a, &fields, "status", JS.get(out, "status") orelse .null) catch {};
                JS.put(self.a, &fields, "output", JS.get(out, "output") orelse .null) catch {};
                JS.put(self.a, &fields, "usage", JS.get(out, "usage") orelse .null) catch {};
                for ([_][]const u8{ "incomplete_details", "refusal", "stop_reason" }) |k| {
                    if (JS.get(out, k)) |v| if (JS.truthy(v)) {
                        JS.put(self.a, &fields, k, v) catch {};
                    };
                }
                self.outcomeRecord(true, fields);
                for (self.pending_summaries.items) |summary| {
                    var jf = JS.obj();
                    JS.putStr(self.a, &jf, "text", summary) catch {};
                    self.journal("reasoning", jf);
                }
                self.pending_summaries.clearRetainingCapacity();
                return .{ .ok = out };
            },
        }
    }

    fn apiBase(self: *Agent) []const u8 {
        return self.cfg.textOr(self.a, "api_base", providers.defaultApiBase(&self.cfg)) catch "";
    }

    const RequestOutcome = union(enum) { ok: J, err: providers.SendError, stop: Stop };

    fn gaveUp(self: *Agent, last: ?failures.ModelError, net: ?providers.http.NetError, signin: ?[]const u8, local: bool) failures.ModelError {
        var err: failures.ModelError = undefined;
        if (last) |e| {
            err = e;
        } else if (local) {
            const base = self.apiBase();
            const rest = if (std.mem.indexOf(u8, base, "://")) |i| base[i + 3 ..] else base;
            const netloc = if (std.mem.indexOfScalar(u8, rest, '/')) |i| rest[0..i] else rest;
            const msg = std.fmt.allocPrint(self.a, "nothing is listening at {s} (the connection was refused). That address is on this machine: start the server there (a gateway such as LiteLLM, or Ollama), or point api_base at the right port. Not retried for longer, because waiting does not start a server", .{netloc}) catch "connection refused";
            err = .{ .status = 0, .body = msg };
        } else if (net) |n| {
            err = .{ .status = 0, .body = n.problem(self.a) catch "network error" };
        } else if (signin) |m| {
            err = .{ .status = 0, .body = m };
        } else {
            err = .{ .status = 0, .body = interruptedProblem() };
        }
        err.retried_s = self.retry_waited;
        self.log(std.fmt.allocPrint(self.a, "model call failed after retrying for {d:.0}s: {s}", .{ self.retry_waited, err.display(self.a) catch "" }) catch "");
        return err;
    }

    fn sendRequest(self: *Agent, token: ?[]const u8, chatgpt: bool) RequestOutcome {
        const limit = self.retryLimit("request_max_retries", 4);
        var attempt: u32 = 0;
        while (true) {
            if (core.requested()) return .{ .stop = .cancelled };
            switch (self.sendOnce(token, chatgpt)) {
                .ok => |v| return .{ .ok = v },
                .err => |err| switch (err) {
                    .status => |s| {
                        if (s.status >= 500) {
                            const me = failures.ModelError.make(self.a, s.status, s.body);
                            if (failures.nonRetryable(me.code) or attempt == limit) return .{ .err = err };
                            const wait = s.retry_after orelse retryDelay(self.io, self.a, attempt);
                            const detail = failures.errorDetail(self.a, s.body) catch "";
                            switch (self.backoff(wait, std.fmt.allocPrint(self.a, "HTTP {d}", .{s.status}) catch "HTTP error", attempt, s.status, detail, "request", limit)) {
                                .ok => |go_on| if (!go_on) return .{ .stop = .{ .model = self.gaveUp(me, null, null, false) } },
                                .stop => |st| return .{ .stop = st },
                            }
                        } else return .{ .err = err };
                    },
                    .fatal => |m| return .{ .stop = .{ .model = failures.ModelError.make(self.a, 0, m) } },
                    .network => |n| {
                        if (core.requested()) return .{ .stop = .cancelled };
                        const local = n.kind == .refused and failures.localAddress(self.a, self.apiBase());
                        if (local and attempt >= LOCAL_REFUSED_TRIES - 1) return .{ .stop = .{ .model = self.gaveUp(null, n, null, true) } };
                        if (attempt == limit) return .{ .err = err };
                        const max: u32 = if (local) @min(limit, 2) else limit;
                        const problem = n.problem(self.a) catch "network error";
                        switch (self.backoff(retryDelay(self.io, self.a, attempt), problem, attempt, null, "", "request", max)) {
                            .ok => |go_on| if (!go_on) return .{ .stop = .{ .model = self.gaveUp(null, n, null, false) } },
                            .stop => |st| return .{ .stop = st },
                        }
                    },
                    .cancelled => return .{ .stop = .cancelled },
                    else => return .{ .err = err },
                },
            }
            attempt += 1;
        }
    }

    const CallResult = union(enum) { ok: J, stop: Stop };

    pub fn callModel(self: *Agent) CallResult {
        var refreshed = false;
        var force_refresh = false;
        var unreadable: u32 = 0;
        var retries: u32 = 0;
        var connection_retries: u32 = 0;
        const limit = self.retryLimit("stream_max_retries", 5);
        self.retry_waited = 0;
        var last_model: ?failures.ModelError = null;
        var last_net: ?providers.http.NetError = null;
        const last_signin: ?[]const u8 = null;

        while (true) {
            if (core.requested()) return .{ .stop = .cancelled };
            const creds = self.credentials(force_refresh);
            var token: ?[]const u8 = null;
            var kind: []const u8 = "none";
            switch (creds) {
                .ok => |c| {
                    token = c.token;
                    kind = c.kind;
                },
                .err => |e| switch (e) {
                    .need_login => |m| return .{ .stop = .{ .need_login = m } },
                    .failed => |m| {
                        const reason = std.fmt.allocPrint(self.a, "sign-in refresh: {s}", .{m}) catch "sign-in refresh";
                        if (retries >= limit) return .{ .stop = .{ .model = self.gaveUp(null, null, m, false) } };
                        switch (self.backoff(retryDelay(self.io, self.a, retries), reason, retries, null, "", "stream", limit)) {
                            .ok => |go_on| if (!go_on) return .{ .stop = .{ .model = self.gaveUp(null, null, m, false) } },
                            .stop => |st| return .{ .stop = st },
                        }
                        retries += 1;
                        continue;
                    },
                },
            }
            force_refresh = false;
            JS.putStr(self.a, &self.meta, "auth", kind) catch {};
            var retry_after: ?f64 = null;
            var status: ?u16 = null;
            var detail: []const u8 = "";
            var reason: []const u8 = "";
            var handled = false;

            switch (self.sendRequest(token, std.mem.eql(u8, kind, "chatgpt"))) {
                .ok => |resp| return .{ .ok = resp },
                .stop => |st| return .{ .stop = st },
                .err => |err| switch (err) {
                    .unparseable => |m| {
                        unreadable += 1;
                        const me = failures.ModelError.make(self.a, 200, std.fmt.allocPrint(self.a, "the API returned a response that could not be parsed ({s})", .{m}) catch "unparseable");
                        if (unreadable > 1) return .{ .stop = .{ .model = me } };
                        last_model = me;
                        reason = "the response could not be read";
                        status = 200;
                        handled = true;
                    },
                    .status => |s| {
                        const me = failures.ModelError.make(self.a, s.status, s.body);
                        if (s.status == 401 and std.mem.eql(u8, kind, "chatgpt") and !refreshed) {
                            refreshed = true;
                            force_refresh = true;
                            continue;
                        }
                        if (failures.nonRetryable(me.code)) return .{ .stop = .{ .model = me } };
                        const rate_limit = me.code != null and (std.mem.eql(u8, me.code.?, "rate_limit_exceeded") or std.mem.eql(u8, me.code.?, "rate_limit_error"));
                        const retryable = s.status == 408 or s.status == 409 or
                            (s.status == 429 and rate_limit) or
                            ((s.status == 429 or s.status >= 500) and s.retry_after != null);
                        if (!retryable) return .{ .stop = .{ .model = self.gaveUp(me, null, null, false) } };
                        last_model = me;
                        retry_after = s.retry_after;
                        status = s.status;
                        reason = std.fmt.allocPrint(self.a, "HTTP {d}", .{s.status}) catch "HTTP status";
                        detail = failures.errorDetail(self.a, s.body) catch "";
                        handled = true;
                    },
                    .stream_failure => |sf| {
                        const me = failures.ModelError.make(self.a, if (sf.code != null and std.mem.eql(u8, sf.code.?, failures.USAGE_LIMIT_CODE)) 429 else 200, sf.body);
                        if (failures.nonRetryable(sf.code) or failures.imageInputError(sf.body)) return .{ .stop = .{ .model = me } };
                        if (sf.code != null and (std.mem.eql(u8, sf.code.?, "server_overloaded") or std.mem.eql(u8, sf.code.?, "policy_capacity_unavailable")) and sf.retry_after == null) return .{ .stop = .{ .model = me } };
                        retry_after = sf.retry_after;
                        status = me.status;
                        reason = std.fmt.allocPrint(self.a, "the stream failed ({s})", .{sf.code orelse "None"}) catch "stream failed";
                        detail = failures.errorDetail(self.a, sf.body) catch "";
                        last_model = me;
                        handled = true;
                    },
                    .interrupted => |m| {
                        last_model = null;
                        last_net = null;
                        reason = interruptedProblem();
                        detail = m;
                        handled = true;
                    },
                    .network => |n| {
                        reason = n.problem(self.a) catch "network error";
                        if (n.kind == .refused and failures.localAddress(self.a, self.apiBase())) {
                            return .{ .stop = .{ .model = self.gaveUp(null, n, null, true) } };
                        }
                        const unbounded = self.cfg.flag("unbounded_connection_retries", true);
                        if (n.connectionFailure() and unbounded) {
                            const wait = @min(CONNECTION_RETRY_DELAY_S * std.math.pow(f64, 2.0, @floatFromInt(@min(connection_retries, 4))), 60.0);
                            last_net = n;
                            last_model = null;
                            switch (self.backoff(wait, reason, connection_retries, null, reason, "connection", null)) {
                                .ok => |go_on| if (!go_on) break,
                                .stop => |st| return .{ .stop = st },
                            }
                            connection_retries += 1;
                            continue;
                        }
                        last_net = n;
                        last_model = null;
                        handled = true;
                    },
                    .fatal => |m| return .{ .stop = .{ .model = failures.ModelError.make(self.a, 0, m) } },
                    .cancelled => return .{ .stop = .cancelled },
                },
            }
            if (!handled) {
                // Connection dropped in the request layer: retry as a stream failure.
                reason = "the connection failed";
            }
            if (core.requested()) return .{ .stop = .cancelled };
            if (retries >= limit) break;
            const wait = retry_after orelse retryDelay(self.io, self.a, retries);
            switch (self.backoff(wait, reason, retries, status, detail, "stream", limit)) {
                .ok => |go_on| if (!go_on) break,
                .stop => |st| return .{ .stop = st },
            }
            retries += 1;
        }
        if (last_model) |me| return .{ .stop = .{ .model = self.gaveUp(me, null, null, false) } };
        if (last_net) |n| return .{ .stop = .{ .model = self.gaveUp(null, n, null, false) } };
        if (last_signin) |m| return .{ .stop = .{ .model = self.gaveUp(null, null, m, false) } };
        return .{ .stop = .{ .model = self.gaveUp(null, null, null, false) } };
    }

    pub fn failureText(self: *Agent, err: failures.ModelError) []const u8 {
        const env_name = self.effectiveKeyEnv();
        const chatgpt = std.mem.eql(u8, JS.string(self.meta, "auth") orelse "", "chatgpt");
        return failures.failureText(self.a, err, self.apiBase(), self.cfg.model(), chatgpt, env_name, self.login_hint) catch "model call failed";
    }

    pub fn account(self: *Agent, resp: J) void {
        const u = JS.get(resp, "usage") orelse JS.obj();
        const inp = JS.intField(u, "input_tokens");
        const details = JS.get(u, "input_tokens_details") orelse JS.obj();
        const cached = JS.intField(details, "cached_tokens");
        const written = JS.intField(details, "cache_write_tokens");
        const out = JS.intField(u, "output_tokens");
        const odetails = JS.get(u, "output_tokens_details") orelse JS.obj();
        const reasoning = JS.intField(odetails, "reasoning_tokens");
        const priced = self.cfg.model();
        var cost: f64 = 0;
        var has_cost = false;
        if (pricing.ratesFor(self.io, self.a, &self.cfg) catch null) |rates| {
            cost = pricing.cost(rates, inp, cached, written, out);
            has_cost = true;
        } else if (JS.get(u, "cost_usd")) |cv| {
            if (JS.number(cv)) |reported| {
                cost = reported;
                has_cost = true;
            }
        }
        if (!has_cost) {
            JS.putBool(self.a, &self.meta, "cost_known", false) catch {};
            cost = 0.0;
        }
        self.metaAddInt("model_calls", 1) catch {};
        self.metaAddInt("input_tokens", inp) catch {};
        self.metaAddInt("cached_tokens", cached) catch {};
        self.metaAddInt("cache_write_tokens", written) catch {};
        self.metaAddInt("output_tokens", out) catch {};
        self.metaAddInt("reasoning_tokens", reasoning) catch {};
        const total = (JS.numberField(self.meta, "cost_usd") orelse 0.0) + cost;
        JS.putFloat(self.a, &self.meta, "cost_usd", JS.round(total, 6)) catch {};
        JS.putInt(self.a, &self.meta, "last_context_tokens", inp) catch {};
        const latency = JS.numberField(resp, "_latency_s") orelse 0.0;
        const total_latency = (JS.numberField(self.meta, "model_latency_s") orelse 0.0) + latency;
        JS.putFloat(self.a, &self.meta, "model_latency_s", JS.round(total_latency, 1)) catch {};
        self.context_est = null;
        var fields = JS.obj();
        JS.put(self.a, &fields, "request", if (self.req) |r| .{ .integer = r } else .null) catch {};
        JS.put(self.a, &fields, "model", JS.get(resp, "model") orelse .null) catch {};
        JS.putStr(self.a, &fields, "request_model", priced) catch {};
        if (self.compacting) JS.putStr(self.a, &fields, "purpose", "compaction") catch {};
        JS.put(self.a, &fields, "status", JS.get(resp, "status") orelse .null) catch {};
        JS.putInt(self.a, &fields, "input_tokens", inp) catch {};
        JS.putInt(self.a, &fields, "cached_tokens", cached) catch {};
        JS.putInt(self.a, &fields, "cache_write_tokens", written) catch {};
        JS.putInt(self.a, &fields, "output_tokens", out) catch {};
        JS.putInt(self.a, &fields, "reasoning_tokens", reasoning) catch {};
        JS.put(self.a, &fields, "cost_usd", if (has_cost) .{ .float = JS.round(cost, 6) } else .null) catch {};
        JS.putFloat(self.a, &fields, "latency_s", JS.round(latency, 1)) catch {};
        JS.put(self.a, &fields, "incomplete", JS.get(resp, "incomplete_details") orelse .null) catch {};
        self.journal("model_call", fields);
    }

    fn compactionEvent(self: *Agent, kind: []const u8, fields: J) void {
        self.journal(kind, fields);
        self.observe(kind, fields);
    }

    fn requestFingerprint(self: *Agent) []const u8 {
        const tools_j = self.tools() catch JS.arr(self.a);
        return compaction.requestFingerprintRev(self.a, &self.cfg, self.provider, self.prompt, tools_j, self.mcp_registry_revision) catch "";
    }

    fn contextTokens(self: *Agent) i64 {
        const baseline = JS.get(self.meta, "compaction_usage") orelse .null;
        const tools_j = self.tools() catch JS.arr(self.a);
        return compaction.contextTokens(self.a, baseline, self.items.array.items, self.requestFingerprint(), self.prompt, tools_j) catch 0;
    }

    const CompactResult = union(enum) { ok: bool, stop: Stop };

    pub fn compactContext(self: *Agent, force: bool) CompactResult {
        const opts = compaction.settings(&self.cfg);
        if (!opts.enabled) return .{ .ok = false };
        const before = self.contextTokens();
        const limit = compaction.threshold(&self.cfg, opts);
        if (!force and (limit == null or before <= limit.?)) return .{ .ok = false };
        const prepared_opt = compaction.prepare(self.a, self.items.array.items, opts.keep_recent_tokens) catch return .{ .ok = false };
        const prepared = prepared_opt orelse return .{ .ok = false };
        if (core.requested()) return .{ .stop = .cancelled };
        const original = JS.clone(self.a, self.items) catch return .{ .ok = false };
        const original_cfg = config.Config{ .v = JS.clone(self.a, self.cfg.v) catch self.cfg.v, .a = self.a };
        const last_context: J = JS.get(self.meta, "last_context_tokens") orelse .{ .integer = 0 };
        const context_est = self.context_est;
        const original_sha = self.transcript_sha;
        const reason: []const u8 = if (force) "overflow" else "threshold";
        var start_fields = JS.obj();
        JS.putInt(self.a, &start_fields, "tokens_before", before) catch {};
        JS.putStr(self.a, &start_fields, "reason", reason) catch {};
        self.observe("compaction_start", start_fields);
        self.compacting = true;
        const result = self.summarize(prepared, &original_cfg, last_context, context_est);
        self.compacting = false;
        self.summary_request = null;
        JS.put(self.a, &self.meta, "last_context_tokens", last_context) catch {};
        self.context_est = context_est;
        self.saveMeta();
        const summary = switch (result) {
            .ok => |s| s,
            .unusable => |m| {
                var ef = JS.obj();
                JS.putStr(self.a, &ef, "error", m) catch {};
                self.compactionEvent("compaction_failed", ef);
                return .{ .ok = false };
            },
            .stop => |st| switch (st) {
                .cancelled => return .{ .stop = .cancelled },
                .need_login => |m| {
                    var ef = JS.obj();
                    JS.putStr(self.a, &ef, "error", m) catch {};
                    self.compactionEvent("compaction_failed", ef);
                    return .{ .ok = false };
                },
                .model => |err| {
                    var ef = JS.obj();
                    JS.putStr(self.a, &ef, "error", self.failureText(err)) catch {};
                    self.compactionEvent("compaction_failed", ef);
                    return .{ .ok = false };
                },
            },
        };
        if (core.requested()) return .{ .stop = .cancelled };
        const text = std.fmt.allocPrint(self.a, "{s}{s}{s}", .{ compaction.PREFIX, summary, compaction.SUFFIX }) catch return .{ .ok = false };
        var replacement = JS.arr(self.a);
        replacement.array.append(providers.userText(self.a, self.provider, text) catch return .{ .ok = false }) catch return .{ .ok = false };
        for (prepared.kept) |it| replacement.array.append(it) catch {};
        if (std.mem.trim(u8, summary, " \t\r\n").len == 0 or compaction.estimateItems(replacement.array.items) >= compaction.estimateItems(original.array.items)) {
            var ef = JS.obj();
            JS.putStr(self.a, &ef, "error", "the summary would not reduce the context") catch {};
            self.compactionEvent("compaction_failed", ef);
            return .{ .ok = false };
        }
        self.loadTranscriptIfEdited("before the call");
        if (!std.mem.eql(u8, self.transcript_sha, original_sha)) {
            var ef = JS.obj();
            JS.putStr(self.a, &ef, "error", "the transcript changed while summarizing; kept the edit") catch {};
            self.compactionEvent("compaction_failed", ef);
            return .{ .ok = false };
        }
        const uuid = core.uuid4Hex(self.io, self.a) catch "00000000";
        const archive = std.fmt.allocPrint(self.a, "{s}/compaction-{d:0>4}-{s}.json", .{ self.out_dir, @as(u64, @intCast(@max(self.turn(), 0))), uuid[0..8] }) catch "";
        var archive_doc = JS.obj();
        JS.put(self.a, &archive_doc, "items", original) catch {};
        if (archive.len != 0) _ = fsutil.writeJson(self.io, self.a, archive, archive_doc) catch null;
        self.trace.edit(self.turn(), "compaction", original.array.items, replacement.array.items) catch {};
        const new_items = replacement.array.items.len;
        self.items = replacement;
        self.request_ends.clearRetainingCapacity();
        _ = self.meta.object.orderedRemove("compaction_usage");
        self.context_est = self.contextTokens();
        self.edited_pending = true;
        self.saveTranscript(true);
        self.saveMeta();
        var cf = JS.obj();
        JS.putInt(self.a, &cf, "tokens_before", before) catch {};
        JS.put(self.a, &cf, "estimated_tokens_after", if (self.context_est) |e| .{ .integer = e } else .null) catch {};
        JS.putInt(self.a, &cf, "old_items", @intCast(original.array.items.len)) catch {};
        JS.putInt(self.a, &cf, "new_items", @intCast(new_items)) catch {};
        JS.putStr(self.a, &cf, "archive", archive) catch {};
        JS.putStr(self.a, &cf, "reason", reason) catch {};
        self.compactionEvent("compaction", cf);
        return .{ .ok = true };
    }

    fn summarize(self: *Agent, prepared: compaction.Prepared, original_cfg: *const config.Config, last_context: J, context_est: ?i64) SummaryFailure {
        const Task = struct { messages: []const J, previous: []const u8, split: bool };
        var tasks = std.ArrayList(Task).empty;
        defer tasks.deinit(self.a);
        tasks.append(self.a, .{ .messages = prepared.history, .previous = prepared.previous, .split = false }) catch {};
        if (prepared.prefix.len != 0) tasks.append(self.a, .{ .messages = prepared.prefix, .previous = "", .split = true }) catch {};
        var parts = std.ArrayList([]const u8).empty;
        defer parts.deinit(self.a);
        for (tasks.items) |task| {
            if (task.messages.len == 0 and task.previous.len == 0) continue;
            const content_text = compaction.prompt(self.a, task.messages, self.provider, task.previous, task.split) catch return .{ .unusable = "out of memory" };
            var items_a = JS.arr(self.a);
            items_a.array.append(providers.userText(self.a, self.provider, content_text) catch return .{ .unusable = "out of memory" }) catch {};
            var cap: i64 = if (original_cfg.number("max_output_tokens")) |n| @intFromFloat(n) else 16384;
            if (original_cfg.number("context_window")) |window| {
                cap = @min(cap, @as(i64, @intFromFloat(window)) - compaction.estimateItems(items_a.array.items) - compaction.estimate(JS.str(compaction.SYSTEM)) - 1024);
            }
            if (cap < 256) return .{ .unusable = "not enough context space to generate a summary" };
            var extra: J = if (JS.get(original_cfg.v, "request_extra")) |re| (if (re == .object) JS.clone(self.a, re) catch JS.obj() else JS.obj()) else JS.obj();
            for ([_][]const u8{ "tools", "tool_choice", "parallel_tool_calls", "messages", "input", "system", "instructions", "max_tokens", "max_completion_tokens", "max_output_tokens", "response_format", "text" }) |key| {
                _ = extra.object.orderedRemove(key);
            }
            const cfg_copy = config.Config{ .v = JS.clone(self.a, original_cfg.v) catch return .{ .unusable = "out of memory" }, .a = self.a };
            var cfg2 = cfg_copy;
            cfg2.set("max_output_tokens", .{ .integer = cap }) catch {};
            cfg2.set("mid_turn_steering", JS.str("off")) catch {};
            cfg2.set("parallel_tool_calls", JS.boolean(true)) catch {};
            cfg2.set("request_extra", extra) catch {};
            self.summary_request = .{ .prompt = compaction.SYSTEM, .cfg = cfg2, .items = items_a.array.items };
            const resp = switch (self.callModel()) {
                .ok => |r| r,
                .stop => |st| return .{ .stop = st },
            };
            self.account(resp);
            JS.put(self.a, &self.meta, "last_context_tokens", last_context) catch {};
            self.context_est = context_est;
            const digest = providers.digest(self.a, self.provider, resp, false) catch return .{ .unusable = "summary digest failed" };
            var refused = JS.truthy(JS.get(resp, "refusal") orelse .null) or std.mem.eql(u8, JS.string(resp, "stop_reason") orelse "", "refusal");
            if (JS.get(resp, "output")) |output| if (output == .array) {
                for (output.array.items) |item| {
                    if (JS.get(item, "content")) |content| if (content == .array) {
                        for (content.array.items) |p| if (std.mem.eql(u8, JS.string(p, "type") orelse "", "refusal")) {
                            refused = true;
                        };
                    };
                }
            };
            if (!std.mem.eql(u8, JS.string(resp, "status") orelse "", "completed") or digest.calls.len != 0 or std.mem.trim(u8, digest.text, " \t\r\n").len == 0 or refused) {
                return .{ .unusable = "the summary was empty, incomplete, refused, or contained tool calls" };
            }
            const text_trim = std.mem.trim(u8, digest.text, " \t\r\n");
            if (task.split) {
                parts.append(self.a, std.fmt.allocPrint(self.a, "## Current Task (Early Messages)\n{s}", .{text_trim}) catch "") catch {};
            } else parts.append(self.a, self.a.dupe(u8, text_trim) catch "") catch {};
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.a);
        for (parts.items, 0..) |p, i| {
            if (i > 0) out.appendSlice(self.a, "\n\n") catch {};
            out.appendSlice(self.a, p) catch {};
        }
        return .{ .ok = out.toOwnedSlice(self.a) catch "" };
    }

    // ---- tools ---------------------------------------------------------------------------------------------- //

    fn outPath(self: *Agent, k: usize) []const u8 {
        return std.fmt.allocPrint(self.a, "{s}/t{d:0>3}_c{d}.txt", .{ self.out_dir, @as(u64, @intCast(@max(self.turn(), 0))), @as(u64, @intCast(k)) }) catch "";
    }

    fn which(self: *Agent, name: []const u8) ?[]const u8 {
        const path = env.get("PATH") orelse return null;
        var it = std.mem.splitScalar(u8, path, ':');
        while (it.next()) |dir| {
            const full = std.fs.path.join(self.a, &.{ dir, name }) catch continue;
            if (fsutil.exists(self.io, full)) return full;
        }
        return null;
    }

    fn readOutput(self: *Agent, path: []const u8) []const u8 {
        const file = Io.Dir.cwd().openFile(self.io, path, .{}) catch return "";
        defer file.close(self.io);
        const st = file.stat(self.io) catch return "";
        if (st.size <= WHOLE_OUTPUT_BYTES) {
            return fsutil.readFileNoLimit(self.io, self.a, path) orelse "";
        }
        const half: usize = @intCast(WHOLE_OUTPUT_BYTES / 2);
        const head = self.a.alloc(u8, half) catch return "";
        _ = file.readPositionalAll(self.io, head, 0) catch {};
        const tail = self.a.alloc(u8, half) catch return head;
        _ = file.readPositionalAll(self.io, tail, st.size - half) catch {};
        return std.fmt.allocPrint(self.a, "{s}\n…[{d} bytes omitted here; full output: {s}]…\n{s}", .{ head, st.size - WHOLE_OUTPUT_BYTES, path, tail }) catch head;
    }

    pub fn toolBashForTest(self: *Agent, args: J, k: usize) BashResult {
        return self.toolBash(args, k);
    }

    fn toolBash(self: *Agent, args: J, k: usize) BashResult {
        const cmd: []const u8 = switch (JS.get(args, "command") orelse .null) {
            .string => |s| s,
            else => |v| if (!JS.truthy(v)) "" else (JS.default(self.a, v) catch ""),
        };
        const raw_timeout: J = blk: {
            const tv = JS.get(args, "timeout_s") orelse .null;
            if (tv != .null) break :blk tv;
            const v = JS.get(self.cfg.v, "bash_timeout_s") orelse .null;
            if (JS.truthy(v)) break :blk v;
            break :blk JS.int(120);
        };
        const timeout_num = JS.number(raw_timeout);
        if (timeout_num == null or !std.math.isFinite(timeout_num.?)) {
            const shown = providers.utf8Take(JS.default(self.a, raw_timeout) catch "", 200);
            return .{ .ok = std.fmt.allocPrint(self.a, "bash: timeout_s must be a number of seconds, got {s}; the command was not run", .{shown}) catch "" };
        }
        const timeout: i64 = @intFromFloat(@trunc(timeout_num.?));
        if (timeout < 1 or timeout > 86400) {
            return .{ .ok = std.fmt.allocPrint(self.a, "bash: timeout_s must be between 1 and 86400 seconds, got {d}; the command was not run", .{timeout}) catch "" };
        }
        const cwd = self.cfg.textOr(self.a, "workdir", "/app") catch "/app";
        fsutil.makePath(self.io, cwd);
        const outfile = self.outPath(k);
        var source_map = std.process.Environ.createMap(env.current, self.a) catch return .{ .io_error = "cannot read environment" };
        defer source_map.deinit();
        var child_env = shellenv.filterEnv(self.a, &source_map, JS.get(self.cfg.v, "shell_environment_policy") orelse .null) catch return .{ .io_error = "cannot filter environment" };
        defer child_env.deinit();
        child_env.put("FREEHAND_SESSION", self.h) catch {};
        if (self.hooks_obj) |h| {
            if (h.preBash(cmd)) |blocked| {
                return .{ .ok = std.fmt.allocPrint(self.a, "bash: blocked by hook: {s}", .{blocked}) catch "" };
            }
        }
        const t1 = core.now();
        const prefix = std.fmt.allocPrint(self.a, "$ {s}\n", .{cmd}) catch "$ \n";
        fsutil.ensureParent(self.io, outfile) catch {};
        const out_file = Io.Dir.cwd().createFile(self.io, outfile, .{ .truncate = true }) catch |e| return .{ .io_error = @errorName(e) };
        out_file.writeStreamingAll(self.io, prefix) catch {};
        const shell = self.which("bash") orelse self.which("sh") orelse "bash";
        const cwd_opt: std.process.Child.Cwd = if (fsutil.isDir(self.io, cwd)) .{ .path = cwd } else .inherit;
        const sb_profile = sandbox.parse(self.cfg.get("sandbox_profile"));
        var base_argv = [_][]const u8{ shell, "-lc", cmd };
        var spawn_argv: []const []const u8 = &base_argv;
        if (sb_profile.mode != .unsandboxed) {
            switch (sandbox.check(sb_profile)) {
                .ok => {},
                .err => |m| {
                    out_file.close(self.io);
                    return .{ .ok = std.fmt.allocPrint(self.a, "bash: required sandbox '{s}' is unavailable ({s}); the command was not run", .{ sb_profile.raw, m }) catch "sandbox unavailable" };
                },
            }
            spawn_argv = sandbox.wrapArgv(self.io, self.a, sb_profile, &base_argv) catch {
                out_file.close(self.io);
                return .{ .ok = "bash: could not prepare the sandbox wrapper (install zhand on PATH or set ZHAND_SANDBOX_HELPER); the command was not run" };
            };
        }
        var child = std.process.spawn(self.io, .{
            .argv = spawn_argv,
            .cwd = cwd_opt,
            .environ_map = &child_env,
            .stdin = .ignore,
            .stdout = .{ .file = out_file },
            .stderr = .{ .file = out_file },
            .pgid = 0,
        }) catch |e| {
            out_file.close(self.io);
            return .{ .io_error = @errorName(e) };
        };
        out_file.close(self.io);
        const term = process.waitChild(self.io, &child, @floatFromInt(timeout), true);
        if (term.cancelled or core.requested()) return .cancelled;
        const rc: i32 = term.code orelse -(term.signal orelse 0);
        const killed = term.timed_out;
        const dur = core.now() - t1;
        if (self.hooks_obj) |h| h.postBash(cmd, rc, dur);
        const raw_bytes = self.readOutput(outfile);
        // Bash output is arbitrary bytes; decode it like Rust's `String::from_utf8_lossy` so the
        // transcript, journal and JSON writers only ever see valid UTF-8.
        const decoded = core.lossyUtf8OrSelf(self.a, raw_bytes);
        const raw_out = if (std.mem.startsWith(u8, decoded, prefix)) decoded[prefix.len..] else decoded;
        self.metaAddInt("bash_calls", 1) catch {};
        var jf = JS.obj();
        JS.putStr(self.a, &jf, "tool", "bash") catch {};
        JS.putInt(self.a, &jf, "exit_code", rc) catch {};
        JS.putBool(self.a, &jf, "killed", killed) catch {};
        JS.putFloat(self.a, &jf, "duration_s", JS.round(dur, 1)) catch {};
        JS.putInt(self.a, &jf, "chars", @intCast(compaction.utf8Len(raw_out))) catch {};
        JS.putStr(self.a, &jf, "output", outfile) catch {};
        if (sb_profile.mode != .unsandboxed) {
            JS.putStr(self.a, &jf, "sandbox", if (sb_profile.network_off) "landlock+no-network" else "landlock") catch {};
        }
        if (term.cleanup.descendants_seen != 0 or term.cleanup.uncertain) {
            JS.putInt(self.a, &jf, "descendants_seen", @intCast(term.cleanup.descendants_seen)) catch {};
            JS.putInt(self.a, &jf, "descendants_killed", @intCast(term.cleanup.descendants_killed)) catch {};
            JS.putInt(self.a, &jf, "daemonized_descendants", @intCast(term.cleanup.daemonized)) catch {};
            JS.putBool(self.a, &jf, "cleanup_uncertain", term.cleanup.uncertain) catch {};
            if (term.cleanup.detail.len != 0) JS.putStr(self.a, &jf, "cleanup_detail", term.cleanup.detail) catch {};
        }
        self.journal("tool_result", jf);
        var max: usize = 40000;
        if (self.cfg.number("tool_output_max_chars")) |n| max = if (n < 0) 0 else @intFromFloat(n);
        const shown = transcript.truncateMiddle(self.a, raw_out, max, outfile) catch raw_out;
        const base_tail = if (killed)
            std.fmt.allocPrint(self.a, "[killed after {d}s timeout]", .{timeout}) catch "[killed]"
        else
            std.fmt.allocPrint(self.a, "[exit {d}, {d:.1}s]", .{ rc, dur }) catch "[exit]";
        var cleanup_buf: [256]u8 = undefined;
        const tail = if (term.cleanup.descendants_seen != 0 or term.cleanup.uncertain)
            std.fmt.allocPrint(self.a, "{s}\n[cleanup: {s}]", .{ base_tail, process.cleanupSummary(term.cleanup, &cleanup_buf) }) catch base_tail
        else
            base_tail;
        const trimmed = std.mem.trimEnd(u8, shown, "\n");
        if (std.mem.trim(u8, shown, " \t\r\n").len == 0) return .{ .ok = tail };
        return .{ .ok = std.fmt.allocPrint(self.a, "{s}\n{s}", .{ trimmed, tail }) catch tail };
    }

    fn sessionLock(self: *Agent) union(enum) { ok: fsutil.FileLock, err: []const u8 } {
        const name = std.fs.path.basename(self.h);
        const path = std.fs.path.join(self.a, &.{ self.state_dir, "session.lock" }) catch return .{ .err = "cannot lock session" };
        const lock_opt = fsutil.acquireLock(self.io, path, false) catch |e| return .{ .err = std.fmt.allocPrint(self.a, "cannot lock session {s}: {s}", .{ name, @errorName(e) }) catch "cannot lock session" };
        const lock = lock_opt orelse return .{ .err = std.fmt.allocPrint(self.a, "session {s} is already running in another Freehand process", .{name}) catch "session locked" };
        return .{ .ok = lock };
    }

    pub fn statusLine(self: *Agent) []const u8 {
        const cost_known = if (JS.get(self.meta, "cost_known")) |v| JS.truthy(v) else true;
        const cost_s = if (cost_known) std.fmt.allocPrint(self.a, " | ${d:.2}", .{JS.numberField(self.meta, "cost_usd") orelse 0.0}) catch "" else "";
        var window_s: []const u8 = "";
        if (self.cfg.number("context_window")) |w| window_s = std.fmt.allocPrint(self.a, " / {s}", .{commas(self.a, @intFromFloat(w)) catch ""}) catch "";
        const elapsed = (core.now() - (JS.numberField(self.meta, "t0") orelse core.now())) / 60.0;
        return std.fmt.allocPrint(self.a, "[harness] turn {d} | context {s}{s} tokens | total in {s} (cached {s}) out {s}{s} | {d:.1} min elapsed", .{
            self.turn(),                                           commas(self.a, self.metaInt("last_context_tokens")) catch "", window_s,
            commas(self.a, self.metaInt("input_tokens")) catch "", commas(self.a, self.metaInt("cached_tokens")) catch "",       commas(self.a, self.metaInt("output_tokens")) catch "",
            cost_s,                                                elapsed,
        }) catch "[harness]";
    }

    pub fn finish(self: *Agent, pstatus: []const u8, summary: []const u8) void {
        JS.putStr(self.a, &self.meta, "status", pstatus) catch {};
        JS.putStr(self.a, &self.meta, "finish_summary", summary) catch {};
        const result_md = std.fmt.allocPrint(self.a, "# {s}\n\n{s}\n", .{ pstatus, summary }) catch "";
        fsutil.writeFile(self.io, self.a, std.fs.path.join(self.a, &.{ self.log_dir, "result.md" }) catch return, result_md, null) catch {};
        var jf = JS.obj();
        JS.putStr(self.a, &jf, "status", pstatus) catch {};
        JS.putStr(self.a, &jf, "summary", providers.utf8Take(summary, 2000)) catch {};
        self.journal("finish", jf);
        self.saveTranscript(true);
        self.saveMeta();
        const cost_known = if (JS.get(self.meta, "cost_known")) |v| JS.truthy(v) else true;
        const cost = if (cost_known) std.fmt.allocPrint(self.a, "${d:.2}", .{JS.numberField(self.meta, "cost_usd") orelse 0.0}) catch "$0.00" else self.a.dupe(u8, "cost unknown") catch "";
        self.log(std.fmt.allocPrint(self.a, "finished: {s} after {d} turns, {s}", .{ pstatus, self.turn(), cost }) catch "");
    }

    pub const StartResult = union(enum) { ok: bool, err: []const u8 };

    pub fn start(self: *Agent) StartResult {
        const resumed = self.loadState();
        self.loadConfig();
        self.provider = providers.Kind.of(&self.cfg) catch return .{ .err = std.fmt.allocPrint(self.a, "unknown provider '{s}'; choose one of {s}", .{ self.cfg.textOr(self.a, "provider", "") catch "", providers.CHOICES_HELP }) catch "unknown provider" };
        self.loadPrompt();
        JS.putStr(self.a, &self.meta, "src_hash", std.fmt.allocPrint(self.a, "zhand-{s}", .{VERSION}) catch "zhand") catch {};
        if (resumed) _ = self.repairToolPairs();
        return .{ .ok = resumed };
    }

    pub const RunResult = union(enum) { rc: i32, stop: Stop };

    pub fn run(self: *Agent) RunResult {
        const lock = switch (self.sessionLock()) {
            .ok => |l| l,
            .err => |m| return .{ .stop = .{ .model = failures.ModelError.make(self.a, 0, m) } },
        };
        var lock_guard = lock;
        defer lock_guard.release();
        const resumed = switch (self.start()) {
            .ok => |r| r,
            .err => |m| return .{ .stop = .{ .model = failures.ModelError.make(self.a, 0, m) } },
        };
        if (!resumed) {
            const task = fsutil.readFileNoLimit(self.io, self.a, std.fs.path.join(self.a, &.{ self.h, "task.md" }) catch "") orelse self.a.dupe(u8, "No task given.") catch "";
            var arr = JS.arr(self.a);
            arr.array.append(providers.userText(self.a, self.provider, task) catch return .{ .stop = .{ .model = failures.ModelError.make(self.a, 0, "out of memory") } }) catch {};
            self.items = arr;
            self.saveTranscript(true);
            self.log(std.fmt.allocPrint(self.a, "start: model={s} effort={s} api={s}", .{ self.cfg.model(), self.cfg.textOr(self.a, "reasoning_effort", "None") catch "None", self.cfg.textOr(self.a, "api_base", "None") catch "None" }) catch "");
        } else {
            self.log(std.fmt.allocPrint(self.a, "resumed at turn {d} ({d} items)", .{ self.turn(), self.items.array.items.len }) catch "");
        }
        const outcome = switch (self.runTurn(false)) {
            .ok => |o| o,
            .stop => |st| return .{ .stop = st },
        };
        self.finish(outcome.status, outcome.summary);
        const rc: i32 = if (std.mem.eql(u8, outcome.status, "error") or std.mem.eql(u8, outcome.status, "stopped_usage_limit")) 1 else 0;
        return .{ .rc = rc };
    }

    pub fn submit(self: *Agent, text: []const u8) SubmitResult {
        return self.submitParts(text, &.{});
    }

    pub const SubmitResult = union(enum) { ok: Outcome, stop: Stop };

    pub fn submitParts(self: *Agent, text: []const u8, images: []const J) SubmitResult {
        const lock = switch (self.sessionLock()) {
            .ok => |l| l,
            .err => |m| return .{ .stop = .{ .model = failures.ModelError.make(self.a, 0, m) } },
        };
        var lock_guard = lock;
        defer lock_guard.release();
        if (core.requested()) return .{ .stop = .cancelled };
        _ = self.sync();
        self.loadTranscriptIfEdited("between turns");
        self.flushNotes();
        const count = images.len;
        var parts = JS.arr(self.a);
        var tp = JS.obj();
        JS.putStr(self.a, &tp, "type", "input_text") catch {};
        JS.putStr(self.a, &tp, "text", text) catch {};
        parts.array.append(tp) catch {};
        for (images) |im| parts.array.append(im) catch {};
        self.items.array.append(providers.user(self.a, self.provider, parts.array.items) catch return .{ .stop = .{ .model = failures.ModelError.make(self.a, 0, "out of memory") } }) catch {};
        var jf = JS.obj();
        JS.putStr(self.a, &jf, "text", text) catch {};
        JS.putInt(self.a, &jf, "images", @intCast(count)) catch {};
        self.journal("user", jf);
        JS.putStr(self.a, &self.meta, "status", "running") catch {};
        self.saveTranscript(true);
        const outcome = switch (self.runTurn(true)) {
            .ok => |o| o,
            .stop => |st| return .{ .stop = st },
        };
        const done = std.mem.eql(u8, outcome.status, "replied") or std.mem.eql(u8, outcome.status, "done");
        JS.putStr(self.a, &self.meta, "status", if (done) "idle" else outcome.status) catch {};
        JS.put(self.a, &self.meta, "finish_summary", if (done) .null else JS.str(outcome.summary)) catch {};
        if (std.mem.eql(u8, outcome.status, "error")) {
            var tf = JS.obj();
            JS.putStr(self.a, &tf, "status", outcome.status) catch {};
            JS.putStr(self.a, &tf, "summary", outcome.summary) catch {};
            self.journal("turn_end", tf);
        }
        self.saveMeta();
        return .{ .ok = outcome };
    }

    pub fn addUserContext(self: *Agent, text: []const u8) void {
        self.loadTranscriptIfEdited("between turns");
        self.items.array.append(providers.userText(self.a, self.provider, text) catch return) catch {};
        var jf = JS.obj();
        JS.putStr(self.a, &jf, "text", text) catch {};
        JS.putBool(self.a, &jf, "context_only", true) catch {};
        self.journal("user", jf);
        self.saveTranscript(true);
    }

    /// Thread-safe: live TUI input threads queue while the owning agent thread runs. The
    /// cross-thread transport owns its text/parts with `c_allocator`; `takePending` copies
    /// them into the agent's own allocator on the owning thread and frees the originals.
    pub fn queueMessage(self: *Agent, text: []const u8, images: J) void {
        const ca = std.heap.c_allocator;
        const owned_text = ca.dupe(u8, text) catch return;
        const owned_images = JS.clone(ca, images) catch {
            ca.free(owned_text);
            return;
        };
        self.inbox_mutex.lock(self.io) catch {
            ca.free(owned_text);
            freeJAllocated(ca, owned_images);
            return;
        };
        defer self.inbox_mutex.unlock(self.io);
        self.inbox.append(ca, .{ .text = owned_text, .images = owned_images }) catch {
            ca.free(owned_text);
            freeJAllocated(ca, owned_images);
        };
    }

    pub fn takePending(self: *Agent, limit: ?usize) []Queued {
        self.inbox_mutex.lock(self.io) catch return &.{};
        defer self.inbox_mutex.unlock(self.io);
        const n = if (limit) |l| @min(l, self.inbox.items.len) else self.inbox.items.len;
        if (n == 0) return &.{};
        const out = self.a.alloc(Queued, n) catch return &.{};
        var made: usize = 0;
        for (self.inbox.items[0..n]) |q| {
            const text = self.a.dupe(u8, q.text) catch break;
            const images = JS.clone(self.a, q.images) catch {
                self.a.free(text);
                break;
            };
            out[made] = .{ .text = text, .images = images };
            made += 1;
        }
        if (made < n) {
            // Leave the inbox untouched if copying into the agent allocator failed.
            for (out[0..made]) |q| {
                self.a.free(q.text);
                freeJAllocated(self.a, q.images);
            }
            self.a.free(out);
            return &.{};
        }
        for (self.inbox.items[0..n]) |q| freeQueuedC(q);
        // Remove delivered messages from the front.
        var i: usize = 0;
        while (i + n < self.inbox.items.len) : (i += 1) self.inbox.items[i] = self.inbox.items[i + n];
        self.inbox.shrinkRetainingCapacity(i);
        return out;
    }

    /// Takes back the newest queued message matching `text`, unless the model already read it.
    pub fn unqueueMessage(self: *Agent, text: []const u8) bool {
        self.inbox_mutex.lock(self.io) catch return false;
        defer self.inbox_mutex.unlock(self.io);
        var i = self.inbox.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.inbox.items[i].text, text)) {
                const removed = self.inbox.orderedRemove(i);
                freeQueuedC(removed);
                return true;
            }
        }
        return false;
    }

    pub fn askOnce(self: *Agent, prompt: []const u8, text: []const u8) union(enum) { ok: J, err: []const u8 } {
        var token: ?[]const u8 = null;
        var kind: []const u8 = "none";
        switch (self.credentials(false)) {
            .ok => |c| {
                token = c.token;
                kind = c.kind;
            },
            .err => |e| return .{ .err = switch (e) {
                .need_login => |m| m,
                .failed => |m| m,
            } },
        }
        var items_a = JS.arr(self.a);
        items_a.array.append(providers.userText(self.a, self.provider, text) catch return .{ .err = "out of memory" }) catch {};
        self.summary_request = .{ .prompt = prompt, .cfg = config.Config{ .v = JS.clone(self.a, self.cfg.v) catch self.cfg.v, .a = self.a }, .items = items_a.array.items };
        const res = self.sendOnce(token, std.mem.eql(u8, kind, "chatgpt"));
        self.summary_request = null;
        switch (res) {
            .ok => |v| return .{ .ok = v },
            .err => |e| return .{ .err = std.fmt.allocPrint(self.a, "{s}", .{@tagName(e)}) catch "model call failed" },
        }
    }

    pub fn sync(self: *Agent) bool {
        const meta_path = std.fs.path.join(self.a, &.{ self.state_dir, "meta.json" }) catch return false;
        const meta = fsutil.readJson(self.io, self.a, meta_path) orelse return false;
        const theirs = JS.string(meta, "transcript_sha") orelse return false;
        if (theirs.len == 0 or std.mem.eql(u8, theirs, self.transcript_sha)) return false;
        const raw = fsutil.readFileNoLimit(self.io, self.a, std.fs.path.join(self.a, &.{ self.h, "transcript.json" }) catch return false) orelse return false;
        const sha = core.sha256Hex(self.a, raw) catch return false;
        if (!std.mem.eql(u8, sha, theirs)) return false;
        _ = self.loadState();
        self.context_est = null;
        return true;
    }

    pub fn interrupted(self: *Agent) void {
        const open = providers.openCalls(self.a, self.provider, self.items.array.items) catch &.{};
        for (open) |call_id| {
            self.items.array.append(providers.toolResult(self.a, self.provider, call_id, "[interrupted by the user before this finished]") catch continue) catch {};
        }
        self.notes.append(self.a, "[harness] the user interrupted your previous turn.") catch {};
        self.journal("interrupt", JS.obj());
        JS.putStr(self.a, &self.meta, "status", "idle") catch {};
        core.clear();
        self.saveTranscript(true);
        self.saveMeta();
    }

    fn contextFull(self: *Agent) Outcome {
        var window_s: []const u8 = "";
        if (self.cfg.number("context_window")) |w| window_s = std.fmt.allocPrint(self.a, " of {s}", .{commas(self.a, @intFromFloat(w)) catch ""}) catch "";
        const last = commas(self.a, self.metaInt("last_context_tokens")) catch "";
        return .{
            .status = "context_full",
            .summary = std.fmt.allocPrint(self.a, "the context no longer fits the model's window{s} tokens (last request: {s} tokens before this turn)", .{ window_s, last }) catch "context full",
        };
    }

    fn maxCostReached(self: *Agent) ?Outcome {
        const max = self.cfg.number("max_cost_usd") orelse return null;
        const cost = JS.numberField(self.meta, "cost_usd") orelse 0.0;
        if (cost < max) return null;
        var shown: []const u8 = "";
        switch (self.cfg.get("max_cost_usd")) {
            .float => |f| shown = JS.floatRepr(self.a, f) catch "",
            .integer => |i| shown = std.fmt.allocPrint(self.a, "{d}", .{i}) catch "",
            else => |v| shown = JS.default(self.a, v) catch "",
        }
        return .{ .status = "stopped_max_cost", .summary = std.fmt.allocPrint(self.a, "max_cost_usd={s} reached", .{shown}) catch "max cost reached" };
    }

    const RecoverResult = union(enum) { outcome: ?Outcome, stop: Stop };

    fn recover(self: *Agent, err: failures.ModelError, overflow_compacted: *bool) RecoverResult {
        const body = err.body;
        const clipped = providers.utf8Take(body, 1500);
        if (err.status == 400 and failures.effortRejected(body)) {
            return .{ .outcome = .{ .status = "error", .summary = self.failureText(err) } };
        }
        const compacting_on = compaction.settings(&self.cfg).enabled;
        if (compacting_on and compaction.overflow(err.status, err.code, body)) {
            if (!overflow_compacted.*) {
                switch (self.compactContext(true)) {
                    .ok => |yes| if (yes) {
                        overflow_compacted.* = true;
                        return .{ .outcome = null };
                    },
                    .stop => |st| return .{ .stop = st },
                }
            }
            return .{ .outcome = self.contextFull() };
        }
        const last_good = std.fs.path.join(self.a, &.{ self.state_dir, "transcript.last_good.json" }) catch "";
        if (err.status == 400 and fsutil.exists(self.io, last_good) and self.edited_pending) {
            const good_raw = fsutil.readJson(self.io, self.a, last_good);
            var new_items = JS.arr(self.a);
            if (good_raw) |g| if (JS.get(g, "items")) |items_j| if (items_j == .array) {
                for (items_j.array.items) |x| new_items.array.append(x) catch {};
            };
            self.items = new_items;
            self.appendNote(std.fmt.allocPrint(self.a, "[harness] the API rejected your edited transcript (HTTP 400); the last accepted transcript was restored. Error: {s}", .{clipped}) catch "");
            var jf = JS.obj();
            JS.putStr(self.a, &jf, "error", clipped) catch {};
            self.journal("transcript_revert", jf);
            self.edited_pending = false;
            self.saveTranscript(true);
            self.saveMeta();
            return .{ .outcome = null };
        }
        if (err.status == 400 and failures.unpaired(body) and self.repairToolPairs() > 0) {
            return .{ .outcome = null };
        }
        const image_rejected = (err.status == 400 and failures.mentionsImages(body)) or (err.status == 200 and failures.imageInputError(body));
        if (image_rejected and providers.stripImages(self.a, self.provider, &self.items) > 0) {
            if (err.status == 400) {
                self.appendNote(std.fmt.allocPrint(self.a, "[harness] the API rejected an attached image (HTTP 400), so every image attached so far was removed from your transcript. Inspect such files with bash before viewing them. Error: {s}", .{providers.utf8Take(body, 1000)}) catch "");
            }
            var jf = JS.obj();
            JS.putStr(self.a, &jf, "error", providers.utf8Take(body, 1000)) catch {};
            self.journal("image_strip", jf);
            self.saveTranscript(true);
            self.saveMeta();
            return .{ .outcome = null };
        }
        if (err.status == 400 and failures.mentionsReasoning(body) and providers.stripReasoning(self.a, self.provider, &self.items) > 0) {
            self.appendNote(std.fmt.allocPrint(self.a, "[harness] the API rejected earlier reasoning items (HTTP 400), so they were removed from your transcript. Error: {s}", .{providers.utf8Take(body, 1000)}) catch "");
            var jf = JS.obj();
            JS.putStr(self.a, &jf, "error", providers.utf8Take(body, 1000)) catch {};
            self.journal("reasoning_strip", jf);
            self.saveTranscript(true);
            self.saveMeta();
            return .{ .outcome = null };
        }
        if (err.code != null and std.mem.eql(u8, err.code.?, failures.USAGE_LIMIT_CODE)) {
            return .{ .outcome = .{
                .status = "stopped_usage_limit",
                .summary = std.fmt.allocPrint(self.a, "Usage limit reached on your ChatGPT plan (or on Freehand's share of it). Manage usage: {s}", .{failures.USAGE_URL}) catch "usage limit reached",
            } };
        }
        if ((err.code != null and std.mem.eql(u8, err.code.?, "context_length_exceeded")) or failures.contextFull(body)) {
            return .{ .outcome = self.contextFull() };
        }
        return .{ .outcome = .{ .status = "error", .summary = self.failureText(err) } };
    }

    pub const TurnResult = union(enum) { ok: Outcome, stop: Stop };

    const ParallelPlan = struct {
        call: providers.ToolCall,
        name: []const u8,
        args: J,
        idx: usize,
    };

    const ParallelTask = struct {
        name: []const u8,
        args: J,
        root: []const u8,
        read_only: bool,
        out_dir: []const u8,
        settings_j: ?J,
        gate_ctx: ?*anyopaque,
        gate_acquire: ?*const fn (ctx: *anyopaque) bool,
        gate_release: ?*const fn (ctx: *anyopaque) void,
    };

    const ParallelOutcome = struct {
        text: []const u8 = "",
        arena: ?*std.heap.ArenaAllocator = null,
        canceled: bool = false,
        permit_refused: bool = false,
    };

    const ParallelCtx = struct {
        io: Io,

        fn run(self: *const ParallelCtx, task: ParallelTask) ParallelOutcome {
            if (core.requested()) return .{ .canceled = true };
            if (task.gate_acquire) |acquire| {
                if (!acquire(task.gate_ctx.?)) return .{ .permit_refused = true };
            }
            defer if (task.gate_release) |release| release(task.gate_ctx.?);
            const arena = std.heap.c_allocator.create(std.heap.ArenaAllocator) catch return .{};
            arena.* = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            const tctx = tools_mod.Context{
                .io = self.io,
                .a = arena.allocator(),
                .root = task.root,
                .read_only = task.read_only,
                .settings_j = task.settings_j,
                .out_dir = task.out_dir,
            };
            const res = tools_mod.execute(tctx, task.name, task.args);
            return .{ .text = res.text, .arena = arena };
        }
    };

    fn maxToolsPerTurn(self: *Agent) usize {
        const n: i64 = if (self.cfg.number("max_tools_per_turn")) |v| @intFromFloat(v) else 64;
        return @intCast(std.math.clamp(n, 1, 256));
    }

    fn parallelReadLimit(self: *Agent) usize {
        const n: i64 = if (self.cfg.number("parallel_read_limit")) |v| @intFromFloat(v) else 4;
        return @intCast(std.math.clamp(n, 1, 8));
    }

    fn parallelReadCallEligible(self: *Agent, call: providers.ToolCall) bool {
        if (!features.enabledConfig(self.cfg, .parallel_read) or !features.enabledConfig(self.cfg, .extended_tools)) return false;
        const name = call.nameStr();
        if (!tools_mod.isParallelRead(name) or call.invalid != null) return false;
        if (!self.toolNameAllowed(name)) return false;
        // Only explicitly allowed private reads enter a parallel batch. `ask`/`deny` calls
        // stay in the serial path, preserving approvals as serialized barriers.
        const eff = permissions.loadEffective(self.io, self.a, self.cfg.v, self.permission_agent_name, self.permission_extra);
        var d = eff.policy.evaluate(self.a, name);
        d = permissions.Decision.restrict(d, self.activeSkillDecision(name));
        return d == .allow;
    }

    const ParallelBatchResult = union(enum) { none, stop: Stop, next: usize };

    fn runParallelBatch(self: *Agent, calls: []const providers.ToolCall, start_idx: usize, turn_limit: usize) ParallelBatchResult {
        var plans: std.ArrayList(ParallelPlan) = .empty;
        defer plans.deinit(self.a);
        var idx = start_idx;
        while (idx < calls.len and idx < turn_limit) : (idx += 1) {
            const call = calls[idx];
            if (!self.parallelReadCallEligible(call)) break;
            const name = call.nameStr();
            const raw_args = if (call.arguments.len == 0) "{}" else call.arguments;
            const parsed = JS.parseMaybe(self.a, raw_args) orelse break;
            if (parsed != .object) break;
            if (tools_mod.validateArgs(self.a, name, parsed) catch return .none) |_| break;
            // Preparation/journaling stays in model call order before any worker starts.
            self.metaAddInt("tool_calls", 1) catch {};
            var tcf = JS.obj();
            JS.put(self.a, &tcf, "tool", call.name) catch {};
            JS.putStr(self.a, &tcf, "args", JS.unicode(self.a, parsed) catch "") catch {};
            self.journal("tool_call", tcf);
            var sf = JS.obj();
            JS.putStr(self.a, &sf, "name", name) catch {};
            JS.put(self.a, &sf, "args", parsed) catch {};
            JS.putNull(self.a, &sf, "output") catch {};
            self.observe("tool_start", sf);
            plans.append(self.a, .{ .call = call, .name = name, .args = parsed, .idx = idx }) catch break;
        }
        if (plans.items.len == 0) return .none;
        const workdir = self.cfg.textOr(self.a, "workdir", "/tmp") catch "/tmp";
        const settings_j: ?J = if (self.mcpEnabled()) settings_mod.loadSettings(self.io, self.a) else null;
        const tasks = self.a.alloc(ParallelTask, plans.items.len) catch return .{ .stop = .cancelled };
        defer self.a.free(tasks);
        for (plans.items, 0..) |plan, i| {
            tasks[i] = .{
                .name = plan.name,
                .args = plan.args,
                .root = workdir,
                .read_only = self.cfg.flag("workspace_read_only", false),
                .out_dir = self.out_dir,
                .settings_j = settings_j,
                .gate_ctx = self.tool_gate_ctx,
                .gate_acquire = self.tool_gate_acquire,
                .gate_release = self.tool_gate_release,
            };
        }
        const outcomes = self.a.alloc(ParallelOutcome, tasks.len) catch return .{ .stop = .cancelled };
        defer self.a.free(outcomes);
        for (outcomes) |*o| o.* = .{};
        const pctx = ParallelCtx{ .io = self.io };
        if (!scheduler.concurrentMap(self.io, self.a, ParallelTask, ParallelOutcome, tasks, outcomes, self.parallelReadLimit(), &pctx, ParallelCtx.run)) {
            for (outcomes) |*o| o.* = .{ .permit_refused = true };
        }
        var committed: usize = 0;
        defer for (outcomes[committed..]) |o| {
            if (o.arena) |ar| {
                ar.deinit();
                std.heap.c_allocator.destroy(ar);
            }
        };
        for (plans.items, outcomes) |plan, outcome| {
            committed += 1;
            if (outcome.canceled or core.requested()) {
                if (outcome.arena) |ar| {
                    ar.deinit();
                    std.heap.c_allocator.destroy(ar);
                }
                return .{ .stop = .cancelled };
            }
            const raw_text: []const u8 = if (outcome.permit_refused)
                "tool call was not run: global tool concurrency limit or cancellation"
            else if (outcome.text.len > 0)
                outcome.text
            else
                "tool returned no output";
            // Results live in the per-call worker arena; copy into the agent's allocator before
            // releasing it so transcript/observation JSON remains valid.
            const text: []const u8 = self.a.dupe(u8, raw_text) catch "tool result could not be copied";
            if (outcome.arena) |ar| {
                ar.deinit();
                std.heap.c_allocator.destroy(ar);
            }
            if (providers.toolResult(self.a, self.provider, plan.call.call_id, text)) |item| {
                self.items.array.append(item) catch {};
            } else |_| {}
            var te = JS.obj();
            JS.putStr(self.a, &te, "name", plan.name) catch {};
            JS.put(self.a, &te, "args", plan.args) catch {};
            JS.putStr(self.a, &te, "result", text) catch {};
            self.observe("tool_end", te);
        }
        return .{ .next = idx };
    }

    pub fn runTurn(self: *Agent, interactive: bool) TurnResult {
        self.skill_policies.clearRetainingCapacity();
        self.skill_names.clearRetainingCapacity();
        var empty_replies: u32 = 0;
        var reminder: ?progress.Reminder = if (JS.get(self.cfg.v, "progress_updates")) |v| (if (v == .bool and v.bool) progress.Reminder.init() else null) else null;
        var overflow_compacted = false;
        while (true) {
            const max_turns: i64 = if (self.cfg.number("max_turns")) |n| @intFromFloat(n) else 1_000_000_000;
            if (self.turn() >= max_turns) {
                const shown = switch (self.cfg.get("max_turns")) {
                    .string => |s| s,
                    else => |v| JS.default(self.a, v) catch "1000",
                };
                return .{ .ok = .{ .status = "stopped_max_turns", .summary = std.fmt.allocPrint(self.a, "max_turns={s} reached", .{shown}) catch "max turns reached" } };
            }
            if (self.maxCostReached()) |o| return .{ .ok = o };
            if (core.requested()) return .{ .stop = .cancelled };
            self.loadTranscriptIfEdited("before the call");
            self.flushNotes();
            for (self.takePending(null)) |q| {
                const count = if (q.images == .array) q.images.array.items.len else 0;
                var parts = JS.arr(self.a);
                var tp = JS.obj();
                JS.putStr(self.a, &tp, "type", "input_text") catch {};
                JS.putStr(self.a, &tp, "text", q.text) catch {};
                parts.array.append(tp) catch {};
                if (q.images == .array) for (q.images.array.items) |im| parts.array.append(im) catch {};
                self.items.array.append(providers.user(self.a, self.provider, parts.array.items) catch continue) catch {};
                var jf = JS.obj();
                JS.putStr(self.a, &jf, "text", q.text) catch {};
                JS.putBool(self.a, &jf, "queued", true) catch {};
                JS.putInt(self.a, &jf, "images", @intCast(count)) catch {};
                self.journal("user", jf);
                var df = JS.obj();
                JS.putStr(self.a, &df, "text", q.text) catch {};
                JS.put(self.a, &df, "images", q.images) catch {};
                self.observe("delivered", df);
            }
            const t = self.turn() + 1;
            self.setTurn(t) catch {};
            if (!overflow_compacted) {
                switch (self.compactContext(false)) {
                    .ok => {},
                    .stop => |st| return .{ .stop = st },
                }
            }
            if (self.maxCostReached()) |o| return .{ .ok = o };
            if (reminder) |*rem| {
                if (rem.note()) |note_text| {
                    self.appendNote(note_text);
                    var jf = JS.obj();
                    JS.putInt(self.a, &jf, "count", @intCast(rem.sent)) catch {};
                    self.journal("progress_reminder", jf);
                    self.saveTranscript(true);
                }
            }
            var mc = JS.obj();
            JS.putInt(self.a, &mc, "turn", t) catch {};
            self.observe("model_call", mc);
            var checkpoint: ?J = null;
            if (compaction.settings(&self.cfg).enabled) {
                checkpoint = compaction.usageCheckpoint(self.a, self.items.array.items, self.requestFingerprint()) catch null;
            }
            const resp = switch (self.callModel()) {
                .ok => |r| r,
                .stop => |st| switch (st) {
                    .cancelled => return .{ .stop = .cancelled },
                    .need_login => |m| return .{ .ok = .{ .status = "error", .summary = m } },
                    .model => |err| {
                        switch (self.recover(err, &overflow_compacted)) {
                            .outcome => |maybe| if (maybe) |o| return .{ .ok = o },
                            .stop => |s2| return .{ .stop = s2 },
                        }
                        continue;
                    },
                },
            };
            self.edited_pending = false;
            self.account(resp);
            overflow_compacted = false;
            if (checkpoint) |cp_in| {
                var cp = cp_in;
                JS.put(self.a, &cp, "tokens", JS.get(self.meta, "last_context_tokens") orelse .{ .integer = 0 }) catch {};
                JS.put(self.a, &self.meta, "compaction_usage", cp) catch {};
            }
            if (self.handleRefusal(resp)) |refused| {
                self.saveTranscript(true);
                self.saveMeta();
                return .{ .ok = .{ .status = "stopped_refusal", .summary = refused } };
            }
            const keep = self.cfg.flag("keep_reasoning_items", true);
            const digest = providers.digest(self.a, self.provider, resp, keep) catch return .{ .ok = .{ .status = "error", .summary = "could not read the model response" } };
            const incomplete = std.mem.eql(u8, JS.string(resp, "status") orelse "", "incomplete");
            if (digest.calls.len == 0 and std.mem.trim(u8, digest.text, " \t\r\n").len == 0 and !incomplete) {
                empty_replies += 1;
                for (digest.items) |it| {
                    if (std.mem.eql(u8, JS.string(it, "role") orelse "", "user")) self.items.array.append(it) catch {};
                }
                self.saveTranscript(true);
                self.saveMeta();
                if (empty_replies >= 3) {
                    return .{ .ok = .{ .status = "error", .summary = "the model returned no assistant text or tool calls in 3 consecutive responses; no final answer was received" } };
                }
                self.log(std.fmt.allocPrint(self.a, "model returned no assistant text or tool calls; retrying in {s}s ({d}/2)", .{ JS.fmtG(self.a, RETRY_DELAY_S) catch "0.2", empty_replies }) catch "");
                var rf = JS.obj();
                JS.putStr(self.a, &rf, "reason", "the model sent an empty reply") catch {};
                JS.putNull(self.a, &rf, "status") catch {};
                JS.putFloat(self.a, &rf, "wait_s", RETRY_DELAY_S) catch {};
                JS.putInt(self.a, &rf, "attempt", @intCast(empty_replies)) catch {};
                JS.putInt(self.a, &rf, "max_retries", 2) catch {};
                JS.putStr(self.a, &rf, "layer", "empty") catch {};
                self.observe("retry", rf);
                if (!core.sleep(self.io, RETRY_DELAY_S)) return .{ .stop = .cancelled };
                continue;
            }
            empty_replies = 0;
            if (reminder) |*rem| rem.observe(digest.text);
            for (digest.items) |it| self.items.array.append(it) catch {};
            if (incomplete) {
                self.notes.append(self.a, std.fmt.allocPrint(self.a, "[harness] the model response was cut off: {s}", .{JS.default(self.a, JS.get(resp, "incomplete_details") orelse .null) catch "null"}) catch "") catch {};
            }
            if (digest.text.len != 0) {
                var af = JS.obj();
                JS.putStr(self.a, &af, "text", digest.text) catch {};
                self.journal("assistant", af);
            }
            if (JS.get(resp, "input_transformations")) |itf| if (JS.truthy(itf)) {
                var tf = JS.obj();
                JS.put(self.a, &tf, "entries", itf) catch {};
                self.journal("input_transformations", tf);
            };
            const calls = digest.calls.len;
            const turn_tool_limit = self.maxToolsPerTurn();
            var call_idx: usize = 0;
            while (call_idx < digest.calls.len) {
                const call = digest.calls[call_idx];
                if (core.requested()) return .{ .stop = .cancelled };
                if (self.parallelReadCallEligible(call)) {
                    switch (self.runParallelBatch(digest.calls, call_idx, turn_tool_limit)) {
                        .none => {},
                        .stop => |st| return .{ .stop = st },
                        .next => |next_idx| {
                            if (next_idx > call_idx) {
                                call_idx = next_idx;
                                continue;
                            }
                        },
                    }
                }
                const idx = call_idx;
                const k = idx + 1;
                const name = call.nameStr();
                const raw_args = if (call.arguments.len == 0) "{}" else call.arguments;
                var args: J = .null;
                var result_opt: ?[]const u8 = null;
                if (JS.parseMaybe(self.a, raw_args)) |parsed_args| {
                    args = parsed_args;
                    if (call.invalid) |inv| {
                        result_opt = inv;
                    } else {
                        result_opt = transcript.invalidArguments(self.a, name, args) catch null;
                    }
                } else {
                    args = JS.obj();
                    result_opt = std.fmt.allocPrint(self.a, "{s}: arguments are not valid JSON (Expecting value: line 1 column 1 (char 0))", .{name}) catch "";
                }
                self.metaAddInt("tool_calls", 1) catch {};
                var tcf = JS.obj();
                JS.put(self.a, &tcf, "tool", call.name) catch {};
                JS.putStr(self.a, &tcf, "args", JS.unicode(self.a, args) catch "") catch {};
                self.journal("tool_call", tcf);
                const output_path: ?[]const u8 = if (std.mem.eql(u8, name, "bash") and result_opt == null) self.outPath(k) else null;
                var sf = JS.obj();
                JS.putStr(self.a, &sf, "name", name) catch {};
                JS.put(self.a, &sf, "args", args) catch {};
                JS.put(self.a, &sf, "output", if (output_path) |p| JS.str(p) else .null) catch {};
                self.observe("tool_start", sf);
                if (result_opt == null and idx >= turn_tool_limit) {
                    result_opt = std.fmt.allocPrint(self.a, "tool call skipped: per-turn tool limit ({d}) reached", .{turn_tool_limit}) catch "tool call skipped: per-turn tool limit reached";
                }
                if (result_opt == null and !self.toolNameAllowed(name)) {
                    result_opt = std.fmt.allocPrint(self.a, "{s}: this tool is not permitted by the agent policy", .{name}) catch "tool not permitted";
                }
                if (result_opt == null) {
                    switch (self.permissionGate(name, args)) {
                        .allowed => {},
                        .rejected => |msg| result_opt = msg,
                        .cancelled => return .{ .stop = .cancelled },
                    }
                }
                if (result_opt == null and self.skillToolsEnabled() and std.mem.eql(u8, name, "invoke_skill")) {
                    result_opt = self.invokeSkillTool(args);
                } else if (result_opt == null and std.mem.eql(u8, name, "spawn_agent") and self.delegate_fn != null and self.cfg.flag("allow_spawn_agent", false)) {
                    const def_name = JS.string(args, "definition") orelse "default";
                    const task_s = JS.string(args, "task") orelse "";
                    if (std.mem.trim(u8, task_s, " \t\r\n").len == 0) {
                        result_opt = "spawn_agent: missing task";
                    } else if (self.delegate_fn.?(self.delegate_ctx.?, def_name, task_s)) |summary| {
                        result_opt = std.fmt.allocPrint(self.a, "child agent finished: {s}", .{summary}) catch summary;
                    } else {
                        result_opt = "spawn_agent: delegation was refused or the child failed";
                    }
                } else if (result_opt == null and features.enabledConfig(self.cfg, .network_tools) and network_mod.isTool(name)) {
                    if (network_mod.validateArgs(self.a, name, args) catch null) |vmsg| {
                        result_opt = vmsg;
                    } else {
                        const settings_j = settings_mod.loadSettings(self.io, self.a);
                        const nres = network_mod.executeTool(self.io, self.a, name, args, self.cfg.v, settings_j);
                        result_opt = nres.text;
                    }
                } else if (result_opt == null) {
                    if ((tools_mod.isBuiltin(name) and features.enabledConfig(self.cfg, .extended_tools)) or (tools_mod.isMcpName(name) and self.mcpEnabled())) {
                        const workdir = self.cfg.textOr(self.a, "workdir", "/tmp") catch "/tmp";
                        const settings_j: ?J = if (self.mcpEnabled()) settings_mod.loadSettings(self.io, self.a) else null;
                        const tctx = tools_mod.Context{
                            .io = self.io,
                            .a = self.a,
                            .root = workdir,
                            .read_only = self.cfg.flag("workspace_read_only", false),
                            .settings_j = settings_j,
                            .out_dir = self.out_dir,
                        };
                        if (tools_mod.validateArgs(self.a, name, args) catch null) |vmsg| {
                            result_opt = vmsg;
                        } else if (tools_mod.isMcpName(name) and !self.mcpEnabled()) {
                            result_opt = std.fmt.allocPrint(self.a, "{s}: MCP tools are disabled", .{name}) catch "MCP tools are disabled";
                        } else {
                            const tres = tools_mod.execute(tctx, name, args);
                            result_opt = tres.text;
                        }
                    } else if (std.mem.eql(u8, name, "bash")) {
                        switch (self.toolBash(args, k)) {
                            .ok => |text| result_opt = text,
                            .cancelled => return .{ .stop = .cancelled },
                            .io_error => |em| {
                                const text = std.fmt.allocPrint(self.a, "{s}: the tool call failed (OSError: {s})", .{ name, em }) catch "";
                                var ef = JS.obj();
                                JS.putStr(self.a, &ef, "tool", name) catch {};
                                JS.putStr(self.a, &ef, "error", providers.utf8Take(text, 3000)) catch {};
                                self.journal("tool_error", ef);
                                result_opt = text;
                            },
                        }
                    } else {
                        result_opt = std.fmt.allocPrint(self.a, "unknown tool {s}", .{name}) catch "unknown tool";
                    }
                }
                const result_raw = result_opt orelse "";
                // Typed tools, MCP servers, and child agents can return raw bytes too; keep every
                // tool result valid UTF-8 before it reaches the transcript or a JSON writer.
                const result = core.lossyUtf8OrSelf(self.a, result_raw);
                if (providers.toolResult(self.a, self.provider, call.call_id, result)) |item| {
                    self.items.array.append(item) catch {};
                } else |_| {}
                var te = JS.obj();
                JS.putStr(self.a, &te, "name", name) catch {};
                JS.put(self.a, &te, "args", args) catch {};
                JS.putStr(self.a, &te, "result", result) catch {};
                self.observe("tool_end", te);
                call_idx += 1;
            }
            self.loadTranscriptIfEdited("mid-turn");
            self.flushNotes();
            if (self.cfg.flag("status_line", true)) self.appendNote(self.statusLine());
            self.saveTranscript(true);
            self.saveMeta();
            const sl = self.statusLine();
            const sl_body = if (sl.len > 10) sl[10..] else sl;
            self.log(std.fmt.allocPrint(self.a, "{s} | {d} tool calls | {d} items", .{ sl_body, calls, self.items.array.items.len }) catch "");
            if (calls == 0 and !incomplete) {
                return .{ .ok = .{ .status = if (interactive) "replied" else "done", .summary = digest.text } };
            }
        }
    }

    fn userMessageText(self: *const Agent, content: J) ![]const u8 {
        switch (content) {
            .string => |s| return self.a.dupe(u8, s),
            .array => |parts| {
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(self.a);
                var has_person_part = false;
                for (parts.items) |p| {
                    if (p != .object) continue;
                    const t = JS.string(p, "type") orelse continue;
                    if (std.mem.eql(u8, t, "tool_result") or std.mem.eql(u8, t, "tool") or std.mem.eql(u8, t, "input_text") == false and std.mem.eql(u8, t, "text") == false and std.mem.eql(u8, t, "output_text") == false and std.mem.eql(u8, t, "input_image") == false and std.mem.eql(u8, t, "image") == false) continue;
                    has_person_part = true;
                    if (std.mem.eql(u8, t, "input_text") or std.mem.eql(u8, t, "text") or std.mem.eql(u8, t, "output_text")) {
                        if (JS.string(p, "text")) |txt| try out.appendSlice(self.a, txt);
                    }
                }
                if (!has_person_part) return error.NotUserMessage;
                return try out.toOwnedSlice(self.a);
            },
            else => return error.NotUserMessage,
        }
    }

    /// Rewinds the conversation to just before the most recent person message, dropping the whole
    /// turn (assistant/tool items) after it. Returns that message's text so the TUI can put it back
    /// in the editor. Files are handled separately by snapshots.
    pub fn rewindLastUser(self: *Agent) ?[]const u8 {
        _ = self.sync();
        self.loadTranscriptIfEdited("before rewind");
        if (self.items != .array) return null;
        var idx: usize = self.items.array.items.len;
        var found: ?usize = null;
        var found_text: ?[]const u8 = null;
        while (idx > 0) {
            idx -= 1;
            const it = self.items.array.items[idx];
            if (!std.mem.eql(u8, JS.string(it, "role") orelse "", "user")) continue;
            var extracted: ?[]const u8 = null;
            if (it == .object) {
                if (JS.get(it, "content")) |content| {
                    extracted = self.userMessageText(content) catch null;
                }
            }
            if (extracted == null) continue;
            found = idx;
            found_text = extracted;
            break;
        }
        const cut_index = found orelse return null;
        const before_len = self.items.array.items.len;
        var kept = JS.arr(self.a);
        for (self.items.array.items[0..cut_index]) |it| kept.array.append(it) catch return null;
        self.items = kept;
        self.context_est = null;
        JS.putInt(self.a, &self.meta, "last_context_tokens", 0) catch {};
        self.edited_pending = false;
        self.notes.clearRetainingCapacity();
        self.summary_buf.clearRetainingCapacity();
        self.saveTranscript(true);
        self.saveMeta();
        var jf = JS.obj();
        JS.putInt(self.a, &jf, "items_before", @intCast(before_len)) catch {};
        JS.putInt(self.a, &jf, "items_after", @intCast(cut_index)) catch {};
        JS.putInt(self.a, &jf, "users_remaining", @intCast(self.items.array.items.len)) catch {};
        self.journal("rewind", jf);
        return found_text;
    }

    pub fn crashed(self: *Agent, reason: []const u8) void {
        self.log(std.fmt.allocPrint(self.a, "crash:\n{s}", .{reason}) catch "crash");
        JS.putStr(self.a, &self.meta, "status", "error") catch {};
        self.metaAddInt("crashes", 1) catch {};
        JS.putStr(self.a, &self.meta, "finish_summary", "harness process crashed; see .state/last_error.txt") catch {};
        self.saveTranscript(false);
        self.saveMeta();
        fsutil.writeFile(self.io, self.a, std.fs.path.join(self.a, &.{ self.state_dir, "last_error.txt" }) catch return, reason, null) catch {};
    }
};

fn replaceAll(a: Allocator, text: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    if (needle.len == 0) return a.dupe(u8, text);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], needle)) {
            try out.appendSlice(a, replacement);
            i += needle.len;
        } else {
            try out.append(a, text[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

fn tryCloneObj(a: Allocator, v: J) ?J {
    if (v != .object) return null;
    return JS.clone(a, v) catch null;
}

pub fn commas(a: Allocator, n: i64) ![]u8 {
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

test "parallel_read batches pure reads with bounded concurrency, ordered commit and serial barriers" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = "/tmp/zhand-agent-parallel-root";
    const home = "/tmp/zhand-agent-parallel-home";
    fsutil.removeTree(io, root);
    fsutil.removeTree(io, home);
    fsutil.makePath(io, root);
    fsutil.makePath(io, home);
    defer fsutil.removeTree(io, root);
    defer fsutil.removeTree(io, home);
    env.test_home_override = home;
    defer env.test_home_override = null;
    fsutil.writeFile(io, a, std.fs.path.join(a, &.{ root, "a.txt" }) catch "", "alpha needle\n", null) catch {};
    fsutil.writeFile(io, a, std.fs.path.join(a, &.{ root, "b.txt" }) catch "", "bravo needle\n", null) catch {};
    fsutil.writeFile(io, a, std.fs.path.join(a, &.{ root, "c.txt" }) catch "", "charlie\n", null) catch {};

    var ag = try Agent.init(io, a, root);
    ag.cfg.set("workdir", JS.str(root)) catch {};
    ag.cfg.set("extended_tools", JS.boolean(true)) catch {};
    ag.cfg.set("parallel_read_limit", JS.int(2)) catch {};

    const Gate = struct {
        io: Io,
        mutex: Io.Mutex = .init,
        active: usize = 0,
        max_active: usize = 0,
        total: usize = 0,
        fn acquire(ctx: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.mutex.lockUncancelable(self.io);
            self.active += 1;
            self.total += 1;
            if (self.active > self.max_active) self.max_active = self.active;
            self.mutex.unlock(self.io);
            self.io.sleep(.fromMilliseconds(15), .awake) catch {};
            return true;
        }
        fn release(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.mutex.lockUncancelable(self.io);
            if (self.active > 0) self.active -= 1;
            self.mutex.unlock(self.io);
        }
    };
    var gate = Gate{ .io = io };
    ag.tool_gate_ctx = @ptrCast(&gate);
    ag.tool_gate_acquire = Gate.acquire;
    ag.tool_gate_release = Gate.release;

    const read = struct {
        fn call(alloc: Allocator, id: []const u8, path: []const u8) providers.ToolCall {
            const args = std.fmt.allocPrint(alloc, "{{\"path\":\"{s}\"}}", .{path}) catch "{}";
            return .{ .call_id = JS.str(id), .name = JS.str("read"), .arguments = args };
        }
    }.call;
    const calls = [_]providers.ToolCall{
        read(a, "c1", "a.txt"),
        read(a, "c2", "b.txt"),
        .{ .call_id = JS.str("c3"), .name = JS.str("ls"), .arguments = "{}" },
        .{ .call_id = JS.str("c4"), .name = JS.str("grep"), .arguments = "{\"pattern\":\"needle\"}" },
        .{ .call_id = JS.str("w1"), .name = JS.str("write"), .arguments = "{\"path\":\"d.txt\",\"content\":\"written\"}" },
        read(a, "c5", "c.txt"),
        .{ .call_id = JS.str("bad"), .name = JS.str("read"), .arguments = "{\"path\":5}" },
    };

    // Feature is opt-in: default config must not parallelize.
    try std.testing.expect(!ag.parallelReadCallEligible(calls[0]));
    ag.cfg.set("parallel_read", JS.boolean(true)) catch {};
    try std.testing.expect(ag.parallelReadCallEligible(calls[0]));
    try std.testing.expect(!ag.parallelReadCallEligible(calls[4])); // write stays serial
    try std.testing.expect(!tools_mod.isParallelRead("bash"));
    try std.testing.expect(!tools_mod.isParallelRead("git_commit"));
    try std.testing.expect(tools_mod.isParallelRead("git_diff"));

    // Four consecutive pure reads run concurrently (bounded by parallel_read_limit=2) and commit
    // in call order; the write at index 4 is a serialized barrier and is not started.
    const first = ag.runParallelBatch(&calls, 0, 64);
    try std.testing.expect(first == .next and first.next == 4);
    try std.testing.expectEqual(@as(usize, 4), gate.total);
    try std.testing.expectEqual(@as(usize, 2), gate.max_active);
    try std.testing.expectEqual(@as(usize, 4), ag.items.array.items.len);
    const expect_ids = [_][]const u8{ "c1", "c2", "c3", "c4" };
    for (expect_ids, 0..) |cid, i| {
        try std.testing.expectEqualStrings(cid, JS.string(ag.items.array.items[i], "call_id").?);
    }
    try std.testing.expect(std.mem.indexOf(u8, JS.string(ag.items.array.items[0], "output").?, "alpha needle") != null);
    try std.testing.expect(std.mem.indexOf(u8, JS.string(ag.items.array.items[1], "output").?, "bravo needle") != null);
    try std.testing.expect(!fsutil.exists(io, std.fs.path.join(a, &.{ root, "d.txt" }) catch ""));

    // Starting on the write barrier performs no parallel batch; the read after it can batch alone.
    const barrier = ag.runParallelBatch(&calls, 4, 64);
    try std.testing.expect(barrier == .none);
    try std.testing.expectEqual(@as(usize, 4), gate.total);
    const after_barrier = ag.runParallelBatch(&calls, 5, 64);
    try std.testing.expect(after_barrier == .next and after_barrier.next == 6);
    try std.testing.expectEqual(@as(usize, 5), ag.items.array.items.len);
    const invalid = ag.runParallelBatch(&calls, 6, 64);
    try std.testing.expect(invalid == .none);
    try std.testing.expectEqual(@as(usize, 5), gate.total);

    // Per-turn tool limit caps batch admission.
    ag.cfg.set("max_tools_per_turn", JS.int(2)) catch {};
    try std.testing.expectEqual(@as(usize, 2), ag.maxToolsPerTurn());
    // Remove the four already committed items so commit count is easy to inspect.
    ag.items.array.clearRetainingCapacity();
    const limited = ag.runParallelBatch(&calls, 0, ag.maxToolsPerTurn());
    try std.testing.expect(limited == .next and limited.next == 2);
    try std.testing.expectEqual(@as(usize, 2), ag.items.array.items.len);
    try std.testing.expectEqualStrings("c1", JS.string(ag.items.array.items[0], "call_id").?);
    try std.testing.expectEqualStrings("c2", JS.string(ag.items.array.items[1], "call_id").?);

    // Ask/deny permissions are not parallelized: approvals remain serialized barriers.
    var perm = JS.obj();
    var tools = JS.obj();
    JS.putStr(a, &tools, "read", "ask") catch {};
    JS.put(a, &perm, "tools", tools) catch {};
    ag.cfg.set("permissions", perm) catch {};
    try std.testing.expect(!ag.parallelReadCallEligible(calls[0]));
    const asked = ag.runParallelBatch(&calls, 0, 64);
    try std.testing.expect(asked == .none);
}

test "agent rewindLastUser drops the last person turn, skips tool_result user items and rewinds again" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = "/tmp/zhand-agent-rewind-home";
    const root = "/tmp/zhand-agent-rewind-session";
    const old_home = env.test_home_override;
    env.test_home_override = home;
    defer env.test_home_override = old_home;
    defer fsutil.removeTree(io, home);
    defer fsutil.removeTree(io, root);
    fsutil.makePath(io, home);
    fsutil.makePath(io, root);
    var ag = try Agent.init(io, a, root);
    _ = ag.start();
    ag.items.array.append(providers.userText(ag.a, ag.provider, "first message") catch return error.TestUnexpectedResult) catch return error.TestUnexpectedResult;
    ag.items.array.append(JS.obj()) catch return error.TestUnexpectedResult;
    ag.items.array.append(providers.userText(ag.a, ag.provider, "second message") catch return error.TestUnexpectedResult) catch return error.TestUnexpectedResult;
    var tool_result_msg = JS.obj();
    try JS.putStr(a, &tool_result_msg, "role", "user");
    var tr_part = JS.obj();
    try JS.putStr(a, &tr_part, "type", "tool_result");
    var tr_content = JS.arr(a);
    try tr_content.array.append(tr_part);
    try JS.put(a, &tool_result_msg, "content", tr_content);
    ag.items.array.append(tool_result_msg) catch return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 4), ag.items.array.items.len);

    try std.testing.expectEqualStrings("second message", ag.rewindLastUser().?);
    try std.testing.expectEqual(@as(usize, 2), ag.items.array.items.len);
    const saved = fsutil.readJson(io, a, try std.fs.path.join(a, &.{ root, "transcript.json" })) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), JS.get(saved, "items").?.array.items.len);
    const journal = fsutil.readFileNoLimit(io, a, try std.fs.path.join(a, &.{ root, "log", "journal.jsonl" })) orelse "";
    try std.testing.expect(std.mem.indexOf(u8, journal, "rewind") != null);

    try std.testing.expectEqualStrings("first message", ag.rewindLastUser().?);
    try std.testing.expectEqual(@as(usize, 0), ag.items.array.items.len);
    try std.testing.expect(ag.rewindLastUser() == null);
}
