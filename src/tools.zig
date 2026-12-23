//! Phase 10A typed built-in tools and first-class MCP tool exposure.
//! Disabled by default; when enabled, every tool runs through the normal engine tool pipeline with
//! workspace-root confinement, bounds, and structured model-visible errors.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const fsutil = @import("fsutil.zig");
const core = @import("core.zig");
const env = @import("env.zig");
const shellenv = @import("shellenv.zig");
const mcp = @import("mcp.zig");
const compaction = @import("compaction.zig");
const scheduler = @import("scheduler.zig");

pub const MAX_SCHEMA_CHARS: usize = 80_000;
pub const MAX_READ_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_READ_CHARS: usize = 40_000;
pub const MAX_LS_ENTRIES: usize = 1000;
pub const MAX_WALK_FILES: usize = 5000;
pub const MAX_GREP_MATCHES: usize = 200;
pub const MAX_MCP_TOOLS_PER_SERVER: usize = 256;
pub const MAX_MCP_TOOL_NAME_BYTES: usize = 200;
pub const MAX_MCP_DESCRIPTION_CHARS: usize = 4000;
pub const MAX_MCP_SCHEMA_BYTES: usize = 32_000;
pub const MAX_MCP_SCHEMA_DEPTH: usize = 16;
pub const MAX_MCP_SCHEMA_NODES: usize = 1024;
pub const MAX_MCP_SCHEMA_PROPERTIES: usize = 256;

pub const Context = struct {
    io: Io,
    a: Allocator,
    root: []const u8,
    read_only: bool = false,
    settings_j: ?J = null,
    out_dir: ?[]const u8 = null,
};

pub const Result = struct {
    text: []const u8,
    is_error: bool = false,
};

pub const McpTool = struct {
    server: []const u8,
    tool: []const u8,
    exposed: []const u8,
    description: []const u8,
    schema: J,
    revision: []const u8 = "",
};

const BUILTINS = [_][]const u8{ "read", "write", "edit", "ls", "glob", "grep", "git_status", "git_diff", "git_commit" };

/// Pure read-only built-ins eligible for opt-in parallel execution inside one model turn.
/// Writes, `git_commit`, bash/process tools, MCP calls and approvals remain serialized barriers.
pub fn isParallelRead(name: []const u8) bool {
    return std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "ls") or std.mem.eql(u8, name, "glob") or
        std.mem.eql(u8, name, "grep") or std.mem.eql(u8, name, "git_status") or std.mem.eql(u8, name, "git_diff");
}

pub fn isBuiltin(name: []const u8) bool {
    for (BUILTINS) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

pub fn isMcpName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "mcp__");
}

fn errFmt(a: Allocator, comptime fmt: []const u8, args: anytype) Result {
    return .{ .text = std.fmt.allocPrint(a, fmt, args) catch "tool error", .is_error = true };
}

fn okFmt(a: Allocator, comptime fmt: []const u8, args: anytype) Result {
    return .{ .text = std.fmt.allocPrint(a, fmt, args) catch "", .is_error = false };
}

fn argString(args: J, key: []const u8) ?[]const u8 {
    return JS.string(args, key);
}

fn argBool(args: J, key: []const u8, def: bool) bool {
    return JS.flag(args, key, def);
}

pub fn sanitizeName(a: Allocator, s: []const u8) ![]u8 {
    const out = try a.alloc(u8, s.len);
    for (s, 0..) |c, i| {
        out[i] = if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.') c else '_';
    }
    return out;
}

pub fn mcpExposedName(a: Allocator, server: []const u8, tool: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "mcp__{s}__{s}", .{ try sanitizeName(a, server), try sanitizeName(a, tool) });
}

fn boundedMcpText(a: Allocator, text: []const u8, max: usize) []const u8 {
    const bounded = compaction.utf8Take(text, max);
    const out = a.alloc(u8, bounded.len) catch return bounded;
    for (bounded, 0..) |c, i| {
        out[i] = if ((c < 0x20 and c != '\n' and c != '\t' and c != '\r') or c == 0x7f) ' ' else c;
    }
    return out;
}

fn schemaTypeAllowed(name: []const u8) bool {
    return std.mem.eql(u8, name, "object") or std.mem.eql(u8, name, "array") or
        std.mem.eql(u8, name, "string") or std.mem.eql(u8, name, "number") or
        std.mem.eql(u8, name, "integer") or std.mem.eql(u8, name, "boolean") or
        std.mem.eql(u8, name, "null");
}

fn validateSchemaNode(a: Allocator, v: J, depth: usize, nodes: *usize, root: bool) bool {
    if (v != .object) return false;
    if (depth > MAX_MCP_SCHEMA_DEPTH) return false;
    nodes.* += 1;
    if (nodes.* > MAX_MCP_SCHEMA_NODES) return false;
    if (JS.get(v, "$ref")) |r| {
        if (r != .string or !std.mem.startsWith(u8, r.string, "#")) return false;
    }
    if (JS.get(v, "type")) |t| {
        switch (t) {
            .string => |name| {
                if (!schemaTypeAllowed(name)) return false;
                if (root and !std.mem.eql(u8, name, "object")) return false;
            },
            .array => |arr| {
                if (root or arr.items.len == 0 or arr.items.len > 16) return false;
                for (arr.items) |x| {
                    if (x != .string or !schemaTypeAllowed(x.string)) return false;
                }
            },
            else => return false,
        }
    }
    if (JS.get(v, "properties")) |props| {
        if (props != .object or props.object.count() > MAX_MCP_SCHEMA_PROPERTIES) return false;
        var it = props.object.iterator();
        while (it.next()) |e| {
            if (e.key_ptr.*.len == 0 or e.key_ptr.*.len > 200) return false;
            if (!validateSchemaNode(a, e.value_ptr.*, depth + 1, nodes, false)) return false;
        }
    }
    if (JS.get(v, "required")) |req| {
        if (req != .array or req.array.items.len > MAX_MCP_SCHEMA_PROPERTIES) return false;
        for (req.array.items) |x| if (x != .string or x.string.len == 0 or x.string.len > 200) return false;
    }
    if (JS.get(v, "items")) |items| {
        if (items == .array) {
            if (items.array.items.len > 64) return false;
            for (items.array.items) |x| if (!validateSchemaNode(a, x, depth + 1, nodes, false)) return false;
        } else if (!validateSchemaNode(a, items, depth + 1, nodes, false)) return false;
    }
    if (JS.get(v, "additionalProperties")) |ap| {
        if (ap != .bool and !validateSchemaNode(a, ap, depth + 1, nodes, false)) return false;
    }
    for ([_][]const u8{ "anyOf", "oneOf", "allOf" }) |key| {
        if (JS.get(v, key)) |alts| {
            if (alts != .array or alts.array.items.len == 0 or alts.array.items.len > 64) return false;
            for (alts.array.items) |x| if (!validateSchemaNode(a, x, depth + 1, nodes, false)) return false;
        }
    }
    for ([_][]const u8{ "definitions", "$defs", "patternProperties" }) |key| {
        if (JS.get(v, key)) |defs| {
            if (defs != .object or defs.object.count() > 128) return false;
            var it = defs.object.iterator();
            while (it.next()) |e| if (!validateSchemaNode(a, e.value_ptr.*, depth + 1, nodes, false)) return false;
        }
    }
    for ([_][]const u8{ "not", "if", "then", "else", "contains", "propertyNames" }) |key| {
        if (JS.get(v, key)) |sub| if (!validateSchemaNode(a, sub, depth + 1, nodes, false)) return false;
    }
    if (JS.get(v, "enum")) |en| if (en != .array or en.array.items.len == 0 or en.array.items.len > 256) return false;
    for ([_][]const u8{ "minLength", "maxLength", "minimum", "maximum", "minItems", "maxItems", "minProperties", "maxProperties" }) |key| {
        if (JS.get(v, key)) |num| if (JS.number(num) == null) return false;
    }
    for ([_][]const u8{ "pattern", "format", "title", "description" }) |key| {
        if (JS.get(v, key)) |strv| {
            if (strv != .string or strv.string.len > 4000) return false;
        }
    }
    return true;
}

