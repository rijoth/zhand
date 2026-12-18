//! Phase 8 bounded multi-agent runtime (proposed, opt-in). Logical agents are state machines over
//! the existing single-agent engine, not threads. Each has an isolated conversation, workspace
//! binding, hierarchical budget reservation, mailbox, cancellation branch, and namespaced events.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const core = @import("core.zig");
const fsutil = @import("fsutil.zig");
const env = @import("env.zig");
const gitutil = @import("gitutil.zig");
const tools_mod = @import("tools.zig");
const sandbox = @import("sandbox.zig");
const session = @import("session.zig");
const agent_mod = @import("agent.zig");
const compaction = @import("compaction.zig");
const scheduler = @import("scheduler.zig");
const providers = @import("providers.zig");
const permissions = @import("permissions.zig");

pub const Permission = enum {
    read_only,
    workspace_write,
    full_access,

    pub fn parse(s: []const u8) ?Permission {
        if (std.mem.eql(u8, s, "read_only")) return .read_only;
        if (std.mem.eql(u8, s, "workspace_write")) return .workspace_write;
        if (std.mem.eql(u8, s, "full_access")) return .full_access;
        return null;
    }

    pub fn name(self: Permission) []const u8 {
        return switch (self) {
            .read_only => "read_only",
            .workspace_write => "workspace_write",
            .full_access => "full_access",
        };
    }

    pub fn rank(self: Permission) u8 {
        return switch (self) {
            .read_only => 0,
            .workspace_write => 1,
            .full_access => 2,
        };
    }
};

pub const WorkspaceMode = enum {
    shared_read_only,
    isolated_copy,
    worktree,

    pub fn parse(s: []const u8) ?WorkspaceMode {
        if (std.mem.eql(u8, s, "shared_read_only")) return .shared_read_only;
        if (std.mem.eql(u8, s, "isolated_copy")) return .isolated_copy;
        if (std.mem.eql(u8, s, "worktree")) return .worktree;
        return null;
    }

    pub fn name(self: WorkspaceMode) []const u8 {
        return switch (self) {
            .shared_read_only => "shared_read_only",
            .isolated_copy => "isolated_copy",
            .worktree => "worktree",
        };
    }
};

pub const Budget = struct {
    tokens: i64 = 0,
    cost_usd: f64 = 0.0,
    turns: i64 = 0,
    tools: i64 = 0,
};

pub const ALL_TOOLS = [_][]const u8{ "bash", "read", "write", "edit", "ls", "glob", "grep", "git_status", "git_diff", "git_commit", "spawn_agent" };
const READ_TOOLS = [_][]const u8{ "read", "ls", "glob", "grep", "git_status", "git_diff" };

pub const Definition = struct {
    name: []const u8 = "default",
    instructions: []const u8 = "",
    model: []const u8 = "",
    tools: []const []const u8 = &ALL_TOOLS,
    permission: Permission = .workspace_write,
    workspace_mode: WorkspaceMode = .isolated_copy,
    budget: Budget = .{ .tokens = 60_000, .cost_usd = 1.0, .turns = 4, .tools = 40 },
    max_depth: usize = 2,
    max_children: usize = 4,
    allow_spawn: bool = false,
    permissions: J = .null,
};

pub const DefinitionRegistry = struct {
    defs: []Definition,

    pub fn builtin(a: Allocator) !DefinitionRegistry {
        var list: std.ArrayList(Definition) = .empty;
        try list.append(a, .{ .name = "default", .workspace_mode = .isolated_copy, .allow_spawn = false });
        try list.append(a, .{ .name = "reader", .tools = &READ_TOOLS, .permission = .read_only, .workspace_mode = .shared_read_only, .budget = .{ .tokens = 30_000, .cost_usd = 0.3, .turns = 2, .tools = 20 }, .max_depth = 0, .max_children = 0 });
        try list.append(a, .{ .name = "coder", .allow_spawn = true, .max_depth = 2, .budget = .{ .tokens = 100_000, .cost_usd = 2.0, .turns = 6, .tools = 80 } });
        try list.append(a, .{ .name = "planner", .tools = &READ_TOOLS, .permission = .read_only, .workspace_mode = .shared_read_only, .budget = .{ .tokens = 300_000, .cost_usd = 10.0, .turns = 20, .tools = 200 }, .max_depth = 3, .max_children = 4, .allow_spawn = true });
        return .{ .defs = try list.toOwnedSlice(a) };
    }

    pub fn find(self: DefinitionRegistry, name: []const u8) ?Definition {
        for (self.defs) |d| if (std.mem.eql(u8, d.name, name)) return d;
        return null;
    }

    /// Load trusted definitions from settings (`agent_definitions` object). Definitions are
    /// configuration-owned; model output can never add or expand one.
    pub fn load(a: Allocator, settings_j: ?J) !DefinitionRegistry {
        var reg = try builtin(a);
        const st = settings_j orelse return reg;
        const defs_j = JS.get(st, "agent_definitions") orelse return reg;
        if (defs_j != .object) return reg;
        var list: std.ArrayList(Definition) = .empty;
        for (reg.defs) |d| try list.append(a, d);
        var it = defs_j.object.iterator();
        while (it.next()) |e| {
            const name = e.key_ptr.*;
            if (e.value_ptr.* != .object) continue;
            const base = reg.find(name) orelse (reg.find("default") orelse continue);
            const def = try parseDefinition(a, name, base, e.value_ptr.*);
            var replaced = false;
            for (list.items, 0..) |*d, i| if (std.mem.eql(u8, d.name, name)) {
                list.items[i] = def;
                replaced = true;
                break;
            };
            if (!replaced) try list.append(a, def);
        }
        reg.defs = try list.toOwnedSlice(a);
        return reg;
    }
};

pub fn parseDefinition(a: Allocator, name: []const u8, base: Definition, v: J) !Definition {
    var d = base;
    d.name = try a.dupe(u8, name);
    if (JS.string(v, "instructions")) |s| {
        if (s.len > 100_000) return error.InstructionTooLong;
        d.instructions = try a.dupe(u8, s);
    }
    if (JS.string(v, "model")) |s| {
        if (s.len > 200) return error.ModelTooLong;
        d.model = try a.dupe(u8, s);
    }
    if (JS.get(v, "tools")) |tv| {
        if (tv == .array) {
            var list: std.ArrayList([]const u8) = .empty;
            for (tv.array.items) |x| {
                const s = JS.strOf(x) orelse continue;
                if (s.len == 0 or s.len > 200) continue;
                var dup = false;
                for (list.items) |y| if (std.mem.eql(u8, y, s)) {
                    dup = true;
                };
                if (!dup) try list.append(a, try a.dupe(u8, s));
            }
            d.tools = try list.toOwnedSlice(a);
        }
    }
    if (JS.string(v, "permission")) |s| d.permission = Permission.parse(s) orelse return error.UnknownPermission;
    if (JS.string(v, "workspace_mode")) |s| d.workspace_mode = WorkspaceMode.parse(s) orelse return error.UnknownWorkspaceMode;
    if (JS.get(v, "budget")) |bv| d.budget = parseBudget(bv, d.budget);
    if (JS.get(v, "max_depth")) |x| d.max_depth = @intCast(@max(0, JS.intOf(x)));
    if (JS.get(v, "max_children")) |x| d.max_children = @intCast(@max(0, JS.intOf(x)));
    if (JS.get(v, "allow_spawn")) |x| d.allow_spawn = JS.truthy(x);
    if (JS.get(v, "permissions")) |x| d.permissions = x;
    if (!validBudget(d.budget)) return error.InvalidBudget;
    return d;
}

fn validBudget(b: Budget) bool {
    if (b.tokens <= 0 or b.turns <= 0 or b.tools <= 0) return false;
    if (!std.math.isFinite(b.cost_usd) or b.cost_usd < 0) return false;
    return true;
}

fn parseBudget(v: J, base: Budget) Budget {
    var b = base;
    if (v != .object) return b;
    if (JS.get(v, "tokens")) |x| b.tokens = JS.intOf(x);
    if (JS.get(v, "cost_usd")) |x| b.cost_usd = JS.number(x) orelse b.cost_usd;
    if (JS.get(v, "turns")) |x| b.turns = JS.intOf(x);
    if (JS.get(v, "tools")) |x| b.tools = JS.intOf(x);
    return b;
}

fn budgetAdd(a: Budget, b: Budget) Budget {
    return .{ .tokens = a.tokens + b.tokens, .cost_usd = a.cost_usd + b.cost_usd, .turns = a.turns + b.turns, .tools = a.tools + b.tools };
}

fn budgetSub(a: Budget, b: Budget) Budget {
    return .{
        .tokens = @max(0, a.tokens - b.tokens),
        .cost_usd = @max(0.0, a.cost_usd - b.cost_usd),
        .turns = @max(0, a.turns - b.turns),
        .tools = @max(0, a.tools - b.tools),
    };
}

fn budgetFits(want: Budget, avail: Budget) bool {
    if (want.tokens < 0 or want.cost_usd < 0 or want.turns < 0 or want.tools < 0) return false;
    if (want.tokens > avail.tokens or want.turns > avail.turns or want.tools > avail.tools) return false;
    return want.cost_usd <= avail.cost_usd + 1e-9;
}

fn toolInList(list: []const []const u8, name: []const u8) bool {
    for (list) |t| {
        if (std.mem.eql(u8, t, "*") or std.mem.eql(u8, t, name)) return true;
        if (std.mem.startsWith(u8, t, "mcp__") and std.mem.startsWith(u8, name, "mcp__")) return true;
    }
    return false;
}

pub const Status = enum {
    admitted,
    running,
    waiting_child,
    completed,
    failed,
    canceled,
    timed_out,
    budget_exhausted,
    interrupted,

    pub fn terminal(self: Status) bool {
        return switch (self) {
            .admitted, .running, .waiting_child => false,
            else => true,
        };
    }

    pub fn parse(s: []const u8) ?Status {
        inline for (@typeInfo(Status).@"enum".fields) |f| {
            if (std.mem.eql(u8, s, f.name)) return @enumFromInt(f.value);
        }
        return null;
    }
};

pub const Message = struct {
    from: ?[]const u8,
    kind: []const u8,
    payload: J,
    ts: f64,
};

pub const Binding = struct {
    path: []const u8,
    source: []const u8,
    mode: WorkspaceMode,
    read_only: bool = false,
    cleaned: bool = false,
    cleanup_error: ?[]const u8 = null,
    files_copied: usize = 0,
    managed: bool = false,
};

pub const Record = struct {
    id: []const u8,
    parent_id: ?[]const u8,
    root_id: []const u8 = "",
    def: Definition,
    task: []const u8,
    status: Status = .admitted,
    depth: usize = 0,
    created: f64 = 0,
    updated: f64 = 0,
    grant: Budget,
    used: Budget = .{},
    children_reserved: Budget = .{},
    binding: Binding,
    result_summary: ?[]const u8 = null,
    error_text: ?[]const u8 = null,
    artifacts: J = .null,
    children: std.ArrayList([]const u8) = .empty,
    inbox: std.ArrayList(Message) = .empty,
    session_dir: ?[]const u8 = null,
    owner_pid: i64 = 0,
    owner_start_ticks: u64 = 0,
    detached: bool = false,
    settled: bool = false,
    keep_workspace: bool = false,
    cancel_requested: bool = false,
    interactive: bool = false,
    admit_seq: u64 = 0,
    ready_seq: u64 = 0,
    policy: permissions.Policy = .{},
    resume_count: usize = 0,
};

const RootServed = struct {
    id: []const u8,
    last_served: u64 = 0,
};

pub const Event = struct {
    seq: u64,
    agent_id: ?[]const u8,
    parent_id: ?[]const u8,
    kind: []const u8,
    data: J,
    ts: f64,
};

const Lease = struct {
    root: []const u8,
    agent_id: []const u8,
    lock: ?fsutil.FileLock = null,
    active: bool = true,
};

pub const Limits = struct {
    max_agents: usize = 64,
    max_depth: usize = 4,
    max_children: usize = 8,
    /// Maximum concurrent executor runs (logical worker slots; never thread-per-agent).
    max_active: usize = 8,
    /// Maximum concurrent provider-backed runs across the manager (0 = same as max_active).
    provider_limit: usize = 8,
    /// Maximum concurrent tool executions across the manager (0 = unlimited).
    tool_limit: usize = 8,
    /// Worker slots kept available for interactive agents while batch fan-out is running.
    interactive_reserved: usize = 1,
};

pub const ResumePolicy = enum {
    never,
    retry_interrupted,

    pub fn parse(s: []const u8) ?ResumePolicy {
        if (std.mem.eql(u8, s, "never")) return .never;
        if (std.mem.eql(u8, s, "retry_interrupted") or std.mem.eql(u8, s, "retry-interrupted")) return .retry_interrupted;
        return null;
    }

    pub fn name(self: ResumePolicy) []const u8 {
        return switch (self) {
            .never => "never",
            .retry_interrupted => "retry_interrupted",
        };
    }
};

pub const GcPolicy = struct {
    retain_days: f64 = 30.0,
    keep_latest: usize = 32,
    max_bytes: u64 = 256 * 1024 * 1024,
    dry_run: bool = false,
};

const ProcInfo = struct {
    ticks: u64,
    zombie: bool,
};

pub const SpawnOptions = struct {
    budget: ?Budget = null,
    keep_workspace: bool = false,
    detached: bool = false,
    workspace_override: ?[]const u8 = null,
    interactive: bool = false,
};

pub const SpawnResult = union(enum) { ok: []const u8, err: []const u8 };

pub const Usage = struct {
    tokens: i64 = 0,
    cost_usd: f64 = 0.0,
    turns: i64 = 0,
    tools: i64 = 0,
};

pub const ExecOutcome = enum { completed, failed, canceled, wait };

pub const ExecResult = struct {
    outcome: ExecOutcome = .completed,
    summary: []const u8 = "",
    error_text: ?[]const u8 = null,
    usage: Usage = .{},
    artifacts: J = .null,
};

pub const Executor = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, mgr: *Manager, id: []const u8) ExecResult,
};

const MAX_INBOX = 64;
threadlocal var in_executor: bool = false;

fn procInfo(io: Io, a: Allocator, pid: i64) ?ProcInfo {
    if (pid <= 0) return null;
    const path = std.fmt.allocPrint(a, "/proc/{d}/stat", .{pid}) catch return null;
    const f = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var rbuf: [512]u8 = undefined;
    var r = f.reader(io, &rbuf);
    var content: [2048]u8 = undefined;
    var n: usize = 0;
    while (n < content.len) {
        const got = r.interface.readSliceShort(content[n..]) catch break;
        if (got == 0) break;
        n += got;
    }
    const raw = content[0..n];
    const close = std.mem.lastIndexOfScalar(u8, raw, ')') orelse return null;
    const rest = raw[close + 1 ..];
    var it = std.mem.tokenizeAny(u8, rest, " \t\r\n");
    var state: u8 = 0;
    var idx: usize = 0;
    while (it.next()) |tok| : (idx += 1) {
        if (idx == 0 and tok.len != 0) state = tok[0];
        if (idx == 19) {
            const ticks = std.fmt.parseInt(u64, tok, 10) catch return null;
            return .{ .ticks = ticks, .zombie = state == 'Z' };
        }
    }
    return null;
}

fn processIdentityAlive(io: Io, a: Allocator, pid: i64, ticks: u64) ?bool {
    const info = procInfo(io, a, pid) orelse return null;
    if (info.ticks != ticks) return false;
    return !info.zombie;
}

fn treeBytes(io: Io, a: Allocator, path: []const u8, depth: usize) u64 {
    if (depth > 64) return 0;
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    if (st.kind != .directory) return st.size;
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var total: u64 = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        const child = std.fs.path.join(a, &.{ path, e.name }) catch continue;
        switch (e.kind) {
            .directory => total += treeBytes(io, a, child, depth + 1),
            .file => {
                const cst = Io.Dir.cwd().statFile(io, child, .{}) catch continue;
                total += cst.size;
            },
            else => {},
        }
    }
    return total;
}

