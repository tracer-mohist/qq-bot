const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const fs = @import("fs.zig");
const policy = @import("policy.zig");
const text = @import("text.zig");

pub fn checkTree(
    io: Io,
    root: Dir,
    gpa: Allocator,
    pol: policy.Policy,
    findings: *std.ArrayList(text.Finding),
) !void {
    var walker = try root.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (fs.shouldSkipName(entry.basename)) {
            if (entry.kind == .directory) walker.leave(io);
            continue;
        }
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
        try checkFile(io, root, gpa, pol, entry.path, findings);
    }
}

fn checkFile(
    io: Io,
    root: Dir,
    gpa: Allocator,
    pol: policy.Policy,
    path: []const u8,
    findings: *std.ArrayList(text.Finding),
) !void {
    const source = try fs.readFileAllocZ(io, root, path, gpa);
    defer gpa.free(source);
    var tree = try std.zig.Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) {
        try text.addFinding(gpa, findings, path, "zig parse failed");
        return;
    }
    if (!isRuntimeCopyPath(path, pol)) return;

    var token_index: std.zig.Ast.TokenIndex = 0;
    while (token_index < tree.tokens.len) : (token_index += 1) {
        const tag = tree.tokenTag(token_index);
        if (tag != .string_literal and tag != .multiline_string_literal_line) continue;
        const slice = tree.tokenSlice(token_index);
        const content = stripLiteral(slice);
        if (content.len >= pol.long_copy_min and std.mem.indexOfScalar(u8, content, ' ') != null) {
            try text.addFinding(gpa, findings, path, "hardcoded long copy in src");
            return;
        }
    }
}

fn isRuntimeCopyPath(path: []const u8, pol: policy.Policy) bool {
    if (std.mem.indexOf(u8, path, "/src/") == null and !std.mem.startsWith(u8, path, "src/")) return false;
    for (pol.runtime_copy_roots) |root| {
        if (std.mem.startsWith(u8, path, root)) return true;
    }
    return false;
}

fn stripLiteral(slice: []const u8) []const u8 {
    if (slice.len >= 2 and slice[0] == '"' and slice[slice.len - 1] == '"') {
        return slice[1 .. slice.len - 1];
    }
    if (std.mem.startsWith(u8, slice, "\\\\")) return slice[2..];
    return slice;
}

test "long copy detector requires spaces and length" {
    const short = "hello";
    const long = "this is a long piece of user facing copy that should not live in runtime sources";
    try std.testing.expect(short.len < 80);
    try std.testing.expect(long.len >= 80);
    try std.testing.expect(std.mem.indexOfScalar(u8, long, ' ') != null);
}

test "runtime copy path match" {
    const roots = [_][]const u8{ "packages/qq-api", "apps/qq-bot" };
    const pol = policy.Policy{
        .zig_version = "0.17.1",
        .fanout_review = 7,
        .fanout_limit = 9,
        .max_depth = 8,
        .count_hidden = false,
        .long_copy_min = 80,
        .commit_types = &.{},
        .branch_exact = &.{},
        .branch_prefixes = &.{},
        .tag_prefix = "v",
        .runtime_copy_roots = &roots,
        .recognized_roots = &.{},
        .allowed_edges = &.{},
    };
    try std.testing.expect(isRuntimeCopyPath("packages/qq-api/src/root.zig", pol));
    try std.testing.expect(isRuntimeCopyPath("apps/qq-bot/src/main.zig", pol));
    try std.testing.expect(!isRuntimeCopyPath("internal/repo-check/src/main.zig", pol));
    try std.testing.expect(!isRuntimeCopyPath("packages/bot-content/src/root.zig", pol));
}
