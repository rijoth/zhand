//! One POST to a model API with failures classified for the retry logic.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("../core.zig");

pub const NetKind = enum { refused, connection, dns, unreachable_net, timeout, protocol, other };

pub const NetError = struct {
    kind: NetKind,
    detail: []const u8,

    pub fn connectionFailure(self: NetError) bool {
        return self.kind == .refused or self.kind == .connection or self.kind == .dns or self.kind == .unreachable_net;
    }

    pub fn problem(self: NetError, a: Allocator) ![]u8 {
        const kind = self.kind;
        return switch (kind) {
            .refused => a.dupe(u8, "the connection was refused (is the service running at that address?)"),
            .dns => a.dupe(u8, "the service's address could not be found (DNS); check the network or api_base"),
            .timeout => a.dupe(u8, "the service did not answer in time"),
            .connection => blk: {
                if (self.detail.len == 0) break :blk a.dupe(u8, "the connection failed");
                break :blk std.fmt.allocPrint(a, "the connection failed ({s})", .{self.detail});
            },
            .unreachable_net, .other => std.fmt.allocPrint(a, "could not reach the service: {s}", .{self.detail}),
            .protocol => std.fmt.allocPrint(a, "the connection failed ({s})", .{self.detail}),
        };
    }
};

pub fn classifyErr(a: Allocator, err: anyerror) NetError {
    const name = @errorName(err);
    const kind: NetKind = if (std.mem.eql(u8, name, "ConnectionRefused"))
        .refused
    else if (std.mem.eql(u8, name, "ConnectionResetByPeer") or std.mem.eql(u8, name, "BrokenPipe") or std.mem.eql(u8, name, "EndOfStream") or std.mem.eql(u8, name, "NotConnected") or std.mem.eql(u8, name, "ConnectionTimedOut"))
        .connection
    else if (std.mem.eql(u8, name, "NetworkUnreachable") or std.mem.eql(u8, name, "HostUnreachable") or std.mem.eql(u8, name, "NetworkDown"))
        .unreachable_net
    else if (std.mem.eql(u8, name, "UnknownHostName") or std.mem.eql(u8, name, "DnsLookupFailed") or std.mem.eql(u8, name, "TemporaryNameServerFailure"))
        .dns
    else if (std.mem.eql(u8, name, "Timeout") or std.mem.eql(u8, name, "WouldBlock"))
        .timeout
    else if (std.mem.eql(u8, name, "HttpHeadersOversize") or std.mem.eql(u8, name, "HttpHeadersInvalid") or std.mem.eql(u8, name, "HttpChunkInvalid"))
        .protocol
    else
        .other;
    return .{ .kind = kind, .detail = std.fmt.allocPrint(a, "{s}", .{name}) catch name };
}

pub fn hostOf(url: []const u8) []const u8 {
    var rest = url;
    if (std.mem.indexOf(u8, url, "://")) |i| rest = url[i + 3 ..];
    var end = rest.len;
    for (rest, 0..) |c, i| {
        if (c == '/' or c == '?' or c == '#') {
            end = i;
            break;
        }
    }
    var authority = rest[0..end];
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |i| authority = authority[i + 1 ..];
    if (authority.len > 0 and authority[0] == '[') {
        if (std.mem.indexOfScalar(u8, authority, ']')) |i| return authority[1..i];
        return authority;
    }
    if (std.mem.indexOfScalar(u8, authority, ':')) |i| authority = authority[0..i];
    return authority;
}

pub fn hostLower(a: Allocator, url: []const u8) ![]u8 {
    return std.ascii.allocLowerString(a, hostOf(url));
}

const DAYS = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
const MONTHS = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

