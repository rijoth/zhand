//! Sessions on disk, laid out as FreeHand lays them out: $FREEHAND_HOME/sessions/<id>/ holds prompt.md,
//! config.json, session.json, transcript.json, log/ and .state/; the call trace sits beside it in trace/<id>/.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const env = @import("env.zig");
const core = @import("core.zig");
const fsutil = @import("fsutil.zig");
const settings = @import("settings.zig");
const skills = @import("skills.zig");
const mcp = @import("mcp.zig");
const compaction = @import("compaction.zig");
const providers = @import("providers.zig");

pub const PROMPT =
    \\You are a coding agent. You run inside a minimal framework: one loop that sends this conversation to you, executes the tools you call, and appends their results. Nothing else is decided for you. How you approach the task, how you use your context, and so on are all yours to manage. We do not restrict how you complete the task; your goal is to complete it as efficiently and accurately as possible, giving it your best effort.
    \\
    \\Tool: bash.
    \\
    \\Your editable context is stored in {transcript_path}. The framework writes it after every turn. You can edit it to remove, shorten or reorganize anything; if the file changes, your version is what gets sent next. Good context management should reduce overhead and remove irrelevant information from the context so you can stay more focused and do better work. To view an image, add it as {image_part} to {transcript_path}; you will see it on the next turn.
    \\
    \\After each turn the framework appends one line with the turn number, the current context size, tokens and cost so far, and elapsed time. When the task is done, reply without calling a tool: that reply ends the task, so say what was produced and where.
    \\
;
const INTERACTIVE_NOTE = "\nThis is an interactive session with a person. A reply without a tool call ends your turn and is shown to them; their next message continues the session.\n";
const PROJECT_FILES = [_][]const u8{ "AGENTS.md", "CLAUDE.md" };
pub const UNTRUSTED_HEADLESS = "This folder is not trusted, so its AGENTS.md and project skills are left out. To load them, run `freehand` here once and trust the folder.";

pub fn sessionsDir(a: Allocator) ![]u8 {
    const home = try env.freehandHome(a);
    return std.fs.path.join(a, &.{ home, "sessions" });
}

pub const CreateResult = union(enum) { ok: []const u8, err: []const u8 };

pub fn create(io: Io, a: Allocator, cwd: []const u8, interactive: bool, overrides: J, project: bool) !CreateResult {
    const lt = core.localTime(core.now());
    const stamp = try lt.compact(a);
    const base = try sessionsDir(a);
    var sid: []const u8 = "";
    var d: []const u8 = "";
    var attempt: usize = 0;
    while (attempt < 16) : (attempt += 1) {
        const uuid = try core.uuid4Hex(io, a);
        sid = try std.fmt.allocPrint(a, "{s}-{s}", .{ stamp, uuid[0..6] });
        d = try std.fs.path.join(a, &.{ base, sid });
        if (!fsutil.exists(io, d)) break;
    }
    if (fsutil.exists(io, d)) return .{ .err = try std.fmt.allocPrint(a, "cannot create a unique session id in {s}", .{base}) };
    Io.Dir.cwd().createDirPath(io, d) catch |e| return .{ .err = try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ d, @errorName(e) }) };
    const prompt = try std.fmt.allocPrint(a, "{s}{s}", .{ PROMPT, if (interactive) INTERACTIVE_NOTE else "" });
    fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ d, "prompt.md" }), prompt, null) catch |e| return .{ .err = try std.fmt.allocPrint(a, "{s}", .{@errorName(e)}) };
    const cfg_res = try settings.newConfig(io, a, cwd, interactive, overrides);
    var cfg = switch (cfg_res) {
        .ok => |c| c,
        .err => |m| return .{ .err = m },
    };
    const trusted = project and (settings.trust(io, a, cwd) orelse false) == true;
    if (JS.get(cfg, "project_instructions") == null) try JS.putBool(a, &cfg, "project_instructions", trusted);
    if (!project) {
        try JS.putStr(a, &cfg, "workdir", cwd);
        try JS.putBool(a, &cfg, "project_instructions", false);
    }
    fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ d, "config.json" }), try std.fmt.allocPrint(a, "{s}\n", .{try JS.indentedAscii(a, cfg)}), null) catch |e| return .{ .err = try std.fmt.allocPrint(a, "{s}", .{@errorName(e)}) };
    var sinfo = JS.obj();
    try JS.putStr(a, &sinfo, "id", sid);
    try JS.putStr(a, &sinfo, "cwd", cwd);
    try JS.put(a, &sinfo, "project", if (project) JS.str(cwd) else .null);
    try JS.putStr(a, &sinfo, "created", try lt.iso(a));
    try JS.putBool(a, &sinfo, "interactive", interactive);
    fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ d, "session.json" }), try std.fmt.allocPrint(a, "{s}\n", .{try JS.indentedAscii(a, sinfo)}), null) catch |e| return .{ .err = try std.fmt.allocPrint(a, "{s}", .{@errorName(e)}) };
    return .{ .ok = d };
}

