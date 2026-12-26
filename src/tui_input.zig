//! Terminal line input for the inline TUI: a small raw-mode editor with a `/` command menu, filtered as the
//! person types and completed with Tab (matching FreeHand's interactive session).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = std.c;
const env = @import("env.zig");
const render = @import("tui_render.zig");
const core = @import("core.zig");
const gitutil = @import("gitutil.zig");
const fsutil = @import("fsutil.zig");
const clipboard = @import("clipboard.zig");

pub const MAX_INPUT_BYTES: usize = 65536;
pub const MAX_HISTORY: usize = 200;

pub const Command = struct {
    name: []const u8,
    description: []const u8,
    /// Enter on a menu entry fills the name and a space so the person can write its argument.
    takes_arg: bool = false,
};

/// The interactive commands, in the order they appear in the `/` menu and `/help`.
pub const COMMANDS = [_]Command{
    .{ .name = "/help", .description = "commands and keys" },
    .{ .name = "/status", .description = "model, credentials, context and cost of this session" },
    .{ .name = "/model", .description = "switch the model", .takes_arg = true },
    .{ .name = "/effort", .description = "reasoning effort: low, medium, high, xhigh or max", .takes_arg = true },
    .{ .name = "/permissions", .description = "effective permission policy and confinement" },
    .{ .name = "/new", .description = "start a new session in this directory (also /clear)" },
    .{ .name = "/resume", .description = "switch to an earlier session in this directory (/resume ID for one)", .takes_arg = true },
    .{ .name = "/session", .description = "show this session's directory" },
    .{ .name = "/sessions", .description = "switch to another session in this folder" },
    .{ .name = "/rename", .description = "give this session a title", .takes_arg = true },
    .{ .name = "/context", .description = "open the model's editable transcript in $EDITOR" },
    .{ .name = "/compact", .description = "compact the context now" },
    .{ .name = "/thinking", .description = "show reasoning summaries: titles, full or off", .takes_arg = true },
    .{ .name = "/theme", .description = "dark or light colours, or auto (the terminal's)", .takes_arg = true },
    .{ .name = "/usage", .description = "this session's tokens and cost" },
    .{ .name = "/diff", .description = "show files changed since your last message" },
    .{ .name = "/undo", .description = "put files back as they were before your last message" },
    .{ .name = "/branch", .description = "branch this conversation into a new session" },
    .{ .name = "/fork", .description = "copy this conversation into a new session (also /branch)" },
    .{ .name = "/copy", .description = "copy the model's last reply (/copy 2, /copy code) or an image (/copy image PATH)" },
    .{ .name = "/export", .description = "save this session as a web page (or Markdown: /export notes.md)", .takes_arg = true },
    .{ .name = "/attach", .description = "attach an image file or data URL to the next message", .takes_arg = true },
    .{ .name = "/mcp", .description = "your MCP servers", .takes_arg = true },
    .{ .name = "/skills", .description = "the skills a new session here is told about" },
    .{ .name = "/race", .description = "experimental race: pick, review, cancel or apply", .takes_arg = true },
    .{ .name = "/login", .description = "sign in, or save an API key for a provider/service", .takes_arg = true },
    .{ .name = "/logout", .description = "sign out or remove a saved API key", .takes_arg = true },
    .{ .name = "/quit", .description = "leave the session (also /exit)" },
};

/// reference shortcut list, shown below the input while `?` help is open.
pub const SHORTCUTS = [_][2][]const u8{
    .{ "/", "commands" },
    .{ "@", "mention a file" },
    .{ "!", "shell command" },
    .{ "enter", "send" },
    .{ "alt+enter", "new line" },
    .{ "↑ ↓", "history" },
    .{ "ctrl+r", "search history" },
    .{ "ctrl+g", "edit in $EDITOR" },
    .{ "ctrl+v", "paste an image" },
    .{ "alt+p", "switch model" },
    .{ "esc", "stop the model" },
    .{ "ctrl+o", "expand thinking" },
    .{ "ctrl+l", "redraw" },
    .{ "ctrl+z", "suspend" },
    .{ "ctrl+c", "clear, or stop" },
    .{ "ctrl+d", "quit" },
    .{ "\\ enter", "new line" },
};
pub const INPUT_ROWS: usize = 10;

pub const MENU_ROWS: usize = 8;

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (prefix.len > haystack.len) return false;
    for (prefix, 0..) |ch, i| {
        if (std.ascii.toLower(haystack[i]) != std.ascii.toLower(ch)) return false;
    }
    return true;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (startsWithIgnoreCase(haystack[i..], needle)) return true;
    }
    return false;
}

fn nextBoundary(text: []const u8, i: usize) usize {
    if (i >= text.len) return text.len;
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
    return @min(text.len, i + len);
}

fn prevBoundary(text: []const u8, i: usize) usize {
    if (i == 0) return 0;
    var j = @min(i, text.len) - 1;
    while (j > 0 and (text[j] & 0xc0) == 0x80) j -= 1;
    return j;
}

fn menuQuery(before: []const u8) ?[]const u8 {
    if (before.len == 0 or before[0] != '/') return null;
    for (before) |ch| {
        if (std.ascii.isWhitespace(ch)) return null;
    }
    return before;
}

/// Project files and folders for `@` suggestions (reference `FileIndex`). `root` is borrowed
/// and must outlive the index or until `setRoot` replaces it.
pub const FileIndex = struct {
    io: Io,
    a: Allocator,
    root: []const u8,
    files: std.ArrayList([]u8) = .empty,
    dirs: std.ArrayList([]u8) = .empty,
    loaded: bool = false,
    loaded_at: f64 = 0,

    pub const Match = struct {
        path: []const u8,
        is_dir: bool,
    };

    pub const MAX_FILES: usize = 20_000;
    const MAX_SCAN_DEPTH: usize = 24;
    const GIT_OUTPUT_LIMIT: usize = 16_000_000;
    const SKIP_DIRS = [_][]const u8{
        ".git",          "node_modules", ".venv", "venv", "__pycache__", ".mypy_cache",
        ".pytest_cache", "dist",         "build", ".tox", ".next",       "target",
    };
    const GENERATED_DIRS = [_][]const u8{
        "__pycache__/", ".pytest_cache/", ".mypy_cache/", ".ruff_cache/", "node_modules/",
    };

    pub fn init(io: Io, a: Allocator, root: []const u8) FileIndex {
        return .{ .io = io, .a = a, .root = root };
    }

    pub fn setRoot(self: *FileIndex, root: []const u8) void {
        if (std.mem.eql(u8, self.root, root)) return;
        self.root = root;
        self.loaded = false;
        self.clearList(&self.files);
        self.clearList(&self.dirs);
    }

    pub fn deinit(self: *FileIndex) void {
        self.clearList(&self.files);
        self.files.deinit(self.a);
        self.clearList(&self.dirs);
        self.dirs.deinit(self.a);
    }

    fn clearList(self: *FileIndex, target: *std.ArrayList([]u8)) void {
        for (target.items) |item| self.a.free(item);
        target.clearRetainingCapacity();
    }

    fn skipDirName(name: []const u8) bool {
        for (SKIP_DIRS) |d| if (std.mem.eql(u8, name, d)) return true;
        return false;
    }

    fn generatedPath(path: []const u8) bool {
        for (GENERATED_DIRS) |d| {
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, path, from, d)) |at| {
                if (at == 0 or path[at - 1] == '/') return true;
                from = at + 1;
            }
        }
        return std.mem.endsWith(u8, path, ".pyc") or std.mem.endsWith(u8, path, ".pyo") or
            std.mem.endsWith(u8, path, ".DS_Store");
    }

    fn lessPath(_: void, x: []const u8, y: []const u8) bool {
        return std.mem.lessThan(u8, x, y);
    }

    fn scanGit(self: *FileIndex) bool {
        switch (gitutil.run(self.io, self.a, self.root, &.{ "ls-files", "-co", "--exclude-standard" }, GIT_OUTPUT_LIMIT, 5.0)) {
            .ok => |o| {
                defer self.a.free(o.stdout);
                defer self.a.free(o.stderr);
                if (o.code != 0) return false;
                var it = std.mem.splitScalar(u8, o.stdout, '\n');
                while (it.next()) |raw| {
                    if (self.files.items.len >= MAX_FILES) break;
                    const line = std.mem.trimEnd(u8, raw, "\r");
                    if (line.len == 0 or generatedPath(line)) continue;
                    const copy = self.a.dupe(u8, line) catch break;
                    self.files.append(self.a, copy) catch {
                        self.a.free(copy);
                        break;
                    };
                }
                return true;
            },
            .err => return false,
        }
    }

    fn walkDir(self: *FileIndex, dir: []const u8, rel_dir: []const u8, depth: usize) void {
        if (depth > MAX_SCAN_DEPTH or self.files.items.len >= MAX_FILES) return;
        var d = Io.Dir.cwd().openDir(self.io, dir, .{ .iterate = true }) catch return;
        defer d.close(self.io);
        var it = d.iterate();
        while (it.next(self.io) catch null) |e| {
            if (self.files.items.len >= MAX_FILES) return;
            const is_dir = e.kind == .directory;
            if (is_dir) {
                if (e.name.len == 0 or e.name[0] == '.' or skipDirName(e.name)) continue;
            } else if (e.kind != .file and e.kind != .unknown) {
                // Symlinks and special files stay out of the walk so suggestions remain inside root.
                continue;
            }
            const rel = if (rel_dir.len == 0)
                self.a.dupe(u8, e.name) catch continue
            else
                std.fmt.allocPrint(self.a, "{s}/{s}", .{ rel_dir, e.name }) catch continue;
            if (is_dir) {
                const full = std.fs.path.join(self.a, &.{ dir, e.name }) catch {
                    self.a.free(rel);
                    continue;
                };
                defer self.a.free(full);
                self.walkDir(full, rel, depth + 1);
                self.a.free(rel);
            } else if (generatedPath(rel)) {
                self.a.free(rel);
            } else {
                self.files.append(self.a, rel) catch self.a.free(rel);
            }
        }
    }

    fn rebuildDirs(self: *FileIndex) void {
        self.clearList(&self.dirs);
        for (self.files.items) |f| {
            var from: usize = 0;
            while (std.mem.indexOfScalarPos(u8, f, from, '/')) |slash| {
                const dir = self.a.dupe(u8, f[0 .. slash + 1]) catch return;
                self.dirs.append(self.a, dir) catch {
                    self.a.free(dir);
                    return;
                };
                from = slash + 1;
            }
        }
        std.mem.sort([]u8, self.dirs.items, {}, lessPath);
        var kept: usize = 0;
        for (self.dirs.items) |item| {
            if (kept > 0 and std.mem.eql(u8, self.dirs.items[kept - 1], item)) {
                self.a.free(item);
            } else {
                self.dirs.items[kept] = item;
                kept += 1;
            }
        }
        self.dirs.shrinkRetainingCapacity(kept);
    }

    fn list(self: *FileIndex) void {
        const now = core.now();
        if (self.loaded and now - self.loaded_at < 15.0) return;
        self.clearList(&self.files);
        self.clearList(&self.dirs);
        self.loaded = true;
        self.loaded_at = now;
        if (!self.scanGit()) self.walkDir(self.root, "", 0);
        std.mem.sort([]u8, self.files.items, {}, lessPath);
        self.rebuildDirs();
    }

    fn subsequenceIgnoreCase(haystack: []const u8, needle: []const u8) bool {
        var j: usize = 0;
        for (haystack) |ch| {
            if (j >= needle.len) break;
            if (std.ascii.toLower(ch) == std.ascii.toLower(needle[j])) j += 1;
        }
        return j == needle.len;
    }

    fn rank(path: []const u8, query: []const u8) ?u8 {
        const p = std.mem.trimEnd(u8, path, "/");
        if (startsWithIgnoreCase(p, query)) return 0;
        const base = if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| p[i + 1 ..] else p;
        if (startsWithIgnoreCase(base, query)) return 1;
        if (containsIgnoreCase(base, query)) return 2;
        if (containsIgnoreCase(p, query)) return 3;
        if (subsequenceIgnoreCase(p, query)) return 4;
        return null;
    }

    /// Files and folders matching `query`, best first: prefix of the path, of the name, inside
    /// the name, inside the path, then the letters in order. Fills `out` and returns its count.
    pub fn matches(self: *FileIndex, query: []const u8, out: []Match) usize {
        self.list();
        if (out.len == 0) return 0;
        const Scored = struct {
            rank: u8,
            cells: usize,
            path: []const u8,
            is_dir: bool,
        };
        var scored: std.ArrayList(Scored) = .empty;
        defer scored.deinit(self.a);
        for (self.files.items) |path| {
            const r = rank(path, query) orelse continue;
            scored.append(self.a, .{ .rank = r, .cells = std.unicode.utf8CountCodepoints(path) catch path.len, .path = path, .is_dir = false }) catch break;
        }
        for (self.dirs.items) |path| {
            const r = rank(path, query) orelse continue;
            scored.append(self.a, .{ .rank = r, .cells = std.unicode.utf8CountCodepoints(path) catch path.len, .path = path, .is_dir = true }) catch break;
        }
        std.mem.sort(Scored, scored.items, {}, struct {
            fn less(_: void, x: Scored, y: Scored) bool {
                if (x.rank != y.rank) return x.rank < y.rank;
                if (x.cells != y.cells) return x.cells < y.cells;
                return std.mem.lessThan(u8, x.path, y.path);
            }
        }.less);
        const n = @min(out.len, scored.items.len);
        for (scored.items[0..n], 0..) |s, i| out[i] = .{ .path = s.path, .is_dir = s.is_dir };
        return n;
    }
};

pub const MAX_MENTIONS: usize = 30;

fn mentionQuery(before: []const u8) ?[]const u8 {
    if (before.len == 0 or std.ascii.isWhitespace(before[before.len - 1])) return null;
    var start = before.len;
    while (start > 0 and !std.ascii.isWhitespace(before[start - 1])) start -= 1;
    const word = before[start..];
    if (word.len == 0 or word[0] != '@') return null;
    return word[1..];
}

pub const MenuKind = enum { none, command, mention };

/// The `/` command and `@` file/folder suggestion menu.
pub const Menu = struct {
    matches: [COMMANDS.len]usize = undefined,
    len: usize = 0,
    at: usize = 0,
    closed: bool = false,
    kind: MenuKind = .none,
    files: ?*FileIndex = null,
    mentions: [MAX_MENTIONS]FileIndex.Match = undefined,

    pub fn textChanged(self: *Menu, before_cursor: []const u8) void {
        self.closed = false;
        self.refresh(before_cursor);
    }

    pub fn refresh(self: *Menu, before_cursor: []const u8) void {
        self.len = 0;
        self.at = 0;
        self.kind = .none;
        if (self.closed) return;
        if (menuQuery(before_cursor)) |query| {
            self.kind = .command;
            for (COMMANDS, 0..) |cmd, i| {
                if (startsWithIgnoreCase(cmd.name, query)) {
                    self.matches[self.len] = i;
                    self.len += 1;
                }
            }
            if (query.len > 1) {
                const inside = query[1..];
                for (COMMANDS, 0..) |cmd, i| {
                    if (startsWithIgnoreCase(cmd.name, query)) continue;
                    if (containsIgnoreCase(cmd.name[1..], inside)) {
                        self.matches[self.len] = i;
                        self.len += 1;
                    }
                }
            }
            if (self.len == 0) self.kind = .none;
            return;
        }
        if (mentionQuery(before_cursor)) |query| {
            const files = self.files orelse return;
            self.len = files.matches(query, &self.mentions);
            self.kind = if (self.len > 0) .mention else .none;
        }
    }

    pub fn close(self: *Menu) void {
        self.closed = true;
        self.len = 0;
        self.at = 0;
        self.kind = .none;
    }

    pub fn visible(self: *const Menu) bool {
        return !self.closed and self.len > 0;
    }

    pub fn up(self: *Menu) void {
        if (self.len == 0) return;
        self.at = if (self.at == 0) self.len - 1 else self.at - 1;
    }

    pub fn down(self: *Menu) void {
        if (self.len == 0) return;
        self.at = (self.at + 1) % self.len;
    }

    pub fn current(self: *const Menu) ?*const Command {
        if (!self.visible() or self.kind != .command) return null;
        return &COMMANDS[self.matches[self.at]];
    }

    pub fn currentMention(self: *const Menu) ?FileIndex.Match {
        if (!self.visible() or self.kind != .mention) return null;
        return self.mentions[self.at];
    }

    /// Completes the selected command in place of the slash word before the cursor and hides the menu.
    pub fn accept(self: *Menu, a: Allocator, editor: *LineEditor, add_space: bool) !?Command {
        const cmd = self.current() orelse return null;
        const before = editor.beforeCursor();
        var start: usize = 0;
        var i = before.len;
        while (i > 0) : (i -= 1) {
            if (std.ascii.isWhitespace(before[i - 1])) {
                start = i;
                break;
            }
        }
        try editor.replaceRange(a, start, editor.cursor, cmd.name);
        if (add_space) {
            const at_space = editor.cursor < editor.text.items.len and std.ascii.isWhitespace(editor.text.items[editor.cursor]);
            if (!at_space) try editor.insert(a, " ");
        }
        self.closed = true;
        self.len = 0;
        self.at = 0;
        self.kind = .none;
        return cmd.*;
    }

    /// Accepts the highlighted `/` command or `@` path. Folder mentions stay open to drill in.
    pub fn acceptEntry(self: *Menu, a: Allocator, editor: *LineEditor, add_space: bool) !?Command {
        if (self.kind == .mention) {
            try self.acceptMention(a, editor);
            return null;
        }
        return self.accept(a, editor, add_space);
    }

    fn acceptMention(self: *Menu, a: Allocator, editor: *LineEditor) !void {
        const m = self.currentMention() orelse return;
        const is_dir = m.is_dir;
        const clean = try render.oneLine(a, m.path, 4096);
        defer a.free(clean);
        const before = editor.beforeCursor();
        var start = before.len;
        while (start > 0 and !std.ascii.isWhitespace(before[start - 1])) start -= 1;
        const token = try std.fmt.allocPrint(a, "@{s}", .{clean});
        defer a.free(token);
        try editor.replaceRange(a, start, editor.cursor, token);
        if (!is_dir) {
            const at_space = editor.cursor < editor.text.items.len and std.ascii.isWhitespace(editor.text.items[editor.cursor]);
            if (!at_space) try editor.insert(a, " ");
        }
        self.textChanged(editor.beforeCursor());
        if (!is_dir) self.close();
    }
};

pub const Row = struct { start: usize, end: usize };
pub const Layout = struct { rows: []Row, cursor_row: usize, cursor_col: usize };

fn isWordChar(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isAlphanumeric(@intCast(cp));
    return true;
}

/// The multi-line input buffer: bytes with a UTF-8 boundary cursor, wrapped rows for display
/// and Up/Down, and line-scoped Home/End/kill (reference `Editor`).
pub const LineEditor = struct {
    text: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    goal: ?usize = null,
    /// Large bracketed pastes behind `[Pasted text #N +M lines]` placeholders, in insertion order.
    pastes: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *LineEditor, a: Allocator) void {
        for (self.pastes.items) |body| a.free(body);
        self.pastes.deinit(a);
        self.text.deinit(a);
    }

    pub fn clear(self: *LineEditor) void {
        self.text.clearRetainingCapacity();
        self.cursor = 0;
        self.goal = null;
    }

    pub fn set(self: *LineEditor, a: Allocator, s: []const u8) !void {
        self.clear();
        const bounded = s[0..@min(s.len, MAX_INPUT_BYTES)];
        try self.text.appendSlice(a, bounded);
        self.cursor = self.text.items.len;
    }

    pub fn beforeCursor(self: *const LineEditor) []const u8 {
        return self.text.items[0..self.cursor];
    }

    pub fn insert(self: *LineEditor, a: Allocator, s: []const u8) !void {
        const room = MAX_INPUT_BYTES -| self.text.items.len;
        const n = @min(room, s.len);
        if (n == 0) return;
        try self.text.insertSlice(a, self.cursor, s[0..n]);
        self.cursor += n;
        self.goal = null;
    }

    pub fn replaceRange(self: *LineEditor, a: Allocator, start: usize, stop: usize, s: []const u8) !void {
        const stop_clamped = @max(stop, start);
        try self.text.replaceRange(a, start, stop_clamped - start, s);
        self.cursor = start + s.len;
        self.goal = null;
    }

    pub fn cut(self: *LineEditor, start: usize, stop: usize) void {
        self.text.replaceRangeAssumeCapacity(start, stop - start, "");
        self.cursor = start;
        self.goal = null;
    }

    pub fn backspace(self: *LineEditor) void {
        if (self.cursor == 0) return;
        const start = prevBoundary(self.text.items, self.cursor);
        self.text.replaceRangeAssumeCapacity(start, self.cursor - start, "");
        self.cursor = start;
        self.goal = null;
    }

    pub fn delete(self: *LineEditor) void {
        if (self.cursor >= self.text.items.len) return;
        const stop = nextBoundary(self.text.items, self.cursor);
        self.text.replaceRangeAssumeCapacity(self.cursor, stop - self.cursor, "");
        self.goal = null;
    }

    /// Inserts a bracketed paste. Large pastes (over 1500 bytes or 20 lines) collapse behind a
    /// FreeHand-style `[Pasted text #N +M lines] ` placeholder; small pastes keep the existing
    /// flattened single-line normalization.
    pub fn paste(self: *LineEditor, a: Allocator, raw: []const u8) !void {
        const block = try normalizePasteLines(a, raw);
        const lines = pasteLineCount(block);
        if (block.len > 1500 or lines > 20) {
            self.pastes.append(a, block) catch |e| {
                a.free(block);
                return e;
            };
            const token = std.fmt.allocPrint(a, "[Pasted text #{d} +{d} lines] ", .{ self.pastes.items.len, lines }) catch |e| {
                _ = self.pastes.pop();
                a.free(block);
                return e;
            };
            defer a.free(token);
            self.insert(a, token) catch |e| {
                _ = self.pastes.pop();
                a.free(block);
                return e;
            };
        } else {
            defer a.free(block);
            const flat = try normalizePaste(a, raw);
            defer a.free(flat);
            try self.insert(a, flat);
        }
    }

    /// Replaces every `[Pasted text #N +M lines]` token with its stored body.
    pub fn expandPastes(self: *const LineEditor, a: Allocator, text: []const u8) ![]u8 {
        var out = try a.dupe(u8, text);
        errdefer a.free(out);
        for (self.pastes.items, 0..) |body, i| {
            var pat_buf: [64]u8 = undefined;
            const pat = std.fmt.bufPrint(&pat_buf, "[Pasted text #{d} +{d} lines]", .{ i + 1, pasteLineCount(body) }) catch continue;
            if (std.mem.indexOf(u8, out, pat) == null) continue;
            const next = try replaceAll(a, out, pat, body);
            a.free(out);
            out = next;
        }
        return out;
    }

    /// Finds the placeholder under the cursor for Backspace (`before`) or Delete.
    pub fn placeholderAt(self: *const LineEditor, before: bool) ?[2]usize {
        const text = self.text.items;
        const pos = self.cursor;
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, text, from, "[Pasted text #")) |start| {
            const close = std.mem.indexOfScalarPos(u8, text, start, ']') orelse return null;
            const stop = close + 1;
            if ((before and start < pos and pos <= stop) or (!before and start <= pos and pos < stop)) return .{ start, stop };
            from = stop;
        }
        return null;
    }

    fn lineStart(self: *const LineEditor) usize {
        if (std.mem.lastIndexOfScalar(u8, self.text.items[0..self.cursor], '\n')) |i| return i + 1;
        return 0;
    }

    fn lineEnd(self: *const LineEditor) usize {
        if (std.mem.indexOfScalarPos(u8, self.text.items, self.cursor, '\n')) |i| return i;
        return self.text.items.len;
    }

    fn wordStart(self: *const LineEditor) usize {
        var i = self.cursor;
        while (i > 0) {
            const start = prevBoundary(self.text.items, i);
            const cp = std.unicode.utf8Decode(self.text.items[start..i]) catch 0xfffd;
            if (isWordChar(cp)) break;
            i = start;
        }
        while (i > 0) {
            const start = prevBoundary(self.text.items, i);
            const cp = std.unicode.utf8Decode(self.text.items[start..i]) catch 0xfffd;
            if (!isWordChar(cp)) break;
            i = start;
        }
        return i;
    }

    fn wordEnd(self: *const LineEditor) usize {
        var i = self.cursor;
        while (i < self.text.items.len) {
            const stop = nextBoundary(self.text.items, i);
            const cp = std.unicode.utf8Decode(self.text.items[i..stop]) catch 0xfffd;
            if (isWordChar(cp)) break;
            i = stop;
        }
        while (i < self.text.items.len) {
            const stop = nextBoundary(self.text.items, i);
            const cp = std.unicode.utf8Decode(self.text.items[i..stop]) catch 0xfffd;
            if (!isWordChar(cp)) break;
            i = stop;
        }
        return i;
    }

    pub fn wordLeft(self: *LineEditor) void {
        self.cursor = self.wordStart();
        self.goal = null;
    }

    pub fn wordRight(self: *LineEditor) void {
        self.cursor = self.wordEnd();
        self.goal = null;
    }

    pub fn deleteWordBefore(self: *LineEditor) void {
        const start = self.wordStart();
        self.text.replaceRangeAssumeCapacity(start, self.cursor - start, "");
        self.cursor = start;
        self.goal = null;
    }

    pub fn killToStart(self: *LineEditor) void {
        const start = self.lineStart();
        self.text.replaceRangeAssumeCapacity(start, self.cursor - start, "");
        self.cursor = start;
    }

    /// Ctrl-K: to the end of the line, or the line break itself at its end.
    pub fn killToEnd(self: *LineEditor) void {
        const end0 = self.lineEnd();
        const end_pos = if (end0 == self.cursor) nextBoundary(self.text.items, end0) else end0;
        self.text.replaceRangeAssumeCapacity(self.cursor, end_pos - self.cursor, "");
    }

    pub fn left(self: *LineEditor) void {
        self.cursor = prevBoundary(self.text.items, self.cursor);
        self.goal = null;
    }

    pub fn right(self: *LineEditor) void {
        self.cursor = nextBoundary(self.text.items, self.cursor);
        self.goal = null;
    }

    pub fn home(self: *LineEditor) void {
        self.cursor = self.lineStart();
        self.goal = null;
    }

    pub fn end(self: *LineEditor) void {
        self.cursor = self.lineEnd();
        self.goal = null;
    }

    pub fn cursorCells(self: *const LineEditor) usize {
        return render.displayWidth(self.text.items[self.lineStart()..self.cursor]);
    }

    /// The rows the text takes at `cells` wide, and the cursor's (row, column) in them.
    pub fn layout(self: *const LineEditor, a: Allocator, cells_in: usize) !Layout {
        const cells = @max(cells_in, 2);
        var rows: std.ArrayList(Row) = .empty;
        errdefer rows.deinit(a);
        var cursor_row: ?usize = null;
        var cursor_col: usize = 0;
        var start: usize = 0;
        while (true) {
            const nl = std.mem.indexOfScalarPos(u8, self.text.items, start, '\n');
            const end_of_line = nl orelse self.text.items.len;
            var row_start = start;
            var used: usize = 0;
            var i = start;
            while (i < end_of_line) {
                const stop = nextBoundary(self.text.items, i);
                const cp = std.unicode.utf8Decode(self.text.items[i..stop]) catch 0xfffd;
                const w = render.cellWidth(cp);
                if (used + w > cells) {
                    try rows.append(a, .{ .start = row_start, .end = i });
                    row_start = i;
                    used = 0;
                }
                if (i == self.cursor) {
                    cursor_row = rows.items.len;
                    cursor_col = used;
                }
                used += w;
                i = stop;
            }
            if (self.cursor == end_of_line) {
                if (used >= cells) {
                    cursor_row = rows.items.len + 1;
                    cursor_col = 0;
                } else {
                    cursor_row = rows.items.len;
                    cursor_col = used;
                }
            }
            try rows.append(a, .{ .start = row_start, .end = end_of_line });
            if (cursor_row) |cr| {
                if (cr == rows.items.len) {
                    try rows.append(a, .{ .start = end_of_line, .end = end_of_line });
                }
            }
            if (nl == null) break;
            start = end_of_line + 1;
        }
        return .{ .rows = try rows.toOwnedSlice(a), .cursor_row = cursor_row orelse 0, .cursor_col = cursor_col };
    }

    /// Up or Down one row; false when there is no row that way (so history can take the key).
    pub fn vertical(self: *LineEditor, down: bool, cells_in: usize) bool {
        const l = self.layout(std.heap.c_allocator, cells_in) catch return false;
        defer std.heap.c_allocator.free(l.rows);
        const target: usize = if (down)
            l.cursor_row + 1
        else blk: {
            if (l.cursor_row == 0) return false;
            break :blk l.cursor_row - 1;
        };
        if (target >= l.rows.len) return false;
        const row = l.rows[target];
        const goal = self.goal orelse l.cursor_col;
        self.goal = goal;
        var used: usize = 0;
        var at = row.end;
        var i = row.start;
        while (i < row.end) {
            const stop = nextBoundary(self.text.items, i);
            const cp = std.unicode.utf8Decode(self.text.items[i..stop]) catch 0xfffd;
            const w = render.cellWidth(cp);
            if (used + w > goal) {
                at = i;
                break;
            }
            used += w;
            i = stop;
        }
        self.cursor = at;
        return true;
    }
};

