//! Turn-end notifications (`notify` setting): the shared `bell`/`system`/`off` vocabulary and
//! the TUI's long-turn terminal bell, matching reference `turn_end` behavior.

const std = @import("std");
const JS = @import("json.zig");
const J = JS.J;

/// A turn shorter than this is not worth interrupting the person; reference uses 30 seconds.
pub const LONG_TURN_SECONDS: f64 = 30.0;

/// `bell` is the terminal default, `system` asks the web workbench for an OS notification,
/// and `off` silences turn-end notifications everywhere.
pub const Mode = enum { bell, system, off };

/// Mirrors reference consumers: only the exact strings `off` and `system` have special meaning;
/// a missing, non-string or unknown value keeps the terminal bell.
pub fn fromSettings(settings: J) Mode {
    if (JS.string(settings, "notify")) |value| {
        if (std.mem.eql(u8, value, "off")) return .off;
        if (std.mem.eql(u8, value, "system")) return .system;
    }
    return .bell;
}

/// True when a finished turn should ring the terminal bell. In the TUI, `system` rings too
/// (the desktop/browser notification is the web workbench's job, as in reference).
pub fn turnEndBell(mode: Mode, elapsed_s: f64) bool {
    if (mode == .off) return false;
    return elapsed_s >= LONG_TURN_SECONDS;
}

/// Bytes written to the terminal when a turn ends: `\x07` for an audible bell, else nothing.
pub fn turnEndBellBytes(mode: Mode, elapsed_s: f64) []const u8 {
    return if (turnEndBell(mode, elapsed_s)) "\x07" else "";
}

const testing = std.testing;

test "notify setting values mirror reference defaults and explicit opt-outs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try testing.expectEqual(Mode.bell, fromSettings(try JS.parse(a, "{}")));
    try testing.expectEqual(Mode.bell, fromSettings(try JS.parse(a, "{\"notify\":\"bell\"}")));
    try testing.expectEqual(Mode.system, fromSettings(try JS.parse(a, "{\"notify\":\"system\"}")));
    try testing.expectEqual(Mode.off, fromSettings(try JS.parse(a, "{\"notify\":\"off\"}")));
    // Unknown or malformed values keep reference terminal-bell behavior.
    try testing.expectEqual(Mode.bell, fromSettings(try JS.parse(a, "{\"notify\":\"loud\"}")));
    try testing.expectEqual(Mode.bell, fromSettings(try JS.parse(a, "{\"notify\":false}")));
    try testing.expectEqual(Mode.bell, fromSettings(try JS.parse(a, "{\"notify\":null}")));
    try testing.expectEqual(Mode.bell, fromSettings(try JS.parse(a, "{\"notify\":3}")));
}

test "turn end bell requires a long turn and honors off" {
    try testing.expect(!turnEndBell(.bell, 0.0));
    try testing.expect(!turnEndBell(.bell, 29.999));
    try testing.expect(turnEndBell(.bell, 30.0));
    try testing.expect(turnEndBell(.bell, 3600.0));
    try testing.expect(turnEndBell(.system, 30.0));
    try testing.expect(!turnEndBell(.off, 30.0));
    try testing.expect(!turnEndBell(.off, 1e9));
    try testing.expect(!turnEndBell(.bell, std.math.nan(f64)));

    try testing.expectEqualStrings("", turnEndBellBytes(.bell, 29.9));
    try testing.expectEqualStrings("\x07", turnEndBellBytes(.bell, 30.0));
    try testing.expectEqualStrings("\x07", turnEndBellBytes(.system, 31.0));
    try testing.expectEqualStrings("", turnEndBellBytes(.off, 31.0));
}
