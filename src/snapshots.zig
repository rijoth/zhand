//! Per-turn snapshots of the working directory, for /undo: one private git repository per folder under
//! $FREEHAND_HOME/snapshots/, never written into the project's own repository.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const fsutil = @import("fsutil.zig");
const env = @import("env.zig");
const core = @import("core.zig");

pub const TIMEOUT_S: u64 = 30;
pub const MAX_FILE_BYTES: u64 = 1024 * 1024;
pub const ALWAYS_LEFT_OUT = [_][]const u8{ "node_modules/", ".venv/", "venv/", "__pycache__/", "*.pyc", ".mypy_cache/", ".pytest_cache/", ".ruff_cache/", ".tox/", ".DS_Store" };

pub const Change = struct { status: []const u8, path: []const u8 };
pub const ChangesResult = union(enum) { ok: []Change, err: []const u8 };

pub const Error = struct { message: []const u8 };

pub fn storeFor(io: Io, a: Allocator, workdir: []const u8) ![]u8 {
    const resolved = fsutil.canonicalize(io, a, workdir);
    const key = try core.sha256Hex(a, resolved);
    const base = std.fs.path.basename(resolved);
    const name = if (base.len == 0) "root" else base;
    const home = try env.freehandHome(a);
    return std.fmt.allocPrint(a, "{s}/snapshots/{s}-{s}", .{ home, name, key[0..16] });
}

fn firstChars(text: []const u8, n: usize) []const u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len and count < n) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        i = @min(i + len, text.len);
        count += 1;
    }
    return text[0..i];
}

fn literal(a: Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for (path) |ch| {
        if (std.mem.indexOfScalar(u8, "*?[]\\!#", ch) != null) try out.append(a, '\\');
        try out.append(a, ch);
    }
    if (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
        try out.appendSlice(a, "\\ ");
    }
    return out.toOwnedSlice(a);
}

