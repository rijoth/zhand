//! The command line: `zhand [options] -p TASK` runs the agent headless, `zhand` alone the interactive
//! session; the first word picks a subcommand.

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
const config = @import("config.zig");
const providers = @import("providers.zig");
const hooks = @import("hooks.zig");
const trace_mod = @import("trace.zig");
const failures = @import("failures.zig");
const auth = @import("auth.zig");
const sandbox = @import("sandbox.zig");

pub const VERSION = agent_mod.VERSION;
const EFFORTS = [_][]const u8{ "low", "medium", "high", "xhigh", "max" };
pub const USAGE =
    \\usage: zhand [MESSAGE | -p TASK] [--json] [-c | --resume [SESSION]] [--fork] [--model MODEL] [--effort LEVEL]
    \\                 [--provider NAME] [--api-base URL] [--api-key-env NAME]
    \\
    \\A coding agent harness: one loop, one bash tool. Sessions live in $FREEHAND_HOME (default ~/.config/zhand, or ~/.freehand when present).
    \\
    \\  MESSAGE                without -p: the interactive session, starting with MESSAGE
    \\  -p, --print TASK       run TASK headless; activity goes to stderr, the final reply to stdout (`-p -` reads stdin)
    \\  --json                 with -p: one JSON event per line on stdout (text, tool_start, tool_end, context_edit, ...,
    \\                         then result)
    \\  -c, --continue         continue the most recent session in this directory (TASK is its next message)
    \\  --resume [SESSION]     continue a session by ID (a unique prefix); without an ID, like --continue
    \\  --fork                 with --resume or -c: go on in a copy of the session, leaving it as it was
    \\  --model MODEL          model for this session
    \\  --effort LEVEL         reasoning effort: low, medium, high, xhigh or max
    \\  --provider NAME        the model API: openai-responses (default), anthropic, openai-chat, or a built-in
    \\                         provider preset (openai, openrouter, gemini, deepseek, kimi, qwen, zai, zhipu,
    \\                         minimax, xai, groq, mistral, chatgpt, ollama, lmstudio, vllm, custom)
    \\  --api-base URL         API base URL, e.g. https://openrouter.ai/api/v1 for --provider openai-chat
    \\  --api-key-env NAME     environment variable that holds the API key
    \\  -V, --version
    \\
    \\commands (each takes --help):
    \\  login [SERVICE]        sign in with ChatGPT, or save an API key for a service
    \\  logout [SERVICE]       sign out of ChatGPT, or forget a saved API key
    \\  status                 who is signed in and what new sessions use
    \\  models                 the models the provider offers (--sync updates prices and context windows)
    \\  sessions               list, export or remove sessions
    \\  trace [SESSION]        rebuild and verify a session's call trace
    \\  stats                  tokens used and their cost at API prices
    \\  mcp                    list, add, remove and call MCP servers
    \\  skills                 the skills a session started here is told about
    \\  web                    the local web workbench
    \\  runtime                run the session in $FREEHAND_SESSION, as FreeHand's task container does
    \\
;

pub const RunArgs = @import("runargs.zig").RunArgs;

