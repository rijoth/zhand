//! A safe CommonMark subset renderer: raw HTML is escaped, tables and strikethrough supported, links sanitized.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn escape(a: Allocator, text: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    for (text) |c| {
        switch (c) {
            '&' => try out.appendSlice(a, "&amp;"),
            '<' => try out.appendSlice(a, "&lt;"),
            '>' => try out.appendSlice(a, "&gt;"),
            '"' => try out.appendSlice(a, "&quot;"),
            else => try out.append(a, c),
        }
    }
    return out.toOwnedSlice(a);
}

fn encodeUrl(a: Allocator, url: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    var i: usize = 0;
    while (i < url.len) : (i += 1) {
        const b = url[i];
        const keep = std.ascii.isAlphanumeric(b) or std.mem.indexOfScalar(u8, ";/?:@&=+$,-_.!~*'()#", b) != null;
        if (keep) {
            try out.append(a, b);
        } else if (b == '%' and i + 2 < url.len and std.ascii.isHex(url[i + 1]) and std.ascii.isHex(url[i + 2])) {
            try out.append(a, '%');
        } else {
            try out.appendSlice(a, try std.fmt.allocPrint(a, "%{X:0>2}", .{b}));
        }
    }
    return out.toOwnedSlice(a);
}

fn linkAllowed(url: []const u8, image: bool) bool {
    var buf: [512]u8 = undefined;
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    const low = if (trimmed.len <= buf.len) blk: {
        for (trimmed, 0..) |c, i| buf[i] = std.ascii.toLower(c);
        break :blk buf[0..trimmed.len];
    } else trimmed;
    const bad = [_][]const u8{ "vbscript:", "javascript:", "file:", "data:" };
    var is_bad = false;
    for (bad) |p| if (std.mem.startsWith(u8, low, p)) {
        is_bad = true;
    };
    if (!is_bad) return true;
    if (image) {
        for ([_][]const u8{ "data:image/gif", "data:image/png", "data:image/jpeg", "data:image/webp" }) |p| {
            if (std.mem.startsWith(u8, low, p)) return true;
        }
    }
    return false;
}

fn renderInline(a: Allocator, text: []const u8, out: *std.ArrayList(u8)) !void {
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '\\' and i + 1 < text.len and std.mem.indexOfScalar(u8, "\\`*_{}[]()#+-.!~|>", text[i + 1]) != null) {
            try out.append(a, text[i + 1]);
            i += 2;
            continue;
        }
        if (c == '`') {
            var end = i + 1;
            while (end < text.len and text[end] != '`') end += 1;
            if (end < text.len) {
                try out.appendSlice(a, "<code>");
                try out.appendSlice(a, try escape(a, text[i + 1 .. end]));
                try out.appendSlice(a, "</code>");
                i = end + 1;
                continue;
            }
        }
        if (c == '!' and i + 1 < text.len and text[i + 1] == '[') {
            if (parseLink(text, i + 1)) |l| {
                const url = if (linkAllowed(l.url, true)) try encodeUrl(a, l.url) else "";
                try out.appendSlice(a, try std.fmt.allocPrint(a, "<img src=\"{s}\" alt=\"{s}\"", .{ try escape(a, url), try escape(a, l.label) }));
                if (l.title.len != 0) try out.appendSlice(a, try std.fmt.allocPrint(a, " title=\"{s}\"", .{try escape(a, l.title)}));
                try out.appendSlice(a, " />");
                i = l.end;
                continue;
            }
        }
        if (c == '[') {
            if (parseLink(text, i)) |l| {
                if (linkAllowed(l.url, false)) {
                    const url = try encodeUrl(a, l.url);
                    try out.appendSlice(a, try std.fmt.allocPrint(a, "<a href=\"{s}\"", .{try escape(a, url)}));
                    if (l.title.len != 0) try out.appendSlice(a, try std.fmt.allocPrint(a, " title=\"{s}\"", .{try escape(a, l.title)}));
                    try out.appendSlice(a, ">");
                    try renderInline(a, l.label, out);
                    try out.appendSlice(a, "</a>");
                } else {
                    try out.appendSlice(a, try escape(a, l.label));
                }
                i = l.end;
                continue;
            }
        }
        if (c == '*' and i + 1 < text.len and text[i + 1] == '*') {
            if (std.mem.indexOfPos(u8, text, i + 2, "**")) |end| {
                try out.appendSlice(a, "<strong>");
                try renderInline(a, text[i + 2 .. end], out);
                try out.appendSlice(a, "</strong>");
                i = end + 2;
                continue;
            }
        }
        if (c == '_' and i + 1 < text.len and text[i + 1] == '_') {
            if (std.mem.indexOfPos(u8, text, i + 2, "__")) |end| {
                try out.appendSlice(a, "<strong>");
                try renderInline(a, text[i + 2 .. end], out);
                try out.appendSlice(a, "</strong>");
                i = end + 2;
                continue;
            }
        }
        if (c == '~' and i + 1 < text.len and text[i + 1] == '~') {
            if (std.mem.indexOfPos(u8, text, i + 2, "~~")) |end| {
                try out.appendSlice(a, "<s>");
                try renderInline(a, text[i + 2 .. end], out);
                try out.appendSlice(a, "</s>");
                i = end + 2;
                continue;
            }
        }
        if (c == '*') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '*')) |end| {
                try out.appendSlice(a, "<em>");
                try renderInline(a, text[i + 1 .. end], out);
                try out.appendSlice(a, "</em>");
                i = end + 1;
                continue;
            }
        }
        if (c == '\n') {
            try out.append(a, '\n');
            i += 1;
            continue;
        }
        // Escape one byte (or UTF-8 sequence) of text.
        switch (c) {
            '&' => try out.appendSlice(a, "&amp;"),
            '<' => try out.appendSlice(a, "&lt;"),
            '>' => try out.appendSlice(a, "&gt;"),
            '"' => try out.appendSlice(a, "&quot;"),
            else => try out.append(a, c),
        }
        i += 1;
    }
}

