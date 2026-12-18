//! Phase 10C A2A adapter primitives (pinned contract 0.3.0). The local web token plus optional
//! per-tenant bearer tokens authenticate callers; the task store enforces owner isolation and
//! per-tenant quotas. Message/stream emits incremental status/artifact updates and tasks/resubscribe
//! replays from a bounded per-task event log. Push notifications are explicitly unsupported.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const core = @import("core.zig");
const env = @import("env.zig");
const fsutil = @import("fsutil.zig");

pub const A2A_PROTOCOL_VERSION = "0.3.0";
pub const MAX_TEXT: usize = 100_000;
pub const MAX_TASKS: usize = 500;
pub const MAX_TASK_EVENTS: usize = 256;
pub const MAX_TASK_ARTIFACTS: usize = 16;
pub const MAX_STREAM_EVENT_BYTES: usize = 256 * 1024;
pub const MAX_FILE_BYTES: usize = 1024 * 1024;
pub const MAX_FILE_PARTS: usize = 4;
pub const DEFAULT_MAX_TENANTS: usize = 64;
pub const DEFAULT_RATE_LIMIT: u32 = 600;

pub const DEFAULT_MIME_TYPES: []const []const u8 = &.{
    "text/plain",
    "text/markdown",
    "text/csv",
    "application/json",
    "application/pdf",
    "image/png",
    "image/jpeg",
    "image/webp",
};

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

pub const TaskEvent = struct {
    seq: u32,
    line: []const u8,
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
    next_event_seq: u32 = 1,
    events: std.ArrayListUnmanaged(TaskEvent) = .empty,
    artifacts: std.ArrayListUnmanaged([]const u8) = .empty,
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
    // Decision: push notifications require a persistent outbound callback and are intentionally not
    // offered by this local adapter. Clients should use message/stream or tasks/resubscribe.
    try JS.putBool(a, &caps, "pushNotifications", false);
    try JS.putBool(a, &caps, "stateTransitionHistory", true);
    try JS.put(a, &o, "capabilities", caps);
    var in_modes = JS.arr(a);
    for (DEFAULT_MIME_TYPES) |m| try in_modes.array.append(JS.str(m));
    try JS.put(a, &o, "defaultInputModes", in_modes);
    var out_modes = JS.arr(a);
    for (DEFAULT_MIME_TYPES) |m| try out_modes.array.append(JS.str(m));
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

pub const Attachment = struct {
    name: []const u8,
    mime_type: []const u8,
    bytes: []const u8,
};

pub const Extracted = struct {
    text: []const u8,
    context_id: ?[]const u8 = null,
    message_id: ?[]const u8 = null,
    attachments: []const Attachment = &.{},
};

pub const ExtractResult = union(enum) { ok: Extracted, err: []const u8 };

pub const FilePolicy = struct {
    workspace: ?[]const u8 = null,
    max_file_bytes: usize = MAX_FILE_BYTES,
    max_file_parts: usize = MAX_FILE_PARTS,
    allowed_mime_types: []const []const u8 = DEFAULT_MIME_TYPES,
};

fn constantEq(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var acc: u8 = 0;
    for (a, b) |x, y| acc |= x ^ y;
    return acc == 0;
}

fn lowerMime(a: Allocator, raw: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0 or t.len > 100) return null;
    const semi = std.mem.indexOfScalar(u8, t, ';') orelse t.len;
    const base = std.mem.trim(u8, t[0..semi], " \t");
    if (base.len == 0 or std.mem.indexOfScalar(u8, base, '/') == null) return null;
    for (base) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '/' or c == '.' or c == '+' or c == '-')) return null;
    }
    return std.ascii.allocLowerString(a, base) catch null;
}

pub fn mimeAllowed(mime: []const u8, allowed: []const []const u8) bool {
    for (allowed) |item_raw| {
        const item = std.mem.trim(u8, item_raw, " \t");
        if (std.mem.endsWith(u8, item, "/*")) {
            if (std.mem.startsWith(u8, mime, item[0 .. item.len - 1])) return true;
        } else if (std.ascii.eqlIgnoreCase(mime, item)) return true;
    }
    return false;
}

