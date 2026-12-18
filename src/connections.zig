//! Connection profiles (`connections` in config.json) and the services `tokencode login` knows.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const settings = @import("settings.zig");
const fsutil = @import("fsutil.zig");
const env = @import("env.zig");
const providers = @import("providers.zig");
const core = @import("core.zig");

pub const Service = struct {
    name: []const u8,
    label: []const u8,
    provider: []const u8,
    api_key_env: []const u8,
    api_base: []const u8,
    model: []const u8,
};

pub const SERVICES = [_]Service{
    .{ .name = "openai", .label = "OpenAI", .provider = "openai-responses", .api_key_env = "OPENAI_API_KEY", .api_base = "", .model = "" },
    .{ .name = "anthropic", .label = "Anthropic", .provider = "anthropic", .api_key_env = "ANTHROPIC_API_KEY", .api_base = "", .model = "" },
    .{ .name = "openrouter", .label = "OpenRouter", .provider = "openai-chat", .api_key_env = "OPENROUTER_API_KEY", .api_base = "https://openrouter.ai/api/v1", .model = "anthropic/claude-opus-5.5" },
    .{ .name = "gemini", .label = "Google Gemini", .provider = "openai-chat", .api_key_env = "GEMINI_API_KEY", .api_base = "https://generativelanguage.googleapis.com/v1beta/openai", .model = "gemini-4-neon" },
    .{ .name = "deepseek", .label = "DeepSeek", .provider = "openai-chat", .api_key_env = "DEEPSEEK_API_KEY", .api_base = "https://api.deepseek.com/v1", .model = "deepseek-v4-pro" },
    .{ .name = "kimi", .label = "Moonshot Kimi", .provider = "openai-chat", .api_key_env = "MOONSHOT_API_KEY", .api_base = "https://api.moonshot.ai/v1", .model = "kimi-k3.1-pro" },
    .{ .name = "kimi-cn", .label = "Moonshot Kimi (CN)", .provider = "openai-chat", .api_key_env = "MOONSHOT_API_KEY", .api_base = "https://api.moonshot.cn/v1", .model = "kimi-k3.1-pro" },
    .{ .name = "qwen", .label = "Alibaba Qwen", .provider = "openai-chat", .api_key_env = "DASHSCOPE_API_KEY", .api_base = "https://dashscope-intl.aliyuncs.com/compatible-mode/v1", .model = "qwen3.8-max" },
    .{ .name = "qwen-cn", .label = "Alibaba Qwen (CN)", .provider = "openai-chat", .api_key_env = "DASHSCOPE_API_KEY", .api_base = "https://dashscope.aliyuncs.com/compatible-mode/v1", .model = "qwen3.8-max" },
    .{ .name = "zai", .label = "Z.ai GLM", .provider = "openai-chat", .api_key_env = "ZAI_API_KEY", .api_base = "https://api.z.ai/api/paas/v4", .model = "glm-5.3" },
    .{ .name = "zhipu", .label = "Zhipu GLM (CN)", .provider = "openai-chat", .api_key_env = "ZHIPU_API_KEY", .api_base = "https://open.bigmodel.cn/api/paas/v4", .model = "glm-5.3" },
    .{ .name = "minimax", .label = "MiniMax", .provider = "openai-chat", .api_key_env = "MINIMAX_API_KEY", .api_base = "https://api.minimax.io/v1", .model = "MiniMax-M3" },
    .{ .name = "minimax-cn", .label = "MiniMax (CN)", .provider = "openai-chat", .api_key_env = "MINIMAX_API_KEY", .api_base = "https://api.minimax.cn/v1", .model = "MiniMax-M3" },
    .{ .name = "xai", .label = "xAI", .provider = "openai-chat", .api_key_env = "XAI_API_KEY", .api_base = "https://api.x.ai/v1", .model = "grok-4.7" },
    .{ .name = "groq", .label = "Groq", .provider = "openai-chat", .api_key_env = "GROQ_API_KEY", .api_base = "https://api.groq.com/openai/v1", .model = "openai/gpt-oss-120b" },
    .{ .name = "mistral", .label = "Mistral", .provider = "openai-chat", .api_key_env = "MISTRAL_API_KEY", .api_base = "https://api.mistral.ai/v1", .model = "mistral-large-4" },
};

