//! The person's settings ($FREEHAND_HOME/config.json): what a new session's config.json is made from,
//! which folders they trust, and the shared read-modify-write lock FreeHand uses for the file.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const fsutil = @import("fsutil.zig");
const env = @import("env.zig");
const compaction = @import("compaction.zig");
const providers = @import("providers.zig");
const pricing = @import("pricing.zig");
const config_mod = @import("config.zig");
const auth = @import("auth.zig");

pub const DEFAULT_MODEL = "gpt-6.1-sol";
const USER_SETTINGS = [_][]const u8{ "model", "reasoning_effort", "api_base", "auth", "api_key_env", "bash_timeout_s", "request_extra", "shell_environment_policy", "retry_budget_s", "request_max_retries", "stream_max_retries", "unbounded_connection_retries", "stream_idle_timeout_ms", "compaction", "progress_updates", "next_question", "context_window", "max_output_tokens", "model_options", "extended_tools", "mcp_tools", "network_tools", "network_timeout_s", "network_max_bytes", "websearch_provider", "websearch_endpoint", "websearch_api_key_env", "websearch_max_results", "sandbox_profile", "approval_timeout_s", "image_max_bytes" };
pub const PROVIDER_SETTINGS = [_][]const u8{ "model", "api_base", "auth", "api_key_env", "request_extra", "context_window", "max_output_tokens", "model_options" };
pub const CONNECTION_SETTINGS = [_][]const u8{ "provider", "gateway", "reasoning_effort", "model", "api_base", "auth", "api_key_env", "request_extra", "context_window", "max_output_tokens", "model_options" };
const CONTEXT_WINDOWS = [_]struct { []const u8, i64 }{
    .{ "gpt-6.2-astra", 1050000 },      .{ "gpt-6.2-sol", 1050000 },      .{ "gpt-6.1-terra", 1050000 },          .{ "gpt-6.1-sol", 500000 },
    .{ "gpt-6-astra", 272000 },         .{ "gpt-6-sol", 272000 },         .{ "gpt-6-luna", 272000 },              .{ "gpt-5.6-sol", 272000 },
    .{ "gpt-5.6-terra", 272000 },       .{ "gpt-5.6-luna", 272000 },      .{ "claude-fable-5-2", 1000000 },       .{ "claude-fable-5-1", 1000000 },
    .{ "claude-fable-5", 1000000 },     .{ "claude-opus-5-5", 1000000 },  .{ "claude-opus-5", 1000000 },          .{ "claude-opus-4-8", 1000000 },
    .{ "claude-opus-4-7", 1000000 },    .{ "claude-opus-4-6", 1000000 },  .{ "claude-sonnet-4-6", 1000000 },      .{ "claude-sonnet-5-5", 1000000 },
    .{ "claude-sonnet-5", 1000000 },    .{ "claude-haiku-5-5", 1000000 }, .{ "claude-haiku-4-5", 200000 },        .{ "claude-sonnet-4-5", 200000 },
    .{ "claude-opus-4-5", 200000 },     .{ "gemini-4-neon", 1048576 },    .{ "gemini-4-hydrogen", 1048576 },      .{ "gemini-4-carbon", 1048576 },
    .{ "gemini-4-argon", 1048576 },     .{ "gemini-3.8-flash", 1048576 }, .{ "gemini-3.1-pro-preview", 1048576 }, .{ "gemini-2.5-pro", 1048576 },
    .{ "gemini-2.5-flash", 1048576 },   .{ "deepseek-v4-pro", 1048576 },  .{ "deepseek-v4.1-flash", 1048576 },    .{ "deepseek-v4-flash", 1048576 },
    .{ "deepseek-chat", 128000 },       .{ "deepseek-reasoner", 128000 }, .{ "kimi-k3.1-pro", 1048576 },          .{ "kimi-k3", 1048576 },
    .{ "kimi-k2.7-code", 262144 },      .{ "kimi-k2.6", 262144 },         .{ "qwen4-max", 1000000 },              .{ "qwen3.8-max", 1000000 },
    .{ "qwen3.8-flash", 1000000 },      .{ "glm-5.3", 1048576 },          .{ "glm-5.3-flash", 1048576 },          .{ "glm-5", 200000 },
    .{ "glm-4.7", 200000 },             .{ "MiniMax-M3", 1000000 },       .{ "MiniMax-M3.1-Flash", 1048576 },     .{ "minimax-m3", 1000000 },
    .{ "minimax-m3.1-flash", 1048576 }, .{ "mistral-large-4", 1048576 },  .{ "mistral-large-4-0", 1048576 },      .{ "devstral-2512", 262144 },
    .{ "gpt-oss-120b", 131072 },        .{ "grok-4.7", 500000 },          .{ "grok-4.6", 500000 },                .{ "grok-4.5", 500000 },
    .{ "grok-4", 256000 },
};

