//! Local workbench operations: files, search, Git flow/worktrees, connections, trash/workspaces, usage and state.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const fsutil = @import("fsutil.zig");
const env = @import("env.zig");
const core = @import("core.zig");
const skills_mod = @import("skills.zig");
const settings = @import("settings.zig");
const export_mod = @import("export.zig");
const session_mod = @import("session.zig");
const auth = @import("auth.zig");
const connections = @import("connections.zig");
const providers = @import("providers.zig");
const models_mod = @import("models.zig");
const config = @import("config.zig");
const compaction = @import("compaction.zig");
const gitutil = @import("gitutil.zig");
const gitflow = @import("gitflow.zig");

pub const Fail = struct { status: u16, message: []const u8 };
pub const Res = union(enum) { ok: J, err: Fail };

fn fail(status: u16, message: []const u8) Res {
    return .{ .err = .{ .status = status, .message = message } };
}

fn failAlloc(a: Allocator, status: u16, message: []const u8) Res {
    return .{ .err = .{ .status = status, .message = a.dupe(u8, message) catch message } };
}

fn within(path: []const u8, base: []const u8) bool {
    return std.mem.eql(u8, path, base) or (path.len > base.len and std.mem.startsWith(u8, path, base) and path[base.len] == '/');
}

fn isAbs(path: []const u8) bool {
    return path.len > 0 and path[0] == '/';
}

/// Resolves `rel` within `base`, rejecting absolute paths, NUL/control bytes and `..` components.
pub fn inside(io: Io, a: Allocator, base: []const u8, rel: []const u8, allow_missing: bool) ?[]const u8 {
    if (isAbs(rel)) return null;
    for (rel) |c| if (c < 0x20 or c == 0x7f) return null;
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(a);
    parts.append(a, base) catch return null;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) return null;
        parts.append(a, p) catch return null;
    }
    const joined = std.fs.path.join(a, parts.items) catch return null;
    const resolved_base = fsutil.canonicalize(io, a, base);
    if (fsutil.exists(io, joined)) {
        const resolved = fsutil.canonicalize(io, a, joined);
        if (!within(resolved, resolved_base)) return null;
        return joined;
    }
    if (!allow_missing) return null;
    var anc = std.fs.path.dirname(joined);
    while (anc) |p| {
        if (fsutil.exists(io, p)) {
            if (!within(fsutil.canonicalize(io, a, p), resolved_base)) return null;
            return joined;
        }
        anc = std.fs.path.dirname(p);
    }
    return null;
}

fn entryLess(_: void, x: EntryRow, y: EntryRow) bool {
    if (x.directory != y.directory) return x.directory;
    return std.mem.lessThan(u8, x.name, y.name);
}

const EntryRow = struct { name: []const u8, directory: bool };

fn listFiles(io: Io, a: Allocator, base: []const u8, rel: []const u8) Res {
    const folder = inside(io, a, base, rel, false) orelse return fail(400, "Select a directory inside the workspace.");
    if (!fsutil.isDir(io, folder)) return fail(400, "Select a directory.");
    const d0 = Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return fail(404, "This folder could not be read.");
    var d = d0;
    defer d.close(io);
    var rows: std.ArrayList(EntryRow) = .empty;
    defer rows.deinit(a);
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        if (std.mem.eql(u8, entry.name, ".git")) continue;
        rows.append(a, .{ .name = a.dupe(u8, entry.name) catch continue, .directory = entry.kind == .directory }) catch {};
    }
    std.mem.sort(EntryRow, rows.items, {}, entryLess);
    var items = JS.arr(a);
    const resolved_base = fsutil.canonicalize(io, a, base);
    var count: usize = 0;
    for (rows.items) |row| {
        if (count >= 2000) break;
        const full = std.fs.path.join(a, &.{ folder, row.name }) catch continue;
        const resolved = fsutil.canonicalize(io, a, full);
        if (!within(resolved, resolved_base)) continue;
        const st = Io.Dir.cwd().statFile(io, full, .{}) catch continue;
        var o = JS.obj();
        JS.putStr(a, &o, "name", row.name) catch {};
        JS.putStr(a, &o, "path", full) catch {};
        JS.putBool(a, &o, "directory", st.kind == .directory) catch {};
        JS.putInt(a, &o, "bytes", @intCast(st.size)) catch {};
        JS.putFloat(a, &o, "modified", fsutil.timestampSeconds(st.mtime)) catch {};
        JS.putBool(a, &o, "symlink", st.kind == .sym_link) catch {};
        items.array.append(o) catch {};
        count += 1;
    }
    var out = JS.obj();
    JS.putStr(a, &out, "root", resolved_base) catch {};
    JS.putStr(a, &out, "folder", folder) catch {};
    JS.put(a, &out, "items", items) catch {};
    JS.putBool(a, &out, "cut", rows.items.len > 2000) catch {};
    return .{ .ok = out };
}

fn suffixLower(a: Allocator, path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return "";
    return std.ascii.allocLowerString(a, base[dot..]) catch "";
}

/// csv.reader's default dialect: quoted fields, doubled quotes, CR/LF, at most 1000 rows and 100 fields each.
pub fn csvRows(a: Allocator, text_in: []const u8, delimiter: u8) J {
    const text = if (std.mem.startsWith(u8, text_in, "\xef\xbb\xbf")) text_in[3..] else text_in;
    var rows = JS.arr(a);
    var row = JS.arr(a);
    var field: std.ArrayList(u8) = .empty;
    defer field.deinit(a);
    var quoted = false;
    var in_field = false;
    var i: usize = 0;
    const flushRow = struct {
        fn f(al: Allocator, rs: *J, rw: *J) void {
            while (rw.array.items.len > 100) _ = rw.array.pop();
            rs.array.append(rw.*) catch {};
            rw.* = JS.arr(al);
        }
    }.f;
    while (i < text.len) {
        const c = text[i];
        i += 1;
        if (quoted) {
            if (c == '"') {
                if (i < text.len and text[i] == '"') {
                    field.append(a, '"') catch {};
                    i += 1;
                } else quoted = false;
            } else field.append(a, c) catch {};
            continue;
        }
        if (c == '"' and (!in_field or field.items.len == 0)) {
            quoted = true;
            in_field = true;
        } else if (c == delimiter) {
            row.array.append(JS.str(a.dupe(u8, field.items) catch "")) catch {};
            field.clearRetainingCapacity();
            in_field = false;
        } else if (c == '\n' or c == '\r') {
            if (c == '\r' and i < text.len and text[i] == '\n') i += 1;
            if (in_field or row.array.items.len != 0) {
                row.array.append(JS.str(a.dupe(u8, field.items) catch "")) catch {};
                field.clearRetainingCapacity();
            }
            in_field = false;
            flushRow(a, &rows, &row);
            if (rows.array.items.len > 1000) break;
        } else {
            field.append(a, c) catch {};
            in_field = true;
        }
    }
    if ((in_field or row.array.items.len != 0) and rows.array.items.len <= 1000) {
        row.array.append(JS.str(a.dupe(u8, field.items) catch "")) catch {};
        flushRow(a, &rows, &row);
    }
    return rows;
}

fn validUtf8Text(raw: []const u8) bool {
    _ = std.unicode.utf8ValidateSlice(raw) or return false;
    for (raw) |c| if (c < 0x20 and c != '\n' and c != '\r' and c != '\t' and c != 0x0c) return false;
    return true;
}

fn readPdfHead(io: Io, path: []const u8) bool {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    var head: [5]u8 = undefined;
    _ = file.readPositionalAll(io, &head, 0) catch return false;
    return std.mem.eql(u8, &head, "%PDF-");
}

/// Bounded file preview: text/CSV up to 2 MB, PDF up to 30 MB with a `%PDF-` signature, images with MIME data.
pub fn readFilePreview(io: Io, a: Allocator, base: []const u8, rel: []const u8) Res {
    const found = inside(io, a, base, rel, false) orelse return fail(400, "Invalid path.");
    return previewFilePath(io, a, found);
}

/// Preview an already confined regular file (PDF/CSV/image/text) with bounded reads.
pub fn previewFilePath(io: Io, a: Allocator, path_in: []const u8) Res {
    const path = fsutil.canonicalize(io, a, path_in);
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return fail(404, "This file could not be found or read.");
    if (st.kind == .directory) return fail(400, "This is a directory.");
    if (st.kind != .file) return fail(400, "Not a regular file.");
    const ext = suffixLower(a, path);
    var out = JS.obj();
    JS.putStr(a, &out, "path", fsutil.canonicalize(io, a, path)) catch {};
    JS.putStr(a, &out, "name", std.fs.path.basename(path)) catch {};
    JS.putInt(a, &out, "size", @intCast(st.size)) catch {};
    JS.putInt(a, &out, "bytes", @intCast(st.size)) catch {};
    JS.putFloat(a, &out, "modified", fsutil.timestampSeconds(st.mtime)) catch {};
    if (std.mem.eql(u8, ext, ".pdf")) {
        if (st.size > 30_000_000) return fail(413, "PDF preview is limited to 30 MB. Use Download or Open in app.");
        if (!readPdfHead(io, path)) return fail(415, "This file does not look like a PDF.");
        JS.putStr(a, &out, "kind", "pdf") catch {};
        return .{ .ok = out };
    }
    const is_image_ext = std.mem.eql(u8, ext, ".png") or std.mem.eql(u8, ext, ".jpg") or std.mem.eql(u8, ext, ".jpeg") or std.mem.eql(u8, ext, ".gif") or std.mem.eql(u8, ext, ".webp");
    if (std.mem.eql(u8, ext, ".docx") or std.mem.eql(u8, ext, ".xlsx") or std.mem.eql(u8, ext, ".pptx") or std.mem.eql(u8, ext, ".odt") or std.mem.eql(u8, ext, ".ods") or std.mem.eql(u8, ext, ".odp") or std.mem.eql(u8, ext, ".zip")) {
        return fail(415, "This document type has no inline preview. Download it or open it with an app instead.");
    }
    if (is_image_ext) {
        if (st.size > 20_000_000) return fail(413, "This image is too large to preview.");
        const raw = fsutil.readFileNoLimit(io, a, path) orelse return fail(404, "This file could not be read.");
        const mime = export_mod.imageMime(raw);
        if (mime.len == 0) return fail(415, "That is not an image.");
        JS.putStr(a, &out, "kind", "image") catch {};
        JS.putStr(a, &out, "mime", mime) catch {};
        const b64_size = std.base64.standard.Encoder.calcSize(raw.len);
        const b64 = a.alloc(u8, b64_size) catch return fail(500, "out of memory");
        _ = std.base64.standard.Encoder.encode(b64, raw);
        JS.putStr(a, &out, "data", b64) catch {};
        return .{ .ok = out };
    }
    if (st.size > 2_000_000) return fail(413, "This file is too large to preview (limit 2 MB). Download it or open it with an app instead.");
    const raw = fsutil.readFileNoLimit(io, a, path) orelse return fail(404, "This file could not be found or read.");
    if (!validUtf8Text(raw)) {
        const mime = export_mod.imageMime(raw);
        JS.putStr(a, &out, "kind", if (mime.len != 0) "image" else "binary") catch {};
        if (mime.len != 0) JS.putStr(a, &out, "mime", mime) catch {};
        return .{ .ok = out };
    }
    const body = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    if (std.mem.eql(u8, ext, ".csv") or std.mem.eql(u8, ext, ".tsv")) {
        var rows = csvRows(a, body, if (std.mem.eql(u8, ext, ".tsv")) '\t' else ',');
        JS.putStr(a, &out, "kind", "csv") catch {};
        JS.putBool(a, &out, "cut", rows.array.items.len > 1000) catch {};
        while (rows.array.items.len > 1000) _ = rows.array.pop();
        JS.put(a, &out, "rows", rows) catch {};
    } else {
        JS.putStr(a, &out, "kind", "text") catch {};
        JS.putStr(a, &out, "text", a.dupe(u8, body) catch body) catch {};
    }
    return .{ .ok = out };
}

const GitRes = union(enum) { ok: []const u8, err: []const u8 };

fn git(io: Io, a: Allocator, cwd: []const u8, args: []const []const u8) GitRes {
    return switch (gitutil.ok(io, a, cwd, args, 2_000_000)) {
        .ok => |v| .{ .ok = v },
        .err => |m| .{ .err = m },
    };
}

