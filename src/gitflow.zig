//! Git actions the person starts from the workbench: one-click summary/action (commit, push, PR), branch/worktree
//! helpers, and merge-back for linked worktrees. Nothing here runs for the model.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const env = @import("env.zig");
const fsutil = @import("fsutil.zig");
const gitutil = @import("gitutil.zig");
const core = @import("core.zig");

pub const Fail = struct { status: u16, message: []const u8 };
pub const Result = union(enum) { ok: J, err: Fail };

fn fail(a: Allocator, status: u16, message: []const u8) Result {
    return .{ .err = .{ .status = status, .message = a.dupe(u8, message) catch message } };
}

const GitRes = union(enum) { ok: []const u8, err: []const u8 };

fn git(io: Io, a: Allocator, cwd: []const u8, args: []const []const u8, limit: usize) GitRes {
    return switch (gitutil.ok(io, a, cwd, args, limit)) {
        .ok => |v| .{ .ok = v },
        .err => |m| .{ .err = m },
    };
}

fn tryGit(io: Io, a: Allocator, cwd: []const u8, args: []const []const u8) []const u8 {
    return switch (git(io, a, cwd, args, 1_000_000)) {
        .ok => |s| std.mem.trim(u8, s, " \t\r\n"),
        .err => "",
    };
}

fn splitLines(a: Allocator, text: []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len != 0) out.append(a, line) catch {};
    }
    return out.toOwnedSlice(a) catch &.{};
}

fn firstChars(text: []const u8, n: usize) []const u8 {
    return @import("compaction.zig").utf8Take(text, n);
}