fn daysFromCivil(y0: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y0 - 1 else y0;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(m + 9, 12);
    const doy = @divTrunc(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146_097 + doe - 719_468;
}

/// `Retry-After`: seconds or an HTTP date; never negative.
pub fn parseRetryAfter(raw: []const u8) ?f64 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (std.fmt.parseFloat(f64, text)) |secs| {
        if (std.math.isFinite(secs)) return @max(secs, 0.0);
    } else |_| {}
    var it = std.mem.tokenizeAny(u8, text, " \t");
    const day_s = it.next() orelse return null;
    var day_ok = false;
    for (DAYS) |d| {
        if (std.mem.startsWith(u8, day_s, d)) day_ok = true;
    }
    if (!day_ok) return null;
    const day = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
    const month_s = it.next() orelse return null;
    var month: i64 = 0;
    for (MONTHS, 1..) |m, i| {
        if (std.mem.eql(u8, m, month_s)) month = @intCast(i);
    }
    if (month == 0) return null;
    const year = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
    const hms_s = it.next() orelse return null;
    var hit = std.mem.splitScalar(u8, hms_s, ':');
    const hh = std.fmt.parseInt(i64, hit.next() orelse return null, 10) catch return null;
    const mm = std.fmt.parseInt(i64, hit.next() orelse return null, 10) catch return null;
    const ss = std.fmt.parseInt(i64, hit.next() orelse return null, 10) catch return null;
    const at = daysFromCivil(year, month, day) * 86_400 + hh * 3600 + mm * 60 + ss;
    const diff = @as(f64, @floatFromInt(at)) - core.now();
    return @max(diff, 0.0);
}

pub const Response = struct {
    io: Io,
    a: Allocator,
    client: *std.http.Client,
    req: *std.http.Client.Request,
    resp: std.http.Client.Response,
    content_type: []const u8,
    retry_after: ?f64,
    status: u16,
    socket_fd: std.posix.fd_t = -1,
    transfer_buf: [64]u8 = undefined,
    reader_ready: bool = false,

    pub fn reader(self: *Response) *Io.Reader {
        self.reader_ready = true;
        return self.resp.reader(&self.transfer_buf);
    }

    pub fn bodyErr(self: *Response) ?anyerror {
        return self.resp.bodyErr();
    }

    pub fn readAll(self: *Response, out_a: Allocator, limit: usize) ![]u8 {
        const r = self.reader();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(out_a);
        var buf: [8192]u8 = undefined;
        while (true) {
            const n = r.readSliceShort(&buf) catch |e| {
                if (e == error.ReadFailed) {
                    if (self.bodyErr()) |be| return be;
                }
                return e;
            };
            if (n == 0) break;
            if (out.items.len + n > limit) return error.StreamTooLong;
            try out.appendSlice(out_a, buf[0..n]);
        }
        const raw = try out.toOwnedSlice(out_a);
        // reference `http::read_all` decodes bodies with `String::from_utf8_lossy`.
        if (std.unicode.utf8ValidateSlice(raw)) return raw;
        return core.lossyUtf8(out_a, raw);
    }

    pub fn deinit(self: *Response) void {
        core.unregisterSocket(self.io, self.socket_fd);
        self.req.deinit();
        self.client.deinit();
        self.a.destroy(self.req);
        self.a.destroy(self.client);
        self.* = undefined;
    }
};

pub const PostError = union(enum) {
    response: *Response,
    status: struct { status: u16, body: []const u8, retry_after: ?f64 },
    network: NetError,
    fatal: []const u8,
    cancelled,
};

fn connectionFd(req: *std.http.Client.Request) ?std.posix.fd_t {
    const conn = req.connection orelse return null;
    return conn.stream_reader.stream.socket.handle;
}

