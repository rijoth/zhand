//! Model providers: how the transcript is sent to an API and how the reply is added back to it, plus the named
//! provider/service preset registry (the original services table, workbench local/custom presets and protocol kinds).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const config = @import("config.zig");
const core = @import("core.zig");
pub const http = @import("providers/http.zig");
pub const responses = @import("providers/responses.zig");
pub const anthropic = @import("providers/anthropic.zig");
pub const chat = @import("providers/chat.zig");
pub const convert = @import("providers/convert.zig");
pub const sse = @import("providers/sse.zig");

pub const IMAGE_REMOVED = "[harness] an attached image was removed because the API rejected it as invalid image data]";

pub const Kind = enum {
    responses,
    anthropic,
    chat,

    pub fn parse(s: ?[]const u8) !Kind {
        const n = s orelse "";
        if (n.len == 0) return .responses;
        if (preset(n)) |p| return p.kind;
        return error.UnknownProvider;
    }

    pub fn of(cfg: *const config.Config) !Kind {
        const v = cfg.get("provider");
        return switch (v) {
            .null => .responses,
            .string => |s| parse(s),
            else => .responses,
        };
    }

    pub fn name(self: Kind) []const u8 {
        return switch (self) {
            .responses => "openai-responses",
            .anthropic => "anthropic",
            .chat => "openai-chat",
        };
    }

    pub fn apiBase(self: Kind) []const u8 {
        return switch (self) {
            .responses => "https://api.openai.com/v1",
            .anthropic => "https://api.anthropic.com",
            .chat => "",
        };
    }

    pub fn apiKeyEnv(self: Kind) []const u8 {
        return switch (self) {
            .anthropic => "ANTHROPIC_API_KEY",
            else => "OPENAI_API_KEY",
        };
    }

    pub fn imagePart(self: Kind) []const u8 {
        return switch (self) {
            .responses => "an input_image part",
            .anthropic => "an image block",
            .chat => "an image_url part",
        };
    }
};

pub const NAMES = [_][]const u8{ "openai-responses", "anthropic", "openai-chat" };

/// A named API provider/service preset: the wire protocol it speaks plus its default endpoint, key variable,
/// model and auth mode. Explicit config fields override these defaults.
pub const Preset = struct {
    name: []const u8,
    label: []const u8,
    kind: Kind,
    api_base: []const u8 = "",
    api_key_env: []const u8 = "",
    model: []const u8 = "",
    auth: []const u8 = "auto",
    /// Included in `connections.SERVICES` (login/logout service choices, in original order).
    service: bool = false,
};