pub const Key = union(enum) {
    char: u21,
    enter,
    newline,
    tab,
    backtab,
    backspace,
    alt_backspace,
    delete,
    escape,
    up,
    down,
    left,
    right,
    word_left,
    word_right,
    home,
    end,
    page_up,
    page_down,
    ctrl_a,
    ctrl_b,
    ctrl_c,
    ctrl_d,
    ctrl_e,
    ctrl_f,
    ctrl_g,
    ctrl_h,
    ctrl_k,
    ctrl_l,
    ctrl_n,
    ctrl_o,
    ctrl_p,
    ctrl_r,
    ctrl_u,
    ctrl_v,
    ctrl_w,
    ctrl_z,
    /// Terminal focus reporting (CSI ? 1004): the window gained/lost keyboard focus.
    focus_in,
    focus_out,
    alt: u21,
    paste: struct { text: []const u8, truncated: bool = false },
    unknown,
};

const Parsed = union(enum) {
    key: struct { value: Key, used: usize },
    skip: usize,
    incomplete,
};

fn keyParsed(value: Key, used: usize) Parsed {
    return .{ .key = .{ .value = value, .used = used } };
}

const PASTE_START = "\x1b[200~";
const PASTE_END = "\x1b[201~";

/// Turns terminal bytes into keys; escape sequences split across reads wait for the rest.
/// Bracketed paste payloads are buffered dynamically and returned as one key without a
/// 16 KiB cap; pasted newlines therefore never submit the input prematurely.
pub const KeyParser = struct {
    /// Retained for callers/tests that reference the old paste window; pastes are no longer capped.
    pub const MAX_PASTE_BYTES: usize = 16384;

    buf: std.ArrayListUnmanaged(u8) = .empty,
    start: usize = 0,
    paste_buf: std.ArrayListUnmanaged(u8) = .empty,

    pub fn deinit(self: *KeyParser) void {
        self.buf.deinit(std.heap.c_allocator);
        self.paste_buf.deinit(std.heap.c_allocator);
    }

    fn view(self: *const KeyParser) []const u8 {
        return self.buf.items[self.start..];
    }

    fn compact(self: *KeyParser) void {
        if (self.start == 0) return;
        if (self.start >= self.buf.items.len) {
            self.buf.clearRetainingCapacity();
            self.start = 0;
            return;
        }
        const rest = self.buf.items.len - self.start;
        std.mem.copyForwards(u8, self.buf.items[0..rest], self.buf.items[self.start..]);
        self.buf.items.len = rest;
        self.start = 0;
    }

    pub fn feed(self: *KeyParser, bytes: []const u8) void {
        self.compact();
        self.buf.appendSlice(std.heap.c_allocator, bytes) catch {};
    }

    pub fn pending(self: *const KeyParser) bool {
        return self.start < self.buf.items.len;
    }

    fn isPrefixOf(buf: []const u8, marker: []const u8) bool {
        if (buf.len >= marker.len) return false;
        return std.mem.eql(u8, buf, marker[0..buf.len]);
    }

    pub fn next(self: *KeyParser, flush: bool) ?Key {
        self.compact();
        while (true) {
            const b = self.view();
            if (b.len == 0) return null;
            if (b.len >= PASTE_START.len and std.mem.eql(u8, b[0..PASTE_START.len], PASTE_START)) {
                const payload = b[PASTE_START.len..];
                if (std.mem.indexOf(u8, payload, PASTE_END)) |idx| {
                    self.paste_buf.clearRetainingCapacity();
                    self.paste_buf.appendSlice(std.heap.c_allocator, payload[0..idx]) catch {};
                    self.start += PASTE_START.len + idx + PASTE_END.len;
                    return .{ .paste = .{ .text = self.paste_buf.items, .truncated = false } };
                }
                if (flush) {
                    self.paste_buf.clearRetainingCapacity();
                    self.paste_buf.appendSlice(std.heap.c_allocator, payload) catch {};
                    self.start += b.len;
                    return .{ .paste = .{ .text = self.paste_buf.items, .truncated = false } };
                }
                return null;
            }
            if (KeyParser.isPrefixOf(b, PASTE_START)) {
                if (!flush) return null;
                // Incomplete start marker on flush: emit the leading ESC as a plain escape.
                self.start += 1;
                return .escape;
            }
            const parsed = self.parse(flush);
            switch (parsed) {
                .incomplete => return null,
                .skip => |n| self.start += @min(n, b.len),
                .key => |k| {
                    self.start += @min(k.used, b.len);
                    return k.value;
                },
            }
        }
    }

    fn parseEscape(self: *const KeyParser, flush: bool) Parsed {
        const b = self.view();
        if (b.len == 1) {
            if (flush) return keyParsed(.escape, 1);
            return .incomplete;
        }
        if (b[1] == '[') {
            var i: usize = 2;
            while (i < b.len and b[i] >= 0x20 and b[i] <= 0x3f) : (i += 1) {}
            if (i >= b.len) {
                if (!flush) return .incomplete;
                return .{ .skip = b.len };
            }
            const used = i + 1;
            const final = b[i];
            const params = b[2..i];
            const first = csiParam(params, 0);
            const modifier = csiParam(params, 1);
            const alt_or_ctrl = modifier == 3 or modifier == 5 or modifier == 7;
            return switch (final) {
                'A' => keyParsed(.up, used),
                'B' => keyParsed(.down, used),
                'C' => keyParsed(if (alt_or_ctrl) .word_right else .right, used),
                'D' => keyParsed(if (alt_or_ctrl) .word_left else .left, used),
                'H' => keyParsed(.home, used),
                'F' => keyParsed(.end, used),
                'Z' => keyParsed(.backtab, used),
                'I' => if (params.len == 0) keyParsed(.focus_in, used) else .{ .skip = used },
                'O' => if (params.len == 0) keyParsed(.focus_out, used) else .{ .skip = used },
                'u' => if (first == 13) keyParsed(.newline, used) else .{ .skip = used },
                '~' => switch (first) {
                    1, 7 => keyParsed(.home, used),
                    4, 8 => keyParsed(.end, used),
                    3 => keyParsed(.delete, used),
                    5 => keyParsed(.page_up, used),
                    6 => keyParsed(.page_down, used),
                    27 => if (csiParam(params, 2) == 13) keyParsed(.newline, used) else .{ .skip = used },
                    else => .{ .skip = used },
                },
                else => .{ .skip = used },
            };
        }
        if (b[1] == 'O') {
            if (b.len < 3) return if (flush) .{ .skip = b.len } else .incomplete;
            return switch (b[2]) {
                'A' => keyParsed(.up, 3),
                'B' => keyParsed(.down, 3),
                'C' => keyParsed(.right, 3),
                'D' => keyParsed(.left, 3),
                'H' => keyParsed(.home, 3),
                'F' => keyParsed(.end, 3),
                else => .{ .skip = 3 },
            };
        }
        if (b[1] == ']') {
            // A terminal's OSC reply (for example a colour query) is never typed input.
            var end: ?usize = null;
            for (b, 0..) |ch, idx| {
                if (ch == 0x07) {
                    end = idx;
                    break;
                }
                if (ch == 0x1b and idx + 1 < b.len and b[idx + 1] == '\\') {
                    end = idx + 1;
                    break;
                }
            }
            if (end) |e| return .{ .skip = e + 1 };
            if (flush) return .{ .skip = b.len };
            return .incomplete;
        }
        if (b[1] == '\r' or b[1] == '\n') return keyParsed(.newline, 2);
        if (b[1] == 0x7f or b[1] == 0x08) return keyParsed(.alt_backspace, 2);
        if (b[1] == 0x1b) return keyParsed(.escape, 1);
        if (b[1] >= 0x20 and b[1] <= 0x7e) {
            return switch (b[1]) {
                'b' => keyParsed(.word_left, 2),
                'f' => keyParsed(.word_right, 2),
                else => keyParsed(.{ .alt = b[1] }, 2),
            };
        }
        return keyParsed(.escape, 1);
    }

    fn parse(self: *const KeyParser, flush: bool) Parsed {
        const b = self.view();
        switch (b[0]) {
            0x1b => return self.parseEscape(flush),
            '\r' => return keyParsed(.enter, 1),
            '\n' => return keyParsed(.newline, 1),
            '\t' => return keyParsed(.tab, 1),
            0x7f => return keyParsed(.backspace, 1),
            0x01 => return keyParsed(.ctrl_a, 1),
            0x02 => return keyParsed(.ctrl_b, 1),
            0x03 => return keyParsed(.ctrl_c, 1),
            0x04 => return keyParsed(.ctrl_d, 1),
            0x05 => return keyParsed(.ctrl_e, 1),
            0x06 => return keyParsed(.ctrl_f, 1),
            0x07 => return keyParsed(.ctrl_g, 1),
            0x08 => return keyParsed(.ctrl_h, 1),
            0x0b => return keyParsed(.ctrl_k, 1),
            0x0c => return keyParsed(.ctrl_l, 1),
            0x0e => return keyParsed(.ctrl_n, 1),
            0x0f => return keyParsed(.ctrl_o, 1),
            0x10 => return keyParsed(.ctrl_p, 1),
            0x12 => return keyParsed(.ctrl_r, 1),
            0x15 => return keyParsed(.ctrl_u, 1),
            0x16 => return keyParsed(.ctrl_v, 1),
            0x17 => return keyParsed(.ctrl_w, 1),
            0x1a => return keyParsed(.ctrl_z, 1),
            0x00, 0x11, 0x13, 0x14, 0x18, 0x19, 0x1c...0x1f => return .{ .skip = 1 },
            0x20...0x7e => return keyParsed(.{ .char = b[0] }, 1),
            else => {
                const n = std.unicode.utf8ByteSequenceLength(b[0]) catch return .{ .skip = 1 };
                if (b.len < n) return if (flush) .{ .skip = 1 } else .incomplete;
                const cp = std.unicode.utf8Decode(b[0..n]) catch return .{ .skip = 1 };
                return keyParsed(.{ .char = cp }, n);
            },
        }
    }
};

fn csiParam(params: []const u8, want: usize) u32 {
    var index: usize = 0;
    var value: u32 = 0;
    for (params) |ch| {
        if (ch == ';') {
            if (index == want) return value;
            index += 1;
            value = 0;
        } else if (ch >= '0' and ch <= '9') {
            value = value * 10 + (ch - '0');
        } else if (ch == '?' or ch == '>' or ch == '<' or ch == '=') {
            // Private CSI prefixes are not numeric parameters.
        } else {
            value = 0;
        }
    }
    return if (index == want) value else 0;
}

fn visibleWidth(s: []const u8) usize {
    return render.displayWidth(s);
}

fn appendTruncated(out: *std.ArrayList(u8), a: Allocator, text: []const u8, max_cols: usize) !void {
    if (max_cols == 0) return;
    const clipped = try render.truncateCells(a, text, max_cols, false);
    defer a.free(clipped);
    try out.appendSlice(a, clipped);
}

/// Draws the boxed prompt/input (with the `/` menu when visible) as one in-place frame,
/// leaving the cursor in the input. Kept as a bytes-in/bytes-out helper for tests and callers
/// that manage their own screen; the live TUI uses a persistent Screen and redraw().
pub fn renderFrame(a: Allocator, prompt: []const u8, editor: *const LineEditor, menu: *const Menu, width_in: usize) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const width = @max(width_in, 20);
    const w = @max(width - 1, 20);
    const theme = render.Theme{};
    const box = try renderInputBoxPrompt(ar, w, prompt, editor.text.items, editor.cursor, "", theme, .focused);
    var live: std.ArrayList([]const u8) = .empty;
    for (box.lines) |line| try live.append(ar, line);
    if (menu.visible()) {
        const menu_lines = try renderMenuLines(ar, menu, w, theme);
        for (menu_lines) |line| try live.append(ar, line);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "\r\x1b[?25l\x1b[J");
    for (live.items, 0..) |line, i| {
        if (i > 0) try out.appendSlice(a, "\r\n");
        try out.appendSlice(a, line);
    }
    const last = live.items.len -| 1;
    const row = @min(box.cursor_row, last);
    if (live.items.len > 0 and last > row) {
        var tmp: [32]u8 = undefined;
        const up = std.fmt.bufPrint(&tmp, "\x1b[{d}A", .{last - row}) catch "";
        try out.appendSlice(a, up);
    }
    try out.append(a, '\r');
    if (box.cursor_col > 0) {
        var tmp: [32]u8 = undefined;
        const right = std.fmt.bufPrint(&tmp, "\x1b[{d}C", .{box.cursor_col}) catch "";
        try out.appendSlice(a, right);
    }
    try out.appendSlice(a, "\x1b[?25h");
    return out.toOwnedSlice(a);
}

/// Leaves the accepted input on its own line, with the menu cleared. Emits one blank separator
/// line before the user block, then the `> text` block wrapped with a two-column hanging indent.
pub fn finishFrameThemed(a: Allocator, prompt: []const u8, text: []const u8, theme: render.Theme) ![]u8 {
    _ = theme;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "\r\x1b[?25h\x1b[J\n");
    const cols = @max(terminalWidth(), 20);
    const lines = try render.renderUserBlockLines(a, prompt, text, cols, 262_144);
    defer render.freeLines(a, lines);
    for (lines) |line| {
        try out.appendSlice(a, line);
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

pub fn finishFrame(a: Allocator, prompt: []const u8, text: []const u8) ![]u8 {
    return finishFrameThemed(a, prompt, text, .{});
}

pub const Size = struct { cols: usize, rows: usize };

/// Terminal columns and rows from the TTY, or COLUMNS/LINES, or 80x24.
pub fn terminalSize() Size {
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    if (c.ioctl(1, @intCast(c.T.IOCGWINSZ), &ws) == 0 and ws.col > 0) {
        return .{ .cols = @intCast(ws.col), .rows = if (ws.row > 0) @intCast(ws.row) else 24 };
    }
    var cols: usize = 80;
    var rows: usize = 24;
    if (env.get("COLUMNS")) |v| {
        if (std.fmt.parseInt(usize, v, 10)) |n| {
            if (n > 0) cols = n;
        } else |_| {}
    }
    if (env.get("LINES")) |v| {
        if (std.fmt.parseInt(usize, v, 10)) |n| {
            if (n > 0) rows = n;
        } else |_| {}
    }
    return .{ .cols = cols, .rows = rows };
}

pub const Cursor = struct { row: usize, col: usize };
pub const PaintResult = struct { bytes: []u8, cursor_row: usize };

/// reference Screen::paint as bytes: synchronized update, move to the top of the previous live
/// area, clear it, print finished lines above it, then draw the live region in place and leave
/// the cursor at `cursor` (hidden when there is none). `reset_screen` repaints from a clean
/// viewport instead (used when a resize reflowed the previous live area so its top row can no
/// longer be found by moving up `cursor_row_in`).
pub fn paintScreenBytes(a: Allocator, cursor_row_in: usize, commit: []const []const u8, live: []const []const u8, cursor: ?Cursor, reset_screen: bool) !PaintResult {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "\x1b[?2026h\x1b[?25l");
    if (reset_screen) {
        try out.appendSlice(a, "\x1b[2J\x1b[H");
    } else {
        try out.append(a, '\r');
        if (cursor_row_in > 0) {
            var buf: [32]u8 = undefined;
            try out.appendSlice(a, std.fmt.bufPrint(&buf, "\x1b[{d}A", .{cursor_row_in}) catch "");
        }
    }
    try out.appendSlice(a, "\x1b[J");
    for (commit) |line| {
        try out.appendSlice(a, line);
        try out.appendSlice(a, "\r\n");
    }
    for (live, 0..) |line, i| {
        if (i > 0) try out.appendSlice(a, "\r\n");
        try out.appendSlice(a, line);
    }
    var cursor_row: usize = 0;
    if (live.len == 0) {
        try out.appendSlice(a, "\x1b[?25h");
    } else {
        const last = live.len - 1;
        cursor_row = last;
        if (cursor) |cur| {
            const row = @min(cur.row, last);
            if (last > row) {
                var buf: [32]u8 = undefined;
                try out.appendSlice(a, std.fmt.bufPrint(&buf, "\x1b[{d}A", .{last - row}) catch "");
            }
            try out.append(a, '\r');
            if (cur.col > 0) {
                var buf: [32]u8 = undefined;
                try out.appendSlice(a, std.fmt.bufPrint(&buf, "\x1b[{d}C", .{cur.col}) catch "");
            }
            try out.appendSlice(a, "\x1b[?25h");
            cursor_row = row;
        }
    }
    try out.appendSlice(a, "\x1b[?2026l");
    return .{ .bytes = try out.toOwnedSlice(a), .cursor_row = cursor_row };
}

pub fn clearScreenBytes(a: Allocator, cursor_row_in: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, '\r');
    if (cursor_row_in > 0) {
        var buf: [32]u8 = undefined;
        try out.appendSlice(a, std.fmt.bufPrint(&buf, "\x1b[{d}A", .{cursor_row_in}) catch "");
    }
    try out.appendSlice(a, "\x1b[J\x1b[?25h");
    return out.toOwnedSlice(a);
}

/// The bottom live region's painter: finished lines scroll above it, the live area is redrawn
/// in place on each frame (reference `Screen`). A terminal resize reflows the screen, so the old
/// live area's top row can no longer be located from `cursor_row`; the next frame clears the
/// viewport and draws from the top-left instead of leaving stale borders above the live UI.
pub const Screen = struct {
    cursor_row: usize = 0,
    cols: usize = 0,
    rows: usize = 0,
    /// Whether the last frame drew a live region whose rows may need erasing after resize.
    had_live: bool = false,

    pub fn paint(self: *Screen, io: Io, size: Size, commit: []const []const u8, live: []const []const u8, cursor: ?Cursor) void {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena_state.deinit();
        const resized = self.had_live and (self.cols != size.cols or self.rows != size.rows);
        const res = paintScreenBytes(arena_state.allocator(), self.cursor_row, commit, live, cursor, resized) catch return;
        stdoutWrite(io, res.bytes);
        self.cursor_row = res.cursor_row;
        self.cols = size.cols;
        self.rows = size.rows;
        self.had_live = live.len > 0;
    }

    pub fn clear(self: *Screen, io: Io) void {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena_state.deinit();
        const size = terminalSize();
        const resized = self.had_live and (self.cols != size.cols or self.rows != size.rows);
        const bytes = if (resized)
            paintScreenBytes(arena_state.allocator(), 0, &.{}, &.{}, null, true) catch return
        else
            PaintResult{ .bytes = clearScreenBytes(arena_state.allocator(), self.cursor_row) catch return, .cursor_row = 0 };
        stdoutWrite(io, bytes.bytes);
        self.cursor_row = 0;
        self.cols = size.cols;
        self.rows = size.rows;
        self.had_live = false;
    }
};

pub const InputFrame = struct {
    lines: [][]u8,
    cursor_row: usize,
    cursor_col: usize,
};

pub fn freeInputFrame(a: Allocator, frame: InputFrame) void {
    for (frame.lines) |line| a.free(line);
    a.free(frame.lines);
}

fn appendRepeated(a: Allocator, out: *std.ArrayList(u8), unit: []const u8, n: usize) !void {
    for (0..n) |_| try out.appendSlice(a, unit);
}

/// What the composer's border says at a glance: dim gray when the terminal is idle, accent
/// while the prompt has focus, amber while the agent is running, and green once a message is
/// queued for the next step.
pub const ComposerState = enum { idle, focused, running, queued };

pub fn composerBorderStyle(state: ComposerState) render.Style {
    return .{ .fg = .{ .role = switch (state) {
        .idle => .border,
        .focused => .accent,
        .running => .warn,
        .queued => .ok,
    } } };
}

/// reference `input_box`: a bordered single-row editor (`╭─╮ │ › text │ ╰─╯`) with a dim hint
/// when empty. The border color tracks `state`. Returns owned lines and the cursor position
/// in cells.
pub fn renderInputBoxPrompt(a: Allocator, width_in: usize, prompt: []const u8, text: []const u8, cursor_byte: usize, hint: []const u8, theme: render.Theme, state: ComposerState) !InputFrame {
    const w = @max(width_in, 20);
    const border = composerBorderStyle(state);
    const dim = render.Style{ .fg = .{ .role = .dim } };
    const fitted_prompt = try render.truncateCells(a, prompt, @max(w -| 9, 1), true);
    defer a.free(fitted_prompt);
    const prompt_w = render.displayWidth(fitted_prompt);
    const inner = @max(w - 5 - prompt_w, 4);
    var lines: std.ArrayList([]u8) = .empty;
    errdefer {
        for (lines.items) |l| a.free(l);
        lines.deinit(a);
    }

    var top_plain: std.ArrayList(u8) = .empty;
    defer top_plain.deinit(a);
    try top_plain.appendSlice(a, " ╭");
    try appendRepeated(a, &top_plain, "─", w - 3);
    try top_plain.appendSlice(a, "╮");
    var top: std.ArrayList(u8) = .empty;
    defer top.deinit(a);
    try render.appendStyled(a, &top, top_plain.items, border, theme);
    try lines.append(a, try top.toOwnedSlice(a));

    var ed = LineEditor{};
    defer ed.deinit(a);
    const bounded = text[0..@min(text.len, MAX_INPUT_BYTES)];
    try ed.set(a, bounded);
    ed.cursor = @min(cursor_byte, ed.text.items.len);
    const layout = try ed.layout(a, inner);
    defer a.free(layout.rows);
    const first_row = if (layout.cursor_row >= INPUT_ROWS) layout.cursor_row + 1 - INPUT_ROWS else 0;
    const last_row = @min(first_row + INPUT_ROWS, layout.rows.len);

    for (layout.rows[first_row..last_row], 0..) |r, shown_i| {
        const absolute = first_row + shown_i;
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(a);
        try render.appendStyled(a, &row, " │ ", border, theme);
        if (absolute == 0) {
            try row.appendSlice(a, fitted_prompt);
        } else {
            try appendRepeated(a, &row, " ", prompt_w);
        }
        if (bounded.len == 0 and absolute == 0) {
            const clean_hint = try render.sanitize(a, hint[0..@min(hint.len, 4096)], 4096);
            defer a.free(clean_hint);
            const fitted = try render.truncateCells(a, clean_hint, inner, false);
            defer a.free(fitted);
            try render.appendStyled(a, &row, fitted, dim, theme);
            const hw = render.displayWidth(fitted);
            if (hw < inner) try appendRepeated(a, &row, " ", inner - hw);
        } else {
            const slice = ed.text.items[r.start..r.end];
            const fitted = try render.truncateCells(a, slice, inner, false);
            defer a.free(fitted);
            try render.appendStyled(a, &row, fitted, .{}, theme);
            const used = render.displayWidth(fitted);
            if (used < inner) try appendRepeated(a, &row, " ", inner - used);
        }
        try render.appendStyled(a, &row, " │", border, theme);
        try lines.append(a, try row.toOwnedSlice(a));
    }

    var bottom_plain: std.ArrayList(u8) = .empty;
    defer bottom_plain.deinit(a);
    try bottom_plain.appendSlice(a, " ╰");
    try appendRepeated(a, &bottom_plain, "─", w - 3);
    try bottom_plain.appendSlice(a, "╯");
    var bottom: std.ArrayList(u8) = .empty;
    defer bottom.deinit(a);
    try render.appendStyled(a, &bottom, bottom_plain.items, border, theme);
    try lines.append(a, try bottom.toOwnedSlice(a));

    const cursor_row = 1 + (layout.cursor_row - first_row);
    const cursor_col = 3 + prompt_w + layout.cursor_col;
    return .{ .lines = try lines.toOwnedSlice(a), .cursor_row = cursor_row, .cursor_col = cursor_col };
}
pub fn renderInputBox(a: Allocator, width_in: usize, text: []const u8, cursor_byte: usize, hint: []const u8, theme: render.Theme, state: ComposerState) !InputFrame {
    return renderInputBoxPrompt(a, width_in, "› ", text, cursor_byte, hint, theme, state);
}

/// One dim model · effort footer line, truncated to `width_in` cells.
pub fn renderFooterLine(a: Allocator, width_in: usize, model: []const u8, effort: []const u8, theme: render.Theme) ![]u8 {
    const w = @max(width_in, 20);
    const model_text = if (model.len > 0) model else "?";
    const effort_text = if (effort.len > 0) effort else "None";
    const raw = try std.fmt.allocPrint(a, "  {s} · {s}", .{ model_text, effort_text });
    defer a.free(raw);
    const fitted = try render.truncateCells(a, raw, w, true);
    defer a.free(fitted);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try render.appendStyled(a, &out, fitted, .{ .fg = .{ .role = .dim } }, theme);
    return out.toOwnedSlice(a);
}

