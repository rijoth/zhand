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
};

pub const Record = struct {
    id: []const u8,
    parent_id: ?[]const u8,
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
    detached: bool = false,
    settled: bool = false,
    keep_workspace: bool = false,
    cancel_requested: bool = false,
    policy: permissions.Policy = .{},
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
    max_active: usize = 8,
};

pub const SpawnOptions = struct {
    budget: ?Budget = null,
    keep_workspace: bool = false,
    detached: bool = false,
    workspace_override: ?[]const u8 = null,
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
    seq: u64 = 0,

    pub fn init(io: Io, a: Allocator, state_dir: []const u8, workspace_base: []const u8, registry: DefinitionRegistry, limits: Limits, root_budget: Budget) !Manager {
        fsutil.makePath(io, state_dir);
        fsutil.makePath(io, std.fs.path.join(a, &.{ state_dir, "workspaces" }) catch state_dir);
        const artifacts_dir = std.fs.path.join(a, &.{ state_dir, "artifacts" }) catch state_dir;
        fsutil.makePath(io, artifacts_dir);
        fsutil.makePath(io, std.fs.path.join(a, &.{ state_dir, "leases" }) catch state_dir);
        return .{
            .io = io,
            .a = a,
            .state_dir = try a.dupe(u8, state_dir),
            .workspace_base = fsutil.canonicalize(io, a, workspace_base),
            .artifacts_dir = artifacts_dir,
            .registry = registry,
            .limits = limits,
            .root_budget = root_budget,
        };
    }

    pub fn find(self: *Manager, id: []const u8) ?*Record {
        for (self.records.items) |r| if (std.mem.eql(u8, r.id, id)) return r;
        return null;
    }

    fn activeCount(self: *Manager) usize {
        var n: usize = 0;
        for (self.records.items) |r| {
            if (!r.status.terminal()) n += 1;
        }
        return n;
    }

    pub fn emit(self: *Manager, agent_id: ?[]const u8, parent_id: ?[]const u8, kind: []const u8, data: J) void {
        self.seq += 1;
        self.events.append(self.a, .{ .seq = self.seq, .agent_id = agent_id, .parent_id = parent_id, .kind = kind, .data = data, .ts = core.now() }) catch {};
        if (self.events.items.len > 10_000) _ = self.events.orderedRemove(0);
        self.writeEventLine(self.events.items[self.events.items.len - 1]) catch {};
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
        const lock = lock_opt orelse return .{ .err = "workspace write lease is held by another process" };
        const aid = self.a.dupe(u8, agent_id) catch return .{ .err = "out of memory" };
        self.leases.append(self.a, .{ .root = canon, .agent_id = aid, .lock = lock }) catch return .{ .err = "out of memory" };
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
            return .{ .ok = .{ .path = canon, .source = self.workspace_base, .mode = def.workspace_mode, .read_only = def.permission == .read_only } };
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
                return .{ .ok = .{ .path = self.workspace_base, .source = self.workspace_base, .mode = .shared_read_only, .read_only = true } };
            },
            .isolated_copy => {
                const dest = std.fs.path.join(self.a, &.{ self.state_dir, "workspaces", id }) catch return .{ .err = "out of memory" };
                const copied = self.safeCopy(self.workspace_base, dest) catch |e| return .{ .err = std.fmt.allocPrint(self.a, "isolated workspace copy failed: {s}", .{@errorName(e)}) catch "copy failed" };
                return .{ .ok = .{ .path = dest, .source = self.workspace_base, .mode = .isolated_copy, .read_only = def.permission == .read_only, .files_copied = copied } };
            },
            .worktree => {
                const base = gitutil.head(self.io, self.a, self.workspace_base) orelse return .{ .err = "workspace is not a Git repository with a HEAD commit" };
                const dest = std.fs.path.join(self.a, &.{ self.state_dir, "workspaces", id }) catch return .{ .err = "out of memory" };
                if (gitutil.worktreeAdd(self.io, self.a, self.workspace_base, dest, base)) |m| return .{ .err = std.fmt.allocPrint(self.a, "worktree creation failed: {s}", .{m}) catch "worktree failed" };
                return .{ .ok = .{ .path = dest, .source = self.workspace_base, .mode = .worktree, .read_only = def.permission == .read_only } };
            },
        }
    }

    pub fn spawn(self: *Manager, parent_id: ?[]const u8, def_name: []const u8, task: []const u8, opts: SpawnOptions) SpawnResult {
        const def = self.registry.find(def_name) orelse return .{ .err = std.fmt.allocPrint(self.a, "unknown agent definition '{s}'", .{def_name}) catch "unknown definition" };
        return self.spawnCustom(parent_id, def, task, opts);
    }

    pub fn spawnCustom(self: *Manager, parent_id: ?[]const u8, def_in: Definition, task_in: []const u8, opts: SpawnOptions) SpawnResult {
        const task = std.mem.trim(u8, task_in, " \t\r\n");
        if (task.len == 0 or task.len > 200_000) return .{ .err = "task must be between 1 and 200000 characters" };
        if (!validBudget(def_in.budget)) return .{ .err = "invalid definition budget" };
        var parent: ?*Record = null;
        if (parent_id) |pid| {
            parent = self.find(pid) orelse return .{ .err = "parent agent does not exist" };
            if (parent.?.status.terminal()) return .{ .err = "parent agent is already terminal" };
            if (!parent.?.def.allow_spawn) return .{ .err = "parent definition is not allowed to spawn agents" };
        }
        if (self.activeCount() >= self.limits.max_agents) return .{ .err = "logical agent cap reached" };
        const depth: usize = if (parent) |p| p.depth + 1 else 0;
        if (depth > self.limits.max_depth) return .{ .err = "nesting depth cap reached" };
        if (parent) |p| {
            if (depth > p.def.max_depth) return .{ .err = "parent definition max_depth reached" };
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
        rec.* = .{
            .id = id,
            .parent_id = if (parent_id) |pid| (self.a.dupe(u8, pid) catch pid) else null,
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
        };
        if (parent) |p| {
            p.children_reserved = budgetAdd(p.children_reserved, grant);
            p.children.append(self.a, id) catch {};
        } else {
            self.root_reserved = budgetAdd(self.root_reserved, grant);
        }
        self.records.append(self.a, rec) catch return .{ .err = "out of memory" };
        var data = JS.obj();
        JS.putStr(self.a, &data, "definition", def_in.name) catch {};
        JS.putInt(self.a, &data, "depth", @intCast(depth)) catch {};
        JS.putStr(self.a, &data, "workspace", binding.path) catch {};
        JS.putStr(self.a, &data, "workspace_mode", binding.mode.name()) catch {};
        JS.putBool(self.a, &data, "read_only", binding.read_only) catch {};
        self.emit(id, rec.parent_id, "agent_spawned", data);
        self.save() catch {};
        return .{ .ok = id };
    }

    pub fn step(self: *Manager, id: []const u8, exec: Executor) bool {
        const rec = self.find(id) orelse return false;
        if (rec.status.terminal()) return false;
        if (rec.status == .waiting_child) return false;
        if (rec.cancel_requested) {
            self.finalize(rec, .canceled, "canceled before execution", null);
            return true;
        }
        rec.status = .running;
        rec.owner_pid = @intCast(std.c.getpid());
        rec.updated = core.now();
        self.emit(id, rec.parent_id, "agent_started", JS.obj());
        const res = exec.run(exec.ctx, self, id);
        if (rec.status.terminal() or rec.settled) return true;
        if (res.outcome == .wait and !rec.cancel_requested) {
            rec.status = .admitted;
            rec.updated = core.now();
            self.emit(id, rec.parent_id, "agent_waiting", JS.obj());
            return true;
        }
        const usage = Usage{ .tokens = @max(0, res.usage.tokens), .cost_usd = @max(0.0, res.usage.cost_usd), .turns = @max(0, res.usage.turns), .tools = @max(0, res.usage.tools) };
        var charged = true;
        if (usage.tokens != 0 or usage.cost_usd != 0 or usage.turns != 0 or usage.tools != 0) charged = self.chargeSelf(rec, usage);
        if (res.summary.len != 0) rec.result_summary = self.a.dupe(u8, res.summary) catch res.summary;
        if (res.artifacts != .null) rec.artifacts = res.artifacts;
        if (rec.cancel_requested or res.outcome == .canceled) {
            if (!charged) rec.error_text = "budget exhausted while canceling";
            self.finalize(rec, .canceled, rec.result_summary orelse "canceled", rec.error_text);
            return true;
        }
        switch (res.outcome) {
            .completed => {
                if (!charged) {
                    rec.error_text = "budget exhausted";
                    self.finalize(rec, .budget_exhausted, rec.result_summary orelse "budget exhausted", rec.error_text);
                } else self.finalize(rec, .completed, rec.result_summary orelse "", res.error_text);
            },
            .failed => {
                if (!charged) rec.error_text = "budget exhausted";
                self.finalize(rec, .failed, rec.result_summary orelse "", rec.error_text orelse res.error_text orelse "agent failed");
            },
            .wait => self.finalize(rec, .canceled, "canceled while waiting", null),
            .canceled => self.finalize(rec, .canceled, rec.result_summary orelse "canceled", res.error_text),
        }
        return true;
    }

    /// Bounded FIFO drain. Waiting agents are requeued and hold no worker permits.
    pub fn drain(self: *Manager, exec: Executor, max_ticks: usize) usize {
        var ticks: usize = 0;
        var waits: usize = 0;
        while (ticks < max_ticks) {
            var next: ?*Record = null;
            // Ready descendants run before their parents so a parent completing does not
            // cancel admitted children; siblings keep FIFO admission order.
            for (self.records.items) |r| {
                if (r.status != .admitted or r.settled) continue;
                if (next == null or r.depth > next.?.depth) next = r;
            }
            const rec = next orelse break;
            const was_wait = rec.status;
            _ = self.step(rec.id, exec);
            ticks += 1;
            if (rec.status == .admitted and was_wait == .admitted) {
                waits += 1;
                if (waits > self.records.items.len + 1) break;
            } else waits = 0;
        }
        return ticks;
    }

    pub fn runToCompletion(self: *Manager, id: []const u8, exec: Executor, max_ticks: usize) bool {
        var i: usize = 0;
        while (i < max_ticks) : (i += 1) {
            const rec = self.find(id) orelse return false;
            if (rec.status.terminal()) return true;
            if (rec.status == .waiting_child) {
                _ = self.drain(exec, max_ticks);
                if (rec.status.terminal()) return true;
                continue;
            }
            _ = self.step(id, exec);
        }
        return self.find(id) != null and self.find(id).?.status.terminal();
    }

    pub fn cancel(self: *Manager, id: []const u8) bool {
        const rec = self.find(id) orelse return false;
        if (rec.status.terminal() and rec.settled) return false;
        rec.cancel_requested = true;
        self.emit(id, rec.parent_id, "agent_cancel_requested", JS.obj());
        for (rec.children.items) |cid| _ = self.cancel(cid);
        if ((rec.status == .admitted or rec.status == .waiting_child) and !rec.settled) {
            self.finalize(rec, .canceled, "canceled", null);
        }
        return true;
    }

    fn cleanupWorkspace(self: *Manager, rec: *Record) void {
        if (rec.keep_workspace or rec.binding.cleaned) return;
        switch (rec.binding.mode) {
            .shared_read_only => {
                rec.binding.cleaned = true;
            },
            .isolated_copy => {
                if (!std.mem.eql(u8, rec.binding.path, self.workspace_base)) fsutil.removeTree(self.io, rec.binding.path);
                if (!fsutil.exists(self.io, rec.binding.path)) {
                    rec.binding.cleaned = true;
                } else rec.binding.cleanup_error = "workspace directory still exists after cleanup";
            },
            .worktree => {
                if (gitutil.worktreeRemove(self.io, self.a, self.workspace_base, rec.binding.path)) |m| {
                    rec.binding.cleanup_error = m;
                } else rec.binding.cleaned = true;
            },
        }
    }

    fn finalize(self: *Manager, rec: *Record, status: Status, summary: []const u8, error_opt: ?[]const u8) void {
        if (rec.settled) return;
        // Cancel any non-terminal children before settling (cascade).
        for (rec.children.items) |cid| {
            if (self.find(cid)) |child| {
                if (!child.status.terminal()) {
                    child.cancel_requested = true;
                    if (child.status == .admitted or child.status == .waiting_child) self.finalize(child, .canceled, "canceled because the parent finished", "parent terminated");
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
        if (rec.parent_id) |pid| parent = self.find(pid);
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
        self.emit(rec.id, rec.parent_id, "agent_finished", data);
        if (parent) |p| {
            var payload = JS.obj();
            JS.putStr(self.a, &payload, "status", @tagName(status)) catch {};
            JS.putStr(self.a, &payload, "summary", providers.utf8Take(rec.result_summary orelse "", 4000)) catch {};
            if (rec.error_text) |e| JS.putStr(self.a, &payload, "error", e) catch {};
            JS.put(self.a, &payload, "usage", usageJ(self.a, rec.used) catch JS.obj()) catch {};
            JS.put(self.a, &payload, "artifacts", rec.artifacts) catch {};
            _ = self.sendMessage(rec.id, p.id, "result", payload);
        }
        self.save() catch {};
    }

    pub fn sendMessage(self: *Manager, from: ?[]const u8, to: []const u8, kind: []const u8, payload: J) bool {
        const recipient = self.find(to) orelse return false;
        if (recipient.inbox.items.len >= MAX_INBOX) return false;
        if (from) |sender_id| {
            const sender = self.find(sender_id) orelse return false;
            const related = (recipient.parent_id != null and std.mem.eql(u8, recipient.parent_id.?, sender.id)) or
                (sender.parent_id != null and std.mem.eql(u8, sender.parent_id.?, recipient.id));
            if (!related) return false;
        }
        recipient.inbox.append(self.a, .{ .from = if (from) |f| (self.a.dupe(u8, f) catch f) else null, .kind = self.a.dupe(u8, kind) catch kind, .payload = payload, .ts = core.now() }) catch return false;
        self.emit(from, recipient.id, "mailbox_message", JS.obj());
        return true;
    }

    pub fn takeMessages(self: *Manager, id: []const u8) []Message {
        const rec = self.find(id) orelse return &.{};
        const out = self.a.dupe(Message, rec.inbox.items) catch return &.{};
        rec.inbox.clearRetainingCapacity();
        return out;
    }

    pub fn recordJ(self: *Manager, rec: *Record) J {
        var o = JS.obj();
        JS.putStr(self.a, &o, "id", rec.id) catch {};
        JS.put(self.a, &o, "parent_id", if (rec.parent_id) |p| JS.str(p) else .null) catch {};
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
        return o;
    }

    pub fn save(self: *Manager) !void {
        var o = JS.obj();
        try JS.putInt(self.a, &o, "version", 1);
        try JS.putInt(self.a, &o, "seq", @intCast(self.seq));
        try JS.put(self.a, &o, "root_budget", try budgetJ(self.a, self.root_budget));
        try JS.put(self.a, &o, "root_reserved", try budgetJ(self.a, self.root_reserved));
        try JS.put(self.a, &o, "total_spent", try budgetJ(self.a, self.total_spent));
        var recs = JS.arr(self.a);
        for (self.records.items) |r| try recs.array.append(self.recordJ(r));
        try JS.put(self.a, &o, "records", recs);
        const path = std.fs.path.join(self.a, &.{ self.state_dir, "agents.json" }) catch return;
        try fsutil.atomicWriteJson(self.io, self.a, path, o, 0o600);
    }

    pub fn load(io: Io, a: Allocator, state_dir: []const u8, workspace_base: []const u8, registry: DefinitionRegistry, limits: Limits, root_budget: Budget) !Manager {
        return open(io, a, state_dir, workspace_base, registry, limits, root_budget, true);
    }

    /// Open persisted manager state. `recover_on_load` must be false for normal live commands so
    /// admitted/running records are not marked interrupted simply because another process wrote state.
    pub fn open(io: Io, a: Allocator, state_dir: []const u8, workspace_base: []const u8, registry: DefinitionRegistry, limits: Limits, root_budget: Budget, recover_on_load: bool) !Manager {
        var mgr = try Manager.init(io, a, state_dir, workspace_base, registry, limits, root_budget);
        const path = std.fs.path.join(a, &.{ state_dir, "agents.json" }) catch return mgr;
        const doc = fsutil.readJson(io, a, path) orelse return mgr;
        if (doc != .object) return mgr;
        mgr.seq = @intCast(@max(0, JS.intField(doc, "seq")));
        if (JS.get(doc, "root_budget")) |b| mgr.root_budget = parseBudget(b, mgr.root_budget);
        if (JS.get(doc, "root_reserved")) |b| mgr.root_reserved = parseBudget(b, .{});
        if (JS.get(doc, "total_spent")) |b| mgr.total_spent = parseBudget(b, .{});
        if (JS.get(doc, "records")) |rv| if (rv == .array) {
            for (rv.array.items) |item| {
                const rec = recordFromJ(a, item) catch continue;
                mgr.records.append(a, rec) catch {};
            }
        };
        if (recover_on_load) {
            var recovered: usize = 0;
            for (mgr.records.items) |r| {
                if (!r.status.terminal()) {
                    r.status = .interrupted;
                    r.cancel_requested = true;
                    r.updated = core.now();
                    recovered += 1;
                    mgr.emit(r.id, r.parent_id, "agent_interrupted_recovery", JS.obj());
                }
            }
            if (recovered > 0) mgr.save() catch {};
        }
        return mgr;
    }

    pub fn orphanReport(self: *Manager) J {
        var o = JS.obj();
        var arr = JS.arr(self.a);
        for (self.records.items) |r| {
            if (r.status == .interrupted or r.binding.cleanup_error != null) {
                var x = JS.obj();
                JS.putStr(self.a, &x, "id", r.id) catch {};
                JS.putStr(self.a, &x, "status", @tagName(r.status)) catch {};
                JS.putStr(self.a, &x, "workspace", r.binding.path) catch {};
                JS.putBool(self.a, &x, "workspace_exists", fsutil.exists(self.io, r.binding.path)) catch {};
                arr.array.append(x) catch {};
            }
        }
        JS.put(self.a, &o, "orphans", arr) catch {};
        return o;
    }

    pub fn listJ(self: *Manager) J {
        var arr = JS.arr(self.a);
        for (self.records.items) |r| arr.array.append(self.recordJ(r)) catch {};
        return arr;
    }
};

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
    const def = Definition{ .name = try a.dupe(u8, def_name) };
    var binding = Binding{
        .path = try a.dupe(u8, JS.strOf(JS.getPath(v, &.{ "workspace", "path" }) orelse .null) orelse ""),
        .source = try a.dupe(u8, JS.strOf(JS.getPath(v, &.{ "workspace", "source" }) orelse .null) orelse ""),
        .mode = WorkspaceMode.parse(JS.strOf(JS.getPath(v, &.{ "workspace", "mode" }) orelse .null) orelse "isolated_copy") orelse .isolated_copy,
        .read_only = JS.truthy(JS.getPath(v, &.{ "workspace", "read_only" }) orelse .null),
        .cleaned = JS.truthy(JS.getPath(v, &.{ "workspace", "cleaned" }) orelse .null),
        .files_copied = @intCast(@max(0, JS.intField(JS.getPath(v, &.{ "workspace", "files_copied" }) orelse .null, ""))),
    };
    if (JS.getPath(v, &.{ "workspace", "cleanup_error" })) |e| {
        if (JS.strOf(e)) |s| binding.cleanup_error = try a.dupe(u8, s);
    }
    rec.* = .{
        .id = try a.dupe(u8, JS.string(v, "id") orelse ""),
        .parent_id = if (JS.string(v, "parent_id")) |s| try a.dupe(u8, s) else null,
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
    JS.putBool(mgr.a, &overrides, "allow_spawn_agent", def.allow_spawn and rec.depth < @min(def.max_depth, mgr.limits.max_depth)) catch {};
    const created = session.create(mgr.io, mgr.a, rec.binding.path, false, overrides, false) catch |e| return .{ .outcome = .failed, .error_text = std.fmt.allocPrint(mgr.a, "cannot create child session: {s}", .{@errorName(e)}) catch "session error" };
    const sdir = switch (created) {
        .ok => |d| d,
        .err => |m| return .{ .outcome = .failed, .error_text = m },
    };
    rec.session_dir = sdir;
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
    runs: usize = 0,
    per_agent: usize = 1,
    wait_first: bool = false,
    counts: std.StringHashMapUnmanaged(usize) = .empty,
    cancel_self_parent: bool = false,
    charge_tokens: i64 = 10,
};

fn fakeRun(ctx: *anyopaque, mgr: *Manager, id: []const u8) ExecResult {
    const fc: *FakeCtx = @ptrCast(@alignCast(ctx));
    fc.runs += 1;
    const gop = fc.counts.getOrPut(mgr.a, id) catch return .{ .outcome = .failed, .error_text = "oom" };
    if (!gop.found_existing) gop.value_ptr.* = 0;
    gop.value_ptr.* += 1;
    if (fc.cancel_self_parent) {
        const rec = mgr.find(id) orelse return .{ .outcome = .failed };
        if (rec.children.items.len > 0) _ = mgr.cancel(id);
    }
    if (fc.wait_first and gop.value_ptr.* == 1) return .{ .outcome = .wait };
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
