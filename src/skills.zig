//! Skills in the Agent Skills format: a directory with a SKILL.md that opens with a name and a description.
//! Extended invocation metadata (arguments, permission restrictions) is parsed here and only
//! activated by the opt-in `skill_tools` feature.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const env = @import("env.zig");
const fsutil = @import("fsutil.zig");
const compaction = @import("compaction.zig");
const settings = @import("settings.zig");
const permissions = @import("permissions.zig");

pub const MAX_SKILL_BYTES: usize = 1_000_000;
pub const MAX_ARGS: usize = 32;
pub const MAX_ARG_VALUE: usize = 8192;
pub const MAX_RENDERED: usize = 262_144;

pub const Arg = struct {
    name: []const u8,
    required: bool = true,
    default: []const u8 = "",
    description: []const u8 = "",
};

pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    path: []const u8,
    body: []const u8 = "",
    arguments: []const Arg = &.{},
    arguments_declared: bool = false,
    policy: permissions.Policy = .{},
    invalid: ?[]const u8 = null,
};

const ParsedFront = struct {
    meta: std.StringHashMapUnmanaged([]const u8),
    body: []const u8,
};

fn parseFront(a: Allocator, text: []const u8) !ParsedFront {
    var out: std.StringHashMapUnmanaged([]const u8) = .empty;
    const first_nl = std.mem.indexOfScalar(u8, text, '\n');
    const first = if (first_nl) |n| text[0..n] else text;
    if (!std.mem.eql(u8, std.mem.trim(u8, first, " \t\r"), "---")) return .{ .meta = out, .body = text };
    var key: ?[]const u8 = null;
    var pos: usize = if (first_nl) |n| n + 1 else text.len;
    var body: []const u8 = text[text.len..];
    while (pos < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n');
        const raw_line = if (nl) |n| text[pos..n] else text[pos..];
        pos = if (nl) |n| n + 1 else text.len;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t"), "---")) {
            body = text[pos..];
            break;
        }
        if (key != null and line.len > 0 and (line[0] == ' ' or line[0] == '\t')) {
            const prev = out.get(key.?) orelse "";
            const joined = try std.fmt.allocPrint(a, "{s} {s}", .{ prev, std.mem.trim(u8, line, " \t") });
            try out.put(a, key.?, std.mem.trim(u8, joined, " \t"));
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name_raw = std.mem.trim(u8, line[0..colon], " \t");
        if (name_raw.len == 0 or name_raw[0] == '#') continue;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        const stored = if (std.mem.eql(u8, value, ">") or std.mem.eql(u8, value, "|") or std.mem.eql(u8, value, ">-") or std.mem.eql(u8, value, "|-"))
            ""
        else
            std.mem.trim(u8, value, "\"'");
        try out.put(a, name_raw, stored);
        key = name_raw;
    }
    return .{ .meta = out, .body = body };
}

pub fn frontMatter(a: Allocator, text: []const u8) !std.StringHashMapUnmanaged([]const u8) {
    const parsed = try parseFront(a, text);
    return parsed.meta;
}

pub fn skillDirs(io: Io, a: Allocator, cwd: []const u8, project: bool) ![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(a);
    const home = try env.freehandHome(a);
    try dirs.append(a, try std.fs.path.join(a, &.{ home, "skills" }));
    if (project) {
        const resolved = fsutil.canonicalize(io, a, cwd);
        const root = settings.gitRoot(io, a, resolved) orelse resolved;
        var bases: std.ArrayList([]const u8) = .empty;
        defer bases.deinit(a);
        try bases.append(a, root);
        if (!std.mem.eql(u8, root, resolved)) try bases.append(a, resolved);
        for (bases.items) |base| {
            try dirs.append(a, try std.fs.path.join(a, &.{ base, ".agents", "skills" }));
            try dirs.append(a, try std.fs.path.join(a, &.{ base, ".freehand", "skills" }));
        }
    }
    return dirs.toOwnedSlice(a);
}