fn gitStatus(io: Io, a: Allocator, cwd: []const u8) Res {
    const root = gitutil.repoRoot(io, a, cwd) orelse return fail(400, "This folder is not in a Git repository.");
    const status_raw = switch (git(io, a, root, &.{ "status", "--porcelain=v1", "-z", "--untracked-files=normal" })) {
        .ok => |s| s,
        .err => |m| return failAlloc(a, 500, m),
    };
    var files = JS.arr(a);
    var fields = std.mem.splitScalar(u8, status_raw, 0);
    while (fields.next()) |row| {
        if (row.len < 4) continue;
        const idx = row[0..1];
        const wt = row[1..2];
        var from: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, "RC", idx[0]) != null or std.mem.indexOfScalar(u8, "RC", wt[0]) != null) from = fields.next();
        var o = JS.obj();
        JS.putStr(a, &o, "index", idx) catch {};
        JS.putStr(a, &o, "worktree", wt) catch {};
        JS.putStr(a, &o, "path", row[3..]) catch {};
        if (from) |f| JS.putStr(a, &o, "from", f) catch {};
        files.array.append(o) catch {};
    }
    const branch = std.mem.trim(u8, switch (git(io, a, root, &.{ "branch", "--show-current" })) {
        .ok => |s| s,
        .err => "",
    }, " \t\r\n");
    var branches = JS.arr(a);
    switch (git(io, a, root, &.{ "for-each-ref", "--format=%(refname:short)", "refs/heads" })) {
        .ok => |s| {
            var it = std.mem.splitScalar(u8, s, '\n');
            while (it.next()) |line| if (std.mem.trim(u8, line, " \t\r").len != 0) {
                branches.array.append(JS.str(a.dupe(u8, std.mem.trim(u8, line, " \t\r")) catch "")) catch {};
            };
        },
        .err => {},
    }
    var worktrees = JS.arr(a);
    switch (git(io, a, root, &.{ "worktree", "list", "--porcelain" })) {
        .ok => |s| {
            var blocks = std.mem.splitSequence(u8, std.mem.trim(u8, s, " \t\r\n"), "\n\n");
            while (blocks.next()) |block| {
                if (block.len == 0) continue;
                var o = JS.obj();
                var has_wt = false;
                var lit = std.mem.splitScalar(u8, block, '\n');
                while (lit.next()) |line| {
                    const sp = std.mem.indexOfScalar(u8, line, ' ') orelse {
                        if (line.len != 0) JS.putBool(a, &o, line, true) catch {};
                        continue;
                    };
                    const k = line[0..sp];
                    const v = std.mem.trim(u8, line[sp + 1 ..], " \t\r");
                    if (std.mem.eql(u8, k, "worktree") and v.len != 0) has_wt = true;
                    if (v.len != 0) JS.putStr(a, &o, k, v) catch {};
                }
                if (has_wt) worktrees.array.append(o) catch {};
            }
        },
        .err => {},
    }
    var log_s: []const u8 = "";
    switch (git(io, a, root, &.{ "log", "-30", "--format=%h\t%an\t%ar\t%s" })) {
        .ok => |s| log_s = s,
        .err => {},
    }
    var upstream: []const u8 = "";
    var ahead: i64 = 0;
    var behind: i64 = 0;
    switch (git(io, a, root, &.{ "rev-parse", "--abbrev-ref", "@{upstream}" })) {
        .ok => |s| {
            upstream = std.mem.trim(u8, s, " \t\r\n");
            switch (git(io, a, root, &.{ "rev-list", "--left-right", "--count", "HEAD...@{upstream}" })) {
                .ok => |counts| {
                    var it = std.mem.tokenizeAny(u8, counts, " \t\r\n");
                    if (it.next()) |x| ahead = std.fmt.parseInt(i64, x, 10) catch 0;
                    if (it.next()) |x| behind = std.fmt.parseInt(i64, x, 10) catch 0;
                },
                .err => {},
            }
        },
        .err => {},
    }
    var remotes = JS.arr(a);
    switch (git(io, a, root, &.{"remote"})) {
        .ok => |s| {
            var it = std.mem.splitScalar(u8, s, '\n');
            while (it.next()) |line| if (std.mem.trim(u8, line, " \t\r").len != 0) remotes.array.append(JS.str(a.dupe(u8, std.mem.trim(u8, line, " \t\r")) catch "")) catch {};
        },
        .err => {},
    }
    var stashes = JS.arr(a);
    switch (git(io, a, root, &.{ "stash", "list" })) {
        .ok => |s| {
            var it = std.mem.splitScalar(u8, s, '\n');
            while (it.next()) |line| if (std.mem.trim(u8, line, " \t\r").len != 0) stashes.array.append(JS.str(a.dupe(u8, std.mem.trim(u8, line, " \t\r")) catch "")) catch {};
        },
        .err => {},
    }
    var out = JS.obj();
    JS.putStr(a, &out, "root", root) catch {};
    JS.putStr(a, &out, "branch", branch) catch {};
    JS.put(a, &out, "branches", branches) catch {};
    JS.put(a, &out, "files", files) catch {};
    JS.putStr(a, &out, "log", log_s) catch {};
    JS.putStr(a, &out, "upstream", upstream) catch {};
    JS.putInt(a, &out, "ahead", ahead) catch {};
    JS.putInt(a, &out, "behind", behind) catch {};
    JS.put(a, &out, "worktrees", worktrees) catch {};
    JS.put(a, &out, "remotes", remotes) catch {};
    JS.put(a, &out, "stashes", stashes) catch {};
    return .{ .ok = out };
}

fn isHex(s: []const u8, lo: usize, hi: usize) bool {
    if (s.len < lo or s.len > hi) return false;
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn isIdent(s: []const u8) bool {
    if (s.len == 0 or s.len > 80) return false;
    for (s, 0..) |c, i| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
        if (!ok) return false;
        _ = i;
    }
    return true;
}

fn isBranchAllowed(s: []const u8) bool {
    if (s.len == 0 or s[0] == '-' or s.len > 200) return false;
    for (s) |c| if (c <= 0x20 or c == 0x7f or c == '~' or c == '^' or c == ':' or c == '?' or c == '*' or c == '[' or c == '\\' or c == ' ') return false;
    return true;
}

fn envNameOk(s: []const u8) bool {
    if (s.len == 0 or !(std.ascii.isUpper(s[0]) or s[0] == '_')) return false;
    for (s) |c| if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c) or c == '_')) return false;
    return true;
}

fn insideWithRoot(io: Io, a: Allocator, root: []const u8, raw_opt: ?[]const u8, allow_missing: bool) ?[]const u8 {
    const raw = raw_opt orelse return null;
    if (raw.len == 0 or std.mem.eql(u8, raw, ".")) return fsutil.canonicalize(io, a, root);
    const resolved_root = fsutil.canonicalize(io, a, root);
    if (isAbs(raw)) {
        const real = fsutil.canonicalize(io, a, raw);
        if (!within(real, resolved_root)) return null;
        if (!allow_missing and !fsutil.exists(io, raw)) return null;
        return real;
    }
    return inside(io, a, root, raw, allow_missing);
}

fn relToRoot(io: Io, a: Allocator, root: []const u8, full: []const u8) []const u8 {
    const rr = fsutil.canonicalize(io, a, root);
    const rf = fsutil.canonicalize(io, a, full);
    if (std.mem.eql(u8, rf, rr)) return "";
    if (std.mem.startsWith(u8, rf, rr) and rf.len > rr.len and rf[rr.len] == '/') return rf[rr.len + 1 ..];
    return rf;
}

fn gitPost(io: Io, a: Allocator, cwd: []const u8, session_dir: ?[]const u8, data: J) Res {
    _ = session_dir;
    if (folderLocked(io, a, cwd)) return fail(409, "A conversation is working in this folder.");
    const root = gitutil.repoRoot(io, a, cwd) orelse return fail(400, "This folder is not in a Git repository.");
    const op = JS.string(data, "action") orelse return fail(400, "Choose a Git action.");
    const raw_paths = JS.get(data, "paths") orelse .null;
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(a);
    if (raw_paths != .null) {
        if (raw_paths != .array) return fail(400, "Invalid paths.");
        for (raw_paths.array.items) |p| {
            if (p != .string) return fail(400, "Invalid paths.");
            const full = insideWithRoot(io, a, root, p.string, false) orelse return fail(400, "That path is outside this repository.");
            const rel = relToRoot(io, a, root, full);
            paths.append(a, if (rel.len == 0) "." else rel) catch {};
        }
    }
    const branch = JS.string(data, "branch") orelse "";
    if (std.mem.eql(u8, op, "stage") or std.mem.eql(u8, op, "unstage") or std.mem.eql(u8, op, "discard")) {
        if (paths.items.len == 0) return fail(400, "Select at least one file.");
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(a);
        if (std.mem.eql(u8, op, "stage")) {
            args.appendSlice(a, &.{ "add", "--" }) catch {};
        } else if (std.mem.eql(u8, op, "unstage")) {
            const has_head = git(io, a, root, &.{ "rev-parse", "--verify", "HEAD" }) != .err;
            if (has_head) args.appendSlice(a, &.{ "restore", "--staged", "--" }) catch {} else args.appendSlice(a, &.{ "rm", "--cached", "--" }) catch {};
        } else {
            if (!JS.truthy(JS.get(data, "confirm") orelse .null)) return fail(400, "Confirm discarding these unstaged changes.");
            args.appendSlice(a, &.{ "restore", "--worktree", "--" }) catch {};
        }
        args.appendSlice(a, paths.items) catch {};
        return switch (git(io, a, root, args.items)) {
            .ok => |s| blk: {
                var o = JS.obj();
                JS.putStr(a, &o, "output", s) catch {};
                break :blk .{ .ok = o };
            },
            .err => |m| failAlloc(a, 500, m),
        };
    }
    if (std.mem.eql(u8, op, "commit")) {
        const message = JS.string(data, "message") orelse "";
        if (std.mem.trim(u8, message, " \t\r\n").len == 0) return fail(400, "Write a commit message.");
        const msg = compaction.utf8Take(message, 10000);
        return switch (git(io, a, root, &.{ "commit", "-m", msg })) {
            .ok => |s| blk: {
                var o = JS.obj();
                JS.putStr(a, &o, "output", s) catch {};
                break :blk .{ .ok = o };
            },
            .err => |m| failAlloc(a, 500, m),
        };
    }
    if (std.mem.eql(u8, op, "commit-all") or std.mem.eql(u8, op, "commit-push") or std.mem.eql(u8, op, "push-auto") or std.mem.eql(u8, op, "create-pr") or std.mem.eql(u8, op, "merge-back")) {
        if (!std.mem.eql(u8, op, "commit-all") and !JS.truthy(JS.get(data, "confirm") orelse .null)) return fail(400, "Confirm this Git operation.");
        if (std.mem.eql(u8, op, "merge-back")) {
            return switch (gitflow.mergeBack(io, a, cwd)) {
                .ok => |v| .{ .ok = v },
                .err => |e| failAlloc(a, e.status, e.message),
            };
        }
        var output: []const u8 = "";
        if (std.mem.eql(u8, op, "commit-all") or std.mem.eql(u8, op, "commit-push") or (std.mem.eql(u8, op, "create-pr") and JS.string(data, "message") != null)) {
            const msg = JS.string(data, "message") orelse "";
            if (std.mem.trim(u8, msg, " \t\r\n").len == 0) return fail(400, "Write a commit message.");
            switch (gitflow.commitAll(io, a, root, msg)) {
                .ok => |v| {
                    output = if (v == .string) v.string else "";
                },
                .err => |e| return failAlloc(a, e.status, e.message),
            }
        }
        if (std.mem.eql(u8, op, "commit-push") or std.mem.eql(u8, op, "push-auto")) {
            switch (gitflow.push(io, a, root)) {
                .ok => |v| {
                    if (v == .string) output = v.string;
                },
                .err => |e| return failAlloc(a, e.status, e.message),
            }
        }
        if (std.mem.eql(u8, op, "create-pr")) {
            switch (gitflow.createPr(io, a, root, JS.string(data, "title") orelse "", JS.string(data, "body") orelse "")) {
                .ok => |v| return .{ .ok = v },
                .err => |e| return failAlloc(a, e.status, e.message),
            }
        }
        var o = JS.obj();
        JS.putStr(a, &o, "output", output) catch {};
        return .{ .ok = o };
    }
    if (std.mem.eql(u8, op, "remote-add") or std.mem.eql(u8, op, "remote-remove")) {
        const name = JS.string(data, "name") orelse "";
        if (!isIdent(name)) return fail(400, "Choose a valid remote name.");
        if (!JS.truthy(JS.get(data, "confirm") orelse .null)) return fail(400, "Confirm the remote configuration change.");
        if (std.mem.eql(u8, op, "remote-add")) {
            const url = JS.string(data, "url") orelse "";
            const scp = blk: {
                const colon = std.mem.indexOfScalar(u8, url, ':') orelse break :blk false;
                const at = std.mem.indexOfScalar(u8, url[0..colon], '@') orelse break :blk false;
                if (at == 0 or at + 1 >= colon or std.mem.indexOfScalar(u8, url[0..colon], '/') != null) break :blk false;
                const repo = url[colon + 1 ..];
                if (repo.len == 0) break :blk false;
                for (repo) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '/' or c == '-')) break :blk false;
                break :blk true;
            };
            const https = std.mem.startsWith(u8, url, "https://");
            if (!https and !scp) return fail(400, "Use an HTTPS or user@host:repository Git URL.");
            if (https) {
                if (endpointOk(a, JS.str(url)) == null) return fail(400, "Invalid endpoint URL.");
            }
            return switch (git(io, a, root, &.{ "remote", "add", name, url })) {
                .ok => |s| blk2: {
                    var o = JS.obj();
                    JS.putStr(a, &o, "output", s) catch {};
                    break :blk2 .{ .ok = o };
                },
                .err => |m| failAlloc(a, 500, m),
            };
        }
        return switch (git(io, a, root, &.{ "remote", "remove", name })) {
            .ok => |s| blk: {
                var o = JS.obj();
                JS.putStr(a, &o, "output", s) catch {};
                break :blk .{ .ok = o };
            },
            .err => |m| failAlloc(a, 500, m),
        };
    }
    if (std.mem.eql(u8, op, "branch-delete")) {
        if (!isBranchAllowed(branch)) return fail(400, "Invalid branch name.");
        switch (git(io, a, root, &.{ "check-ref-format", "--branch", branch })) {
            .ok => {},
            .err => |m| return failAlloc(a, 400, m),
        }
        if (!JS.truthy(JS.get(data, "confirm") orelse .null)) return fail(400, "Confirm deleting the merged branch.");
        return switch (git(io, a, root, &.{ "branch", "--delete", "--", branch })) {
            .ok => |s| blk: {
                var o = JS.obj();
                JS.putStr(a, &o, "output", s) catch {};
                break :blk .{ .ok = o };
            },
            .err => |m| failAlloc(a, 500, m),
        };
    }
    if (std.mem.eql(u8, op, "fetch") or std.mem.eql(u8, op, "pull") or std.mem.eql(u8, op, "push")) {
        if (!JS.truthy(JS.get(data, "confirm") orelse .null)) return fail(400, "Confirm the remote operation.");
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(a);
        args.append(a, op) catch {};
        if (std.mem.eql(u8, op, "pull")) args.append(a, "--ff-only") catch {};
        if (std.mem.eql(u8, op, "push")) {
            if (JS.string(data, "upstream")) |remote| if (remote.len != 0) {
                var found = false;
                switch (git(io, a, root, &.{"remote"})) {
                    .ok => |s| {
                        var it = std.mem.splitScalar(u8, s, '\n');
                        while (it.next()) |line| if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), remote)) {
                            found = true;
                        };
                    },
                    .err => {},
                }
                if (!found) return fail(400, "Choose a configured remote.");
                const cur = std.mem.trim(u8, switch (git(io, a, root, &.{ "branch", "--show-current" })) {
                    .ok => |s| s,
                    .err => "",
                }, " \t\r\n");
                if (cur.len == 0) return fail(400, "Switch to a branch before setting its upstream.");
                args.appendSlice(a, &.{ "--set-upstream", remote, cur }) catch {};
            };
        }
        return switch (git(io, a, root, args.items)) {
            .ok => |s| blk: {
                var o = JS.obj();
                JS.putStr(a, &o, "output", s) catch {};
                break :blk .{ .ok = o };
            },
            .err => |m| failAlloc(a, 500, m),
        };
    }
    if (std.mem.eql(u8, op, "switch") or std.mem.eql(u8, op, "branch") or std.mem.eql(u8, op, "merge") or std.mem.eql(u8, op, "worktree-add")) {
        if (!isBranchAllowed(branch)) return fail(400, "Invalid branch name.");
        switch (git(io, a, root, &.{ "check-ref-format", "--branch", branch })) {
            .ok => {},
            .err => |m| return failAlloc(a, 400, m),
        }
        if (std.mem.eql(u8, op, "worktree-add")) {
            const base = JS.string(data, "base") orelse "";
            return switch (gitflow.newWorktree(io, a, root, branch, base)) {
                .ok => |v| .{ .ok = v },
                .err => |e| failAlloc(a, e.status, e.message),
            };
        }
        const args: []const []const u8 = if (std.mem.eql(u8, op, "switch"))
            &.{ "switch", branch }
        else if (std.mem.eql(u8, op, "branch"))
            &.{ "switch", "-c", branch }
        else
            &.{ "merge", "--no-edit", branch };
        return switch (git(io, a, root, args)) {
            .ok => |s| blk: {
                var o = JS.obj();
                JS.putStr(a, &o, "output", s) catch {};
                break :blk .{ .ok = o };
            },
            .err => |m| failAlloc(a, 500, m),
        };
    }
    if (std.mem.eql(u8, op, "worktree-remove")) {
        const raw = JS.string(data, "path") orelse return fail(400, "Select a worktree.");
        const target = fsutil.canonicalize(io, a, raw);
        const st_res = gitStatus(io, a, root);
        const status = switch (st_res) {
            .ok => |v| v,
            .err => |e| return failAlloc(a, e.status, e.message),
        };
        var known = false;
        if (JS.get(status, "worktrees")) |ws| if (ws == .array) {
            for (ws.array.items) |w| {
                const wp = JS.string(w, "worktree") orelse continue;
                if (std.mem.eql(u8, fsutil.canonicalize(io, a, wp), target)) known = true;
            }
        };
        if (!known) return fail(400, "Unknown worktree.");
        if (std.mem.eql(u8, target, fsutil.canonicalize(io, a, root))) return fail(400, "Cannot remove the current worktree.");
        if (!JS.truthy(JS.get(data, "confirm") orelse .null)) return fail(400, "Confirm removing the clean worktree.");
        if (hasSessionRef(io, a, target, false)) return fail(409, "Move active conversations to Trash before removing their worktree.");
        if (folderLocked(io, a, target)) return fail(409, "A conversation is working in this folder.");
        return switch (git(io, a, root, &.{ "worktree", "remove", "--", target })) {
            .ok => |s| blk: {
                var o = JS.obj();
                JS.putStr(a, &o, "output", s) catch {};
                break :blk .{ .ok = o };
            },
            .err => |m| failAlloc(a, 409, m),
        };
    }
    if (std.mem.eql(u8, op, "stash")) {
        return switch (git(io, a, root, &.{ "stash", "push", "-u" })) {
            .ok => |s| blk: {
                var o = JS.obj();
                JS.putStr(a, &o, "output", s) catch {};
                break :blk .{ .ok = o };
            },
            .err => |m| failAlloc(a, 500, m),
        };
    }
    if (std.mem.eql(u8, op, "stash-pop")) {
        return switch (git(io, a, root, &.{ "stash", "pop" })) {
            .ok => |s| blk: {
                var o = JS.obj();
                JS.putStr(a, &o, "output", s) catch {};
                break :blk .{ .ok = o };
            },
            .err => |m| failAlloc(a, 500, m),
        };
    }
    return fail(400, "Unknown Git operation.");
}

