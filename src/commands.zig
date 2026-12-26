//! Account, session, trace, stats, MCP, web command handlers and the hidden `_turn` worker role.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const env = @import("env.zig");
const core = @import("core.zig");
const fsutil = @import("fsutil.zig");
const cliargs = @import("cliargs.zig");
const settings = @import("settings.zig");
const auth = @import("auth.zig");
const connections = @import("connections.zig");
const models = @import("models.zig");
const providers = @import("providers.zig");
const session = @import("session.zig");
const export_mod = @import("export.zig");
const tracecmd = @import("tracecmd.zig");
const stats = @import("stats.zig");
const mcp = @import("mcp.zig");
const web = @import("web.zig");
const agent_mod = @import("agent.zig");
const hooks = @import("hooks.zig");
const config = @import("config.zig");
const permissions = @import("permissions.zig");

fn out(io: Io, bytes: []const u8) void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

fn outln(io: Io, bytes: []const u8) void {
    out(io, bytes);
    out(io, "\n");
}

fn errln(io: Io, bytes: []const u8) void {
    Io.File.stderr().writeStreamingAll(io, bytes) catch {};
    Io.File.stderr().writeStreamingAll(io, "\n") catch {};
}

fn readLine(io: Io, a: Allocator) ?[]const u8 {
    const f = Io.File.stdin();
    var buf: [4096]u8 = undefined;
    var r = f.reader(io, &buf);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);
    while (true) {
        const b = r.interface.takeByte() catch |e| switch (e) {
            error.EndOfStream => break,
            else => break,
        };
        if (b == '\n') break;
        line.append(a, b) catch break;
    }
    if (line.items.len == 0 and line.capacity == 0) return null;
    return a.dupe(u8, std.mem.trim(u8, line.items, " \t\r\n")) catch null;
}

fn serviceChoices() [connections.SERVICES.len + 1][]const u8 {
    var names: [connections.SERVICES.len + 1][]const u8 = undefined;
    names[0] = "chatgpt";
    for (connections.SERVICES, 1..) |s, i| names[i] = s.name;
    return names;
}

fn wantsHelp(args: []const []const u8) bool {
    for (args) |x| if (std.mem.eql(u8, x, "-h") or std.mem.eql(u8, x, "--help")) return true;
    return false;
}

fn serviceList(a: Allocator) []const u8 {
    var text: std.ArrayList(u8) = .empty;
    text.appendSlice(a, "chatgpt") catch return "chatgpt";
    for (connections.SERVICES) |s| {
        text.appendSlice(a, "|") catch return text.items;
        text.appendSlice(a, s.name) catch return text.items;
    }
    return text.items;
}

fn planLine(a: Allocator) []const u8 {
    return std.fmt.allocPrint(a, "Using ChatGPT plan · Manage usage: {s}", .{auth.USAGE_URL}) catch "";
}

const KeyTarget = struct { label: []const u8, provider: ?[]const u8, name: []const u8 };

fn keyTarget(service: []const u8, key_env: ?[]const u8) ?KeyTarget {
    if (key_env) |name| return .{ .label = name, .provider = null, .name = name };
    if (std.mem.eql(u8, service, "chatgpt")) return null;
    const s = connections.service(service) orelse return null;
    return .{ .label = s.label, .provider = s.provider, .name = s.api_key_env };
}

fn pathExists(io: Io, path: []const u8) bool {
    return fsutil.exists(io, path);
}

fn remoteSignIn(io: Io, a: Allocator, port: u16) ?[]const u8 {
    if (env.isSet("SSH_CONNECTION") or env.isSet("SSH_TTY")) {
        return std.fmt.allocPrint(a, "This is a remote machine: the sign-in ends at 127.0.0.1:{d} here. Forward that port from your own computer first (ssh -L {d}:127.0.0.1:{d} <this host>), then open the link there.", .{ port, port, port }) catch null;
    }
    if (pathExists(io, "/.dockerenv") or pathExists(io, "/run/.containerenv")) {
        return std.fmt.allocPrint(a, "This is a container: the sign-in ends at 127.0.0.1:{d} inside it, which your browser cannot reach. Sign in on your own machine instead, or publish the port.", .{port}) catch null;
    }
    return null;
}

const LoginCtx = struct { io: Io };

