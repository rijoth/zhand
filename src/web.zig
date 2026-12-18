//! The local web workbench server: loopback only, token/cookie authorization, embedded UI, JSON APIs, SSE.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const core = @import("core.zig");
const env = @import("env.zig");
const fsutil = @import("fsutil.zig");
const session = @import("session.zig");
const settings = @import("settings.zig");
const config = @import("config.zig");
const export_mod = @import("export.zig");
const workbench = @import("workbench.zig");
const snapshots_mod = @import("snapshots.zig");
const terminals_mod = @import("terminals.zig");
const assets = @import("web_assets.zig");
const cliargs = @import("cliargs.zig");
const features = @import("features.zig");
const sdk = @import("sdk.zig");
const a2a_mod = @import("a2a.zig");
const adapters = @import("adapters.zig");
const sandbox = @import("sandbox.zig");
const race_mod = @import("race.zig");
const workflow_mod = @import("workflow.zig");
const permissions = @import("permissions.zig");
const web_journal = @import("web_journal.zig");
const providers = @import("providers.zig");
const modelicons = @import("modelicons.zig");
const suggestions_mod = @import("suggestions.zig");
const gitutil = @import("gitutil.zig");
const gitflow = @import("gitflow.zig");
const auth_mod = @import("auth.zig");
const connections_mod = @import("connections.zig");
const builtin = @import("builtin");

pub const VERSION = "0.1.1";
const PAGE_CSP = "default-src 'self'; img-src 'self' data: blob: https://www.google.com https://*.gstatic.com; frame-src 'self' blob: http://localhost:* http://127.0.0.1:*; frame-ancestors 'none'";
const DEFAULT_BODY_MAX: usize = 8 * 1024 * 1024;
const MIN_BODY_MAX: usize = 64;
const MAX_HEAD: usize = 32 * 1024;
const MAX_TURN_LINE: usize = 8 * 1024 * 1024;
const DEFAULT_SSE_RETENTION: usize = web_journal.DEFAULT_MAX_EVENTS;
const DEFAULT_API_RATE_LIMIT: u32 = 600;

const Event = web_journal.Event;

const TurnInfo = struct { pid: std.posix.pid_t };
const IdemEntry = struct { status: u16, body: []const u8, content_type: []const u8 };

const Hub = struct {
    io: Io,
    cwd: []const u8,
    token: []const u8,
    port: u16,
    mutex: Io.Mutex = .init,
    journal: web_journal.EventJournal = undefined,
    audit: web_journal.AuditLog = undefined,
    limiter: web_journal.RateLimiter = undefined,
    turns: std.StringHashMapUnmanaged(TurnInfo) = .empty,
    terminals: terminals_mod.Manager = undefined,
    api_v1: bool = false,
    a2a_enabled: bool = false,
    webhooks_enabled: bool = false,
    idem: std.StringHashMapUnmanaged(IdemEntry) = .empty,
    a2a: a2a_mod.Store = undefined,
    a2a_tenants: a2a_mod.TenantRegistry = undefined,
    webhooks: adapters.Store = undefined,
    hook_window: f64 = 0,
    hook_count: u32 = 0,

    fn idemGet(self: *Hub, key: []const u8) ?IdemEntry {
        self.mutex.lock(self.io) catch return null;
        defer self.mutex.unlock(self.io);
        return self.idem.get(key);
    }

    fn idemPut(self: *Hub, key: []const u8, resp: Resp) void {
        const ca = std.heap.c_allocator;
        const k = ca.dupe(u8, key) catch return;
        const b = ca.dupe(u8, resp.body) catch return;
        const ct = ca.dupe(u8, resp.content_type) catch return;
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        if (self.idem.count() >= 1000) {
            var it = self.idem.iterator();
            if (it.next()) |e| _ = self.idem.remove(e.key_ptr.*);
        }
        self.idem.put(ca, k, .{ .status = resp.status, .body = b, .content_type = ct }) catch {};
    }

    fn allowHook(self: *Hub, now: f64) bool {
        self.mutex.lock(self.io) catch return false;
        defer self.mutex.unlock(self.io);
        if (now - self.hook_window >= 60.0) {
            self.hook_window = now;
            self.hook_count = 0;
        }
        if (self.hook_count >= 120) return false;
        self.hook_count += 1;
        return true;
    }

    fn addEvent(self: *Hub, sid: ?[]const u8, line: []const u8) void {
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        _ = self.journal.appendLocked(sid, line);
    }

    fn auditEvent(self: *Hub, method: []const u8, path: []const u8, status: u16, outcome: []const u8, tenant: []const u8, actor: []const u8, duration_ms: f64, bytes_in: usize) void {
        var tmp = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer tmp.deinit();
        const ta = tmp.allocator();
        var o = JS.obj();
        JS.putFloat(ta, &o, "ts", core.now()) catch return;
        JS.putStr(ta, &o, "tenant", providers.utf8Take(tenant, 64)) catch {};
        JS.putStr(ta, &o, "actor", providers.utf8Take(actor, 64)) catch {};
        JS.putStr(ta, &o, "method", providers.utf8Take(method, 16)) catch {};
        JS.putStr(ta, &o, "path", providers.utf8Take(path, 256)) catch {};
        JS.putInt(ta, &o, "status", @intCast(status)) catch {};
        JS.putStr(ta, &o, "outcome", outcome) catch {};
        JS.putFloat(ta, &o, "duration_ms", duration_ms) catch {};
        JS.putInt(ta, &o, "bytes_in", @intCast(bytes_in)) catch {};
        self.audit.append(o);
    }

    fn setBusy(self: *Hub, sid: []const u8, pid: ?std.posix.pid_t) void {
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        if (pid) |p| {
            if (self.turns.getPtr(sid)) |t| {
                t.pid = p;
            } else {
                const key = std.heap.c_allocator.dupe(u8, sid) catch return;
                self.turns.put(std.heap.c_allocator, key, .{ .pid = p }) catch {};
            }
        } else {
            if (self.turns.fetchRemove(sid)) |kv| std.heap.c_allocator.free(kv.key);
        }
    }

    fn busy(self: *Hub, sid: []const u8) bool {
        self.mutex.lock(self.io) catch return false;
        defer self.mutex.unlock(self.io);
        return self.turns.contains(sid);
    }

    fn anyBusy(self: *Hub) bool {
        self.mutex.lock(self.io) catch return false;
        defer self.mutex.unlock(self.io);
        return self.turns.count() != 0;
    }

    fn interrupt(self: *Hub, sid: []const u8) bool {
        self.mutex.lock(self.io) catch return false;
        defer self.mutex.unlock(self.io);
        if (self.turns.get(sid)) |t| {
            std.posix.kill(-t.pid, .INT) catch {};
            return true;
        }
        return false;
    }
};

const Resp = struct {
    status: u16 = 200,
    content_type: []const u8 = "application/json",
    body: []const u8 = "{}",
    location: ?[]const u8 = null,
    set_cookie: ?[]const u8 = null,
    content_disposition: ?[]const u8 = null,
    csp: ?[]const u8 = null,
    cache_control: ?[]const u8 = null,
    retry_after: ?[]const u8 = null,
};

fn jsonResp(a: Allocator, value: J) Resp {
    return .{ .status = 200, .body = JS.default(a, value) catch "{}" };
}

fn errResp(a: Allocator, status: u16, message: []const u8) Resp {
    var o = JS.obj();
    JS.putStr(a, &o, "error", message) catch {};
    JS.putStr(a, &o, "code", "error") catch {};
    return .{ .status = status, .body = JS.default(a, o) catch "{}" };
}

const Request = struct {
    method: []const u8,
    target: []const u8,
    path: []const u8,
    query: []const u8,
    head: []const u8,
    body: []const u8,
};

fn headerOf(req: *const Request, name: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, req.head, "\r\n");
    _ = it.next();
    while (it.next()) |line| {
        if (line.len == 0) break;
        if (std.mem.indexOfScalar(u8, line, ':')) |idx| {
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..idx], " \t"), name)) {
                return std.mem.trim(u8, line[idx + 1 ..], " \t");
            }
        }
    }
    return null;
}

fn queryValue(query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=');
        const k = if (eq) |i| pair[0..i] else pair;
        if (std.mem.eql(u8, k, key)) return if (eq) |i| pair[i + 1 ..] else "";
    }
    return null;
}

fn queryToObj(a: Allocator, query: []const u8) J {
    var o = JS.obj();
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const k = urlDecodeQuery(a, pair[0..eq]);
        const v = urlDecodeQuery(a, pair[eq + 1 ..]);
        JS.putStr(a, &o, k, v) catch {};
    }
    return o;
}

fn constantEq(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var acc: u8 = 0;
    for (a, b) |x, y| acc |= x ^ y;
    return acc == 0;
}

fn cookieName(a: Allocator, port: u16) ![]u8 {
    return std.fmt.allocPrint(a, "freehand_token_{d}", .{port});
}

fn ownHost(req: *const Request, port: u16, a: Allocator) bool {
    const host = headerOf(req, "host") orelse return false;
    const h1 = std.fmt.allocPrint(a, "127.0.0.1:{d}", .{port}) catch return false;
    const h2 = std.fmt.allocPrint(a, "localhost:{d}", .{port}) catch return false;
    return std.mem.eql(u8, host, h1) or std.mem.eql(u8, host, h2);
}

fn originAllowed(hub: *Hub, a: Allocator, req: *const Request) bool {
    if (headerOf(req, "origin")) |origin| {
        const o1 = std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{hub.port}) catch return false;
        const o2 = std.fmt.allocPrint(a, "http://localhost:{d}", .{hub.port}) catch return false;
        if (!std.mem.eql(u8, origin, o1) and !std.mem.eql(u8, origin, o2)) return false;
    }
    return true;
}

fn jsonContentType(req: *const Request) bool {
    const ctype = headerOf(req, "content-type") orelse "";
    const base = if (std.mem.indexOfScalar(u8, ctype, ';')) |i| ctype[0..i] else ctype;
    return std.mem.eql(u8, std.mem.trim(u8, base, " \t"), "application/json");
}

fn presentedToken(hub: *Hub, a: Allocator, req: *const Request) []const u8 {
    var given: []const u8 = "";
    if (headerOf(req, "cookie")) |cookie| {
        const cname = cookieName(a, hub.port) catch return "";
        var it = std.mem.splitScalar(u8, cookie, ';');
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t");
            const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
            if (std.mem.eql(u8, trimmed[0..eq], cname)) given = trimmed[eq + 1 ..];
        }
    }
    if (headerOf(req, "authorization")) |auth| {
        const trimmed = std.mem.trim(u8, auth, " \t");
        if (trimmed.len > 7 and std.ascii.eqlIgnoreCase(trimmed[0..7], "bearer ")) given = trimmed[7..];
    }
    return given;
}

fn allowed(hub: *Hub, a: Allocator, req: *const Request, changing: bool) bool {
    if (!ownHost(req, hub.port, a)) return false;
    if (!originAllowed(hub, a, req)) return false;
    if (changing and !jsonContentType(req)) return false;
    return constantEq(presentedToken(hub, a, req), hub.token);
}

/// A2A accepts the local web token (cookie/bearer) as the local tenant plus optional per-tenant
/// bearer tokens mapped by `a2a_tenants` / TOKENCODE_A2A_TENANTS.
fn resolveA2AAuth(hub: *Hub, a: Allocator, req: *const Request, changing: bool) ?*const a2a_mod.TenantPolicy {
    if (!ownHost(req, hub.port, a)) return null;
    if (!originAllowed(hub, a, req)) return null;
    if (changing and !jsonContentType(req)) return null;
    return hub.a2a_tenants.resolve(a, presentedToken(hub, a, req));
}

fn bodyLimit(st: J) usize {
    for ([_][]const u8{ "web_body_max_bytes", "api_body_max_bytes", "web_max_body_bytes" }) |key| {
        if (JS.get(st, key)) |v| {
            if (v == .integer and v.integer > 0) return @intCast(std.math.clamp(v.integer, @as(i64, MIN_BODY_MAX), @as(i64, DEFAULT_BODY_MAX)));
        }
    }
    for ([_][]const u8{ "TOKENCODE_WEB_BODY_MAX_BYTES", "TOKENCODE_API_BODY_MAX_BYTES" }) |name| {
        if (env.get(name)) |raw| {
            if (std.fmt.parseInt(usize, std.mem.trim(u8, raw, " \t\r\n"), 10)) |n| {
                if (n > 0) return std.math.clamp(n, MIN_BODY_MAX, DEFAULT_BODY_MAX);
            } else |_| {}
        }
    }
    return DEFAULT_BODY_MAX;
}

fn apiRateLimit(st: J) u32 {
    for ([_][]const u8{ "api_rate_limit", "api_rate_limit_per_min", "web_rate_limit" }) |key| {
        if (JS.get(st, key)) |v| {
            const n = JS.intOf(v);
            if (n == 0) return 0;
            if (n > 0) return @intCast(@min(n, @as(i64, 100000)));
        }
    }
    for ([_][]const u8{ "TOKENCODE_API_RATE_LIMIT", "TOKENCODE_API_RATE_LIMIT_PER_MIN" }) |name| {
        if (env.get(name)) |raw| {
            if (std.fmt.parseInt(u32, std.mem.trim(u8, raw, " \t\r\n"), 10)) |n| return @min(n, 100000) else |_| {}
        }
    }
    return DEFAULT_API_RATE_LIMIT;
}

fn journalRetention(st: J) usize {
    for ([_][]const u8{ "web_sse_retention", "web_sse_max_events", "sse_retention" }) |key| {
        if (JS.get(st, key)) |v| {
            if (v == .integer and v.integer > 0) return @intCast(std.math.clamp(v.integer, 1, @as(i64, web_journal.MAX_EVENTS)));
        }
    }
    for ([_][]const u8{ "TOKENCODE_WEB_SSE_RETENTION", "TOKENCODE_SSE_RETENTION" }) |name| {
        if (env.get(name)) |raw| {
            if (std.fmt.parseInt(usize, std.mem.trim(u8, raw, " \t\r\n"), 10)) |n| {
                return std.math.clamp(n, 1, web_journal.MAX_EVENTS);
            } else |_| {}
        }
    }
    return DEFAULT_SSE_RETENTION;
}

fn journalMaxBytes(st: J) usize {
    if (JS.get(st, "web_sse_journal_bytes")) |v| {
        if (v == .integer and v.integer > 0) return @intCast(std.math.clamp(v.integer, 64 * 1024, 64 * 1024 * 1024));
    }
    if (env.get("TOKENCODE_WEB_SSE_JOURNAL_BYTES")) |raw| {
        if (std.fmt.parseInt(usize, std.mem.trim(u8, raw, " \t\r\n"), 10)) |n| {
            return std.math.clamp(n, 64 * 1024, 64 * 1024 * 1024);
        } else |_| {}
    }
    return web_journal.DEFAULT_JOURNAL_BYTES;
}

fn urlDecodeQuery(a: Allocator, text: []const u8) []const u8 {
    if (std.mem.indexOfAny(u8, text, "%+") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '+') {
            out.append(a, ' ') catch return text;
        } else if (c == '%' and i + 2 < text.len) {
            const hi = std.fmt.charToDigit(text[i + 1], 16) catch {
                out.append(a, c) catch return text;
                continue;
            };
            const lo = std.fmt.charToDigit(text[i + 2], 16) catch {
                out.append(a, c) catch return text;
                continue;
            };
            out.append(a, (hi << 4) | lo) catch return text;
            i += 2;
        } else {
            out.append(a, c) catch return text;
        }
    }
    return out.toOwnedSlice(a) catch text;
}

fn queryDecoded(a: Allocator, query: []const u8, key: []const u8) ?[]const u8 {
    const raw = queryValue(query, key) orelse return null;
    return urlDecodeQuery(a, raw);
}

fn outcomeForStatus(status: u16) []const u8 {
    if (status >= 200 and status < 300) return "ok";
    if (status == 401 or status == 403) return "unauthorized";
    if (status == 404) return "not_found";
    if (status == 409) return "conflict";
    if (status == 413) return "request_too_large";
    if (status == 429) return "rate_limited";
    if (status >= 500) return "error";
    return "rejected";
}

fn statusText(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        303 => "See Other",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        409 => "Conflict",
        413 => "Payload Too Large",
        415 => "Unsupported Media Type",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
        else => "OK",
    };
}

fn writeAll(stream: *Io.net.Stream, io: Io, bytes: []const u8) bool {
    var buf: [8192]u8 = undefined;
    var w = stream.writer(io, &buf);
    w.interface.writeAll(bytes) catch return false;
    w.interface.flush() catch return false;
    return true;
}

fn writeResp(stream: *Io.net.Stream, io: Io, a: Allocator, resp: Resp) bool {
    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(a);
    head.appendSlice(a, std.fmt.allocPrint(a, "HTTP/1.1 {d} {s}\r\nServer: freehand\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n", .{ resp.status, statusText(resp.status), resp.content_type, resp.body.len }) catch return false) catch return false;
    if (resp.location) |loc| head.appendSlice(a, std.fmt.allocPrint(a, "Location: {s}\r\n", .{loc}) catch return false) catch return false;
    if (resp.set_cookie) |c| head.appendSlice(a, std.fmt.allocPrint(a, "Set-Cookie: {s}\r\n", .{c}) catch return false) catch return false;
    if (resp.content_disposition) |cd| head.appendSlice(a, std.fmt.allocPrint(a, "Content-Disposition: {s}\r\n", .{cd}) catch return false) catch return false;
    if (resp.csp) |csp| head.appendSlice(a, std.fmt.allocPrint(a, "Content-Security-Policy: {s}\r\n", .{csp}) catch return false) catch return false;
    if (resp.cache_control) |cc| head.appendSlice(a, std.fmt.allocPrint(a, "Cache-Control: {s}\r\n", .{cc}) catch return false) catch return false;
    if (resp.retry_after) |ra| head.appendSlice(a, std.fmt.allocPrint(a, "Retry-After: {s}\r\n", .{ra}) catch return false) catch return false;
    head.appendSlice(a, "\r\n") catch return false;
    var buf: [8192]u8 = undefined;
    var sw = stream.writer(io, &buf);
    sw.interface.writeAll(head.items) catch return false;
    sw.interface.writeAll(resp.body) catch return false;
    sw.interface.flush() catch return false;
    return true;
}

fn sessionDir(hub: *Hub, a: Allocator, sid: []const u8) ?[]const u8 {
    if (sid.len == 0 or std.mem.eql(u8, sid, ".") or std.mem.eql(u8, sid, "..") or std.mem.indexOfScalar(u8, sid, '/') != null) return null;
    const home = env.freehandHome(a) catch return null;
    const dir = std.fs.path.join(a, &.{ home, "sessions", sid }) catch return null;
    if (!fsutil.exists(ioOf(hub), std.fs.path.join(a, &.{ dir, "session.json" }) catch return null)) return null;
    return dir;
}

fn ioOf(hub: *Hub) Io {
    return hub.io;
}

fn sessionMeta(io: Io, a: Allocator, dir: []const u8) J {
    return fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, ".state", "meta.json" }) catch return JS.obj()) orelse JS.obj();
}

fn sessionConfig(io: Io, a: Allocator, dir: []const u8) !config.Config {
    const raw = fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, "config.json" }) catch return config.Config.defaults(a)) orelse JS.obj();
    return config.Config.fromJson(a, raw);
}

fn historyFor(io: Io, a: Allocator, dir: []const u8) J {
    var out: JS.Arr = undefined;
    var arr = JS.arr(a);
    out = arr.array;
    var asked: i64 = 0;
    const entries = export_mod.timeline(io, a, dir);
    for (entries) |e| {
        switch (e) {
            .user => |u| {
                var o = JS.obj();
                JS.putStr(a, &o, "type", "user") catch {};
                JS.putStr(a, &o, "text", u.text) catch {};
                JS.putBool(a, &o, "queued", u.queued) catch {};
                JS.putInt(a, &o, "images", @intCast(u.images)) catch {};
                if (!u.queued) {
                    JS.putInt(a, &o, "n", asked) catch {};
                    asked += 1;
                }
                arr.array.append(o) catch {};
            },
            .shared => |text| {
                var o = JS.obj();
                JS.putStr(a, &o, "type", "shared") catch {};
                JS.putStr(a, &o, "text", text) catch {};
                arr.array.append(o) catch {};
            },
            .assistant => |text| {
                var o = JS.obj();
                JS.putStr(a, &o, "type", "assistant") catch {};
                JS.putStr(a, &o, "text", text) catch {};
                arr.array.append(o) catch {};
            },
            .tool => |t| {
                var o = JS.obj();
                JS.putStr(a, &o, "type", "tool") catch {};
                JS.putStr(a, &o, "name", t.kind) catch {};
                JS.put(a, &o, "args", t.args) catch {};
                JS.putBool(a, &o, "done", t.result != null) catch {};
                JS.putBool(a, &o, "ok", true) catch {};
                JS.putStr(a, &o, "status", "") catch {};
                if (t.result) |r| {
                    if (std.mem.eql(u8, t.kind, "bash")) {
                        const out_text = export_mod.bashOutput(io, a, &t);
                        JS.putStr(a, &o, "output", out_text) catch {};
                        const killed = JS.truthy(JS.get(r, "killed") orelse .null);
                        const code = JS.intField(r, "exit_code");
                        const dur = JS.numberField(r, "duration_s") orelse 0.0;
                        JS.putBool(a, &o, "ok", code == 0 and !killed) catch {};
                        JS.putStr(a, &o, "status", if (killed) "killed" else if (code == 0) (std.fmt.allocPrint(a, "{d:.1}s", .{dur}) catch "ok") else (std.fmt.allocPrint(a, "exit {d}", .{code}) catch "exit")) catch {};
                    }
                } else {
                    JS.putBool(a, &o, "ok", false) catch {};
                    JS.putStr(a, &o, "status", "no result") catch {};
                }
                arr.array.append(o) catch {};
            },
            .finish => |f| {
                var o = JS.obj();
                JS.putStr(a, &o, "type", "finish") catch {};
                JS.putStr(a, &o, "summary", f.summary) catch {};
                arr.array.append(o) catch {};
            },
            .edit => |edit_entry| {
                var o = JS.obj();
                JS.putStr(a, &o, "type", "context_edit") catch {};
                const viewed = JS.get(edit_entry, "viewed") orelse .null;
                if (viewed == .array and viewed.array.items.len != 0) {
                    JS.putStr(a, &o, "note", export_mod.viewedNote(a, viewed) catch "") catch {};
                    JS.putBool(a, &o, "viewed", true) catch {};
                } else {
                    JS.putStr(a, &o, "note", export_mod.editNote(a, edit_entry) catch "") catch {};
                    JS.putBool(a, &o, "you", JS.truthy(JS.get(edit_entry, "you") orelse .null)) catch {};
                }
                arr.array.append(o) catch {};
            },
            .compaction => |comp| {
                var o = JS.obj();
                JS.putStr(a, &o, "type", "compaction") catch {};
                JS.putStr(a, &o, "note", export_mod.compactionNote(a, comp) catch "") catch {};
                arr.array.append(o) catch {};
            },
            .interrupt => {
                var o = JS.obj();
                JS.putStr(a, &o, "type", "interrupt") catch {};
                arr.array.append(o) catch {};
            },
            .refusal => {
                var o = JS.obj();
                JS.putStr(a, &o, "type", "turn_end") catch {};
                JS.putStr(a, &o, "status", "stopped_refusal") catch {};
                JS.putStr(a, &o, "summary", "") catch {};
                arr.array.append(o) catch {};
            },
        }
    }
    return arr;
}

