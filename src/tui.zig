//! Interactive terminal session: read a message, run a turn, render activity and the reply inline.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const core = @import("core.zig");
const fsutil = @import("fsutil.zig");
const agent_mod = @import("agent.zig");
const session = @import("session.zig");
const settings = @import("settings.zig");
const notify = @import("notify.zig");
const env = @import("env.zig");
const snapshots_mod = @import("snapshots.zig");
const hooks = @import("hooks.zig");
const config = @import("config.zig");
const runargs = @import("runargs.zig");
const features = @import("features.zig");
const race_mod = @import("race.zig");
const permissions = @import("permissions.zig");
const auth = @import("auth.zig");
const connections = @import("connections.zig");
const providers = @import("providers.zig");
const models = @import("models.zig");
const commands = @import("commands.zig");
const tui_input = @import("tui_input.zig");
const tui_render = @import("tui_render.zig");
const gitutil = @import("gitutil.zig");
const export_mod = @import("export.zig");
const clipboard = @import("clipboard.zig");
const mcp_mod = @import("mcp.zig");
const skills_mod = @import("skills.zig");

const MAX_ATTACHMENTS: usize = 8;
const MAX_ATTACHMENT_FILE_BYTES: f64 = 20_000_000.0;

const ThinkingMode = enum { titles, full, off };

fn parseThinking(s: []const u8) ?ThinkingMode {
    if (std.mem.eql(u8, s, "titles")) return .titles;
    if (std.mem.eql(u8, s, "full")) return .full;
    if (std.mem.eql(u8, s, "off")) return .off;
    return null;
}

fn thinkingName(mode: ThinkingMode) []const u8 {
    return switch (mode) {
        .titles => "titles",
        .full => "full",
        .off => "off",
    };
}

/// Whether the live activity glyph pulses (`status_pulse`, default on). Both the person's
/// settings and the session config can turn it off; neither can force it on against the other.
fn statusPulseEnabled(tui_settings: J, cfg: *const config.Config) bool {
    return JS.flag(tui_settings, "status_pulse", true) and cfg.flag("status_pulse", true);
}

fn asciiGlyphsEnabled(tui_settings: J, cfg: *const config.Config) bool {
    return JS.truthy(JS.get(tui_settings, "ascii_glyphs") orelse .null) or
        JS.truthy(JS.get(tui_settings, "ascii") orelse .null) or
        cfg.flag("ascii_glyphs", false) or cfg.flag("ascii", false);
}

fn takeChars(a: Allocator, s: []const u8, limit: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len and n < limit) : (n += 1) {
        const blen = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const step = @min(blen, s.len - i);
        try out.appendSlice(a, s[i .. i + step]);
        i += step;
    }
    return out.toOwnedSlice(a);
}

const MAX_TUI_LINE_BYTES: usize = 8192;
const MAX_TUI_BLOCK_BYTES: usize = 262_144;
/// reference live tool tail: refresh while busy, read the last 16 KiB of the output file, and show
/// at most four dimmed lines below the running command.
const LIVE_OUTPUT_TAIL_BYTES: u64 = 16 * 1024;
const LIVE_TAIL_LINES: usize = 4;
const LIVE_FRAME_S: f64 = 0.08;

const Phase = enum { thinking, writing, tool };

fn fmtDuration(a: Allocator, seconds: f64) ![]u8 {
    const s: u64 = @intFromFloat(@max(seconds, 0.0));
    if (s < 60) return std.fmt.allocPrint(a, "{d}s", .{s});
    if (s < 3600) return std.fmt.allocPrint(a, "{d}m {d:0>2}s", .{ s / 60, s % 60 });
    return std.fmt.allocPrint(a, "{d}h {d:0>2}m", .{ s / 3600, (s % 3600) / 60 });
}

fn fmtCount(a: Allocator, n: usize) ![]u8 {
    const f: f64 = @floatFromInt(n);
    if (f >= 1_000_000.0) return std.fmt.allocPrint(a, "{d:.1}M", .{f / 1_000_000.0});
    if (f >= 1_000.0) return std.fmt.allocPrint(a, "{d:.1}K", .{f / 1_000.0});
    return std.fmt.allocPrint(a, "{d}", .{n});
}

fn countCodepoints(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// Status-bar values matching reference `App::footer`: context use only with a positive window and
/// last request, cost only when known, after at least one request, and at least $0.01.
fn statusFromValues(
    model: ?[]const u8,
    effort: ?[]const u8,
    context_window: ?f64,
    last_context_tokens: f64,
    cost_known: bool,
    input_tokens: f64,
    cost_usd: f64,
    auth_kind: ?[]const u8,
) tui_input.StatusInfo {
    var st = tui_input.StatusInfo{
        .model = model orelse "",
        .effort = effort orelse "",
    };
    if (context_window) |window| {
        if (window > 0 and last_context_tokens > 0) {
            st.context_level = @min(last_context_tokens / window, 1.0);
        }
    }
    if (cost_known and input_tokens > 0 and cost_usd >= 0.01) {
        st.cost_usd = cost_usd;
        st.cost_approx = std.mem.eql(u8, auth_kind orelse "", "chatgpt");
    }
    return st;
}

fn statusFromAgent(ag: *const agent_mod.Agent, fallback_workspace: []const u8) tui_input.StatusInfo {
    const cost_known = if (JS.get(ag.meta, "cost_known")) |v| JS.truthy(v) else true;
    var st = statusFromValues(
        ag.cfg.text("model"),
        ag.cfg.text("reasoning_effort"),
        ag.cfg.number("context_window"),
        JS.numberField(ag.meta, "last_context_tokens") orelse 0,
        cost_known,
        JS.numberField(ag.meta, "input_tokens") orelse 0,
        JS.numberField(ag.meta, "cost_usd") orelse 0,
        JS.string(ag.meta, "auth"),
    );
    // The configured session workdir is authoritative; child shells or tools changing directory
    // cannot move the workspace scope shown in the persistent footer.
    st.workspace = if (ag.cfg.text("workdir")) |w| (if (w.len > 0) w else fallback_workspace) else fallback_workspace;
    return st;
}

/// `/usage` summary matching reference `usage()`: model calls, comma-grouped token counts,
/// cache share and (when known and usage is positive) cost with ChatGPT's API-price marker.
fn usageText(a: Allocator, meta: J) ![]u8 {
    const calls = JS.intField(meta, "model_calls");
    const input = JS.intField(meta, "input_tokens");
    const cached = JS.intField(meta, "cached_tokens");
    const output = JS.intField(meta, "output_tokens");
    const in_s = try agent_mod.commas(a, input);
    const out_s = try agent_mod.commas(a, output);
    const cached_s = if (input > 0)
        try std.fmt.allocPrint(a, " ({d:.0}% cached)", .{100.0 * @as(f64, @floatFromInt(cached)) / @as(f64, @floatFromInt(input))})
    else
        "";
    const cost_known = if (JS.get(meta, "cost_known")) |v| JS.truthy(v) else true;
    var cost_s: []const u8 = "";
    if (cost_known and input > 0) {
        const cost = JS.numberField(meta, "cost_usd") orelse 0.0;
        cost_s = if (std.mem.eql(u8, JS.string(meta, "auth") orelse "", "chatgpt"))
            try std.fmt.allocPrint(a, " · ≈${d:.2} at API prices", .{cost})
        else
            try std.fmt.allocPrint(a, " · ${d:.2}", .{cost});
    }
    return std.fmt.allocPrint(a, "This session: {d} model call{s} · in {s}{s} · out {s}{s}", .{
        calls, if (calls == 1) "" else "s", in_s, cached_s, out_s, cost_s,
    });
}

/// Default `/export` filename uses the active session id; explicit relative paths sit beside the
/// launch folder and a leading `~` expands to the person's home.
fn exportTargetPath(a: Allocator, cwd: []const u8, session_dir: []const u8, arg: []const u8, home: []const u8) ![]u8 {
    if (arg.len == 0) {
        const name = std.fs.path.basename(session_dir);
        return std.fs.path.join(a, &.{ cwd, try std.fmt.allocPrint(a, "zhand-{s}.html", .{name}) });
    }
    var resolved: []const u8 = arg;
    if (arg[0] == '~') resolved = if (arg.len == 1) home else try std.fmt.allocPrint(a, "{s}{s}", .{ home, arg[1..] });
    if (std.fs.path.isAbsolute(resolved)) return a.dupe(u8, resolved);
    return std.fs.path.join(a, &.{ cwd, resolved });
}

fn isMarkdownExportPath(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(ext, ".md") or std.ascii.eqlIgnoreCase(ext, ".markdown");
}

fn tildePath(a: Allocator, path: []const u8, home: []const u8) ![]u8 {
    if (home.len > 0) {
        if (std.mem.eql(u8, path, home)) return a.dupe(u8, "~");
        if (std.mem.startsWith(u8, path, home) and path.len > home.len and path[home.len] == '/') {
            return std.fmt.allocPrint(a, "~{s}", .{path[home.len..]});
        }
    }
    return a.dupe(u8, path);
}

fn startupHeaderInfo(io: Io, a: Allocator, ag: *const agent_mod.Agent, cwd: []const u8) tui_render.StartupHeaderInfo {
    const workdir = ag.cfg.text("workdir") orelse cwd;
    var branch: []const u8 = "";
    var dirty: ?bool = null;
    if (gitutil.repoRoot(io, a, workdir)) |root| {
        switch (gitutil.ok(io, a, root, &.{ "branch", "--show-current" }, 4096)) {
            .ok => |raw| {
                const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                branch = if (trimmed.len > 0) trimmed else "detached";
            },
            .err => {},
        }
        dirty = gitutil.isDirty(io, a, root);
    }
    var max_tokens: ?u64 = null;
    if (ag.cfg.number("context_window")) |w| {
        if (w >= 1.0 and w <= 9_007_199_254_740_992.0) max_tokens = @intFromFloat(w);
    }
    return .{
        .version = agent_mod.VERSION,
        .workspace = workdir,
        .branch = branch,
        .dirty = dirty,
        .model = ag.cfg.text("model") orelse "",
        .max_tokens = max_tokens,
    };
}

/// Prints the inline startup header once above the scrollback conversation/composer. Metadata is
/// read from the session config (workdir/model/context window) and Git at startup; child shells
/// changing directory later do not alter it.
fn printStartupHeader(io: Io, a: Allocator, ag: *const agent_mod.Agent, cwd: []const u8, theme: tui_render.Theme) void {
    if (!tui_input.isTty()) return;
    const info = startupHeaderInfo(io, a, ag, cwd);
    const width = @max(tui_input.terminalWidth() -| 1, 20);
    const lines = tui_render.renderStartupHeader(a, width, info, theme) catch return;
    defer tui_render.freeLines(a, lines);
    for (lines) |line| {
        writeOut(io, line);
        writeOut(io, "\n");
    }
}

/// State for the composer while a turn runs. The input thread owns key handling under
/// `TuiCtx.ui_mutex`; strings use `c_allocator` so nothing allocated cross-thread touches the
/// agent/main arena except the agent's own thread-safe inbox transport.
const TurnImage = struct {
    id: usize,
    mime: []const u8,
    data: []u8,
};

const TurnInput = struct {
    alloc: Allocator = std.heap.c_allocator,
    agent: *agent_mod.Agent,
    history: *tui_input.History,
    editor: tui_input.LineEditor = .{},
    parser: tui_input.KeyParser = .{},
    menu: tui_input.Menu = .{},
    nav_at: usize = 0,
    draft: std.ArrayList(u8) = .empty,
    queued: std.ArrayList([]u8) = .empty,
    deferred: std.ArrayList([]u8) = .empty,
    flash: std.ArrayList(u8) = .empty,
    flash_until: f64 = 0,
    clipboard_images: std.ArrayList(TurnImage) = .empty,
    next_image_id: usize = 1,
    image_max_bytes: usize = 0,
    esc_at: f64 = 0,
    rewind_requested: bool = false,
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    main_thread: std.c.pthread_t,

    fn init(agent: *agent_mod.Agent, history: *tui_input.History) TurnInput {
        return .{ .agent = agent, .history = history, .nav_at = history.len(), .main_thread = std.c.pthread_self() };
    }

    fn deinit(self: *TurnInput) void {
        const ca = self.alloc;
        for (self.clipboard_images.items) |img| ca.free(img.data);
        self.clipboard_images.deinit(ca);
        for (self.queued.items) |q| ca.free(q);
        self.queued.deinit(ca);
        for (self.deferred.items) |q| ca.free(q);
        self.deferred.deinit(ca);
        self.flash.deinit(ca);
        self.draft.deinit(ca);
        self.parser.deinit();
        self.editor.deinit(ca);
    }

    fn setFlash(self: *TurnInput, text: []const u8, secs: f64) void {
        self.flash.clearRetainingCapacity();
        self.flash.appendSlice(self.alloc, text[0..@min(text.len, 512)]) catch {};
        self.flash_until = core.now() + secs;
    }

    /// Ctrl-V in the live composer: read an image into this turn's c-allocator store and insert
    /// its placeholder. Images cannot be queued into a running turn; the draft is handed back
    /// to the idle composer when the turn ends.
    fn clipboardPaste(self: *TurnInput, io: Io) void {
        if (self.image_max_bytes == 0) {
            self.setFlash("image attachments are disabled (image_max_bytes <= 0)", 2.5);
            return;
        }
        if (self.clipboard_images.items.len >= MAX_ATTACHMENTS) {
            self.setFlash("at most 8 images per message", 2.5);
            return;
        }
        switch (clipboard.readImage(io, self.alloc, self.image_max_bytes)) {
            .none => self.setFlash("No image on the clipboard", 2.5),
            .too_large => {
                var buf: [160]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "clipboard image is larger than the {d} byte limit", .{self.image_max_bytes}) catch "clipboard image is too large";
                self.setFlash(msg, 2.5);
            },
            .ok => |bytes| {
                const mime = detectImageMime(bytes) orelse {
                    self.alloc.free(bytes);
                    self.setFlash("clipboard does not hold a png, jpeg, gif or webp image", 2.5);
                    return;
                };
                const id = self.next_image_id;
                self.clipboard_images.append(self.alloc, .{ .id = id, .mime = mime, .data = bytes }) catch {
                    self.alloc.free(bytes);
                    self.setFlash("out of memory", 2.0);
                    return;
                };
                self.next_image_id += 1;
                const token = std.fmt.allocPrint(self.alloc, "[Image #{d}] ", .{id}) catch return;
                defer self.alloc.free(token);
                self.editor.insert(self.alloc, token) catch {};
                self.menu.textChanged(self.editor.beforeCursor());
            },
        }
    }

    fn activeFlash(self: *const TurnInput) ?[]const u8 {
        if (self.flash.items.len > 0 and core.now() < self.flash_until) return self.flash.items;
        return null;
    }

    fn appendQueuedLocked(self: *TurnInput, text: []const u8) bool {
        const copy = self.alloc.dupe(u8, text) catch return false;
        self.queued.append(self.alloc, copy) catch {
            self.alloc.free(copy);
            return false;
        };
        return true;
    }

    fn appendDeferredLocked(self: *TurnInput, text: []const u8) bool {
        const copy = self.alloc.dupe(u8, text) catch return false;
        self.deferred.append(self.alloc, copy) catch {
            self.alloc.free(copy);
            return false;
        };
        return true;
    }

    fn removeFirstQueuedLocked(self: *TurnInput) void {
        if (self.queued.items.len == 0) return;
        const removed = self.queued.orderedRemove(0);
        self.alloc.free(removed);
    }

    fn clearQueuedLocked(self: *TurnInput) void {
        for (self.queued.items) |q| self.alloc.free(q);
        self.queued.clearRetainingCapacity();
    }
};

const LastReasoning = struct {
    title: []u8,
    body: []u8,
    finished: bool,
};