/// What the status bar under the input shows: model and effort on the left, context use and
/// cost on the right (reference `App::footer`).
pub const StatusInfo = struct {
    model: []const u8 = "",
    effort: []const u8 = "",
    /// Active workspace root shown as a compact dim segment in the footer. Sourced from the
    /// session config (not a child shell's cwd), so it stays put across `cd`/sub-shell tools.
    workspace: []const u8 = "",
    /// Share of the context window in use (0..1); null hides the context bar and percentage.
    context_level: ?f64 = null,
    /// Session cost once known and at least $0.01; null hides it.
    cost_usd: ?f64 = null,
    /// ChatGPT login cost is an API-price estimate (rendered `≈$0.12`).
    cost_approx: bool = false,
    /// Short hint or flash message after the model label (`? for shortcuts`, `Cleared · ↑ brings it back`).
    hint: []const u8 = "",
    /// Flash messages use the accent colour instead of dim.
    hint_accent: bool = false,
};

const STATUS_BAR_CELLS: usize = 16;

fn statusPercent(level: f64) usize {
    const clamped = @min(@max(level, 0.0), 1.0);
    return @intFromFloat(@round(clamped * 100.0));
}

fn decimalDigits(n: usize) usize {
    if (n >= 100) return 3;
    if (n >= 10) return 2;
    return 1;
}

fn lerpChannel(from: f64, to: f64, t: f64) u8 {
    return @intFromFloat(@round(from + (to - from) * t));
}

/// The accent at `t` along reference blue-to-violet run (dark and light backgrounds).
fn statusGradient(t_in: f64, dark: bool) render.Color {
    const from: [3]f64 = if (dark) .{ 0x6e, 0x8b, 0xff } else .{ 0x4e, 0x6e, 0xf2 };
    const to: [3]f64 = if (dark) .{ 0x84, 0x66, 0xff } else .{ 0x7b, 0x5c, 0xff };
    const t = @min(@max(t_in, 0.0), 1.0);
    return .{ .rgb = .{
        .r = lerpChannel(from[0], to[0], t),
        .g = lerpChannel(from[1], to[1], t),
        .b = lerpChannel(from[2], to[2], t),
    } };
}

/// reference `context_bar`: filled cells run along the accent gradient (at least one from 0.5%),
/// the remainder is faint.
fn appendStatusBar(a: Allocator, out: *std.ArrayList(u8), level_in: f64, cells: usize, theme: render.Theme) !void {
    const level = @min(@max(level_in, 0.0), 1.0);
    const rounded: usize = @intFromFloat(@round(level * @as(f64, @floatFromInt(cells))));
    const filled: usize = if (level >= 0.005) @max(@min(rounded, cells), 1) else 0;
    for (0..cells) |i| {
        if (i < filled) {
            const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(@max(cells, 2)));
            try render.appendStyled(a, out, "━", .{ .fg = statusGradient(t, theme.dark) }, theme);
        } else {
            try render.appendStyled(a, out, "─", .{ .fg = .{ .role = .faint } }, theme);
        }
    }
}

fn statusCostText(buf: []u8, cost_usd: f64, approx: bool) ![]const u8 {
    return if (approx)
        std.fmt.bufPrint(buf, "≈${d:.2}", .{cost_usd})
    else
        std.fmt.bufPrint(buf, "${d:.2}", .{cost_usd});
}

const WORKSPACE_MAX_CELLS: usize = 40;

/// Fits a workspace path for the footer; shared with the startup header renderer.
pub fn fitWorkspacePath(a: Allocator, path_in: []const u8, max_cells: usize) ![]u8 {
    return render.fitPath(a, path_in, max_cells);
}

/// Full-width reference-style status bar: `  model · effort` left (plus a compact dim workspace path
/// when available), context bar + percentage and cost right, degrading like reference (16-cell bar →
/// 8 → percentage only → drop cost) before falling back to a truncated left label. The workspace
/// path is abbreviated from the front (`…/repo`) rather than dropped, and stays above hints.
pub fn renderStatusBar(a: Allocator, width_in: usize, status: StatusInfo, theme: render.Theme) ![]u8 {
    const w = @max(width_in, 20);
    const model_clean = try render.oneLine(a, if (status.model.len > 0) status.model else "?", 4096);
    defer a.free(model_clean);
    const effort_clean = try render.oneLine(a, if (status.effort.len > 0) status.effort else "None", 4096);
    defer a.free(effort_clean);
    const base = try std.fmt.allocPrint(a, "  {s} · {s}", .{ model_clean, effort_clean });
    defer a.free(base);
    const hint_clean = try render.oneLine(a, status.hint[0..@min(status.hint.len, 512)], 512);
    defer a.free(hint_clean);
    const with_hint: ?[]u8 = if (hint_clean.len > 0)
        try std.fmt.allocPrint(a, "{s}   {s}", .{ base, hint_clean })
    else
        null;
    defer if (with_hint) |h| a.free(h);
    const workspace_clean = if (status.workspace.len > 0)
        try render.oneLine(a, status.workspace[0..@min(status.workspace.len, 4096)], 4096)
    else
        try a.dupe(u8, "");
    defer a.free(workspace_clean);
    const has_workspace = workspace_clean.len > 0;
    const ws_gap = "  ";
    const ws_gap_w = render.displayWidth(ws_gap);
    const left_plain_w = render.displayWidth(base);
    const hint_w = render.displayWidth(hint_clean);
    const hint_style = if (status.hint_accent) render.Style{ .fg = .{ .role = .accent } } else render.Style{ .fg = .{ .role = .dim } };
    const dim_style = render.Style{ .fg = .{ .role = .dim } };

    const Choice = struct { bar: usize, with_cost: bool, with_hint: bool };
    const choices = [_]Choice{
        .{ .bar = STATUS_BAR_CELLS, .with_cost = true, .with_hint = true },
        .{ .bar = 8, .with_cost = true, .with_hint = true },
        .{ .bar = 0, .with_cost = true, .with_hint = true },
        .{ .bar = 0, .with_cost = false, .with_hint = true },
        .{ .bar = 0, .with_cost = false, .with_hint = false },
    };

    var cost_buf: [64]u8 = undefined;
    const show_cost = status.cost_usd != null;
    const cost_text: []const u8 = if (status.cost_usd) |cost|
        try statusCostText(&cost_buf, cost, status.cost_approx)
    else
        "";
    const cost_w = render.displayWidth(cost_text);

    for (choices) |choice| {
        if (choice.bar > 0 and status.context_level == null) continue;
        const show_hint_choice = choice.with_hint and with_hint != null;
        var right_w: usize = 0;
        if (status.context_level) |level| {
            const pct = statusPercent(level);
            if (choice.bar > 0) {
                right_w += 8 + choice.bar + 5;
            } else {
                right_w += decimalDigits(pct) + 9;
            }
        }
        if (choice.with_cost and show_cost) {
            if (right_w > 0) right_w += 3;
            right_w += cost_w;
        }
        right_w += 1;

        var left_buf: std.ArrayList(u8) = .empty;
        defer left_buf.deinit(a);
        var left_w: usize = 0;
        if (has_workspace) {
            if (right_w >= w) continue;
            const available_left = w - right_w - 1;
            if (available_left < left_plain_w + ws_gap_w + 3) continue;
            const budget = @min(WORKSPACE_MAX_CELLS, available_left - left_plain_w - ws_gap_w);
            const ws_path = try fitWorkspacePath(a, workspace_clean, budget);
            defer a.free(ws_path);
            const ws_w = render.displayWidth(ws_path);
            if (ws_w == 0) continue;
            const base_left_w = left_plain_w + ws_gap_w + ws_w;
            const hint_room = available_left -| base_left_w -| 3;
            var shown_hint: ?[]const u8 = null;
            var owned_hint: ?[]u8 = null;
            defer if (owned_hint) |h| a.free(h);
            if (show_hint_choice and hint_room > 0) {
                if (hint_w <= hint_room) {
                    shown_hint = hint_clean;
                } else if (hint_room >= 2) {
                    const fitted_hint = try render.truncateCells(a, hint_clean, hint_room, true);
                    owned_hint = fitted_hint;
                    shown_hint = fitted_hint;
                }
            }
            left_w = if (shown_hint) |h| base_left_w + 3 + render.displayWidth(h) else base_left_w;
            if (left_w + right_w + 1 > w) continue;
            try render.appendStyled(a, &left_buf, base, dim_style, theme);
            try render.appendStyled(a, &left_buf, ws_gap, dim_style, theme);
            try render.appendStyled(a, &left_buf, ws_path, dim_style, theme);
            if (shown_hint) |hint| {
                try render.appendStyled(a, &left_buf, "   ", dim_style, theme);
                try render.appendStyled(a, &left_buf, hint, hint_style, theme);
            }
        } else {
            const hint_room = if (choice.with_hint and right_w < w) (w - right_w - 1) -| left_plain_w -| 3 else 0;
            var shown_hint: ?[]const u8 = null;
            var owned_hint: ?[]u8 = null;
            defer if (owned_hint) |h| a.free(h);
            if (show_hint_choice and hint_room > 0) {
                if (hint_w <= hint_room) {
                    shown_hint = hint_clean;
                } else if (hint_room >= 2) {
                    const fitted_hint = try render.truncateCells(a, hint_clean, hint_room, true);
                    owned_hint = fitted_hint;
                    shown_hint = fitted_hint;
                }
            }
            left_w = if (shown_hint) |h| left_plain_w + 3 + render.displayWidth(h) else left_plain_w;
            if (left_w + right_w + 1 > w) continue;
            if (shown_hint) |hint| {
                try render.appendStyled(a, &left_buf, base, dim_style, theme);
                try render.appendStyled(a, &left_buf, "   ", dim_style, theme);
                try render.appendStyled(a, &left_buf, hint, hint_style, theme);
            } else {
                try render.appendStyled(a, &left_buf, base, dim_style, theme);
            }
        }
        const used = left_w + right_w;

        var right: std.ArrayList(u8) = .empty;
        defer right.deinit(a);
        if (status.context_level) |level| {
            const pct = statusPercent(level);
            if (choice.bar > 0) {
                try render.appendStyled(a, &right, "context ", dim_style, theme);
                try appendStatusBar(a, &right, level, choice.bar, theme);
                var pct_buf: [32]u8 = undefined;
                const pct_text = try std.fmt.bufPrint(&pct_buf, " {d:>3}%", .{pct});
                try render.appendStyled(a, &right, pct_text, dim_style, theme);
            } else {
                var pct_buf: [48]u8 = undefined;
                const pct_text = try std.fmt.bufPrint(&pct_buf, "{d}% context", .{pct});
                try render.appendStyled(a, &right, pct_text, dim_style, theme);
            }
        }
        if (choice.with_cost and show_cost) {
            if (right.items.len > 0) try render.appendStyled(a, &right, "   ", dim_style, theme);
            try render.appendStyled(a, &right, cost_text, dim_style, theme);
        }
        try right.append(a, ' ');
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        try out.appendSlice(a, left_buf.items);
        for (0..w - used) |_| try out.append(a, ' ');
        try out.appendSlice(a, right.items);
        return out.toOwnedSlice(a);
    }

    if (has_workspace) {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        const ws_budget = w -| left_plain_w -| ws_gap_w;
        if (ws_budget >= 3) {
            const ws_path = try fitWorkspacePath(a, workspace_clean, @min(WORKSPACE_MAX_CELLS, ws_budget));
            defer a.free(ws_path);
            if (left_plain_w + ws_gap_w + render.displayWidth(ws_path) <= w) {
                try render.appendStyled(a, &out, base, dim_style, theme);
                try render.appendStyled(a, &out, ws_gap, dim_style, theme);
                try render.appendStyled(a, &out, ws_path, dim_style, theme);
                return out.toOwnedSlice(a);
            }
        }
        // At very narrow widths keep the project scope visible rather than only the model name.
        const ws_path = try fitWorkspacePath(a, workspace_clean, w -| 2);
        defer a.free(ws_path);
        try render.appendStyled(a, &out, "  ", dim_style, theme);
        try render.appendStyled(a, &out, ws_path, dim_style, theme);
        return out.toOwnedSlice(a);
    }

    const fitted = try render.truncateCells(a, base, w, true);
    defer a.free(fitted);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try render.appendStyled(a, &out, fitted, dim_style, theme);
    return out.toOwnedSlice(a);
}
/// reference `help_lines`: the shortcut table below the input, in up to three columns.
pub fn renderHelpLines(a: Allocator, width_in: usize, rows_in: usize, theme: render.Theme) ![][]u8 {
    const width = @max(width_in, 20);
    const max_rows = @max(rows_in, 2);
    var key_w: usize = 0;
    var what_w: usize = 0;
    for (SHORTCUTS) |pair| {
        key_w = @max(key_w, render.displayWidth(pair[0]));
        what_w = @max(what_w, render.displayWidth(pair[1]));
    }
    key_w += 1;
    what_w += 1;
    const cols_raw = (width -| 1) / (2 + key_w + what_w);
    const cols = @min(@max(cols_raw, 1), 3);
    const per = (SHORTCUTS.len + cols - 1) / cols;
    const accent_style = render.Style{ .fg = .{ .role = .accent } };
    const dim_style = render.Style{ .fg = .{ .role = .dim } };
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |line| a.free(line);
        out.deinit(a);
    }
    for (0..@min(per, max_rows)) |r| {
        var line: std.ArrayList(u8) = .empty;
        errdefer line.deinit(a);
        for (0..cols) |col| {
            const idx = col * per + r;
            if (idx >= SHORTCUTS.len) break;
            const pair = SHORTCUTS[idx];
            try render.appendStyled(a, &line, "  ", .{}, theme);
            const key_clean = try render.oneLine(a, pair[0], 128);
            defer a.free(key_clean);
            const key_fit = try render.truncateCells(a, key_clean, key_w, false);
            defer a.free(key_fit);
            try render.appendStyled(a, &line, key_fit, accent_style, theme);
            const kw = render.displayWidth(key_fit);
            if (kw < key_w) try appendRepeated(a, &line, " ", key_w - kw);
            const desc_clean = try render.oneLine(a, pair[1], 256);
            defer a.free(desc_clean);
            const desc_fit = try render.truncateCells(a, desc_clean, what_w, false);
            defer a.free(desc_fit);
            try render.appendStyled(a, &line, desc_fit, dim_style, theme);
            const dw = render.displayWidth(desc_fit);
            if (dw < what_w) try appendRepeated(a, &line, " ", what_w - dw);
        }
        try out.append(a, try line.toOwnedSlice(a));
    }
    return out.toOwnedSlice(a);
}

/// The floating `/` command menu rows (scroll window, selection and description truncation).
pub fn renderMenuLines(a: Allocator, menu: *const Menu, width_in: usize, theme: render.Theme) ![][]u8 {
    const width = @max(width_in, 20);
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |line| a.free(line);
        out.deinit(a);
    }
    if (!menu.visible()) return out.toOwnedSlice(a);
    const len = menu.len;
    if (menu.kind == .mention) {
        const start = if (len > MENU_ROWS) blk: {
            const half = MENU_ROWS / 2;
            const raw_start = if (menu.at > half) menu.at - half else 0;
            break :blk @min(raw_start, len - MENU_ROWS);
        } else 0;
        const end = @min(start + MENU_ROWS, len);
        var label_w: usize = 0;
        for (menu.mentions[0..len]) |m| {
            const clean = try render.oneLine(a, m.path, 4096);
            defer a.free(clean);
            label_w = @max(label_w, visibleWidth(clean));
        }
        label_w = @min(label_w + 3, @min(40, width - 4));
        const accent_style = render.Style{ .fg = .{ .role = .accent } };
        const selected_style = render.Style{ .fg = .{ .role = .accent }, .bold = true };
        const dim_style = render.Style{ .fg = .{ .role = .dim } };
        const faint_style = render.Style{ .fg = .{ .role = .faint } };
        var row = start;
        while (row < end) : (row += 1) {
            const m = menu.mentions[row];
            const selected = row == menu.at;
            var line: std.ArrayList(u8) = .empty;
            errdefer line.deinit(a);
            try render.appendStyled(a, &line, if (selected) " ❯ " else "   ", if (selected) accent_style else .{}, theme);
            const clean = try render.oneLine(a, m.path, 4096);
            defer a.free(clean);
            const fitted = try render.truncateCells(a, clean, label_w -| 1, true);
            defer a.free(fitted);
            try render.appendStyled(a, &line, fitted, if (selected) selected_style else .{}, theme);
            const path_cols = visibleWidth(fitted);
            const pad_w = if (label_w > path_cols + 1) label_w - path_cols else 1;
            try appendRepeated(a, &line, " ", pad_w);
            const used_cols = 3 + path_cols + pad_w;
            if (m.is_dir and width > label_w + 16) {
                const desc_cap = @min(width -| used_cols -| 1, 240);
                const desc = try render.truncateCells(a, "folder", desc_cap, false);
                defer a.free(desc);
                try render.appendStyled(a, &line, desc, dim_style, theme);
            }
            try out.append(a, try line.toOwnedSlice(a));
        }
        if (len > MENU_ROWS) {
            var tmp: [96]u8 = undefined;
            const raw = std.fmt.bufPrint(&tmp, "   {d} of {d} · ↑↓ for more", .{ menu.at + 1, len }) catch "";
            const fitted = try render.truncateCells(a, raw, width, false);
            defer a.free(fitted);
            var line: std.ArrayList(u8) = .empty;
            errdefer line.deinit(a);
            try render.appendStyled(a, &line, fitted, faint_style, theme);
            try out.append(a, try line.toOwnedSlice(a));
        }
        return out.toOwnedSlice(a);
    }
    const start = if (len > MENU_ROWS) blk: {
        const half = MENU_ROWS / 2;
        const raw_start = if (menu.at > half) menu.at - half else 0;
        break :blk @min(raw_start, len - MENU_ROWS);
    } else 0;
    const end = @min(start + MENU_ROWS, len);
    var label_w: usize = 0;
    for (menu.matches[0..len]) |idx| label_w = @max(label_w, visibleWidth(COMMANDS[idx].name));
    label_w = @min(label_w + 3, @min(40, width - 4));
    const accent_style = render.Style{ .fg = .{ .role = .accent } };
    const selected_style = render.Style{ .fg = .{ .role = .accent }, .bold = true };
    const dim_style = render.Style{ .fg = .{ .role = .dim } };
    const faint_style = render.Style{ .fg = .{ .role = .faint } };
    var row = start;
    while (row < end) : (row += 1) {
        const cmd = COMMANDS[menu.matches[row]];
        const selected = row == menu.at;
        var line: std.ArrayList(u8) = .empty;
        errdefer line.deinit(a);
        try render.appendStyled(a, &line, if (selected) " ❯ " else "   ", if (selected) accent_style else .{}, theme);
        try render.appendStyled(a, &line, cmd.name, if (selected) selected_style else .{}, theme);
        const cmd_cols = visibleWidth(cmd.name);
        const pad_w = if (label_w > cmd_cols + 1) label_w - cmd_cols else 1;
        try appendRepeated(a, &line, " ", pad_w);
        const used_cols = 3 + cmd_cols + pad_w;
        if (used_cols + 12 < width) {
            const desc_cap = @min(width -| used_cols -| 1, 240);
            const desc = try render.truncateCells(a, cmd.description, desc_cap, false);
            defer a.free(desc);
            try render.appendStyled(a, &line, desc, dim_style, theme);
        }
        try out.append(a, try line.toOwnedSlice(a));
    }
    if (len > MENU_ROWS) {
        var tmp: [96]u8 = undefined;
        const raw = std.fmt.bufPrint(&tmp, "   {d} of {d} · ↑↓ for more", .{ menu.at + 1, len }) catch "";
        const fitted = try render.truncateCells(a, raw, width, false);
        defer a.free(fitted);
        var line: std.ArrayList(u8) = .empty;
        errdefer line.deinit(a);
        try render.appendStyled(a, &line, fitted, faint_style, theme);
        try out.append(a, try line.toOwnedSlice(a));
    }
    return out.toOwnedSlice(a);
}

fn stdoutWrite(io: Io, bytes: []const u8) void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

var resize_pending = std.atomic.Value(bool).init(false);
var resize_handler_installed = std.atomic.Value(bool).init(false);

fn onWinch(_: std.posix.SIG) callconv(.c) void {
    resize_pending.store(true, .release);
}

/// Arms SIGWINCH delivery for resize-aware repaints (raw-mode TUI entry).
fn ensureResizeHandler() void {
    if (resize_handler_installed.swap(true, .acq_rel)) return;
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = onWinch },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(std.posix.SIG.WINCH, &act, null);
}

/// True once after the terminal reports a size change via SIGWINCH.
pub fn takeResized() bool {
    return resize_pending.swap(false, .acq_rel);
}

pub fn isTty() bool {
    return c.isatty(0) == 1 and c.isatty(1) == 1;
}

pub fn terminalWidth() usize {
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    if (c.ioctl(1, @intCast(c.T.IOCGWINSZ), &ws) == 0 and ws.col > 0) return @intCast(ws.col);
    if (env.get("COLUMNS")) |cols| {
        if (std.fmt.parseInt(usize, cols, 10)) |n| {
            if (n > 0) return n;
        } else |_| {}
    }
    return 80;
}

pub const RawMode = struct {
    saved: std.posix.termios,

    pub fn enter() !RawMode {
        const saved = try std.posix.tcgetattr(0);
        var raw = saved;
        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;
        raw.cc[@intFromEnum(c.V.MIN)] = 1;
        raw.cc[@intFromEnum(c.V.TIME)] = 0;
        try std.posix.tcsetattr(0, .NOW, raw);
        ensureResizeHandler();
        return .{ .saved = saved };
    }

    pub fn leave(self: *const RawMode) void {
        std.posix.tcsetattr(0, .NOW, self.saved) catch {};
    }
};

const LoadedHistoryEntry = struct { text: []u8, here: bool };

/// Prompt history. `init` keeps it in memory only; `initPersistent` loads and appends
/// `$FREEHAND_HOME/history` in FreeHand's format (a `# time · folder` line, then each message
/// line after a `+`), with the current folder's entries last so Up reaches them first.
pub const History = struct {
    a: Allocator,
    entries: std.ArrayList([]u8) = .empty,
    io: ?Io = null,
    path: ?[]u8 = null,
    cwd: ?[]u8 = null,

    pub fn init(a: Allocator) History {
        return .{ .a = a };
    }

    /// Loads the shared history file under the zhand/FreeHand home for `cwd`.
    pub fn initPersistent(io: Io, a: Allocator, cwd: []const u8) !History {
        const home = try env.freehandHome(a);
        defer a.free(home);
        const path = try std.fs.path.join(a, &.{ home, "history" });
        defer a.free(path);
        return initPersistentAt(io, a, path, cwd);
    }

    /// Loads a specific history file, for tests and callers that already know its path.
    pub fn initPersistentAt(io: Io, a: Allocator, path_in: []const u8, cwd_in: []const u8) !History {
        const path = try a.dupe(u8, path_in);
        const cwd = a.dupe(u8, cwd_in) catch |e| {
            a.free(path);
            return e;
        };
        var h = History{ .a = a, .io = io, .path = path, .cwd = cwd };
        errdefer h.deinit();
        try h.load();
        return h;
    }

    pub fn deinit(self: *History) void {
        for (self.entries.items) |e| self.a.free(e);
        self.entries.deinit(self.a);
        if (self.path) |p| self.a.free(p);
        if (self.cwd) |dir| self.a.free(dir);
        self.path = null;
        self.cwd = null;
    }

    /// Reads the file into memory, putting this folder's entries after all others.
    pub fn load(self: *History) !void {
        const io = self.io orelse return;
        const path = self.path orelse return;
        const cwd = self.cwd orelse return;
        for (self.entries.items) |e| self.a.free(e);
        self.entries.clearRetainingCapacity();
        const raw = fsutil.readFileNoLimit(io, self.a, path) orelse return;
        defer self.a.free(raw);

        var parsed: std.ArrayList(LoadedHistoryEntry) = .empty;
        defer {
            for (parsed.items) |e| if (e.text.len > 0) self.a.free(e.text);
            parsed.deinit(self.a);
        }
        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(self.a);
        var at_here = false;
        var it = std.mem.splitScalar(u8, raw, '\n');
        while (it.next()) |line| {
            if (line.len > 0 and line[0] == '+') {
                try lines.append(self.a, line[1..]);
                continue;
            }
            try flushLoadedEntry(self.a, &parsed, &lines, at_here);
            if (std.mem.startsWith(u8, line, "# ")) {
                const header = line[2..];
                at_here = false;
                if (std.mem.indexOf(u8, header, " · ")) |sep| {
                    const folder = std.mem.trim(u8, header[sep + " · ".len ..], " \t\r\n");
                    at_here = std.mem.eql(u8, folder, cwd);
                }
            }
        }
        try flushLoadedEntry(self.a, &parsed, &lines, at_here);

        const total = parsed.items.len;
        var skip = if (total > MAX_HISTORY) total - MAX_HISTORY else 0;
        for ([_]bool{ false, true }) |want_here| {
            for (parsed.items) |*e| {
                if (e.here != want_here) continue;
                if (skip > 0) {
                    skip -= 1;
                    self.a.free(e.text);
                    e.text = "";
                    continue;
                }
                try self.entries.append(self.a, e.text);
                e.text = "";
            }
        }
    }

    fn flushLoadedEntry(a: Allocator, parsed: *std.ArrayList(LoadedHistoryEntry), lines: *std.ArrayList([]const u8), at_here: bool) !void {
        if (lines.items.len == 0) return;
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(a);
        for (lines.items, 0..) |line, i| {
            if (i > 0) try buf.append(a, '\n');
            try buf.appendSlice(a, line);
        }
        const text = try buf.toOwnedSlice(a);
        errdefer a.free(text);
        try parsed.append(a, .{ .text = text, .here = at_here });
        lines.clearRetainingCapacity();
    }

    pub fn len(self: *const History) usize {
        return self.entries.items.len;
    }

    pub fn entry(self: *const History, index: usize) []const u8 {
        return self.entries.items[index];
    }

    /// Keeps a draft recallable in this process without writing it to the shared file.
    pub fn remember(self: *History, text_in: []const u8) !void {
        const text = std.mem.trim(u8, text_in, " \t\r\n");
        if (text.len == 0) return;
        const bounded = text[0..@min(text.len, MAX_INPUT_BYTES)];
        if (self.entries.items.len > 0) {
            const last = self.entries.items[self.entries.items.len - 1];
            if (std.mem.eql(u8, last, bounded)) return;
        }
        if (self.entries.items.len >= MAX_HISTORY) {
            const oldest = self.entries.orderedRemove(0);
            self.a.free(oldest);
        }
        try self.entries.append(self.a, try self.a.dupe(u8, bounded));
    }

    /// Remembers a sent prompt and appends it to the shared history file.
    pub fn add(self: *History, text_in: []const u8) !void {
        const text = std.mem.trim(u8, text_in, " \t\r\n");
        if (text.len == 0) return;
        try self.remember(text_in);
        self.store(text_in);
    }

    /// Appends one entry to the shared history file in FreeHand format.
    pub fn store(self: *const History, text: []const u8) void {
        const io = self.io orelse return;
        const path = self.path orelse return;
        const cwd = self.cwd orelse return;
        const t = core.now();
        const lt = core.localTime(t);
        const frac = t - @floor(t);
        const micros: u32 = @intFromFloat(@min(@max(frac, 0.0), 0.999999) * 1_000_000.0);
        var stamp_buf: [64]u8 = undefined;
        const stamp = std.fmt.bufPrint(&stamp_buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>6}", .{
            @as(u32, @intCast(@max(lt.year, 0))), lt.month, lt.day, lt.hour, lt.minute, lt.second, micros,
        }) catch return;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.a);
        buf.appendSlice(self.a, "\n# ") catch return;
        buf.appendSlice(self.a, stamp) catch return;
        buf.appendSlice(self.a, " · ") catch return;
        buf.appendSlice(self.a, cwd) catch return;
        buf.append(self.a, '\n') catch return;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            buf.append(self.a, '+') catch return;
            buf.appendSlice(self.a, line) catch return;
            buf.append(self.a, '\n') catch return;
        }
        fsutil.appendBytes(io, self.a, path, buf.items);
    }

    /// Finds the newest history entry strictly before `before` containing `query`
    /// (case-insensitive ASCII). An empty query matches the immediately preceding entry.
    pub fn searchReverse(self: *const History, query: []const u8, before: usize) ?usize {
        var i = @min(before, self.entries.items.len);
        while (i > 0) {
            i -= 1;
            if (query.len == 0 or containsIgnoreCase(self.entries.items[i], query)) return i;
        }
        return null;
    }
};

