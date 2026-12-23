//! System clipboard integration for images and text. Image paste reads PNG bytes from the
//! terminal's clipboard through platform tools (`wl-paste`, `xclip`, or macOS `osascript`/`sips`);
//! copy writes through `pbcopy`/`wl-copy`/`xclip` and falls back to OSC 52 for text. Commands are
//! time-limited and stdout is bounded to the configured image limit before allocation.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = std.c;
const W = std.posix.W;
const env = @import("env.zig");
const core = @import("core.zig");
const fsutil = @import("fsutil.zig");

pub const ReadResult = union(enum) {
    ok: []u8,
    none,
    too_large,
};

pub const Platform = enum { linux, macos };

pub const Options = struct {
    platform: Platform,
    path: []const u8,
    wayland: bool,
};

pub const CopyMethod = enum { system, osc52 };

pub const CopyOptions = struct {
    platform: Platform,
    path: []const u8,
    wayland: bool,
    ssh: bool,
};

pub fn hostPlatform() Platform {
    return if (builtin.os.tag == .macos) .macos else .linux;
}

fn currentOptions() Options {
    return .{
        .platform = hostPlatform(),
        .path = env.get("PATH") orelse "",
        .wayland = env.isSet("WAYLAND_DISPLAY"),
    };
}

fn currentCopyOptions() CopyOptions {
    return .{
        .platform = hostPlatform(),
        .path = env.get("PATH") orelse "",
        .wayland = env.isSet("WAYLAND_DISPLAY"),
        .ssh = env.isSet("SSH_CONNECTION"),
    };
}

fn timeoutMs(ms: i64) Io.Timeout {
    return .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(ms) } };
}

fn findExecutable(io: Io, a: Allocator, path_env: []const u8, name: []const u8) ?[]u8 {
    if (path_env.len == 0) return null;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const base = if (dir.len == 0) "." else dir;
        const full = std.fs.path.join(a, &.{ base, name }) catch continue;
        if (fsutil.exists(io, full)) return full;
        a.free(full);
    }
    return null;
}

const Capture = union(enum) { ok: []u8, too_large, fail };

fn runCapture(io: Io, a: Allocator, argv: []const []const u8, max_stdout: usize, timeout_ms: i64) Capture {
    const res = std.process.run(a, io, .{
        .argv = argv,
        .stdout_limit = .limited(max_stdout),
        .stderr_limit = .limited(64_000),
        .timeout = timeoutMs(timeout_ms),
    }) catch |e| switch (e) {
        error.StreamTooLong => return .too_large,
        else => return .fail,
    };
    defer a.free(res.stderr);
    const exited_ok = switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!exited_ok) {
        a.free(res.stdout);
        return .fail;
    }
    return .{ .ok = res.stdout };
}

fn hasMimeType(listing: []const u8, want: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, listing, " \t\r\n");
    while (it.next()) |token| if (std.mem.eql(u8, token, want)) return true;
    return false;
}

fn fetchCapture(io: Io, a: Allocator, argv: []const []const u8, max_bytes: usize) ReadResult {
    switch (runCapture(io, a, argv, max_bytes, 5000)) {
        .ok => |bytes| {
            if (bytes.len == 0) {
                a.free(bytes);
                return .none;
            }
            return .{ .ok = bytes };
        },
        .too_large => return .too_large,
        .fail => return .none,
    }
}

fn readLinux(io: Io, a: Allocator, max_bytes: usize, opts: Options) ReadResult {
    if (opts.wayland) {
        if (findExecutable(io, a, opts.path, "wl-paste")) |exe| {
            defer a.free(exe);
            const listed = runCapture(io, a, &.{ exe, "--list-types" }, 64 * 1024, 5000);
            switch (listed) {
                .ok => |types| {
                    defer a.free(types);
                    if (hasMimeType(types, "image/png")) {
                        return fetchCapture(io, a, &.{ exe, "--type", "image/png" }, max_bytes);
                    }
                },
                else => {},
            }
        }
    }
    if (findExecutable(io, a, opts.path, "xclip")) |exe| {
        defer a.free(exe);
        const listed = runCapture(io, a, &.{ exe, "-selection", "clipboard", "-t", "TARGETS", "-o" }, 64 * 1024, 5000);
        switch (listed) {
            .ok => |targets| {
                defer a.free(targets);
                if (hasMimeType(targets, "image/png")) {
                    return fetchCapture(io, a, &.{ exe, "-selection", "clipboard", "-t", "image/png", "-o" }, max_bytes);
                }
            },
            else => {},
        }
    }
    return .none;
}