pub const Manager = struct {
    io: Io,
    a: Allocator,
    state_dir: []const u8,
    workspace_base: []const u8,
    artifacts_dir: []const u8,
    registry: DefinitionRegistry,
    limits: Limits = .{},
    base_policy: permissions.Policy = .{},
    root_budget: Budget,
    root_reserved: Budget = .{},
    total_spent: Budget = .{},
    records: std.ArrayList(*Record) = .empty,
    events: std.ArrayList(Event) = .empty,
    leases: std.ArrayList(Lease) = .empty,
    root_served: std.ArrayList(RootServed) = .empty,
    seq: u64 = 0,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    admit_seq: u64 = 0,
    service_epoch: u64 = 0,
    active_runs: usize = 0,
    active_batch: usize = 0,
    active_tools: usize = 0,
    drain_active: bool = false,
    drain_budget: usize = 0,

    pub fn init(io: Io, a: Allocator, state_dir: []const u8, workspace_base: []const u8, registry: DefinitionRegistry, limits: Limits, root_budget: Budget) !Manager {
        // The manager's allocator is shared by concurrent logical agents. Wrap the caller's
        // allocator (often an arena) so all manager/agent allocations are serialized.
        const locked = scheduler.createLockedAllocator(io, a, a) orelse return error.OutOfMemory;
        const safe = locked.allocator();
        fsutil.makePath(io, state_dir);
        const ws_root = try std.fs.path.join(safe, &.{ state_dir, "workspaces" });
        fsutil.makePath(io, ws_root);
        const artifacts_dir = try std.fs.path.join(safe, &.{ state_dir, "artifacts" });
        fsutil.makePath(io, artifacts_dir);
        const leases_dir = try std.fs.path.join(safe, &.{ state_dir, "leases" });
        fsutil.makePath(io, leases_dir);
        return .{
            .io = io,
            .a = safe,
            .state_dir = try safe.dupe(u8, state_dir),
            .workspace_base = fsutil.canonicalize(io, safe, workspace_base),
            .artifacts_dir = artifacts_dir,
            .registry = registry,
            .limits = limits,
            .root_budget = root_budget,
        };
    }

    fn lock(self: *Manager) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *Manager) void {
        self.mutex.unlock(self.io);
    }

    fn findLocked(self: *Manager, id: []const u8) ?*Record {
        for (self.records.items) |r| if (std.mem.eql(u8, r.id, id)) return r;
        return null;
    }

    pub fn find(self: *Manager, id: []const u8) ?*Record {
        self.lock();
        defer self.unlock();
        return self.findLocked(id);
    }
    fn maxDepthForParentLocked(self: *Manager, parent: ?*Record) usize {
        var maxd = self.limits.max_depth;
        var cur = parent;
        while (cur) |c| {
            maxd = @min(maxd, c.def.max_depth);
            cur = if (c.parent_id) |pid| self.findLocked(pid) else null;
        }
        return maxd;
    }

    pub fn maxChildDepth(self: *Manager, id: []const u8) usize {
        self.lock();
        defer self.unlock();
        const rec = self.findLocked(id) orelse return 0;
        return self.maxDepthForParentLocked(rec);
    }

    fn activeCountLocked(self: *Manager) usize {
        var n: usize = 0;
        for (self.records.items) |r| {
            if (!r.status.terminal()) n += 1;
        }
        return n;
    }

    pub fn activeCount(self: *Manager) usize {
        self.lock();
        defer self.unlock();
        return self.activeCountLocked();
    }

    fn emitLocked(self: *Manager, agent_id: ?[]const u8, parent_id: ?[]const u8, kind: []const u8, data: J) void {
        self.seq += 1;
        self.events.append(self.a, .{ .seq = self.seq, .agent_id = agent_id, .parent_id = parent_id, .kind = kind, .data = data, .ts = core.now() }) catch {};
        if (self.events.items.len > 10_000) _ = self.events.orderedRemove(0);
        self.writeEventLine(self.events.items[self.events.items.len - 1]) catch {};
    }

    pub fn emit(self: *Manager, agent_id: ?[]const u8, parent_id: ?[]const u8, kind: []const u8, data: J) void {
        self.lock();
        defer self.unlock();
        self.emitLocked(agent_id, parent_id, kind, data);
    }

    fn writeEventLine(self: *Manager, ev: Event) !void {
        var o = JS.obj();
        try JS.putInt(self.a, &o, "seq", @intCast(ev.seq));
        try JS.put(self.a, &o, "agent_id", if (ev.agent_id) |x| JS.str(x) else .null);
        try JS.put(self.a, &o, "parent_id", if (ev.parent_id) |x| JS.str(x) else .null);
        try JS.putStr(self.a, &o, "kind", ev.kind);
        try JS.put(self.a, &o, "data", ev.data);
        try JS.putFloat(self.a, &o, "ts", ev.ts);
        const line = JS.compact(self.a, o) catch return;
        fsutil.appendLine(self.io, self.a, std.fs.path.join(self.a, &.{ self.state_dir, "events.jsonl" }) catch return, line);
    }

    fn available(self: *Manager, parent: ?*Record) Budget {
        if (parent) |p| {
            const used = budgetAdd(p.used, p.children_reserved);
            return budgetSub(p.grant, used);
        }
        return budgetSub(self.root_budget, budgetAdd(self.total_spent, self.root_reserved));
    }

    fn chargeSelf(self: *Manager, rec: *Record, usage: Usage) bool {
        _ = self;
        const use = Budget{ .tokens = usage.tokens, .cost_usd = usage.cost_usd, .turns = usage.turns, .tools = usage.tools };
        const avail = budgetSub(rec.grant, budgetAdd(rec.used, rec.children_reserved));
        if (!budgetFits(use, avail)) return false;
        rec.used = budgetAdd(rec.used, use);
        return true;
    }

    fn acquireLease(self: *Manager, root: []const u8, agent_id: []const u8) union(enum) { ok: void, err: []const u8 } {
        const canon = fsutil.canonicalize(self.io, self.a, root);
        for (self.leases.items) |l| {
            if (!l.active) continue;
            if (std.mem.eql(u8, l.root, canon) and !std.mem.eql(u8, l.agent_id, agent_id)) {
                return .{ .err = std.fmt.allocPrint(self.a, "workspace write lease is already held by {s}", .{l.agent_id}) catch "workspace write lease held" };
            }
        }
        const hash = core.sha256Hex(self.a, canon) catch "lease";
        const lock_path = std.fs.path.join(self.a, &.{ self.state_dir, "leases", std.fmt.allocPrint(self.a, "{s}.lock", .{hash[0..@min(hash.len, 24)]}) catch "x.lock" }) catch return .{ .err = "out of memory" };
        const lock_opt = fsutil.acquireLock(self.io, lock_path, false) catch |e| return .{ .err = std.fmt.allocPrint(self.a, "cannot acquire workspace lease: {s}", .{@errorName(e)}) catch "lease error" };
        const lease_lock = lock_opt orelse return .{ .err = "workspace write lease is held by another process" };
        const aid = self.a.dupe(u8, agent_id) catch return .{ .err = "out of memory" };
        self.leases.append(self.a, .{ .root = canon, .agent_id = aid, .lock = lease_lock }) catch return .{ .err = "out of memory" };
        return .{ .ok = {} };
    }

    fn releaseLeases(self: *Manager, agent_id: []const u8) void {
        for (self.leases.items) |*l| {
            if (!l.active or !std.mem.eql(u8, l.agent_id, agent_id)) continue;
            if (l.lock) |*lk| lk.release();
            l.lock = null;
            l.active = false;
        }
    }

    pub fn putArtifact(self: *Manager, data: []const u8, media: []const u8) !J {
        self.lock();
        defer self.unlock();
        const sha = try core.sha256Hex(self.a, data);
        const path = try std.fs.path.join(self.a, &.{ self.artifacts_dir, sha });
        if (!fsutil.exists(self.io, path)) fsutil.writeFile(self.io, self.a, path, data, 0o600) catch |e| return e;
        var o = JS.obj();
        try JS.putStr(self.a, &o, "sha256", sha);
        try JS.putInt(self.a, &o, "size", @intCast(data.len));
        try JS.putStr(self.a, &o, "media_type", media);
        try JS.putStr(self.a, &o, "path", path);
        return o;
    }

    fn safeCopy(self: *Manager, src: []const u8, dst: []const u8) !usize {
        fsutil.makePath(self.io, dst);
        var dir = try Io.Dir.cwd().openDir(self.io, src, .{ .iterate = true });
        defer dir.close(self.io);
        var count: usize = 0;
        var total: u64 = 0;
        var it = dir.iterate();
        while (try it.next(self.io)) |e| {
            if (std.mem.eql(u8, e.name, ".git") or std.mem.eql(u8, e.name, ".state") or std.mem.eql(u8, e.name, "snapshots.git")) continue;
            const s = try std.fs.path.join(self.a, &.{ src, e.name });
            const d = try std.fs.path.join(self.a, &.{ dst, e.name });
            switch (e.kind) {
                .directory => count += try self.safeCopy(s, d),
                .file => {
                    const st = Io.Dir.cwd().statFile(self.io, s, .{}) catch continue;
                    if (st.size > 8 * 1024 * 1024 or total + st.size > 64 * 1024 * 1024 or count >= 5000) return error.WorkspaceTooLarge;
                    const data = fsutil.readFileNoLimit(self.io, self.a, s) orelse continue;
                    try fsutil.writeFile(self.io, self.a, d, data, null);
                    total += st.size;
                    count += 1;
                },
                .sym_link => {
                    // Symlinks are not copied into isolated workspaces (they could escape the root).
                },
                else => {},
            }
        }
        return count;
    }

    fn makeWorkspace(self: *Manager, id: []const u8, def: Definition, opts: SpawnOptions) union(enum) { ok: Binding, err: []const u8 } {
        if (opts.workspace_override) |ov| {
            if (!fsutil.exists(self.io, ov) or !fsutil.isDir(self.io, ov)) return .{ .err = "workspace override does not exist" };
            const canon = fsutil.canonicalize(self.io, self.a, ov);
            return .{ .ok = .{ .path = canon, .source = self.workspace_base, .mode = def.workspace_mode, .read_only = def.permission == .read_only, .managed = false } };
        }
        switch (def.workspace_mode) {
            .shared_read_only => {
                if (def.permission != .read_only) return .{ .err = "shared_read_only requires read_only permission" };
                if (toolInList(def.tools, "bash")) {
                    const p = sandbox.parse(JS.str("read_only"));
                    switch (sandbox.check(p)) {
                        .err => |m| return .{ .err = std.fmt.allocPrint(self.a, "read-only bash workspace needs an OS sandbox: {s}", .{m}) catch "sandbox unavailable" },
                        .ok => {},
                    }
                }
                return .{ .ok = .{ .path = self.workspace_base, .source = self.workspace_base, .mode = .shared_read_only, .read_only = true, .managed = false } };
            },
            .isolated_copy => {
                const dest = std.fs.path.join(self.a, &.{ self.state_dir, "workspaces", id }) catch return .{ .err = "out of memory" };
                const copied = self.safeCopy(self.workspace_base, dest) catch |e| return .{ .err = std.fmt.allocPrint(self.a, "isolated workspace copy failed: {s}", .{@errorName(e)}) catch "copy failed" };
                return .{ .ok = .{ .path = dest, .source = self.workspace_base, .mode = .isolated_copy, .read_only = def.permission == .read_only, .files_copied = copied, .managed = true } };
            },
            .worktree => {
                const base = gitutil.head(self.io, self.a, self.workspace_base) orelse return .{ .err = "workspace is not a Git repository with a HEAD commit" };
                const dest = std.fs.path.join(self.a, &.{ self.state_dir, "workspaces", id }) catch return .{ .err = "out of memory" };
                if (gitutil.worktreeAdd(self.io, self.a, self.workspace_base, dest, base)) |m| return .{ .err = std.fmt.allocPrint(self.a, "worktree creation failed: {s}", .{m}) catch "worktree failed" };
                return .{ .ok = .{ .path = dest, .source = self.workspace_base, .mode = .worktree, .read_only = def.permission == .read_only, .managed = true } };
            },
        }
    }

    fn nextSeqLocked(self: *Manager) u64 {
        self.admit_seq += 1;
        return self.admit_seq;
    }

    pub fn spawn(self: *Manager, parent_id: ?[]const u8, def_name: []const u8, task: []const u8, opts: SpawnOptions) SpawnResult {
        const def = self.registry.find(def_name) orelse return .{ .err = std.fmt.allocPrint(self.a, "unknown agent definition '{s}'", .{def_name}) catch "unknown definition" };
        return self.spawnCustom(parent_id, def, task, opts);
    }

    pub fn spawnCustom(self: *Manager, parent_id: ?[]const u8, def_in: Definition, task_in: []const u8, opts: SpawnOptions) SpawnResult {
        self.lock();
        defer self.unlock();
        const task = std.mem.trim(u8, task_in, " \t\r\n");
        if (task.len == 0 or task.len > 200_000) return .{ .err = "task must be between 1 and 200000 characters" };
        if (!validBudget(def_in.budget)) return .{ .err = "invalid definition budget" };
        var parent: ?*Record = null;
        if (parent_id) |pid| {
            parent = self.findLocked(pid) orelse return .{ .err = "parent agent does not exist" };
            if (parent.?.status.terminal()) return .{ .err = "parent agent is already terminal" };
            if (!parent.?.def.allow_spawn) return .{ .err = "parent definition is not allowed to spawn agents" };
        }
        if (self.activeCountLocked() >= self.limits.max_agents) return .{ .err = "logical agent cap reached" };
        const depth: usize = if (parent) |p| p.depth + 1 else 0;
        if (depth > self.maxDepthForParentLocked(parent)) return .{ .err = "nesting depth cap reached" };
        if (parent) |p| {
            if (p.children.items.len >= @min(p.def.max_children, self.limits.max_children)) return .{ .err = "parent child cap reached" };
            if (def_in.permission.rank() > p.def.permission.rank()) return .{ .err = "child permission would expand parent capability" };
            for (def_in.tools) |t| {
                if (!toolInList(p.def.tools, t)) return .{ .err = std.fmt.allocPrint(self.a, "child tool '{s}' would expand parent capability", .{t}) catch "tool escalation" };
            }
            if (p.def.permission == .read_only and def_in.workspace_mode != .shared_read_only) return .{ .err = "read-only parent cannot grant a writable workspace" };
        }
        const grant = opts.budget orelse def_in.budget;
        if (!validBudget(grant)) return .{ .err = "invalid budget grant" };
        if (!budgetFits(grant, self.available(parent))) return .{ .err = "budget reservation exceeds available parent budget" };
        const def_policy = permissions.policyForDefinition(self.a, def_in.permissions, def_in.tools, def_in.permission == .read_only) catch return .{ .err = "agent definition has invalid permissions" };
        var parent_policy = self.base_policy;
        if (parent) |p| {
            var pp = p.policy;
            if (pp.layers.len == 0) {
                pp = permissions.policyForDefinition(self.a, p.def.permissions, p.def.tools, p.def.permission == .read_only) catch return .{ .err = "parent agent has invalid permissions" };
            }
            parent_policy = permissions.Policy.intersect(self.a, self.base_policy, pp) catch return .{ .err = "out of memory" };
        }
        const child_policy = permissions.Policy.intersect(self.a, parent_policy, def_policy) catch return .{ .err = "out of memory" };
        const id = std.fmt.allocPrint(self.a, "agent-{s}", .{core.uuid4Hex(self.io, self.a) catch "id"}) catch return .{ .err = "out of memory" };
        const root_id = if (parent) |p| p.root_id else id;
        const binding_res = self.makeWorkspace(id, def_in, opts);
        const binding = switch (binding_res) {
            .ok => |b| b,
            .err => |m| return .{ .err = m },
        };
        if (!binding.read_only) {
            switch (self.acquireLease(binding.path, id)) {
                .ok => {},
                .err => |m| {
                    if (binding.mode == .isolated_copy or binding.mode == .worktree) fsutil.removeTree(self.io, binding.path);
                    return .{ .err = m };
                },
            }
        }
        const rec = self.a.create(Record) catch return .{ .err = "out of memory" };
        const admit = self.nextSeqLocked();
        rec.* = .{
            .id = id,
            .parent_id = if (parent_id) |pid| (self.a.dupe(u8, pid) catch pid) else null,
            .root_id = root_id,
            .def = def_in,
            .task = self.a.dupe(u8, task) catch task,
            .depth = depth,
            .created = core.now(),
            .updated = core.now(),
            .grant = grant,
            .binding = binding,
            .owner_pid = @intCast(std.c.getpid()),
            .detached = opts.detached,
            .keep_workspace = opts.keep_workspace,
            .policy = child_policy,
            .interactive = opts.interactive,
            .admit_seq = admit,
            .ready_seq = admit,
        };
        if (parent) |p| {
            p.children_reserved = budgetAdd(p.children_reserved, grant);
            p.children.append(self.a, id) catch {};
        } else {
            self.root_reserved = budgetAdd(self.root_reserved, grant);
        }
        self.records.append(self.a, rec) catch return .{ .err = "out of memory" };
        self.noteRootLocked(root_id);
        var data = JS.obj();
        JS.putStr(self.a, &data, "definition", def_in.name) catch {};
        JS.putInt(self.a, &data, "depth", @intCast(depth)) catch {};
        JS.putStr(self.a, &data, "workspace", binding.path) catch {};
        JS.putStr(self.a, &data, "workspace_mode", binding.mode.name()) catch {};
        JS.putBool(self.a, &data, "read_only", binding.read_only) catch {};
        JS.putBool(self.a, &data, "interactive", opts.interactive) catch {};
        self.emitLocked(id, rec.parent_id, "agent_spawned", data);
        self.saveLocked() catch {};
        self.cond.broadcast(self.io);
        return .{ .ok = id };
    }

    fn noteRootLocked(self: *Manager, root_id: []const u8) void {
        for (self.root_served.items) |r| if (std.mem.eql(u8, r.id, root_id)) return;
        self.root_served.append(self.a, .{ .id = root_id, .last_served = 0 }) catch {};
    }

    fn rootLastLocked(self: *Manager, root_id: []const u8) u64 {
        for (self.root_served.items) |r| if (std.mem.eql(u8, r.id, root_id)) return r.last_served;
        return 0;
    }

    fn markRootServedLocked(self: *Manager, root_id: []const u8) void {
        self.noteRootLocked(root_id);
        for (self.root_served.items) |*r| if (std.mem.eql(u8, r.id, root_id)) {
            r.last_served = self.service_epoch;
            return;
        };
    }

    fn effectiveMaxActive(self: *const Manager) usize {
        return @max(1, self.limits.max_active);
    }

    fn providerCapLocked(self: *const Manager) usize {
        const max_a = self.effectiveMaxActive();
        const pl = self.limits.provider_limit;
        if (pl == 0) return max_a;
        return @max(1, @min(max_a, pl));
    }

    fn batchCapLocked(self: *const Manager) usize {
        const max_a = self.effectiveMaxActive();
        const reserved = @min(self.limits.interactive_reserved, max_a -| 1);
        return @max(1, max_a - reserved);
    }

    fn canRunLocked(self: *const Manager, rec: *const Record) bool {
        if (self.active_runs >= self.providerCapLocked()) return false;
        if (!rec.interactive and self.active_batch >= self.batchCapLocked()) return false;
        return true;
    }

    fn claimRecordLocked(self: *Manager, rec: *Record) void {
        rec.status = .running;
        rec.owner_pid = @intCast(std.c.getpid());
        rec.owner_start_ticks = if (procInfo(self.io, self.a, rec.owner_pid)) |pi| pi.ticks else 0;
        rec.updated = core.now();
        self.active_runs += 1;
        if (!rec.interactive) self.active_batch += 1;
        self.service_epoch += 1;
        self.markRootServedLocked(rec.root_id);
        self.emitLocked(rec.id, rec.parent_id, "agent_started", JS.obj());
    }

    fn hasReadyLocked(self: *Manager) bool {
        for (self.records.items) |r| {
            if (r.status == .admitted and !r.settled) return true;
        }
        return false;
    }

    fn hasLiveChildrenLocked(self: *Manager, rec: *const Record) bool {
        for (rec.children.items) |cid| {
            if (self.findLocked(cid)) |child| {
                if (!child.status.terminal()) return true;
            }
        }
        return false;
    }

    fn betterCandidateLocked(self: *Manager, cand: *Record, best: *Record) bool {
        if (cand.interactive != best.interactive) return cand.interactive;
        const c_last = self.rootLastLocked(cand.root_id);
        const b_last = self.rootLastLocked(best.root_id);
        if (c_last != b_last) return c_last < b_last;
        // Descendants run before ancestors so a parent finishing does not cancel admitted children.
        if (cand.depth != best.depth) return cand.depth > best.depth;
        if (cand.ready_seq != best.ready_seq) return cand.ready_seq < best.ready_seq;
        return std.mem.order(u8, cand.id, best.id) == .lt;
    }

    fn candidateReadyLocked(self: *Manager, rec: *Record) bool {
        if (rec.status != .admitted or rec.settled) return false;
        // Descendants settle before ancestors are scheduled so a parent completion cannot
        // cancel a child that was admitted in the same drain wave.
        if (self.hasLiveChildrenLocked(rec)) return false;
        return true;
    }

    fn claimNextLocked(self: *Manager) ?*Record {
        if (self.active_runs >= self.providerCapLocked()) return null;
        var has_interactive = false;
        for (self.records.items) |r| {
            if (r.interactive and self.candidateReadyLocked(r)) has_interactive = true;
        }
        var best: ?*Record = null;
        for (self.records.items) |r| {
            if (!self.candidateReadyLocked(r)) continue;
            if (has_interactive and !r.interactive) continue;
            if (!self.canRunLocked(r)) continue;
            if (best == null or self.betterCandidateLocked(r, best.?)) best = r;
        }
        const rec = best orelse return null;
        self.claimRecordLocked(rec);
        return rec;
    }

    fn finishLocked(self: *Manager, rec: *Record, res: ExecResult) void {
        if (self.active_runs > 0) self.active_runs -= 1;
        if (!rec.interactive and self.active_batch > 0) self.active_batch -= 1;
        if (rec.status.terminal() or rec.settled) return;
        if (rec.cancel_requested and rec.status != .running) return;
        if (res.outcome == .wait and !rec.cancel_requested) {
            rec.status = .admitted;
            rec.ready_seq = self.nextSeqLocked();
            rec.updated = core.now();
            self.emitLocked(rec.id, rec.parent_id, "agent_waiting", JS.obj());
            return;
        }
        const usage = Usage{ .tokens = @max(0, res.usage.tokens), .cost_usd = @max(0.0, res.usage.cost_usd), .turns = @max(0, res.usage.turns), .tools = @max(0, res.usage.tools) };
        var charged = true;
        if (usage.tokens != 0 or usage.cost_usd != 0 or usage.turns != 0 or usage.tools != 0) charged = self.chargeSelf(rec, usage);
        if (res.summary.len != 0) rec.result_summary = self.a.dupe(u8, res.summary) catch res.summary;
        if (res.artifacts != .null) rec.artifacts = res.artifacts;
        if (rec.cancel_requested or res.outcome == .canceled) {
            if (!charged) rec.error_text = "budget exhausted while canceling";
            self.finalizeLocked(rec, .canceled, rec.result_summary orelse "canceled", rec.error_text);
            return;
        }
        switch (res.outcome) {
            .completed => {
                if (!charged) {
                    rec.error_text = "budget exhausted";
                    self.finalizeLocked(rec, .budget_exhausted, rec.result_summary orelse "budget exhausted", rec.error_text);
                } else self.finalizeLocked(rec, .completed, rec.result_summary orelse "", res.error_text);
            },
            .failed => {
                if (!charged) rec.error_text = "budget exhausted";
                self.finalizeLocked(rec, .failed, rec.result_summary orelse "", rec.error_text orelse res.error_text orelse "agent failed");
            },
            .wait => self.finalizeLocked(rec, .canceled, "canceled while waiting", null),
            .canceled => self.finalizeLocked(rec, .canceled, rec.result_summary orelse "canceled", res.error_text),
        }
    }

    /// Run one admitted agent synchronously on the caller's thread. Returns false when the agent
    /// is terminal/already running or a concurrency limit currently prevents claiming it.
    pub fn step(self: *Manager, id: []const u8, exec: Executor) bool {
        self.lock();
        const rec = self.findLocked(id) orelse {
            self.unlock();
            return false;
        };
        if (rec.status.terminal() or rec.status == .waiting_child or rec.status == .running) {
            self.unlock();
            return false;
        }
        if (rec.cancel_requested) {
            self.finalizeLocked(rec, .canceled, "canceled before execution", null);
            self.cond.broadcast(self.io);
            self.unlock();
            return true;
        }
        if (!self.canRunLocked(rec)) {
            self.unlock();
            return false;
        }
        self.claimRecordLocked(rec);
        self.unlock();
        const prev_in_exec = in_executor;
        in_executor = true;
        const res = exec.run(exec.ctx, self, id);
        in_executor = prev_in_exec;
        self.lock();
        self.finishLocked(rec, res);
        self.cond.broadcast(self.io);
        self.unlock();
        return true;
    }

    fn schedulerWorker(mgr: *Manager, exec: Executor) void {
        while (true) {
            mgr.lock();
            var claimed: ?*Record = null;
            while (true) {
                if (mgr.drain_budget == 0) {
                    if (mgr.active_runs == 0) {
                        mgr.unlock();
                        return;
                    }
                    mgr.cond.waitUncancelable(mgr.io, &mgr.mutex);
                    continue;
                }
                if (mgr.claimNextLocked()) |rec| {
                    mgr.drain_budget -= 1;
                    claimed = rec;
                    break;
                }
                if (mgr.active_runs == 0) {
                    mgr.cond.broadcast(mgr.io);
                    mgr.unlock();
                    return;
                }
                mgr.cond.waitUncancelable(mgr.io, &mgr.mutex);
            }
            const rec = claimed.?;
            mgr.unlock();
            const prev_in_exec = in_executor;
            in_executor = true;
            const res = exec.run(exec.ctx, mgr, rec.id);
            in_executor = prev_in_exec;
            mgr.lock();
            mgr.finishLocked(rec, res);
            mgr.cond.broadcast(mgr.io);
            mgr.unlock();
        }
    }

    fn drainNested(self: *Manager, exec: Executor, max_ticks: usize) usize {
        var ticks: usize = 0;
        while (ticks < max_ticks) : (ticks += 1) {
            self.lock();
            const rec = self.claimNextLocked() orelse {
                self.unlock();
                break;
            };
            self.unlock();
            const prev_in_exec = in_executor;
            in_executor = true;
            const res = exec.run(exec.ctx, self, rec.id);
            in_executor = prev_in_exec;
            self.lock();
            self.finishLocked(rec, res);
            self.cond.broadcast(self.io);
            self.unlock();
        }
        return ticks;
    }

    fn stepForced(self: *Manager, id: []const u8, exec: Executor) bool {
        self.lock();
        const rec = self.findLocked(id) orelse {
            self.unlock();
            return false;
        };
        if (rec.status.terminal() or rec.status == .waiting_child or rec.status == .running or rec.settled) {
            self.unlock();
            return false;
        }
        if (rec.cancel_requested) {
            self.finalizeLocked(rec, .canceled, "canceled before execution", null);
            self.cond.broadcast(self.io);
            self.unlock();
            return true;
        }
        // Nested delegation from an executor thread: the parent is blocked waiting on this
        // child while holding its own worker slot. Run the budgeted child inline rather than
        // deadlocking at a small max_active; depth/budget caps still bound the nest.
        self.claimRecordLocked(rec);
        self.unlock();
        const prev_in_exec = in_executor;
        in_executor = true;
        const res = exec.run(exec.ctx, self, id);
        in_executor = prev_in_exec;
        self.lock();
        self.finishLocked(rec, res);
        self.cond.broadcast(self.io);
        self.unlock();
        return true;
    }

    /// Bounded concurrent drain of admitted logical agents. At most `max_active` executions run
    /// (also capped by `provider_limit`); batch work is capped at `max_active - interactive_reserved`
    /// so interactive requests retain capacity. Workers are a small fixed pool, never thread-per-agent.
    /// A `.wait` result releases its worker permit and requeues the agent for fair FIFO service.
    pub fn drain(self: *Manager, exec: Executor, max_ticks: usize) usize {
        if (max_ticks == 0) return 0;
        self.lock();
        if (self.drain_active) {
            self.unlock();
            return self.drainNested(exec, max_ticks);
        }
        if (!self.hasReadyLocked()) {
            self.unlock();
            return 0;
        }
        self.drain_active = true;
        self.drain_budget = max_ticks;
        const workers = self.effectiveMaxActive();
        self.unlock();
        var threads: std.ArrayList(std.Thread) = .empty;
        for (0..workers) |_| {
            const t = std.Thread.spawn(.{}, schedulerWorker, .{ self, exec }) catch break;
            threads.append(self.a, t) catch {
                t.detach();
                break;
            };
        }
        if (threads.items.len == 0) {
            _ = self.drainNested(exec, max_ticks);
        } else {
            for (threads.items) |t| t.join();
            threads.deinit(self.a);
        }
        self.lock();
        const used = max_ticks -| self.drain_budget;
        self.drain_active = false;
        self.drain_budget = 0;
        self.cond.broadcast(self.io);
        self.unlock();
        return used;
    }

    pub fn runToCompletion(self: *Manager, id: []const u8, exec: Executor, max_ticks: usize) bool {
        var i: usize = 0;
        while (i < max_ticks) : (i += 1) {
            self.lock();
            const rec = self.findLocked(id) orelse {
                self.unlock();
                return false;
            };
            const st = rec.status;
            self.unlock();
            if (st.terminal()) return true;
            if (st == .waiting_child) {
                _ = self.drain(exec, max_ticks);
                continue;
            }
            if (st == .admitted) {
                if (self.step(id, exec)) continue;
                if (in_executor and self.stepForced(id, exec)) continue;
            }
            // Running on another worker or temporarily at capacity.
            self.io.sleep(.fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
        }
        self.lock();
        defer self.unlock();
        const rec = self.findLocked(id) orelse return false;
        return rec.status.terminal();
    }

    fn cancelLocked(self: *Manager, id: []const u8) bool {
        const rec = self.findLocked(id) orelse return false;
        if (rec.status.terminal() and rec.settled) return false;
        rec.cancel_requested = true;
        self.emitLocked(id, rec.parent_id, "agent_cancel_requested", JS.obj());
        for (rec.children.items) |cid| _ = self.cancelLocked(cid);
        if ((rec.status == .admitted or rec.status == .waiting_child) and !rec.settled) {
            self.finalizeLocked(rec, .canceled, "canceled", null);
        }
        return true;
    }

    pub fn cancel(self: *Manager, id: []const u8) bool {
        self.lock();
        defer self.unlock();
        const changed = self.cancelLocked(id);
        self.cond.broadcast(self.io);
        return changed;
    }

    pub fn cancelRequested(self: *Manager, id: []const u8) bool {
        self.lock();
        defer self.unlock();
        const rec = self.findLocked(id) orelse return true;
        return rec.cancel_requested;
    }

    pub fn isInteractive(self: *Manager, id: []const u8) bool {
        self.lock();
        defer self.unlock();
        const rec = self.findLocked(id) orelse return false;
        return rec.interactive;
    }

    pub fn childCount(self: *Manager, id: []const u8) usize {
        self.lock();
        defer self.unlock();
        const rec = self.findLocked(id) orelse return 0;
        return rec.children.items.len;
    }

    pub fn setSessionDir(self: *Manager, id: []const u8, dir: []const u8) void {
        self.lock();
        defer self.unlock();
        if (self.findLocked(id)) |rec| rec.session_dir = self.a.dupe(u8, dir) catch dir;
    }

    /// Acquire a manager-wide tool execution permit. Used by opt-in parallel read tools so tool
    /// concurrency is bounded across agents sharing this manager. Returns false if the wait was
    /// interrupted by the global cancellation flag.
    pub fn acquireToolPermit(self: *Manager) bool {
        self.lock();
        defer self.unlock();
        while (true) {
            const lim = self.limits.tool_limit;
            if (lim == 0 or self.active_tools < lim) {
                self.active_tools += 1;
                return true;
            }
            if (core.requested()) return false;
            self.cond.waitUncancelable(self.io, &self.mutex);
        }
    }

    pub fn releaseToolPermit(self: *Manager) void {
        self.lock();
        defer self.unlock();
        if (self.active_tools > 0) self.active_tools -= 1;
        self.cond.signal(self.io);
    }

    fn pathInside(child: []const u8, parent: []const u8) bool {
        if (child.len <= parent.len or !std.mem.startsWith(u8, child, parent)) return false;
        return child[parent.len] == '/' and parent.len != 0;
    }

    fn workspaceRoot(self: *Manager) []const u8 {
        return std.fs.path.join(self.a, &.{ self.state_dir, "workspaces" }) catch "";
    }

    fn managedWorkspacePath(self: *Manager, path: []const u8) bool {
        if (path.len == 0) return false;
        const root = self.workspaceRoot();
        if (root.len == 0 or std.mem.eql(u8, path, root) or std.mem.eql(u8, path, self.workspace_base)) return false;
        if (fsutil.exists(self.io, path)) {
            const canon_root = fsutil.canonicalize(self.io, self.a, root);
            const canon_path = fsutil.canonicalize(self.io, self.a, path);
            return pathInside(canon_path, canon_root);
        }
        if (!pathInside(path, root)) return false;
        const base = std.fs.path.basename(path);
        return base.len != 0 and !std.mem.eql(u8, base, "..") and std.mem.indexOfScalar(u8, base, '/') == null;
    }

    fn cleanupWorkspace(self: *Manager, rec: *Record) void {
        if (rec.keep_workspace or rec.binding.cleaned) return;
        switch (rec.binding.mode) {
            .shared_read_only => {
                rec.binding.cleaned = true;
                rec.binding.cleanup_error = null;
            },
            .isolated_copy => {
                if (!rec.binding.managed or !self.managedWorkspacePath(rec.binding.path)) {
                    // External/override directories and unknown paths are never deleted.
                    rec.binding.cleaned = true;
                    rec.binding.cleanup_error = null;
                    return;
                }
                fsutil.removeTree(self.io, rec.binding.path);
                if (!fsutil.exists(self.io, rec.binding.path)) {
                    rec.binding.cleaned = true;
                    rec.binding.cleanup_error = null;
                } else rec.binding.cleanup_error = "workspace directory still exists after cleanup";
            },
            .worktree => {
                if (!rec.binding.managed or !self.managedWorkspacePath(rec.binding.path)) {
                    rec.binding.cleaned = true;
                    rec.binding.cleanup_error = null;
                    return;
                }
                if (gitutil.worktreeRemove(self.io, self.a, self.workspace_base, rec.binding.path)) |m| {
                    rec.binding.cleanup_error = m;
                } else if (fsutil.exists(self.io, rec.binding.path)) {
                    rec.binding.cleanup_error = "worktree directory still exists after cleanup";
                } else {
                    rec.binding.cleaned = true;
                    rec.binding.cleanup_error = null;
                }
            },
        }
    }

    fn reconcileInterruptedLocked(self: *Manager) void {
        var list: std.ArrayList(*Record) = .empty;
        defer list.deinit(self.a);
        for (self.records.items) |r| list.append(self.a, r) catch {};
        std.mem.sort(*Record, list.items, {}, struct {
            fn lt(_: void, x: *Record, y: *Record) bool {
                if (x.depth != y.depth) return x.depth > y.depth;
                return std.mem.lessThan(u8, x.id, y.id);
            }
        }.lt);
        for (list.items) |r| {
            if (r.status != .interrupted or r.settled) continue;
            r.settled = true;
            r.updated = core.now();
            if (r.parent_id) |pid| {
                if (self.findLocked(pid)) |p| {
                    p.children_reserved = budgetSub(p.children_reserved, r.grant);
                    p.used = budgetAdd(p.used, r.used);
                }
            } else {
                self.root_reserved = budgetSub(self.root_reserved, r.grant);
                self.total_spent = budgetAdd(self.total_spent, r.used);
            }
        }
    }

    fn finalizeLocked(self: *Manager, rec: *Record, status: Status, summary: []const u8, error_opt: ?[]const u8) void {
        if (rec.settled) return;
        // Cancel any non-terminal children before settling (cascade).
        for (rec.children.items) |cid| {
            if (self.findLocked(cid)) |child| {
                if (!child.status.terminal()) {
                    child.cancel_requested = true;
                    if (child.status == .admitted or child.status == .waiting_child) self.finalizeLocked(child, .canceled, "canceled because the parent finished", "parent terminated");
                }
            }
        }
        rec.settled = true;
        rec.status = status;
        rec.updated = core.now();
        if (summary.len != 0) rec.result_summary = self.a.dupe(u8, summary) catch summary;
        if (error_opt) |e| rec.error_text = self.a.dupe(u8, e) catch e;
        self.cleanupWorkspace(rec);
        self.releaseLeases(rec.id);
        var parent: ?*Record = null;
        if (rec.parent_id) |pid| parent = self.findLocked(pid);
        if (parent) |p| {
            p.children_reserved = budgetSub(p.children_reserved, rec.grant);
            p.used = budgetAdd(p.used, rec.used);
            if (p.status == .waiting_child and !p.settled) p.status = .admitted;
        } else {
            self.root_reserved = budgetSub(self.root_reserved, rec.grant);
            self.total_spent = budgetAdd(self.total_spent, rec.used);
        }
        var data = JS.obj();
        JS.putStr(self.a, &data, "status", @tagName(status)) catch {};
        JS.put(self.a, &data, "usage", usageJ(self.a, rec.used) catch JS.obj()) catch {};
        JS.put(self.a, &data, "grant", budgetJ(self.a, rec.grant) catch JS.obj()) catch {};
        JS.putBool(self.a, &data, "workspace_cleaned", rec.binding.cleaned) catch {};
        if (rec.binding.cleanup_error) |m| JS.putStr(self.a, &data, "cleanup_error", m) catch {};
        self.emitLocked(rec.id, rec.parent_id, "agent_finished", data);
        if (parent) |p| {
            var payload = JS.obj();
            JS.putStr(self.a, &payload, "status", @tagName(status)) catch {};
            JS.putStr(self.a, &payload, "summary", providers.utf8Take(rec.result_summary orelse "", 4000)) catch {};
            if (rec.error_text) |e| JS.putStr(self.a, &payload, "error", e) catch {};
            JS.put(self.a, &payload, "usage", usageJ(self.a, rec.used) catch JS.obj()) catch {};
            JS.put(self.a, &payload, "artifacts", rec.artifacts) catch {};
            _ = self.sendMessageLocked(rec.id, p.id, "result", payload);
        }
        self.saveLocked() catch {};
    }

    fn sendMessageLocked(self: *Manager, from: ?[]const u8, to: []const u8, kind: []const u8, payload: J) bool {
        const recipient = self.findLocked(to) orelse return false;
        if (recipient.inbox.items.len >= MAX_INBOX) return false;
        if (from) |sender_id| {
            const sender = self.findLocked(sender_id) orelse return false;
            const related = (recipient.parent_id != null and std.mem.eql(u8, recipient.parent_id.?, sender.id)) or
                (sender.parent_id != null and std.mem.eql(u8, sender.parent_id.?, recipient.id));
            if (!related) return false;
        }
        recipient.inbox.append(self.a, .{ .from = if (from) |f| (self.a.dupe(u8, f) catch f) else null, .kind = self.a.dupe(u8, kind) catch kind, .payload = payload, .ts = core.now() }) catch return false;
        self.emitLocked(from, recipient.id, "mailbox_message", JS.obj());
        return true;
    }

    pub fn sendMessage(self: *Manager, from: ?[]const u8, to: []const u8, kind: []const u8, payload: J) bool {
        self.lock();
        defer self.unlock();
        return self.sendMessageLocked(from, to, kind, payload);
    }

    pub fn takeMessages(self: *Manager, id: []const u8) []Message {
        self.lock();
        defer self.unlock();
        const rec = self.findLocked(id) orelse return &.{};
        const out = self.a.dupe(Message, rec.inbox.items) catch return &.{};
        rec.inbox.clearRetainingCapacity();
        return out;
    }

    fn recordJLocked(self: *Manager, rec: *Record) J {
        var o = JS.obj();
        JS.putStr(self.a, &o, "id", rec.id) catch {};
        JS.put(self.a, &o, "parent_id", if (rec.parent_id) |p| JS.str(p) else .null) catch {};
        JS.putStr(self.a, &o, "root_id", rec.root_id) catch {};
        JS.putBool(self.a, &o, "interactive", rec.interactive) catch {};
        JS.putInt(self.a, &o, "admit_seq", @intCast(rec.admit_seq)) catch {};
        JS.putInt(self.a, &o, "ready_seq", @intCast(rec.ready_seq)) catch {};
        JS.putStr(self.a, &o, "definition", rec.def.name) catch {};
        JS.putStr(self.a, &o, "task", rec.task) catch {};
        JS.putStr(self.a, &o, "status", @tagName(rec.status)) catch {};
        JS.putInt(self.a, &o, "depth", @intCast(rec.depth)) catch {};
        JS.putFloat(self.a, &o, "created", rec.created) catch {};
        JS.putFloat(self.a, &o, "updated", rec.updated) catch {};
        JS.put(self.a, &o, "grant", budgetJ(self.a, rec.grant) catch JS.obj()) catch {};
        JS.put(self.a, &o, "used", usageJ(self.a, rec.used) catch JS.obj()) catch {};
        JS.put(self.a, &o, "children_reserved", budgetJ(self.a, rec.children_reserved) catch JS.obj()) catch {};
        JS.put(self.a, &o, "result_summary", if (rec.result_summary) |s| JS.str(s) else .null) catch {};
        JS.put(self.a, &o, "error", if (rec.error_text) |s| JS.str(s) else .null) catch {};
        JS.put(self.a, &o, "artifacts", rec.artifacts) catch {};
        var ws = JS.obj();
        JS.putStr(self.a, &ws, "path", rec.binding.path) catch {};
        JS.putStr(self.a, &ws, "source", rec.binding.source) catch {};
        JS.putStr(self.a, &ws, "mode", rec.binding.mode.name()) catch {};
        JS.putBool(self.a, &ws, "read_only", rec.binding.read_only) catch {};
        JS.putBool(self.a, &ws, "cleaned", rec.binding.cleaned) catch {};
        JS.putInt(self.a, &ws, "files_copied", @intCast(rec.binding.files_copied)) catch {};
        JS.putBool(self.a, &ws, "managed", rec.binding.managed) catch {};
        if (rec.binding.cleanup_error) |m| JS.putStr(self.a, &ws, "cleanup_error", m) catch {};
        JS.put(self.a, &o, "workspace", ws) catch {};
        var kids = JS.arr(self.a);
        for (rec.children.items) |c| kids.array.append(JS.str(c)) catch {};
        JS.put(self.a, &o, "children", kids) catch {};
        var msgs = JS.arr(self.a);
        for (rec.inbox.items) |m| {
            var mo = JS.obj();
            JS.put(self.a, &mo, "from", if (m.from) |f| JS.str(f) else .null) catch {};
            JS.putStr(self.a, &mo, "kind", m.kind) catch {};
            JS.put(self.a, &mo, "payload", m.payload) catch {};
            JS.putFloat(self.a, &mo, "ts", m.ts) catch {};
            msgs.array.append(mo) catch {};
        }
        JS.put(self.a, &o, "inbox", msgs) catch {};
        JS.put(self.a, &o, "session_dir", if (rec.session_dir) |s| JS.str(s) else .null) catch {};
        JS.putBool(self.a, &o, "keep_workspace", rec.keep_workspace) catch {};
        JS.putBool(self.a, &o, "cancel_requested", rec.cancel_requested) catch {};
        JS.putBool(self.a, &o, "detached", rec.detached) catch {};
        JS.putBool(self.a, &o, "settled", rec.settled) catch {};
        JS.putInt(self.a, &o, "owner_start_ticks", @intCast(rec.owner_start_ticks)) catch {};
        JS.putInt(self.a, &o, "resume_count", @intCast(rec.resume_count)) catch {};
        JS.put(self.a, &o, "definition_config", definitionJ(self.a, rec.def) catch JS.obj()) catch {};
        return o;
    }

    pub fn recordJ(self: *Manager, rec: *Record) J {
        self.lock();
        defer self.unlock();
        return self.recordJLocked(rec);
    }

    fn saveLocked(self: *Manager) !void {
        var o = JS.obj();
        try JS.putInt(self.a, &o, "version", 1);
        try JS.putInt(self.a, &o, "seq", @intCast(self.seq));
        try JS.putInt(self.a, &o, "admit_seq", @intCast(self.admit_seq));
        try JS.put(self.a, &o, "root_budget", try budgetJ(self.a, self.root_budget));
        try JS.put(self.a, &o, "root_reserved", try budgetJ(self.a, self.root_reserved));
        try JS.put(self.a, &o, "total_spent", try budgetJ(self.a, self.total_spent));
        var recs = JS.arr(self.a);
        for (self.records.items) |r| try recs.array.append(self.recordJLocked(r));
        try JS.put(self.a, &o, "records", recs);
        const path = std.fs.path.join(self.a, &.{ self.state_dir, "agents.json" }) catch return;
        try fsutil.atomicWriteJson(self.io, self.a, path, o, 0o600);
    }

    pub fn save(self: *Manager) !void {
        self.lock();
        defer self.unlock();
        try self.saveLocked();
    }

    pub fn load(io: Io, a: Allocator, state_dir: []const u8, workspace_base: []const u8, registry: DefinitionRegistry, limits: Limits, root_budget: Budget) !Manager {
        return open(io, a, state_dir, workspace_base, registry, limits, root_budget, true);
    }

    /// Open persisted manager state. `recover_on_load` must be false for normal live commands so
    /// admitted/running records are not marked interrupted simply because another process wrote state.
    pub fn open(io: Io, a: Allocator, state_dir: []const u8, workspace_base: []const u8, registry: DefinitionRegistry, limits: Limits, root_budget: Budget, recover_on_load: bool) !Manager {
        var mgr = try Manager.init(io, a, state_dir, workspace_base, registry, limits, root_budget);
        const path = std.fs.path.join(a, &.{ state_dir, "agents.json" }) catch return mgr;
        const doc_opt = fsutil.readJson(io, a, path);
        if (doc_opt == null or doc_opt.? != .object) {
            if (fsutil.exists(io, path)) _ = fsutil.preserveEvidenceCopy(io, a, path, ".corrupt");
            return mgr;
        }
        const doc = doc_opt.?;
        mgr.seq = @intCast(@max(0, JS.intField(doc, "seq")));
        mgr.admit_seq = @intCast(@max(0, JS.intField(doc, "admit_seq")));
        if (JS.get(doc, "root_budget")) |b| mgr.root_budget = parseBudget(b, mgr.root_budget);
        if (JS.get(doc, "root_reserved")) |b| mgr.root_reserved = parseBudget(b, .{});
        if (JS.get(doc, "total_spent")) |b| mgr.total_spent = parseBudget(b, .{});
        if (JS.get(doc, "records")) |rv| if (rv == .array) {
            for (rv.array.items) |item| {
                const rec = recordFromJ(a, item) catch continue;
                if (JS.get(item, "definition_config") == null) {
                    if (mgr.registry.find(rec.def.name)) |d| rec.def = d;
                }
                mgr.records.append(mgr.a, rec) catch {};
                if (rec.admit_seq > mgr.admit_seq) mgr.admit_seq = rec.admit_seq;
                mgr.noteRootLocked(rec.root_id);
            }
        };
        if (recover_on_load) {
            var recovered: usize = 0;
            for (mgr.records.items) |r| {
                if (!r.status.terminal()) {
                    r.status = .interrupted;
                    r.cancel_requested = true;
                    r.settled = false;
                    r.updated = core.now();
                    recovered += 1;
                    mgr.emitLocked(r.id, r.parent_id, "agent_interrupted_recovery", JS.obj());
                }
            }
            if (recovered > 0) {
                mgr.reconcileInterruptedLocked();
                mgr.saveLocked() catch {};
            }
        }
        return mgr;
    }

    pub fn orphanReport(self: *Manager) J {
        self.lock();
        defer self.unlock();
        var o = JS.obj();
        var arr = JS.arr(self.a);
        for (self.records.items) |r| {
            if (r.status == .interrupted or r.binding.cleanup_error != null) {
                var x = JS.obj();
                JS.putStr(self.a, &x, "id", r.id) catch {};
                JS.putStr(self.a, &x, "status", @tagName(r.status)) catch {};
                JS.putStr(self.a, &x, "workspace", r.binding.path) catch {};
                JS.putStr(self.a, &x, "workspace_mode", r.binding.mode.name()) catch {};
                JS.putBool(self.a, &x, "workspace_exists", fsutil.exists(self.io, r.binding.path)) catch {};
                JS.putBool(self.a, &x, "managed", r.binding.managed) catch {};
                JS.putInt(self.a, &x, "owner_pid", r.owner_pid) catch {};
                JS.putInt(self.a, &x, "owner_start_ticks", @intCast(r.owner_start_ticks)) catch {};
                if (r.owner_start_ticks != 0) {
                    const alive = processIdentityAlive(self.io, self.a, r.owner_pid, r.owner_start_ticks);
                    JS.putBool(self.a, &x, "owner_process_alive", alive orelse false) catch {};
                }
                if (r.binding.cleanup_error) |m| JS.putStr(self.a, &x, "cleanup_error", m) catch {};
                arr.array.append(x) catch {};
            }
        }
        JS.put(self.a, &o, "orphans", arr) catch {};
        return o;
    }

    pub fn resumeWithPolicy(self: *Manager, id: []const u8, policy: ResumePolicy) union(enum) { ok: void, err: []const u8 } {
        if (policy != .retry_interrupted) return .{ .err = "resume policy is never; an explicit trusted retry_interrupted policy is required" };
        self.lock();
        defer self.unlock();
        const rec = self.findLocked(id) orelse return .{ .err = "agent not found" };
        if (rec.status != .interrupted) return .{ .err = "only interrupted agents can be resumed" };
        if (rec.parent_id != null) return .{ .err = "interrupted child agents are never auto-executed; spawn a new child explicitly" };
        if (rec.settled) {
            self.root_reserved = budgetAdd(self.root_reserved, rec.grant);
            self.total_spent = budgetSub(self.total_spent, rec.used);
        }
        rec.settled = false;
        rec.status = .admitted;
        rec.cancel_requested = false;
        rec.error_text = null;
        rec.owner_pid = 0;
        rec.owner_start_ticks = 0;
        rec.ready_seq = self.nextSeqLocked();
        rec.resume_count += 1;
        rec.updated = core.now();
        var data = JS.obj();
        JS.putStr(self.a, &data, "policy", policy.name()) catch {};
        JS.putInt(self.a, &data, "resume_count", @intCast(rec.resume_count)) catch {};
        self.emitLocked(rec.id, rec.parent_id, "agent_resumed", data);
        self.saveLocked() catch {};
        self.cond.broadcast(self.io);
        return .{ .ok = {} };
    }

    fn cleanupStaleProcessLocked(self: *Manager, rec: *Record, out: *J) bool {
        if (rec.owner_pid <= 0 or rec.owner_pid == @as(i64, @intCast(std.c.getpid())) or rec.owner_start_ticks == 0) return false;
        const info = procInfo(self.io, self.a, rec.owner_pid) orelse return false;
        if (info.ticks != rec.owner_start_ticks) {
            var p = JS.obj();
            JS.putInt(self.a, &p, "pid", rec.owner_pid) catch {};
            JS.putStr(self.a, &p, "action", "skipped_pid_identity_mismatch") catch {};
            JS.putBool(self.a, &p, "killed", false) catch {};
            JS.put(self.a, out, "process", p) catch {};
            return true;
        }
        if (info.zombie) return false;
        const pid: std.posix.pid_t = @intCast(rec.owner_pid);
        var kill_err: ?[]const u8 = null;
        std.posix.kill(-pid, .TERM) catch {
            std.posix.kill(pid, .TERM) catch |e| {
                kill_err = @errorName(e);
            };
        };
        var alive = processIdentityAlive(self.io, self.a, rec.owner_pid, rec.owner_start_ticks) orelse false;
        var spins: usize = 0;
        while (alive and spins < 25) : (spins += 1) {
            self.io.sleep(.fromMilliseconds(4), .awake) catch {};
            alive = processIdentityAlive(self.io, self.a, rec.owner_pid, rec.owner_start_ticks) orelse false;
        }
        if (alive) {
            std.posix.kill(-pid, .KILL) catch {
                std.posix.kill(pid, .KILL) catch |e| {
                    kill_err = @errorName(e);
                };
            };
            spins = 0;
            while (alive and spins < 10) : (spins += 1) {
                self.io.sleep(.fromMilliseconds(4), .awake) catch {};
                alive = processIdentityAlive(self.io, self.a, rec.owner_pid, rec.owner_start_ticks) orelse false;
            }
        }
        var p = JS.obj();
        JS.putInt(self.a, &p, "pid", rec.owner_pid) catch {};
        JS.putStr(self.a, &p, "action", if (kill_err != null) "kill_failed" else "terminated") catch {};
        JS.putBool(self.a, &p, "killed", !alive) catch {};
        if (kill_err) |e| JS.putStr(self.a, &p, "error", e) catch {};
        JS.put(self.a, out, "process", p) catch {};
        return true;
    }

    pub fn cleanupOrphans(self: *Manager) J {
        self.lock();
        defer self.unlock();
        var processed = JS.arr(self.a);
        var failed = JS.arr(self.a);
        var changed = false;
        for (self.records.items) |r| {
            if (r.status != .interrupted) continue;
            var outcome = JS.obj();
            var acted = false;
            JS.putStr(self.a, &outcome, "id", r.id) catch {};
            if (self.cleanupStaleProcessLocked(r, &outcome)) acted = true;
            const existed = fsutil.exists(self.io, r.binding.path);
            var ws = JS.obj();
            JS.putStr(self.a, &ws, "path", r.binding.path) catch {};
            JS.putStr(self.a, &ws, "mode", r.binding.mode.name()) catch {};
            if (r.binding.cleaned) {
                JS.putStr(self.a, &ws, "action", "already_cleaned") catch {};
            } else if (r.keep_workspace) {
                JS.putStr(self.a, &ws, "action", "preserved_keep_workspace") catch {};
                acted = true;
            } else if (r.binding.mode == .shared_read_only) {
                self.cleanupWorkspace(r);
                JS.putStr(self.a, &ws, "action", "shared_read_only") catch {};
                acted = true;
            } else if (!r.binding.managed or !self.managedWorkspacePath(r.binding.path)) {
                JS.putStr(self.a, &ws, "action", "skipped_unmanaged_or_unsafe") catch {};
                JS.putBool(self.a, &ws, "exists", existed) catch {};
                var e = JS.obj();
                JS.putStr(self.a, &e, "id", r.id) catch {};
                JS.putStr(self.a, &e, "path", r.binding.path) catch {};
                JS.putStr(self.a, &e, "error", "refusing to delete unmanaged or unknown workspace path") catch {};
                failed.array.append(e) catch {};
                acted = true;
            } else {
                self.cleanupWorkspace(r);
                JS.putBool(self.a, &ws, "removed", existed and !fsutil.exists(self.io, r.binding.path)) catch {};
                if (r.binding.cleanup_error) |m| {
                    JS.putStr(self.a, &ws, "error", m) catch {};
                    var e = JS.obj();
                    JS.putStr(self.a, &e, "id", r.id) catch {};
                    JS.putStr(self.a, &e, "path", r.binding.path) catch {};
                    JS.putStr(self.a, &e, "error", m) catch {};
                    failed.array.append(e) catch {};
                } else JS.putStr(self.a, &ws, "action", "cleaned") catch {};
                acted = true;
                changed = true;
            }
            JS.put(self.a, &outcome, "workspace", ws) catch {};
            if (acted) {
                processed.array.append(outcome) catch {};
                self.emitLocked(r.id, r.parent_id, "agent_orphan_cleanup", outcome);
                if (changed) self.saveLocked() catch {};
            }
        }
        // Report unknown workspace directories without touching them.
        var unknown = JS.arr(self.a);
        const root = self.workspaceRoot();
        if (Io.Dir.cwd().openDir(self.io, root, .{ .iterate = true })) |d0| {
            var d = d0;
            defer d.close(self.io);
            var it = d.iterate();
            while (it.next(self.io) catch null) |e| {
                if (e.kind != .directory) continue;
                var known = false;
                for (self.records.items) |r| if (std.mem.eql(u8, r.id, e.name)) {
                    known = true;
                };
                if (!known) {
                    var u = JS.obj();
                    JS.putStr(self.a, &u, "name", self.a.dupe(u8, e.name) catch e.name) catch {};
                    JS.putStr(self.a, &u, "path", std.fs.path.join(self.a, &.{ root, e.name }) catch "") catch {};
                    JS.putStr(self.a, &u, "reason", "unknown directory; never deleted") catch {};
                    unknown.array.append(u) catch {};
                }
            }
        } else |_| {}
        var report = JS.obj();
        JS.putBool(self.a, &report, "ok", true) catch {};
        JS.put(self.a, &report, "processed", processed) catch {};
        JS.put(self.a, &report, "failed", failed) catch {};
        JS.put(self.a, &report, "unknown_directories", unknown) catch {};
        return report;
    }

    pub fn cleanupRecord(self: *Manager, id: []const u8) union(enum) { ok: J, err: []const u8 } {
        self.lock();
        defer self.unlock();
        const rec = self.findLocked(id) orelse return .{ .err = "agent not found" };
        if (!rec.status.terminal()) return .{ .err = "agent is still active; cancel it before cleanup" };
        if (rec.keep_workspace) return .{ .err = "agent workspace is kept by policy" };
        const existed = fsutil.exists(self.io, rec.binding.path);
        self.cleanupWorkspace(rec);
        var data = JS.obj();
        JS.putStr(self.a, &data, "id", rec.id) catch {};
        JS.putStr(self.a, &data, "path", rec.binding.path) catch {};
        JS.putBool(self.a, &data, "removed", existed and !fsutil.exists(self.io, rec.binding.path)) catch {};
        if (rec.binding.cleanup_error) |m| JS.putStr(self.a, &data, "error", m) catch {};
        self.emitLocked(rec.id, rec.parent_id, "agent_cleanup", data);
        self.saveLocked() catch {};
        if (rec.binding.cleanup_error) |m| return .{ .err = m };
        return .{ .ok = self.recordJLocked(rec) };
    }

    pub fn gc(self: *Manager, policy: GcPolicy) J {
        self.lock();
        defer self.unlock();
        var removed = JS.arr(self.a);
        var errors = JS.arr(self.a);
        var skipped = JS.arr(self.a);
        var unknown = JS.arr(self.a);
        var total_freed: u64 = 0;
        const now = core.now();
        var total_ws: u64 = 0;
        const root = self.workspaceRoot();
        if (Io.Dir.cwd().openDir(self.io, root, .{ .iterate = true })) |d0| {
            var d = d0;
            defer d.close(self.io);
            var it = d.iterate();
            while (it.next(self.io) catch null) |e| {
                if (e.kind != .directory) continue;
                total_ws += treeBytes(self.io, self.a, std.fs.path.join(self.a, &.{ root, e.name }) catch continue, 0);
            }
        } else |_| {}
        for (self.records.items) |r| {
            if (!r.status.terminal()) {
                var o = JS.obj();
                JS.putStr(self.a, &o, "id", r.id) catch {};
                JS.putStr(self.a, &o, "reason", "active") catch {};
                skipped.array.append(o) catch {};
                continue;
            }
            if (r.keep_workspace) {
                var o = JS.obj();
                JS.putStr(self.a, &o, "id", r.id) catch {};
                JS.putStr(self.a, &o, "reason", "keep_workspace") catch {};
                skipped.array.append(o) catch {};
                continue;
            }
            if (r.binding.cleaned) continue;
            var newer: usize = 0;
            for (self.records.items) |other| {
                if (other.updated > r.updated or (other.updated == r.updated and std.mem.lessThan(u8, other.id, r.id))) newer += 1;
            }
            if (newer < policy.keep_latest) {
                var o = JS.obj();
                JS.putStr(self.a, &o, "id", r.id) catch {};
                JS.putStr(self.a, &o, "reason", "within keep_latest") catch {};
                skipped.array.append(o) catch {};
                continue;
            }
            const age_days = (now - r.updated) / 86400.0;
            if (policy.retain_days > 0 and age_days < policy.retain_days and total_ws <= policy.max_bytes) {
                var o = JS.obj();
                JS.putStr(self.a, &o, "id", r.id) catch {};
                JS.putStr(self.a, &o, "reason", "within retention window") catch {};
                skipped.array.append(o) catch {};
                continue;
            }
            if (r.binding.mode == .shared_read_only) {
                if (!policy.dry_run) {
                    self.cleanupWorkspace(r);
                    self.saveLocked() catch {};
                }
                continue;
            }
            if (!r.binding.managed or !self.managedWorkspacePath(r.binding.path)) {
                var o = JS.obj();
                JS.putStr(self.a, &o, "id", r.id) catch {};
                JS.putStr(self.a, &o, "path", r.binding.path) catch {};
                JS.putStr(self.a, &o, "reason", "unmanaged or unknown path; never deleted") catch {};
                skipped.array.append(o) catch {};
                continue;
            }
            const existed = fsutil.exists(self.io, r.binding.path);
            const bytes = if (existed) treeBytes(self.io, self.a, r.binding.path, 0) else 0;
            if (policy.dry_run) {
                if (!existed) continue;
            } else {
                self.cleanupWorkspace(r);
                if (r.binding.cleanup_error) |m| {
                    var e = JS.obj();
                    JS.putStr(self.a, &e, "id", r.id) catch {};
                    JS.putStr(self.a, &e, "path", r.binding.path) catch {};
                    JS.putStr(self.a, &e, "error", m) catch {};
                    errors.array.append(e) catch {};
                    continue;
                }
                var data = JS.obj();
                JS.putStr(self.a, &data, "id", r.id) catch {};
                JS.putStr(self.a, &data, "path", r.binding.path) catch {};
                JS.putStr(self.a, &data, "mode", r.binding.mode.name()) catch {};
                JS.putBool(self.a, &data, "removed", existed and !fsutil.exists(self.io, r.binding.path)) catch {};
                self.emitLocked(r.id, r.parent_id, "agent_gc", data);
                self.saveLocked() catch {};
            }
            total_freed += bytes;
            total_ws -|= bytes;
            var o = JS.obj();
            JS.putStr(self.a, &o, "id", r.id) catch {};
            JS.putStr(self.a, &o, "path", r.binding.path) catch {};
            JS.putStr(self.a, &o, "mode", r.binding.mode.name()) catch {};
            JS.putInt(self.a, &o, "bytes", @intCast(bytes)) catch {};
            removed.array.append(o) catch {};
        }
        // Never delete unknown workspace directories; report them.
        if (Io.Dir.cwd().openDir(self.io, root, .{ .iterate = true })) |d0| {
            var d = d0;
            defer d.close(self.io);
            var it = d.iterate();
            while (it.next(self.io) catch null) |e| {
                if (e.kind != .directory) continue;
                var known = false;
                for (self.records.items) |r| if (std.mem.eql(u8, r.id, e.name)) {
                    known = true;
                };
                if (!known) {
                    var u = JS.obj();
                    JS.putStr(self.a, &u, "name", self.a.dupe(u8, e.name) catch e.name) catch {};
                    JS.putStr(self.a, &u, "path", std.fs.path.join(self.a, &.{ root, e.name }) catch "") catch {};
                    JS.putStr(self.a, &u, "reason", "unknown directory; never deleted") catch {};
                    unknown.array.append(u) catch {};
                }
            }
        } else |_| {}
        var o = JS.obj();
        JS.putBool(self.a, &o, "ok", true) catch {};
        JS.putBool(self.a, &o, "dry_run", policy.dry_run) catch {};
        JS.put(self.a, &o, "removed", removed) catch {};
        JS.put(self.a, &o, "skipped", skipped) catch {};
        JS.put(self.a, &o, "unknown_directories", unknown) catch {};
        JS.put(self.a, &o, "errors", errors) catch {};
        JS.putInt(self.a, &o, "bytes_freed", @intCast(total_freed)) catch {};
        JS.putInt(self.a, &o, "bytes_remaining", @intCast(total_ws)) catch {};
        var preserved = JS.arr(self.a);
        for ([_][]const u8{ "agents.json", "events.jsonl", "artifacts" }) |n| {
            const p = std.fs.path.join(self.a, &.{ self.state_dir, n }) catch continue;
            if (fsutil.exists(self.io, p)) preserved.array.append(JS.str(p)) catch {};
        }
        JS.put(self.a, &o, "preserved", preserved) catch {};
        return o;
    }

    pub fn listJ(self: *Manager) J {
        self.lock();
        defer self.unlock();
        var arr = JS.arr(self.a);
        for (self.records.items) |r| arr.array.append(self.recordJLocked(r)) catch {};
        return arr;
    }
};