fn stateFor(hub: *Hub, a: Allocator, dir: []const u8) J {
    const io = hub.io;
    const info = session.info(io, a, dir) catch null;
    const meta = sessionMeta(io, a, dir);
    const cfg = sessionConfig(io, a, dir) catch config.Config{ .v = JS.obj(), .a = a };
    var out = JS.obj();
    const id = std.fs.path.basename(dir);
    JS.putStr(a, &out, "id", id) catch {};
    JS.putStr(a, &out, "title", if (info) |s| s.title else "") catch {};
    const cwd = if (info) |s| (s.cwd() orelse "") else "";
    JS.putStr(a, &out, "cwd", cwd) catch {};
    JS.putBool(a, &out, "busy", hub.busy(id)) catch {};
    const project: J = if (info) |s| (if (JS.get(s.data, "project")) |p| p else .null) else .null;
    if (project == .string and project.string.len != 0) {
        JS.putStr(a, &out, "project", project.string) catch {};
    } else {
        JS.putStr(a, &out, "project", cwd) catch {};
    }
    JS.putBool(a, &out, "stopping", false) catch {};
    JS.putNull(a, &out, "retry") catch {};
    JS.putNull(a, &out, "transport_notice") catch {};
    JS.putBool(a, &out, "elsewhere", false) catch {};
    JS.putBool(a, &out, "pinned", if (info) |s| JS.truthy(JS.get(s.data, "pinned") orelse .null) else false) catch {};
    JS.putBool(a, &out, "archived", if (info) |s| JS.truthy(JS.get(s.data, "archived") orelse .null) else false) catch {};
    JS.put(a, &out, "model", JS.get(cfg.v, "model") orelse .null) catch {};
    JS.put(a, &out, "reasoning_effort", JS.get(cfg.v, "reasoning_effort") orelse .null) catch {};
    JS.put(a, &out, "compaction", JS.get(cfg.v, "compaction") orelse .null) catch {};
    JS.putBool(a, &out, "progress_updates", if (JS.get(cfg.v, "progress_updates")) |v| (v == .bool and v.bool) else false) catch {};
    const nq = if (JS.get(cfg.v, "next_question")) |v| (v == .bool and v.bool) else false;
    JS.putBool(a, &out, "next_question", nq) catch {};
    const marker = fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, ".state", "workbench.json" }) catch "") orelse JS.obj();
    const outcome = JS.string(marker, "outcome") orelse "";
    const sturn = JS.string(marker, "turn_id") orelse "";
    if (!hub.busy(id) and sturn.len != 0 and (std.mem.eql(u8, outcome, "replied") or std.mem.eql(u8, outcome, "done"))) {
        JS.putStr(a, &out, "suggestion_turn", sturn) catch {};
    } else JS.putNull(a, &out, "suggestion_turn") catch {};
    JS.putStr(a, &out, "provider", cfg.text("provider") orelse "openai-responses") catch {};
    JS.put(a, &out, "account", JS.obj()) catch {};
    const last_ctx = JS.intField(meta, "last_context_tokens");
    JS.putInt(a, &out, "context_tokens", last_ctx) catch {};
    JS.put(a, &out, "context_window", JS.get(cfg.v, "context_window") orelse .null) catch {};
    JS.putFloat(a, &out, "context_share", 0.0) catch {};
    JS.putStr(a, &out, "cost", "") catch {};
    JS.putInt(a, &out, "model_calls", JS.intField(meta, "model_calls")) catch {};
    JS.putNull(a, &out, "since") catch {};
    JS.putBool(a, &out, "steer", false) catch {};
    JS.putInt(a, &out, "commands", JS.intField(meta, "bash_calls")) catch {};
    const items = fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, "transcript.json" }) catch "") orelse JS.obj();
    JS.putInt(a, &out, "items", if (JS.get(items, "items")) |it| (if (it == .array) @as(i64, @intCast(it.array.items.len)) else 0) else 0) catch {};
    JS.putNull(a, &out, "undo_off") catch {};
    JS.put(a, &out, "queued", JS.arr(a)) catch {};
    JS.put(a, &out, "queued_messages", JS.arr(a)) catch {};
    JS.put(a, &out, "pending", JS.obj()) catch {};
    return out;
}

fn rowFor(hub: *Hub, a: Allocator, s: session.SessionInfo) J {
    var o = JS.obj();
    JS.putStr(a, &o, "id", s.id) catch {};
    JS.putStr(a, &o, "title", s.title) catch {};
    JS.putFloat(a, &o, "updated", s.updated) catch {};
    JS.putFloat(a, &o, "asked", s.asked) catch {};
    const cwd = s.cwd() orelse "No project";
    JS.putStr(a, &o, "project", if (s.cwd() != null) std.fs.path.basename(cwd) else "No project") catch {};
    JS.putStr(a, &o, "branch", "") catch {};
    JS.putInt(a, &o, "calls", s.turns) catch {};
    JS.putBool(a, &o, "busy", hub.busy(s.id)) catch {};
    JS.putBool(a, &o, "pinned", JS.truthy(JS.get(s.data, "pinned") orelse .null)) catch {};
    JS.putBool(a, &o, "archived", JS.truthy(JS.get(s.data, "archived") orelse .null)) catch {};
    return o;
}

fn overview(hub: *Hub, a: Allocator, cwd_q: []const u8) J {
    const io = hub.io;
    const cwd = if (cwd_q.len != 0) cwd_q else hub.cwd;
    var rows_here = JS.arr(a);
    var projects = JS.arr(a);
    var project_sessions = JS.arr(a);
    var no_project_sessions = JS.arr(a);
    const dirs = session.sessionDirs(io, a) catch &.{};
    for (dirs) |d| {
        const s = (session.info(io, a, d) catch null) orelse continue;
        if (!s.interactive()) continue;
        const row = rowFor(hub, a, s);
        if (s.cwd()) |sc| {
            if (std.mem.eql(u8, sc, cwd)) rows_here.array.append(row) catch {};
            if (std.mem.eql(u8, sc, cwd)) project_sessions.array.append(row) catch {};
        } else {
            no_project_sessions.array.append(row) catch {};
        }
    }
    var proj = JS.obj();
    JS.putStr(a, &proj, "path", cwd) catch {};
    JS.putStr(a, &proj, "name", std.fs.path.basename(cwd)) catch {};
    JS.putBool(a, &proj, "missing", false) catch {};
    JS.put(a, &proj, "sessions", project_sessions) catch {};
    JS.putInt(a, &proj, "count", @intCast(project_sessions.array.items.len)) catch {};
    JS.putInt(a, &proj, "archived", 0) catch {};
    projects.array.append(proj) catch {};
    const settings_j = settings.loadSettings(io, a);
    var seen_projects: std.ArrayList([]const u8) = .empty;
    defer seen_projects.deinit(a);
    seen_projects.append(a, fsutil.canonicalize(io, a, cwd)) catch {};
    var candidates: std.ArrayList([]const u8) = .empty;
    defer candidates.deinit(a);
    var hidden: J = JS.getPath(settings_j, &.{ "web_projects", "hidden" }) orelse JS.arr(a);
    if (hidden != .array) hidden = JS.arr(a);
    if (JS.getPath(settings_j, &.{ "web_projects", "added" })) |added| if (added == .array) {
        for (added.array.items) |p| if (p == .string) candidates.append(a, p.string) catch {};
    };
    for (dirs) |d| {
        const s = (session.info(io, a, d) catch null) orelse continue;
        if (!s.interactive()) continue;
        if (s.cwd()) |sc| if (sc.len != 0) candidates.append(a, sc) catch {};
    }
    for (candidates.items) |raw| {
        const path = fsutil.canonicalize(io, a, raw);
        var skip = false;
        for (seen_projects.items) |seen| if (std.mem.eql(u8, seen, path)) {
            skip = true;
            break;
        };
        if (skip) continue;
        for (hidden.array.items) |h| if (h == .string and std.mem.eql(u8, h.string, path)) {
            skip = true;
            break;
        };
        if (skip) continue;
        seen_projects.append(a, path) catch {};
        var sess_arr = JS.arr(a);
        for (dirs) |d| {
            const si = (session.info(io, a, d) catch null) orelse continue;
            if (!si.interactive()) continue;
            if (si.cwd()) |sc| if (std.mem.eql(u8, fsutil.canonicalize(io, a, sc), path)) sess_arr.array.append(rowFor(hub, a, si)) catch {};
        }
        var ep = JS.obj();
        JS.putStr(a, &ep, "path", path) catch {};
        JS.putStr(a, &ep, "name", std.fs.path.basename(path)) catch {};
        JS.putBool(a, &ep, "missing", !fsutil.isDir(io, path)) catch {};
        JS.put(a, &ep, "sessions", sess_arr) catch {};
        JS.putInt(a, &ep, "count", @intCast(sess_arr.array.items.len)) catch {};
        JS.putInt(a, &ep, "archived", 0) catch {};
        projects.array.append(ep) catch {};
    }
    var no_proj = JS.obj();
    JS.putNull(a, &no_proj, "path") catch {};
    JS.putStr(a, &no_proj, "name", "No project") catch {};
    JS.putBool(a, &no_proj, "missing", false) catch {};
    JS.put(a, &no_proj, "sessions", no_project_sessions) catch {};
    JS.putInt(a, &no_proj, "count", @intCast(no_project_sessions.array.items.len)) catch {};
    JS.putInt(a, &no_proj, "archived", 0) catch {};
    var out = JS.obj();
    JS.putStr(a, &out, "version", VERSION) catch {};
    var modes = JS.arr(a);
    modes.array.append(JS.str("steer")) catch {};
    modes.array.append(JS.str("queue")) catch {};
    JS.put(a, &out, "message_modes", modes) catch {};
    JS.putStr(a, &out, "cwd", cwd) catch {};
    JS.put(a, &out, "no_project", no_proj) catch {};
    JS.putStr(a, &out, "home", env.getOr("HOME", "/root")) catch {};
    JS.put(a, &out, "sessions", rows_here) catch {};
    var cfg = config.Config.defaults(a) catch config.Config{ .v = JS.obj(), .a = a };
    if (settings.newConfig(io, a, cwd, true, JS.obj())) |fresh_res| {
        switch (fresh_res) {
            .ok => |fv| cfg = config.Config.fromJson(a, fv) catch cfg,
            .err => {},
        }
    } else |_| {}
    JS.put(a, &out, "model", JS.get(cfg.v, "model") orelse JS.str(settings.DEFAULT_MODEL)) catch {};
    JS.put(a, &out, "reasoning_effort", JS.get(cfg.v, "reasoning_effort") orelse JS.str("high")) catch {};
    JS.put(a, &out, "connections", JS.arr(a)) catch {};
    JS.put(a, &out, "projects", projects) catch {};
    JS.putInt(a, &out, "projects_total", @intCast(projects.array.items.len)) catch {};
    JS.put(a, &out, "pinned", JS.arr(a)) catch {};
    if (settings.trust(io, a, cwd)) |t| JS.putBool(a, &out, "trust", t) catch {} else JS.putNull(a, &out, "trust") catch {};
    JS.putStr(a, &out, "project", settings.projectKey(io, a, cwd)) catch {};
    var efforts = JS.arr(a);
    for ([_][]const u8{ "low", "medium", "high", "xhigh", "max" }) |e| efforts.array.append(JS.str(e)) catch {};
    JS.put(a, &out, "efforts", efforts) catch {};
    JS.putStr(a, &out, "theme", JS.string(settings_j, "web_theme") orelse "system") catch {};
    JS.putStr(a, &out, "show_thinking", JS.string(settings_j, "show_thinking") orelse "full") catch {};
    JS.putBool(a, &out, "ready", true) catch {};
    JS.putBool(a, &out, "git", settings.gitRoot(io, a, cwd) != null) catch {};
    return out;
}

fn mapTurnEvent(a: Allocator, kind: []const u8, data: J) ?J {
    if (std.mem.eql(u8, kind, "stream")) {
        const ev = JS.string(data, "event") orelse return null;
        const inner = JS.get(data, "data") orelse JS.obj();
        if (std.mem.eql(u8, ev, "response.output_text.delta")) {
            var o = JS.obj();
            JS.putStr(a, &o, "type", "text") catch {};
            JS.putStr(a, &o, "delta", JS.string(inner, "delta") orelse "") catch {};
            return o;
        }
        if (std.mem.eql(u8, ev, "response.reasoning_summary_text.delta")) {
            var o = JS.obj();
            JS.putStr(a, &o, "type", "reasoning") catch {};
            JS.putStr(a, &o, "text", JS.string(inner, "delta") orelse "") catch {};
            return o;
        }
        if (std.mem.eql(u8, ev, "response.output_item.done") or std.mem.eql(u8, ev, "response.reasoning_summary_part.done")) {
            var o = JS.obj();
            JS.putStr(a, &o, "type", "block_end") catch {};
            return o;
        }
        return null;
    }
    if (std.mem.eql(u8, kind, "model_call")) {
        var o = JS.obj();
        JS.putStr(a, &o, "type", "model_call") catch {};
        JS.put(a, &o, "turn", JS.get(data, "turn") orelse .null) catch {};
        return o;
    }
    if (std.mem.eql(u8, kind, "tool_start")) {
        var o = JS.obj();
        JS.putStr(a, &o, "type", "tool_start") catch {};
        JS.put(a, &o, "name", JS.get(data, "name") orelse .null) catch {};
        JS.put(a, &o, "args", JS.get(data, "args") orelse JS.obj()) catch {};
        return o;
    }
    if (std.mem.eql(u8, kind, "tool_end")) {
        var o = JS.obj();
        JS.putStr(a, &o, "type", "tool_end") catch {};
        JS.put(a, &o, "name", JS.get(data, "name") orelse .null) catch {};
        const result = JS.string(data, "result") orelse "";
        JS.putStr(a, &o, "output", result) catch {};
        JS.putBool(a, &o, "ok", std.mem.indexOf(u8, result, "[exit 0") != null or std.mem.indexOf(u8, result, "exit 0") != null) catch {};
        var status_buf: [64]u8 = undefined;
        var last: []const u8 = "";
        const trimmed = std.mem.trimEnd(u8, result, "\n");
        if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |i| last = trimmed[i + 1 ..] else last = trimmed;
        const status = std.fmt.bufPrint(&status_buf, "{s}", .{last}) catch "";
        JS.putStr(a, &o, "status", status) catch {};
        return o;
    }
    if (std.mem.eql(u8, kind, "transcript_edit")) {
        var o = JS.obj();
        JS.putStr(a, &o, "type", "context_edit") catch {};
        const viewed = JS.get(data, "viewed") orelse .null;
        if (viewed == .array and viewed.array.items.len != 0) {
            JS.putStr(a, &o, "note", export_mod.viewedNote(a, viewed) catch "") catch {};
            JS.putBool(a, &o, "viewed", true) catch {};
        } else {
            var d = JS.obj();
            JS.putStr(a, &d, "when", JS.string(data, "when") orelse "") catch {};
            JS.put(a, &d, "tokens_before", JS.get(data, "tokens_before") orelse .null) catch {};
            JS.put(a, &d, "tokens_after_est", JS.get(data, "tokens_after_est") orelse .null) catch {};
            JS.put(a, &d, "images_before", JS.get(data, "images_before") orelse .null) catch {};
            JS.put(a, &d, "images_after", JS.get(data, "images_after") orelse .null) catch {};
            JS.put(a, &d, "before", JS.get(data, "before") orelse .null) catch {};
            JS.put(a, &d, "after", JS.get(data, "after") orelse .null) catch {};
            JS.putStr(a, &o, "note", export_mod.editNote(a, d) catch "") catch {};
            JS.putBool(a, &o, "you", JS.string(data, "when") != null and std.mem.eql(u8, JS.string(data, "when").?, "between turns")) catch {};
        }
        return o;
    }
    if (std.mem.eql(u8, kind, "compaction")) {
        var o = JS.obj();
        JS.putStr(a, &o, "type", "compaction") catch {};
        JS.putStr(a, &o, "note", export_mod.compactionNote(a, data) catch "") catch {};
        return o;
    }
    if (std.mem.eql(u8, kind, "compaction_start")) {
        var o = JS.obj();
        JS.putStr(a, &o, "type", "compaction_start") catch {};
        return o;
    }
    if (std.mem.eql(u8, kind, "compaction_failed")) {
        var o = JS.obj();
        JS.putStr(a, &o, "type", "compaction") catch {};
        JS.putStr(a, &o, "note", export_mod.compactionNote(a, data) catch "") catch {};
        return o;
    }
    if (std.mem.eql(u8, kind, "retry")) {
        var o = JS.obj();
        JS.putStr(a, &o, "type", "retry") catch {};
        JS.put(a, &o, "reason", JS.get(data, "reason") orelse .null) catch {};
        JS.put(a, &o, "wait_s", JS.get(data, "wait_s") orelse .null) catch {};
        return o;
    }
    if (std.mem.eql(u8, kind, "approval_request") or std.mem.eql(u8, kind, "approval_resolved")) {
        var o = JS.obj();
        JS.putStr(a, &o, "type", kind) catch {};
        for ([_][]const u8{ "id", "session", "agent", "tool", "digest", "preview", "created_at", "expires_at", "state" }) |k| {
            if (JS.get(data, k)) |v| JS.put(a, &o, k, v) catch {};
        }
        return o;
    }
    return null;
}

const RunObserver = struct {
    ctx: *anyopaque,
    onEvent: *const fn (ctx: *anyopaque, a: Allocator, ev: J) void,
};

fn processTurnOutputLine(hub: *Hub, a: Allocator, sid: []const u8, line: []const u8, end_obj: *J, observer: ?RunObserver) void {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0) return;
    const msg = JS.parseMaybe(a, trimmed) orelse return;
    if (JS.get(msg, "ev")) |ev_j| {
        if (ev_j != .string) return;
        const data = JS.get(msg, "data") orelse JS.obj();
        if (mapTurnEvent(a, ev_j.string, data)) |ev| {
            hub.addEvent(sid, JS.default(a, ev) catch "{}");
            if (observer) |ob| ob.onEvent(ob.ctx, a, ev);
        }
    } else if (JS.get(msg, "end")) |end_v| {
        end_obj.* = end_v;
    }
}

fn runTurnProcess(hub: *Hub, sid: []const u8, dir: []const u8, text: []const u8, fresh: bool, snaps: ?*snapshots_mod.Snapshots, commit_id: ?[]const u8, observer: ?RunObserver) void {
    const io = hub.io;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    clearWorkbenchMarker(io, a, dir);
    suggestions_mod.cancel(io, a, dir);
    const exe = Io.Dir.cwd().realPathFileAlloc(io, "/proc/self/exe", a) catch return;
    const rnd = core.randomHex(io, a, 6) catch "000000";
    const err_path = std.fmt.allocPrint(a, "/tmp/tokencode-web-turn-{s}", .{rnd}) catch return;
    defer fsutil.removeFile(io, err_path);
    const err_file = Io.Dir.cwd().createFile(io, err_path, .{ .truncate = true }) catch return;
    var child = std.process.spawn(io, .{
        .argv = &.{ exe, "_turn", dir },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .{ .file = err_file },
        .pgid = 0,
    }) catch {
        err_file.close(io);
        return;
    };
    err_file.close(io);
    if (child.id) |pid| hub.setBusy(sid, pid);
    defer hub.setBusy(sid, null);
    const info = session.info(io, a, dir) catch null;
    const cwd = if (info) |s| (s.cwd() orelse hub.cwd) else hub.cwd;
    var start = JS.obj();
    JS.putStr(a, &start, "text", text) catch {};
    JS.put(a, &start, "parts", JS.arr(a)) catch {};
    JS.putBool(a, &start, "fresh", fresh) catch {};
    JS.put(a, &start, "notes", JS.arr(a)) catch {};
    JS.put(a, &start, "inbox", JS.arr(a)) catch {};
    JS.putStr(a, &start, "cwd", cwd) catch {};
    const start_line = std.fmt.allocPrint(a, "{s}\n", .{JS.default(a, start) catch "{}"}) catch "";
    if (child.stdin) |stdin_file| {
        stdin_file.writeStreamingAll(io, start_line) catch {};
        stdin_file.close(io);
        child.stdin = null;
    }
    const stdout_file = child.stdout orelse return;
    child.stdout = null;
    var end_obj: J = JS.obj();
    {
        var rbuf: [4096]u8 = undefined;
        var rd = stdout_file.reader(io, &rbuf);
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(a);
        var discarding = false;
        var chunk: [8192]u8 = undefined;
        while (true) {
            const n = rd.interface.readSliceShort(&chunk) catch break;
            if (n == 0) break;
            pending.appendSlice(a, chunk[0..n]) catch break;
            while (std.mem.indexOfScalar(u8, pending.items, '\n')) |nl| {
                const line = pending.items[0..nl];
                if (!discarding) processTurnOutputLine(hub, a, sid, line, &end_obj, observer);
                discarding = false;
                const rest_len = pending.items.len - (nl + 1);
                std.mem.copyForwards(u8, pending.items[0..rest_len], pending.items[nl + 1 ..]);
                pending.shrinkRetainingCapacity(rest_len);
            }
            if (pending.items.len > MAX_TURN_LINE) {
                pending.clearRetainingCapacity();
                discarding = true;
            }
        }
        if (!discarding and pending.items.len > 0) processTurnOutputLine(hub, a, sid, pending.items, &end_obj, observer);
    }
    stdout_file.close(io);
    processWait(io, &child, 5.0);
    const outcome = JS.string(end_obj, "outcome") orelse "error";
    const status = JS.string(end_obj, "status") orelse (if (std.mem.eql(u8, outcome, "cancelled")) "interrupted" else "error");
    const summary = JS.string(end_obj, "summary") orelse "";
    {
        const state_dir = std.fs.path.join(a, &.{ dir, ".state" }) catch "";
        if (state_dir.len != 0) fsutil.makePath(io, state_dir);
        var marker = JS.obj();
        JS.putStr(a, &marker, "outcome", status) catch {};
        JS.putFloat(a, &marker, "time", core.now()) catch {};
        if (std.mem.eql(u8, status, "replied") or std.mem.eql(u8, status, "done")) {
            const tid = core.randomHex(io, a, 12) catch "";
            JS.putStr(a, &marker, "turn_id", tid) catch {};
        } else JS.putNull(a, &marker, "turn_id") catch {};
        JS.putStr(a, &marker, "summary", providers.utf8Take(summary, 300)) catch {};
        fsutil.atomicWriteJson(io, a, std.fs.path.join(a, &.{ dir, ".state", "workbench.json" }) catch "", marker, null) catch {};
    }
    if (snaps) |sp| {
        if (commit_id) |cid| {
            switch (sp.commit("after")) {
                .ok => |to| {
                    sp.finish(cid, to);
                    switch (sp.diff(cid, to, 0, "")) {
                        .ok => |d| {
                            if (d.files.array.items.len != 0) {
                                var ch = JS.obj();
                                JS.putStr(a, &ch, "type", "changes") catch {};
                                JS.put(a, &ch, "files", d.files) catch {};
                                JS.putStr(a, &ch, "commit", cid) catch {};
                                JS.putStr(a, &ch, "to", to) catch {};
                                hub.addEvent(sid, JS.default(a, ch) catch "{}");
                                var jf = JS.obj();
                                JS.putStr(a, &jf, "kind", "changes") catch {};
                                JS.put(a, &jf, "files", d.files) catch {};
                                JS.putStr(a, &jf, "commit", cid) catch {};
                                JS.putStr(a, &jf, "to", to) catch {};
                                fsutil.appendLine(io, a, std.fs.path.join(a, &.{ dir, "log", "journal.jsonl" }) catch "", JS.unicode(a, jf) catch "{}");
                            }
                        },
                        .err => {},
                    }
                },
                .err => {},
            }
        }
    }
    const st = stateFor(hub, a, dir);
    var te = JS.obj();
    JS.putStr(a, &te, "type", "turn_end") catch {};
    JS.putStr(a, &te, "status", status) catch {};
    JS.putStr(a, &te, "summary", summary) catch {};
    JS.put(a, &te, "state", st) catch {};
    hub.addEvent(sid, JS.default(a, te) catch "{}");
    var idle = JS.obj();
    JS.putStr(a, &idle, "type", "idle") catch {};
    JS.put(a, &idle, "state", st) catch {};
    hub.addEvent(sid, JS.default(a, idle) catch "{}");
}

fn processWait(io: Io, child: *std.process.Child, timeout_s: f64) void {
    const pid = child.id orelse return;
    const start = core.now();
    while (true) {
        var status: c_int = 0;
        const r = std.c.waitpid(pid, &status, std.posix.W.NOHANG);
        if (r == pid) {
            child.id = null;
            return;
        }
        if (core.now() - start >= timeout_s) {
            std.posix.kill(-pid, .KILL) catch {};
            var st2: c_int = 0;
            _ = std.c.waitpid(pid, &st2, 0);
            child.id = null;
            return;
        }
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
}

fn respondJson(stream: *Io.net.Stream, io: Io, a: Allocator, resp: Resp) bool {
    return writeResp(stream, io, a, resp);
}

fn parseJsonObject(a: Allocator, body: []const u8) union(enum) { ok: J, err: []const u8 } {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len == 0) return .{ .ok = JS.obj() };
    const parsed = JS.parseMaybe(a, trimmed) orelse return .{ .err = "The request body is not JSON." };
    if (parsed != .object) return .{ .err = "The request body must be a JSON object." };
    return .{ .ok = parsed };
}

fn writeJsonStatus(stream: *Io.net.Stream, io: Io, a: Allocator, status: u16, body: J) void {
    _ = writeResp(stream, io, a, .{ .status = status, .body = JS.unicode(a, body) catch "{}", .content_type = "application/json; charset=utf-8", .cache_control = "no-store" });
}

