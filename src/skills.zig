//! Skills in the Agent Skills format: a directory with a SKILL.md that opens with a name and a description.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const env = @import("env.zig");
const fsutil = @import("fsutil.zig");
const compaction = @import("compaction.zig");
const settings = @import("settings.zig");

pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    path: []const u8,
};

pub fn frontMatter(a: Allocator, text: []const u8) !std.StringHashMapUnmanaged([]const u8) {
    var out: std.StringHashMapUnmanaged([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = lines.next() orelse return out;
    if (!std.mem.eql(u8, std.mem.trim(u8, first, " \t\r"), "---")) return out;
    var key: ?[]const u8 = null;
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t"), "---")) break;
        if (key != null and line.len > 0 and (line[0] == ' ' or line[0] == '\t')) {
            const prev = out.get(key.?) orelse "";
            const joined = try std.fmt.allocPrint(a, "{s} {s}", .{ prev, std.mem.trim(u8, line, " \t") });
            try out.put(a, key.?, std.mem.trim(u8, joined, " \t"));
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name_raw = std.mem.trim(u8, line[0..colon], " \t");
        if (name_raw.len == 0 or name_raw[0] == '#') continue;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        const stored = if (std.mem.eql(u8, value, ">") or std.mem.eql(u8, value, "|") or std.mem.eql(u8, value, ">-") or std.mem.eql(u8, value, "|-"))
            ""
        else
            std.mem.trim(u8, value, "\"'");
        try out.put(a, name_raw, stored);
        key = name_raw;
    }
    return out;
}

pub fn skillDirs(io: Io, a: Allocator, cwd: []const u8, project: bool) ![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(a);
    const home = try env.freehandHome(a);
    try dirs.append(a, try std.fs.path.join(a, &.{ home, "skills" }));
    if (project) {
        const resolved = fsutil.canonicalize(io, a, cwd);
        const root = settings.gitRoot(io, a, resolved) orelse resolved;
        var bases: std.ArrayList([]const u8) = .empty;
        defer bases.deinit(a);
        try bases.append(a, root);
        if (!std.mem.eql(u8, root, resolved)) try bases.append(a, resolved);
        for (bases.items) |base| {
            try dirs.append(a, try std.fs.path.join(a, &.{ base, ".agents", "skills" }));
            try dirs.append(a, try std.fs.path.join(a, &.{ base, ".freehand", "skills" }));
        }
    }
    return dirs.toOwnedSlice(a);
}

fn charPrefix(a: Allocator, text: []const u8, n: usize) ![]const u8 {
    return a.dupe(u8, compaction.utf8Take(text, n));
}

fn collapseDesc(a: Allocator, d: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var it = std.mem.tokenizeAny(u8, d, " \t\r\n");
    var first = true;
    while (it.next()) |tok| {
        if (!first) try out.append(a, ' ');
        first = false;
        try out.appendSlice(a, tok);
    }
    return a.dupe(u8, compaction.utf8Take(out.items, 500));
}

/// One entry per name; a later directory (the project's) replaces an earlier one (the person's).
pub fn skills(io: Io, a: Allocator, cwd: []const u8, project: bool) ![]Skill {
    const dirs = try skillDirs(io, a, cwd, project);
    defer a.free(dirs);
    var found: std.ArrayList(Skill) = .empty;
    defer found.deinit(a);
    for (dirs) |root| {
        var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(a);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            try names.append(a, try a.dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        for (names.items) |name| {
            const file = try std.fs.path.join(a, &.{ root, name, "SKILL.md" });
            const raw = fsutil.readFileNoLimit(io, a, file) orelse continue;
            const meta = try frontMatter(a, try charPrefix(a, raw, 8000));
            var sname: []const u8 = name;
            if (meta.get("name")) |n| if (n.len != 0) {
                sname = n;
            };
            const desc = if (meta.get("description")) |d| try collapseDesc(a, d) else "";
            const skill = Skill{ .name = sname, .description = desc, .path = file };
            var replaced = false;
            for (found.items) |*slot| {
                if (std.mem.eql(u8, slot.name, sname)) {
                    slot.* = skill;
                    replaced = true;
                    break;
                }
            }
            if (!replaced) try found.append(a, skill);
        }
    }
    return found.toOwnedSlice(a);
}

pub fn block(io: Io, a: Allocator, cwd: []const u8, project: bool) !?[]u8 {
    const listed = try skills(io, a, cwd, project);
    defer a.free(listed);
    if (listed.len == 0) return null;
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(a);
    for (listed, 0..) |s, i| {
        if (i > 0) try rows.append(a, '\n');
        try rows.appendSlice(a, try std.fmt.allocPrint(a, "- {s}: {s} ({s})", .{ s.name, s.description, s.path }));
    }
    return try std.fmt.allocPrint(a, "<skills>\nInstructions the person keeps for particular kinds of task, one file each. Read a file when your task matches its description.\n{s}\n</skills>", .{rows.items});
}

pub fn run(io: Io, a: Allocator, args: []const []const u8, stdout: anytype) i32 {
    _ = args;
    const cwd = std.process.currentPathAlloc(io, a) catch ".";
    const trusted = (settings.trust(io, a, cwd) orelse false) == true;
    const found = skills(io, a, cwd, trusted) catch return 1;
    for (found) |s| {
        stdout.print("{s}  {s}\n    {s}\n", .{ s.name, compaction.utf8Take(s.description, 100), s.path }) catch {};
    }
    if (found.len == 0) {
        stdout.writeAll("No skills. A skill is a directory with a SKILL.md that opens with `name:` and `description:`, in:\n") catch {};
        const dirs = skillDirs(io, a, cwd, trusted) catch return 1;
        for (dirs) |d| stdout.print("  {s}\n", .{d}) catch {};
    }
    if (!trusted) stdout.writeAll("This folder is not trusted, so its own skills are left out.\n") catch {};
    return 0;
}