fn definitionJ(a: Allocator, d: Definition) !J {
    var o = JS.obj();
    try JS.putStr(a, &o, "instructions", d.instructions);
    try JS.putStr(a, &o, "model", d.model);
    var tools = JS.arr(a);
    for (d.tools) |t| try tools.array.append(JS.str(t));
    try JS.put(a, &o, "tools", tools);
    try JS.putStr(a, &o, "permission", d.permission.name());
    try JS.putStr(a, &o, "workspace_mode", d.workspace_mode.name());
    try JS.put(a, &o, "budget", try budgetJ(a, d.budget));
    try JS.putInt(a, &o, "max_depth", @intCast(d.max_depth));
    try JS.putInt(a, &o, "max_children", @intCast(d.max_children));
    try JS.putBool(a, &o, "allow_spawn", d.allow_spawn);
    if (d.permissions != .null) try JS.put(a, &o, "permissions", d.permissions);
    return o;
}

fn budgetJ(a: Allocator, b: Budget) !J {
    var o = JS.obj();
    try JS.putInt(a, &o, "tokens", b.tokens);
    try JS.putFloat(a, &o, "cost_usd", b.cost_usd);
    try JS.putInt(a, &o, "turns", b.turns);
    try JS.putInt(a, &o, "tools", b.tools);
    return o;
}

