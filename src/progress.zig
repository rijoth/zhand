//! Opt-in progress communication; reminders ride existing model requests, never start their own.

const std = @import("std");
const core = @import("core.zig");

pub const PROMPT = "\n## Progress updates\nBefore your first tool call, state in one sentence what you are about to do. While working, give short updates at\nkey moments: when you find something, change direction, or hit a blocker. Brief is good; silent is not. One sentence\nper update is almost always enough. Use the person's language.\nShare useful findings, decisions and next steps, not your internal deliberation. Group related operations into one\nupdate rather than narrating each tool call. Do not invent progress or repeat an update when nothing has changed.\nBefore a lengthy operation, briefly say what you are doing and why. If work remains, include your update with the\nnext tool call in the same response: a reply without a tool call ends your turn. Finish with the result, not a promise\nto keep working.\n";
pub const REMINDER = "[harness] The user hasn't heard from you in a while. As you continue, keep them updated when there's something to tell: a finding, a change of plan, or a blocker. One short sentence is enough; don't narrate internal deliberation or invent progress. If work remains, include your update with the next tool call in the same response.";
const SILENT_RESPONSES: u32 = 5;
const SILENT_SECONDS: f64 = 60.0;
const MAX_REMINDERS: u32 = 3;

pub const Reminder = struct {
    since: f64,
    silent: u32 = 0,
    sent: u32 = 0,
    clock: ?*const fn () f64 = null,

    pub fn init() Reminder {
        return .{ .since = core.now() };
    }

    pub fn withClock(clock: *const fn () f64) Reminder {
        return .{ .since = clock(), .clock = clock };
    }

    fn now(self: *Reminder) f64 {
        return if (self.clock) |c| c() else core.now();
    }

    pub fn observe(self: *Reminder, text: []const u8) void {
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
            self.silent += 1;
        } else {
            self.since = self.now();
            self.silent = 0;
            self.sent = 0;
        }
    }

    pub fn note(self: *Reminder) ?[]const u8 {
        if (self.silent == 0 or self.sent >= MAX_REMINDERS) return null;
        if (self.silent < SILENT_RESPONSES and self.now() - self.since < SILENT_SECONDS) return null;
        self.sent += 1;
        self.silent = 0;
        self.since = self.now();
        return REMINDER;
    }
};