const TuiCtx = struct {
    io: Io,
    a: Allocator,
    theme: tui_render.Theme = .{},
    /// Cycle the live activity glyph through `◇ ◈ ◆ ◈` every 250 ms; false keeps static `◇`.
    status_pulse: bool = true,
    thinking_mode: ThinkingMode = .titles,
    /// Ctrl-O collapses/expands the latest reasoning block (collapsed by default).
    reasoning_expanded: bool = false,
    last_reasoning: ?LastReasoning = null,
    cols: usize = 80,
    rows: usize = 24,
    /// True once something was committed (or a prompt is already in scrollback); gates
    /// transcript gaps and the pending preview's leading blank line.
    printed: bool = false,
    streamed_any: bool = false,
    saw_text: bool = false,
    in_reply: bool = false,

    // The assistant reply being streamed: complete lines are held in a Markdown block
    // until a blank line or closing fence (just like reference Thread::emit).
    partial: std.ArrayList(u8) = .empty,
    partial_truncated: bool = false,
    block_lines: std.ArrayList([]u8) = .empty,
    block_bytes: usize = 0,
    fence: bool = false,

    // The reasoning summary of the current model call.
    summary: std.ArrayList(u8) = .empty,
    summary_title: ?[]u8 = null,
    summary_shown: usize = 0,

    // The full-screen in-place live region at the bottom of the terminal: finished lines are
    // committed above it and the pending preview, activity and input are repainted in place.
    screen: tui_input.Screen = .{},
    live_active: bool = false,
    commit_lines: std.ArrayList([]u8) = .empty,
    phase: Phase = .thinking,
    turn_t0: f64 = 0,
    stream_chars: usize = 0,
    model: []const u8 = "",
    effort: []const u8 = "",
    /// Live agent for the status bar's context/cost values and config; null falls back to
    /// `model`/`effort` and the launch cwd.
    agent: ?*agent_mod.Agent = null,
    /// Launch cwd used when a session config has no explicit `workdir`.
    cwd: []const u8 = "",
    /// Guards the live region and turn composer between the agent thread and the input thread.
    ui_mutex: Io.Mutex = .init,
    turn_input: ?*TurnInput = null,
    /// Terminal window focus (CSI ? 1004); the idle composer dims while the window is unfocused.
    terminal_focused: bool = true,
    /// Status snapshot used by the live painter; refreshed on the agent thread so the input
    /// thread never reads agent-owned config/meta concurrently.
    live_status: tui_input.StatusInfo = .{},
    tool_name: ?[]u8 = null,
    tool_label: ?[]u8 = null,
    tool_started: f64 = 0,
    /// Spacing state for the transcript: no leading/trailing/doubled blank lines.
    last_line_blank: bool = true,
    /// While a bash tool runs: the output file holding live stdout/stderr and the exact
    /// "$ command\n" header written by the agent so the tail can hide it.
    tool_output_path: ?[]u8 = null,
    tool_output_prefix: ?[]u8 = null,
    /// The last tool's header and full sanitized output, for ctrl+o.
    last_output_head: ?[]u8 = null,
    last_output_body: ?[]u8 = null,
    last_output_is_bash: bool = false,

    fn init(io: Io, a: Allocator) TuiCtx {
        return .{ .io = io, .a = a };
    }

    fn deinit(self: *TuiCtx) void {
        if (self.live_active) self.screen.clear(self.io);
        self.discardDrafts();
        self.freeCommits();
        self.clearTool();
        self.clearLastReasoning();
        if (self.last_output_head) |h| self.a.free(h);
        if (self.last_output_body) |b| self.a.free(b);
        self.commit_lines.deinit(std.heap.c_allocator);
        self.partial.deinit(self.a);
        self.summary.deinit(self.a);
        self.block_lines.deinit(self.a);
    }

    fn clearBlockLines(self: *TuiCtx) void {
        for (self.block_lines.items) |line| self.a.free(line);
        self.block_lines.clearRetainingCapacity();
        self.block_bytes = 0;
    }

    fn clearSummary(self: *TuiCtx) void {
        if (self.summary_title) |t| {
            self.a.free(t);
            self.summary_title = null;
        }
        self.summary.clearRetainingCapacity();
        self.summary_shown = 0;
    }

    fn clearLastReasoning(self: *TuiCtx) void {
        if (self.last_reasoning) |lr| {
            self.a.free(lr.title);
            self.a.free(lr.body);
            self.last_reasoning = null;
        }
    }

    fn storeLastReasoning(self: *TuiCtx, title: []const u8, body: []const u8, finished: bool) void {
        self.clearLastReasoning();
        const title_copy = self.a.dupe(u8, title) catch return;
        const body_copy = self.a.dupe(u8, body) catch {
            self.a.free(title_copy);
            return;
        };
        self.last_reasoning = .{ .title = title_copy, .body = body_copy, .finished = finished };
    }

    /// Ctrl-O: toggle the latest reasoning block. Returns false when there is nothing to
    /// toggle (mode off/full, or no reasoning received yet) so callers can expand tool output.
    fn toggleReasoning(self: *TuiCtx) bool {
        if (self.thinking_mode != .titles) return false;
        const streaming = self.summary.items.len > 0 or self.summary_title != null;
        if (!streaming and self.last_reasoning == null) return false;
        self.reasoning_expanded = !self.reasoning_expanded;
        return true;
    }

    fn thoughtView(self: *const TuiCtx) ?tui_input.ThoughtView {
        if (self.thinking_mode != .titles or !self.reasoning_expanded) return null;
        const lr = self.last_reasoning orelse return null;
        return .{ .title = lr.title, .body = lr.body, .finished = lr.finished };
    }

    /// Live reasoning block shown above the pending reply/activity while streaming or while the
    /// person has Ctrl-O expanded the latest block.
    fn liveReasoningLines(self: *TuiCtx, ar: Allocator, cols: usize) ![]const []const u8 {
        if (self.thinking_mode == .off) return &.{};
        const streaming = self.summary.items.len > 0 or self.summary_title != null;
        var title: []const u8 = "";
        var body: []const u8 = "";
        var finished = false;
        if (streaming) {
            title = self.summary_title orelse "Thinking";
            body = if (self.summary_title != null and self.summary_shown <= self.summary.items.len)
                self.summary.items[self.summary_shown..]
            else
                self.summary.items;
        } else {
            if (self.thinking_mode != .titles or !self.reasoning_expanded) return &.{};
            const lr = self.last_reasoning orelse return &.{};
            title = lr.title;
            body = lr.body;
            finished = lr.finished;
        }
        const expanded = self.thinking_mode == .full or self.reasoning_expanded;
        const hint: []const u8 = if (self.thinking_mode == .full)
            ""
        else if (expanded)
            "ctrl+o to collapse"
        else
            "ctrl+o to expand";
        return try tui_render.renderThinkingLines(ar, title, body, expanded, finished, hint, cols, self.theme, MAX_TUI_BLOCK_BYTES);
    }

    fn clearTool(self: *TuiCtx) void {
        if (self.tool_name) |t| {
            self.a.free(t);
            self.tool_name = null;
        }
        if (self.tool_label) |t| {
            self.a.free(t);
            self.tool_label = null;
        }
        if (self.tool_output_path) |path| {
            self.a.free(path);
            self.tool_output_path = null;
        }
        if (self.tool_output_prefix) |prefix| {
            self.a.free(prefix);
            self.tool_output_prefix = null;
        }
    }

    /// Clears the terminal (including scrollback) and resets transcript state so switching
    /// sessions via `/new` or `/resume` starts from a clean screen before replaying history.
    fn resetForSessionSwitch(self: *TuiCtx) void {
        if (tui_input.isTty()) writeOut(self.io, "\x1b[2J\x1b[3J\x1b[H");
        self.screen = .{};
        self.live_active = false;
        self.discardDrafts();
        self.clearLastReasoning();
        self.reasoning_expanded = false;
        self.clearTool();
        self.freeCommits();
        if (self.last_output_head) |h| {
            self.a.free(h);
            self.last_output_head = null;
        }
        if (self.last_output_body) |b| {
            self.a.free(b);
            self.last_output_body = null;
        }
        self.in_reply = false;
        self.printed = false;
        self.last_line_blank = true;
        self.streamed_any = false;
        self.saw_text = false;
        self.phase = .thinking;
        self.stream_chars = 0;
        self.summary_shown = 0;
    }

    fn freeCommits(self: *TuiCtx) void {
        const ca = std.heap.c_allocator;
        for (self.commit_lines.items) |line| ca.free(line);
        self.commit_lines.clearRetainingCapacity();
    }

    fn expandedBlockLines(self: *TuiCtx, ar: Allocator) ![][]const u8 {
        const head = self.last_output_head orelse return &.{};
        const full = self.last_output_body orelse "";
        var body: []const u8 = full;
        var status: tui_render.ToolStatus = .ok;
        var exit_code: ?i32 = null;
        if (self.last_output_is_bash) {
            const parts = tui_render.parseBashResult(full);
            body = parts.body;
            status = parts.status;
            exit_code = parts.exit_code;
        }
        const result_lines = try tui_render.renderToolResultLines(ar, body, status, exit_code, @max(self.cols, 20), self.theme, MAX_TUI_BLOCK_BYTES, true);
        var lines: std.ArrayList([]const u8) = .empty;
        try lines.append(ar, head);
        for (result_lines) |line| try lines.append(ar, line);
        return lines.toOwnedSlice(ar);
    }

    /// ctrl+o: reprint the last tool's header and full bounded output as one block.
    fn expandLast(self: *TuiCtx) void {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena_state.deinit();
        const ar = arena_state.allocator();
        const cols = @max(tui_input.terminalWidth(), 20);
        self.cols = cols;
        const lines = self.expandedBlockLines(ar) catch return;
        self.emitBlockAnsi(true, lines);
    }

    /// ctrl+o while the live region is active: queue the full output above the live area and
    /// let the repaint commit it into native scrollback (safe from the input thread under lock).
    fn expandLastLocked(self: *TuiCtx) void {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena_state.deinit();
        const ar = arena_state.allocator();
        const lines = self.expandedBlockLines(ar) catch return;
        self.emitBlockAnsi(true, lines);
    }

    fn queueCommitLine(self: *TuiCtx, line: []const u8) void {
        const ca = std.heap.c_allocator;
        const copy = ca.dupe(u8, line) catch return;
        self.commit_lines.append(ca, copy) catch ca.free(copy);
    }

    fn lockUi(self: *TuiCtx) void {
        self.ui_mutex.lock(self.io) catch {};
    }

    fn unlockUi(self: *TuiCtx) void {
        self.ui_mutex.unlock(self.io);
    }

    fn refreshLiveStatus(self: *TuiCtx) void {
        if (self.agent) |ag| self.live_status = statusFromAgent(ag, self.cwd);
    }

    /// reference `turn_end` re-reads the `notify` setting each turn and rings the terminal bell
    /// for a turn that took at least 30 seconds unless notifications are `off`.
    fn turnEndBellBytes(self: *const TuiCtx) []const u8 {
        const elapsed = @max(core.now() - self.turn_t0, 0.0);
        const mode = notify.fromSettings(settings.loadSettings(self.io, self.a));
        return notify.turnEndBellBytes(mode, elapsed);
    }

    fn ringTurnEndBell(self: *const TuiCtx) void {
        const bell = self.turnEndBellBytes();
        if (bell.len > 0) writeOut(self.io, bell);
    }

    /// Commits a muted system notice (`· text`) as one transcript block.
    fn commitNotice(self: *TuiCtx, text: []const u8) void {
        const ca = std.heap.c_allocator;
        const line = tui_render.renderNoticeLine(ca, text, self.theme) catch return;
        defer ca.free(line);
        const one = [_][]const u8{line};
        self.emitBlockAnsi(false, &one);
    }

    fn emitMarkedBlock(self: *TuiCtx, mark: []const u8, text: []const u8, mark_style: tui_render.Style, text_style: tui_render.Style) void {
        const cols = if (self.cols >= 20) self.cols else @max(tui_input.terminalWidth(), 20);
        const lines = tui_render.renderTurnStatusLines(self.a, mark, text, mark_style, text_style, cols, self.theme, MAX_TUI_BLOCK_BYTES) catch return;
        defer tui_render.freeLines(self.a, lines);
        if (lines.len == 0) return;
        self.emitBlockAnsi(true, lines);
        self.in_reply = false;
        self.clearTool();
    }

    /// Turn-end closure matching reference `App::turn_end`: success elapsed, interrupted, the
    /// context-full recovery hint, or an error status and summary.
    fn emitTurnEndStatus(self: *TuiCtx, status: []const u8, summary: []const u8, elapsed: f64) void {
        const dim = tui_render.Style{ .fg = .{ .role = .dim } };
        const ok = tui_render.Style{ .fg = .{ .role = .ok } };
        const err = tui_render.Style{ .fg = .{ .role = .err } };
        if (std.mem.eql(u8, status, "replied") or std.mem.eql(u8, status, "done")) {
            const dur = fmtDuration(self.a, elapsed) catch "0s";
            defer self.a.free(dur);
            const text = std.fmt.allocPrint(self.a, "Worked for {s}", .{dur}) catch return;
            defer self.a.free(text);
            self.emitMarkedBlock("✓", text, ok, dim);
        } else if (std.mem.eql(u8, status, "interrupted")) {
            self.emitMarkedBlock("■", "Interrupted · tell the model what to do instead", err, dim);
        } else if (std.mem.eql(u8, status, "context_full")) {
            const text = std.fmt.allocPrint(self.a, "The conversation no longer fits: {s}. /context opens the transcript so you can cut it down, /new starts a fresh session, /model can switch to a model with a larger window.", .{summary}) catch return;
            defer self.a.free(text);
            self.emitMarkedBlock("✗", text, err, err);
        } else {
            const text = if (summary.len == 0)
                self.a.dupe(u8, status) catch return
            else
                std.fmt.allocPrint(self.a, "{s}: {s}", .{ status, summary }) catch return;
            defer self.a.free(text);
            self.emitMarkedBlock("✗", text, err, err);
        }
    }

    /// Warn when the last request filled at least 85% of the configured context window.
    fn emitContextWarning(self: *TuiCtx) void {
        const ag = self.agent orelse return;
        const window = ag.cfg.number("context_window") orelse return;
        if (!(window > 0)) return;
        const used = JS.numberField(ag.meta, "last_context_tokens") orelse return;
        if (used < 0.85 * window) return;
        const pct = 100.0 * used / window;
        const text = std.fmt.allocPrint(self.a, "The context is {d:.0}% full. The model sees this too and can trim its transcript; /context lets you do it.", .{pct}) catch return;
        defer self.a.free(text);
        const cols = if (self.cols >= 20) self.cols else @max(tui_input.terminalWidth(), 20);
        const lines = tui_render.renderNoticeLines(self.a, text, .{ .fg = .{ .role = .warn } }, cols, self.theme, MAX_TUI_BLOCK_BYTES) catch return;
        defer tui_render.freeLines(self.a, lines);
        if (lines.len > 0) self.emitBlockAnsi(true, lines);
    }

    fn emitTurnEnd(self: *TuiCtx, status: []const u8, summary: []const u8, elapsed: f64) void {
        self.emitTurnEndStatus(status, summary, elapsed);
        if (!std.mem.eql(u8, status, "context_full")) self.emitContextWarning();
    }

    fn discardDrafts(self: *TuiCtx) void {
        self.partial.clearRetainingCapacity();
        self.partial_truncated = false;
        self.clearBlockLines();
        self.fence = false;
        self.clearSummary();
    }

    fn beginTurn(self: *TuiCtx, model: []const u8, effort: []const u8) void {
        self.lockUi();
        defer self.unlockUi();
        self.discardDrafts();
        self.clearLastReasoning();
        self.freeCommits();
        self.streamed_any = false;
        self.saw_text = false;
        self.in_reply = false;
        self.printed = true;
        self.last_line_blank = false;
        self.model = model;
        self.effort = effort;
        self.phase = .thinking;
        self.turn_t0 = core.now();
        self.stream_chars = 0;
        self.clearTool();
        self.live_active = tui_input.isTty();
        // The plain (non-TTY) prompt is written without a trailing newline; start the turn's
        // committed blocks on their own row.
        if (!self.live_active) writeOut(self.io, "\n");
        self.refreshLiveStatus();
        self.paintLiveLocked();
    }

    fn blankCommitLine(line: []const u8) bool {
        return std.mem.trim(u8, line, " \t\r\n").len == 0;
    }

    /// Low-level line writer (spacing policy is applied by `emitBlockAnsi`).
    fn emitRawCommitLine(self: *TuiCtx, to_stdout: bool, prefix: []const u8, line: []const u8) void {
        if (!self.live_active) {
            if (to_stdout) {
                writeOut(self.io, prefix);
                writeOut(self.io, line);
                writeOut(self.io, "\n");
            } else {
                writeErr(self.io, prefix);
                writeErr(self.io, line);
                writeErr(self.io, "\n");
            }
            return;
        }
        const ca = std.heap.c_allocator;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(ca);
        buf.appendSlice(ca, prefix) catch return;
        buf.appendSlice(ca, line) catch return;
        self.queueCommitLine(buf.items);
    }

    fn beginBlock(self: *TuiCtx, to_stdout: bool) void {
        if (!self.printed or self.last_line_blank) return;
        self.emitRawCommitLine(to_stdout, "", "");
        self.last_line_blank = true;
    }

    /// Emits one complete transcript block with exactly one blank line before it (unless it
    /// is the first output), no leading/trailing blank lines, and no consecutive blanks.
    fn emitBlockAnsi(self: *TuiCtx, to_stdout: bool, lines: []const []const u8) void {
        var first: usize = 0;
        while (first < lines.len and blankCommitLine(lines[first])) : (first += 1) {}
        if (first == lines.len) return;
        var last = lines.len;
        while (last > first and blankCommitLine(lines[last - 1])) : (last -= 1) {}
        self.beginBlock(to_stdout);
        var prev_blank = false;
        for (lines[first..last]) |line| {
            const blank = blankCommitLine(line);
            if (blank and prev_blank) continue;
            self.emitRawCommitLine(to_stdout, "", line);
            self.printed = true;
            self.last_line_blank = blank;
            prev_blank = blank;
        }
        self.last_line_blank = false;
    }

    fn pushBlockLine(self: *TuiCtx, line: []const u8) void {
        const clipped = line[0..@min(line.len, MAX_TUI_LINE_BYTES)];
        if (self.block_lines.items.len >= 2048 or self.block_bytes + clipped.len > MAX_TUI_BLOCK_BYTES) {
            self.flushAssistantBlock();
        }
        const copy = self.a.dupe(u8, clipped) catch return;
        self.block_lines.append(self.a, copy) catch {
            self.a.free(copy);
            return;
        };
        self.block_bytes += clipped.len;
    }

    fn emitAssistantLine(self: *TuiCtx, line_in: []const u8, truncated: bool) void {
        var owned: ?[]u8 = null;
        defer if (owned) |o| self.a.free(o);
        var line = std.mem.trimEnd(u8, line_in, "\r");
        if (truncated) {
            if (std.fmt.allocPrint(self.a, "{s} …", .{line})) |with_mark| {
                owned = with_mark;
                line = with_mark;
            } else |_| {}
        }
        const stripped = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, stripped, "```") or std.mem.startsWith(u8, stripped, "~~~")) {
            self.pushBlockLine(line);
            self.fence = !self.fence;
            if (!self.fence) self.flushAssistantBlock();
        } else if (self.fence) {
            self.pushBlockLine(line);
        } else if (stripped.len == 0) {
            self.flushAssistantBlock();
        } else {
            self.pushBlockLine(line);
        }
    }

    fn flushAssistantBlock(self: *TuiCtx) void {
        if (self.block_lines.items.len == 0) return;
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(self.a);
        for (self.block_lines.items, 0..) |line, i| {
            if (i > 0) source.append(self.a, '\n') catch {};
            source.appendSlice(self.a, line) catch {};
        }
        self.clearBlockLines();
        if (std.mem.trim(u8, source.items, " \t\r\n").len == 0) return;
        const cols = if (self.cols >= 20) self.cols else @max(tui_input.terminalWidth(), 20);
        const lines = tui_render.renderAssistantBlockLines(self.a, source.items, cols, self.theme, MAX_TUI_BLOCK_BYTES) catch return;
        defer tui_render.freeLines(self.a, lines);
        if (lines.len == 0) return;
        self.emitBlockAnsi(true, lines);
        self.in_reply = true;
        self.streamed_any = true;
    }

    fn writeAssistantDelta(self: *TuiCtx, delta: []const u8) void {
        self.saw_text = true;
        for (delta) |b| {
            if (b == '\n') {
                self.emitAssistantLine(self.partial.items, self.partial_truncated);
                self.partial.clearRetainingCapacity();
                self.partial_truncated = false;
                continue;
            }
            if (self.partial.items.len < MAX_TUI_LINE_BYTES) {
                self.partial.append(self.a, b) catch break;
            } else {
                self.partial_truncated = true;
            }
        }
    }

    fn closeAssistantLine(self: *TuiCtx) void {
        if (self.partial.items.len > 0 or self.partial_truncated) {
            self.emitAssistantLine(self.partial.items, self.partial_truncated);
            self.partial.clearRetainingCapacity();
            self.partial_truncated = false;
        }
        self.flushAssistantBlock();
    }

    fn outputWholeReply(self: *TuiCtx, text: []const u8) void {
        self.lockUi();
        defer self.unlockUi();
        self.outputWholeReplyLocked(text);
    }

    fn outputWholeReplyLocked(self: *TuiCtx, text: []const u8) void {
        self.writeAssistantDelta(text);
        self.closeAssistantLine();
    }

    /// Commits a delivered queued message as a `> text` user block, closing any open reply.
    fn commitUserBlockLocked(self: *TuiCtx, text: []const u8) void {
        self.closeAssistantLine();
        self.in_reply = false;
        const cols = if (self.cols >= 20) self.cols else @max(tui_input.terminalWidth(), 20);
        const lines = tui_render.renderUserBlockLines(self.a, "> ", text, cols, MAX_TUI_BLOCK_BYTES) catch return;
        defer tui_render.freeLines(self.a, lines);
        if (lines.len == 0) return;
        self.emitBlockAnsi(true, lines);
    }

    fn findTitle(self: *TuiCtx, last: bool) void {
        if (self.summary_title != null) return;
        const full = self.summary.items;
        var off: usize = 0;
        while (off < full.len and (full[off] == ' ' or full[off] == '\t' or full[off] == '\r' or full[off] == '\n')) off += 1;
        const s = full[off..];
        if (s.len >= 2 and s[0] == '*' and s[1] == '*') {
            if (std.mem.indexOfPos(u8, s, 2, "**")) |end| {
                const title = std.mem.trim(u8, s[2..end], " \t\r\n");
                self.summary_title = self.a.dupe(u8, title) catch null;
                self.summary_shown = off + end + 2;
                return;
            }
        }
        if (!last or std.mem.trim(u8, s, " \t\r\n").len == 0) return;
        var pos: usize = 0;
        var first_line: []const u8 = "";
        while (pos < s.len) {
            const line_end = std.mem.indexOfScalarPos(u8, s, pos, '\n') orelse s.len;
            const line = s[pos..line_end];
            if (std.mem.trim(u8, line, " \t\r").len > 0) {
                first_line = line;
                break;
            }
            pos = line_end + 1;
        }
        if (first_line.len == 0) return;
        self.summary_title = takeChars(self.a, first_line, 100) catch null;
        self.summary_shown = off + pos + first_line.len;
    }

    fn settleThinking(self: *TuiCtx, finished: bool) void {
        self.findTitle(true);
        const title = self.summary_title orelse {
            self.summary.clearRetainingCapacity();
            self.summary_shown = 0;
            return;
        };
        self.summary_title = null;
        defer self.a.free(title);
        defer {
            self.summary.clearRetainingCapacity();
            self.summary_shown = 0;
        }
        const body_raw: []const u8 = if (self.summary_shown <= self.summary.items.len) self.summary.items[self.summary_shown..] else "";
        const body = std.mem.trim(u8, body_raw, " \t\r\n");
        const title_trim = std.mem.trim(u8, title, " \t\r\n");
        if (title_trim.len == 0) return;
        if (self.thinking_mode == .off) return;
        self.storeLastReasoning(title_trim, body, finished);
        // `full` commits the expanded body permanently; the default `titles` mode commits a
        // collapsed block whose body is toggled by Ctrl-O in the repaintable viewer.
        const expanded = self.thinking_mode == .full;
        const hint: []const u8 = if (expanded) "" else "ctrl+o to expand";
        const cols = if (self.cols >= 20) self.cols else @max(tui_input.terminalWidth(), 20);
        if (tui_render.renderThinkingLines(self.a, title_trim, body, expanded, finished, hint, cols, self.theme, MAX_TUI_BLOCK_BYTES)) |lines| {
            defer tui_render.freeAnsiLines(self.a, lines);
            if (lines.len > 0) self.emitBlockAnsi(false, lines);
        } else |_| {}
    }

    /// The short label for the live activity line: reference Thread::doing shows the current
    /// reasoning title while it streams, then falls back to the phase name.
    fn doingText(self: *TuiCtx, ar: Allocator) ![]const u8 {
        if (core.requested()) return "Stopping";
        return switch (self.phase) {
            .thinking => blk: {
                if (self.summary_title) |raw| {
                    const scanned = raw[0..@min(raw.len, 4096)];
                    const clean = tui_render.oneLine(ar, scanned, 4096) catch break :blk "Thinking";
                    const trimmed = std.mem.trim(u8, clean, " \t\r\n");
                    if (trimmed.len > 0) break :blk trimmed;
                }
                break :blk "Thinking";
            },
            .writing => "Writing",
            .tool => "Running",
        };
    }

    fn flushAll(self: *TuiCtx) void {
        self.lockUi();
        defer self.unlockUi();
        self.flushAllLocked();
    }

    fn flushAllLocked(self: *TuiCtx) void {
        self.settleThinking(true);
        self.closeAssistantLine();
    }

    fn buildActivity(self: *TuiCtx, ar: Allocator, w: usize) ![]const u8 {
        const secs = @max(core.now() - self.turn_t0, 0.0);
        const dur = try fmtDuration(ar, secs);
        const tokens: usize = if (self.stream_chars > 0) @intFromFloat(@round(@as(f64, @floatFromInt(self.stream_chars)) / 4.0)) else 0;
        var tail_buf: std.ArrayList(u8) = .empty;
        try tail_buf.appendSlice(ar, dur);
        if (tokens > 0) {
            const ks = try fmtCount(ar, tokens);
            try tail_buf.appendSlice(ar, " · ↓ ");
            try tail_buf.appendSlice(ar, ks);
            try tail_buf.appendSlice(ar, " tokens");
        }
        if (!core.requested()) try tail_buf.appendSlice(ar, " · ctrl-c interrupts");
        const total = @max(w, 20) -| tui_render.RIGHT_MARGIN_CELLS;
        const min_doing: usize = 12;
        const tail_cap = total -| tui_render.GUTTER_CELLS -| 2 -| min_doing;
        const tail = try tui_render.truncateCells(ar, tail_buf.items, tail_cap, true);
        const tail_w = tui_render.displayWidth(tail);
        const doing0 = try self.doingText(ar);
        const doing_full = try std.fmt.allocPrint(ar, "{s}…", .{doing0});
        const allowed = @max(total -| tui_render.GUTTER_CELLS -| (if (tail_w > 0) tail_w + 2 else 0), 1);
        const doing = try tui_render.truncateCells(ar, doing_full, allowed, true);
        var out: std.ArrayList(u8) = .empty;
        const mark = tui_render.statusGlyph(secs, self.status_pulse, self.theme);
        try tui_render.appendStyled(ar, &out, mark, tui_render.toolStatusStyle(.running), self.theme);
        try tui_render.appendStyled(ar, &out, " ", .{}, self.theme);
        try tui_render.appendStyled(ar, &out, doing, .{}, self.theme);
        if (tail_w > 0) {
            try tui_render.appendStyled(ar, &out, "  ", .{}, self.theme);
            try tui_render.appendStyled(ar, &out, tail, .{ .fg = .{ .role = .dim } }, self.theme);
        }
        return out.items;
    }

    fn buildToolLine(self: *TuiCtx, ar: Allocator, w: usize) !?[]const u8 {
        if (self.phase != .tool) return null;
        const label = self.tool_label orelse return null;
        const name = self.tool_name orelse "tool";
        const secs = @max(core.now() - self.tool_started, 0.0);
        const duration = try fmtDuration(ar, secs);
        return try tui_render.renderToolHeader(ar, name, label, .running, w, self.theme, duration);
    }

    fn paintLive(self: *TuiCtx) void {
        self.lockUi();
        defer self.unlockUi();
        self.paintLiveLocked();
    }

    fn paintLiveLocked(self: *TuiCtx) void {
        if (!self.live_active) return;
        var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena_state.deinit();
        self.paintLiveArena(arena_state.allocator());
    }

    fn appendQueuedLines(self: *TuiCtx, ar: Allocator, w: usize, busy: *std.ArrayList([]const u8)) void {
        const ti = self.turn_input orelse return;
        const count = ti.queued.items.len;
        if (count == 0) return;
        const accent = tui_render.Style{ .fg = .{ .role = .accent } };
        const dim = tui_render.Style{ .fg = .{ .role = .dim } };
        for (ti.queued.items, 0..) |text, n| {
            const line_end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
            const first = std.mem.trimEnd(u8, text[0..line_end], "\r");
            const clean = tui_render.oneLine(ar, first, 4096) catch continue;
            var note: []const u8 = " · at the next step";
            if (n + 1 == count and tui_render.displayWidth(clean) + note.len + 26 <= w) {
                note = " · at the next step · ↑ takes it back";
            }
            const note_w = tui_render.displayWidth(note);
            const avail = @max(w -| 5 -| note_w, 4);
            const fitted = tui_render.truncateCells(ar, clean, avail, true) catch clean;
            var out: std.ArrayList(u8) = .empty;
            tui_render.appendStyled(ar, &out, "   ↳ ", accent, self.theme) catch continue;
            tui_render.appendStyled(ar, &out, fitted, .{}, self.theme) catch continue;
            tui_render.appendStyled(ar, &out, note, dim, self.theme) catch continue;
            busy.append(ar, out.items) catch {};
        }
    }

    /// reference `Thread::live_tail`: read the running bash command's output file (bounded to its
    /// last 16 KiB), hide the agent's "$ command\n" header, and add up to four sanitized,
    /// dimmed lines below the active `$` line. Nothing is written to scrollback.
    fn appendToolTail(self: *TuiCtx, ar: Allocator, w: usize, busy: *std.ArrayList([]const u8)) void {
        if (self.phase != .tool) return;
        const path = self.tool_output_path orelse return;
        const file = Io.Dir.cwd().openFile(self.io, path, .{}) catch return;
        defer file.close(self.io);
        const st = file.stat(self.io) catch return;
        if (st.size == 0) return;
        const start: u64 = st.size -| LIVE_OUTPUT_TAIL_BYTES;
        const len: usize = @intCast(@min(st.size, LIVE_OUTPUT_TAIL_BYTES));
        const buf = ar.alloc(u8, len) catch return;
        const got = file.readPositionalAll(self.io, buf, start) catch return;
        var text = buf[0..@min(got, len)];
        if (start == 0) {
            if (self.tool_output_prefix) |prefix| {
                if (std.mem.startsWith(u8, text, prefix)) text = text[prefix.len..];
            }
        }
        const decoded = core.lossyUtf8(ar, text) catch return;
        const lines = tui_render.liveTailLines(ar, decoded, LIVE_TAIL_LINES) catch return;
        const total = @max(w, 20) -| tui_render.RIGHT_MARGIN_CELLS;
        const prefix_cells = tui_render.resultPrefixCells(self.theme);
        const avail = @max(total -| prefix_cells, 8);
        var indent_buf: [32]u8 = undefined;
        const indent_len = @min(prefix_cells, indent_buf.len);
        @memset(indent_buf[0..indent_len], ' ');
        const indent = indent_buf[0..indent_len];
        const dim = tui_render.Style{ .fg = .{ .role = .dim } };
        for (lines) |raw| {
            const fitted = tui_render.truncateCells(ar, raw, avail, true) catch continue;
            var out: std.ArrayList(u8) = .empty;
            const line = std.fmt.allocPrint(ar, "{s}{s}", .{ indent, fitted }) catch continue;
            tui_render.appendStyled(ar, &out, line, dim, self.theme) catch continue;
            busy.append(ar, out.items) catch {};
        }
    }

    /// Border colour for the live composer: green once a message waits in the queue, else the
    /// amber that marks the running agent.
    fn composerState(self: *const TuiCtx) tui_input.ComposerState {
        if (self.turn_input) |ti| {
            if (ti.queued.items.len > 0) return .queued;
        }
        return .running;
    }

    fn paintLiveArena(self: *TuiCtx, ar: Allocator) void {
        const size = tui_input.terminalSize();
        const width = @max(size.cols, 20);
        const height = @max(size.rows, 6);
        self.cols = width;
        self.rows = height;
        const w = @max(width - 1, 20);
        var input_text: []const u8 = "";
        var input_cursor: usize = 0;
        var input_hint: []const u8 = "The model is working · ctrl-c interrupts";
        if (self.turn_input) |ti| {
            input_text = ti.editor.text.items;
            input_cursor = ti.editor.cursor;
            input_hint = "Write to the model; it reads this before its next step";
        }
        const box = tui_input.renderInputBoxPrompt(ar, w, "› ", input_text, input_cursor, input_hint, self.theme, self.composerState()) catch return;
        var busy: std.ArrayList([]const u8) = .empty;
        if (self.buildActivity(ar, width)) |line| busy.append(ar, line) catch {} else |_| {}
        const tool_opt = self.buildToolLine(ar, width) catch null;
        if (tool_opt) |line| busy.append(ar, line) catch {};
        self.appendToolTail(ar, width, &busy);
        self.appendQueuedLines(ar, w, &busy);
        var status = self.live_status;
        if (status.model.len == 0 and status.effort.len == 0 and status.workspace.len == 0) {
            status.model = self.model;
            status.effort = self.effort;
            status.workspace = self.cwd;
        }
        if (self.turn_input) |ti| {
            if (ti.activeFlash()) |flash| {
                status.hint = flash;
                status.hint_accent = true;
            } else {
                status.hint = "enter queues a message";
                status.hint_accent = false;
            }
        }
        const footer = tui_input.renderStatusBar(ar, w, status, self.theme) catch null;
        const footer_count: usize = if (footer != null) 1 else 0;
        const fixed = box.lines.len + footer_count + busy.items.len;
        const room = height -| (fixed + 3);
        const thought_all = self.liveReasoningLines(ar, width) catch &[_][]const u8{};
        var thought_rows: usize = 0;
        if (thought_all.len > 0 and room > 1) {
            thought_rows = @min(thought_all.len, @max(@min(room / 2, 8), 1));
        }
        const pending_rows = @min(room -| thought_rows, height / 2);
        const pending: []const []u8 = tui_render.pendingPreview(ar, self.block_lines.items, self.partial.items, self.partial_truncated, self.in_reply, self.printed, width, pending_rows, self.theme) catch &[_][]u8{};
        var live: std.ArrayList([]const u8) = .empty;
        if (thought_rows > 0) {
            const clipped_thought = tui_render.clipLinesWithOverflow(ar, thought_all, thought_rows, self.theme) catch &[_][]const u8{};
            for (clipped_thought) |line| live.append(ar, line) catch {};
        }
        for (pending) |line| live.append(ar, line) catch {};
        live.append(ar, "") catch {};
        for (busy.items) |line| live.append(ar, line) catch {};
        if (busy.items.len > 0) live.append(ar, "") catch {};
        const input_start = live.items.len;
        for (box.lines) |line| live.append(ar, line) catch {};
        if (footer) |line| live.append(ar, line) catch {};
        var cursor_row: ?usize = input_start + box.cursor_row;
        const cursor_col = box.cursor_col;
        const max_rows = @max(height -| 1, 3);
        var live_slice: []const []const u8 = live.items;
        if (live_slice.len > max_rows) {
            const cut = live_slice.len - max_rows;
            live_slice = live_slice[cut..];
            if (cursor_row) |r| cursor_row = if (r >= cut) r - cut else null;
        }
        var commits: std.ArrayList([]const u8) = .empty;
        for (self.commit_lines.items) |line| commits.append(ar, line) catch {};
        const cursor: ?tui_input.Cursor = if (cursor_row) |r| .{ .row = r, .col = cursor_col } else null;
        self.screen.paint(self.io, size, commits.items, live_slice, cursor);
        self.freeCommits();
    }

    /// Flushes finished lines and takes the live region off the screen.
    fn endLive(self: *TuiCtx) void {
        if (!self.live_active) return;
        var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena_state.deinit();
        const ar = arena_state.allocator();
        var commits: std.ArrayList([]const u8) = .empty;
        for (self.commit_lines.items) |line| commits.append(ar, line) catch {};
        self.screen.paint(self.io, tui_input.terminalSize(), commits.items, &.{}, null);
        self.freeCommits();
        self.live_active = false;
    }

    fn startTurnInput(self: *TuiCtx, ti: *TurnInput) void {
        if (!self.live_active or !tui_input.isTty()) return;
        if (ti.thread != null) return;
        ti.stop.store(false, .release);
        ti.thread = std.Thread.spawn(.{}, turnInputMain, .{ self, ti }) catch null;
    }

    fn stopTurnInput(self: *TuiCtx, ti: *TurnInput) void {
        _ = self;
        if (ti.thread) |t| {
            ti.stop.store(true, .release);
            t.join();
            ti.thread = null;
        }
    }
};

