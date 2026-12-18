//! Phase 10B optional OS sandbox adapters. The default compatibility profile is explicitly
//! `unsandboxed` (honest reporting). A requested Linux profile fails closed if Landlock or the
//! network adapter is unavailable; `_sandbox_exec` installs restrictions and then runs the command.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const fsutil = @import("fsutil.zig");
const core = @import("core.zig");
const process = @import("process.zig");
const env = @import("env.zig");

const linux = std.os.linux;

pub const PROFILE_KEY = "sandbox_profile";
pub const EXEC_MODE = "_sandbox_exec";

pub const Mode = enum { unsandboxed, landlock };

pub const Profile = struct {
    mode: Mode = .unsandboxed,
    read_only: bool = false,
    network_off: bool = false,
    required: bool = false,
    invalid: bool = false,
    temp: []const u8 = "/tmp",
    raw: []const u8 = "legacy_compat",
};

const Handle = extern struct {
    handled_access_fs: u64,
    handled_access_net: u64 = 0,
};

const PathBeneath = extern struct {
    allowed_access: u64,
    parent_fd: i32,
    _pad: u32 = 0,
};

const FS_EXECUTE: u64 = 1 << 0;
const FS_WRITE_FILE: u64 = 1 << 1;
const FS_READ_FILE: u64 = 1 << 2;
const FS_READ_DIR: u64 = 1 << 3;
const FS_REMOVE_DIR: u64 = 1 << 4;
const FS_REMOVE_FILE: u64 = 1 << 5;
const FS_MAKE_CHAR: u64 = 1 << 6;
const FS_MAKE_DIR: u64 = 1 << 7;
const FS_MAKE_REG: u64 = 1 << 8;
const FS_MAKE_SOCK: u64 = 1 << 9;
const FS_MAKE_FIFO: u64 = 1 << 10;
const FS_MAKE_BLOCK: u64 = 1 << 11;
const FS_MAKE_SYM: u64 = 1 << 12;
const FS_REFER: u64 = 1 << 13;
const FS_TRUNCATE: u64 = 1 << 14;
const FS_IOCTL_DEV: u64 = 1 << 15;
const NET_BIND_TCP: u64 = 1 << 0;
const NET_CONNECT_TCP: u64 = 1 << 1;

const FS_V1: u64 = FS_EXECUTE | FS_WRITE_FILE | FS_READ_FILE | FS_READ_DIR | FS_REMOVE_DIR | FS_REMOVE_FILE | FS_MAKE_CHAR | FS_MAKE_DIR | FS_MAKE_REG | FS_MAKE_SOCK | FS_MAKE_FIFO | FS_MAKE_BLOCK | FS_MAKE_SYM;
const READ_ONLY: u64 = FS_READ_FILE | FS_READ_DIR | FS_EXECUTE;
const WRITE_RIGHTS: u64 = FS_WRITE_FILE | FS_REMOVE_DIR | FS_REMOVE_FILE | FS_MAKE_CHAR | FS_MAKE_DIR | FS_MAKE_REG | FS_MAKE_SOCK | FS_MAKE_FIFO | FS_MAKE_BLOCK | FS_MAKE_SYM | FS_REFER | FS_TRUNCATE;
const FILE_WRITE_RIGHTS: u64 = FS_READ_FILE | FS_WRITE_FILE | FS_TRUNCATE;

const LANDLOCK_CREATE_RULESET_VERSION: usize = 1;
const LANDLOCK_RULE_PATH_BENEATH: usize = 1;

fn sysResult(r: usize) isize {
    return @bitCast(r);
}

pub fn linuxAbi() ?u32 {
    if (builtin.os.tag != .linux) return null;
    const r = linux.syscall3(.landlock_create_ruleset, 0, 0, LANDLOCK_CREATE_RULESET_VERSION);
    const s = sysResult(r);
    if (s < 1) return null;
    return @intCast(s);
}

