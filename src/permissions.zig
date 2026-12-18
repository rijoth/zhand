//! Runtime permission policy and approval broker.
//!
//! Policy is trusted configuration only (global settings + session config + agent/definition layers).
//! Every layer is intersected monotonically: combining policies can only restrict a decision, never
//! loosen it. Decisions are ordered allow < ask < deny. Tool/MCP descriptors, model output, and
//! approval replies never edit policy.
//!
//! Approvals are persisted as short-lived, single-call records under `$FREEHAND_HOME/approvals` and
//! bound by SHA-256 to session + agent + tool + normalized arguments. The file broker lets TUI,
//! headless, web, API v1, and SDK clients share the same pending/approved/denied/timed_out/canceled
//! state machine without sharing a process.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const core = @import("core.zig");
const env = @import("env.zig");
const fsutil = @import("fsutil.zig");
const settings = @import("settings.zig");
const compaction = @import("compaction.zig");
const sandbox = @import("sandbox.zig");

pub const DEFAULT_TIMEOUT_S: f64 = 60.0;
pub const MIN_TIMEOUT_S: f64 = 0.05;
pub const MAX_TIMEOUT_S: f64 = 600.0;
pub const MAX_PREVIEW_CHARS: usize = 2000;

pub const Decision = enum {
    allow,
    ask,
    deny,

    pub fn name(self: Decision) []const u8 {
        return switch (self) {
            .allow => "allow",
            .ask => "ask",
            .deny => "deny",
        };
    }

    pub fn parse(s: []const u8) ?Decision {
        if (std.mem.eql(u8, s, "allow")) return .allow;
        if (std.mem.eql(u8, s, "ask")) return .ask;
        if (std.mem.eql(u8, s, "deny")) return .deny;
        return null;
    }

    pub fn rank(self: Decision) u8 {
        return switch (self) {
            .allow => 0,
            .ask => 1,
            .deny => 2,
        };
    }

    pub fn restrict(a: Decision, b: Decision) Decision {
        return if (a.rank() >= b.rank()) a else b;
    }
};

pub const RuleKind = enum { wildcard, tool, mcp_server, mcp_tool };

pub const Rule = struct {
    kind: RuleKind,
    decision: Decision,
    tool: []const u8 = "",
    server: []const u8 = "",
};

pub const RuleSet = struct {
    default: Decision = .allow,
    rules: []const Rule = &.{},

    fn sanitized(a: Allocator, s: []const u8) ![]u8 {
        const out = try a.alloc(u8, s.len);
        for (s, 0..) |c, i| out[i] = if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.') c else '_';
        return out;
    }

    fn mcpPrefix(a: Allocator, server: []const u8) ![]u8 {
        return std.fmt.allocPrint(a, "mcp__{s}__", .{try sanitized(a, server)});
    }

    fn mcpExposed(a: Allocator, server: []const u8, tool: []const u8) ![]u8 {
        return std.fmt.allocPrint(a, "mcp__{s}__{s}", .{ try sanitized(a, server), try sanitized(a, tool) });
    }

    /// Specificity: exact tool > MCP tool > MCP server > wildcard. Within one layer the most
    /// restrictive matching rule at the highest specificity wins (deny > ask > allow).
    fn evaluate(self: RuleSet, a: Allocator, name: []const u8) Decision {
        var best_score: u8 = 0;
        var decided: Decision = self.default;
        var found = false;
        for (self.rules) |r| {
            var score: u8 = 0;
            switch (r.kind) {
                .wildcard => score = 1,
                .tool => if (std.mem.eql(u8, r.tool, name)) {
                    score = 4;
                },
                .mcp_server => {
                    const prefix = mcpPrefix(a, r.server) catch continue;
                    if (std.mem.startsWith(u8, name, prefix)) score = 2;
                },
                .mcp_tool => {
                    const exposed = mcpExposed(a, r.server, r.tool) catch continue;
                    if (std.mem.eql(u8, exposed, name)) score = 3;
                },
            }
            if (score == 0) continue;
            if (!found or score > best_score) {
                found = true;
                best_score = score;
                decided = r.decision;
            } else if (score == best_score) {
                decided = Decision.restrict(decided, r.decision);
            }
        }
        return if (found) decided else self.default;
    }
};

/// A composite policy: every layer is evaluated independently and the most restrictive result
/// wins. `intersect` concatenates layers, so `intersect(a,b)` can never allow a call denied or
/// questioned by either side (monotone intersection / no privilege expansion).
pub const Policy = struct {
    layers: []const RuleSet = &.{},

    pub fn empty() Policy {
        return .{};
    }

    pub fn hasRules(self: Policy) bool {
        for (self.layers) |l| if (l.rules.len != 0) return true;
        return false;
    }

    pub fn defaultDecision(self: Policy) Decision {
        var d: Decision = .allow;
        for (self.layers) |l| d = Decision.restrict(d, l.default);
        return d;
    }

    pub fn evaluate(self: Policy, a: Allocator, tool: []const u8) Decision {
        var d: Decision = .allow;
        for (self.layers) |l| d = Decision.restrict(d, l.evaluate(a, tool));
        return d;
    }

    pub fn intersect(a: Allocator, x: Policy, y: Policy) !Policy {
        if (x.layers.len == 0) return .{ .layers = try a.dupe(RuleSet, y.layers) };
        if (y.layers.len == 0) return .{ .layers = try a.dupe(RuleSet, x.layers) };
        var all = try a.alloc(RuleSet, x.layers.len + y.layers.len);
        @memcpy(all[0..x.layers.len], x.layers);
        @memcpy(all[x.layers.len..], y.layers);
        return .{ .layers = all };
    }

    pub fn denyAll(a: Allocator) !Policy {
        const rules = try a.alloc(RuleSet, 1);
        rules[0] = .{ .default = .deny };
        return .{ .layers = rules };
    }

    pub fn diagnosticsCount(self: Policy, out_allow: *usize, out_ask: *usize, out_deny: *usize) void {
        for (self.layers) |l| {
            if (l.rules.len == 0) {
                switch (l.default) {
                    .allow => out_allow.* += 1,
                    .ask => out_ask.* += 1,
                    .deny => out_deny.* += 1,
                }
            }
            for (l.rules) |r| switch (r.decision) {
                .allow => out_allow.* += 1,
                .ask => out_ask.* += 1,
                .deny => out_deny.* += 1,
            };
        }
    }
};

fn parseDecisionField(obj: J, key: []const u8, default: Decision) !Decision {
    const v = JS.get(obj, key) orelse return default;
    if (v == .null) return default;
    const s = JS.strOf(v) orelse return error.InvalidDecision;
    return Decision.parse(s) orelse error.InvalidDecision;
}

