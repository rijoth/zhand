const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const reference_root = b.option([]const u8, "reference-root", "Path to a local Rust reference checkout for test-differential") orelse "";

    const options = b.addOptions();
    options.addOption([]const u8, "version", "0.2.3");

    const lib_mod = b.addModule("zhand", .{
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
            .{ .name = "zhand", .module = lib_mod },
            .{ .name = "build_options", .module = options.createModule() },
        },
    });
    const exe = b.addExecutable(.{ .name = "zhand", .root_module = exe_mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run zhand");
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
        .imports = &.{.{ .name = "zhand", .module = lib_mod }},
    });
    const integration = b.addTest(.{ .name = "integration", .root_module = integration_mod });
    const run_integration = b.addRunArtifact(integration);
    const integration_step = b.step("test-integration", "Integration tests (processes/files/fake HTTP)");
    integration_step.dependOn(&run_integration.step);

    const web_opts = b.addOptions();
    web_opts.addOption([]const u8, "exe_path", b.getInstallPath(.bin, "zhand"));
    const web_mod = b.createModule(.{
        .root_source_file = b.path("tests/web.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zhand", .module = lib_mod },
            .{ .name = "build_options", .module = web_opts.createModule() },
        },
    });
    const web_test = b.addTest(.{ .name = "web", .root_module = web_mod });
    const run_web = b.addRunArtifact(web_test);
    run_web.step.dependOn(b.getInstallStep());
    const web_step = b.step("test-web", "Web server security and route tests");
    web_step.dependOn(&run_web.step);

    const conf_opts = b.addOptions();
    conf_opts.addOption([]const u8, "exe_path", b.getInstallPath(.bin, "zhand"));
    const conf_mod = b.createModule(.{
        .root_source_file = b.path("tests/conformance.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zhand", .module = lib_mod },
            .{ .name = "build_options", .module = conf_opts.createModule() },
        },
    });
    const conf_test = b.addTest(.{ .name = "conformance", .root_module = conf_mod });
    const run_conf = b.addRunArtifact(conf_test);
    run_conf.step.dependOn(b.getInstallStep());
    const conf_step = b.step("test-conformance", "Provider/session/web/TUI conformance");
    conf_step.dependOn(&run_conf.step);

    const c_mod = b.addModule("zhand_c", .{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const c_lib = b.addLibrary(.{ .linkage = .static, .name = "zhand", .root_module = c_mod });
    b.installArtifact(c_lib);
    c_lib.installHeader(b.path("include/zhand.h"), "zhand.h");
    const c_shared_mod = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const c_shared = b.addLibrary(.{ .linkage = .dynamic, .name = "zhand", .root_module = c_shared_mod });
    b.installArtifact(c_shared);

    const ext_opts = b.addOptions();
    ext_opts.addOption([]const u8, "exe_path", b.getInstallPath(.bin, "zhand"));
    const ext_mod = b.createModule(.{
        .root_source_file = b.path("tests/extensions.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zhand", .module = lib_mod },
            .{ .name = "build_options", .module = ext_opts.createModule() },
        },
    });
    const ext_test = b.addTest(.{ .name = "extensions", .root_module = ext_mod });
    const run_ext = b.addRunArtifact(ext_test);
    run_ext.step.dependOn(b.getInstallStep());
    const ext_step = b.step("test-extensions", "Phase 8-10 extensions: gating, sandbox, SDK, API v1, A2A, webhooks");
    ext_step.dependOn(&run_ext.step);

    // Dedicated suites select focused checks from the existing roots.
    const pty_opts = b.addOptions();
    pty_opts.addOption([]const u8, "exe_path", b.getInstallPath(.bin, "zhand"));
    const pty_mod = b.createModule(.{
        .root_source_file = b.path("tests/conformance.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zhand", .module = lib_mod },
            .{ .name = "build_options", .module = pty_opts.createModule() },
        },
    });
    const pty_test = b.addTest(.{ .name = "pty", .root_module = pty_mod, .filters = &.{"interactive TUI"} });
    const run_pty = b.addRunArtifact(pty_test);
    run_pty.step.dependOn(b.getInstallStep());
    const pty_step = b.step("test-pty", "PTY/TUI interaction tests");
    pty_step.dependOn(&run_pty.step);

    const unit_security = b.addTest(.{
        .name = "unit-security",
        .root_module = lib_mod,
        .filters = &.{ "decision precedence", "policy parser", "call digest", "definition policy", "effective policy", "broker wait", "sandbox profile", "MCP descriptor", "webhook HMAC", "json python", "tokens mint" },
    });
    const run_unit_security = b.addRunArtifact(unit_security);
    const web_security = b.addTest(.{
        .name = "web-security",
        .root_module = web_mod,
        .filters = &.{ "web server auth matrix", "workbench advanced panels" },
    });
    const run_web_security = b.addRunArtifact(web_security);
    run_web_security.step.dependOn(b.getInstallStep());
    const ext_security = b.addTest(.{
        .name = "ext-security",
        .root_module = ext_mod,
        .filters = &.{ "real-kernel sandbox", "sandbox denies", "opt-in unprivileged", "sandbox wrapper", "runtime permissions", "MCP per-server/per-tool", "API v1 durable SSE journal", "A2A tenant auth" },
    });
    const run_ext_security = b.addRunArtifact(ext_security);
    run_ext_security.step.dependOn(b.getInstallStep());
    const security_step = b.step("test-security", "Security: auth, traversal, sandbox, permissions, MCP/A2A bounds");
    security_step.dependOn(&run_unit_security.step);
    security_step.dependOn(&run_web_security.step);
    security_step.dependOn(&run_ext_security.step);

    const unit_stress = b.addTest(.{
        .name = "stress",
        .root_module = lib_mod,
        .filters = &.{ "stress", "fairness", "bounds concurrency", "handles concurrent requests", "bounds workers", "concurrent racers", "locked allocator" },
    });
    const run_unit_stress = b.addRunArtifact(unit_stress);
    const stress_step = b.step("test-stress", "Deterministic scheduler/race/SDK concurrency stress");
    stress_step.dependOn(&run_unit_stress.step);

    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("tests/fuzz_smoke.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "zhand", .module = lib_mod }},
    });
    const fuzz_test = b.addTest(.{ .name = "fuzz-smoke", .root_module = fuzz_mod });
    const run_fuzz = b.addRunArtifact(fuzz_test);
    const fuzz_step = b.step("test-fuzz-smoke", "Deterministic parser/codec fuzz smoke");
    fuzz_step.dependOn(&run_fuzz.step);

    const golden_opts = b.addOptions();
    golden_opts.addOption([]const u8, "exe_path", b.getInstallPath(.bin, "zhand"));
    golden_opts.addOption([]const u8, "source_root", b.pathFromRoot("."));
    const golden_mod = b.createModule(.{
        .root_source_file = b.path("tests/golden.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zhand", .module = lib_mod },
            .{ .name = "build_options", .module = golden_opts.createModule() },
        },
    });
    const golden_test = b.addTest(.{ .name = "golden", .root_module = golden_mod });
    const run_golden = b.addRunArtifact(golden_test);
    run_golden.step.dependOn(b.getInstallStep());
    const golden_step = b.step("test-golden", "Reference export/stats golden fixtures");
    golden_step.dependOn(&run_golden.step);

    const crash_mod = b.createModule(.{
        .root_source_file = b.path("tests/crash_recovery.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "zhand", .module = lib_mod }},
    });
    const crash_test = b.addTest(.{ .name = "crash-recovery", .root_module = crash_mod });
    const run_crash = b.addRunArtifact(crash_test);
    const crash_step = b.step("test-crash-recovery", "Crash injection, damaged journals and stale lock recovery");
    crash_step.dependOn(&run_crash.step);

    const diff_step = b.step("test-differential", "Live differential conformance against a local reference checkout (requires -Dreference-root=<path> and cargo offline)");
    if (reference_root.len > 0) {
        const manifest = std.fs.path.join(std.heap.page_allocator, &.{ reference_root, "Cargo.toml" }) catch @panic("out of memory");
        const ref_build = b.addSystemCommand(&.{
            "cargo",        "build",                                 "--manifest-path", b.pathFromRoot(manifest),
            "--target-dir", b.pathFromRoot(".zig-cache/ref-target"), "--offline",       "--locked",
        });
        const diff_opts = b.addOptions();
        diff_opts.addOption([]const u8, "exe_path", b.getInstallPath(.bin, "zhand"));
        diff_opts.addOption([]const u8, "ref_bin", b.pathFromRoot(".zig-cache/ref-target/debug/tokencode"));
        const diff_mod = b.createModule(.{
            .root_source_file = b.path("tests/differential.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "zhand", .module = lib_mod },
                .{ .name = "build_options", .module = diff_opts.createModule() },
            },
        });
        const diff_test = b.addTest(.{ .name = "differential", .root_module = diff_mod });
        const run_diff = b.addRunArtifact(diff_test);
        run_diff.step.dependOn(b.getInstallStep());
        run_diff.step.dependOn(&ref_build.step);
        diff_step.dependOn(&run_diff.step);
    } else {
        const hint = b.addSystemCommand(&.{ "sh", "-c", "echo 'set -Dreference-root=/path/to/reference-checkout to run differential tests' >&2; exit 1" });
        diff_step.dependOn(&hint.step);
    }

    const test_all = b.step("test", "All hermetic fast tests");
    test_all.dependOn(unit_step);
    test_all.dependOn(integration_step);
    test_all.dependOn(web_step);
    test_all.dependOn(conf_step);
    test_all.dependOn(ext_step);
    test_all.dependOn(fuzz_step);
    test_all.dependOn(golden_step);
    test_all.dependOn(crash_step);

    // Integration and later suites are added as their test roots appear.
}
