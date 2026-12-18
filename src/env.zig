//! Process environment access. The main function and tests set `current` once; helpers read through it.

const std = @import("std");

pub var current: std.process.Environ = .empty;
/// Test-only override for where FreeHand's home lives.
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

pub fn freehandHome(a: std.mem.Allocator) ![]u8 {
    if (test_home_override) |dir| return a.dupe(u8, dir);
    if (get("FREEHAND_HOME")) |dir| {
        if (dir.len != 0) return a.dupe(u8, dir);
    }
    return std.fs.path.join(a, &.{ getOr("HOME", "/root"), ".freehand" });
}
