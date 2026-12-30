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
    const qq_bot_app = b.dependency("qq_bot_app", .{ .target = target, .optimize = optimize });
    const repo_check = b.dependency("repo_check", .{ .target = target, .optimize = optimize });
    const e2e_sim = b.dependency("e2e_sim", .{ .target = target, .optimize = optimize });

    const qq_bot_exe = qq_bot_app.artifact("qq-bot");
    b.installArtifact(qq_bot_exe);

    const runtime_config_path = b.pathResolve(&.{
        b.root.root_dir.path orelse ".",
        "config/runtime.zon",
    });

    const run_step = b.step("run", "Run qq-bot");
    const run_cmd = b.addRunArtifact(qq_bot_exe);
    run_cmd.has_side_effects = true;
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.setCwd(b.path("."));
    run_cmd.setEnvironmentVariable("QQ_BOT_RUNTIME_CONFIG", runtime_config_path);
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    const release_app = b.dependency("qq_bot_app", .{
        .target = target,
        .optimize = .safe,
    });
    const release_exe = release_app.artifact("qq-bot");
    const release_step = b.step("release-build", "Build and install a ReleaseSafe qq-bot binary");
    const install_release = b.addInstallArtifact(release_exe, .{});
    release_step.dependOn(&install_release.step);

    const repo_check_exe = repo_check.artifact("repo-check");

    const fmt_paths = [_][]const u8{
        "build.zig",
        "apps/qq-bot",
        "packages/qq-api",
        "packages/deepseek",
        "packages/bot-content",
        "packages/trpg-core",
        "packages/scenario-pack",
        "packages/narrative-engine",
        "internal/repo-check",
        "internal/e2e-sim",
    };

    const fmt_step = b.step("fmt", "Format Zig sources");
    const fmt = b.addFmt(.{ .paths = b.pathList(&fmt_paths) });
    fmt_step.dependOn(&fmt.step);

    const fmt_check_step = b.step("fmt-check", "Check Zig source formatting");
    const fmt_check = b.addFmt(.{ .paths = b.pathList(&fmt_paths), .check = true });
    fmt_check_step.dependOn(&fmt_check.step);

    const lint_step = b.step("lint", "Run repository lint and policy checks");
    const lint_run = addRepoCheck(b, repo_check_exe, "lint");
    lint_step.dependOn(&lint_run.step);

    const test_step = b.step("test", "Run package tests");
    addRootTests(b, test_step, "packages/qq-api", "src/root.zig", target, optimize);
    addRootTests(b, test_step, "packages/deepseek", "src/root.zig", target, optimize);
    addBotContentTests(b, test_step, bot_content);
    const trpg_core_tests = b.addTest(.{
        .root_module = trpg_core.module("trpg_core"),
    });
    test_step.dependOn(&b.addRunArtifact(trpg_core_tests).step);
    const trpg_history_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/trpg-core/history.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(trpg_history_tests).step);
    addScenarioPackTests(b, test_step, scenario_pack);
    addRootTests(b, test_step, "packages/narrative-engine", "root.zig", target, optimize);
    addAppTests(b, test_step, qq_bot_app, qq_api, deepseek, bot_content, target, optimize);
    addRootTests(b, test_step, "internal/repo-check", "src/main.zig", target, optimize);
    const e2e_test_step = e2e_sim.builder.top_level_steps.get("test") orelse
        @panic("internal/e2e-sim must expose a test step");
    test_step.dependOn(&e2e_test_step.step);
    _ = narrative_engine;

    const git_check_step = b.step("git-check", "Check branch, commit, and tag policy");
    const git_check_run = addRepoCheck(b, repo_check_exe, "git-check");
    git_check_step.dependOn(&git_check_run.step);

    const commit_msg_step = b.step("commit-msg", "Check a commit message file");
    const commit_msg_run = addRepoCheck(b, repo_check_exe, "commit-msg");
    commit_msg_run.addPassthruArgs();
    commit_msg_step.dependOn(&commit_msg_run.step);

    const hooks_step = b.step("hooks-install", "Install Git hook shims via core.hooksPath");
    const hooks_run = addRepoCheck(b, repo_check_exe, "hooks-install");
    hooks_step.dependOn(&hooks_run.step);

    const check_step = b.step("check", "Run the unified local and CI gate");
    check_step.dependOn(fmt_check_step);
    check_step.dependOn(lint_step);
    check_step.dependOn(test_step);
    check_step.dependOn(git_check_step);
}

fn addRepoCheck(b: *std.Build, exe: *std.Build.Step.Compile, command: []const u8) *std.Build.Step.Run {
    const run = b.addRunArtifact(exe);
    run.has_side_effects = true;
    run.setCwd(b.path("."));
    run.addArg(command);
    run.addArg("--root");
    run.addDirectoryArg(b.path("."));
    return run;
}

fn addBotContentTests(b: *std.Build, test_step: *std.Build.Step, bot_content: *std.Build.Dependency) void {
    // Use the package module so `@embedFile` imports registered by bot-content stay available.
    const tests = b.addTest(.{
        .root_module = bot_content.module("bot_content"),
    });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

fn addScenarioPackTests(b: *std.Build, test_step: *std.Build.Step, scenario_pack: *std.Build.Dependency) void {
    // Use the package module so content `.zon` imports registered by scenario-pack stay available.
    const tests = b.addTest(.{
        .root_module = scenario_pack.module("scenario_pack"),
    });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

fn addAppTests(
    b: *std.Build,
    test_step: *std.Build.Step,
    qq_bot_app: *std.Build.Dependency,
    qq_api: *std.Build.Dependency,
    deepseek: *std.Build.Dependency,
    bot_content: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) void {
    const unit_tests = b.addTest(.{
        .root_module = qq_bot_app.module("qq_bot"),
    });
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    const scoped_log_probe_mod = b.createModule(.{
        .root_source_file = b.path("apps/qq-bot/tests/scoped_log_probe.zig"),
        .target = target,
        .optimize = optimize,
    });
    scoped_log_probe_mod.addImport("qq_bot", qq_bot_app.module("qq_bot"));
    const scoped_log_probe = b.addExecutable(.{
        .name = "scoped-log-probe",
        .root_module = scoped_log_probe_mod,
    });
    const run_scoped_log_probe = b.addRunArtifact(scoped_log_probe);
    run_scoped_log_probe.expectExitCode(0);
    test_step.dependOn(&run_scoped_log_probe.step);

    const integration_mod = b.createModule(.{
        .root_source_file = b.path("apps/qq-bot/tests/integration.zig"),
        .target = target,
        .optimize = optimize,
    });
    integration_mod.addImport("qq_api", qq_api.module("qq_api"));
    integration_mod.addImport("deepseek", deepseek.module("deepseek"));
    integration_mod.addImport("bot_content", bot_content.module("bot_content"));
    integration_mod.addImport("qq_bot", qq_bot_app.module("qq_bot"));
    const integration_tests = b.addTest(.{
        .root_module = integration_mod,
    });
    test_step.dependOn(&b.addRunArtifact(integration_tests).step);
}

fn addRootTests(
    b: *std.Build,
    test_step: *std.Build.Step,
    root_dir: []const u8,
    root_source: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) void {
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path(b.pathJoin(&.{ root_dir, root_source })),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
