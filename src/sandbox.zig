//! Phase 10B optional OS sandbox adapters. The default compatibility profile is explicitly
//! `unsandboxed` (honest reporting). A requested Linux profile fails closed if Landlock, the
//! network adapter, configured roots, or requested isolation are unavailable. `_sandbox_exec`
//! is an unrestricted supervisor: it prepares private state, launches `_sandbox_child`, and
//! cleans up after the confined child (Landlock is installed only in descendants).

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
pub const CHILD_MODE = "_sandbox_child";
pub const INIT_MODE = "_sandbox_init";

pub const Mode = enum { unsandboxed, landlock };

pub const MAX_ROOTS = 8;

pub const Profile = struct {
    mode: Mode = .unsandboxed,
    read_only: bool = false,
    network_off: bool = false,
    required: bool = false,
    invalid: bool = false,
    /// Configured base for a private per-invocation temp directory. Empty selects `/tmp` as the
    /// base; the shared base itself is never granted to the command.
    temp: []const u8 = "",
    read_only_paths: [MAX_ROOTS][]const u8 = [_][]const u8{""} ** MAX_ROOTS,
    read_only_count: usize = 0,
    /// Opt-in unprivileged user/mount/ipc/uts namespaces (plus net when network is off).
    isolate_namespaces: bool = false,
    pid_namespace: bool = false,
    /// Opt-in delegated cgroup v2 pids confinement.
    cgroup: bool = false,
    raw: []const u8 = "legacy_compat",

    pub fn readOnlyRoots(self: *const Profile) []const []const u8 {
        return self.read_only_paths[0..self.read_only_count];
    }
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
const FILE_READ_EXEC: u64 = FS_READ_FILE | FS_EXECUTE;
const FILE_ACCESS_MASK: u64 = FS_EXECUTE | FS_WRITE_FILE | FS_READ_FILE | FS_TRUNCATE;

const LANDLOCK_CREATE_RULESET_VERSION: usize = 1;
const LANDLOCK_RULE_PATH_BENEATH: usize = 1;

const CLONE_NEWNS: usize = 0x00020000;
const CLONE_NEWCGROUP: usize = 0x02000000;
const CLONE_NEWUTS: usize = 0x04000000;
const CLONE_NEWIPC: usize = 0x08000000;
const CLONE_NEWUSER: usize = 0x10000000;
const CLONE_NEWPID: usize = 0x20000000;
const CLONE_NEWNET: usize = 0x40000000;

const MS_RDONLY: u32 = 1;
const MS_NOSUID: u32 = 2;
const MS_NODEV: u32 = 4;
const MS_NOEXEC: u32 = 8;
const MS_REC: u32 = 16384;
const MS_PRIVATE: u32 = 262144;

const SECCOMP_RET_ALLOW: u32 = 0x7fff0000;
const SECCOMP_RET_ERRNO_EPERM: u32 = 0x00050001;

const SockFilter = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
const SockFprog = extern struct { len: u16, filter: [*]const SockFilter };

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

fn readSmallRaw(path: []const u8, buf: []u8) ?[]const u8 {
    if (builtin.os.tag != .linux) return null;
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
    defer _ = std.c.close(fd);
    const n = std.posix.read(fd, buf) catch return null;
    return buf[0..n];
}

fn valueIsZero(raw_data: []const u8) bool {
    const s = std.mem.trim(u8, raw_data, " \t\r\n");
    return s.len > 0 and s[0] == '0' and (s.len == 1 or s[1] == '\n' or s[1] == '\r' or s[1] == ' ');
}

/// True when this kernel exposes unprivileged user namespaces and does not advertise a sysctl
/// that disables them. Activation still fails closed if `unshare` itself is denied.
pub fn namespaceAvailable() bool {
    if (builtin.os.tag != .linux) return false;
    var buf: [64]u8 = undefined;
    const max_raw = readSmallRaw("/proc/sys/user/max_user_namespaces", &buf) orelse return false;
    if (valueIsZero(max_raw)) return false;
    var clone_buf: [64]u8 = undefined;
    if (readSmallRaw("/proc/sys/kernel/unprivileged_userns_clone", &clone_buf)) |v| if (valueIsZero(v)) return false;
    if (readSmallRaw("/proc/sys/kernel/apparmor_restrict_unprivileged_userns", &clone_buf)) |v| if (!valueIsZero(v)) return false;
    return true;
}

fn cgroupPathFromProc(raw_data: []const u8, out: []u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, raw_data, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "0::")) continue;
        const p = std.mem.trimEnd(u8, line[3..], "\r");
        if (p.len == 0 or p[0] != '/') return null;
        if (p.len > out.len or std.mem.indexOfScalar(u8, p, ':') != null) return null;
        @memcpy(out[0..p.len], p);
        return out[0..p.len];
    }
    return null;
}

fn cgroupBaseRaw(buf: []u8) ?[]const u8 {
    var proc_buf: [512]u8 = undefined;
    const raw_data = readSmallRaw("/proc/self/cgroup", &proc_buf) orelse return null;
    var cg_buf: [512]u8 = undefined;
    const cg = cgroupPathFromProc(raw_data, &cg_buf) orelse return null;
    const base = if (std.mem.eql(u8, cg, "/")) "/sys/fs/cgroup" else std.fmt.bufPrint(buf, "/sys/fs/cgroup{s}", .{cg}) catch return null;
    if (std.mem.eql(u8, cg, "/")) {
        @memcpy(buf[0..base.len], base);
        return buf[0..base.len];
    }
    return base;
}