pub fn settingsPath(a: Allocator) ![]u8 {
    const home = try env.freehandHome(a);
    return std.fs.path.join(a, &.{ home, "config.json" });
}

pub const SettingsResult = union(enum) {
    ok: J,
    err: []const u8,
};

pub fn readSettings(io: Io, a: Allocator) !SettingsResult {
    const path = try settingsPath(a);
    const raw = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024)) catch |e| switch (e) {
        error.FileNotFound => return .{ .ok = JS.obj() },
        else => return .{ .err = try std.fmt.allocPrint(a, "{s} cannot be read ({s}).", .{ path, @errorName(e) }) },
    };
    const data = JS.parse(a, raw) catch |e| {
        return .{ .err = try std.fmt.allocPrint(a, "{s} is not valid JSON ({s}). Fix it, or move the file away to start from the defaults.", .{ path, @errorName(e) }) };
    };
    if (data != .object) {
        const kind_name: []const u8 = switch (data) {
            .array => "list",
            .string => "str",
            .integer, .float, .number_string => "number",
            .bool => "bool",
            else => "NoneType",
        };
        return .{ .err = try std.fmt.allocPrint(a, "{s} must hold a JSON object ({{...}}), not {s}. Fix it, or move the file away to start from the defaults.", .{ path, kind_name }) };
    }
    if (compaction.validate(JS.get(data, "compaction") orelse .null)) |msg| {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ path, msg }) };
    }
    return .{ .ok = data };
}

pub fn loadSettings(io: Io, a: Allocator) J {
    const res = readSettings(io, a) catch return JS.obj();
    return switch (res) {
        .ok => |d| d,
        .err => JS.obj(),
    };
}

pub fn gateway(settings: J) ?J {
    const gw = JS.get(settings, "gateway") orelse return null;
    if (gw != .object) return null;
    if (!JS.truthy(JS.get(gw, "api_base") orelse .null)) return null;
    return gw;
}

pub fn lock(io: Io, a: Allocator) !?fsutil.FileLock {
    const home = try env.freehandHome(a);
    const path = try std.fs.path.join(a, &.{ home, "config.lock" });
    return fsutil.acquireLock(io, path, true);
}

pub fn writeSettings(io: Io, a: Allocator, data: J) !void {
    const path = try settingsPath(a);
    try fsutil.atomicWriteJson(io, a, path, data, null);
}

pub fn connectionConfig(a: Allocator, settings: J) J {
    var out = JS.obj();
    for (CONNECTION_SETTINGS) |k| {
        if (JS.get(settings, k)) |v| out.object.put(a, k, v) catch {};
    }
    return out;
}

pub fn syncConnection(a: Allocator, data: *J) void {
    const id = JS.string(data.*, "active_connection") orelse return;
    if (id.len == 0) return;
    const cfg = connectionConfig(a, data.*);
    if (JS.get(data.*, "connections")) |conns| {
        if (conns == .object) {
            if (data.object.getPtr("connections")) |cp| {
                if (cp.object.getPtr(id)) |pp| {
                    if (pp.* == .object) pp.object.put(a, "config", cfg) catch {};
                }
            }
        }
    }
}

pub fn saveSetting(io: Io, a: Allocator, key: []const u8, value: J) !?[]const u8 {
    var lock_guard = (try lock(io, a)) orelse return try a.dupe(u8, "config.lock is held");
    defer lock_guard.release();
    var data = switch (try readSettings(io, a)) {
        .ok => |d| d,
        .err => |msg| return msg,
    };
    try data.object.put(a, key, value);
    syncConnection(a, &data);
    writeSettings(io, a, data) catch |e| return try std.fmt.allocPrint(a, "config.json cannot be written ({s}).", .{@errorName(e)});
    return null;
}