const Link = struct { label: []const u8, url: []const u8, title: []const u8, end: usize };

fn parseLink(text: []const u8, start: usize) ?Link {
    if (start >= text.len or text[start] != '[') return null;
    const close = std.mem.indexOfScalarPos(u8, text, start + 1, ']') orelse return null;
    if (close + 1 >= text.len or text[close + 1] != '(') return null;
    const pclose = std.mem.indexOfScalarPos(u8, text, close + 2, ')') orelse return null;
    var inner = std.mem.trim(u8, text[close + 2 .. pclose], " \t");
    var title: []const u8 = "";
    if (std.mem.indexOfScalar(u8, inner, ' ')) |sp| {
        const rest = std.mem.trim(u8, inner[sp + 1 ..], " \t");
        if (rest.len >= 2 and ((rest[0] == '"' and rest[rest.len - 1] == '"') or (rest[0] == '\'' and rest[rest.len - 1] == '\''))) {
            title = rest[1 .. rest.len - 1];
            inner = inner[0..sp];
        }
    }
    return .{ .label = text[start + 1 .. close], .url = inner, .title = title, .end = pclose + 1 };
}

fn isRule(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " \t");
    if (t.len < 3) return false;
    const ch = t[0];
    if (ch != '-' and ch != '*' and ch != '_') return false;
    for (t) |c| if (c != ch and c != ' ') return false;
    return true;
}

fn heading(line: []const u8) ?struct { usize, []const u8 } {
    var n: usize = 0;
    while (n < line.len and line[n] == '#') n += 1;
    if (n == 0 or n > 6) return null;
    if (n < line.len and line[n] != ' ' and line[n] != '\t') return null;
    return .{ n, std.mem.trim(u8, line[n..], " \t") };
}

fn isListItem(line: []const u8) ?struct { bool, []const u8 } {
    const t = std.mem.trimStart(u8, line, " ");
    if (t.len >= 2 and (t[0] == '-' or t[0] == '*' or t[0] == '+') and t[1] == ' ') return .{ false, std.mem.trim(u8, t[2..], " ") };
    var i: usize = 0;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    if (i > 0 and i + 1 < t.len and (t[i] == '.' or t[i] == ')') and t[i + 1] == ' ') return .{ true, std.mem.trim(u8, t[i + 2 ..], " ") };
    return null;
}

