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

pub const VERSION = "0.1.1";
const PAGE_CSP = "default-src 'self'; img-src 'self' data: blob: https://www.google.com https://*.gstatic.com; frame-src 'self' blob: http://localhost:* http://127.0.0.1:*; frame-ancestors 'none'";
const BODY_MAX: usize = 8 * 1024 * 1024;

const Event = struct { seq: u64, session: ?[]const u8, line: []const u8 };

const TurnInfo = struct { pid: std.posix.pid_t };
const IdemEntry = struct { status: u16, body: []const u8, content_type: []const u8 };

const Hub = struct {
    io: Io,
    cwd: []const u8,
    token: []const u8,
    port: u16,
    mutex: Io.Mutex = .init,
    events: std.ArrayList(Event) = .empty,
    next_seq: u64 = 1,
    session_seq: std.StringHashMapUnmanaged(u64) = .empty,
    turns: std.StringHashMapUnmanaged(TurnInfo) = .empty,
    terminals: terminals_mod.Manager = undefined,
    api_v1: bool = false,
    a2a_enabled: bool = false,
    webhooks_enabled: bool = false,
    idem: std.StringHashMapUnmanaged(IdemEntry) = .empty,
    a2a: a2a_mod.Store = undefined,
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
        const c_alloc = std.heap.c_allocator;
        const line_copy = c_alloc.dupe(u8, line) catch return;
        const sid_copy: ?[]const u8 = if (sid) |s| (c_alloc.dupe(u8, s) catch null) else null;
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        const seq = self.next_seq;
        self.next_seq += 1;
        self.events.append(c_alloc, .{ .seq = seq, .session = sid_copy, .line = line_copy }) catch {};
        if (sid_copy) |s| self.session_seq.put(c_alloc, s, seq) catch {};
        if (self.events.items.len > 500) {
            _ = self.events.orderedRemove(0);
        }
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
        JS.putStr(a, &o, pair[0..eq], pair[eq + 1 ..]) catch {};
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

fn allowed(hub: *Hub, a: Allocator, req: *const Request, changing: bool) bool {
    if (!ownHost(req, hub.port, a)) return false;
    if (headerOf(req, "origin")) |origin| {
        const o1 = std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{hub.port}) catch return false;
        const o2 = std.fmt.allocPrint(a, "http://localhost:{d}", .{hub.port}) catch return false;
        if (!std.mem.eql(u8, origin, o1) and !std.mem.eql(u8, origin, o2)) return false;
    }
    if (changing) {
        const ctype = headerOf(req, "content-type") orelse "";
        const base = if (std.mem.indexOfScalar(u8, ctype, ';')) |i| ctype[0..i] else ctype;
        if (!std.mem.eql(u8, std.mem.trim(u8, base, " \t"), "application/json")) return false;
    }
    var given: []const u8 = "";
    if (headerOf(req, "cookie")) |cookie| {
        const cname = cookieName(a, hub.port) catch return false;
        var it = std.mem.splitScalar(u8, cookie, ';');
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t");
            const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
            if (std.mem.eql(u8, trimmed[0..eq], cname)) given = trimmed[eq + 1 ..];
        }
    }
    if (headerOf(req, "authorization")) |auth| {
        if (std.mem.startsWith(u8, auth, "Bearer ")) given = auth["Bearer ".len..];
    }
    return constantEq(given, hub.token);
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
    JS.putBool(a, &out, "next_question", false) catch {};
    JS.putNull(a, &out, "suggestion_turn") catch {};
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
    var no_proj = JS.obj();
    JS.putNull(a, &no_proj, "path") catch {};
    JS.putStr(a, &no_proj, "name", "No project") catch {};
    JS.putBool(a, &no_proj, "missing", false) catch {};
    JS.put(a, &no_proj, "sessions", no_project_sessions) catch {};
    JS.putInt(a, &no_proj, "count", @intCast(no_project_sessions.array.items.len)) catch {};
    JS.putInt(a, &no_proj, "archived", 0) catch {};
    const settings_j = settings.loadSettings(io, a);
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
    const cfg = config.Config.defaults(a) catch config.Config{ .v = JS.obj(), .a = a };
    JS.put(a, &out, "model", JS.get(cfg.v, "model") orelse JS.str("gpt-6-astra")) catch {};
    JS.putStr(a, &out, "reasoning_effort", "high") catch {};
    JS.put(a, &out, "projects", projects) catch {};
    JS.putInt(a, &out, "projects_total", 1) catch {};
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

