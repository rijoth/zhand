//! Sign in with ChatGPT (OAuth PKCE loopback) and the credential store both FreeHand and zhand read:
//! $FREEHAND_HOME/auth.json, written atomically with mode 0600. Tokens are never logged or printed.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const fsutil = @import("fsutil.zig");
const env = @import("env.zig");
const core = @import("core.zig");
const http = @import("providers/http.zig");

pub const AGENT_NAME = "Freehand";
pub const DYNAMIC_CLIENT_ID = "dynamic_agent_client";
pub const RESOURCE = "https://api.openai.com/v1";
pub const PLAN_SCOPE = "chatgpt.tokens.use.direct";
const SCOPE = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct";
const CALLBACK_PATH = "/auth/callback";
pub const DEFAULT_PORT: u16 = 1455;
pub const USAGE_URL = "https://chatgpt.com/settings/usage";
const REFRESH_MARGIN_S: f64 = 300.0;
const TERMINAL_REFRESH_ERRORS = [_][]const u8{ "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused" };
const TIMEOUT_S: f64 = 60.0;
pub const SESSION_KEY_ENV = "ZHAND_API_KEY";

pub const AuthError = union(enum) {
    need_login: []const u8,
    failed: []const u8,
};

pub fn authBase(a: Allocator) []const u8 {
    if (env.get("FREEHAND_AUTH_BASE")) |base| {
        if (base.len != 0) return std.mem.trimEnd(u8, base, "/");
    }
    _ = a;
    return "https://auth.openai.com";
}

pub fn errorCode(a: Allocator, body: []const u8) ?[]const u8 {
    const data = JS.parseMaybe(a, body) orelse return null;
    if (data != .object) return null;
    if (JS.get(data, "error")) |e| {
        switch (e) {
            .object => {
                if (JS.string(e, "code")) |s| if (s.len != 0) return s;
                if (JS.string(e, "type")) |s| if (s.len != 0) return s;
            },
            .string => |s| return s,
            else => {},
        }
    }
    return JS.string(data, "code");
}

// ---- HTTP helpers ------------------------------------------------------------------------------------------- //

const HttpFail = union(enum) {
    status: struct { code: u16, body: []const u8 },
    transport: []const u8,
    not_json,
};

fn quotePlus(a: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for (s) |b| {
        if ((b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or (b >= '0' and b <= '9') or b == '_' or b == '.' or b == '-' or b == '~') {
            try out.append(a, b);
        } else if (b == ' ') {
            try out.append(a, '+');
        } else {
            try out.appendSlice(a, try std.fmt.allocPrint(a, "%{X:0>2}", .{b}));
        }
    }
    return out.toOwnedSlice(a);
}

fn formBody(a: Allocator, fields: []const struct { []const u8, []const u8 }) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for (fields, 0..) |f, i| {
        if (i > 0) try out.append(a, '&');
        try out.appendSlice(a, try quotePlus(a, f[0]));
        try out.append(a, '=');
        try out.appendSlice(a, try quotePlus(a, f[1]));
    }
    return out.toOwnedSlice(a);
}

fn parseJsonReply(a: Allocator, sr: http.SimpleResponse, fail: *?HttpFail) ?J {
    if (sr.status >= 400) {
        fail.* = .{ .status = .{ .code = sr.status, .body = sr.body } };
        return null;
    }
    return JS.parseMaybe(a, sr.body) orelse {
        fail.* = .not_json;
        return null;
    };
}

fn postForm(io: Io, a: Allocator, url: []const u8, fields: []const std.http.Header, body: []const u8) !union(enum) { ok: J, fail: HttpFail } {
    const se = try http.requestSimple(io, a, .POST, url, fields, body);
    switch (se) {
        .cancelled => return .{ .fail = .{ .transport = "cancelled" } },
        .failed => |m| return .{ .fail = .{ .transport = m } },
        .response => |sr| {
            var fail: ?HttpFail = null;
            const v = parseJsonReply(a, sr, &fail);
            if (v) |jsonv| return .{ .ok = jsonv };
            return .{ .fail = fail.? };
        },
    }
}

fn getJson(io: Io, a: Allocator, url: []const u8, token: ?[]const u8) !union(enum) { ok: J, fail: HttpFail } {
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(a);
    try headers.append(a, .{ .name = "Accept", .value = "application/json" });
    if (token) |t| {
        if (t.len != 0) try headers.append(a, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{t}) });
    }
    const se = try http.requestSimple(io, a, .GET, url, headers.items, null);
    switch (se) {
        .cancelled => return .{ .fail = .{ .transport = "cancelled" } },
        .failed => |m| return .{ .fail = .{ .transport = m } },
        .response => |sr| {
            var fail: ?HttpFail = null;
            const v = parseJsonReply(a, sr, &fail);
            if (v) |jsonv| return .{ .ok = jsonv };
            return .{ .fail = fail.? };
        },
    }
}

// ---- store -------------------------------------------------------------------------------------------------- //