fn parseRun(a: Allocator, argv: []const []const u8) !union(enum) { ok: RunArgs, err: []const u8 } {
    var args = RunArgs{};
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const flag = argv[i];
        var name = flag;
        var inline_val: ?[]const u8 = null;
        if (std.mem.startsWith(u8, flag, "--")) {
            if (std.mem.indexOfScalar(u8, flag, '=')) |eq| {
                name = flag[0..eq];
                inline_val = flag[eq + 1 ..];
            }
        }
        const ValueErr = error{Missing};
        const value = struct {
            fn get(inl: ?[]const u8, argv_: []const []const u8, idx: *usize, nm: []const u8) ValueErr![]const u8 {
                if (inl) |v| return v;
                idx.* += 1;
                if (idx.* >= argv_.len) return error.Missing;
                _ = nm;
                return argv_[idx.*];
            }
        }.get;
        if (std.mem.eql(u8, name, "-p") or std.mem.eql(u8, name, "--print")) {
            args.task = value(inline_val, argv, &i, name) catch return .{ .err = try std.fmt.allocPrint(a, "argument {s}: expected one argument", .{name}) };
        } else if (std.mem.eql(u8, name, "--json")) {
            args.json = true;
        } else if (std.mem.eql(u8, name, "-c") or std.mem.eql(u8, name, "--continue")) {
            args.cont = true;
        } else if (std.mem.eql(u8, name, "--fork") or std.mem.eql(u8, name, "--fork-session")) {
            args.fork = true;
        } else if (std.mem.eql(u8, name, "--resume")) {
            if (inline_val) |v| {
                args.resume_id = v;
            } else if (i + 1 < argv.len and !std.mem.startsWith(u8, argv[i + 1], "-")) {
                i += 1;
                args.resume_id = argv[i];
            } else args.resume_id = "";
        } else if (std.mem.eql(u8, name, "--model")) {
            args.model = value(inline_val, argv, &i, name) catch return .{ .err = try std.fmt.allocPrint(a, "argument {s}: expected one argument", .{name}) };
        } else if (std.mem.eql(u8, name, "--effort")) {
            const v = value(inline_val, argv, &i, name) catch return .{ .err = try std.fmt.allocPrint(a, "argument {s}: expected one argument", .{name}) };
            var ok = false;
            for (EFFORTS) |e| if (std.mem.eql(u8, e, v)) {
                ok = true;
            };
            if (!ok) return .{ .err = try std.fmt.allocPrint(a, "argument --effort: invalid choice: '{s}' (choose from low, medium, high, xhigh, max)", .{v}) };
            args.effort = v;
        } else if (std.mem.eql(u8, name, "--provider")) {
            const v = value(inline_val, argv, &i, name) catch return .{ .err = try std.fmt.allocPrint(a, "argument {s}: expected one argument", .{name}) };
            if (v.len == 0 or !providers.isKnown(v)) return .{ .err = try std.fmt.allocPrint(a, "argument --provider: invalid choice: '{s}' (choose from {s})", .{ v, providers.CHOICES_HELP }) };
            args.provider = v;
        } else if (std.mem.eql(u8, name, "--api-base")) {
            args.api_base = value(inline_val, argv, &i, name) catch return .{ .err = try std.fmt.allocPrint(a, "argument {s}: expected one argument", .{name}) };
        } else if (std.mem.eql(u8, name, "--api-key-env")) {
            args.api_key_env = value(inline_val, argv, &i, name) catch return .{ .err = try std.fmt.allocPrint(a, "argument {s}: expected one argument", .{name}) };
        } else if (std.mem.startsWith(u8, name, "-")) {
            return .{ .err = try std.fmt.allocPrint(a, "unrecognized arguments: {s}", .{flag}) };
        } else {
            if (args.task != null or args.first != null) {
                return .{ .err = try std.fmt.allocPrint(a, "give the task once: after -p, or as '{s}' without -p", .{flag}) };
            }
            args.first = flag;
        }
    }
    return .{ .ok = args };
}

const ObserverCtx = struct {
    io: Io,
    a: Allocator,
    as_json: bool,
};

fn writeStdout(io: Io, bytes: []const u8) void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch {};
    Io.File.stdout().writeStreamingAll(io, "\n") catch {};
}

fn writeStderr(io: Io, bytes: []const u8) void {
    Io.File.stderr().writeStreamingAll(io, bytes) catch {};
}

fn jsonEvent(a: Allocator, kind: []const u8, data: J) !?J {
    if (std.mem.eql(u8, kind, "stream")) {
        const ev = JS.string(data, "event") orelse return null;
        const event_type: []const u8 = if (std.mem.eql(u8, ev, "response.output_text.delta"))
            "text"
        else if (std.mem.eql(u8, ev, "response.reasoning_summary_text.delta"))
            "reasoning"
        else
            return null;
        const inner = JS.get(data, "data") orelse JS.obj();
        const delta = JS.get(inner, "delta") orelse JS.str("");
        var out = JS.obj();
        JS.putStr(a, &out, "type", event_type) catch {};
        JS.put(a, &out, "delta", delta) catch {};
        return out;
    }
    if (std.mem.eql(u8, kind, "model_call")) {
        var out = JS.obj();
        JS.putStr(a, &out, "type", "model_call") catch {};
        JS.put(a, &out, "turn", JS.get(data, "turn") orelse .null) catch {};
        return out;
    }
    if (std.mem.eql(u8, kind, "tool_start")) {
        var out = JS.obj();
        JS.putStr(a, &out, "type", "tool_start") catch {};
        JS.put(a, &out, "name", JS.get(data, "name") orelse .null) catch {};
        JS.put(a, &out, "args", JS.get(data, "args") orelse .null) catch {};
        return out;
    }
    if (std.mem.eql(u8, kind, "approval_request") or std.mem.eql(u8, kind, "approval_resolved")) {
        var out = JS.obj();
        JS.putStr(a, &out, "type", kind) catch {};
        for ([_][]const u8{ "id", "session", "agent", "tool", "digest", "preview", "created_at", "expires_at", "state" }) |k| {
            if (JS.get(data, k)) |v| JS.put(a, &out, k, v) catch {};
        }
        return out;
    }
    if (std.mem.eql(u8, kind, "tool_end")) {
        var out = JS.obj();
        JS.putStr(a, &out, "type", "tool_end") catch {};
        JS.put(a, &out, "name", JS.get(data, "name") orelse .null) catch {};
        if (JS.get(data, "result")) |r| {
            if (r == .string) {
                JS.put(a, &out, "result", r) catch {};
            } else {
                JS.putStr(a, &out, "result", JS.default(a, r) catch "") catch {};
            }
        } else JS.putNull(a, &out, "result") catch {};
        return out;
    }
    const mapped: ?[]const u8 = if (std.mem.eql(u8, kind, "transcript_edit"))
        "context_edit"
    else if (std.mem.eql(u8, kind, "retry") or std.mem.eql(u8, kind, "transport_fallback") or std.mem.eql(u8, kind, "compaction_start") or std.mem.eql(u8, kind, "compaction") or std.mem.eql(u8, kind, "compaction_failed"))
        kind
    else
        null;
    if (mapped) |m| {
        var out = JS.obj();
        JS.putStr(a, &out, "type", m) catch {};
        if (data == .object) {
            var it = data.object.iterator();
            while (it.next()) |e| {
                if (std.mem.eql(u8, e.key_ptr.*, "type")) continue;
                try out.object.put(a, e.key_ptr.*, e.value_ptr.*);
            }
        }
        return out;
    }
    return null;
}