fn readBoundedFile(io: Io, a: Allocator, path: []const u8, max_bytes: usize) ReadResult {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return .none;
    if (st.kind != .file or st.size == 0) return .none;
    if (st.size > max_bytes) return .too_large;
    const data = fsutil.readFile(io, a, path, max_bytes) orelse return .none;
    if (data.len == 0) {
        a.free(data);
        return .none;
    }
    return .{ .ok = data };
}

fn runQuiet(io: Io, a: Allocator, argv: []const []const u8, timeout_ms: i64) bool {
    const res = std.process.run(a, io, .{
        .argv = argv,
        .stdout_limit = .limited(64_000),
        .stderr_limit = .limited(64_000),
        .timeout = timeoutMs(timeout_ms),
    }) catch return false;
    a.free(res.stdout);
    a.free(res.stderr);
    return switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn readMacClass(io: Io, a: Allocator, class: []const u8, path: []const u8) bool {
    const script = std.fmt.allocPrint(a,
        \\set f to (open for access POSIX file "{s}" with write permission)
        \\try
        \\write (the clipboard as «class {s}») to f
        \\end try
        \\close access f
    , .{ path, class }) catch return false;
    defer a.free(script);
    return runQuiet(io, a, &.{ "osascript", "-e", script }, 5000);
}

fn readMac(io: Io, a: Allocator, max_bytes: usize) ReadResult {
    const base = env.getOr("TMPDIR", "/tmp");
    const rnd = core.randomHex(io, a, 6) catch "000000";
    const tmp = std.fmt.allocPrint(a, "{s}/zhand-clip-{d}-{s}", .{ base, c.getpid(), rnd }) catch return .none;
    defer a.free(tmp);
    Io.Dir.cwd().createDir(io, tmp, @enumFromInt(0o700)) catch return .none;
    defer Io.Dir.cwd().deleteTree(io, tmp) catch {};
    const png = std.fmt.allocPrint(a, "{s}/clip.png", .{tmp}) catch return .none;
    defer a.free(png);
    if (readMacClass(io, a, "PNGf", png) or fsutil.exists(io, png)) {
        switch (readBoundedFile(io, a, png, max_bytes)) {
            .ok => |bytes| return .{ .ok = bytes },
            .too_large => return .too_large,
            .none => {},
        }
    }
    const tiff = std.fmt.allocPrint(a, "{s}/clip.tiff", .{tmp}) catch return .none;
    defer a.free(tiff);
    if (!readMacClass(io, a, "TIFF", tiff) and !fsutil.exists(io, tiff)) return .none;
    const st = Io.Dir.cwd().statFile(io, tiff, .{}) catch return .none;
    if (st.kind != .file or st.size == 0) return .none;
    // sips converts a macOS TIFF clipboard image to PNG before it is read.
    _ = runQuiet(io, a, &.{ "sips", "-s", "format", "png", tiff, "--out", png }, 10_000);
    return readBoundedFile(io, a, png, max_bytes);
}

/// Reads the image on the system clipboard as PNG/JPEG/GIF/WebP bytes, bounded by `max_bytes`.
pub fn readImageOpts(io: Io, a: Allocator, max_bytes: usize, opts: Options) ReadResult {
    if (max_bytes == 0) return .none;
    return switch (opts.platform) {
        .linux => readLinux(io, a, max_bytes, opts),
        .macos => readMac(io, a, max_bytes),
    };
}

pub fn readImage(io: Io, a: Allocator, max_bytes: usize) ReadResult {
    return readImageOpts(io, a, max_bytes, currentOptions());
}

fn closeChild(io: Io, child: *std.process.Child) void {
    if (child.stdin) |f| {
        f.close(io);
        child.stdin = null;
    }
    if (child.stdout) |f| {
        f.close(io);
        child.stdout = null;
    }
    if (child.stderr) |f| {
        f.close(io);
        child.stderr = null;
    }
    child.id = null;
}

/// Waits for a copy helper without the descendant-reaping used by tool commands: wl-copy/xclip
/// fork a small server that keeps serving the clipboard after the parent exits.
fn waitCopyChild(io: Io, child: *std.process.Child, timeout_ms: i64) bool {
    const start = core.now();
    const limit = @as(f64, @floatFromInt(timeout_ms)) / 1000.0;
    while (true) {
        const pid = child.id orelse return false;
        var status: c_int = 0;
        const r = c.waitpid(pid, &status, W.NOHANG);
        if (r == pid) {
            const s: u32 = @bitCast(status);
            const ok = W.IFEXITED(s) and W.EXITSTATUS(s) == 0;
            closeChild(io, child);
            return ok;
        }
        if (r == -1) {
            closeChild(io, child);
            return false;
        }
        if (core.now() - start >= limit) {
            std.posix.kill(pid, .KILL) catch {};
            _ = c.waitpid(pid, &status, 0);
            closeChild(io, child);
            return false;
        }
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
}

fn copyThrough(io: Io, a: Allocator, path: []const u8, argv: []const []const u8, bytes: []const u8, timeout_ms: i64) bool {
    const exe = findExecutable(io, a, path, argv[0]) orelse return false;
    defer a.free(exe);
    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(a);
    full.append(a, exe) catch return false;
    for (argv[1..]) |arg| full.append(a, arg) catch return false;
    var child = std.process.spawn(io, .{
        .argv = full.items,
        .cwd = .inherit,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    var wrote = true;
    if (child.stdin) |f| {
        f.writeStreamingAll(io, bytes) catch {
            wrote = false;
        };
        f.close(io);
        child.stdin = null;
    }
    const exited_ok = waitCopyChild(io, &child, timeout_ms);
    return wrote and exited_ok;
}

fn copyTextOptsInner(io: Io, a: Allocator, text: []const u8, opts: CopyOptions) CopyMethod {
    if (opts.ssh) return .osc52;
    if (opts.platform == .macos) {
        if (copyThrough(io, a, opts.path, &.{"pbcopy"}, text, 2000)) return .system;
    }
    if (copyThrough(io, a, opts.path, &.{"wl-copy"}, text, 2000)) return .system;
    if (copyThrough(io, a, opts.path, &.{ "xclip", "-selection", "clipboard" }, text, 2000)) return .system;
    return .osc52;
}

/// Copies UTF-8 text through the system clipboard tool, or returns `.osc52` when the caller should
/// emit the terminal escape sequence (warden terminals, SSH sessions, no tool installed).
pub fn copyTextOpts(io: Io, a: Allocator, text: []const u8, opts: CopyOptions) CopyMethod {
    return copyTextOptsInner(io, a, text, opts);
}

pub fn copyText(io: Io, a: Allocator, text: []const u8) CopyMethod {
    return copyTextOptsInner(io, a, text, currentCopyOptions());
}

fn copyMacImage(io: Io, a: Allocator, bytes: []const u8, mime: []const u8) bool {
    const base = env.getOr("TMPDIR", "/tmp");
    const rnd = core.randomHex(io, a, 6) catch "000000";
    const tmp = std.fmt.allocPrint(a, "{s}/zhand-clip-{d}-{s}", .{ base, c.getpid(), rnd }) catch return false;
    defer a.free(tmp);
    Io.Dir.cwd().createDir(io, tmp, @enumFromInt(0o700)) catch return false;
    defer Io.Dir.cwd().deleteTree(io, tmp) catch {};
    const ext = if (std.mem.eql(u8, mime, "image/jpeg")) "jpg" else if (std.mem.eql(u8, mime, "image/gif")) "gif" else if (std.mem.eql(u8, mime, "image/webp")) "webp" else "png";
    const src = std.fmt.allocPrint(a, "{s}/clip.{s}", .{ tmp, ext }) catch return false;
    defer a.free(src);
    fsutil.writeFile(io, a, src, bytes, 0o600) catch return false;
    var png_path: []const u8 = src;
    var converted_path: ?[]u8 = null;
    defer if (converted_path) |p| a.free(p);
    if (!std.mem.eql(u8, ext, "png")) {
        const out = std.fmt.allocPrint(a, "{s}/clip.png", .{tmp}) catch return false;
        if (runQuiet(io, a, &.{ "sips", "-s", "format", "png", src, "--out", out }, 10_000)) {
            converted_path = out;
            png_path = out;
        } else {
            a.free(out);
            return false;
        }
    }
    const script = std.fmt.allocPrint(a,
        \\set the clipboard to (read (POSIX file "{s}") as «class PNGf»)
    , .{png_path}) catch return false;
    defer a.free(script);
    return runQuiet(io, a, &.{ "osascript", "-e", script }, 5000);
}

fn copyImageOptsInner(io: Io, a: Allocator, bytes: []const u8, mime: []const u8, opts: CopyOptions) bool {
    if (opts.ssh or bytes.len == 0) return false;
    if (opts.platform == .macos) return copyMacImage(io, a, bytes, mime);
    if (copyThrough(io, a, opts.path, &.{ "wl-copy", "--type", mime }, bytes, 2000)) return true;
    if (copyThrough(io, a, opts.path, &.{ "xclip", "-selection", "clipboard", "-t", mime, "-i" }, bytes, 2000)) return true;
    return false;
}

/// Copies an encoded image (PNG/JPEG/GIF/WebP) to the system clipboard. OSC 52 cannot carry
/// images, so false means no usable clipboard tool was available.
pub fn copyImageOpts(io: Io, a: Allocator, bytes: []const u8, mime: []const u8, opts: CopyOptions) bool {
    return copyImageOptsInner(io, a, bytes, mime, opts);
}

pub fn copyImage(io: Io, a: Allocator, bytes: []const u8, mime: []const u8) bool {
    return copyImageOptsInner(io, a, bytes, mime, currentCopyOptions());
}

/// OSC 52 clipboard escape sequence for text, used when no system clipboard tool is available.
pub fn osc52(a: Allocator, text: []const u8) ![]u8 {
    const prefix = "\x1b]52;c;";
    const suffix = "\x07";
    const b64_len = std.base64.standard.Encoder.calcSize(text.len);
    const out = try a.alloc(u8, prefix.len + b64_len + suffix.len);
    @memcpy(out[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(out[prefix.len .. prefix.len + b64_len], text);
    @memcpy(out[prefix.len + b64_len ..], suffix);
    return out;
}

fn tokenEnd(text: []const u8, start: usize) ?usize {
    const prefix = "[Image #";
    if (!std.mem.startsWith(u8, text[start..], prefix)) return null;
    var i = start + prefix.len;
    const digits_start = i;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) {}
    if (i == digits_start or i >= text.len or text[i] != ']') return null;
    return i + 1;
}

pub fn hasImageToken(text: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, "[Image #")) |at| {
        if (tokenEnd(text, at) != null) return true;
        from = at + 1;
    }
    return false;
}

pub fn hasImageTokenId(text: []const u8, id: usize) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, "[Image #")) |at| {
        if (tokenEnd(text, at)) |end| {
            const digits = text[at + "[Image #".len .. end - 1];
            if (std.fmt.parseInt(usize, digits, 10)) |n| {
                if (n == id) return true;
            } else |_| {}
        }
        from = at + 1;
    }
    return false;
}

