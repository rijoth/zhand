//! A session's config.json: runtime defaults with the file's keys over them, preserving unknown keys.

const std = @import("std");
const Allocator = std.mem.Allocator;
const JS = @import("json.zig");
const J = JS.J;
const providers = @import("providers.zig");

pub const Config = struct {
    v: J,
    a: Allocator,

    pub fn defaults(a: Allocator) !Config {
        return .{ .v = try defaultConfig(a), .a = a };
    }

    pub fn fromJson(a: Allocator, file: J) !Config {
        var canon = file;
        providers.canonicalizeConfig(a, &canon) catch {};
        var d = try defaultConfig(a);
        if (canon == .object) {
            var it = canon.object.iterator();
            while (it.next()) |e| try d.object.put(a, e.key_ptr.*, e.value_ptr.*);
        }
        return .{ .v = d, .a = a };
    }

    pub fn get(self: Config, key: []const u8) J {
        return JS.get(self.v, key) orelse .null;
    }

    pub fn isSet(self: Config, key: []const u8) bool {
        return JS.truthy(self.get(key));
    }

    pub fn text(self: Config, key: []const u8) ?[]const u8 {
        return JS.string(self.v, key);
    }

    pub fn textOr(self: Config, a: Allocator, key: []const u8, def: []const u8) ![]const u8 {
        const v = self.get(key);
        if (!JS.truthy(v)) return def;
        return switch (v) {
            .string => |s| s,
            else => JS.pyStr(a, v),
        };
    }

    pub fn number(self: Config, key: []const u8) ?f64 {
        const v = self.get(key);
        if (!JS.truthy(v)) return null;
        return JS.number(v);
    }

    pub fn flag(self: Config, key: []const u8, def: bool) bool {
        return JS.flag(self.v, key, def);
    }

    pub fn model(self: Config) []const u8 {
        return switch (self.get("model")) {
            .string => |s| s,
            .null => "None",
            else => "",
        };
    }

    pub fn set(self: *Config, key: []const u8, value: J) !void {
        try self.v.object.put(self.a, key, value);
    }

    pub fn update(self: *Config, other: J) !void {
        if (other != .object) return;
        var it = other.object.iterator();
        while (it.next()) |e| try self.v.object.put(self.a, e.key_ptr.*, e.value_ptr.*);
    }
};