fn openInBrowser(ctx: *anyopaque, url: []const u8) void {
    const lctx: *LoginCtx = @ptrCast(@alignCast(ctx));
    const opener: []const u8 = if (@import("builtin").os.tag == .macos) "open" else "xdg-open";
    _ = std.process.spawn(lctx.io, .{
        .argv = &.{ opener, url },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
}

fn notifyPrint(ctx: *anyopaque, text: []const u8) void {
    const lctx: *LoginCtx = @ptrCast(@alignCast(ctx));
    outln(lctx.io, text);
}

fn serviceExtra(a: Allocator, prov: []const u8, service: []const u8) !J {
    var extra = JS.obj();
    const preset = connections.service(service);
    if (preset != null and std.mem.eql(u8, prov, providers.Kind.chat.name())) {
        const p = preset.?;
        for ([_]struct { []const u8, []const u8 }{
            .{ "api_base", p.api_base }, .{ "api_key_env", p.api_key_env }, .{ "model", p.model },
        }) |kv| {
            if (kv[1].len != 0) try JS.putStr(a, &extra, kv[0], kv[1]);
        }
    }
    return extra;
}

fn switchDefaultMessage(io: Io, a: Allocator, label: []const u8, prov: []const u8, extra: J, said: *std.ArrayList([]const u8)) !?[]const u8 {
    const dropped: []const []const u8 = switch (try connections.setDefaultProvider(io, a, prov, extra)) {
        .ok => |d| d,
        .err => |m| return m,
    };
    var removed: std.ArrayList(u8) = .empty;
    defer removed.deinit(a);
    if (dropped.len != 0) {
        try removed.appendSlice(a, " (removed the previous provider's ");
        for (dropped, 0..) |d, i| {
            if (i > 0) try removed.appendSlice(a, ", ");
            try removed.appendSlice(a, d);
        }
        const sp = try settings.settingsPath(a);
        try removed.appendSlice(a, try std.fmt.allocPrint(a, " from {s})", .{sp}));
    }
    try said.append(a, try std.fmt.allocPrint(a, "New sessions use {s}{s}.", .{ label, removed.items }));
    return null;
}

fn saveKey(io: Io, a: Allocator, label: []const u8, provider: ?[]const u8, name: []const u8, key: []const u8, default: bool, service: []const u8) !union(enum) { ok: struct { said: []const []const u8, other_default: bool }, err: []const u8 } {
    const store = auth.Store.init(io, a) catch |e| return .{ .err = try std.fmt.allocPrint(a, "cannot open auth store: {s}", .{@errorName(e)}) };
    var others = auth.Store.hasLogin(io, a);
    if (!others) {
        for (connections.SERVICES) |s| {
            if (auth.apiKey(io, a, s.api_key_env) != null) {
                others = true;
                break;
            }
        }
    }
    _ = store.setApiKey(name, key) catch |e| return .{ .err = try std.fmt.allocPrint(a, "cannot save API key: {s}", .{@errorName(e)}) };
    var said: std.ArrayList([]const u8) = .empty;
    defer said.deinit(a);
    try said.append(a, try std.fmt.allocPrint(a, "Saved in {s} (only your account can read it). It is used when {s} is not set in the environment.", .{ store.path, name }));
    const prov = provider orelse {
        try said.append(a, try std.fmt.allocPrint(a, "Name it in the settings that use it: \"api_key_env\": \"{s}\".", .{name}));
        return .{ .ok = .{ .said = try said.toOwnedSlice(a), .other_default = false } };
    };
    const extra = try serviceExtra(a, prov, service);
    const current = switch (try settings.readSettings(io, a)) {
        .ok => |d| d,
        .err => |m| return .{ .err = m },
    };
    const current_provider = if (JS.string(current, "provider")) |p| (if (p.len != 0) p else "openai-responses") else "openai-responses";
    var same_service = std.mem.eql(u8, current_provider, prov);
    if (same_service) {
        var eit = extra.object.iterator();
        while (eit.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "model")) continue;
            const cv = JS.get(current, e.key_ptr.*) orelse .null;
            if (!JS.truthy(cv) or cv != .string or !std.mem.eql(u8, cv.string, e.value_ptr.string)) same_service = false;
        }
    }
    if (default or (!same_service and !others)) {
        if (try switchDefaultMessage(io, a, label, prov, extra, &said)) |msg| return .{ .err = msg };
        return .{ .ok = .{ .said = try said.toOwnedSlice(a), .other_default = false } };
    }
    return .{ .ok = .{ .said = try said.toOwnedSlice(a), .other_default = !same_service } };
}