/// Protocol kinds first, then the services from the original `services_table.rs` in login order, then the
/// local/custom presets from the original workbench plus the Chat Completions endpoints it names.
pub const PRESETS = [_]Preset{
    .{ .name = "openai-responses", .label = "OpenAI Responses", .kind = .responses },
    .{ .name = "openai-chat", .label = "OpenAI-compatible Chat", .kind = .chat },
    .{ .name = "openai", .label = "OpenAI", .kind = .responses, .api_key_env = "OPENAI_API_KEY", .service = true },
    .{ .name = "anthropic", .label = "Anthropic", .kind = .anthropic, .api_key_env = "ANTHROPIC_API_KEY", .service = true },
    .{ .name = "openrouter", .label = "OpenRouter", .kind = .chat, .api_key_env = "OPENROUTER_API_KEY", .api_base = "https://openrouter.ai/api/v1", .model = "anthropic/claude-opus-5.5", .service = true },
    .{ .name = "gemini", .label = "Google Gemini", .kind = .chat, .api_key_env = "GEMINI_API_KEY", .api_base = "https://generativelanguage.googleapis.com/v1beta/openai", .model = "gemini-4-neon", .service = true },
    .{ .name = "deepseek", .label = "DeepSeek", .kind = .chat, .api_key_env = "DEEPSEEK_API_KEY", .api_base = "https://api.deepseek.com/v1", .model = "deepseek-v4-pro", .service = true },
    .{ .name = "kimi", .label = "Moonshot Kimi", .kind = .chat, .api_key_env = "MOONSHOT_API_KEY", .api_base = "https://api.moonshot.ai/v1", .model = "kimi-k3.1-pro", .service = true },
    .{ .name = "kimi-cn", .label = "Moonshot Kimi (CN)", .kind = .chat, .api_key_env = "MOONSHOT_API_KEY", .api_base = "https://api.moonshot.cn/v1", .model = "kimi-k3.1-pro", .service = true },
    .{ .name = "qwen", .label = "Alibaba Qwen", .kind = .chat, .api_key_env = "DASHSCOPE_API_KEY", .api_base = "https://dashscope-intl.aliyuncs.com/compatible-mode/v1", .model = "qwen3.8-max", .service = true },
    .{ .name = "qwen-cn", .label = "Alibaba Qwen (CN)", .kind = .chat, .api_key_env = "DASHSCOPE_API_KEY", .api_base = "https://dashscope.aliyuncs.com/compatible-mode/v1", .model = "qwen3.8-max", .service = true },
    .{ .name = "zai", .label = "Z.ai GLM", .kind = .chat, .api_key_env = "ZAI_API_KEY", .api_base = "https://api.z.ai/api/paas/v4", .model = "glm-5.3", .service = true },
    .{ .name = "zhipu", .label = "Zhipu GLM (CN)", .kind = .chat, .api_key_env = "ZHIPU_API_KEY", .api_base = "https://open.bigmodel.cn/api/paas/v4", .model = "glm-5.3", .service = true },
    .{ .name = "minimax", .label = "MiniMax", .kind = .chat, .api_key_env = "MINIMAX_API_KEY", .api_base = "https://api.minimax.io/v1", .model = "MiniMax-M3", .service = true },
    .{ .name = "minimax-cn", .label = "MiniMax (CN)", .kind = .chat, .api_key_env = "MINIMAX_API_KEY", .api_base = "https://api.minimax.cn/v1", .model = "MiniMax-M3", .service = true },
    .{ .name = "xai", .label = "xAI", .kind = .chat, .api_key_env = "XAI_API_KEY", .api_base = "https://api.x.ai/v1", .model = "grok-4.7", .service = true },
    .{ .name = "groq", .label = "Groq", .kind = .chat, .api_key_env = "GROQ_API_KEY", .api_base = "https://api.groq.com/openai/v1", .model = "openai/gpt-oss-120b", .service = true },
    .{ .name = "mistral", .label = "Mistral", .kind = .chat, .api_key_env = "MISTRAL_API_KEY", .api_base = "https://api.mistral.ai/v1", .model = "mistral-large-4", .service = true },
    .{ .name = "opencode", .label = "OpenCode", .kind = .chat, .api_key_env = "OPENCODE_API_KEY", .api_base = "https://opencode.ai/inference/openai/v1", .model = "deepseek-v4-pro", .service = true },
    .{ .name = "opencode-go", .label = "OpenCode Go", .kind = .chat, .api_key_env = "OPENCODE_API_KEY", .api_base = "https://opencode.ai/zen/go/v1", .model = "deepseek-v4.1-flash", .service = true },
    .{ .name = "chatgpt", .label = "ChatGPT sign-in", .kind = .responses, .auth = "chatgpt" },
    .{ .name = "ollama", .label = "Ollama (local)", .kind = .chat, .api_base = "http://localhost:11434/v1", .auth = "none" },
    .{ .name = "lmstudio", .label = "LM Studio (local)", .kind = .chat, .api_base = "http://localhost:1234/v1", .auth = "none" },
    .{ .name = "vllm", .label = "vLLM (local)", .kind = .chat, .api_base = "http://localhost:8000/v1", .auth = "none" },
    .{ .name = "custom", .label = "Custom compatible service", .kind = .chat, .auth = "api_key" },
};

pub const PRESET_NAMES: [PRESETS.len][]const u8 = blk: {
    var out: [PRESETS.len][]const u8 = undefined;
    for (PRESETS, 0..) |p, i| out[i] = p.name;
    break :blk out;
};