pub fn renderEvent(io: Io, kind: []const u8, data: J) void {
    if (std.mem.eql(u8, kind, "stream")) {
        const ev = JS.string(data, "event") orelse return;
        if (std.mem.eql(u8, ev, "response.output_text.delta")) {
            const inner = JS.get(data, "data") orelse return;
            if (JS.string(inner, "delta")) |d| writeStderr(io, d);
        } else if (std.mem.eql(u8, ev, "response.output_item.done")) {
            writeStderr(io, "\n");
        }
    } else if (std.mem.eql(u8, kind, "tool_start")) {
        const args = JS.get(data, "args") orelse JS.obj();
        const shown = JS.string(args, "description") orelse JS.string(args, "command") orelse "";
        writeStderr(io, std.fmt.allocPrint(std.heap.page_allocator, "\n● {s}\n", .{shown}) catch "");
    } else if (std.mem.eql(u8, kind, "tool_end")) {
        const result = JS.string(data, "result") orelse "";
        var last: []const u8 = "";
        if (std.mem.lastIndexOfScalar(u8, std.mem.trimEnd(u8, result, "\n"), '\n')) |idx| {
            last = result[idx + 1 ..];
        } else last = result;
        writeStderr(io, std.fmt.allocPrint(std.heap.page_allocator, "  {s}\n", .{last}) catch "");
    } else if (std.mem.eql(u8, kind, "transcript_edit")) {
        writeStderr(io, std.fmt.allocPrint(std.heap.page_allocator, "  ↺ context edited ({d} -> {d} items)\n", .{ JS.intField(data, "before"), JS.intField(data, "after") }) catch "");
    } else if (std.mem.eql(u8, kind, "compaction")) {
        writeStderr(io, std.fmt.allocPrint(std.heap.page_allocator, "  context compacted ({d} -> {d} items)\n", .{ JS.intField(data, "old_items"), JS.intField(data, "new_items") }) catch "");
    } else if (std.mem.eql(u8, kind, "compaction_failed")) {
        writeStderr(io, std.fmt.allocPrint(std.heap.page_allocator, "  compaction failed: {s}\n", .{JS.string(data, "error") orelse ""}) catch "");
    } else if (std.mem.eql(u8, kind, "retry")) {
        writeStderr(io, std.fmt.allocPrint(std.heap.page_allocator, "  retrying: {s} (in {s}s)\n", .{ JS.string(data, "reason") orelse "", JS.fmtG(std.heap.page_allocator, JS.numberField(data, "wait_s") orelse 0.0) catch "0" }) catch "");
    } else if (std.mem.eql(u8, kind, "approval_request")) {
        writeStderr(io, std.fmt.allocPrint(std.heap.page_allocator, "\nApproval requested for {s}: {s} (id {s})\n", .{ JS.string(data, "tool") orelse "?", JS.string(data, "preview") orelse "", JS.string(data, "id") orelse "?" }) catch "");
    } else if (std.mem.eql(u8, kind, "approval_resolved")) {
        writeStderr(io, std.fmt.allocPrint(std.heap.page_allocator, "  approval {s}: {s}\n", .{ JS.string(data, "state") orelse "?", JS.string(data, "tool") orelse "?" }) catch "");
    }
}