pub fn post(io: Io, a: Allocator, url: []const u8, headers: []const std.http.Header, body: []const u8) !PostError {
    if (core.requested()) return .cancelled;
    const uri = std.Uri.parse(url) catch return .{ .fatal = try std.fmt.allocPrint(a, "invalid URL: {s}", .{url}) };
    const req_ptr = try a.create(std.http.Client.Request);
    const client = try a.create(std.http.Client);
    client.* = .{ .allocator = a, .io = io };
    const req = client.request(.POST, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{ .accept_encoding = .omit },
        .extra_headers = headers,
    }) catch |e| {
        a.destroy(req_ptr);
        client.deinit();
        a.destroy(client);
        return classifyPostErr(a, e);
    };
    req_ptr.* = req;
    const sock_fd = connectionFd(req_ptr);
    if (sock_fd) |fd| core.registerSocket(io, fd);
    req_ptr.transfer_encoding = .{ .content_length = body.len };
    const cleanup_early = struct {
        fn f(rp: *std.http.Client.Request, c: *std.http.Client, aa: Allocator, io2: Io, fd: ?std.posix.fd_t) void {
            if (fd) |sock| core.unregisterSocket(io2, sock);
            rp.deinit();
            c.deinit();
            aa.destroy(rp);
            aa.destroy(c);
        }
    }.f;
    var bw = req_ptr.sendBodyUnflushed(&.{}) catch |e| {
        cleanup_early(req_ptr, client, a, io, sock_fd);
        return classifyPostErr(a, e);
    };
    bw.writer.writeAll(body) catch |e| {
        cleanup_early(req_ptr, client, a, io, sock_fd);
        return classifyPostErr(a, e);
    };
    bw.end() catch |e| {
        cleanup_early(req_ptr, client, a, io, sock_fd);
        return classifyPostErr(a, e);
    };
    req_ptr.connection.?.flush() catch |e| {
        cleanup_early(req_ptr, client, a, io, sock_fd);
        return classifyPostErr(a, e);
    };
    const resp = req_ptr.receiveHead(&.{}) catch |e| {
        cleanup_early(req_ptr, client, a, io, sock_fd);
        return classifyPostErr(a, e);
    };
    const status: u16 = @intFromEnum(resp.head.status);
    const ctype = resp.head.content_type orelse "";
    const retry_after = if (retryAfterHeader(resp.head.bytes)) |ra| parseRetryAfter(ra) else null;

    if (status >= 400) {
        var tmp: Response = .{
            .io = io,
            .a = a,
            .client = client,
            .req = req_ptr,
            .resp = resp,
            .content_type = "",
            .retry_after = retry_after,
            .status = status,
            .socket_fd = sock_fd orelse -1,
        };
        const raw = tmp.readAll(a, 10_000_000) catch "";
        tmp.deinit();
        return .{ .status = .{ .status = status, .body = raw, .retry_after = retry_after } };
    }
    const out = try a.create(Response);
    out.* = .{
        .io = io,
        .a = a,
        .client = client,
        .req = req_ptr,
        .resp = resp,
        .content_type = try a.dupe(u8, ctype),
        .retry_after = retry_after,
        .status = status,
        .socket_fd = sock_fd orelse -1,
    };
    return .{ .response = out };
}

pub fn classifyPostErr(a: Allocator, err: anyerror) PostError {
    if (core.requested()) return .cancelled;
    const name = @errorName(err);
    if (std.mem.indexOf(u8, name, "Certificate") != null or std.mem.indexOf(u8, name, "Tls") != null or std.mem.indexOf(u8, name, "TLS") != null or std.mem.eql(u8, name, "UnsupportedUriScheme")) {
        return .{ .fatal = std.fmt.allocPrint(a, "could not reach the service: {s}", .{name}) catch name };
    }
    return .{ .network = classifyErr(a, err) };
}

fn headerValue(head_bytes: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, head_bytes, "\r\n");
    _ = it.next();
    while (it.next()) |line| {
        if (line.len == 0) break;
        if (std.mem.indexOfScalar(u8, line, ':')) |idx| {
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..idx], " \t"), name)) {
                return std.mem.trim(u8, line[idx + 1 ..], " \t");
            }
        }
    }
    return null;
}