/// Removes `[Image #N]` placeholders (and one optional space after each) from a message before it
/// is stored in history, matching FreeHand `for_history`.
pub fn stripImageTokens(a: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '[') {
            if (tokenEnd(text, i)) |end| {
                i = end;
                if (i < text.len and text[i] == ' ') i += 1;
                continue;
            }
        }
        try out.append(a, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

test "image tokens are detected and stripped for history" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(hasImageToken("[Image #1] look"));
    try std.testing.expect(hasImageToken("a [Image #12]"));
    try std.testing.expect(!hasImageToken("[Image #] text"));
    try std.testing.expect(!hasImageToken("[Image #x] text"));
    try std.testing.expect(!hasImageToken("Image #1"));
    try std.testing.expect(hasImageTokenId("a [Image #12] b [Image #3]", 3));
    try std.testing.expect(!hasImageTokenId("a [Image #12]", 1));
    const stripped = try stripImageTokens(a, "[Image #1] look [Image #2] twice");
    try std.testing.expectEqualStrings("look twice", stripped);
    const only = try stripImageTokens(a, "[Image #7] ");
    try std.testing.expectEqualStrings("", only);
    const plain = try stripImageTokens(a, "keep [Image # text");
    try std.testing.expectEqualStrings("keep [Image # text", plain);
}

