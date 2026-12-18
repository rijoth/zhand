//! Terminal line input for the inline TUI: a small raw-mode editor with a `/` command menu, filtered as the
//! person types and completed with Tab (matching FreeHand's interactive session).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = std.c;
const env = @import("env.zig");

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
    .{ .name = "/compact", .description = "compact the context now" },
    .{ .name = "/race", .description = "experimental race: list, status, cancel or apply", .takes_arg = true },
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
        try self.text.appendSlice(a, s);
        self.cursor = self.text.items.len;
    }

    pub fn beforeCursor(self: *const LineEditor) []const u8 {
        return self.text.items[0..self.cursor];
    }

    pub fn insert(self: *LineEditor, a: Allocator, s: []const u8) !void {
        try self.text.insertSlice(a, self.cursor, s);
        self.cursor += s.len;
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

/// Turns terminal bytes into keys; an escape sequence split across reads waits for the rest.
pub const KeyParser = struct {
    buf: [128]u8 = undefined,
    len: usize = 0,

    pub fn feed(self: *KeyParser, bytes: []const u8) void {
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
        return self.len > 0;
    }

    pub fn next(self: *KeyParser, flush: bool) ?Key {
        while (self.len > 0) {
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
        return null;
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
            0x15 => return keyParsed(.ctrl_u, 1),
            0x17 => return keyParsed(.ctrl_w, 1),
            0x00, 0x01, 0x02, 0x05...0x07, 0x0f, 0x11...0x14, 0x16, 0x18...0x1a, 0x1c...0x1f => return .{ .skip = 1 },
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
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        i = nextBoundary(s, i);
        n += 1;
    }
    return n;
}

fn appendTruncated(out: *std.ArrayList(u8), a: Allocator, text: []const u8, max_cols: usize) !void {
    if (max_cols == 0) return;
    var col: usize = 0;
    var i: usize = 0;
    while (i < text.len and col < max_cols) {
        const n = nextBoundary(text, i);
        if (col + 1 >= max_cols and n < text.len) break;
        try out.appendSlice(a, text[i..n]);
        i = n;
        col += 1;
    }
}

/// Draws the prompt, input and `/` menu as one in-place frame, leaving the cursor in the input.
pub fn renderFrame(a: Allocator, prompt: []const u8, editor: *const LineEditor, menu: *const Menu, width_in: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const width = @max(width_in, 20);
    const prompt_cols = visibleWidth(prompt);
    const avail = if (width > prompt_cols + 2) width - prompt_cols - 2 else 4;
    const text = editor.text.items;

    var cur_col: usize = 0;
    var i: usize = 0;
    while (i < editor.cursor and i < text.len) : (i = nextBoundary(text, i)) cur_col += 1;
    const start_col = if (cur_col >= avail) cur_col - avail + 1 else 0;

    try out.appendSlice(a, "\r\x1b[?25l\x1b[J");
    try out.appendSlice(a, prompt);
    var col: usize = 0;
    var at: usize = 0;
    while (at < text.len) : (at = nextBoundary(text, at)) {
        const n = nextBoundary(text, at);
        if (col >= start_col and col - start_col < avail) try out.appendSlice(a, text[at..n]);
        col += 1;
        if (col >= start_col + avail) break;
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
        for (menu.matches[0..len]) |idx| label_w = @max(label_w, COMMANDS[idx].name.len);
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
            const pad_w = if (label_w > cmd.name.len + 1) label_w - cmd.name.len else 1;
            try out.appendNTimes(a, ' ', pad_w);
            const used_cols = 4 + cmd.name.len + pad_w;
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

fn terminalWidth() usize {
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

fn redraw(io: Io, prompt: []const u8, editor: *const LineEditor, menu: *const Menu) void {
    const frame = renderFrame(std.heap.c_allocator, prompt, editor, menu, terminalWidth()) catch return;
    defer std.heap.c_allocator.free(frame);
    stdoutWrite(io, frame);
}

const Action = union(enum) { edit, submit: []const u8, eof };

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
        .unknown => {},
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
    while (true) {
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

/// Reads one message line. On a TTY this is a live raw-mode editor with the `/` command drop-down;
/// otherwise it falls back to a plain prompt/read so piped input keeps working.
pub fn readLine(io: Io, a: Allocator, prompt: []const u8) ?[]const u8 {
    if (!isTty()) return readPlain(io, a, prompt);
    var raw = RawMode.enter() catch return readPlain(io, a, prompt);
    defer raw.leave();
    var editor = LineEditor{};
    defer editor.deinit(a);
    var menu = Menu{};
    var parser = KeyParser{};
    var chunk: [256]u8 = undefined;

    redraw(io, prompt, &editor, &menu);
    while (true) {
        const n = readBytes(&chunk) orelse return finishEof(io);
        if (n == 0) return finishEof(io);
        parser.feed(chunk[0..n]);

        var submitted: ?[]const u8 = null;
        var eof = false;
        while (parser.next(false)) |key| {
            switch (handleKey(io, a, &editor, &menu, key)) {
                .edit => {},
                .submit => |text| {
                    submitted = text;
                    break;
                },
                .eof => {
                    eof = true;
                    break;
                },
            }
        }
        if (eof) return finishEof(io);
        if (submitted) |text| return finishSubmit(io, a, prompt, text);
        if (parser.pending() and !waitReadable(25)) {
            while (parser.next(true)) |key| {
                switch (handleKey(io, a, &editor, &menu, key)) {
                    .edit => {},
                    .submit => |text| return finishSubmit(io, a, prompt, text),
                    .eof => return finishEof(io),
                }
            }
        }
        redraw(io, prompt, &editor, &menu);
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
    menu.textChanged("/at");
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
    try testing.expectEqual(@as(usize, 1), menu.len);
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