fn parseRuleSetBase(a: Allocator, v: J) !RuleSet {
    if (v != .object) return error.InvalidPermissions;
    var rules: std.ArrayList(Rule) = .empty;
    defer rules.deinit(a);
    const default = try parseDecisionField(v, "default", .allow);
    if (JS.get(v, "tools")) |tv| {
        if (tv != .null) {
            if (tv != .object) return error.InvalidPermissions;
            var it = tv.object.iterator();
            while (it.next()) |e| {
                const s = JS.strOf(e.value_ptr.*) orelse return error.InvalidDecision;
                const d = Decision.parse(s) orelse return error.InvalidDecision;
                const k = try a.dupe(u8, e.key_ptr.*);
                if (std.mem.eql(u8, k, "*")) {
                    try rules.append(a, .{ .kind = .wildcard, .decision = d, .tool = k });
                } else {
                    try rules.append(a, .{ .kind = .tool, .decision = d, .tool = k });
                }
            }
        }
    }
    if (JS.get(v, "mcp")) |mv| {
        if (mv != .null) {
            if (mv != .object) return error.InvalidPermissions;
            var it = mv.object.iterator();
            while (it.next()) |e| {
                const server = try a.dupe(u8, e.key_ptr.*);
                var server_rule: ?Decision = null;
                if (JS.strOf(e.value_ptr.*)) |s| {
                    server_rule = Decision.parse(s) orelse return error.InvalidDecision;
                } else if (e.value_ptr.* == .object) {
                    // Only an explicit server-level `default` creates a server rule. Without it,
                    // the enclosing default applies; a tools map alone never grants the server.
                    if (JS.get(e.value_ptr.*, "default")) |dv| {
                        if (dv != .null) server_rule = try parseDecisionField(e.value_ptr.*, "default", .allow);
                    }
                    if (JS.get(e.value_ptr.*, "tools")) |tt| {
                        if (tt != .null) {
                            if (tt != .object) return error.InvalidPermissions;
                            var tit = tt.object.iterator();
                            while (tit.next()) |te| {
                                const ts = JS.strOf(te.value_ptr.*) orelse return error.InvalidDecision;
                                const td = Decision.parse(ts) orelse return error.InvalidDecision;
                                try rules.append(a, .{ .kind = .mcp_tool, .decision = td, .server = server, .tool = try a.dupe(u8, te.key_ptr.*) });
                            }
                        }
                    }
                } else return error.InvalidPermissions;
                if (server_rule) |sd| try rules.append(a, .{ .kind = .mcp_server, .decision = sd, .server = server });
            }
        }
    }
    return .{ .default = default, .rules = try rules.toOwnedSlice(a) };
}

/// Parse a trusted `permissions` object for one agent. The base object is one layer; an optional
/// `agents.<name>` (and `agents."*"`) object is appended as a stricter layer. If an agent-specific
/// value exists it must be an object; malformed agents are an error (callers fail closed).
pub fn parsePolicy(a: Allocator, value: ?J, agent_name: ?[]const u8) !?Policy {
    const v = value orelse return null;
    if (v == .null) return null;
    if (v != .object) return error.InvalidPermissions;
    var layers: std.ArrayList(RuleSet) = .empty;
    defer layers.deinit(a);
    try layers.append(a, try parseRuleSetBase(a, v));
    if (JS.get(v, "agents")) |agents| {
        if (agents != .null and agents != .object) return error.InvalidPermissions;
        if (agents == .object) {
            if (agent_name) |name| {
                if (JS.get(agents, "*")) |star| {
                    if (star != .null) try layers.append(a, try parseRuleSetBase(a, star));
                }
                if (JS.get(agents, name)) |mine| {
                    if (mine != .null) try layers.append(a, try parseRuleSetBase(a, mine));
                }
            }
        }
    }
    return Policy{ .layers = try layers.toOwnedSlice(a) };
}

/// Policy for a bounded child/racer definition: only its declared tools are allowed, read-only
/// definitions may not use mutating tools, and any `def.permissions` layer is intersected on top.
pub fn policyForDefinition(a: Allocator, def_permissions: ?J, allowed_tools: []const []const u8, read_only: bool) !Policy {
    const base_rules = try a.alloc(RuleSet, 1 + @as(usize, if (read_only) 1 else 0));
    var allow_rules: std.ArrayList(Rule) = .empty;
    defer allow_rules.deinit(a);
    for (allowed_tools) |t| {
        if (std.mem.eql(u8, t, "*")) {
            try allow_rules.append(a, .{ .kind = .wildcard, .decision = .allow, .tool = "*" });
        } else {
            try allow_rules.append(a, .{ .kind = .tool, .decision = .allow, .tool = try a.dupe(u8, t) });
        }
    }
    base_rules[0] = .{ .default = .deny, .rules = try allow_rules.toOwnedSlice(a) };
    var idx: usize = 1;
    if (read_only) {
        // spawn_agent is left to the explicit allow_spawn flag and Manager child-capability checks:
        // a read-only parent may delegate only read-only children whose tools are a subset of its own.
        const denied = [_][]const u8{ "bash", "write", "edit", "git_commit" };
        const rr = try a.alloc(Rule, denied.len);
        for (denied, 0..) |t, i| rr[i] = .{ .kind = .tool, .decision = .deny, .tool = t };
        base_rules[idx] = .{ .default = .allow, .rules = rr };
        idx += 1;
    }
    var combined = Policy{ .layers = base_rules[0..idx] };
    if (try parsePolicy(a, def_permissions, null)) |extra| combined = try Policy.intersect(a, combined, extra);
    return combined;
}

pub const Effective = struct {
    policy: Policy,
    agent: []const u8 = "default",
    source: []const u8 = "default",
    has_global: bool = false,
    has_session: bool = false,
    has_agent_override: bool = false,
    has_extra: bool = false,
    invalid: ?[]const u8 = null,
};

fn hasAgentEntry(v: J, name: []const u8) bool {
    const agents = JS.get(v, "agents") orelse return false;
    if (agents != .object) return false;
    return (JS.get(agents, name) orelse .null) != .null or (JS.get(agents, "*") orelse .null) != .null;
}

fn policyLayersOf(p: ?Policy) []const RuleSet {
    return if (p) |x| x.layers else &.{};
}