fn observerCallback(ctx: *anyopaque, kind: []const u8, data: J) void {
    const octx: *ObserverCtx = @ptrCast(@alignCast(ctx));
    if (octx.as_json) {
        if (jsonEvent(octx.a, kind, data) catch null) |ev| {
            const line = JS.unicode(octx.a, ev) catch return;
            writeStdout(octx.io, line);
        }
    } else {
        renderEvent(octx.io, kind, data);
    }
}

fn statusText(a: Allocator, agent: *agent_mod.Agent) []const u8 {
    const m = &agent.meta;
    const cost_known = if (JS.get(m.*, "cost_known")) |v| JS.truthy(v) else true;
    const cost = if (cost_known) std.fmt.allocPrint(a, " · ${d:.2}", .{JS.numberField(m.*, "cost_usd") orelse 0.0}) catch "" else "";
    return std.fmt.allocPrint(a, "{s} · {s} · context {s} · session in {s} out {s}{s}", .{
        agent.cfg.model(),
        agent.cfg.textOr(a, "reasoning_effort", "None") catch "None",
        kfmt(a, JS.intField(m.*, "last_context_tokens")),
        kfmt(a, JS.intField(m.*, "input_tokens")),
        kfmt(a, JS.intField(m.*, "output_tokens")),
        cost,
    }) catch "";
}

fn kfmt(a: Allocator, n: i64) []const u8 {
    if (n >= 1_000_000) return std.fmt.allocPrint(a, "{d:.1}M", .{@as(f64, @floatFromInt(n)) / 1e6}) catch "";
    if (n >= 1000) return std.fmt.allocPrint(a, "{d:.0}k", .{@as(f64, @floatFromInt(n)) / 1e3}) catch "";
    return std.fmt.allocPrint(a, "{d}", .{n}) catch "";
}

fn resultEvent(a: Allocator, status: []const u8, summary: J, d: []const u8, agent: *agent_mod.Agent) !J {
    var usage = JS.obj();
    for ([_][]const u8{ "model_calls", "tool_calls", "input_tokens", "cached_tokens", "cache_write_tokens", "output_tokens", "cost_usd" }) |k| {
        JS.put(a, &usage, k, JS.get(agent.meta, k) orelse .null) catch {};
    }
    var out = JS.obj();
    JS.putStr(a, &out, "type", "result") catch {};
    JS.putStr(a, &out, "status", status) catch {};
    JS.put(a, &out, "summary", summary) catch {};
    JS.putStr(a, &out, "session", d) catch {};
    JS.put(a, &out, "model", JS.get(agent.cfg.v, "model") orelse .null) catch {};
    JS.put(a, &out, "usage", usage) catch {};
    return out;
}

const HeadlessResult = struct { rc: i32, summary: []const u8 };

