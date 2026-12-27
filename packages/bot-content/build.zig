const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("bot_content", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    addContentEmbeds(b, mod);

    const tests = b.addTest(.{
        .root_module = mod,
    });
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const fmt = b.addFmt(.{
        .paths = b.pathList(&.{ "build.zig", "src" }),
    });
    const fmt_step = b.step("fmt", "Format Zig sources");
    fmt_step.dependOn(&fmt.step);

    const fmt_check = b.addFmt(.{
        .paths = b.pathList(&.{ "build.zig", "src" }),
        .check = true,
    });
    const fmt_check_step = b.step("fmt-check", "Check Zig source formatting");
    fmt_check_step.dependOn(&fmt_check.step);
}

/// Register each content file as an `@embedFile` import named by its catalog path.
/// `@embedFile` cannot leave the `src/` module root, so the build wires `prompts/` and `copy/`.
fn addContentEmbeds(b: *std.Build, mod: *std.Build.Module) void {
    const io = b.graph.io;
    const dirs = [_][]const u8{ "prompts", "copy" };
    for (dirs) |dirname| {
        var dir = b.root.openDir(io, dirname, .{ .iterate = true }) catch |err| {
            std.debug.panic("failed to open content directory {s}: {t}", .{ dirname, err });
        };
        defer dir.close(io);

        var iterator = dir.iterate();
        while (iterator.next(io) catch |err| {
            std.debug.panic("failed to iterate content directory {s}: {t}", .{ dirname, err });
        }) |item| {
            if (item.kind != .file) continue;
            if (!std.mem.endsWith(u8, item.name, ".txt")) continue;
            const import_name = b.fmt("{s}/{s}", .{ dirname, item.name });
            mod.addAnonymousImport(import_name, .{
                .root_source_file = b.path(import_name),
            });
        }
    }
}