/// Effective policy = global settings ∩ session config ∩ extra (definition/child/racer) layers.
/// Malformed configured permissions fail closed (deny), never open.
pub fn loadEffective(io: Io, a: Allocator, cfg_j: J, agent_name: []const u8, extra: Policy) Effective {
    var layers: std.ArrayList(RuleSet) = .empty;
    defer layers.deinit(a);
    var eff = Effective{ .policy = .{}, .agent = agent_name };
    var invalid_buf: std.ArrayList(u8) = .empty;
    defer invalid_buf.deinit(a);

    const global_settings = settings.loadSettings(io, a);
    const global_perms = JS.get(global_settings, "permissions") orelse .null;
    if (global_perms != .null) {
        eff.has_global = true;
        if (hasAgentEntry(global_perms, agent_name)) eff.has_agent_override = true;
        if (parsePolicy(a, global_perms, agent_name) catch |e| blk: {
            invalid_buf.appendSlice(a, "global permissions invalid: ") catch {};
            invalid_buf.appendSlice(a, @errorName(e)) catch {};
            const deny = Policy.denyAll(a) catch Policy.empty();
            break :blk deny;
        }) |gp| layers.appendSlice(a, gp.layers) catch {};
    }
    const session_perms = JS.get(cfg_j, "permissions") orelse .null;
    if (session_perms != .null) {
        eff.has_session = true;
        if (hasAgentEntry(session_perms, agent_name)) eff.has_agent_override = true;
        if (parsePolicy(a, session_perms, agent_name) catch |e| blk: {
            if (invalid_buf.items.len != 0) invalid_buf.appendSlice(a, "; ") catch {};
            invalid_buf.appendSlice(a, "session permissions invalid: ") catch {};
            invalid_buf.appendSlice(a, @errorName(e)) catch {};
            const deny = Policy.denyAll(a) catch Policy.empty();
            break :blk deny;
        }) |sp| layers.appendSlice(a, sp.layers) catch {};
    }
    if (extra.layers.len != 0) {
        eff.has_extra = true;
        layers.appendSlice(a, extra.layers) catch {};
    }
    eff.policy = .{ .layers = layers.toOwnedSlice(a) catch &.{} };
    if (invalid_buf.items.len != 0) {
        // Make sure even an OOM/layer-append failure keeps malformed config closed.
        const deny = Policy.denyAll(a) catch Policy.empty();
        eff.policy = Policy.intersect(a, eff.policy, deny) catch eff.policy;
        eff.invalid = a.dupe(u8, invalid_buf.items) catch "invalid permissions configuration";
    }
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    if (!eff.has_global and !eff.has_session and !eff.has_extra) {
        source.appendSlice(a, "builtin_default") catch {};
    } else {
        if (eff.has_global) source.appendSlice(a, "global") catch {};
        if (eff.has_session) {
            if (source.items.len != 0) source.appendSlice(a, "+") catch {};
            source.appendSlice(a, "session") catch {};
        }
        if (eff.has_agent_override) {
            if (source.items.len != 0) source.appendSlice(a, "+") catch {};
            source.appendSlice(a, "agent") catch {};
        }
        if (eff.has_extra) {
            if (source.items.len != 0) source.appendSlice(a, "+") catch {};
            source.appendSlice(a, "definition") catch {};
        }
    }
    eff.source = source.toOwnedSlice(a) catch "default";
    return eff;
}

pub fn evaluate(io: Io, a: Allocator, cfg_j: J, agent_name: []const u8, extra: Policy, tool: []const u8) Decision {
    const eff = loadEffective(io, a, cfg_j, agent_name, extra);
    return eff.policy.evaluate(a, tool);
}

pub fn approvalTimeout(cfg_j: J) f64 {
    const raw = JS.numberField(cfg_j, "approval_timeout_s");
    if (raw) |x| {
        if (std.math.isFinite(x) and x >= MIN_TIMEOUT_S and x <= MAX_TIMEOUT_S) return x;
    }
    return DEFAULT_TIMEOUT_S;
}

pub fn profileName(eff: Effective) []const u8 {
    if (eff.invalid != null) return "invalid_deny";
    if (eff.policy.layers.len == 0) return "legacy_allow";
    if (eff.policy.defaultDecision() == .deny) {
        if (eff.policy.hasRules()) return "deny_with_allowlist" else return "deny_all";
    }
    if (eff.policy.defaultDecision() == .ask) return "ask_by_default";
    return if (eff.policy.hasRules()) "restricted_allow" else "allow";
}

/// Copy a global settings object as a session-less config view: keeps sandbox/timeout/credential
/// metadata but removes the global `permissions` key so it is not reported as a session layer.
pub fn globalConfigView(a: Allocator, settings_j: J) J {
    var c = JS.clone(a, settings_j) catch return JS.obj();
    if (c == .object) _ = c.object.orderedRemove("permissions");
    return c;
}

pub fn diagnosticsJ(io: Io, a: Allocator, cfg_j: J, agent_name: []const u8, extra: Policy) J {
    const eff = loadEffective(io, a, cfg_j, agent_name, extra);
    var o = JS.obj();
    JS.putStr(a, &o, "profile", profileName(eff)) catch {};
    JS.putStr(a, &o, "default", eff.policy.defaultDecision().name()) catch {};
    JS.putStr(a, &o, "agent", eff.agent) catch {};
    JS.putStr(a, &o, "policy_source", eff.source) catch {};
    var sources = JS.arr(a);
    if (eff.has_global) sources.array.append(JS.str("global")) catch {};
    if (eff.has_session) sources.array.append(JS.str("session")) catch {};
    if (eff.has_agent_override) sources.array.append(JS.str("agent")) catch {};
    if (eff.has_extra) sources.array.append(JS.str("definition")) catch {};
    if (sources.array.items.len == 0) sources.array.append(JS.str("builtin_default")) catch {};
    JS.put(a, &o, "sources", sources) catch {};
    JS.putBool(a, &o, "valid", eff.invalid == null) catch {};
    if (eff.invalid) |m| JS.putStr(a, &o, "error", m) catch {};
    var allow: usize = 0;
    var ask: usize = 0;
    var deny: usize = 0;
    eff.policy.diagnosticsCount(&allow, &ask, &deny);
    var counts = JS.obj();
    JS.putInt(a, &counts, "allow", @intCast(allow)) catch {};
    JS.putInt(a, &counts, "ask", @intCast(ask)) catch {};
    JS.putInt(a, &counts, "deny", @intCast(deny)) catch {};
    JS.put(a, &o, "rule_counts", counts) catch {};
    var approval = JS.obj();
    JS.putStr(a, &approval, "broker", "file") catch {};
    JS.putFloat(a, &approval, "timeout_s", approvalTimeout(cfg_j)) catch {};
    JS.put(a, &o, "approval", approval) catch {};
    // Key/masked state only: never emit credential values or request headers.
    var keys = JS.obj();
    JS.putStr(a, &keys, "api_key_env", if (env.isSet(JS.string(cfg_j, "api_key_env") orelse "OPENAI_API_KEY")) "set" else "unset") catch {};
    JS.putStr(a, &keys, "auth", JS.string(cfg_j, "auth") orelse "auto") catch {};
    JS.put(a, &o, "credential_state", keys) catch {};
    const sb = sandbox.parse(JS.get(cfg_j, "sandbox_profile") orelse .null);
    JS.put(a, &o, "confinement", sandbox.reportJ(a, sb) catch JS.obj()) catch {};
    return o;
}

pub const PromptDecision = enum { approved, denied, canceled, unavailable };

/// Optional synchronous prompt used by interactive TUIs. Returning `.unavailable` lets the caller
/// fall back to waiting on the file broker (used by tests and embedders that only observe events).
pub const Prompt = struct {
    ctx: *anyopaque,
    ask: *const fn (ctx: *anyopaque, a: Allocator, ap: Approval) PromptDecision,
};