fn readChildLines(io: Io, a: Allocator, file: Io.File) []const u8 {
    var rbuf: [4096]u8 = undefined;
    var r = file.reader(io, &rbuf);
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(a);
    var tmp: [8192]u8 = undefined;
    while (true) {
        const n = r.interface.readSliceShort(&tmp) catch break;
        if (n == 0) break;
        all.appendSlice(a, tmp[0..n]) catch break;
    }
    return all.toOwnedSlice(a) catch "";
}

fn runTurnProcess(hub: *Hub, sid: []const u8, dir: []const u8, text: []const u8, fresh: bool, snaps: ?*snapshots_mod.Snapshots, commit_id: ?[]const u8) void {
    const io = hub.io;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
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
    const raw = readChildLines(io, a, stdout_file);
    stdout_file.close(io);
    processWait(io, &child, 5.0);
    var end_obj: J = JS.obj();
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const msg = JS.parseMaybe(a, trimmed) orelse continue;
        if (JS.get(msg, "ev")) |ev_j| {
            if (ev_j != .string) continue;
            const data = JS.get(msg, "data") orelse JS.obj();
            if (mapTurnEvent(a, ev_j.string, data)) |ev| {
                hub.addEvent(sid, JS.default(a, ev) catch "{}");
            }
        } else if (JS.get(msg, "end")) |end_v| {
            end_obj = end_v;
        }
    }
    const outcome = JS.string(end_obj, "outcome") orelse "error";
    const status = JS.string(end_obj, "status") orelse (if (std.mem.eql(u8, outcome, "cancelled")) "interrupted" else "error");
    const summary = JS.string(end_obj, "summary") orelse "";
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