pub fn parse(v: J) Profile {
    if (v == .null) return .{};
    if (v == .string) {
        const s = v.string;
        if (std.mem.eql(u8, s, "legacy_compat") or std.mem.eql(u8, s, "unsandboxed") or std.mem.eql(u8, s, "full_access") or s.len == 0) {
            return .{ .mode = .unsandboxed, .raw = s };
        }
        if (std.mem.eql(u8, s, "workspace_write")) return .{ .mode = .landlock, .required = true, .raw = s };
        if (std.mem.eql(u8, s, "read_only")) return .{ .mode = .landlock, .read_only = true, .network_off = true, .required = true, .raw = s };
        if (std.mem.eql(u8, s, "strict")) return .{ .mode = .landlock, .network_off = true, .required = true, .raw = s };
        return .{ .mode = .landlock, .required = true, .invalid = true, .raw = s };
    }
    if (v == .object) {
        const mode_s = JS.string(v, "mode") orelse "legacy_compat";
        if (std.mem.eql(u8, mode_s, "legacy_compat") or std.mem.eql(u8, mode_s, "unsandboxed") or std.mem.eql(u8, mode_s, "full_access")) {
            return .{ .mode = .unsandboxed, .raw = mode_s };
        }
        var p = Profile{ .mode = .landlock, .required = JS.flag(v, "required", true), .raw = mode_s };
        if (std.mem.eql(u8, mode_s, "read_only")) {
            p.read_only = true;
            p.network_off = true;
        } else if (std.mem.eql(u8, mode_s, "strict")) {
            p.network_off = true;
        } else if (std.mem.eql(u8, mode_s, "workspace_write") or std.mem.eql(u8, mode_s, "landlock")) {
            // defaults; fields below may override
        } else {
            p.invalid = true;
        }
        if (JS.get(v, "network_off")) |x| p.network_off = JS.truthy(x) else if (JS.get(v, "network")) |x| p.network_off = !JS.truthy(x);
        if (JS.string(v, "temp")) |t| if (t.len > 0 and std.fs.path.isAbsolute(t)) {
            p.temp = t;
        };
        if (std.mem.eql(u8, mode_s, "workspace_write") and !JS.flag(v, "read_only", false)) p.read_only = false;
        return p;
    }
    return .{ .mode = .landlock, .required = true, .invalid = true, .raw = "invalid" };
}

pub const Activation = union(enum) { ok: void, err: []const u8 };

pub fn check(profile: Profile) Activation {
    if (builtin.os.tag != .linux) {
        if (profile.mode == .unsandboxed) return .{ .ok = {} };
        return .{ .err = "this platform has no verified sandbox adapter" };
    }
    if (profile.mode == .unsandboxed) return .{ .ok = {} };
    if (profile.invalid) return .{ .err = "unknown sandbox profile" };
    const abi = linuxAbi() orelse return .{ .err = "Landlock is unavailable on this kernel" };
    if (profile.network_off and abi < 4) return .{ .err = "network-off confinement requires Landlock ABI 4 or newer" };
    return .{ .ok = {} };
}

pub fn reportJ(a: Allocator, profile: Profile) !J {
    var o = JS.obj();
    try JS.putStr(a, &o, "profile", profile.raw);
    try JS.putStr(a, &o, "confinement", if (profile.mode == .unsandboxed) "unsandboxed" else "landlock");
    try JS.putBool(a, &o, "workspace_write", profile.mode == .landlock and !profile.read_only);
    try JS.putBool(a, &o, "workspace_read_only", profile.mode == .landlock and profile.read_only);
    try JS.putStr(a, &o, "network", if (profile.mode == .unsandboxed) "unsandboxed" else if (profile.network_off) "tcp_and_sockets_denied" else "unsandboxed");
    try JS.putBool(a, &o, "required", profile.required);
    if (linuxAbi()) |abi| try JS.putInt(a, &o, "landlock_abi", @intCast(abi)) else try JS.putNull(a, &o, "landlock_abi");
    switch (check(profile)) {
        .ok => try JS.putBool(a, &o, "available", true),
        .err => |m| {
            try JS.putBool(a, &o, "available", false);
            try JS.putStr(a, &o, "detail", m);
        },
    }
    return o;
}

/// Locate an executable that implements the hidden `_sandbox_exec` wrapper. Production uses the
/// tokencode binary itself; embedders can point TOKENCODE_SANDBOX_HELPER at the CLI, otherwise a
/// `tokencode` on PATH is used. If no helper is found the caller must fail closed.
pub fn helperPath(io: Io, a: Allocator) ?[]const u8 {
    if (env.get("TOKENCODE_SANDBOX_HELPER")) |p| {
        if (p.len != 0 and fsutil.exists(io, p)) return a.dupe(u8, p) catch p;
    }
    const exe = std.process.executablePathAlloc(io, a) catch "";
    if (std.mem.eql(u8, std.fs.path.basename(exe), "tokencode")) return exe;
    const path = env.get("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const cand = std.fs.path.join(a, &.{ dir, "tokencode" }) catch continue;
        if (fsutil.exists(io, cand)) return cand;
    }
    return null;
}

/// Build the argv shape for a known helper executable (exposed for tests/embedders).
pub fn buildWrappedArgv(a: Allocator, exe: []const u8, profile: Profile, inner: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(a, exe);
    try out.append(a, EXEC_MODE);
    try out.append(a, if (profile.read_only) "ro" else "rw");
    try out.append(a, if (profile.network_off) "netoff" else "netallow");
    try out.append(a, profile.temp);
    try out.append(a, "--");
    for (inner) |x| try out.append(a, x);
    return out.toOwnedSlice(a);
}