test "OSC 52 encodes text for the terminal clipboard" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const seq = try osc52(a, "hi");
    try std.testing.expectEqualStrings("\x1b]52;c;aGk=\x07", seq);
}

fn writeScript(io: Io, a: Allocator, path: []const u8, body: []const u8) !void {
    try fsutil.writeFile(io, a, path, body, 0o755);
}

test "clipboard image read uses wl-paste or xclip with bounds" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fmt.allocPrint(a, "/tmp/zhand-clip-test-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    defer fsutil.removeTree(io, dir);
    fsutil.makePath(io, dir);
    const png = "\x89PNG\r\n\x1a\nclip-fixture";
    const fixture = try std.fs.path.join(a, &.{ dir, "fixture.png" });
    try fsutil.writeFile(io, a, fixture, png, 0o600);
    const wl = try std.fs.path.join(a, &.{ dir, "wl-paste" });
    const script = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\if [ "$1" = "--list-types" ]; then printf 'text/plain\nimage/png\n'; exit 0; fi
        \\if [ "$1" = "--type" ] && [ "$2" = "image/png" ]; then cat '{s}'; exit 0; fi
        \\exit 1
    , .{fixture});
    try writeScript(io, a, wl, script);

    const opts: Options = .{ .platform = .linux, .path = dir, .wayland = true };
    switch (readImageOpts(io, a, 4096, opts)) {
        .ok => |bytes| try std.testing.expectEqualStrings(png, bytes),
        else => return error.TestUnexpectedResult,
    }
    switch (readImageOpts(io, a, 4, opts)) {
        .too_large => {},
        else => return error.TestUnexpectedResult,
    }
    // Without WAYLAND_DISPLAY the xclip path is tried instead.
    const xclip = try std.fs.path.join(a, &.{ dir, "xclip" });
    const xscript = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\case "$*" in
        \\  *TARGETS*) printf 'TARGETS\nimage/png\n' ;;
        \\  *image/png*) cat '{s}' ;;
        \\  *) exit 1 ;;
        \\esac
    , .{fixture});
    try writeScript(io, a, xclip, xscript);
    switch (readImageOpts(io, a, 4096, .{ .platform = .linux, .path = dir, .wayland = false })) {
        .ok => |bytes| try std.testing.expectEqualStrings(png, bytes),
        else => return error.TestUnexpectedResult,
    }
    // No matching MIME type reports no image.
    fsutil.removeFile(io, xclip);
    try fsutil.writeFile(io, a, wl, "#!/bin/sh\nif [ \"$1\" = \"--list-types\" ]; then echo text/plain; fi\nexit 1\n", 0o755);
    switch (readImageOpts(io, a, 4096, opts)) {
        .none => {},
        else => return error.TestUnexpectedResult,
    }
}