fn charPrefix(a: Allocator, text: []const u8, n: usize) ![]const u8 {
    return a.dupe(u8, compaction.utf8Take(text, n));
}

fn collapseDesc(a: Allocator, d: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var it = std.mem.tokenizeAny(u8, d, " \t\r\n");
    var first = true;
    while (it.next()) |tok| {
        if (!first) try out.append(a, ' ');
        first = false;
        try out.appendSlice(a, tok);
    }
    return a.dupe(u8, compaction.utf8Take(out.items, 500));
}

/// One entry per name; a later directory (the project's) replaces an earlier one (the person's).
pub fn skills(io: Io, a: Allocator, cwd: []const u8, project: bool) ![]Skill {
    const dirs = try skillDirs(io, a, cwd, project);
    defer a.free(dirs);
    var found: std.ArrayList(Skill) = .empty;
    defer found.deinit(a);
    for (dirs) |root| {
        var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(a);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            try names.append(a, try a.dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        for (names.items) |name| {
            const file = try std.fs.path.join(a, &.{ root, name, "SKILL.md" });
            const raw = fsutil.readFileNoLimit(io, a, file) orelse continue;
            const meta = try frontMatter(a, try charPrefix(a, raw, 8000));
            var sname: []const u8 = name;
            if (meta.get("name")) |n| if (n.len != 0) {
                sname = n;
            };
            const desc = if (meta.get("description")) |d| try collapseDesc(a, d) else "";
            const skill = Skill{ .name = sname, .description = desc, .path = file };
            var replaced = false;
            for (found.items) |*slot| {
                if (std.mem.eql(u8, slot.name, sname)) {
                    slot.* = skill;
                    replaced = true;
                    break;
                }
            }
            if (!replaced) try found.append(a, skill);
        }
    }
    return found.toOwnedSlice(a);
}

pub const LoadResult = union(enum) { ok: Skill, err: []const u8 };

fn validArgName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (!(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

fn argFromObject(a: Allocator, name: []const u8, v: J) !Arg {
    if (!validArgName(name)) return error.InvalidArgumentName;
    if (v == .string) return .{ .name = try a.dupe(u8, name), .required = false, .default = try a.dupe(u8, v.string) };
    if (v != .object) return error.InvalidArgumentDeclaration;
    var required: ?bool = null;
    var default: []const u8 = "";
    var has_default = false;
    var desc: []const u8 = "";
    var it = v.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (std.mem.eql(u8, k, "required")) {
            if (e.value_ptr.* != .bool) return error.InvalidArgumentDeclaration;
            required = e.value_ptr.*.bool;
        } else if (std.mem.eql(u8, k, "default")) {
            if (e.value_ptr.* != .string) return error.InvalidArgumentDeclaration;
            default = try a.dupe(u8, e.value_ptr.*.string);
            has_default = true;
        } else if (std.mem.eql(u8, k, "description")) {
            if (e.value_ptr.* != .string) return error.InvalidArgumentDeclaration;
            desc = try a.dupe(u8, e.value_ptr.*.string);
        } else return error.InvalidArgumentDeclaration;
    }
    return .{ .name = try a.dupe(u8, name), .required = required orelse !has_default, .default = default, .description = desc };
}

fn addArg(a: Allocator, out: *std.ArrayList(Arg), arg: Arg) !void {
    if (out.items.len >= MAX_ARGS) return error.TooManyArguments;
    for (out.items) |x| if (std.mem.eql(u8, x.name, arg.name)) return error.DuplicateArgument;
    try out.append(a, arg);
}

fn parseArguments(a: Allocator, raw: []const u8) ![]const Arg {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    var out: std.ArrayList(Arg) = .empty;
    defer out.deinit(a);
    if (text.len == 0) return &.{};
    if (text[0] == '{' or text[0] == '[') {
        const parsed_opt = JS.parseMaybe(a, text);
        if (text[0] == '[' and parsed_opt == null) {
            // YAML-style inline list: [target, dry]
            if (text[text.len - 1] != ']') return error.InvalidArguments;
            var it = std.mem.tokenizeAny(u8, text[1 .. text.len - 1], ", \t\r\n");
            while (it.next()) |tok| {
                if (!validArgName(tok)) return error.InvalidArgumentName;
                try addArg(a, &out, .{ .name = try a.dupe(u8, tok) });
            }
            return out.toOwnedSlice(a);
        }
        const parsed = parsed_opt orelse return error.InvalidArguments;
        if (parsed == .object) {
            var it = parsed.object.iterator();
            while (it.next()) |e| try addArg(a, &out, try argFromObject(a, e.key_ptr.*, e.value_ptr.*));
        } else if (parsed == .array) {
            for (parsed.array.items) |item| {
                if (item == .string) {
                    if (!validArgName(item.string)) return error.InvalidArgumentName;
                    try addArg(a, &out, .{ .name = try a.dupe(u8, item.string) });
                } else if (item == .object) {
                    const name = JS.string(item, "name") orelse return error.InvalidArgumentName;
                    var rest = JS.obj();
                    var it = item.object.iterator();
                    while (it.next()) |e| {
                        if (std.mem.eql(u8, e.key_ptr.*, "name")) continue;
                        try rest.object.put(a, try a.dupe(u8, e.key_ptr.*), e.value_ptr.*);
                    }
                    try addArg(a, &out, try argFromObject(a, name, rest));
                } else return error.InvalidArgumentDeclaration;
            }
        } else return error.InvalidArguments;
    } else {
        var it = std.mem.tokenizeAny(u8, text, ", \t\r\n");
        while (it.next()) |tok| {
            if (!validArgName(tok)) return error.InvalidArgumentName;
            try addArg(a, &out, .{ .name = try a.dupe(u8, tok) });
        }
    }
    return out.toOwnedSlice(a);
}

fn parseAllowedTools(a: Allocator, raw: []const u8) ![]const permissions.Rule {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return error.InvalidAllowedTools;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(a);
    if (text[0] == '[') {
        if (JS.parseMaybe(a, text)) |parsed| {
            if (parsed != .array) return error.InvalidAllowedTools;
            for (parsed.array.items) |it| {
                if (it != .string) return error.InvalidAllowedTools;
                try names.append(a, it.string);
            }
        } else {
            // YAML-style inline list: [read, grep, invoke_skill]
            if (text[text.len - 1] != ']') return error.InvalidAllowedTools;
            var it = std.mem.tokenizeAny(u8, text[1 .. text.len - 1], ", \t\r\n");
            while (it.next()) |tok| try names.append(a, tok);
        }
    } else {
        var it = std.mem.tokenizeAny(u8, text, ", \t\r\n");
        while (it.next()) |tok| try names.append(a, tok);
    }
    if (names.items.len > 128) return error.InvalidAllowedTools;
    const rules = try a.alloc(permissions.Rule, names.items.len);
    for (names.items, 0..) |raw_name, i| {
        const name = std.mem.trim(u8, raw_name, " \t\r\n");
        if (name.len == 0 or name.len > 200) return error.InvalidAllowedTools;
        for (name) |c| if (c <= ' ' or c == 127) return error.InvalidAllowedTools;
        rules[i] = if (std.mem.eql(u8, name, "*"))
            .{ .kind = .wildcard, .decision = .allow, .tool = try a.dupe(u8, name) }
        else
            .{ .kind = .tool, .decision = .allow, .tool = try a.dupe(u8, name) };
    }
    return rules;
}

fn parseSkillPolicy(a: Allocator, meta: std.StringHashMapUnmanaged([]const u8)) !permissions.Policy {
    var combined = permissions.Policy.empty();
    if (meta.get("permissions")) |raw| {
        const text = std.mem.trim(u8, raw, " \t\r\n");
        if (text.len != 0) {
            if (text[0] != '{') return error.InvalidPermissions;
            const j = JS.parseMaybe(a, text) orelse return error.InvalidPermissions;
            if (j != .object) return error.InvalidPermissions;
            const p = (try permissions.parsePolicy(a, j, null)) orelse return error.InvalidPermissions;
            combined = try permissions.Policy.intersect(a, combined, p);
        }
    }
    if (meta.get("allowed-tools")) |raw| {
        const rules = try parseAllowedTools(a, raw);
        const layers = try a.alloc(permissions.RuleSet, 1);
        layers[0] = .{ .default = .deny, .rules = rules };
        combined = try permissions.Policy.intersect(a, combined, .{ .layers = layers });
    }
    return combined;
}

fn parseSkillText(a: Allocator, fallback_name: []const u8, path: []const u8, raw: []const u8) Skill {
    var sk = Skill{ .name = fallback_name, .description = "", .path = path };
    if (raw.len > MAX_SKILL_BYTES) {
        sk.invalid = "skill file is larger than 1000000 bytes";
        return sk;
    }
    const parsed = parseFront(a, raw) catch {
        sk.invalid = "could not read skill front matter";
        return sk;
    };
    if (parsed.meta.get("name")) |n| {
        const t = std.mem.trim(u8, n, " \t\r\n");
        if (t.len != 0) sk.name = t;
    }
    if (parsed.meta.get("description")) |d| sk.description = collapseDesc(a, d) catch "";
    sk.body = parsed.body;
    if (parsed.meta.get("arguments")) |raw_args| {
        sk.arguments_declared = true;
        sk.arguments = parseArguments(a, raw_args) catch |e| blk: {
            sk.invalid = std.fmt.allocPrint(a, "invalid arguments declaration: {s}", .{@errorName(e)}) catch "invalid arguments declaration";
            break :blk &.{};
        };
    }
    sk.policy = parseSkillPolicy(a, parsed.meta) catch |e| blk: {
        if (sk.invalid == null) sk.invalid = std.fmt.allocPrint(a, "invalid permission metadata: {s}", .{@errorName(e)}) catch "invalid permission metadata";
        break :blk permissions.Policy.empty();
    };
    return sk;
}

pub fn load(io: Io, a: Allocator, path: []const u8) LoadResult {
    const raw = fsutil.readFile(io, a, path, MAX_SKILL_BYTES) orelse return .{
        .err = std.fmt.allocPrint(a, "skill file is unreadable or larger than {d} bytes: {s}", .{ MAX_SKILL_BYTES, path }) catch "skill file unreadable",
    };
    const dir = std.fs.path.dirname(path) orelse "";
    const fallback = std.fs.path.basename(dir);
    return .{ .ok = parseSkillText(a, if (fallback.len != 0) fallback else "skill", path, raw) };
}

pub const RenderResult = union(enum) { ok: []const u8, err: []const u8 };

fn scalarText(a: Allocator, v: J) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        .integer => |n| std.fmt.allocPrint(a, "{d}", .{n}) catch null,
        .float => |f| JS.fmtG(a, f) catch null,
        .number_string => |s| s,
        .bool => |b| if (b) "true" else "false",
        else => null,
    };
}