/// Human-readable list for CLI help and errors.
pub const CHOICES_HELP = "openai-responses, anthropic, openai-chat, openai, openrouter, gemini, deepseek, kimi, kimi-cn, qwen, qwen-cn, zai, zhipu, minimax, minimax-cn, xai, groq, mistral, opencode, opencode-go, chatgpt, ollama, lmstudio, vllm, custom";

/// Look up a provider name; the empty name means the default `openai-responses`.
pub fn preset(name: []const u8) ?Preset {
    const wanted = if (name.len == 0) "openai-responses" else name;
    for (PRESETS) |p| if (std.mem.eql(u8, p.name, wanted)) return p;
    return null;
}

pub fn isKnown(name: []const u8) bool {
    return name.len == 0 or preset(name) != null;
}

/// The config provider name used to decide whether two configs describe the same provider. Presets whose defaults
/// add nothing beyond their protocol kind collapse to the canonical kind name.
pub fn identityName(name: []const u8) []const u8 {
    const n = if (name.len == 0) "openai-responses" else name;
    const p = preset(n) orelse return n;
    const canonical = p.kind.name();
    if (!std.mem.eql(u8, p.name, canonical) and
        (p.api_base.len != 0 or p.model.len != 0 or
            !std.mem.eql(u8, p.auth, "auto") or
            (p.api_key_env.len != 0 and !std.mem.eql(u8, p.api_key_env, p.kind.apiKeyEnv()))))
        return p.name;
    return canonical;
}

pub fn presetApiBase(name: []const u8) []const u8 {
    if (preset(name)) |p| {
        if (p.api_base.len != 0) return p.api_base;
        return p.kind.apiBase();
    }
    const kind: Kind = Kind.parse(name) catch .responses;
    return kind.apiBase();
}

pub fn presetApiKeyEnv(name: []const u8) []const u8 {
    if (preset(name)) |p| {
        if (p.api_key_env.len != 0) return p.api_key_env;
        return p.kind.apiKeyEnv();
    }
    const kind: Kind = Kind.parse(name) catch .responses;
    return kind.apiKeyEnv();
}

pub fn presetAuth(name: []const u8) []const u8 {
    if (preset(name)) |p| return p.auth;
    return "auto";
}

/// Whether the provider name supplies a default model on its own (`openai-responses`/`anthropic` kinds or a
/// preset with a built-in model); local/custom Chat presets and `openai-chat` require one.
pub fn hasDefaultModel(name: []const u8) bool {
    if (preset(name)) |p| return p.model.len != 0 or p.kind != .chat;
    return false;
}

pub fn configuredName(cfg: *const config.Config) []const u8 {
    return switch (cfg.get("provider")) {
        .string => |s| if (s.len != 0) s else "",
        else => "",
    };
}

pub fn presetOf(cfg: *const config.Config) ?Preset {
    return preset(configuredName(cfg));
}

/// Default endpoint for a config when `api_base` is not set.
pub fn defaultApiBase(cfg: *const config.Config) []const u8 {
    if (presetOf(cfg)) |p| if (p.api_base.len != 0) return p.api_base;
    const kind: Kind = Kind.of(cfg) catch .responses;
    return kind.apiBase();
}

/// Default key variable for a config when `api_key_env` is not set.
pub fn defaultApiKeyEnv(cfg: *const config.Config) []const u8 {
    if (presetOf(cfg)) |p| if (p.api_key_env.len != 0) return p.api_key_env;
    const kind: Kind = Kind.of(cfg) catch .responses;
    return kind.apiKeyEnv();
}

/// Preset auth mode unless explicitly overridden (returns "auto" for ordinary providers).
pub fn defaultAuth(cfg: *const config.Config) []const u8 {
    if (presetOf(cfg)) |p| return p.auth;
    return "auto";
}