pub const ApprovalVerdict = union(enum) {
    allowed,
    rejected: []const u8,
    cancelled,
};

// ---- approval broker --------------------------------------------------------------------------------------- //

pub const ApprovalState = enum {
    pending,
    approved,
    denied,
    timed_out,
    canceled,

    pub fn parse(s: []const u8) ?ApprovalState {
        if (std.mem.eql(u8, s, "pending")) return .pending;
        if (std.mem.eql(u8, s, "approved")) return .approved;
        if (std.mem.eql(u8, s, "denied")) return .denied;
        if (std.mem.eql(u8, s, "timed_out")) return .timed_out;
        if (std.mem.eql(u8, s, "canceled")) return .canceled;
        return null;
    }

    pub fn name(self: ApprovalState) []const u8 {
        return switch (self) {
            .pending => "pending",
            .approved => "approved",
            .denied => "denied",
            .timed_out => "timed_out",
            .canceled => "canceled",
        };
    }

    pub fn terminal(self: ApprovalState) bool {
        return self != .pending;
    }
};

pub const Approval = struct {
    id: []const u8 = "",
    session: []const u8 = "",
    agent: []const u8 = "default",
    tool: []const u8 = "",
    digest: []const u8 = "",
    preview: []const u8 = "",
    state: ApprovalState = .pending,
    created_at: f64 = 0,
    expires_at: f64 = 0,
    decided_at: ?f64 = null,
    decided_by: []const u8 = "",
    reason: []const u8 = "",
};

pub fn approvalsDir(a: Allocator) ![]u8 {
    const home = try env.freehandHome(a);
    return std.fs.path.join(a, &.{ home, "approvals" });
}

fn approvalsLockPath(a: Allocator) ![]u8 {
    const dir = try approvalsDir(a);
    return std.fs.path.join(a, &.{ dir, ".lock" });
}

fn validId(id: []const u8) bool {
    if (id.len < 8 or id.len > 80) return false;
    for (id) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    }
    return true;
}

fn approvalPath(a: Allocator, id: []const u8) ![]u8 {
    const dir = try approvalsDir(a);
    return std.fmt.allocPrint(a, "{s}/{s}.json", .{ dir, id });
}

fn lockApprovals(io: Io, a: Allocator) !?fsutil.FileLock {
    const dir = try approvalsDir(a);
    fsutil.makePath(io, dir);
    return fsutil.acquireLock(io, try approvalsLockPath(a), true);
}

fn canonicalInto(out: *std.ArrayList(u8), a: Allocator, v: J) !void {
    switch (v) {
        .object => |obj| {
            try out.append(a, '{');
            const keys = try a.alloc([]const u8, obj.count());
            var it = obj.iterator();
            var n: usize = 0;
            while (it.next()) |e| : (n += 1) keys[n] = e.key_ptr.*;
            std.mem.sort([]const u8, keys, {}, struct {
                fn less(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.lessThan(u8, x, y);
                }
            }.less);
            for (keys, 0..) |k, i| {
                if (i != 0) try out.append(a, ',');
                const ks = try JS.compact(a, JS.str(k));
                try out.appendSlice(a, ks);
                try out.append(a, ':');
                try canonicalInto(out, a, JS.get(v, k).?);
            }
            try out.append(a, '}');
        },
        .array => |arr| {
            try out.append(a, '[');
            for (arr.items, 0..) |it, i| {
                if (i != 0) try out.append(a, ',');
                try canonicalInto(out, a, it);
            }
            try out.append(a, ']');
        },
        else => {
            const s = try JS.compact(a, v);
            try out.appendSlice(a, s);
        },
    }
}

/// Stable JSON with recursively sorted object keys, used for call-digest binding.
pub fn canonicalArgs(a: Allocator, args: J) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try canonicalInto(&out, a, args);
    return out.toOwnedSlice(a);
}

fn digestField(h: *std.crypto.hash.sha2.Sha256, name: []const u8, value: []const u8) void {
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, @intCast(name.len), .big);
    h.update(&len_buf);
    h.update(name);
    std.mem.writeInt(u64, &len_buf, @intCast(value.len), .big);
    h.update(&len_buf);
    h.update(value);
}

/// Bind an approval to exactly one session + agent + tool + normalized argument object.
pub fn callDigest(a: Allocator, session: []const u8, agent: []const u8, tool: []const u8, args: J) ![]u8 {
    const canonical = try canonicalArgs(a, args);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    digestField(&h, "v", "approval-call-v1");
    digestField(&h, "session", session);
    digestField(&h, "agent", agent);
    digestField(&h, "tool", tool);
    digestField(&h, "args", canonical);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.allocPrint(a, "{x}", .{digest});
}

fn sensitiveKey(key: []const u8) bool {
    var lower_buf: [128]u8 = undefined;
    const n = @min(key.len, lower_buf.len);
    for (key[0..n], 0..) |c, i| lower_buf[i] = std.ascii.toLower(c);
    const k = lower_buf[0..n];
    const needles = [_][]const u8{ "secret", "token", "password", "passwd", "api_key", "apikey", "authorization", "credential", "private_key", "cookie", "header" };
    for (needles) |needle| if (std.mem.indexOf(u8, k, needle) != null) return true;
    return false;
}

/// Bounded, redacted preview for approval UI/notifications. The full call is bound by digest only.
pub fn previewArgs(a: Allocator, tool: []const u8, args: J) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    if (args != .object) {
        try out.appendSlice(a, try JS.compact(a, args));
    } else {
        try out.append(a, '{');
        var it = args.object.iterator();
        var first = true;
        while (it.next()) |e| {
            if (!first) try out.append(a, ',');
            first = false;
            try out.appendSlice(a, try JS.compact(a, JS.str(e.key_ptr.*)));
            try out.append(a, ':');
            if (sensitiveKey(e.key_ptr.*)) {
                try out.appendSlice(a, "\"[redacted]\"");
            } else {
                try out.appendSlice(a, try JS.compact(a, e.value_ptr.*));
            }
            if (out.items.len >= MAX_PREVIEW_CHARS) break;
        }
        try out.append(a, '}');
    }
    _ = tool;
    return a.dupe(u8, compaction.utf8Take(out.items, MAX_PREVIEW_CHARS));
}

fn approvalToJ(a: Allocator, ap: Approval) !J {
    var o = JS.obj();
    try JS.putStr(a, &o, "id", ap.id);
    try JS.putStr(a, &o, "session", ap.session);
    try JS.putStr(a, &o, "agent", ap.agent);
    try JS.putStr(a, &o, "tool", ap.tool);
    try JS.putStr(a, &o, "digest", ap.digest);
    try JS.putStr(a, &o, "preview", ap.preview);
    try JS.putStr(a, &o, "state", ap.state.name());
    try JS.putFloat(a, &o, "created_at", ap.created_at);
    try JS.putFloat(a, &o, "expires_at", ap.expires_at);
    if (ap.decided_at) |x| try JS.putFloat(a, &o, "decided_at", x) else try JS.putNull(a, &o, "decided_at");
    try JS.putStr(a, &o, "decided_by", ap.decided_by);
    try JS.putStr(a, &o, "reason", ap.reason);
    return o;
}