pub fn runLogin(io: Io, a: Allocator, args: []const []const u8) i32 {
    if (wantsHelp(args)) {
        outln(io, "usage: zhand login [--key-env NAME] [--default] [--new-account] [--port PORT] [--no-browser] SERVICE");
        outln(io, std.fmt.allocPrint(a, "services: {s}", .{serviceList(a)}) catch "services: chatgpt");
        return 0;
    }
    const parsed = switch (cliargs.parse(a, "login", args, &.{ "--key-env", "--port" }, &.{ "--default", "--new-account", "--no-browser" }) catch return 2) {
        .ok => |p| p,
        .code => |c| return c,
    };
    const choices = serviceChoices();
    const service: []const u8 = if (parsed.positional.items.len > 0) parsed.positional.items[0] else "chatgpt";
    if (cliargs.choice("login", "service", service, &choices)) |code| return code;
    var port: u16 = auth.DEFAULT_PORT;
    if (parsed.value("--port")) |p| {
        port = std.fmt.parseInt(u16, p, 10) catch {
            errln(io, std.fmt.allocPrint(a, "zhand login: error: argument --port: invalid int value: '{s}'", .{p}) catch "");
            return 2;
        };
    }
    if (keyTarget(service, parsed.value("--key-env"))) |target| {
        if (parsed.flag("--default")) {
            if (target.provider) |prov| {
                if (auth.apiKey(io, a, target.name)) |existing| {
                    if (existing.len != 0) {
                        var said: std.ArrayList([]const u8) = .empty;
                        defer said.deinit(a);
                        const extra = serviceExtra(a, prov, service) catch {
                            errln(io, "out of memory");
                            return 1;
                        };
                        const switched = switchDefaultMessage(io, a, target.label, prov, extra, &said) catch |e| {
                            errln(io, @errorName(e));
                            return 1;
                        };
                        if (switched) |msg| {
                            errln(io, msg);
                            return 1;
                        }
                        for (said.items) |line| outln(io, line);
                        return 0;
                    }
                }
            }
        }
        const key_opt = readLine(io, a);
        const key = if (key_opt) |k| k else "";
        if (key.len == 0) {
            errln(io, "No key given; nothing was saved.");
            return 1;
        }
        const saved = saveKey(io, a, target.label, target.provider, target.name, key, parsed.flag("--default"), service) catch |e| {
            errln(io, @errorName(e));
            return 1;
        };
        switch (saved) {
            .ok => |r| {
                for (r.said) |line| outln(io, line);
                if (r.other_default) {
                    const prov = target.provider orelse "";
                    const base = if (connections.service(service)) |s| s.api_base else "";
                    if (base.len == 0) {
                        outln(io, std.fmt.allocPrint(a, "Use it with `zhand --provider {s}`, or make it the default: `zhand login {s} --default`.", .{ prov, service }) catch "");
                    } else {
                        outln(io, std.fmt.allocPrint(a, "Use it with `zhand --provider {s} --api-base {s} --api-key-env {s}`, or make it the default: `zhand login {s} --default`.", .{ prov, base, target.name, service }) catch "");
                    }
                }
                return 0;
            },
            .err => |m| {
                errln(io, m);
                return 1;
            },
        }
    }
    const store = auth.Store.init(io, a) catch {
        errln(io, "Sign-in failed: cannot open auth store");
        return 1;
    };
    const hint = remoteSignIn(io, a, port);
    if (hint) |h| errln(io, h);
    const skip_browser = parsed.flag("--no-browser") or hint != null;
    var lctx = LoginCtx{ .io = io };
    const opts = auth.LoginOptions{
        .new_account = parsed.flag("--new-account"),
        .port = port,
        .timeout_s = 600.0,
        .open_browser = if (skip_browser) null else openInBrowser,
        .notify = notifyPrint,
        .ctx = @ptrCast(&lctx),
    };
    const login_res = auth.login(io, a, store, opts) catch |e| {
        errln(io, std.fmt.allocPrint(a, "Sign-in failed: {s}", .{@errorName(e)}) catch "");
        return 1;
    };
    const ok = switch (login_res) {
        .ok => |r| r,
        .err => |e| {
            const msg = switch (e) {
                .need_login => |m| m,
                .failed => |m| m,
            };
            errln(io, std.fmt.allocPrint(a, "Sign-in failed: {s}", .{msg}) catch "");
            return 1;
        },
    };
    const acct = ok.record;
    const who: []const u8 = blk: {
        if (JS.string(acct, "email")) |e| if (e.len != 0) break :blk e;
        if (JS.string(acct, "subject")) |s| if (s.len != 0) break :blk s;
        break :blk "";
    };
    outln(io, std.fmt.allocPrint(a, "Signed in with ChatGPT as {s}.", .{who}) catch "");
    if (!JS.truthy(JS.get(acct, "plan_usage") orelse .null)) {
        outln(io, "Plan usage was not granted, so zhand cannot use your ChatGPT plan with this sign-in. Run `zhand login` again and allow it, or use your own API key (`zhand login openai`).");
        return 1;
    }
    if (ok.first) {
        outln(io, std.fmt.allocPrint(a, "\nYou're using your ChatGPT plan\nzhand's requests count toward your ChatGPT plan usage. You can cap its weekly share or check your usage at {s}\n", .{auth.USAGE_URL}) catch "");
    }
    outln(io, planLine(a));
    if (parsed.flag("--default")) {
        const def = connections.setDefaultProvider(io, a, providers.Kind.responses.name(), JS.obj()) catch |e| {
            errln(io, @errorName(e));
            return 1;
        };
        switch (def) {
            .ok => {},
            .err => |m| {
                errln(io, m);
                return 1;
            },
        }
    }
    return 0;
}

pub fn runLogout(io: Io, a: Allocator, args: []const []const u8) i32 {
    if (wantsHelp(args)) {
        outln(io, "usage: zhand logout [--key-env NAME] SERVICE");
        outln(io, std.fmt.allocPrint(a, "services: {s}", .{serviceList(a)}) catch "services: chatgpt");
        return 0;
    }
    const parsed = switch (cliargs.parse(a, "logout", args, &.{"--key-env"}, &.{}) catch return 2) {
        .ok => |p| p,
        .code => |c| return c,
    };
    const choices = serviceChoices();
    const service: []const u8 = if (parsed.positional.items.len > 0) parsed.positional.items[0] else "chatgpt";
    if (cliargs.choice("logout", "service", service, &choices)) |code| return code;
    const store = auth.Store.init(io, a) catch {
        errln(io, "cannot open auth store");
        return 1;
    };
    if (keyTarget(service, parsed.value("--key-env"))) |target| {
        const changed = store.setApiKey(target.name, null) catch |e| {
            errln(io, std.fmt.allocPrint(a, "cannot remove API key: {s}", .{@errorName(e)}) catch "");
            return 1;
        };
        if (changed) outln(io, std.fmt.allocPrint(a, "Removed the saved {s} API key.", .{target.label}) catch "") else outln(io, std.fmt.allocPrint(a, "No {s} API key is saved.", .{target.label}) catch "");
        return 0;
    }
    const active = store.active();
    const signed_in = active != null and JS.truthy(JS.get(active.?, "refresh_token") orelse .null);
    if (!signed_in) {
        outln(io, "Not signed in.");
        return 0;
    }
    const lo = auth.logout(io, a, store) catch |e| {
        errln(io, @errorName(e));
        return 1;
    };
    switch (lo) {
        .ok => |revoked| {
            if (revoked) {
                outln(io, "Signed out; the refresh token was revoked.");
            } else outln(io, "Signed out locally, but revocation could not be confirmed. To be sure, disconnect Freehand in ChatGPT Settings > Security and login > Sign in with ChatGPT.");
            return 0;
        },
        .err => |m| {
            errln(io, m);
            return 1;
        },
    }
}

