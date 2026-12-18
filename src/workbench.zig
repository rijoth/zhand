//! Local workbench operations: files inside workspace roots, search, Git status/diff/commit, and shared UI state.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const fsutil = @import("fsutil.zig");
const env = @import("env.zig");
const core = @import("core.zig");
const skills = @import("skills.zig");
const settings = @import("settings.zig");
const export_mod = @import("export.zig");

pub const Fail = struct { status: u16, message: []const u8 };
pub const Res = union(enum) { ok: J, err: Fail };

fn fail(status: u16, message: []const u8) Res {
    return .{ .err = .{ .status = status, .message = message } };
}

fn within(path: []const u8, base: []const u8) bool {
    return std.mem.eql(u8, path, base) or (path.len > base.len and std.mem.startsWith(u8, path, base) and path[base.len] == '/');
}

fn isAbs(path: []const u8) bool {
    return path.len > 0 and path[0] == '/';
}

/// Resolves `rel` within `base`, rejecting absolute paths and `..` components.
pub fn inside(io: Io, a: Allocator, base: []const u8, rel: []const u8, allow_missing: bool) ?[]const u8 {
    if (isAbs(rel)) return null;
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
    // For a missing target, its parent must resolve inside the base.
    const parent = std.fs.path.dirname(joined) orelse return null;
    if (fsutil.exists(io, parent)) {
        const rp = fsutil.canonicalize(io, a, parent);
        if (!within(rp, resolved_base)) return null;
    } else if (!std.mem.startsWith(u8, joined, resolved_base)) {
        return null;
    }
    return joined;
}

fn softFail(a: Allocator, status: u16, message: []const u8) Res {
    return .{ .err = .{ .status = status, .message = a.dupe(u8, message) catch message } };
}

const EntryRow = struct { name: []const u8, directory: bool };

fn entryLess(_: void, x: EntryRow, y: EntryRow) bool {
    if (x.directory != y.directory) return x.directory;
    return std.mem.lessThan(u8, x.name, y.name);
}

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

pub fn readFilePreview(io: Io, a: Allocator, base: []const u8, rel: []const u8) Res {
    const path = inside(io, a, base, rel, false) orelse return fail(400, "Invalid path.");
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return fail(404, "This file could not be found or read.");
    if (st.kind == .directory) return fail(400, "This is a directory.");
    if (st.size > 2_000_000) return fail(413, "This file is too large to preview.");
    const raw = fsutil.readFileNoLimit(io, a, path) orelse return fail(404, "This file could not be found or read.");
    var out = JS.obj();
    JS.putStr(a, &out, "path", path) catch {};
    JS.putStr(a, &out, "name", std.fs.path.basename(path)) catch {};
    JS.putInt(a, &out, "bytes", @intCast(raw.len)) catch {};
    JS.putFloat(a, &out, "modified", fsutil.timestampSeconds(st.mtime)) catch {};
    var binary = false;
    for (raw) |c| if (c == 0) {
        binary = true;
        break;
    };
    if (binary) {
        const mime = export_mod.imageMime(raw);
        JS.putStr(a, &out, "kind", if (mime.len != 0) "image" else "binary") catch {};
        if (mime.len != 0) JS.putStr(a, &out, "mime", mime) catch {};
        if (mime.len != 0) {
            const b64_size = std.base64.standard.Encoder.calcSize(raw.len);
            const b64 = a.alloc(u8, b64_size) catch return fail(500, "out of memory");
            _ = std.base64.standard.Encoder.encode(b64, raw);
            JS.putStr(a, &out, "data", b64) catch {};
        }
    } else {
        JS.putStr(a, &out, "kind", "text") catch {};
        JS.putStr(a, &out, "text", raw) catch {};
    }
    return .{ .ok = out };
}

fn runGit(io: Io, a: Allocator, cwd: []const u8, args: []const []const u8) union(enum) { ok: []const u8, err: []const u8 } {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    argv.append(a, "git") catch return .{ .err = "out of memory" };
    for (args) |arg| argv.append(a, arg) catch return .{ .err = "out of memory" };
    const res = std.process.run(a, io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(2_000_000),
        .stderr_limit = .limited(64_000),
    }) catch |e| return .{ .err = std.fmt.allocPrint(a, "git could not run ({s})", .{@errorName(e)}) catch "git could not run" };
    if (res.term != .exited or res.term.exited != 0) {
        const msg = std.mem.trim(u8, res.stderr, " \t\r\n");
        if (msg.len != 0) return .{ .err = a.dupe(u8, msg) catch "git failed" };
        return .{ .err = a.dupe(u8, "git failed") catch "git failed" };
    }
    return .{ .ok = res.stdout };
}