fn runHeadless(io: Io, a: Allocator, d: []const u8, as_json: bool, message: ?[]const u8, overrides: J) HeadlessResult {
    var agent = agent_mod.Agent.init(io, a, d) catch |e| {
        writeStderr(io, std.fmt.allocPrint(a, "cannot open the session {s}: {s}\n", .{ d, @errorName(e) }) catch "");
        return .{ .rc = 1, .summary = "" };
    };
    agent.log_to_stderr = false;
    const configured = fsutil.readJson(io, a, std.fs.path.join(a, &.{ d, "config.json" }) catch "") orelse .null;
    const workdir = JS.string(configured, "workdir") orelse (std.process.currentPathAlloc(io, a) catch "/");
    agent.hooks_obj = hooks.SessionHooks.attach(io, a, d, workdir);
    var octx = ObserverCtx{ .io = io, .a = a, .as_json = as_json };
    agent.setObserver(.{ .ctx = @ptrCast(&octx), .cb = observerCallback });
    if (as_json) {
        const id = std.fs.path.basename(d);
        var ev = JS.obj();
        JS.putStr(a, &ev, "type", "session") catch {};
        JS.putInt(a, &ev, "schema", 1) catch {};
        JS.putStr(a, &ev, "id", id) catch {};
        JS.putStr(a, &ev, "path", d) catch {};
        JS.putStr(a, &ev, "version", VERSION) catch {};
        JS.putBool(a, &ev, "resumed", message != null) catch {};
        writeStdout(io, JS.unicode(a, ev) catch "{}");
    }
    var rc: i32 = 0;
    var pstatus: []const u8 = "";
    var summary_j: J = .null;
    if (message == null) {
        switch (agent.run()) {
            .rc => |r| {
                rc = r;
                pstatus = JS.string(agent.meta, "status") orelse "";
                summary_j = JS.get(agent.meta, "finish_summary") orelse .null;
            },
            .stop => |st| switch (st) {
                .cancelled => {
                    writeStderr(io, "\n");
                    agent.interrupted();
                    agent.finish("interrupted", "interrupted by the user");
                    return .{ .rc = 130, .summary = "" };
                },
                .model => |err| {
                    const msg = err.display(a) catch "model error";
                    agent.crashed(msg);
                    writeStderr(io, std.fmt.allocPrint(a, "{s}\n", .{msg}) catch "");
                    return .{ .rc = 1, .summary = "" };
                },
                .need_login => |m| {
                    writeStderr(io, std.fmt.allocPrint(a, "{s}\n", .{m}) catch "");
                    return .{ .rc = 1, .summary = "" };
                },
            },
        }
    } else {
        switch (agent.start()) {
            .err => |m| {
                writeStderr(io, std.fmt.allocPrint(a, "{s}\n", .{m}) catch "");
                return .{ .rc = 2, .summary = "" };
            },
            .ok => {},
        }
        agent.cfg.update(overrides) catch {};
        if (settings.credentialsProblem(io, a, &agent.cfg)) |problem| {
            writeStderr(io, std.fmt.allocPrint(a, "{s}\n", .{problem}) catch "");
            if (as_json) {
                var ev = JS.obj();
                JS.putStr(a, &ev, "type", "result") catch {};
                JS.putStr(a, &ev, "status", "error") catch {};
                JS.putStr(a, &ev, "summary", problem) catch {};
                JS.putStr(a, &ev, "session", d) catch {};
                writeStdout(io, JS.unicode(a, ev) catch "{}");
            }
            return .{ .rc = 2, .summary = "" };
        }
        switch (agent.submit(message.?)) {
            .ok => |o| {
                pstatus = o.status;
                rc = if (std.mem.eql(u8, o.status, "error") or std.mem.eql(u8, o.status, "stopped_usage_limit")) 1 else 0;
                summary_j = JS.str(o.summary);
            },
            .stop => |st| switch (st) {
                .cancelled => {
                    writeStderr(io, "\n");
                    agent.interrupted();
                    agent.finish("interrupted", "interrupted by the user");
                    return .{ .rc = 130, .summary = "" };
                },
                .model => |err| {
                    const msg = err.display(a) catch "model error";
                    agent.crashed(msg);
                    writeStderr(io, std.fmt.allocPrint(a, "{s}\n", .{msg}) catch "");
                    return .{ .rc = 1, .summary = "" };
                },
                .need_login => |m| {
                    writeStderr(io, std.fmt.allocPrint(a, "{s}\n", .{m}) catch "");
                    return .{ .rc = 1, .summary = "" };
                },
            },
        }
    }
    if (as_json) {
        const rev = resultEvent(a, pstatus, summary_j, d, &agent) catch JS.obj();
        writeStdout(io, JS.unicode(a, rev) catch "{}");
        return .{ .rc = rc, .summary = "" };
    }
    writeStderr(io, std.fmt.allocPrint(a, "\n{s} · {s} · session {s}\n", .{ statusText(a, &agent), pstatus, d }) catch "");
    const summary_s: []const u8 = if (summary_j == .string) summary_j.string else "";
    return .{ .rc = rc, .summary = summary_s };
}