fn handleConn(hub: *Hub, stream_in: Io.net.Stream) void {
    const io = hub.io;
    var stream = stream_in;
    defer stream.close(io);
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Read the request head.
    var rbuf: [4096]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var head_buf: std.ArrayList(u8) = .empty;
    defer head_buf.deinit(a);
    while (head_buf.items.len < 32 * 1024) {
        const b = r.interface.takeByte() catch break;
        head_buf.append(a, b) catch break;
        if (head_buf.items.len >= 4 and std.mem.eql(u8, head_buf.items[head_buf.items.len - 4 ..], "\r\n\r\n")) break;
    }
    const head = head_buf.items;
    if (head.len < 4) return;
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return;
    const first = head[0..line_end];
    var parts_it = std.mem.splitScalar(u8, first, ' ');
    const method = parts_it.next() orelse return;
    const target = parts_it.next() orelse return;
    const qm = std.mem.indexOfScalar(u8, target, '?');
    const path = if (qm) |i| target[0..i] else target;
    const query = if (qm) |i| target[i + 1 ..] else "";
    var content_length: usize = 0;
    {
        var it = std.mem.splitSequence(u8, head, "\r\n");
        _ = it.next();
        while (it.next()) |line| {
            if (line.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                content_length = std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \t"), 10) catch 0;
            }
        }
    }
    if (content_length > BODY_MAX) {
        _ = respondJson(&stream, io, a, errResp(a, 413, "The request is too large."));
        return;
    }
    var body_buf: std.ArrayList(u8) = .empty;
    defer body_buf.deinit(a);
    var left = content_length;
    var tmp: [8192]u8 = undefined;
    while (left > 0) {
        const want = @min(left, tmp.len);
        const n = r.interface.readSliceShort(tmp[0..want]) catch break;
        if (n == 0) break;
        body_buf.appendSlice(a, tmp[0..n]) catch break;
        left -= n;
    }
    const req = Request{ .method = method, .target = target, .path = path, .query = query, .head = head, .body = body_buf.items };

    // Static UI and token bootstrap.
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
        if (!allowed(hub, a, &req, false)) {
            _ = writeResp(&stream, io, a, .{ .status = 403, .body = "Open TokenCode with the address `tokencode web` printed; this one carries no sign-in.\n", .content_type = "text/plain; charset=utf-8" });
            return;
        }
        // A2A Agent Card (only when the adapter is enabled).
        if (hub.a2a_enabled and (std.mem.eql(u8, path, "/.well-known/agent-card.json") or std.mem.eql(u8, path, "/api/v1/a2a/card"))) {
            const base_url = std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{hub.port}) catch return;
            const card = a2a_mod.agentCard(a, base_url) catch return;
            _ = writeResp(&stream, io, a, .{ .status = 200, .body = JS.unicode(a, card) catch "{}", .content_type = "application/json; charset=utf-8", .cache_control = "no-store" });
            return;
        }
        // Versioned resumable SSE stream (opt-in API v1).
        {
            const path_parts = splitPath(a, path) catch &.{};
            if (path_parts.len == 5 and std.mem.eql(u8, path_parts[0], "api") and std.mem.eql(u8, path_parts[1], "v1") and std.mem.eql(u8, path_parts[2], "sessions") and std.mem.eql(u8, path_parts[4], "events")) {
                if (!hub.api_v1) {
                    _ = respondJson(&stream, io, a, errResp(a, 404, "API v1 is disabled."));
                    return;
                }
                const sid = path_parts[3];
                const dir = sessionDir(hub, a, sid) orelse {
                    _ = respondJson(&stream, io, a, errResp(a, 404, "No such session."));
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
                streamEventsV1(hub, &stream, a, sid, dir, after, wait_ms);
                return;
            }
        }
        if (std.mem.startsWith(u8, path, "/api/v1/")) {
            if (!hub.api_v1) {
                _ = respondJson(&stream, io, a, errResp(a, 404, "API v1 is disabled."));
                return;
            }
            const vparts = splitPath(a, path) catch &.{};
            const vresp = apiV1Get(hub, a, &req, vparts);
            _ = respondJson(&stream, io, a, vresp);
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
        // Events stream.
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
    if (std.mem.eql(u8, method, "POST")) {
        if (!allowed(hub, a, &req, true)) {
            _ = respondJson(&stream, io, a, errResp(a, 403, "This request did not come from TokenCode's own page."));
            return;
        }
        const trimmed = std.mem.trim(u8, req.body, " \t\r\n");
        const data: J = if (trimmed.len == 0) JS.obj() else blk: {
            const parsed = JS.parseMaybe(a, trimmed) orelse {
                _ = respondJson(&stream, io, a, errResp(a, 400, "The request body is not JSON."));
                return;
            };
            if (parsed != .object) {
                _ = respondJson(&stream, io, a, errResp(a, 400, "The request body must be a JSON object."));
                return;
            }
            break :blk parsed;
        };
        const parts = splitPath(a, path) catch &.{};
        // A2A JSON-RPC adapter endpoint.
        if (std.mem.eql(u8, path, "/a2a") or std.mem.eql(u8, path, "/api/v1/a2a")) {
            if (!hub.a2a_enabled) {
                _ = respondJson(&stream, io, a, errResp(a, 404, "A2A adapter is disabled."));
                return;
            }
            handleA2A(hub, &stream, a, &req, data);
            return;
        }
        // Signed team webhook adapter.
        if (std.mem.eql(u8, path, "/api/v1/webhooks/team")) {
            if (!hub.api_v1 or !hub.webhooks_enabled) {
                _ = respondJson(&stream, io, a, errResp(a, 404, "Webhook adapter is disabled."));
                return;
            }
            const wr = handleWebhook(hub, a, &req, data);
            _ = respondJson(&stream, io, a, wr);
            return;
        }
        // API v1 message/turn endpoint accepts an idempotency key and streams t=
        // progress through the v1 SSE stream after returning 202.
        {
            const vp = splitPath(a, path) catch &.{};
            const is_msg = vp.len == 5 and std.mem.eql(u8, vp[0], "api") and std.mem.eql(u8, vp[1], "v1") and std.mem.eql(u8, vp[2], "sessions") and (std.mem.eql(u8, vp[4], "messages") or std.mem.eql(u8, vp[4], "turns"));
            if (is_msg) {
                if (!hub.api_v1) {
                    _ = respondJson(&stream, io, a, errResp(a, 404, "API v1 is disabled."));
                    return;
                }
                const sid = vp[3];
                const dir = sessionDir(hub, a, sid) orelse {
                    _ = respondJson(&stream, io, a, errResp(a, 404, "No such session."));
                    return;
                };
                const idem_key = headerOf(&req, "idempotency-key") orelse JS.string(data, "idempotency_key") orelse "";
                if (idem_key.len > 200) {
                    _ = respondJson(&stream, io, a, errResp(a, 400, "Idempotency key is too long."));
                    return;
                }
                if (idem_key.len > 0) {
                    if (hub.idemGet(idem_key)) |ent| {
                        _ = respondJson(&stream, io, a, .{ .status = ent.status, .body = ent.body, .content_type = ent.content_type });
                        return;
                    }
                }
                const text = std.mem.trim(u8, JS.string(data, "text") orelse "", " \t\r\n");
                if (text.len == 0) {
                    _ = respondJson(&stream, io, a, errResp(a, 400, "The message is empty."));
                    return;
                }
                if (hub.busy(sid)) {
                    _ = respondJson(&stream, io, a, errResp(a, 409, "Session is busy with another turn."));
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
                io.sleep(.fromMilliseconds(10), .awake) catch {};
                maybeRunMessage(hub, sid, dir, data, null, null);
                return;
            }
            if (vp.len >= 3 and std.mem.eql(u8, vp[0], "api") and std.mem.eql(u8, vp[1], "v1")) {
                if (!hub.api_v1) {
                    _ = respondJson(&stream, io, a, errResp(a, 404, "API v1 is disabled."));
                    return;
                }
                const idem_key = headerOf(&req, "idempotency-key") orelse JS.string(data, "idempotency_key") orelse "";
                if (idem_key.len > 0 and idem_key.len <= 200) {
                    if (hub.idemGet(idem_key)) |ent| {
                        _ = respondJson(&stream, io, a, .{ .status = ent.status, .body = ent.body, .content_type = ent.content_type });
                        return;
                    }
                }
                const r_v1 = apiV1Post(hub, a, &req, vp, data);
                if (idem_key.len > 0 and idem_key.len <= 200 and r_v1.status >= 200 and r_v1.status < 300) hub.idemPut(idem_key, r_v1);
                _ = respondJson(&stream, io, a, r_v1);
                return;
            }
        }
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
            var started = JS.obj();
            JS.putStr(a, &started, "result", "started") catch {};
            _ = respondJson(&stream, io, a, jsonResp(a, started));
            // Give the response bytes a moment to reach the browser before this task blocks on the turn.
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
        for (hub.events.items) |ev| {
            if (ev.seq <= last_seq) continue;
            if (ev.session != null and !std.mem.eql(u8, ev.session.?, sid)) continue;
            batch.append(a, ev) catch {};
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
    last_sid = hub.session_seq.get(sid) orelse 0;
    for (hub.events.items) |ev| {
        if (ev.session) |es| if (std.mem.eql(u8, es, sid)) {
            if (!has_oldest or ev.seq < oldest_sid) {
                oldest_sid = ev.seq;
                has_oldest = true;
            }
        };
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
        sid_last = hub.session_seq.get(sid) orelse last_sid;
        for (hub.events.items) |ev| {
            if (ev.seq <= last) continue;
            if (ev.session) |es| {
                if (!std.mem.eql(u8, es, sid)) continue;
            } else continue;
            batch.append(a, ev) catch {};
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

fn apiV1Get(hub: *Hub, a: Allocator, req: *const Request, parts: []const []const u8) Resp {
    const io = hub.io;
    const query = queryToObj(a, req.query);
    if (parts.len == 3 and std.mem.eql(u8, parts[2], "health")) return v1WrapResult(a, healthJ(hub, a));
    if (parts.len == 3 and std.mem.eql(u8, parts[2], "permissions")) return v1WrapResult(a, permissions.diagnosticsJ(io, a, permissions.globalConfigView(a, settings.loadSettings(io, a)), "default", .{}));
    if (parts.len == 3 and std.mem.eql(u8, parts[2], "approvals")) {
        var p = JS.obj();
        if (JS.string(query, "session")) |v| JS.putStr(a, &p, "session", v) catch {};
        if (JS.string(query, "status")) |v| JS.putStr(a, &p, "status", v) catch {};
        return v1Call(hub, a, "approval.list", p);
    }
    if (parts.len == 4 and std.mem.eql(u8, parts[2], "approvals")) {
        var p = JS.obj();
        JS.putStr(a, &p, "id", parts[3]) catch {};
        return v1Call(hub, a, "approval.get", p);
    }
    if (parts.len == 3 and std.mem.eql(u8, parts[2], "capabilities")) return v1Call(hub, a, "capabilities", JS.obj());
    if (parts.len == 3 and std.mem.eql(u8, parts[2], "sessions")) {
        var p = JS.obj();
        if (JS.string(query, "limit")) |v| JS.putStr(a, &p, "limit", v) catch {};
        if (JS.string(query, "cursor")) |v| JS.putStr(a, &p, "cursor", v) catch {};
        return v1Call(hub, a, "session.list", p);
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
        runTurnProcess(hub, std.fs.path.basename(dir), dir, text, true, null, null);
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
    _ = writeResp(stream, hub.io, a, .{ .status = 200, .body = JS.unicode(a, body) catch "{}", .content_type = "application/json; charset=utf-8", .cache_control = "no-store" });
}

fn writeA2aSseEvent(stream: *Io.net.Stream, io: Io, a: Allocator, payload: J) bool {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    out.appendSlice(a, "data: ") catch return false;
    out.appendSlice(a, JS.compact(a, payload) catch "{}") catch return false;
    out.appendSlice(a, "\n\n") catch return false;
    return writeAll(stream, io, out.items);
}

fn handleA2A(hub: *Hub, stream: *Io.net.Stream, a: Allocator, req: *const Request, data: J) void {
    _ = req;
    const io = hub.io;
    const id_j: J = JS.get(data, "id") orelse .null;
    if (!std.mem.eql(u8, JS.string(data, "jsonrpc") orelse "", "2.0")) {
        writeJsonResp(stream, hub, a, a2aErrorJ(a, id_j, -32600, "jsonrpc must be \"2.0\""));
        return;
    }
    const method = JS.string(data, "method") orelse {
        writeJsonResp(stream, hub, a, a2aErrorJ(a, id_j, -32600, "missing method"));
        return;
    };
    const params = JS.get(data, "params") orelse JS.obj();
    const owner = core.sha256Hex(a, hub.token) catch "local-owner";
    if (std.mem.eql(u8, method, "message/send") or std.mem.eql(u8, method, "message/stream")) {
        const ex = switch (a2a_mod.extractMessage(a, params)) {
            .ok => |v| v,
            .err => |m| {
                writeJsonResp(stream, hub, a, a2aErrorJ(a, id_j, -32602, m));
                return;
            },
        };
        const st = settings.loadSettings(io, a);
        const cwd = if (JS.string(st, "a2a_workspace")) |w| (if (std.fs.path.isAbsolute(w) and fsutil.isDir(io, w)) w else hub.cwd) else hub.cwd;
        const created = session.create(io, a, cwd, false, JS.obj(), false) catch |e| {
            writeJsonResp(stream, hub, a, a2aErrorJ(a, id_j, -32603, @errorName(e)));
            return;
        };
        const dir = switch (created) {
            .ok => |d| d,
            .err => |m| {
                writeJsonResp(stream, hub, a, a2aErrorJ(a, id_j, -32000, m));
                return;
            },
        };
        const sid = std.fs.path.basename(dir);
        const task = hub.a2a.create(owner, sid, ex.text, ex.context_id) orelse {
            writeJsonResp(stream, hub, a, a2aErrorJ(a, id_j, -32000, "task store is full or unavailable"));
            return;
        };
        _ = hub.a2a.update(task.id, .working, "", null);
        const is_stream = std.mem.eql(u8, method, "message/stream");
        if (is_stream) {
            if (!sendSseHead(stream, io, a)) return;
            _ = writeA2aSseEvent(stream, io, a, a2aResultJ(a, id_j, a2a_mod.taskJ(a, task)));
        }
        runTurnProcess(hub, sid, dir, ex.text, true, null, null);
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
        const final_task = if (hub.a2a.findOwned(task.id, owner)) |t| a2a_mod.taskJ(a, t) else a2a_mod.taskJ(a, task);
        const resp = a2aResultJ(a, id_j, final_task);
        if (is_stream) {
            _ = writeA2aSseEvent(stream, io, a, resp);
        } else writeJsonResp(stream, hub, a, resp);
        return;
    }
    if (std.mem.eql(u8, method, "tasks/get") or std.mem.eql(u8, method, "tasks/subscribe") or std.mem.eql(u8, method, "tasks/resubscribe")) {
        const id = JS.string(params, "id") orelse {
            writeJsonResp(stream, hub, a, a2aErrorJ(a, id_j, -32602, "tasks/get needs id"));
            return;
        };
        const tj = hub.a2a.getJ(a, id, owner) orelse {
            writeJsonResp(stream, hub, a, a2aErrorJ(a, id_j, -32001, "task not found"));
            return;
        };
        writeJsonResp(stream, hub, a, a2aResultJ(a, id_j, tj));
        return;
    }
    if (std.mem.eql(u8, method, "tasks/cancel")) {
        const id = JS.string(params, "id") orelse {
            writeJsonResp(stream, hub, a, a2aErrorJ(a, id_j, -32602, "tasks/cancel needs id"));
            return;
        };
        const task = hub.a2a.findOwned(id, owner) orelse {
            writeJsonResp(stream, hub, a, a2aErrorJ(a, id_j, -32001, "task not found"));
            return;
        };
        if (task.state.terminal()) {
            writeJsonResp(stream, hub, a, a2aErrorJ(a, id_j, -32001, "task is already terminal"));
            return;
        }
        if (task.session_id.len != 0) _ = hub.interrupt(task.session_id);
        _ = hub.a2a.cancel(a, id, owner);
        const tj = hub.a2a.getJ(a, id, owner) orelse a2a_mod.taskJ(a, task);
        writeJsonResp(stream, hub, a, a2aResultJ(a, id_j, tj));
        return;
    }
    writeJsonResp(stream, hub, a, a2aErrorJ(a, id_j, -32601, "method not found"));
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
        JS.putBool(a, &o, "busy", false) catch {};
        JS.putInt(a, &o, "pid", @intCast(std.c.getpid())) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "state")) {
        return jsonResp(a, overview(hub, a, JS.string(query, "cwd") orelse ""));
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "files")) {
        const cwd = JS.string(query, "cwd") orelse hub.cwd;
        var items = JS.arr(a);
        const d0 = Io.Dir.cwd().openDir(io, cwd, .{ .iterate = true }) catch {
            var o = JS.obj();
            JS.put(a, &o, "files", items) catch {};
            return jsonResp(a, o);
        };
        var d = d0;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |entry| {
            if (items.array.items.len >= 2000) break;
            if (std.mem.eql(u8, entry.name, ".git")) continue;
            var o = JS.obj();
            JS.putStr(a, &o, "name", entry.name) catch {};
            JS.putBool(a, &o, "directory", entry.kind == .directory) catch {};
            items.array.append(o) catch {};
        }
        var o = JS.obj();
        JS.put(a, &o, "files", items) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "models")) {
        var models = JS.arr(a);
        for ([_][]const u8{ "gpt-6-astra", "gpt-6-sol", "gpt-6-luna", "claude-opus-5-5", "claude-sonnet-5" }) |m| models.array.append(JS.str(m)) catch {};
        var o = JS.obj();
        JS.put(a, &o, "models", models) catch {};
        JS.putStr(a, &o, "current", "gpt-6-astra") catch {};
        return jsonResp(a, o);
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
        JS.putBool(a, &o, "ready", true) catch {};
        JS.put(a, &o, "connections", JS.arr(a)) catch {};
        JS.put(a, &o, "active_connection", JS.get(settings_j, "active_connection") orelse .null) catch {};
        JS.putStr(a, &o, "path", settings.settingsPath(a) catch "") catch {};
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
        var o = JS.obj();
        JS.put(a, &o, "hits", JS.arr(a)) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "search")) {
        var o = JS.obj();
        JS.put(a, &o, "hits", JS.arr(a)) catch {};
        JS.put(a, &o, "projects", JS.arr(a)) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 3 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "workbench") and std.mem.eql(u8, parts[2], "bootstrap.js")) {
        return .{ .status = 200, .content_type = "text/javascript; charset=utf-8", .body = "window.freehandSavedState={};" };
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
        const cwd = JS.string(query, "cwd") orelse hub.cwd;
        var sdir: ?[]const u8 = null;
        if (JS.string(query, "session")) |sid| sdir = sessionDir(hub, a, sid);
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
            const workdir = cfg.text("workdir") orelse hub.cwd;
            var snaps = snapshots_mod.Snapshots.create(io, a, dir, workdir);
            const entries = snaps.readEntries();
            var commit_id: []const u8 = JS.string(query, "commit") orelse "";
            if (commit_id.len == 0) {
                if (entries.array.items.len > 0) commit_id = JS.string(entries.array.items[entries.array.items.len - 1], "commit") orelse "";
            }
            if (commit_id.len == 0) {
                var o = JS.obj();
                JS.putStr(a, &o, "commit", "") catch {};
                JS.put(a, &o, "files", JS.arr(a)) catch {};
                JS.putStr(a, &o, "patch", "") catch {};
                JS.putBool(a, &o, "cut", false) catch {};
                return jsonResp(a, o);
            }
            const to_opt = JS.string(query, "to");
            switch (snaps.diff(commit_id, to_opt, 400000, "")) {
                .ok => |d| {
                    var o = JS.obj();
                    JS.putStr(a, &o, "commit", commit_id) catch {};
                    JS.putStr(a, &o, "to", d.to) catch {};
                    JS.put(a, &o, "files", d.files) catch {};
                    JS.putStr(a, &o, "patch", d.patch) catch {};
                    JS.putBool(a, &o, "cut", d.cut) catch {};
                    return jsonResp(a, o);
                },
                .err => |m| return errResp(a, 500, m),
            }
        }
        if (std.mem.eql(u8, which, "file-info") or std.mem.eql(u8, which, "file-preview")) {
            const info = session.info(io, a, dir) catch null;
            const cwd = if (info) |s| (s.cwd() orelse hub.cwd) else hub.cwd;
            switch (workbench.readFilePreview(io, a, cwd, JS.string(query, "path") orelse "")) {
                .ok => |v| return jsonResp(a, v),
                .err => |f| return errResp(a, f.status, f.message),
            }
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
        const allowed_keys = [_][]const u8{ "web_theme", "show_thinking", "progress_updates", "next_question" };
        var ok_key = false;
        for (allowed_keys) |k| if (std.mem.eql(u8, k, key)) {
            ok_key = true;
        };
        if (!ok_key) return errResp(a, 400, "That setting cannot be set here.");
        const value = JS.get(data, "value") orelse .null;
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
        const cwd = JS.string(data, "cwd") orelse hub.cwd;
        const created = session.create(io, a, cwd, true, JS.obj(), true) catch |e| session.CreateResult{ .err = @errorName(e) };
        switch (created) {
            .ok => |d| {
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
        const cwd = JS.string(data, "cwd") orelse hub.cwd;
        var sdir: ?[]const u8 = null;
        if (JS.string(data, "session")) |sid| sdir = sessionDir(hub, a, sid);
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
        var o = JS.obj();
        JS.put(a, &o, "icons", JS.obj()) catch {};
        return jsonResp(a, o);
    }
    if (parts.len == 2 and std.mem.eql(u8, parts[0], "api") and std.mem.eql(u8, parts[1], "projects")) {
        return jsonResp(a, JS.obj());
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
        const cfg_path = std.fs.path.join(a, &.{ dir, "config.json" }) catch return errResp(a, 500, "out of memory");
        var cfg = fsutil.readJson(io, a, cfg_path) orelse JS.obj();
        const value = JS.get(data, "value") orelse .null;
        if (value == .null) {
            _ = cfg.object.orderedRemove(key);
        } else {
            JS.put(a, &cfg, key, value) catch {};
        }
        _ = fsutil.writeJson(io, a, cfg_path, cfg) catch return errResp(a, 500, "Could not save config.");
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
    if (std.mem.eql(u8, action, "undo") or std.mem.eql(u8, action, "rewind") or std.mem.eql(u8, action, "revert-files")) {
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
    if (std.mem.eql(u8, action, "suggestion")) {
        var o = JS.obj();
        JS.putStr(a, &o, "status", "disabled") catch {};
        JS.putStr(a, &o, "text", "") catch {};
        return jsonResp(a, o);
    }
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
    runTurnProcess(hub, sid, dir, text, fresh, snaps, commit_id);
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
    var hub = Hub{ .io = io, .cwd = cwd, .token = token, .port = actual_port };
    hub.terminals = .{ .io = io, .a = a };
    const boot_settings = settings.loadSettings(io, a);
    hub.api_v1 = api_v1_flag or features.enabledJ(boot_settings, .api_v1);
    hub.a2a_enabled = a2a_flag or features.enabledJ(boot_settings, .a2a);
    hub.webhooks_enabled = webhooks_flag or features.enabledJ(boot_settings, .webhooks);
    hub.a2a = a2a_mod.Store.init(io, a);
    hub.webhooks = adapters.Store.init(io, a);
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