/// Validate and bound one untrusted MCP tool descriptor before exposing it to the model.
pub fn projectMcpTool(a: Allocator, server: []const u8, raw: J) ?McpTool {
    if (raw != .object) return null;
    const tn = JS.string(raw, "name") orelse return null;
    if (tn.len == 0 or tn.len > MAX_MCP_TOOL_NAME_BYTES) return null;
    const desc_raw = if (JS.get(raw, "description")) |d| switch (d) {
        .string => |s| s,
        .null => "",
        else => return null,
    } else "";
    const raw_schema: J = blk: {
        if (JS.get(raw, "inputSchema")) |schema| {
            if (schema != .null) break :blk schema;
        }
        if (JS.get(raw, "parameters")) |schema| {
            if (schema != .null) break :blk schema;
        }
        break :blk JS.obj();
    };
    if (raw_schema != .object) return null;
    var schema = JS.clone(a, raw_schema) catch return null;
    if (JS.get(schema, "type") == null) JS.putStr(a, &schema, "type", "object") catch return null;
    var nodes: usize = 0;
    if (!validateSchemaNode(a, schema, 0, &nodes, true)) return null;
    const compact_schema = JS.compact(a, schema) catch return null;
    if (compact_schema.len > MAX_MCP_SCHEMA_BYTES) return null;
    const exposed = mcpExposedName(a, server, tn) catch return null;
    if (exposed.len > MAX_MCP_TOOL_NAME_BYTES) return null;
    const server_display = sanitizeName(a, server) catch server;
    const clean_desc = boundedMcpText(a, desc_raw, MAX_MCP_DESCRIPTION_CHARS);
    const desc = std.fmt.allocPrint(a, "[MCP server {s}] {s}", .{ server_display, clean_desc }) catch clean_desc;
    return .{
        .server = server,
        .tool = tn,
        .exposed = exposed,
        .description = desc,
        .schema = schema,
    };
}

fn containsDotDot(rel: []const u8) bool {
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return true;
    return false;
}

fn inRoot(root: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, root, "/")) return std.mem.startsWith(u8, path, "/");
    return std.mem.eql(u8, root, path) or (path.len > root.len and std.mem.startsWith(u8, path, root) and path[root.len] == '/');
}

const Resolved = union(enum) { ok: []const u8, err: []const u8 };

fn resolvePath(ctx: Context, rel_raw: []const u8, must_exist: bool) Resolved {
    const rel = std.mem.trim(u8, rel_raw, " \t\r\n");
    if (rel.len == 0) return .{ .err = "path is empty" };
    if (rel.len > 4096 or std.mem.indexOfScalar(u8, rel, 0) != null) return .{ .err = "path is invalid or too long" };
    if (std.fs.path.isAbsolute(rel)) return .{ .err = "path must be relative to the workspace root" };
    if (containsDotDot(rel)) return .{ .err = "path must not contain '..'" };
    const root = fsutil.canonicalize(ctx.io, ctx.a, ctx.root);
    if (!fsutil.exists(ctx.io, root) or !fsutil.isDir(ctx.io, root)) return .{ .err = "workspace root does not exist" };
    var partial: std.ArrayList(u8) = .empty;
    defer partial.deinit(ctx.a);
    var it = std.mem.splitScalar(u8, rel, '/');
    var last_was_missing = false;
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (partial.items.len > 0) partial.append(ctx.a, '/') catch return .{ .err = "out of memory" };
        partial.appendSlice(ctx.a, part) catch return .{ .err = "out of memory" };
        const candidate = std.fs.path.join(ctx.a, &.{ root, partial.items }) catch return .{ .err = "out of memory" };
        if (fsutil.exists(ctx.io, candidate)) {
            const canon = fsutil.canonicalize(ctx.io, ctx.a, candidate);
            if (!inRoot(root, canon)) return .{ .err = "path escapes the workspace root (including through a symlink)" };
            last_was_missing = false;
        } else {
            last_was_missing = true;
        }
    }
    if (partial.items.len == 0) return .{ .ok = root };
    const full = std.fs.path.join(ctx.a, &.{ root, partial.items }) catch return .{ .err = "out of memory" };
    if (!fsutil.exists(ctx.io, full) and must_exist) return .{ .err = "file or directory does not exist" };
    if (!last_was_missing) {
        const canon = fsutil.canonicalize(ctx.io, ctx.a, full);
        if (!inRoot(root, canon)) return .{ .err = "path escapes the workspace root (including through a symlink)" };
        return .{ .ok = canon };
    }
    return .{ .ok = full };
}

fn specObject(a: Allocator, name: []const u8, description: []const u8, params: J) !J {
    var tool = JS.obj();
    try JS.putStr(a, &tool, "type", "function");
    try JS.putStr(a, &tool, "name", name);
    try JS.putStr(a, &tool, "description", description);
    try JS.put(a, &tool, "parameters", params);
    return tool;
}

fn objSchema(a: Allocator, props: J, required: []const []const u8) !J {
    var p = JS.obj();
    try JS.putStr(a, &p, "type", "object");
    try JS.put(a, &p, "properties", props);
    var req = JS.arr(a);
    for (required) |r| try req.array.append(JS.str(r));
    try JS.put(a, &p, "required", req);
    try JS.putBool(a, &p, "additionalProperties", false);
    return p;
}

fn prop(a: Allocator, props: *J, name: []const u8, typ: []const u8, desc: []const u8) !void {
    var o = JS.obj();
    try JS.putStr(a, &o, "type", typ);
    if (desc.len != 0) try JS.putStr(a, &o, "description", desc);
    try JS.put(a, props, name, o);
}

fn builtinSpecs(a: Allocator, root: []const u8) !std.ArrayList(J) {
    var specs: std.ArrayList(J) = .empty;
    const suffix = std.fmt.allocPrint(a, " Paths are relative to the workspace root ({s}); traversal and symlink escapes are rejected.", .{root}) catch "";
    {
        var props = JS.obj();
        try prop(a, &props, "path", "string", "File path relative to the workspace root.");
        try prop(a, &props, "offset", "integer", "First line to return, 1-based (default 1).");
        try prop(a, &props, "limit", "integer", "Maximum number of lines to return (default 200).");
        try prop(a, &props, "max_chars", "integer", "Maximum characters returned (default 40000).");
        try specs.append(a, try specObject(a, "read", try std.fmt.allocPrint(a, "Read a bounded text file range, detect binary files, and report the line count.{s}", .{suffix}), try objSchema(a, props, &.{"path"})));
    }
    {
        var props = JS.obj();
        try prop(a, &props, "path", "string", "File path relative to the workspace root.");
        try prop(a, &props, "content", "string", "Full replacement content.");
        try prop(a, &props, "expected_sha256", "string", "Optional precondition: current file SHA-256, or 'absent' when creating.");
        try specs.append(a, try specObject(a, "write", try std.fmt.allocPrint(a, "Atomically create or replace a file within the workspace root; optional SHA-256 precondition rejects stale writes.{s}", .{suffix}), try objSchema(a, props, &.{ "path", "content" })));
    }
    {
        var props = JS.obj();
        try prop(a, &props, "path", "string", "File path relative to the workspace root.");
        try prop(a, &props, "old_string", "string", "Exact text to replace.");
        try prop(a, &props, "new_string", "string", "Replacement text.");
        try prop(a, &props, "replace_all", "boolean", "Replace every occurrence instead of requiring a unique match.");
        try prop(a, &props, "expected_sha256", "string", "Optional precondition: current file SHA-256.");
        try specs.append(a, try specObject(a, "edit", try std.fmt.allocPrint(a, "Replace exact text in a file with SHA-256 preconditions; rejects missing, stale, or ambiguous matches.{s}", .{suffix}), try objSchema(a, props, &.{ "path", "old_string", "new_string" })));
    }
    {
        var props = JS.obj();
        try prop(a, &props, "path", "string", "Directory path relative to the workspace root (default .).");
        try specs.append(a, try specObject(a, "ls", try std.fmt.allocPrint(a, "List a directory with bounded sorted entries.{s}", .{suffix}), try objSchema(a, props, &.{})));
    }
    {
        var props = JS.obj();
        try prop(a, &props, "pattern", "string", "Glob pattern (fnmatch syntax, for example **/*.zig or src/*).");
        try prop(a, &props, "path", "string", "Directory to search (default .).");
        try specs.append(a, try specObject(a, "glob", try std.fmt.allocPrint(a, "Find files by glob pattern with bounded traversal.{s}", .{suffix}), try objSchema(a, props, &.{"pattern"})));
    }
    {
        var props = JS.obj();
        try prop(a, &props, "pattern", "string", "Text or bounded regular expression to search for.");
        try prop(a, &props, "path", "string", "File or directory to search (default .).");
        try prop(a, &props, "regex", "boolean", "Interpret pattern as a small regular expression subset (., *, +, ?, [], ^, $, escapes).");
        try prop(a, &props, "case_insensitive", "boolean", "Ignore ASCII case.");
        try specs.append(a, try specObject(a, "grep", try std.fmt.allocPrint(a, "Search bounded text files; returns path:line:text matches.{s}", .{suffix}), try objSchema(a, props, &.{"pattern"})));
    }
    {
        const props = JS.obj();
        try specs.append(a, try specObject(a, "git_status", try std.fmt.allocPrint(a, "Hardened read-only Git status (porcelain).{s}", .{suffix}), try objSchema(a, props, &.{})));
    }
    {
        var props = JS.obj();
        try prop(a, &props, "path", "string", "Optional path filter relative to the workspace root.");
        try prop(a, &props, "staged", "boolean", "Show staged changes instead of unstaged.");
        try specs.append(a, try specObject(a, "git_diff", try std.fmt.allocPrint(a, "Hardened read-only Git diff.{s}", .{suffix}), try objSchema(a, props, &.{})));
    }
    {
        var props = JS.obj();
        try prop(a, &props, "message", "string", "Commit message.");
        try prop(a, &props, "stage_paths", "array", "Optional paths to stage first (must stay inside the workspace root).");
        try prop(a, &props, "stage_all", "boolean", "Stage all changes in the workspace before committing.");
        try specs.append(a, try specObject(a, "git_commit", try std.fmt.allocPrint(a, "Commit already-staged changes (or explicitly stage selected paths) with hooks disabled.{s}", .{suffix}), try objSchema(a, props, &.{"message"})));
    }
    return specs;
}