/// Effective auth mode: an explicit non-`auto` value wins; otherwise a preset's auth default (chatgpt/none/...).
pub fn effectiveAuth(cfg: *const config.Config, configured: []const u8) []const u8 {
    if (!std.mem.eql(u8, configured, "auto")) return configured;
    return defaultAuth(cfg);
}

/// Fill a raw config object's omitted fields from a named provider preset and canonicalize `provider` to the
/// protocol kind. Explicit values (api_base, api_key_env, model, auth) are never overwritten.
pub fn canonicalizeConfig(a: Allocator, raw: *J) !void {
    if (raw.* != .object) return;
    const name = JS.string(raw.*, "provider") orelse return;
    if (name.len == 0) return;
    const p = preset(name) orelse return;
    try JS.putStr(a, raw, "provider", p.kind.name());
    if (!JS.truthy(JS.get(raw.*, "api_base") orelse .null)) {
        const base = if (p.api_base.len != 0) p.api_base else p.kind.apiBase();
        if (base.len != 0) try JS.putStr(a, raw, "api_base", base);
    }
    if (!JS.truthy(JS.get(raw.*, "api_key_env") orelse .null)) {
        const env_name = if (p.api_key_env.len != 0) p.api_key_env else p.kind.apiKeyEnv();
        if (env_name.len != 0) try JS.putStr(a, raw, "api_key_env", env_name);
    }
    if (!JS.truthy(JS.get(raw.*, "model") orelse .null)) {
        if (p.model.len != 0) try JS.putStr(a, raw, "model", p.model);
    }
    const auth_v = JS.get(raw.*, "auth") orelse .null;
    if (!JS.truthy(auth_v) or (auth_v == .string and std.mem.eql(u8, auth_v.string, "auto"))) {
        if (!std.mem.eql(u8, p.auth, "auto")) try JS.putStr(a, raw, "auth", p.auth);
    }
}

pub const ToolCall = struct {
    call_id: J,
    name: J,
    arguments: []const u8,
    invalid: ?[]const u8 = null,

    pub fn nameStr(self: ToolCall) []const u8 {
        return switch (self.name) {
            .string => |s| s,
            .null => "None",
            else => "",
        };
    }
};

pub const Digest = struct {
    items: []J,
    calls: []ToolCall,
    text: []const u8,
};

pub const StatusErr = struct {
    status: u16,
    body: []const u8,
    retry_after: ?f64 = null,
};

pub const StreamErr = struct {
    code: ?[]const u8,
    body: []const u8,
    retry_after: ?f64 = null,
};

pub const SendError = union(enum) {
    status: StatusErr,
    stream_failure: StreamErr,
    interrupted: []const u8,
    network: http.NetError,
    unparseable: []const u8,
    fatal: []const u8,
    cancelled,

    pub fn retryAfterMs(a: Allocator, body: []const u8) ?f64 {
        if (body.len == 0) return null;
        const data = JS.parseMaybe(a, body) orelse return null;
        const err = if (JS.get(data, "error")) |e| (if (JS.truthy(e)) e else data) else data;
        if (JS.get(err, "retry_after_ms")) |v| {
            if (JS.number(v)) |ms| return @max(ms / 1000.0, 0.0);
        }
        return null;
    }
};

pub const Result = union(enum) {
    ok: J,
    err: SendError,
};

pub fn streamFailure(a: Allocator, code: ?[]const u8, body: []const u8) SendError {
    return .{ .stream_failure = .{ .code = code, .body = body, .retry_after = SendError.retryAfterMs(a, body) } };
}

pub const Exchange = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        sending: *const fn (ctx: *anyopaque, a: Allocator, body: J, key: []const u8, cache_points: ?[]const usize) void,
        on_stream: *const fn (ctx: *anyopaque, a: Allocator, kind: []const u8, data: J) ?SendError,
        cancelled: *const fn (ctx: *anyopaque) bool,
    };

    pub fn sending(self: Exchange, a: Allocator, body: J, key: []const u8, cache_points: ?[]const usize) void {
        self.vtable.sending(self.ctx, a, body, key, cache_points);
    }

    pub fn onStream(self: Exchange, a: Allocator, kind: []const u8, data: J) ?SendError {
        return self.vtable.on_stream(self.ctx, a, kind, data);
    }

    pub fn cancelled(self: Exchange) bool {
        return self.vtable.cancelled(self.ctx);
    }
};