fn v1RateResp(hub: *Hub, a: Allocator, req: *const Request, st: J) ?Resp {
    const limit = apiRateLimit(st);
    if (limit == 0) return null;
    const dec = hub.limiter.check("api:local", limit, core.now());
    if (dec.allowed) return null;
    var rr = v1WrapError(a, 429, -32029, "rate limit exceeded");
    rr.retry_after = std.fmt.allocPrint(a, "{d}", .{dec.retry_after_s}) catch "1";
    hub.auditEvent(req.method, req.path, 429, "rate_limited", "local", "local", 0, req.body.len);
    return rr;
}

fn handleConn(hub: *Hub, stream_in: Io.net.Stream) void {
    const io = hub.io;
    const started = core.now();
    var stream = stream_in;
    defer stream.close(io);
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Read the bounded request head (headers are capped independently from the body).
    var rbuf: [4096]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var head_buf: std.ArrayList(u8) = .empty;
    defer head_buf.deinit(a);
    var head_done = false;
    while (head_buf.items.len < MAX_HEAD) {
        const b = r.interface.takeByte() catch break;
        head_buf.append(a, b) catch break;
        if (head_buf.items.len >= 4 and std.mem.eql(u8, head_buf.items[head_buf.items.len - 4 ..], "\r\n\r\n")) {
            head_done = true;
            break;
        }
    }
    const head = head_buf.items;
    if (head.len < 4) return;
    if (!head_done) {
        _ = writeResp(&stream, io, a, .{ .status = 431, .body = "Request headers are too large.\n", .content_type = "text/plain; charset=utf-8" });
        return;
    }
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return;
    const first = head[0..line_end];
    var parts_it = std.mem.splitScalar(u8, first, ' ');
    const method = parts_it.next() orelse return;
    const target = parts_it.next() orelse return;
    const qm = std.mem.indexOfScalar(u8, target, '?');
    const path = if (qm) |i| target[0..i] else target;
    const query = if (qm) |i| target[i + 1 ..] else "";

    var content_length: usize = 0;
    var saw_cl = false;
    var bad_header = false;
    var chunked = false;
    var header_count: usize = 0;
    {
        var it = std.mem.splitSequence(u8, head, "\r\n");
        _ = it.next();
        while (it.next()) |line| {
            if (line.len == 0) break;
            header_count += 1;
            if (header_count > 200) bad_header = true;
            if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                const raw = std.mem.trim(u8, line["content-length:".len..], " \t");
                if (saw_cl or raw.len == 0) {
                    bad_header = true;
                } else {
                    saw_cl = true;
                    content_length = std.fmt.parseInt(usize, raw, 10) catch blk: {
                        bad_header = true;
                        break :blk 0;
                    };
                }
            } else if (std.ascii.startsWithIgnoreCase(line, "transfer-encoding:")) {
                const raw = std.mem.trim(u8, line["transfer-encoding:".len..], " \t");
                if (raw.len != 0 and !std.ascii.eqlIgnoreCase(raw, "identity")) chunked = true;
            }
        }
    }
    if (bad_header) {
        _ = respondJson(&stream, io, a, errResp(a, 400, "Malformed request headers."));
        return;
    }
    if (chunked) {
        _ = respondJson(&stream, io, a, errResp(a, 400, "Chunked request bodies are not supported."));
        return;
    }
    const boot_st = settings.loadSettings(io, a);
    const max_body = bodyLimit(boot_st);
    var req = Request{ .method = method, .target = target, .path = path, .query = query, .head = head, .body = "" };
    if (content_length > max_body) {
        if (std.mem.startsWith(u8, path, "/api/v1/") or std.mem.eql(u8, path, "/a2a")) {
            hub.auditEvent(method, path, 413, "request_too_large", "local", "anonymous", 0, content_length);
        }
        const resp = if (std.mem.startsWith(u8, path, "/api/v1/")) v1WrapError(a, 413, -32030, "request body too large") else errResp(a, 413, "The request is too large.");
        _ = respondJson(&stream, io, a, resp);
        return;
    }
    var body_buf: std.ArrayList(u8) = .empty;
    defer body_buf.deinit(a);
    var left = content_length;
    var tmp: [8192]u8 = undefined;
    var incomplete = false;
    while (left > 0) {
        const want = @min(left, tmp.len);
        const n = r.interface.readSliceShort(tmp[0..want]) catch blk: {
            incomplete = true;
            break :blk 0;
        };
        if (n == 0) {
            incomplete = true;
            break;
        }
        body_buf.appendSlice(a, tmp[0..n]) catch break;
        left -= n;
    }
    if (incomplete) {
        if (std.mem.startsWith(u8, path, "/api/v1/")) hub.auditEvent(method, path, 400, "incomplete_body", "local", "anonymous", 0, body_buf.items.len);
        _ = respondJson(&stream, io, a, errResp(a, 400, "The request body is incomplete."));
        return;
    }
    req.body = body_buf.items;

    // Static UI, token bootstrap, API v1 reads, SSE streams, and the legacy GET surface.
    if (std.mem.eql(u8, method, "GET") or std.mem.eql(u8, method, "HEAD")) {
        if (std.mem.eql(u8, path, "/") and queryValue(query, "token") != null) {
            const tok = queryValue(query, "token").?;
            if (constantEq(tok, hub.token) and ownHost(&req, hub.port, a)) {
                const cname = cookieName(a, hub.port) catch return;
                const cookie = std.fmt.allocPrint(a, "{s}={s}; HttpOnly; SameSite=Strict; Path=/", .{ cname, hub.token }) catch return;
                _ = writeResp(&stream, io, a, .{ .status = 303, .body = "", .content_type = "text/plain; charset=utf-8", .location = "/", .set_cookie = cookie });
            } else {
                _ = writeResp(&stream, io, a, .{ .status = 403, .body = "This link is not valid for the running server.\n", .content_type = "text/plain; charset=utf-8" });
            }
            return;
        }
        const is_card_path = std.mem.eql(u8, path, "/.well-known/agent-card.json") or std.mem.eql(u8, path, "/api/v1/a2a/card");
        if (hub.a2a_enabled and is_card_path) {
            const tenant = resolveA2AAuth(hub, a, &req, false) orelse {
                hub.auditEvent(method, path, 403, "unauthorized", "anonymous", "anonymous", 0, 0);
                _ = writeResp(&stream, io, a, .{ .status = 403, .body = "Open TokenCode with the address `tokencode web` printed; this one carries no sign-in.\n", .content_type = "text/plain; charset=utf-8" });
                return;
            };
            const base_url = std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{hub.port}) catch return;
            const card = a2a_mod.agentCard(a, base_url) catch return;
            _ = writeResp(&stream, io, a, .{ .status = 200, .body = JS.unicode(a, card) catch "{}", .content_type = "application/json; charset=utf-8", .cache_control = "no-store" });
            hub.auditEvent(method, path, 200, "ok", tenant.id, tenant.id, (core.now() - started) * 1000.0, 0);
            return;
        }
        if (!allowed(hub, a, &req, false)) {
            if (std.mem.startsWith(u8, path, "/api/v1/") or std.mem.eql(u8, path, "/a2a") or is_card_path) {
                hub.auditEvent(method, path, 403, "unauthorized", "anonymous", "anonymous", 0, 0);
            }
            _ = writeResp(&stream, io, a, .{ .status = 403, .body = "Open TokenCode with the address `tokencode web` printed; this one carries no sign-in.\n", .content_type = "text/plain; charset=utf-8" });
            return;
        }
        // Versioned resumable SSE stream (opt-in API v1).
        const sse_parts = splitPath(a, path) catch &.{};
        if (sse_parts.len == 5 and std.mem.eql(u8, sse_parts[0], "api") and std.mem.eql(u8, sse_parts[1], "v1") and std.mem.eql(u8, sse_parts[2], "sessions") and std.mem.eql(u8, sse_parts[4], "events")) {
            if (!hub.api_v1) {
                _ = respondJson(&stream, io, a, errResp(a, 404, "API v1 is disabled."));
                return;
            }
            const st = settings.loadSettings(io, a);
            if (v1RateResp(hub, a, &req, st)) |rr| {
                _ = respondJson(&stream, io, a, rr);
                return;
            }
            const sid = sse_parts[3];
            const dir = sessionDir(hub, a, sid) orelse {
                const rr = v1WrapError(a, 404, -32004, "session not found");
                _ = respondJson(&stream, io, a, rr);
                hub.auditEvent(method, path, 404, "not_found", "local", "local", (core.now() - started) * 1000.0, 0);
                return;
            };
            const after: u64 = blk: {
                if (headerOf(&req, "last-event-id")) |v| if (std.fmt.parseInt(u64, v, 10)) |x| break :blk x else |_| {};
                if (queryValue(query, "after")) |v| if (std.fmt.parseInt(u64, v, 10)) |x| break :blk x else |_| {};
                break :blk 0;
            };
            const wait_ms: u64 = blk: {
                if (queryValue(query, "max_wait_ms")) |v| if (std.fmt.parseInt(u64, v, 10)) |x| break :blk std.math.clamp(x, 1000, 600000) else |_| {};
                break :blk 60000;
            };
            hub.auditEvent(method, path, 200, "stream", "local", "local", (core.now() - started) * 1000.0, 0);
            streamEventsV1(hub, &stream, a, sid, dir, after, wait_ms);
            return;
        }
        if (std.mem.startsWith(u8, path, "/api/v1/")) {
            if (!hub.api_v1) {
                _ = respondJson(&stream, io, a, errResp(a, 404, "API v1 is disabled."));
                return;
            }
            const st = settings.loadSettings(io, a);
            if (v1RateResp(hub, a, &req, st)) |rr| {
                _ = respondJson(&stream, io, a, rr);
                return;
            }
            const vparts = splitPath(a, path) catch &.{};
            const vresp = apiV1Get(hub, a, &req, vparts);
            _ = respondJson(&stream, io, a, vresp);
            hub.auditEvent(method, path, vresp.status, outcomeForStatus(vresp.status), "local", "local", (core.now() - started) * 1000.0, 0);
            return;
        }
        if (assets.find(path)) |f| {
            var body = f.data;
            if (std.mem.eql(u8, path, "/")) {
                const themed = std.mem.replaceOwned(u8, a, f.data, "<html lang=\"en\">", "<html lang=\"en\" data-theme=\"system\">") catch f.data;
                body = themed;
            }
            _ = writeResp(&stream, io, a, .{ .status = 200, .body = body, .content_type = f.mime, .csp = PAGE_CSP });
            return;
        }
        const parts = splitPath(a, path) catch &.{};
        if (parts.len == 4 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "sessions") and std.mem.eql(u8, parts[3], "events")) {
            const sid = parts[2];
            const dir = sessionDir(hub, a, sid) orelse {
                _ = respondJson(&stream, io, a, errResp(a, 404, "No such session."));
                return;
            };
            const after: u64 = blk: {
                if (headerOf(&req, "last-event-id")) |v| {
                    if (std.fmt.parseInt(u64, v, 10)) |x| break :blk x else |_| {}
                }
                if (queryValue(query, "after")) |v| {
                    if (std.fmt.parseInt(u64, v, 10)) |x| break :blk x else |_| {}
                }
                break :blk 0;
            };
            streamEvents(hub, &stream, a, sid, dir, after);
            return;
        }
        const resp = handleGet(hub, a, &req, parts);
        _ = respondJson(&stream, io, a, resp);
        return;
    }

    if (std.mem.eql(u8, method, "POST") or std.mem.eql(u8, method, "PATCH") or std.mem.eql(u8, method, "DELETE")) {
        const is_a2a_path = std.mem.eql(u8, path, "/a2a") or std.mem.eql(u8, path, "/api/v1/a2a");
        if (std.mem.eql(u8, method, "POST") and is_a2a_path) {
            if (!hub.a2a_enabled) {
                if (resolveA2AAuth(hub, a, &req, true) == null) {
                    hub.auditEvent(method, path, 403, "unauthorized", "anonymous", "anonymous", 0, req.body.len);
                    _ = respondJson(&stream, io, a, errResp(a, 403, "This request did not come from TokenCode's own page."));
                } else {
                    _ = respondJson(&stream, io, a, errResp(a, 404, "A2A adapter is disabled."));
                }
                return;
            }
            const tenant = resolveA2AAuth(hub, a, &req, true) orelse {
                hub.auditEvent(method, path, 403, "unauthorized", "anonymous", "anonymous", 0, req.body.len);
                _ = respondJson(&stream, io, a, errResp(a, 403, "This request did not come from TokenCode's own page."));
                return;
            };
            if (req.body.len > tenant.max_request_bytes) {
                hub.auditEvent(method, path, 413, "request_too_large", tenant.id, tenant.id, 0, req.body.len);
                _ = respondJson(&stream, io, a, errResp(a, 413, "The request is too large for this tenant."));
                return;
            }
            const parsed = parseJsonObject(a, req.body);
            const data = switch (parsed) {
                .ok => |v| v,
                .err => |m| {
                    hub.auditEvent(method, path, 400, "rejected", tenant.id, tenant.id, 0, req.body.len);
                    _ = respondJson(&stream, io, a, errResp(a, 400, m));
                    return;
                },
            };
            if (tenant.rate_limit > 0) {
                const rkey = std.fmt.allocPrint(a, "a2a:{s}", .{tenant.id}) catch "a2a:local";
                const dec = hub.limiter.check(rkey, tenant.rate_limit, core.now());
                if (!dec.allowed) {
                    const id_j: J = JS.get(data, "id") orelse .null;
                    writeJsonStatus(&stream, io, a, 429, a2aErrorJ(a, id_j, -32029, "tenant rate limit exceeded"));
                    hub.auditEvent(method, path, 429, "rate_limited", tenant.id, tenant.id, 0, req.body.len);
                    return;
                }
            }
            const ar = handleA2A(hub, &stream, a, &req, data, tenant);
            hub.auditEvent(method, path, ar.status, ar.outcome, tenant.id, tenant.id, (core.now() - started) * 1000.0, req.body.len);
            return;
        }
        if (!allowed(hub, a, &req, true)) {
            if (std.mem.startsWith(u8, path, "/api/v1/")) {
                hub.auditEvent(method, path, 403, "unauthorized", "anonymous", "anonymous", 0, req.body.len);
            }
            _ = respondJson(&stream, io, a, errResp(a, 403, "This request did not come from TokenCode's own page."));
            return;
        }
        const parsed_body = parseJsonObject(a, req.body);
        const data = switch (parsed_body) {
            .ok => |v| v,
            .err => |m| {
                if (std.mem.startsWith(u8, path, "/api/v1/")) hub.auditEvent(method, path, 400, "rejected", "local", "local", 0, req.body.len);
                _ = respondJson(&stream, io, a, errResp(a, 400, m));
                return;
            },
        };
        const parts = splitPath(a, path) catch &.{};
        if (std.mem.startsWith(u8, path, "/api/v1/")) {
            if (!hub.api_v1) {
                _ = respondJson(&stream, io, a, errResp(a, 404, "API v1 is disabled."));
                return;
            }
            const st = settings.loadSettings(io, a);
            if (v1RateResp(hub, a, &req, st)) |rr| {
                _ = respondJson(&stream, io, a, rr);
                return;
            }
            if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/api/v1/webhooks/team")) {
                if (!hub.webhooks_enabled) {
                    const rr = v1WrapError(a, 404, -32601, "Webhook adapter is disabled.");
                    _ = respondJson(&stream, io, a, rr);
                    hub.auditEvent(method, path, 404, "not_found", "local", "local", (core.now() - started) * 1000.0, req.body.len);
                    return;
                }
                const wr = handleWebhook(hub, a, &req, data);
                _ = respondJson(&stream, io, a, wr);
                hub.auditEvent(method, path, wr.status, outcomeForStatus(wr.status), "local", "local", (core.now() - started) * 1000.0, req.body.len);
                return;
            }
            if (std.mem.eql(u8, method, "PATCH")) {
                var rr: Resp = undefined;
                if (parts.len == 4 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "v1") and std.mem.eql(u8, parts[2], "sessions")) {
                    const p = cloneParamsWithId(a, data, parts[3]);
                    rr = v1Call(hub, a, "session.update", p);
                } else if (parts.len == 4 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "v1") and std.mem.eql(u8, parts[2], "approvals")) {
                    const p = cloneParamsWithId(a, data, parts[3]);
                    rr = v1Call(hub, a, "approval.decide", p);
                } else {
                    rr = v1WrapError(a, 404, -32601, "route not found");
                }
                _ = respondJson(&stream, io, a, rr);
                hub.auditEvent(method, path, rr.status, outcomeForStatus(rr.status), "local", "local", (core.now() - started) * 1000.0, req.body.len);
                return;
            }
            if (std.mem.eql(u8, method, "DELETE")) {
                var rr: Resp = undefined;
                if (parts.len == 4 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "v1") and std.mem.eql(u8, parts[2], "sessions")) {
                    var p = JS.obj();
                    JS.putStr(a, &p, "id", parts[3]) catch {};
                    rr = v1Call(hub, a, "session.delete", p);
                } else if (parts.len == 4 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "v1") and std.mem.eql(u8, parts[2], "approvals")) {
                    var p = JS.obj();
                    JS.putStr(a, &p, "id", parts[3]) catch {};
                    rr = v1Call(hub, a, "approval.cancel", p);
                } else {
                    rr = v1WrapError(a, 404, -32601, "route not found");
                }
                _ = respondJson(&stream, io, a, rr);
                hub.auditEvent(method, path, rr.status, outcomeForStatus(rr.status), "local", "local", (core.now() - started) * 1000.0, req.body.len);
                return;
            }
            // API v1 message/turn endpoint accepts an idempotency key and streams
            // progress through the v1 SSE stream after returning 202.
            const is_msg = parts.len == 5 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "v1") and std.mem.eql(u8, parts[2], "sessions") and (std.mem.eql(u8, parts[4], "messages") or std.mem.eql(u8, parts[4], "turns"));
            if (is_msg) {
                const sid = parts[3];
                const dir = sessionDir(hub, a, sid) orelse {
                    const rr = v1WrapError(a, 404, -32004, "session not found");
                    _ = respondJson(&stream, io, a, rr);
                    hub.auditEvent(method, path, 404, "not_found", "local", "local", (core.now() - started) * 1000.0, req.body.len);
                    return;
                };
                const idem_key = headerOf(&req, "idempotency-key") orelse JS.string(data, "idempotency_key") orelse "";
                if (idem_key.len > 200) {
                    const rr = v1WrapError(a, 400, -32602, "idempotency key is too long");
                    _ = respondJson(&stream, io, a, rr);
                    hub.auditEvent(method, path, 400, "rejected", "local", "local", (core.now() - started) * 1000.0, req.body.len);
                    return;
                }
                if (idem_key.len > 0) {
                    if (hub.idemGet(idem_key)) |ent| {
                        _ = respondJson(&stream, io, a, .{ .status = ent.status, .body = ent.body, .content_type = ent.content_type });
                        hub.auditEvent(method, path, ent.status, "ok", "local", "local", (core.now() - started) * 1000.0, req.body.len);
                        return;
                    }
                }
                const text = std.mem.trim(u8, JS.string(data, "text") orelse "", " \t\r\n");
                if (text.len == 0) {
                    const rr = v1WrapError(a, 400, -32602, "the message is empty");
                    _ = respondJson(&stream, io, a, rr);
                    hub.auditEvent(method, path, 400, "rejected", "local", "local", (core.now() - started) * 1000.0, req.body.len);
                    return;
                }
                if (hub.busy(sid)) {
                    const rr = v1WrapError(a, 409, -32009, "session is busy with another turn");
                    _ = respondJson(&stream, io, a, rr);
                    hub.auditEvent(method, path, 409, "conflict", "local", "local", (core.now() - started) * 1000.0, req.body.len);
                    return;
                }
                const turn_id = std.fmt.allocPrint(a, "turn-{s}", .{core.randomHex(io, a, 6) catch "000000"}) catch "turn";
                var accepted_inner = JS.obj();
                JS.putStr(a, &accepted_inner, "turn_id", turn_id) catch {};
                JS.putStr(a, &accepted_inner, "session", sid) catch {};
                JS.putStr(a, &accepted_inner, "status", "accepted") catch {};
                var accepted = JS.obj();
                JS.putBool(a, &accepted, "ok", true) catch {};
                JS.put(a, &accepted, "result", accepted_inner) catch {};
                const resp_acc = Resp{ .status = 202, .body = JS.unicode(a, accepted) catch "{}", .content_type = "application/json; charset=utf-8", .cache_control = "no-store" };
                if (idem_key.len > 0) hub.idemPut(idem_key, resp_acc);
                _ = respondJson(&stream, io, a, resp_acc);
                hub.auditEvent(method, path, 202, "accepted", "local", "local", (core.now() - started) * 1000.0, req.body.len);
                io.sleep(.fromMilliseconds(10), .awake) catch {};
                maybeRunMessage(hub, sid, dir, data, null, null);
                return;
            }
            const idem_key = headerOf(&req, "idempotency-key") orelse JS.string(data, "idempotency_key") orelse "";
            if (idem_key.len > 0 and idem_key.len <= 200) {
                if (hub.idemGet(idem_key)) |ent| {
                    _ = respondJson(&stream, io, a, .{ .status = ent.status, .body = ent.body, .content_type = ent.content_type });
                    hub.auditEvent(method, path, ent.status, "ok", "local", "local", (core.now() - started) * 1000.0, req.body.len);
                    return;
                }
            }
            const r_v1 = apiV1Post(hub, a, &req, parts, data);
            if (idem_key.len > 0 and idem_key.len <= 200 and r_v1.status >= 200 and r_v1.status < 300) hub.idemPut(idem_key, r_v1);
            _ = respondJson(&stream, io, a, r_v1);
            hub.auditEvent(method, path, r_v1.status, outcomeForStatus(r_v1.status), "local", "local", (core.now() - started) * 1000.0, req.body.len);
            return;
        }
        if (!std.mem.eql(u8, method, "POST")) {
            _ = respondJson(&stream, io, a, errResp(a, 404, "Not found."));
            return;
        }
        // Legacy POST surface.
        if (parts.len == 4 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "sessions") and std.mem.eql(u8, parts[3], "message")) {
            const sid = parts[2];
            const dir = sessionDir(hub, a, sid) orelse {
                _ = respondJson(&stream, io, a, errResp(a, 404, "No such session."));
                return;
            };
            const text = std.mem.trim(u8, JS.string(data, "text") orelse "", " \t\r\n");
            if (text.len == 0) {
                _ = respondJson(&stream, io, a, errResp(a, 400, "The message is empty."));
                return;
            }
            clearWorkbenchMarker(io, a, dir);
            suggestions_mod.cancel(io, a, dir);
            const asked_count = countAsked(io, a, dir);
            var ue = JS.obj();
            JS.putStr(a, &ue, "type", "user") catch {};
            JS.putStr(a, &ue, "text", text) catch {};
            JS.putInt(a, &ue, "images", 0) catch {};
            JS.putInt(a, &ue, "n", asked_count) catch {};
            hub.addEvent(sid, JS.default(a, ue) catch "{}");
            const cfg = sessionConfig(io, a, dir) catch config.Config{ .v = JS.obj(), .a = a };
            const workdir = cfg.text("workdir") orelse hub.cwd;
            var snaps = snapshots_mod.Snapshots.create(io, a, dir, workdir);
            const first_line = if (std.mem.indexOfScalar(u8, text, '\n')) |i| text[0..i] else text;
            const commit_id = snaps.checkpoint(first_line);
            var started_j = JS.obj();
            JS.putStr(a, &started_j, "result", "started") catch {};
            _ = respondJson(&stream, io, a, jsonResp(a, started_j));
            io.sleep(.fromMilliseconds(10), .awake) catch {};
            maybeRunMessage(hub, sid, dir, data, &snaps, commit_id);
            return;
        }
        if (parts.len == 4 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "sessions") and std.mem.eql(u8, parts[3], "interrupt")) {
            const sid = parts[2];
            if (sessionDir(hub, a, sid) == null) {
                _ = respondJson(&stream, io, a, errResp(a, 404, "No such session."));
                return;
            }
            _ = hub.interrupt(sid);
            var o = JS.obj();
            JS.putBool(a, &o, "ok", true) catch {};
            _ = respondJson(&stream, io, a, jsonResp(a, o));
            return;
        }
        const resp = handlePost(hub, a, &req, parts, data);
        _ = respondJson(&stream, io, a, resp);
        return;
    }
    _ = writeResp(&stream, io, a, .{ .status = 501, .body = "Unsupported method\n", .content_type = "text/plain; charset=utf-8" });
}

fn splitPath(a: Allocator, path: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |p| if (p.len != 0) try out.append(a, p);
    return out.toOwnedSlice(a);
}