pub fn mimeForName(name: []const u8) ?[]const u8 {
    const ext = std.fs.path.extension(name);
    if (std.ascii.eqlIgnoreCase(ext, ".txt")) return "text/plain";
    if (std.ascii.eqlIgnoreCase(ext, ".md") or std.ascii.eqlIgnoreCase(ext, ".markdown")) return "text/markdown";
    if (std.ascii.eqlIgnoreCase(ext, ".csv")) return "text/csv";
    if (std.ascii.eqlIgnoreCase(ext, ".json")) return "application/json";
    if (std.ascii.eqlIgnoreCase(ext, ".pdf")) return "application/pdf";
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".webp")) return "image/webp";
    return null;
}

fn validFileName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (c == '/' or c == '\\' or c == 0 or c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

fn percentDecode(a: Allocator, text: []const u8, max: usize) ?[]u8 {
    if (text.len > max + 16) return null;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '%') {
            if (i + 2 >= text.len) return null;
            const hi = std.fmt.charToDigit(text[i + 1], 16) catch return null;
            const lo = std.fmt.charToDigit(text[i + 2], 16) catch return null;
            const b: u8 = (hi << 4) | lo;
            if (b == 0) return null;
            out.append(a, b) catch return null;
            i += 3;
        } else {
            if (c == 0) return null;
            out.append(a, c) catch return null;
            i += 1;
        }
    }
    if (out.items.len > max) return null;
    return out.toOwnedSlice(a) catch null;
}

fn workspaceRelativePath(a: Allocator, io: Io, workspace: []const u8, uri: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, uri, "file://")) return null;
    const rest = uri["file://".len..];
    if (rest.len == 0 or std.mem.indexOfAny(u8, rest, "?#") != null) return null;
    var raw_path = rest;
    if (std.mem.startsWith(u8, rest, "localhost/")) {
        raw_path = rest["localhost".len..];
    } else if (rest[0] != '/') {
        // Reject remote hosts and relative URI forms; only local absolute file URIs are allowed.
        return null;
    }
    const decoded = percentDecode(a, raw_path, 4096) orelse return null;
    if (decoded.len == 0 or decoded[0] != '/') return null;
    const root = fsutil.canonicalize(io, a, workspace);
    if (!fsutil.isDir(io, root)) return null;
    const target = fsutil.canonicalize(io, a, decoded);
    if (!fsutil.exists(io, target)) return null;
    const st = Io.Dir.cwd().statFile(io, target, .{}) catch return null;
    if (st.kind != .file) return null;
    if (std.mem.eql(u8, root, "/")) {
        if (target.len == 0 or target[0] != '/') return null;
    } else {
        if (target.len <= root.len or !std.mem.startsWith(u8, target, root) or target[root.len] != '/') return null;
    }
    return target;
}

pub fn base64Encode(a: Allocator, bytes: []const u8) ![]u8 {
    const size = std.base64.standard.Encoder.calcSize(bytes.len);
    const out = try a.alloc(u8, size);
    _ = std.base64.standard.Encoder.encode(out, bytes);
    return out;
}

fn base64DecodeBounded(a: Allocator, text: []const u8, max_bytes: usize) ?[]u8 {
    if (text.len == 0 or text.len > ((max_bytes + 2) / 3) * 4 + 8) return null;
    const size = std.base64.standard.Decoder.calcSizeForSlice(text) catch return null;
    if (size > max_bytes) return null;
    const out = a.alloc(u8, size) catch return null;
    std.base64.standard.Decoder.decode(out, text) catch return null;
    return out;
}