fn usageJ(a: Allocator, u: Budget) !J {
    return budgetJ(a, u);
}

fn recordFromJ(a: Allocator, v: J) !*Record {
    if (v != .object) return error.InvalidState;
    const rec = try a.create(Record);
    const def_name = JS.string(v, "definition") orelse "default";
    var def = Definition{ .name = try a.dupe(u8, def_name) };
    if (JS.get(v, "definition_config")) |dv| {
        if (dv == .object) def = parseDefinition(a, def_name, Definition{}, dv) catch def;
    }
    const id = try a.dupe(u8, JS.string(v, "id") orelse "");
    var binding = Binding{
        .path = try a.dupe(u8, JS.strOf(JS.getPath(v, &.{ "workspace", "path" }) orelse .null) orelse ""),
        .source = try a.dupe(u8, JS.strOf(JS.getPath(v, &.{ "workspace", "source" }) orelse .null) orelse ""),
        .mode = WorkspaceMode.parse(JS.strOf(JS.getPath(v, &.{ "workspace", "mode" }) orelse .null) orelse "isolated_copy") orelse .isolated_copy,
        .read_only = JS.truthy(JS.getPath(v, &.{ "workspace", "read_only" }) orelse .null),
        .cleaned = JS.truthy(JS.getPath(v, &.{ "workspace", "cleaned" }) orelse .null),
        .files_copied = @intCast(@max(0, JS.intField(JS.getPath(v, &.{ "workspace", "files_copied" }) orelse .null, ""))),
        .managed = JS.truthy(JS.getPath(v, &.{ "workspace", "managed" }) orelse .null),
    };
    if (JS.getPath(v, &.{ "workspace", "cleanup_error" })) |e| {
        if (JS.strOf(e)) |s| binding.cleanup_error = try a.dupe(u8, s);
    }
    rec.* = .{
        .id = id,
        .parent_id = if (JS.string(v, "parent_id")) |s| try a.dupe(u8, s) else null,
        .root_id = if (JS.string(v, "root_id")) |s| try a.dupe(u8, s) else id,
        .def = def,
        .task = try a.dupe(u8, JS.string(v, "task") orelse ""),
        .status = Status.parse(JS.string(v, "status") orelse "interrupted") orelse .interrupted,
        .depth = @intCast(@max(0, JS.intField(v, "depth"))),
        .created = JS.numberField(v, "created") orelse core.now(),
        .updated = JS.numberField(v, "updated") orelse core.now(),
        .grant = parseBudget(JS.get(v, "grant") orelse .null, .{}),
        .used = parseBudget(JS.get(v, "used") orelse .null, .{}),
        .children_reserved = parseBudget(JS.get(v, "children_reserved") orelse .null, .{}),
        .binding = binding,
        .result_summary = if (JS.string(v, "result_summary")) |s| try a.dupe(u8, s) else null,
        .error_text = if (JS.string(v, "error")) |s| try a.dupe(u8, s) else null,
        .artifacts = JS.get(v, "artifacts") orelse .null,
        .session_dir = if (JS.string(v, "session_dir")) |s| try a.dupe(u8, s) else null,
        .keep_workspace = JS.truthy(JS.get(v, "keep_workspace") orelse .null),
        .cancel_requested = JS.truthy(JS.get(v, "cancel_requested") orelse .null),
        .detached = JS.truthy(JS.get(v, "detached") orelse .null),
        .interactive = JS.truthy(JS.get(v, "interactive") orelse .null),
        .admit_seq = @intCast(@max(0, JS.intField(v, "admit_seq"))),
        .ready_seq = @intCast(@max(0, JS.intField(v, "ready_seq"))),
        .settled = JS.truthy(JS.get(v, "settled") orelse .null),
        .owner_start_ticks = @intCast(@max(0, JS.intField(v, "owner_start_ticks"))),
        .resume_count = @intCast(@max(0, JS.intField(v, "resume_count"))),
    };
    if (JS.get(v, "children")) |cv| if (cv == .array) for (cv.array.items) |x| if (JS.strOf(x)) |s| try rec.children.append(a, try a.dupe(u8, s));
    if (JS.get(v, "inbox")) |mv| if (mv == .array) for (mv.array.items) |m| {
        if (m != .object) continue;
        try rec.inbox.append(a, .{
            .from = if (JS.string(m, "from")) |s| try a.dupe(u8, s) else null,
            .kind = try a.dupe(u8, JS.string(m, "kind") orelse "note"),
            .payload = JS.get(m, "payload") orelse .null,
            .ts = JS.numberField(m, "ts") orelse 0,
        });
    };
    return rec;
}