pub fn gatewayRoute(a: Allocator, model: []const u8, gw: J) J {
    const base_raw = JS.string(gw, "api_base") orelse "";
    const base = std.mem.trimEnd(u8, base_raw, "/");
    var route = JS.obj();
    var provider: []const u8 = "openai-responses";
    var api_base: []const u8 = base;
    if (std.mem.indexOf(u8, model, "claude-") != null) {
        provider = "anthropic";
        if (JS.truthy(JS.get(gw, "anthropic_api_base") orelse .null)) {
            if (JS.string(gw, "anthropic_api_base")) |v| api_base = v;
        } else if (std.mem.endsWith(u8, base, "/v1")) {
            api_base = base[0 .. base.len - 3];
        }
    } else if (std.mem.indexOf(u8, model, "gemini-") != null) {
        provider = "openai-chat";
    }
    route.object.put(a, "provider", JS.str(provider)) catch {};
    route.object.put(a, "api_base", JS.str(api_base)) catch {};
    route.object.put(a, "api_key_env", JS.get(gw, "api_key_env") orelse .null) catch {};
    route.object.put(a, "auth", JS.str("api_key")) catch {};
    route.object.put(a, "accounts", JS.get(gw, "accounts") orelse .null) catch {};
    return route;
}

pub fn modelsCache(io: Io, a: Allocator) J {
    const home = env.freehandHome(a) catch return JS.obj();
    const path = std.fs.path.join(a, &.{ home, "models.json" }) catch return JS.obj();
    const d = fsutil.readJson(io, a, path) orelse return JS.obj();
    return if (d == .object) d else JS.obj();
}

fn lookupWindow(name: []const u8) ?i64 {
    for (CONTEXT_WINDOWS) |e| if (std.mem.eql(u8, e[0], name)) return e[1];
    return null;
}

pub fn contextWindow(io: Io, a: Allocator, model: []const u8) ?i64 {
    const cache = modelsCache(io, a);
    if (JS.getPath(cache, &.{ "models", model, "context_window" })) |w| {
        if (JS.truthy(w)) {
            if (w == .integer) return w.integer;
            if (JS.number(w)) |n| return @intFromFloat(n);
        }
    }
    const bm = pricing.baseModel(a, model) catch return null;
    if (lookupWindow(model)) |w| return w;
    if (lookupWindow(bm)) |w| return w;
    const low = std.ascii.allocLowerString(a, bm) catch bm;
    return lookupWindow(low);
}

pub fn modelChanges(io: Io, a: Allocator, config: J, model: []const u8) !J {
    const options = JS.get(config, "model_options") orelse .null;
    const defaults = JS.get(config, "model_defaults") orelse .null;
    var changed = JS.obj();
    if (options != .object or options.object.count() == 0) {
        var window: J = JS.get(defaults, "context_window") orelse .null;
        if (!JS.truthy(window)) {
            if (contextWindow(io, a, model)) |w| window = .{ .integer = w };
        }
        try JS.put(a, &changed, "context_window", window);
        return changed;
    }
    try JS.put(a, &changed, "context_window", JS.get(defaults, "context_window") orelse .null);
    try JS.put(a, &changed, "max_output_tokens", JS.get(defaults, "max_output_tokens") orelse .null);
    try JS.put(a, &changed, "request_extra", JS.get(defaults, "request_extra") orelse .null);
    try JS.put(a, &changed, "reasoning_effort", JS.get(defaults, "reasoning_effort") orelse JS.str("high"));
    if (JS.get(options, model)) |mine| if (mine == .object) {
        var it = mine.object.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != .null) try changed.object.put(a, e.key_ptr.*, e.value_ptr.*);
        }
    };
    if (!JS.truthy(JS.get(changed, "context_window") orelse .null)) {
        if (contextWindow(io, a, model)) |w| try JS.put(a, &changed, "context_window", .{ .integer = w });
    }
    return changed;
}

fn defaultModel(a: Allocator, kind: providers.Kind) J {
    _ = a;
    return switch (kind) {
        .responses => JS.str(DEFAULT_MODEL),
        .anthropic => JS.str("claude-opus-5-5"),
        .chat => .null,
    };
}