pub const Request = struct {
    cfg: *const config.Config,
    prompt: []const u8,
    items: []const J,
    tools: J,
    session_id: []const u8,
    request_ends: *std.ArrayList(usize),
    no_stream_options: *bool,
    token: ?[]const u8,
    chatgpt: bool,
};

pub fn send(io: Io, a: Allocator, kind: Kind, req: Request, ex: Exchange) !Result {
    return switch (kind) {
        .responses => responses.send(io, a, req, ex),
        .anthropic => anthropic.send(io, a, req, ex),
        .chat => chat.send(io, a, req, ex),
    };
}

pub fn user(a: Allocator, kind: Kind, parts: []const J) !J {
    switch (kind) {
        .responses => {
            var content = JS.arr(a);
            for (parts) |p| try content.array.append(p);
            var o = JS.obj();
            try JS.putStr(a, &o, "type", "message");
            try JS.putStr(a, &o, "role", "user");
            try JS.put(a, &o, "content", content);
            return o;
        },
        .anthropic => return anthropic.user(a, parts),
        .chat => return chat.user(a, parts),
    }
}

pub fn userText(a: Allocator, kind: Kind, text: []const u8) !J {
    var parts = JS.arr(a);
    var p = JS.obj();
    try JS.putStr(a, &p, "type", "input_text");
    try JS.putStr(a, &p, "text", text);
    try parts.array.append(p);
    return user(a, kind, parts.array.items);
}

pub fn note(a: Allocator, kind: Kind, text: []const u8) !J {
    switch (kind) {
        .responses => {
            var parts = JS.arr(a);
            var p = JS.obj();
            try JS.putStr(a, &p, "type", "input_text");
            try JS.putStr(a, &p, "text", text);
            try parts.array.append(p);
            var o = JS.obj();
            try JS.putStr(a, &o, "type", "message");
            try JS.putStr(a, &o, "role", "developer");
            try JS.put(a, &o, "content", parts);
            return o;
        },
        .anthropic => {
            var parts = JS.arr(a);
            var p = JS.obj();
            try JS.putStr(a, &p, "type", "text");
            try JS.putStr(a, &p, "text", text);
            try parts.array.append(p);
            var o = JS.obj();
            try JS.putStr(a, &o, "role", "user");
            try JS.put(a, &o, "content", parts);
            return o;
        },
        .chat => {
            var o = JS.obj();
            try JS.putStr(a, &o, "role", "user");
            try JS.putStr(a, &o, "content", text);
            return o;
        },
    }
}

pub fn addNote(a: Allocator, kind: Kind, items: *J, model: []const u8, text: []const u8) !void {
    if (kind == .anthropic) return anthropic.addNote(a, items, model, text);
    try items.array.append(try note(a, kind, text));
}

pub fn toolResult(a: Allocator, kind: Kind, call_id: J, output: []const u8) !J {
    switch (kind) {
        .responses => {
            var o = JS.obj();
            try JS.putStr(a, &o, "type", "function_call_output");
            try JS.put(a, &o, "call_id", call_id);
            try JS.putStr(a, &o, "output", output);
            return o;
        },
        .anthropic => {
            var block = JS.obj();
            try JS.putStr(a, &block, "type", "tool_result");
            try JS.put(a, &block, "tool_use_id", call_id);
            try JS.putStr(a, &block, "content", output);
            var blocks = JS.arr(a);
            try blocks.array.append(block);
            var o = JS.obj();
            try JS.putStr(a, &o, "role", "user");
            try JS.put(a, &o, "content", blocks);
            return o;
        },
        .chat => {
            var o = JS.obj();
            try JS.putStr(a, &o, "role", "tool");
            try JS.put(a, &o, "tool_call_id", call_id);
            try JS.putStr(a, &o, "content", output);
            return o;
        },
    }
}