pub fn gitStatus(io: Io, a: Allocator, cwd: []const u8) Res {
    const root = settings.gitRoot(io, a, cwd) orelse return fail(400, "This folder is not in a Git repository.");
    const branch_res = runGit(io, a, root, &.{ "rev-parse", "--abbrev-ref", "HEAD" });
    var branch: []const u8 = "";
    switch (branch_res) {
        .ok => |s| branch = std.mem.trim(u8, s, " \t\r\n"),
        .err => {},
    }
    const status_res = runGit(io, a, root, &.{ "-c", "core.fsmonitor=false", "status", "--porcelain=v1", "-b" });
    const raw = switch (status_res) {
        .ok => |s| s,
        .err => |m| return fail(500, m),
    };
    var files = JS.arr(a);
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        if (line.len < 4) continue;
        if (std.mem.startsWith(u8, line, "## ")) {
            if (std.mem.indexOf(u8, line[3..], "...")) |i| branch = line[3 .. 3 + i] else branch = std.mem.trim(u8, line[3..], " ");
            continue;
        }
        var o = JS.obj();
        const code = std.mem.trim(u8, line[0..2], " ");
        JS.putStr(a, &o, "status", code) catch {};
        JS.putStr(a, &o, "path", line[3..]) catch {};
        files.array.append(o) catch {};
    }
    var out = JS.obj();
    JS.putStr(a, &out, "root", root) catch {};
    JS.putStr(a, &out, "branch", branch) catch {};
    JS.put(a, &out, "files", files) catch {};
    JS.putBool(a, &out, "clean", files.array.items.len == 0) catch {};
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
    if (std.mem.eql(u8, action, "health")) {
        var out = JS.obj();
        JS.putStr(a, &out, "version", "0.1.1") catch {};
        JS.putInt(a, &out, "pid", @intCast(std.c.getpid())) catch {};
        JS.putStr(a, &out, "home", env.freehandHome(a) catch "") catch {};
        JS.putStr(a, &out, "git", settings.gitRoot(io, a, cwd) orelse "") catch {};
        JS.putBool(a, &out, "config_ok", true) catch {};
        JS.putNull(a, &out, "config_error") catch {};
        JS.putInt(a, &out, "terminals", 0) catch {};
        JS.putBool(a, &out, "busy", false) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "git")) return gitStatus(io, a, cwd);
    if (std.mem.eql(u8, action, "git-diff")) {
        if (settings.gitRoot(io, a, cwd) == null) return fail(400, "This folder is not in a Git repository.");
        const path = JS.string(query, "path") orelse ".";
        const staged = JS.string(query, "staged") orelse "";
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(a);
        args.appendSlice(a, &.{ "diff", "--no-ext-diff", "--no-textconv", "--no-color" }) catch {};
        if (std.mem.eql(u8, staged, "1")) args.append(a, "--cached") catch {};
        args.appendSlice(a, &.{ "--", path }) catch {};
        switch (runGit(io, a, cwd, args.items)) {
            .ok => |patch| {
                var out = JS.obj();
                JS.putStr(a, &out, "patch", patch) catch {};
                JS.putBool(a, &out, "cut", false) catch {};
                JS.putStr(a, &out, "path", path) catch {};
                return .{ .ok = out };
            },
            .err => |m| return fail(500, m),
        }
    }
    if (std.mem.eql(u8, action, "skills")) {
        const list = skills.skills(io, a, cwd, (settings.trust(io, a, cwd) orelse false) == true) catch &.{};
        var items = JS.arr(a);
        for (list) |s| {
            var o = JS.obj();
            JS.putStr(a, &o, "name", s.name) catch {};
            JS.putStr(a, &o, "description", s.description) catch {};
            JS.putStr(a, &o, "path", s.path) catch {};
            items.array.append(o) catch {};
        }
        var out = JS.obj();
        JS.put(a, &out, "items", items) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "state")) {
        var out = JS.obj();
        JS.put(a, &out, "values", JS.obj()) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "trash") or std.mem.eql(u8, action, "workspaces") or std.mem.eql(u8, action, "scripts")) {
        var out = JS.obj();
        JS.put(a, &out, "items", JS.arr(a)) catch {};
        if (std.mem.eql(u8, action, "workspaces")) JS.putInt(a, &out, "free", 0) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "usage") or std.mem.eql(u8, action, "tasks")) {
        var out = JS.obj();
        JS.put(a, &out, "rows", JS.arr(a)) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "advanced")) {
        var out = JS.obj();
        JS.put(a, &out, "settings", JS.obj()) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "connections")) {
        var out = JS.obj();
        JS.put(a, &out, "services", JS.arr(a)) catch {};
        return .{ .ok = out };
    }
    return fail(404, "Not found.");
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
    const home = env.freehandHome(a) catch return fail(500, "cannot resolve home");
    const trash = std.fs.path.join(a, &.{ home, "trash" }) catch return fail(500, "out of memory");
    fsutil.makePath(io, trash);
    const id = core.uuid4Hex(io, a) catch "trash";
    const target = std.fs.path.join(a, &.{ trash, id }) catch return fail(500, "out of memory");
    Io.Dir.cwd().rename(path, Io.Dir.cwd(), target, io) catch return fail(500, "Could not move the file to trash.");
    var out = JS.obj();
    JS.putBool(a, &out, "ok", true) catch {};
    JS.putStr(a, &out, "trash", target) catch {};
    return .{ .ok = out };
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
    while (stack.items.len > 0 and found < 100) {
        const dir = stack.pop().?;
        const d0 = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch continue;
        var d = d0;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |entry| {
            if (std.mem.eql(u8, entry.name, ".git") or std.mem.eql(u8, entry.name, "node_modules")) continue;
            const full = std.fs.path.join(a, &.{ dir, entry.name }) catch continue;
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

fn gitPost(io: Io, a: Allocator, cwd: []const u8, data: J) Res {
    const root = settings.gitRoot(io, a, cwd) orelse return fail(400, "This folder is not in a Git repository.");
    const op = JS.string(data, "action") orelse return fail(400, "Choose a Git action.");
    if (std.mem.eql(u8, op, "commit")) {
        const message = JS.string(data, "message") orelse return fail(400, "Write a commit message.");
        if (std.mem.trim(u8, message, " \t").len == 0) return fail(400, "Write a commit message.");
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(a);
        args.appendSlice(a, &.{ "commit", "-m", message }) catch {};
        switch (runGit(io, a, root, args.items)) {
            .ok => return .{ .ok = JS.obj() },
            .err => |m| return fail(500, m),
        }
    }
    if (std.mem.eql(u8, op, "stage") or std.mem.eql(u8, op, "unstage") or std.mem.eql(u8, op, "discard")) {
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(a);
        if (std.mem.eql(u8, op, "stage")) {
            args.appendSlice(a, &.{ "add", "--" }) catch {};
        } else if (std.mem.eql(u8, op, "unstage")) {
            args.appendSlice(a, &.{ "reset", "-q", "HEAD", "--" }) catch {};
        } else {
            args.appendSlice(a, &.{ "checkout", "--" }) catch {};
        }
        if (JS.get(data, "paths")) |paths| if (paths == .array) {
            for (paths.array.items) |p| if (p == .string) args.append(a, p.string) catch {};
        };
        if (args.items.len <= 3) return .{ .ok = JS.obj() };
        switch (runGit(io, a, root, args.items)) {
            .ok => return .{ .ok = JS.obj() },
            .err => |m| return fail(500, m),
        }
    }
    if (std.mem.eql(u8, op, "push")) {
        switch (runGit(io, a, root, &.{"push"})) {
            .ok => |s| {
                var out = JS.obj();
                JS.putStr(a, &out, "output", s) catch {};
                return .{ .ok = out };
            },
            .err => |m| return fail(500, m),
        }
    }
    return fail(400, "Unknown Git action.");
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
    if (std.mem.eql(u8, action, "file-write") or std.mem.eql(u8, action, "write")) return writeFileOp(io, a, base_from(data, cwd, session_dir), data);
    if (std.mem.eql(u8, action, "file-create") or std.mem.eql(u8, action, "create")) return writeFileOp(io, a, base_from(data, cwd, session_dir), data);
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
    if (std.mem.eql(u8, action, "git")) return gitPost(io, a, cwd, data);
    if (std.mem.eql(u8, action, "state")) {
        var out = JS.obj();
        JS.put(a, &out, "values", JS.obj()) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "open-folder") or std.mem.eql(u8, action, "editor")) {
        var out = JS.obj();
        JS.putBool(a, &out, "ok", true) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "connection")) {
        var out = JS.obj();
        JS.put(a, &out, "connections", JS.obj()) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "connections")) {
        var out = JS.obj();
        JS.put(a, &out, "connections", JS.obj()) catch {};
        return .{ .ok = out };
    }
    if (std.mem.eql(u8, action, "advanced") or std.mem.eql(u8, action, "connection-models") or std.mem.eql(u8, action, "skill") or std.mem.eql(u8, action, "scripts")) {
        var out = JS.obj();
        JS.putBool(a, &out, "ok", true) catch {};
        return .{ .ok = out };
    }
    return fail(404, "Not found.");
}