fn interruptTurn(ti: *TurnInput) void {
    core.request();
    _ = std.c.pthread_kill(ti.main_thread, .INT);
}

/// Commands reference allows while a turn runs (`BUSY_OK`). `/thinking` is the stateful one the
/// TUI can apply safely under `ui_mutex`; other slash commands stay in the input.
fn handleBusyCommand(tc: *TuiCtx, ti: *TurnInput, trimmed: []const u8) bool {
    if (std.mem.eql(u8, trimmed, "/thinking") or std.mem.startsWith(u8, trimmed, "/thinking ")) {
        const val = std.mem.trim(u8, trimmed["/thinking".len..], " \t");
        const mode = parseThinking(val) orelse {
            ti.setFlash("use /thinking titles, full or off while the model is working", 2.5);
            return true;
        };
        tc.thinking_mode = mode;
        tc.reasoning_expanded = false;
        if (mode == .off) tc.clearLastReasoning();
        const name = thinkingName(mode);
        _ = settings.saveSetting(tc.io, ti.alloc, "show_thinking", JS.str(name)) catch null;
        const msg = std.fmt.allocPrint(ti.alloc, "Reasoning summaries: {s} (the full text is always kept in the transcript)", .{name}) catch "Reasoning summaries updated";
        defer ti.alloc.free(msg);
        tc.commitNotice(msg);
        return true;
    }
    return false;
}

/// The composer's reader thread for one running turn: raw-mode keys feed the live editor and
/// Enter queues the message into the agent's inbox; the agent drains it before its next step.
fn turnInputMain(tc: *TuiCtx, ti: *TurnInput) void {
    const io = tc.io;
    var raw = tui_input.RawMode.enter() catch return;
    defer raw.leave();
    writeOut(io, "\x1b[?2004h\x1b[?1004h");
    defer writeOut(io, "\x1b[?2004l\x1b[?1004l");
    tc.lockUi();
    tc.paintLiveLocked();
    tc.unlockUi();
    var next_live_paint = core.now() + LIVE_FRAME_S;
    var chunk: [256]u8 = undefined;
    while (!ti.stop.load(.acquire)) {
        if (tui_input.takeResized() or core.now() >= next_live_paint) {
            tc.lockUi();
            tc.paintLiveLocked();
            tc.unlockUi();
            next_live_paint = core.now() + LIVE_FRAME_S;
        }
        if (!tui_input.waitReadable(30)) {
            // A single Esc stops the turn after a short grace period, so a fast double Esc
            // can still mean "rewind" (like the idle prompt) instead of interrupting.
            if (!ti.rewind_requested and ti.esc_at > 0 and core.now() - ti.esc_at >= 0.15) {
                ti.esc_at = 0;
                interruptTurn(ti);
            }
            continue;
        }
        const n = std.posix.read(0, &chunk) catch continue;
        if (n == 0) break;
        ti.parser.feed(chunk[0..n]);
        var flush = false;
        // Drain every key already read even if a stop arrives now, so a command or message
        // arriving in the same chunk is never silently truncated.
        while (true) {
            const next_key = if (flush) ti.parser.next(true) else ti.parser.next(false);
            if (next_key) |key_in| {
                const cells = @max(tui_input.terminalWidth() -| 8, 10);
                tc.lockUi();
                if (key_in == .focus_in or key_in == .focus_out) tc.terminal_focused = key_in == .focus_in;
                if (key_in == .ctrl_v) {
                    ti.clipboardPaste(io);
                    tc.paintLiveLocked();
                    tc.unlockUi();
                    continue;
                }
                const action = tui_input.handleLiveKey(ti.alloc, &ti.editor, &ti.menu, ti.history, &ti.nav_at, &ti.draft, key_in, cells, ti.queued.items.len > 0);
                switch (action) {
                    .submit => {
                        const raw_text = ti.editor.text.items;
                        const trimmed = std.mem.trim(u8, raw_text, " \t\r\n");
                        const expanded = ti.editor.expandPastes(ti.alloc, raw_text) catch null;
                        defer if (expanded) |e| ti.alloc.free(e);
                        const submitted_raw = expanded orelse raw_text;
                        const submitted_trimmed = std.mem.trim(u8, submitted_raw, " \t\r\n");
                        if (trimmed.len == 0) {
                            // Nothing to queue.
                        } else if (raw_text.len > 0 and !std.ascii.isWhitespace(raw_text[0]) and trimmed[0] == '/' and handleBusyCommand(tc, ti, trimmed)) {
                            ti.history.add(submitted_raw) catch {};
                            ti.editor.clear();
                            ti.menu.close();
                            ti.nav_at = ti.history.len();
                        } else if (raw_text.len > 0 and !std.ascii.isWhitespace(raw_text[0]) and trimmed[0] == '/' and ti.appendDeferredLocked(trimmed)) {
                            // A command that needs the idle session runs as soon as this turn ends.
                            ti.history.add(submitted_raw) catch {};
                            ti.editor.clear();
                            ti.menu.close();
                            ti.nav_at = ti.history.len();
                            ti.setFlash("command runs when the model is done", 2.0);
                        } else if (raw_text.len > 0 and !std.ascii.isWhitespace(raw_text[0]) and trimmed[0] == '!') {
                            const msg = "shell commands run once the model is done; it is back in the input (esc stops the model)";
                            ti.setFlash(msg, 3.0);
                            ti.menu.close();
                        } else if (clipboard.hasImageToken(trimmed)) {
                            const msg = "Images go with a new message once the model is done (esc stops the model)";
                            ti.setFlash(msg, 3.0);
                            ti.menu.close();
                        } else if (ti.appendQueuedLocked(trimmed)) {
                            ti.history.add(submitted_raw) catch {};
                            const empty_images = JS.arr(std.heap.c_allocator);
                            ti.agent.queueMessage(submitted_trimmed, empty_images);
                            ti.editor.clear();
                            ti.menu.close();
                            ti.nav_at = ti.history.len();
                        } else {
                            ti.setFlash("Not queued: out of memory", 2.0);
                        }
                    },
                    .retrieve_queued => {
                        if (ti.queued.items.len > 0) {
                            const last = ti.queued.items[ti.queued.items.len - 1];
                            const expanded_last = ti.editor.expandPastes(ti.alloc, last) catch null;
                            defer if (expanded_last) |e| ti.alloc.free(e);
                            const pending_text = std.mem.trim(u8, expanded_last orelse last, " \t\r\n");
                            if (ti.agent.unqueueMessage(pending_text)) {
                                const idx = ti.queued.items.len - 1;
                                const removed = ti.queued.items[idx];
                                ti.queued.shrinkRetainingCapacity(idx);
                                ti.editor.set(ti.alloc, removed) catch {};
                                ti.alloc.free(removed);
                                ti.menu.textChanged(ti.editor.beforeCursor());
                            } else {
                                ti.setFlash("The model has read it already", 2.0);
                            }
                        }
                    },
                    .interrupt => interruptTurn(ti),
                    .escape_pressed => {
                        const now = core.now();
                        if (ti.esc_at > 0 and now - ti.esc_at <= 1.0) {
                            ti.esc_at = 0;
                            ti.rewind_requested = true;
                            ti.setFlash("Rewinding after the turn", 1.5);
                        } else {
                            ti.esc_at = now;
                            ti.setFlash("Esc again to rewind · ctrl-c stops now", 1.0);
                        }
                    },
                    .redraw => {
                        writeOut(io, "\x1b[2J\x1b[H");
                        tc.screen = .{};
                    },
                    .expand_last => {
                        if (!tc.toggleReasoning()) tc.expandLastLocked();
                    },
                    .edit => {},
                }
                tc.paintLiveLocked();
                tc.unlockUi();
            } else if (!flush and ti.parser.pending() and !tui_input.waitReadable(25)) {
                flush = true;
                continue;
            } else break;
        }
    }
}

fn writeOut(io: Io, bytes: []const u8) void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

fn sessionSavedText(a: Allocator, session_dir: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "Session saved · zhand -c resumes it here (or --resume {s})", .{std.fs.path.basename(session_dir)});
}

/// Prints reference exit summary with the active session's unique ID for `-c`/`--resume`.
fn printSessionSaved(io: Io, a: Allocator, session_dir: []const u8, theme: tui_render.Theme) void {
    const text = sessionSavedText(a, session_dir) catch return;
    var out: std.ArrayList(u8) = .empty;
    tui_render.appendStyled(a, &out, text, .{ .fg = .{ .role = .dim } }, theme) catch {
        writeOut(io, "\n");
        writeOut(io, text);
        writeOut(io, "\n");
        return;
    };
    writeOut(io, "\n");
    writeOut(io, out.items);
    writeOut(io, "\n");
}

fn writeErr(io: Io, bytes: []const u8) void {
    Io.File.stderr().writeStreamingAll(io, bytes) catch {};
}

/// Writes dynamic text only after stripping terminal escapes/control characters.
fn writeSanitized(io: Io, a: Allocator, to_stdout: bool, text: []const u8, max_bytes: usize) void {
    const clean = tui_render.sanitize(a, text, max_bytes) catch null;
    defer if (clean) |c| a.free(c);
    const bytes = clean orelse text;
    if (to_stdout) writeOut(io, bytes) else writeErr(io, bytes);
}

fn writeSanitizedLine(io: Io, a: Allocator, to_stdout: bool, text: []const u8, max_bytes: usize) void {
    writeSanitized(io, a, to_stdout, text, max_bytes);
    if (to_stdout) writeOut(io, "\n") else writeErr(io, "\n");
}

fn printErrMsg(io: Io, a: Allocator, text: []const u8) void {
    writeSanitizedLine(io, a, false, text, 8192);
}

/// Display name used in tool headers (`bash` -> `Bash`; other tools keep their name).
fn toolDisplayName(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "bash")) return "Bash";
    return if (name.len > 0) name else "tool";
}

/// Human-readable primary argument for a tool header: the required bash description when
/// present (falling back to its command), or the description/path/pattern for other tools.
fn toolArgText(name: []const u8, args: J) []const u8 {
    if (std.mem.eql(u8, name, "bash")) {
        if (JS.string(args, "description")) |d| if (d.len > 0) return d;
        if (JS.string(args, "command")) |c| if (c.len > 0) return c;
        return "";
    }
    if (JS.string(args, "description")) |d| if (d.len > 0) return d;
    if (JS.string(args, "path")) |p| if (p.len > 0) return p;
    if (JS.string(args, "pattern")) |p| if (p.len > 0) return p;
    if (JS.string(args, "command")) |c| if (c.len > 0) return c;
    return "";
}

fn renderTui(ctx: *anyopaque, kind: []const u8, data: J) void {
    const tc: *TuiCtx = @ptrCast(@alignCast(ctx));
    tc.lockUi();
    defer tc.unlockUi();
    const cols = @max(40, tui_input.terminalWidth());
    tc.cols = cols;
    if (std.mem.eql(u8, kind, "stream")) {
        const ev = JS.string(data, "event") orelse return;
        if (std.mem.eql(u8, ev, "response.output_text.delta")) {
            const inner = JS.get(data, "data") orelse return;
            if (JS.string(inner, "delta")) |d| {
                tc.settleThinking(true);
                tc.phase = .writing;
                tc.stream_chars += countCodepoints(d);
                tc.writeAssistantDelta(d);
            }
        } else if (std.mem.eql(u8, ev, "response.reasoning_summary_text.delta")) {
            const inner = JS.get(data, "data") orelse return;
            if (JS.string(inner, "delta")) |d| {
                tc.stream_chars += countCodepoints(d);
                tc.summary.appendSlice(tc.a, d) catch return;
                if (tc.summary.items.len > MAX_TUI_BLOCK_BYTES) {
                    const cut = tc.summary.items.len - MAX_TUI_BLOCK_BYTES;
                    std.mem.copyForwards(u8, tc.summary.items[0..MAX_TUI_BLOCK_BYTES], tc.summary.items[cut..]);
                    tc.summary.shrinkRetainingCapacity(MAX_TUI_BLOCK_BYTES);
                }
                tc.findTitle(false);
            }
        } else if (std.mem.eql(u8, ev, "response.reasoning_summary_part.added")) {
            tc.settleThinking(true);
        } else if (std.mem.eql(u8, ev, "response.reasoning_summary_part.done")) {
            tc.findTitle(true);
        } else if (std.mem.eql(u8, ev, "response.output_item.done") or std.mem.eql(u8, ev, "response.completed")) {
            tc.settleThinking(true);
            tc.closeAssistantLine();
        }
    } else if (std.mem.eql(u8, kind, "model_call")) {
        tc.settleThinking(true);
        tc.closeAssistantLine();
        tc.in_reply = false;
        tc.phase = .thinking;
        tc.clearTool();
    } else if (std.mem.eql(u8, kind, "tool_start")) {
        tc.settleThinking(true);
        tc.closeAssistantLine();
        const args = JS.get(data, "args") orelse JS.obj();
        const name_raw = JS.string(data, "name") orelse "tool";
        const disp_name = toolDisplayName(name_raw);
        const arg_raw = toolArgText(name_raw, args);
        tc.phase = .tool;
        tc.tool_started = core.now();
        tc.clearTool();
        tc.tool_name = tui_render.oneLine(tc.a, disp_name, 256) catch null;
        tc.tool_label = tui_render.oneLine(tc.a, arg_raw, 4096) catch null;
        if (JS.string(data, "output")) |path| {
            if (path.len > 0) {
                tc.tool_output_path = tc.a.dupe(u8, path) catch null;
                const raw_cmd = JS.string(args, "command") orelse "";
                tc.tool_output_prefix = std.fmt.allocPrint(tc.a, "$ {s}\n", .{raw_cmd}) catch null;
            }
        }
        if (tc.last_output_head) |old| tc.a.free(old);
        tc.last_output_head = tui_render.renderToolHeader(tc.a, disp_name, arg_raw, .running, cols, tc.theme, "") catch null;
        tc.last_output_is_bash = std.mem.eql(u8, name_raw, "bash");
        if (tc.last_output_body) |old| {
            tc.a.free(old);
            tc.last_output_body = null;
        }
    } else if (std.mem.eql(u8, kind, "tool_end")) {
        const result = JS.string(data, "result") orelse "";
        if (tui_render.sanitize(tc.a, result[0..@min(result.len, MAX_TUI_BLOCK_BYTES)], MAX_TUI_BLOCK_BYTES)) |clean| {
            if (tc.last_output_body) |old| tc.a.free(old);
            tc.last_output_body = clean;
        } else |_| {}
        const args = JS.get(data, "args") orelse JS.obj();
        const name_raw = JS.string(data, "name") orelse "tool";
        const disp_name = toolDisplayName(name_raw);
        const arg_raw = toolArgText(name_raw, args);
        const is_bash = std.mem.eql(u8, name_raw, "bash");
        var body: []const u8 = result;
        var status: tui_render.ToolStatus = .ok;
        var exit_code: ?i32 = null;
        if (is_bash) {
            const parts = tui_render.parseBashResult(result);
            body = parts.body;
            status = parts.status;
            exit_code = parts.exit_code;
        }
        if (tc.last_output_head) |old| tc.a.free(old);
        tc.last_output_head = tui_render.renderToolHeader(tc.a, disp_name, arg_raw, status, cols, tc.theme, "") catch null;
        tc.last_output_is_bash = is_bash;
        const block = tui_render.renderToolBlockLines(tc.a, disp_name, arg_raw, body, status, exit_code, cols, tc.theme, MAX_TUI_BLOCK_BYTES) catch return;
        defer tui_render.freeLines(tc.a, block);
        tc.phase = .thinking;
        tc.clearTool();
        tc.emitBlockAnsi(false, block);
    } else if (std.mem.eql(u8, kind, "retry")) {
        const had = tc.partial.items.len > 0 or tc.block_lines.items.len > 0 or tc.summary.items.len > 0;
        if (had) {
            tc.discardDrafts();
            tc.in_reply = false;
            tc.commitNotice("The reply was cut off; it starts again below.");
            tc.printed = true;
        }
        const reason = JS.string(data, "reason") orelse "";
        const safe = tui_render.oneLine(tc.a, reason, cols - 16) catch return;
        defer tc.a.free(safe);
        const line = std.fmt.allocPrint(tc.a, "retrying: {s}", .{safe}) catch return;
        defer tc.a.free(line);
        tc.commitNotice(line);
    } else if (std.mem.eql(u8, kind, "transcript_edit")) {
        const line = std.fmt.allocPrint(tc.a, "↺ context edited ({d} -> {d} items)", .{ JS.intField(data, "before"), JS.intField(data, "after") }) catch return;
        defer tc.a.free(line);
        tc.commitNotice(line);
    } else if (std.mem.eql(u8, kind, "compaction")) {
        const line = std.fmt.allocPrint(tc.a, "context compacted ({d} -> {d} items)", .{ JS.intField(data, "old_items"), JS.intField(data, "new_items") }) catch return;
        defer tc.a.free(line);
        tc.commitNotice(line);
    } else if (std.mem.eql(u8, kind, "compaction_failed")) {
        const err_text = JS.string(data, "error") orelse "";
        const safe = tui_render.oneLine(tc.a, err_text, cols - 24) catch return;
        defer tc.a.free(safe);
        const line = std.fmt.allocPrint(tc.a, "compaction failed: {s}", .{safe}) catch return;
        defer tc.a.free(line);
        tc.commitNotice(line);
    } else if (std.mem.eql(u8, kind, "delivered")) {
        const text = JS.string(data, "text") orelse "";
        if (tc.turn_input) |ti| ti.removeFirstQueuedLocked();
        if (text.len > 0) tc.commitUserBlockLocked(text);
    }
    tc.refreshLiveStatus();
    tc.paintLiveLocked();
}

fn tuiAsk(ctx: *anyopaque, a: Allocator, ap: permissions.Approval) permissions.PromptDecision {
    const tc: *TuiCtx = @ptrCast(@alignCast(ctx));
    const was_live = tc.live_active;
    tc.lockUi();
    const paused_input = tc.turn_input;
    tc.unlockUi();
    if (was_live) {
        if (paused_input) |ti| tc.stopTurnInput(ti);
        tc.endLive();
    }
    const preview = tui_render.oneLine(a, ap.preview, 160) catch null;
    defer if (preview) |p| a.free(p);
    const prompt = std.fmt.allocPrint(a, "\nApproval required: {s} {s}\nApprove this exact call? [y/N] ", .{ ap.tool, preview orelse "" }) catch "Approve? [y/N] ";
    writeErr(tc.io, prompt);
    const answer_opt = readLine(tc.io, a);
    if (was_live) {
        tc.lockUi();
        tc.live_active = true;
        tc.refreshLiveStatus();
        tc.paintLiveLocked();
        tc.unlockUi();
        if (paused_input) |ti| tc.startTurnInput(ti);
    }
    const answer = answer_opt orelse return .denied;
    const t = std.mem.trim(u8, answer, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "y") or std.ascii.eqlIgnoreCase(t, "yes")) return .approved;
    return .denied;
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

const Attachment = struct {
    name: []const u8,
    mime: []const u8,
    size: usize,
    data_url: []const u8,
    saved_path: []const u8,
    /// Set for a Ctrl-V clipboard image: its placeholder is `[Image #<token_id>]`.
    token_id: ?usize = null,
};

const AttachResult = union(enum) { ok: Attachment, err: []const u8 };

const UiCtx = struct {
    io: Io,
    a: Allocator,
    cwd: []const u8,
    session_dir: []const u8,
    agent: *agent_mod.Agent,
    tctx: *TuiCtx,
    attachments: *std.ArrayList(Attachment),
    files: *tui_input.FileIndex,
    history: *tui_input.History,
    fresh: *bool,
    prefill: *?[]const u8,
    overrides: J,
    next_image_id: usize = 1,

    fn clearAttachments(self: *UiCtx) void {
        self.attachments.clearRetainingCapacity();
        self.next_image_id = 1;
    }

    /// Ctrl-V in the idle composer: attach a clipboard image behind an `[Image #N] ` token.
    fn pasteClipboardImage(self: *UiCtx) tui_input.PasteImageResult {
        const max = maxImageBytes(self.agent);
        if (max == 0) return .{ .message = "image attachments are disabled (image_max_bytes <= 0)" };
        if (self.attachments.items.len >= MAX_ATTACHMENTS) return .{ .message = "at most 8 images per message" };
        switch (clipboard.readImage(self.io, self.a, max)) {
            .none => return .{ .message = "No image on the clipboard" },
            .too_large => {
                const msg = std.fmt.allocPrint(self.a, "clipboard image is larger than the {d} byte limit", .{max}) catch "clipboard image is too large";
                return .{ .message = msg };
            },
            .ok => |bytes| {
                const mime = detectImageMime(bytes) orelse return .{ .message = "clipboard does not hold a png, jpeg, gif or webp image" };
                const label = std.fmt.allocPrint(self.a, "clipboard.{s}", .{extForMime(mime)}) catch "clipboard.png";
                switch (buildAttachment(self.io, self.a, max, self.session_dir, bytes, label)) {
                    .err => |m| return .{ .message = m },
                    .ok => |att_in| {
                        var att = att_in;
                        att.token_id = self.next_image_id;
                        self.attachments.append(self.a, att) catch return .{ .message = "out of memory" };
                        const token = std.fmt.allocPrint(self.a, "[Image #{d}] ", .{self.next_image_id}) catch return .{ .message = "out of memory" };
                        self.next_image_id += 1;
                        return .{ .token = token };
                    },
                }
            },
        }
    }

    /// Moves clipboard images kept in a finished turn's live composer into idle attachments when
    /// the draft returns to the prompt (matched by `[Image #N]` in `draft`).
    fn adoptTurnImages(self: *UiCtx, ti: *TurnInput, draft: []const u8) void {
        const max = maxImageBytes(self.agent);
        if (max == 0) return;
        for (ti.clipboard_images.items) |img| {
            if (!clipboard.hasImageTokenId(draft, img.id)) continue;
            if (self.attachments.items.len >= MAX_ATTACHMENTS) break;
            var duplicate = false;
            for (self.attachments.items) |att| {
                if (att.token_id) |id| {
                    if (id == img.id) duplicate = true;
                }
            }
            if (duplicate) continue;
            const label = std.fmt.allocPrint(self.a, "clipboard.{s}", .{extForMime(img.mime)}) catch "clipboard.png";
            switch (buildAttachment(self.io, self.a, max, self.session_dir, img.data, label)) {
                .ok => |att_in| {
                    var att = att_in;
                    att.token_id = img.id;
                    self.attachments.append(self.a, att) catch continue;
                    if (img.id >= self.next_image_id) self.next_image_id = img.id + 1;
                },
                .err => {},
            }
        }
    }

    fn workdir(self: *const UiCtx) []const u8 {
        return self.agent.cfg.text("workdir") orelse self.cwd;
    }

    fn reopen(self: *UiCtx, new_dir: []const u8) bool {
        var next = initAgent(self.io, self.a, new_dir, self.cwd) catch |e| {
            const msg = std.fmt.allocPrint(self.a, "cannot open session {s}: {s}", .{ new_dir, @errorName(e) }) catch "cannot open session";
            printErrMsg(self.io, self.a, msg);
            return false;
        };
        configureAgent(&next, self.tctx);
        self.agent.* = next;
        self.tctx.agent = self.agent;
        self.files.setRoot(self.agent.cfg.text("workdir") orelse self.cwd);
        self.session_dir = new_dir;
        self.fresh.* = isFreshAgent(self.agent);
        self.clearAttachments();
        self.prefill.* = null;
        self.tctx.resetForSessionSwitch();
        replayHistory(self.tctx, new_dir);
        return true;
    }
};

