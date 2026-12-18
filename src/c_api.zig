//! Optional C ABI facade over the Zig SDK. Strings returned by tokencode_call_json are allocated
//! with libc malloc and must be released with tokencode_free.

const std = @import("std");
const sdk = @import("sdk.zig");

pub export fn tokencode_abi_version() callconv(.c) u32 {
    return 1;
}

pub export fn tokencode_version() callconv(.c) [*:0]const u8 {
    return "0.1.1";
}

pub export fn tokencode_call_json(method: [*:0]const u8, params_json: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    const a = std.heap.c_allocator;
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const out = sdk.callJson(io, al, std.mem.span(method), std.mem.span(params_json)) catch return null;
    const n = out.len + 1;
    const raw = std.c.malloc(n) orelse return null;
    const dst: [*]u8 = @ptrCast(raw);
    @memcpy(dst[0..out.len], out);
    dst[out.len] = 0;
    return @ptrCast(dst);
}

pub export fn tokencode_free(ptr: ?[*:0]u8) callconv(.c) void {
    if (ptr) |p| std.c.free(@ptrCast(p));
}

test "C ABI call_json ping and free" {
    const p = "{}";
    const z_p: [*:0]const u8 = @ptrCast(p);
    const res = tokencode_call_json("ping", z_p) orelse return error.OutOfMemory;
    defer tokencode_free(@constCast(res));
    const text = std.mem.span(@as([*:0]const u8, res));
    try std.testing.expect(std.mem.indexOf(u8, text, "\"ok\":true") != null);
    try std.testing.expectEqualStrings("0.1.1", std.mem.span(tokencode_version()));
    try std.testing.expectEqual(@as(u32, 1), tokencode_abi_version());
}