fn pushCapped(a: Allocator, out: *std.ArrayList(u8), text: []const u8) ?[]const u8 {
    if (out.items.len + text.len > MAX_RENDERED) return "rendered skill is larger than 262144 bytes";
    out.appendSlice(a, text) catch return "out of memory";
    return null;
}

fn renderBody(a: Allocator, sk: *const Skill, vals: []const []const u8) RenderResult {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const body = sk.body;
    var i: usize = 0;
    while (i < body.len) {
        const c = body[i];
        if (c == '$') {
            if (std.mem.startsWith(u8, body[i..], "$ARGUMENTS")) {
                var first = true;
                for (vals) |v| {
                    if (v.len == 0) continue;
                    if (!first) if (pushCapped(a, &out, " ")) |m| return .{ .err = m };
                    first = false;
                    if (pushCapped(a, &out, v)) |m| return .{ .err = m };
                }
                i += "$ARGUMENTS".len;
                continue;
            }
            if (sk.arguments_declared and i + 1 < body.len and std.ascii.isDigit(body[i + 1])) {
                var j = i + 1;
                var num: usize = 0;
                while (j < body.len and std.ascii.isDigit(body[j])) : (j += 1) {
                    num = num * 10 + (body[j] - '0');
                    if (num > 100000) break;
                }
                if (num == 0 or num > sk.arguments.len) {
                    return .{ .err = std.fmt.allocPrint(a, "positional placeholder ${d} has no declared argument in skill '{s}'", .{ num, sk.name }) catch "positional placeholder is out of range" };
                }
                if (pushCapped(a, &out, vals[num - 1])) |m| return .{ .err = m };
                i = j;
                continue;
            }
            if (pushCapped(a, &out, "$")) |m| return .{ .err = m };
            i += 1;
            continue;
        }
        if (c == '{' and i + 1 < body.len and body[i + 1] == '{') {
            if (std.mem.indexOf(u8, body[i + 2 ..], "}}")) |off| {
                const end = i + 2 + off;
                const inner = std.mem.trim(u8, body[i + 2 .. end], " \t\r\n");
                if (validArgName(inner)) {
                    var found: ?usize = null;
                    for (sk.arguments, 0..) |decl, di| if (std.mem.eql(u8, decl.name, inner)) {
                        found = di;
                        break;
                    };
                    if (found) |di| {
                        if (pushCapped(a, &out, vals[di])) |m| return .{ .err = m };
                        i = end + 2;
                        continue;
                    }
                    if (sk.arguments_declared) {
                        return .{ .err = std.fmt.allocPrint(a, "placeholder '{{{{{s}}}}}' is not declared in skill '{s}'", .{ inner, sk.name }) catch "unknown placeholder" };
                    }
                }
                if (pushCapped(a, &out, body[i .. end + 2])) |m| return .{ .err = m };
                i = end + 2;
                continue;
            }
        }
        if (pushCapped(a, &out, body[i .. i + 1])) |m| return .{ .err = m };
        i += 1;
    }
    return .{ .ok = out.toOwnedSlice(a) catch return .{ .err = "out of memory" } };
}