const PasteImageCtx = struct {
    ui: *UiCtx,
};

fn pasteImageCallback(ctx: *anyopaque) tui_input.PasteImageResult {
    const p: *PasteImageCtx = @ptrCast(@alignCast(ctx));
    return p.ui.pasteClipboardImage();
}

fn isFreshAgent(ag: *const agent_mod.Agent) bool {
    if (ag.items != .array) return false;
    return ag.items.array.items.len == 0;
}

fn initAgent(io: Io, a: Allocator, dir: []const u8, cwd: []const u8) !agent_mod.Agent {
    var ag = try agent_mod.Agent.init(io, a, dir);
    ag.log_to_stderr = false;
    switch (ag.start()) {
        .ok => {},
        .err => return error.CannotStartSession,
    }
    ag.hooks_obj = hooks.SessionHooks.attach(io, a, dir, ag.cfg.text("workdir") orelse cwd);
    return ag;
}

fn configureAgent(ag: *agent_mod.Agent, tctx: *TuiCtx) void {
    tctx.agent = ag;
    ag.setObserver(.{ .ctx = @ptrCast(tctx), .cb = renderTui });
    ag.approval_prompt = .{ .ctx = @ptrCast(tctx), .ask = tuiAsk };
}

fn maxImageBytes(ag: *const agent_mod.Agent) usize {
    const raw = ag.cfg.number("image_max_bytes") orelse 4_000_000.0;
    if (raw <= 0) return 0;
    return @intFromFloat(@min(raw, MAX_ATTACHMENT_FILE_BYTES));
}

fn allowedImageMime(mime: []const u8) bool {
    return std.mem.eql(u8, mime, "image/png") or std.mem.eql(u8, mime, "image/jpeg") or
        std.mem.eql(u8, mime, "image/gif") or std.mem.eql(u8, mime, "image/webp");
}

fn detectImageMime(bytes: []const u8) ?[]const u8 {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return "image/png";
    if (bytes.len >= 3 and bytes[0] == 0xff and bytes[1] == 0xd8 and bytes[2] == 0xff) return "image/jpeg";
    if (bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) return "image/gif";
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return "image/webp";
    return null;
}

fn extForMime(mime: []const u8) []const u8 {
    if (std.mem.eql(u8, mime, "image/png")) return "png";
    if (std.mem.eql(u8, mime, "image/jpeg")) return "jpg";
    if (std.mem.eql(u8, mime, "image/gif")) return "gif";
    if (std.mem.eql(u8, mime, "image/webp")) return "webp";
    return "img";
}

fn safeFileBase(a: Allocator, label: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (label) |b| {
        if (out.items.len >= 60) break;
        const ok = std.ascii.isAlphanumeric(b) or b == '.' or b == '_' or b == '-';
        try out.append(a, if (ok) b else '_');
    }
    while (out.items.len > 0 and out.items[0] == '.') _ = out.orderedRemove(0);
    if (out.items.len == 0) try out.appendSlice(a, "image");
    return out.toOwnedSlice(a);
}

/// Validates image bytes, encodes the canonical provider image part URL and saves a private copy
/// in `<session>/images/`. Bounds are enforced before allocating the base64 payload.
fn buildAttachment(io: Io, a: Allocator, max_bytes: usize, session_dir: []const u8, bytes: []const u8, label_in: []const u8) AttachResult {
    if (max_bytes == 0) return .{ .err = "image attachments are disabled (image_max_bytes <= 0)" };
    if (bytes.len == 0) return .{ .err = "image file is empty" };
    if (bytes.len > max_bytes) {
        return .{ .err = std.fmt.allocPrint(a, "image is too large ({d} bytes; limit {d})", .{ bytes.len, max_bytes }) catch "image is too large" };
    }
    const mime = detectImageMime(bytes) orelse return .{ .err = "unsupported image format (use PNG, JPEG, GIF or WebP)" };
    const b64_len = std.base64.standard.Encoder.calcSize(bytes.len);
    const b64 = a.alloc(u8, b64_len) catch return .{ .err = "out of memory" };
    defer a.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, bytes);
    const data_url = std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ mime, b64 }) catch return .{ .err = "out of memory" };

    const label = if (label_in.len == 0) "image" else label_in;
    const base = safeFileBase(a, std.fs.path.basename(label)) catch return .{ .err = "out of memory" };
    defer a.free(base);
    const rnd = core.randomHex(io, a, 4) catch "00000000";
    const img_dir = std.fs.path.join(a, &.{ session_dir, "images" }) catch return .{ .err = "out of memory" };
    fsutil.makePath(io, img_dir);
    const dest_name = std.fmt.allocPrint(a, "{s}-{s}", .{ rnd, base }) catch return .{ .err = "out of memory" };
    const dest = std.fs.path.join(a, &.{ img_dir, dest_name }) catch return .{ .err = "out of memory" };
    fsutil.writeFile(io, a, dest, bytes, 0o600) catch |e| {
        return .{ .err = std.fmt.allocPrint(a, "cannot save image ({s})", .{@errorName(e)}) catch "cannot save image" };
    };
    return .{ .ok = .{
        .name = a.dupe(u8, label) catch "image",
        .mime = mime,
        .size = bytes.len,
        .data_url = data_url,
        .saved_path = dest,
    } };
}

fn normalizeAttachPath(raw: []const u8) []const u8 {
    var p = std.mem.trim(u8, raw, " \t\r\n");
    if (p.len >= 2 and ((p[0] == '"' and p[p.len - 1] == '"') or (p[0] == '\'' and p[p.len - 1] == '\''))) p = p[1 .. p.len - 1];
    if (p.len > 0 and p[0] == '@') p = p[1..];
    return p;
}

fn attachPath(ui: *UiCtx, raw: []const u8) AttachResult {
    if (ui.attachments.items.len >= MAX_ATTACHMENTS) return .{ .err = "too many images for one message (limit 8)" };
    const io = ui.io;
    const a = ui.a;
    const path = normalizeAttachPath(raw);
    if (path.len == 0) return .{ .err = "missing image path" };
    if (std.mem.startsWith(u8, path, "data:image/")) return attachDataUrl(ui, path);
    const max = maxImageBytes(ui.agent);
    if (max == 0) return .{ .err = "image attachments are disabled (image_max_bytes <= 0)" };
    const full = if (std.fs.path.isAbsolute(path)) path else (std.fs.path.join(a, &.{ ui.workdir(), path }) catch return .{ .err = "out of memory" });
    const st = Io.Dir.cwd().statFile(io, full, .{}) catch return .{ .err = std.fmt.allocPrint(a, "cannot open image file: {s}", .{path}) catch "cannot open image file" };
    if (st.kind != .file) return .{ .err = "not a regular file" };
    if (st.size > max) return .{ .err = std.fmt.allocPrint(a, "image is too large ({d} bytes; limit {d})", .{ st.size, max }) catch "image is too large" };
    const bytes = fsutil.readFile(io, a, full, max + 1) orelse return .{ .err = std.fmt.allocPrint(a, "cannot read image file: {s}", .{path}) catch "cannot read image file" };
    return buildAttachment(io, a, max, ui.session_dir, bytes, std.fs.path.basename(path));
}

fn attachDataUrl(ui: *UiCtx, text: []const u8) AttachResult {
    if (ui.attachments.items.len >= MAX_ATTACHMENTS) return .{ .err = "too many images for one message (limit 8)" };
    const a = ui.a;
    const du = providers.dataUrl(text) orelse return .{ .err = "invalid image data URL" };
    if (!allowedImageMime(du.media)) return .{ .err = "unsupported image media type in data URL" };
    const max = maxImageBytes(ui.agent);
    if (max == 0) return .{ .err = "image attachments are disabled (image_max_bytes <= 0)" };
    const size = std.base64.standard.Decoder.calcSizeForSlice(du.data) catch return .{ .err = "invalid base64 in image data URL" };
    if (size == 0) return .{ .err = "image data URL is empty" };
    if (size > max) return .{ .err = std.fmt.allocPrint(a, "image is too large ({d} bytes; limit {d})", .{ size, max }) catch "image is too large" };
    const bytes = a.alloc(u8, size) catch return .{ .err = "out of memory" };
    defer a.free(bytes);
    std.base64.standard.Decoder.decode(bytes, du.data) catch return .{ .err = "invalid base64 in image data URL" };
    const mime = detectImageMime(bytes) orelse return .{ .err = "unsupported image format (use PNG, JPEG, GIF or WebP)" };
    const label = std.fmt.allocPrint(a, "pasted-image.{s}", .{extForMime(mime)}) catch "pasted-image";
    return buildAttachment(ui.io, a, max, ui.session_dir, bytes, label);
}

fn reportAttachment(ui: *UiCtx, res: AttachResult) bool {
    switch (res) {
        .ok => |att| {
            if (ui.attachments.items.len >= MAX_ATTACHMENTS) {
                printErrMsg(ui.io, ui.a, std.fmt.allocPrint(ui.a, "at most {d} images per message", .{MAX_ATTACHMENTS}) catch "too many images");
                return false;
            }
            for (ui.attachments.items) |existing| {
                if (std.mem.eql(u8, existing.data_url, att.data_url)) {
                    printErrMsg(ui.io, ui.a, "image is already attached");
                    return false;
                }
            }
            ui.attachments.append(ui.a, att) catch return false;
            const safe = tui_render.oneLine(ui.a, att.name, 80) catch null;
            defer if (safe) |s| ui.a.free(s);
            const msg = std.fmt.allocPrint(ui.a, "  attached {s} ({d} bytes)\n", .{ safe orelse "image", att.size }) catch "  attached image\n";
            writeOut(ui.io, msg);
            return true;
        },
        .err => |m| {
            printErrMsg(ui.io, ui.a, std.fmt.allocPrint(ui.a, "attach: {s}", .{m}) catch "attach failed");
            return false;
        },
    }
}

fn hasImageExtension(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(ext, ".png") or std.ascii.eqlIgnoreCase(ext, ".jpg") or
        std.ascii.eqlIgnoreCase(ext, ".jpeg") or std.ascii.eqlIgnoreCase(ext, ".gif") or
        std.ascii.eqlIgnoreCase(ext, ".webp");
}

/// Pasting/typing a single image path (or @path / data URL) attaches it instead of sending text.
fn maybeAutoAttach(ui: *UiCtx, text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 4096) return false;
    if (std.mem.indexOfScalar(u8, trimmed, '\n') != null) return false;
    if (std.mem.startsWith(u8, trimmed, "data:image/")) {
        _ = reportAttachment(ui, attachPath(ui, trimmed));
        return true;
    }
    const explicit = trimmed[0] == '@';
    const unquoted = normalizeAttachPath(trimmed);
    if (!explicit and !hasImageExtension(unquoted)) return false;
    // `@path` is a file mention unless it names an image; normal files are sent as text.
    if (explicit and !hasImageExtension(unquoted) and !std.mem.startsWith(u8, unquoted, "data:image/")) return false;
    _ = reportAttachment(ui, attachPath(ui, trimmed));
    return true;
}

fn attachmentParts(ui: *UiCtx, a: Allocator, text: []const u8) ![]J {
    var count: usize = 0;
    for (ui.attachments.items) |att| {
        if (att.token_id) |id| {
            if (clipboard.hasImageTokenId(text, id)) count += 1;
        } else count += 1;
    }
    const parts = try a.alloc(J, count);
    var i: usize = 0;
    for (ui.attachments.items) |att| {
        if (att.token_id) |id| {
            if (!clipboard.hasImageTokenId(text, id)) continue;
        }
        var p = JS.obj();
        try JS.putStr(a, &p, "type", "input_image");
        try JS.putStr(a, &p, "image_url", att.data_url);
        parts[i] = p;
        i += 1;
    }
    return parts;
}

fn splitArgs(a: Allocator, rest: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    var it = std.mem.tokenizeAny(u8, rest, " \t\r\n");
    while (it.next()) |tok| try out.append(a, tok);
    return out.toOwnedSlice(a);
}

fn refreshCurrentModels(ui: *UiCtx) void {
    const io = ui.io;
    const a = ui.a;
    const kind = providers.Kind.of(&ui.agent.cfg) catch return;
    const base = ui.agent.cfg.textOr(a, "api_base", providers.defaultApiBase(&ui.agent.cfg)) catch return;
    if (base.len == 0) return;
    const env_name = ui.agent.cfg.text("api_key_env") orelse providers.defaultApiKeyEnv(&ui.agent.cfg);
    const configured_auth = ui.agent.cfg.textOr(a, "auth", "auto") catch "auto";
    const auth_mode = providers.effectiveAuth(&ui.agent.cfg, configured_auth);
    var token: []const u8 = "";
    if (!std.mem.eql(u8, auth_mode, "none")) token = auth.sessionKey(io, a, env_name) orelse "";
    _ = models.refreshModels(io, a, token, base, kind.name()) catch {};
}

fn pickModel(ui: *UiCtx) void {
    const io = ui.io;
    const a = ui.a;
    const current = ui.agent.cfg.model();
    var slugs: std.ArrayList([]const u8) = .empty;
    defer slugs.deinit(a);
    slugs.append(a, current) catch return;
    // Best-effort live refresh so the picker includes the provider's whole current list, not just an old cache.
    refreshCurrentModels(ui);
    const cache = settings.modelsCache(io, a);
    const known = JS.get(cache, "models");
    if (known != null and known.? == .object) {
        var it = known.?.object.iterator();
        var extra: std.ArrayList([]const u8) = .empty;
        defer extra.deinit(a);
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, current)) continue;
            extra.append(a, e.key_ptr.*) catch {};
        }
        std.mem.sort([]const u8, extra.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        for (extra.items) |s| slugs.append(a, s) catch {};
    }
    const fallback = [_][]const u8{ "gpt-6-astra", "gpt-5.5", "claude-opus-5-5", "claude-sonnet-5-5", "gemini-4-neon", "deepseek-v4-pro", "kimi-k3.1-pro", "qwen3.8-max" };
    for (fallback) |f| {
        var seen = false;
        for (slugs.items) |s| if (std.mem.eql(u8, s, f)) {
            seen = true;
        };
        if (!seen) slugs.append(a, f) catch {};
    }
    var items: std.ArrayList(tui_input.PickerItem) = .empty;
    defer items.deinit(a);
    var initial: usize = 0;
    for (slugs.items, 0..) |slug, i| {
        if (std.mem.eql(u8, slug, current)) initial = i;
        var detail: []const u8 = "";
        if (std.mem.eql(u8, slug, current)) {
            detail = "current model";
        } else if (known != null and known.? == .object) {
            if (known.?.object.get(slug)) |entry| {
                if (JS.string(entry, "display_name")) |name| {
                    detail = std.fmt.allocPrint(a, "{s}", .{name}) catch "";
                }
            }
        }
        items.append(a, .{ .label = slug, .detail = detail }) catch {};
    }
    const picked = tui_input.pickFiltered(io, a, "Choose a model", "Used for this session and new ones · type a name the list does not have to use it", items.items, initial, "Use “{}”") orelse return;
    // JS.putStr stores the string without copying, so the typed name lives in the config.
    const chosen = switch (picked) {
        .row => |idx| slugs.items[idx],
        .typed => |name| name,
    };
    JS.putStr(a, &ui.agent.cfg.v, "model", chosen) catch {};
    const msg = std.fmt.allocPrint(a, "model: {s}\n", .{chosen}) catch return;
    writeSanitized(io, a, true, msg, 512);
}

fn pickEffort(ui: *UiCtx) void {
    const io = ui.io;
    const a = ui.a;
    const efforts = [_][]const u8{ "low", "medium", "high", "xhigh", "max" };
    const current = ui.agent.cfg.textOr(a, "reasoning_effort", "None") catch "None";
    var items: [efforts.len]tui_input.PickerItem = undefined;
    var initial: usize = 0;
    for (efforts, 0..) |e, i| {
        const is_current = std.mem.eql(u8, e, current);
        if (is_current) initial = i;
        items[i] = .{ .label = e, .detail = if (is_current) "current effort" else "" };
    }
    const idx = tui_input.pickAt(io, a, "Choose reasoning effort", &items, initial) orelse return;
    const chosen = efforts[idx];
    JS.putStr(a, &ui.agent.cfg.v, "reasoning_effort", chosen) catch {};
    const msg = std.fmt.allocPrint(a, "effort: {s}\n", .{chosen}) catch return;
    writeOut(io, msg);
}

fn applyThinking(ui: *UiCtx, mode: ThinkingMode) void {
    ui.tctx.thinking_mode = mode;
    ui.tctx.reasoning_expanded = false;
    if (mode == .off) ui.tctx.clearLastReasoning();
    const name = thinkingName(mode);
    _ = settings.saveSetting(ui.io, ui.a, "show_thinking", JS.str(name)) catch null;
    const msg = std.fmt.allocPrint(ui.a, "Reasoning summaries: {s} (the full text is always kept in the transcript)\n", .{name}) catch return;
    writeOut(ui.io, msg);
}

fn pickThinking(ui: *UiCtx) void {
    const modes = [_]ThinkingMode{ .titles, .full, .off };
    const labels = [_][]const u8{ "titles", "full", "off" };
    const details = [_][]const u8{ "collapsed blocks (the default; ctrl+o expands)", "each step's whole summary in the conversation", "nothing anywhere" };
    var items: [modes.len]tui_input.PickerItem = undefined;
    var initial: usize = 0;
    for (modes, 0..) |m, i| {
        if (m == ui.tctx.thinking_mode) initial = i;
        items[i] = .{ .label = labels[i], .detail = details[i] };
    }
    const idx = tui_input.pickAt(ui.io, ui.a, "Reasoning summaries", &items, initial) orelse return;
    applyThinking(ui, modes[idx]);
}

/// The first time in a folder: whether the person trusts what is in it (null when they back out).
fn askTrust(io: Io, a: Allocator, cwd: []const u8) ?bool {
    const key = settings.projectKey(io, a, cwd);
    const subtitle = std.fmt.allocPrint(a, "{s}\nEither way, commands run with your permissions: zhand has no sandbox by default. Use a container for code you do not trust.", .{key}) catch "";
    const items = [_]tui_input.PickerItem{
        .{ .label = "Yes, I trust this folder", .detail = "its AGENTS.md and project skills are loaded" },
        .{ .label = "No", .detail = "its AGENTS.md and project skills are left out" },
    };
    const picked = tui_input.pickAtWithSubtitle(io, a, "Do you trust the files in this folder?", subtitle, &items, 0) orelse return null;
    return picked == 0;
}

fn trustedProject(cfg: J) bool {
    if (JS.get(cfg, "project_instructions")) |v| {
        if (v == .bool and !v.bool) return false;
    }
    return true;
}

fn agoText(a: Allocator, ts: f64) []const u8 {
    const dt = core.now() - ts;
    const s: i64 = if (dt <= 0) 0 else if (dt >= 1e15) 1_000_000_000_000_000 else @intFromFloat(dt);
    if (s < 60) return "just now";
    if (s < 3600) return std.fmt.allocPrint(a, "{d}m ago", .{@divTrunc(s, 60)}) catch "";
    if (s < 86400) return std.fmt.allocPrint(a, "{d}h ago", .{@divTrunc(s, 3600)}) catch "";
    if (s < 2 * 86400) return "yesterday";
    if (s < 30 * 86400) return std.fmt.allocPrint(a, "{d}d ago", .{@divTrunc(s, 86400)}) catch "";
    return core.localTime(ts).date(a) catch "";
}

fn resumeDetail(a: Allocator, si: session.SessionInfo) []const u8 {
    const cost_known = if (JS.get(si.meta, "cost_known")) |v| JS.truthy(v) else true;
    const cost = JS.numberField(si.meta, "cost_usd") orelse 0.0;
    const cost_s = if (cost_known and cost >= 0.01) std.fmt.allocPrint(a, " · ${d:.2}", .{cost}) catch "" else "";
    const calls: []const u8 = if (si.turns == 1) "call" else "calls";
    return std.fmt.allocPrint(a, "{s} · {s} · {d} {s}{s}", .{ si.id, agoText(a, si.updated), si.turns, calls, cost_s }) catch "";
}

fn sessionItem(a: Allocator, si: session.SessionInfo, current_path: []const u8, out_items: *std.ArrayList(tui_input.PickerItem), out_paths: *std.ArrayList([]const u8)) void {
    if (out_items.items.len >= 50) return;
    const title = if (si.title.len == 0) "(untitled)" else si.title;
    const label = std.fmt.allocPrint(a, "{s}{s}", .{ title, if (std.mem.eql(u8, si.path, current_path)) "  (current)" else "" }) catch return;
    const detail = std.fmt.allocPrint(a, "{s} · {d} turns", .{ si.id, si.turns }) catch "";
    out_items.append(a, .{ .label = label, .detail = detail }) catch return;
    out_paths.append(a, si.path) catch return;
}

const REPLAY_STEPS: usize = 40;

fn replayTurnStart(e: export_mod.Entry) bool {
    return switch (e) {
        .user => |u| !u.queued,
        else => false,
    };
}

/// Prints a dim notice block while replaying history.
fn replayNotice(tctx: *TuiCtx, text: []const u8) void {
    const ca = std.heap.c_allocator;
    const line = tui_render.renderNoticeLine(ca, text, tctx.theme) catch return;
    defer ca.free(line);
    const one = [_][]const u8{line};
    tctx.emitBlockAnsi(true, &one);
}

fn replayToolEntry(tctx: *TuiCtx, e: export_mod.ToolEntry) void {
    const io = tctx.io;
    const a = tctx.a;
    const cols = @max(40, tctx.cols);
    const disp_name = toolDisplayName(e.kind);
    const arg = toolArgText(e.kind, e.args);
    const is_bash = std.mem.eql(u8, e.kind, "bash");
    var body_text: []const u8 = "";
    var status: tui_render.ToolStatus = .ok;
    var exit_code: ?i32 = null;
    if (is_bash) {
        body_text = export_mod.bashOutput(io, a, &e);
        if (e.result) |r| {
            if (JS.get(r, "exit_code")) |v| {
                if (v == .integer) {
                    const code: i32 = @intCast(v.integer);
                    exit_code = code;
                    status = if (code == 0) .ok else .failed;
                }
            }
            if (JS.truthy(JS.get(r, "killed") orelse .null)) status = .failed;
        }
    } else if (e.result) |result| {
        if (JS.string(result, "output")) |o| {
            body_text = o;
        } else if (JS.string(result, "error")) |er| {
            body_text = er;
        } else if (result == .string) {
            body_text = result.string;
        }
    }
    const block = tui_render.renderToolBlockLines(a, disp_name, arg, body_text, status, exit_code, cols, tctx.theme, MAX_TUI_BLOCK_BYTES) catch return;
    defer tui_render.freeLines(a, block);
    tctx.emitBlockAnsi(true, block);
}

fn replayEntry(tctx: *TuiCtx, e: export_mod.Entry) void {
    const a = tctx.a;
    switch (e) {
        .user => |u| {
            tctx.commitUserBlockLocked(u.text);
            if (u.images > 0) {
                const line = std.fmt.allocPrint(a, "{d} image{s}", .{ u.images, if (u.images == 1) "" else "s" }) catch return;
                defer a.free(line);
                replayNotice(tctx, line);
            }
        },
        .assistant => |text| {
            tctx.in_reply = false;
            tctx.writeAssistantDelta(text);
            tctx.closeAssistantLine();
        },
        .finish => |f| {
            if (std.mem.trim(u8, f.summary, " \t\r\n").len > 0) {
                tctx.in_reply = false;
                tctx.writeAssistantDelta(f.summary);
                tctx.closeAssistantLine();
            }
        },
        .tool => |t| replayToolEntry(tctx, t),
        .edit => |d| {
            const who = if (JS.truthy(JS.get(d, "you") orelse .null)) "You edited the context" else "The model edited its context";
            const note = export_mod.editNote(a, d) catch "";
            const line = std.fmt.allocPrint(a, "{s} · {s}", .{ who, note }) catch return;
            defer a.free(line);
            replayNotice(tctx, line);
        },
        .compaction => |d| {
            const note = export_mod.compactionNote(a, d) catch return;
            replayNotice(tctx, note);
        },
        .interrupt => tctx.emitTurnEndStatus("interrupted", "", 0.0),
        .shared, .refusal => {},
    }
}

