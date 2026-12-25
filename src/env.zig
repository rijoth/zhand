//! Process environment access. The main function and tests set `current` once; helpers read through it.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub var current: std.process.Environ = .empty;
/// Test-only override for where zhand's home lives.
pub var test_home_override: ?[]const u8 = null;

const FileEntry = struct { name: []const u8, value: []const u8 };
/// Values loaded from `$FREEHAND_HOME/env` (mode 0600), overriding the process environment like sourcing it.
var file_entries: std.ArrayList(FileEntry) = .empty;

pub fn clearFileEnv() void {
    const gpa = std.heap.c_allocator;
    for (file_entries.items) |e| {
        gpa.free(e.name);
        gpa.free(e.value);
    }
    file_entries.clearRetainingCapacity();
}

fn validEnvName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |c, i| {
        const ok = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or c == '_' or (i > 0 and c >= '0' and c <= '9');
        if (!ok) return false;
    }
    return true;
}

/// Parses POSIX-style `export KEY=value` lines, quotes and `#` comments into the home-env overlay.
pub fn parseEnvFile(raw: []const u8) usize {
    const gpa = std.heap.c_allocator;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |raw_line| {
        var line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "export")) {
            const rest = line["export".len..];
            if (rest.len == 0 or rest[0] == ' ' or rest[0] == '\t') line = std.mem.trimStart(u8, rest, " \t");
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const name = std.mem.trim(u8, line[0..eq], " \t");
        if (!validEnvName(name)) continue;
        var value = std.mem.trim(u8, line[eq + 1 ..], " \t\r");
        if (value.len >= 2 and ((value[0] == '"' and value[value.len - 1] == '"') or (value[0] == '\'' and value[value.len - 1] == '\''))) {
            value = value[1 .. value.len - 1];
        } else if (std.mem.indexOfScalar(u8, value, '#')) |idx| {
            if (idx == 0 or value[idx - 1] == ' ' or value[idx - 1] == '\t') value = std.mem.trimEnd(u8, value[0..idx], " \t");
        }
        const name_copy = gpa.dupe(u8, name) catch continue;
        const value_copy = gpa.dupe(u8, value) catch {
            gpa.free(name_copy);
            continue;
        };
        var replaced = false;
        for (file_entries.items) |*e| {
            if (std.mem.eql(u8, e.name, name)) {
                gpa.free(e.value);
                e.value = value_copy;
                gpa.free(name_copy);
                replaced = true;
                break;
            }
        }
        if (!replaced) file_entries.append(gpa, .{ .name = name_copy, .value = value_copy }) catch {
            gpa.free(name_copy);
            gpa.free(value_copy);
            continue;
        };
        count += 1;
    }
    return count;
}

pub fn loadEnvFile(io: Io, a: Allocator, path: []const u8) usize {
    const raw = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024 * 1024)) catch return 0;
    return parseEnvFile(raw);
}

/// Loads `$FREEHAND_HOME/env` (normally `~/.config/zhand/env`), as the reference shell startup does.
pub fn loadHomeEnv(io: Io, a: Allocator) usize {
    const home = freehandHome(a) catch return 0;
    const path = std.fs.path.join(a, &.{ home, "env" }) catch return 0;
    return loadEnvFile(io, a, path);
}

pub fn get(key: []const u8) ?[]const u8 {
    // Home-env values win, matching a shell sourcing the file after its startup environment.
    for (file_entries.items) |e| {
        if (std.mem.eql(u8, e.name, key)) return e.value;
    }
    const v = current.getPosix(key) orelse return null;
    return v;
}

pub fn getOr(key: []const u8, def: []const u8) []const u8 {
    return get(key) orelse def;
}

pub fn isSet(key: []const u8) bool {
    const v = get(key) orelse return false;
    return v.len != 0;
}

fn pathExists(a: std.mem.Allocator, path: []const u8) bool {
    const z = a.dupeZ(u8, path) catch return false;
    defer a.free(z);
    return std.c.access(z.ptr, 0) == 0;
}

/// Default home for zhand under an explicit user home directory. Prefers
/// `~/.config/zhand`, falling back to a pre-existing `~/.freehand` only when
/// `~/.config/zhand` is not present. Otherwise returns `~/.config/zhand`.
pub fn homeForBase(a: std.mem.Allocator, user_home: []const u8) ![]u8 {
    const zhand = try std.fs.path.join(a, &.{ user_home, ".config", "zhand" });
    if (pathExists(a, zhand)) return zhand;
    errdefer a.free(zhand);
    const legacy = try std.fs.path.join(a, &.{ user_home, ".freehand" });
    if (pathExists(a, legacy)) {
        a.free(zhand);
        return legacy;
    }
    a.free(legacy);
    return zhand;
}

pub fn freehandHome(a: std.mem.Allocator) ![]u8 {
    if (test_home_override) |dir| return a.dupe(u8, dir);
    if (get("FREEHAND_HOME")) |dir| {
        if (dir.len != 0) return a.dupe(u8, dir);
    }
    return homeForBase(a, getOr("HOME", "/root"));
}