/// True when the current unprivileged cgroup v2 delegation has a writable cgroup and exposes the
/// pids controller. Hosts without delegation report unavailable rather than claiming isolation.
pub fn cgroupAvailable() bool {
    if (builtin.os.tag != .linux) return false;
    var base_buf: [512]u8 = undefined;
    const base = cgroupBaseRaw(&base_buf) orelse return false;
    var path_buf: [640]u8 = undefined;
    const procs = std.fmt.bufPrintZ(&path_buf, "{s}/cgroup.procs", .{base}) catch return false;
    if (linux.access(procs.ptr, 2) != 0) return false;
    var ctrl_buf: [640]u8 = undefined;
    const ctrls = std.fmt.bufPrint(&ctrl_buf, "{s}/cgroup.controllers", .{base}) catch return false;
    var raw_buf: [256]u8 = undefined;
    const raw_data = readSmallRaw(ctrls, &raw_buf) orelse return false;
    var has_ctrl = false;
    var it = std.mem.tokenizeAny(u8, raw_data, " \t\r\n");
    while (it.next()) |tok| if (std.mem.eql(u8, tok, "pids")) {
        has_ctrl = true;
        break;
    };
    if (!has_ctrl) return false;
    // Unprivileged callers cannot reliably enable a controller on a populated parent cgroup
    // (no-internal-process rule); only treat an already-enabled delegated controller as usable.
    var sub_buf: [640]u8 = undefined;
    const sub = std.fmt.bufPrint(&sub_buf, "{s}/cgroup.subtree_control", .{base}) catch return false;
    const sub_data = readSmallRaw(sub, &raw_buf) orelse return false;
    var it2 = std.mem.tokenizeAny(u8, sub_data, " \t\r\n");
    while (it2.next()) |tok| if (std.mem.eql(u8, tok, "pids")) return true;
    return false;
}

fn parseRootArray(p: *Profile, v: J) void {
    if (v == .null) return;
    if (v != .array) {
        p.invalid = true;
        return;
    }
    if (v.array.items.len > MAX_ROOTS) {
        p.invalid = true;
        return;
    }
    for (v.array.items, 0..) |item, i| {
        if (item != .string or item.string.len == 0 or !std.fs.path.isAbsolute(item.string)) {
            p.invalid = true;
            return;
        }
        p.read_only_paths[i] = item.string;
    }
    p.read_only_count = v.array.items.len;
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
        if (std.mem.eql(u8, mode_s, "workspace_write") and !JS.flag(v, "read_only", false)) p.read_only = false;
        if (JS.get(v, "temp")) |tv| {
            if (tv != .null) {
                if (tv == .string and tv.string.len > 0 and std.fs.path.isAbsolute(tv.string)) {
                    p.temp = tv.string;
                } else {
                    p.invalid = true;
                }
            }
        }
        if (JS.get(v, "read_only_paths")) |rv| {
            parseRootArray(&p, rv);
        } else if (JS.get(v, "read_only_roots")) |rv| {
            parseRootArray(&p, rv);
        }
        if (JS.get(v, "namespaces")) |x| {
            p.isolate_namespaces = JS.truthy(x);
        } else if (JS.get(v, "namespace_isolation")) |x| {
            p.isolate_namespaces = JS.truthy(x);
        }
        if (JS.get(v, "pid_namespace")) |x| p.pid_namespace = JS.truthy(x) else if (JS.get(v, "pidns")) |x| p.pid_namespace = JS.truthy(x);
        if (JS.get(v, "cgroup")) |x| p.cgroup = JS.truthy(x) else if (JS.get(v, "cgroup_isolation")) |x| p.cgroup = JS.truthy(x);
        if (p.pid_namespace) p.isolate_namespaces = true;
        return p;
    }
    return .{ .mode = .landlock, .required = true, .invalid = true, .raw = "invalid" };
}

const RootKind = enum { directory, file, other, missing };

fn rootKindRaw(path: []const u8) RootKind {
    if (builtin.os.tag != .linux or path.len == 0 or !std.fs.path.isAbsolute(path)) return .missing;
    var path_buf: [4096]u8 = undefined;
    const z = std.fmt.bufPrintZ(&path_buf, "{s}", .{path}) catch return .missing;
    var st: linux.Statx = undefined;
    const r = linux.statx(std.posix.AT.FDCWD, z.ptr, 0, .{ .TYPE = true }, &st);
    if (sysResult(r) != 0) return .missing;
    const mode = st.mode & linux.S.IFMT;
    if (mode == linux.S.IFDIR) return .directory;
    if (mode == linux.S.IFREG) return .file;
    return .other;
}

pub const Activation = union(enum) { ok: void, err: []const u8 };