/// The config.json a session started in `cwd` now would get: the settings, the gateway's route, the overrides.
/// Named provider presets are materialized as their canonical protocol kind plus explicit endpoint/key/model/auth.
pub fn newConfig(io: Io, a: Allocator, cwd: []const u8, interactive: bool, overrides: J) !union(enum) { ok: J, err: []const u8 } {
    const settings = loadSettings(io, a);
    var gw = gateway(settings);
    if (overrides == .object and JS.truthy(JS.get(overrides, "provider") orelse .null)) gw = null;
    var route: ?J = null;
    if (gw) |g| {
        var model: []const u8 = DEFAULT_MODEL;
        var has_override_model = false;
        if (JS.get(overrides, "model")) |m| if (JS.truthy(m)) if (JS.string(overrides, "model")) |s| {
            model = s;
            has_override_model = true;
        };
        if (!has_override_model) {
            if (JS.string(settings, "model")) |s| if (s.len != 0) {
                model = s;
            };
        }
        var r = JS.obj();
        try r.object.put(a, "model", JS.str(model));
        const gr = gatewayRoute(a, model, g);
        var it = gr.object.iterator();
        while (it.next()) |e| try r.object.put(a, e.key_ptr.*, e.value_ptr.*);
        route = r;
    }
    var name: []const u8 = providers.Kind.responses.name();
    if (route) |r| {
        if (JS.string(r, "provider")) |p| if (p.len != 0) {
            name = p;
        };
    }
    if (overrides == .object) {
        if (JS.string(overrides, "provider")) |p| if (p.len != 0) {
            name = p;
        };
    }
    if (std.mem.eql(u8, name, providers.Kind.responses.name())) {
        if (JS.string(settings, "provider")) |p| if (p.len != 0) {
            name = p;
        };
    }
    const chosen = providers.preset(name) orelse return .{ .err = try std.fmt.allocPrint(a, "unknown provider '{s}'; choose one of {s}", .{ name, providers.CHOICES_HELP }) };
    const kind = chosen.kind;
    const preset_base: []const u8 = if (chosen.api_base.len != 0) chosen.api_base else kind.apiBase();
    const preset_env: []const u8 = if (chosen.api_key_env.len != 0) chosen.api_key_env else kind.apiKeyEnv();
    const model_default: J = if (chosen.model.len != 0) JS.str(chosen.model) else defaultModel(a, kind);

    var cfg = JS.obj();
    try JS.putStr(a, &cfg, "provider", kind.name());
    try JS.put(a, &cfg, "model", model_default);
    try JS.putStr(a, &cfg, "reasoning_effort", "high");
    try JS.putStr(a, &cfg, "workdir", cwd);
    try JS.putStr(a, &cfg, "auth", chosen.auth);
    try JS.putStr(a, &cfg, "api_key_env", preset_env);
    try JS.putNull(a, &cfg, "retry_budget_s");
    if (preset_base.len != 0) try JS.putStr(a, &cfg, "api_base", preset_base);

    const settings_provider = JS.string(settings, "provider") orelse providers.Kind.responses.name();
    const same = route != null or std.mem.eql(u8, providers.identityName(settings_provider), providers.identityName(name));
    var sit = settings.object.iterator();
    while (sit.next()) |e| {
        const k = e.key_ptr.*;
        var user_key = false;
        for (USER_SETTINGS) |u| if (std.mem.eql(u8, u, k)) {
            user_key = true;
        };
        if (!user_key) continue;
        var provider_key = false;
        for (PROVIDER_SETTINGS) |p| if (std.mem.eql(u8, p, k)) {
            provider_key = true;
        };
        if (same or !provider_key) try cfg.object.put(a, k, e.value_ptr.*);
    }
    // A preset's own auth mode (none/chatgpt/api_key) survives a generic "auto" copied from settings.
    if (route == null and !std.mem.eql(u8, chosen.auth, "auto")) {
        const cur_auth = JS.string(cfg, "auth") orelse "auto";
        if (std.mem.eql(u8, cur_auth, "auto")) try JS.putStr(a, &cfg, "auth", chosen.auth);
    }
    if (route) |r| {
        var rit = r.object.iterator();
        while (rit.next()) |e| try cfg.object.put(a, e.key_ptr.*, e.value_ptr.*);
    }
    if (interactive) {
        try JS.putNull(a, &cfg, "max_turns");
        try JS.putStr(a, &cfg, "reasoning_summary", "auto");
        if (JS.get(cfg, "progress_updates") == null) try JS.putBool(a, &cfg, "progress_updates", true);
    }
    try JS.put(a, &cfg, "gateway", if (gw) |g| g else .null);
    const connection: J = if (JS.truthy(JS.get(settings, "active_connection") orelse .null)) JS.get(settings, "active_connection").? else JS.str("current");
    try JS.put(a, &cfg, "connection_id", connection);
    var defaults = JS.obj();
    for ([_][]const u8{ "reasoning_effort", "context_window", "max_output_tokens", "request_extra" }) |k| {
        const v: J = if (overrides == .object and JS.get(overrides, k) != null) JS.get(overrides, k).? else (JS.get(cfg, k) orelse .null);
        try defaults.object.put(a, k, v);
    }
    try JS.put(a, &cfg, "model_defaults", defaults);
    var model: []const u8 = "";
    if (overrides == .object) {
        if (JS.string(overrides, "model")) |s| if (s.len != 0) {
            model = s;
        };
    }
    if (model.len == 0) model = JS.string(cfg, "model") orelse "";
    const changes = try modelChanges(io, a, cfg, model);
    var cit = changes.object.iterator();
    while (cit.next()) |e| try cfg.object.put(a, e.key_ptr.*, e.value_ptr.*);
    if (overrides == .object) {
        var oit = overrides.object.iterator();
        while (oit.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "provider")) continue;
            try cfg.object.put(a, e.key_ptr.*, e.value_ptr.*);
        }
    }
    try JS.putStr(a, &cfg, "provider", kind.name());
    if (JS.get(cfg, "context_window") == null) {
        const m = JS.string(cfg, "model") orelse "";
        if (m.len != 0) {
            if (contextWindow(io, a, m)) |w| try JS.putInt(a, &cfg, "context_window", w) else try JS.putNull(a, &cfg, "context_window");
        } else try JS.putNull(a, &cfg, "context_window");
    }
    return .{ .ok = cfg };
}