fn streamEvents(hub: *Hub, stream: *Io.net.Stream, a: Allocator, sid: []const u8, dir: []const u8, after: u64) void {
    const io = hub.io;
    var wbuf: [8192]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.writeAll("HTTP/1.1 200 OK\r\nServer: freehand\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n") catch return;
    var hello = JS.obj();
    JS.putStr(a, &hello, "type", "hello") catch {};
    JS.put(a, &hello, "state", stateFor(hub, a, dir)) catch {};
    JS.put(a, &hello, "history", historyFor(io, a, dir)) catch {};
    JS.putBool(a, &hello, "resumed", false) catch {};
    w.interface.print("data: {s}\n\n", .{JS.default(a, hello) catch "{}"}) catch return;
    w.interface.flush() catch return;
    var last_seq = after;
    var ticks: usize = 0;
    while (!core.requested() and ticks < 1200) : (ticks += 1) {
        var batch: std.ArrayList(Event) = .empty;
        defer batch.deinit(a);
        hub.mutex.lock(io) catch return;
        for (hub.journal.events.items) |ev| {
            if (ev.seq <= last_seq) continue;
            if (ev.session != null and !std.mem.eql(u8, ev.session.?, sid)) continue;
            const lc = a.dupe(u8, ev.line) catch continue;
            batch.append(a, .{ .seq = ev.seq, .session = null, .line = lc }) catch {};
        }
        hub.mutex.unlock(io);
        for (batch.items) |ev| {
            w.interface.print("id: {d}\ndata: {s}\n\n", .{ ev.seq, ev.line }) catch return;
            w.interface.flush() catch return;
            last_seq = ev.seq;
        }
        if (ticks % 100 == 99) {
            w.interface.writeAll(": ping\n\n") catch return;
            w.interface.flush() catch return;
        }
        io.sleep(.fromMilliseconds(50), .awake) catch return;
    }
}

fn sendSseHead(stream: *Io.net.Stream, io: Io, a: Allocator) bool {
    _ = a;
    return writeAll(stream, io, "HTTP/1.1 200 OK\r\nServer: freehand\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-store\r\nX-Accel-Buffering: no\r\nConnection: close\r\n\r\n");
}

fn sendResync(hub: *Hub, stream: *Io.net.Stream, a: Allocator, sid: []const u8, dir: []const u8, reason: []const u8, last_sid: u64) bool {
    var payload = JS.obj();
    JS.putStr(a, &payload, "type", "resync") catch {};
    JS.putStr(a, &payload, "reason", reason) catch {};
    JS.putInt(a, &payload, "seq", @intCast(last_sid)) catch {};
    JS.putStr(a, &payload, "session", sid) catch {};
    JS.put(a, &payload, "state", stateFor(hub, a, dir)) catch {};
    JS.put(a, &payload, "history", historyFor(hub.io, a, dir)) catch {};
    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(a);
    head.appendSlice(a, "event: resync\ndata: ") catch return false;
    head.appendSlice(a, JS.compact(a, payload) catch "{}") catch return false;
    head.appendSlice(a, "\n\n") catch return false;
    return writeAll(stream, hub.io, head.items);
}

fn streamEventsV1(hub: *Hub, stream: *Io.net.Stream, a: Allocator, sid: []const u8, dir: []const u8, after_in: u64, wait_ms: u64) void {
    const io = hub.io;
    var last_sid: u64 = 0;
    var oldest_sid: u64 = 0;
    var has_oldest = false;
    hub.mutex.lock(io) catch return;
    last_sid = hub.journal.lastSeqFor(sid);
    if (hub.journal.oldestFor(sid)) |oldest| {
        oldest_sid = oldest;
        has_oldest = true;
    }
    hub.mutex.unlock(io);
    if (!sendSseHead(stream, io, a)) return;
    var last = after_in;
    var resync_reason: ?[]const u8 = null;
    if (after_in > last_sid) {
        resync_reason = "cursor_ahead";
        last = last_sid;
    } else if (after_in < last_sid and (!has_oldest or after_in + 1 < oldest_sid)) {
        resync_reason = "retention_gap";
        last = if (has_oldest) oldest_sid - 1 else last_sid;
    }
    if (resync_reason) |r| {
        if (!sendResync(hub, stream, a, sid, dir, r, last_sid)) return;
    }
    var ready: std.ArrayList(u8) = .empty;
    defer ready.deinit(a);
    ready.appendSlice(a, std.fmt.allocPrint(a, "event: ready\ndata: {{\"type\":\"ready\",\"seq\":{d}}}\n\n", .{last_sid}) catch "") catch {};
    if (!writeAll(stream, io, ready.items)) return;
    const max_ticks: usize = @intCast(@max(@as(u64, 20), wait_ms / 50));
    var ticks: usize = 0;
    while (!core.requested() and ticks < max_ticks) : (ticks += 1) {
        var batch: std.ArrayList(Event) = .empty;
        defer batch.deinit(a);
        var sid_last: u64 = last_sid;
        hub.mutex.lock(io) catch return;
        sid_last = hub.journal.lastSeqFor(sid);
        if (sid_last < last_sid) sid_last = last_sid;
        for (hub.journal.events.items) |ev| {
            if (ev.seq <= last) continue;
            if (ev.session) |es| {
                if (!std.mem.eql(u8, es, sid)) continue;
            } else continue;
            const lc = a.dupe(u8, ev.line) catch continue;
            batch.append(a, .{ .seq = ev.seq, .session = null, .line = lc }) catch {};
        }
        hub.mutex.unlock(io);
        if (batch.items.len > 0 and batch.items[0].seq > last + 1 and last < sid_last) {
            if (!sendResync(hub, stream, a, sid, dir, "retention_gap", sid_last)) return;
            last = batch.items[0].seq - 1;
        }
        for (batch.items) |ev| {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a);
            out.appendSlice(a, std.fmt.allocPrint(a, "id: {d}\ndata: {s}\n\n", .{ ev.seq, ev.line }) catch "") catch {};
            if (!writeAll(stream, io, out.items)) return;
            last = ev.seq;
        }
        if (ticks % 100 == 99) {
            if (!writeAll(stream, io, ": ping\n\n")) return;
        }
        io.sleep(.fromMilliseconds(50), .awake) catch return;
    }
}

fn v1WrapResult(a: Allocator, result: J) Resp {
    var o = JS.obj();
    JS.putBool(a, &o, "ok", true) catch {};
    JS.put(a, &o, "result", result) catch {};
    return .{ .status = 200, .body = JS.unicode(a, o) catch "{}", .content_type = "application/json; charset=utf-8", .cache_control = "no-store" };
}

fn v1WrapError(a: Allocator, status: u16, code: i64, message: []const u8) Resp {
    var o = JS.obj();
    JS.putBool(a, &o, "ok", false) catch {};
    var er = JS.obj();
    JS.putInt(a, &er, "code", code) catch {};
    JS.putStr(a, &er, "message", message) catch {};
    JS.put(a, &o, "error", er) catch {};
    return .{ .status = status, .body = JS.unicode(a, o) catch "{}", .content_type = "application/json; charset=utf-8", .cache_control = "no-store" };
}

fn v1Call(hub: *Hub, a: Allocator, method: []const u8, params: J) Resp {
    switch (sdk.dispatch(hub.io, a, method, params)) {
        .ok => |v| return v1WrapResult(a, v),
        .err => |e| {
            const status: u16 = switch (e.code) {
                -32004 => 404,
                -32001 => 403,
                -32009 => 409,
                -32601 => 404,
                -32602, -32600 => 400,
                else => 400,
            };
            return v1WrapError(a, status, e.code, e.message);
        },
    }
}

fn cloneParamsWithId(a: Allocator, data: J, id: []const u8) J {
    var o = if (data == .object) JS.clone(a, data) catch JS.obj() else JS.obj();
    JS.putStr(a, &o, "id", id) catch {};
    return o;
}

fn putQueryParam(a: Allocator, target: *J, query: []const u8, key: []const u8) void {
    if (queryDecoded(a, query, key)) |v| JS.putStr(a, target, key, v) catch {};
}

fn apiV1Get(hub: *Hub, a: Allocator, req: *const Request, parts: []const []const u8) Resp {
    const io = hub.io;
    const query = queryToObj(a, req.query);
    if (parts.len == 3 and std.mem.eql(u8, parts[2], "health")) return v1WrapResult(a, healthJ(hub, a));
    if (parts.len == 3 and std.mem.eql(u8, parts[2], "audit")) {
        var after: u64 = 0;
        if (queryDecoded(a, req.query, "after")) |v| {
            if (std.fmt.parseInt(u64, v, 10)) |n| after = n else |_| {}
        }
        const limit_i = if (queryDecoded(a, req.query, "limit")) |v| (std.fmt.parseInt(usize, v, 10) catch 100) else 100;
        const page = hub.audit.page(a, after, limit_i);
        var entries = JS.arr(a);
        for (page.entries) |e| {
            if (JS.parseMaybe(a, e.line)) |ev| entries.array.append(ev) catch {};
        }
        var o = JS.obj();
        JS.put(a, &o, "events", entries) catch {};
        if (page.next_after) |n| JS.putStr(a, &o, "next_cursor", std.fmt.allocPrint(a, "{d}", .{n}) catch "") catch {} else JS.putNull(a, &o, "next_cursor") catch {};
        return v1WrapResult(a, o);
    }
    if (parts.len == 3 and std.mem.eql(u8, parts[2], "permissions")) return v1WrapResult(a, permissions.diagnosticsJ(io, a, permissions.globalConfigView(a, settings.loadSettings(io, a)), "default", .{}));
    if (parts.len == 4 and std.mem.eql(u8, parts[2], "approvals")) {
        var p = JS.obj();
        JS.putStr(a, &p, "id", parts[3]) catch {};
        return v1Call(hub, a, "approval.get", p);
    }
    if (parts.len == 3 and (std.mem.eql(u8, parts[2], "search"))) {
        const q = queryDecoded(a, req.query, "q") orelse queryDecoded(a, req.query, "search") orelse "";
        if (std.mem.trim(u8, q, " \t\r\n").len == 0) return v1WrapError(a, 400, -32602, "session search needs q");
        var p = JS.obj();
        JS.putStr(a, &p, "q", q) catch {};
        putQueryParam(a, &p, req.query, "limit");
        putQueryParam(a, &p, req.query, "cursor");
        return v1Call(hub, a, "session.search", p);
    }
    if (parts.len == 3 and std.mem.eql(u8, parts[2], "approvals")) {
        var p = JS.obj();
        putQueryParam(a, &p, req.query, "session");
        putQueryParam(a, &p, req.query, "status");
        putQueryParam(a, &p, req.query, "limit");
        putQueryParam(a, &p, req.query, "cursor");
        if (JS.get(p, "cursor") == null) putQueryParam(a, &p, req.query, "offset");
        return v1Call(hub, a, "approval.list", p);
    }
    if (parts.len == 3 and std.mem.eql(u8, parts[2], "capabilities")) return v1Call(hub, a, "capabilities", JS.obj());
    if (parts.len == 3 and std.mem.eql(u8, parts[2], "sessions")) {
        var p = JS.obj();
        putQueryParam(a, &p, req.query, "limit");
        putQueryParam(a, &p, req.query, "cursor");
        putQueryParam(a, &p, req.query, "q");
        putQueryParam(a, &p, req.query, "search");
        putQueryParam(a, &p, req.query, "cwd");
        putQueryParam(a, &p, req.query, "status");
        const raw_pin = queryDecoded(a, req.query, "pinned");
        if (raw_pin) |v| JS.putBool(a, &p, "pinned", std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "1")) catch {};
        const raw_arch = queryDecoded(a, req.query, "archived");
        if (raw_arch) |v| JS.putBool(a, &p, "archived", std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "1")) catch {};
        return v1Call(hub, a, "session.list", p);
    }
    if (parts.len == 4 and std.mem.eql(u8, parts[2], "sessions") and std.mem.eql(u8, parts[3], "search")) {
        const q = queryDecoded(a, req.query, "q") orelse queryDecoded(a, req.query, "search") orelse "";
        if (std.mem.trim(u8, q, " \t\r\n").len == 0) return v1WrapError(a, 400, -32602, "session search needs q");
        var p = JS.obj();
        JS.putStr(a, &p, "q", q) catch {};
        putQueryParam(a, &p, req.query, "limit");
        putQueryParam(a, &p, req.query, "cursor");
        return v1Call(hub, a, "session.search", p);
    }
    if (parts.len == 4 and std.mem.eql(u8, parts[2], "sessions")) {
        const dir = sessionDir(hub, a, parts[3]) orelse return v1WrapError(a, 404, -32004, "session not found");
        const cfg = sessionConfig(io, a, dir) catch config.Config{ .v = JS.obj(), .a = a };
        const info = session.info(io, a, dir) catch null;
        const cwd = if (info) |s| (s.cwd() orelse hub.cwd) else hub.cwd;
        const trusted = (settings.trust(io, a, cwd) orelse false) == true;
        var o = JS.obj();
        JS.put(a, &o, "state", stateFor(hub, a, dir)) catch {};
        JS.put(a, &o, "history", historyFor(io, a, dir)) catch {};
        JS.putStr(a, &o, "context", session.contextBlock(io, a, cwd, trusted) catch "") catch {};
        JS.put(a, &o, "config", cfg.v) catch {};
        var gp = JS.obj();
        JS.putStr(a, &gp, "id", parts[3]) catch {};
        switch (sdk.dispatch(io, a, "session.get", gp)) {
            .ok => |v| JS.put(a, &o, "session", v) catch {},
            .err => {},
        }
        return v1WrapResult(a, o);
    }
    if (parts.len == 5 and std.mem.eql(u8, parts[2], "sessions")) {
        const sid = parts[3];
        const dir = sessionDir(hub, a, sid) orelse return v1WrapError(a, 404, -32004, "session not found");
        if (std.mem.eql(u8, parts[4], "export")) {
            var p = JS.obj();
            JS.putStr(a, &p, "id", sid) catch {};
            JS.putStr(a, &p, "format", JS.string(query, "format") orelse "md") catch {};
            return v1Call(hub, a, "session.export", p);
        }
        if (std.mem.eql(u8, parts[4], "events")) return v1WrapError(a, 400, -32602, "use the SSE events stream endpoint");
        if (std.mem.eql(u8, parts[4], "context")) {
            const info = session.info(io, a, dir) catch null;
            const cwd = if (info) |s| (s.cwd() orelse hub.cwd) else hub.cwd;
            const trusted = (settings.trust(io, a, cwd) orelse false) == true;
            var o = JS.obj();
            JS.putStr(a, &o, "context", session.contextBlock(io, a, cwd, trusted) catch "") catch {};
            JS.put(a, &o, "config", (sessionConfig(io, a, dir) catch config.Config{ .v = JS.obj(), .a = a }).v) catch {};
            return v1WrapResult(a, o);
        }
        return v1WrapError(a, 404, -32601, "route not found");
    }
    if (parts.len == 3 and std.mem.eql(u8, parts[2], "race")) return v1Call(hub, a, "race.list", JS.obj());
    if (parts.len == 4 and std.mem.eql(u8, parts[2], "race")) {
        var p = JS.obj();
        JS.putStr(a, &p, "id", parts[3]) catch {};
        return v1Call(hub, a, "race.status", p);
    }
    if (parts.len == 3 and std.mem.eql(u8, parts[2], "agents")) {
        var p = JS.obj();
        JS.putStr(a, &p, "cwd", JS.string(query, "cwd") orelse hub.cwd) catch {};
        return v1Call(hub, a, "agent.list", p);
    }
    if (parts.len == 4 and std.mem.eql(u8, parts[2], "agents")) {
        var p = JS.obj();
        JS.putStr(a, &p, "id", parts[3]) catch {};
        JS.putStr(a, &p, "cwd", JS.string(query, "cwd") orelse hub.cwd) catch {};
        return v1Call(hub, a, "agent.status", p);
    }
    if (parts.len == 3 and std.mem.eql(u8, parts[2], "workflows")) return v1Call(hub, a, "workflow.list", JS.obj());
    if (parts.len == 5 and std.mem.eql(u8, parts[2], "workflows") and std.mem.eql(u8, parts[3], "runs")) {
        var p = JS.obj();
        JS.putStr(a, &p, "id", parts[4]) catch {};
        return v1Call(hub, a, "workflow.status", p);
    }
    return v1WrapError(a, 404, -32601, "route not found");
}

fn apiV1Post(hub: *Hub, a: Allocator, req: *const Request, parts: []const []const u8, data: J) Resp {
    _ = req;
    const io = hub.io;
    if (parts.len == 3 and std.mem.eql(u8, parts[2], "sessions")) return v1Call(hub, a, "session.create", data);
    if (parts.len >= 4 and std.mem.eql(u8, parts[2], "approvals")) {
        const id = parts[3];
        if (parts.len == 5 and (std.mem.eql(u8, parts[4], "decision") or std.mem.eql(u8, parts[4], "resolve"))) {
            var p = JS.obj();
            JS.putStr(a, &p, "id", id) catch {};
            if (JS.string(data, "decision")) |d| JS.putStr(a, &p, "decision", d) catch {};
            if (JS.string(data, "reason")) |r| JS.putStr(a, &p, "reason", r) catch {};
            if (JS.string(data, "actor")) |r| JS.putStr(a, &p, "actor", r) catch {};
            return v1Call(hub, a, "approval.decide", p);
        }
        if (parts.len == 5 and std.mem.eql(u8, parts[4], "cancel")) {
            var p = JS.obj();
            JS.putStr(a, &p, "id", id) catch {};
            if (JS.string(data, "reason")) |r| JS.putStr(a, &p, "reason", r) catch {};
            if (JS.string(data, "actor")) |r| JS.putStr(a, &p, "actor", r) catch {};
            return v1Call(hub, a, "approval.cancel", p);
        }
        if (parts.len == 4 or (parts.len == 5 and std.mem.eql(u8, parts[4], "decision"))) {
            var p = JS.obj();
            JS.putStr(a, &p, "id", id) catch {};
            if (JS.string(data, "decision")) |d| JS.putStr(a, &p, "decision", d) catch {};
            if (JS.string(data, "reason")) |r| JS.putStr(a, &p, "reason", r) catch {};
            if (JS.string(data, "actor")) |r| JS.putStr(a, &p, "actor", r) catch {};
            return v1Call(hub, a, "approval.decide", p);
        }
        return v1WrapError(a, 404, -32601, "route not found");
    }
    if (parts.len == 5 and std.mem.eql(u8, parts[2], "sessions")) {
        const sid = parts[3];
        const dir = sessionDir(hub, a, sid) orelse return v1WrapError(a, 404, -32004, "session not found");
        if (std.mem.eql(u8, parts[4], "delete")) {
            var p = JS.obj();
            JS.putStr(a, &p, "id", sid) catch {};
            return v1Call(hub, a, "session.delete", p);
        }
        if (std.mem.eql(u8, parts[4], "interrupt")) {
            const ok_int = hub.interrupt(sid);
            var o = JS.obj();
            JS.putBool(a, &o, "interrupted", ok_int) catch {};
            return v1WrapResult(a, o);
        }
        if (std.mem.eql(u8, parts[4], "title")) {
            var p = JS.obj();
            JS.putStr(a, &p, "id", sid) catch {};
            JS.putStr(a, &p, "title", JS.string(data, "title") orelse "") catch {};
            return v1Call(hub, a, "session.title", p);
        }
        if (std.mem.eql(u8, parts[4], "fork")) {
            var p = JS.obj();
            JS.putStr(a, &p, "id", sid) catch {};
            return v1Call(hub, a, "session.fork", p);
        }
        if (std.mem.eql(u8, parts[4], "config")) {
            const key = JS.string(data, "key") orelse return v1WrapError(a, 400, -32602, "config needs key");
            const allowed_keys = [_][]const u8{ "model", "reasoning_effort", "max_turns", "compaction", "progress_updates", "extended_tools", "mcp_tools", "sandbox_profile", "workspace_read_only", "context_window", "max_output_tokens", "request_extra" };
            var ok_key = false;
            for (allowed_keys) |k| if (std.mem.eql(u8, k, key)) {
                ok_key = true;
            };
            if (!ok_key) return v1WrapError(a, 400, -32602, "that config key cannot be changed through API v1");
            const cfg_path = std.fs.path.join(a, &.{ dir, "config.json" }) catch return v1WrapError(a, 500, -32603, "out of memory");
            var cfg_j = fsutil.readJson(io, a, cfg_path) orelse JS.obj();
            if (JS.get(data, "value")) |v| {
                if (v == .null) _ = cfg_j.object.orderedRemove(key) else JS.put(a, &cfg_j, key, v) catch {};
            } else return v1WrapError(a, 400, -32602, "config needs value");
            fsutil.atomicWriteJson(io, a, cfg_path, cfg_j, null) catch return v1WrapError(a, 500, -32603, "could not save config");
            var o = JS.obj();
            JS.put(a, &o, "config", cfg_j) catch {};
            return v1WrapResult(a, o);
        }
        return v1WrapError(a, 404, -32601, "route not found");
    }
    if (parts.len == 4 and std.mem.eql(u8, parts[2], "rpc")) {
        // JSON-RPC facade over API v1; same contract as stdio SDK.
        var state = sdk.StdioState{};
        const line = JS.unicode(a, data) catch return v1WrapError(a, 400, -32700, "parse error");
        if (sdk.handleLine(io, a, line, &state)) |resp| {
            return .{ .status = 200, .body = JS.unicode(a, resp) catch "{}", .content_type = "application/json; charset=utf-8", .cache_control = "no-store" };
        }
        return v1WrapError(a, 400, -32600, "invalid request");
    }
    if (parts.len == 4 and std.mem.eql(u8, parts[2], "agents") and std.mem.eql(u8, parts[3], "spawn")) return v1Call(hub, a, "agent.spawn", data);
    if (parts.len == 5 and std.mem.eql(u8, parts[2], "agents")) {
        const id = parts[3];
        if (std.mem.eql(u8, parts[4], "run") or std.mem.eql(u8, parts[4], "cancel") or std.mem.eql(u8, parts[4], "status")) {
            const p = cloneParamsWithId(a, data, id);
            return v1Call(hub, a, if (std.mem.eql(u8, parts[4], "run")) "agent.run" else if (std.mem.eql(u8, parts[4], "cancel")) "agent.cancel" else "agent.status", p);
        }
        return v1WrapError(a, 404, -32601, "route not found");
    }
    if (parts.len == 4 and std.mem.eql(u8, parts[2], "race")) {
        if (std.mem.eql(u8, parts[3], "start")) return v1Call(hub, a, "race.start", data);
        if (std.mem.eql(u8, parts[3], "recover")) return v1Call(hub, a, "race.recover", data);
        return v1WrapError(a, 404, -32601, "route not found");
    }
    if (parts.len == 5 and std.mem.eql(u8, parts[2], "race")) {
        const p = cloneParamsWithId(a, data, parts[3]);
        if (std.mem.eql(u8, parts[4], "apply")) return v1Call(hub, a, "race.apply", p);
        if (std.mem.eql(u8, parts[4], "cancel")) return v1Call(hub, a, "race.cancel", p);
        if (std.mem.eql(u8, parts[4], "cleanup")) return v1Call(hub, a, "race.cleanup", p);
        if (std.mem.eql(u8, parts[4], "status")) return v1Call(hub, a, "race.status", p);
        return v1WrapError(a, 404, -32601, "route not found");
    }
    if (parts.len == 4 and std.mem.eql(u8, parts[2], "workflows")) {
        if (std.mem.eql(u8, parts[3], "validate")) {
            var p = JS.obj();
            JS.put(a, &p, "definition", JS.get(data, "definition") orelse data) catch {};
            return v1Call(hub, a, "workflow.validate", p);
        }
        if (std.mem.eql(u8, parts[3], "run")) {
            var p = JS.obj();
            JS.put(a, &p, "definition", JS.get(data, "definition") orelse data) catch {};
            return v1Call(hub, a, "workflow.run", p);
        }
        if (std.mem.eql(u8, parts[3], "recover")) return v1Call(hub, a, "workflow.recover", data);
        return v1WrapError(a, 404, -32601, "route not found");
    }
    if (parts.len >= 5 and std.mem.eql(u8, parts[2], "workflows") and std.mem.eql(u8, parts[3], "runs")) {
        const id = parts[4];
        const p = cloneParamsWithId(a, data, id);
        if (parts.len == 6 and std.mem.eql(u8, parts[5], "cancel")) return v1Call(hub, a, "workflow.cancel", p);
        if (parts.len == 6 and std.mem.eql(u8, parts[5], "resume")) return v1Call(hub, a, "workflow.resume", p);
        return v1WrapError(a, 404, -32601, "route not found");
    }
    return v1WrapError(a, 404, -32601, "route not found");
}