/// Render a loaded skill with validated arguments. `args_in` must be an object or null.
pub fn render(a: Allocator, sk: *const Skill, args_in: J) RenderResult {
    if (sk.invalid) |why| return .{ .err = std.fmt.allocPrint(a, "skill '{s}' is invalid: {s}", .{ sk.name, why }) catch "invalid skill" };
    var input: ?J = null;
    if (args_in == .object) {
        input = args_in;
    } else if (args_in == .null) {
        input = null;
    } else return .{ .err = "args must be a JSON object" };
    const vals = a.alloc([]const u8, sk.arguments.len) catch return .{ .err = "out of memory" };
    for (sk.arguments, 0..) |decl, idx| vals[idx] = decl.default;
    if (input) |obj| {
        var it = obj.object.iterator();
        while (it.next()) |e| {
            const k = e.key_ptr.*;
            var found: ?usize = null;
            for (sk.arguments, 0..) |decl, di| if (std.mem.eql(u8, decl.name, k)) {
                found = di;
                break;
            };
            const di = found orelse return .{ .err = std.fmt.allocPrint(a, "unknown argument '{s}' for skill '{s}'", .{ k, sk.name }) catch "unknown argument" };
            if (e.value_ptr.* == .null) continue;
            const txt = scalarText(a, e.value_ptr.*) orelse return .{ .err = std.fmt.allocPrint(a, "argument '{s}' must be a string, number, or boolean", .{k}) catch "invalid argument type" };
            if (txt.len > MAX_ARG_VALUE) return .{ .err = std.fmt.allocPrint(a, "argument '{s}' is longer than {d} bytes", .{ k, MAX_ARG_VALUE }) catch "argument too long" };
            vals[di] = txt;
        }
    }
    for (sk.arguments, 0..) |decl, idx| {
        if (vals[idx].len == 0 and decl.required) {
            return .{ .err = std.fmt.allocPrint(a, "missing required argument '{s}' for skill '{s}'", .{ decl.name, sk.name }) catch "missing required argument" };
        }
    }
    return renderBody(a, sk, vals);
}