pub fn digest(a: Allocator, kind: Kind, resp: J, keep_reasoning: bool) !Digest {
    return switch (kind) {
        .responses => responses.digest(a, resp, keep_reasoning),
        .anthropic => anthropic.digest(a, resp, keep_reasoning),
        .chat => chat.digest(a, resp, keep_reasoning),
    };
}

pub fn openCalls(a: Allocator, kind: Kind, items: []const J) ![]J {
    return switch (kind) {
        .responses => responses.openCalls(a, items),
        .anthropic => anthropic.openCalls(a, items),
        .chat => chat.openCalls(a, items),
    };
}

pub fn pairCalls(a: Allocator, kind: Kind, items: *J, text: []const u8) !usize {
    return switch (kind) {
        .responses => responses.pairCalls(a, items, text),
        .anthropic => anthropic.pairCalls(a, items, text),
        .chat => chat.pairCalls(a, items, text),
    };
}

pub fn idKeyPub(a: Allocator, v: J) ![]u8 {
    return switch (v) {
        .string => |s| a.dupe(u8, s),
        else => JS.default(a, v),
    };
}

pub fn stripImages(a: Allocator, kind: Kind, items: *J) usize {
    return switch (kind) {
        .responses => stripParts(a, items, "input_image", "input_text"),
        .anthropic => anthropic.stripImages(a, items),
        .chat => stripParts(a, items, "image_url", "text"),
    };
}

fn stripParts(a: Allocator, items: *J, image_type: []const u8, text_type: []const u8) usize {
    var removed: usize = 0;
    for (items.array.items) |*it| {
        const content = JS.get(it.*, "content") orelse continue;
        if (content != .array) continue;
        var ci: usize = 0;
        while (ci < it.object.get("content").?.array.items.len) : (ci += 1) {
            const part_ptr = &it.object.get("content").?.array.items[ci];
            if (part_ptr.* == .object) {
                if (JS.string(part_ptr.*, "type")) |t| {
                    if (std.mem.eql(u8, t, image_type)) {
                        var p = JS.obj();
                        JS.putStr(a, &p, "type", text_type) catch {};
                        JS.putStr(a, &p, "text", IMAGE_REMOVED) catch {};
                        part_ptr.* = p;
                        removed += 1;
                    }
                }
            }
        }
    }
    return removed;
}

pub fn stripReasoning(a: Allocator, kind: Kind, items: *J) usize {
    return switch (kind) {
        .responses => blk: {
            var kept = std.ArrayList(J).empty;
            defer kept.deinit(a);
            for (items.array.items) |it| {
                const t = JS.string(it, "type") orelse "";
                if (!std.mem.eql(u8, t, "reasoning")) kept.append(a, it) catch {};
            }
            const removed = items.array.items.len - kept.items.len;
            items.array.clearRetainingCapacity();
            for (kept.items) |it| items.array.append(it) catch {};
            break :blk removed;
        },
        .anthropic => anthropic.stripReasoning(a, items),
        .chat => chat.stripReasoning(a, items),
    };
}

pub fn textOf(a: Allocator, parts: J) ![]u8 {
    switch (parts) {
        .string => |s| return a.dupe(u8, s),
        .array => |items| {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a);
            for (items.items) |p| {
                if (p != .object) continue;
                const t = JS.string(p, "type") orelse continue;
                if (std.mem.eql(u8, t, "text") or std.mem.eql(u8, t, "output_text")) {
                    if (JS.string(p, "text")) |s| try out.appendSlice(a, s);
                }
            }
            return out.toOwnedSlice(a);
        },
        else => return a.dupe(u8, ""),
    }
}

pub const DataUrl = struct { media: []const u8, data: []const u8 };

pub fn dataUrl(url: []const u8) ?DataUrl {
    if (!std.mem.startsWith(u8, url, "data:")) return null;
    const rest = url[5..];
    const idx = std.mem.indexOf(u8, rest, ";base64,") orelse return null;
    return .{ .media = rest[0..idx], .data = rest[idx + ";base64,".len ..] };
}