// ---- project/session records, trash and workspaces ---------------------------------------------------------- //

fn homeOf(io: Io, a: Allocator) []const u8 {
    _ = io;
    return env.freehandHome(a) catch "/tmp";
}

fn allRecords(io: Io, a: Allocator, trash: bool) []J {
    const root = std.fs.path.join(a, &.{ homeOf(io, a), if (trash) "trash" else "sessions" }) catch return &.{};
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var out: std.ArrayList(J) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const p = std.fs.path.join(a, &.{ root, entry.name }) catch continue;
        const info = session_mod.info(io, a, p) catch null;
        const rec = if (info) |s| s else blk: {
            const raw = fsutil.readJson(io, a, std.fs.path.join(a, &.{ p, "session.json" }) catch "") orelse continue;
            if (raw != .object) continue;
            break :blk session_mod.SessionInfo{ .id = a.dupe(u8, entry.name) catch "", .path = p, .data = raw, .meta = JS.obj(), .turns = 0, .updated = fsutil.mtime(io, p) orelse 0, .asked = 0, .has_messages = false, .title = JS.string(raw, "title") orelse "" };
        };
        var o = JS.obj();
        JS.putStr(a, &o, "id", rec.id) catch {};
        JS.putStr(a, &o, "title", rec.title) catch {};
        JS.putStr(a, &o, "path", rec.path) catch {};
        if (JS.string(rec.data, "cwd") orelse JS.string(rec.data, "project")) |c| JS.putStr(a, &o, "cwd", c) catch {};
        JS.putFloat(a, &o, "updated", rec.updated) catch {};
        JS.putBool(a, &o, "trash", trash) catch {};
        out.append(a, o) catch {};
    }
    return out.toOwnedSlice(a) catch &.{};
}

fn canonicalOr(io: Io, a: Allocator, p: []const u8) []const u8 {
    return fsutil.canonicalize(io, a, p);
}

fn recordCwd(io: Io, a: Allocator, rec: J) []const u8 {
    const c = JS.string(rec, "cwd") orelse return "";
    if (c.len == 0) return "";
    return canonicalOr(io, a, c);
}

fn hasSessionRef(io: Io, a: Allocator, path: []const u8, include_trash: bool) bool {
    const target = canonicalOr(io, a, path);
    for ([_]bool{ false, true }) |tr| {
        if (tr and !include_trash) continue;
        for (allRecords(io, a, tr)) |rec| {
            const c = recordCwd(io, a, rec);
            if (c.len != 0 and std.mem.eql(u8, c, target)) return true;
        }
    }
    return false;
}

/// True when any session under this folder holds its lock (a turn is running in this or another process).
fn folderLocked(io: Io, a: Allocator, path: []const u8) bool {
    const target = canonicalOr(io, a, path);
    for ([_]bool{ false, true }) |tr| {
        for (allRecords(io, a, tr)) |rec| {
            const c = recordCwd(io, a, rec);
            if (c.len == 0 or !std.mem.eql(u8, c, target)) continue;
            const lockp = std.fs.path.join(a, &.{ JS.string(rec, "path") orelse continue, ".state", "session.lock" }) catch continue;
            if (!fsutil.exists(io, lockp)) continue;
            const g = fsutil.acquireLock(io, lockp, false) catch continue;
            if (g == null) return true;
            var guard = g.?;
            guard.release();
        }
    }
    return false;
}

fn inventory(io: Io, a: Allocator, root: []const u8) struct { bytes: u64, files: u64, partial: bool } {
    var size: u64 = 0;
    var count: u64 = 0;
    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(a);
    stack.append(a, root) catch return .{ .bytes = 0, .files = 0, .partial = false };
    while (stack.items.len > 0) {
        const dir = stack.pop().?;
        var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch continue;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |entry| {
            const full = std.fs.path.join(a, &.{ dir, entry.name }) catch continue;
            switch (entry.kind) {
                .sym_link => {},
                .directory => if (stack.items.len < 10000) stack.append(a, full) catch {},
                .file => {
                    const st = Io.Dir.cwd().statFile(io, full, .{}) catch continue;
                    size += st.size;
                    count += 1;
                    if (count >= 200_000) return .{ .bytes = size, .files = count, .partial = true };
                },
                else => {},
            }
        }
    }
    return .{ .bytes = size, .files = count, .partial = false };
}

const Statvfs = extern struct {
    f_bsize: c_ulong,
    f_frsize: c_ulong,
    f_blocks: c_ulong,
    f_bfree: c_ulong,
    f_bavail: c_ulong,
    f_files: c_ulong,
    f_ffree: c_ulong,
    f_favail: c_ulong,
    f_fsid: c_ulong,
    f_flag: c_ulong,
    f_namemax: c_ulong,
    __f_spare: [6]c_int,
};
extern "c" fn statvfs(path: [*:0]const u8, buf: *Statvfs) c_int;

fn diskFree(io: Io, a: Allocator, path: []const u8) u64 {
    _ = io;
    const z = a.dupeZ(u8, path) catch return 0;
    defer a.free(z);
    var st: Statvfs = undefined;
    if (statvfs(z.ptr, &st) != 0) return 0;
    return @as(u64, @intCast(st.f_bavail)) * @as(u64, @intCast(st.f_frsize));
}

fn trashList(io: Io, a: Allocator) Res {
    var items = JS.arr(a);
    for (allRecords(io, a, true)) |rec| {
        var o = JS.obj();
        for ([_][]const u8{ "id", "title", "cwd", "updated" }) |k| if (JS.get(rec, k)) |v| JS.put(a, &o, k, v) catch {};
        items.array.append(o) catch {};
    }
    var out = JS.obj();
    JS.put(a, &out, "items", items) catch {};
    return .{ .ok = out };
}

fn workspacesList(io: Io, a: Allocator) Res {
    const home = homeOf(io, a);
    const root = std.fs.path.join(a, &.{ home, "workspaces" }) catch return fail(500, "out of memory");
    const resolved_root = canonicalOr(io, a, root);
    var records: std.ArrayList(J) = .empty;
    defer records.deinit(a);
    for (allRecords(io, a, false)) |r| records.append(a, r) catch {};
    for (allRecords(io, a, true)) |r| records.append(a, r) catch {};
    var items = JS.arr(a);
    if (Io.Dir.cwd().openDir(io, root, .{ .iterate = true })) |d0| {
        var d = d0;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const p = std.fs.path.join(a, &.{ root, entry.name }) catch continue;
            if (!fsutil.isDir(io, p)) continue;
            const real = canonicalOr(io, a, p);
            if (!within(real, resolved_root) or std.mem.eql(u8, real, resolved_root)) continue;
            const inv = inventory(io, a, p);
            var owners = JS.arr(a);
            for (records.items) |rec| {
                const c = recordCwd(io, a, rec);
                if (c.len == 0 or !std.mem.eql(u8, c, real)) continue;
                var own = JS.obj();
                for ([_][]const u8{ "id", "title", "trash" }) |k| if (JS.get(rec, k)) |v| JS.put(a, &own, k, v) catch {};
                owners.array.append(own) catch {};
            }
            var o = JS.obj();
            JS.putStr(a, &o, "id", entry.name) catch {};
            JS.putStr(a, &o, "path", p) catch {};
            JS.putInt(a, &o, "bytes", @intCast(inv.bytes)) catch {};
            JS.putInt(a, &o, "files", @intCast(inv.files)) catch {};
            JS.putBool(a, &o, "partial", inv.partial) catch {};
            JS.put(a, &o, "owners", owners) catch {};
            items.array.append(o) catch {};
        }
    } else |_| {}
    var out = JS.obj();
    JS.put(a, &out, "items", items) catch {};
    JS.putInt(a, &out, "free", @intCast(diskFree(io, a, home))) catch {};
    return .{ .ok = out };
}

fn trueEntries(io: Io, a: Allocator, root: []const u8, direct_only: bool) []const []const u8 {
    const resolved = canonicalOr(io, a, root);
    var d0 = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return &.{};
    defer d0.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    var it = d0.iterate();
    while (it.next(io) catch null) |entry| {
        if (!direct_only and entry.kind == .directory) {
            const p = std.fs.path.join(a, &.{ root, entry.name }) catch continue;
            for (trueEntries(io, a, p, false)) |sub| out.append(a, sub) catch {};
            continue;
        }
        if (entry.kind != .file) continue;
        const p = std.fs.path.join(a, &.{ root, entry.name }) catch continue;
        if (!within(canonicalOr(io, a, p), resolved)) continue;
        out.append(a, p) catch {};
    }
    return out.toOwnedSlice(a) catch &.{};
}