pub const InvokeOk = struct {
    name: []const u8,
    path: []const u8,
    text: []const u8,
    policy: permissions.Policy,
};

pub const InvokeResult = union(enum) { ok: InvokeOk, err: []const u8 };

/// Resolve a discovered skill (project skills only when trusted), load it, and render `args_in`.
pub fn invoke(io: Io, a: Allocator, cwd: []const u8, project: bool, name: []const u8, args_in: J) InvokeResult {
    const listed = skills(io, a, cwd, project) catch return .{ .err = "could not read the skills directory" };
    var path: ?[]const u8 = null;
    for (listed) |s| if (std.mem.eql(u8, s.name, name)) {
        path = s.path;
        break;
    };
    const p = path orelse return .{ .err = std.fmt.allocPrint(a, "unknown skill '{s}' (run `zhand skills` to list available skills)", .{name}) catch "unknown skill" };
    const loaded = load(io, a, p);
    const sk = switch (loaded) {
        .ok => |s| s,
        .err => |m| return .{ .err = m },
    };
    if (sk.invalid) |why| return .{ .err = std.fmt.allocPrint(a, "skill '{s}' is invalid: {s}", .{ sk.name, why }) catch "invalid skill" };
    const rendered = render(a, &sk, args_in);
    const text = switch (rendered) {
        .ok => |t| t,
        .err => |m| return .{ .err = m },
    };
    return .{ .ok = .{ .name = sk.name, .path = sk.path, .text = text, .policy = sk.policy } };
}