fn handleWebhook(hub: *Hub, a: Allocator, req: *const Request, data: J) Resp {
    const io = hub.io;
    const now = core.now();
    if (!hub.allowHook(now)) return v1WrapError(a, 429, -32029, "webhook rate limit exceeded");
    const st = settings.loadSettings(io, a);
    const secret = JS.string(st, "webhook_secret") orelse env.get("TOKENCODE_WEBHOOK_SECRET") orelse "";
    if (secret.len == 0) return v1WrapError(a, 503, -32000, "webhook secret is not configured");
    const ts = headerOf(req, "x-tokencode-timestamp") orelse return v1WrapError(a, 401, -32001, "missing webhook timestamp");
    const sig = headerOf(req, "x-tokencode-signature") orelse return v1WrapError(a, 401, -32001, "missing webhook signature");
    const eid = headerOf(req, "x-tokencode-event-id") orelse return v1WrapError(a, 400, -32602, "missing webhook event id");
    switch (hub.webhooks.verifyAndAccept(secret, ts, sig, eid, req.body, now)) {
        .ok => {},
        .err => |m| {
            const status: u16 = if (std.mem.indexOf(u8, m, "duplicate") != null or std.mem.indexOf(u8, m, "replayed") != null) 409 else if (std.mem.indexOf(u8, m, "secret") != null) 503 else 401;
            return v1WrapError(a, status, -32001, m);
        },
    }
    const event = JS.string(data, "event") orelse return v1WrapError(a, 400, -32602, "webhook payload needs event");
    if (std.mem.eql(u8, event, "ping")) {
        var o = JS.obj();
        JS.putBool(a, &o, "pong", true) catch {};
        return v1WrapResult(a, o);
    }
    if (std.mem.eql(u8, event, "message")) {
        const text = std.mem.trim(u8, JS.string(data, "text") orelse "", " \t\r\n");
        if (text.len == 0) return v1WrapError(a, 400, -32602, "message event needs text");
        const cwd = if (JS.string(st, "webhook_workspace")) |w| (if (std.fs.path.isAbsolute(w) and fsutil.isDir(io, w)) w else hub.cwd) else hub.cwd;
        const created = session.create(io, a, cwd, false, JS.obj(), false) catch |e| return v1WrapError(a, 500, -32603, @errorName(e));
        const dir = switch (created) {
            .ok => |d| d,
            .err => |m| return v1WrapError(a, 500, -32000, m),
        };
        runTurnProcess(hub, std.fs.path.basename(dir), dir, text, true, null, null, null);
        const meta = sessionMeta(io, a, dir);
        var o = JS.obj();
        JS.putStr(a, &o, "session", std.fs.path.basename(dir)) catch {};
        JS.putStr(a, &o, "status", JS.string(meta, "status") orelse "unknown") catch {};
        JS.putStr(a, &o, "summary", JS.string(meta, "finish_summary") orelse "") catch {};
        return v1WrapResult(a, o);
    }
    return v1WrapError(a, 400, -32602, "unsupported webhook event");
}

fn a2aErrorJ(a: Allocator, id: J, code: i64, message: []const u8) J {
    var o = JS.obj();
    JS.putStr(a, &o, "jsonrpc", "2.0") catch {};
    JS.put(a, &o, "id", id) catch {};
    var e = JS.obj();
    JS.putInt(a, &e, "code", code) catch {};
    JS.putStr(a, &e, "message", message) catch {};
    JS.put(a, &o, "error", e) catch {};
    return o;
}

fn a2aResultJ(a: Allocator, id: J, result: J) J {
    var o = JS.obj();
    JS.putStr(a, &o, "jsonrpc", "2.0") catch {};
    JS.put(a, &o, "id", id) catch {};
    JS.put(a, &o, "result", result) catch {};
    return o;
}

fn writeJsonResp(stream: *Io.net.Stream, hub: *Hub, a: Allocator, body: J) void {
    writeJsonStatus(stream, hub.io, a, 200, body);
}

fn writeA2aSseEventId(stream: *Io.net.Stream, io: Io, a: Allocator, seq: ?u32, payload: J) bool {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    if (seq) |s| out.appendSlice(a, std.fmt.allocPrint(a, "id: {d}\n", .{s}) catch "") catch return false;
    out.appendSlice(a, "data: ") catch return false;
    out.appendSlice(a, JS.compact(a, payload) catch "{}") catch return false;
    out.appendSlice(a, "\n\n") catch return false;
    return writeAll(stream, io, out.items);
}

fn writeA2aSseEvent(stream: *Io.net.Stream, io: Io, a: Allocator, payload: J) bool {
    return writeA2aSseEventId(stream, io, a, null, payload);
}

const A2AResult = struct {
    status: u16 = 200,
    outcome: []const u8 = "ok",
};

fn a2aReplyError(stream: *Io.net.Stream, hub: *Hub, a: Allocator, id_j: J, code: i64, message: []const u8, outcome: []const u8) A2AResult {
    writeJsonResp(stream, hub, a, a2aErrorJ(a, id_j, code, message));
    return .{ .status = 200, .outcome = outcome };
}

fn a2aStatusEventJ(a: Allocator, task_id: []const u8, context_id: []const u8, state: a2a_mod.State, message: []const u8, final: bool) J {
    var o = JS.obj();
    JS.putStr(a, &o, "taskId", task_id) catch {};
    JS.putStr(a, &o, "contextId", context_id) catch {};
    JS.putStr(a, &o, "kind", "status-update") catch {};
    var st = JS.obj();
    JS.putStr(a, &st, "state", state.wire()) catch {};
    JS.putStr(a, &st, "timestamp", core.isoUtc(a, core.now()) catch "") catch {};
    if (message.len != 0) {
        var m = JS.obj();
        JS.putStr(a, &m, "role", "agent") catch {};
        JS.putStr(a, &m, "messageId", std.fmt.allocPrint(a, "msg-{s}-status", .{task_id}) catch "msg-status") catch {};
        var ps = JS.arr(a);
        var part = JS.obj();
        JS.putStr(a, &part, "type", "text") catch {};
        JS.putStr(a, &part, "text", message) catch {};
        ps.array.append(part) catch {};
        JS.put(a, &m, "parts", ps) catch {};
        JS.put(a, &st, "message", m) catch {};
    }
    JS.put(a, &o, "status", st) catch {};
    JS.putBool(a, &o, "final", final) catch {};
    return o;
}

fn a2aArtifactEventJ(a: Allocator, task_id: []const u8, context_id: []const u8, artifact: J, append_flag: bool, last_chunk: bool) J {
    var o = JS.obj();
    JS.putStr(a, &o, "taskId", task_id) catch {};
    JS.putStr(a, &o, "contextId", context_id) catch {};
    JS.putStr(a, &o, "kind", "artifact-update") catch {};
    JS.put(a, &o, "artifact", artifact) catch {};
    JS.putBool(a, &o, "append", append_flag) catch {};
    JS.putBool(a, &o, "lastChunk", last_chunk) catch {};
    return o;
}

fn textArtifactJ(a: Allocator, task_id: []const u8, artifact_id: []const u8, text: []const u8) J {
    var art = JS.obj();
    JS.putStr(a, &art, "artifactId", artifact_id) catch {};
    JS.putStr(a, &art, "name", std.fmt.allocPrint(a, "result-{s}", .{task_id}) catch "result") catch {};
    var ps = JS.arr(a);
    var part = JS.obj();
    JS.putStr(a, &part, "type", "text") catch {};
    JS.putStr(a, &part, "text", text) catch {};
    ps.array.append(part) catch {};
    JS.put(a, &art, "parts", ps) catch {};
    return art;
}

fn publishTaskEvent(hub: *Hub, a: Allocator, stream_opt: ?*Io.net.Stream, id_j: J, task_id: []const u8, owner: []const u8, payload: J, write_stream: bool) ?u32 {
    const line = JS.compact(a, payload) catch return null;
    const seq = hub.a2a.publish(task_id, owner, line) orelse return null;
    if (write_stream) {
        if (stream_opt) |st| {
            const wrapped = a2aResultJ(a, id_j, payload);
            _ = writeA2aSseEventId(st, hub.io, a, seq, wrapped);
        }
    }
    return seq;
}

const A2AObserver = struct {
    hub: *Hub,
    stream: ?*Io.net.Stream,
    id_j: J,
    task_id: []const u8,
    context_id: []const u8,
    owner: []const u8,

    fn onEvent(ctx: *anyopaque, a: Allocator, ev: J) void {
        const self: *A2AObserver = @ptrCast(@alignCast(ctx));
        const typ = JS.string(ev, "type") orelse return;
        var payload: ?J = null;
        if (std.mem.eql(u8, typ, "text")) {
            const delta = JS.string(ev, "delta") orelse return;
            if (delta.len == 0) return;
            const artifact = textArtifactJ(a, self.task_id, std.fmt.allocPrint(a, "artifact-{s}-stream", .{self.task_id}) catch "artifact-stream", delta);
            payload = a2aArtifactEventJ(a, self.task_id, self.context_id, artifact, true, false);
        } else if (std.mem.eql(u8, typ, "tool_start")) {
            const name = JS.string(ev, "name") orelse "tool";
            payload = a2aStatusEventJ(a, self.task_id, self.context_id, .working, std.fmt.allocPrint(a, "tool {s} started", .{providers.utf8Take(name, 80)}) catch "tool started", false);
        } else if (std.mem.eql(u8, typ, "tool_end")) {
            const name = JS.string(ev, "name") orelse "tool";
            payload = a2aStatusEventJ(a, self.task_id, self.context_id, .working, std.fmt.allocPrint(a, "tool {s} finished", .{providers.utf8Take(name, 80)}) catch "tool finished", false);
        }
        if (payload) |p| {
            _ = publishTaskEvent(self.hub, a, self.stream, self.id_j, self.task_id, self.owner, p, self.stream != null);
        }
    }
};

fn stageAttachments(io: Io, a: Allocator, dir: []const u8, text: []const u8, attachments: []const a2a_mod.Attachment) []const u8 {
    if (attachments.len == 0) return text;
    const att_dir = std.fs.path.join(a, &.{ dir, "attachments" }) catch return text;
    fsutil.makePath(io, att_dir);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    out.appendSlice(a, text) catch return text;
    for (attachments) |att| {
        const path = std.fs.path.join(a, &.{ att_dir, att.name }) catch continue;
        fsutil.writeFile(io, a, path, att.bytes, 0o600) catch continue;
        const header = std.fmt.allocPrint(a, "\n\n[attachment name={s} mimeType={s} bytes={d} path={s}]\n", .{ att.name, att.mime_type, att.bytes.len, path }) catch continue;
        if (out.items.len + header.len > a2a_mod.MAX_TEXT) continue;
        out.appendSlice(a, header) catch return text;
        const textual = std.mem.startsWith(u8, att.mime_type, "text/") or std.mem.eql(u8, att.mime_type, "application/json");
        if (textual and att.bytes.len <= 32 * 1024 and out.items.len + att.bytes.len <= a2a_mod.MAX_TEXT and std.unicode.utf8ValidateSlice(att.bytes)) {
            out.appendSlice(a, att.bytes) catch return text;
        }
    }
    return out.toOwnedSlice(a) catch text;
}

fn pathInsideRoot(root: []const u8, target: []const u8) bool {
    if (std.mem.eql(u8, root, "/")) return target.len > 0 and target[0] == '/';
    return target.len > root.len and std.mem.startsWith(u8, target, root) and target[root.len] == '/';
}

fn collectA2AFileArtifacts(hub: *Hub, a: Allocator, stream_opt: ?*Io.net.Stream, id_j: J, task_id: []const u8, context_id: []const u8, owner: []const u8, cwd: []const u8, tenant: *const a2a_mod.TenantPolicy, snaps: *snapshots_mod.Snapshots, write_stream: bool) void {
    const io = hub.io;
    const entries = snaps.readEntries();
    if (entries != .array or entries.array.items.len == 0) return;
    const last = entries.array.items[entries.array.items.len - 1];
    const commit_id = JS.string(last, "commit") orelse return;
    switch (snaps.diff(commit_id, null, 400_000, "")) {
        .ok => |d| {
            const root = fsutil.canonicalize(io, a, cwd);
            var count: usize = 0;
            for (d.files.array.items) |f| {
                if (count >= 8) break;
                const raw_path = JS.string(f, "path") orelse continue;
                const status = JS.string(f, "status") orelse "";
                if (std.mem.indexOf(u8, status, "delet") != null or std.mem.indexOf(u8, status, "remov") != null) continue;
                const joined = if (std.fs.path.isAbsolute(raw_path)) raw_path else (std.fs.path.join(a, &.{ cwd, raw_path }) catch continue);
                const target = fsutil.canonicalize(io, a, joined);
                if (!pathInsideRoot(root, target)) continue;
                const st = Io.Dir.cwd().statFile(io, target, .{}) catch continue;
                if (st.kind != .file or st.size <= 0 or st.size > tenant.max_file_bytes) continue;
                const name = std.fs.path.basename(target);
                const mime = a2a_mod.mimeForName(name) orelse continue;
                if (!a2a_mod.mimeAllowed(mime, tenant.allowed_mime_types)) continue;
                const bytes = fsutil.readFile(io, a, target, tenant.max_file_bytes + 1) orelse continue;
                if (bytes.len > tenant.max_file_bytes) continue;
                const artifact = a2a_mod.fileArtifactJ(a, std.fmt.allocPrint(a, "artifact-{s}-file-{d}", .{ task_id, count }) catch "artifact-file", name, mime, bytes) catch continue;
                const art_line = JS.compact(a, artifact) catch continue;
                if (!hub.a2a.addArtifact(task_id, owner, art_line)) break;
                const payload = a2aArtifactEventJ(a, task_id, context_id, artifact, false, true);
                _ = publishTaskEvent(hub, a, stream_opt, id_j, task_id, owner, payload, write_stream);
                count += 1;
            }
        },
        .err => {},
    }
}

fn handleA2A(hub: *Hub, stream: *Io.net.Stream, a: Allocator, req: *const Request, data: J, tenant: *const a2a_mod.TenantPolicy) A2AResult {
    const io = hub.io;
    const id_j: J = JS.get(data, "id") orelse .null;
    if (!std.mem.eql(u8, JS.string(data, "jsonrpc") orelse "", "2.0")) {
        return a2aReplyError(stream, hub, a, id_j, -32600, "jsonrpc must be \"2.0\"", "rejected");
    }
    const method = JS.string(data, "method") orelse {
        return a2aReplyError(stream, hub, a, id_j, -32600, "missing method", "rejected");
    };
    const params = JS.get(data, "params") orelse JS.obj();
    const owner = tenant.owner;
    if (std.mem.eql(u8, method, "message/send") or std.mem.eql(u8, method, "message/stream")) {
        const st = settings.loadSettings(io, a);
        const cwd = if (JS.string(st, "a2a_workspace")) |w| (if (std.fs.path.isAbsolute(w) and fsutil.isDir(io, w)) w else hub.cwd) else hub.cwd;
        const ex = switch (a2a_mod.extractMessageForWorkspace(a, io, params, cwd, tenant.filePolicy())) {
            .ok => |v| v,
            .err => |m| return a2aReplyError(stream, hub, a, id_j, -32602, m, "rejected"),
        };
        const created = session.create(io, a, cwd, false, JS.obj(), false) catch |e| {
            return a2aReplyError(stream, hub, a, id_j, -32603, @errorName(e), "error");
        };
        const dir = switch (created) {
            .ok => |d| d,
            .err => |m| return a2aReplyError(stream, hub, a, id_j, -32000, m, "error"),
        };
        const sid = std.fs.path.basename(dir);
        const prompt_text = stageAttachments(io, a, dir, ex.text, ex.attachments);
        const task = switch (hub.a2a.createWithQuota(owner, sid, prompt_text, ex.context_id, tenant.max_tasks, tenant.max_active)) {
            .ok => |t| t,
            .err => |m| return a2aReplyError(stream, hub, a, id_j, -32000, m, "quota_rejected"),
        };
        _ = hub.a2a.update(task.id, .working, "", null);
        const is_stream = std.mem.eql(u8, method, "message/stream");
        var stream_opt: ?*Io.net.Stream = null;
        if (is_stream) {
            if (!sendSseHead(stream, io, a)) {
                _ = hub.a2a.update(task.id, .failed, "", "stream disconnected");
                return .{ .outcome = "stream_error" };
            }
            stream_opt = stream;
        }
        var observer_ctx = A2AObserver{
            .hub = hub,
            .stream = stream_opt,
            .id_j = id_j,
            .task_id = task.id,
            .context_id = task.context_id,
            .owner = owner,
        };
        const observer = RunObserver{ .ctx = @ptrCast(&observer_ctx), .onEvent = A2AObserver.onEvent };
        const initial_task = a2a_mod.taskJ(a, task);
        const init_seq = publishTaskEvent(hub, a, stream_opt, id_j, task.id, owner, initial_task, is_stream);
        if (is_stream and init_seq == null) {
            _ = writeA2aSseEventId(stream, io, a, null, a2aResultJ(a, id_j, initial_task));
        }
        var snaps = snapshots_mod.Snapshots.create(io, a, dir, cwd);
        const commit_id = snaps.checkpoint("a2a");
        runTurnProcess(hub, sid, dir, prompt_text, true, &snaps, commit_id, observer);
        const meta = sessionMeta(io, a, dir);
        const status_s = JS.string(meta, "status") orelse "error";
        const summary = JS.string(meta, "finish_summary") orelse "";
        if (std.mem.eql(u8, status_s, "replied") or std.mem.eql(u8, status_s, "done") or std.mem.eql(u8, status_s, "idle")) {
            _ = hub.a2a.update(task.id, .completed, summary, null);
        } else if (std.mem.eql(u8, status_s, "interrupted") or std.mem.eql(u8, status_s, "canceled")) {
            _ = hub.a2a.update(task.id, .canceled, "canceled", null);
        } else {
            _ = hub.a2a.update(task.id, .failed, "", if (summary.len != 0) summary else "turn failed");
        }
        collectA2AFileArtifacts(hub, a, stream_opt, id_j, task.id, task.context_id, owner, cwd, tenant, &snaps, is_stream);
        const final_task = if (hub.a2a.findOwned(task.id, owner)) |t| a2a_mod.taskJ(a, t) else a2a_mod.taskJ(a, task);
        const final_seq = publishTaskEvent(hub, a, stream_opt, id_j, task.id, owner, final_task, is_stream);
        if (is_stream) {
            if (final_seq == null) _ = writeA2aSseEventId(stream, io, a, null, a2aResultJ(a, id_j, final_task));
        } else {
            writeJsonResp(stream, hub, a, a2aResultJ(a, id_j, final_task));
        }
        return .{ .outcome = if (is_stream) "stream_ok" else "ok" };
    }
    if (std.mem.eql(u8, method, "tasks/get")) {
        const id = JS.string(params, "id") orelse return a2aReplyError(stream, hub, a, id_j, -32602, "tasks/get needs id", "rejected");
        const tj = hub.a2a.getJ(a, id, owner) orelse return a2aReplyError(stream, hub, a, id_j, -32001, "task not found", "not_found");
        writeJsonResp(stream, hub, a, a2aResultJ(a, id_j, tj));
        return .{};
    }
    if (std.mem.eql(u8, method, "tasks/subscribe") or std.mem.eql(u8, method, "tasks/resubscribe")) {
        const id = JS.string(params, "id") orelse return a2aReplyError(stream, hub, a, id_j, -32602, "task subscription needs id", "rejected");
        const first_task = hub.a2a.getJ(a, id, owner) orelse return a2aReplyError(stream, hub, a, id_j, -32001, "task not found", "not_found");
        const want_stream = !(JS.get(params, "stream") != null and JS.get(params, "stream").? == .bool and !JS.get(params, "stream").?.bool);
        if (!want_stream) {
            writeJsonResp(stream, hub, a, a2aResultJ(a, id_j, first_task));
            return .{};
        }
        var after: u32 = 0;
        if (JS.get(params, "after")) |v| {
            const n = JS.intOf(v);
            if (n > 0) after = @intCast(@min(n, @as(i64, std.math.maxInt(u32))));
        } else if (headerOf(req, "last-event-id")) |v| {
            if (std.fmt.parseInt(u32, v, 10)) |n| after = n else |_| {}
        } else if (queryValue(req.query, "after")) |v| {
            if (std.fmt.parseInt(u32, v, 10)) |n| after = n else |_| {}
        }
        const wait_ms: u64 = blk: {
            if (JS.get(params, "max_wait_ms")) |v| {
                const n = JS.intOf(v);
                if (n > 0) break :blk std.math.clamp(@as(u64, @intCast(n)), 1000, 600000);
            }
            break :blk 60000;
        };
        if (!sendSseHead(stream, io, a)) return .{ .outcome = "stream_error" };
        var last_seq = after;
        var last_was_task = false;
        const wait_start = core.now();
        while (!core.requested()) {
            var snap_opt: ?a2a_mod.EventSnapshot = null;
            {
                var poll_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
                defer poll_arena.deinit();
                const pa = poll_arena.allocator();
                const snap = hub.a2a.eventsSince(pa, id, owner, last_seq, 64) orelse break;
                snap_opt = snap;
                for (snap.events) |ev| {
                    const parsed = JS.parseMaybe(pa, ev.line) orelse continue;
                    const wrapped = a2aResultJ(pa, id_j, parsed);
                    if (!writeA2aSseEventId(stream, io, pa, ev.seq, wrapped)) {
                        snap_opt = null;
                        break;
                    }
                    last_seq = ev.seq;
                    last_was_task = std.mem.eql(u8, JS.string(parsed, "kind") orelse "", "task");
                }
                if (snap_opt == null) return .{ .outcome = "stream_error" };
            }
            const snap = snap_opt.?;
            if (snap.state.terminal()) {
                if (!last_was_task) {
                    if (hub.a2a.getJ(a, id, owner)) |tj| {
                        _ = writeA2aSseEventId(stream, io, a, null, a2aResultJ(a, id_j, tj));
                    }
                }
                return .{ .outcome = "stream_ok" };
            }
            if (core.now() - wait_start >= @as(f64, @floatFromInt(wait_ms)) / 1000.0) return .{ .outcome = "stream_timeout" };
            io.sleep(.fromMilliseconds(50), .awake) catch return .{ .outcome = "stream_error" };
        }
        return .{ .outcome = "stream_ok" };
    }
    if (std.mem.eql(u8, method, "tasks/cancel")) {
        const id = JS.string(params, "id") orelse return a2aReplyError(stream, hub, a, id_j, -32602, "tasks/cancel needs id", "rejected");
        const task = hub.a2a.findOwned(id, owner) orelse return a2aReplyError(stream, hub, a, id_j, -32001, "task not found", "not_found");
        if (task.state.terminal()) return a2aReplyError(stream, hub, a, id_j, -32001, "task is already terminal", "conflict");
        if (task.session_id.len != 0) _ = hub.interrupt(task.session_id);
        _ = hub.a2a.cancel(a, id, owner);
        const tj = hub.a2a.getJ(a, id, owner) orelse a2a_mod.taskJ(a, task);
        if (hub.a2a.publish(id, owner, JS.compact(a, tj) catch "{}")) |_| {}
        writeJsonResp(stream, hub, a, a2aResultJ(a, id_j, tj));
        return .{};
    }
    return a2aReplyError(stream, hub, a, id_j, -32601, "method not found", "rejected");
}

fn approvalDecisionOf(s: []const u8) ?permissions.ApprovalState {
    if (std.mem.eql(u8, s, "approve") or std.mem.eql(u8, s, "approved") or std.mem.eql(u8, s, "allow")) return .approved;
    if (std.mem.eql(u8, s, "deny") or std.mem.eql(u8, s, "denied")) return .denied;
    if (std.mem.eql(u8, s, "cancel") or std.mem.eql(u8, s, "canceled") or std.mem.eql(u8, s, "cancelled")) return .canceled;
    return null;
}

fn approvalDto(a: Allocator, ap: permissions.Approval) J {
    const one = [_]permissions.Approval{ap};
    const arr = permissions.approvalsListJ(a, &one);
    return if (arr.array.items.len > 0) arr.array.items[0] else JS.obj();
}

fn healthJ(hub: *Hub, a: Allocator) J {
    const st = settings.loadSettings(hub.io, a);
    var res = JS.obj();
    JS.putStr(a, &res, "status", "ok") catch {};
    JS.putStr(a, &res, "version", VERSION) catch {};
    JS.put(a, &res, "features", features.snapshotJ(a, st) catch JS.obj()) catch {};
    JS.put(a, &res, "sandbox", sandbox.reportJ(a, sandbox.parse(JS.get(st, "sandbox_profile") orelse .null)) catch JS.obj()) catch {};
    JS.put(a, &res, "permissions", permissions.diagnosticsJ(hub.io, a, permissions.globalConfigView(a, st), "default", .{})) catch {};
    return res;
}

