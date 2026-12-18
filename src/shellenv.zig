//! The environment bash commands get (`shell_environment_policy`). Not a security boundary.

const std = @import("std");
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const env = @import("env.zig");

const CORE_ENV = [_][]const u8{ "HOME", "LANG", "LC_ALL", "LC_CTYPE", "LOGNAME", "PATH", "SHELL", "TERM", "TMPDIR", "USER", "TZ", "FREEHAND_HOME", "FREEHAND_SESSION" };
const DEFAULT_ENV_EXCLUDES = [_][]const u8{ "*KEY*", "*SECRET*", "*TOKEN*" };

/// Shell-style pattern match (`*`, `?`, `[...]`), case-sensitive.
pub fn fnmatch(name: []const u8, pattern: []const u8) bool {
    return matchAt(name, pattern);
}

fn matchAt(n: []const u8, p: []const u8) bool {
    if (p.len == 0) return n.len == 0;
    switch (p[0]) {
        '*' => {
            var i: usize = 0;
            while (i <= n.len) : (i += 1) {
                if (matchAt(n[i..], p[1..])) return true;
            }
            return false;
        },
        '?' => return n.len > 0 and matchAt(n[1..], p[1..]),
        '[' => {
            const close = std.mem.indexOfScalarPos(u8, p, 1, ']') orelse {
                return n.len > 0 and n[0] == '[' and matchAt(n[1..], p[1..]);
            };
            if (n.len == 0) return false;
            const ch = n[0];
            var set = p[1..close];
            var negate = false;
            if (set.len > 0 and set[0] == '!') {
                negate = true;
                set = set[1..];
            }
            var hit = false;
            var i: usize = 0;
            while (i < set.len) {
                if (i + 2 < set.len and set[i + 1] == '-') {
                    if (set[i] <= ch and ch <= set[i + 2]) hit = true;
                    i += 3;
                } else {
                    if (set[i] == ch) hit = true;
                    i += 1;
                }
            }
            if (hit == negate) return false;
            return matchAt(n[1..], p[close + 1 ..]);
        },
        else => return n.len > 0 and n[0] == p[0] and matchAt(n[1..], p[1..]),
    }
}

fn patterns(a: Allocator, v: J) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);
    if (v == .array) {
        for (v.array.items) |p| {
            if (p == .string) try out.append(a, try std.ascii.allocUpperString(a, p.string));
        }
    }
    return out.toOwnedSlice(a);
}

fn upperBuf(key: []const u8, buf: []u8) []const u8 {
    if (key.len > buf.len) return key;
    for (key, 0..) |ch, i| buf[i] = std.ascii.toUpper(ch);
    return buf[0..key.len];
}

/// Copies and filters the environment. When `policy` is null/empty, everything is inherited.
pub fn filterEnv(a: Allocator, source: *const std.process.Environ.Map, policy: J) !std.process.Environ.Map {
    if (policy != .object or policy.object.count() == 0) {
        return std.process.Environ.createMap(env.current, a);
    }
    const pol = policy.object;
    var out = std.process.Environ.Map.init(a);
    errdefer out.deinit();
    const inherit_raw = if (pol.get("inherit")) |v| (if (v == .string and v.string.len != 0) v.string else "all") else "all";
    const inherit = try std.ascii.allocLowerString(a, inherit_raw);
    defer a.free(inherit);
    const keys = source.keys();
    const vals = source.values();
    for (keys, vals) |k, v| {
        var keep = true;
        if (std.mem.eql(u8, inherit, "none")) {
            keep = false;
        } else if (std.mem.eql(u8, inherit, "core")) {
            keep = false;
            for (CORE_ENV) |c| if (std.mem.eql(u8, c, k)) {
                keep = true;
                break;
            };
        }
        if (keep) try out.put(k, v);
    }
    var excludes: std.ArrayList([]const u8) = .empty;
    defer excludes.deinit(a);
    var default_excludes = true;
    if (pol.get("ignore_default_excludes")) |v| {
        if (v == .bool and !v.bool) default_excludes = true else default_excludes = false;
    }
    if (default_excludes) {
        for (DEFAULT_ENV_EXCLUDES) |p| try excludes.append(a, p);
    }
    const extra_excludes = try patterns(a, pol.get("exclude") orelse .null);
    defer a.free(extra_excludes);
    for (extra_excludes) |p| try excludes.append(a, p);
    if (excludes.items.len != 0) {
        var filtered = std.process.Environ.Map.init(a);
        errdefer filtered.deinit();
        var buf: [512]u8 = undefined;
        for (out.keys(), out.values()) |k, v| {
            const up = upperBuf(k, &buf);
            var drop = false;
            for (excludes.items) |pat| {
                if (fnmatch(up, pat)) {
                    drop = true;
                    break;
                }
            }
            if (!drop) try filtered.put(k, v);
        }
        out.deinit();
        out = filtered;
    }
    const only = try patterns(a, pol.get("include_only") orelse .null);
    defer a.free(only);
    if (only.len != 0) {
        var filtered = std.process.Environ.Map.init(a);
        errdefer filtered.deinit();
        var buf: [512]u8 = undefined;
        for (out.keys(), out.values()) |k, v| {
            const up = upperBuf(k, &buf);
            var keep = false;
            for (only) |pat| if (fnmatch(up, pat)) {
                keep = true;
                break;
            };
            if (keep) try filtered.put(k, v);
        }
        out.deinit();
        out = filtered;
    }
    if (pol.get("set")) |setv| if (setv == .object) {
        var it = setv.object.iterator();
        while (it.next()) |e| {
            const val: []const u8 = switch (e.value_ptr.*) {
                .null => continue,
                .string => |s| s,
                .bool => |b| if (b) "True" else "False",
                else => |v| try JS.default(a, v),
            };
            try out.put(e.key_ptr.*, val);
        }
    };
    return out;
}