pub const Store = struct {
    io: Io,
    a: Allocator,
    root: []const u8,
    path: []const u8,

    pub fn init(io: Io, a: Allocator) !Store {
        const root = try env.freehandHome(a);
        return at(io, a, root);
    }

    pub fn at(io: Io, a: Allocator, root: []const u8) Store {
        const path = std.fs.path.join(a, &.{ root, "auth.json" }) catch root;
        return .{ .io = io, .a = a, .root = root, .path = path };
    }

    pub fn load(self: Store) !J {
        const raw = Io.Dir.cwd().readFileAlloc(self.io, self.path, self.a, .limited(16 * 1024 * 1024)) catch |e| switch (e) {
            error.FileNotFound => {
                var d = JS.obj();
                try JS.putNull(self.a, &d, "active");
                try JS.put(self.a, &d, "accounts", JS.obj());
                return d;
            },
            else => return error.AuthUnreadable,
        };
        const data = JS.parse(self.a, raw) catch return error.AuthInvalidJson;
        if (data != .object) return error.AuthNotObject;
        var out = data;
        if (JS.get(out, "active") == null) try JS.putNull(self.a, &out, "active");
        if (JS.get(out, "accounts") == null) try JS.put(self.a, &out, "accounts", JS.obj());
        return out;
    }

    pub fn save(self: Store, data: J) !void {
        Io.Dir.cwd().createDirPath(self.io, self.root) catch {};
        _ = std.c.chmod((self.a.dupeZ(u8, self.root) catch return error.OutOfMemory).ptr, 0o700);
        const text = try JS.indentedAscii(self.a, data);
        const raw = try std.fmt.allocPrint(self.a, "{s}\n", .{text});
        try fsutil.atomicWrite(self.io, self.a, self.path, raw, 0o600);
    }

    pub fn hostId(self: Store) ![]const u8 {
        const path = try std.fs.path.join(self.a, &.{ self.root, "host_id" });
        if (Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(4096))) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (std.mem.startsWith(u8, trimmed, "urn:uuid:")) return trimmed;
        } else |_| {}
        const hex = try core.uuid4Hex(self.io, self.a);
        const dashed = try core.dashedUuid(self.a, hex);
        const value = try std.fmt.allocPrint(self.a, "urn:uuid:{s}", .{dashed});
        try fsutil.writeFile(self.io, self.a, path, try std.fmt.allocPrint(self.a, "{s}\n", .{value}), 0o600);
        return value;
    }

    pub fn active(self: Store) ?J {
        const data = self.load() catch return null;
        const subject = JS.string(data, "active") orelse return null;
        if (subject.len == 0) return null;
        const accounts = JS.get(data, "accounts") orelse return null;
        if (accounts != .object) return null;
        const rec = accounts.object.get(subject) orelse return null;
        return if (rec == .object) rec else null;
    }

    pub fn hasLogin(io: Io, a: Allocator) bool {
        const store = init(io, a) catch return false;
        const acct = store.active() orelse return false;
        return JS.truthy(JS.get(acct, "refresh_token") orelse .null) and JS.truthy(JS.get(acct, "plan_usage") orelse .null);
    }

    pub const ApiKeyPair = struct { name: []const u8, value: []const u8 };

    pub fn apiKeys(self: Store) []ApiKeyPair {
        const data = self.load() catch return &.{};
        const keys = JS.get(data, "api_keys") orelse return &.{};
        if (keys != .object) return &.{};
        var list: std.ArrayList(ApiKeyPair) = .empty;
        var it = keys.object.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* == .string and e.value_ptr.string.len != 0) {
                list.append(self.a, .{ .name = e.key_ptr.*, .value = e.value_ptr.string }) catch {};
            }
        }
        return list.toOwnedSlice(self.a) catch &.{};
    }

    pub fn apiKey(self: Store, name: []const u8) ?[]const u8 {
        for (self.apiKeys()) |kv| if (std.mem.eql(u8, kv.name, name)) return kv.value;
        return null;
    }

    pub fn setApiKey(self: Store, name: []const u8, value: ?[]const u8) !bool {
        var lock_guard = (try fsutil.acquireLock(self.io, try std.fs.path.join(self.a, &.{ self.root, "auth.lock" }), true)) orelse return error.Locked;
        defer lock_guard.release();
        var data = try self.load();
        var keys: J = if (JS.get(data, "api_keys")) |k| (if (k == .object) k else JS.obj()) else JS.obj();
        const existing = keys.object.get(name) != null;
        if (value == null and !existing) return false;
        if (value) |v| {
            try keys.object.put(self.a, name, JS.str(v));
        } else {
            _ = keys.object.orderedRemove(name);
        }
        try data.object.put(self.a, "api_keys", keys);
        try self.save(data);
        return true;
    }

    fn lock(self: Store) !fsutil.FileLock {
        return (try fsutil.acquireLock(self.io, try std.fs.path.join(self.a, &.{ self.root, "auth.lock" }), true)) orelse error.Locked;
    }

    pub fn accessToken(self: Store, force_refresh: bool) !union(enum) { ok: []const u8, err: AuthError } {
        const need = "not signed in with ChatGPT; run `zhand login`";
        const fresh = struct {
            fn f(a: Allocator, acct: J) bool {
                const exp = JS.numberField(acct, "expires_at") orelse 0.0;
                _ = a;
                return exp - REFRESH_MARGIN_S > core.now();
            }
        }.f;
        const first = self.active() orelse return .{ .err = .{ .need_login = need } };
        if (!JS.truthy(JS.get(first, "refresh_token") orelse .null)) return .{ .err = .{ .need_login = need } };
        if (!force_refresh and fresh(self.a, first)) return .{ .ok = JS.string(first, "access_token") orelse "" };
        const seen = JS.string(first, "access_token");
        var lock_guard = self.lock() catch |e| return .{ .err = .{ .failed = std.fmt.allocPrint(self.a, "cannot lock {s}: {s}", .{ self.root, @errorName(e) }) catch "cannot lock auth" } };
        defer lock_guard.release();
        var data = self.load() catch |e| return .{ .err = .{ .failed = std.fmt.allocPrint(self.a, "cannot read auth: {s}", .{@errorName(e)}) catch "cannot read auth" } };
        const subject = JS.string(data, "active") orelse "";
        if (subject.len == 0) return .{ .err = .{ .need_login = need } };
        var accounts = JS.get(data, "accounts") orelse JS.obj();
        const acct_val = accounts.object.get(subject) orelse return .{ .err = .{ .need_login = need } };
        if (!JS.truthy(JS.get(acct_val, "refresh_token") orelse .null)) return .{ .err = .{ .need_login = need } };
        var acct = acct_val;
        const now_seen = JS.string(acct, "access_token");
        if (fresh(self.a, acct) and (!force_refresh or (now_seen != null and seen != null and !std.mem.eql(u8, now_seen.?, seen.?)))) {
            return .{ .ok = JS.string(acct, "access_token") orelse "" };
        }
        const client_id = JS.string(acct, "client_id") orelse "";
        const refresh_token = JS.string(acct, "refresh_token") orelse "";
        const url = try std.fmt.allocPrint(self.a, "{s}/api/accounts/oauth/token", .{authBase(self.a)});
        const body = try formBody(self.a, &.{
            .{ "grant_type", "refresh_token" },
            .{ "client_id", client_id },
            .{ "refresh_token", refresh_token },
            .{ "resource", RESOURCE },
        });
        const headers = [_]std.http.Header{
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
        };
        const reply = try postForm(self.io, self.a, url, &headers, body);
        switch (reply) {
            .ok => |token| {
                const msg = try applyTokenResponse(self.a, &acct, token);
                if (msg) |m| return .{ .err = .{ .failed = m } };
                const access = JS.string(acct, "access_token") orelse "";
                accounts.object.put(self.a, subject, acct) catch {};
                data.object.put(self.a, "accounts", accounts) catch {};
                self.save(data) catch |e| return .{ .err = .{ .failed = std.fmt.allocPrint(self.a, "cannot save auth: {s}", .{@errorName(e)}) catch "cannot save auth" } };
                return .{ .ok = access };
            },
            .fail => |f| switch (f) {
                .status => |s| {
                    const code = errorCode(self.a, s.body);
                    if (code != null) {
                        for (TERMINAL_REFRESH_ERRORS) |term| {
                            if (std.mem.eql(u8, term, code.?)) {
                                clearTokens(&acct);
                                accounts.object.put(self.a, subject, acct) catch {};
                                data.object.put(self.a, "accounts", accounts) catch {};
                                self.save(data) catch {};
                                return .{ .err = .{ .need_login = try std.fmt.allocPrint(self.a, "the ChatGPT sign-in is no longer valid ({s}); run `zhand login`", .{code.?}) } };
                            }
                        }
                    }
                    return .{ .err = .{ .failed = try std.fmt.allocPrint(self.a, "token refresh failed (HTTP {d}, {s})", .{ s.code, code orelse "no error code" }) } };
                },
                .transport => return .{ .err = .{ .failed = try self.a.dupe(u8, "token refresh failed (URLError)") } },
                .not_json => return .{ .err = .{ .failed = try self.a.dupe(u8, "token refresh failed (JSONDecodeError)") } },
            },
        }
    }
};

