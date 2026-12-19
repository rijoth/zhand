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
    .{ .name = "/session", .description = "show this session's directory" },
    .{ .name = "/sessions", .description = "switch to another session in this folder" },
    .{ .name = "/compact", .description = "compact the context now" },
    .{ .name = "/thinking", .description = "show reasoning summaries: titles, full or off", .takes_arg = true },
    .{ .name = "/diff", .description = "show files changed since your last message" },
    .{ .name = "/undo", .description = "put files back as they were before your last message" },
    .{ .name = "/branch", .description = "branch this conversation into a new session" },
    .{ .name = "/attach", .description = "attach an image file or data URL to the next message", .takes_arg = true },
    .{ .name = "/race", .description = "experimental race: pick, review, cancel or apply", .takes_arg = true },
    .{ .name = "/login", .description = "sign in, or save an API key for a provider/service", .takes_arg = true },
    .{ .name = "/logout", .description = "sign out or remove a saved API key", .takes_arg = true },
    .{ .name = "/quit", .description = "leave the session (also /exit)" },
};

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

/// Project files and folders for `@` suggestions (Orig's `FileIndex`). `root` is borrowed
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

/// The single-line input buffer: bytes with a UTF-8 boundary cursor.
pub const LineEditor = struct {
    text: std.ArrayList(u8) = .empty,
    cursor: usize = 0,

    pub fn deinit(self: *LineEditor, a: Allocator) void {
        self.text.deinit(a);
    }

    pub fn clear(self: *LineEditor) void {
        self.text.clearRetainingCapacity();
        self.cursor = 0;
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
    }

    pub fn replaceRange(self: *LineEditor, a: Allocator, start: usize, stop: usize, s: []const u8) !void {
        const stop_clamped = @max(stop, start);
        try self.text.replaceRange(a, start, stop_clamped - start, s);
        self.cursor = start + s.len;
    }

    pub fn backspace(self: *LineEditor) void {
        if (self.cursor == 0) return;
        const start = prevBoundary(self.text.items, self.cursor);
        self.text.replaceRangeAssumeCapacity(start, self.cursor - start, "");
        self.cursor = start;
    }

    pub fn delete(self: *LineEditor) void {
        if (self.cursor >= self.text.items.len) return;
        const stop = nextBoundary(self.text.items, self.cursor);
        self.text.replaceRangeAssumeCapacity(self.cursor, stop - self.cursor, "");
    }

    pub fn deleteWordBefore(self: *LineEditor) void {
        var i = self.cursor;
        while (i > 0 and std.ascii.isWhitespace(self.text.items[i - 1])) i -= 1;
        while (i > 0 and !std.ascii.isWhitespace(self.text.items[i - 1])) i -= 1;
        self.text.replaceRangeAssumeCapacity(i, self.cursor - i, "");
        self.cursor = i;
    }

    pub fn killToStart(self: *LineEditor) void {
        self.text.replaceRangeAssumeCapacity(0, self.cursor, "");
        self.cursor = 0;
    }

    pub fn killToEnd(self: *LineEditor) void {
        self.text.shrinkRetainingCapacity(self.cursor);
    }

    pub fn left(self: *LineEditor) void {
        self.cursor = prevBoundary(self.text.items, self.cursor);
    }

    pub fn right(self: *LineEditor) void {
        self.cursor = nextBoundary(self.text.items, self.cursor);
    }

    pub fn home(self: *LineEditor) void {
        self.cursor = 0;
    }

    pub fn end(self: *LineEditor) void {
        self.cursor = self.text.items.len;
    }
};