/// Latest reasoning block shown above the idle composer while Ctrl-O has it expanded.
pub const ThoughtView = struct {
    title: []const u8 = "",
    body: []const u8 = "",
    finished: bool = true,
};

const DrawState = struct {
    screen: Screen = .{},
    theme: render.Theme = .{},
    status: StatusInfo = .{},
    thought: ?ThoughtView = null,
    help: bool = false,
    /// Terminal window focus, from CSI ? 1004 reports; the composer border dims when false.
    focused: bool = true,
    flash: std.ArrayList(u8) = .empty,
    flash_until: f64 = 0,
    last_escape: f64 = 0,
    last_ctrl_c: f64 = 0,
    last_ctrl_d: f64 = 0,

    fn deinit(self: *DrawState, a: Allocator) void {
        self.flash.deinit(a);
    }

    fn setFlash(self: *DrawState, a: Allocator, text: []const u8, secs: f64) void {
        self.flash.clearRetainingCapacity();
        self.flash.appendSlice(a, text[0..@min(text.len, 512)]) catch {};
        self.flash_until = core.now() + secs;
    }

    fn activeFlash(self: *const DrawState) ?[]const u8 {
        if (self.flash.items.len > 0 and core.now() < self.flash_until) return self.flash.items;
        return null;
    }
};

const HistoryPicker = struct {
    active: bool = false,
    rows: [MAX_HISTORY]usize = undefined,
    rows_len: usize = 0,
    filter: std.ArrayList(u8) = .empty,
    at: usize = 0,

    fn deinit(self: *HistoryPicker, a: Allocator) void {
        self.filter.deinit(a);
    }

    fn open(self: *HistoryPicker, history: *const History) bool {
        self.rows_len = 0;
        self.filter.clearRetainingCapacity();
        self.at = 0;
        var i = history.len();
        while (i > 0) {
            i -= 1;
            const entry = history.entry(i);
            var duplicate = false;
            for (self.rows[0..self.rows_len]) |old| {
                if (std.mem.eql(u8, history.entry(old), entry)) {
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate and self.rows_len < MAX_HISTORY) {
                self.rows[self.rows_len] = i;
                self.rows_len += 1;
            }
        }
        self.active = self.rows_len > 0;
        if (self.active) self.at = self.rows[0];
        return self.active;
    }

    fn close(self: *HistoryPicker) void {
        self.active = false;
        self.rows_len = 0;
        self.filter.clearRetainingCapacity();
        self.at = 0;
    }

    fn shownRows(self: *const HistoryPicker, history: *const History, out: *[MAX_HISTORY]usize) usize {
        if (self.filter.items.len == 0) {
            @memcpy(out[0..self.rows_len], self.rows[0..self.rows_len]);
            return self.rows_len;
        }
        var n: usize = 0;
        for (self.rows[0..self.rows_len]) |row_idx| {
            if (containsIgnoreCase(history.entry(row_idx), self.filter.items)) {
                out[n] = row_idx;
                n += 1;
            }
        }
        return n;
    }

    fn hasSelection(self: *const HistoryPicker, history: *const History) bool {
        var shown: [MAX_HISTORY]usize = undefined;
        const n = self.shownRows(history, &shown);
        for (shown[0..n]) |row_idx| {
            if (row_idx == self.at) return true;
        }
        return false;
    }

    fn ensureAt(self: *HistoryPicker, history: *const History) void {
        if (self.hasSelection(history)) return;
        var shown: [MAX_HISTORY]usize = undefined;
        const n = self.shownRows(history, &shown);
        if (n > 0) self.at = shown[0];
    }

    fn selected(self: *const HistoryPicker, history: *const History) ?[]const u8 {
        var shown: [MAX_HISTORY]usize = undefined;
        const n = self.shownRows(history, &shown);
        for (shown[0..n]) |hist_idx| {
            if (hist_idx == self.at) return history.entry(hist_idx);
        }
        return null;
    }

    fn move(self: *HistoryPicker, history: *const History, delta: isize) void {
        var shown: [MAX_HISTORY]usize = undefined;
        const n = self.shownRows(history, &shown);
        if (n == 0) return;
        var pos: usize = 0;
        for (shown[0..n], 0..) |row_idx, i| {
            if (row_idx == self.at) {
                pos = i;
                break;
            }
        }
        const next: usize = if (delta < 0)
            (if (pos == 0) n - 1 else pos - 1)
        else
            (pos + 1) % n;
        self.at = shown[next];
    }
};

fn renderHistoryPickerLines(ar: Allocator, picker: *const HistoryPicker, history: *const History, width_in: usize, height_in: usize, theme: render.Theme) ![]const []const u8 {
    const width = @max(width_in, 20);
    const height = @max(height_in, 6);
    const accent = render.Style{ .fg = .{ .role = .accent } };
    const accent_bold = render.Style{ .fg = .{ .role = .accent }, .bold = true };
    const dim = render.Style{ .fg = .{ .role = .dim } };
    const faint = render.Style{ .fg = .{ .role = .faint } };
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(ar);

    var title_line: std.ArrayList(u8) = .empty;
    try render.appendStyled(ar, &title_line, "  ", .{}, theme);
    const title = try render.oneLine(ar, "Search what you sent", width -| 2);
    defer ar.free(title);
    try render.appendStyled(ar, &title_line, title, .{ .bold = true }, theme);
    try out.append(ar, try title_line.toOwnedSlice(ar));

    var subtitle_line: std.ArrayList(u8) = .empty;
    try render.appendStyled(ar, &subtitle_line, "  ", .{}, theme);
    const subtitle = try render.oneLine(ar, "Type to filter · Enter puts it in the input", width -| 2);
    defer ar.free(subtitle);
    try render.appendStyled(ar, &subtitle_line, subtitle, dim, theme);
    try out.append(ar, try subtitle_line.toOwnedSlice(ar));
    try out.append(ar, "");

    var shown: [MAX_HISTORY]usize = undefined;
    const n = picker.shownRows(history, &shown);
    var pos: usize = 0;
    for (shown[0..n], 0..) |row_idx, i| {
        if (row_idx == picker.at) {
            pos = i;
            break;
        }
    }
    const max_rows = @min(@max(height -| 9, 3), 12);
    const start = if (n > max_rows) @min(if (pos > max_rows / 2) pos - max_rows / 2 else 0, n - max_rows) else 0;
    const end = @min(start + max_rows, n);
    const label_w = @min(@max(width -| 8, 8), 44);
    for (shown[start..end]) |hist_idx| {
        const entry = history.entry(hist_idx);
        const first_end = std.mem.indexOfScalar(u8, entry, '\n') orelse entry.len;
        const first = entry[0..@min(first_end, 200 * 4)];
        const clean = try render.oneLine(ar, first, label_w);
        defer ar.free(clean);
        const label = try render.truncateCells(ar, clean, label_w -| 1, true);
        defer ar.free(label);
        var row: std.ArrayList(u8) = .empty;
        const selected = hist_idx == picker.at;
        try render.appendStyled(ar, &row, if (selected) " ❯ " else "   ", if (selected) accent else .{}, theme);
        try render.appendStyled(ar, &row, label, if (selected) accent_bold else .{}, theme);
        const lw = render.displayWidth(label);
        const pad = if (label_w > lw + 1) label_w - lw else 1;
        try appendRepeated(ar, &row, " ", pad);
        const detail = if (std.mem.count(u8, entry, "\n") > 0)
            try std.fmt.allocPrint(ar, "+{d} lines", .{std.mem.count(u8, entry, "\n")})
        else
            null;
        defer if (detail) |d| ar.free(d);
        if (detail) |d| {
            const fitted = try render.truncateCells(ar, d, width -| (3 + lw + pad + 1), false);
            defer ar.free(fitted);
            try render.appendStyled(ar, &row, fitted, dim, theme);
        }
        try out.append(ar, try row.toOwnedSlice(ar));
    }
    if (n == 0) {
        var row: std.ArrayList(u8) = .empty;
        try render.appendStyled(ar, &row, " ❯ ", accent, theme);
        try render.appendStyled(ar, &row, "nothing matches", accent, theme);
        try out.append(ar, try row.toOwnedSlice(ar));
    }
    try out.append(ar, "");
    var foot: std.ArrayList(u8) = .empty;
    try render.appendStyled(ar, &foot, "  filter: ", faint, theme);
    const filter_clean = try render.oneLine(ar, picker.filter.items, @max(width -| 30, 8));
    defer ar.free(filter_clean);
    try render.appendStyled(ar, &foot, filter_clean, .{}, theme);
    try render.appendStyled(ar, &foot, "   ↑↓ move · enter picks · esc cancels", faint, theme);
    try out.append(ar, try foot.toOwnedSlice(ar));
    return out.toOwnedSlice(ar);
}

fn redraw(io: Io, prompt_base: []const u8, history: *const History, editor: *const LineEditor, menu: *const Menu, picker: *const HistoryPicker, state: *DrawState) void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const size = terminalSize();
    const width = @max(size.cols, 20);
    const height = @max(size.rows, 6);
    const w = @max(width - 1, 20);
    if (picker.active) {
        const lines = renderHistoryPickerLines(ar, picker, history, width, height, state.theme) catch return;
        const max_rows = @max(height -| 1, 3);
        const shown = if (lines.len > max_rows) lines[lines.len - max_rows ..] else lines;
        state.screen.paint(io, size, &.{}, shown, null);
        return;
    }
    const hint = "Ask anything · / commands · @ files";
    const border_state: ComposerState = if (state.focused) .focused else .idle;
    const box = renderInputBoxPrompt(ar, w, prompt_base, editor.text.items, editor.cursor, hint, state.theme, border_state) catch return;
    var live: std.ArrayList([]const u8) = .empty;
    // The expanded reasoning viewer repaints above the composer, so Ctrl-O can collapse it
    // without touching committed scrollback.
    if (state.thought) |thought| {
        const thought_lines = render.renderThinkingLines(ar, thought.title, thought.body, true, thought.finished, "ctrl+o to collapse", width, state.theme, 262_144) catch &[_][]u8{};
        const cap = @max(@min(height / 2, height -| (box.lines.len + 4)), 1);
        const clipped = render.clipLinesWithOverflow(ar, thought_lines, cap, state.theme) catch &[_][]const u8{};
        for (clipped) |line| live.append(ar, line) catch {};
    }
    // One blank rule above the composer keeps transcript output visually separate from the box.
    live.append(ar, "") catch {};
    const box_start = live.items.len;
    for (box.lines) |line| live.append(ar, line) catch {};
    if (menu.visible()) {
        const menu_lines = renderMenuLines(ar, menu, w, state.theme) catch &[_][]u8{};
        for (menu_lines) |line| live.append(ar, line) catch {};
    } else if (state.help) {
        const help_rows = @max(height -| (box.lines.len + box_start) -| 3, 2);
        const help_lines = renderHelpLines(ar, w, help_rows, state.theme) catch &[_][]u8{};
        for (help_lines) |line| live.append(ar, line) catch {};
    } else {
        var status = state.status;
        if (state.activeFlash()) |flash| {
            status.hint = flash;
            status.hint_accent = true;
        } else {
            status.hint = "? for shortcuts";
            status.hint_accent = false;
        }
        const footer = renderStatusBar(ar, w, status, state.theme) catch null;
        if (footer) |line| live.append(ar, line) catch {};
    }
    var cursor_row: ?usize = box_start + box.cursor_row;
    const max_rows = @max(height -| 1, 3);
    var live_slice: []const []const u8 = live.items;
    if (live_slice.len > max_rows) {
        const cut = live_slice.len - max_rows;
        live_slice = live_slice[cut..];
        if (cursor_row) |r| cursor_row = if (r >= cut) r - cut else null;
    }
    const cursor: ?Cursor = if (cursor_row) |r| .{ .row = r, .col = box.cursor_col } else null;
    state.screen.paint(io, size, &.{}, live_slice, cursor);
}

fn handlePickerKey(a: Allocator, history: *const History, editor: *LineEditor, menu: *Menu, picker: *HistoryPicker, key: Key) void {
    switch (key) {
        .escape, .ctrl_c => picker.close(),
        .up, .ctrl_p, .backtab => picker.move(history, -1),
        .down, .ctrl_n, .tab => picker.move(history, 1),
        .enter => {
            if (picker.selected(history)) |entry| {
                editor.set(a, entry) catch {};
                menu.textChanged(editor.beforeCursor());
                picker.close();
            }
        },
        .backspace, .ctrl_h => {
            if (picker.filter.items.len > 0) {
                const cut = prevBoundary(picker.filter.items, picker.filter.items.len);
                picker.filter.shrinkRetainingCapacity(cut);
                picker.ensureAt(history);
            }
        },
        .char => |cp| {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch 0;
            if (n > 0) {
                picker.filter.appendSlice(a, buf[0..n]) catch {};
                picker.ensureAt(history);
            }
        },
        .paste => |p| {
            const trimmed = std.mem.trim(u8, p.text, " \t\r\n");
            picker.filter.appendSlice(a, trimmed[0..@min(trimmed.len, 512)]) catch {};
            picker.ensureAt(history);
        },
        else => {},
    }
}

const Action = union(enum) { edit, submit: []const u8, eof };

fn normalizePaste(a: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b == '\r') {
            if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
            try out.append(a, ' ');
            i += 1;
            continue;
        }
        if (b == '\n' or b == '\t') {
            try out.append(a, ' ');
            i += 1;
            continue;
        }
        if (b < 0x20 or b == 0x7f) {
            i += 1;
            continue;
        }
        if (b < 0x80) {
            try out.append(a, b);
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch {
            i += 1;
            continue;
        };
        if (i + n > text.len) break;
        _ = std.unicode.utf8Decode(text[i .. i + n]) catch {
            i += 1;
            continue;
        };
        try out.appendSlice(a, text[i .. i + n]);
        i += n;
    }
    return out.toOwnedSlice(a);
}

/// Normalizes bracketed-paste line endings (CRLF/CR -> LF), preserves newlines/tabs for
/// placeholder bodies, and strips terminal control bytes. Invalid UTF-8 is skipped.
fn normalizePasteLines(a: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b == '\r') {
            if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
            try out.append(a, '\n');
            i += 1;
            continue;
        }
        if (b == '\n' or b == '\t') {
            try out.append(a, b);
            i += 1;
            continue;
        }
        if (b < 0x20 or b == 0x7f) {
            i += 1;
            continue;
        }
        if (b < 0x80) {
            try out.append(a, b);
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch {
            i += 1;
            continue;
        };
        if (i + n > text.len) break;
        _ = std.unicode.utf8Decode(text[i .. i + n]) catch {
            i += 1;
            continue;
        };
        try out.appendSlice(a, text[i .. i + n]);
        i += n;
    }
    return out.toOwnedSlice(a);
}

/// FreeHand `paste_lines`: newline count after trimming trailing newlines, plus one.
fn pasteLineCount(text: []const u8) usize {
    var end = text.len;
    while (end > 0 and text[end - 1] == '\n') end -= 1;
    var count: usize = 1;
    for (text[0..end]) |b| {
        if (b == '\n') count += 1;
    }
    return count;
}

fn replaceAll(a: Allocator, haystack: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    if (needle.len == 0) return a.dupe(u8, haystack);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, pos, needle)) |idx| {
        try out.appendSlice(a, haystack[pos..idx]);
        try out.appendSlice(a, replacement);
        pos = idx + needle.len;
    }
    try out.appendSlice(a, haystack[pos..]);
    return out.toOwnedSlice(a);
}

fn handleKey(io: Io, a: Allocator, editor: *LineEditor, menu: *Menu, key: Key) Action {
    switch (key) {
        .char => |cp| {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch 0;
            if (n > 0) {
                editor.insert(a, buf[0..n]) catch {};
                menu.textChanged(editor.beforeCursor());
            }
        },
        .enter => {
            if (menu.visible()) {
                if (menu.kind == .mention) {
                    // Mention selection fills the path; a second Enter sends the message.
                    _ = menu.acceptEntry(a, editor, false) catch {};
                    return .edit;
                }
                if (menu.current()) |cmd| {
                    const typed = std.mem.trim(u8, editor.text.items, " \t");
                    if (cmd.takes_arg and !std.mem.eql(u8, typed, cmd.name)) {
                        _ = menu.accept(a, editor, true) catch {};
                        return .edit;
                    }
                    _ = menu.accept(a, editor, false) catch {};
                    return .{ .submit = editor.text.items };
                }
            }
            const before = editor.beforeCursor();
            if (before.len > 0 and before[before.len - 1] == '\\') {
                editor.backspace();
                editor.insert(a, "\n") catch {};
                menu.textChanged(editor.beforeCursor());
                return .edit;
            }
            return .{ .submit = editor.text.items };
        },
        .newline => {
            editor.insert(a, "\n") catch {};
            menu.textChanged(editor.beforeCursor());
        },
        .tab => {
            if (menu.visible()) _ = menu.acceptEntry(a, editor, false) catch {};
        },
        .backspace, .ctrl_h => {
            if (editor.placeholderAt(true)) |range| editor.cut(range[0], range[1]) else editor.backspace();
            menu.textChanged(editor.beforeCursor());
        },
        .alt_backspace, .ctrl_w => {
            editor.deleteWordBefore();
            menu.textChanged(editor.beforeCursor());
        },
        .delete => {
            if (editor.placeholderAt(false)) |range| editor.cut(range[0], range[1]) else editor.delete();
            menu.textChanged(editor.beforeCursor());
        },
        .left, .ctrl_b => {
            editor.left();
            menu.refresh(editor.beforeCursor());
        },
        .right, .ctrl_f => {
            editor.right();
            menu.refresh(editor.beforeCursor());
        },
        .word_left => {
            editor.wordLeft();
            menu.refresh(editor.beforeCursor());
        },
        .word_right => {
            editor.wordRight();
            menu.refresh(editor.beforeCursor());
        },
        .home, .ctrl_a => {
            editor.home();
            menu.refresh(editor.beforeCursor());
        },
        .end, .ctrl_e => {
            editor.end();
            menu.refresh(editor.beforeCursor());
        },
        .ctrl_u => {
            editor.killToStart();
            menu.refresh(editor.beforeCursor());
        },
        .ctrl_k => {
            editor.killToEnd();
            menu.refresh(editor.beforeCursor());
        },
        .ctrl_l => {
            stdoutWrite(io, "\x1b[2J\x1b[H");
        },
        .paste => |p| {
            editor.paste(a, p.text) catch {};
            menu.textChanged(editor.beforeCursor());
        },
        .escape => {
            if (menu.visible()) menu.close();
        },
        .ctrl_c => {
            if (editor.text.items.len > 0) {
                editor.clear();
                menu.textChanged("");
            } else return .eof;
        },
        .ctrl_d => {
            if (editor.text.items.len == 0) return .eof;
            editor.delete();
            menu.textChanged(editor.beforeCursor());
        },
        .up, .down, .ctrl_p, .ctrl_n => {
            if (menu.visible()) {
                if (key == .up or key == .ctrl_p) menu.up() else menu.down();
            }
        },
        else => {},
    }
    return .edit;
}

fn historyPrevious(a: Allocator, history: *const History, nav_at: *usize, draft: *std.ArrayList(u8), editor: *LineEditor, menu: *Menu) void {
    if (nav_at.* == 0 or history.len() == 0) return;
    if (nav_at.* > history.len()) nav_at.* = history.len();
    if (nav_at.* == history.len()) {
        draft.clearRetainingCapacity();
        draft.appendSlice(a, editor.text.items) catch {};
    }
    nav_at.* -= 1;
    editor.set(a, history.entry(nav_at.*)) catch {};
    menu.textChanged(editor.beforeCursor());
}

fn historyNext(a: Allocator, history: *const History, nav_at: *usize, draft: *const std.ArrayList(u8), editor: *LineEditor, menu: *Menu) void {
    if (nav_at.* >= history.len()) return;
    nav_at.* += 1;
    if (nav_at.* == history.len()) {
        editor.set(a, draft.items) catch {};
    } else {
        editor.set(a, history.entry(nav_at.*)) catch {};
    }
    menu.textChanged(editor.beforeCursor());
}

fn clearInput(a: Allocator, history: *History, editor: *LineEditor, menu: *Menu, nav_at: *usize, state: *DrawState) void {
    history.remember(editor.text.items) catch {};
    editor.clear();
    menu.textChanged("");
    nav_at.* = history.len();
    state.setFlash(a, "Cleared · ↑ brings it back", 2.0);
}

fn editInEditor(io: Io, a: Allocator, editor: *LineEditor, menu: *Menu, state: *DrawState) void {
    const rnd_opt = core.randomHex(io, a, 8) catch null;
    defer if (rnd_opt) |r| a.free(r);
    const path = std.fmt.allocPrint(a, "{s}/zhand-message-{s}.md", .{ env.getOr("TMPDIR", "/tmp"), rnd_opt orelse "tmp" }) catch {
        state.setFlash(a, "cannot create a temporary message file", 3.0);
        return;
    };
    defer a.free(path);
    fsutil.writeFile(io, a, path, editor.text.items, 0o600) catch {
        state.setFlash(a, "cannot write the temporary message file", 3.0);
        return;
    };
    defer fsutil.removeFile(io, path);
    const editor_cmd = env.get("VISUAL") orelse env.get("EDITOR") orelse "vi";
    const shell_cmd = std.fmt.allocPrint(a, "{s} \"$1\"", .{editor_cmd}) catch {
        state.setFlash(a, "cannot start the editor", 3.0);
        return;
    };
    defer a.free(shell_cmd);
    var child = std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", shell_cmd, "sh", path },
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch {
        var msg_buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "{s} did not save the message", .{editor_cmd}) catch "editor did not save the message";
        state.setFlash(a, msg, 3.0);
        return;
    };
    const term = child.wait(io) catch {
        var msg_buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "{s} did not save the message", .{editor_cmd}) catch "editor did not save the message";
        state.setFlash(a, msg, 3.0);
        return;
    };
    const ok = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        var msg_buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "{s} did not save the message", .{editor_cmd}) catch "editor did not save the message";
        state.setFlash(a, msg, 3.0);
        return;
    }
    if (fsutil.readFile(io, a, path, MAX_INPUT_BYTES)) |content| {
        defer a.free(content);
        const trimmed = std.mem.trimEnd(u8, content, "\n");
        editor.set(a, trimmed) catch {};
        menu.textChanged(editor.beforeCursor());
    }
}

fn readPlain(io: Io, a: Allocator, prompt: []const u8) ?[]const u8 {
    stdoutWrite(io, prompt);
    const f = Io.File.stdin();
    var buf: [4096]u8 = undefined;
    var r = f.reader(io, &buf);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);
    while (line.items.len < MAX_INPUT_BYTES) {
        const b = r.interface.takeByte() catch break;
        if (b == '\n') break;
        line.append(a, b) catch break;
    }
    if (line.items.len == 0) return null;
    return a.dupe(u8, std.mem.trimEnd(u8, line.items, "\r")) catch null;
}

fn readBytes(buf: []u8) ?usize {
    return std.posix.read(0, buf) catch null;
}

pub fn waitReadable(ms: i32) bool {
    var fds = [_]std.posix.pollfd{.{ .fd = 0, .events = @intCast(std.posix.POLL.IN), .revents = 0 }};
    const n = std.posix.poll(&fds, ms) catch return false;
    return n > 0 and (fds[0].revents & std.posix.POLL.IN) != 0;
}

fn finishSubmit(io: Io, a: Allocator, prompt: []const u8, text: []const u8, theme: render.Theme) ?[]const u8 {
    const frame = finishFrameThemed(std.heap.c_allocator, prompt, text, theme) catch return null;
    defer std.heap.c_allocator.free(frame);
    stdoutWrite(io, frame);
    return a.dupe(u8, text) catch null;
}

fn finishEof(io: Io) ?[]const u8 {
    stdoutWrite(io, "\r\x1b[?25h\x1b[J");
    return null;
}

pub const ReadEvent = union(enum) {
    line: []const u8,
    rewind,
    eof,
    model_picker,
    expand_last,
};

const KeyStep = union(enum) {
    edit,
    submit: []const u8,
    rewind,
    eof,
    model_picker,
    expand_last,
    edit_editor,
    suspend_process,
};