pub fn runHeadlessTask(io: Io, a: Allocator, task_in: []const u8, args: RunArgs) i32 {
    core.installSigint(io);
    var task: []const u8 = task_in;
    if (std.mem.eql(u8, std.mem.trim(u8, task, " \t\r\n"), "-")) {
        if (Io.Dir.cwd().readFileAlloc(io, "/dev/stdin", a, .limited(16 * 1024 * 1024))) |raw| {
            task = raw;
        } else |_| {
            // Fall back to reading fd 0 through the file API.
            const f = Io.File.stdin();
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(a);
            var rbuf: [4096]u8 = undefined;
            var r = f.reader(io, &rbuf);
            var tmp: [4096]u8 = undefined;
            while (true) {
                const n = r.interface.readSliceShort(&tmp) catch break;
                if (n == 0) break;
                if (buf.items.len + n > 16 * 1024 * 1024) break;
                buf.appendSlice(a, tmp[0..n]) catch break;
            }
            task = buf.toOwnedSlice(a) catch "";
        }
    }
    if (std.mem.trim(u8, task, " \t\r\n").len == 0) {
        writeStderr(io, "No task: give it after -p, or use `-p -` and write it to standard input.\n");
        return 2;
    }
    const cwd = std.process.currentPathAlloc(io, a) catch ".";
    var overrides = JS.obj();
    const pairs = [_]struct { []const u8, ?[]const u8 }{
        .{ "model", args.model },       .{ "reasoning_effort", args.effort }, .{ "provider", args.provider },
        .{ "api_base", args.api_base }, .{ "api_key_env", args.api_key_env },
    };
    for (pairs) |p| {
        if (p[1]) |v| if (v.len != 0) JS.putStr(a, &overrides, p[0], v) catch {};
    }
    var found: ?[]const u8 = null;
    if (args.resume_id) |id| {
        if (id.len != 0) {
            found = session.find(io, a, id) catch null;
            if (found == null) {
                writeStderr(io, std.fmt.allocPrint(a, "No single session matches '{s}' (see `zhand sessions list --all`).\n", .{id}) catch "");
                return 2;
            }
        } else if (args.cont or args.resume_id != null) {
            const list = session.forCwd(io, a, cwd, false) catch &.{};
            if (list.len > 0) found = list[0].path else writeStderr(io, "No earlier session in this directory; starting a new one.\n");
        }
    } else if (args.cont) {
        const list = session.forCwd(io, a, cwd, false) catch &.{};
        if (list.len > 0) found = list[0].path else writeStderr(io, "No earlier session in this directory; starting a new one.\n");
    }

    var rc: i32 = 0;
    var summary: []const u8 = "";
    if (found) |f0| {
        var f = f0;
        if (args.fork) {
            switch (session.fork(io, a, f0) catch |e| session.CreateResult{ .err = @errorName(e) }) {
                .ok => |copy| f = copy,
                .err => |m| {
                    writeStderr(io, std.fmt.allocPrint(a, "cannot fork {s}: {s}\n", .{ f0, m }) catch "");
                    return 1;
                },
            }
        }
        var bound: std.ArrayList([]const u8) = .empty;
        defer bound.deinit(a);
        for ([_][]const u8{ "provider", "api_base", "api_key_env" }) |k| {
            if (JS.get(overrides, k) != null) bound.append(a, k) catch {};
        }
        if (bound.items.len != 0) {
            var flags: std.ArrayList(u8) = .empty;
            defer flags.deinit(a);
            for (bound.items, 0..) |k, i| {
                if (i > 0) flags.appendSlice(a, ", ") catch {};
                flags.appendSlice(a, std.fmt.allocPrint(a, "--{s}", .{replaceUnderscore(a, k) catch k}) catch k) catch {};
                _ = overrides.object.orderedRemove(k);
            }
            writeStderr(io, std.fmt.allocPrint(a, "Ignored for a resumed session: {s}.\n", .{flags.items}) catch "");
        }
        const res = runHeadless(io, a, f, args.json, std.mem.trim(u8, task, " \t\r\n"), overrides);
        rc = res.rc;
        summary = res.summary;
    } else {
        const trusted = (settings.trust(io, a, cwd) orelse false) == true;
        if (!trusted) {
            const pf = session.projectFiles(io, a, cwd) catch &.{};
            const listed_project = @import("skills.zig").skills(io, a, cwd, true) catch &.{};
            const listed_mine = @import("skills.zig").skills(io, a, cwd, false) catch &.{};
            var differs = listed_project.len != listed_mine.len;
            if (!differs) {
                for (listed_project, listed_mine) |x, y| {
                    if (!std.mem.eql(u8, x.name, y.name) or !std.mem.eql(u8, x.path, y.path)) differs = true;
                }
            }
            if (pf.len != 0 or differs) writeStderr(io, std.fmt.allocPrint(a, "{s}\n", .{session.UNTRUSTED_HEADLESS}) catch "");
        }
        const created = session.create(io, a, cwd, false, overrides, true) catch |e| session.CreateResult{ .err = @errorName(e) };
        const d = switch (created) {
            .ok => |p| p,
            .err => |m| {
                writeStderr(io, std.fmt.allocPrint(a, "{s}\n", .{m}) catch "");
                return 2;
            },
        };
        const configured = fsutil.readJson(io, a, std.fs.path.join(a, &.{ d, "config.json" }) catch "") orelse JS.obj();
        const cfg = config.Config.fromJson(a, configured) catch config.Config{ .v = config.defaultConfig(a) catch JS.obj(), .a = a };
        if (settings.credentialsProblem(io, a, &cfg)) |problem| {
            fsutil.removeTree(io, d);
            const tdir = trace_mod.traceDir(a, d) catch "";
            if (tdir.len != 0) fsutil.removeTree(io, tdir);
            writeStderr(io, std.fmt.allocPrint(a, "{s}\n", .{problem}) catch "");
            if (args.json) {
                var ev = JS.obj();
                JS.putStr(a, &ev, "type", "result") catch {};
                JS.putStr(a, &ev, "status", "error") catch {};
                JS.putStr(a, &ev, "summary", problem) catch {};
                writeStdout(io, JS.unicode(a, ev) catch "{}");
            }
            return 2;
        }
        const ctx_block = session.contextBlock(io, a, cwd, trusted) catch "";
        fsutil.writeFile(io, a, std.fs.path.join(a, &.{ d, "task.md" }) catch "", std.fmt.allocPrint(a, "{s}{s}\n", .{ ctx_block, std.mem.trim(u8, task, " \t\r\n") }) catch "", null) catch |e| {
            writeStderr(io, std.fmt.allocPrint(a, "cannot write the task: {s}\n", .{@errorName(e)}) catch "");
            return 2;
        };
        const res = runHeadless(io, a, d, args.json, null, JS.obj());
        rc = res.rc;
        summary = res.summary;
    }
    if (summary.len != 0) {
        if (rc == 0) writeStdout(io, summary) else writeStderr(io, std.fmt.allocPrint(a, "{s}\n", .{summary}) catch "");
    }
    return rc;
}