fn extractMessageInternal(a: Allocator, io_opt: ?Io, params: J, policy: FilePolicy) ExtractResult {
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
    const max_file_bytes = std.math.clamp(policy.max_file_bytes, 1, 8 * 1024 * 1024);
    const max_file_parts = std.math.clamp(policy.max_file_parts, 1, 16);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var attachments: std.ArrayList(Attachment) = .empty;
    defer attachments.deinit(a);
    var total_attachment_bytes: usize = 0;
    for (parts.array.items, 0..) |p, part_idx| {
        if (p != .object) return .{ .err = "each part must be an object" };
        const typ = JS.string(p, "type") orelse return .{ .err = "part is missing type" };
        if (std.mem.eql(u8, typ, "text")) {
            const text = JS.string(p, "text") orelse return .{ .err = "text part needs text" };
            if (out.items.len + text.len > MAX_TEXT) return .{ .err = "message text is too large" };
            if (out.items.len > 0) out.appendSlice(a, "\n") catch return .{ .err = "out of memory" };
            out.appendSlice(a, text) catch return .{ .err = "out of memory" };
            continue;
        }
        if (!std.mem.eql(u8, typ, "file")) return .{ .err = "only text and bounded file parts are supported by this adapter" };
        if (attachments.items.len >= max_file_parts) return .{ .err = "too many file parts" };
        const fv = JS.get(p, "file") orelse return .{ .err = "file part needs file" };
        if (fv != .object) return .{ .err = "file must be an object" };
        const declared_name: ?[]const u8 = JS.string(fv, "name") orelse JS.string(fv, "filename");
        if (declared_name) |n| if (!validFileName(n)) return .{ .err = "file name is invalid" };
        const mime_raw: ?[]const u8 = JS.string(fv, "mimeType") orelse JS.string(fv, "mime_type") orelse JS.string(fv, "mediaType");
        const bytes_b64 = JS.string(fv, "bytes");
        const uri = JS.string(fv, "uri");
        if ((bytes_b64 != null) == (uri != null)) return .{ .err = "file part needs exactly one of bytes or uri" };
        var file_bytes: []const u8 = "";
        var inferred_name: []const u8 = "";
        if (bytes_b64) |b64| {
            if (b64.len == 0) return .{ .err = "file bytes are empty" };
            file_bytes = base64DecodeBounded(a, b64, max_file_bytes) orelse return .{ .err = "file bytes are invalid or too large" };
            if (file_bytes.len == 0) return .{ .err = "file bytes are empty" };
            inferred_name = declared_name orelse std.fmt.allocPrint(a, "attachment-{d}", .{part_idx + 1}) catch return .{ .err = "out of memory" };
        } else {
            const u = uri.?;
            if (u.len > 4096) return .{ .err = "file uri is too long" };
            if (policy.workspace) |ws| {
                const io = io_opt orelse return .{ .err = "file uri reads are unavailable" };
                const target = workspaceRelativePath(a, io, ws, u) orelse return .{ .err = "file uri is outside the allowed workspace" };
                const st = Io.Dir.cwd().statFile(io, target, .{}) catch return .{ .err = "file uri cannot be read" };
                if (st.kind != .file or st.size > max_file_bytes) return .{ .err = "file is not a regular allowed-size file" };
                const raw = fsutil.readFile(io, a, target, max_file_bytes + 1) orelse return .{ .err = "file uri cannot be read" };
                if (raw.len > max_file_bytes) return .{ .err = "file is too large" };
                file_bytes = raw;
                inferred_name = declared_name orelse std.fs.path.basename(target);
            } else {
                return .{ .err = "file uri is not allowed without workspace confinement" };
            }
        }
        if (total_attachment_bytes + file_bytes.len > max_file_bytes * max_file_parts) return .{ .err = "attached files are too large" };
        total_attachment_bytes += file_bytes.len;
        const name = if (declared_name) |n| n else inferred_name;
        if (!validFileName(name)) return .{ .err = "file name is invalid" };
        const mime: []const u8 = blk: {
            if (mime_raw) |m| {
                const lm = lowerMime(a, m) orelse return .{ .err = "file mimeType is invalid" };
                break :blk lm;
            }
            break :blk mimeForName(name) orelse return .{ .err = "file part needs a supported mimeType or extension" };
        };
        if (!mimeAllowed(mime, policy.allowed_mime_types)) return .{ .err = "file mimeType is not allowed" };
        const name_copy = a.dupe(u8, name) catch return .{ .err = "out of memory" };
        const mime_copy = a.dupe(u8, mime) catch return .{ .err = "out of memory" };
        const bytes_copy = a.dupe(u8, file_bytes) catch return .{ .err = "out of memory" };
        attachments.append(a, .{ .name = name_copy, .mime_type = mime_copy, .bytes = bytes_copy }) catch return .{ .err = "out of memory" };
    }
    if (attachments.items.len == 0 and std.mem.trim(u8, out.items, " \t\r\n").len == 0) return .{ .err = "message text is empty" };
    var text_owned: []const u8 = undefined;
    if (out.items.len == 0) {
        text_owned = std.fmt.allocPrint(a, "Inspect the {d} attached file(s) and help with the task.", .{attachments.items.len}) catch return .{ .err = "out of memory" };
    } else {
        if (std.mem.trim(u8, out.items, " \t\r\n").len == 0) return .{ .err = "message text is empty" };
        text_owned = out.toOwnedSlice(a) catch return .{ .err = "out of memory" };
    }
    return .{ .ok = .{
        .text = text_owned,
        .context_id = if (JS.string(msg, "contextId")) |v| (if (v.len > 0) v else null) else null,
        .message_id = if (JS.string(msg, "messageId")) |v| (if (v.len > 0) v else null) else null,
        .attachments = if (attachments.items.len > 0) (attachments.toOwnedSlice(a) catch &.{}) else &.{},
    } };
}