fn processTuiKey(io: Io, a: Allocator, history: *History, editor: *LineEditor, menu: *Menu, picker: *HistoryPicker, state: *DrawState, nav_at: *usize, draft: *std.ArrayList(u8), key: Key, allow_esc_rewind: bool, cells: usize, paste_image: ?PasteImage) KeyStep {
    if (key == .focus_in or key == .focus_out) {
        state.focused = key == .focus_in;
        return .edit;
    }
    if (picker.active) {
        handlePickerKey(a, history, editor, menu, picker, key);
        return .edit;
    }
    const now = core.now();
    const editing = !(key == .escape or key == .ctrl_c or key == .ctrl_d);
    if (editing) state.last_escape = 0;
    if (key == .ctrl_v) {
        if (paste_image) |pi| {
            switch (pi.paste(pi.ctx)) {
                .token => |token| {
                    editor.insert(a, token) catch {};
                    menu.textChanged(editor.beforeCursor());
                },
                .message => |msg| state.setFlash(a, msg, 2.5),
            }
        }
        return .edit;
    }

    const question_mark = switch (key) {
        .char => |cp| cp == '?',
        else => false,
    };
    if (question_mark and editor.text.items.len == 0) {
        state.help = !state.help;
        menu.close();
        return .edit;
    }
    if (key == .escape and menu.visible()) {
        menu.close();
        state.help = false;
        return .edit;
    }
    if (state.help) {
        if (key == .escape) {
            state.help = false;
            return .edit;
        }
        if (editing) state.help = false;
    }

    if (key == .escape) {
        if (state.last_escape > 0 and now - state.last_escape <= 1.0) {
            state.last_escape = 0;
            if (editor.text.items.len == 0) {
                if (allow_esc_rewind) return .rewind;
                state.setFlash(a, "Rewinding the conversation is not part of zhand yet", 2.5);
            } else {
                clearInput(a, history, editor, menu, nav_at, state);
            }
            return .edit;
        }
        state.last_escape = now;
        state.setFlash(a, if (editor.text.items.len == 0) "Esc again to rewind" else "Esc again to clear the input", 1.0);
        return .edit;
    }
    if (key == .ctrl_c) {
        if (editor.text.items.len > 0) {
            clearInput(a, history, editor, menu, nav_at, state);
        } else if (state.last_ctrl_c > 0 and now - state.last_ctrl_c <= 1.5) {
            state.last_ctrl_c = 0;
            return .eof;
        } else {
            state.last_ctrl_c = now;
            state.setFlash(a, "Press Ctrl-C again to quit", 1.5);
        }
        return .edit;
    }
    if (key == .ctrl_d) {
        if (editor.text.items.len > 0) {
            editor.delete();
            menu.textChanged(editor.beforeCursor());
            return .edit;
        }
        return .eof;
    }
    if (key == .ctrl_r) {
        if (picker.open(history)) {
            menu.close();
            state.help = false;
        } else state.setFlash(a, "Nothing sent yet", 1.5);
        return .edit;
    }
    if (key == .ctrl_g) return .edit_editor;
    if (key == .ctrl_z) return .suspend_process;
    if (key == .ctrl_o) return .expand_last;
    switch (key) {
        .alt => |cp| {
            if (cp == 'p' or cp == 'P') return .model_picker;
            return .edit;
        },
        else => {},
    }
    if (key == .up or key == .ctrl_p) {
        if (menu.visible()) {
            menu.up();
        } else if (!editor.vertical(false, cells)) {
            historyPrevious(a, history, nav_at, draft, editor, menu);
        }
        return .edit;
    }
    if (key == .down or key == .ctrl_n) {
        if (menu.visible()) {
            menu.down();
        } else if (!editor.vertical(true, cells)) {
            historyNext(a, history, nav_at, draft, editor, menu);
        }
        return .edit;
    }
    const action = handleKey(io, a, editor, menu, key);
    if (key == .ctrl_l) state.screen.cursor_row = 0;
    return switch (action) {
        .edit => .edit,
        .submit => |text| .{ .submit = text },
        .eof => .eof,
    };
}

pub const LiveKeyAction = enum { edit, submit, interrupt, escape_pressed, redraw, retrieve_queued, expand_last };

/// Key handling for the composer while a turn is running (reference keeps the editor live and
/// queues Enter for the model's next step). Editing/shortcut parity with the idle editor, but
/// Esc/Ctrl-C interrupt the turn instead of clearing/rewinding the input.
pub fn handleLiveKey(a: Allocator, editor: *LineEditor, menu: *Menu, history: *const History, nav_at: *usize, draft: *std.ArrayList(u8), key: Key, cells: usize, queue_nonempty: bool) LiveKeyAction {
    switch (key) {
        .char => |cp| {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch 0;
            if (n > 0) {
                editor.insert(a, buf[0..n]) catch {};
                menu.textChanged(editor.beforeCursor());
            }
        },
        .newline => {
            editor.insert(a, "\n") catch {};
            menu.textChanged(editor.beforeCursor());
        },
        .paste => |p| {
            editor.paste(a, p.text) catch {};
            menu.textChanged(editor.beforeCursor());
        },
        .enter => {
            if (menu.visible()) {
                if (menu.kind == .mention) {
                    _ = menu.acceptEntry(a, editor, false) catch {};
                    return .edit;
                }
                if (menu.current()) |cmd| {
                    const typed = std.mem.trim(u8, editor.text.items, " \t");
                    if (cmd.takes_arg and !std.mem.eql(u8, typed, cmd.name)) {
                        _ = menu.accept(a, editor, true) catch {};
                        return .edit;
                    }
                    _ = menu.accept(a, editor, false) catch {};
                    return .submit;
                }
            }
            const before = editor.beforeCursor();
            if (before.len > 0 and before[before.len - 1] == '\\') {
                editor.backspace();
                editor.insert(a, "\n") catch {};
                menu.textChanged(editor.beforeCursor());
                return .edit;
            }
            return .submit;
        },
        .tab => {
            if (menu.visible()) _ = menu.acceptEntry(a, editor, false) catch {};
        },
        .backspace, .ctrl_h => {
            if (editor.placeholderAt(true)) |range| editor.cut(range[0], range[1]) else editor.backspace();
            menu.textChanged(editor.beforeCursor());
        },
        .alt_backspace, .ctrl_w => {
            editor.deleteWordBefore();
            menu.textChanged(editor.beforeCursor());
        },
        .delete => {
            if (editor.placeholderAt(false)) |range| editor.cut(range[0], range[1]) else editor.delete();
            menu.textChanged(editor.beforeCursor());
        },
        .left, .ctrl_b => {
            editor.left();
            menu.refresh(editor.beforeCursor());
        },
        .right, .ctrl_f => {
            editor.right();
            menu.refresh(editor.beforeCursor());
        },
        .word_left => {
            editor.wordLeft();
            menu.refresh(editor.beforeCursor());
        },
        .word_right => {
            editor.wordRight();
            menu.refresh(editor.beforeCursor());
        },
        .home, .ctrl_a => {
            editor.home();
            menu.refresh(editor.beforeCursor());
        },
        .end, .ctrl_e => {
            editor.end();
            menu.refresh(editor.beforeCursor());
        },
        .ctrl_u => {
            editor.killToStart();
            menu.refresh(editor.beforeCursor());
        },
        .ctrl_k => {
            editor.killToEnd();
            menu.refresh(editor.beforeCursor());
        },
        .up, .ctrl_p => {
            if (menu.visible()) {
                menu.up();
            } else if (editor.text.items.len == 0 and queue_nonempty) {
                return .retrieve_queued;
            } else if (!editor.vertical(false, cells)) {
                historyPrevious(a, history, nav_at, draft, editor, menu);
            }
        },
        .down, .ctrl_n => {
            if (menu.visible()) {
                menu.down();
            } else if (!editor.vertical(true, cells)) {
                historyNext(a, history, nav_at, draft, editor, menu);
            }
        },
        .escape => {
            if (menu.visible()) {
                menu.close();
            } else return .escape_pressed;
        },
        .ctrl_c => return .interrupt,
        .ctrl_d => {
            if (editor.text.items.len > 0) {
                editor.delete();
                menu.textChanged(editor.beforeCursor());
            }
        },
        .ctrl_l => return .redraw,
        .ctrl_o => return .expand_last,
        else => {},
    }
    return .edit;
}

pub const PasteImageResult = union(enum) {
    token: []const u8,
    message: []const u8,
};

/// Host callback for Ctrl-V: reads an image from the system clipboard and registers it,
/// returning an `[Image #N] ` placeholder or a short flash message.
pub const PasteImage = struct {
    ctx: *anyopaque,
    paste: *const fn (ctx: *anyopaque) PasteImageResult,
};

pub const InputStyle = struct {
    theme: render.Theme = .{},
    /// Legacy model/effort fields kept for callers that only set these.
    model: []const u8 = "",
    effort: []const u8 = "",
    /// Full status-bar contents; takes precedence over `model`/`effort` when set.
    status: StatusInfo = .{},
    /// Fallback project root for `@` file completion when no persistent index is supplied.
    cwd: []const u8 = "",
    /// Persistent file index shared across prompts (the TUI session owns it).
    files: ?*FileIndex = null,
    /// Expanded reasoning viewer shown above the composer (Ctrl-O toggles it).
    thought: ?ThoughtView = null,
    /// Initial terminal focus; focus reports arriving while reading update it live.
    focused: bool = true,
    /// System clipboard image paste (Ctrl-V) handler; absent in plain test callers.
    paste_image: ?PasteImage = null,
    /// Paste bodies backing `[Pasted text #N +M lines]` placeholders in `initial` (draft handoff).
    initial_pastes: []const []const u8 = &.{},
};

fn styleStatus(style: InputStyle) StatusInfo {
    const st = style.status;
    if (st.model.len > 0 or st.effort.len > 0 or st.workspace.len > 0 or st.context_level != null or st.cost_usd != null or st.hint.len > 0) return st;
    return .{ .model = style.model, .effort = style.effort };
}

/// Reads one message line. On a TTY this is a live raw-mode editor with history, Ctrl-R search,
/// cell-width layout, bracketed paste and the `/` command drop-down; otherwise it falls back to a
/// plain prompt/read so piped input keeps working. With `allow_esc_rewind`, pressing Esc twice on
/// an empty prompt returns `.rewind`; `initial` pre-fills the editor (used after a rewind).
pub fn readLineEvent(io: Io, a: Allocator, prompt: []const u8, history: *History, allow_esc_rewind: bool, initial: []const u8) ReadEvent {
    return readLineEventStyled(io, a, prompt, history, allow_esc_rewind, initial, .{});
}

/// Like `readLineEvent`, with the themed boxed input/footer shown on a TTY (the same live region
/// styling the streaming turn uses).
pub fn readLineEventStyled(io: Io, a: Allocator, prompt: []const u8, history: *History, allow_esc_rewind: bool, initial: []const u8, style: InputStyle) ReadEvent {
    if (!isTty()) {
        const line = readPlain(io, a, prompt) orelse return .eof;
        history.add(line) catch {};
        return .{ .line = line };
    }
    // Input typed while the previous turn or command was still running is collected by the
    // terminal in cooked mode, where Enter (CR) is translated to LF. Remember that so a queued
    // line still submits; deliberate Ctrl-J / LF after the prompt is live inserts a newline.
    var translate_cooked_newlines = waitReadable(0);
    var raw = RawMode.enter() catch {
        const line = readPlain(io, a, prompt) orelse return .eof;
        history.add(line) catch {};
        return .{ .line = line };
    };
    defer raw.leave();
    stdoutWrite(io, "\x1b[?2004h\x1b[?1004h");
    defer stdoutWrite(io, "\x1b[?2004l\x1b[?1004l");
    var editor = LineEditor{};
    defer editor.deinit(a);
    if (initial.len > 0) editor.set(a, initial) catch {};
    for (style.initial_pastes) |body| {
        const copy = a.dupe(u8, body) catch break;
        editor.pastes.append(a, copy) catch {
            a.free(copy);
            break;
        };
    }
    var owned_cwd: ?[]u8 = null;
    defer if (owned_cwd) |p| a.free(p);
    var local_index: FileIndex = undefined;
    var have_local_index = false;
    defer if (have_local_index) local_index.deinit();
    var files_ptr: ?*FileIndex = style.files;
    if (files_ptr == null) {
        var root: []const u8 = style.cwd;
        if (root.len == 0) {
            owned_cwd = std.process.currentPathAlloc(io, a) catch null;
            root = owned_cwd orelse "";
        }
        if (root.len > 0) {
            local_index = FileIndex.init(io, a, root);
            have_local_index = true;
            files_ptr = &local_index;
        }
    }
    var menu = Menu{ .files = files_ptr };
    var parser = KeyParser{};
    defer parser.deinit();
    var picker = HistoryPicker{};
    defer picker.deinit(a);
    var draft: std.ArrayList(u8) = .empty;
    defer draft.deinit(a);
    var state = DrawState{ .theme = style.theme, .status = styleStatus(style), .thought = style.thought, .focused = style.focused };
    defer state.deinit(a);
    var nav_at: usize = history.len();
    var chunk: [256]u8 = undefined;

    redraw(io, prompt, history, &editor, &menu, &picker, &state);
    while (true) {
        if (takeResized()) {
            redraw(io, prompt, history, &editor, &menu, &picker, &state);
            continue;
        }
        if (state.flash.items.len > 0 and core.now() >= state.flash_until) {
            state.flash.clearRetainingCapacity();
            redraw(io, prompt, history, &editor, &menu, &picker, &state);
        }
        // Poll with a short timeout so a SIGWINCH repaints on an otherwise idle prompt.
        if (!waitReadable(50)) continue;
        const n = readBytes(&chunk) orelse {
            state.screen.clear(io);
            return .eof;
        };
        if (n == 0) {
            state.screen.clear(io);
            return .eof;
        }
        parser.feed(chunk[0..n]);

        var flush = false;
        while (true) {
            const next_key = if (flush) parser.next(true) else parser.next(false);
            if (next_key) |key_in| {
                const key: Key = if (translate_cooked_newlines and key_in == .newline) .enter else key_in;
                const cells = @max(terminalWidth() -| 8, 10);
                switch (processTuiKey(io, a, history, &editor, &menu, &picker, &state, &nav_at, &draft, key, allow_esc_rewind, cells, style.paste_image)) {
                    .edit => {},
                    .submit => |text| {
                        const expanded = editor.expandPastes(a, text) catch null;
                        defer if (expanded) |e| a.free(e);
                        const submitted = expanded orelse text;
                        if (clipboard.hasImageToken(submitted)) {
                            const kept = clipboard.stripImageTokens(a, submitted) catch submitted;
                            history.add(kept) catch {};
                            if (kept.ptr != submitted.ptr) a.free(kept);
                        } else history.add(submitted) catch {};
                        state.screen.clear(io);
                        return .{ .line = finishSubmit(io, a, prompt, submitted, state.theme) orelse return .eof };
                    },
                    .rewind => {
                        state.screen.clear(io);
                        return .rewind;
                    },
                    .eof => {
                        state.screen.clear(io);
                        return .eof;
                    },
                    .model_picker => {
                        state.screen.clear(io);
                        return .model_picker;
                    },
                    .expand_last => {
                        state.screen.clear(io);
                        return .expand_last;
                    },
                    .edit_editor => {
                        state.screen.clear(io);
                        stdoutWrite(io, "\x1b[?1004l");
                        raw.leave();
                        editInEditor(io, a, &editor, &menu, &state);
                        raw = RawMode.enter() catch {
                            state.screen.clear(io);
                            return .eof;
                        };
                        state.screen = .{};
                        stdoutWrite(io, "\x1b[?2004h\x1b[?1004h");
                    },
                    .suspend_process => {
                        state.screen.clear(io);
                        stdoutWrite(io, "\x1b[?1004l");
                        raw.leave();
                        std.posix.raise(.TSTP) catch {};
                        raw = RawMode.enter() catch {
                            state.screen.clear(io);
                            return .eof;
                        };
                        state.screen = .{};
                        stdoutWrite(io, "\x1b[?2004h\x1b[?1004h");
                    },
                }
            } else if (!flush and parser.pending() and !waitReadable(25)) {
                flush = true;
                continue;
            } else break;
        }
        if (translate_cooked_newlines and !parser.pending() and !waitReadable(0)) translate_cooked_newlines = false;
        redraw(io, prompt, history, &editor, &menu, &picker, &state);
    }
}

/// Reads one message line with a fresh in-memory history (convenience wrapper).
pub fn readLineWith(io: Io, a: Allocator, prompt: []const u8, history: *History) ?[]const u8 {
    return switch (readLineEvent(io, a, prompt, history, false, "")) {
        .line => |line| line,
        .rewind, .eof, .model_picker, .expand_last => null,
    };
}

pub fn readLine(io: Io, a: Allocator, prompt: []const u8) ?[]const u8 {
    var history = History.init(a);
    defer history.deinit();
    return readLineWith(io, a, prompt, &history);
}

/// Reads a secret without echo on a TTY; only asterisks are written. Non-TTY input reads a line.
pub fn readSecret(io: Io, a: Allocator, prompt: []const u8) ?[]const u8 {
    if (!isTty()) {
        stdoutWrite(io, prompt);
        const line = readPlain(io, a, "");
        if (line != null) stdoutWrite(io, "\n");
        return line;
    }
    var raw = RawMode.enter() catch {
        stdoutWrite(io, prompt);
        const line = readPlain(io, a, "");
        if (line != null) stdoutWrite(io, "\n");
        return line;
    };
    defer raw.leave();
    stdoutWrite(io, prompt);
    defer stdoutWrite(io, "\r\n");
    var editor = LineEditor{};
    defer editor.deinit(a);
    var parser = KeyParser{};
    defer parser.deinit();
    var chunk: [128]u8 = undefined;
    while (true) {
        const n = readBytes(&chunk) orelse return null;
        if (n == 0) return null;
        parser.feed(chunk[0..n]);
        while (parser.next(false)) |key| switch (key) {
            .char => |cp| {
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &buf) catch 0;
                if (len > 0) {
                    editor.insert(a, buf[0..len]) catch {};
                    stdoutWrite(io, "*");
                }
            },
            .backspace, .ctrl_h => {
                if (editor.cursor > 0) {
                    editor.backspace();
                    stdoutWrite(io, "\x08 \x08");
                }
            },
            .enter => return a.dupe(u8, editor.text.items) catch null,
            .ctrl_c, .ctrl_d => return null,
            else => {},
        };
        if (parser.pending() and !waitReadable(25)) {
            while (parser.next(true)) |key| switch (key) {
                .enter => return a.dupe(u8, editor.text.items) catch null,
                .ctrl_c, .ctrl_d => return null,
                else => {},
            };
        }
    }
}

/// One choice in a raw-mode picker.
pub const PickerItem = struct {
    label: []const u8,
    detail: []const u8 = "",
};

pub const PICKER_ROWS: usize = 10;

pub fn renderPicker(a: Allocator, title: []const u8, items: []const PickerItem, at: usize, width_in: usize) ![]u8 {
    return renderPickerWithSubtitle(a, title, "", items, at, width_in);
}

/// Like `renderPicker`, with an optional dim subtitle under the title (one line per newline).
pub fn renderPickerWithSubtitle(a: Allocator, title: []const u8, subtitle: []const u8, items: []const PickerItem, at: usize, width_in: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const width = @max(width_in, 24);
    const safe_title = try render.oneLine(a, title, width -| 2);
    defer a.free(safe_title);
    try out.appendSlice(a, "\r\x1b[?25l\x1b[J\x1b[1m");
    try out.appendSlice(a, safe_title);
    try out.appendSlice(a, "\x1b[0m");
    if (subtitle.len > 0) {
        var lines = std.mem.splitScalar(u8, subtitle, '\n');
        while (lines.next()) |raw_line| {
            const safe_line = try render.oneLine(a, raw_line, width -| 4);
            defer a.free(safe_line);
            try out.appendSlice(a, "\n  \x1b[2m");
            try out.appendSlice(a, safe_line);
            try out.appendSlice(a, "\x1b[0m");
        }
    }
    if (items.len == 0) {
        try out.appendSlice(a, "\n  (no choices)\n\x1b[2m Esc cancel\x1b[0m");
        return out.toOwnedSlice(a);
    }
    const selected = @min(at, items.len - 1);
    const top = if (items.len > PICKER_ROWS) @min(if (selected > PICKER_ROWS / 2) selected - PICKER_ROWS / 2 else 0, items.len - PICKER_ROWS) else 0;
    const bottom = @min(top + PICKER_ROWS, items.len);
    var label_w: usize = 0;
    for (items[top..bottom]) |it| label_w = @max(label_w, visibleWidth(it.label));
    label_w = @min(label_w + 2, @min(44, width -| 8));
    var i = top;
    while (i < bottom) : (i += 1) {
        const it = items[i];
        const active = i == selected;
        try out.append(a, '\n');
        try out.appendSlice(a, if (active) " ❯ " else "   ");
        if (active) try out.appendSlice(a, "\x1b[1m");
        const label = try render.oneLine(a, it.label, label_w);
        defer a.free(label);
        try out.appendSlice(a, label);
        if (active) try out.appendSlice(a, "\x1b[0m");
        const lw = visibleWidth(label);
        const pad = if (label_w > lw) label_w - lw else 1;
        try out.appendNTimes(a, ' ', pad + 1);
        const used = 4 + label_w + 1;
        if (it.detail.len > 0 and used + 8 < width) {
            const detail = try render.oneLine(a, it.detail, width - used - 1);
            defer a.free(detail);
            try out.appendSlice(a, "\x1b[2m");
            try out.appendSlice(a, detail);
            try out.appendSlice(a, "\x1b[0m");
        }
    }
    if (items.len > PICKER_ROWS) {
        var tmp: [96]u8 = undefined;
        const line = std.fmt.bufPrint(&tmp, "\n   {d} of {d}", .{ selected + 1, items.len }) catch "";
        try out.appendSlice(a, line);
    }
    try out.appendSlice(a, "\n\x1b[2m ↑↓/Ctrl-P/Ctrl-N select · Enter accept · Esc cancel\x1b[0m");
    return out.toOwnedSlice(a);
}

fn pickerLines(frame: []const u8) usize {
    var lines: usize = 1;
    for (frame) |byte| if (byte == '\n') {
        lines += 1;
    };
    return lines;
}

/// Moves from the last line of the currently drawn picker back to its title line.
fn pickerMoveUp(io: Io, lines: usize) void {
    if (lines <= 1) return;
    var buf: [32]u8 = undefined;
    const seq = std.fmt.bufPrint(&buf, "\x1b[{d}A", .{lines - 1}) catch return;
    stdoutWrite(io, seq);
}

fn drawPicker(io: Io, title: []const u8, subtitle: []const u8, items: []const PickerItem, at: usize, drawn_lines: *usize) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const frame = renderPickerWithSubtitle(arena.allocator(), title, subtitle, items, at, terminalWidth()) catch return;
    pickerMoveUp(io, drawn_lines.*);
    stdoutWrite(io, frame);
    drawn_lines.* = pickerLines(frame);
}

/// Clears every line the picker drew and restores the cursor at its original prompt line.
fn closePicker(io: Io, drawn_lines: usize) void {
    pickerMoveUp(io, drawn_lines);
    stdoutWrite(io, "\r\x1b[?25h\x1b[J");
}

/// Shows a bounded vertical picker. On a TTY it is raw-mode with ↑↓/Ctrl-P/Ctrl-N/Home/End and
/// Enter/Esc; on a pipe it prints a numbered list and reads a number.
const PickerStep = union(enum) { keep, choose: usize, cancel };

fn pickerStep(key: Key, items_len: usize, at: *usize) PickerStep {
    switch (key) {
        .up, .ctrl_p, .backtab => at.* = if (at.* == 0) items_len - 1 else at.* - 1,
        .down, .ctrl_n, .tab => at.* = (at.* + 1) % items_len,
        .home => at.* = 0,
        .end => at.* = items_len - 1,
        .enter => return .{ .choose = at.* },
        .escape, .ctrl_c, .ctrl_d => return .cancel,
        else => {},
    }
    return .keep;
}

pub fn pick(io: Io, a: Allocator, title: []const u8, items: []const PickerItem) ?usize {
    return pickAt(io, a, title, items, 0);
}

/// Like `pick`, with the initial selection at `initial` (clamped to the list).
pub fn pickAt(io: Io, a: Allocator, title: []const u8, items: []const PickerItem, initial: usize) ?usize {
    return pickAtWithSubtitle(io, a, title, "", items, initial);
}

/// Like `pickAt`, with an optional dim subtitle printed under the title.
pub fn pickAtWithSubtitle(io: Io, a: Allocator, title: []const u8, subtitle: []const u8, items: []const PickerItem, initial: usize) ?usize {
    if (items.len == 0) {
        stdoutWrite(io, "No choices.\n");
        return null;
    }
    if (!isTty()) {
        stdoutWrite(io, title);
        stdoutWrite(io, "\n");
        if (subtitle.len > 0) {
            stdoutWrite(io, subtitle);
            stdoutWrite(io, "\n");
        }
        const shown = @min(items.len, 30);
        for (items[0..shown], 0..) |it, i| {
            const line = if (it.detail.len > 0)
                std.fmt.allocPrint(a, "  {d}. {s}  ({s})\n", .{ i + 1, it.label, it.detail }) catch ""
            else
                std.fmt.allocPrint(a, "  {d}. {s}\n", .{ i + 1, it.label }) catch "";
            stdoutWrite(io, line);
        }
        stdoutWrite(io, "Select number (empty cancels): ");
        const answer = readPlain(io, a, "") orelse return null;
        const n = std.fmt.parseInt(usize, std.mem.trim(u8, answer, " \t\r\n"), 10) catch return null;
        if (n == 0 or n > items.len) return null;
        return n - 1;
    }
    var raw = RawMode.enter() catch return null;
    defer raw.leave();
    var parser = KeyParser{};
    defer parser.deinit();
    var at: usize = @min(initial, items.len - 1);
    var chunk: [128]u8 = undefined;
    var drawn_lines: usize = 0;
    drawPicker(io, title, subtitle, items, at, &drawn_lines);
    while (true) {
        const n = readBytes(&chunk) orelse {
            closePicker(io, drawn_lines);
            return null;
        };
        if (n == 0) {
            closePicker(io, drawn_lines);
            return null;
        }
        parser.feed(chunk[0..n]);
        while (parser.next(false)) |key| switch (pickerStep(key, items.len, &at)) {
            .keep => {},
            .choose => |idx| {
                closePicker(io, drawn_lines);
                return idx;
            },
            .cancel => {
                closePicker(io, drawn_lines);
                return null;
            },
        };
        if (parser.pending() and !waitReadable(25)) {
            while (parser.next(true)) |key| switch (pickerStep(key, items.len, &at)) {
                .keep => {},
                .choose => |idx| {
                    closePicker(io, drawn_lines);
                    return idx;
                },
                .cancel => {
                    closePicker(io, drawn_lines);
                    return null;
                },
            };
        }
        drawPicker(io, title, subtitle, items, at, &drawn_lines);
    }
}

/// One choice from a filterable picker: a matching row, or the trimmed filter typed by the
/// person when no row matches (allocated with the caller's allocator).
pub const FilteredPick = union(enum) {
    row: usize,
    typed: []u8,
};

pub const FILTER_MAX_BYTES: usize = 512;