fn replaceUnderscore(a: Allocator, s: []const u8) ![]u8 {
    const out = try a.dupe(u8, s);
    for (out) |*c| if (c.* == '_') {
        c.* = '-';
    };
    return out;
}

fn runtimeMode(io: Io, a: Allocator) i32 {
    core.installSigint(io);
    const root = if (env.get("FREEHAND_SESSION")) |s| (if (s.len != 0) s else "/freehand") else "/freehand";
    var agent = agent_mod.Agent.init(io, a, root) catch |e| {
        writeStderr(io, std.fmt.allocPrint(a, "cannot open the session {s}: {s}\n", .{ root, @errorName(e) }) catch "");
        return 1;
    };
    switch (agent.run()) {
        .rc => |rc| return rc,
        .stop => |st| {
            const reason = switch (st) {
                .cancelled => "KeyboardInterrupt",
                .model => |err| err.display(a) catch "Model",
                .need_login => |m| m,
            };
            agent.crashed(reason);
            return 1;
        },
    }
}

pub fn main(io: Io, a: Allocator, argv: []const []const u8) i32 {
    if (sandbox.isWrapperInvocation(argv)) return sandbox.cliEntry(io, a, argv);
    if (argv.len == 0) return runInteractive(io, a, RunArgs{});
    const first = argv[0];
    if (std.mem.eql(u8, first, "-V") or std.mem.eql(u8, first, "--version")) {
        writeStdout(io, std.fmt.allocPrint(a, "zhand {s}", .{VERSION}) catch VERSION);
        return 0;
    }
    if (std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "--help")) {
        writeStdout(io, USAGE);
        return 0;
    }
    if (std.mem.eql(u8, first, "runtime")) {
        for (argv[1..]) |arg| {
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                writeStdout(io, "usage: zhand runtime   (runs the session in $FREEHAND_SESSION, default /freehand)");
                return 0;
            }
        }
        return runtimeMode(io, a);
    }
    if (std.mem.eql(u8, first, "_turn")) return @import("commands.zig").runTurnRole(io, a, argv[1..]);
    if (std.mem.eql(u8, first, "_oneshot")) return @import("suggestions.zig").runOneshot(io, a, argv[1..]);
    if (std.mem.eql(u8, first, "_jsonrpc")) return @import("sdk.zig").runStdio(io, a);
    const settings_res = settings.readSettings(io, a) catch settings.SettingsResult{ .err = "settings cannot be read" };
    switch (settings_res) {
        .err => |msg| {
            writeStderr(io, std.fmt.allocPrint(a, "{s}\n", .{msg}) catch "");
            return 2;
        },
        .ok => {},
    }
    if (dispatchSubcommand(io, a, argv)) |code| return code;
    const parsed = parseRun(a, argv) catch |e| {
        writeStderr(io, std.fmt.allocPrint(a, "{s}\n", .{@errorName(e)}) catch "");
        return 2;
    };
    const args = switch (parsed) {
        .ok => |x| x,
        .err => |m| {
            writeStderr(io, std.fmt.allocPrint(a, "{s}\nzhand: error: {s}\n", .{ USAGE, m }) catch "");
            return 2;
        },
    };
    if (args.provider) |provider_name| {
        if (providers.preset(provider_name)) |pr| {
            if (std.mem.eql(u8, provider_name, providers.Kind.chat.name())) {
                if (args.api_base == null or args.model == null) {
                    writeStderr(io, "--provider openai-chat needs --api-base and --model (for example --api-base https://openrouter.ai/api/v1 --model <model id> --api-key-env OPENROUTER_API_KEY).\n");
                    return 2;
                }
            } else {
                var has_base = (args.api_base != null and args.api_base.?.len != 0) or pr.api_base.len != 0 or pr.kind.apiBase().len != 0;
                var has_model = (args.model != null and args.model.?.len != 0) or providers.hasDefaultModel(provider_name);
                if (!has_base or !has_model) {
                    const cur = settings.loadSettings(io, a);
                    const sp = JS.string(cur, "provider") orelse "";
                    if (std.mem.eql(u8, providers.identityName(sp), providers.identityName(provider_name))) {
                        if (!has_base) {
                            if (JS.string(cur, "api_base")) |b| if (b.len != 0) {
                                has_base = true;
                            };
                        }
                        if (!has_model) {
                            if (JS.string(cur, "model")) |m| if (m.len != 0) {
                                has_model = true;
                            };
                        }
                    }
                }
                if (!has_base and !has_model) {
                    writeStderr(io, std.fmt.allocPrint(a, "--provider {s} needs --api-base and --model (this provider has no built-in endpoint or model).\n", .{provider_name}) catch "");
                    return 2;
                }
                if (!has_base) {
                    writeStderr(io, std.fmt.allocPrint(a, "--provider {s} needs --api-base (for example --api-base https://openrouter.ai/api/v1).\n", .{provider_name}) catch "");
                    return 2;
                }
                if (!has_model) {
                    writeStderr(io, std.fmt.allocPrint(a, "--provider {s} needs --model (for example --model <model id>).\n", .{provider_name}) catch "");
                    return 2;
                }
            }
        }
    }
    if (args.task != null and args.first != null) {
        writeStderr(io, std.fmt.allocPrint(a, "{s}\nzhand: error: give the task once: after -p, or without -p\n", .{USAGE}) catch "");
        return 2;
    }
    if (args.task) |task| return runHeadlessTask(io, a, task, args);
    return runInteractive(io, a, args);
}

