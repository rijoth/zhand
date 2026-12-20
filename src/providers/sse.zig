//! Server-sent events: incremental (event, data) pairs from a byte reader.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("../core.zig");

pub const MaxFrame = 16 * 1024 * 1024;

/// Reads events until EOF or `cb` returns true. `event` is null when the frame had no event field.
pub fn forEach(
    a: Allocator,
    reader: *Io.Reader,
    ctx: anytype,
    comptime cb: fn (@TypeOf(ctx), ?[]const u8, []const u8) anyerror!bool,
) anyerror!void {
    var event_name: ?[]u8 = null;
    defer if (event_name) |e| a.free(e);
    var data_buf: std.ArrayList(u8) = .empty;
    defer data_buf.deinit(a);
    var has_data = false;
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(a);

    while (true) {
        line_buf.clearRetainingCapacity();
        var got_eof = false;
        while (true) {
            const b = reader.takeByte() catch |e| switch (e) {
                error.EndOfStream => {
                    got_eof = true;
                    break;
                },
                else => return e,
            };
            if (b == '\n') break;
            if (line_buf.items.len >= MaxFrame) return error.StreamTooLong;
            try line_buf.append(a, b);
        }
        if (line_buf.items.len > 0 and line_buf.items[line_buf.items.len - 1] == '\r') {
            _ = line_buf.pop();
        }
        // reference decodes each SSE line with `String::from_utf8_lossy`; JSON strings carrying raw
        // non-UTF-8 bytes still parse after the replacement.
        var lossy_line: ?[]u8 = null;
        defer if (lossy_line) |b| a.free(b);
        const line: []const u8 = blk: {
            if (std.unicode.utf8ValidateSlice(line_buf.items)) break :blk line_buf.items;
            lossy_line = try core.lossyUtf8(a, line_buf.items);
            break :blk lossy_line.?;
        };
        if (got_eof and line.len == 0) {
            if (has_data) {
                _ = try cb(ctx, event_name, data_buf.items);
            }
            return;
        }
        if (line.len == 0) {
            if (has_data) {
                if (try cb(ctx, event_name, data_buf.items)) return;
            }
            if (event_name) |e| {
                a.free(e);
                event_name = null;
            }
            data_buf.clearRetainingCapacity();
            has_data = false;
        } else if (line[0] == ':') {
            // comment
        } else {
            var field = line;
            var value: []const u8 = "";
            if (std.mem.indexOfScalar(u8, line, ':')) |idx| {
                field = line[0..idx];
                value = line[idx + 1 ..];
                if (value.len > 0 and value[0] == ' ') value = value[1..];
            }
            if (std.mem.eql(u8, field, "event")) {
                if (event_name) |e| a.free(e);
                event_name = try a.dupe(u8, value);
            } else if (std.mem.eql(u8, field, "data")) {
                if (has_data) try data_buf.append(a, '\n');
                try data_buf.appendSlice(a, value);
                has_data = true;
            }
        }
        if (got_eof) {
            if (has_data) {
                _ = try cb(ctx, event_name, data_buf.items);
            }
            return;
        }
    }
}