fn safeName(a: Allocator, raw: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (raw) |c| out.append(a, if (std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-') c else '-') catch {};
    return out.toOwnedSlice(a) catch "";
}

pub fn which(io: Io, a: Allocator, name: []const u8) bool {
    const path = env.get("PATH") orelse return false;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = std.fs.path.join(a, &.{ dir, name }) catch continue;
        const st = Io.Dir.cwd().statFile(io, full, .{}) catch continue;
        if (st.kind == .file and (st.permissions.toMode() & 0o111) != 0) return true;
    }
    return false;
}

pub fn webUrl(a: Allocator, remote_in: []const u8) ?[]const u8 {
    const remote = std.mem.trim(u8, remote_in, " \t\r\n");
    if (remote.len == 0) return null;
    if (std.mem.startsWith(u8, remote, "https://") or std.mem.startsWith(u8, remote, "ssh://")) {
        const rest = remote[(std.mem.indexOf(u8, remote, "://").? + 3)..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
        var host = rest[0..slash];
        if (std.mem.indexOfScalar(u8, host, '@')) |at| host = host[at + 1 ..];
        if (std.mem.indexOfScalar(u8, host, ':')) |c| host = host[0..c];
        var repo = rest[slash + 1 ..];
        while (repo.len > 0 and repo[repo.len - 1] == '/') repo = repo[0 .. repo.len - 1];
        if (std.mem.endsWith(u8, repo, ".git")) repo = repo[0 .. repo.len - 4];
        if (host.len == 0 or repo.len == 0) return null;
        return std.fmt.allocPrint(a, "https://{s}/{s}", .{ host, repo }) catch null;
    }
    // scp-like user@host:owner/repo(.git)
    const colon = std.mem.indexOfScalar(u8, remote, ':') orelse return null;
    const at = std.mem.indexOfScalar(u8, remote[0..colon], '@') orelse return null;
    if (std.mem.indexOfScalar(u8, remote[0..colon], '/') != null) return null;
    const host = remote[at + 1 .. colon];
    var repo = remote[colon + 1 ..];
    while (repo.len > 0 and repo[repo.len - 1] == '/') repo = repo[0 .. repo.len - 1];
    if (std.mem.endsWith(u8, repo, ".git")) repo = repo[0 .. repo.len - 4];
    if (host.len == 0 or repo.len == 0) return null;
    return std.fmt.allocPrint(a, "https://{s}/{s}", .{ host, repo }) catch null;
}

pub fn defaultBranch(io: Io, a: Allocator, root: []const u8, remote: []const u8) []const u8 {
    if (remote.len != 0) {
        const ref = std.fmt.allocPrint(a, "refs/remotes/{s}/HEAD", .{remote}) catch "";
        const head = tryGit(io, a, root, &.{ "symbolic-ref", "--quiet", "--short", ref });
        if (head.len != 0) {
            if (std.mem.indexOfScalar(u8, head, '/')) |i| return a.dupe(u8, head[i + 1 ..]) catch head;
            return a.dupe(u8, head) catch head;
        }
    }
    const branches = splitLines(a, tryGit(io, a, root, &.{ "for-each-ref", "--format=%(refname:short)", "refs/heads" }));
    for ([_][]const u8{ "main", "master", "trunk" }) |b| {
        for (branches) |x| if (std.mem.eql(u8, x, b)) return b;
    }
    return "";
}

pub fn mainWorktree(io: Io, a: Allocator, root: []const u8) []const u8 {
    const listed = tryGit(io, a, root, &.{ "worktree", "list", "--porcelain" });
    if (std.mem.indexOf(u8, listed, "worktree ")) |i| {
        const rest = listed[i + 9 ..];
        const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        const p = std.mem.trim(u8, rest[0..nl], " \r");
        if (p.len != 0) return fsutil.canonicalize(io, a, p);
    }
    return root;
}

pub fn branchName(raw: []const u8) union(enum) { ok: []const u8, err: Fail } {
    const name = std.mem.trim(u8, raw, " \t\r\n");
    if (name.len == 0) return .{ .err = .{ .status = 400, .message = "Name the branch." } };
    if (name[0] == '-' or @import("compaction.zig").utf8Len(name) > 200) return .{ .err = .{ .status = 400, .message = "Invalid branch name." } };
    return .{ .ok = name };
}

fn pullRequest(io: Io, a: Allocator, root: []const u8, branch: []const u8) ?J {
    if (branch.len == 0 or !which(io, a, "gh")) return null;
    const res = std.process.run(a, io, .{
        .argv = &.{ "gh", "pr", "view", branch, "--json", "number,url,state,title" },
        .cwd = .{ .path = root },
        .stdout_limit = .limited(64_000),
        .stderr_limit = .limited(4096),
    }) catch return null;
    if (res.term != .exited or res.term.exited != 0) return null;
    const data = JS.parseMaybe(a, std.mem.trim(u8, res.stdout, " \t\r\n")) orelse return null;
    if (data != .object or !JS.truthy(JS.get(data, "url") orelse .null)) return null;
    var out = JS.obj();
    for ([_][]const u8{ "number", "url", "state", "title" }) |k| if (JS.get(data, k)) |v| JS.put(a, &out, k, v) catch {};
    return out;
}

/// What the header and composer show about the repository `cwd` is in, and the one action offered.
pub fn summary(io: Io, a: Allocator, cwd: []const u8, with_pr: bool) Result {
    const root = gitutil.repoRoot(io, a, cwd) orelse {
        var o = JS.obj();
        JS.putBool(a, &o, "repo", false) catch {};
        return .{ .ok = o };
    };
    const branch = a.dupe(u8, tryGit(io, a, root, &.{ "branch", "--show-current" })) catch "";
    const status_raw = switch (git(io, a, root, &.{ "status", "--porcelain=v1", "--untracked-files=normal" }, 1_000_000)) {
        .ok => |s| s,
        .err => |m| return fail(a, 500, m),
    };
    const files = splitLines(a, status_raw);
    const remotes = splitLines(a, tryGit(io, a, root, &.{"remote"}));
    const upstream = a.dupe(u8, tryGit(io, a, root, &.{ "rev-parse", "--abbrev-ref", "@{upstream}" })) catch "";
    var ahead: i64 = 0;
    var behind: i64 = 0;
    if (upstream.len != 0) {
        const counts = tryGit(io, a, root, &.{ "rev-list", "--left-right", "--count", "HEAD...@{upstream}" });
        var it = std.mem.tokenizeAny(u8, counts, " \t\r\n");
        if (it.next()) |x| ahead = std.fmt.parseInt(i64, x, 10) catch 0;
        if (it.next()) |x| behind = std.fmt.parseInt(i64, x, 10) catch 0;
    } else if (branch.len != 0) {
        ahead = std.fmt.parseInt(i64, tryGit(io, a, root, &.{ "rev-list", "--count", "HEAD" }), 10) catch 0;
    }
    var remote: []const u8 = "";
    if (upstream.len != 0) {
        if (std.mem.indexOfScalar(u8, upstream, '/')) |i| remote = upstream[0..i] else remote = upstream;
    } else {
        for (remotes) |r| if (std.mem.eql(u8, r, "origin")) {
            remote = "origin";
            break;
        };
        if (remote.len == 0 and remotes.len > 0) remote = remotes[0];
    }
    const base = defaultBranch(io, a, root, remote);
    const main = mainWorktree(io, a, root);
    var changed = JS.arr(a);
    for (files) |line| {
        if (changed.array.items.len >= 20) break;
        if (line.len < 4) continue;
        var rest = line[3..];
        if (std.mem.lastIndexOf(u8, rest, " -> ")) |i| rest = rest[i + 4 ..];
        rest = std.mem.trim(u8, rest, "\"");
        changed.array.append(JS.str(rest)) catch {};
    }
    var web: J = .null;
    if (remote.len != 0) {
        const url = tryGit(io, a, root, &.{ "remote", "get-url", remote });
        if (webUrl(a, url)) |w| web = JS.str(w);
    }
    const branches_raw = tryGit(io, a, root, &.{ "for-each-ref", "--sort=-committerdate", "--count=200", "--format=%(refname:short)", "refs/heads" });
    var branches = JS.arr(a);
    for (splitLines(a, branches_raw)) |b| branches.array.append(JS.str(b)) catch {};
    var pr: J = .null;
    if (with_pr and remote.len != 0 and branch.len != 0 and !std.mem.eql(u8, branch, base)) {
        if (pullRequest(io, a, root, branch)) |p| pr = p;
    }
    var out = JS.obj();
    JS.putBool(a, &out, "repo", true) catch {};
    JS.putStr(a, &out, "root", root) catch {};
    JS.putStr(a, &out, "branch", branch) catch {};
    JS.putInt(a, &out, "changes", @intCast(files.len)) catch {};
    JS.putStr(a, &out, "upstream", upstream) catch {};
    JS.put(a, &out, "changed", changed) catch {};
    JS.putInt(a, &out, "ahead", ahead) catch {};
    JS.putInt(a, &out, "behind", behind) catch {};
    JS.putStr(a, &out, "remote", remote) catch {};
    JS.putStr(a, &out, "default", base) catch {};
    JS.put(a, &out, "web", web) catch {};
    JS.putBool(a, &out, "worktree", !std.mem.eql(u8, main, root)) catch {};
    JS.putStr(a, &out, "main", main) catch {};
    JS.putBool(a, &out, "gh", which(io, a, "gh")) catch {};
    JS.put(a, &out, "branches", branches) catch {};
    JS.put(a, &out, "pr", pr) catch {};
    JS.put(a, &out, "quick", quickAction(a, out)) catch {};
    return .{ .ok = out };
}

fn truthy(s: J, key: []const u8) bool {
    return JS.truthy(JS.get(s, key) orelse .null);
}

fn hint(a: Allocator, label: []const u8, why: []const u8) J {
    var o = JS.obj();
    JS.putStr(a, &o, "label", label) catch {};
    JS.putNull(a, &o, "action") catch {};
    JS.putStr(a, &o, "hint", why) catch {};
    return o;
}

fn action(a: Allocator, label: []const u8, act: []const u8) J {
    var o = JS.obj();
    JS.putStr(a, &o, "label", label) catch {};
    JS.putStr(a, &o, "action", act) catch {};
    JS.putNull(a, &o, "hint") catch {};
    return o;
}

pub fn quickAction(a: Allocator, s: J) J {
    if (!truthy(s, "repo")) return hint(a, "Commit", "This folder is not a Git repository.");
    if (!truthy(s, "branch")) return hint(a, "Commit", "Switch to a branch first (the repository is on a detached HEAD).");
    const pr = JS.get(s, "pr") orelse .null;
    const pr_open = pr == .object and std.ascii.eqlIgnoreCase(JS.string(pr, "state") orelse "", "OPEN");
    const branch = JS.string(s, "branch") orelse "";
    const default = JS.string(s, "default") orelse "";
    const on_default = std.mem.eql(u8, branch, default);
    if (JS.intField(s, "changes") != 0) {
        if (!truthy(s, "remote") or JS.intField(s, "behind") != 0) return action(a, "Commit", "commit");
        if (pr_open or on_default) return action(a, "Commit & push", "commit-push");
        return action(a, "Commit, push & PR", "commit-push-pr");
    }
    if (!truthy(s, "remote")) return hint(a, "Commit", "Nothing to commit, and no remote to push to.");
    if (JS.intField(s, "behind") != 0 and JS.intField(s, "ahead") != 0) return hint(a, "Sync", "The branch and its upstream have diverged: pull or rebase in the terminal.");
    if (JS.intField(s, "behind") != 0) return action(a, "Pull", "pull");
    if (JS.intField(s, "ahead") != 0) {
        if (pr_open or on_default) return action(a, "Push", "push");
        return action(a, "Push & create PR", "push-pr");
    }
    if (pr_open) return action(a, "View PR", "view-pr");
    if (!on_default and truthy(s, "upstream")) return action(a, "Create PR", "pr");
    return hint(a, "Up to date", "Nothing to commit or push.");
}

pub fn commitAll(io: Io, a: Allocator, root: []const u8, message: []const u8) Result {
    if (std.mem.trim(u8, message, " \t\r\n").len == 0) return fail(a, 400, "Write a commit message.");
    switch (git(io, a, root, &.{ "add", "--all" }, 1_000_000)) {
        .ok => {},
        .err => |m| return fail(a, 500, m),
    }
    const msg = firstChars(message, 10000);
    switch (git(io, a, root, &.{ "commit", "-m", msg }, 1_000_000)) {
        .ok => |s| return .{ .ok = JS.str(s) },
        .err => |m| return fail(a, 500, m),
    }
}

pub fn push(io: Io, a: Allocator, root: []const u8) Result {
    const branch = tryGit(io, a, root, &.{ "branch", "--show-current" });
    if (branch.len == 0) return fail(a, 400, "Switch to a branch before pushing.");
    if (tryGit(io, a, root, &.{ "rev-parse", "--abbrev-ref", "@{upstream}" }).len != 0) {
        return switch (git(io, a, root, &.{"push"}, 1_000_000)) {
            .ok => |s| .{ .ok = JS.str(s) },
            .err => |m| fail(a, 500, m),
        };
    }
    const remotes = splitLines(a, tryGit(io, a, root, &.{"remote"}));
    if (remotes.len == 0) return fail(a, 400, "Add a remote in the Git panel before pushing.");
    var remote: []const u8 = remotes[0];
    for (remotes) |r| if (std.mem.eql(u8, r, "origin")) {
        remote = r;
        break;
    };
    return switch (git(io, a, root, &.{ "push", "--set-upstream", remote, branch }, 1_000_000)) {
        .ok => |s| .{ .ok = JS.str(s) },
        .err => |m| fail(a, 500, m),
    };
}

pub fn createPr(io: Io, a: Allocator, root: []const u8, title: []const u8, body: []const u8) Result {
    const s = switch (summary(io, a, root, false)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const branch = JS.string(s, "branch") orelse "";
    const default = JS.string(s, "default") orelse "";
    if (branch.len == 0 or std.mem.eql(u8, branch, default)) {
        return fail(a, 400, if (default.len == 0) "Create a branch for this work first: pull requests go into the default branch." else std.fmt.allocPrint(a, "Create a branch for this work first: pull requests go into {s}.", .{default}) catch "Create a branch for this work first.");
    }
    if (!truthy(s, "upstream") or JS.intField(s, "ahead") != 0) {
        switch (push(io, a, root)) {
            .ok => {},
            .err => |e| return .{ .err = e },
        }
    }
    if (which(io, a, "gh")) {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        argv.appendSlice(a, &.{ "gh", "pr", "create", "--head", branch }) catch return fail(a, 500, "out of memory");
        if (default.len != 0) argv.appendSlice(a, &.{ "--base", default }) catch {};
        if (std.mem.trim(u8, title, " \t\r\n").len != 0) {
            argv.appendSlice(a, &.{ "--title", firstChars(title, 300), "--body", firstChars(body, 20000) }) catch {};
        } else argv.append(a, "--fill") catch {};
        const res = std.process.run(a, io, .{
            .argv = argv.items,
            .cwd = .{ .path = root },
            .stdout_limit = .limited(256_000),
            .stderr_limit = .limited(64_000),
        }) catch |e| return fail(a, 500, std.fmt.allocPrint(a, "gh could not run ({s})", .{@errorName(e)}) catch "gh could not run");
        if (res.term != .exited or res.term.exited != 0) {
            const m = std.mem.trim(u8, if (res.stderr.len != 0) res.stderr else res.stdout, " \t\r\n");
            return fail(a, 500, if (m.len != 0) m else "gh pr create failed");
        }
        var url: []const u8 = "";
        var words = std.mem.tokenizeAny(u8, res.stdout, " \t\r\n");
        while (words.next()) |w| {
            if (std.mem.startsWith(u8, w, "https://")) url = w;
        }
        var out = JS.obj();
        JS.putStr(a, &out, "url", url) catch {};
        JS.putStr(a, &out, "output", res.stdout) catch {};
        JS.putBool(a, &out, "created", true) catch {};
        return .{ .ok = out };
    }
    const web = JS.string(s, "web") orelse "";
    if (web.len == 0) return fail(a, 400, "Install the GitHub CLI (gh), or add a GitHub remote, to open a pull request from here.");
    const into = if (default.len == 0) "main" else default;
    var out = JS.obj();
    JS.putStr(a, &out, "url", std.fmt.allocPrint(a, "{s}/compare/{s}...{s}?expand=1", .{ web, into, branch }) catch "") catch {};
    JS.putBool(a, &out, "created", false) catch {};
    return .{ .ok = out };
}

/// New branch worktree under ~/.freehand/worktrees/<repo>/<branch>-<rand>.
pub fn newWorktree(io: Io, a: Allocator, project: []const u8, branch_raw: []const u8, base: []const u8) Result {
    const root = gitutil.repoRoot(io, a, project) orelse return fail(a, 400, "This folder is not in a Git repository.");
    const branch = switch (branchName(branch_raw)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    switch (git(io, a, root, &.{ "check-ref-format", "--branch", branch }, 4096)) {
        .ok => {},
        .err => |m| return fail(a, 400, m),
    }
    const existing = splitLines(a, tryGit(io, a, root, &.{ "for-each-ref", "--format=%(refname:short)", "refs/heads" }));
    for (existing) |b| if (std.mem.eql(u8, b, branch)) return fail(a, 409, std.fmt.allocPrint(a, "A branch named {s} already exists. Choose another name.", .{branch}) catch "A branch already exists. Choose another name.");
    if (base.len != 0) {
        if (base[0] == '-') return fail(a, 400, "Invalid base branch.");
        const spec = std.fmt.allocPrint(a, "{s}^{{commit}}", .{base}) catch return fail(a, 500, "out of memory");
        switch (git(io, a, root, &.{ "rev-parse", "--verify", "--quiet", spec }, 4096)) {
            .ok => {},
            .err => |m| return fail(a, 400, m),
        }
    }
    const home = env.freehandHome(a) catch return fail(a, 500, "cannot resolve home");
    const repo_raw = std.fs.path.basename(root);
    const repo = if (repo_raw.len == 0) "repository" else safeName(a, repo_raw);
    const parent = std.fs.path.join(a, &.{ home, "worktrees", repo }) catch return fail(a, 500, "out of memory");
    fsutil.makePath(io, parent);
    const rand = core.randomHex(io, a, 3) catch "000000";
    const short = firstChars(safeName(a, branch), 60);
    const target = std.fs.path.join(a, &.{ parent, std.fmt.allocPrint(a, "{s}-{s}", .{ short, rand }) catch short }) catch return fail(a, 500, "out of memory");
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    argv.appendSlice(a, &.{ "worktree", "add", "-b", branch, target }) catch return fail(a, 500, "out of memory");
    if (base.len != 0) argv.append(a, base) catch {};
    switch (git(io, a, root, argv.items, 1_000_000)) {
        .ok => {},
        .err => |m| return fail(a, 500, m),
    }
    var out = JS.obj();
    JS.putStr(a, &out, "path", fsutil.canonicalize(io, a, target)) catch {};
    return .{ .ok = out };
}

/// Merge a linked worktree's committed branch into the main folder's branch. Refuses dirty sides and aborts a
/// conflicted merge so the target repository is never left half merged.
pub fn mergeBack(io: Io, a: Allocator, worktree: []const u8) Result {
    const root = gitutil.repoRoot(io, a, worktree) orelse return fail(a, 400, "This folder is not in a Git repository.");
    const main = mainWorktree(io, a, root);
    if (std.mem.eql(u8, fsutil.canonicalize(io, a, main), fsutil.canonicalize(io, a, root))) return fail(a, 400, "This conversation is not in a linked worktree.");
    const branch = tryGit(io, a, root, &.{ "branch", "--show-current" });
    if (branch.len == 0) return fail(a, 400, "The worktree is not on a branch.");
    const dirty_wt = tryGit(io, a, root, &.{ "status", "--porcelain=v1", "--untracked-files=no" });
    if (dirty_wt.len != 0) return fail(a, 409, "Commit the worktree's changes first: only commits are merged.");
    const target = tryGit(io, a, main, &.{ "branch", "--show-current" });
    if (target.len == 0) return fail(a, 409, "The main folder is not on a branch.");
    if (std.mem.eql(u8, target, branch)) return fail(a, 409, "The main folder has this branch checked out already.");
    const dirty_main = tryGit(io, a, main, &.{ "status", "--porcelain=v1", "--untracked-files=no" });
    if (dirty_main.len != 0) return fail(a, 409, std.fmt.allocPrint(a, "The main folder ({s}) has uncommitted changes. Commit or stash them, then merge again.", .{main}) catch "The main folder has uncommitted changes.");
    const merged = git(io, a, main, &.{ "merge", "--no-ff", "--no-edit", branch }, 1_000_000);
    switch (merged) {
        .ok => |s| {
            var out = JS.obj();
            JS.putStr(a, &out, "output", s) catch {};
            JS.putStr(a, &out, "into", target) catch {};
            JS.putStr(a, &out, "main", main) catch {};
            JS.putStr(a, &out, "branch", branch) catch {};
            return .{ .ok = out };
        },
        .err => |m| {
            _ = tryGit(io, a, main, &.{ "merge", "--abort" });
            return fail(a, 409, std.fmt.allocPrint(a, "The merge into {s} conflicts, so it was undone; nothing changed in {s}. Merge in a terminal to resolve it.\n\n{s}", .{ target, main, m }) catch "The merge conflicts and was aborted.");
        },
    }
}

test "gitflow quick action and worktree merge back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    // Pure quick-action matrix.
    var s = JS.obj();
    try JS.putBool(a, &s, "repo", true);
    try JS.putStr(a, &s, "branch", "feature");
    try JS.putStr(a, &s, "default", "main");
    try JS.putStr(a, &s, "remote", "origin");
    try JS.putInt(a, &s, "changes", 2);
    try std.testing.expectEqualStrings("commit-push-pr", JS.string(quickAction(a, s), "action").?);
    try JS.putStr(a, &s, "branch", "main");
    try std.testing.expectEqualStrings("commit-push", JS.string(quickAction(a, s), "action").?);
    try std.testing.expectEqualStrings("https://github.com/me/proj", webUrl(a, "git@github.com:me/proj.git").?);
    // Real repository + worktree round trip.
    const home = try std.fmt.allocPrint(a, "/tmp/tokencode-gitflow-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    defer fsutil.removeTree(io, home);
    const old_home = env.test_home_override;
    env.test_home_override = home;
    defer env.test_home_override = old_home;
    const repo = try std.fs.path.join(a, &.{ home, "project" });
    fsutil.makePath(io, repo);
    try std.testing.expectEqualStrings("", try runOk(a, io, repo, &.{ "init", "-q", "-b", "main" }));
    _ = try runOk(a, io, repo, &.{ "config", "user.name", "Test" });
    _ = try runOk(a, io, repo, &.{ "config", "user.email", "test@example.invalid" });
    fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ repo, "a.txt" }), "one\n", null) catch {};
    _ = try runOk(a, io, repo, &.{ "add", "." });
    _ = try runOk(a, io, repo, &.{ "commit", "-qm", "initial" });
    const w = switch (newWorktree(io, a, repo, "fh/task", "")) {
        .ok => |v| JS.string(v, "path").?,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expect(std.mem.indexOf(u8, w, "worktrees/project/fh-task-") != null);
    fsutil.writeFile(io, a, try std.fs.path.join(a, &.{ w, "a.txt" }), "from worktree\n", null) catch {};
    switch (mergeBack(io, a, w)) {
        .err => |e| try std.testing.expectEqual(@as(u16, 409), e.status),
        .ok => return error.TestUnexpectedResult,
    }
    _ = try runOk(a, io, w, &.{ "commit", "-qam", "work" });
    const merged = switch (mergeBack(io, a, w)) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("main", JS.string(merged, "into").?);
    const now = fsutil.readFile(io, a, try std.fs.path.join(a, &.{ repo, "a.txt" }), 4096).?;
    try std.testing.expectEqualStrings("from worktree\n", now);
}

fn runOk(a: Allocator, io: Io, cwd: []const u8, args: []const []const u8) ![]const u8 {
    switch (git(io, a, cwd, args, 65536)) {
        .ok => |s| return s,
        .err => |m| {
            std.debug.print("git failed: {s}\n", .{m});
            return error.GitFailed;
        },
    }
}