pub fn runStatus(io: Io, a: Allocator, args: []const []const u8) i32 {
    const parsed = switch (cliargs.parse(a, "status", args, &.{}, &.{}) catch return 2) {
        .ok => |p| p,
        .code => |c| return c,
    };
    _ = parsed;
    const store = auth.Store.init(io, a) catch {
        errln(io, "cannot open auth store");
        return 1;
    };
    const acct = store.active();
    const signed_in = acct != null and JS.truthy(JS.get(acct.?, "refresh_token") orelse .null);
    if (acct != null and signed_in) {
        const ac = acct.?;
        const who: []const u8 = blk: {
            if (JS.string(ac, "email")) |e| if (e.len != 0) break :blk e;
            if (JS.string(ac, "subject")) |s| if (s.len != 0) break :blk s;
            break :blk "";
        };
        outln(io, std.fmt.allocPrint(a, "Signed in with ChatGPT as {s}", .{who}) catch "");
        if (JS.truthy(JS.get(ac, "plan_usage") orelse .null)) {
            outln(io, planLine(a));
        } else outln(io, "Plan usage is not enabled for this sign-in; run `zhand login` again and allow it.");
        const left = (JS.numberField(ac, "expires_at") orelse 0.0) - core.now();
        if (left > 0) {
            outln(io, std.fmt.allocPrint(a, "Access token: valid for {d} min (refreshed automatically)", .{@as(i64, @intFromFloat(@floor(left / 60.0)))}) catch "");
        } else outln(io, "Access token: expired (refreshed automatically)");
    } else outln(io, "Not signed in with ChatGPT (`zhand login`).");
    const saved = store.apiKeys();
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(a);
    for (connections.SERVICES) |s| names.append(a, s.api_key_env) catch {};
    for (saved) |kv| names.append(a, kv.name) catch {};
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    var found: usize = 0;
    var prev: []const u8 = "";
    for (names.items) |name| {
        if (name.len == 0 or std.mem.eql(u8, name, prev)) continue;
        prev = name;
        const in_env = auth.envKey(name) != null;
        var is_saved = false;
        for (saved) |kv| if (std.mem.eql(u8, kv.name, name)) {
            is_saved = true;
        };
        if (in_env or is_saved) {
            found += 1;
            outln(io, std.fmt.allocPrint(a, "API key {s}: {s}", .{ name, if (in_env) "environment" else "saved" }) catch "");
        }
    }
    if (found == 0) outln(io, "No API keys (`zhand login openai`, `zhand login anthropic`, or the environment).");
    const cfg = settings.loadSettings(io, a);
    const provider = if (JS.string(cfg, "provider")) |p| (if (p.len != 0) p else "openai-responses") else "openai-responses";
    outln(io, std.fmt.allocPrint(a, "Provider of new sessions: {s}{s}", .{ provider, if (settings.gateway(cfg) != null) " (through the gateway in config.json)" else "" }) catch "");
    outln(io, std.fmt.allocPrint(a, "Credentials: {s}", .{store.path}) catch "");
    const perm = permissions.diagnosticsJ(io, a, permissions.globalConfigView(a, cfg), "default", .{});
    const counts = JS.get(perm, "rule_counts") orelse JS.obj();
    const appr = JS.get(perm, "approval") orelse JS.obj();
    const conf = JS.get(perm, "confinement") orelse JS.obj();
    outln(io, std.fmt.allocPrint(a, "Permissions: profile={s} default={s} policy_source={s} rules(allow={d},ask={d},deny={d}) approvals={s}/{d}s", .{
        JS.string(perm, "profile") orelse "?",
        JS.string(perm, "default") orelse "?",
        JS.string(perm, "policy_source") orelse "?",
        JS.intField(counts, "allow"),
        JS.intField(counts, "ask"),
        JS.intField(counts, "deny"),
        JS.string(appr, "broker") orelse "?",
        JS.intField(appr, "timeout_s"),
    }) catch "");
    outln(io, std.fmt.allocPrint(a, "Sandbox: profile={s} confinement={s} available={s}", .{
        JS.string(conf, "profile") orelse "unsandboxed",
        JS.string(conf, "confinement") orelse "unsandboxed",
        if (JS.truthy(JS.get(conf, "available") orelse .null)) "yes" else "no",
    }) catch "");
    return if (signed_in or found != 0) 0 else 1;
}