/// Filterable picker state shared by the raw-mode loop and unit tests. Matching is a
/// case-insensitive substring over both the label and detail, as in reference `Picker::shown`.
pub const FilterPicker = struct {
    items: []const PickerItem,
    filter: std.ArrayList(u8) = .empty,
    at: usize = 0,
    typed_template: ?[]const u8 = null,

    pub fn init(items: []const PickerItem, initial: usize, typed_template: ?[]const u8) FilterPicker {
        return .{
            .items = items,
            .at = if (items.len == 0) 0 else @min(initial, items.len - 1),
            .typed_template = typed_template,
        };
    }

    pub fn deinit(self: *FilterPicker, a: Allocator) void {
        self.filter.deinit(a);
    }

    pub fn matches(self: *const FilterPicker, item: PickerItem) bool {
        if (self.filter.items.len == 0) return true;
        return containsIgnoreCase(item.label, self.filter.items) or containsIgnoreCase(item.detail, self.filter.items);
    }

    pub fn matchesAt(self: *const FilterPicker, idx: usize) bool {
        return idx < self.items.len and self.matches(self.items[idx]);
    }

    pub fn hasSelection(self: *const FilterPicker) bool {
        return self.matchesAt(self.at);
    }

    pub fn shownCount(self: *const FilterPicker) usize {
        var n: usize = 0;
        for (self.items) |item| {
            if (self.matches(item)) n += 1;
        }
        return n;
    }

    /// Keeps a still-visible selection; otherwise moves to the first match (reference behavior).
    pub fn ensureSelection(self: *FilterPicker) void {
        if (self.hasSelection()) return;
        for (self.items, 0..) |item, i| {
            if (self.matches(item)) {
                self.at = i;
                return;
            }
        }
    }

    fn shownPosition(self: *const FilterPicker) ?usize {
        var pos: usize = 0;
        for (self.items, 0..) |item, i| {
            if (!self.matches(item)) continue;
            if (i == self.at) return pos;
            pos += 1;
        }
        return null;
    }

    pub fn move(self: *FilterPicker, delta: isize) void {
        const n = self.shownCount();
        if (n == 0) return;
        if (self.shownPosition()) |pos| {
            const next: usize = if (delta < 0)
                (if (pos == 0) n - 1 else pos - 1)
            else
                (pos + 1) % n;
            self.moveToShown(next);
        } else {
            self.moveToShown(if (delta < 0) n - 1 else 0);
        }
    }

    fn moveToShown(self: *FilterPicker, target: usize) void {
        var pos: usize = 0;
        for (self.items, 0..) |item, i| {
            if (!self.matches(item)) continue;
            if (pos == target) {
                self.at = i;
                return;
            }
            pos += 1;
        }
    }

    pub fn moveHome(self: *FilterPicker) void {
        if (self.shownCount() > 0) self.moveToShown(0);
    }

    pub fn moveEnd(self: *FilterPicker) void {
        const n = self.shownCount();
        if (n > 0) self.moveToShown(n - 1);
    }

    pub fn backspace(self: *FilterPicker) void {
        if (self.filter.items.len == 0) return;
        const cut = prevBoundary(self.filter.items, self.filter.items.len);
        self.filter.shrinkRetainingCapacity(cut);
        self.ensureSelection();
    }

    pub fn appendFilter(self: *FilterPicker, a: Allocator, bytes: []const u8) void {
        const room = FILTER_MAX_BYTES -| self.filter.items.len;
        if (room == 0 or bytes.len == 0) return;
        var take = @min(room, bytes.len);
        // Never leave a partial UTF-8 sequence at the cap.
        while (take > 0 and take < bytes.len and (bytes[take] & 0xc0) == 0x80) take -= 1;
        if (take == 0) return;
        self.filter.appendSlice(a, bytes[0..take]) catch return;
        self.ensureSelection();
    }

    pub fn appendCodepoint(self: *FilterPicker, a: Allocator, cp: u21) void {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return;
        self.appendFilter(a, buf[0..n]);
    }

    /// Enter picks the selected row when it is still shown; otherwise a non-empty filter is
    /// accepted as a typed value when `typed_template` is configured (reference `Choice::Typed`).
    pub fn choice(self: *const FilterPicker, a: Allocator) ?FilteredPick {
        if (self.hasSelection()) return .{ .row = self.at };
        if (self.typed_template == null) return null;
        const query = std.mem.trim(u8, self.filter.items, " \t\r\n");
        if (query.len == 0) return null;
        const owned = a.dupe(u8, query) catch return null;
        return .{ .typed = owned };
    }

    /// The "Use “…”" label shown when the filter matches no row.
    pub fn typedLabel(self: *const FilterPicker, a: Allocator) !?[]u8 {
        const tmpl = self.typed_template orelse return null;
        const query = std.mem.trim(u8, self.filter.items, " \t\r\n");
        if (query.len == 0) return null;
        if (std.mem.indexOf(u8, tmpl, "{}")) |idx| {
            return try std.fmt.allocPrint(a, "{s}{s}{s}", .{ tmpl[0..idx], query, tmpl[idx + 2 ..] });
        }
        return try std.fmt.allocPrint(a, "{s} {s}", .{ tmpl, query });
    }
};

pub fn renderFilterPicker(a: Allocator, title: []const u8, subtitle: []const u8, picker: *const FilterPicker, width_in: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const width = @max(width_in, 24);
    const safe_title = try render.oneLine(a, title, width -| 2);
    defer a.free(safe_title);
    try out.appendSlice(a, "\r\x1b[?25l\x1b[J\x1b[1m");
    try out.appendSlice(a, safe_title);
    try out.appendSlice(a, "\x1b[0m");
    if (subtitle.len > 0) {
        const safe_subtitle = try render.oneLine(a, subtitle, width -| 4);
        defer a.free(safe_subtitle);
        try out.appendSlice(a, "\n  \x1b[2m");
        try out.appendSlice(a, safe_subtitle);
        try out.appendSlice(a, "\x1b[0m");
    }
    try out.append(a, '\n');
    const total = picker.shownCount();
    const selected = picker.shownPosition() orelse 0;
    if (total == 0) {
        try out.appendSlice(a, "\n \x1b[1m❯ \x1b[0m\x1b[1m");
        if (try picker.typedLabel(a)) |typed| {
            defer a.free(typed);
            const safe = try render.oneLine(a, typed, width -| 6);
            defer a.free(safe);
            try out.appendSlice(a, safe);
        } else {
            try out.appendSlice(a, "nothing matches");
        }
        try out.appendSlice(a, "\x1b[0m");
    } else {
        const top = if (total > PICKER_ROWS) @min(if (selected > PICKER_ROWS / 2) selected - PICKER_ROWS / 2 else 0, total - PICKER_ROWS) else 0;
        const bottom = @min(top + PICKER_ROWS, total);
        var match_idx: usize = 0;
        var label_w: usize = 0;
        for (picker.items) |it| {
            if (!picker.matches(it)) continue;
            if (match_idx >= bottom) break;
            if (match_idx >= top) label_w = @max(label_w, visibleWidth(it.label));
            match_idx += 1;
        }
        label_w = @min(label_w + 2, @min(44, width -| 8));
        match_idx = 0;
        for (picker.items) |it| {
            if (!picker.matches(it)) continue;
            if (match_idx >= bottom) break;
            if (match_idx >= top) {
                const active = match_idx == selected;
                try out.append(a, '\n');
                try out.appendSlice(a, if (active) " ❯ " else "   ");
                if (active) try out.appendSlice(a, "\x1b[1m");
                const label = try render.oneLine(a, it.label, label_w);
                defer a.free(label);
                try out.appendSlice(a, label);
                if (active) try out.appendSlice(a, "\x1b[0m");
                const lw = visibleWidth(label);
                const pad = if (label_w > lw) label_w - lw else 1;
                try out.appendNTimes(a, ' ', pad + 1);
                const used = 4 + label_w + 1;
                if (it.detail.len > 0 and used + 8 < width) {
                    const detail = try render.oneLine(a, it.detail, width - used - 1);
                    defer a.free(detail);
                    try out.appendSlice(a, "\x1b[2m");
                    try out.appendSlice(a, detail);
                    try out.appendSlice(a, "\x1b[0m");
                }
            }
            match_idx += 1;
        }
        if (total > PICKER_ROWS) {
            var tmp: [96]u8 = undefined;
            const line = std.fmt.bufPrint(&tmp, "\n   {d} of {d}", .{ selected + 1, total }) catch "";
            try out.appendSlice(a, line);
        }
    }
    const filter_clean = try render.oneLine(a, picker.filter.items, @max(width -| 47, 8));
    defer a.free(filter_clean);
    try out.appendSlice(a, "\n\x1b[2m  filter: ");
    try out.appendSlice(a, filter_clean);
    try out.appendSlice(a, "   ↑↓ move · enter picks · esc cancels\x1b[0m");
    return out.toOwnedSlice(a);
}

fn drawFilterPicker(io: Io, title: []const u8, subtitle: []const u8, picker: *const FilterPicker, drawn_lines: *usize) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const frame = renderFilterPicker(arena.allocator(), title, subtitle, picker, terminalWidth()) catch return;
    pickerMoveUp(io, drawn_lines.*);
    stdoutWrite(io, frame);
    drawn_lines.* = pickerLines(frame);
}

const FilterPickerStep = union(enum) { keep, choose: FilteredPick, cancel };

fn filterPickerStep(a: Allocator, picker: *FilterPicker, key: Key) FilterPickerStep {
    switch (key) {
        .escape, .ctrl_c => return .cancel,
        .up, .ctrl_p, .backtab => picker.move(-1),
        .down, .ctrl_n, .tab => picker.move(1),
        .home => picker.moveHome(),
        .end => picker.moveEnd(),
        .enter => if (picker.choice(a)) |picked| return .{ .choose = picked },
        .backspace, .ctrl_h => picker.backspace(),
        .char => |cp| picker.appendCodepoint(a, cp),
        .paste => |p| {
            const trimmed = std.mem.trim(u8, p.text, " \t\r\n");
            picker.appendFilter(a, trimmed);
        },
        else => {},
    }
    return .keep;
}

/// Filterable picker for model selection. On a TTY, typing narrows the list case-insensitively
/// (matching labels and details), ↑↓/Ctrl-P/Ctrl-N/Tab/BackTab/Home/End move through matches,
/// Backspace edits the filter, Enter accepts the selected row or the typed filter when
/// `typed_template` is set, and Esc/Ctrl-C cancels. On a pipe it prints a numbered list and
/// reads a number or (when typed values are allowed) a model name.
pub fn pickFiltered(io: Io, a: Allocator, title: []const u8, subtitle: []const u8, items: []const PickerItem, initial: usize, typed_template: ?[]const u8) ?FilteredPick {
    var picker = FilterPicker.init(items, initial, typed_template);
    defer picker.deinit(a);
    if (!isTty()) {
        stdoutWrite(io, title);
        stdoutWrite(io, "\n");
        if (subtitle.len > 0) {
            stdoutWrite(io, subtitle);
            stdoutWrite(io, "\n");
        }
        if (items.len == 0 and typed_template == null) {
            stdoutWrite(io, "No choices.\n");
            return null;
        }
        const shown = @min(items.len, 30);
        for (items[0..shown], 0..) |it, i| {
            const line = if (it.detail.len > 0)
                std.fmt.allocPrint(a, "  {d}. {s}  ({s})\n", .{ i + 1, it.label, it.detail }) catch ""
            else
                std.fmt.allocPrint(a, "  {d}. {s}\n", .{ i + 1, it.label }) catch "";
            stdoutWrite(io, line);
        }
        stdoutWrite(io, if (typed_template != null) "Select number or type a model (empty cancels): " else "Select number (empty cancels): ");
        const answer = readPlain(io, a, "") orelse return null;
        const trimmed = std.mem.trim(u8, answer, " \t\r\n");
        if (trimmed.len == 0) return null;
        if (std.fmt.parseInt(usize, trimmed, 10)) |n| {
            if (n == 0 or n > items.len) return null;
            return .{ .row = n - 1 };
        } else |_| {}
        if (typed_template != null) {
            const owned = a.dupe(u8, trimmed) catch return null;
            return .{ .typed = owned };
        }
        return null;
    }
    var raw = RawMode.enter() catch return null;
    defer raw.leave();
    var parser = KeyParser{};
    defer parser.deinit();
    var chunk: [128]u8 = undefined;
    var drawn_lines: usize = 0;
    drawFilterPicker(io, title, subtitle, &picker, &drawn_lines);
    while (true) {
        const n = readBytes(&chunk) orelse {
            closePicker(io, drawn_lines);
            return null;
        };
        if (n == 0) {
            closePicker(io, drawn_lines);
            return null;
        }
        parser.feed(chunk[0..n]);
        while (parser.next(false)) |key| switch (filterPickerStep(a, &picker, key)) {
            .keep => {},
            .choose => |picked| {
                closePicker(io, drawn_lines);
                return picked;
            },
            .cancel => {
                closePicker(io, drawn_lines);
                return null;
            },
        };
        if (parser.pending() and !waitReadable(25)) {
            while (parser.next(true)) |key| switch (filterPickerStep(a, &picker, key)) {
                .keep => {},
                .choose => |picked| {
                    closePicker(io, drawn_lines);
                    return picked;
                },
                .cancel => {
                    closePicker(io, drawn_lines);
                    return null;
                },
            };
        }
        drawFilterPicker(io, title, subtitle, &picker, &drawn_lines);
    }
}

// ---- tests -------------------------------------------------------------------------------------------------- //

const testing = std.testing;

test "slash menu lists all commands and filters prefix then substring" {
    var menu = Menu{};
    menu.textChanged("/");
    try testing.expect(menu.visible());
    try testing.expectEqual(COMMANDS.len, menu.len);
    try testing.expectEqualStrings("/help", menu.current().?.name);

    menu.textChanged("/st");
    try testing.expectEqual(@as(usize, 1), menu.len);
    try testing.expectEqualStrings("/status", menu.current().?.name);

    menu.textChanged("/mo");
    try testing.expectEqual(@as(usize, 1), menu.len);
    try testing.expectEqualStrings("/model", menu.current().?.name);

    menu.textChanged("/eff");
    try testing.expectEqualStrings("/effort", menu.current().?.name);

    // Substring after the slash, not only prefix: "st" also finds /status, "race" finds /race.
    menu.textChanged("/race");
    try testing.expectEqualStrings("/race", menu.current().?.name);
    menu.textChanged("/tus");
    try testing.expectEqual(@as(usize, 1), menu.len);
    try testing.expectEqualStrings("/status", menu.current().?.name);

    menu.textChanged("/zzz");
    try testing.expect(!menu.visible());

    menu.textChanged("/status ");
    try testing.expect(!menu.visible());
}

test "menu navigation wraps and completion replaces only the slash word" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = LineEditor{};
    var menu = Menu{};

    try editor.set(a, "/st");
    menu.textChanged(editor.beforeCursor());
    try testing.expectEqualStrings("/status", menu.current().?.name);

    menu.down();
    menu.up();
    try testing.expectEqualStrings("/status", menu.current().?.name);

    const accepted = (try menu.accept(a, &editor, false)).?;
    try testing.expectEqualStrings("/status", accepted.name);
    try testing.expectEqualStrings("/status", editor.text.items);
    try testing.expect(!menu.visible());

    // Text after the cursor stays; the command word before it is replaced.
    try editor.set(a, "/mo tail");
    editor.cursor = 3;
    menu.textChanged(editor.beforeCursor());
    try testing.expectEqualStrings("/model", menu.current().?.name);
    _ = try menu.accept(a, &editor, true);
    try testing.expectEqualStrings("/model tail", editor.text.items);
    try testing.expectEqual(@as(usize, 6), editor.cursor);
}

test "typing filters, backspace reopens, escape closes, typing reopens" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = LineEditor{};
    var menu = Menu{};
    try editor.set(a, "/");
    menu.textChanged(editor.beforeCursor());
    try testing.expectEqual(COMMANDS.len, menu.len);

    editor.insert(a, "he") catch unreachable;
    menu.textChanged(editor.beforeCursor());
    try testing.expectEqual(@as(usize, 2), menu.len);
    try testing.expectEqualStrings("/help", menu.current().?.name);

    editor.backspace();
    menu.textChanged(editor.beforeCursor());
    try testing.expect(menu.visible());
    try testing.expectEqualStrings("/help", menu.current().?.name);

    menu.close();
    try testing.expect(!menu.visible());
    editor.backspace();
    menu.textChanged(editor.beforeCursor());
    try testing.expect(menu.visible());
    try testing.expectEqual(COMMANDS.len, menu.len);
}

test "key parser handles bytes, utf8, controls and split escape sequences" {
    var p = KeyParser{};
    defer p.deinit();
    p.feed("/\x1b");
    try testing.expectEqual(Key{ .char = '/' }, p.next(false).?);
    try testing.expect(p.next(false) == null);
    try testing.expect(p.pending());
    p.feed("[A\t");
    try testing.expectEqual(Key.up, p.next(false).?);
    try testing.expectEqual(Key.tab, p.next(false).?);
    try testing.expect(p.next(false) == null);
    try testing.expect(!p.pending());

    p.feed("\x1b");
    try testing.expectEqual(Key.escape, p.next(true).?);

    p.feed("\x1b[B\x1b[3~\x7f\x03\x04");
    try testing.expectEqual(Key.down, p.next(false).?);
    try testing.expectEqual(Key.delete, p.next(false).?);
    try testing.expectEqual(Key.backspace, p.next(false).?);
    try testing.expectEqual(Key.ctrl_c, p.next(false).?);
    try testing.expectEqual(Key.ctrl_d, p.next(false).?);

    const snowman = "é☃";
    p.feed(snowman);
    try testing.expectEqual(Key{ .char = 'é' }, p.next(false).?);
    try testing.expectEqual(Key{ .char = '☃' }, p.next(false).?);
}

test "line editor edits utf8 by character" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = LineEditor{};
    try editor.set(a, "abé");
    editor.left();
    editor.backspace();
    try testing.expectEqualStrings("aé", editor.text.items);
    editor.end();
    editor.deleteWordBefore();
    try testing.expectEqualStrings("", editor.text.items);
    try editor.set(a, "one two");
    editor.deleteWordBefore();
    try testing.expectEqualStrings("one ", editor.text.items);
    editor.killToStart();
    try testing.expectEqualStrings("", editor.text.items);
}

test "rendered frame shows dropdown, selection, filtering and cleanup" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = LineEditor{};
    var menu = Menu{};
    try editor.set(a, "/");
    menu.textChanged(editor.beforeCursor());

    const frame = try renderFrame(a, "› ", &editor, &menu, 80);
    try testing.expect(std.mem.indexOf(u8, frame, "/help") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "/status") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "/new") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "/resume") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "❯") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "↑↓ for more") != null);

    try editor.set(a, "/co");
    menu.textChanged(editor.beforeCursor());
    const compact_frame = try renderFrame(a, "› ", &editor, &menu, 80);
    try testing.expect(std.mem.indexOf(u8, compact_frame, "/compact") != null);

    menu.close();
    try editor.set(a, "/q");
    menu.textChanged(editor.beforeCursor());
    const quit_frame = try renderFrame(a, "› ", &editor, &menu, 80);
    try testing.expect(std.mem.indexOf(u8, quit_frame, "/quit") != null);

    try editor.set(a, "/st");
    menu.textChanged(editor.beforeCursor());
    const filtered = try renderFrame(a, "› ", &editor, &menu, 80);
    try testing.expect(std.mem.indexOf(u8, filtered, "/status") != null);
    try testing.expect(std.mem.indexOf(u8, filtered, "/model") == null);
    try testing.expect(std.mem.indexOf(u8, filtered, "/quit") == null);

    menu.down();
    menu.up();
    _ = try menu.accept(a, &editor, false);
    const done = try finishFrame(a, "› ", editor.text.items);
    try testing.expect(std.mem.indexOf(u8, done, "> /status\n") != null);
}

test "submitted prompt leaves a blank separator, `>` glyph and hanging indent" {
    const theme = render.Theme{ .mode = .true_color, .dark = true };
    const done = try finishFrameThemed(testing.allocator, "› ", "first line\nsecond line", theme);
    defer testing.allocator.free(done);
    try testing.expect(std.mem.startsWith(u8, done, "\r\x1b[?25h\x1b[J\n"));
    try testing.expect(std.mem.indexOf(u8, done, "> first line\n  second line\n") != null);
    try testing.expect(std.mem.indexOf(u8, done, "\x1b[") == std.mem.indexOf(u8, done, "\x1b[?25h"));

    const plain = try render.sanitize(testing.allocator, done, 4096);
    defer testing.allocator.free(plain);
    const body = std.mem.trimStart(u8, plain, "\r\n");
    try testing.expectEqualStrings("> first line\n  second line\n", body);

    const bare = try finishFrameThemed(testing.allocator, "› ", "one\ntwo", .{ .mode = .none, .dark = true });
    defer testing.allocator.free(bare);
    try testing.expectEqualStrings("\r\x1b[?25h\x1b[J\n> one\n  two\n", bare);
}

test "menu scrolling keeps selection visible" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = LineEditor{};
    var menu = Menu{};
    try editor.set(a, "/");
    menu.textChanged(editor.beforeCursor());
    var i: usize = 0;
    while (i < COMMANDS.len + 2) : (i += 1) menu.down();
    const frame = try renderFrame(a, "› ", &editor, &menu, 80);
    try testing.expect(std.mem.indexOf(u8, frame, "of") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "↑↓ for more") != null);
}

test "history bounds, dedupes and reverse searches" {
    var history = History.init(testing.allocator);
    defer history.deinit();
    try history.add("");
    try history.add("first message");
    try history.add("first message");
    try history.add("second 中文 message");
    try history.add("third");
    try testing.expectEqual(@as(usize, 3), history.len());
    try testing.expectEqual(@as(usize, 2), history.searchReverse("", history.len()).?);
    try testing.expectEqual(@as(usize, 1), history.searchReverse("中文", history.len()).?);
    try testing.expectEqual(@as(usize, 0), history.searchReverse("first", history.len()).?);
    try testing.expect(history.searchReverse("first", 0) == null);
    var i: usize = 0;
    while (i < 260) : (i += 1) {
        const item = try std.fmt.allocPrint(testing.allocator, "entry {d}", .{i});
        defer testing.allocator.free(item);
        try history.add(item);
    }
    try testing.expectEqual(MAX_HISTORY, history.len());
    try testing.expectEqualStrings("entry 259", history.entry(history.len() - 1));
}

test "persistent history reads and writes FreeHand format with this folder last" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try std.fmt.allocPrint(a, "/tmp/zhand-history-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    defer fsutil.removeTree(io, root);
    fsutil.makePath(io, root);
    const path = try std.fs.path.join(a, &.{ root, "history" });
    const seeded = "\n# 2026-01-02 03:04:05.123456 · /work/a\n+from a\n+second line\n" ++
        "\n# 2026-01-02 03:04:06.654321 · /work/b\n+from b\n" ++
        "\n# 2026-01-02 03:04:07.000000 · /work/b\n+from b 2\n";
    try fsutil.writeFile(io, a, path, seeded, null);

    var here_b = try History.initPersistentAt(io, testing.allocator, path, "/work/b");
    defer here_b.deinit();
    try testing.expectEqual(@as(usize, 3), here_b.len());
    try testing.expectEqualStrings("from a\nsecond line", here_b.entry(0));
    try testing.expectEqualStrings("from b", here_b.entry(1));
    try testing.expectEqualStrings("from b 2", here_b.entry(2));

    try here_b.add("new prompt\nsecond line");
    try testing.expectEqual(@as(usize, 4), here_b.len());
    try testing.expectEqualStrings("new prompt\nsecond line", here_b.entry(3));
    try here_b.remember("draft only");
    try testing.expectEqual(@as(usize, 5), here_b.len());

    const written = fsutil.readFileNoLimit(io, a, path) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.startsWith(u8, written, seeded));
    const tail = written[seeded.len..];
    try testing.expect(std.mem.startsWith(u8, tail, "\n# 20"));
    try testing.expect(std.mem.endsWith(u8, tail, " · /work/b\n+new prompt\n+second line\n"));
    const marker = std.mem.indexOf(u8, tail, " · /work/b\n").?;
    const header = tail["\n# ".len..marker];
    try testing.expectEqual(@as(usize, 26), header.len);
    try testing.expectEqual(@as(u8, '-'), header[4]);
    try testing.expectEqual(@as(u8, '-'), header[7]);
    try testing.expectEqual(@as(u8, ' '), header[10]);
    try testing.expectEqual(@as(u8, ':'), header[13]);
    try testing.expectEqual(@as(u8, ':'), header[16]);
    try testing.expectEqual(@as(u8, '.'), header[19]);

    var elsewhere = try History.initPersistentAt(io, testing.allocator, path, "/work/c");
    defer elsewhere.deinit();
    try testing.expectEqual(@as(usize, 4), elsewhere.len());
    try testing.expectEqualStrings("from a\nsecond line", elsewhere.entry(0));
    try testing.expectEqualStrings("new prompt\nsecond line", elsewhere.entry(3));

    var here_a = try History.initPersistentAt(io, testing.allocator, path, "/work/a");
    defer here_a.deinit();
    try testing.expectEqualStrings("from b", here_a.entry(0));
    try testing.expectEqualStrings("from b 2", here_a.entry(1));
    try testing.expectEqualStrings("new prompt\nsecond line", here_a.entry(2));
    try testing.expectEqualStrings("from a\nsecond line", here_a.entry(3));
}

test "bracketed paste parser handles split markers and sanitizes normalization" {
    var parser = KeyParser{};
    defer parser.deinit();
    parser.feed("abc\x1b[20");
    try testing.expectEqualStrings("abc", blk: {
        for (0..3) |_| try testing.expect(parser.next(false) != null);
        break :blk "abc";
    });
    parser.feed("0~line1\r\nline2\x1b[201~!");
    const paste = parser.next(false).?;
    try testing.expect(paste == .paste);
    try testing.expectEqualStrings("line1\r\nline2", paste.paste.text);
    try testing.expect(!paste.paste.truncated);
    const bang = parser.next(false).?;
    try testing.expectEqual(Key{ .char = '!' }, bang);
    const norm = try normalizePaste(testing.allocator, paste.paste.text);
    defer testing.allocator.free(norm);
    try testing.expectEqualStrings("line1 line2", norm);

    // Large pastes are kept whole (no 16 KiB truncation).
    var big = std.ArrayList(u8).empty;
    defer big.deinit(testing.allocator);
    try big.appendSlice(testing.allocator, "\x1b[200~");
    try big.appendNTimes(testing.allocator, 'x', KeyParser.MAX_PASTE_BYTES + 100);
    try big.appendSlice(testing.allocator, "\x1b[201~");
    parser.feed(big.items);
    const full = parser.next(false).?;
    try testing.expect(full == .paste);
    try testing.expect(!full.paste.truncated);
    try testing.expectEqual(KeyParser.MAX_PASTE_BYTES + 100, full.paste.text.len);

    // Very large pastes split across feeds still parse from the start marker and keep trailing keys.
    var huge = std.ArrayList(u8).empty;
    defer huge.deinit(testing.allocator);
    try huge.appendSlice(testing.allocator, "\x1b[200~");
    try huge.appendNTimes(testing.allocator, 'y', KeyParser.MAX_PASTE_BYTES + 20000);
    try huge.appendSlice(testing.allocator, "\x1b[201~Z");
    var off: usize = 0;
    while (off < huge.items.len) {
        const chunk_end = @min(off + 333, huge.items.len);
        parser.feed(huge.items[off..chunk_end]);
        off = chunk_end;
    }
    const huge_paste = parser.next(false).?;
    try testing.expect(huge_paste == .paste);
    try testing.expect(!huge_paste.paste.truncated);
    try testing.expectEqual(KeyParser.MAX_PASTE_BYTES + 20000, huge_paste.paste.text.len);
    try testing.expectEqual(Key{ .char = 'Z' }, parser.next(false).?);
}

