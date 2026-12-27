const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const policy = @import("policy.zig");
const text = @import("text.zig");

pub fn checkCommitMessage(gpa: Allocator, pol: policy.Policy, message: []const u8, findings: *std.ArrayList(text.Finding)) !void {
    const trimmed = stripComments(message);
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    const header = lines.next() orelse "";
    if (!validHeader(pol, header)) {
        try text.addFinding(gpa, findings, "commit-msg", "commit header is not Conventional Commits 1.0.0");
        return;
    }
    if (lines.next()) |second| {
        if (second.len != 0) {
            try text.addFinding(gpa, findings, "commit-msg", "commit body must be separated from the header by a blank line");
        }
    }
}

fn stripComments(message: []const u8) []const u8 {
    return message;
}

pub fn validHeader(pol: policy.Policy, header_raw: []const u8) bool {
    const header = std.mem.trim(u8, header_raw, " \t\r");
    const colon = std.mem.indexOf(u8, header, ": ") orelse return false;
    if (colon == 0) return false;
    var type_part = header[0..colon];
    if (type_part.len > 0 and type_part[type_part.len - 1] == '!') {
        type_part = type_part[0 .. type_part.len - 1];
    }
    var typ = type_part;
    if (std.mem.indexOfScalar(u8, type_part, '(')) |open| {
        if (type_part[type_part.len - 1] != ')') return false;
        typ = type_part[0..open];
        const scope = type_part[open + 1 .. type_part.len - 1];
        if (scope.len == 0) return false;
    }
    if (!policy.contains(pol.commit_types, typ)) return false;
    const desc = header[colon + 2 ..];
    return desc.len > 0;
}

pub fn validBranch(pol: policy.Policy, name: []const u8) bool {
    if (policy.contains(pol.branch_exact, name)) return true;
    return policy.hasPrefix(pol.branch_prefixes, name);
}

pub fn validTag(pol: policy.Policy, name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, pol.tag_prefix)) return false;
    const rest = name[pol.tag_prefix.len..];
    var parts = std.mem.splitScalar(u8, rest, '.');
    var count: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        for (part) |c| {
            if (!std.ascii.isDigit(c)) return false;
        }
        count += 1;
    }
    return count == 3;
}

pub fn runGit(io: Io, gpa: Allocator, argv: []const []const u8) !std.process.RunResult {
    return std.process.run(gpa, io, .{ .argv = argv });
}

test "conventional commit header" {
    const types = [_][]const u8{ "feat", "fix", "chore", "docs", "ci", "build" };
    const pol = policy.Policy{
        .zig_version = "0.17.1",
        .fanout_review = 7,
        .fanout_limit = 9,
        .max_depth = 8,
        .count_hidden = false,
        .long_copy_min = 80,
        .commit_types = &types,
        .branch_exact = &.{"main"},
        .branch_prefixes = &.{"cursor/"},
        .tag_prefix = "v",
        .runtime_copy_roots = &.{},
        .recognized_roots = &.{},
        .allowed_edges = &.{},
    };
    try std.testing.expect(validHeader(pol, "chore: add workspace governance"));
    try std.testing.expect(validHeader(pol, "feat(repo-check): add lint"));
    try std.testing.expect(!validHeader(pol, "Initial commit"));
    try std.testing.expect(!validHeader(pol, "feat:"));
}

test "branch and tag names" {
    const pol = policy.Policy{
        .zig_version = "0.17.1",
        .fanout_review = 7,
        .fanout_limit = 9,
        .max_depth = 8,
        .count_hidden = false,
        .long_copy_min = 80,
        .commit_types = &.{},
        .branch_exact = &.{"main"},
        .branch_prefixes = &.{ "cursor/", "feature/" },
        .tag_prefix = "v",
        .runtime_copy_roots = &.{},
        .recognized_roots = &.{},
        .allowed_edges = &.{},
    };
    try std.testing.expect(validBranch(pol, "main"));
    try std.testing.expect(validBranch(pol, "cursor/phase1-repo-governance-4d86"));
    try std.testing.expect(!validBranch(pol, "wip"));
    try std.testing.expect(validTag(pol, "v1.2.3"));
    try std.testing.expect(!validTag(pol, "1.2.3"));
}