pub fn defaultConfig(a: Allocator) !J {
    var c = JS.obj();
    try JS.putStr(a, &c, "model", "gpt-6-astra");
    try JS.putStr(a, &c, "api_base", "https://api.openai.com/v1");
    try JS.putStr(a, &c, "provider", "openai-responses");
    try JS.putStr(a, &c, "api_key_env", "OPENAI_API_KEY");
    try JS.putStr(a, &c, "auth", "auto");
    try JS.putBool(a, &c, "stream", true);
    try JS.putBool(a, &c, "prompt_cache_key", true);
    try JS.putStr(a, &c, "reasoning_effort", "high");
    try JS.putNull(a, &c, "reasoning_summary");
    try JS.putBool(a, &c, "progress_updates", false);
    try JS.putNull(a, &c, "max_output_tokens");
    try JS.putBool(a, &c, "parallel_tool_calls", true);
    try JS.putBool(a, &c, "parallel_read", false);
    try JS.putInt(a, &c, "parallel_read_limit", 4);
    try JS.putInt(a, &c, "max_tools_per_turn", 64);
    try JS.putBool(a, &c, "keep_reasoning_items", true);
    var cmp = JS.obj();
    try JS.putBool(a, &cmp, "enabled", false);
    try JS.putNull(a, &cmp, "threshold_tokens");
    try JS.putInt(a, &cmp, "reserve_tokens", 16384);
    try JS.putInt(a, &cmp, "keep_recent_tokens", 20000);
    try JS.put(a, &c, "compaction", cmp);
    try JS.putStr(a, &c, "workdir", "/app");
    try JS.putInt(a, &c, "bash_timeout_s", 120);
    try JS.putInt(a, &c, "tool_output_max_chars", 40000);
    try JS.putInt(a, &c, "image_max_bytes", 4000000);
    try JS.putBool(a, &c, "status_line", true);
    try JS.putBool(a, &c, "status_pulse", true);
    try JS.putInt(a, &c, "max_turns", 1000);
    try JS.putNull(a, &c, "max_cost_usd");
    try JS.putNull(a, &c, "pricing_per_token");
    try JS.putNull(a, &c, "context_window");
    try JS.putNull(a, &c, "shell_environment_policy");
    try JS.putNull(a, &c, "permissions");
    try JS.putFloat(a, &c, "approval_timeout_s", 60.0);
    try JS.putStr(a, &c, "send_reasoning", "auto");
    try JS.putNull(a, &c, "request_extra");
    try JS.putNull(a, &c, "accounts");
    try JS.putNull(a, &c, "retry_budget_s");
    try JS.putInt(a, &c, "request_max_retries", 4);
    try JS.putInt(a, &c, "stream_max_retries", 5);
    try JS.putBool(a, &c, "unbounded_connection_retries", true);
    try JS.putInt(a, &c, "stream_idle_timeout_ms", 300000);
    var doc = JS.obj();
    try JS.putStr(a, &doc, "model", "logical model name sent to the API (the proxy at api_base maps it to deployments)");
    try JS.putStr(a, &doc, "api_base", "OpenAI-compatible Responses API base URL including the version; POST {api_base}/responses");
    try JS.putStr(a, &doc, "provider", "openai-responses | anthropic | openai-chat: the API, and the native format of transcript.json; also accepts named presets (openai, openrouter, gemini, deepseek, kimi, kimi-cn, qwen, qwen-cn, zai, zhipu, minimax, minimax-cn, xai, groq, mistral, opencode, opencode-go, chatgpt, ollama, lmstudio, vllm, custom) materialized as a protocol plus its endpoint/key/model/auth defaults");
    try JS.putStr(a, &doc, "api_key_env", "environment variable holding the API key; unset = no key (e.g. behind a proxy)");
    try JS.putStr(a, &doc, "auth", "auto | chatgpt | api_key | none: auto uses the ChatGPT sign-in (`freehand login`) when there is one, otherwise the API key from api_key_env, otherwise no Authorization header");
    try JS.putStr(a, &doc, "stream", "stream responses as server-sent events; always on with a ChatGPT sign-in, which requires it");
    try JS.putStr(a, &doc, "prompt_cache_key", "send the session ID as prompt_cache_key and as the session_id header, so the provider routes every turn of the session to the same prompt cache");
    try JS.putStr(a, &doc, "reasoning_effort", "low | medium | high: reasoning effort of every model call");
    try JS.putStr(a, &doc, "reasoning_summary", "auto | concise | detailed: ask for reasoning summaries to show the person; null = none");
    try JS.putStr(a, &doc, "progress_updates", "progress instructions and bounded silence reminders; interactive sessions default to true");
    try JS.putStr(a, &doc, "max_output_tokens", "cap on output tokens per model call; null = no cap");
    try JS.putStr(a, &doc, "parallel_tool_calls", "whether the model may emit several tool calls in one turn (they run in order)");
    try JS.putStr(a, &doc, "parallel_read", "opt-in: run consecutive read-only typed tools (read/ls/glob/grep/git_status/git_diff) concurrently within a turn; writes, bash and approvals stay serialized barriers");
    try JS.putStr(a, &doc, "parallel_read_limit", "maximum concurrent parallel_read tool executions per turn (1-8, default 4)");
    try JS.putStr(a, &doc, "max_tools_per_turn", "maximum tool calls executed per model turn; extra calls receive an error result (1-256, default 64)");
    try JS.putStr(a, &doc, "keep_reasoning_items", "keep encrypted reasoning items in the transcript (continuity of reasoning across turns)");
    try JS.putStr(a, &doc, "workdir", "cwd of bash and the base for relative paths");
    try JS.putStr(a, &doc, "bash_timeout_s", "default seconds before a bash command is killed (bash may pass timeout_s per call)");
    try JS.putStr(a, &doc, "tool_output_max_chars", "a tool result longer than this is truncated in the middle in the transcript; the full text is saved under log/outputs/");
    try JS.putStr(a, &doc, "image_max_bytes", "largest image file attached from the person's message (pasted, dropped or named)");
    try JS.putStr(a, &doc, "status_line", "append a one-line status (turn, context size, tokens, cost, elapsed) after every turn");
    try JS.putStr(a, &doc, "status_pulse", "cycle the live activity glyph through ◇ ◈ ◆ ◈ every 250 ms while a turn runs; false keeps a static ◇ (default true)");
    try JS.putStr(a, &doc, "max_turns", "the loop stops after this many turns");
    try JS.putStr(a, &doc, "max_cost_usd", "the loop stops when the accumulated cost exceeds this; null = unlimited");
    try JS.putStr(a, &doc, "pricing_per_token", "USD per token used for the cost shown to you: input, cached_input, output and optionally cache_write (default: the input rate); null = the built-in price of the model (a gateway prefix such as gw- is ignored), or no cost shown when the model is unknown");
    try JS.putStr(a, &doc, "context_window", "the model's context window in tokens, shown to you in the status line; null = not shown");
    try JS.putStr(a, &doc, "shell_environment_policy", "Subprocess env filter: inherit (all|core|none), ignore_default_excludes, exclude, include_only, set");
    try JS.putStr(a, &doc, "permissions", "Trusted permission policy (global settings and/or session config): {default: allow|ask|deny, tools: {name: allow|ask|deny}, mcp: {server: allow|ask|deny|{default,tools:{tool:...}}}, agents: {name:{...}}}; layers intersect, deny > ask > allow");
    try JS.putStr(a, &doc, "approval_timeout_s", "Seconds a pending ask approval stays valid before timing out (0.05-600, default 60)");
    try JS.putStr(a, &doc, "network_timeout_s", "Seconds allowed for one typed network tool request/response (0.05-120, default 20)");
    try JS.putStr(a, &doc, "network_max_bytes", "Maximum decoded bytes returned by webfetch/websearch (1024-4194304, default 1000000)");
    try JS.putStr(a, &doc, "websearch_provider", "Search provider for the opt-in websearch tool: brave | tavily | serper | searxng (default brave)");
    try JS.putStr(a, &doc, "websearch_endpoint", "Optional override URL for the search provider endpoint (required for searxng; trusted config, redirects refused)");
    try JS.putStr(a, &doc, "websearch_api_key_env", "Optional env/auth-store key name overriding the provider default API key lookup for websearch");
    try JS.putStr(a, &doc, "websearch_max_results", "Default number of websearch results (1-10, default 5)");
    try JS.putStr(a, &doc, "send_reasoning", "openai-chat: auto | true | false: send earlier reasoning back where the model expects it");
    try JS.putStr(a, &doc, "request_extra", "openai-chat: extra request fields for the service, e.g. {\"reasoning\": {\"effort\": \"high\"}}");
    try JS.putStr(a, &doc, "retry_budget_s", "optional cap on accumulated retry waits per model call, excluding request time; null = use retry counts and keep waiting for a lost network");
    try JS.putStr(a, &doc, "request_max_retries", "HTTP request retries (0-100, default 4)");
    try JS.putStr(a, &doc, "stream_max_retries", "stream reconnection retries per transport (0-100, default 5)");
    try JS.putStr(a, &doc, "unbounded_connection_retries", "keep waiting for failed remote connections until cancelled");
    try JS.putStr(a, &doc, "stream_idle_timeout_ms", "milliseconds without response data before reconnecting (default 300000)");
    try JS.putStr(a, &doc, "accounts", "gateway prefix -> one account behind it, e.g. {\"gw-\": \"team-a\"}: gw-gpt-6-astra is requested as gw/gpt-6-astra@team-a (LiteLLM deployment names); null = the gateway picks");
    try JS.put(a, &c, "_doc", doc);
    return c;
}

/// Python's truth value of a JSON value.
pub fn truthy(v: J) bool {
    return JS.truthy(v);
}

pub fn int_of(v: J) i64 {
    return JS.intOf(v);
}

pub fn number(v: J) ?f64 {
    return JS.number(v);
}