/// Strict text/inline-file validation without workspace access (local file URIs are rejected).
pub fn extractMessage(a: Allocator, params: J) ExtractResult {
    return extractMessageInternal(a, null, params, .{});
}

/// Message validation with workspace-confined `file://` URI support and size/type/part limits.
pub fn extractMessageForWorkspace(a: Allocator, io: Io, params: J, workspace: []const u8, policy: FilePolicy) ExtractResult {
    var p = policy;
    p.workspace = workspace;
    return extractMessageInternal(a, io, params, p);
}

pub fn fileArtifactJ(a: Allocator, artifact_id: []const u8, name: []const u8, mime_type: []const u8, bytes: []const u8) !J {
    var art = JS.obj();
    try JS.putStr(a, &art, "artifactId", artifact_id);
    try JS.putStr(a, &art, "name", name);
    var ps = JS.arr(a);
    var part = JS.obj();
    try JS.putStr(a, &part, "type", "file");
    var file = JS.obj();
    try JS.putStr(a, &file, "name", name);
    try JS.putStr(a, &file, "mimeType", mime_type);
    try JS.putStr(a, &file, "bytes", try base64Encode(a, bytes));
    try JS.put(a, &part, "file", file);
    try ps.array.append(part);
    try JS.put(a, &art, "parts", ps);
    return art;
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
    for (t.artifacts.items) |raw| {
        if (JS.parseMaybe(a, raw)) |art| arts.array.append(art) catch {};
    }
    JS.put(a, &o, "artifacts", arts) catch {};
    var meta = JS.obj();
    JS.putBool(a, &meta, "session_created", t.session_id.len != 0) catch {};
    JS.put(a, &o, "metadata", meta) catch {};
    return o;
}

pub const TenantPolicy = struct {
    id: []const u8,
    owner: []const u8,
    token_hash: []const u8,
    max_tasks: usize = MAX_TASKS,
    max_active: usize = 16,
    rate_limit: u32 = DEFAULT_RATE_LIMIT,
    max_request_bytes: usize = 2 * 1024 * 1024,
    max_file_bytes: usize = MAX_FILE_BYTES,
    max_file_parts: usize = MAX_FILE_PARTS,
    allowed_mime_types: []const []const u8 = DEFAULT_MIME_TYPES,

    pub fn filePolicy(self: *const TenantPolicy) FilePolicy {
        return .{
            .max_file_bytes = self.max_file_bytes,
            .max_file_parts = self.max_file_parts,
            .allowed_mime_types = self.allowed_mime_types,
        };
    }
};