fn textField(rec: J, key: []const u8) ?[]const u8 {
    const s = JS.string(rec, key) orelse return null;
    return if (s.len == 0) null else s;
}

fn clearTokens(acct: *J) void {
    if (acct.* != .object) return;
    for ([_][]const u8{ "access_token", "refresh_token", "id_token", "expires_at" }) |k| _ = acct.object.orderedRemove(k);
}

/// Replace access token, expiry, scopes and the (rotated) refresh token together.
fn applyTokenResponse(a: Allocator, acct: *J, token: J) !?[]const u8 {
    for ([_][]const u8{ "access_token", "refresh_token", "expires_in" }) |field| {
        if (!JS.truthy(JS.get(token, field) orelse .null)) {
            return try std.fmt.allocPrint(a, "token response is missing {s}", .{field});
        }
    }
    var scopes = std.ArrayList(J).empty;
    defer scopes.deinit(a);
    if (JS.string(token, "scope")) |scope_s| {
        var it = std.mem.tokenizeAny(u8, scope_s, " \t");
        while (it.next()) |s| try scopes.append(a, JS.str(s));
    }
    if (scopes.items.len == 0) {
        if (JS.get(acct.*, "scopes")) |old| if (old == .array) {
            for (old.array.items) |x| try scopes.append(a, x);
        };
    }
    var plan_usage = false;
    for (scopes.items) |s| {
        if (s == .string and std.mem.eql(u8, s.string, PLAN_SCOPE)) plan_usage = true;
    }
    const now_v = core.now();
    try acct.object.put(a, "access_token", JS.get(token, "access_token").?);
    try acct.object.put(a, "refresh_token", JS.get(token, "refresh_token").?);
    try acct.object.put(a, "token_type", if (JS.truthy(JS.get(token, "token_type") orelse .null)) JS.get(token, "token_type").? else JS.str("Bearer"));
    try acct.object.put(a, "expires_at", .{ .float = now_v + (JS.numberField(token, "expires_in") orelse 0.0) });
    var sc = JS.arr(a);
    for (scopes.items) |s| try sc.array.append(s);
    try acct.object.put(a, "scopes", sc);
    try acct.object.put(a, "plan_usage", JS.boolean(plan_usage));
    try acct.object.put(a, "saved_at", JS.str(try core.isoUtc(a, now_v)));
    if (JS.truthy(JS.get(token, "id_token") orelse .null)) try acct.object.put(a, "id_token", JS.get(token, "id_token").?);
    return null;
}