fn firstLine(text: []const u8) []const u8 {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\n' or c == '\r' or c == 0x0b or c == 0x0c or c == 0x1c or c == 0x1d or c == 0x1e) break;
        if (c == 0xc2 and i + 1 < text.len and text[i + 1] == 0x85) break;
        if (c == 0xe2 and i + 2 < text.len and text[i + 1] == 0x80 and (text[i + 2] == 0xa8 or text[i + 2] == 0xa9)) break;
    }
    return text[0..i];
}

pub fn clipTitle(a: Allocator, line: []const u8, limit: usize) ![]u8 {
    const total = compaction.utf8Len(line);
    if (total <= limit) return a.dupe(u8, line);
    const cut = try a.dupe(u8, compaction.utf8Take(line, limit - 1));
    var out = cut;
    // Last space in the first limit-1 chars.
    var last_space: ?usize = null;
    for (cut, 0..) |c, i| if (c == ' ') {
        last_space = i;
    };
    if (last_space) |space| {
        if (compaction.utf8Len(cut[0..space]) > limit / 2) out = cut[0..space];
    }
    const trimmed = std.mem.trimEnd(u8, out, " ,;:-");
    return std.fmt.allocPrint(a, "{s}…", .{trimmed});
}

fn firstUserText(io: Io, a: Allocator, dir: []const u8) ![]const u8 {
    const raw = fsutil.readFileNoLimit(io, a, try std.fs.path.join(a, &.{ dir, "transcript.json" })) orelse return "";
    const transcript = JS.parseMaybe(a, raw) orelse return "";
    const items = JS.get(transcript, "items") orelse return "";
    if (items != .array) return "";
    for (items.array.items) |item| {
        if (!std.mem.eql(u8, JS.string(item, "role") orelse "", "user")) continue;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a);
        switch (JS.get(item, "content") orelse .null) {
            .string => |s| try text.appendSlice(a, s),
            .array => |parts| {
                for (parts.items) |p| if (JS.string(p, "text")) |t| try text.appendSlice(a, t);
            },
            else => {},
        }
        if (std.mem.trim(u8, text.items, " \t\r\n").len == 0) return "";
        var after = text.items;
        if (std.mem.lastIndexOf(u8, text.items, "</context>")) |i| after = text.items[i + "</context>".len ..];
        const trimmed = std.mem.trim(u8, after, " \t\r\n");
        return try clipTitle(a, firstLine(trimmed), 80);
    }
    return "";
}

pub const SessionInfo = struct {
    id: []const u8,
    path: []const u8,
    data: J,
    meta: J,
    turns: i64,
    updated: f64,
    asked: f64,
    has_messages: bool,
    title: []const u8,

    pub fn cwd(self: SessionInfo) ?[]const u8 {
        return JS.string(self.data, "cwd");
    }

    pub fn interactive(self: SessionInfo) bool {
        return JS.truthy(JS.get(self.data, "interactive") orelse .null);
    }
};

pub fn info(io: Io, a: Allocator, dir: []const u8) !?SessionInfo {
    const sess_path = try std.fs.path.join(a, &.{ dir, "session.json" });
    const data = fsutil.readJson(io, a, sess_path) orelse return null;
    if (data != .object) return null;
    const meta_path = try std.fs.path.join(a, &.{ dir, ".state", "meta.json" });
    const meta_raw = fsutil.readJson(io, a, meta_path) orelse .null;
    const meta_present = meta_raw == .object and meta_raw.object.count() != 0;
    const turns = JS.intField(meta_raw, "turn");
    const updated = (if (meta_present) fsutil.mtime(io, meta_path) else fsutil.mtime(io, sess_path)) orelse 0.0;
    const messages = fsutil.readJson(io, a, try std.fs.path.join(a, &.{ dir, "messages.json" }));
    var last_time: ?f64 = null;
    if (messages) |m| {
        if (m == .array and m.array.items.len > 0) {
            const last = m.array.items[m.array.items.len - 1];
            if (JS.get(last, "time")) |tv| last_time = JS.number(tv);
        }
    }
    const asked = last_time orelse 0.0;
    var title: []const u8 = "";
    if (JS.string(data, "title")) |t| {
        if (t.len != 0) title = t;
    }
    if (title.len == 0) title = try firstUserText(io, a, dir);
    const id: []const u8 = JS.string(data, "id") orelse std.fs.path.basename(dir);
    return .{
        .id = id,
        .path = dir,
        .data = data,
        .meta = if (meta_raw == .object) meta_raw else JS.obj(),
        .turns = turns,
        .updated = updated,
        .asked = if (asked != 0.0) asked else updated,
        .has_messages = last_time != null,
        .title = title,
    };
}