pub fn schemas(a: Allocator, user: []const u8, extended: bool, mcp_tools: []const McpTool, root: []const u8) !J {
    _ = user;
    var specs = JS.arr(a);
    var chars: usize = 0;
    if (extended) {
        var list = try builtinSpecs(a, root);
        defer list.deinit(a);
        for (list.items) |s| {
            const n = (JS.compact(a, s) catch @as([]const u8, "")).len;
            if (chars + n > MAX_SCHEMA_CHARS) break;
            try specs.array.append(s);
            chars += n;
        }
    }
    for (mcp_tools) |mt| {
        var props = if (mt.schema == .object) mt.schema else blk: {
            var p = JS.obj();
            try JS.putStr(a, &p, "type", "object");
            try JS.put(a, &p, "properties", JS.obj());
            break :blk p;
        };
        if (JS.get(props, "type") == null) try JS.putStr(a, &props, "type", "object");
        const s = try specObject(a, mt.exposed, mt.description, props);
        const n = (JS.compact(a, s) catch @as([]const u8, "")).len;
        if (chars + n > MAX_SCHEMA_CHARS) break;
        try specs.array.append(s);
        chars += n;
    }
    return specs;
}

/// Tool specs for the opt-in typed network tools (`network_tools` gate).
pub fn networkSchemas(a: Allocator) !std.ArrayList(J) {
    var specs: std.ArrayList(J) = .empty;
    {
        var props = JS.obj();
        try prop(a, &props, "url", "string", "Public http:// or https:// URL to fetch.");
        try prop(a, &props, "max_chars", "integer", "Optional output character cap (bounded by network_max_bytes).");
        try specs.append(a, try specObject(a, "webfetch", "Fetch one public HTTP(S) URL as bounded plain text. Rejects localhost, private, link-local, and metadata addresses; revalidates every redirect; returns bounded content marked as untrusted external data.", try objSchema(a, props, &.{"url"})));
    }
    {
        var props = JS.obj();
        try prop(a, &props, "query", "string", "Search query text.");
        try prop(a, &props, "max_results", "integer", "Maximum results to return (1-10; defaults to websearch_max_results).");
        try specs.append(a, try specObject(a, "websearch", "Search the web through the configured provider and endpoint; credentials come from the auth store or environment. Returns bounded, untrusted result snippets.", try objSchema(a, props, &.{"query"})));
    }
    return specs;
}

fn providersTake(s: []const u8, n: usize) []const u8 {
    return compaction.utf8Take(s, n);
}

fn probeMcpServer(io: Io, a: Allocator, srv: mcp.Server, timeout_s: f64) []McpTool {
    const revision = mcp.serverRevision(a, srv.name, srv.spec) catch "";
    const remaining = mcp.backoffRemaining(io, srv.name, revision);
    if (remaining > 0) return &.{};
    var session = switch (mcp.openSession(io, a, srv.name, srv.spec, timeout_s)) {
        .ok => |s| s,
        .err => |m| {
            _ = mcp.noteServerFailure(io, a, srv.name, revision, m);
            return &.{};
        },
    };
    defer session.close();
    const list = switch (session.tools()) {
        .ok => |ts| ts,
        .err => |m| {
            _ = mcp.noteServerFailure(io, a, srv.name, revision, m);
            return &.{};
        },
    };
    var out: std.ArrayList(McpTool) = .empty;
    var inspected: usize = 0;
    for (list) |raw| {
        if (inspected >= MAX_MCP_TOOLS_PER_SERVER * 4 or out.items.len >= MAX_MCP_TOOLS_PER_SERVER) break;
        inspected += 1;
        var mt = projectMcpTool(a, srv.name, raw) orelse continue;
        var duplicate = false;
        for (out.items) |x| if (std.mem.eql(u8, x.exposed, mt.exposed)) {
            duplicate = true;
            break;
        };
        if (duplicate) continue;
        mt.revision = revision;
        out.append(a, mt) catch continue;
    }
    mcp.noteServerReady(io, srv.name, revision, out.items.len);
    return out.toOwnedSlice(a) catch &.{};
}

const McpProbeCtx = struct {
    io: Io,
    timeout_s: f64,

    fn run(ctx: *const @This(), srv: mcp.Server) McpProbeOutcome {
        const arena = std.heap.c_allocator.create(std.heap.ArenaAllocator) catch return .{};
        arena.* = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        const found = probeMcpServer(ctx.io, arena.allocator(), srv, ctx.timeout_s);
        return .{ .tools = found, .arena = arena };
    }
};

const McpProbeOutcome = struct {
    tools: []const McpTool = &.{},
    arena: ?*std.heap.ArenaAllocator = null,
};

fn cloneMcpTool(a: Allocator, mt: McpTool) ?McpTool {
    return .{
        .server = a.dupe(u8, mt.server) catch return null,
        .tool = a.dupe(u8, mt.tool) catch return null,
        .exposed = a.dupe(u8, mt.exposed) catch return null,
        .description = a.dupe(u8, mt.description) catch return null,
        .schema = JS.clone(a, mt.schema) catch return null,
        .revision = a.dupe(u8, mt.revision) catch return null,
    };
}

pub fn listMcpTools(io: Io, a: Allocator, settings_j: ?J, timeout_s: f64) []McpTool {
    const st = settings_j orelse return &.{};
    const enabled = mcp.enabledServers(a, st) catch return &.{};
    if (enabled.len == 0) return &.{};
    if (enabled.len == 1) return probeMcpServer(io, a, enabled[0], timeout_s);
    // Probe configured servers with bounded concurrency so one slow/failed server does not
    // serial-delay healthy servers. Each probe uses its own arena; results are copied in order.
    const outcomes = a.alloc(McpProbeOutcome, enabled.len) catch return &.{};
    defer a.free(outcomes);
    for (outcomes) |*o| o.* = .{};
    const pctx = McpProbeCtx{ .io = io, .timeout_s = timeout_s };
    if (!scheduler.concurrentMap(io, a, mcp.Server, McpProbeOutcome, enabled, outcomes, @min(enabled.len, 4), &pctx, McpProbeCtx.run)) {
        for (enabled, 0..) |srv, i| outcomes[i] = pctx.run(srv);
    }
    var out: std.ArrayList(McpTool) = .empty;
    for (outcomes) |*o| {
        if (o.arena) |arena| {
            for (o.tools) |mt| if (cloneMcpTool(a, mt)) |copy| out.append(a, copy) catch {};
            arena.deinit();
            std.heap.c_allocator.destroy(arena);
            o.arena = null;
        }
    }
    return out.toOwnedSlice(a) catch &.{};
}

const McpCallOne = union(enum) { ok: Result, not_found, err: []const u8 };