fn keyEnvAliases(env_name: []const u8) []const []const u8 {
    if (std.mem.eql(u8, env_name, "OPENCODE_API_KEY")) return &.{"OPENCODE_GO_API_KEY"};
    if (std.mem.eql(u8, env_name, "OPENCODE_GO_API_KEY")) return &.{"OPENCODE_API_KEY"};
    return &.{};
}

/// Looks up an API key variable plus provider-specific aliases (opencode-go accepts OPENCODE_GO_API_KEY).
pub fn envKey(env_name: []const u8) ?[]const u8 {
    if (env_name.len == 0) return null;
    if (env.get(env_name)) |v| {
        if (v.len != 0) return v;
    }
    for (keyEnvAliases(env_name)) |alt| {
        if (env.get(alt)) |v| {
            if (v.len != 0) return v;
        }
    }
    return null;
}

pub fn apiKey(io: Io, a: Allocator, env_name: []const u8) ?[]const u8 {
    if (envKey(env_name)) |v| return v;
    const store = Store.init(io, a) catch return null;
    if (store.apiKey(env_name)) |v| return v;
    for (keyEnvAliases(env_name)) |alt| {
        if (store.apiKey(alt)) |v| return v;
    }
    return null;
}

pub fn sessionKeyOverride() ?[]const u8 {
    if (env.get(SESSION_KEY_ENV)) |k| {
        if (k.len != 0) return k;
    }
    return null;
}

pub fn sessionKey(io: Io, a: Allocator, env_name: []const u8) ?[]const u8 {
    return sessionKeyOverride() orelse apiKey(io, a, env_name);
}

// ---- browser callback --------------------------------------------------------------------------------------- //