test "clipboard copy uses a system tool with bounded input and falls back on SSH" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fmt.allocPrint(a, "/tmp/zhand-clip-copy-{s}", .{core.randomHex(io, a, 6) catch "000000"});
    defer fsutil.removeTree(io, dir);
    fsutil.makePath(io, dir);
    const out = try std.fs.path.join(a, &.{ dir, "copied.bin" });
    const wl = try std.fs.path.join(a, &.{ dir, "wl-copy" });
    const script = try std.fmt.allocPrint(a, "#!/bin/sh\ncat > '{s}'\n", .{out});
    try writeScript(io, a, wl, script);
    const opts: CopyOptions = .{ .platform = .linux, .path = dir, .wayland = true, .ssh = false };
    try std.testing.expectEqual(CopyMethod.system, copyTextOpts(io, a, "copy me", opts));
    try std.testing.expectEqualStrings("copy me", fsutil.readFileNoLimit(io, a, out).?);
    const png = "\x89PNG\r\n\x1a\nimage-copy";
    try std.testing.expect(copyImageOpts(io, a, png, "image/png", opts));
    try std.testing.expectEqualStrings(png, fsutil.readFileNoLimit(io, a, out).?);
    // SSH sessions use OSC 52 for text and cannot copy images through the terminal.
    const ssh_opts: CopyOptions = .{ .platform = .linux, .path = dir, .wayland = true, .ssh = true };
    try std.testing.expectEqual(CopyMethod.osc52, copyTextOpts(io, a, "x", ssh_opts));
    try std.testing.expect(!copyImageOpts(io, a, png, "image/png", ssh_opts));
}