// ---- connections, advanced settings, skills, scripts --------------------------------------------------------- //

pub const ADVANCED = [_][]const u8{ "provider", "model", "api_base", "api_key_env", "auth", "reasoning_effort", "gateway", "request_extra", "bash_timeout_s", "retry_budget_s", "shell_environment_policy", "request_max_retries", "stream_max_retries", "unbounded_connection_retries", "stream_idle_timeout_ms", "compaction", "context_window", "max_output_tokens", "model_options" };

const STATE_KEYS = [_][]const u8{ "folded", "next", "theme", "sidebar", "drawer", "codeWrap", "wide", "noside" };
const STATE_LIMIT: usize = 48_000_000;
var state_mutex: Io.Mutex = .init;
pub var started_at: f64 = 0;

fn defaultModel(a: Allocator, provider: []const u8) J {
    _ = a;
    if (providers.preset(provider)) |p| if (p.model.len != 0) return JS.str(p.model);
    return switch (providers.Kind.parse(provider) catch .responses) {
        .anthropic => JS.str("claude-opus-5-5"),
        .chat => .null,
        .responses => JS.str(settings.DEFAULT_MODEL),
    };
}

fn statePath(io: Io, a: Allocator) []const u8 {
    _ = io;
    return std.fs.path.join(a, &.{ env.freehandHome(a) catch "/tmp", "workbench-state.json" }) catch "";
}

pub fn stateRead(io: Io, a: Allocator) J {
    const raw = fsutil.readJson(io, a, statePath(io, a)) orelse return JS.obj();
    const ui = JS.get(raw, "ui") orelse return JS.obj();
    return if (ui == .object) ui else JS.obj();
}

fn statePatch(io: Io, a: Allocator, data: J) Res {
    const changes = JS.get(data, "changes") orelse return fail(400, "Invalid UI state patch.");
    if (changes != .object or changes.object.count() > 100) return fail(400, "Invalid UI state patch.");
    const client_j = JS.get(data, "client") orelse .null;
    const client: []const u8 = switch (client_j) {
        .null => "",
        .string => |s| if (@import("compaction.zig").utf8Len(s) <= 80) s else return fail(400, "Invalid draft revision."),
        else => return fail(400, "Invalid draft revision."),
    };
    const seq: i64 = switch (JS.get(data, "seq") orelse .null) {
        .null => 0,
        .integer => |n| if (n >= 0) n else return fail(400, "Invalid draft revision."),
        else => return fail(400, "Invalid draft revision."),
    };
    state_mutex.lock(io) catch return fail(500, "Could not lock UI state.");
    defer state_mutex.unlock(io);
    var file = fsutil.readJson(io, a, statePath(io, a)) orelse JS.obj();
    if (file != .object) file = JS.obj();
    var ui: J = JS.get(file, "ui") orelse JS.obj();
    if (ui != .object) ui = JS.obj();
    var revisions: J = JS.get(file, "revisions") orelse JS.obj();
    if (revisions != .object) revisions = JS.obj();
    var cit = changes.object.iterator();
    while (cit.next()) |e| {
        const key = e.key_ptr.*;
        if (key.len > 200) return fail(400, "Unknown UI state key.");
        var allowed = std.mem.startsWith(u8, key, "freehand.");
        for (STATE_KEYS) |k| if (std.mem.eql(u8, k, key)) {
            allowed = true;
        };
        if (!allowed) return fail(400, "Unknown UI state key.");
        var value = e.value_ptr.*;
        if (value == .object) {
            var merged: J = JS.obj();
            if (JS.string(ui, key)) |text| {
                if (JS.parseMaybe(a, text)) |parsed| if (parsed == .object) {
                    merged = parsed;
                };
            }
            var items = value.object.iterator();
            while (items.next()) |item| {
                const rev_key = std.fmt.allocPrint(a, "{s}\x1f{s}", .{ key, item.key_ptr.* }) catch return fail(500, "out of memory");
                if (client.len != 0) {
                    if (JS.get(revisions, rev_key)) |old| {
                        if (JS.intOf(old) >= seq) continue;
                    }
                    JS.putInt(a, &revisions, rev_key, seq) catch {};
                } else JS.putStr(a, &revisions, rev_key, a.dupe(u8, key) catch "") catch {};
                if (item.value_ptr.* == .null) _ = merged.object.orderedRemove(item.key_ptr.*) else merged.object.put(a, item.key_ptr.*, item.value_ptr.*) catch {};
            }
            value = JS.str(JS.unicode(a, merged) catch "{}");
        } else if (client.len != 0) {
            if (JS.get(revisions, key)) |old| {
                if (JS.intOf(old) >= seq) continue;
            }
            JS.putInt(a, &revisions, key, seq) catch {};
        }
        if (value == .null) {
            _ = ui.object.orderedRemove(key);
        } else if (value == .string) {
            if (value.string.len > STATE_LIMIT) return fail(400, "UI state is too large or invalid.");
            ui.object.put(a, key, value) catch {};
        } else return fail(400, "UI state is too large or invalid.");
    }
    var total: usize = 0;
    var it = ui.object.iterator();
    while (it.next()) |e| if (e.value_ptr.* == .string) {
        total += e.value_ptr.string.len;
    };
    if (total > 96_000_000) return fail(400, "Saved drafts exceed 96 MB. Remove some attachments before saving more.");
    JS.put(a, &file, "ui", ui) catch {};
    JS.put(a, &file, "revisions", revisions) catch {};
    const path = statePath(io, a);
    fsutil.atomicWriteJson(io, a, path, file, 0o600) catch return fail(500, "Could not save UI state.");
    var out = JS.obj();
    JS.putBool(a, &out, "ok", true) catch {};
    return .{ .ok = out };
}

fn endpointOk(a: Allocator, value: J) ?[]const u8 {
    const v = JS.strOf(value) orelse return null;
    const scheme_end = std.mem.indexOf(u8, v, "://") orelse return null;
    const scheme = v[0..scheme_end];
    if (!std.mem.eql(u8, scheme, "http") and !std.mem.eql(u8, scheme, "https")) return null;
    const rest = v[scheme_end + 3 ..];
    if (std.mem.indexOfAny(u8, rest, "?#") != null) return null;
    const authority_end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..authority_end];
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null) return null;
    var host = authority;
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return null;
        host = authority[1..close];
    } else if (std.mem.indexOfScalar(u8, authority, ':')) |c| host = authority[0..c];
    const lower = std.ascii.allocLowerString(a, host) catch return null;
    const local = std.mem.eql(u8, scheme, "https") or std.mem.eql(u8, lower, "127.0.0.1") or std.mem.eql(u8, lower, "localhost") or std.mem.eql(u8, lower, "::1");
    if (!local) return null;
    return std.mem.trimEnd(u8, v, "/");
}

fn validateAdvanced(a: Allocator, values: J) ?[]const u8 {
    if (values != .object) return "Advanced settings must be a JSON object.";
    var it = values.object.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        const value = e.value_ptr.*;
        if (value == .null) continue;
        if (std.mem.eql(u8, key, "compaction")) {
            if (compaction.validate(value)) |msg| return msg;
        } else if (std.mem.eql(u8, key, "api_base")) {
            if (endpointOk(a, value) == null) return "Invalid endpoint URL.";
        } else if (std.mem.eql(u8, key, "gateway")) {
            if (value != .object) return "Gateway must be a JSON object.";
            var giter = value.object.iterator();
            while (giter.next()) |ge| {
                const gk = ge.key_ptr.*;
                if (!std.mem.eql(u8, gk, "api_base") and !std.mem.eql(u8, gk, "api_key_env") and !std.mem.eql(u8, gk, "accounts") and !std.mem.eql(u8, gk, "anthropic_api_base")) return "Gateway uses api_base, api_key_env, accounts and optional anthropic_api_base.";
            }
            if (endpointOk(a, JS.get(value, "api_base") orelse .null) == null) return "Invalid endpoint URL.";
            if (JS.get(value, "anthropic_api_base")) |ab| {
                if (ab != .null and endpointOk(a, ab) == null) return "Invalid endpoint URL.";
            }
            if (JS.get(value, "accounts")) |accounts| {
                if (accounts != .object or accounts.object.count() > 100) return "Gateway accounts must map model prefixes to account names.";
                var ait = accounts.object.iterator();
                while (ait.next()) |ae| if (ae.value_ptr.* != .string) return "Gateway accounts must map model prefixes to account names.";
            }
            if (!envNameOk(JS.string(value, "api_key_env") orelse "OPENAI_API_KEY")) return "Choose the environment variable containing the gateway key.";
        } else if (std.mem.eql(u8, key, "provider")) {
            const p = JS.strOf(value) orelse return "Unknown provider.";
            if (p.len == 0 or !providers.isKnown(p)) return "Unknown provider.";
        } else if (std.mem.eql(u8, key, "auth")) {
            const p = JS.strOf(value) orelse return "Unknown authentication method.";
            if (!std.mem.eql(u8, p, "auto") and !std.mem.eql(u8, p, "chatgpt") and !std.mem.eql(u8, p, "api_key") and !std.mem.eql(u8, p, "none")) return "Unknown authentication method.";
        } else if (std.mem.eql(u8, key, "api_key_env")) {
            const p = JS.strOf(value) orelse return "Choose the environment variable containing the API key.";
            if (!envNameOk(p)) return "Choose the environment variable containing the API key.";
        } else if (std.mem.eql(u8, key, "context_window") or std.mem.eql(u8, key, "max_output_tokens")) {
            if (value != .integer or value.integer < 1 or value.integer > 100_000_000) return "Invalid token limit.";
        } else if (std.mem.eql(u8, key, "model_options")) {
            if (value != .object or value.object.count() > 200) return "Model options must be an object of model IDs.";
            var mit = value.object.iterator();
            while (mit.next()) |me| {
                const model = me.key_ptr.*;
                if (model.len == 0 or @import("compaction.zig").utf8Len(model) > 1000 or me.value_ptr.* != .object) return "Invalid model options.";
                var oit = me.value_ptr.object.iterator();
                while (oit.next()) |oe| {
                    const ok = std.mem.eql(u8, oe.key_ptr.*, "context_window") or std.mem.eql(u8, oe.key_ptr.*, "max_output_tokens") or std.mem.eql(u8, oe.key_ptr.*, "reasoning_effort") or std.mem.eql(u8, oe.key_ptr.*, "request_extra");
                    if (!ok) return "Invalid model options.";
                }
                if (validateAdvanced(a, me.value_ptr.*)) |msg| return msg;
            }
        } else if (std.mem.eql(u8, key, "request_extra") or std.mem.eql(u8, key, "shell_environment_policy")) {
            if (value != .object) return "This setting must be a JSON object.";
        } else if (std.mem.eql(u8, key, "bash_timeout_s") or std.mem.eql(u8, key, "retry_budget_s")) {
            if (JS.number(value) == null or JS.number(value).? < 1.0 or JS.number(value).? > 86400.0) return "Timeout must be 1-86400 seconds.";
        } else if (std.mem.eql(u8, key, "request_max_retries") or std.mem.eql(u8, key, "stream_max_retries")) {
            if (value != .integer or value.integer < 0 or value.integer > 100) return "Retries must be 0-100.";
        } else if (std.mem.eql(u8, key, "stream_idle_timeout_ms")) {
            if (value != .integer or value.integer < 1 or value.integer > 86_400_000) return "Timeout must be 1-86400000 milliseconds.";
        } else if (std.mem.eql(u8, key, "unbounded_connection_retries")) {
            if (value != .bool) return "unbounded_connection_retries must be true or false.";
        } else {
            const s = JS.strOf(value) orelse return "Invalid setting.";
            if (@import("compaction.zig").utf8Len(s) > 1000) return "Invalid setting.";
        }
    }
    return null;
}

fn validateConnection(a: Allocator, config_v: J) union(enum) { ok: J, err: []const u8 } {
    if (config_v != .object) return .{ .err = "Unknown connection setting." };
    var it = config_v.object.iterator();
    while (it.next()) |e| {
        var ok = false;
        for (settings.CONNECTION_SETTINGS) |k| if (std.mem.eql(u8, k, e.key_ptr.*)) {
            ok = true;
        };
        if (!ok) return .{ .err = "Unknown connection setting." };
    }
    const rendered = JS.unicode(a, config_v) catch return .{ .err = "Connection is too large." };
    if (rendered.len > 100_000) return .{ .err = "Connection is too large." };
    if (validateAdvanced(a, config_v)) |msg| return .{ .err = msg };
    var clean = JS.obj();
    var cit = config_v.object.iterator();
    while (cit.next()) |e| if (e.value_ptr.* != .null) clean.object.put(a, e.key_ptr.*, e.value_ptr.*) catch {};
    if (JS.get(clean, "provider") == null) JS.putStr(a, &clean, "provider", "openai-responses") catch {};
    providers.canonicalizeConfig(a, &clean) catch return .{ .err = "Unknown provider." };
    const provider = JS.string(clean, "provider") orelse "openai-responses";
    const auth_mode = JS.string(clean, "auth") orelse "auto";
    if (std.mem.eql(u8, auth_mode, "none") and std.mem.eql(u8, provider, "anthropic")) return .{ .err = "Anthropic Messages currently requires an API key; use an API-key connection." };
    if (std.mem.eql(u8, auth_mode, "chatgpt")) {
        const base = std.mem.trimEnd(u8, JS.string(clean, "api_base") orelse "https://api.openai.com/v1", "/");
        if (!std.mem.eql(u8, provider, "openai-responses") or JS.truthy(JS.get(clean, "gateway") orelse .null) or !std.mem.eql(u8, base, "https://api.openai.com/v1")) {
            return .{ .err = "ChatGPT sign-in requires the official OpenAI Responses endpoint." };
        }
    }
    if (JS.get(clean, "api_base")) |base| {
        if (JS.truthy(base)) if (endpointOk(a, base)) |e| {
            JS.putStr(a, &clean, "api_base", e) catch {};
        };
    }
    return .{ .ok = clean };
}

