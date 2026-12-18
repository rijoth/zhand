//! Terminal line input for the inline TUI: a small raw-mode editor with a `/` command menu, filtered as the
//! person types and completed with Tab (matching FreeHand's interactive session).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = std.c;
const env = @import("env.zig");
const render = @import("tui_render.zig");
const core = @import("core.zig");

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
    .{ .name = "/diff", .description = "show files changed since your last message" },
    .{ .name = "/undo", .description = "put files back as they were before your last message" },
    .{ .name = "/branch", .description = "branch this conversation into a new session" },
    .{ .name = "/attach", .description = "attach an image file or data URL to the next message", .takes_arg = true },
    .{ .name = "/race", .description = "experimental race: pick, review, cancel or apply", .takes_arg = true },
    .{ .name = "/login", .description = "sign in with ChatGPT or save an API key", .takes_arg = true },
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

/// The `/` command menu: prefix matches first, then commands whose name contains the typed text.
pub const Menu = struct {
    matches: [COMMANDS.len]usize = undefined,
    len: usize = 0,
    at: usize = 0,
    closed: bool = false,

    pub fn textChanged(self: *Menu, before_cursor: []const u8) void {
        self.closed = false;
        self.refresh(before_cursor);
    }

    pub fn refresh(self: *Menu, before_cursor: []const u8) void {
        self.len = 0;
        self.at = 0;
        if (self.closed) return;
        const query = menuQuery(before_cursor) orelse return;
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
    }

    pub fn close(self: *Menu) void {
        self.closed = true;
        self.len = 0;
        self.at = 0;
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
        if (!self.visible()) return null;
        return &COMMANDS[self.matches[self.at]];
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
        return cmd.*;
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
        try self.text.replaceRange(a, start, stop, s);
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

/// Draws the prompt, input and `/` menu as one in-place frame, leaving the cursor in the input.
/// Layout uses terminal cell widths so CJK and combining characters align and scroll correctly.
pub fn renderFrame(a: Allocator, prompt: []const u8, editor: *const LineEditor, menu: *const Menu, width_in: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const width = @max(width_in, 20);
    const prompt_cols = visibleWidth(prompt);
    const avail = if (width > prompt_cols + 2) width - prompt_cols - 2 else 4;
    const text = editor.text.items;

    const cur_col = render.displayWidth(text[0..@min(editor.cursor, text.len)]);
    const start_col = if (cur_col >= avail) cur_col - avail + 1 else 0;

    try out.appendSlice(a, "\r\x1b[?25l\x1b[J");
    try out.appendSlice(a, prompt);
    var col: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const n = nextBoundary(text, at);
        const cp = std.unicode.utf8Decode(text[at..n]) catch 0;
        const w = render.cellWidth(cp);
        if (w > 0) {
            const glyph_start = col;
            const glyph_end = col + w;
            if (glyph_end <= start_col) {
                col = glyph_end;
                at = n;
                continue;
            }
            if (glyph_end > start_col + avail) break;
            if (glyph_start >= start_col) {
                try out.appendSlice(a, text[at..n]);
            } else {
                // A wide glyph begins before the horizontal window: fill its visible cells.
                var fill: usize = 0;
                while (fill < glyph_end - start_col) : (fill += 1) try out.append(a, ' ');
            }
            col = glyph_end;
        }
        at = n;
    }
    const cursor_display = if (cur_col > start_col) @min(cur_col - start_col, avail) else 0;

    var rows_below: usize = 0;
    if (menu.visible()) {
        const len = menu.len;
        const start = if (len > MENU_ROWS) blk: {
            const half = MENU_ROWS / 2;
            const raw_start = if (menu.at > half) menu.at - half else 0;
            break :blk @min(raw_start, len - MENU_ROWS);
        } else 0;
        const end = @min(start + MENU_ROWS, len);
        var label_w: usize = 0;
        for (menu.matches[0..len]) |idx| label_w = @max(label_w, visibleWidth(COMMANDS[idx].name));
        label_w = @min(label_w + 3, @min(40, width - 4));
        var row = start;
        while (row < end) : (row += 1) {
            const cmd = COMMANDS[menu.matches[row]];
            const selected = row == menu.at;
            try out.append(a, '\n');
            try out.appendSlice(a, if (selected) " ❯ " else "   ");
            if (selected) try out.appendSlice(a, "\x1b[1m");
            try out.appendSlice(a, cmd.name);
            if (selected) try out.appendSlice(a, "\x1b[0m");
            const cmd_cols = visibleWidth(cmd.name);
            const pad_w = if (label_w > cmd_cols + 1) label_w - cmd_cols else 1;
            try out.appendNTimes(a, ' ', pad_w);
            const used_cols = 4 + cmd_cols + pad_w;
            if (used_cols + 12 < width) {
                try out.appendSlice(a, "\x1b[2m");
                try appendTruncated(&out, a, cmd.description, width - used_cols - 1);
                try out.appendSlice(a, "\x1b[0m");
            }
            rows_below += 1;
        }
        if (len > MENU_ROWS) {
            var tmp: [96]u8 = undefined;
            const line = std.fmt.bufPrint(&tmp, "\n   {d} of {d} · ↑↓ for more", .{ menu.at + 1, len }) catch "";
            try out.appendSlice(a, line);
            rows_below += 1;
        }
    }

    if (rows_below > 0) {
        var tmp: [32]u8 = undefined;
        const up = std.fmt.bufPrint(&tmp, "\x1b[{d}A", .{rows_below}) catch "";
        try out.appendSlice(a, up);
    }
    try out.append(a, '\r');
    const move = prompt_cols + cursor_display;
    if (move > 0) {
        var tmp: [32]u8 = undefined;
        const right = std.fmt.bufPrint(&tmp, "\x1b[{d}C", .{move}) catch "";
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

fn stdoutWrite(io: Io, bytes: []const u8) void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

fn isTty() bool {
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

fn redraw(io: Io, prompt_base: []const u8, editor: *const LineEditor, menu: *const Menu, search: *const SearchState) void {
    var owned: ?[]u8 = null;
    defer if (owned) |o| std.heap.c_allocator.free(o);
    const prompt = if (search.active) blk: {
        owned = std.fmt.allocPrint(std.heap.c_allocator, "{s}(reverse-i-search)`{s}': ", .{ prompt_base, search.query.items }) catch null;
        break :blk owned orelse prompt_base;
    } else prompt_base;
    const frame = renderFrame(std.heap.c_allocator, prompt, editor, menu, terminalWidth()) catch return;
    defer std.heap.c_allocator.free(frame);
    stdoutWrite(io, frame);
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
            if (menu.current()) |cmd| {
                if (cmd.takes_arg) {
                    _ = menu.accept(a, editor, true) catch {};
                    return .edit;
                }
                _ = menu.accept(a, editor, false) catch {};
                return .{ .submit = editor.text.items };
            }
            return .{ .submit = editor.text.items };
        },
        .tab => {
            if (menu.visible()) _ = menu.accept(a, editor, false) catch {};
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

/// Reads one message line. On a TTY this is a live raw-mode editor with history, Ctrl-R search,
/// cell-width layout, bracketed paste and the `/` command drop-down; otherwise it falls back to a
/// plain prompt/read so piped input keeps working. With `allow_esc_rewind`, pressing Esc twice on
/// an empty prompt returns `.rewind`; `initial` pre-fills the editor (used after a rewind).
pub fn readLineEvent(io: Io, a: Allocator, prompt: []const u8, history: *History, allow_esc_rewind: bool, initial: []const u8) ReadEvent {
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
    var menu = Menu{};
    var parser = KeyParser{};
    var search = SearchState{};
    defer search.deinit(a);
    var draft: std.ArrayList(u8) = .empty;
    defer draft.deinit(a);
    var nav_at: usize = history.len();
    var last_escape: f64 = 0;
    var chunk: [256]u8 = undefined;

    redraw(io, prompt, &editor, &menu, &search);
    while (true) {
        const n = readBytes(&chunk) orelse {
            _ = finishEof(io);
            return .eof;
        };
        if (n == 0) {
            _ = finishEof(io);
            return .eof;
        }
        parser.feed(chunk[0..n]);

        while (parser.next(false)) |key| {
            switch (processTuiKey(io, a, history, &editor, &menu, &search, &nav_at, &draft, key, allow_esc_rewind, &last_escape)) {
                .edit => {},
                .submit => |text| {
                    history.add(text) catch {};
                    return .{ .line = finishSubmit(io, a, prompt, text) orelse return .eof };
                },
                .rewind => {
                    stdoutWrite(io, "\r\x1b[?25h\x1b[J");
                    return .rewind;
                },
                .eof => {
                    _ = finishEof(io);
                    return .eof;
                },
            }
        }
        if (parser.pending() and !waitReadable(25)) {
            while (parser.next(true)) |key| {
                switch (processTuiKey(io, a, history, &editor, &menu, &search, &nav_at, &draft, key, allow_esc_rewind, &last_escape)) {
                    .edit => {},
                    .submit => |text| {
                        history.add(text) catch {};
                        return .{ .line = finishSubmit(io, a, prompt, text) orelse return .eof };
                    },
                    .rewind => {
                        stdoutWrite(io, "\r\x1b[?25h\x1b[J");
                        return .rewind;
                    },
                    .eof => {
                        _ = finishEof(io);
                        return .eof;
                    },
                }
            }
        }
        redraw(io, prompt, &editor, &menu, &search);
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

fn drawPicker(io: Io, title: []const u8, items: []const PickerItem, at: usize) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const frame = renderPicker(arena.allocator(), title, items, at, terminalWidth()) catch return;
    stdoutWrite(io, frame);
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
    drawPicker(io, title, items, at);
    while (true) {
        const n = readBytes(&chunk) orelse {
            stdoutWrite(io, "\r\x1b[?25h\x1b[J");
            return null;
        };
        if (n == 0) {
            stdoutWrite(io, "\r\x1b[?25h\x1b[J");
            return null;
        }
        parser.feed(chunk[0..n]);
        while (parser.next(false)) |key| switch (pickerStep(key, items.len, &at)) {
            .keep => {},
            .choose => |idx| {
                stdoutWrite(io, "\r\x1b[?25h\x1b[J");
                return idx;
            },
            .cancel => {
                stdoutWrite(io, "\r\x1b[?25h\x1b[J");
                return null;
            },
        };
        if (parser.pending() and !waitReadable(25)) {
            while (parser.next(true)) |key| switch (pickerStep(key, items.len, &at)) {
                .keep => {},
                .choose => |idx| {
                    stdoutWrite(io, "\r\x1b[?25h\x1b[J");
                    return idx;
                },
                .cancel => {
                    stdoutWrite(io, "\r\x1b[?25h\x1b[J");
                    return null;
                },
            };
        }
        drawPicker(io, title, items, at);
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