fn approvalFromJ(v: J) Approval {
    var ap = Approval{};
    ap.id = JS.string(v, "id") orelse "";
    ap.session = JS.string(v, "session") orelse "";
    ap.agent = JS.string(v, "agent") orelse "default";
    ap.tool = JS.string(v, "tool") orelse "";
    ap.digest = JS.string(v, "digest") orelse "";
    ap.preview = JS.string(v, "preview") orelse "";
    ap.state = ApprovalState.parse(JS.string(v, "state") orelse "pending") orelse .pending;
    ap.created_at = JS.numberField(v, "created_at") orelse 0;
    ap.expires_at = JS.numberField(v, "expires_at") orelse 0;
    ap.decided_at = JS.numberField(v, "decided_at");
    ap.decided_by = JS.string(v, "decided_by") orelse "";
    ap.reason = JS.string(v, "reason") orelse "";
    return ap;
}

fn readApprovalUnlocked(io: Io, a: Allocator, id: []const u8) ?Approval {
    if (!validId(id)) return null;
    const path = approvalPath(a, id) catch return null;
    const v = fsutil.readJson(io, a, path) orelse return null;
    if (v != .object) return null;
    return approvalFromJ(v);
}

fn writeApprovalUnlocked(io: Io, a: Allocator, ap: Approval) !void {
    const path = try approvalPath(a, ap.id);
    try fsutil.atomicWriteJson(io, a, path, try approvalToJ(a, ap), 0o600);
}

fn expireIfNeededUnlocked(io: Io, a: Allocator, ap: *Approval, now: f64) bool {
    if (ap.state == .pending and ap.expires_at > 0 and now >= ap.expires_at) {
        ap.state = .timed_out;
        ap.decided_at = now;
        ap.decided_by = "system";
        ap.reason = "approval expired";
        writeApprovalUnlocked(io, a, ap.*) catch {};
        return true;
    }
    return false;
}

pub const OpenOptions = struct {
    session: []const u8,
    agent: []const u8 = "default",
    tool: []const u8,
    args: J,
    timeout_s: f64 = DEFAULT_TIMEOUT_S,
};

pub const OpenResult = union(enum) {
    ok: Approval,
    err: []const u8,
};

/// Create a pending approval request. No decision is accepted before the request exists.
pub fn openApproval(io: Io, a: Allocator, opts: OpenOptions) OpenResult {
    if (opts.tool.len == 0 or opts.session.len == 0) return .{ .err = "approval request needs session and tool" };
    const timeout = if (std.math.isFinite(opts.timeout_s) and opts.timeout_s >= MIN_TIMEOUT_S and opts.timeout_s <= MAX_TIMEOUT_S) opts.timeout_s else DEFAULT_TIMEOUT_S;
    const now = core.now();
    var guard = (lockApprovals(io, a) catch return .{ .err = "cannot lock approval store" }) orelse return .{ .err = "cannot lock approval store" };
    defer guard.release();
    var id: []const u8 = "";
    var tries: usize = 0;
    while (tries < 5) : (tries += 1) {
        const hex = core.randomHex(io, a, 12) catch return .{ .err = "cannot allocate approval id" };
        id = std.fmt.allocPrint(a, "apr-{s}", .{hex}) catch return .{ .err = "cannot allocate approval id" };
        const path = approvalPath(a, id) catch return .{ .err = "cannot allocate approval path" };
        if (!fsutil.exists(io, path)) break;
        id = "";
    }
    if (id.len == 0) return .{ .err = "could not create a unique approval id" };
    const digest = callDigest(a, opts.session, opts.agent, opts.tool, opts.args) catch return .{ .err = "cannot hash approval call" };
    const preview = previewArgs(a, opts.tool, opts.args) catch return .{ .err = "cannot summarize approval call" };
    const ap = Approval{
        .id = id,
        .session = a.dupe(u8, opts.session) catch return .{ .err = "out of memory" },
        .agent = a.dupe(u8, opts.agent) catch return .{ .err = "out of memory" },
        .tool = a.dupe(u8, opts.tool) catch return .{ .err = "out of memory" },
        .digest = digest,
        .preview = preview,
        .state = .pending,
        .created_at = now,
        .expires_at = now + timeout,
    };
    writeApprovalUnlocked(io, a, ap) catch |e| return .{ .err = std.fmt.allocPrint(a, "cannot persist approval request: {s}", .{@errorName(e)}) catch "cannot persist approval request" };
    return .{ .ok = ap };
}

pub fn requestToJ(a: Allocator, ap: Approval) J {
    var o = approvalToJ(a, ap) catch JS.obj();
    // Notifications carry display fields only; the digest binds the decision, no raw args are persisted.
    JS.putStr(a, &o, "type", "approval_request") catch {};
    return o;
}

pub fn getApproval(io: Io, a: Allocator, id: []const u8) ?Approval {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const tmp = arena.allocator();
    var guard = (lockApprovals(io, tmp) catch return null) orelse return null;
    defer guard.release();
    var ap = readApprovalUnlocked(io, tmp, id) orelse return null;
    _ = expireIfNeededUnlocked(io, tmp, &ap, core.now());
    return cloneApproval(a, ap);
}

fn cloneApproval(a: Allocator, ap: Approval) Approval {
    return .{
        .id = a.dupe(u8, ap.id) catch ap.id,
        .session = a.dupe(u8, ap.session) catch ap.session,
        .agent = a.dupe(u8, ap.agent) catch ap.agent,
        .tool = a.dupe(u8, ap.tool) catch ap.tool,
        .digest = a.dupe(u8, ap.digest) catch ap.digest,
        .preview = a.dupe(u8, ap.preview) catch ap.preview,
        .state = ap.state,
        .created_at = ap.created_at,
        .expires_at = ap.expires_at,
        .decided_at = ap.decided_at,
        .decided_by = a.dupe(u8, ap.decided_by) catch ap.decided_by,
        .reason = a.dupe(u8, ap.reason) catch ap.reason,
    };
}

pub const DecideResult = union(enum) { ok: Approval, err: []const u8 };