pub const TenantRegistry = struct {
    a: Allocator,
    tenants: std.ArrayListUnmanaged(TenantPolicy) = .empty,

    pub fn load(a: Allocator, settings_j: J, local_token: []const u8, env_raw: ?[]const u8) TenantRegistry {
        var reg = TenantRegistry{ .a = a };
        const local_hash = core.sha256Hex(a, local_token) catch "";
        if (local_hash.len != 0) {
            var local = TenantPolicy{
                .id = "local",
                .owner = local_hash,
                .token_hash = local_hash,
            };
            if (JS.get(settings_j, "a2a_local")) |v| if (v == .object) applyQuota(a, v, &local);
            if (JS.get(settings_j, "a2a_local_quota")) |v| if (v == .object) applyQuota(a, v, &local);
            reg.tenants.append(a, local) catch {};
        }
        var source: ?J = null;
        if (env_raw) |raw| {
            const t = std.mem.trim(u8, raw, " \t\r\n");
            if (t.len > 0) source = JS.parseMaybe(a, t);
        }
        if (source == null) {
            if (JS.get(settings_j, "a2a_tenants")) |v| source = v;
        }
        if (source) |s0| {
            var s = s0;
            if (s == .object) {
                if (s.object.count() == 1) {
                    if (JS.get(s, "tenants")) |inner| s = inner;
                }
            }
            if (s == .object) {
                var it = s.object.iterator();
                while (it.next()) |e| addTenant(&reg, e.key_ptr.*, e.value_ptr.*);
            } else if (s == .array) {
                for (s.array.items) |item| {
                    if (item != .object) continue;
                    const id = JS.string(item, "id") orelse continue;
                    addTenant(&reg, id, item);
                }
            }
        }
        return reg;
    }

    fn addTenant(reg: *TenantRegistry, id_in: []const u8, value: J) void {
        if (reg.tenants.items.len >= DEFAULT_MAX_TENANTS) return;
        if (id_in.len == 0 or id_in.len > 64 or std.mem.eql(u8, id_in, "local")) return;
        for (id_in) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return;
        }
        var token: []const u8 = "";
        var pre_hash: []const u8 = "";
        var obj: ?J = null;
        if (value == .string) {
            token = value.string;
        } else if (value == .object) {
            obj = value;
            token = JS.string(value, "token") orelse "";
            if (token.len == 0) {
                if (JS.string(value, "token_env")) |ename| token = env.get(ename) orelse "";
            }
            pre_hash = JS.string(value, "token_sha256") orelse "";
        } else return;
        if (token.len == 0 and pre_hash.len != 64) return;
        if (token.len > 512) return;
        const hash = if (pre_hash.len == 64) pre_hash else (core.sha256Hex(reg.a, token) catch return);
        for (reg.tenants.items) |t| {
            if (std.mem.eql(u8, t.id, id_in) or constantEq(t.token_hash, hash)) return;
        }
        const id = reg.a.dupe(u8, id_in) catch return;
        const owner = std.fmt.allocPrint(reg.a, "tenant:{s}", .{id}) catch return;
        var p = TenantPolicy{ .id = id, .owner = owner, .token_hash = hash };
        if (obj) |o| applyQuota(reg.a, o, &p);
        reg.tenants.append(reg.a, p) catch {};
    }

    fn applyQuota(a: Allocator, obj: J, p: *TenantPolicy) void {
        if (JS.get(obj, "quota")) |q| if (q == .object) applyQuota(a, q, p);
        if (JS.get(obj, "max_tasks") orelse JS.get(obj, "tasks")) |v| {
            const n = JS.intOf(v);
            if (n > 0) p.max_tasks = @intCast(@min(n, @as(i64, MAX_TASKS)));
        }
        if (JS.get(obj, "max_active")) |v| {
            const n = JS.intOf(v);
            if (n > 0) p.max_active = @intCast(@min(n, @as(i64, MAX_TASKS)));
        } else if (JS.get(obj, "max_active_tasks")) |v| {
            const n = JS.intOf(v);
            if (n > 0) p.max_active = @intCast(@min(n, @as(i64, MAX_TASKS)));
        } else if (JS.get(obj, "max_concurrent")) |v| {
            const n = JS.intOf(v);
            if (n > 0) p.max_active = @intCast(@min(n, @as(i64, MAX_TASKS)));
        }
        if (JS.get(obj, "rate_limit") orelse JS.get(obj, "requests_per_min")) |v| {
            const n = JS.intOf(v);
            if (n > 0) p.rate_limit = @intCast(@min(n, @as(i64, 100000)));
        } else if (JS.get(obj, "rate_limit_per_min")) |v| {
            const n = JS.intOf(v);
            if (n > 0) p.rate_limit = @intCast(@min(n, @as(i64, 100000)));
        }
        if (JS.get(obj, "max_request_bytes")) |v| {
            const n = JS.intOf(v);
            if (n > 0) p.max_request_bytes = @intCast(std.math.clamp(n, 1024, 8 * 1024 * 1024));
        }
        if (JS.get(obj, "max_file_bytes")) |v| {
            const n = JS.intOf(v);
            if (n > 0) p.max_file_bytes = @intCast(std.math.clamp(n, 1024, 8 * 1024 * 1024));
        }
        if (JS.get(obj, "max_file_parts")) |v| {
            const n = JS.intOf(v);
            if (n > 0) p.max_file_parts = @intCast(std.math.clamp(n, 1, 16));
        }
        if (JS.get(obj, "allowed_mime_types") orelse JS.get(obj, "allowedMimeTypes")) |v| {
            if (v == .array and v.array.items.len > 0 and v.array.items.len <= 32) {
                var list: std.ArrayListUnmanaged([]const u8) = .empty;
                for (v.array.items) |it| {
                    const s = if (it == .string) it.string else continue;
                    const lm = lowerMime(a, s) orelse continue;
                    const c = a.dupe(u8, lm) catch continue;
                    list.append(a, c) catch {};
                }
                if (list.items.len > 0) {
                    p.allowed_mime_types = list.toOwnedSlice(a) catch DEFAULT_MIME_TYPES;
                }
            }
        }
    }

    pub fn resolve(self: *const TenantRegistry, a: Allocator, token: []const u8) ?*const TenantPolicy {
        if (token.len == 0 or token.len > 512) return null;
        const digest = core.sha256Hex(a, token) catch return null;
        for (self.tenants.items) |*t| {
            if (constantEq(digest, t.token_hash)) return t;
        }
        return null;
    }
};

