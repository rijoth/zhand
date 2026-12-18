//! A small argparse-like parser for the account and session subcommands.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Parsed = struct {
    positional: std.ArrayList([]const u8) = .empty,
    values: std.StringHashMapUnmanaged([]const u8) = .empty,
    flags: std.StringHashMapUnmanaged(void) = .empty,
    a: Allocator,

    pub fn value(self: Parsed, long: []const u8) ?[]const u8 {
        return self.values.get(long);
    }

    pub fn flag(self: Parsed, long: []const u8) bool {
        return self.flags.contains(long);
    }
};

pub fn usageError(prog: []const u8, message: []const u8) i32 {
    std.debug.print("tokencode {s}: error: {s}\n", .{ prog, message });
    return 2;
}

fn lookup(flag: []const u8, specs: []const []const u8) ?[]const u8 {
    for (specs) |spec| {
        var it = std.mem.splitScalar(u8, spec, '|');
        var first: ?[]const u8 = null;
        while (it.next()) |name| {
            if (first == null) first = name;
            if (std.mem.eql(u8, name, flag)) return first.?;
        }
    }
    return null;
}

/// Parses long options with optional short aliases (`"--output|-o"`). On a usage error prints and returns the exit code.
pub fn parse(a: Allocator, prog: []const u8, args: []const []const u8, valued: []const []const u8, switches: []const []const u8) !union(enum) { ok: Parsed, code: i32 } {
    var parsed = Parsed{ .a = a };
    var i: usize = 0;
    var only_positional = false;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (only_positional or arg.len == 0 or arg[0] != '-' or std.mem.eql(u8, arg, "-")) {
            try parsed.positional.append(a, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            only_positional = true;
            continue;
        }
        var flag = arg;
        var inline_val: ?[]const u8 = null;
        if (std.mem.startsWith(u8, arg, "--")) {
            if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
                flag = arg[0..eq];
                inline_val = arg[eq + 1 ..];
            }
        }
        if (lookup(flag, valued)) |long| {
            var v: []const u8 = "";
            if (inline_val) |x| {
                v = x;
            } else {
                i += 1;
                if (i >= args.len) {
                    std.debug.print("tokencode {s}: error: argument {s}: expected one argument\n", .{ prog, flag });
                    return .{ .code = 2 };
                }
                v = args[i];
            }
            try parsed.values.put(a, long, v);
        } else if (lookup(flag, switches)) |long| {
            try parsed.flags.put(a, long, {});
        } else {
            std.debug.print("tokencode {s}: error: unrecognized arguments: {s}\n", .{ prog, arg });
            return .{ .code = 2 };
        }
    }
    return .{ .ok = parsed };
}

pub fn choice(prog: []const u8, name: []const u8, value: []const u8, choices: []const []const u8) ?i32 {
    for (choices) |c| if (std.mem.eql(u8, c, value)) return null;
    std.debug.print("tokencode {s}: error: argument {s}: invalid choice: '{s}' (choose from ", .{ prog, name, value });
    for (choices, 0..) |c, i| {
        if (i > 0) std.debug.print(", ", .{});
        std.debug.print("'{s}'", .{c});
    }
    std.debug.print(")\n", .{});
    return 2;
}
