pub const RunArgs = struct {
    task: ?[]const u8 = null,
    json: bool = false,
    cont: bool = false,
    resume_id: ?[]const u8 = null,
    fork: bool = false,
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    api_base: ?[]const u8 = null,
    api_key_env: ?[]const u8 = null,
    first: ?[]const u8 = null,
};