fn retryAfterHeader(head_bytes: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, head_bytes, "\r\n");
    _ = it.next();
    while (it.next()) |line| {
        if (line.len == 0) break;
        if (std.mem.indexOfScalar(u8, line, ':')) |idx| {
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..idx], " \t"), "retry-after")) {
                return std.mem.trim(u8, line[idx + 1 ..], " \t");
            }
        }
    }
    return null;
}

pub const SimpleResponse = struct {
    status: u16,
    body: []const u8,
    content_type: []const u8 = "",
    session_id: ?[]const u8 = null,
    retry_after: ?f64 = null,
};

pub const SimpleError = union(enum) {
    response: SimpleResponse,
    failed: []const u8,
    cancelled,
};

/// A single non-streaming request (GET or POST). Used by auth/catalog helpers.
pub fn requestSimple(io: Io, a: Allocator, method: std.http.Method, url: []const u8, headers: []const std.http.Header, body: ?[]const u8) !SimpleError {
    if (core.requested()) return .cancelled;
    const uri = std.Uri.parse(url) catch return .{ .failed = try std.fmt.allocPrint(a, "invalid URL: {s}", .{url}) };
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();
    var req = client.request(method, uri, .{
        .redirect_behavior = @enumFromInt(3),
        .keep_alive = false,
        .extra_headers = headers,
    }) catch |e| return fromSimpleErr(a, e);
    defer req.deinit();
    if (body) |payload| {
        req.transfer_encoding = .{ .content_length = payload.len };
        var bw = req.sendBodyUnflushed(&.{}) catch |e| return fromSimpleErr(a, e);
        bw.writer.writeAll(payload) catch |e| return fromSimpleErr(a, e);
        bw.end() catch |e| return fromSimpleErr(a, e);
        req.connection.?.flush() catch |e| return fromSimpleErr(a, e);
    } else {
        req.sendBodiless() catch |e| return fromSimpleErr(a, e);
    }
    var resp = req.receiveHead(&.{}) catch |e| return fromSimpleErr(a, e);
    if (connectionFd(&req)) |fd| core.registerSocket(io, fd);
    defer if (connectionFd(&req)) |fd| core.unregisterSocket(io, fd);
    const status: u16 = @intFromEnum(resp.head.status);
    const ra = if (retryAfterHeader(resp.head.bytes)) |raw| parseRetryAfter(raw) else null;
    const ctype = if (resp.head.content_type) |ct| (a.dupe(u8, ct) catch "") else "";
    const sess = if (headerValue(resp.head.bytes, "mcp-session-id")) |v| (a.dupe(u8, v) catch null) else null;
    const encoding = resp.head.content_encoding;
    if (encoding == .compress) return .{ .failed = try a.dupe(u8, "unsupported content encoding") };
    const dec_cap = encoding.minBufferCapacity();
    const dec_buf: []u8 = if (dec_cap == 0) &.{} else a.alloc(u8, dec_cap) catch return .{ .failed = try a.dupe(u8, "out of memory") };
    defer if (dec_buf.len != 0) a.free(dec_buf);
    var tbuf: [64]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = resp.readerDecompressing(&tbuf, &decompress, dec_buf);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = reader.readSliceShort(&buf) catch |e| {
            if (e == error.ReadFailed) {
                if (resp.bodyErr()) |be| return fromSimpleErr(a, be);
            }
            return fromSimpleErr(a, e);
        };
        if (n == 0) break;
        if (out.items.len + n > 16 * 1024 * 1024) return .{ .failed = try a.dupe(u8, "response too large") };
        try out.appendSlice(a, buf[0..n]);
    }
    const raw = try out.toOwnedSlice(a);
    const resp_body = core.lossyUtf8OrSelf(a, raw);
    return .{ .response = .{ .status = status, .body = resp_body, .content_type = ctype, .session_id = sess, .retry_after = ra } };
}

fn fromSimpleErr(a: Allocator, err: anyerror) SimpleError {
    if (core.requested()) return .cancelled;
    const name = @errorName(err);
    return .{ .failed = std.fmt.allocPrint(a, "{s}", .{name}) catch name };
}