fn callOneMcpServer(ctx: Context, srv: mcp.Server, exposed: []const u8, args: J, revision: []const u8) McpCallOne {
    const open_first = mcp.openSession(ctx.io, ctx.a, srv.name, srv.spec, 30.0);
    var session = switch (open_first) {
        .ok => |s| s,
        .err => |m| {
            _ = mcp.noteServerFailure(ctx.io, ctx.a, srv.name, revision, m);
            return .{ .err = std.fmt.allocPrint(ctx.a, "{s}: MCP server '{s}' failed: {s}", .{ exposed, srv.name, providersTake(m, 2000) }) catch "MCP server failed" };
        },
    };
    var open_session = true;
    defer if (open_session) session.close();
    const list = switch (session.tools()) {
        .ok => |ts| ts,
        .err => |m| {
            _ = mcp.noteServerFailure(ctx.io, ctx.a, srv.name, revision, m);
            return .{ .err = std.fmt.allocPrint(ctx.a, "{s}: MCP server '{s}' failed: {s}", .{ exposed, srv.name, providersTake(m, 2000) }) catch "MCP server failed" };
        },
    };
    var found_tool: ?[]const u8 = null;
    var accepted: usize = 0;
    var inspected: usize = 0;
    for (list) |raw| {
        if (inspected >= MAX_MCP_TOOLS_PER_SERVER * 4 or accepted >= MAX_MCP_TOOLS_PER_SERVER) break;
        inspected += 1;
        const mt = projectMcpTool(ctx.a, srv.name, raw) orelse continue;
        accepted += 1;
        if (std.mem.eql(u8, mt.exposed, exposed)) {
            found_tool = mt.tool;
            break;
        }
    }
    mcp.noteServerReady(ctx.io, srv.name, revision, accepted);
    const tool_name = found_tool orelse return .not_found;
    var call_res = session.call(tool_name, args);
    if (call_res == .err and mcp.isTransportFailure(call_res.err)) {
        session.close();
        open_session = false;
        switch (mcp.openSession(ctx.io, ctx.a, srv.name, srv.spec, 30.0)) {
            .ok => |s2| {
                session = s2;
                open_session = true;
                call_res = session.call(tool_name, args);
            },
            .err => |re| {
                _ = mcp.noteServerFailure(ctx.io, ctx.a, srv.name, revision, re);
                return .{ .err = std.fmt.allocPrint(ctx.a, "{s}: MCP server '{s}' reconnect failed: {s}", .{ exposed, srv.name, providersTake(re, 2000) }) catch "MCP reconnect failed" };
            },
        }
    }
    switch (call_res) {
        .ok => |result| {
            const text = mcp.resultText(ctx.io, ctx.a, result, ctx.out_dir);
            const is_err = JS.flag(result, "isError", false);
            return .{ .ok = .{ .text = if (text.len == 0) "(empty MCP result)" else text, .is_error = is_err } };
        },
        .err => |m| {
            if (mcp.isTransportFailure(m)) {
                _ = mcp.noteServerFailure(ctx.io, ctx.a, srv.name, revision, m);
                return .{ .err = std.fmt.allocPrint(ctx.a, "{s}: MCP server '{s}' failed during tool call: {s}", .{ exposed, srv.name, providersTake(m, 2000) }) catch "MCP server failed" };
            }
            return .{ .err = std.fmt.allocPrint(ctx.a, "{s}: MCP tool '{s}' failed: {s}", .{ exposed, tool_name, providersTake(m, 2000) }) catch "MCP tool failed" };
        },
    }
}

fn callMcpTool(ctx: Context, name: []const u8, args: J) Result {
    const st = ctx.settings_j orelse return errFmt(ctx.a, "{s}: MCP tools are not configured", .{name});
    const all_servers = mcp.servers(ctx.a, st) catch return errFmt(ctx.a, "{s}: cannot read MCP servers", .{name});
    var matched_server = false;
    var disabled_name: ?[]const u8 = null;
    var first_error: ?[]const u8 = null;
    for (all_servers) |srv| {
        const clean_server = sanitizeName(ctx.a, srv.name) catch continue;
        const prefix = std.fmt.allocPrint(ctx.a, "mcp__{s}__", .{clean_server}) catch continue;
        if (!std.mem.startsWith(u8, name, prefix)) continue;
        matched_server = true;
        if (mcp.isDisabled(srv.spec)) {
            if (disabled_name == null) disabled_name = srv.name;
            continue;
        }
        const revision = mcp.serverRevision(ctx.a, srv.name, srv.spec) catch "";
        switch (callOneMcpServer(ctx, srv, name, args, revision)) {
            .ok => |r| return r,
            .not_found => {},
            .err => |m| {
                if (first_error == null) first_error = m;
            },
        }
    }
    if (first_error) |m| return .{ .text = m, .is_error = true };
    if (disabled_name) |srv_name| return errFmt(ctx.a, "{s}: MCP server '{s}' is disabled", .{ name, srv_name });
    if (!matched_server) return errFmt(ctx.a, "{s}: MCP tool not found on any configured server", .{name});
    return errFmt(ctx.a, "{s}: MCP tool not found on its configured server", .{name});
}

fn fileExists(ctx: Context, path: []const u8) bool {
    return fsutil.exists(ctx.io, path) and !fsutil.isDir(ctx.io, path);
}

fn ensureWritable(ctx: Context) ?Result {
    if (ctx.read_only) return errFmt(ctx.a, "this agent workspace is read-only", .{});
    return null;
}

fn toolRead(ctx: Context, args: J) Result {
    const rel = argString(args, "path") orelse return errFmt(ctx.a, "read: missing path", .{});
    const full = switch (resolvePath(ctx, rel, true)) {
        .ok => |p| p,
        .err => |m| return errFmt(ctx.a, "read: {s}: {s}", .{ rel, m }),
    };
    if (fsutil.isDir(ctx.io, full)) return errFmt(ctx.a, "read: {s} is a directory (use ls or glob)", .{rel});
    const st = Io.Dir.cwd().statFile(ctx.io, full, .{}) catch return errFmt(ctx.a, "read: {s} cannot be read", .{rel});
    if (st.size > MAX_READ_BYTES) return errFmt(ctx.a, "read: {s} is {d} bytes; bounded read limit is {d} bytes (use bash for huge files)", .{ rel, st.size, MAX_READ_BYTES });
    const raw = fsutil.readFileNoLimit(ctx.io, ctx.a, full) orelse return errFmt(ctx.a, "read: {s} cannot be read", .{rel});
    for (raw[0..@min(raw.len, 4096)]) |c| if (c == 0) return errFmt(ctx.a, "read: {s} looks binary (NUL byte); not shown", .{rel});
    const offset_raw = JS.intField(args, "offset");
    const offset: usize = if (offset_raw > 0) @intCast(offset_raw) else 1;
    const limit_raw = JS.intField(args, "limit");
    const limit: usize = if (limit_raw > 0) @min(@as(usize, @intCast(limit_raw)), 5000) else 200;
    var max_chars: usize = MAX_READ_CHARS;
    if (JS.get(args, "max_chars")) |v| {
        if (JS.number(v)) |n| {
            const upper: f64 = @floatFromInt(MAX_READ_CHARS);
            const clamped: f64 = if (n < 100.0) 100.0 else if (n > upper) upper else n;
            max_chars = @intFromFloat(clamped);
        }
    }
    if (max_chars == 0) max_chars = MAX_READ_CHARS;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(ctx.a);
    var line_no: usize = 1;
    var shown: usize = 0;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line0| : (line_no += 1) {
        if (line_no < offset) continue;
        if (shown >= limit) break;
        const line = std.mem.trimEnd(u8, line0, "\r");
        const add = std.fmt.allocPrint(ctx.a, "{d}: {s}\n", .{ line_no, line }) catch return errFmt(ctx.a, "read: out of memory", .{});
        if (out.items.len + add.len > max_chars) {
            if (out.items.len == 0) {
                const take = compaction.utf8Take(add, max_chars);
                out.appendSlice(ctx.a, take) catch {};
            }
            break;
        }
        if (out.items.len + add.len > MAX_READ_CHARS) break;
        out.appendSlice(ctx.a, add) catch return errFmt(ctx.a, "read: out of memory", .{});
        shown += 1;
    }
    const total_lines = if (raw.len == 0) 0 else std.mem.count(u8, raw, "\n") + (if (raw[raw.len - 1] == '\n') @as(usize, 0) else 1);
    return .{ .text = std.fmt.allocPrint(ctx.a, "[read {s} lines {d}-{d} of {d}]\n{s}", .{ rel, offset, offset + shown -| 1, total_lines, out.items }) catch out.items };
}

fn toolWrite(ctx: Context, args: J) Result {
    if (ensureWritable(ctx)) |e| return e;
    const rel = argString(args, "path") orelse return errFmt(ctx.a, "write: missing path", .{});
    const content = argString(args, "content") orelse return errFmt(ctx.a, "write: missing content", .{});
    if (content.len > 2 * 1024 * 1024) return errFmt(ctx.a, "write: content is too large ({d} bytes)", .{content.len});
    const full = switch (resolvePath(ctx, rel, false)) {
        .ok => |p| p,
        .err => |m| return errFmt(ctx.a, "write: {s}: {s}", .{ rel, m }),
    };
    const exists = fileExists(ctx, full);
    if (exists) {
        const cur = fsutil.readFileNoLimit(ctx.io, ctx.a, full) orelse "";
        const cur_sha = core.sha256Hex(ctx.a, cur) catch "";
        if (JS.string(args, "expected_sha256")) |expected| {
            if (!std.mem.eql(u8, expected, cur_sha)) return errFmt(ctx.a, "write: stale precondition for {s}: expected {s}, current {s}", .{ rel, expected, cur_sha });
        }
    } else if (JS.string(args, "expected_sha256")) |expected| {
        if (!std.mem.eql(u8, expected, "absent") and expected.len != 0) return errFmt(ctx.a, "write: {s} does not exist; expected_sha256 was {s}", .{ rel, expected });
    }
    fsutil.atomicWrite(ctx.io, ctx.a, full, content, null) catch |e| return errFmt(ctx.a, "write: cannot write {s}: {s}", .{ rel, @errorName(e) });
    const sha = core.sha256Hex(ctx.a, content) catch "";
    return okFmt(ctx.a, "wrote {s} ({d} bytes, sha256 {s})", .{ rel, content.len, sha });
}

