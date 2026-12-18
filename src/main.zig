const std = @import("std");
const tokencode = @import("tokencode");

pub fn main(init: std.process.Init) !void {
    tokencode.env.current = init.minimal.environ;
    tokencode.process.init();
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(arena);
    var i: usize = 1;
    while (i < args.len) : (i += 1) try argv.append(arena, args[i]);
    const code = tokencode.cli.main(init.io, arena, argv.items);
    if (code != 0) std.process.exit(@intCast(@min(code, 255)));
}