pub const CreateOutcome = union(enum) {
    ok: *Task,
    err: []const u8,
};

pub const EventSnapshot = struct {
    events: []const TaskEvent,
    state: State,
    summary: []const u8,
    error_text: ?[]const u8,
};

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

    fn ownerUsageLocked(self: *Store, owner: []const u8) struct { total: usize, active: usize } {
        var total: usize = 0;
        var active: usize = 0;
        var it = self.tasks.valueIterator();
        while (it.next()) |tp| {
            const t = tp.*;
            if (!std.mem.eql(u8, t.owner, owner)) continue;
            total += 1;
            if (!t.state.terminal()) active += 1;
        }
        return .{ .total = total, .active = active };
    }

    pub fn createWithQuota(self: *Store, owner: []const u8, session_id: []const u8, text: []const u8, context_in: ?[]const u8, max_owner_tasks: usize, max_active: usize) CreateOutcome {
        self.mutex.lock(self.io) catch return .{ .err = "task store is busy" };
        defer self.mutex.unlock(self.io);
        self.pruneLocked();
        if (self.tasks.count() >= self.max_tasks) return .{ .err = "task store is full" };
        const usage = self.ownerUsageLocked(owner);
        if (max_owner_tasks > 0 and usage.total >= max_owner_tasks) return .{ .err = "tenant task quota exceeded" };
        if (max_active > 0 and usage.active >= max_active) return .{ .err = "tenant concurrent task quota exceeded" };
        const id = std.fmt.allocPrint(self.a, "task-{s}", .{core.randomHex(self.io, self.a, 6) catch "000000"}) catch return .{ .err = "task store is out of memory" };
        const ctx = if (context_in) |c| (self.a.dupe(u8, c) catch return .{ .err = "task store is out of memory" }) else (std.fmt.allocPrint(self.a, "ctx-{s}", .{core.randomHex(self.io, self.a, 6) catch "000000"}) catch return .{ .err = "task store is out of memory" });
        const t = self.a.create(Task) catch return .{ .err = "task store is out of memory" };
        t.* = .{
            .id = id,
            .context_id = ctx,
            .owner = self.a.dupe(u8, owner) catch return .{ .err = "task store is out of memory" },
            .session_id = self.a.dupe(u8, session_id) catch return .{ .err = "task store is out of memory" },
            .state = .submitted,
            .text = self.a.dupe(u8, text) catch return .{ .err = "task store is out of memory" },
            .created = core.now(),
            .updated = core.now(),
        };
        self.tasks.put(self.a, t.id, t) catch return .{ .err = "task store is out of memory" };
        return .{ .ok = t };
    }

    pub fn create(self: *Store, owner: []const u8, session_id: []const u8, text: []const u8, context_in: ?[]const u8) ?*Task {
        return switch (self.createWithQuota(owner, session_id, text, context_in, self.max_tasks, MAX_TASKS)) {
            .ok => |t| t,
            .err => null,
        };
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

    pub fn addArtifact(self: *Store, id: []const u8, owner: []const u8, artifact_json: []const u8) bool {
        if (artifact_json.len == 0 or artifact_json.len > MAX_STREAM_EVENT_BYTES) return false;
        self.mutex.lock(self.io) catch return false;
        defer self.mutex.unlock(self.io);
        const t = self.tasks.get(id) orelse return false;
        if (!std.mem.eql(u8, t.owner, owner)) return false;
        if (t.artifacts.items.len >= MAX_TASK_ARTIFACTS) return false;
        const copy = self.a.dupe(u8, artifact_json) catch return false;
        t.artifacts.append(self.a, copy) catch {
            self.a.free(copy);
            return false;
        };
        return true;
    }

    /// Append one serialized stream event to a task's bounded event log and return its sequence.
    pub fn publish(self: *Store, id: []const u8, owner: []const u8, payload_line: []const u8) ?u32 {
        if (payload_line.len == 0 or payload_line.len > MAX_STREAM_EVENT_BYTES) return null;
        self.mutex.lock(self.io) catch return null;
        defer self.mutex.unlock(self.io);
        const t = self.tasks.get(id) orelse return null;
        if (!std.mem.eql(u8, t.owner, owner)) return null;
        const seq = t.next_event_seq;
        t.next_event_seq += 1;
        const copy = self.a.dupe(u8, payload_line) catch return null;
        t.events.append(self.a, .{ .seq = seq, .line = copy }) catch {
            self.a.free(copy);
            return null;
        };
        if (t.events.items.len > MAX_TASK_EVENTS) {
            const dropped = t.events.orderedRemove(0);
            self.a.free(dropped.line);
        }
        t.updated = core.now();
        return seq;
    }

    pub fn eventsSince(self: *Store, a: Allocator, id: []const u8, owner: []const u8, after: u32, limit_in: usize) ?EventSnapshot {
        const limit = std.math.clamp(limit_in, 1, MAX_TASK_EVENTS);
        self.mutex.lock(self.io) catch return null;
        defer self.mutex.unlock(self.io);
        const t = self.tasks.get(id) orelse return null;
        if (!std.mem.eql(u8, t.owner, owner)) return null;
        var arr: std.ArrayList(TaskEvent) = .empty;
        defer arr.deinit(a);
        for (t.events.items) |ev| {
            if (ev.seq <= after) continue;
            if (arr.items.len >= limit) break;
            const copy = a.dupe(u8, ev.line) catch break;
            arr.append(a, .{ .seq = ev.seq, .line = copy }) catch break;
        }
        return .{
            .events = arr.toOwnedSlice(a) catch &.{},
            .state = t.state,
            .summary = t.summary,
            .error_text = t.error_text,
        };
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
    try std.testing.expect(JS.truthy(JS.getPath(card, &.{ "capabilities", "streaming" }).?));
    try std.testing.expect(!JS.truthy(JS.getPath(card, &.{ "capabilities", "pushNotifications" }).?));
    const okp = try JS.parse(a, "{\"message\":{\"role\":\"user\",\"parts\":[{\"type\":\"text\",\"text\":\"hello\"}]}}");
    const ex = switch (extractMessage(a, okp)) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("hello", ex.text);
    const badp = try JS.parse(a, "{\"message\":{\"role\":\"user\",\"parts\":[{\"type\":\"file\",\"file\":{\"uri\":\"file:///etc/passwd\"}}]}}");
    try std.testing.expect(extractMessage(a, badp) == .err);
    const inline_msg = try JS.parse(a, "{\"message\":{\"role\":\"user\",\"parts\":[{\"type\":\"file\",\"file\":{\"name\":\"note.txt\",\"mimeType\":\"text/plain\",\"bytes\":\"aGVsbG8=\"}}]}}");
    const inline_ex = switch (extractMessage(a, inline_msg)) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), inline_ex.attachments.len);
    try std.testing.expectEqualStrings("hello", inline_ex.attachments[0].bytes);
    const bad_mime = try JS.parse(a, "{\"message\":{\"role\":\"user\",\"parts\":[{\"type\":\"file\",\"file\":{\"name\":\"x.exe\",\"mimeType\":\"application/x-msdownload\",\"bytes\":\"aGk=\"}}]}}");
    try std.testing.expect(extractMessage(a, bad_mime) == .err);
    var store = Store.init(io, a);
    const t = store.create("tenant-a", "sess-1", "hi", null).?;
    try std.testing.expect(store.getJ(a, t.id, "tenant-b") == null);
    try std.testing.expect(store.getJ(a, t.id, "tenant-a") != null);
    try std.testing.expect(store.publish(t.id, "tenant-b", "{\"kind\":\"status-update\"}") == null);
    const seq = store.publish(t.id, "tenant-a", "{\"kind\":\"status-update\"}").?;
    try std.testing.expectEqual(@as(u32, 1), seq);
    const snap = store.eventsSince(a, t.id, "tenant-a", 0, 10).?;
    try std.testing.expectEqual(@as(usize, 1), snap.events.len);
    try std.testing.expect(store.eventsSince(a, t.id, "tenant-b", 0, 10) == null);
    try std.testing.expect(store.cancel(a, t.id, "tenant-b") == .err);
    const cj = switch (store.cancel(a, t.id, "tenant-a")) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("canceled", JS.string(JS.get(cj, "status").?, "state").?);
}