pub fn runModels(io: Io, a: Allocator, args: []const []const u8) i32 {
    if (wantsHelp(args)) {
        outln(io, "usage: zhand models [--provider NAME] [--sync] [--catalog-url URL]");
        outln(io, std.fmt.allocPrint(a, "providers: {s}", .{providers.CHOICES_HELP}) catch "providers: openai-responses, anthropic, openai-chat");
        return 0;
    }
    const parsed = switch (cliargs.parse(a, "models", args, &.{ "--provider", "--catalog-url" }, &.{"--sync"}) catch return 2) {
        .ok => |p| p,
        .code => |c| return c,
    };
    if (parsed.value("--provider")) |p| {
        if (cliargs.choice("models", "--provider", p, &providers.PRESET_NAMES)) |code| return code;
    }
    if (parsed.flag("--sync")) {
        const url = parsed.value("--catalog-url");
        const url_opt: ?[]const u8 = if (url != null and url.?.len != 0) url else null;
        const synced = models.syncCatalog(io, a, url_opt) catch |e| {
            errln(io, std.fmt.allocPrint(a, "Could not sync model catalog: {s}", .{@errorName(e)}) catch "");
            return 1;
        };
        switch (synced) {
            .err => |e| {
                errln(io, std.fmt.allocPrint(a, "Could not sync model catalog: {s}", .{e}) catch "");
                return 1;
            },
            .ok => |count| {
                if (count == 0) {
                    outln(io, "Catalog sync is disabled (`model_catalog_url` is empty/null) or returned no entries.");
                } else {
                    const home = env.freehandHome(a) catch "";
                    outln(io, std.fmt.allocPrint(a, "Synced {d} model entries into {s}/models.json.", .{ count, home }) catch "");
                }
                return 0;
            },
        }
    }
    const config_j = settings.loadSettings(io, a);
    const requested = parsed.value("--provider");
    const gateway = if (requested != null) null else settings.gateway(config_j);
    const configured = if (JS.string(config_j, "provider")) |p| (if (p.len != 0) p else "openai-responses") else "openai-responses";
    const name = requested orelse configured;
    const prov = providers.Kind.parse(name) catch {
        errln(io, std.fmt.allocPrint(a, "unknown provider '{s}'; choose one of {s}", .{ name, providers.CHOICES_HELP }) catch "");
        return 1;
    };
    const chosen = providers.preset(name);
    const mine = std.mem.eql(u8, providers.identityName(configured), providers.identityName(name));
    const base: []const u8 = blk: {
        if (gateway) |g| if (JS.string(g, "api_base")) |b| if (JS.truthy(JS.str(b))) break :blk b;
        if (mine) if (JS.string(config_j, "api_base")) |b| if (b.len != 0) break :blk b;
        if (chosen) |pr| if (pr.api_base.len != 0) break :blk pr.api_base;
        break :blk prov.apiBase();
    };
    const env_name: []const u8 = blk: {
        if (gateway) |g| if (JS.string(g, "api_key_env")) |b| if (JS.truthy(JS.str(b))) break :blk b;
        if (mine) if (JS.string(config_j, "api_key_env")) |b| if (b.len != 0) break :blk b;
        if (chosen) |pr| if (pr.api_key_env.len != 0) break :blk pr.api_key_env;
        break :blk prov.apiKeyEnv();
    };
    if (base.len == 0) {
        errln(io, "This provider has no address of its own: set \"api_base\" in config.json.");
        return 1;
    }
    const store = auth.Store.init(io, a) catch {
        errln(io, "cannot open auth store");
        return 1;
    };
    var listed: std.ArrayList(auth.ModelEntry) = .empty;
    defer listed.deinit(a);
    if (prov == .responses and gateway == null and auth.Store.hasLogin(io, a)) {
        const access = store.accessToken(false) catch {
            errln(io, "Could not list models: cannot refresh sign-in");
            return 1;
        };
        const token = switch (access) {
            .ok => |t| t,
            .err => |e| {
                errln(io, std.fmt.allocPrint(a, "Could not list models: {s}", .{switch (e) {
                    .need_login => |m| m,
                    .failed => |m| m,
                }}) catch "");
                return 1;
            },
        };
        const lm = auth.listModels(io, a, token, base) catch |e| {
            errln(io, std.fmt.allocPrint(a, "Could not list models: {s}", .{@errorName(e)}) catch "");
            return 1;
        };
        switch (lm) {
            .ok => |ms| listed.appendSlice(a, ms) catch {},
            .err => |e| {
                errln(io, std.fmt.allocPrint(a, "Could not list models: {s}", .{e}) catch "");
                return 1;
            },
        }
        _ = models.refreshModels(io, a, token, base, prov.name()) catch {};
    } else {
        const key = auth.sessionKey(io, a, env_name);
        if (key == null and std.mem.eql(u8, std.mem.trimEnd(u8, base, "/"), std.mem.trimEnd(u8, prov.apiBase(), "/"))) {
            var cfg_tmp = JS.obj();
            JS.putStr(a, &cfg_tmp, "provider", name) catch {};
            JS.putStr(a, &cfg_tmp, "api_key_env", env_name) catch {};
            providers.canonicalizeConfig(a, &cfg_tmp) catch {};
            const cfg_c = config.Config.fromJson(a, cfg_tmp) catch config.Config{ .v = cfg_tmp, .a = a };
            if (settings.credentialsProblem(io, a, &cfg_c)) |m| {
                errln(io, m);
            } else errln(io, std.fmt.allocPrint(a, "Set {s}.", .{env_name}) catch "");
            return 1;
        }
        const used_key = key orelse "";
        if (prov == .anthropic) {
            const refreshed = models.refreshModels(io, a, used_key, base, prov.name()) catch |e| {
                errln(io, std.fmt.allocPrint(a, "Could not list models: {s}", .{@errorName(e)}) catch "");
                return 1;
            };
            switch (refreshed) {
                .ok => |ms| {
                    for (ms) |m| {
                        const slug = JS.string(m, "slug") orelse "";
                        const shown = JS.string(m, "display_name") orelse slug;
                        listed.append(a, .{ .slug = slug, .name = if (shown.len == 0) slug else shown }) catch {};
                    }
                },
                .err => |e| {
                    errln(io, std.fmt.allocPrint(a, "Could not list models: {s}", .{e}) catch "");
                    return 1;
                },
            }
        } else {
            const lm2 = auth.listModels(io, a, used_key, base) catch |e| {
                errln(io, std.fmt.allocPrint(a, "Could not list models: {s}", .{@errorName(e)}) catch "");
                return 1;
            };
            switch (lm2) {
                .ok => |ms| listed.appendSlice(a, ms) catch {},
                .err => |e| {
                    errln(io, std.fmt.allocPrint(a, "Could not list models: {s}", .{e}) catch "");
                    return 1;
                },
            }
        }
    }
    for (listed.items) |m| {
        if (std.mem.eql(u8, m.name, m.slug)) outln(io, m.slug) else outln(io, std.fmt.allocPrint(a, "{s}  ({s})", .{ m.slug, m.name }) catch "");
    }
    return 0;
}