pub fn deployment(a: Allocator, model: []const u8, accounts: J) ![]u8 {
    if (accounts == .object) {
        var it = accounts.object.iterator();
        while (it.next()) |e| {
            const prefix = e.key_ptr.*;
            const account: []const u8 = switch (e.value_ptr.*) {
                .string => |s| s,
                else => |v| if (JS.truthy(v)) try JS.default(a, v) else continue,
            };
            if (prefix.len != 0 and std.mem.startsWith(u8, model, prefix) and model.len > prefix.len) {
                const trimmed = std.mem.trimEnd(u8, prefix, "-");
                return std.fmt.allocPrint(a, "{s}/{s}@{s}", .{ trimmed, model[prefix.len..], account });
            }
        }
    }
    return a.dupe(u8, model);
}

pub fn responseTimeout(cfg: *const config.Config) f64 {
    const v = cfg.get("stream_idle_timeout_ms");
    const ms = if (v == .null) 300000.0 else (JS.number(v) orelse 300000.0);
    return @max(ms / 1000.0, 0.001);
}

pub fn checkJsonReply(a: Allocator, data: J, complete: anytype) !Result {
    if (data != .object) {
        const kind_name: []const u8 = switch (data) {
            .array => "list",
            .string => "str",
            .float => "float",
            .integer => "int",
            .bool => "bool",
            else => "NoneType",
        };
        return .{ .err = .{ .interrupted = try std.fmt.allocPrint(a, "the API returned {s} instead of a response object", .{kind_name}) } };
    }
    if (JS.get(data, "error")) |errv| {
        if (JS.truthy(errv)) {
            const err = if (errv == .object) errv else blk: {
                var e = JS.obj();
                try JS.putStr(a, &e, "message", if (errv == .string) errv.string else try JS.default(a, errv));
                break :blk e;
            };
            var code: ?[]const u8 = null;
            if (JS.string(err, "code")) |c| {
                if (c.len != 0) code = c;
            } else if (JS.string(err, "type")) |c| {
                if (c.len != 0) code = c;
            }
            var wrapped = JS.obj();
            try JS.put(a, &wrapped, "error", err);
            const body = try JS.default(a, wrapped);
            return .{ .err = streamFailure(a, code, body) };
        }
    }
    if (!complete(data)) {
        const shown = try JS.default(a, data);
        return .{ .err = .{ .interrupted = try std.fmt.allocPrint(a, "the API returned an unfinished response: {s}", .{utf8Take(shown, 500)}) } };
    }
    return .{ .ok = data };
}

pub fn utf8Take(s: []const u8, n: usize) []const u8 {
    if (n == 0) return s[0..0];
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len and count < n) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(i + len, s.len);
        count += 1;
    }
    return s[0..i];
}

pub fn mapPostError(a: Allocator, pe: http.PostError) SendError {
    return switch (pe) {
        .cancelled => .cancelled,
        .fatal => |m| .{ .fatal = m },
        .network => |n| .{ .network = n },
        .status => |s| .{ .status = .{ .status = s.status, .body = s.body, .retry_after = s.retry_after } },
        .response => |r| blk: {
            r.deinit();
            break :blk .{ .fatal = a.dupe(u8, "unexpected response") catch "unexpected response" };
        },
    };
}

pub const QuietExchange = struct {
    pub fn make() Exchange {
        return .{ .ctx = undefined, .vtable = &.{
            .sending = struct {
                fn f(_: *anyopaque, _: Allocator, _: J, _: []const u8, _: ?[]const usize) void {}
            }.f,
            .on_stream = struct {
                fn f(_: *anyopaque, _: Allocator, _: []const u8, _: J) ?SendError {
                    return null;
                }
            }.f,
            .cancelled = struct {
                fn f(_: *anyopaque) bool {
                    return core.requested();
                }
            }.f,
        } };
    }
};