fn replaceAll(ctx: Context, hay: []const u8, needle: []const u8, replacement: []const u8, all: bool) !struct { text: []u8, count: usize } {
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    var count: usize = 0;
    while (std.mem.indexOfPos(u8, hay, pos, needle)) |idx| {
        count += 1;
        if (!all and count > 1) break;
        try out.appendSlice(ctx.a, hay[pos..idx]);
        try out.appendSlice(ctx.a, replacement);
        pos = idx + needle.len;
        if (!all) break;
    }
    try out.appendSlice(ctx.a, hay[pos..]);
    return .{ .text = try out.toOwnedSlice(ctx.a), .count = count };
}

fn toolEdit(ctx: Context, args: J) Result {
    if (ensureWritable(ctx)) |e| return e;
    const rel = argString(args, "path") orelse return errFmt(ctx.a, "edit: missing path", .{});
    const old = argString(args, "old_string") orelse return errFmt(ctx.a, "edit: missing old_string", .{});
    const new = argString(args, "new_string") orelse return errFmt(ctx.a, "edit: missing new_string", .{});
    if (old.len == 0) return errFmt(ctx.a, "edit: old_string must not be empty", .{});
    if (std.mem.eql(u8, old, new)) return errFmt(ctx.a, "edit: old_string and new_string are identical", .{});
    const full = switch (resolvePath(ctx, rel, true)) {
        .ok => |p| p,
        .err => |m| return errFmt(ctx.a, "edit: {s}: {s}", .{ rel, m }),
    };
    if (!fileExists(ctx, full)) return errFmt(ctx.a, "edit: {s} is not a regular file", .{rel});
    const raw = fsutil.readFileNoLimit(ctx.io, ctx.a, full) orelse return errFmt(ctx.a, "edit: cannot read {s}", .{rel});
    const sha = core.sha256Hex(ctx.a, raw) catch "";
    if (JS.string(args, "expected_sha256")) |expected| {
        if (!std.mem.eql(u8, expected, sha)) return errFmt(ctx.a, "edit: stale precondition for {s}: expected {s}, current {s}", .{ rel, expected, sha });
    }
    const replace_all = argBool(args, "replace_all", false);
    const first = std.mem.indexOf(u8, raw, old) orelse return errFmt(ctx.a, "edit: old_string was not found in {s}", .{rel});
    if (!replace_all) {
        if (std.mem.indexOfPos(u8, raw, first + old.len, old) != null) return errFmt(ctx.a, "edit: old_string matches more than once in {s}; provide more context or set replace_all", .{rel});
    }
    const rep = replaceAll(ctx, raw, old, new, replace_all) catch return errFmt(ctx.a, "edit: out of memory", .{});
    if (rep.count == 0) return errFmt(ctx.a, "edit: old_string was not found in {s}", .{rel});
    fsutil.atomicWrite(ctx.io, ctx.a, full, rep.text, null) catch |e| return errFmt(ctx.a, "edit: cannot write {s}: {s}", .{ rel, @errorName(e) });
    const nsha = core.sha256Hex(ctx.a, rep.text) catch "";
    return okFmt(ctx.a, "edited {s} ({d} replacement(s), sha256 {s})", .{ rel, rep.count, nsha });
}

