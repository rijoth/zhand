//! Opt-in Phase 8-10 feature gates. Parity behavior stays the default: every proposed surface is
//! disabled unless a trusted config key or environment variable enables it.

const std = @import("std");
const env = @import("env.zig");
const JS = @import("json.zig");
const J = JS.J;

pub const Feature = enum {
    extended_tools,
    mcp_tools,
    network_tools,
    agents,
    race,
    api_v1,
    a2a,
    sdk_rpc,
    workflows,
    webhooks,
    parallel_read,
    skill_tools,

    pub fn envName(self: Feature) []const u8 {
        return switch (self) {
            .extended_tools => "ZHAND_EXTENDED_TOOLS",
            .mcp_tools => "ZHAND_MCP_TOOLS",
            .network_tools => "ZHAND_NETWORK_TOOLS",
            .agents => "ZHAND_AGENTS",
            .race => "ZHAND_RACE",
            .api_v1 => "ZHAND_API_V1",
            .a2a => "ZHAND_A2A",
            .sdk_rpc => "ZHAND_SDK_RPC",
            .workflows => "ZHAND_WORKFLOWS",
            .webhooks => "ZHAND_WEBHOOKS",
            .parallel_read => "ZHAND_PARALLEL_READ",
            .skill_tools => "ZHAND_SKILL_TOOLS",
        };
    }

    pub fn configKey(self: Feature) []const u8 {
        return switch (self) {
            .extended_tools => "extended_tools",
            .mcp_tools => "mcp_tools",
            .network_tools => "network_tools",
            .agents => "agents_enabled",
            .race => "race_enabled",
            .api_v1 => "api_v1",
            .a2a => "a2a_enabled",
            .sdk_rpc => "sdk_rpc",
            .workflows => "workflows_enabled",
            .webhooks => "webhooks_enabled",
            .parallel_read => "parallel_read",
            .skill_tools => "skill_tools",
        };
    }
};

pub const ALL = [_]Feature{ .extended_tools, .mcp_tools, .network_tools, .agents, .race, .api_v1, .a2a, .sdk_rpc, .workflows, .webhooks, .parallel_read, .skill_tools };

fn envOn(name: []const u8) bool {
    const v = env.get(name) orelse return false;
    const t = std.mem.trim(u8, v, " \t\r\n");
    if (t.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(t, "0") or std.ascii.eqlIgnoreCase(t, "false") or std.ascii.eqlIgnoreCase(t, "off") or std.ascii.eqlIgnoreCase(t, "no")) return false;
    return true;
}

/// A feature is enabled when its trusted config key is truthy or its environment variable is set.
pub fn enabledJ(cfg: ?J, feature: Feature) bool {
    if (envOn(feature.envName())) return true;
    if (cfg) |c| {
        if (JS.get(c, "features")) |f| if (f == .object) {
            if (JS.flag(f, feature.configKey(), false)) return true;
        };
        if (JS.flag(c, feature.configKey(), false)) return true;
    }
    return false;
}

pub fn enabled(cfg: anytype, feature: Feature) bool {
    // Works for config.Config, J, or null: config.Config exposes .v.
    const T = @TypeOf(cfg);
    if (T == @TypeOf(null)) return envOn(feature.envName());
    if (T == J) return enabledJ(cfg, feature);
    if (@hasField(T, "v")) return enabledJ(cfg.v, feature);
    return envOn(feature.envName());
}

pub fn enabledConfig(cfg: anytype, feature: Feature) bool {
    const T = @TypeOf(cfg);
    if (@hasField(T, "v")) return enabledJ(cfg.v, feature);
    return envOn(feature.envName());
}

pub fn anyEnabled(cfg: ?J) bool {
    for (ALL) |f| if (enabledJ(cfg, f)) return true;
    return false;
}

pub fn snapshotJ(a: std.mem.Allocator, cfg: ?J) !J {
    var o = JS.obj();
    for (ALL) |f| try JS.putBool(a, &o, f.configKey(), enabledJ(cfg, f));
    return o;
}
