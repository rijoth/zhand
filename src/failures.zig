//! Failed model calls: retry classes, recognizers, and human-readable failure text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const http = @import("providers/http.zig");

pub const NON_RETRYABLE_CODES = [_][]const u8{
    "subscription_sharing_usage_limit_exceeded",   "subscription_sharing_user_not_eligible",
    "subscription_sharing_unsupported_capability", "subscription_sharing_route_not_supported",
    "subscription_sharing_invalid_user",           "chatpass_v2_scope_not_authorized",
    "chatpass_v2_invalid_authorization_context",   "insufficient_quota",
    "quota_exceeded",                              "usage_limit_reached",
    "billing_hard_limit_reached",                  "invalid_api_key",
    "authentication_error",                        "permission_error",
    "invalid_request_error",                       "context_length_exceeded",
    "model_not_found",                             "content_policy_violation",
};
pub const USAGE_LIMIT_CODE = "subscription_sharing_usage_limit_exceeded";
pub const USAGE_URL = "https://chatgpt.com/settings/usage";

pub fn nonRetryable(code: ?[]const u8) bool {
    const c = code orelse return false;
    for (NON_RETRYABLE_CODES) |x| if (std.mem.eql(u8, x, c)) return true;
    return false;
}

pub fn errorCode(a: Allocator, body: []const u8) ?[]const u8 {
    const data = JS.parseMaybe(a, body) orelse return null;
    if (data != .object) return null;
    if (JS.get(data, "error")) |e| {
        switch (e) {
            .object => {
                if (JS.get(e, "code")) |c| if (JS.truthy(c)) if (JS.strOf(c)) |s| return s;
                if (JS.get(e, "type")) |c| if (JS.truthy(c)) if (JS.strOf(c)) |s| return s;
                return null;
            },
            .string => |s| return s,
            else => {},
        }
    }
    return JS.string(data, "code");
}

pub const ModelError = struct {
    status: u16,
    body: []const u8,
    code: ?[]const u8 = null,
    retried_s: f64 = 0,

    pub fn make(a: Allocator, status: u16, body: []const u8) ModelError {
        return .{ .status = status, .body = body, .code = errorCode(a, body) };
    }

    pub fn display(self: ModelError, a: Allocator) ![]u8 {
        const body = @import("providers.zig").utf8Take(self.body, 2000);
        if (self.status != 0) return std.fmt.allocPrint(a, "HTTP {d}: {s}", .{ self.status, body });
        return a.dupe(u8, body);
    }
};

fn containsCI(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Some gateways report image validation as an HTTP 200 stream with an unknown error code.
pub fn imageInputError(body: []const u8) bool {
    return containsCI(body, "input_image image_url normalization error") or
        containsCI(body, "invalid_image") or containsCI(body, "invalid image") or
        containsCI(body, "image data") and (containsCI(body, "invalid") or containsCI(body, "decode") or containsCI(body, "valid image"));
}

pub fn unpaired(body: []const u8) bool {
    return containsCI(body, "`tool_use` ids were found without `tool_result` blocks") or
        containsCI(body, "No tool output found for function call") or
        containsCI(body, "must be followed by tool messages responding to each") or
        containsCI(body, "number of function response parts") or
        containsCI(body, "not the same number of function calls and responses");
}

pub fn effortRejected(body: []const u8) bool {
    return containsCI(body, "reasoning_effort") or containsCI(body, "effort");
}

pub fn mentionsImages(body: []const u8) bool {
    return containsCI(body, "image") or containsCI(body, "vision") or containsCI(body, "multimodal");
}

pub fn mentionsReasoning(body: []const u8) bool {
    return containsCI(body, "reasoning") or containsCI(body, "encrypted") or containsCI(body, "thinking") or containsCI(body, "signature") or containsCI(body, "thought");
}

pub fn contextFull(body: []const u8) bool {
    return containsCI(body, "context length") or containsCI(body, "context window") or
        containsCI(body, "maximum context") or containsCI(body, "prompt is too long") or
        containsCI(body, "input token count") and containsCI(body, "exceeds") or
        containsCI(body, "context_length_exceeded");
}

pub fn localAddress(a: Allocator, api_base: []const u8) bool {
    const host = http.hostLower(a, api_base) catch return false;
    return std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "::1") or std.mem.eql(u8, host, "0.0.0.0") or std.mem.startsWith(u8, host, "127.");
}

fn collapseWs(a: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var first = true;
    var it = std.mem.tokenizeAny(u8, s, " \t\r\n");
    while (it.next()) |tok| {
        if (!first) try out.append(a, ' ');
        first = false;
        try out.appendSlice(a, tok);
    }
    return out.toOwnedSlice(a);
}

fn firstJsonObject(text: []const u8) ?[]const u8 {
    const start = std.mem.indexOfScalar(u8, text, '{') orelse return null;
    var depth: i32 = 0;
    var in_str = false;
    var escape = false;
    var i = start;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_str) {
            if (escape) {
                escape = false;
            } else if (c == '\\') {
                escape = true;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        if (c == '"') {
            in_str = true;
        } else if (c == '{') {
            depth += 1;
        } else if (c == '}') {
            depth -= 1;
            if (depth == 0) return text[start .. i + 1];
        }
    }
    return null;
}

fn innermost(a: Allocator, message: []const u8) anyerror![]u8 {
    if (firstJsonObject(message)) |sub| {
        if (JS.parseMaybe(a, sub)) |inner| {
            if (inner == .object or inner == .array) {
                const deeper = try errorDetail(a, try JS.default(a, inner));
                defer a.free(deeper);
                if (!std.mem.eql(u8, deeper, "no details") and deeper.len > 0 and deeper[0] != '{') {
                    return a.dupe(u8, deeper);
                }
            }
        }
    }
    const collapsed = try collapseWs(a, message);
    defer a.free(collapsed);
    return a.dupe(u8, @import("providers.zig").utf8Take(collapsed, 400));
}