fn compareName(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn toolLs(ctx: Context, args: J) Result {
    const rel = argString(args, "path") orelse ".";
    const full = switch (resolvePath(ctx, rel, true)) {
        .ok => |p| p,
        .err => |m| return errFmt(ctx.a, "ls: {s}: {s}", .{ rel, m }),
    };
    if (!fsutil.isDir(ctx.io, full)) return errFmt(ctx.a, "ls: {s} is not a directory", .{rel});
    var d = Io.Dir.cwd().openDir(ctx.io, full, .{ .iterate = true }) catch return errFmt(ctx.a, "ls: cannot open {s}", .{rel});
    defer d.close(ctx.io);
    var entries: std.ArrayList([]const u8) = .empty;
    defer entries.deinit(ctx.a);
    var it = d.iterate();
    while (it.next(ctx.io) catch null) |e| {
        if (entries.items.len >= MAX_LS_ENTRIES) break;
        const line = if (e.kind == .directory)
            std.fmt.allocPrint(ctx.a, "{s}/", .{e.name}) catch e.name
        else
            ctx.a.dupe(u8, e.name) catch e.name;
        entries.append(ctx.a, line) catch {};
    }
    std.mem.sort([]const u8, entries.items, {}, compareName);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(ctx.a);
    for (entries.items) |e| {
        out.appendSlice(ctx.a, e) catch {};
        out.append(ctx.a, '\n') catch {};
    }
    if (entries.items.len >= MAX_LS_ENTRIES) out.appendSlice(ctx.a, "…[listing capped]\n") catch {};
    return .{ .text = std.fmt.allocPrint(ctx.a, "[ls {s}]\n{s}", .{ rel, out.items }) catch out.items };
}

const Walk = struct {
    ctx: Context,
    root: []const u8,
    files: std.ArrayList([]const u8) = .empty,
    visited: usize = 0,
    max_depth: usize = 24,

    fn run(self: *Walk, dir: []const u8, rel_dir: []const u8, depth: usize) void {
        if (depth > self.max_depth or self.visited >= MAX_WALK_FILES or self.files.items.len >= MAX_WALK_FILES) return;
        var d = Io.Dir.cwd().openDir(self.ctx.io, dir, .{ .iterate = true }) catch return;
        defer d.close(self.ctx.io);
        var it = d.iterate();
        while (it.next(self.ctx.io) catch null) |e| {
            if (self.visited >= MAX_WALK_FILES or self.files.items.len >= MAX_WALK_FILES) return;
            if (std.mem.eql(u8, e.name, ".git") or std.mem.eql(u8, e.name, ".state") or std.mem.eql(u8, e.name, "node_modules")) continue;
            const rel = if (rel_dir.len == 0)
                self.ctx.a.dupe(u8, e.name) catch continue
            else
                std.fmt.allocPrint(self.ctx.a, "{s}/{s}", .{ rel_dir, e.name }) catch continue;
            const full = std.fs.path.join(self.ctx.a, &.{ dir, e.name }) catch continue;
            self.visited += 1;
            switch (e.kind) {
                .directory => self.run(full, rel, depth + 1),
                .file, .sym_link => {
                    if (e.kind == .sym_link) {
                        const canon = fsutil.canonicalize(self.ctx.io, self.ctx.a, full);
                        if (!inRoot(self.root, canon)) continue;
                    }
                    self.files.append(self.ctx.a, rel) catch {};
                },
                else => {},
            }
        }
    }
};

fn toolGlob(ctx: Context, args: J) Result {
    const pattern = argString(args, "pattern") orelse return errFmt(ctx.a, "glob: missing pattern", .{});
    if (pattern.len > 512) return errFmt(ctx.a, "glob: pattern is too long", .{});
    const rel = argString(args, "path") orelse ".";
    const full = switch (resolvePath(ctx, rel, true)) {
        .ok => |p| p,
        .err => |m| return errFmt(ctx.a, "glob: {s}: {s}", .{ rel, m }),
    };
    if (!fsutil.isDir(ctx.io, full)) return errFmt(ctx.a, "glob: {s} is not a directory", .{rel});
    const root = fsutil.canonicalize(ctx.io, ctx.a, full);
    var walk = Walk{ .ctx = ctx, .root = root };
    defer walk.files.deinit(ctx.a);
    walk.run(full, "", 0);
    var matches: std.ArrayList([]const u8) = .empty;
    defer matches.deinit(ctx.a);
    const pattern_has_slash = std.mem.indexOfScalar(u8, pattern, '/') != null;
    for (walk.files.items) |f| {
        const hit = shellenv.fnmatch(f, pattern) or (!pattern_has_slash and shellenv.fnmatch(std.fs.path.basename(f), pattern));
        if (hit) matches.append(ctx.a, f) catch {};
    }
    std.mem.sort([]const u8, matches.items, {}, compareName);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(ctx.a);
    for (matches.items) |m| {
        out.appendSlice(ctx.a, m) catch {};
        out.append(ctx.a, '\n') catch {};
    }
    return .{ .text = std.fmt.allocPrint(ctx.a, "[glob {s}: {d} match(es), {d} file(s) scanned]\n{s}", .{ pattern, matches.items.len, walk.visited, out.items }) catch out.items };
}

// ---- bounded regex subset ----------------------------------------------------------------------------------- //

const Rx = struct {
    pat: []const u8,
    text: []const u8,
    ci: bool,
    steps: usize = 0,
    limit: usize = 200_000,

    fn lower(self: *Rx, c: u8) u8 {
        return if (self.ci) std.ascii.toLower(c) else c;
    }

    fn matchClass(self: *Rx, class_bytes: []const u8, c: u8) bool {
        var i: usize = 0;
        var negate = false;
        if (i < class_bytes.len and class_bytes[i] == '^') {
            negate = true;
            i += 1;
        }
        var hit = false;
        while (i < class_bytes.len) : (i += 1) {
            if (i + 2 < class_bytes.len and class_bytes[i + 1] == '-') {
                const lo = if (self.ci) std.ascii.toLower(class_bytes[i]) else class_bytes[i];
                const hi = if (self.ci) std.ascii.toLower(class_bytes[i + 2]) else class_bytes[i + 2];
                const cc = if (self.ci) std.ascii.toLower(c) else c;
                if (cc >= lo and cc <= hi) hit = true;
                i += 2;
            } else {
                if (self.lower(class_bytes[i]) == self.lower(c)) hit = true;
            }
        }
        return if (negate) !hit else hit;
    }

    fn matchAtom(self: *Rx, pat: []const u8, pos: *usize, c: u8) bool {
        if (pos.* >= pat.len) return false;
        const ch = pat[pos.*];
        if (ch == '.') {
            pos.* += 1;
            return c != '\n';
        }
        if (ch == '[') {
            if (std.mem.indexOfScalarPos(u8, pat, pos.* + 1, ']')) |end| {
                const hit = self.matchClass(pat[pos.* + 1 .. end], c);
                pos.* = end + 1;
                return hit;
            }
            pos.* += 1;
            return c == '[';
        }
        if (ch == '\\' and pos.* + 1 < pat.len) {
            pos.* += 2;
            return switch (pat[pos.* - 1]) {
                'd' => std.ascii.isDigit(c),
                'w' => std.ascii.isAlphanumeric(c) or c == '_',
                's' => std.ascii.isWhitespace(c),
                else => |lit| self.lower(lit) == self.lower(c),
            };
        }
        pos.* += 1;
        return self.lower(ch) == self.lower(c);
    }

    fn atomLen(pat: []const u8, start: usize) usize {
        if (start >= pat.len) return 1;
        if (pat[start] == '[') {
            if (std.mem.indexOfScalarPos(u8, pat, start + 1, ']')) |end| return end - start + 1;
            return 1;
        }
        if (pat[start] == '\\' and start + 1 < pat.len) return 2;
        return 1;
    }

    fn matchSeq(self: *Rx, pat: []const u8, p_in: usize, t: usize, anchored_end: bool) bool {
        self.steps += 1;
        if (self.steps > self.limit) return false;
        if (p_in >= pat.len) {
            if (anchored_end) return t == self.text.len;
            return true;
        }
        const alen = atomLen(pat, p_in);
        const after = p_in + alen;
        const quant: u8 = if (after < pat.len) pat[after] else 0;
        if (quant == '*' or quant == '+' or quant == '?') {
            const next = after + 1;
            if (quant == '?' or quant == '*') {
                if (self.matchSeq(pat, next, t, anchored_end)) return true;
            }
            // Greedy tail: consume repeated atom, then retry remainder.
            var cur = t;
            var count: usize = 0;
            while (cur < self.text.len) {
                var tmp = p_in;
                if (!self.matchAtom(pat, &tmp, self.text[cur])) break;
                cur += 1;
                count += 1;
                if (quant == '?') break;
                if (count > 10_000) break;
                if (self.matchSeq(pat, next, cur, anchored_end)) return true;
            }
            if (quant == '+' and count == 0) return false;
            return self.matchSeq(pat, next, cur, anchored_end);
        }
        if (t >= self.text.len) return false;
        var tmp = p_in;
        if (!self.matchAtom(pat, &tmp, self.text[t])) return false;
        return self.matchSeq(pat, tmp, t + 1, anchored_end);
    }

    fn anyMatch(self: *Rx) bool {
        var pat = self.pat;
        var anchored_start = false;
        var anchored_end = false;
        if (pat.len > 0 and pat[0] == '^') {
            anchored_start = true;
            pat = pat[1..];
        }
        if (pat.len > 0 and pat[pat.len - 1] == '$' and !(pat.len >= 2 and pat[pat.len - 2] == '\\')) {
            anchored_end = true;
            pat = pat[0 .. pat.len - 1];
        }
        if (anchored_start) return self.matchSeq(pat, 0, 0, anchored_end);
        var start: usize = 0;
        while (start <= self.text.len) : (start += 1) {
            self.steps = 0;
            if (self.matchSeq(pat, 0, start, anchored_end)) return true;
        }
        return false;
    }
};

pub fn regexMatch(a: Allocator, pat: []const u8, text: []const u8, case_insensitive: bool) bool {
    var ctx = Rx{ .pat = pat, .text = text, .ci = case_insensitive };
    _ = a;
    return ctx.anyMatch();
}

fn toolGrep(ctx: Context, args: J) Result {
    const pattern = argString(args, "pattern") orelse return errFmt(ctx.a, "grep: missing pattern", .{});
    if (pattern.len == 0 or pattern.len > 1024) return errFmt(ctx.a, "grep: pattern must be 1..1024 bytes", .{});
    const rel = argString(args, "path") orelse ".";
    const full = switch (resolvePath(ctx, rel, true)) {
        .ok => |p| p,
        .err => |m| return errFmt(ctx.a, "grep: {s}: {s}", .{ rel, m }),
    };
    const use_regex = argBool(args, "regex", false);
    const ci = argBool(args, "case_insensitive", false);
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.a);
    var scan_map: std.ArrayList([]const u8) = .empty;
    defer scan_map.deinit(ctx.a);
    if (fsutil.isDir(ctx.io, full)) {
        var walk = Walk{ .ctx = ctx, .root = fsutil.canonicalize(ctx.io, ctx.a, full) };
        defer walk.files.deinit(ctx.a);
        walk.run(full, "", 0);
        for (walk.files.items) |f| {
            const abs = std.fs.path.join(ctx.a, &.{ full, f }) catch continue;
            scan_map.append(ctx.a, abs) catch {};
            files.append(ctx.a, f) catch {};
        }
    } else {
        scan_map.append(ctx.a, full) catch {};
        files.append(ctx.a, rel) catch {};
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(ctx.a);
    var matches: usize = 0;
    for (files.items, scan_map.items) |display, abs| {
        if (matches >= MAX_GREP_MATCHES or out.items.len >= MAX_READ_CHARS) break;
        const st = Io.Dir.cwd().statFile(ctx.io, abs, .{}) catch continue;
        if (st.size > 1024 * 1024) continue;
        const raw = fsutil.readFileNoLimit(ctx.io, ctx.a, abs) orelse continue;
        for (raw[0..@min(raw.len, 4096)]) |c| if (c == 0) break;
        var binary = false;
        for (raw[0..@min(raw.len, 4096)]) |c| if (c == 0) {
            binary = true;
        };
        if (binary) continue;
        var line_no: usize = 0;
        var it = std.mem.splitScalar(u8, raw, '\n');
        while (it.next()) |line0| {
            line_no += 1;
            const line = std.mem.trimEnd(u8, line0, "\r");
            const hit = if (use_regex) regexMatch(ctx.a, pattern, line, ci) else blk: {
                if (ci) {
                    const low_line = std.ascii.allocLowerString(ctx.a, line) catch line;
                    const low_pat = std.ascii.allocLowerString(ctx.a, pattern) catch pattern;
                    break :blk std.mem.indexOf(u8, low_line, low_pat) != null;
                }
                break :blk std.mem.indexOf(u8, line, pattern) != null;
            };
            if (!hit) continue;
            const row = std.fmt.allocPrint(ctx.a, "{s}:{d}:{s}\n", .{ display, line_no, providersTake(line, 1000) }) catch continue;
            if (out.items.len + row.len > MAX_READ_CHARS) break;
            out.appendSlice(ctx.a, row) catch {};
            matches += 1;
            if (matches >= MAX_GREP_MATCHES) break;
        }
    }
    return .{ .text = std.fmt.allocPrint(ctx.a, "[grep {s}: {d} match(es) in {d} file(s)]\n{s}", .{ pattern, matches, files.items.len, out.items }) catch out.items };
}

// ---- Git tools ---------------------------------------------------------------------------------------------- //

const GitOut = union(enum) { ok: []const u8, err: []const u8 };

fn runGit(ctx: Context, extra: []const []const u8) GitOut {
    var env_map = std.process.Environ.createMap(env.current, ctx.a) catch return .{ .err = "cannot read environment" };
    defer env_map.deinit();
    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(ctx.a);
    for (env_map.keys()) |k| if (std.mem.startsWith(u8, k, "GIT_")) keys.append(ctx.a, k) catch {};
    for (keys.items) |k| _ = env_map.array_hash_map.fetchOrderedRemove(k);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(ctx.a);
    argv.appendSlice(ctx.a, &.{ "git", "-c", "core.fsmonitor=false", "-c", "core.quotepath=false", "-c", "core.hooksPath=/dev/null", "-c", "protocol.ext.allow=never", "-c", "commit.gpgsign=false" }) catch return .{ .err = "out of memory" };
    for (extra) |x| argv.append(ctx.a, x) catch return .{ .err = "out of memory" };
    const root = fsutil.canonicalize(ctx.io, ctx.a, ctx.root);
    const res = std.process.run(ctx.a, ctx.io, .{
        .argv = argv.items,
        .cwd = .{ .path = root },
        .environ_map = &env_map,
        .stdout_limit = .limited(2_000_000),
        .stderr_limit = .limited(64_000),
    }) catch |e| return .{ .err = std.fmt.allocPrint(ctx.a, "git could not run: {s}", .{@errorName(e)}) catch "git could not run" };
    if (res.term != .exited or res.term.exited != 0) {
        const stderr = std.mem.trim(u8, res.stderr, " \t\r\n");
        const stdout = std.mem.trim(u8, res.stdout, " \t\r\n");
        return .{ .err = providersTake(if (stderr.len != 0) stderr else if (stdout.len != 0) stdout else "git failed", 3000) };
    }
    return .{ .ok = res.stdout };
}

fn toolGitStatus(ctx: Context, args: J) Result {
    _ = args;
    switch (runGit(ctx, &.{ "status", "--porcelain=v1", "-b" })) {
        .ok => |out| {
            const trimmed = std.mem.trimEnd(u8, out, "\n");
            return .{ .text = if (trimmed.len == 0) "(clean)" else providersTake(trimmed, MAX_READ_CHARS) };
        },
        .err => |m| return errFmt(ctx.a, "git_status: {s}", .{m}),
    }
}

fn toolGitDiff(ctx: Context, args: J) Result {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(ctx.a);
    argv.appendSlice(ctx.a, &.{ "--no-pager", "diff", "--no-color" }) catch return errFmt(ctx.a, "git_diff: out of memory", .{});
    if (argBool(args, "staged", false)) argv.append(ctx.a, "--cached") catch {};
    if (argString(args, "path")) |rel| {
        const resolved = switch (resolvePath(ctx, rel, true)) {
            .ok => |p| p,
            .err => |m| return errFmt(ctx.a, "git_diff: {s}", .{m}),
        };
        const root = fsutil.canonicalize(ctx.io, ctx.a, ctx.root);
        const rel_clean = if (std.mem.startsWith(u8, resolved, root)) std.mem.trimStart(u8, resolved[root.len..], "/") else rel;
        argv.appendSlice(ctx.a, &.{ "--", rel_clean }) catch {};
    }
    switch (runGit(ctx, argv.items)) {
        .ok => |out| {
            if (std.mem.trim(u8, out, " \t\r\n").len == 0) return .{ .text = "(no diff)" };
            const shown = compaction.utf8Take(out, MAX_READ_CHARS);
            return .{ .text = std.fmt.allocPrint(ctx.a, "[git_diff {d} chars, shown {d}]\n{s}", .{ out.len, compaction.utf8Len(shown), shown }) catch shown };
        },
        .err => |m| return errFmt(ctx.a, "git_diff: {s}", .{m}),
    }
}

fn toolGitCommit(ctx: Context, args: J) Result {
    if (ensureWritable(ctx)) |e| return e;
    const message = argString(args, "message") orelse return errFmt(ctx.a, "git_commit: missing message", .{});
    const trimmed = std.mem.trim(u8, message, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 2000) return errFmt(ctx.a, "git_commit: message must be 1..2000 characters", .{});
    if (argBool(args, "stage_all", false)) {
        switch (runGit(ctx, &.{ "add", "-A" })) {
            .ok => {},
            .err => |m| return errFmt(ctx.a, "git_commit: cannot stage changes: {s}", .{m}),
        }
    }
    if (JS.get(args, "stage_paths")) |sp| if (sp == .array) {
        for (sp.array.items) |pv| {
            const rel = JS.strOf(pv) orelse return errFmt(ctx.a, "git_commit: stage_paths must contain strings", .{});
            const resolved = switch (resolvePath(ctx, rel, false)) {
                .ok => |p| p,
                .err => |m| return errFmt(ctx.a, "git_commit: {s}: {s}", .{ rel, m }),
            };
            const root = fsutil.canonicalize(ctx.io, ctx.a, ctx.root);
            const rel_clean = if (std.mem.startsWith(u8, resolved, root)) std.mem.trimStart(u8, resolved[root.len..], "/") else rel;
            switch (runGit(ctx, &.{ "add", "--", rel_clean })) {
                .ok => {},
                .err => |m| return errFmt(ctx.a, "git_commit: cannot stage {s}: {s}", .{ rel, m }),
            }
        }
    };
    switch (runGit(ctx, &.{ "diff", "--cached", "--quiet" })) {
        .ok => return errFmt(ctx.a, "git_commit: nothing is staged", .{}),
        .err => {},
    }
    switch (runGit(ctx, &.{ "commit", "-m", trimmed })) {
        .ok => |out| return .{ .text = std.fmt.allocPrint(ctx.a, "[git_commit]\n{s}", .{providersTake(out, 4000)}) catch out },
        .err => |m| return errFmt(ctx.a, "git_commit: {s}", .{m}),
    }
}

pub fn execute(ctx: Context, name: []const u8, args_in: J) Result {
    if (name.len == 0 or name.len > 200) return errFmt(ctx.a, "tool name is invalid", .{});
    const args: J = if (args_in == .object) args_in else return errFmt(ctx.a, "{s}: arguments must be a JSON object", .{name});
    if (std.mem.eql(u8, name, "read")) return toolRead(ctx, args);
    if (std.mem.eql(u8, name, "write")) return toolWrite(ctx, args);
    if (std.mem.eql(u8, name, "edit")) return toolEdit(ctx, args);
    if (std.mem.eql(u8, name, "ls")) return toolLs(ctx, args);
    if (std.mem.eql(u8, name, "glob")) return toolGlob(ctx, args);
    if (std.mem.eql(u8, name, "grep")) return toolGrep(ctx, args);
    if (std.mem.eql(u8, name, "git_status")) return toolGitStatus(ctx, args);
    if (std.mem.eql(u8, name, "git_diff")) return toolGitDiff(ctx, args);
    if (std.mem.eql(u8, name, "git_commit")) return toolGitCommit(ctx, args);
    if (isMcpName(name)) return callMcpTool(ctx, name, args);
    return errFmt(ctx.a, "unknown tool {s}", .{name});
}

pub fn validateArgs(a: Allocator, name: []const u8, args: J) !?[]u8 {
    if (!isBuiltin(name)) return null;
    if (args != .object) return try std.fmt.allocPrint(a, "{s}: arguments must be a JSON object", .{name});
    const required: []const []const u8 = if (std.mem.eql(u8, name, "write"))
        &.{ "path", "content" }
    else if (std.mem.eql(u8, name, "edit"))
        &.{ "path", "old_string", "new_string" }
    else if (std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "git_diff"))
        &.{if (std.mem.eql(u8, name, "read")) "path" else "message"}
    else if (std.mem.eql(u8, name, "glob") or std.mem.eql(u8, name, "grep"))
        &.{"pattern"}
    else if (std.mem.eql(u8, name, "git_commit"))
        &.{"message"}
    else
        &.{};
    if (std.mem.eql(u8, name, "read")) {
        if (JS.string(args, "path") == null) return try a.dupe(u8, "read: missing or invalid argument(s) path; nothing was run");
    }
    for (required) |k| {
        if (JS.get(args, k) == null or (k.len != 0 and JS.get(args, k).? == .null)) return try std.fmt.allocPrint(a, "{s}: missing required argument(s) {s}; nothing was run", .{ name, k });
    }
    return null;
}