fn confirm(io: Io, a: Allocator, prompt: []const u8) bool {
    out(io, prompt);
    const line = readLine(io, a) orelse return false;
    return std.ascii.eqlIgnoreCase(line, "y");
}

pub fn runSessions(io: Io, a: Allocator, args: []const []const u8) i32 {
    const parsed = switch (cliargs.parse(a, "sessions", args, &.{ "--limit", "--output|-o" }, &.{ "--all", "--html", "--yes|-y" }) catch return 2) {
        .ok => |p| p,
        .code => |c| return c,
    };
    const actions = [_][]const u8{ "list", "export", "rm" };
    const action: []const u8 = if (parsed.positional.items.len > 0) parsed.positional.items[0] else "list";
    if (cliargs.choice("sessions", "action", action, &actions)) |code| return code;
    var limit: i64 = 30;
    if (parsed.value("--limit")) |l| {
        limit = std.fmt.parseInt(i64, l, 10) catch {
            errln(io, std.fmt.allocPrint(a, "zhand sessions: error: argument --limit: invalid int value: '{s}'", .{l}) catch "");
            return 2;
        };
    }
    if (parsed.positional.items.len > 2) {
        errln(io, std.fmt.allocPrint(a, "zhand sessions: error: unrecognized arguments: {s}", .{parsed.positional.items[2]}) catch "");
        return 2;
    }
    if (std.mem.eql(u8, action, "rm") or std.mem.eql(u8, action, "export")) {
        const id: ?[]const u8 = if (parsed.positional.items.len > 1 and parsed.positional.items[1].len > 0) parsed.positional.items[1] else null;
        const dir_opt: ?[]const u8 = if (id) |sid| (session.find(io, a, sid) catch null) else null;
        const dir = dir_opt orelse {
            const quoted = if (id) |sid| (JS.pyRepr(a, sid) catch sid) else "None";
            errln(io, std.fmt.allocPrint(a, "No single session matches {s} (see `zhand sessions`).", .{quoted}) catch "");
            return 1;
        };
        const name = std.fs.path.basename(dir);
        if (std.mem.eql(u8, action, "export")) {
            const output_path = parsed.value("--output");
            const page = parsed.flag("--html") or (output_path != null and (endsWithIgnoreCase(output_path.?, ".html") or endsWithIgnoreCase(output_path.?, ".htm")));
            const text = if (page) (export_mod.exportHtml(io, a, dir) catch "export failed") else (export_mod.exportMarkdown(io, a, dir) catch "export failed");
            if (output_path) |path| {
                fsutil.writeFile(io, a, path, text, null) catch |e| {
                    errln(io, std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ path, @errorName(e) }) catch "");
                    return 1;
                };
                outln(io, std.fmt.allocPrint(a, "Exported to {s}", .{path}) catch "");
            } else {
                outln(io, text);
            }
            return 0;
        }
        var title: []const u8 = "untitled";
        if (session.info(io, a, dir) catch null) |si| if (si.title.len != 0) {
            title = si.title;
        };
        if (!parsed.flag("--yes") and !confirm(io, a, std.fmt.allocPrint(a, "Delete session {s} ({s})? [y/N] ", .{ name, title }) catch "")) return 1;
        fsutil.removeTree(io, dir);
        const tdir = @import("trace.zig").traceDir(a, dir) catch "";
        if (tdir.len != 0) fsutil.removeTree(io, tdir);
        outln(io, std.fmt.allocPrint(a, "Deleted {s}", .{name}) catch "");
        return 0;
    }
    const all = parsed.flag("--all");
    const cwd = std.process.currentPathAlloc(io, a) catch ".";
    const rows_all = session.allSessions(io, a) catch &.{};
    var rows: std.ArrayList(session.SessionInfo) = .empty;
    defer rows.deinit(a);
    for (rows_all) |r| {
        if (all or (r.cwd() != null and std.mem.eql(u8, r.cwd().?, cwd))) rows.append(a, r) catch {};
    }
    const shown: usize = if (limit < 0) rows.items.len - @min(@as(usize, @intCast(-limit)), rows.items.len) else @min(@as(usize, @intCast(limit)), rows.items.len);
    for (rows.items[0..shown]) |r| {
        const when = core.localTime(r.updated).minutes(a) catch "";
        const place: []const u8 = if (all) std.fmt.allocPrint(a, "  {s}", .{r.cwd() orelse "None"}) catch "" else "";
        const title = if (r.title.len == 0) "(untitled)" else @import("compaction.zig").utf8Take(r.title, 60);
        const calls: []const u8 = if (JS.get(r.meta, "model_calls") == null or JS.get(r.meta, "model_calls").? == .null) "0" else (export_mod.pystr(a, JS.get(r.meta, "model_calls").?) catch "0");
        const millions = @as(f64, @floatFromInt(JS.intField(r.meta, "input_tokens"))) / 1e6;
        outln(io, std.fmt.allocPrint(a, "{s}  {s}  {s:>4} calls  {d:>6.2}M in  {s}{s}", .{ r.id, when, calls, millions, title, place }) catch "");
    }
    if (rows.items.len == 0) outln(io, if (all) "No sessions yet." else "No sessions here yet.");
    return 0;
}