pub fn credentialFor(a: Allocator, io: Io, cfg: J) J {
    return credential(a, io, cfg);
}

fn credential(a: Allocator, io: Io, cfg: J) J {
    const provider = JS.string(cfg, "provider") orelse "openai-responses";
    const kind = providers.Kind.parse(provider) catch .responses;
    const configured_mode = JS.string(cfg, "auth") orelse "auto";
    const mode = if (std.mem.eql(u8, configured_mode, "auto")) providers.presetAuth(provider) else configured_mode;
    var env_name: []const u8 = providers.presetApiKeyEnv(provider);
    if (JS.get(cfg, "gateway")) |gw| if (gw == .object) {
        if (JS.string(gw, "api_key_env")) |v| {
            if (v.len != 0) env_name = v;
        }
    };
    if (JS.string(cfg, "api_key_env")) |v| {
        if (v.len != 0) env_name = v;
    }
    var saved = false;
    if (auth.Store.init(io, a)) |store| {
        for (store.apiKeys()) |kv| if (std.mem.eql(u8, kv.name, env_name)) {
            saved = true;
        };
        var source: []const u8 = "";
        var env_present = false;
        if (env.get(env_name)) |v| {
            if (v.len != 0) env_present = true;
        }
        if (std.mem.eql(u8, mode, "none")) {
            source = "none";
        } else if (std.mem.eql(u8, mode, "chatgpt") and auth.Store.hasLogin(io, a)) {
            source = "sign-in";
        } else if (env_present) {
            source = "environment";
        } else if (saved) {
            source = "saved";
        } else if (std.mem.eql(u8, mode, "auto") and kind == .responses and
            std.mem.eql(u8, std.mem.trimEnd(u8, JS.string(cfg, "api_base") orelse providers.presetApiBase(provider), "/"), std.mem.trimEnd(u8, providers.Kind.responses.apiBase(), "/")) and
            auth.sessionKeyOverride() == null and auth.Store.hasLogin(io, a))
        {
            source = "sign-in";
        }
        var out = JS.obj();
        JS.putStr(a, &out, "source", source) catch {};
        JS.putStr(a, &out, "variable", env_name) catch {};
        JS.putBool(a, &out, "ready", source.len != 0) catch {};
        JS.putBool(a, &out, "saved", saved) catch {};
        return out;
    } else |_| {}
    var out = JS.obj();
    JS.putStr(a, &out, "source", "") catch {};
    JS.putStr(a, &out, "variable", env_name) catch {};
    JS.putBool(a, &out, "ready", false) catch {};
    JS.putBool(a, &out, "saved", false) catch {};
    return out;
}

fn materialized(io: Io, a: Allocator) union(enum) { ok: J, err: []const u8 } {
    const st = settings.readSettings(io, a) catch return .{ .err = "Could not read settings." };
    const current = switch (st) {
        .ok => |v| v,
        .err => |m| return .{ .err = m },
    };
    const mat = connections.materialize(io, a, current) catch return .{ .err = "Could not materialize connections." };
    return switch (mat) {
        .ok => |v| .{ .ok = v },
        .err => |m| .{ .err = m },
    };
}

fn connectionsOverview(io: Io, a: Allocator) Res {
    const data = switch (materialized(io, a)) {
        .ok => |v| v,
        .err => |m| return failAlloc(a, 400, m),
    };
    var presets = JS.arr(a);
    for ([_][3][]const u8{
        .{ "custom", "Custom compatible service", "{\"provider\":\"openai-chat\",\"auth\":\"api_key\"}" },
        .{ "chatgpt", "ChatGPT sign-in", "{\"provider\":\"openai-responses\",\"auth\":\"chatgpt\"}" },
        .{ "ollama", "Ollama (local)", "{\"provider\":\"openai-chat\",\"api_base\":\"http://localhost:11434/v1\",\"auth\":\"none\"}" },
        .{ "lmstudio", "LM Studio (local)", "{\"provider\":\"openai-chat\",\"api_base\":\"http://localhost:1234/v1\",\"auth\":\"none\"}" },
        .{ "vllm", "vLLM (local)", "{\"provider\":\"openai-chat\",\"api_base\":\"http://localhost:8000/v1\",\"auth\":\"none\"}" },
    }) |p| {
        var o = JS.obj();
        JS.putStr(a, &o, "id", p[0]) catch {};
        JS.putStr(a, &o, "name", p[1]) catch {};
        JS.put(a, &o, "config", JS.parseMaybe(a, p[2]) orelse JS.obj()) catch {};
        presets.array.append(o) catch {};
    }
    for (connections.SERVICES) |spec| {
        var cfg = JS.obj();
        JS.putStr(a, &cfg, "provider", spec.provider) catch {};
        JS.putStr(a, &cfg, "api_key_env", spec.api_key_env) catch {};
        if (spec.api_base.len != 0) JS.putStr(a, &cfg, "api_base", spec.api_base) catch {};
        if (spec.model.len != 0) JS.putStr(a, &cfg, "model", spec.model) catch {};
        JS.putStr(a, &cfg, "auth", "api_key") catch {};
        var o = JS.obj();
        JS.putStr(a, &o, "id", spec.name) catch {};
        JS.putStr(a, &o, "name", spec.label) catch {};
        JS.put(a, &o, "config", cfg) catch {};
        presets.array.append(o) catch {};
    }
    var items = JS.arr(a);
    if (JS.get(data, "connections")) |conns| if (conns == .object) {
        var it = conns.object.iterator();
        while (it.next()) |e| {
            const cfg = JS.get(e.value_ptr.*, "config") orelse JS.obj();
            const provider = JS.string(cfg, "provider") orelse "openai-responses";
            var o = JS.obj();
            JS.putStr(a, &o, "id", e.key_ptr.*) catch {};
            JS.put(a, &o, "name", JS.get(e.value_ptr.*, "name") orelse JS.str("")) catch {};
            JS.put(a, &o, "config", cfg) catch {};
            JS.put(a, &o, "credential", credential(a, io, cfg)) catch {};
            JS.put(a, &o, "default_model", defaultModel(a, provider)) catch {};
            items.array.append(o) catch {};
        }
    };
    var out = JS.obj();
    JS.put(a, &out, "active", JS.get(data, "active_connection") orelse .null) catch {};
    JS.put(a, &out, "items", items) catch {};
    JS.put(a, &out, "presets", presets) catch {};
    return .{ .ok = out };
}

fn connectionModels(io: Io, a: Allocator, cwd: []const u8, data: J) Res {
    const material = switch (materialized(io, a)) {
        .ok => |v| v,
        .err => |m| return failAlloc(a, 400, m),
    };
    const cid = JS.string(data, "id") orelse return fail(404, "Connection not found.");
    const conns = JS.get(material, "connections") orelse return fail(404, "Connection not found.");
    if (conns != .object) return fail(404, "Connection not found.");
    const rec = conns.object.get(cid) orelse return fail(404, "Connection not found.");
    const cfg_v = JS.get(rec, "config") orelse JS.obj();
    return modelsFor(io, a, cwd, cfg_v);
}

/// Fetch the models offered by a connection config (or the current settings when config_override is null), bounded
/// by the active connection's own endpoint and credentials.
pub fn modelsFor(io: Io, a: Allocator, cwd: []const u8, config_override: ?J) Res {
    var cfg_j: J = undefined;
    if (config_override) |override| {
        var overrides = JS.obj();
        JS.putStr(a, &overrides, "provider", JS.string(override, "provider") orelse "openai-responses") catch {};
        const made = settings.newConfig(io, a, cwd, true, overrides) catch return fail(500, "Could not resolve configuration.");
        cfg_j = switch (made) {
            .ok => |v| v,
            .err => |m| return failAlloc(a, 400, m),
        };
        for (settings.CONNECTION_SETTINGS) |k| _ = cfg_j.object.orderedRemove(k);
        for ([_][]const u8{ "accounts", "model_defaults", "connection_id", "gateway" }) |k| _ = cfg_j.object.orderedRemove(k);
        const provider = JS.string(override, "provider") orelse "openai-responses";
        const chosen = providers.preset(provider) orelse return fail(400, "Unknown provider.");
        const kind = chosen.kind;
        JS.putStr(a, &cfg_j, "provider", kind.name()) catch {};
        const preset_base: []const u8 = if (chosen.api_base.len != 0) chosen.api_base else kind.apiBase();
        if (preset_base.len != 0) JS.putStr(a, &cfg_j, "api_base", preset_base) catch {};
        JS.putStr(a, &cfg_j, "api_key_env", providers.presetApiKeyEnv(provider)) catch {};
        JS.putStr(a, &cfg_j, "auth", chosen.auth) catch {};
        if (chosen.model.len != 0) JS.putStr(a, &cfg_j, "model", chosen.model) catch {};
        var oit = override.object.iterator();
        while (oit.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "provider")) continue;
            cfg_j.object.put(a, e.key_ptr.*, e.value_ptr.*) catch {};
        }
        if (JS.get(override, "gateway")) |gw| if (gw == .object and gw.object.count() != 0) {
            const model = JS.string(override, "model") orelse settings.DEFAULT_MODEL;
            const route = settings.gatewayRoute(a, model, gw);
            if (route == .object) {
                var rit = route.object.iterator();
                while (rit.next()) |e| cfg_j.object.put(a, e.key_ptr.*, e.value_ptr.*) catch {};
            }
        };
    } else {
        const made = settings.newConfig(io, a, cwd, true, JS.obj()) catch return fail(500, "Could not resolve configuration.");
        cfg_j = switch (made) {
            .ok => |v| v,
            .err => |m| return failAlloc(a, 400, m),
        };
    }
    var cfg = config.Config.fromJson(a, cfg_j) catch return fail(400, "Invalid connection configuration.");
    const kind = providers.Kind.of(&cfg) catch return fail(400, "Unknown provider.");
    const configured_name = cfg.text("provider") orelse kind.name();
    const env_name = cfg.text("api_key_env") orelse providers.presetApiKeyEnv(configured_name);
    const token = auth.sessionKey(io, a, env_name) orelse "";
    const base = cfg.text("api_base") orelse providers.presetApiBase(configured_name);
    const auth_mode = cfg.text("auth") orelse "auto";
    var models = JS.arr(a);
    if (kind == .anthropic and token.len == 0) return fail(400, "No Anthropic API key: save one in Connections or set the key variable.");
    if (token.len == 0 and kind != .chat and !std.mem.eql(u8, auth_mode, "none")) {
        var empty = JS.obj();
        JS.put(a, &empty, "models", models) catch {};
        JS.put(a, &empty, "current", JS.get(cfg.v, "model") orelse .null) catch {};
        return .{ .ok = empty };
    }
    switch (models_mod.refreshModels(io, a, token, base, kind.name()) catch |e| {
        if (e == error.OutOfMemory) return fail(500, "out of memory");
        return fail(502, "Could not load models. Check the endpoint, credentials and network. This service may not support model discovery; a model ID can still be entered manually.");
    }) {
        .ok => |list| {
            for (list) |m| {
                const slug = switch (m) {
                    .string => |s| s,
                    .object => JS.string(m, "slug") orelse JS.string(m, "id") orelse continue,
                    else => continue,
                };
                if (slug.len != 0) models.array.append(JS.str(slug)) catch {};
            }
        },
        .err => return fail(502, "Could not load models. Check the endpoint, credentials and network. This service may not support model discovery; a model ID can still be entered manually."),
    }
    var out = JS.obj();
    JS.put(a, &out, "models", models) catch {};
    JS.put(a, &out, "current", JS.get(cfg.v, "model") orelse .null) catch {};
    return .{ .ok = out };
}