test "tool schemas default off and extended on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try schemas(a, "tester", false, &.{}, "/tmp");
    try std.testing.expectEqual(@as(usize, 0), base.array.items.len);
    const ext = try schemas(a, "tester", true, &.{}, "/tmp");
    try std.testing.expect(ext.array.items.len >= 9);
}

test "typed read write edit ls glob grep and escape rejection" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = "/tmp/zhand-tools-test";
    fsutil.removeTree(io, root);
    fsutil.makePath(io, root);
    defer fsutil.removeTree(io, root);
    const ctx = Context{ .io = io, .a = a, .root = root };
    var args = JS.obj();
    try JS.putStr(a, &args, "path", "a.txt");
    try JS.putStr(a, &args, "content", "hello\nworld\nhello\n");
    const wr = execute(ctx, "write", args);
    try std.testing.expect(!wr.is_error);
    var eargs = JS.obj();
    try JS.putStr(a, &eargs, "path", "a.txt");
    try JS.putStr(a, &eargs, "old_string", "hello");
    try JS.putStr(a, &eargs, "new_string", "hi");
    const amb = execute(ctx, "edit", eargs);
    try std.testing.expect(amb.is_error);
    try JS.putBool(a, &eargs, "replace_all", true);
    const ed = execute(ctx, "edit", eargs);
    try std.testing.expect(!ed.is_error);
    var rargs = JS.obj();
    try JS.putStr(a, &rargs, "path", "a.txt");
    const rd = execute(ctx, "read", rargs);
    try std.testing.expect(std.mem.indexOf(u8, rd.text, "hi") != null);
    var gargs = JS.obj();
    try JS.putStr(a, &gargs, "pattern", "*.txt");
    const gl = execute(ctx, "glob", gargs);
    try std.testing.expect(std.mem.indexOf(u8, gl.text, "a.txt") != null);
    var sargs = JS.obj();
    try JS.putStr(a, &sargs, "pattern", "^h[io]$");
    try JS.putBool(a, &sargs, "regex", true);
    const gr = execute(ctx, "grep", sargs);
    try std.testing.expect(std.mem.indexOf(u8, gr.text, "a.txt:1:hi") != null);
    var esc = JS.obj();
    try JS.putStr(a, &esc, "path", "../escape.txt");
    try JS.putStr(a, &esc, "content", "nope");
    try std.testing.expect(execute(ctx, "write", esc).is_error);
}