/// Resolve one pending approval. Only `.approved`, `.denied`, or `.canceled` are accepted input.
/// A terminal request cannot be decided again (no reuse/double-approval).
pub fn decideApproval(io: Io, a: Allocator, id: []const u8, decision: ApprovalState, actor: []const u8, reason: []const u8) DecideResult {
    if (decision != .approved and decision != .denied and decision != .canceled) return .{ .err = "decision must be approved, denied, or canceled" };
    if (!validId(id)) return .{ .err = "invalid approval id" };
    var guard = (lockApprovals(io, a) catch return .{ .err = "cannot lock approval store" }) orelse return .{ .err = "cannot lock approval store" };
    defer guard.release();
    var ap = readApprovalUnlocked(io, a, id) orelse return .{ .err = "approval not found" };
    const now = core.now();
    _ = expireIfNeededUnlocked(io, a, &ap, now);
    if (ap.state != .pending) return .{ .err = std.fmt.allocPrint(a, "approval is already {s}", .{ap.state.name()}) catch "approval is already resolved" };
    ap.state = decision;
    ap.decided_at = now;
    ap.decided_by = a.dupe(u8, compaction.utf8Take(actor, 80)) catch "user";
    ap.reason = a.dupe(u8, compaction.utf8Take(reason, 400)) catch "";
    writeApprovalUnlocked(io, a, ap) catch |e| return .{ .err = std.fmt.allocPrint(a, "cannot save approval decision: {s}", .{@errorName(e)}) catch "cannot save approval decision" };
    return .{ .ok = ap };
}

/// Verify that a resolved approval still binds the exact session/agent/tool/args call and is unexpired.
pub fn matchesApproval(a: Allocator, ap: Approval, session: []const u8, agent: []const u8, tool: []const u8, args: J) bool {
    if (ap.state != .approved) return false;
    if (!std.mem.eql(u8, ap.session, session) or !std.mem.eql(u8, ap.agent, agent) or !std.mem.eql(u8, ap.tool, tool)) return false;
    const digest = callDigest(a, session, agent, tool, args) catch return false;
    return std.mem.eql(u8, ap.digest, digest) and core.now() < ap.expires_at;
}

pub fn waitApproval(io: Io, a: Allocator, id: []const u8, expected: OpenOptions) ApprovalState {
    _ = a;
    var failed_arc = false;
    while (true) {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const tmp = arena.allocator();
        if (core.requested()) {
            const cur = getApproval(io, tmp, id);
            if (cur) |c| {
                if (c.state == .pending) {
                    _ = decideApproval(io, tmp, id, .canceled, "system", "canceled by user");
                }
            }
            return .canceled;
        }
        const cur = getApproval(io, tmp, id) orelse return .canceled;
        if (cur.state != .pending) {
            if (cur.state == .approved) {
                if (!matchesApproval(tmp, cur, expected.session, expected.agent, expected.tool, expected.args)) return .denied;
            }
            return cur.state;
        }
        io.sleep(.fromMilliseconds(25), .awake) catch {
            if (failed_arc) return .timed_out;
            failed_arc = true;
        };
    }
}

/// List approvals (newest first after pruning invalid files). Expired pending requests are
/// transitioned to timed_out before reporting. `session_filter` empty means all sessions.
pub fn listApprovals(io: Io, a: Allocator, session_filter: []const u8, status_filter: []const u8) []Approval {
    var out: std.ArrayList(Approval) = .empty;
    var guard = (lockApprovals(io, a) catch return &.{}) orelse return &.{};
    defer guard.release();
    const now = core.now();
    const dir_path = approvalsDir(a) catch return &.{};
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (out.items.len >= 200) break;
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".json")) continue;
        const id = e.name[0 .. e.name.len - ".json".len];
        if (!validId(id)) continue;
        var ap = readApprovalUnlocked(io, a, id) orelse continue;
        _ = expireIfNeededUnlocked(io, a, &ap, now);
        if (session_filter.len != 0 and !std.mem.eql(u8, ap.session, session_filter)) continue;
        if (status_filter.len != 0 and !std.mem.eql(u8, ap.state.name(), status_filter)) continue;
        out.append(a, ap) catch {};
    }
    // Newest first.
    std.mem.sort(Approval, out.items, {}, struct {
        fn less(_: void, x: Approval, y: Approval) bool {
            if (x.created_at != y.created_at) return x.created_at > y.created_at;
            return std.mem.lessThan(u8, x.id, y.id);
        }
    }.less);
    return out.toOwnedSlice(a) catch &.{};
}

pub fn approvalsListJ(a: Allocator, approvals: []const Approval) J {
    var arr = JS.arr(a);
    for (approvals) |ap| arr.array.append(approvalToJ(a, ap) catch continue) catch {};
    return arr;
}

// ---- tests ------------------------------------------------------------------------------------------------- //

test "decision precedence and monotonic intersection property" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const P = struct {
        fn one(a_: Allocator, default: Decision, r: []const Rule) !Policy {
            const layer = try a_.alloc(RuleSet, 1);
            layer[0] = .{ .default = default, .rules = r };
            return .{ .layers = layer };
        }
    };
    const wildcard_deny = [_]Rule{.{ .kind = .wildcard, .decision = .deny, .tool = "*" }};
    const tool_allow = [_]Rule{.{ .kind = .tool, .decision = .allow, .tool = "read" }};
    const tool_ask = [_]Rule{.{ .kind = .tool, .decision = .ask, .tool = "bash" }};
    const exact_allow_and_deny = [_]Rule{
        .{ .kind = .tool, .decision = .allow, .tool = "bash" },
        .{ .kind = .tool, .decision = .deny, .tool = "bash" },
    };
    const p1 = try P.one(a, .allow, &wildcard_deny);
    const p2 = try P.one(a, .allow, &tool_ask);
    const combined = try Policy.intersect(a, p1, p2);
    try std.testing.expectEqual(Decision.deny, combined.evaluate(a, "bash"));
    try std.testing.expectEqual(Decision.deny, combined.evaluate(a, "read"));
    // Allow does not beat deny at the same specificity.
    const p3 = try P.one(a, .allow, &exact_allow_and_deny);
    try std.testing.expectEqual(Decision.deny, p3.evaluate(a, "bash"));
    // Specific allow beats a broad wildcard default within one layer.
    const p4 = try P.one(a, .deny, &tool_allow);
    try std.testing.expectEqual(Decision.allow, p4.evaluate(a, "read"));
    try std.testing.expectEqual(Decision.deny, p4.evaluate(a, "bash"));
    // Exhaustive finite property: intersecting any two policies never yields allow where either
    // side was ask/deny.
    const decisions = [_]Decision{ .allow, .ask, .deny };
    const tools = [_][]const u8{ "bash", "read", "write", "mcp__srv__list" };
    for (decisions) |d1| for (decisions) |d2| for (decisions) |d3| for (decisions) |d4| {
        const r1 = [_]Rule{.{ .kind = .tool, .decision = d1, .tool = "bash" }};
        const r2 = [_]Rule{.{ .kind = .tool, .decision = d2, .tool = "read" }};
        const r3 = [_]Rule{.{ .kind = .tool, .decision = d3, .tool = "bash" }};
        const r4 = [_]Rule{.{ .kind = .tool, .decision = d4, .tool = "read" }};
        const x = try P.one(a, .allow, &r1);
        _ = x;
        const xa = try Policy.intersect(a, try P.one(a, .allow, &r1), try P.one(a, .allow, &r2));
        const ya = try Policy.intersect(a, try P.one(a, .allow, &r3), try P.one(a, .allow, &r4));
        const both = try Policy.intersect(a, xa, ya);
        for (tools) |t| {
            const dx = xa.evaluate(a, t);
            const dy = ya.evaluate(a, t);
            const db = both.evaluate(a, t);
            try std.testing.expectEqual(Decision.restrict(dx, dy), db);
            if (dx != .allow or dy != .allow) try std.testing.expect(db != .allow);
        }
    };
}