// ---- real session-backed executor --------------------------------------------------------------------------- //

const DelegateCtx = struct {
    mgr: *Manager,
    parent_id: []const u8,
};

fn delegateCallback(ctx: *anyopaque, def_name: []const u8, task: []const u8) ?[]const u8 {
    const dc: *DelegateCtx = @ptrCast(@alignCast(ctx));
    switch (dc.mgr.spawn(dc.parent_id, def_name, task, .{})) {
        .ok => |child_id| {
            const ex = realExecutor(dc.mgr);
            if (!dc.mgr.runToCompletion(child_id, ex, 100)) return null;
            const child = dc.mgr.find(child_id) orelse return null;
            if (child.status != .completed) return null;
            return child.result_summary orelse "completed";
        },
        .err => return null,
    }
}

pub fn realExecutor(mgr: *Manager) Executor {
    return .{ .ctx = @ptrCast(mgr), .run = realRun };
}

fn gateAcquire(ctx: *anyopaque) bool {
    const mgr: *Manager = @ptrCast(@alignCast(ctx));
    return mgr.acquireToolPermit();
}

fn gateRelease(ctx: *anyopaque) void {
    const mgr: *Manager = @ptrCast(@alignCast(ctx));
    mgr.releaseToolPermit();
}

fn realRun(ctx: *anyopaque, mgr: *Manager, id: []const u8) ExecResult {
    _ = ctx;
    const rec = mgr.find(id) orelse return .{ .outcome = .failed, .error_text = "agent record disappeared" };
    const def = rec.def;
    var overrides = JS.obj();
    JS.putStr(mgr.a, &overrides, "workdir", rec.binding.path) catch {};
    JS.putBool(mgr.a, &overrides, "project_instructions", false) catch {};
    JS.putBool(mgr.a, &overrides, "workspace_read_only", rec.binding.read_only) catch {};
    if (def.model.len != 0) JS.putStr(mgr.a, &overrides, "model", def.model) catch {};
    var allow = JS.arr(mgr.a);
    var needs_extended = false;
    var needs_mcp = false;
    for (def.tools) |t| {
        allow.array.append(JS.str(t)) catch {};
        if (tools_mod.isBuiltin(t) and !std.mem.eql(u8, t, "bash")) needs_extended = true;
        if (std.mem.startsWith(u8, t, "mcp__")) needs_mcp = true;
    }
    JS.put(mgr.a, &overrides, "tool_allowlist", allow) catch {};
    JS.putBool(mgr.a, &overrides, "extended_tools", needs_extended) catch {};
    JS.putBool(mgr.a, &overrides, "mcp_tools", needs_mcp) catch {};
    JS.putInt(mgr.a, &overrides, "max_turns", def.budget.turns) catch {};
    if (def.budget.cost_usd > 0) JS.putFloat(mgr.a, &overrides, "max_cost_usd", def.budget.cost_usd) catch {};
    if (rec.binding.read_only) JS.putStr(mgr.a, &overrides, "sandbox_profile", "read_only") catch {};
    JS.putBool(mgr.a, &overrides, "allow_spawn_agent", def.allow_spawn and rec.depth < mgr.maxChildDepth(id)) catch {};
    if (mgr.limits.tool_limit > 0) JS.putInt(mgr.a, &overrides, "parallel_read_limit", @intCast(@min(mgr.limits.tool_limit, 8))) catch {};
    const created = session.create(mgr.io, mgr.a, rec.binding.path, false, overrides, false) catch |e| return .{ .outcome = .failed, .error_text = std.fmt.allocPrint(mgr.a, "cannot create child session: {s}", .{@errorName(e)}) catch "session error" };
    const sdir = switch (created) {
        .ok => |d| d,
        .err => |m| return .{ .outcome = .failed, .error_text = m },
    };
    mgr.setSessionDir(id, sdir);
    // Append trusted role instructions to the child's prompt (never copied into parent messages).
    if (def.instructions.len != 0) {
        const ppath = std.fs.path.join(mgr.a, &.{ sdir, "prompt.md" }) catch "";
        const cur = fsutil.readFileNoLimit(mgr.io, mgr.a, ppath) orelse "";
        const next = std.fmt.allocPrint(mgr.a, "{s}\n\n## Agent role ({s})\n{s}\n", .{ cur, def.name, def.instructions }) catch cur;
        fsutil.writeFile(mgr.io, mgr.a, ppath, next, null) catch {};
    }
    var ag = agent_mod.Agent.init(mgr.io, mgr.a, sdir) catch |e| return .{ .outcome = .failed, .error_text = std.fmt.allocPrint(mgr.a, "cannot open child session: {s}", .{@errorName(e)}) catch "session error" };
    ag.log_to_stderr = false;
    ag.permission_agent_name = def.name;
    ag.tool_gate_ctx = @ptrCast(mgr);
    ag.tool_gate_acquire = gateAcquire;
    ag.tool_gate_release = gateRelease;
    if (rec.policy.layers.len != 0) {
        ag.permission_extra = rec.policy;
    } else {
        // Recovered/older records have no in-memory policy snapshot: enforce the definition
        // allowlist/read-only policy and manager base again rather than assuming unrestricted.
        const dp = permissions.policyForDefinition(mgr.a, def.permissions, def.tools, def.permission == .read_only) catch permissions.Policy.denyAll(mgr.a) catch permissions.Policy.empty();
        ag.permission_extra = permissions.Policy.intersect(mgr.a, mgr.base_policy, dp) catch dp;
    }
    const dctx = mgr.a.create(DelegateCtx) catch null;
    if (dctx) |dc| {
        dc.* = .{ .mgr = mgr, .parent_id = id };
        ag.delegate_ctx = @ptrCast(dc);
        ag.delegate_fn = delegateCallback;
    }
    switch (ag.start()) {
        .err => |m| return .{ .outcome = .failed, .error_text = m },
        .ok => {},
    }
    const ctx_block = session.contextBlock(mgr.io, mgr.a, rec.binding.path, false) catch "";
    const task_text = std.fmt.allocPrint(mgr.a, "{s}{s}", .{ ctx_block, rec.task }) catch rec.task;
    const res = ag.submit(task_text);
    const tokens: i64 = JS.intField(ag.meta, "input_tokens") + JS.intField(ag.meta, "output_tokens");
    const usage = Usage{
        .tokens = tokens,
        .cost_usd = JS.numberField(ag.meta, "cost_usd") orelse 0.0,
        .turns = JS.intField(ag.meta, "turn"),
        .tools = JS.intField(ag.meta, "tool_calls"),
    };
    var arts = JS.obj();
    JS.putStr(mgr.a, &arts, "session_dir", sdir) catch {};
    JS.put(mgr.a, &arts, "usage", usageJ(mgr.a, .{ .tokens = usage.tokens, .cost_usd = usage.cost_usd, .turns = usage.turns, .tools = usage.tools }) catch JS.obj()) catch {};
    switch (res) {
        .ok => |o| {
            const done = std.mem.eql(u8, o.status, "replied") or std.mem.eql(u8, o.status, "done");
            return .{
                .outcome = if (done) .completed else .failed,
                .summary = providers.utf8Take(o.summary, 4000),
                .error_text = if (done) null else o.summary,
                .usage = usage,
                .artifacts = arts,
            };
        },
        .stop => |st| switch (st) {
            .cancelled => return .{ .outcome = .canceled, .summary = "canceled", .usage = usage, .artifacts = arts },
            .need_login => |m| return .{ .outcome = .failed, .error_text = m, .usage = usage, .artifacts = arts },
            .model => |err| return .{ .outcome = .failed, .error_text = providers.utf8Take(err.body, 2000), .usage = usage, .artifacts = arts },
        },
    }
}