pub fn check(profile: Profile) Activation {
    if (builtin.os.tag != .linux) {
        if (profile.mode == .unsandboxed) return .{ .ok = {} };
        return .{ .err = "this platform has no verified sandbox adapter" };
    }
    if (profile.mode == .unsandboxed) return .{ .ok = {} };
    if (profile.invalid) return .{ .err = "unknown sandbox profile or invalid sandbox root" };
    const abi = linuxAbi() orelse return .{ .err = "Landlock is unavailable on this kernel" };
    if (profile.network_off and abi < 4) return .{ .err = "network-off confinement requires Landlock ABI 4 or newer" };
    if (profile.temp.len != 0) {
        if (!std.fs.path.isAbsolute(profile.temp)) return .{ .err = "sandbox temp root must be absolute" };
        if (rootKindRaw(profile.temp) != .directory) return .{ .err = "sandbox temp root is missing or not a directory" };
    }
    for (profile.read_only_paths[0..profile.read_only_count]) |root| {
        if (root.len == 0 or !std.fs.path.isAbsolute(root)) return .{ .err = "sandbox read-only root must be absolute" };
        switch (rootKindRaw(root)) {
            .directory, .file => {},
            else => return .{ .err = "sandbox read-only root is missing or invalid" },
        }
    }
    if (profile.isolate_namespaces and !namespaceAvailable()) return .{ .err = "unprivileged namespace isolation is unavailable" };
    if (profile.cgroup and !cgroupAvailable()) return .{ .err = "delegated cgroup v2 pids isolation is unavailable" };
    return .{ .ok = {} };
}

fn namespaceSummary(a: Allocator, profile: Profile) ![]const u8 {
    if (!profile.isolate_namespaces) return "off";
    if (!namespaceAvailable()) return "unavailable";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "user,mount,ipc,uts");
    if (profile.network_off) try out.appendSlice(a, ",net");
    if (profile.pid_namespace) try out.appendSlice(a, ",pid");
    return out.toOwnedSlice(a);
}

pub fn reportJ(a: Allocator, profile: Profile) !J {
    var o = JS.obj();
    try JS.putStr(a, &o, "profile", profile.raw);
    try JS.putStr(a, &o, "confinement", if (profile.mode == .unsandboxed) "unsandboxed" else "landlock");
    try JS.putBool(a, &o, "workspace_write", profile.mode == .landlock and !profile.read_only);
    try JS.putBool(a, &o, "workspace_read_only", profile.mode == .landlock and profile.read_only);
    try JS.putStr(a, &o, "network", if (profile.mode == .unsandboxed) "unsandboxed" else if (profile.network_off) "tcp_and_sockets_denied" else "unsandboxed");
    try JS.putStr(a, &o, "network_scope", if (profile.mode == .unsandboxed) "unsandboxed" else if (profile.network_off) "all_non_unix_socket_creation_and_tcp_bind_connect_denied; af_unix_local_ipc_allowed" else "network_allowed");
    try JS.putStr(a, &o, "temp", if (profile.temp.len == 0) "private:/tmp" else profile.temp);
    try JS.putStr(a, &o, "temp_scope", "per_invocation_private_subdir");
    var roots = JS.arr(a);
    for (profile.read_only_paths[0..profile.read_only_count]) |r| {
        var rs = JS.obj();
        try JS.putStr(a, &rs, "path", r);
        try roots.array.append(rs);
    }
    try JS.put(a, &o, "read_only_paths", roots);
    try JS.putStr(a, &o, "namespaces", try namespaceSummary(a, profile));
    try JS.putStr(a, &o, "cgroup", if (!profile.cgroup) "off" else if (cgroupAvailable()) "pids_cgroup_v2" else "unavailable");
    try JS.putStr(a, &o, "process_tree_cleanup", if (builtin.os.tag == .linux) "subreaper_procfs" else "process_group_only");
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

/// Locate an executable that implements the hidden `_sandbox_*` modes. Production uses the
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
    try out.append(a, if (profile.temp.len == 0) "-" else profile.temp);
    try out.append(a, if (profile.isolate_namespaces) "ns=1" else "ns=0");
    try out.append(a, if (profile.pid_namespace) "pidns=1" else "pidns=0");
    try out.append(a, if (profile.cgroup) "cgroup=1" else "cgroup=0");
    for (profile.read_only_paths[0..profile.read_only_count]) |root| {
        try out.append(a, try std.fmt.allocPrint(a, "ro={s}", .{root}));
    }
    try out.append(a, "--");
    for (inner) |x| try out.append(a, x);
    return out.toOwnedSlice(a);
}

/// Build the argv that runs `inner_argv` under the internal sandbox wrapper. Returns copy
/// unchanged when the profile is explicitly unsandboxed.
pub fn wrapArgv(io: Io, a: Allocator, profile: Profile, inner: []const []const u8) ![]const []const u8 {
    if (profile.mode == .unsandboxed) return inner;
    const exe = helperPath(io, a) orelse return error.SandboxHelperUnavailable;
    return buildWrappedArgv(a, exe, profile, inner);
}

const WrapperCfg = struct {
    read_only: bool,
    network_off: bool,
    temp: []const u8,
    isolate_ns: bool,
    pid_ns: bool,
    cgroup: bool,
    ro_roots: [MAX_ROOTS][]const u8 = [_][]const u8{""} ** MAX_ROOTS,
    ro_count: usize = 0,
    cmd: []const []const u8,
};