pub fn service(name: []const u8) ?Service {
    for (SERVICES) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

const Identity = struct {
    name: []const u8,
    base: []const u8,
    env_name: []const u8,
    mode: []const u8,
    gateway: J,

    fn eql(x: Identity, y: Identity) bool {
        const gx = gatewayKey(x.gateway) orelse "";
        const gy = gatewayKey(y.gateway) orelse "";
        return std.mem.eql(u8, x.name, y.name) and std.mem.eql(u8, x.base, y.base) and std.mem.eql(u8, x.env_name, y.env_name) and std.mem.eql(u8, x.mode, y.mode) and std.mem.eql(u8, gx, gy);
    }

    fn gatewayKey(g: J) ?[]const u8 {
        return JS.string(g, "api_base");
    }
};

fn textOr(a: Allocator, cfg: J, key: []const u8, def: []const u8) []const u8 {
    _ = a;
    const v = JS.get(cfg, key) orelse return def;
    if (!JS.truthy(v)) return def;
    if (v == .string) return v.string;
    return def;
}

fn identity(a: Allocator, cfg: J) !union(enum) { ok: Identity, err: []const u8 } {
    const name = textOr(a, cfg, "provider", providers.Kind.responses.name());
    const kind = providers.Kind.parse(name) catch return .{ .err = try std.fmt.allocPrint(a, "unknown provider '{s}'", .{name}) };
    const base = std.mem.trimEnd(u8, textOr(a, cfg, "api_base", kind.apiBase()), "/");
    var mode = textOr(a, cfg, "auth", "auto");
    if (std.mem.eql(u8, mode, "auto") and (kind != .responses or !std.mem.eql(u8, base, std.mem.trimEnd(u8, kind.apiBase(), "/")))) mode = "api_key";
    return .{ .ok = .{
        .name = name,
        .base = base,
        .env_name = textOr(a, cfg, "api_key_env", kind.apiKeyEnv()),
        .mode = mode,
        .gateway = JS.get(cfg, "gateway") orelse .null,
    } };
}

pub fn sameIdentity(a: Allocator, x: J, y: J) bool {
    const ix = switch (identity(a, x) catch return false) {
        .ok => |v| v,
        .err => return false,
    };
    const iy = switch (identity(a, y) catch return false) {
        .ok => |v| v,
        .err => return false,
    };
    return ix.eql(iy);
}

pub fn label(a: Allocator, cfg: J) !union(enum) { ok: []const u8, err: []const u8 } {
    if (JS.truthy(JS.get(cfg, "gateway") orelse .null)) return .{ .ok = "Gateway" };
    const mine = switch (try identity(a, cfg)) {
        .ok => |v| v,
        .err => |m| return .{ .err = m },
    };
    for (SERVICES) |spec| {
        var s = JS.obj();
        try JS.putStr(a, &s, "provider", spec.provider);
        try JS.putStr(a, &s, "api_key_env", spec.api_key_env);
        try JS.putStr(a, &s, "api_base", spec.api_base);
        const theirs = switch (try identity(a, s)) {
            .ok => |v| v,
            .err => continue,
        };
        if (std.mem.eql(u8, mine.name, theirs.name) and std.mem.eql(u8, mine.base, theirs.base) and std.mem.eql(u8, mine.env_name, theirs.env_name)) {
            return .{ .ok = spec.label };
        }
    }
    return .{ .ok = "Current connection" };
}

pub fn materialize(io: Io, a: Allocator, settings_j: J) !union(enum) { ok: J, err: []const u8 } {
    var data = try JS.clone(a, settings_j);
    var profiles: J = if (JS.get(data, "connections")) |p| p else JS.obj();
    if (profiles != .object) return .{ .err = "Invalid connection profiles." };
    if (profiles.object.count() > 100) return .{ .err = "Invalid connection profiles." };
    {
        var it = profiles.object.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != .object) return .{ .err = "Invalid connection profiles." };
            if (JS.get(e.value_ptr.*, "name") == null or JS.get(e.value_ptr.*, "name").? != .string) return .{ .err = "Invalid connection profiles." };
            if (JS.get(e.value_ptr.*, "config") == null or JS.get(e.value_ptr.*, "config").? != .object) return .{ .err = "Invalid connection profiles." };
        }
    }
    const active_s: ?[]const u8 = if (JS.string(data, "active_connection")) |c| (if (c.len != 0) c else null) else null;
    const known_active = if (active_s) |c| profiles.object.get(c) != null else false;
    if (!known_active) {
        if (profiles.object.count() >= 100) return .{ .err = "Choose an active connection in config.json before adding another." };
        const cid: []const u8 = if (profiles.object.get("current") != null) (try core.uuid4Hex(io, a))[0..12] else "current";
        const cfg = settings.connectionConfig(a, data);
        const label_res = try label(a, cfg);
        const name: []const u8 = switch (label_res) {
            .ok => |l| l,
            .err => |m| return .{ .err = m },
        };
        var profile = JS.obj();
        try JS.putStr(a, &profile, "name", name);
        try JS.put(a, &profile, "config", cfg);
        try profiles.object.put(a, cid, profile);
        try data.object.put(a, "connections", profiles);
        try data.object.put(a, "active_connection", JS.str(cid));
    } else {
        try data.object.put(a, "connections", profiles);
    }
    settings.syncConnection(a, &data);
    return .{ .ok = data };
}

