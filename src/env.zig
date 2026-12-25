//! Process environment access. The main function and tests set `current` once; helpers read through it.

const std = @import("std");

pub var current: std.process.Environ = .empty;
/// Test-only override for where zhand's home lives.
pub var test_home_override: ?[]const u8 = null;

pub fn get(key: []const u8) ?[]const u8 {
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