fn parseWrapperArgs(args: []const []const u8) ?WrapperCfg {
    if (args.len < 5) return null;
    var cfg = WrapperCfg{
        .read_only = std.mem.eql(u8, args[0], "ro"),
        .network_off = std.mem.eql(u8, args[1], "netoff"),
        .temp = args[2],
        .isolate_ns = false,
        .pid_ns = false,
        .cgroup = false,
        .cmd = &.{},
    };
    if (!std.mem.eql(u8, args[0], "ro") and !std.mem.eql(u8, args[0], "rw")) return null;
    if (!std.mem.eql(u8, args[1], "netoff") and !std.mem.eql(u8, args[1], "netallow")) return null;
    if (cfg.temp.len == 0) return null;
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            if (i + 1 >= args.len) return null;
            cfg.cmd = args[i + 1 ..];
            break;
        }
        if (std.mem.eql(u8, arg, "ns=1")) {
            cfg.isolate_ns = true;
        } else if (std.mem.eql(u8, arg, "ns=0")) {
            cfg.isolate_ns = false;
        } else if (std.mem.eql(u8, arg, "pidns=1")) {
            cfg.pid_ns = true;
            cfg.isolate_ns = true;
        } else if (std.mem.eql(u8, arg, "pidns=0")) {
            cfg.pid_ns = false;
        } else if (std.mem.eql(u8, arg, "cgroup=1")) {
            cfg.cgroup = true;
        } else if (std.mem.eql(u8, arg, "cgroup=0")) {
            cfg.cgroup = false;
        } else if (std.mem.startsWith(u8, arg, "ro=")) {
            const root = arg[3..];
            if (cfg.ro_count >= MAX_ROOTS or root.len == 0 or !std.fs.path.isAbsolute(root)) return null;
            cfg.ro_roots[cfg.ro_count] = root;
            cfg.ro_count += 1;
        } else {
            return null;
        }
    }
    if (cfg.cmd.len == 0) return null;
    if (cfg.temp.len == 0 or (cfg.temp.len == 1 and cfg.temp[0] == '-')) {
        // auto temp base is resolved by the supervisor, not here
    } else if (!std.fs.path.isAbsolute(cfg.temp)) return null;
    if (cfg.temp.len == 1 and cfg.temp[0] == '-') {
        if (args[2].len != 1) return null;
    }
    return cfg;
}

fn addRule(ruleset: i32, path: []const u8, access: u64, file_only: bool) bool {
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return false;
    defer _ = std.c.close(fd);
    const effective = if (file_only) access & FILE_ACCESS_MASK else access;
    var attr = PathBeneath{ .allowed_access = effective, .parent_fd = fd };
    const r = linux.syscall4(.landlock_add_rule, @intCast(ruleset), LANDLOCK_RULE_PATH_BENEATH, @intFromPtr(&attr), 0);
    return sysResult(r) == 0;
}

fn setLimit(resource: std.posix.rlimit_resource, cur: u64, max: u64) void {
    std.posix.setrlimit(resource, .{ .cur = cur, .max = max }) catch {};
}

/// Seccomp filter for network-off profiles: allow only socket()/socketpair() in AF_UNIX, deny
/// every other socket family (TCP, UDP, raw, packet, netlink, vsock, ...), deny io_uring_setup
/// (which can create sockets without the socket syscall), and reject compat/x32 syscall ABIs.
fn denySockets() bool {
    const arch: u32 = switch (builtin.cpu.arch) {
        .x86_64 => 0xC000003E,
        .aarch64 => 0xC00000B7,
        else => return false,
    };
    const socket_nr: u32 = switch (builtin.cpu.arch) {
        .x86_64, .aarch64 => @intCast(@intFromEnum(linux.SYS.socket)),
        else => return false,
    };
    const uring_nr: u32 = switch (builtin.cpu.arch) {
        .x86_64, .aarch64 => @intCast(@intFromEnum(linux.SYS.io_uring_setup)),
        else => return false,
    };
    const prog = [_]SockFilter{
        .{ .code = 0x20, .jt = 0, .jf = 0, .k = 4 }, // ld arch
        .{ .code = 0x15, .jt = 0, .jf = 8, .k = arch }, // jeq expected arch else deny
        .{ .code = 0x20, .jt = 0, .jf = 0, .k = 0 }, // ld nr
        .{ .code = 0x45, .jt = 6, .jf = 0, .k = 0x40000000 }, // x32 bit -> deny
        .{ .code = 0x15, .jt = 5, .jf = 0, .k = uring_nr }, // io_uring_setup -> deny
        .{ .code = 0x15, .jt = 0, .jf = 5, .k = socket_nr }, // socket -> check domain else allow
        .{ .code = 0x20, .jt = 0, .jf = 0, .k = 16 }, // ld args[0] low (domain)
        .{ .code = 0x15, .jt = 3, .jf = 0, .k = 1 }, // AF_UNIX -> allow else deny
        .{ .code = 0x06, .jt = 0, .jf = 0, .k = SECCOMP_RET_ERRNO_EPERM },
        .{ .code = 0x06, .jt = 0, .jf = 0, .k = SECCOMP_RET_ERRNO_EPERM },
        .{ .code = 0x06, .jt = 0, .jf = 0, .k = SECCOMP_RET_ERRNO_EPERM },
        .{ .code = 0x06, .jt = 0, .jf = 0, .k = SECCOMP_RET_ALLOW },
    };
    const fprog = SockFprog{ .len = prog.len, .filter = &prog };
    const r1 = linux.syscall5(.prctl, 38, 1, 0, 0, 0); // PR_SET_NO_NEW_PRIVS
    if (sysResult(r1) != 0) return false;
    const r2 = linux.syscall3(.prctl, 22, 2, @intFromPtr(&fprog)); // PR_SET_SECCOMP, FILTER
    return sysResult(r2) == 0;
}