fn quotePlusSmall(buf: []u8, s: []const u8) []const u8 {
    var out: usize = 0;
    for (s) |b| {
        const piece: []const u8 = if ((b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or (b >= '0' and b <= '9') or b == '_' or b == '.' or b == '-' or b == '~')
            &[_]u8{b}
        else if (b == ' ')
            "+"
        else blk: {
            if (out + 3 > buf.len) break :blk "";
            _ = std.fmt.bufPrint(buf[out .. out + 3], "%{X:0>2}", .{b}) catch "";
            out += 3;
            continue;
        };
        if (out + piece.len > buf.len) break;
        @memcpy(buf[out .. out + piece.len], piece);
        out += piece.len;
    }
    return buf[0..out];
}

fn unquote(a: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '+') {
            try out.append(a, ' ');
            i += 1;
        } else if (s[i] == '%' and i + 2 < s.len and std.ascii.isHex(s[i + 1]) and std.ascii.isHex(s[i + 2])) {
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch 0;
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch 0;
            try out.append(a, @intCast(hi * 16 + lo));
            i += 3;
        } else {
            try out.append(a, s[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

const CallbackState = struct {
    io: Io,
    a: Allocator, // arena owned by login caller; task only allocates tiny decode values? Use none.
    srv: *Io.net.Server,
    expected_state: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    has_result: bool = false,
    is_error: bool = false,
    state_matched: bool = false,
    code: [2048]u8 = undefined,
    code_len: usize = 0,
    err: [256]u8 = undefined,
    err_len: usize = 0,
    client_id_buf: [256]u8 = undefined,
    client_id_len: usize = 0,

    fn respond(stream: *Io.net.Stream, io: Io, status: u16, message: []const u8) void {
        const reason = switch (status) {
            200 => "OK",
            400 => "Bad Request",
            404 => "Not Found",
            else => "Not Implemented",
        };
        var body_buf: [1024]u8 = undefined;
        const body = std.fmt.bufPrint(&body_buf, "<!doctype html><meta charset=utf-8><title>Freehand</title><body style='font-family:system-ui;padding:3em'><p>{s}</p></body>", .{message}) catch message;
        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        w.interface.print("HTTP/1.0 {d} {s}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, reason, body.len }) catch return;
        w.interface.writeAll(body) catch return;
        w.interface.flush() catch {};
    }

    fn handle(self: *CallbackState, stream: *Io.net.Stream) bool {
        var rbuf: [4096]u8 = undefined;
        var r = stream.reader(self.io, &rbuf);
        var head: [16 * 1024]u8 = undefined;
        var n: usize = 0;
        while (n < head.len) {
            const b = r.interface.takeByte() catch break;
            head[n] = b;
            n += 1;
            if (n >= 4 and std.mem.eql(u8, head[n - 4 .. n], "\r\n\r\n")) break;
        }
        const text = head[0..n];
        const line_end = std.mem.indexOf(u8, text, "\r\n") orelse text.len;
        const first = text[0..line_end];
        var parts = std.mem.splitScalar(u8, first, ' ');
        const method = parts.next() orelse "";
        const target = parts.next() orelse "";
        if (!std.mem.eql(u8, method, "GET")) {
            respond(stream, self.io, 501, "Unsupported method.");
            return false;
        }
        const q_idx = std.mem.indexOfScalar(u8, target, '?');
        const path = if (q_idx) |i| target[0..i] else target;
        const query = if (q_idx) |i| target[i + 1 ..] else "";
        if (!std.mem.eql(u8, path, CALLBACK_PATH)) {
            respond(stream, self.io, 404, "Not found.");
            return false;
        }
        var state_ok = false;
        var has_code = false;
        var has_error = false;
        var code_v: []const u8 = "";
        var err_v: []const u8 = "";
        var cid_v: []const u8 = "";
        var qit = std.mem.splitScalar(u8, query, '&');
        var tmp_buf: [2048]u8 = undefined;
        while (qit.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, pair, '=');
            const raw_k = if (eq) |i| pair[0..i] else pair;
            const raw_v = if (eq) |i| pair[i + 1 ..] else "";
            if (raw_v.len == 0) continue;
            const k = unquoteInto(&tmp_buf, raw_k);
            const v = unquoteInto(&tmp_buf, raw_v);
            if (std.mem.eql(u8, k, "state") and std.mem.eql(u8, v, self.expected_state)) state_ok = true;
        }
        // Parse again now that we know state matched, taking values with a fresh buffer.
        var it2 = std.mem.splitScalar(u8, query, '&');
        while (it2.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, pair, '=');
            const raw_k = if (eq) |i| pair[0..i] else pair;
            const raw_v = if (eq) |i| pair[i + 1 ..] else "";
            if (raw_v.len == 0) continue;
            var kb: [256]u8 = undefined;
            var vb: [2048]u8 = undefined;
            const k = unquoteInto(&kb, raw_k);
            const v = unquoteInto(&vb, raw_v);
            if (std.mem.eql(u8, k, "code")) {
                has_code = true;
                code_v = std.mem.trim(u8, v, " \t\r\n");
            } else if (std.mem.eql(u8, k, "error")) {
                has_error = true;
                err_v = v;
            } else if (std.mem.eql(u8, k, "client_id")) {
                cid_v = v;
            }
        }
        if (!state_ok) {
            respond(stream, self.io, 400, "This sign-in link does not match the pending Freehand sign-in.");
            return false;
        }
        if (has_error) {
            respond(stream, self.io, 400, "ChatGPT was not connected. You can close this window.");
            self.is_error = true;
            self.err_len = @min(err_v.len, self.err.len);
            @memcpy(self.err[0..self.err_len], err_v[0..self.err_len]);
            self.has_result = true;
            self.done.store(true, .release);
            return true;
        }
        if (!has_code) {
            respond(stream, self.io, 400, "The callback did not contain an authorization code.");
            self.is_error = true;
            const msg = "missing_code";
            self.err_len = msg.len;
            @memcpy(self.err[0..self.err_len], msg);
            self.has_result = true;
            self.done.store(true, .release);
            return true;
        }
        respond(stream, self.io, 200, "Signed in. You can close this window and return to the terminal.");
        self.code_len = @min(code_v.len, self.code.len);
        @memcpy(self.code[0..self.code_len], code_v[0..self.code_len]);
        self.client_id_len = @min(cid_v.len, self.client_id_buf.len);
        @memcpy(self.client_id_buf[0..self.client_id_len], cid_v[0..self.client_id_len]);
        self.has_result = true;
        self.done.store(true, .release);
        return true;
    }

    fn run(self: *CallbackState) void {
        while (!self.done.load(.acquire)) {
            const stream = self.srv.accept(self.io) catch |e| {
                if (e == error.Canceled) return;
                self.io.sleep(.fromMilliseconds(10), .awake) catch return;
                continue;
            };
            var s = stream;
            defer s.close(self.io);
            if (self.handle(&s)) return;
        }
    }
};

fn unquoteInto(buf: []u8, s: []const u8) []const u8 {
    var out: usize = 0;
    var i: usize = 0;
    while (i < s.len and out < buf.len) {
        if (s[i] == '+') {
            buf[out] = ' ';
            out += 1;
            i += 1;
        } else if (s[i] == '%' and i + 2 < s.len and std.ascii.isHex(s[i + 1]) and std.ascii.isHex(s[i + 2])) {
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch 0;
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch 0;
            buf[out] = @intCast(hi * 16 + lo);
            out += 1;
            i += 3;
        } else {
            buf[out] = s[i];
            out += 1;
            i += 1;
        }
    }
    return buf[0..out];
}

fn base64UrlNoPad(a: Allocator, bytes: []const u8) ![]u8 {
    const size = std.base64.url_safe_no_pad.Encoder.calcSize(bytes.len);
    const out = try a.alloc(u8, size);
    _ = std.base64.url_safe_no_pad.Encoder.encode(out, bytes);
    return out;
}

fn decodePayload(a: Allocator, payload: []const u8) ?J {
    const size = std.base64.url_safe.Decoder.calcSizeForSlice(payload) catch return null;
    const buf = a.alloc(u8, size) catch return null;
    std.base64.url_safe.Decoder.decode(buf, payload) catch {
        // Retry with padding appended.
        var padded = std.ArrayList(u8).empty;
        padded.appendSlice(a, payload) catch return null;
        while (padded.items.len % 4 != 0) padded.append(a, '=') catch return null;
        const sz2 = std.base64.url_safe.Decoder.calcSizeForSlice(padded.items) catch return null;
        const buf2 = a.alloc(u8, sz2) catch return null;
        std.base64.url_safe.Decoder.decode(buf2, padded.items) catch return null;
        return JS.parseMaybe(a, buf2);
    };
    return JS.parseMaybe(a, buf);
}

fn checkIdToken(a: Allocator, id_token: []const u8, client_id: []const u8, nonce: []const u8) !union(enum) { ok: J, err: []const u8 } {
    var it = std.mem.splitScalar(u8, id_token, '.');
    _ = it.next();
    const payload = it.next() orelse return .{ .err = "malformed ID token (list index out of range)" };
    const claims = decodePayload(a, payload) orelse return .{ .err = "malformed ID token" };
    var audience_ok = false;
    if (JS.get(claims, "aud")) |aud| {
        switch (aud) {
            .array => |list| for (list.items) |x| {
                if (x == .string and std.mem.eql(u8, x.string, client_id)) audience_ok = true;
            },
            .string => |s| audience_ok = std.mem.eql(u8, s, client_id),
            else => {},
        }
    }
    if (JS.string(claims, "iss") == null or !std.mem.eql(u8, JS.string(claims, "iss").?, authBase(a))) return .{ .err = "ID token issuer does not match" };
    if (!audience_ok) return .{ .err = "ID token audience does not match the issued client ID" };
    if ((JS.numberField(claims, "exp") orelse 0.0) < core.now() - 60.0) return .{ .err = "ID token has expired" };
    if (JS.string(claims, "nonce") == null or !std.mem.eql(u8, JS.string(claims, "nonce").?, nonce)) return .{ .err = "ID token nonce does not match this sign-in" };
    if (!JS.truthy(JS.get(claims, "sub") orelse .null)) return .{ .err = "ID token has no subject" };
    return .{ .ok = claims };
}

pub const LoginOptions = struct {
    new_account: bool = false,
    port: u16 = DEFAULT_PORT,
    timeout_s: f64 = 600.0,
    open_browser: ?*const fn (ctx: *anyopaque, url: []const u8) void = null,
    notify: ?*const fn (ctx: *anyopaque, text: []const u8) void = null,
    ctx: *anyopaque = undefined,
};
pub const LoginOk = struct { record: J, first: bool };

pub fn login(io: Io, a: Allocator, store: Store, opts: LoginOptions) !union(enum) { ok: LoginOk, err: AuthError } {
    const host_id = store.hostId() catch |e| return .{ .err = .{ .failed = std.fmt.allocPrint(a, "cannot read host id ({s})", .{@errorName(e)}) catch "host id" } };
    const existing: ?J = if (opts.new_account) null else store.active();
    const existing_client: ?[]const u8 = if (existing) |e| textField(e, "client_id") else null;
    const reauth = existing_client != null;
    const client_id = existing_client orelse DYNAMIC_CLIENT_ID;
    var rnd: [32]u8 = undefined;
    io.random(&rnd);
    const verifier = try base64UrlNoPad(a, &rnd);
    io.random(&rnd);
    const state = try base64UrlNoPad(a, &rnd);
    io.random(&rnd);
    const nonce = try base64UrlNoPad(a, &rnd);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &hash, .{});
    const challenge = try base64UrlNoPad(a, &hash);

    var addr = Io.net.IpAddress.parseIp4("127.0.0.1", opts.port) catch return .{ .err = .{ .failed = try a.dupe(u8, "cannot parse listen address") } };
    var srv = addr.listen(io, .{}) catch |e| blk: {
        if (opts.port == 0) return .{ .err = .{ .failed = try std.fmt.allocPrint(a, "cannot listen on 127.0.0.1: {s}", .{@errorName(e)}) } };
        addr = Io.net.IpAddress.parseIp4("127.0.0.1", 0) catch return .{ .err = .{ .failed = try a.dupe(u8, "cannot parse listen address") } };
        break :blk addr.listen(io, .{}) catch |e2| return .{ .err = .{ .failed = try std.fmt.allocPrint(a, "cannot listen on 127.0.0.1: {s}", .{@errorName(e2)}) } };
    };
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();
    const redirect_uri = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}{s}", .{ port, CALLBACK_PATH });
    var cb = CallbackState{ .io = io, .a = a, .srv = &srv, .expected_state = state };

    var query: std.ArrayList(u8) = .empty;
    defer query.deinit(a);
    var params: std.ArrayList(struct { []const u8, []const u8 }) = .empty;
    defer params.deinit(a);
    try params.append(a, .{ "client_id", client_id });
    try params.append(a, .{ "response_type", "code" });
    try params.append(a, .{ "redirect_uri", redirect_uri });
    try params.append(a, .{ "scope", SCOPE });
    try params.append(a, .{ "resource", RESOURCE });
    try params.append(a, .{ "state", state });
    try params.append(a, .{ "nonce", nonce });
    try params.append(a, .{ "code_challenge", challenge });
    try params.append(a, .{ "code_challenge_method", "S256" });
    try params.append(a, .{ "ext_agent_host_id", host_id });
    if (reauth) {
        if (existing) |e| if (textField(e, "email")) |email| try params.append(a, .{ "login_hint", email });
    } else {
        try params.append(a, .{ "agent_name_hint", AGENT_NAME });
    }
    for (params.items, 0..) |p, i| {
        if (i > 0) try query.append(a, '&');
        try query.appendSlice(a, try quotePlus(a, p[0]));
        try query.append(a, '=');
        try query.appendSlice(a, try quotePlus(a, p[1]));
    }
    const url = try std.fmt.allocPrint(a, "{s}/api/accounts/authorize?{s}", .{ authBase(a), query.items });
    const notice = try std.fmt.allocPrint(a, "Continue with ChatGPT in your browser. If it does not open, visit:\n{s}", .{url});
    if (opts.notify) |n| n(opts.ctx, notice);
    if (opts.open_browser) |o| o(opts.ctx, url);

    var future = io.concurrent(CallbackState.run, .{&cb}) catch return .{ .err = .{ .failed = try a.dupe(u8, "cannot start callback listener") } };
    const deadline = core.now() + opts.timeout_s;
    while (!cb.done.load(.acquire)) {
        if (core.now() >= deadline) {
            _ = future.cancel(io);
            return .{ .err = .{ .failed = try a.dupe(u8, "timed out waiting for the browser sign-in") } };
        }
        io.sleep(.fromMilliseconds(25), .awake) catch {};
    }
    _ = future.await(io);

    if (cb.is_error) {
        const msg = try a.dupe(u8, cb.err[0..cb.err_len]);
        return .{ .err = .{ .failed = try std.fmt.allocPrint(a, "ChatGPT sign-in was not completed ({s})", .{msg}) } };
    }
    const code = try a.dupe(u8, cb.code[0..cb.code_len]);
    const issued_client = if (cb.client_id_len > 0) try a.dupe(u8, cb.client_id_buf[0..cb.client_id_len]) else null;
    var issued: []const u8 = undefined;
    if (existing_client) |known| {
        if (issued_client) |ic| {
            if (!std.mem.eql(u8, ic, known)) return .{ .err = .{ .failed = try a.dupe(u8, "the callback returned a different client ID than this registration; not saved") } };
        }
        issued = known;
    } else {
        if (issued_client) |ic| {
            if (!std.mem.eql(u8, ic, DYNAMIC_CLIENT_ID)) return .{ .err = .{ .failed = try a.dupe(u8, "registration incomplete: the callback returned an unexpected client ID") } };
            return .{ .err = .{ .failed = try a.dupe(u8, "registration incomplete: the callback did not contain an issued client ID") } };
        }
        return .{ .err = .{ .failed = try a.dupe(u8, "registration incomplete: the callback did not contain an issued client ID") } };
    }
    const token_url = try std.fmt.allocPrint(a, "{s}/api/accounts/oauth/token", .{authBase(a)});
    const body = try formBody(a, &.{
        .{ "grant_type", "authorization_code" },
        .{ "client_id", issued },
        .{ "code", code },
        .{ "code_verifier", verifier },
        .{ "redirect_uri", redirect_uri },
        .{ "resource", RESOURCE },
    });
    const headers = [_]std.http.Header{
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
    };
    const reply = try postForm(io, a, token_url, &headers, body);
    const token = switch (reply) {
        .ok => |t| t,
        .fail => |f| switch (f) {
            .status => |s| return .{ .err = .{ .failed = try std.fmt.allocPrint(a, "code exchange failed (HTTP {d}, {s}); run `zhand login` again", .{ s.code, errorCode(a, s.body) orelse "no error code" }) } },
            .transport => |m| return .{ .err = .{ .failed = try std.fmt.allocPrint(a, "code exchange failed: {s}", .{m}) } },
            .not_json => return .{ .err = .{ .failed = try a.dupe(u8, "code exchange failed (JSONDecodeError)") } },
        },
    };
    const id_token = JS.string(token, "id_token") orelse return .{ .err = .{ .failed = try a.dupe(u8, "token response did not contain an ID token") } };
    if (id_token.len == 0) return .{ .err = .{ .failed = try a.dupe(u8, "token response did not contain an ID token") } };
    const claim_res = try checkIdToken(a, id_token, issued, nonce);
    const claims = switch (claim_res) {
        .ok => |c| c,
        .err => |m| return .{ .err = .{ .failed = try a.dupe(u8, m) } },
    };
    const subject = JS.string(claims, "sub") orelse "";
    if (reauth) {
        if (existing) |e| if (textField(e, "subject")) |known| {
            if (!std.mem.eql(u8, known, subject)) return .{ .err = .{ .failed = try a.dupe(u8, "signed in as a different account; use `zhand login --new-account` to add it") } };
        };
    }
    var data = store.load() catch return .{ .err = .{ .failed = try a.dupe(u8, "cannot read auth.json") } };
    var accounts: J = if (JS.get(data, "accounts")) |acc| (if (acc == .object) acc else JS.obj()) else JS.obj();
    var acct: J = if (accounts.object.get(subject)) |existing_acct| (if (existing_acct == .object) try JS.clone(a, existing_acct) else JS.obj()) else JS.obj();
    const first = textField(acct, "client_id") == null;
    try acct.object.put(a, "subject", JS.str(subject));
    try acct.object.put(a, "email", JS.get(claims, "email") orelse .null);
    try acct.object.put(a, "issuer", JS.get(claims, "iss") orelse .null);
    try acct.object.put(a, "client_id", JS.str(issued));
    try acct.object.put(a, "ext_agent_host_id", JS.str(host_id));
    if (try applyTokenResponse(a, &acct, token)) |m| return .{ .err = .{ .failed = m } };
    try accounts.object.put(a, subject, acct);
    try data.object.put(a, "accounts", accounts);
    try data.object.put(a, "active", JS.str(subject));
    store.save(data) catch |e| return .{ .err = .{ .failed = try std.fmt.allocPrint(a, "cannot write auth.json: {s}", .{@errorName(e)}) } };
    return .{ .ok = .{ .record = acct, .first = first } };
}

/// Revokes the refresh token, then clears the tokens; keeps the issued client ID and the host ID.
pub fn logout(io: Io, a: Allocator, store: Store) !union(enum) { ok: bool, err: []const u8 } {
    const data = store.load() catch |e| return .{ .err = try std.fmt.allocPrint(a, "cannot read auth.json ({s})", .{@errorName(e)}) };
    const subject = JS.string(data, "active") orelse return .{ .ok = true };
    const accounts = JS.get(data, "accounts") orelse return .{ .ok = true };
    if (accounts != .object) return .{ .ok = true };
    const acct = accounts.object.get(subject) orelse return .{ .ok = true };
    if (!JS.truthy(JS.get(acct, "refresh_token") orelse .null)) return .{ .ok = true };
    const refresh_token = JS.string(acct, "refresh_token") orelse "";
    const client_id = JS.string(acct, "client_id") orelse "";
    var revoked = false;
    var attempt: usize = 0;
    while (attempt < 3) : (attempt += 1) {
        const cfg_url = try std.fmt.allocPrint(a, "{s}/.well-known/openid-configuration", .{authBase(a)});
        const cfg_res = try getJson(io, a, cfg_url, null);
        if (cfg_res == .ok) {
            if (JS.string(cfg_res.ok, "revocation_endpoint")) |endpoint| {
                const body = try formBody(a, &.{ .{ "token", refresh_token }, .{ "token_type_hint", "refresh_token" }, .{ "client_id", client_id } });
                const headers = [_]std.http.Header{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }};
                const rr = try postForm(io, a, endpoint, &headers, body);
                switch (rr) {
                    .ok => {
                        revoked = true;
                        break;
                    },
                    .fail => |f| switch (f) {
                        .status => |s| if (s.code < 500) break,
                        else => {},
                    },
                }
            } else break;
        }
        if (attempt + 1 < 3) io.sleep(.fromSeconds(@intCast(attempt + 1)), .awake) catch {};
    }
    const acct_mut = accounts.object.getPtr(subject).?;
    if (acct_mut.* == .object) clearTokens(acct_mut);
    store.save(data) catch |e| return .{ .err = try std.fmt.allocPrint(a, "cannot write auth.json ({s})", .{@errorName(e)}) };
    return .{ .ok = revoked };
}