pub fn block(io: Io, a: Allocator, cwd: []const u8, project: bool) !?[]u8 {
    const listed = try skills(io, a, cwd, project);
    defer a.free(listed);
    if (listed.len == 0) return null;
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(a);
    for (listed, 0..) |s, i| {
        if (i > 0) try rows.append(a, '\n');
        try rows.appendSlice(a, try std.fmt.allocPrint(a, "- {s}: {s} ({s})", .{ s.name, s.description, s.path }));
    }
    return try std.fmt.allocPrint(a, "<skills>\nInstructions the person keeps for particular kinds of task, one file each. Read a file when your task matches its description.\n{s}\n</skills>", .{rows.items});
}

fn listSkills(io: Io, a: Allocator, cwd: []const u8, trusted: bool, stdout: anytype) i32 {
    const found = skills(io, a, cwd, trusted) catch return 1;
    for (found) |s| {
        stdout.print("{s}  {s}\n    {s}\n", .{ s.name, compaction.utf8Take(s.description, 100), s.path }) catch {};
    }
    if (found.len == 0) {
        stdout.writeAll("No skills. A skill is a directory with a SKILL.md that opens with `name:` and `description:`, in:\n") catch {};
        const dirs = skillDirs(io, a, cwd, trusted) catch return 1;
        for (dirs) |d| stdout.print("  {s}\n", .{d}) catch {};
    }
    if (!trusted) stdout.writeAll("This folder is not trusted, so its own skills are left out.\n") catch {};
    return 0;
}

