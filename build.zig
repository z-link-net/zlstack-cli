const std = @import("std");

/// 版本单一真源：src/version.zig。build.zig.zon 的 version 必须与其一致，
/// 由 `zig build check-version` 在门禁中强制校验。
const cli_version = @import("src/version.zig").VERSION;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zlstack_abi_dep = b.dependency("zlstack_abi", .{
        .target = target,
        .optimize = optimize,
    });

    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    cli_mod.addImport("zlstack_abi", zlstack_abi_dep.module("zlstack_abi"));

    const exe = b.addExecutable(.{
        .name = "zlstack-cli",
        .root_module = cli_mod,
        .use_llvm = true,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    const run_step = b.step("run", "Run zlstack-cli");
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{
        .root_module = cli_mod,
        .use_llvm = true,
    });
    const run_tests = b.addRunArtifact(tests);

    // 行为测试放在独立 root 中并导入 CLI 模块，从而与生产共享
    // 同一份单例状态，而不是复制模块。
    const main_test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests/main_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    main_test_mod.addImport("cli", cli_mod);
    const main_tests = b.addTest(.{
        .root_module = main_test_mod,
        .use_llvm = true,
    });
    const run_main_tests = b.addRunArtifact(main_tests);

    // 版本一致性门禁：build.zig.zon version == src/version.zig VERSION
    const check_version = b.addSystemCommand(&.{
        "grep", "-q", b.fmt(".version = \"{s}\"", .{cli_version}), "build.zig.zon",
    });
    check_version.setCwd(b.path("."));
    const version_step = b.step("check-version", "Verify build.zig.zon version matches src/version.zig");
    version_step.dependOn(&check_version.step);

    const test_step = b.step("test", "Run unit tests");

    const style_check = b.addSystemCommand(&.{ "python3", "zlstack-abi/tools/workspace/check_style.py", "--workspace-root", ".", "--project", "zlstack-cli" });
    style_check.setCwd(b.path(".."));
    test_step.dependOn(&style_check.step);
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&run_main_tests.step);
    test_step.dependOn(&check_version.step);
}