/// Why a session with this config has nothing to sign its requests with.
pub fn credentialsProblem(io: Io, a: Allocator, cfg: *const config_mod.Config) ?[]u8 {
    const kind = providers.Kind.of(cfg) catch return null;
    const configured_mode = cfg.textOr(a, "auth", "auto") catch return null;
    const mode = providers.effectiveAuth(cfg, configured_mode);
    const env_default = providers.defaultApiKeyEnv(cfg);
    const env_name = cfg.textOr(a, "api_key_env", env_default) catch return null;
    if (std.mem.eql(u8, mode, "none") or kind == .chat) return null;
    const base_default = providers.defaultApiBase(cfg);
    const base = std.mem.trimEnd(u8, cfg.textOr(a, "api_base", base_default) catch return null, "/");
    if (!std.mem.eql(u8, base, std.mem.trimEnd(u8, base_default, "/"))) return null;
    if (kind == .responses and (std.mem.eql(u8, mode, "auto") or std.mem.eql(u8, mode, "chatgpt")) and auth.Store.hasLogin(io, a)) return null;
    if ((std.mem.eql(u8, mode, "auto") or std.mem.eql(u8, mode, "api_key")) and auth.sessionKey(io, a, env_name) != null) return null;
    if (kind == .anthropic) {
        return std.fmt.allocPrint(a, "No Anthropic API key. Save one with `zhand login anthropic`, or set {s}.\n(Claude subscriptions cannot be used; Claude models need an API key.)", .{env_name}) catch null;
    }
    if (std.mem.eql(u8, mode, "chatgpt")) {
        return a.dupe(u8, "Not signed in with ChatGPT. Run `zhand login`.") catch null;
    }
    return std.fmt.allocPrint(a, "Not signed in. One of these sets zhand up:\n  zhand login             sign in with ChatGPT (uses your Plus or Pro plan)\n  zhand login openai      save an OpenAI API key (or set {s})\n  zhand login anthropic   save an Anthropic API key and use Claude models", .{env_name}) catch null;
}

pub fn gitRoot(io: Io, a: Allocator, cwd: []const u8) ?[]u8 {
    const res = std.process.run(a, io, .{
        .argv = &.{ "git", "-c", "core.fsmonitor=false", "rev-parse", "--show-toplevel" },
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(1024),
    }) catch return null;
    if (res.term != .exited or res.term.exited != 0) return null;
    const root = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (root.len == 0) return null;
    return a.dupe(u8, root) catch null;
}

pub fn projectKey(io: Io, a: Allocator, cwd: []const u8) []const u8 {
    const resolved = fsutil.canonicalize(io, a, cwd);
    if (gitRoot(io, a, resolved)) |root| return root;
    return a.dupe(u8, resolved) catch resolved;
}

pub fn trust(io: Io, a: Allocator, cwd: []const u8) ?bool {
    const settings = loadSettings(io, a);
    const key = projectKey(io, a, cwd);
    const v = JS.getPath(settings, &.{ "projects", key }) orelse return null;
    const s = JS.strOf(v) orelse return null;
    if (std.mem.eql(u8, s, "trusted")) return true;
    if (std.mem.eql(u8, s, "untrusted")) return false;
    return null;
}

pub fn setTrust(io: Io, a: Allocator, cwd: []const u8, trusted: bool) !void {
    var lock_guard = (try lock(io, a)) orelse return error.Locked;
    defer lock_guard.release();
    var data = switch (try readSettings(io, a)) {
        .ok => |d| d,
        .err => return error.InvalidSettings,
    };
    var projects: J = if (JS.get(data, "projects")) |p| (if (p == .object) p else JS.obj()) else JS.obj();
    try projects.object.put(a, projectKey(io, a, cwd), JS.str(if (trusted) "trusted" else "untrusted"));
    try data.object.put(a, "projects", projects);
    try writeSettings(io, a, data);
}