test "policy parser: scopes, MCP server/tool rules, and fail closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const perms = try JS.parse(a,
        \\{"default":"allow","tools":{"bash":"ask","write":"deny"},
        \\ "mcp":{"docs":{"default":"ask","tools":{"search":"allow","delete":"deny"}},"blocked":"deny"},
        \\ "agents":{"reader":{"tools":{"bash":"deny"}},"*":{"tools":{"write":"ask"}}}}
    );
    const default_p = (try parsePolicy(a, perms, "default")).?;
    try std.testing.expectEqual(Decision.ask, default_p.evaluate(a, "bash"));
    try std.testing.expectEqual(Decision.deny, default_p.evaluate(a, "write"));
    try std.testing.expectEqual(Decision.allow, default_p.evaluate(a, "read"));
    try std.testing.expectEqual(Decision.ask, default_p.evaluate(a, "mcp__docs__list"));
    try std.testing.expectEqual(Decision.allow, default_p.evaluate(a, "mcp__docs__search"));
    try std.testing.expectEqual(Decision.deny, default_p.evaluate(a, "mcp__docs__delete"));
    try std.testing.expectEqual(Decision.deny, default_p.evaluate(a, "mcp__blocked__anything"));
    // Agent named layer is intersected: it denies bash and cannot loosen the base write=deny.
    const reader = (try parsePolicy(a, perms, "reader")).?;
    try std.testing.expectEqual(Decision.deny, reader.evaluate(a, "bash"));
    try std.testing.expectEqual(Decision.deny, reader.evaluate(a, "write"));
    // A malicious/unknown tool name simply falls through to default; descriptors cannot add rules.
    try std.testing.expectEqual(Decision.allow, default_p.evaluate(a, "mcp__unknown__tool"));
    // A tools map without an explicit server default must not implicitly allow the rest of the server.
    const deny_mcp = try JS.parse(a, "{\"default\":\"deny\",\"mcp\":{\"docs\":{\"tools\":{\"search\":\"allow\"}}}}");
    const dm = (try parsePolicy(a, deny_mcp, null)).?;
    try std.testing.expectEqual(Decision.allow, dm.evaluate(a, "mcp__docs__search"));
    try std.testing.expectEqual(Decision.deny, dm.evaluate(a, "mcp__docs__other"));
    try std.testing.expectError(error.InvalidPermissions, parsePolicy(a, JS.str("allow"), null));
    const bad = try JS.parse(a, "{\"tools\":{\"bash\":\"sometimes\"}}");
    try std.testing.expectError(error.InvalidDecision, parsePolicy(a, bad, null));
}

test "call digest normalization, approval states, binding and preview redaction" {
    const io = std.testing.io;
    const rnd = try core.randomHex(io, std.testing.allocator, 6);
    defer std.testing.allocator.free(rnd);
    const home = try std.fmt.allocPrint(std.testing.allocator, "/tmp/tokencode-perm-test-{s}", .{rnd});
    defer std.testing.allocator.free(home);
    fsutil.removeTree(io, home);
    fsutil.makePath(io, home);
    defer fsutil.removeTree(io, home);
    const old_home = env.test_home_override;
    env.test_home_override = home;
    defer env.test_home_override = old_home;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args1 = try JS.parse(a, "{\"b\":2,\"a\":{\"y\":1,\"x\":\"hi\"}}");
    const args2 = try JS.parse(a, "{\"a\":{\"x\":\"hi\",\"y\":1},\"b\":2}");
    const args3 = try JS.parse(a, "{\"a\":{\"x\":\"bye\",\"y\":1},\"b\":2}");
    try std.testing.expectEqualStrings(try canonicalArgs(a, args1), try canonicalArgs(a, args2));
    const d1 = try callDigest(a, "sess-1", "default", "write", args1);
    const d2 = try callDigest(a, "sess-1", "default", "write", args2);
    const d3 = try callDigest(a, "sess-2", "default", "write", args1);
    const d4 = try callDigest(a, "sess-1", "reader", "write", args1);
    const d5 = try callDigest(a, "sess-1", "default", "edit", args1);
    const d6 = try callDigest(a, "sess-1", "default", "write", args3);
    try std.testing.expectEqualStrings(d1, d2);
    try std.testing.expect(!std.mem.eql(u8, d1, d3));
    try std.testing.expect(!std.mem.eql(u8, d1, d4));
    try std.testing.expect(!std.mem.eql(u8, d1, d5));
    try std.testing.expect(!std.mem.eql(u8, d1, d6));
    const prev = try previewArgs(a, "bash", try JS.parse(a, "{\"command\":\"ls\",\"api_token\":\"secret-value\"}"));
    try std.testing.expect(std.mem.indexOf(u8, prev, "secret-value") == null);
    try std.testing.expect(std.mem.indexOf(u8, prev, "\"ls\"") != null);

    const opened = openApproval(io, a, .{ .session = "sess-1", .agent = "default", .tool = "write", .args = args1, .timeout_s = 30 });
    const ap = switch (opened) {
        .ok => |x| x,
        .err => |m| {
            std.debug.print("approval error: {s}\n", .{m});
            return error.ApprovalTestFailed;
        },
    };
    try std.testing.expectEqual(ApprovalState.pending, ap.state);
    try std.testing.expect(matchesApproval(a, Approval{ .state = .approved, .session = ap.session, .agent = ap.agent, .tool = ap.tool, .digest = ap.digest, .expires_at = ap.expires_at }, "sess-1", "default", "write", args2));
    try std.testing.expect(!matchesApproval(a, .{ .state = .approved, .session = ap.session, .agent = ap.agent, .tool = ap.tool, .digest = ap.digest, .expires_at = ap.expires_at }, "sess-2", "default", "write", args2));
    try std.testing.expect(!matchesApproval(a, .{ .state = .approved, .session = ap.session, .agent = ap.agent, .tool = ap.tool, .digest = ap.digest, .expires_at = ap.expires_at }, "sess-1", "default", "edit", args2));
    // A pending request cannot be consumed as an approval.
    try std.testing.expect(!matchesApproval(a, ap, "sess-1", "default", "write", args1));
    const decided = switch (decideApproval(io, a, ap.id, .approved, "test", "ok")) {
        .ok => |x| x,
        .err => |m| {
            std.debug.print("approval error: {s}\n", .{m});
            return error.ApprovalTestFailed;
        },
    };
    try std.testing.expectEqual(ApprovalState.approved, decided.state);
    // Terminal requests cannot be re-decided (no reuse).
    try std.testing.expect(decideApproval(io, a, ap.id, .denied, "test", "") == .err);
    const listed = listApprovals(io, a, "sess-1", "");
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqual(ApprovalState.approved, listed[0].state);
    try std.testing.expectEqual(@as(usize, 0), listApprovals(io, a, "other", "").len);

    // Expiry: pending request times out and cannot later be approved.
    const short = OpenOptions{ .session = "sess-1", .agent = "default", .tool = "bash", .args = JS.obj(), .timeout_s = MIN_TIMEOUT_S };
    const opened2 = openApproval(io, a, short);
    const ap2 = switch (opened2) {
        .ok => |x| x,
        .err => |m| {
            std.debug.print("approval error: {s}\n", .{m});
            return error.ApprovalTestFailed;
        },
    };
    io.sleep(.fromMilliseconds(80), .awake) catch {};
    const state2 = waitApproval(io, a, ap2.id, short);
    try std.testing.expectEqual(ApprovalState.timed_out, state2);
    try std.testing.expect(decideApproval(io, a, ap2.id, .approved, "test", "") == .err);
}

