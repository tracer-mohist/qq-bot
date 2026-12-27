const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const qq_api = b.dependency("qq_api", .{ .target = target, .optimize = optimize });
    const deepseek = b.dependency("deepseek", .{ .target = target, .optimize = optimize });
    const bot_content = b.dependency("bot_content", .{ .target = target, .optimize = optimize });

    const mod = b.addModule("qq_bot", .{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    addPackageImports(mod, qq_api, deepseek, bot_content);

    const exe = b.addExecutable(.{
        .name = "qq-bot",
        .root_module = mod,
    });
    b.installArtifact(exe);

    const unit_tests = b.addTest(.{
        .root_module = mod,
    });

    const integration_mod = b.createModule(.{
        .root_source_file = b.path("tests/integration.zig"),
        .target = target,
        .optimize = optimize,
    });
    addPackageImports(integration_mod, qq_api, deepseek, bot_content);
    integration_mod.addImport("qq_bot", mod);

    const integration_tests = b.addTest(.{
        .root_module = integration_mod,
    });

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    test_step.dependOn(&b.addRunArtifact(integration_tests).step);
}

fn addPackageImports(
    mod: *std.Build.Module,
    qq_api: *std.Build.Dependency,
    deepseek: *std.Build.Dependency,
    bot_content: *std.Build.Dependency,
) void {
    mod.addImport("qq_api", qq_api.module("qq_api"));
    mod.addImport("deepseek", deepseek.module("deepseek"));
    mod.addImport("bot_content", bot_content.module("bot_content"));
}