/// Replays the trailing conversation from the session journal onto the screen. Mirrors reference
/// `start_screen`: at most `REPLAY_STEPS` entries, starting at an unqueued user turn and printing
/// a dim notice when earlier steps were omitted.
fn replayHistory(tctx: *TuiCtx, dir: []const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(tctx.a);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    tctx.cols = @max(40, tui_input.terminalWidth());
    const all = export_mod.timeline(tctx.io, ar, dir);
    var entries: std.ArrayList(export_mod.Entry) = .empty;
    defer entries.deinit(ar);
    for (all) |e| switch (e) {
        .shared, .refusal => {},
        else => entries.append(ar, e) catch {},
    };
    if (entries.items.len == 0) return;
    var start = entries.items.len -| REPLAY_STEPS;
    while (start < entries.items.len and start > 0 and !replayTurnStart(entries.items[start])) start += 1;
    if (start > 0) {
        const note = std.fmt.allocPrint(ar, "… {d} earlier steps (/export saves the whole session)", .{start}) catch "";
        if (note.len > 0) replayNotice(tctx, note);
    }
    tctx.in_reply = false;
    for (entries.items[start..]) |e| replayEntry(tctx, e);
}

fn newSession(ui: *UiCtx) void {
    const io = ui.io;
    const a = ui.a;
    var ov = JS.clone(a, ui.overrides) catch JS.obj();
    if (ov != .object) ov = JS.obj();
    if (JS.string(ui.agent.cfg.v, "model")) |m| if (m.len != 0) JS.putStr(a, &ov, "model", m) catch {};
    if (JS.string(ui.agent.cfg.v, "reasoning_effort")) |e| if (e.len != 0) JS.putStr(a, &ov, "reasoning_effort", e) catch {};
    JS.putBool(a, &ov, "project_instructions", trustedProject(ui.agent.cfg.v)) catch {};
    const created = session.create(io, a, ui.cwd, true, ov, true) catch |e| session.CreateResult{ .err = @errorName(e) };
    switch (created) {
        .ok => |new_dir| {
            if (!ui.reopen(new_dir)) return;
            const msg = std.fmt.allocPrint(a, "New session {s}\n", .{std.fs.path.basename(new_dir)}) catch return;
            writeOut(io, msg);
        },
        .err => |m| {
            const msg = std.fmt.allocPrint(a, "cannot create a session: {s}\n", .{m}) catch return;
            writeSanitized(io, a, false, msg, 2048);
        },
    }
}

fn resumeSession(ui: *UiCtx, target_arg: ?[]const u8) void {
    const io = ui.io;
    const a = ui.a;
    if (target_arg) |raw| {
        const id = std.mem.trim(u8, raw, " \t\r\n");
        if (id.len == 0) {
            writeOut(io, "usage: /resume [SESSION_ID]\n");
            return;
        }
        const found = session.find(io, a, id) catch null;
        const target = found orelse {
            const msg = std.fmt.allocPrint(a, "No single session matches '{s}'.\n", .{id}) catch return;
            writeSanitized(io, a, false, msg, 2048);
            return;
        };
        if (std.mem.eql(u8, target, ui.session_dir)) {
            const msg = std.fmt.allocPrint(a, "session: {s} (already active)\n", .{std.fs.path.basename(target)}) catch return;
            writeOut(io, msg);
            return;
        }
        if (!ui.reopen(target)) return;
        const msg = std.fmt.allocPrint(a, "Resumed {s}\n", .{std.fs.path.basename(target)}) catch return;
        writeOut(io, msg);
        return;
    }
    var items: std.ArrayList(tui_input.PickerItem) = .empty;
    defer items.deinit(a);
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(a);
    const infos = session.forCwd(io, a, ui.cwd, false) catch &.{};
    for (infos) |si| {
        if (std.mem.eql(u8, si.path, ui.session_dir)) continue;
        if (items.items.len >= 50) break;
        const title = if (si.title.len == 0) "(no title)" else si.title;
        const detail = resumeDetail(a, si);
        items.append(a, .{ .label = title, .detail = detail }) catch return;
        paths.append(a, si.path) catch return;
    }
    if (items.items.len == 0) {
        writeOut(io, "No earlier sessions in this folder (`zhand sessions list --all` lists every folder's).\n");
        return;
    }
    const picked = tui_input.pickFiltered(io, a, "Resume a session", "", items.items, 0, null) orelse return;
    const idx = switch (picked) {
        .row => |i| i,
        .typed => return,
    };
    if (idx >= paths.items.len) return;
    const target = paths.items[idx];
    if (!ui.reopen(target)) return;
    const msg = std.fmt.allocPrint(a, "Resumed {s}\n", .{std.fs.path.basename(target)}) catch return;
    writeOut(io, msg);
}

fn pickSession(ui: *UiCtx) void {
    const io = ui.io;
    const a = ui.a;
    var items: std.ArrayList(tui_input.PickerItem) = .empty;
    defer items.deinit(a);
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(a);
    if (session.info(io, a, ui.session_dir) catch null) |cur| sessionItem(a, cur, ui.session_dir, &items, &paths);
    const infos = session.forCwd(io, a, ui.cwd, false) catch &.{};
    for (infos) |si| {
        if (std.mem.eql(u8, si.path, ui.session_dir)) continue;
        sessionItem(a, si, ui.session_dir, &items, &paths);
    }
    if (items.items.len == 0) {
        writeOut(io, "No sessions in this folder.\n");
        return;
    }
    const idx = tui_input.pick(io, a, "Switch session", items.items) orelse return;
    const target = paths.items[idx];
    if (std.mem.eql(u8, target, ui.session_dir)) {
        const msg = std.fmt.allocPrint(a, "session: {s} (already active)\n", .{std.fs.path.basename(target)}) catch return;
        writeOut(io, msg);
        return;
    }
    if (ui.reopen(target)) {
        const msg = std.fmt.allocPrint(a, "session: {s}\n", .{std.fs.path.basename(target)}) catch return;
        writeOut(io, msg);
    }
}

fn snapshotLabel(a: Allocator, text: []const u8) []const u8 {
    const line = if (std.mem.indexOfScalar(u8, text, '\n')) |i| text[0..i] else text;
    return tui_render.oneLine(a, line, 120) catch "turn";
}

fn snapshotFor(ui: *UiCtx) snapshots_mod.Snapshots {
    return snapshots_mod.Snapshots.create(ui.io, ui.a, ui.session_dir, ui.workdir());
}

fn printChanges(ui: *UiCtx, changes: []const snapshots_mod.Change) void {
    const io = ui.io;
    const a = ui.a;
    for (changes) |c| {
        const st = tui_render.oneLine(a, c.status, 12) catch "?";
        defer a.free(st);
        const path = tui_render.oneLine(a, c.path, 240) catch "?";
        defer a.free(path);
        const line = std.fmt.allocPrint(a, "  {s} {s}\n", .{ st, path }) catch continue;
        writeOut(io, line);
    }
}

fn showDiff(ui: *UiCtx) void {
    const io = ui.io;
    const a = ui.a;
    var snaps = snapshotFor(ui);
    const entries = snaps.readEntries();
    if (entries.array.items.len == 0) {
        writeOut(io, "No checkpoints yet. Send a message first; /diff shows what changed since then.\n");
        return;
    }
    const last = entries.array.items[entries.array.items.len - 1];
    const cid = JS.string(last, "commit") orelse {
        writeOut(io, "No checkpoint commit recorded.\n");
        return;
    };
    switch (snaps.diff(cid, null, 12000, "")) {
        .ok => |d| {
            if (d.files.array.items.len == 0) {
                writeOut(io, "No file changes since your last message.\n");
                return;
            }
            const head = std.fmt.allocPrint(a, "Changes since your last message ({d} file{s}):\n", .{ d.files.array.items.len, if (d.files.array.items.len == 1) "" else "s" }) catch "Changes:\n";
            writeOut(io, head);
            for (d.files.array.items) |f| {
                const st = tui_render.oneLine(a, JS.string(f, "status") orelse "?", 12) catch "?";
                defer a.free(st);
                const path = tui_render.oneLine(a, JS.string(f, "path") orelse "?", 240) catch "?";
                defer a.free(path);
                const line = std.fmt.allocPrint(a, "  {s} {s}\n", .{ st, path }) catch continue;
                writeOut(io, line);
            }
            if (d.patch.len > 0) {
                writeSanitized(io, a, true, d.patch, 12000);
                if (d.patch[d.patch.len - 1] != '\n') writeOut(io, "\n");
            }
            if (d.cut) writeOut(io, "  (patch truncated)\n");
        },
        .err => |m| {
            const msg = std.fmt.allocPrint(a, "diff: {s}\n", .{m}) catch return;
            writeSanitized(io, a, false, msg, 2048);
        },
    }
}

fn undoFiles(ui: *UiCtx) void {
    const io = ui.io;
    const a = ui.a;
    var snaps = snapshotFor(ui);
    switch (snaps.undo(true)) {
        .ok => |res_opt| {
            if (res_opt) |res| {
                const msg = std.fmt.allocPrint(a, "Restored {d} file{s} to before your last message:\n", .{ res.changes.len, if (res.changes.len == 1) "" else "s" }) catch "Restored files:\n";
                writeOut(io, msg);
                printChanges(ui, res.changes);
            } else writeOut(io, "No checkpoint to undo.\n");
        },
        .err => |m| {
            const msg = std.fmt.allocPrint(a, "undo: {s}\n", .{m}) catch return;
            writeSanitized(io, a, false, msg, 2048);
        },
    }
}

fn branchSession(ui: *UiCtx) void {
    const io = ui.io;
    const a = ui.a;
    const created = session.fork(io, a, ui.session_dir) catch |e| session.CreateResult{ .err = @errorName(e) };
    switch (created) {
        .ok => |new_dir| {
            if (ui.reopen(new_dir)) {
                const msg = std.fmt.allocPrint(a, "Branched to {s}\n", .{std.fs.path.basename(new_dir)}) catch return;
                writeOut(io, msg);
            }
        },
        .err => |m| {
            const msg = std.fmt.allocPrint(a, "cannot branch: {s}\n", .{m}) catch return;
            writeSanitized(io, a, false, msg, 2048);
        },
    }
}

fn renameSession(ui: *UiCtx, arg_raw: []const u8) void {
    const io = ui.io;
    const a = ui.a;
    const arg = std.mem.trim(u8, arg_raw, " \t\r\n");
    if (arg.len == 0) {
        writeOut(io, "Usage: /rename <title>\n");
        return;
    }
    session.setTitle(io, a, ui.session_dir, arg) catch |e| {
        const msg = std.fmt.allocPrint(a, "cannot rename: {s}\n", .{@errorName(e)}) catch return;
        writeSanitizedLine(io, a, false, msg, 2048);
        return;
    };
    const msg = std.fmt.allocPrint(a, "Renamed: {s}\n", .{arg}) catch return;
    writeSanitizedLine(io, a, true, msg, 4096);
}

fn openContextEditor(ui: *UiCtx) void {
    const io = ui.io;
    const a = ui.a;
    const path = std.fs.path.join(a, &.{ ui.session_dir, "transcript.json" }) catch return;
    const before = fsutil.readFileNoLimit(io, a, path);
    defer if (before) |bytes| a.free(bytes);
    const editor_cmd = env.get("VISUAL") orelse env.get("EDITOR") orelse "vi";
    const shell_cmd = std.fmt.allocPrint(a, "{s} \"$1\"", .{editor_cmd}) catch return;
    defer a.free(shell_cmd);
    var child = std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", shell_cmd, "sh", path },
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch {
        const msg = std.fmt.allocPrint(a, "/context failed: cannot run {s}\n", .{editor_cmd}) catch return;
        writeSanitizedLine(io, a, false, msg, 2048);
        return;
    };
    _ = child.wait(io) catch {
        const msg = std.fmt.allocPrint(a, "/context failed: cannot run {s}\n", .{editor_cmd}) catch return;
        writeSanitizedLine(io, a, false, msg, 2048);
        return;
    };
    const after = fsutil.readFileNoLimit(io, a, path);
    defer if (after) |bytes| a.free(bytes);
    const unchanged = if (before) |b|
        (if (after) |af| std.mem.eql(u8, b, af) else false)
    else
        after == null;
    if (unchanged) {
        writeOut(io, "The context is unchanged.\n");
    } else {
        writeOut(io, "Your edits are sent with the next message (an invalid edit is reported and ignored).\n");
    }
}

fn exportSession(ui: *UiCtx, arg_raw: []const u8) void {
    const io = ui.io;
    const a = ui.a;
    const arg = std.mem.trim(u8, arg_raw, " \t\r\n");
    const home = env.getOr("HOME", "/root");
    const target = exportTargetPath(a, ui.cwd, ui.session_dir, arg, home) catch return;
    const markdown = isMarkdownExportPath(target);
    const text = (if (markdown) export_mod.exportMarkdown(io, a, ui.session_dir) else export_mod.exportHtml(io, a, ui.session_dir)) catch |e| {
        const msg = std.fmt.allocPrint(a, "/export failed, {s}: {s}\n", .{ @errorName(e), target }) catch return;
        writeSanitizedLine(io, a, false, msg, 4096);
        return;
    };
    fsutil.writeFile(io, a, target, text, null) catch |e| {
        const msg = std.fmt.allocPrint(a, "/export failed, {s}: {s}\n", .{ @errorName(e), target }) catch return;
        writeSanitizedLine(io, a, false, msg, 4096);
        return;
    };
    const shown = tildePath(a, target, home) catch target;
    const msg = std.fmt.allocPrint(a, "Saved {s}\n", .{shown}) catch return;
    writeSanitizedLine(io, a, true, msg, 4096);
}

fn showUsage(ui: *UiCtx) void {
    const text = usageText(ui.a, ui.agent.meta) catch return;
    writeSanitizedLine(ui.io, ui.a, true, text, 4096);
}

fn applyTheme(ui: *UiCtx, name: []const u8) void {
    const io = ui.io;
    const a = ui.a;
    const saved: ?[]const u8 = settings.saveSetting(io, a, "theme", JS.str(name)) catch null;
    if (saved) |problem| {
        const msg = std.fmt.allocPrint(a, "cannot save theme: {s}\n", .{problem}) catch return;
        writeSanitizedLine(io, a, false, msg, 2048);
    }
    const loaded = settings.loadSettings(io, a);
    ui.tctx.theme = tui_render.detectThemeWith(name, asciiGlyphsEnabled(loaded, &ui.agent.cfg));
    const msg = std.fmt.allocPrint(a, "Theme: {s}\n", .{name}) catch return;
    writeOut(io, msg);
}

fn themeCommand(ui: *UiCtx, arg_raw: []const u8) void {
    const io = ui.io;
    const a = ui.a;
    const arg = std.mem.trim(u8, arg_raw, " \t\r\n");
    if (arg.len == 0) {
        const st = settings.loadSettings(io, a);
        const current = JS.string(st, "theme") orelse "auto";
        const msg = std.fmt.allocPrint(a, "Theme: {s} · /theme light, /theme dark or /theme auto\n", .{current}) catch return;
        writeSanitizedLine(io, a, true, msg, 1024);
        return;
    }
    if (std.mem.eql(u8, arg, "light") or std.mem.eql(u8, arg, "dark") or std.mem.eql(u8, arg, "auto")) {
        applyTheme(ui, arg);
        return;
    }
    writeOut(io, "/theme takes one of: auto, dark, light\n");
}

fn listMcpServers(ui: *UiCtx, arg_raw: []const u8) void {
    const io = ui.io;
    const a = ui.a;
    const st = settings.loadSettings(io, a);
    const found = mcp_mod.servers(a, st) catch return;
    if (found.len == 0) {
        writeOut(io, "No MCP servers: `zhand mcp add NAME -- COMMAND` adds one.\n");
    } else {
        for (found) |srv| {
            const desc = mcp_mod.describe(a, srv.spec) catch "";
            const line = std.fmt.allocPrint(a, "   {s}  {s}\n", .{ srv.name, desc }) catch continue;
            writeSanitized(io, a, true, line, 4096);
        }
    }
    const arg = std.mem.trim(u8, arg_raw, " \t\r\n");
    if (arg.len > 0) {
        const note = std.fmt.allocPrint(a, "`zhand mcp tools {s}` lists a server's tools.\n", .{arg}) catch return;
        writeSanitized(io, a, true, note, 2048);
    }
}

fn listSkills(ui: *UiCtx) void {
    const io = ui.io;
    const a = ui.a;
    const found = skills_mod.skills(io, a, ui.cwd, trustedProject(ui.agent.cfg.v)) catch return;
    if (found.len == 0) {
        writeOut(io, "No skills: `zhand skills` says where they go.\n");
        return;
    }
    var name_w: usize = 0;
    for (found) |skill| name_w = @max(name_w, tui_render.displayWidth(skill.name) + 2);
    for (found) |skill| {
        const width = tui_render.displayWidth(skill.name);
        const pad_len = name_w -| width;
        const pad = a.alloc(u8, pad_len) catch continue;
        @memset(pad, ' ');
        const line = std.fmt.allocPrint(a, "   {s}{s}  {s}\n", .{ skill.name, pad, skill.description }) catch continue;
        writeSanitized(io, a, true, line, 8192);
    }
}

fn handleLogin(ui: *UiCtx, rest: []const u8) void {
    const io = ui.io;
    const a = ui.a;
    const toks = splitArgs(a, rest) catch return;
    var service: ?[]const u8 = null;
    var key_env: ?[]const u8 = null;
    var make_default = false;
    var wants_help = false;
    var i: usize = 0;
    while (i < toks.len) : (i += 1) {
        const tok = toks[i];
        if (std.mem.eql(u8, tok, "--key-env")) {
            if (i + 1 < toks.len) {
                i += 1;
                key_env = toks[i];
            }
            continue;
        }
        if (std.mem.startsWith(u8, tok, "--key-env=")) {
            key_env = tok["--key-env=".len..];
            continue;
        }
        if (std.mem.eql(u8, tok, "--default")) {
            make_default = true;
            continue;
        }
        if (std.mem.eql(u8, tok, "--help") or std.mem.eql(u8, tok, "-h")) {
            wants_help = true;
            continue;
        }
        if (std.mem.startsWith(u8, tok, "-")) continue;
        if (service == null) service = tok;
    }
    if (wants_help) {
        _ = commands.runLogin(io, a, toks);
        return;
    }
    // Bare `/login` offers every provider the CLI can sign in or save a key for.
    if (key_env == null and service == null) {
        var items: [connections.SERVICES.len + 1]tui_input.PickerItem = undefined;
        items[0] = .{ .label = "ChatGPT", .detail = "sign in with ChatGPT" };
        for (connections.SERVICES, 1..) |spec, idx| {
            items[idx] = .{ .label = spec.label, .detail = spec.api_key_env };
        }
        const picked = tui_input.pick(io, a, "Sign in with ChatGPT or save an API key", &items) orelse return;
        if (picked == 0) {
            _ = commands.runLogin(io, a, toks);
            return;
        }
        service = connections.SERVICES[picked - 1].name;
    }
    var label: []const u8 = "";
    var service_spec: ?connections.Service = null;
    if (key_env) |name| {
        label = name;
    } else if (service) |svc| {
        if (!std.mem.eql(u8, svc, "chatgpt")) {
            if (connections.service(svc)) |spec| {
                service_spec = spec;
                key_env = spec.api_key_env;
                label = spec.label;
            }
        }
    }
    if (key_env) |name| {
        if (make_default) {
            if (service_spec) |spec| {
                if (auth.apiKey(io, a, name)) |existing| {
                    if (existing.len != 0) {
                        var extra = JS.obj();
                        if (spec.api_base.len > 0) JS.putStr(a, &extra, "api_base", spec.api_base) catch {};
                        if (spec.api_key_env.len > 0) JS.putStr(a, &extra, "api_key_env", spec.api_key_env) catch {};
                        if (spec.model.len > 0) JS.putStr(a, &extra, "model", spec.model) catch {};
                        const def_res = connections.setDefaultProvider(io, a, spec.provider, extra) catch |e| {
                            printErrMsg(io, a, std.fmt.allocPrint(a, "cannot make {s} the default: {s}", .{ label, @errorName(e) }) catch "cannot save default provider");
                            return;
                        };
                        switch (def_res) {
                            .ok => {},
                            .err => |m| {
                                printErrMsg(io, a, std.fmt.allocPrint(a, "cannot make {s} the default: {s}", .{ label, m }) catch "cannot save default provider");
                                return;
                            },
                        }
                        JS.putStr(a, &ui.agent.cfg.v, "provider", spec.provider) catch {};
                        JS.putStr(a, &ui.agent.cfg.v, "api_key_env", spec.api_key_env) catch {};
                        if (spec.api_base.len > 0) JS.putStr(a, &ui.agent.cfg.v, "api_base", spec.api_base) catch {};
                        if (spec.model.len > 0) JS.putStr(a, &ui.agent.cfg.v, "model", spec.model) catch {};
                        writeOut(io, "Switched this session and new sessions to that connection.\n");
                        return;
                    }
                }
            }
        }
        const prompt = std.fmt.allocPrint(a, "API key for {s} (hidden): ", .{label}) catch "API key: ";
        const secret_opt = tui_input.readSecret(io, a, prompt);
        if (secret_opt) |secret_raw| {
            const secret = std.mem.trim(u8, secret_raw, " \t\r\n");
            if (secret.len == 0) {
                printErrMsg(io, a, "No key given; nothing was saved.");
                return;
            }
            const store = auth.Store.init(io, a) catch {
                printErrMsg(io, a, "cannot open auth store");
                return;
            };
            _ = store.setApiKey(name, secret) catch |e| {
                const msg = std.fmt.allocPrint(a, "cannot save API key: {s}", .{@errorName(e)}) catch "cannot save API key";
                printErrMsg(io, a, msg);
                return;
            };
            const msg = std.fmt.allocPrint(a, "Saved {s} in {s} (mode 0600). It is used when {s} is not set in the environment.\n", .{ label, store.path, name }) catch "Saved API key.\n";
            writeSanitized(io, a, true, msg, 2048);
            if (make_default) {
                if (service_spec) |spec| {
                    JS.putStr(a, &ui.agent.cfg.v, "provider", spec.provider) catch {};
                    JS.putStr(a, &ui.agent.cfg.v, "api_key_env", spec.api_key_env) catch {};
                    if (spec.api_base.len > 0) JS.putStr(a, &ui.agent.cfg.v, "api_base", spec.api_base) catch {};
                    if (spec.model.len > 0) JS.putStr(a, &ui.agent.cfg.v, "model", spec.model) catch {};
                    writeOut(io, "Switched this session to that connection.\n");
                }
            }
        } else printErrMsg(io, a, "No key given; nothing was saved.");
        return;
    }
    // ChatGPT OAuth (and CLI-compatible flags) reuse the existing login flow.
    _ = commands.runLogin(io, a, toks);
}

fn handleLogout(ui: *UiCtx, rest: []const u8) void {
    const toks = splitArgs(ui.a, rest) catch return;
    _ = commands.runLogout(ui.io, ui.a, toks);
}

fn raceReviewText(a: Allocator, rj: J, max_bytes: usize) ![]u8 {
    var tmp = std.heap.ArenaAllocator.init(a);
    defer tmp.deinit();
    const t = tmp.allocator();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t);
    const append = struct {
        fn f(list: *std.ArrayList(u8), aa: Allocator, limit: usize, s: []const u8) void {
            if (list.items.len >= limit) return;
            const room = limit - list.items.len;
            list.appendSlice(aa, s[0..@min(room, s.len)]) catch {};
        }
    }.f;
    const field = struct {
        fn f(aa: Allocator, j: J, key: []const u8, cells: usize) []const u8 {
            const s = JS.string(j, key) orelse "";
            return tui_render.oneLine(aa, s, cells) catch "";
        }
    }.f;
    const id = field(t, rj, "id", 80);
    const status = field(t, rj, "status", 30);
    const task = field(t, rj, "task", 300);
    const winner = field(t, rj, "winner_label", 80);
    const err_text = field(t, rj, "error", 240);
    const apply_err = field(t, rj, "apply_error", 240);
    append(&out, t, max_bytes, try std.fmt.allocPrint(t, "Race {s} [{s}]\n", .{ id, status }));
    if (task.len > 0) append(&out, t, max_bytes, try std.fmt.allocPrint(t, "  task: {s}\n", .{task}));
    if (winner.len > 0) append(&out, t, max_bytes, try std.fmt.allocPrint(t, "  winner: {s}\n", .{winner}));
    if (err_text.len > 0) append(&out, t, max_bytes, try std.fmt.allocPrint(t, "  error: {s}\n", .{err_text}));
    if (apply_err.len > 0) append(&out, t, max_bytes, try std.fmt.allocPrint(t, "  apply error: {s}\n", .{apply_err}));
    if (JS.get(rj, "racers")) |racers| if (racers == .array) {
        append(&out, t, max_bytes, "  racers:\n");
        for (racers.array.items[0..@min(racers.array.items.len, 8)]) |rc| {
            const label = field(t, rc, "label", 32);
            const rstatus = field(t, rc, "status", 24);
            const eligible = JS.truthy(JS.get(rc, "eligible") orelse .null);
            const summary = field(t, rc, "summary", 160);
            const patch = field(t, rc, "patch_path", 160);
            var count: i64 = 0;
            if (JS.get(rc, "changed_files")) |cf| {
                if (cf == .array) count = @intCast(cf.array.items.len);
            }
            const score = JS.numberField(rc, "score");
            if (score) |sc| {
                append(&out, t, max_bytes, try std.fmt.allocPrint(t, "    {s} {s}{s} score={d:.2} files={d}\n", .{ label, rstatus, if (eligible) " eligible" else "", sc, count }));
            } else {
                append(&out, t, max_bytes, try std.fmt.allocPrint(t, "    {s} {s}{s} files={d}\n", .{ label, rstatus, if (eligible) " eligible" else "", count }));
            }
            if (summary.len > 0) append(&out, t, max_bytes, try std.fmt.allocPrint(t, "      {s}\n", .{summary}));
            if (patch.len > 0) append(&out, t, max_bytes, try std.fmt.allocPrint(t, "      patch: {s}\n", .{patch}));
        }
    };
    return a.dupe(u8, out.items);
}

