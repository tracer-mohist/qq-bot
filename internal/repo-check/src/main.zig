const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const fs = @import("fs.zig");
const policy = @import("policy.zig");
const text = @import("text.zig");
const ast = @import("ast.zig");
const graph = @import("graph.zig");
const scan = @import("scan.zig");
const projection = @import("projection.zig");
const git = @import("git.zig");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    var stderr_buffer: [4096]u8 = undefined;
    var stderr_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const stderr = &stderr_writer.interface;

    if (args.len < 2) {
        try stderr.print("usage: repo-check <lint|git-check|commit-msg|hooks-install|duplicate> [--root PATH]\n", .{});
        try stderr.flush();
        return 2;
    }

    const command = args[1];
    var root_path: []const u8 = ".";
    var rest_start: usize = 2;
    if (args.len >= 4 and std.mem.eql(u8, args[2], "--root")) {
        root_path = args[3];
        rest_start = 4;
    }

    var root = try Dir.cwd().openDir(io, root_path, .{ .iterate = true });
    defer root.close(io);

    var findings: std.ArrayList(text.Finding) = .empty;
    defer freeFindings(gpa, &findings);

    var review_fails_lint = false;
    if (std.mem.eql(u8, command, "lint")) {
        review_fails_lint = try runLint(io, root, gpa, arena, &findings);
    } else if (std.mem.eql(u8, command, "git-check")) {
        try runGitCheck(io, root, gpa, arena, init, &findings);
    } else if (std.mem.eql(u8, command, "commit-msg")) {
        if (args.len <= rest_start) {
            try stderr.print("commit-msg requires a file path\n", .{});
            try stderr.flush();
            return 2;
        }
        try runCommitMsg(io, root, gpa, arena, args[rest_start], &findings);
    } else if (std.mem.eql(u8, command, "hooks-install")) {
        try runHooksInstall(io, gpa, stderr);
        try stdout.print("hooks installed\n", .{});
        try stdout.flush();
        return 0;
    } else if (std.mem.eql(u8, command, "duplicate")) {
        try runDuplicate(io, root, gpa, args[rest_start..], stdout);
        try stdout.flush();
        return 0;
    } else {
        try stderr.print("unknown command\n", .{});
        try stderr.flush();
        return 2;
    }

    for (findings.items) |finding| {
        try stderr.print("{s}: {s}\n", .{ finding.path, finding.message });
    }
    if (findings.items.len > 0) try stderr.flush();
    if (!text.hasBlocking(findings.items, review_fails_lint)) {
        try stdout.print("{s} ok\n", .{command});
        try stdout.flush();
        return 0;
    }
    return 1;
}

fn runLint(io: Io, root: Dir, gpa: std.mem.Allocator, arena: std.mem.Allocator, findings: *std.ArrayList(text.Finding)) !bool {
    const pol = try policy.loadPolicy(io, root, gpa, arena);
    const proj = try policy.loadProjection(io, root, gpa, arena);
    const roots = try policy.loadRootList(io, root, gpa);
    defer policy.freeRootList(gpa, roots);

    try text.checkTree(io, root, gpa, findings);
    try ast.checkTree(io, root, gpa, pol, findings);
    try ast.checkConcepts(io, root, gpa, roots, pol, findings);
    try ast.checkTrees(io, root, gpa, pol, findings);
    try graph.checkDag(io, root, gpa, roots, pol, findings);
    try graph.checkDuplicates(io, root, gpa, roots, findings);
    try scan.checkSecrets(io, root, gpa, findings);
    try scan.checkLayout(io, root, gpa, roots, pol, findings);
    try projection.check(io, root, gpa, arena, roots, pol, proj, findings);
    return pol.review_fails_lint;
}