// ---- tests --------------------------------------------------------------------------------------------------- //

const FakeCtx = struct {
    mutex: std.Io.Mutex = .init,
    runs: usize = 0,
    per_agent: usize = 1,
    wait_first: bool = false,
    counts: std.StringHashMapUnmanaged(usize) = .empty,
    cancel_self_parent: bool = false,
    charge_tokens: i64 = 10,
};

fn fakeRun(ctx: *anyopaque, mgr: *Manager, id: []const u8) ExecResult {
    const fc: *FakeCtx = @ptrCast(@alignCast(ctx));
    var attempt: usize = 0;
    fc.mutex.lockUncancelable(mgr.io);
    fc.runs += 1;
    const gop = fc.counts.getOrPut(mgr.a, id) catch {
        fc.mutex.unlock(mgr.io);
        return .{ .outcome = .failed, .error_text = "oom" };
    };
    if (!gop.found_existing) gop.value_ptr.* = 0;
    gop.value_ptr.* += 1;
    attempt = gop.value_ptr.*;
    fc.mutex.unlock(mgr.io);
    if (fc.cancel_self_parent) {
        if (mgr.childCount(id) > 0) _ = mgr.cancel(id);
    }
    if (fc.wait_first and attempt == 1) return .{ .outcome = .wait };
    return .{
        .outcome = .completed,
        .summary = std.fmt.allocPrint(mgr.a, "done {s}", .{id}) catch "done",
        .usage = .{ .tokens = fc.charge_tokens, .cost_usd = 0.01, .turns = 1, .tools = 1 },
    };
}

test "definitions, budgets, isolation, rollup, mailbox and cleanup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const base = "/tmp/tokencode-agents-base";
    const state = "/tmp/tokencode-agents-state";
    fsutil.removeTree(io, base);
    fsutil.removeTree(io, state);
    fsutil.makePath(io, base);
    defer fsutil.removeTree(io, base);
    defer fsutil.removeTree(io, state);
    fsutil.writeFile(io, a, std.fs.path.join(a, &.{ base, "project.txt" }) catch "", "base content\n", null) catch {};
    const reg = try DefinitionRegistry.builtin(a);
    var mgr = try Manager.init(io, a, state, base, reg, .{ .max_agents = 16 }, .{ .tokens = 500, .cost_usd = 5.0, .turns = 20, .tools = 100 });
    const root_budget = Budget{ .tokens = 200, .cost_usd = 2.0, .turns = 10, .tools = 50 };
    const rid = switch (mgr.spawn(null, "coder", "root task", .{ .budget = root_budget })) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    const cbudget = Budget{ .tokens = 60, .cost_usd = 0.5, .turns = 4, .tools = 20 };
    const cid = switch (mgr.spawn(rid, "default", "child task", .{ .budget = cbudget })) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    var fc = FakeCtx{ .charge_tokens = 10 };
    const ex = Executor{ .ctx = @ptrCast(&fc), .run = fakeRun };
    _ = mgr.drain(ex, 100);
    const r = mgr.find(rid).?;
    const c = mgr.find(cid).?;
    try std.testing.expectEqual(Status.completed, r.status);
    try std.testing.expectEqual(Status.completed, c.status);
    try std.testing.expectEqual(@as(i64, 20), r.used.tokens);
    try std.testing.expectEqual(@as(i64, 20), mgr.total_spent.tokens);
    try std.testing.expectEqual(@as(i64, 0), mgr.root_reserved.tokens);
    try std.testing.expectEqual(@as(i64, 0), r.children_reserved.tokens);
    try std.testing.expect(c.binding.cleaned);
    try std.testing.expect(fsutil.exists(io, std.fs.path.join(a, &.{ base, "project.txt" }) catch ""));
    try std.testing.expect(r.inbox.items.len >= 1);
    const msgs = mgr.takeMessages(rid);
    try std.testing.expect(msgs.len >= 1);
    try std.testing.expectEqualStrings("result", msgs[0].kind);
    try std.testing.expect(!fsutil.exists(io, c.binding.path));
}

