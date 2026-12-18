//! Integrated PTY terminals: a shell in the workspace with scrollback, resize, input, and owner-scoped cleanup.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const core = @import("core.zig");
const fsutil = @import("fsutil.zig");
const env = @import("env.zig");

const c = std.c;
const Winsize = extern struct { ws_row: u16, ws_col: u16, ws_xpixel: u16, ws_ypixel: u16 };
const TIOCSWINSZ: c_int = 0x5414;
const TIOCSCTTY: c_int = 0x540E;

extern "c" fn openpty(amaster: *c_int, aslave: *c_int, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const Winsize) c_int;

const MAX_SCROLLBACK: usize = 512 * 1024;

pub const Terminal = struct {
    io: Io,
    a: Allocator,
    id: []const u8,
    owner: []const u8,
    cwd: []const u8,
    started: f64,
    name: []const u8,
    master: Io.File,
    pid: c.pid_t,
    scrollback: std.ArrayList(u8) = .empty,
    base_offset: u64 = 0,
    exit_status: ?i32 = null,
    alive: bool = true,

    pub fn start(io: Io, a: Allocator, cwd: []const u8, owner: []const u8, rows: u16, cols: u16) union(enum) { ok: *Terminal, err: []const u8 } {
        var master: c_int = 0;
        var slave: c_int = 0;
        if (openpty(&master, &slave, null, null, null) != 0) return .{ .err = "cannot open a PTY" };
        // Set master nonblocking and close-on-exec.
        const flags = c.fcntl(master, c.F.GETFL);
        if (flags >= 0) _ = c.fcntl(master, c.F.SETFL, flags | @as(c_int, @intCast(0x800))); // O_NONBLOCK
        _ = c.fcntl(master, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        _ = c.fcntl(slave, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        var ws = Winsize{ .ws_row = rows, .ws_col = cols, .ws_xpixel = 0, .ws_ypixel = 0 };
        _ = c.ioctl(slave, TIOCSWINSZ, &ws);

        const shell = env.getOr("SHELL", "/bin/bash");
        const shell_z = a.dupeZ(u8, shell) catch return .{ .err = "out of memory" };
        const cwd_z = a.dupeZ(u8, cwd) catch return .{ .err = "out of memory" };
        const arg0_z = a.dupeZ(u8, shell) catch return .{ .err = "out of memory" };
        const arg1_z = a.dupeZ(u8, "-i") catch return .{ .err = "out of memory" };
        var argv_list = [_]?[*:0]const u8{ arg0_z.ptr, arg1_z.ptr, null };
        // Environment: inherit, with TERM/COLORTERM set for xterm-256color.
        var env_map = std.process.Environ.createMap(env.current, a) catch return .{ .err = "cannot read environment" };
        defer env_map.deinit();
        env_map.put("TERM", "xterm-256color") catch {};
        env_map.put("COLORTERM", "truecolor") catch {};
        var envp_list: std.ArrayList(?[*:0]const u8) = .empty;
        defer envp_list.deinit(a);
        for (env_map.keys(), env_map.values()) |k, v| {
            const line_plain = std.fmt.allocPrint(a, "{s}={s}", .{ k, v }) catch continue;
            const line = a.dupeZ(u8, line_plain) catch continue;
            envp_list.append(a, line.ptr) catch {};
        }
        envp_list.append(a, null) catch {};
        const envp: [*:null]const ?[*:0]const u8 = @ptrCast(envp_list.items.ptr);

        const pid = c.fork();
        if (pid < 0) {
            _ = c.close(master);
            _ = c.close(slave);
            return .{ .err = "cannot start a terminal process" };
        }
        if (pid == 0) {
            _ = c.close(master);
            _ = c.setsid();
            _ = c.dup2(slave, 0);
            _ = c.dup2(slave, 1);
            _ = c.dup2(slave, 2);
            if (slave > 2) _ = c.close(slave);
            _ = c.ioctl(0, TIOCSCTTY, @as(c_int, 0));
            _ = c.chdir(cwd_z.ptr);
            _ = c.execve(shell_z.ptr, @ptrCast(&argv_list), envp);
            c._exit(127);
        }
        _ = c.close(slave);
        const term = a.create(Terminal) catch return .{ .err = "out of memory" };
        const rnd = core.randomHex(io, a, 8) catch "00000000";
        term.* = .{
            .io = io,
            .a = a,
            .id = rnd,
            .owner = a.dupe(u8, owner) catch owner,
            .cwd = a.dupe(u8, cwd) catch cwd,
            .started = core.now(),
            .name = "",
            .master = .{ .handle = master, .flags = .{ .nonblocking = true } },
            .pid = @intCast(pid),
        };
        return .{ .ok = term };
    }

    pub fn setName(self: *Terminal, name: []const u8) void {
        self.name = self.a.dupe(u8, name) catch self.name;
    }

    fn reap(self: *Terminal) void {
        if (!self.alive) return;
        var status: c_int = 0;
        const r = c.waitpid(self.pid, &status, std.posix.W.NOHANG);
        if (r == self.pid) {
            const s: u32 = @bitCast(status);
            if (std.posix.W.IFEXITED(s)) {
                self.exit_status = @intCast(std.posix.W.EXITSTATUS(s));
            } else if (std.posix.W.IFSIGNALED(s)) {
                self.exit_status = -@as(i32, @intCast(@intFromEnum(std.posix.W.TERMSIG(s))));
            } else self.exit_status = 0;
            self.alive = false;
        }
    }

    fn drain(self: *Terminal) void {
        var buf: [8192]u8 = undefined;
        while (true) {
            const n = self.master.readStreaming(self.io, &.{&buf}) catch break;
            if (n == 0) break;
            self.scrollback.appendSlice(self.a, buf[0..n]) catch break;
            if (self.scrollback.items.len > MAX_SCROLLBACK) {
                const excess = self.scrollback.items.len - MAX_SCROLLBACK;
                std.mem.copyForwards(u8, self.scrollback.items[0..MAX_SCROLLBACK], self.scrollback.items[excess..]);
                self.scrollback.shrinkRetainingCapacity(MAX_SCROLLBACK);
                self.base_offset += excess;
            }
        }
        self.reap();
    }

    pub fn read(self: *Terminal, after: u64) J {
        self.drain();
        var out = JS.obj();
        JS.putStr(self.a, &out, "id", self.id) catch {};
        JS.putStr(self.a, &out, "cwd", self.cwd) catch {};
        JS.putStr(self.a, &out, "owner", self.owner) catch {};
        JS.putFloat(self.a, &out, "started", self.started) catch {};
        JS.putStr(self.a, &out, "name", self.name) catch {};
        const end_offset = self.base_offset + self.scrollback.items.len;
        const from_off: u64 = @max(after, self.base_offset);
        const from: usize = if (from_off >= end_offset) self.scrollback.items.len else @intCast(from_off - self.base_offset);
        JS.putStr(self.a, &out, "output", self.scrollback.items[from..]) catch {};
        JS.putBool(self.a, &out, "reset", after < self.base_offset) catch {};
        JS.putInt(self.a, &out, "cursor", @intCast(end_offset)) catch {};
        if (self.exit_status) |code| JS.putInt(self.a, &out, "exit", code) catch {} else JS.putNull(self.a, &out, "exit") catch {};
        return out;
    }

    pub fn write(self: *Terminal, text: []const u8) ?[]const u8 {
        if (!self.alive) return "This terminal has exited. Start a new terminal.";
        if (text.len > 65536) return "Terminal input is limited to 64 KB.";
        var data = text;
        const deadline = core.now() + 2.0;
        while (data.len > 0) {
            const n = c.write(self.master.handle, data.ptr, data.len);
            if (n >= 0) {
                data = data[@intCast(n)..];
                continue;
            }
            if (core.now() >= deadline) return "Terminal input is blocked; only part of the paste may have been accepted.";
            var fds = [_]std.posix.pollfd{.{ .fd = self.master.handle, .events = std.posix.POLL.OUT, .revents = 0 }};
            _ = std.posix.poll(&fds, 100) catch {};
            self.reap();
            if (!self.alive) return "This terminal has closed.";
        }
        return null;
    }

    pub fn resize(self: *Terminal, rows_in: i64, cols_in: i64) void {
        if (!self.alive) return;
        const rows: u16 = @intCast(std.math.clamp(rows_in, 2, 200));
        const cols: u16 = @intCast(std.math.clamp(cols_in, 10, 500));
        var ws = Winsize{ .ws_row = rows, .ws_col = cols, .ws_xpixel = 0, .ws_ypixel = 0 };
        _ = c.ioctl(self.master.handle, TIOCSWINSZ, &ws);
        std.posix.kill(-self.pid, .WINCH) catch {};
    }

    pub fn close(self: *Terminal) void {
        if (!self.alive) return;
        std.posix.kill(-self.pid, .HUP) catch {
            self.alive = false;
            self.master.close(self.io);
            return;
        };
        const deadline = core.now() + 2.0;
        while (core.now() < deadline) {
            self.reap();
            if (!self.alive) break;
            self.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        if (self.alive) {
            std.posix.kill(-self.pid, .KILL) catch {};
            var status: c_int = 0;
            _ = c.waitpid(self.pid, &status, 0);
            self.alive = false;
        }
        self.master.close(self.io);
    }
};

pub const Manager = struct {
    io: Io,
    a: Allocator,
    mutex: Io.Mutex = .init,
    items: std.ArrayList(*Terminal) = .empty,

    pub fn start(self: *Manager, cwd: []const u8, owner: []const u8, name: []const u8, command: ?[]const u8, rows: u16, cols: u16) union(enum) { ok: J, err: []const u8 } {
        self.mutex.lock(self.io) catch return .{ .err = "terminals are locked" };
        defer self.mutex.unlock(self.io);
        if (self.items.items.len >= 12) return .{ .err = "Close a terminal before opening another (maximum 12)." };
        const res = Terminal.start(self.io, self.a, cwd, owner, rows, cols);
        const term = switch (res) {
            .ok => |t| t,
            .err => |m| return .{ .err = m },
        };
        if (name.len != 0) term.setName(@import("compaction.zig").utf8Take(name, 60));
        self.items.append(self.a, term) catch {};
        if (command) |cmd| {
            if (cmd.len != 0) {
                const line = std.fmt.allocPrint(self.a, "{s}\r", .{std.mem.trim(u8, cmd, " \t\r\n")}) catch "";
                _ = term.write(line);
            }
        }
        return .{ .ok = term.read(0) };
    }

    pub fn readAll(self: *Manager, owner: []const u8, id: []const u8, after: u64) J {
        self.mutex.lock(self.io) catch return JS.obj();
        defer self.mutex.unlock(self.io);
        var items = JS.arr(self.a);
        for (self.items.items) |term| {
            if (!std.mem.eql(u8, term.owner, owner)) continue;
            if (id.len != 0 and !std.mem.eql(u8, term.id, id)) continue;
            items.array.append(term.read(after)) catch {};
        }
        var out = JS.obj();
        JS.put(self.a, &out, "items", items) catch {};
        return out;
    }

    pub fn control(self: *Manager, owner: []const u8, action: []const u8, id: []const u8, data: J) union(enum) { ok: J, err: []const u8 } {
        self.mutex.lock(self.io) catch return .{ .err = "terminals are locked" };
        defer self.mutex.unlock(self.io);
        var found: ?*Terminal = null;
        for (self.items.items) |term| {
            if (std.mem.eql(u8, term.id, id) and std.mem.eql(u8, term.owner, owner)) found = term;
        }
        const term = found orelse return .{ .err = "No such terminal in this session." };
        if (std.mem.eql(u8, action, "input")) {
            const text = JS.string(data, "text") orelse return .{ .err = "Terminal input must be text." };
            if (term.write(text)) |m| return .{ .err = m };
        } else if (std.mem.eql(u8, action, "resize")) {
            term.resize(JS.intField(data, "rows"), JS.intField(data, "cols"));
        } else if (std.mem.eql(u8, action, "close")) {
            term.close();
            var i: usize = 0;
            while (i < self.items.items.len) {
                if (self.items.items[i] == term) {
                    _ = self.items.orderedRemove(i);
                } else i += 1;
            }
        } else return .{ .err = "Unknown terminal operation." };
        var out = JS.obj();
        JS.putBool(self.a, &out, "ok", true) catch {};
        return .{ .ok = out };
    }

    pub fn running(self: *Manager) usize {
        self.mutex.lock(self.io) catch return 0;
        defer self.mutex.unlock(self.io);
        var n: usize = 0;
        for (self.items.items) |t| {
            t.reap();
            if (t.alive) n += 1;
        }
        return n;
    }

    pub fn closeAll(self: *Manager) void {
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        for (self.items.items) |t| t.close();
        self.items.clearRetainingCapacity();
    }
};