fn runGitCheck(
    io: Io,
    root: Dir,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    init: std.process.Init,
    findings: *std.ArrayList(text.Finding),
) !void {
    const pol = try policy.loadPolicy(io, root, gpa, arena);

    const branch_result = try git.runGit(io, gpa, &.{ "git", "rev-parse", "--abbrev-ref", "HEAD" });
    defer gpa.free(branch_result.stdout);
    defer gpa.free(branch_result.stderr);
    var branch = std.mem.trim(u8, branch_result.stdout, " \t\r\n");
    if (std.mem.eql(u8, branch, "HEAD")) {
        if (init.environ_map.get("GITHUB_HEAD_REF")) |head_ref| {
            branch = head_ref;
        } else {
            branch = "";
        }
    }
    if (branch.len > 0 and !git.validBranch(pol, branch)) {
        try text.addFinding(gpa, findings, "branch", "branch name is not allowed by policy");
    }

    const range = try commitRange(io, gpa);
    defer if (range) |value| gpa.free(value);
    if (range) |spec| {
        const log = try git.runGit(io, gpa, &.{ "git", "log", "--no-merges", "--format=%B%x00", spec });
        defer gpa.free(log.stdout);
        defer gpa.free(log.stderr);
        var messages = std.mem.splitScalar(u8, log.stdout, 0);
        while (messages.next()) |message| {
            const trimmed = std.mem.trim(u8, message, " \t\r\n");
            if (trimmed.len == 0) continue;
            try git.checkCommitMessage(gpa, pol, trimmed, findings);
        }
    }

    const tags = try git.runGit(io, gpa, &.{ "git", "tag", "--points-at", "HEAD" });
    defer gpa.free(tags.stdout);
    defer gpa.free(tags.stderr);
    var tag_lines = std.mem.splitScalar(u8, tags.stdout, '\n');
    while (tag_lines.next()) |line| {
        const tag = std.mem.trim(u8, line, " \t\r");
        if (tag.len == 0) continue;
        if (!git.validTag(pol, tag)) {
            try text.addFinding(gpa, findings, tag, "tag must match vMAJOR.MINOR.PATCH");
            continue;
        }
        const kind = try git.runGit(io, gpa, &.{ "git", "cat-file", "-t", tag });
        defer gpa.free(kind.stdout);
        defer gpa.free(kind.stderr);
        const kind_text = std.mem.trim(u8, kind.stdout, " \t\r\n");
        if (!std.mem.eql(u8, kind_text, "tag")) {
            try text.addFinding(gpa, findings, tag, "tag must be annotated");
        }
    }
}

fn commitRange(io: Io, gpa: std.mem.Allocator) !?[]u8 {
    const head = try git.runGit(io, gpa, &.{ "git", "rev-parse", "HEAD" });
    defer gpa.free(head.stdout);
    defer gpa.free(head.stderr);
    const head_sha = std.mem.trim(u8, head.stdout, " \t\r\n");

    const base_ref = blk: {
        const origin = git.runGit(io, gpa, &.{ "git", "rev-parse", "--verify", "--quiet", "origin/main" }) catch break :blk "main";
        defer gpa.free(origin.stdout);
        defer gpa.free(origin.stderr);
        if (origin.term.success()) break :blk "origin/main";
        break :blk "main";
    };

    const merge = git.runGit(io, gpa, &.{ "git", "merge-base", head_sha, base_ref }) catch return try std.fmt.allocPrint(gpa, "{s}~0..{s}", .{ head_sha, head_sha });
    defer gpa.free(merge.stdout);
    defer gpa.free(merge.stderr);
    if (!merge.term.success()) return null;
    const base = std.mem.trim(u8, merge.stdout, " \t\r\n");
    if (std.mem.eql(u8, base, head_sha)) return null;
    return try std.fmt.allocPrint(gpa, "{s}..{s}", .{ base, head_sha });
}

fn runCommitMsg(
    io: Io,
    root: Dir,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    path: []const u8,
    findings: *std.ArrayList(text.Finding),
) !void {
    const pol = try policy.loadPolicy(io, root, gpa, arena);
    const message = try fs.readFileAlloc(io, Dir.cwd(), path, gpa);
    defer gpa.free(message);
    try git.checkCommitMessage(gpa, pol, message, findings);
}

fn runHooksInstall(io: Io, gpa: std.mem.Allocator, stderr: *Io.Writer) !void {
    const result = try git.runGit(io, gpa, &.{ "git", "config", "core.hooksPath", "internal/repo-check/hooks" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (!result.term.success()) {
        try stderr.print("failed to set core.hooksPath\n", .{});
        try stderr.flush();
        return error.HooksInstallFailed;
    }
}

fn runDuplicate(io: Io, root: Dir, gpa: std.mem.Allocator, args: []const [:0]const u8, stdout: *Io.Writer) !void {
    _ = root;
    if (args.len < 4) {
        try stdout.print("usage: repo-check duplicate <package-root> <target-dir> <source>...\n", .{});
        return;
    }
    var pkg = try Dir.cwd().openDir(io, args[0], .{ .iterate = true });
    defer pkg.close(io);
    var sources: std.ArrayList([]const u8) = .empty;
    defer sources.deinit(gpa);
    for (args[2..]) |source| try sources.append(gpa, source);
    const extract = try graph.shouldExtract(io, pkg, gpa, args[1], sources.items, true);
    try stdout.print("{s}\n", .{if (extract) "true" else "false"});
}

fn freeFindings(gpa: std.mem.Allocator, findings: *std.ArrayList(text.Finding)) void {
    for (findings.items) |finding| {
        gpa.free(finding.path);
        gpa.free(finding.message);
    }
    findings.deinit(gpa);
}

test {
    _ = @import("fs.zig");
    _ = @import("policy.zig");
    _ = @import("text.zig");
    _ = @import("ast.zig");
    _ = @import("graph.zig");
    _ = @import("scan.zig");
    _ = @import("projection.zig");
    _ = @import("git.zig");
}