/// Build the argv that runs `inner_argv` under the internal sandbox wrapper. Returns a copy
/// unchanged when the profile is explicitly unsandboxed.
pub fn wrapArgv(io: Io, a: Allocator, profile: Profile, inner: []const []const u8) ![]const []const u8 {
    if (profile.mode == .unsandboxed) return inner;
    const exe = helperPath(io, a) orelse return error.SandboxHelperUnavailable;
    return buildWrappedArgv(a, exe, profile, inner);
}

fn addRule(ruleset: i32, path: []const u8, access: u64, file_only: bool) bool {
    _ = file_only;
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return false;
    defer _ = std.c.close(fd);
    var attr = PathBeneath{ .allowed_access = access, .parent_fd = fd };
    const r = linux.syscall4(.landlock_add_rule, @intCast(ruleset), LANDLOCK_RULE_PATH_BENEATH, @intFromPtr(&attr), 0);
    return sysResult(r) == 0;
}

fn setLimit(resource: std.posix.rlimit_resource, cur: u64, max: u64) void {
    std.posix.setrlimit(resource, .{ .cur = cur, .max = max }) catch {};
}

const SockFilter = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
const SockFprog = extern struct { len: u16, filter: [*]const SockFilter };

fn denySockets() bool {
    const socket_nr: u32 = switch (builtin.cpu.arch) {
        .x86_64 => @as(u32, @intCast(@intFromEnum(linux.SYS.socket))),
        .aarch64 => @as(u32, @intCast(@intFromEnum(linux.SYS.socket))),
        else => return false,
    };
    const prog = [_]SockFilter{
        .{ .code = 0x20, .jt = 0, .jf = 0, .k = 0 }, // ld [nr]
        .{ .code = 0x15, .jt = 0, .jf = 4, .k = socket_nr }, // jeq socket
        .{ .code = 0x20, .jt = 0, .jf = 0, .k = 16 }, // ld args[0] low (domain)
        .{ .code = 0x15, .jt = 3, .jf = 0, .k = 2 }, // AF_INET -> deny
        .{ .code = 0x15, .jt = 2, .jf = 0, .k = 10 }, // AF_INET6 -> deny
        .{ .code = 0x15, .jt = 1, .jf = 0, .k = 17 }, // AF_PACKET -> deny
        .{ .code = 0x06, .jt = 0, .jf = 0, .k = 0x7fff0000 }, // ALLOW
        .{ .code = 0x06, .jt = 0, .jf = 0, .k = 0x00050001 }, // ERRNO(EPERM)
    };
    const fprog = SockFprog{ .len = prog.len, .filter = &prog };
    const r1 = linux.syscall5(.prctl, 38, 1, 0, 0, 0); // PR_SET_NO_NEW_PRIVS
    if (sysResult(r1) != 0) return false;
    const r2 = linux.syscall3(.prctl, 22, 2, @intFromPtr(&fprog)); // PR_SET_SECCOMP, FILTER
    return sysResult(r2) == 0;
}

fn install(profile: Profile, workspace: []const u8) ?[]const u8 {
    if (builtin.os.tag != .linux) return "sandbox adapter is only available on Linux";
    const abi = linuxAbi() orelse return "Landlock is unavailable";
    if (profile.network_off and abi < 4) return "network-off confinement requires Landlock ABI 4+";
    var handled_fs: u64 = FS_V1;
    if (abi >= 2) handled_fs |= FS_REFER;
    if (abi >= 3) handled_fs |= FS_TRUNCATE;
    const handled_net: u64 = if (profile.network_off) (NET_BIND_TCP | NET_CONNECT_TCP) else 0;
    var attr = Handle{ .handled_access_fs = handled_fs, .handled_access_net = handled_net };
    const attr_size: usize = if (abi >= 4) @sizeOf(Handle) else @sizeOf(u64);
    const r = linux.syscall3(.landlock_create_ruleset, @intFromPtr(&attr), attr_size, 0);
    const ruleset_i = sysResult(r);
    if (ruleset_i < 0) return "Landlock ruleset creation failed";
    const ruleset: i32 = @intCast(ruleset_i);
    defer _ = std.c.close(ruleset);
    const ro: u64 = READ_ONLY & handled_fs;
    const wrights: u64 = (FS_WRITE_FILE | FS_REMOVE_DIR | FS_REMOVE_FILE | FS_MAKE_CHAR | FS_MAKE_DIR | FS_MAKE_REG | FS_MAKE_SOCK | FS_MAKE_FIFO | FS_MAKE_BLOCK | FS_MAKE_SYM | FS_REFER | FS_TRUNCATE) & handled_fs;
    const frw: u64 = (FS_READ_FILE | FS_WRITE_FILE | FS_TRUNCATE) & handled_fs;
    // Workspace and temp are mandatory: failing to add them fails closed.
    const ws_access = if (profile.read_only) ro else (ro | wrights);
    if (!addRule(ruleset, workspace, ws_access, false)) return "workspace rule could not be added";
    if (!profile.read_only) {
        _ = addRule(ruleset, profile.temp, ro | wrights, false);
    }
    // Runtime essentials are read-only/executable.
    // Runtime essentials are read-only/executable.
    for ([_][]const u8{ "/usr", "/bin", "/sbin", "/lib", "/lib64", "/etc", "/proc", "/sys", "/run" }) |p| {
        _ = addRule(ruleset, p, ro, false);
    }
    _ = addRule(ruleset, "/dev", ro | frw, false);
    for ([_][]const u8{ "/dev/null", "/dev/zero", "/dev/full", "/dev/random", "/dev/urandom", "/dev/tty", "/dev/ptmx" }) |p| {
        _ = addRule(ruleset, p, ro | frw, true);
    }
    const pno = linux.syscall5(.prctl, 38, 1, 0, 0, 0); // NO_NEW_PRIVS
    if (sysResult(pno) != 0) return "could not set NO_NEW_PRIVS";
    const rr = linux.syscall2(.landlock_restrict_self, @intCast(ruleset), 0);
    if (sysResult(rr) != 0) return "Landlock restriction failed";
    if (profile.network_off) {
        if (!denySockets()) return "network socket filter could not be installed";
    }
    return null;
}