// ---- links, previews, search, rewind and suggestions --------------------------------------------------------- //

fn sessionWorkdir(io: Io, a: Allocator, dir: []const u8, fallback: []const u8) []const u8 {
    if (fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, "config.json" }) catch "")) |cfg| {
        if (JS.string(cfg, "workdir")) |w| if (w.len != 0) return w;
    }
    if (session.info(io, a, dir) catch null) |si| {
        if (si.cwd()) |c| if (c.len != 0) return c;
    }
    return fallback;
}

fn expandUser(a: Allocator, raw: []const u8) []const u8 {
    if (std.mem.eql(u8, raw, "~")) return a.dupe(u8, env.getOr("HOME", "/root")) catch raw;
    if (std.mem.startsWith(u8, raw, "~/")) {
        return std.fs.path.join(a, &.{ env.getOr("HOME", "/root"), raw[2..] }) catch raw;
    }
    return raw;
}

fn hasUrlScheme(raw: []const u8) bool {
    if (raw.len == 0 or !std.ascii.isAlphabetic(raw[0])) return false;
    for (raw[1..], 1..) |c, i| {
        if (c == ':') return true;
        if (c == '/' or c == '?' or c == '#') return false;
        if (!(std.ascii.isAlphanumeric(c) or c == '+' or c == '-' or c == '.')) return false;
        _ = i;
    }
    return false;
}

fn rootsContain(io: Io, a: Allocator, workdir: []const u8, dir: []const u8, path: []const u8) bool {
    const tmp = env.getOr("TMPDIR", "/tmp");
    for ([_][]const u8{ workdir, dir, tmp, "/tmp" }) |r| {
        if (r.len == 0) continue;
        const rr = fsutil.canonicalize(io, a, r);
        if (std.mem.eql(u8, path, rr) or (path.len > rr.len and std.mem.startsWith(u8, path, rr) and path[rr.len] == '/')) return true;
    }
    return false;
}

fn linkedFile(io: Io, a: Allocator, workdir: []const u8, dir: []const u8, raw_in: []const u8) ?[]const u8 {
    var raw = std.mem.trim(u8, raw_in, " \t\r\n");
    if (raw.len == 0) return null;
    if (std.mem.startsWith(u8, raw, "file://")) {
        raw = raw["file://".len..];
        if (std.mem.startsWith(u8, raw, "localhost/")) raw = raw["localhost".len..];
        if (raw.len == 0 or raw[0] != '/') return null;
    } else if (hasUrlScheme(raw)) return null;
    if (std.mem.startsWith(u8, raw, "//") or std.mem.startsWith(u8, raw, "\\")) return null;
    for (raw) |c| if (c < 0x20) return null;
    const expanded = expandUser(a, raw);
    const joined = if (std.fs.path.isAbsolute(expanded)) expanded else (std.fs.path.join(a, &.{ workdir, expanded }) catch return null);
    if (!fsutil.exists(io, joined)) return null;
    const path = fsutil.canonicalize(io, a, joined);
    if (!rootsContain(io, a, workdir, dir, path)) return null;
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    if (st.kind != .file) return null;
    return path;
}

fn hasSuffix(list: []const []const u8, ext: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, ext)) return true;
    return false;
}

fn linkedFileInfo(io: Io, a: Allocator, path: []const u8) J {
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse 0;
    const ext = if (dot > 0) std.ascii.allocLowerString(a, base[dot..]) catch "" else "";
    const preview_files = [_][]const u8{ ".pdf", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".tif", ".tiff", ".bmp", ".heic" };
    const open_files = [_][]const u8{ ".txt", ".md", ".csv", ".tsv", ".json", ".log", ".rtf", ".docx", ".xlsx", ".pptx", ".odt", ".ods", ".odp", ".svg" };
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch null;
    const executable = if (st) |s| (s.permissions.toMode() & 0o111) != 0 else false;
    const can_open = !executable and (hasSuffix(&preview_files, ext) or hasSuffix(&open_files, ext));
    const can_preview = can_open and builtin.os.tag == .macos and hasSuffix(&preview_files, ext);
    var o = JS.obj();
    JS.putStr(a, &o, "path", path) catch {};
    JS.putStr(a, &o, "name", base) catch {};
    JS.putBool(a, &o, "can_open", can_open) catch {};
    JS.putBool(a, &o, "can_preview", can_preview) catch {};
    JS.putStr(a, &o, "reveal_label", if (builtin.os.tag == .macos) "Show in Finder" else "Show in folder") catch {};
    return o;
}

fn previewWithInfo(io: Io, a: Allocator, path: []const u8) Resp {
    const info = linkedFileInfo(io, a, path);
    const res = workbench.previewFilePath(io, a, path);
    switch (res) {
        .ok => |v| {
            var merged = v;
            if (merged == .object) {
                var it = info.object.iterator();
                while (it.next()) |e| merged.object.put(a, e.key_ptr.*, e.value_ptr.*) catch {};
            }
            return jsonResp(a, merged);
        },
        .err => |f| {
            var o = JS.obj();
            JS.putStr(a, &o, "error", f.message) catch {};
            JS.putStr(a, &o, "code", "error") catch {};
            JS.put(a, &o, "file", info) catch {};
            return .{ .status = f.status, .body = JS.default(a, o) catch "{}" };
        },
    }
}

fn containsIgnore(a: Allocator, hay: []const u8, needle_lower: []const u8) ?usize {
    if (needle_lower.len == 0) return null;
    const lower = std.ascii.allocLowerString(a, hay) catch return null;
    return std.mem.indexOf(u8, lower, needle_lower);
}

fn itemUserText(a: Allocator, item: J) []const u8 {
    if (!std.mem.eql(u8, JS.string(item, "role") orelse "", "user")) return "";
    const content = JS.get(item, "content") orelse return "";
    if (content == .string) return content.string;
    if (content != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (content.array.items) |part| {
        const typ = JS.string(part, "type") orelse continue;
        if (!std.mem.eql(u8, typ, "input_text") and !std.mem.eql(u8, typ, "text") and !std.mem.eql(u8, typ, "output_text")) continue;
        if (JS.string(part, "text")) |t| out.appendSlice(a, t) catch {};
    }
    return out.toOwnedSlice(a) catch "";
}

fn historyUserAt(a: Allocator, history: J, target: i64) ?[]const u8 {
    _ = a;
    if (history != .array) return null;
    var ord: i64 = 0;
    for (history.array.items) |e| {
        if (!std.mem.eql(u8, JS.string(e, "type") orelse "", "user")) continue;
        if (JS.truthy(JS.get(e, "queued") orelse .null)) continue;
        if (ord == target) return JS.string(e, "text") orelse "";
        ord += 1;
    }
    return null;
}

fn historyUserCount(history: J) i64 {
    if (history != .array) return 0;
    var n: i64 = 0;
    for (history.array.items) |e| {
        if (std.mem.eql(u8, JS.string(e, "type") orelse "", "user") and !JS.truthy(JS.get(e, "queued") orelse .null)) n += 1;
    }
    return n;
}

fn transcriptCut(hub: *Hub, a: Allocator, dir: []const u8, text: []const u8, record: J, text_before_n: i64) ?usize {
    const doc = fsutil.readJson(hub.io, a, std.fs.path.join(a, &.{ dir, "transcript.json" }) catch "") orelse return null;
    const items = JS.get(doc, "items") orelse return null;
    if (items != .array) return null;
    const snippet = @import("compaction.zig").utf8Take(std.mem.trim(u8, text, " \t\r\n"), 200);
    if (snippet.len == 0) return null;
    var matches: std.ArrayList(usize) = .empty;
    defer matches.deinit(a);
    for (items.array.items, 0..) |it, i| {
        if (std.mem.indexOf(u8, itemUserText(a, it), snippet) != null) matches.append(a, i) catch {};
    }
    if (matches.items.len == 0) return null;
    if (JS.get(record, "items")) |rv| {
        const at: usize = @intCast(@max(JS.intOf(rv), 0));
        for (matches.items) |i| if (i >= at and i <= at + 2) return at;
    }
    _ = text_before_n;
    return matches.items[0];
}

fn rewindPreviewResp(hub: *Hub, a: Allocator, sid: []const u8, dir: []const u8, n: i64) Resp {
    const io = hub.io;
    if (hub.busy(sid)) return errResp(a, 409, "This waits until the model is done.");
    const history = historyFor(io, a, dir);
    const shown = historyUserCount(history);
    if (n < 0 or n >= shown) return errResp(a, 400, "There is no such message to go back to.");
    const records_raw = fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, "messages.json" }) catch "") orelse JS.arr(a);
    const records: J = if (records_raw == .array) records_raw else JS.arr(a);
    const at = n - (shown - @as(i64, @intCast(records.array.items.len)));
    var commit: ?[]const u8 = null;
    if (at >= 0 and at < @as(i64, @intCast(records.array.items.len))) {
        const rec = records.array.items[@intCast(at)];
        if (JS.string(rec, "commit")) |c| if (c.len != 0) {
            commit = c;
        };
    }
    const cfg = sessionConfig(io, a, dir) catch config.Config{ .v = JS.obj(), .a = a };
    const workdir = cfg.text("workdir") orelse sessionWorkdir(io, a, dir, hub.cwd);
    var snaps = snapshots_mod.Snapshots.create(io, a, dir, workdir);
    var out = JS.obj();
    var files = JS.arr(a);
    if (snaps.disabled != null or commit == null) {
        JS.put(a, &out, "files", files) catch {};
        JS.putStr(a, &out, "off", snaps.disabled orelse "No saved file checkpoint for this message.") catch {};
        return jsonResp(a, out);
    }
    switch (snaps.previewRestoreTo(commit.?)) {
        .ok => |f| files = f,
        .err => |m| JS.putStr(a, &out, "off", m) catch {},
    }
    JS.put(a, &out, "files", files) catch {};
    return jsonResp(a, out);
}

fn fileObjects(a: Allocator, changes: []const snapshots_mod.Change) J {
    var arr = JS.arr(a);
    for (changes) |c| {
        var o = JS.obj();
        JS.putStr(a, &o, "status", c.status) catch {};
        JS.putStr(a, &o, "path", c.path) catch {};
        arr.array.append(o) catch {};
    }
    return arr;
}

fn clearWorkbenchMarker(io: Io, a: Allocator, dir: []const u8) void {
    const p = std.fs.path.join(a, &.{ dir, ".state", "workbench.json" }) catch return;
    var marker = fsutil.readJson(io, a, p) orelse JS.obj();
    if (marker != .object) return;
    _ = marker.object.orderedRemove("turn_id");
    fsutil.atomicWriteJson(io, a, p, marker, null) catch {};
}

fn rewindAction(hub: *Hub, a: Allocator, sid: []const u8, dir: []const u8, data: J) Resp {
    const io = hub.io;
    if (hub.busy(sid)) return errResp(a, 409, "This waits until the model is done.");
    const n_val = JS.get(data, "n") orelse .null;
    const n: i64 = switch (n_val) {
        .integer => |x| x,
        .string => |x| std.fmt.parseInt(i64, std.mem.trim(u8, x, " \t"), 10) catch return errResp(a, 400, "There is no such message to go back to."),
        else => -1,
    };
    const what = JS.string(data, "what") orelse "";
    if (!std.mem.eql(u8, what, "conversation") and !std.mem.eql(u8, what, "code") and !std.mem.eql(u8, what, "both")) return errResp(a, 400, "There is no such message to go back to.");
    const history = historyFor(io, a, dir);
    const shown = historyUserCount(history);
    if (n < 0 or n >= shown) return errResp(a, 400, "There is no such message to go back to.");
    const text = historyUserAt(a, history, n) orelse "";
    const records_raw = fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, "messages.json" }) catch "") orelse JS.arr(a);
    const records: J = if (records_raw == .array) records_raw else JS.arr(a);
    const offset = shown - @as(i64, @intCast(records.array.items.len));
    const ri = n - offset;
    var record: J = JS.obj();
    var commit: ?[]const u8 = null;
    if (ri >= 0 and ri < @as(i64, @intCast(records.array.items.len))) {
        record = records.array.items[@intCast(ri)];
        if (JS.string(record, "commit")) |c| if (c.len != 0) {
            commit = c;
        };
    }
    const code = std.mem.eql(u8, what, "code") or std.mem.eql(u8, what, "both");
    const talk = std.mem.eql(u8, what, "conversation") or std.mem.eql(u8, what, "both");
    const cfg = sessionConfig(io, a, dir) catch config.Config{ .v = JS.obj(), .a = a };
    const workdir = cfg.text("workdir") orelse sessionWorkdir(io, a, dir, hub.cwd);
    var snaps = snapshots_mod.Snapshots.create(io, a, dir, workdir);
    var cut: ?usize = null;
    var restored: []const snapshots_mod.Change = &.{};
    if (talk) {
        cut = transcriptCut(hub, a, dir, text, record, n);
        if (cut == null) return errResp(a, 400, "A context edit took this message out of the transcript; only the files can go back.");
    }
    if (code and !talk and commit != null and snaps.disabled == null) {
        switch (snaps.changesSince(commit.?)) {
            .ok => |cs| if (cs.len == 0) return errResp(a, 400, "The files have not changed since this message."),
            .err => |m| return errResp(a, 400, m),
        }
    }
    if (code and commit != null and snaps.disabled == null) {
        switch (snaps.restoreTo(commit.?, true)) {
            .ok => |c| restored = c,
            .err => |m| return errResp(a, 400, m),
        }
    } else if (code) {
        return errResp(a, 400, "No saved file checkpoint for this message.");
    }
    if (talk) {
        const doc = fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, "transcript.json" }) catch "") orelse JS.obj();
        var next_items = JS.arr(a);
        if (JS.get(doc, "items")) |its| if (its == .array) {
            for (its.array.items[0..cut.?]) |it| next_items.array.append(it) catch {};
        };
        var new_doc = JS.obj();
        JS.put(a, &new_doc, "items", next_items) catch {};
        _ = fsutil.writeJson(io, a, std.fs.path.join(a, &.{ dir, "transcript.json" }) catch "", new_doc) catch return errResp(a, 500, "Could not save the conversation.");
        const meta = sessionMeta(io, a, dir);
        var jf = JS.obj();
        JS.putFloat(a, &jf, "ts", core.now()) catch {};
        JS.put(a, &jf, "turn", JS.get(meta, "turn") orelse JS.int(0)) catch {};
        JS.putStr(a, &jf, "kind", "rewind") catch {};
        JS.putInt(a, &jf, "users", n) catch {};
        fsutil.appendLine(io, a, std.fs.path.join(a, &.{ dir, "log", "journal.jsonl" }) catch "", JS.default(a, jf) catch "{}");
        var keep = JS.arr(a);
        const keep_n: usize = if (ri > 0) @min(@as(usize, @intCast(ri)), records.array.items.len) else 0;
        for (records.array.items[0..keep_n]) |r| keep.array.append(r) catch {};
        if (fsutil.writeJson(io, a, std.fs.path.join(a, &.{ dir, "messages.json" }) catch "", keep)) |_| {} else |_| {}
        clearWorkbenchMarker(io, a, dir);
        suggestions_mod.cancel(io, a, dir);
    }
    var out = JS.obj();
    JS.putBool(a, &out, "conversation", talk) catch {};
    JS.putStr(a, &out, "text", if (talk) text else "") catch {};
    JS.put(a, &out, "pictures", JS.arr(a)) catch {};
    JS.put(a, &out, "files", fileObjects(a, restored)) catch {};
    JS.put(a, &out, "state", stateFor(hub, a, dir)) catch {};
    JS.put(a, &out, "history", historyFor(io, a, dir)) catch {};
    return jsonResp(a, out);
}

const SuggestionPubCtx = struct { hub: *Hub, sid: []const u8 };

fn publishSuggestionEvent(ctx: *anyopaque, result: J) void {
    const pc: *SuggestionPubCtx = @ptrCast(@alignCast(ctx));
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const ta = arena.allocator();
    var ev = JS.obj();
    JS.putStr(ta, &ev, "type", "suggestion") catch return;
    if (result == .object) {
        var it = result.object.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "type")) continue;
            JS.put(ta, &ev, e.key_ptr.*, e.value_ptr.*) catch return;
        }
    }
    pc.hub.addEvent(pc.sid, JS.default(ta, ev) catch "{}");
}

fn releaseSuggestionCtx(ctx: *anyopaque) void {
    const pc: *SuggestionPubCtx = @ptrCast(@alignCast(ctx));
    std.heap.c_allocator.free(pc.sid);
    std.heap.c_allocator.destroy(pc);
}

fn handleSuggestion(hub: *Hub, a: Allocator, sid: []const u8, dir: []const u8, data: J) Resp {
    const io = hub.io;
    const turn = JS.string(data, "turn") orelse "";
    const marker = fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, ".state", "workbench.json" }) catch "") orelse JS.obj();
    const outcome = JS.string(marker, "outcome") orelse "";
    const current = if (!hub.busy(sid) and (std.mem.eql(u8, outcome, "replied") or std.mem.eql(u8, outcome, "done"))) (JS.string(marker, "turn_id") orelse "") else "";
    if (turn.len == 0 or !std.mem.eql(u8, turn, current)) {
        var o = JS.obj();
        JS.putStr(a, &o, "turn", turn) catch {};
        JS.putStr(a, &o, "status", "stale") catch {};
        JS.putStr(a, &o, "text", "") catch {};
        return jsonResp(a, o);
    }
    if (JS.truthy(JS.get(data, "cancel") orelse .null)) {
        suggestions_mod.cancelTurn(io, a, dir, turn);
        var o = JS.obj();
        JS.putStr(a, &o, "turn", turn) catch {};
        JS.putStr(a, &o, "status", "cancelled") catch {};
        JS.putStr(a, &o, "text", "") catch {};
        return jsonResp(a, o);
    }
    const cfg = sessionConfig(io, a, dir) catch config.Config{ .v = JS.obj(), .a = a };
    if (hub.busy(sid) or !(JS.get(cfg.v, "next_question") != null and JS.get(cfg.v, "next_question").? == .bool and JS.get(cfg.v, "next_question").?.bool)) {
        var o = JS.obj();
        JS.putStr(a, &o, "turn", turn) catch {};
        JS.putStr(a, &o, "status", "disabled") catch {};
        JS.putStr(a, &o, "text", "") catch {};
        return jsonResp(a, o);
    }
    const ca = std.heap.c_allocator;
    const pc = ca.create(SuggestionPubCtx) catch return errResp(a, 500, "out of memory");
    pc.* = .{ .hub = hub, .sid = ca.dupe(u8, sid) catch {
        ca.destroy(pc);
        return errResp(a, 500, "out of memory");
    } };
    const pub_ctx = suggestions_mod.Publisher{ .ctx = @ptrCast(pc), .cb = publishSuggestionEvent, .release = releaseSuggestionCtx };
    const result = suggestions_mod.suggest(io, a, dir, turn, cfg.v, historyFor(io, a, dir), pub_ctx);
    const st = JS.string(result, "status") orelse "";
    if (!std.mem.eql(u8, st, "pending")) releaseSuggestionCtx(@ptrCast(pc));
    return jsonResp(a, result);
}

fn sessionSearch(hub: *Hub, a: Allocator, q: []const u8) J {
    const io = hub.io;
    const needle = std.ascii.allocLowerString(a, std.mem.trim(u8, q, " \t\r\n")) catch "";
    var hits = JS.arr(a);
    if (needle.len == 0) return hits;
    const dirs = session.sessionDirs(io, a) catch &.{};
    for (dirs) |d| {
        const si = (session.info(io, a, d) catch null) orelse continue;
        if (!si.interactive() or si.cwd() == null) continue;
        const title_low = std.ascii.allocLowerString(a, si.title) catch "";
        var matched = std.mem.indexOf(u8, title_low, needle) != null;
        if (!matched) {
            if (std.mem.indexOf(u8, std.ascii.allocLowerString(a, si.cwd() orelse "") catch "", needle) != null) matched = true;
        }
        var line: []const u8 = "";
        if (!matched) {
            const jp = std.fs.path.join(a, &.{ si.path, "log", "journal.jsonl" }) catch "";
            if (fsutil.readFile(io, a, jp, 8_000_000)) |raw| {
                if (containsIgnore(a, raw, needle) != null) {
                    const entries = export_mod.timeline(io, a, si.path);
                    outer: for (entries) |e| {
                        const wanted: []const u8 = switch (e) {
                            .user => |u| u.text,
                            .assistant => |t| t,
                            else => continue,
                        };
                        var lines = std.mem.splitScalar(u8, wanted, '\n');
                        while (lines.next()) |l| {
                            if (containsIgnore(a, l, needle)) |at| {
                                const start = if (at > 40) at - 40 else 0;
                                const end = @min(l.len, at + 80);
                                line = std.fmt.allocPrint(a, "{s}{s}", .{ if (at > 40) "…" else "", @import("compaction.zig").utf8Take(l[start..], 120) }) catch "";
                                _ = end;
                                break :outer;
                            }
                        }
                    }
                    if (line.len == 0) continue;
                } else continue;
            } else continue;
        }
        var row = rowFor(hub, a, si);
        if (row != .object) row = JS.obj();
        JS.putStr(a, &row, "line", line) catch {};
        hits.array.append(row) catch {};
        if (hits.array.items.len >= 40) break;
    }
    return hits;
}

fn foundProjects(hub: *Hub, a: Allocator, q: []const u8) J {
    const needle = std.ascii.allocLowerString(a, std.mem.trim(u8, q, " \t\r\n")) catch "";
    var out = JS.arr(a);
    if (needle.len == 0) return out;
    const dirs = session.sessionDirs(hub.io, a) catch &.{};
    const settings_j = settings.loadSettings(hub.io, a);
    var hidden: J = JS.getPath(settings_j, &.{ "web_projects", "hidden" }) orelse JS.arr(a);
    if (hidden != .array) hidden = JS.arr(a);
    var candidates: std.ArrayList([]const u8) = .empty;
    defer candidates.deinit(a);
    candidates.append(a, hub.cwd) catch {};
    if (JS.getPath(settings_j, &.{ "web_projects", "added" })) |added| if (added == .array) {
        for (added.array.items) |p| if (p == .string) candidates.append(a, p.string) catch {};
    };
    for (dirs) |d| {
        const si = (session.info(hub.io, a, d) catch null) orelse continue;
        if (!si.interactive()) continue;
        if (si.cwd()) |c| if (c.len != 0) candidates.append(a, c) catch {};
    }
    var seen: std.ArrayList([]const u8) = .empty;
    defer seen.deinit(a);
    for (candidates.items) |raw| {
        const canonical = fsutil.canonicalize(hub.io, a, raw);
        var dup = false;
        for (seen.items) |p| if (std.mem.eql(u8, p, canonical)) {
            dup = true;
            break;
        };
        if (dup) continue;
        seen.append(a, canonical) catch {};
        if (!fsutil.isDir(hub.io, canonical)) continue;
        for (hidden.array.items) |h| if (h == .string and std.mem.eql(u8, h.string, canonical)) {
            dup = true;
            break;
        };
        if (dup) continue;
        const name = std.fs.path.basename(canonical);
        if (std.mem.indexOf(u8, std.ascii.allocLowerString(a, name) catch "", needle) == null) continue;
        var count: i64 = 0;
        for (dirs) |d2| {
            const other = (session.info(hub.io, a, d2) catch null) orelse continue;
            if (!other.interactive()) continue;
            const oc = other.cwd() orelse continue;
            if (std.mem.eql(u8, fsutil.canonicalize(hub.io, a, oc), canonical)) count += 1;
        }
        var o = JS.obj();
        JS.putStr(a, &o, "path", canonical) catch {};
        JS.putStr(a, &o, "name", name) catch {};
        JS.putInt(a, &o, "count", count) catch {};
        out.array.append(o) catch {};
        if (out.array.items.len >= 10) break;
    }
    return out;
}
const FileHit = struct { path: []const u8, base: []const u8 };