fn printRaceOp(ui: *UiCtx, res: race_mod.OpResult) void {
    switch (res) {
        .ok => |v| {
            const text = JS.unicode(ui.a, v) catch "{}";
            writeSanitized(ui.io, ui.a, true, text, 65536);
            writeOut(ui.io, "\n");
        },
        .err => |m| {
            const msg = std.fmt.allocPrint(ui.a, "race: {s}\n", .{m}) catch return;
            writeSanitized(ui.io, ui.a, false, msg, 2048);
        },
    }
}

fn raceActions(ui: *UiCtx, rj: J) void {
    const status = JS.string(rj, "status") orelse "";
    const id = JS.string(rj, "id") orelse return;
    if (std.mem.eql(u8, status, "awaiting_apply")) {
        const items = [_]tui_input.PickerItem{
            .{ .label = "Keep race (do not apply)", .detail = "Nothing is written to the repository" },
            .{ .label = "Apply winner (explicit confirmation)", .detail = "Writes the winner decision to the target repository" },
        };
        if (tui_input.pick(ui.io, ui.a, "Race is ready to apply. Apply the winner?", &items)) |idx| {
            if (idx == 1) printRaceOp(ui, race_mod.apply(ui.io, ui.a, id, true));
        }
        return;
    }
    if (std.mem.eql(u8, status, "running") or std.mem.eql(u8, status, "created") or std.mem.eql(u8, status, "validating") or std.mem.eql(u8, status, "judging")) {
        const items = [_]tui_input.PickerItem{
            .{ .label = "Keep race running", .detail = "Leave it untouched" },
            .{ .label = "Cancel race", .detail = "Stop execution and mark it canceled" },
        };
        if (tui_input.pick(ui.io, ui.a, "Cancel this race?", &items)) |idx| {
            if (idx == 1) printRaceOp(ui, race_mod.cancel(ui.io, ui.a, id));
        }
    }
}

fn showRaceReview(ui: *UiCtx, id: []const u8) void {
    switch (race_mod.status(ui.io, ui.a, id)) {
        .ok => |rj| {
            const review = raceReviewText(ui.a, rj, 8192) catch "Race review unavailable.\n";
            writeOut(ui.io, review);
            raceActions(ui, rj);
        },
        .err => |m| {
            const msg = std.fmt.allocPrint(ui.a, "race: {s}\n", .{m}) catch return;
            writeSanitized(ui.io, ui.a, false, msg, 2048);
        },
    }
}

fn pickRace(ui: *UiCtx) void {
    const io = ui.io;
    const a = ui.a;
    switch (race_mod.list(io, a)) {
        .ok => |listj| {
            if (listj != .array or listj.array.items.len == 0) {
                writeOut(io, "No races yet. Start one with the `race` command.\n");
                return;
            }
            var items: std.ArrayList(tui_input.PickerItem) = .empty;
            defer items.deinit(a);
            var ids: std.ArrayList([]const u8) = .empty;
            defer ids.deinit(a);
            const limit = @min(listj.array.items.len, 50);
            for (listj.array.items[0..limit]) |r| {
                const id = JS.string(r, "id") orelse continue;
                const label = tui_render.oneLine(a, id, 48) catch id;
                const status = JS.string(r, "status") orelse "?";
                const task = tui_render.oneLine(a, JS.string(r, "task") orelse "", 64) catch "";
                const detail = std.fmt.allocPrint(a, "{s} · {s}", .{ status, task }) catch status;
                items.append(a, .{ .label = label, .detail = detail }) catch continue;
                ids.append(a, id) catch continue;
            }
            if (items.items.len == 0) {
                writeOut(io, "No races available.\n");
                return;
            }
            const idx = tui_input.pick(io, a, "Races (experimental) — choose one to review", items.items) orelse return;
            showRaceReview(ui, ids.items[idx]);
        },
        .err => |m| {
            const msg = std.fmt.allocPrint(a, "race: {s}\n", .{m}) catch return;
            writeSanitized(io, a, false, msg, 2048);
        },
    }
}

fn handleRace(ui: *UiCtx, rest_in: []const u8) void {
    const io = ui.io;
    const a = ui.a;
    const st = settings.loadSettings(io, a);
    if (!features.enabledJ(st, .race)) {
        writeOut(io, "race is experimental and disabled; enable race_enabled or ZHAND_RACE=1\n");
        return;
    }
    const rest = std.mem.trim(u8, rest_in, " \t\r\n");
    if (rest.len == 0) {
        pickRace(ui);
        return;
    }
    if (std.mem.eql(u8, rest, "list")) {
        printRaceOp(ui, race_mod.list(io, a));
        return;
    }
    if (std.mem.startsWith(u8, rest, "status ")) {
        printRaceOp(ui, race_mod.status(io, a, std.mem.trim(u8, rest["status ".len..], " \t")));
        return;
    }
    if (std.mem.startsWith(u8, rest, "review ")) {
        showRaceReview(ui, std.mem.trim(u8, rest["review ".len..], " \t"));
        return;
    }
    if (std.mem.startsWith(u8, rest, "cancel ")) {
        printRaceOp(ui, race_mod.cancel(io, a, std.mem.trim(u8, rest["cancel ".len..], " \t")));
        return;
    }
    if (std.mem.startsWith(u8, rest, "apply ")) {
        var it = std.mem.tokenizeAny(u8, rest["apply ".len..], " \t");
        const id = it.next() orelse "";
        const confirm = it.next() orelse "";
        if (!std.mem.eql(u8, confirm, "yes")) {
            writeOut(io, "race apply needs explicit confirmation: /race apply ID yes\n");
            return;
        }
        printRaceOp(ui, race_mod.apply(io, a, id, true));
        return;
    }
    writeOut(io, "usage: /race [list|review ID|status ID|cancel ID|apply ID yes]\n");
}

fn copyTextToClipboard(ui: *UiCtx, text: []const u8, what: []const u8) void {
    const io = ui.io;
    const a = ui.a;
    const chars = std.unicode.utf8CountCodepoints(text) catch text.len;
    switch (clipboard.copyText(io, a, text)) {
        .system => {
            const msg = std.fmt.allocPrint(a, "Copied the model's {s} ({d} characters).\n", .{ what, chars }) catch "Copied the reply.\n";
            writeSanitized(io, a, true, msg, 512);
        },
        .osc52 => {
            if (clipboard.osc52(a, text)) |seq| writeOut(io, seq) else |_| {}
            const msg = std.fmt.allocPrint(a, "Copied the model's {s} ({d} characters; through the terminal's clipboard where it allows that).\n", .{ what, chars }) catch "Copied the reply through the terminal's clipboard.\n";
            writeSanitized(io, a, true, msg, 512);
        },
    }
}

fn lastCodeBlock(text: []const u8) ?[]const u8 {
    var i: usize = 0;
    var block_start: ?usize = null;
    var last: ?[]const u8 = null;
    while (i <= text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
        const line = std.mem.trimStart(u8, text[i..nl], " \t");
        if (std.mem.startsWith(u8, line, "```")) {
            if (block_start) |bs| {
                last = text[bs..i];
                block_start = null;
            } else if (nl < text.len) {
                block_start = nl + 1;
            }
        }
        if (nl >= text.len) break;
        i = nl + 1;
    }
    if (block_start) |bs| last = text[bs..];
    return last;
}

fn copyReplyCommand(ui: *UiCtx, arg: []const u8) void {
    const io = ui.io;
    const a = ui.a;
    var code = false;
    var nth: usize = 1;
    if (std.mem.eql(u8, arg, "code")) {
        code = true;
    } else if (arg.len > 0) {
        nth = std.fmt.parseInt(usize, arg, 10) catch {
            writeOut(io, "Use /copy, /copy N (the Nth reply from the end) or /copy code.\n");
            return;
        };
        if (nth == 0) {
            writeOut(io, "Use /copy, /copy N (the Nth reply from the end) or /copy code.\n");
            return;
        }
    }
    var replies: std.ArrayList([]const u8) = .empty;
    defer replies.deinit(a);
    for (export_mod.timeline(io, a, ui.session_dir)) |e| {
        const said: []const u8 = switch (e) {
            .assistant => |text| text,
            .finish => |f| f.summary,
            else => continue,
        };
        if (std.mem.trim(u8, said, " \t\r\n").len > 0) replies.append(a, said) catch {};
    }
    if (replies.items.len == 0) {
        writeOut(io, "No reply to copy yet.\n");
        return;
    }
    if (nth > replies.items.len) {
        const msg = std.fmt.allocPrint(a, "There {s} {d} repl{s} to copy from.\n", .{ if (replies.items.len == 1) "is" else "are", replies.items.len, if (replies.items.len == 1) "y" else "ies" }) catch "Nothing to copy.\n";
        writeOut(io, msg);
        return;
    }
    const reply = replies.items[replies.items.len - nth];
    const which = if (nth == 1)
        "last reply"
    else
        std.fmt.allocPrint(a, "reply {d} from the end", .{nth}) catch "reply";
    if (code) {
        const block = lastCodeBlock(reply) orelse {
            writeOut(io, "No code block in the model's last reply.\n");
            return;
        };
        const what = std.fmt.allocPrint(a, "code block from the {s}", .{which}) catch "code block";
        copyTextToClipboard(ui, block, what);
    } else {
        copyTextToClipboard(ui, reply, which);
    }
}

const FoundImage = union(enum) {
    data_url: []const u8,
    base64: struct { mime: []const u8, data: []const u8 },
};

fn lastImageIn(v: J) ?FoundImage {
    switch (v) {
        .array => |arr| {
            var i = arr.items.len;
            while (i > 0) {
                i -= 1;
                if (lastImageIn(arr.items[i])) |found| return found;
            }
        },
        .object => |obj| {
            const kind = JS.string(v, "type") orelse "";
            if (std.mem.eql(u8, kind, "input_image") or std.mem.eql(u8, kind, "image_url")) {
                if (JS.get(v, "image_url")) |iu| {
                    if (iu == .string and std.mem.startsWith(u8, iu.string, "data:image/")) return .{ .data_url = iu.string };
                    if (iu == .object) {
                        if (JS.string(iu, "url")) |url| {
                            if (std.mem.startsWith(u8, url, "data:image/")) return .{ .data_url = url };
                        }
                    }
                }
            }
            if (std.mem.eql(u8, kind, "image")) {
                if (JS.get(v, "source")) |src| {
                    if (src == .object) {
                        const media = JS.string(src, "media_type") orelse "";
                        if (JS.string(src, "data")) |data| {
                            if (std.mem.startsWith(u8, media, "image/")) return .{ .base64 = .{ .mime = media, .data = data } };
                        }
                    }
                }
            }
            var it = obj.iterator();
            while (it.next()) |entry| {
                if (JS.string(v, "text") != null and std.mem.eql(u8, entry.key_ptr.*, "text")) continue;
                if (lastImageIn(entry.value_ptr.*)) |found| return found;
            }
        },
        else => {},
    }
    return null;
}

fn decodeFoundImage(ui: *UiCtx, found: FoundImage) ?struct { bytes: []u8, mime: []const u8 } {
    const a = ui.a;
    const max = maxImageBytes(ui.agent);
    if (max == 0) return null;
    switch (found) {
        .data_url => |url| {
            const du = providers.dataUrl(url) orelse return null;
            if (!allowedImageMime(du.media)) return null;
            const size = std.base64.standard.Decoder.calcSizeForSlice(du.data) catch return null;
            if (size == 0 or size > max) return null;
            const bytes = a.alloc(u8, size) catch return null;
            std.base64.standard.Decoder.decode(bytes, du.data) catch return null;
            const mime = detectImageMime(bytes) orelse return null;
            return .{ .bytes = bytes, .mime = mime };
        },
        .base64 => |b| {
            if (!allowedImageMime(b.mime)) return null;
            const size = std.base64.standard.Decoder.calcSizeForSlice(b.data) catch return null;
            if (size == 0 or size > max) return null;
            const bytes = a.alloc(u8, size) catch return null;
            std.base64.standard.Decoder.decode(bytes, b.data) catch return null;
            const mime = detectImageMime(bytes) orelse return null;
            return .{ .bytes = bytes, .mime = mime };
        },
    }
}

fn copyImageCommand(ui: *UiCtx, arg: []const u8) void {
    const io = ui.io;
    const a = ui.a;
    const max = maxImageBytes(ui.agent);
    if (max == 0) {
        writeOut(io, "Image attachments are disabled (image_max_bytes <= 0).\n");
        return;
    }
    var bytes: []const u8 = "";
    var mime: []const u8 = "";
    if (arg.len > 0) {
        const path = normalizeAttachPath(arg);
        const full = if (std.fs.path.isAbsolute(path)) path else (std.fs.path.join(a, &.{ ui.workdir(), path }) catch {
            writeOut(io, "Could not read that image path.\n");
            return;
        });
        const st = Io.Dir.cwd().statFile(io, full, .{}) catch {
            writeOut(io, "Could not open that image file.\n");
            return;
        };
        if (st.kind != .file) {
            writeOut(io, "That path is not a regular image file.\n");
            return;
        }
        if (st.size > max) {
            writeOut(io, "That image is above the image_max_bytes limit.\n");
            return;
        }
        const data = fsutil.readFile(io, a, full, max) orelse {
            writeOut(io, "Could not read that image file.\n");
            return;
        };
        mime = detectImageMime(data) orelse {
            writeOut(io, "That file is not a PNG, JPEG, GIF or WebP image.\n");
            return;
        };
        bytes = data;
    } else if (ui.attachments.items.len > 0) {
        const att = ui.attachments.items[ui.attachments.items.len - 1];
        if (fsutil.readFile(io, a, att.saved_path, max)) |data| {
            bytes = data;
            mime = detectImageMime(data) orelse att.mime;
        } else if (decodeFoundImage(ui, .{ .data_url = att.data_url })) |decoded| {
            bytes = decoded.bytes;
            mime = decoded.mime;
        }
    } else if (lastImageIn(ui.agent.items)) |found| {
        if (decodeFoundImage(ui, found)) |decoded| {
            bytes = decoded.bytes;
            mime = decoded.mime;
        }
    }
    if (bytes.len == 0 or mime.len == 0) {
        writeOut(io, "No image to copy: attach one first or use /copy image PATH.\n");
        return;
    }
    if (clipboard.copyImage(io, a, bytes, mime)) {
        writeOut(io, "Copied the image to the clipboard.\n");
    } else {
        writeOut(io, "Could not copy the image to the system clipboard (install wl-copy or xclip, or use an image clipboard tool on macOS).\n");
    }
}

const SlashOutcome = enum { handled, quit, not_command };

fn handleSlash(ui: *UiCtx, trimmed: []const u8) SlashOutcome {
    const io = ui.io;
    const a = ui.a;
    if (std.mem.eql(u8, trimmed, "/quit") or std.mem.eql(u8, trimmed, "/exit")) return .quit;
    if (std.mem.eql(u8, trimmed, "/help")) {
        for (tui_input.COMMANDS) |cmd| {
            const line = std.fmt.allocPrint(a, "  {s:<14} {s}\n", .{ cmd.name, cmd.description }) catch continue;
            writeOut(io, line);
        }
        writeOut(io, "Type a message and press Enter. / opens commands (Tab completes, ↑↓ selects, Esc closes).\n");
        writeOut(io, "Keys: ↑/↓ history (or move between lines) · Alt/Ctrl/Shift-Enter or Ctrl-J new line · Ctrl-R search sent history · Alt-P model · Ctrl-G $EDITOR · Ctrl-O expand/collapse thinking (or full tool output) · Ctrl-L redraw · Ctrl-Z suspend · Ctrl-C clears/again quits · Ctrl-D quits · Esc again clears or rewinds.\n");
        writeOut(io, "Images: Ctrl-V pastes the clipboard image; paste a PNG/JPEG/GIF/WebP path, use /attach PATH, or /copy image [PATH] (up to 8 per message).\n");
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/copy") or std.mem.startsWith(u8, trimmed, "/copy ")) {
        const arg = if (trimmed.len > "/copy".len) std.mem.trim(u8, trimmed["/copy".len..], " \t") else "";
        if (std.mem.eql(u8, arg, "image") or std.mem.startsWith(u8, arg, "image ")) {
            const path_arg = if (arg.len > "image".len) std.mem.trim(u8, arg["image".len..], " \t") else "";
            copyImageCommand(ui, path_arg);
        } else {
            copyReplyCommand(ui, arg);
        }
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/status")) {
        writeOut(io, ui.agent.statusLine());
        writeOut(io, "\n");
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/usage") or std.mem.startsWith(u8, trimmed, "/usage ")) {
        showUsage(ui);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/permissions")) {
        const diag = permissions.diagnosticsJ(io, a, ui.agent.cfg.v, ui.agent.permission_agent_name, ui.agent.permission_extra);
        const txt = JS.unicode(a, diag) catch "{}";
        writeSanitizedLine(io, a, true, txt, 65536);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/new") or std.mem.eql(u8, trimmed, "/clear")) {
        newSession(ui);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/resume")) {
        resumeSession(ui, null);
        return .handled;
    }
    if (std.mem.startsWith(u8, trimmed, "/resume ")) {
        resumeSession(ui, trimmed["/resume ".len..]);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/session")) {
        writeSanitizedLine(io, a, true, ui.session_dir, 2048);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/sessions")) {
        pickSession(ui);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/rename") or std.mem.startsWith(u8, trimmed, "/rename ")) {
        const arg = if (trimmed.len > "/rename".len) std.mem.trim(u8, trimmed["/rename".len..], " \t") else "";
        renameSession(ui, arg);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/context") or std.mem.startsWith(u8, trimmed, "/context ")) {
        openContextEditor(ui);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/export") or std.mem.startsWith(u8, trimmed, "/export ")) {
        const arg = if (trimmed.len > "/export".len) std.mem.trim(u8, trimmed["/export".len..], " \t") else "";
        exportSession(ui, arg);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/mcp") or std.mem.startsWith(u8, trimmed, "/mcp ")) {
        const arg = if (trimmed.len > "/mcp".len) std.mem.trim(u8, trimmed["/mcp".len..], " \t") else "";
        listMcpServers(ui, arg);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/skills") or std.mem.startsWith(u8, trimmed, "/skills ")) {
        listSkills(ui);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/model")) {
        pickModel(ui);
        return .handled;
    }
    if (std.mem.startsWith(u8, trimmed, "/model ")) {
        const val = std.mem.trim(u8, trimmed["/model ".len..], " \t");
        if (val.len == 0) {
            pickModel(ui);
        } else {
            JS.putStr(a, &ui.agent.cfg.v, "model", val) catch {};
            const msg = std.fmt.allocPrint(a, "model: {s}\n", .{val}) catch return .handled;
            writeSanitized(io, a, true, msg, 1024);
        }
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/thinking")) {
        pickThinking(ui);
        return .handled;
    }
    if (std.mem.startsWith(u8, trimmed, "/thinking ")) {
        const val = std.mem.trim(u8, trimmed["/thinking ".len..], " \t");
        if (val.len == 0) {
            pickThinking(ui);
        } else if (parseThinking(val)) |mode| {
            applyThinking(ui, mode);
        } else {
            writeOut(io, "use one of: titles, full, off\n");
        }
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/effort")) {
        pickEffort(ui);
        return .handled;
    }
    if (std.mem.startsWith(u8, trimmed, "/effort ")) {
        const val = std.mem.trim(u8, trimmed["/effort ".len..], " \t");
        if (val.len == 0) {
            pickEffort(ui);
        } else {
            JS.putStr(a, &ui.agent.cfg.v, "reasoning_effort", val) catch {};
            const msg = std.fmt.allocPrint(a, "effort: {s}\n", .{val}) catch return .handled;
            writeSanitized(io, a, true, msg, 256);
        }
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/theme") or std.mem.startsWith(u8, trimmed, "/theme ")) {
        const arg = if (trimmed.len > "/theme".len) std.mem.trim(u8, trimmed["/theme".len..], " \t") else "";
        themeCommand(ui, arg);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/diff")) {
        showDiff(ui);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/undo")) {
        undoFiles(ui);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/branch") or std.mem.eql(u8, trimmed, "/fork")) {
        branchSession(ui);
        return .handled;
    }
    if (std.mem.startsWith(u8, trimmed, "/branch ") or std.mem.startsWith(u8, trimmed, "/fork ")) {
        branchSession(ui);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/attach")) {
        if (ui.attachments.items.len == 0) {
            writeOut(io, "usage: /attach PATH_OR_DATA_URL\n");
        } else {
            const msg = std.fmt.allocPrint(a, "Pending images for the next message ({d}):\n", .{ui.attachments.items.len}) catch return .handled;
            writeOut(io, msg);
            for (ui.attachments.items) |att| {
                const safe = tui_render.oneLine(a, att.name, 80) catch null;
                defer if (safe) |s| a.free(s);
                const line = std.fmt.allocPrint(a, "  {s} ({d} bytes)\n", .{ safe orelse "image", att.size }) catch continue;
                writeOut(io, line);
            }
        }
        return .handled;
    }
    if (std.mem.startsWith(u8, trimmed, "/attach ")) {
        const rest = std.mem.trim(u8, trimmed["/attach ".len..], " \t");
        _ = reportAttachment(ui, attachPath(ui, rest));
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/compact")) {
        const res = switch (ui.agent.compactContext(true)) {
            .ok => |yes| if (yes) "compacted\n" else "nothing to compact or compaction disabled\n",
            .stop => "compaction stopped\n",
        };
        writeOut(io, res);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/race")) {
        handleRace(ui, "");
        return .handled;
    }
    if (std.mem.startsWith(u8, trimmed, "/race ")) {
        handleRace(ui, trimmed["/race ".len..]);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/login")) {
        handleLogin(ui, "");
        return .handled;
    }
    if (std.mem.startsWith(u8, trimmed, "/login ")) {
        handleLogin(ui, trimmed["/login ".len..]);
        return .handled;
    }
    if (std.mem.eql(u8, trimmed, "/logout")) {
        handleLogout(ui, "");
        return .handled;
    }
    if (std.mem.startsWith(u8, trimmed, "/logout ")) {
        handleLogout(ui, trimmed["/logout ".len..]);
        return .handled;
    }
    return .not_command;
}

fn rewindLastTurn(ui: *UiCtx) void {
    const io = ui.io;
    const a = ui.a;
    const prev = ui.agent.rewindLastUser() orelse {
        writeOut(io, "↺ nothing to rewind.\n");
        return;
    };
    var snaps = snapshotFor(ui);
    var restored: usize = 0;
    var restore_err: ?[]const u8 = null;
    switch (snaps.undo(true)) {
        .ok => |res_opt| if (res_opt) |res| {
            restored = res.changes.len;
        },
        .err => |m| restore_err = m,
    }
    if (restored > 0) {
        const msg = std.fmt.allocPrint(a, "↺ rewound to before your last message; restored {d} file{s}.\n", .{ restored, if (restored == 1) "" else "s" }) catch "↺ rewound.\n";
        writeOut(io, msg);
    } else if (restore_err) |m| {
        const msg = std.fmt.allocPrint(a, "↺ rewound the conversation (files not restored: {s}).\n", .{m}) catch "↺ rewound.\n";
        writeSanitized(io, a, true, msg, 2048);
    } else {
        writeOut(io, "↺ rewound to before your last message.\n");
    }
    ui.prefill.* = prev;
}

fn tailChars(a: Allocator, s: []const u8, limit: usize) ![]u8 {
    if (limit == 0 or s.len == 0) return a.dupe(u8, "");
    var i = s.len;
    var n: usize = 0;
    while (i > 0 and n < limit) : (n += 1) {
        var start = i - 1;
        while (start > 0 and (s[start] & 0xc0) == 0x80) start -= 1;
        i = start;
    }
    return a.dupe(u8, s[i..]);
}