/// The message inside a service's error body.
pub fn errorDetail(a: Allocator, body: []const u8) anyerror![]u8 {
    const text = std.mem.trim(u8, body, " \t\r\n");
    var data: ?J = JS.parseMaybe(a, text);
    if (data) |*d| {
        if (d.* == .array and d.array.items.len > 0) d.* = d.array.items[0];
    }
    if (data) |d| {
        if (d == .object) {
            const inner = JS.get(d, "error") orelse d;
            switch (inner) {
                .string => |s| return innermost(a, s),
                .object => {
                    for ([_][]const u8{ "message", "detail", "error_description" }) |key| {
                        if (JS.string(inner, key)) |s| {
                            if (std.mem.trim(u8, s, " \t").len != 0) return innermost(a, s);
                        }
                    }
                },
                else => {},
            }
            if (JS.string(d, "detail")) |s| return innermost(a, s);
        }
    }
    if (std.mem.indexOf(u8, text, "<title>")) |start| {
        const rest = text[start + 7 ..];
        if (std.mem.indexOf(u8, rest, "</title>")) |end| {
            const title = std.mem.trim(u8, rest[0..end], " \t\r\n");
            return std.fmt.allocPrint(a, "{s}", .{@import("providers.zig").utf8Take(title, 200)});
        }
    }
    // Strip tags and collapse whitespace.
    var stripped: std.ArrayList(u8) = .empty;
    defer stripped.deinit(a);
    var in_tag = false;
    for (text) |c| {
        if (c == '<') {
            in_tag = true;
        } else if (c == '>') {
            in_tag = false;
            try stripped.append(a, ' ');
        } else if (!in_tag) try stripped.append(a, c);
    }
    const collapsed = try collapseWs(a, stripped.items);
    defer a.free(collapsed);
    if (collapsed.len == 0) return a.dupe(u8, "no details");
    return a.dupe(u8, @import("providers.zig").utf8Take(collapsed, 400));
}

pub fn failureText(a: Allocator, err: ModelError, api_base: []const u8, model: []const u8, chatgpt: bool, api_key_env: []const u8, login_hint: []const u8) ![]u8 {
    var host: []const u8 = "";
    var host_owned: ?[]u8 = null;
    if (api_base.len != 0) {
        host_owned = http.hostLower(a, api_base) catch null;
        if (host_owned) |h| host = h;
    }
    if (host.len == 0) host = "the service";
    const detail_buf = if (err.status != 0) try errorDetail(a, err.body) else try a.dupe(u8, err.body);
    defer a.free(detail_buf);
    const ends = detail_buf.len > 0 and (detail_buf[detail_buf.len - 1] == '.' or detail_buf[detail_buf.len - 1] == '!' or detail_buf[detail_buf.len - 1] == '?');
    const has_link_end = std.mem.indexOf(u8, detail_buf, "http://") != null or std.mem.indexOf(u8, detail_buf, "https://") != null;
    const detail = if (ends or has_link_end) detail_buf else try std.fmt.allocPrint(a, "{s}.", .{detail_buf});
    defer if (!ends and !has_link_end) a.free(detail);
    const retried = if (err.retried_s != 0) try std.fmt.allocPrint(a, ", still after retrying for {d:.0}s", .{err.retried_s}) else "";
    defer if (retried.len != 0) a.free(retried);
    const status = err.status;
    if (status == 0) return std.fmt.allocPrint(a, "No answer from {s}{s}: {s}", .{ host, retried, detail });
    if (status == 401) {
        const fix = if (chatgpt)
            try std.fmt.allocPrint(a, "Run {s} to sign in again.", .{login_hint})
        else
            try std.fmt.allocPrint(a, "Check the key in ${s}, or save a new one with {s}.", .{ api_key_env, login_hint });
        defer a.free(fix);
        const what = if (chatgpt) "ChatGPT sign-in" else "API key";
        return std.fmt.allocPrint(a, "{s} did not accept the {s} (HTTP 401): {s} {s}", .{ host, what, detail, fix });
    }
    if (status == 402 or (err.code != null and std.mem.eql(u8, err.code.?, "insufficient_quota")))
        return std.fmt.allocPrint(a, "{s} says the account has no credit or quota left (HTTP {d}): {s}", .{ host, status, detail });
    if (status == 403) return std.fmt.allocPrint(a, "{s} refused the request (HTTP 403): {s}", .{ host, detail });
    if (status == 404) return std.fmt.allocPrint(a, "{s} does not know the model {s} or the address (HTTP 404): {s} Pick another model with /model, or check api_base.", .{ host, model, detail });
    if (status == 413) return std.fmt.allocPrint(a, "The request is too large for {s} (HTTP 413): {s}", .{ host, detail });
    if (status == 429) return std.fmt.allocPrint(a, "{s} is limiting requests from this account (HTTP 429){s}: {s}", .{ host, retried, detail });
    if (status >= 500) return std.fmt.allocPrint(a, "{s} is failing (HTTP {d}){s}: {s}", .{ host, status, retried, detail });
    if (status == 200) return std.fmt.allocPrint(a, "{s} sent a reply that could not be read{s}: {s}", .{ host, retried, detail });
    return std.fmt.allocPrint(a, "{s} answered HTTP {d}: {s}", .{ host, status, detail });
}