pub fn sessionDirs(io: Io, a: Allocator) ![]const []const u8 {
    const base = try sessionsDir(a);
    var dir = Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(a);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        try dirs.append(a, try std.fs.path.join(a, &.{ base, entry.name }));
    }
    std.mem.sort([]const u8, dirs.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return dirs.toOwnedSlice(a);
}

fn newestFirst(a: Allocator, found: *std.ArrayList(SessionInfo)) void {
    std.mem.sort(SessionInfo, found.items, {}, struct {
        fn less(_: void, x: SessionInfo, y: SessionInfo) bool {
            return x.asked > y.asked;
        }
    }.less);
    _ = a;
}

pub fn allSessions(io: Io, a: Allocator) ![]SessionInfo {
    var found: std.ArrayList(SessionInfo) = .empty;
    const dirs = try sessionDirs(io, a);
    for (dirs) |d| {
        if (!fsutil.exists(io, try std.fs.path.join(a, &.{ d, "session.json" }))) continue;
        const si = try info(io, a, d) orelse continue;
        if (si.turns != 0 or si.has_messages) try found.append(a, si);
    }
    newestFirst(a, &found);
    return found.toOwnedSlice(a);
}

pub fn forCwd(io: Io, a: Allocator, cwd: []const u8, interactive_only: bool) ![]SessionInfo {
    var found: std.ArrayList(SessionInfo) = .empty;
    const dirs = try sessionDirs(io, a);
    for (dirs) |d| {
        const si = try info(io, a, d) orelse continue;
        const c = si.cwd() orelse continue;
        if (!std.mem.eql(u8, c, cwd)) continue;
        if (!(si.turns != 0 or si.has_messages)) continue;
        if (interactive_only and !si.interactive()) continue;
        try found.append(a, si);
    }
    newestFirst(a, &found);
    return found.toOwnedSlice(a);
}

pub fn find(io: Io, a: Allocator, prefix: []const u8) !?[]const u8 {
    const dirs = try sessionDirs(io, a);
    var match: ?[]const u8 = null;
    for (dirs) |d| {
        if (std.mem.startsWith(u8, std.fs.path.basename(d), prefix)) {
            if (match != null) return null;
            match = d;
        }
    }
    return match;
}

/// Move a session directory into `$FREEHAND_HOME/trash/<id>` for web/API deletion.
pub fn removeToTrash(io: Io, a: Allocator, dir: []const u8, id: []const u8) ![]const u8 {
    const home = try env.freehandHome(a);
    const target = try std.fs.path.join(a, &.{ home, "trash", id });
    try fsutil.ensureParent(io, target);
    if (fsutil.exists(io, target)) fsutil.removeTree(io, target);
    try Io.Dir.cwd().rename(dir, Io.Dir.cwd(), target, io);
    return target;
}

pub fn setTitle(io: Io, a: Allocator, dir: []const u8, title: []const u8) !void {
    const path = try std.fs.path.join(a, &.{ dir, "session.json" });
    var data = fsutil.readJson(io, a, path) orelse return error.SessionUnreadable;
    try data.object.put(a, "title", JS.str(title));
    try fsutil.writeFile(io, a, path, try std.fmt.allocPrint(a, "{s}\n", .{try JS.indentedAscii(a, data)}), null);
}