fn boolField(data: J, key: []const u8) ?bool {
    const v = JS.get(data, key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn connectionMutate(io: Io, a: Allocator, data: J) Res {
    const op = JS.string(data, "operation") orelse "save";
    if (!std.mem.eql(u8, op, "save") and !std.mem.eql(u8, op, "activate") and !std.mem.eql(u8, op, "delete")) return fail(400, "Unknown connection operation.");
    for ([_][]const u8{ "default", "remove_key", "confirm" }) |flag| {
        if (JS.get(data, flag) != null and boolField(data, flag) == null) return fail(400, "Boolean flag must be true or false.");
    }
    const id_raw = JS.get(data, "id") orelse .null;
    var cid: ?[]const u8 = null;
    if (id_raw != .null) {
        if (id_raw != .string or !isIdent(id_raw.string)) return fail(400, "Invalid connection ID.");
        cid = id_raw.string;
    }
    var config_v: ?J = null;
    if (std.mem.eql(u8, op, "save")) {
        switch (validateConnection(a, JS.get(data, "config") orelse .null)) {
            .ok => |v| config_v = v,
            .err => |m| return failAlloc(a, 400, m),
        }
    }
    var name: []const u8 = "";
    var key: ?[]const u8 = null;
    if (std.mem.eql(u8, op, "save")) {
        const raw_name = JS.string(data, "name") orelse "";
        name = std.mem.trim(u8, raw_name, " \t\r\n");
        if (name.len == 0 or compaction.utf8Len(name) > 80) return fail(400, "Name the connection (1-80 characters).");
        if (JS.get(data, "key")) |k| {
            if (k != .null) {
                if (k != .string or std.mem.trim(u8, k.string, " \t\r\n").len == 0 or compaction.utf8Len(k.string) > 20000) return fail(400, "Invalid API key.");
                key = k.string;
            }
        }
        if (key != null and boolField(data, "remove_key") == true) return fail(400, "Choose either replacing or removing the key.");
    }
    var lock_g = (settings.lock(io, a) catch return fail(500, "Could not lock settings.")) orelse return fail(500, "Settings are locked.");
    defer lock_g.release();
    const settings_data = switch (settings.readSettings(io, a) catch return fail(500, "Could not read settings.")) {
        .ok => |v| v,
        .err => |m| return failAlloc(a, 400, m),
    };
    const mat_res = connections.materialize(io, a, settings_data) catch return fail(500, "Could not materialize connections.");
    var material = switch (mat_res) {
        .ok => |v| v,
        .err => |m| return failAlloc(a, 400, m),
    };
    const active = JS.string(material, "active_connection") orelse "";
    if (cid) |c| {
        const conns = JS.get(material, "connections") orelse JS.obj();
        if (conns != .object or conns.object.get(c) == null) return fail(404, "Connection not found.");
    }
    if (std.mem.eql(u8, op, "save")) {
        var cfg = config_v.?;
        const provider = JS.string(cfg, "provider") orelse "openai-responses";
        if ((cid != null and std.mem.eql(u8, cid.?, active)) or boolField(data, "default") == true) {
            if (!JS.truthy(JS.get(cfg, "model") orelse .null) and defaultModel(a, provider) == .null) return fail(400, "Choose a default model before using this connection for new conversations.");
        }
        var conns = JS.get(material, "connections") orelse JS.obj();
        if (cid == null and conns.object.count() >= 100) return fail(400, "At most 100 connections may be saved.");
        const id: []const u8 = cid orelse blk: {
            const hex = core.uuid4Hex(io, a) catch "000000000000";
            break :blk a.dupe(u8, hex[0..@min(12, hex.len)]) catch "new";
        };
        if (!JS.truthy(JS.get(cfg, "api_key_env") orelse .null) and !JS.truthy(JS.get(cfg, "gateway") orelse .null) and !std.mem.eql(u8, id, "current")) {
            const upper = std.ascii.allocUpperString(a, id) catch id;
            JS.putStr(a, &cfg, "api_key_env", std.fmt.allocPrint(a, "FREEHAND_CONNECTION_{s}_API_KEY", .{upper}) catch "FREEHAND_CONNECTION_API_KEY") catch {};
        }
        if (key != null or boolField(data, "remove_key") == true) {
            var env_name: []const u8 = "";
            if (JS.get(cfg, "gateway")) |gw| if (gw == .object) if (JS.string(gw, "api_key_env")) |v| if (v.len != 0) {
                env_name = v;
            };
            if (env_name.len == 0) env_name = JS.string(cfg, "api_key_env") orelse providers.presetApiKeyEnv(provider);
            if (env_name.len == 0) env_name = "OPENAI_API_KEY";
            const store = auth.Store.init(io, a) catch return fail(500, "Could not open credential store.");
            const trimmed: ?[]const u8 = if (key) |k| std.mem.trim(u8, k, " \t\r\n") else null;
            _ = store.setApiKey(env_name, if (trimmed) |t| if (t.len == 0) null else t else null) catch return fail(500, "Could not save the API key.");
        }
        if (std.mem.eql(u8, id, active)) {
            for (settings.CONNECTION_SETTINGS) |k| _ = material.object.orderedRemove(k);
            var cit = cfg.object.iterator();
            while (cit.next()) |e| material.object.put(a, e.key_ptr.*, e.value_ptr.*) catch {};
        }
        var profile = JS.obj();
        JS.putStr(a, &profile, "name", name) catch {};
        JS.put(a, &profile, "config", cfg) catch {};
        if (material.object.getPtr("connections")) |cp| {
            if (cp.* != .object) cp.* = JS.obj();
            cp.object.put(a, id, profile) catch {};
        } else {
            var cp = JS.obj();
            cp.object.put(a, id, profile) catch {};
            material.object.put(a, "connections", cp) catch {};
        }
        if (boolField(data, "default") == true) connections.activate(a, &material, id);
        cid = id;
    } else if (std.mem.eql(u8, op, "activate")) {
        const id = cid orelse return fail(400, "Choose a connection.");
        const conns = JS.get(material, "connections") orelse JS.obj();
        const cfg = if (conns == .object) JS.getPath(conns.object.get(id) orelse .null, &.{"config"}) orelse JS.obj() else JS.obj();
        const provider = JS.string(cfg, "provider") orelse "openai-responses";
        if (!JS.truthy(JS.get(cfg, "model") orelse .null) and defaultModel(a, provider) == .null) return fail(400, "Choose a default model before using this connection for new conversations.");
        connections.activate(a, &material, id);
    } else {
        const id = cid orelse return fail(400, "Choose a connection.");
        if (std.mem.eql(u8, id, active)) return fail(409, "Choose another default connection before deleting this one.");
        if (boolField(data, "confirm") != true) return fail(400, "Confirm connection removal.");
        if (material.object.getPtr("connections")) |conns| {
            if (conns.* == .object) _ = conns.object.orderedRemove(id);
        }
    }
    settings.writeSettings(io, a, material) catch return fail(500, "Could not save the connection. A submitted credential change may already be saved; check disk permissions and try again.");
    var out = JS.obj();
    if (cid) |c| JS.putStr(a, &out, "id", c) catch {} else JS.putNull(a, &out, "id") catch {};
    JS.putBool(a, &out, "ok", true) catch {};
    return .{ .ok = out };
}

fn advancedGet(io: Io, a: Allocator) Res {
    const cur = switch (settings.readSettings(io, a) catch return fail(500, "Could not read settings.")) {
        .ok => |v| v,
        .err => |m| return failAlloc(a, 400, m),
    };
    var values = JS.obj();
    for (ADVANCED) |k| if (JS.get(cur, k)) |v| JS.put(a, &values, k, v) catch {};
    var defaults = JS.obj();
    var mods = JS.obj();
    JS.put(a, &mods, "openai-responses", JS.str(settings.DEFAULT_MODEL)) catch {};
    JS.put(a, &mods, "anthropic", JS.str("claude-opus-5-5")) catch {};
    JS.putNull(a, &mods, "openai-chat") catch {};
    JS.put(a, &defaults, "models", mods) catch {};
    JS.putStr(a, &defaults, "reasoning_effort", "high") catch {};
    var provs = JS.arr(a);
    for ([_][]const u8{ "openai-responses", "openai-chat", "anthropic" }) |p| provs.array.append(JS.str(p)) catch {};
    var out = JS.obj();
    JS.put(a, &out, "values", values) catch {};
    JS.put(a, &out, "defaults", defaults) catch {};
    JS.put(a, &out, "providers", provs) catch {};
    return .{ .ok = out };
}

fn advancedPost(io: Io, a: Allocator, data: J) Res {
    const values = JS.get(data, "values") orelse return fail(400, "Unknown advanced setting.");
    if (values != .object) return fail(400, "Unknown advanced setting.");
    var it = values.object.iterator();
    while (it.next()) |e| {
        var ok = false;
        for (ADVANCED) |k| if (std.mem.eql(u8, k, e.key_ptr.*)) {
            ok = true;
        };
        if (!ok) return fail(400, "Unknown advanced setting.");
    }
    const rendered_values = JS.unicode(a, values) catch return fail(500, "out of memory");
    if (rendered_values.len > 100_000) return fail(400, "Settings are too large.");
    if (validateAdvanced(a, values)) |msg| return failAlloc(a, 400, msg);
    var lock_g = (settings.lock(io, a) catch return fail(500, "Could not lock settings.")) orelse return fail(500, "Settings are locked.");
    defer lock_g.release();
    var cur = switch (settings.readSettings(io, a) catch return fail(500, "Could not read settings.")) {
        .ok => |v| v,
        .err => |m| return failAlloc(a, 400, m),
    };
    var vit = values.object.iterator();
    while (vit.next()) |e| {
        if (e.value_ptr.* == .null) _ = cur.object.orderedRemove(e.key_ptr.*) else cur.object.put(a, e.key_ptr.*, e.value_ptr.*) catch {};
    }
    settings.syncConnection(a, &cur);
    settings.writeSettings(io, a, cur) catch return fail(500, "Could not save settings.");
    var out = JS.obj();
    JS.putBool(a, &out, "ok", true) catch {};
    return .{ .ok = out };
}

fn skillsList(io: Io, a: Allocator) Res {
    const root = std.fs.path.join(a, &.{ homeOf(io, a), "skills" }) catch return fail(500, "out of memory");
    const resolved_root = canonicalOr(io, a, root);
    var rows: std.ArrayList(J) = .empty;
    if (Io.Dir.cwd().openDir(io, root, .{ .iterate = true })) |d0| {
        var d = d0;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const dir = std.fs.path.join(a, &.{ root, entry.name }) catch continue;
            if (!std.mem.eql(u8, canonicalOr(io, a, dir), dir)) continue;
            if (!within(dir, resolved_root)) continue;
            const p = std.fs.path.join(a, &.{ dir, "SKILL.md" }) catch continue;
            if (!fsutil.exists(io, p) or fsutil.isDir(io, p)) continue;
            if (!std.mem.eql(u8, canonicalOr(io, a, p), p)) continue;
            const st = Io.Dir.cwd().statFile(io, p, .{}) catch continue;
            if (st.size > 1_000_000) continue;
            const text = fsutil.readFileNoLimit(io, a, p) orelse continue;
            var o = JS.obj();
            JS.putStr(a, &o, "name", entry.name) catch {};
            JS.putStr(a, &o, "text", text) catch {};
            JS.putStr(a, &o, "path", p) catch {};
            rows.append(a, o) catch {};
        }
    } else |_| {}
    var items = JS.arr(a);
    for (rows.items) |r| items.array.append(r) catch {};
    var out = JS.obj();
    JS.put(a, &out, "items", items) catch {};
    return .{ .ok = out };
}

fn skillPost(io: Io, a: Allocator, data: J) Res {
    const name = JS.string(data, "name") orelse return fail(400, "Use letters, numbers, dots, underscores or dashes for the skill name.");
    if (name.len == 0 or name.len > 81) return fail(400, "Use letters, numbers, dots, underscores or dashes for the skill name.");
    if (!std.ascii.isAlphanumeric(name[0])) return fail(400, "Use letters, numbers, dots, underscores or dashes for the skill name.");
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-')) return fail(400, "Use letters, numbers, dots, underscores or dashes for the skill name.");
    const root = std.fs.path.join(a, &.{ homeOf(io, a), "skills" }) catch return fail(500, "out of memory");
    fsutil.makePath(io, root);
    const resolved_root = canonicalOr(io, a, root);
    const dir = std.fs.path.join(a, &.{ resolved_root, name }) catch return fail(500, "out of memory");
    if (fsutil.exists(io, dir)) {
        if (!fsutil.isDir(io, dir) or !std.mem.eql(u8, canonicalOr(io, a, dir), dir)) return fail(400, "Invalid skill folder.");
    }
    const target = std.fs.path.join(a, &.{ dir, "SKILL.md" }) catch return fail(500, "out of memory");
    if (fsutil.exists(io, target) and !std.mem.eql(u8, canonicalOr(io, a, target), target)) return fail(400, "A linked skill cannot be edited here.");
    if (JS.truthy(JS.get(data, "remove") orelse .null)) {
        if (boolField(data, "confirm") != true) return fail(400, "Confirm removal.");
        if (fsutil.exists(io, target)) fsutil.removeFile(io, target) else return fail(404, "Skill not found.");
    } else {
        const text = JS.string(data, "text") orelse "";
        if (text.len == 0 or text.len > 1_000_000) return fail(400, "Skill text is empty or too large.");
        const exists = fsutil.exists(io, target);
        if (exists and boolField(data, "replace") != true) return fail(409, "This skill exists. Confirm replacement.");
        const tmp = std.fs.path.join(a, &.{ dir, ".SKILL.md.tmp" }) catch return fail(500, "out of memory");
        fsutil.writeFile(io, a, tmp, text, null) catch return fail(500, "Could not save skill.");
        Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), target, io) catch return fail(500, "Could not save skill.");
    }
    var out = JS.obj();
    JS.putBool(a, &out, "ok", true) catch {};
    return .{ .ok = out };
}

fn projectKeyFor(io: Io, a: Allocator, cwd: []const u8, session_dir: ?[]const u8) []const u8 {
    if (session_dir) |sd| {
        if (fsutil.readJson(io, a, std.fs.path.join(a, &.{ sd, "session.json" }) catch "")) |s| {
            if (JS.string(s, "project")) |p| if (p.len != 0) return p;
            if (JS.string(s, "cwd")) |c| if (c.len != 0) return c;
        }
    }
    return cwd;
}

fn scriptsList(io: Io, a: Allocator, project: []const u8) Res {
    const saved = settings.loadSettings(io, a);
    var items = JS.arr(a);
    if (JS.getPath(saved, &.{ "project_scripts", project })) |arr| if (arr == .array) {
        for (arr.array.items) |it| items.array.append(it) catch {};
    };
    var out = JS.obj();
    JS.put(a, &out, "items", items) catch {};
    if (project.len != 0) JS.putStr(a, &out, "project", project) catch {};
    return .{ .ok = out };
}