/// `!command` runs in the user's shell; `!!command` keeps the output private. A shared command
/// is added to the transcript as context-only text, like reference `Cmd::Share`.
fn runUserShell(ui: *UiCtx, trimmed: []const u8) void {
    const io = ui.io;
    const a = ui.a;
    const share = !std.mem.startsWith(u8, trimmed, "!!");
    const body = if (share) trimmed[1..] else trimmed[2..];
    const command = std.mem.trim(u8, body, " \t\r\n");
    if (command.len == 0) return;
    const configured = ui.agent.cfg.number("tool_output_max_chars") orelse 40000.0;
    const max_chars: usize = if (configured <= 0) 40000 else @intFromFloat(@min(configured, 1_000_000));
    const capture = @min(max_chars *| 4 +| 65536, 4_000_000);
    const shell_path: []const u8 = if (fsutil.exists(io, "/bin/bash")) "/bin/bash" else "/bin/sh";

    writeOut(io, "\n> ! ");
    writeSanitizedLine(io, a, true, command, 4096);
    const res_opt = std.process.run(a, io, .{
        .argv = &.{ shell_path, "-lc", command },
        .cwd = .{ .path = ui.workdir() },
        .stdout_limit = .limited(capture),
        .stderr_limit = .limited(capture),
    }) catch |e| {
        const msg = std.fmt.allocPrint(a, "  cannot run shell: {s}\n", .{@errorName(e)}) catch "  cannot run shell\n";
        writeSanitizedLine(io, a, true, msg, 2048);
        return;
    };
    const res = res_opt;
    defer a.free(res.stdout);
    defer a.free(res.stderr);
    const out_owned = core.lossyUtf8(a, res.stdout) catch null;
    defer if (out_owned) |s| a.free(s);
    const err_owned = core.lossyUtf8(a, res.stderr) catch null;
    defer if (err_owned) |s| a.free(s);
    var combined: std.ArrayList(u8) = .empty;
    defer combined.deinit(a);
    combined.appendSlice(a, out_owned orelse "") catch {};
    combined.appendSlice(a, err_owned orelse "") catch {};
    const rc: i32 = switch (res.term) {
        .exited => |code| @intCast(code),
        else => -1,
    };

    var display_owned: ?[]u8 = null;
    defer if (display_owned) |d| a.free(d);
    const total_chars = countCodepoints(combined.items);
    const output_text: []const u8 = if (total_chars > max_chars) blk: {
        const head = takeChars(a, combined.items, max_chars / 2) catch break :blk combined.items;
        defer a.free(head);
        const tail = tailChars(a, combined.items, max_chars - max_chars / 2) catch break :blk combined.items;
        defer a.free(tail);
        const omitted = total_chars - max_chars;
        const marked = std.fmt.allocPrint(a, "{s}\n…[{d} characters omitted]…\n{s}", .{ head, omitted, tail }) catch break :blk combined.items;
        display_owned = marked;
        break :blk marked;
    } else combined.items;

    const trimmed_out = std.mem.trimEnd(u8, output_text, "\r\n");
    const keep: usize = @max(tui_input.terminalSize().rows -| 12, 20);
    var line_count: usize = if (trimmed_out.len == 0) 0 else 1;
    if (trimmed_out.len > 0) line_count += std.mem.count(u8, trimmed_out, "\n");
    if (line_count > keep) {
        const skipped = line_count - keep;
        const msg = std.fmt.allocPrint(a, "  … {d} earlier lines\n", .{skipped}) catch "";
        writeOut(io, msg);
        var it = std.mem.splitScalar(u8, trimmed_out, '\n');
        var idx: usize = 0;
        while (it.next()) |line| {
            if (idx >= skipped) {
                writeOut(io, tui_render.GUTTER_INDENT);
                writeSanitizedLine(io, a, true, line, 8192);
            }
            idx += 1;
        }
    } else if (trimmed_out.len > 0) {
        var it = std.mem.splitScalar(u8, trimmed_out, '\n');
        while (it.next()) |line| {
            writeOut(io, tui_render.GUTTER_INDENT);
            writeSanitizedLine(io, a, true, line, 8192);
        }
    }
    if (rc != 0) {
        const msg = std.fmt.allocPrint(a, "  exit {d}\n", .{rc}) catch "";
        writeOut(io, msg);
    }
    if (share) {
        const shared = std.fmt.allocPrint(a, "I ran this command myself:\n$ {s}\n{s}\n[exit {d}]", .{ command, trimmed_out, rc }) catch null;
        if (shared) |sh| {
            defer a.free(sh);
            ui.agent.addUserContext(sh);
        }
        writeOut(io, "The model will see this output with your next message (!! runs without sharing).\n");
    }
    writeOut(io, "\n");
}

pub fn run(io: Io, a: Allocator, args: runargs.RunArgs) i32 {
    core.installSigint(io);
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
            if (list.len > 0) dir = list[0].path else Io.File.stderr().writeStreamingAll(io, "No earlier session in this directory; starting a new one.\n") catch {};
        }
    } else if (args.cont) {
        const list = session.forCwd(io, a, cwd, false) catch &.{};
        if (list.len > 0) dir = list[0].path else Io.File.stderr().writeStreamingAll(io, "No earlier session in this directory; starting a new one.\n") catch {};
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
    if (dir == null) {
        if (settings.trust(io, a, cwd) == null) {
            const trusted = askTrust(io, a, cwd) orelse return 0;
            settings.setTrust(io, a, cwd, trusted) catch {};
        }
        const created = session.create(io, a, cwd, true, overrides, true) catch |e| session.CreateResult{ .err = @errorName(e) };
        dir = switch (created) {
            .ok => |p| p,
            .err => |m| {
                Io.File.stderr().writeStreamingAll(io, std.fmt.allocPrint(a, "{s}\n", .{m}) catch "") catch {};
                return 2;
            },
        };
    }
    const session_dir = dir.?;
    var agent = initAgent(io, a, session_dir, cwd) catch |e| {
        Io.File.stderr().writeStreamingAll(io, std.fmt.allocPrint(a, "cannot start the session {s}: {s}\n", .{ session_dir, @errorName(e) }) catch "") catch {};
        return 1;
    };
    var fresh = isFreshAgent(&agent);
    var tctx = TuiCtx.init(io, a);
    tctx.cwd = cwd;
    defer tctx.deinit();
    const tui_settings = settings.loadSettings(io, a);
    const ascii_glyphs = asciiGlyphsEnabled(tui_settings, &agent.cfg);
    tctx.theme = tui_render.detectThemeWith(if (JS.string(tui_settings, "theme")) |t| t else null, ascii_glyphs);
    tctx.status_pulse = statusPulseEnabled(tui_settings, &agent.cfg);
    if (JS.string(tui_settings, "show_thinking")) |s| {
        if (parseThinking(s)) |m| tctx.thinking_mode = m;
    }
    configureAgent(&agent, &tctx);
    printStartupHeader(io, a, &agent, cwd, tctx.theme);
    replayHistory(&tctx, session_dir);

    // The live composer thread also remembers sent prompts, so keep history on the
    // thread-safe allocator while the agent's main arena is active.
    var history = tui_input.History.initPersistent(io, std.heap.c_allocator, cwd) catch tui_input.History.init(std.heap.c_allocator);
    defer history.deinit();
    var file_index = tui_input.FileIndex.init(io, a, agent.cfg.text("workdir") orelse cwd);
    defer file_index.deinit();
    var attachments: std.ArrayList(Attachment) = .empty;
    defer attachments.deinit(a);
    var prefill: ?[]const u8 = null;
    var prefill_pastes: std.ArrayList([]const u8) = .empty;
    defer prefill_pastes.deinit(a);
    var ui = UiCtx{
        .io = io,
        .a = a,
        .cwd = cwd,
        .session_dir = session_dir,
        .agent = &agent,
        .tctx = &tctx,
        .attachments = &attachments,
        .files = &file_index,
        .history = &history,
        .fresh = &fresh,
        .prefill = &prefill,
        .overrides = overrides,
    };
    defer printSessionSaved(io, a, ui.session_dir, tctx.theme);
    var paste_ctx = PasteImageCtx{ .ui = &ui };

    var first_message: ?[]const u8 = args.first;
    while (true) {
        var message: []const u8 = undefined;
        if (first_message) |m| {
            message = m;
            first_message = null;
        } else {
            const prompt = if (attachments.items.len == 0)
                "› "
            else
                std.fmt.allocPrint(a, "› [{d} image{s}] ", .{ attachments.items.len, if (attachments.items.len == 1) "" else "s" }) catch "› ";
            const initial = prefill orelse "";
            prefill = null;
            const initial_pastes = prefill_pastes.items;
            prefill_pastes.clearRetainingCapacity();
            const status = statusFromAgent(&agent, cwd);
            switch (tui_input.readLineEventStyled(io, a, prompt, &history, true, initial, .{
                .theme = tctx.theme,
                .status = status,
                .cwd = agent.cfg.text("workdir") orelse cwd,
                .files = &file_index,
                .thought = tctx.thoughtView(),
                .focused = tctx.terminal_focused,
                .paste_image = .{ .ctx = &paste_ctx, .paste = pasteImageCallback },
                .initial_pastes = initial_pastes,
            })) {
                .eof => {
                    writeOut(io, "\n");
                    return 0;
                },
                .rewind => {
                    rewindLastTurn(&ui);
                    continue;
                },
                .model_picker => {
                    pickModel(&ui);
                    continue;
                },
                .expand_last => {
                    if (!tctx.toggleReasoning()) tctx.expandLast();
                    continue;
                },
                .line => |m| message = m,
            }
        }
        const trimmed = std.mem.trim(u8, message, " \t\r\n");
        if (trimmed.len == 0 and attachments.items.len == 0) continue;

        if (message.len > 0 and !std.ascii.isWhitespace(message[0]) and trimmed.len > 0 and trimmed[0] == '!') {
            runUserShell(&ui, trimmed);
            continue;
        }

        if (trimmed.len > 0 and trimmed[0] == '/') {
            switch (handleSlash(&ui, trimmed)) {
                .quit => return 0,
                .handled => continue,
                .not_command => {},
            }
        }

        if (trimmed.len > 0 and maybeAutoAttach(&ui, trimmed)) continue;

        var final_message = message;
        if (fresh) {
            const trusted = (settings.trust(io, a, cwd) orelse false) == true;
            const block = session.contextBlock(io, a, cwd, trusted) catch "";
            final_message = std.fmt.allocPrint(a, "{s}{s}", .{ block, trimmed }) catch message;
            fresh = false;
        }

        const parts = attachmentParts(&ui, a, trimmed) catch &.{};
        ui.clearAttachments();
        var snaps = snapshotFor(&ui);
        const label = snapshotLabel(a, trimmed);
        const commit_id = snaps.checkpoint(label);
        const model_name = agent.cfg.text("model") orelse "";
        const effort_name = agent.cfg.text("reasoning_effort") orelse "";
        tctx.beginTurn(model_name, effort_name);
        var turn_input = TurnInput.init(&agent, &history);
        turn_input.image_max_bytes = maxImageBytes(&agent);
        turn_input.next_image_id = ui.next_image_id;
        tctx.turn_input = &turn_input;
        tctx.startTurnInput(&turn_input);
        var turn_started = core.now();
        var res = agent.submitParts(final_message, parts);
        var outcome_elapsed: f64 = 0;
        // Messages queued after the model's last step become the next turn, like reference
        // Worker Followup. Stop and join the input thread at each turn boundary so the
        // pending set is stable; restart it when a follow-up turn begins.
        while (true) {
            const o = switch (res) {
                .ok => |outcome| outcome,
                .stop => break,
            };
            outcome_elapsed = @max(core.now() - turn_started, 0.0);
            if (agent.hooks_obj) |h| h.postTurn(o.status, outcome_elapsed);
            const done = std.mem.eql(u8, o.status, "replied") or std.mem.eql(u8, o.status, "done");
            if (!done) break;
            tctx.stopTurnInput(&turn_input);
            if (turn_input.rewind_requested) break;
            const pending = agent.takePending(null);
            if (pending.len == 0) break;
            tctx.flushAll();
            if (!tctx.streamed_any) {
                tctx.lockUi();
                tctx.outputWholeReplyLocked(o.summary);
                tctx.unlockUi();
            }
            tctx.emitTurnEnd(o.status, o.summary, outcome_elapsed);
            tctx.paintLive();
            var joined: std.ArrayList(u8) = .empty;
            defer joined.deinit(a);
            for (pending, 0..) |q, i| {
                if (i > 0) joined.appendSlice(a, "\n\n") catch {};
                joined.appendSlice(a, q.text) catch {};
            }
            tctx.lockUi();
            turn_input.clearQueuedLocked();
            tctx.commitUserBlockLocked(joined.items);
            tctx.unlockUi();
            tctx.paintLive();
            tctx.ringTurnEndBell();
            tctx.beginTurn(model_name, effort_name);
            tctx.startTurnInput(&turn_input);
            turn_started = core.now();
            res = agent.submitParts(joined.items, &.{});
        }
        tctx.stopTurnInput(&turn_input);
        tctx.turn_input = null;
        const rewind_after = turn_input.rewind_requested;
        const draft_copy: ?[]const u8 = if (turn_input.editor.text.items.len > 0)
            a.dupe(u8, turn_input.editor.text.items) catch null
        else
            null;
        var deferred_cmds: std.ArrayList([]const u8) = .empty;
        defer deferred_cmds.deinit(a);
        for (turn_input.deferred.items) |cmd| {
            if (a.dupe(u8, cmd)) |copy| deferred_cmds.append(a, copy) catch {} else |_| {}
        }
        if (draft_copy) |draft| {
            if (!rewind_after) ui.adoptTurnImages(&turn_input, draft);
            if (std.mem.indexOf(u8, draft, "[Pasted text #") != null) {
                for (turn_input.editor.pastes.items) |body| {
                    const copy = a.dupe(u8, body) catch continue;
                    prefill_pastes.append(a, copy) catch {};
                }
            }
        }
        turn_input.deinit();
        tctx.flushAll();
        tctx.paintLive();
        const pending = agent.takePending(null);
        var returned_text: ?[]const u8 = null;
        var returned_notice: ?[]const u8 = null;
        if (pending.len > 0) {
            var joined: std.ArrayList(u8) = .empty;
            defer joined.deinit(a);
            var shown: std.ArrayList(u8) = .empty;
            defer shown.deinit(a);
            for (pending, 0..) |q, i| {
                if (i > 0) joined.appendSlice(a, "\n\n") catch {};
                joined.appendSlice(a, q.text) catch {};
                if (i > 0) shown.appendSlice(a, " / ") catch {};
                const nl = std.mem.indexOfScalar(u8, q.text, '\n') orelse q.text.len;
                if (tui_render.oneLine(a, q.text[0..nl], 80)) |clean| {
                    shown.appendSlice(a, clean) catch {};
                } else |_| {}
            }
            returned_text = joined.toOwnedSlice(a) catch null;
            returned_notice = std.fmt.allocPrint(a, "Not sent: {s} · back in the input", .{shown.items}) catch "Not sent; back in the input";
        }
        if (commit_id) |cid| {
            switch (snaps.commit("after")) {
                .ok => |end_id| snaps.finish(cid, end_id),
                .err => {},
            }
        }
        const final_elapsed = @max(core.now() - turn_started, 0.0);
        switch (res) {
            .ok => |o| {
                const done = std.mem.eql(u8, o.status, "replied") or std.mem.eql(u8, o.status, "done");
                if (done and !tctx.streamed_any) tctx.outputWholeReply(o.summary);
                tctx.emitTurnEnd(o.status, o.summary, outcome_elapsed);
            },
            .stop => |st| {
                switch (st) {
                    .cancelled => {
                        agent.interrupted();
                        tctx.emitTurnEnd("interrupted", "", final_elapsed);
                    },
                    .model => |err| {
                        tctx.emitTurnEnd("error", agent.failureText(err), final_elapsed);
                    },
                    .need_login => |m| {
                        tctx.emitTurnEnd("error", m, final_elapsed);
                        tctx.commitNotice("Use /login in this session (or run `zhand login`).");
                    },
                }
            },
        }
        tctx.endLive();
        tctx.ringTurnEndBell();
        if (rewind_after) {
            prefill_pastes.clearRetainingCapacity();
            rewindLastTurn(&ui);
            continue;
        }
        var deferred_unhandled: ?[]const u8 = null;
        for (deferred_cmds.items) |cmd| {
            const t = std.mem.trim(u8, cmd, " \t\r\n");
            if (t.len == 0) continue;
            if (t[0] == '!') {
                runUserShell(&ui, t);
                continue;
            }
            if (t[0] == '/') {
                switch (handleSlash(&ui, t)) {
                    .quit => return 0,
                    .handled => continue,
                    .not_command => {},
                }
            }
            if (maybeAutoAttach(&ui, t)) continue;
            deferred_unhandled = t;
        }
        if (returned_notice) |notice| writeSanitizedLine(io, a, true, notice, 2048);
        if (returned_text) |rt| {
            if (draft_copy) |d| {
                prefill = std.fmt.allocPrint(a, "{s}\n\n{s}", .{ rt, d }) catch rt;
            } else {
                prefill_pastes.clearRetainingCapacity();
                prefill = rt;
            }
        } else if (draft_copy) |d| {
            prefill = d;
        } else if (deferred_unhandled) |t| {
            prefill_pastes.clearRetainingCapacity();
            prefill = t;
        }
    }
}

// ---- tests -------------------------------------------------------------------------------------------------- //

const testing = std.testing;

test "image magic detection and bounded attachment building" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = "/tmp/zhand-tui-att-test";
    defer fsutil.removeTree(io, root);
    fsutil.makePath(io, root);
    const png = "\x89PNG\r\n\x1a\n" ++ "test-png-body";
    try testing.expectEqualStrings("image/png", detectImageMime(png).?);
    try testing.expectEqualStrings("image/jpeg", detectImageMime("\xff\xd8\xff\xe0").?);
    try testing.expectEqualStrings("image/gif", detectImageMime("GIF89a").?);
    try testing.expectEqualStrings("image/webp", detectImageMime("RIFFxxxxWEBP").?);
    try testing.expect(detectImageMime("not an image") == null);

    const built = buildAttachment(io, a, 1024, root, png, "shots/测试 \x1b[31m.png");
    switch (built) {
        .ok => |att| {
            try testing.expectEqualStrings("image/png", att.mime);
            try testing.expect(std.mem.startsWith(u8, att.data_url, "data:image/png;base64,"));
            try testing.expect(att.size == png.len);
            const saved = fsutil.readFile(io, a, att.saved_path, 1024).?;
            try testing.expectEqualStrings(png, saved);
            try testing.expect(std.mem.indexOf(u8, att.saved_path, "shots") == null);
        },
        .err => return error.TestUnexpectedResult,
    }
    switch (buildAttachment(io, a, 4, root, png, "small.png")) {
        .ok => return error.TestUnexpectedResult,
        .err => |m| try testing.expect(std.mem.indexOf(u8, m, "too large") != null),
    }
    switch (buildAttachment(io, a, 1024, root, "plain text", "x.png")) {
        .ok => return error.TestUnexpectedResult,
        .err => |m| try testing.expect(std.mem.indexOf(u8, m, "unsupported image format") != null),
    }
}

test "race review is bounded and strips terminal escapes from untrusted fields" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rj = try JS.parse(a,
        \\{"id":"race-1","status":"awaiting_apply","task":"fix \u001b[31mbug\u001b[0m","winner_label":"A",
        \\ "error":null,"apply_error":null,
        \\ "racers":[{"label":"A","status":"completed","eligible":true,"score":1.5,"summary":"ok \u001b[2Jdone","changed_files":["a","b"]},
        \\           {"label":"B","status":"failed","eligible":false,"score":0.1,"summary":"bad","changed_files":[]}]}
    );
    const text = try raceReviewText(a, rj, 4096);
    try testing.expect(std.mem.indexOf(u8, text, "race-1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "winner: A") != null);
    try testing.expect(std.mem.indexOf(u8, text, "score=1.50 files=2") != null);
    try testing.expect(std.mem.indexOfScalar(u8, text, 0x1b) == null);
    try testing.expect(std.mem.indexOf(u8, text, "fix") != null);
}

test "snapshot labels are single-line sanitized prefixes" {
    const io = testing.io;
    _ = io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const label = snapshotLabel(a, "\x1b[31mfirst line\x1b[0m\nsecond line");
    try testing.expectEqualStrings("first line", label);
}

test "canonical attachment parts convert to provider-specific image formats" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const data_url = "data:image/png;base64,iVBORw0KGgo=";
    var image = JS.obj();
    try JS.putStr(a, &image, "type", "input_image");
    try JS.putStr(a, &image, "image_url", data_url);
    var text = JS.obj();
    try JS.putStr(a, &text, "type", "input_text");
    try JS.putStr(a, &text, "text", "look");
    const parts = [_]J{ image, text };

    const intr = try providers.user(a, .responses, &parts);
    try testing.expect(std.mem.indexOf(u8, JS.compact(a, intr) catch "", "\"input_image\"") != null);
    const anth = try providers.user(a, .anthropic, &parts);
    const anth_s = JS.compact(a, anth) catch "";
    try testing.expect(std.mem.indexOf(u8, anth_s, "\"type\":\"image\"") != null);
    try testing.expect(std.mem.indexOf(u8, anth_s, "\"media_type\":\"image/png\"") != null);
    try testing.expect(std.mem.indexOf(u8, anth_s, "\"data\":\"iVBORw0KGgo=\"") != null);
    const chat = try providers.user(a, .chat, &parts);
    const chat_s = JS.compact(a, chat) catch "";
    try testing.expect(std.mem.indexOf(u8, chat_s, "\"image_url\":{\"url\":\"data:image/png;base64,") != null);
}

test "usage text mirrors reference token, cache and cost formatting" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const meta = try JS.parse(a,
        \\{"model_calls":2,"input_tokens":1500,"cached_tokens":375,"output_tokens":42,
        \\ "cost_usd":0.123,"cost_known":true,"auth":"api_key"}
    );
    try testing.expectEqualStrings(
        "This session: 2 model calls · in 1,500 (25% cached) · out 42 · $0.12",
        try usageText(a, meta),
    );

    const chatgpt = try JS.parse(a,
        \\{"model_calls":1,"input_tokens":1000,"cached_tokens":1000,"output_tokens":5,
        \\ "cost_usd":0.5,"cost_known":true,"auth":"chatgpt"}
    );
    try testing.expectEqualStrings(
        "This session: 1 model call · in 1,000 (100% cached) · out 5 · ≈$0.50 at API prices",
        try usageText(a, chatgpt),
    );

    const unknown = try JS.parse(a,
        \\{"model_calls":0,"input_tokens":0,"cached_tokens":0,"output_tokens":0,
        \\ "cost_usd":9.5,"cost_known":false,"auth":"api_key"}
    );
    try testing.expectEqualStrings("This session: 0 model calls · in 0 · out 0", try usageText(a, unknown));
}

test "export target paths expand home, resolve relative paths and detect markdown" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = "/home/tester";
    try testing.expectEqualStrings(
        "/work/zhand-20261220-124957-a77cfb.html",
        try exportTargetPath(a, "/work", "/home/tester/.freehand/sessions/20261220-124957-a77cfb", "", home),
    );
    const rel = try exportTargetPath(a, "/work", "/s/2026", "notes/out.md", home);
    try testing.expectEqualStrings("/work/notes/out.md", rel);
    try testing.expect(isMarkdownExportPath(rel));
    try testing.expect(isMarkdownExportPath("/tmp/out.MARKDOWN"));
    try testing.expect(!isMarkdownExportPath("/tmp/out.html"));
    const tilde = try exportTargetPath(a, "/work", "/s/2026", "~/exports/page.html", home);
    try testing.expectEqualStrings("/home/tester/exports/page.html", tilde);
    try testing.expectEqualStrings("~/exports/page.html", try tildePath(a, tilde, home));
    try testing.expectEqualStrings("~", try tildePath(a, home, home));
    try testing.expectEqualStrings("/other/page.html", try tildePath(a, "/other/page.html", home));
}

test "status values mirror reference context and cost visibility rules" {
    // Model/effort always present; context requires a window and a previous request.
    const base = statusFromValues("model-x", "max", 100_000, 42_000, true, 7, 0.12, null);
    try testing.expectEqualStrings("model-x", base.model);
    try testing.expectEqualStrings("max", base.effort);
    try testing.expectEqual(@as(?f64, 0.42), base.context_level);
    try testing.expectEqual(@as(?f64, 0.12), base.cost_usd);
    try testing.expect(!base.cost_approx);

    // ChatGPT sign-in renders the estimated cost with ≈.
    const chatgpt = statusFromValues("model-x", "high", 10, 7, true, 7, 0.05, "chatgpt");
    try testing.expectEqual(@as(?f64, 0.7), chatgpt.context_level);
    try testing.expectEqual(@as(?f64, 0.05), chatgpt.cost_usd);
    try testing.expect(chatgpt.cost_approx);

    // Context clamps at 100%; missing window/usage hides it.
    const clamped = statusFromValues("m", "", 100, 200, true, 1, 0.01, null);
    try testing.expectEqual(@as(?f64, 1.0), clamped.context_level);
    try testing.expectEqual(@as(?f64, 0.01), clamped.cost_usd);
    try testing.expect(statusFromValues("m", "", null, 50, true, 1, 0.02, null).context_level == null);
    try testing.expect(statusFromValues("m", "", 0, 50, true, 1, 0.02, null).context_level == null);
    try testing.expect(statusFromValues("m", "", 100, 0, true, 1, 0.02, null).context_level == null);

    // Cost is hidden when unknown, before any request, or below one cent.
    try testing.expect(statusFromValues("m", "", 100, 10, false, 7, 0.12, null).cost_usd == null);
    try testing.expect(statusFromValues("m", "", 100, 10, true, 0, 0.12, null).cost_usd == null);
    try testing.expect(statusFromValues("m", "", 100, 10, true, 7, 0.009, null).cost_usd == null);
    try testing.expect(statusFromValues("m", "", 100, 10, true, 7, 0.01, null).cost_usd != null);
}