pub const Key = union(enum) {
    char: u21,
    enter,
    tab,
    backspace,
    delete,
    escape,
    up,
    down,
    left,
    right,
    home,
    end,
    ctrl_c,
    ctrl_d,
    ctrl_u,
    ctrl_k,
    ctrl_w,
    ctrl_l,
    ctrl_p,
    ctrl_n,
    ctrl_r,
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
/// Bracketed paste payloads are accumulated up to `MAX_PASTE_BYTES` and returned as one key;
/// pasted newlines therefore never submit the input prematurely.
pub const KeyParser = struct {
    pub const MAX_PASTE_BYTES: usize = 16384;

    buf: [KeyParser.MAX_PASTE_BYTES + 128]u8 = undefined,
    len: usize = 0,
    paste_active: bool = false,
    paste_buf: [MAX_PASTE_BYTES]u8 = undefined,
    paste_len: usize = 0,
    paste_truncated: bool = false,

    pub fn feed(self: *KeyParser, bytes: []const u8) void {
        // A large paste arriving in one chunk is handled directly so its start marker is never
        // evicted from the fixed parse window.
        if (self.len == 0 and !self.paste_active and bytes.len > self.buf.len and std.mem.startsWith(u8, bytes, PASTE_START)) {
            const payload = bytes[PASTE_START.len..];
            self.paste_len = 0;
            self.paste_truncated = false;
            if (std.mem.indexOf(u8, payload, PASTE_END)) |rel| {
                self.paste_active = true;
                self.appendPaste(payload[0..rel]);
                const trailing = payload[rel + PASTE_END.len ..];
                @memcpy(self.buf[0..PASTE_END.len], PASTE_END);
                self.len = PASTE_END.len;
                if (trailing.len > 0) self.feed(trailing);
            } else {
                self.paste_active = true;
                const keep = KeyParser.endPrefixLen(payload);
                self.appendPaste(payload[0 .. payload.len - keep]);
                @memcpy(self.buf[0..keep], payload[payload.len - keep ..]);
                self.len = keep;
            }
            return;
        }
        if (bytes.len >= self.buf.len) {
            @memcpy(&self.buf, bytes[bytes.len - self.buf.len ..]);
            self.len = self.buf.len;
            return;
        }
        const room = self.buf.len - self.len;
        if (bytes.len > room) {
            const keep = self.buf.len - bytes.len;
            std.mem.copyForwards(u8, self.buf[0..keep], self.buf[self.len - keep .. self.len]);
            self.len = keep;
        }
        @memcpy(self.buf[self.len .. self.len + bytes.len], bytes);
        self.len += bytes.len;
    }

    pub fn pending(self: *const KeyParser) bool {
        return self.len > 0 or self.paste_active;
    }

    fn isPrefixOf(buf: []const u8, marker: []const u8) bool {
        if (buf.len >= marker.len) return false;
        return std.mem.eql(u8, buf, marker[0..buf.len]);
    }

    fn endPrefixLen(buf: []const u8) usize {
        const max = @min(buf.len, PASTE_END.len - 1);
        var k = max;
        while (k > 0) : (k -= 1) {
            if (std.mem.eql(u8, buf[buf.len - k ..], PASTE_END[0..k])) return k;
        }
        return 0;
    }

    fn appendPaste(self: *KeyParser, bytes: []const u8) void {
        const room = MAX_PASTE_BYTES - self.paste_len;
        const n = @min(room, bytes.len);
        if (n > 0) {
            @memcpy(self.paste_buf[self.paste_len .. self.paste_len + n], bytes[0..n]);
            self.paste_len += n;
        }
        if (bytes.len > n) self.paste_truncated = true;
    }

    fn nextPaste(self: *KeyParser, flush: bool) ?Key {
        const buf = self.buf[0..self.len];
        if (std.mem.indexOf(u8, buf, PASTE_END)) |idx| {
            self.appendPaste(buf[0..idx]);
            self.consume(idx + PASTE_END.len);
            self.paste_active = false;
            const key = Key{ .paste = .{ .text = self.paste_buf[0..self.paste_len], .truncated = self.paste_truncated } };
            self.paste_len = 0;
            self.paste_truncated = false;
            return key;
        }
        if (flush) {
            self.appendPaste(buf);
            self.consume(self.len);
            self.paste_active = false;
            const key = Key{ .paste = .{ .text = self.paste_buf[0..self.paste_len], .truncated = self.paste_truncated } };
            self.paste_len = 0;
            self.paste_truncated = false;
            return key;
        }
        const keep = KeyParser.endPrefixLen(buf);
        const take = buf.len - keep;
        if (take > 0) {
            self.appendPaste(buf[0..take]);
            self.consume(take);
        }
        return null;
    }

    pub fn next(self: *KeyParser, flush: bool) ?Key {
        while (true) {
            if (self.paste_active) return self.nextPaste(flush);
            if (self.len == 0) return null;
            const b = self.buf[0..self.len];
            if (b.len >= PASTE_START.len and std.mem.eql(u8, b[0..PASTE_START.len], PASTE_START)) {
                self.consume(PASTE_START.len);
                self.paste_active = true;
                self.paste_len = 0;
                self.paste_truncated = false;
                continue;
            }
            if (KeyParser.isPrefixOf(b, PASTE_START)) {
                if (!flush) return null;
                // Incomplete start marker on flush: emit the leading ESC as a plain escape.
                self.consume(1);
                return .escape;
            }
            const parsed = self.parse(flush);
            switch (parsed) {
                .incomplete => return null,
                .skip => |n| self.consume(@min(n, self.len)),
                .key => |k| {
                    self.consume(@min(k.used, self.len));
                    return k.value;
                },
            }
        }
    }

    fn consume(self: *KeyParser, n: usize) void {
        if (n >= self.len) {
            self.len = 0;
            return;
        }
        std.mem.copyForwards(u8, self.buf[0 .. self.len - n], self.buf[n..self.len]);
        self.len -= n;
    }

    fn parseEscape(self: *const KeyParser, flush: bool) Parsed {
        const b = self.buf[0..self.len];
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
            var first_num: u32 = 0;
            var ni: usize = 0;
            while (ni < params.len and params[ni] >= '0' and params[ni] <= '9') : (ni += 1) {
                first_num = first_num * 10 + (params[ni] - '0');
            }
            return switch (final) {
                'A' => keyParsed(.up, used),
                'B' => keyParsed(.down, used),
                'C' => keyParsed(.right, used),
                'D' => keyParsed(.left, used),
                'H' => keyParsed(.home, used),
                'F' => keyParsed(.end, used),
                '~' => switch (first_num) {
                    1, 7 => keyParsed(.home, used),
                    4, 8 => keyParsed(.end, used),
                    3 => keyParsed(.delete, used),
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
        if (b[1] == '\r' or b[1] == '\n') return keyParsed(.enter, 2);
        if (b[1] >= 0x20 and b[1] <= 0x7e) return .{ .skip = 2 };
        return keyParsed(.escape, 1);
    }

    fn parse(self: *const KeyParser, flush: bool) Parsed {
        const b = self.buf[0..self.len];
        switch (b[0]) {
            0x1b => return self.parseEscape(flush),
            '\r', '\n' => return keyParsed(.enter, 1),
            '\t' => return keyParsed(.tab, 1),
            0x7f, 0x08 => return keyParsed(.backspace, 1),
            0x03 => return keyParsed(.ctrl_c, 1),
            0x04 => return keyParsed(.ctrl_d, 1),
            0x0b => return keyParsed(.ctrl_k, 1),
            0x0c => return keyParsed(.ctrl_l, 1),
            0x0e => return keyParsed(.ctrl_n, 1),
            0x10 => return keyParsed(.ctrl_p, 1),
            0x12 => return keyParsed(.ctrl_r, 1),
            0x15 => return keyParsed(.ctrl_u, 1),
            0x17 => return keyParsed(.ctrl_w, 1),
            0x00, 0x01, 0x02, 0x05...0x07, 0x0f, 0x11, 0x13, 0x14, 0x16, 0x18...0x1a, 0x1c...0x1f => return .{ .skip = 1 },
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
    const box = try renderInputBoxPrompt(ar, w, prompt, editor.text.items, editor.cursor, "", theme);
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

/// Leaves the accepted input on its own line, with the menu cleared.
pub fn finishFrame(a: Allocator, prompt: []const u8, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "\r\x1b[?25h\x1b[J");
    try out.appendSlice(a, prompt);
    try out.appendSlice(a, text);
    try out.append(a, '\n');
    return out.toOwnedSlice(a);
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

/// Orig's Screen::paint as bytes: synchronized update, move to the top of the previous live
/// area, clear it, print finished lines above it, then draw the live region in place and leave
/// the cursor at `cursor` (hidden when there is none).
pub fn paintScreenBytes(a: Allocator, cursor_row_in: usize, commit: []const []const u8, live: []const []const u8, cursor: ?Cursor) !PaintResult {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "\x1b[?2026h\x1b[?25l\r");
    if (cursor_row_in > 0) {
        var buf: [32]u8 = undefined;
        try out.appendSlice(a, std.fmt.bufPrint(&buf, "\x1b[{d}A", .{cursor_row_in}) catch "");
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
/// in place on each frame (Orig's `Screen`).
pub const Screen = struct {
    cursor_row: usize = 0,

    pub fn paint(self: *Screen, io: Io, commit: []const []const u8, live: []const []const u8, cursor: ?Cursor) void {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena_state.deinit();
        const res = paintScreenBytes(arena_state.allocator(), self.cursor_row, commit, live, cursor) catch return;
        stdoutWrite(io, res.bytes);
        self.cursor_row = res.cursor_row;
    }

    pub fn clear(self: *Screen, io: Io) void {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena_state.deinit();
        const bytes = clearScreenBytes(arena_state.allocator(), self.cursor_row) catch return;
        stdoutWrite(io, bytes);
        self.cursor_row = 0;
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

/// Orig's `input_box`: a bordered single-row editor (`╭─╮ │ › text │ ╰─╯`) with a dim hint
/// when empty. Returns owned lines and the cursor position in cells.
pub fn renderInputBoxPrompt(a: Allocator, width_in: usize, prompt: []const u8, text: []const u8, cursor_byte: usize, hint: []const u8, theme: render.Theme) !InputFrame {
    const w = @max(width_in, 20);
    const border = render.Style{ .fg = .{ .role = .border } };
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

    var top: std.ArrayList(u8) = .empty;
    defer top.deinit(a);
    try render.appendStyled(a, &top, " ╭", border, theme);
    try appendRepeated(a, &top, "─", w - 3);
    try render.appendStyled(a, &top, "╮", border, theme);
    try lines.append(a, try top.toOwnedSlice(a));

    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(a);
    try render.appendStyled(a, &row, " │ ", border, theme);
    try row.appendSlice(a, fitted_prompt);
    const cur = @min(cursor_byte, text.len);
    var cursor_col: usize = 3 + prompt_w;
    if (text.len == 0) {
        const clean_hint = try render.sanitize(a, hint[0..@min(hint.len, 4096)], 4096);
        defer a.free(clean_hint);
        const fitted = try render.truncateCells(a, clean_hint, inner, false);
        defer a.free(fitted);
        try render.appendStyled(a, &row, fitted, dim, theme);
        if (render.displayWidth(fitted) < inner) {
            try appendRepeated(a, &row, " ", inner - render.displayWidth(fitted));
        }
    } else {
        const cur_col = render.displayWidth(text[0..cur]);
        const start_col = if (cur_col >= inner) cur_col - inner + 1 else 0;
        var col: usize = 0;
        var at: usize = 0;
        var visible: std.ArrayList(u8) = .empty;
        defer visible.deinit(a);
        while (at < text.len) {
            const n = nextBoundary(text, at);
            const cp = std.unicode.utf8Decode(text[at..n]) catch 0;
            const cw = render.cellWidth(cp);
            if (cw > 0) {
                const glyph_start = col;
                const glyph_end = col + cw;
                if (glyph_end <= start_col) {
                    col = glyph_end;
                    at = n;
                    continue;
                }
                if (glyph_end > start_col + inner) break;
                if (glyph_start >= start_col) {
                    try visible.appendSlice(a, text[at..n]);
                } else {
                    var fill: usize = 0;
                    while (fill < glyph_end - start_col) : (fill += 1) try visible.append(a, ' ');
                }
                col = glyph_end;
            }
            at = n;
        }
        const fitted = try render.truncateCells(a, visible.items, inner, false);
        defer a.free(fitted);
        try render.appendStyled(a, &row, fitted, .{}, theme);
        const used = render.displayWidth(fitted);
        if (used < inner) try appendRepeated(a, &row, " ", inner - used);
        const vis_cur = if (cur_col > start_col) @min(cur_col - start_col, inner) else 0;
        cursor_col = 3 + prompt_w + vis_cur;
    }
    try render.appendStyled(a, &row, " │", border, theme);
    try lines.append(a, try row.toOwnedSlice(a));

    var bottom: std.ArrayList(u8) = .empty;
    defer bottom.deinit(a);
    try render.appendStyled(a, &bottom, " ╰", border, theme);
    try appendRepeated(a, &bottom, "─", w - 3);
    try render.appendStyled(a, &bottom, "╯", border, theme);
    try lines.append(a, try bottom.toOwnedSlice(a));

    return .{ .lines = try lines.toOwnedSlice(a), .cursor_row = 1, .cursor_col = cursor_col };
}

pub fn renderInputBox(a: Allocator, width_in: usize, text: []const u8, cursor_byte: usize, hint: []const u8, theme: render.Theme) !InputFrame {
    return renderInputBoxPrompt(a, width_in, "› ", text, cursor_byte, hint, theme);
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
/// cost on the right (Orig's `App::footer`).
pub const StatusInfo = struct {
    model: []const u8 = "",
    effort: []const u8 = "",
    /// Share of the context window in use (0..1); null hides the context bar and percentage.
    context_level: ?f64 = null,
    /// Session cost once known and at least $0.01; null hides it.
    cost_usd: ?f64 = null,
    /// ChatGPT login cost is an API-price estimate (rendered `≈$0.12`).
    cost_approx: bool = false,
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

/// The accent at `t` along Orig's blue-to-violet run (dark and light backgrounds).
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

/// Orig's `context_bar`: filled cells run along the accent gradient (at least one from 0.5%),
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

/// Full-width Orig-style status bar: `  model · effort` left, context bar + percentage and cost
/// right, degrading like Orig (16-cell bar → 8 → percentage only → drop cost) before falling
/// back to a truncated left label.
pub fn renderStatusBar(a: Allocator, width_in: usize, status: StatusInfo, theme: render.Theme) ![]u8 {
    const w = @max(width_in, 20);
    const model_clean = try render.oneLine(a, if (status.model.len > 0) status.model else "?", 4096);
    defer a.free(model_clean);
    const effort_clean = try render.oneLine(a, if (status.effort.len > 0) status.effort else "None", 4096);
    defer a.free(effort_clean);
    const left = try std.fmt.allocPrint(a, "  {s} · {s}", .{ model_clean, effort_clean });
    defer a.free(left);
    const left_w = render.displayWidth(left);
    const dim_style = render.Style{ .fg = .{ .role = .dim } };

    const Choice = struct { bar: usize, with_cost: bool };
    const choices = [_]Choice{
        .{ .bar = STATUS_BAR_CELLS, .with_cost = true },
        .{ .bar = 8, .with_cost = true },
        .{ .bar = 0, .with_cost = true },
        .{ .bar = 0, .with_cost = false },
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
        const used = left_w + right_w;
        if (used + 1 > w) continue;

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
        try render.appendStyled(a, &out, left, dim_style, theme);
        for (0..w - used) |_| try out.append(a, ' ');
        try out.appendSlice(a, right.items);
        return out.toOwnedSlice(a);
    }

    const fitted = try render.truncateCells(a, left, w, true);
    defer a.free(fitted);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try render.appendStyled(a, &out, fitted, dim_style, theme);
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

const RawMode = struct {
    saved: std.posix.termios,

    fn enter() !RawMode {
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
        return .{ .saved = saved };
    }

    fn leave(self: *const RawMode) void {
        std.posix.tcsetattr(0, .NOW, self.saved) catch {};
    }
};

/// In-memory prompt history for one TUI process (bounded, never persisted).
pub const History = struct {
    a: Allocator,
    entries: std.ArrayList([]u8) = .empty,

    pub fn init(a: Allocator) History {
        return .{ .a = a };
    }

    pub fn deinit(self: *History) void {
        for (self.entries.items) |e| self.a.free(e);
        self.entries.deinit(self.a);
    }

    pub fn len(self: *const History) usize {
        return self.entries.items.len;
    }

    pub fn entry(self: *const History, index: usize) []const u8 {
        return self.entries.items[index];
    }

    pub fn add(self: *History, text_in: []const u8) !void {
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

const SearchState = struct {
    active: bool = false,
    query: std.ArrayList(u8) = .empty,
    before: usize = 0,
    last_match: ?usize = null,
    draft: std.ArrayList(u8) = .empty,

    fn deinit(self: *SearchState, a: Allocator) void {
        self.query.deinit(a);
        self.draft.deinit(a);
    }

    fn reset(self: *SearchState) void {
        self.active = false;
        self.query.clearRetainingCapacity();
        self.last_match = null;
    }
};

const DrawState = struct {
    screen: Screen = .{},
    theme: render.Theme = .{},
    status: StatusInfo = .{},
};

fn redraw(io: Io, prompt_base: []const u8, editor: *const LineEditor, menu: *const Menu, search: *const SearchState, state: *DrawState) void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    var owned_prompt: ?[]u8 = null;
    const prompt = if (search.active) blk: {
        owned_prompt = std.fmt.allocPrint(ar, "(reverse-i-search)`{s}': ", .{search.query.items}) catch null;
        break :blk owned_prompt orelse prompt_base;
    } else prompt_base;
    const size = terminalSize();
    const width = @max(size.cols, 20);
    const height = @max(size.rows, 6);
    const w = @max(width - 1, 20);
    const hint = if (search.active) "" else "Ask anything · / commands · @ files";
    const box = renderInputBoxPrompt(ar, w, prompt, editor.text.items, editor.cursor, hint, state.theme) catch return;
    var live: std.ArrayList([]const u8) = .empty;
    for (box.lines) |line| live.append(ar, line) catch {};
    if (menu.visible()) {
        const menu_lines = renderMenuLines(ar, menu, w, state.theme) catch &[_][]u8{};
        for (menu_lines) |line| live.append(ar, line) catch {};
    } else {
        const footer = renderStatusBar(ar, w, state.status, state.theme) catch null;
        if (footer) |line| live.append(ar, line) catch {};
    }
    var cursor_row: ?usize = box.cursor_row;
    const max_rows = @max(height -| 1, 3);
    var live_slice: []const []const u8 = live.items;
    if (live_slice.len > max_rows) {
        const cut = live_slice.len - max_rows;
        live_slice = live_slice[cut..];
        if (cursor_row) |r| cursor_row = if (r >= cut) r - cut else null;
    }
    const cursor: ?Cursor = if (cursor_row) |r| .{ .row = r, .col = box.cursor_col } else null;
    state.screen.paint(io, &.{}, live_slice, cursor);
}

fn attemptSearch(a: Allocator, history: *const History, editor: *LineEditor, menu: *Menu, search: *SearchState) void {
    search.last_match = history.searchReverse(search.query.items, search.before);
    if (search.last_match) |idx| {
        editor.set(a, history.entry(idx)) catch return;
        menu.textChanged(editor.beforeCursor());
    }
}

fn beginSearch(a: Allocator, history: *const History, editor: *LineEditor, menu: *Menu, search: *SearchState) void {
    if (!search.active) {
        search.draft.clearRetainingCapacity();
        search.draft.appendSlice(a, editor.text.items) catch {};
        search.query.clearRetainingCapacity();
        search.before = history.len();
        search.last_match = null;
        search.active = true;
    } else if (search.last_match) |m| {
        search.before = m;
    }
    attemptSearch(a, history, editor, menu, search);
}

fn cancelSearch(a: Allocator, editor: *LineEditor, menu: *Menu, search: *SearchState) void {
    editor.set(a, search.draft.items) catch {};
    search.reset();
    menu.textChanged(editor.beforeCursor());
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
            return .{ .submit = editor.text.items };
        },
        .tab => {
            if (menu.visible()) _ = menu.acceptEntry(a, editor, false) catch {};
        },
        .backspace => {
            editor.backspace();
            menu.textChanged(editor.beforeCursor());
        },
        .delete => {
            editor.delete();
            menu.textChanged(editor.beforeCursor());
        },
        .left => {
            editor.left();
            menu.refresh(editor.beforeCursor());
        },
        .right => {
            editor.right();
            menu.refresh(editor.beforeCursor());
        },
        .home => {
            editor.home();
            menu.refresh(editor.beforeCursor());
        },
        .end => {
            editor.end();
            menu.refresh(editor.beforeCursor());
        },
        .up, .ctrl_p => {
            if (menu.visible()) menu.up();
        },
        .down, .ctrl_n => {
            if (menu.visible()) menu.down();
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
        .ctrl_u => {
            editor.killToStart();
            menu.refresh(editor.beforeCursor());
        },
        .ctrl_k => {
            editor.killToEnd();
            menu.refresh(editor.beforeCursor());
        },
        .ctrl_w => {
            editor.deleteWordBefore();
            menu.refresh(editor.beforeCursor());
        },
        .ctrl_l => {
            stdoutWrite(io, "\x1b[2J\x1b[H");
        },
        .paste => |p| {
            const norm = normalizePaste(a, p.text) catch "";
            editor.insert(a, norm) catch {};
            menu.textChanged(editor.beforeCursor());
            if (p.truncated) stdoutWrite(io, "\r\x1b[K  [pasted text truncated to 16384 bytes]\n");
        },
        .ctrl_r, .unknown => {},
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

fn handleSearchKey(io: Io, a: Allocator, history: *const History, editor: *LineEditor, menu: *Menu, search: *SearchState, key: Key) Action {
    _ = io;
    switch (key) {
        .char => |cp| {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch 0;
            if (n > 0) {
                search.query.appendSlice(a, buf[0..n]) catch {};
                search.before = history.len();
                attemptSearch(a, history, editor, menu, search);
            }
        },
        .backspace => {
            if (search.query.items.len == 0) {
                cancelSearch(a, editor, menu, search);
            } else {
                const start = prevBoundary(search.query.items, search.query.items.len);
                search.query.shrinkRetainingCapacity(start);
                search.before = history.len();
                attemptSearch(a, history, editor, menu, search);
            }
        },
        .ctrl_r => beginSearch(a, history, editor, menu, search),
        .enter => {
            search.reset();
            return .{ .submit = editor.text.items };
        },
        .escape, .ctrl_c => cancelSearch(a, editor, menu, search),
        .ctrl_d => {
            if (search.query.items.len == 0 and editor.text.items.len == 0) return .eof;
        },
        else => {},
    }
    return .edit;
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

fn waitReadable(ms: i32) bool {
    var fds = [_]std.posix.pollfd{.{ .fd = 0, .events = @intCast(std.posix.POLL.IN), .revents = 0 }};
    const n = std.posix.poll(&fds, ms) catch return false;
    return n > 0 and (fds[0].revents & std.posix.POLL.IN) != 0;
}

fn finishSubmit(io: Io, a: Allocator, prompt: []const u8, text: []const u8) ?[]const u8 {
    const frame = finishFrame(std.heap.c_allocator, prompt, text) catch return null;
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
};

const KeyStep = union(enum) {
    edit,
    submit: []const u8,
    rewind,
    eof,
};

fn processTuiKey(io: Io, a: Allocator, history: *const History, editor: *LineEditor, menu: *Menu, search: *SearchState, nav_at: *usize, draft: *std.ArrayList(u8), key: Key, allow_esc_rewind: bool, last_escape: *f64) KeyStep {
    if (search.active) {
        return switch (handleSearchKey(io, a, history, editor, menu, search, key)) {
            .edit => .edit,
            .submit => |text| .{ .submit = text },
            .eof => .eof,
        };
    }
    if (key == .escape) {
        if (allow_esc_rewind and !menu.visible() and editor.text.items.len == 0) {
            const now = core.now();
            if (last_escape.* > 0 and now - last_escape.* <= 0.8) {
                last_escape.* = 0;
                return .rewind;
            }
            last_escape.* = now;
            return .edit;
        }
        last_escape.* = 0;
    } else {
        last_escape.* = 0;
    }
    switch (key) {
        .up, .ctrl_p => {
            if (!menu.visible()) historyPrevious(a, history, nav_at, draft, editor, menu) else return switch (handleKey(io, a, editor, menu, key)) {
                .edit => .edit,
                .submit => |text| .{ .submit = text },
                .eof => .eof,
            };
        },
        .down, .ctrl_n => {
            if (!menu.visible()) historyNext(a, history, nav_at, draft, editor, menu) else return switch (handleKey(io, a, editor, menu, key)) {
                .edit => .edit,
                .submit => |text| .{ .submit = text },
                .eof => .eof,
            };
        },
        .ctrl_r => beginSearch(a, history, editor, menu, search),
        else => return switch (handleKey(io, a, editor, menu, key)) {
            .edit => .edit,
            .submit => |text| .{ .submit = text },
            .eof => .eof,
        },
    }
    return .edit;
}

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
};

fn styleStatus(style: InputStyle) StatusInfo {
    const st = style.status;
    if (st.model.len > 0 or st.effort.len > 0 or st.context_level != null or st.cost_usd != null) return st;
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
    var raw = RawMode.enter() catch {
        const line = readPlain(io, a, prompt) orelse return .eof;
        history.add(line) catch {};
        return .{ .line = line };
    };
    defer raw.leave();
    stdoutWrite(io, "\x1b[?2004h");
    defer stdoutWrite(io, "\x1b[?2004l");
    var editor = LineEditor{};
    defer editor.deinit(a);
    if (initial.len > 0) editor.set(a, initial) catch {};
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
    var search = SearchState{};
    defer search.deinit(a);
    var draft: std.ArrayList(u8) = .empty;
    defer draft.deinit(a);
    var state = DrawState{ .theme = style.theme, .status = styleStatus(style) };
    var nav_at: usize = history.len();
    var last_escape: f64 = 0;
    var chunk: [256]u8 = undefined;

    redraw(io, prompt, &editor, &menu, &search, &state);
    while (true) {
        const n = readBytes(&chunk) orelse {
            state.screen.clear(io);
            return .eof;
        };
        if (n == 0) {
            state.screen.clear(io);
            return .eof;
        }
        parser.feed(chunk[0..n]);

        while (parser.next(false)) |key| {
            switch (processTuiKey(io, a, history, &editor, &menu, &search, &nav_at, &draft, key, allow_esc_rewind, &last_escape)) {
                .edit => {
                    if (key == .ctrl_l) state.screen.cursor_row = 0;
                },
                .submit => |text| {
                    history.add(text) catch {};
                    state.screen.clear(io);
                    return .{ .line = finishSubmit(io, a, prompt, text) orelse return .eof };
                },
                .rewind => {
                    state.screen.clear(io);
                    return .rewind;
                },
                .eof => {
                    state.screen.clear(io);
                    return .eof;
                },
            }
        }
        if (parser.pending() and !waitReadable(25)) {
            while (parser.next(true)) |key| {
                switch (processTuiKey(io, a, history, &editor, &menu, &search, &nav_at, &draft, key, allow_esc_rewind, &last_escape)) {
                    .edit => {
                        if (key == .ctrl_l) state.screen.cursor_row = 0;
                    },
                    .submit => |text| {
                        history.add(text) catch {};
                        state.screen.clear(io);
                        return .{ .line = finishSubmit(io, a, prompt, text) orelse return .eof };
                    },
                    .rewind => {
                        state.screen.clear(io);
                        return .rewind;
                    },
                    .eof => {
                        state.screen.clear(io);
                        return .eof;
                    },
                }
            }
        }
        redraw(io, prompt, &editor, &menu, &search, &state);
    }
}

/// Reads one message line with a fresh in-memory history (convenience wrapper).
pub fn readLineWith(io: Io, a: Allocator, prompt: []const u8, history: *History) ?[]const u8 {
    return switch (readLineEvent(io, a, prompt, history, false, "")) {
        .line => |line| line,
        .rewind, .eof => null,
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
            .backspace => {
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
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const width = @max(width_in, 24);
    const safe_title = try render.oneLine(a, title, width -| 2);
    defer a.free(safe_title);
    try out.appendSlice(a, "\r\x1b[?25l\x1b[J\x1b[1m");
    try out.appendSlice(a, safe_title);
    try out.appendSlice(a, "\x1b[0m");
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

fn drawPicker(io: Io, title: []const u8, items: []const PickerItem, at: usize, drawn_lines: *usize) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const frame = renderPicker(arena.allocator(), title, items, at, terminalWidth()) catch return;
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
        .up, .ctrl_p => at.* = if (at.* == 0) items_len - 1 else at.* - 1,
        .down, .ctrl_n => at.* = (at.* + 1) % items_len,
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
    if (items.len == 0) {
        stdoutWrite(io, "No choices.\n");
        return null;
    }
    if (!isTty()) {
        stdoutWrite(io, title);
        stdoutWrite(io, "\n");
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
    var at: usize = @min(initial, items.len - 1);
    var chunk: [128]u8 = undefined;
    var drawn_lines: usize = 0;
    drawPicker(io, title, items, at, &drawn_lines);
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
        drawPicker(io, title, items, at, &drawn_lines);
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
    try testing.expectEqual(@as(usize, 1), menu.len);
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
    try testing.expect(std.mem.indexOf(u8, frame, "/compact") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "❯") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "↑↓ for more") != null);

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
    try testing.expect(std.mem.indexOf(u8, done, "› /status\n") != null);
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

test "bracketed paste parser handles split markers and sanitizes normalization" {
    var parser = KeyParser{};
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

    // Oversized pastes are bounded and flagged.
    var big = std.ArrayList(u8).empty;
    defer big.deinit(testing.allocator);
    try big.appendSlice(testing.allocator, "\x1b[200~");
    try big.appendNTimes(testing.allocator, 'x', KeyParser.MAX_PASTE_BYTES + 100);
    try big.appendSlice(testing.allocator, "\x1b[201~");
    parser.feed(big.items);
    const truncated = parser.next(false).?;
    try testing.expect(truncated == .paste);
    try testing.expect(truncated.paste.truncated);
    try testing.expectEqual(KeyParser.MAX_PASTE_BYTES, truncated.paste.text.len);

    // A paste larger than the fixed parse window still parses from its start marker.
    var huge = std.ArrayList(u8).empty;
    defer huge.deinit(testing.allocator);
    try huge.appendSlice(testing.allocator, "\x1b[200~");
    try huge.appendNTimes(testing.allocator, 'y', KeyParser.MAX_PASTE_BYTES + 20000);
    try huge.appendSlice(testing.allocator, "\x1b[201~Z");
    parser.feed(huge.items);
    const huge_paste = parser.next(false).?;
    try testing.expect(huge_paste == .paste);
    try testing.expect(huge_paste.paste.truncated);
    try testing.expectEqual(KeyParser.MAX_PASTE_BYTES, huge_paste.paste.text.len);
    try testing.expectEqual(Key{ .char = 'Z' }, parser.next(false).?);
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

test "screen painter redraws the live area in place and restores cursor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const commit = [_][]const u8{ "above", "" };
    const live = [_][]const u8{ "pending", "input", "footer" };
    const first = try paintScreenBytes(a, 0, &commit, &live, .{ .row = 1, .col = 2 });
    try testing.expect(std.mem.startsWith(u8, first.bytes, "\x1b[?2026h\x1b[?25l\r\x1b[J"));
    try testing.expect(std.mem.indexOf(u8, first.bytes, "above\r\n\r\npending\r\ninput\r\nfooter") != null);
    try testing.expect(std.mem.indexOf(u8, first.bytes, "\x1b[1A\r\x1b[2C\x1b[?25h\x1b[?2026l") != null);
    try testing.expectEqual(@as(usize, 1), first.cursor_row);

    // The next frame starts by moving up only to the row the cursor was left on.
    const second = try paintScreenBytes(a, first.cursor_row, &.{}, &.{"fresh"}, null);
    try testing.expect(std.mem.startsWith(u8, second.bytes, "\x1b[?2026h\x1b[?25l\r\x1b[1A\x1b[Jfresh\x1b[?2026l"));
    try testing.expectEqual(@as(usize, 0), second.cursor_row);

    // Clearing an empty live region shows the cursor again.
    const done = try paintScreenBytes(a, 0, &commit, &.{}, null);
    try testing.expect(std.mem.endsWith(u8, done.bytes, "above\r\n\r\n\x1b[?25h\x1b[?2026l"));
    try testing.expectEqual(@as(usize, 0), done.cursor_row);

    const cleared = try clearScreenBytes(a, 2);
    try testing.expectEqualStrings("\r\x1b[2A\x1b[J\x1b[?25h", cleared);
}

test "input box renders Orig borders, prompt, hint and stays within width" {
    const theme = render.Theme{ .mode = .true_color, .dark = true };
    const frame = try renderInputBox(testing.allocator, 40, "", 0, "Write to the model", theme);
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
    const wide = try renderInputBox(testing.allocator, 20, "汉字汉字汉字", "汉字汉字汉字".len, "", theme);
    defer freeInputFrame(testing.allocator, wide);
    for (wide.lines) |line| {
        const clean = try render.sanitize(testing.allocator, line, 4096);
        defer testing.allocator.free(clean);
        try testing.expect(render.displayWidth(clean) <= 20);
    }
    try testing.expect(wide.cursor_col >= 5 and wide.cursor_col <= 20);
}

test "idle live frame uses the boxed input prompt and model footer" {
    const theme = render.Theme{ .mode = .true_color, .dark = true };
    const box = try renderInputBoxPrompt(testing.allocator, 60, "(reverse-i-search)`stat': ", "", 0, "", theme);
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

test "status bar shows model, effort, context percentage and cost like Orig" {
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
    // The bar runs from the blue to violet end of Orig's accent gradient.
    try testing.expect(std.mem.indexOf(u8, line, "\x1b[38;2;110;139;255m━\x1b[0m") != null);

    // Narrow widths degrade like Orig: 16-cell bar -> 8 -> percentage only + cost -> context only.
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
