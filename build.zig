const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const options = b.addOptions();
    options.addOption([]const u8, "version", "0.1.1");

    const lib_mod = b.addModule("tokencode", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "build_options", .module = options.createModule() }},
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "tokencode", .module = lib_mod },
            .{ .name = "build_options", .module = options.createModule() },
        },
    });
    const exe = b.addExecutable(.{ .name = "tokencode", .root_module = exe_mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run tokencode");
    run_step.dependOn(&run_cmd.step);

    const unit = b.addTest(.{ .name = "unit", .root_module = lib_mod });
    const run_unit = b.addRunArtifact(unit);
    const unit_step = b.step("test-unit", "Unit and property tests");
    unit_step.dependOn(&run_unit.step);

    const integration_mod = b.createModule(.{
        .root_source_file = b.path("tests/integration.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "tokencode", .module = lib_mod }},
    });
    const integration = b.addTest(.{ .name = "integration", .root_module = integration_mod });
    const run_integration = b.addRunArtifact(integration);
    const integration_step = b.step("test-integration", "Integration tests (processes/files/fake HTTP)");
    integration_step.dependOn(&run_integration.step);

    const web_opts = b.addOptions();
    web_opts.addOption([]const u8, "exe_path", b.getInstallPath(.bin, "tokencode"));
    const web_mod = b.createModule(.{
        .root_source_file = b.path("tests/web.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "tokencode", .module = lib_mod },
            .{ .name = "build_options", .module = web_opts.createModule() },
        },
    });
    const web_test = b.addTest(.{ .name = "web", .root_module = web_mod });
    const run_web = b.addRunArtifact(web_test);
    run_web.step.dependOn(b.getInstallStep());
    const web_step = b.step("test-web", "Web server security and route tests");
    web_step.dependOn(&run_web.step);

    const conf_opts = b.addOptions();
    conf_opts.addOption([]const u8, "exe_path", b.getInstallPath(.bin, "tokencode"));
    const conf_mod = b.createModule(.{
        .root_source_file = b.path("tests/conformance.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "tokencode", .module = lib_mod },
            .{ .name = "build_options", .module = conf_opts.createModule() },
        },
    });
    const conf_test = b.addTest(.{ .name = "conformance", .root_module = conf_mod });
    const run_conf = b.addRunArtifact(conf_test);
    run_conf.step.dependOn(b.getInstallStep());
    const conf_step = b.step("test-conformance", "Provider/session/web/TUI conformance");
    conf_step.dependOn(&run_conf.step);

    const c_mod = b.addModule("tokencode_c", .{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const c_lib = b.addLibrary(.{ .linkage = .static, .name = "tokencode", .root_module = c_mod });
    b.installArtifact(c_lib);
    c_lib.installHeader(b.path("include/tokencode.h"), "tokencode.h");
    const c_shared_mod = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const c_shared = b.addLibrary(.{ .linkage = .dynamic, .name = "tokencode", .root_module = c_shared_mod });
    b.installArtifact(c_shared);

    const ext_opts = b.addOptions();
    ext_opts.addOption([]const u8, "exe_path", b.getInstallPath(.bin, "tokencode"));
    const ext_mod = b.createModule(.{
        .root_source_file = b.path("tests/extensions.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "tokencode", .module = lib_mod },
            .{ .name = "build_options", .module = ext_opts.createModule() },
        },
    });
    const ext_test = b.addTest(.{ .name = "extensions", .root_module = ext_mod });
    const run_ext = b.addRunArtifact(ext_test);
    run_ext.step.dependOn(b.getInstallStep());
    const ext_step = b.step("test-extensions", "Phase 8-10 extensions: gating, sandbox, SDK, API v1, A2A, webhooks");
    ext_step.dependOn(&run_ext.step);

    const test_all = b.step("test", "All hermetic fast tests");
    test_all.dependOn(unit_step);
    test_all.dependOn(integration_step);
    test_all.dependOn(web_step);
    test_all.dependOn(conf_step);
    test_all.dependOn(ext_step);

    // Integration and later suites are added as their test roots appear.
}