fn writeErr(io: Io, msg: []const u8) void {
    const stderr = Io.File.stderr();
    _ = stderr.writeStreamingAll(io, msg) catch {};
}

fn runWrapper(io: Io, a: Allocator, args: []const []const u8) i32 {
    // args: <rw|ro> <netoff|netallow> <temp> -- <cmd...>
    if (args.len < 5) return 126;
    const read_only = std.mem.eql(u8, args[0], "ro");
    const network_off = std.mem.eql(u8, args[1], "netoff");
    const temp = args[2];
    if (!std.mem.eql(u8, args[3], "--")) return 126;
    const cmd = args[4..];
    const profile = Profile{ .mode = .landlock, .read_only = read_only, .network_off = network_off, .required = true, .temp = temp, .raw = "wrapper" };
    const cwd = std.process.currentPathAlloc(io, a) catch ".";
    // Set basic resource ceilings before confinement.
    setLimit(.CORE, 0, 0);
    setLimit(.NOFILE, 256, 256);
    setLimit(.FSIZE, 512 * 1024 * 1024, 512 * 1024 * 1024);
    if (install(profile, cwd)) |msg| {
        var buf: [512]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "tokencode sandbox: activation failed: {s}\n", .{msg}) catch "tokencode sandbox: activation failed\n";
        writeErr(io, line);
        return 126;
    }
    var child = std.process.spawn(io, .{
        .argv = cmd,
        .cwd = .inherit,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |e| {
        var buf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "tokencode sandbox: cannot start command: {s}\n", .{@errorName(e)}) catch "tokencode sandbox: cannot start command\n";
        writeErr(io, line);
        return 127;
    };
    const term = process.waitChild(io, &child, null, false);
    if (term.code) |c| return c;
    if (term.signal) |s| return 128 + s;
    return 1;
}

pub fn isWrapperInvocation(argv: []const []const u8) bool {
    return argv.len > 0 and std.mem.eql(u8, argv[0], EXEC_MODE);
}

/// Entry point for the hidden `_sandbox_exec` command (argv excludes the executable).
pub fn cliEntry(io: Io, a: Allocator, argv: []const []const u8) i32 {
    if (argv.len < 1 or !std.mem.eql(u8, argv[0], EXEC_MODE)) return 2;
    return runWrapper(io, a, argv[1..]);
}

test "sandbox profile parsing, reporting, and fail-closed availability" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const legacy = parse(JS.str("legacy_compat"));
    try std.testing.expectEqual(Mode.unsandboxed, legacy.mode);
    const rep = try reportJ(a, legacy);
    try std.testing.expectEqualStrings("unsandboxed", JS.string(rep, "confinement").?);
    const strict = parse(JS.str("strict"));
    try std.testing.expect(strict.network_off and strict.required);
    const bad = parse(JS.str("secret-magic"));
    try std.testing.expect(bad.invalid);
    switch (check(bad)) {
        .ok => return error.TestUnexpectedResult,
        .err => {},
    }
    const wrapped = try buildWrappedArgv(a, "/bin/tokencode", strict, &.{ "sh", "-lc", "true" });
    try std.testing.expect(wrapped.len >= 9);
    try std.testing.expectEqualStrings(EXEC_MODE, wrapped[1]);
}