pub const ModelEntry = struct { slug: []const u8, name: []const u8 };

pub fn listModels(io: Io, a: Allocator, token: []const u8, api_base: []const u8) !union(enum) { ok: []ModelEntry, err: []const u8 } {
    const url = try std.fmt.allocPrint(a, "{s}/models", .{std.mem.trimEnd(u8, api_base, "/")});
    const res = try getJson(io, a, url, if (token.len == 0) null else token);
    const data = switch (res) {
        .ok => |d| d,
        .fail => |f| return .{ .err = switch (f) {
            .status => |s| try std.fmt.allocPrint(a, "HTTP Error {d}: {s}", .{ s.code, @import("providers.zig").utf8Take(s.body, 300) }),
            .transport => |m| try std.fmt.allocPrint(a, "<urlopen error {s}>", .{m}),
            .not_json => try a.dupe(u8, "Expecting value: line 1 column 1 (char 0)"),
        } },
    };
    var out: std.ArrayList(ModelEntry) = .empty;
    if (JS.get(data, "models")) |models| if (models == .array) {
        for (models.array.items) |m| {
            const vis = JS.string(m, "visibility") orelse "list";
            if (!std.mem.eql(u8, vis, "list")) continue;
            const slug = JS.string(m, "slug") orelse continue;
            if (slug.len == 0) continue;
            const name = JS.string(m, "display_name") orelse slug;
            try out.append(a, .{ .slug = slug, .name = if (name.len == 0) slug else name });
        }
        return .{ .ok = try out.toOwnedSlice(a) };
    };
    if (JS.get(data, "data")) |list| if (list == .array) {
        for (list.array.items) |m| {
            const id = JS.string(m, "id") orelse continue;
            if (id.len == 0) continue;
            try out.append(a, .{ .slug = id, .name = id });
        }
    };
    return .{ .ok = try out.toOwnedSlice(a) };
}