test "status workspace follows configured session workdir rather than process cwd" {
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.fmt.allocPrint(a, "/tmp/zhand-tui-ws-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    defer fsutil.removeTree(io, root);
    fsutil.makePath(io, root);
    var ag = try agent_mod.Agent.init(io, a, root);
    try ag.cfg.set("workdir", JS.str("/tmp/workspace-from-config"));
    const st = statusFromAgent(&ag, "/process/cwd");
    try testing.expectEqualStrings("/tmp/workspace-from-config", st.workspace);
    try ag.cfg.set("workdir", JS.str(""));
    const fallback = statusFromAgent(&ag, "/process/cwd");
    try testing.expectEqualStrings("/process/cwd", fallback.workspace);
}

test "reasoning blocks are collapsed dimmed headers by default and Ctrl-O toggles the body" {
    const io = testing.io;
    try testing.expect(parseThinking("titles") == .titles);
    try testing.expect(parseThinking("full") == .full);
    try testing.expect(parseThinking("off") == .off);
    try testing.expect(parseThinking("bogus") == null);

    var tctx = TuiCtx.init(io, testing.allocator);
    defer {
        tctx.live_active = false;
        tctx.deinit();
    }
    try testing.expectEqual(ThinkingMode.titles, tctx.thinking_mode);
    try testing.expect(!tctx.reasoning_expanded);
    defer tctx.clearLastReasoning();

    const summary = "**Inspecting the layout**\n\nChecking the Markdown path.";
    // Default `titles` mode: a collapsed dimmed header is committed, never the body.
    tctx.live_active = true;
    tctx.cols = 80;
    tctx.theme = .{ .mode = .true_color, .dark = true };
    try tctx.summary.appendSlice(testing.allocator, summary);
    tctx.findTitle(false);
    try testing.expect(tctx.summary_title != null);
    const doing = try tctx.doingText(testing.allocator);
    defer testing.allocator.free(doing);
    try testing.expectEqualStrings("Inspecting the layout", doing);
    {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const live = try tctx.liveReasoningLines(arena_state.allocator(), 80);
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(testing.allocator);
        for (live) |line| try joined.appendSlice(testing.allocator, line);
        try testing.expect(std.mem.indexOf(u8, joined.items, "◇ Thinking") != null);
        try testing.expect(std.mem.indexOf(u8, joined.items, "ctrl+o to expand") != null);
        try testing.expect(std.mem.indexOf(u8, joined.items, "Checking the Markdown path.") == null);
    }
    tctx.settleThinking(true);
    try testing.expect(tctx.commit_lines.items.len >= 1);
    try testing.expectEqual(@as(usize, 0), tctx.summary.items.len);
    {
        const plain = try tui_render.sanitize(testing.allocator, tctx.commit_lines.items[0], 4096);
        defer testing.allocator.free(plain);
        try testing.expect(std.mem.startsWith(u8, plain, "◇ Thinking (ctrl+o to expand)"));
        try testing.expect(std.mem.indexOf(u8, plain, "Checking the Markdown path.") == null);
    }
    try testing.expect(tctx.last_reasoning != null);
    try testing.expect(tctx.thoughtView() == null);

    // Ctrl-O expands the dimmed body in the repaintable viewer, and toggles it off again.
    try testing.expect(tctx.toggleReasoning());
    try testing.expect(tctx.reasoning_expanded);
    const view = tctx.thoughtView() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("Inspecting the layout", view.title);
    try testing.expect(std.mem.indexOf(u8, view.body, "Checking the Markdown path.") != null);
    try testing.expect(view.finished);
    {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const live = try tctx.liveReasoningLines(arena_state.allocator(), 80);
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(testing.allocator);
        for (live) |line| try joined.appendSlice(testing.allocator, line);
        try testing.expect(std.mem.indexOf(u8, joined.items, "Checking the Markdown path.") != null);
        try testing.expect(std.mem.indexOf(u8, joined.items, "ctrl+o to collapse") != null);
        const joined_plain = try tui_render.sanitize(testing.allocator, joined.items, 4096);
        defer testing.allocator.free(joined_plain);
        try testing.expect(std.mem.indexOf(u8, joined_plain, "  Checking the Markdown path.") != null);
        try testing.expect(std.mem.indexOf(u8, joined.items, "\x1b[3;") != null);
    }
    try testing.expect(tctx.toggleReasoning());
    try testing.expect(!tctx.reasoning_expanded);
    try testing.expect(tctx.thoughtView() == null);

    // `off` commits nothing; `full` commits the expanded body and does not use the viewer toggle.
    tctx.live_active = true;
    tctx.thinking_mode = .off;
    tctx.printed = false;
    tctx.clearLastReasoning();
    tctx.freeCommits();
    try tctx.summary.appendSlice(testing.allocator, summary);
    tctx.findTitle(true);
    tctx.settleThinking(true);
    try testing.expectEqual(@as(usize, 0), tctx.commit_lines.items.len);
    try testing.expect(tctx.last_reasoning == null);
    try testing.expect(!tctx.toggleReasoning());

    tctx.thinking_mode = .full;
    tctx.reasoning_expanded = false;
    tctx.printed = false;
    try tctx.summary.appendSlice(testing.allocator, summary);
    tctx.findTitle(true);
    tctx.settleThinking(true);
    try testing.expect(tctx.commit_lines.items.len >= 2);
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(testing.allocator);
    for (tctx.commit_lines.items, 0..) |line, i| {
        if (i > 0) try joined.append(testing.allocator, '\n');
        const plain = try tui_render.sanitize(testing.allocator, line, 4096);
        defer testing.allocator.free(plain);
        try joined.appendSlice(testing.allocator, plain);
    }
    try testing.expect(std.mem.indexOf(u8, joined.items, "◇ Thinking") != null);
    try testing.expect(std.mem.indexOf(u8, joined.items, "  Checking the Markdown path.") != null);
    try testing.expect(std.mem.indexOf(u8, joined.items, "ctrl+o") == null);
    try testing.expect(!tctx.toggleReasoning());
}

test "live activity line pulses the thinking glyph and honors status_pulse and NO_COLOR" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tctx = TuiCtx.init(io, testing.allocator);
    defer tctx.deinit();
    tctx.theme = .{ .mode = .true_color, .dark = true };
    tctx.phase = .thinking;
    try testing.expect(tctx.status_pulse);

    const frames = [_][]const u8{ "◇", "◈", "◆", "◈" };
    for (frames, 0..) |frame, i| {
        tctx.turn_t0 = core.now() - (0.125 + 0.25 * @as(f64, @floatFromInt(i)));
        const line = try tctx.buildActivity(a, 80);
        try testing.expect(std.mem.indexOf(u8, line, "38;2;229;164;67") != null);
        const plain = try tui_render.sanitize(a, line, 4096);
        const expected = try std.fmt.allocPrint(a, "{s} Thinking…", .{frame});
        try testing.expect(std.mem.startsWith(u8, plain, expected));
        try testing.expect(std.mem.indexOf(u8, plain, " · ctrl-c interrupts") != null);
    }

    // status_pulse=false keeps a static ◇ even where the pulse would be on another frame.
    tctx.status_pulse = false;
    tctx.turn_t0 = core.now() - 0.625;
    const static_line = try tctx.buildActivity(a, 80);
    const static_plain = try tui_render.sanitize(a, static_line, 4096);
    try testing.expect(std.mem.startsWith(u8, static_plain, "◇ Thinking…"));

    // NO_COLOR drops the running colour but keeps the glyph-based pulse.
    tctx.status_pulse = true;
    tctx.theme = .{ .mode = .none, .dark = true };
    tctx.turn_t0 = core.now() - 0.625;
    const mono_line = try tctx.buildActivity(a, 80);
    const mono_plain = try tui_render.sanitize(a, mono_line, 4096);
    try testing.expect(std.mem.startsWith(u8, mono_plain, "◆ Thinking…"));
    try testing.expect(std.mem.indexOf(u8, mono_line, "38;") == null);

    // ASCII fallback maps the frames to o / O / @ / O and still pulses.
    tctx.theme = .{ .mode = .none, .dark = true, .ascii_glyphs = true };
    const ascii_frames = [_][]const u8{ "o", "O", "@", "O" };
    for (ascii_frames, 0..) |frame, i| {
        tctx.turn_t0 = core.now() - (0.125 + 0.25 * @as(f64, @floatFromInt(i)));
        const line = try tctx.buildActivity(a, 80);
        const plain = try tui_render.sanitize(a, line, 4096);
        const expected = try std.fmt.allocPrint(a, "{s} Thinking…", .{frame});
        try testing.expect(std.mem.startsWith(u8, plain, expected));
    }
}

test "status_pulse config flag defaults on and either layer can turn it off" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var defaults = try config.Config.defaults(a);
    try testing.expect(defaults.flag("status_pulse", false));
    try testing.expect(statusPulseEnabled(JS.obj(), &defaults));
    try testing.expect(!statusPulseEnabled(try JS.parse(a, "{\"status_pulse\":false}"), &defaults));
    try defaults.set("status_pulse", JS.boolean(false));
    try testing.expect(!statusPulseEnabled(JS.obj(), &defaults));
    const session_off = try config.Config.fromJson(a, try JS.parse(a, "{\"status_pulse\":false}"));
    try testing.expect(!statusPulseEnabled(JS.obj(), &session_off));
}

test "transcript blocks separate with exactly one blank line" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tctx = TuiCtx.init(io, a);
    defer {
        tctx.live_active = false;
        tctx.deinit();
    }
    tctx.live_active = true;
    tctx.cols = 80;
    tctx.theme = .{ .mode = .true_color, .dark = true };
    // The submitted user prompt is already in scrollback, so the next block gets one gap.
    tctx.printed = true;
    tctx.last_line_blank = false;

    tctx.pushBlockLine("hello **world**");
    tctx.flushAssistantBlock();
    try testing.expectEqual(@as(usize, 2), tctx.commit_lines.items.len);
    try testing.expectEqualStrings("", tctx.commit_lines.items[0]);
    const assistant_plain = try tui_render.sanitize(a, tctx.commit_lines.items[1], 4096);
    try testing.expect(std.mem.startsWith(u8, assistant_plain, "● hello world"));
    try testing.expect(std.mem.indexOf(u8, tctx.commit_lines.items[1], "\x1b[") != null);

    // A second paragraph is another block with one blank separator line; wrapped
    // continuations indent to column 2.
    const before_second = tctx.commit_lines.items.len;
    tctx.pushBlockLine("second paragraph with enough words to wrap past the eighty column terminal width and demonstrate the hanging indentation");
    tctx.flushAssistantBlock();
    try testing.expectEqualStrings("", tctx.commit_lines.items[before_second]);
    const second_first = try tui_render.sanitize(a, tctx.commit_lines.items[before_second + 1], 4096);
    try testing.expect(std.mem.startsWith(u8, second_first, "● second paragraph"));
    var saw_continuation = false;
    for (tctx.commit_lines.items[before_second + 2 ..]) |line| {
        const plain = try tui_render.sanitize(a, line, 4096);
        if (std.mem.startsWith(u8, plain, "  ")) saw_continuation = true;
    }
    try testing.expect(saw_continuation);

    // Notices are blocks too, with the same single separator and column-2 text.
    tctx.commitNotice("context compacted (3 -> 2 items)");
    const notice = tctx.commit_lines.items[tctx.commit_lines.items.len - 1];
    const notice_plain = try tui_render.sanitize(a, notice, 4096);
    try testing.expectEqualStrings("· context compacted (3 -> 2 items)", notice_plain);
    try testing.expectEqualStrings("", tctx.commit_lines.items[tctx.commit_lines.items.len - 2]);

    // A delivered user message is a `> text` block separated by exactly one blank line.
    const before_user = tctx.commit_lines.items.len;
    tctx.commitUserBlockLocked("next turn");
    try testing.expectEqual(before_user + 2, tctx.commit_lines.items.len);
    try testing.expectEqualStrings("", tctx.commit_lines.items[before_user]);
    const user_plain = try tui_render.sanitize(a, tctx.commit_lines.items[before_user + 1], 4096);
    try testing.expect(std.mem.startsWith(u8, user_plain, "> next turn"));

    tctx.pushBlockLine("next reply");
    tctx.flushAssistantBlock();
    try testing.expectEqual(before_user + 4, tctx.commit_lines.items.len);
    try testing.expectEqualStrings("", tctx.commit_lines.items[before_user + 2]);
    const next_plain = try tui_render.sanitize(a, tctx.commit_lines.items[before_user + 3], 4096);
    try testing.expect(std.mem.startsWith(u8, next_plain, "● next reply"));

    // No doubled or trailing blank lines in the committed stream (the first line is the
    // separator after the prompt already on screen).
    for (tctx.commit_lines.items, 0..) |line, i| {
        if (i > 0 and line.len == 0) {
            try testing.expect(tctx.commit_lines.items[i - 1].len != 0);
        }
    }
    try testing.expect(tctx.commit_lines.items[tctx.commit_lines.items.len - 1].len != 0);
}

test "live composer border state follows running and queued messages" {
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.fmt.allocPrint(a, "/tmp/zhand-tui-border-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    defer fsutil.removeTree(io, root);
    fsutil.makePath(io, root);

    var tctx = TuiCtx.init(io, a);
    defer {
        tctx.live_active = false;
        tctx.deinit();
    }
    try testing.expectEqual(tui_input.ComposerState.running, tctx.composerState());

    var ag = try agent_mod.Agent.init(io, a, root);
    var history = tui_input.History.init(a);
    defer history.deinit();
    var ti = TurnInput.init(&ag, &history);
    defer ti.deinit();
    tctx.turn_input = &ti;
    try testing.expectEqual(tui_input.ComposerState.running, tctx.composerState());

    try ti.queued.append(ti.alloc, try ti.alloc.dupe(u8, "next step"));
    try testing.expectEqual(tui_input.ComposerState.queued, tctx.composerState());
    ti.removeFirstQueuedLocked();
    try testing.expectEqual(tui_input.ComposerState.running, tctx.composerState());
}

test "live tool tail reads output, hides the command header and paints dim" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try std.fmt.allocPrint(a, "/tmp/zhand-tui-tail-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    defer fsutil.removeTree(io, root);
    fsutil.makePath(io, root);
    const path = try std.fs.path.join(a, &.{ root, "out.txt" });
    try fsutil.writeFile(io, a, path, "$ zig build test\nold line\nfirst kept\n\x1b[31msecond\x1b[0m\nthird\nlast\n", null);

    var tctx = TuiCtx.init(io, a);
    defer {
        tctx.live_active = false;
        tctx.deinit();
    }
    tctx.theme = .{ .mode = .basic, .dark = true };
    tctx.phase = .tool;
    tctx.tool_output_path = try a.dupe(u8, path);
    tctx.tool_output_prefix = try a.dupe(u8, "$ zig build test\n");

    var frame_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer frame_arena.deinit();
    const ar = frame_arena.allocator();
    var busy: std.ArrayList([]const u8) = .empty;
    tctx.appendToolTail(ar, 80, &busy);
    try testing.expectEqual(@as(usize, 4), busy.items.len);
    const first_plain = try tui_render.sanitize(testing.allocator, busy.items[0], 512);
    defer testing.allocator.free(first_plain);
    try testing.expectEqualStrings("     first kept", first_plain);
    const second_plain = try tui_render.sanitize(testing.allocator, busy.items[1], 512);
    defer testing.allocator.free(second_plain);
    try testing.expectEqualStrings("     second", second_plain);
    try testing.expect(std.mem.indexOf(u8, busy.items[0], "\x1b[90m") != null);
    try testing.expect(std.mem.indexOf(u8, busy.items[0], "zig build test") == null);
    for (busy.items) |line| {
        const clean = try tui_render.sanitize(testing.allocator, line, 512);
        defer testing.allocator.free(clean);
        try testing.expect(tui_render.displayWidth(clean) <= 80);
    }

    // Only an active tool paints the tail; completion clears the file/prefix.
    tctx.phase = .thinking;
    var idle: std.ArrayList([]const u8) = .empty;
    tctx.appendToolTail(ar, 80, &idle);
    try testing.expectEqual(@as(usize, 0), idle.items.len);
    tctx.clearTool();
    try testing.expect(tctx.tool_output_path == null);
    try testing.expect(tctx.tool_output_prefix == null);
}

test "turn end rings the bell for long turns unless notify is off" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const home = try std.fmt.allocPrint(a, "/tmp/zhand-tui-notify-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    defer fsutil.removeTree(io, home);
    fsutil.makePath(io, home);
    const old_home = env.test_home_override;
    env.test_home_override = home;
    defer env.test_home_override = old_home;

    var tctx = TuiCtx.init(io, a);
    defer {
        tctx.live_active = false;
        tctx.deinit();
    }

    // Default bell: only a turn lasting at least 30 seconds rings.
    tctx.turn_t0 = core.now() - 29.0;
    try testing.expectEqualStrings("", tctx.turnEndBellBytes());
    tctx.turn_t0 = core.now() - 31.0;
    try testing.expectEqualStrings("\x07", tctx.turnEndBellBytes());

    // `off` silences it; `system` still rings in the terminal (the web workbench handles the OS notification).
    try testing.expect((try settings.saveSetting(io, a, "notify", JS.str("off"))) == null);
    try testing.expectEqualStrings("", tctx.turnEndBellBytes());
    try testing.expect((try settings.saveSetting(io, a, "notify", JS.str("system"))) == null);
    try testing.expectEqualStrings("\x07", tctx.turnEndBellBytes());
    try testing.expect((try settings.saveSetting(io, a, "notify", JS.str("bell"))) == null);
    try testing.expectEqualStrings("\x07", tctx.turnEndBellBytes());
}

test "resume picker details show id, age, calls and known cost" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var meta = try JS.parse(a, "{\"cost_known\": true, \"cost_usd\": 0.42}");
    var si = session.SessionInfo{
        .id = "20261220-120000-abcdef",
        .path = "/tmp/session",
        .data = JS.obj(),
        .meta = meta,
        .turns = 2,
        .updated = core.now() - 7300.0,
        .asked = 0,
        .has_messages = true,
        .title = "Example",
    };
    const detail = resumeDetail(a, si);
    try std.testing.expect(std.mem.startsWith(u8, detail, "20261220-120000-abcdef · 2h ago · 2 calls · $0.42"));
    meta = try JS.parse(a, "{\"cost_known\": false, \"cost_usd\": 9.5}");
    si.meta = meta;
    si.turns = 1;
    const hidden_cost = resumeDetail(a, si);
    try std.testing.expect(std.mem.endsWith(u8, hidden_cost, " · 1 call"));
    try std.testing.expect(std.mem.indexOf(u8, hidden_cost, "$") == null);
    try std.testing.expect(trustedProject(try JS.parse(a, "{\"project_instructions\": false}")) == false);
    try std.testing.expect(trustedProject(try JS.parse(a, "{\"project_instructions\": true}")) == true);
    try std.testing.expect(trustedProject(JS.obj()));
}

test "session saved summary names the active session id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try sessionSavedText(a, "/tmp/freehand/sessions/20261220-124957-a77cfb");
    try std.testing.expectEqualStrings("Session saved · zhand -c resumes it here (or --resume 20261220-124957-a77cfb)", line);
}

test "turn-end status emits worked, interrupted, context_full, error and 85% warning" {
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.fmt.allocPrint(a, "/tmp/zhand-tui-status-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    defer fsutil.removeTree(io, root);
    fsutil.makePath(io, root);
    var ag = try agent_mod.Agent.init(io, a, root);
    try ag.cfg.set("context_window", JS.int(100000));
    try JS.putInt(a, &ag.meta, "last_context_tokens", 40000);
    var tctx = TuiCtx.init(io, a);
    defer {
        tctx.live_active = false;
        tctx.deinit();
    }
    tctx.agent = &ag;
    tctx.live_active = true;
    tctx.cols = 300;
    tctx.theme = .{ .mode = .true_color, .dark = true };
    tctx.printed = true;
    tctx.last_line_blank = false;

    const TestPlain = struct {
        fn joined(alloc: Allocator, tc: *TuiCtx) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            for (tc.commit_lines.items, 0..) |line, i| {
                if (i > 0) try out.append(alloc, '\n');
                const clean = try tui_render.sanitize(alloc, line, 4096);
                defer alloc.free(clean);
                try out.appendSlice(alloc, clean);
            }
            return out.toOwnedSlice(alloc);
        }
        fn rawJoined(alloc: Allocator, tc: *TuiCtx) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            for (tc.commit_lines.items) |line| try out.appendSlice(alloc, line);
            return out.toOwnedSlice(alloc);
        }
    };

    // Success closure: green ✓, dim elapsed text, no warning below 85%.
    tctx.emitTurnEnd("replied", "", 12.0);
    {
        const plain = try TestPlain.joined(a, &tctx);
        try testing.expect(std.mem.indexOf(u8, plain, "✓ Worked for 12s") != null);
        try testing.expect(std.mem.indexOf(u8, plain, "The context is") == null);
        const raw = try TestPlain.rawJoined(a, &tctx);
        try testing.expect(std.mem.indexOf(u8, raw, "38;2;76;195;138") != null);
    }
    tctx.freeCommits();
    tctx.printed = true;
    tctx.last_line_blank = false;

    // 85% threshold warns after the closure with the reference text and warn role.
    try JS.putInt(a, &ag.meta, "last_context_tokens", 85000);
    tctx.emitTurnEnd("done", "", 2.0);
    {
        const plain = try TestPlain.joined(a, &tctx);
        try testing.expect(std.mem.indexOf(u8, plain, "✓ Worked for 2s") != null);
        try testing.expect(std.mem.indexOf(u8, plain, "The context is 85% full.") != null);
        try testing.expect(std.mem.indexOf(u8, plain, "/context lets you do it.") != null);
        const raw = try TestPlain.rawJoined(a, &tctx);
        try testing.expect(std.mem.indexOf(u8, raw, "38;2;229;164;67") != null);
    }
    tctx.freeCommits();
    tctx.printed = true;
    tctx.last_line_blank = false;

    // Interrupted closure uses a red ■ and dim instruction.
    tctx.emitTurnEndStatus("interrupted", "", 1.0);
    {
        const plain = try TestPlain.joined(a, &tctx);
        try testing.expect(std.mem.indexOf(u8, plain, "■ Interrupted · tell the model what to do instead") != null);
        const raw = try TestPlain.rawJoined(a, &tctx);
        try testing.expect(std.mem.indexOf(u8, raw, "38;2;255;107;94") != null);
        try testing.expect(std.mem.indexOf(u8, raw, "38;2;162;167;175") != null);
    }
    tctx.freeCommits();
    tctx.printed = true;
    tctx.last_line_blank = false;

    // context_full points at /context, /new and /model and skips the 85% warning.
    tctx.emitTurnEnd("context_full", "the context no longer fits the model's window", 1.0);
    {
        const plain = try TestPlain.joined(a, &tctx);
        try testing.expect(std.mem.indexOf(u8, plain, "✗ The conversation no longer fits: the context no longer fits the model's window.") != null);
        try testing.expect(std.mem.indexOf(u8, plain, "/context opens the transcript") != null);
        try testing.expect(std.mem.indexOf(u8, plain, "/new starts a fresh session") != null);
        try testing.expect(std.mem.indexOf(u8, plain, "/model can switch to a model with a larger window.") != null);
        try testing.expect(std.mem.indexOf(u8, plain, "The context is") == null);
    }
    tctx.freeCommits();
    tctx.printed = true;
    tctx.last_line_blank = false;

    // Other statuses show status: summary in the error role.
    tctx.emitTurnEnd("stopped_max_turns", "max_turns=3 reached", 1.0);
    {
        const plain = try TestPlain.joined(a, &tctx);
        try testing.expect(std.mem.indexOf(u8, plain, "✗ stopped_max_turns: max_turns=3 reached") != null);
    }
}

test "copy helpers find the last code block and transcript image" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "intro\n```zig\nconst first = 1;\n```\nmid\n```\nconst last = 2;\n```\n";
    try std.testing.expectEqualStrings("const last = 2;\n", lastCodeBlock(text).?);
    try std.testing.expect(lastCodeBlock("no fence here") == null);

    var items = try JS.parse(a, "[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,AAAA\"}]},{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"},{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/jpeg\",\"data\":\"BBBB\"}}]}]");
    switch (lastImageIn(items).?) {
        .base64 => |b| {
            try std.testing.expectEqualStrings("image/jpeg", b.mime);
            try std.testing.expectEqualStrings("BBBB", b.data);
        },
        else => return error.TestUnexpectedResult,
    }
    items = try JS.parse(a, "[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,AAAA\"}]}]");
    switch (lastImageIn(items).?) {
        .data_url => |url| try std.testing.expectEqualStrings("data:image/png;base64,AAAA", url),
        else => return error.TestUnexpectedResult,
    }
}