fn dispatchSubcommand(io: Io, a: Allocator, argv: []const []const u8) ?i32 {
    if (argv.len == 0) return null;
    const name = argv[0];
    const rest = argv[1..];
    const cmds = @import("commands.zig");
    if (std.mem.eql(u8, name, "login")) return cmds.runLogin(io, a, rest);
    if (std.mem.eql(u8, name, "logout")) return cmds.runLogout(io, a, rest);
    if (std.mem.eql(u8, name, "status")) return cmds.runStatus(io, a, rest);
    if (std.mem.eql(u8, name, "models")) return cmds.runModels(io, a, rest);
    if (std.mem.eql(u8, name, "sessions")) return cmds.runSessions(io, a, rest);
    if (std.mem.eql(u8, name, "trace")) return cmds.runTrace(io, a, rest);
    if (std.mem.eql(u8, name, "stats")) return cmds.runStats(io, a, rest);
    if (std.mem.eql(u8, name, "mcp")) return cmds.runMcp(io, a, rest);
    if (std.mem.eql(u8, name, "skills")) return @import("skills.zig").run(io, a, rest, stdoutFor(io));
    if (std.mem.eql(u8, name, "web")) return cmds.runWeb(io, a, rest);
    if (std.mem.eql(u8, name, "race")) return @import("cmd_ext.zig").runRace(io, a, rest);
    if (std.mem.eql(u8, name, "workflow")) return @import("cmd_ext.zig").runWorkflow(io, a, rest);
    if (std.mem.eql(u8, name, "agents")) return @import("cmd_ext.zig").runAgents(io, a, rest);
    if (std.mem.eql(u8, name, "permissions")) return @import("cmd_ext.zig").runPermissions(io, a, rest);
    if (std.mem.eql(u8, name, "approvals")) return @import("cmd_ext.zig").runApprovals(io, a, rest);
    if (std.mem.eql(u8, name, "sdk")) return @import("cmd_ext.zig").runSdk(io, a, rest);
    return null;
}

fn runInteractive(io: Io, a: Allocator, args: RunArgs) i32 {
    return @import("tui.zig").run(io, a, args);
}

pub const StdoutWriter = struct {
    io: Io,
    pub fn print(self: StdoutWriter, comptime fmt: []const u8, fmt_args: anytype) !void {
        var buf: [4096]u8 = undefined;
        var w = Io.File.stdout().writer(self.io, &buf);
        try w.interface.print(fmt, fmt_args);
        try w.interface.flush();
    }
    pub fn writeAll(self: StdoutWriter, bytes: []const u8) !void {
        try Io.File.stdout().writeStreamingAll(self.io, bytes);
    }
};

fn stdoutFor(io: Io) StdoutWriter {
    return .{ .io = io };
}