fn projectFiles(hub: *Hub, a: Allocator, cwd: []const u8, q: []const u8) J {
    const io = hub.io;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(a);
    if (fsutil.isDir(io, cwd)) {
        switch (gitutil.ok(io, a, cwd, &.{ "-c", "core.fsmonitor=false", "ls-files", "--cached", "--others", "--exclude-standard" }, 1_000_000)) {
            .ok => |raw| {
                var it = std.mem.splitScalar(u8, raw, '\n');
                while (it.next()) |line| if (line.len != 0 and names.items.len < 5000) names.append(a, line) catch {};
            },
            .err => {
                var stack: std.ArrayList([]const u8) = .empty;
                defer stack.deinit(a);
                stack.append(a, cwd) catch {};
                while (stack.items.len > 0 and names.items.len < 5000) {
                    const dir = stack.pop().?;
                    var d0 = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch continue;
                    defer d0.close(io);
                    var it = d0.iterate();
                    while (it.next(io) catch null) |entry| {
                        if (entry.name.len == 0) continue;
                        if (entry.kind == .directory) {
                            if (entry.name[0] == '.' or std.mem.eql(u8, entry.name, "node_modules") or std.mem.eql(u8, entry.name, "__pycache__")) continue;
                            if (stack.items.len < 1000) stack.append(a, std.fs.path.join(a, &.{ dir, entry.name }) catch continue) catch {};
                        } else if (entry.kind == .file) {
                            const full = std.fs.path.join(a, &.{ dir, entry.name }) catch continue;
                            const rel = relPath(a, cwd, full);
                            if (rel.len != 0) names.append(a, rel) catch {};
                        }
                    }
                }
            },
        }
    }
    const needle = std.ascii.allocLowerString(a, std.mem.trim(u8, q, " \t")) catch "";
    var hits: std.ArrayList(FileHit) = .empty;
    defer hits.deinit(a);
    for (names.items) |n| {
        if (containsIgnore(a, n, needle) == null) continue;
        hits.append(a, .{ .path = n, .base = std.ascii.allocLowerString(a, std.fs.path.basename(n)) catch "" }) catch {};
    }
    std.mem.sort(FileHit, hits.items, needle, struct {
        fn less(ctx: []const u8, x: FileHit, y: FileHit) bool {
            const xb = std.mem.indexOf(u8, x.base, ctx) != null;
            const yb = std.mem.indexOf(u8, y.base, ctx) != null;
            if (xb != yb) return xb;
            const xs = std.mem.startsWith(u8, x.base, ctx);
            const ys = std.mem.startsWith(u8, y.base, ctx);
            if (xs != ys) return xs;
            if (x.path.len != y.path.len) return x.path.len < y.path.len;
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.less);
    var out = JS.arr(a);
    for (hits.items[0..@min(hits.items.len, 30)]) |h| out.array.append(JS.str(h.path)) catch {};
    return out;
}

fn relPath(a: Allocator, base: []const u8, full: []const u8) []const u8 {
    _ = a;
    if (std.mem.eql(u8, full, base)) return "";
    if (std.mem.startsWith(u8, full, base) and full.len > base.len and full[base.len] == '/') return full[base.len + 1 ..];
    return "";
}

fn handleGet(hub: *Hub, a: Allocator, req: *const Request, parts: []const []const u8) Resp {
    const io = hub.io;
    const query = queryToObj(a, req.query);
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "health")) return jsonResp(a, healthJ(hub, a));
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "permissions")) return jsonResp(a, permissions.diagnosticsJ(io, a, permissions.globalConfigView(a, settings.loadSettings(io, a)), "default", .{}));
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "approvals")) {
        const list = permissions.listApprovals(io, a, JS.string(query, "session") orelse "", JS.string(query, "status") orelse "");
        var o = JS.obj();
        JS.put(a, &o, "approvals", permissions.approvalsListJ(a, list)) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 3 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "approvals")) {
        const ap = permissions.getApproval(io, a, parts[2]) orelse return errResp(a, 404, "approval not found");
        var o = JS.obj();
        JS.put(a, &o, "approval", approvalDto(a, ap)) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "ping")) {
        var o = JS.obj();
        JS.putStr(a, &o, "build", "") catch {};
        JS.putStr(a, &o, "version", VERSION) catch {};
        JS.putBool(a, &o, "busy", hub.anyBusy()) catch {};
        JS.putInt(a, &o, "pid", @intCast(std.c.getpid())) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "state")) {
        return jsonResp(a, overview(hub, a, JS.string(query, "cwd") orelse ""));
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "files")) {
        const cwd = JS.string(query, "cwd") orelse hub.cwd;
        var o = JS.obj();
        JS.put(a, &o, "files", projectFiles(hub, a, cwd, JS.string(query, "q") orelse "")) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "models")) {
        const cwd = JS.string(query, "cwd") orelse hub.cwd;
        switch (workbench.modelsFor(io, a, cwd, null)) {
            .ok => |v| return jsonResp(a, v),
            .err => |f| return errResp(a, f.status, f.message),
        }
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "commands")) {
        var cmds = JS.arr(a);
        for ([_][2][]const u8{ .{ "/help", "Show help" }, .{ "/new", "Start a new session" }, .{ "/compact", "Compact context" } }) |c| {
            var o = JS.obj();
            JS.putStr(a, &o, "name", c[0]) catch {};
            JS.putStr(a, &o, "description", c[1]) catch {};
            JS.putStr(a, &o, "kind", "builtin") catch {};
            cmds.array.append(o) catch {};
        }
        var o = JS.obj();
        JS.put(a, &o, "commands", cmds) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "settings")) {
        const settings_j = settings.loadSettings(io, a);
        var o = JS.obj();
        JS.put(a, &o, "theme", JS.get(settings_j, "web_theme") orelse JS.str("system")) catch {};
        JS.put(a, &o, "show_thinking", JS.get(settings_j, "show_thinking") orelse JS.str("full")) catch {};
        JS.put(a, &o, "progress_updates", JS.get(settings_j, "progress_updates") orelse JS.boolean(false)) catch {};
        JS.put(a, &o, "next_question", JS.get(settings_j, "next_question") orelse JS.boolean(false)) catch {};
        JS.putBool(a, &o, "ready", true) catch {};
        JS.put(a, &o, "connections", JS.arr(a)) catch {};
        JS.put(a, &o, "active_connection", JS.get(settings_j, "active_connection") orelse .null) catch {};
        JS.putStr(a, &o, "path", settings.settingsPath(a) catch "") catch {};
        var values = JS.obj();
        for ([_][]const u8{ "web_theme", "show_thinking", "notify", "progress_updates", "next_question" }) |k| JS.put(a, &values, k, JS.get(settings_j, k) orelse .null) catch {};
        JS.put(a, &o, "values", values) catch {};
        var creds = JS.arr(a);
        const store = auth_mod.Store.init(io, a) catch auth_mod.Store{ .io = io, .a = a, .root = "", .path = "" };
        const signed = if (store.root.len != 0) auth_mod.Store.hasLogin(io, a) else false;
        var row = JS.obj();
        JS.putStr(a, &row, "id", "chatgpt") catch {};
        JS.putStr(a, &row, "label", "ChatGPT") catch {};
        JS.putStr(a, &row, "name", "ChatGPT") catch {};
        JS.putBool(a, &row, "present", signed) catch {};
        JS.putStr(a, &row, "source", if (signed) "sign-in" else "") catch {};
        JS.putStr(a, &row, "detail", "") catch {};
        JS.putBool(a, &row, "primary", true) catch {};
        creds.array.append(row) catch {};
        for (connections_mod.SERVICES) |spec| {
            const env_present = if (env.get(spec.api_key_env)) |v| v.len != 0 else false;
            const saved = if (!env_present and store.root.len != 0) store.apiKey(spec.api_key_env) != null else false;
            var cr = JS.obj();
            JS.putStr(a, &cr, "id", spec.name) catch {};
            JS.putStr(a, &cr, "label", std.fmt.allocPrint(a, "{s} API key", .{spec.label}) catch spec.label) catch {};
            JS.putStr(a, &cr, "name", spec.label) catch {};
            JS.putBool(a, &cr, "present", env_present or saved) catch {};
            JS.putStr(a, &cr, "source", if (env_present) "environment" else if (saved) "saved" else "") catch {};
            JS.putStr(a, &cr, "detail", spec.api_key_env) catch {};
            JS.putStr(a, &cr, "provider", spec.provider) catch {};
            JS.putBool(a, &cr, "primary", std.mem.eql(u8, spec.name, "openai") or std.mem.eql(u8, spec.name, "anthropic")) catch {};
            creds.array.append(cr) catch {};
        }
        JS.put(a, &o, "credentials", creds) catch {};
        var base_cfg = JS.obj();
        JS.put(a, &base_cfg, "provider", JS.get(settings_j, "provider") orelse JS.str("openai-responses")) catch {};
        JS.put(a, &base_cfg, "api_base", JS.get(settings_j, "api_base") orelse .null) catch {};
        JS.put(a, &base_cfg, "api_key_env", JS.get(settings_j, "api_key_env") orelse .null) catch {};
        JS.put(a, &base_cfg, "auth", JS.get(settings_j, "auth") orelse JS.str("auto")) catch {};
        JS.put(a, &o, "connection_credential", workbench.credentialFor(a, io, base_cfg)) catch {};
        const active = JS.string(settings_j, "active_connection") orelse "";
        if (active.len != 0) {
            if (JS.getPath(settings_j, &.{ "connections", active, "name" })) |cn| JS.put(a, &o, "connection_name", cn) catch {};
        }
        return jsonResp(a, o);
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "mcp")) {
        const settings_j = settings.loadSettings(io, a);
        const list = @import("mcp.zig").servers(a, settings_j) catch &.{};
        var items = JS.arr(a);
        for (list) |srv| {
            var o = JS.obj();
            JS.putStr(a, &o, "name", srv.name) catch {};
            JS.putStr(a, &o, "description", @import("mcp.zig").describe(a, srv.spec) catch "") catch {};
            items.array.append(o) catch {};
        }
        var o = JS.obj();
        JS.put(a, &o, "servers", items) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "trust")) {
        return jsonResp(a, JS.obj());
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "archived")) {
        const project = if (std.mem.eql(u8, JS.string(query, "no_project") orelse "", "1")) null else (JS.string(query, "path") orelse "");
        var hits = JS.arr(a);
        const dirs = session.sessionDirs(io, a) catch &.{};
        for (dirs) |d| {
            const si = (session.info(io, a, d) catch null) orelse continue;
            if (!si.interactive() or !JS.truthy(JS.get(si.data, "archived") orelse .null)) continue;
            const si_project = JS.string(si.data, "project");
            const p: ?[]const u8 = if (si_project) |x| (if (x.len != 0) x else null) else si.cwd();
            if (project) |want| {
                if (p == null or !std.mem.eql(u8, p.?, want)) continue;
            } else if (p != null) continue;
            hits.array.append(rowFor(hub, a, si)) catch {};
        }
        var o = JS.obj();
        JS.put(a, &o, "hits", hits) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "search")) {
        const q = JS.string(query, "q") orelse "";
        const text = @import("compaction.zig").utf8Take(q, 200);
        var o = JS.obj();
        JS.put(a, &o, "hits", sessionSearch(hub, a, text)) catch {};
        JS.put(a, &o, "projects", foundProjects(hub, a, text)) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 3 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "workbench") and std.mem.eql(u8, parts[2], "bootstrap.js")) {
        const state = JS.default(a, workbench.stateRead(io, a)) catch "{}";
        const safe = std.mem.replaceOwned(u8, a, state, "<", "\\u003c") catch state;
        const body = std.fmt.allocPrint(a, "window.freehandSavedState={s};", .{safe}) catch "window.freehandSavedState={};";
        return .{ .status = 200, .content_type = "text/javascript; charset=utf-8", .body = body, .cache_control = "no-store" };
    }
    if (parts.len >= 3 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "workbench")) {
        const action = parts[2];
        if (std.mem.eql(u8, action, "terminals")) {
            const owner = JS.string(query, "session") orelse "";
            const id = JS.string(query, "id") orelse "";
            const after: u64 = blk: {
                if (JS.string(query, "after")) |a_s| {
                    break :blk std.fmt.parseInt(u64, a_s, 10) catch 0;
                }
                break :blk 0;
            };
            return jsonResp(a, hub.terminals.readAll(owner, id, after));
        }
        var sdir: ?[]const u8 = null;
        if (JS.string(query, "session")) |sid| sdir = sessionDir(hub, a, sid);
        const cwd = JS.string(query, "cwd") orelse (if (sdir) |sd| sessionWorkdir(io, a, sd, hub.cwd) else hub.cwd);
        switch (workbench.getAction(io, a, cwd, sdir, action, query)) {
            .ok => |v| return jsonResp(a, v),
            .err => |f| return errResp(a, f.status, f.message),
        }
    }
    if (parts.len >= 3 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "sessions")) {
        const sid = parts[2];
        const dir = sessionDir(hub, a, sid) orelse return errResp(a, 404, "No such session.");
        if (parts.len == 3) {
            var o = JS.obj();
            JS.put(a, &o, "state", stateFor(hub, a, dir)) catch {};
            JS.put(a, &o, "history", historyFor(io, a, dir)) catch {};
            return jsonResp(a, o);
        }
        const which = parts[3];
        const workdir = sessionWorkdir(io, a, dir, hub.cwd);
        if ((std.mem.eql(u8, which, "images") or std.mem.eql(u8, which, "queued-images")) and parts.len == 5) {
            const name = parts[4];
            const okname = name.len >= 8 and std.mem.eql(u8, name[4..5], ".") and
                (std.mem.eql(u8, name[5..], "png") or std.mem.eql(u8, name[5..], "jpg") or std.mem.eql(u8, name[5..], "gif") or std.mem.eql(u8, name[5..], "webp"));
            var good = okname;
            if (good) for (name[0..4]) |c| if (!std.ascii.isDigit(c)) {
                good = false;
            };
            if (!good) return errResp(a, 404, "No such image.");
            var folder = std.fs.path.join(a, &.{ dir, "images" }) catch return errResp(a, 500, "out of memory");
            if (std.mem.eql(u8, which, "queued-images")) folder = std.fs.path.join(a, &.{ dir, ".state", "queue", "images" }) catch folder;
            const p = std.fs.path.join(a, &.{ folder, name }) catch return errResp(a, 500, "out of memory");
            const data = fsutil.readFile(io, a, p, 20_000_000) orelse return errResp(a, 404, "No such image.");
            const ct = if (std.mem.eql(u8, name[5..], "png")) "image/png" else if (std.mem.eql(u8, name[5..], "jpg")) "image/jpeg" else if (std.mem.eql(u8, name[5..], "gif")) "image/gif" else "image/webp";
            return .{ .status = 200, .body = data, .content_type = ct, .cache_control = "private, max-age=86400" };
        }
        if (std.mem.eql(u8, which, "file") and parts.len == 4) {
            const path = linkedFile(io, a, workdir, dir, JS.string(query, "path") orelse "") orelse return errResp(a, 404, "This file is outside the session's working, session and temporary directories.");
            const data = fsutil.readFile(io, a, path, 20_000_000) orelse return errResp(a, 413, "The image is too large to show.");
            const kind = export_mod.imageMime(data);
            if (kind.len == 0) return errResp(a, 404, "That is not an image.");
            return .{ .status = 200, .body = data, .content_type = kind, .cache_control = "private, max-age=86400" };
        }
        if (std.mem.eql(u8, which, "rewind-preview") and parts.len == 4) {
            const n = std.fmt.parseInt(i64, std.mem.trim(u8, JS.string(query, "n") orelse "-1", " \t"), 10) catch -1;
            return rewindPreviewResp(hub, a, sid, dir, n);
        }
        if (std.mem.eql(u8, which, "download") and parts.len == 4) {
            const path = linkedFile(io, a, workdir, dir, JS.string(query, "path") orelse "") orelse return errResp(a, 404, "This file is outside the session's working, session and temporary directories.");
            const st = Io.Dir.cwd().statFile(io, path, .{}) catch return errResp(a, 404, "This file could not be found or read.");
            if (st.size > 100_000_000) return errResp(a, 413, "This file is too large to download here.");
            const body = fsutil.readFile(io, a, path, 100_000_000) orelse return errResp(a, 404, "This file could not be found or read.");
            return .{ .status = 200, .body = body, .content_type = "application/octet-stream", .content_disposition = "attachment; filename=\"download\"", .csp = "sandbox; default-src 'none'; frame-ancestors 'none'" };
        }
        if (std.mem.eql(u8, which, "pdf") and parts.len == 4) {
            const path = linkedFile(io, a, workdir, dir, JS.string(query, "path") orelse "") orelse return errResp(a, 404, "This file is outside the session's working, session and temporary directories.");
            const base = std.fs.path.basename(path);
            if (!std.ascii.endsWithIgnoreCase(base, ".pdf")) return errResp(a, 415, "Not a PDF.");
            const st = Io.Dir.cwd().statFile(io, path, .{}) catch return errResp(a, 404, "This file could not be found or read.");
            if (st.size > 30_000_000) return errResp(a, 413, "PDF is too large.");
            const body = fsutil.readFile(io, a, path, 30_000_000) orelse return errResp(a, 404, "This file could not be found or read.");
            if (body.len < 5 or !std.mem.eql(u8, body[0..5], "%PDF-")) return errResp(a, 415, "Not a PDF.");
            return .{ .status = 200, .body = body, .content_type = "application/pdf", .content_disposition = "inline", .csp = "sandbox; frame-ancestors 'self'" };
        }
        if (std.mem.eql(u8, which, "context")) {
            var o = JS.obj();
            const cfg = sessionConfig(io, a, dir) catch config.Config{ .v = JS.obj(), .a = a };
            const info = session.info(io, a, dir) catch null;
            const cwd = if (info) |s| (s.cwd() orelse hub.cwd) else hub.cwd;
            const trusted = (settings.trust(io, a, cwd) orelse false) == true;
            JS.putStr(a, &o, "context", session.contextBlock(io, a, cwd, trusted) catch "") catch {};
            JS.put(a, &o, "config", cfg.v) catch {};
            return jsonResp(a, o);
        }
        if (std.mem.eql(u8, which, "export")) {
            const md = std.mem.eql(u8, JS.string(query, "format") orelse "", "md");
            const body = if (md) (export_mod.exportMarkdown(io, a, dir) catch "") else (export_mod.exportHtml(io, a, dir) catch "");
            return .{ .status = 200, .body = body, .content_type = if (md) "text/markdown; charset=utf-8" else "text/html; charset=utf-8", .csp = "sandbox", .content_disposition = "attachment; filename=\"freehand-export\"" };
        }
        if (std.mem.eql(u8, which, "changes")) {
            const cfg = sessionConfig(io, a, dir) catch config.Config{ .v = JS.obj(), .a = a };
            const wd = cfg.text("workdir") orelse workdir;
            var snaps = snapshots_mod.Snapshots.create(io, a, dir, wd);
            for ([_][]const u8{ "commit", "to" }) |k| if (JS.string(query, k)) |h| if (h.len != 0) {
                var good = h.len >= 7 and h.len <= 64;
                if (good) for (h) |c| if (!std.ascii.isHex(c)) {
                    good = false;
                };
                if (!good) return errResp(a, 400, "That is not a checkpoint.");
            };
            var o = JS.obj();
            JS.putStr(a, &o, "label", "") catch {};
            if (snaps.disabled) |off| {
                JS.putStr(a, &o, "off", off) catch {};
                JS.put(a, &o, "files", JS.arr(a)) catch {};
                JS.putStr(a, &o, "patch", "") catch {};
                return jsonResp(a, o);
            }
            const entries = snaps.readEntries();
            var commit_id: []const u8 = JS.string(query, "commit") orelse "";
            var label: []const u8 = "";
            if (commit_id.len == 0) {
                if (entries.array.items.len > 0) {
                    const last = entries.array.items[entries.array.items.len - 1];
                    commit_id = JS.string(last, "commit") orelse "";
                    label = JS.string(last, "label") orelse "";
                }
            }
            if (commit_id.len == 0) {
                JS.putStr(a, &o, "commit", "") catch {};
                JS.put(a, &o, "files", JS.arr(a)) catch {};
                JS.putStr(a, &o, "patch", "") catch {};
                JS.putBool(a, &o, "cut", false) catch {};
                return jsonResp(a, o);
            }
            const to_opt = JS.string(query, "to");
            switch (snaps.diff(commit_id, to_opt, 400000, "")) {
                .ok => |d| {
                    JS.putStr(a, &o, "commit", commit_id) catch {};
                    JS.putStr(a, &o, "to", d.to) catch {};
                    JS.put(a, &o, "files", d.files) catch {};
                    JS.putStr(a, &o, "patch", d.patch) catch {};
                    JS.putBool(a, &o, "cut", d.cut) catch {};
                    JS.putStr(a, &o, "label", label) catch {};
                    return jsonResp(a, o);
                },
                .err => |m| return errResp(a, 500, m),
            }
        }
        if (std.mem.eql(u8, which, "file-info")) {
            const path = linkedFile(io, a, workdir, dir, JS.string(query, "path") orelse "") orelse return errResp(a, 404, "This file is outside the session's working, session and temporary directories.");
            return jsonResp(a, linkedFileInfo(io, a, path));
        }
        if (std.mem.eql(u8, which, "file-preview")) {
            const path = linkedFile(io, a, workdir, dir, JS.string(query, "path") orelse "") orelse return errResp(a, 404, "This file is outside the session's working, session and temporary directories.");
            return previewWithInfo(io, a, path);
        }
        if (std.mem.eql(u8, which, "models")) {
            const models = JS.arr(a);
            var o = JS.obj();
            JS.put(a, &o, "models", models) catch {};
            const cfg = sessionConfig(io, a, dir) catch config.Config{ .v = JS.obj(), .a = a };
            JS.put(a, &o, "current", JS.get(cfg.v, "model") orelse .null) catch {};
            return jsonResp(a, o);
        }
    }
    if (parts.len == 3 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "model-icons") and std.mem.endsWith(u8, parts[2], ".svg")) {
        const slug = parts[2][0 .. parts[2].len - 4];
        const body = modelicons.svg(io, a, slug) orelse return errResp(a, 404, "No such icon.");
        return .{ .status = 200, .body = body, .content_type = "image/svg+xml", .cache_control = "max-age=604800", .csp = "sandbox; default-src 'none'; style-src 'unsafe-inline'" };
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "model-icons")) {
        var o = JS.obj();
        JS.put(a, &o, "icons", JS.obj()) catch {};
        return jsonResp(a, o);
    }
    return errResp(a, 404, "Not found.");
}