fn endsWithIgnoreCase(s: []const u8, suffix: []const u8) bool {
    if (s.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(s[s.len - suffix.len ..], suffix);
}

pub fn runTrace(io: Io, a: Allocator, args: []const []const u8) i32 {
    return tracecmd.run(io, a, args);
}

pub fn runStats(io: Io, a: Allocator, args: []const []const u8) i32 {
    return stats.run(io, a, args);
}

pub fn runMcp(io: Io, a: Allocator, args: []const []const u8) i32 {
    return mcp.runCli(io, a, args);
}

pub fn runWeb(io: Io, a: Allocator, args: []const []const u8) i32 {
    return web.run(io, a, args);
}

const TurnTrack = struct {
    said: std.ArrayList(u8) = .empty,
    completed: bool = false,
    tools: usize = 0,
};

const TurnCtx = struct {
    io: Io,
    a: Allocator,
    track: TurnTrack = .{},
};

fn turnObserver(ctx: *anyopaque, kind: []const u8, data: J) void {
    const tc: *TurnCtx = @ptrCast(@alignCast(ctx));
    const forwarded = [_][]const u8{ "model_call", "tool_start", "tool_end", "compaction_start", "compaction", "compaction_failed", "transcript_edit", "delivered", "retry", "transport_fallback", "approval_request", "approval_resolved" };
    const streamed = [_][]const u8{ "response.output_text.delta", "response.reasoning_summary_text.delta", "response.output_item.done", "response.completed", "response.reasoning_summary_part.done" };
    if (std.mem.eql(u8, kind, "model_call") or std.mem.eql(u8, kind, "retry") or std.mem.eql(u8, kind, "transport_fallback")) {
        tc.track.said.clearRetainingCapacity();
        tc.track.completed = false;
    } else if (std.mem.eql(u8, kind, "tool_start")) {
        tc.track.tools += 1;
    } else if (std.mem.eql(u8, kind, "stream")) {
        const ev = JS.string(data, "event") orelse "";
        if (std.mem.eql(u8, ev, "response.output_text.delta")) {
            const inner = JS.get(data, "data") orelse JS.obj();
            if (JS.string(inner, "delta")) |d| tc.track.said.appendSlice(tc.a, d) catch {};
        } else if (std.mem.eql(u8, ev, "response.completed")) tc.track.completed = true;
    }
    var emit = false;
    if (std.mem.eql(u8, kind, "stream")) {
        const ev = JS.string(data, "event") orelse "";
        for (streamed) |s| if (std.mem.eql(u8, s, ev)) {
            emit = true;
        };
    } else {
        for (forwarded) |f| if (std.mem.eql(u8, f, kind)) {
            emit = true;
        };
    }
    if (emit) {
        var msg = JS.obj();
        JS.putStr(tc.a, &msg, "ev", kind) catch {};
        JS.put(tc.a, &msg, "data", data) catch {};
        const line = std.fmt.allocPrint(tc.a, "{s}\n", .{JS.default(tc.a, msg) catch return}) catch return;
        Io.File.stdout().writeStreamingAll(tc.io, line) catch {};
    }
}

fn turnEnd(io: Io, a: Allocator, fields: J) i32 {
    var msg = JS.obj();
    JS.put(a, &msg, "end", fields) catch {};
    const line = std.fmt.allocPrint(a, "{s}\n", .{JS.default(a, msg) catch "{}"}) catch return 0;
    Io.File.stdout().writeStreamingAll(io, line) catch {};
    return 0;
}

/// `zhand _turn SESSION_DIR`: one turn of a session for the web server, in its own process.
pub fn runTurnRole(io: Io, a: Allocator, args: []const []const u8) i32 {
    core.installSigint(io);
    if (args.len == 0) return 2;
    const dir = args[0];
    const first = readLine(io, a) orelse return 2;
    const start = JS.parseMaybe(a, first) orelse .null;
    const text = JS.string(start, "text") orelse "";
    const cwd = JS.string(start, "cwd") orelse (std.process.currentPathAlloc(io, a) catch ".");
    var agent = agent_mod.Agent.init(io, a, dir) catch |e| {
        var f = JS.obj();
        JS.putStr(a, &f, "outcome", "error") catch {};
        JS.putStr(a, &f, "summary", std.fmt.allocPrint(a, "cannot open the session: {s}", .{@errorName(e)}) catch "") catch {};
        return turnEnd(io, a, f);
    };
    agent.log_to_stderr = false;
    agent.hooks_obj = hooks.SessionHooks.attach(io, a, dir, cwd);
    if (agent.start() == .err) {
        var f = JS.obj();
        JS.putStr(a, &f, "outcome", "error") catch {};
        JS.putStr(a, &f, "summary", "cannot start session") catch {};
        return turnEnd(io, a, f);
    }
    if (JS.get(start, "notes")) |notes| if (notes == .array) {
        for (notes.array.items) |n| if (n == .string) agent.notes.append(a, n.string) catch {};
    };
    if (JS.get(start, "inbox")) |inbox| if (inbox == .array) {
        for (inbox.array.items) |pair| {
            if (pair == .array and pair.array.items.len >= 2) {
                agent.queueMessage(JS.string(pair.array.items[0], "") orelse "", pair.array.items[1]);
            }
        }
    };
    var tctx = TurnCtx{ .io = io, .a = a };
    agent.setObserver(.{ .ctx = @ptrCast(&tctx), .cb = turnObserver });
    _ = agent.sync();
    const at = agent.items.array.items.len;
    const sent = core.now();
    const workdir = agent.cfg.text("workdir") orelse cwd;
    // Record the message for rewind/undo.
    const msg_path = std.fs.path.join(a, &.{ dir, "messages.json" }) catch "";
    var records: J = fsutil.readJson(io, a, msg_path) orelse JS.arr(a);
    if (records != .array) records = JS.arr(a);
    var rec = JS.obj();
    JS.putInt(a, &rec, "items", @intCast(at)) catch {};
    JS.putNull(a, &rec, "commit") catch {};
    JS.putStr(a, &rec, "text", @import("compaction.zig").utf8Take(text, 4000)) catch {};
    JS.putFloat(a, &rec, "time", sent) catch {};
    records.array.append(rec) catch {};
    if (msg_path.len != 0) _ = fsutil.writeJson(io, a, msg_path, records) catch null;
    _ = workdir;
    const parts_j: J = JS.get(start, "parts") orelse JS.arr(a);
    var message: []const u8 = text;
    if (JS.get(start, "fresh") != null and JS.get(start, "fresh").? == .bool and JS.get(start, "fresh").?.bool) {
        const trusted = !(JS.get(agent.cfg.v, "project_instructions") != null and JS.get(agent.cfg.v, "project_instructions").? == .bool and !JS.get(agent.cfg.v, "project_instructions").?.bool);
        const block = session.contextBlock(io, a, cwd, trusted) catch "";
        message = std.fmt.allocPrint(a, "{s}{s}", .{ block, text }) catch text;
    }
    const t0 = core.now();
    const parts_slice: []const J = if (parts_j == .array) parts_j.array.items else &.{};
    switch (agent.submitParts(message, parts_slice)) {
        .ok => |o| {
            const elapsed_raw = core.now() - t0;
            if (agent.hooks_obj) |h| h.postTurn(o.status, elapsed_raw);
            var f = JS.obj();
            JS.putStr(a, &f, "outcome", "ok") catch {};
            JS.putStr(a, &f, "status", o.status) catch {};
            JS.putStr(a, &f, "summary", o.summary) catch {};
            JS.putFloat(a, &f, "elapsed_s", JS.round(elapsed_raw, 1)) catch {};
            var notes_j = JS.arr(a);
            for (agent.notes.items) |n| notes_j.array.append(JS.str(n)) catch {};
            JS.put(a, &f, "notes", notes_j) catch {};
            const pending = agent.takePending(null);
            var pj = JS.arr(a);
            for (pending) |q| {
                var pair = JS.arr(a);
                pair.array.append(JS.str(q.text)) catch {};
                pair.array.append(q.images) catch {};
                pj.array.append(pair) catch {};
            }
            JS.put(a, &f, "pending", pj) catch {};
            return turnEnd(io, a, f);
        },
        .stop => |st| {
            var f = JS.obj();
            switch (st) {
                .cancelled => {
                    const said = std.mem.trim(u8, tctx.track.said.items, " \t\r\n");
                    const cut = if (tctx.track.completed) "" else said;
                    const kept = cut.len != 0;
                    if (kept) {
                        var jf = JS.obj();
                        JS.putStr(a, &jf, "text", cut) catch {};
                        agent.journal("assistant", jf);
                    }
                    agent.interrupted();
                    if (kept) {
                        const item = switch (agent.provider) {
                            .responses => blk: {
                                var parts = JS.arr(a);
                                var p = JS.obj();
                                JS.putStr(a, &p, "type", "output_text") catch {};
                                JS.putStr(a, &p, "text", cut) catch {};
                                parts.array.append(p) catch {};
                                var m = JS.obj();
                                JS.putStr(a, &m, "type", "message") catch {};
                                JS.putStr(a, &m, "role", "assistant") catch {};
                                JS.put(a, &m, "content", parts) catch {};
                                break :blk m;
                            },
                            .anthropic => blk: {
                                var parts = JS.arr(a);
                                var p = JS.obj();
                                JS.putStr(a, &p, "type", "text") catch {};
                                JS.putStr(a, &p, "text", cut) catch {};
                                parts.array.append(p) catch {};
                                var m = JS.obj();
                                JS.putStr(a, &m, "role", "assistant") catch {};
                                JS.put(a, &m, "content", parts) catch {};
                                break :blk m;
                            },
                            .chat => blk: {
                                var m = JS.obj();
                                JS.putStr(a, &m, "role", "assistant") catch {};
                                JS.putStr(a, &m, "content", cut) catch {};
                                break :blk m;
                            },
                        };
                        agent.items.array.append(item) catch {};
                        agent.saveTranscript(true);
                        agent.saveMeta();
                    }
                    JS.putStr(a, &f, "outcome", "cancelled") catch {};
                    JS.putBool(a, &f, "kept", kept) catch {};
                },
                .model => |err| {
                    const msg = err.display(a) catch "model error";
                    JS.putStr(a, &f, "outcome", if (std.mem.eql(u8, msg, "busy")) "busy" else "error") catch {};
                    JS.putStr(a, &f, "summary", msg) catch {};
                },
                .need_login => |m| {
                    JS.putStr(a, &f, "outcome", "error") catch {};
                    JS.putStr(a, &f, "summary", m) catch {};
                },
            }
            var notes_j = JS.arr(a);
            for (agent.notes.items) |n| notes_j.array.append(JS.str(n)) catch {};
            JS.put(a, &f, "notes", notes_j) catch {};
            const pending = agent.takePending(null);
            var pj = JS.arr(a);
            for (pending) |q| {
                var pair = JS.arr(a);
                pair.array.append(JS.str(q.text)) catch {};
                pair.array.append(q.images) catch {};
                pj.array.append(pair) catch {};
            }
            JS.put(a, &f, "pending", pj) catch {};
            return turnEnd(io, a, f);
        },
    }
}