test "definition policy intersection restricts child/racer tools" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tools = [_][]const u8{ "read", "write", "bash" };
    const d = try policyForDefinition(a, null, &tools, false);
    try std.testing.expectEqual(Decision.allow, d.evaluate(a, "read"));
    try std.testing.expectEqual(Decision.deny, d.evaluate(a, "git_commit"));
    const ro = try policyForDefinition(a, null, &tools, true);
    try std.testing.expectEqual(Decision.deny, ro.evaluate(a, "write"));
    try std.testing.expectEqual(Decision.deny, ro.evaluate(a, "bash"));
    try std.testing.expectEqual(Decision.allow, ro.evaluate(a, "read"));
    const parent = ro;
    const child = try Policy.intersect(a, parent, try policyForDefinition(a, null, &tools, false));
    try std.testing.expectEqual(Decision.deny, child.evaluate(a, "write"));
    const extra = try JS.parse(a, "{\"tools\":{\"read\":\"ask\"}}");
    const restricted = try policyForDefinition(a, extra, &tools, false);
    try std.testing.expectEqual(Decision.ask, restricted.evaluate(a, "read"));
}

test "effective policy intersects global, session, agent and fails closed on malformed rules" {
    const io = std.testing.io;
    const rnd = try core.randomHex(io, std.testing.allocator, 6);
    defer std.testing.allocator.free(rnd);
    const home = try std.fmt.allocPrint(std.testing.allocator, "/tmp/tokencode-perm-eff-{s}", .{rnd});
    defer std.testing.allocator.free(home);
    fsutil.removeTree(io, home);
    fsutil.makePath(io, home);
    defer fsutil.removeTree(io, home);
    const old_home = env.test_home_override;
    env.test_home_override = home;
    defer env.test_home_override = old_home;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const global_cfg = try JS.parse(a, "{\"permissions\":{\"tools\":{\"bash\":\"ask\",\"write\":\"deny\"},\"mcp\":{\"docs\":\"ask\"}}}");
    try fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ home, "config.json" }), JS.default(a, global_cfg) catch "", null);
    // Session tries to loosen global write=deny to allow; intersection keeps deny.
    const session_cfg = try JS.parse(a, "{\"permissions\":{\"tools\":{\"write\":\"allow\",\"read\":\"ask\"},\"agents\":{\"reader\":{\"tools\":{\"read\":\"deny\"}}}}}");
    const eff = loadEffective(io, a, session_cfg, "default", .{});
    try std.testing.expectEqualStrings("global+session", eff.source);
    try std.testing.expectEqual(Decision.ask, eff.policy.evaluate(a, "bash"));
    try std.testing.expectEqual(Decision.deny, eff.policy.evaluate(a, "write"));
    try std.testing.expectEqual(Decision.ask, eff.policy.evaluate(a, "read"));
    try std.testing.expectEqual(Decision.ask, eff.policy.evaluate(a, "mcp__docs__search"));
    const eff_reader = loadEffective(io, a, session_cfg, "reader", .{});
    try std.testing.expect(eff_reader.has_agent_override);
    try std.testing.expectEqual(Decision.deny, eff_reader.policy.evaluate(a, "read"));
    // Malformed session config fails closed (deny), even though global was permissive.
    const bad_session = try JS.parse(a, "{\"permissions\":{\"tools\":{\"bash\":\"sometimes\"}}}");
    const eff_bad = loadEffective(io, a, bad_session, "default", .{});
    try std.testing.expect(eff_bad.invalid != null);
    try std.testing.expectEqual(Decision.deny, eff_bad.policy.evaluate(a, "bash"));
    try std.testing.expectEqualStrings("invalid_deny", profileName(eff_bad));
}

test "broker wait returns approved once and canceled on interrupt" {
    const io = std.testing.io;
    const rnd = try core.randomHex(io, std.testing.allocator, 6);
    defer std.testing.allocator.free(rnd);
    const home = try std.fmt.allocPrint(std.testing.allocator, "/tmp/tokencode-perm-wait-{s}", .{rnd});
    defer std.testing.allocator.free(home);
    fsutil.removeTree(io, home);
    fsutil.makePath(io, home);
    defer fsutil.removeTree(io, home);
    const old_home = env.test_home_override;
    env.test_home_override = home;
    defer env.test_home_override = old_home;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args = try JS.parse(a, "{\"command\":\"echo ok\"}");
    const opts = OpenOptions{ .session = "sess-wait", .agent = "default", .tool = "bash", .args = args, .timeout_s = 5 };
    const ap = switch (openApproval(io, a, opts)) {
        .ok => |x| x,
        .err => return error.ApprovalTestFailed,
    };
    switch (decideApproval(io, a, ap.id, .approved, "test", "yes")) {
        .ok => {},
        .err => return error.ApprovalTestFailed,
    }
    try std.testing.expectEqual(ApprovalState.approved, waitApproval(io, a, ap.id, opts));
    // Reuse of the same approval under a different call/session is rejected.
    var other = opts;
    other.session = "other-session";
    try std.testing.expectEqual(ApprovalState.denied, waitApproval(io, a, ap.id, other));
    const ap2 = switch (openApproval(io, a, opts)) {
        .ok => |x| x,
        .err => return error.ApprovalTestFailed,
    };
    core.request();
    defer core.clear();
    try std.testing.expectEqual(ApprovalState.canceled, waitApproval(io, a, ap2.id, opts));
    core.clear();
    const after = getApproval(io, a, ap2.id).?;
    try std.testing.expectEqual(ApprovalState.canceled, after.state);
}