test "parallel_read set contains only pure read builtins" {
    for ([_][]const u8{ "read", "ls", "glob", "grep", "git_status", "git_diff" }) |name| {
        try std.testing.expect(isParallelRead(name));
    }
    for ([_][]const u8{ "write", "edit", "git_commit", "bash", "spawn_agent", "mcp__s__read", "" }) |name| {
        try std.testing.expect(!isParallelRead(name));
    }
}

test "MCP descriptor validation bounds names, schemas, and malicious descriptors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const long_desc = try a.alloc(u8, 5000);
    @memset(long_desc, 'd');
    long_desc[0] = 0x01;
    std.mem.copyForwards(u8, long_desc[1..7], "danger");
    var raw = JS.obj();
    try JS.putStr(a, &raw, "name", "../danger");
    try JS.putStr(a, &raw, "description", long_desc);
    var schema = JS.obj();
    var raw_props = JS.obj();
    var text_schema = JS.obj();
    try JS.putStr(a, &text_schema, "type", "string");
    try JS.put(a, &raw_props, "text", text_schema);
    try JS.put(a, &schema, "properties", raw_props);
    try JS.put(a, &raw, "inputSchema", schema);
    const good = projectMcpTool(a, "srv", raw) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("mcp__srv__.._danger", good.exposed);
    try std.testing.expectEqualStrings("object", JS.string(good.schema, "type").?);
    try std.testing.expect(good.description.len <= "[MCP server srv] ".len + MAX_MCP_DESCRIPTION_CHARS);
    try std.testing.expect(std.mem.indexOfScalar(u8, good.description, 0x01) == null);
    try std.testing.expect(std.mem.indexOf(u8, good.description, "danger") != null);

    var bad_type = JS.clone(a, raw) catch return error.TestUnexpectedResult;
    try JS.putStr(a, &bad_type, "name", "bad_type");
    try JS.putStr(a, &schema, "type", "string");
    try JS.put(a, &bad_type, "inputSchema", schema);
    try std.testing.expect(projectMcpTool(a, "srv", bad_type) == null);
    try JS.putStr(a, &schema, "type", "object");

    var non_object = JS.clone(a, raw) catch return error.TestUnexpectedResult;
    try JS.putStr(a, &non_object, "name", "non_object");
    try JS.put(a, &non_object, "inputSchema", JS.str("not a schema"));
    try std.testing.expect(projectMcpTool(a, "srv", non_object) == null);

    var ref_schema = JS.obj();
    try JS.putStr(a, &ref_schema, "type", "object");
    var ref_props = JS.obj();
    var ref_child = JS.obj();
    try JS.putStr(a, &ref_child, "$ref", "file:///etc/passwd");
    try JS.put(a, &ref_props, "x", ref_child);
    try JS.put(a, &ref_schema, "properties", ref_props);
    var remote_ref = JS.clone(a, raw) catch return error.TestUnexpectedResult;
    try JS.putStr(a, &remote_ref, "name", "remote_ref");
    try JS.put(a, &remote_ref, "inputSchema", ref_schema);
    try std.testing.expect(projectMcpTool(a, "srv", remote_ref) == null);

    var deep: J = JS.obj();
    try JS.putStr(a, &deep, "type", "string");
    for (0..20) |_| {
        var child = JS.obj();
        try JS.putStr(a, &child, "type", "object");
        var props = JS.obj();
        try JS.put(a, &props, "x", deep);
        try JS.put(a, &child, "properties", props);
        deep = child;
    }
    var deep_tool = JS.clone(a, raw) catch return error.TestUnexpectedResult;
    try JS.putStr(a, &deep_tool, "name", "deep");
    try JS.put(a, &deep_tool, "inputSchema", deep);
    try std.testing.expect(projectMcpTool(a, "srv", deep_tool) == null);

    var many_props = JS.obj();
    for (0..300) |i| {
        var p = JS.obj();
        try JS.putStr(a, &p, "type", "string");
        try JS.put(a, &many_props, try std.fmt.allocPrint(a, "p{d}", .{i}), p);
    }
    var many_schema = JS.obj();
    try JS.putStr(a, &many_schema, "type", "object");
    try JS.put(a, &many_schema, "properties", many_props);
    var many_tool = JS.clone(a, raw) catch return error.TestUnexpectedResult;
    try JS.putStr(a, &many_tool, "name", "many_props");
    try JS.put(a, &many_tool, "inputSchema", many_schema);
    try std.testing.expect(projectMcpTool(a, "srv", many_tool) == null);

    const filler = try a.alloc(u8, 2000);
    @memset(filler, 'f');
    var big_props = JS.obj();
    for (0..20) |i| {
        var p = JS.obj();
        try JS.putStr(a, &p, "type", "string");
        try JS.putStr(a, &p, "description", filler);
        try JS.put(a, &big_props, try std.fmt.allocPrint(a, "p{d}", .{i}), p);
    }
    var big_schema = JS.obj();
    try JS.putStr(a, &big_schema, "type", "object");
    try JS.put(a, &big_schema, "properties", big_props);
    var big_tool = JS.clone(a, raw) catch return error.TestUnexpectedResult;
    try JS.putStr(a, &big_tool, "name", "big_schema");
    try JS.put(a, &big_tool, "inputSchema", big_schema);
    try std.testing.expect(projectMcpTool(a, "srv", big_tool) == null);

    const long_name = try a.alloc(u8, MAX_MCP_TOOL_NAME_BYTES + 1);
    @memset(long_name, 'a');
    var name_tool = JS.clone(a, raw) catch return error.TestUnexpectedResult;
    try JS.putStr(a, &name_tool, "name", long_name);
    try std.testing.expect(projectMcpTool(a, "srv", name_tool) == null);

    var bad_desc = JS.clone(a, raw) catch return error.TestUnexpectedResult;
    try JS.putStr(a, &bad_desc, "name", "bad_desc");
    try JS.putInt(a, &bad_desc, "description", 7);
    try std.testing.expect(projectMcpTool(a, "srv", bad_desc) == null);
}

test "disabled MCP server call returns a typed server error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const root = "/tmp/zhand-mcp-disabled";
    fsutil.makePath(io, root);
    defer fsutil.removeTree(io, root);
    var spec = JS.obj();
    try JS.putStr(a, &spec, "command", "python3");
    try JS.putBool(a, &spec, "disabled", true);
    var servers = JS.obj();
    try JS.put(a, &servers, "off", spec);
    var settings = JS.obj();
    try JS.put(a, &settings, "mcp_servers", servers);
    const ctx = Context{ .io = io, .a = a, .root = root, .settings_j = settings };
    const res = execute(ctx, "mcp__off__echo", JS.obj());
    try std.testing.expect(res.is_error);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "is disabled") != null);
}

test "network tool schemas are exposed only through the network schema builder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var specs = try networkSchemas(a);
    defer specs.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), specs.items.len);
    try std.testing.expectEqualStrings("webfetch", JS.string(specs.items[0], "name").?);
    try std.testing.expectEqualStrings("websearch", JS.string(specs.items[1], "name").?);
    try std.testing.expect(std.mem.indexOf(u8, JS.string(specs.items[0], "description").?, "untrusted") != null);
    try std.testing.expect(std.mem.indexOf(u8, JS.string(specs.items[1], "description").?, "auth store") != null);
    const req0 = JS.get(JS.get(specs.items[0], "parameters").?, "required").?;
    try std.testing.expectEqualStrings("url", JS.strOf(req0.array.items[0]).?);
}