fn runShow(io: Io, a: Allocator, cwd: []const u8, trusted: bool, name: []const u8, stdout: anytype) i32 {
    const found = skills(io, a, cwd, trusted) catch return 1;
    var path: ?[]const u8 = null;
    for (found) |s| if (std.mem.eql(u8, s.name, name)) {
        path = s.path;
        break;
    };
    const p = path orelse {
        std.debug.print("zhand skills: error: unknown skill '{s}'\n", .{name});
        return 2;
    };
    const loaded = load(io, a, p);
    const sk = switch (loaded) {
        .ok => |s| s,
        .err => |m| {
            std.debug.print("zhand skills: error: {s}\n", .{m});
            return 2;
        },
    };
    stdout.print("name: {s}\npath: {s}\ndescription: {s}\n", .{ sk.name, sk.path, sk.description }) catch {};
    if (sk.arguments_declared) {
        if (sk.arguments.len == 0) {
            stdout.writeAll("arguments: (none)\n") catch {};
        } else {
            stdout.writeAll("arguments:\n") catch {};
            for (sk.arguments) |arg| {
                stdout.print("  {s}{s}", .{ arg.name, if (arg.required) " (required)" else "" }) catch {};
                if (arg.default.len != 0) stdout.print(" (default: {s})", .{arg.default}) catch {};
                if (arg.description.len != 0) stdout.print(" - {s}", .{arg.description}) catch {};
                stdout.writeAll("\n") catch {};
            }
        }
    }
    var allow: usize = 0;
    var ask: usize = 0;
    var deny: usize = 0;
    sk.policy.diagnosticsCount(&allow, &ask, &deny);
    stdout.print("permissions: {d} allow, {d} ask, {d} deny rule(s)\n", .{ allow, ask, deny }) catch {};
    if (sk.invalid) |why| stdout.print("invalid: {s}\n", .{why}) catch {};
    stdout.writeAll("\n") catch {};
    stdout.writeAll(sk.body) catch {};
    if (sk.body.len == 0 or sk.body[sk.body.len - 1] != '\n') stdout.writeAll("\n") catch {};
    return 0;
}

fn runRender(io: Io, a: Allocator, cwd: []const u8, trusted: bool, tokens: []const []const u8, stdout: anytype) i32 {
    if (tokens.len == 0) {
        std.debug.print("zhand skills: error: usage: zhand skills render NAME [key=value ...]\n", .{});
        return 2;
    }
    const name = tokens[0];
    var argo = JS.obj();
    for (tokens[1..]) |tok| {
        const eq = std.mem.indexOfScalar(u8, tok, '=') orelse {
            std.debug.print("zhand skills: error: expected key=value argument, got '{s}'\n", .{tok});
            return 2;
        };
        const k = std.mem.trim(u8, tok[0..eq], " \t");
        const v = tok[eq + 1 ..];
        if (k.len == 0) {
            std.debug.print("zhand skills: error: argument name is empty in '{s}'\n", .{tok});
            return 2;
        }
        if (JS.get(argo, k) != null) {
            std.debug.print("zhand skills: error: duplicate argument '{s}'\n", .{k});
            return 2;
        }
        JS.putStr(a, &argo, k, v) catch return 1;
    }
    const res = invoke(io, a, cwd, trusted, name, argo);
    switch (res) {
        .ok => |r| {
            stdout.writeAll(r.text) catch {};
            if (r.text.len == 0 or r.text[r.text.len - 1] != '\n') stdout.writeAll("\n") catch {};
            return 0;
        },
        .err => |m| {
            std.debug.print("zhand skills: error: {s}\n", .{m});
            return 2;
        },
    }
}

pub fn run(io: Io, a: Allocator, args: []const []const u8, stdout: anytype) i32 {
    const cwd = std.process.currentPathAlloc(io, a) catch ".";
    const trusted = (settings.trust(io, a, cwd) orelse false) == true;
    if (args.len != 0 and std.mem.eql(u8, args[0], "show")) {
        if (args.len != 2) {
            std.debug.print("zhand skills: error: usage: zhand skills show NAME\n", .{});
            return 2;
        }
        return runShow(io, a, cwd, trusted, args[1], stdout);
    }
    if (args.len != 0 and (std.mem.eql(u8, args[0], "render") or std.mem.eql(u8, args[0], "invoke"))) {
        return runRender(io, a, cwd, trusted, args[1..], stdout);
    }
    return listSkills(io, a, cwd, trusted, stdout);
}
