//! Phase 10C A2A adapter primitives (pinned contract 0.3.0). Local single-user TokenCode token is
//! the auth boundary; task store still enforces per-owner isolation so future multi-tenant
//! adapters cannot cross-read tasks.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const core = @import("core.zig");

pub const A2A_PROTOCOL_VERSION = "0.3.0";
pub const MAX_TEXT: usize = 100_000;
pub const MAX_TASKS: usize = 500;

pub const State = enum {
    submitted,
    working,
    input_required,
    completed,
    canceled,
    failed,

    pub fn wire(self: State) []const u8 {
        return switch (self) {
            .input_required => "input-required",
            else => @tagName(self),
        };
    }

    pub fn terminal(self: State) bool {
        return self == .completed or self == .canceled or self == .failed;
    }
};

pub const Task = struct {
    id: []const u8,
    context_id: []const u8,
    owner: []const u8,
    session_id: []const u8,
    state: State = .submitted,
    text: []const u8 = "",
    summary: []const u8 = "",
    error_text: ?[]const u8 = null,
    created: f64 = 0,
    updated: f64 = 0,
};

pub fn agentCard(a: Allocator, base_url: []const u8) !J {
    var o = JS.obj();
    try JS.putStr(a, &o, "name", "tokencode");
    try JS.putStr(a, &o, "description", "Local TokenCode coding agent exposed through the experimental A2A adapter.");
    try JS.putStr(a, &o, "url", try std.fmt.allocPrint(a, "{s}/a2a", .{base_url}));
    try JS.putStr(a, &o, "protocolVersion", A2A_PROTOCOL_VERSION);
    try JS.putStr(a, &o, "version", "0.1.1");
    var provider = JS.obj();
    try JS.putStr(a, &provider, "organization", "TokenCode");
    try JS.putStr(a, &provider, "url", base_url);
    try JS.put(a, &o, "provider", provider);
    var caps = JS.obj();
    try JS.putBool(a, &caps, "streaming", true);
    try JS.putBool(a, &caps, "pushNotifications", false);
    try JS.putBool(a, &caps, "stateTransitionHistory", false);
    try JS.put(a, &o, "capabilities", caps);
    var in_modes = JS.arr(a);
    try in_modes.array.append(JS.str("text/plain"));
    try JS.put(a, &o, "defaultInputModes", in_modes);
    var out_modes = JS.arr(a);
    try out_modes.array.append(JS.str("text/plain"));
    try JS.put(a, &o, "defaultOutputModes", out_modes);
    var skills = JS.arr(a);
    var skill = JS.obj();
    try JS.putStr(a, &skill, "id", "coding");
    try JS.putStr(a, &skill, "name", "Coding agent");
    try JS.putStr(a, &skill, "description", "Run a bounded coding-agent turn in a fresh local session.");
    var tags = JS.arr(a);
    try tags.array.append(JS.str("coding"));
    try tags.array.append(JS.str("shell"));
    try JS.put(a, &skill, "tags", tags);
    try skills.array.append(skill);
    try JS.put(a, &o, "skills", skills);
    return o;
}

pub const Extracted = struct {
    text: []const u8,
    context_id: ?[]const u8 = null,
    message_id: ?[]const u8 = null,
};

pub const ExtractResult = union(enum) { ok: Extracted, err: []const u8 };

pub fn extractMessage(a: Allocator, params: J) ExtractResult {
    if (params != .object) return .{ .err = "params must be an object" };
    const msg = JS.get(params, "message") orelse return .{ .err = "message/send needs a message object" };
    if (msg != .object) return .{ .err = "message must be an object" };
    if (JS.string(msg, "role")) |role| {
        if (!std.mem.eql(u8, role, "user")) return .{ .err = "message role must be user" };
    }
    if (JS.string(msg, "contextId")) |v| if (v.len > 128) return .{ .err = "contextId is too long" };
    if (JS.string(msg, "messageId")) |v| if (v.len > 128) return .{ .err = "messageId is too long" };
    const parts = JS.get(msg, "parts") orelse return .{ .err = "message needs parts" };
    if (parts != .array or parts.array.items.len == 0 or parts.array.items.len > 64) return .{ .err = "message parts must be a non-empty array of at most 64 parts" };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for (parts.array.items) |p| {
        if (p != .object) return .{ .err = "each part must be an object" };
        const typ = JS.string(p, "type") orelse return .{ .err = "part is missing type" };
        if (!std.mem.eql(u8, typ, "text")) return .{ .err = "only text parts are supported by this adapter" };
        const text = JS.string(p, "text") orelse return .{ .err = "text part needs text" };
        if (out.items.len + text.len > MAX_TEXT) return .{ .err = "message text is too large" };
        if (out.items.len > 0) out.appendSlice(a, "\n") catch return .{ .err = "out of memory" };
        out.appendSlice(a, text) catch return .{ .err = "out of memory" };
    }
    if (std.mem.trim(u8, out.items, " \t\r\n").len == 0) return .{ .err = "message text is empty" };
    return .{ .ok = .{
        .text = out.toOwnedSlice(a) catch return .{ .err = "out of memory" },
        .context_id = if (JS.string(msg, "contextId")) |v| (if (v.len > 0) v else null) else null,
        .message_id = if (JS.string(msg, "messageId")) |v| (if (v.len > 0) v else null) else null,
    } };
}