/// A new session in `d`'s folder holding its conversation, journal, message records, images and snapshots.
pub fn fork(io: Io, a: Allocator, dir: []const u8) !CreateResult {
    const src_path = try std.fs.path.join(a, &.{ dir, "transcript.json" });
    const transcript = fsutil.readJson(io, a, src_path);
    const items: J = if (transcript) |t| (JS.get(t, "items") orelse JS.arr(a)) else JS.arr(a);
    const src_info = try info(io, a, dir);
    const title: []const u8 = if (src_info) |s| (if (s.title.len != 0) s.title else "Untitled") else "Untitled";
    const src_data: J = if (src_info) |s| s.data else JS.obj();
    const cwd = JS.string(src_data, "cwd") orelse (std.process.currentPathAlloc(io, a) catch ".");
    const interactive = if (JS.get(src_data, "interactive")) |v| JS.truthy(v) else true;
    const project = (JS.get(src_data, "project") != null and JS.get(src_data, "project").? != .null) or (JS.get(src_data, "cwd") != null and JS.get(src_data, "cwd").? != .null);
    const created = switch (try create(io, a, cwd, interactive, JS.obj(), project)) {
        .ok => |p| p,
        .err => |m| return .{ .err = m },
    };
    const new_dir = created;
    for ([_][]const u8{ "config.json", "prompt.md", "snapshots.json" }) |name| {
        const from = try std.fs.path.join(a, &.{ dir, name });
        if (fsutil.exists(io, from)) {
            const data = fsutil.readFileNoLimit(io, a, from) orelse continue;
            fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ new_dir, name }), data, null) catch {};
        }
    }
    for ([_][]const u8{ "images", "snapshots.git" }) |name| {
        const from = try std.fs.path.join(a, &.{ dir, name });
        if (fsutil.isDir(io, from)) fsutil.copyTree(io, a, from, try std.fs.path.join(a, &.{ new_dir, name })) catch {};
    }
    const log_dir = try std.fs.path.join(a, &.{ new_dir, "log" });
    fsutil.makePath(io, log_dir);
    const journal_from = try std.fs.path.join(a, &.{ dir, "log", "journal.jsonl" });
    if (fsutil.exists(io, journal_from)) {
        if (fsutil.readFileNoLimit(io, a, journal_from)) |raw| fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ log_dir, "journal.jsonl" }), raw, null) catch {};
    }
    const meta_from = try std.fs.path.join(a, &.{ dir, ".state", "meta.json" });
    var meta: J = fsutil.readJson(io, a, meta_from) orelse JS.obj();
    if (meta != .object) meta = JS.obj();
    const messages: J = fsutil.readJson(io, a, try std.fs.path.join(a, &.{ dir, "messages.json" })) orelse JS.arr(a);
    fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ new_dir, "messages.json" }), try std.fmt.allocPrint(a, "{s}\n", .{try JS.indented(a, messages)}), null) catch {};
    const state_dir = try std.fs.path.join(a, &.{ new_dir, ".state" });
    fsutil.makePath(io, state_dir);
    try meta.object.put(a, "status", JS.str("idle"));
    try meta.object.put(a, "finish_summary", .null);
    // Write the copied transcript and metadata directly (equivalent to Agent::open/start/save).
    var transcript_out = JS.obj();
    try transcript_out.object.put(a, "items", items);
    const raw = try fsutil.writeJson(io, a, try std.fs.path.join(a, &.{ new_dir, "transcript.json" }), transcript_out);
    const sha = try core.sha256Hex(a, raw);
    try meta.object.put(a, "transcript_sha", JS.str(sha));
    try meta.object.put(a, "turn", JS.int(JS.intField(meta, "turn")));
    try meta.object.put(a, "session_id", JS.str(try core.uuid4Hex(io, a)));
    fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ state_dir, "meta.json" }), try std.fmt.allocPrint(a, "{s}\n", .{try JS.indentedAscii(a, meta)}), null) catch {};
    const new_title = if (std.mem.endsWith(u8, title, "(branch)")) title else try std.fmt.allocPrint(a, "{s} (branch)", .{title});
    try setTitle(io, a, new_dir, new_title);
    return .{ .ok = new_dir };
}

/// AGENTS.md (or CLAUDE.md) from the repository root down to cwd, outermost first.
pub fn projectFiles(io: Io, a: Allocator, cwd: []const u8) ![]const []const u8 {
    const resolved = fsutil.canonicalize(io, a, cwd);
    const root = settings.gitRoot(io, a, resolved) orelse resolved;
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(a);
    var cur: []const u8 = resolved;
    while (true) {
        if (std.mem.startsWith(u8, cur, root)) try dirs.append(a, cur);
        if (std.mem.eql(u8, cur, root) or std.mem.eql(u8, cur, "/")) break;
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        cur = parent;
    }
    // dirs currently cwd -> root; reverse to outermost first.
    std.mem.reverse([]const u8, dirs.items);
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);
    for (dirs.items) |d| {
        for (PROJECT_FILES) |name| {
            const f = try std.fs.path.join(a, &.{ d, name });
            if (fsutil.exists(io, f)) {
                try out.append(a, f);
                break;
            }
        }
    }
    return out.toOwnedSlice(a);
}

