const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const history_mod = b.createModule(.{
        .root_source_file = b.path("history.zig"),
        .target = target,
        .optimize = optimize,
    });
    const mod = b.addModule("trpg_core", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "history", .module = history_mod },
        },
    });

    const tests = b.addTest(.{
        .root_module = mod,
    });
    const history_tests = b.addTest(.{
        .root_module = history_mod,
    });
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(history_tests).step);

    const fmt_paths: []const std.Build.LazyPath = &.{
        b.path("build.zig"),
        b.path("src"),
        b.path("history.zig"),
    };
    const fmt = b.addFmt(.{ .paths = fmt_paths });
    const fmt_step = b.step("fmt", "Format package sources");
    fmt_step.dependOn(&fmt.step);

    const fmt_check = b.addFmt(.{ .paths = fmt_paths, .check = true });
    const fmt_check_step = b.step("fmt-check", "Check source formatting");
    fmt_check_step.dependOn(&fmt_check.step);

    const check_step = b.step("check", "Run fmt-check and unit tests");
    check_step.dependOn(&fmt_check.step);
    check_step.dependOn(&b.addRunArtifact(tests).step);
    check_step.dependOn(&b.addRunArtifact(history_tests).step);
}