pub fn taskJ(a: Allocator, t: *const Task) J {
    var o = JS.obj();
    JS.putStr(a, &o, "id", t.id) catch {};
    JS.putStr(a, &o, "contextId", t.context_id) catch {};
    JS.putStr(a, &o, "kind", "task") catch {};
    var st = JS.obj();
    JS.putStr(a, &st, "state", t.state.wire()) catch {};
    JS.putStr(a, &st, "timestamp", core.isoUtc(a, t.updated) catch "") catch {};
    if (t.summary.len != 0 or t.error_text != null) {
        var m = JS.obj();
        JS.putStr(a, &m, "role", "agent") catch {};
        JS.putStr(a, &m, "messageId", std.fmt.allocPrint(a, "msg-{s}", .{t.id}) catch "msg") catch {};
        var ps = JS.arr(a);
        var part = JS.obj();
        JS.putStr(a, &part, "type", "text") catch {};
        JS.putStr(a, &part, "text", if (t.error_text) |e| e else t.summary) catch {};
        ps.array.append(part) catch {};
        JS.put(a, &m, "parts", ps) catch {};
        JS.put(a, &st, "message", m) catch {};
    }
    JS.put(a, &o, "status", st) catch {};
    var arts = JS.arr(a);
    if (t.summary.len != 0) {
        var art = JS.obj();
        JS.putStr(a, &art, "artifactId", std.fmt.allocPrint(a, "artifact-{s}", .{t.id}) catch "artifact") catch {};
        JS.putStr(a, &art, "name", "result") catch {};
        var ps = JS.arr(a);
        var part = JS.obj();
        JS.putStr(a, &part, "type", "text") catch {};
        JS.putStr(a, &part, "text", t.summary) catch {};
        ps.array.append(part) catch {};
        JS.put(a, &art, "parts", ps) catch {};
        arts.array.append(art) catch {};
    }
    JS.put(a, &o, "artifacts", arts) catch {};
    var meta = JS.obj();
    JS.putBool(a, &meta, "session_created", t.session_id.len != 0) catch {};
    JS.put(a, &o, "metadata", meta) catch {};
    return o;
}

