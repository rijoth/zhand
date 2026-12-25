const std = @import("std");
const zhand = @import("zhand");

pub fn main(init: std.process.Init) !void {
    zhand.env.current = init.minimal.environ;
    const arena = init.arena.allocator();
    _ = zhand.env.loadHomeEnv(init.io, arena);
    zhand.process.init();
    const args = try init.minimal.args.toSlice(arena);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(arena);
    var i: usize = 1;
    while (i < args.len) : (i += 1) try argv.append(arena, args[i]);
    const code = zhand.cli.main(init.io, arena, argv.items);
    if (code != 0) std.process.exit(@intCast(@min(code, 255)));
}