fn handlePost(hub: *Hub, a: Allocator, req: *const Request, parts: []const []const u8, data: J) Resp {
    _ = req;
    const io = hub.io;
    if (parts.len >= 3 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "approvals")) {
        const id = parts[2];
        if (parts.len == 4 and !std.mem.eql(u8, parts[3], "decision")) return errResp(a, 404, "Not found.");
        const ds = JS.string(data, "decision") orelse return errResp(a, 400, "decision is required");
        const target = approvalDecisionOf(ds) orelse return errResp(a, 400, "decision must be approve, deny, or cancel");
        const reason = JS.string(data, "reason") orelse "";
        switch (permissions.decideApproval(io, a, id, target, "web", reason)) {
            .ok => |ap| {
                var o = JS.obj();
                JS.putBool(a, &o, "ok", true) catch {};
                JS.put(a, &o, "approval", approvalDto(a, ap)) catch {};
                return jsonResp(a, o);
            },
            .err => |m| {
                const status: u16 = if (std.mem.indexOf(u8, m, "not found") != null) 404 else if (std.mem.indexOf(u8, m, "already") != null) 409 else 400;
                return errResp(a, status, m);
            },
        }
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "trust")) {
        const cwd = JS.string(data, "cwd") orelse hub.cwd;
        settings.setTrust(io, a, cwd, JS.truthy(JS.get(data, "trusted") orelse .null)) catch return errResp(a, 500, "Could not save trust.");
        var o = JS.obj();
        JS.putBool(a, &o, "ok", true) catch {};
        JS.put(a, &o, "settings", overview(hub, a, cwd)) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "settings")) {
        const key = JS.string(data, "key") orelse return errResp(a, 400, "Unknown setting.");
        const allowed_keys = [_][]const u8{ "web_theme", "show_thinking", "notify", "progress_updates", "next_question" };
        var ok_key = false;
        for (allowed_keys) |k| if (std.mem.eql(u8, k, key)) {
            ok_key = true;
        };
        if (!ok_key) return errResp(a, 400, "That setting cannot be set here.");
        const value = JS.get(data, "value") orelse .null;
        const allowed_value = if (value == .null) true else if (std.mem.eql(u8, key, "progress_updates") or std.mem.eql(u8, key, "next_question"))
            value == .bool
        else if (std.mem.eql(u8, key, "web_theme"))
            value == .string and (std.mem.eql(u8, value.string, "system") or std.mem.eql(u8, value.string, "light") or std.mem.eql(u8, value.string, "dark"))
        else if (std.mem.eql(u8, key, "show_thinking"))
            value == .string and (std.mem.eql(u8, value.string, "titles") or std.mem.eql(u8, value.string, "full") or std.mem.eql(u8, value.string, "off"))
        else
            value == .string and (std.mem.eql(u8, value.string, "bell") or std.mem.eql(u8, value.string, "system") or std.mem.eql(u8, value.string, "off"));
        if (!allowed_value) return errResp(a, 400, "That setting cannot be set to that here.");
        if (value == .null) {
            var lock_g = (settings.lock(io, a) catch return errResp(a, 500, "Could not lock settings.")) orelse return errResp(a, 500, "Settings are locked.");
            defer lock_g.release();
            var cur = switch (settings.readSettings(io, a) catch return errResp(a, 500, "Could not read settings.")) {
                .ok => |v| v,
                .err => |m| return errResp(a, 400, m),
            };
            _ = cur.object.orderedRemove(key);
            settings.writeSettings(io, a, cur) catch return errResp(a, 500, "Could not write settings.");
        } else {
            if (settings.saveSetting(io, a, key, value) catch |e| @as(?[]const u8, @errorName(e))) |msg| return errResp(a, 400, msg);
        }
        return handleGet(hub, a, &Request{ .method = "GET", .target = "/api/settings", .path = "/api/settings", .query = "", .head = "", .body = "" }, parts);
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "sessions")) {
        var cwd = JS.string(data, "cwd") orelse hub.cwd;
        var wt_branch: ?[]const u8 = null;
        var wt_base: []const u8 = "";
        var wt_source: []const u8 = "";
        if (JS.get(data, "worktree")) |wt| if (wt != .null) {
            if (wt != .object) return errResp(a, 400, "Invalid worktree.");
            wt_source = cwd;
            wt_branch = JS.string(wt, "branch") orelse "";
            wt_base = JS.string(wt, "base") orelse "";
            switch (gitflow.newWorktree(io, a, cwd, wt_branch.?, wt_base)) {
                .ok => |v| cwd = JS.string(v, "path") orelse cwd,
                .err => |e| return errResp(a, e.status, e.message),
            }
        };
        const created = session.create(io, a, cwd, true, JS.obj(), true) catch |e| session.CreateResult{ .err = @errorName(e) };
        switch (created) {
            .ok => |d| {
                if (wt_branch) |br| {
                    const sp = std.fs.path.join(a, &.{ d, "session.json" }) catch "";
                    var info = fsutil.readJson(io, a, sp) orelse JS.obj();
                    JS.putStr(a, &info, "project", wt_source) catch {};
                    var w = JS.obj();
                    JS.putStr(a, &w, "branch", br) catch {};
                    JS.putStr(a, &w, "base", wt_base) catch {};
                    JS.put(a, &info, "worktree", w) catch {};
                    if (fsutil.writeJson(io, a, sp, info)) |_| {} else |_| {}
                }
                var o = JS.obj();
                JS.putStr(a, &o, "id", std.fs.path.basename(d)) catch {};
                return jsonResp(a, o);
            },
            .err => |m| return errResp(a, 500, m),
        }
    }
    if (parts.len >= 3 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "sessions")) {
        const sid = parts[2];
        const dir = sessionDir(hub, a, sid) orelse return errResp(a, 404, "No such session.");
        if (parts.len == 4) {
            const action = parts[3];
            return sessionPost(hub, a, sid, dir, action, data);
        }
    }
    if (parts.len == 3 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "workbench")) {
        const action = parts[2];
        if (std.mem.eql(u8, action, "bootstrap.js")) return errResp(a, 404, "Not found.");
        var sdir: ?[]const u8 = null;
        if (JS.string(data, "session")) |sid| sdir = sessionDir(hub, a, sid);
        const cwd = JS.string(data, "cwd") orelse (if (sdir) |sd| sessionWorkdir(io, a, sd, hub.cwd) else hub.cwd);
        if (std.mem.eql(u8, action, "terminal")) {
            const owner = JS.string(data, "session") orelse return errResp(a, 400, "No session for the terminal.");
            const op = JS.string(data, "action") orelse "";
            if (std.mem.eql(u8, op, "start")) {
                var work = cwd;
                if (sdir) |sd| {
                    const cfg = sessionConfig(io, a, sd) catch config.Config{ .v = JS.obj(), .a = a };
                    work = cfg.text("workdir") orelse cwd;
                }
                const rows: u16 = @intCast(std.math.clamp(JS.intField(data, "rows"), 2, 200));
                const cols: u16 = @intCast(std.math.clamp(JS.intField(data, "cols"), 10, 500));
                switch (hub.terminals.start(work, owner, JS.string(data, "name") orelse "", JS.string(data, "command"), rows, cols)) {
                    .ok => |v| return jsonResp(a, v),
                    .err => |m| return errResp(a, 400, m),
                }
            }
            switch (hub.terminals.control(owner, op, JS.string(data, "id") orelse "", data)) {
                .ok => |v| return jsonResp(a, v),
                .err => |m| return errResp(a, 404, m),
            }
        }
        switch (workbench.postAction(io, a, cwd, sdir, action, data)) {
            .ok => |v| return jsonResp(a, v),
            .err => |f| return errResp(a, f.status, f.message),
        }
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "model-icons")) {
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(a);
        if (JS.get(data, "models")) |ms| if (ms == .array) {
            for (ms.array.items) |m| {
                if (names.items.len >= 1000) break;
                if (m == .string and m.string.len != 0) names.append(a, providers.utf8Take(m.string, 200)) catch {};
            }
        };
        var o = JS.obj();
        JS.put(a, &o, "icons", modelicons.iconsFor(io, a, names.items)) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "projects")) {
        const raw = JS.string(data, "path") orelse return errResp(a, 400, "Which folder?");
        if (!fsutil.isDir(io, raw)) return errResp(a, 404, "That folder is not a directory.");
        const path = fsutil.canonicalize(io, a, raw);
        const remove = JS.truthy(JS.get(data, "remove") orelse .null);
        var lock_g = (settings.lock(io, a) catch return errResp(a, 500, "Could not lock settings.")) orelse return errResp(a, 500, "Settings are locked.");
        defer lock_g.release();
        var cur = switch (settings.readSettings(io, a) catch return errResp(a, 500, "Could not read settings.")) {
            .ok => |v| v,
            .err => |m| return errResp(a, 400, m),
        };
        var saved: J = JS.get(cur, "web_projects") orelse JS.obj();
        if (saved != .object) saved = JS.obj();
        var added = JS.arr(a);
        var hidden = JS.arr(a);
        if (JS.get(saved, "added")) |arr| if (arr == .array) for (arr.array.items) |p| {
            if (p != .string or std.mem.eql(u8, p.string, path)) continue;
            added.array.append(p) catch {};
        };
        if (JS.get(saved, "hidden")) |arr| if (arr == .array) for (arr.array.items) |p| {
            if (p != .string or std.mem.eql(u8, p.string, path)) continue;
            hidden.array.append(p) catch {};
        };
        if (remove) hidden.array.append(JS.str(path)) catch {} else added.array.append(JS.str(path)) catch {};
        JS.put(a, &saved, "added", added) catch {};
        JS.put(a, &saved, "hidden", hidden) catch {};
        JS.put(a, &cur, "web_projects", saved) catch {};
        settings.writeSettings(io, a, cur) catch return errResp(a, 500, "Could not save project list.");
        var o = JS.obj();
        JS.putStr(a, &o, "path", path) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "mcp")) {
        var o = JS.obj();
        JS.putBool(a, &o, "ok", true) catch {};
        return jsonResp(a, o);
    }
    return errResp(a, 404, "Not found.");
}

fn countAsked(io: Io, a: Allocator, dir: []const u8) i64 {
    const hist = historyFor(io, a, dir);
    _ = hist;
    const journal = fsutil.readFileNoLimit(io, a, std.fs.path.join(a, &.{ dir, "log", "journal.jsonl" }) catch return 0) orelse return 0;
    var count: i64 = 0;
    var it = std.mem.splitScalar(u8, journal, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"kind\": \"user\"") != null and std.mem.indexOf(u8, line, "context_only") == null) count += 1;
    }
    return count;
}

fn sessionPost(hub: *Hub, a: Allocator, sid: []const u8, dir: []const u8, action: []const u8, data: J) Resp {
    const io = hub.io;
    if (std.mem.eql(u8, action, "interrupt")) {
        _ = hub.interrupt(sid);
        var o = JS.obj();
        JS.putBool(a, &o, "ok", true) catch {};
        return jsonResp(a, o);
    }
    if (std.mem.eql(u8, action, "title")) {
        const raw = JS.string(data, "title") orelse "";
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        const title = @import("compaction.zig").utf8Take(trimmed, 200);
        session.setTitle(io, a, dir, title) catch return errResp(a, 500, "Could not save the title.");
        var ev = JS.obj();
        JS.putStr(a, &ev, "type", "title") catch {};
        JS.putStr(a, &ev, "title", title) catch {};
        hub.addEvent(sid, JS.default(a, ev) catch "{}");
        var o = JS.obj();
        JS.put(a, &o, "state", stateFor(hub, a, dir)) catch {};
        return jsonResp(a, o);
    }
    if (std.mem.eql(u8, action, "flag")) {
        const name = JS.string(data, "name") orelse "";
        if (!std.mem.eql(u8, name, "pinned") and !std.mem.eql(u8, name, "archived")) return errResp(a, 400, "A session is pinned or archived.");
        const p = settings.settingsPath(a) catch return errResp(a, 500, "out of memory");
        var data_session = fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, "session.json" }) catch "") orelse JS.obj();
        JS.putBool(a, &data_session, name, JS.truthy(JS.get(data, "on") orelse .null)) catch {};
        fsutil.writeFile(io, a, std.fs.path.join(a, &.{ dir, "session.json" }) catch p, std.fmt.allocPrint(a, "{s}\n", .{JS.indentedAscii(a, data_session) catch "{}"}) catch "", null) catch return errResp(a, 500, "Could not save.");
        var o = JS.obj();
        JS.put(a, &o, "state", stateFor(hub, a, dir)) catch {};
        return jsonResp(a, o);
    }
    if (std.mem.eql(u8, action, "delete")) {
        suggestions_mod.cancel(io, a, dir);
        const home = env.freehandHome(a) catch return errResp(a, 500, "out of memory");
        const target = std.fs.path.join(a, &.{ home, "trash", sid }) catch return errResp(a, 500, "out of memory");
        fsutil.makePath(io, std.fs.path.dirname(target) orelse home);
        Io.Dir.cwd().rename(dir, Io.Dir.cwd(), target, io) catch return errResp(a, 500, "Could not move the session to trash.");
        var ev = JS.obj();
        JS.putStr(a, &ev, "type", "deleted") catch {};
        hub.addEvent(sid, JS.default(a, ev) catch "{}");
        var o = JS.obj();
        JS.putBool(a, &o, "ok", true) catch {};
        return jsonResp(a, o);
    }
    if (std.mem.eql(u8, action, "config")) {
        const key = JS.string(data, "key") orelse return errResp(a, 400, "Unknown setting.");
        const value = JS.get(data, "value") orelse .null;
        var key_ok = false;
        for ([_][]const u8{ "model", "reasoning_effort", "progress_updates", "next_question", "compaction" }) |k| if (std.mem.eql(u8, k, key)) {
            key_ok = true;
        };
        if (!key_ok) return errResp(a, 400, "That setting cannot be set here.");
        if (std.mem.eql(u8, key, "progress_updates") or std.mem.eql(u8, key, "next_question")) {
            if (value != .bool) return errResp(a, 400, "This setting must be true or false.");
        } else if (std.mem.eql(u8, key, "reasoning_effort")) {
            const ev = JS.strOf(value) orelse return errResp(a, 400, "The effort is one of low, medium, high, xhigh, max.");
            if (!std.mem.eql(u8, ev, "low") and !std.mem.eql(u8, ev, "medium") and !std.mem.eql(u8, ev, "high") and !std.mem.eql(u8, ev, "xhigh") and !std.mem.eql(u8, ev, "max")) return errResp(a, 400, "The effort is one of low, medium, high, xhigh, max.");
        } else if (std.mem.eql(u8, key, "model")) {
            if (value != .string or value.string.len == 0) return errResp(a, 400, "Choose a model.");
        } else if (std.mem.eql(u8, key, "compaction")) {
            if (@import("compaction.zig").validate(value)) |msg| return errResp(a, 400, msg);
        }
        const cfg_path = std.fs.path.join(a, &.{ dir, "config.json" }) catch return errResp(a, 500, "out of memory");
        var cfg = fsutil.readJson(io, a, cfg_path) orelse JS.obj();
        if (value == .null) {
            _ = cfg.object.orderedRemove(key);
        } else {
            JS.put(a, &cfg, key, value) catch {};
        }
        _ = fsutil.writeJson(io, a, cfg_path, cfg) catch return errResp(a, 500, "Could not save config.");
        suggestions_mod.cancel(io, a, dir);
        if (value == .null or std.mem.eql(u8, key, "next_question") or std.mem.eql(u8, key, "progress_updates") or std.mem.eql(u8, key, "compaction")) {
            if (value == .null) {
                var lock_g = (settings.lock(io, a) catch return errResp(a, 500, "Could not lock settings.")) orelse return errResp(a, 500, "Settings are locked.");
                defer lock_g.release();
                var cur = switch (settings.readSettings(io, a) catch return errResp(a, 500, "Could not read settings.")) {
                    .ok => |v| v,
                    .err => |m| return errResp(a, 400, m),
                };
                _ = cur.object.orderedRemove(key);
                settings.writeSettings(io, a, cur) catch return errResp(a, 500, "Could not write settings.");
            } else {
                if (settings.saveSetting(io, a, key, value) catch |e| @as(?[]const u8, @errorName(e))) |msg| return errResp(a, 400, msg);
            }
        } else if (std.mem.eql(u8, key, "model") or std.mem.eql(u8, key, "reasoning_effort")) {
            // Keep the default for new conversations in step only when this session uses the active connection.
            const cur_settings = settings.loadSettings(io, a);
            const active = JS.string(cur_settings, "active_connection") orelse "";
            const cid = JS.string(cfg, "connection_id") orelse "";
            if (active.len == 0 or std.mem.eql(u8, active, cid) or std.mem.eql(u8, cid, "current")) {
                if (settings.saveSetting(io, a, key, value) catch |e| @as(?[]const u8, @errorName(e))) |msg| return errResp(a, 400, msg);
            }
        }
        var o = JS.obj();
        JS.put(a, &o, "state", stateFor(hub, a, dir)) catch {};
        return jsonResp(a, o);
    }
    if (std.mem.eql(u8, action, "unqueue")) {
        var o = JS.obj();
        JS.put(a, &o, "state", stateFor(hub, a, dir)) catch {};
        return jsonResp(a, o);
    }
    if (std.mem.eql(u8, action, "branch")) {
        const created = session.fork(io, a, dir) catch |e| session.CreateResult{ .err = @errorName(e) };
        switch (created) {
            .ok => |d| {
                var o = JS.obj();
                JS.putStr(a, &o, "id", std.fs.path.basename(d)) catch {};
                return jsonResp(a, o);
            },
            .err => |m| return errResp(a, 500, m),
        }
    }
    if (std.mem.eql(u8, action, "rewind")) return rewindAction(hub, a, sid, dir, data);
    if (std.mem.eql(u8, action, "undo") or std.mem.eql(u8, action, "revert-files")) {
        const cfg = sessionConfig(io, a, dir) catch config.Config{ .v = JS.obj(), .a = a };
        const workdir = cfg.text("workdir") orelse hub.cwd;
        var snaps = snapshots_mod.Snapshots.create(io, a, dir, workdir);
        var o = JS.obj();
        JS.putBool(a, &o, "ok", true) catch {};
        if (std.mem.eql(u8, action, "undo")) {
            switch (snaps.undo(true)) {
                .ok => |res_opt| {
                    if (res_opt) |res| {
                        var chs = JS.arr(a);
                        for (res.changes) |c| {
                            var co = JS.obj();
                            JS.putStr(a, &co, "path", c.path) catch {};
                            JS.putStr(a, &co, "status", c.status) catch {};
                            chs.array.append(co) catch {};
                        }
                        JS.put(a, &o, "changes", chs) catch {};
                    }
                },
                .err => |m| return errResp(a, 400, m),
            }
        } else if (std.mem.eql(u8, action, "revert-files")) {
            const entries = snaps.readEntries();
            if (entries.array.items.len == 0) return errResp(a, 400, "No checkpoint to restore.");
            const commit_id = JS.string(entries.array.items[entries.array.items.len - 1], "commit") orelse "";
            var paths: std.ArrayList([]const u8) = .empty;
            defer paths.deinit(a);
            if (JS.get(data, "paths")) |ps| if (ps == .array) {
                for (ps.array.items) |p| if (p == .string) paths.append(a, p.string) catch {};
            };
            if (paths.items.len == 0) return errResp(a, 400, "Choose the files to put back.");
            switch (snaps.restorePaths(commit_id, paths.items)) {
                .ok => {},
                .err => |m| return errResp(a, 500, m),
            }
        } else {
            if (JS.string(data, "commit")) |cid| {
                switch (snaps.restoreTo(cid, false)) {
                    .ok => {},
                    .err => |m| return errResp(a, 400, m),
                }
            }
        }
        clearWorkbenchMarker(io, a, dir);
        suggestions_mod.cancel(io, a, dir);
        JS.put(a, &o, "state", stateFor(hub, a, dir)) catch {};
        return jsonResp(a, o);
    }
    if (std.mem.eql(u8, action, "context")) {
        var o = JS.obj();
        const info = session.info(io, a, dir) catch null;
        const cwd = if (info) |s| (s.cwd() orelse hub.cwd) else hub.cwd;
        const trusted = (settings.trust(io, a, cwd) orelse false) == true;
        JS.putStr(a, &o, "context", session.contextBlock(io, a, cwd, trusted) catch "") catch {};
        return jsonResp(a, o);
    }
    if (std.mem.eql(u8, action, "suggestion")) return handleSuggestion(hub, a, sid, dir, data);
    if (std.mem.eql(u8, action, "shell")) {
        var o = JS.obj();
        JS.putBool(a, &o, "ok", true) catch {};
        return jsonResp(a, o);
    }
    if (std.mem.eql(u8, action, "changes")) {
        var o = JS.obj();
        JS.put(a, &o, "files", JS.arr(a)) catch {};
        return jsonResp(a, o);
    }
    return errResp(a, 404, "Not found.");
}

/// Handles POST message specially: answer immediately, then run the turn.
fn maybeRunMessage(hub: *Hub, sid: []const u8, dir: []const u8, data: J, snaps: ?*snapshots_mod.Snapshots, commit_id: ?[]const u8) void {
    const text = std.mem.trim(u8, JS.string(data, "text") orelse "", " \t\r\n");
    if (text.len == 0) return;
    const transcript = fsutil.readJson(hub.io, std.heap.c_allocator, std.fs.path.join(std.heap.c_allocator, &.{ dir, "transcript.json" }) catch return) orelse JS.obj();
    const fresh = !(JS.get(transcript, "items") != null and JS.get(transcript, "items").? == .array and JS.get(transcript, "items").?.array.items.len > 0);
    runTurnProcess(hub, sid, dir, text, fresh, snaps, commit_id, null);
}

pub fn run(io: Io, a: Allocator, args: []const []const u8) i32 {
    var port: u16 = 0;
    var no_open = false;
    var as_json = false;
    var api_v1_flag = false;
    var a2a_flag = false;
    var webhooks_flag = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--port")) {
            i += 1;
            if (i >= args.len) {
                writeErr(io, "usage: tokencode web [--port PORT] [--no-open] [--json] [--api-v1] [--a2a] [--webhooks]\ntokencode web: error: argument --port: expected an integer\n");
                return 2;
            }
            port = std.fmt.parseInt(u16, args[i], 10) catch {
                writeErr(io, "usage: tokencode web [--port PORT] [--no-open] [--json] [--api-v1] [--a2a] [--webhooks]\ntokencode web: error: argument --port: expected an integer\n");
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--no-open")) {
            no_open = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else if (std.mem.eql(u8, arg, "--api-v1")) {
            api_v1_flag = true;
        } else if (std.mem.eql(u8, arg, "--a2a")) {
            a2a_flag = true;
        } else if (std.mem.eql(u8, arg, "--webhooks")) {
            webhooks_flag = true;
        } else if (std.mem.eql(u8, arg, "--background") or std.mem.eql(u8, arg, "--daemon")) {
            writeErr(io, std.fmt.allocPrint(a, "tokencode web: {s} (the desktop app's background server) is not supported; run `tokencode web` in a terminal.\n", .{arg}) catch "");
            return 2;
        } else {
            writeErr(io, std.fmt.allocPrint(a, "usage: tokencode web [--port PORT] [--no-open] [--json] [--api-v1] [--a2a] [--webhooks]\ntokencode web: error: unrecognized arguments: {s}\n", .{arg}) catch "");
            return 2;
        }
    }
    const cwd = std.process.currentPathAlloc(io, a) catch ".";
    const addr = Io.net.IpAddress.parseIp4("127.0.0.1", port) catch {
        writeErr(io, "Could not listen on 127.0.0.1.\n");
        return 1;
    };
    var srv = addr.listen(io, .{}) catch |e| {
        writeErr(io, std.fmt.allocPrint(a, "Could not listen on 127.0.0.1:{d} ({s}).\n", .{ port, @errorName(e) }) catch "");
        return 1;
    };
    defer srv.deinit(io);
    const actual_port = srv.socket.address.getPort();
    const token = core.randomHex(io, a, 16) catch return 1;
    const url = std.fmt.allocPrint(a, "http://127.0.0.1:{d}/?token={s}", .{ actual_port, token }) catch return 1;
    if (as_json) {
        var o = JS.obj();
        JS.putStr(a, &o, "url", url) catch {};
        JS.putStr(a, &o, "version", VERSION) catch {};
        writeOut(io, std.fmt.allocPrint(a, "{s}\n", .{JS.default(a, o) catch "{}"}) catch "");
    } else {
        writeOut(io, std.fmt.allocPrint(a, "tokencode {s} is at {s}\nIt answers this machine only, and only someone with this address. Ctrl-C stops it.\n", .{ VERSION, url }) catch "");
    }
    if (!no_open and !as_json) {
        const opener: []const u8 = if (@import("builtin").os.tag == .macos) "open" else "xdg-open";
        _ = std.process.spawn(io, .{ .argv = &.{ opener, url }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch {};
    }
    core.installSigint();
    // Keep the cwd/token alive for the server's lifetime (main's arena normally outlives this).
    workbench.started_at = core.now();
    var hub = Hub{ .io = io, .cwd = cwd, .token = token, .port = actual_port };
    hub.terminals = .{ .io = io, .a = a };
    const boot_settings = settings.loadSettings(io, a);
    hub.api_v1 = api_v1_flag or features.enabledJ(boot_settings, .api_v1);
    hub.a2a_enabled = a2a_flag or features.enabledJ(boot_settings, .a2a);
    hub.webhooks_enabled = webhooks_flag or features.enabledJ(boot_settings, .webhooks);
    hub.a2a = a2a_mod.Store.init(io, a);
    hub.a2a_tenants = a2a_mod.TenantRegistry.load(std.heap.c_allocator, boot_settings, token, env.get("TOKENCODE_A2A_TENANTS"));
    hub.webhooks = adapters.Store.init(io, a);
    const home = env.freehandHome(a) catch "/tmp";
    const web_dir = std.fs.path.join(a, &.{ home, "web" }) catch "/tmp";
    fsutil.makePath(io, web_dir);
    if (a.dupeZ(u8, web_dir)) |z| {
        defer a.free(z);
        _ = std.c.chmod(z.ptr, @intCast(0o700));
    } else |_| {}
    const journal_path = std.fs.path.join(a, &.{ web_dir, "events.jsonl" }) catch "/tmp/tokencode-events.jsonl";
    const audit_path = std.fs.path.join(a, &.{ web_dir, "audit.jsonl" }) catch "/tmp/tokencode-audit.jsonl";
    hub.journal = web_journal.EventJournal.init(io, std.heap.c_allocator, journal_path, journalRetention(boot_settings), journalMaxBytes(boot_settings));
    hub.journal.load();
    hub.audit = web_journal.AuditLog.init(io, std.heap.c_allocator, audit_path, web_journal.DEFAULT_AUDIT_ENTRIES, web_journal.DEFAULT_AUDIT_BYTES);
    hub.limiter = web_journal.RateLimiter.init(io, std.heap.c_allocator);
    var group: Io.Group = .init;
    while (!core.requested()) {
        var fds = [_]std.posix.pollfd{.{ .fd = srv.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, 200) catch 0;
        if (ready == 0) continue;
        const stream = srv.accept(io) catch continue;
        group.concurrent(io, handleConn, .{ &hub, stream }) catch {
            var s = stream;
            s.close(io);
        };
    }
    _ = group.cancel(io);
    hub.terminals.closeAll();
    return 0;
}

fn writeOut(io: Io, bytes: []const u8) void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

fn writeErr(io: Io, bytes: []const u8) void {
    Io.File.stderr().writeStreamingAll(io, bytes) catch {};
}