fn scriptsSave(io: Io, a: Allocator, project: []const u8, raw: J) Res {
    if (raw != .array or raw.array.items.len > 30) return fail(400, "Save up to 30 scripts.");
    var clean = JS.arr(a);
    for (raw.array.items) |item| {
        if (item != .object) return fail(400, "Invalid script.");
        const name = std.mem.trim(u8, JS.string(item, "name") orelse "", " \t\r\n");
        const command = std.mem.trim(u8, JS.string(item, "command") orelse "", " \t\r\n");
        if (name.len == 0 or command.len == 0 or compaction.utf8Len(name) > 60 or compaction.utf8Len(command) > 4000 or std.mem.indexOfScalar(u8, command, '\n') != null) return fail(400, "Each script needs a name (up to 60 characters) and one command line.");
        var o = JS.obj();
        JS.putStr(a, &o, "name", name) catch {};
        JS.putStr(a, &o, "command", command) catch {};
        JS.putBool(a, &o, "setup", JS.truthy(JS.get(item, "setup") orelse .null)) catch {};
        clean.array.append(o) catch {};
    }
    var lock_g = (settings.lock(io, a) catch return fail(500, "Could not lock settings.")) orelse return fail(500, "Settings are locked.");
    defer lock_g.release();
    var cur = switch (settings.readSettings(io, a) catch return fail(500, "Could not read settings.")) {
        .ok => |v| v,
        .err => |m| return failAlloc(a, 400, m),
    };
    var saved: J = JS.get(cur, "project_scripts") orelse JS.obj();
    if (saved != .object) saved = JS.obj();
    if (clean.array.items.len == 0) _ = saved.object.orderedRemove(project) else saved.object.put(a, project, clean) catch {};
    JS.put(a, &cur, "project_scripts", saved) catch {};
    settings.writeSettings(io, a, cur) catch return fail(500, "Could not save scripts.");
    var out = JS.obj();
    JS.put(a, &out, "items", clean) catch {};
    return .{ .ok = out };
}

fn health(io: Io, a: Allocator) Res {
    if (started_at == 0) started_at = core.now();
    const rd = settings.readSettings(io, a) catch settings.SettingsResult{ .err = "Could not read settings." };
    var cfg_ok = true;
    var cfg_err: ?[]const u8 = null;
    switch (rd) {
        .ok => {},
        .err => |m| {
            cfg_ok = false;
            cfg_err = m;
        },
    }
    const home = homeOf(io, a);
    const state_path = statePath(io, a);
    const ui_bytes: i64 = blk: {
        const st = Io.Dir.cwd().statFile(io, state_path, .{}) catch break :blk 0;
        break :blk @intCast(st.size);
    };
    var out = JS.obj();
    JS.putStr(a, &out, "version", "0.2.1") catch {};
    JS.putInt(a, &out, "pid", @intCast(std.c.getpid())) catch {};
    JS.putFloat(a, &out, "started", started_at) catch {};
    JS.putBool(a, &out, "busy", false) catch {};
    JS.putStr(a, &out, "build", "") catch {};
    JS.putStr(a, &out, "home", home) catch {};
    JS.putStr(a, &out, "git", if (gitflow.which(io, a, "git")) "git" else "") catch {};
    JS.putInt(a, &out, "disk_free", @intCast(diskFree(io, a, home))) catch {};
    JS.putInt(a, &out, "ui_bytes", ui_bytes) catch {};
    JS.putInt(a, &out, "terminals", 0) catch {};
    JS.putBool(a, &out, "config_ok", cfg_ok) catch {};
    if (cfg_err) |m| JS.putStr(a, &out, "config_error", m) catch {} else JS.putNull(a, &out, "config_error") catch {};
    return .{ .ok = out };
}

fn repairConfig(io: Io, a: Allocator, data: J) Res {
    if (boolField(data, "confirm") != true) return fail(400, "Confirm backing up and resetting the invalid config.");
    const rd = settings.readSettings(io, a) catch {
        return fail(500, "Could not read settings.");
    };
    switch (rd) {
        .ok => return fail(400, "Only an invalid config can be reset here."),
        .err => {},
    }
    const path = settings.settingsPath(a) catch return fail(500, "out of memory");
    const home = homeOf(io, a);
    const backup = std.fmt.allocPrint(a, "{s}/config.recovery-{s}.json", .{ home, core.randomHex(io, a, 8) catch "backup" }) catch return fail(500, "out of memory");
    Io.Dir.cwd().rename(path, Io.Dir.cwd(), backup, io) catch return fail(500, "Could not back up the invalid config.");
    settings.writeSettings(io, a, JS.obj()) catch return fail(500, "Could not reset settings.");
    var out = JS.obj();
    JS.putStr(a, &out, "backup", backup) catch {};
    return .{ .ok = out };
}

fn sessionLocked(io: Io, a: Allocator, dir: []const u8) bool {
    const lockp = std.fs.path.join(a, &.{ dir, ".state", "session.lock" }) catch return false;
    if (!fsutil.exists(io, lockp)) return false;
    const g = fsutil.acquireLock(io, lockp, false) catch return false;
    if (g == null) return true;
    var guard = g.?;
    guard.release();
    return false;
}

fn usageAndTasks(io: Io, a: Allocator, usage: bool) Res {
    const ui = stateRead(io, a);
    var seen: J = JS.obj();
    if (JS.string(ui, "freehand.seen")) |raw| {
        if (JS.parseMaybe(a, raw)) |v| if (v == .object) {
            seen = v;
        };
    }
    var items = JS.arr(a);
    const dirs = session_mod.sessionDirs(io, a) catch &.{};
    for (dirs) |dir| {
        const info = (session_mod.info(io, a, dir) catch null) orelse continue;
        if (!JS.truthy(JS.get(info.data, "interactive") orelse .null)) continue;
        const meta = sessionMeta(io, a, dir);
        const path_j = std.fs.path.join(a, &.{ dir, "session.json" }) catch "";
        _ = path_j;
        const busy = sessionLocked(io, a, dir);
        const outcome = fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, ".state", "workbench.json" }) catch "") orelse JS.obj();
        const outcome_s = JS.string(outcome, "outcome") orelse "";
        var status: []const u8 = if (outcome_s.len != 0) outcome_s else JS.string(meta, "status") orelse "";
        if (!busy and std.mem.eql(u8, JS.string(meta, "status") orelse "", "running")) status = "interrupted";
        const cfg = fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, "config.json" }) catch "") orelse JS.obj();
        const id = info.id;
        var row = JS.obj();
        JS.putStr(a, &row, "id", id) catch {};
        JS.putStr(a, &row, "title", info.title) catch {};
        JS.putFloat(a, &row, "updated", info.updated) catch {};
        JS.putStr(a, &row, "cwd", info.cwd() orelse "") catch {};
        const p = JS.string(info.data, "project");
        if (p) |x| if (x.len != 0) JS.putStr(a, &row, "project", std.fs.path.basename(x)) catch {} else JS.putNull(a, &row, "project") catch {};
        const model = JS.string(cfg, "model") orelse "";
        JS.putStr(a, &row, "model", model) catch {};
        JS.putFloat(a, &row, "cost", JS.numberField(meta, "cost_usd") orelse 0.0) catch {};
        const known = if (JS.get(meta, "cost_known")) |v| JS.truthy(v) else true;
        JS.putBool(a, &row, "cost_known", known) catch {};
        JS.putInt(a, &row, "input", JS.intField(meta, "input_tokens")) catch {};
        JS.putInt(a, &row, "output", JS.intField(meta, "output_tokens")) catch {};
        JS.putStr(a, &row, "status", status) catch {};
        JS.putInt(a, &row, "seen", JS.intField(seen, id)) catch {};
        JS.putStr(a, &row, "summary", if (std.mem.eql(u8, outcome_s, status)) (JS.string(outcome, "summary") orelse "") else "") catch {};
        JS.putBool(a, &row, "busy", busy) catch {};
        JS.putInt(a, &row, "steps", JS.intField(meta, "model_calls")) catch {};
        JS.putInt(a, &row, "commands", JS.intField(meta, "bash_calls")) catch {};
        JS.putNull(a, &row, "doing") catch {};
        if (busy) {
            const since = if (info.asked != 0) info.asked else info.updated;
            JS.putFloat(a, &row, "since", since) catch {};
        }
        items.array.append(row) catch {};
    }
    var out = JS.obj();
    JS.put(a, &out, "items", items) catch {};
    if (usage) JS.putStr(a, &out, "note", "Local session estimates, not a provider bill or remaining subscription quota.") catch {};
    return .{ .ok = out };
}

fn sessionMeta(io: Io, a: Allocator, dir: []const u8) J {
    return fsutil.readJson(io, a, std.fs.path.join(a, &.{ dir, ".state", "meta.json" }) catch "") orelse JS.obj();
}

fn simpleTrash(io: Io, a: Allocator, base: []const u8, path: []const u8) Res {
    const home = homeOf(io, a);
    const trash = std.fs.path.join(a, &.{ home, "trash" }) catch return fail(500, "out of memory");
    fsutil.makePath(io, trash);
    const rnd = core.randomHex(io, a, 8) catch "trash";
    const target = std.fs.path.join(a, &.{ trash, rnd }) catch return fail(500, "out of memory");
    _ = base;
    Io.Dir.cwd().rename(path, Io.Dir.cwd(), target, io) catch return fail(500, "Could not move the file to trash.");
    var out = JS.obj();
    JS.putBool(a, &out, "ok", true) catch {};
    JS.putStr(a, &out, "trash", target) catch {};
    return .{ .ok = out };
}

fn writeFileOp(io: Io, a: Allocator, base: []const u8, data: J) Res {
    const rel = JS.string(data, "path") orelse return fail(400, "Choose a file.");
    const path = inside(io, a, base, rel, true) orelse return fail(400, "Invalid path.");
    const text = JS.string(data, "text") orelse JS.string(data, "content") orelse "";
    fsutil.ensureParent(io, path) catch return fail(404, "The file could not be written.");
    fsutil.writeFile(io, a, path, text, null) catch |e| return fail(500, @errorName(e));
    var out = JS.obj();
    JS.putStr(a, &out, "path", path) catch {};
    JS.putBool(a, &out, "ok", true) catch {};
    return .{ .ok = out };
}

fn deleteOp(io: Io, a: Allocator, base: []const u8, data: J) Res {
    const rel = JS.string(data, "path") orelse return fail(400, "Choose a file.");
    const path = inside(io, a, base, rel, false) orelse return fail(400, "Invalid path.");
    if (std.mem.eql(u8, fsutil.canonicalize(io, a, path), fsutil.canonicalize(io, a, base))) return fail(400, "Cannot delete the workspace root.");
    return simpleTrash(io, a, base, path);
}

fn searchOp(io: Io, a: Allocator, base: []const u8, data: J) Res {
    const q = std.mem.trim(u8, JS.string(data, "q") orelse "", " \t");
    if (q.len == 0) {
        var out = JS.obj();
        JS.put(a, &out, "items", JS.arr(a)) catch {};
        return .{ .ok = out };
    }
    var items = JS.arr(a);
    var found: usize = 0;
    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(a);
    stack.append(a, base) catch {};
    const resolved_base = fsutil.canonicalize(io, a, base);
    while (stack.items.len > 0 and found < 100) {
        const dir = stack.pop().?;
        const d0 = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch continue;
        var d = d0;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |entry| {
            if (std.mem.eql(u8, entry.name, ".git") or std.mem.eql(u8, entry.name, "node_modules")) continue;
            const full = std.fs.path.join(a, &.{ dir, entry.name }) catch continue;
            if (!within(fsutil.canonicalize(io, a, full), resolved_base)) continue;
            if (entry.kind == .directory) {
                if (stack.items.len < 1000) stack.append(a, full) catch {};
            } else {
                if (found >= 100) break;
                if (std.ascii.indexOfIgnoreCase(entry.name, q) != null) {
                    var o = JS.obj();
                    JS.putStr(a, &o, "path", full) catch {};
                    JS.putStr(a, &o, "name", entry.name) catch {};
                    items.array.append(o) catch {};
                    found += 1;
                }
            }
        }
    }
    var out = JS.obj();
    JS.put(a, &out, "items", items) catch {};
    return .{ .ok = out };
}