test "large pasted text uses FreeHand placeholders and expands on submit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = LineEditor{};
    defer editor.deinit(a);
    var menu = Menu{};

    try editor.paste(a, "alpha\r\nbeta");
    try testing.expectEqualStrings("alpha beta", editor.text.items);
    editor.clear();

    var lines = std.ArrayList(u8).empty;
    defer lines.deinit(a);
    for (0..21) |i| {
        try lines.appendSlice(a, try std.fmt.allocPrint(a, "line {d}\n", .{i + 1}));
    }
    try editor.paste(a, lines.items);
    try testing.expectEqualStrings("[Pasted text #1 +21 lines] ", editor.text.items);

    const single_long = try a.alloc(u8, 1501);
    @memset(single_long, 'z');
    try editor.paste(a, single_long);
    try testing.expectEqualStrings("[Pasted text #1 +21 lines] [Pasted text #2 +1 lines] ", editor.text.items);

    const expanded = try editor.expandPastes(a, editor.text.items);
    try testing.expect(std.mem.startsWith(u8, expanded, lines.items));
    try testing.expect(std.mem.indexOf(u8, expanded, "[Pasted text #") == null);
    try testing.expect(std.mem.indexOf(u8, expanded, "zzzz") != null);

    // Backspace removes the trailing space first, then the placeholder token as one unit.
    _ = handleKey(testing.io, a, &editor, &menu, .backspace);
    try testing.expectEqualStrings("[Pasted text #1 +21 lines] [Pasted text #2 +1 lines]", editor.text.items);
    _ = handleKey(testing.io, a, &editor, &menu, .backspace);
    try testing.expectEqualStrings("[Pasted text #1 +21 lines] ", editor.text.items);
    // Delete from inside a placeholder removes the whole token too.
    editor.cursor = 5;
    _ = handleKey(testing.io, a, &editor, &menu, .delete);
    try testing.expectEqualStrings(" ", editor.text.items);
}

test "frame layout uses CJK cell widths and caps input length" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = LineEditor{};
    try editor.set(a, "汉字abc");
    editor.left();
    editor.left();
    const menu = Menu{};
    const frame = try renderFrame(a, "› ", &editor, &menu, 20);
    try testing.expect(std.mem.indexOf(u8, frame, "汉字") != null);
    const huge = try a.alloc(u8, MAX_INPUT_BYTES + 10);
    @memset(huge, 'z');
    try editor.set(a, huge);
    try testing.expectEqual(MAX_INPUT_BYTES, editor.text.items.len);
    editor.end();
    editor.insert(a, "more") catch {};
    try testing.expectEqual(MAX_INPUT_BYTES, editor.text.items.len);
}

test "picker renders selection and scroll position" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var items: [15]PickerItem = undefined;
    for (&items, 0..) |*it, i| it.* = .{ .label = try std.fmt.allocPrint(a, "item-{d}", .{i}), .detail = "detail" };
    const frame = try renderPicker(a, "Pick", &items, 12, 80);
    try testing.expect(std.mem.indexOf(u8, frame, "❯") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "item-12") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "13 of 15") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "item-0") == null);
}

test "choice picker renders subtitle lines and the selected row" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = [_]PickerItem{
        .{ .label = "Yes, I trust this folder", .detail = "its AGENTS.md and project skills are loaded" },
        .{ .label = "No", .detail = "its AGENTS.md and project skills are left out" },
    };
    const frame = try renderPickerWithSubtitle(a, "Do you trust the files in this folder?", "/work/repo\nEither way, commands run with your permissions", &items, 1, 100);
    try testing.expect(std.mem.indexOf(u8, frame, "Do you trust the files in this folder?") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "/work/repo") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "commands run with your permissions") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "❯ \x1b[1mNo") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "Yes, I trust this folder") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "its AGENTS.md and project skills are left out") != null);
}

test "filterable picker searches labels and details, navigates and accepts typed values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = [_]PickerItem{
        .{ .label = "gpt-6-astra", .detail = "current model" },
        .{ .label = "claude-opus-5-5", .detail = "Claude Opus" },
        .{ .label = "claude-sonnet-5-5", .detail = "Claude Sonnet" },
        .{ .label = "gemini-4-neon", .detail = "Gemini Neon" },
    };
    var picker = FilterPicker.init(&items, 0, "Use “{}”");
    defer picker.deinit(a);
    try testing.expectEqual(@as(usize, 4), picker.shownCount());
    try testing.expect(picker.hasSelection());
    try testing.expectEqual(@as(usize, 0), picker.at);

    // Case-insensitive substring search across labels; selection jumps to the first match.
    picker.appendFilter(a, "CLAUDE");
    try testing.expectEqual(@as(usize, 2), picker.shownCount());
    try testing.expectEqual(@as(usize, 1), picker.at);
    picker.move(1);
    try testing.expectEqual(@as(usize, 2), picker.at);
    picker.move(1);
    try testing.expectEqual(@as(usize, 1), picker.at);
    picker.move(-1);
    try testing.expectEqual(@as(usize, 2), picker.at);
    picker.moveHome();
    try testing.expectEqual(@as(usize, 1), picker.at);
    picker.moveEnd();
    try testing.expectEqual(@as(usize, 2), picker.at);
    const row_choice = picker.choice(a).?;
    try testing.expect(row_choice == .row);
    try testing.expectEqual(@as(usize, 2), row_choice.row);

    // Details are searchable too, and backspace edits the filter.
    picker.filter.clearRetainingCapacity();
    picker.appendFilter(a, "sonnet");
    try testing.expectEqual(@as(usize, 1), picker.shownCount());
    try testing.expectEqual(@as(usize, 2), picker.at);
    picker.backspace();
    try testing.expectEqualStrings("sonne", picker.filter.items);
    try testing.expectEqual(@as(usize, 1), picker.shownCount());
    try testing.expect(picker.hasSelection());

    // An unmatched non-empty filter becomes a typed value when allowed.
    picker.filter.clearRetainingCapacity();
    picker.appendFilter(a, "  custom-model-x  ");
    try testing.expectEqual(@as(usize, 0), picker.shownCount());
    const typed = picker.choice(a).?;
    try testing.expect(typed == .typed);
    try testing.expectEqualStrings("custom-model-x", typed.typed);
    const typed_label = (try picker.typedLabel(a)).?;
    try testing.expectEqualStrings("Use “custom-model-x”", typed_label);

    // UTF-8 filters delete one codepoint at a time.
    var utf8_picker = FilterPicker.init(&items, 0, null);
    defer utf8_picker.deinit(a);
    utf8_picker.appendCodepoint(a, '模');
    utf8_picker.appendCodepoint(a, '型');
    try testing.expectEqualStrings("模型", utf8_picker.filter.items);
    utf8_picker.backspace();
    try testing.expectEqualStrings("模", utf8_picker.filter.items);

    // A picker without typed fallback never accepts unmatched text.
    utf8_picker.filter.clearRetainingCapacity();
    utf8_picker.appendFilter(a, "no-such-model");
    try testing.expect(utf8_picker.choice(a) == null);
    try testing.expect((try utf8_picker.typedLabel(a)) == null);
}

test "filterable picker keys filter, navigate and render typed fallback" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = [_]PickerItem{
        .{ .label = "gpt-6-astra", .detail = "current model" },
        .{ .label = "claude-opus-5-5", .detail = "Claude Opus" },
        .{ .label = "claude-sonnet-5-5", .detail = "Claude Sonnet" },
        .{ .label = "gemini-4-neon", .detail = "Gemini Neon" },
    };
    var picker = FilterPicker.init(&items, 0, "Use “{}”");
    defer picker.deinit(a);
    const subtitle = "Used for this session and new ones · type a name the list does not have to use it";

    for ("claude") |ch| {
        const step = filterPickerStep(a, &picker, .{ .char = ch });
        try testing.expect(step == .keep);
    }
    try testing.expectEqualStrings("claude", picker.filter.items);
    const frame = try renderFilterPicker(a, "Choose a model", subtitle, &picker, 100);
    try testing.expect(std.mem.indexOf(u8, frame, "Choose a model") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "type a name the list does not have to use it") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "filter: claude") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "claude-opus-5-5") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "claude-sonnet-5-5") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "gpt-6-astra") == null);
    try testing.expect(std.mem.indexOf(u8, frame, "gemini-4-neon") == null);

    const moved = filterPickerStep(a, &picker, .down);
    try testing.expect(moved == .keep);
    try testing.expectEqual(@as(usize, 2), picker.at);
    const chosen = filterPickerStep(a, &picker, .enter);
    switch (chosen) {
        .choose => |picked| {
            try testing.expect(picked == .row);
            try testing.expectEqual(@as(usize, 2), picked.row);
        },
        else => return error.TestUnexpectedResult,
    }

    picker.filter.clearRetainingCapacity();
    picker.appendFilter(a, "missing");
    const no_match = try renderFilterPicker(a, "Choose a model", subtitle, &picker, 100);
    try testing.expect(std.mem.indexOf(u8, no_match, "Use “missing”") != null);
    try testing.expect(std.mem.indexOf(u8, no_match, "claude-opus-5-5") == null);
    try testing.expect(filterPickerStep(a, &picker, .escape) == .cancel);
}

test "screen painter redraws the live area in place and restores cursor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const commit = [_][]const u8{ "above", "" };
    const live = [_][]const u8{ "pending", "input", "footer" };
    const first = try paintScreenBytes(a, 0, &commit, &live, .{ .row = 1, .col = 2 }, false);
    try testing.expect(std.mem.startsWith(u8, first.bytes, "\x1b[?2026h\x1b[?25l\r\x1b[J"));
    try testing.expect(std.mem.indexOf(u8, first.bytes, "above\r\n\r\npending\r\ninput\r\nfooter") != null);
    try testing.expect(std.mem.indexOf(u8, first.bytes, "\x1b[1A\r\x1b[2C\x1b[?25h\x1b[?2026l") != null);
    try testing.expectEqual(@as(usize, 1), first.cursor_row);

    // The next frame starts by moving up only to the row the cursor was left on.
    const second = try paintScreenBytes(a, first.cursor_row, &.{}, &.{"fresh"}, null, false);
    try testing.expect(std.mem.startsWith(u8, second.bytes, "\x1b[?2026h\x1b[?25l\r\x1b[1A\x1b[Jfresh\x1b[?2026l"));
    try testing.expectEqual(@as(usize, 0), second.cursor_row);

    // After a resize the old live rows reflowed, so start from a cleared viewport.
    const reset = try paintScreenBytes(a, 1, &.{}, &live, .{ .row = 1, .col = 2 }, true);
    try testing.expect(std.mem.startsWith(u8, reset.bytes, "\x1b[?2026h\x1b[?25l\x1b[2J\x1b[H\x1b[Jpending\r\ninput\r\nfooter"));
    try testing.expectEqual(@as(usize, 1), reset.cursor_row);

    // Clearing an empty live region shows the cursor again.
    const done = try paintScreenBytes(a, 0, &commit, &.{}, null, false);
    try testing.expect(std.mem.endsWith(u8, done.bytes, "above\r\n\r\n\x1b[?25h\x1b[?2026l"));
    try testing.expectEqual(@as(usize, 0), done.cursor_row);

    const cleared = try clearScreenBytes(a, 2);
    try testing.expectEqualStrings("\r\x1b[2A\x1b[J\x1b[?25h", cleared);
}

test "input box renders reference borders, prompt, hint and stays within width" {
    const theme = render.Theme{ .mode = .true_color, .dark = true };
    const frame = try renderInputBox(testing.allocator, 40, "", 0, "Write to the model", theme, .focused);
    defer freeInputFrame(testing.allocator, frame);
    try testing.expectEqual(@as(usize, 3), frame.lines.len);
    try testing.expect(std.mem.indexOf(u8, frame.lines[0], "╭") != null);
    try testing.expect(std.mem.indexOf(u8, frame.lines[1], "│") != null);
    try testing.expect(std.mem.indexOf(u8, frame.lines[1], "› ") != null);
    try testing.expect(std.mem.indexOf(u8, frame.lines[1], "Write to the model") != null);
    try testing.expect(std.mem.indexOf(u8, frame.lines[2], "╰") != null);
    for (frame.lines) |line| {
        const clean = try render.sanitize(testing.allocator, line, 4096);
        defer testing.allocator.free(clean);
        try testing.expect(render.displayWidth(clean) <= 40);
    }
    try testing.expectEqual(@as(usize, 1), frame.cursor_row);
    try testing.expectEqual(@as(usize, 5), frame.cursor_col);

    // Wide input scrolls horizontally and places the cursor at the end of the visible window.
    const wide = try renderInputBox(testing.allocator, 20, "汉字汉字汉字", "汉字汉字汉字".len, "", theme, .focused);
    defer freeInputFrame(testing.allocator, wide);
    for (wide.lines) |line| {
        const clean = try render.sanitize(testing.allocator, line, 4096);
        defer testing.allocator.free(clean);
        try testing.expect(render.displayWidth(clean) <= 20);
    }
    try testing.expect(wide.cursor_col >= 5 and wide.cursor_col <= 20);
}

test "composer border colour tracks idle, focused, running and queued states" {
    const ThemeCase = struct { mode: render.StyleMode, dark: bool, idle: []const u8, focused: []const u8, running: []const u8, queued: []const u8 };
    const cases = [_]ThemeCase{
        .{ .mode = .true_color, .dark = true, .idle = "\x1b[38;2;68;71;78m", .focused = "\x1b[38;2;110;139;255m", .running = "\x1b[38;2;229;164;67m", .queued = "\x1b[38;2;76;195;138m" },
        .{ .mode = .basic, .dark = true, .idle = "\x1b[90m", .focused = "\x1b[94m", .running = "\x1b[33m", .queued = "\x1b[32m" },
    };
    const states = [_]ComposerState{ .idle, .focused, .running, .queued };
    for (cases) |tc| {
        const theme = render.Theme{ .mode = tc.mode, .dark = tc.dark };
        const want = [_][]const u8{ tc.idle, tc.focused, tc.running, tc.queued };
        for (states, want) |state, sgr| {
            const frame = try renderInputBox(testing.allocator, 40, "", 0, "", theme, state);
            defer freeInputFrame(testing.allocator, frame);
            for (frame.lines) |line| try testing.expect(std.mem.indexOf(u8, line, sgr) != null);
        }
    }
    // Focus reports flip the idle composer between dim gray and accent and are never typed.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = LineEditor{};
    var menu = Menu{};
    var picker = HistoryPicker{};
    var history = History.init(a);
    defer history.deinit();
    var state = DrawState{};
    var nav_at: usize = 0;
    var draft: std.ArrayList(u8) = .empty;
    defer draft.deinit(a);
    _ = processTuiKey(testing.io, a, &history, &editor, &menu, &picker, &state, &nav_at, &draft, .focus_out, false, 80, null);
    try testing.expect(!state.focused);
    try testing.expectEqual(@as(usize, 0), editor.text.items.len);
    _ = processTuiKey(testing.io, a, &history, &editor, &menu, &picker, &state, &nav_at, &draft, .focus_in, false, 80, null);
    try testing.expect(state.focused);
    try testing.expectEqual(@as(usize, 0), editor.text.items.len);
}

test "idle live frame uses the boxed input prompt and model footer" {
    const theme = render.Theme{ .mode = .true_color, .dark = true };
    const box = try renderInputBoxPrompt(testing.allocator, 60, "(reverse-i-search)`stat': ", "", 0, "", theme, .focused);
    defer freeInputFrame(testing.allocator, box);
    const box_plain = try render.sanitize(testing.allocator, box.lines[1], 4096);
    defer testing.allocator.free(box_plain);
    try testing.expect(std.mem.indexOf(u8, box_plain, "(reverse-i-search)`stat': ") != null);
    try testing.expect(std.mem.indexOf(u8, box_plain, "│") != null);
    const footer = try renderFooterLine(testing.allocator, 60, "deepseek-v4.1-flash", "max", theme);
    defer testing.allocator.free(footer);
    const footer_plain = try render.sanitize(testing.allocator, footer, 4096);
    defer testing.allocator.free(footer_plain);
    try testing.expectEqualStrings("  deepseek-v4.1-flash · max", footer_plain);
    try testing.expect(render.displayWidth(footer_plain) <= 60);
    var editor = LineEditor{};
    try editor.set(testing.allocator, "/");
    defer editor.deinit(testing.allocator);
    var menu = Menu{};
    menu.textChanged(editor.beforeCursor());
    const lines = try renderMenuLines(testing.allocator, &menu, 80, theme);
    defer {
        for (lines) |l| testing.allocator.free(l);
        testing.allocator.free(lines);
    }
    try testing.expect(lines.len > 0);
    var any_status = false;
    for (lines) |line| {
        const plain = try render.sanitize(testing.allocator, line, 4096);
        defer testing.allocator.free(plain);
        if (std.mem.indexOf(u8, plain, "/status") != null) any_status = true;
    }
    try testing.expect(any_status);
}

test "status bar shows model, effort, context percentage and cost like reference" {
    const theme = render.Theme{ .mode = .true_color, .dark = true };
    const status = StatusInfo{ .model = "deepseek-v4.1-flash", .effort = "max", .context_level = 0.42, .cost_usd = 0.12 };
    const line = try renderStatusBar(testing.allocator, 80, status, theme);
    defer testing.allocator.free(line);
    const plain = try render.sanitize(testing.allocator, line, 8192);
    defer testing.allocator.free(plain);
    try testing.expectEqual(@as(usize, 80), render.displayWidth(plain));
    try testing.expect(std.mem.startsWith(u8, plain, "  deepseek-v4.1-flash · max"));
    const model_at = std.mem.indexOf(u8, plain, "deepseek-v4.1-flash") orelse return error.TestUnexpectedResult;
    const context_at = std.mem.indexOf(u8, plain, "context ") orelse return error.TestUnexpectedResult;
    const pct_at = std.mem.indexOf(u8, plain, " 42%") orelse return error.TestUnexpectedResult;
    const cost_at = std.mem.indexOf(u8, plain, "$0.12") orelse return error.TestUnexpectedResult;
    try testing.expect(model_at < context_at and context_at < pct_at and pct_at < cost_at);
    // 42% of 16 cells rounds to 7 filled cells; the rest are faint.
    try testing.expect(std.mem.indexOf(u8, plain, "━━━━━━━─────────") != null);
    // The bar runs from the blue to violet end of reference accent gradient.
    try testing.expect(std.mem.indexOf(u8, line, "\x1b[38;2;110;139;255m━\x1b[0m") != null);

    // Narrow widths degrade like reference: 16-cell bar -> 8 -> percentage only + cost -> context only.
    const mid = try renderStatusBar(testing.allocator, 59, status, theme);
    defer testing.allocator.free(mid);
    const mid_plain = try render.sanitize(testing.allocator, mid, 8192);
    defer testing.allocator.free(mid_plain);
    try testing.expectEqual(@as(usize, 59), render.displayWidth(mid_plain));
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, mid_plain, "━"));
    try testing.expectEqual(@as(usize, 5), std.mem.count(u8, mid_plain, "─"));
    try testing.expect(std.mem.indexOf(u8, mid_plain, " 42%") != null);
    try testing.expect(std.mem.indexOf(u8, mid_plain, "$0.12") != null);

    const narrow = try renderStatusBar(testing.allocator, 40, status, theme);
    defer testing.allocator.free(narrow);
    const narrow_plain = try render.sanitize(testing.allocator, narrow, 8192);
    defer testing.allocator.free(narrow_plain);
    try testing.expectEqual(@as(usize, 40), render.displayWidth(narrow_plain));
    try testing.expect(std.mem.indexOf(u8, narrow_plain, "42% context") != null);
    try testing.expect(std.mem.indexOf(u8, narrow_plain, "$0.12") == null);
    try testing.expect(std.mem.indexOf(u8, narrow_plain, "━") == null);

    const tiny = try renderStatusBar(testing.allocator, 24, status, theme);
    defer testing.allocator.free(tiny);
    const tiny_plain = try render.sanitize(testing.allocator, tiny, 8192);
    defer testing.allocator.free(tiny_plain);
    try testing.expect(render.displayWidth(tiny_plain) <= 24);
    try testing.expect(std.mem.indexOf(u8, tiny_plain, "…") != null);
    try testing.expect(std.mem.indexOf(u8, tiny_plain, "context") == null);
    try testing.expect(std.mem.indexOf(u8, tiny_plain, "$") == null);

    // Without context/cost the model/effort label still fills the status row.
    const plain_status = StatusInfo{ .model = "deepseek-v4.1-flash", .effort = "max" };
    const bare = try renderStatusBar(testing.allocator, 60, plain_status, theme);
    defer testing.allocator.free(bare);
    const bare_plain = try render.sanitize(testing.allocator, bare, 8192);
    defer testing.allocator.free(bare_plain);
    try testing.expectEqual(@as(usize, 60), render.displayWidth(bare_plain));
    try testing.expectEqualStrings("  deepseek-v4.1-flash · max", std.mem.trimEnd(u8, bare_plain, " "));
    try testing.expect(std.mem.indexOf(u8, bare_plain, "context") == null);
}

test "status bar handles tiny context, clamping, approx cost and sanitized labels" {
    const theme = render.Theme{ .mode = .true_color, .dark = false };
    const tiny = StatusInfo{ .model = "m", .effort = "high", .context_level = 0.002, .cost_usd = 12.345, .cost_approx = true };
    const line = try renderStatusBar(testing.allocator, 80, tiny, theme);
    defer testing.allocator.free(line);
    const plain = try render.sanitize(testing.allocator, line, 8192);
    defer testing.allocator.free(plain);
    // Below 0.5% no cell is filled, and the rounded percentage is 0%.
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, plain, "━"));
    try testing.expectEqual(@as(usize, 16), std.mem.count(u8, plain, "─"));
    try testing.expect(std.mem.indexOf(u8, plain, "   0%") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "≈$12.35") != null);

    const full = StatusInfo{ .model = "bad\x1b[31mmodel", .effort = "max", .context_level = 2.0 };
    const full_line = try renderStatusBar(testing.allocator, 70, full, theme);
    defer testing.allocator.free(full_line);
    const full_plain = try render.sanitize(testing.allocator, full_line, 8192);
    defer testing.allocator.free(full_plain);
    try testing.expect(std.mem.indexOf(u8, full_plain, "badmodel") != null);
    try testing.expect(std.mem.indexOf(u8, full_plain, "31mmodel") == null);
    try testing.expect(std.mem.indexOf(u8, full_plain, "100%") != null);
    try testing.expectEqual(@as(usize, 16), std.mem.count(u8, full_plain, "━"));
}

test "status bar shows a compact workspace path that survives width degradation" {
    const theme = render.Theme{ .mode = .true_color, .dark = true };
    const status = StatusInfo{
        .model = "deepseek-v4.1-flash",
        .effort = "max",
        .workspace = "/home/rijo/Projects/Active_Projects/goHand",
        .context_level = 0.42,
        .cost_usd = 0.12,
        .hint = "? for shortcuts",
    };

    const wide = try renderStatusBar(testing.allocator, 120, status, theme);
    defer testing.allocator.free(wide);
    const wide_plain = try render.sanitize(testing.allocator, wide, 8192);
    defer testing.allocator.free(wide_plain);
    try testing.expectEqual(@as(usize, 120), render.displayWidth(wide_plain));
    try testing.expect(std.mem.indexOf(u8, wide_plain, "…/rijo/Projects/Active_Projects/goHand") != null);

    const compact = try renderStatusBar(testing.allocator, 80, status, theme);
    defer testing.allocator.free(compact);
    const compact_plain = try render.sanitize(testing.allocator, compact, 8192);
    defer testing.allocator.free(compact_plain);
    try testing.expectEqual(@as(usize, 80), render.displayWidth(compact_plain));
    try testing.expect(std.mem.indexOf(u8, compact_plain, "…/goHand") != null);
    try testing.expect(std.mem.indexOf(u8, compact_plain, "context ") != null);
    // The workspace stays visible while the hint yields space.
    try testing.expect(std.mem.indexOf(u8, compact_plain, "? for shortcuts") == null);

    const narrow = try renderStatusBar(testing.allocator, 60, status, theme);
    defer testing.allocator.free(narrow);
    const narrow_plain = try render.sanitize(testing.allocator, narrow, 8192);
    defer testing.allocator.free(narrow_plain);
    try testing.expectEqual(@as(usize, 60), render.displayWidth(narrow_plain));
    try testing.expect(std.mem.indexOf(u8, narrow_plain, "…/goHand") != null);
    try testing.expect(std.mem.indexOf(u8, narrow_plain, "42% context") != null);

    const tight = try renderStatusBar(testing.allocator, 40, status, theme);
    defer testing.allocator.free(tight);
    const tight_plain = try render.sanitize(testing.allocator, tight, 8192);
    defer testing.allocator.free(tight_plain);
    try testing.expect(render.displayWidth(tight_plain) <= 40);
    try testing.expect(std.mem.indexOf(u8, tight_plain, "…/goHand") != null);

    const short = StatusInfo{ .model = "m", .effort = "high", .workspace = "/tmp/demo/project", .hint = "? for shortcuts" };
    const hint_line = try renderStatusBar(testing.allocator, 40, short, theme);
    defer testing.allocator.free(hint_line);
    const hint_plain = try render.sanitize(testing.allocator, hint_line, 4096);
    defer testing.allocator.free(hint_plain);
    try testing.expectEqual(@as(usize, 40), render.displayWidth(hint_plain));
    try testing.expect(std.mem.indexOf(u8, hint_plain, "/tmp/demo/project") != null);
    try testing.expect(std.mem.indexOf(u8, hint_plain, "? for shortcuts") == null);

    // Paths are abbreviated at component boundaries or by keeping the basename tail, never split
    // through UTF-8 cells.
    const tail = try fitWorkspacePath(testing.allocator, "/tmp/zhand-conf-tui5-work-abc123", 12);
    defer testing.allocator.free(tail);
    try testing.expect(render.displayWidth(tail) <= 12);
    try testing.expect(std.mem.startsWith(u8, tail, "…/"));
    try testing.expect(std.mem.indexOf(u8, tail, "abc123") != null);
    const comps = try fitWorkspacePath(testing.allocator, "/a/b/c", 5);
    defer testing.allocator.free(comps);
    try testing.expectEqualStrings("…/b/c", comps);
    const trimmed = try fitWorkspacePath(testing.allocator, "/work/project/", 30);
    defer testing.allocator.free(trimmed);
    try testing.expectEqualStrings("/work/project", trimmed);

    const workspace_only = styleStatus(.{ .status = .{ .workspace = "/tmp/demo/project" } });
    try testing.expectEqualStrings("/tmp/demo/project", workspace_only.workspace);

    const dirty = StatusInfo{ .model = "m", .effort = "high", .workspace = "bad\x1b[31m/proj\nX" };
    const dirty_line = try renderStatusBar(testing.allocator, 80, dirty, theme);
    defer testing.allocator.free(dirty_line);
    const dirty_plain = try render.sanitize(testing.allocator, dirty_line, 4096);
    defer testing.allocator.free(dirty_plain);
    try testing.expect(std.mem.indexOf(u8, dirty_plain, "bad/proj X") != null);
    try testing.expect(std.mem.indexOf(u8, dirty_line, "31m") == null);
    try testing.expect(std.mem.indexOfScalar(u8, dirty_plain, '\n') == null);
}

