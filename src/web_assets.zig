//! Embedded web assets copied from the freehand/tokencode web workbench (licenses preserved beside them).
const std = @import("std");
pub const File = struct { path: []const u8, mime: []const u8, data: []const u8 };
pub const files = [_]File{
    .{ .path = "/app.css", .mime = "text/css; charset=utf-8", .data = @embedFile("web/app.css") },
    .{ .path = "/approval.js", .mime = "text/javascript; charset=utf-8", .data = @embedFile("web/approval.js") },
    .{ .path = "/app.js", .mime = "text/javascript; charset=utf-8", .data = @embedFile("web/app.js") },
    .{ .path = "/favicon.svg", .mime = "image/svg+xml", .data = @embedFile("web/favicon.svg") },
    .{ .path = "/file-icons.LICENSE", .mime = "text/plain; charset=utf-8", .data = @embedFile("web/file-icons.LICENSE") },
    .{ .path = "/file-icons.css", .mime = "text/css; charset=utf-8", .data = @embedFile("web/file-icons.css") },
    .{ .path = "/file-icons.js", .mime = "text/javascript; charset=utf-8", .data = @embedFile("web/file-icons.js") },
    .{ .path = "/i18n.js", .mime = "text/javascript; charset=utf-8", .data = @embedFile("web/i18n.js") },
    .{ .path = "/", .mime = "text/html; charset=utf-8", .data = @embedFile("web/index.html") },
    .{ .path = "/logo-on-dark.svg", .mime = "image/svg+xml", .data = @embedFile("web/logo-on-dark.svg") },
    .{ .path = "/logo-on-light.svg", .mime = "image/svg+xml", .data = @embedFile("web/logo-on-light.svg") },
    .{ .path = "/md.js", .mime = "text/javascript; charset=utf-8", .data = @embedFile("web/md.js") },
    .{ .path = "/model-icons.LICENSE", .mime = "text/plain; charset=utf-8", .data = @embedFile("web/model-icons.LICENSE") },
    .{ .path = "/model-icons.json", .mime = "application/json", .data = @embedFile("web/model-icons.json") },
    .{ .path = "/panels.css", .mime = "text/css; charset=utf-8", .data = @embedFile("web/panels.css") },
    .{ .path = "/panels.js", .mime = "text/javascript; charset=utf-8", .data = @embedFile("web/panels.js") },
    .{ .path = "/splash.js", .mime = "text/javascript; charset=utf-8", .data = @embedFile("web/splash.js") },
    .{ .path = "/splash.svg", .mime = "image/svg+xml", .data = @embedFile("web/splash.svg") },
    .{ .path = "/state.js", .mime = "text/javascript; charset=utf-8", .data = @embedFile("web/state.js") },
    .{ .path = "/suggestions.js", .mime = "text/javascript; charset=utf-8", .data = @embedFile("web/suggestions.js") },
    .{ .path = "/terminal.js", .mime = "text/javascript; charset=utf-8", .data = @embedFile("web/terminal.js") },
    .{ .path = "/timeline.js", .mime = "text/javascript; charset=utf-8", .data = @embedFile("web/timeline.js") },
    .{ .path = "/tokencode.css", .mime = "text/css; charset=utf-8", .data = @embedFile("web/tokencode.css") },
    .{ .path = "/welcome-motion.js", .mime = "text/javascript; charset=utf-8", .data = @embedFile("web/welcome-motion.js") },
    .{ .path = "/workbench.css", .mime = "text/css; charset=utf-8", .data = @embedFile("web/workbench.css") },
    .{ .path = "/workbench.js", .mime = "text/javascript; charset=utf-8", .data = @embedFile("web/workbench.js") },
};
pub fn find(path: []const u8) ?File {
    for (files) |f| if (std.mem.eql(u8, f.path, path)) return f;
    return null;
}