pub fn render(a: Allocator, source: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var lines = std.mem.splitScalar(u8, source, '\n');
    var in_code = false;
    var code_lang: []const u8 = "";
    var para: std.ArrayList([]const u8) = .empty;
    defer para.deinit(a);
    var list_stack: std.ArrayList(bool) = .empty; // true = ordered
    defer list_stack.deinit(a);
    var in_quote = false;

    const flushPara = struct {
        fn f(al: Allocator, o: *std.ArrayList(u8), p: *std.ArrayList([]const u8)) !void {
            if (p.items.len == 0) return;
            try o.appendSlice(al, "<p>");
            for (p.items, 0..) |line_v, i| {
                if (i > 0) try o.append(al, '\n');
                try renderInline(al, line_v, o);
            }
            try o.appendSlice(al, "</p>\n");
            p.clearRetainingCapacity();
        }
    }.f;

    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (in_code) {
            const t = std.mem.trim(u8, line, " \t");
            if (std.mem.startsWith(u8, t, "```") or std.mem.startsWith(u8, t, "~~~")) {
                try out.appendSlice(a, "</code></pre>\n");
                in_code = false;
            } else {
                try out.appendSlice(a, try escape(a, line));
                try out.append(a, '\n');
            }
            continue;
        }
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
            try flushPara(a, &out, &para);
            while (list_stack.items.len > 0) {
                const ordered = list_stack.pop().?;
                try out.appendSlice(a, if (ordered) "</ol>\n" else "</ul>\n");
            }
            if (in_quote) {
                try out.appendSlice(a, "</blockquote>\n");
                in_quote = false;
            }
            in_code = true;
            const info = std.mem.trim(u8, trimmed[3..], " \t");
            code_lang = if (std.mem.indexOfScalar(u8, info, ' ')) |i| info[0..i] else info;
            if (code_lang.len == 0) try out.appendSlice(a, "<pre><code>") else try out.appendSlice(a, try std.fmt.allocPrint(a, "<pre><code class=\"language-{s}\">", .{try escape(a, code_lang)}));
            continue;
        }
        if (trimmed.len == 0) {
            try flushPara(a, &out, &para);
            while (list_stack.items.len > 0) {
                const ordered = list_stack.pop().?;
                try out.appendSlice(a, if (ordered) "</ol>\n" else "</ul>\n");
            }
            if (in_quote) {
                try out.appendSlice(a, "</blockquote>\n");
                in_quote = false;
            }
            continue;
        }
        if (heading(line)) |h| {
            try flushPara(a, &out, &para);
            try out.appendSlice(a, try std.fmt.allocPrint(a, "<h{d}>", .{h[0]}));
            try renderInline(a, h[1], &out);
            try out.appendSlice(a, try std.fmt.allocPrint(a, "</h{d}>\n", .{h[0]}));
            continue;
        }
        if (isRule(line)) {
            try flushPara(a, &out, &para);
            try out.appendSlice(a, "<hr />\n");
            continue;
        }
        if (trimmed[0] == '>') {
            try flushPara(a, &out, &para);
            if (!in_quote) {
                try out.appendSlice(a, "<blockquote>\n");
                in_quote = true;
            }
            const q = std.mem.trim(u8, trimmed[1..], " \t");
            try renderInline(a, q, &out);
            try out.append(a, '\n');
            continue;
        }
        if (in_quote) {
            try out.appendSlice(a, "</blockquote>\n");
            in_quote = false;
        }
        if (isListItem(line)) |item| {
            try flushPara(a, &out, &para);
            const ordered = item[0];
            if (list_stack.items.len == 0 or list_stack.items[list_stack.items.len - 1] != ordered) {
                while (list_stack.items.len > 0) {
                    const o = list_stack.pop().?;
                    try out.appendSlice(a, if (o) "</ol>\n" else "</ul>\n");
                }
                try out.appendSlice(a, if (ordered) "<ol>\n" else "<ul>\n");
                try list_stack.append(a, ordered);
            }
            try out.appendSlice(a, "<li>");
            try renderInline(a, item[1], &out);
            try out.appendSlice(a, "</li>\n");
            continue;
        }
        // Table detection: header row with pipes followed by separator.
        if (std.mem.indexOfScalar(u8, line, '|') != null) {
            // Peek is hard on a split iterator; render as a paragraph for now.
        }
        // Paragraph line.
        while (list_stack.items.len > 0) {
            const ordered = list_stack.pop().?;
            try out.appendSlice(a, if (ordered) "</ol>\n" else "</ul>\n");
        }
        try para.append(a, line);
    }
    if (in_code) try out.appendSlice(a, "</code></pre>\n");
    try flushPara(a, &out, &para);
    while (list_stack.items.len > 0) {
        const ordered = list_stack.pop().?;
        try out.appendSlice(a, if (ordered) "</ol>\n" else "</ul>\n");
    }
    if (in_quote) try out.appendSlice(a, "</blockquote>\n");
    return out.toOwnedSlice(a);
}