test "capability escalation, caps, depth and budget rejection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const base = "/tmp/tokencode-agents-base2";
    const state = "/tmp/tokencode-agents-state2";
    fsutil.removeTree(io, base);
    fsutil.removeTree(io, state);
    fsutil.makePath(io, base);
    defer fsutil.removeTree(io, base);
    defer fsutil.removeTree(io, state);
    fsutil.writeFile(io, a, std.fs.path.join(a, &.{ base, "x" }) catch "", "x", null) catch {};
    const reg = try DefinitionRegistry.builtin(a);
    var mgr = try Manager.init(io, a, state, base, reg, .{ .max_agents = 2, .max_depth = 2, .max_children = 1 }, .{ .tokens = 1000, .cost_usd = 10, .turns = 20, .tools = 100 });
    const parent_def = Definition{ .name = "reader", .tools = &READ_TOOLS, .permission = .read_only, .workspace_mode = .shared_read_only, .max_depth = 2, .max_children = 2, .allow_spawn = true, .budget = .{ .tokens = 100, .cost_usd = 1, .turns = 5, .tools = 10 } };
    const pid = switch (mgr.spawnCustom(null, parent_def, "parent", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    // Escalating permission/tools from a read-only parent is rejected.
    switch (mgr.spawnCustom(pid, Definition{ .name = "bad", .permission = .workspace_write, .workspace_mode = .isolated_copy }, "bad", .{})) {
        .ok => return error.TestUnexpectedResult,
        .err => {},
    }
    // Budget above parent available is rejected.
    switch (mgr.spawnCustom(pid, Definition{ .name = "reader2", .tools = &READ_TOOLS, .permission = .read_only, .workspace_mode = .shared_read_only, .budget = .{ .tokens = 5000, .cost_usd = 1, .turns = 1, .tools = 1 } }, "big", .{})) {
        .ok => return error.TestUnexpectedResult,
        .err => {},
    }
    // Depth 1 child allowed, then global max_agents=2 stops another.
    const child_def = Definition{ .name = "reader3", .tools = &READ_TOOLS, .permission = .read_only, .workspace_mode = .shared_read_only, .budget = .{ .tokens = 10, .cost_usd = 0.1, .turns = 1, .tools = 2 } };
    _ = switch (mgr.spawnCustom(pid, child_def, "ok child", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    switch (mgr.spawnCustom(pid, child_def, "over cap", .{})) {
        .ok => return error.TestUnexpectedResult,
        .err => {},
    }
    _ = mgr.cancel(pid);
    var fc0 = FakeCtx{};
    _ = mgr.drain(Executor{ .ctx = @ptrCast(&fc0), .run = fakeRun }, 50);
}

test "write leases, mailbox bounds, cancellation cascade, scheduler waits and recovery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const base = "/tmp/tokencode-agents-base3";
    const state = "/tmp/tokencode-agents-state3";
    fsutil.removeTree(io, base);
    fsutil.removeTree(io, state);
    fsutil.makePath(io, base);
    defer fsutil.removeTree(io, base);
    defer fsutil.removeTree(io, state);
    fsutil.writeFile(io, a, std.fs.path.join(a, &.{ base, "a" }) catch "", "a", null) catch {};
    const reg = try DefinitionRegistry.builtin(a);
    const limits = Limits{ .max_agents = 64, .max_depth = 3, .max_children = 8 };
    var mgr = try Manager.init(io, a, state, base, reg, limits, .{ .tokens = 100_000, .cost_usd = 100, .turns = 1000, .tools = 1000 });
    // Same write workspace override is exclusive.
    const shared_dest = "/tmp/tokencode-agents-sharedwrite";
    fsutil.removeTree(io, shared_dest);
    fsutil.makePath(io, shared_dest);
    defer fsutil.removeTree(io, shared_dest);
    const b = Budget{ .tokens = 100, .cost_usd = 1, .turns = 5, .tools = 10 };
    const w1 = switch (mgr.spawnCustom(null, Definition{ .name = "w", .workspace_mode = .isolated_copy, .permission = .workspace_write }, "write", .{ .budget = b, .workspace_override = shared_dest, .keep_workspace = true })) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    switch (mgr.spawnCustom(null, Definition{ .name = "w2", .workspace_mode = .isolated_copy, .permission = .workspace_write }, "write2", .{ .budget = b, .workspace_override = shared_dest, .keep_workspace = true })) {
        .ok => return error.TestUnexpectedResult,
        .err => {},
    }
    // Mailbox: sibling communication rejected; parent-child allowed.
    const pdef = Definition{ .name = "planner", .tools = &READ_TOOLS, .permission = .read_only, .workspace_mode = .shared_read_only, .max_depth = 3, .max_children = 8, .allow_spawn = true, .budget = .{ .tokens = 1000, .cost_usd = 10, .turns = 20, .tools = 100 } };
    const p = switch (mgr.spawnCustom(null, pdef, "parent", .{ .budget = .{ .tokens = 2000, .cost_usd = 20, .turns = 20, .tools = 100 } })) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    const c1 = switch (mgr.spawnCustom(p, Definition{ .name = "r1", .tools = &READ_TOOLS, .permission = .read_only, .workspace_mode = .shared_read_only, .budget = .{ .tokens = 10, .cost_usd = 0.1, .turns = 1, .tools = 2 } }, "c1", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    const c2 = switch (mgr.spawnCustom(p, Definition{ .name = "r2", .tools = &READ_TOOLS, .permission = .read_only, .workspace_mode = .shared_read_only, .budget = .{ .tokens = 10, .cost_usd = 0.1, .turns = 1, .tools = 2 } }, "c2", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expect(!mgr.sendMessage(c1, c2, "note", JS.obj()));
    try std.testing.expect(mgr.sendMessage(c1, p, "question", JS.obj()));
    // Cancellation cascade marks all descendants canceled and releases leases.
    var fc = FakeCtx{ .cancel_self_parent = true };
    _ = mgr.step(p, Executor{ .ctx = @ptrCast(&fc), .run = fakeRun });
    try std.testing.expectEqual(Status.canceled, mgr.find(p).?.status);
    try std.testing.expectEqual(Status.canceled, mgr.find(c1).?.status);
    try std.testing.expectEqual(Status.canceled, mgr.find(c2).?.status);
    _ = mgr.cancel(w1);
    // Scheduler with wait/requeue for many logical agents (no per-agent threads).
    var fc2 = FakeCtx{ .wait_first = true, .charge_tokens = 1 };
    for (0..40) |i| {
        const id = switch (mgr.spawnCustom(null, Definition{ .name = "loop", .workspace_mode = .isolated_copy, .budget = .{ .tokens = 100, .cost_usd = 1, .turns = 4, .tools = 10 } }, std.fmt.allocPrint(a, "task {d}", .{i}) catch "task", .{})) {
            .ok => |x| x,
            .err => return error.TestUnexpectedResult,
        };
        _ = id;
    }
    _ = mgr.drain(Executor{ .ctx = @ptrCast(&fc2), .run = fakeRun }, 5000);
    for (mgr.records.items) |r| {
        if (std.mem.eql(u8, r.def.name, "loop")) try std.testing.expectEqual(Status.completed, r.status);
    }
    // Persistence: unfinished record recovers as interrupted and never auto-runs.
    try mgr.save();
    var mgr2 = try Manager.load(io, a, state, base, reg, limits, .{ .tokens = 100_000, .cost_usd = 100, .turns = 1000, .tools = 1000 });
    try std.testing.expect(mgr2.records.items.len == mgr.records.items.len);
    try std.testing.expect(mgr2.records.items.len > 0);
    _ = mgr2.orphanReport();
}

fn bumpAtomicMax(v: *std.atomic.Value(usize), want: usize) void {
    var cur = v.load(.monotonic);
    while (want > cur) {
        if (v.cmpxchgWeak(cur, want, .monotonic, .monotonic)) |old| cur = old else break;
    }
}

const DelayExecCtx = struct {
    io: Io,
    mutex: std.Io.Mutex = .init,
    active: usize = 0,
    max_active: usize = 0,
    total: usize = 0,
    delay_ms: u64 = 12,
};

fn delayExecRun(ctx: *anyopaque, mgr: *Manager, id: []const u8) ExecResult {
    _ = id;
    const dc: *DelayExecCtx = @ptrCast(@alignCast(ctx));
    dc.mutex.lockUncancelable(dc.io);
    dc.active += 1;
    dc.total += 1;
    dc.max_active = @max(dc.max_active, dc.active);
    dc.mutex.unlock(dc.io);
    dc.io.sleep(.fromMilliseconds(@intCast(dc.delay_ms)), .awake) catch {};
    dc.mutex.lockUncancelable(dc.io);
    dc.active -= 1;
    dc.mutex.unlock(dc.io);
    _ = mgr;
    return .{ .outcome = .completed, .summary = "ok", .usage = .{ .tokens = 1, .cost_usd = 0.0, .turns = 1, .tools = 1 } };
}

test "agent scheduler bounds concurrency, provider cap, waits, cancellation and tool permits" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = "/tmp/tokencode-agents-conc-base";
    const state = "/tmp/tokencode-agents-conc-state";
    fsutil.removeTree(io, base);
    fsutil.removeTree(io, state);
    fsutil.makePath(io, base);
    defer fsutil.removeTree(io, base);
    defer fsutil.removeTree(io, state);
    fsutil.writeFile(io, a, std.fs.path.join(a, &.{ base, "f.txt" }) catch "", "x\n", null) catch {};
    const reg = try DefinitionRegistry.builtin(a);
    var mgr = try Manager.init(io, a, state, base, reg, .{
        .max_agents = 64,
        .max_depth = 1,
        .max_children = 0,
        .max_active = 3,
        .provider_limit = 2,
        .tool_limit = 2,
        .interactive_reserved = 1,
    }, .{ .tokens = 100_000, .cost_usd = 100, .turns = 1000, .tools = 1000 });
    const def = Definition{
        .name = "batch",
        .tools = &READ_TOOLS,
        .permission = .read_only,
        .workspace_mode = .shared_read_only,
        .budget = .{ .tokens = 10, .cost_usd = 0.1, .turns = 1, .tools = 1 },
    };
    for (0..8) |i| {
        switch (mgr.spawnCustom(null, def, std.fmt.allocPrint(a, "job {d}", .{i}) catch "job", .{})) {
            .ok => {},
            .err => return error.TestUnexpectedResult,
        }
    }
    var dc = DelayExecCtx{ .io = io };
    _ = mgr.drain(.{ .ctx = @ptrCast(&dc), .run = delayExecRun }, 200);
    try std.testing.expectEqual(@as(usize, 8), dc.total);
    try std.testing.expectEqual(@as(usize, 2), dc.max_active); // provider_limit=2 < max_active=3

    // Raising the provider cap makes max_active the binding limit.
    mgr.limits.provider_limit = 8;
    mgr.limits.max_active = 2;
    mgr.limits.interactive_reserved = 0;
    dc.max_active = 0;
    dc.total = 0;
    for (0..6) |i| {
        switch (mgr.spawnCustom(null, def, std.fmt.allocPrint(a, "job2 {d}", .{i}) catch "job", .{})) {
            .ok => {},
            .err => return error.TestUnexpectedResult,
        }
    }
    _ = mgr.drain(.{ .ctx = @ptrCast(&dc), .run = delayExecRun }, 200);
    try std.testing.expectEqual(@as(usize, 6), dc.total);
    try std.testing.expectEqual(@as(usize, 2), dc.max_active);
    for (mgr.records.items) |r| try std.testing.expectEqual(Status.completed, r.status);

    // Global tool permits are bounded and released in FIFO wait order.
    const ToolGate = struct {
        mgr: *Manager,
        io: Io,
        mutex: Io.Mutex = .init,
        active: usize = 0,
        max_active: usize = 0,
        acquired: usize = 0,
        fn run(self: *@This()) void {
            if (!self.mgr.acquireToolPermit()) return;
            self.mutex.lockUncancelable(self.io);
            self.active += 1;
            self.acquired += 1;
            self.max_active = @max(self.max_active, self.active);
            self.mutex.unlock(self.io);
            self.io.sleep(.fromMilliseconds(8), .awake) catch {};
            self.mutex.lockUncancelable(self.io);
            self.active -= 1;
            self.mutex.unlock(self.io);
            self.mgr.releaseToolPermit();
        }
    };
    var gate = ToolGate{ .mgr = &mgr, .io = io };
    var gate_threads: [6]std.Thread = undefined;
    for (&gate_threads) |*t| t.* = try std.Thread.spawn(.{}, ToolGate.run, .{&gate});
    for (gate_threads) |t| t.join();
    try std.testing.expectEqual(@as(usize, 6), gate.acquired);
    try std.testing.expectEqual(@as(usize, 2), gate.max_active);

    // Waiting (`.wait`) agents release their worker permit and requeue behind other work.
    const WaitCtx = struct {
        io: Io,
        attempts: std.StringHashMapUnmanaged(usize) = .empty,
        order: [8][]const u8 = undefined,
        order_len: usize = 0,
        first: []const u8 = "",
        fn run(ctx: *anyopaque, mgr2: *Manager, id: []const u8) ExecResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const gop = self.attempts.getOrPut(mgr2.a, id) catch return .{ .outcome = .failed };
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
            if (self.order_len < self.order.len) {
                self.order[self.order_len] = id;
                self.order_len += 1;
            }
            if (std.mem.eql(u8, id, self.first) and gop.value_ptr.* == 1) {
                _ = self.io;
                return .{ .outcome = .wait };
            }
            return .{ .outcome = .completed, .summary = "ok" };
        }
    };
    var wait_mgr = try Manager.init(io, a, "/tmp/tokencode-agents-conc-wait-state", base, reg, .{
        .max_agents = 4,
        .max_active = 1,
        .provider_limit = 1,
        .interactive_reserved = 0,
    }, .{ .tokens = 10_000, .cost_usd = 10, .turns = 100, .tools = 100 });
    defer fsutil.removeTree(io, "/tmp/tokencode-agents-conc-wait-state");
    fsutil.removeTree(io, "/tmp/tokencode-agents-conc-wait-state");
    const w1 = switch (wait_mgr.spawnCustom(null, def, "wait1", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    const w2 = switch (wait_mgr.spawnCustom(null, def, "wait2", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    var wc = WaitCtx{ .io = io, .first = w1 };
    _ = wait_mgr.drain(.{ .ctx = @ptrCast(&wc), .run = WaitCtx.run }, 50);
    try std.testing.expectEqual(Status.completed, wait_mgr.find(w1).?.status);
    try std.testing.expectEqual(Status.completed, wait_mgr.find(w2).?.status);
    try std.testing.expectEqual(@as(usize, 3), wc.order_len);
    try std.testing.expect(std.mem.eql(u8, wc.order[0], w1));
    try std.testing.expect(std.mem.eql(u8, wc.order[1], w2));
    try std.testing.expect(std.mem.eql(u8, wc.order[2], w1));
    try std.testing.expectEqual(@as(usize, 2), wc.attempts.get(w1).?);
    try std.testing.expectEqual(@as(usize, 1), wc.attempts.get(w2).?);

    // Cancellation while an agent is running is finalized deterministically after it returns.
    const CancelCtx = struct {
        io: Io,
        target: []const u8 = "",
        started: std.atomic.Value(bool) = .init(false),
        fn run(ctx: *anyopaque, mgr2: *Manager, id: []const u8) ExecResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!std.mem.eql(u8, id, self.target)) return .{ .outcome = .completed, .summary = "other" };
            self.started.store(true, .release);
            var i: usize = 0;
            while (i < 500) : (i += 1) {
                if (mgr2.cancelRequested(id) or core.requested()) break;
                self.io.sleep(.fromMilliseconds(2), .awake) catch {};
            }
            return .{ .outcome = .completed, .summary = "should become canceled" };
        }
    };
    const c1 = switch (wait_mgr.spawnCustom(null, def, "cancel-me", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    const c2 = switch (wait_mgr.spawnCustom(null, def, "keep-going", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    var cc = CancelCtx{ .io = io, .target = c1 };
    const DrainThread = struct {
        fn run(m: *Manager, ex: Executor) void {
            _ = m.drain(ex, 200);
        }
    };
    var drain_thread = try std.Thread.spawn(.{}, DrainThread.run, .{ &wait_mgr, Executor{ .ctx = @ptrCast(&cc), .run = CancelCtx.run } });
    var spin: usize = 0;
    while (!cc.started.load(.acquire) and spin < 500) : (spin += 1) io.sleep(.fromMilliseconds(1), .awake) catch {};
    try std.testing.expect(cc.started.load(.acquire));
    _ = wait_mgr.cancel(c1);
    drain_thread.join();
    try std.testing.expectEqual(Status.canceled, wait_mgr.find(c1).?.status);
    try std.testing.expectEqual(Status.completed, wait_mgr.find(c2).?.status);
}

test "agent scheduler fairness across roots and reserved interactive capacity under fan-out" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = "/tmp/tokencode-agents-fair-base";
    fsutil.removeTree(io, base);
    fsutil.makePath(io, base);
    defer fsutil.removeTree(io, base);
    fsutil.writeFile(io, a, std.fs.path.join(a, &.{ base, "x.txt" }) catch "", "x\n", null) catch {};
    const reg = try DefinitionRegistry.builtin(a);
    const read_def = Definition{
        .name = "reader",
        .tools = &READ_TOOLS,
        .permission = .read_only,
        .workspace_mode = .shared_read_only,
        .budget = .{ .tokens = 50, .cost_usd = 0.1, .turns = 1, .tools = 2 },
    };
    const parent_def = Definition{
        .name = "parent",
        .tools = &READ_TOOLS,
        .permission = .workspace_write,
        .workspace_mode = .isolated_copy,
        .allow_spawn = true,
        .max_depth = 2,
        .max_children = 2,
        .budget = .{ .tokens = 100, .cost_usd = 1.0, .turns = 2, .tools = 10 },
    };

    // Deterministic round-robin service across independent roots (max_active=1).
    const state1 = "/tmp/tokencode-agents-fair-state1";
    fsutil.removeTree(io, state1);
    defer fsutil.removeTree(io, state1);
    var fair = try Manager.init(io, a, state1, base, reg, .{
        .max_agents = 16,
        .max_depth = 3,
        .max_children = 4,
        .max_active = 1,
        .provider_limit = 1,
        .interactive_reserved = 0,
    }, .{ .tokens = 100_000, .cost_usd = 100, .turns = 1000, .tools = 1000 });
    const pa = switch (fair.spawnCustom(null, parent_def, "parent A", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    const ca = switch (fair.spawnCustom(pa, read_def, "child A", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    const pb = switch (fair.spawnCustom(null, parent_def, "parent B", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    const cb = switch (fair.spawnCustom(pb, read_def, "child B", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    const OrderCtx = struct {
        order: [8][]const u8 = undefined,
        len: usize = 0,
        fn run(ctx: *anyopaque, mgr: *Manager, id: []const u8) ExecResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = mgr;
            if (self.len < self.order.len) {
                self.order[self.len] = id;
                self.len += 1;
            }
            return .{ .outcome = .completed, .summary = "ok" };
        }
    };
    var oc = OrderCtx{};
    _ = fair.drain(.{ .ctx = @ptrCast(&oc), .run = OrderCtx.run }, 20);
    try std.testing.expectEqual(@as(usize, 4), oc.len);
    try std.testing.expect(std.mem.eql(u8, oc.order[0], ca));
    try std.testing.expect(std.mem.eql(u8, oc.order[1], cb));
    try std.testing.expect(std.mem.eql(u8, oc.order[2], pa));
    try std.testing.expect(std.mem.eql(u8, oc.order[3], pb));

    // 64-agent batch fan-out with 8 worker slots: batch is capped at 7 to reserve one slot for an
    // interactive agent that arrives mid-run and starts before the batch drains.
    const state2 = "/tmp/tokencode-agents-fair-state2";
    fsutil.removeTree(io, state2);
    defer fsutil.removeTree(io, state2);
    var mgr = try Manager.init(io, a, state2, base, reg, .{
        .max_agents = 80,
        .max_depth = 1,
        .max_children = 0,
        .max_active = 8,
        .provider_limit = 8,
        .tool_limit = 8,
        .interactive_reserved = 1,
    }, .{ .tokens = 1_000_000, .cost_usd = 1000, .turns = 100_000, .tools = 100_000 });
    for (0..64) |i| {
        switch (mgr.spawnCustom(null, read_def, std.fmt.allocPrint(a, "batch {d}", .{i}) catch "batch", .{})) {
            .ok => {},
            .err => return error.TestUnexpectedResult,
        }
    }
    const FanCtx = struct {
        io: Io,
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        release_batch: bool = false,
        batch_started: std.atomic.Value(usize) = .init(0),
        batch_done: std.atomic.Value(usize) = .init(0),
        interactive_started: std.atomic.Value(bool) = .init(false),
        interactive_at_batch_done: std.atomic.Value(usize) = .init(999),
        active: usize = 0,
        max_active: usize = 0,
        batch_active: usize = 0,
        max_batch_active: usize = 0,
        fn run(ctx: *anyopaque, mgr2: *Manager, id: []const u8) ExecResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const inter = mgr2.isInteractive(id);
            self.mutex.lockUncancelable(self.io);
            self.active += 1;
            if (self.active > self.max_active) self.max_active = self.active;
            if (!inter) {
                self.batch_active += 1;
                if (self.batch_active > self.max_batch_active) self.max_batch_active = self.batch_active;
                _ = self.batch_started.fetchAdd(1, .acq_rel);
                while (!self.release_batch) self.cond.waitUncancelable(self.io, &self.mutex);
            } else {
                self.interactive_started.store(true, .release);
                _ = self.interactive_at_batch_done.cmpxchgStrong(999, self.batch_done.load(.acquire), .release, .monotonic);
            }
            self.mutex.unlock(self.io);
            self.mutex.lockUncancelable(self.io);
            self.active -= 1;
            if (!inter) self.batch_active -= 1;
            self.mutex.unlock(self.io);
            if (!inter) _ = self.batch_done.fetchAdd(1, .release);
            return .{ .outcome = .completed, .summary = "ok" };
        }
    };
    var fan = FanCtx{ .io = io };
    const DrainThread = struct {
        fn run(m: *Manager, ex: Executor) void {
            _ = m.drain(ex, 10_000);
        }
    };
    var drain_thread = try std.Thread.spawn(.{}, DrainThread.run, .{ &mgr, Executor{ .ctx = @ptrCast(&fan), .run = FanCtx.run } });
    var spun: usize = 0;
    while (fan.batch_started.load(.acquire) < 7 and spun < 1000) : (spun += 1) io.sleep(.fromMilliseconds(1), .awake) catch {};
    try std.testing.expectEqual(@as(usize, 7), fan.batch_started.load(.acquire));
    switch (mgr.spawnCustom(null, read_def, "interactive request", .{ .interactive = true })) {
        .ok => {},
        .err => return error.TestUnexpectedResult,
    }
    spun = 0;
    while (!fan.interactive_started.load(.acquire) and spun < 1000) : (spun += 1) io.sleep(.fromMilliseconds(1), .awake) catch {};
    try std.testing.expect(fan.interactive_started.load(.acquire));
    fan.mutex.lockUncancelable(io);
    fan.release_batch = true;
    fan.cond.broadcast(io);
    fan.mutex.unlock(io);
    drain_thread.join();
    try std.testing.expectEqual(@as(usize, 0), fan.interactive_at_batch_done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 64), fan.batch_done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 7), fan.max_batch_active);
    try std.testing.expectEqual(@as(usize, 8), fan.max_active);
    var completed: usize = 0;
    for (mgr.records.items) |r| {
        if (r.status == .completed) completed += 1;
    }
    try std.testing.expectEqual(@as(usize, 65), completed);
}

test "agent resume policy, recovery reservation reconciliation and orphan cleanup audit" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = "/tmp/tokencode-agents-resume-base";
    const state = "/tmp/tokencode-agents-resume-state";
    fsutil.removeTree(io, base);
    fsutil.removeTree(io, state);
    fsutil.makePath(io, base);
    defer fsutil.removeTree(io, base);
    defer fsutil.removeTree(io, state);
    try fsutil.writeFile(io, a, std.fs.path.join(a, &.{ base, "f.txt" }) catch "", "x\n", null);
    const reg = try DefinitionRegistry.builtin(a);
    var mgr = try Manager.init(io, a, state, base, reg, .{}, .{ .tokens = 10_000, .cost_usd = 10, .turns = 100, .tools = 1000 });
    const parent_def = Definition{
        .name = "parent",
        .tools = &READ_TOOLS,
        .permission = .workspace_write,
        .workspace_mode = .isolated_copy,
        .allow_spawn = true,
        .max_depth = 2,
        .max_children = 2,
        .budget = .{ .tokens = 100, .cost_usd = 1.0, .turns = 4, .tools = 20 },
    };
    const child_def = Definition{
        .name = "child",
        .tools = &READ_TOOLS,
        .permission = .workspace_write,
        .workspace_mode = .isolated_copy,
        .budget = .{ .tokens = 40, .cost_usd = 0.4, .turns = 2, .tools = 8 },
    };
    const root_id = switch (mgr.spawnCustom(null, parent_def, "root", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    const child_id = switch (mgr.spawnCustom(root_id, child_def, "child", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    try mgr.save();
    // Recovery marks interrupted and settles reservations without executing anything.
    var mgr2 = try Manager.load(io, a, state, base, reg, .{}, .{ .tokens = 10_000, .cost_usd = 10, .turns = 100, .tools = 1000 });
    const r2 = mgr2.find(root_id).?;
    const c2 = mgr2.find(child_id).?;
    try std.testing.expectEqual(Status.interrupted, r2.status);
    try std.testing.expectEqual(Status.interrupted, c2.status);
    try std.testing.expect(r2.settled and c2.settled);
    try std.testing.expectEqual(@as(i64, 0), mgr2.root_reserved.tokens);
    try std.testing.expectEqual(@as(i64, 0), r2.children_reserved.tokens);
    var fc = FakeCtx{};
    const ex = Executor{ .ctx = @ptrCast(&fc), .run = fakeRun };
    try std.testing.expectEqual(@as(usize, 0), mgr2.drain(ex, 20));
    switch (mgr2.resumeWithPolicy(root_id, .never)) {
        .ok => return error.TestUnexpectedResult,
        .err => |m| try std.testing.expect(std.mem.indexOf(u8, m, "policy is never") != null),
    }
    // Interrupted children are never auto-executed.
    switch (mgr2.resumeWithPolicy(child_id, .retry_interrupted)) {
        .ok => return error.TestUnexpectedResult,
        .err => |m| try std.testing.expect(std.mem.indexOf(u8, m, "never auto-executed") != null),
    }
    // Orphan cleanup removes managed workspaces and records an audit event.
    const cleanup = mgr2.cleanupOrphans();
    try std.testing.expect(JS.get(cleanup, "processed").?.array.items.len >= 2);
    try std.testing.expect(JS.get(cleanup, "failed").?.array.items.len == 0);
    try std.testing.expect(r2.binding.cleaned and c2.binding.cleaned);
    try std.testing.expect(!fsutil.exists(io, r2.binding.path));
    try std.testing.expect(!fsutil.exists(io, c2.binding.path));
    // Explicit root resume is allowed after cleanup; interrupted child stays terminal.
    switch (mgr2.resumeWithPolicy(root_id, .retry_interrupted)) {
        .ok => {},
        .err => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(Status.admitted, r2.status);
    try std.testing.expectEqual(@as(usize, 1), r2.resume_count);
    try std.testing.expectEqual(Status.interrupted, c2.status);
    try std.testing.expectEqual(@as(usize, 1), mgr2.drain(ex, 20)); // only resumed root may execute
    try std.testing.expectEqual(Status.completed, r2.status);
    try std.testing.expectEqual(Status.interrupted, c2.status);
    // Stale owner process identity is cleaned up and reported.
    var child_proc = try std.process.spawn(io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const proc_pid: i64 = @intCast(child_proc.id.?);
    defer if (child_proc.id != null) {
        std.posix.kill(child_proc.id.?, .KILL) catch {};
        _ = child_proc.wait(io) catch {};
    };
    const pi = procInfo(io, a, proc_pid) orelse return error.TestUnexpectedResult;
    c2.owner_pid = proc_pid;
    c2.owner_start_ticks = pi.ticks;
    c2.updated = core.now();
    const cleanup2 = mgr2.cleanupOrphans();
    var killed = false;
    for (JS.get(cleanup2, "processed").?.array.items) |item| {
        if (JS.string(item, "id")) |id_s| if (std.mem.eql(u8, id_s, child_id)) {
            if (JS.get(item, "process")) |pr| killed = JS.truthy(JS.get(pr, "killed") orelse .null);
        };
    }
    try std.testing.expect(killed);
    const term = try child_proc.wait(io);
    child_proc.id = null;
    try std.testing.expect(term != .exited or term.exited != 0);
    const events = fsutil.readFileNoLimit(io, a, std.fs.path.join(a, &.{ state, "events.jsonl" }) catch "") orelse "";
    try std.testing.expect(std.mem.indexOf(u8, events, "agent_orphan_cleanup") != null);
    try std.testing.expect(std.mem.indexOf(u8, events, "agent_resumed") != null);
}

test "manager Git worktree binding, inherited depth/tool caps and persisted definitions" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const repo = "/tmp/tokencode-agents-wt-repo";
    const state = "/tmp/tokencode-agents-wt-state";
    fsutil.removeTree(io, repo);
    fsutil.removeTree(io, state);
    fsutil.makePath(io, repo);
    defer fsutil.removeTree(io, repo);
    defer fsutil.removeTree(io, state);
    _ = gitutil.ok(io, a, repo, &.{ "init", "-q" }, 4096);
    _ = gitutil.ok(io, a, repo, &.{ "config", "user.name", "Test" }, 4096);
    _ = gitutil.ok(io, a, repo, &.{ "config", "user.email", "test@localhost" }, 4096);
    try fsutil.writeFile(io, a, std.fs.path.join(a, &.{ repo, "README.md" }) catch "", "base\n", null);
    _ = gitutil.ok(io, a, repo, &.{ "add", "README.md" }, 4096);
    _ = gitutil.ok(io, a, repo, &.{ "commit", "-q", "-m", "base" }, 65536);
    const reg = try DefinitionRegistry.builtin(a);
    var mgr = try Manager.init(io, a, state, repo, reg, .{ .max_agents = 8, .max_depth = 4, .max_children = 4 }, .{ .tokens = 100_000, .cost_usd = 10, .turns = 100, .tools = 1000 });
    const parent_def = Definition{
        .name = "root",
        .tools = &[_][]const u8{ "read", "spawn_agent" },
        .permission = .workspace_write,
        .workspace_mode = .worktree,
        .allow_spawn = true,
        .max_depth = 1,
        .max_children = 2,
        .budget = .{ .tokens = 1000, .cost_usd = 1, .turns = 10, .tools = 20 },
    };
    const root_id = switch (mgr.spawnCustom(null, parent_def, "root", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    const root = mgr.find(root_id).?;
    try std.testing.expectEqual(WorkspaceMode.worktree, root.binding.mode);
    try std.testing.expect(root.binding.managed);
    try std.testing.expect(fsutil.exists(io, root.binding.path));
    try std.testing.expect(fsutil.exists(io, std.fs.path.join(a, &.{ root.binding.path, ".git" }) catch ""));
    // Tool escalation is rejected.
    switch (mgr.spawnCustom(root_id, Definition{ .name = "badtool", .tools = &[_][]const u8{"write"}, .permission = .workspace_write, .workspace_mode = .worktree }, "bad", .{})) {
        .ok => return error.TestUnexpectedResult,
        .err => |m| try std.testing.expect(std.mem.indexOf(u8, m, "expand parent capability") != null),
    }
    // A child at the inherited depth cap can be created but cannot spawn grandchildren even if its own def allows it.
    const child_def = Definition{
        .name = "child",
        .tools = &[_][]const u8{ "read", "spawn_agent" },
        .permission = .workspace_write,
        .workspace_mode = .worktree,
        .allow_spawn = true,
        .max_depth = 5,
        .max_children = 2,
        .budget = .{ .tokens = 100, .cost_usd = 0.1, .turns = 2, .tools = 5 },
    };
    const child_id = switch (mgr.spawnCustom(root_id, child_def, "child", .{})) {
        .ok => |id| id,
        .err => return error.TestUnexpectedResult,
    };
    const child = mgr.find(child_id).?;
    try std.testing.expectEqual(WorkspaceMode.worktree, child.binding.mode);
    try std.testing.expect(fsutil.exists(io, child.binding.path));
    switch (mgr.spawnCustom(child_id, Definition{ .name = "grand", .tools = &[_][]const u8{"read"}, .permission = .workspace_write, .workspace_mode = .worktree, .budget = .{ .tokens = 10, .cost_usd = 0.1, .turns = 1, .tools = 1 } }, "grand", .{})) {
        .ok => return error.TestUnexpectedResult,
        .err => |m| try std.testing.expect(std.mem.indexOf(u8, m, "depth cap") != null),
    }
    // Persisted definition config and managed flag survive a manager reopen.
    try mgr.save();
    var reopened = try Manager.open(io, a, state, repo, reg, .{ .max_agents = 8, .max_depth = 4, .max_children = 4 }, .{ .tokens = 100_000, .cost_usd = 10, .turns = 100, .tools = 1000 }, false);
    const rr = reopened.find(root_id).?;
    try std.testing.expectEqual(WorkspaceMode.worktree, rr.binding.mode);
    try std.testing.expect(rr.binding.managed);
    try std.testing.expect(rr.def.allow_spawn);
    try std.testing.expectEqual(@as(usize, 1), rr.def.max_depth);
    try std.testing.expectEqual(@as(usize, 2), rr.def.tools.len);
    // Cancellation cascades and removes managed worktrees.
    _ = reopened.cancel(root_id);
    try std.testing.expect(rr.binding.cleaned);
    try std.testing.expect(child.binding.cleaned or reopened.find(child_id).?.binding.cleaned);
    try std.testing.expect(!fsutil.exists(io, root.binding.path));
    try std.testing.expect(!fsutil.exists(io, child.binding.path));
    const wt_out = switch (gitutil.ok(io, a, repo, &.{ "worktree", "list", "--porcelain" }, 65536)) {
        .ok => |s| s,
        .err => "",
    };
    try std.testing.expect(std.mem.count(u8, wt_out, "worktree ") == 1);
}

test "agent GC cleans managed terminal workspaces while preserving audit and unknown directories" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = "/tmp/tokencode-agents-gc-base";
    const state = "/tmp/tokencode-agents-gc-state";
    fsutil.removeTree(io, base);
    fsutil.removeTree(io, state);
    fsutil.makePath(io, base);
    defer fsutil.removeTree(io, base);
    defer fsutil.removeTree(io, state);
    try fsutil.writeFile(io, a, std.fs.path.join(a, &.{ base, "f.txt" }) catch "", "x\n", null);
    const reg = try DefinitionRegistry.builtin(a);
    var mgr = try Manager.init(io, a, state, base, reg, .{}, .{ .tokens = 1000, .cost_usd = 1, .turns = 10, .tools = 20 });
    const id = switch (mgr.spawnCustom(null, Definition{ .name = "g", .workspace_mode = .isolated_copy, .budget = .{ .tokens = 100, .cost_usd = 0.1, .turns = 2, .tools = 5 } }, "gc", .{})) {
        .ok => |x| x,
        .err => return error.TestUnexpectedResult,
    };
    const rec = mgr.find(id).?;
    // Simulate a terminal record whose managed workspace was left behind.
    rec.status = .completed;
    rec.settled = true;
    rec.keep_workspace = false;
    rec.binding.cleaned = false;
    rec.updated = core.now() - 100.0 * 86400.0;
    fsutil.makePath(io, rec.binding.path);
    const leftover = std.fs.path.join(a, &.{ rec.binding.path, "leftover.txt" }) catch "";
    try fsutil.writeFile(io, a, leftover, "leftover\n", 0o600);
    try mgr.save();
    const ws_root = std.fs.path.join(a, &.{ state, "workspaces" }) catch "";
    const unknown_dir = std.fs.path.join(a, &.{ ws_root, "unknown-agent-dir" }) catch "";
    fsutil.makePath(io, unknown_dir);
    const unknown_file = std.fs.path.join(a, &.{ unknown_dir, "precious.txt" }) catch "";
    try fsutil.writeFile(io, a, unknown_file, "keep\n", 0o600);
    const dry_policy = GcPolicy{ .retain_days = 1.0, .keep_latest = 0, .max_bytes = 1024 * 1024 * 1024, .dry_run = true };
    const dry = mgr.gc(dry_policy);
    try std.testing.expect(JS.truthy(JS.get(dry, "dry_run").?));
    try std.testing.expectEqual(@as(usize, 1), JS.get(dry, "removed").?.array.items.len);
    try std.testing.expect(fsutil.exists(io, leftover));
    try std.testing.expectEqual(@as(usize, 1), JS.get(dry, "unknown_directories").?.array.items.len);
    var real_policy = dry_policy;
    real_policy.dry_run = false;
    const rep = mgr.gc(real_policy);
    try std.testing.expect(JS.intField(rep, "bytes_freed") > 0);
    try std.testing.expect(!fsutil.exists(io, rec.binding.path));
    try std.testing.expect(fsutil.exists(io, unknown_file));
    try std.testing.expectEqual(@as(usize, 1), JS.get(rep, "unknown_directories").?.array.items.len);
    const agents_json = fsutil.readFileNoLimit(io, a, std.fs.path.join(a, &.{ state, "agents.json" }) catch "") orelse "";
    const events = fsutil.readFileNoLimit(io, a, std.fs.path.join(a, &.{ state, "events.jsonl" }) catch "") orelse "";
    try std.testing.expect(agents_json.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, events, "agent_gc") != null);
    try std.testing.expect(std.mem.indexOf(u8, events, id) != null);
}