pub fn activate(a: Allocator, data: *J, cid: []const u8) void {
    settings.syncConnection(a, data);
    for (settings.CONNECTION_SETTINGS) |key| _ = data.object.orderedRemove(key);
    if (JS.getPath(data.*, &.{ "connections", cid, "config" })) |cfg| {
        if (cfg == .object) {
            var it = cfg.object.iterator();
            while (it.next()) |e| data.object.put(a, e.key_ptr.*, e.value_ptr.*) catch {};
        }
    }
    if (JS.get(data.*, "provider") == null) data.object.put(a, "provider", JS.str("openai-responses")) catch {};
    data.object.put(a, "active_connection", JS.str(cid)) catch {};
}

const SwitchResult = struct { data: J, dropped: []const []const u8 };

fn switchProvider(io: Io, a: Allocator, settings_j: J, name: []const u8, extra: J) !union(enum) { ok: SwitchResult, err: []const u8 } {
    var mat = switch (try materialize(io, a, settings_j)) {
        .ok => |d| d,
        .err => |m| return .{ .err = m },
    };
    var cfg = JS.obj();
    try JS.putStr(a, &cfg, "provider", name);
    if (extra == .object) {
        var it = extra.object.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != .null) try cfg.object.put(a, e.key_ptr.*, e.value_ptr.*);
        }
    }
    const new_id = switch (try identity(a, cfg)) {
        .ok => |v| v,
        .err => |m| return .{ .err = m },
    };
    const old_cfg = settings.connectionConfig(a, mat);
    const old_id = switch (try identity(a, old_cfg)) {
        .ok => |v| v,
        .err => |m| return .{ .err = m },
    };
    const changed = !new_id.eql(old_id);
    var dropped: std.ArrayList([]const u8) = .empty;
    if (changed) {
        for (settings.PROVIDER_SETTINGS) |k| {
            if (JS.get(mat, k) != null and (extra != .object or JS.get(extra, k) == null)) try dropped.append(a, k);
        }
    }
    var found: ?[]const u8 = null;
    if (JS.get(mat, "connections")) |conns| if (conns == .object) {
        var it = conns.object.iterator();
        while (it.next()) |e| {
            const pc = JS.get(e.value_ptr.*, "config") orelse continue;
            if (pc != .object) continue;
            const pid = switch (try identity(a, pc)) {
                .ok => |v| v,
                .err => continue,
            };
            if (pid.eql(new_id)) {
                found = e.key_ptr.*;
                break;
            }
        }
    };
    var cid: []const u8 = undefined;
    if (found) |f| {
        cid = f;
    } else {
        cid = (try core.uuid4Hex(io, a))[0..12];
        const label_res = try label(a, cfg);
        const nm: []const u8 = switch (label_res) {
            .ok => |l| l,
            .err => |m| return .{ .err = m },
        };
        var profile = JS.obj();
        try JS.putStr(a, &profile, "name", nm);
        try JS.put(a, &profile, "config", cfg);
        if (JS.get(mat, "connections")) |conns| {
            if (conns == .object) {
                if (mat.object.getPtr("connections")) |pp| try pp.object.put(a, cid, profile);
            }
        }
    }
    activate(a, &mat, cid);
    return .{ .ok = .{ .data = mat, .dropped = try dropped.toOwnedSlice(a) } };
}

pub fn setDefaultProvider(io: Io, a: Allocator, name: []const u8, extra: J) !union(enum) { ok: []const []const u8, err: []const u8 } {
    var lock_guard = (try settings.lock(io, a)) orelse return .{ .err = "config.lock is held" };
    defer lock_guard.release();
    const current = switch (try settings.readSettings(io, a)) {
        .ok => |d| d,
        .err => |m| return .{ .err = m },
    };
    const switched = switch (try switchProvider(io, a, current, name, extra)) {
        .ok => |r| r,
        .err => |m| return .{ .err = m },
    };
    settings.writeSettings(io, a, switched.data) catch |e| return .{ .err = try std.fmt.allocPrint(a, "cannot write config.json: {s}", .{@errorName(e)}) };
    return .{ .ok = switched.dropped };
}