const Utsname = extern struct {
    sysname: [65]u8,
    nodename: [65]u8,
    release: [65]u8,
    version: [65]u8,
    machine: [65]u8,
    domainname: [65]u8,
};

extern "c" fn uname(buf: *Utsname) c_int;

fn cField(buf: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..end];
}

pub fn environment(io: Io, a: Allocator, cwd: []const u8) ![]u8 {
    var u: Utsname = undefined;
    var system: []const u8 = "Linux";
    var release: []const u8 = "";
    var machine: []const u8 = "";
    if (uname(&u) == 0) {
        system = cField(&u.sysname);
        release = cField(&u.release);
        machine = cField(&u.machine);
    }
    var os_buf: []const u8 = undefined;
    if (std.mem.eql(u8, system, "Darwin")) {
        const res = std.process.run(a, io, .{ .argv = &.{ "sw_vers", "-productVersion" }, .stdout_limit = .limited(256), .stderr_limit = .limited(256) }) catch null;
        var ver: []const u8 = "";
        if (res) |r| ver = std.mem.trim(u8, r.stdout, " \t\r\n");
        os_buf = try std.fmt.allocPrint(a, "macOS {s}", .{ver});
    } else {
        os_buf = try std.fmt.allocPrint(a, "{s} {s}", .{ system, release });
    }
    const shell_raw = env.getOr("SHELL", "sh");
    const shell = std.fs.path.basename(shell_raw);
    const date = try core.localTime(core.now()).date(a);
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(a);
    try lines.appendSlice(a, try std.fmt.allocPrint(a, "cwd: {s}\nos: {s} ({s})\nshell: {s} (commands run in bash -lc)\ndate: {s}", .{ cwd, os_buf, machine, shell, date }));
    if (settings.gitRoot(io, a, cwd)) |root| {
        try lines.appendSlice(a, try std.fmt.allocPrint(a, "\ngit repository: {s}", .{root}));
    }
    return lines.toOwnedSlice(a);
}

fn instructionBlock(io: Io, a: Allocator, file: []const u8, tag: []const u8, max_chars: usize) !?[]u8 {
    const raw = fsutil.readFileNoLimit(io, a, file) orelse return null;
    var text: []const u8 = raw;
    const total = compaction.utf8Len(raw);
    if (total > max_chars) {
        text = try std.fmt.allocPrint(a, "{s}\n…[truncated; full file: {s}]", .{ compaction.utf8Take(raw, max_chars), file });
    }
    return try std.fmt.allocPrint(a, "<{s} path=\"{s}\">\n{s}\n</{s}>", .{ tag, file, std.mem.trim(u8, text, " \t\r\n"), tag });
}

/// Environment and instructions, sent once at the start of a session as part of the first message.
pub fn contextBlock(io: Io, a: Allocator, cwd: []const u8, project: bool) ![]u8 {
    const max_chars = 40000;
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(a);
    try parts.append(a, try std.fmt.allocPrint(a, "<environment>\n{s}\n</environment>", .{try environment(io, a, cwd)}));
    const home = try env.freehandHome(a);
    const mine = try std.fs.path.join(a, &.{ home, "AGENTS.md" });
    if (fsutil.exists(io, mine)) {
        if (try instructionBlock(io, a, mine, "user_instructions", max_chars)) |b| try parts.append(a, b);
    }
    if (project) {
        for (try projectFiles(io, a, cwd)) |f| {
            if (try instructionBlock(io, a, f, "project_instructions", max_chars)) |b| try parts.append(a, b);
        }
    }
    if (try skills.block(io, a, cwd, project)) |b| try parts.append(a, b);
    if (mcp.contextNote(io, a, cwd)) |b| try parts.append(a, b);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, "<context>\n");
    for (parts.items, 0..) |p, i| {
        if (i > 0) try out.append(a, '\n');
        try out.appendSlice(a, p);
    }
    try out.appendSlice(a, "\n</context>\n\n");
    return out.toOwnedSlice(a);
}
