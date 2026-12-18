//! Interactive terminal session: read a message, run a turn, render activity and the reply inline.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const env = @import("env.zig");
const core = @import("core.zig");
const fsutil = @import("fsutil.zig");
const agent_mod = @import("agent.zig");
const session = @import("session.zig");
const settings = @import("settings.zig");
const hooks = @import("hooks.zig");
const config = @import("config.zig");
const runargs = @import("runargs.zig");
const features = @import("features.zig");
const race_mod = @import("race.zig");
const permissions = @import("permissions.zig");
const tui_input = @import("tui_input.zig");

const TuiCtx = struct {
    io: Io,
    a: Allocator,
    out: *std.ArrayList(u8),
    streamed_any: bool = false,
};

fn renderTui(ctx: *anyopaque, kind: []const u8, data: J) void {
    const tc: *TuiCtx = @ptrCast(@alignCast(ctx));
    const io = tc.io;
    if (std.mem.eql(u8, kind, "stream")) {
        const ev = JS.string(data, "event") orelse return;
        if (std.mem.eql(u8, ev, "response.output_text.delta")) {
            const inner = JS.get(data, "data") orelse return;
            if (JS.string(inner, "delta")) |d| {
                Io.File.stdout().writeStreamingAll(io, d) catch {};
                tc.streamed_any = true;
            }
        } else if (std.mem.eql(u8, ev, "response.reasoning_summary_text.delta")) {
            const inner = JS.get(data, "data") orelse return;
            if (JS.string(inner, "delta")) |d| {
                Io.File.stderr().writeStreamingAll(io, d) catch {};
            }
        } else if (std.mem.eql(u8, ev, "response.output_item.done")) {
            if (tc.streamed_any) {
                Io.File.stdout().writeStreamingAll(io, "\n") catch {};
                tc.streamed_any = false;
            }
        }
    } else if (std.mem.eql(u8, kind, "tool_start")) {
        const args = JS.get(data, "args") orelse JS.obj();
        const shown = JS.string(args, "description") orelse JS.string(args, "command") orelse "";
        const line = std.fmt.allocPrint(tc.a, "● {s}\n", .{shown}) catch return;
        Io.File.stderr().writeStreamingAll(io, line) catch {};
    } else if (std.mem.eql(u8, kind, "tool_end")) {
        const result = JS.string(data, "result") orelse "";
        var last: []const u8 = result;
        const trimmed = std.mem.trimEnd(u8, result, "\n");
        if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |i| last = trimmed[i + 1 ..];
        const line = std.fmt.allocPrint(tc.a, "  {s}\n", .{last}) catch return;
        Io.File.stderr().writeStreamingAll(io, line) catch {};
    } else if (std.mem.eql(u8, kind, "retry")) {
        const line = std.fmt.allocPrint(tc.a, "  retrying: {s}\n", .{JS.string(data, "reason") orelse ""}) catch return;
        Io.File.stderr().writeStreamingAll(io, line) catch {};
    } else if (std.mem.eql(u8, kind, "transcript_edit")) {
        const line = std.fmt.allocPrint(tc.a, "  ↺ context edited ({d} -> {d} items)\n", .{ JS.intField(data, "before"), JS.intField(data, "after") }) catch return;
        Io.File.stderr().writeStreamingAll(io, line) catch {};
    } else if (std.mem.eql(u8, kind, "compaction")) {
        const line = std.fmt.allocPrint(tc.a, "  context compacted ({d} -> {d} items)\n", .{ JS.intField(data, "old_items"), JS.intField(data, "new_items") }) catch return;
        Io.File.stderr().writeStreamingAll(io, line) catch {};
    }
}

fn tuiAsk(ctx: *anyopaque, a: Allocator, ap: permissions.Approval) permissions.PromptDecision {
    const tc: *TuiCtx = @ptrCast(@alignCast(ctx));
    const prompt = std.fmt.allocPrint(a, "\nApproval required: {s} {s}\nApprove this exact call? [y/N] ", .{ ap.tool, ap.preview }) catch "Approve? [y/N] ";
    Io.File.stderr().writeStreamingAll(tc.io, prompt) catch {};
    const answer = readLine(tc.io, a) orelse return .denied;
    const t = std.mem.trim(u8, answer, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "y") or std.ascii.eqlIgnoreCase(t, "yes")) return .approved;
    return .denied;
}

fn stdoutWrite(io: Io, bytes: []const u8) void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

fn readLine(io: Io, a: Allocator) ?[]const u8 {
    const f = Io.File.stdin();
    var buf: [4096]u8 = undefined;
    var r = f.reader(io, &buf);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);
    while (true) {
        const b = r.interface.takeByte() catch |e| switch (e) {
            error.EndOfStream => break,
            else => break,
        };
        if (b == '\n') break;
        line.append(a, b) catch break;
    }
    if (line.items.len == 0) return null;
    return a.dupe(u8, std.mem.trimEnd(u8, line.items, "\r")) catch null;
}