fn writeRawFile(io: Io, path: []const u8, data: []const u8) bool {
    const f = Io.Dir.cwd().openFile(io, path, .{ .mode = .write_only }) catch return false;
    defer f.close(io);
    f.writeStreamingAll(io, data) catch return false;
    return true;
}

fn installNamespaces(io: Io, a: Allocator, cfg: WrapperCfg) ?[]const u8 {
    if (!cfg.isolate_ns) return null;
    if (builtin.os.tag != .linux) return "namespace isolation is only available on Linux";
    if (!namespaceAvailable()) return "unprivileged namespaces are unavailable";
    const uid = std.c.getuid();
    const gid = std.c.getgid();
    var r = linux.syscall1(.unshare, CLONE_NEWUSER);
    if (sysResult(r) != 0) return "unprivileged user namespace creation failed";
    _ = writeRawFile(io, "/proc/self/setgroups", "deny");
    const uid_map = std.fmt.allocPrint(a, "0 {d} 1\n", .{uid}) catch return "out of memory";
    if (!writeRawFile(io, "/proc/self/uid_map", uid_map)) return "uid_map setup failed";
    const gid_map = std.fmt.allocPrint(a, "0 {d} 1\n", .{gid}) catch return "out of memory";
    if (!writeRawFile(io, "/proc/self/gid_map", gid_map)) return "gid_map setup failed";
    var flags: usize = CLONE_NEWNS | CLONE_NEWIPC | CLONE_NEWUTS;
    if (cfg.network_off) flags |= CLONE_NEWNET;
    if (cfg.pid_ns) flags |= CLONE_NEWPID;
    r = linux.syscall1(.unshare, flags);
    if (sysResult(r) != 0) return "namespace unshare failed";
    const root: [*:0]const u8 = "/";
    const mr = linux.mount(null, root, null, MS_REC | MS_PRIVATE, 0);
    if (sysResult(mr) != 0) return "mount namespace could not be made private";
    return null;
}

fn pathWithin(child: []const u8, parent: []const u8) bool {
    if (std.mem.eql(u8, child, parent)) return true;
    if (std.mem.eql(u8, parent, "/")) return true;
    return child.len > parent.len and std.mem.startsWith(u8, child, parent) and child[parent.len] == '/';
}

