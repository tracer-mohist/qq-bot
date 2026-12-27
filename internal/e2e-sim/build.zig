const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const qq_api = b.dependency("qq_api", .{ .target = target, .optimize = optimize });
    const deepseek = b.dependency("deepseek", .{ .target = target, .optimize = optimize });
    const bot_content = b.dependency("bot_content", .{ .target = target, .optimize = optimize });
    const qq_bot_app = b.dependency("qq_bot_app", .{ .target = target, .optimize = optimize });

    const qq_bot = b.createModule(.{
        .root_source_file = qq_bot_app.builder.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    const mod = b.addModule("e2e_sim", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "qq_api", .module = qq_api.module("qq_api") },
            .{ .name = "deepseek", .module = deepseek.module("deepseek") },
            .{ .name = "bot_content", .module = bot_content.module("bot_content") },
            .{ .name = "qq_bot", .module = qq_bot },
        },
    });

    const tests = b.addTest(.{
        .root_module = mod,
    });
    const test_step = b.step("test", "Run offline end-to-end tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
