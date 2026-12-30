const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const qq_api = b.dependency("qq_api", .{ .target = target, .optimize = optimize });
    const deepseek = b.dependency("deepseek", .{ .target = target, .optimize = optimize });
    const bot_content = b.dependency("bot_content", .{ .target = target, .optimize = optimize });
    const trpg_core = b.dependency("trpg_core", .{ .target = target, .optimize = optimize });
    const scenario_pack = b.dependency("scenario_pack", .{ .target = target, .optimize = optimize });
    const narrative_engine = b.dependency("narrative_engine", .{ .target = target, .optimize = optimize });

    const mod = b.addModule("qq_bot", .{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    addPackageImports(mod, qq_api, deepseek, bot_content, trpg_core, scenario_pack, narrative_engine);

    const exe = b.addExecutable(.{
        .name = "qq-bot",
        .root_module = mod,
    });
    b.installArtifact(exe);

    const unit_tests = b.addTest(.{
        .root_module = mod,
    });

    const scoped_log_probe_mod = b.createModule(.{
        .root_source_file = b.path("tests/scoped_log_probe.zig"),
        .target = target,
        .optimize = optimize,
    });
    scoped_log_probe_mod.addImport("qq_bot", mod);
    const scoped_log_probe = b.addExecutable(.{
        .name = "scoped-log-probe",
        .root_module = scoped_log_probe_mod,
    });

    const integration_mod = b.createModule(.{
        .root_source_file = b.path("tests/integration.zig"),
        .target = target,
        .optimize = optimize,
    });
    addPackageImports(integration_mod, qq_api, deepseek, bot_content, trpg_core, scenario_pack, narrative_engine);
    integration_mod.addImport("qq_bot", mod);

    const integration_tests = b.addTest(.{
        .root_module = integration_mod,
    });

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    test_step.dependOn(&b.addRunArtifact(integration_tests).step);
    const run_scoped_log_probe = b.addRunArtifact(scoped_log_probe);
    run_scoped_log_probe.expectExitCode(0);
    test_step.dependOn(&run_scoped_log_probe.step);
}

fn addPackageImports(
    mod: *std.Build.Module,
    qq_api: *std.Build.Dependency,
    deepseek: *std.Build.Dependency,
    bot_content: *std.Build.Dependency,
    trpg_core: *std.Build.Dependency,
    scenario_pack: *std.Build.Dependency,
    narrative_engine: *std.Build.Dependency,
) void {
    mod.addImport("qq_api", qq_api.module("qq_api"));
    mod.addImport("deepseek", deepseek.module("deepseek"));
    mod.addImport("bot_content", bot_content.module("bot_content"));
    mod.addImport("trpg_core", trpg_core.module("trpg_core"));
    mod.addImport("scenario_pack", scenario_pack.module("scenario_pack"));
    mod.addImport("narrative_engine", narrative_engine.module("narrative_engine"));
}