fn install(io: Io, a: Allocator, profile: Profile, workspace_in: []const u8, temp_leaf: []const u8, helper_exe: ?[]const u8) ?[]const u8 {
    if (builtin.os.tag != .linux) return "sandbox adapter is only available on Linux";
    const abi = linuxAbi() orelse return "Landlock is unavailable";
    if (profile.network_off and abi < 4) return "network-off confinement requires Landlock ABI 4+";
    const workspace = fsutil.canonicalize(io, a, workspace_in);
    if (!fsutil.isDir(io, workspace)) return "workspace root is missing or not a directory";
    if (!fsutil.isDir(io, temp_leaf)) return "private temp root is missing or not a directory";
    const temp_canon = fsutil.canonicalize(io, a, temp_leaf);
    var canonical_roots: [MAX_ROOTS][]const u8 = undefined;
    var root_is_file: [MAX_ROOTS]bool = [_]bool{false} ** MAX_ROOTS;
    for (profile.read_only_paths[0..profile.read_only_count], 0..) |root, i| {
        if (!std.fs.path.isAbsolute(root)) return "configured read-only root is not absolute";
        const st = Io.Dir.cwd().statFile(io, root, .{}) catch return "configured read-only root is missing";
        if (st.kind != .directory and st.kind != .file) return "configured read-only root is not a file or directory";
        const canon = fsutil.canonicalize(io, a, root);
        canonical_roots[i] = canon;
        root_is_file[i] = st.kind == .file;
        // Landlock allowances are additive: a read-only rule cannot subtract write access
        // already granted to a containing writable root, so reject that configuration.
        if (!profile.read_only and (pathWithin(canon, workspace) or pathWithin(canon, temp_canon))) {
            return "configured read-only root overlaps a writable sandbox root";
        }
    }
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
    const wrights: u64 = WRITE_RIGHTS & handled_fs;
    const frw: u64 = FILE_WRITE_RIGHTS & handled_fs;
    const ws_access = if (profile.read_only) ro else (ro | wrights);
    if (!addRule(ruleset, workspace, ws_access, false)) return "workspace rule could not be added";
    // A private per-invocation temp directory is writable scratch for writable profiles. The
    // configured base and sibling entries are never granted. Read-only profiles keep no temp
    // write grant (matching their historical all-workspace-read-only behavior).
    if (!profile.read_only) {
        if (!addRule(ruleset, temp_leaf, ro | wrights, false)) return "private temp rule could not be added";
    }
    for (canonical_roots[0..profile.read_only_count], 0..) |root, i| {
        if (!addRule(ruleset, root, ro, root_is_file[i])) return "configured read-only root rule could not be added";
    }
    // Runtime essentials are read-only/executable. They are kernel/toolchain locations, not
    // user-authorized writable roots; best-effort to remain portable across minimal roots.
    for ([_][]const u8{ "/usr", "/bin", "/sbin", "/lib", "/lib64", "/etc", "/proc", "/sys", "/run" }) |p| {
        _ = addRule(ruleset, p, ro, false);
    }
    _ = addRule(ruleset, "/dev", ro | frw, false);
    for ([_][]const u8{ "/dev/null", "/dev/zero", "/dev/full", "/dev/random", "/dev/urandom", "/dev/tty", "/dev/ptmx" }) |p| {
        _ = addRule(ruleset, p, ro | frw, true);
    }
    if (helper_exe) |exe| {
        if (!addRule(ruleset, exe, FILE_READ_EXEC, true)) return "sandbox helper executable rule could not be added";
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

fn activationError(io: Io, msg: []const u8) i32 {
    var buf: [768]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "tokencode sandbox: activation failed: {s}\n", .{msg}) catch "tokencode sandbox: activation failed\n";
    writeErr(io, line);
    return 126;
}

fn tempBase(io: Io, cfg: WrapperCfg, a: Allocator) union(enum) { ok: []const u8, err: []const u8 } {
    var base: []const u8 = "/tmp";
    if (!(cfg.temp.len == 1 and cfg.temp[0] == '-')) {
        if (!std.fs.path.isAbsolute(cfg.temp)) return .{ .err = "configured temp root must be absolute" };
        base = cfg.temp;
    }
    if (!fsutil.isDir(io, base)) return .{ .err = "configured temp base is missing or not a directory" };
    const canon = fsutil.canonicalize(io, a, base);
    if (std.mem.eql(u8, canon, "/")) return .{ .err = "configured temp base must not be the filesystem root" };
    return .{ .ok = canon };
}

const CgroupSetup = struct {
    parent: []const u8 = "",
    dir: []const u8 = "",
    active: bool = false,
};

fn cgroupBaseAlloc(io: Io, a: Allocator) ?[]const u8 {
    const raw_data = fsutil.readFile(io, a, "/proc/self/cgroup", 4096) orelse return null;
    var cg_buf: [512]u8 = undefined;
    const cg = cgroupPathFromProc(raw_data, &cg_buf) orelse return null;
    if (std.mem.eql(u8, cg, "/")) return a.dupe(u8, "/sys/fs/cgroup") catch null;
    return std.fmt.allocPrint(a, "/sys/fs/cgroup{s}", .{cg}) catch null;
}

fn setupCgroup(io: Io, a: Allocator, cfg: WrapperCfg) union(enum) { ok: CgroupSetup, err: []const u8 } {
    if (!cfg.cgroup) return .{ .ok = .{} };
    if (!cgroupAvailable()) return .{ .err = "delegated cgroup v2 pids isolation is unavailable" };
    const parent = cgroupBaseAlloc(io, a) orelse return .{ .err = "current cgroup path could not be read" };
    const rnd = core.randomHex(io, a, 6) catch return .{ .err = "out of memory" };
    const dir = std.fmt.allocPrint(a, "{s}/tokencode-sb-{d}-{s}", .{ parent, std.c.getpid(), rnd }) catch return .{ .err = "out of memory" };
    Io.Dir.cwd().createDir(io, dir, @enumFromInt(0o700)) catch return .{ .err = "could not create cgroup" };
    var ok = true;
    const max_path = std.fmt.allocPrint(a, "{s}/pids.max", .{dir}) catch return .{ .err = "out of memory" };
    if (!writeRawFile(io, max_path, "64\n")) ok = false;
    if (ok) {
        const procs_path = std.fmt.allocPrint(a, "{s}/cgroup.procs", .{dir}) catch return .{ .err = "out of memory" };
        const pid_s = std.fmt.allocPrint(a, "{d}\n", .{std.c.getpid()}) catch return .{ .err = "out of memory" };
        if (!writeRawFile(io, procs_path, pid_s)) ok = false;
    }
    if (!ok) {
        Io.Dir.cwd().deleteDir(io, dir) catch {};
        return .{ .err = "cgroup pids delegation could not be activated" };
    }
    return .{ .ok = .{ .parent = parent, .dir = dir, .active = true } };
}

fn cleanupCgroup(io: Io, a: Allocator, cg: *const CgroupSetup) void {
    if (!cg.active) return;
    const procs_path = std.fmt.allocPrint(a, "{s}/cgroup.procs", .{cg.parent}) catch return;
    const pid_s = std.fmt.allocPrint(a, "{d}\n", .{std.c.getpid()}) catch return;
    if (!writeRawFile(io, procs_path, pid_s)) {
        writeErr(io, "tokencode sandbox: warning: could not leave the sandbox cgroup; cleanup uncertain\n");
    }
    Io.Dir.cwd().deleteDir(io, cg.dir) catch {};
}

fn buildModeArgv(a: Allocator, mode: []const u8, cfg: WrapperCfg, temp_leaf: []const u8, inner: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(a, mode);
    try out.append(a, if (cfg.read_only) "ro" else "rw");
    try out.append(a, if (cfg.network_off) "netoff" else "netallow");
    try out.append(a, temp_leaf);
    try out.append(a, if (cfg.isolate_ns) "ns=1" else "ns=0");
    try out.append(a, if (cfg.pid_ns) "pidns=1" else "pidns=0");
    try out.append(a, if (cfg.cgroup) "cgroup=1" else "cgroup=0");
    for (cfg.ro_roots[0..cfg.ro_count]) |root| {
        try out.append(a, try std.fmt.allocPrint(a, "ro={s}", .{root}));
    }
    try out.append(a, "--");
    for (inner) |x| try out.append(a, x);
    return out.toOwnedSlice(a);
}

fn profileFromCfg(cfg: WrapperCfg) Profile {
    var p = Profile{
        .mode = .landlock,
        .read_only = cfg.read_only,
        .network_off = cfg.network_off,
        .required = true,
        .temp = cfg.temp,
        .read_only_count = cfg.ro_count,
        .isolate_namespaces = cfg.isolate_ns,
        .pid_namespace = cfg.pid_ns,
        .cgroup = cfg.cgroup,
        .raw = "wrapper",
    };
    for (cfg.ro_roots[0..cfg.ro_count], 0..) |root, i| p.read_only_paths[i] = root;
    return p;
}

fn childSpawnEnv(io: Io, a: Allocator, temp_leaf: []const u8) ?std.process.Environ.Map {
    var map = std.process.Environ.createMap(env.current, a) catch return null;
    map.put("TMPDIR", temp_leaf) catch return null;
    map.put("TMP", temp_leaf) catch return null;
    map.put("TEMP", temp_leaf) catch return null;
    _ = io;
    return map;
}

/// Unrestricted supervisor: prepares private temp/cgroup, launches the confined child, waits and
/// cleans up. Kept unrestricted so it can remove the private temp root and leave the cgroup.
fn runWrapper(io: Io, a: Allocator, args: []const []const u8) i32 {
    const cfg = parseWrapperArgs(args) orelse return 126;
    const workspace = std.process.currentPathAlloc(io, a) catch return activationError(io, "cannot determine workspace root");
    if (!fsutil.isDir(io, workspace)) return activationError(io, "workspace root is missing or not a directory");
    const base_res = tempBase(io, cfg, a);
    const base = switch (base_res) {
        .ok => |b| b,
        .err => |m| return activationError(io, m),
    };
    const rnd = core.randomHex(io, a, 6) catch "000000";
    const temp_leaf = std.fmt.allocPrint(a, "{s}/.tokencode-sb-{d}-{s}", .{ base, std.c.getpid(), rnd }) catch return activationError(io, "out of memory");
    Io.Dir.cwd().createDir(io, temp_leaf, @enumFromInt(0o700)) catch return activationError(io, "could not create private temp directory");
    defer Io.Dir.cwd().deleteTree(io, temp_leaf) catch {};
    var cg: CgroupSetup = .{};
    switch (setupCgroup(io, a, cfg)) {
        .ok => |c| cg = c,
        .err => |m| return activationError(io, m),
    }
    defer cleanupCgroup(io, a, &cg);
    const helper = helperPath(io, a) orelse (std.process.executablePathAlloc(io, a) catch return activationError(io, "cannot locate sandbox helper executable"));
    const mode_argv = buildModeArgv(a, CHILD_MODE, cfg, temp_leaf, cfg.cmd) catch return activationError(io, "out of memory");
    var child_full: std.ArrayList([]const u8) = .empty;
    child_full.append(a, helper) catch return activationError(io, "out of memory");
    for (mode_argv) |x| child_full.append(a, x) catch return activationError(io, "out of memory");
    const child_argv = child_full.toOwnedSlice(a) catch return activationError(io, "out of memory");
    var env_map = childSpawnEnv(io, a, temp_leaf) orelse return activationError(io, "cannot prepare child environment");
    defer env_map.deinit();
    var child = std.process.spawn(io, .{
        .argv = child_argv,
        .cwd = .inherit,
        .environ_map = &env_map,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |e| {
        var buf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "tokencode sandbox: cannot start confined child: {s}\n", .{@errorName(e)}) catch "tokencode sandbox: cannot start confined child\n";
        writeErr(io, line);
        return 127;
    };
    const term = process.waitChild(io, &child, null, false);
    if (term.cleanup.uncertain) writeErr(io, "tokencode sandbox: warning: supervisor process-tree cleanup uncertain\n");
    if (term.code) |c| return c;
    if (term.signal) |s| return 128 + s;
    return 1;
}

/// Confined child: installs namespaces, Landlock and seccomp, then runs either the target command
/// or (for a PID namespace) an init helper that mounts the new /proc and starts the command.
fn runChild(io: Io, a: Allocator, args: []const []const u8) i32 {
    const cfg = parseWrapperArgs(args) orelse return 126;
    const workspace = std.process.currentPathAlloc(io, a) catch return activationError(io, "cannot determine workspace root");
    if (installNamespaces(io, a, cfg)) |m| return activationError(io, m);
    const exe = helperPath(io, a) orelse (std.process.executablePathAlloc(io, a) catch null);
    const profile = profileFromCfg(cfg);
    var spawn_argv: []const []const u8 = cfg.cmd;
    if (cfg.pid_ns) {
        // The init helper mounts the fresh procfs while it still has capabilities in the new
        // user namespace, then installs Landlock/seccomp before starting the target command.
        const helper = exe orelse return activationError(io, "cannot locate sandbox helper executable");
        const init_mode = buildModeArgv(a, INIT_MODE, cfg, cfg.temp, cfg.cmd) catch return activationError(io, "out of memory");
        var full: std.ArrayList([]const u8) = .empty;
        full.append(a, helper) catch return activationError(io, "out of memory");
        for (init_mode) |x| full.append(a, x) catch return activationError(io, "out of memory");
        spawn_argv = full.toOwnedSlice(a) catch return activationError(io, "out of memory");
    } else {
        if (install(io, a, profile, workspace, cfg.temp, null)) |m| return activationError(io, m);
    }
    var child = std.process.spawn(io, .{
        .argv = spawn_argv,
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
    if (term.cleanup.uncertain) writeErr(io, "tokencode sandbox: warning: process-tree cleanup uncertain\n");
    if (term.code) |c| return c;
    if (term.signal) |s| return 128 + s;
    return 1;
}

/// PID-namespace init helper (PID 1): mount a procfs view for the new PID namespace, then run
/// and wait for the command. Restrictions are inherited from `_sandbox_child`.
fn runInit(io: Io, a: Allocator, args: []const []const u8) i32 {
    const cfg = parseWrapperArgs(args) orelse return 126;
    const workspace = std.process.currentPathAlloc(io, a) catch return activationError(io, "cannot determine workspace root");
    const src: [*:0]const u8 = "proc";
    const target: [*:0]const u8 = "/proc";
    const fstype: [*:0]const u8 = "proc";
    const mr = linux.mount(src, target, fstype, MS_NOSUID | MS_NODEV | MS_NOEXEC, 0);
    if (sysResult(mr) != 0) return activationError(io, "PID namespace procfs mount failed");
    const profile = profileFromCfg(cfg);
    if (install(io, a, profile, workspace, cfg.temp, null)) |m| return activationError(io, m);
    var child = std.process.spawn(io, .{
        .argv = cfg.cmd,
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
    if (term.cleanup.uncertain) writeErr(io, "tokencode sandbox: warning: init process-tree cleanup uncertain\n");
    if (term.code) |c| return c;
    if (term.signal) |s| return 128 + s;
    return 1;
}

pub fn isWrapperInvocation(argv: []const []const u8) bool {
    if (argv.len == 0) return false;
    return std.mem.eql(u8, argv[0], EXEC_MODE) or std.mem.eql(u8, argv[0], CHILD_MODE) or std.mem.eql(u8, argv[0], INIT_MODE);
}

/// Entry point for the hidden `_sandbox_*` commands (argv excludes the executable).
pub fn cliEntry(io: Io, a: Allocator, argv: []const []const u8) i32 {
    if (argv.len < 1) return 2;
    if (std.mem.eql(u8, argv[0], EXEC_MODE)) return runWrapper(io, a, argv[1..]);
    if (std.mem.eql(u8, argv[0], CHILD_MODE)) return runChild(io, a, argv[1..]);
    if (std.mem.eql(u8, argv[0], INIT_MODE)) return runInit(io, a, argv[1..]);
    return 2;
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
    try std.testing.expect(wrapped.len >= 11);
    try std.testing.expectEqualStrings(EXEC_MODE, wrapped[1]);

    const obj = parse(try JS.parse(a, "{\"mode\":\"workspace_write\",\"temp\":\"/var/tmp/sb-temp\",\"read_only_paths\":[\"/opt/readonly\"],\"namespaces\":true,\"pid_namespace\":true,\"cgroup\":true}"));
    try std.testing.expectEqualStrings("/var/tmp/sb-temp", obj.temp);
    try std.testing.expectEqual(@as(usize, 1), obj.read_only_count);
    try std.testing.expectEqualStrings("/opt/readonly", obj.read_only_paths[0]);
    try std.testing.expect(obj.isolate_namespaces and obj.pid_namespace and obj.cgroup);
    const r2 = try reportJ(a, obj);
    try std.testing.expectEqualStrings("per_invocation_private_subdir", JS.string(r2, "temp_scope").?);
    try std.testing.expectEqualStrings("/var/tmp/sb-temp", JS.string(r2, "temp").?);
    const bad_temp = parse(try JS.parse(a, "{\"mode\":\"strict\",\"temp\":\"relative\"}"));
    try std.testing.expect(bad_temp.invalid);
    const missing_temp = parse(try JS.parse(a, "{\"mode\":\"strict\",\"temp\":\"/no/such/sandbox-temp-root\"}"));
    try std.testing.expect(missing_temp.invalid == false);
    switch (check(missing_temp)) {
        .ok => return error.TestUnexpectedResult,
        .err => |m| try std.testing.expect(std.mem.indexOf(u8, m, "temp root") != null),
    }
    const missing_ro = parse(try JS.parse(a, "{\"mode\":\"strict\",\"read_only_paths\":[\"/no/such/sandbox-ro-root\"]}"));
    switch (check(missing_ro)) {
        .ok => return error.TestUnexpectedResult,
        .err => |m| try std.testing.expect(std.mem.indexOf(u8, m, "read-only root") != null),
    }
    const bad_root = parse(try JS.parse(a, "{\"mode\":\"strict\",\"read_only_paths\":[\"relative\"]}"));
    try std.testing.expect(bad_root.invalid);
    const bad_type = parse(try JS.parse(a, "{\"mode\":\"strict\",\"read_only_paths\":\"nope\"}"));
    try std.testing.expect(bad_type.invalid);
    const argv2 = try buildWrappedArgv(a, "/bin/tokencode", obj, &.{ "sh", "-c", "true" });
    var saw_ro = false;
    for (argv2) |x| if (std.mem.eql(u8, x, "ro=/opt/readonly")) {
        saw_ro = true;
    };
    try std.testing.expect(saw_ro);
    try std.testing.expect(parseWrapperArgs(argv2[2..]) != null);
}