pub fn run(io: Io, a: Allocator, args: runargs.RunArgs) i32 {
    core.installSigint();
    const cwd = std.process.currentPathAlloc(io, a) catch ".";
    var overrides = JS.obj();
    const pairs = [_]struct { []const u8, ?[]const u8 }{
        .{ "model", args.model },       .{ "reasoning_effort", args.effort }, .{ "provider", args.provider },
        .{ "api_base", args.api_base }, .{ "api_key_env", args.api_key_env },
    };
    for (pairs) |p| if (p[1]) |v| if (v.len != 0) JS.putStr(a, &overrides, p[0], v) catch {};

    var dir: ?[]const u8 = null;
    if (args.resume_id) |id| {
        if (id.len != 0) {
            dir = session.find(io, a, id) catch null;
            if (dir == null) {
                Io.File.stderr().writeStreamingAll(io, std.fmt.allocPrint(a, "No single session matches '{s}'.\n", .{id}) catch "") catch {};
                return 2;
            }
        } else if (args.cont or args.resume_id != null) {
            const list = session.forCwd(io, a, cwd, false) catch &.{};
            if (list.len > 0) dir = list[0].path;
        }
    } else if (args.cont) {
        const list = session.forCwd(io, a, cwd, false) catch &.{};
        if (list.len > 0) dir = list[0].path;
    }
    if (dir) |d0| {
        if (args.fork) {
            switch (session.fork(io, a, d0) catch |e| session.CreateResult{ .err = @errorName(e) }) {
                .ok => |copy| dir = copy,
                .err => |m| {
                    Io.File.stderr().writeStreamingAll(io, std.fmt.allocPrint(a, "cannot fork {s}: {s}\n", .{ d0, m }) catch "") catch {};
                    return 1;
                },
            }
        }
    }
    var fresh = false;
    if (dir == null) {
        const created = session.create(io, a, cwd, true, overrides, true) catch |e| session.CreateResult{ .err = @errorName(e) };
        dir = switch (created) {
            .ok => |p| p,
            .err => |m| {
                Io.File.stderr().writeStreamingAll(io, std.fmt.allocPrint(a, "{s}\n", .{m}) catch "") catch {};
                return 2;
            },
        };
        fresh = true;
    }
    const d = dir.?;
    var agent = agent_mod.Agent.init(io, a, d) catch |e| {
        Io.File.stderr().writeStreamingAll(io, std.fmt.allocPrint(a, "cannot open the session {s}: {s}\n", .{ d, @errorName(e) }) catch "") catch {};
        return 1;
    };
    agent.log_to_stderr = false;
    if (agent.start() == .err) {
        Io.File.stderr().writeStreamingAll(io, "cannot start the session.\n") catch {};
        return 1;
    }
    agent.hooks_obj = hooks.SessionHooks.attach(io, a, d, agent.cfg.text("workdir") orelse cwd);
    var tctx = TuiCtx{ .io = io, .a = a, .out = undefined };
    agent.setObserver(.{ .ctx = @ptrCast(&tctx), .cb = renderTui });
    agent.approval_prompt = .{ .ctx = @ptrCast(&tctx), .ask = tuiAsk };

    var first_message: ?[]const u8 = args.first;
    while (true) {
        var message: []const u8 = undefined;
        if (first_message) |m| {
            message = m;
            first_message = null;
        } else {
            message = tui_input.readLine(io, a, "› ") orelse {
                stdoutWrite(io, "\n");
                return 0;
            };
            const trimmed = std.mem.trim(u8, message, " \t\r\n");
            if (trimmed.len == 0) continue;
            if (std.mem.eql(u8, trimmed, "/quit") or std.mem.eql(u8, trimmed, "/exit")) return 0;
            if (std.mem.eql(u8, trimmed, "/help")) {
                for (tui_input.COMMANDS) |cmd| {
                    stdoutWrite(io, std.fmt.allocPrint(a, "  {s:<10} {s}\n", .{ cmd.name, cmd.description }) catch "");
                }
                stdoutWrite(io, "Type a message and press Enter to send it. Type / for the command menu; Tab completes, ↑↓ selects, Esc closes.\n");
                continue;
            }
            if (std.mem.eql(u8, trimmed, "/status")) {
                stdoutWrite(io, agent.statusLine());
                stdoutWrite(io, "\n");
                continue;
            }
            if (std.mem.eql(u8, trimmed, "/permissions")) {
                const diag = permissions.diagnosticsJ(io, a, agent.cfg.v, agent.permission_agent_name, agent.permission_extra);
                stdoutWrite(io, std.fmt.allocPrint(a, "{s}\n", .{JS.unicode(a, diag) catch "{}"}) catch "");
                continue;
            }
            if (std.mem.eql(u8, trimmed, "/session")) {
                stdoutWrite(io, std.fmt.allocPrint(a, "{s}\n", .{d}) catch "");
                continue;
            }
            if (std.mem.startsWith(u8, trimmed, "/model ")) {
                JS.putStr(a, &agent.cfg.v, "model", std.mem.trim(u8, trimmed[7..], " \t")) catch {};
                stdoutWrite(io, std.fmt.allocPrint(a, "model: {s}\n", .{agent.cfg.model()}) catch "");
                continue;
            }
            if (std.mem.startsWith(u8, trimmed, "/effort ")) {
                JS.putStr(a, &agent.cfg.v, "reasoning_effort", std.mem.trim(u8, trimmed[8..], " \t")) catch {};
                stdoutWrite(io, std.fmt.allocPrint(a, "effort: {s}\n", .{agent.cfg.textOr(a, "reasoning_effort", "None") catch "None"}) catch "");
                continue;
            }
            if (std.mem.startsWith(u8, trimmed, "/race")) {
                const st = settings.loadSettings(io, a);
                if (!features.enabledJ(st, .race)) {
                    stdoutWrite(io, "race is experimental and disabled; enable race_enabled or TOKENCODE_RACE=1\n");
                    continue;
                }
                const rest = std.mem.trim(u8, trimmed["/race".len..], " \t");
                if (rest.len == 0 or std.mem.eql(u8, rest, "list")) {
                    switch (race_mod.list(io, a)) {
                        .ok => |v| stdoutWrite(io, std.fmt.allocPrint(a, "{s}\n", .{JS.unicode(a, v) catch "[]"}) catch ""),
                        .err => |m| stdoutWrite(io, std.fmt.allocPrint(a, "race: {s}\n", .{m}) catch ""),
                    }
                    continue;
                }
                if (std.mem.startsWith(u8, rest, "status ")) {
                    switch (race_mod.status(io, a, std.mem.trim(u8, rest["status ".len..], " \t"))) {
                        .ok => |v| stdoutWrite(io, std.fmt.allocPrint(a, "{s}\n", .{JS.unicode(a, v) catch "{}"}) catch ""),
                        .err => |m| stdoutWrite(io, std.fmt.allocPrint(a, "race: {s}\n", .{m}) catch ""),
                    }
                    continue;
                }
                if (std.mem.startsWith(u8, rest, "cancel ")) {
                    switch (race_mod.cancel(io, a, std.mem.trim(u8, rest["cancel ".len..], " \t"))) {
                        .ok => |v| stdoutWrite(io, std.fmt.allocPrint(a, "race: {s}\n", .{JS.string(v, "status") orelse "canceled"}) catch ""),
                        .err => |m| stdoutWrite(io, std.fmt.allocPrint(a, "race: {s}\n", .{m}) catch ""),
                    }
                    continue;
                }
                if (std.mem.startsWith(u8, rest, "apply ")) {
                    var it = std.mem.tokenizeAny(u8, rest["apply ".len..], " \t");
                    const id = it.next() orelse "";
                    const confirm = it.next() orelse "";
                    if (!std.mem.eql(u8, confirm, "yes")) {
                        stdoutWrite(io, "race apply needs explicit confirmation: /race apply ID yes\n");
                        continue;
                    }
                    switch (race_mod.apply(io, a, id, true)) {
                        .ok => |v| stdoutWrite(io, std.fmt.allocPrint(a, "race applied: {s}\n", .{JS.unicode(a, v) catch "{}"}) catch ""),
                        .err => |m| stdoutWrite(io, std.fmt.allocPrint(a, "race: {s}\n", .{m}) catch ""),
                    }
                    continue;
                }
                stdoutWrite(io, "usage: /race [list|status ID|cancel ID|apply ID yes]\n");
                continue;
            }
            if (std.mem.eql(u8, trimmed, "/compact")) {
                const res = switch (agent.compactContext(true)) {
                    .ok => |yes| if (yes) "compacted\n" else "nothing to compact or compaction disabled\n",
                    .stop => "compaction stopped\n",
                };
                stdoutWrite(io, res);
                continue;
            }
            message = message;
        }
        if (fresh) {
            const trusted = (settings.trust(io, a, cwd) orelse false) == true;
            const block = session.contextBlock(io, a, cwd, trusted) catch "";
            message = std.fmt.allocPrint(a, "{s}{s}", .{ block, std.mem.trim(u8, message, " \t\r\n") }) catch message;
            fresh = false;
        }
        tctx.streamed_any = false;
        const res = agent.submit(message);
        switch (res) {
            .ok => |o| {
                const done = std.mem.eql(u8, o.status, "replied") or std.mem.eql(u8, o.status, "done");
                if (!done) {
                    stdoutWrite(io, std.fmt.allocPrint(a, "\n[{s}] {s}\n", .{ o.status, o.summary }) catch "");
                } else if (!tctx.streamed_any) {
                    stdoutWrite(io, std.fmt.allocPrint(a, "{s}\n", .{o.summary}) catch "");
                }
            },
            .stop => |st| switch (st) {
                .cancelled => {
                    stdoutWrite(io, "\n[interrupted]\n");
                    agent.interrupted();
                },
                .model => |err| {
                    const msg = agent.failureText(err);
                    Io.File.stderr().writeStreamingAll(io, std.fmt.allocPrint(a, "{s}\n", .{msg}) catch "") catch {};
                },
                .need_login => |m| {
                    Io.File.stderr().writeStreamingAll(io, std.fmt.allocPrint(a, "{s}\n", .{m}) catch "") catch {};
                },
            },
        }
    }
}