fn entryNameOk(s: []const u8) bool {
    if (s.len == 0 or s.len > 200 or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-')) return false;
    return true;
}

fn restoreTrash(io: Io, a: Allocator, data: J) Res {
    const id = JS.string(data, "id") orelse return fail(400, "Invalid trash entry.");
    if (!entryNameOk(id)) return fail(400, "Invalid trash entry.");
    const home = homeOf(io, a);
    const trash = std.fs.path.join(a, &.{ home, "trash" }) catch return fail(500, "out of memory");
    const source = inside(io, a, trash, id, false) orelse return fail(400, "Invalid trash entry.");
    const real = canonicalOr(io, a, source);
    if (!std.mem.eql(u8, std.fs.path.dirname(real) orelse "", canonicalOr(io, a, trash))) return fail(400, "Invalid trash entry.");
    if (!fsutil.isDir(io, real) or !fsutil.exists(io, std.fs.path.join(a, &.{ real, "session.json" }) catch "")) return fail(400, "Not a session.");
    const sessions = session_mod.sessionsDir(a) catch return fail(500, "out of memory");
    fsutil.makePath(io, sessions);
    const target = std.fs.path.join(a, &.{ sessions, std.fs.path.basename(real) }) catch return fail(500, "out of memory");
    if (fsutil.exists(io, target)) return fail(409, "A session already has this name; nothing was overwritten.");
    Io.Dir.cwd().rename(real, Io.Dir.cwd(), target, io) catch return fail(500, "Could not restore the session.");
    var out = JS.obj();
    JS.putStr(a, &out, "id", std.fs.path.basename(target)) catch {};
    return .{ .ok = out };
}

fn purgeTrash(io: Io, a: Allocator, data: J) Res {
    const id = JS.string(data, "id") orelse return fail(400, "Invalid trash entry.");
    if (!entryNameOk(id)) return fail(400, "Invalid trash entry.");
    if (!std.mem.eql(u8, JS.string(data, "confirm") orelse "", id)) return fail(400, "Type the session ID to permanently delete it.");
    const home = homeOf(io, a);
    const trash = std.fs.path.join(a, &.{ home, "trash" }) catch return fail(500, "out of memory");
    const path = inside(io, a, trash, id, false) orelse return fail(400, "Invalid trash entry.");
    const real = canonicalOr(io, a, path);
    if (!std.mem.eql(u8, std.fs.path.dirname(real) orelse "", canonicalOr(io, a, trash))) return fail(400, "Invalid trash entry.");
    if (!fsutil.exists(io, std.fs.path.join(a, &.{ real, "session.json" }) catch "")) return fail(400, "Not a session.");
    if (folderLocked(io, a, real)) return fail(409, "A conversation is working in this folder.");
    fsutil.removeTree(io, real);
    if (fsutil.exists(io, real)) return fail(500, "Could not remove the trashed session.");
    var out = JS.obj();
    JS.putBool(a, &out, "ok", true) catch {};
    return .{ .ok = out };
}

fn cleanupWorkspace(io: Io, a: Allocator, data: J) Res {
    const id = JS.string(data, "id") orelse return fail(400, "Select a workspace.");
    const home = homeOf(io, a);
    const root_raw = std.fs.path.join(a, &.{ home, "workspaces" }) catch return fail(500, "out of memory");
    const root = canonicalOr(io, a, root_raw);
    const path = inside(io, a, root, id, false) orelse return fail(400, "Select a workspace.");
    const real = canonicalOr(io, a, path);
    if (!std.mem.eql(u8, std.fs.path.dirname(real) orelse "", root) or !fsutil.isDir(io, real)) return fail(400, "Select a workspace.");
    if (!std.mem.eql(u8, JS.string(data, "confirm") orelse "", id)) return fail(400, "Type the workspace ID to confirm removal.");
    if (hasSessionRef(io, a, real, true)) return fail(409, "This workspace is still owned by sessions (including Trash). Restore or remove them first.");
    if (folderLocked(io, a, real)) return fail(409, "A conversation is working in this folder.");
    fsutil.removeTree(io, real);
    if (fsutil.exists(io, real)) return fail(500, "Could not remove the workspace.");
    var out = JS.obj();
    JS.putBool(a, &out, "ok", true) catch {};
    return .{ .ok = out };
}

fn endpointKey(io: Io, a: Allocator, data: J) Res {
    const name = JS.string(data, "name") orelse return fail(400, "Use an uppercase environment-variable name, such as CUSTOM_API_KEY.");
    if (name.len == 0 or name.len > 101 or !envNameOk(name)) return fail(400, "Use an uppercase environment-variable name, such as CUSTOM_API_KEY.");
    for (name) |c| if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c) or c == '_')) return fail(400, "Use an uppercase environment-variable name, such as CUSTOM_API_KEY.");
    var key: ?[]const u8 = null;
    if (JS.get(data, "key")) |k| if (k != .null) {
        if (k != .string or std.mem.trim(u8, k.string, " \t\r\n").len == 0 or compaction.utf8Len(k.string) > 20000) return fail(400, "Invalid API key.");
        key = std.mem.trim(u8, k.string, " \t\r\n");
    };
    const store = auth.Store.init(io, a) catch return fail(500, "Could not open credential store.");
    _ = store.setApiKey(name, key) catch return fail(500, "Could not save the API key.");
    var out = JS.obj();
    JS.putBool(a, &out, "ok", true) catch {};
    return .{ .ok = out };
}

pub fn getAction(io: Io, a: Allocator, cwd: []const u8, session_dir: ?[]const u8, action: []const u8, query: J) Res {
    if (std.mem.eql(u8, action, "files")) {
        const root_sel = JS.string(query, "root") orelse "workspace";
        const base = if (std.mem.eql(u8, root_sel, "session") and session_dir != null) session_dir.? else cwd;
        return listFiles(io, a, base, JS.string(query, "path") orelse ".");
    }
    if (std.mem.eql(u8, action, "file")) {
        const base = if (JS.string(query, "root")) |r| (if (std.mem.eql(u8, r, "session") and session_dir != null) session_dir.? else cwd) else cwd;
        return readFilePreview(io, a, base, JS.string(query, "path") orelse "");
    }
    if (std.mem.eql(u8, action, "health")) return health(io, a);
    if (std.mem.eql(u8, action, "git")) return gitStatus(io, a, cwd);
    if (std.mem.eql(u8, action, "git-summary")) return switch (gitflow.summary(io, a, cwd, !std.mem.eql(u8, JS.string(query, "pr") orelse "", "0"))) {
        .ok => |v| .{ .ok = v },
        .err => |e| failAlloc(a, e.status, e.message),
    };
    if (std.mem.eql(u8, action, "git-commit")) {
        const root = gitutil.repoRoot(io, a, cwd) orelse return fail(400, "This folder is not in a Git repository.");
        const rev = JS.string(query, "commit") orelse return fail(400, "Invalid commit ID.");
        if (!isHex(rev, 4, 64)) return fail(400, "Invalid commit ID.");
        const patch = switch (git(io, a, root, &.{ "show", "--no-ext-diff", "--no-textconv", "--no-color", rev, "--" })) {
            .ok => |s| s,
            .err => |m| return failAlloc(a, 500, m),
        };
        const total = compaction.utf8Len(patch);
        var out = JS.obj();
        JS.putStr(a, &out, "patch", compaction.utf8Take(patch, 400_000)) catch {};
        JS.putBool(a, &out, "cut", total > 400_000) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "git-diff")) {
        const root = gitutil.repoRoot(io, a, cwd) orelse return fail(400, "This folder is not in a Git repository.");
        const raw = JS.string(query, "path") orelse ".";
        const full = insideWithRoot(io, a, root, raw, false) orelse return fail(400, "That path is outside this repository.");
        const rel = relToRoot(io, a, root, full);
        const path = if (rel.len == 0) "." else rel;
        var patch: []const u8 = "";
        if (std.mem.eql(u8, JS.string(query, "untracked") orelse "", "1")) {
            const st = Io.Dir.cwd().statFile(io, full, .{}) catch return fail(404, "This file could not be read.");
            if (st.kind != .file or st.size > 1_000_000) return fail(400, "This file is too large to show as a diff.");
            const raw_file = fsutil.readFileNoLimit(io, a, full) orelse return fail(404, "This file could not be read.");
            if (!validUtf8Text(raw_file)) {
                patch = "Binary file. Open the file preview instead.";
            } else {
                // prefix each line with '+'
                var outb: std.ArrayList(u8) = .empty;
                defer outb.deinit(a);
                var lines = std.mem.splitScalar(u8, raw_file, '\n');
                var first = true;
                while (lines.next()) |line| {
                    if (!first) outb.append(a, '\n') catch {};
                    first = false;
                    outb.append(a, '+') catch {};
                    outb.appendSlice(a, line) catch {};
                }
                patch = outb.toOwnedSlice(a) catch "";
            }
        } else {
            var args: std.ArrayList([]const u8) = .empty;
            defer args.deinit(a);
            args.appendSlice(a, &.{ "diff", "--no-ext-diff", "--no-textconv", "--no-color" }) catch {};
            if (std.mem.eql(u8, JS.string(query, "staged") orelse "", "1")) args.append(a, "--cached") catch {};
            args.appendSlice(a, &.{ "--", path }) catch {};
            patch = switch (git(io, a, root, args.items)) {
                .ok => |s| s,
                .err => |m| return failAlloc(a, 500, m),
            };
        }
        const total = compaction.utf8Len(patch);
        var out = JS.obj();
        JS.putStr(a, &out, "patch", compaction.utf8Take(patch, 400_000)) catch {};
        JS.putBool(a, &out, "cut", total > 400_000) catch {};
        JS.putStr(a, &out, "path", path) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "csv")) {
        const path = inside(io, a, cwd, JS.string(query, "path") orelse "", false) orelse return fail(400, "Invalid path.");
        const st = Io.Dir.cwd().statFile(io, path, .{}) catch return fail(404, "This file could not be found or read.");
        if (st.kind != .file or st.size > 2_000_000) return fail(400, "CSV preview is limited to 2 MB.");
        const raw = fsutil.readFileNoLimit(io, a, path) orelse return fail(404, "This file could not be found or read.");
        const body = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
        if (!std.unicode.utf8ValidateSlice(body)) return fail(400, "CSV must be UTF-8 encoded.");
        const ext = suffixLower(a, path);
        var rows = csvRows(a, body, if (std.mem.eql(u8, ext, ".tsv")) '\t' else ',');
        const cut = rows.array.items.len > 1000;
        while (rows.array.items.len > 1000) _ = rows.array.pop();
        var out = JS.obj();
        JS.put(a, &out, "rows", rows) catch {};
        JS.putBool(a, &out, "cut", cut) catch {};
        JS.putStr(a, &out, "path", path) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "skills")) return skillsList(io, a);
    if (std.mem.eql(u8, action, "state")) return .{ .ok = stateRead(io, a) };
    if (std.mem.eql(u8, action, "trash")) return trashList(io, a);
    if (std.mem.eql(u8, action, "workspaces")) return workspacesList(io, a);
    if (std.mem.eql(u8, action, "usage")) return usageAndTasks(io, a, true);
    if (std.mem.eql(u8, action, "tasks")) return usageAndTasks(io, a, false);
    if (std.mem.eql(u8, action, "advanced")) return advancedGet(io, a);
    if (std.mem.eql(u8, action, "connections")) return connectionsOverview(io, a);
    if (std.mem.eql(u8, action, "scripts")) return scriptsList(io, a, projectKeyFor(io, a, cwd, session_dir));
    return fail(404, "Not found.");
}

pub fn postAction(io: Io, a: Allocator, cwd: []const u8, session_dir: ?[]const u8, action: []const u8, data: J) Res {
    const base_from = struct {
        fn f(d: J, cw: []const u8, sd: ?[]const u8) []const u8 {
            if (JS.string(d, "root")) |r| {
                if (std.mem.eql(u8, r, "session") and sd != null) return sd.?;
            }
            return cw;
        }
    }.f;
    if (std.mem.eql(u8, action, "file-write") or std.mem.eql(u8, action, "write") or std.mem.eql(u8, action, "file-create") or std.mem.eql(u8, action, "create")) return writeFileOp(io, a, base_from(data, cwd, session_dir), data);
    if (std.mem.eql(u8, action, "mkdir")) {
        const base = base_from(data, cwd, session_dir);
        const rel = JS.string(data, "path") orelse return fail(400, "Choose a folder.");
        const path = inside(io, a, base, rel, true) orelse return fail(400, "Invalid path.");
        fsutil.makePath(io, path);
        var out = JS.obj();
        JS.putStr(a, &out, "path", path) catch {};
        JS.putBool(a, &out, "ok", true) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "rename")) {
        const base = base_from(data, cwd, session_dir);
        const rel = JS.string(data, "path") orelse return fail(400, "Choose a file.");
        const to = JS.string(data, "to") orelse JS.string(data, "name") orelse return fail(400, "Choose a new name.");
        const from_path = inside(io, a, base, rel, false) orelse return fail(400, "Invalid path.");
        const to_rel: []const u8 = if (std.mem.indexOfScalar(u8, to, '/') != null or isAbs(to)) to else (std.fs.path.join(a, &.{ std.fs.path.dirname(rel) orelse ".", to }) catch return fail(500, "out of memory"));
        const to_path = inside(io, a, base, to_rel, true) orelse return fail(400, "Invalid destination.");
        Io.Dir.cwd().rename(from_path, Io.Dir.cwd(), to_path, io) catch return fail(500, "Could not rename the file.");
        var out = JS.obj();
        JS.putStr(a, &out, "path", to_path) catch {};
        JS.putBool(a, &out, "ok", true) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "delete") or std.mem.eql(u8, action, "trash")) return deleteOp(io, a, base_from(data, cwd, session_dir), data);
    if (std.mem.eql(u8, action, "search")) return searchOp(io, a, cwd, data);
    if (std.mem.eql(u8, action, "git")) return gitPost(io, a, cwd, session_dir, data);
    if (std.mem.eql(u8, action, "state")) return statePatch(io, a, data);
    if (std.mem.eql(u8, action, "connection") or std.mem.eql(u8, action, "connections")) return connectionMutate(io, a, data);
    if (std.mem.eql(u8, action, "connection-models")) return connectionModels(io, a, cwd, data);
    if (std.mem.eql(u8, action, "advanced")) return advancedPost(io, a, data);
    if (std.mem.eql(u8, action, "endpoint-key")) return endpointKey(io, a, data);
    if (std.mem.eql(u8, action, "skill")) return skillPost(io, a, data);
    if (std.mem.eql(u8, action, "scripts")) return scriptsSave(io, a, projectKeyFor(io, a, cwd, session_dir), JS.get(data, "items") orelse JS.arr(a));
    if (std.mem.eql(u8, action, "restore")) return restoreTrash(io, a, data);
    if (std.mem.eql(u8, action, "purge")) return purgeTrash(io, a, data);
    if (std.mem.eql(u8, action, "cleanup")) return cleanupWorkspace(io, a, data);
    if (std.mem.eql(u8, action, "repair-config")) return repairConfig(io, a, data);
    if (std.mem.eql(u8, action, "open-folder") or std.mem.eql(u8, action, "editor")) {
        var out = JS.obj();
        JS.putBool(a, &out, "ok", true) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "state-legacy")) {
        var out = JS.obj();
        JS.put(a, &out, "values", JS.obj()) catch {};
        return .{ .ok = out };
    }
    return fail(404, "Not found.");
}