pub const Store = struct {
    io: Io,
    a: Allocator,
    mutex: Io.Mutex = .init,
    tasks: std.StringHashMapUnmanaged(*Task) = .empty,
    next_seq: u64 = 1,
    max_tasks: usize = MAX_TASKS,

    pub fn init(io: Io, a: Allocator) Store {
        return .{ .io = io, .a = a };
    }

    fn pruneLocked(self: *Store) void {
        if (self.tasks.count() < self.max_tasks) return;
        var oldest: ?*Task = null;
        var it = self.tasks.valueIterator();
        while (it.next()) |tp| {
            const t = tp.*;
            if (!t.state.terminal()) continue;
            if (oldest == null or t.created < oldest.?.created) oldest = t;
        }
        if (oldest) |t| _ = self.tasks.remove(t.id);
    }

    pub fn create(self: *Store, owner: []const u8, session_id: []const u8, text: []const u8, context_in: ?[]const u8) ?*Task {
        self.mutex.lock(self.io) catch return null;
        defer self.mutex.unlock(self.io);
        self.pruneLocked();
        if (self.tasks.count() >= self.max_tasks) return null;
        const id = std.fmt.allocPrint(self.a, "task-{s}", .{core.randomHex(self.io, self.a, 6) catch "000000"}) catch return null;
        const ctx = if (context_in) |c| (self.a.dupe(u8, c) catch return null) else (std.fmt.allocPrint(self.a, "ctx-{s}", .{core.randomHex(self.io, self.a, 6) catch "000000"}) catch return null);
        const t = self.a.create(Task) catch return null;
        t.* = .{
            .id = id,
            .context_id = ctx,
            .owner = self.a.dupe(u8, owner) catch return null,
            .session_id = self.a.dupe(u8, session_id) catch return null,
            .state = .submitted,
            .text = self.a.dupe(u8, text) catch return null,
            .created = core.now(),
            .updated = core.now(),
        };
        self.tasks.put(self.a, t.id, t) catch return null;
        return t;
    }

    pub fn findOwned(self: *Store, id: []const u8, owner: []const u8) ?*Task {
        self.mutex.lock(self.io) catch return null;
        defer self.mutex.unlock(self.io);
        const t = self.tasks.get(id) orelse return null;
        if (!std.mem.eql(u8, t.owner, owner)) return null;
        return t;
    }

    pub fn getJ(self: *Store, a: Allocator, id: []const u8, owner: []const u8) ?J {
        self.mutex.lock(self.io) catch return null;
        defer self.mutex.unlock(self.io);
        const t = self.tasks.get(id) orelse return null;
        if (!std.mem.eql(u8, t.owner, owner)) return null;
        return taskJ(a, t);
    }

    pub fn sessionFor(self: *Store, id: []const u8, owner: []const u8) ?[]const u8 {
        self.mutex.lock(self.io) catch return null;
        defer self.mutex.unlock(self.io);
        const t = self.tasks.get(id) orelse return null;
        if (!std.mem.eql(u8, t.owner, owner)) return null;
        return t.session_id;
    }

    pub fn update(self: *Store, id: []const u8, state: State, summary: []const u8, error_text: ?[]const u8) bool {
        self.mutex.lock(self.io) catch return false;
        defer self.mutex.unlock(self.io);
        const t = self.tasks.get(id) orelse return false;
        if (t.state.terminal()) return false;
        t.state = state;
        t.updated = core.now();
        if (summary.len != 0) t.summary = self.a.dupe(u8, summary) catch t.summary;
        if (error_text) |e| t.error_text = self.a.dupe(u8, e) catch e;
        return true;
    }

    pub fn cancel(self: *Store, a: Allocator, id: []const u8, owner: []const u8) union(enum) { ok: J, err: []const u8 } {
        self.mutex.lock(self.io) catch return .{ .err = "task store busy" };
        defer self.mutex.unlock(self.io);
        const t = self.tasks.get(id) orelse return .{ .err = "task not found" };
        if (!std.mem.eql(u8, t.owner, owner)) return .{ .err = "task not found" };
        if (t.state.terminal()) return .{ .err = "task is already terminal and cannot be canceled" };
        t.state = .canceled;
        t.updated = core.now();
        t.summary = "canceled";
        return .{ .ok = taskJ(a, t) };
    }
};

test "A2A card hides auth/paths, message validation rejects unsafe parts, store isolates owners" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const card = try agentCard(a, "http://127.0.0.1:1234");
    const card_s = try JS.default(a, card);
    try std.testing.expect(std.mem.indexOf(u8, card_s, "Bearer") == null and std.mem.indexOf(u8, card_s, "secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, card_s, "/home/") == null);
    try std.testing.expectEqualStrings(A2A_PROTOCOL_VERSION, JS.string(card, "protocolVersion").?);
    const okp = try JS.parse(a, "{\"message\":{\"role\":\"user\",\"parts\":[{\"type\":\"text\",\"text\":\"hello\"}]}}");
    const ex = switch (extractMessage(a, okp)) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("hello", ex.text);
    const badp = try JS.parse(a, "{\"message\":{\"role\":\"user\",\"parts\":[{\"type\":\"file\",\"file\":{\"uri\":\"file:///etc/passwd\"}}]}}");
    try std.testing.expect(extractMessage(a, badp) == .err);
    var store = Store.init(io, a);
    const t = store.create("tenant-a", "sess-1", "hi", null).?;
    try std.testing.expect(store.getJ(a, t.id, "tenant-b") == null);
    try std.testing.expect(store.getJ(a, t.id, "tenant-a") != null);
    try std.testing.expect(store.cancel(a, t.id, "tenant-b") == .err);
    const cj = switch (store.cancel(a, t.id, "tenant-a")) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("canceled", JS.string(JS.get(cj, "status").?, "state").?);
}