test "A2A workspace file confinement, quotas, and tenant token mapping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const rnd = core.randomHex(io, a, 6) catch "000000";
    const ws = try std.fmt.allocPrint(a, "/tmp/tokencode-a2a-ws-{s}", .{rnd});
    defer fsutil.removeTree(io, ws);
    fsutil.makePath(io, ws);
    try fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ ws, "note.txt" }), "workspace note", null);
    const uri = try std.fmt.allocPrint(a, "file://{s}/note.txt", .{ws});
    var params = JS.obj();
    var msg = JS.obj();
    try JS.putStr(a, &msg, "role", "user");
    var parts = JS.arr(a);
    var fp = JS.obj();
    try JS.putStr(a, &fp, "type", "file");
    var fv = JS.obj();
    try JS.putStr(a, &fv, "uri", uri);
    try JS.putStr(a, &fv, "name", "note.txt");
    try JS.putStr(a, &fv, "mimeType", "text/plain");
    try JS.put(a, &fp, "file", fv);
    try parts.array.append(fp);
    try JS.put(a, &msg, "parts", parts);
    try JS.put(a, &params, "message", msg);
    const ex = switch (extractMessageForWorkspace(a, io, params, ws, .{})) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("workspace note", ex.attachments[0].bytes);
    // A file outside the workspace, traversal, and HTTP exfil URIs are refused.
    const outside = try JS.parse(a, "{\"message\":{\"role\":\"user\",\"parts\":[{\"type\":\"file\",\"file\":{\"uri\":\"file:///etc/passwd\",\"mimeType\":\"text/plain\"}}]}}");
    try std.testing.expect(extractMessageForWorkspace(a, io, outside, ws, .{}) == .err);
    const http = try JS.parse(a, "{\"message\":{\"role\":\"user\",\"parts\":[{\"type\":\"file\",\"file\":{\"uri\":\"https://example.com/a.txt\",\"mimeType\":\"text/plain\"}}]}}");
    try std.testing.expect(extractMessageForWorkspace(a, io, http, ws, .{}) == .err);
    // Quota isolation and tenant token hashing.
    var settings_j = try JS.parse(a, "{\"a2a_tenants\":{\"acme\":{\"token\":\"acme-secret\",\"max_tasks\":1,\"max_active\":1},\"beta\":{\"token\":\"beta-secret\",\"max_tasks\":2}}}");
    var reg = TenantRegistry.load(a, settings_j, "local-secret", null);
    const acme = reg.resolve(a, "acme-secret").?;
    const beta = reg.resolve(a, "beta-secret").?;
    try std.testing.expectEqualStrings("acme", acme.id);
    try std.testing.expect(!std.mem.eql(u8, acme.owner, beta.owner));
    try std.testing.expect(reg.resolve(a, "wrong") == null);
    try std.testing.expect(reg.resolve(a, "local-secret") != null);
    var store = Store.init(io, a);
    const t1 = switch (store.createWithQuota(acme.owner, "s1", "x", null, acme.max_tasks, acme.max_active)) {
        .ok => |t| t,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expect(store.createWithQuota(acme.owner, "s2", "x", null, acme.max_tasks, acme.max_active) == .err);
    _ = t1;
    try std.testing.expect(switch (store.createWithQuota(beta.owner, "s3", "x", null, beta.max_tasks, beta.max_active)) {
        .ok => true,
        .err => false,
    });
    _ = &settings_j;
}