test "FileIndex ranks @ matches, skips generated trees and caches the scan" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const fsu = @import("fsutil.zig");
    const root = try std.fmt.allocPrint(a, "/tmp/zhand-fi-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    defer fsu.removeTree(io, root);
    const rels = [_][]const u8{
        "src/main.rs",        "src/tui/mod.rs",        "README.md",
        "docs/读我.md",
        "node_modules/x.js",  "build/out.txt",         "dist/app.js",
        ".hidden/secret.txt", "src/__pycache__/m.pyc",
    };
    for (rels) |rel| try fsu.writeFile(io, a, try std.fs.path.join(a, &.{ root, rel }), "", null);

    var idx = FileIndex.init(io, a, root);
    defer idx.deinit();
    var out: [30]FileIndex.Match = undefined;

    try testing.expectEqual(@as(usize, 2), idx.matches("src/m", &out));
    try testing.expectEqualStrings("src/main.rs", out[0].path);
    try testing.expect(!out[0].is_dir);
    try testing.expectEqualStrings("src/tui/mod.rs", out[1].path);

    try testing.expectEqual(@as(usize, 1), idx.matches("mod", &out));
    try testing.expectEqualStrings("src/tui/mod.rs", out[0].path);
    try testing.expectEqual(@as(usize, 1), idx.matches("读", &out));
    try testing.expectEqualStrings("docs/读我.md", out[0].path);
    try testing.expectEqual(@as(usize, 2), idx.matches("tui", out[0..2]));
    try testing.expectEqualStrings("src/tui/", out[0].path);
    try testing.expect(out[0].is_dir);
    try testing.expectEqualStrings("src/tui/mod.rs", out[1].path);
    try testing.expectEqual(@as(usize, 5), idx.matches("", out[0..5]));

    // Generated, hidden-directory and dependency trees are not suggested.
    try testing.expectEqual(@as(usize, 0), idx.matches("x.js", &out));
    try testing.expectEqual(@as(usize, 0), idx.matches("out", &out));
    try testing.expectEqual(@as(usize, 0), idx.matches("app", &out));
    try testing.expectEqual(@as(usize, 0), idx.matches("secret", &out));
    try testing.expectEqual(@as(usize, 0), idx.matches("m.pyc", &out));

    // The scan is cached for 15 seconds until explicitly invalidated or the root changes.
    try fsu.writeFile(io, a, try std.fs.path.join(a, &.{ root, "newfile.txt" }), "", null);
    try testing.expectEqual(@as(usize, 0), idx.matches("newfile", &out));
    idx.loaded = false;
    try testing.expectEqual(@as(usize, 1), idx.matches("newfile", &out));
    try testing.expectEqualStrings("newfile.txt", out[0].path);
}

test "FileIndex uses git ls-files when the root is a repository" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const fsu = @import("fsutil.zig");
    const root = try std.fmt.allocPrint(a, "/tmp/zhand-figit-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    defer fsu.removeTree(io, root);
    fsu.makePath(io, root);
    switch (gitutil.ok(io, a, root, &.{ "init", "-q" }, 4096)) {
        .ok => {},
        .err => |m| {
            std.debug.print("git unavailable: {s}\n", .{m});
            return error.SkipZigTest;
        },
    }
    try fsu.writeFile(io, a, try std.fs.path.join(a, &.{ root, ".gitignore" }), "ignored.log\nnode_modules/\n", null);
    try fsu.writeFile(io, a, try std.fs.path.join(a, &.{ root, "src/tracked.rs" }), "", null);
    try fsu.writeFile(io, a, try std.fs.path.join(a, &.{ root, "new.txt" }), "", null);
    try fsu.writeFile(io, a, try std.fs.path.join(a, &.{ root, "ignored.log" }), "", null);
    try fsu.writeFile(io, a, try std.fs.path.join(a, &.{ root, "node_modules/x.js" }), "", null);
    _ = gitutil.ok(io, a, root, &.{ "add", ".gitignore", "src/tracked.rs" }, 4096);

    var idx = FileIndex.init(io, a, root);
    defer idx.deinit();
    var out: [30]FileIndex.Match = undefined;
    try testing.expectEqual(@as(usize, 1), idx.matches("tracked", &out));
    try testing.expectEqualStrings("src/tracked.rs", out[0].path);
    try testing.expectEqual(@as(usize, 1), idx.matches("new", &out));
    try testing.expectEqualStrings("new.txt", out[0].path);
    try testing.expectEqual(@as(usize, 0), idx.matches("ignored", &out));
    try testing.expectEqual(@as(usize, 0), idx.matches("x.js", &out));
}

test "mention menu filters, navigates, drills into folders and accepts files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const fsu = @import("fsutil.zig");
    const root = try std.fmt.allocPrint(a, "/tmp/zhand-mention-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    defer fsu.removeTree(io, root);
    for ([_][]const u8{ "src/main.rs", "src/tui/mod.rs", "README.md", "docs/读我.md" }) |rel| {
        try fsu.writeFile(io, a, try std.fs.path.join(a, &.{ root, rel }), "", null);
    }
    var idx = FileIndex.init(io, a, root);
    defer idx.deinit();
    var menu = Menu{ .files = &idx };
    var editor = LineEditor{};

    try editor.set(a, "@");
    menu.textChanged(editor.beforeCursor());
    try testing.expect(menu.visible());
    try testing.expectEqual(MenuKind.mention, menu.kind);
    try testing.expectEqualStrings("src/", menu.currentMention().?.path);
    try testing.expect(menu.currentMention().?.is_dir);

    // Navigation wraps over the suggestion list; Up/Down/Ctrl-P/Ctrl-N use the same path.
    menu.up();
    try testing.expectEqual(menu.len - 1, menu.at);
    menu.down();
    try testing.expectEqual(@as(usize, 0), menu.at);
    try testing.expectEqualStrings("src/", menu.currentMention().?.path);

    // Accepting a folder keeps the menu open on that folder's contents.
    _ = try menu.acceptEntry(a, &editor, false);
    try testing.expectEqualStrings("@src/", editor.text.items);
    try testing.expect(menu.visible());
    try testing.expectEqual(MenuKind.mention, menu.kind);
    try testing.expectEqualStrings("src/tui/", menu.currentMention().?.path);
    _ = try menu.acceptEntry(a, &editor, false);
    try testing.expectEqualStrings("@src/tui/", editor.text.items);
    try testing.expectEqualStrings("src/tui/mod.rs", menu.currentMention().?.path);

    // Accepting a file inserts a separating space and closes the menu.
    _ = try menu.acceptEntry(a, &editor, false);
    try testing.expectEqualStrings("@src/tui/mod.rs ", editor.text.items);
    try testing.expect(!menu.visible());

    // In the middle of a line only the @ token before the cursor is replaced.
    try editor.set(a, "check @REA please");
    editor.cursor = "check @REA".len;
    menu.textChanged(editor.beforeCursor());
    try testing.expectEqualStrings("README.md", menu.currentMention().?.path);
    const action = handleKey(io, a, &editor, &menu, Key.enter);
    switch (action) {
        .edit => {},
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqualStrings("check @README.md please", editor.text.items);
    try testing.expect(!menu.visible());
    // A second Enter now submits the completed mention.
    switch (handleKey(io, a, &editor, &menu, Key.enter)) {
        .submit => |text| try testing.expectEqualStrings("check @README.md please", text),
        else => return error.TestUnexpectedResult,
    }
}

test "mention menu only opens for an @ word and renders paths/folders safely" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const fsu = @import("fsutil.zig");
    const root = try std.fmt.allocPrint(a, "/tmp/zhand-mention2-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    defer fsu.removeTree(io, root);
    for ([_][]const u8{
        "src/main.rs",           "README.md",
        "very-long-name-00.txt", "very-long-name-01.txt",
        "very-long-name-02.txt", "very-long-name-03.txt",
        "very-long-name-04.txt", "very-long-name-05.txt",
        "very-long-name-06.txt", "very-long-name-07.txt",
        "very-long-name-08.txt", "very-long-name-09.txt",
    }) |rel| {
        try fsu.writeFile(io, a, try std.fs.path.join(a, &.{ root, rel }), "", null);
    }
    var idx = FileIndex.init(io, a, root);
    defer idx.deinit();
    var menu = Menu{ .files = &idx };
    var editor = LineEditor{};

    try editor.set(a, "user@example.com");
    menu.textChanged(editor.beforeCursor());
    try testing.expect(!menu.visible());

    try editor.set(a, "look @sr");
    menu.textChanged(editor.beforeCursor());
    try testing.expect(menu.visible());
    try testing.expectEqual(MenuKind.mention, menu.kind);

    // A completed word after whitespace is not a mention any more.
    try editor.set(a, "@src/ ");
    menu.textChanged(editor.beforeCursor());
    try testing.expect(!menu.visible());

    // Slash commands still take priority; a space then @ opens mentions.
    try editor.set(a, "/@sr");
    menu.textChanged(editor.beforeCursor());
    try testing.expect(!menu.visible());
    try testing.expectEqual(MenuKind.none, menu.kind);
    try editor.set(a, "/status @sr");
    menu.textChanged(editor.beforeCursor());
    try testing.expect(menu.visible());
    try testing.expectEqual(MenuKind.mention, menu.kind);

    // Escape closes; typing reopens; render shows paths, selection, folder rows and scroll count.
    try editor.set(a, "@");
    menu.textChanged(editor.beforeCursor());
    try testing.expect(menu.visible());
    menu.close();
    try testing.expect(!menu.visible());
    editor.insert(a, "s") catch {};
    menu.textChanged(editor.beforeCursor());
    try testing.expect(menu.visible());

    try editor.set(a, "@");
    menu.textChanged(editor.beforeCursor());
    const theme = render.Theme{ .mode = .true_color, .dark = true };
    const lines = try renderMenuLines(testing.allocator, &menu, 80, theme);
    defer {
        for (lines) |l| testing.allocator.free(l);
        testing.allocator.free(lines);
    }
    try testing.expect(lines.len > 0);
    var saw_src = false;
    var saw_main = false;
    var saw_folder = false;
    var saw_more = false;
    for (lines) |line| {
        const plain = try render.sanitize(testing.allocator, line, 4096);
        defer testing.allocator.free(plain);
        try testing.expect(render.displayWidth(plain) <= 80);
        if (std.mem.indexOf(u8, plain, "src/") != null) saw_src = true;
        if (std.mem.indexOf(u8, plain, "src/main.rs") != null) saw_main = true;
        if (std.mem.indexOf(u8, plain, "folder") != null) saw_folder = true;
        if (std.mem.indexOf(u8, plain, "↑↓ for more") != null) saw_more = true;
    }
    try testing.expect(saw_src and saw_main and saw_folder and saw_more);

    // Untrusted file names are sanitized before appearing in the dropdown.
    var raw_menu = Menu{ .kind = .mention, .len = 1, .at = 0 };
    raw_menu.mentions[0] = .{ .path = "bad\x1b[31mname.txt", .is_dir = false };
    const raw_lines = try renderMenuLines(testing.allocator, &raw_menu, 60, theme);
    defer {
        for (raw_lines) |l| testing.allocator.free(l);
        testing.allocator.free(raw_lines);
    }
    const safe = try render.sanitize(testing.allocator, raw_lines[0], 4096);
    defer testing.allocator.free(safe);
    try testing.expect(std.mem.indexOf(u8, safe, "badname.txt") != null);
    try testing.expect(std.mem.indexOf(u8, safe, "31mname") == null);
}

test "key parser matches reference newline, word motion, alt and OSC sequences" {
    var p = KeyParser{};
    defer p.deinit();
    p.feed("a\r");
    try testing.expectEqual(Key{ .char = 'a' }, p.next(false).?);
    try testing.expectEqual(Key.enter, p.next(false).?);

    p.feed("\x1b[A\x1b[1;5C\x1b[3~");
    try testing.expectEqual(Key.up, p.next(false).?);
    try testing.expectEqual(Key.word_right, p.next(false).?);
    try testing.expectEqual(Key.delete, p.next(false).?);

    p.feed("\x1b\r\x1b[13;2u\x1b[27;2;13~");
    try testing.expectEqual(Key.newline, p.next(false).?);
    try testing.expectEqual(Key.newline, p.next(false).?);
    try testing.expectEqual(Key.newline, p.next(false).?);

    p.feed("\x1bOD\x1b[1;3D\x1bOC\x1b[1;7C");
    try testing.expectEqual(Key.left, p.next(false).?);
    try testing.expectEqual(Key.word_left, p.next(false).?);
    try testing.expectEqual(Key.right, p.next(false).?);
    try testing.expectEqual(Key.word_right, p.next(false).?);

    p.feed("\x1b[Z\x1b[5~\x1b[6~");
    try testing.expectEqual(Key.backtab, p.next(false).?);
    try testing.expectEqual(Key.page_up, p.next(false).?);
    try testing.expectEqual(Key.page_down, p.next(false).?);

    p.feed("\x1bb\x1bf\x1b\x7f\x1bp\x1bP");
    try testing.expectEqual(Key.word_left, p.next(false).?);
    try testing.expectEqual(Key.word_right, p.next(false).?);
    try testing.expectEqual(Key.alt_backspace, p.next(false).?);
    try testing.expectEqual(Key{ .alt = 'p' }, p.next(false).?);
    try testing.expectEqual(Key{ .alt = 'P' }, p.next(false).?);

    p.feed("\x1b]11;rgb:0/0/0\x07x\x1b]11;rgb:0/0/0\x1b\\y");
    try testing.expectEqual(Key{ .char = 'x' }, p.next(false).?);
    try testing.expectEqual(Key{ .char = 'y' }, p.next(false).?);

    p.feed("\x08\x01\x02\x05\x06\x07\x0f\x1a\x0a");
    try testing.expectEqual(Key.ctrl_h, p.next(false).?);
    try testing.expectEqual(Key.ctrl_a, p.next(false).?);
    try testing.expectEqual(Key.ctrl_b, p.next(false).?);
    try testing.expectEqual(Key.ctrl_e, p.next(false).?);
    try testing.expectEqual(Key.ctrl_f, p.next(false).?);
    try testing.expectEqual(Key.ctrl_g, p.next(false).?);
    try testing.expectEqual(Key.ctrl_o, p.next(false).?);
    try testing.expectEqual(Key.ctrl_z, p.next(false).?);
    try testing.expectEqual(Key.newline, p.next(false).?);

    p.feed("\x1b\x1b");
    try testing.expectEqual(Key.escape, p.next(false).?);
    try testing.expectEqual(Key.escape, p.next(true).?);

    // Terminal focus reports (CSI ? 1004) become focus keys; CSI Ps I tabulation is skipped.
    p.feed("\x1b[I\x1b[Oa\x1b[3I");
    try testing.expectEqual(Key.focus_in, p.next(false).?);
    try testing.expectEqual(Key.focus_out, p.next(false).?);
    try testing.expectEqual(Key{ .char = 'a' }, p.next(false).?);
    try testing.expect(p.next(false) == null);
}

test "line editor matches reference multiline layout, vertical motion, words and kills" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var e = LineEditor{};

    try e.set(a, "一二三四五");
    {
        const l = try e.layout(a, 4);
        defer a.free(l.rows);
        try testing.expectEqual(@as(usize, 3), l.rows.len);
        try testing.expectEqualStrings("五", e.text.items[l.rows[2].start..l.rows[2].end]);
        try testing.expectEqual(@as(usize, 2), l.cursor_row);
        try testing.expectEqual(@as(usize, 2), l.cursor_col);
    }
    try e.set(a, "abcd");
    {
        const l = try e.layout(a, 4);
        defer a.free(l.rows);
        try testing.expectEqual(@as(usize, 2), l.rows.len);
        try testing.expectEqual(@as(usize, 1), l.cursor_row);
        try testing.expectEqual(@as(usize, 0), l.cursor_col);
    }
    try e.set(a, "abcdef\n中文字");
    try testing.expect(e.vertical(false, 20));
    try testing.expectEqualStrings("abcdef", e.beforeCursor());
    try testing.expect(e.vertical(true, 20));
    try testing.expectEqualStrings("abcdef\n中文字", e.beforeCursor());
    e.home();
    e.right();
    try testing.expect(e.vertical(false, 20));
    try testing.expectEqualStrings("ab", e.beforeCursor());
    try testing.expect(!e.vertical(false, 20));

    try e.set(a, "git commit -m");
    e.deleteWordBefore();
    try testing.expectEqualStrings("git commit -", e.text.items);
    e.wordLeft();
    try testing.expectEqualStrings("git ", e.beforeCursor());
    e.killToEnd();
    try testing.expectEqualStrings("git ", e.text.items);
    e.killToStart();
    try testing.expectEqualStrings("", e.text.items);

    // Home/End and kills are line-scoped in a multiline buffer.
    try e.set(a, "one\ntwo\nthree");
    e.cursor = 5;
    e.home();
    try testing.expectEqual(@as(usize, 4), e.cursor);
    e.end();
    try testing.expectEqual(@as(usize, 7), e.cursor);
    try e.set(a, "one\ntwo\nthree");
    e.cursor = 6;
    e.killToEnd();
    try testing.expectEqualStrings("one\ntw\nthree", e.text.items);
    try e.set(a, "one\ntwo\nthree");
    e.cursor = 6;
    e.killToStart();
    try testing.expectEqualStrings("one\no\nthree", e.text.items);
}

test "enter continues on a backslash and newline inserts a line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = LineEditor{};
    var menu = Menu{};
    try editor.set(a, "echo \\");
    const cont = handleKey(testing.io, a, &editor, &menu, .enter);
    try testing.expect(cont == .edit);
    try testing.expectEqualStrings("echo \n", editor.text.items);
    editor.insert(a, "tail") catch unreachable;
    const act = handleKey(testing.io, a, &editor, &menu, .newline);
    try testing.expect(act == .edit);
    try testing.expectEqualStrings("echo \ntail\n", editor.text.items);
    const sent = handleKey(testing.io, a, &editor, &menu, .enter);
    switch (sent) {
        .submit => |text| try testing.expectEqualStrings("echo \ntail\n", text),
        else => return error.TestUnexpectedResult,
    }
}

test "history picker filters, navigates and selects sent input" {
    const a = testing.allocator;
    var history = History.init(a);
    defer history.deinit();
    try history.add("first");
    try history.add("second stat");
    try history.add("first");
    try history.add("third");
    var picker = HistoryPicker{};
    defer picker.deinit(a);
    try testing.expect(picker.open(&history));
    try testing.expectEqual(@as(usize, 3), picker.rows_len);
    try testing.expectEqualStrings("third", history.entry(picker.rows[0]));
    try testing.expectEqualStrings("first", history.entry(picker.rows[1]));
    try testing.expectEqualStrings("second stat", history.entry(picker.rows[2]));

    try picker.filter.appendSlice(a, "stat");
    var shown: [MAX_HISTORY]usize = undefined;
    try testing.expectEqual(@as(usize, 1), picker.shownRows(&history, &shown));
    picker.move(&history, 1);
    try testing.expectEqualStrings("second stat", picker.selected(&history).?);
    picker.filter.clearRetainingCapacity();
    picker.move(&history, -1);
    try testing.expectEqualStrings("first", picker.selected(&history).?);
    picker.close();
    try testing.expect(!picker.active);
}

test "multiline input box, shortcut help and hinted status bar render within width" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const theme = render.Theme{ .mode = .true_color, .dark = true };
    const text = "first line\nsecond line";
    const frame = try renderInputBoxPrompt(a, 40, "› ", text, text.len, "", theme, .focused);
    try testing.expectEqual(@as(usize, 4), frame.lines.len);
    try testing.expectEqual(@as(usize, 2), frame.cursor_row);
    const all = try std.mem.concat(a, u8, frame.lines);
    const plain = try render.sanitize(a, all, 4096);
    try testing.expect(std.mem.indexOf(u8, plain, "first line") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "second line") != null);
    for (frame.lines) |line| {
        const clean = try render.sanitize(a, line, 4096);
        try testing.expect(render.displayWidth(clean) <= 40);
    }

    const help = try renderHelpLines(a, 80, 12, theme);
    defer render.freeLines(a, help);
    var joined: std.ArrayList(u8) = .empty;
    for (help) |line| try joined.appendSlice(a, line);
    const help_plain = try render.sanitize(a, joined.items, 8192);
    for ([_][]const u8{ "alt+enter", "new line", "ctrl+r", "search history", "ctrl+g", "alt+p", "ctrl+o", "ctrl+z", "ctrl+c", "ctrl+d", "\\ enter" }) |needle| {
        try testing.expect(std.mem.indexOf(u8, help_plain, needle) != null);
    }

    const status = StatusInfo{ .model = "m", .effort = "high", .hint = "? for shortcuts" };
    const line = try renderStatusBar(a, 80, status, theme);
    const status_plain = try render.sanitize(a, line, 4096);
    try testing.expect(std.mem.indexOf(u8, status_plain, "? for shortcuts") != null);
    try testing.expectEqual(@as(usize, 80), render.displayWidth(status_plain));
}

test "handleKey maps reference navigation, word and kill shortcuts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = LineEditor{};
    var menu = Menu{};

    try editor.set(a, "git commit -m");
    _ = handleKey(testing.io, a, &editor, &menu, .ctrl_w);
    try testing.expectEqualStrings("git commit -", editor.text.items);
    _ = handleKey(testing.io, a, &editor, &menu, .ctrl_a);
    try testing.expectEqual(@as(usize, 0), editor.cursor);
    _ = handleKey(testing.io, a, &editor, &menu, .word_left);
    try testing.expectEqual(@as(usize, 0), editor.cursor);
    _ = handleKey(testing.io, a, &editor, &menu, .word_right);
    try testing.expectEqual(@as(usize, 3), editor.cursor);
    _ = handleKey(testing.io, a, &editor, &menu, .ctrl_e);
    try testing.expectEqual(editor.text.items.len, editor.cursor);
    _ = handleKey(testing.io, a, &editor, &menu, .alt_backspace);
    try testing.expectEqualStrings("git ", editor.text.items);

    try editor.set(a, "ab");
    _ = handleKey(testing.io, a, &editor, &menu, .ctrl_h);
    try testing.expectEqualStrings("a", editor.text.items);
    try editor.set(a, "abc def");
    editor.cursor = 4;
    _ = handleKey(testing.io, a, &editor, &menu, .ctrl_u);
    try testing.expectEqualStrings("def", editor.text.items);
    try editor.set(a, "abc\ndef");
    editor.cursor = 1;
    _ = handleKey(testing.io, a, &editor, &menu, .ctrl_k);
    try testing.expectEqualStrings("a\ndef", editor.text.items);
    _ = handleKey(testing.io, a, &editor, &menu, .ctrl_b);
    _ = handleKey(testing.io, a, &editor, &menu, .ctrl_f);
    _ = handleKey(testing.io, a, &editor, &menu, .home);
    try testing.expectEqual(@as(usize, 0), editor.cursor);
    _ = handleKey(testing.io, a, &editor, &menu, .end);
    try testing.expectEqual(@as(usize, 1), editor.cursor);
}

test "live turn composer edits, submits, unqueues, interrupts and expands" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = LineEditor{};
    defer editor.deinit(a);
    var menu = Menu{};
    var history = History.init(a);
    defer history.deinit();
    var nav_at: usize = 0;
    var draft: std.ArrayList(u8) = .empty;
    defer draft.deinit(a);
    const cells: usize = 20;

    for ("queued note") |ch| {
        try testing.expectEqual(LiveKeyAction.edit, handleLiveKey(a, &editor, &menu, &history, &nav_at, &draft, .{ .char = ch }, cells, false));
    }
    try testing.expectEqualStrings("queued note", editor.text.items);
    try testing.expectEqual(LiveKeyAction.submit, handleLiveKey(a, &editor, &menu, &history, &nav_at, &draft, .enter, cells, false));
    try testing.expectEqual(LiveKeyAction.expand_last, handleLiveKey(a, &editor, &menu, &history, &nav_at, &draft, .ctrl_o, cells, false));

    editor.clear();
    try testing.expectEqual(LiveKeyAction.retrieve_queued, handleLiveKey(a, &editor, &menu, &history, &nav_at, &draft, .up, cells, true));
    // With no queued message, Up is an ordinary edit key (history/vertical navigation).
    try testing.expectEqual(LiveKeyAction.edit, handleLiveKey(a, &editor, &menu, &history, &nav_at, &draft, .up, cells, false));
    try testing.expectEqual(LiveKeyAction.escape_pressed, handleLiveKey(a, &editor, &menu, &history, &nav_at, &draft, .escape, cells, false));
    try testing.expectEqual(LiveKeyAction.interrupt, handleLiveKey(a, &editor, &menu, &history, &nav_at, &draft, .ctrl_c, cells, false));

    // Bracketed paste inserts normalized multiline text in one key.
    try testing.expectEqual(LiveKeyAction.edit, handleLiveKey(a, &editor, &menu, &history, &nav_at, &draft, .{ .paste = .{ .text = "a\r\nb" } }, cells, false));
    try testing.expectEqualStrings("a b", editor.text.items);
    // A trailing backslash continues the line instead of submitting.
    try testing.expectEqual(LiveKeyAction.edit, handleLiveKey(a, &editor, &menu, &history, &nav_at, &draft, .{ .char = '\\' }, cells, false));
    try testing.expectEqual(LiveKeyAction.edit, handleLiveKey(a, &editor, &menu, &history, &nav_at, &draft, .enter, cells, false));
    try testing.expectEqualStrings("a b\n", editor.text.items);
}

test "key parser and idle composer handle Ctrl-V clipboard image paste" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var parser = KeyParser{};
    defer parser.deinit();
    parser.feed("\x16");
    const parsed = parser.next(false) orelse return error.TestUnexpectedResult;
    try testing.expect(parsed == .ctrl_v);

    var editor = LineEditor{};
    defer editor.deinit(a);
    try editor.set(a, "see ");
    var menu = Menu{};
    var history = History.init(a);
    defer history.deinit();
    var picker = HistoryPicker{};
    defer picker.deinit(a);
    var state = DrawState{};
    defer state.deinit(a);
    var nav_at: usize = 0;
    var draft: std.ArrayList(u8) = .empty;
    defer draft.deinit(a);
    var dummy: u8 = 0;

    const Host = struct {
        var result: PasteImageResult = .{ .token = "[Image #1] " };
        fn paste(_: *anyopaque) PasteImageResult {
            return result;
        }
    };
    const host = PasteImage{ .ctx = &dummy, .paste = Host.paste };
    _ = processTuiKey(testing.io, a, &history, &editor, &menu, &picker, &state, &nav_at, &draft, .ctrl_v, false, 80, host);
    try testing.expectEqualStrings("see [Image #1] ", editor.text.items);

    Host.result = .{ .message = "No image on the clipboard (Ctrl-V pastes an image)" };
    _ = processTuiKey(testing.io, a, &history, &editor, &menu, &picker, &state, &nav_at, &draft, .ctrl_v, false, 80, host);
    try testing.expect(std.mem.indexOf(u8, state.activeFlash().?, "No image on the clipboard") != null);
}

test "status bar keeps long flashes visible by truncating the hint" {
    const theme = render.Theme{ .mode = .true_color, .dark = true };
    const status = StatusInfo{
        .model = "fake-model",
        .effort = "high",
        .workspace = "/tmp/zhand-conf-clip-work-4cb775e1ed11",
        .hint = "No image on the clipboard (Ctrl-V pastes an image)",
        .hint_accent = true,
    };
    const line = try renderStatusBar(testing.allocator, 100, status, theme);
    defer testing.allocator.free(line);
    const plain = try render.sanitize(testing.allocator, line, 8192);
    defer testing.allocator.free(plain);
    try testing.expectEqual(@as(usize, 100), render.displayWidth(plain));
    try testing.expect(std.mem.indexOf(u8, plain, "No image on the clipboard") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "…") != null);
}