pub const Snapshots = struct {
    io: Io,
    a: Allocator,
    git_dir: []const u8,
    index: []const u8,
    workdir: []const u8,
    disabled: ?[]const u8 = null,
    left_out: usize = 0,
    held: usize = 0,

    pub fn create(io: Io, a: Allocator, session_dir: []const u8, workdir: []const u8) Snapshots {
        const own = std.fs.path.join(a, &.{ session_dir, "snapshots.git" }) catch session_dir;
        const own_head = std.fs.path.join(a, &.{ own, "HEAD" }) catch own;
        const git_dir = if (fsutil.exists(io, own_head)) own else (storeFor(io, a, workdir) catch own);
        const resolved = fsutil.canonicalize(io, a, workdir);
        const home = env.getOr("HOME", "/root");
        var disabled: ?[]const u8 = null;
        if (std.mem.eql(u8, resolved, "/") or std.mem.eql(u8, resolved, home)) {
            disabled = std.fmt.allocPrint(a, "undo is off when working directly in {s}", .{workdir}) catch null;
        }
        return .{
            .io = io,
            .a = a,
            .git_dir = git_dir,
            .index = std.fs.path.join(a, &.{ session_dir, "snapshots.json" }) catch "",
            .workdir = workdir,
            .disabled = disabled,
        };
    }

    fn git(self: *Snapshots, args: []const []const u8) union(enum) { ok: []const u8, err: []const u8 } {
        // Clean git environment variables so the project's repository cannot redirect us.
        var env_map = std.process.Environ.createMap(env.current, self.a) catch return .{ .err = "cannot read environment" };
        defer env_map.deinit();
        var keys: std.ArrayList([]const u8) = .empty;
        defer keys.deinit(self.a);
        for (env_map.keys()) |k| if (std.mem.startsWith(u8, k, "GIT_")) keys.append(self.a, k) catch {};
        for (keys.items) |k| _ = env_map.array_hash_map.fetchOrderedRemove(k);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.a);
        argv.appendSlice(self.a, &.{
            "git",                                                                                                 "-c",                                                                                                    "core.fsmonitor=false", "-c",                 "core.quotePath=false",
            std.fmt.allocPrint(self.a, "--git-dir={s}", .{self.git_dir}) catch return .{ .err = "out of memory" }, std.fmt.allocPrint(self.a, "--work-tree={s}", .{self.workdir}) catch return .{ .err = "out of memory" }, "-c",                   "user.name=freehand", "-c",
            "user.email=freehand@localhost",                                                                       "-c",                                                                                                    "commit.gpgsign=false",
        }) catch return .{ .err = "out of memory" };
        for (args) |arg| argv.append(self.a, arg) catch return .{ .err = "out of memory" };
        const res = std.process.run(self.a, self.io, .{
            .argv = argv.items,
            .cwd = .{ .path = self.workdir },
            .environ_map = &env_map,
            .stdout_limit = .limited(4_000_000),
            .stderr_limit = .limited(64_000),
        }) catch |e| return .{ .err = std.fmt.allocPrint(self.a, "git could not run ({s})", .{@errorName(e)}) catch "git could not run" };
        if (res.term != .exited or res.term.exited != 0) {
            const stderr = std.mem.trim(u8, res.stderr, " \t\r\n");
            const text = if (stderr.len != 0) stderr else std.mem.trim(u8, res.stdout, " \t\r\n");
            return .{ .err = self.a.dupe(u8, firstChars(text, 500)) catch "git failed" };
        }
        return .{ .ok = res.stdout };
    }

    fn enter(self: *Snapshots) ?fsutil.FileLock {
        if (self.held > 0) {
            self.held += 1;
            return null;
        }
        fsutil.makePath(self.io, self.git_dir);
        const path = std.fs.path.join(self.a, &.{ self.git_dir, "freehand.lock" }) catch return null;
        const g = fsutil.acquireLock(self.io, path, true) catch null;
        self.held = 1;
        return g;
    }

    fn leave(self: *Snapshots, g_opt: ?fsutil.FileLock) void {
        if (self.held == 0) return;
        self.held -= 1;
        if (self.held == 0) {
            if (g_opt) |g0| {
                var g = g0;
                g.release();
            }
        }
    }

    pub fn readEntries(self: *Snapshots) J {
        const raw = fsutil.readJson(self.io, self.a, self.index) orelse return JS.arr(self.a);
        return if (raw == .array) raw else JS.arr(self.a);
    }

    fn save(self: *Snapshots, entries: []const J) ?[]const u8 {
        var arr = JS.arr(self.a);
        for (entries) |e| arr.array.append(e) catch {};
        _ = fsutil.writeJson(self.io, self.a, self.index, arr) catch |e| return std.fmt.allocPrint(self.a, "{s}", .{@errorName(e)}) catch "save failed";
        return null;
    }

    fn borrowObjects(self: *Snapshots) void {
        const res = std.process.run(self.a, self.io, .{
            .argv = &.{ "git", "-c", "core.fsmonitor=false", "rev-parse", "--git-common-dir" },
            .cwd = .{ .path = self.workdir },
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(1024),
        }) catch return;
        if (res.term != .exited or res.term.exited != 0) return;
        const common = std.mem.trim(u8, res.stdout, " \t\r\n");
        if (common.len == 0) return;
        const project_common = std.fs.path.join(self.a, &.{ self.workdir, common }) catch return;
        const objects = std.fs.path.join(self.a, &.{ fsutil.canonicalize(self.io, self.a, project_common), "objects" }) catch return;
        if (!fsutil.isDir(self.io, objects)) return;
        const own_objects = std.fs.path.join(self.a, &.{ self.git_dir, "objects" }) catch return;
        if (std.mem.eql(u8, fsutil.canonicalize(self.io, self.a, objects), fsutil.canonicalize(self.io, self.a, own_objects))) return;
        const info = std.fs.path.join(self.a, &.{ own_objects, "info" }) catch return;
        fsutil.makePath(self.io, info);
        fsutil.writeFile(self.io, self.a, std.fs.path.join(self.a, &.{ info, "alternates" }) catch return, std.fmt.allocPrint(self.a, "{s}\n", .{objects}) catch "", null) catch {};
    }

    fn leaveOutLarge(self: *Snapshots) void {
        const listed = switch (self.git(&.{ "ls-files", "--others", "--exclude-standard", "-z" })) {
            .ok => |s| s,
            .err => return,
        };
        const exclude_path = std.fs.path.join(self.a, &.{ self.git_dir, "info", "exclude" }) catch return;
        var it = std.mem.splitScalar(u8, listed, 0);
        while (it.next()) |path| {
            if (path.len == 0) continue;
            const full = std.fs.path.join(self.a, &.{ self.workdir, path }) catch continue;
            const st = Io.Dir.cwd().statFile(self.io, full, .{}) catch continue;
            if (st.kind == .file and st.size > MAX_FILE_BYTES) {
                const line = std.fmt.allocPrint(self.a, "/{s}\n", .{literal(self.a, path) catch path}) catch continue;
                fsutil.appendLine(self.io, self.a, exclude_path, line[0 .. line.len - 1]);
                self.left_out += 1;
            }
        }
    }

    pub fn commit(self: *Snapshots, message: []const u8) union(enum) { ok: []const u8, err: []const u8 } {
        const lock_g = self.enter();
        defer self.leave(lock_g);
        const head = std.fs.path.join(self.a, &.{ self.git_dir, "HEAD" }) catch return .{ .err = "out of memory" };
        if (!fsutil.exists(self.io, head)) {
            switch (self.git(&.{ "init", "-q" })) {
                .ok => {},
                .err => |m| return .{ .err = m },
            }
            const info = std.fs.path.join(self.a, &.{ self.git_dir, "info" }) catch return .{ .err = "out of memory" };
            fsutil.makePath(self.io, info);
            var ex2: std.ArrayList(u8) = .empty;
            defer ex2.deinit(self.a);
            for (ALWAYS_LEFT_OUT, 0..) |p, i| {
                if (i > 0) ex2.append(self.a, '\n') catch {};
                ex2.appendSlice(self.a, p) catch {};
            }
            ex2.append(self.a, '\n') catch {};
            fsutil.writeFile(self.io, self.a, std.fs.path.join(self.a, &.{ info, "exclude" }) catch return .{ .err = "out of memory" }, ex2.items, null) catch {};
            const resolved = fsutil.canonicalize(self.io, self.a, self.workdir);
            fsutil.writeFile(self.io, self.a, std.fs.path.join(self.a, &.{ self.git_dir, "workdir" }) catch return .{ .err = "out of memory" }, std.fmt.allocPrint(self.a, "{s}\n", .{resolved}) catch "", null) catch {};
            self.borrowObjects();
        }
        self.leaveOutLarge();
        switch (self.git(&.{ "add", "-A" })) {
            .ok => {},
            .err => |m| return .{ .err = m },
        }
        switch (self.git(&.{ "commit", "-q", "--allow-empty", "--no-verify", "-m", message })) {
            .ok => {},
            .err => |m| return .{ .err = m },
        }
        return switch (self.git(&.{ "rev-parse", "HEAD" })) {
            .ok => |s| .{ .ok = self.a.dupe(u8, std.mem.trim(u8, s, " \t\r\n")) catch "" },
            .err => |m| .{ .err = m },
        };
    }

    /// Record the files as they are before a turn. Returns the commit, or null when undo is unavailable.
    pub fn checkpoint(self: *Snapshots, label_in: []const u8) ?[]const u8 {
        if (self.disabled != null) return null;
        const label = firstChars(label_in, 200);
        const commit_id = switch (self.commit(std.fmt.allocPrint(self.a, "before: {s}", .{label}) catch "before")) {
            .ok => |c| c,
            .err => |m| {
                self.disabled = std.fmt.allocPrint(self.a, "undo is off for this session: {s}", .{m}) catch "undo is off";
                return null;
            },
        };
        const existing = self.readEntries();
        var entries = JS.arr(self.a);
        for (existing.array.items) |e| entries.array.append(e) catch {};
        var entry = JS.obj();
        JS.putStr(self.a, &entry, "commit", commit_id) catch {};
        JS.putStr(self.a, &entry, "label", label) catch {};
        JS.putFloat(self.a, &entry, "time", core.now()) catch {};
        const owner = std.fs.path.basename(std.fs.path.dirname(self.index) orelse "");
        JS.putStr(self.a, &entry, "owner", owner) catch {};
        entries.array.append(entry) catch {};
        if (self.save(entries.array.items)) |msg| {
            self.disabled = std.fmt.allocPrint(self.a, "undo is off for this session: {s}", .{msg}) catch "undo is off";
            return null;
        }
        return commit_id;
    }

    pub fn finish(self: *Snapshots, commit_id: []const u8, end_id: []const u8) void {
        const entries = self.readEntries();
        for (entries.array.items) |*e| {
            if (std.mem.eql(u8, JS.string(e.*, "commit") orelse "", commit_id)) {
                JS.putStr(self.a, e, "end", end_id) catch {};
                JS.putFloat(self.a, e, "end_time", core.now()) catch {};
            }
        }
        _ = self.save(entries.array.items);
    }

    fn parsePairs(a: Allocator, out: []const u8) ![]Change {
        var list: std.ArrayList(Change) = .empty;
        defer list.deinit(a);
        var parts: std.ArrayList([]const u8) = .empty;
        defer parts.deinit(a);
        var it = std.mem.splitScalar(u8, out, 0);
        while (it.next()) |p| if (p.len != 0) try parts.append(a, p);
        var i: usize = 0;
        while (i + 1 < parts.items.len) : (i += 2) {
            try list.append(a, .{ .status = parts.items[i], .path = parts.items[i + 1] });
        }
        return list.toOwnedSlice(a);
    }

    pub fn changesSince(self: *Snapshots, commit_id: []const u8) ChangesResult {
        const now = switch (self.commit("now")) {
            .ok => |c| c,
            .err => |m| return .{ .err = m },
        };
        return switch (self.git(&.{ "diff", "--name-status", "--no-renames", "-z", commit_id, now })) {
            .ok => |out| .{ .ok = Snapshots.parsePairs(self.a, out) catch &.{} },
            .err => |m| .{ .err = m },
        };
    }

    pub const DiffResult = struct { to: []const u8, files: J, patch: []const u8, cut: bool };

    pub fn diff(self: *Snapshots, commit_id: []const u8, to_opt: ?[]const u8, max_chars: usize, path_filter: []const u8) union(enum) { ok: DiffResult, err: []const u8 } {
        const lock_g = self.enter();
        defer self.leave(lock_g);
        const to = if (to_opt) |t| (if (t.len != 0) t else switch (self.commit("now")) {
            .ok => |c| c,
            .err => |m| return .{ .err = m },
        }) else switch (self.commit("now")) {
            .ok => |c| c,
            .err => |m| return .{ .err = m },
        };
        var status_map: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer status_map.deinit(self.a);
        var status_args: std.ArrayList([]const u8) = .empty;
        defer status_args.deinit(self.a);
        status_args.appendSlice(self.a, &.{ "diff", "--name-status", "--no-renames", "-z", commit_id, to }) catch {};
        if (path_filter.len != 0) status_args.appendSlice(self.a, &.{ "--", path_filter }) catch {};
        switch (self.git(status_args.items)) {
            .ok => |out| {
                const changes = Snapshots.parsePairs(self.a, out) catch &.{};
                for (changes) |c| status_map.put(self.a, c.path, c.status) catch {};
            },
            .err => |m| return .{ .err = m },
        }
        var num_args: std.ArrayList([]const u8) = .empty;
        defer num_args.deinit(self.a);
        num_args.appendSlice(self.a, &.{ "diff", "--numstat", "--no-renames", "-z", commit_id, to }) catch {};
        if (path_filter.len != 0) num_args.appendSlice(self.a, &.{ "--", path_filter }) catch {};
        const num_out = switch (self.git(num_args.items)) {
            .ok => |o| o,
            .err => |m| return .{ .err = m },
        };
        var files = JS.arr(self.a);
        var nit = std.mem.splitScalar(u8, num_out, 0);
        while (nit.next()) |row| {
            if (row.len == 0) continue;
            const tab1 = std.mem.indexOfScalar(u8, row, '\t') orelse continue;
            const added_s = row[0..tab1];
            const rest = row[tab1 + 1 ..];
            const tab2 = std.mem.indexOfScalar(u8, rest, '\t') orelse continue;
            const deleted_s = rest[0..tab2];
            const file = rest[tab2 + 1 ..];
            if (file.len == 0) continue;
            const count = struct {
                fn f(s: []const u8) i64 {
                    if (s.len == 0) return 0;
                    for (s) |c| if (!std.ascii.isDigit(c)) return 0;
                    return std.fmt.parseInt(i64, s, 10) catch 0;
                }
            }.f;
            var o = JS.obj();
            JS.putStr(self.a, &o, "path", file) catch {};
            JS.putStr(self.a, &o, "status", status_map.get(file) orelse "M") catch {};
            JS.putBool(self.a, &o, "binary", std.mem.eql(u8, added_s, "-")) catch {};
            JS.putInt(self.a, &o, "added", count(added_s)) catch {};
            JS.putInt(self.a, &o, "deleted", count(deleted_s)) catch {};
            files.array.append(o) catch {};
        }
        var patch: []const u8 = "";
        if (max_chars > 0) {
            var pargs: std.ArrayList([]const u8) = .empty;
            defer pargs.deinit(self.a);
            pargs.appendSlice(self.a, &.{ "diff", "--no-renames", "--no-color", "--no-ext-diff", "--unified=3", commit_id, to }) catch {};
            if (path_filter.len != 0) pargs.appendSlice(self.a, &.{ "--", path_filter }) catch {};
            switch (self.git(pargs.items)) {
                .ok => |o| patch = o,
                .err => {},
            }
        }
        const total = std.unicode.utf8CountCodepoints(patch) catch patch.len;
        const cut = total > max_chars;
        const shown = if (max_chars == 0) "" else firstChars(patch, max_chars);
        return .{ .ok = .{ .to = to, .files = files, .patch = shown, .cut = cut } };
    }

    fn restoreChanges(self: *Snapshots, commit_id: []const u8, changes_in: ?[]Change) ChangesResult {
        const changes: []Change = if (changes_in) |c| c else switch (self.changesSince(commit_id)) {
            .ok => |c| c,
            .err => |m| return .{ .err = m },
        };
        var to_checkout: std.ArrayList([]const u8) = .empty;
        defer to_checkout.deinit(self.a);
        for (changes) |c| {
            const target = std.fs.path.join(self.a, &.{ self.workdir, c.path }) catch continue;
            const is_dir = fsutil.isDir(self.io, target);
            if (std.mem.eql(u8, c.status, "A")) {
                if (is_dir) fsutil.removeTree(self.io, target) else fsutil.removeFile(self.io, target);
                var parent = std.fs.path.dirname(target);
                while (parent) |p| {
                    if (std.mem.eql(u8, fsutil.canonicalize(self.io, self.a, p), fsutil.canonicalize(self.io, self.a, self.workdir))) break;
                    const d0 = Io.Dir.cwd().openDir(self.io, p, .{ .iterate = true }) catch break;
                    var d = d0;
                    var empty = true;
                    var it = d.iterate();
                    while (it.next(self.io) catch null) |_| {
                        empty = false;
                        break;
                    }
                    d.close(self.io);
                    if (!empty) break;
                    Io.Dir.cwd().deleteDir(self.io, p) catch break;
                    parent = std.fs.path.dirname(p);
                }
            } else {
                if (is_dir) fsutil.removeTree(self.io, target);
                to_checkout.append(self.a, c.path) catch {};
            }
        }
        var i: usize = 0;
        while (i < to_checkout.items.len) {
            const end = @min(i + 200, to_checkout.items.len);
            var args: std.ArrayList([]const u8) = .empty;
            defer args.deinit(self.a);
            args.appendSlice(self.a, &.{ "checkout", commit_id, "--" }) catch {};
            args.appendSlice(self.a, to_checkout.items[i..end]) catch {};
            switch (self.git(args.items)) {
                .ok => {},
                .err => |m| return .{ .err = m },
            }
            i = end;
        }
        return .{ .ok = changes };
    }

    pub fn restore(self: *Snapshots, commit_id: []const u8) ChangesResult {
        const lock_g = self.enter();
        defer self.leave(lock_g);
        return self.restoreChanges(commit_id, null);
    }

    pub fn restorePaths(self: *Snapshots, commit_id: []const u8, paths: []const []const u8) ChangesResult {
        const lock_g = self.enter();
        defer self.leave(lock_g);
        const all = switch (self.changesSince(commit_id)) {
            .ok => |c| c,
            .err => |m| return .{ .err = m },
        };
        var wanted: std.ArrayList(Change) = .empty;
        defer wanted.deinit(self.a);
        for (all) |c| {
            for (paths) |p| if (std.mem.eql(u8, p, c.path)) {
                wanted.append(self.a, c) catch {};
                break;
            };
        }
        return self.restoreChanges(commit_id, wanted.items);
    }

    pub const UndoResult = struct { entry: J, changes: []Change };

    pub fn undo(self: *Snapshots, require_end: bool) union(enum) { ok: ?UndoResult, err: []const u8 } {
        const lock_g = self.enter();
        defer self.leave(lock_g);
        const entries = self.readEntries();
        if (entries.array.items.len == 0) return .{ .ok = null };
        const last = entries.array.items[entries.array.items.len - 1];
        if (require_end and !(JS.get(last, "end") != null and JS.get(last, "end").? != .null)) {
            return .{ .err = try_err(self.a, "This checkpoint has no recorded turn end. Its authorship cannot be established; inspect the diff and restore individual files in Git instead.") };
        }
        const changes = switch (self.restoreChanges(JS.string(last, "commit") orelse "", null)) {
            .ok => |c| c,
            .err => |m| return .{ .err = m },
        };
        _ = self.save(entries.array.items[0 .. entries.array.items.len - 1]);
        return .{ .ok = .{ .entry = last, .changes = changes } };
    }

    /// A preview of the files a rewind would restore to `commit_id`, without changing files or checkpoints.
    pub fn previewRestoreTo(self: *Snapshots, commit_id: []const u8) union(enum) { ok: J, err: []const u8 } {
        const lock_g = self.enter();
        defer self.leave(lock_g);
        const entries = self.readEntries();
        var at: usize = entries.array.items.len;
        for (entries.array.items, 0..) |e, i| {
            if (std.mem.eql(u8, JS.string(e, "commit") orelse "", commit_id)) {
                at = i;
                break;
            }
        }
        if (at >= entries.array.items.len) return .{ .err = try_err(self.a, "No such checkpoint.") };
        for (entries.array.items[at..]) |e| {
            if (JS.get(e, "end") == null or JS.get(e, "end").? == .null) {
                return .{ .err = try_err(self.a, "These checkpoints have no recorded turn end. Use Git to restore reviewed files.") };
            }
        }
        const changes = switch (self.changesSince(commit_id)) {
            .ok => |c| c,
            .err => |m| return .{ .err = m },
        };
        _ = changes;
        switch (self.diff(commit_id, null, 0, "")) {
            .ok => |d| return .{ .ok = d.files },
            .err => |m| return .{ .err = m },
        }
    }

    pub fn restoreTo(self: *Snapshots, commit_id: []const u8, require_end: bool) ChangesResult {
        const lock_g = self.enter();
        defer self.leave(lock_g);
        const entries = self.readEntries();
        var at: usize = entries.array.items.len;
        for (entries.array.items, 0..) |e, i| {
            if (std.mem.eql(u8, JS.string(e, "commit") orelse "", commit_id)) {
                at = i;
                break;
            }
        }
        if (at >= entries.array.items.len) return .{ .err = try_err(self.a, "No such checkpoint.") };
        if (require_end) {
            for (entries.array.items[at..]) |e| {
                if (JS.get(e, "end") == null or JS.get(e, "end").? == .null) {
                    return .{ .err = try_err(self.a, "These checkpoints have no recorded turn end. Use Git to restore reviewed files.") };
                }
            }
        }
        const changes = switch (self.restoreChanges(commit_id, null)) {
            .ok => |c| c,
            .err => |m| return .{ .err = m },
        };
        _ = self.save(entries.array.items[0..at]);
        return .{ .ok = changes };
    }
};

fn try_err(a: Allocator, msg: []const u8) []const u8 {
    return a.dupe(u8, msg) catch msg;
}
